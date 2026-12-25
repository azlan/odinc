#!/usr/bin/env python3
"""Deterministic runtime-check differential generator for odinc.

Each seed produces exactly one Odin program (a local splitmix64 PRNG,
independent of Python's `random`) that prints flushed marker lines for a
few near-miss legal operations and then performs one check-triggering
operation at the end. Comparing stdout-before-trap plus the normalized
exit class across the direct backend, the SSA backend and the oracle
reveals whether/when a runtime check fired: a missing check shows up as
the `post` marker (and usually garbage values or a segfault), a spurious
check as a missing marker.

Exit classes (panic message text is never compared - wording and the
reporting mechanism legitimately differ between compilers):

  ok      exit 0
  trap    deliberate runtime-check termination: SIGILL/SIGABRT/SIGFPE
          (the oracle's trap instruction and odinc's runtime bounds
          procedures) or exit(1) (odinc's plain panic helpers)
  segv    SIGSEGV (a wild dereference the oracle also segfaults on, or
          a missing nil/bounds check in odinc)
  signalN any other fatal signal N
  exitN   any other exit code N
  timeout / build-fail

Shapes cover: array/slice/string/dynamic indexing at len-1/len/len+k/-1,
slicing beyond len (within capacity traps - the bound is len), a > b and
negative slice bounds, string byte indexing and []rune indexing,
multi-dimensional and matrix indexing, #soa element/column/slice
indexing, typed-nil pointer dereference (assignment form segfaults in
the oracle too; the `any`-boxing form is a separate shape), nil
procedure calls, division/modulo by runtime zero across integer widths,
min/-1 division overflow (wraps, legal), shifts past the width (mask,
legal), wrapping arithmetic overflow (legal), map reads of missing
keys (legal), append/pop/remove on dynamic arrays including
fixed-capacity ones, core:slice first/last/swap/split_at on empty or
out-of-range inputs, bit_set membership/insertion out of range (legal
no-ops), enumerated-array indexing by an out-of-range enum conversion,
switching on an out-of-range enum conversion (legal), single-result
type assertions that fail (trap), and make/reserve with negative sizes.

Only shapes whose oracle behaviour is deterministic are generated.
Indices are runtime values (through `id()` or a helper-proc parameter),
never literals, so neither compiler folds them into a compile-time
error. Legal near-miss operations run first and print markers; the
check-triggering operation is last, followed by a `post` marker.

usage:
  tools/bounds_diff_gen.py --seed 7                      # print the program
  tools/bounds_diff_gen.py --seed 7 --out p.odin
  tools/bounds_diff_gen.py --sweep 0 --count 400 --jobs 2 \
      --oracle /home/server/code/Odin/odin
  tools/bounds_diff_gen.py --minimize p.odin             # ddmin a divergence

Classification: clean / DIVERGE (odinc backends disagree, or one builds
only) / ORACLE-DIFF (odinc backends agree, oracle differs) / INVALID
(no compiler accepts) / TIMEOUT.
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


HEADER = """#+feature dynamic-literals
package main

import "core:fmt"

id :: proc(v: int) -> int { return v }

P :: struct {
	x: int,
	y: int,
}

E :: enum {
	A,
	B,
	C,
}

U :: union {
	int,
	string,
}

get_slice :: proc(s: []int, i: int) -> int { return s[i] }
get_string :: proc(s: string, i: int) -> u8 { return s[i] }
get_array :: proc(a: [4]int, i: int) -> int { return a[i] }

"""

# index value pools per container length: near misses and violations
def idx_for(rng, ln):
    return rng.choice([
        -2, -1, 0, 1, ln - 1, ln, ln + 1, ln + 4,
    ])


def mark(i, text):
    return '\tfmt.println("L%d %s")' % (i, text)


class Gen:
    def __init__(self, seed):
        self.rng = Rng(seed)
        self.seed = seed
        self.pre = []    # list of line-lists, one per legal near-miss op
        self.final = []  # lines of the check-triggering op

    def legal_ops(self, rng, count):
        pool = [
            # legal index at len-1
            ['\ta := [4]int{10, 20, 30, 40}',
             '\ti := id(%d)' % rng.between(0, 3),
             '\tfmt.println("L{m} arr", a[i])'],
            # legal slice to exactly len
            ['\ta := [4]int{10, 20, 30, 40}',
             '\ts := a[1:4]',
             '\tfmt.println("L{m} sl", len(s), s[2])'],
            # legal string byte at len-1
            ['\ts := "hello"',
             '\ti := id(%d)' % rng.between(0, 4),
             '\tfmt.println("L{m} str", int(s[i]))'],
            # legal div/mod and big shift (mask semantics)
            ['\tx := id(%d)' % rng.between(3, 90),
             '\tfmt.println("L{m} div", x / id(3), x % id(7), 1 << uint(id(40)))'],
            # legal wrapping overflow
            ['\tx := i8(id(100))',
             '\tfmt.println("L{m} ovf", int(x + i8(id(50))))'],
            # legal map missing read
            ['\tm := map[string]int{}',
             '\tfmt.println("L{m} map", m["nope"], "x" in m)'],
            # legal dynamic append/pop
            ['\ta := [dynamic]int{7, 8}',
             '\tappend(&a, 9)',
             '\tfmt.println("L{m} dyn", pop(&a), a)'],
            # legal #soa column read
            ['\ts: #soa[]P = {{1, 2}, {3, 4}, {5, 6}}',
             '\tfmt.println("L{m} soa", s.x[id(%d)])' % rng.between(0, 2)],
            # legal matrix element
            ['\tm := matrix[2, 3]int{1, 2, 3, 4, 5, 6}',
             '\tfmt.println("L{m} mat", m[id(%d), id(%d)])' % (rng.between(0, 1), rng.between(0, 2))],
            # legal bit_set ops on an out-of-range runtime value
            ['\tb: bit_set[0 ..< 8]',
             '\ti := id(%d)' % rng.choice([8, 9, -1]),
             '\tb += {i}',
             '\tfmt.println("L{m} bs", i in b)'],
            # legal enum conversion switch (default arm)
            ['\te := E(id(%d))' % rng.choice([7, 42, -1]),
             '\tswitch e {',
             '\tcase .A: fmt.println("L{m} enA")',
             '\tcase .B: fmt.println("L{m} enB")',
             '\tcase .C: fmt.println("L{m} enC")',
             '\tcase: fmt.println("L{m} enD", int(e))',
             '\t}'],
        ]
        return [rng.choice(pool) for _ in range(count)]

    def gen(self):
        rng = self.rng
        shape = SHAPES[seed_shape(self.seed)]
        n_pre = rng.between(2, 3)
        pres = self.legal_ops(rng, n_pre)
        fin = shape(self, rng)
        header = HEADER.rstrip("\n")
        if shape in SLICE_SHAPES:
            header = header.replace('import "core:fmt"',
                                    'import "core:fmt"\nimport "core:slice"')
        if shape in UTF8_SHAPES:
            header = header.replace('import "core:fmt"',
                                    'import "core:fmt"\nimport "core:unicode/utf8"')
        out = [header, "", "main :: proc() {"]
        for i, lines in enumerate(pres):
            out.append("\t// pre")
            out.append("\t{")
            for ln in lines:
                out.append(ln.replace("{m}", str(i)))
            out.append("\t}")
        out.append('\tfmt.println("pre-done")')
        out.append("\t// final")
        out.extend(fin)
        out.append('\tfmt.println("post")')
        out.append("}")
        return "\n".join(out) + "\n"


def seed_shape(seed):
    return seed % len(SHAPES)


# -- final (check-triggering) shapes -----------------------------------------
# Each returns lines ending the program body; `post` is appended by Gen.

def sh_array_index(g, rng):
    i = idx_for(rng, 4)
    return [
        '\ta := [4]int{10, 20, 30, 40}',
        '\ti := id(%d)' % i,
        '\tv := a[i]',
        '\tfmt.println("val", v)',
    ]


def sh_array_write(g, rng):
    i = idx_for(rng, 4)
    return [
        '\ta := [4]int{10, 20, 30, 40}',
        '\ti := id(%d)' % i,
        '\ta[i] = 99',
        '\tfmt.println("val", a)',
    ]


def sh_array_index_param(g, rng):
    i = idx_for(rng, 4)
    return [
        '\ta := [4]int{10, 20, 30, 40}',
        '\tv := get_array(a, id(%d))' % i,
        '\tfmt.println("val", v)',
    ]


def sh_slice_index(g, rng):
    i = idx_for(rng, 2)
    return [
        '\ta := [4]int{10, 20, 30, 40}',
        '\ts := a[1:3]',
        '\ti := id(%d)' % i,
        '\tv := s[i]',
        '\tfmt.println("val", v)',
    ]


def sh_slice_index_param(g, rng):
    i = idx_for(rng, 2)
    return [
        '\ta := [4]int{10, 20, 30, 40}',
        '\ts := a[1:3]',
        '\tv := get_slice(s, id(%d))' % i,
        '\tfmt.println("val", v)',
    ]


def sh_slice_write(g, rng):
    i = idx_for(rng, 3)
    return [
        '\ts := []int{10, 20, 30}',
        '\ti := id(%d)' % i,
        '\ts[i] = 99',
        '\tfmt.println("val", s)',
    ]


def sh_string_index(g, rng):
    i = idx_for(rng, 5)
    return [
        '\ts := "hello"',
        '\ti := id(%d)' % i,
        '\tv := s[i]',
        '\tfmt.println("val", int(v))',
    ]


def sh_string_index_param(g, rng):
    i = idx_for(rng, 5)
    return [
        '\tv := get_string("hello", id(%d))' % i,
        '\tfmt.println("val", int(v))',
    ]


def sh_rune_index(g, rng):
    i = rng.choice([-1, 4, 5, 6])
    return [
        '\ts := "héllo"',
        '\tr := utf8.string_to_runes(s)',
        '\tdefer delete(r)',
        '\ti := id(%d)' % i,
        '\tv := r[i]',
        '\tfmt.println("val", int(v))',
    ]


def _slice_bounds(rng, ln):
    pairs = [(-1, 2), (0, ln + 1), (0, ln + 3), (2, 1), (ln + 1, ln + 2),
             (-2, -1), (1, -1), (ln, ln), (ln - 1, ln)]
    return rng.choice(pairs)


def sh_slice_expr_array(g, rng):
    lo, hi = _slice_bounds(rng, 4)
    return [
        '\ta := [4]int{10, 20, 30, 40}',
        '\tt := a[id(%d):id(%d)]' % (lo, hi),
        '\tfmt.println("val", len(t), t)',
    ]


def sh_slice_expr_beyond_len_within_cap(g, rng):
    # hi beyond len(s) but within the backing array: oracle bound is len.
    hi = rng.choice([3, 4, 6])
    return [
        '\ta := [6]int{1, 2, 3, 4, 5, 6}',
        '\ts := a[0:2]',
        '\tt := s[:id(%d)]' % hi,
        '\tfmt.println("val", len(t), t)',
    ]


def sh_slice_expr_dynamic_within_cap(g, rng):
    hi = rng.choice([4, 5, 10])
    return [
        '\ta := [dynamic]int{1, 2, 3}',
        '\tdefer delete(a)',
        '\treserve(&a, 10)',
        '\tt := a[:id(%d)]' % hi,
        '\tfmt.println("val", len(t), t)',
    ]


def sh_string_slice(g, rng):
    lo, hi = _slice_bounds(rng, 5)
    return [
        '\ts := "hello"',
        '\tt := s[id(%d):id(%d)]' % (lo, hi),
        '\tfmt.println("val", t)',
    ]


def sh_dynamic_index(g, rng):
    i = idx_for(rng, 3)
    return [
        '\ta := [dynamic]int{10, 20, 30}',
        '\tdefer delete(a)',
        '\ti := id(%d)' % i,
        '\tv := a[i]',
        '\tfmt.println("val", v)',
    ]


def sh_dynamic_index_within_cap(g, rng):
    i = rng.choice([3, 5, 9])
    return [
        '\ta := [dynamic]int{10, 20, 30}',
        '\tdefer delete(a)',
        '\treserve(&a, 10)',
        '\tv := a[id(%d)]' % i,
        '\tfmt.println("val", v)',
    ]


def sh_multidim_index(g, rng):
    i = rng.choice([-1, 0, 1, 2])
    j = rng.choice([-1, 0, 2, 3])
    return [
        '\ta := [2][3]int{{1, 2, 3}, {4, 5, 6}}',
        '\tv := a[id(%d)][id(%d)]' % (i, j),
        '\tfmt.println("val", v)',
    ]


def sh_matrix_index(g, rng):
    i = rng.choice([-1, 0, 1, 2])
    j = rng.choice([-1, 0, 2, 3])
    return [
        '\tm := matrix[2, 3]int{1, 2, 3, 4, 5, 6}',
        '\tv := m[id(%d), id(%d)]' % (i, j),
        '\tfmt.println("val", v)',
    ]


def sh_soa_index(g, rng):
    i = idx_for(rng, 3)
    return [
        '\ts: #soa[]P = {{1, 2}, {3, 4}, {5, 6}}',
        '\tv := s[id(%d)].x' % i,
        '\tfmt.println("val", v)',
    ]


def sh_soa_col_index(g, rng):
    i = idx_for(rng, 3)
    return [
        '\ts: #soa[]P = {{1, 2}, {3, 4}, {5, 6}}',
        '\tv := s.x[id(%d)]' % i,
        '\tfmt.println("val", v)',
    ]


def sh_soa_write(g, rng):
    i = idx_for(rng, 3)
    return [
        '\ts: #soa[]P = {{1, 2}, {3, 4}, {5, 6}}',
        '\ts[id(%d)].x = 99' % i,
        '\tfmt.println("val", s)',
    ]


def sh_soa_slice(g, rng):
    lo, hi = _slice_bounds(rng, 3)
    which = rng.choice(["s", "s.x"])
    return [
        '\ts: #soa[]P = {{1, 2}, {3, 4}, {5, 6}}',
        '\tt := %s[id(%d):id(%d)]' % (which, lo, hi),
        '\tfmt.println("val", len(t))',
    ]


def sh_nil_slice_index(g, rng):
    i = rng.choice([0, 1, -1])
    return [
        '\ts: []int',
        '\tv := s[id(%d)]' % i,
        '\tfmt.println("val", v)',
    ]


def sh_empty_slice_index(g, rng):
    which = rng.choice(["local", "param", "literal0"])
    i = rng.choice([0, 1, -1])
    if which == "param":
        return [
            '\ts := []int{}',
            '\tv := get_slice(s, id(%d))' % i,
            '\tfmt.println("val", v)',
        ]
    if which == "literal0":
        return [
            '\ts := []int{}',
            '\tv := s[id(%d)]' % i,
            '\tfmt.println("val", v)',
        ]
    return [
        '\ts: []int = {}',
        '\tv := s[id(%d)]' % i,
        '\tfmt.println("val", v)',
    ]


def sh_nil_ptr_deref(g, rng):
    return [
        '\tp: ^int',
        '\tv := p^',
        '\tfmt.println("val", v)',
    ]


def sh_nil_ptr_field(g, rng):
    return [
        '\tp: ^P',
        '\tv := p.x',
        '\tfmt.println("val", v)',
    ]


def sh_nil_ptr_field_any(g, rng):
    return [
        '\tp: ^P',
        '\tfmt.println("val", p.x)',
    ]


def sh_nil_proc_call(g, rng):
    return [
        '\tf: proc(int) -> int',
        '\tfmt.println("val", f(1))',
    ]


def sh_nil_proc_field_call(g, rng):
    # Odin has no interface types; the nil-method analogue is a call
    # through a nil proc-typed struct field (vtable-style dispatch).
    return [
        '\tS :: struct { f: proc(int) -> int }',
        '\ts: S',
        '\tfmt.println("val", s.f(1))',
    ]


def _divmod_shape(width, signed, op):
    def sh(g, rng):
        ty = ('i' if signed else 'u') + str(width)
        if signed:
            num = rng.choice([10, 100, -100])
            return [
                '\tx := %s(id(%d))' % (ty, num),
                '\tz := %s(id(0))' % ty,
                '\tfmt.println("val", int(x %s z))' % op,
            ]
        return [
            '\tx := %s(id(10))' % ty,
            '\tz := %s(id(0))' % ty,
            '\tfmt.println("val", x %s z)' % op,
        ]
    return sh


def min_expr(ty):
    if ty in ("i64", "int"):
        return '%s(id(-9223372036854775807)) - %s(1)' % (ty, ty)
    lo = {"i8": -128, "i16": -32768, "i32": -2147483648}[ty]
    return '%s(id(%d))' % (ty, lo)


def sh_div_min_overflow(g, rng):
    ty = rng.choice(["i8", "i16", "i32", "i64", "int"])
    op = rng.choice(["/", "%"])
    return [
        '\tx := %s' % min_expr(ty),
        '\tz := %s(id(-1))' % ty,
        '\tfmt.println("val", x %s z)' % op,
    ]


def sh_soa_make_negative(g, rng):
    n = rng.choice([-1, -7])
    dyn = rng.choice(["#soa[]P", "#soa[dynamic]P"])
    return [
        '\ts := make(%s, id(%d))' % (dyn, n),
        '\tfmt.println("val", len(s))',
    ]


def sh_shift_big(g, rng):
    ty = rng.choice(["i8", "u16", "i32", "u64", "int", "i128"])
    amount = rng.choice([8, 9, 31, 32, 63, 64, 65, 127, 128, 200, -1])
    return [
        '\tx := %s(1)' % ty,
        '\tv := x << uint(id(%d))' % amount,
        '\tfmt.println("val", v)',
    ]


def sh_overflow_wrap(g, rng):
    ty, a, b, op = rng.choice([
        ("i8", 100, 50, "+"), ("u8", 200, 100, "+"), ("i8", -128, 1, "-"),
        ("i32", 100000, 100000, "*"), ("u64", 18446744073709551615, 2, "*"),
        ("i16", 30000, 10000, "+"), ("int", 9223372036854775807, 1, "+"),
    ])
    return [
        '\tx := %s(%s)' % (ty, a),
        '\ty := %s(%s)' % (ty, b),
        '\tfmt.println("val", x %s y)' % op,
    ]


def sh_neg_min(g, rng):
    ty = rng.choice(["i8", "i32", "int"])
    return [
        '\tx := %s' % min_expr(ty),
        '\tfmt.println("val", -x)',
    ]


def sh_map_missing(g, rng):
    return [
        '\tm := map[string]int{}',
        '\tdefer delete(m)',
        '\tfmt.println("val", m["nope"])',
    ]


def sh_map_delete_missing(g, rng):
    return [
        '\tm := map[string]int{}',
        '\tdefer delete(m)',
        '\t_, _ = delete_key(&m, "nope")',
        '\tfmt.println("val", len(m))',
    ]


def sh_nil_map_read(g, rng):
    return [
        '\tm: map[string]int',
        '\tfmt.println("val", m["nope"])',
    ]


def sh_pop_empty(g, rng):
    return [
        '\ta := [dynamic]int{}',
        '\tdefer delete(a)',
        '\tfmt.println("val", pop(&a))',
    ]


def sh_pop_safe_empty(g, rng):
    return [
        '\ta := [dynamic]int{}',
        '\tdefer delete(a)',
        '\tv, ok := pop_safe(&a)',
        '\tfmt.println("val", v, ok, len(a))',
    ]


def sh_fixed_cap_append(g, rng):
    n = rng.choice([3, 4])
    return [
        '\ta: [dynamic; 2]int = {1, 2}',
        '\tappend(&a, %d)' % n,
        '\tfmt.println("val", a)',
    ]


def sh_append_grow(g, rng):
    return [
        '\ta := [dynamic]int{1}',
        '\tdefer delete(a)',
        '\tfor i in 0 ..< 10 { append(&a, i) }',
        '\tfmt.println("val", a)',
    ]


def sh_ordered_remove(g, rng):
    i = idx_for(rng, 3)
    return [
        '\ta := [dynamic]int{1, 2, 3}',
        '\tdefer delete(a)',
        '\tordered_remove(&a, id(%d))' % i,
        '\tfmt.println("val", a)',
    ]


def sh_unordered_remove(g, rng):
    i = idx_for(rng, 3)
    return [
        '\ta := [dynamic]int{1, 2, 3}',
        '\tdefer delete(a)',
        '\tunordered_remove(&a, id(%d))' % i,
        '\tfmt.println("val", a)',
    ]


def sh_remove_range(g, rng):
    lo, hi = _slice_bounds(rng, 3)
    return [
        '\ta := [dynamic]int{1, 2, 3}',
        '\tdefer delete(a)',
        '\tremove_range(&a, id(%d), id(%d))' % (lo, hi),
        '\tfmt.println("val", a)',
    ]


def sh_slice_first_empty(g, rng):
    return [
        '\ts := []int{}',
        '\tfmt.println("val", slice.first(s))',
    ]


def sh_slice_last_empty(g, rng):
    return [
        '\ts := []int{}',
        '\tfmt.println("val", slice.last(s))',
    ]


def sh_slice_swap_oob(g, rng):
    i = idx_for(rng, 3)
    return [
        '\ts := []int{1, 2, 3}',
        '\tslice.swap(s, 0, id(%d))' % i,
        '\tfmt.println("val", s)',
    ]


def sh_slice_split_at(g, rng):
    i = rng.choice([-1, 0, 3, 4, 9])
    return [
        '\ts := []int{1, 2, 3}',
        '\ta, b := slice.split_at(s, id(%d))' % i,
        '\tfmt.println("val", len(a), len(b), a, b)',
    ]


def sh_bitset_int_ops(g, rng):
    i = rng.choice([-1, 0, 7, 8, 100])
    op = rng.choice(["contains", "insert"])
    if op == "contains":
        return [
            '\tb: bit_set[0 ..< 8]',
            '\tb += {3}',
            '\tfmt.println("val", id(%d) in b)' % i,
        ]
    return [
        '\tb: bit_set[0 ..< 8]',
        '\tb += {id(%d)}' % i,
        '\tfmt.println("val", id(%d) in b, b)' % i,
    ]


def sh_enum_array_index(g, rng):
    v = rng.choice([-1, 0, 2, 3, 42])
    return [
        '\ta := [E]int{.A = 10, .B = 20, .C = 30}',
        '\te := E(id(%d))' % v,
        '\tfmt.println("val", a[e])',
    ]


def sh_enum_switch_oob(g, rng):
    v = rng.choice([-1, 3, 42])
    return [
        '\te := E(id(%d))' % v,
        '\tswitch e {',
        '\tcase .A: fmt.println("val A")',
        '\tcase .B: fmt.println("val B")',
        '\tcase .C: fmt.println("val C")',
        '\tcase: fmt.println("val D", int(e))',
        '\t}',
    ]


def sh_union_assert_wrong(g, rng):
    return [
        '\tu := U(42)',
        '\tv := u.(string)',
        '\tfmt.println("val", v)',
    ]


def sh_any_assert_nil(g, rng):
    return [
        '\ta: any',
        '\tv := a.(int)',
        '\tfmt.println("val", v)',
    ]


def sh_any_assert_ok_false(g, rng):
    return [
        '\ta: any',
        '\tv, ok := a.(int)',
        '\tfmt.println("val", v, ok)',
    ]


def sh_union_assert_ok_false(g, rng):
    return [
        '\tu: U',
        '\tv, ok := u.(int)',
        '\tfmt.println("val", v, ok)',
    ]


def sh_make_slice_negative(g, rng):
    n = rng.choice([-1, -5])
    return [
        '\ts := make([]int, id(%d))' % n,
        '\tfmt.println("val", len(s))',
    ]


def sh_make_map_negative(g, rng):
    n = rng.choice([-1, -5])
    return [
        '\tm := make(map[string]int, id(%d))' % n,
        '\tfmt.println("val", len(m))',
    ]


def sh_reserve_negative(g, rng):
    n = rng.choice([-1, -9])
    return [
        '\ta := [dynamic]int{1}',
        '\tdefer delete(a)',
        '\treserve(&a, id(%d))' % n,
        '\tfmt.println("val", a)',
    ]


def sh_resize_negative(g, rng):
    n = rng.choice([-1, -9])
    return [
        '\ta := [dynamic]int{1, 2, 3}',
        '\tdefer delete(a)',
        '\tresize(&a, id(%d))' % n,
        '\tfmt.println("val", a)',
    ]


def sh_uint_index_huge(g, rng):
    return [
        '\ta := [3]int{1, 2, 3}',
        '\ti := uint(id(-1))',
        '\tv := a[i]',
        '\tfmt.println("val", v)',
    ]


def sh_len_nil_containers(g, rng):
    return [
        '\ts: []int',
        '\tm: map[string]int',
        '\tfmt.println("val", len(s), len(m))',
    ]


SHAPES = [
    sh_array_index,
    sh_array_write,
    sh_array_index_param,
    sh_slice_index,
    sh_slice_index_param,
    sh_slice_write,
    sh_string_index,
    sh_string_index_param,
    sh_rune_index,
    sh_slice_expr_array,
    sh_slice_expr_beyond_len_within_cap,
    sh_slice_expr_dynamic_within_cap,
    sh_string_slice,
    sh_dynamic_index,
    sh_dynamic_index_within_cap,
    sh_multidim_index,
    sh_matrix_index,
    sh_soa_index,
    sh_soa_col_index,
    sh_soa_write,
    sh_soa_slice,
    sh_nil_slice_index,
    sh_empty_slice_index,
    sh_nil_ptr_deref,
    sh_nil_ptr_field,
    sh_nil_ptr_field_any,
    sh_nil_proc_call,
    _divmod_shape(8, True, "/"),
    _divmod_shape(8, True, "%"),
    _divmod_shape(16, True, "/"),
    _divmod_shape(32, True, "%"),
    _divmod_shape(64, True, "/"),
    _divmod_shape(8, False, "/"),
    _divmod_shape(32, False, "%"),
    _divmod_shape(64, False, "/"),
    sh_div_min_overflow,
    sh_shift_big,
    sh_overflow_wrap,
    sh_neg_min,
    sh_map_missing,
    sh_map_delete_missing,
    sh_nil_map_read,
    sh_pop_empty,
    sh_pop_safe_empty,
    sh_fixed_cap_append,
    sh_append_grow,
    sh_ordered_remove,
    sh_unordered_remove,
    sh_remove_range,
    sh_slice_first_empty,
    sh_slice_last_empty,
    sh_slice_swap_oob,
    sh_slice_split_at,
    sh_bitset_int_ops,
    sh_enum_array_index,
    sh_enum_switch_oob,
    sh_union_assert_wrong,
    sh_any_assert_nil,
    sh_any_assert_ok_false,
    sh_union_assert_ok_false,
    sh_make_slice_negative,
    sh_make_map_negative,
    sh_reserve_negative,
    sh_resize_negative,
    sh_uint_index_huge,
    sh_len_nil_containers,
    sh_soa_make_negative,
    sh_nil_proc_field_call,
]

SLICE_SHAPES = (sh_slice_first_empty, sh_slice_last_empty, sh_slice_swap_oob, sh_slice_split_at)
UTF8_SHAPES = (sh_rune_index,)


def gen_program(seed):
    return Gen(seed).gen()


# -- differential harness -----------------------------------------------------

def exit_class(rc):
    if rc in ("timeout", "build-fail", "oserror"):
        return rc
    if rc == 0:
        return "ok"
    if rc == 1:
        return "trap"
    if rc in (-4, -6, -8):
        return "trap"
    if rc == -11:
        return "segv"
    if isinstance(rc, int) and rc < 0:
        return "signal%d" % (-rc)
    return "exit%d" % rc


def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return (p.returncode, p.stdout, p.stderr)
    except subprocess.TimeoutExpired:
        return ("timeout", b"", b"")
    except OSError as e:
        return ("oserror", b"", str(e).encode())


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


def signature(res):
    if res[0] == "build-fail":
        return ("build-fail",)
    return (exit_class(res[0]), res[1])


def classify(res):
    d, s = res["direct"], res["ssa"]
    if signature(d) == ("build-fail",) and signature(s) == ("build-fail",):
        if "oracle" in res and res["oracle"][0] != "build-fail":
            return ("oracle-diff", "odinc rejects, oracle accepts")
        return ("invalid", None)
    if d[0] == "build-fail" or s[0] == "build-fail":
        return ("diverge", "one odinc backend failed to build")
    if d[0] == "timeout" or s[0] == "timeout":
        return ("timeout", None)
    # odinc backends must agree...
    if exit_class(d[0]) != exit_class(s[0]) or d[1] != s[1]:
        return ("diverge", "direct vs ssa")
    if "oracle" in res:
        o = res["oracle"]
        if o[0] == "build-fail":
            return ("oracle-diff", "oracle rejects, odinc accepts")
        if o[0] == "timeout":
            return ("oracle-diff", "oracle timed out")
        if exit_class(o[0]) != exit_class(d[0]) or o[1] != d[1]:
            return ("oracle-diff", "odinc vs oracle")
    return ("clean", None)


def one_seed(seed, opts, workdir):
    src = os.path.join(workdir, "seed_%d.odin" % seed)
    with open(src, "wb") as f:
        f.write(gen_program(seed).encode())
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
    kind, detail = classify(res)
    return (seed, kind, detail, res)


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else b"<missing>"), (lb[i] if i < len(lb) else b"<missing>")
    return None


def report(seed, kind, detail, res, keep):
    shape = SHAPES[seed_shape(seed)].__name__
    print("seed %d [%s]: %s%s" % (seed, shape, kind.upper(), " (%s)" % detail if detail else ""))
    names = [v for v in ("direct", "ssa", "oracle") if v in res]
    for vn in names:
        if res[vn][0] == "build-fail":
            print("  %-6s build-fail: %r" % (vn, res[vn][2][-500:]))
            continue
        code, out, err = res[vn]
        print("  %-6s exit=%r class=%s lines=%d%s" % (
            vn, code, exit_class(code), len(out.splitlines()),
            "" if code == 0 else " stderr=%r" % err[-200:]))
    ref = "direct" if "direct" in res else names[0]
    for vn in names:
        if vn == ref:
            continue
        a, b = res[ref], res[vn]
        if a[0] == "build-fail" or b[0] == "build-fail":
            continue
        if exit_class(a[0]) != exit_class(b[0]):
            print("  %s vs %s: class %s vs %s" % (ref, vn, exit_class(a[0]), exit_class(b[0])))
            continue
        diff = first_diff_lines(a[1], b[1])
        if diff:
            print("  %s vs %s: first stdout diff at line %d:\n    %s: %r\n    %s: %r" % (
                ref, vn, diff[0], ref, diff[1], vn, diff[2]))
    for vn in names:
        if res[vn][0] == "build-fail":
            out, err = b"", res[vn][2]
        else:
            _, out, err = res[vn]
        with open(os.path.join(keep, "seed_%d.%s.out" % (seed, vn)), "wb") as f:
            f.write(out if out else err)
    print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="bounds_diff_",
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
            report(seed, kind, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d diverged, %d oracle-diff, %d invalid, %d timeout (work dir %s)" % (
        done, opts.sweep, counts.get("clean", 0), counts.get("diverge", 0),
        counts.get("oracle-diff", 0), counts.get("invalid", 0), counts.get("timeout", 0), keep))
    bad = counts.get("diverge", 0) + counts.get("oracle-diff", 0) + counts.get("invalid", 0) + counts.get("timeout", 0)
    return 1 if bad else 0


# -- minimization -------------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l.strip() == "// pre"]
    fin = [i for i, l in enumerate(lines) if l.strip() == "// final"]
    workdir = tempfile.mkdtemp(prefix="bounds_min_",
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
        return len(set(signature(r) for r in res.values())) > 1

    if not fin:
        print("no `// final` marker: cannot minimize")
        return 1
    if not disagrees(text):
        print("the program does not diverge (or does not build): nothing to minimize")
        return 1
    # segments: header..first pre, each pre block, final..end (kept whole)
    head_end = starts[0] if starts else fin[0]
    head = lines[:head_end]
    blocks = []
    for i, st in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else fin[0]
        blocks.append(lines[st:end])
    tail = lines[fin[0]:]

    def rebuild(bs):
        body = []
        for b in bs:
            body.extend(b)
        return "\n".join(head + body + tail)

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
    prog = gen_program(seed)
    if opts.out:
        with open(opts.out, "w") as f:
            f.write(prog)
    else:
        sys.stdout.write(prog)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
