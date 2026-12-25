#!/usr/bin/env python3
"""Deterministic overload-resolution differential generator for odinc.

Each seed produces exactly one Odin program (a local splitmix64 PRNG, no
dependence on Python's random module) made of independent blocks.  Every
block declares an overload group (`g :: proc{...}`, the reference's
procedure-group form) or a polymorphic procedure, then calls it one or
more times from `main`.  Each candidate prints a tag naming itself from
inside its own body and returns a value computed from its arguments, so
stdout reveals both *which* candidate won and *what value* came back.

    tools/overload_diff_gen.py --seed 0               # print one program
    tools/overload_diff_gen.py --sweep 0 --count 400 --jobs 2 \
        --oracle /home/server/code/Odin/odin          # accept differential
    tools/overload_diff_gen.py --reject-sweep 0 --count 160 --jobs 2 \
        --oracle /home/server/code/Odin/odin          # reject differential
    tools/overload_diff_gen.py --minimize prog.odin [--reject]

The accept sweep builds every program with -backend:direct and
-backend:ssa (odinc, ODINC_NO_CACHE=1) and with the official compiler,
then compares exit code and stdout of all three.  The reject sweep
generates programs whose single call the reference rejects (ambiguous,
no viable member, duplicate signature, inference failure, ...); it
compares accept/reject only, never diagnostic text.

Shape families were probed against the oracle first (see
docs/overload_diff.md): only shapes the oracle accepts with a
deterministic winner appear in the accept battery.  Candidate
declaration order inside each group is shuffled per seed, so a winner
that depends on declaration order shows up as a divergence (the
reference result must not).

Documented divergence: same-name redeclaration (`f :: proc...` twice)
is an odinc extension the reference rejects with a redeclaration error.
It is deliberately not generated here (the oracle cannot accept it);
docs/overload_diff.md records it.  A second documented divergence, the
reference rejecting `switch T` over a `$T: typeid` parameter while
odinc accepts it as a typeid switch, is generated in the reject battery
under the `switch_t` family and reported as an expected divergence
rather than a failure.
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
        z = ((z ^ (z >> 31)) * 0x94D049BB133111EB) & MASK64
        return z ^ (z >> 31)

    def range(self, n):
        return self.next_u64() % n

    def choice(self, seq):
        return seq[self.range(len(seq))]

    def chance(self, pct):
        return self.range(100) < pct

    def shuffle(self, seq):
        for i in range(len(seq) - 1, 0, -1):
            j = self.range(i + 1)
            seq[i], seq[j] = seq[j], seq[i]
        return seq

    def sample(self, seq, k):
        pool = list(seq)
        self.shuffle(pool)
        return pool[:k]


class Gen:
    def __init__(self, seed):
        self.rng = Rng(seed)
        self.seed = seed
        self.decls = []    # top-level declarations, in emit order
        self.varlines = []  # main() variable setup, in block order
        self.calls = []    # main() call/print lines, in block order
        self.nblocks = 0

    # -- emit helpers -------------------------------------------------------

    def add_decl(self, line=""):
        self.decls.append(line)

    def group(self, b, members):
        """members: list of (suffix, one-line proc decl after 'name :: ').
        Emits the candidates (shuffled declaration order) and the group.
        Returns the group name."""
        order = list(range(len(members)))
        self.rng.shuffle(order)
        names = []
        for oi in order:
            suf, decl = members[oi]
            name = "b%d_%s" % (b, suf)
            names.append(name)
            self.add_decl("%s :: %s" % (name, decl))
        gname = "b%d_g" % b
        # Group membership order follows declaration order of candidates
        # in the shuffled emit order above (names list is emit order).
        self.add_decl("%s :: proc{%s}" % (gname, ", ".join(names)))
        return gname

    def call(self, b, expr):
        """expr is a full call expression returning int (or string)."""
        self.calls.append('\tfmt.println("R%d_%d=", %s)' % (
            b, len([c for c in self.calls if c.startswith('\tfmt.println("R%d_' % b)]), expr))

    # -- block builders (accept battery) ------------------------------------

    def blk_argc(self, b):
        g = self.group(b, [
            ("a", 'proc(x: int) -> int { fmt.println("B%dA1"); return x + 1 }' % b),
            ("c", 'proc(x, y: int) -> int { fmt.println("B%dA2"); return x + y }' % b),
            ("d", 'proc(x, y, z: int) -> int { fmt.println("B%dA3"); return x + y + z }' % b),
        ])
        self.calls.append('\tfmt.printf("B%d r1=%%d\\n", %s(1))' % (b, g))
        self.calls.append('\tfmt.printf("B%d r2=%%d\\n", %s(20, 22))' % (b, g))
        self.calls.append('\tfmt.printf("B%d r3=%%d\\n", %s(1, 2, 3))' % (b, g))

    def blk_widths_typed(self, b):
        widths = self.rng.sample(
            ["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64"], self.rng.range(3) + 3)
        members = []
        for w in widths:
            members.append((w, 'proc(x: %s) -> int { fmt.println("B%d%s"); return int(x) }' % (w, b, w)))
        g = self.group(b, members)
        for i, w in enumerate(widths):
            self.varlines.append("\tv%d_%s: %s = %d" % (b, w, w, i + 1))
        for w in widths:
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_%s))' % (b, g, b, w))

    def blk_untyped_int(self, b):
        # (candidates, literal, expected-winner family handled by oracle)
        shapes = [
            (["int", "i64"], ["1", "-7", "123456"]),
            (["i64", "f64"], ["-3", "42"]),
            (["u8", "i64"], ["300", "100000"]),
            (["u8", "i16"], ["300", "-1"]),
            (["int", "u8"], ["5", "200"]),
            (["u32", "i64"], ["-1"]),
            (["i32", "u64"], ["-2"]),
            (["i128", "f64"], ["5", "-5"]),
        ]
        cand, lits = self.rng.choice(shapes)
        members = []
        for t in cand:
            conv = "int(x)" if t != "int" else "x"
            members.append((t.replace("!", ""), 'proc(x: %s) -> int { fmt.println("B%d%s"); return %s }' % (t, b, t, conv)))
        g = self.group(b, members)
        for lit in lits:
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(%s))' % (b, g, lit))

    def blk_untyped_float(self, b):
        shapes = [
            (["f32", "f64"], ["1.5"]),
            (["f16", "f64"], ["2.5"]),
            (["int", "f64"], ["1", "1.5", "2.0"]),
            (["f64", "complex128"], ["1.5"]),
        ]
        cand, lits = self.rng.choice(shapes)
        members = []
        for t in cand:
            if t.startswith("complex"):
                body = 'proc(x: %s) -> int { fmt.println("B%d%s"); return int(real(x)) }' % (t, b, t)
            elif t == "int":
                body = 'proc(x: int) -> int { fmt.println("B%dint"); return x }' % b
            else:
                body = 'proc(x: %s) -> int { fmt.println("B%d%s"); return int(x) }' % (t, b, t)
            members.append((t, body))
        g = self.group(b, members)
        for lit in lits:
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(%s))' % (b, g, lit))

    def blk_float_typed(self, b):
        types_ = self.rng.sample(["f16", "f32", "f64"], self.rng.range(2) + 2)
        members = [(t, 'proc(x: %s) -> int { fmt.println("B%d%s"); return int(x) }' % (t, b, t)) for t in types_]
        g = self.group(b, members)
        for t in types_:
            self.varlines.append("\tv%d_%s: %s = 3" % (b, t, t))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_%s))' % (b, g, b, t))
        if self.rng.chance(50):
            # typed float constants of exactly these types
            for t in types_:
                self.calls.append('\tfmt.printf("B%d %%d\\n", %s(%s(1)))' % (b, g, t))

    def blk_distinct_typed(self, b):
        base = self.rng.choice(["int", "i32", "u64", "f64", "string"])
        dname = "D%d" % b
        self.add_decl("%s :: distinct %s" % (dname, base))
        conv = "len(x)" if base == "string" else ("int(x)" if base != "int" else "int(x)")
        members = [
            ("d", 'proc(x: %s) -> int { fmt.println("B%dDIST"); return %s }' % (dname, b, conv)),
            ("p", 'proc(x: %s) -> int { fmt.println("B%dPLAIN"); return %s }' % (base, b, conv)),
        ]
        g = self.group(b, members)
        if base == "string":
            self.varlines.append('\tv%d_d: %s = "hi"' % (b, dname))
            self.varlines.append('\tv%d_p: %s = "hello"' % (b, base))
        elif base == "f64":
            self.varlines.append("\tv%d_d: %s = 1.5" % (b, dname))
            self.varlines.append("\tv%d_p: %s = 2.5" % (b, base))
        else:
            self.varlines.append("\tv%d_d: %s = 3" % (b, dname))
            self.varlines.append("\tv%d_p: %s = 4" % (b, base))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_d))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_p))' % (b, g, b))

    def blk_distinct_untyped(self, b):
        # Untyped literal whose default type is the distinct's base, against
        # a wider same-family member (the distinct member wins), or against
        # a cross-family member.
        shapes = [
            ("int", "i64", "5"),
            ("int", "f64", "5"),
            ("f64", "f32", "1.5"),
            ("rune", "i32", "'x'"),
            ("int", "u64", "5"),
        ]
        base, other, lit = self.rng.choice(shapes)
        dname = "D%d" % b
        self.add_decl("%s :: distinct %s" % (dname, base))
        dconv = "int(x)"
        oconv = "int(x)" if other != "int" else "x"
        members = [
            ("d", 'proc(x: %s) -> int { fmt.println("B%dDIST"); return %s }' % (dname, b, dconv)),
            ("o", 'proc(x: %s) -> int { fmt.println("B%dOTHER"); return %s }' % (other, b, oconv)),
        ]
        g = self.group(b, members)
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(%s))' % (b, g, lit))

    def blk_enum(self, b):
        backing = self.rng.choice(["", "u8", "i64"])
        ename = "E%d" % b
        self.add_decl("%s :: enum %s {A, B, C}" % (ename, backing + (" " if backing else "")))
        other = self.rng.choice(["int", "i64", "u8"] if backing else ["int", "f64"])
        members = [
            ("e", 'proc(x: %s) -> int { fmt.println("B%dENUM"); return int(x) }' % (ename, b)),
            ("o", 'proc(x: %s) -> int { fmt.println("B%dOTHER"); return int(x) }' % (other, b)),
        ]
        g = self.group(b, members)
        self.varlines.append("\tv%d_e: %s = .B" % (b, ename))
        self.varlines.append("\tv%d_o: %s = 7" % (b, other))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_e))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_o))' % (b, g, b))
        if self.rng.chance(40):
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(.C))' % (b, g))

    def blk_string_family(self, b):
        members = [
            ("s", 'proc(x: string) -> int { fmt.println("B%dSTR"); return len(x) }' % b),
            ("c", 'proc(x: cstring) -> int { fmt.println("B%dCS"); return len(x) }' % b),
            ("y", 'proc(x: []u8) -> int { fmt.println("B%dBYTES"); return len(x) }' % b),
        ]
        g = self.group(b, members)
        self.varlines.append('\tv%d_s: string = "hello"' % b)
        self.varlines.append('\tv%d_c: cstring = "hey"' % b)
        self.varlines.append("\tv%d_y := []u8{97, 98, 99}" % b)
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s("hi"))' % (b, g))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_s))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_c))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_y))' % (b, g, b))

    def blk_ptr_value(self, b):
        members = [
            ("v", 'proc(x: int) -> int { fmt.println("B%dVAL"); return x }' % b),
            ("p", 'proc(x: ^int) -> int { fmt.println("B%dPTR"); return x^ }' % b),
            ("q", 'proc(x: ^^int) -> int { fmt.println("B%dPPTR"); return x^^ }' % b),
        ]
        g = self.group(b, members)
        self.varlines.append("\tv%d_x: int = 5" % b)
        self.varlines.append("\tv%d_p := &v%d_x" % (b, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_x))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_p))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(&v%d_p))' % (b, g, b))

    def blk_nil(self, b):
        # Deterministic nil winners (probed): pointer-family beats string;
        # cstring ties the pointer family and beats string.
        shapes = [
            ("^int", "string"),
            ("[]int", "string"),
            ("cstring", "string"),
            ("rawptr", "string"),
            ("any", "string"),
            ("map[string]int", "string"),
            ("proc(int) -> int", "string"),
            ("^int", "int"),
            ("union {int, string}", "int"),
        ]
        ta, tb = self.rng.choice(shapes)

        def body(tag, t):
            return 'proc(x: %s) -> int { fmt.println("B%d%s"); return 1 }' % (t, b, tag)

        g = self.group(b, [("a", body("NILA", ta)), ("b", body("NILB", tb))])
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(nil))' % (b, g))

    def blk_arrays(self, b):
        sub = self.rng.range(3)
        if sub == 0:
            members = [
                ("a2", 'proc(x: [2]int) -> int { fmt.println("B%dA2"); return x[0] + x[1] }' % b),
                ("a3", 'proc(x: [3]int) -> int { fmt.println("B%dA3"); return x[0] + x[1] + x[2] }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_a: [2]int = {1, 2}" % b)
            self.varlines.append("\tv%d_b: [3]int = {1, 2, 3}" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_a))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_b))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s({4, 5}))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s({4, 5, 6}))' % (b, g))
        elif sub == 1:
            members = [
                ("ai", 'proc(x: [2]int) -> int { fmt.println("B%dAI"); return x[0] }' % b),
                ("af", 'proc(x: [2]f64) -> int { fmt.println("B%dAF"); return int(x[0]) }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_i: [2]int = {3, 4}" % b)
            self.varlines.append("\tv%d_f: [2]f64 = {3.5, 4.5}" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_i))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_f))' % (b, g, b))
        else:
            self.add_decl("P%d :: [3]u8" % b)
            members = [
                ("p", 'proc(x: P%d) -> int { fmt.println("B%dPN"); return int(x[0]) }' % (b, b)),
                ("a", 'proc(x: [2]int) -> int { fmt.println("B%dA2"); return x[0] }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_p: P%d = {5, 6, 7}" % (b, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_p))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s({1, 2, 3}))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s({1, 2}))' % (b, g))

    def blk_structs(self, b):
        sub = self.rng.range(2)
        if sub == 0:
            self.add_decl("S%dA :: struct { x: int }" % b)
            self.add_decl("S%dB :: struct { x: int }" % b)
            members = [
                ("a", 'proc(s: S%dA) -> int { fmt.println("B%dSA"); return s.x }' % (b, b)),
                ("c", 'proc(s: S%dB) -> int { fmt.println("B%dSB"); return s.x }' % (b, b)),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_a := S%dA{3}" % (b, b))
            self.varlines.append("\tv%d_c := S%dB{4}" % (b, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_a))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_c))' % (b, g, b))
        else:
            self.add_decl("S%dA :: struct { x: int, y: int }" % b)
            self.add_decl("S%dB :: struct { x: int, z: f64 }" % b)
            members = [
                ("a", 'proc(s: S%dA) -> int { fmt.println("B%dSA"); return s.x + s.y }' % (b, b)),
                ("c", 'proc(s: S%dB) -> int { fmt.println("B%dSB"); return s.x + int(s.z) }' % (b, b)),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s({x = 1, y = 2}))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s({x = 1, z = 2.5}))' % (b, g))

    def blk_proc_arg(self, b):
        self.add_decl('p%d_a :: proc(x: int) -> int { return x + 1 }' % b)
        self.add_decl('p%d_b :: proc(x: string) -> int { return len(x) }' % b)
        members = [
            ("a", 'proc(g: proc(int) -> int) -> int { fmt.println("B%dPI"); return g(10) }' % b),
            ("c", 'proc(g: proc(string) -> int) -> int { fmt.println("B%dPS"); return g("hi") }' % b),
        ]
        g = self.group(b, members)
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(p%d_a))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(p%d_b))' % (b, g, b))

    def blk_variadic(self, b):
        sub = self.rng.range(3)
        if sub == 0:
            members = [
                ("f", 'proc(x, y: int) -> int { fmt.println("B%dFIX"); return x + y }' % b),
                ("v", 'proc(xs: ..int) -> int { fmt.println("B%dVAR"); s := 0; for e in xs { s += e }; return s }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1, 2))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1, 2, 3))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s())' % (b, g))
        elif sub == 1:
            members = [
                ("e", 'proc(x: int) -> int { fmt.println("B%dEXACT"); return x }' % b),
                ("v", 'proc(x: int, r: ..int) -> int { fmt.println("B%dVAR"); return x + len(r) }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(4))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(4, 5, 6))' % (b, g))
        else:
            members = [
                ("i", 'proc(xs: ..int) -> int { fmt.println("B%dVI"); return len(xs) }' % b),
                ("f", 'proc(xs: ..f64) -> int { fmt.println("B%dVF"); return len(xs) }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1, 2))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1.5, 2.5))' % (b, g))

    def blk_defaults(self, b):
        sub = self.rng.range(2)
        if sub == 0:
            members = [
                ("e", 'proc(x: int) -> int { fmt.println("B%dEXACT"); return x }' % b),
                ("d", 'proc(x: int, y: int = 10) -> int { fmt.println("B%dDEF"); return x + y }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1, 2))' % (b, g))
        else:
            members = [
                ("o", 'proc(a: int = 1) -> int { fmt.println("B%dONE"); return a }' % b),
                ("t", 'proc(a: int = 2, b2: int = 3) -> int { fmt.println("B%dTWO"); return a + b2 }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s())' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(5))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(5, 6))' % (b, g))

    def blk_any_union(self, b):
        sub = self.rng.range(3)
        if sub == 0:
            members = [
                ("i", 'proc(x: int) -> int { fmt.println("B%dINT"); return x }' % b),
                ("a", 'proc(x: any) -> int { fmt.println("B%dANY"); return 99 }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_i: int = 5" % b)
            self.varlines.append('\tv%d_s: string = "hi"' % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_i))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_s))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(7))' % (b, g))
        elif sub == 1:
            self.add_decl("U%d :: union { int, string }" % b)
            members = [
                ("i", 'proc(x: int) -> int { fmt.println("B%dINT"); return x }' % b),
                ("u", 'proc(x: U%d) -> int { fmt.println("B%dUNI"); switch v in x { case int: return v; case string: return len(v) }; return 0 }' % (b, b)),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_i: int = 5" % b)
            self.varlines.append('\tv%d_u: U%d = "hello"' % (b, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_i))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_u))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(3))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s("hello"))' % (b, g))
        else:
            members = [
                ("a", 'proc(x: any) -> int { fmt.println("B%dANY"); return 1 }' % b),
                ("s", 'proc(x: string) -> int { fmt.println("B%dSTR"); return len(x) }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append('\tv%d_s: string = "hi"' % b)
            self.varlines.append("\tv%d_a: any = 5" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_s))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_a))' % (b, g, b))

    def blk_bool_rune(self, b):
        sub = self.rng.range(3)
        if sub == 0:
            members = [
                ("b", 'proc(x: bool) -> int { fmt.println("B%dBOOL"); return 1 }' % b),
                ("i", 'proc(x: int) -> int { fmt.println("B%dINT"); return x }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(true))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(5))' % (b, g))
            self.varlines.append("\tv%d_b := true" % b)
            self.varlines.append("\tv%d_i: int = 6" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_b))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_i))' % (b, g, b))
        elif sub == 1:
            members = [
                ("r", 'proc(x: rune) -> int { fmt.println("B%dRUNE"); return int(x) }' % b),
                ("i", 'proc(x: int) -> int { fmt.println("B%dINT"); return x }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_r: rune = 'a'" % b)
            self.varlines.append("\tv%d_i: int = 5" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_r))' % (b, g, b))
            self.calls.append("\tfmt.printf(\"B%d %%d\\n\", %s('b'))" % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_i))' % (b, g, b))
        else:
            members = [
                ("b", 'proc(x: bool) -> int { fmt.println("B%dBOOL"); return 1 }' % b),
                ("t", 'proc(x: b32) -> int { fmt.println("B%dB32"); return 2 }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_b := true" % b)
            self.varlines.append("\tv%d_t: b32 = true" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(true))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_b))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_t))' % (b, g, b))

    def blk_slice_dynamic(self, b):
        members = [
            ("s", 'proc(x: []int) -> int { fmt.println("B%dSLICE"); return len(x) }' % b),
            ("d", 'proc(x: [dynamic]int) -> int { fmt.println("B%dDYN"); return len(x) }' % b),
        ]
        g = self.group(b, members)
        self.varlines.append("\tv%d_s := []int{1, 2}" % b)
        self.varlines.append("\tv%d_d := make([dynamic]int, 0, 4)" % b)
        self.varlines.append("\tappend(&v%d_d, 1, 2, 3)" % b)
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_s))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_d))' % (b, g, b))
        self.calls.append("\tdelete(v%d_d)" % b)

    def blk_matrix(self, b):
        members = [
            ("a", 'proc(x: matrix[2, 2]f64) -> int { fmt.println("B%dM22"); return 2 }' % b),
            ("c", 'proc(x: matrix[3, 3]f64) -> int { fmt.println("B%dM33"); return 3 }' % b),
        ]
        g = self.group(b, members)
        self.varlines.append("\tv%d_a: matrix[2, 2]f64" % b)
        self.varlines.append("\tv%d_c: matrix[3, 3]f64 = 1" % b)
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_a))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_c))' % (b, g, b))

    def blk_multiarg(self, b):
        sub = self.rng.range(2)
        if sub == 0:
            members = [
                ("a", 'proc(x: i32, y: f64) -> int { fmt.println("B%dIF"); return int(x) }' % b),
                ("c", 'proc(x: f64, y: i32) -> int { fmt.println("B%dFI"); return int(y) }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append("\tv%d_i: i32 = 1" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_i, 2.5))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1.5, v%d_i))' % (b, g, b))
        else:
            members = [
                ("a", 'proc(x: int, y: string) -> int { fmt.println("B%dIS"); return x }' % b),
                ("c", 'proc(x: string, y: int) -> int { fmt.println("B%dSI"); return y }' % b),
            ]
            g = self.group(b, members)
            self.varlines.append('\tv%d_s: string = "x"' % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1, v%d_s))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_s, 2))' % (b, g, b))

    def blk_named_args(self, b):
        members = [
            ("a", 'proc(alpha: int) -> int { fmt.println("B%dALPHA"); return alpha }' % b),
            ("c", 'proc(beta: string) -> int { fmt.println("B%dBETA"); return len(beta) }' % b),
        ]
        g = self.group(b, members)
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(alpha = 3))' % (b, g))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(beta = "hello"))' % (b, g))

    def blk_using(self, b):
        self.add_decl("In%d :: struct { v: int }" % b)
        self.add_decl("Out%d :: struct { using inner: In%d, w: int }" % (b, b))
        members = [
            ("i", 'proc(x: int) -> int { fmt.println("B%dINT"); return x }' % b),
            ("o", 'proc(x: Out%d) -> int { fmt.println("B%dOUT"); return x.v }' % (b, b)),
        ]
        g = self.group(b, members)
        self.varlines.append("\tv%d_o := Out%d{{5}, 1}" % (b, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_o))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(9))' % (b, g))

    def blk_bitset(self, b):
        self.add_decl("BS%d :: bit_set[enum {A, B, C}]" % b)
        members = [
            ("b", 'proc(x: BS%d) -> int { fmt.println("B%dBS"); return 1 }' % (b, b)),
            ("i", 'proc(x: int) -> int { fmt.println("B%dINT"); return x }' % b),
        ]
        g = self.group(b, members)
        self.varlines.append("\tv%d_b: BS%d = {.A, .C}" % (b, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_b))' % (b, g, b))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s({.A}))' % (b, g))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(3))' % (b, g))

    def blk_empty_literal(self, b):
        # Bare {} with exactly one arity-viable candidate: deterministic.
        self.add_decl("S%d :: struct { x: int }" % b)
        members = [
            ("s", 'proc(s: S%d) -> int { fmt.println("B%dS"); return s.x }' % (b, b)),
            ("t", 'proc(s: int, extra: int) -> int { fmt.println("B%dTWO"); return s + extra }' % b),
        ]
        g = self.group(b, members)
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s({}))' % (b, g))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(1, 2))' % (b, g))

    def blk_poly_scalar(self, b):
        pname = "b%d_tag" % b
        if self.rng.chance(50):
            self.add_decl('%s :: proc($T: typeid, x: T) -> int {' % pname)
            self.add_decl('\tswitch typeid_of(T) {')
            self.add_decl('\tcase typeid_of(int): fmt.println("B%dTINT"); return 1' % b)
            self.add_decl('\tcase typeid_of(f64): fmt.println("B%dTF64"); return 2' % b)
            self.add_decl('\tcase typeid_of(string): fmt.println("B%dTSTR"); return 3' % b)
            self.add_decl('\tcase: fmt.println("B%dTOTHER"); return 4' % b)
            self.add_decl('\t}')
            self.add_decl('}')
        else:
            self.add_decl('%s :: proc($T: typeid, x: T) -> int {' % pname)
            self.add_decl('\twhen T == int { fmt.println("B%dTINT"); return int(x) }' % b)
            self.add_decl('\telse when T == f64 { fmt.println("B%dTF64"); return int(x) }' % b)
            self.add_decl('\telse when T == string { fmt.println("B%dTSTR"); return len(x) }' % b)
            self.add_decl('\telse { fmt.println("B%dTOTHER"); return 4 }' % b)
            self.add_decl('}')
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(int, 5))' % (b, pname))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(f64, 2.5))' % (b, pname))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(string, "hi"))' % (b, pname))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(i32, i32(3)))' % (b, pname))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s(u8, u8(9)))' % (b, pname))

    def blk_poly_array_slice(self, b):
        sub = self.rng.range(3)
        if sub == 0:
            self.add_decl('b%d_sum :: proc(a: [$N]$T) -> int { fmt.println("B%dSUM"); s := 0; for v in a { s += int(v) }; return s * int(N) }' % (b, b))
            self.add_decl("P%d :: [4]u8" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_sum([3]int{1, 2, 3}))' % (b, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_sum([2]f64{1.5, 2.5}))' % (b, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_sum(P%d{1, 2, 3, 4}))' % (b, b, b))
        elif sub == 1:
            self.add_decl('b%d_len :: proc(a: []$T) -> int { fmt.println("B%dSL"); return len(a) }' % (b, b))
            self.varlines.append("\tv%d_s := []string{\"a\", \"bb\"}" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_len([]int{1, 2}))' % (b, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_len(v%d_s))' % (b, b, b))
        else:
            self.add_decl('b%d_mp :: proc(m: map[$K]$V) -> int { fmt.println("B%dMP"); return len(m) }' % (b, b))
            self.varlines.append('\tv%d_m := make(map[string]int)' % b)
            self.varlines.append('\tv%d_m["a"] = 1' % b)
            self.varlines.append("\tv%d_n := make(map[int]string)" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_mp(v%d_m))' % (b, b, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_mp(v%d_n))' % (b, b, b))
            self.calls.append("\tdelete(v%d_m); delete(v%d_n)" % (b, b))

    def blk_poly_group(self, b):
        sub = self.rng.range(4)
        if sub == 0:
            members = [
                ("i", 'proc(x: int) -> int { fmt.println("B%dPLAIN"); return x }' % b),
                ("gen", 'proc(x: $T) -> int { fmt.println("B%dGEN"); return 42 }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(5))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s("hi"))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(2.5))' % (b, g))
        elif sub == 1:
            members = [
                ("r", 'proc(x: int) -> int { fmt.println("B%dPLAIN"); return 1 }' % b),
                ("c", 'proc($x: int) -> int { fmt.println("B%dCONST"); return 2 }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(3))' % (b, g))
            self.varlines.append("\tv%d_v := 3" % b)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(v%d_v))' % (b, g, b))
        elif sub == 2:
            members = [
                ("t", 'proc($T: typeid) -> int { fmt.println("B%dTYPE"); return 1 }' % b),
                ("v", 'proc(x: $T) -> int { fmt.println("B%dVAL"); return 2 }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(int))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(7))' % (b, g))
        else:
            members = [
                ("p", 'proc(a: [$N]$T) -> int { fmt.println("B%dPOLYARR"); s := 0; for v in a { s += int(v) }; return s }' % b),
                ("f", 'proc(a: [3]int) -> int { fmt.println("B%dFIX3"); return 100 }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s([3]int{1, 2, 3}))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s([2]int{1, 2}))' % (b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s([2]f64{1, 2}))' % (b, g))

    def blk_poly_constraint(self, b):
        members = [
            ("s", 'proc($T: typeid/[]$E) -> int { fmt.println("B%dSLICEM"); return 1 }' % b),
            ("d", 'proc($T: typeid/[dynamic]$E) -> int { fmt.println("B%dDYNM"); return 2 }' % b),
        ]
        g = self.group(b, members)
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s([]int))' % (b, g))
        self.calls.append('\tfmt.printf("B%d %%d\\n", %s([dynamic]int))' % (b, g))

    def blk_nested_generic(self, b):
        sub = self.rng.range(2)
        if sub == 0:
            members = [
                ("a", 'proc(x: int) -> int { fmt.println("B%dIA"); return x + 1 }' % b),
                ("c", 'proc(x: string) -> int { fmt.println("B%dIB"); return len(x) }' % b),
            ]
            g = self.group(b, members)
            self.add_decl('b%d_outer :: proc($T: typeid, x: T) -> int { fmt.println("B%dOUTER"); return %s(x) }' % (b, b, g))
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_outer(int, 10))' % (b, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", b%d_outer(string, "hello"))' % (b, b))
        else:
            self.add_decl('b%d_id :: proc(x: $T) -> T { fmt.println("B%dID"); return x }' % (b, b))
            members = [
                ("a", 'proc(x: int, g: proc(int) -> int) -> int { fmt.println("B%dAPPLY"); return g(x) }' % b),
                ("c", 'proc(x: int, g: proc(int, int) -> string) -> int { fmt.println("B%dNOPE"); return 2 }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(41, b%d_id))' % (b, g, b))

    def blk_spread_multi(self, b):
        sub = self.rng.range(2)
        if sub == 0:
            self.varlines.append("\tv%d_xs := []int{1, 2, 3}" % b)
            members = [
                ("f", 'proc(x, y: int) -> int { fmt.println("B%dFIX"); return x + y }' % b),
                ("v", 'proc(xs: ..int) -> int { fmt.println("B%dVAR"); s := 0; for e in xs { s += e }; return s }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(..v%d_xs))' % (b, g, b))
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(4, 5))' % (b, g))
        else:
            self.add_decl('b%d_pair :: proc() -> (int, int) { return 3, 4 }' % b)
            members = [
                ("i", 'proc(x, y: int) -> int { fmt.println("B%dII"); return x + y }' % b),
                ("s", 'proc(x, y: string) -> int { fmt.println("B%dSS"); return len(x) + len(y) }' % b),
            ]
            g = self.group(b, members)
            self.calls.append('\tfmt.printf("B%d %%d\\n", %s(b%d_pair()))' % (b, g, b))

    ACCEPT_FAMILIES = [
        "argc", "widths_typed", "untyped_int", "untyped_float", "float_typed",
        "distinct_typed", "distinct_untyped", "enum", "string_family",
        "ptr_value", "nil", "arrays", "structs", "proc_arg", "variadic",
        "defaults", "any_union", "bool_rune", "slice_dynamic", "matrix",
        "multiarg", "named_args", "using", "bitset", "empty_literal",
        "poly_scalar", "poly_array_slice", "poly_group", "poly_constraint",
        "nested_generic", "spread_multi",
    ]

    def gen_block(self, b):
        fam = self.rng.choice(self.ACCEPT_FAMILIES)
        getattr(self, "blk_" + fam)(b)

    def gen(self):
        n = 9 + self.rng.range(4)
        for b in range(n):
            self.gen_block(b)
        lines = ["#+feature dynamic-literals", "package main", "", 'import "core:fmt"', ""]
        lines += self.decls
        lines.append("")
        lines.append("main :: proc() {")
        lines += self.varlines
        lines += self.calls
        lines.append("}")
        return "\n".join(lines) + "\n"


def gen_program(seed):
    return Gen(seed).gen()


# -- reject battery -----------------------------------------------------------

def gen_reject_program(seed):
    rng = Rng(seed ^ 0x5EED5EED)
    b = 0
    decls = []
    call = ""

    def cand(name, sig):
        decls.append('%s :: proc(x: %s) -> int { fmt.println("CAND"); return 1 }' % (name, sig))

    def grp(names, call_expr):
        decls.append("f :: proc{%s}" % ", ".join(names))
        return "fmt.println(%s)" % call_expr

    fam = rng.range(24)
    if fam == 0:
        cand("fa", "i32"); cand("fb", "u32")
        call = grp(["fa", "fb"], "f(1)")
    elif fam == 1:
        cand("fa", "i8"); cand("fb", "i64")
        call = grp(["fa", "fb"], "f(1)")
    elif fam == 2:
        cand("fa", "f16"); cand("fb", "f32")
        call = grp(["fa", "fb"], "f(1.5)")
    elif fam == 3:
        cand("fa", "f32"); cand("fb", "f64")
        call = grp(["fa", "fb"], "f(1)")
    elif fam == 4:
        cand("fa", "^int"); cand("fb", "^string")
        call = grp(["fa", "fb"], "f(nil)")
    elif fam == 5:
        cand("fa", "[]int"); cand("fb", "^int")
        call = grp(["fa", "fb"], "f(nil)")
    elif fam == 6:
        cand("fa", "cstring"); cand("fb", "^int")
        call = grp(["fa", "fb"], "f(nil)")
    elif fam == 7:
        cand("fa", "any"); cand("fb", "^int")
        call = grp(["fa", "fb"], "f(nil)")
    elif fam == 8:
        decls.append("fa :: proc(x: i32) -> int { return 1 }")
        decls.append("fb :: proc(x: u32) -> int { return 2 }")
        decls.append("f :: proc{fa, fb}")
        decls.append("main :: proc() { v: i64 = 5; fmt.println(f(v)) }")
        return "\n".join(['package main', 'import "core:fmt"', ""] + decls) + "\n"
    elif fam == 9:
        cand("fa", "int"); cand("fb", "string")
        call = grp(["fa", "fb"], "f(true)")
    elif fam == 10:
        decls.append("S1 :: struct { x: int }")
        decls.append("S2 :: struct { x: int }")
        cand("fa", "S1"); cand("fb", "S2")
        call = grp(["fa", "fb"], "f({3})")
    elif fam == 11:
        decls.append("E1 :: enum {A, B}")
        decls.append("E2 :: enum {A, B}")
        cand("fa", "E1"); cand("fb", "E2")
        call = grp(["fa", "fb"], "f(.A)")
    elif fam == 12:
        cand("fa", "[2]int"); cand("fb", "[2]f64")
        call = grp(["fa", "fb"], "f({1, 2})")
    elif fam == 13:
        cand("fa", "[]int"); cand("fb", "[]f64")
        call = grp(["fa", "fb"], "f({1, 2})")
    elif fam == 14:
        decls.append("fa :: proc(x: int) -> int { return x }")
        decls.append("fb :: proc(x: int) -> string { return \"s\" }")
        decls.append("f :: proc{fa, fb}")
        call = "fmt.println(f(1))"
    elif fam == 15:
        decls.append("fa :: proc(x: int) -> int { return 1 }")
        decls.append("fb :: proc(x: int) -> int { return 2 }")
        decls.append("f :: proc{fa, fb}")
        call = "fmt.println(f(1))"
    elif fam == 16:
        decls.append("MyInt :: distinct int")
        cand("fa", "MyInt"); cand("fb", "int")
        call = grp(["fa", "fb"], "f(5)")
    elif fam == 17:
        decls.append("MyF :: distinct f64")
        cand("fa", "MyF"); cand("fb", "f64")
        call = grp(["fa", "fb"], "f(1.5)")
    elif fam == 18:
        decls.append("MyStr :: distinct string")
        cand("fa", "MyStr"); cand("fb", "string")
        call = grp(["fa", "fb"], 'f("hi")')
    elif fam == 19:
        decls.append("S :: struct { x: int }")
        cand("fa", "S"); cand("fb", "[]int")
        call = grp(["fa", "fb"], "f({})")
    elif fam == 20:
        decls.append("fa :: proc(x: int, y: f64) -> int { return x }")
        decls.append("fb :: proc(x: f64, y: int) -> int { return y }")
        decls.append("f :: proc{fa, fb}")
        call = "fmt.println(f(1, 2))"
    elif fam == 21:
        decls.append("fa :: proc(x: u8) -> int { return int(x) }")
        call = "fmt.println(fa(300))"
    elif fam == 22:
        decls.append("E :: enum {A, B, C}")
        decls.append("fa :: proc(x: E) -> int { return int(x) }")
        call = "fmt.println(fa(2))"
    else:
        decls.append("fa :: proc(x: int, y: int) -> int { return x + y }")
        decls.append("fb :: proc(x: int, y: int = 0) -> int { return x + y }")
        decls.append("f :: proc{fa, fb}")
        call = "fmt.println(f(1))"
    decls.append("main :: proc() { %s }" % call)
    return "\n".join(['package main', 'import "core:fmt"', ""] + decls) + "\n"


# -- differential harness -----------------------------------------------------

def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return (p.returncode, p.stdout.decode("utf-8", "replace"),
                p.stderr.decode("utf-8", "replace"))
    except subprocess.TimeoutExpired:
        return ("timeout", "", "")


def build_and_run(compile_cmd, out, env, build_timeout, run_timeout):
    code, stdout, stderr = run_cmd(compile_cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def make_env(opts):
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    return env


def compilers(opts, workdir, tag):
    env = make_env(opts)
    jobs = []
    for backend in ("direct", "ssa"):
        out = os.path.join(workdir, "%s_%s" % (tag, backend))
        src = os.path.join(workdir, "%s.odin" % tag)
        cmd = [opts.odinc, "build", src, "-o", out, "-no-cache"]
        if backend != "direct":
            cmd.append("-backend:" + backend)
        jobs.append((backend, cmd, out))
    if opts.oracle:
        out = os.path.join(workdir, "%s_oracle" % tag)
        src = os.path.join(workdir, "%s.odin" % tag)
        cmd = [opts.oracle, "build", src, "-file", "-out:" + out]
        jobs.append(("oracle", cmd, out))
    return env, jobs


def agree(a, b):
    if a[0] != b[0]:
        return False
    return a[0] != 0 or a[1] == b[1]


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def describe(a, b):
    if a[0] != b[0]:
        return "exit codes %r vs %r (stderr %r / %r)" % (
            a[0], b[0], a[2][-300:], b[2][-300:])
    d = first_diff_lines(a[1], b[1])
    if d:
        return "first stdout diff at line %d:\n    A: %s\n    B: %s" % d
    return "stderr differs %r vs %r" % (a[2][-300:], b[2][-300:])


def one_accept(seed, opts, workdir):
    tag = "seed_%d" % seed
    with open(os.path.join(workdir, tag + ".odin"), "w") as f:
        f.write(gen_program(seed))
    env, jobs = compilers(opts, workdir, tag)
    res = {}
    for name, cmd, out in jobs:
        res[name] = build_and_run(cmd, out, env, opts.build_timeout, opts.run_timeout)
    return (seed, res)


def one_reject(seed, opts, workdir):
    tag = "rseed_%d" % seed
    with open(os.path.join(workdir, tag + ".odin"), "w") as f:
        f.write(gen_reject_program(seed))
    env, jobs = compilers(opts, workdir, tag)
    res = {}
    for name, cmd, out in jobs:
        # accept/reject only: a check is enough, no run
        code, stdout, stderr = run_cmd(cmd + (["-no-run"] if False else []), opts.build_timeout, env) if False else (None, None, None)
        # build attempt: success means accepted; the binary is never run
        r = build_and_run(cmd, out, env, opts.build_timeout, opts.run_timeout)
        res[name] = ("accept" if r[0] != "build-fail" else "reject", r[1], r[2])
    return (seed, res)


def sweep(opts, reject=False):
    keep = opts.keep or tempfile.mkdtemp(prefix="overload_diff_",
                                         dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    invalid = 0
    fn = one_reject if reject else one_accept
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(fn, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, res = fut.result()
            done += 1
            d, s = res["direct"], res["ssa"]
            o = res.get("oracle")
            if not reject and d[0] == "build-fail" and s[0] == "build-fail" and (o is None or o[0] == "build-fail"):
                invalid += 1
                print("seed %d: INVALID (no compiler builds it): %r" % (seed, d[2][-400:]))
                continue
            problems = []
            if not agree(d, s):
                problems.append(("direct", d, "ssa", s))
            if o is not None:
                if not agree(d, o):
                    problems.append(("direct", d, "oracle", o))
                elif not agree(s, o):
                    problems.append(("ssa", s, "oracle", o))
            if reject:
                # oracle must reject; odinc must reject too
                if o is not None and o[0] != "reject":
                    invalid += 1
                    print("seed %d: INVALID (oracle accepts a reject shape)" % seed)
                    continue
                problems = [p for p in problems if p[1][0] == "accept" or p[3][0] != "reject"]
                # direct-vs-ssa accept mismatch also counts
                if d[0] != s[0]:
                    problems = [("direct", d, "ssa", s)]
                elif d[0] == "accept":
                    problems = [("direct", d, "oracle", o)] if o is not None else [("direct", d, "ssa", s)]
                else:
                    problems = []
            if not problems:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad += 1
            print("seed %d: DIVERGE" % seed)
            for na, a, nb, b_ in problems:
                print("  %s vs %s: %s" % (na, nb, describe(a, b_)))
            for name, out in res.items():
                with open(os.path.join(keep, "%sseed_%d.%s.out" % ("r" if reject else "", seed, name)), "w") as f:
                    f.write(out[1] if isinstance(out[1], str) else repr(out[1]))
            print("  program kept at %s" % os.path.join(
                keep, "%sseed_%d.odin" % ("r" if reject else "", seed)))
    kind = "reject" if reject else "accept"
    print("%d %s seeds run from %d: %d clean, %d diverged, %d invalid (work dir %s)" % (
        done, kind, opts.sweep, done - bad - invalid, bad, invalid, keep))
    return 1 if bad else 0


# -- minimization -------------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    workdir = tempfile.mkdtemp(prefix="overload_min_",
                               dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = make_env(opts)
    tag = "min"

    def results(src_text):
        path = os.path.join(workdir, tag + ".odin")
        with open(path, "w") as f:
            f.write(src_text)
        res = {}
        for backend in ("direct", "ssa"):
            out = os.path.join(workdir, "min_" + backend)
            cmd = [opts.odinc, "build", path, "-o", out, "-no-cache"]
            if backend != "direct":
                cmd.append("-backend:" + backend)
            res[backend] = build_and_run(cmd, out, env, opts.build_timeout,
                                         opts.run_timeout)
        if opts.oracle:
            out = os.path.join(workdir, "min_oracle")
            cmd = [opts.oracle, "build", path, "-file", "-out:" + out]
            res["oracle"] = build_and_run(cmd, out, env, opts.build_timeout,
                                          opts.run_timeout)
        return res

    def diverges(src_text):
        res = results(src_text)
        d, s = res["direct"], res["ssa"]
        o = res.get("oracle")
        if opts.reject:
            # divergence: odinc accepts (direct or ssa) while oracle rejects
            if d[0] == "build-fail" and s[0] == "build-fail":
                return False
            if o is not None and o[0] == "build-fail":
                return True
            return False
        if d[0] == "build-fail" or s[0] == "build-fail":
            return False
        if not agree(d, s):
            return True
        if o is not None and o[0] != "build-fail" and not agree(d, o):
            return True
        return False

    if not diverges(text):
        print("the program does not diverge: nothing to minimize")
        return 1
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
    ap.add_argument("--seed", type=int, help="print the accept program for this seed")
    ap.add_argument("--reject-seed", type=int, help="print the reject program for this seed")
    ap.add_argument("--out", help="write the generated program here instead of stdout")
    ap.add_argument("--sweep", type=int, help="first seed of an accept differential sweep")
    ap.add_argument("--reject-sweep", type=int, help="first seed of a reject differential sweep")
    ap.add_argument("--count", type=int, default=20, help="number of seeds to sweep (default 20)")
    ap.add_argument("--minimize", help="ddmin a diverging program file")
    ap.add_argument("--reject", action="store_true", help="minimize a reject-shaped divergence")
    ap.add_argument("--odinc", default=os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary used for the differential")
    ap.add_argument("--keep", help="directory for generated programs of a sweep")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--build-timeout", type=float, default=120)
    ap.add_argument("--run-timeout", type=float, default=30)
    ap.add_argument("--verbose", action="store_true")
    opts = ap.parse_args(argv)
    if opts.minimize:
        return minimize(opts)
    if opts.reject_sweep is not None:
        opts.sweep = opts.reject_sweep
        return sweep(opts, reject=True)
    if opts.sweep is not None:
        return sweep(opts, reject=False)
    if opts.reject_seed is not None:
        prog = gen_reject_program(opts.reject_seed)
    else:
        prog = gen_program(opts.seed if opts.seed is not None else 0)
    if opts.out:
        with open(opts.out, "w") as f:
            f.write(prog)
    else:
        sys.stdout.write(prog)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
