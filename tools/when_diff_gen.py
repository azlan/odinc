#!/usr/bin/env python3
"""Deterministic `when`-configuration differential generator for odinc.

Every seed produces exactly one small multi-file Odin package (3-5 files)
stressing `when` statements, conditional declarations and type-position
`when` expressions - a historically rich bug family:

  * file-scope `when` / `else when` / `else` chains, nested `when`s
  * conditions over constants declared in other files (Odin is
    order-independent, so a constant may be used before its declaration)
  * arithmetic / comparison / boolean conditions, including compound
    constant arithmetic evaluated inside the condition
  * builtin conditions (`ODIN_OS == .Linux`, `ODIN_ARCH == .amd64`, ...)
  * conditions depending on constants declared inside other when branches
    (acyclic: a group only refers to earlier groups), so when groups feed
    each other exactly like when-group member dependencies
  * declarations of procs, types, constants and globals in branches, and
    calls to procs declared in one when branch from another branch
  * `when` in procedure scope (nested), with local constants, local types
    and local procs declared in branches
  * type-position `when`: the ternary `X when COND else Y` form in type
    aliases, enum member values, constants and array lengths, plus
    when-selected aliases used in struct, union and proc types
  * poisoned inactive branches (undeclared names / invalid types) that must
    stay pruned - an inactive branch is never semantically checked

Every branch declares a hex marker that the program prints, so stdout pins
the exact active set of every when group.  A local splitmix64 PRNG makes the
program for a seed exactly reproducible; the generator evaluates every
condition in Python while emitting it, so it also knows the expected stdout.

usage:
  tools/when_diff_gen.py --seed 7                      # print the package
  tools/when_diff_gen.py --seed 7 --out pkg/           # write the files
  tools/when_diff_gen.py --sweep 0 --count 500 --jobs 2 \
      --oracle /home/server/code/Odin/odin             # differential sweep
  tools/when_diff_gen.py --minimize pkg/               # ddmin a divergence

The sweep builds every package with -backend:direct, -backend:ssa
(ODINC_NO_CACHE=1) and with the official compiler, then compares exit code
and stdout of all three; a divergence keeps the package under --keep.  Any
difference is classified as REJECT (odinc refuses what the oracle accepts),
BACKEND (direct and SSA disagree), VALUE (odinc output differs from the
oracle) or INVALID/GENERATOR (the oracle refuses the program / disagrees with
the generator's own expectation - a generator bug, never counted clean).
"""

import argparse
import concurrent.futures
import os
import re
import subprocess
import sys
import tempfile

MASK64 = (1 << 64) - 1


class Rng:
    """splitmix64: deterministic across Python versions and platforms."""

    def __init__(self, seed):
        self.state = seed & MASK64

    def next_u64(self):
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK64
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK64
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK64
        return z ^ (z >> 31)

    def range(self, n):
        return self.next_u64() % n

    def choice(self, seq):
        return seq[self.range(len(seq))]

    def chance(self, num, den):
        return self.range(den) < num

    def shuffle(self, seq):
        seq = list(seq)
        for i in range(len(seq) - 1, 0, -1):
            j = self.range(i + 1)
            seq[i], seq[j] = seq[j], seq[i]
        return seq


# integer types usable in declarations; the number is size_of in bytes.
TYPE_POOL = [
    ("u8", 1), ("i8", 1), ("u16", 2), ("i16", 2),
    ("u32", 4), ("i32", 4), ("u64", 8), ("i64", 8),
    ("u16be", 2), ("u32le", 4),
]


def align_up(v, a):
    return (v + a - 1) // a * a


def struct_size(ta):
    """size_of(struct { a: Ta, b: u16 }) for an integer type Ta."""
    off_b = align_up(ta, 2)
    total = off_b + 2
    return align_up(total, max(ta, 2))


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.units = []        # (kind, [lines]) at file scope
        self.kvals = []        # (name, text, value) integer constants
        self.bvals = []        # (name, value) boolean constants
        self.gid = 0
        self.seen_gids = []
        self.cur_gid = -1
        self.info = {}         # gid -> active-branch facts
        self.flat = {}         # "MG<g>" / "WG<g>" -> active value
        self.ctx = []          # stack of branch-local name -> value
        self.top_procs = []    # gids of top-level groups with a PG proc
        self.probes = []       # (index, result) for probe procs
        self.print_specs = []  # (sortkey, odin_line, expected_line, unit_id)
        self.main_lines = []
        self.expected = []
        self.uid = 0
        self.spec_uid = -1
        self.plocal = 0

    # -- small helpers ------------------------------------------------------
    def next_uid(self):
        u = self.uid
        self.uid += 1
        return u

    def unit(self, kind, lines, uid=None):
        if uid is None:
            uid = self.next_uid()
        self.units.append((uid, kind, list(lines)))
        return uid

    def next_gid(self):
        g = self.gid
        self.gid += 1
        self.seen_gids.append(g)
        return g

    def lookup(self, name):
        for d in reversed(self.ctx):
            if name in d:
                return d[name]
        return self.flat.get(name)

    def spec(self, key, odin, expected):
        self.print_specs.append((key, odin, expected, self.spec_uid))

    # -- constants ----------------------------------------------------------
    def gen_consts(self):
        r = self.rng
        n = 5 + r.range(5)
        for i in range(n):
            if not self.kvals or r.chance(1, 4):
                v = r.range(10)
                text = str(v)
            else:
                a = r.choice(self.kvals)
                b = r.choice(self.kvals)
                op = r.choice(["+", "+", "-", "*", "%", "/"])
                if op == "-":
                    hi, lo = (a, b) if a[2] >= b[2] else (b, a)
                    text = "%s - %s" % (hi[0], lo[0])
                    v = hi[2] - lo[2]
                elif op in ("%", "/"):
                    if b[2] == 0:
                        text = "%s + %s" % (a[0], b[0])
                        v = a[2] + b[2]
                    else:
                        text = "%s %s %s" % (a[0], op, b[0])
                        v = a[2] % b[2] if op == "%" else a[2] // b[2]
                elif op == "*":
                    if a[2] * b[2] > 100000:
                        text = "(%s * %s) %% 89" % (a[0], b[0])
                        v = (a[2] * b[2]) % 89
                    else:
                        text = "%s * %s" % (a[0], b[0])
                        v = a[2] * b[2]
                else:
                    text = "%s + %s" % (a[0], b[0])
                    v = a[2] + b[2]
            name = "K%d" % i
            self.kvals.append((name, text, v))
            self.unit("const", ["%s :: %s" % (name, text)])
            self.flat[name] = v
        for i in range(2 + r.range(2)):
            ctext, cval = self.gen_cond()
            name = "B%d" % i
            self.bvals.append((name, cval))
            self.unit("const", ["%s :: %s" % (name, ctext)])
            self.flat[name] = cval

    # -- conditions ---------------------------------------------------------
    def gen_cond(self, depth=0):
        r = self.rng
        kinds = ["k", "k", "k", "builtin"]
        if self.bvals:
            kinds += ["b", "b"]
        marker_ids = [h for h in self.seen_gids
                      if h < self.cur_gid and self.lookup("MG%d" % h) is not None]
        if marker_ids:
            kinds += ["marker", "marker"]
        if [h for h in marker_ids if self.lookup("WG%d" % h) is not None]:
            kinds.append("witness")
        if any(nm.startswith("LG") for d in self.ctx for nm in d):
            kinds.append("local")
        if depth < 2:
            kinds += ["and", "or", "not"]
        kind = r.choice(kinds)
        if kind == "k":
            return self.cond_k()
        if kind == "b":
            name, val = r.choice(self.bvals)
            return name, val
        if kind == "builtin":
            return r.choice([
                ("(ODIN_OS == .Linux)", True),
                ("(ODIN_OS == .Windows)", False),
                ("(ODIN_OS != .Linux)", False),
                ("(ODIN_ARCH == .amd64)", True),
                ("(ODIN_ARCH == .arm64)", False),
                ("(ODIN_ENDIAN == .Little)", True),
            ])
        if kind == "marker":
            h = r.choice(marker_ids)
            m = self.lookup("MG%d" % h)
            shape = r.range(3)
            if shape == 0:
                mask = 0xff
                t = r.range(256)
            elif shape == 1:
                mask = 0xf
                t = r.range(16)
            else:
                mask = 0xff00
                t = r.choice([m & mask, 0x100, 0x200])
            return ("((MG%d & 0x%x) == 0x%x)" % (h, mask, t),
                    (m & mask) == t)
        if kind == "witness":
            h = r.choice(marker_ids)
            w = self.lookup("WG%d" % h)
            t = r.choice([w, w, r.range(12)])
            return "(WG%d == %d)" % (h, t), w == t
        if kind == "local":
            names = [nm for d in self.ctx for nm in d if nm.startswith("LG")]
            nm = r.choice(names)
            v = self.lookup(nm)
            t = r.choice([v, v, r.range(12)])
            return "(%s == %d)" % (nm, t), v == t
        if kind == "and":
            a = self.gen_cond(depth + 1)
            b = self.gen_cond(depth + 1)
            return "(%s && %s)" % (a[0], b[0]), (a[1] and b[1])
        if kind == "or":
            a = self.gen_cond(depth + 1)
            b = self.gen_cond(depth + 1)
            return "(%s || %s)" % (a[0], b[0]), (a[1] or b[1])
        a = self.gen_cond(depth + 1)
        return "(!%s)" % a[0], not a[1]

    def cond_k(self):
        r = self.rng
        a = r.choice(self.kvals)
        if r.chance(1, 2):
            b = r.choice(self.kvals)
            op = r.choice(["<", ">", "==", "!=", "<=", ">="])
            val = {"<": a[2] < b[2], ">": a[2] > b[2], "==": a[2] == b[2],
                   "!=": a[2] != b[2], "<=": a[2] <= b[2], ">=": a[2] >= b[2]}[op]
            return "(%s %s %s)" % (a[0], op, b[0]), val
        c = r.range(5) + 1
        c2 = r.range(7)
        m = r.range(7) + 2
        lhs = (a[2] * c + c2) % m
        t = lhs if r.chance(1, 2) else (lhs + 1) % m
        return ("((%s * %d + %d) %% %d == %d)" % (a[0], c, c2, m, t),
                lhs == t)

    # -- groups -------------------------------------------------------------
    def random_shape(self, depth):
        r = self.rng
        shape = {
            "type": r.chance(1, 2),
            "proc": r.chance(1, 2),
            "global": r.chance(1, 3),
            "struct": r.chance(1, 3),
            "alen": depth == 0 and r.chance(1, 4),
            "nested": depth == 0 and r.chance(1, 2),
            "poison": r.chance(2, 3),
            "cg": r.chance(1, 2),
        }
        if depth > 0 and not (shape["type"] or shape["proc"] or shape["global"]
                              or shape["struct"]):
            shape["type"] = True
        return shape

    def gen_group_top(self):
        gid = self.next_gid()
        uid = self.next_uid()
        self.spec_uid = uid
        shape = self.random_shape(0)
        nested = None
        if shape["nested"]:
            inner_gid = self.next_gid()
            inner_shape = self.random_shape(1)
            inner_shape["nested"] = False
            inner_shape["alen"] = False
            nested = (inner_gid, inner_shape)
        lines = self.gen_group_copy(gid, shape, nested, 0, True, "")
        if shape["alen"]:
            lines.append("")
            lines.append("Arr%d: [AG%d]u8" % (gid, gid))
            self.unit("group%d" % gid, lines, uid)
            self.spec(("g", gid, 9),
                      'fmt.printf("A%02d %%d\\n", len(Arr%d))' % (gid, gid),
                      "A%02d %d" % (gid, self.info[gid]["alen"]))
        else:
            self.unit("group%d" % gid, lines, uid)

    def gen_group_copy(self, gid, shape, nested, depth, live, indent):
        r = self.rng
        old_cur = self.cur_gid
        self.cur_gid = gid
        n = 1 + r.range(3)
        conds = [self.gen_cond() for _ in range(n)]
        active = n
        for b, (_, v) in enumerate(conds):
            if v:
                active = b
                break
        lines = []
        for b in range(n + 1):
            if b == 0:
                lines.append(indent + "when %s {" % conds[0][0])
            elif b < n:
                lines.append(indent + "} else when %s {" % conds[b][0])
            else:
                lines.append(indent + "} else {")
            blive = live and b == active
            lines.extend(self.gen_branch(gid, b, shape, nested, depth, blive,
                                         indent + "\t"))
        lines.append(indent + "}")
        self.cur_gid = old_cur
        return lines

    def gen_branch(self, gid, b, shape, nested, depth, live, indent):
        r = self.rng
        marker = ((gid + 1) << 8) | (b + 1)
        witness = (gid * 7 + b * 3 + 1) % 10
        ctx = {"MG%d" % gid: marker, "WG%d" % gid: witness,
               "LG%d" % gid: witness}
        self.ctx.append(ctx)
        lines = []
        lines.append("%sMG%d :: u64(0x%04x)" % (indent, gid, marker))
        lines.append("%sWG%d :: int(%d)" % (indent, gid, witness))
        lines.append("%sLG%d :: int(%d)" % (indent, gid, witness))
        info = {"marker": marker, "witness": witness}
        if shape["type"]:
            tname, tsize = r.choice(TYPE_POOL)
            lines.append("%sTG%d :: %s" % (indent, gid, tname))
            info["type_size"] = tsize
        if shape["proc"]:
            fn = (lambda x, m=marker: (x ^ m) & MASK64)
            lines.append("%sPG%d :: proc(x: u64) -> u64 {" % (indent, gid))
            lines.append("%s\treturn x ~ u64(0x%04x)" % (indent, marker))
            lines.append("%s}" % indent)
            info["proc"] = fn
        if shape["global"]:
            gval = (marker * 3 + 1) & 0xffff
            lines.append("%sVG%d: u64 = 0x%04x" % (indent, gid, gval))
            info["global"] = gval
        if shape["struct"]:
            tname, tsize = r.choice(TYPE_POOL)
            lines.append("%sSG%d :: struct { a: %s, b: u16 }" % (indent, gid, tname))
            info["struct_size"] = struct_size(tsize)
        if shape["alen"]:
            n2 = 2 + r.range(5)
            lines.append("%sAG%d :: %d" % (indent, gid, n2))
            info["alen"] = n2
        if depth == 0 and shape["proc"] and shape["cg"] and self.top_procs:
            h = r.choice(self.top_procs)
            fn_h = self.info[h]["proc"]
            fn_g = info["proc"]
            lines.append("%sCG%d :: proc(x: u64) -> u64 {" % (indent, gid))
            lines.append("%s\treturn PG%d(x) ~ PG%d(x + 1)" % (indent, gid, h))
            lines.append("%s}" % indent)
            info["cg_value"] = fn_g(0x1234) ^ fn_h(0x1235)
        if nested is not None:
            igid, ishape = nested
            lines.extend(self.gen_group_copy(igid, ishape, None, depth + 1,
                                             live, indent))
        if not live and shape["poison"]:
            if r.chance(1, 2):
                lines.append("%spoison_%d_%d :: proc() -> u64 { return missing_%d_%d }"
                             % (indent, gid, b, gid, b))
            else:
                lines.append("%sPBAD_%d_%d :: struct { a: u8, b: no_such_type_%d_%d }"
                             % (indent, gid, b, gid, b))
        self.ctx.pop()
        if live:
            self.info[gid] = info
            self.flat["MG%d" % gid] = marker
            self.flat["WG%d" % gid] = witness
            if depth == 0 and shape["proc"]:
                self.top_procs.append(gid)
            self.spec(("g", gid, 0),
                      'fmt.printf("G%02d %%x\\n", MG%d)' % (gid, gid),
                      "G%02d %x" % (gid, marker))
            if "type_size" in info:
                self.spec(("g", gid, 1),
                          'fmt.printf("T%02d %%d\\n", size_of(TG%d))' % (gid, gid),
                          "T%02d %d" % (gid, info["type_size"]))
            if "proc" in info:
                pv = info["proc"](0x1234)
                self.spec(("g", gid, 2),
                          'fmt.printf("P%02d %%x\\n", PG%d(0x1234))' % (gid, gid),
                          "P%02d %x" % (gid, pv))
            if "cg_value" in info:
                self.spec(("g", gid, 3),
                          'fmt.printf("C%02d %%x\\n", CG%d(0x1234))' % (gid, gid),
                          "C%02d %x" % (gid, info["cg_value"]))
            if "global" in info:
                self.spec(("g", gid, 4),
                          'fmt.printf("V%02d %%x\\n", VG%d)' % (gid, gid),
                          "V%02d %x" % (gid, info["global"]))
            if "struct_size" in info:
                self.spec(("g", gid, 5),
                          'fmt.printf("S%02d %%d\\n", size_of(SG%d))' % (gid, gid),
                          "S%02d %d" % (gid, info["struct_size"]))
        return lines

    # -- probe procedures (when in procedure scope) -------------------------
    def gen_probes(self):
        for idx in range(1 + self.rng.range(2)):
            r = self.rng
            name = "probe%d" % idx
            uid = self.next_uid()
            self.spec_uid = uid
            lines = ["%s :: proc(x: u64) -> u64 {" % name, "\tr := x"]
            rv, body = self.probe_when(0, 0x10, "\t")
            lines.extend(body)
            lines.append("\treturn r")
            lines.append("}")
            self.unit("probe%d" % idx, lines, uid)
            self.probes.append((idx, rv))
            self.spec(("p", idx, 0),
                      'fmt.printf("Q%02d %%x\\n", %s(0x10))' % (idx, name),
                      "Q%02d %x" % (idx, rv))

    def probe_when(self, depth, rv, indent):
        r = self.rng
        n = 1 + r.range(2)
        conds = [self.gen_cond() for _ in range(n)]
        active = n
        for b, (_, v) in enumerate(conds):
            if v:
                active = b
                break
        lines = []
        for b in range(n + 1):
            if b == 0:
                lines.append(indent + "when %s {" % conds[0][0])
            elif b < n:
                lines.append(indent + "} else when %s {" % conds[b][0])
            else:
                lines.append(indent + "} else {")
            if b == active:
                rv, body = self.probe_body(depth, rv, indent + "\t")
                lines.extend(body)
            elif r.chance(1, 2):
                lines.append("%spoison_local_%d_%d += 1" % (indent, depth, b))
        lines.append(indent + "}")
        return rv, lines

    def probe_body(self, depth, rv, indent):
        r = self.rng
        lines = []
        for step in range(1 + r.range(3)):
            kind = r.range(9 if depth < 2 else 7)
            if kind == 0:
                v = r.next_u64() & 0xffff
                lines.append("%sr += 0x%x" % (indent, v))
                rv = (rv + v) & MASK64
            elif kind == 1:
                v = r.next_u64() & 0xffff
                lines.append("%sr ~= 0x%x" % (indent, v))
                rv ^= v
            elif kind == 2:
                c = 3 + r.range(5)
                lines.append("%sr *= %d" % (indent, c))
                rv = (rv * c) & MASK64
            elif kind == 3:
                lines.append("%sr <<= 1" % indent)
                rv = (rv << 1) & MASK64
            elif kind == 4:
                nm = "LC%d_%d_%d" % (depth, step, self.plocal)
                self.plocal += 1
                v = r.next_u64() & 0xffff
                lines.append("%s%s :: u64(0x%x)" % (indent, nm, v))
                lines.append("%sr += %s" % (indent, nm))
                rv = (rv + v) & MASK64
            elif kind == 5:
                nm = "LT%d_%d_%d" % (depth, step, self.plocal)
                lv = "lt%d_%d_%d" % (depth, step, self.plocal)
                self.plocal += 1
                lines.append("%s%s :: struct { a: u16, b: u8 }" % (indent, nm))
                lines.append("%s%s: %s" % (indent, lv, nm))
                lines.append("%sr += u64(size_of(%s)) + u64(%s.a)"
                             % (indent, nm, lv))
                rv = (rv + 4) & MASK64
            elif kind == 6:
                if not self.top_procs:
                    lines.append("%sr ~= 0x5" % indent)
                    rv ^= 0x5
                    continue
                h = r.choice(self.top_procs)
                lines.append("%sr = PG%d(r)" % (indent, h))
                rv = self.info[h]["proc"](rv)
            else:
                nm = "LP%d_%d_%d" % (depth, step, self.plocal)
                self.plocal += 1
                v = r.next_u64() & 0xffff
                lines.append("%s%s :: proc(v: u64) -> u64 { return v ~ 0x%x }"
                             % (indent, nm, v))
                lines.append("%sr = %s(r)" % (indent, nm))
                rv ^= v
                if depth < 2:
                    rv, nested = self.probe_when(depth + 1, rv, indent)
                    lines.extend(nested)
        return rv, lines

    # -- type-position whens ------------------------------------------------
    def gen_ternaries(self):
        for idx in range(2 + self.rng.range(2)):
            r = self.rng
            uid = self.next_uid()
            self.spec_uid = uid
            cond = self.gen_cond()
            unit = []
            key = 0
            # ternary when as a type alias
            t1, s1 = r.choice(TYPE_POOL)
            t2, s2 = r.choice(TYPE_POOL)
            unit.append("TW%d :: %s when %s else %s" % (idx, t1, cond[0], t2))
            self.spec(("t", idx, key),
                      'fmt.printf("W%02d %%d\\n", size_of(TW%d))' % (idx, idx),
                      "W%02d %d" % (idx, s1 if cond[1] else s2))
            key += 1
            # ternary when as an enum member value
            c2 = self.gen_cond()
            va, vb = 1 + r.range(19), 1 + r.range(19)
            vc, vd = 1 + r.range(19), 1 + r.range(19)
            unit.append("EW%d :: enum u8 {" % idx)
            unit.append("\ta = %d when %s else %d," % (va, cond[0], vb))
            unit.append("\tb = %d when %s else %d," % (vc, c2[0], vd))
            unit.append("}")
            ea = va if cond[1] else vb
            eb = vc if c2[1] else vd
            self.spec(("t", idx, key),
                      'fmt.printf("E%02d %%d %%d\\n", u8(EW%d.a), u8(EW%d.b))'
                      % (idx, idx, idx),
                      "E%02d %d %d" % (idx, ea, eb))
            key += 1
            # ternary when as a constant value
            c3 = self.gen_cond()
            ca, cb = r.range(100), r.range(100)
            unit.append("XW%d :: %d when %s else %d" % (idx, ca, c3[0], cb))
            self.spec(("t", idx, key),
                      'fmt.printf("X%02d %%d\\n", XW%d)' % (idx, idx),
                      "X%02d %d" % (idx, ca if c3[1] else cb))
            key += 1
            # when-selected alias used in a struct / union / proc type
            c4 = self.gen_cond()
            at_pool = [tp for tp in TYPE_POOL if tp[0] != "u64"]
            at1, as1 = r.choice(at_pool)
            at2, as2 = r.choice(at_pool)
            unit.append("TA%d :: %s when %s else %s" % (idx, at1, c4[0], at2))
            unit.append("SW%d :: struct { f: TA%d, g: u16 }" % (idx, idx))
            unit.append("UW%d :: union { TA%d, u64 }" % (idx, idx))
            unit.append("PW%d :: proc(v: TA%d) -> u64 { return u64(v) + 1 }"
                        % (idx, idx))
            asz = as1 if c4[1] else as2
            usz = max(asz, 8) + max(asz, 8)  # union size = max size + max align
            self.spec(("t", idx, key),
                      'fmt.printf("Y%02d %%d %%d\\n", size_of(SW%d), size_of(UW%d))'
                      % (idx, idx, idx),
                      "Y%02d %d %d" % (idx, struct_size(asz), usz))
            self.spec(("t", idx, key + 1),
                      'fmt.printf("Z%02d %%x\\n", PW%d(0x5))' % (idx, idx),
                      "Z%02d %x" % (idx, 6))
            key += 2
            self.unit("ternary%d" % idx, unit, uid)

    # -- when without else --------------------------------------------------
    def gen_noelse(self):
        if not self.rng.chance(2, 3):
            return
        gid = self.next_gid()
        uid = self.next_uid()
        self.spec_uid = uid
        cond = self.gen_cond()
        marker = ((gid + 1) << 8) | 0xAA
        lines = ["when %s {" % cond[0],
                 "\tNE%d :: u64(0x%04x)" % (gid, marker),
                 "}"]
        self.unit("noelse%d" % gid, lines, uid)
        if cond[1]:
            self.spec(("n", gid, 0),
                      'fmt.printf("N%02d %%x\\n", NE%d)' % (gid, gid),
                      "N%02d %x" % (gid, marker))

    # -- main ---------------------------------------------------------------
    def gen_main(self):
        specs = sorted(self.print_specs, key=lambda t: t[0])
        body = ["main :: proc() {"]
        exp = []
        for _, odin, expected, uid in specs:
            body.append("// unit %d print" % uid)
            body.append("\t" + odin)
            exp.append(expected)
        body.append("}")
        self.main_lines = ["package main", "", 'import "core:fmt"', ""] + body
        self.expected = exp

    # -- files --------------------------------------------------------------
    def distribute(self):
        r = self.rng
        nf = 2 + r.range(3)
        names = ["f%d.odin" % i for i in range(nf)]
        files = {nm: ["package main", ""] for nm in names}
        units = r.shuffle(self.units)
        for uid, kind, lines in units:
            nm = names[r.range(nf)]
            files[nm].append("// unit %d %s" % (uid, kind))
            files[nm].extend(lines)
            files[nm].append("")
        files["main.odin"] = self.main_lines
        out = {}
        for nm, lines in files.items():
            out[nm] = "\n".join(lines) + "\n"
        return out, "\n".join(self.expected) + ("\n" if self.expected else "")

    # -- driver -------------------------------------------------------------
    def gen(self):
        self.gen_consts()
        for _ in range(4 + self.rng.range(3)):
            self.gen_group_top()
        self.gen_probes()
        self.gen_ternaries()
        self.gen_noelse()
        self.gen_main()
        return self.distribute()


def gen_pkg(seed):
    return Gen(seed).gen()


# -- differential harness ---------------------------------------------------

def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return (p.returncode,
                p.stdout.decode("utf-8", "replace"),
                p.stderr.decode("utf-8", "replace"))
    except subprocess.TimeoutExpired:
        return ("timeout", "", "")


def build_and_run(odinc, pkgdir, out, backend, env, build_timeout, run_timeout):
    cmd = [odinc, "build", pkgdir, "-o", out, "-no-cache"]
    if backend != "direct":
        cmd.append("-backend:" + backend)
    code, stdout, stderr = run_cmd(cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def write_pkg(files, directory):
    os.makedirs(directory, exist_ok=True)
    for name, text in files.items():
        with open(os.path.join(directory, name), "w") as f:
            f.write(text)


def classify(res, expected):
    o = res["oracle"]
    d = res["direct"]
    s = res["ssa"]
    if o is not None and (o[0] == "build-fail" or o[0] == "timeout"):
        return "INVALID"
    if d[0] == "build-fail" or s[0] == "build-fail":
        return "REJECT"
    if d[0] == "timeout" or s[0] == "timeout":
        return "TIMEOUT"
    if (d[0], d[1]) != (s[0], s[1]):
        return "BACKEND"
    if o is not None and (d[0], d[1]) != (o[0], o[1]):
        return "VALUE"
    if o is not None and expected is not None and o[1] != expected:
        return "GENERATOR"
    return None


def one_seed(seed, opts, workdir):
    pkgdir = os.path.join(workdir, "seed_%d" % seed)
    files, expected = gen_pkg(seed)
    write_pkg(files, pkgdir)
    with open(os.path.join(pkgdir, ".expected"), "w") as f:
        f.write(expected)
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    res = {}
    for backend in ("direct", "ssa"):
        out = os.path.join(pkgdir, "out_" + backend)
        res[backend] = build_and_run(opts.odinc, pkgdir, out, backend, env,
                                    opts.build_timeout, opts.run_timeout)
    if opts.oracle:
        out = os.path.join(pkgdir, "out_oracle")
        code, so, se = run_cmd([opts.oracle, "build", pkgdir, "-out:" + out],
                              opts.build_timeout, env)
        if code == 0:
            res["oracle"] = run_cmd([out], opts.run_timeout, env)
        else:
            res["oracle"] = ("build-fail", code, (so + se)[-2000:])
    else:
        res["oracle"] = None
    status = classify(res, expected)
    return seed, status, res, expected, pkgdir


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return (i, la[i] if i < len(la) else "<missing>",
                lb[i] if i < len(lb) else "<missing>")
    return None


def report(seed, status, res, expected, pkgdir):
    d, s, o = res["direct"], res["ssa"], res["oracle"]
    print("seed %d: %s" % (seed, status))
    if status in ("REJECT", "TIMEOUT"):
        for name, out in (("direct", d), ("ssa", s)):
            if out[0] == "build-fail" or out[0] == "timeout":
                print("  %s: %r %s" % (name, out[0], out[2][-600:].replace("\n", "\n    ")))
        if o is not None and o[0] == 0:
            print("  oracle builds and runs fine")
    else:
        if d[0] == 0 and s[0] == 0:
            diff = first_diff_lines(d[1], s[1])
            if diff:
                print("  first direct/SSA diff at line %d:\n    direct: %s\n    ssa:    %s"
                      % diff)
        if o is not None and o[0] == 0:
            for name, out in (("direct", d), ("ssa", s)):
                if out[0] == 0:
                    diff = first_diff_lines(out[1], o[1])
                    if diff is None:
                        print("  oracle: %s matches the oracle" % name)
                    else:
                        print("  oracle: %s differs at line %d:\n    %s: %s\n    oracle: %s"
                              % (name, diff[0], name, diff[1], diff[2]))
            diff = first_diff_lines(o[1], expected)
            if diff:
                print("  GENERATOR: oracle differs from expected at line %d: %s vs %s"
                      % diff)
    print("  package kept at %s" % pkgdir)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="when_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    counts = {}
    bad = 0
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, status, res, expected, pkgdir = fut.result()
            done += 1
            if status is None:
                counts["clean"] = counts.get("clean", 0) + 1
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            counts[status] = counts.get(status, 0) + 1
            if status not in ("INVALID", "GENERATOR"):
                bad += 1
            report(seed, status, res, expected, pkgdir)
    summary = ", ".join("%d %s" % (v, k) for k, v in sorted(counts.items()))
    print("%d seeds run from %d: %s (work dir %s)" % (
        done, opts.sweep, summary or "all clean", keep))
    return 1 if bad else 0


# -- minimization -----------------------------------------------------------

UNIT_RE = re.compile(r"^// unit (\d+) ")


def load_units(pkgdir):
    """Split a package into (preamble, units, trailer) per file.  Units carry
    the id of the generator unit they belong to; the same id may appear in
    several files (a declaration and the main print lines that use it), so
    removing an id removes all of them together."""
    files = {}
    for name in sorted(os.listdir(pkgdir)):
        if not name.endswith(".odin"):
            continue
        lines = open(os.path.join(pkgdir, name)).read().split("\n")
        preamble = []
        units = []
        cur = None
        for line in lines:
            m = UNIT_RE.match(line)
            if m:
                if cur is not None:
                    units.append(cur)
                cur = [int(m.group(1)), [line]]
            elif cur is not None:
                cur[1].append(line)
            else:
                preamble.append(line)
        trailer = []
        if cur is not None:
            # the unit runs until the next marker; the file's closing lines
            # (e.g. the final `}` of main) are a trailer that is never removed
            while cur[1] and cur[1][-1].strip() == "":
                trailer.insert(0, cur[1].pop())
            if name == "main.odin":
                # detach the closing brace of main
                for i in range(len(cur[1]) - 1, -1, -1):
                    if cur[1][i] == "}":
                        trailer = cur[1][i:] + trailer
                        cur[1] = cur[1][:i]
                        break
            units.append(cur)
        files[name] = (preamble, units, trailer)
    return files


def render_units(files, keep_ids):
    out = {}
    for name, (preamble, units, trailer) in files.items():
        lines = list(preamble)
        for uid, ulines in units:
            if uid in keep_ids:
                lines.extend(ulines)
        lines.extend(trailer)
        out[name] = "\n".join(lines)
    return out


def load_line_slots(pkgdir):
    """Split a package into fixed (preamble/trailer) text and a flat list of
    removable lines, so a line-level ddmin can drop arbitrary lines while the
    package structure stays intact."""
    files = load_units(pkgdir)
    fixed = {}
    slots = []
    for name, (preamble, units, trailer) in files.items():
        fixed[name] = (preamble, trailer)
        for _, ulines in units:
            for ln in ulines:
                slots.append((name, ln))
    return fixed, slots


def render_slots(fixed, slots, keep_ids):
    out = {}
    for name, (preamble, trailer) in fixed.items():
        lines = list(preamble)
        for i, (fname, ln) in enumerate(slots):
            if fname == name and i in keep_ids:
                lines.append(ln)
        lines.extend(trailer)
        out[name] = "\n".join(lines)
    return out


def signature(status, res):
    """A stable fingerprint of a divergence, used by the minimizer so that
    reduction cannot drift to a different failure of the same class."""
    if status == "REJECT":
        for out in (res["direct"], res["ssa"]):
            if out[0] == "build-fail":
                for line in out[2].splitlines():
                    if "error:" in line:
                        return line.split("error:", 1)[1].strip()
        return None
    return None


def minimize(opts):
    pkgdir = opts.minimize.rstrip("/")
    files = load_units(pkgdir)
    all_ids = sorted(uid for _, (_, units, _) in files.items() for uid, _ in units)
    expected = None
    # The package's .expected pins the *original* program's output; a reduced
    # package legitimately prints something else, so it only gates the sweep.
    workdir = tempfile.mkdtemp(prefix="when_min_",
                              dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root

    def run_pkg(texts, tag):
        d = os.path.join(workdir, tag)
        if os.path.isdir(d):
            for nm in os.listdir(d):
                os.unlink(os.path.join(d, nm))
        os.makedirs(d, exist_ok=True)
        for name, text in texts.items():
            with open(os.path.join(d, name), "w") as f:
                f.write(text)
        res = {}
        for backend in ("direct", "ssa"):
            out = os.path.join(d, "out_" + backend)
            res[backend] = build_and_run(opts.odinc, d, out, backend, env,
                                        opts.build_timeout, opts.run_timeout)
        if opts.oracle:
            out = os.path.join(d, "out_oracle")
            code, so, se = run_cmd([opts.oracle, "build", d, "-out:" + out],
                                  opts.build_timeout, env)
            if code == 0:
                res["oracle"] = run_cmd([out], opts.run_timeout, env)
            else:
                res["oracle"] = ("build-fail", code, (so + se)[-2000:])
        else:
            res["oracle"] = None
        return res

    base = run_pkg(render_units(files, set(all_ids)), "base")
    base_status = classify(base, expected)
    base_sig = signature(base_status, base)

    def still(status, res):
        return (status is not None and status == base_status
                and signature(status, res) == base_sig)

    if base_status is None:
        print("the package does not diverge: nothing to minimize")
        return 1
    print("minimizing %s divergence" % base_status)

    keep = set(all_ids)
    chunk = max(1, len(all_ids) // 2)
    while chunk >= 1:
        i = 0
        removed = False
        ids = sorted(keep)
        while i < len(ids):
            trial = keep - set(ids[i:i + chunk])
            res = run_pkg(render_units(files, trial), "trial")
            if still(classify(res, expected), res):
                keep = trial
                removed = True
                ids = sorted(keep)
            else:
                i += chunk
        if not removed:
            chunk //= 2

    final = render_units(files, keep)
    outdir = opts.out or (pkgdir + ".min")
    write_pkg(final, outdir)
    print("minimized package written to %s (%d of %d units kept)"
          % (outdir, len(keep), len(all_ids)))

    # Phase 2: line-level ddmin over the kept units' lines.  Unit removal is
    # coarse (a declaration and its prints move together), lines let the
    # conditions, branches and bodies shrink individually while the same
    # divergence signature must persist.
    if opts.no_lines:
        return 0
    fixed, slots = load_line_slots(outdir)
    keep2 = set(range(len(slots)))
    chunk = max(1, len(slots) // 2)
    while chunk >= 1:
        i = 0
        removed = False
        ids = sorted(keep2)
        while i < len(ids):
            trial = keep2 - set(ids[i:i + chunk])
            res = run_pkg(render_slots(fixed, slots, trial), "trial2")
            if still(classify(res, expected), res):
                keep2 = trial
                removed = True
                ids = sorted(keep2)
            else:
                i += chunk
        if not removed:
            chunk //= 2
    final2 = render_slots(fixed, slots, keep2)
    write_pkg(final2, outdir)
    print("line-minimized package written to %s (%d of %d lines kept)"
          % (outdir, len(keep2), len(slots)))
    return 0


# -- CLI --------------------------------------------------------------------

def main(argv):
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, help="print the package for this seed")
    ap.add_argument("--out", help="write the package here instead of stdout")
    ap.add_argument("--sweep", type=int, help="first seed of a differential sweep")
    ap.add_argument("--count", type=int, default=20,
                    help="number of seeds to sweep (default 20)")
    ap.add_argument("--minimize", help="ddmin a diverging package directory")
    ap.add_argument("--odinc", default=os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary used to classify divergences")
    ap.add_argument("--keep", help="directory for generated packages of a sweep")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--build-timeout", type=float, default=120)
    ap.add_argument("--run-timeout", type=float, default=30)
    ap.add_argument("--no-lines", action="store_true",
                    help="minimize: stop after unit removal (skip line ddmin)")
    ap.add_argument("--verbose", action="store_true")
    opts = ap.parse_args(argv)
    if opts.minimize:
        return minimize(opts)
    if opts.sweep is not None:
        return sweep(opts)
    seed = opts.seed if opts.seed is not None else 0
    files, expected = gen_pkg(seed)
    if opts.out:
        write_pkg(files, opts.out)
        with open(os.path.join(opts.out, ".expected"), "w") as f:
            f.write(expected)
    else:
        for name in sorted(files):
            sys.stdout.write("// ==== %s ====\n" % name)
            sys.stdout.write(files[name])
        sys.stdout.write("// ==== expected stdout ====\n")
        sys.stdout.write(expected)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
