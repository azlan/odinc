# Stdlib + OLS verification, round 2

Date: 2026-12-23. Branch `verify/stdlib-round2` (at main `3ef25b8c`).
odinc built from this tree with the official compiler `fbea30ba6` (`./build.sh`,
minimal). Oracle: the official Odin checkout `/home/yuzer/code/Odin` at
`fbea30ba6` (dev-2026-12).

Motivation: the last full stdlib re-audit was 2026-12-22; about 15 rounds have
merged since (sema micro-optimizations x2, compress fixes, OLS size fixes, SSA
frame/budget work, signature- and import-change resume, incremental stress
fixes, arena in-place resize, ...). This is a spot-check of a representative
high-risk set, not a full re-audit.

## Stdlib suites

Harness: `tools/official_chunks.sh` - each official test directory is merged
into one program per chunk, both compilers build and run the same chunks, the
concatenated stdout is diffed chunk by chunk, and per-chunk exit codes are
compared from the status files. Workdirs: `/var/tmp/wt46_verify2/work/<suite>`.

All 14 suites: identical stdout on every chunk and identical exit codes
(rc 0 for every chunk of both compilers, except the shared `os` failures
below).

| suite         | chunks | oracle       | odinc        | verdict |
|---------------|-------:|--------------|--------------|---------|
| strings       | 2      | match        | match        | PASS    |
| fmt           | 2      | match        | match        | PASS    |
| encoding/json | 4      | match        | match        | PASS    |
| math          | 4      | match        | match        | PASS    |
| math/big      | 4      | 2s           | 8s           | PASS    |
| mem           | 2      | match        | 1s           | PASS    |
| slice         | 1      | 6s           | 19s          | PASS    |
| sort          | 1      | match        | match        | PASS    |
| strconv       | 2      | match        | 8s           | PASS    |
| os            | 4      | 3s, 2 fails  | 2s, 2 fails  | PASS (same 2 failures both sides) |
| time          | 1      | match        | match        | PASS    |
| text/regex    | 4      | match        | match        | PASS    |
| sync          | 2      | match        | match        | PASS    |
| runtime       | 4      | match        | match        | PASS    |

- `os`: both compilers fail the same two tests,
  `FAILTEST test_clone 7` and
  `FAILTEST test_temp_names_ignore_context_random_generator 1`
  (environmental, pre-existing - identical output on both sides).
- Wall times are the harness's per-chunk run sums (build time excluded); odinc
  is slower on math/big, slice, strconv and mem (perf, not correctness).

## OLS

Copy of `/home/yuzer/code/ols` (HEAD `75016064`, working tree as-is) at
`/var/tmp/ols_verify2`. Documented test command
(`build.sh test`): `cd tests && <compiler> test ../tests -collection:src=../src
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, with
`OLS_BUILTIN_FOLDER=/var/tmp/ols_verify2/builtin` (otherwise every test fails
with "Failed to find the builtin folder" on both compilers).

| run                                   | result |
|---------------------------------------|--------|
| oracle, 8 GB VA cap                    | rc 0 - Finished 1115 tests, all successful |
| odinc, no VA cap                       | rc 0 - Finished 1115 tests, all successful |
| odinc, 8 GB VA cap (`ulimit -v 8000000`) | rc 134 (SIGABRT), 5/5 runs |

The 8 GB-cap failure is a memory-footprint marginality, not a miscompile:

- The abort is `pthread_cancel -> __libc_fatal -> abort` in glibc, with
  "libgcc_s.so.1 must be installed for pthread_cancel to work": the lazy
  `dlopen` of libgcc_s inside `pthread_cancel` fails with no address-space
  headroom left under `RLIMIT_AS`. (`core:thread/thread_pool.odin` calls
  `terminate` -> `pthread_cancel`.)
- The exact same odinc-built test binary (identical sha256 to the one the
  capped `odinc test` run executes) passes 1115/1115 standalone at 8 GB, 6 GB,
  5.5 GB and 5.2 GB caps and aborts with the identical message at 5.0 GB.
- Peak address space of the odinc-built test binary varies widely run to run:
  VmPeak measured 2.9 GB, 5.2 GB, and 7.8 GB (the aborting run, from its core:
  one 4 GB anon reservation + 16 x 32 MB thread stacks + heap); peak RSS
  1.5-4.1 GB. The oracle-built binary peaks at 2.75 GB VA / 1.0 GB RSS.
  With the 8 GB cap the high-peak odinc runs leave no room for the libgcc
  `dlopen`; the oracle has ample headroom.
- No regression in test outcomes: both compilers run the same 1115 tests and
  all pass whenever the process is not squeezed against the VA cap.

Production build: `odin build src/ -collection:src=src -no-bounds-check
-o:speed -define:VERSION=verify` succeeds with both compilers (oracle 29.5 s;
odinc served from its own cache), and both resulting `ols` binaries answer
`ols version` with the same output (`ols version verify`).

No fix was made in this round: no stdlib divergence was found, and the OLS
capped abort is a memory-footprint limit interaction (out of scope for a small
e2e-covered fix), documented above with the evidence.
