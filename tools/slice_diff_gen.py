#!/usr/bin/env python3
"""Deterministic slice / dynamic-array differential generator for the odinc backends.

Emits Odin programs that run long operation sequences over slices and dynamic
arrays of five element categories: int, a padded struct, string, u128 and a
zero-sized struct.  The program for a seed is fully deterministic (a local
splitmix64 PRNG, independent of Python's random module), so a failed sweep can
be re-run with just its seed.

Every operation is followed by a printed header digest (len, and for
containers that support it cap, the cap >= len invariant, the nil flag and an
order-independent element digest), so a direct/SSA divergence points at the
first operation that disagrees.

Shapes exercised (all defined behaviour; shapes the oracle rejects or that are
undefined are not emitted, see docs/slice_diff.md):

- dynamic arrays: make with len/cap/allocator, append (single, multiple,
  spread, self-spread), resize grow/shrink, shrink, reserve, clear, pop,
  pop_safe, pop_front, ordered_remove, unordered_remove, remove_range, element
  reads/writes, header copies, views, loops (index, by value, by reference),
  delete + remake, passing by value and by pointer;
- fixed-capacity dynamic arrays [dynamic; N]: append within capacity, append
  when full (dropped by the runtime), spread that only partially fits, resize
  clamped to the capacity, clear, loops;
- slices: make, slices of arrays and of slices at arbitrary bounds (full,
  empty at the front/end, mid), header copies, writes through sub-slices,
  pointer offsets, copy, loops, passing by value and by pointer, a view taken
  before a non-reallocating append (reserve first, so the old view stays
  valid);
- nested dynamic arrays, dynamic arrays in structs, maps with dynamic-array
  values, and a custom arena allocator passed to make.

usage:
  tools/slice_diff_gen.py --seed 12                # print the program
  tools/slice_diff_gen.py --sweep 0 --count 500 --jobs 2 --oracle /path/to/odin
  tools/slice_diff_gen.py --minimize prog.odin      # ddmin a diverging program

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout and compares stdout and exit
code.  With --oracle the official compiler also builds and runs every program,
so each seed is classified three ways.  Pass --odin-root (or export ODIN_ROOT)
so the generated programs can import core:fmt and core:mem.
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


# -- element categories -----------------------------------------------------
#
# Each category knows its Odin type, a value constructor body (from an int
# index), the zero value, whether it is zero-sized, the per-element digest
# lines and the loop mutation lines.  The constructors become
# `val_<cat> :: proc(i: int) -> <type>` and the digests `ed_<cat>` (one
# element) / `dig_<cat>` (a slice).

ELEM = {
    "int": {
        "typ": "int",
        "val": ["return i * 37 - 11"],
        "zero": "0",
        "zst": False,
        "ed": ["h = h * 0x100000001b3 ~ u64(x)"],
        "mut": ["x = x * 3 + 1"],
    },
    "st": {
        "typ": "ST",
        "val": ["return ST{a = i64(i) * -3, b = u8(i), c = i32(i * 7)}"],
        "zero": "ST{}",
        "zst": False,
        "ed": [
            "h = h * 0x100000001b3 ~ dh_u64(u64(x.a))",
            "h = h * 0x100000001b3 ~ u64(x.b)",
            "h = h * 0x100000001b3 ~ dh_u64(u64(x.c))",
        ],
        "mut": ["x.a += 1", "x.b = u8((int(x.b) + 3) & 0xff)", "x.c -= 2"],
    },
    "str": {
        "typ": "string",
        "val": ["return strs[i % len(strs)]"],
        "zero": '""',
        "zst": False,
        "ed": [
            "for c in x { h = (h ~ u64(c)) * 0x100000001b3 }",
            "h ~= 0x9e3779b97f4a7c15",
        ],
        "mut": ["x = strs[(len(x) + 1) % len(strs)]"],
    },
    "u128": {
        "typ": "u128",
        "val": ["return (u128(i) * 0x10000000100000001) + (u128(i + 1) << 64)"],
        "zero": "0",
        "zst": False,
        "ed": ["h = h * 0x100000001b3 ~ u64(x)", "h = h * 0x100000001b3 ~ u64(x >> 64)"],
        "mut": ["x = x * 3 + 1"],
    },
    "zs": {
        "typ": "ZS",
        "val": ["return ZS{}"],
        "zero": "ZS{}",
        "zst": True,
        "ed": [],
        "mut": ["x = ZS{}"],
    },
}


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.lines = []
        self.tmp = 0
        self.cat = None
        self.fc_n = 0
        self.containers = []

    # -- emission helpers ---------------------------------------------------
    def add(self, line=""):
        self.lines.append(line)

    def next_tmp(self):
        n = self.tmp
        self.tmp += 1
        return "t%d" % n

    def ind(self, n):
        return "\t" * n

    def elem(self):
        return ELEM[self.cat]

    def typ(self):
        return self.elem()["typ"]

    def val(self, i):
        return "val_%s(%s)" % (self.cat, i)

    def ed(self, x):
        return "ed_%s(%s)" % (self.cat, x)

    def dig(self, s):
        return "dig_%s(%s)" % (self.cat, s)

    # -- program ------------------------------------------------------------
    def gen(self):
        rng = self.rng
        self.add("// generated by tools/slice_diff_gen.py --seed %d" % self.seed)
        self.add("package main")
        self.add("")
        self.add('import "core:fmt"')
        self.add('import "core:mem"')
        self.add("")
        self.cat = rng.choice(list(ELEM))
        self.fc_n = 2 + rng.range(5)
        self.arr_n = 6 + rng.range(6)
        self.flag_dd = rng.range(2) == 0
        self.flag_h = rng.range(2) == 0
        self.flag_m = rng.range(2) == 0
        self.flag_arena = rng.range(3) != 0
        self.emit_prelude()
        self.emit_helpers()
        self.add("main :: proc() {")
        self.add("\tobs: u64")
        self.emit_setup()
        for b in range(6):
            self.emit_batch(b)
        self.emit_final()
        self.add("}")
        return "\n".join(self.lines) + "\n"

    def emit_prelude(self):
        cat = self.cat
        if cat == "st":
            self.add("ST :: struct { a: i64, b: u8, c: i32 }")
        if cat == "zs":
            self.add("ZS :: struct {}")
        if self.flag_h:
            self.add("H :: struct { d: [dynamic]int, tag: int }")
        if cat == "str":
            self.add('strs := [4]string{"alpha", "beta", "gamma", "delta"}')
        self.add("")
        self.add("dh_u64 :: proc(x: u64) -> u64 {")
        self.add("\treturn x * 0x9e3779b97f4a7c15 ~ (x >> 29)")
        self.add("}")
        self.add("")
        self.add("val_%s :: proc(i: int) -> %s {" % (cat, self.typ()))
        for line in self.elem()["val"]:
            self.add("\t" + line)
        self.add("}")
        self.add("ed_%s :: proc(x: %s) -> u64 {" % (cat, self.typ()))
        self.add("\th := u64(0)")
        for line in self.elem()["ed"]:
            self.add("\t" + line)
        self.add("\treturn h")
        self.add("}")
        self.add("dig_%s :: proc(s: []%s) -> u64 {" % (cat, self.typ()))
        self.add("\th := u64(0)")
        self.add("\tfor x in s {")
        self.add("\t\th = h * 0x100000001b3 ~ ed_%s(x)" % cat)
        self.add("\t}")
        self.add("\treturn h")
        self.add("}")
        if cat != "int":
            self.add("dig_int :: proc(s: []int) -> u64 {")
            self.add("\th := u64(0)")
            self.add("\tfor x in s { h = h * 0x100000001b3 ~ u64(x) }")
            self.add("\treturn h")
            self.add("}")
        self.add("")

    def emit_helpers(self):
        cat = self.cat
        zst = self.elem()["zst"]
        # show helpers: one line per container kind
        self.add("show_d :: proc(tag: string, d: [dynamic]" + self.typ() + ") {")
        if zst:
            self.add('\tfmt.printf("  d %s len=%d cap=%d nil=%v dig=%016x\\n", tag, len(d), cap(d), d == nil, ' + self.dig("d[:]") + ')')
        else:
            self.add('\tfmt.printf("  d %s len=%d cap=%d ok=%v nil=%v dig=%016x\\n", tag, len(d), cap(d), cap(d) >= len(d), d == nil, ' + self.dig("d[:]") + ')')
        self.add("}")
        self.add("show_f :: proc(tag: string, f: ^[dynamic; %d]%s) {" % (self.fc_n, self.typ()))
        if zst:
            self.add('\tfmt.printf("  f %s len=%d cap=%d dig=%016x\\n", tag, len(f^), cap(f^), ' + self.dig("f^[:]") + ')')
        else:
            self.add('\tfmt.printf("  f %s len=%d cap=%d ok=%v dig=%016x\\n", tag, len(f^), cap(f^), cap(f^) >= len(f^), ' + self.dig("f^[:]") + ')')
        self.add("}")
        self.add("show_s :: proc(tag: string, s: []" + self.typ() + ") {")
        if zst:
            self.add('\tfmt.printf("  s %s len=%d nil=%v dig=%016x\\n", tag, len(s), s == nil, ' + self.dig("s") + ')')
        else:
            self.add('\tfmt.printf("  s %s len=%d nil=%v algn=%v dig=%016x\\n", tag, len(s), s == nil, uintptr(raw_data(s)) % uintptr(align_of(' + self.typ() + ')) == 0, ' + self.dig("s") + ')')
        self.add("}")
        if self.flag_dd:
            self.add("show_dd :: proc(tag: string, dd: [dynamic][dynamic]int) {")
            self.add("\th: u64")
            self.add("\tfor v in dd {")
            self.add("\t\th = h * 31 + dig_int(v[:]) ~ u64(len(v)) ~ (u64(cap(v)) << 17)")
            self.add("\t}")
            self.add('\tfmt.printf("  dd %s len=%d cap=%d dig=%016x\\n", tag, len(dd), cap(dd), h)')
            self.add("}")
        if self.flag_h:
            self.add("show_h :: proc(tag: string, h: H) {")
            self.add('\tfmt.printf("  h %s tag=%d len=%d cap=%d dig=%016x\\n", tag, h.tag, len(h.d), cap(h.d), dig_int(h.d[:]))')
            self.add("}")
        if self.flag_m:
            self.add("show_m :: proc(tag: string, m: map[int][dynamic]int) {")
            self.add("\th, x: u64")
            self.add("\tfor k, v in m {")
            self.add("\t\te := dh_u64(u64(k)) ~ dig_int(v[:]) ~ u64(len(v))")
            self.add("\t\th += e")
            self.add("\t\tx ~= e")
            self.add("\t}")
            self.add('\tfmt.printf("  m %s entries=%d dig=%016x %016x\\n", tag, len(m), h, x)')
            self.add("}")
            self.add("show_ms :: proc(tag: string, ms: map[int][]" + self.typ() + ") {")
            self.add("\th, x: u64")
            self.add("\tfor k, v in ms {")
            self.add("\t\te := dh_u64(u64(k)) ~ " + self.dig("v") + " ~ u64(len(v))")
            self.add("\t\th += e")
            self.add("\t\tx ~= e")
            self.add("\t}")
            self.add('\tfmt.printf("  ms %s entries=%d dig=%016x %016x\\n", tag, len(ms), h, x)')
            self.add("}")
        # by-value / by-pointer helpers for the dynamic array and the slice
        self.add("byval_da :: proc(v: [dynamic]%s) -> u64 {" % self.typ())
        self.add("\tw := v")
        self.add("\t// Only append while the copy has spare capacity: growing a")
        self.add("\t// header copy reallocates and frees the buffer shared with v, so")
        self.add("\t// a later delete(v) would double free.")
        self.add("\tif cap(w) > len(w) {")
        self.add("\t\tappend(&w, %s)" % self.val("77"))
        self.add("\t}")
        self.add("\tif len(w) > 0 { w[0] = %s }" % self.val("88"))
        self.add("\treturn u64(len(v)) ~ (%s << 32) ~ u64(len(w)) ~ (%s)" % (self.dig("v[:]"), self.dig("w[:]")))
        self.add("}")
        self.add("byptr_da :: proc(p: ^[dynamic]%s) -> u64 {" % self.typ())
        self.add("\tappend(p, %s)" % self.val("99"))
        self.add("\tif len(p^) > 1 { p[1] = %s }" % self.val("111"))
        self.add("\treturn u64(len(p^)) ~ (%s)" % self.dig("p^[:]"))
        self.add("}")
        self.add("byval_sl :: proc(v: []%s) -> u64 {" % self.typ())
        self.add("\tif len(v) > 0 { v[0] = %s }" % self.val("66"))
        self.add("\tu := v")
        self.add("\treturn u64(len(u)) ~ (%s)" % self.dig("u"))
        self.add("}")
        self.add("byptr_sl :: proc(p: ^[]%s) -> u64 {" % self.typ())
        self.add("\tif len(p^) > 0 { p^ = p^[1:] }")
        self.add("\treturn u64(len(p^)) ~ (%s)" % self.dig("p^"))
        self.add("}")
        self.add("")

    def emit_setup(self):
        rng = self.rng
        cat = self.cat
        # dynamic array
        init = rng.range(4)
        if init == 0:
            self.add("\td: [dynamic]%s" % self.typ())
        elif init == 1:
            self.add("\td := make([dynamic]%s)" % self.typ())
            for _ in range(1 + rng.range(3)):
                self.add("\tappend(&d, %s)" % self.val(rng.range(50)))
        elif init == 2:
            ln = rng.range(4)
            self.add("\td := make([dynamic]%s, %d, %d)" % (self.typ(), ln, ln + 4 + rng.range(8)))
        else:
            self.add("\td := make([dynamic]%s, 0, %d)" % (self.typ(), 1 + rng.range(6)))
            for _ in range(2 + rng.range(4)):
                self.add("\tappend(&d, %s)" % self.val(rng.range(50)))
        # fixed capacity
        self.add("\tf: [dynamic; %d]%s" % (self.fc_n, self.typ()))
        for _ in range(rng.range(self.fc_n)):
            self.add("\tappend(&f, %s)" % self.val(rng.range(50)))
        # array + slice over it
        self.add("\ta: [%d]%s" % (self.arr_n, self.typ()))
        self.add("\tfor i in 0 ..< len(a) { a[i] = %s }" % self.val("i"))
        lo = rng.range(self.arr_n)
        self.add("\ts := a[%d:]" % lo)
        # optionally a made slice instead (then s is deletable)
        self.made_slice = rng.range(2) == 0
        if self.made_slice:
            self.add("\tsm := make([]%s, %d)" % (self.typ(), 1 + rng.range(8)))
            for i in range(0, 4):
                self.add("\tif %d < len(sm) { sm[%d] = %s }" % (i, i, self.val(str(i))))
        if self.flag_dd:
            self.add("\tdd: [dynamic][dynamic]int")
            for _ in range(1 + rng.range(3)):
                ln = rng.range(4)
                self.add("\tappend(&dd, make([dynamic]int, %d, %d))" % (ln, ln + 2 + rng.range(6)))
        if self.flag_h:
            self.add("\th: H")
            self.add("\tappend(&h.d, 5)")
            self.add("\th.tag = %d" % rng.range(100))
        if self.flag_m:
            self.add("\tm: map[int][dynamic]int")
            for _ in range(1 + rng.range(3)):
                k = rng.range(20)
                ln = rng.range(3)
                self.add("\tm[%d] = make([dynamic]int, %d, %d)" % (k, ln, ln + 2 + rng.range(5)))
                self.add("\tfor i in 0 ..< len(m[%d]) { m[%d][i] = i * 11 + %d }" % (k, k, rng.range(9)))
            self.add("\tms: map[int][]%s" % self.typ())
            for _ in range(1 + rng.range(3)):
                k = rng.range(20)
                lo = rng.range(self.arr_n)
                self.add("\tms[%d] = a[%d:%d]" % (k, lo, min(self.arr_n, lo + 1 + rng.range(4))))
        self.add("")

    # -- batches ------------------------------------------------------------
    def emit_batch(self, b):
        rng = self.rng
        kinds = ["d", "f", "s"]
        if self.made_slice:
            kinds.append("sm")
        if self.flag_dd:
            kinds.append("dd")
        if self.flag_h:
            kinds.append("h")
        if self.flag_m:
            kinds.append("m")
        self.add("\t// batch %d" % b)
        for _ in range(3 + rng.range(3)):
            kind = rng.choice(kinds)
            getattr(self, "op_" + kind)()

    def op_marker(self):
        self.add("\t// op")

    # -- dynamic array ops --------------------------------------------------
    def op_d(self):
        rng = self.rng
        menu = ["append1", "append1", "append3", "spread", "selfspread", "resize_up",
                "resize_down", "shrink", "reserve", "clear", "pop", "popsafe",
                "popfront", "ordremove", "unordremove", "removerange", "write",
                "read", "view", "hdr", "loopidx", "loopref", "loopval", "byval",
                "byptr", "nilremake", "delremake"]
        op = rng.choice(menu)
        getattr(self, "op_d_" + op)()

    def op_d_append1(self):
        self.op_marker()
        self.add("\tappend(&d, %s)" % self.val(self.rng.range(50)))
        self.add("\tshow_d(\"app1\", d)")

    def op_d_append3(self):
        r = self.rng
        self.op_marker()
        self.add("\tappend(&d, %s, %s, %s)" % (self.val(r.range(50)), self.val(r.range(50)), self.val(r.range(50))))
        self.add("\tshow_d(\"app3\", d)")

    def op_d_spread(self):
        r = self.rng
        n = 1 + r.range(4)
        vals = ", ".join(self.val(r.range(50)) for _ in range(n))
        self.op_marker()
        self.add("\t{")
        self.add("\t\ttmp := []%s{%s}" % (self.typ(), vals))
        self.add("\t\tappend(&d, ..tmp)")
        self.add("\t}")
        self.add("\tshow_d(\"spread\", d)")

    def op_d_selfspread(self):
        self.op_marker()
        self.add("\tif len(d) <= 24 {")
        self.add("\t\tappend(&d, ..d[:])")
        self.add("\t}")
        self.add("\tshow_d(\"selfspread\", d)")

    def op_d_resize_up(self):
        n = 1 + self.rng.range(5)
        self.op_marker()
        self.add("\tresize(&d, len(d) + %d)" % n)
        self.add("\tshow_d(\"resize_up\", d)")

    def op_d_resize_down(self):
        n = 1 + self.rng.range(5)
        self.op_marker()
        self.add("\tresize(&d, max(0, len(d) - %d))" % n)
        self.add("\tshow_d(\"resize_down\", d)")

    def op_d_shrink(self):
        self.op_marker()
        self.add("\tshrink(&d)")
        self.add("\tshow_d(\"shrink\", d)")

    def op_d_reserve(self):
        n = self.rng.choice([0, 1, 5, 16, 64, 200])
        self.op_marker()
        self.add("\treserve(&d, %d)" % n)
        self.add("\tshow_d(\"reserve\", d)")

    def op_d_clear(self):
        self.op_marker()
        self.add("\tclear(&d)")
        self.add("\tshow_d(\"clear\", d)")

    def op_d_pop(self):
        self.op_marker()
        self.add("\tif len(d) > 0 {")
        self.add("\t\tv := pop(&d)")
        self.add("\t\tobs ~= %s" % self.ed("v"))
        self.add("\t}")
        self.add("\tshow_d(\"pop\", d)")

    def op_d_popsafe(self):
        self.op_marker()
        self.add("\t{")
        self.add("\t\tv, ok := pop_safe(&d)")
        self.add("\t\tobs ~= %s ~ (u64(ok) << 8)" % self.ed("v"))
        self.add("\t}")
        self.add("\tshow_d(\"popsafe\", d)")

    def op_d_popfront(self):
        self.op_marker()
        self.add("\tif len(d) > 0 {")
        self.add("\t\tv := pop_front(&d)")
        self.add("\t\tobs ~= %s" % self.ed("v"))
        self.add("\t}")
        self.add("\tshow_d(\"popfront\", d)")

    def op_d_ordremove(self):
        i = self.rng.range(7)
        self.op_marker()
        self.add("\tif len(d) > 0 {")
        self.add("\t\tordered_remove(&d, %d %% len(d))" % i)
        self.add("\t}")
        self.add("\tshow_d(\"ordremove\", d)")

    def op_d_unordremove(self):
        i = self.rng.range(7)
        self.op_marker()
        self.add("\tif len(d) > 0 {")
        self.add("\t\tunordered_remove(&d, %d %% len(d))" % i)
        self.add("\t}")
        self.add("\tshow_d(\"unordremove\", d)")

    def op_d_removerange(self):
        i = self.rng.range(5)
        self.op_marker()
        self.add("\tif len(d) > 0 {")
        self.add("\t\tlo := %d %% len(d)" % i)
        self.add("\t\thi := min(len(d), lo + 1 + %d)" % self.rng.range(3))
        self.add("\t\tremove_range(&d, lo, hi)")
        self.add("\t}")
        self.add("\tshow_d(\"removerange\", d)")

    def op_d_write(self):
        i = self.rng.range(9)
        self.op_marker()
        self.add("\tif len(d) > 0 {")
        self.add("\t\td[%d %% len(d)] = %s" % (i, self.val(self.rng.range(50))))
        self.add("\t}")
        self.add("\tshow_d(\"write\", d)")

    def op_d_read(self):
        i = self.rng.range(9)
        self.op_marker()
        self.add("\tif len(d) > 0 {")
        self.add("\t\tobs ~= %s" % self.ed("d[%d %% len(d)]" % i))
        self.add("\t}")
        self.add("\tshow_d(\"read\", d)")

    def op_d_view(self):
        i = self.rng.range(9)
        self.op_marker()
        self.add("\t{")
        self.add("\t\tv := d[:]")
        self.add("\t\tobs ~= u64(len(v)) ~ (%s)" % self.dig("v"))
        self.add("\t\tif len(v) > 0 {")
        self.add("\t\t\tv[%d %% len(v)] = %s" % (i, self.val(self.rng.range(50))))
        self.add("\t\t}")
        self.add("\t\tobs ~= (%s)" % self.dig("v"))
        self.add("\t}")
        self.add("\tshow_d(\"view\", d)")

    def op_d_hdr(self):
        self.op_marker()
        self.add("\t{")
        self.add("\t\tw := d")
        self.add("\t\tobs ~= u64(len(w)) ~ (u64(cap(w)) << 8) ~ (u64(w == nil) << 16)")
        self.add("\t\tif len(w) > 0 { obs ~= %s }" % self.ed("w[0]"))
        self.add("\t}")
        self.add("\tshow_d(\"hdr\", d)")

    def op_d_loopidx(self):
        self.op_marker()
        self.add("\tfor i in 0 ..< len(d) {")
        self.add("\t\td[i] = %s" % self.val("i"))
        self.add("\t}")
        self.add("\tshow_d(\"loopidx\", d)")

    def op_d_loopref(self):
        self.op_marker()
        self.add("\tfor &x in d {")
        for line in self.elem()["mut"]:
            self.add("\t\t" + line)
        self.add("\t}")
        self.add("\tshow_d(\"loopref\", d)")

    def op_d_loopval(self):
        self.op_marker()
        self.add("\tfor x in d { obs ~= %s }" % self.ed("x"))
        self.add("\tshow_d(\"loopval\", d)")

    def op_d_byval(self):
        self.op_marker()
        self.add("\tobs ~= byval_da(d)")
        self.add("\tshow_d(\"byval\", d)")

    def op_d_byptr(self):
        self.op_marker()
        self.add("\tobs ~= byptr_da(&d)")
        self.add("\tshow_d(\"byptr\", d)")

    def op_d_nilremake(self):
        self.op_marker()
        self.add("\tdelete(d)")
        self.add("\td = nil")
        self.add("\tshow_d(\"nilremake\", d)")

    def op_d_delremake(self):
        r = self.rng
        self.op_marker()
        self.add("\tdelete(d)")
        ln = r.range(3)
        self.add("\td = make([dynamic]%s, %d, %d)" % (self.typ(), ln, ln + 2 + r.range(6)))
        self.add("\tshow_d(\"delremake\", d)")

    # -- fixed capacity ops -------------------------------------------------
    def op_f(self):
        rng = self.rng
        menu = ["append1", "append1", "append3", "spread", "resize_up", "resize_down",
                "clear", "write", "read", "loopidx", "loopref", "loopval"]
        getattr(self, "op_f_" + rng.choice(menu))()

    def op_f_append1(self):
        self.op_marker()
        self.add("\tappend(&f, %s)" % self.val(self.rng.range(50)))
        self.add("\tshow_f(\"app1\", &f)")

    def op_f_append3(self):
        r = self.rng
        self.op_marker()
        self.add("\tappend(&f, %s, %s, %s)" % (self.val(r.range(50)), self.val(r.range(50)), self.val(r.range(50))))
        self.add("\tshow_f(\"app3\", &f)")

    def op_f_spread(self):
        r = self.rng
        n = self.fc_n + 2
        vals = ", ".join(self.val(r.range(50)) for _ in range(n))
        self.op_marker()
        self.add("\t{")
        self.add("\t\ttmp := []%s{%s}" % (self.typ(), vals))
        self.add("\t\tappend(&f, ..tmp)")
        self.add("\t}")
        self.add("\tshow_f(\"spread\", &f)")

    def op_f_resize_up(self):
        self.op_marker()
        self.add("\tresize(&f, len(f) + %d)" % (1 + self.rng.range(4)))
        self.add("\tshow_f(\"resize_up\", &f)")

    def op_f_resize_down(self):
        self.op_marker()
        self.add("\tresize(&f, max(0, len(f) - %d))" % (1 + self.rng.range(4)))
        self.add("\tshow_f(\"resize_down\", &f)")

    def op_f_clear(self):
        self.op_marker()
        self.add("\tclear(&f)")
        self.add("\tshow_f(\"clear\", &f)")

    def op_f_write(self):
        i = self.rng.range(9)
        self.op_marker()
        self.add("\tif len(f) > 0 {")
        self.add("\t\tf[%d %% len(f)] = %s" % (i, self.val(self.rng.range(50))))
        self.add("\t}")
        self.add("\tshow_f(\"write\", &f)")

    def op_f_read(self):
        i = self.rng.range(9)
        self.op_marker()
        self.add("\tif len(f) > 0 {")
        self.add("\t\tobs ~= %s" % self.ed("f[%d %% len(f)]" % i))
        self.add("\t}")
        self.add("\tshow_f(\"read\", &f)")

    def op_f_loopidx(self):
        self.op_marker()
        self.add("\tfor i in 0 ..< len(f) {")
        self.add("\t\tf[i] = %s" % self.val("i"))
        self.add("\t}")
        self.add("\tshow_f(\"loopidx\", &f)")

    def op_f_loopref(self):
        self.op_marker()
        self.add("\tfor &x in f {")
        for line in self.elem()["mut"]:
            self.add("\t\t" + line)
        self.add("\t}")
        self.add("\tshow_f(\"loopref\", &f)")

    def op_f_loopval(self):
        self.op_marker()
        self.add("\tfor x in f { obs ~= %s }" % self.ed("x"))
        self.add("\tshow_f(\"loopval\", &f)")

    # -- slice ops ----------------------------------------------------------
    def op_s(self):
        rng = self.rng
        menu = ["sub", "subwrite", "reslice", "full_empty", "hdr", "copyin",
                "loopidx", "loopref", "loopval", "byval", "byptr", "reserved_view",
                "overlap"]
        getattr(self, "op_s_" + rng.choice(menu))()

    def slice_bounds(self, base):
        lo = self.rng.range(7)
        span = self.rng.range(5)
        self.add("\t{")
        self.add("\t\tlo := %d %% (len(%s) + 1)" % (lo, base))
        self.add("\t\thi := lo + %d %% (len(%s) - lo + 1)" % (span, base))

    def op_s_sub(self):
        self.op_marker()
        self.slice_bounds("s")
        self.add("\t\tt := s[lo:hi]")
        self.add("\t\tobs ~= u64(len(t)) ~ (%s)" % self.dig("t"))
        if not self.elem()["zst"]:
            self.add("\t\tif len(t) > 0 {")
            self.add("\t\t\tobs ~= u64(uintptr(raw_data(t)) - uintptr(raw_data(s))) / u64(size_of(%s))" % self.typ())
            self.add("\t\t\tobs ~= u64(&t[0] == &s[lo])")
            self.add("\t\t}")
        self.add("\t}")
        self.add("\tshow_s(\"sub\", s)")

    def op_s_subwrite(self):
        self.op_marker()
        self.slice_bounds("s")
        self.add("\t\tt := s[lo:hi]")
        self.add("\t\tif len(t) > 0 {")
        self.add("\t\t\tt[0] = %s" % self.val(self.rng.range(50)))
        self.add("\t\t\tt[len(t) - 1] = %s" % self.val(self.rng.range(50)))
        self.add("\t\t\tobs ~= %s" % self.ed("t[0]"))
        self.add("\t\t}")
        self.add("\t\tobs ~= (%s)" % self.dig("t"))
        self.add("\t}")
        self.add("\tshow_s(\"subwrite\", s)")

    def op_s_reslice(self):
        self.op_marker()
        self.add("\tif len(s) > 0 {")
        self.add("\t\ts = s[1:]")
        self.add("\t}")
        self.add("\tshow_s(\"reslice\", s)")

    def op_s_full_empty(self):
        self.op_marker()
        self.add("\t{")
        self.add("\t\tfull := s[0:len(s)]")
        self.add("\t\tfront := s[0:0]")
        self.add("\t\tback := s[len(s):]")
        self.add("\t\tobs ~= u64(len(full)) ~ u64(len(front)) ~ u64(len(back))")
        self.add("\t\tobs ~= (%s) ~ (%s)" % (self.dig("full"), self.dig("back")))
        self.add("\t}")
        self.add("\tshow_s(\"full_empty\", s)")

    def op_s_hdr(self):
        self.op_marker()
        self.add("\t{")
        self.add("\t\tw := s")
        self.add("\t\tw = w[:len(w)]")
        self.add("\t\tobs ~= u64(len(w)) ~ (u64(w == nil) << 8)")
        self.add("\t\tobs ~= (%s)" % self.dig("w"))
        self.add("\t}")
        self.add("\tshow_s(\"hdr\", s)")

    def op_s_copyin(self):
        self.op_marker()
        self.add("\t{")
        self.add("\t\tsrc := []%s{%s, %s, %s}" % (self.typ(), self.val("1"), self.val("2"), self.val("3")))
        self.add("\t\tn := copy(s, src)")
        self.add("\t\tobs ~= u64(n) ~ (%s)" % self.dig("s"))
        self.add("\t}")
        self.add("\tshow_s(\"copyin\", s)")

    def op_s_overlap(self):
        # copy explicitly allows the source and destination to overlap
        # (memmove), so a shifted self-copy is defined.
        self.op_marker()
        self.add("\tif len(s) >= 2 {")
        self.add("\t\tn := copy(s[1:], s[:len(s) - 1])")
        self.add("\t\tobs ~= u64(n) ~ (%s)" % self.dig("s"))
        self.add("\t}")
        self.add("\tshow_s(\"overlap\", s)")

    def op_s_loopidx(self):
        self.op_marker()
        self.add("\tfor i in 0 ..< len(s) {")
        self.add("\t\ts[i] = %s" % self.val("i"))
        self.add("\t}")
        self.add("\tshow_s(\"loopidx\", s)")

    def op_s_loopref(self):
        self.op_marker()
        self.add("\tfor &x in s {")
        for line in self.elem()["mut"]:
            self.add("\t\t" + line)
        self.add("\t}")
        self.add("\tshow_s(\"loopref\", s)")

    def op_s_loopval(self):
        self.op_marker()
        self.add("\tfor x, i in s { obs ~= %s ~ u64(i) }" % self.ed("x"))
        self.add("\tshow_s(\"loopval\", s)")

    def op_s_byval(self):
        self.op_marker()
        self.add("\tobs ~= byval_sl(s)")
        self.add("\tshow_s(\"byval\", s)")

    def op_s_byptr(self):
        self.op_marker()
        self.add("\tobs ~= byptr_sl(&s)")
        self.add("\tshow_s(\"byptr\", s)")

    def op_s_reserved_view(self):
        # A view taken before an append that cannot reallocate (reserve first):
        # the view's storage stays valid, so reading/writing through it is
        # defined.  The view is dropped at the end of the block, before any
        # later growth of d could free its storage.
        i = self.rng.range(9)
        self.op_marker()
        self.add("\t{")
        self.add("\t\treserve(&d, cap(d) + 16)")
        self.add("\t\tv := d[:]")
        self.add("\t\tappend(&d, %s)" % self.val(self.rng.range(50)))
        self.add("\t\tif len(v) > 0 {")
        self.add("\t\t\tv[%d %% len(v)] = %s" % (i, self.val(self.rng.range(50))))
        self.add("\t\t}")
        self.add("\t\tobs ~= u64(len(v)) ~ (%s)" % self.dig("v"))
        self.add("\t}")
        self.add("\tshow_d(\"reserved_view\", d)")

    # -- made slice ops -----------------------------------------------------
    def op_sm(self):
        rng = self.rng
        # No byptr here: it would reslice sm and the cleanup delete(sm) would
        # then free a middle pointer (undefined behaviour).
        menu = ["sub", "hdr", "copyin", "loopval", "byval"]
        op = rng.choice(menu)
        self.op_marker()
        if op == "sub":
            self.slice_bounds("sm")
            self.add("\t\tt := sm[lo:hi]")
            self.add("\t\tobs ~= u64(len(t)) ~ (%s)" % self.dig("t"))
            self.add("\t}")
        elif op == "hdr":
            self.add("\t{")
            self.add("\t\tw := sm")
            self.add("\t\tobs ~= u64(len(w)) ~ (u64(w == nil) << 8)")
            self.add("\t\tobs ~= (%s)" % self.dig("w"))
            self.add("\t}")
        elif op == "copyin":
            self.add("\t{")
            self.add("\t\tn := copy(sm, s)")
            self.add("\t\tobs ~= u64(n) ~ (%s)" % self.dig("sm"))
            self.add("\t}")
        elif op == "loopval":
            self.add("\tfor x in sm { obs ~= %s }" % self.ed("x"))
        elif op == "byval":
            self.add("\tobs ~= byval_sl(sm)")
        self.add("\tshow_s(\"sm\", sm)")

    # -- nested dynamic array ops -------------------------------------------
    def op_dd(self):
        rng = self.rng
        menu = ["push", "write", "append_elem", "resize", "loop", "del_inner", "hdr"]
        op = rng.choice(menu)
        self.op_marker()
        if op == "push":
            ln = rng.range(4)
            self.add("\tappend(&dd, make([dynamic]int, %d, %d))" % (ln, ln + 2 + rng.range(8)))
        elif op == "write":
            self.add("\tif len(dd) > 0 && len(dd[0]) > 0 {")
            self.add("\t\tdd[0][%d %% len(dd[0])] = %d" % (rng.range(9), rng.range(1000)))
            self.add("\t}")
        elif op == "append_elem":
            self.add("\tif len(dd) > 0 {")
            self.add("\t\tappend(&dd[0], %d)" % rng.range(100))
            self.add("\t}")
        elif op == "resize":
            self.add("\tif len(dd) > 0 {")
            self.add("\t\tresize(&dd[0], %d)" % rng.range(8))
            self.add("\t}")
        elif op == "loop":
            self.add("\tfor inner in dd { obs ~= dig_int(inner[:]) ~ u64(len(inner)) }")
        elif op == "del_inner":
            self.add("\tif len(dd) > 0 {")
            self.add("\t\tdelete(dd[0])")
            ln = rng.range(3)
            self.add("\t\tdd[0] = make([dynamic]int, %d, %d)" % (ln, ln + 2 + rng.range(5)))
            self.add("\t}")
        else:
            self.add("\tif len(dd) > 0 { obs ~= u64(len(dd[0])) ~ (u64(cap(dd[0])) << 8) ~ u64(dd[0] == nil) }")
        self.add("\tshow_dd(\"op\", dd)")

    # -- struct-held dynamic array ops --------------------------------------
    def op_h(self):
        rng = self.rng
        menu = ["append", "resize", "read", "byptr", "byval", "loop"]
        op = rng.choice(menu)
        self.op_marker()
        if op == "append":
            self.add("\tappend(&h.d, %d, %d)" % (rng.range(100), rng.range(100)))
        elif op == "resize":
            self.add("\tresize(&h.d, %d)" % rng.range(9))
        elif op == "read":
            self.add("\tif len(h.d) > 0 { obs ~= u64(h.d[0]) }")
        elif op == "byptr":
            self.add("\t{")
            self.add("\t\tp := &h")
            self.add("\t\tappend(&p.d, 42)")
            self.add("\t\tp.tag += 1")
            self.add("\t}")
        elif op == "byval":
            self.add("\t{")
            self.add("\t\tc := h")
            self.add("\t\tobs ~= u64(len(c.d)) ~ dig_int(c.d[:]) ~ u64(c.tag)")
            self.add("\t}")
        else:
            self.add("\tfor &e in h.d { e += 3 }")
        self.add("\tshow_h(\"op\", h)")

    # -- map ops ------------------------------------------------------------
    def op_m(self):
        rng = self.rng
        menu = ["set", "append", "read", "del", "iter", "len"]
        op = rng.choice(menu)
        k = rng.range(20)
        self.op_marker()
        if op == "set":
            ln = rng.range(4)
            self.add("\tm[%d] = make([dynamic]int, %d, %d)" % (k, ln, ln + 2 + rng.range(6)))
        elif op == "append":
            self.add("\tappend(&m[%d], %d, %d)" % (k, rng.range(100), rng.range(100)))
        elif op == "read":
            self.add("\tif v, ok := m[%d]; ok { obs ~= dig_int(v[:]) ~ (u64(ok) << 8) ~ u64(len(v)) }" % k)
        elif op == "del":
            self.add("\tdelete_key(&m, %d)" % k)
        elif op == "iter":
            self.add("\tfor k, v in m { obs ~= dh_u64(u64(k)) ~ dig_int(v[:]) }")
        else:
            self.add("\tobs ~= u64(len(m))")
        self.add("\tshow_m(\"op\", m)")
        if self.rng.range(2) == 0:
            self.op_ms()

    def op_ms(self):
        rng = self.rng
        menu = ["set", "write", "read", "del", "iter"]
        op = rng.choice(menu)
        k = rng.range(20)
        self.op_marker()
        if op == "set":
            lo = rng.range(self.arr_n)
            self.add("\tms[%d] = a[%d:%d]" % (k, lo, min(self.arr_n, lo + 1 + rng.range(4))))
        elif op == "write":
            self.add("\tif v, ok := ms[%d]; ok && len(v) > 0 { v[0] = %s }" % (k, self.val(rng.range(50))))
        elif op == "read":
            self.add("\tif v, ok := ms[%d]; ok { obs ~= %s ~ (u64(ok) << 8) }" % (k, self.dig("v")))
        elif op == "del":
            self.add("\tdelete_key(&ms, %d)" % k)
        else:
            self.add("\tfor k, v in ms { obs ~= dh_u64(u64(k)) ~ %s }" % self.dig("v"))
        self.add("\tshow_ms(\"op\", ms)")

    # -- final --------------------------------------------------------------
    def emit_final(self):
        if self.flag_arena:
            self.add("")
            self.add("\t// op")
            self.add("\t{")
            self.add("\t\tarena: mem.Arena")
            self.add("\t\tbuf: [4096]byte")
            self.add("\t\tmem.arena_init(&arena, buf[:])")
            self.add("\t\tal := mem.arena_allocator(&arena)")
            self.add("\t\tad := make([dynamic]int, 1, 8, al)")
            self.add("\t\tappend(&ad, 5, 6, 7)")
            self.add("\t\tobs ~= dig_int(ad[:]) ~ u64(len(ad)) ~ (u64(arena.offset > 0) << 3)")
            self.add("\t\tas := make([]int, 5, al)")
            self.add("\t\tcopy(as, []int{1, 2, 3, 4, 5})")
            self.add("\t\tobs ~= dig_int(as)")
            self.add("\t\tdelete(ad)")
            self.add("\t\tdelete(as, al)")
            self.add('\t\tfmt.printf("  arena off=%d peak=%d\\n", arena.offset, arena.peak_used)')
            self.add("\t}")
        self.add("")
        self.add('\tfmt.printf("FINAL %016x\\n", obs)')
        # cleanup
        self.add("\tdelete(d)")
        if self.made_slice:
            self.add("\tdelete(sm)")
        if self.flag_dd:
            self.add("\tfor i in 0 ..< len(dd) { delete(dd[i]) }")
            self.add("\tdelete(dd)")
        if self.flag_h:
            self.add("\tdelete(h.d)")
        if self.flag_m:
            self.add("\tdelete(m)")
        self.add('\tfmt.printf("DONE\\n")')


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


def agree(a, b):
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
    d, s = res["direct"], res["ssa"]
    detail = {"direct": d, "ssa": s}
    bad = False
    if not agree(d, s):
        bad = True
        detail["d-vs-s"] = True
    if opts.oracle:
        oout = os.path.join(workdir, "seed_%d_oracle" % seed)
        code, so, se = run_cmd([opts.oracle, "build", src, "-file", "-out:" + oout],
                              opts.build_timeout, env)
        if code == 0:
            o = run_cmd([oout], opts.run_timeout, env)
        else:
            o = ("build-fail", code, (so + se)[-2000:])
        detail["oracle"] = o
        if not agree(d, o):
            bad = True
            detail["d-vs-o"] = True
        if not agree(s, o):
            bad = True
            detail["s-vs-o"] = True
    if not bad:
        if d[0] == "build-fail":
            return (seed, {"invalid": True}, detail)
        if d[0] == "timeout":
            return (seed, {"timeout": True}, detail)
        return (seed, None, detail)
    return (seed, detail, res)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="slice_diff_", dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, detail, extra = fut.result()
            done += 1
            if detail is None:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad += 1
            if detail.get("invalid"):
                print("seed %d: INVALID  both backends failed to build: %r" % (
                    seed, extra["direct"][2][-500:]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                print("seed %d: TIMEOUT  both backends timed out" % seed)
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            flaky = self_inconsistent(seed, opts, keep)
            if flaky:
                print("seed %d: FLAKY (nondeterministic program: %s differs between runs)" % (
                    seed, ", ".join(flaky)))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            print("seed %d: DIVERGE %s" % (seed, " ".join(
                k for k in ("d-vs-s", "d-vs-o", "s-vs-o") if detail.get(k))))
            report_divergence(seed, detail, keep)
    print("%d seeds run from %d: %d clean, %d diverged (work dir %s)" % (
        done, opts.sweep, done - bad, bad, keep))
    return 1 if bad else 0


def self_inconsistent(seed, opts, keep):
    """Re-run each kept binary: a program whose own output changes between
    runs is exercising undefined behaviour (uninitialized memory), not a
    compiler difference."""
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    flaky = []
    for name in ("direct", "ssa", "oracle"):
        path = os.path.join(keep, "seed_%d_%s" % (seed, name))
        if not os.path.exists(path):
            continue
        outs = {run_cmd([path], opts.run_timeout, env)[1] for _ in range(2)}
        if len(outs) > 1:
            flaky.append(name)
    return flaky


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def report_divergence(seed, detail, keep):
    for pair in (("d-vs-s", "direct", "ssa"), ("d-vs-o", "direct", "oracle"),
                 ("s-vs-o", "ssa", "oracle")):
        if not detail.get(pair[0]):
            continue
        a, b = detail[pair[1]], detail[pair[2]]
        if a[0] != b[0]:
            print("  %s vs %s: exit codes %r vs %r" % (pair[1], pair[2], a[0], b[0]))
        else:
            diff = first_diff_lines(a[1], b[1])
            if diff:
                print("  %s vs %s: first stdout diff at line %d:\n    %s: %s\n    %s: %s" % (
                    pair[0], pair[1], diff[0], pair[1], diff[1], pair[2], diff[2]))
            else:
                print("  %s vs %s: stderr differs: %r vs %r" % (
                    pair[1], pair[2], a[2][-300:], b[2][-300:]))
    for name, out in (("direct", detail.get("direct")), ("ssa", detail.get("ssa")),
                      ("oracle", detail.get("oracle"))):
        if out is not None:
            body = out[1] if isinstance(out[1], str) else str(out[2])
            with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "w") as f:
                f.write(body)
    print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l.strip() == "// op"]
    workdir = tempfile.mkdtemp(prefix="slice_min_", dir=os.environ.get("TMPDIR", "/var/tmp"))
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

    blocks = []
    for i, st in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else len(lines)
        blocks.append((st, end))
    prefix = lines[:blocks[0][0]] if blocks else []
    tail = lines[blocks[-1][1]:] if blocks else lines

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
    ap.add_argument("--oracle", help="official odin binary; when given, every seed is classified against it")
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
