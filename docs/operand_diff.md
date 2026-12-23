# Operand-handling differential sweep (`tools/operand_diff_gen.py`)

A deterministic program generator plus differential harness for the operand
width, endianness and slot-handling family of backend bugs. Each seed produces
exactly one Odin program (a local splitmix64 PRNG, independent of Python's
`random`), prints one hex line per expression, and can be rebuilt with either
backend; any stdout difference between `-backend:direct` and `-backend:ssa` is
a bug.

## Usage

```sh
python3 tools/operand_diff_gen.py --seed 205                 # print one program
python3 tools/operand_diff_gen.py --seed 205 --out p.odin
python3 tools/operand_diff_gen.py --sweep 200 --count 300 --jobs 2 \
    --oracle /home/server/code/Odin/odin                      # differential sweep
python3 tools/operand_diff_gen.py --minimize p.odin           # ddmin a divergence
```

The sweep builds every program twice (`ODINC_NO_CACHE=1`, `-no-cache`, one
build/run timeout each), compares exit code and stdout, and keeps the diverging
programs under `--keep` (default: a fresh directory under `$TMPDIR`). With
`--oracle` the official compiler also builds the program, so a finding can be
classified as "odinc wrong" or "oracle quirk" immediately: the report prints the
first differing line for direct vs SSA and, per backend, whether it matches the
oracle (ignoring the `card` column, see below). A program that fails to build
under *both* backends is reported as INVALID, never counted clean. `--minimize`
removes `// op` blocks while the direct/SSA divergence persists and writes the
smallest reproducing program.

## Coverage

Per program: two locals of five randomly chosen integer types (8/16/32/64/128
bits, signed and unsigned, endian-distinct variants `u16le/be`, `i32le/be`,
`u64le/be`, ...), a fixed array and a slice over it, a map with an integer key,
a map with an endian key, a dynamic array, a pointer into an array, a fixed
`#soa` array, a dynamic `#soa` array, a plain struct, and `bit_set` locals of
`{0..<8; u16le}`, `{0..<8; u16be}`, `{0..<16; u16be}`, `{0..<8}` (u8) and
`{0..<8; u32be}` plus bit-set fields in the `#soa`/plain structs, an array of
bit sets and a map of bit sets.

Operations mix, on every kind of location: arithmetic with immediates and with
other values (`+ - * / % & | ~ << >>`, division by nonzero constants, shift
counts below the width), comparisons against immediate edge values (`0`, `1`,
all ones, the sign bit, ...) and against other values, compound assignments,
conversions between any two types (both directions printed), stores of computed
expressions, if/else on a comparison, calls to same-typed helper procedures (so
operands are staged across the ABI), pointer-helper calls, and bit-set algebra
(`|`, `&`, `&~`, `-`, complement, membership, cardinality).

An extension pass follows with its own RNG stream (`Rng(seed ^ const)`), so the
classic program for a seed is unchanged and the extension is a deterministic
suffix. It declares a struct `X_R` (endian-distinct fields, a `u64` and a
big-endian bit set), a union `X_U` of `u8/u16be/u32/u64/u128/X_R`, an enum
`X_E`, an endian-backed enum `X_E16`, a tagged struct `X_TAGGED {e, u}`, the
distinct types `X_DA :: distinct u32be` / `X_DB :: distinct i16le` and a
`#soa` struct `X_ES` with `u64`/`u32be`/`i16le`/`u128` columns, plus helper
procedures and 10-17 randomized operations:

- multi-return and multi-assignment: `a, b := f()`, `a, b = f(b, a)`,
  named results with `defer`, comma-ok map lookup and a parallel swap;
- `defer` with early returns: a named result mutated by `defer`, a local
  result that must *not* see the deferred update, and a `defer` through a
  pointer parameter;
- slices of structs and arrays of structs by value: `[]X_R` and `[4]X_R`
  parameters, sub-slices, and field writes through the slice;
- pointer arithmetic and pointer-to-field writes: `&rs[i].f`, a pointer into a
  slice at a dynamic index, `[^]T` indexing and `uintptr` offset arithmetic;
- `any` boxing/unboxing: box a random integer type, an `X_R`, an enum and a bit
  set, then a type switch with a default and a comma-ok assertion;
- `#soa` at dynamic indices/columns: `soa[i].f` with runtime `i`, a column
  slice `soa[:].y`, a dynamic column choice between two same-typed columns,
  and a pointer to a column element (including a 128-bit column);
- unions through one slot: assign a random member (`u8`..`u128`, struct),
  assert it back, read the slot at `u8`/`u64` widths through cast pointers,
  overwrite the low byte and type-switch over every member;
- distinct types over endian bases: conversion to/from `u32be`/`i16le`,
  compound assignment, a distinct array and map;
- enum switches: an exhaustive switch, all fields of an endian-backed enum,
  and a switch on a tag that selects the union payload read back by assertion.

Every value is printed as `%016x` of both `u<width>(v)` and `u64(v)` (the latter
shows sign/zero extension), 128-bit values as high/low halves, bit sets as the
transmuted backing word plus `card`.

## Results

With the extended generator, sweep `0..1199` (1200 seeds, jobs 2) is **1200
clean, 0 diverged**. The sweep of the first 40 seeds before the union fix had
10 divergences, all the same bug.

The follow-up deep sweep of `1200..4999` (3800 seeds, jobs 2, `--oracle`) is
also fully clean: **3800 clean, 0 diverged, 0 INVALID, 0 TIMEOUT** (2026-12-23).
The harness only consults the official compiler for diverging seeds, so the
kept programs were afterwards compared against the oracle pairwise as well
(exit code and stdout, ignoring the `card` column): all 3800 are identical
under odinc and under the reference compiler, and since direct == SSA on every
seed the three agree everywhere.

Earlier: after the first-round fixes, sweep `200..999` (800 seeds, jobs 2) was
**800 clean, 0 diverged**. Those divergences were found by intermediate sweeps
of the first 60 seeds; seed numbers refer to the generator revision that found
them (the mapping is deterministic per revision and the tool was extended
during the sweep).

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| 200 | `bs: bit_set[0..<8; u16le]`; `bs - {4, 7}` | SSA lowered one-word bit-set `+`/`-` as integer add/sub instead of union/difference (two-word and memory sets were already correct) | `src/ir/lower.odin` `lower_binary` bit-set case; e2e `bit_set_one_word_algebra` |
| 228, 238 | `t: u16be = 0xe6cd; u := u128(t)` | scalar-to-pair conversion used the narrow value as the low word and shifted the high fill by 63 in the narrow type, leaving stale register bits | `extend_scalar_to_pair`; e2e `pair_extension_narrow` |
| 205 | `m := map[int]u128{1 = 1 << 127}; m[1] -= C` | sema's hand-built binary for map compound assignment left an untyped constant at its default one-word type, so the 128-bit pair forms lost its high half (direct: stale RDX; SSA: high word dropped) | `src/sema/sema.odin` map compound path; e2e `map_128_compound` |
| 0 (first 40-seed sweep) | `U :: union { u8, u128 }; u = u128(0x1122...ff00); w := u.(u128)` | the direct emitter's union conversion zero-filled its temp slot with RDX - the high word of a 128-bit source pair - before storing the source, so the stored union payload had a zero high word (assertion, comma-ok and type switch all read it back wrong; SSA and the oracle were correct) | `src/backend/x64/module_emit.odin` `emit_conversion` union path (zero with RCX); e2e `union_128_member` |

Follow-up from seed 205: with a *typed* one-word right operand (`m[1] += y`,
`y: u64`) the frontend is just as lax, and the direct emitter stored a stale
RDX as the pair's high word. `emit_pair_operand` now widens one-word operands
of a 128-bit binary (e2e `pair_narrow_operand`). The reference rejects those
programs ("Mismatched types in binary expression"); odinc accepting them is a
separate conformance gap, but an accepted program must never compute silently
wrong code.

## Oracle quirk (not an odinc bug)

`card()` on a bit set whose backing type is big-endian returns the byte-swapped
count in the reference compiler: `card({0, 1, 4})` of a
`bit_set[0..<8; u16be]` is 3 under odinc but 0x300 = 768 under the oracle
(the popcount keeps its per-byte lanes), and a u32be backing multiplies it by
2^24. odinc's count is the plain number of set elements, which is what the
language specifies; the differential harness therefore ignores the `card`
column when classifying against the oracle.
