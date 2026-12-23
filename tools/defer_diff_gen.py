#!/usr/bin/env python3
"""Deterministic defer/errdefer/error-propagation differential generator.

Composes small Odin programs that stress the interaction of `defer` with
returns, named results, loops and error propagation:

  - multiple defers in nested blocks and inside deferred blocks (LIFO),
  - defer operands captured at defer time vs. read at run time (`defer
    mark(i)` vs. `defer { mark(i) }`), including through a pointer,
  - defers inside loops: per-iteration exit, `continue`/`break`/early
    `return` from the body, accumulating side effects,
  - the errdefer idiom (`defer { if err != .None { ... } }` and
    `defer if err != .None { ... }`) fired by an explicit `return err` and
    by `or_return`,
  - named results mutated by a defer (the reference copies the return
    values before running defers, so the mutation must stay invisible
    outside, but it is visible to later defers),
  - `or_return` chains over 2-3 procedures, `or_else` with a defer in
    scope, `or_break`/`or_continue`,
  - error-union returns: multi-result `(int, Error)`, `(int, bool)` and
    `union { int, Error }` style, mixed in one program.

Every event appends one digit to a global trace and a final state line
prints the counter and the trace, so direct and SSA are compared by stdout
(and exit code).  The program for a seed is fully deterministic (a local
splitmix64 PRNG; no dependence on Python's random module), so a failed
sweep can be re-run with just its seed.

usage:
  tools/defer_diff_gen.py --seed 200               # print the program
  tools/defer_diff_gen.py --sweep 200 --count 20   # direct vs SSA differential
  tools/defer_diff_gen.py --minimize prog.odin     # ddmin a diverging program

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout and compares stdout and exit
code; a divergence keeps the program under --keep for minimization.  With
--oracle the official compiler also builds the program: on a divergence it
classifies which backend matches it, and with --oracle-all it cross-checks
every seed (a shared frontend bug is invisible to direct-vs-SSA alone).
Pass --odin-root (or export ODIN_ROOT) so the generated programs can import
core:fmt.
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

    def weighted(self, items):
        total = sum(w for _, w in items)
        r = self.range(total)
        for it, w in items:
            if r < w:
                return it
            r -= w
        return items[-1][0]

    def shuffle(self, seq):
        seq = list(seq)
        for i in range(len(seq) - 1, 0, -1):
            j = self.range(i + 1)
            seq[i], seq[j] = seq[j], seq[i]
        return seq


HELPERS = """Error :: enum { None, Bad, Worse, Fatal }

E :: enum { a, b, c }

EU :: union { int, Error, [32]u8 }

tlen: int
trace: [4096]u8
n: int

mark :: proc(k: u8) {
	trace[tlen] = '0' + k
	tlen += 1
	n += int(k)
}

bump :: proc(p: ^int, k: int) {
	p^ += k
	mark(u8(k))
}

gi :: proc(x: int) -> int {
	return x * 2 + 1
}

gb :: proc(x: int) -> (v: int, ok: bool) {
	if x % 3 == 2 {
		return 0, false
	}
	return x + 1, true
}

ge :: proc(x: int) -> (v: int, err: Error) {
	if x < 0 {
		return 0, .Bad
	}
	if x % 5 == 4 {
		return 0, .Worse
	}
	return x + 2, .None
}

gu :: proc(x: int) -> EU {
	if x < 0 {
		return Error.Bad
	}
	return x + 3
}

gchain :: proc(x: int) -> (v: int, err: Error) {
	defer mark(1)
	v = x
	w := ge(v) or_return
	defer mark(2)
	z := ge(w + 1) or_return
	return z + 1, .None
}

gbool_chain :: proc(x: int) -> (v: int, ok: bool) {
	defer mark(3)
	w := gb(x) or_return
	return w + 1, true
}

gfb :: proc() -> int {
	mark(6)
	return 6
}

uchain :: proc(x: int) -> EU {
	defer mark(4)
	v := ge(x) or_return
	return EU(v * 2 + 1)
}

eu_print :: proc(tag: string, u: EU) {
	if v, ok := u.(int); ok {
		fmt.printf("%s int %d\\n", tag, v)
	} else if e, is_err := u.(Error); is_err {
		fmt.printf("%s err %d\\n", tag, int(e))
	} else {
		fmt.printf("%s nil\\n", tag)
	}
}"""


class Gen:
    def __init__(self, seed):
        self.uses_intrinsics = False
        self.seed = seed
        self.rng = Rng(seed)
        self.lines = []
        self.indent = 0
        self.uniq = 0
        self.procs = []  # dicts: name, kind, named, idx
        self.cur = None

    # -- emission helpers ---------------------------------------------------
    def add(self, line=""):
        self.lines.append(line)

    def emit(self, text=""):
        if text:
            self.lines.append("\t" * self.indent + text)
        else:
            self.lines.append("")

    def op(self):
        self.emit("// op")

    def fresh(self, prefix):
        n = self.uniq
        self.uniq += 1
        return "z%s%d" % (prefix, n)

    # -- conditions and values ----------------------------------------------
    def cond(self):
        return self.rng.choice([
            "x % 2 == 0", "x % 3 != 1", "x > 2", "acc % 2 == 1", "acc < 0",
            "x == 0", "acc > 5",
        ])

    def mark_dyn(self):
        """mark() of a runtime expression, always a printable digit."""
        return "mark(u8((%s) & 7))" % self.rng.choice(["acc", "x", "acc + x", "acc - x"])

    # -- statements ---------------------------------------------------------
    def stmt(self):
        rng = self.rng
        named = self.cur["named"]
        kind = self.cur["kind"]
        choices = [
            ("mark", 4), ("defer_mark", 4), ("defer_bump", 2), ("defer_block", 5),
            ("defer_capture", 3), ("defer_mut", 4 if named else 0),
            ("defer_err", 3 if kind in ("p_me", "p_ue") else 0),
            ("defer_union", 3 if kind in ("p_eu", "p_ue") else 0),
            ("nested_block", 3), ("if_block", 3), ("loop_defer", 4),
            ("switch_defer", 2), ("call_or_return", 4 if kind != "p_int" else 0), ("call_or_else", 2),
            ("call_plain", 3), ("early_return", 2), ("nested_or_return", 3), ("mem_return", 3), ("defer_local_return", 3),
            ("named_bare_return", 2 if kind in ("p_me", "p_ue") else 0),
            ("chain_call", 2 if self.cur["idx"] > 0 else 0),
            ("switch_fallthrough", 2), ("partial_switch", 2),
            ("nested_loops", 2), ("for_slice_ref", 2),
            ("map_or_return", 3 if kind == "p_mb" else 0),
            ("assert_or_return", 2 if kind == "p_mb" else 0),
            ("overflow_or_return", 2 if kind == "p_mb" else 0),
        ]
        choices = [(c, w) for c, w in choices if w > 0]
        getattr(self, "t_" + rng.weighted(choices))()

    def t_mark(self):
        self.op()
        self.emit("mark(%d)" % self.rng.range(10))

    def t_defer_mark(self):
        self.op()
        self.emit("defer mark(%d)" % self.rng.range(10))

    def t_defer_bump(self):
        self.op()
        if self.rng.range(2):
            self.emit("defer bump(&n, %d)" % (1 + self.rng.range(3)))
        else:
            self.emit("defer bump(&n, int(acc & 3))")

    def t_defer_block(self):
        self.op()
        self.emit("defer {")
        self.indent += 1
        self.gen_defer_items(1 + self.rng.range(3))
        self.indent -= 1
        self.emit("}")

    def gen_defer_items(self, count):
        rng = self.rng
        kind = self.cur["kind"]
        for _ in range(count):
            k = rng.range(9)
            if k == 0:
                self.emit("mark(%d)" % rng.range(10))
            elif k == 1:
                self.emit("mark(u8(acc & 7))")
            elif k == 2:
                self.emit("defer mark(%d)" % rng.range(10))
            elif k == 3:
                self.emit("for j in 0..<2 {")
                self.indent += 1
                self.emit("mark(u8(j & 7))")
                self.emit("if j == 0 {")
                self.indent += 1
                self.emit("continue")
                self.indent -= 1
                self.emit("}")
                self.indent -= 1
                self.emit("}")
            elif k == 4:
                self.emit("if acc % 2 == 0 {")
                self.indent += 1
                self.emit("mark(%d)" % rng.range(10))
                self.indent -= 1
                self.emit("} else {")
                self.indent += 1
                self.emit("bump(&n, %d)" % (1 + rng.range(3)))
                self.indent -= 1
                self.emit("}")
            elif k == 5 and kind in ("p_me", "p_ue"):
                self.emit("if err != .None {")
                self.indent += 1
                self.emit("mark(%d)" % rng.range(10))
                self.indent -= 1
                self.emit("}")
            elif k == 6 and kind in ("p_eu", "p_ue"):
                self.emit("if _, is_err := res.(Error); is_err {")
                self.indent += 1
                self.emit("mark(%d)" % rng.range(10))
                self.indent -= 1
                self.emit("}")
            elif k == 7:
                # runs while the deferred block executes: later defers of the
                # same block see the new value, the return value does not.
                self.emit("acc += %d" % (1 + rng.range(4)))
            elif k == 8 and self.cur["idx"] > 0:
                self.emit("%s(x)" % self.procs[rng.range(self.cur["idx"])]["name"])
            else:
                self.emit("bump(&n, %d)" % (1 + rng.range(3)))

    def t_defer_capture(self):
        # Operand captured at defer time vs. variable read at scope exit.
        rng = self.rng
        m = 1 + rng.range(3)
        self.op()
        self.emit("for i in 0..<3 {")
        self.indent += 1
        self.emit("k := i * %d" % m)
        self.emit("defer mark(u8(k & 7))")
        self.emit("defer {")
        self.indent += 1
        self.emit("mark(u8(k & 7))")
        self.indent -= 1
        self.emit("}")
        self.emit("defer mark(u8(i & 7))")
        self.emit("defer {")
        self.indent += 1
        self.emit("mark(u8(i & 7))")
        self.indent -= 1
        self.emit("}")
        self.emit("pr := &k")
        self.emit("defer mark(u8(pr^ & 7))")
        self.emit("k += 1")
        self.emit("acc += k")
        if rng.range(2):
            self.emit("if i == 1 {")
            self.indent += 1
            self.emit("continue")
            self.indent -= 1
            self.emit("}")
        self.emit("mark(u8(k & 7))")
        self.indent -= 1
        self.emit("}")

    def t_defer_mut(self):
        rng = self.rng
        k = 1 + rng.range(9)
        kind = self.cur["kind"]
        self.op()
        if kind == "p_me":
            c = rng.range(3)
            if c == 0:
                self.emit("defer { res += %d }" % k)
            elif c == 1:
                # the oracle rejects a plain assignment to a named result in a
                # defer, so mutate through a pointer or a compound assignment
                rp = self.fresh("p")
                self.emit("%s := &res" % rp)
                self.emit("defer { %s^ -= %d }" % (rp, k))
            else:
                self.emit("defer {")
                self.indent += 1
                self.emit("res *= 2")
                self.emit("res += %d" % k)
                self.indent -= 1
                self.emit("}")
        elif kind == "p_mb":
            if rng.range(2):
                self.emit("defer { res += %d }" % k)
            else:
                bp = self.fresh("p")
                self.emit("%s := &ok" % bp)
                self.emit("defer { %s^ = !%s^ }" % (bp, bp))
        elif kind in ("p_eu", "p_ue"):
            if kind == "p_ue" and rng.range(3) == 0:
                ep = self.fresh("p")
                up2 = self.fresh("p")
                self.emit("%s := &err" % ep)
                self.emit("%s := &res" % up2)
                self.emit("defer { %s^ = EU(int(%s^)) }" % (up2, ep))
            elif rng.range(2):
                # a nested assignment is accepted by the oracle (only a direct
                # one is an error) but still does not change the returned value
                self.emit("defer {")
                self.indent += 1
                self.emit("if v, is_int := res.(int); is_int {")
                self.indent += 1
                self.emit("res = v + %d" % k)
                self.indent -= 1
                self.emit("} else {")
                self.indent += 1
                self.emit("res = Error.Fatal")
                self.indent -= 1
                self.emit("}")
                self.indent -= 1
                self.emit("}")
            else:
                up = self.fresh("p")
                self.emit("%s := &res" % up)
                self.emit("defer { %s^ = EU(%d) }" % (up, k))
        else:
            self.emit("defer { acc += %d }" % k)

    def t_defer_err(self):
        rng = self.rng
        k = rng.range(10)
        self.op()
        if rng.range(2):
            self.emit("defer if err != .None {")
            self.indent += 1
            self.emit("mark(%d)" % k)
            self.indent -= 1
            self.emit("}")
        else:
            self.emit("defer {")
            self.indent += 1
            self.emit("if err != .None {")
            self.indent += 1
            self.emit("mark(%d)" % k)
            self.indent -= 1
            self.emit("}")
            self.indent -= 1
            self.emit("}")

    def t_defer_union(self):
        rng = self.rng
        k = rng.range(10)
        self.op()
        self.emit("defer {")
        self.indent += 1
        self.emit("if _, is_err := res.(Error); is_err {")
        self.indent += 1
        self.emit("mark(%d)" % k)
        self.indent -= 1
        self.emit("} else {")
        self.indent += 1
        self.emit("mark(%d)" % (9 - k))
        self.indent -= 1
        self.emit("}")
        self.indent -= 1
        self.emit("}")

    def t_nested_block(self):
        rng = self.rng
        self.op()
        self.emit("{")
        self.indent += 1
        self.emit("defer mark(%d)" % rng.range(10))
        self.emit("acc += %d" % (1 + rng.range(5)))
        if rng.range(2):
            self.emit("if acc % 2 == 0 {")
            self.indent += 1
            self.emit("defer mark(%d)" % rng.range(10))
            self.emit("mark(u8(acc & 7))")
            self.indent -= 1
            self.emit("}")
        self.emit("mark(%d)" % rng.range(10))
        self.indent -= 1
        self.emit("}")

    def t_if_block(self):
        rng = self.rng
        self.op()
        self.emit("if %s {" % self.cond())
        self.indent += 1
        self.emit("defer mark(%d)" % rng.range(10))
        self.emit("acc += %d" % (1 + rng.range(5)))
        if rng.range(3) == 0:
            self.simple_return()
        else:
            self.emit(self.mark_dyn())
        self.indent -= 1
        self.emit("} else {")
        self.indent += 1
        self.emit("defer mark(%d)" % rng.range(10))
        self.emit("acc -= %d" % (1 + rng.range(5)))
        self.emit(self.mark_dyn())
        self.indent -= 1
        self.emit("}")

    def simple_return(self):
        rng = self.rng
        k = rng.range(10)
        kind = self.cur["kind"]
        if kind == "p_int":
            self.emit("return acc + %d" % k)
        elif kind == "p_mb":
            if rng.range(2):
                self.emit("return acc + %d, false" % k)
            else:
                self.emit("ok = false")
                self.emit("return")
        elif kind == "p_me":
            if rng.range(2):
                self.emit("return acc + %d, .Bad" % k)
            else:
                self.emit("err = .Worse")
                self.emit("return")
        elif kind == "p_ue":
            if rng.range(2):
                self.emit("return EU(x + %d), .Bad" % k)
            else:
                self.emit("err = .Worse")
                self.emit("return")
        else:
            if rng.range(2):
                self.emit("return EU(x + %d)" % k)
            else:
                self.emit("res = EU(Error.Fatal)")
                self.emit("return")

    def t_loop_defer(self):
        rng = self.rng
        form = rng.range(4) if self.cur["kind"] == "p_int" else rng.range(5)
        self.op()
        self.emit("for i in 0..<3 {")
        self.indent += 1
        self.emit("defer mark(u8(i & 7))")
        self.emit("defer { mark(u8(i & 7)) }")
        lv = self.fresh("v")
        if form == 0:
            self.emit("%s := gb(x + i) or_break" % lv)
            self.emit("acc += %s" % lv)
        elif form == 1:
            self.emit("%s := gb(x + i) or_continue" % lv)
            self.emit("acc += %s" % lv)
        elif form == 2:
            lo = self.fresh("o")
            self.emit("%s, %s := gb(x + i)" % (lv, lo))
            self.emit("if !%s {" % lo)
            self.indent += 1
            self.emit("break")
            self.indent -= 1
            self.emit("}")
            self.emit("acc += %s" % lv)
        elif form == 3:
            if rng.range(2):
                self.simple_return()
            else:
                self.emit("acc += i")
        else:
            if self.cur["kind"] == "p_mb":
                self.emit("%s := gbool_chain(x + i) or_return" % lv)
            else:
                self.emit("%s := gchain(x + i) or_return" % lv)
            self.emit("acc += %s" % lv)
        self.indent -= 1
        self.emit("}")

    def t_switch_defer(self):
        rng = self.rng
        self.op()
        self.emit("switch x % 3 {")
        self.indent += 1
        for c in range(3):
            self.emit("case %d:" % c if c < 2 else "case:")
            self.indent += 1
            self.emit("defer mark(%d)" % rng.range(10))
            self.emit("acc += %d" % (c + 1))
            self.emit(self.mark_dyn())
            self.indent -= 1
        self.indent -= 1
        self.emit("}")

    def t_call_or_return(self):
        rng = self.rng
        k = rng.range(7)
        kind = self.cur["kind"]
        v = self.fresh("v")
        self.op()
        if kind == "p_me":
            me = self.chain_callee("p_me") if self.cur["idx"] > 0 else None
            ue = self.chain_callee("p_ue") if self.cur["idx"] > 0 else None
            if ue and rng.range(3) == 0:
                # memory-class value part through or_return
                vv = self.fresh("v")
                self.emit("%s := %s(x + %d) or_return" % (v, ue, k))
                self.emit("if %s, is_int := %s.(int); is_int {" % (vv, v))
                self.indent += 1
                self.emit("res += %s" % vv)
                self.indent -= 1
                self.emit("} else {")
                self.indent += 1
                self.emit("res -= 1")
                self.indent -= 1
                self.emit("}")
            elif me and rng.range(2):
                self.emit("%s := %s(x + %d) or_return" % (v, me, k))
                self.emit("res += %s" % v)
                self.emit("mark(u8(%s & 7))" % v)
            else:
                self.emit("%s := gchain(x + %d) or_return" % (v, k))
                self.emit("res += %s" % v)
                self.emit("mark(u8(%s & 7))" % v)
        elif kind == "p_mb":
            self.emit("%s := gbool_chain(x + %d) or_return" % (v, k))
            self.emit("res += %s" % v)
            self.emit("mark(u8(%s & 7))" % v)
        else:
            ue = self.chain_callee("p_ue") if self.cur["idx"] > 0 else None
            if ue and rng.range(2):
                vv = self.fresh("v")
                self.emit("%s := %s(x + %d) or_return" % (v, ue, k))
                self.emit("res = %s" % v)
                self.emit("if %s, is_int := %s.(int); is_int {" % (vv, v))
                self.indent += 1
                self.emit("mark(u8(%s & 7))" % vv)
                self.indent -= 1
                self.emit("} else {")
                self.indent += 1
                self.emit("mark(8)")
                self.indent -= 1
                self.emit("}")
            elif kind == "p_eu" and rng.range(3) == 0:
                self.emit("uchain(x + %d) or_return" % k)
                self.emit("mark(9)")
            else:
                self.emit("%s := gchain(x + %d) or_return" % (v, k))
                self.emit("res = EU(%s)" % v)
                self.emit("mark(u8(%s & 7))" % v)

    def chain_callee(self, kind):
        pool = [p["name"] for p in self.procs[:self.cur["idx"]] if p["kind"] == kind]
        return self.rng.choice(pool) if pool else None

    def t_call_or_else(self):
        rng = self.rng
        k = rng.range(7)
        fb = rng.range(10)
        self.op()
        self.emit("defer mark(%d)" % rng.range(10))
        ue = self.chain_callee("p_ue") if self.cur["idx"] > 0 else None
        if ue and rng.range(3) == 0:
            # memory-class value part through or_else
            u = self.fresh("u")
            vv = self.fresh("v")
            self.emit("%s := %s(x + %d) or_else EU(%d)" % (u, ue, k, fb))
            if self.cur["kind"] in ("p_eu", "p_ue"):
                self.emit("res = %s" % u)
            self.emit("if %s, is_int := %s.(int); is_int {" % (vv, u))
            self.indent += 1
            if self.cur["kind"] not in ("p_eu", "p_ue"):
                if self.cur["named"]:
                    self.emit("res += %s" % vv)
                else:
                    self.emit("acc += %s" % vv)
            self.emit("mark(u8(%s & 7))" % vv)
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("mark(7)")
            self.indent -= 1
            self.emit("}")
            return
        v = self.fresh("v")
        if rng.range(3) == 0:
            self.emit("%s := ge(x + %d) or_else gfb()" % (v, k))
        elif rng.range(2):
            self.emit("%s := ge(x + %d) or_else %d" % (v, k, fb))
        else:
            self.emit("%s := gb(x + %d) or_else %d" % (v, k, fb))
        if self.cur["kind"] in ("p_eu", "p_ue"):
            self.emit("res = EU(%s)" % v)
        elif self.cur["named"]:
            self.emit("res += %s" % v)
        else:
            self.emit("acc += %s" % v)
        self.emit("mark(u8(%s & 7))" % v)

    def t_call_plain(self):
        rng = self.rng
        k = rng.range(7)
        form = rng.range(4) if self.cur["kind"] == "p_int" else rng.range(5)
        self.op()
        if form == 0:
            u = self.fresh("u")
            t = self.fresh("t")
            self.emit("%s := gu(x + %d)" % (u, k))
            self.emit("switch %s in %s {" % (t, u))
            self.indent += 1
            self.emit("case int:")
            self.indent += 1
            self.emit("mark(u8(%s & 7))" % t)
            self.indent -= 1
            self.emit("case Error:")
            self.indent += 1
            self.emit("mark(8)")
            self.indent -= 1
            self.emit("case [32]u8:")
            self.indent += 1
            self.emit("mark(9)")
            self.indent -= 1
            self.indent -= 1
            self.emit("}")
        elif form == 1:
            v = self.fresh("v")
            e = self.fresh("e")
            self.emit("%s, %s := ge(x + %d)" % (v, e, k))
            self.emit("if %s != .None {" % e)
            self.indent += 1
            self.emit("mark(6)")
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("mark(u8(%s & 7))" % v)
            self.indent -= 1
            self.emit("}")
        elif form == 2:
            v = self.fresh("v")
            b = self.fresh("b")
            self.emit("%s, %s := gb(x + %d)" % (v, b, k))
            self.emit("if %s {" % b)
            self.indent += 1
            self.emit("mark(u8(%s & 7))" % v)
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("mark(5)")
            self.indent -= 1
            self.emit("}")
        else:
            v = self.fresh("v")
            self.emit("%s := gi(x + %d)" % (v, k))
            self.emit("acc += %s" % v)
            self.emit("mark(u8(%s & 7))" % v)

    def t_chain_call(self):
        rng = self.rng
        callee = self.procs[rng.range(self.cur["idx"])]
        k = rng.range(7)
        name = callee["name"]
        ck = callee["kind"]
        self.op()
        if ck == "p_int":
            v = self.fresh("v")
            self.emit("%s := %s(x + %d)" % (v, name, k))
            self.emit("acc += %s" % v)
        elif ck == "p_mb":
            v = self.fresh("v")
            b = self.fresh("b")
            self.emit("%s, %s := %s(x + %d)" % (v, b, name, k))
            self.emit("if %s {" % b)
            self.indent += 1
            self.emit("acc += %s" % v)
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("acc -= 1")
            self.indent -= 1
            self.emit("}")
        elif ck == "p_me":
            v = self.fresh("v")
            e = self.fresh("e")
            self.emit("%s, %s := %s(x + %d)" % (v, e, name, k))
            self.emit("if %s == .None {" % e)
            self.indent += 1
            self.emit("acc += %s" % v)
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("acc -= 1")
            self.indent -= 1
            self.emit("}")
        elif ck == "p_eu":
            u = self.fresh("u")
            v = self.fresh("v")
            self.emit("%s := %s(x + %d)" % (u, name, k))
            self.emit("if %s, is_int := %s.(int); is_int {" % (v, u))
            self.indent += 1
            self.emit("acc += %s" % v)
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("acc -= 1")
            self.indent -= 1
            self.emit("}")
        else:
            u = self.fresh("u")
            v = self.fresh("v")
            e = self.fresh("e")
            self.emit("%s, %s := %s(x + %d)" % (u, e, name, k))
            self.emit("if %s, is_int := %s.(int); is_int {" % (v, u))
            self.indent += 1
            self.emit("acc += %s" % v)
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("acc -= 1 + int(%s)" % e)
            self.indent -= 1
            self.emit("}")

    def t_nested_or_return(self):
        # or_return from inside nested blocks: every pending defer of every
        # scope runs on the error path, innermost first.
        rng = self.rng
        kind = self.cur["kind"]
        if kind == "p_int":
            return self.t_nested_block()
        self.op()
        self.emit("{")
        self.indent += 1
        self.emit("defer mark(%d)" % rng.range(10))
        self.emit("if x % 2 == 0 {")
        self.indent += 1
        self.emit("defer mark(%d)" % rng.range(10))
        if kind in ("p_eu", "p_ue"):
            self.emit("v := gchain(x + %d) or_return" % rng.range(5))
            self.emit("res = EU(v)")
        elif kind == "p_me":
            self.emit("v := gchain(x + %d) or_return" % rng.range(5))
            self.emit("res += v")
        else:
            self.emit("v := gbool_chain(x + %d) or_return" % rng.range(5))
            self.emit("res += v")
        self.emit("mark(%d)" % rng.range(10))
        self.indent -= 1
        self.emit("}")
        self.emit("mark(%d)" % rng.range(10))
        self.indent -= 1
        self.emit("}")

    def t_switch_fallthrough(self):
        # a fallthrough out of a case runs that case's defers first
        rng = self.rng
        self.op()
        self.emit("switch x % 4 {")
        self.indent += 1
        self.emit("case 0:")
        self.indent += 1
        self.emit("defer mark(%d)" % rng.range(10))
        self.emit("acc += 1")
        self.emit("fallthrough")
        self.indent -= 1
        self.emit("case 1:")
        self.indent += 1
        self.emit("defer mark(%d)" % rng.range(10))
        self.emit("acc += 2")
        self.indent -= 1
        self.emit("case 2, 3:")
        self.indent += 1
        self.emit("defer mark(%d)" % rng.range(10))
        self.emit("acc += 3")
        self.indent -= 1
        self.indent -= 1
        self.emit("}")

    def t_partial_switch(self):
        rng = self.rng
        self.op()
        self.emit("#partial switch E(x %% 3) {".replace('%%', '%'))
        self.indent += 1
        cases = rng.shuffle(["a", "b", "c"])[:1 + rng.range(2)]
        for c in cases:
            self.emit("case .%s:" % c)
            self.indent += 1
            self.emit("defer mark(%d)" % rng.range(10))
            self.emit("acc += %d" % (1 + rng.range(3)))
            self.indent -= 1
        self.indent -= 1
        self.emit("}")

    def t_nested_loops(self):
        rng = self.rng
        self.op()
        self.emit("for i in 0..<2 {")
        self.indent += 1
        self.emit("defer mark(u8(i))")
        self.emit("for j in 0..<2 {")
        self.indent += 1
        self.emit("defer mark(u8(j + 3))")
        self.emit("acc += i * j + 1")
        if rng.range(2):
            self.emit("if j == 1 {")
            self.indent += 1
            self.emit("break")
            self.indent -= 1
            self.emit("}")
        self.indent -= 1
        self.emit("}")
        self.emit("acc += 1")
        self.indent -= 1
        self.emit("}")

    def t_for_slice_ref(self):
        rng = self.rng
        arr = self.fresh("ar")
        v = self.fresh("v")
        self.op()
        self.emit("{")
        self.indent += 1
        self.emit("%s := [3]int{1, 2, 3}" % arr)
        self.emit("for &%s in %s {" % (v, arr))
        self.indent += 1
        self.emit("defer mark(u8(%s & 7))" % v)
        self.emit("defer { mark(u8(%s & 7)) }" % v)
        self.emit("%s += %d" % (v, 1 + rng.range(3)))
        self.emit("acc += %s" % v)
        self.indent -= 1
        self.emit("}")
        self.emit("acc += %s[0]" % arr)
        self.indent -= 1
        self.emit("}")

    def t_map_or_return(self):
        # map-index or_return: the error part is the ok bool, produced by a
        # runtime helper rather than a call result.
        rng = self.rng
        m = self.fresh("m")
        v = self.fresh("v")
        self.op()
        self.emit("{")
        self.indent += 1
        self.emit("%s := make(map[int]int)" % m)
        self.emit("%s[1] = 5" % m)
        self.emit("%s[2] = 6" % m)
        self.emit("defer mark(%d)" % rng.range(10))
        self.emit("%s := %s[x & 1] or_return" % (v, m))
        self.emit("res += %s" % v)
        self.emit("delete(%s)" % m)
        self.indent -= 1
        self.emit("}")

    def t_assert_or_return(self):
        rng = self.rng
        u = self.fresh("u")
        v = self.fresh("v")
        self.op()
        self.emit("%s := EU(x + 1)" % u)
        self.emit("%s := %s.(int) or_return" % (v, u))
        self.emit("res += %s" % v)
        self.emit("mark(%d)" % rng.range(10))

    def t_overflow_or_return(self):
        # overflow or_return: the error edge actually executes
        rng = self.rng
        w = self.fresh("w")
        self.uses_intrinsics = True
        self.op()
        self.emit("%s := intrinsics.overflow_add(x, max(int)) or_return" % w)
        self.emit("res += %s" % w)
        self.emit("mark(%d)" % rng.range(10))

    def t_early_return(self):
        self.op()
        self.emit("if %s {" % self.cond())
        self.indent += 1
        self.emit("mark(%d)" % self.rng.range(10))
        self.simple_return()
        self.indent -= 1
        self.emit("}")

    def t_mem_return(self):
        rng = self.rng
        uid = self.fresh("m")
        k = rng.range(10)
        kind = self.cur["kind"]
        self.op()
        self.emit("{")
        self.indent += 1
        if kind in ("p_eu", "p_ue"):
            self.emit("%s: EU = EU(acc + %d)" % (uid, k))
            self.emit("defer { %s = Error.Fatal }" % uid)
        else:
            self.emit("%s := acc + %d" % (uid, k))
            self.emit("defer { %s = 99 }" % uid)
        self.emit("if %s {" % self.cond())
        self.indent += 1
        if kind == "p_int":
            self.emit("return %s" % uid)
        elif kind == "p_mb":
            self.emit("return %s, true" % uid)
        elif kind == "p_me":
            self.emit("return %s, .None" % uid)
        elif kind == "p_ue":
            self.emit("return %s, .None" % uid)
        else:
            self.emit("return %s" % uid)
        self.indent -= 1
        self.emit("}")
        self.indent -= 1
        self.emit("}")
        self.emit("mark(%d)" % rng.range(10))

    def t_defer_local_return(self):
        # The defer is registered in the proc scope before the return: the
        # returned value is fixed at the return statement, the deferred
        # mutation of the local is invisible to the caller.
        rng = self.rng
        uid = self.fresh("q")
        k = rng.range(10)
        kind = self.cur["kind"]
        self.op()
        if kind in ("p_eu", "p_ue"):
            self.emit("%s: EU = EU(acc + %d)" % (uid, k))
            self.emit("defer { %s = Error.Fatal }" % uid)
        else:
            self.emit("%s := acc + %d" % (uid, k))
            self.emit("defer { %s += 100 }" % uid)
        self.emit("if %s {" % self.cond())
        self.indent += 1
        self.emit("mark(%d)" % rng.range(10))
        if kind == "p_int":
            self.emit("return %s" % uid)
        elif kind == "p_mb":
            self.emit("return %s, true" % uid)
        elif kind == "p_me":
            self.emit("return %s, .None" % uid)
        elif kind == "p_ue":
            self.emit("return %s, .None" % uid)
        else:
            self.emit("return %s" % uid)
        self.indent -= 1
        self.emit("}")
        if kind in ("p_eu", "p_ue"):
            self.emit("if v, is_int := %s.(int); is_int {" % uid)
            self.indent += 1
            self.emit("mark(u8(v & 7))")
            self.indent -= 1
            self.emit("} else {")
            self.indent += 1
            self.emit("mark(9)")
            self.indent -= 1
            self.emit("}")
        else:
            self.emit("mark(u8(%s & 7))" % uid)

    def t_named_bare_return(self):
        rng = self.rng
        self.op()
        self.emit("if %s {" % self.cond())
        self.indent += 1
        self.emit("err = .Bad")
        self.emit("mark(%d)" % rng.range(10))
        self.emit("return")
        self.indent -= 1
        self.emit("}")

    # -- procedures ---------------------------------------------------------
    def gen_proc(self, kind):
        idx = len(self.procs)
        name = "P%d" % idx
        named = kind != "p_int"
        self.cur = {"name": name, "kind": kind, "named": named, "idx": idx}
        self.procs.append(self.cur)
        self.add("")
        if kind == "p_int":
            ret = " -> int"
        elif kind == "p_mb":
            ret = " -> (res: int, ok: bool)"
        elif kind == "p_me":
            ret = " -> (res: int, err: Error)"
        elif kind == "p_ue":
            ret = " -> (res: EU, err: Error)"
        else:
            ret = " -> (res: EU)"
        self.add("%s :: proc(x: int)%s {" % (name, ret))
        self.indent = 1
        self.emit("acc := x * 3 + 1")
        if kind == "p_me":
            self.emit("res = 0")
            self.emit("err = .None")
        elif kind == "p_ue":
            self.emit("res = EU(0)")
            self.emit("err = .None")
        elif kind == "p_mb":
            self.emit("res = 0")
            self.emit("ok = true")
        elif kind == "p_eu":
            self.emit("res = EU(0)")
        count = 8 + self.rng.range(12)
        for _ in range(count):
            self.stmt()
        if kind == "p_int":
            self.emit("return acc")
        elif kind == "p_mb":
            self.emit("return res, ok")
        elif kind == "p_me":
            self.emit("return res, err")
        elif kind == "p_ue":
            self.emit("return res, err")
        else:
            self.emit("return res")
        self.indent = 0
        self.add("}")

    def gen_main(self):
        self.add("")
        self.add("main :: proc() {")
        self.indent = 1
        for p in self.procs:
            name = p["name"]
            self.emit("for x in 0..=6 {")
            self.indent += 1
            if p["kind"] == "p_int":
                self.emit("r := %s(x)" % name)
                self.emit('fmt.printf("%s(%%d) = %%d\\n", x, r)' % name)
            elif p["kind"] == "p_mb":
                self.emit("r, b := %s(x)" % name)
                self.emit('fmt.printf("%s(%%d) = %%d %%d\\n", x, r, int(b))' % name)
            elif p["kind"] == "p_me":
                self.emit("r, e := %s(x)" % name)
                self.emit('fmt.printf("%s(%%d) = %%d %%d\\n", x, r, int(e))' % name)
            elif p["kind"] == "p_ue":
                self.emit("u, e := %s(x)" % name)
                self.emit('eu_print("%s(%%d)", u)' % name)
                self.emit('fmt.printf("%s(%%d) err %%d\\n", x, int(e))' % name)
            else:
                self.emit("u := %s(x)" % name)
                self.emit('eu_print("%s(%%d)", u)' % name)
            self.indent -= 1
            self.emit("}")
        self.emit('fmt.printf("FINAL n=%d tlen=%d trace=%s\\n", n, tlen, string(trace[:tlen]))')
        self.indent = 0
        self.add("}")

    def gen(self):
        rng = self.rng
        self.uses_intrinsics = False
        self.add("// generated by tools/defer_diff_gen.py --seed %d" % self.seed)
        self.add("package main")
        self.add("")
        self.add("__IMPORTS__")
        self.add("")
        for line in HELPERS.splitlines():
            self.add(line)
        kinds = ["p_me", "p_eu"]
        extra = ["p_int", "p_mb", "p_me", "p_eu", "p_ue", "p_int"]
        n = 3 + rng.range(3)
        while len(kinds) < n:
            kinds.append(rng.choice(extra))
        kinds = rng.shuffle(kinds)
        for kind in kinds:
            self.gen_proc(kind)
        self.gen_main()
        imports = 'import "core:fmt"'
        if self.uses_intrinsics:
            imports += '\nimport "base:intrinsics"'
        out = []
        for line in self.lines:
            if line == "__IMPORTS__":
                out.append(imports)
            else:
                out.append(line)
        return "\n".join(out) + "\n"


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
    cmd = [odinc, "build", src, "-file", "-out:" + out, "-no-cache"]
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


def env_for(opts):
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    return env


def same(a, b):
    return a[0] == b[0] and a[1] == b[1]


def one_seed(seed, opts, workdir):
    src = os.path.join(workdir, "seed_%d.odin" % seed)
    with open(src, "w") as f:
        f.write(gen_program(seed))
    env = env_for(opts)
    res = {}
    for backend in ("direct", "ssa"):
        out = os.path.join(workdir, "seed_%d_%s" % (seed, backend))
        res[backend] = build_and_run(opts.odinc, src, out, backend, env,
                                    opts.build_timeout, opts.run_timeout)
    d, s = res["direct"], res["ssa"]
    if opts.oracle and (opts.oracle_all or not same(d, s)):
        res["oracle"] = oracle_result(opts, src, workdir, env, seed)
    o = res.get("oracle")
    if d[0] == "build-fail" and s[0] == "build-fail":
        return (seed, {"invalid": True}, res)
    if d[0] == "timeout" or s[0] == "timeout":
        return (seed, {"timeout": True}, res)
    if not same(d, s):
        return (seed, {"diverge": True}, res)
    if o is not None and not same(d, o):
        return (seed, {"oracle_diff": True}, res)
    return (seed, None, res)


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


def describe(name, out, ref_name, ref):
    if out[0] != ref[0]:
        return "  %s exit %r vs %s exit %r" % (name, out[0], ref_name, ref[0])
    diff = first_diff_entries(out[1].splitlines(), ref[1].splitlines())
    if diff:
        return "  %s vs %s first stdout diff at line %d:\n    %s: %s\n    %s: %s" % (
            name, ref_name, diff[0], name, diff[1], ref_name, diff[2])
    return "  %s and %s agree on stdout, stderr differs: %r vs %r" % (
        name, ref_name, out[2][-300:], ref[2][-300:])


def report(seed, detail, res, keep):
    d, s = res["direct"], res["ssa"]
    o = res.get("oracle")
    if detail.get("diverge"):
        print("seed %d: DIVERGE  direct vs ssa" % seed)
        print(describe("direct", d, "ssa", s))
    else:
        print("seed %d: ORACLE-DIFF  direct == ssa, both differ from the oracle" % seed)
        print(describe("direct", d, "oracle", o))
    if o is not None:
        for name, out in (("direct", d), ("ssa", s)):
            if out[0] == o[0] and (out[0] != 0 or out[1] == o[1]):
                print("  oracle: %s matches the oracle" % name)
            else:
                print("  oracle: %s differs from the oracle" % name)
    for name in ("direct", "ssa", "oracle"):
        out = res.get(name)
        if out is not None:
            save_out(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), out)
    print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="defer_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    counts = {"clean": 0, "diverge": 0, "oracle_diff": 0, "invalid": 0, "timeout": 0}
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, detail, res = fut.result()
            done += 1
            if detail is None:
                counts["clean"] += 1
                for suffix in (".odin", "_direct", "_ssa", "_oracle"):
                    p = os.path.join(keep, "seed_%d%s" % (seed, suffix))
                    if os.path.exists(p):
                        os.unlink(p)
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad += 1
            key = next(iter(detail))
            counts[key] += 1
            if detail.get("invalid"):
                print("seed %d: INVALID  both backends failed to build: %r" % (
                    seed, res["direct"][2][-500:]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                print("seed %d: TIMEOUT  a backend timed out" % seed)
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            report(seed, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d diverge, %d oracle-diff, %d invalid, %d timeout (work dir %s)" % (
        done, opts.sweep, counts["clean"], counts["diverge"], counts["oracle_diff"],
        counts["invalid"], counts["timeout"], keep))
    return 1 if bad else 0


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l.strip() == "// op"]
    workdir = tempfile.mkdtemp(prefix="defer_min_",
                              dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = env_for(opts)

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
        if d[0] == "timeout" or s[0] == "timeout":
            return False
        o = None
        if opts.oracle:
            oout = os.path.join(workdir, "min_oracle")
            code, so, se = run_cmd([opts.oracle, "build", path, "-file", "-out:" + oout],
                                  opts.build_timeout, env)
            if code == 0:
                o = run_cmd([oout], opts.run_timeout, env)
        if not same(d, s):
            return True
        if o is not None and not same(d, o):
            return True
        return False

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
        final = text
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
    print(final)
    return 0


# -- main -------------------------------------------------------------------

def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=None, help="print the program for this seed")
    ap.add_argument("--sweep", type=int, default=None, help="first seed of a differential sweep")
    ap.add_argument("--count", type=int, default=100)
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--odinc", default=os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "odinc"))
    ap.add_argument("--oracle", default=None)
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT", "/home/server/code/Odin"))
    ap.add_argument("--oracle-all", action="store_true",
                    help="cross-check every seed against the oracle, not just diverging ones")
    ap.add_argument("--minimize", default=None, metavar="FILE")
    ap.add_argument("--keep", default=None)
    ap.add_argument("--build-timeout", type=float, default=120)
    ap.add_argument("--run-timeout", type=float, default=10)
    ap.add_argument("--verbose", action="store_true")
    opts = ap.parse_args(argv)
    opts.oracle = opts.oracle or os.path.join(opts.odin_root, "odin")
    if opts.seed is not None:
        sys.stdout.write(gen_program(opts.seed))
        return 0
    if opts.minimize:
        return minimize(opts)
    if opts.sweep is not None:
        return sweep(opts)
    ap.print_help()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
