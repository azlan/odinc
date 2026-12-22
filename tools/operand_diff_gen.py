#!/usr/bin/env python3
"""Deterministic operand-handling differential generator for the odinc backends.

Emits small, valid Odin programs that stress operand width, endianness and
slot handling: 8/16/32/64/128-bit integers, endian-distinct types
(i16le/be, u32le/be, ...), bit_set[..; u16le/u16be], comparisons against
immediates and other values, arithmetic, compound assignments, conversions
between widths and endiannesses, map/slice/array/pointer/#soa accesses.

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
classified against the official compiler with --oracle.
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
        self.label = 0
        self.tmp = 0
        self.cells = []      # plain integer cells
        self.bs_cells = []   # bit_set cells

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

        self.add("}")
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


def gen_program(seed):
    return Gen(seed).gen()


# -- differential harness ---------------------------------------------------

def run_cmd(cmd, timeout):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout)
        return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return "timeout", "", ""


def build_and_run(odinc, src, out, backend, env, build_timeout, run_timeout):
    cmd = [odinc, "build", src, "-o", out, "-no-cache"]
    if backend != "direct":
        cmd.append("-backend:" + backend)
    code, stdout, stderr = run_cmd(cmd, build_timeout)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout)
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
        return (seed, None, res)
    detail = {"direct": d, "ssa": s}
    if opts.oracle:
        oout = os.path.join(workdir, "seed_%d_oracle" % seed)
        code, so, se = run_cmd([opts.oracle, "build", src, "-file", "-out:" + oout],
                              opts.build_timeout)
        if code == 0:
            detail["oracle"] = run_cmd([oout], opts.run_timeout)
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
            print("seed %d: DIVERGE  direct=%r  ssa=%r" % (
                seed, res["direct"][:2], res["ssa"][:2]))
            if "oracle" in detail:
                print("  oracle: %r" % (detail["oracle"][:2],))
            print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
    print("%d seeds run from %d: %d clean, %d diverged (work dir %s)" % (
        done, opts.sweep, done - bad, bad, keep))
    return 1 if bad else 0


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
