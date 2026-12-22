# How incremental compilation works in odinc

Source snapshot: `main` at `12c55d9` (2026-12-19).

This is a layered set of caches plus a conservative in-memory edit daemon. It is not one general fine-grained incremental compiler.

The main implementation lives in:

- `src/driver/driver.odin`
- `src/driver/cache.odin`
- `src/driver/incremental.odin`
- `src/driver/interface_cache.odin`
- `src/driver/emit_persist.odin`
- `src/driver/package_emit_cache.odin`
- `src/sema/sema.odin`

## 1. Exact whole-program image cache

For an unchanged build, `odinc` can reuse the final linked executable directly.

- The cache key includes the compiler fingerprint, root source hash, package/import graph fingerprint, backend/test flags, and a marker for pruned builds.
- A manifest under the cache directory records `statx` size, mtime, ctime, and inode for imported files and directories. Root source contents are bound by the main source hash.
- On a hit, `cache_fast_hit` or the package-loader precheck callback loads the cached image and writes it to the requested output path without sema or codegen.
- A source, dependency, compiler, backend, or build-flag change causes a miss.

This is all-or-nothing binary reuse, not incremental recompilation.

## 2. In-memory edit daemon

After a successful non-pruned direct-backend build, `compile_and_link` calls `incremental_finalize_baseline`, then `incremental_spawn_server`.

The parent process forks a child daemon holding an `Incremental_State`:

- `sema.Session`: checked program, AST file, `Const_Env`, templates, instantiations, proc groups, and `proc_index_of_apd`;
- body and skeleton hashes;
- import and compiler fingerprints;
- imported-file and directory statistics;
- package rewrite context;
- the previous `x64.Emit_Cache`;
- allocators and table-size guards.

There is no file watcher. The next `odinc build` connects to a Unix socket keyed by absolute source path, cache directory, compiler fingerprint, `ODIN_ROOT`, and test mode. The server polls for requests and exits after an idle timeout or fallback.

In a cache-on e2e run the harness reaps daemons from completed cases while the suite runs: `tests/e2e.sh` keeps the live set within a count and RSS budget by terminating the oldest idle ones, so a full run stays at a few GB instead of accumulating hundreds of daemons. The synchronous sections that assert daemon behavior run no concurrent cases, so no daemon is reaped while a case depends on it.

For a request, `incremental_handle_request`:

1. Stats imported dependencies. If an imported file or directory changed, it tells the client to fall back and exits. The editable root file is expected to change and is re-read from disk.
2. Parses and rewrites the new root file.
3. Requires top-level declaration counts to match. Adding or removing top-level procs, types, globals, imports, and similar declarations is a fallback.
4. Hashes every procedure body.
5. For body-only edits, replaces the changed AST bodies in the retained `Session.file`, then calls `sema.recheck_session_procs` only for those AST indices.
6. Maps changed AST procs to checked-program proc indices and calls `emit_and_link_cached`. Unchanged procedures are replayed from the in-memory `Emit_Cache`; changed ones are re-emitted.
7. Writes the executable, updates the image cache and manifest, replies with timings, and then saves persistent emission state.

Constant-value edits have a narrower path: `plan_const_edits` and `apply_session_const_edits` update the retained constant environment, after which affected and dependent procedures are rechecked. This path bails out for generic/template dependencies, new type/proc/global table entries, or other state that could make replay differ from a fresh build.

If the daemon cannot handle an edit, it unlinks its socket and returns `Fallback`. The same client invocation then performs a normal full `compile_and_link` and respawns a fresh daemon. That fallback is internal, not a user-visible build failure.

Generic or polymorphic procedure changes, declaration changes, import/dependency changes, reachability/layout changes, and some context/signature mismatches commonly force the full path.

## 3. Persistent caches after the daemon dies

Daemon state is in memory, but several disk caches survive process exit.

### Package interface/export-data cache

`interface_cache.odin` stores per-package checked interfaces, keyed by:

- compiler fingerprint;
- package index and package content fingerprint;
- transitive interface keys of direct dependencies.

`odinc check` can skip reading, parsing, and sema for validated packages and synthesize their declarations from the interface blob. Builds can also prune packages when `ODINC_BUILD_IFACE` is enabled, but pruned builds additionally need replayable package emission records.

### Package emission cache

`package_emit_cache.odin` and `src/backend/x64/pkg_emit_cache.odin` store emitted package code and records keyed by package interface and backend format.

A pruned build has a strict rule: every reachable non-foreign procedure from a pruned package must be replayed from this store. Any miss aborts the pruned attempt and retries once from full source.

### Persistent emission replay

`emit_persist.odin` serializes the daemon’s `Emit_Cache`, procedure names, per-procedure checked-content hashes, globals fingerprint, relocations, fixups, and layout state.

The disk key includes:

- compiler fingerprint;
- backend, register allocator, pass mode, and test flag;
- imported package graph fingerprint;
- main-file skeleton hash.

A fresh build loads and fully revalidates the entry: format/version/key, procedure names by index, globals and static initializers, program shape, type-table fingerprint, reach sets, and per-procedure content hashes. Unchanged procedures replay emitted bytes and fixups; changed procedures are re-emitted. Any validation mismatch is a full emission.

A body edit can therefore reuse the entry, while a declaration, import, dependency, compiler, or backend change generally creates a new key.

## 4. Environment knobs

- `ODINC_NO_CACHE=1`: disables every disk cache feature and the daemon gating; effectively the clean full pipeline.
- `ODINC_NO_INCREMENTAL=1`: disables daemon connect/spawn only; image, interface, package, and emission disk caches remain enabled.
- `ODINC_CACHE_DIR`: cache location.
- `ODINC_CACHE`: comma-separated cache features (`iface`, `build_iface`, `emit_replay`, `pkg_emit`, `session_persist`, `link_cache`, `gc`); default all, `none` disables all, `all,-feature` disables one.
- `ODINC_CACHE_MAX_MB`: disk cache size budget in MB (default 2048, `0` = no budget).

## Cache collection

The disk cache is collected on cache open (once per process, `src/driver/cache_gc.odin`). Every entry embeds the compiler fingerprint in its key, so entries of a compiler that fell out of a short recent set (`<cache>/gc.state`, 4 fingerprints) are swept once they are older than the grace window (10 minutes, protecting concurrent in-flight writes). `ODINC_CACHE_MAX_MB` bounds the total: at most once an hour the least-recently-modified entries are evicted. A collector holds `<cache>/.gc.lock`; live daemons hold `<cache>/.daemon.lock` shared, so a sweep is skipped while one runs. `ODINC_CACHE=...,-gc` opts out.

## Bottom line

The fast edit loop is serial in-memory sema and emit replay for conservative root-file body or constant edits. Multi-package work is parallel during parsing and lowering, but package sema is not parallel, and imported dependency changes generally invalidate the daemon.

Across fresh processes, `odinc` layers content-addressed image, interface, package-emission, and emission-replay caches, with full source rebuild as the universal fallback.
