# Composite-literal differential sweep (`tools/literal_diff_gen.py`)

A deterministic program generator plus differential harness for composite
literals and value initialization: struct/array/slice/map/dynamic literals
in every position the reference accepts, sparse indexed forms, empty
literals, distinct/named literal types, unions, `#soa` literals, matrix
literals, constants and globals built from literals, and `inc()` counter
probes that expose element evaluation order. Each seed produces exactly
one Odin program (a local splitmix64 PRNG, independent of Python's
`random`) whose printed values are only initialized data, lengths and
booleans. The sweep builds every program with `-backend:direct` and
`-backend:ssa` (`ODINC_NO_CACHE=1`) and, with `--oracle`, with the
official compiler; it compares exit code and stdout and classifies each
seed as clean, DIVERGE (the two odinc backends disagree - a bug
candidate), ORACLE-DIFF (both odinc backends agree but the oracle
disagrees), INVALID (no compiler accepts the program), or TIMEOUT.
`--minimize` removes `// op` blocks while a direct/SSA divergence
persists.

## Usage

```sh
python3 tools/literal_diff_gen.py --seed 205                 # print one program
python3 tools/literal_diff_gen.py --seed 205 --out p.odin
python3 tools/literal_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --oracle /home/server/code/Odin/odin                     # differential sweep
python3 tools/literal_diff_gen.py --minimize p.odin          # ddmin a divergence
```

## Coverage

Per program: 6--9 randomized `// op` blocks in `main` (each in its own
braced scope with op-unique names), package-level helpers, a global and
constants initialized from per-seed literals. 40 op kinds:

- structs: positional (full), keyed subsets, out-of-order keys, `T{}`
  against a zero variable, nested literals explicit and bare-brace
  elided (`Outer{inner = {a = 5}, arr = {2 = 9}}`), structs in arrays
  (explicit and bare rows), in slices, in map values (bare `{x = 7}`
  values), and in proc arguments/returns (`take_p({x = 3})`,
  `return {x = v}` helpers);
- arrays: full positional, sparse indexed `[i] = v` in shuffled index
  order, `[?]T` inferred lengths (positional and sparse), multi-dim
  rows bare and indexed, assignment forms `x = {...}` / `x = {}`;
- slices: `[]T{...}` literals and mutation/aliasing, empty `[]T{}`
  (nil in the reference), slice-of-struct and slice-of-slice literals
  with bare elided rows (`[3][]int{{1, 2}, {}, {9}}`);
- dynamics and maps under `#+feature dynamic-literals` (`[dynamic]T`,
  `map[K]V`), appending after the literal; fixed-capacity
  `[dynamic;N]T` literals (no flag needed) positional, sparse-indexed
  (length is max index + 1) and empty, with `cap` printed (it is the
  declared N);
- distinct types (`distinct P`, `distinct [3]int`, `distinct []int`,
  `distinct [dynamic]int`, `distinct map[int]int`) and named
  array/slice types, enum arrays with `.Member` shorthand, `bit_set`
  literals queried with `card()`, union construction `U(v)` for each
  variant kind, bare `{...}` union values, matrix literals and
  anonymous-struct literals;
- `#soa [N]T`, `#soa []T` and `#soa [dynamic;N]T` literals, `#soa
  [dynamic]T` built by append, recursive structs with
  `&Node{...}` address-of-literal, string/slice/pointer fields,
  padded structs, `Holder` copy sharing of slice/dynamic interiors;
- evaluation order: `inc()` counters as elements of keyed structs,
  sparse arrays and nested literals (the reference evaluates in
  source order); literal-vs-assignment equivalence (same value built
  both ways, compared with `==`).

## Results

Sweep `0..399` (400 seeds, jobs 2, `--oracle`, 2026-12-25): **400 clean,
0 diverged, 0 oracle-diff, 0 invalid, 0 timeout** - direct, SSA and the
oracle agree on stdout and exit code for every seed. The first 20-seed
bring-up sweep found the four divergences below (plus one generator bug:
a duplicate sparse index, and `len()` on a bit set, which the oracle
rejects - see the last row); after the fixes a 100-seed sweep was
90 clean + 10 oracle-diff (all the `len(bit_set)` generator shape), and
with the generator switched to `card()` the 400-seed sweep is clean.

## Divergences found and fixed

| shape | root cause | fix |
|-------|------------|-----|
| `[]int{} == nil` was `false` under `-backend:ssa` (direct and oracle: `true`) | SSA array-to-slice conversion kept the empty temporary's address as the slice data pointer | `src/ir/lower.odin`: a zero-length array-to-slice conversion uses a nil data pointer |
| keyed struct / sparse array elements with side effects evaluated in declaration/index order in both backends; the oracle uses source order (`P{z = inc(), x = inc(), y = inc()}` gives `x=2, y=3, z=1`) | sema checked keyed fields in declaration order into field slots and neither backend had an evaluation order for literals | `src/sema/sema.odin`: `struct_literal_keyed_rec` and `check_keyed_array_literal` record `arg_order` (source index -> slot) when every element maps to one slot; `src/backend/x64/module_emit.odin` (`emit_struct_literal`, `emit_array_literal`, `emit_soa_literal`) and `src/ir/lower.odin`/`lower_soa.odin` iterate it. Fixed-capacity dynamic length is now the max given index in either order. Range designators filling several slots keep the natural order (one evaluation, order unobservable between the filled slots) |
| `e: U = {x = 214}` (bare literal against a union) rejected with `unknown struct type ''` | the struct-literal path only took the expected type for struct/map/matrix/`any` expectations, never a union | `src/sema/sema.odin`: an untyped `{...}` against a union trial-checks each variant with muted diagnostics and retargets to the unique match; zero/several matches are errors, mirroring the reference |
| `len(bit_set[E])` accepted, returning the bit count (`4` for both `{A, D}` and `{}`) | an explicit `len` special case for bit sets in the checker | `src/sema/sema.odin`: rejected like the reference (`'len' is not supported ..., did you mean 'card'?`); the generator uses `card()` |

Regression coverage: the `literal_empty_slice_nil` and
`literal_eval_order` e2e cases and their SSA twins, the
`literal_union_bare` twins, and the `literal_len_bit_set`
`expect_reject` case in `tests/e2e.sh`.

## Oracle rejects (probed first; not generated)

- partial positional array/struct literals (`[5]int{2, 3}`, `P{1}`) -
  keyed subsets and sparse indexed forms are the legal spellings;
- duplicate structure fields / array indices, and mixing indexed with
  positional array elements;
- `..` / `...` spread elements inside compound literals (syntax
  error): spread exists only as the variadic call form `f(..slice)`,
  which the generator does exercise (`sum_all(..[]int{1, 2})`);
- dynamic/map compound literals without `#+feature dynamic-literals`
  (fixed-capacity `[dynamic;N]T` literals need no flag);
- sparse indexed `#soa [N]T` literals, and `#soa [dynamic]T{...}` as a
  compound literal (build by append instead);
- `E{1}` enum compound literals and `DS{5}` distinct-scalar literals
  with fields (use the conversion `DS(5)` / member shorthand);
- `len()` on a bit set (see above) and returning a slice literal
  `return []int{...}` (escape-analysis rejection in both compilers;
  the generator returns it only into a local).

## Full suite

`./tests/run.sh` (2026-12-25, `ODINC_NO_CACHE=1`, `E2E_JOBS=2`): unit
packages all pass except the pre-existing
`llvm.test_emit_llvm_scalar_corpus` failure (`opt` rejects the emitted
shift IR - unrelated to this change). E2E: 1791 ok, 1 failed -
`check_bst_under_150ms` at 392 ms under heavy concurrent load (load
average ~15 from other sessions' sweeps); standalone best-of-5 on the
same machine shows the same 0.28--0.74 s noise for both the pre-change
main binary and this branch's binary, so the gate failure is
environmental. The new `literal_*` twins pass under both backends.

## Notes

- Empty `[]T{}`, `[dynamic]T{}` and `map[K]V{}` literals are nil in the
  reference (len 0, `== nil` true); a zero bit set / zero struct is
  equal to its `{}` literal.
- A sparse fixed-capacity dynamic literal's length is one past its
  highest given index, with zero-filled holes.
- `cap` of a `[dynamic]T{...}` literal is allocator-dependent and is
  never printed; `cap` of a `[dynamic;N]T` literal is the declared N.
