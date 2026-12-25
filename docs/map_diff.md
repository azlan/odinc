# Map-operation differential sweep (`tools/map_diff_gen.py`)

A deterministic program generator plus differential harness for the map
implementation: the runtime's packed 64-byte cells, tombstones, rehash and
`uintptr` arithmetic on one side, and odinc's map lowering (the direct
emitter's inline lookup/insert paths and the SSA backend's calls into the
runtime helpers) on the other. Each seed produces exactly one Odin program (a
local splitmix64 PRNG, independent of Python's `random`), prints one hex line
per operation batch plus a final consolidated state line, and can be rebuilt
with either backend; any stdout difference between `-backend:direct`,
`-backend:ssa` and the official compiler is a finding.

## Usage

```sh
python3 tools/map_diff_gen.py --seed 205                 # print one program
python3 tools/map_diff_gen.py --seed 205 --out p.odin
python3 tools/map_diff_gen.py --sweep 0 --count 500 --jobs 2 \
    --oracle /home/server/code/Odin/odin                 # differential sweep
python3 tools/map_diff_gen.py --minimize p.odin          # ddmin a divergence
```

The sweep builds every program with both odinc backends (`ODINC_NO_CACHE=1`,
`-no-cache`, one build/run timeout each) and compares exit code and stdout;
with `--oracle` the official compiler also builds every program, so each seed
is classified as direct-vs-SSA, direct-vs-oracle and SSA-vs-oracle. A
divergence is re-run twice per binary before it is reported: a program whose
own output changes between runs is printed as FLAKY (undefined behavior in the
program, not a compiler difference) and kept for inspection. `--minimize`
removes `// op` blocks while the direct/SSA divergence persists.

## Coverage

Three maps per program, each with a random combination:

- `m1`, `m2`: `map[K]V` with `K` one of `int`, `u64`, `string`, a small struct
  `MK_S{a, b: u32}`, a distinct `MK_D :: distinct u64`, a union
  `MK_U :: union { u64, MK_S }`, a 12-byte `MK_P{a, b, c: u32}` or a 3-byte
  `MK_3{a, b, c: u8}`, and `V` one of `int`, a struct
  `MV_S{x: i64, y: u16, z: u16}` or 24-byte `MV_P{a, b, c: i64}`, a `string`,
  a `[]int` slice, a zero-sized `struct {}` or `u128`;
- `mm`: `map[K]map[int]int`, a map of maps.

The 12-byte key, 3-byte key and 24-byte value make the runtime's packed-cell
layout non-trivial (`elements_per_cell` 5, 21 and 2 with 4, 1 and 16 bytes of
padding per cell), which the offset arithmetic of both backends and of the
runtime has to agree on.

Operations, mixed per batch on one map:

- insert/update `m[k] = v`, compound `m[k] += c` (int values), `m[k1] = m[k2]`,
  re-insert after `delete_key` (tombstone reuse);
- lookup with comma-ok (`v, ok := m[k]`, also inside `if`), plain `m[k]`,
  `k in m`;
- `delete_key` (returned key and value folded; this Odin has no `ok` result,
  so `k in m` afterwards stands in for it), `clear`, `reserve` (0..257),
  `len`/`cap`/`m != nil`;
- bulk inserts of 5..260 entries (growth rehashes through several capacities),
  a churn cycle (insert, delete all, re-insert - tombstones and the backward
  shift path);
- iteration that only folds order-independent digests: `for k in m`,
  `for _, v in m`, sum/xor of per-entry hashes, a sorted list of key hashes
  (insertion sort of the collected hashes), and per-key lookups over a key
  pool array;
- map passed by value (digest through a copied header) and by pointer
  (insert/delete/reserve through `^map`), header copies (read-only), map
  literals, generic map parameters, `map_entry`, a map field of a struct
  (including `&h.m`), an array of maps, a distinct map type, indexing a
  map-valued call result, and zero keys;
- nested maps: storing a complete inner map, reading `mm[k][j]` through
  comma-ok, `&mm[k]` (nil for a missing key - the pointer is checked), inner
  `reserve`/`clear` through the pointer, inner delete, iteration and
  len/cap.

Every printed number is order independent because Odin's map iteration order
is unspecified (the hash seed derives from the allocation address, so the two
compilers - and two runs - order entries differently). The batch line is
`B<idx> <map> len=%d cap=%d dig=%016x obs=%016x`: `dig` is a sum/xor digest
over all entries (key hash combined with value hash, content-only - never an
address), and `obs` folds every lookup/delete/iteration result of the batch.
The final line prints all three digests and lengths; `delete` of every map and
a `DONE` line close the program so allocator accounting differences surface as
missing output or a nonzero exit.

## Determinism hazards found while building the generator

These are properties of Odin programs, not odinc bugs, and the generator
avoids them (they were each confirmed to vary run-to-run for one and the same
binary, under the official compiler as well):

- **Union map keys hash raw bytes, including padding.** With
  `union { u32, u64 }` the payload beyond the narrow member is uninitialized,
  and the default hasher hashes the whole key struct: the same binary prints
  different results on different runs. Union keys are only usable when every
  member covers the payload (all 8-byte members here), and the generator
  builds them through a zeroed variable.
- **The zero union must never be a map key.** `m[MK_U{}] = 1` hashes with the
  tombstone bit set: iteration skips the entry (its slot looks deleted) while
  `k in m` and `m[k]` still match it, so `len(m) == 1` but a range yields 0 or
  1 entries depending on the seed - under the official compiler alone
  (`uzero` probe: 29 of 60 runs missed it). The generator uses a nonzero
  union for the zero-key op.
- **Mutating through a copied map header leaves `len` stale.** `c := m;
  c[k] = v` grows the shared storage while `m.len` stays behind; a later
  growth rehashes `src.len` entries and drops the extra one - in iteration
  order, so the lost key differs per run under both compilers. The generator's
  header-copy op only reads.
- **`&m[missing]` is nil** in both compilers, so `p^` on it is a null
  dereference (both crash). The generator checks `p != nil` first.

## Oracle oddities and conformance notes (not odinc map bugs)

- **Chained index on a missing outer key crashes the reference compiler.**
  `mm[missing][j]` (or `ma[missing][j]` for an array-valued map) segfaults
  under the official compiler, while odinc returns the zero value. The
  reference evidently reuses the nil address of `&mm[k]` for the chained read.
  The generator only reads inner elements through comma-ok, and odinc's direct
  and SSA backends agree on returning the zero value.
- **`u64{}` as a zero literal** is accepted by the reference and rejected by
  odinc ("unknown struct type 'u64'"); the generator spells zeros per type
  instead. A small sema conformance gap, not map-specific.
- **`cap()` on a slice** was accepted by odinc and rejected by the reference;
  fixed in the over-acceptance round (2026-12-25).

## Results

- Final revision, sweep `0..499` (500 seeds, jobs 2, `--oracle`):
  **500 clean, 0 diverged, 0 INVALID, 0 FLAKY** - direct, SSA and the
  official compiler agree on exit code and stdout for every seed.
- An earlier revision (before the padded-cell/field ops) swept the same
  range with the same result: 500 clean.
- Determinism audit: 42 of the kept seeds (every 12th) rebuilt and re-ran
  each binary 3 times; all outputs were identical (the generator's programs
  have no run-to-run variance, which the order-independent digests are
  designed to guarantee).

## Divergences found and fixed

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| 7 | `mp: map[int]MV_P` (24-byte value); `fmt.println(mp[2].a)` after any insert | SSA: a chained field/element read through a map index used the plain address form of `m[k]`, which is deliberately null for a missing key (the `&m[k]` rule), and loaded the field through the null address (`<nil>` or a crash; the direct backend returns the zero value) | `src/ir/lower.odin` `lower_chained_base_addr` guards the address with a zeroed temp for `.Field`/`.Index` bases; e2e `map_index_field_missing` |
