# Persistent checker session (daemon state on disk)

Status: **implemented, on by default** when the disk cache is enabled
(`ODINC_CACHE=all,-session_persist` opts out; direct backend only). Any validation
miss falls back to a full check; a stale binary is impossible by
construction (section 3). The full 53-suite session differential passes
(section 6).

Related: `docs/emit_replay.md` (the emission half this builds on),
`src/driver/session_persist.odin` (slot/entry format, save/load, validation),
`src/sema/session_io.odin` (session export/import),
`src/checked/serialize.odin` (checked program serialization),
`src/persist/persist.odin` (bounds-checked binary IO),
`src/types/export.odin` / `src/types/import.odin` (type-table format).

## 1. Why

The incremental daemon keeps the whole checker session in memory (checked
program, type table, const/template/group tables) and re-checks only edited
procedures (~15 ms rebuilds). That state dies with the process: an idle
timeout, a compiler rebuild (`./build.sh` between edits), or a machine
restart loses everything and the next build pays a full check (~250 ms on
`tests/src/bst.odin`, seconds on real programs).

Emission replay (`docs/emit_replay.md`) already persists the emission half,
so a resumed build still re-checked every procedure. This slice persists the
check half: after a restart, the first build restores the session from disk,
re-validates it against the current source, re-checks only the edited
procedures, and emits (usually by replay). Measured on `tests/src/bst.odin`
(best of 5, `perf stat` instructions, loaded machine):

| build | instructions |
| --- | ---: |
| cold full build, persist off | 2.62 B |
| cold full build, persist on (includes the session save) | 3.54 B |
| resume after process death + one-line body edit | 0.51 B |

The save costs ~0.9 B instructions (~35% of a cold build) and ~7.6 MB of
disk on bst; it is paid once per daemon-served request (off the client's
critical path) or once per full build. Resume is ~5x cheaper than a cold
build even including its own re-save.

## 2. What is persisted

One file per program identity under `<cache>/session/`:

- **slot** (filename): `H(compiler fingerprint, main source path, test mode)`.
  A compiler rebuild therefore starts a fresh slot instead of trusting a
  session written by different code.
- **entry**: header (magic, version, slot key, import-graph fingerprint,
  main skeleton hash, type-table fingerprint, main proc count, program
  shape counts) + identity block (per-main-proc body hashes, per-proc
  checked-content hashes) + payload (the session export below).

The payload (`sema.session_export`) is, in order: the AST-proc mapping
(`proc_index_of_apd`), the type table (`types.export_table` with generic
templates omitted, plus evaluated generic-template layout data), the whole
checked program (`checked.program_export`: enum tables, every procedure,
name tables, globals, const values, coverage/group/instantiation tables),
the const environment, enum infos, generic templates/instantiations, proc
groups, and the remaining small session tables. AST pointers are never
stored: every borrowed AST node is re-attached by declaration identity
(name + position, or template base name for `$<serial>` specializations);
a missing identity aborts the import.

Checked procedures serialize as pools (`stmt_nodes` / `exprs`) with
pool-index references, plus locals, defaults (by owning-parameter index and
expression position), default values, asm metadata and static globals.
Builtin-wrapper procedures whose root statements were never registered in
the pools get their reachable closure appended to the pools on export
(pooled indices unchanged), so nothing is silently dropped.

## 3. Validation (why a stale binary is impossible)

Restore is all-or-nothing. `session_persist_import` checks, in order:

1. entry magic/version, slot key, import-graph fingerprint and main
   skeleton hash (all in the header, compared before any payload is read
   as a program);
2. type-table fingerprint: the restored table is re-exported and hashed;
   the stored fingerprint was computed the same way through an identity
   import, so equality means byte-identical table state;
3. program shape (proc/global/type counts);
4. **every** procedure's checked-content hash against the stored hashes.

Only then does the driver apply the current edit (`incremental_apply_body_edits`,
the same code path the daemon uses): procedures whose body hash changed are
re-checked against the restored session, their cached hashes invalidated.
The memo seeded from the snapshot is used by emission replay, so unchanged
procedures replay and edited ones re-emit from the re-checked trees. A
corrupt or truncated entry fails a bounds-checked read and falls back to a
full check. Atomic save (temp file + rename) means a kill mid-save can only
lose the new entry, never corrupt the old one.

## 4. Type-table identity import

Checked trees store type IDs from the table they were checked against, so
session restore needs an *identity* import, not the interface merge import:
`types.import_table(..., identity=true)` appends every exported info,
struct, union and proc type verbatim (same IDs, no interning collapse) and
restores the intern maps wholesale (dropping values that are not valid info
indices; see section 6). A pristine-prefix table is required; anything else
falls back to the merge path.

This exposed three latent format bugs, fixed along the way:

- **Signed IDs**: `er_id` did not sign-extend, so `-1` sentinels (suffix-name
  ambiguity) came back as `4294967295`. Now `ID(i32(er_u32(r)))`.
- **Bit-fields**: format v1 dropped `Field.bit_offset/bit_width` and
  `Struct_Data.is_bit_field/bit_backing`, so bit-field literals emitted
  wrong after any restore. Format is now v2 (old entries are rejected with
  `Unsupported_Version` and fall back).
- **Map iteration vs `len(m)`**: heavily mutated maps (observed:
  `array_ids` in the fmt suite) can iterate more live buckets than `len(m)`
  reports. The `ew_map_*` writers used to index a fixed-size slice by
  iteration count and could crash; they now collect keys first and write
  the collected count. The underlying corruption traced to data races in
  the parallel package rewrite (workers shared symbol maps, mangle chunks
  and the spec cache by struct copy); those are now mutex-guarded or
  per-worker. Identity restore still drops out-of-range intern values
  defensively (emission re-interns on demand, exactly as a fresh build
  does).

## 5. Gating and lifecycle

- On by default when the disk cache is enabled; `ODINC_CACHE=all,-session_persist`
  opts out. `ODINC_DEBUG_SESSION=1` turns on diagnostics (rejection
  reasons, stage names); it never changes behavior. `ODINC_NO_CACHE=1`
  disables it with the rest of the disk cache.
- Saves: after a full build (driver), and in the daemon after each served
  request. Saves are dirty-only when a previous entry exists: procedure
  records whose content hash is unchanged are copied byte-for-byte from
  the previous payload (records are length-prefixed), and the normalized
  type-table fingerprint is reused when the raw table bytes are unchanged.
  Loads: at the start of `compile_and_link`, after package load,
  only for the direct backend without interface-pruned skips and with lazy
  bodies disabled for the resumed program (body hashes need real bodies).
- `#load`: loaded target bytes are hashed into the skeleton (whole file)
  and into the body hash of each procedure that uses them, so data-file
  edits invalidate correctly while unrelated edits still resume.
  `#load_directory` targets expand to their regular files (sorted, cached
  with stat-validated listings), expression paths are resolved statically
  when literal/concatenation/const-ident based, and loads in imported
  files enter through the flattened-file fingerprint mixed into the
  session skeleton. Anything still unresolvable (dynamic path
  expressions, unreadable directories) falls back to a full check, which
  is always correct. `#load` targets are also registered in the
  whole-program cache manifest so cache validation stats them.
- Test mode (`odinc test`) resumes the same way (the slot key includes the
  test-mode flag); `-keep-executable` binaries are byte-identical to fresh
  builds.

## 6. Verification

- Unit: `sema.test_session_roundtrip` (export -> import -> re-export is
  byte-identical; recheck against the imported session works).
- E2E (`tests/e2e.sh`): `session_resume_after_daemon_restart` (kill daemon,
  edit, resume, binary identical to a fresh build),
  `session_corrupt_entry_recovers` (corrupted entry falls back to a full
  check and still produces the right program).
- Corpus differential (seed -> kill daemon -> comment edit -> resume vs
  fresh reference, two rounds, byte + behavior comparison): **total** -
  49 suites byte-identical with resume accepted on both rounds,
  `nbio`/`net` byte-identical via the `#load` fallback (section 7), and
  `http/server`/`sys/posix` pass as fail-equal (every mode rejects the
  merged program).
- Existing differentials still pass: `tools/incr_diff.py` (53/53) and
  `tools/emit_replay_diff.py` (subset).
- Full suite: `TMPDIR=/var/tmp ODIN_ROOT=/home/server/code/Odin
  ODINC_NO_CACHE=1 ./tests/run.sh`.

## 7. Residual risks / next steps

- `#load` with truly dynamic path expressions (not statically resolvable
  to a literal/concatenation/const path) still falls back unconditionally.
  The opt-out is now the `session_persist` feature of `ODINC_CACHE`
  (`all,-session_persist`); the build-iface e2e cases still need per-feature
  isolation, which that knob provides.
- The dangling intern-map entries seen in source tables traced to data
  races in the parallel package rewrite (shared symbol maps, mangle chunks
  and spec cache across workers); those are now mutex-guarded/per-worker.
  Identity restore still filters out-of-range intern values defensively.
- Generic templates are re-created by name + evaluated layout; two
  same-named templates in different packages would need the AST identity to
  disambiguate (currently refused -> fallback, never a wrong restore).
- Save cost (~35% of a cold build on bst) is paid on every daemon request;
  incremental/dirty-only export is the obvious optimisation if it matters.
