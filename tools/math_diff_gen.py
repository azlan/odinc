#!/usr/bin/env python3
"""Deterministic math (matrix/quaternion/complex/vector) differential generator.

Emits small, valid Odin programs that stress constant evaluation and codegen of
the math types: matrix[I, J] of f16/f32/f64, quaternion64/128/256,
complex64/128 and fixed vectors [N]f.  Each seed produces exactly one program
(a local splitmix64 PRNG, independent of Python's random module), every
expression is printed as the exact bit pattern of its result (transmuted to
integers, NaN canonicalized), so any stdout difference between
`-backend:direct`, `-backend:ssa` and the official compiler is a bug.

Covered per seed (chosen by the seed): matrix literals from exact bit
patterns, constant broadcasts `M4(2)`, file-scope constant folds
(`K :: A + B`, `K :: M(1.0/3.0)`, quaternion/complex literals `1+2i+3j+4k`),
`+ - *` (matrix product), scalar multiply in both orders, matrix*vector and
vector*matrix, transpose, determinant, inverse, hadamard product, outer
product, dot/length/normalize, quaternion multiply/conjugate/normalize/
rotate, complex arithmetic, element-type conversions between matrix,
quaternion and complex types, and rectangular matrix products.

usage:
  tools/math_diff_gen.py --seed 7                     # print the program
  tools/math_diff_gen.py --sweep 0 --count 500 --jobs 2 \
      --odin-root /home/server/code/Odin             # 3-way differential
  tools/math_diff_gen.py --minimize p.odin            # ddmin a divergence

The sweep builds every program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) and, when an oracle is available (--oracle or
$ODIN_ROOT/odin), with the official compiler too, then compares exit code and
stdout.  Diverging programs are kept under --keep (default: a fresh directory
under $TMPDIR) together with their outputs; a program that fails to build
under every compiler is reported as INVALID, never counted clean.
"""

import argparse
import concurrent.futures
import os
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


# -- element types ----------------------------------------------------------

ELEM = {
    "f16": dict(bits=16, man_bits=10, exp_bits=5, bias=15,
                man=0x03ff, canon="canon16", put="put_f16", int="u16", digits=4),
    "f32": dict(bits=32, man_bits=23, exp_bits=8, bias=127,
                man=0x007fffff, canon="canon32", put="put_f32", int="u32", digits=8),
    "f64": dict(bits=64, man_bits=52, exp_bits=11, bias=1023,
                man=0x000fffffffffffff, canon="canon64", put="put_f64",
                int="u64", digits=16),
}

SPECIAL_BITS = {
    "f16": [0x0000, 0x8000, 0x0001, 0x7bff, 0x3c00, 0x4000],
    "f32": [0x00000000, 0x80000000, 0x00000001, 0x7f7fffff, 0x3f800000, 0x40000000],
    "f64": [0, 0x8000000000000000, 1, 0x7fefffffffffffff,
            0x3ff0000000000000, 0x4000000000000000],
}

# Exactly-representable decimal literals (dyadics, small integers) plus a few
# deliberately inexact ones (0.1, 1.0/3.0) to exercise constant rounding.
CONST_POOL = {
    "f16": ["0", "1", "-1", "2", "-3", "0.5", "-0.5", "0.25", "8", "-16",
            "0.125", "0.1", "1.0/3.0", "0.0625", "31"],
    "f32": ["0", "1", "-1", "2", "-3", "0.5", "-0.5", "0.25", "8", "-16",
            "0.125", "0.1", "1.0/3.0", "1e-8", "1e8", "3.14159265358979"],
    "f64": ["0", "1", "-1", "2", "-3", "0.5", "-0.5", "0.25", "8", "-16",
            "0.125", "0.1", "1.0/3.0", "1e-8", "1e8", "3.141592653589793"],
}


class MT:
    """A matrix type: source spelling plus shape and element type."""

    def __init__(self, name, rows, cols, elem):
        self.name = name
        self.rows = rows
        self.cols = cols
        self.elem = elem

    def __repr__(self):
        return self.name


SQUARE_MATS = [
    MT("linalg.Matrix2f32", 2, 2, "f32"),
    MT("linalg.Matrix4f32", 4, 4, "f32"),
    MT("linalg.Matrix3f32", 3, 3, "f32"),
    MT("matrix[2, 2]f32", 2, 2, "f32"),
    MT("matrix[3, 3]f32", 3, 3, "f32"),
    MT("matrix[4, 4]f32", 4, 4, "f32"),
    MT("matrix[2, 2]f16", 2, 2, "f16"),
    MT("matrix[3, 3]f16", 3, 3, "f16"),
    MT("matrix[4, 4]f16", 4, 4, "f16"),
    MT("matrix[2, 2]f64", 2, 2, "f64"),
    MT("matrix[3, 3]f64", 3, 3, "f64"),
    MT("matrix[4, 4]f64", 4, 4, "f64"),
]

RECT_MATS = [
    MT("matrix[2, 3]f32", 2, 3, "f32"),
    MT("matrix[3, 2]f32", 3, 2, "f32"),
    MT("matrix[3, 4]f32", 3, 4, "f32"),
    MT("matrix[4, 2]f32", 4, 2, "f32"),
]

QUATS = [
    ("quaternion64", "f16"),
    ("quaternion128", "f32"),
    ("quaternion256", "f64"),
]

COMPLEXES = [
    ("complex64", "f32"),
    ("complex128", "f64"),
]


def vec_name(n, elem):
    return "[%d]%s" % (n, elem)


PRELUDE = """\
package main

import "core:math/linalg"

foreign import libc "system:c"
foreign libc {
\twrite :: proc "c" (fd: i32, buf: [^]u8, n: uint) -> i32 ---
}

LINE: [64]u8

emit_str :: proc(s: string) {
\tfor i in 0 ..< len(s) {
\t\tLINE[i] = s[i]
\t}
\twrite(1, &LINE[0], uint(len(s)))
}

emit_hex :: proc(v: u64, digits: uint) {
\tHEX := "0123456789abcdef"
\tfor i in 0 ..< digits {
\t\tLINE[i] = HEX[(v >> ((digits - 1 - i) * 4)) & 0xf]
\t}
\tLINE[digits] = '\\n'
\twrite(1, &LINE[0], uint(digits + 1))
}

// NaNs are canonicalized: their payload is not specified by the language.
canon16 :: proc(v: u16) -> u16 {
\tif (v & 0x7c00) == 0x7c00 && (v & 0x03ff) != 0 {
\t\treturn 0x7e00
\t}
\treturn v
}

canon32 :: proc(v: u32) -> u32 {
\tif (v & 0x7f800000) == 0x7f800000 && (v & 0x007fffff) != 0 {
\t\treturn 0x7fc00000
\t}
\treturn v
}

canon64 :: proc(v: u64) -> u64 {
\tif (v & 0x7ff0000000000000) == 0x7ff0000000000000 && (v & 0x000fffffffffffff) != 0 {
\t\treturn 0x7ff8000000000000
\t}
\treturn v
}

put_f16 :: proc(v: f16) {
\temit_hex(u64(canon16(transmute(u16)v)), 4)
}

put_f32 :: proc(v: f32) {
\temit_hex(u64(canon32(transmute(u32)v)), 8)
}

put_f64 :: proc(v: f64) {
\temit_hex(canon64(transmute(u64)v), 16)
}

put_bool :: proc(b: bool) {
\tif b {
\t\temit_str("true\\n")
\t} else {
\t\temit_str("false\\n")
\t}
}
"""


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.consts = []      # file-scope lines (each a `// op` block)
        self.body = []        # main body lines
        self.helpers = {}     # name -> source, insertion ordered
        self.tmp = 0
        self.tag_n = 0
        self.block_id = 0

    # -- emission helpers --

    def add(self, line):
        self.body.append(line)

    def tag(self, desc):
        self.tag_n += 1
        self.add("\t// op")
        self.add('\temit_str("# %03d %s\\n")' % (self.tag_n, desc))

    def next_tmp(self):
        self.tmp += 1
        return "v%d" % self.tmp

    @staticmethod
    def conv(mt, lit):
        return "(%s)(%s)" % (mt.name, lit)

    def expr_op(self, desc, expr, put):
        self.tag(desc)
        tmp = self.next_tmp()
        self.add("\t%s := %s" % (tmp, expr))
        self.add("\t%s(%s)" % (put, tmp))

    def expr_direct(self, desc, expr, put):
        self.tag(desc)
        self.add("\t%s(%s)" % (put, expr))

    def stmt_op(self, desc, stmt, put, var):
        self.tag(desc)
        self.add("\t" + stmt)
        self.add("\t%s(%s)" % (put, var))

    # -- value helpers --

    def float_bits(self, elem, moderate=False):
        e = ELEM[elem]
        r = self.rng
        if not moderate and r.range(100) < 8:
            return r.choice(SPECIAL_BITS[elem])
        if moderate:
            exp = e["bias"] + r.range(6) - 3
        else:
            exp = e["bias"] + r.range(26) - 12
        man = r.next_u64() & e["man"]
        sign = (r.next_u64() & 1) << (e["bits"] - 1)
        return sign | (exp << e["man_bits"]) | man

    def scalar_lit(self, elem, typed=False):
        lit = self.rng.choice(CONST_POOL[elem])
        if typed and self.rng.range(4) == 0:
            return "%s(%s)" % (elem, lit)
        if any(ch in lit for ch in "+-*/"):
            return "(%s)" % lit
        return lit

    # -- put helpers --

    def need_put_m(self, mt):
        name = "put_m_%d_%d_%s" % (mt.rows, mt.cols, mt.elem)
        if name not in self.helpers:
            e = ELEM[mt.elem]
            self.helpers[name] = (
                "%s :: proc(m: matrix[%d, %d]%s) {\n"
                "\ta := transmute([%d]%s)m\n"
                "\tfor x in a {\n"
                "\t\temit_hex(u64(%s(x)), %d)\n"
                "\t}\n"
                "}" % (name, mt.rows, mt.cols, mt.elem, mt.rows * mt.cols,
                       e["int"], e["canon"], e["digits"]))
        return name

    def need_put_v(self, n, elem):
        name = "put_v_%d_%s" % (n, elem)
        if name not in self.helpers:
            e = ELEM[elem]
            self.helpers[name] = (
                "%s :: proc(v: [%d]%s) {\n"
                "\tfor x in v {\n"
                "\t\temit_hex(u64(%s(transmute(%s)x)), %d)\n"
                "\t}\n"
                "}" % (name, n, elem, e["canon"], e["int"], e["digits"]))
        return name

    def need_put_q(self, elem):
        name = "put_q_%s" % elem
        if name not in self.helpers:
            e = ELEM[elem]
            lines = ["%s :: proc(q: quaternion%d) {" % (name, 4 * e["bits"])]
            for f in ("x", "y", "z", "w"):
                lines.append("\temit_hex(u64(%s(transmute(%s)q.%s)), %d)" % (
                    e["canon"], e["int"], f, e["digits"]))
            lines.append("}")
            self.helpers[name] = "\n".join(lines)
        return name

    def need_put_c(self, elem):
        name = "put_c_%s" % elem
        if name not in self.helpers:
            e = ELEM[elem]
            lines = ["%s :: proc(c: complex%d) {" % (name, 2 * e["bits"])]
            for f in ("real", "imag"):
                lines.append("\temit_hex(u64(%s(transmute(%s)%s(c))), %d)" % (
                    e["canon"], e["int"], f, e["digits"]))
            lines.append("}")
            self.helpers[name] = "\n".join(lines)
        return name

    def need_put_elem(self, elem):
        return ELEM[elem]["put"]

    # -- initializers --

    def matrix_init(self, name, mt, moderate=False):
        e = ELEM[mt.elem]
        vals = [self.float_bits(mt.elem, moderate) for _ in range(mt.rows * mt.cols)]
        self.add("\t%s := transmute(%s)([%d]%s{%s})" % (
            name, mt.name, mt.rows * mt.cols, e["int"],
            ", ".join(hex(v) for v in vals)))

    def vector_init(self, name, n, elem):
        e = ELEM[elem]
        vals = [self.float_bits(elem) for _ in range(n)]
        self.add("\t%s := transmute([%d]%s)([%d]%s{%s})" % (
            name, n, elem, n, e["int"], ", ".join(hex(v) for v in vals)))

    # -- blocks --

    def matrix_block(self, mt):
        n = mt.rows
        elem = mt.elem
        put = self.need_put_m(mt)
        vput = self.need_put_v(n, elem)
        self.block_id += 1
        m0, m1, md0, w0 = ("m0_%d" % self.block_id, "m1_%d" % self.block_id,
                          "md0_%d" % self.block_id, "w0_%d" % self.block_id)
        self.add("\t// matrix block %s" % mt.name)
        self.matrix_init(m0, mt)
        self.matrix_init(m1, mt)
        self.expr_op("add " + mt.name, m0 + " + " + m1, put)
        self.expr_op("sub " + mt.name, m0 + " - " + m1, put)
        self.expr_op("neg " + mt.name, "-" + m0, put)
        self.expr_op("mul " + mt.name, m0 + " * " + m1, put)
        sl = self.scalar_lit(elem)
        self.expr_op("smul " + mt.name, m0 + " * " + sl, put)
        self.expr_op("smul_l " + mt.name, sl + " * " + m0, put)
        self.expr_op("bcast " + mt.name, self.conv(mt, sl), put)
        self.expr_op("add_bcast " + mt.name, m0 + " + " + self.conv(mt, "2"), put)
        self.vector_init(w0, n, elem)
        self.expr_op("mul_vec " + mt.name, m0 + " * " + w0, vput)
        self.expr_op("vec_mul " + mt.name, w0 + " * " + m0, vput)
        self.expr_op("transpose " + mt.name, "linalg.transpose(%s)" % m0, put)
        self.matrix_init(md0, mt, moderate=True)
        self.add("\t%s += %s" % (md0, self.conv(mt, "8")))
        self.expr_op("determinant " + mt.name,
                     "linalg.determinant(%s)" % md0, self.need_put_elem(elem))
        self.expr_op("inverse " + mt.name, "linalg.inverse(%s)" % md0, put)
        self.expr_op("hadamard " + mt.name,
                     "linalg.hadamard_product(%s, %s)" % (m0, m1), put)
        self.expr_op("eq " + mt.name, "%s == %s" % (m0, m1), "put_bool")
        self.expr_op("ne " + mt.name, "%s != %s" % (m0, m1), "put_bool")
        self.expr_op("eq_bcast " + mt.name, "%s == %s" % (m0, self.conv(mt, "2")),
                     "put_bool")
        mc = "mc_%d" % self.block_id
        self.add("\t%s := %s" % (mc, m0))
        for cop, crhs in (("+=", m1), ("-=", m1), ("*=", m1), ("*=", "2")):
            self.stmt_op("compound %s %s" % (cop, mt.name),
                         "%s %s %s" % (mc, cop, crhs), put, mc)
        telem = self.rng.choice([x for x in ("f16", "f32", "f64") if x != elem])
        cmt = MT("matrix[%d, %d]%s" % (n, n, telem), n, n, telem)
        self.expr_op("convert " + mt.name + "->" + telem,
                     self.conv(cmt, m0), self.need_put_m(cmt))

    def rect_block(self):
        pairs = [("matrix[2, 3]f32", "matrix[3, 2]f32"),
                 ("matrix[3, 4]f32", "matrix[4, 2]f32")]
        aname, bname = self.rng.choice(pairs)
        a = next(x for x in RECT_MATS if x.name == aname)
        b = next(x for x in RECT_MATS if x.name == bname)
        self.block_id += 1
        r0, r1 = "r0_%d" % self.block_id, "r1_%d" % self.block_id
        rv, rv2, rv3 = ("rv_%d" % self.block_id, "rv2_%d" % self.block_id,
                        "rv3_%d" % self.block_id)
        self.add("\t// rectangular block %s x %s" % (a.name, b.name))
        self.matrix_init(r0, a)
        self.matrix_init(r1, b)
        res = MT("matrix[%d, %d]f32" % (a.rows, b.cols), a.rows, b.cols, "f32")
        self.expr_op("rect_mul", r0 + " * " + r1, self.need_put_m(res))
        if b.cols == a.rows:
            res2 = MT("matrix[%d, %d]f32" % (b.rows, a.cols), b.rows, a.cols, "f32")
            self.expr_op("rect_mul2", r1 + " * " + r0, self.need_put_m(res2))
        self.vector_init(rv, a.cols, "f32")
        # the reference types matrix[I, J] * [J]E as matrix[I, 1] when I != J
        vout = MT("matrix[%d, 1]f32" % a.rows, a.rows, 1, "f32")
        self.expr_op("rect_mul_vec", r0 + " * " + rv, self.need_put_m(vout))
        t = MT("matrix[%d, %d]f32" % (a.cols, a.rows), a.cols, a.rows, "f32")
        self.expr_op("rect_transpose", "linalg.transpose(%s)" % r0,
                     self.need_put_m(t))
        self.expr_op("rect_hadamard", "linalg.hadamard_product(%s, %s)" % (r0, r0),
                     self.need_put_m(a))
        self.vector_init(rv3, a.rows, "f32")
        self.expr_op("outer_product", "linalg.outer_product(%s, %s)" % (rv3, rv),
                     self.need_put_m(a))

    def quat_block(self, qname, elem):
        put = self.need_put_q(elem)
        eput = self.need_put_elem(elem)
        vput = self.need_put_v(3, elem)
        self.block_id += 1
        q0, q1, qv = ("q0_%d" % self.block_id, "q1_%d" % self.block_id,
                      "qv_%d" % self.block_id)
        self.add("\t// quaternion block %s" % qname)

        def qlit(real=None):
            vals = [self.rng.choice(CONST_POOL[elem]) for _ in range(3)]
            rv = real if real is not None else self.rng.choice(CONST_POOL[elem])
            return "quaternion(imag=%s, jmag=%s, kmag=%s, real=%s)" % (
                vals[0], vals[1], vals[2], rv)

        self.add("\t%s: %s = %s" % (q0, qname, qlit()))
        self.add("\t%s: %s = %s" % (q1, qname, qlit(real="1.5")))
        self.expr_op("q_add " + qname, q0 + " + " + q1, put)
        self.expr_op("q_sub " + qname, q0 + " - " + q1, put)
        self.expr_op("q_mul " + qname, q0 + " * " + q1, put)
        self.expr_op("q_div " + qname, q0 + " / " + q1, put)
        self.expr_op("q_neg " + qname, "-" + q0, put)
        self.expr_op("q_smul " + qname, q0 + " * " + self.scalar_lit(elem), put)
        self.expr_op("q_conj " + qname, "conj(%s)" % q0, put)
        self.expr_op("q_abs " + qname, "abs(%s)" % q0, eput)
        for f in ("real", "imag", "jmag", "kmag"):
            self.expr_op("q_%s %s" % (f, qname), "%s(%s)" % (f, q0), eput)
        self.expr_op("q_dot " + qname, "linalg.dot(%s, %s)" % (q0, q1), eput)
        self.expr_op("q_length " + qname, "linalg.length(%s)" % q0, eput)
        self.expr_op("q_normalize " + qname, "linalg.normalize(%s)" % q0, put)
        self.vector_init(qv, 3, elem)
        self.expr_op("q_rotate " + qname, "linalg.mul(%s, %s)" % (q0, qv), vput)
        self.expr_op("q_xyz " + qname, q0 + ".xyz", vput)
        self.expr_op("q_w " + qname, q0 + ".w", eput)
        other = self.rng.choice([e for _, e in QUATS if e != elem])
        oq = "quaternion%d" % (4 * ELEM[other]["bits"])
        self.expr_op("q_convert %s->%s" % (qname, oq), "%s(%s)" % (oq, q0),
                     self.need_put_q(other))
        self.expr_op("q_eq " + qname, "%s == %s" % (q0, q1), "put_bool")
        qc = "qc_%d" % self.block_id
        self.add("\t%s := %s" % (qc, q0))
        for cop in ("*=", "/=", "+=", "-="):
            self.stmt_op("q_compound %s %s" % (cop, qname),
                         "%s %s %s" % (qc, cop, q1), put, qc)

    def complex_block(self, cname, elem):
        put = self.need_put_c(elem)
        eput = self.need_put_elem(elem)
        self.block_id += 1
        c0, c1 = "c0_%d" % self.block_id, "c1_%d" % self.block_id
        self.add("\t// complex block %s" % cname)

        def clit():
            return "complex(%s, %s)" % (self.rng.choice(CONST_POOL[elem]),
                                       self.rng.choice(CONST_POOL[elem]))

        self.add("\t%s: %s = %s" % (c0, cname, clit()))
        self.add("\t%s: %s = complex(%s, 1.5)" % (
            c1, cname, self.rng.choice(CONST_POOL[elem])))
        self.expr_op("c_add " + cname, c0 + " + " + c1, put)
        self.expr_op("c_sub " + cname, c0 + " - " + c1, put)
        self.expr_op("c_mul " + cname, c0 + " * " + c1, put)
        self.expr_op("c_div " + cname, c0 + " / " + c1, put)
        self.expr_op("c_neg " + cname, "-" + c0, put)
        self.expr_op("c_smul " + cname, c0 + " * " + self.scalar_lit(elem), put)
        self.expr_op("c_smul_l " + cname, self.scalar_lit(elem) + " * " + c0, put)
        self.expr_op("c_conj " + cname, "conj(%s)" % c0, put)
        self.expr_op("c_abs " + cname, "abs(%s)" % c0, eput)
        self.expr_op("c_real " + cname, "real(%s)" % c0, eput)
        self.expr_op("c_imag " + cname, "imag(%s)" % c0, eput)
        other = self.rng.choice([e for _, e in COMPLEXES if e != elem])
        oc = "complex%d" % (2 * ELEM[other]["bits"])
        self.expr_op("c_convert %s->%s" % (cname, oc), "%s(%s)" % (oc, c0),
                     self.need_put_c(other))
        self.expr_op("c_eq " + cname, "%s == %s" % (c0, c1), "put_bool")
        cc = "cc_%d" % self.block_id
        self.add("\t%s := %s" % (cc, c0))
        for cop in ("*=", "/=", "+=", "-="):
            self.stmt_op("c_compound %s %s" % (cop, cname),
                         "%s %s %s" % (cc, cop, c1), put, cc)

    def vector_block(self):
        n = self.rng.choice([2, 3, 4])
        elem = self.rng.choice(["f32", "f32", "f32", "f16", "f64"])
        put = self.need_put_v(n, elem)
        eput = self.need_put_elem(elem)
        self.block_id += 1
        u0, u1 = "u0_%d" % self.block_id, "u1_%d" % self.block_id
        self.add("\t// vector block [%d]%s" % (n, elem))
        self.vector_init(u0, n, elem)
        self.vector_init(u1, n, elem)
        self.expr_op("v_add", u0 + " + " + u1, put)
        self.expr_op("v_sub", u0 + " - " + u1, put)
        self.expr_op("v_smul", u0 + " * " + self.scalar_lit(elem), put)
        self.expr_op("v_neg", "-" + u0, put)
        self.expr_op("v_dot", "linalg.dot(%s, %s)" % (u0, u1), eput)
        self.expr_op("v_length", "linalg.length(%s)" % u0, eput)
        self.expr_op("v_normalize", "linalg.normalize(%s)" % u0, put)
        if n == 3:
            self.expr_op("v_cross", "linalg.cross(%s, %s)" % (u0, u1), put)
        self.expr_op("v_eq", "%s == %s" % (u0, u1), "put_bool")
        vc = "vc_%d" % self.block_id
        self.add("\t%s := %s" % (vc, u0))
        self.stmt_op("v_compound", "%s *= 2" % vc, put, vc)
        self.expr_op("v_outer", "linalg.outer_product(%s, %s)" % (u0, u1),
                     self.need_put_m(MT("matrix[%d, %d]%s" % (n, n, elem),
                                        n, n, elem)))

    # -- file-scope constants --

    def const_section(self):
        r = self.rng

        def const(line):
            self.consts.append("\t// op")
            self.consts.append(line)

        mt = r.choice(SQUARE_MATS)
        elems = ", ".join(r.choice(CONST_POOL[mt.elem])
                          for _ in range(mt.rows * mt.cols))
        const("K_M0 :: %s{%s}" % (mt.name, elems))
        const("K_M1 :: %s" % self.conv(mt, r.choice(CONST_POOL[mt.elem])))
        const("K_S :: 1.0/3.0")
        const("K_M6 :: %s" % self.conv(mt, "K_S"))
        # print them
        put = self.need_put_m(mt)
        for k in (0, 1, 6):
            self.expr_direct("const K_M%d" % k, "K_M%d" % k, put)

        qelem = r.choice(["f32", "f64"])
        qname = "quaternion%d" % (4 * ELEM[qelem]["bits"])
        qput = self.need_put_q(qelem)
        const("K_Q0 :: 1+2i+3j+4k")
        const("K_Q1 :: K_Q0 * K_Q0")
        const("K_Q2 :: quaternion(imag=0.5, jmag=-1, kmag=2, real=0.25)")
        const("K_Q3 :: %s(K_Q0)" % qname)
        self.expr_direct("const K_Q0", "K_Q0", qput)
        self.expr_direct("const K_Q1", "K_Q1", qput)
        self.expr_direct("const K_Q2", "K_Q2", qput)
        self.expr_direct("const K_Q3", "K_Q3", qput)

        celem = r.choice(["f32", "f64"])
        cname = "complex%d" % (2 * ELEM[celem]["bits"])
        cput = self.need_put_c(celem)
        const("K_C0 :: 1.5+2.5i")
        const("K_C1 :: K_C0 * K_C0")
        const("K_C2 :: %s(1.5+2.5i)" % cname)
        const("K_C3 :: conj(K_C0)")
        self.expr_direct("const K_C0", "K_C0", cput)
        self.expr_direct("const K_C1", "K_C1", cput)
        self.expr_direct("const K_C2", "K_C2", cput)
        self.expr_direct("const K_C3", "K_C3", cput)

        const("K_V0 :: [3]f32{1, 2, 3}")
        self.expr_direct("const K_V0", "K_V0", self.need_put_v(3, "f32"))

        # a constant folded into a runtime expression
        self.expr_op("const_plus_runtime",
                     "transmute(%s)([%d]%s{%s}) + K_M0" % (
                         mt.name, mt.rows * mt.cols, ELEM[mt.elem]["int"],
                         ", ".join(hex(self.float_bits(mt.elem))
                                   for _ in range(mt.rows * mt.cols))),
                     put)

    # -- assembly --

    def gen(self):
        self.const_section()
        chosen = []
        available = list(SQUARE_MATS)
        for _ in range(3):
            mt = self.rng.choice(available)
            available.remove(mt)
            chosen.append(mt)
        for mt in chosen:
            self.matrix_block(mt)
        self.rect_block()
        qs = list(QUATS)
        for _ in range(self.rng.choice([1, 2])):
            q = self.rng.choice(qs)
            qs.remove(q)
            self.quat_block(*q)
        cs = list(COMPLEXES)
        for _ in range(self.rng.choice([1, 2])):
            c = self.rng.choice(cs)
            cs.remove(c)
            self.complex_block(*c)
        self.vector_block()

        parts = [PRELUDE]
        if self.consts:
            parts.append("\n".join(self.consts))
        if self.helpers:
            parts.append("\n\n".join(self.helpers.values()))
        parts.append("main :: proc() {\n" + "\n".join(self.body) + "\n}")
        return "\n\n".join(parts) + "\n"


def gen_program(seed):
    return Gen(seed).gen()


# -- differential harness ---------------------------------------------------

def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return (p.returncode, p.stdout.decode("utf-8", "replace"),
                p.stderr.decode("utf-8", "replace"))
    except subprocess.TimeoutExpired:
        return ("timeout", "", "")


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
    code, stdout, stderr = run_cmd(
        [oracle, "build", src, "-file", "-out:" + out], build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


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


def same_output(a, b):
    """Two results agree when exit codes match and, unless both crashed with
    the same nonzero code, stdout matches."""
    if a[0] != b[0]:
        return False
    if a[0] != 0:
        return True
    return a[1] == b[1]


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
    o = None
    if opts.oracle:
        out = os.path.join(workdir, "seed_%d_oracle" % seed)
        o = oracle_build_run(opts.oracle, src, out, env,
                             opts.build_timeout, opts.run_timeout)
    d, s = res["direct"], res["ssa"]
    if same_output(d, s) and (o is None or same_output(d, o)):
        if d[0] == "build-fail":
            return (seed, {"invalid": True}, res, o)
        if d[0] == "timeout":
            return (seed, {"timeout": True}, res, o)
        return (seed, None, res, o)
    return (seed, {"direct": d, "ssa": s, "oracle": o}, res, o)


def write_outputs(seed, res, o, keep):
    for name, out in (("direct", res["direct"]), ("ssa", res["ssa"]),
                      ("oracle", o)):
        if out is not None:
            with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)),
                      "w") as f:
                f.write(str(out[1]))
            with open(os.path.join(keep, "seed_%d.%s.err" % (seed, name)),
                      "w") as f:
                f.write(out[2])


def report_divergence(seed, detail, res, o, keep):
    d, s = res["direct"], res["ssa"]
    print("seed %d: DIVERGE" % seed)
    if d[0] == "build-fail" or s[0] == "build-fail":
        for name, out in (("direct", d), ("ssa", s)):
            if out[0] == "build-fail":
                print("  %s build failed: %s" % (name, out[2].strip()[-800:]))
    elif d[0] != s[0]:
        print("  exit codes direct=%r ssa=%r" % (d[0], s[0]))
    elif d[0] == 0:
        diff = first_diff_lines(d[1], s[1])
        if diff:
            print("  first stdout diff at line %d:\n    direct: %s\n    ssa:    %s"
                  % diff)
        else:
            print("  stderr differs: direct=%r ssa=%r" % (d[2][-300:], s[2][-300:]))
    elif d[0] == s[0]:
        print("  both exited %r but stdout differs" % (d[0],))
    if o is not None:
        if o[0] == "build-fail":
            print("  oracle: build failed (odinc accepts, oracle rejects)")
        elif d[0] == "build-fail" or s[0] == "build-fail":
            print("  oracle: builds and runs (odinc rejects a valid program)")
        else:
            for name, out in (("direct", d), ("ssa", s)):
                if out[0] == "build-fail":
                    print("  oracle: %s build failed" % name)
                elif same_output(out, o):
                    print("  oracle: %s matches the oracle" % name)
                else:
                    diff = first_diff_lines(out[1], o[1])
                    if diff:
                        print("  oracle: %s differs at line %d:\n    %s: %s\n"
                              "    oracle: %s" % (name, diff[0], name, diff[1],
                                                 diff[2]))
                    else:
                        print("  oracle: %s exit %r vs oracle %r" % (
                            name, out[0], o[0]))
    write_outputs(seed, res, o, keep)
    print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(
        prefix="math_diff_", dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, detail, res, o = fut.result()
            done += 1
            if detail is None:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad += 1
            if detail.get("invalid"):
                print("seed %d: INVALID  all compilers failed to build: %r" % (
                    seed, res["direct"][2][-500:]))
                print("  program kept at %s" % os.path.join(keep,
                                                            "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                print("seed %d: TIMEOUT" % seed)
                print("  program kept at %s" % os.path.join(keep,
                                                            "seed_%d.odin" % seed))
                continue
            report_divergence(seed, detail, res, o, keep)
    print("%d seeds run from %d: %d clean, %d diverged (work dir %s)" % (
        done, opts.sweep, done - bad, bad, keep))
    return 1 if bad else 0


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    # Blocks are the line runs starting at a `// op` marker (self-contained
    # constants or statements); the rest is a fixed skeleton.
    starts = [i for i, l in enumerate(lines) if l.strip() == "// op"]
    workdir = tempfile.mkdtemp(prefix="math_min_",
                              dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root

    oracle = opts.oracle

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
        if oracle:
            # Minimize against the oracle: any odinc/oracle disagreement
            # (stdout or exit code) counts, whichever backend is involved.
            o = oracle_build_run(oracle, path, os.path.join(workdir, "min_oracle"),
                                 env, opts.build_timeout, opts.run_timeout)
            if o[0] == "build-fail":
                return False
            okey = (o[0], o[1] if o[0] == 0 else "")
            for out in (d, s):
                if out[0] == "build-fail":
                    return True
                if (out[0], out[1] if out[0] == 0 else "") != okey:
                    return True
            return False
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
        # skeleton = all non-block lines, in order; blocks reinserted in order
        fixed = []
        pos = 0
        for (a, b) in blocks:
            fixed.extend(lines[pos:a])
            pos = b
        fixed.extend(lines[pos:])
        # rebuild: walk the original order, inserting only kept blocks
        def rebuild(kept):
            out = []
            fixed_idx = 0
            for i, (a, b) in enumerate(blocks):
                # fixed lines before block i start at fixed_idx
                n_before = a - (blocks[i - 1][1] if i else 0)
                out.extend(fixed[fixed_idx:fixed_idx + n_before])
                fixed_idx += n_before
                if i in kept:
                    out.extend(lines[a:b])
            out.extend(fixed[fixed_idx:])
            return "\n".join(out)

        kept = set(range(len(blocks)))
        chunk = max(1, len(blocks) // 2)
        while chunk >= 1:
            i = 0
            removed = False
            while i < len(blocks):
                trial = kept - set(range(i, min(i + chunk, len(blocks))))
                if trial != kept and trial and diverges(rebuild(trial)):
                    kept = trial
                    removed = True
                else:
                    i += chunk
            if not removed:
                chunk //= 2
        final = rebuild(kept)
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
    print("minimized program written to %s (%d lines)" % (
        out, final.count("\n") + 1))
    return 0


def main(argv):
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, help="print the program for this seed")
    ap.add_argument("--out", help="write the generated program here instead of stdout")
    ap.add_argument("--sweep", type=int, help="first seed of a differential sweep")
    ap.add_argument("--count", type=int, default=20,
                    help="number of seeds to sweep (default 20)")
    ap.add_argument("--minimize", help="ddmin a diverging program file")
    ap.add_argument("--odinc", default=os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle",
                    help="official odin binary used for the third leg "
                         "(default: $ODIN_ROOT/odin if it exists)")
    ap.add_argument("--keep", help="directory for generated programs of a sweep")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--build-timeout", type=float, default=120)
    ap.add_argument("--run-timeout", type=float, default=30)
    ap.add_argument("--verbose", action="store_true")
    opts = ap.parse_args(argv)
    if opts.oracle is None and opts.odin_root:
        cand = os.path.join(opts.odin_root, "odin")
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            opts.oracle = cand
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
