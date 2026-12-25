#!/usr/bin/env python3
"""Deterministic global-initialization differential generator.

Every seed produces a self-contained Odin program (or, for multi-file
seeds, a small package directory) that prints an initialization trace and
the values of its globals.  Initializers call a `probe` contextless
procedure that appends a tag to a global trace buffer and bumps a counter,
so the exact runtime initialization order is observable in stdout.
Constant globals, aggregate/slice/string/any/pointer globals, setter
procs mutating shared globals, transitive reads through helper procs,
@(init) procedures, thread_local globals and @(rodata) constants are
covered; declaration order is shuffled against dependency order so
forward references and interleaved independent globals occur.

Probed oracle rules (see docs/global_init_diff.md): a contextless call in
a global initializer runs at startup in dependency order; among the
globals whose dependencies have all run, the one earliest in source
order (package order, then file name, then declaration order) runs next.
@(init) procedures run after all global initializers, in source order.

The value sweep builds each program with odinc's direct and SSA backends
and with the official compiler and compares exit code and stdout of all
three (VALUE / BACKEND / REJECT / INVALID).  The reject battery compares
accept/reject only, for shapes the oracle refuses.

usage:
  tools/global_init_diff_gen.py --seed 7                  # print program
  tools/global_init_diff_gen.py --sweep 0 --count 400 --jobs 2 \
      --oracle /home/server/code/Odin/odin                # differential
  tools/global_init_diff_gen.py --reject-sweep \
      --oracle /home/server/code/Odin/odin                # reject battery
  tools/global_init_diff_gen.py --minimize prog.odin      # ddmin a divergence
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

    def chance(self, num, den):
        return self.range(den) < num

    def shuffle(self, seq):
        for i in range(len(seq) - 1, 0, -1):
            j = self.range(i + 1)
            seq[i], seq[j] = seq[j], seq[i]
        return seq


HEADER = """trace_buf: [1024]u8
trace_len: int
counter: int
shared: int
note :: proc "contextless" (tag: string) {
    for i in 0..<len(tag) { if trace_len < 1000 { trace_buf[trace_len] = tag[i]; trace_len += 1 } }
    if trace_len < 1000 { trace_buf[trace_len] = 59; trace_len += 1 }
    counter += 1
}
probe :: proc "contextless" (tag: string, v: int) -> int { note(tag); return v }
"""


def shuffled_decl(rng, decls):
    rng.shuffle(decls)
    return decls


# -- shape families ---------------------------------------------------------
# Each returns (decl_lines, print_pairs) where print_pairs is a list of
# (label, expr_source) printed in canonical order by main.

def fam_indep(rng, p):
    n = 2 + rng.range(5)
    decls, prints = [], []
    for i in range(n):
        name = "%sg%d" % (p, i)
        decls.append('%s := probe("%s", %d)' % (name, name, rng.range(90) + 1))
        prints.append((name, name))
    return shuffled_decl(rng, decls), prints


def fam_dag(rng, p):
    n = 3 + rng.range(5)
    decls, prints = [], []
    for i in range(n):
        name = "%sg%d" % (p, i)
        deps = [j for j in range(i) if rng.chance(1, 2)]
        expr = " + ".join("%sg%d" % (p, j) for j in deps)
        k = rng.range(20)
        if expr:
            init = "%s + %d" % (expr, k)
        else:
            init = str(k + 1)
        decls.append('%s := probe("%s", %s)' % (name, name, init))
        prints.append((name, name))
    return shuffled_decl(rng, decls), prints


def fam_chain(rng, p):
    n = rng.choice([3, 4, 5, 6, 8, 35, 38, 40])
    decls = []
    for i in range(n - 1):
        name = "%sc%d" % (p, i)
        nxt = "%sc%d" % (p, i + 1)
        k = rng.range(5) + 1
        if rng.chance(1, 2):
            decls.append("%s: int = %s + %d" % (name, nxt, k))
        else:
            decls.append("%s := %s + %d" % (name, nxt, k))
    decls.append("%sc%d := %d" % (p, n - 1, rng.range(5) + 1))
    prints = [("%sc0" % p, "%sc0" % p),
              ("%sc%d" % (p, n // 2), "%sc%d" % (p, n // 2)),
              ("%sc%d" % (p, n - 1), "%sc%d" % (p, n - 1))]
    return decls, prints  # already reverse-declared


def fam_consts(rng, p):
    decls = [
        "%sC0 :: %d" % (p, rng.range(9) + 1),
        "%sC1 :: %sC0 * 3 + %d" % (p, p, rng.range(5)),
        "%sTC: int : %sC1 + %sC0" % (p, p, p),
        "%sSZ :: size_of([%d]u8)" % (p, rng.range(6) + 2),
        "%sAL :: align_of(f64)" % p,
        "%sOF :: offset_of(struct { a: u8, b: u32, c: u16 }, b)" % p,
        '%sLN :: len("hello")' % p,
        "%sG :: %sTC + int(%sSZ) + int(%sOF) + %sLN + int(%sAL)" % (p, p, p, p, p, p),
        "%sarr: [%sC0 + 2]int" % (p, p),
    ]
    prints = [("%sC1" % p, "%sC1" % p), ("%sTC" % p, "%sTC" % p),
              ("%sG" % p, "%sG" % p), ("%sarr" % p, "%sarr" % p)]
    if rng.chance(1, 2):
        decls.append('%sg := probe("%sg", %sG + int(%sSZ))' % (p, p, p, p))
        prints.append(("%sg" % p, "%sg" % p))
    return shuffled_decl(rng, decls), prints


def fam_agg(rng, p):
    decls = [
        '%sarr := [3]int{probe("%sarr0", %d), %d, probe("%sarr2", %sg)}' % (
            p, p, rng.range(20) + 1, rng.range(20), p, p),
        "%sS :: struct { x: int, y: int }" % p,
        '%ss := %sS{x = probe("%ssx", %d), y = %sg}' % (
            p, p, p, rng.range(20) + 1, p),
        '%sg := probe("%sg", %d)' % (p, p, rng.range(20) + 1),
        "%sr := %sarr[0] + %ss.x + %sarr[2]" % (p, p, p, p),
    ]
    prints = [(x, x) for x in ("%sarr" % p, "%ss" % p, "%sg" % p, "%sr" % p)]
    return shuffled_decl(rng, decls), prints


def fam_aggread(rng, p):
    decls = [
        "%sarr := [3]int{%sg0, %d, %sg1}" % (p, p, rng.range(9), p),
        '%sg0 := probe("%sg0", %d)' % (p, p, rng.range(20) + 1),
        '%sg1 := probe("%sg1", %d)' % (p, p, rng.range(20) + 1),
        "%sS :: struct { x: int, y: int }" % p,
        "%ss := %sS{x = %sg1, y = %sarr[2]}" % (p, p, p, p),
    ]
    prints = [(x, x) for x in ("%sarr" % p, "%sg0" % p, "%sg1" % p, "%ss" % p)]
    return shuffled_decl(rng, decls), prints


def fam_sideeffect(rng, p):
    k = rng.range(50) + 2
    aux = (
        '%sset :: proc "contextless" (v: int) -> int { shared = v; note("%sset"); return v }\n'
        '%sread :: proc "contextless" () -> int { return shared }'
    ) % (p, p, p)
    decls = [
        "%sdirect := shared" % p,
        "%ssetg := %sset(%d)" % (p, p, k),
        "%sviag := %sread()" % (p, p),
        "%safter := shared + %ssetg" % (p, p),
    ]
    prints = [(x, x) for x in ("%sdirect" % p, "%ssetg" % p, "%sviag" % p,
                               "%safter" % p, "shared")]
    return [aux] + shuffled_decl(rng, decls), prints


def fam_transitive(rng, p):
    k = rng.range(50) + 1
    mode = rng.range(2)
    aux = (
        '%svia :: proc "contextless" () -> int { return %sgtarget }\n'
        '%svia2 :: proc "contextless" () -> int { _ = probe("%svia2", 0); return %sgtarget }'
    ) % (p, p, p, p, p)
    if mode == 0:
        reader = '%sgreader := probe("%sgreader", 0) + %svia()' % (p, p, p)
    else:
        reader = "%sgreader := %svia2()" % (p, p)
    decls = [reader, '%sgtarget := probe("%sgtarget", %d)' % (p, p, k)]
    prints = [("%sgtarget" % p, "%sgtarget" % p),
              ("%sgreader" % p, "%sgreader" % p)]
    return [aux] + decls, prints


def fam_slice(rng, p):
    decls = [
        '%ssl := []int{probe("%ssl0", %d), probe("%ssl1", %d)}' % (
            p, p, rng.range(20) + 1, p, rng.range(20) + 1),
        '%sarr := [2]int{probe("%sarr", %d), 9}' % (p, p, rng.range(20) + 1),
        "%ssub := %sarr[:]" % (p, p),
        "%sg := %ssub[0] + %ssl[1]" % (p, p, p),
    ]
    prints = [(x, x) for x in ("%ssl" % p, "%sarr" % p, "%ssub" % p, "%sg" % p)]
    return shuffled_decl(rng, decls), prints


def fam_string_any(rng, p):
    aux = (
        '%spstr :: proc "contextless" (tag: string, v: string) -> string { note(tag); return v }\n'
        '%spbool :: proc "contextless" (tag: string) -> bool { note(tag); return true }\n'
        '%spfloat :: proc "contextless" (tag: string) -> f64 { note(tag); return 2.5 }'
    ) % (p, p, p)
    decls = [
        '%ss := %spstr("%ss", "strval")' % (p, p, p),
        '%scs: cstring = "cstrval"' % p,
        '%sb := %spbool("%sb")' % (p, p, p),
        '%sf := %spfloat("%sf")' % (p, p, p),
        '%sa: any = probe("%sa", %d)' % (p, p, rng.range(50) + 1),
        '%sg := probe("%sg", %d)' % (p, p, rng.range(50) + 1),
        "%sanyg: any = %sg" % (p, p),
    ]
    prints = [(x, x) for x in ("%ss" % p, "%scs" % p, "%sb" % p, "%sf" % p,
                               "%sa" % p, "%sg" % p, "%sanyg" % p)]
    return [aux] + shuffled_decl(rng, decls), prints


def fam_pointer(rng, p):
    decls = [
        '%sg := probe("%sg", %d)' % (p, p, rng.range(50) + 1),
        "%sp: ^int = &%sg" % (p, p),
        "%sS :: struct { x: int }" % p,
        '%ss := %sS{x = probe("%ss", %d)}' % (p, p, p, rng.range(50) + 1),
        "%spf: ^int = &%ss.x" % (p, p),
        "%sr: int = %sp^ + %spf^" % (p, p, p),
    ]
    prints = [("%sg" % p, "%sg" % p), ("%spv" % p, "%sp^" % p),
              ("%ss" % p, "%ss" % p), ("%spfvv" % p, "%spf^" % p),
              ("%sr" % p, "%sr" % p)]
    return shuffled_decl(rng, decls), prints


def fam_init(rng, p):
    # Names sort in the opposite order to declaration order on purpose.
    names = ["%sinit_zz" % p, "%sinit_mm" % p, "%sinit_aa" % p]
    tags = ["%s_zz" % p, "%s_mm" % p, "%s_aa" % p]
    decls = []
    for nm, tg in zip(names, tags):
        decls.append('@(init)\n%s :: proc "contextless" () { note("%s") }' % (nm, tg))
    decls.append('%sg := probe("%sg", %d)' % (p, p, rng.range(50) + 1))
    decls.insert(rng.range(len(decls) + 1), decls.pop())
    prints = [("%sg" % p, "%sg" % p)]
    return decls, prints


def fam_tls(rng, p):
    k = rng.range(50) + 1
    decls = [
        "@(thread_local)\n%stl: int" % p,
        "%sset :: proc \"contextless\" (v: int) -> int { %stl = v; return v }" % (p, p),
        "%ssg := %sset(%d)" % (p, p, k),
        "%sgr := %stl + %ssg" % (p, p, p),
    ]
    prints = [("%stl" % p, "%stl" % p), ("%ssg" % p, "%ssg" % p),
              ("%sgr" % p, "%sgr" % p)]
    return shuffled_decl(rng, decls), prints


def fam_mutual(rng, p):
    n0 = rng.range(6) + 1
    decls = [
        '%sping :: proc "contextless" (n: int) -> int { if n <= 0 { return 1 }; return %spong(n - 1) + 1 }' % (p, p),
        '%spong :: proc "contextless" (n: int) -> int { if n <= 0 { return 100 }; return %sping(n - 1) + 1 }' % (p, p),
        '%sg := probe("%sg", %sping(%d))' % (p, p, p, n0),
        "%sh := %sg + %spong(%d)" % (p, p, p, rng.range(5)),
    ]
    prints = [("%sg" % p, "%sg" % p), ("%sh" % p, "%sh" % p)]
    return decls, prints


def fam_rodata(rng, p):
    decls = [
        "@(rodata)\n%sro: int = %d" % (p, rng.range(50) + 1),
        "@(rodata)\n%sroarr := [2]int{%d, %d}" % (p, rng.range(9), rng.range(9)),
        '%sg := %sro + %sroarr[1] + probe("%sg", 1)' % (p, p, p, p),
        "%sarr := [2]int{%sro, %sroarr[0]}" % (p, p, p),
    ]
    prints = [(x, x) for x in ("%sro" % p, "%sroarr" % p, "%sg" % p, "%sarr" % p)]
    return decls, prints


def fam_union(rng, p):
    decls = [
        "%sU :: union { int, string }" % p,
        '%su: %sU = probe("%su", %d)' % (p, p, p, rng.range(50) + 1),
        '%sg := probe("%sg", %d)' % (p, p, rng.range(50) + 1),
    ]
    prints = [(x, x) for x in ("%su" % p, "%sg" % p)]
    return shuffled_decl(rng, decls), prints


def fam_transmute(rng, p):
    decls = [
        "%sg1: u32 = transmute(u32)f32(1.5)" % p,
        "%sg2: f32 = transmute(f32)i32(%d)" % (p, rng.range(90) + 1),
        "%sE :: enum { A, B, C, D }" % p,
        "%sBS :: bit_set[%sE; u32]" % (p, p),
        "%sg3: %sBS = transmute(%sBS)u32(5)" % (p, p, p),
        "%sg4 := probe(\"%sg4\", int(%sg1))" % (p, p, p),
    ]
    prints = [(x, x) for x in ("%sg1" % p, "%sg2" % p, "%sg3" % p, "%sg4" % p)]
    return shuffled_decl(rng, decls), prints


FAMILIES = [fam_indep, fam_dag, fam_chain, fam_consts, fam_agg, fam_aggread,
            fam_sideeffect, fam_transitive, fam_slice, fam_string_any,
            fam_pointer, fam_init, fam_tls, fam_mutual, fam_rodata, fam_union,
            fam_transmute]
COMBO_SAFE = [fam_dag, fam_agg, fam_indep, fam_string_any, fam_union,
              fam_pointer, fam_slice, fam_mutual, fam_transmute]


def main_source(decls, prints):
    args = []
    for label, expr in prints:
        args.append('"%s=", %s' % (label, expr))
    show = ", ".join(args)
    body = ['    fmt.print("trace=[")',
            '    fmt.print(string(trace_buf[:trace_len]))']
    if show:
        body.append('    fmt.println("] counter=", counter, %s)' % show)
    else:
        body.append('    fmt.println("] counter=", counter)')
    return ('package main\nimport "core:fmt"\n' + HEADER + "\n".join(decls) +
            "\nmain :: proc() {\n" + "\n".join(body) + "\n}\n")


def gen_program(seed):
    rng = Rng(seed * 2654435761 + 97)
    if rng.chance(1, 4):
        f1 = rng.choice(COMBO_SAFE)
        f2 = rng.choice(COMBO_SAFE)
        d1, p1 = f1(rng, "a")
        d2, p2 = f2(rng, "b")
        decls = d1 + d2
        if rng.chance(1, 2):
            decls = d2 + d1
        return main_source(decls, p1 + p2)
    fam = rng.choice(FAMILIES)
    decls, prints = fam(rng, "")
    return main_source(decls, prints)


def gen_program_files(seed):
    """Multi-file variant: probe/header in a_part.odin, main in
    m_main.odin, half the globals in z_part.odin."""
    rng = Rng(seed * 40503 + 12345)
    n = 3 + rng.range(4)
    dep2 = [j for j in range(1) if rng.chance(1, 1)]
    del dep2
    a_decls, z_decls, prints = [], [], []
    for i in range(n):
        name = "g%d" % i
        if i == 0 or rng.chance(1, 2):
            init = str(rng.range(20) + 1)
        else:
            init = "g%d + %d" % (rng.range(i), rng.range(10))
        line = '%s := probe("%s", %s)' % (name, name, init)
        (a_decls if i % 2 == 0 else z_decls).append(line)
        prints.append((name, name))
    rng.shuffle(a_decls)
    rng.shuffle(z_decls)
    show = ", ".join('"%s=", %s' % (lb, ex) for lb, ex in prints)
    files = {
        "a_part.odin": 'package main\nimport "core:fmt"\n' + HEADER +
                       "\n".join(a_decls) + "\n",
        "z_part.odin": "package main\n\n" + "\n".join(z_decls) + "\n",
        "m_main.odin": (
            'package main\nimport "core:fmt"\nmain :: proc() {\n'
            '    fmt.print("trace=[")\n'
            '    fmt.print(string(trace_buf[:trace_len]))\n'
            '    fmt.println("] counter=", counter, %s)\n}\n' % show),
    }
    return files


def gen_any(seed):
    """Returns ('single', text) or ('multi', {filename: text})."""
    rng = Rng(seed * 2654435761 + 97)
    # Peek at the family draw without consuming differently: multi-file
    # programs replace roughly one seed in eight (checked on a derived
    # stream so single-file programs keep their identity).
    probe_rng = Rng(seed * 974634 + 7)
    if probe_rng.range(8) == 0:
        return ("multi", gen_program_files(seed))
    return ("single", gen_program(seed))


# -- reject battery -----------------------------------------------------------

REJECT_SHAPES = {
    "ctx_global_call": """package main
import "core:fmt"
p :: proc (v: int) -> int { return v + 1 }
g := p(1)
main :: proc() { fmt.println(g) }
""",
    "ctx_agg_elem": """package main
import "core:fmt"
p :: proc (v: int) -> int { return v + 1 }
arr := [2]int{p(1), 2}
main :: proc() { fmt.println(arr) }
""",
    "ctx_slice_elem": """package main
import "core:fmt"
p :: proc (v: int) -> int { return v + 1 }
sl := []int{p(1), 2}
main :: proc() { fmt.println(sl) }
""",
    "const_proc_call": """package main
import "core:fmt"
pure :: proc "contextless" (x: int) -> int { return x * 2 }
A :: pure(21)
main :: proc() { fmt.println(A) }
""",
    "const_transmute": """package main
import "core:fmt"
A :: transmute(u32)f32(1.5)
main :: proc() { fmt.println(A) }
""",
    "const_from_global": """package main
import "core:fmt"
g1 := 7
A :: g1 + 1
main :: proc() { fmt.println(A) }
""",
    "enum_proc": """package main
import "core:fmt"
pure :: proc "contextless" (x: int) -> int { return x * 2 }
E :: enum { A = pure(3) }
main :: proc() { fmt.println(E.A) }
""",
    "array_len_proc": """package main
import "core:fmt"
pure :: proc "contextless" (x: int) -> int { return x * 2 }
arr: [pure(3)]int
main :: proc() { fmt.println(len(arr)) }
""",
    "when_proc": """package main
import "core:fmt"
ising :: proc "contextless" (x: int) -> bool { return x == 2 }
when ising(2) { A :: 1 } else { A :: 2 }
main :: proc() { fmt.println(A) }
""",
    "run_in_const": """package main
import "core:fmt"
double :: proc (x: int) -> int { return x * 2 }
A :: #run(double(21))
main :: proc() { fmt.println(A) }
""",
    "tl_with_init": """package main
import "core:fmt"
@(thread_local)
tl: int = 7
main :: proc() { fmt.println(tl) }
""",
    "rodata_dyn": """package main
import "core:fmt"
cnt: int
p :: proc "contextless" (v: int) -> int { cnt += 1; return v }
@(rodata)
g := p(7)
main :: proc() { fmt.println(g, cnt) }
""",
    "rodata_var_read": """package main
import "core:fmt"
g1 := 7
@(rodata)
g := g1
main :: proc() { fmt.println(g) }
""",
    "rodata_scalar_ptr": """package main
import "core:fmt"
g1 := 7
@(rodata)
p: ^int = &g1
main :: proc() { fmt.println(p^) }
""",
    "rodata_agg_ptr_elem": """package main
import "core:fmt"
g1 := 7
@(rodata)
arr := [1]^int{&g1}
main :: proc() { fmt.println(arr[0]^) }
""",
    "dyn_cycle": """package main
import "core:fmt"
p :: proc "contextless" (v: int) -> int { return v }
a := p(b + 1)
b := p(a + 1)
main :: proc() { fmt.println(a, b) }
""",
    "scalar_cycle": """package main
import "core:fmt"
a: int = b + 1
b: int = a + 1
main :: proc() { fmt.println(a, b) }
""",
    "const_cycle": """package main
import "core:fmt"
A :: B + 1
B :: A + 1
main :: proc() { fmt.println(A) }
""",
    "self_read": """package main
import "core:fmt"
p :: proc "contextless" (v: int) -> int { return v }
g := p(g + 1)
main :: proc() { fmt.println(g) }
""",
    "map_make_global": """package main
import "core:fmt"
g := make(map[string]int)
main :: proc() { fmt.println(g) }
""",
    "init_not_contextless": """package main
import "core:fmt"
@(init)
initp :: proc() {}
main :: proc() { fmt.println(1) }
""",
    "any_ctxful": """package main
import "core:fmt"
p :: proc (v: int) -> int { return v }
g: any = p(1)
main :: proc() { fmt.println(g) }
""",
    "typed_const_proc": """package main
import "core:fmt"
pure :: proc "contextless" (x: int) -> int { return x * 2 }
C: int : pure(21)
main :: proc() { fmt.println(C) }
""",
    "when_in_body": """package main
import "core:fmt"
ising :: proc "contextless" (x: int) -> bool { return x == 2 }
main :: proc() { when ising(2) { fmt.println(1) } else { fmt.println(2) } }
""",
    "addr_const": """package main
import "core:fmt"
g1 := 7
P :: &g1
main :: proc() { fmt.println(P^) }
""",
    "const_transmute_to_enum": """package main
import "core:fmt"
E :: enum u32 { A = 1, B = 2 }
X :: transmute(E)u32(2)
main :: proc() { fmt.println(X) }
""",
    "const_transmute_float": """package main
import "core:fmt"
A :: transmute(u32)f32(1.5)
main :: proc() { fmt.println(A) }
""",
    "nested_init": """package main
import "core:fmt"
outer :: proc() {
    @(init)
    inner :: proc "contextless" () {}
}
main :: proc() { fmt.println(1) }
""",
}


# -- sweep harness ------------------------------------------------------------

def run_cmd(cmd, timeout, env):
    try:
        p = subprocess.run(cmd, timeout=timeout, env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return (p.returncode, p.stdout.decode("utf-8", "replace"),
                p.stderr.decode("utf-8", "replace"))
    except subprocess.TimeoutExpired:
        return ("timeout", "", "")


def build_target(compiler, target, out, env, build_timeout, backend=None,
                 oracle=False, is_dir=False):
    if oracle:
        if is_dir:
            cmd = [compiler, "build", target, "-out:" + out]
        else:
            cmd = [compiler, "build", target, "-file", "-out:" + out]
    else:
        cmd = [compiler, "build", target, "-out:" + out,
               "-backend:" + (backend or "direct")]
        if not is_dir:
            cmd.insert(3, "-file")
    code, stdout, stderr = run_cmd(cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    return None  # built ok


def build_and_run(compiler, target, out, env, build_timeout, run_timeout,
                  backend=None, oracle=False, is_dir=False):
    fail = build_target(compiler, target, out, env, build_timeout, backend,
                        oracle, is_dir)
    if fail is not None:
        return fail
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def write_target(workdir, seed, kind, payload):
    if kind == "single":
        src = os.path.join(workdir, "seed_%d.odin" % seed)
        with open(src, "w") as f:
            f.write(payload)
        return (src, False, src)
    d = os.path.join(workdir, "seed_%d" % seed)
    os.makedirs(d, exist_ok=True)
    for name, text in payload.items():
        with open(os.path.join(d, name), "w") as f:
            f.write(text)
    return (d, True, os.path.join(d, "a_part.odin"))


def one_seed(seed, opts, workdir):
    kind, payload = gen_any(seed)
    target, is_dir, keep_src = write_target(workdir, seed, kind, payload)
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    res = {}
    res["oracle"] = build_and_run(opts.oracle, target,
                                  os.path.join(workdir, "seed_%d_oracle" % seed),
                                  env, opts.build_timeout, opts.run_timeout,
                                  oracle=True, is_dir=is_dir)
    for backend in ("direct", "ssa"):
        res[backend] = build_and_run(
            opts.odinc, target,
            os.path.join(workdir, "seed_%d_%s" % (seed, backend)), env,
            opts.build_timeout, opts.run_timeout, backend=backend,
            is_dir=is_dir)
    return (seed, classify(res), res, keep_src)


def same(a, b):
    return a[0] == b[0] and (a[0] != 0 or a[1] == b[1])


def classify(res):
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
    la, lb = a[1].splitlines(), b[1].splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return "line %d:\n    odinc:   %s\n    oracle:  %s" % (i, la[i], lb[i])
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return "line %d: odinc=%r oracle=%r" % (
            i, la[i] if i < len(la) else "<missing>",
            lb[i] if i < len(lb) else "<missing>")
    return "stderr differs: odinc=%r oracle=%r" % (a[2][-200:], b[2][-200:])


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="init_diff_",
                                         dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    counts = {}
    bad = 0
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, detail, res, keep_src = fut.result()
            done += 1
            kind = detail["kind"] if detail else "clean"
            counts[kind] = counts.get(kind, 0) + 1
            if detail is None:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad += 1
            print("seed %d: %s" % (seed, kind))
            print("  " + detail["detail"].replace("\n", "\n  "))
            print("  program kept at %s" % keep_src)
    summary = ", ".join("%d %s" % (counts[k], k) for k in sorted(counts))
    print("%d seeds run from %d: %s" % (done, opts.sweep, summary or "all clean"))
    return 1 if bad else 0


def reject_sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="init_reject_",
                                         dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    bad = 0
    for name in sorted(REJECT_SHAPES):
        src = os.path.join(keep, name + ".odin")
        with open(src, "w") as f:
            f.write(REJECT_SHAPES[name])
        results = {}
        results["oracle"] = build_target(
            opts.oracle, src, os.path.join(keep, name + "_oracle"), env,
            opts.build_timeout, oracle=True) is None
        for backend in ("direct", "ssa"):
            results[backend] = build_target(
                opts.odinc, src, os.path.join(keep, name + "_" + backend), env,
                opts.build_timeout, backend=backend) is None
        oracle_ok = results["oracle"]
        agree = (results["direct"] == oracle_ok and results["ssa"] == oracle_ok)
        status = "ok" if agree else "DIVERGE"
        if not agree:
            bad += 1
        print("%s: oracle=%s direct=%s ssa=%s %s" % (
            name, "accept" if oracle_ok else "reject",
            "accept" if results["direct"] else "reject",
            "accept" if results["ssa"] else "reject", status))
    print("reject battery: %d shapes, %d divergences" % (len(REJECT_SHAPES), bad))
    return 1 if bad else 0


# -- minimization (single-file programs only) ----------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    workdir = tempfile.mkdtemp(prefix="init_min_",
                               dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root

    def diverges(src_text):
        path = os.path.join(workdir, "min.odin")
        with open(path, "w") as f:
            f.write(src_text)
        o = build_and_run(opts.oracle, path, os.path.join(workdir, "o"), env,
                          opts.build_timeout, opts.run_timeout, oracle=True) \
            if opts.oracle else None
        d = build_and_run(opts.odinc, path, os.path.join(workdir, "d"), env,
                          opts.build_timeout, opts.run_timeout, "direct")
        s = build_and_run(opts.odinc, path, os.path.join(workdir, "s"), env,
                          opts.build_timeout, opts.run_timeout, "ssa")
        if o is None or o[0] in ("build-fail", "timeout"):
            return False
        if d[0] == "build-fail" or s[0] == "build-fail":
            return True
        if not same(d, s):
            return True
        return not same(d, o)

    if not diverges(text):
        print("the program does not diverge: nothing to minimize")
        return 1
    cur = list(lines)
    chunk = max(1, len(cur) // 2)
    while chunk >= 1:
        removed = False
        i = 0
        while i < len(cur):
            trial = cur[:i] + cur[i + chunk:]
            if diverges("\n".join(trial)):
                cur = trial
                removed = True
            else:
                i += chunk
        if not removed:
            chunk //= 2
    out = opts.out or (opts.minimize + ".min.odin")
    with open(out, "w") as f:
        f.write("\n".join(cur))
    print("minimized program written to %s" % out)
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, help="print the program for this seed")
    ap.add_argument("--out", help="write the generated program here instead of stdout")
    ap.add_argument("--sweep", type=int, help="first seed of a differential sweep")
    ap.add_argument("--count", type=int, default=20, help="number of seeds to sweep")
    ap.add_argument("--reject-sweep", action="store_true",
                    help="run the accept/reject battery")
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
    if opts.reject_sweep:
        if not opts.oracle:
            print("--reject-sweep needs --oracle")
            return 2
        return reject_sweep(opts)
    if opts.sweep is not None:
        if not opts.oracle:
            print("--sweep needs --oracle (the official compiler is the reference)")
            return 2
        return sweep(opts)
    seed = opts.seed if opts.seed is not None else 0
    kind, payload = gen_any(seed)
    if kind == "multi":
        text = "".join("// file: %s\n%s\n" % (name, payload[name])
                       for name in sorted(payload))
    else:
        text = payload
    if opts.out:
        with open(opts.out, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
