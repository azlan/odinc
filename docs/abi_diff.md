# Aggregate-ABI differential sweep (`tools/abi_diff_gen.py`)

A deterministic program generator plus differential harness for passing and
returning AGGREGATES BY VALUE through the Odin calling convention -- the
family of shapes where the direct and SSA backends can silently disagree
(register classes, hidden return pointers, padding, small-struct-in-register
rules). Each seed produces exactly one Odin program (a local splitmix64 PRNG,
independent of Python's `random`); the program prints every result leaf as
hex, folds it into a running hash and ends with a `state` line, so any
miscompile shows as a stdout difference between `-backend:direct`,
`-backend:ssa` and the official compiler.

## Usage

```sh
python3 tools/abi_diff_gen.py --seed 7                     # print one program
python3 tools/abi_diff_gen.py --seed 7 --out p.odin
python3 tools/abi_diff_gen.py --sweep 0 --count 800 --jobs 2 \
    --oracle /home/server/code/Odin/odin                    # 3-way differential
python3 tools/abi_diff_gen.py --minimize p.odin --oracle ... # ddmin a divergence
```

The sweep builds every program with both odinc backends (`ODINC_NO_CACHE=1`,
`-no-cache`, one build/run timeout each) and, with `--oracle`, with the
official compiler; it compares exit code and stdout and classifies each
divergence by which side matches the oracle (`ssa-wrong`, `direct-wrong`,
`shared-wrong`, `all-differ`), keeping the programs under `--keep` (default: a
fresh directory under `$TMPDIR`). `--minimize` removes `// op` blocks while the
program keeps its original classification, and writes the smallest reproducing
program.

## Coverage

Every program declares ten aggregate types and a family of procedures over
them, all deterministic per seed:

- `S0`: a small struct of 1-3 mixed scalar fields (`u8..u128`, `i8..i128`,
  `f16/f32/f64`, `bool`, `^u32`);
- `S1`: a struct NESTING `S0` plus scalars;
- `U0`: a `struct #raw_union` whose members have different payload sizes
  (`u8/u32/f64/u128/i16/[4]u8`, three of them);
- `S2`: scalars, an inline fixed array and an `U0` field;
- `S3`: a wide struct with a forced `i128/u128`, a forced `f16`, and random
  extras;
- `A0 :: [3]S0` and `A1 :: [4]<scalar>`: fixed arrays by value;
- `TU0 :: union { u32, u64, S0 }`: a tagged union (tag + payload);
- `D0 :: distinct S1` and `D1 :: distinct u64`: distinct types.

The sizes therefore span one to several eightbytes, mixed INTEGER/SSE
eightbytes, padding-only gaps, exactly-16-byte, and memory-class (>16 bytes)
aggregates.

Per type: `dump_T` (prints every leaf -- 128-bit values as two hex words, floats
as their exact bit pattern, bools as 0/1, pointers as their pointee so ASLR
cannot leak into the output), `id_T` (identity by value), `mut_T` (copy, mutate
one field, return).  Then `pair_T` (two aggregates in, two out),
`mix_T` (aggregate + scalar in, three mixed results out), `mm` (two different
aggregates plus scalars in, two aggregates plus scalars out) and `many` (five
parameters, five results, register pressure).

Each program then calls through every mechanism:

- direct calls (`id_T(v)`, `id_T(T{...})` with a composite literal),
- proc values (`pv := id_T; pv(v)`),
- polymorphic procs (`poly_id :: proc(x: $X) -> X`, `poly_swap` returning the
  pair swapped),
- multiple returns mixing aggregates and scalars (`pair_T`, `mix_T`, `mm`,
  `many`),
- nested calls (`id_T(mut_T(v))`), struct-field arguments (`v.inner`), array
  element arguments (`v_A0[1]`), pointer dereference arguments (`pp^`),
- distinct-type conversions, tagged-union construction and round trips.

Every result is dumped and folded into `acc`, and the final line
`state <hex>` is the whole-program digest.

## Results

With the generator at this revision, `--sweep 100 --count 900 --jobs 2
--oracle /home/server/code/Odin/odin` is **900 clean, 0 diverged, 0 INVALID, 0
TIMEOUT** (2026-12-23), and seeds `0..99` are clean as well: **1000 seeds
agree** across `-backend:direct`, `-backend:ssa` and the official compiler on
exit code and stdout. The oracle is consulted for every seed (not only
diverging ones), so the three-way agreement is the sweep result itself.

The defer-in-named-result divergence below was found by the hand-written e2e
program (`aggregate_abi_by_value`), not by the generator: the generator does
not emit `defer` (the operand generator's extension covers scalar defers).

## Divergences found and fixed

### Named aggregate result mutated by `defer` (SSA)

The e2e program `aggregate_abi_by_value` found (now pinned by the dedicated
twin `named_aggregate_result_defer`):
`f :: proc(x: S) -> (r: S) { r = x; defer r.a += 1; return }` returned the
post-defer value under `-backend:ssa` while the direct backend and the oracle
both return the value from the return statement. The reference semantics is
explicit ("Assignments to named return values within 'defer' will not affect
the value that is returned", an error the oracle prints for
`defer r = ...`), and it holds for scalars too (`k :: proc(n: u64) -> (r: u64)
{ r = n; defer r *= 3; return }` returns `n` everywhere), so the SSA backend
was the only implementation applying the deferred update.

Root cause: in `src/ir/lower.odin`'s `.Return` lowering, the register-class
aggregate path returned the ADDRESS of the named result after emitting the
defers, so the backend loaded the return registers from the mutated local.
The sret/multi-result path was already correct (it fills the caller buffer
before the defers and only syncs the local so defers can read it).

Fix: when defers are pending, snapshot the named result into a fresh slot
before running them and return the snapshot; the same snapshot applies to an
unnamed result returned from a local a defer mutates (`h :: proc() -> S { x :=
S{5, 6}; defer x.a += 1; return x }`). e2e twins
`named_aggregate_result_defer` (direct and SSA), IR interpreter case
`defer_aggregate_named_result`, and the e2e `aggregate_abi_by_value` program
covers the same rule alongside the other by-value shapes.

## Notes

- Some procedures cannot lower in SSA and run on the direct path by design
  (f16/SSEUP signatures, runtime helpers; see `docs/abi_corpus.md`). The
  differential still checks the ABI boundary between an SSA caller and a
  direct-emitted callee, and everything the SSA backend does lower natively is
  checked natively.
- The generator's output only prints deterministic values: pointer fields are
  printed as their pointee (never the address), floats as exact bit patterns,
  and every value is a pure function of the seed.

## Notes on the reference compiler

- The reference rejects `main :: proc() -> int`, which several odinc e2e
  cases use; the generator emits `main :: proc()` so the same program builds
  under all three compilers.
- The reference errors on `defer r = ...` for a named result (assignment to the
  whole result), though it accepts field updates like `defer r.a += 1`; the
  generator never emits that form.
- `docs/abi_round.md` records that the reference currently mismatches clang on
  9 i128 aggregate ABI cases while odinc matches clang. A divergence involving
  i128-heavy aggregates is therefore classified against the oracle with that
  in mind: the oracle is the arbiter of Odin-to-Odin behavior, but not of
  Odin-to-C behavior.
