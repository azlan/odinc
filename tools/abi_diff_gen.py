#!/usr/bin/env python3
"""Deterministic aggregate-ABI differential generator for the odinc backends.

Emits small, valid Odin programs that pass and return AGGREGATES BY VALUE:
structs with mixed scalar fields (8..128-bit integers, f16/f32/f64, bool,
pointers, small arrays, nested structs, raw unions with different payload
sizes), fixed arrays, tagged unions and distinct types -- through direct calls,
proc values, polymorphic procs, and multiple returns that mix aggregates and
scalars.

Every generated procedure copies its parameters, mutates a field, and returns
them; every result is printed leaf by leaf as hex, folded into a running hash,
and summarised in a final `state` line.  Any ABI mistake -- a field read from
the wrong register class, a hidden return pointer mishandled, padding not
respected, a small struct passed in memory instead of registers -- shows up as
a stdout difference between backends.

The program for a seed is fully deterministic (a local splitmix64 PRNG; no
dependence on Python's random module), so a failed sweep can be re-run with
just its seed.

usage:
  tools/abi_diff_gen.py --seed 7                    # print the program
  tools/abi_diff_gen.py --sweep 0 --count 800 --jobs 2 --oracle /home/$USER/code/Odin/odin
  tools/abi_diff_gen.py --minimize prog.odin --oracle ...  # ddmin a divergence

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) and, with --oracle, with the official compiler, under a
per-build timeout; it compares exit code and stdout, classifies every
divergence (which side matches the oracle) and keeps the program under --keep
for minimization.  Pass --odin-root (or export ODIN_ROOT).
"""

import argparse
import concurrent.futures
import os
import subprocess
import sys
import tempfile

MASK64 = (1 << 64) - 1
MASK128 = (1 << 128) - 1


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

    def next_u128(self):
        return (self.next_u64() << 64) | self.next_u64()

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


# ---------------------------------------------------------------- type model
#
# A small description of the generated aggregate types: enough to emit
# declarations, literals, field mutations and a leaf-by-leaf dump.


class Ty:
    kind = "?"


class Sc(Ty):
    """A scalar leaf: int, float, bool or pointer."""

    kind = "scalar"

    def __init__(self, oname, cat, bits=0):
        self.oname = oname
        self.cat = cat
        self.bits = bits

    @property
    def name(self):
        return self.oname

    def __repr__(self):
        return self.oname


class Struct(Ty):
    kind = "struct"

    def __init__(self, name, fields):
        self.name = name
        self.fields = fields


class Arr(Ty):
    kind = "array"

    def __init__(self, name, n, elem, declared=True):
        self.name = name
        self.n = n
        self.elem = elem
        self.declared = declared


class RawUnion(Ty):
    kind = "rawunion"

    def __init__(self, name, members, active):
        self.name = name
        self.members = members
        self.active = active


class TaggedUnion(Ty):
    kind = "taggedunion"

    def __init__(self, name, members, active):
        self.name = name
        self.members = members
        self.active = active


class Distinct(Ty):
    kind = "distinct"

    def __init__(self, name, base):
        self.name = name
        self.base = base


U8 = Sc("u8", "int", 8)
I8 = Sc("i8", "int", 8)
U16 = Sc("u16", "int", 16)
I16 = Sc("i16", "int", 16)
U32 = Sc("u32", "int", 32)
I32 = Sc("i32", "int", 32)
U64 = Sc("u64", "int", 64)
I64 = Sc("i64", "int", 64)
U128 = Sc("u128", "int", 128)
I128 = Sc("i128", "int", 128)
F16 = Sc("f16", "float", 16)
F32 = Sc("f32", "float", 32)
F64 = Sc("f64", "float", 64)
BOOL = Sc("bool", "bool", 0)
PTR = Sc("^u32", "ptr", 64)

INT_SMALL = [U8, I8, U16, I16, U32, I32]
INT_WIDE = [U64, I64, U128, I128]
FLOATS = [F16, F32, F64]
# Deliberately skewed: many small mixed structs, some wide ones.  Every draw is
# from this list, so a seed's shape space includes all of them.
FIELD_POOL = INT_SMALL + INT_SMALL + INT_WIDE + FLOATS + FLOATS + [BOOL, PTR]

PRIME = "0x100000001b3"
HASH0 = "0xcbf29ce484222325"


def mask_of(s):
    return (1 << s.bits) - 1


def signed_of(pattern, bits):
    if pattern >> (bits - 1):
        return pattern - (1 << bits)
    return pattern


def int_literal(s, pattern):
    pattern &= mask_of(s)
    if s.oname.startswith("i"):
        return str(signed_of(pattern, s.bits))
    return hex(pattern)


def edge_pattern(rng, s):
    w = s.bits
    m = mask_of(s)
    pool = [0, 1, m, 1 << (w - 1), (1 << (w - 1)) - 1, m >> 1,
            0x7F & m, 0x80 & m, 0x55 & m, 0xAA & m]
    if rng.range(2) == 0:
        raw = rng.next_u64() if w <= 64 else rng.next_u128()
        return raw & m
    return rng.choice(pool)


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.decls = []
        self.procs = []
        self.body = []
        self.n = 0
        self.qn = 0
        self.agg = []
        self.dumps = {}
        self.pair_types = []
        self.mix_types = []

    # -- emission helpers ---------------------------------------------------
    def add_decl(self, line=""):
        self.decls.append(line)

    def add_proc(self, line=""):
        self.procs.append(line)

    def add_body(self, line=""):
        self.body.append(line)

    def tmp(self, base="t"):
        self.n += 1
        return "%s%d" % (base, self.n)

    # -- literals -----------------------------------------------------------
    def scalar_literal(self, s):
        rng = self.rng
        if s.cat == "int":
            return int_literal(s, edge_pattern(rng, s))
        if s.cat == "float":
            if s.bits == 16:
                return "f16(%s)" % rng.choice(["0.5", "1.5", "-2.5", "3.5", "-0.5", "7.5"])
            v = rng.choice(["0.5", "1.5", "-2.5", "3.25", "-0.75", "7.5", "-11.125"])
            return "%s(%s)" % (s.oname, v)
        if s.cat == "bool":
            return rng.choice(["true", "false"])
        if rng.range(4) == 0:
            return "nil"
        return "&POOL[%d]" % rng.range(16)

    def literal(self, ty):
        rng = self.rng
        if ty.kind == "scalar":
            return self.scalar_literal(ty)
        if ty.kind == "struct":
            return "%s{%s}" % (ty.name, ", ".join(
                "%s = %s" % (f, self.literal(t)) for f, t in ty.fields))
        if ty.kind == "array":
            return "%s{%s}" % (ty.name, ", ".join(
                self.literal(ty.elem) for _ in range(ty.n)))
        if ty.kind == "rawunion":
            f, t = ty.members[ty.active]
            return "%s{%s = %s}" % (ty.name, f, self.literal(t))
        if ty.kind == "taggedunion":
            return self.tagged_value(ty, ty.members[ty.active])
        if ty.kind == "distinct":
            return "%s(%s)" % (ty.name, self.literal(ty.base))
        raise AssertionError(ty.kind)

    def tagged_value(self, tu, member):
        """A conversion into a tagged union. A scalar member is spelled with
        its own type so `union {u32, u64}` never sees an ambiguous untyped
        constant."""
        lit = self.literal(member)
        if member.kind == "scalar":
            lit = "%s(%s)" % (member.name, lit)
        return "%s(%s)" % (tu.name, lit)

    # -- leaf formatting ----------------------------------------------------
    def value_parts(self, expr, s):
        """(printf suffix, printf args, hash expression) for one scalar leaf."""
        if s.cat == "int" and s.bits == 128:
            return (" %016x%016x",
                    "u64(%s >> 64), u64(%s)" % (expr, expr),
                    "u64(%s >> 64) ~ u64(%s)" % (expr, expr))
        if s.cat == "int":
            return " %016x", "u64(%s)" % expr, "u64(%s)" % expr
        if s.cat == "float":
            if s.bits == 16:
                v = "u64(transmute(u16)(%s))" % expr
            elif s.bits == 32:
                v = "u64(transmute(u32)(%s))" % expr
            else:
                v = "transmute(u64)(%s)" % expr
            return " %016x", v, v
        if s.cat == "bool":
            v = "u64(%s ? 1 : 0)" % expr
            return " %016x", v, v
        v = "(%s == nil ? 0 : u64(%s^))" % (expr, expr)
        return " %016x", v, v

    # -- type generation ----------------------------------------------------
    def rand_field(self):
        return self.rng.choice(FIELD_POOL)

    def add_struct(self, name, fields):
        t = Struct(name, fields)
        self.add_decl("%s :: struct {" % name)
        for f, ft in fields:
            self.add_decl("\t%s: %s," % (f, ft.name))
        self.add_decl("}")
        self.add_decl("")
        return t

    def add_array_decl(self, name, n, elem):
        t = Arr(name, n, elem)
        self.add_decl("%s :: [%d]%s" % (name, n, elem.name))
        return t

    def add_rawunion(self, name, members, active):
        t = RawUnion(name, members, active)
        self.add_decl("%s :: struct #raw_union {" % name)
        for f, ft in members:
            self.add_decl("\t%s: %s," % (f, ft.name))
        self.add_decl("}")
        self.add_decl("")
        return t

    def add_taggedunion(self, name, members, active):
        t = TaggedUnion(name, members, active)
        self.add_decl("%s :: union {" % name)
        for m in members:
            self.add_decl("\t%s," % m.name)
        self.add_decl("}")
        self.add_decl("")
        return t

    def add_distinct(self, name, base):
        t = Distinct(name, base)
        self.add_decl("%s :: distinct %s" % (name, base.name))
        self.add_decl("")
        return t

    def gen_types(self):
        rng = self.rng
        # S0: a small struct, 1-3 mixed scalars.
        self.S0 = self.add_struct("S0", [
            ("g%d" % i, self.rand_field()) for i in range(1 + rng.range(3))])
        # S1: nested S0 plus scalars -- the nested-struct shape.
        self.S1 = self.add_struct("S1", [("inner", self.S0)] + [
            ("g%d" % i, self.rand_field()) for i in range(1 + rng.range(2))])
        # U0: a raw union whose members have different payload sizes.
        members = rng.shuffle([U8, U32, F64, U128, I16, Arr("[4]u8", 4, U8, declared=False)])
        members = [("m%d" % i, t) for i, t in enumerate(members[:3])]
        self.U0 = self.add_rawunion("U0", members, rng.range(len(members)))
        # S2: scalars, an inline array and a raw-union field.
        arr_elem = rng.choice([U8, I16, F32, F64, U64])
        arr_n = 2 + rng.range(4)
        self.S2 = self.add_struct("S2", [
            ("g%d" % i, self.rand_field()) for i in range(1 + rng.range(2))] + [
            ("arr", Arr("[%d]%s" % (arr_n, arr_elem.name), arr_n, arr_elem,
                        declared=False)),
            ("u", self.U0),
        ])
        # S3: the wide struct: a 128-bit field, an f16, and random extras.
        self.S3 = self.add_struct("S3", [
            ("w", rng.choice([U128, I128])),
            ("h", F16),
        ] + [("g%d" % i, self.rand_field()) for i in range(1 + rng.range(3))])
        # Top-level aggregate types passed by value.
        self.A0 = self.add_array_decl("A0", 3, self.S0)
        self.A1 = self.add_array_decl("A1", 4, rng.choice([U8, I16, F32, F64, U64]))
        self.TU0 = self.add_taggedunion(
            "TU0", [U32, U64, self.S0], rng.range(3))
        self.D0 = self.add_distinct("D0", self.S1)
        self.D1 = self.add_distinct("D1", U64)
        self.add_decl("POOL: [16]u32 = {%s}" % ", ".join(
            hex(rng.next_u64() & 0xffffffff) for _ in range(16)))
        self.add_decl("")
        self.agg = [self.S0, self.S1, self.U0, self.S2, self.S3,
                    self.A0, self.A1, self.TU0, self.D0, self.D1]

    # -- dump generation ----------------------------------------------------
    def gen_dump(self, ty):
        name = "dump_" + ty.name
        self.dumps[ty.name] = name
        self.add_proc("%s :: proc(tag: string, v: %s) -> u64 {" % (name, ty.name))
        self.add_proc("\th: u64 = %s" % HASH0)
        if ty.kind == "distinct" and ty.base.kind == "scalar":
            self.dump_leaf("v", "", ty.base, "\t")
        elif ty.kind == "distinct":
            self.add_proc("\treturn %s(tag, %s(v))" % (self.dumps[ty.base.name], ty.base.name))
            self.add_proc("}")
            self.add_proc("")
            return name
        else:
            self.dump_walk(ty, "v", "", "\t")
        self.add_proc("\treturn h")
        self.add_proc("}")
        self.add_proc("")
        return name

    def dump_walk(self, ty, expr, path, indent):
        if ty.kind == "scalar":
            self.dump_leaf(expr, path, ty, indent)
        elif ty.kind == "struct":
            for f, t in ty.fields:
                self.dump_walk(t, "%s.%s" % (expr, f),
                               (path + "." + f) if path else f, indent)
        elif ty.kind == "array":
            for i in range(ty.n):
                self.dump_walk(ty.elem, "%s[%d]" % (expr, i),
                               "%s[%d]" % (path, i), indent)
        elif ty.kind == "rawunion":
            f, t = ty.members[ty.active]
            self.dump_walk(t, "%s.%s" % (expr, f),
                           (path + "." + f) if path else f, indent)
        elif ty.kind == "taggedunion":
            q = "q%d" % self.qn
            self.qn += 1
            self.add_proc("%sswitch %s in %s {" % (indent, q, expr))
            for t in ty.members:
                self.add_proc("%scase %s:" % (indent, t.name))
                self.dump_walk(t, q, "%s:%s" % (path, t.name) if path else t.name,
                               indent + "\t")
            self.add_proc("%scase:" % indent)
            self.add_proc('%s\tfmt.printf("%%s.??\\n", tag)' % indent)
            self.add_proc("%s\th = (h ~ 0xdead) * %s" % (indent, PRIME))
            self.add_proc("%s}" % indent)
        elif ty.kind == "distinct":
            # only reached for nested distinct types, which the generator does
            # not build; keep it honest anyway.
            self.dump_walk(ty.base, "%s(%s)" % (ty.base.name, expr), path, indent)
        else:
            raise AssertionError(ty.kind)

    def dump_leaf(self, expr, path, s, indent):
        suffix, args, hv = self.value_parts(expr, s)
        self.add_proc('%sfmt.printf("%%s.%%s%s\\n", tag, "%s", %s)' % (
            indent, suffix, path, args))
        self.add_proc("%sh = (h ~ %s) * %s" % (indent, hv, PRIME))

    # -- mutation -----------------------------------------------------------
    def collect_mutable(self, ty, expr, out):
        if ty.kind == "scalar":
            out.append((expr, ty))
        elif ty.kind == "struct":
            for f, t in ty.fields:
                self.collect_mutable(t, "%s.%s" % (expr, f), out)
        elif ty.kind == "array":
            for i in range(ty.n):
                self.collect_mutable(ty.elem, "%s[%d]" % (expr, i), out)
        elif ty.kind == "rawunion":
            f, t = ty.members[ty.active]
            self.collect_mutable(t, "%s.%s" % (expr, f), out)
        # tagged unions and distinct types are mutated structurally below

    def mut_scalar(self, expr, s, indent):
        rng = self.rng
        if s.cat == "int":
            op = rng.choice(["+", "~", "&", "|", "-"])
            k = int_literal(s, edge_pattern(rng, s))
            self.add_proc("%s%s = %s %s %s" % (indent, expr, expr, op, k))
        elif s.cat == "float":
            self.add_proc("%s%s = %s + %s" % (indent, expr, expr, self.scalar_literal(s)))
        elif s.cat == "bool":
            self.add_proc("%s%s = !%s" % (indent, expr, expr))
        else:
            self.add_proc("%s%s = %s == nil ? &POOL[%d] : nil" % (
                indent, expr, expr, rng.range(16)))

    def mutate(self, ty, var, indent):
        rng = self.rng
        if ty.kind == "taggedunion":
            q = self.tmp("q")
            self.add_proc("%sswitch %s in %s {" % (indent, q, var))
            for t in ty.members:
                self.add_proc("%scase %s:" % (indent, t.name))
                if t.kind == "scalar":
                    tt = self.tmp()
                    self.add_proc("%s\t%s := %s" % (indent, tt, q))
                    self.mut_scalar(tt, t, indent + "\t")
                    self.add_proc("%s\t%s = %s(%s)" % (indent, var, ty.name, tt))
                else:
                    self.add_proc("%s\t%s = %s(mut_%s(%s))" % (
                        indent, var, ty.name, t.name, q))
            self.add_proc("%s}" % indent)
            return
        if ty.kind == "distinct":
            if ty.base.kind == "scalar":
                t = self.tmp()
                self.add_proc("%s%s := %s(%s)" % (indent, t, ty.base.name, var))
                self.mut_scalar(t, ty.base, indent)
                self.add_proc("%s%s = %s(%s)" % (indent, var, ty.name, t))
            else:
                t = self.tmp()
                self.add_proc("%s%s := %s(%s)" % (indent, t, ty.base.name, var))
                self.mutate(ty.base, t, indent)
                self.add_proc("%s%s = %s(%s)" % (indent, var, ty.name, t))
            return
        leaves = []
        self.collect_mutable(ty, var, leaves)
        if not leaves:
            return
        expr, s = rng.choice(leaves)
        self.mut_scalar(expr, s, indent)

    # -- per-type procedures ------------------------------------------------
    def gen_agg_procs(self, ty):
        self.gen_dump(ty)
        self.add_proc("id_%s :: proc(x: %s) -> %s {" % (ty.name, ty.name, ty.name))
        self.add_proc("\treturn x")
        self.add_proc("}")
        self.add_proc("")
        self.add_proc("mut_%s :: proc(x: %s) -> %s {" % (ty.name, ty.name, ty.name))
        self.add_proc("\ty := x")
        self.mutate(ty, "y", "\t")
        self.add_proc("\treturn y")
        self.add_proc("}")
        self.add_proc("")

    def gen_pair(self, ty):
        self.pair_types.append(ty)
        self.add_proc("pair_%s :: proc(a, b: %s) -> (%s, %s) {" % (
            ty.name, ty.name, ty.name, ty.name))
        self.add_proc("\treturn b, a")
        self.add_proc("}")
        self.add_proc("")

    def gen_mix(self, ty):
        self.mix_types.append(ty)
        self.add_proc("mix_%s :: proc(a: %s, n: u64) -> (u64, %s, bool) {" % (
            ty.name, ty.name, ty.name))
        self.add_proc("\ty := a")
        self.mutate(ty, "y", "\t")
        self.add_proc("\treturn n ~ 0x9e3779b97f4a7c15, y, (n & 1) != 0")
        self.add_proc("}")
        self.add_proc("")

    def gen_fixed_procs(self):
        self.add_proc("poly_id :: proc(x: $X) -> X {")
        self.add_proc("\treturn x")
        self.add_proc("}")
        self.add_proc("")
        self.add_proc("poly_swap :: proc(a: $A, b: $B) -> (B, A) {")
        self.add_proc("\treturn b, a")
        self.add_proc("}")
        self.add_proc("")
        self.add_proc("mm :: proc(a: %s, b: u32, c: %s, d: f64) -> (%s, u32, %s, f64) {" % (
            self.S0.name, self.S1.name, self.S1.name, self.S0.name))
        self.add_proc("\tc0 := c")
        self.mutate(self.S1, "c0", "\t")
        self.add_proc("\treturn c0, b ~ 0x55, a, d + 1.5")
        self.add_proc("}")
        self.add_proc("")
        self.add_proc("many :: proc(a: %s, n: u32, b: %s, m: f64, c: %s) -> (%s, f64, %s, %s, u32) {" % (
            self.S0.name, self.S1.name, self.S2.name,
            self.S2.name, self.S1.name, self.S0.name))
        self.add_proc("\treturn c, m + 0.25, b, a, n ~ 0x9e37")
        self.add_proc("}")
        self.add_proc("")

    def gen_procs(self):
        for ty in self.agg:
            self.gen_agg_procs(ty)
        picks = self.rng.shuffle(self.agg)
        self.gen_pair(picks[0])
        self.gen_pair(picks[1])
        self.gen_mix(picks[2])
        self.gen_mix(picks[3])
        self.gen_fixed_procs()

    # -- main ---------------------------------------------------------------
    def fold_dump(self, ty, expr, tag):
        self.add_body("\tacc = acc * %s ~ %s(\"%s\", %s)" % (
            PRIME, self.dumps[ty.name], tag, expr))

    def fold_scalar(self, expr, s, tag):
        suffix, args, hv = self.value_parts(expr, s)
        self.add_body('\tfmt.printf("%s%s\\n", %s)' % (tag, suffix, args))
        self.add_body("\tacc = acc * %s ~ %s" % (PRIME, hv))

    def op_id(self):
        t = self.rng.choice(self.agg)
        self.add_body("// op")
        r = self.tmp("r")
        self.add_body("\t%s := id_%s(v_%s)" % (r, t.name, t.name))
        self.fold_dump(t, r, "k" + r)

    def op_id_literal(self):
        t = self.rng.choice(self.agg)
        self.add_body("// op")
        r = self.tmp("r")
        self.add_body("\t%s := id_%s(%s)" % (r, t.name, self.literal(t)))
        self.fold_dump(t, r, "k" + r)

    def op_mut_nested(self):
        t = self.rng.choice(self.agg)
        self.add_body("// op")
        r = self.tmp("r")
        self.add_body("\t%s := id_%s(mut_%s(v_%s))" % (r, t.name, t.name, t.name))
        self.fold_dump(t, r, "k" + r)

    def op_procvalue(self):
        t = self.rng.choice(self.agg)
        self.add_body("// op")
        pv, r = self.tmp("pv"), self.tmp("r")
        self.add_body("\t%s := id_%s" % (pv, t.name))
        self.add_body("\t%s := %s(v_%s)" % (r, pv, t.name))
        self.fold_dump(t, r, "k" + r)

    def op_poly_id(self):
        t = self.rng.choice(self.agg)
        self.add_body("// op")
        r = self.tmp("r")
        self.add_body("\t%s := poly_id(v_%s)" % (r, t.name))
        self.fold_dump(t, r, "k" + r)

    def op_poly_swap(self):
        a, b = self.rng.shuffle(self.agg)[:2]
        self.add_body("// op")
        ra, rb = self.tmp("r"), self.tmp("r")
        self.add_body("\t%s, %s := poly_swap(v_%s, v_%s)" % (ra, rb, a.name, b.name))
        self.fold_dump(b, ra, "k" + ra)
        self.fold_dump(a, rb, "k" + rb)

    def op_pair(self):
        t = self.rng.choice(self.pair_types)
        self.add_body("// op")
        ra, rb = self.tmp("r"), self.tmp("r")
        self.add_body("\t%s, %s := pair_%s(v_%s, %s)" % (
            ra, rb, t.name, t.name, self.literal(t)))
        self.fold_dump(t, ra, "k" + ra)
        self.fold_dump(t, rb, "k" + rb)

    def op_mix(self):
        t = self.rng.choice(self.mix_types)
        self.add_body("// op")
        rn, r, rok = self.tmp("rn"), self.tmp("r"), self.tmp("ok")
        self.add_body("\t%s, %s, %s := mix_%s(v_%s, %s)" % (
            rn, r, rok, t.name, t.name, hex(self.rng.next_u64())))
        self.fold_scalar(rn, U64, "k" + rn)
        self.fold_dump(t, r, "k" + r)
        self.fold_scalar(rok, BOOL, "k" + rok)

    def op_mm(self):
        self.add_body("// op")
        ra, rb, rc, rd = self.tmp("r"), self.tmp("r"), self.tmp("r"), self.tmp("r")
        self.add_body("\t%s, %s, %s, %s := mm(v_%s, u32(%s), v_%s, f64(1.25))" % (
            ra, rb, rc, rd, self.S0.name, hex(self.rng.next_u64() & 0xffffffff),
            self.S1.name))
        self.fold_dump(self.S1, ra, "k" + ra)
        self.fold_scalar(rb, U32, "k" + rb)
        self.fold_dump(self.S0, rc, "k" + rc)
        self.fold_scalar(rd, F64, "k" + rd)

    def op_field(self):
        self.add_body("// op")
        r = self.tmp("r")
        self.add_body("\t%s := id_%s(v_%s.inner)" % (r, self.S0.name, self.S1.name))
        self.fold_dump(self.S0, r, "k" + r)

    def op_array_elem(self):
        self.add_body("// op")
        r = self.tmp("r")
        self.add_body("\t%s := id_%s(v_%s[1])" % (r, self.S0.name, self.A0.name))
        self.fold_dump(self.S0, r, "k" + r)

    def op_ptr_deref(self):
        self.add_body("// op")
        pp, r = self.tmp("pp"), self.tmp("r")
        self.add_body("\t%s := &v_%s" % (pp, self.S0.name))
        self.add_body("\t%s := id_%s(%s^)" % (r, self.S0.name, pp))
        self.fold_dump(self.S0, r, "k" + r)

    def op_distinct(self):
        self.add_body("// op")
        r = self.tmp("r")
        if self.rng.range(2) == 0:
            self.add_body("\t%s := id_%s(v_%s)" % (r, self.D0.name, self.D0.name))
            self.fold_dump(self.D0, r, "k" + r)
        else:
            self.add_body("\t%s := id_%s(%s(%s))" % (
                r, self.D0.name, self.D0.name, self.literal(self.S1)))
            self.fold_dump(self.D0, r, "k" + r)

    def op_tagged(self):
        self.add_body("// op")
        r = self.tmp("r")
        member = self.rng.choice([U32, U64, self.S0])
        self.add_body("\tv_%s = %s" % (
            self.TU0.name, self.tagged_value(self.TU0, member)))
        self.add_body("\t%s := id_%s(v_%s)" % (r, self.TU0.name, self.TU0.name))
        self.fold_dump(self.TU0, r, "k" + r)

    def op_many(self):
        self.add_body("// op")
        ra, rb, rc, rd, re = (self.tmp("r") for _ in range(5))
        self.add_body("\t%s, %s, %s, %s, %s := many(v_%s, u32(%s), v_%s, f64(2.5), v_%s)" % (
            ra, rb, rc, rd, re, self.S0.name,
            hex(self.rng.next_u64() & 0xffffffff), self.S1.name, self.S2.name))
        self.fold_dump(self.S2, ra, "k" + ra)
        self.fold_scalar(rb, F64, "k" + rb)
        self.fold_dump(self.S1, rc, "k" + rc)
        self.fold_dump(self.S0, rd, "k" + rd)
        self.fold_scalar(re, U32, "k" + re)

    def gen_main(self):
        self.add_body("main :: proc() {")
        for t in self.agg:
            self.add_body("\tv_%s := %s" % (t.name, self.literal(t)))
        self.add_body("\tacc: u64 = %s" % HASH0)
        self.add_body("")
        ops = [self.op_id, self.op_id_literal, self.op_mut_nested,
               self.op_procvalue, self.op_poly_id, self.op_poly_swap,
               self.op_pair, self.op_mix, self.op_mm, self.op_field,
               self.op_array_elem, self.op_ptr_deref, self.op_distinct,
               self.op_tagged, self.op_many]
        for op in ops:
            op()
        for _ in range(4):
            self.rng.choice(ops)()
        self.add_body("")
        self.add_body('\tfmt.printf("state %016x\\n", acc)')
        self.add_body("}")

    # -- whole program ------------------------------------------------------
    def gen(self):
        self.gen_types()
        self.gen_procs()
        self.gen_main()
        out = ["// generated by tools/abi_diff_gen.py --seed %d" % self.seed,
               "package main",
               "",
               'import "core:fmt"',
               ""]
        out.extend(self.decls)
        out.extend(self.procs)
        out.extend(self.body)
        return "\n".join(out) + "\n"


def gen_program(seed):
    return Gen(seed).gen()


# ---------------------------------------------------------------- harness

def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return (p.returncode, p.stdout.decode("utf-8", "replace"),
                p.stderr.decode("utf-8", "replace"))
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


def oracle_build_and_run(oracle, src, out, env, build_timeout, run_timeout):
    code, stdout, stderr = run_cmd(
        [oracle, "build", src, "-file", "-out:" + out], build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def same(a, b):
    return a[0] == b[0] and (a[0] != 0 or a[1] == b[1])


def classify(d, s, o):
    """A label for how the three compilers agree on one program."""
    if d[0] == "build-fail" and s[0] == "build-fail" and (o is None or o[0] == "build-fail"):
        return "invalid"
    if d[0] == "timeout" and s[0] == "timeout":
        return "timeout"
    if o is None:
        return "same" if same(d, s) else "direct-vs-ssa"
    if same(d, o) and same(s, o):
        return "same"
    if same(d, o):
        return "ssa-wrong"
    if same(s, o):
        return "direct-wrong"
    if same(d, s):
        return "shared-wrong"
    return "all-differ"


def evaluate(src_text, workdir, opts, tag):
    """Write, build and run one program with every compiler; classify."""
    src = os.path.join(workdir, tag + ".odin")
    with open(src, "w") as f:
        f.write(src_text)
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    res = {}
    for backend in ("direct", "ssa"):
        out = os.path.join(workdir, tag + "_" + backend)
        res[backend] = build_and_run(opts.odinc, src, out, backend, env,
                                    opts.build_timeout, opts.run_timeout)
        if os.path.exists(out):
            os.remove(out)
    o = None
    if opts.oracle:
        oout = os.path.join(workdir, tag + "_oracle")
        o = oracle_build_and_run(opts.oracle, src, oout, env,
                                 opts.build_timeout, opts.run_timeout)
        if os.path.exists(oout):
            os.remove(oout)
    label = classify(res["direct"], res["ssa"], o)
    return label, res, o, src


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def report(seed, label, res, o, src, keep):
    d, s = res["direct"], res["ssa"]
    print("seed %d: %s" % (seed, label.upper()))
    if d[0] == "build-fail" or s[0] == "build-fail":
        for name, r in (("direct", d), ("ssa", s), ("oracle", o)):
            if r is not None and r[0] == "build-fail":
                print("  %s build failed: %s" % (name, r[2][-400:].replace("\n", "\n    ")))
    elif d[0] != s[0]:
        print("  exit codes direct=%r ssa=%r" % (d[0], s[0]))
    else:
        diff = first_diff_lines(d[1], s[1])
        if diff:
            print("  first stdout diff at line %d:\n    direct: %s\n    ssa:    %s" % diff)
        else:
            print("  stderr differs: direct=%r ssa=%r" % (d[2][-300:], s[2][-300:]))
    if o is not None:
        for name, r in (("direct", d), ("ssa", s)):
            if o[0] == 0 and r[0] == 0:
                diff = first_diff_lines(r[1], o[1])
                if diff is None:
                    print("  oracle: %s matches the oracle" % name)
                else:
                    print("  oracle: %s differs at line %d:\n    %s: %s\n    oracle: %s" % (
                        name, diff[0], name, diff[1], diff[2]))
            else:
                print("  oracle: %s (exit %r)" % (name, o[0]))
        with open(os.path.join(keep, os.path.basename(src) + ".oracle.out"), "w") as f:
            f.write(o[1])
    for name, r in (("direct", d), ("ssa", s)):
        with open(os.path.join(keep, os.path.basename(src) + "." + name + ".out"), "w") as f:
            f.write(r[1])


def one_seed(seed, opts, workdir):
    src_text = gen_program(seed)
    label, res, o, src = evaluate(src_text, workdir, opts, "seed_%d" % seed)
    return seed, label, res, o, src


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="abi_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    counts = {}
    bad = []
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, label, res, o, src = fut.result()
            done += 1
            counts[label] = counts.get(label, 0) + 1
            if label == "same":
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad.append(seed)
            report(seed, label, res, o, src, keep)
    print("%d seeds run from %d: %s (work dir %s)" % (
        done, opts.sweep,
        ", ".join("%d %s" % (v, k) for k, v in sorted(counts.items())), keep))
    if bad:
        print("diverging seeds: %s" % " ".join(str(s) for s in bad))
    return 1 if bad else 0


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    workdir = tempfile.mkdtemp(prefix="abi_min_",
                              dir=os.environ.get("TMPDIR", "/var/tmp"))

    def classify_text(src_text):
        label, _, _, _ = evaluate(src_text, workdir, opts, "min")
        return label

    target = classify_text(text)
    if target in ("same", "invalid", "timeout"):
        # Nothing worth shrinking: "invalid" would trivially survive removing
        # every block (a truncated file still does not build).
        print("nothing to minimize: classification is %s" % target)
        return 1
    print("target classification: %s" % target)

    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l.strip() == "// op"]
    if not starts:
        print("no // op markers to minimize over")
        return 1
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
            if trial != blocks and classify_text(rebuild(trial)) == target:
                blocks = trial
                removed = True
            else:
                i += chunk
        if not removed:
            chunk //= 2
    final = rebuild(blocks)
    out = opts.out or (opts.minimize + ".min.odin")
    with open(out, "w") as f:
        f.write(final)
    print("minimized program written to %s (%d lines, %d op blocks left)" % (
        out, final.count("\n") + 1, len(blocks)))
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
    ap.add_argument("--oracle", help="official odin binary used to classify divergences")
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
