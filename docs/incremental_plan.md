# Incremental compilation improvement plan

Living plan, grounded in measurements from 2026-12-22 (OLS as the real program,
medians, private caches, `-show-timings`).

## Where we are

| scenario (OLS) | now |
| --- | ---: |
| warm no-op | ~8-15 ms |
| comment edit (image cache) | ~8 ms |
| one-proc code edit, daemon | ~45 ms OLS (was 71-100; M8.238) |
| one-proc code edit, fresh process | ~422 ms (was 496) |
| add/remove a plain proc, daemon | ~100 ms OLS (was a full rebuild, M8.231) |
| add an import alias for a loaded package, daemon | ~39 ms bst, 89 ms OLS (was a full rebuild, M8.234) |
| change a signature (small caller closure), daemon | ~27 ms hello, ~58 ms bst, ~87 ms OLS (was a full rebuild, M8.235) |
| add a constant and use it, daemon | ~47 ms hello, ~60 ms bst, ~99 ms OLS (was a full rebuild, M8.236; 467 before the replay fix) |
| edit one procedure body, OLS daemon | ~84 ms (was ~438: the partial replay was refused and the module re-emitted, M8.237) |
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

## 2. Daemon-path floor: 73 ms -> ~45 ms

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
- Remaining budget after M8.238: the emit replay (~15 ms: procedure loop 6,
  finish 6, cache store 4), the dependency stat scan (~2 ms) and the dynamic
  link (~2 ms patched; the daemon inherits the seed build's link cache); the
  post-reply image store and emission entry only block the next request when
  it is already queued. The load gate and the flattened #load fingerprint are
  warm in the daemon and stay valid across edits whose changed bodies have no
  #load expression.

## 3. Interface pruning to zero retry (28 diagnostics left)

Removing the retry makes the pruned OLS build succeed (~515 ms predicted vs
~670 ms today) and stops discarding a wasted attempt. Remaining classes are
documented in `docs/export_data_design.md` (const cascades, rewriter scope
collisions, ambiguous selectors, template AST retention).

Status after the canonical-image-id round (2026-12-23, same box): the retry
does **not** disappear. OLS with a warm interface cache but the whole-program
image removed still runs two attempts (total 560-1100 ms with machine load;
first pruned check sema ~245 ms, retried full check sema ~385 ms on a quiet
box; interleaved medians against the pre-round compiler 1110.6 vs 939.1 ms -
the smaller canonical type table removes thousands of table slots and
relocations, it does not remove the retry). Two independent triggers:
`interfaces.incomplete` (the marker, `ODINC_DEBUG_PRUNE_NO_RETRY` bypasses
it) and a package-emission replay miss (`pkg emit: no record for ...`, e.g.
`__pkg1$aprint`, which retries from source regardless of the marker).
Canonical type ids removed the id-order term from the emitted bytes but not
these retries, so the marker stays and there is no build-time win to record
yet. (The pruned attempt's binary cannot be isolated for OLS while the
emission-replay miss forces the retry; on the `pruned_diff` repro the id
blocks are gone - 0 of 148 keys differ - and only procedure order and the
5-procedure presence delta remain.)

The package-emission replay miss is fixed (`pkg_range_has_deep_eq`): a
deep-equality cut-over in one procedure rejected the entire store, so
later replays missed procedures that were never at fault. After the fix
the OLS replay build reports no `no record` line and no emission replay
miss; the remaining retry is the `interfaces.incomplete` marker alone
(unresolved names of pruned packages: a `raw_data` false positive and
`atomic_*` procedures). Interleaved medians with the fix (5 rounds, warm
interface cache, image removed per run): 879 ms before vs 839 ms after -
within the box's noise, because the retry is still paid. The pruned OLS
attempt is still not shippable: with the marker bypassed it now reaches
emission and traps on a global initializer whose target global the pruned
check did not materialize, so the marker keeps doing its job.

Status after the canonical-program-order round (2026-12-23): the program's
procedure list is now renumbered canonically after checking
(`checked.program_reorder_procs`), so a pruned and a full check emit in the
same order. `tools/pruned_diff.sh --force` reports `binary: IDENTICAL` (0 of
148 type-info keys shifted) and the seven emit-replay/session e2e cases that
an emission-only order change broke all pass. The retry itself is unchanged:
the remaining marker causes are still the pruned-package names (`raw_data`, a
false positive, and `atomic_*` procedures aliasing intrinsic stubs) plus
`__ptr_literal` global-init targets. With the marker bypassed the pruned OLS
attempt still traps in `emit_global_inits`: the interface descriptors of
`core:math`'s constants (`INT_ZERO`, `INT_ONE`, `INT_NAN`, `INT_INF`, ...)
point at synthetic `__ptr_literal` globals, which are neither uniquely named
nor exported, so a pruned check cannot materialize them. Interleaved medians
against the previous compiler (5 rounds, private warm caches, whole-program
image removed per run): 595.1 ms before vs 608.8 ms after - the canonical
order and always-on instantiation-key capture cost ~2%, and the retry is
still paid. Removing the retry needs the interface to carry those synthetic
globals (or the init descriptors' data inline), which is the remaining
interface-payload work.

## 4. Cold builds

OLS cold build, private cache removed per run, `-show-timings`, medians of 5.
The box is shared, so absolute milliseconds move with its load; the phase
shares and paired runs are what to compare.

This round (2026-12-23), baseline at the round's start:

| phase | ms | share |
| --- | ---: | ---: |
| packages load (discover 31, parse 36, symbols 7, rewrite 10, merge 4) | 120 | 6% |
| sema (bodies 387, ast_reach 71, signatures 35) | 620 | 31% |
| interface cache save | 52 | 3% |
| emit (procedure loop ~90%, finish 36, package store 43) | 503 | 25% |
| emit replay save | 34 | 2% |
| session persist save | 538 | 27% |
| image store | 15 | 1% |
| link | 10 | 1% |
| **total** | **1977** | |

After the round's changes (same box, later run): total 1506, sema 544,
emit 425, session save 262, packages load 91. The session save's own split
(one instrumented run): checked-program export 302, package identities 167,
type-table fingerprint 33, assemble+checksum+write 29.

Paired (5 interleaved rounds each, a compiler built at the branch base
against this round's, so the box's load drifts over both equally):

| phase | main | this round |
| --- | ---: | ---: |
| session persist save | 403.0 | **188.4** |
| emit | 374.3 | **344.5** |
| sema | 427.5 | 427.5 |
| packages load | 75.6 | 76.3 |
| **total** | **1420.8** | **1240.3** |

- **Parallel session save.** The save serialized every checked procedure
  record and re-tokenized every package file on one thread. Both are
  independent per item - a procedure record reads only its checked
  procedure, its AST declaration and shared read-only tables; a package
  identity reads only that package's files. They now run on the shared
  parallel range helper (`src/parallel`, moved out of the driver so
  `checked` can use it too) and the main thread writes the results in
  procedure/package order, so the payload is byte-identical whatever the
  worker count (unit test `test_session_roundtrip` exports with 1 and 7
  workers and compares). Save 538 -> 262 ms median; in one very loaded
  paired run export 511 -> 280 and package identities 195 -> 82.
- **Inlined code-buffer byte appends.** `append(&[dynamic]u8, b)` lowers to
  append_elem -> __dynamic_array_append -> mem_copy: ~100 instructions per
  byte, and the emitter writes 12.2M bytes per OLS build. `code_u8` stores
  the byte through the array's data pointer and bumps the length through the
  runtime's own `Raw_Dynamic_Array` view; all 232 per-byte append sites in
  the direct and SSA encoders use it. The persistence writer had the same
  shape (`resize(&buf, need)` per small value, 11.8M calls on a cold save),
  as did the type-table export writer. Callgrind on the OLS build:
  **15.37G -> 13.12G instructions (-14.6%)**, and the OLS binary is
  byte-identical to the baseline's.
- The bst check gate is unaffected: the changes only make generic buffer
  writes cheaper, so they can only lower bst check's instruction count.

### Parallel emission: the shared-state audit

The emit procedure loop is ~90% of emission (an instrumented run: procedure
loop 779 ms of 861, finish 36, package store 43, cache store 3, under heavy
load). Emitting procedures concurrently is *not* independent:

- `Module_Builder` carries the shared text/data/rodata buffers and the
  interned rodata strings (`rodata_strings`), the lazy type-info maps
  (`ti_offsets`, `ti_base_offsets`, `needed_ti_table`, `ti_names`), the
  helper offsets (`hash_bytes_off`, `eq_bytes_off`, ...) with the helper text
  they point into, the map/hasher/equal offset maps, the fixup lists, the TLS
  reference counter and list, and `deep_eq_pending`.
- Every one of those is written lazily *during* a procedure's emission, and
  rodata/data/type-info offsets end up baked into the emitted bytes and into
  fixup addends. The final layout is the serial first-touch order, so two
  workers that touch the same item (or touch different items in a different
  order) produce different bytes even though both are correct in isolation.
- The type table's lazy memos (`find_by_suffix`'s suffix memo) are also
  written from the backend path, so even "pure reads" of the type table are
  not read-only across threads.
- Provably independent per procedure: frame layout (reads the checked
  procedure and the type table only), jump relaxation (its own text range and
  fixup spans), and the content hash (already parallel).

### Two-phase parallel emission (built)

`src/backend/x64/parallel_emit.odin`. On OLS, 87% of procedures append
nothing to shared emission state and reference nothing created during the
procedure loop; with interned-string replay (below) 94% are accepted
(3591 of 3829 attempted on a full build; the rest fall back per procedure).

- **Phase A (parallel).** Each worker owns a shard: a `Module_Builder` whose
  text, fixup lists and relocations are private heap buffers, whose helper
  offset maps are private copies, and whose type table is a shallow copy
  with its lazy memos (`suffix_memo`, `name_index`, `nominal_cache`) reset so
  two threads never write one. Shared maps (`rodata_strings`, type-info
  offsets, ...) are read-only: a shard never writes them.
- **Interned-string requests.** A `rodata_string` miss in a shard appends to
  the shard's private rodata at a `SHARD_BASE`-tagged offset (`1 << 40`, so a
  shard offset can never be confused with a module one) and records the
  request; it does not touch the shared intern map.
- **Phase B (serial, procedure order).** Each accepted procedure's requests
  are replayed in order against the shared state: an existing string is
  shared, a new one is interned exactly where the serial loop would have
  put it (same owner). Every rodata reference of the procedure is re-pointed
  from the shard offset to the module one - the exact `blob - 4` lea addend
  first, since a blob's trailing range overlaps the next one's pre-addend,
  then interior references (UTF-16 terminators) in the tiling
  `[start, start + len + 2)` range. Then the text is appended and the fixup
  lists are copied with their text offsets, relocation indices and
  cross-list indices rebased. Merge cost on OLS: ~15 ms.
- **Per-procedure fallback.** A procedure that materializes a helper
  (`ensure_*` with no existing offset) or allocates data (static temps) is
  rejected: the shard truncates its buffers and the procedure is emitted by
  the reference path in phase B. The first acceptance round left 238 of 3829
  OLS procedures falling back (raw rodata 212, TLS 25, data 1); raw rodata and
  TLS are replayed now:
  - Raw rodata (abort/trap message blobs) is requested like interned strings
    but appended verbatim (`rodata_raw`); a `#load` blob records its element
    alignment instead of its local padding (`rodata_raw_aligned`), because the
    shared position differs - phase B pads the shared buffer itself.
  - A TLS reference needs no fallback: the displacement comes from the shared
    layout. The shard records the procedure's `tls_used` span and `tls_refs`
    delta; phase B appends them in order and fills the capture the serial path
    would. Only materializing the TLS address helper still falls back.
  Acceptance is now 3828 of 3829 (the one static-temp global-init procedure
  falls back), and phase B dropped from 92 to ~13 ms.
- **The package emission store keeps priority.** Phase B tries the stored
  replay before taking a shard result: a record is the byte-exact emission of
  an earlier build and writes shared state the shard could not have seen.
  (The parallel phase is skipped when any entry exists on disk; the replay
  check covers an entry a concurrent build creates meanwhile.)
- **Why it is byte-identical.** An accepted procedure saw exactly the
  shared state the serial loop would have had at its turn (everything from
  before the loop, and nothing from other procedures it cannot reference),
  and its requests are resolved in the serial order afterwards. The
  shared state evolves in the same order, so the module is the same. Verified
  by byte-comparing the produced binaries at `ODINC_PARALLEL_WORKERS=1` and
  `7` (repeated runs) on bst and OLS.
- **Shard isolation, beyond the buffers.** Emission can intern a type (a
  synthesized array or vector type): a shard's table copy owns a private
  `infos` array and is `frozen`, so the intern appends locally and skips the
  shared map write (the shard is rejected when the count grew; a shared
  append panicked the next serial procedure on an id past the table's end).
  The module error flags (`asm_error`, `unplaced_ref`) are part of the
  acceptance check - a swallowed one made a build exit 0 where the serial
  path fails - and relocation symbol names, built in the worker's arena, are
  copied to the heap for accepted records. The e2e suite is what found all
  three: the byte-identity checks alone did not.
- **Measured** (paired, 5 interleaved rounds against the previous round's
  compiler, same box and load for both): emit 380.8 -> 272.1 ms (-29%) and
  the whole OLS cold build 1329.8 -> 1216.0 ms (-114 ms); every other phase
  is within noise. Phase A is ~129 ms and phase B ~13 ms of the emit. The
  merge itself is ~10 ms and was left alone - it is under 1% of the build.
- Still serial inside a shard: a procedure needing a shared helper or data
  slot. The full request-replay design (replaying helper materialization,
  not just strings, with text segment splitting) would accept those too.

### Earlier round (M8.229)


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
- **Still open: sema is single-threaded.** The checker's body loop is ~62%
  of sema. It keeps one big mutable Checker plus global type/instantiation
  tables (a body check creates types, appends specializations and
  diagnostics), so per-thread Checker copies need a shared-state audit before
  any thread is spawned. Parallel checking across packages is a from-scratch
  decision; the upstream experimental parallel checker was removed. (Emission
  is audited in the section above.)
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
  An import whose package is *already* loaded is served since M8.234
  (below); a genuinely new package still falls back.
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

## M8.234 (tentative) - import additions: a new alias for an already-loaded package resumes

Status: implemented for main-file import additions whose package is already
part of the session's load. An import of a package the program has not loaded
still falls back: the daemon has no loader.

### The gap

A main-file import addition changes the import count, so `counts_equal` in
`incremental_apply_body_edits` rejected it (M8.231's table). But when the
package is already loaded, the flattened AST does not change at all: the
loader merges a package's files exactly once and a second import only adds an
alias. The checked program is then unchanged, and the request could be a pure
emission replay. Two things blocked it: the main file's rewrite happens before
the edit is applied and resolves `alias.name` selectors through the retained
alias tables (the new alias is not there yet), and the edit path had no way to
accept an import count change.

### Design

- **Plan before the rewrite** (`incremental_plan_added_import`): exactly one
  import added, every other import identical and in order, the effective alias
  (explicit, or the path's last segment, exactly as the loader derives it) new
  to the file, and the imported package matched among the loaded packages. The
  daemon cannot resolve collections, so the package is identified by the
  import path's relative part (after the collection prefix) being a whole
  suffix of the resolved package path - unique, or no plan. The alias tables
  must not already map the alias to a different package.
- **Register the alias** (`incremental_register_import_alias`): the alias is
  written into the rewriting context the rewrite reads (the main package's
  alias map, the main file's per-file alias table, the context's own map). The
  daemon exits on any later rejection of the request, so a registration can
  never leak into another request's rewrite.
- **Splice after the body hashes** (`incremental_try_added_import`): the import
  is inserted into the session's flattened import list at its position (the
  main file's imports are its prefix), the main-file counts and both skeleton
  hashes are recomputed, and the ordinary body-edit path continues - so a body
  edit of the same request that uses the alias goes through the normal
  re-check.
- **Alias confinement** (`incremental_import_alias_confined`): the alias may
  appear as an identifier only in the import itself and inside top-level
  procedure bodies. Adding an import changes how every `alias.x` selector in
  the file resolves; an unchanged body rewrites to the same AST it was checked
  from (its checked tree stays valid), and a changed body is re-checked - but a
  mention in a constant, global, type, signature or default would keep its old
  checked tree while a fresh build resolved it against the new alias. Files
  with nested procedures are refused (their bodies overlap the enclosing
  one's without being re-checked with it).
- **Anything else falls back**: a package outside the load, `_`/`.` imports,
  an alias already used by the file, removals, reorderings, several added
  imports, a simultaneous edit of other declarations, unparseable text, or a
  failed re-check.

### Measurements

`tools/incr_stream.py` (a new `import_alias_use` step: add `import s
"core:fmt"` and use `s.println` in a body), 5 repeats, medians, two binaries
(this tree and the main checkout at its base commit):

| step | hello before | hello after | bst before | bst after |
| --- | ---: | ---: | ---: | ---: |
| import_alias_use | 302.0 | **38.8** | 299.7 | **39.4** |
| import_add (new symbol used) | 339.0 | 342.0 | 338.2 | 337.7 |
| add_dead_proc | 41.9 | 41.3 | 42.5 | 41.6 |

`import_add` is unchanged: it also *uses* a symbol the program does not
contain (`strings.to_upper`), so the re-check cannot resolve it and the build
falls back - the import half alone is no longer the blocker there.

OLS (`src/main.odin` edits, private cache per round, 5 rounds, medians of the
`-show-timings` total; seed, add an import alias, body edit, signature edit,
global addition):

| step | before ms | after ms |
| --- | ---: | ---: |
| seed (cold build) | 1048.8 | 1047.5 |
| add import alias | 1096.2 | **89.4** |
| body edit | 106.8 | 74.9 |
| signature edit | 1111.3 | 1107.0 |
| add global | 1081.9 | 1080.6 |

The served OLS import request is ~89 ms: the main-file parse and rewrite, the
alias scan, the import splice and the emission identity replay.

### Verification

- Unit (`src/driver`): `test_added_import_plan` (one added import for a loaded
  package accepts; unloaded package, duplicate alias, two additions and a
  removal refuse; the registration writes all three tables),
  `test_import_alias_confined` (a body mention passes; a global, a signature
  and a nested procedure refuse), `test_import_path_matches_package` (whole
  suffix segments only, relative imports not modelled).
- E2E: `incremental_added_import_resumes` - an added unused import is served
  by the daemon (no `sema` line) and the binary matches a same-cache
  reference byte for byte; a new alias used by a re-checked body is served and
  matches; an import of a package outside the load falls back and builds the
  right program; an erroneous edit still fails with the checker's diagnostic.
  The reference uses the cache feature set with the daemon off instead of
  `ODINC_NO_CACHE=1` because a no-cache build of a program with imports
  differs by layout alone (pre-existing).
- A served import keeps the session entry usable: a following edit after the
  daemon is gone resumes from disk (`session resume`, no `sema`).
- Full e2e suite (1509 cases, including the whole incremental section) and the
  `src/driver` / `src/sema` unit suites pass.

## M8.235 (tentative) - signature changes: the changed procedure and its callers resume

Status: implemented for one changed signature of a plain top-level procedure,
when the transitive caller closure is small and every doubt resolves. It is a
daemon-path win: the on-disk session entry is still retired before loading (its
pre-load fingerprint changes), so a fresh process keeps doing the full check.

### The gap

A signature edit keeps every declaration count, so `incremental_apply_body_edits`
handled it like a body edit - but `hash_file_skeleton_base` differed (the
skeleton hashes parameter and return declarations) and the edit fell back
(M8.231's table). Resuming it naively is unsound: a caller's checked tree bakes
in the callee's signature (the call's result type, implicit argument
conversions, default arguments), so re-checking only the edited procedure would
leave every caller stale.

### Design

- **One changed declaration** (`incremental_try_signature_change`): the same
  procedure count, procedures aligned by name in order, exactly one whose
  `proc_skel_fp` differs. With the session's procedure put back, the whole file
  skeleton must equal the session's (`hash_file_skeleton`), so every other
  declaration - constant values included - is unchanged.
- **Plain procedures only** (`incremental_plain_proc_guard`, both the old and
  the new declaration), no `#load`, no procedure group or overload membership
  (`incremental_signature_name_unique`), and unchanged default arguments
  (`sig_defaults_changed`): a default's calls are part of reachability.
- **The re-check set is the transitive mention closure**
  (`incremental_signature_closure`): the changed procedure, then every
  entry-package procedure whose body mentions the name of a procedure already
  in the set, recursively. The scan lexes the main file and every
  entry-package file once (their text is retained); a procedure's own
  declaration name token and the package clause's name are not mentions. A
  mention outside a procedure body (constant, global, type, import), a mention
  in a signature, or a closure past `SIGNATURE_CLOSURE_CAP` (64) procedures
  refuses: those are references whose checked state would not be replayed. The
  closure over-approximates the callers rather than proving which references
  are calls.
- **The checked record is rebuilt in place**
  (`sema.session_change_proc_signature`, the declaration half of
  `session_add_proc` factored into `session_proc_decl_from_ast`): the procedure
  keeps its program index, so procedure order, name indexes and every
  index-based reference stay valid; only the declaration-derived state is
  replaced.
- `recheck_session_procs` then re-checks the whole closure, changed procedure
  first. Body edits of the same request must all be inside the closure. A
  guard after the re-check refuses if the program grew (procedures, types,
  globals, templates, instantiations, groups): a fresh check would not have
  the extra entries.

### What resumes and what still falls back

| action | result |
| --- | --- |
| add/change/remove a parameter or return type, call sites edited | resumes |
| changed procedure called from N procedures, closure <= 64 | resumes (all N re-checked) |
| more than 64 procedures in the closure | falls back |
| generic procedure, group member, foreign/asm/attributed procedure | falls back |
| mention outside a body (global init, constant, type, import) | falls back |
| simultaneous constant edit | falls back (the const path owns those) |
| simultaneous import addition | falls back (the import path owns those; it now verifies the import is the only change) |
| test mode | falls back |
| fresh process (on-disk session resume) | falls back (pre-load fingerprint gate) |

### Measurements

`tools/incr_stream.py`, 5 interleaved rounds, medians, default cache; hello and
bst (the two binaries are this tree and the same tree at its base commit):

| step | hello before | hello after | bst before | bst after |
| --- | ---: | ---: | ---: | ---: |
| signature_edit | 275.9 | **26.9** | 283.7 | **57.7** |
| body_edit (reference) | 39.8 | 38.2 | 69.9 | 70.2 |
| add_dead_proc (reference) | 39.1 | 38.0 | 38.9 | 39.2 |

The hello signature edit re-checks two procedures (the callee and main); bst's
also two (`search`, `main`), with a larger body each.

OLS (`src/main.odin -file`, a private cache, a daemon seeded per round; the
signature of `run` plus its one call site; 5 interleaved rounds, medians):

| step | before ms | after ms |
| --- | ---: | ---: |
| seed (cold build) | 1368.0 | 1398.0 |
| body edit (reference) | 425.0 | 449.0 |
| signature edit | 778.0 (full check) | **413.0** (daemon) |

The served OLS request spends ~18 ms re-checking the two procedures; the rest
is the emission replay (~450 ms), which dominates every served OLS request (a
body edit costs the same). Its binary differs from a fresh reference by
layout only - exactly like a served OLS body edit (both same-size diffs): the
replay re-emits changed procedures into the previous layout. The e2e cases
assert byte identity where the layout is canonical (the small programs).

### Why the on-disk session still falls back

The pre-load gate fingerprint (`preload_skeleton_fp_of`) hashes declarations
including signatures, so a signature edit retires the stored session entry
before it is loaded (`session_structural_edit_prunes`). Relaxing that gate is
a separate step: the daemon path already resumes the edit, and the next build
after it saves a session with the new skeleton.

### Fixes landed on the way

- `types.find_by_suffix`'s memo is a table-lifetime cache, but it lived in the
  table as a bare map header allocated with the ambient allocator. Inside a
  daemon request arena that memory dangles once the request ends, and - more
  fundamentally - a `checked.Program` is copied by value in several places
  (the driver keeps a copy of the session's program), so two copies held two
  map headers over one bucket array: a grow through one copy freed the buckets
  the other still pointed at. The old arena allocator hid the second free (an
  arena free is a no-op); with the map on the heap it aborted (SIGABRT in
  `map_set` from `find_by_suffix` during emission, reproduced after a full
  emission followed by a served signature edit). The memo is now a
  `Suffix_Memo` behind a pointer - every table copy shares one header - and it
  is allocated from the heap allocator, which also outlives the request
  arenas.
- The added-import path refreshed the skeleton hashes from the new file before
  checking anything else, so an edit that added an import *and* changed a
  signature would have been served as a pure replay of the old program. It now
  hashes a view of the session's declarations with the import spliced in
  against the new parse and refuses when they differ.

### Verification

- E2E (`tests/e2e.sh`): `incremental_signature_edit_resumes` - a parameter
  addition and a return-type change (call sites edited in the same request) are
  served by the daemon (no `sema` line) and match a daemon-off reference build
  byte for byte; a call site left incompatible still fails the build with the
  checker's diagnostic; a combined import-addition + signature edit falls back
  and produces the changed program. `incremental_signature_many_callers_falls_back`
  - a 70-caller signature edit exceeds the cap, falls back to the full check
  and still builds the right program.
- Unit (`src/driver`): `test_sig_defaults_changed` (unchanged defaults and a
  renamed default-less parameter pass; a changed, added or removed default
  refuses).
- `tools/incr_stream.py` (hello, bst) and the OLS stream, 5 interleaved
  rounds, medians.
- Full e2e suite.

## M8.236 (tentative) - bounded daemon memory

Status: implemented. The per-request RSS growth is 15x smaller on OLS and 2.3x
on bst, and what remains is bounded by a retirement budget.

### The gap

The incremental daemon is a long-lived process (five-minute idle timeout). It is
forked from a client build and inherits that build's arena, and an arena never
gives memory back: `delete`/`free` are no-ops on it. Every served request
therefore adds memory permanently - its main-file text and parse, the rewrite of
it, the re-checked procedures (the old checked trees are "freed" into the arena)
and the check's per-request indexes. Nothing reset any of it, so RSS grew
linearly with the request stream.

Measured with `tools/daemon_rss.py` (one alternating body edit per request,
private cache, RSS from `/proc/<pid>/status` and `smaps_rollup`, sampled after
the daemon's post-reply saves), 120 requests, base-commit binary:

| workload | RSS at 1 | RSS at 120 | growth |
| --- | ---: | ---: | ---: |
| hello | 349.4 MB | 398.9 MB | 48.3 MB |
| bst | 371.3 MB | 570.8 MB | 194.8 MB |
| OLS (30 requests, file entry) | 1320.7 MB | 1705.4 MB | 384.7 MB (12.8 MB/request) |

Two structures were growing:

1. **The temp allocator was never reset.** The emission path allocates its fold
   and jump-relax workspaces from `context.temp_allocator` (`src/backend/x64`
   `fold.odin`, `module_emit.odin`), and nothing in the process ever called
   `free_all` on it. In a daemon that is permanent growth per request; on OLS it
   was ~12 MB per request - most of the RSS growth - while the arena accounting
   (which does not see it) only moved ~2 MB.
2. **The persistent arena** accumulates the per-request parse/rewrite/re-check
   allocations above. Measured per request on hello: text 14 KB, rewrite 76 KB,
   re-check 292 KB (of which ~180 KB the check's own temporary indexes, ~115 KB
   the re-checked procedure's checked tree). On OLS a re-check is ~2 MB, mostly
   the checked tree of the edited procedure.

### Fixes

- `incremental_server_loop` calls `free_all(context.temp_allocator)` after every
  request: temp allocations are request-scoped by definition, and the request
  that made them has been fully served (reply and post-reply saves done).
- The daemon retires itself when its resident set grew past
  `DAEMON_MEM_GROWTH_LIMIT` (128 MB) since serving started:
  `incremental_daemon_over_budget` reads `/proc/self/status` VmRSS at the
  request boundary, and the loop unlinks the socket and exits. The request that
  crossed the budget is already served; the next build is an ordinary build
  that resumes the saved session when valid and spawns a fresh daemon, so the
  fallback is always correct. RSS, not the arena accounting, is the budget's
  figure: arena blocks are backed by huge pages, so committed RSS can exceed
  the bytes handed out.
  `ODINC_DEBUG_DAEMON_MEM_MB` overrides the budget (`0` retires after any
  served request; the e2e uses it).

### Measurements (after, same streams)

| workload | growth before | growth after | per request after |
| --- | ---: | ---: | ---: |
| hello (120) | 48.3 MB | 43.2 MB | 0.36 MB |
| bst (120) | 194.8 MB | 84.1 MB | 0.70 MB |
| OLS (40) | ~12.8 MB/request | 32.9 MB | 0.82 MB |

The remaining growth is the persistent arena's checked-tree and parse
allocations, which an arena cannot reclaim; the budget bounds it. With a 16 MB
budget over the same 120 hello requests the daemon's RSS stays in a sawtooth
under 352.8 MB (first generation 346.9 -> 352.8 MB, later daemons start lower
after their resume build: 277.8 -> 298.1, 277.7 -> 297.1 MB) instead of the
unbounded climb.

### Verification

- Unit: `driver.test_daemon_mem_budget` (the RSS read, budget comparisons, the
  negative-limit and unreadable-baseline cases).
- E2E: `incremental_daemon_memory_budget_retires` - with a zero budget the
  first edit is daemon-served and the daemon retires; the next edit is not
  served by it and its binary still matches a full build byte for byte.
- `tools/incr_stream.py` (hello, bst): every daemon-served step's binary
  matches the base commit's run step for step (the same layers, the same
  documented layout-only differences).
- `tools/incr_fuzz.py --workload hello,bst --seed 0,1 --steps 100`: 0 findings.
- Full e2e suite, and the incremental section with the cache forced on.

## Randomized incremental differential (`tools/incr_fuzz.py`)

A seeded random walk of supported edits over real programs, rebuilt after
every step through the daemon and compared against independent builds. It
stresses the incremental layers by history rather than by a hand-written
script: each step's result depends on everything the daemon and the on-disk
session saw before it.

Workloads: `hello` (inline single file), `bst` (`tests/src/bst.odin`),
`testing` (a test-mode package: `@(test)` procedures, no `main`, built with
`-build-mode:test`) and `ols` (the OLS source tree copied to scratch, entry
`src/main.odin` with `-collection:src=<scratch>/src`; `--ols-root` selects the
checkout). Edit classes: comment and whitespace appends, live body edits,
top-level const add/edit/remove, import-alias add/use/remove, dead-procedure
add/edit/local-rename/remove, global add/edit/remove, local renames, a
semantic error followed by its fix, `#branch_location`-bearing code, generic
instantiation edits (a call with a new type argument, a changed poly-typed
default), a reachable procedure added and called in one edit, a
still-referenced procedure removed (an error, then the fix) or uncalled and
recalled, entry-spelling switches (relative, `./relative`, absolute, package
directory), daemon restarts (the next build resumes the on-disk session), a
`kill -9` of the daemon while a request is in flight, and a revert to the
baseline. Every edit snapshots the source before it, so the walk only ever
undoes the last edit and later anchors stay valid; all randomness is seeded,
so a run is reproducible from `--workload/--seed/--steps`.

Per step the harness compares:

- byte identity against a fresh-cache build with the same cache features and
  the daemon off (`ODINC_NO_INCREMENTAL=1`) - the strict gate;
- success/failure and diagnostics against that build and against an
  `ODINC_NO_CACHE=1` build (both the set and the multiset of diagnostic
  lines);
- the produced programs' exit codes and stdout against both references
  (bst's tracking-allocator leak report is map-ordered, so equal line
  multisets count as equal).

`ODINC_NO_CACHE=1` is not a byte gate: a no-cache build is a different mode
family and differs from a cache-mode build even on the baseline `hello`
program (pre-existing, reproduced at main). Against the strict reference, a
same-size byte difference is the documented non-canonical layout of
incremental replay: it is reported as `layout` and not failed (strict mode
fails it too). A size difference, a success/failure disagreement, a
diagnostic difference or a behavioral difference is a finding; the harness
saves the source state, the binaries and the action log under
`<workdir>/findings/`.

```sh
ODIN_ROOT=$HOME/code/Odin tools/incr_fuzz.py --compiler bin/odinc
tools/incr_fuzz.py --workload hello,bst --seed 0,1,2 --steps 100
tools/incr_fuzz.py --workload ols --ols-root $HOME/code/ols --steps 100 --ref-mode same
tools/incr_fuzz.py --strict          # layout and diagnostic-order diffs fail too
tools/incr_fuzz.py --keep            # keep the scratch tree and the findings
```

Each run copies its workload to a scratch tree under `TMPDIR` (default
`/var/tmp`), gives it a private `ODINC_CACHE_DIR` and kills the daemons it
started (matched by `/proc/<pid>/exe` plus the private cache dir in their
environment). Each compiler invocation is capped by a timeout and an 8 GB
address-space limit.

Results (2026-12-23, this worktree, final compiler): five seeds x 150
steps for each of `hello`, `bst`, `testing` (both references) and `ols`
(`--ref-mode same`) - 20 runs, 3000 steps, 0 findings. 161 steps were
layout-only differences (hello 67, bst 9, testing 65, ols 20 of 750 each):
daemon-replayed emissions of the same size, non-canonical by design
(above). The daemon served 159-255 of every 750 steps per workload, and
after a restart the on-disk session served the next build (1-9 resumes per
run; 5-16 rejected, which is the documented fallback).

Earlier runs found four divergences, all fixed:

- a resumed session's type table lost the main package name, so emitted
  type-info names were unqualified (a few 16-byte blobs smaller than a fresh
  build's);
- a rejected resume left its diagnostics in the shared list, and the
  fallback full check printed every error twice;
- the daemon parsed the main file under its absolute path, so
  Source_Code_Location data (assertion messages) differed from a full
  build's;
- procedure records did not carry `is_global_init` / `is_disabled`: a
  resumed OLS build emitted 32 bytes less data, and a restored
  `@(disabled=true)` procedure was actually called.

The documented residual risks were then constructed explicitly and fixed
(2026-12-23):

- procedure records omitted `branch_file` / `branch_line_starts`
  (#branch_location) and the instantiation substitutions (`poly_names`,
  `poly_bounds`, `int_poly_names`, `int_poly_values`). A resumed build
  printed wrong branch locations, and a call with a poly-typed default
  argument could not be re-checked (the resume was rejected). Entry format
  v9 stores them (e2e `session_resume_branch_location`,
  `session_resume_poly_default`).
- the path-spelling fix kept the request's spelling per request, so two
  clients spelling the same absolute entry differently disagreed with the
  session's stored spelling. The daemon now refuses a request whose spelling
  differs from its baseline's (the client rebuilds and respawns), and the
  session slot includes the spelling (e2e
  `incremental_entry_spelling_consistency`).

The extended walk also found two more divergences, both fixed:

- a served edit that moved lines left every retained procedure embedding
  source positions (assert/panic messages, `#caller_location`, default
  arguments, `#branch_location`) with line data resolved against the old
  layout. Position-bearing procedures are now re-checked when the line
  layout changes (or the request is refused), and a restored session
  re-checks every position-bearing main-file procedure (e2e
  `incremental_line_shift_keeps_locations`).
- a partial emission replay captured the replayed procedures' fixup spans by
  copying them from the loaded cache. A re-emitted procedure before them can
  change the array lengths, so the saved cache held spans indexing another
  procedure's fixups - or past the end (a crash on the next replay), and an
  in-range wrong span silently replayed wrong call targets. Replayed
  procedures are now captured with `emit_range` over live lengths
  (docs/emit_replay.md).

### Round 3 (2026-12-23)

Coverage added for the newest resume paths: a constant added and used by an
edited body in the same request; an import alias added together with a
signature edit in one request (each half has a resume path, the combination
must fall back - recorded as a low-severity expectation); and a no-op
request while the daemon is made to retire on its memory budget
(`ODINC_DEBUG_DAEMON_MEM_MB=0`), so the next client races its exit on a stale
socket. The harness also draws the mid-request kill delay unconditionally
(the random stream used to depend on whether a daemon happened to be
running, so runs were not reproducible) and gained `--snapshot-before N`,
which keeps the exact pre-build state of step N.

Campaign: eight seeds x 200 steps for each of `hello`, `bst`, `testing` and
`ols` (6400 steps). 29 of 32 runs were clean; `hello` and `bst` were clean
everywhere. Three runs found a divergence, all after a session-served edit:

- `testing` seed 5: a resumed session's checked tree for a caller held
  `fuzz_gen(1)` with the integer default `9` while the source said
  `fuzz_gen(1.5)` (the program printed `10` instead of `10.5`). The source
  walk is deterministic, but the on-disk session state is not: daemons skip
  their post-reply saves when another request is already waiting, so a
  captured pre-step state can resume a different session than the finding
  did (verified: the snapshot resumes correctly). Documented as an open
  intermittent case; it is exactly the poly-substitution data the v9 record
  now carries.
- `ols` seeds 1 and 2: text one page larger / smaller than a full build
  after served edits (`live_recall`, `rename_local`; one differing byte is
  a type-info flag). The emission replay stores its reachability set and
  started every replay from it, trusting it blindly. Replays now recompute
  the program's reachability once per loaded cache and refuse the replay on
  any difference (`cache_reach_matches`); the once-per-cache cost is OLS's
  ~48 ms check walk on a ~450 ms request. The two OLS findings predate that
  check and were not re-proven against it (the campaign walk is not
  reproducible step for step under the old random stream); the residual
  class - a small text difference that page alignment amplifies - is noted
  here as open.

### Round 4 (2026-12-23): the two open cases closed

**Case 1 (testing seed 5, `10` instead of `10.5`) - a real correctness bug,
fixed.** The resumed session was not stale; the bug was in what happens when
a resume is *rejected*. `compile_and_link` seeds its procedure-hash memo with
the restored session's hashes and invalidates only the procedures re-checked
during the attempt. On rejection the fallback full check builds a different
program, but the memo stayed in use: the emission replay then saw a changed
procedure as unchanged and replayed its old bytes, and the next session
entry recorded hashes that did not describe its stored procedure records
(so a later resume trusted the old tree). Constructed deterministically: a
served main-body edit, a daemon restart, then a generic body edit (the
resume attempt fails on a generic template) - the binary printed the old
`7.5` instead of `10.5` before the fix and `10.5` after it. The fix destroys
the memo when the resume is rejected. The testing seed-5 walk (200 steps)
is clean afterwards; e2e `incremental_rejected_resume_resets_hash_memo`.

**Case 2 (ols seeds 1 and 2, one page larger/smaller) - closed with
evidence.** Re-run against current main twice each: every run 200 steps,
0 findings (4/5 and 3/3 layout-only). The reach-set verification from round
3 is the mechanism that can explain the closure; the OLS walk is
deterministic now, so the runs are reproducible.

### Round 5 (2026-12-23): longer campaign, no divergences

Ten seeds x 250 steps for each of `hello`, `bst`, `testing` and `ols`
(`--ref-mode same`), plus ten more `testing` seeds (the workload that found
the rejected-resume memo bug): 50 runs, 12,500 steps, **0 findings**. 734
steps were layout-only differences (the documented non-canonical layout of
incremental replay), the daemon served 3163 steps and the on-disk session
resumed 416 builds (776 rejected, the documented fallback). No source change
came out of this round.

### Round 6 (2026-12-23): structured edit-sequence fuzz

`tools/incr_edit_fuzz.py` (documented in `docs/incr_fuzz.md`) generates a
seeded multi-file program and a scripted edit sequence (body insert/delete/
reorder, signature param rename/type/default, const edits, struct field
add/remove, procedure add/remove, import add/remove/alias, polymorphic and
when-group edits), rebuilding after every edit through the daemon and
comparing byte for byte with a fresh-cache build of the same source.
50 seeds x 14 edits: 0 findings, 41 layout-only, oracle-matching.
`--single-file --restart-every 3` (session resume from disk) on 10 seeds
found 4 steps of one behavior-neutral but non-byte-identical replay: cached
type-info needs survive a removal from a replayed module (+528 bytes,
documented in `docs/incr_fuzz.md`). The same campaign found a real
miscompile: an import addition plus a use of a newly reachable proc-group
member was served with the callee unchecked, so the binary hit its trap stub
(SIGILL). Fixed in `368156f6` (e2e `incremental_import_added_reach_matches`).

## M8.236 (tentative) - constant additions: a new top-level constant resumes

Status: implemented for one added top-level constant whose name is new to the
program and whose value the session can resolve. It is served by the live
daemon; a fresh process retires the stored session entry at the pre-load gate
exactly like a signature edit.

### The gap

A constant addition changes the declaration counts, so
`incremental_apply_body_edits` rejected it (`counts_equal`, M8.231's table) and
the build fell back to a full check. But a constant is not a program entry: its
value is inlined where it is used and no checked procedure or global stores its
index. The checked program is unchanged by the addition itself - only the
constant environment has to learn the new name - and a body edited in the same
request can then be re-checked against it.

### Design

- **Alignment** (`incremental_try_added_const`, the added-procedure shape over
  `hash_const_decl` fingerprints): exactly one new declaration may be
  unmatched, every old one must match exactly once (so a simultaneous
  constant value edit is not this path), and the file skeleton with the added
  declaration put back must equal the session's - every other declaration and
  constant value is unchanged.
- **Guards**: no `when` condition (it selects declarations at load time), not
  poly nested (generic body), and no `#load` in the expression or type (the
  flattened load fingerprint is cached).
- **The splice** (`sema.session_add_const`): the declaration is inserted into
  the flattened AST at its source position (the main file's constants are the
  prefix). The constant environment's entries stay one per declaration in
  declaration order: the new entry is inserted and every entry is re-pointed at
  its declaration's new slot; the name index's stored entry indices shift and
  the new name is registered in its sorted position (an imported package may
  declare the same name); the pointers nested `when` groups and overrides keep
  into the declaration array are re-mapped; and the array-length pre-pass runs
  so the name also works in type positions (`[N]int`).
- **The name must be free** (`session_const_name_free`): no procedure,
  constant, global, type, import alias (explicit or derived from the path), or
  overload group may share it. A redeclaration is an error in a full build,
  and a shadow would change how existing names resolve.
- **Eager resolution**: the new declaration is resolved immediately, like a
  full check's constant validation. A lazy entry would let an erroneous
  constant be accepted when nothing references it; a failed evaluation falls
  back so the full check reports the diagnostics.
- **The body-edit path continues**: a body edited in the same request is
  re-checked against the new constant. A post-re-check guard refuses if the
  check appended a procedure, type, global, template, instantiation or group -
  a fresh check would not have the extra entries.

### What resumes and what still falls back

| action | result |
| --- | --- |
| add a constant, unused | resumes (pure emission replay) |
| add a constant and use it in an edited body | resumes |
| add a constant and use it in a type position | resumes |
| constant that does not check | falls back (the full check reports it) |
| constant used as a type alias | falls back (the alias is registered by the full declaration pass) |
| `when`-guarded or poly-nested constant | falls back |
| `#load` in the constant | falls back |
| simultaneous other edit (second constant, proc, global, import, type) | falls back |
| name colliding with another declaration | falls back |
| test mode | resumes (verified by a manual `odinc test` stream) |
| fresh process (on-disk session resume) | falls back (the pre-load gate hashes declaration counts and values, so the entry is retired before it is loaded - same as a signature edit) |

### Measurements

`tools/incr_stream.py` (a new `const_add` step for hello: add `TAG :: " tag"`
and use it in a re-checked body; bst's existing `const_edit` already adds
`INORDER_SEP` and uses it), 5 interleaved rounds, medians, the two binaries are
this tree and the same tree at its base commit:

| step | hello before | hello after | bst before | bst after |
| --- | ---: | ---: | ---: | ---: |
| const addition | 276.7 | **46.6** | 295.9 | **60.0** |
| body edit (reference) | 37.1 | 37.5 | 67.1 | 65.9 |

The addition is served with a full emission (the re-checked body's string data
changes rodata, which the partial replay refuses), so the served cost is the
re-check plus the full emit; an unused addition replays every procedure.

OLS (`src/main.odin -file`, a private cache, a daemon seeded per round; add
`STREAM_TAG :: " tag"` and use it in the `log.error` of `run`; 5 interleaved
rounds, medians of `-show-timings` total):

| step | before ms | after ms |
| --- | ---: | ---: |
| seed (cold build) | 1439.2 | 1466.1 |
| body edit (reference) | 417.0 | 418.2 |
| constant addition | 1041.2 (full check) | **407.7** (daemon) |
| constant value edit | 417.9 | 399.3 |
| global addition (still a fallback) | 1035.5 | 1044.0 |

The served OLS request is ~408 ms, essentially the emission floor of any
served OLS request (~377 ms emit+link in a manual run): the added constant
drops the emission cache identity, so the request re-lays the module out and
its binary is byte-identical to a daemon-off reference build.

### Verification

- E2E (`tests/e2e.sh`): `incremental_add_const_resumes` - a constant added and
  used by a re-checked body is served by the daemon (no `sema` line) and the
  binary matches a `ODINC_NO_CACHE=1` build byte for byte; an unused addition
  replays every procedure; an erroneous constant still fails the build with
  the checker's diagnostic; a constant used as a type falls back to the full
  check and still builds the right program.
- Unit (`src/sema`): `test_session_add_const` - additions at the end and at
  the front keep entries and the name index aligned, resolve the new name and
  leave existing lookups correct; an erroneous constant and a redeclaration are
  refused.
- `tools/incr_stream.py` (hello, bst) and the OLS stream, 5 interleaved
  rounds, medians.
- Full e2e suite.

## Guards for every step

Byte-exact `tools/incr_diff.py` differentials, session round-trip unit tests,
the incremental e2e section, OLS binary + LSP `initialize` byte-identity, and
"any doubt falls back to a full check".

Status after the twentieth round (2026-12-23): the OLS pruned check no
longer sets the incomplete marker. The `__ptr_literal` targets of core:math's
constants are carried inline in the interface init descriptor, and `raw_data`
and the `atomic_*` intrinsic names are exempt (they lower by name, so an
unresolved call cannot mean anything else in a full run); with canonical type
ids and canonical program order the earlier raw_data replay-identity failure
does not recur. The retry still happens, now only from package-emission
replay misses: `__pkg3$delete_key$5521` has no portable instantiation key
(`inst false`), and `__pkg19$getenv` / `__pkg3$_cleanup_runtime` are marked
reachable by the record-based reach expansion but were never emitted by the
producing full build, so no record exists. Median OLS build with a warm
interface cache and the whole-program image removed: 596 ms (5 runs) - the
retry is still paid, so there is no build-time win yet. Removing it needs the
record/reach closure to be complete for those procedures (or a replay proof
that their calls cannot happen).

Status after the twenty-first round (2026-12-23): the record-based reach
seeding now follows the stored call graph from procedures that are actually
reachable instead of seeding every record callee as an AST root
(`pkg_emit_collect_reach_edges` + `Ast_Reach.reach_edges`). The OLS retry is
unchanged: the remaining package-emission misses are a specialization created
by the pruned check without a portable instantiation key
(`__pkg3$delete_key$<serial>`), a procedure with no stored record
(`__pkg3$_cleanup_runtime`), and a foreign stub that is exempt
(`__pkg19$getenv`). Median OLS build with a warm interface cache and the
whole-program image removed: 591 ms (5 runs). The pruned attempt still cannot
be isolated for a sha256 comparison or the OLS suite; the incomplete marker is
no longer set, so what remains is emission-store coverage, not reachability
over-approximation alone.

Status after the twenty-second round (2026-12-23): the keyless synthesized
specialization now carries its portable key and stub procedures skip the
package replay, so the `delete_key` and `getenv` misses are gone. The retry
remains: the OLS replay next aborts on the entry package's procedures without
stored records and on a stored call to a specialization the pruned program
did not materialize. The round-21 reach-edge narrowing was reverted (it left
`os.is_tty` unmaterialized while its caller replayed). OLS warm-interface
build: ~600 ms, unchanged; the pruned binary still cannot be isolated for a
sha256 comparison or the OLS suite.
