# Pointer-aliasing differential sweep (`tools/pointer_diff_gen.py`)

A deterministic program generator plus differential harness for pointer
and reference semantics: aliasing through `&`/index/field paths, struct
copies that share or sever interiors, pointer arithmetic and comparison,
rawptr/transmute round trips, and map/slice element mutation through
pointers. Each seed produces exactly one Odin program (a local
splitmix64 PRNG, independent of Python's `random`) whose printed values
are only data values, element offsets and pointer-identity booleans
(`p == &x`, `p == q`) - never addresses. The sweep builds every program
with `-backend:direct` and `-backend:ssa` (`ODINC_NO_CACHE=1`) and, with
`--oracle`, with the official compiler; it compares exit code and stdout
and classifies each seed as clean, DIVERGE (the two odinc backends
disagree - a bug candidate), ORACLE-DIFF (both odinc backends agree but
the oracle disagrees), INVALID (no compiler accepts the program), or
TIMEOUT. `--minimize` removes `// op` blocks while a direct/SSA
divergence persists.

## Usage

```sh
python3 tools/pointer_diff_gen.py --seed 205                 # print one program
python3 tools/pointer_diff_gen.py --seed 205 --out p.odin
python3 tools/pointer_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --oracle /home/server/code/Odin/odin                     # differential sweep
python3 tools/pointer_diff_gen.py --minimize p.odin          # ddmin a divergence
```

## Coverage

Per program: 6--9 randomized `// op` blocks in `main` (each in its own
braced scope with op-unique names), plus package-level helpers. 36 op
kinds:

- creation paths: `&x`, `&a[i]`, `&s.field`, `&o.inner.b`, `&o.arr[j]`,
  `&slice[i]`, `&[]Pt[k].y`, `&grid[i][j]`, `&a2[i][j]` and `&a2[i]`
  (pointer to an inner array), field paths through a pointer
  (`&ps.y`, `&ps^.y`), `#soa [4]Pt` and `#soa [dynamic]Pt` element and
  field pointers, and `[dynamic]` element pointers taken after the last
  append;
- aliasing: write through one alias, read through the other; aliased
  compound assignment whose right side mutates the target
  (`x += set_ret(&x, v)` reads the old value after the call);
- copies: a struct copy severs scalar/array interiors but shares slice
  backings and stored `^T` fields (a `Holder` copy still mutates the
  original through both, until the copy's fields are reassigned); a
  `Selfref` copy's `self` field still points at the original; slice
  header copies share the backing until resliced; a map `Pt` value copy
  severs, a map `^Pt` value aliases;
- double/triple pointers: `pp^^` and `ppp^^^` read/write, retargeting
  through `pp^ = &y` and `ppp^^ = &y`, pointer-to-pointer swaps;
- arithmetic/comparison: Odin has no `ptr + int` for `^T` or `[^]T`
  (both compilers reject it), so the generator uses multi-pointer
  indexing (`mp[k]`, `&mp[k]`) and `uintptr` offset arithmetic
  round-tripped through `transmute`, printing offsets as element
  counts; equality and ordering comparisons only between pointers into
  the same array object, plus identity booleans against `&x`;
- nil: zero `^T`/`^^T`/`Holder.p` nil comparisons, typed-nil copies,
  `uintptr(nil_ptr) == 0`, nil slots in pointer arrays;
- transmutation: real pointer -> `uintptr` -> `rawptr` -> `^T` round
  trips, small integers cast to `rawptr` (compared for equality, never
  dereferenced - cross-type pointer equality is rejected by both
  compilers, so fake pointers are only compared within their own type),
  and `raw_data(slice)` writes at computed byte offsets;
- containers and procs: `new` pointer aliasing, pointer arrays,
  pointer-to-slice-header mutation and reseating (`sp^ = other`),
  append through a pointer to a `[dynamic]` header, procs mutating
  `^int`/`^Pt` parameters, procs returning element/field pointers
  (`fresh_elem`, `field_ptr`), linked-node chains walked and retargeted
  through `next`, enum/bool/u64/byte pointers, a global mutated through
  a stored pointer, and proc literals observing a shared global pointer
  (Odin proc literals cannot capture locals, so the closure shape
  passes the pointer as a parameter and keeps the captured alias in a
  package global).

## Results

Sweep `0..399` (400 seeds, jobs 2, `--oracle`, 2026-12-25): **400 clean,
0 diverged, 0 oracle-diff, 0 invalid, 0 timeout** - the direct emitter,
the SSA backend and the oracle agree on stdout and exit code for every
seed. The generator uses no pointer-subtraction syntax (see below), so
the sweep result is unaffected by the fix it prompted; a post-fix sweep
of seeds `400..419` is likewise 20/20 clean.

## Divergences found and fixed

Found by syntax probes while building the generator, not by the sweep
(the sweep's shapes are all oracle-legal):

| shape | root cause | fix |
|-------|------------|-----|
| `q - p` for `^T`/`[^]T` (an odinc extension; the oracle rejects all pointer subtraction) | sema set the result type to `int` then unconditionally overwrote it with the pointer operand type, so results printed as hex addresses (`0x2`); the direct emitter returned the element distance (2) while SSA subtracted raw bytes (16) | `src/sema/sema.odin`: keep the `int` result type for pointer differences; `src/ir/lower.odin`: mirror the direct emitter - signed byte difference divided by the element size when it exceeds one byte |

The `pointer_diff` e2e case and its SSA twin cover forward/backward
differences over `int`, struct and `u8` elements, a difference stored
in an `int` variable, and a multi-pointer difference. Both backends
agree; the oracle rejects the program, so this is a documented odinc
extension (pointer difference support dates to the `base:runtime`
bring-up, commit `549215cc`), not oracle-matching behavior.

## Oracle oddities and language notes (not odinc bugs)

- **No pointer `+ int`**: `p + 1` and `mp + 2` are rejected by the
  oracle and by odinc for both `^T` and `[^]T`; pointer arithmetic goes
  through multi-pointer indexing or `uintptr` transmutes. Pointer
  subtraction is likewise rejected by the oracle for `^T`, `[^]T` and
  `rawptr` - see the extension note above.
- **No closure captures**: a proc literal cannot reference enclosing
  locals in either compiler (undeclared-name errors), so "closure over
  a pointer" is expressed with a pointer parameter plus a package
  global.
- **Cross-type pointer equality** (`^int` vs `^Pt`) is rejected by both
  compilers; the generator only compares pointers of identical types.
- Ordering comparisons are only used between pointers into the same
  array object, where the order is layout-defined; ordering across
  unrelated objects would be address-dependent and is never printed.

## Full suite

`./tests/run.sh` (2026-12-25, `ODINC_NO_CACHE=1`, `E2E_JOBS=2`): unit
packages all pass except the pre-existing
`llvm.test_emit_llvm_scalar_corpus` failure (`opt` rejects the emitted
`unsigned_shift` IR - unrelated to this change). E2E: 1718 ok, 1 failed
- `check_bst_under_150ms` at 536 ms under suite load; standalone on the
same loaded machine (load average ~13) the pre-change main binary shows
the same 0.26--0.60 s `check tests/src/bst.odin` times, so the gate
failure is environmental, not a regression. The new `pointer_diff`
twins pass under both backends.
