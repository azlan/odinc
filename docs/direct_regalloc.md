# Direct emitter: block-local register allocation for locals (negative result)

A round on the direct x64 emitter tried to give the hottest scalar locals of a
procedure dedicated callee-saved registers (a small, block-local register
allocator on top of the stack-machine stream). After the correctness work the
generated code is right, but the measurements do not show a payoff, so the
change was **reverted**: this document records the design, the bugs found, and
the numbers that decided it.

## Design

- Selection (`select_ded_locals`): up to `LOCAL_REG_N = 3` locals per
  procedure, ranked by mention count (from the existing frame-layout walk),
  eligible when the type is an 8-byte scalar the register can hold exactly
  (integer kinds, pointers, proc values, typeid, cstring - not aggregates, not
  `#soa` for-refs, not statics) and the local's address never escapes
  (`&x` in any form, slice expressions, allocas, boxing into `any`/union).
  Procedures containing asm templates get nothing.
- Registers: R12, R13, R14 (R15 is the temp-arena base, RBX the staging
  register). Saved with `push` in the prologue (the saves occupy the top of
  the frame below the R15 slot at `[rbp-8]`), restored with `mov` in the
  epilogue after writing everything back. The frame reservation is padded so
  calls still see a 16-byte aligned RSP.
- State per slot (`Local_Slot`): `active` (the register holds the slot's
  value), `dirty` (memory is stale, the register is authoritative),
  `declined` (given up for good).
- Rules, each enforced at one place:
  - A full-width 64-bit load of a dedicated slot is served from the register;
    the first one establishes it from memory.
  - A full-width 64-bit store to a dedicated slot is redirected into the
    register (the memory store is skipped; the slot becomes dirty).
  - Any access the scheme does not model (narrow or SSE access, ALU operand,
    address materialization, ...) writes the register back first and then
    declines the slot: a materialized address may write the slot behind the
    emitter's back.
  - A write to a dedicated register from any other code path declines the
    slot.
  - Jumps and label binds write dirty entries back; a label merge keeps an
    entry only when every incoming path agrees, and a later backward jump
    reloads an entry the target block was emitted for.
  - asm templates and indirect calls decline everything; calls keep entries
    (the registers are callee-saved).

## Bugs found and fixed in the round

The WIP commit came in with 8 of 144 x64 unit tests segfaulting. Root causes,
in the order they were found:

1. **Debug traces dereferenced `p.procedure`** (nil in unit tests) and called
   `os.get_env` on every jump/bind. Removed; this alone accounted for all ten
   segfaulting tests.
2. **`bind_label` returned early for a label with no incoming jumps**, before
   the dedicated-local merge, so `ded_installed` stayed false and a later
   backward jump never repaired a missing register. The merge now runs on
   every bind path (extracted into `bind_label_ded`).
3. **A backward jump into a block emitted with the register live did not
   reload a declined entry** (the check skipped declined slots), so a loop
   head kept reading a register the loop body had stopped updating - the
   `core:fmt`/strconv hang (`fmt.println(3)` printed digits forever, the OLS
   test binary spun). The repair now always restores the state the target
   block was emitted for; memory is authoritative at the jump because every
   dirty entry is written back first.
4. **A writeback store left its own value-cache record behind** and a
   following unmodeled ALU memory op had already invalidated the cache before
   the writeback, so the record survived: a later load read the register
   instead of the modified memory (`x := 1; x += 4; x *= 3` returned 2, not
   14). `ded_writeback` now drops the slot's cache entries and the fusion
   chain.

Hardening added on top: the raw ModRM emitter (`emit_mem_modrm`) itself
declines a dedicated slot on any unmodeled access, so no helper can bypass
the rule, and the register-clobber hook is shared with `peep_kill`.

Regression tests: `src/backend/x64/ded_regalloc_test.odin` pins the serve,
redirect, clobber, decline, label-merge and backward-jump-repair rules.

## Measurements

All with `ODINC_NO_CACHE=1`, same `ODIN_ROOT`, minimal builds, on the same
machine. "before" is main's compiler, "after" the allocator build.

Compile-time (the compiler's own instructions, `perf stat`):

| workload | before | after | delta |
|---|---|---|---|
| bst build | 1,553 M | 1,616 M | +4.0% |
| OLS build (`build src -collection:src=src -no-bounds-check`) | 8,248 M | 9,247 M | +12.1% |
| bst wall (best of 5) | 0.14 s | 0.14 s | ~0 |
| OLS wall | 0.87-0.96 s | 0.90-0.91 s | ~0 |

Run-time of the produced code:

| workload | before | after | delta |
|---|---|---|---|
| bst binary | 2.75 M | 2.75 M | ~0 |
| OLS test binary (1113 tests) | 113.05 G | 113.26 G | +0.2% |
| fib microbenchmark (50 M iterations) | 1.403 G | 1.553 G | +10.7% |

Code size: bst 472.7 K -> 492.7 K (+4.2%); OLS test binary 9,414,256 ->
9,574,000 B (+1.7%).

Correctness with the allocator (after the fixes): x64 166/166, sema 66/66,
ir 54/54, e2e 1600 ok / 0 failed, OLS suite 1113 tests with exactly the two
pre-existing hover failures (same as the control), codegen fuzzer seed 1
clean.

## Why it does not pay off

The allocator is conservative by construction (it declines a slot on the
first access it does not model), and the direct emitter's staging constantly
writes the dedicated registers: in a hot loop the entry is dropped and then
reloaded at the back edge, so the loop gains writebacks and reloads instead
of losing loads. The fib microbenchmark shows this directly: `a` and `b` are
dedicated, yet the body reads `b` from memory and shuffles `a` through R12,
ending each iteration with a spill and a repair - more instructions than the
plain stack code, with the same cycles. On real programs (OLS, bst) the
effect washes out entirely, while the selection walk and the per-access
checks cost 4-12% more compiler instructions and the prologue saves grow the
binary.

Making it win would need the emitter to model ALU memory operands on dedicated
slots and to stop staging those locals through the same registers - i.e. a
real allocator integrated into the emitter, not a cache around it.

Status: reverted to main; the branch keeps this note as the negative result.
