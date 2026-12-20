# Testing runner hangs

The official `core:testing` runner is multithreaded: worker threads run tests
from a `thread.Pool`, each test reports events to the runner thread over its own
buffered channel, and a trap (assert, bounds check, nil access, ...) is caught by
a signal handler that *parks* the worker thread and hands the failure to the
runner thread. A hang therefore has three plausible homes: the test code, the
runner's stop/park protocol, or the thread pool underneath it.

## Fixed odinc causes

Both were odinc codegen bugs, not runner bugs:

1. **Late struct relayout on bit_field structs** (commit `76107a5`). Whenever
   the program contained an `#soa` type, the late relayout pass recomputed every
   struct's field offsets from the member types' sizes. A bit_field's members
   all share one backing integer, so the pass pushed them to natural byte
   offsets and inflated the struct. The rollback-stack allocator used by each
   test task (`mem.Rollback_Stack` header chain) was corrupted, and
   `rb_rollback_block` spun forever following a self-referential header. Fixed
   by keeping bit_field layouts out of the pass.

2. **`@(deferred_out)` results read from a reused return buffer** (commit
   `a6929bb`). The runner's `_should_stop_test` is `@(deferred_out=
   unlock_stop_test_gate)`; the deferred call read its `ok` flag from the call's
   return buffer at scope exit, when the buffer had been reused. `ok` arrived as
   garbage, the stop-test gate was never unlocked, and the second trapping
   test's signal handler blocked forever on it - a futex hang with no CPU.
   Fixed by copying each result into a frame temp at the call site.

## Current state (odinc at 746ed48)

Stress performed with the current compiler, all bounded by timeouts:

| program | runs | hangs |
| --- | --- | --- |
| official `tests/internal` single-file test binaries (73 that build) | 730 | 0 |
| merged `tests/internal` program (382 tests, the full runner) | 630 | 0 |
| synthetic 64-test program, half of them trapping | 2400 | 0 |
| 8 simultaneous traps at a barrier (stop-test gate contention) | 2000 | 0 |
| `odinc_test_mode_expect_assert` binary | 800 | 0 |

No hang reproduces in that budget. The only reproducible runner hang left
is under the experimental SSA backend (`-backend:ssa`): a test that traps
parks its thread and the runner never processes the stop, so the main loop
spins. That is an SSA-backend coverage gap, not the direct emitter; it is
tracked with the SSA backend work (docs/ssa_backend_status.md).

## Residual risk: official-code races

The remaining hangs reported for the official runner are in `core:thread` /
`core:testing` itself, and the Odin maintainers have documented them:

- **Double join.** `thread.pool_join` joins every pool thread, then
  `thread.pool_destroy` calls `thread.destroy` on them, which joins again. The
  `Joined` flag is supposed to make the second join a no-op, but the flag/join
  pair is not atomic with the pthread state. In the PR that wrote the runner
  (odin-lang/Odin#3646) this was measured at roughly 1 in 5000-10000 runs on
  UNIX and described as a deadlock or SIGSEGV inside `pthread_join`.
- **Asynchronous cancellation.** `core/thread/thread_unix.odin` enables
  `pthread_setcanceltype(.ASYNCHRONOUS)`, so a cancelled test thread can be
  killed at any instruction - including while holding a lock in the runner or
  the allocator.
- **Parked threads hold the stop-test gate.** `_test_thread_park` never
  releases `stop_test_gate`; the runner thread unlocks it from outside
  (`@(deferred_out=unlock_stop_test_gate)`). Any path that loses that unlock
  blocks the next trapping handler forever.
- Upstream issues: odin-lang/Odin#7035 (`expect_assert` crash/hang), #3830
  (runner never exits after a signal), #8246 (later tests hang after a caught
  exception).

Fixing these requires changes to the official stdlib, which odinc does not
carry ("unmodified official runtime/core"), so they are documented here rather
than patched.

## Regressions

`tests/e2e.sh` keeps bounded regressions so a hang fails by timeout instead of
wedging the suite:

- `odinc_test_mode_threaded_pool` - 8 trivial tests through the pool, 10 runs.
- `odinc_test_mode_expect_assert` - assertion locations, message matching,
  `expect_signal`, the negative `make` trap, `#soa` growth through the task
  allocator, 5 runs.
- `odinc_test_mode_simultaneous_traps` - four tests trap at one barrier
  instant so several signal handlers contend for the stop-test gate (the shape
  of the `@(deferred_out)` bug), 10 runs.
