# Incremental compilation plan

Status note: this is the working plan. Current results live in AGENTS.md and
`docs/emit_replay.md` / `docs/export_data_design.md`.

## Goal

A rebuild after an edit must do only the work the edit invalidated.
Concretely:

- daemon path: already ~15 ms for a body edit (target: keep);
- fresh-process path: an edit build must beat a full check substantially
  (today it usually does not, because the check dominates);
- never a stale binary: every replayed byte must be re-validated, and any
  doubt must fall back to a full build.

## What exists (default-on)

- Incremental daemon: per-proc recheck and per-proc emission replay.
- Whole-program cache (no-op rebuild ~8 ms).
- Interface cache (export data) for `check` (prunes 22/30 bst packages).
- Persistent emission replay for builds (entry reloaded and re-validated
  across processes).
- Package emission store (default-on after a 53/53 corpus differential).

Validation standard: 53-suite corpus differential with incremental builds
compared byte-for-byte against independent full builds of the same source,
plus the full e2e suite and the self-host fixed point.

## Phases

### Phase A - interface pruning must become a timing win

Interface pruning (the `build_iface` feature of `ODINC_CACHE`; design in
`docs/iface_payload_manifest.md`) is at
parity, not a win: the pruned check is ~50% faster but one uncovered
procedure discards the attempt.

1. Program-independent record identities: records currently use
   `__pkgN$` flattened names; key them by package path + original name
   (mangle only at materialization).
2. On-demand checker procedures (`bounds_check_error_loc`, generated TLS
   state, `MAP_CELL_RECIPROCALS`): give each a canonical identity that a
   pruned run can materialize, or carry the body-level reach closure in the
   interface payload.
3. Strict closure proof stays mandatory: a replayed procedure's full
   transitive dependency set must be present and reachable, or the attempt
   aborts to a plain retry (the `sys/posix` counterexample is a regression
   test in `tools/emit_replay_diff.py`).
4. Acceptance: the `build_iface` feature beats the baseline on bst and hello
   edit builds, with the 53-suite differential total. Only then is it
   considered for default-on.

### Phase B - the link step

After the check, linking (~22-40 ms) dominates the remaining build time.

1. Measure link phases (layout, relocation, symbol resolution, write).
2. Incremental linking: reuse the previous image when only a few sections
   changed (e.g. patch changed sections + re-run relocation for affected
   symbols), or at minimum cut the write/sort costs.
3. Acceptance: measurable instruction-count win on the bst edit build,
   byte-identical output vs a full link.

### Phase C - fresh-process overheads

- Whole-program emission entry load/save (~8-10 ms each) is off the daemon
  path but still on every fresh process. Compact the entry (delta encoding,
  fewer fields) or load lazily.
- Package store maintenance: trimming is in place for the emission store
  (14 days / 16 entries); apply an equivalent policy to the package store
  and keep entry sizes down.

### Phase D - daemon robustness

- Keep the daemon state consistent across restarts (entries refreshed after
  served rebuilds - done).
- Add regression tests for daemon restarts, cache corruption and concurrent
  clients.

## Acceptance criteria (overall)

- The 53-suite differential stays 53/53 with incremental builds byte-identical
  to full builds, in the default configuration and with `ODINC_NO_CACHE=1`.
- Self-host fixed point stays byte-identical.
- An edit build without the daemon is at least 2x faster than a full check
  once Phase A lands; the daemon path stays ~15 ms.
- No cache setting may ever produce a stale executable: every entry is
  re-validated, and a mismatch is a full rebuild.

## Non-goals / out of scope now

- Frontend (lexer/parser/sema) throughput work: stopped by user decision
  (2026-12-18). Anything in that area is out of scope for this plan.
- Cross-machine cache sharing and network caches.
- Caching the linker's final executable by content key alone (would need the
  whole input closure in the key; the current whole-program cache already
  covers the no-op case).
