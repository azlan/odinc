# Iteration differential sweep (`tools/iterator_diff_gen.py`)

A deterministic program generator plus differential harness for Odin's
iteration lowerings: interval ranges, classic stepped `for` loops,
collection loops, and iterator procedures - the paths that desugar
differently in the direct emitter and the SSA backend. Each seed produces
exactly one Odin program (a local splitmix64 PRNG), prints observable
values only (counts, sums, last values, call counters - never addresses,
never map order), and can be rebuilt with either backend; any stdout or
exit-code difference between `-backend:direct`, `-backend:ssa` and the
official compiler is a finding.

## Usage

```sh
python3 tools/iterator_diff_gen.py --seed 205            # print one program
python3 tools/iterator_diff_gen.py --seed 205 --out p.odin
python3 tools/iterator_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --oracle /home/server/code/Odin/odin                 # differential sweep
python3 tools/iterator_diff_gen.py --minimize p.odin     # ddmin a divergence
```

The sweep builds every program with both odinc backends
(`ODINC_NO_CACHE=1`, `-no-cache`, one build/run timeout each) and compares
exit code and stdout; with `--oracle` the official compiler also builds
every program, so each seed is classified as direct-vs-SSA,
direct-vs-oracle and SSA-vs-oracle. A divergence is re-run twice per
binary before it is reported: a program whose own output changes between
runs is printed as FLAKY and kept for inspection. `--minimize` removes
`// op` batches while (direct-vs-SSA or direct-vs-oracle) divergence
persists.

## Oracle probing (shape families)

These were established against the official compiler before generating
(2026-12-25); the generator only emits accepted, deterministic shapes:

- **There is no `step` clause in Odin ranges.** `for i in a..<b step k`
  is a syntax error in the reference. The interval counter increments by
  1; the lower bound is evaluated once, the upper bound expression is
  re-evaluated on every condition check (and, for `..=`, not once more
  after the last iteration - the oracle's wrapping check exits first).
  Stepped iteration is generated as classic `for i := lo; i < hi; i += k`
  loops, including negative, huge and proc-computed steps.
- **Constant intervals must be non-empty ascending** (`5..<0`, `0..<0`
  are "Invalid interval range"); empty/descending ranges appear only
  through variables, where the condition simply fails at entry.
- **Binding order is value first, index second**: `for v, i in coll`.
  For strings the index is the byte offset (multibyte and invalid-UTF-8
  bytes included; invalid bytes decode as RuneError with width 1).
- **Loop variables are immutable**; collection elements are write-through
  only as `for &v in` / `for &v, i in`. `for v, &i` is rejected for
  slices, arrays and iterators alike.
- **No closures**: proc literals cannot capture locals (`Undeclared
  name`), so iterator state lives in globals or `^struct`/`^int`
  parameters, exactly like the standard library's iterators.
- **Reslicing/appending the collection inside the body does not change
  the element count** (the header is sampled per element through the
  variable, but the loop bound uses the length at entry for plain
  slices - see batch `reslice`); dynamic arrays re-read after appends
  through calls in the body (existing e2e `range_dynamic_header_reread`).
- **cstring operands cannot be iterated** and **`&v` on an iterator
  result is rejected** ("The element variable ... cannot be made
  addressable") - both were over-accepted by odinc; see fixes below.
- **Labels are proc-scoped in the reference**: a second `outer:` label in
  the same proc is a duplicate-label error there, while odinc permits
  them. The generator uses unique labels per batch and documents the gap
  below rather than emitting oracle-rejected programs.
- `for v in m` over a map binds the **key**; `for k, v in m` binds both.
  Map batches only print order-independent reductions (sums, counts,
  xor folds) plus a fixed-order re-lookup.

## Coverage

Each program runs 12-17 batches (`// op` blocks) sharing globals; every
batch prints its own line plus a folded `G_obs` checksum line at the end.

- **int ranges**: const/var/struct-field/slice-element/pointer-deref
  bounds, inclusive and exclusive, negative bounds, runtime-empty and
  runtime-descending var ranges; widths `int`, `i64`, `i32`, `u8`
  (250..=255 wrap), `i8` full span, `u16` to 65535, `u32`, `uint`,
  `u64` up to `2^64-1`.
- **float ranges**: `f32`/`f64`, inclusive and exclusive, fractional
  (.25/.5/.75) and negative bounds, var bounds that can be empty -
  the inclusive/`..=` shapes are where the count-guard bug lived.
- **side-effecting bounds**: a saturating `bound_hi(cap)` proc counts
  every read (also via `bound_lo()` for the low bound, read once);
  bounds mutated from the body via the variable or a `^int` alias,
  with break guards.
- **enum ranges**: type iteration, `A..=C`/`A..<C` over a gap enum
  (`A=0, B=2, C=5` - the counter walks the underlying integers), var
  enum bounds.
- **classic fors**: `+=`/`-=` steps, zero step guarded by break, huge
  steps, `i += step_next()` proc posts, `for cond_probe(n)` side-effect
  conditions, bounds mutated inside the body.
- **collections**: arrays, slices, subslices, `[dynamic]int` (incl.
  append during iteration), byte arrays and strings (value, value+index,
  `&value`, `&value+index` forms; element writes during plain iteration
  through an index alias), maps (order-independent folds + sorted
  re-reads), `bit_set[Color]`, enum types.
- **iterators**: global-counter (resume-across-loops), `^int` and
  `^St` state, internal limits, Fibonacci state, slice iterators that
  mutate elements and one that reslices mid-iteration, three-result
  iterators (1 and 2 loop vars), struct-valued iterators, proc-valued
  (`f := it_ptr`) iterators, partial consumption then resume with the
  same state.
- **control**: break/continue modifiers, uniquely-labelled outer
  breaks/continues, `defer` in loop bodies, early `return` from a helper
  driving an iterator, shadowed loop variables, `#unroll` (plain and
  laned `#unroll(2|3) for v, i, lane`), init-statement ranges
  (`for n := 3; i in ...`), nested range-in-range, iterator-in-range
  and range-in-iterator loops with independent state, and nested loops
  sharing one iterator state.

## Divergences found and fixed

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| - | `for v in -1.5..=1.5` visited 3 of 4 values (also `-0.25..=2.75` var bounds) | parser2 desugar bounded inclusive ranges by an iteration count `idx < int(end) - int(low) + 1`, truncating both float bounds separately; negative/fractional lows miscounted (direct and SSA agree, both differ from the oracle) | `src/parser2/lower_stmt.odin`: hidden `__range_done_` flag set in the post statement when the counter reaches the end temp - the oracle's wrapping check - replacing the count guard; e2e `range_float_inclusive_last` (direct+SSA twins) |
| - | `for r in cstring_var` iterated runes | sema `For_Iter` treated CString like String; the reference rejects cstring operands (only string/string16 iterate as text) | `src/sema/sema.odin`: reject single-valued cstring/^cstring/distinct-cstring operands with the reference diagnostic; e2e `expect_reject iterate_cstring` |
| - | `for &v in it()` bound a copy | the multi-result iterator path never checked `iter_ref`; the reference rejects addressable bindings on iterator results | `src/sema/sema.odin`: reject `&` element/index bindings on iterator results; e2e `expect_reject iterate_ref_result` |

## Oracle oddities / conformance notes (not generated)

- **Duplicate labels**: the reference scopes labels to the proc (a
  second `outer:` anywhere in the proc is an error); odinc scopes them
  per loop and accepts. Pre-existing sema gap, unrelated to backends;
  the generator uses unique labels.
- **Returning a compound-literal slice** (`return []int{7, 8, 9}`) is
  rejected by the reference's escape check and accepted by odinc.
  Iteration over call-result slices in the generator goes through
  named globals instead.
- **Slice literals as a `for` range operand** (`for v in []int{1,2,3}`)
  are a syntax error in the reference parser and accepted by odinc's
  parser2. The generator binds literals to variables first.

## Results

- Oracle probing (18 shape families, direct vs SSA vs oracle): the float
  inclusive-range truncation above, plus two over-acceptances (cstring
  iteration, `&v` on iterator results) - all fixed. Everything else
  agreed, including bound re-read counts, narrow-type wrapping at
  `u8(0)..=255` / `i8(-128)..=127` / `u64` near `2^64-1`, reslice/append
  during iteration, and enum-gap ranges.
- Sweep `0..399` (400 seeds, jobs 2, `--oracle`, with the float fix):
  **400 clean, 0 diverged, 0 INVALID, 0 FLAKY** - direct, SSA and the
  official compiler agree on exit code and stdout for every seed. (This
  sweep ran with the map batch's key order unshuffled; the shuffle is
  the only generator change since.)
- Confirmation sweep `400..599` (200 fresh seeds, final generator +
  binary including the sema rejects): **200 clean, 0 diverged**.
- Determinism audit: 36 kept binaries from the confirmation sweep
  (every 17th seed x 3 compilers) re-ran 3 times each; all outputs
  identical.
- Full suite (`ODIN_ROOT=... ODINC_NO_CACHE=1 TMPDIR=/var/tmp
  E2E_JOBS=2 ./tests/run.sh`): first run 1792 ok / 3 failed. Two were
  this sweep's own fallout and are fixed: `unroll_cstring` (the new
  plain-cstring reject pre-empted the `#unroll` diagnostic; the reject
  now defers to it for unrolled loops) and `for_string_ssa` (its
  `cstr_sum` case encoded odinc's previous cstring-iteration
  over-acceptance; the case is removed - the reference rejects the
  shape). The third is the load-flaky `check_bst_under_150ms` gate
  (329 ms under a load average of ~15 from parallel sessions;
  standalone best-of-5 on the same loaded box: 210-350 ms).
