# Stdlib re-audit against the fbea30ba6 oracle (2026-12-24)

Re-audit after the ~240 commits since the 2026-12-23 checkpoint
(`docs/stdlib_audit_fbea30ba6.md`): when representation, type layout/identity,
constant eval, strings, bit sets, slices, maps, `for &` binding, defer replay,
diagnostics, parser robustness and incremental session formats v10/v11 all
changed, so stdlib compatibility was re-verified.

Method: `tools/official_chunks.sh` exactly as documented (merged-file method of
`tests/run.sh` / `tools/mk_official_test.py`, 8 chunks per suite, jobs 2).
odinc at `verify/stdlib-reaudit`, based on main `e9931487`; oracle
`/home/server/code/Odin` at `fbea30ba6` (dev-2026-12). A failure identical
under the oracle is environmental, not a divergence. No suite diverged:
**26/26 suites byte-identical to the oracle, 0 regressions.**

## Suite table

Prior = status recorded in `docs/stdlib_audit_fbea30ba6.md` (audit or its
2026-12-23 checkpoint); or/od = failing tests counted from `FAILTEST` lines in
the concatenated chunk output, today.

| suite | prior | chunks | or fails | od fails | diff | today |
|---|---|---|---|---|---|---|
| strings | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| math | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| container | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| sort | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| strconv | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| bytes | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| slice | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| encoding/json | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| reflect | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| fmt | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| os | BOTH_FAIL_EQUAL | 8/8 | 2 | 2 | 0 lines | PASS (same 2 failing tests both sides) |
| io | ODINC_DIVERGE (build failure, fixed elsewhere) | 8/8 | 0 | 0 | 0 lines | PASS |
| time | ODINC_DIVERGE (4 tz tests, no longer reproduced) | 8/8 | 0 | 0 | 0 lines | PASS |
| sync | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| mem | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| path/filepath | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| text/regex | MATCH (fixed 31/36 in the audit) | 8/8 | 0 | 0 | 0 lines | PASS |
| encoding/csv | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| encoding/base64 | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| encoding/hex | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| unicode | BOTH_FAIL_EQUAL | 8/8 | 1 | 1 | 0 lines | PASS (same failing test both sides) |
| hash | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| encoding/ini | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| testing | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| text/scanner | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |
| thread | MATCH | 8/8 | 0 | 0 | 0 lines | PASS |

The 2 `os` failures (`test_clone`, `test_temp_names_ignore_context_random_generator`)
and the 1 `unicode` failure fail identically under the oracle - environmental /
upstream, unchanged from the recorded audit.

## Full suite

`ODIN_ROOT=/home/server/code/Odin ODINC_NO_CACHE=1 TMPDIR=/var/tmp E2E_JOBS=2 ./tests/run.sh`:
unit tests pass; e2e **1714 ok, 1 failed, 0 skipped, 0 quarantined**. The one
failure is the load-flaky bst timing gate (216 ms in suite at load ~10; best of 5
standalone 98 ms warm, 169 ms cold with `ODINC_NO_CACHE=1` at load ~3 - the
documented ~160 ms cold-minimal number). The pre-existing
`llvm.test_emit_llvm_scalar_corpus` unit failure remains (accepted). No ir SSA
flakes this run.
