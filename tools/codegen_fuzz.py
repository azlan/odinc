#!/usr/bin/env python3
"""Seeded random differential codegen fuzzer for odinc.

Generates small, well-typed Odin programs exercising integers of every width
(i8..i128, u8..u128), floats (f16/f32/f64), bools, runes, enums, bit_sets,
arrays, slices, dynamic arrays, maps, structs, unions (with type assertions),
pointers, multi-return and named-return procs, defer, switch/if/for, compound
assignments, shifts at and past the type width, conversions and constant
folding.  Every program prints each computed value with fmt.println, so its
stdout is a complete trace of what the generated code computed.

Each program is compiled three ways

    odinc build main.odin                  (direct emitter)
    odinc build main.odin -backend:ssa      (SSA backend)
    odin  build main.odin -file            (official oracle)

and all three binaries are run; stdout and exit code are compared.  A
mismatch is a finding: it is classified (odinc-vs-oracle = miscompile,
direct-vs-SSA-only = backend divergence), saved and optionally minimized by
greedily deleting blocks and statements while the mismatch persists.

Programs are deterministic (no time/random/pointer printing), every
compile/run is capped (ulimit -v 8G + timeout) and each program gets its own
scratch directory under /var/tmp.

usage:
    tools/codegen_fuzz.py --seeds 1,2,3 --count 200 --jobs 6
    tools/codegen_fuzz.py --seeds 7 --count 20 --validate-only
    tools/codegen_fuzz.py --seeds 1 --count 50 --only wide,int,float
"""
import argparse
import concurrent.futures
import copy
import os
import random
import shlex
import subprocess
import sys
import tempfile
import time
import traceback

# ---------------------------------------------------------------------------
# type tables

INT_TYPES = ["i8", "i16", "i32", "i64", "i128", "u8", "u16", "u32", "u64", "u128"]
INT_INFO = {
    "i8": (8, True), "i16": (16, True), "i32": (32, True), "i64": (64, True), "i128": (128, True),
    "u8": (8, False), "u16": (16, False), "u32": (32, False), "u64": (64, False), "u128": (128, False),
}
FLOAT_TYPES = ["f16", "f32", "f64"]


def int_limits(ty):
    bits, signed = INT_INFO[ty]
    if signed:
        return -(1 << (bits - 1)), (1 << (bits - 1)) - 1
    return 0, (1 << bits) - 1


def bounded_val(rng, ty):
    """A small value of `ty` that cannot overflow when combined with another."""
    bits, signed = INT_INFO[ty]
    lim = min((1 << (bits - 1)) - 1, 1000) if signed else min((1 << bits) - 1, 1000)
    lo = -lim if signed else 0
    return rng.randint(lo, lim)


# ---------------------------------------------------------------------------
# generated program representation

class FuzzProgram:
    """A generated program: package-level constants/types/helpers plus a list
    of independent blocks, each rendered as its own procedure.  Blocks are
    independent, which is what makes greedy block deletion a valid shrink."""

    def __init__(self):
        self.consts = []    # full package-level constant declarations
        self.decls = []     # full package-level type declarations
        self.helpers = []   # full package-level procedures
        self.blocks = []    # [{"name": str, "lines": [str]}]
        self.uses_math = False

    def clone(self):
        p = FuzzProgram()
        p.consts = list(self.consts)
        p.decls = list(self.decls)
        p.helpers = list(self.helpers)
        p.blocks = [{"name": b["name"], "lines": list(b["lines"])} for b in self.blocks]
        p.uses_math = self.uses_math
        return p

    def render(self):
        out = ["package main", ""]
        out.append('import "core:fmt"')
        if self.uses_math:
            out.append('import "core:math"')
        out.append("")
        for c in self.consts:
            out.append(c)
        if self.consts:
            out.append("")
        for d in self.decls:
            out.append(d)
        if self.decls:
            out.append("")
        for h in self.helpers:
            out.append(h)
            out.append("")
        for b in self.blocks:
            out.append(f"{b['name']} :: proc() {{")
            out.extend(b["lines"])
            out.append("}")
            out.append("")
        out.append("main :: proc() {")
        for b in self.blocks:
            out.append(f"\t{b['name']}()")
        out.append("}")
        out.append("")
        return "\n".join(out)


# ---------------------------------------------------------------------------
# generator

class Gen:
    def __init__(self, rng):
        self.rng = rng
        self.n = 0
        self.prog = FuzzProgram()

    def fresh(self, prefix="v"):
        self.n += 1
        return f"{prefix}_{self.n}"

    def add_block(self, name, lines):
        self.prog.blocks.append({"name": self.fresh(name), "lines": lines})

    # -- integer families ---------------------------------------------------

    def int_block(self):
        rng = self.rng
        T = rng.choice(INT_TYPES)
        bits, signed = INT_INFO[T]
        L = [f"\t// integer family: {T}"]
        a, b = self.fresh("a"), self.fresh("b")
        av, bv = bounded_val(rng, T), bounded_val(rng, T)
        L += [f"\t{a} := {T}({av})", f"\t{b} := {T}({bv})", f"\tfmt.println({a}, {b})"]
        L.append(f"\tfmt.println({a} + {b}, {a} - {b}, {a} * {b}, {a} & {b}, {a} | {b}, {a} ~ {b}, {a} &~ {b})")
        d = self.fresh("d")
        dv = rng.choice([1, 2, 3, 5, 7, -3]) if signed else rng.choice([1, 2, 3, 5, 7])
        L += [f"\t{d} := {T}({dv})", f"\tfmt.println({a} / {d}, {a} % {d})"]
        s = self.fresh("s")
        sv = rng.randint(0, 2 * bits + 2)
        L += [f"\t{s} := u32({sv})", f"\tfmt.println({a} << {s}, {a} >> {s})"]
        for k in sorted({0, 1, bits // 2, bits - 1, bits, bits + 1}):
            L.append(f"\tfmt.println({a} << {k}, {a} >> {k})")
        x = self.fresh("x")
        L.append(f"\t{x} := {a}")
        for stmt in [f"{x} += {b}", f"{x} -= {b}", f"{x} *= {T}(3)", f"{x} /= {T}(2)", f"{x} %= {T}(3)",
                     f"{x} &= {b}", f"{x} |= {b}", f"{x} ~= {b}", f"{x} <<= 1", f"{x} >>= {s}"]:
            L += [f"\t{stmt}", f"\tfmt.println({x})"]
        L.append(f"\tfmt.println({a} < {b}, {a} <= {b}, {a} == {b}, {a} != {b}, {a} > {b}, {a} >= {b})")
        for U in rng.sample(INT_TYPES, 4):
            if U == T:
                continue
            L.append(f"\tfmt.println({U}({a}), {T}({U}({a})))")
        W = rng.choice(["i64", "u64", "i128", "u128"])
        L.append(f"\tfmt.println({T}({W}({a}) + {W}({b})), {T}({W}({a}) * {W}({b})))")
        lo, hi = int_limits(T)
        y = self.fresh("y")
        L += [
            f"\tfmt.println({T}({lo}), {T}({hi}))",
            f"\t{y} := {T}({hi})", f"\t{y} += 1", f"\tfmt.println({y})",
            f"\t{y} = {T}({lo})", f"\t{y} -= 1", f"\tfmt.println({y})",
        ]
        L.append(f"\tfmt.println(min({a}, {b}), max({a}, {b}))")
        if signed:
            L.append(f"\tfmt.println(abs({a}))")
        self.add_block("int_blk", L)

    # -- float families -----------------------------------------------------

    def float_block(self):
        rng = self.rng
        F = rng.choice(FLOAT_TYPES)
        L = [f"\t// float family: {F}"]
        a, b = self.fresh("fa"), self.fresh("fb")
        av = rng.choice(["0.5", "1.5", "2.25", "-0.75", "3.0", "-4.5", "0.125"])
        bv = rng.choice(["0.5", "1.5", "2.25", "-0.75", "3.0", "-4.5", "8.0"])
        L += [f"\t{a} := {F}({av})", f"\t{b} := {F}({bv})", f"\tfmt.println({a}, {b})"]
        c = self.fresh("fc")
        L.append(f"\t{c} := {a} / {b}")
        L += [
            f"\tfmt.println({a} + {b}, {a} - {b}, {a} * {b}, {c})",
            f"\tfmt.println({a} < {b}, {a} <= {b}, {a} == {b}, {a} != {b}, {a} > {b}, {a} >= {b})",
            f"\tfmt.println(f64({c}), f32({c}), f16({c}))",
            f"\tfmt.println(f64({a}) / f64({b}), f32({a}) / f32({b}))",
            f"\tfmt.println({F}(f64({a}) / f64({b})))",
            f"\tfmt.println({F}(i32(-7)), {F}(u8(200)), i32({a}), i64({b}), u8({F}(3.0)))",
            f"\tfmt.println(min({a}, {b}), max({a}, {b}))",
        ]
        if F != "f16":
            self.prog.uses_math = True
            L.append(f"\tfmt.println(math.sqrt(f64({a} * {a})), math.sqrt(f32({b} * {b})))")
        self.add_block("float_blk", L)

    # -- bool / rune --------------------------------------------------------

    def bool_block(self):
        rng = self.rng
        p, q = self.fresh("p"), self.fresh("q")
        x, y = rng.randint(-9, 9), rng.randint(-9, 9)
        L = [
            "\t// bool family",
            f"\t{p} := {x} > {y}", f"\t{q} := {x} == {y}",
            f"\tfmt.println({p}, {q}, {p} && {q}, {p} || {q}, !{p}, {p} != {q}, {p} == {q})",
            f"\t{p} &&= {q}", f"\t{p} ||= !{q}", f"\tfmt.println({p})",
            f"\tif {p} && !{q} {{", "\t\tfmt.println(\"yes\")", "\t} else {", "\t\tfmt.println(\"no\")", "\t}",
        ]
        self.add_block("bool_blk", L)

    def rune_block(self):
        rng = self.rng
        r, s = self.fresh("r"), self.fresh("s")
        base = rng.randint(ord("a"), ord("w"))
        L = [
            "\t// rune family",
            f"\t{r} := rune({base})", f"\t{s} := rune({rng.randint(0, 5)})",
            f"\tfmt.println({r}, int({r}), {r} + {s}, int({r} + {s}))",
            f"\t{r} += 2",
            f"\tfmt.println({r}, {r} > rune({base}), {r} == rune({base + 2}))",
            f"\tfmt.println(rune(65), int(rune(65)), u8('A'))",
        ]
        self.add_block("rune_blk", L)

    # -- enums and bit sets -------------------------------------------------

    def enum_block(self):
        rng = self.rng
        ename = self.fresh("Color")
        self.prog.decls.append(f"{ename} :: enum u8 {{ Red, Green, Blue }}")
        sname = self.fresh("Sign")
        self.prog.decls.append(f"{sname} :: enum i16 {{ Neg = -2, Zero = 0, Pos = 5 }}")
        e, bs, k = self.fresh("e"), self.fresh("bs"), self.fresh("k")
        L = [
            "\t// enum + bit_set family",
            f"\t{e} := {ename}({rng.randint(0, 2)})",
            f"\tfmt.println({e}, int({e}))",
            f"\tswitch {e} {{",
            "\tcase .Red:", "\t\tfmt.println(\"red\")",
            "\tcase .Green:", "\t\tfmt.println(\"green\")",
            "\tcase .Blue:", "\t\tfmt.println(\"blue\")",
            "\t}",
            f"\tfmt.println({sname}.Neg, int({sname}.Neg), {sname}.Pos, int({sname}.Pos))",
            f"\t{k} := int({sname}.Pos)",
            f"\tswitch {k} {{",
            "\tcase 0:", "\t\tfmt.println(\"zero\")",
            "\tcase:", f"\t\tfmt.println(\"other\", {k})",
            "\t}",
            f"\t{bs}: bit_set[{ename}] = {{.Red, .Blue}}",
            f"\tfmt.println({bs}, card({bs}), .Red in {bs}, .Green in {bs}, transmute(u8){bs})",
            f"\t{bs} -= {{.Red}}",
            f"\t{bs} |= {{.Green}}",
            f"\tfmt.println({bs}, transmute(u8){bs})",
            f"\t{bs} = {{}}",
            f"\tfmt.println({bs}, card({bs}))",
        ]
        self.add_block("enum_blk", L)

    # -- arrays / slices / dynamic arrays ------------------------------------

    def array_block(self):
        rng = self.rng
        arr, i, acc, arr2 = self.fresh("arr"), self.fresh("i"), self.fresh("acc"), self.fresh("arr2")
        vals = ", ".join(str(rng.randint(-50, 50)) for _ in range(4))
        m, md = self.fresh("m"), self.fresh("md")
        L = [
            "\t// array family",
            f"\t{arr} := [4]i32{{{vals}}}",
            f"\tfmt.println({arr}, len({arr}))",
            f"\t{arr}[1] += 5",
            f"\t{i} := 2",
            f"\t{arr}[{i}] *= 3",
            f"\tfmt.println({arr}, {arr}[0], {arr}[{i}])",
            f"\t{arr2} := {arr}",
            f"\t{arr2}[0] = 99",
            f"\tfmt.println({arr}[0], {arr2}[0])",
            f"\t{acc}: i32 = 0",
            f"\tfor v in {arr} {{ {acc} += v }}",
            f"\tfmt.println({acc})",
            f"\tfor idx in 0..<len({arr}) {{ {acc} += {arr}[idx] }}",
            f"\tfmt.println({acc})",
            f"\t{m} := [2][3]i16{{{{1, 2, 3}}, {{4, 5, 6}}}}",
            f"\tfmt.println({m}, {m}[1][2], len({m}))",
            f"\t{md} := [2][2]i32{{{{1, 2}}, {{3, 4}}}}",
            f"\tfor row, r in {md} {{ for v, c in row {{ {acc} += v * i32(r + c) }} }}",
            f"\tfmt.println({acc}, {md}[1][0])",
            f"\t{md}[0][1] = 20",
            f"\tfmt.println({md})",
        ]
        self.add_block("array_blk", L)

    def slice_block(self):
        rng = self.rng
        base, s, s2 = self.fresh("base"), self.fresh("s"), self.fresh("s2")
        vals = ", ".join(str(rng.randint(-50, 50)) for _ in range(6))
        L = [
            "\t// slice family",
            f"\t{base} := [6]i32{{{vals}}}",
            f"\t{s} := {base}[:]",
            f"\t{s}[2] = 77",
            f"\tfmt.println({base}[2], len({s}))",
            f"\t{s2} := {s}[1:4]",
            f"\t{s2}[0] += 1",
            f"\tfmt.println({base}[1], len({s2}), {s2})",
            f"\tfor v, idx in {s2} {{ fmt.println(idx, v) }}",
        ]
        self.add_block("slice_blk", L)

    def dyn_block(self):
        d = self.fresh("dyn")
        L = [
            "\t// dynamic array family",
            f"\t{d} := make([dynamic]i32)",
            f"\tappend(&{d}, 3)",
            f"\tappend(&{d}, 1, 4)",
            f"\tfmt.println(len({d}), {d})",
            f"\t{d}[1] += 2",
            f"\tfmt.println({d}[1])",
            f"\tresize(&{d}, 5)",
            f"\tfmt.println(len({d}), {d})",
            f"\tfmt.println(pop(&{d}), len({d}), {d})",
            f"\tfor v in {d} {{ fmt.println(v) }}",
        ]
        self.add_block("dyn_blk", L)

    def map_block(self):
        rng = self.rng
        m, sm = self.fresh("m"), self.fresh("sm")
        k_sum, v_sum, sk_sum, sv_sum = self.fresh("ks"), self.fresh("vs"), self.fresh("sks"), self.fresh("svs")
        keys = rng.sample(range(-20, 21), 3)
        L = ["\t// map family", f"\t{m} := map[i32]i32{{}}"]
        for k in keys:
            L.append(f"\t{m}[{k}] = {rng.randint(-99, 99)}")
        L += [
            f"\tfmt.println(len({m}))",
            f"\tfmt.println({m}[{keys[0]}])",
            f"\tv, ok := {m}[1000]",
            f"\tfmt.println(v, ok)",
            f"\t{m}[{keys[0]}] += 1",
            f"\tdelete_key(&{m}, {keys[1]})",
            f"\tfmt.println(len({m}), {keys[0]} in {m}, {keys[1]} in {m})",
            # Map iteration order is not a differential oracle (the reference
            # itself varies run to run), so fold iteration order-independently.
            f"\t{k_sum}, {v_sum} := i32(0), i32(0)",
            f"\tfor k, val in {m} {{ {k_sum} += k; {v_sum} += val }}",
            f"\tfmt.println({k_sum}, {v_sum})",
            f"\t{sm} := map[string]i32{{}}",
            f"\t{sm}[\"a\"] = 1",
            f"\t{sm}[\"bb\"] = 2",
            f"\tfmt.println(len({sm}), {sm}[\"a\"], {sm}[\"missing\"])",
            f"\t{sk_sum}, {sv_sum} := 0, i32(0)",
            f"\tfor k, val in {sm} {{ {sk_sum} += len(k); {sv_sum} += val }}",
            f"\tfmt.println({sk_sum}, {sv_sum})",
        ]
        self.add_block("map_blk", L)

    # -- structs / unions / pointers -----------------------------------------

    def struct_block(self):
        sname = self.fresh("S")
        self.prog.decls.append(
            f"{sname} :: struct {{\n\ta: i32,\n\tb: f64,\n\tc: [3]u8,\n\te: i16,\n\tw: u128,\n}}")
        s, t, ps = self.fresh("st"), self.fresh("st2"), self.fresh("ps")
        L = [
            "\t// struct family",
            f"\t{s} := {sname}{{a = 3, b = 2.5, c = [3]u8{{1, 2, 3}}, e = -7, w = 0x1234_5678_9ABC_DEF0_1122_3344_5566_7788}}",
            f"\tfmt.println({s}.a, {s}.b, {s}.c, {s}.e)",
            f"\t{s}.a += 4",
            f"\t{s}.w += 1",
            f"\tfmt.println({s}.w)",
            f"\t{s}.c[1] = 200",
            f"\tfmt.println({s}.a, {s}.c)",
            f"\t{t} := {s}",
            f"\t{t}.a = 50",
            f"\tfmt.println({s}.a, {t}.a)",
            f"\t{ps} := &{s}",
            f"\t{ps}.a *= 2",
            f"\tfmt.println({s}.a, {ps}.b)",
            f"\tfmt.println({s})",
        ]
        self.add_block("struct_blk", L)

    def union_block(self):
        uname = self.fresh("U")
        self.prog.decls.append(f"{uname} :: union {{ i32, f64, bool, [2]u8 }}")
        u, tn, v, x, y = self.fresh("u"), self.fresh("tn"), self.fresh("uv"), self.fresh("ux"), self.fresh("uy")
        ok, ok2 = self.fresh("ok"), self.fresh("ok2")
        L = [
            "\t// union family",
            f"\t{u}: {uname} = i32(11)",
            f"\tfmt.println({u})",
            f"\tswitch {tn} in {u} {{",
            "\tcase i32:", f"\t\tfmt.println(\"i32\", {tn})",
            "\tcase f64:", f"\t\tfmt.println(\"f64\", {tn})",
            "\tcase bool:", f"\t\tfmt.println(\"bool\", {tn})",
            "\tcase [2]u8:", f"\t\tfmt.println(\"arr\", {tn})",
            "\t}",
            f"\t{u} = f64(1.25)",
            f"\tfmt.println({u})",
            f"\t{v} := {u}.(f64)",
            f"\tfmt.println({v})",
            f"\t{u} = true",
            f"\t{x}, {ok} := {u}.(bool)",
            f"\tfmt.println({x}, {ok})",
            f"\t{y}, {ok2} := {u}.(i32)",
            f"\tfmt.println({y}, {ok2})",
        ]
        self.add_block("union_blk", L)

    def ptr_block(self):
        inc = self.fresh("inc")
        self.prog.helpers.append(f"{inc} :: proc(p: ^i32) {{\n\tp^ += 1\n}}")
        x, p, arr, q = self.fresh("x"), self.fresh("p"), self.fresh("arr"), self.fresh("q")
        L = [
            "\t// pointer family",
            f"\t{x} := i32(7)",
            f"\t{p} := &{x}",
            f"\t{p}^ += 5",
            f"\tfmt.println({x}, {p}^)",
            f"\t{arr} := [3]i32{{10, 20, 30}}",
            f"\t{q} := &{arr}[1]",
            f"\t{q}^ *= 2",
            f"\tfmt.println({arr}[1], {q}^)",
            f"\t{inc}({p})",
            f"\tfmt.println({x})",
        ]
        self.add_block("ptr_blk", L)

    # -- procs: multi-return, named returns, defer, control flow -------------

    def multiret_block(self):
        dm = self.fresh("divmod")
        self.prog.helpers.append(
            f"{dm} :: proc(a, b: i32) -> (q, r: i32) {{\n\tq = a / b\n\tr = a % b\n\treturn\n}}")
        nd = self.fresh("named_defer")
        self.prog.helpers.append(
            f"{nd} :: proc(n: i32) -> (r: i32) {{\n\tdefer r *= 2\n\tr = n + 1\n\treturn\n}}")
        mr = self.fresh("mr")
        self.prog.helpers.append(
            f"{mr} :: proc(n: i32) -> (i32, bool, [2]i32) {{\n"
            f"\tif n > 0 {{\n\t\treturn n, true, [2]i32{{n, n + 1}}\n\t}}\n"
            f"\treturn -n, false, [2]i32{{0, 0}}\n}}")
        q, r, a, ok, pair = self.fresh("q"), self.fresh("r"), self.fresh("a"), self.fresh("ok"), self.fresh("pair")
        b, ok2, pair2 = self.fresh("b"), self.fresh("ok2"), self.fresh("pair2")
        L = [
            "\t// multi-return family",
            f"\t{q}, {r} := {dm}(17, 5)",
            f"\tfmt.println({q}, {r})",
            f"\tfmt.println({nd}(3), {nd}(-4))",
            f"\t{a}, {ok}, {pair} := {mr}(5)",
            f"\tfmt.println({a}, {ok}, {pair})",
            f"\t{b}, {ok2}, {pair2} := {mr}(-2)",
            f"\tfmt.println({b}, {ok2}, {pair2})",
        ]
        self.add_block("multiret_blk", L)

    def control_block(self):
        cl = self.fresh("classify")
        self.prog.helpers.append(
            f"{cl} :: proc(x: i32) -> i32 {{\n"
            f"\tswitch {{\n\tcase x < 0:\n\t\treturn -1\n\tcase x == 0:\n\t\treturn 0\n\t}}\n"
            f"\tswitch x % 3 {{\n\tcase 0:\n\t\treturn 10\n\tcase 1:\n\t\treturn 20\n\tcase:\n\t\treturn 30\n\t}}\n"
            f"\treturn 99\n}}")
        lp = self.fresh("loops")
        self.prog.helpers.append(
            f"{lp} :: proc(n: i32) -> i32 {{\n"
            f"\tsum := i32(0)\n"
            f"\tfor i: i32 = 0; i < n; i += 1 {{\n\t\tsum += i\n\t\tif i == 6 {{ continue }}\n\t\tif i > 8 {{ break }}\n\t}}\n"
            f"\tfor sum > 100 {{ sum /= 2 }}\n"
            f"\tfor i in 0..<n {{ sum += i32(i) }}\n"
            f"\treturn sum\n}}")
        L = [
            "\t// control-flow family",
            f"\tfmt.println({cl}(-5), {cl}(0), {cl}(1), {cl}(2), {cl}(3), {cl}(7))",
            f"\tfmt.println({lp}(0), {lp}(3), {lp}(10), {lp}(13))",
        ]
        self.add_block("control_blk", L)

    def defer_block(self):
        do = self.fresh("defer_order")
        self.prog.helpers.append(
            f"{do} :: proc() {{\n\tdefer fmt.println(\"d1\")\n\tdefer fmt.println(\"d2\")\n\tfmt.println(\"body\")\n}}")
        dl = self.fresh("defer_loop")
        self.prog.helpers.append(
            f"{dl} :: proc(n: i32) -> i32 {{\n\ttotal := i32(0)\n"
            f"\tfor i: i32 = 0; i < n; i += 1 {{\n\t\tdefer total += i\n\t\ttotal += 1\n\t}}\n\treturn total\n}}")
        L = ["\t// defer family", f"\t{do}()", f"\tfmt.println({dl}(5))"]
        self.add_block("defer_blk", L)


    # -- strings / procs as values / inline / multi-value enum switches ------

    def string_block(self):
        rng = self.rng
        a, b, c, s = self.fresh("sa"), self.fresh("sb"), self.fresh("sc"), self.fresh("ss")
        w1 = rng.choice(["hello", "abc", "xyz!", "Odin"])
        w2 = rng.choice(["world", "abd", "yz", ""])
        L = [
            "\t// string family",
            f'\t{a} := "{w1}"',
            f'\t{b} := "{w2}"',
            f'\t{c} := "{w1}!"',
            f'\tfmt.println({c})',
            f'\t{c} = fmt.tprintf("%s%s", {a}, {b})',
            f"\tfmt.println({c}, len({c}))",
            f'\tfmt.println({a} == "{w1}", {a} != {b}, {a} < {b}, {b} < {a})',
            f"\t{s} := fmt.tprintf(\"%s-%s\", {a}, {b})",
            f"\tfmt.println({s}, len({s}))",
            f"\tfmt.println({a}[1], {a}[1:3], {a}[2:])",
            f"\tfor ch, idx in {a} {{ fmt.println(ch, idx) }}",
        ]
        self.add_block("string_blk", L)

    def callback_block(self):
        app = self.fresh("apply")
        self.prog.helpers.append(
            f"{app} :: proc(f: proc(int) -> int, x: int) -> int {{\n\treturn f(x)\n}}")
        dbl = self.fresh("double")
        self.prog.helpers.append(f"{dbl} :: proc(x: int) -> int {{\n\treturn x * 2\n}}")
        add = self.fresh("add3")
        self.prog.helpers.append(f"{add} :: proc(x: int) -> int {{\n\treturn x + 3\n}}")
        f, g = self.fresh("fn"), self.fresh("fn2")
        L = [
            "\t// callback family",
            f"\tfmt.println({app}({dbl}, 5), {app}({add}, 5))",
            f"\t{f}: proc(int) -> int = {dbl}",
            f"\tfmt.println({f}(7))",
            f"\t{g} := {add}",
            f"\tfmt.println({g}(9), {app}({g}, -2))",
        ]
        self.add_block("callback_blk", L)

    def inline_block(self):
        h = self.fresh("inline_add")
        self.prog.helpers.append(
            f"{h} :: #force_inline proc(x: i32, y: i32) -> i32 {{\n"
            f"\tr := x + y\n\tif r > 100 {{ r = 100 }}\n\treturn r\n}}")
        L = [
            "\t// force-inline family",
            f"\tfmt.println({h}(3, 4), {h}(60, 60), {h}(-5, 2))",
        ]
        self.add_block("inline_blk", L)

    def enumswitch_block(self):
        rng = self.rng
        en = self.fresh("Mode")
        self.prog.decls.append(f"{en} :: enum u16 {{ Idle = 2, Run, Jump = 9, Fall, Done }}")
        e = self.fresh("mode")
        L = [
            "\t// multi-value enum switch family",
            f"\t{e} := {en}({rng.choice([2, 3, 9, 10, 11])})",
            f"\tfmt.println({e}, int({e}))",
            f"\tswitch {e} {{",
            "\tcase .Idle, .Done:",
            "\t\tfmt.println(\"quiet\")",
            "\tcase .Run, .Jump:",
            "\t\tfmt.println(\"active\")",
            "\tcase .Fall:",
            "\t\tfmt.println(\"falling\")",
            "\t}",
            f"\tswitch int({e}) % 3 {{",
            "\tcase 0:",
            "\t\tfmt.println(\"zero\")",
            "\tcase 1, 2:",
            "\t\tfmt.println(\"rest\")",
            "\t}",
        ]
        self.add_block("enumswitch_blk", L)

    def nested_block(self):
        inner = self.fresh("Inner")
        outer = self.fresh("Outer")
        self.prog.decls.append(f"{inner} :: struct {{\n\ta: i32be,\n\tb: u16be,\n}}")
        self.prog.decls.append(
            f"{outer} :: struct {{\n\tinner: {inner},\n\tflag: u8,\n\tval: union {{ i64be, i32 }},\n}}")
        o = self.fresh("outer")
        tn = self.fresh("tn")
        L = [
            "\t// nested struct/union with endian fields",
            f"\t{o}: {outer}",
            f"\t{o}.inner.a = 258",
            f"\t{o}.inner.b = 513",
            f"\t{o}.flag = 7",
            f"\tfmt.println({o}.inner.a, {o}.inner.b, {o}.flag)",
            f"\t{o}.val = i64be(0x0102_0304_0506_0708)",
            f"\tswitch {tn} in {o}.val {{",
            "\tcase i64be:",
            f"\t\tfmt.println(\"be\", {tn})",
            "\tcase i32:",
            f"\t\tfmt.println(\"i32\", {tn})",
            "\t}",
            f"\t{o}.val = i32(-5)",
            f"\tswitch {tn} in {o}.val {{",
            "\tcase i64be:",
            f"\t\tfmt.println(\"be\", {tn})",
            "\tcase i32:",
            f"\t\tfmt.println(\"i32\", {tn})",
            "\t}",
            f"\tfmt.println({o}.inner.a + 1, {o}.inner.b * 2)",
        ]
        self.add_block("nested_blk", L)

    def structslice_block(self):
        P = self.fresh("P")
        self.prog.decls.append(f"{P} :: struct {{\n\tx: i32,\n\ty: i32,\n}}")
        arr, sl, acc, p = self.fresh("parr"), self.fresh("psl"), self.fresh("pacc"), self.fresh("pp")
        L = [
            "\t// slice-of-structs family",
            f"\t{arr} := [3]{P}{{{{1, 2}}, {{3, 4}}, {{5, 6}}}}",
            f"\t{sl} := {arr}[:]",
            f"\t{sl}[1].x += 10",
            f"\tfmt.println({arr}[1].x, len({sl}))",
            f"\t{acc}: i32 = 0",
            f"\tfor v in {sl} {{ {acc} += v.x + v.y }}",
            f"\tfmt.println({acc})",
            f"\t{p} := &{sl}[2]",
            f"\t{p}.y *= 3",
            f"\tfmt.println({arr}[2].y, {p}.x)",
        ]
        self.add_block("structslice_blk", L)

    # -- constants / conversions / 128-bit -----------------------------------

    def const_block(self):
        rng = self.rng
        entries = [
            ("K_INT", "1 << 20"),
            ("K_U64", "u64(0xFFFF) & 0x0F0F"),
            ("K_U128", "u128(1) << 100"),
            ("K_MIX", "2 + 3 * 4 - 10 / 2"),
            ("K_F32", "f32(1.0) / f32(3.0)"),
            ("K_CAST", "i64(u32(0xFFFF_FFFE))"),
            ("K_SHIFT", "u64(1) << 63"),
            ("K_NEG", "-7 / 2"),
        ]
        names = []
        for nm, expr in entries:
            uniq = self.fresh(nm.lower())
            self.prog.consts.append(f"{uniq} :: {expr}")
            names.append((uniq, nm))
        L = ["\t// constant folding family"]
        for uniq, nm in names:
            L.append(f"\tfmt.println(\"{nm}\", {uniq})")
        x = self.fresh("cx")
        L += [f"\t{x} := i32({names[0][0]}) + 1", f"\tfmt.println({x})"]
        cond = rng.choice([True, False])
        L += [f"\twhen {names[0][0]} {'>' if cond else '<'} 100 {{",
              "\t\tfmt.println(\"when-then\")", "\t} else {", "\t\tfmt.println(\"when-else\")", "\t}"]
        self.add_block("const_blk", L)

    def wide_block(self):
        rng = self.rng
        a, b, s = self.fresh("wa"), self.fresh("wb"), self.fresh("ws")
        sa, sb = self.fresh("sa"), self.fresh("sb")
        av = rng.choice(["0x1234_5678_9ABC_DEF0_1234_5678_9ABC_DEF0",
                         "0xFFFF_FFFF_FFFF_FFFF_0000_0000_0000_0001",
                         "0xFEDC_BA98_7654_3210_FEDC_BA98_7654_3210"])
        bv = rng.choice(["0x0F0F_0F0F_0F0F_0F0F_0F0F_0F0F_0F0F_0F0F", "7", "0x8000_0000_0000_0001"])
        L = [
            "\t// 128-bit family",
            f"\t{a}: u128 = {av}",
            f"\t{b}: u128 = {bv}",
            f"\tfmt.println({a} + {b}, {a} - {b}, {a} & {b}, {a} | {b}, {a} ~ {b})",
            f"\tfmt.println({a} * {b})",
            f"\tfmt.println({a} / {b}, {a} % {b})",
            f"\tfmt.println({a} << 7, {a} >> 65, {a} << 64, {a} >> 128)",
            f"\t{s} := u32({rng.randint(0, 260)})",
            f"\tfmt.println({a} << {s}, {a} >> {s})",
            f"\t{sa}: i128 = -123456789012345678901234567890",
            f"\t{sb}: i128 = 987654321",
            f"\tfmt.println({sa} / {sb}, {sa} % {sb}, {sa} >> 3, {sa} << 3)",
            f"\tfmt.println(i64({a}), u64({a} >> 64), i128({a}))",
            f"\tfmt.println({sa} < {sb}, {sa} + {sb}, {sa} ~ {sb})",
        ]
        self.add_block("wide_blk", L)

    def endian_block(self):
        rng = self.rng
        E = rng.choice(["i16be", "u16be", "i32be", "u32be", "i64be", "u64be", "i32le", "u64le"])
        B = E[:-2]  # the host-order integer the endian type is backed by
        sname = self.fresh("ES")
        self.prog.decls.append(f"{sname} :: struct {{\n\tpre: u8,\n\tv: {E},\n\tpost: u8,\n}}")
        s, s2 = self.fresh("es"), self.fresh("es2")
        p_, raw = self.fresh("ep"), self.fresh("eraw")
        v1, v2 = bounded_val(rng, B), bounded_val(rng, B)
        L = [
            f"\t// endian-backed field family: {E}",
            f"\t{s}: {sname}",
            f"\t{s}.v = {E}({v1})",
            f"\tfmt.println({s}.pre, {s}.post, {s}.v, {s}.v == {E}({v1}))",
            f"\t{p_} := &{s}.v",
            f"\t{p_}^ = {E}({v2})",
            f"\tfmt.println({s}.v, {p_}^)",
            f"\t{s}.v += {E}(3)",
            f"\tfmt.println({s}.v)",
            f"\t{s2} := {s}",
            f"\tfmt.println({s2}.v, {s2}.pre)",
            f"\t{raw} := transmute(^{B}){p_}",
            f"\tfmt.println({raw}^)",
        ]
        self.add_block("endian_blk", L)

    def conv_block(self):
        x = self.fresh("cx")
        L = [
            "\t// conversion family",
            f"\t{x}: i64 = -12345",
            f"\tfmt.println(i8({x}), u8({x}), i16({x}), u16({x}), i32({x}), u32({x}), {x}, u64({x}))",
            f"\tfmt.println(i128({x}), u128({x}), i64(u128({x})), u64(i128({x})))",
            f"\tfmt.println(f32({x}), f64({x}), i64(f64({x})), i64(f32({x})))",
            f"\tcf := f64(3.9)", f"\tcf32 := f32(-2.5)", f"\tfmt.println(u64(cf), i32(cf32))",
        ]
        self.add_block("conv_blk", L)


BLOCK_WEIGHTS = [
    ("int", 3), ("float", 2), ("bool", 1), ("rune", 1), ("enum", 2),
    ("array", 2), ("slice", 1), ("dyn", 1), ("map", 1), ("struct", 2),
    ("union", 1), ("ptr", 1), ("multiret", 1), ("control", 1),
    ("defer", 1), ("const", 1), ("wide", 2), ("conv", 1), ("endian", 2),
    ("string", 2), ("callback", 1), ("inline", 1), ("enumswitch", 1),
    ("nested", 2), ("structslice", 2),
]


def generate_program(seed, index, only=None):
    """Generate one program; deterministic in (seed, index)."""
    rng = random.Random(seed * 1_000_003 + index)
    g = Gen(rng)
    names = [n for n, _ in BLOCK_WEIGHTS]
    weights = [w for _, w in BLOCK_WEIGHTS]
    if only:
        names = [n for n in names if n in only]
        weights = [w for (n, w) in BLOCK_WEIGHTS if n in only]
        if not names:
            raise SystemExit("--only selected no known block type")
    nblocks = rng.randint(2, 5)
    for _ in range(nblocks):
        kind = rng.choices(names, weights)[0]
        getattr(g, f"{kind}_block")()
    return g.prog


# ---------------------------------------------------------------------------
# toolchain driver

class Toolchain:
    def __init__(self, odinc, odin, odin_root, compile_timeout=180, run_timeout=10):
        self.odinc = odinc
        self.odin = odin
        self.odin_root = odin_root
        self.compile_timeout = compile_timeout
        self.run_timeout = run_timeout

    def env(self):
        env = os.environ.copy()
        env["ODIN_ROOT"] = self.odin_root
        env["ODINC_NO_CACHE"] = "1"
        env.pop("ODINC_CACHE_DIR", None)
        env["ODIN_TEST_THREADS"] = "2"
        return env

    def _run(self, cmd, cwd, timeout):
        # ulimit caps address space; exec makes timeout kill the real process
        inner = "ulimit -v 8000000; exec " + " ".join(shlex.quote(c) for c in cmd)
        try:
            p = subprocess.run(["bash", "-c", inner], cwd=cwd, env=self.env(),
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               timeout=timeout)
            return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
        except subprocess.TimeoutExpired:
            return None, "", "timeout"

    def build(self, src_dir, which):
        if which == "direct":
            return self._run([self.odinc, "build", "main.odin", "-o", "prog_direct"], src_dir, self.compile_timeout)
        if which == "ssa":
            return self._run([self.odinc, "build", "main.odin", "-o", "prog_ssa", "-backend:ssa"], src_dir, self.compile_timeout)
        return self._run([self.odin, "build", "main.odin", "-file", "-out:prog_oracle"], src_dir, self.compile_timeout)

    def run_bin(self, src_dir, which):
        exe = {"direct": "prog_direct", "ssa": "prog_ssa", "oracle": "prog_oracle"}[which]
        return self._run([f"./{exe}"], src_dir, self.run_timeout)


def evaluate(tc: Toolchain, prog: FuzzProgram, src_dir, which=("direct", "ssa", "oracle"), write=True):
    """Compile and run the program; return {name: (kind, rc, text)}."""
    if write:
        os.makedirs(src_dir, exist_ok=True)
        with open(os.path.join(src_dir, "main.odin"), "w") as f:
            f.write(prog.render())
    res = {}
    for w in which:
        rc, out, err = tc.build(src_dir, w)
        if rc != 0:
            res[w] = ("build", rc, (out + err)[-3000:])
        else:
            rrc, rout, rerr = tc.run_bin(src_dir, w)
            res[w] = ("run", rrc, rout)
    return res


def signature(res):
    """The set of mismatching compiler pairs (plus oracle failure)."""
    sig = set()
    o = res.get("oracle")
    if o is None:
        return frozenset()
    if o[0] != "run":
        return frozenset({"oracle_failed"})
    for name in ("direct", "ssa"):
        if name in res and res[name] != o:
            sig.add(f"{name}_vs_oracle")
    if "direct" in res and "ssa" in res and res["direct"] != res["ssa"]:
        sig.add("ssa_vs_direct")
    return frozenset(sig)


def classify(sig):
    if not sig:
        return "clean"
    if sig == {"oracle_failed"}:
        return "invalid (oracle rejected the generated program)"
    if "direct_vs_oracle" in sig or "ssa_vs_oracle" in sig:
        return "miscompile (odinc differs from the oracle)"
    return "backend divergence (direct vs SSA only)"


def describe(sig):
    return ", ".join(sorted(sig))


# ---------------------------------------------------------------------------
# minimizer

def minimize(tc, prog, sig_target, max_attempts=200, verbose=False):
    """Greedy shrink: delete whole blocks, then individual lines, keeping the
    exact same mismatch signature.  Compile checks reject invalid programs."""
    attempts = 0
    best = prog.clone()

    def still_bad(cand):
        nonlocal attempts
        if attempts >= max_attempts:
            return False
        attempts += 1
        res = evaluate(tc, cand, _min_dir(), which=_which_for(sig_target))
        return signature(res) == sig_target

    changed = True
    while changed:
        changed = False
        i = len(best.blocks) - 1
        while i >= 0:
            if len(best.blocks) == 1:
                break
            cand = best.clone()
            del cand.blocks[i]
            if still_bad(cand):
                best = cand
                changed = True
            i -= 1
    for bi in range(len(best.blocks)):
        li = len(best.blocks[bi]["lines"]) - 1
        while li >= 0:
            cand = best.clone()
            del cand.blocks[bi]["lines"][li]
            if still_bad(cand):
                best = cand
                # The next line shifted into `li`; the last one may be gone.
                if li >= len(best.blocks[bi]["lines"]):
                    li = len(best.blocks[bi]["lines"]) - 1
            else:
                li -= 1
    return best, attempts


_MIN_DIR = None


def _min_dir():
    global _MIN_DIR
    if _MIN_DIR is None:
        _MIN_DIR = tempfile.mkdtemp(prefix="cgfuzz-min-", dir=SCRATCH_ROOT)
    return _MIN_DIR


def _which_for(sig):
    w = set()
    if "direct_vs_oracle" in sig or "oracle_failed" in sig:
        w |= {"direct", "oracle"}
    if "ssa_vs_oracle" in sig:
        w |= {"ssa", "oracle"}
    if "ssa_vs_direct" in sig:
        w |= {"ssa", "direct"}
    return tuple(sorted(w)) or ("direct", "ssa", "oracle")


# ---------------------------------------------------------------------------
# campaign

SCRATCH_ROOT = "/var/tmp"


def one_program(tc, seed, index, only, findings_dir, do_minimize, keep):
    prog = generate_program(seed, index, only)
    work = tempfile.mkdtemp(prefix=f"cgf{seed}_{index}_", dir=SCRATCH_ROOT)
    res = evaluate(tc, prog, work)
    sig = signature(res)
    line = f"seed {seed} #{index}: {classify(sig)}"
    detail = ""
    if sig and sig != frozenset({"oracle_failed"}):
        detail = describe(sig)
        # save the finding
        fd = os.path.join(findings_dir, f"finding_seed{seed}_{index}")
        os.makedirs(fd, exist_ok=True)
        with open(os.path.join(fd, "main.odin"), "w") as f:
            f.write(prog.render())
        with open(os.path.join(fd, "result.txt"), "w") as f:
            for name, r in sorted(res.items()):
                f.write(f"== {name}: {r[0]} rc={r[1]}\n")
                f.write(r[2] if r[0] == "build" else r[2])
                f.write("\n")
        if do_minimize:
            t0 = time.time()
            small, attempts = minimize(tc, prog, sig)
            with open(os.path.join(fd, "minimized.odin"), "w") as f:
                f.write(small.render())
            detail += f" minimized in {attempts} attempts ({time.time() - t0:.0f}s)"
    elif sig == frozenset({"oracle_failed"}):
        fd = os.path.join(findings_dir, f"invalid_seed{seed}_{index}")
        os.makedirs(fd, exist_ok=True)
        with open(os.path.join(fd, "main.odin"), "w") as f:
            f.write(prog.render())
        with open(os.path.join(fd, "result.txt"), "w") as f:
            for name, r in sorted(res.items()):
                f.write(f"== {name}: {r[0]} rc={r[1]}\n{r[2]}\n")
        detail = "oracle rejected the program (generator bug)"
    if not keep:
        subprocess.run(["rm", "-rf", work], check=False)
    if detail:
        line += f" [{detail}]"
    return line, bool(sig)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--odinc", default=os.environ.get("ODINC_BIN", "bin/odinc"))
    ap.add_argument("--odin", default=os.environ.get("ODIN", "/home/yuzer/code/Odin/odin"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT", "/home/yuzer/code/Odin"))
    ap.add_argument("--seeds", default="1")
    ap.add_argument("--count", type=int, default=200, help="programs per seed")
    ap.add_argument("--start", type=int, default=0, help="first program index")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--only", default="", help="comma list of block kinds (int,float,map,...)")
    ap.add_argument("--validate-only", action="store_true", help="only check that the oracle accepts every program")
    ap.add_argument("--minimize", action="store_true", help="minimize each finding")
    ap.add_argument("--keep", action="store_true", help="keep the per-program scratch dirs")
    ap.add_argument("--findings", default="", help="dir for findings (default: fresh /var/tmp dir)")
    ap.add_argument("--stop-after", type=int, default=0, help="stop after N findings")
    args = ap.parse_args()

    seeds = [int(s) for s in args.seeds.split(",") if s.strip()]
    only = set(args.only.split(",")) if args.only else None
    odinc = os.path.abspath(args.odinc)
    if not os.path.exists(odinc):
        raise SystemExit(f"odinc not found: {odinc}")
    tc = Toolchain(odinc, os.path.abspath(args.odin), args.odin_root)
    findings_dir = args.findings or tempfile.mkdtemp(prefix="cgfuzz-findings-", dir=SCRATCH_ROOT)
    os.makedirs(findings_dir, exist_ok=True)

    tasks = [(seed, idx) for seed in seeds for idx in range(args.start, args.start + args.count)]
    t0 = time.time()
    findings = 0
    invalid = 0
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        futs = {}
        for seed, idx in tasks:
            if args.validate_only:
                futs[ex.submit(validate_program, tc, seed, idx, only)] = (seed, idx)
            else:
                futs[ex.submit(one_program, tc, seed, idx, only, findings_dir, args.minimize, args.keep)] = (seed, idx)
        for fut in concurrent.futures.as_completed(futs):
            seed, idx = futs[fut]
            done += 1
            try:
                line, bad = fut.result()
            except Exception:
                print(f"seed {seed} #{idx}: harness error\n{traceback.format_exc()}")
                findings += 1
                continue
            if bad:
                if args.validate_only:
                    invalid += 1
                else:
                    findings += 1
                print(line, flush=True)
                if args.stop_after and findings >= args.stop_after:
                    for f in futs:
                        f.cancel()
                    break
    dt = time.time() - t0
    print(f"\n{done}/{len(tasks)} programs in {dt:.0f}s ({done / max(dt, 1e-9):.2f}/s), "
          f"findings: {findings}, invalid: {invalid}", flush=True)
    if findings_dir and (findings or invalid):
        print(f"findings saved under {findings_dir}")
    return 0 if (findings == 0) else 1


def validate_program(tc, seed, idx, only):
    prog = generate_program(seed, idx, only)
    work = tempfile.mkdtemp(prefix=f"cgfv{seed}_{idx}_", dir=SCRATCH_ROOT)
    try:
        res = evaluate(tc, prog, work, which=("oracle",))
        kind, rc, text = res["oracle"]
        if kind != "run":
            return f"seed {seed} #{idx}: oracle rejected\n{text}", True
        return f"seed {seed} #{idx}: ok", False
    finally:
        subprocess.run(["rm", "-rf", work], check=False)


if __name__ == "__main__":
    sys.exit(main())
