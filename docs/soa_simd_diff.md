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

The generator only emits what the reference accepts, which is narrower than
what odinc accepts (odinc is a superset for several of these; the differential
would classify such programs as oracle build failures):

- `transmute(T)x` is the only transmute form the reference parses; the
  comma form `transmute(T, x)` is an odinc extension.
- `v.x` / `v.xy` on a `#simd` value is rejected by the reference ("prefer
  simd.extract / swizzle"); lane reads use `simd.extract(v, <const>)` and
  `swizzle`.
- `v[i]` lane indexing is rejected by the reference; odinc accepts it.
- `for x in v` over a `#simd` value is rejected by the reference; the
  generator ranges over arrays of vectors instead.
- `swizzle` needs at least two indices, so one-lane vectors skip it.
- `#simd` lanes are not addressable storage in either compiler
  (`v[2] = ...`, `&v.x` are rejected), so lanes are only read; vectors are
  mutated whole.

Capacity is deliberately not compared: `cap` of an `#soa[dynamic]` after a
couple of appends is 4 under odinc and 8 under the reference (allocator
growth policy, not specified). The generated programs print `cap >= len`
instead of the raw capacity.

## Results

Sweep `0..49` after the merge fix: **50 clean, 0 diverged, 0 invalid**.
Sweep `0..9` before it found the one divergence below.

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| 2 | `for &e in h { e.n.q = 7 }` with `In :: struct { p: i32, q: i32, r: i32 }` and `V :: struct { n: In }`, `h: #soa[dynamic]V` | SSA's `for &v in #soa` write-back merge (`lower_soa_merge`) compares each leaf against the iteration snapshot with `bytes_differ`, which or-ed each chunk's xor word into the first chunk's `u64` accumulator using the narrow chunk's type. A 12-byte leaf is compared as `u64` + `u32`; a change only in the leaf's second word (high half of the first chunk) was truncated away, the merge concluded "unchanged", and the write was dropped. Writes to the first word, the tail chunk, or several fields at once masked it. | `src/ir/lower_soa.odin` `bytes_differ` now folds each chunk to `xor != 0` and ors the booleans; e2e twins `soa_for_ref_nested_middle_field` (direct) and `soa_for_ref_nested_middle_field_ssa` |

The direct backend was correct for this shape (and matched the oracle), the
SSA backend was wrong: classified as "odinc wrong".
