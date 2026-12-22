# Package-level emission cache

Status: **format v9 (type-info need closure) implemented, on by default**
(the `pkg_emit` feature of `ODINC_CACHE`; `ODINC_CACHE=all,-pkg_emit` opts out). Direct backend, dynamic (non-freestanding) output
only. Any miss falls back to the normal emitter; correctness never depends on
the cache.

Related: `docs/export_data_design.md` (the per-package interface cache),
`src/backend/x64/pkg_emit_cache.odin`, `src/driver/package_emit_cache.odin`.

## 1. Why

The interface cache lets `check` serve an imported package from its stored
interface. `build` cannot do that: emission consumes checked bodies. But the
*machine code* a package produced is itself a cacheable artifact. If the
package's interface key is unchanged, the same compiler emits the same
procedures for it; only their position in the module - and the program-wide
indices they reference - may differ because the main package changed.
Replaying the bytes instead of re-emitting them removes that work from a
rebuild.

## 2. What is cached

One blob per package, holding one self-contained record per emitted procedure:

```
header   magic[8] "ODINXPK1"
         u16 version = 10
         u16 flags
         u64 key.a, u64 key.b            // per-package content key
         u64 tls_fp                     // thread-local layout fingerprint
         u32 record_count
record   string name                    // canonical identity (see S3)
         string inst_key                // canonical instantiation key (specializations)
         string alias_of                // folded procedures: representative identity
         u8 alias_inst                  // whether alias_of is an instantiation key
         i64 text_start                 // module text offset at capture
         u8 uses_tls                    // procedure computed a TLS address
         u32 text_len, text bytes
         u32 n_call;        (i64 disp_offset, u8 kind, string callee,
                             [i64 intra if kind == 2])*
         u32 n_proc_value;  (i64 disp_offset, u8 is_inst, string callee)*
         u32 n_bounds;      (i64 disp_offset)*
         u32 n_reloc;       (u64 offset, u32 kind, u8 target,
                             u8 reloc_section, u8 class, i64 addend,
                             i64 own_off, string symbol, string global_name,
                             string string_content)*
         u32 n_ti;          (i64 reloc_index_rel, string type_key)*
         u32 n_ti_table;    (i64 reloc_index_rel)*
         u32 n_ti_need;     (string type_key)*
         u32 n_map_info;    (i64 reloc_index_rel, string type_key)*
         u32 n_map_cell;    (i64 reloc_index_rel, string type_key)*
         u32 n_hasher;      (i64 disp_offset, string type_key)*
         u32 n_str;         (i64 rodata_off, string content)*
         u32 n_tls;         (string global_name, i64 offset)*
         i64 tls_template_size, i64 tls_align
         u32 rodata_len, rodata bytes
         u32 data_len, data bytes
```

All integers are little-endian fixed width; strings are `u32` length plus
bytes. `reloc_index_rel` is relative to the record's first relocation. Every
read is bounds-checked against the blob length before allocation, and the
header binds the key, so a truncated or foreign file is rejected rather than
trusted.

## 3. Keying

```
pkg_key(P) = H(compiler fingerprint,
               "odinc-pkgobj-v2",
               backend_flags,
               P.path,                       // resolved package path
               P.content fingerprint,
               (dep.path, pkg_key(dep))* sorted by dep.path)
path(P)    = <cache>/pkgobj/<pkg_key.a><pkg_key.b>.bin
```

The key is an identity of the package, not of its position: it does **not**
contain the flattened package index. The interface key does, because an
interface payload embeds `__pkgN$` names; an emission record instead stores
every package reference by resolved path (see below), so the same package
content is the same emitted code whether discovery put it at index 1 or 7 -
in another program, after an import was added, or in a pruned versus an
unpruned load of one program. Folding discovery order in made a copied store
miss on replay whenever the order differed between the writing and the
reading run.

The recursive dependency keys preserve the interface key's invalidation
property: any change to a package or to its transitive imports changes every
importer's key, so a record can never be replayed against a changed
dependency. Direct dependencies are folded in resolved-path order, so the key
does not depend on import order either. A package in an import cycle (or
importing one) gets a zero key: its content cannot be captured, so it neither
reads nor writes the store.

The backend flag keeps backends apart (only `.Direct` is stored today).

Because entries are shared, they are not first-writer-wins: a later build
merges its new records into the existing blob by procedure identity (old
records are copied verbatim, the header count is updated), so one early
program with a small reachable set cannot fix a package's coverage forever.
The read-merge-write runs under an exclusive advisory lock on a side
`<key>.bin.lock` file, taken by `pkg_write_entry`, so two compiler processes
sharing a cache directory cannot lose each other's records. (The entry file
itself is replaced by rename, so the lock cannot live on it.) A process that
cannot take the lock proceeds unlocked, as before.

Record identities are program-independent: every `__pkgN$` flattened prefix
inside a stored name, instantiation key, type key or symbol is written as
`0x01 <resolved package path> 0x02` (the separators are control characters no
identifier or path contains). Instantiation keys are length-prefixed, so their
prefixes are recomputed from the canonical payloads. At replay the identity is
either compared in canonical form or turned back into the current program's
`__pkgN$` names; a path the program does not load is a miss, never a guess.
A token whose package index has no resolved path is written as an
`?unresolved` path token, which matches no real package: since the key is
index-free, keeping the raw index would let it match an unrelated package that
happens to sit at that index.
Entries written before format v8 are rejected by the version check.

There is no shape fingerprint in the key (v1 had one). Everything a record
embeds from the rest of the program is symbolic and resolved at replay, so a
different program can reuse entries.

## 4. Symbolic relocation

| reference | stored as | resolved at replay |
| --- | --- | --- |
| call / proc-value fixup | callee procedure name, or portable instantiation key for a generic specialization | name/key -> procedure index (must be reachable) |
| call into the middle of a procedure (nested body, local entry) | owner identity + offset inside the owner's text | owner must have been replayed unchanged; patched as owner start + offset |
| type-info fixup | canonical type key (`types.type_key`) | key index of the emitting table |
| type-info need with no fixup (interface conversion, typeid literal) | canonical type key (`types.type_key`) | key index of the emitting table, marked needed before type-info layout |
| type-info need with no fixup | canonical type key (`types.type_key`) | key index of the emitting table, marked needed before type-info layout |
| map info / map cell data fixup | canonical type key | key validated at replay; helper materialized by the finalize passes |
| hasher dispatch fixup | canonical type key | key validated at replay; hasher materialized by the finalize passes |
| `.data` relocation | class `OWN_DATA` + offset in the procedure's contribution, or class `GLOBAL` + global name, or class `RAW` | section base + offset, or `global_offsets[idx]` |
| `.rodata` relocation | class `OWN_RODATA` + offset, class `GLOBAL` + global name (a `@(rodata)` global), class `RODATA_STRING` + string content (an interned string owned by another procedure), or class `RAW` | section base + offset, `global_offsets[idx]`, the module's string interning table (re-interned only in a pruned attempt), or the verbatim addend |
| `.symbol` relocation | symbol name and addend | linker |
| text offsets | absolute at capture | re-based by `new_text_start - old_text_start` |

`RAW` covers symbol references and addends patched after procedure emission
(type-info blobs, dense type table). A record is rejected at capture if a
`.data` reference matches none of those classes, if a `.rodata` reference
leaves the procedure's own contribution (and is neither a laid-out global nor
an interned string start), or if the relocation patches a non-text section.

String blobs are interned module-wide by content (`rodata_string`): the first
procedure that uses a literal owns its bytes, and a later procedure's
reference points into that earlier contribution. The record stores such a
reference by content, and each record lists the interned strings its own
rodata contribution owns (offset inside the contribution, content). At replay
the owned strings are registered in the interning table at their replayed
offsets, so a later record resolves its reference to the same bytes. When the
owner is not part of the program (only possible in a pruned attempt) the
string is re-interned, which keeps behavior but may add a copy; a build that
promises byte identity refuses instead.

Thread-local addresses are the one value baked into instructions without a
relocation (`tls offset - aligned template size`). The blob stores a
fingerprint of the whole TLS layout (offset per TLS global by name, template
size and alignment) and a procedure marked `uses_tls` is only replayed when it
matches.

## 5. Per-procedure soundness conditions

A procedure is stored only when its emitted output depends on nothing but its
checked body and the package identity:

- it is reachable, non-foreign, and - if it is a generic specialization (a
  name with a second `$`) - its portable instantiation key
  (`types.instantiation_key`: template identity, bound type keys, int/string
  bounds) is known. The record is identified by that key, never by the serial
  suffix in the name (assigned in global instantiation order); the key is also
  what a call fixup to the specialization stores, so a later program resolves
  the same bounds to its own procedure index;
- it emitted no shared helper code inside its range: no helper-call, hasher,
  map-info or map-cell fixups (those helpers are lazily emitted into the text
  and shared between procedures), and no helper offset (hash/equality routine,
  map info, map cell, byte/cstring hasher) falls inside its text range. The
  second part matters because a helper emitted *inside* a procedure is patched
  immediately and never appears as a fixup, so the fixup lists alone would
  accept the procedure and replay it without the helper;
- no `.text`/`.bss` relocation target;
- no call to a generic specialization without a portable instantiation key
  (same reason as above; the callee would be resolved by a name that is not
  portable).

At replay time a procedure is emitted again only if every symbolic reference
resolves: callee names to reachable procedures, global names to reachable
globals, type keys to table entries, TLS layout when used. Each record is
independent; a failed record falls back to the emitter and later records may
still replay.

A replay is atomic: every reference that can fail is resolved before the
record's text, data or fixups are appended, so a refused record leaves the
module exactly as it was. A half-applied record would leave text no captured
procedure owns (invisible to the replay cache and to the strict replay
invariant) and shift every later procedure, breaking byte identity with a
normal build.

A procedure's type-info needs that no emitted fixup names are part of the
record too (format v9, `ti_needs`): an interface conversion bakes the dynamic
type id into the text and a `typeid` literal is an immediate, so a full build
learns the need from the AST reach walk - which a pruned body does not have.
The record stores them as canonical type keys; replay marks each needed before
the dense type table is laid out, and a key that does not resolve in the
current program aborts a strict (pruned-package) attempt instead of dropping
the blob. A needed type without a portable key refuses the record at capture.

### 5.1 Folded procedures

Identical-code folding (`src/backend/x64/fold.odin`) gives several procedures
one representative and removes the duplicates' text, so a folded procedure has
no bytes of its own and used to have no record at all: a pruned attempt that
reached one aborted. Its record is now an *alias* (`alias_of` names the
representative by canonical name or instantiation key, `alias_inst` selects
which; all content sections are empty).

Replay accepts an alias only in a pruned attempt (a build promising byte
identity emits the procedure normally and lets its own fold decide), and maps
the procedure onto the representative's placement instead of appending text -
exactly the offset the fold would leave. Before that mapping is accepted,
after every procedure is emitted:

- the representative must be reachable and placed (`offsets > 0`), following
  alias chains to the final representative;
- the folded procedure must not be address-observable (exported, a procedure
  value, a `@(rodata)` procedure address, or a relative-call owner): the fold
  never merges such a procedure, and the alias would change its address.

Any failure aborts the attempt (retry from source). The record is keyed by the
folded procedure's portable identity, so a changed representative (different
package content) or a changed specialization bound is simply a different key -
the stale alias cannot match.

Helper references are only *validated* at replay, never materialized there:
a normal build creates the shared hashers, map info and map cells in
`finish_module` (the hasher dispatch pass, then the type-info blobs, then
`emit_finalize_map_fixups`) or inside the procedure that first uses them, and
the replayed record appends its fixups to the same lists so those passes
create the helpers at the same offsets. Ensuring a helper during replay
instead would emit its text and data in the middle of the module and make the
replayed binary differ from a normal build byte for byte (the e2e test
compares them). A build that promises byte identity (no interface pruning)
therefore refuses a record whose helper does not exist yet: it falls back to
the emitter, which creates the helper where a normal build would. A pruned
build compares behavior and the procedure set, not raw bytes, so it keeps the
replay and lets the finalize passes create the helper; anything that cannot
be resolved aborts the attempt and it retries from source.

## 6. Measured result

bst build, 7 interleaved rounds. Each round restores the original source and
adds a new global plus a use of it in `main`, so the shape changes every round
and the whole-program image cache misses; the emission store is seeded from an
earlier build and each build uses a fresh cache directory (the incremental
daemon is bypassed). 370 procedures replayed per cached build; every cached
executable was byte-identical to the normal build (`cmp`).

| configuration | best ms | median ms |
| --- | ---: | ---: |
| package cache off | 207 | 213 |
| package cache on | 200 | 208 |

Emit phase alone (`-show-timings`), 5 rounds on one shape-changing edit:

| configuration | emit ms (per round) | median |
| --- | --- | ---: |
| off | 30.7, 30.5, 30.9, 30.3, 31.2 | 30.7 |
| on | 23.0, 23.4, 23.3, 26.2, 26.1 | 23.4 |

Retired user-space instructions for the same build (`perf stat -e
instructions:u`), 5 interleaved rounds:

| configuration | instructions (median) |
| --- | ---: |
| package cache off | 1,213,063,595 |
| package cache on | 1,154,310,705 |

About 7 ms of the emit phase (24%) and 59 M instructions (4.8%) on bst,
roughly 2% of the whole build wall time; the rest is check and link.

Byte-identity evidence (`cmp` against a normal build):

- hex-importing program, successive edits to `main` (comment, longer string
  literal, changed array type, added statement): 323 procedures replayed each
  time, all identical;
- a *different* hex-importing program (extra global, extra procedure,
  different `main`): 49 procedures replayed from the first program's store,
  identical;
- bst with an added global and helper procedure: 370 procedures replayed
  from the unedited program's store, identical and runs.

The e2e suite covers same-program replay, cross-program replay and corrupt
entry rejection (`tests/run.sh`, "package emission cache").

## 7. Enabling

```
ODINC_CACHE=all,-pkg_emit  # opt out (on by default)
ODINC_DEBUG_PKG_EMIT=1    # one stderr line: procs replayed / packages saved
```

Requires the disk cache (`ODINC_NO_CACHE` unset) and the direct backend.
Entries live in `<ODINC_CACHE_DIR>/pkgobj/`.

## 8. Remaining work

1. **Helper code.** Helper *references* are cached by canonical type key and
   resolved by the normal finalize passes at replay (map info, map cells,
   hashers). Procedures that emitted the helper code itself inside their range
   are still rejected: their text blob contains the helper's already-patched
   bytes, so a replay would either duplicate it (a different layout than a
   normal build) or drop it (the map-returns-0 bug).
   A per-helper content record needs format v6 with *segmented* text: the
   helper events (canonical type key, offset in the record) interleaved with
   the text segments. At replay each helper is materialized in place only when
   it does not exist yet - if it already exists the record must be a miss,
   because the segment offsets would no longer match a normal build. The
   helper's identity is its canonical type key closure, not a hash of its
   patched bytes (those embed sub-helper displacements that depend on layout).
   Measured before investing: bst rejects no procedure for this reason (its
   122 rejections are no-text stubs), so the win is limited to programs where
   a storable procedure is the first user of a helper. The 624 rejected
   procedures measured on bst (docs/iface_payload_manifest.md) are 548
   unreachable procedures with no emitted text and 76 reachable ones whose
   only remaining cause was the cross-procedure string reference closed in
   format v8.
   TLS layout identity is still entry-wide (a canonical name-sorted layout is
   in place, but the reachable TLS global set can still differ).
2. **Specializations.** Done: records and call fixups use the portable
   instantiation key, captured in every build that has an emission cache in
   play (`sema.check(..., capture_insts = true)`). bst replays 450 procedures
   (44 specializations) instead of ~375 (0). A specialization whose bounds
   have no portable key is still skipped.
   Remaining: a pruned build (interface store in `build`, see
   `docs/emit_replay.md` S8) also needs the reachability closure of replayed
   procedures, since a pruned body cannot mark its callees reachable.
3. **Per-procedure TLS detection.** The TLS fingerprint is entry-wide; a
   finer per-global comparison would let more entries replay when only
   unrelated TLS globals differ.
4. **Incremental daemon integration.** The daemon keeps a per-proc emission
   cache in memory; seeding it from these blobs (and persisting it back) would
   make a daemon restart warm instead of cold.
5. **Data merging/deduplication.** Records carry their own `.rodata`/`.data`
   contribution; aggregating a package's data and deduplicating strings would
   shrink blobs and make replay independent of contribution order.
6. **More coverage.** Freestanding output (entry/TLS helper), the SSA backend,
   and the entry stub/global initializers are still emitted every time.
7. **Store maintenance.** Trimming by mtime like the whole-program cache.
