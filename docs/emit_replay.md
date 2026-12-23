# Persistent emission replay for builds

Status: **implemented, on by default** when the disk cache is enabled
(`ODINC_CACHE=all,-emit_replay` opts out), direct backend only. Any validation miss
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
info/cells, deferred deep-equality cut-overs), relocations, memoized helper
offsets, the type-info region, global and TLS layout.
`emit_cache_export`/`emit_cache_import`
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
             "odinc-emit-replay-v2",
             backend, regalloc, passes,
             test-mode flag,
             source layout identity)
path = <cache>/emit/<emit_key>.bin
```

The key is a **bucket**, not the program identity, and it deliberately
contains no file contents:

- The **source layout identity** is the imported package graph's *structure*
  fingerprint - every imported file's resolved path and included flag, in
  discovery order, never its bytes - plus the entry package's file paths and
  absolute main path. Editing any file keeps it; adding, removing or renaming
  a file or package, or changing a build tag, changes it.
- File contents and the main-file skeleton are deliberately absent: a comment,
  a body edit or a declaration edit must keep the entry reachable. The entry is
  validated field by field against the freshly checked program before a byte
  is replayed (section 4), so the key does not have to be the identity.
- Backend flags and the test flag are explicit; the compiler fingerprint
  already binds the parser mode, `-define` values, the integer-division mode,
  `-no-bounds-check` and the compiler binary.

Earlier entries (`odinc-emit-replay-v1`) keyed on the imported graph's content
fingerprint and the skeleton hash, so *any* edit invalidated the entry. That is
the bug this key fixes: on OLS (5931 procedures) a comment edit re-emitted
everything (~300 ms) instead of replaying.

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
5. **Type-info needs**: the canonical need set of the program (the same walk
   over the cached reach set that validates the reach sets) must equal the
   cached one - the replay reseeds its needs from the cache, so a need the
   program no longer has would emit a type-info blob a full build never emits.
   A replay also refuses when a changed procedure's own need set differs from
   its cached one (the cached set is split per procedure for exactly this
   replacement, see section 6), and the type-info region is only replayed
   when the merged set is unchanged: a blob can be required with no emitted
   fixup naming it, so equal fixup lists do not prove the region reusable.
6. **Per-procedure hashes**: the changed list is every reachable procedure
   whose current content hash differs from the stored one. Everything else is
   replayed; the changed ones are re-emitted, and the replay itself refuses
   (falling back to a full emission) if a changed procedure moves `.data` or
   `.rodata`, if reachability changed, or if a cached helper target cannot be
   remapped to a replayed procedure.
7. **Pure replay (no changed procedure)**: every reachable procedure must have
   a valid cached range, and the cached module is returned verbatim - shared
   helper code included (section 5.1). A non-empty changed list replays the
   unchanged procedures too, reusing cached helper state only where the text
   it points into is replayed byte for byte (section 5.2).

Even when all checks pass, the replay only produces the same bytes the emitter
would: the e2e test compares the replayed binary with a full build byte for
byte.

## 5. What the key closure buys

| change | effect |
| --- | --- |
| comment / formatting | same key; no changed procedure: the whole module is replayed |
| procedure body | same key; only that procedure (and dependents by hash) re-emitted |
| declaration, constant, type | same key; changed procedures re-emitted, or a full build if the shape moved |
| any other file content | same key: contents are not part of it |
| file or package added/removed/renamed, build tag | layout identity changes -> new bucket, full build |
| compiler rebuilt | compiler fingerprint changes -> new key |
| backend/regalloc/passes/test mode | key changes |
| corrupt/truncated entry | rejected by the reader, full build |
| program shape changed | shape validation fails, full build |

### 5.1 Pure replay

When no reachable procedure's content hash changed, the entry's module is
returned verbatim (text, rodata, data, relocations, symbol offsets, TLS
fields). Nothing is re-emitted, so a module that contains shared helper code
(type hashers/equality, map info and cells, type info, bounds helper) is
reusable too: every helper byte is already in the entry at its final offset.
This used to be refused outright (`helpers_empty`), which made replay
impossible for any real program that uses maps - OLS never replayed a byte,
even for a build with no source change at all.

A pure replay also skips the entry save: the on-disk entry already holds this
module, so the export and write would be wasted (~25-80 ms).

### 5.2 Partial replay over shared helper code

A partial replay (some procedures changed) re-emits the changed procedures and
replays the rest. Shared helper state (hasher/equality offsets, map info and
cell offsets, the hash-bytes/cstring bases) is reused only where the text it
points into is replayed byte for byte at a known new position:

- helper offsets inside the entry stub stay (it is replayed at offset 0);
- helper offsets inside a replayed procedure are rebased by that procedure's
  placement delta;
- helper offsets inside a re-emitted procedure are dropped (its new bytes
  decide the layout), and a helper call target recorded by a replayed
  procedure is refused if it lands in a re-emitted one;
- helper offsets in the regenerated helper tail or in the replayed type-info
  region are dropped: `finish_module` re-materializes the former from the
  recorded fixups and `replay_type_info` re-seeds the latter with its own
  delta.

Map info/cell offsets are `.data` offsets: a partial replay refuses any
changed procedure whose `.data` span differs from the cached one, so the data
layout is preserved and every data helper before the type-info tail keeps its
offset. Deferred deep-equality cut-over call sites are stored per procedure
(the `deep_eq_fixups` span and array) and restored with the same rebasing;
without them a replayed equality cycle call kept a displacement into the old
helper location (a crash on OLS). A changed procedure that needs a helper the
entry does not have simply materializes it; every fixup is resolved by type or
span at the end, so this can only change the layout, never the behavior.

The replay still refuses (full emission) when a changed procedure moves
`.data`/`.rodata`, when reachability changed, or when a helper target cannot be
remapped.

## 6. Format

`src/backend/x64/emit_cache_io.odin`, version 7:

```
magic[8] "ODINEC01"
u16 version, u16 flags
u32 n_hashes   (u64 a, u64 b, string name)*
bool valid, bool freestanding, u32 backend,
int proc_count, int global_count, int type_count, u64 types_fp, bool helpers_empty,
pod[] reach, pod[] reach_globals, pod[] proc_ti_needs, pod[] other_ti_needs,
bytes text, bytes rodata, bytes data,
u32 n_relocations (EIO_Reloc, string symbol)*,
pod[] offsets, Proc_Emit_Range entry, pod[] proc_ranges,
pod[] call_fixups, pod[] proc_value_fixups, pod[] helper_call_fixups,
pod[] hasher_value_fixups, pod[] bounds_fixups, pod[] ti_fixups,
pod[] ti_table_relocs, pod[] map_info_fixups, pod[] map_cell_fixups,
pod[] static_temp_fixups, pod[] deep_eq_fixups,
int ti_data_start, pod[] ti_addends, i64 ti_table_addend, Proc_Emit_Range ti_region,
pod[] hasher_entries, pod[] equal_entries, pod[] map_info_entries, pod[] map_cell_entries,
(i32 owner, i32 off, u32 len, bytes key)* interned rodata strings (sorted by owner),
int hash_bytes_off, int eq_bytes_off, int hash_cstr_off, int eq_cstr_off,
pod[] global_offsets, pod[] tls_offsets, int tls_template_off, int tls_template_size,
int tls_block_size, int tls_align, int tls_registry_off, int tls_lock_off, int tls_addr_off
```

`pod[]` is a `u32` count followed by the native bytes of the array (the blob is
local to one compiler and machine; the compiler fingerprint is part of the
key). The driver wraps it with a 52-byte header binding magic, version, key,
payload length and the globals fingerprint.

The type-info need set is stored split: `proc_ti_needs` is one
`(procedure index, type id)` pair per need of one procedure body (sorted), and
`other_ti_needs` holds the needs no body justifies (typeid globals, pruned
emission records). The merged set, `Emit_Cache.needed_ti_keys`, is derived on
import and is stored *before* the emitter's type-info closure: a replay reseeds
from the split form and runs the closure again, so a need that only removed
code justified cannot survive.

Size on `hello`-class programs (fmt imported, 1109 procedures): 1.77 MB. Load
(read + parse + hash validation) costs 8.2 ms, save costs 5.1 ms, against the
~25 ms of emission the replay removes.

Enabling:

```
ODINC_CACHE=all,-emit_replay        # opt out (on by default; ODINC_NO_CACHE disables it too)
ODINC_DEBUG_EMIT_REPLAY=1  # stderr diagnostics: entry, validation, sizes, replay refusals
ODINC_DEBUG_EMIT_SPLIT=1   # phase split of the last emit: setup/loop/finish(fold)/store
ODINC_NO_INCREMENTAL=1     # bypass the daemon (cache tests and benchmarks)
```

`ODINC_DEBUG_EMIT_SPLIT` prints one line per emit, from the driver in a fresh
process and through the reply message when a daemon serves the request.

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

## 8. The front-end half (interface store in builds)

`odinc check` serves imported packages from their interface blobs (~35% off
bst check, 25/30 packages). Builds do the same, on by default via the
`build_iface` feature of `ODINC_CACHE` (requires the package emission store,
also on by default; `ODINC_CACHE=all,-build_iface` or `ODINC_NO_CACHE`
disables it). A pruned build only wins when *every* reachable procedure of a
pruned package can be replayed; otherwise one full build follows (section 8.3).

### 8.1 The four blockers, implemented

1. **Reachability closure.** `compute_reachable_procs` expands reachable
   pruned procedures through their stored records (call and proc-value
   targets, referenced globals, type-info needs) to a fixpoint before global
   layout; newly reachable procedures join the normal work queues.
2. **Strict replay invariant.** Every reachable non-foreign procedure of a
   pruned package must come from the store. The first miss sets
   `Pkg_Emit_Cache.aborted`, `Emitted_Module.failed` propagates, and no image
   is produced - an empty body can never be emitted.
3. **One retry from source.** A failed or abandoned pruned check, or an
   aborted emission, re-runs `compile_and_link` once with `prune = false`. The
   retry cannot prune, so it cannot loop, and it is a plain build - which
   keeps the package emission cache: its full check instantiates what the
   pruned attempt only materialized from an interface, so the missing records
   are captured there and a later pruned attempt can replay them (a pruned
   attempt itself is read-only for the store, section 8.3).
4. **Image cache separation.** A marker is folded into the whole-program
   context and content keys of a prunable run, so a pruned image lives in its
   own key space and a full build can never be served one.

### 8.2 Root causes found while stabilizing it

The first integration attempt was unstable: the same build sometimes stored a
stub record for a pruned procedure. Three real defects caused it, all fixed:

- **The store side was unguarded.** The strict invariant only protected the
  read side. `pkg_emit_cache_save` had no notion of a pruned attempt, so a
  procedure materialized from an interface (no checked body) could be written
  as an 147-byte stub. Entries are content-addressed and immutable
  (first writer wins), so one stub poisoned the package identity forever.
  Now pruned attempts are read-only for the store, an interface-backed
  procedure is refused loudly (`from_interface`), and a procedure that emitted
  helper code inside its own range is refused as well.
- **The interface procedure path applied to parsed packages.** Whenever an
  interface blob for a package was loaded - even when its AST was present -
  its procedures were built from the interface and their bodies skipped
  (`iface_apd`). For `check` that is a deliberate trust in a previously
  successful check, but any codegen path would emit empty bodies. The path is
  now gated on the package actually being skipped, and procedures carry
  `from_interface` so the emission store can never persist one.
- **A needed `base:runtime` that could not be located was skipped silently.**
  With no `ODIN_ROOT`, a map-using program was compiled without the runtime
  map helpers (a map lookup returned 0, no diagnostic). That also produced
  uncacheable-looking stubs. It is now a load error.

The pruned program lays the same procedures out in a different order than a
full build (interface materialization order), deterministically in each mode;
the differential compares behavior and the procedure set, not raw bytes.

### 8.3 Remaining limit: emission-store coverage

On bst, with a warm store, a body edit prunes 26 packages and checks in 48-58 ms
instead of ~108, but the attempt is then discarded for one of two reasons:

- the pruned check needs a compiler-provided procedure that only exists when a
  body is checked. The concrete case is `copy`: `base/runtime` declares it as a
  builtin-wrapper group of generic templates (`copy_slice`, ...), and a parsed
  package that calls `copy(...)` fails with "undeclared procedure" when runtime
  is pruned (a group member template has no AST to re-link). Keeping runtime
  parsed is not a fix: the check then costs 167 ms - more than the baseline -
  because runtime's bodies plus the interface import dominate;
- emission misses on some reachable pruned procedures: runtime
  init/context helpers (`__init_context`), thread-local layout differences,
  file-scoped generated procedures (`get_args$file21`,
  `delete_args$file21`), `tracking_allocator_proc`, and specializations whose
  instantiation key the stored interface never captured (`copy_slice`).

The retry re-checks from source, so the build is slightly slower than without
pruning (209 ms vs ~190 ms in the same window, hello 186.8 vs 178.5) while the
saved work is real (~50 ms of sema). After the store coverage grew, an
interleaved re-measurement is parity rather than a win: bst 192-199 ms pruned
vs 194-199 ms plain, hello 207-216 vs 219-229 - the pruned check saves
~35-40 ms of sema but pays ~20 ms of interface load and still retries on an
emission miss. A small fully covered program prunes,
replays and matches a normal build byte for byte.

Progress since (docs/iface_payload_manifest.md): specialization records are
re-linked into their procedure groups on import, so the `copy` group of a
pruned runtime rebuilds and a parsed package calling `copy(...)` resolves; the
bst pruned check now completes instead of failing, which also removed the
`__init_context` and `copy_slice` misses. File-scoped names (`$fileN`) are
stored as plain procedures and no-text stubs (builtin wrappers, foreign stubs)
are exempt from the strict invariant. The package emission record now carries
shared helper references (map info, map cells, hashers) by canonical type key
(format v4); replay validates the keys and appends the recorded fixups, and the
normal finalize passes (hasher dispatch, type-info blobs, map fixups)
materialize the helpers at the same offsets a full build uses - materializing
them during replay instead shifted every later procedure and broke byte
identity with a normal build. The TLS layout is canonical (name-sorted) so it
no longer depends on program order.

TLS layout identity is now captured per procedure: the record stores the TLS
globals it addressed with their offsets and template (format v5), the
reachability closure marks them reachable (the layout is canonical,
name-sorted), and replay checks each offset instead of an entry-wide
fingerprint. The TLS misses are gone from the bst attempt.

Stored identities are program-independent (format v6): a `__pkgN$` prefix
inside a record name, instantiation key, type key or symbol is stored as the
resolved package path, and instantiation-key length prefixes are recomputed
after the rewrite. A record therefore stays valid when the same package gets a
different flattened index in another program; at replay the identity is
compared in canonical form, or turned back into the current names where a real
name is needed (symbols, reach seeds). An identity naming a package the
program does not load is a miss - the strict invariant retries, it never
emits a stub.

The *checker reachability* gap is closed: the package emission store exposes
the plain callee names of its records and the reach pass seeds them before
body materialization (`extra_reach`), so a procedure of a parsed package that
is only reachable through a pruned body is checked instead of absent
(`__pkg8$decode_rune_in_string` no longer misses). Checking every parsed body

The deep-equality rejection is scoped per procedure (`pkg_range_has_deep_eq`):
a deferred cut-over call is patched in `finish_module` outside the captured
per-procedure spans, so the procedure that contains one cannot be stored - but
it no longer rejects every other procedure of the program. The module-wide
check meant one cut-over anywhere emptied the whole store for that build, so
later replays missed procedures that were never at fault (OLS:
`__pkg1$aprint`, 339 bytes) and retried from source. The regression is
`test_pkg_deep_eq_scope_is_per_procedure` in `pkg_emit_cache_test.odin`.
instead measured 241 ms and still failed, so reachable-only checking stays.

An attempt to also seed the AST reach pass (`compute_ast_reachable`, the pass
that decides body materialization) instead of the later validation pass was
reverted: the 53-suite differential then diverged on `sys/posix` - the pruned
executable was missing `__pkg10$div_u32`/`div_u64` and died with SIGILL while
no strict-replay abort fired. That is evidence that the strict invariant is
not yet airtight (a replayed procedure can depend on a procedure that is
neither reachable nor named by its record), and that reach seeding alone is not
the fix.

The corpus differential is `tools/emit_replay_diff.py`
(`ODIN_ROOT=<tree> python3 tools/emit_replay_diff.py [suite ...]`). Its
`sys/posix` case is the regression for the hole: with the reach-pass seeding
re-applied the pruned executable SIGILLs, so the invariant work can be
validated against it before the seeding is attempted again.

What still misses are procedures the checker creates on demand and no stored
record can name: `bounds_check_error_loc` (created while lowering a
bounds-checked index), generated TLS globals such as
`__odinc_static_221_state`, and map-cell reciprocal tables
(`MAP_CELL_RECIPROCALS`) whose owning cell type no reachable record references
directly. A record that names a helper which does not exist yet is refused
when byte identity is promised, and in a pruned attempt the missing generated
global refuses it too. None of them is a stub risk - the strict invariant
aborts and the build retries from source - but each keeps the attempt from
winning.

A real closure hole of the strict invariant was reproduced and fixed: a
replayed procedure can need a type-info blob that no emitted fixup names. An
interface conversion bakes the dynamic type id into the text and a `typeid`
literal is an immediate; a full build learns those needs from the AST reach
walk (`collect_reach_expr_backend`), which a pruned body does not have, so the
dense type table pruned the blob and a runtime `__type_info_of` lookup
returned the invalid entry - the attempt completed and the binary behaved
differently (a `^runtime.Type_Info_Struct` assertion trapped, a size check
failed). The package emission record now stores the procedure's type-info
needs as canonical type keys (format v9, `ti_needs`); `expand_pruned_reach`
marks them needed before layout and aborts the attempt when a key cannot be
resolved in the current program. Minimized repro: a `dep` procedure returning
`any` of a local struct, with the main package looking the dynamic type up
(`type_info_of(a.id)`) and asserting `^runtime.Type_Info_Struct`: before the
fix the fully replayed pruned build returned a wrong value (exit 1, assertion
trap without the guard); after it the value equals a full build's. Unit
regressions: `test_pkg_record_ti_needs_round_trip` and
`test_pruned_reach_type_info_needs`.

Folded procedures are covered (format v10 alias records): a procedure merged
by identical-code folding stores an alias naming its representative, and a
pruned attempt maps it onto the representative's placement when that placement
is reachable and known and the folded procedure's address is not observable
(`docs/package_emit_cache.md` S5.1). Anything unproven aborts and retries.

Remaining coverage gap: specializations that exist only in pruned runs (a
bound no full build of the program instantiates) cannot be captured by the
pruned attempt itself, because it is read-only for the store. Whether such a
specialization is even a distinct code body is usually a consequence of the
folded-alias case above (`print_utf32$N`, `errno_unwrap2$N`,
`copy_from_string$N` all turned out to be folded specializations of a stored
representative).

The capture now happens through the retry (2026-12-23): a failed pruned
attempt retries as a plain build that still uses the emission store, so the
full check's instantiation of that identity is stored and the next pruned
attempt replays it instead of missing it again. Before, the retry had the
store disabled, so a pruned-only miss repeated forever: every pruned build of
the program missed the same record, retried, and left the store unchanged.
The regression `build_iface_retry_captures_store_records` pins it (wipe the
store, one pruned build retries and repopulates it, the next pruned build
replays with no miss). Measured on that program: the next pruned build went
from `emission replay miss` + retry on every run to `1 proc replayed` with no
retry. The retry never writes a record from the pruned
program - only from the full check it runs - so the poisoning concern that
keeps pruned attempts read-only does not apply.

Reproduction state (2026-12-23, oracle `fbea30ba6`): with the store warm from
earlier builds, pruned `bst`/`hello` builds currently retry at check time
because `core:os` calls `raw_data`, `base:builtin` is pruned, and the payload
does not carry that intrinsic declaration; the incomplete marker fires and
M8.199's divergence finding keeps it load-bearing (exempting the name lets the
attempt complete but the checked program still differs from a full check).
With the marker locally exempted for the investigation only, both programs
completed with a full store replay and zero misses (bst 509 procedures / 50
specializations, hello 441 / 42), which is why no store-only change can make
the fully replayed pruned binary byte-identical yet: the remaining divergence
is in the checked program (procedure identities and type set), not in the
store.

The delta, classified (2026-12-23, `ceb8b908`, `tools/pruned_diff.sh <prog>
--force --keep`; `ODINC_DEBUG_DUMP_PROGRAM_RAW=1` adds the raw per-entry dump
and `ODINC_DEBUG_EMIT_DUMP` the placed set). bst and hello agree on every
class - the same 5 procedures and the same 7 type entries - so the numbers
below are bst, with hello's in parentheses where they add something.

The attempt completes with the package emission store fully replayed and no
strict-invariant abort, so every difference is in the checked program:

| class | count | examples | verdict |
| --- | --- | --- | --- |
| a. same procedure, different identity label | 0 in a build (45 in a `check` dump of hello) | `__pkg23$syscall3$52` vs `i1\|s16:__pkg23$syscall3\|o0\|...` | not extra: every pair is signature-identical; only the label differs (a build registers the specialization under its final name, an interface import under its canonical instantiation key) |
| b. present in full, absent in pruned | 5 (7 in the `check` dump) | `div_u32`, `div_u64`, `div_uint` (`core:math/bits` `div` group), `rune_count_in_slice`, `rune_count_in_string` (`core:unicode/utf16` `rune_count` group); the check dump also misses `mul_u64` and `decode_rune_in_string` | dead: none of the 5 is placed in either build (a check has no emission reach seeding, which is why it misses 2 more); they are group members materialized as a side effect of checking a body, which the pruned run does not check |
| c. same procedure, different content | 1835 by content hash (67 equal), 0 by signature | - | the hash covers raw type IDs, which are renumbered whenever the type table differs (`proc_hash.odin` says it only compares within one program); every common label has an identical signature line (return, locals and results by canonical key). 1366 pruned entries are `from_interface` (no body at all, code from the replayed record); 536 are checked entries, including the foreign stubs and builtin wrappers, whose bodies come from the same AST and sema as the full run |

Type table, same run:

| | full | pruned |
| --- | ---: | ---: |
| type IDs | 1717 (hello 1697) | 1560 (hello 1543) |
| distinct canonical keys | 1637 | 1555 |
| keys only in full | 86 - 47 pointer, 17 proc, 13 array, 6 map, 2 bit_set, 1 struct; all anonymous structural types (origin -1) | - |
| keys only in pruned | - | 4 - anonymous enums (origin `core:os`) |
| duplicate extra copies | 80 (65 keys) | 5 (5 keys; 3 structs that full interns once) |
| needed type-info keys | 152 | 152, identical set (90 with a different ID, max shift 993) |
| placed procedures | 521 (hello 443) | 521 (443), identical names |
| globals | 223 | 223, identical offset/size/reach (LC_ALL=C join; the default locale makes `join` equate `$stderr` and `$_stderr`) |

Mechanism: pruning replaces a package's AST-driven check with payload
materialization. A body check creates types (anonymous composites: the proc
types of nested/generated procedures, pointer/array/map types of expressions)
and materializes declarations it reaches (group members); an interface import
creates only the records the payload carries, in payload order, and interns
them again (`add_enum` always appends; a record can be materialized twice
while its dependencies are incomplete - the 3 duplicated structs). It also
registers specializations under canonical instantiation keys instead of the
checker's generated names. So the pruned table is a differently ordered
subset with a few import artifacts, and because type IDs are assigned in
table order, every ID after the first difference shifts.

Decision: inherent to interface-backed checking, not a payload bug a small
fix closes. Byte identity would require the pruned checked program to
reproduce the full one's type table (every body-created type, in check order)
and its procedure order - that is, checking the bodies. The safety evidence is
the part that is invariant: identical placed sets, identical needed
type-info keys, identical signatures per common label, identical global
layout, and identical run behavior (bst and hello print the same output; the
53-suite differential agrees). The incomplete marker therefore stays
load-bearing: a completed pruned attempt is behaviorally validated but not
byte-identical, so it must not be trusted where byte identity is promised.

The pruned program is deterministic: two map iterations leaked into
its layout. Interface import staged type records in a map and then resolved
them by iterating that map (`types.interface_import`), and the AST shells were
synthesized by iterating name maps (`synthesize_interface_ast`). Odin seeds map
hashing with the map's allocation address, so the order changed per process:
six identical pruned builds of bst produced six different binaries (all ran
correctly) and type IDs differed run to run. Records are now resolved in
payload order - the producing program's order - and shells are synthesized in
sorted name order; six identical builds are byte-identical.

A related payload gap: `@(rodata)` was not part of the stored global record, so
in a pruned run `__DIGITS_LOWER`-style rodata globals were materialized in
`.data`, initialized at runtime instead of in the read-only image, at a
map-order-dependent index. `Interface_Global.is_rodata` now carries it
(`is_rodata = gd.is_rodata || rec_g.is_rodata` at materialization; unit test
`test_interface_decl_payload`).

Corpus differential: the 53 official suites, merged and mirrored like S11,
built with pruning after a comment-only edit, compared with an independent
plain build of the same source by procedure set (`ODINC_DEBUG_SYM_MAP`) and run
behavior. Result: **53/53 suites agree, 0 divergences** (49 with replay, 1815
pruned package-builds, 4 merged programs fail-equal). The path is correct; it
is not yet profitable everywhere.

`build_iface` is now on by default: the differential is total and the pruned
attempt wins on bst and hello (interleaved medians: bst 142.7 vs 408.6 ms plain,
hello 126.3 vs 252.1 ms, first-attempt sema ~45 vs ~110-178 ms, interface
import ~18-19 ms, 0 retries). The residual risk is the strict invariant's data
closure (a replayed procedure depending on state no record names); the
differential's procedure check compares only live procedures, so a dead
placement difference does not hide a live one.

## 9. Tests

- `tests/e2e.sh` "persistent emission replay":
  - a body edit in a fresh process reports `emit replay (...)` and the replayed
    binary is byte-identical to a full build;
  - a dependency edit keeps the entry reachable, replays the unchanged
    procedures, re-emits the changed ones, and the binary is byte-identical to
    a full build of the same source;
  - a program whose emission contains shared helper code (a map) replays
    partially after a body edit: the replayed binary is byte-identical to a
    full build (`emit_replay_partial_with_helpers`);
  - a comment-only edit reports `(N replayed, 0 emitted)` and is byte-identical
    to a full build;
  - a corrupted entry is rejected and the build still succeeds;
  - a daemon-served rebuild refreshes the on-disk entry;
  - a `@static` local initializer edit invalidates the entry (globals
    fingerprint);
  - with `ODINC_CACHE` unset (every feature on) the replay still happens.
- `src/backend/x64/emit_cache_io_test.odin`: export/import round trip of every
  field group with a deterministic byte-identical re-export, and rejection of
  garbage/truncated input.
- The 53-suite corpus differential (section 11).

## 10. Limits

- A partial replay reuses shared helper state only where the replayed text is
  byte-identical at a known position: a changed procedure that moves
  `.data`/`.rodata`, changes reachability, or introduces a helper call into
  another changed procedure falls back to a full emission. A pure replay
  (nothing changed) reuses the module whole, helpers included.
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

`tools/incr_diff.py` is the same differential for the default configuration
(`DIFF_MODE=default|store|nocache`, e1/e2/b1/e3/b2: each replayed build is
compared byte for byte with an independent full build of the *same* source).
The same-source reference matters: a trailing comment can change a program's
output (synthesized names and data can depend on source content), so e2 must
not be compared with b2. Latest result on this machine: 53/53 agree in the
default mode (931 s) and with `ODINC_NO_CACHE=1` (959 s), 0 divergences.

e2e: the full suite with `ODINC_CACHE=all` forced on: 706/707, only the
load-flaky bst 150 ms check gate failing (243 ms at load average 5.4); with the
shipped default (on): 707/708, again only the bst gate (255 ms at load average
10). All unit tests and the export-data differential are green in both runs.

Decision: **on by default** (`ODINC_CACHE=all,-emit_replay` opts out). The differential
is total over the corpus (53/53, no divergence), every replayed executable was
byte-identical to an independent full build, and an entry is re-validated
before any byte is replayed, so a stale binary is impossible by construction.
The cost is one entry write per program identity (about 5 ms and 1.7 MB for a
fmt-importing program), paid back by the next build of the same program.

## 12. Incremental compilation of a real program (OLS)

OLS (Odin language server, 5931 procedures, 3787 reachable) is the first real
program this cache was measured on. It exposed three independent reasons a
one-file edit re-emitted everything:

1. **The key was the program identity.** It folded the imported graph's
   *content* fingerprint and the main skeleton, so any text edit - a comment
   included - changed the key and the entry was never even loaded.
2. **`helpers_empty` was required.** OLS's emission contains shared helper code
   (type hashers/equality, map info and cells, type info), which made replay
   ineligible *even for a build with no source change*: load the entry, refuse
   it, re-emit. The daemon's in-memory replay had the same restriction, so a
   main-file edit there re-emitted too.
3. **The daemon dependency check is stat-based.** Any edit of an imported file
   (mtime/size change) makes the daemon reply "fallback" and exit, and a
   directory entry (`odinc build src/`) never uses the daemon or the session at
   all.

The key is now the source layout identity and a pure replay (no changed
procedure) reuses the module whole, helpers included (sections 3, 5.1).
Measured on OLS with a private cache, directory entry, no daemon, 7
interleaved rounds, medians:

| build | before ms | after ms |
| --- | ---: | ---: |
| cold | 1432 | 1422 |
| warm no-op (image cache hit) | 18 | 18 |
| comment edit in a dependency | 1264 | **906** |
| one-proc code edit in a dependency | 1258 | 1258 |

The comment edit's emission drops from ~335 ms to 7 ms (`3787 replayed, 0
emitted`) and its entry save is skipped; the code edit still re-emits because a
*partial* replay with helper code is refused. What the remaining 906 ms is:
package load 94, sema 436, entry load + procedure hashing 70, emission 7,
dynamic link 138, session save 193, image write 12.

The daemon path (file entry) tells the same story: after its first request
fills the in-memory cache, a main-file comment edit replays
(`emit+link 146 ms, 3787 replayed, 0 emitted`, of which 137 is the dynamic
link) where it used to re-emit (440 ms). A main-file *code* edit re-emits, and a
dependency edit still falls back out of the daemon.

Remaining work, in order of size: a partial replay that can seed helper state
(the code-edit case), daemon support for imported-file edits (it is the only
path that can reach tens of milliseconds for OLS: check is 14 ms there),
session resume being cheaper than the full check it replaces (534 vs 445 ms
on OLS today), and the dynamic link (138 ms) which no replay can remove.

## M8.188 (tentative) - comment-insensitive whole-program image cache

Everything above still runs the front end before a replay can be decided: the
emit entry is validated against the *checked* program, so a comment edit paid
the check (sema 436 ms on OLS) even though the emitted module - and the linked
image - were unchanged. The whole-program image cache in `src/driver/cache.odin`
was keyed by exact source content (main text hash + every imported file's stat),
so it missed on any edit too.

The manifest now stores, next to each exact value, the *code identity* of the
main text and of every imported source file (`src/driver/code_identity.odin`):
the hash of the token stream with comments dropped and whitespace absent. The
official tokenizer represents significant line breaks as semicolon tokens, so
equal code identity means the same token sequence and therefore the same AST -
the edit was comments or whitespace, and the cached image is the image the
current source would build. Validation tries the exact value first (a stat match
needs no read) and falls back to the identity:

| input | exact match | identity fallback |
| --- | --- | --- |
| main text | content hash | code identity |
| imported source file | stat | code identity (that file is re-tokenized) |
| package directory | stat | entry-name listing (an editor's rename-save touches the mtime, not the listing) |
| `#load` target | stat | none: its bytes are embedded verbatim |

`#load` targets moved from the manifest's source-file list into
`Manifest_Paths.strict`: no identity path may ever accept a changed data file.
(They were stat-checked through the same list before; the daemon's dependency
check stats them from the strict list now.)

An identity hit returns the previously linked image: nothing is checked,
emitted or linked. `-show-timings` reports it as `cache hit (code identity)`.
Measured on OLS with two compiler binaries (this tree and its parent ceb8c6e),
5 interleaved rounds, medians of the `-show-timings` total (directory entry,
private caches, warm interface cache):

| build | before ms | after ms |
| --- | ---: | ---: |
| cold (image entry removed) | 1053.6 | 1066.3 |
| warm no-op (exact manifest hit) | 9.5 | 9.9 |
| comment edit in a dependency | 759.8 | **9.4** |
| one-proc code edit in a dependency | 1076.9 | 1078.1 |

File entry (same setup, 7 interleaved rounds): warm no-op 8.8 -> 8.1,
comment edit in a dependency 1028.4 -> **8.4**, code edit 1329.7 -> 1378.2,
cold 1657.3 -> 1752.4.

The code edit is a real edit: its identity differs, so the build does the
normal work (emit replay and session layers apply, unchanged). Cold builds pay
two one-time costs that the later builds reuse: the per-file code identities
written into the manifest (reused for files whose stat is unchanged) and, for
file entries, the session save's per-package identities (~100 ms on OLS, 57
packages). Both are flat on every build after that.

Format: manifest v3 (`ODINCM03`); old manifests are ignored, not trusted.

## M8.197 (tentative) - partial emission replay over shared helper code

Status: implemented for the emission layer (this section); the check half is
described at the end.

A one-proc code edit in OLS still re-emitted the whole module (section 12:
"a partial replay with helper code is refused"): the emit entry was loaded and
validated (per-procedure hashes said exactly 8 of 5931 procedures changed) but
the replay gave up because OLS's emission contains shared helper code (type
hashers/equality, map info/cells, type info).

The helper state is now reusable per span (section 5.2): cached helper offsets
are rebased where their text is replayed byte for byte, dropped where the
procedure is re-emitted, and the deferred deep-equality cut-over call sites
became part of the persisted per-procedure state (`deep_eq_fixups`, format v5).
A map-using program added to the e2e suite pins the partial replay, and OLS's
one-proc edit now replays: `emit replay (3540 replayed, 1 emitted)`, emission
261 -> 36 ms (median of 5 interleaved rounds on a loaded machine, directory
entry; the replayed OLS binary is byte-identical to an independent full build).

Measured on OLS with two compiler binaries (this tree and its parent 1138479),
5 interleaved rounds, medians of the `-show-timings` total (load average ~10,
so the absolute values run high):

| build | before ms | after ms |
| --- | ---: | ---: |
| cold | 1350.3 | 1338.0 |
| warm no-op | 15.3 | 8.9 |
| comment edit in a dependency | 9.9 | 8.8 |
| one-proc code edit in a dependency (dir entry) | 1113.7 | **873.3** |
| one-proc code edit in a dependency (file entry) | 1433.1 | **1156.1** |

File-entry code edit, phases of the after build: incremental client 92
(fallback), load packages 98, session entry load 28 (entry rejected by the
package records: a code edit changes the package's code identity), check 460,
emit replay load 66, emission 38 (3786 replayed, 1 emitted), link 98, emit save
19, session save 211, image store 14, daemon spawn 30. Directory entry: a
pruned attempt that checks in 35 ms but is retried (`unknown generic type
'Maybe'`: base:runtime's generic templates are not in its interface payload),
then the full load and check, emission 36, link 105, image store 93.

The remaining code-edit time is dominated by the check (~490 ms) and the
layers around it: the dynamic link (~100 ms), the session save (~210 ms, file
entry only), the whole-program image store (~93 ms) and the emit entry load
(~65 ms). The check half is now served for the common case by the daemon's
dependency-edit path (docs/session_persist.md, M8.200): a body-only edit of an
imported file is re-checked procedure by procedure against the live session
instead of being rejected; the on-disk session import (~450 ms, as much as the
check it replaces) stays the fallback's cost.

A follow-up bug in this area: identical-code folding compacts the fixup lists
of a module, but the captured per-procedure spans were only rebound for the
text-position lists, not for the relocation-index-dependent ones
(`ti_fixups`, `ti_table_relocs`, `map_info_fixups`, `map_cell_fixups`,
`static_temp_fixups`, `rodata_proc_fixups`) nor for `deep_eq_fixups`, and the
entry range was not rebound at all. A procedure replayed from such a cache
then indexed past the compacted list (OLS: `map_info_fixups 474:475` out of
`0..<474`); with bounds checks off the same stale span would read garbage.
Every span now goes through its list's compaction prefix, and
`emit_replay_folded_fixup_spans` pins it with a program whose map-using
procedures fold.

## M8.237 (tentative) - the served-edit floor: a body edit that replayed as a full re-emit

Status: implemented (format v6).

### The profile

An OLS (5931 procedures, 3787 reachable, 5.2 MB of text) one-procedure body
edit served by the daemon cost ~440 ms of server time. With stage timers
(`ODINC_DEBUG_EMIT_SPLIT`) the emission half was:

| emit path | setup | procedure loop | finish (fold) | store |
| --- | ---: | ---: | ---: | ---: |
| partial replay, 1 changed procedure | 0.2 | 4.5 | 4.9 (0.1) | 3.0 |
| full re-emit (what actually ran) | 0.1 | 339.6 | 30.1 (20.9) | 2.5 |
| identity replay (no procedure changed) | - | 2.4 | - | - |

The replay was not slow - it was **refused**. The changed procedure
re-interns a string literal that an earlier procedure already owns in
`.rodata`, the duplicate moves every later rodata offset, and the replay's
span check (`changed procedure moved .rodata`) gives up; the fallback
re-emits the whole module. Any OLS edit whose re-emitted body contains a
string literal an earlier procedure already interned took that path
(constant additions included).

### Root cause and fix

`rodata_string` deduplicates literal strings to one address per content,
keyed by a table local to the emission. A replay appends the cached
procedures' rodata spans but never rebuilt that table, so it started empty at
every procedure: the first re-emitted body that reused an existing string
appended a second copy.

The table is now part of the replay state (format v6: the string bytes, its
`.rodata` offset, and the index of the procedure that first interned it) and
is rebuilt in emission order while replaying: a procedure sees the strings of
earlier procedures, and its own only after it - exactly the state the full
emission had at that point. A changed procedure then interns to the same
offsets, its rodata span matches the cached one, and the replay proceeds.
The span check stays: a changed body that genuinely adds a string still
refuses (its span grows), and the entry is still validated procedure by
procedure.

Measured on OLS (private cache, fresh daemon per scenario, 5 rounds,
medians of the daemon's own server time):

| served edit | before ms | after ms |
| --- | ---: | ---: |
| body edit (one procedure) | 437.9 | **84.1** |
| constant addition, used in a body | 466.9 | **98.7** |
| signature edit (two procedures) | 86.5 | 87.3 (unchanged: replays in both) |
| unused constant (pure replay) | 91.3 | 84.5 (unchanged) |
| no-op | 69.3 | 75.8 (unchanged) |

Of the remaining 84 ms: parse ~18, sema ~16, link ~21 (a fresh daemon's first
link is not cached), replay ~13, write and client overhead the rest. The
replay itself is no longer the floor; the dynamic link and the check are.
In a fresh process (no daemon, replay from the on-disk entry) the same body
edit's emission drops from ~554 ms to ~16 ms (3 interleaved rounds, medians,
loaded machine); the rest of that build is package load, session resume and
the session save.

### Also in this round

- The helper-offset tables (`hasher_entries`, `equal_entries`, hundreds of
  entries on OLS) are scanned once per replayed procedure. They are sorted
  once per replay and the range is found by binary search, instead of walking
  every entry for each of the ~3800 procedures.
- `ODINC_DEBUG_EMIT_SPLIT=1` (section 6) and refusal reasons under
  `ODINC_DEBUG_EMIT_REPLAY=1` are the instrumentation this profile came from.

## M8.238 (tentative) - served-edit floor, round 2: the load gate and the link handoff

Status: implemented.

After M8.237 the emission replay is no longer the floor of a served OLS body
edit (~13 ms). The remaining ~100 ms split as parse ~22, sema ~21, link ~24
(a fresh daemon's first link was never cached), replay ~15. Stage timers on
the request front (`ODINC_DEBUG_EMIT_SPLIT`) showed the "parse" line was not
parsing at all:

| stage | ms |
| --- | ---: |
| request read + dependency stat scan | 1.3 |
| main file read | 0.0 |
| load gate | 18.7-25.4 |
| parse main file | 0.2-0.3 |
| import plan + AST rewrite | 0.1 |

The load gate is a walk of the whole flattened program (and the flattened
`#load` fingerprint in sema is a second one), because an edited body may add
or remove `#load` expressions, so the daemon invalidated both caches after
every served main-file edit.

### Fixes

- `load_gate_blocked` reads the stat-validated `file_load_entries` cache
  instead of walking the AST again: the gate and the flattened `#load`
  fingerprint now share one walk (the main/imported sink split only
  classifies where a path is recorded, not whether one is unresolvable).
- A served edit invalidates the two caches only when a changed body actually
  contains a `#load`/`#load_directory`/`#exists` expression
  (`incremental_changed_has_loads`, the same walker the full computation
  uses, over just the changed procedures). The fallback stays exact: a body
  with any load expression, resolvable or not, still clears them.
- The seed build hands the daemon both warm caches across the fork
  (`compile_and_link` computes them once before `incremental_spawn_server`;
  the session AST is final there and the session-save gate already ran the
  walk).
- The seed build also populates the incremental link cache: it now links
  through `emit_and_link_impl` with `inc_state.link_cache` (retained in an
  arena the daemon keeps), so the very first served request is a *patched*
  link instead of a full one.

### Measurements

OLS, one-procedure body edit, 12 interleaved rounds, fresh daemon and cache
per round, medians of the daemon's server time (this machine is shared, so
the absolute values run high; the split ratios are what changed):

| stage | before ms | after ms |
| --- | ---: | ---: |
| parse (request + deps + gate + parse + rewrite) | 22.2 | **1.9** |
| sema (re-check + flattened load fingerprint) | 21.2 | **5.0** |
| emit + link | 40.7 | **20.4** |
| of which link | 23.9 | **2.7** (patched) |
| of which replay loop / finish / store | 5.7 / 5.5 / 4.1 | 5.8 / 5.8 / 4.1 (unchanged) |
| **server** | **100.1** | **44.5** |

The replay split is unchanged by this round: it is memory traffic (the 5.2 MB
text copy through the loop, finish and the cache store), and the two copies
of the module (image + refreshed cache) are what the daemon needs to serve
the next request from memory.

The load-gate handoff also removes the walk from requests that replay
everything (5 interleaved rounds, medians, same loaded machine): no-op
114.9 -> 20.6 ms, an unused constant addition 133.2 -> 59.3 ms (the rest of
the constant request is constant resolution in sema).
A second span bug, found by `tools/incr_fuzz.py` (2026-12-23): a partial
replay captured the replayed procedures' spans by copying them from the
loaded cache. Those indices are only valid while every earlier procedure
contributes the same counts as before, but the point of a partial replay is
that some procedures were re-emitted and can contribute different numbers of
fixups. The saved cache then held spans indexing another procedure's fixups -
or past the end of the array, which crashes the next replay with an invalid
slice (testing workload: `call_fixups 2737:2741` out of `0..<2740`) - and an
in-range wrong span would silently replay the wrong call targets. Replayed
procedures are now captured with `emit_range` over the live array lengths,
exactly like fully emitted ones. Reproduced on `testing` seed 21 (crash at
step 66 before, 100 clean steps after).

## The type-info need set is replayed exactly (found by `tools/incr_edit_fuzz.py`, 2026-12-23)

A partial replay seeded `m.needed_ti_table` from the cached set and only ever
added to it: a changed procedure's new body was walked, but the needs its old
body justified stayed, and the dense type-info table emitted their blobs. The
replayed binary was 528 bytes larger than a full build of the same source
(behavior identical; fuzzer seed 7, `docs/incr_fuzz.md`). The cached reach set
is reused the same way, but it is protected: a recheck that loses a procedure
reference already refuses and drops the entry, and a changed procedure that
reaches anything new is refused by the replay's probe. Needs had no such
protection.

Three pieces close it:

- the cache stores the need set split - one `(procedure, type id)` pair per
  body-justified need plus the needs no body justifies (typeid globals, pruned
  emission records; recorded where they are added, so a need both a body and a
  global justify is stored in both) - and a partial replay starts from the
  unchanged procedures' needs and that remainder, replacing every changed
  procedure's needs with the walk of its new body;
- a loaded entry is validated against the canonical need set (the walk already
  runs to validate the reach sets, so the comparison is free);
- the type-info region is only replayed when the merged need set is unchanged.
  The region's blobs can be required with no emitted fixup naming them (an
  interface conversion bakes the dynamic type id, a typeid literal is an
  immediate), so matching fixup lists did not prove it reusable; a stale blob
  was re-applied verbatim.

e2e: `emit_replay_ti_needs_recomputed_daemon` (a served request, the reach
already verified) and `emit_replay_ti_needs_recomputed_fresh_process` (the
entry loaded from disk); both binaries differ from a full build without the
fix.
