# Slice / dynamic-array differential sweep (`tools/slice_diff_gen.py`)

A deterministic program generator plus differential harness for slices,
dynamic arrays and fixed-capacity dynamic arrays. Each seed produces exactly
one Odin program (a local splitmix64 PRNG, independent of Python's `random`),
prints one digest line per operation, and can be rebuilt with either backend;
any stdout difference between `-backend:direct` and `-backend:ssa` is a bug,
and with `--oracle` the official compiler is a third opinion on every seed.

## Usage

```sh
python3 tools/slice_diff_gen.py --seed 12                 # print one program
python3 tools/slice_diff_gen.py --seed 12 --out p.odin
python3 tools/slice_diff_gen.py --sweep 0 --count 500 --jobs 2 \
    --oracle /home/server/code/Odin/odin                  # three-way sweep
python3 tools/slice_diff_gen.py --minimize p.odin         # ddmin a divergence
```

The sweep builds every program with `-backend:direct` and `-backend:ssa`
(`ODINC_NO_CACHE=1`, `-no-cache`, one build/run timeout each), compares exit
code and stdout, and keeps diverging programs under `--keep` (default: a fresh
directory under `$TMPDIR`). With `--oracle` the official compiler also builds
and runs every program, so each seed is classified immediately. A program
that fails to build under both backends is reported as INVALID, never counted
clean. `--minimize` removes `// op` blocks while the direct/SSA divergence
persists and writes the smallest reproducing program.

## Coverage

Per program one element category is chosen from `int`, a padded struct
`ST{a: i64, b: u8, c: i32}`, `string`, `u128` and a zero-sized struct `ZS`,
and the program contains:

- a `[dynamic]T` initialized nil / empty / with length and capacity, a
  `[dynamic; N]T` fixed-capacity array, a fixed `[M]T` array with a slice view
  of it, and optionally a made `[]T`;
- optionally a nested `[dynamic][dynamic]int`, a struct `H` holding a
  `[dynamic]int`, a `map[int][dynamic]int` and a `map[int][]T`;
- helper procedures for by-value and by-pointer passes of both a dynamic
  array and a slice, and per-type digest procedures.

Operations (each followed by a header-digest print of len, cap where the type
has one, the cap >= len invariant, the nil flag and an order-independent
element digest):

- dynamic arrays: append single / multiple / spread / self-spread
  (`append(&d, ..d[:])`), resize up and down, shrink, reserve, clear, pop,
  pop_safe, pop_front, ordered_remove, unordered_remove, remove_range, element
  reads and writes, header copies, `d[:]` views with writes, index / by-value
  / by-reference loops, delete + nil / delete + remake, passing by value and
  by pointer;
- fixed-capacity dynamic arrays: append within and beyond the capacity (the
  runtime drops what does not fit), spread that only partially fits, resize
  clamped to N, clear, loops;
- slices: make, slices of arrays and of slices at arbitrary bounds (full,
  empty at the front and the end, mid), re-slicing, header copies, writes
  through sub-slices (observed in the parent), pointer offsets and
  `&t[0] == &s[lo]`, `copy`, index / by-value / by-reference loops, by-value
  and by-pointer passes (the latter re-assigns the caller's header);
- a stale view across a non-reallocating append: `reserve` first, then a view
  is taken, then `append` (which cannot move the buffer), then the view is
  written and read - all defined, and the view is dropped before any later
  growth;
- nested dynamic arrays (inner append/resize/delete+remake, iteration),
  struct-held arrays through the field and through `^H`, map values appended
  through `&m[k]` and plain-slice map values that alias the array;
- an arena allocator (`mem.Arena`) passed to `make` for a dynamic array and a
  slice, with `delete` through the stored / explicit allocator.

## Defined-behaviour rules the generator follows

The oracle is the reference, and shapes that are undefined (or rejected) are
not emitted:

- **never append to a header copy that may grow**: growing a copy of a
  dynamic-array header reallocates and frees the buffer shared with the
  original, so a later `delete` of the original double-frees. The by-value
  helper only appends while `cap(w) > len(w)`.
- **never use a view after its dynamic array grew**: `reserve` first when a
  view must survive an append.
- **never `delete` a resliced header**: `delete(s)` frees `raw_data(s)`, which
  must still be the allocation's base pointer.
- `cap` is not supported for slices in this Odin version (only dynamic
  arrays, fixed arrays, maps, #soa and enums), so slice headers print len
  only; `insert`/`remove` are no longer builtin names (`ordered_remove`,
  `unordered_remove` and `remove_range` are used instead); `append` does not
  exist for plain slices.
- fixed-capacity dynamic arrays never grow past N (append drops, resize
  clamps) and are never `delete`d; they cannot be compared to nil.
- appending to a fixed-capacity array or a plain dynamic array is defined;
  all indices are taken modulo the runtime length, all slice bounds are
  clamped to the runtime length.

## Results

Three-way sweep `0..499` (500 seeds, jobs 2, `--oracle` for every seed): **500
clean, 0 diverged** - direct, SSA and the reference compiler agree on stdout
and exit code for every seed. The extension sweep `500..649` (150 seeds, with
the overlapping-copy op) is **150 clean, 0 diverged** as well.

Earlier runs (same generator family, before the fixes below): a 60-seed run was
clean after the fixes, and the first 240-seed run found one crash
(`append(&d, ..tmp)` over `[dynamic]ZS`).

### Divergences found and fixed

| minimized shape | root cause | fix |
|-----------------|------------|-----|
| `d: [dynamic]int; append(&d, 1)` -> `cap(d)` 4 vs oracle 8 | the inlined append growth in the direct emitter (plain and `#soa`) and the SSA lowering doubled from a minimum of 4; the official runtime grows a single append to `max(2*cap, 8)` (`2*cap + 8` for `#soa`) and a multi/spread append to `2*cap + max(8, count)`, and `reserve` is exact | `src/backend/x64/module_emit.odin` (`emit_append_expr`, `emit_soa_append`), `src/ir/lower.odin` (`lower_append_impl`), `src/ir/lower_soa.odin`; e2e `dyn_array_growth_capacity(_ssa)` |
| `d: [dynamic]ZS; append(&d, ZS{})` -> `cap(d)` 8 vs oracle 0 (`d == nil` false while `raw_data(d) == nil`) | a zero-sized element append must only bump the length: the runtime's `append_elem`/`append_elems` special-case `size_of(E) == 0` and never touch cap or allocate | both backends; e2e `zst_array_headers(_ssa)` |
| `append(&d, ..tmp)` over `[dynamic]ZS` crashed the direct binary (valgrind: `munmap(start/length)` uninitialised) | the zero-sized early path jumped to `append_done_label`, which sits immediately before the spread-release block, so it munmapped the never-initialised staged pointer | `emit_append_expr`, jump to `append_end_l` |
| `s := make([]ZS, 6)` -> `s == nil` false, `raw_data(s) != nil` | the allocation size used `max(size_of(E), 1)`, so a zero-sized make allocated `len` bytes; the runtime's zero-byte request returns nil without calling the allocator | `emit_make_expr` and `lower_make_impl` use the real element size for the request |
| `d: [dynamic]ZS; append(&d, ZS{}); d == nil` -> false | nil comparison of a slice/dynamic array/map header ORed data and len; the reference tests the data word alone | `emit_nil_header_comparison` and the SSA slice/string nil compare |

## Excluded shapes (oracle quirks and UB)

- `cap` of a slice: the oracle rejects it (`'cap' is not supported for '[]int'`),
  so the generator never asks for it. odinc rejected it too since the
  over-acceptance round (2026-12-25).
- `f == nil` on a `[dynamic; N]` fixed-capacity array: rejected by the oracle;
  odinc rejects it too since the same round (nil does not convert to
  fixed-capacity dynamic arrays in any position).
- `append(&m[k], a, b)` with a zero-sized element and a missing key: the
  oracle dereferences the nil header and segfaults (`append_elems` has no nil
  check in its zero-sized path).
- Appending to a by-value header copy when it grows (frees the shared buffer,
  double free at `delete`), using a view after its dynamic array grew, and
  `delete` of a resliced header: all undefined, never generated. The first
  generator version violated the first rule and the reference binary died
  with `free(): invalid pointer` while the SSA binary segfaulted - a
  reminder that a differential also needs the shapes to be defined.

