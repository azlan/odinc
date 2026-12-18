# Package-level emission cache

Status: **first slice implemented, off by default** (`ODINC_PKG_EMIT_CACHE=1`).
Direct backend, dynamic (non-freestanding) output only. Any miss falls back to
the normal emitter; correctness never depends on the cache.

Related: `docs/export_data_design.md` (the per-package interface cache this
reuses the key of), `src/backend/x64/pkg_emit_cache.odin`,
`src/driver/package_emit_cache.odin`.

## 1. Why

The interface cache lets `check` serve an imported package from its stored
interface. `build` cannot do that: emission consumes checked bodies. But the
*machine code* a package produced is itself a cacheable artifact. If the
package's interface key is unchanged, the same compiler emits the same
procedures for it; only their position in the module may move (because the main
package changed). Replaying the bytes instead of re-emitting them removes that
work from a rebuild.

## 2. What is cached

One blob per package, holding one self-contained record per emitted procedure:

```
header   magic[8] "ODINXPK1"
         u16 version = 1
         u16 flags
         u64 key.a, u64 key.b            // per-package content key
         u64 shape_fp                   // program-shape fingerprint (section 4)
         u32 global_count, i64 global offsets...
         u32 record_count
record   string name                    // mangled flattened name
         i64 text_start                  // module text offset at capture
         i64 rodata_start, i64 data_start // section lengths at capture
         u32 text_len, text bytes
         u32 n_call;        (i64 disp_offset, i64 callee)*
         u32 n_proc_value;  (i64 disp_offset, i64 callee)*
         u32 n_bounds;      (i64 disp_offset)*
         u32 n_reloc;       (u64 offset, u32 kind, u8 target,
                             u8 reloc_section, string symbol, i64 addend)*
         u32 n_ti;          (i64 reloc_index_rel, u64 tid)*
         u32 n_ti_table;    (i64 reloc_index_rel)*
         u32 rodata_len, rodata bytes
         u32 data_len, data bytes
```

All integers are little-endian fixed width; strings are `u32` length plus
bytes. `reloc_index_rel` is relative to the record's first relocation. Every
read is bounds-checked against the blob length before allocation, and the
header binds the key and the shape fingerprint, so a truncated or foreign file
is rejected rather than trusted.

## 3. Keying

```
pkg_key(P)  = H(interface_key(P), "odinc-pkgobj-v1", backend_flags)
lookup(P)   = H(pkg_key(P), shape_fp)     // file name
```

`interface_key(P)` is the same key the check cache uses
(`src/driver/interface_cache.odin`): compiler fingerprint, package index,
package content fingerprint, and the interface keys of direct imports. The
backend flag keeps backends apart (only `.Direct` is stored today).

The package index is part of the key because flattened names (`__pkgN$`)
embed it, exactly as for interfaces. Two programs that import the same package
at the same flattened index with the same dependencies share entries; a
different import order does not.

## 4. The shape gate

A cached procedure's bytes embed program-wide *indices and offsets*: callee
procedure indices in call fixups, type IDs in type-info fixups, and global
`.data` offsets in relocation addends. Replaying it into an arbitrarily
different program would be wrong. This slice therefore only replays into a
program with the same shape, fingerprinted as

```
shape_fp = FNV1a(
    backend, freestanding,
    for each procedure in order: name, is_foreign,
    for each global in order:    name, type ID, is_foreign, is_thread_local,
    type count, types_fingerprint(program),
)
```

`types_fingerprint` is the existing type-table shape hash of the daemon's
`Emit_Cache`. Body-only edits (a changed literal, an added statement, a
different call argument) keep the shape; adding a type, global, procedure or
specialization changes it and misses. The blob name binds the shape, so
entries for different shapes coexist instead of evicting each other.

## 5. Per-procedure soundness conditions

A procedure is stored only when its emitted output depends on nothing but its
checked body and the shape:

- it is reachable, non-foreign, not a generic specialization (a specialization
  name carries a second `$`; its code depends on bounds chosen by the
  instantiating package, which are not part of the interface key);
- it emitted no shared helper code inside its range: no helper-call, hasher,
  map-info or map-cell fixups (those helpers are lazily emitted into the text
  and shared between procedures);
- no `.text` or `.bss` relocation target (`.text` targets are helper offsets,
  not re-based by a simple text delta);
- every `.rodata` reference points into the procedure's own rodata span;
- every `.data` reference points at a global offset or into the procedure's own
  data span, or is a type-info relocation whose addend is patched after
  emission;
- the relocation patches text fields (`.Text`/`Undefined` section).

At replay time the procedure is emitted again only if the loaded blob's
`global_offsets` equal the current module's (they encode reachable globals and
layout), and the current `.rodata`/`.data` lengths equal the recorded
`rodata_start`/`data_start`. The text delta re-bases every text-relative
offset, so a package can move when main's code grows. If any condition fails
the procedure is emitted normally; later records are independent and may still
replay.

## 6. Measured result

bst build (single main file, dynamic), 7 interleaved rounds, each round a
text-only main edit so the whole-program image cache misses; pkg cache seeded
from an earlier build, each build in a fresh cache directory (the incremental
daemon is bypassed so only emission differs). 407 procedures replayed per
cached build; every cached executable was byte-identical to the normal build.

| configuration | best ms | median ms |
| --- | ---: | ---: |
| package cache off | 206 | 209 |
| package cache on | 196 | 198 |

Emit phase alone (`-show-timings`), same edits, 5 rounds:

| configuration | emit ms (per round) | median |
| --- | --- | ---: |
| off | 32.3, 30.4, 30.1, 34.0, 31.0 | 31.0 |
| on | 22.1, 21.6, 28.3, 22.1, 22.8 | 22.1 |

About 9 ms of the emit phase (29%) on bst, roughly 5% of the whole build; the
rest of the build is check and link.

Byte-identity evidence for a hex-importing program across edits: a comment
edit, a literal change (same text length), an added statement, a main body
change and a reachability-changing edit all produced byte-identical
executables (`cmp`) between cached and normal builds; 351 procedures replayed
for the shape-preserving edits. A main edit that adds rodata falls back (0
replayed) and is still byte-identical. Changing a type or the reachable set
changes the shape and misses, as designed.

The e2e suite covers the positive path (a replay must happen and match a
normal build) and corrupt-entry rejection (`tests/run.sh`, "package emission
cache").

## 7. Enabling

```
ODINC_PKG_EMIT_CACHE=1        # opt in (off by default)
ODINC_PKG_EMIT_DEBUG=1        # one stderr line: procs replayed / packages saved
```

Requires the disk cache (`ODINC_NO_CACHE` unset) and the direct backend.
Entries live in `<ODINC_CACHE_DIR>/pkgobj/`.

## 8. Remaining work

1. **Cross-shape reuse (the big one).** Replace the shape gate with symbolic
   relocation: callee indices by procedure name, type IDs by canonical type
   key, global data addends by global name, and per-package data aggregation
   with a single base delta. Then an entry is reusable by any program
   importing the package, not only one with the same procedure/global/type
   layout. This is the same problem the interface importer solves for types.
2. **Helper code.** Procedures needing shared hashers, map info or bounds/TLS
   helpers are not cached. A helper cache keyed by canonical type key (and
   replayed at a deterministic position) would cover them.
3. **Specializations.** Cache them under their portable instantiation key
   (`types.instantiation_key`) once the interface key carries the bounds.
4. **Incremental daemon integration.** The daemon already keeps a per-proc
   emission cache in memory; seeding it from (and persisting it to) these
   blobs would make a daemon restart warm instead of cold.
5. **Data merging.** Today a record carries its own `.rodata`/`.data`
   contribution and is replayed only when the section length matches.
   Aggregating a package's data (and deduplicating strings) would remove that
   sensitivity to earlier packages.
6. **More coverage.** Freestanding output (entry/TLS helper), the SSA backend,
   and the entry stub/global initializers are still emitted every time.
7. **Store maintenance.** Trimming by mtime like the whole-program cache.
