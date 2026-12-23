#!/usr/bin/env python3
"""Deterministic operand-handling differential generator for the odinc backends.

Emits small, valid Odin programs that stress operand width, endianness and
slot handling: 8/16/32/64/128-bit integers, endian-distinct types
(i16le/be, u32le/be, ...), bit_set[..; u16le/u16be], comparisons against
immediates and other values, arithmetic, compound assignments, conversions
between widths and endiannesses, map/slice/array/pointer/#soa accesses.

The classic program is followed by an independent extension pass (its own
RNG stream, so the classic part stays byte-identical per seed): multi-return
procedures and multi-assignment, defer with early returns, distinct types
over endian bases, pointer arithmetic and pointer-to-field writes, slices of
structs / arrays of structs by value, `any` boxing with type switches and
assertions, #soa elements at dynamic indices and columns, unions with
different member widths through one slot, and enum switches with union
payloads.

The program for a seed is fully deterministic (a local splitmix64 PRNG; no
dependence on Python's random module), so a failed sweep can be re-run with
just its seed.  Every program prints one hex line per expression, so the
direct and SSA backends can be compared by stdout.

usage:
  tools/operand_diff_gen.py --seed 200               # print the program
  tools/operand_diff_gen.py --sweep 200 --count 20   # direct vs SSA differential
  tools/operand_diff_gen.py --minimize prog.odin     # ddmin a diverging program

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout and compares stdout and exit
code; a divergence keeps the program under --keep for minimization and can be
classified against the official compiler with --oracle.  Pass --odin-root (or
export ODIN_ROOT) so the generated programs can import core:fmt.
"""

import argparse
import concurrent.futures
import os
import re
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


class Type:
    __slots__ = ("name", "bits", "signed", "ucast", "endian")

    def __init__(self, name, bits, signed, ucast, endian=None):
        self.name = name
        self.bits = bits
        self.signed = signed
        self.ucast = ucast  # unsigned type of the same width, e.g. "u16"
        self.endian = endian

    def __repr__(self):
        return self.name


TYPES = [
    Type("u8", 8, False, "u8"),
    Type("i8", 8, True, "u8"),
    Type("u16", 16, False, "u16"),
    Type("i16", 16, True, "u16"),
    Type("u32", 32, False, "u32"),
    Type("i32", 32, True, "u32"),
    Type("u64", 64, False, "u64"),
    Type("i64", 64, True, "u64"),
    Type("u128", 128, False, "u128"),
    Type("i128", 128, True, "u128"),
    Type("u16le", 16, False, "u16", "le"),
    Type("u16be", 16, False, "u16", "be"),
    Type("i16le", 16, True, "u16", "le"),
    Type("i16be", 16, True, "u16", "be"),
    Type("u32le", 32, False, "u32", "le"),
    Type("u32be", 32, False, "u32", "be"),
    Type("i32le", 32, True, "u32", "le"),
    Type("i32be", 32, True, "u32", "be"),
    Type("u64le", 64, False, "u64", "le"),
    Type("u64be", 64, False, "u64", "be"),
    Type("i64le", 64, True, "u64", "le"),
    Type("i64be", 64, True, "u64", "be"),
]
TYPE_BY_NAME = {t.name: t for t in TYPES}
U8 = TYPE_BY_NAME["u8"]
U16BE = TYPE_BY_NAME["u16be"]
U32 = TYPE_BY_NAME["u32"]
U32BE = TYPE_BY_NAME["u32be"]
U64 = TYPE_BY_NAME["u64"]
U128 = TYPE_BY_NAME["u128"]
I16LE = TYPE_BY_NAME["i16le"]

# bit_set types exercised alongside the plain integers.
BITSET_TYPES = [
    ("bs8le", "bit_set[0..<8; u16le]", "u16le", "u16", 8),
    ("bs8be", "bit_set[0..<8; u16be]", "u16be", "u16", 8),
    ("bs16be", "bit_set[0..<16; u16be]", "u16be", "u16", 16),
    ("bs8u8", "bit_set[0..<8]", "u8", "u8", 8),
    ("bs8x32be", "bit_set[0..<8; u32be]", "u32be", "u32", 8),
]


def mask_of(t):
    return (1 << t.bits) - 1


def signed_of(pattern, bits):
    if pattern >> (bits - 1):
        return pattern - (1 << bits)
    return pattern


def literal(t, pattern):
    pattern &= mask_of(t)
    if t.signed:
        return str(signed_of(pattern, t.bits))
    return hex(pattern)


def edge_pattern(rng, t):
    w = t.bits
    m = mask_of(t)
    pool = [0, 1, m, 1 << (w - 1), (1 << (w - 1)) - 1, m >> 1,
            0x7F & m, 0x80 & m, 0x55 & m, 0xAA & m]
    if rng.range(2) == 0:
        raw = rng.next_u64() if w <= 64 else rng.next_u128()
        return raw & m
    return rng.choice(pool)


def shift_count(rng, t):
    pool = [0, 1, 2, 7, 8, t.bits // 2, t.bits - 1]
    pool = [k for k in pool if k < t.bits]
    if rng.range(2) == 0:
        return rng.range(t.bits)
    return rng.choice(pool)


def div_const(rng, t):
    if t.signed:
        return rng.choice(["3", "7", "-3", "5", "-5", "2", "-2"])
    return rng.choice(["3", "5", "7", "0x11", "2"])


class Cell:
    """A readable (and maybe writable) location of a given type."""

    __slots__ = ("read", "write", "typ")

    def __init__(self, read, typ, write=None):
        self.read = read
        self.write = write
        self.typ = typ


class BsCell:
    __slots__ = ("read", "write", "backing", "ucast", "nbits")

    def __init__(self, read, backing, ucast, nbits, write=None):
        self.read = read
        self.write = write
        self.backing = backing
        self.ucast = ucast
        self.nbits = nbits


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.lines = []
        self.out = self.lines  # current emission target (the extension reroutes it)
        self.label = 0
        self.tmp = 0
        self.cells = []      # plain integer cells
        self.bs_cells = []   # bit_set cells

    # -- emission helpers ---------------------------------------------------
    def add(self, line=""):
        self.out.append(line)

    def next_label(self):
        n = self.label
        self.label += 1
        return n

    def next_tmp(self):
        n = self.tmp
        self.tmp += 1
        return "t%d" % n

    def print_value(self, expr, t):
        lab = self.next_label()
        if t.bits == 128:
            self.add('\tfmt.printf("L%03d %%016x%%016x %%016x\\n", u64(u128(%s) >> 64), u64(u128(%s)), u64(%s))'
                     % (lab, expr, expr, expr))
        else:
            self.add('\tfmt.printf("L%03d %%016x %%016x\\n", u64(%s(%s)), u64(%s))'
                     % (lab, t.ucast, expr, expr))

    def print_bool(self, expr):
        lab = self.next_label()
        self.add('\tfmt.printf("L%03d %%v\\n", %s)' % (lab, expr))

    def print_bs(self, expr, bt):
        lab = self.next_label()
        self.add('\tfmt.printf("L%03d %%04x %%d %%v\\n", u64(%s(transmute(%s)(%s))), card(%s), %s == {})'
                 % (lab, bt.ucast, bt.backing, expr, expr, expr))

    # -- program ------------------------------------------------------------
    def gen(self):
        rng = self.rng
        self.add("// generated by tools/operand_diff_gen.py --seed %d" % self.seed)
        self.add("#+feature dynamic-literals")
        self.add("package main")
        self.add("")
        self.add('import "core:fmt"')
        self.add("")

        chosen = rng.shuffle(TYPES)[:5]

        # #soa struct: a fixed field set with a randomized endian/width mix.
        sf = [rng.choice([t for t in TYPES if t.bits <= 64]) for _ in range(5)]
        self.add("S :: struct {")
        for i, t in enumerate(sf):
            self.add("\tf%d: %s," % (i, t.name))
        self.add("\tf5: bit_set[0..<8; u16le],")
        self.add("\tf6: u64,")
        self.add("\tf7: bit_set[0..<16; u16be],")
        self.add("}")
        self.add("")

        # helper procedures: values come in and out through the ABI, so a
        # caller that stages an operand in a callee-clobbered register before
        # the call shows up here too.
        self.helpers = []
        for hi in range(2):
            t = rng.choice(TYPES)
            self.add("h%d :: proc(a: %s, b: %s) -> %s {" % (hi, t.name, t.name, t.name))
            self.add("\tx := a + b")
            self.add("\tx = x ~ a")
            self.add("\treturn x")
            self.add("}")
            self.helpers.append(("h%d" % hi, t))
        self.ptr_helper_type = rng.choice(chosen)
        self.add("hp :: proc(p: ^%s) {" % self.ptr_helper_type.name)
        self.add("\tp^ = p^ + %s" % literal(self.ptr_helper_type,
                                           edge_pattern(rng, self.ptr_helper_type)))
        self.add("}")
        self.add("")
        self.add("main :: proc() {")

        # locals: two per chosen type
        self.locals = []
        for i, t in enumerate(chosen):
            for suf in ("a", "b"):
                self.add("\tv%d%s: %s = %s" % (i, suf, t.name,
                                              literal(t, edge_pattern(rng, t))))
                cell = Cell("v%d%s" % (i, suf), t, "v%d%s" % (i, suf))
                self.cells.append(cell)
                self.locals.append(cell)

        # aggregates
        ta = rng.choice(TYPES)
        self.add("\tarr0 := [4]%s{%s}" % (ta.name, ", ".join(
            literal(ta, edge_pattern(rng, ta)) for _ in range(4))))
        self.add("\tsl0 := arr0[:]")
        for i in range(4):
            self.cells.append(Cell("arr0[%d]" % i, ta, "arr0[%d]" % i))
            self.cells.append(Cell("sl0[%d]" % i, ta, "sl0[%d]" % i))

        tm = rng.choice(TYPES)
        self.map0_type = tm
        self.add("\tm0 := map[int]%s{0 = %s, 1 = %s, 7 = %s}" % (
            tm.name, literal(tm, edge_pattern(rng, tm)),
            literal(tm, edge_pattern(rng, tm)), literal(tm, edge_pattern(rng, tm))))
        for k in (0, 1, 7):
            self.cells.append(Cell("m0[%d]" % k, tm, "m0[%d]" % k))

        tk = rng.choice([t for t in TYPES if t.bits in (16, 32, 64)])
        tv = rng.choice(TYPES)
        k0 = literal(tk, edge_pattern(rng, tk))
        k1 = literal(tk, 1)
        self.add("\tm1 := map[%s]%s{%s = %s, %s = %s}" % (
            tk.name, tv.name, k0, literal(tv, edge_pattern(rng, tv)),
            k1, literal(tv, edge_pattern(rng, tv))))
        self.cells.append(Cell("m1[%s]" % k0, tv, "m1[%s]" % k0))
        self.cells.append(Cell("m1[%s]" % k1, tv, "m1[%s]" % k1))

        td = rng.choice(TYPES)
        self.add("\tdyn0 := make([dynamic]%s)" % td.name)
        self.add("\tappend(&dyn0, %s, %s)" % (literal(td, edge_pattern(rng, td)),
                                             literal(td, edge_pattern(rng, td))))
        self.cells.append(Cell("dyn0[0]", td, "dyn0[0]"))
        self.cells.append(Cell("dyn0[1]", td, "dyn0[1]"))

        tp = rng.choice(TYPES)
        self.parr_type = tp
        self.add("\tparr := [3]%s{%s}" % (tp.name, ", ".join(
            literal(tp, edge_pattern(rng, tp)) for _ in range(3))))
        self.add("\tp0 := &parr[1]")
        self.cells.append(Cell("p0^", tp, "p0^"))

        self.add("\tsoa: #soa[3]S")
        self.add("\ts0: S")
        for i in range(3):
            for j, t in enumerate(sf):
                self.add("\tsoa[%d].f%d = %s" % (i, j, literal(t, edge_pattern(rng, t))))
                self.cells.append(Cell("soa[%d].f%d" % (i, j), t, "soa[%d].f%d" % (i, j)))
            self.add("\tsoa[%d].f6 = %s" % (i, hex(rng.next_u64())))
            self.cells.append(Cell("soa[%d].f6" % i, TYPE_BY_NAME["u64"], "soa[%d].f6" % i))
        for j, t in enumerate(sf):
            self.add("\ts0.f%d = %s" % (j, literal(t, edge_pattern(rng, t))))
            self.cells.append(Cell("s0.f%d" % j, t, "s0.f%d" % j))

        # A dynamic #soa array: the same field layout behind a runtime-length
        # header and a growable column store.
        self.add("\tsoad := make(#soa[dynamic]S)")
        self.add("\tappend(&soad, S{})")
        self.add("\tappend(&soad, S{})")
        for i in range(2):
            for j in (0, 2, 4):
                t = sf[j]
                self.add("\tsoad[%d].f%d = %s" % (i, j, literal(t, edge_pattern(rng, t))))
                self.cells.append(Cell("soad[%d].f%d" % (i, j), t, "soad[%d].f%d" % (i, j)))
            self.add("\tsoad[%d].f6 = %s" % (i, hex(rng.next_u64())))
            self.cells.append(Cell("soad[%d].f6" % i, TYPE_BY_NAME["u64"], "soad[%d].f6" % i))

        # bit_set locals + aggregate fields
        for name, btype, backing, ucast, nbits in BITSET_TYPES:
            self.add("\t%s: %s = {%s}" % (name, btype, ", ".join(
                str(rng.range(nbits)) for _ in range(1 + rng.range(3)))))
            self.bs_cells.append(BsCell(name, backing, ucast, nbits, name))
        self.add("\tsoa[1].f5 = {1, 5}")
        self.bs_cells.append(BsCell("soa[1].f5", "u16le", "u16", 8, "soa[1].f5"))
        self.add("\ts0.f5 = {0, 7}")
        self.bs_cells.append(BsCell("s0.f5", "u16le", "u16", 8, "s0.f5"))

        # A 2-byte big-endian-backed set field (whole-slot loads of a narrow
        # field) and an array/map of sets.
        self.add("\tsoa[0].f7 = {0, 9, 15}")
        self.bs_cells.append(BsCell("soa[0].f7", "u16be", "u16", 16, "soa[0].f7"))
        self.add("\ts0.f7 = {2, 14}")
        self.bs_cells.append(BsCell("s0.f7", "u16be", "u16", 16, "s0.f7"))
        self.add("\tbss: [3]bit_set[0..<8; u16be]")
        for i in range(3):
            self.add("\tbss[%d] = {%s}" % (i, ", ".join(
                str(rng.range(8)) for _ in range(1 + rng.range(3)))))
            self.bs_cells.append(BsCell("bss[%d]" % i, "u16be", "u16", 8, "bss[%d]" % i))
        self.add("\tmb := map[int]bit_set[0..<8; u16le]{0 = {1, 6}}")
        self.bs_cells.append(BsCell("mb[0]", "u16le", "u16", 8, "mb[0]"))

        # -- operations -----------------------------------------------------
        nops = 20 + rng.range(8)
        for _ in range(nops):
            self.add("// op")
            kind = rng.range(100)
            if kind < 30:
                self.op_arith_imm(rng.choice(self.cells))
            elif kind < 38:
                self.op_arith_var()
            elif kind < 44:
                self.op_arith_call()
            elif kind < 50:
                self.op_ptr_call()
            elif kind < 62:
                self.op_compare()
            elif kind < 68:
                self.op_branch()
            elif kind < 78:
                self.op_compound()
            elif kind < 88:
                self.op_convert()
            elif kind < 92:
                self.op_store()
            else:
                self.op_bitset()

        # touch every declared cell once so nothing is dead
        for c in self.cells:
            self.print_value(c.read, c.typ)
        for b in self.bs_cells:
            self.print_bs(b.read, b)

        # Extended shapes run from an independent RNG stream: the classic part
        # above is byte-identical for every seed of the same revision, and the
        # extension lines are a deterministic suffix (old seed numbers keep
        # reproducing their program plus the extension).
        self.ext_rng = Rng((self.seed ^ 0xA5A55A5A5A5AA5A5) & MASK64)
        self.ext_decl = []
        self.ext_body = []
        self.gen_extensions()
        self.out = self.lines
        self.lines.extend(self.ext_body)
        self.add("}")
        main_index = self.lines.index("main :: proc() {")
        self.lines[main_index:main_index] = self.ext_decl
        return "\n".join(self.lines) + "\n"

    # -- operations ---------------------------------------------------------
    def op_arith_imm(self, cell):
        rng = self.rng
        t = cell.typ
        op = rng.choice(["+", "-", "*", "/", "%", "&", "|", "~", "<<", ">>"])
        if op in ("/", "%"):
            c = div_const(rng, t)
        elif op in ("<<", ">>"):
            c = str(shift_count(rng, t))
        else:
            c = literal(t, edge_pattern(rng, t))
        self.print_value("(%s %s %s)" % (cell.read, op, c), t)

    def op_arith_var(self):
        rng = self.rng
        groups = {}
        for c in self.cells:
            groups.setdefault(c.typ.name, []).append(c)
        groups = [g for g in groups.values() if len(g) >= 2]
        if not groups:
            return self.op_arith_imm(rng.choice(self.cells))
        g = rng.choice(groups)
        a, b = rng.shuffle(g)[:2]
        t = a.typ
        op = rng.choice(["+", "-", "*", "&", "|", "~", "<<", ">>"])
        if op in ("<<", ">>"):
            expr = "(%s %s (u32(%s) & %d))" % (a.read, op, b.read, t.bits - 1)
        else:
            expr = "(%s %s %s)" % (a.read, op, b.read)
        self.print_value(expr, t)

    def op_arith_call(self):
        rng = self.rng
        name, t = rng.choice(self.helpers)
        same = [c for c in self.cells if c.typ.name == t.name]
        if len(same) < 2:
            return self.op_arith_imm(rng.choice(self.cells))
        a, b = rng.shuffle(same)[:2]
        op = rng.choice(["+", "-", "*", "&", "|", "~"])
        if rng.range(2) == 0:
            arg0 = "(%s %s %s)" % (a.read, op, b.read)
        else:
            arg0 = a.read
        self.print_value("%s(%s, %s)" % (name, arg0, b.read), t)

    def op_ptr_call(self):
        rng = self.rng
        t = self.ptr_helper_type
        same = [c for c in self.locals if c.typ.name == t.name]
        if not same:
            return self.op_arith_imm(rng.choice(self.cells))
        c = rng.choice(same)
        self.add("\thp(&%s)" % c.read)
        self.print_value(c.read, t)

    def op_branch(self):
        rng = self.rng
        cell = rng.choice(self.cells)
        t = cell.typ
        op = rng.choice(["<", "<=", "==", "!=", ">", ">="])
        rhs = literal(t, edge_pattern(rng, t))
        lab = self.next_label()
        self.add("\tif %s %s %s {" % (cell.read, op, rhs))
        self.add('\t\tfmt.printf("L%03d true\\n")' % lab)
        self.add("\t} else {")
        self.add('\t\tfmt.printf("L%03d false\\n")' % lab)
        self.add("\t}")

    def op_store(self):
        rng = self.rng
        writable = [c for c in self.cells if c.write]
        cell = rng.choice(writable)
        t = cell.typ
        same = [c for c in self.cells if c.typ.name == t.name and c is not cell]
        op = rng.choice(["+", "-", "*", "&", "|", "~"])
        if same and rng.range(2) == 0:
            rhs = "%s %s %s" % (rng.choice(same).read, op, literal(t, edge_pattern(rng, t)))
        else:
            rhs = "%s %s %s" % (cell.read, op, literal(t, edge_pattern(rng, t)))
        self.add("\t%s = %s" % (cell.write, rhs))
        self.print_value(cell.read, t)

    def op_compare(self):
        rng = self.rng
        cell = rng.choice(self.cells)
        t = cell.typ
        op = rng.choice(["==", "!=", "<", "<=", ">", ">="])
        if rng.range(3) > 0:
            rhs = literal(t, edge_pattern(rng, t))
        else:
            same = [c for c in self.cells if c.typ.name == t.name and c is not cell]
            rhs = rng.choice(same).read if same else literal(t, edge_pattern(rng, t))
        self.print_bool("(%s %s %s)" % (cell.read, op, rhs))

    def op_compound(self):
        rng = self.rng
        writable = [c for c in self.cells if c.write]
        cell = rng.choice(writable)
        t = cell.typ
        op = rng.choice(["+=", "-=", "*=", "&=", "|=", "~=", "<<=", ">>="])
        if op in ("<<=", ">>="):
            c = str(shift_count(rng, t))
        elif rng.range(3) == 0:
            same = [c for c in self.cells if c.typ.name == t.name and c is not cell]
            if same:
                self.add("\t%s %s %s" % (cell.write, op, rng.choice(same).read))
                self.print_value(cell.read, t)
                return
            c = literal(t, edge_pattern(rng, t))
        else:
            c = literal(t, edge_pattern(rng, t))
        self.add("\t%s %s %s" % (cell.write, op, c))
        self.print_value(cell.read, t)

    def op_convert(self):
        rng = self.rng
        cell = rng.choice(self.cells)
        dst = rng.choice(TYPES)
        tmp = self.next_tmp()
        self.add("\t%s := %s(%s)" % (tmp, dst.name, cell.read))
        self.print_value(tmp, dst)
        if rng.range(2) == 0:
            back = self.next_tmp()
            self.add("\t%s := %s(%s)" % (back, cell.typ.name, tmp))
            self.print_value(back, cell.typ)

    def op_bitset(self):
        rng = self.rng
        b = rng.choice(self.bs_cells)
        n = b.nbits
        members = sorted({rng.range(n) for _ in range(1 + rng.range(3))})
        m = "{%s}" % ", ".join(str(x) for x in members)
        kind = rng.range(7)
        if kind == 0:
            self.add("\t%s |= %s" % (b.write, m))
            self.print_bs(b.read, b)
        elif kind == 1:
            self.add("\t%s &~= %s" % (b.write, m))
            self.print_bs(b.read, b)
        elif kind == 2:
            self.print_bs("~%s" % b.read, b)
        elif kind == 3:
            self.print_bs("(%s - %s)" % (b.read, m), b)
        elif kind == 4:
            self.print_bool("(%s == %s)" % (b.read, m))
        elif kind == 5:
            self.print_bool("%d in %s" % (rng.range(n), b.read))
        else:
            self.print_bs("(%s & %s)" % (b.read, m), b)

    # -- extended shapes ----------------------------------------------------
    # Everything below draws from self.ext_rng and emits into self.ext_decl /
    # self.ext_body, so the classic part is untouched. All names are X_- or
    # x-prefixed to avoid colliding with the classic program.

    def ext_setup(self):
        """Declare the extension types and helper procedures (file scope)."""
        rng = self.ext_rng
        self.out = self.ext_decl
        t1 = rng.choice([t for t in TYPES if t.bits <= 64])
        t2 = rng.choice([t for t in TYPES if t.bits <= 64])
        self.ext_r1, self.ext_r2 = t1, t2
        self.add("X_R :: struct {")
        self.add("\ta: %s," % t1.name)
        self.add("\tb: %s," % t2.name)
        self.add("\tc: u64,")
        self.add("\td: bit_set[0..<8; u16be],")
        self.add("}")
        self.add("")
        self.add("X_U :: union {")
        for m in ("u8", "u16be", "u32", "u64", "u128", "X_R"):
            self.add("\t%s," % m)
        self.add("}")
        self.add("")
        self.add("X_E :: enum u8 { ea, eb, ec = 7, ed }")
        self.add("X_E16 :: enum u16be { xa, xb, xc }")
        self.add("X_TAGGED :: struct {")
        self.add("\te: X_E,")
        self.add("\tu: X_U,")
        self.add("}")
        self.add("X_DA :: distinct u32be")
        self.add("X_DB :: distinct i16le")
        self.add("X_ES :: struct {")
        self.add("\tx: u64,")
        self.add("\ty: u64,")
        self.add("\tz: u32be,")
        self.add("\tw: i16le,")
        self.add("\tv: u128,")
        self.add("}")
        self.add("")
        self.add("xrsum :: proc(v: X_R) -> u64 {")
        self.add("\treturn u64(v.a) ~ u64(v.b) + v.c + u64(transmute(u16be)(v.d))")
        self.add("}")
        self.add("xrs_sum :: proc(v: []X_R) -> u64 {")
        self.add("\ts: u64")
        self.add("\tfor e in v { s += xrsum(e) }")
        self.add("\treturn s")
        self.add("}")
        self.add("xra_sum :: proc(v: [4]X_R) -> u64 {")
        self.add("\ts: u64")
        self.add("\tfor e in v { s = s ~ xrsum(e) }")
        self.add("\treturn s")
        self.add("}")
        self.add("xmr2 :: proc(a: u64, b: u64) -> (u64, u64) {")
        self.add("\treturn a + b, a ~ b")
        self.add("}")
        self.add("xmr3 :: proc(a: u32, b: u32) -> (x: u32, y: u64, ok: bool) {")
        self.add("\tdefer x += 1")
        self.add("\tif a > b {")
        self.add("\t\treturn a - b, u64(a) * u64(b), true")
        self.add("\t}")
        self.add("\treturn b - a, u64(b) - u64(a), false")
        self.add("}")
        self.add("xdn :: proc(n: u64) -> (r: u64) {")
        self.add("\tr = n")
        self.add("\tdefer r *= 3")
        self.add("\tif n & 1 == 0 { return }")
        self.add("\tr ~= 5")
        self.add("\treturn")
        self.add("}")
        self.add("xdl :: proc(n: u64) -> u64 {")
        self.add("\tr := n")
        self.add("\tdefer r *= 3")
        self.add("\tif n & 1 == 0 { r += 1; return r }")
        self.add("\treturn r ~ 5")
        self.add("}")
        self.add("xdp :: proc(p: ^u64, n: u64) -> (r: u64, ok: bool) {")
        self.add("\tdefer p^ += 3")
        self.add("\tif n & 1 == 0 {")
        self.add("\t\treturn n / 2, false")
        self.add("\t}")
        self.add("\tfor i in 0 ..< 3 {")
        self.add("\t\tif i == int(n % 3) {")
        self.add("\t\t\treturn n + u64(i), true")
        self.add("\t\t}")
        self.add("\t}")
        self.add("\treturn n, true")
        self.add("}")
        self.add("")

    def ext_state(self):
        """Declare the extension locals inside main."""
        rng = self.ext_rng
        self.out = self.ext_body
        self.add("// op")
        self.add("\trs: [4]X_R")
        for i in range(4):
            self.add("\trs[%d] = X_R{a = %s, b = %s, c = %s, d = {%s}}" % (
                i, literal(self.ext_r1, edge_pattern(rng, self.ext_r1)),
                literal(self.ext_r2, edge_pattern(rng, self.ext_r2)),
                hex(rng.next_u64()),
                ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(2)))))
        self.add("\trsl := rs[:]")
        self.add("\tesoa: #soa[4]X_ES")
        for i in range(4):
            for f, t in (("x", U64), ("y", U64), ("z", U32BE), ("w", I16LE)):
                self.add("\tesoa[%d].%s = %s" % (i, f, literal(t, edge_pattern(rng, t))))
            self.add("\tesoa[%d].v = u128(0x%032x)" % (i, rng.next_u128()))
        self.add("\tdarr := [2]X_DA{X_DA(%s), X_DA(%s)}" % (
            hex(rng.next_u64() & 0xffffffff), hex(rng.next_u64() & 0xffffffff)))
        self.add("\tdmap := map[int]X_DA{0 = X_DA(%s), 5 = X_DA(%s)}" % (
            hex(rng.next_u64() & 0xffffffff), hex(rng.next_u64() & 0xffffffff)))
        self.add("\ttg: X_TAGGED")
        self.add("\tda: X_DA = X_DA(%s)" % hex(rng.next_u64() & 0xffffffff))
        self.add("\tdb: X_DB = X_DB(%s)" % literal(I16LE, edge_pattern(rng, I16LE)))

    def gen_extensions(self):
        rng = self.ext_rng
        self.ext_setup()
        self.ext_state()
        nops = 10 + rng.range(8)
        for _ in range(nops):
            self.add("// op")
            kind = rng.range(100)
            if kind < 13:
                self.ext_multiret()
            elif kind < 26:
                self.ext_defer()
            elif kind < 40:
                self.ext_struct_slice()
            elif kind < 53:
                self.ext_ptr_field()
            elif kind < 66:
                self.ext_any()
            elif kind < 78:
                self.ext_soa_dyn()
            elif kind < 88:
                self.ext_union()
            elif kind < 94:
                self.ext_distinct()
            else:
                self.ext_enum()
        self.out = self.lines

    def ext_multiret(self):
        rng = self.ext_rng
        c1 = rng.choice(self.cells)
        c2 = rng.choice(self.cells)
        a, b = self.next_tmp(), self.next_tmp()
        self.add("\t%s, %s := xmr2(u64(%s), u64(%s))" % (a, b, c1.read, c2.read))
        self.print_value(a, U64)
        self.print_value(b, U64)
        self.add("\t%s, %s = xmr2(%s, %s)" % (a, b, b, a))
        self.print_value(a, U64)
        self.print_value(b, U64)
        x, y, ok = self.next_tmp(), self.next_tmp(), self.next_tmp()
        self.add("\t%s, %s, %s := xmr3(u32(%s), u32(%s))" % (x, y, ok, c1.read, c2.read))
        self.print_value(x, U32)
        self.print_value(y, U64)
        self.print_bool(ok)
        v, vok = self.next_tmp(), self.next_tmp()
        key = rng.choice([0, 1, 7, 2])
        self.add("\t%s, %s := m0[%d]" % (v, vok, key))
        self.print_value(v, self.map0_type)
        self.print_bool(vok)
        groups = {}
        for c in self.cells:
            if c.write:
                groups.setdefault(c.typ.name, []).append(c)
        groups = [g for g in groups.values() if len(g) >= 2]
        if groups:
            g = rng.choice(groups)
            p, q = rng.shuffle(g)[:2]
            self.add("\t%s, %s = %s, %s" % (p.write, q.write, q.read, p.read))
            self.print_value(p.read, p.typ)
            self.print_value(q.read, q.typ)

    def ext_defer(self):
        rng = self.ext_rng
        c = rng.choice(self.cells)
        z, pz = self.next_tmp(), self.next_tmp()
        self.add("\t%s := u64(%s)" % (z, c.read))
        self.add("\t%s := &%s" % (pz, z))
        r, ok = self.next_tmp(), self.next_tmp()
        self.add("\t%s, %s := xdp(%s, u64(%s))" % (r, ok, pz, rng.choice(self.cells).read))
        self.print_value(r, U64)
        self.print_value(z, U64)  # the deferred p^ += 3 is visible here
        self.print_bool(ok)
        self.print_value("xdn(u64(%s))" % c.read, U64)
        self.print_value("xdl(u64(%s))" % c.read, U64)

    def ext_struct_slice(self):
        rng = self.ext_rng
        k = rng.range(4)
        self.print_value("xrs_sum(rsl)", U64)
        lo = rng.range(2)
        hi = 3 + rng.range(2)
        self.print_value("xrs_sum(rsl[%d:%d])" % (lo, hi), U64)
        self.print_value("xra_sum(rs)", U64)
        self.print_value("xrsum(rs[%d])" % k, U64)
        if rng.range(2) == 0:
            f, t = "a", self.ext_r1
        else:
            f, t = "b", self.ext_r2
        self.add("\trsl[%d].%s = rsl[%d].%s ~ %s" % (
            k, f, k, f, literal(t, edge_pattern(rng, t))))
        self.print_value("xrsum(rsl[%d])" % k, U64)
        nk = (k + 1) % 4
        self.add("\trsl[%d].d = {%s}" % (nk, ", ".join(
            str(rng.range(8)) for _ in range(1 + rng.range(2)))))
        self.print_value("xrs_sum(rsl)", U64)

    def ext_ptr_field(self):
        rng = self.ext_rng
        k = rng.range(4)
        f, t = rng.choice([("a", self.ext_r1), ("b", self.ext_r2), ("c", U64)])
        p = self.next_tmp()
        self.add("\t%s := &rs[%d].%s" % (p, k, f))
        self.add("\t%s^ = %s^ %s %s" % (
            p, p, rng.choice(["~", "+", "-", "&", "|"]),
            literal(t, edge_pattern(rng, t))))
        self.print_value("rs[%d].%s" % (k, f), t)
        idx = self.next_tmp()
        self.add("\t%s := int(u64(%s) %% 4)" % (idx, rng.choice(self.cells).read))
        p2 = self.next_tmp()
        self.add("\t%s := &rsl[%s].c" % (p2, idx))
        self.add("\t%s^ += 0x1000" % p2)
        self.print_value("rsl[%s].c" % idx, U64)
        mp = self.next_tmp()
        self.add("\t%s := raw_data(parr[:])" % mp)
        off = self.next_tmp()
        self.add("\t%s := int(u64(%s) %% 3)" % (off, rng.choice(self.cells).read))
        self.print_value("%s[%s]" % (mp, off), self.parr_type)
        q = self.next_tmp()
        self.add("\t%s := (^%s)(uintptr(%s) + uintptr(%s) * size_of(%s))" % (
            q, self.parr_type.name, mp, off, self.parr_type.name))
        self.add("\t%s^ = %s^ ~ %s" % (
            q, q, literal(self.parr_type, edge_pattern(rng, self.parr_type))))
        self.print_value("%s[%s]" % (mp, off), self.parr_type)

    def ext_any(self):
        rng = self.ext_rng
        an, av = self.next_tmp(), self.next_tmp()
        t = rng.choice(TYPES)
        self.add("\t%s: %s = %s" % (av, t.name, literal(t, edge_pattern(rng, t))))
        self.add("\t%s: any = %s" % (an, av))
        q = self.next_tmp()
        self.add("\tswitch %s in %s {" % (q, an))
        self.add("\tcase %s:" % t.name)
        self.print_value(q, t)
        self.add("\tcase:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d no-match\\n")' % lab)
        self.add("\t}")
        q2, ok2 = self.next_tmp(), self.next_tmp()
        self.add("\tif %s, %s := %s.(%s); %s {" % (q2, ok2, an, t.name, ok2))
        self.print_value(q2, t)
        self.add("\t} else {")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d no-assert\\n")' % lab)
        self.add("\t}")
        # box a struct, an enum and a bit set through the same any variable
        self.add("\t%s = rs[%d]" % (an, rng.range(4)))
        self.add("\tswitch %s in %s {" % (q, an))
        self.add("\tcase X_R:")
        self.print_value("xrsum(%s)" % q, U64)
        self.add("\tcase:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d not-R\\n")' % lab)
        self.add("\t}")
        self.add("\t%s = X_E(%d)" % (an, rng.range(9)))
        self.add("\tswitch %s in %s {" % (q, an))
        self.add("\tcase X_E:")
        self.print_value("u8(%s)" % q, U8)
        self.add("\tcase:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d not-E\\n")' % lab)
        self.add("\t}")
        self.add("\t%s = bss[%d]" % (an, rng.range(3)))
        self.add("\tswitch %s in %s {" % (q, an))
        self.add("\tcase bit_set[0..<8; u16be]:")
        self.print_value("transmute(u16be)(%s)" % q, U16BE)
        self.add("\tcase:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d not-BS\\n")' % lab)
        self.add("\t}")

    def ext_soa_dyn(self):
        rng = self.ext_rng
        si = self.next_tmp()
        self.add("\t%s := int(u64(%s) %% 4)" % (si, rng.choice(self.cells).read))
        self.add("\tesoa[%s].x = esoa[%s].x + %s" % (
            si, si, hex(rng.next_u64() & 0xffff)))
        self.print_value("esoa[%s].x" % si, U64)
        col = self.next_tmp()
        self.add("\t%s := esoa[:].y" % col)
        self.print_value("%s[%s]" % (col, si), U64)
        ci = self.next_tmp()
        self.add("\t%s := int(u64(%s) %% 2)" % (ci, rng.choice(self.cells).read))
        self.add("\tswitch %s {" % ci)
        self.add("\tcase 0:")
        self.add("\t\tesoa[%s].x = %s" % (si, hex(rng.next_u64())))
        self.add("\tcase 1:")
        self.add("\t\tesoa[%s].y = %s" % (si, hex(rng.next_u64())))
        self.add("\t}")
        self.print_value("esoa[%s].x" % si, U64)
        self.print_value("esoa[%s].y" % si, U64)
        p = self.next_tmp()
        f, t = rng.choice([("z", U32BE), ("w", I16LE)])
        self.add("\t%s := &esoa[%s].%s" % (p, si, f))
        self.add("\t%s^ = %s^ %s %s" % (
            p, p, rng.choice(["~", "+"]), literal(t, edge_pattern(rng, t))))
        self.print_value("esoa[%s].%s" % (si, f), t)
        self.add("\tesoa[%s].v = esoa[%s].v ~ u128(%s)" % (si, si, hex(rng.next_u128())))
        self.print_value("esoa[%s].v" % si, U128)

    def ext_union(self):
        rng = self.ext_rng
        u = self.next_tmp()
        self.add("\t%s: X_U" % u)
        member = rng.choice(["u8", "u16be", "u32", "u64", "u128", "X_R"])
        if member == "X_R":
            val = "X_R{a = %s, b = %s, c = %s, d = {%s}}" % (
                literal(self.ext_r1, edge_pattern(rng, self.ext_r1)),
                literal(self.ext_r2, edge_pattern(rng, self.ext_r2)),
                hex(rng.next_u64()),
                ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(2))))
        elif member == "u128":
            val = "u128(0x%032x)" % rng.next_u128()
        else:
            t = TYPE_BY_NAME[member]
            val = "%s(%s)" % (member, literal(t, edge_pattern(rng, t)))
        self.add("\t%s = %s" % (u, val))
        if member == "X_R":
            self.print_value("xrsum(%s.(X_R))" % u, U64)
        elif member == "u128":
            self.print_value("%s.(u128)" % u, U128)
        else:
            self.print_value("%s.(%s)" % (u, member), TYPE_BY_NAME[member])
        p8, p64 = self.next_tmp(), self.next_tmp()
        self.add("\t%s := cast(^u8)&%s" % (p8, u))
        self.add("\t%s := cast(^u64)&%s" % (p64, u))
        self.print_value("%s^" % p8, U8)
        self.print_value("%s^" % p64, U64)
        self.add("\t%s^ = %s" % (p8, hex(rng.next_u64() & 0xff)))
        self.print_value("%s^" % p64, U64)
        q = self.next_tmp()
        self.add("\tswitch %s in %s {" % (q, u))
        self.add("\tcase u8:")
        self.print_value(q, U8)
        self.add("\tcase u16be:")
        self.print_value(q, U16BE)
        self.add("\tcase u32:")
        self.print_value(q, U32)
        self.add("\tcase u64:")
        self.print_value(q, U64)
        self.add("\tcase u128:")
        self.print_value(q, U128)
        self.add("\tcase X_R:")
        self.print_value("xrsum(%s)" % q, U64)
        self.add("\t}")

    def ext_enum(self):
        rng = self.ext_rng
        e = self.next_tmp()
        self.add("\t%s := X_E(int(u64(%s) %% 9))" % (e, rng.choice(self.cells).read))
        self.add("\tswitch %s {" % e)
        self.add("\tcase .ea:")
        self.print_value("u8(%s)" % e, U8)
        self.add("\tcase .eb, .ec:")
        self.print_value("u8(%s)" % e, U8)
        self.add("\tcase .ed:")
        self.print_value("u8(%s)" % e, U8)
        self.add("\t}")
        self.add("\t#partial switch %s {" % e)
        self.add("\tcase .ed:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d ed\\n")' % lab)
        self.add("\tcase:")
        lab = self.next_label()
        self.add('\t\tfmt.printf("L%03d other\\n")' % lab)
        self.add("\t}")
        e16 = self.next_tmp()
        self.add("\t%s: X_E16 = X_E16(%d)" % (e16, rng.range(3)))
        self.print_bool("%s == .xb" % e16)
        self.print_value("u16be(%s)" % e16, U16BE)
        self.add("\ttg.e = X_E(int(u64(%s) %% 9))" % rng.choice(self.cells).read)
        self.add("\tswitch tg.e {")
        self.add("\tcase .ea:")
        self.add("\t\ttg.u = u8(%s)" % hex(rng.next_u64() & 0xff))
        self.print_value("tg.u.(u8)", U8)
        self.add("\tcase .eb:")
        self.add("\t\ttg.u = u64(%s)" % hex(rng.next_u64()))
        self.print_value("tg.u.(u64)", U64)
        self.add("\tcase .ec, .ed:")
        self.add("\t\ttg.u = X_R{a = %s, b = %s, c = %s, d = {%s}}" % (
            literal(self.ext_r1, edge_pattern(rng, self.ext_r1)),
            literal(self.ext_r2, edge_pattern(rng, self.ext_r2)),
            hex(rng.next_u64()),
            ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(2)))))
        self.print_value("xrsum(tg.u.(X_R))", U64)
        self.add("\t}")

    def ext_distinct(self):
        rng = self.ext_rng
        self.add("\tda = X_DA(u32be(%s))" % hex(rng.next_u64() & 0xffffffff))
        self.print_value("u32be(da)", U32BE)
        self.print_value("u64(da)", U64)
        self.add("\tda += %d" % rng.range(100))
        self.print_value("u32be(da)", U32BE)
        self.add("\tdb = X_DB(i16le(u32be(da)))")
        self.print_value("i16le(db)", I16LE)
        self.print_value("u64(db)", U64)
        self.add("\tdarr[0] = darr[1] ~ X_DA(%s)" % hex(rng.next_u64() & 0xffffffff))
        self.print_value("u32be(darr[0])", U32BE)
        self.add("\tdmap[1] = da")
        self.print_value("u32be(dmap[1])", U32BE)
        self.print_value("u32be(dmap[5])", U32BE)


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
        return (seed, None, res)
    detail = {"direct": d, "ssa": s}
    if opts.oracle:
        oout = os.path.join(workdir, "seed_%d_oracle" % seed)
        code, so, se = run_cmd([opts.oracle, "build", src, "-file", "-out:" + oout],
                              opts.build_timeout, env)
        if code == 0:
            detail["oracle"] = run_cmd([oout], opts.run_timeout, env)
        else:
            detail["oracle"] = ("build-fail", code, (so + se)[-2000:])
    return (seed, detail, res)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="operand_diff_",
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
                print("seed %d: INVALID  both backends failed to build: %r" % (
                    seed, res["direct"][2][-500:]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                print("seed %d: TIMEOUT  both backends timed out" % seed)
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            print("seed %d: DIVERGE" % seed)
            report_divergence(seed, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d diverged (work dir %s)" % (
        done, opts.sweep, done - bad, bad, keep))
    return 1 if bad else 0


def strip_card(text):
    """Drop the `card` column of bit-set lines: the oracle reports it
    byte-swapped for endian-backed sets (docs/operand_diff.md)."""
    out = []
    for line in text.splitlines():
        m = re.match(r"^(L\d+ [0-9a-f]+) \d+ (true|false)$", line)
        out.append("%s %s" % (m.group(1), m.group(2)) if m else line)
    return out


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def first_diff_entries(a, b):
    """Like first_diff_lines but on already-split (and maybe rewritten) lines."""
    for i in range(min(len(a), len(b))):
        if a[i] != b[i]:
            return i, a[i], b[i]
    if len(a) != len(b):
        i = min(len(a), len(b))
        return i, (a[i] if i < len(a) else "<missing>"), (b[i] if i < len(b) else "<missing>")
    return None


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
                do = first_diff_entries(strip_card(out[1]), strip_card(o[1]))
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
    workdir = tempfile.mkdtemp(prefix="operand_min_",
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
