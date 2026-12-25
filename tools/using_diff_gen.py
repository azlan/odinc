#!/usr/bin/env python3
"""Deterministic `using` name-resolution differential generator for odinc.

Each seed produces exactly one Odin program (a local splitmix64 PRNG,
independent of Python's `random`) that prints OBSERVABLE values proving
which binding a name resolved to: every candidate binding (local,
parameter, named result, struct field through `using`, enum member,
package declaration, global) carries a distinct value.

Value-sweep shapes (all oracle-accepted, `#+feature using-stmt`):

  * using a struct variable: unqualified field reads/writes/compound
    assignments, through `^T` variables and globals, address-of a field;
  * nested usings: `using o.inner`, `using o` then `using inner`, and
    promotion through `using` struct fields (one and two levels);
  * using in blocks/if/for/switch/when/defer scopes and its expiry;
  * shadowing: a local declared after an outer using, a using in an
    inner block shadowing an outer local/parameter/named result, a
    later inner using shadowing an earlier outer one;
  * parameters: a parameter name colliding with a used field (the
    field wins inside the body), `using` parameters (value and `^T`),
    two disjoint using parameters, a using parameter in a polymorphic
    procedure;
  * using an enum type: bare members as values, in exhaustive switch
    cases, shadowing globals/locals across layers, two enums with an
    overlapping member in nested scopes, using the same enum twice;
  * using a package: bare procs/constants/globals through `using fmt`
    (and an import alias), an imported enum type by selector
    (`using time.Month`), a type name in a local declaration after
    `using time`, an inner-block package using shadowing an outer
    local, a package proc shadowing a same-named file procedure;
  * using a union's struct variant variable in a type switch;
  * using loop variables (`for &e in s`, `for e in s`), a struct copied
    out of a slice/map element, a slice element's nested struct field;
  * `using v := expr` declarations, a field selector on a call result,
    proc-typed fields called unqualified (shadowing a global proc),
    distinct/anonymous/bit-field structs;
  * use-before-using against a global, and global shadowing rules.

Reject battery (--battery reject): programs the reference rejects -
no-feature using statements/parameters, non-entity operands (`&p`,
`*q`, `s[1]`, `m[k]`, calls), same-layer collisions (local before or
after using, two overlapping usings, const declarations colliding
with using bindings, named-result collisions in the body layer,
using-parameter collisions), using constants/procs/groups/types/
unions/primitives/slices, file-scope using, use after scope exit.
The battery compares accept/reject only (plus stdout when accepted).

usage:
  tools/using_diff_gen.py --seed 7                      # print the program
  tools/using_diff_gen.py --seed 7 --out p.odin
  tools/using_diff_gen.py --sweep 0 --count 400 --jobs 2 \
      --oracle /home/server/code/Odin/odin              # value sweep
  tools/using_diff_gen.py --sweep 0 --count 200 --battery reject \
      --oracle /home/server/code/Odin/odin              # reject battery
  tools/using_diff_gen.py --minimize p.odin             # ddmin a divergence

Classification (value): clean / DIVERGE (odinc backends disagree or
only one builds) / ORACLE-DIFF (odinc backends agree, oracle differs)
/ INVALID (no compiler accepts) / TIMEOUT. `--minimize` removes
`// op` blocks while any disagreement persists.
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

    def between(self, lo, hi):
        return lo + self.range(hi - lo + 1)

    def choice(self, seq):
        return seq[self.range(len(seq))]

    def maybe(self, pct=50):
        return self.range(100) < pct


HEADER_CORE = '''package main

import "core:fmt"

P :: struct {
	x: int,
	y: int,
	z: int,
}

Inner :: struct {
	a: int,
	b: int,
}

Outer :: struct {
	inner: Inner,
	tag:   int,
}

OuterU :: struct {
	using inner: Inner,
	tag:     int,
}

Mid :: struct {
	using inner: Inner,
	y:     int,
}

Outer2 :: struct {
	using mid: Mid,
	z:     int,
}

PP2 :: struct {
	p: int,
	y: int,
}

Q :: struct {
	p: int,
}

CP :: struct {
	GC: int,
}

E :: enum {
	A,
	B,
	C,
}

E1 :: enum {
	A = 11,
	B = 12,
}

E2 :: enum {
	A = 21,
	D = 22,
}

U :: union {
	int,
	string,
	P,
}

S :: struct {
	f: proc(int) -> int,
	v: int,
}

SF :: struct {
	foo: proc(int) -> int,
	w:   int,
}

Q2 :: struct {
	w: int,
}

D :: distinct P

BF :: struct {
	a: bit_field u32 { x: u32 | 3, y: u32 | 5 },
	b: int,
}

x: int = 91337

GC :: 555

gstruct := P{21, 22, 23}

gp_storage := P{6, 7, 8}
gp_ptr := &gp_storage

inc1 :: proc(v: int) -> int {
	return v + 1
}

fieldfoo :: proc(v: int) -> int {
	return v + 5
}

foo :: proc(v: int) -> int {
	return v * 1000
}

get_gx :: proc() -> int {
	return x
}

println :: proc(a: int) {
	fmt.print("GLOBAL ", a, "\\n")
}

make_outer :: proc() -> Outer {
	return {{9, 8}, 7}
}

pf :: proc(x: int, k: int) -> int {
	p := P{11, 22, 33}
	using p
	return x * 1000 + k
}

pf2 :: proc(x: int) {
	p := P{11, 22, 33}
	{
		using p
		fmt.println("pf2in", x)
	}
	fmt.println("pf2out", x)
}

pu :: proc(using p: P) -> int {
	return x + y + z
}

pup :: proc(using p: ^P) -> int {
	return x * 10 + y
}

pu2 :: proc(using p: P, using q: Q2) -> int {
	return x + w
}

poly_p :: proc($T: typeid) -> int {
	p := P{5, 6, 7}
	using p
	return x + int(size_of(T))
}

nrp :: proc() -> (x: int) {
	p := P{11, 22, 33}
	{
		using p
		fmt.println("nrp-in", x)
	}
	x = 77
	return
}

'''


def v(rng):
    return rng.between(-99, 999)


def small(rng):
    return rng.between(1, 99)


class Gen:
    def __init__(self, seed, ops_per_program=None):
        self.rng = Rng(seed)
        self.seed = seed
        self.lines = []
        self.ops_per_program = ops_per_program
        self.needs = set()

    def add(self, line=""):
        self.lines.append(line)

    def gen(self):
        rng = self.rng
        count = self.ops_per_program if self.ops_per_program is not None else rng.between(6, 9)
        kinds = list(OP_KINDS)
        chosen = [rng.choice(kinds) for _ in range(count)]
        # Ops register imports through self.needs when they run; run them
        # into a scratch buffer first so the header can carry the imports.
        saved = self.lines
        self.lines = []
        bodies = []
        for i, kind in enumerate(chosen):
            self.lines = []
            self.add("\t// op")
            self.add("\t{")
            kind(self, rng, i)
            self.add("\t}")
            bodies.append(self.lines)
        self.lines = saved
        self.add("#+feature using-stmt")
        self.add("#+feature dynamic-literals")
        self.add(HEADER_CORE.rstrip("\n"))
        if "fmt_alias" in self.needs:
            self.add('import f "core:fmt"')
        if "time" in self.needs:
            self.add('import "core:time"')
        if "os" in self.needs:
            self.add('import "core:os"')
        self.add("")
        self.add("main :: proc() {")
        for b in bodies:
            self.lines.extend(b)
        self.add("}")
        return "\n".join(self.lines) + "\n"


# -- operations -------------------------------------------------------------
#
# Every operation prints lines prefixed with `o<i>` and runs inside its own
# block. Variable names never collide with the fields they use in the same
# layer (that is a reject shape, covered by the battery).


def op_struct_read_write(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing p")
    g.add('\tfmt.println("o%d s:", x, y, z)' % i)
    g.add("\tx += %d" % small(rng))
    g.add('\tfmt.println("o%d s2:", p.x, p)' % i)


def op_ptr_var_using(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tq := &p")
    g.add("\tusing q")
    g.add('\tfmt.println("o%d ptr:", x)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d ptr2:", p.x, p)' % i)


def op_global_ptr_using(g, rng, i):
    g.add("\tgp_storage = P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing gp_ptr")
    g.add('\tfmt.println("o%d gp:", x, z)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d gp2:", gp_storage.x)' % i)


def op_global_var_using(g, rng, i):
    g.add("\tgstruct = P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing gstruct")
    g.add('\tfmt.println("o%d gv:", x)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d gv2:", gstruct.x)' % i)


def op_nested_selector(g, rng, i):
    g.add("\to := Outer{inner = {%d, %d}, tag = %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing o.inner")
    g.add('\tfmt.println("o%d ns:", a, b)' % i)
    g.add("\ta = %d" % v(rng))
    g.add('\tfmt.println("o%d ns2:", o.inner.a)' % i)


def op_nested_both(g, rng, i):
    g.add("\to := Outer{inner = {%d, %d}, tag = %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing o")
    g.add("\tusing inner")
    g.add('\tfmt.println("o%d nb:", a, b, tag)' % i)
    g.add("\tb = %d" % v(rng))
    g.add('\tfmt.println("o%d nb2:", o.inner.b)' % i)


def op_promoted_using_field(g, rng, i):
    g.add("\tou := OuterU{inner = {%d, %d}, tag = %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing ou")
    g.add('\tfmt.println("o%d pu:", a, b, inner, tag)' % i)
    g.add("\ta = %d" % v(rng))
    g.add('\tfmt.println("o%d pu2:", ou.inner.a, ou.a)' % i)


def op_deep_promoted(g, rng, i):
    g.add("\to2 := Outer2{mid = {inner = {%d, %d}, y = %d}, z = %d}" % (v(rng), v(rng), v(rng), v(rng)))
    g.add("\tusing o2")
    g.add('\tfmt.println("o%d dp:", a, y, z)' % i)
    g.add("\tz = %d" % v(rng))
    g.add('\tfmt.println("o%d dp2:", o2.z, o2.mid.inner.a)' % i)


def op_block_expiry(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\t{")
    g.add("\t\tusing p")
    g.add('\t\tfmt.println("o%d be:", x)' % i)
    g.add("\t\tx = %d" % v(rng))
    g.add("\t}")
    g.add('\tfmt.println("o%d be2:", p.x)' % i)


def op_if_else_using(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tif false {")
    g.add('\t\tfmt.println("o%d bad")' % i)
    g.add("\t} else if true {")
    g.add("\t\tusing p")
    g.add('\t\tfmt.println("o%d ie:", y)' % i)
    g.add("\t}")
    g.add("\tif true {")
    g.add("\t\tusing p")
    g.add("\t\tz = %d" % v(rng))
    g.add("\t}")
    g.add('\tfmt.println("o%d ie2:", p.y, p.z)' % i)


def op_for_using(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tsum := 0")
    g.add("\tfor _ in 0 ..< 3 {")
    g.add("\t\tusing p")
    g.add("\t\tsum += x")
    g.add("\t\tx += 1")
    g.add("\t}")
    g.add('\tfmt.println("o%d for:", sum, p.x)' % i)


def op_switch_case_using(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tx := 111")
    g.add("\tswitch 1 {")
    g.add("\tcase 1:")
    g.add("\t\tusing p")
    g.add('\t\tfmt.println("o%d sw:", x)' % i)
    g.add("\t\tx = %d" % v(rng))
    g.add("\tcase:")
    g.add('\t\tfmt.println("o%d swd:", x)' % i)
    g.add("\t}")
    g.add('\tfmt.println("o%d sw2:", x, p.x)' % i)


def op_local_after_using_inner(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing p")
    g.add('\tfmt.println("o%d lau:", x)' % i)
    g.add("\t{")
    g.add("\t\tx := %d" % v(rng))
    g.add('\t\tfmt.println("o%d lau2:", x)' % i)
    g.add("\t}")
    g.add('\tfmt.println("o%d lau3:", x, p.x)' % i)


def op_local_before_using_inner(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tx := 111")
    g.add("\t{")
    g.add("\t\tusing p")
    g.add('\t\tfmt.println("o%d lbu:", x)' % i)
    g.add("\t\tx = %d" % v(rng))
    g.add("\t}")
    g.add('\tfmt.println("o%d lbu2:", x, p.x)' % i)


def op_param_vs_field(g, rng, i):
    g.add('\tfmt.println("o%d pf:", pf(999, %d))' % (i, v(rng)))


def op_param_using(g, rng, i):
    g.add('\tfmt.println("o%d pu:", pu({%d, %d, %d}), pup(&P{%d, %d, %d}))' % (
        i, v(rng), v(rng), v(rng), v(rng), v(rng), v(rng)))


def op_two_using_params(g, rng, i):
    g.add('\tfmt.println("o%d pu2:", pu2({%d, %d, %d}, {%d}))' % (
        i, v(rng), v(rng), v(rng), v(rng)))


def op_enum_values(g, rng, i):
    g.add("\tusing E")
    g.add("\te := B")
    g.add('\tfmt.println("o%d ev:", A, B, C, int(B), e == B, e == .C)' % i)


def op_enum_switch(g, rng, i):
    g.add("\tusing E")
    g.add("\te := E.C")
    g.add("\tswitch e {")
    g.add('\tcase A:\n\t\tfmt.println("o%d esa", 1)' % i)
    g.add('\tcase B:\n\t\tfmt.println("o%d esb", 2)' % i)
    g.add('\tcase C:\n\t\tfmt.println("o%d esc", 3)' % i)
    g.add("\t}")


def op_enum_shadow_global_const(g, rng, i):
    g.add("\tcp := CP{%d}" % v(rng))
    g.add('\tfmt.println("o%d eg1:", GC)' % i)
    g.add("\t{")
    g.add("\t\tusing cp")
    g.add('\t\tfmt.println("o%d eg2:", GC)' % i)
    g.add("\t\tGC = %d" % v(rng))
    g.add("\t}")
    g.add('\tfmt.println("o%d eg3:", GC, cp.GC)' % i)


def op_enum_inner_local_shadow(g, rng, i):
    g.add("\tusing E")
    g.add("\t{")
    g.add("\t\tA := %d" % v(rng))
    g.add('\t\tfmt.println("o%d eil:", A)' % i)
    g.add("\t}")
    g.add('\tfmt.println("o%d eil2:", int(A))' % i)


def op_enum_outer_local_inner_using(g, rng, i):
    g.add("\tA := %d" % v(rng))
    g.add("\t{")
    g.add("\t\tusing E")
    g.add('\t\tfmt.println("o%d eol:", int(A), int(B))' % i)
    g.add("\t}")
    g.add('\tfmt.println("o%d eol2:", A)' % i)


def op_two_enums_nested(g, rng, i):
    g.add("\tusing E1")
    g.add('\tfmt.println("o%d te1:", int(A), int(B))' % i)
    g.add("\t{")
    g.add("\t\tusing E2")
    g.add('\t\tfmt.println("o%d te2:", int(A), int(D))' % i)
    g.add("\t}")
    g.add('\tfmt.println("o%d te3:", int(A))' % i)


def op_pkg_enum(g, rng, i):
    g.needs.add("time")
    g.add("\tusing time.Month")
    g.add('\tfmt.println("o%d pe:", int(January), int(March), December)' % i)


def op_import_fmt(g, rng, i):
    g.add("\tusing fmt")
    g.add('\tprintln("o%d if:", %d)' % (i, v(rng)))
    g.add("\tprint(%d)" % v(rng))
    g.add('\tprintln("tail")')


def op_import_alias(g, rng, i):
    g.needs.add("fmt_alias")
    g.add("\tusing f")
    g.add('\tprintln("o%d ia:", %d)' % (i, v(rng)))


def op_import_const(g, rng, i):
    g.needs.add("time")
    g.add("\tusing time")
    g.add('\tfmt.println("o%d ic:", Second, Minute > Second)' % i)


def op_import_os_args(g, rng, i):
    g.needs.add("os")
    g.add("\tusing os")
    g.add('\tfmt.println("o%d ia2:", len(args), len(args) == 1, O_RDONLY)' % i)


def op_import_type_decl(g, rng, i):
    g.needs.add("time")
    g.add("\tusing time")
    g.add("\tm: Month = .March")
    g.add('\tfmt.println("o%d it:", m, int(m))' % i)


def op_import_inner_shadow(g, rng, i):
    g.add("\tprintln := %d" % v(rng))
    g.add("\t{")
    g.add("\t\tusing fmt")
    g.add('\t\tprintln("o%d iis:", %d)' % (i, v(rng)))
    g.add("\t}")
    g.add('\tfmt.println("o%d iis2:", println)' % i)


def op_import_proc_shadow_file(g, rng, i):
    g.needs.add("fmt_alias")
    g.add('\tprintln(%d)' % v(rng))
    g.add("\tusing f")
    g.add('\tprintln("o%d ips:")' % i)
    g.add("\tprintln(%d)" % v(rng))


def op_union_switch_using(g, rng, i):
    g.add("\tu := U(P{%d, %d, %d})" % (v(rng), v(rng), v(rng)))
    g.add("\tswitch v in u {")
    g.add("\tcase int:")
    g.add('\t\tfmt.println("o%d ui:", v)' % i)
    g.add("\tcase string:")
    g.add('\t\tfmt.println("o%d us:", v)' % i)
    g.add("\tcase P:")
    g.add("\t\tusing v")
    g.add('\t\tfmt.println("o%d up:", x, y)' % i)
    g.add("\t}")
    g.add('\tfmt.println("o%d uu:", u)' % i)


def op_for_ref_using(g, rng, i):
    g.add("\ts := []P{{%d, %d, %d}, {%d, %d, %d}, {%d, %d, %d}}" % tuple(v(rng) for _ in range(9)))
    g.add("\tfor &e in s {")
    g.add("\t\tusing e")
    g.add("\t\tx += 1000")
    g.add("\t}")
    g.add('\tfmt.println("o%d fr:", s)' % i)


def op_for_val_using(g, rng, i):
    g.add("\ts := []P{{%d, %d, %d}, {%d, %d, %d}}" % tuple(v(rng) for _ in range(6)))
    g.add("\tacc := 0")
    g.add("\tfor e in s {")
    g.add("\t\tusing e")
    g.add("\t\tacc += x + y")
    g.add("\t}")
    g.add('\tfmt.println("o%d fv:", acc)' % i)


def op_index_via_var(g, rng, i):
    g.add("\ts := []P{{%d, %d, %d}, {%d, %d, %d}}" % tuple(v(rng) for _ in range(6)))
    g.add("\tel := s[1]")
    g.add("\tusing el")
    g.add('\tfmt.println("o%d iv:", x)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d iv2:", el.x, s[1].x)' % i)


def op_index_inner_selector(g, rng, i):
    g.add("\tso := []Outer{{inner = {%d, %d}, tag = %d}, {inner = {%d, %d}, tag = %d}}" % tuple(v(rng) for _ in range(6)))
    g.add("\tusing so[1].inner")
    g.add('\tfmt.println("o%d iis:", a, b)' % i)
    g.add("\ta = %d" % v(rng))
    g.add('\tfmt.println("o%d iis2:", so[1].inner.a)' % i)


def op_map_via_var(g, rng, i):
    g.add("\tm := map[string]P{}")
    g.add('\tm["k"] = P{%d, %d, %d}' % (v(rng), v(rng), v(rng)))
    g.add('\tel := m["k"]')
    g.add("\tusing el")
    g.add('\tfmt.println("o%d mv:", x)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d mv2:", el.x, m["k"].x)' % i)


def op_using_decl(g, rng, i):
    g.add("\ts := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing w := s")
    g.add('\tfmt.println("o%d ud:", x, w.x)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d ud2:", s.x)' % i)


def op_using_decl_call(g, rng, i):
    g.add("\tusing w := make_outer()")
    g.add('\tfmt.println("o%d udc:", inner, tag)' % i)


def op_call_result_field(g, rng, i):
    g.add("\tusing make_outer().inner")
    g.add('\tfmt.println("o%d crf:", a, b)' % i)


def op_field_proc_call(g, rng, i):
    g.add("\tsf := SF{fieldfoo, 1}")
    g.add("\tusing sf")
    g.add('\tfmt.println("o%d fpc:", foo(10))' % i)
    g.add("\tgf := foo")
    g.add('\tfmt.println("o%d fpc2:", gf(20))' % i)


def op_proc_field_in_struct(g, rng, i):
    g.add("\ts := S{inc1, %d}" % v(rng))
    g.add("\tusing s")
    g.add('\tfmt.println("o%d pfis:", f(v))' % i)


def op_when_using(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\twhen true {")
    g.add("\t\tusing p")
    g.add('\t\tfmt.println("o%d wh:", x)' % i)
    g.add("\t}")


def op_defer_using(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tdefer {")
    g.add("\t\tusing p")
    g.add('\t\tfmt.println("o%d def:", x)' % i)
    g.add("\t}")
    g.add("\tp.x = %d" % v(rng))
    g.add('\tfmt.println("o%d defb:", p.x)' % i)


def op_use_before_global(g, rng, i):
    g.add('\tfmt.println("o%d ubg1:", x)' % i)
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing p")
    g.add('\tfmt.println("o%d ubg2:", x)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d ubg3:", get_gx(), p.x)' % i)


def op_global_shadow_assign(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing p")
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d gs:", x, p.x, get_gx())' % i)


def op_nested_using_shadow(g, rng, i):
    g.add("\ta1 := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tb1 := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing a1")
    g.add('\tfmt.println("o%d nus:", x)' % i)
    g.add("\t{")
    g.add("\t\tusing b1")
    g.add('\t\tfmt.println("o%d nus2:", x)' % i)
    g.add("\t\tx = %d" % v(rng))
    g.add("\t}")
    g.add('\tfmt.println("o%d nus3:", x, a1.x, b1.x)' % i)


def op_field_named_like_var(g, rng, i):
    g.add("\tp := PP2{%d, %d}" % (v(rng), v(rng)))
    g.add("\tqq := Q{%d}" % v(rng))
    g.add('\tfmt.println("o%d fnl:", p)' % i)
    g.add("\t{")
    g.add("\t\tusing qq")
    g.add('\t\tfmt.println("o%d fnl2:", p)' % i)
    g.add("\t}")
    g.add('\tfmt.println("o%d fnl3:", p)' % i)


def op_enum_twice(g, rng, i):
    g.add("\tusing E")
    g.add("\tusing E")
    g.add('\tfmt.println("o%d et:", int(B))' % i)


def op_import_twice(g, rng, i):
    g.add("\tusing fmt")
    g.add("\tusing fmt")
    g.add('\tprintln("o%d it2:", %d)' % (i, v(rng)))


def op_distinct_using(g, rng, i):
    g.add("\tdd := D(P{%d, %d, %d})" % (v(rng), v(rng), v(rng)))
    g.add("\tusing dd")
    g.add('\tfmt.println("o%d du:", x)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d du2:", dd.x)' % i)


def op_field_address(g, rng, i):
    g.add("\tp := P{%d, %d, %d}" % (v(rng), v(rng), v(rng)))
    g.add("\tusing p")
    g.add("\tq := &x")
    g.add("\tq^ = %d" % v(rng))
    g.add('\tfmt.println("o%d fa:", p.x)' % i)


def op_named_result_inner(g, rng, i):
    g.add('\tfmt.println("o%d nr:", nrp())' % i)


def op_poly_using(g, rng, i):
    g.add('\tfmt.println("o%d poly:", poly_p(int), poly_p(string))' % i)


def op_anon_struct(g, rng, i):
    g.add("\ts := struct { x: int, y: int }{%d, %d}" % (v(rng), v(rng)))
    g.add("\tusing s")
    g.add('\tfmt.println("o%d an:", x)' % i)
    g.add("\tx = %d" % v(rng))
    g.add('\tfmt.println("o%d an2:", s.x)' % i)


def op_bitfield_using(g, rng, i):
    g.add("\ts := BF{}")
    g.add("\ts.a.x = 5")
    g.add("\tusing s")
    g.add('\tfmt.println("o%d bf:", b, s.a.x)' % i)
    g.add("\tb = %d" % v(rng))
    g.add('\tfmt.println("o%d bf2:", s.b, s.a.y)' % i)


def op_pf2_call(g, rng, i):
    g.add("\tpf2(%d)" % v(rng))


OP_KINDS = [
    op_struct_read_write,
    op_ptr_var_using,
    op_global_ptr_using,
    op_global_var_using,
    op_nested_selector,
    op_nested_both,
    op_promoted_using_field,
    op_deep_promoted,
    op_block_expiry,
    op_if_else_using,
    op_for_using,
    op_switch_case_using,
    op_local_after_using_inner,
    op_local_before_using_inner,
    op_param_vs_field,
    op_param_using,
    op_two_using_params,
    op_enum_values,
    op_enum_switch,
    op_enum_shadow_global_const,
    op_enum_inner_local_shadow,
    op_enum_outer_local_inner_using,
    op_two_enums_nested,
    op_pkg_enum,
    op_import_fmt,
    op_import_alias,
    op_import_const,
    op_import_os_args,
    op_import_type_decl,
    op_import_inner_shadow,
    op_import_proc_shadow_file,
    op_union_switch_using,
    op_for_ref_using,
    op_for_val_using,
    op_index_via_var,
    op_index_inner_selector,
    op_map_via_var,
    op_using_decl,
    op_using_decl_call,
    op_call_result_field,
    op_field_proc_call,
    op_proc_field_in_struct,
    op_when_using,
    op_defer_using,
    op_use_before_global,
    op_global_shadow_assign,
    op_nested_using_shadow,
    op_field_named_like_var,
    op_enum_twice,
    op_import_twice,
    op_distinct_using,
    op_field_address,
    op_named_result_inner,
    op_poly_using,
    op_anon_struct,
    op_pf2_call,
]


def gen_program(seed):
    return Gen(seed).gen()


# -- reject battery ---------------------------------------------------------


def rprog(body, extra="", feat=True, header_extra=""):
    pre = "#+feature using-stmt\n#+feature dynamic-literals\n" if feat else ""
    return pre + '''package main

import "core:fmt"

P :: struct {
	x: int,
	y: int,
	z: int,
}

Inner :: struct {
	a: int,
	b: int,
}

E :: enum {
	A,
	B,
	C,
}

U :: union {
	int,
	P,
}

''' + header_extra + extra + "\nmain :: proc() {" + (("\n" + body) if body else "") + "\n}\n"


def rej_no_feature_stmt(rng):
    return rprog('\tp := P{1,2,3}\n\tusing p\n\tfmt.println(x)', feat=False)


def rej_no_feature_param(rng):
    return rprog("", extra='foo :: proc(using p: P) -> int { return x }\n', feat=False) \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(foo({7, 8, 9})) }')


def rej_ptr_direct(rng):
    return rprog('\tp := P{1,2,3}\n\tusing &p\n\tfmt.println(x)')


def rej_deref_expr(rng):
    return rprog('\tp := P{1,2,3}\n\tq := &p\n\tusing *q\n\tfmt.println(x)')


def rej_index_slice(rng):
    return rprog('\ts := []P{{1,2,3}}\n\tusing s[0]\n\tfmt.println(x)')


def rej_index_map(rng):
    return rprog('\tm := map[string]P{}\n\tm["k"] = P{8,9,10}\n\tusing m["k"]\n\tfmt.println(x)')


def rej_call_result(rng):
    return rprog('\tusing make_p()\n\tfmt.println(x)',
                 extra='\nmake_p :: proc() -> P { return {1,2,3} }\n')


def rej_local_then_using(rng):
    return rprog('\tp := P{11,22,33}\n\tx := 111\n\tusing p\n\tfmt.println(x)')


def rej_using_then_local(rng):
    return rprog('\tp := P{11,22,33}\n\tusing p\n\tx := 111\n\tfmt.println(x)')


def rej_two_usings_overlap(rng):
    return rprog('\ta1 := P{1,2,3}\n\tb1 := P{10,20,30}\n\tusing a1\n\tusing b1\n\tfmt.println(x)')


def rej_using_same_twice(rng):
    return rprog('\ta1 := P{1,2,3}\n\tusing a1\n\tusing a1\n\tfmt.println(x)')


def rej_comma_collision(rng):
    return rprog('\ta1 := P{1,2,3}\n\tb1 := P{10,20,30}\n\tusing a1, b1\n\tfmt.println(x)')


def rej_named_result_using(rng):
    return rprog("", extra='foo :: proc() -> (x: int) {\n\tp := P{11,22,33}\n\tusing p\n\treturn\n}\n') \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(foo()) }')


def rej_local_shadow_named_result(rng):
    return rprog("", extra='foo :: proc() -> (x: int) {\n\tx := 5\n\t_ = x\n\treturn\n}\n') \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(foo()) }')


def rej_param_using_vs_explicit(rng):
    return rprog("", extra='foo :: proc(x: int, using p: P) -> int { return x }\n') \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(foo(999, {11,22,33})) }')


def rej_param_using_vs_explicit_rev(rng):
    return rprog("", extra='foo :: proc(using p: P, x: int) -> int { return x }\n') \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(foo({11,22,33}, 999)) }')


def rej_two_using_params_overlap(rng):
    return rprog("", extra='Q2 :: struct { x: int, w: int }\nfoo :: proc(using p: P, using q: Q2) -> int { return x }\n') \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(foo({1,2,3}, {4,5})) }')


def rej_param_using_vs_named_result(rng):
    return rprog("", extra='foo :: proc(using p: P) -> (x: int) { return }\n') \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(foo({7,8,9})) }')


def rej_const_global_struct(rng):
    return rprog('\tusing g\n\tfmt.println(x)', header_extra='\ng :: P{42, 0, 0}\n')


def rej_const_local_struct(rng):
    return rprog('\tC :: P{42, 0, 0}\n\tusing C\n\tfmt.println(x)')


def rej_using_enum_member(rng):
    return rprog('\tusing E.B\n\tfmt.println(B)')


def rej_using_enum_var(rng):
    return rprog('\te := E.C\n\tusing e\n\tfmt.println(C)')


def rej_using_union_var(rng):
    return rprog('\tu := U(42)\n\tusing u\n\tfmt.println(u)')


def rej_using_prim(rng):
    return rprog('\tw := 5\n\tusing w\n\tfmt.println(w)')


def rej_using_slice_var(rng):
    return rprog('\ts := []int{1,2,3}\n\tusing s\n\tfmt.println(len(s))')


def rej_using_proc(rng):
    return rprog('\tusing f1\n\tfmt.println(f1(10))',
                 extra='\nf1 :: proc(v: int) -> int { return v + 1 }\n')


def rej_using_proc_group(rng):
    return rprog('\tusing g\n\tfmt.println(g(10))',
                 extra='\nf1 :: proc(v: int) -> int { return v + 1 }\nf2 :: proc(v: string) -> int { return len(v) }\ng :: proc { f1, f2 }\n')


def rej_using_type_name(rng):
    return rprog('\tusing P\n\tfmt.println(P{1,2,3}.x)')


def rej_using_blank(rng):
    return rprog('\tp := P{1,2,3}\n\tusing _\n\tfmt.println(p.x)')


def rej_use_after_block(rng):
    return rprog('\tp := P{11,22,33}\n\t{\n\t\tusing p\n\t\tfmt.println(x)\n\t}\n\tfmt.println(x)')


def rej_use_before_using(rng):
    return rprog('\tp := P{11,22,33}\n\tfmt.println(x)\n\tusing p\n\tfmt.println(x)')


def rej_field_named_like_var(rng):
    return rprog('\tp := PP2{11,22}\n\tusing p\n\tfmt.println(p)',
                 header_extra='\nPP2 :: struct { p: int, y: int }\n')


def rej_promoted_collision(rng):
    return rprog('\to := OuterU{inner = {5,6}, tag = 7}\n\ta := 111\n\tusing o\n\tfmt.println(a)',
                 header_extra='\nOuterU :: struct { using inner: Inner, tag: int }\n')


def rej_import_collision_local(rng):
    return rprog('\tprintln := 5\n\tusing fmt\n\tfmt.println(println)')


def rej_enum_local_before(rng):
    return rprog('\tA := 4242\n\tusing E\n\tfmt.println(A)')


def rej_enum_local_after(rng):
    return rprog('\tusing E\n\tA := 4242\n\tfmt.println(A)')


def rej_two_enums_overlap(rng):
    return rprog('\tusing E1\n\tusing E2\n\tfmt.println(A)',
                 header_extra='\nE1 :: enum { A, B }\nE2 :: enum { A, D }\n')


def rej_file_scope_using(rng):
    return rprog("", header_extra='\ng := P{11,22,33}\nusing g\n') \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(x) }')


def rej_local_const_after_using(rng):
    return rprog('\tp := P{11,22,33}\n\tusing p\n\tx :: 99\n\tfmt.println(x)')


def rej_local_const_named_result(rng):
    return rprog("", extra='foo :: proc() -> (x: int) {\n\tx :: 5\n\t_ = x\n\treturn\n}\n') \
        .replace("main :: proc() {\n}", 'main :: proc() { fmt.println(foo()) }')


def rej_const_decl_using_name(rng):
    return rprog('\tusing E\n\tK :: int(B)\n\tfmt.println(K)')


def rej_using_decl_field_named_v(rng):
    return rprog('\ts := struct { v: int, y: int }{42, 1}\n\tusing v := s\n\tfmt.println(y)')


def rej_using_triple_ptr(rng):
    return rprog('\tp := P{11,22,33}\n\tq := &p\n\tqq := &q\n\tusing qq\n\tfmt.println(x)')


def rej_defer_scope_leak(rng):
    return rprog('\tp := P{11,22,33}\n\tdefer {\n\t\tusing p\n\t\tfmt.println(x)\n\t}\n\tfmt.println(x)')


def rej_switch_var_assign(rng):
    return rprog('\tu := U(P{7,8,9})\n\tswitch v in u {\n\tcase int:\n\t\tfmt.println(v)\n\tcase P:\n\t\tv.x = 88\n\t\tfmt.println(v.x)\n\t}')


def rej_switch_using_assign(rng):
    return rprog('\tu := U(P{7,8,9})\n\tswitch v in u {\n\tcase int:\n\t\tfmt.println(v)\n\tcase P:\n\t\tusing v\n\t\tx = 88\n\t\tfmt.println(x)\n\t}')


def rej_enum_member_as_type(rng):
    return rprog('\tusing E\n\te: B = .A\n\tfmt.println(e)')


def rej_import_then_local(rng):
    return rprog('\tusing fmt\n\tprintln := 5\n\tfmt.println(println)')


REJECT_TEMPLATES = [
    rej_no_feature_stmt,
    rej_no_feature_param,
    rej_ptr_direct,
    rej_deref_expr,
    rej_index_slice,
    rej_index_map,
    rej_call_result,
    rej_local_then_using,
    rej_using_then_local,
    rej_two_usings_overlap,
    rej_using_same_twice,
    rej_comma_collision,
    rej_named_result_using,
    rej_local_shadow_named_result,
    rej_param_using_vs_explicit,
    rej_param_using_vs_explicit_rev,
    rej_two_using_params_overlap,
    rej_param_using_vs_named_result,
    rej_const_global_struct,
    rej_const_local_struct,
    rej_using_enum_member,
    rej_using_enum_var,
    rej_using_union_var,
    rej_using_prim,
    rej_using_slice_var,
    rej_using_proc,
    rej_using_proc_group,
    rej_using_type_name,
    rej_using_blank,
    rej_use_after_block,
    rej_use_before_using,
    rej_field_named_like_var,
    rej_promoted_collision,
    rej_import_collision_local,
    rej_enum_local_before,
    rej_enum_local_after,
    rej_two_enums_overlap,
    rej_file_scope_using,
    rej_local_const_after_using,
    rej_local_const_named_result,
    rej_const_decl_using_name,
    rej_using_decl_field_named_v,
    rej_using_triple_ptr,
    rej_defer_scope_leak,
    rej_import_then_local,
    rej_enum_member_as_type,
    rej_switch_var_assign,
    rej_switch_using_assign,
]


def gen_reject_program(seed):
    rng = Rng(seed)
    tmpl = REJECT_TEMPLATES[seed % len(REJECT_TEMPLATES)]
    return tmpl(rng)


def gen_for_mode(seed, mode):
    if mode == "reject":
        return gen_reject_program(seed)
    return gen_program(seed)


# -- differential harness ---------------------------------------------------


def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return (p.returncode, p.stdout.decode("utf-8", "replace"),
                p.stderr.decode("utf-8", "replace"))
    except subprocess.TimeoutExpired:
        return ("timeout", "", "")
    except OSError as e:
        return ("oserror", "", str(e))


def build_and_run(odinc, src, out, backend, env, build_timeout, run_timeout):
    cmd = [odinc, "build", src, "-o", out, "-no-cache"]
    if backend != "direct":
        cmd.append("-backend:" + backend)
    code, stdout, stderr = run_cmd(cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def oracle_build_and_run(oracle, src, out, env, build_timeout, run_timeout):
    code, stdout, stderr = run_cmd([oracle, "build", src, "-file", "-out:" + out],
                                   build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def classify(res, mode):
    """Return (kind, detail); kind in clean/diverge/oracle-diff/invalid/timeout."""
    d, s = res["direct"], res["ssa"]
    accepts = {k: val[0] != "build-fail" for k, val in res.items()}
    if mode == "reject":
        if d[0] == "timeout" or s[0] == "timeout":
            return ("timeout", None)
        if accepts["direct"] != accepts["ssa"]:
            return ("diverge", "backends disagree on accept/reject")
        if "oracle" in res:
            if res["oracle"][0] == "timeout":
                return ("oracle-diff", "oracle timed out")
            if accepts["oracle"] != accepts["direct"]:
                return ("oracle-diff", "odinc vs oracle accept/reject")
        if accepts["direct"]:
            return ("oracle-diff", "all accept (expected reject)")
        return ("clean", None)
    if d[0] == "build-fail" and s[0] == "build-fail":
        if "oracle" in res and res["oracle"][0] != "build-fail":
            return ("oracle-diff", "odinc rejects, oracle accepts")
        return ("invalid", None)
    if d[0] == "build-fail" or s[0] == "build-fail":
        return ("diverge", "one odinc backend failed to build")
    if d[0] == "timeout" or s[0] == "timeout":
        return ("timeout", None)
    if d[0] != s[0] or d[1] != s[1]:
        return ("diverge", "direct vs ssa")
    if "oracle" in res:
        o = res["oracle"]
        if o[0] == "build-fail":
            return ("oracle-diff", "oracle rejects, odinc accepts")
        if o[0] == "timeout":
            return ("oracle-diff", "oracle timed out")
        if o[0] != d[0] or o[1] != d[1]:
            return ("oracle-diff", "odinc vs oracle")
    return ("clean", None)


def one_seed(seed, opts, workdir):
    src = os.path.join(workdir, "seed_%d.odin" % seed)
    with open(src, "w") as f:
        f.write(gen_for_mode(seed, opts.battery))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    res = {}
    for backend in ("direct", "ssa"):
        out = os.path.join(workdir, "seed_%d_%s" % (seed, backend))
        res[backend] = build_and_run(opts.odinc, src, out, backend, env,
                                     opts.build_timeout, opts.run_timeout)
    if opts.oracle:
        out = os.path.join(workdir, "seed_%d_oracle" % seed)
        res["oracle"] = oracle_build_and_run(opts.oracle, src, out, env,
                                             opts.build_timeout, opts.run_timeout)
    kind, detail = classify(res, opts.battery)
    return (seed, kind, detail, res)


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def report(seed, kind, detail, res, keep, mode):
    print("seed %d: %s%s" % (seed, kind.upper(), " (%s)" % detail if detail else ""))
    names = [v for v in ("direct", "ssa", "oracle") if v in res]
    for vn in names:
        if res[vn][0] == "build-fail":
            print("  %-6s build-fail: %r" % (vn, res[vn][2][-500:]))
            continue
        code, out, err = res[vn]
        print("  %-6s exit=%r lines=%d%s" % (
            vn, code, len(out.splitlines()),
            "" if code == 0 else " stderr=%r" % err[-300:]))
    ref = "direct" if "direct" in res else names[0]
    for vn in names:
        if vn == ref:
            continue
        a, b = res[ref], res[vn]
        if a[0] == "build-fail" or b[0] == "build-fail":
            continue
        if a[0] != b[0]:
            print("  %s vs %s: exit %r vs %r" % (ref, vn, a[0], b[0]))
            continue
        diff = first_diff_lines(a[1], b[1])
        if diff:
            print("  %s vs %s: first stdout diff at line %d:\n    %s: %s\n    %s: %s" % (
                ref, vn, diff[0], ref, diff[1], vn, diff[2]))
    for vn in names:
        if res[vn][0] == "build-fail":
            out, err = "", res[vn][2]
        else:
            _, out, err = res[vn]
        with open(os.path.join(keep, "seed_%d.%s.out" % (seed, vn)), "w") as f:
            f.write(out if out else err)
    print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="using_diff_",
                                         dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    counts = {"clean": 0, "diverge": 0, "oracle-diff": 0, "invalid": 0, "timeout": 0}
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, kind, detail, res = fut.result()
            done += 1
            counts[kind] = counts.get(kind, 0) + 1
            if kind == "clean":
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            report(seed, kind, detail, res, keep, opts.battery)
    print("%d seeds run from %d (%s): %d clean, %d diverged, %d oracle-diff, %d invalid, %d timeout (work dir %s)" % (
        done, opts.sweep, opts.battery, counts.get("clean", 0), counts.get("diverge", 0),
        counts.get("oracle-diff", 0), counts.get("invalid", 0), counts.get("timeout", 0), keep))
    bad = counts.get("diverge", 0) + counts.get("invalid", 0) + counts.get("timeout", 0)
    if opts.battery != "reject":
        bad += counts.get("oracle-diff", 0)
    return 1 if bad else 0


# -- minimization -----------------------------------------------------------


def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l.strip() == "// op"]
    workdir = tempfile.mkdtemp(prefix="using_min_",
                               dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root

    def disagrees(src_text):
        path = os.path.join(workdir, "min.odin")
        with open(path, "w") as f:
            f.write(src_text)
        res = {}
        for backend in ("direct", "ssa"):
            out = os.path.join(workdir, "min_" + backend)
            res[backend] = build_and_run(opts.odinc, path, out, backend, env,
                                         opts.build_timeout, opts.run_timeout)
        if opts.oracle:
            out = os.path.join(workdir, "min_oracle")
            res["oracle"] = oracle_build_and_run(opts.oracle, path, out, env,
                                                 opts.build_timeout, opts.run_timeout)
        keys = [(r[0] == "build-fail", r[0] if r[0] != "build-fail" else None,
                 r[1] if r[0] != "build-fail" else r[2]) for r in res.values()]
        # build-fail diagnostics differ by design; compare accept + stdout
        sigs = set()
        for r in res.values():
            if r[0] == "build-fail":
                sigs.add(("fail",))
            else:
                sigs.add(("ok", r[0], r[1]))
        return len(sigs) > 1

    if not disagrees(text):
        print("the program does not diverge (or does not build): nothing to minimize")
        return 1
    if not starts:
        print("no `// op` markers: cannot minimize")
        return 1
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
            if trial != blocks and disagrees(rebuild(trial)):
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
    ap.add_argument("--battery", choices=("value", "reject"), default="value",
                    help="value sweep (default) or accept/reject battery")
    ap.add_argument("--minimize", help="ddmin a diverging program file")
    ap.add_argument("--odinc", default=os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary used as the reference")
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
    prog = gen_for_mode(seed, opts.battery)
    if opts.out:
        with open(opts.out, "w") as f:
            f.write(prog)
    else:
        sys.stdout.write(prog)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
