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
| add/remove a plain proc, daemon | ~100 ms OLS (was a full rebuild, M8.231) |
| cold build | ~1.1 s (was ~1.4-1.9) |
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

## 4. Cold builds (~1.1 s, was ~1.4-1.9 s)

Landed (M8.229; OLS cold build, medians of 5 runs, private cache removed per
run, `-show-timings`):

| phase | before | after |
| --- | ---: | ---: |
| packages load (discover+parse+merge) | 80 | 85 |
| sema (of which bodies) | 454 (284) | 453 (281) |
| interface store save | ~200 | 37 |
| emit | 373 | 377 |
| emit replay save | 68 | 36 |
| image store | 93 | 14 |
| daemon spawn | 21 | 18 |
| **total** | **1330** | **1078** |

Load, sema and emit are unchanged within the run-to-run noise of the shared
box (the wins are the three store/replay phases). The bst check gate is
unaffected: 110 ms cold (gate 150), and a warm no-op OLS build is 6.6 ms.

- **Code identity from the loader's token streams.** The whole-program cache
  manifest stores a comment-insensitive identity per source file, and on a
  cold cache it produced them by reading and tokenizing every file *again*
  after the build. The parse workers already lex every file; they now mix the
  same hash (`packages::code_identity_tokens`) into the pending file record
  and `manifest_write` consumes it (entry files and build-tag-excluded files
  still fall back). Image store 93 -> 14 ms.
- **Interface store.** `interface_save` rebuilt the whole-program origin map
  and the enum payload once per package, and exported packages serially.
  Both are shared read-only inputs now, and the per-package blobs (own key,
  own file, read-only program) are stored on parallel workers after the
  table's one-time export state (nominal-name cache, builtin prefix) is
  materialized, so workers only read the table. ~200 -> 37 ms.
- **Emission-replay hashes.** The replay save hashes every reachable
  procedure before exporting; hashing is pure per procedure and writes only
  its own slot, so it runs on the same parallel helper
  (`ODINC_PARALLEL_WORKERS`, 0 = inline). Serial and parallel hashes were
  compared in-process for all 5977 OLS procedures: equal. 68 -> 36 ms.
- Interface pruning already helps the warm path (bst check 60 vs 95 ms).
- **Still open: sema and emission are single-threaded.** The emit procedure
  loop is ~88% of emission and the checker's body loop is ~62% of sema. The
  checker keeps one big mutable Checker plus global type/instantiation tables
  (a body check creates types, appends specializations and diagnostics), so
  per-thread Checker copies need a shared-state audit before any thread is
  spawned. Parallel emission has the same shape (one `Module_Builder` with
  shared rodata interning and fixup lists). Parallel checking across packages
  is a from-scratch decision; the upstream experimental parallel checker was
  removed.
- The interface blobs are already nondeterministic run to run (map iteration
  order in the declaration payload) independently of the store's threading;
  the parallel store adds no new ordering dependency (each package's blob
  depends only on that package's read-only inputs).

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

## M8.231 (tentative) - structural edits: a procedure addition or removal resumes

Status: implemented for plain top-level procedure additions and for removals
of procedures the session never checked. Signature changes, imports and
globals still fall back (below).

### The fallback reasons, per action

`incremental_apply_body_edits` (the shared main-edit path of the daemon and of
the on-disk session resume) requires identical declaration counts and an
identical skeleton except constant values. A structural edit breaks one of
them, so it fell back to a full check:

| action | where it was rejected |
| --- | --- |
| add/remove a procedure | `counts_equal` (proc count) |
| add a global | `counts_equal` (global count) |
| add an import | `counts_equal` (import count); the rewrite also needs the package loaded |
| change a signature | skeleton base hash (`hash_file_skeleton_base`) |
| change a constant | resumes (const plan), bst's falls back when the const is generic-reachable |

The on-disk session entry is also gated before loading for structural edits:
`preload_skeleton_fp_of` (main-only parse) hashes the declarations, so the
entry is not even a candidate (`session_structural_edit_prunes`).

### Design

- **Alignment** (`incremental_try_added_proc` /
  `incremental_try_removed_proc`): old and new main-file procedures are
  matched by declaration skeleton (`hash_proc_skeleton`: name and signature,
  no positions, no body). Exactly one procedure may be unmatched and every
  other one must match exactly once; all remaining bodies must be unchanged
  (a simultaneous body edit could make the added procedure reachable, and a
  reachable one would be emitted into the previous layout instead of a full
  build's).
- **Skeleton identity**: with the added/removed procedure put back, the file
  skeleton must equal the session's (`hash_file_skeleton` over a temporary
  file), so every other declaration and constant value is unchanged. The
  added or removed procedure must not carry `#load` (the flattened load
  fingerprint is cached).
- **Plain procedures only** (`incremental_plain_proc_guard`): top-level,
  non-generic, with no attribute whose registration lives in the full
  pipeline (`@(test)`, `@(init)`, `@(export)`, foreign, `when`, `@(disabled)`,
  `@(link_name)`, asm, deferred procs, atomic attributes).
- **The splice**: the procedure is inserted/removed in the flattened AST
  (the main file's procedures are its prefix), and the parallel tables shift
  with it: `proc_index_of_apd` (`-1` for a never-checked procedure), the
  per-procedure body hashes, and every dependency file's procedure range
  (`incremental_reindex_dep_ranges`, the same source-id grouping
  `incremental_capture_dep_files` builds). The skeleton hashes are recomputed
  and the cached load-gate verdicts invalidated.
- **The check** (`sema.session_add_proc`): the new procedure's signature is
  resolved against the session's type tables (the declaration pass of a
  top-level procedure without nested scope), a checked record is appended,
  and `recheck_session_procs` checks its body. Afterwards the record is
  destroyed and the program's name indexes are rebuilt, so `program` (and the
  emission cache captured from it) is exactly the previous one: the request
  is a pure emission replay. The procedure stays in the AST as a checked-clean
  but un-charted entry; a later body edit of it is checked afresh the same
  way, and if something makes it reachable (a caller edit) the recheck cannot
  resolve it and the request falls back.
- **Removal**: only a procedure with no checked record can be dropped (one
  added this way, or pruned by the session's load), and its name must not
  belong to another checked procedure or group. Nothing is checked - the
  program is untouched.
- **Any doubt falls back**: an attribute, a generic, a new type in the
  signature or body (the type table must not grow: its fingerprint is part of
  the emission cache identity), a new global/template/instantiation/group, a
  `#load`, an error in the new procedure (the full check reports the
  diagnostics), or a simultaneous body edit.

### Measurements

`tools/incr_stream.py`, 5 interleaved rounds, medians, default cache; hello
and bst:

| step | hello before | hello after | bst before | bst after |
| --- | ---: | ---: | ---: | ---: |
| add dead proc | 355.8 | **42.3** | 361.8 | **43.6** |
| edit it | 44.4 | **23.4** | 42.4 | **23.7** |
| edit it again | 24.1 | **11.2** | 24.2 | **11.9** |
| remove it | 356.7 | **11.3** | 382.1 | **11.8** |
| signature edit | 309.0 | 310.7 | 322.1 | 306.8 |
| add proc + call it | 365.9 | 366.8 | 367.5 | 359.9 |
| remove called proc | 347.9 | 355.5 | 367.8 | 381.6 |
| add import | 346.9 | 337.6 | 353.7 | 347.3 |

OLS (`src/main.odin -file`, a private cache, a daemon seeded per round, the
same stream: add a dead helper, edit it, add an import, change its signature,
add a global, remove it), 5 rounds, medians; the full-check rows are noisy
because the machine is shared:

| step | before ms | after ms |
| --- | ---: | ---: |
| seed (cold build) | 1743.3 | 1766.7 |
| add proc | 1907.2 | **100.2** (daemon) |
| edit it | 108.8 | **59.1** (daemon) |
| add import | 1971.8 | 1866.3 (fallback) |
| signature edit | 2213.8 | 1719.5 (fallback) |
| add global | 1827.9 | 1716.5 (fallback) |
| remove proc | 1807.9 | 1897.7 (fallback: a daemon respawned by an earlier fallback had checked it) |

The added-procedure request on OLS is 99 ms: 22 ms re-parse+rewrite of the
main file, the rest the session's per-request indexes, the body check and the
emission replay.

### Why the rest still falls back

- **Signature change**: the checked record's locals/returns are baked into
  every caller's checked tree, so the procedure and every caller would have
  to be re-checked, and re-emitting them into the previous layout is not
  byte-identical to a full build.
- **Import addition**: the new package must be loaded, flattened and
  rewritten into the session's package tables; the daemon has no loader.
- **Global addition**: globals are emitted unconditionally, so the data
  layout (and the emission cache identity) change; a resumed global would
  have to be placed exactly where a full build places it.
- **Removing a checked procedure**: the checked program would have to be
  renumbered.
- **Adding a procedure and calling it in the same edit**: the caller's body
  changes, which the alignment refuses (see above); a later call edit also
  falls back because the added procedure has no checked record to resolve
  against.

### Verification

- E2E (`tests/e2e.sh`): `incremental_add_proc_resumes` - a dead helper added
  to the main file is served by the daemon (no `sema` line), the binary is
  byte-identical to an `ODINC_NO_CACHE=1` build; a body edit of it resumes
  too; a semantic error in it still fails the build with the checker's
  diagnostic; removing it again produces the right program.
  `session_added_proc_edit_resumes` - after the daemon dies, editing the
  added procedure in a fresh process resumes the on-disk session (no
  `sema` line) and matches a clean build byte for byte.
- Unit: `src/sema` and `src/driver` suites.
- `tools/incr_stream.py` (hello, bst, the table above) and the OLS stream.
- Full e2e suite.

## Guards for every step

Byte-exact `tools/incr_diff.py` differentials, session round-trip unit tests,
the incremental e2e section, OLS binary + LSP `initialize` byte-identity, and
"any doubt falls back to a full check".
