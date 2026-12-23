#!/usr/bin/env python3
"""Deterministic control-flow differential generator for the odinc backends.

Emits small, valid Odin programs built from nested statements over a small
integer state struct: if/else-if/else chains, bounded for loops (range,
inclusive range, C-style, while-style, array by value / by reference,
#reverse), switches on integers and enums (exhaustive and #partial), defer
blocks with early returns and error propagation (or_return), labeled
break/continue out of nested loops, and returns from nested blocks.

Every program terminates by construction: loop bounds are captured in private
locals the generated body never touches, and while-style loops carry their own
monotonic counter.  Every mutation of the state prints one hex line (the whole
state), and a final state line is printed at the end, so the direct and SSA
backends can be compared by stdout.

The program for a seed is fully deterministic (a local splitmix64 PRNG; no
dependence on Python's random module), so a failed sweep can be re-run with
just its seed.

usage:
  tools/stmt_diff_gen.py --seed 200               # print the program
  tools/stmt_diff_gen.py --sweep 200 --count 20   # direct vs SSA differential
  tools/stmt_diff_gen.py --minimize prog.odin     # ddmin a diverging program

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout and compares stdout and exit
code; a divergence keeps the program under --keep for minimization and can be
classified against the official compiler with --oracle.  Pass --odin-root (or
export ODIN_ROOT) so the generated programs can import core:fmt.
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


ENUM_VALUES = 5
E16_VALUES = [0, 7, 100, 1000, 65535]


class Ctx:
    """Where a statement is generated: inside a proc, loop, switch."""

    __slots__ = ("in_proc", "loops", "breaks", "labels", "frozen_bs")

    def __init__(self, in_proc=False):
        self.in_proc = in_proc
        self.loops = 0      # enclosing loops (continue is legal)
        self.breaks = 0     # enclosing loops + switches (break is legal)
        self.labels = []    # enclosing loop labels, innermost last
        self.frozen_bs = False  # inside bit-set iteration: no set mutation

    def child(self):
        c = Ctx(self.in_proc)
        c.loops = self.loops
        c.breaks = self.breaks
        c.labels = list(self.labels)
        c.frozen_bs = self.frozen_bs
        return c


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.lines = []
        self.indent = 0
        self.uniq = 0
        self.budget = 0
        self.helpers = []
        self.nlabel = 0

    # -- emission helpers ---------------------------------------------------
    def add(self, line=""):
        self.lines.append(line)

    def emit(self, text=""):
        if text:
            self.lines.append("\t" * self.indent + text)
        else:
            self.lines.append("")

    def fresh(self, prefix):
        n = self.uniq
        self.uniq += 1
        return "%s%d" % (prefix, n)

    def next_label(self):
        n = self.nlabel
        self.nlabel += 1
        return n

    # -- state access -------------------------------------------------------
    def np(self, ctx):
        return "n" if ctx.in_proc else "&n"

    def sp(self, ctx):
        return "s" if ctx.in_proc else "&s"

    def dump(self, ctx):
        self.emit("dump(%s, %s)" % (self.np(ctx), self.sp(ctx)))

    # -- expressions --------------------------------------------------------
    def cond_atom(self):
        rng = self.rng
        k = rng.range(10)
        if k == 0:
            return "(s.a & %s) == %s" % (hex(1 + rng.range(15)), hex(rng.range(16)))
        if k == 1:
            return "s.b %s %d" % (rng.choice(["<", "<=", ">", ">=", "==", "!="]),
                                 rng.range(7) - 3)
        if k == 2:
            return "s.c %s %d" % (rng.choice([">", "<", "==", "!="]), rng.range(8))
        if k == 3:
            return "(s.d %% %d) == 0" % rng.choice([2, 3, 5])
        if k == 4:
            return "int(s.e) == %d" % rng.range(ENUM_VALUES)
        if k == 5:
            return "(s.q & u128(%d)) == u128(%d)" % (rng.range(4), rng.range(4))
        if k == 6:
            return "(s.arr[%d] & 1) == %d" % (rng.range(4), rng.range(2))
        if k == 7:
            return "s.a > %s" % hex(rng.next_u64() >> rng.range(64))
        if k == 8:
            return "int(s.e16) == %d" % rng.choice(E16_VALUES)
        return "(transmute(u8)(s.bs) & 1) == %d" % rng.range(2)

    def cond(self):
        rng = self.rng
        if rng.range(3) == 0:
            return "(%s) %s (%s)" % (self.cond_atom(), rng.choice(["&&", "||"]),
                                     self.cond_atom())
        return self.cond_atom()

    def arg(self):
        rng = self.rng
        return rng.choice([
            "s.a", "u64(s.b)", "u64(s.c)", "u64(s.d)", "u64(s.e)",
            "u64(s.q)", "s.arr[%d]" % rng.range(4), "s.a ~ s.arr[1]",
            "u64(s.e16)", "u64(transmute(u8)(s.bs))",
        ])

    # -- mutations (each prints the state) -----------------------------------
    def mut(self, ctx):
        rng = self.rng
        k = rng.range(17)
        if ctx.frozen_bs and k >= 15:
            k = rng.range(15)
        if k == 0:
            self.emit("s.a += %s" % hex(rng.next_u64() & 0xffff))
        elif k == 1:
            self.emit("s.b = s.b * %d + %d" % (rng.choice([3, 5, 7]), rng.range(9)))
        elif k == 2:
            self.emit("s.c ~= %d" % rng.range(256))
        elif k == 3:
            self.emit("s.d -= %d" % rng.range(1000))
        elif k == 4:
            self.emit("s.e = E((int(s.e) + 1) %% %d)" % ENUM_VALUES)
        elif k == 5:
            self.emit("s.q += u128(%s) | (u128(%s) << 64)"
                      % (hex(rng.next_u64()), hex(rng.next_u64())))
        elif k == 6:
            self.emit("s.arr[%d] += %s" % (rng.range(4), hex(rng.next_u64() & 0xffff)))
        elif k == 7:
            self.emit("s.arr[int(s.a & 3)] = s.arr[int(s.c & 3)] ~ s.a")
        elif k == 8:
            self.emit("s.a = s.a >> 1 | s.a << 63")
        elif k == 9:
            self.emit("s.b = i32(u32(s.b) >> 1) ~ i32(s.c)")
        elif k == 10:
            self.emit("s.q = s.q >> 3 | s.q << 125")
        elif k == 11:
            self.emit("s.d = i64(s.a) ~ s.d")
        elif k == 12:
            self.emit("s.c += u8(s.a >> %d)" % rng.range(8))
        elif k == 13:
            self.emit("s.arr[2] = s.arr[2] * 3 + 1")
        elif k == 14:
            self.emit("s.e16 = E16(u16(s.a >> 4))")
        elif k == 15:
            self.emit("s.bs |= {%d, %d}" % (rng.range(8), rng.range(8)))
        else:
            self.emit("s.bs = s.bs - {%d}" % rng.range(8))
        self.dump(ctx)

    # -- statements ---------------------------------------------------------
    def stmt_seq(self, ctx, depth, count=None):
        n = count if count is not None else 1 + self.rng.range(3)
        term = False
        for idx in range(n):
            if self.budget <= 0:
                return term
            term = self.stmt(ctx, depth, last=(idx == n - 1))
        return term

    def block(self, ctx, depth, count=None):
        self.indent += 1
        self.stmt_seq(ctx, depth, count)
        self.indent -= 1

    def stmt(self, ctx, depth, last=False):
        rng = self.rng
        self.budget -= 1
        self.emit("// op")
        if depth <= 0 or self.budget <= 0:
            return self.leaf(ctx, last)
        r = rng.range(100)
        if r < 14:
            self.stmt_if(ctx, depth)
        elif r < 24:
            self.stmt_for_range(ctx, depth)
        elif r < 32:
            self.stmt_for_c(ctx, depth)
        elif r < 39:
            self.stmt_while(ctx, depth)
        elif r < 48:
            self.stmt_switch_int(ctx, depth)
        elif r < 55:
            self.stmt_switch_enum(ctx, depth)
        elif r < 61:
            self.stmt_partial_switch(ctx, depth)
        elif r < 68:
            self.stmt_labeled(ctx, depth)
        elif r < 73:
            self.stmt_for_array(ctx, depth)
        elif r < 78:
            self.stmt_switch_wide(ctx, depth)
        elif r < 82:
            self.stmt_switch_e16(ctx, depth)
        elif r < 86:
            self.stmt_for_bitset(ctx, depth)
        elif r < 92 and ctx.in_proc:
            self.stmt_defer(ctx, depth)
        elif r < 96 and self.helpers:
            self.stmt_call(ctx, depth)
        else:
            return self.leaf(ctx, last)
        return False

    def leaf(self, ctx, last):
        rng = self.rng
        r = rng.range(100)
        if ctx.loops and r < 14:
            self.transfer(ctx, last, ["break", "continue"], True)
            return False
        if ctx.breaks and r < 20:
            self.transfer(ctx, last, ["break"], False)
            return False
        if ctx.in_proc and r < 34:
            return self.ret(last)
        if self.helpers and r < 44:
            self.stmt_call(ctx, 0)
            return False
        self.mut(ctx)
        return False

    def transfer(self, ctx, last, kinds, labelable):
        rng = self.rng
        stmt = rng.choice(kinds)
        if labelable and ctx.labels and rng.range(3) == 0:
            stmt += " " + ctx.labels[-1]
        if last and rng.range(2) == 0:
            self.emit(stmt)
        else:
            self.emit("if %s {" % self.cond())
            self.indent += 1
            self.emit(stmt)
            self.indent -= 1
            self.emit("}")

    def ret(self, last):
        rng = self.rng
        k = rng.range(4)
        if k == 0:
            stmt = "return"
        elif k == 1:
            stmt = "return r, false"
        elif k == 2:
            stmt = "return r + %d, true" % rng.range(16)
        else:
            stmt = "return r, ok"
        if last and k != 3 and rng.range(2) == 0:
            self.emit(stmt)
            return True
        self.emit("if %s {" % self.cond())
        self.indent += 1
        self.emit(stmt)
        self.indent -= 1
        self.emit("}")
        return False

    def stmt_if(self, ctx, depth):
        rng = self.rng
        n = 1 + rng.range(3)
        for i in range(n):
            if i == 0:
                if rng.range(4) == 0:
                    v = self.fresh("iv")
                    self.emit("if %s := s.a %% %d; %s == 0 {" % (v, 2 + rng.range(5), v))
                else:
                    self.emit("if %s {" % self.cond())
            else:
                self.emit("} else if %s {" % self.cond())
            self.block(ctx, depth - 1)
        if rng.range(2):
            self.emit("} else {")
            self.block(ctx, depth - 1)
        self.emit("}")

    def stmt_for_range(self, ctx, depth):
        rng = self.rng
        i = self.fresh("ri")
        bound = self.fresh("b")
        if rng.range(4) == 0:
            # the bound is read from mutable state: snapshot vs re-evaluation
            # is a semantic difference the oracle settles.
            self.emit("for %s in 0..<int(s.c & 3) {" % i)
        else:
            self.emit("%s := %d" % (bound, 2 + rng.range(3)))
            if rng.range(3) == 0:
                self.emit("for %s in 0..=%s {" % (i, bound))
            else:
                self.emit("for %s in 0..<%s {" % (i, bound))
        c = ctx.child()
        c.loops += 1
        c.breaks += 1
        self.block(c, depth - 1)
        self.emit("}")

    def stmt_for_c(self, ctx, depth):
        rng = self.rng
        j = self.fresh("cj")
        bound = self.fresh("b")
        self.emit("%s := %d" % (bound, 1 + rng.range(3)))
        if rng.range(2):
            self.emit("for %s := 0; %s < %s; %s += 1 {" % (j, j, bound, j))
        else:
            self.emit("for %s := %s; %s > 0; %s -= 1 {" % (j, bound, j, j))
        c = ctx.child()
        c.loops += 1
        c.breaks += 1
        self.block(c, depth - 1)
        self.emit("}")

    def stmt_while(self, ctx, depth):
        w = self.fresh("w")
        bound = self.fresh("b")
        self.emit("%s := 0" % w)
        self.emit("%s := %d" % (bound, 1 + self.rng.range(3)))
        self.emit("for %s < %s {" % (w, bound))
        self.indent += 1
        self.emit("%s += 1" % w)
        c = ctx.child()
        c.loops += 1
        c.breaks += 1
        self.stmt_seq(c, depth - 1)
        self.indent -= 1
        self.emit("}")

    def stmt_for_array(self, ctx, depth):
        rng = self.rng
        v = self.fresh("av")
        i = self.fresh("ai")
        kind = rng.range(3)
        if kind == 0:
            self.emit("for %s, %s in s.arr {" % (v, i))
            self.indent += 1
            self.emit("s.a += %s + u64(%s)" % (v, i))
            self.dump(ctx)
        elif kind == 1:
            self.emit("for &%s, %s in s.arr {" % (v, i))
            self.indent += 1
            self.emit("%s += 1" % v)
            self.dump(ctx)
        else:
            self.emit("#reverse for %s in s.arr {" % v)
            self.indent += 1
            self.emit("s.c ~= u8(%s)" % v)
            self.dump(ctx)
        c = ctx.child()
        c.loops += 1
        c.breaks += 1
        self.stmt_seq(c, depth - 1)
        self.indent -= 1
        self.emit("}")

    def stmt_switch_wide(self, ctx, depth):
        rng = self.rng
        if rng.range(2):
            self.emit("switch s.a {")
            seen = set()
            vals = []
            while len(vals) < 3:
                v = rng.next_u64()
                if v not in seen:
                    seen.add(v)
                    vals.append(hex(v))
        else:
            self.emit("switch s.d {")
            pool = [-1000, -5, 0, 7, 123456789, -9223372036854775808]
            vals = rng.shuffle(pool)[:3]
        c = ctx.child()
        c.breaks += 1
        for v in vals[:1 + rng.range(3)]:
            self.emit("case %s:" % v)
            self.block(c, depth - 1, 1 + rng.range(2))
        if rng.range(4):
            self.emit("case:")
            self.block(c, depth - 1, 1 + rng.range(2))
        self.emit("}")

    def stmt_switch_e16(self, ctx, depth):
        rng = self.rng
        self.emit("switch s.e16 {")
        c = ctx.child()
        c.breaks += 1
        vals = list(range(len(E16_VALUES)))
        rng.shuffle(vals)
        nc = 1 + rng.range(3)
        groups = [[] for _ in range(nc)]
        for idx, v in enumerate(vals):
            groups[idx % nc].append(v)
        for g in groups:
            g.sort()
            self.emit("case %s:" % ", ".join(".f%d" % v for v in g))
            self.block(c, depth - 1, 1 + rng.range(2))
        self.emit("}")

    def stmt_for_bitset(self, ctx, depth):
        rng = self.rng
        v = self.fresh("bv")
        if rng.range(2):
            self.emit("for %s in s.bs {" % v)
        else:
            self.emit("#reverse for %s in s.bs {" % v)
        self.indent += 1
        self.emit("s.a += u64(%s)" % v)
        self.dump(ctx)
        c = ctx.child()
        c.loops += 1
        c.breaks += 1
        c.frozen_bs = True
        self.stmt_seq(c, depth - 1)
        self.indent -= 1
        self.emit("}")

    def stmt_switch_int(self, ctx, depth):
        rng = self.rng
        k = rng.range(4)
        if k == 0:
            self.emit("switch int(s.a %% %d) {" % (2 + rng.range(3)))
        elif k == 1:
            t = self.fresh("t")
            self.emit("switch %s := int(s.c %% %d); %s {" % (t, 2 + rng.range(3), t))
        elif k == 2:
            self.emit("switch (s.a & 1) == 0 {")
            c = ctx.child()
            c.breaks += 1
            self.emit("case true:")
            self.block(c, depth - 1, 1 + rng.range(2))
            self.emit("case false:")
            self.block(c, depth - 1, 1 + rng.range(2))
            self.emit("}")
            return
        else:
            self.emit("switch int(s.b & 3) {")
        c = ctx.child()
        c.breaks += 1
        ncases = 2 + rng.range(2)
        for ci in range(ncases):
            if rng.range(3) == 0 and ci > 0:
                self.emit("case %d, %d:" % (ci, ci + 3))
            else:
                self.emit("case %d:" % ci)
            self.block(c, depth - 1, 1 + rng.range(2))
        if rng.range(4):
            self.emit("case:")
            self.block(c, depth - 1, 1 + rng.range(2))
        self.emit("}")

    def stmt_switch_enum(self, ctx, depth):
        rng = self.rng
        self.emit("switch s.e {")
        c = ctx.child()
        c.breaks += 1
        vals = list(range(ENUM_VALUES))
        rng.shuffle(vals)
        # group the enum values into 1..3 cases
        nc = 1 + rng.range(3)
        groups = [[] for _ in range(nc)]
        for idx, v in enumerate(vals):
            groups[idx % nc].append(v)
        for g in groups:
            g.sort()
            self.emit("case %s:" % ", ".join(".e%d" % v for v in g))
            self.block(c, depth - 1, 1 + rng.range(2))
        if rng.range(4) == 0:
            self.emit("case:")
            self.block(c, depth - 1)
        self.emit("}")

    def stmt_partial_switch(self, ctx, depth):
        rng = self.rng
        if rng.range(2):
            self.emit("#partial switch s.e {")
        else:
            t = self.fresh("t")
            self.emit("#partial switch %s := s.e; %s {" % (t, t))
        c = ctx.child()
        c.breaks += 1
        vals = rng.shuffle(list(range(ENUM_VALUES)))
        for v in vals[:1 + rng.range(2)]:
            self.emit("case .e%d:" % v)
            self.block(c, depth - 1, 1 + rng.range(2))
        self.emit("}")

    def stmt_labeled(self, ctx, depth):
        rng = self.rng
        lab = self.fresh("lbl")
        i = self.fresh("li")
        bound = self.fresh("b")
        self.emit("%s := %d" % (bound, 2 + rng.range(2)))
        self.emit("%s: for %s in 0..<%s {" % (lab, i, bound))
        c = ctx.child()
        c.loops += 1
        c.breaks += 1
        c.labels.append(lab)
        self.indent += 1
        # a guaranteed reference to the label keeps it used
        self.emit("if %s {" % self.cond())
        self.indent += 1
        self.emit(self.rng.choice(["break %s", "continue %s"]) % lab)
        self.indent -= 1
        self.emit("}")
        self.stmt_seq(c, depth - 1)
        self.indent -= 1
        self.emit("}")

    def stmt_defer(self, ctx, depth):
        if self.helpers and self.rng.range(4) == 0:
            # a deferred call: its arguments are captured at defer time.
            self.emit("defer %s(n, s, %s)" % (self.rng.choice(self.helpers), self.arg()))
            return
        self.emit("defer {")
        self.indent += 1
        for _ in range(1 + self.rng.range(3)):
            k = self.rng.range(10)
            if k < 4:
                self.mut(ctx)
            elif k < 6:
                self.emit("r += %d" % self.rng.range(20))
            elif k < 8:
                self.emit("if %s {" % self.cond())
                self.indent += 1
                self.mut(ctx)
                self.indent -= 1
                self.emit("}")
            else:
                self.emit("s.arr[int(r & 3)] += r")
                self.dump(ctx)
        self.indent -= 1
        self.emit("}")

    def stmt_call(self, ctx, depth):
        rng = self.rng
        h = rng.choice(self.helpers)
        r = self.fresh("hr")
        ok = self.fresh("ho")
        if rng.range(4) == 0:
            self.emit("s.a += %s(%s, %s, %s) or_else %d" % (
                h, self.np(ctx), self.sp(ctx), self.arg(), rng.range(8)))
            self.dump(ctx)
            return
        if rng.range(3) == 0:
            self.emit("if %s, %s := %s(%s, %s, %s); %s {" % (
                r, ok, h, self.np(ctx), self.sp(ctx), self.arg(), ok))
            self.indent += 1
            self.emit("s.a += %s" % r)
            self.dump(ctx)
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("s.a -= %s" % r)
            self.dump(ctx)
            self.indent -= 1
            self.emit("}")
        else:
            self.emit("%s, %s := %s(%s, %s, %s)" % (
                r, ok, h, self.np(ctx), self.sp(ctx), self.arg()))
            self.emit("s.a += %s" % r)
            self.emit("s.c += u8(%s)" % ok)
            self.dump(ctx)

    # -- procedures ---------------------------------------------------------
    def gen_helper(self, idx):
        rng = self.rng
        self.emit("h%d :: proc(n: ^int, s: ^S, k: u64) -> (r: u64, ok: bool) {" % idx)
        self.indent += 1
        ctx = Ctx(in_proc=True)
        self.budget = 12 + rng.range(12)
        self.emit("r = k")
        self.emit("ok = true")
        nd = 0 if rng.range(3) == 0 else 1 + rng.range(2)
        for _ in range(nd):
            self.emit("// op")
            self.stmt_defer(ctx, 2)
        if idx >= 1 and rng.range(2) == 0:
            h = rng.choice(self.helpers)
            v = self.fresh("hv")
            self.emit("// op")
            self.emit("%s := %s(n, s, k) or_return" % (v, h))
            self.emit("s.a += %s" % v)
            self.dump(ctx)
        term = self.stmt_seq(ctx, depth=4)
        if not term:
            self.emit("return")
        self.indent -= 1
        self.emit("}")
        self.emit("")

    def gen(self):
        rng = self.rng
        self.add("// generated by tools/stmt_diff_gen.py --seed %d" % self.seed)
        self.add("package main")
        self.add("")
        self.add('import "core:fmt"')
        self.add("")
        self.add("E :: enum u8 { e0, e1, e2, e3, e4 }")
        self.add("E16 :: enum u16 { f0 = 0, f1 = 7, f2 = 100, f3 = 1000, f4 = 65535 }")
        self.add("")
        self.add("S :: struct {")
        self.add("\ta: u64,")
        self.add("\tb: i32,")
        self.add("\tc: u8,")
        self.add("\td: i64,")
        self.add("\te: E,")
        self.add("\te16: E16,")
        self.add("\tbs: bit_set[0..<8],")
        self.add("\tq: u128,")
        self.add("\tarr: [4]u64,")
        self.add("}")
        self.add("")
        self.add("dump :: proc(n: ^int, s: ^S) {")
        self.add("\tn^ += 1")
        self.add('\tfmt.printf("M%03d %016x %08x %02x %016x %02x %04x %02x %016x%016x %016x %016x %016x %016x\\n",')
        self.add("\t\tn^, s.a, u32(s.b), s.c, u64(s.d), u8(s.e), u16(s.e16), transmute(u8)(s.bs),")
        self.add("\t\tu64(s.q >> 64), u64(s.q), s.arr[0], s.arr[1], s.arr[2], s.arr[3])")
        self.add("}")
        self.add("")

        self.helpers = []
        for idx in range(2 + rng.range(3)):
            self.gen_helper(idx)
            self.helpers.append("h%d" % idx)

        self.add("main :: proc() {")
        self.indent = 1
        self.emit("s := S{")
        self.indent += 1
        self.emit("a = %s," % hex(rng.next_u64()))
        self.emit("b = %d," % (rng.range(201) - 100))
        self.emit("c = %d," % rng.range(256))
        self.emit("d = %d," % (rng.range(2001) - 1000))
        self.emit("e = .e%d," % rng.range(ENUM_VALUES))
        self.emit("e16 = .f%d," % rng.range(len(E16_VALUES)))
        self.emit("bs = {%s}," % ", ".join(str(rng.range(8)) for _ in range(1 + rng.range(3))))
        self.emit("q = u128(0x%032x)," % rng.next_u128())
        self.emit("arr = {%s}," % ", ".join(hex(rng.next_u64()) for _ in range(4)))
        self.indent -= 1
        self.emit("}")
        self.emit("n := 0")
        self.emit("dump(&n, &s)")
        ctx = Ctx()
        self.budget = 30 + rng.range(30)
        self.stmt_seq(ctx, depth=5)
        self.emit("// final")
        self.emit('fmt.printf("F %d %016x %08x %02x %016x %02x %04x %02x %016x%016x %016x %016x %016x %016x\\n",')
        self.emit("\tn, s.a, u32(s.b), s.c, u64(s.d), u8(s.e), u16(s.e16), transmute(u8)(s.bs),")
        self.emit("\tu64(s.q >> 64), u64(s.q), s.arr[0], s.arr[1], s.arr[2], s.arr[3])")
        self.indent = 0
        self.emit("}")
        return "\n".join(self.lines) + "\n"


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


def oracle_result(opts, src, workdir, env, seed):
    oout = os.path.join(workdir, "seed_%d_oracle" % seed)
    code, so, se = run_cmd([opts.oracle, "build", src, "-file", "-out:" + oout],
                          opts.build_timeout, env)
    if code == 0:
        return run_cmd([oout], opts.run_timeout, env)
    return ("build-fail", code, (so + se)[-2000:])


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
        if opts.oracle and opts.oracle_all:
            # Cross-check the oracle even when the backends agree: a shared
            # frontend bug is invisible to a direct-vs-SSA comparison.
            o = oracle_result(opts, src, workdir, env, seed)
            res["oracle"] = o
            if not (o[0] == d[0] and (d[0] != 0 or o[1] == d[1])):
                return (seed, {"oracle_diff": o}, res)
        return (seed, None, res)
    detail = {"direct": d, "ssa": s}
    if opts.oracle:
        o = oracle_result(opts, src, workdir, env, seed)
        detail["oracle"] = o
        res["oracle"] = o
    return (seed, detail, res)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="stmt_diff_",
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
            if detail.get("oracle_diff"):
                print("seed %d: ORACLE-DIFF  direct == ssa, both differ from the oracle" % seed)
                report_oracle_diff(seed, res, keep)
                continue
            print("seed %d: DIVERGE" % seed)
            report_divergence(seed, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d diverged (work dir %s)" % (
        done, opts.sweep, done - bad, bad, keep))
    return 1 if bad else 0


def first_diff_entries(a, b):
    for i in range(min(len(a), len(b))):
        if a[i] != b[i]:
            return i, a[i], b[i]
    if len(a) != len(b):
        i = min(len(a), len(b))
        return i, (a[i] if i < len(a) else "<missing>"), (b[i] if i < len(b) else "<missing>")
    return None


def save_out(path, out):
    text = out[1] if isinstance(out[1], str) else ""
    if out[0] == "build-fail":
        text = out[2] if isinstance(out[2], str) else text
    with open(path, "w") as f:
        f.write(text)


def report_divergence(seed, detail, res, keep):
    d, s = res["direct"], res["ssa"]
    if d[0] != s[0]:
        print("  exit codes direct=%r ssa=%r" % (d[0], s[0]))
    else:
        diff = first_diff_entries(d[1].splitlines(), s[1].splitlines())
        if diff:
            print("  first stdout diff at line %d:\n    direct: %s\n    ssa:    %s" % diff)
        else:
            print("  stderr differs: direct=%r ssa=%r" % (d[2][-300:], s[2][-300:]))
    if d[0] == "build-fail" or s[0] == "build-fail":
        for name, out in (("direct", d), ("ssa", s)):
            if out[0] == "build-fail":
                print("  %s build error: %r" % (name, out[2][-800:]))
    o = detail.get("oracle")
    if o is not None:
        for name, out in (("direct", d), ("ssa", s)):
            if o[0] == 0 and out[0] == 0:
                do = first_diff_entries(out[1].splitlines(), o[1].splitlines())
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
            save_out(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), out)
    print("  program kept at %s" % path)


def report_oracle_diff(seed, res, keep):
    d, o = res["direct"], res["oracle"]
    if d[0] != o[0]:
        print("  exit codes direct=%r oracle=%r" % (d[0], o[0]))
    else:
        diff = first_diff_entries(d[1].splitlines(), o[1].splitlines())
        if diff:
            print("  first stdout diff at line %d:\n    direct: %s\n    oracle: %s" % diff)
        else:
            print("  stderr differs: direct=%r oracle=%r" % (d[2][-300:], o[2][-300:]))
    path = os.path.join(keep, "seed_%d.odin" % seed)
    for name in ("direct", "ssa", "oracle"):
        out = res.get(name)
        if out is not None:
            save_out(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), out)
    print("  program kept at %s" % path)


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    # Each statement is preceded by a `// op` marker the generator emits;
    # dropping whole blocks keeps the file valid Odin (every dropped range is
    # one complete, brace-balanced statement).
    starts = [i for i, l in enumerate(lines) if l.strip() == "// op"]
    workdir = tempfile.mkdtemp(prefix="stmt_min_",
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
        if opts.oracle:
            # Shared divergence: both backends agree with each other but not
            # with the reference compiler (a frontend bug).
            if d[0] != s[0] or (d[0] == 0 and d[1] != s[1]):
                return False
            oout = os.path.join(workdir, "min_oracle")
            code, so, se = run_cmd([opts.oracle, "build", path, "-file", "-out:" + oout],
                                  opts.build_timeout, env)
            if code != 0:
                return False
            o = run_cmd([oout], opts.run_timeout, env)
            return o[0] != d[0] or (d[0] == 0 and o[1] != d[1])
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
                    help="also compare every non-diverging seed against the oracle "
                         "(catches frontend bugs shared by both backends)")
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
