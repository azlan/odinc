# Atomic/sync differential sweep (`tools/atomic_diff_gen.py`)

A deterministic program generator plus differential harness for
`core:sync` atomic operations and synchronization primitives. Each seed
produces exactly one Odin program (a local splitmix64 PRNG, independent
of Python's `random`) whose printed values are only old/new results,
booleans, counters and float bit patterns - never addresses. The sweep
builds every program with `-backend:direct` and `-backend:ssa`
(`ODINC_NO_CACHE=1`) and, with `--oracle`, with the official compiler;
it compares exit code and stdout and classifies each seed as clean,
DIVERGE (the two odinc backends disagree - a bug candidate),
ORACLE-DIFF (both odinc backends agree but the oracle disagrees),
INVALID (no compiler accepts the program), or TIMEOUT. `--minimize`
removes `// op` blocks while a direct/SSA divergence persists.

## Usage

```sh
python3 tools/atomic_diff_gen.py --seed 7                 # print one program
python3 tools/atomic_diff_gen.py --seed 7 --out p.odin
python3 tools/atomic_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --oracle /home/server/code/Odin/odin                  # differential sweep
python3 tools/atomic_diff_gen.py --minimize p.odin        # ddmin a divergence
```

## Oracle legality probed first (and mirrored by the generator)

Probed against the reference compiler (compile-only matrix over widths,
orders and operations); rejected-by-all shapes are generator bugs, not
findings:

- the operations live in package `core:sync` (`sync.atomic_load` etc.);
  there is no `core:sync/atomic` package and no `sync.Semaphore` type
  (the semaphore is `sync.Sema` with `sema_post`/`sema_wait`);
- `atomic_load_explicit` orders: `.Relaxed .Consume .Acquire .Seq_Cst`
  (`.Release`/`.Acq_Rel` illegal); `atomic_store_explicit`: `.Relaxed
  .Release .Seq_Cst`; RMW `*_explicit`: all six orders;
- compare-exchange `*_explicit` success/failure pairs follow the usual
  pairing rule (failure not stronger than success permits) - the
  generator only emits probed-legal pairs such as `(.Seq_Cst,.Seq_Cst)`,
  `(.Acq_Rel,.Acquire)`, `(.Acquire,.Relaxed)`, `(.Relaxed,.Relaxed)`;
- `atomic_thread_fence`: `.Acquire .Release .Acq_Rel .Seq_Cst` only;
- explicit memory orders must be constants (the oracle rejects a
  variable order argument), so the cross-thread explicit-add helper
  switches over the order value instead of passing it through;
- integer RMW ops (`add/sub/and/or/xor/nand`) accept all integer widths
  `i8..i128`, `u8..u128`, `int/uint/uintptr`, `byte`, `rune`, and `bool`
  (bitwise ops); the oracle rejects them on `f32`/`f64`, which support
  only load/store/exchange/compare-exchange;
- atomics on `#packed` struct fields are rejected by the oracle
  ("may be misaligned for 'atomic_add'"), so packed fields are not
  generated;
- RMW intrinsics return the OLD value; compare-exchange returns
  `(loaded_old, success)`; the weak form is driven in a bounded retry
  loop (on x86-64 both compilers implement it as a single cmpxchg, so
  the retry count is deterministic here).

## Coverage

Per program: 6-9 randomized `// op` blocks in `main`, each in its own
braced scope, plus package-level helpers and globals (reset per op):

- scalar atomics: load/store/exchange/add/sub/and/or/xor/nand and
  strong/weak compare-exchange, plain and `*_explicit` forms with legal
  orders, on `i8/i16/i32/i64/i128`, `u8/u16/u32/u64/u128`, `int`, `uint`,
  `uintptr`, with edge-pool initial values and operands (min/max,
  max-1, min+1, -1, masks, wide literals) - located on locals, package
  globals, `Holder` struct fields (local and global), fixed-array and
  slice elements, heap cells (`new(T)`), and through `^T` pointer
  variables;
- polymorphic helpers: `atomic_roundtrip`/`atomic_exch_helper`
  (`proc($T, ^T, T)`) exercised per type;
- float bits: `f32`/`f64` load/store/exchange/compare-exchange on bit
  patterns (zeros, -0, infinities, NaN, denormals, max finite), printed
  via `transmute` to `u32`/`u64`; locals and globals;
- bool atomics: load/store/exchange/and/or/xor/nand/compare-exchange;
- fences and publication: `atomic_thread_fence` with each legal order,
  and a release-store/acquire-load publish pattern (bounded spin in
  main, join before printing);
- `sync.Mutex`: sequential lock/unlock, `mutex_try_lock` (including
  self-held - must fail), `mutex_guard`, and threaded increments
  (final count only);
- `sync.Sema`: sequential post/wait counts and pre-posted permits
  consumed by threads writing disjoint slots;
- `sync.Cond`: signal (one waiter) and broadcast (two waiters) with a
  mutex-protected predicate value; waiters re-check the predicate, so
  an early signal is harmless and the observed value is deterministic;
- `sync.Once`: repeated sequential calls plus concurrent callers from
  threads (the function body must run exactly once);
- `sync.Wait_Group`: `wait_group_add`/`done`/`wait` with threads
  writing disjoint slots through `thread.user_index`;
- `sync.RW_Mutex`: sequential shared/exclusive lock and `try_*` boolean
  matrix (self-held shared blocks try-writer and vice versa), phased
  reader threads (all observe the same count - no writers active) and
  writer threads (only the joined final count is printed);
- cross-thread atomic races with deterministic joined outcomes:
  `atomic_add_explicit` hammering one counter (all six orders via a
  constant-order switch) and disjoint-bit `atomic_or` masks. Individual
  old values from racing threads are never printed.

Determinism rules: every cross-thread read happens after `join`;
racing threads write disjoint slots or touch a counter whose final
value is order-independent; no addresses, times or timeouts are
printed. Shapes that turned out racy on the oracle too were dropped or
masked: per-slot reader values during concurrent writer phases (only
the final writer count is printed), and timeout-based waits (timing
dependent under load).

## Findings (fixed)

1. **`atomic_nand` missing.** `sync.atomic_nand` /
   `atomic_nand_explicit` were rejected by odinc ("undeclared procedure
   `__builtin$atomic_nand`") although the oracle accepts them on all
   integer widths and bool. Fixed by registering both names in the
   atomic intrinsic table (checked index 9), adding `Atomic_RMW_Op.Nand`
   to the SSA IR (lowering, interpreter, CAS-loop encoding in
   `ssa_encode`) and a CAS-loop arm in the direct emitter.
   Minimized repro and e2e twins: `atomic_nand_guard` /
   `atomic_nand_guard_ssa` in `tests/e2e.sh`.

2. **128-bit atomics truncated to the low word.** For `i128`/`u128`
   elements the direct emitter issued word-wide lock ops, silently
   operating on the low 8 bytes with garbage high words in results
   (e.g. `atomic_and` on `9223372036854775805` returned old
   `4676249622685371334653`; `u128` max + 1 stored a nonzero high word;
   the SSA backend declined the procs and fell back to the same broken
   direct emission). Fixed with a `lock cmpxchg16b` path for >=16-byte
   operands: pair load/store, all RMWs via a CAS loop, and
   compare-exchange in both the single-result `.Atomic` case and the
   two-result form. Operands are staged through
   `emit_atomic128_operand` because wide untyped literals keep type
   `int` in the checked tree with the exact words in `int_value`/
   `int_hi` (sign-extending them like `emit_pair_operand` does for
   <=8-byte operands would corrupt the high word), while wider typed
   operands and unary-negated literals go through `emit_pair_operand`.
   E2e twins: `atomic_i128_guard` / `atomic_i128_guard_ssa`.

3. **Float atomics used the wrong register.** For `f32`/`f64` elements
   the direct emitter left operands in XMM0 while the lock operations
   consume RAX bits, and read results back from XMM0 (still holding the
   operand): exchange returned the new value instead of the old,
   compare-exchange compared against garbage (variable expected
   operands) and returned the expected value on failure, and f32
   exchange of an untyped literal stored the low word of its f64 bit
   pattern (0). Fixed by converting operands XMM0->RAX bits (with an
   f64<->f32 conversion when the operand node's kind differs from the
   element kind) and results RAX->XMM0 in the single-result `.Atomic`
   cases and the two-result compare-exchange path. The SSA backend
   declines float atomics and falls back to the direct emitter, so the
   twins pass there too. E2e twins: `atomic_float_guard` /
   `atomic_float_guard_ssa`.

4. **Negated wide literals staged at int width.** Atomic operands keep
   type `int` in the checked tree (no conversion node), so a negated
   wide literal (`-170141183460469231731687303715884105727`) reached the
   128-bit staging helper as a unary node over an `Int_Literal`;
   evaluating it through `emit_pair_operand` computed the negation at
   64-bit width and sign-extended, corrupting the high word
   (compare-exchange against that value compared against 1). The
   helper now derives the exact negated/complemented pair from the
   literal words. Found by seeds 105/110/116/130/163/207/211 of the
   first sweep (all direct==SSA, odinc != oracle); covered by the
   tail of `atomic_i128_guard` / `atomic_i128_guard_ssa`.

5. **Sub-64-bit atomic results not canonicalized.** Word-sized lock
   ops zero-extend their result into RAX, but signed sub-64-bit
   consumers read the full register expecting sign extension:
   `if sync.atomic_and(&a, 15) != -9` with `a == -9` took the branch
   although the stored value was correct (the generator's
   assign-then-print shape masks this by truncating on store, which is
   how the e2e twins caught it). The direct emitter now emits
   `emit_normalize_rax` after load/exchange/compare-exchange/RMW
   results in the single-result `.Atomic` case (and the two-result
   compare-exchange path), matching what SSA encoding already does.
   Covered by `atomic_nand_guard` / `atomic_nand_guard_ssa`.

## Sweep results

400 seeds (`--sweep 0 --count 400 --jobs 2`, direct vs SSA vs oracle),
after fixes 1-5: **400 clean, 0 diverged, 0 oracle-diff, 0 invalid,
0 timeout**. An earlier 400-seed run (before fixes 4-5) produced 7
odinc-vs-oracle diffs in the first ~250 seeds, all from finding 4;
findings 1-3 were found by the initial oracle-legality probes and
12-seed smoke sweeps.
