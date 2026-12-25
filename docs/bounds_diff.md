# Bounds/nil/division trap differential sweep (`tools/bounds_diff_gen.py`)

A deterministic program generator plus differential harness for runtime
checks: bounds checks, nil dereferences, division by zero, `make`
parameter validation, and the `pop`/`remove` dynamic-array builtins.
Each seed (splitmix64) produces one program that prints flushed marker
lines for two or three near-miss legal operations, then performs one
check-triggering operation at the end followed by a `post` marker. The
sweep builds every program with `-backend:direct` and `-backend:ssa`
(`ODINC_NO_CACHE=1`) and, with `--oracle`, with the official compiler,
and compares stdout plus the normalized exit class.

## Exit-class normalization (and judgment calls)

Panic message text is never compared (wording legitimately differs).
Exit/signal reports are normalized before comparing:

| class | raw reports |
|---|---|
| `ok` | exit 0 |
| `trap` | SIGILL, SIGABRT, SIGFPE (deliberate trap instructions: the oracle's bounds procedures and odinc's runtime error calls), or exit 1 (odinc's plain panic helpers: matrix checks, type assertions, SSA slice checks, `make` traps) |
| `segv` | SIGSEGV |
| `signalN` | any other fatal signal |
| `exitN` | any other exit code |

Judgment calls:

- SIGILL and exit(1) are one class (`trap`): both are deliberate
  runtime-check terminations that stop before the `post` marker, and
  the mechanism (trap instruction vs `exit(1)` helper) is a reporting
  choice the task explicitly normalizes away. This classifies the
  SSA slice-check exit(1) vs direct/oracle SIGILL as agreement.
- SIGSEGV is **not** merged into `trap`: a segfault where the oracle
  traps cleanly is the missing-check bug class this sweep exists to
  catch. Where the oracle itself segfaults (nil pointer dereference
  in value context, nil procedure call), odinc segfaulting identically
  counts as agreement, because the oracle's behaviour there is the
  (unchecked) dereference itself.
- Index/overflow *values* printed by legal operations are compared as
  stdout bytes, so wrapping arithmetic, shift masking, string slicing
  mid-rune, and similar legal semantics are checked exactly.

## Usage

```sh
python3 tools/bounds_diff_gen.py --seed 7                 # print one program
python3 tools/bounds_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --oracle /home/server/code/Odin/odin                  # full sweep
python3 tools/bounds_diff_gen.py --minimize p.odin        # ddmin pre-ops
```

Classification: clean / DIVERGE (odinc backends disagree, or only one
builds) / ORACLE-DIFF (odinc backends agree, oracle differs) /
INVALID / TIMEOUT.

## Oracle semantics probed (reference `fbea30ba6`)

- Index/slice bounds are `0 <= i < len` (unsigned compare covers
  negatives). Slicing is bounded by `len`, not `cap`: `s[:hi]` with
  `len(s) < hi <= cap(s)` traps. There are no three-index slices.
- String indexing is byte indexing; slicing is by byte offset (may
  split a rune). `([]rune)(s)` and `([]byte)(s)` casts are rejected;
  runes come from `utf8.string_to_runes`.
- Division/modulo by zero traps (SIGILL) at every integer width.
  `min / -1` and `min % -1` wrap legally. Shifts mask the count
  (past-width and negative-as-uint counts are legal, producing 0).
  Signed/unsigned overflow wraps legally; no overflow trap exists.
- Map reads of missing keys (and reads from a nil map) return the
  zero value; `delete_key` of a missing key is legal.
- `pop` on an empty dynamic array traps (runtime assert
  `len(array) > 0`). `ordered_remove`/`unordered_remove`/
  `remove_range` trap via the contextless bounds procedures;
  `append` to a full fixed-capacity dynamic array is a silent no-op;
  `reserve`/`resize` with a negative size are legal no-ops
  (`resize(-1)` empties).
- `make([]T, len)` with negative len traps; dynamic `make` also
  traps when capacity < length. `#soa` make with a non-positive
  length returns a zero header (len 0). `make(map, -1)` traps.
- Enumerated-array indexing by an out-of-range enum conversion
  traps; switching on one is legal (default arm). Bit-set
  insert/contains with an out-of-range runtime value are legal no-ops.
- A nil pointer dereferenced in *value* context segfaults in the
  oracle too. Boxing a field through a nil pointer into `any`
  (field at offset 0) aliases address 0 and prints `<nil>`; at a
  nonzero offset the any data pointer is the nonzero offset and
  formatting segfaults in all three compilers.
- Single-result type assertions that fail trap; the comma-ok forms
  are legal. Calling a nil procedure (or a nil proc-typed field,
  the vtable-dispatch analogue of a nil interface method) segfaults
  in all three compilers.

## Coverage

68 shapes: array/slice/string/dynamic indexing (read/write, local and
helper-proc indices, uint indices), slice expressions (negative,
`lo > hi`, beyond len within cap, string slices), `[]rune` indexing
via `utf8.string_to_runes`, multi-dimensional and matrix indexing,
`#soa` element/column/write/slice indexing and negative `#soa` make,
nil/empty slice indexing, nil pointer dereference (value, field, and
`any`-boxing forms), nil procedure and proc-field calls,
division/modulo by zero at 8/16/32/64-bit signed and unsigned widths,
`min / -1`, oversized shifts, wrapping overflow and negation,
missing-key map reads and nil-map reads, `pop`/`pop_safe` on empty,
fixed-capacity append, `ordered_remove`/`unordered_remove`/
`remove_range` out of range, `core:slice` first/last/swap/split_at,
bit-set operations, enumerated-array indexing, enum-conversion
switches, failing and comma-ok type assertions, negative `make`
(slice/map) and `make` with capacity below length, negative
`reserve`/`resize`, and nil-container lengths. Indices are runtime
values via an `id()` proc or helper parameters, never literals.

## Results

- Sweep `0..399` (400 seeds, jobs 2, `--oracle`, 2026-12-25):
  **400 clean, 0 diverged, 0 oracle-diff, 0 invalid, 0 timeout** -
  direct, SSA and the oracle agree on stdout prefix and normalized
  exit class. The first chunk hit the harness timeout at seed ~368
  with no divergence reports; seeds 364-399 were re-run to completion
  (the overlap re-verified). A 68th shape (nil proc-field call) was
  added after the sweep and spot-verified clean on its five seeds in
  0..399 under the new shape rotation.
- A 66-seed bring-up sweep (one per shape) found the enum-switch
  pre-op shape issue below; after the exhaustive-case fix the full
  sweep is clean.
- Full suite (`tests/run.sh`, this branch, re-run after the fixes):
  unit packages pass except the pre-existing
  `llvm.test_emit_llvm_scalar_corpus`; e2e **1870 ok, 1 failed** - only
  the load-flaky `check_bst_under_150ms` gate (285 ms with other
  sessions' sweeps saturating the box at load ~19; standalone the
  branch binary and the main-checkout binary measure the same). The
  first run additionally caught one new-case needle (fixed) and one
  regression from the field-address change below
  (`map_index_field_missing`, fixed and verified standalone on both
  backends before the re-run).

## Divergences found and fixed

All minimized from the probe families behind the generator; each has
e2e twins (`expect_runtime_failure` /
`expect_runtime_failure_flags`, `build_and_run` /
`build_and_run_ssa`) in `tests/e2e.sh`.

1. **Direct bounds-failure stub frame overlap** (the big one): the
   shared index/slice failure stubs reset RSP to RBP before calling
   the runtime error procedure, so the callee frame overlapped the
   caller's locals - including the context local whose
   `assertion_failure_proc` field the handler reads. Depending on
   frame layout, a stored garbage count (a stack address) landed in
   that field and the handler jumped to a stack address: SIGSEGV
   instead of a trap, for negative array indices, string slices,
   `#soa` indices, `slice.first`/`last` on empty slices, and other
   layouts. The stubs now reset RSP below the whole frame.
2. **Array index failure count garbage**: the fixed-array fast path
   compared against the immediate length but never staged it in RCX
   for the failure stub, so the reported count was a stack address
   and high indices often satisfied the runtime procedure's
   `uint(index) < uint(count)` guard, returning to the stub's `ud2`
   with no message. RCX now holds the array length.
3. **`pop` on an empty array segfaulted in both backends** (load at
   data-1) instead of trapping like the reference runtime pop. Both
   backends now report index -1 out of range `0..<0`.
4. **`make` with a negative length silently succeeded on SSA**
   (zero header, exit 0) while direct and the oracle trap. SSA now
   traps for negative length (and dynamic capacity below length).
5. **`#soa` make stored negative lengths** (`len == -1`) in both
   backends; the reference returns a zero header. Both backends now
   clamp negative length/capacity to 0.
6. **Boxing a field through a nil pointer into `any` faulted in
   direct**: `emit_conversion` evaluated the operand as a value
   before the `.Any` branch re-addressed it as an lvalue, loading
   the field through the nil pointer. Lvalue-to-any conversions now
   skip the value evaluation, and the field-address tail addresses
   lvalue bases instead of evaluating them (pointer bases still
   evaluate to the pointer value; map-index bases keep the
   materialized-zero value path for missing keys).

## Documented, not fixed

- **String-to-slice casts accepted**: the oracle rejects
  `([]byte)(s)`, `([]u8)(s)`, `([]rune)(s)`, `([]u16)(s16)` and
  cstring analogues ("Cannot cast ... Suggestion: a string may be
  transmuted to []u8"); odinc accepts them - `[]byte` correctly
  (aliases the bytes), `[]rune` by reinterpreting the bytes as runes
  (garbage values, backends disagree). The generator uses
  `utf8.string_to_runes` instead; the cast acceptance is a sema
  validation gap outside the runtime-check scope.
- **Slice `make` with capacity < length accepted**: `make([]int, 3, 2)`
  (directly or through runtime parameters) is rejected by the oracle
  (no such overload / constant capacity check) but odinc builds a
  len-3 cap-2 slice. Dynamic-array `make` with capacity < length
  traps correctly in all three.
- **Direct `#soa[]P` column slices have a garbage length** when the
  column slice itself is materialized/printed (`s.x`): pre-existing
  (also noted in `docs/using_diff.md`); SSA is correct. The generator
  indexes columns without printing the column slice header.
- **Direct string-slice failure message reports `0:hi`** for the
  high-bound-only failure instead of the actual `lo:hi` (existing
  direct wording choice; exit class and stdout agree).
- **Enum switch exhaustiveness leniency**: odinc accepts
  non-exhaustive enum switches the oracle rejects (also noted in
  `docs/using_diff.md`); the generator uses exhaustive switches.
