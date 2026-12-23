#!/usr/bin/env python3
"""Deterministic #soa/#simd layout differential generator for the odinc backends.

#soa and #simd are the compiler's most layout-sensitive features (column
storage, split fields, wide memory values, swizzles), so this generator
produces small self-contained Odin programs that mix them and prints a hex
digest of the whole state after every mutation, plus a final per-field dump.
Any stdout or exit-code difference between -backend:direct, -backend:ssa and
the official compiler is a finding.

Each seed deterministically (a local splitmix64 PRNG, no dependence on
Python's random module) picks:

  - an #soa element struct V with mixed field types: i32/f32/u8 always, plus
    a fixed array of i16/u8/f32, a small nested struct (sometimes marked
    #soa_split), and random extra u64/i64/u16/i8 and f64 fields, and sometimes
    a #simd field - in a shuffled declaration order;
  - four simd vector families FV (#simd[N]f32), IV (#simd[N]i32),
    BV (#simd[N]u8) and UV (#simd[N]u32), each with its own lane count from
    {1, 2, 4, 8, 16};
  - a shuffled subset of the operation menu.

#soa operations: append (single, multi, spread), element field arithmetic at
a runtime index (including array lanes under #soa_split, nested struct fields
and #simd columns), column-slice reads/writes (scalar, array and #simd
columns), array-lane swizzle reads/stores, value and `&` loops,
pointer-to-#soa iteration (by value and by reference), fixed #soa arrays,
element pointers (`ep.a`, `ep^`), whole-element swap and assignment,
fixed-capacity dynamic #soa arrays, make + element copy, #soa slices,
`#reverse` loops, and helper procedures taking #soa by value and by pointer.

#simd operations: arithmetic between vectors, unary operators, constant lane
extraction (simd.extract), swizzles, shuffles, transmute round trips
(simd <-> array), stores/loads through pointers and struct fields, arrays of
vectors iterated by value and by `&`, per-lane shifts (simd.shl/shr),
comparisons, and #simd columns of the #soa struct.

usage:
  tools/soa_simd_diff_gen.py --seed 200               # print the program
  tools/soa_simd_diff_gen.py --sweep 0 --count 500 --oracle /path/odin
  tools/soa_simd_diff_gen.py --minimize prog.odin

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout, compares exit code and stdout,
and - when --oracle is given - builds the official compiler's binary for
every seed too, so all three must agree.  Diverging programs are kept under
--keep for minimization and classified as "odinc wrong" (the oracle matches
one backend) or "oracle oddity"/"all differ".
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

    def shuffle(self, seq):
        seq = list(seq)
        for i in range(len(seq) - 1, 0, -1):
            j = self.range(i + 1)
            seq[i], seq[j] = seq[j], seq[i]
        return seq


FLOAT_POOL = ["f32", "f64"]
FLOAT_LITERALS = ["0.0", "1.0", "-1.0", "0.5", "-0.5", "1.5", "2.5",
                  "-2.25", "0.25", "4.0", "-3.5", "100.0", "-0.75", "8.0"]
SIMD_LANES = [1, 2, 4, 8, 16]


def type_signed(t):
    return t[0] == "i"


def int_literal(rng, typ):
    """A small value representable in every integer type of >= 8 bits."""
    if not type_signed(typ):
        return rng.range(201)
    return rng.range(201) - 100


def mix_lines(expr, field, indent):
    """Odin lines mixing one V field (accessed as `expr`) into the u32 `d`."""
    pad = "\t" * indent
    kind = field["kind"]
    out = []
    if kind == "int":
        out.append("%sd = mix(d, u64(%s))" % (pad, expr))
    elif kind == "float":
        if field["typ"] == "f32":
            out.append("%sd = mix(d, u64(transmute(u32)(%s)))" % (pad, expr))
        else:
            out.append("%sd = mix(d, transmute(u64)(%s))" % (pad, expr))
    elif kind == "array":
        out.append("%sfor k in 0 ..< %d {" % (pad, field["len"]))
        elt = {"kind": "float", "typ": field["typ"]} if field["typ"] in FLOAT_POOL \
            else {"kind": "int", "typ": field["typ"]}
        out.extend(mix_lines("%s[k]" % expr, elt, indent + 1))
        out.append("%s}" % pad)
    elif kind == "struct":
        for sub in field["subs"]:
            out.extend(mix_lines("%s.%s" % (expr, sub["name"]), sub, indent))
    elif kind == "simd":
        name = field["name"]
        out.append("%st_%s := transmute([%d]%s)(%s)" % (
            pad, name, field["n"], field["elt"], expr))
        out.append("%sfor k in 0 ..< %d {" % (pad, field["n"]))
        if field["elt"] in FLOAT_POOL:
            out.append("%s\td = mix(d, u64(transmute(u32)(t_%s[k])))" % (pad, name))
        else:
            out.append("%s\td = mix(d, u64(t_%s[k]))" % (pad, name))
        out.append("%s}" % pad)
    return out


def scalar_bits(name, typ):
    if typ in FLOAT_POOL:
        return "u64(transmute(u32)(%s))" % name
    return "u64(%s)" % name


def state_lines(base, idxexpr, field, indent):
    """Odin lines printing every scalar of one V field as hex."""
    pad = "\t" * indent
    name = field["name"]
    kind = field["kind"]
    label = "h[%%d].%s" % name
    out = []
    if kind == "int":
        out.append('%sfmt.printf("%s %%016x\\n", %s, u64(%s.%s))' % (
            pad, label, idxexpr, base, name))
    elif kind == "float":
        if field["typ"] == "f32":
            out.append('%sfmt.printf("%s %%08x\\n", %s, transmute(u32)(%s.%s))' % (
                pad, label, idxexpr, base, name))
        else:
            out.append('%sfmt.printf("%s %%016x\\n", %s, transmute(u64)(%s.%s))' % (
                pad, label, idxexpr, base, name))
    elif kind == "array":
        for k in range(field["len"]):
            if field["typ"] in FLOAT_POOL:
                if field["typ"] == "f32":
                    out.append('%sfmt.printf("%s[%d] %%08x\\n", %s, transmute(u32)(%s.%s[%d]))' % (
                        pad, label, k, idxexpr, base, name, k))
                else:
                    out.append('%sfmt.printf("%s[%d] %%016x\\n", %s, transmute(u64)(%s.%s[%d]))' % (
                        pad, label, k, idxexpr, base, name, k))
            else:
                out.append('%sfmt.printf("%s[%d] %%016x\\n", %s, u64(%s.%s[%d]))' % (
                    pad, label, k, idxexpr, base, name, k))
    elif kind == "struct":
        for sub in field["subs"]:
            out.extend(state_lines(base, idxexpr, dict(sub, name="%s.%s" % (name, sub["name"])), indent))
    elif kind == "simd":
        out.append("%st_%s := transmute([%d]%s)(%s.%s)" % (
            pad, name, field["n"], field["elt"], base, name))
        for k in range(field["n"]):
            if field["elt"] in FLOAT_POOL:
                out.append('%sfmt.printf("%s[%d] %%08x\\n", %s, transmute(u32)(t_%s[%d]))' % (
                    pad, label, k, idxexpr, name, k))
            else:
                out.append('%sfmt.printf("%s[%d] %%016x\\n", %s, u64(t_%s[%d]))' % (
                    pad, label, k, idxexpr, name, k))
    return out


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.lines = []
        self.tag = 0

    # -- structure ---------------------------------------------------------

    def build_types(self):
        rng = self.rng
        # nested struct
        subs = [
            {"name": "p", "kind": "int", "typ": rng.choice(["u16", "i8", "u32", "i16"])},
            {"name": "q", "kind": "int", "typ": rng.choice(["i8", "u16", "i32", "i64"])},
        ]
        if rng.range(3) == 0:
            subs.append({"name": "r", "kind": "float", "typ": rng.choice(FLOAT_POOL)})
        split = rng.range(3) == 0
        self.inner_subs = subs
        self.inner_split = split

        fields = [
            {"name": "a", "kind": "int", "typ": "i32"},
            {"name": "b", "kind": "float", "typ": "f32"},
            {"name": "c", "kind": "int", "typ": "u8"},
        ]
        arr_elt = rng.choice(["i16", "u8", "f32", "i32"])
        fields.append({"name": "d", "kind": "array", "typ": arr_elt,
                       "len": rng.choice([2, 3, 4]), "split": rng.range(4) == 0})
        fields.append({"name": "n", "kind": "struct", "split": split, "subs": subs})
        if rng.range(2) == 0:
            fields.append({"name": "e", "kind": "int", "typ": rng.choice(["u64", "i64", "u16", "i8"])})
        if rng.range(3) == 0:
            fields.append({"name": "g", "kind": "float", "typ": "f64"})
        self.fields = rng.shuffle(fields)
        self.arr_elt = arr_elt

    def build_simd_families(self):
        rng = self.rng
        self.fam = {}
        for name, elt in (("FV", "f32"), ("IV", "i32"), ("BV", "u8"), ("UV", "u32")):
            n = rng.choice(SIMD_LANES)
            if elt == "u8" and n == 1 and rng.range(2):
                n = 8
            self.fam[name] = {"elt": elt, "n": n}
        # optional #simd field in the #soa struct, typed by an existing family
        if rng.range(2) == 0:
            fam_name = rng.choice(["FV", "IV", "BV"])
            self.simd_field_family = fam_name
            self.fields.append({"name": "sv", "kind": "simd",
                                "elt": self.fam[fam_name]["elt"],
                                "n": self.fam[fam_name]["n"],
                                "fam": fam_name})
        else:
            self.simd_field_family = None

    def field(self, name):
        for f in self.fields:
            if f["name"] == name:
                return f
        raise KeyError(name)

    # -- helpers -----------------------------------------------------------

    def simd_literal(self, fam_name):
        rng = self.rng
        f = self.fam[fam_name]
        lanes = []
        for _ in range(f["n"]):
            if f["elt"] == "f32":
                lanes.append(rng.choice(FLOAT_LITERALS))
            elif f["elt"] == "u8":
                lanes.append(str(rng.range(256)))
            elif f["elt"] == "i32":
                lanes.append(str(rng.range(201) - 100))
            else:  # u32: small so shift counts stay below the width
                lanes.append(str(rng.range(32)))
        return "%s{%s}" % (fam_name, ", ".join(lanes))

    def simd_expr_literal(self, typ, elt, n):
        rng = self.rng
        lanes = []
        for _ in range(n):
            if elt == "f32":
                lanes.append(rng.choice(FLOAT_LITERALS))
            elif elt == "u8":
                lanes.append(str(rng.range(256)))
            elif elt == "i32":
                lanes.append(str(rng.range(201) - 100))
            else:
                lanes.append(str(rng.range(32)))
        return "%s{%s}" % (typ, ", ".join(lanes))

    def set_line(self, lhs, typ, op, delta):
        if typ in FLOAT_POOL:
            return "%s = %s %s %s" % (lhs, lhs, op, self.rng.choice(FLOAT_LITERALS))
        if op == "=":
            return "%s = %s(%d)" % (lhs, typ, delta)
        return "%s = %s(int(%s) %s %d)" % (lhs, typ, lhs, op, delta)

    def emit(self, lines, digests=None):
        self.lines.append("\t// op")
        self.lines.append("\t{")
        body = list(lines)
        if digests:
            fmt = "m%02d" % self.tag
            args = []
            for dig, expr in digests:
                fmt += " %08x"
                args.append("%s(%s)" % (dig, expr))
            body.append('fmt.printf("%s\\n", %s)' % (fmt, ", ".join(args)))
        for ln in body:
            self.lines.append("\t\t" + ln if ln else "")
        self.lines.append("\t}")
        self.tag += 1

    # -- #soa operations ---------------------------------------------------

    def op_append_one(self):
        rng = self.rng
        sets = []
        for f in rng.shuffle(self.fields)[:3]:
            if f["kind"] == "int":
                sets.append("%s = %d" % (f["name"], int_literal(rng, f["typ"])))
            elif f["kind"] == "float":
                sets.append("%s = %s" % (f["name"], rng.choice(FLOAT_LITERALS)))
            elif f["kind"] == "array":
                sets.append("%s = {%s}" % (f["name"], ", ".join(
                    (rng.choice(FLOAT_LITERALS) if f["typ"] in FLOAT_POOL
                     else str(int_literal(rng, f["typ"]))) for _ in range(f["len"]))))
            elif f["kind"] == "struct":
                sets.append("%s = {%s}" % (f["name"], ", ".join(
                    (rng.choice(FLOAT_LITERALS) if s["kind"] == "float"
                     else str(int_literal(rng, s["typ"]))) for s in f["subs"])))
            elif f["kind"] == "simd":
                sets.append("%s = %s" % (f["name"], self.simd_literal(f["fam"])))
        self.emit(["append(&h, V{%s})" % ", ".join(sets)], digests=[("soa_digest", "h")])

    def op_append_spread(self):
        rng = self.rng
        a = int_literal(rng, "i32")
        b = int_literal(rng, "i32")
        self.emit([
            "tmp := [2]V{V{a = %d}, V{a = %d}}" % (a, b),
            "append(&h, ..tmp[:])",
        ], digests=[("soa_digest", "h")])

    def op_elem_arith(self):
        rng = self.rng
        lines = ["i := %d %% len(h)" % rng.range(97)]
        for f in self.fields:
            if rng.range(2):
                continue
            if f["kind"] == "int":
                lines.append(self.set_line("h[i].%s" % f["name"], f["typ"],
                                           rng.choice(["+", "-", "*"]), rng.range(9) + 1))
            elif f["kind"] == "float":
                lines.append(self.set_line("h[i].%s" % f["name"], f["typ"],
                                           rng.choice(["+", "-", "*"]), 0))
            elif f["kind"] == "array":
                k = rng.range(f["len"])
                lines.append(self.set_line("h[i].%s[%d]" % (f["name"], k), f["typ"],
                                           rng.choice(["+", "-"]), rng.range(9) + 1))
            elif f["kind"] == "struct":
                for s in f["subs"]:
                    if rng.range(2):
                        lines.append(self.set_line("h[i].%s.%s" % (f["name"], s["name"]),
                                                   s["typ"], rng.choice(["+", "-"]),
                                                   rng.range(9) + 1))
            elif f["kind"] == "simd":
                lines.append("h[i].%s = h[i].%s + %s" % (
                    f["name"], f["name"], self.simd_literal(f["fam"])))
        self.emit(lines, digests=[("soa_digest", "h")])

    def op_column_write(self):
        rng = self.rng
        f = rng.choice([x for x in self.fields if x["kind"] in ("int", "float")])
        j = rng.range(97)
        if f["kind"] == "int":
            lines = [
                "j := %d %% len(h)" % j,
                "ca := h[:].%s" % f["name"],
                "ca[j] = ca[j] + %s(%d)" % (f["typ"], rng.range(9) + 1),
                "ca[0] = ca[0] - %s(%d)" % (f["typ"], rng.range(9) + 1),
            ]
        else:
            lines = [
                "j := %d %% len(h)" % j,
                "cb := h[:].%s" % f["name"],
                "cb[j] = cb[j] * %s" % rng.choice(FLOAT_LITERALS),
                "cb[0] = cb[0] + %s" % rng.choice(FLOAT_LITERALS),
            ]
        self.emit(lines, digests=[("soa_digest", "h")])

    def op_column_array(self):
        rng = self.rng
        f = self.field("d")
        if f.get("split"):
            # a #soa_split array has no single column to slice; touch lanes
            self.emit([
                "cd0 := h[%d %% len(h)]" % rng.range(97),
                "cd0.d[0] = cd0.d[0] + %d" % (rng.range(9) + 1),
                "cd0.d[%d] = cd0.d[%d] - %d" % (f["len"] - 1, f["len"] - 1, rng.range(9) + 1),
            ], digests=[("soa_digest", "h")])
            return
        k = rng.range(f["len"])
        if f["typ"] in FLOAT_POOL:
            line = "cd[0][%d] = cd[0][%d] + %s" % (k, k, rng.choice(FLOAT_LITERALS))
        else:
            line = self.set_line("cd[0][%d]" % k, f["typ"], "+", rng.range(9) + 1)
        self.emit([
            "cd := h[:].d",
            "j := %d %% len(h)" % rng.range(97),
            line,
            self.set_line("cd[j][0]", f["typ"], "-", rng.range(9) + 1),
        ], digests=[("soa_digest", "h")])

    def op_soa_swizzle(self):
        rng = self.rng
        f = self.field("d")
        lanes = "xyzw"[:f["len"]]
        width = rng.choice([k for k in range(2, f["len"] + 1)])
        store = "".join(rng.shuffle(lanes)[:width])
        read = "".join(rng.choice(lanes) for _ in range(width))
        if f["typ"] in FLOAT_POOL:
            vals = ", ".join(rng.choice(FLOAT_LITERALS) for _ in range(width))
        else:
            vals = ", ".join(str(int_literal(rng, f["typ"])) for _ in range(width))
        self.emit([
            "i := %d %% len(h)" % rng.range(97),
            "h[i].d.%s = {%s}" % (store, vals),
            "xz := h[i].d.%s" % read,
            "x0 := xz[%d]" % rng.range(width),
        ], digests=[("soa_digest", "h"),
                    ("dig1", scalar_bits("x0", f["typ"]))])

    def op_column_simd(self):
        f = self.field("sv")
        rng = self.rng
        self.emit([
            "cs := h[:].sv",
            "cs[%d %% len(h)] = %s" % (rng.range(97), self.simd_literal(f["fam"])),
            "cv := cs[0]",
        ], digests=[("soa_digest", "h"),
                          ("dig_" + f["fam"].lower(), "cv")])

    def op_for_value(self):
        rng = self.rng
        f = self.rng.choice([x for x in self.fields if x["kind"] in ("int", "float")])
        if f["kind"] == "int":
            acc = "sa: i64"
            add = "sa += i64(e.%s)" % f["name"]
            pr = 'fmt.printf("v%02d %%016x %%08x\\n", u64(sa), acc)'
        else:
            acc = "sa: f64"
            add = "sa += f64(e.%s)" % f["name"]
            pr = 'fmt.printf("v%02d %%016x %%08x\\n", transmute(u64)(sa), acc)'
        self.emit([
            "acc: u32 = 2166136261",
            acc + " = 0",
            "for e in h {",
            "\tacc = mix(acc, u64(elem_digest(e)))",
            "\t" + add,
            "}",
            pr % (self.tag),
        ])

    def op_for_ref(self):
        rng = self.rng
        lines = ["for &e, i in h {"]
        for f in rng.shuffle(self.fields)[:3]:
            if f["kind"] == "int":
                lines.append("\t" + self.set_line("e.%s" % f["name"], f["typ"], "+", rng.range(5) + 1))
            elif f["kind"] == "float":
                lines.append("\te.%s = e.%s + %s(i) * %s" % (
                    f["name"], f["name"], f["typ"], rng.choice(FLOAT_LITERALS)))
            elif f["kind"] == "array":
                lines.append("\t" + self.set_line("e.%s[%d]" % (f["name"], rng.range(f["len"])),
                                                  f["typ"], "-", rng.range(5) + 1))
            elif f["kind"] == "struct":
                s = rng.choice(f["subs"])
                lines.append("\t" + self.set_line("e.%s.%s" % (f["name"], s["name"]),
                                                  s["typ"], "+", rng.range(5) + 1))
        lines.append("}")
        self.emit(lines, digests=[("soa_digest", "h")])

    def op_ptr_range(self):
        rng = self.rng
        self.emit([
            "p := &h",
            "for &e, i in p {",
            "\te.c = u8(int(e.c) + i + 1)",
            "\te.a = e.a ~ i32(i)",
            "}",
            "tot: i32",
            "for e in p { tot += e.a }",
            'fmt.printf("p%02d %%08x %%08x\\n", transmute(u32)(tot), soa_digest(h))' % self.tag,
        ])

    def op_fixed_soa(self):
        rng = self.rng
        k = rng.range(9) + 1
        self.emit([
            "fa: #soa[3]V",
            "for i in 0 ..< 3 {",
            "\tfa[i] = V{a = i32(i * %d), b = f32(i) + 0.25, c = u8(i * 3)}" % k,
            "}",
            "fa[%d].a = %d" % (rng.range(3), rng.range(100)),
            "fa[1].c = u8(int(fa[1].c) + 7)",
            "fsum: i32",
            "for e in fa { fsum += e.a }",
            "for &e, i in fa { e.b = e.b - f32(i) }",
            "fd: u32 = 2166136261",
            "for i in 0 ..< 3 { fd = mix(fd, u64(elem_digest(fa[i]))) }",
            'fmt.printf("x%02d %%08x %%08x\\n", transmute(u32)(fsum), fd)' % self.tag,
        ])

    def op_swap(self):
        self.emit(["h[0], h[1] = h[1], h[0]"], digests=[("soa_digest", "h")])

    def op_assign_element(self):
        rng = self.rng
        self.emit([
            "h[%d %% len(h)] = V{a = %d, b = %s, c = %d}" % (
                rng.range(97), rng.range(1000), rng.choice(FLOAT_LITERALS), rng.range(256)),
            "h[%d %% len(h)] = h[0]" % rng.range(97),
        ], digests=[("soa_digest", "h")])

    def op_elem_pointer(self):
        rng = self.rng
        self.emit([
            "ep := &h[%d %% len(h)]" % rng.range(97),
            "ep.a = ep.a + %d" % (rng.range(9) + 1),
            "ep.c = u8(int(ep.c) ~ 0x5a)",
            "ev := ep^",
            'fmt.printf("ep%02d %%016x %%08x\\n", u64(ev.a), soa_digest(h))' % self.tag,
        ])

    def op_helpers(self):
        self.emit([
            'fmt.printf("hp%02d %%016x\\n", u64(sum_soa(h)))' % (self.tag),
            "bump_soa(&h)",
        ], digests=[("soa_digest", "h")])

    def op_make_copy(self):
        rng = self.rng
        self.emit([
            "g := make(#soa[dynamic]V, 2)",
            "defer delete(g)",
            "g[0] = h[0]",
            "g[1] = h[%d %% len(h)]" % rng.range(97),
            'fmt.printf("mk%02d %%08x\\n", soa_digest(g))' % (self.tag),
        ])

    def op_fixed_capacity(self):
        rng = self.rng
        self.emit([
            "fc: #soa[dynamic; 4]V",
            "append(&fc, V{a = %d}, V{a = %d})" % (rng.range(100), rng.range(100)),
            "napp := append(&fc, h[0])",
            "fcd: u32 = 2166136261",
            "for i in 0 ..< len(fc) { fcd = mix(fcd, u64(elem_digest(fc[i]))) }",
            'fmt.printf("fc%02d %%d %%d %%v %%08x\\n", len(fc), napp, cap(fc) >= len(fc), fcd)' % self.tag,
        ])

    def op_slice_iter(self):
        rng = self.rng
        self.emit([
            "sl := h[1:]",
            "for &e, i in sl { e.a = e.a + i32(i + 1) }",
            'fmt.printf("sl%02d %%d %%08x\\n", len(sl), soa_digest(h))' % self.tag,
        ])

    def op_reverse(self):
        self.emit([
            "#reverse for &e, i in h { e.a = e.a - i32(i) }",
        ], digests=[("soa_digest", "h")])

    def op_nested_write(self):
        rng = self.rng
        lines = ["i := %d %% len(h)" % rng.range(97)]
        for s in self.inner_subs:
            lines.append(self.set_line("h[i].n.%s" % s["name"], s["typ"],
                                       rng.choice(["+", "-"]), rng.range(9) + 1))
        self.emit(lines, digests=[("soa_digest", "h")])

    # -- #simd operations --------------------------------------------------

    def op_simd_arith(self):
        self.emit([
            "fc := fa * fb + fa",
            "ic := ia * ib - ia",
            "bc := ba & bb",
            'fmt.printf("sa%02d %%08x %%08x %%08x\\n", dig_fv(fc), dig_iv(ic), dig_bv(bc))' % self.tag,
        ])

    def op_simd_unary(self):
        self.emit([
            "fn := -fa",
            "inv := ~ia",
            "bn := ~ba",
            'fmt.printf("su%02d %%08x %%08x %%08x\\n", dig_fv(fn), dig_iv(inv), dig_bv(bn))' % self.tag,
        ])

    def op_simd_extract(self):
        rng = self.rng
        kf = rng.range(self.fam["FV"]["n"])
        ki = rng.range(self.fam["IV"]["n"])
        kb = rng.range(self.fam["BV"]["n"])
        self.emit([
            "fx := simd.extract(fa, %d)" % kf,
            "ix := simd.extract(ia, %d)" % ki,
            "bx := simd.extract(ba, %d)" % kb,
            'fmt.printf("sx%02d %%08x %%08x %%016x\\n", transmute(u32)(fx), transmute(u32)(ix), u64(bx))' % self.tag,
        ])

    def op_simd_swizzle(self):
        rng = self.rng
        lines = []
        digests = []
        for fam in ("FV", "IV", "BV"):
            n = self.fam[fam]["n"]
            perm = ", ".join(str(rng.range(n)) for _ in range(n))
            if n == 1:
                # swizzle needs at least two indices; keep the 1-lane draw.
                continue
            local = "z" + fam.lower()
            base = {"FV": "fa", "IV": "ia", "BV": "ba"}[fam]
            lines.append("%s := swizzle(%s, %s)" % (local, base, perm))
            digests.append(("dig_" + fam.lower(), local))
        if not lines:
            lines.append("z := fa + fb")
            digests.append(("dig_fv", "z"))
        self.emit(lines, digests=digests)

    def op_simd_shuffle(self):
        rng = self.rng
        n = self.fam["FV"]["n"]
        idx = ", ".join(str(rng.range(2 * n)) for _ in range(n))
        self.emit([
            "fh := simd.shuffle(fa, fb, %s)" % idx,
            'fmt.printf("sf%02d %%08x\\n", dig_fv(fh))' % (self.tag),
        ])

    def op_simd_transmute(self):
        rng = self.rng
        n = self.fam["FV"]["n"]
        ni = self.fam["IV"]["n"]
        self.emit([
            "fa_arr := transmute([%d]f32)(fa)" % n,
            "fa_arr[%d] = %s" % (rng.range(n), rng.choice(FLOAT_LITERALS)),
            "fa2 := transmute(FV)(fa_arr)",
            "ia_arr := transmute([%d]i32)(ia)" % ni,
            "ia_arr[%d] = %d" % (rng.range(ni), rng.range(201) - 100),
            "ia2 := transmute(IV)(ia_arr)",
            'fmt.printf("st%02d %%08x %%08x\\n", dig_fv(fa2), dig_iv(ia2))' % self.tag,
        ])

    def op_simd_pointer(self):
        self.emit([
            "fp := &fa",
            "fp^ = fb",
            "fv2 := fp^",
            "ip := &ia",
            "ip^ = ip^ + ib",
            'fmt.printf("sp%02d %%08x %%08x\\n", dig_fv(fv2), dig_iv(ip^))' % self.tag,
        ])

    def op_simd_struct(self):
        self.emit([
            "sf: SVec",
            "sf.v = fa",
            "sf.v = sf.v * fb",
            "svp := &sf.v",
            "svp^ = svp^ + fa",
            'fmt.printf("sc%02d %%08x %%d\\n", dig_fv(sf.v), sf.tag)' % self.tag,
        ])

    def op_simd_array(self):
        rng = self.rng
        n = self.fam["FV"]["n"]
        fills = []
        for i in range(3):
            lanes = ", ".join(rng.choice(FLOAT_LITERALS) for _ in range(n))
            fills.append("\tfva[%d] = FV{%s}" % (i, lanes))
        self.emit([
            "fva: [3]FV",
        ] + fills + [
            "acc: u32 = 2166136261",
            "for x in fva { acc = mix(acc, u64(dig_fv(x))) }",
            "for &x in fva { acc = mix(acc, u64(dig_fv(x))) }",
            "fva[1] = fva[0] + fva[2]",
            'fmt.printf("ar%02d %%08x %%08x\\n", acc, dig_fv(fva[1]))' % self.tag,
        ])

    def op_simd_range(self):
        rng = self.rng
        kf = rng.range(self.fam["FV"]["n"])
        ki = rng.range(self.fam["IV"]["n"])
        kb = rng.range(self.fam["BV"]["n"])
        self.emit([
            "farr: [3]FV",
            "farr[0] = fa",
            "farr[1] = fb",
            "farr[2] = fa * fb",
            "fsum: f32",
            "for x in farr { fsum += simd.extract(x, %d) }" % kf,
            "for &x in farr { fsum += simd.extract(x, %d) }" % kf,
            "iarr: [2]IV",
            "iarr[0] = ia",
            "iarr[1] = ib",
            "isum: i64",
            "for x in iarr { isum += i64(simd.extract(x, %d)) }" % ki,
            "barr: [2]BV",
            "barr[0] = ba",
            "barr[1] = bb",
            "bsum: u64",
            "for x in barr { bsum += u64(simd.extract(x, %d)) }" % kb,
            'fmt.printf("rg%02d %%08x %%016x %%016x\\n", transmute(u32)(fsum), u64(isum), bsum)' % self.tag,
        ])

    def op_simd_shift(self):
        self.emit([
            "ush := simd.shl(ua, ub)",
            "ush2 := simd.shr(ush, ub)",
            'fmt.printf("sh%02d %%08x %%08x\\n", dig_uv(ush), dig_uv(ush2))' % self.tag,
        ])

    def op_simd_compare(self):
        self.emit([
            'fmt.printf("cm%02d %%v %%v %%v %%v\\n", fa == fb, fa != fb, ia == ib, ba != bb)' % self.tag,
        ])

    def op_simd_soa_field(self):
        f = self.field("sv")
        rng = self.rng
        lit = self.simd_expr_literal(f["fam"], f["elt"], f["n"])
        self.emit([
            "h[%d %% len(h)].%s = %s" % (rng.range(97), f["name"], lit),
            "svv := h[0].%s" % f["name"],
            "h[1].%s = svv" % f["name"],
        ], digests=[("soa_digest", "h"), ("dig_" + f["fam"].lower(), "svv")])

    # -- program -----------------------------------------------------------

    def gen(self):
        rng = self.rng
        self.build_types()
        self.build_simd_families()
        L = self.lines
        L.append("package main")
        L.append("")
        L.append('import "core:fmt"')
        L.append('import "core:simd"')
        L.append("")
        for fam in ("FV", "IV", "BV", "UV"):
            f = self.fam[fam]
            L.append("%s :: #simd[%d]%s" % (fam, f["n"], f["elt"]))
        L.append("")
        L.append("SVec :: struct {")
        L.append("\tv: FV,")
        L.append("\ttag: i32,")
        L.append("}")
        L.append("")
        L.append("In :: struct {")
        for s in self.inner_subs:
            L.append("\t%s: %s," % (s["name"], s["typ"]))
        L.append("}")
        L.append("")
        L.append("V :: struct {")
        for f in self.fields:
            if f["kind"] == "int" or f["kind"] == "float":
                L.append("\t%s: %s," % (f["name"], f["typ"]))
            elif f["kind"] == "array":
                L.append("\t%s%s: [%d]%s," % ("#soa_split " if f.get("split") else "",
                                              f["name"], f["len"], f["typ"]))
            elif f["kind"] == "struct":
                L.append("\t%s%s: In," % ("#soa_split " if f["split"] else "", f["name"]))
            elif f["kind"] == "simd":
                L.append("\t%s: %s," % (f["name"], f["fam"]))
        L.append("}")
        L.append("")
        L.append("mix :: proc(h: u32, x: u64) -> u32 {")
        L.append("\ty := u64(h) ~ x")
        L.append("\ty = y * 0x100000001b3")
        L.append("\treturn u32(y >> 32) ~ u32(y)")
        L.append("}")
        L.append("")
        L.append("dig1 :: proc(x: u64) -> u32 {")
        L.append("\treturn mix(2166136261, x)")
        L.append("}")
        L.append("")
        L.append("elem_digest :: proc(e: V) -> u32 {")
        L.append("\td: u32 = 2166136261")
        for f in self.fields:
            L.extend("\t" + x for x in mix_lines("e." + f["name"], f, 1))
        L.append("\treturn d")
        L.append("}")
        L.append("")
        L.append("soa_digest :: proc(s: #soa[dynamic]V) -> u32 {")
        L.append("\td: u32 = 2166136261")
        L.append("\tfor i in 0 ..< len(s) {")
        for f in self.fields:
            L.extend("\t" + x for x in mix_lines("s[i]." + f["name"], f, 2))
        L.append("\t}")
        L.append("\treturn d")
        L.append("}")
        L.append("")
        for fam in ("FV", "IV", "BV", "UV"):
            f = self.fam[fam]
            dig = "dig_" + fam.lower()
            L.append("%s :: proc(v: %s) -> u32 {" % (dig, fam))
            L.append("\td: u32 = 2166136261")
            L.append("\ta := transmute([%d]%s)(v)" % (f["n"], f["elt"]))
            L.append("\tfor k in 0 ..< %d {" % f["n"])
            if f["elt"] == "f32":
                L.append("\t\td = mix(d, u64(transmute(u32)(a[k])))")
            else:
                L.append("\t\td = mix(d, u64(a[k]))")
            L.append("\t}")
            L.append("\treturn d")
            L.append("}")
            L.append("")
        L.append("sum_soa :: proc(s: #soa[dynamic]V) -> i64 {")
        L.append("\tt: i64")
        L.append("\tfor e in s { t += i64(e.a) }")
        L.append("\treturn t")
        L.append("}")
        L.append("")
        L.append("bump_soa :: proc(s: ^#soa[dynamic]V) {")
        L.append("\tfor &e, i in s {")
        L.append("\t\te.a = e.a + i32(i + 1)")
        L.append("\t\te.c = u8(int(e.c) + i)")
        L.append("\t}")
        L.append("}")
        L.append("")
        L.append("main :: proc() {")
        L.append("\th: #soa[dynamic]V")
        L.append("\tdefer delete(h)")
        for k in range(2):
            sets = []
            for f in self.fields[:3]:
                if f["kind"] == "int":
                    sets.append("%s = %d" % (f["name"], int_literal(rng, f["typ"])))
                elif f["kind"] == "float":
                    sets.append("%s = %s" % (f["name"], rng.choice(FLOAT_LITERALS)))
                elif f["kind"] == "array":
                    sets.append("%s = {%s}" % (f["name"], ", ".join(
                        str(int_literal(rng, f["typ"])) for _ in range(f["len"]))))
                elif f["kind"] == "struct":
                    sets.append("%s = {%s}" % (f["name"], ", ".join(
                        str(int_literal(rng, s["typ"])) for s in f["subs"])))
            L.append("\tappend(&h, V{%s})" % ", ".join(sets))
        L.append('\tfmt.printf("init %d %08x\\n", len(h), soa_digest(h))')
        for local, fam in (("fa", "FV"), ("fb", "FV"), ("ia", "IV"),
                           ("ib", "IV"), ("ba", "BV"), ("bb", "BV"),
                           ("ua", "UV"), ("ub", "UV")):
            L.append("\t%s := %s" % (local, self.simd_literal(fam)))
        L.append("")
        soa_ops = ["append_one", "append_spread", "elem_arith", "column_write",
                   "column_array", "for_value", "for_ref", "ptr_range",
                   "fixed_soa", "swap", "assign_element", "elem_pointer",
                   "helpers", "make_copy", "fixed_capacity", "slice_iter",
                   "reverse", "nested_write", "soa_swizzle"]
        if self.simd_field_family:
            soa_ops.append("column_simd")
        simd_ops = ["simd_arith", "simd_unary", "simd_extract", "simd_swizzle",
                    "simd_shuffle", "simd_transmute", "simd_pointer",
                    "simd_struct", "simd_array", "simd_range", "simd_shift",
                    "simd_compare"]
        if self.simd_field_family:
            simd_ops.append("simd_soa_field")
        chosen_soa = rng.shuffle(soa_ops)[:rng.choice([8, 9, 10, 11])]
        chosen_simd = rng.shuffle(simd_ops)[:rng.choice([5, 6, 7])]
        order = []
        soa_rest = chosen_soa[:]
        simd_rest = chosen_simd[:]
        while soa_rest or simd_rest:
            if (soa_rest and (not simd_rest or rng.range(3) != 0)):
                order.append(soa_rest.pop(0))
            elif simd_rest:
                order.append(simd_rest.pop(0))
        for op in order:
            getattr(self, "op_" + op)()
        L.append("")
        L.append('\tfmt.printf("final len=%d capok=%v %08x\\n", len(h), cap(h) >= len(h), soa_digest(h))')
        L.append("\tfor i in 0 ..< len(h) {")
        for f in self.fields:
            for ln in state_lines("h[i]", "i", f, 2):
                L.append(ln)
        L.append("\t}")
        L.append("}")
        return "\n".join(L) + "\n"


def gen_program(seed):
    return Gen(seed).gen()


# -- differential harness ---------------------------------------------------

def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return "timeout", "", ""


def build_and_run(odinc, src, out, backend, env, build_timeout, run_timeout):
    cmd = [odinc, "build", src, "-o", out, "-no-cache"]
    if backend != "direct":
        cmd.append("-backend:" + backend)
    code, stdout, stderr = run_cmd(cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def oracle_build_run(oracle, src, out, env, build_timeout, run_timeout):
    code, stdout, stderr = run_cmd([oracle, "build", src, "-file", "-out:" + out],
                                  build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    return run_cmd([out], run_timeout, env)


def agrees(a, b):
    # Exit code and stdout agree; for a nonzero exit only the code is compared
    # (stdout after a crash is not reliable signal).
    return a[0] == b[0] and (a[0] != 0 or a[1] == b[1])


def one_seed(seed, opts, workdir):
    src = os.path.join(workdir, "seed_%d.odin" % seed)
    with open(src, "w") as f:
        f.write(gen_program(seed))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    res = {}
    for backend in ("direct", "ssa"):
        out = os.path.join(workdir, "seed_%d_%s" % (seed, backend))
        res[backend] = build_and_run(opts.odinc, src, out, backend, env,
                                    opts.build_timeout, opts.run_timeout)
    if opts.oracle:
        oout = os.path.join(workdir, "seed_%d_oracle" % seed)
        res["oracle"] = oracle_build_run(opts.oracle, src, oout, env,
                                        opts.build_timeout, opts.run_timeout)
    d, s = res["direct"], res["ssa"]
    o = res.get("oracle")
    pairs = [("direct", "ssa")]
    if o is not None:
        pairs += [("direct", "oracle"), ("ssa", "oracle")]
    for x, y in pairs:
        if not agrees(res[x], res[y]):
            return (seed, {"diverged": True, "pair": (x, y)}, res)
    # pairs agree: a common build failure means the program is invalid, a
    # common timeout means it hangs everywhere.
    if d[0] == "build-fail" or (o is not None and o[0] == "build-fail"):
        return (seed, {"invalid": True}, res)
    if d[0] == "timeout" or (o is not None and o[0] == "timeout"):
        return (seed, {"timeout": True}, res)
    return (seed, None, res)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="soa_simd_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    invalid = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, detail, res = fut.result()
            done += 1
            if detail is None:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            if detail.get("invalid"):
                invalid += 1
                print("seed %d: INVALID  every compiler failed to build: %r" % (
                    seed, res["direct"][2][-500:]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                bad += 1
                print("seed %d: TIMEOUT  every compiler timed out" % seed)
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            bad += 1
            print("seed %d: DIVERGE (%s vs %s)" % ((seed,) + detail["pair"]))
            report_divergence(seed, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d diverged, %d invalid (work dir %s)" % (
        done, opts.sweep, done - bad - invalid, bad, invalid, keep))
    return 1 if bad else 0


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def report_divergence(seed, detail, res, keep):
    x, y = detail["pair"]
    a, b = res[x], res[y]
    if a[0] != b[0]:
        print("  exit codes %s=%r %s=%r" % (x, a[0], y, b[0]))
    else:
        diff = first_diff_lines(a[1], b[1])
        if diff:
            print("  first stdout diff at line %d:\n    %s: %s\n    %s: %s" % (
                diff[0], x, diff[1], y, diff[2]))
        else:
            print("  stderr differs: %s=%r %s=%r" % (x, a[2][-300:], y, b[2][-300:]))
    if "oracle" in res:
        o = res["oracle"]
        for name in ("direct", "ssa"):
            out = res[name]
            if o[0] == 0 and out[0] == 0:
                if first_diff_lines(out[1], o[1]) is None:
                    print("  oracle: %s matches the oracle" % name)
                else:
                    print("  oracle: %s differs from the oracle" % name)
            else:
                print("  oracle: %s=%r oracle=%r" % (name, out[0], o[0]))
    path = os.path.join(keep, "seed_%d.odin" % seed)
    for name, out in res.items():
        with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "w") as f:
            f.write(out[1])
    print("  program kept at %s" % path)


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l.strip() == "// op"]
    workdir = tempfile.mkdtemp(prefix="soa_simd_min_",
                              dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root

    def diverges(src_text):
        path = os.path.join(workdir, "min.odin")
        with open(path, "w") as f:
            f.write(src_text)
        res = {}
        for backend in ("direct", "ssa"):
            out = os.path.join(workdir, "min_" + backend)
            res[backend] = build_and_run(opts.odinc, path, out, backend, env,
                                        opts.build_timeout, opts.run_timeout)
        d, s = res["direct"], res["ssa"]
        if d[0] == "build-fail" or s[0] == "build-fail":
            return False
        if not agrees(d, s):
            return True
        if opts.oracle:
            o = oracle_build_run(opts.oracle, path, os.path.join(workdir, "min_oracle"),
                                 env, opts.build_timeout, opts.run_timeout)
            if o[0] == "build-fail":
                return False
            return not agrees(d, o) or not agrees(s, o)
        return False

    if not diverges(text):
        print("the program does not diverge (or does not build): nothing to minimize")
        return 1

    if starts:
        blocks = []
        for i, st in enumerate(starts):
            end = starts[i + 1] if i + 1 < len(starts) else len(lines)
            blocks.append((st, end))
        prefix = lines[:blocks[0][0]]
        tail = lines[blocks[-1][1]:]

        def rebuild(bs):
            body = []
            for (a, b) in bs:
                body.extend(lines[a:b])
            return "\n".join(prefix + body + tail)

        chunk = max(1, len(blocks) // 2)
        while chunk >= 1:
            i = 0
            removed = False
            while i < len(blocks):
                trial = blocks[:i] + blocks[i + chunk:]
                if trial != blocks and diverges(rebuild(trial)):
                    blocks = trial
                    removed = True
                else:
                    i += chunk
            if not removed:
                chunk //= 2
        final = rebuild(blocks)
    else:
        chunk = max(1, len(lines) // 2)
        while chunk >= 1:
            i = 0
            removed = False
            while i < len(lines):
                trial = lines[:i] + lines[i + chunk:]
                if diverges("\n".join(trial)):
                    lines = trial
                    removed = True
                else:
                    i += chunk
            if not removed:
                chunk //= 2
        final = "\n".join(lines)

    out = opts.out or (opts.minimize + ".min.odin")
    with open(out, "w") as f:
        f.write(final)
    print("minimized program written to %s (%d lines)" % (out, final.count("\n") + 1))
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, help="print the program for this seed")
    ap.add_argument("--out", help="write the generated program here instead of stdout")
    ap.add_argument("--sweep", type=int, help="first seed of a differential sweep")
    ap.add_argument("--count", type=int, default=20, help="number of seeds to sweep (default 20)")
    ap.add_argument("--minimize", help="ddmin a diverging program file")
    ap.add_argument("--odinc", default=os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary, compared on every seed")
    ap.add_argument("--keep", help="directory for generated programs of a sweep")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--build-timeout", type=float, default=120)
    ap.add_argument("--run-timeout", type=float, default=30)
    ap.add_argument("--verbose", action="store_true")
    opts = ap.parse_args(argv)
    if opts.minimize:
        return minimize(opts)
    if opts.sweep is not None:
        return sweep(opts)
    seed = opts.seed if opts.seed is not None else 0
    prog = gen_program(seed)
    if opts.out:
        with open(opts.out, "w") as f:
            f.write(prog)
    else:
        sys.stdout.write(prog)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
