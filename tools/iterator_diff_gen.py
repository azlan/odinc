#!/usr/bin/env python3
"""Deterministic iteration differential generator for the odinc backends.

Emits small Odin programs exercising every iteration lowering path: interval
ranges (`a..<b`, `a..=b`) over ints of many widths, floats and enums - with
constant, variable, struct-field, pointer-deref and side-effecting-proc
bounds, and bounds mutated from inside the body - classic C-style `for`
loops with steps (positive, negative, huge, proc-computed) and side-effecting
conditions, collection loops (`for v in`, `for v, i in`, `for &v in`,
`for &v, i in`) over arrays, slices, dynamic arrays, strings (rune indices
are byte offsets, invalid bytes decode as RuneError), maps (only
order-independent reductions are printed), bit_sets and enum types, custom
iterator procedures returning `(value, ok)` or `(v1, v2, ok)` with state in
globals, `^struct`/`^int` parameters, proc-valued iterators and iterators
that mutate or reslice the underlying collection, nested loops of mixed
kinds (independent and shared iterator state), labelled break/continue,
early `return` from a helper, defers inside loop bodies, `#unroll` forms
and init-statement range forms.

Oracle probing (2026-12-25, see docs/iterator_diff.md) established:
  * there is no `step` clause in Odin ranges - the interval counter
    increments by 1 and the upper bound expression is re-evaluated on every
    condition check (the lower bound once);
  * a constant interval must be non-empty ascending; empty/descending
    ranges are only generated through variables;
  * loop variables are immutable (collection elements are write-through
    only with `&v`);
  * Odin has no closures capturing locals, so iterator state lives in
    globals or explicit `^state` parameters;
  * `for v, i in` binds value first, index second (the index is a byte
    offset for strings);
  * cstring iteration and `&v` on an iterator result are rejected by the
    oracle, so the generator does not emit them as valid shapes.

Every printed number is an observable value (counts, sums, last values,
call counters) - never an address and never map iteration order.  The
program for a seed is fully deterministic (a local splitmix64 PRNG), so a
failed sweep can be re-run with just its seed.

usage:
  tools/iterator_diff_gen.py --seed 12                # print the program
  tools/iterator_diff_gen.py --sweep 0 --count 400    # differential sweep
  tools/iterator_diff_gen.py --minimize prog.odin     # ddmin a divergence

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under per-build timeouts and compares stdout and exit
code; with --oracle the official compiler builds the program too, so every
seed is classified against the reference.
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

    def maybe(self, p=0.5):
        return self.next_u64() % 100 < p * 100


# -- fixed prologue ---------------------------------------------------------
#
# Iterator procedures and bound/step/condition probes live here.  State is
# kept in globals or `^St` structs (Odin proc literals cannot capture
# locals).  All counters the batches print come from these.

PROLOGUE = r'''package main

import "core:fmt"

G_obs: u64
G_calls: int      // total calls of bound_hi / bound_lo (never saturated)
G_scr: int        // scratch counter for condition/step probes

mix :: proc(x: u64) {
	G_obs ~= x * 0x9E3779B97F4A7C15
	G_obs = (G_obs << 13) + (G_obs >> 51)
}

mixi :: proc(x: i64) { mix(u64(x)) }

// Saturating upper-bound probe: counts every call, returns 0,1,2,... cap.
bound_hi :: proc(cap: int) -> int {
	G_calls += 1
	return min(G_calls, cap)
}

// Lower-bound probe: the oracle reads the low bound exactly once.
bound_lo :: proc() -> int {
	G_calls += 1000
	return 0
}

// Step probe for classic for posts: cycles through a fixed table.
step_seq := [4]int{1, 3, -2, 5}
step_next :: proc() -> int {
	v := step_seq[G_scr % len(step_seq)]
	G_scr += 1
	return v
}

// Condition probe for classic fors / whiles.
cond_probe :: proc(limit: int) -> bool {
	G_scr += 1
	return G_scr <= limit
}

St :: struct {
	i:     int,
	a:     int,
	b:     int,
	limit: int,
}

MutSt :: struct {
	data: []int,
	idx:  int,
}

Pt :: struct {
	x: int,
	y: int,
}

// Global-counter iterator: a second loop resumes where the first stopped.
g_it := 0
it_global :: proc() -> (int, bool) {
	g_it += 1
	if g_it > 6 { return 0, false }
	return g_it * 10, true
}

// ^int state iterator over the caller's counter.
it_ptr :: proc(s: ^int) -> (int, bool) {
	if s^ >= 4 { return 0, false }
	s^ += 1
	return s^ * s^, true
}

// Struct-state iterator with an internal limit.
it_lim :: proc(s: ^St) -> (int, bool) {
	if s.i >= s.limit { return 0, false }
	s.i += 1
	return s.i * 3 - 1, true
}

// Fibonacci iterator with state in `^St` (a, b).
it_fib :: proc(s: ^St) -> (int, bool) {
	if s.i >= s.limit { return 0, false }
	s.i += 1
	next := s.a + s.b
	s.a = s.b
	s.b = next
	return s.a, true
}

// Slice iterator: index state in the struct, mutates elements in passing.
it_slice :: proc(s: ^MutSt) -> (int, bool) {
	if s.idx >= len(s.data) { return 0, false }
	v := s.data[s.idx]
	s.data[s.idx] = v * 10 + s.idx
	s.idx += 1
	return v, true
}

// Slice iterator that reslices the collection mid-iteration.
it_slice_mut :: proc(s: ^MutSt) -> (int, bool) {
	if s.idx >= len(s.data) { return 0, false }
	v := s.data[s.idx]
	s.idx += 1
	if s.idx == 2 { s.data = s.data[:3] }
	return v + 100, true
}

// Three-result iterator (value, value2, ok).
g_it3 := 0
it3_global :: proc() -> (int, int, bool) {
	g_it3 += 1
	if g_it3 > 4 { return 0, 0, false }
	return g_it3 * 7, g_it3 * g_it3, true
}

// Struct-valued iterator.
g_itp := 0
it_pt :: proc() -> (Pt, bool) {
	g_itp += 1
	if g_itp > 3 { return Pt{}, false }
	return Pt{g_itp, g_itp * g_itp}, true
}

Color :: enum { Red, Green, Blue, Gold }

Gap :: enum { A = 0, B = 2, C = 5 }

garr := [8]int{3, 1, 4, 1, 5, 9, 2, 6}
gstr := "héllo\xffwörld"

Bounds :: struct {
	lo: int,
	hi: int,
}

main :: proc() {
'''

TAIL = r'''	fmt.println("OBS", G_obs)
	fmt.println("DONE")
}
'''


def body_acc(G, rng, val_expr, idx_expr=None, guard=64):
    """Accumulator body lines (tab-indented one level deep), with an
    optional break/continue control modifier.  Caller declares cnt/sum/ws
    (or uses the names given)."""
    lines = []
    cont = rng.choice([None, "brk", "cont", None])
    if cont == "brk":
        lines.append("\t\tif cnt >= %d { break }" % rng.range(guard) )
    lines.append("\t\tcnt += 1")
    lines.append("\t\tsum += %s" % val_expr)
    if idx_expr is not None:
        lines.append("\t\tws += %s * (i64(%s) + 1)" % (val_expr, idx_expr))
    if cont == "cont":
        lines.append("\t\tif cnt %% 2 == 0 { continue }")
        lines.append("\t\tmixi(sum)")
    return lines


class Gen:
    def __init__(self, seed):
        self.rng = Rng(seed)
        self.lines = PROLOGUE.split("\n")
        self.batches = 0

    def emit(self, s):
        self.lines.append(s)

    def batch(self, body_lines):
        idx = self.batches
        self.batches += 1
        self.emit("\t// op")
        self.emit("\t{")
        for l in body_lines:
            self.emit(l)
        self.emit("\t\tfmt.println(\"B%d\", G_obs)" % idx)
        self.emit("\t}")

    # -- batch kinds ---------------------------------------------------
    def b_range_int_const(self):
        r = self.rng
        lo = r.range(20) - 5
        hi = lo + 1 + r.range(25)
        incl = r.maybe()
        op = "..=" if incl else "..<"
        ty = r.choice(["int", "i64", "i32"])
        cast = "" if ty == "int" else "%s(%%d)" % ty
        lo_s = cast % lo if cast else "%d" % lo
        hi_s = cast % hi if cast else "%d" % hi
        idx2 = r.maybe()
        head = "for v, i in %s%s%s" % (lo_s, op, hi_s) if idx2 else \
               "for v in %s%s%s" % (lo_s, op, hi_s)
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tws: i64 = 0", "\t\tlast: i64 = -999"]
        L.append("\t\t%s {" % head)
        L += body_acc(None, r, "i64(v)", "i" if idx2 else None)
        L.append("\t\t\tlast = i64(v)")
        L.append("\t\t}")
        L.append("\t\tfmt.println(\"rconst\", cnt, sum, ws, last)")
        L.append("\t\tmixi(sum + ws)")
        return L

    def b_range_int_var(self):
        r = self.rng
        lo = r.range(30) - 10
        hi = r.range(35) - 5     # may be <= lo: runtime-empty is legal
        incl = r.maybe()
        op = "..=" if incl else "..<"
        form = r.choice(["var", "var", "field", "elem", "ptr"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        if form == "var":
            L.append("\t\tlo := %d" % lo)
            L.append("\t\thi := %d" % hi)
            lo_s, hi_s = "lo", "hi"
        elif form == "field":
            L.append("\t\tbd := Bounds{lo = %d, hi = %d}" % (lo, hi))
            lo_s, hi_s = "bd.lo", "bd.hi"
        elif form == "elem":
            L.append("\t\tarr := [2]int{%d, %d}" % (lo, hi))
            guard = r.choice([None, "grow"])
            lo_s, hi_s = "arr[0]", "arr[1]"
            if guard == "grow":
                # Mutate the bound element from inside the body.
                L.remove("\t\tlast: i64 = -999")
                L.append("\t\tlast: i64 = -999")
                L.append("\t\tfor v in %s%s%s {" % (lo_s, op, hi_s))
                L.append("\t\t\tcnt += 1")
                L.append("\t\t\tsum += i64(v)")
                L.append("\t\t\tlast = i64(v)")
                L.append("\t\t\tif cnt == 2 { arr[1] += %d }" % (1 + r.range(4)))
                L.append("\t\t\tif cnt > 40 { break }")
                L.append("\t\t}")
                L.append("\t\tfmt.println(\"rvar-elem-grow\", cnt, sum, last, arr)")
                L.append("\t\tmixi(sum)")
                return L
        else:
            L.append("\t\thi := %d" % hi)
            L.append("\t\tp := &hi")
            lo_s, hi_s = "%d" % lo, "p^"
        L.append("\t\tfor v in %s%s%s {" % (lo_s, op, hi_s))
        L += body_acc(None, r, "i64(v)")
        L.append("\t\t\tlast = i64(v)")
        L.append("\t\t}")
        if form == "ptr":
            L.append("\t\tfmt.println(\"rvar-ptr\", cnt, sum, last, hi)")
        elif form == "field":
            L.append("\t\tfmt.println(\"rvar-field\", cnt, sum, last)")
        else:
            L.append("\t\tfmt.println(\"rvar\", cnt, sum, last)")
        L.append("\t\tmixi(sum)")
        return L

    def b_range_typed(self):
        r = self.rng
        kind = r.choice([
            ("u8", 250, 255), ("u8", 0, 5), ("i8", -128, 127),
            ("u16", 65530, 65535), ("i16", -3, 3), ("u32", 0, 4),
            ("uint", 2, 6), ("i64", -4, 4), ("u64", 18446744073709551612, 18446744073709551615),
            ("i32", -2, 2),
        ])
        ty, lo, hi = kind
        incl = r.maybe(0.6)
        op = "..=" if incl else "..<"
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        if ty == "i8" and lo == -128:
            # Full narrow range: count only (bounded).
            L.append("\t\tlo := %s(%d)" % (ty, lo))
            L.append("\t\thi := %s(%d)" % (ty, hi))
            L.append("\t\tfor v in lo%s%s {" % (op, "hi"))
            L.append("\t\t\tcnt += 1")
            L.append("\t\t\tsum += i64(v)")
            L.append("\t\t\tlast = i64(v)")
            L.append("\t\t}")
        else:
            L.append("\t\tfor v in %s(%s)%s%s(%s) {" % (ty, lo, op, ty, hi))
            L += body_acc(None, r, "i64(v)", guard=300)
            L.append("\t\t\tlast = i64(v)")
            L.append("\t\t}")
        L.append("\t\tfmt.println(\"rtyped\", cnt, sum, last)")
        L.append("\t\tmixi(sum)")
        return L

    def b_range_float(self):
        r = self.rng
        ty = r.choice(["f32", "f64", "f64"])
        incl = r.maybe(0.6)
        op = "..=" if incl else "..<"
        frac = ["0", "0.25", "0.5", "0.75", "1.5", "2.5", "3.5"]
        lo_v = r.choice([0, 0, 1, 2, 3])
        hi_v = lo_v + r.choice([1, 2, 3, 4])
        lo_s = frac[lo_v % len(frac)]
        hi_s = frac[hi_v % len(frac)]
        if hi_v >= len(frac):
            hi_s = "%d.5" % (hi_v - 3)
        neg = r.maybe(0.4)
        use_var = r.maybe(0.5)
        L = ["\t\tcnt: i64 = 0", "\t\tsum: f64 = 0", "\t\tlast: f64 = -999"]
        if use_var:
            lob = ("-%s" % lo_s) if neg else lo_s
            hib = ("%s" % hi_s) if r.maybe(0.8) else ("-%s" % hi_s)
            L.append("\t\tlo := %s(%s)" % (ty, lob))
            L.append("\t\thi := %s(%s)" % (ty, hib))
            lo_e, hi_e = "lo", "hi"
        else:
            if neg:
                # Constant descending intervals are rejected: keep lo<hi.
                lo_e = "%s(-%s)" % (ty, lo_s)
                hi_e = "%s(%s)" % (ty, hi_s)
            else:
                lo_e = "%s(%s)" % (ty, lo_s)
                hi_e = "%s(%s)" % (ty, hi_s)
        L.append("\t\tfor v in %s%s%s {" % (lo_e, op, hi_e))
        L.append("\t\t\tcnt += 1")
        L.append("\t\t\tsum += f64(v)")
        L.append("\t\t\tlast = f64(v)")
        if r.maybe(0.3):
            L.append("\t\t\tif cnt > 40 { break }")
        L.append("\t\t}")
        L.append("\t\tfmt.println(\"rfloat\", cnt, sum, last)")
        L.append("\t\tmixi(i64(sum * 4))")
        return L

    def b_range_boundproc(self):
        r = self.rng
        cap = 2 + r.range(7)
        incl = r.maybe()
        op = "..=" if incl else "..<"
        use_lo = r.maybe()
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        L.append("\t\tG_calls = 0")
        if use_lo:
            head = "bound_lo()..%sbound_hi(%d)" % ("=" if incl else "<", cap)
            if incl:
                head = "bound_lo()..=bound_hi(%d)" % cap
            else:
                head = "bound_lo()..<bound_hi(%d)" % cap
        else:
            lo = r.range(3)
            head = "%d%sbound_hi(%d)" % (lo, op, cap)
        L.append("\t\tfor v in %s {" % head)
        L.append("\t\t\tcnt += 1")
        L.append("\t\t\tsum += i64(v)")
        L.append("\t\t\tlast = i64(v)")
        L.append("\t\t}")
        L.append("\t\tfmt.println(\"rbound\", cnt, sum, last, G_calls)")
        L.append("\t\tmixi(sum + i64(G_calls))")
        return L

    def b_range_boundmut(self):
        r = self.rng
        op = "..=" if r.maybe() else "..<"
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0"]
        L.append("\t\thi := %d" % (2 + r.range(4)))
        L.append("\t\tfor v in 0%s%s {" % (op, "hi"))
        L.append("\t\t\tcnt += 1")
        L.append("\t\t\tsum += i64(v)")
        delta = r.choice([1, 1, 2, -1])
        L.append("\t\t\tif cnt %% 2 == 0 { hi += %d }" % delta)
        L.append("\t\t\tif cnt > 30 { break }")
        L.append("\t\t}")
        L.append("\t\tfmt.println(\"rboundmut\", cnt, sum, hi)")
        L.append("\t\tmixi(sum + i64(hi))")
        return L

    def b_range_enum(self):
        r = self.rng
        form = r.choice(["type", "range", "gap", "var"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0"]
        if form == "type":
            idx = r.maybe()
            if idx:
                L.append("\t\tfor v, i in Color { cnt += 1; sum += i64(v) + i64(i) }")
            else:
                L.append("\t\tfor v in Color { cnt += 1; sum += i64(v) }")
        elif form == "gap":
            op = "..=" if r.maybe() else "..<"
            L.append("\t\tfor v in Gap.A%sGap.C { cnt += 1; sum += i64(v) }" % op)
            L.append("\t\tfor v in Gap { cnt += 1; sum += i64(v) * 10 }")
        elif form == "var":
            L.append("\t\ta := Color.Red")
            L.append("\t\tb := Color.Gold")
            op = "..=" if r.maybe() else "..<"
            L.append("\t\tfor v in a%s%s { cnt += 1; sum += i64(v) }" % (op, "b"))
        else:
            op = "..=" if r.maybe() else "..<"
            L.append("\t\tfor v in Color.Red%sColor.Blue { cnt += 1; sum += i64(v) }" % op)
        L.append("\t\tfmt.println(\"renum\", cnt, sum)")
        L.append("\t\tmixi(sum)")
        return L

    def b_classic(self):
        r = self.rng
        form = r.choice(["step", "step", "negstep", "procstep", "condproc", "huge"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        if form == "step":
            st = 1 + r.range(5)
            hi = 3 + r.range(20)
            L.append("\t\tfor i := 0; i < %d; i += %d {" % (hi, st))
            body_v = "i"
            L.append("\t\t\tcnt += 1; sum += i64(i); last = i64(i)")
            L.append("\t\t}")
        elif form == "negstep":
            st = 1 + r.range(4)
            lo = r.range(8)
            L.append("\t\tfor i := %d; i > %d; i -= %d {" % (10 + r.range(20), lo, st))
            L.append("\t\t\tcnt += 1; sum += i64(i); last = i64(i)")
            L.append("\t\t}")
        elif form == "huge":
            L.append("\t\tfor i := 0; i < 10; i += %d {" % (1000000 + r.range(1000000)))
            L.append("\t\t\tcnt += 1; sum += 1; last = i64(i)")
            L.append("\t\t}")
        elif form == "procstep":
            L.append("\t\tG_scr = 0")
            L.append("\t\ti := 0")
            L.append("\t\tfor i < 40 {")
            L.append("\t\t\ti += step_next()")
            L.append("\t\t\tif i < 0 { i = 0 }")
            L.append("\t\t\tcnt += 1; sum += i64(i); last = i64(i)")
            L.append("\t\t\tif cnt > 30 { break }")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"cstep-scr\", G_scr)")
        elif form == "condproc":
            L.append("\t\tG_scr = 0")
            lim = 2 + r.range(6)
            L.append("\t\tfor cond_probe(%d) {" % lim)
            L.append("\t\t\tcnt += 1; sum += i64(G_scr); last = i64(G_scr)")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"ccond-scr\", G_scr)")
        else:
            L.append("\t\tfor i := 0; i < 5; i += 0 {")
            L.append("\t\t\tcnt += 1; sum += i64(i); last = i64(i)")
            L.append("\t\t\tif cnt >= 3 { break }")
            L.append("\t\t}")
        L.append("\t\tfmt.println(\"classic\", cnt, sum, last)")
        L.append("\t\tmixi(sum)")
        return L

    def b_coll_indexed(self):
        r = self.rng
        src = r.choice(["array", "array", "slice", "dyn", "subslice"])
        form = r.choice(["v", "vi", "vi", "ref", "refi"])
        L = []
        if src == "array":
            n = 3 + r.range(6)
            init = ", ".join(str(r.range(20) - 5) for _ in range(n))
            L.append("\t\ta := [%d]int{%s}" % (n, init))
            coll = "a"
        elif src == "slice":
            n = 2 + r.range(6)
            init = ", ".join(str(r.range(20) - 5) for _ in range(n))
            L.append("\t\ta := []int{%s}" % init)
            coll = "a"
        elif src == "subslice":
            L.append("\t\ta := garr[:]")
            coll = "a"
            if r.maybe():
                L.append("\t\ta = a[%d:%d]" % (r.range(2), 5 + r.range(3)))
        else:  # dyn
            L.append("\t\ta := make([dynamic]int, 0, 8)")
            for _ in range(1 + r.range(4)):
                L.append("\t\tappend(&a, %d)" % (r.range(20) - 5))
            coll = "a"
        L.append("\t\tcnt: i64 = 0")
        L.append("\t\tsum: i64 = 0")
        L.append("\t\tws: i64 = 0")
        L.append("\t\tlast: i64 = -999")
        mut = r.maybe(0.4)
        if form == "v":
            head = "for v in %s" % coll
            val = "v"
            L.append("\t\t%s {" % head)
            L.append("\t\t\tcnt += 1; sum += i64(v); ws += i64(v) * cnt; last = i64(v)")
            L.append("\t\t}")
        elif form == "vi":
            L.append("\t\tfor v, i in %s {" % coll)
            L.append("\t\t\tcnt += 1; sum += i64(v); ws += i64(v) * (i64(i) + 1); last = i64(v)")
            if mut:
                L.append("\t\t\tif i == 0 && len(%s) > 2 { %s[1] = %d }" % (coll, coll, 40 + r.range(40)))
            L.append("\t\t}")
        elif form == "ref":
            L.append("\t\tfor &v in %s {" % coll)
            L.append("\t\t\tcnt += 1")
            L.append("\t\t\tv += %d" % (1 + r.range(5)))
            L.append("\t\t\tsum += i64(v); last = i64(v)")
            L.append("\t\t}")
        else:
            L.append("\t\tfor &v, i in %s {" % coll)
            L.append("\t\t\tcnt += 1")
            L.append("\t\t\tv += i64_to_int(i)" if False else "\t\t\tv += i")
            L.append("\t\t\tsum += i64(v); ws += i64(v) * (i64(i) + 1); last = i64(v)")
            L.append("\t\t}")
        L.append("\t\tfmt.println(\"coll\", cnt, sum, ws, last, a)")
        if src == "dyn":
            L.append("\t\tdelete(a)")
        L.append("\t\tmixi(sum + ws)")
        return L

    def b_coll_string(self):
        r = self.rng
        src = r.choice(["global", "lit", "bytes", "empty"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999", "\t\tlastoff: i64 = -999"]
        if src == "global":
            L.append("\t\ts := gstr")
        elif src == "lit":
            L.append("\t\ts := \"abé\\xffz\"")
        elif src == "empty":
            L.append("\t\ts := \"\"")
        else:
            L.append("\t\tbs := [4]u8{'a', 200, 'b', 255}")
            L.append("\t\ts := bs[:]")
            L.append("\t\tfor &b in s {")
            L.append("\t\t\tcnt += 1")
            L.append("\t\t\tb += 1")
            L.append("\t\t\tsum += i64(b)")
            L.append("\t\t\tlast = i64(b)")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"strbytes\", cnt, sum, last, bs)")
            L.append("\t\tmixi(sum)")
            return L
        form = r.choice(["r", "ri"])
        if form == "r":
            L.append("\t\tfor r in s {")
            L.append("\t\t\tcnt += 1; sum += i64(r); last = i64(r)")
            L.append("\t\t}")
        else:
            L.append("\t\tfor r, i in s {")
            L.append("\t\t\tcnt += 1; sum += i64(r); last = i64(r); lastoff = i64(i)")
            L.append("\t\t}")
        L.append("\t\tfmt.println(\"str\", cnt, sum, last, lastoff)")
        L.append("\t\tmixi(sum + lastoff)")
        return L

    def b_coll_map(self):
        r = self.rng
        L = ["\t\tm := make(map[string]int)"]
        keys = ["aa", "b", "ccc", "dd", "e", "ffff"]
        for i in range(len(keys) - 1, 0, -1):
            j = r.range(i + 1)
            keys[i], keys[j] = keys[j], keys[i]
        n = 2 + r.range(4)
        for k in keys[:n]:
            L.append("\t\tm[\"%s\"] = %d" % (k, r.range(50) - 10))
        L.append("\t\tcnt: i64 = 0")
        L.append("\t\tsum: i64 = 0")
        L.append("\t\txo: i64 = 0")
        form = r.choice(["kv", "k", "kv2"])
        if form == "k":
            L.append("\t\tfor k in m { cnt += 1; sum += i64(len(k)); xo ~= i64(k[0]) }")
        elif form == "kv":
            L.append("\t\tfor k, v in m { cnt += 1; sum += i64(v) * 31 + i64(len(k)); xo ~= i64(v) }")
        else:
            L.append("\t\tfor _, v in m { cnt += 1; sum += i64(v) }")
        L.append("\t\tfmt.println(\"map\", cnt, sum, xo, len(m))")
        # Sorted-key re-read: look keys up in fixed probe order.
        L.append("\t\tprobe: i64 = 0")
        for k in keys[:n]:
            L.append("\t\tif v, ok := m[\"%s\"]; ok { probe += i64(v) }" % k)
        L.append("\t\tfmt.println(\"map2\", probe)")
        L.append("\t\tdelete(m)")
        L.append("\t\tmixi(sum + probe)")
        return L

    def b_coll_bitset(self):
        r = self.rng
        L = ["\t\tbs: bit_set[Color]"]
        elems = ["Red", "Green", "Blue", "Gold"]
        chosen = [e for e in elems if r.maybe(0.5)]
        if chosen:
            L.append("\t\tbs += {%s}" % ", ".join("." + e for e in chosen))
        L.append("\t\tcnt: i64 = 0")
        L.append("\t\tsum: i64 = 0")
        L.append("\t\tfor e in bs { cnt += 1; sum += i64(e) }")
        L.append("\t\tfmt.println(\"bitset\", cnt, sum)")
        L.append("\t\tmixi(sum)")
        return L

    def b_iter_global(self):
        r = self.rng
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        if r.maybe(0.5):
            L.append("\t\tg_it = 0")
        brk_at = r.choice([0, 0, 2, 3])
        L.append("\t\tfor v in it_global() {")
        L.append("\t\t\tcnt += 1; sum += i64(v); last = i64(v)")
        if brk_at:
            L.append("\t\t\tif cnt >= %d { break }" % brk_at)
        L.append("\t\t}")
        # Second loop: resumes (global) or restarts (after reset).
        if r.maybe(0.4):
            L.append("\t\tg_it = 0")
        L.append("\t\tc2: i64 = 0")
        L.append("\t\ts2: i64 = 0")
        L.append("\t\tfor v in it_global() { c2 += 1; s2 += i64(v) }")
        L.append("\t\tfmt.println(\"itglob\", cnt, sum, last, g_it, c2, s2)")
        L.append("\t\tmixi(sum + s2)")
        return L

    def b_iter_state(self):
        r = self.rng
        kind = r.choice(["ptr", "lim", "fib"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        if kind == "ptr":
            L.append("\t\ts := %d" % r.range(3))
            L.append("\t\tfor v in it_ptr(&s) {")
            L.append("\t\t\tcnt += 1; sum += i64(v); last = i64(v)")
            if r.maybe(0.4):
                L.append("\t\t\tif cnt == 2 { break }")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"itptr\", cnt, sum, last, s)")
            # Resume with the same state.
            L.append("\t\tc2: i64 = 0")
            L.append("\t\ts2: i64 = 0")
            L.append("\t\tfor v in it_ptr(&s) { c2 += 1; s2 += i64(v) }")
            L.append("\t\tfmt.println(\"itptr2\", c2, s2, s)")
            L.append("\t\tmixi(sum + s2)")
        elif kind == "lim":
            lim = 1 + r.range(6)
            L.append("\t\tst := St{limit = %d}" % lim)
            L.append("\t\tfor v in it_lim(&st) {")
            L.append("\t\t\tcnt += 1; sum += i64(v); last = i64(v)")
            if r.maybe(0.3):
                L.append("\t\t\tif cnt %% 2 == 0 { continue }")
                L.append("\t\t\tmixi(sum)")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"itlim\", cnt, sum, last, st.i)")
            L.append("\t\tmixi(sum)")
        else:
            lim = 2 + r.range(5)
            L.append("\t\tst := St{a = %d, b = %d, limit = %d}" % (r.range(3), 1 + r.range(3), lim))
            L.append("\t\tfor v in it_fib(&st) { cnt += 1; sum += i64(v); last = i64(v) }")
            L.append("\t\tfmt.println(\"itfib\", cnt, sum, last, st.a, st.b, st.i)")
            L.append("\t\tmixi(sum)")
        return L

    def b_iter_slice(self):
        r = self.rng
        kind = r.choice(["plain", "mut", "budget"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        n = 3 + r.range(4)
        init = ", ".join(str(r.range(15)) for _ in range(n))
        L.append("\t\tdata := []int{%s}" % init)
        if kind == "plain":
            L.append("\t\tst := MutSt{data = data}")
            L.append("\t\tfor v in it_slice(&st) { cnt += 1; sum += i64(v); last = i64(v) }")
        elif kind == "mut":
            L.append("\t\tst := MutSt{data = data}")
            L.append("\t\tfor v in it_slice_mut(&st) { cnt += 1; sum += i64(v); last = i64(v) }")
        else:
            L.append("\t\tst := MutSt{data = data}")
            L.append("\t\tfor v in it_slice(&st) {")
            L.append("\t\t\tcnt += 1; sum += i64(v); last = i64(v)")
            L.append("\t\t\tif cnt >= 2 { break }")
            L.append("\t\t}")
            L.append("\t\tc2: i64 = 0")
            L.append("\t\tfor v in it_slice(&st) { c2 += 1; sum += i64(v) }")
            L.append("\t\tfmt.println(\"itslice-b\", c2)")
        L.append("\t\tfmt.println(\"itslice\", cnt, sum, last, data, st.idx)")
        L.append("\t\tmixi(sum)")
        return L

    def b_iter_multi(self):
        r = self.rng
        kind = r.choice(["it3_1", "it3_2", "pt", "procval"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        if kind == "it3_1":
            if r.maybe(0.5):
                L.append("\t\tg_it3 = 0")
            L.append("\t\tfor v in it3_global() { cnt += 1; sum += i64(v); last = i64(v) }")
            L.append("\t\tfmt.println(\"it3a\", cnt, sum, last, g_it3)")
        elif kind == "it3_2":
            if r.maybe(0.5):
                L.append("\t\tg_it3 = 0")
            L.append("\t\tfor v, w in it3_global() { cnt += 1; sum += i64(v) + i64(w); last = i64(w) }")
            L.append("\t\tfmt.println(\"it3b\", cnt, sum, last, g_it3)")
        elif kind == "pt":
            if r.maybe(0.5):
                L.append("\t\tg_itp = 0")
            L.append("\t\tfor p in it_pt() { cnt += 1; sum += i64(p.x + p.y); last = i64(p.y) }")
            L.append("\t\tfmt.println(\"itpt\", cnt, sum, last, g_itp)")
        else:
            L.append("\t\ts := 0")
            L.append("\t\tf := it_ptr")
            L.append("\t\tfor v in f(&s) { cnt += 1; sum += i64(v); last = i64(v) }")
            L.append("\t\tfmt.println(\"itprocval\", cnt, sum, last, s)")
        L.append("\t\tmixi(sum)")
        return L

    def b_nested(self):
        r = self.rng
        kind = r.choice(["range_range", "iter_range", "range_iter", "same_state", "indep"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0"]
        if kind == "range_range":
            L.append("\t\tfor i in 0..<3 {")
            L.append("\t\t\tfor j in 0..<4 { cnt += 1; sum += i64(i) * 10 + i64(j) }")
            L.append("\t\t}")
        elif kind == "iter_range":
            L.append("\t\tst := St{limit = 3}")
            L.append("\t\tfor v in it_lim(&st) {")
            L.append("\t\t\tfor j in 0..<2 { cnt += 1; sum += i64(v) + i64(j) }")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"nstate\", st.i)")
        elif kind == "range_iter":
            L.append("\t\tfor i in 0..<3 {")
            L.append("\t\t\ts := 0")
            L.append("\t\t\tfor v in it_ptr(&s) { cnt += 1; sum += i64(i) * 100 + i64(v) }")
            L.append("\t\t}")
        elif kind == "same_state":
            L.append("\t\tst := St{limit = 6}")
            L.append("\t\tfor v in it_lim(&st) {")
            L.append("\t\t\tcnt += 1; sum += i64(v)")
            L.append("\t\t\tfor w in it_lim(&st) { cnt += 1; sum += i64(w) * 100; break }")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"nsame\", st.i)")
        else:
            L.append("\t\ta := St{limit = 3}")
            L.append("\t\tb := St{a = 1, b = 1, limit = 3}")
            L.append("\t\tfor v in it_lim(&a) {")
            L.append("\t\t\tfor w in it_fib(&b) { cnt += 1; sum += i64(v) + i64(w) }")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"nindep\", a.i, b.i)")
        L.append("\t\tfmt.println(\"nested\", cnt, sum)")
        L.append("\t\tmixi(sum)")
        return L

    def b_control(self):
        r = self.rng
        kind = r.choice(["label_break", "label_cont", "defer_body", "helper_ret"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0"]
        # Labels are proc-scoped in the oracle: two `outer:` labels in one
        # proc are a duplicate-label error there (odinc currently permits
        # them), so every labelled batch gets a unique label.
        lab = "outer%d" % self.batches
        if kind == "label_break":
            L.append("\t\t%s: for i in 0..<10 {" % lab)
            L.append("\t\t\tfor j in 0..<10 {")
            L.append("\t\t\t\tcnt += 1; sum += i64(i) * 10 + i64(j)")
            L.append("\t\t\t\tif j == 2 { break %s }" % lab)
            L.append("\t\t\t}")
            L.append("\t\t}")
        elif kind == "label_cont":
            L.append("\t\t%s: for i in 0..<4 {" % lab)
            L.append("\t\t\tfor j in 0..<4 {")
            L.append("\t\t\t\tif j == 1 { continue %s }" % lab)
            L.append("\t\t\t\tcnt += 1; sum += i64(i) * 10 + i64(j)")
            L.append("\t\t\t}")
            L.append("\t\t}")
        elif kind == "defer_body":
            L.append("\t\tdacc: i64 = 0")
            L.append("\t\tfor i in 0..<4 {")
            L.append("\t\t\tdefer dacc += 1")
            L.append("\t\t\tcnt += 1; sum += i64(i)")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"deferacc\", dacc)")
            sum_extra = " + dacc"
            L.append("\t\tfmt.println(\"control\", cnt, sum%s)" % sum_extra)
            L.append("\t\tmixi(sum + dacc)")
            return L
        else:
            # Early return from a helper proc driven by an iterator: the
            # batch calls the helper (defined inline as a proc literal is
            # not legal for capture-free helpers... use a named proc).
            L.append("\t\tr := helper_ret(%d)" % (1 + r.range(4)))
            L.append("\t\tfmt.println(\"helperret\", r)")
            L.append("\t\tmixi(r)")
            return L
        L.append("\t\tfmt.println(\"control\", cnt, sum)")
        L.append("\t\tmixi(sum)")
        return L

    def b_unroll(self):
        r = self.rng
        kind = r.choice(["plain_range", "plain_coll", "lane"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0"]
        if kind == "plain_range":
            n = 2 + r.range(5)
            L.append("\t\t#unroll for i in 0..<%d { cnt += 1; sum += i64(i) }" % n)
        elif kind == "plain_coll":
            L.append("\t\ta := [4]int{5, 6, 7, 8}")
            L.append("\t\t#unroll for v in a { cnt += 1; sum += i64(v) }")
        else:
            L.append("\t\ta := [6]int{1, 2, 3, 4, 5, 6}")
            n = r.choice([2, 3])
            L.append("\t\t#unroll(%d) for v, i, lane in a { cnt += 1; sum += i64(v) + i64(i) + i64(lane) }" % n)
        L.append("\t\tfmt.println(\"unroll\", cnt, sum)")
        L.append("\t\tmixi(sum)")
        return L

    def b_init_stmt(self):
        r = self.rng
        kind = r.choice(["range_init", "iter_init"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0"]
        if kind == "range_init":
            L.append("\t\tfor n := 3; i in %d..<n + 3 { cnt += 1; sum += i64(i) }" % r.range(3))
        else:
            L.append("\t\ts := 0")
            L.append("\t\tfor _ = s; v in it_ptr(&s) { cnt += 1; sum += i64(v) }")
            L.append("\t\tfmt.println(\"is\", s)")
        L.append("\t\tfmt.println(\"initstmt\", cnt, sum)")
        L.append("\t\tmixi(sum)")
        return L

    def b_mutable_bound_classic(self):
        r = self.rng
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0", "\t\tlast: i64 = -999"]
        L.append("\t\ti := 0")
        L.append("\t\thi := %d" % (3 + r.range(5)))
        L.append("\t\tfor i < hi {")
        L.append("\t\t\tcnt += 1; sum += i64(i); last = i64(i)")
        L.append("\t\t\ti += 1")
        if r.maybe():
            L.append("\t\t\tif cnt == 2 { hi += 2 }")
        L.append("\t\t\tif cnt > 40 { break }")
        L.append("\t\t}")
        L.append("\t\tfmt.println(\"mutb\", cnt, sum, last, hi)")
        L.append("\t\tmixi(sum)")
        return L

    def b_reslice_append(self):
        r = self.rng
        kind = r.choice(["reslice", "append"])
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0"]
        if kind == "reslice":
            L.append("\t\ta := []int{1, 2, 3, 4, 5}")
            L.append("\t\tfor v in a {")
            L.append("\t\t\tcnt += 1; sum += i64(v)")
            L.append("\t\t\tif cnt == 2 { a = a[:2] }")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"reslice\", cnt, sum, a)")
        else:
            L.append("\t\ta := make([dynamic]int, 0, 8)")
            L.append("\t\tappend(&a, 1, 2, 3)")
            L.append("\t\tfor v in a {")
            L.append("\t\t\tcnt += 1; sum += i64(v)")
            L.append("\t\t\tif cnt == 1 { append(&a, 4, 5) }")
            L.append("\t\t\tif cnt > 20 { break }")
            L.append("\t\t}")
            L.append("\t\tfmt.println(\"appendin\", cnt, sum, len(a))")
            L.append("\t\tdelete(a)")
        L.append("\t\tmixi(sum)")
        return L

    def b_shadow(self):
        r = self.rng
        L = ["\t\tcnt: i64 = 0", "\t\tsum: i64 = 0"]
        L.append("\t\tfor i in 0..<3 {")
        L.append("\t\t\tfor i in 10..<13 { cnt += 1; sum += i64(i) }")
        L.append("\t\t\tcnt += 1; sum += i64(i)")
        L.append("\t\t}")
        L.append("\t\tfmt.println(\"shadow\", cnt, sum)")
        L.append("\t\tmixi(sum)")
        return L

    KINDS = [
        b_range_int_const, b_range_int_var, b_range_typed, b_range_float,
        b_range_boundproc, b_range_boundmut, b_range_enum, b_classic,
        b_coll_indexed, b_coll_string, b_coll_map, b_coll_bitset,
        b_iter_global, b_iter_state, b_iter_slice, b_iter_multi,
        b_nested, b_control, b_unroll, b_init_stmt,
        b_mutable_bound_classic, b_reslice_append, b_shadow,
    ]

    def gen(self):
        # helper_ret used by b_control's helper_ret kind.
        r = self.rng
        n = 12 + r.range(6)
        for _ in range(n):
            kind = r.choice(self.KINDS)
            self.batch(kind(self))
        self.emit(TAIL)
        return "\n".join(self.lines) + "\n"


HELPER_RET = r'''
// helper_ret drives an iterator and returns early from inside the loop.
helper_ret :: proc(stop_at: int) -> i64 {
	s := St{limit = 10}
	total: i64 = 0
	for v in it_lim(&s) {
		total += i64(v)
		if s.i >= stop_at { return total * 100 + i64(s.i) }
	}
	return total
}

'''


def gen_program(seed):
    text = Gen(seed).gen()
    # Insert helper_ret before main (the batches may call it).
    text = text.replace("\nmain :: proc() {", HELPER_RET + "main :: proc() {", 1)
    return text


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
    keep = opts.keep or tempfile.mkdtemp(prefix="iter_diff_", dir=os.environ.get("TMPDIR", "/var/tmp"))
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
    runs is exercising undefined behaviour, not a compiler difference."""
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
            if a[0] == "build-fail" or b[0] == "build-fail":
                print("    build stderr tail: %r" % (a[2][-300:] if a[0] == "build-fail" else b[2][-300:]))
        else:
            diff = first_diff_lines(a[1], b[1])
            if diff:
                print("  %s vs %s: first stdout diff at line %d:\n    %s: %s\n    %s: %s" % (
                    pair[1], pair[2], diff[0], pair[1], diff[1], pair[2], diff[2]))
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
    workdir = tempfile.mkdtemp(prefix="iter_min_", dir=os.environ.get("TMPDIR", "/var/tmp"))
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
            if trial != blocks and diverges(rebuild(trial)) \
                    and any_diverges_oracle(rebuild(trial), opts, workdir, env):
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


def any_diverges_oracle(src_text, opts, workdir, env):
    # The ddmin predicate is direct-vs-SSA; when the divergence is
    # odinc-vs-oracle (both backends wrong the same way) the direct/SSA
    # predicate alone would discard it, so also accept a program whose
    # direct output differs from the oracle's.
    if not opts.oracle:
        return True
    path = os.path.join(workdir, "min_o.odin")
    with open(path, "w") as f:
        f.write(src_text)
    oout = os.path.join(workdir, "min_oracle")
    code, so, se = run_cmd([opts.oracle, "build", path, "-file", "-out:" + oout],
                           opts.build_timeout, env)
    if code != 0:
        # Oracle rejects while odinc accepts: still a divergence worth
        # keeping only if direct-vs-SSA already fired (handled by caller
        # ordering); here return False to avoid chasing oracle rejects.
        return False
    o = run_cmd([oout], opts.run_timeout, env)
    dout = os.path.join(workdir, "min_direct")
    d = build_and_run(opts.odinc, path, dout, "direct", env,
                      opts.build_timeout, opts.run_timeout)
    if d[0] == "build-fail":
        return False
    return not agree(d, o)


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
