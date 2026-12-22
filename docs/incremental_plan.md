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
| one-proc code edit, daemon | 38-46 ms (file/dir entries) |
| one-proc code edit, fresh process | 496 ms |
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

- Reuse the persistent daemon socket across invocations: already the case
  (socket keyed by cache dir, absolute entry, test mode, compiler fingerprint
  and ODIN_ROOT; five-minute idle timeout; a stale socket fails the client
  connect and the next full build rebinds it). The spawn is once per daemon,
  not per invocation - a served request's client-to-server delta is ~1 ms.
- Removed the per-request whole-program walks and the on-path reallocations
  (M8.228): the load-gate verdict and the flattened `#load` fingerprint are
  cached per session, the dependency-edit path reuses the link cache, the
  output image is written in place instead of through `O_TRUNC`, the replay
  reserves its array capacities, and an empty re-check builds no indexes.
- Remaining budget: the emit replay (~25 ms: procedure loop 10, finish 14,
  cache store 4) and the dependency stat scan (4 ms); the post-reply image
  store and emission entry only block the next request when it is already
  queued.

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
  Done: see M8.230 below (cache collection on open + size budget).

## M8.230 (tentative) - cache eviction and size budget

Implemented in `src/driver/cache_gc.odin`; collected on cache open, once per
process, so a warm build pays one state-file read and nothing else.

Inventory: everything under `<cache>/` is keyed by the compiler fingerprint,
directly or through its key: whole-program images, manifests and check
validation stamps at the top level (`<32 hex>.bin/.man/.val`), interface
blobs and prune manifests (`iface/`, `iface/m/`), package emission entries
and their side locks (`pkgobj/<32 hex>.bin[.lock]`), checker sessions
(`session/`) and emission replay (`emit/`). A compiler update strands every
entry, and nothing used to remove them.

Design:
- `<cache>/gc.state` remembers the last 4 compiler fingerprints (newest
  first) and the last sweep time. A fingerprint that fits in the set only
  updates it; one that falls out triggers a sweep, because entries cannot be
  attributed to a single fingerprint from their hashed names - they are all
  dead for the new compiler anyway.
- The sweep deletes entry files older than the 10 minute grace window (the
  in-flight writes of concurrent builds); stale temp files and orphan side
  locks go too.
- `ODINC_CACHE_MAX_MB` (default 2048, `0` = no budget) bounds the total: at
  most once an hour the least-recently-modified entries are evicted until
  the cache fits.
- `<cache>/.gc.lock` serializes collectors. Live incremental daemons hold
  `<cache>/.daemon.lock` shared for their lifetime, so a sweep is skipped
  while one runs. Package emission entries are only removed while their side
  lock is free.
- `ODINC_CACHE=all,-gc` opts out; `ODINC_NO_CACHE` disables it with every
  other cache feature.

Measured on the real multi-GB cache (hardlinked private copy):
3.22 GB / 164k files -> 2.15 GB under the default budget (78,915 files
removed, 2.3 s), then -> ~0 after the fingerprint sweep (79,772 files). Warm
hits survive: OLS is still a whole-program cache hit (11.9 ms) afterwards.

Tests: unit `src/driver/cache_gc_test.odin` (naming filter, fingerprint LRU,
wipe, grace window, budget order, lock handling); e2e
`incremental_cache_gc_fingerprint`, `incremental_cache_gc_keeps_warm_hits`,
`incremental_cache_gc_opt_out`; the full e2e suite stays green (1497 cases),
as do the driver unit tests, `tools/incr_diff.py` stdlib suites (byte-exact)
and an OLS build+run.

## Guards for every step

Byte-exact `tools/incr_diff.py` differentials, session round-trip unit tests,
the incremental e2e section, OLS binary + LSP `initialize` byte-identity, and
"any doubt falls back to a full check".
