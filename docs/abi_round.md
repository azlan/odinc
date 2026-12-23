# ABI surface re-verification (round 64)

Date: 2026-12-23. odinc: this worktree at `81f49478` (`verify/abi-round`, = main),
built with `./build.sh`. Oracle: official Odin `dev-2026-12:fbea30ba6` at
`/home/yuzer/code/Odin`. Host: Linux x86-64, clang 23.1.8. All builds capped with
`ulimit -v 8000000` and `timeout`.

Re-run after the ~70 commits merged since the previous ABI verification (sema
perf, direct emitter rounds, parallel emission, type interning, linker TLSDESC).

## Summary

| corpus | odinc | reference | verdict |
| --- | --- | --- | --- |
| `tests/abi` corpus (229 generated tests) | **229/229 PASS** | **220/229** (9 i128 failures) | odinc is a superset; the reference disagrees with clang 23 on i128 |
| `tests/abi` com (C++ methods) | **3/3 PASS** | **3/3 PASS** (with a PIC C++ object) | same |
| `tests/internal` merged (385 tests) | **CRASH** in `test_abi_records` (zero-sized type) | 1 failed group: `test_type_info_subtype_records` | **odinc-only regression**, see below |
| `tests/internal` merged minus `test_abi_conformance.odin` (381 tests) | 1 of 381 failed | 1 of 381 failed | byte-identical output (`test_type_info_subtype_records`, a merge artifact: it asserts the package name) |
| `tests/programs` | n/a | n/a | the directory does not exist in this Odin checkout |

## tests/abi corpus

Corpus generated with the official `run.sh` recipe (`gen.odin` -> 229 types,
3433 C functions, 458 Odin callees; C side compiled with clang 23; all tiers
GNU/F16/I128/COMPLEX enabled). odinc has no `run` command, so the oracle
generated the corpus and `odinc test abi_corpus.odin` was invoked with the same
official flags (`-define:ODIN_TEST_FANCY=false -file -vet -strict-style
-ignore-unused-defineables -microarch:x86-64`).

- odinc: `Finished 229 tests ... All tests were successful.`
- reference: 9 failed: `test_a1_i128 test_a2_i128 test_a3_i128 test_a4_i128
  test_a5_i128 test_s_i128 test_s_i128_f64 test_s_i128_i64 test_s_i8_i128`.
  Reproduced single-threaded and in a fresh run. Every failure is an i128
  argument/return mismatch against clang, i.e. the reference itself currently
  disagrees with the platform C compiler; odinc matches clang.
- Classification: **REFERENCE_FAIL** (odinc better), not an odinc divergence.
  AGENTS.md's earlier 229/229 note was recorded against an older Odin checkout.

## tests/abi com (C++ method ABI)

`com.odin` + `com.cpp` (Itanium method ABI). odinc: 3/3. The reference's
`odin test` cannot link the default (non-PIC) clang 23 object on this Fedora
box: `/usr/bin/ld.bfd: read-only segment has dynamic relocations` (PIE link of
a non-PIC object). With `-fPIC` on the C++ object the reference also passes 3/3.
odinc's built-in linker links the non-PIC object as-is and passes 3/3.
Classification: environment/link-mode difference, not an ABI divergence.

## tests/internal merged harness (REGRESSION)

Merged with `tools/mk_official_test.py /home/yuzer/code/Odin/tests/internal
merged.odin` (112 files, 385 tests, 27 imports; the two sub-package dirs are
imported from the tree). The reference runs to completion and fails 1 group
(`test_type_info_subtype_records`). The odinc-built binary **segfaults** inside
`test_abi_records`.

Minimization (official file, `test_abi_conformance.odin`, is self-contained):

- The whole file alone: odinc `test_abi_records$file0` SIGSEGV, reference 4/4.
- Within `test_abi_records`, only `abi_test(t, Abi_empty)` is needed.
- `abi_run` can be reduced to:

  ```odin
  abi_run :: proc($T: typeid) {
      many: [10]T
      n1 := abi_many(many[0], many[1], many[2], many[3], many[4],
                     many[5], many[6], many[7], many[8], many[9])
      _ = n1
  }
  ```

  with the unmodified `abi_many`/`abi_check`/`abi_fill`/`abi_walk`. Greedy
  elimination inside those procs removes nothing: each remaining statement is
  load-bearing (`abi_check(&arg, ...)` in `abi_many`'s `args` loop,
  `want: T; part := 0; abi_walk(&want, p, type_info_of(T), ...)`,
  `abi_walk`'s type-info walk).
- Trigger is **zero-sized T**: `struct{}`, `distinct struct{}`, `[0]int`,
  `[0]u8`, `struct{a: [0]int}`, `struct{a: struct{}}` all crash;
  `struct{a: u8}` and `[1]u8` pass.
- Evidence of a wild write, not a stack overflow of the test's own data:
  valgrind reports invalid size-1 writes 16 MB below a thread's stack pointer;
  gdb stops at `0x4bbf05: mov %r9b,-0x77(%r8)` with `r8 = 0x10` (a bad base
  pointer); the adjacent code is the `[10]T` args loop of the `abi_many`
  instance.

Bisect (built each commit, same repro):

| commit | result |
| --- | --- |
| `HEAD~70` (`99216fc5`) and `HEAD~35`, `HEAD~17` | ok |
| `HEAD~16` = **`e529b867` "sema: mirror direct alias writes into the name index"** | **CRASH** |
| `HEAD~15`, `HEAD~14`, `HEAD~12`, `HEAD~8`, `HEAD` | CRASH |

First bad commit: `e529b867` (parent `58cea187` is clean). The commit only
touches `src/sema/sema.odin` (8 added lines mirroring alias writes through
`name_index_set_alias`), so it likely exposes a latent zero-sized-type bug
rather than containing the emitter fault itself; classification: **odinc-only
regression**.

## Zero-sized-type wild write: root cause and fix

Follow-up (same day): the crash was root-caused in the direct x64 encoder's
peephole optimizer (`src/backend/x64/encoder.odin`), not in sema. `e529b867`
only shifted inlining and temp layout enough to expose it.

- `peep_dead_before` can *remove* the instruction it just reported dead and
  shrink the code buffer.
- Its callers captured `start := len(e.code)` before that removal and then
  passed the stale `start` to `peep_dead_record`: the recorded dead-write span
  began after the instruction had really been re-emitted (an inverted
  `[start, end)` with `start > end`).
- The next `peep_dead_before` saw `dead_end == start` (both the current code
  length) and did `resize(&e.code, dead_start)` - resizing *up*, splicing zero
  bytes into the middle of the instruction stream.
- The corrupted stream stored a byte through `r8 = 0`
  (`mov %r9b,-0x77(%r8)`), the wild write valgrind placed 16 MB below the
  thread stack.

The trigger is a zero-sized aggregate in a generic procedure: the
`[10]T{a0..a9}` array literal leaves only address computations, the lea
address-hold peephole reuses a register for the literal's base, and the
dead-write chain then removes the surrounding leas. Any type would do once the
chain lines up; zero-sized elements made the whole literal pure address
arithmetic.

Fix: `peep_dead_before` returns the position the current instruction really
starts at (the removed instruction's start), and every caller updates `start`
from it before recording the dead write.

Verification: the minimized repro (`abi_many` with ten zero-sized params, a
`for &arg, i in [10]T{...}` loop and `&r`), the official
`tests/internal/test_abi_conformance.odin` (4/4 tests; it previously
SIGSEGV'd in `test_abi_records$file0`), the merged internal program (390 tests,
only the known `test_type_info_subtype_records` merge artifact fails), the
encoder unit test `test_peep_dead_record_start_after_removal`, and the
`zero_sized_generic_many_args` direct/SSA e2e cases. The SSA backend was never
affected: the peephole is only enabled for the direct statement emitter.


## Not applicable

`tests/programs` does not exist in the Odin checkout at `fbea30ba6`
(`tests/` has abi, benchmark, core, documentation, internal, issues, parapoly,
parapoly_concurrency, riscv64, vendor), so that corpus could not be run.

## Method notes

- odinc flags: `-vet -strict-style -ignore-unused-defineables` are accepted.
- `odinc build` takes `-o <path>`, not `-o:<path>`; an `-o:` argument is
  silently ignored and the default output name is used.
- The oracle and odinc were each run on the same generated sources; results
  above are from single, deterministic runs (the crash reproduces on every
  run of the same binary).
