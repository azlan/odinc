#!/usr/bin/env python3
"""Deterministic compile-time constant-expression differential generator.

Every seed produces a self-contained Odin program whose printed values are
decided at compile time by constant expressions: mixed-width/sign integer
arithmetic, shifts, bit operations, conversions, comparisons, float/f16/f32/
f64 arithmetic and conversions, complex/quaternion constants, bit-set and
enum constants, `when` groups keyed on constants, array lengths inferred from
constants, `#assert` on constants, constant string operations and matrix
constants.  A local splitmix64 PRNG makes the program for a seed exactly
reproducible (no dependence on Python's random module).

The generator only emits shapes the official compiler accepts (each shape is
range-checked in Python before it is written: typed constant arithmetic that
overflows is a compile error in Odin, so operands are constructed to fit).
The differential sweep builds each program with odinc's direct and SSA
backends and with the official compiler, then compares exit code and stdout
of all three; any difference is a bug, classified as VALUE (odinc computes a
different value), REJECT (odinc refuses a program the oracle accepts),
BACKEND (direct and SSA disagree) or INVALID (the oracle refuses the program,
i.e. a generator bug - never counted clean).

usage:
  tools/const_diff_gen.py --seed 7                  # print the program
  tools/const_diff_gen.py --sweep 0 --count 200 --jobs 2 \
      --oracle /home/server/code/Odin/odin           # differential sweep
  tools/const_diff_gen.py --minimize prog.odin       # ddmin a divergence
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

    def chance(self, num, den):
        return self.range(den) < num


# -- integer types ----------------------------------------------------------

class IT:
    __slots__ = ("name", "bits", "signed")

    def __init__(self, name, bits, signed):
        self.name = name
        self.bits = bits
        self.signed = signed

    def __repr__(self):
        return self.name


INT_TYPES = [IT(n, b, s) for (n, b, s) in [
    ("u8", 8, False), ("i8", 8, True), ("u16", 16, False), ("i16", 16, True),
    ("u32", 32, False), ("i32", 32, True), ("u64", 64, False), ("i64", 64, True),
    ("u128", 128, False), ("i128", 128, True)]]
NARROW_TYPES = [t for t in INT_TYPES if t.bits <= 64]
BY_NAME = {t.name: t for t in INT_TYPES}
U8, I8, U16, I16, U32, I32, U64, I64, U128, I128 = INT_TYPES


class FT:
    __slots__ = ("name", "bits", "ucast")

    def __init__(self, name, bits, ucast):
        self.name = name
        self.bits = bits
        self.ucast = ucast

    def __repr__(self):
        return self.name


F16, F32, F64 = FT("f16", 16, "u16"), FT("f32", 32, "u32"), FT("f64", 64, "u64")


def fmask(t):
    return (1 << t.bits) - 1


def fits(t, v):
    if t.signed:
        return -(1 << (t.bits - 1)) <= v < (1 << (t.bits - 1))
    return 0 <= v <= fmask(t)


def wrap(t, v):
    p = v & fmask(t)
    if t.signed and p >> (t.bits - 1):
        return p - (1 << t.bits)
    return p


def vmin(t):
    return -(1 << (t.bits - 1)) if t.signed else 0


def vmax(t):
    return (1 << (t.bits - 1)) - 1 if t.signed else fmask(t)


def ilit(t, v):
    """A literal for value v of type t (v must be in range)."""
    v = wrap(t, v)
    if t.signed:
        return str(v)
    return hex(v) if v > 9 else str(v)


def uv(v):
    return hex(v) if v > 9 else str(v)


# fixed type declarations every program carries
HEADER_TYPES = [
    "E8 :: enum u8 { ea, eb = 7, ec }",
    "E16 :: enum i16 { xa = -3, xb, xc = 10 }",
    "BS16 :: bit_set[0..<16]",
    "BSE :: bit_set[E8]",
    "S0 :: struct { a: u8, b: u32, c: u16 }",
    "M22 :: distinct matrix[2,2]f32",
    "M44 :: distinct matrix[4,4]f32",
    "DA :: distinct u16",
    "DB :: distinct i8",
]
E8_MEMBERS = [("ea", 0), ("eb", 7), ("ec", 8)]
E16_MEMBERS = [("xa", -3), ("xb", -2), ("xc", 10)]


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.decl_blocks = []   # (unit id, [lines])
        self.print_blocks = []  # (unit id, [lines])
        self.uid = 0
        self.consts = []        # (name, kind, type, value) usable by later units
        self.tmp = 0

    # -- emission helpers ---------------------------------------------------
    def new_unit(self):
        uid = "U%03d" % self.uid
        self.uid += 1
        return uid

    def commit(self, uid, decls, prints):
        self.decl_blocks.append((uid, ["// unit " + uid] + decls))
        self.print_blocks.append((uid, ["// print " + uid] + prints))

    def cname(self, uid):
        return "C_" + uid[1:]

    def wname(self, uid):
        return "W_" + uid[1:]

    def local(self, uid, suffix=""):
        return "p" + uid[1:] + suffix

    def tag(self, name, suffix=""):
        return name + suffix

    # -- integer values -----------------------------------------------------
    def rv(self, t):
        r = self.rng
        pool = [0, 1, 2, 3, 7, 0x0F, 0x55, 0xAA, fmask(t), fmask(t) >> 1,
                1 << (t.bits - 1), (1 << (t.bits - 1)) - 1]
        pool = [wrap(t, p) for p in pool]
        if r.chance(2, 3):
            if t.bits <= 64:
                return wrap(t, r.next_u64())
            return wrap(t, r.next_u128())
        return r.choice(pool)

    def ilit(self, t, v):
        return "%s(%s)" % (t.name, ilit(t, v))

    def apply(self, t, a, b, op):
        if op == "+":
            v = a + b
        elif op == "-":
            v = a - b
        elif op == "*":
            v = a * b
        elif op in ("/", "%"):
            if b == 0:
                return None
            if t.signed and a == vmin(t) and b == -1:
                return None
            q = abs(a) // abs(b)
            if (a < 0) != (b < 0):
                q = -q
            v = q if op == "/" else a - q * b
        elif op == "&":
            v = wrap(t, (a & fmask(t)) & (b & fmask(t)))
        elif op == "|":
            v = wrap(t, (a & fmask(t)) | (b & fmask(t)))
        elif op == "~":
            v = wrap(t, (a & fmask(t)) ^ (b & fmask(t)))
        elif op == "&~":
            v = wrap(t, (a & fmask(t)) & ~(b & fmask(t)))
        elif op == "<<":
            if b < 0 or b >= t.bits:
                return None
            v = a * (1 << b)
        elif op == ">>":
            if b < 0 or b >= t.bits:
                return None
            v = a >> b
        else:
            raise ValueError(op)
        if not fits(t, v):
            return None
        return v

    def bin(self, t, a, b, op):
        """a, b: (src, value). Returns (src, value) or None."""
        v = self.apply(t, a[1], b[1], op)
        if v is None:
            return None
        return ("(%s %s %s)" % (a[0], op, b[0]), v)

    # -- printing -----------------------------------------------------------
    def p_int(self, name, t):
        loc = self.local(name)
        lines = ["\t%s := %s" % (loc, name)]
        if t.bits == 128:
            lines.append('\tfmt.printf("%s %%v %%016x%%016x\\n", %s, u64(u128(%s) >> 64), u64(u128(%s)))'
                         % (self.tag(name), loc, loc, loc))
        else:
            lines.append('\tfmt.printf("%s %%d %%016x\\n", %s, u64(%s))'
                         % (self.tag(name), loc, loc))
        return lines

    def p_bool(self, name):
        return ['\tfmt.printf("%s %%v\\n", %s)' % (self.tag(name), name)]

    def p_float(self, name, ft):
        loc = self.local(name)
        return ["\t%s := %s" % (loc, name),
                '\tfmt.printf("%s %%v %%0%dx\\n", %s, transmute(%s)(%s))'
                % (self.tag(name), ft.bits // 4, loc, ft.ucast, loc)]

    def p_string(self, name):
        return ['\tfmt.printf("%s %%s %%d\\n", %s, len(%s))'
                % (self.tag(name), name, name)]

    def p_enum(self, name):
        loc = self.local(name)
        return ["\t%s := %s" % (loc, name),
                '\tfmt.printf("%s %%v %%d\\n", %s, int(%s))'
                % (self.tag(name), loc, loc)]

    def p_bitset(self, name, backing):
        loc = self.local(name)
        if backing is None:
            return ["\t%s := %s" % (loc, name),
                    '\tfmt.printf("%s %%v %%d\\n", %s, card(%s))'
                    % (self.tag(name), loc, loc)]
        return ["\t%s := %s" % (loc, name),
                '\tfmt.printf("%s %%v %%016x %%d\\n", %s, u64(transmute(%s)(%s)), card(%s))'
                % (self.tag(name), loc, backing, loc, loc)]

    def p_array(self, name, elem):
        loc = self.local(name)
        lines = ["\t%s := %s" % (loc, name),
                 '\tfmt.printf("%s %%v\\n", %s)' % (self.tag(name), loc)]
        if isinstance(elem, FT):
            lines.append('\tfor e, i in %s { fmt.printf("%s.[%%d] %%0%dx\\n", i, transmute(%s)(e)) }'
                         % (loc, self.tag(name), elem.bits // 4, elem.ucast))
        elif isinstance(elem, IT) and elem.bits == 128:
            lines.append('\tfor e, i in %s { fmt.printf("%s.[%%d] %%016x%%016x\\n", i, u64(u128(e) >> 64), u64(u128(e))) }'
                         % (loc, self.tag(name)))
        else:
            lines.append('\tfor e, i in %s { fmt.printf("%s.[%%d] %%016x\\n", i, u64(e)) }'
                         % (loc, self.tag(name)))
        return lines

    def p_matrix(self, name, rows, cols):
        loc = self.local(name)
        lines = ["\t%s := %s" % (loc, name),
                 '\tfmt.printf("%s %%v\\n", %s)' % (self.tag(name), loc)]
        lines.append('\tfor r in 0..<%d { for c in 0..<%d { fmt.printf("%s.[%%d.%%d] %%08x\\n", r, c, transmute(u32)(%s[r,c])) } }'
                     % (rows, cols, self.tag(name), loc))
        return lines

    def p_complex(self, name, bits):
        loc = self.local(name)
        ucast = "u32" if bits == 64 else "u64"
        fcast = "f32" if bits == 64 else "f64"
        width = bits // 2 // 4
        return ["\t%s := %s" % (loc, name),
                '\tfmt.printf("%s %%v %%0%dx %%0%dx\\n", %s, transmute(%s)(%s(real(%s))), transmute(%s)(%s(imag(%s))))'
                % (self.tag(name), width, width, loc, ucast, fcast, loc, ucast, fcast, loc)]

    def p_quat(self, name):
        loc = self.local(name)
        return ["\t%s := %s" % (loc, name),
                '\tfmt.printf("%s %%v %%08x %%08x %%08x %%08x\\n", %s, transmute(u32)(%s.x), transmute(u32)(%s.y), transmute(u32)(%s.z), transmute(u32)(%s.w))'
                % (self.tag(name), loc, loc, loc, loc, loc)]

    # -- program ------------------------------------------------------------
    def gen(self):
        lines = ["// generated by tools/const_diff_gen.py --seed %d" % self.seed,
                 "package main",
                 "",
                 'import "core:fmt"',
                 ""]
        lines.extend(HEADER_TYPES)
        lines.append("")
        for _ in range(20 + self.rng.range(15)):
            self.gen_unit()
        lines.append("// -- consts --")
        for _, block in self.decl_blocks:
            lines.extend(block)
        lines.append("")
        lines.append("// -- main --")
        lines.append("main :: proc() {")
        for _, block in self.print_blocks:
            lines.extend(block)
        lines.append('\tfmt.printf("END\\n")')
        lines.append("}")
        return "\n".join(lines) + "\n"

    def gen_unit(self):
        r = self.rng
        kinds = [
            (self.u_int_same, 10),
            (self.u_int_untyped, 7),
            (self.u_int_mixed, 8),
            (self.u_int_narrow, 6),
            (self.u_int_shift, 8),
            (self.u_int_bitops, 6),
            (self.u_int_div, 5),
            (self.u_int_cmp, 5),
            (self.u_int128, 6),
            (self.u_untyped_big, 4),
            (self.u_float_arith, 8),
            (self.u_float_cast, 6),
            (self.u_float_builtin, 3),
            (self.u_complex, 4),
            (self.u_quat, 3),
            (self.u_bitset, 6),
            (self.u_enum, 5),
            (self.u_string, 5),
            (self.u_array, 5),
            (self.u_when, 6),
            (self.u_assert, 5),
            (self.u_matrix, 4),
            (self.u_builtins, 4),
            (self.u_sizeof, 3),
            (self.u_distinct, 4),
            (self.u_bool, 3),
            (self.u_global_init, 4),
        ]
        total = sum(w for _, w in kinds)
        pick = r.range(total)
        for fn, w in kinds:
            if pick < w:
                fn()
                return
            pick -= w

    # -- integer units ------------------------------------------------------
    def u_int_same(self):
        r = self.rng
        t = r.choice(INT_TYPES)
        v = self.rv(t)
        src = self.ilit(t, v)
        for _ in range(1 + r.range(3)):
            op = r.choice(["+", "-", "*", "/", "%", "&", "|", "~", "&~", "<<", ">>"])
            if op in ("<<", ">>"):
                k = r.range(t.bits)
                res = self.bin(t, (src, v), (str(k), k), op)
            else:
                b = self.rv(t)
                res = self.bin(t, (src, v), (self.ilit(t, b), b), op)
            if res is not None:
                src, v = res
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, src)], self.p_int(name, t))
        self.consts.append((name, "int", t, v))

    def u_int_untyped(self):
        r = self.rng
        t = r.choice(INT_TYPES)
        a = self.rv(t)
        op = r.choice(["+", "-", "*", "&", "|", "~", ">>", "<", ">", "==", "!="])
        if op in ("<", ">", "==", "!="):
            # untyped operand must be representable in t
            b = r.range(1 + min(vmax(t), 1000))
            uid = self.new_unit()
            name = self.cname(uid)
            self.commit(uid, ["%s :: %s %s %s" % (name, self.ilit(t, a), op, uv(b))],
                        self.p_bool(name))
            return
        b = r.range(64)
        if op == ">>":
            k = r.range(t.bits)
            res = self.bin(t, (self.ilit(t, a), a), (str(k), k), ">>")
        else:
            res = self.bin(t, (self.ilit(t, a), a), (uv(b), b), op)
        if res is None:
            return self.u_int_same()
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, res[0])], self.p_int(name, t))
        self.consts.append((name, "int", t, res[1]))

    def u_int_mixed(self):
        r = self.rng
        t1, t2 = r.choice(INT_TYPES), r.choice(INT_TYPES)
        a, b = self.rv(t1), self.rv(t2)
        # widen both to a type that can hold each value (widening is always
        # legal for same-signedness, and unsigned -> wider signed)
        wide = r.choice([t for t in INT_TYPES if t.bits >= max(t1.bits, t2.bits)])
        if not fits(wide, a) or not fits(wide, b):
            return self.u_int_same()
        op = r.choice(["+", "-", "*", "&", "|", "~"])
        v = self.apply(wide, a, b, op)
        if v is None:
            return self.u_int_same()
        expr = "(%s(%s) %s %s(%s))" % (wide.name, self.ilit(t1, a), op, wide.name, self.ilit(t2, b))
        uid = self.new_unit()
        name = self.cname(uid)
        # print the wide result, then optionally a mask-narrowed version
        decls = ["%s :: %s" % (name, expr)]
        prints = self.p_int(name, wide)
        # narrow through a mask into a smaller type
        small = r.choice([t for t in INT_TYPES if t.bits < wide.bits]) if wide.bits > 8 else None
        if small is not None and r.chance(1, 2):
            m = fmask(small)
            nm = name + "n"
            if small.signed:
                decls.append("%sn :: %s((i128(%s(%s) & %s) - %s))"
                             % (name, small.name, wide.name, name, uv(m),
                                uv(1 << (small.bits - 1))))
            else:
                decls.append("%sn :: %s(%s(%s) & %s)" % (name, small.name, wide.name, name, uv(m)))
            prints += self.p_int(nm, small)
        self.commit(uid, decls, prints)

    def u_int_narrow(self):
        r = self.rng
        big = r.choice([t for t in INT_TYPES if t.bits >= 32])
        small = r.choice([t for t in INT_TYPES if t.bits <= big.bits // 2])
        v = self.rv(big)
        m = fmask(small)
        if small.signed:
            # mask, then shift down into the signed range in a wide signed type
            expr = "%s((i128(%s(%s) & %s) - %s))" % (
                small.name, big.name, self.ilit(big, v), uv(m), uv(1 << (small.bits - 1)))
        else:
            expr = "%s(%s(%s) & %s)" % (small.name, big.name, self.ilit(big, v), uv(m))
        uid = self.new_unit()
        name = self.cname(uid)
        decls = ["%s :: %s" % (name, expr)]
        prints = self.p_int(name, small)
        if small.signed and r.chance(1, 2):
            # signed narrowing by a modulo instead of a mask
            nm = name + "m"
            decls.append("%sm :: %s((%s(%s) %% %d))" % (name, small.name, big.name,
                                                       self.ilit(big, v), 1 << (small.bits - 1)))
            prints += self.p_int(nm, small)
        self.commit(uid, decls, prints)

    def u_int_shift(self):
        r = self.rng
        t = r.choice(INT_TYPES)
        v = self.rv(t)
        k = r.range(t.bits)
        if r.chance(1, 3):
            # shift count is itself a constant expression of another type
            ct = r.choice([c for c in NARROW_TYPES if not c.signed])
            kexpr = "(%s(%s) + %s(0))" % (ct.name, ilit(ct, k), ct.name)
        else:
            kexpr = str(k)
        op = ">>" if r.chance(1, 2) else "<<"
        res = self.bin(t, (self.ilit(t, v), v), (kexpr, k), op)
        if res is None:
            res = self.bin(t, (self.ilit(t, v), v), (str(k), k), ">>")
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, res[0])], self.p_int(name, t))
        self.consts.append((name, "int", t, res[1]))

    def u_int_bitops(self):
        r = self.rng
        t = r.choice(INT_TYPES)
        a, b = self.rv(t), self.rv(t)
        op = r.choice(["&", "|", "~", "&~"])
        v = self.apply(t, a, b, op)
        expr = "(%s %s %s)" % (self.ilit(t, a), op, self.ilit(t, b))
        if r.chance(1, 2):
            v = wrap(t, ~(v & fmask(t)))
            expr = "~%s" % expr
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, expr)], self.p_int(name, t))
        self.consts.append((name, "int", t, v))

    def u_int_div(self):
        r = self.rng
        t = r.choice(INT_TYPES)
        a = self.rv(t)
        b = self.rv(t)
        if b == 0:
            b = 1
        op = r.choice(["/", "%"])
        v = self.apply(t, a, b, op)
        if v is None:
            return self.u_int_same()
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s %s %s" % (name, self.ilit(t, a), op, self.ilit(t, b))],
                    self.p_int(name, t))
        self.consts.append((name, "int", t, v))

    def u_int_cmp(self):
        r = self.rng
        t = r.choice(INT_TYPES)
        a, b = self.rv(t), self.rv(t)
        op = r.choice(["<", "<=", ">", ">=", "==", "!="])
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s %s %s" % (name, self.ilit(t, a), op, self.ilit(t, b))],
                    self.p_bool(name))

    def u_int128(self):
        r = self.rng
        t = r.choice([U128, I128])
        v = self.rv(t)
        src = self.ilit(t, v)
        for _ in range(1 + r.range(2)):
            op = r.choice(["+", "-", "&", "|", "~", ">>", "<<", "*", "/"])
            if op in ("<<", ">>"):
                k = r.range(t.bits)
                res = self.bin(t, (src, v), (str(k), k), op)
            elif op == "/":
                b = r.choice([1, 3, 7, 0xFFFFFFFF, 1 << 64])
                res = self.bin(t, (src, v), (self.ilit(t, b), b), op)
            else:
                b = self.rv(t)
                res = self.bin(t, (src, v), (self.ilit(t, b), b), op)
            if res is not None:
                src, v = res
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, src)], self.p_int(name, t))
        self.consts.append((name, "int", t, v))

    def u_untyped_big(self):
        r = self.rng
        shape = r.range(4)
        if shape == 0:
            # exact within 128 bits: beyond that the constant representation
            # is documented to keep only low bits + a float magnitude
            k = 1 + r.range(126)
            uid = self.new_unit()
            name = self.cname(uid)
            self.commit(uid, ["%s :: u128(1 << %d)" % (name, k)], self.p_int(name, U128))
        elif shape == 1:
            a = r.next_u64() & 0xFFFFFFFF
            b = r.next_u64() & ((1 << 60) - 1)
            expr = "((1 << 64) + %s) * %s" % (uv(a), uv(b))
            uid = self.new_unit()
            name = self.cname(uid)
            self.commit(uid, ["%s :: u128(%s)" % (name, expr)], self.p_int(name, U128))
        elif shape == 2:
            # stay below 2^127: above it the 128-bit representation reads the
            # value as negative while the oracle keeps it positive (documented
            # limitation in docs/const_diff.md)
            a = r.next_u128() & ((1 << 127) - 1)
            k = r.choice([0, 1, 63, 64, 65, 127])
            uid = self.new_unit()
            name = self.cname(uid)
            self.commit(uid, ["%s :: u128(%s >> %d)" % (name, uv(a), k)],
                        self.p_int(name, U128))
        else:
            a = r.next_u64() & 0xFFFFFFFF
            b = r.next_u64() & ((1 << 60) - 1)
            expr = "((1 << 64) + %s) * %s" % (uv(a), uv(b))
            exact = ((1 << 64) + a) * b
            uid = self.new_unit()
            name = self.cname(uid)
            self.commit(uid, ["%s :: %s == %s" % (name, expr, uv(exact))], self.p_bool(name))

    # -- float units --------------------------------------------------------
    def flit(self, ft, mode="cast"):
        """A float literal.  `cast` values may sit at the type's extremes (for
        single conversions); `arith` values are small enough that + - * never
        overflow the type, so arithmetic shapes stay valid."""
        r = self.rng
        if ft is F16:
            cast = ["65504.0", "0.0001", "2049.0", "0.1"]
            arith = ["0.1", "0.5", "1.5", "2.25", "100.5", "3.140625", "-1.5",
                     "-0.25", "0.0625"]
        elif ft is F32:
            cast = ["1.0e38", "1.1754944e-38", "3.4028234e38", "1.0e-40",
                    "16777217.0", "123456789.0", "0.33333334"]
            arith = ["0.1", "0.2", "0.3", "1.0", "16777216.0", "16777217.0",
                     "-2.5", "1234.5", "0.33333334"]
        else:
            cast = ["1.0e308", "5.0e-324", "2.2250738585072014e-308", "1.0e-300",
                    "9007199254740993.0", "123456789012345678.0"]
            arith = ["0.1", "0.2", "1.0", "9007199254740993.0", "-1.5",
                     "12345.6789", "0.3333333333333333"]
        pool = arith if mode == "arith" else cast + arith
        return "%s(%s)" % (ft.name, r.choice(pool))

    def u_float_arith(self):
        r = self.rng
        ft = r.choice([F16, F32, F64])
        a = self.flit(ft, "arith")
        b = self.flit(ft, "arith")
        op = r.choice(["+", "-", "*", "/"])
        if op == "/":
            b = "%s(2.0)" % ft.name
        expr = "(%s %s %s)" % (a, op, b)
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, expr)], self.p_float(name, ft))
        if r.chance(1, 3):
            # a mixed-precision chain: both operands are converted to the
            # result precision before the operation (Odin has no implicit
            # float promotion)
            ft2 = F16 if ft is F16 else r.choice([F16, F32, F64])
            a2 = self.flit(ft2, "arith")
            expr2 = "%s(%s %s %s(%s))" % (ft.name, a, r.choice(["+", "*", "-"]),
                                         ft.name, a2)
            nm = name + "x"
            self.commit(self.new_unit(), ["%s :: %s" % (nm, expr2)], self.p_float(nm, ft))

    def u_float_cast(self):
        r = self.rng
        shape = r.range(3)
        uid = self.new_unit()
        name = self.cname(uid)
        if shape == 0:
            dst = r.choice([F16, F32, F64])
            src = F16 if dst is F16 else r.choice([F16, F32, F64])
            self.commit(uid, ["%s :: %s(%s)" % (name, dst.name, self.flit(src, "arith"))],
                        self.p_float(name, dst))
        elif shape == 1:
            # int -> float
            dst = r.choice([F16, F32, F64])
            it = r.choice([t for t in INT_TYPES if t.bits <= 64] if dst is F16 else INT_TYPES)
            v = self.rv(it)
            if dst is F16 and abs(v) > 65504:
                v = wrap(it, v % 60000)
            if dst is F32 and it.bits == 128:
                v = wrap(it, v % (1 << 100))
            self.commit(uid, ["%s :: %s(%s)" % (name, dst.name, self.ilit(it, v))],
                        self.p_float(name, dst))
        else:
            # float arithmetic at one precision, then rounded to another
            dst = r.choice([F16, F32, F64])
            src = F16 if dst is F16 else F64
            a, b = self.flit(src, "arith"), self.flit(src, "arith")
            self.commit(uid, ["%s :: %s((%s + %s))" % (name, dst.name, a, b)],
                        self.p_float(name, dst))

    def u_float_builtin(self):
        r = self.rng
        ft = r.choice([F16, F32, F64])
        a, b = self.flit(ft, "arith"), self.flit(ft, "arith")
        fn = r.choice(["min", "max", "abs", "clamp"])
        if fn == "abs":
            expr = "abs(%s)" % a
        elif fn == "clamp":
            expr = "clamp(%s, %s(-1.5), %s(1.5))" % (a, ft.name, ft.name)
        else:
            expr = "%s(%s, %s)" % (fn, a, b)
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, expr)], self.p_float(name, ft))

    # -- complex / quaternion ----------------------------------------------
    def u_complex(self):
        r = self.rng
        bits = r.choice([64, 128])
        ty = "complex%d" % bits
        ft = "f32" if bits == 64 else "f64"
        a = "%s(%s)" % (ty, self.flit(F32 if bits == 64 else F64).split("(", 1)[1][:-1])
        b = "%s(%s)" % (ty, self.flit(F32 if bits == 64 else F64).split("(", 1)[1][:-1])
        op = r.choice(["+", "-", "*", "/"])
        if op == "/":
            b = "%s(1.5)" % ty
        expr = "(%s %s %s)" % (a, op, b)
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, expr)], self.p_complex(name, bits))
        if r.chance(1, 2):
            nm = name + "r"
            self.commit(self.new_unit(), ["%s :: %s(real(%s))" % (nm, ft, name)],
                        self.p_float(nm, F32 if bits == 64 else F64))

    def u_quat(self):
        r = self.rng
        q = "quaternion128"
        a = "%s(%s)" % (q, r.choice(["1", "2", "0.5", "-1.5", "3.25"]))
        b = "%s(%s)" % (q, r.choice(["1", "0.5", "2.5", "-0.25"]))
        op = r.choice(["+", "*", "-"])
        expr = "(%s %s %s)" % (a, op, b)
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, expr)], self.p_quat(name))

    # -- bit set / enum -----------------------------------------------------
    def u_bitset(self):
        r = self.rng
        which = r.range(3)
        if which == 0:
            bty, backing, members = "BS16", "u16", 16
            elem = lambda: str(r.range(16))
        elif which == 1:
            bty, backing, members = "BSE", None, 8
            elem = lambda: "." + r.choice([m for m, _ in E8_MEMBERS])
        else:
            bty, backing, members = "bit_set[0..<8; u32]", "u32", 8
            elem = lambda: str(r.range(8))
        a = "{%s}" % ", ".join(sorted({elem() for _ in range(1 + r.range(3))},
                                     key=str))
        b = "{%s}" % ", ".join(sorted({elem() for _ in range(1 + r.range(3))},
                                     key=str))
        bty_src = bty
        op = r.choice(["|", "&", "~", "-", "&~"])
        expr = "%s%s %s %s%s" % (bty_src, a, op, bty_src, b)
        uid = self.new_unit()
        name = self.cname(uid)
        decls = ["%s :: %s" % (name, expr)]
        prints = self.p_bitset(name, backing)
        if r.chance(1, 2):
            nm = name + "i"
            el = elem()
            decls.append("%si :: %s in %s" % (name, el, name))
            prints += self.p_bool(nm)
        self.commit(uid, decls, prints)

    def u_enum(self):
        r = self.rng
        en, members = ("E8", E8_MEMBERS) if r.chance(1, 2) else ("E16", E16_MEMBERS)
        m1 = r.choice(members)
        m2 = r.choice(members)
        shape = r.range(3)
        uid = self.new_unit()
        name = self.cname(uid)
        if shape == 0:
            self.commit(uid, ["%s :: %s.%s" % (name, en, m1[0])], self.p_enum(name))
        elif shape == 1:
            op = r.choice(["<", ">", "==", "!=", "<="])
            self.commit(uid, ["%s :: %s.%s %s %s.%s" % (name, en, m1[0], op, en, m2[0])],
                        self.p_bool(name))
        else:
            fn = r.choice(["min", "max"])
            self.commit(uid, ["%s :: %s(%s.%s, %s.%s)" % (name, fn, en, m1[0], en, m2[0])],
                        self.p_enum(name))

    # -- string -------------------------------------------------------------
    def u_string(self):
        r = self.rng
        words = ["hello", "abc", "odin", "xyz", "compile", "time", "a", "zz"]
        s = r.choice(words)
        shape = r.range(6)
        uid = self.new_unit()
        name = self.cname(uid)
        if shape == 0:
            decl = "%s :: len(%s)" % (name, uv_str(s))
            prints = ['\tfmt.printf("%s %%d\\n", %s)' % (self.tag(name), name)]
        elif shape == 1:
            i = r.range(len(s))
            decl = "%s :: %s[%d]" % (name, uv_str(s), i)
            prints = ['\tfmt.printf("%s %%02x\\n", %s)' % (self.tag(name), name)]
        elif shape == 2:
            if len(s) < 2:
                i, j = 0, 1
            else:
                i = r.range(len(s) - 1)
                j = i + 1 + r.range(len(s) - i - 1)
            decl = "%s :: %s[%d:%d]" % (name, uv_str(s), i, j)
            prints = self.p_string(name)
        elif shape == 3:
            decl = "%s :: %s + %s" % (name, uv_str(s), uv_str(r.choice(words)))
            prints = self.p_string(name)
        elif shape == 4:
            op = r.choice(["<", "==", "!=", ">="])
            decl = "%s :: %s %s %s" % (name, uv_str(s), op, uv_str(r.choice(words)))
            prints = self.p_bool(name)
        else:
            decl = "%s :: len(%s[1:])" % (name, uv_str(s))
            prints = ['\tfmt.printf("%s %%d\\n", %s)' % (self.tag(name), name)]
        self.commit(uid, [decl], prints)

    # -- arrays -------------------------------------------------------------
    def u_array(self):
        r = self.rng
        n = 1 + r.range(6)
        elem = r.choice([U8, I8, U16, I16, U32, I32, U64, F32, F16, F64, U128])
        vals = [self.rv(elem) if isinstance(elem, IT) else None for _ in range(n)]
        if isinstance(elem, FT):
            elems = ", ".join(self.flit(elem) for _ in range(n))
        else:
            elems = ", ".join(self.ilit(elem, v) for v in vals)
        uid = self.new_unit()
        name = self.cname(uid)
        decls = ["%s :: [%d]%s{%s}" % (name, n, elem.name, elems)]
        prints = self.p_array(name, elem)
        if r.chance(1, 2):
            idx = r.range(n)
            nm = name + "e"
            decls.append("%se :: %s[%d]" % (name, name, idx))
            prints += self.p_int(nm, elem) if isinstance(elem, IT) else self.p_float(nm, elem)
        # array length inferred from a constant expression
        ln = name + "l"
        decls.append("%sl :: len(%s)" % (name, name))
        prints.append('\tfmt.printf("%s %%d\\n", %s)' % (self.tag(ln), ln))
        if r.chance(1, 3):
            s = r.choice(["abc", "hi", "hello"])
            decls.append("%sz :: [len(%s)]u8{%s}" % (
                name, uv_str(s), ", ".join(str(i) for i in range(len(s)))))
            prints.append('\tfmt.printf("%s %%d\\n", len(%sz))' % (self.tag(name), name))
        self.commit(uid, decls, prints)

    # -- when groups --------------------------------------------------------
    def when_cond(self):
        r = self.rng
        shape = r.range(8)
        if shape == 0:
            t = r.choice(INT_TYPES)
            a, b = self.rv(t), self.rv(t)
            return "%s %s %s" % (self.ilit(t, a), r.choice(["<", ">", "=="]), self.ilit(t, b))
        if shape == 1:
            return "%s.%s == %s.%s" % ("E8", r.choice(E8_MEMBERS)[0], "E8",
                                      r.choice(E8_MEMBERS)[0])
        if shape == 2:
            return ".%s in (%s{.ea, .ec})" % (r.choice(["ea", "eb", "ec"]), "BSE")
        if shape == 3:
            return "ODIN_OS == .Linux"
        if shape == 4:
            k = r.range(8)
            return "u8(0b1010) & %d != 0" % (1 << k)
        if shape == 5:
            return "len(%s) > 2" % uv_str(r.choice(["hello", "ab", "xyz"]))
        if shape == 6:
            a, b = r.range(9), r.range(9)
            return "(%d + %d) %% 3 == %d" % (a, b, (a + b) % 3)
        ints = [c for c in self.consts if c[1] == "int"]
        if ints:
            # a when keyed on an already computed constant
            cname, _, t, v = r.choice(ints)
            op = r.choice(["<", ">", "==", "!=", "<=", ">="])
            other = r.choice([0, 1, v, v + 1 if v < vmax(t) else v - 1,
                              v - 1 if v > vmin(t) else v + 1])
            other = max(vmin(t), min(vmax(t), other))
            return "%s %s %s" % (cname, op, self.ilit(t, other))
        return r.choice(["true", "false"])

    def u_when(self):
        r = self.rng
        ncond = 1 + r.range(2)
        conds = [self.when_cond() for _ in range(ncond)]
        uid = self.new_unit()
        name = self.wname(uid)
        decls = []
        prints = []
        # each branch declares the same constant W_xxx with a different expr
        t = r.choice(INT_TYPES)
        for i, cond in enumerate(conds):
            kw = "when" if i == 0 else "} else when"
            decls.append("%s %s {" % (kw, cond))
            decls.append("\t%s :: %s" % (name, self.ilit(t, self.rv(t))))
        decls.append("} else {")
        decls.append("\t%s :: %s" % (name, self.ilit(t, self.rv(t))))
        decls.append("}")
        prints = self.p_int(name, t)
        self.commit(uid, decls, prints)

    # -- asserts ------------------------------------------------------------
    def u_assert(self):
        r = self.rng
        t = r.choice(INT_TYPES)
        a, b = self.rv(t), self.rv(t)
        op = r.choice(["+", "&", "|", "~"])
        v = self.apply(t, a, b, op)
        if v is None:
            return self.u_int_same()
        uid = self.new_unit()
        name = self.cname(uid)
        decls = ["%s :: %s %s %s" % (name, self.ilit(t, a), op, self.ilit(t, b)),
                 "#assert(%s == %s)" % (name, self.ilit(t, v))]
        if r.chance(1, 2):
            decls.append("#assert(size_of(%s) == %d)" % (t.name, t.bits // 8))
        self.commit(uid, decls, self.p_int(name, t))

    # -- matrix -------------------------------------------------------------
    def u_matrix(self):
        r = self.rng
        if r.chance(1, 2):
            mty, rows, cols = "M22", 2, 2
        else:
            mty, rows, cols = "M44", 4, 4
        if r.chance(1, 2):
            # scalar -> matrix conversion (diagonal, not all-ones)
            s = r.choice(["1", "2", "-1", "0.5"])
            expr = "%s(%s)" % (mty, s)
        else:
            elems = ", ".join(self.flit(F32) for _ in range(rows * cols))
            expr = "%s{%s}" % (mty, elems)
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, expr)], self.p_matrix(name, rows, cols))

    # -- misc builtins ------------------------------------------------------
    def u_builtins(self):
        r = self.rng
        t = r.choice(NARROW_TYPES)
        a, b, c = self.rv(t), self.rv(t), self.rv(t)
        lo = min(b, c)
        fn = r.choice(["min", "max", "abs", "clamp"])
        if fn == "abs":
            if t.signed and a == vmin(t):
                a += 1
            expr = "abs(%s)" % self.ilit(t, a)
        elif fn == "clamp":
            expr = "clamp(%s, %s, %s)" % (self.ilit(t, a), self.ilit(t, lo), self.ilit(t, max(b, c)))
        else:
            expr = "%s(%s, %s)" % (fn, self.ilit(t, a), self.ilit(t, b))
        uid = self.new_unit()
        name = self.cname(uid)
        self.commit(uid, ["%s :: %s" % (name, expr)], self.p_int(name, t))

    def u_sizeof(self):
        r = self.rng
        uid = self.new_unit()
        name = self.cname(uid)
        shape = r.range(3)
        if shape == 0:
            t = r.choice(INT_TYPES)
            self.commit(uid, ["%s :: size_of(%s)" % (name, t.name)], self.p_int(name, INT_TYPES[0]))
        elif shape == 1:
            self.commit(uid, ["%s :: offset_of(S0, %s)" % (name, r.choice(["a", "b", "c"]))],
                        self.p_int(name, INT_TYPES[0]))
        else:
            self.commit(uid, ["%s :: align_of(%s)" % (name, r.choice(INT_TYPES).name)],
                        self.p_int(name, INT_TYPES[0]))

    def u_distinct(self):
        r = self.rng
        ty, base = r.choice([("DA", U16), ("DB", I8)])
        a, b = self.rv(base), self.rv(base)
        op = r.choice(["+", "-", "&", "|", "~"])
        v = self.apply(base, a, b, op)
        if v is None:
            return self.u_int_same()
        uid = self.new_unit()
        name = self.cname(uid)
        decls = ["%s :: %s(%s) %s %s(%s)" % (name, ty, ilit(base, a), op, ty, ilit(base, b)),
                 "%sb :: %s(%s)" % (name, base.name, name)]
        prints = self.p_int(name + "b", base)
        self.commit(uid, decls, prints)

    def u_bool(self):
        r = self.rng
        a, b = r.chance(1, 2), r.chance(1, 2)
        op = r.choice(["&&", "||", "==", "!="])
        uid = self.new_unit()
        name = self.cname(uid)
        expr = "%s %s %s" % (str(a).lower(), op, str(b).lower())
        if r.chance(1, 3):
            expr = "!%s" % ("(%s)" % expr)
        self.commit(uid, ["%s :: %s" % (name, expr)], self.p_bool(name))

    def u_global_init(self):
        r = self.rng
        t = r.choice(NARROW_TYPES)
        a, b = self.rv(t), self.rv(t)
        op = r.choice(["+", "&", "|"])
        v = self.apply(t, a, b, op)
        if v is None:
            return self.u_int_same()
        uid = self.new_unit()
        name = "G_" + uid[1:]
        decls = ["%s: %s = %s %s %s" % (name, t.name, self.ilit(t, a), op, self.ilit(t, b))]
        self.commit(uid, decls, self.p_int(name, t))


def uv_str(s):
    return '"%s"' % s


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


def build_and_run(compiler, src, out, env, build_timeout, run_timeout, backend=None,
                  oracle=False):
    if oracle:
        cmd = [compiler, "build", src, "-file", "-out:" + out]
    else:
        cmd = [compiler, "build", src, "-o", out, "-no-cache"]
        if backend and backend != "direct":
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
    # the oracle first: without it there is no reference
    oout = os.path.join(workdir, "seed_%d_oracle" % seed)
    res["oracle"] = build_and_run(opts.oracle, src, oout, env,
                                  opts.build_timeout, opts.run_timeout, oracle=True)
    for backend in ("direct", "ssa"):
        out = os.path.join(workdir, "seed_%d_%s" % (seed, backend))
        res[backend] = build_and_run(opts.odinc, src, out, env, opts.build_timeout,
                                    opts.run_timeout, backend=backend)
    return (seed, classify(res, seed), res)


def same(a, b):
    return a[0] == b[0] and (a[0] != 0 or a[1] == b[1])


def classify(res, seed):
    o, d, s = res["oracle"], res["direct"], res["ssa"]
    if o[0] == "timeout" or d[0] == "timeout" or s[0] == "timeout":
        return {"kind": "TIMEOUT"}
    if o[0] == "build-fail":
        return {"kind": "INVALID", "detail": o[2][-600:]}
    if d[0] == "build-fail" or s[0] == "build-fail":
        out = d if d[0] == "build-fail" else s
        return {"kind": "REJECT", "detail": out[2][-600:]}
    if not same(d, s):
        return {"kind": "BACKEND", "detail": first_diff(d, s)}
    if not same(d, o):
        return {"kind": "VALUE", "detail": first_diff(d, o)}
    return None


def first_diff(a, b):
    if a[0] != b[0]:
        return "exit direct=%r reference=%r" % (a[0], b[0])
    if not isinstance(a[1], str) or not isinstance(b[1], str):
        return "build output: odinc=%r oracle=%r" % (
            a[1:].__repr__()[-300:], b[1:].__repr__()[-300:])
    la, lb = a[1].splitlines(), b[1].splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return "line %d:\n    odinc:   %s\n    oracle:  %s" % (i, la[i], lb[i])
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return "line %d: odinc=%r oracle=%r" % (
            i, la[i] if i < len(la) else "<missing>", lb[i] if i < len(lb) else "<missing>")
    return "stderr differs: odinc=%r oracle=%r" % (a[2][-200:], b[2][-200:])


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="const_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    counts = {}
    bad = 0
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, detail, res = fut.result()
            done += 1
            kind = detail["kind"] if detail else "clean"
            counts[kind] = counts.get(kind, 0) + 1
            if detail is None:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            if kind == "INVALID":
                bad += 1
                print("seed %d: INVALID (oracle rejects the generated program)\n  %s"
                      % (seed, detail["detail"]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            bad += 1
            print("seed %d: %s" % (seed, kind))
            print("  " + detail["detail"].replace("\n", "\n  "))
            for name in ("oracle", "direct", "ssa"):
                out = res[name]
                text = out[1] if isinstance(out[1], str) else out[2]
                with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "w") as f:
                    f.write(text)
            print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
    summary = ", ".join("%d %s" % (counts[k], k) for k in sorted(counts))
    print("%d seeds run from %d: %s" % (done, opts.sweep, summary or "all clean"))
    return 1 if bad else 0


# -- minimization -----------------------------------------------------------

UNIT_RE = re.compile(r"^// unit (U\d+)$")
PRINT_RE = re.compile(r"^// print (U\d+)$")


def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")

    def parse(ls, rx):
        blocks = {}
        i = 0
        while i < len(ls):
            m = rx.match(ls[i])
            if m:
                j = i + 1
                while j < len(ls) and not (rx is UNIT_RE and (UNIT_RE.match(ls[j]) or ls[j] == "")) \
                        and not (rx is PRINT_RE and (PRINT_RE.match(ls[j]) or "\tfmt.printf(\"END" in ls[j])):
                    j += 1
                blocks[m.group(1)] = (i, j)
                i = j
            else:
                i += 1
        return blocks

    dblocks = parse(lines, UNIT_RE)
    pblocks = parse(lines, PRINT_RE)
    ids = [u for u in dblocks if u in pblocks]
    workdir = tempfile.mkdtemp(prefix="const_min_",
                              dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root

    def rebuild(keep_ids):
        drop = set()
        for uid in ids:
            if uid not in keep_ids:
                for a, b in (dblocks[uid], pblocks[uid]):
                    drop.update(range(a, b))
        return "\n".join(l for i, l in enumerate(lines) if i not in drop)

    def diverges(src_text):
        path = os.path.join(workdir, "min.odin")
        with open(path, "w") as f:
            f.write(src_text)
        o = build_and_run(opts.oracle, path, os.path.join(workdir, "min_oracle"), env,
                          opts.build_timeout, opts.run_timeout, oracle=True) \
            if opts.oracle else None
        d = build_and_run(opts.odinc, path, os.path.join(workdir, "min_direct"), env,
                          opts.build_timeout, opts.run_timeout, "direct")
        s = build_and_run(opts.odinc, path, os.path.join(workdir, "min_ssa"), env,
                          opts.build_timeout, opts.run_timeout, "ssa")
        if d[0] == "build-fail" or s[0] == "build-fail":
            # a REJECT divergence is still a divergence if the oracle builds
            if o is not None and o[0] not in ("build-fail", "timeout"):
                return True
            return False
        if not same(d, s):
            return True
        if o is not None and o[0] not in ("build-fail", "timeout") and not same(d, o):
            return True
        return False

    keep_ids = set(ids)
    if not diverges(rebuild(keep_ids)):
        print("the program does not diverge (or does not build): nothing to minimize")
        return 1
    chunk = max(1, len(ids) // 2)
    while chunk >= 1:
        i = 0
        removed = False
        ordered = [u for u in ids if u in keep_ids]
        while i < len(ordered):
            trial = keep_ids - set(ordered[i:i + chunk])
            if trial and diverges(rebuild(trial)):
                keep_ids = trial
                removed = True
            else:
                i += chunk
        if not removed:
            chunk //= 2
    final = rebuild(keep_ids)
    out = opts.out or (opts.minimize + ".min.odin")
    with open(out, "w") as f:
        f.write(final)
    print("minimized program written to %s (%d units kept)"
          % (out, len(keep_ids)))
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, help="print the program for this seed")
    ap.add_argument("--out", help="write the generated program here instead of stdout")
    ap.add_argument("--sweep", type=int, help="first seed of a differential sweep")
    ap.add_argument("--count", type=int, default=20, help="number of seeds to sweep")
    ap.add_argument("--minimize", help="ddmin a diverging program file")
    ap.add_argument("--odinc", default=os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary (reference compiler)")
    ap.add_argument("--keep", help="directory for generated programs of a sweep")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--build-timeout", type=float, default=120)
    ap.add_argument("--run-timeout", type=float, default=30)
    ap.add_argument("--verbose", action="store_true")
    opts = ap.parse_args(argv)
    if opts.minimize:
        return minimize(opts)
    if opts.sweep is not None:
        if not opts.oracle:
            print("--sweep needs --oracle (the official compiler is the reference)")
            return 2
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
