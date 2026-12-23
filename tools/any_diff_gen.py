#!/usr/bin/env python3
"""Deterministic `any`-conversion differential generator for the odinc backends.

Emits small, self-contained Odin programs that build values of several shapes
and put them through `any`: implicit `any = expr` and explicit `any(expr)`
conversions of initialized and zero-valued locals (named and anonymous
structs, arrays, slices, maps), struct fields read once and repeatedly (the
shape behind the any_uninit_named_struct_field regression), array elements,
union members, pointer dereferences and procedure results; type assertions
with and without `ok` (including guaranteed failures), type switches, nested
`any`, `any` stored in struct fields / arrays / slices / maps, core:reflect
(`any_base`, `any_data`, `type_info_of`, typeid comparisons) and fmt printing.

Every value goes through `probe`, which prints one line per boxing: the
dynamic type name (`%T`), a content hash, whether the `any` is nil and the
base type name.  The program is fully deterministic (a local splitmix64 PRNG,
no dependence on Python's random module), so a failing seed can be re-run
alone.

usage:
  tools/any_diff_gen.py --seed 0                 # print the program
  tools/any_diff_gen.py --sweep 0 --count 800    # direct vs SSA differential
  tools/any_diff_gen.py --minimize prog.odin     # ddmin a diverging program

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout and compares stdout and exit
code; a divergence keeps the program under --keep for minimization and is
classified against the official compiler with --oracle.  With --oracle-all the
oracle is also built for agreeing seeds, which catches odinc-vs-reference
differences that both odinc backends share (type names, type identity).
Pass --odin-root (or export ODIN_ROOT) so the generated programs can import
core:fmt and core:reflect.
"""

import argparse
import concurrent.futures
import os
import subprocess
import sys
import tempfile

MASK64 = (1 << 64) - 1
PRIME = "0x100000001b3"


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


# Field types usable in the generated structs: (odin type, hash statement).
FIELD_TYPES = [
    ("i32", "h = (h ~ u64(u32(v.%(f)s))) * %(p)s"),
    ("u64", "h = (h ~ v.%(f)s) * %(p)s"),
    ("u8", "h = (h ~ u64(v.%(f)s)) * %(p)s"),
    ("i16", "h = (h ~ u64(u16(v.%(f)s))) * %(p)s"),
    ("u32", "h = (h ~ u64(v.%(f)s)) * %(p)s"),
    ("bool", "h = (h ~ u64(v.%(f)s ? 1 : 0)) * %(p)s"),
    ("string", "for ch in v.%(f)s { h = (h ~ u64(ch)) * %(p)s }"),
]


def field_literal(rng, typ):
    if typ == "i32":
        return str(rng.next_u64() % 2000 - 1000)
    if typ == "u64":
        return hex(rng.next_u64())
    if typ == "u8":
        return hex(rng.next_u64() & 0xff)
    if typ == "i16":
        return str(rng.next_u64() % 200 - 100)
    if typ == "u32":
        return hex(rng.next_u64() & 0xffffffff)
    if typ == "bool":
        return rng.choice(["true", "false"])
    if typ == "string":
        n = 1 + rng.range(4)
        return '"%s"' % "".join(chr(ord('a') + rng.range(26)) for _ in range(n))
    raise AssertionError(typ)


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.lines = []
        self.label = 0
        self.tmp = 0

    # -- emission helpers ---------------------------------------------------
    def add(self, line=""):
        self.lines.append(line)

    def next_label(self):
        n = self.label
        self.label += 1
        return n

    def next_tmp(self):
        n = self.tmp
        self.tmp += 1
        return "t%d" % n

    def weighted(self, pairs):
        total = sum(w for _, w in pairs)
        r = self.rng.range(total)
        for fn, w in pairs:
            if r < w:
                return fn
            r -= w
        return pairs[-1][0]

    # -- per-seed type shapes ----------------------------------------------
    def gen_shapes(self):
        rng = self.rng
        n = 3 + rng.range(3)
        self.s_fields = []
        used = set()
        for i in range(n):
            while True:
                typ, _ = rng.choice(FIELD_TYPES)
                name = "f%d" % i
                if name not in used:
                    break
            used.add(name)
            self.s_fields.append((name, typ))
        self.s_init = ", ".join(
            "%s = %s" % (f, field_literal(rng, t)) for f, t in self.s_fields)
        self.s_ret_set = []
        for f, t in self.s_fields:
            if t == "bool":
                v = "n & 1 == 0"
            elif t == "string":
                v = 'n & 1 == 0 ? "odd" : "even"'
            else:
                v = "%s(n)" % t
            self.s_ret_set.append("s.%s = %s" % (f, v))

    # -- program ------------------------------------------------------------
    def gen(self):
        rng = self.rng
        self.gen_shapes()
        self.add("// generated by tools/any_diff_gen.py --seed %d" % self.seed)
        self.add("#+feature dynamic-literals")
        self.add("package main")
        self.add("")
        self.add('import "core:fmt"')
        self.add('import "core:reflect"')
        self.add("")

        # Types.
        self.add("S :: struct {")
        for f, t in self.s_fields:
            self.add("\t%s: %s," % (f, t))
        self.add("}")
        self.add("")
        self.add("AS :: struct {")
        self.add("\ttag: u32,")
        self.add("\tval: any,")
        self.add("\talt: any,")
        self.add("}")
        self.add("")
        self.add("U :: union {")
        self.add("\ti32,")
        self.add("\tu64,")
        self.add("\tS,")
        self.add("\tstring,")
        self.add("}")
        self.add("")
        self.add("E :: enum u8 { e0, e1, e5 = 5, e6 }")
        self.add("")
        self.add("MAP_KEYS :: [?]i32{0, 1, 7, 42}")
        self.add("")

        # Content hash of the boxed value, by dynamic type.
        self.add("hash_any :: proc(a: any) -> u64 {")
        self.add("\th := u64(0xcbf29ce484222325)")
        self.add("\tswitch v in a {")
        self.add("\tcase i32:")
        self.add("\t\th = (h ~ u64(u32(v))) * %s" % PRIME)
        self.add("\tcase u64:")
        self.add("\t\th = (h ~ v) * %s" % PRIME)
        self.add("\tcase u8:")
        self.add("\t\th = (h ~ u64(v)) * %s" % PRIME)
        self.add("\tcase bool:")
        self.add("\t\th = (h ~ u64(v ? 1 : 0)) * %s" % PRIME)
        self.add("\tcase string:")
        self.add("\t\tfor ch in v { h = (h ~ u64(ch)) * %s }" % PRIME)
        self.add("\tcase E:")
        self.add("\t\th = (h ~ u64(v)) * %s" % PRIME)
        self.add("\tcase S:")
        for f, t in self.s_fields:
            stmt = dict(FIELD_TYPES)[t] % {"f": f, "p": PRIME}
            self.add("\t\t" + stmt)
        self.add("\tcase ^S:")
        self.add("\t\tif v != nil {")
        for f, t in self.s_fields:
            stmt = dict(FIELD_TYPES)[t] % {"f": f, "p": PRIME}
            self.add("\t\t\t" + stmt)
        self.add("\t\t}")
        self.add("\tcase ^i32:")
        self.add("\t\tif v != nil { h = (h ~ u64(u32(v^))) * %s }" % PRIME)
        self.add("\tcase [4]i32:")
        self.add("\t\tfor e in v { h = (h ~ u64(u32(e))) * %s }" % PRIME)
        self.add("\tcase []i32:")
        self.add("\t\tfor e in v { h = (h ~ u64(u32(e))) * %s }" % PRIME)
        self.add("\tcase map[i32]u64:")
        self.add("\t\th = (h ~ u64(len(v))) * %s" % PRIME)
        self.add("\t\tfor k in MAP_KEYS {")
        self.add("\t\t\th = (h ~ v[k]) * %s" % PRIME)
        self.add("\t\t}")
        self.add("\tcase []any:")
        self.add("\t\tfor e in v { h = (h ~ hash_any(e)) * %s }" % PRIME)
        self.add("\tcase [6]any:")
        self.add("\t\tfor e in v { h = (h ~ hash_any(e)) * %s }" % PRIME)
        self.add("\tcase struct{p: i32, q: u64}:")
        self.add("\t\th = (h ~ u64(u32(v.p))) * %s" % PRIME)
        self.add("\t\th = (h ~ v.q) * %s" % PRIME)
        self.add("\tcase AS:")
        self.add("\t\th = (h ~ u64(v.tag)) * %s" % PRIME)
        self.add("\t\th = (h ~ hash_any(v.val)) * %s" % PRIME)
        self.add("\t\th = (h ~ hash_any(v.alt)) * %s" % PRIME)
        self.add("\tcase U:")
        self.add("\t\tswitch x in v {")
        self.add("\t\tcase i32:")
        self.add("\t\t\th = (h ~ u64(u32(x))) * %s" % PRIME)
        self.add("\t\tcase u64:")
        self.add("\t\t\th = (h ~ x) * %s" % PRIME)
        self.add("\t\tcase S:")
        for f, t in self.s_fields:
            stmt = dict(FIELD_TYPES)[t] % {"f": f, "p": PRIME}
            self.add("\t\t\t" + stmt.replace("v.", "x."))
        self.add("\t\tcase string:")
        self.add("\t\t\tfor ch in x { h = (h ~ u64(ch)) * %s }" % PRIME)
        self.add("\t\t}")
        self.add("\tcase:")
        self.add("\t\th = h ~ 0xdead")
        self.add("\t}")
        self.add("\treturn h")
        self.add("}")
        self.add("")

        # One line per boxing: type name, content hash, nilness, base type.
        self.add("probe :: proc(tag: int, a: any) {")
        self.add('\tfmt.printf("L%03d %T %016x nil=%v\\n", tag, a, hash_any(a), a == nil)')
        self.add("}")
        self.add("")
        self.add("// Digest of the base type reflect.any_base yields. The base")
        self.add("// *id* is not comparable across compilers (a named aggregate has")
        self.add("// no separate anonymous base id in odinc's type table), but its")
        self.add("// size and alignment must match the original type's.")
        self.add("base_digest :: proc(a: any) -> u64 {")
        self.add("\tb := reflect.any_base(a)")
        self.add("\tif b == nil { return 0 }")
        self.add("\th := u64(0xcbf29ce484222325)")
        self.add("\th = (h ~ u64(reflect.size_of_typeid(b.id))) * %s" % PRIME)
        self.add("\th = (h ~ u64(reflect.align_of_typeid(b.id))) * %s" % PRIME)
        self.add("\th = (h ~ u64(reflect.size_of_typeid(a.id))) * %s" % PRIME)
        self.add("\treturn h")
        self.add("}")
        self.add("")

        # Helper procedures so values also arrive through the ABI.
        self.add("take :: proc(a: any) -> i32 {")
        self.add("\tv, ok := a.(i32)")
        self.add("\tif !ok { return -1 }")
        self.add("\treturn v")
        self.add("}")
        self.add("")
        self.add("ret_i32 :: proc(n: i32) -> i32 {")
        self.add("\treturn n * 3 + 1")
        self.add("}")
        self.add("")
        self.add("ret_s :: proc(n: u64) -> S {")
        self.add("\ts: S")
        for line in self.s_ret_set:
            self.add("\t" + line)
        self.add("\treturn s")
        self.add("}")
        self.add("")
        self.add("ret_u :: proc(k: i32) -> U {")
        self.add("\tif k & 1 == 0 { return i32(k) }")
        self.add("\treturn S{%s}" % ", ".join(
            "%s = %s" % (f, {"bool": "true", "string": '"u"'}.get(t, "1")) for f, t in self.s_fields))
        self.add("}")
        self.add("")
        self.add("ret_arr :: proc(n: i32) -> [4]i32 {")
        self.add("\treturn {n, n + 1, n + 2, n + 3}")
        self.add("}")
        self.add("")

        # Main state.
        self.add("main :: proc() {")
        self.add("\ts: S = S{%s}" % self.s_init)
        self.add("\ts0: S")
        self.add("\tanon: struct{p: i32, q: u64}")
        self.add("\tanon2: struct{p: i32, q: u64} = {7, 8}")
        self.add("\tarr: [4]i32 = {1, -2, 300, -40000}")
        self.add("\tsl: []i32 = arr[:]")
        self.add("\tm := map[i32]u64{0 = 11, 1 = 22, 7 = 33}")
        self.add("\tu: U")
        self.add("\tp: ^S = &s")
        self.add("\txi: i32 = -12345")
        self.add("\tpi: ^i32 = &xi")
        self.add("\tav: any")
        self.add("\tav2: any")
        self.add("\tas: AS")
        self.add("\tany_arr: [6]any")
        self.add("\tany_back: [3]any")
        self.add("\tany_sl: []any = any_back[:]")
        self.add("\tany_map := make(map[i32]any)")
        self.add("\te: E = .e1")
        self.add("\tstr: string = \"hello\"")
        self.add("")

        nops = 14 + rng.range(12)
        for _ in range(nops):
            self.add("// op")
            self.weighted([
                (self.op_field_repeat, 18),
                (self.op_uninit_struct, 8),
                (self.op_local_alias, 10),
                (self.op_array_elem, 8),
                (self.op_slice_elem, 5),
                (self.op_map_get, 6),
                (self.op_map_box, 4),
                (self.op_slice_box, 4),
                (self.op_union, 8),
                (self.op_ptr, 6),
                (self.op_proc_result, 8),
                (self.op_assert, 10),
                (self.op_switch, 8),
                (self.op_store_struct, 8),
                (self.op_store_container, 6),
                (self.op_nested, 5),
                (self.op_reflect, 8),
                (self.op_fmt, 6),
                (self.op_anon, 6),
                (self.op_struct_box, 5),
            ])()

        # Final state line: hashes of the long-lived state after all ops.
        self.add("// op")
        self.add('\tfmt.printf("FINAL %016x %016x %016x %016x %016x %016x\\n",')
        self.add("\t\thash_any(av), hash_any(av2), hash_any(any(s)), hash_any(any(arr)),")
        self.add("\t\thash_any(any(m)), hash_any(any(u)))")
        self.add('\tfmt.printf("FINAL2 %016x %016x %016x %016x\\n",')
        self.add("\t\thash_any(as.val), hash_any(as.alt), hash_any(any(any_sl)), hash_any(any(any_arr)))")
        self.add("}")
        return "\n".join(self.lines) + "\n"

    # -- shared fragments ---------------------------------------------------
    def probe(self, expr):
        lab = self.next_label()
        self.add("\tprobe(%d, %s)" % (lab, expr))

    def fields_of(self, base):
        if base == "anon2":
            return [("p", "i32"), ("q", "u64")]
        return self.s_fields

    def op_field_repeat(self):
        rng = self.rng
        base = rng.choice(["s", "s", "s0", "anon2"])
        fields = self.fields_of(base)
        f, ft = rng.choice(fields)
        n = 2 + rng.range(3)
        for _ in range(n):
            explicit = rng.range(2) == 0
            expr = "%s.%s" % (base, f)
            if explicit:
                self.add("\tav = any(%s)" % expr)
            else:
                self.add("\tav = %s" % expr)
            self.probe("av")
        if rng.range(2) == 0:
            self.probe("%s.%s" % (base, f))
        if rng.range(2) == 0:
            of, _ = rng.choice(fields)
            self.add("\tav = %s.%s" % (base, of))
            self.probe("av")
            self.add("\tav = %s.%s" % (base, f))
            self.probe("av")
        if ft == "i32":
            lab = self.next_label()
            self.add('\tfmt.printf("L%03d take=%%d\\n", take(%s.%s))' % (lab, base, f))

    def op_uninit_struct(self):
        rng = self.rng
        f, ft = rng.choice(self.s_fields)
        g, _ = rng.choice(self.s_fields)
        z = self.next_tmp()
        self.add("\t%s: S" % z)
        self.add("\tav = %s.%s" % (z, f))
        self.probe("av")
        self.add("\tav = %s.%s" % (z, f))
        self.probe("av")
        self.add("\tav = %s.%s" % (z, g))
        self.probe("av")
        self.add("\tav = %s.%s" % (z, f))
        self.probe("av")
        if ft == "i32":
            lab = self.next_label()
            self.add('\tfmt.printf("L%03d take=%%d\\n", take(%s.%s))' % (lab, z, f))

    def op_local_alias(self):
        rng = self.rng
        t = self.next_tmp()
        t2 = self.next_tmp()
        c = rng.next_u64() % 1000
        self.add("\t%s: i32" % t)
        self.add("\t%s: i32 = %d" % (t2, c))
        self.add("\tav = %s" % t)
        self.probe("av")
        self.add("\tav = %s" % t2)
        self.probe("av")
        self.add("\t%s += 5" % t2)
        self.probe("av")
        self.add("\t%s = -77" % t2)
        self.probe("av")
        self.add("\tav = any(%s)" % t)
        self.probe("av")

    def op_array_elem(self):
        rng = self.rng
        i = rng.range(4)
        j = rng.range(4)
        self.add("\tav = arr[%d]" % i)
        self.probe("av")
        self.add("\tav = arr[%d]" % i)
        self.probe("av")
        self.add("\tarr[%d] += 9" % i)
        self.probe("av")
        self.add("\tav = arr[%d]" % j)
        self.probe("av")

    def op_slice_elem(self):
        rng = self.rng
        i = rng.range(4)
        self.add("\tav = sl[%d]" % i)
        self.probe("av")
        self.add("\tav = sl[%d]" % i)
        self.probe("av")
        self.add("\tsl[%d] ~= 0x55" % i)
        self.probe("av")

    def op_map_get(self):
        rng = self.rng
        k = rng.choice([0, 1, 7])
        self.add("\tav = m[%d]" % k)
        self.probe("av")
        self.add("\tav = m[%d]" % k)
        self.probe("av")
        self.add("\tm[%d] += 3" % k)
        self.probe("av")
        lab = self.next_label()
        miss = 99 + rng.range(5)
        mv = self.next_tmp()
        self.add("\tif %s, %sok := m[%d]; %sok {" % (mv, mv, miss, mv))
        self.add("\t\tprobe(%d, %s)" % (lab, mv))
        self.add("\t} else {")
        self.add('\t\tfmt.printf("L%03d miss\\n")' % lab)
        self.add("\t}")

    def op_map_box(self):
        rng = self.rng
        k = rng.choice([0, 1, 7])
        self.add("\tav = m")
        self.probe("av")
        self.add("\tm[%d] = %s" % (k, hex(rng.next_u64())))
        self.probe("av")

    def op_slice_box(self):
        self.add("\tav = sl")
        self.probe("av")
        self.add("\tsl[0] += 1")
        self.probe("av")

    def op_union(self):
        rng = self.rng
        kind = rng.range(4)
        if kind == 0:
            self.add("\tu = i32(%d)" % (rng.next_u64() % 100 - 50))
            self.probe("u")
            self.probe("u.(i32)")
            lab = self.next_label()
            t = self.next_tmp()
            self.add("\t%s, %sok := u.(string)" % (t, t))
            self.add('\tfmt.printf("L%03d ok=%%v empty=%%v\\n", %sok, %s == "")' % (lab, t, t))
        elif kind == 1:
            self.add("\tu = u64(%s)" % hex(rng.next_u64()))
            self.probe("u")
            self.probe("u.(u64)")
        elif kind == 2:
            self.add("\tu = S{%s}" % self.s_init)
            self.probe("u")
            self.probe("u.(S)")
        else:
            self.add("\tu = %s" % rng.choice(['"union-str"', '"x"', '""']))
            self.probe("u")
            self.probe("u.(string)")
        self.add("\tav = u")
        self.probe("av")

    def op_ptr(self):
        rng = self.rng
        f, ft = rng.choice(self.s_fields)
        self.add("\tav = p^")
        self.probe("av")
        self.add("\tav = p.%s" % f)
        self.probe("av")
        self.add("\tav = p.%s" % f)
        self.probe("av")
        self.add("\tav = pi^")
        self.probe("av")
        self.add("\txi += 1")
        self.probe("av")

    def op_proc_result(self):
        rng = self.rng
        n = rng.next_u64() % 1000
        self.add("\tav = ret_i32(%d)" % n)
        self.probe("av")
        self.add("\tav = ret_s(%s)" % hex(rng.next_u64()))
        self.probe("av")
        rv = self.next_tmp()
        ar = self.next_tmp()
        self.add("\t%s := ret_u(i32(%d))" % (rv, rng.range(100) * 2))
        self.probe(rv)
        self.probe("%s.(i32)" % rv)
        self.add("\t%s := ret_arr(i32(%d))" % (ar, n))
        self.probe(ar)
        self.add("\tav = %s[%d]" % (ar, rng.range(4)))
        self.probe("av")

    def op_assert(self):
        rng = self.rng
        c = rng.next_u64() % 10000
        c2 = rng.next_u64()
        a, b, c3, d, e2, g = (self.next_tmp() for _ in range(6))
        self.add("\tav = i32(%d)" % c)
        lab = self.next_label()
        self.add("\t%s, %sok := av.(i32)" % (a, a))
        self.add('\tfmt.printf("L%03d ok=%%v v=%%d\\n", %sok, %s)' % (lab, a, a))
        lab = self.next_label()
        self.add("\t%s := av.(i32)" % b)
        self.add('\tfmt.printf("L%03d w=%%d\\n", %s)' % (lab, b))
        lab = self.next_label()
        self.add("\t%s, %sok := av.(string)" % (c3, c3))
        self.add('\tfmt.printf("L%03d qok=%%v qempty=%%v\\n", %sok, %s == "")' % (lab, c3, c3))
        self.add("\tav = u64(%s)" % hex(c2))
        lab = self.next_label()
        self.add("\t%s, %sok := av.(u64)" % (d, d))
        self.add('\tfmt.printf("L%03d pok=%%v pv=%%016x\\n", %sok, %s)' % (lab, d, d))
        lab = self.next_label()
        self.add("\t%s, %sok := av.(^S)" % (e2, e2))
        self.add('\tfmt.printf("L%03d fok=%%v fnil=%%v\\n", %sok, %s == nil)' % (lab, e2, e2))
        # Assertion of a field-boxed any, with the field's own type.
        f, ft = rng.choice(self.s_fields)
        self.add("\tav = s.%s" % f)
        lab = self.next_label()
        self.add("\t%s, %sok := av.(%s)" % (g, g, ft))
        self.add("\tif %sok {" % g)
        self.add("\t\tprobe(%d, %s)" % (lab, g))
        self.add("\t} else {")
        self.add('\t\tfmt.printf("L%03d field assert failed\\n")' % lab)
        self.add("\t}")

    def op_switch(self):
        rng = self.rng
        exprs = [
            "i32(%d)" % (rng.next_u64() % 500 - 250),
            "u64(%s)" % hex(rng.next_u64()),
            "S{%s}" % self.s_init,
            '"switch-me"',
            "sl",
            "arr",
            "e",
        ]
        self.add("\tav = %s" % rng.choice(exprs))
        self.add("\tswitch v in av {")
        self.add("\tcase nil:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-nil %%v\\n", v == nil)' % lab)
        self.add("\tcase i32:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-i32 %%d\\n", v)' % lab)
        self.add("\tcase u64:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-u64 %%016x\\n", v)' % lab)
        self.add("\tcase S:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-S %%v\\n", v)' % lab)
        self.add("\t\tprobe(%d, v)" % lab)
        self.add("\tcase string:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-str %%s\\n", v)' % lab)
        self.add("\tcase []i32:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-slice %%d %%d\\n", len(v), v[0])' % lab)
        self.add("\tcase [4]i32:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-arr %%d %%d\\n", len(v), v[3])' % lab)
        self.add("\tcase E:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-E %%v\\n", v)' % lab)
        self.add("\tcase:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d case-default %%T\\n", v)' % lab)
        self.add("\t}")

    def op_store_struct(self):
        rng = self.rng
        f, ft = rng.choice(self.s_fields)
        self.add("\tas.tag = u32(%d)" % (rng.next_u64() & 0xffffffff))
        self.add("\tas.val = s.%s" % f)
        self.probe("as.val")
        self.add("\tas.alt = as.val")
        self.probe("as.alt")
        self.add("\tav = as.val")
        self.probe("av")
        self.add("\tas.val = u64(%s)" % hex(rng.next_u64()))
        self.probe("as.val")
        self.probe("as.alt")
        self.add("\tas.alt = []i32{1, 2, 3}")
        self.probe("as.alt")
        self.probe("any(as)")

    def op_store_container(self):
        rng = self.rng
        i = rng.range(6)
        j = rng.range(3)
        k = rng.range(4)
        f, ft = rng.choice(self.s_fields)
        exprs = [
            "i32(%d)" % (rng.next_u64() % 1000),
            "u64(%s)" % hex(rng.next_u64()),
            "s.%s" % f,
            '"store"',
            "e",
        ]
        self.add("\tany_arr[%d] = %s" % (i, rng.choice(exprs)))
        self.probe("any_arr[%d]" % i)
        self.add("\tany_sl[%d] = %s" % (j, rng.choice(exprs)))
        self.probe("any_sl[%d]" % j)
        self.add("\tany_map[%d] = %s" % (k, rng.choice(exprs)))
        self.probe("any_map[%d]" % k)
        lab = self.next_label()
        mv = self.next_tmp()
        self.add("\tif %s, %sok := any_map[%d]; %sok {" % (mv, mv, k, mv))
        self.add("\t\tprobe(%d, %s)" % (lab, mv))
        self.add("\t}")

    def op_nested(self):
        rng = self.rng
        expr = rng.choice([
            "i32(%d)" % (rng.next_u64() % 100),
            "u64(%s)" % hex(rng.next_u64()),
            "s",
            '"nested"',
        ])
        t = self.next_tmp()
        t2 = self.next_tmp()
        self.add("\t%s: any = %s" % (t, expr))
        self.add("\t%s: any = %s" % (t2, t))
        self.probe(t2)
        self.probe(t)
        self.add("\tav = %s" % t)
        self.add("\tav2 = av")
        self.probe("av2")

    def op_reflect(self):
        rng = self.rng
        static_types = ["i32", "u64", "S", "[4]i32", "[]i32", "map[i32]u64", "^S", "E", "string", "U"]
        expr_and_type = [
            ("i32(%d)" % (rng.next_u64() % 100), "i32"),
            ("u64(%s)" % hex(rng.next_u64()), "u64"),
            ("s", "S"),
            ("arr", "[4]i32"),
            ("sl", "[]i32"),
            ("m", "map[i32]u64"),
            ("p", "^S"),
            ("e", "E"),
            ("str", "string"),
            ("u", "U"),
        ]
        expr, st = rng.choice(expr_and_type)
        self.add("\tav = %s" % expr)
        base = self.next_tmp()
        d = self.next_tmp()
        did = self.next_tmp()
        ti = self.next_tmp()
        self.add("\t%s := base_digest(av)" % base)
        self.add("\t%s, %s := reflect.any_data(av)" % (d, did))
        lab = self.next_label()
        self.add('\tfmt.printf("L%03d basedig=%%016x dnil=%%v sameid=%%v\\n", %s, %s != nil, %s == av.id)' % (lab, base, d, did))
        lab = self.next_label()
        self.add('\tfmt.printf("L%03d eqT=%%v equ64=%%v eqlocal=%%v\\n", av.id == typeid_of(%s), av.id == typeid_of(u64), av.id == typeid_of(i32))' % (lab, st))
        lab = self.next_label()
        self.add("\t%s := type_info_of(av.id)" % ti)
        self.add('\tfmt.printf("L%03d size=%%d align=%%d\\n", %s.size, %s.align)' % (lab, ti, ti))
        if st == "i32":
            lab = self.next_label()
            self.add('\tfmt.printf("L%03d is_nil=%%v\\n", reflect.is_nil(av))' % lab)

    def op_fmt(self):
        rng = self.rng
        expr = rng.choice([
            "i32(%d)" % (rng.next_u64() % 100 - 50),
            "u64(%s)" % hex(rng.next_u64()),
            "u8(%d)" % (rng.next_u64() & 0xff),
            "s",
            '"fmt-string"',
            "e",
            "arr",
            "sl",
            "true",
        ])
        self.add("\tav = %s" % expr)
        lab = self.next_label()
        self.add('\tfmt.printf("L%03d fmt-any %%v\\n", av)' % lab)
        lab = self.next_label()
        self.add('\tfmt.printf("L%03d fmt-T %%T\\n", av)' % lab)
        if rng.range(2) == 0:
            self.add("\tfmt.println(av)")

    def op_anon(self):
        rng = self.rng
        self.add("\tanon.p = i32(%d)" % (rng.next_u64() % 100))
        self.add("\tav = anon.p")
        self.probe("av")
        self.add("\tav = anon.p")
        self.probe("av")
        self.add("\tanon.q = u64(%s)" % hex(rng.next_u64()))
        self.probe("anon.q")
        an = self.next_tmp()
        self.add("\t%s := struct{p: i32, q: u64}{p = i32(%d), q = u64(%s)}" % (
            an, rng.next_u64() % 50, hex(rng.next_u64())))
        self.add("\tav = %s" % an)
        self.probe("av")
        self.add("\tav = %s.q" % an)
        self.probe("av")
        self.add("\tav = %s.p" % an)
        self.probe("av")

    def op_struct_box(self):
        rng = self.rng
        self.add("\tav = s")
        self.probe("av")
        self.add("\tav = s")
        self.probe("av")
        f, ft = rng.choice(self.s_fields)
        self.probe("s.%s" % f)
        self.add("\tav = anon2")
        self.probe("av")
        self.add("\tav = anon2.q")
        self.probe("av")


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


def oracle_result(opts, src, workdir, seed, env):
    oout = os.path.join(workdir, "seed_%d_oracle" % seed)
    code, so, se = run_cmd([opts.oracle, "build", src, "-file", "-out:" + oout],
                           opts.build_timeout, env)
    if code != 0:
        return ("build-fail", code, (so + se)[-2000:])
    return run_cmd([oout], opts.run_timeout, env)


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
    d, s = res["direct"], res["ssa"]
    # Compare exit code and stdout; both crashing with the same code agrees.
    same = d[0] == s[0] and (d[0] != 0 or d[1] == s[1])
    if same:
        if d[0] == "build-fail":
            # Identical build failures are not a backend divergence, but they
            # mean the generated program is invalid: never report them clean.
            return (seed, {"invalid": True}, res)
        if d[0] == "timeout":
            return (seed, {"timeout": True}, res)
        if opts.oracle_all and opts.oracle:
            o = oracle_result(opts, src, workdir, seed, env)
            if o[0] == 0 and d[0] == 0 and o[1] != d[1]:
                return (seed, {"oracle_diff": o}, res)
            if o[0] != d[0]:
                return (seed, {"oracle_diff": o}, res)
        return (seed, None, res)
    detail = {"direct": d, "ssa": s}
    if opts.oracle:
        detail["oracle"] = oracle_result(opts, src, workdir, seed, env)
    return (seed, detail, res)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="any_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    odiff = 0
    done = 0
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
            bad += 1
            if detail.get("invalid"):
                print("seed %d: INVALID  both backends failed to build: %r" % (
                    seed, res["direct"][2][-500:]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                print("seed %d: TIMEOUT  both backends timed out" % seed)
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if "oracle_diff" in detail:
                odiff += 1
                o = detail["oracle_diff"]
                d = res["direct"]
                print("seed %d: ORACLE-DIFF" % seed)
                print_oracle_diff(d, o)
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            print("seed %d: DIVERGE" % seed)
            report_divergence(seed, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d diverged, %d oracle-diff (work dir %s)" % (
        done, opts.sweep, done - bad, bad - odiff, odiff, keep))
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


def print_oracle_diff(d, o):
    if d[0] != o[0]:
        print("  exit codes odinc=%r oracle=%r" % (d[0], o[0]))
        return
    diff = first_diff_lines(d[1], o[1])
    if diff:
        print("  first stdout diff at line %d:\n    odinc:  %s\n    oracle: %s" % diff)
    else:
        print("  stderr differs: odinc=%r oracle=%r" % (d[2][-300:], o[2][-300:]))


def report_divergence(seed, detail, res, keep):
    d, s = res["direct"], res["ssa"]
    if d[0] != s[0]:
        print("  exit codes direct=%r ssa=%r" % (d[0], s[0]))
    else:
        diff = first_diff_lines(d[1], s[1])
        if diff:
            print("  first stdout diff at line %d:\n    direct: %s\n    ssa:    %s" % diff)
        else:
            print("  stderr differs: direct=%r ssa=%r" % (d[2][-300:], s[2][-300:]))
    o = detail.get("oracle")
    if o is not None:
        for name, out in (("direct", d), ("ssa", s)):
            if o[0] == 0 and out[0] == 0:
                do = first_diff_lines(out[1], o[1])
                if do is None:
                    print("  oracle: %s matches the oracle" % name)
                else:
                    print("  oracle: %s differs at line %d:\n    %s: %s\n    oracle: %s" % (
                        name, do[0], name, do[1], do[2]))
            else:
                print("  oracle: %s (exit %r)" % (name, o[0]))
    path = os.path.join(keep, "seed_%d.odin" % seed)
    for name, out in (("direct", d), ("ssa", s), ("oracle", o)):
        if out is not None:
            with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "w") as f:
                f.write(out[1])
    print("  program kept at %s" % path)


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    # Each op is preceded by a `// op` marker the generator emits; dropping
    # whole blocks keeps the file valid Odin (unused variables are allowed).
    starts = [i for i, l in enumerate(lines) if l == "// op"]
    workdir = tempfile.mkdtemp(prefix="any_min_",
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
        return d[0] != s[0] or (d[0] == 0 and d[1] != s[1])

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
    ap.add_argument("--oracle", help="official odin binary used to classify divergences")
    ap.add_argument("--oracle-all", action="store_true",
                    help="also build the oracle for agreeing seeds (odinc-vs-reference)")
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
