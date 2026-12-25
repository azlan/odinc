# #soa / #simd layout differential sweep (`tools/soa_simd_diff_gen.py`)

A deterministic program generator plus differential harness for the
compiler's most layout-sensitive features: `#soa` column storage (split
fields, nested struct columns, column slices, element references) and
`#simd` vectors (swizzles, wide memory values, transmutes, per-lane ops).
Each seed produces exactly one Odin program with a local splitmix64 PRNG
(independent of Python's `random`), prints a hex digest of the whole state
after every mutation and a final per-field dump, and is compared across
`-backend:direct`, `-backend:ssa` and the official compiler: all three must
agree on stdout and exit code.

## Usage

```sh
python3 tools/soa_simd_diff_gen.py --seed 205              # print one program
python3 tools/soa_simd_diff_gen.py --seed 205 --out p.odin
python3 tools/soa_simd_diff_gen.py --sweep 0 --count 600 --jobs 2 \
    --oracle /home/server/code/Odin/odin                   # three-way sweep
python3 tools/soa_simd_diff_gen.py --minimize p.odin --oracle ... # ddmin
```

The sweep builds every program with both odinc backends (`ODINC_NO_CACHE=1`,
`-no-cache`, one build/run timeout each); with `--oracle` the official
compiler builds and runs every seed as well, so a clean sweep means all three
agree everywhere, not just direct vs SSA. Diverging programs are kept under
`--keep` (default: a fresh directory under `$TMPDIR`) with each compiler's
stdout next to them, and the report prints the first differing line plus
whether the oracle sides with one backend or agrees with neither. A program
that fails to build under every compiler is reported as INVALID and never
counted clean. `--minimize` drops whole `// op` blocks while the divergence
persists.

## Shapes

Per program:

- `V`: the `#soa` element struct, fields in a shuffled declaration order:
  `a: i32`, `b: f32`, `c: u8` always; `d: [2..4]{i16,u8,f32,i32}` (sometimes
  `#soa_split`, splitting the array into one column per lane); `n: In` (a
  small nested struct of 2-3 scalar fields, sometimes `#soa_split`); random
  extra `e: {u64,i64,u16,i8}` and `g: f64`; and sometimes `sv: FV/IV/BV` (a
  `#simd` field stored as a column).
- Four simd families, each with its own lane count from `{1, 2, 4, 8, 16}`:
  `FV :: #simd[N]f32`, `IV :: #simd[N]i32`, `BV :: #simd[N]u8` and
  `UV :: #simd[N]u32` (for shifts).
- `SVec :: struct { v: FV, tag: i32 }` for simd through struct fields and
  pointers.

`#soa` operations (a shuffled subset of 8-11 per program): append (single,
spread), element field arithmetic at a runtime index (`h[i].a`, array lanes,
nested fields, simd fields), column-slice reads/writes (`h[:].a`, `h[:].d`,
`h[:].sv`), value loops, `&` loops, pointer-to-`#soa` iteration (by value and
by `&`), fixed `#soa[N]` arrays, whole-element swap and assignment, element
pointers (`ep.a = ...`, `ep^`), helper procedures taking `#soa` by value and
by pointer, `make` + element copy, fixed-capacity `#soa[dynamic; 4]`, slices
(`h[1:]`), `#reverse` loops, and array-lane swizzle reads/stores
(`h[i].d.zyx = {...}`, `h[i].d.xz`).

`#simd` operations (5-7 per program): arithmetic between vectors, unary
`-`/`~`, constant lane extraction (`simd.extract`), `swizzle`, `shuffle`,
transmute round trips (vector <-> array, with an edited lane), stores/loads
through pointers and struct fields (including `&sf.v`), arrays of vectors
iterated by value and by `&`, per-lane shifts (`simd.shl/shr`), comparisons
(`==`, `!=`), and `#simd` columns of the `#soa` struct.

## Oracle-valid constructs only

The generator only emits what the reference accepts, which was narrower than
what odinc accepted (odinc was a superset for several of these; the differential
would classify such programs as oracle build failures). The 2026-12-25
over-acceptance round closed those gaps; the list below is kept as the
oracle-valid baseline:

- `transmute(T)x` is the only transmute form the reference parses; the
  comma form `transmute(T, x)` was an odinc extension — removed in the
  over-acceptance round (2026-12-25), as was `cast(T, x)`.
- `v.x` / `v.xy` on a `#simd` value is rejected by the reference ("prefer
  simd.extract / swizzle"); lane reads use `simd.extract(v, <const>)` and
  `swizzle`. odinc rejects them too since the same round.
- `v[i]` lane indexing is rejected by the reference; odinc accepts it no
  longer (same round, including through pointers).
- `for x in v` over a `#simd` value is rejected by the reference (and now
  by odinc too); the generator ranges over arrays of vectors instead.
- `swizzle` needs at least two indices, so one-lane vectors skip it.
- `#simd` lanes are not addressable storage in either compiler
  (`v[2] = ...`, `&v.x` are rejected), so lanes are only read; vectors are
  mutated whole.

Capacity is deliberately not compared: `cap` of an `#soa[dynamic]` after a
couple of appends is 4 under odinc and 8 under the reference (allocator
growth policy, not specified). The generated programs print `cap >= len`
instead of the raw capacity.

## Results

The finished generator (including `#soa` array-lane swizzle stores and
`#soa_split` array lanes) swept over seeds `0..599` - 600 programs, jobs 2,
each built and run by `-backend:direct`, `-backend:ssa` and the official
compiler: **600 clean, 0 diverged, 0 invalid** (2026-12-23). All three
compilers agree on stdout and exit code for every seed.

Earlier sweeps of earlier revisions of the generator (the seed-to-program
mapping is per revision and the tool was extended during the work):

- Revision 1 (after the merge fix, before the swizzle/split-array ops):
  seeds `0..49` **50 clean**; seeds `50..599` **550 clean, 0 diverged,
  0 invalid**.
- Revision 2 (adds the last two op families): sweep `0..599` found the two
  bugs below - 32 diverging programs, all one root cause each - plus 68
  INVALID programs. The INVALIDs were a generator artifact, not a compiler
  finding: the swizzle store emitted `-100..100` untyped literals for `u8`
  array lanes, which no compiler accepts. Fixed in the generator (per-type
  literals).

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| 2 | `for &e in h { e.n.q = 7 }` with `In :: struct { p: i32, q: i32, r: i32 }` and `V :: struct { n: In }`, `h: #soa[dynamic]V` | SSA's `for &v in #soa` write-back merge (`lower_soa_merge`) compares each leaf against the iteration snapshot with `bytes_differ`, which or-ed each chunk's xor word into the first chunk's `u64` accumulator using the narrow chunk's type. A 12-byte leaf is compared as `u64` + `u32`; a change only in the leaf's second word (high half of the first chunk) was truncated away, the merge concluded "unchanged", and the write was dropped. Writes to the first word, the tail chunk, or several fields at once masked it. | `src/ir/lower_soa.odin` `bytes_differ` now folds each chunk to `xor != 0` and ors the booleans; e2e twins `soa_for_ref_nested_middle_field` (direct) and `soa_for_ref_nested_middle_field_ssa` |
| 13 | `V :: struct { #soa_split d: [2]i16 }; h[0].d[1] = 7` (also plain `[4]int` element lanes, `ep := &h[1]; ep.d[0] = 3`, runtime element index) | the direct backend addressed a constant lane of an `#soa` element array by indexing a gather temp of the whole (multi-leaf) field: `h[0].d` materialized every lane into a temp, `[1]` indexed that temp, and the store never reached the columns (SSA and the oracle were correct). Runtime lanes already had a column-selecting path (`soa_dynamic_lane_addr`); constant lanes did not. | `src/backend/x64/module_emit.odin` `emit_lvalue_addr` `.Index`: a `#soa` element location whose final value lies inside one leaf is addressed in that leaf's column (`emit_soa_single_leaf_addr`); e2e twins `soa_split_lane_store` (direct) and `soa_split_lane_store_ssa` |

Both were "odinc wrong": for the first shape the direct backend matched the
oracle and SSA was wrong; for the second the direct backend was wrong and SSA
matched the oracle. After both fixes every saved diverging program from the
earlier sweeps (13, 14, 28, 172, 253, 261, 339, ...) agrees across the three
compilers.

The full `tests/run.sh` suite was green apart from the load-flaky bst timing
gate (standalone best-of-5 `odinc check tests/src/bst.odin`: 0.12 s against
the 150 ms gate).
