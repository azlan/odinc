# Incremental compilation improvement plan

Living plan, grounded in measurements from 2026-12-22 (OLS as the real program,
medians, private caches, `-show-timings`).

## Where we are

| scenario (OLS) | now |
| --- | ---: |
| warm no-op | ~8-15 ms |
| comment edit (image cache) | ~8 ms |
| one-proc code edit, daemon | 71-73 ms (dir and file entries) |
| one-proc code edit, fresh process | ~422 ms (was 496) |
| cold build | ~1.4-1.9 s |
| session import | 236 ms (was 595) |
| link | 16 ms fresh / 2 ms daemon-patched |

The layers, in order: whole-program image cache (token-stream identity per
file), interface pruning (export data), persistent emit replay (per-proc
hashes), persistent checker session (entry format v6, per-file declaration
identity and per-proc body identity), the live daemon, and the incremental
link cache.

## 1. Fresh-process code edits: 496 ms -> ~250 ms

Done (M8.227, docs/session_persist.md): the entry is mmapped, the payload is
validated by one stored checksum instead of re-hashing every procedure, the
type table is validated by its raw hash instead of a re-export, and a resumed
build reuses the pruned variant's manifest. 496 -> ~422 ms on the plan's
machine (567.9 -> 422.5 interleaved on a loaded one).

- Remaining: deserialize lazily - only the procedure records the edit needs to
  validate/re-check (payload import is still ~113 ms; needs a materialization
  boundary for every consumer of a procedure body).
- Warm the emit-replay load (19 ms) from the same entry.
- Guards: every resumed byte still re-validated; any doubt falls back.

## 2. Daemon-path floor: 73 ms -> ~40 ms

- Keep a daemon per cache dir across invocations (persistent socket) so short
  edit-build loops do not pay the ~25 ms spawn.
- Re-measure emission after the recent SSA/encoding rounds; the rest of the
  budget is write (9 ms) and image store (15 ms).

## 3. Interface pruning to zero retry (28 diagnostics left)

Removing the retry makes the pruned OLS build succeed (~515 ms predicted vs
~670 ms today) and stops discarding a wasted attempt. Remaining classes are
documented in `docs/export_data_design.md` (const cascades, rewriter scope
collisions, ambiguous selectors, template AST retention).

## 4. Cold builds (~1.4 s)

- Interface pruning already helps (bst check 60 vs 95 ms).
- More sema caching via export data; package parsing and sema dominate.
- Parallel checking across packages is a from-scratch decision (the upstream
  experimental parallel checker was removed).

## 5. Robustness and coverage

- Rename-saves stay heuristic (entry-name listing) - keep it conservative.
- Extend the single-file body-edit treatment to test mode and multi-file edits.
- `~/.cache/odinc` is multi-GB: add eviction keyed by compiler fingerprint.

## Guards for every step

Byte-exact `tools/incr_diff.py` differentials, session round-trip unit tests,
the incremental e2e section, OLS binary + LSP `initialize` byte-identity, and
"any doubt falls back to a full check".
