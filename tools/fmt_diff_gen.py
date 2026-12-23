#!/usr/bin/env python3
"""Deterministic fmt-formatting differential generator for the odinc backends.

Emits valid Odin programs that stress core:fmt's formatting engine: random
values of many types printed with many verbs, width/precision/flags, format
strings from literals, constants and runtime-built variables, and every
printing entry point (printf, println, print, tprintf, aprintf, bprintf,
sbprintf).  Integers of every width and sign (including i128/u128 edge
values), floats (f16/f32/f64 and endian variants, NaN/Inf/-0/subnormals),
complex, quaternion, bool, rune, string (ASCII/UTF-8/empty/embedded NUL),
cstring, enums, bit sets, pointers (nil only: an address would make the
output nondeterministic), typeid, arrays, slices, dynamic arrays, maps
(printed as len + per-key lookups, never iterated: map order is random),
structs (nested, with using), unions, any, matrices and variadic spreads.

Every program prints one tagged line per expression ("L%03d ..."), so the
direct backend, the SSA backend and the official compiler can be compared by
stdout bytes and exit code alone.  The program for a seed is fully
deterministic (a local splitmix64 PRNG; no dependence on Python's random
module), so a failed sweep can be re-run with just its seed.  Seed numbers
refer to a generator revision: extending the generator can change what a
seed produces (the revision is written into every generated program).

usage:
  tools/fmt_diff_gen.py --seed 7                    # print the program
  tools/fmt_diff_gen.py --sweep 0 --count 100       # direct vs SSA differential
  tools/fmt_diff_gen.py --sweep 0 --count 100 --oracle /path/to/odin  # + oracle
  tools/fmt_diff_gen.py --minimize prog.odin        # ddmin a diverging program

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) and, with --oracle, also with the official compiler; all
three must agree on stdout and exit code.  Pass --odin-root (or export
ODIN_ROOT) so the generated programs can import core:fmt.
"""

import argparse
import concurrent.futures
import os
import re
import subprocess
import sys
import tempfile

MASK64 = (1 << 64) - 1
REV = "rev 1"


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

    def range(self, n, hi=None):
        if hi is not None:
            return n + self.next_u64() % (hi - n)
        return self.next_u64() % n

    def choice(self, seq):
        return seq[self.range(len(seq))]

    def shuffle(self, seq):
        seq = list(seq)
        for i in range(len(seq) - 1, 0, -1):
            j = self.range(i + 1)
            seq[i], seq[j] = seq[j], seq[i]
        return seq


# -- types ------------------------------------------------------------------

INT_TYPES = [
    ("i8", 8, True), ("i16", 16, True), ("i32", 32, True), ("i64", 64, True),
    ("i128", 128, True), ("u8", 8, False), ("u16", 16, False), ("u32", 32, False),
    ("u64", 64, False), ("u128", 128, False), ("int", 64, True),
    ("uint", 64, False), ("uintptr", 64, False), ("u16be", 16, False),
    ("i32le", 32, True), ("u64be", 64, False), ("i16le", 16, True),
]
INT_BY_NAME = {n: (n, b, s) for n, b, s in INT_TYPES}

FLOAT_TYPES = ["f16", "f32", "f64", "f16be", "f32be", "f64le"]

# verbs that are meaningful or at least safe (bad-verb markers are
# deterministic and part of the stress) for each value family.  %p is only
# ever used on a nil pointer: for slices it prints the data address, which is
# not deterministic.
FAMILY_VERBS = {
    "int":     list("diuxXobcvtqpfegszUhHmM"),
    "float":   list("feEFgGvxdstqbcThHmM"),
    "complex": list("vfegxdqstT"),
    "quat":    list("vfegxdqstT"),
    "bool":    list("tvd sqfxT".replace(" ", "")),
    "rune":    list("crdqvxstUT"),
    "string":  list("sqvxcdftT"),
    "cstring": list("sqvxT"),
    "enum":    list("vdsxtT"),
    "bitset":  list("vbxdstT"),
    "pointer": list("pvT"),
    "typeid":  list("vTsxd"),
    "struct":  list("vTsdxqtfb"),
    "union":   list("vTqxdst"),
    "any":     list("vTdxsqt"),
    "array":   list("vTx dqs tb".replace(" ", "")),
    "slice":   list("vTxdqstb"),
    "dyn":     list("vTxdqst"),
    "matrix":  list("vTxdf"),
}

STRING_POOL = [
    '"abc"', '"héllo"', '"a\\x00b"', '""', '"λ x"', '"line\\nbreak"',
    '"tab\\there"', '"quote\\"inside"', '"back\\\\slash"', '"[😀]"',
    '"the quick brown fox jumps over the lazy dog"',
]

F64_SPECIALS = [0x7FF8000000000000, 0x7FF0000000000000, 0xFFF0000000000000,
                0x8000000000000000, 0x0000000000000001, 0x000FFFFFFFFFFFFF,
                0x7FEFFFFFFFFFFFFF, 0x3FF0000000000000, 0x400921FB54442D18]
F32_SPECIALS = [0x7FC00000, 0x7F800000, 0xFF800000, 0x80000000, 0x00000001,
                0x007FFFFF, 0x7F7FFFFF, 0x3F800000, 0x40490FDB]
F16_SPECIALS = [0x7E00, 0x7C00, 0xFC00, 0x8000, 0x0001, 0x03FF, 0x7BFF,
                0x3C00, 0x4248]

F64_PLAIN = ["1.5", "-2.25", "0.1", "3.141592653589793", "1e300", "-1e-300",
             "123456.789", "2.0", "-0.5"]
F32_PLAIN = ["1.5", "-2.25", "0.1", "3.14159265", "1e30", "-1e-30", "2.0",
             "-0.5", "0.333333"]
F16_PLAIN = ["1.5", "-2.25", "0.5", "2.0", "-0.75"]


def signed_of(pattern, bits):
    if pattern >> (bits - 1):
        return pattern - (1 << bits)
    return pattern


def edge_pattern(rng, bits):
    m = (1 << bits) - 1
    pool = [0, 1, m, 1 << (bits - 1), (1 << (bits - 1)) - 1, m >> 1,
            0x7F & m, 0x80 & m, 0x55 & m, 0xAA & m, m - 2]
    if rng.range(2) == 0:
        raw = rng.next_u64() if bits <= 64 else rng.next_u128()
        return raw & m
    return rng.choice(pool)


def int_literal(rng, name, bits, signed):
    pat = edge_pattern(rng, bits)
    if name in ("u16be", "i32le", "u64be", "i16le"):
        # endian-qualified integers: an untyped integer is range-checked
        # against the signed endian type, so transmute the bit pattern
        return "transmute(%s)(u%d(0x%x))" % (name, bits, pat)
    if signed:
        return str(signed_of(pat, bits))
    return hex(pat)


def float_literal(rng, name):
    if name == "f64":
        if rng.range(3) == 0:
            return "transmute(f64)(u64(0x%016x))" % rng.choice(F64_SPECIALS)
        return rng.choice(F64_PLAIN)
    if name == "f32":
        if rng.range(3) == 0:
            return "transmute(f32)(u32(0x%08x))" % rng.choice(F32_SPECIALS)
        return rng.choice(F32_PLAIN)
    if name == "f16":
        if rng.range(3) == 0:
            return "transmute(f16)(u16(0x%04x))" % rng.choice(F16_SPECIALS)
        return rng.choice(F16_PLAIN)
    base = {"f16be": "f16", "f32be": "f32", "f64le": "f64"}[name]
    return "%s(%s)" % (name, float_literal(rng, base))


class Value:
    """A printable expression of a known type family."""

    __slots__ = ("expr", "typ", "family")

    def __init__(self, expr, typ, family):
        self.expr = expr
        self.typ = typ
        self.family = family


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.lines = []
        self.label = 0
        self.tmp = 0
        self.values = []      # printable values (never maps or live addresses)
        self.int_values = []  # integer-typed values, for map keys/indices
        self.fmt_consts = []  # (name, format_string, [family])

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
        return n

    def tag(self):
        return "L%03d " % self.next_label()

    def value(self, expr, typ, family):
        v = Value(expr, typ, family)
        self.values.append(v)
        if family == "int":
            self.int_values.append(v)
        return v

    def pick(self, families=None):
        pool = [v for v in self.values if families is None or v.family in families]
        return self.rng.choice(pool)

    def spec_for(self, v):
        rng = self.rng
        verb = rng.choice(FAMILY_VERBS[v.family])
        flag = rng.choice(["", "", "", "-", "0", "+", " ", "#"])
        width = rng.choice(["", "", "", str(1 + rng.range(12))])
        prec = ""
        if v.family in ("float", "complex", "quat") and rng.range(3) == 0:
            prec = "." + str(rng.range(0, 8))
        elif v.family in ("string", "cstring") and rng.range(4) == 0:
            prec = "." + str(rng.range(0, 6))
        if flag == "#" and verb not in ("v", "x", "X", "o", "b", "h", "H"):
            flag = ""
        return "%" + flag + width + prec + verb

    def make_format(self, vals, tail=True):
        rng = self.rng
        parts = [self.tag()]
        for i, v in enumerate(vals):
            parts.append(self.spec_for(v))
            if i != len(vals) - 1:
                parts.append(rng.choice(["|", " ", ":", ",", "/", "]["]))
        if tail:
            parts.append(rng.choice(["\\n", "\\n", "\\n", "|end\\n"]))
        return "".join(parts)

    def printf_line(self, vals):
        f = self.make_format(vals)
        self.add('\tfmt.printf("%s", %s)' % (f, ", ".join(v.expr for v in vals)))

    # -- program ------------------------------------------------------------
    def gen(self):
        rng = self.rng
        self.add("// generated by tools/fmt_diff_gen.py %s --seed %d" % (REV, self.seed))
        self.add("#+feature dynamic-literals")
        self.add("package main")
        self.add("")
        self.add('import "core:fmt"')
        self.add('import "core:strings"')
        self.add("")
        self.decl_types()
        self.decl_consts()
        self.add("main :: proc() {")
        self.decl_locals()
        nops = 40 + rng.range(30)
        for _ in range(nops):
            self.add("// op")
            kind = rng.range(100)
            if kind < 16:
                self.op_printf()
            elif kind < 22:
                self.op_printf_const()
            elif kind < 28:
                self.op_printf_dynamic()
            elif kind < 33:
                self.op_println()
            elif kind < 36:
                self.op_print()
            elif kind < 41:
                self.op_tprintf()
            elif kind < 45:
                self.op_aprintf()
            elif kind < 49:
                self.op_bprintf()
            elif kind < 53:
                self.op_sbprintf()
            elif kind < 58:
                self.op_any()
            elif kind < 63:
                self.op_union()
            elif kind < 68:
                self.op_struct()
            elif kind < 72:
                self.op_map()
            elif kind < 76:
                self.op_slice()
            elif kind < 80:
                self.op_pointer()
            elif kind < 84:
                self.op_bitset()
            elif kind < 87:
                self.op_enum()
            elif kind < 90:
                self.op_matrix()
            elif kind < 94:
                self.op_convert()
            elif kind < 97:
                self.op_arith()
            elif kind < 98:
                self.op_typeid()
            elif kind < 99:
                self.op_variadic_spread()
            else:
                self.op_percent()
        self.add("}")
        return "\n".join(self.lines) + "\n"

    def decl_types(self):
        self.add("E8 :: enum u8 { alpha, beta, gamma = 7, delta }")
        self.add("E16 :: enum i16 { neg = -3, zero, pos = 42 }")
        self.add("EBe :: enum u16be { xa, xb, xc }")
        self.add("Inner :: struct {")
        self.add("\tx: i16,")
        self.add("\tname: string,")
        self.add("}")
        self.add("Outer :: struct {")
        self.add("\tusing inner: Inner,")
        self.add("\tratio: f64,")
        self.add("\tflags: bit_set[0..<8],")
        self.add("}")
        self.add("U :: union { i32, f64, string, Inner, bool, u128 }")
        self.add("MM :: matrix[2, 3]f32")
        self.add("Dist :: distinct i32")
        self.add("BS8 :: bit_set[0..<8]")
        self.add("BS16 :: bit_set[0..<16]")
        self.add("")

    def decl_consts(self):
        rng = self.rng
        families = ["int", "float", "string", "bool", "enum", "bitset", "rune",
                    "complex", "quat", "struct", "array"]
        for i in range(4):
            fs = [rng.choice(families) for _ in range(1 + rng.range(3))]
            parts = ["L%03d "]
            for j, fam in enumerate(fs):
                fake = Value("x", "?", fam)
                parts.append(self.spec_for(fake))
                if j != len(fs) - 1:
                    parts.append(rng.choice(["|", " ", ":"]))
            parts.append("\\n")
            text = "".join(parts)
            self.add('FMT_%d :: "%s"' % (i, text))
            self.fmt_consts.append(("FMT_%d" % i, text, fs))
        self.add("")

    def decl_locals(self):
        rng = self.rng
        # integers: two locals per type
        for name, bits, signed in INT_TYPES:
            for suf in ("a", "b"):
                var = name + suf
                self.add("\t%s: %s = %s" % (var, name, int_literal(rng, name, bits, signed)))
                self.value(var, name, "int")
        # floats
        for name in FLOAT_TYPES:
            for suf in ("a", "b"):
                var = name + suf
                self.add("\t%s: %s = %s" % (var, name, float_literal(rng, name)))
                self.value(var, name, "float")
        # complex, quaternion, bool, rune, strings
        self.add("\tc32a: complex32 = complex32(1.5 + 2.5i)")
        self.add("\tc64a: complex64 = complex64(-1.25 + 0.5i)")
        self.add("\tc128a: complex128 = complex128(1e300 - 2e-300i)")
        for var in ("c32a", "c64a", "c128a"):
            self.value(var, var[:-1], "complex")
        self.add("\tq64a: quaternion64 = quaternion64(1 + 2i + 3j + 4k)")
        self.add("\tq128a: quaternion128 = quaternion128(1.5 + 2i - 3j + 0.25k)")
        self.add("\tq256a: quaternion256 = quaternion256(-1 + 2i + 3j - 4k)")
        for var in ("q64a", "q128a", "q256a"):
            self.value(var, var[:-1], "quat")
        self.add("\tboola := %s" % rng.choice(["true", "false"]))
        self.add("\tboolb := %s" % rng.choice(["true", "false"]))
        self.value("boola", "bool", "bool")
        self.value("boolb", "bool", "bool")
        for var in ("runea", "runeb"):
            self.add("\t%s: rune = %s" % (var, rng.choice(["'a'", "'λ'", "'Z'", "'0'", "'\\n'", "'\\t'", "'😀'"])))
            self.value(var, "rune", "rune")
        for var, lit in (("stra", rng.choice(STRING_POOL)), ("strb", rng.choice(STRING_POOL)),
                         ("strc", '"a\\x00b"'), ("strd", '""')):
            self.add("\t%s := %s" % (var, lit))
            self.value(var, "string", "string")
        self.add("\tcsa := cstring(\"hi\")")
        self.value("csa", "cstring", "cstring")
        self.add("\tcsn: cstring")
        self.value("csn", "cstring", "cstring")
        # enums
        self.add("\te8a := E8.%s" % rng.choice(["alpha", "beta", "gamma", "delta"]))
        self.add("\te16a := E16.%s" % rng.choice(["neg", "zero", "pos"]))
        self.add("\tebea := EBe.%s" % rng.choice(["xa", "xb", "xc"]))
        for var, typ in (("e8a", "E8"), ("e16a", "E16"), ("ebea", "EBe")):
            self.value(var, typ, "enum")
        # bit sets
        self.add("\tbs8a: BS8 = {%s}" % ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(4))))
        self.add("\tbs16a: BS16 = {%s}" % ", ".join(str(rng.range(16)) for _ in range(1 + rng.range(4))))
        self.add("\tbs8be: bit_set[0..<8; u16be] = {%s}" % ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(3))))
        for var in ("bs8a", "bs16a", "bs8be"):
            self.value(var, "bit_set", "bitset")
        # typeid
        self.add("\tti1 := typeid_of(i32)")
        self.add("\tti2 := typeid_of(Outer)")
        self.add("\tti3 := typeid_of([4]i32)")
        for var in ("ti1", "ti2", "ti3"):
            self.value(var, "typeid", "typeid")
        # pointers: nil only, never printed as an address
        self.add("\tp1: ^i32")
        self.add("\tp2: ^Outer")
        self.add("\tp3: rawptr")
        for var in ("p1", "p2", "p3"):
            self.value(var, "pointer", "pointer")
        # aggregates
        self.add("\tarr := [4]i32{%s}" % ", ".join(str(signed_of(edge_pattern(rng, 32), 32)) for _ in range(4)))
        self.add("\tsl := arr[:]")
        self.add("\tdyn := make([dynamic]i32)")
        self.add("\tappend(&dyn, %s, %s)" % (
            signed_of(edge_pattern(rng, 32), 32), signed_of(edge_pattern(rng, 32), 32)))
        self.add("\tmi := map[int]i32{1 = %d, 5 = %d, 9 = %d}" % (
            signed_of(edge_pattern(rng, 32), 32), signed_of(edge_pattern(rng, 32), 32),
            signed_of(edge_pattern(rng, 32), 32)))
        self.add('\tms := map[string]u64{"a" = %s, "b" = %s, "zz" = %s}' % (
            hex(rng.next_u64()), hex(rng.next_u64()), hex(rng.next_u64())))
        self.add("\tmkeys := [3]int{1, 5, 9}")
        self.add("\tskeys := [3]string{\"a\", \"b\", \"zz\"}")
        self.add("\tinner := Inner{x = %d, name = %s}" % (
            signed_of(edge_pattern(rng, 16), 16), rng.choice(STRING_POOL)))
        self.add("\touter := Outer{inner = inner, ratio = %s, flags = {%s}}" % (
            rng.choice(F64_PLAIN), ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(3)))))
        self.add("\tua: U = i32(%d)" % signed_of(edge_pattern(rng, 32), 32))
        self.add("\tub: U = %s" % rng.choice(STRING_POOL))
        self.add("\tuc: U = Inner{x = 7, name = \"u\"}")
        self.add("\tanya: any = i32(%d)" % signed_of(edge_pattern(rng, 32), 32))
        self.add("\tanyb: any = %s" % rng.choice(STRING_POOL))
        self.add("\tmat := MM{%s}" % ", ".join(rng.choice(F32_PLAIN) for _ in range(6)))
        self.add("\tdista := Dist(%d)" % signed_of(edge_pattern(rng, 32), 32))
        self.value("arr", "[4]i32", "array")
        self.value("sl", "[]i32", "slice")
        self.value("dyn", "[dynamic]i32", "dyn")
        self.value("inner", "Inner", "struct")
        self.value("outer", "Outer", "struct")
        self.value("ua", "U", "union")
        self.value("ub", "U", "union")
        self.value("uc", "U", "union")
        self.value("anya", "any", "any")
        self.value("anyb", "any", "any")
        self.value("mat", "MM", "matrix")
        self.value("dista", "Dist", "int")

    # -- operations ---------------------------------------------------------
    def op_printf(self):
        rng = self.rng
        vals = [self.pick() for _ in range(1 + rng.range(5))]
        self.printf_line(vals)

    def op_printf_const(self):
        rng = self.rng
        name, text, fams = rng.choice(self.fmt_consts)
        args = []
        for fam in fams:
            pool = [v for v in self.values if v.family == fam]
            args.append(rng.choice(pool) if pool else self.pick())
        self.add('\tfmt.printf(%s, %d, %s)' % (name, self.next_label(),
                                               ", ".join(v.expr for v in args)))

    def op_printf_dynamic(self):
        rng = self.rng
        vals = [self.pick() for _ in range(1 + rng.range(3))]
        specs = [self.spec_for(v) for v in vals]
        pieces = []
        for i, sp in enumerate(specs):
            pieces.append('"%s"' % sp)
            if i != len(specs) - 1:
                pieces.append(rng.choice(['"|"', '" "', '":"']))
        pieces.append('"\\n"')
        n = self.next_tmp()
        # all pieces are constants, so this concatenation is allowed
        self.add("\tspec%d := %s" % (n, " + ".join(pieces)))
        # a format string assembled at run time
        self.add('\tfs%d := fmt.tprintf("L%%03d %%s", %d, spec%d)' % (n, self.next_label(), n))
        self.add('\tfmt.printf(fs%d, %s)' % (n, ", ".join(v.expr for v in vals)))
        if rng.range(2) == 0:
            w = 2 + rng.range(10)
            pr = rng.range(6)
            self.add('\tfs%db := fmt.tprintf("%%%%d.%%df|%%%%v", %d, %d)' % (n, w, pr))
            self.add('\tfs%dc := fmt.tprintf("L%%03d %%s\\n", %d, fs%db)' % (n, self.next_label(), n))
            fv = self.pick(["float"])
            iv = self.pick()
            self.add('\tfmt.printf(fs%dc, %s, %s)' % (n, fv.expr, iv.expr))

    def op_println(self):
        rng = self.rng
        vals = [self.pick() for _ in range(1 + rng.range(4))]
        self.add('\tfmt.println("L%03d", %s)' % (self.next_label(),
                                                ", ".join(v.expr for v in vals)))

    def op_print(self):
        rng = self.rng
        vals = [self.pick() for _ in range(1 + rng.range(3))]
        self.add('\tfmt.print("L%03d ", %s, "\\n")' % (
            self.next_label(), ", ".join(v.expr for v in vals)))

    def op_tprintf(self):
        rng = self.rng
        vals = [self.pick() for _ in range(1 + rng.range(3))]
        f = self.make_format(vals, tail=False)
        n = self.next_tmp()
        self.add('\tts%d := fmt.tprintf("%s", %s)' % (n, f, ", ".join(v.expr for v in vals)))
        self.add('\tfmt.println("L%03d", ts%d, len(ts%d))' % (self.next_label(), n, n))

    def op_aprintf(self):
        rng = self.rng
        vals = [self.pick() for _ in range(1 + rng.range(3))]
        f = self.make_format(vals, tail=False)
        n = self.next_tmp()
        self.add('\taps%d := fmt.aprintf("%s", %s)' % (n, f, ", ".join(v.expr for v in vals)))
        self.add('\tfmt.println("L%03d", aps%d)' % (self.next_label(), n))
        self.add("\tdelete(aps%d)" % n)

    def op_bprintf(self):
        rng = self.rng
        vals = [self.pick() for _ in range(1 + rng.range(3))]
        f = self.make_format(vals, tail=False)
        n = self.next_tmp()
        self.add("\tbuf%d: [512]byte" % n)
        self.add('\tbs%d := fmt.bprintf(buf%d[:], "%s", %s)' % (n, n, f, ", ".join(v.expr for v in vals)))
        self.add('\tfmt.println("L%03d", bs%d, len(bs%d))' % (self.next_label(), n, n))

    def op_sbprintf(self):
        rng = self.rng
        vals = [self.pick() for _ in range(1 + rng.range(3))]
        f = self.make_format(vals, tail=False)
        n = self.next_tmp()
        self.add("\tsb%d: strings.Builder" % n)
        self.add('\tfmt.sbprintf(&sb%d, "%s", %s)' % (n, f, ", ".join(v.expr for v in vals)))
        self.add('\tfmt.println("L%03d", strings.to_string(sb%d), len(sb%d.buf))' % (self.next_label(), n, n))
        self.add("\tstrings.builder_destroy(&sb%d)" % n)

    def op_any(self):
        rng = self.rng
        v = self.pick()
        self.add("\tanya = %s" % v.expr)
        self.add('\tfmt.printf("L%03d %%v|%%T|%%q|%%s\\n", anya, anya, anya, anya)' % self.next_label())
        self.add("\tswitch av in anya {")
        self.add("\tcase i32:")
        self.add('\t\tfmt.printf("L%03d ts i32 %%v %%d\\n", av, av)' % self.next_label())
        self.add("\tcase f64, f16:")
        self.add('\t\tfmt.printf("L%03d ts float %%v\\n", av)' % self.next_label())
        self.add("\tcase string:")
        self.add('\t\tfmt.printf("L%03d ts string %%q %%x\\n", av, av)' % self.next_label())
        self.add("\tcase Inner:")
        self.add('\t\tfmt.printf("L%03d ts Inner %%v\\n", av)' % self.next_label())
        self.add("\tcase:")
        self.add('\t\tfmt.printf("L%03d ts other %%T %%v\\n", av, av)' % self.next_label())
        self.add("\t}")
        if rng.range(2) == 0:
            self.add("\tif iv, iok := anya.(i32); iok {")
            self.add('\t\tfmt.printf("L%03d assert i32 %%d\\n", iv)' % self.next_label())
            self.add("\t} else {")
            self.add('\t\tfmt.printf("L%03d no i32\\n")' % self.next_label())
            self.add("\t}")

    def op_union(self):
        rng = self.rng
        member = rng.choice(["i32", "f64", "string", "Inner", "bool", "u128"])
        if member == "i32":
            val = "i32(%d)" % signed_of(edge_pattern(rng, 32), 32)
        elif member == "f64":
            val = float_literal(rng, "f64")
        elif member == "string":
            val = rng.choice(STRING_POOL)
        elif member == "Inner":
            val = 'Inner{x = %d, name = %s}' % (signed_of(edge_pattern(rng, 16), 16),
                                               rng.choice(STRING_POOL))
        elif member == "bool":
            val = rng.choice(["true", "false"])
        else:
            val = "u128(0x%032x)" % rng.next_u128()
        target = rng.choice(["ua", "ub", "uc"])
        self.add("\t%s = %s" % (target, val))
        self.add('\tfmt.printf("L%03d %%v|%%T|%%q|%%x\\n", %s, %s, %s, %s)' % (
            self.next_label(), target, target, target, target))
        self.add("\tswitch uv in %s {" % target)
        self.add("\tcase i32:")
        self.add('\t\tfmt.printf("L%03d u i32 %%d\\n", uv)' % self.next_label())
        self.add("\tcase f64:")
        self.add('\t\tfmt.printf("L%03d u f64 %%f\\n", uv)' % self.next_label())
        self.add("\tcase string:")
        self.add('\t\tfmt.printf("L%03d u string %%s\\n", uv)' % self.next_label())
        self.add("\tcase Inner:")
        self.add('\t\tfmt.printf("L%03d u Inner %%v\\n", uv)' % self.next_label())
        self.add("\tcase bool:")
        self.add('\t\tfmt.printf("L%03d u bool %%v %%t\\n", uv, uv)' % self.next_label())
        self.add("\tcase u128:")
        self.add('\t\tfmt.printf("L%03d u u128 %%v %%x\\n", uv, uv)' % self.next_label())
        self.add("\t}")
        if rng.range(2) == 0:
            self.add("\tif sval, sok := %s.(string); sok {" % target)
            self.add('\t\tfmt.printf("L%03d str %%s %%q\\n", sval, sval)' % self.next_label())
            self.add("\t}")

    def op_struct(self):
        rng = self.rng
        self.add('\tfmt.printf("L%03d %%v|%%T|%%#v|%%w\\n", outer, outer, outer, outer)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%d|%%s|%%f|%%v\\n", outer.x, outer.name, outer.ratio, outer.flags)' % self.next_label())
        self.add("\touter.ratio = %s" % float_literal(rng, "f64"))
        self.add("\touter.x = %d" % signed_of(edge_pattern(rng, 16), 16))
        self.add("\touter.name = %s" % rng.choice(STRING_POOL))
        self.add("\touter.flags |= {%s}" % ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(2))))
        self.add('\tfmt.printf("L%03d %%v|%%d|%%s\\n", outer, outer.x, outer.name)' % self.next_label())
        n = self.next_tmp()
        self.add("\tpinner%d := &outer" % n)
        self.add("\tpinner%d^.ratio = -outer.ratio" % n)
        self.add('\tfmt.printf("L%03d %%f|%%v\\n", pinner%d^.ratio, pinner%d^)' % (self.next_label(), n, n))
        self.add('\tfmt.printf("L%03d %%v|%%v\\n", inner, Outer{})' % self.next_label())

    def op_map(self):
        rng = self.rng
        self.add('\tfmt.printf("L%03d len=%%d|%%T\\n", len(mi), mi)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%d|%%d|%%d\\n", mi[1], mi[5], mi[99])' % self.next_label())
        self.add("\tif mv, mok := mi[9]; mok {")
        self.add('\t\tfmt.printf("L%03d ok %%d\\n", mv)' % self.next_label())
        self.add("\t}")
        self.add("\tfor mk in mkeys {")
        self.add('\t\tfmt.printf("L%03d m[%%d]=%%d\\n", mk, mi[mk])' % self.next_label())
        self.add("\t}")
        k = rng.choice([1, 5, 9])
        self.add("\tmi[%d] = %d" % (k, signed_of(edge_pattern(rng, 32), 32)))
        self.add("\tdelete_key(&mi, %d)" % rng.choice([1, 5, 9]))
        self.add('\tfmt.printf("L%03d len=%%d|%%d|%%d\\n", len(mi), mi[1], mi[5])' % self.next_label())
        self.add("\tfor sk in skeys {")
        self.add('\t\tfmt.printf("L%03d ms[%%s]=%%x\\n", sk, ms[sk])' % self.next_label())
        self.add("\t}")
        self.add('\tfmt.printf("L%03d %%v|%%d\\n", ms["a"], len(ms))' % self.next_label())

    def op_slice(self):
        rng = self.rng
        i = rng.range(4)
        self.add('\tfmt.printf("L%03d %%v|%%T|%%d\\n", sl, sl, len(sl))' % self.next_label())
        self.add('\tfmt.printf("L%03d %%d|%%d\\n", sl[%d], arr[%d])' % (self.next_label(), i, i))
        n = self.next_tmp()
        self.add("\tsl2_%d := sl[1:3]" % n)
        self.add('\tfmt.printf("L%03d %%v|%%d|%%x\\n", sl2_%d, len(sl2_%d), sl2_%d)' % (self.next_label(), n, n, n))
        self.add("\tappend(&dyn, %d)" % signed_of(edge_pattern(rng, 32), 32))
        self.add('\tfmt.printf("L%03d %%v|%%d|%%T\\n", dyn, len(dyn), dyn)' % self.next_label())
        self.add("\tarr[%d] = %d" % (i, signed_of(edge_pattern(rng, 32), 32)))
        self.add('\tfmt.printf("L%03d %%v\\n", arr)' % self.next_label())

    def op_pointer(self):
        rng = self.rng
        self.add('\tfmt.printf("L%03d %%p|%%v|%%T\\n", p1, p1, p1)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%p|%%p|%%p\\n", p2, p3, p1)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%t %%t\\n", p1 == nil, p3 == nil)' % self.next_label())
        n = self.next_tmp()
        self.add("\tpp%d := new(i32)" % n)
        self.add("\tpp%d^ = %d" % (n, signed_of(edge_pattern(rng, 32), 32)))
        self.add('\tfmt.printf("L%03d %%d|%%v|%%x\\n", pp%d^, pp%d^, pp%d^)' % (self.next_label(), n, n, n))
        self.add("\tpp%d^ += 3" % n)
        self.add('\tfmt.printf("L%03d %%d|%%t\\n", pp%d^, pp%d != nil)' % (self.next_label(), n, n))
        self.add("\tfree(pp%d)" % n)
        self.add("\tpo%d := &outer" % n)
        self.add('\tfmt.printf("L%03d %%v|%%f\\n", po%d^, po%d^.ratio)' % (self.next_label(), n, n))

    def op_bitset(self):
        rng = self.rng
        self.add('\tfmt.printf("L%03d %%v|%%b|%%x|%%d|%%T\\n", bs8a, bs8a, bs8a, bs8a, bs8a)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%t %%t %%d\\n", 2 in bs8a, 7 in bs8a, card(bs8a))' % self.next_label())
        self.add("\tbs8a |= {%s}" % ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(2))))
        self.add("\tbs8a &~= {%d}" % rng.range(8))
        self.add('\tfmt.printf("L%03d %%v|%%b|%%x\\n", bs8a, bs8a, ~bs8a)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%b|%%x\\n", bs16a, bs16a, bs16a)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%b\\n", bs8be, bs8be)' % self.next_label())

    def op_enum(self):
        rng = self.rng
        self.add('\tfmt.printf("L%03d %%v|%%d|%%s|%%x|%%T\\n", e8a, e8a, e8a, e8a, e8a)' % self.next_label())
        self.add("\te8a = .%s" % rng.choice(["alpha", "beta", "gamma", "delta"]))
        self.add('\tfmt.printf("L%03d %%v|%%d\\n", e8a, e8a)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%d|%%x\\n", e16a, e16a, e16a)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%d|%%x\\n", ebea, ebea, ebea)' % self.next_label())
        self.add("\t#partial switch e8a {")
        self.add("\tcase .alpha:")
        self.add('\t\tfmt.println("L%03d", "alpha")' % self.next_label())
        self.add("\tcase .beta, .gamma:")
        self.add('\t\tfmt.println("L%03d", "beta/gamma")' % self.next_label())
        self.add("\tcase:")
        self.add('\t\tfmt.println("L%03d", "other")' % self.next_label())
        self.add("\t}")

    def op_matrix(self):
        rng = self.rng
        self.add('\tfmt.printf("L%03d %%v|%%T|%%x|%%f\\n", mat, mat, mat, mat)' % self.next_label())
        self.add("\tmat[0, 1] = %s" % rng.choice(F32_PLAIN))
        self.add("\tmat[1, 2] = -mat[1, 2]")
        self.add('\tfmt.printf("L%03d %%v\\n", mat)' % self.next_label())

    def op_convert(self):
        iv = self.pick(["int"])
        self.add('\tfmt.printf("L%03d %%v|%%d|%%x\\n", f64(%s), u8(%s), u128(%s))' % (
            self.next_label(), iv.expr, iv.expr, iv.expr))
        self.add('\tfmt.printf("L%03d %%v|%%x\\n", i128(u64(%s)), u64(i128(%s)))' % (
            self.next_label(), iv.expr, iv.expr))
        self.add('\tfmt.printf("L%03d %%d|%%v|%%c\\n", rune(%s), rune(%s), rune(%s))' % (
            self.next_label(), iv.expr, iv.expr, iv.expr))
        self.add('\tfmt.printf("L%03d %%s|%%s|%%v\\n", string(csa), cstring("lit"), csa)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%d\\n", E8(u8(%s)), i32(e8a))' % (self.next_label(), iv.expr))
        self.add('\tfmt.printf("L%03d %%v|%%v\\n", f32(f64a), f64(f32a))' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%v\\n", complex128(c64a), u64(uintptr(%s)))' % (
            self.next_label(), iv.expr))

    def op_arith(self):
        self.add('\tfmt.printf("L%03d %%v|%%x|%%d\\n", i128a + i128b, u128a ~ u128b, i128a / 7)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%x\\n", u128a >> 3, i128b << 2)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%v\\n", f64a * 2.5 + f64b, f32a / 3)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%v\\n", f16a + f16b, c64a + c64a)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v\\n", q128a + q128a)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%t\\n", boola && boolb, !boola || boolb)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%s|%%d|%%t\\n", fmt.tprintf("%%s%%s", stra, strb), len(stra), stra == strb)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%v\\n", runea + 1, runea < runeb)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%v|%%v\\n", dista + 1, Dist(i32(dista) * 2))' % self.next_label())

    def op_typeid(self):
        rng = self.rng
        self.add('\tfmt.printf("L%03d %%v|%%T|%%s\\n", ti1, ti1, ti1)' % self.next_label())
        self.add('\tfmt.printf("L%03d %%t %%t %%t\\n", ti1 == typeid_of(i32), ti1 == ti2, ti3 == typeid_of([4]i32))' % self.next_label())

    def op_variadic_spread(self):
        rng = self.rng
        vals = [self.pick() for _ in range(2 + rng.range(3))]
        f = self.make_format(vals)
        n = self.next_tmp()
        self.add("\targs%d := []any{%s}" % (n, ", ".join(v.expr for v in vals)))
        self.add('\tfmt.printf("%s", ..args%d)' % (f, n))
        self.add('\tfmt.print("L%03d ")' % self.next_label())
        self.add('\tfmt.println(..args%d)' % n)

    def op_percent(self):
        rng = self.rng
        v = self.pick()
        self.add('\tfmt.printf("L%03d 100%%%% {{ braces }} %%v\\n", %s)' % (
            self.next_label(), v.expr))
        self.add('\tfmt.printf("L%03d {:v}\\n", %s)' % (self.next_label(), v.expr))
        self.add('\tfmt.printf("L%03d %%w\\n", %s)' % (self.next_label(), v.expr))


def gen_program(seed):
    return Gen(seed).gen()


# -- differential harness ---------------------------------------------------

def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return "timeout", b"", b""


def build_and_run(odinc, src, out, backend, env, build_timeout, run_timeout):
    cmd = [odinc, "build", src, "-o", out, "-no-cache"]
    if backend != "direct":
        cmd.append("-backend:" + backend)
    code, stdout, stderr = run_cmd(cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def short(b, n=400):
    if isinstance(b, bytes):
        b = b.decode("utf-8", "replace")
    return b[-n:]


def agree(a, b):
    """Same exit code and same stdout bytes (stderr is not compared: panics
    can contain addresses)."""
    return a[0] == b[0] and a[1] == b[1]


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
    if d[0] == "build-fail" and s[0] == "build-fail":
        return (seed, {"invalid": True}, res)
    if d[0] == "timeout" and s[0] == "timeout":
        return (seed, {"timeout": True}, res)
    detail = None
    if not agree(d, s):
        detail = {"direct": d, "ssa": s}
    if opts.oracle:
        oout = os.path.join(workdir, "seed_%d_oracle" % seed)
        code, so, se = run_cmd([opts.oracle, "build", src, "-file", "-out:" + oout],
                              opts.build_timeout, env)
        if code == 0:
            o = run_cmd([oout], opts.run_timeout, env)
        else:
            o = ("build-fail", code, so + se)
        res["oracle"] = o
        if detail is None and not agree(d, o):
            detail = {"direct": d, "ssa": s, "oracle": o}
        elif detail is not None:
            detail["oracle"] = o
    return (seed, detail, res)


def first_diff(a, b):
    la = a.splitlines(keepends=True)
    lb = b.splitlines(keepends=True)
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else b"<missing>"), (lb[i] if i < len(lb) else b"<missing>")
    return None


def report_divergence(seed, detail, res, keep):
    d = res["direct"]
    s = res["ssa"]
    o = detail.get("oracle")
    print("seed %d: DIVERGE" % seed)
    if not agree(d, s):
        if d[0] != s[0]:
            print("  exit codes direct=%r ssa=%r" % (d[0], s[0]))
        else:
            diff = first_diff(d[1], s[1])
            if diff:
                print("  first stdout diff at line %d:\n    direct: %r\n    ssa:    %r" % (
                    diff[0], diff[1], diff[2]))
    if o is not None:
        for name, out in (("direct", d), ("ssa", s)):
            if o[0] == 0 and out[0] == 0:
                diff = first_diff(out[1], o[1])
                if diff is None:
                    print("  oracle: %s matches the oracle" % name)
                else:
                    print("  oracle: %s differs at line %d:\n    %s: %r\n    oracle: %r" % (
                        name, diff[0], name, diff[1], diff[2]))
            else:
                print("  oracle: %s (exit %r) vs oracle exit %r" % (name, out[0], o[0]))
        if not agree(d, o) and not agree(s, o):
            print("  classification: BOTH odinc backends differ from the oracle")
        elif agree(d, o) or agree(s, o):
            print("  classification: one odinc backend matches the oracle")
    path = os.path.join(keep, "seed_%d.odin" % seed)
    for name in ("direct", "ssa", "oracle"):
        out = res.get(name)
        if out is not None:
            with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "wb") as f:
                f.write(out[1])


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="fmt_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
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
                print("seed %d: INVALID  both backends failed to build: %s" % (
                    seed, short(res["direct"][2])))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                print("seed %d: TIMEOUT  both backends timed out" % seed)
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            report_divergence(seed, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d diverged (work dir %s)" % (
        done, opts.sweep, done - bad, bad, keep))
    return 1 if bad else 0


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l == "// op"]
    workdir = tempfile.mkdtemp(prefix="fmt_min_",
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
        return not agree(d, s)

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
    ap.add_argument("--oracle", help="official odin binary compared against every seed")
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
