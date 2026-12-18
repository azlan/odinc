# Persistent emission replay for builds

Status: **implemented, on by default** when the disk cache is enabled
(`ODINC_EMIT_REPLAY=0` opts out), direct backend only. Any validation miss
falls back to a full emission; correctness never depends on the cache. Design and implementation of the emission half of persistent
incremental builds; the front-end (interface) half and why it is gated on this
are described in section 8.

Related: `docs/export_data_design.md` (per-package interface store),
`docs/package_emit_cache.md` (per-package emitted-code store),
`src/driver/emit_persist.odin`, `src/backend/x64/emit_cache_io.odin`,
`src/backend/x64/proc_hash.odin`.

## 1. Why

A plain `odinc build` after a one-line edit re-checks and re-emits everything
unless the whole-program image cache hits - and an edit invalidates it. The
incremental daemon already replays unchanged procedures in memory (~15 ms
rebuilds), but its state dies with the process: an idle timeout, a compiler
rebuild, a cleaned cache or a moved source all lose it.

Measured on this machine (`tests/src/bst.odin`, 8 interleaved rounds, median):

| build after a body edit | emit ms | total ms |
| --- | ---: | ---: |
| fresh process, replay off | 30.9 | 247.3 |
| fresh process, replay on | 5.9 | 232.1 |
| daemon (in-memory replay) | - | 66 |

The daemon is still much faster because it also skips re-checking. This slice
persists the emission half, so a fresh process no longer starts cold, and it is
the prerequisite for persisting the check half (section 8).

## 2. What is persisted

The daemon's in-memory replay state is `x64.Emit_Cache`: the previous module's
text/rodata/data, per-procedure ranges (text span, fixup spans, data
contributions), every fixup list (calls, proc values, bounds, type info, map
info/cells), relocations, memoized helper offsets, the type-info region, global
and TLS layout. `emit_cache_export`/`emit_cache_import`
(`src/backend/x64/emit_cache_io.odin`) serialize exactly that state, plus:

- the procedure name list (index-aligned with the program),
- one checked-content hash per procedure (`x64.proc_content_hash`).

The content hash covers every field of the checked procedure tree that
emission reads (statements, expressions, locals, asm maps, flags). It is the
per-procedure identity: a procedure whose hash is unchanged has identical
checked content, so its emitted bytes are reusable.

## 3. Keying

```
emit_key = H(compiler fingerprint,
             "odinc-emit-replay-v1",
             backend, regalloc, passes,
             test-mode flag,
             imported package graph fingerprint,
             main file skeleton hash)
path = <cache>/emit/<emit_key>.bin
```

- The **imported graph fingerprint** is the one `packages.load_program`
  already accumulates for the whole-program cache: for every imported file its
  resolved path, included flag and contents, transitively. It is the
  dependency closure - editing any dependency, adding a file, changing a build
  tag or `ODIN_ROOT` changes it.
- The **skeleton hash** is the daemon's `hash_file_skeleton`: every main-file
  declaration's skeleton (procedure signatures and flags, type declarations,
  constants with their values, globals, imports, foreign specs) but *not*
  procedure bodies. A body edit keeps the entry valid; a declaration edit does
  not.
- Backend flags and the test flag are explicit; the compiler fingerprint
  already binds the parser mode and the compiler binary.

The main file's path is not in the key: the entry is a function of the program,
not of where it lives, and the skeleton plus the import graph pin the program.

## 4. Validation (why a stale binary is impossible)

A loaded entry is re-validated against the freshly checked program before any
byte is replayed:

1. **Format**: magic, version, key, payload length; every count is
   bounds-checked against the remaining input before an allocation.
2. **Procedure identity**: the stored name list must equal the program's
   procedure names index by index. A reordered, renamed or added procedure
   invalidates the entry.
3. **Globals fingerprint**: order, names, types, static values, string and
   aggregate bytes and runtime-init descriptors of every global. The entry
   stub's `.data` and init calls are replayed from the entry, so a body edit
   that changes a `@static` local's initializer - which changes no count -
   must invalidate it.
4. **Program shape**: `x64.emit_cache_compatible` - procedure/global/type
   counts, the type-table fingerprint, reach sets, and that the previous
   emission needed no shared helper code.
5. **Per-procedure hashes**: the changed list is every reachable procedure
   whose current content hash differs from the stored one. Everything else is
   replayed; the changed ones are re-emitted, and the replay itself refuses
   (falling back to a full emission) if a changed procedure moves `.data` or
   `.rodata`, if reachability changed, or if a helper target cannot be remapped.

Even when all checks pass, the replay only produces the same bytes the emitter
would: the e2e test compares the replayed binary with a full build byte for
byte.

## 5. What the key closure buys

| change | effect |
| --- | --- |
| procedure body (main) | same key; only that procedure (and dependents by hash) re-emitted |
| declaration, constant, type, import list | skeleton hash changes -> new key, full build |
| any imported file | import graph fingerprint changes -> new key, full build |
| compiler rebuilt | compiler fingerprint changes -> new key |
| backend/regalloc/passes/test mode | key changes |
| corrupt/truncated entry | rejected by the reader, full build |
| program shape changed | shape validation fails, full build |

## 6. Format

`src/backend/x64/emit_cache_io.odin`, version 2:

```
magic[8] "ODINEC01"
u16 version, u16 flags
u32 n_hashes   (u64 a, u64 b, string name)*
bool valid, bool freestanding, u32 backend,
int proc_count, int global_count, int type_count, u64 types_fp, bool helpers_empty,
pod[] reach, pod[] reach_globals, pod[] needed_ti_keys,
bytes text, bytes rodata, bytes data,
u32 n_relocations (EIO_Reloc, string symbol)*,
pod[] offsets, Proc_Emit_Range entry, pod[] proc_ranges,
pod[] call_fixups, pod[] proc_value_fixups, pod[] helper_call_fixups,
pod[] hasher_value_fixups, pod[] bounds_fixups, pod[] ti_fixups,
pod[] ti_table_relocs, pod[] map_info_fixups, pod[] map_cell_fixups,
int ti_data_start, pod[] ti_addends, i64 ti_table_addend, Proc_Emit_Range ti_region,
pod[] hasher_entries, pod[] equal_entries, pod[] map_info_entries, pod[] map_cell_entries,
int hash_bytes_off, int eq_bytes_off, int hash_cstr_off, int eq_cstr_off,
pod[] global_offsets, pod[] tls_offsets, int tls_template_off, int tls_template_size,
int tls_block_size, int tls_align, int tls_registry_off, int tls_lock_off, int tls_addr_off
```

`pod[]` is a `u32` count followed by the native bytes of the array (the blob is
local to one compiler and machine; the compiler fingerprint is part of the
key). The driver wraps it with a 52-byte header binding magic, version, key,
payload length and the globals fingerprint.

Size on `hello`-class programs (fmt imported, 1109 procedures): 1.77 MB. Load
(read + parse + hash validation) costs 8.2 ms, save costs 5.1 ms, against the
~25 ms of emission the replay removes.

Enabling:

```
ODINC_EMIT_REPLAY=0        # opt out (on by default; ODINC_NO_CACHE disables it too)
ODINC_EMIT_REPLAY_DEBUG=1  # stderr diagnostics: entry, validation, sizes
ODINC_NO_INCREMENTAL=1     # bypass the daemon (cache tests and benchmarks)
```

## 7. Measurements

`bst.odin` and a `fmt`-importing program, 8 interleaved rounds per
configuration, fresh source path per round (no daemon, no whole-program cache
hit), warm interface/cache directories, no `ODINC_NO_INCREMENTAL` effect on
codegen (the session check path is the same). Medians:

| program | emit off | emit on | total off | total on |
| --- | ---: | ---: | ---: | ---: |
| bst | 30.9 | 5.9 | 247.3 | 232.1 |
| hello (fmt) | 30.0 | 5.5 | 242.5 | 229.8 |

480 procedures replayed for bst (1 emitted), 401 for hello (1 emitted). The
share of the total is small because the check still dominates (~165 ms of a
230 ms build); that is the next section.

## 8. Next: the front-end half (interface store in builds)

`odinc check` already serves imported packages from their interface blobs
(~35% off bst check, 25/30 packages). A build cannot do that yet: emission
consumes checked bodies, and a package served from its interface materializes
declarations, not bodies.

Landed prerequisite (this slice): generic specializations are now first-class
in the emission caches. The checker captures their portable instantiation key
(`types.instantiation_key`) in every build that has an emission cache in play
(`capture_insts`), and the per-package emission store identifies a
specialization record and its call fixups by that key instead of the serial
suffix in its name (docs/package_emit_cache.md). On bst this raises the
per-package replay from ~375 procedures (no specializations) to 450 (44
specializations).

Still required before the interface store can be enabled for builds:

1. **Reachability closure.** The backend computes reachability from checked
   statements; a pruned procedure has no body, so its callees are never marked
   reachable and a replay would resolve them as missing. The reachability pass
   must expand over the stored records of reachable pruned procedures to a
   fixpoint (the same fixpoint a full build computes from the bodies).
2. **Strict replay invariant.** Every reachable non-foreign procedure of a
   pruned package must come from the emission store; the first miss must abort
   the emission (not silently emit an empty body). The emit loop needs an
   abort path (`require_replay` per procedure) that the driver converts into a
   retry from source with all packages parsed.
3. **Retry loop in `compile_and_link`.** Parsing, loading, checking and
   emitting are one linear flow today; a pruned attempt needs a second attempt
   with `force_full`, resetting the merged AST, diagnostics and package state
   (the check path already does this in `check_file`).
4. **Image cache aliasing.** A pruned build's import fingerprint equals the
   full build's (pruned packages contribute their real content fingerprints),
   so its image must never be stored under the shared whole-program key: the
   pruned path needs its own key space (or no image store), otherwise a later
   full build could be served the pruned image.
5. **Byte identity.** The pruned checked program contains interface
   materializations the AST run does not; the differential must compare
   behavior (and, where the reachable set matches, bytes) rather than assume
   identical output.

A first integration attempt implemented 1-4 and was measured, then reverted:
the pruning attempt itself is correct (a fully covered local package prunes,
replays and matches a normal build byte for byte; an uncovered one retries from
source), but the e2e sequence was not stable - the same build sometimes stored
a stub record for a pruned procedure. Two real defects were found and fixed on
the way (they stay in `src/backend/x64/pkg_emit_cache.odin`): a procedure that
emitted shared helper code *inside* its own range was cacheable (the helper is
patched immediately and never appears in a fixup list), and the interface-body
skip (`iface_apd`) applies to procedures of *parsed* packages whenever their
interface blob is loaded, which for \`check\` only loses diagnostics (the
interface was produced by a successful check) but for codegen would emit empty
bodies. Pruning for builds needs that body-skip scoped to skipped packages and
a stable end-to-end differential before it is enabled.

The per-procedure hashing here is deliberately orthogonal to that step: it
decides reuse from exactly what emission consumes, so it stays correct when the
front end starts importing interfaces.

## 9. Tests

- `tests/e2e.sh` "persistent emission replay":
  - a body edit in a fresh process reports `emit replay (...)` and the replayed
    binary is byte-identical to a full build;
  - editing a dependency invalidates the entry (no replay, new result);
  - a corrupted entry is rejected and the build still succeeds;
  - a daemon-served rebuild refreshes the on-disk entry;
  - a `@static` local initializer edit invalidates the entry (globals
    fingerprint);
  - with `ODINC_EMIT_REPLAY` unset the replay still happens (default on).
- `src/backend/x64/emit_cache_io_test.odin`: export/import round trip of every
  field group with a deterministic byte-identical re-export, and rejection of
  garbage/truncated input.
- The 53-suite corpus differential (section 11).

## 10. Limits

- Replay is skipped when the previous emission used shared helper code
  (`helpers_empty`), and the daemon's replay compatibility rules apply
  (same shape, type table and reach sets). A changed procedure that moves
  `.data`/`.rodata` also forces a full emission.
- Store maintenance: entries older than 14 days are removed and at most 16 are
  kept (oldest first), trimmed after each save. The entry is refreshed by full
  builds and by daemon-served rebuilds, so a restarted daemon resumes from the
  last served request.
- Only the direct backend and non-LLVM builds persist.

## 11. Corpus differential

Method: the 53 official suites of the AGENTS.md passing list, each merged into one
program by `tools/mk_official_test.py` and mirrored so `#load` paths resolve
(the harness of `docs/export_data_design.md` S11). Per suite, with a frozen
compiler binary:

| run | configuration | purpose |
| --- | --- | --- |
| e1 | replay on, own cache dir | seeds the emission entry |
| e2 | replay on, after a comment-only edit | whole-program cache misses, skeleton and bodies unchanged: the entry must replay (asserted from `-show-timings`) |
| e3 | replay on, after a second comment edit | the refreshed entry replays again |
| b2 | replay off, fresh cache dir, same source as e3 | independent reference |

Compared: the e2/e3/b2 executables byte for byte, plus exit status and stdout
of e2 vs b2 when run.

Result: **53/53 suites agree, 0 divergences** (798 s wall, 4 jobs). 49 suites
exercised replay - from a few hundred procedures (`strings` 717) up to the whole
`slice` suite (13,170 replayed, ~11-14 s per replayed build); 2 did not
(`fmt`, `nbio`: shared helper code makes the module ineligible for replay) and
2 are fail-equal (`os`, `odin`: the merged program is rejected identically with
replay on and off). Every replayed executable was byte-identical to the
independent replay-off build, and every run produced identical output. One
`crypto` run hit the run timeout under load; the binaries were byte-identical
and it agrees when re-run alone.

Dependency-touch invalidation is not reproducible inside the corpus (the Odin
tree is read-only there); it is covered by the e2e dependency-edit test and by
the key construction in section 3 (the imported graph fingerprint is an input
of the key).

e2e: the full suite with `ODINC_EMIT_REPLAY=1` forced on: 706/707, only the
load-flaky bst 150 ms check gate failing (243 ms at load average 5.4); with the
shipped default (on): 707/708, again only the bst gate (255 ms at load average
10). All unit tests and the export-data differential are green in both runs.

Decision: **on by default** (`ODINC_EMIT_REPLAY=0` opts out). The differential
is total over the corpus (53/53, no divergence), every replayed executable was
byte-identical to an independent full build, and an entry is re-validated
before any byte is replayed, so a stale binary is impossible by construction.
The cost is one entry write per program identity (about 5 ms and 1.7 MB for a
fmt-importing program), paid back by the next build of the same program.

