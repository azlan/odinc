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

- **slot** (filename): `H(compiler fingerprint, main source path, test mode,
  entry spelling)`. A compiler rebuild therefore starts a fresh slot instead
  of trusting a session written by different code, and a session saved under
  one spelling of the entry (`main.odin`, `./main.odin`, an absolute path) is
  never resumed by a build spelling it differently: retained procedures embed
  the spelling in their Source_Code_Location data.
- **entry**: header (magic, version, slot key, import-graph fingerprint,
  main skeleton hash, type-table fingerprint, main proc count, program
  shape counts, pre-load skeleton fingerprint) + identity block
  (per-main-proc body hashes, per-proc checked-content hashes) + payload
  (the session export below). Format v4 appended the pre-load fingerprint
  at header offset 100; every earlier field keeps its offset. Format v5
  ended the identity block with per-package identity records (below); v6
  stores per-source-file records inside them (content, code, declaration and
  per-procedure body identities, M8.223); v7 appends a payload checksum after
  the pre-load fingerprint (header 124 bytes, M8.227); v9 procedure records
  also carry the instantiation substitutions and #branch_location's line
  table; v10 expression records also carry the flags and argument order the
  emitter reads (section 4). The pre-load field keeps its v4 offset.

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

Before loading, the driver probes only the entry header and compares its
pre-load fingerprint with one computed from a main-only, unrewritten parse
of the current text (`preload_skeleton_fp`): the declaration skeleton
(`hash_file_skeleton` over the parse's own counts), with procedure bodies
excluded exactly as in the post-load skeleton. This gate can only retire
a candidate - its mismatch means the post-load skeleton (the same hash
over the rewritten parse) cannot match either, so interface pruning stays
enabled for that build instead of being disabled by a merely existing
entry file. It never enables a resume: every doubt (unreadable header,
unparseable main, `#load` programs, directory entries) keeps the entry a
candidate, and a header this compiler would certainly reject at load
(old version, bad magic, wrong slot, truncated) is not a candidate at
all. Body-only edits keep the fingerprint and still resume. The daemon
refreshes the fingerprint from each served request's pre-rewrite parse,
so const edits it serves are reflected in what it saves.

Restore is all-or-nothing. `session_persist_import` checks, in order:

1. entry magic/version, slot key, import-graph fingerprint and main
   skeleton hash (all in the header, compared before any payload is read
   as a program);
2. payload checksum: one stored 64-bit hash covers every payload byte
   (identity block + session export), so corruption anywhere is caught in
   bulk. The stored per-procedure content hashes were computed from the
   trees the save serialized, and the import is deterministic, so matching
   bytes imply the restored trees match those hashes (they seed the
   emission-replay memo instead of being recomputed);
3. type-table raw fingerprint: the stored table bytes are hashed and
   compared with the header's raw type-table hash before the identity
   import, so only the exact bytes the save wrote are imported (the second
   header identity at offset 68 used to hold a normalized re-export hash
   that nothing compared; it now duplicates the raw hash - M8.230);
4. program shape (proc/global/type counts).

Only then does the driver apply the current edit (`incremental_apply_body_edits`,
the same code path the daemon uses): procedures whose body hash changed are
re-checked against the restored session, their cached hashes invalidated.
The memo seeded from the snapshot is used by emission replay, so unchanged
procedures replay and edited ones re-emit from the re-checked trees. A
corrupt or truncated entry fails a bounds-checked read and falls back to a
full check. Atomic save (temp file + rename) means a kill mid-save can only
lose the new entry, never corrupt the old one.

A main-file edit that adds one plain top-level procedure is applied the same
way (docs/incremental_plan.md M8.231): the procedure is spliced into the
restored AST, checked on its own (`sema.session_add_proc`), and its checked
record is rolled back - `proc_index_of_apd` stores `-1` for it - so the
restored program is the entry's own. The entry round-trips this state: its
header's main procedure count is the current file's, its identity block has
one body hash per main procedure, and its program shape counts describe the
checked program (one fewer than the main procedure count is legal, exactly
like a pruned session's unmapped procedures). A later edit of the added
procedure re-checks it afresh; if it becomes reachable, the recheck cannot
resolve it and the build falls back.

An added import of an already-loaded package (M8.234) needs no format change
either: the flattened AST gains no declarations, so the payload and the
program shape are the entry's own; only the main skeleton hash moves, and a
daemon that serves the edit saves the entry with the new skeleton, so the next
process resumes from it. The daemon-side alias registration lives in the
rewriting context, which is not persisted: a fresh process rebuilds it from
the source's import list during the load.

## 4. Type-table identity import

Checked trees store type IDs from the table they were checked against, so
session restore needs an *identity* import, not the interface merge import:
`types.import_table(..., identity=true)` appends every exported info,
struct, union and proc type verbatim (same IDs, no interning collapse) and
restores the intern maps wholesale (dropping values that are not valid info
indices; see section 6). A pristine-prefix table is required; anything else
falls back to the merge path.

The table's main-package name (`types.Table.package_name`, set by a full
check from the entry file) is not part of the payload: it is display state,
not type identity. It is not merely cosmetic though - it is the `main::`
qualifier of canonical type names, which the emitter writes into type-info
blobs (and runtime `type_info_of` reports) - so `session_persist_import`
restores it from the entry file after a successful import. Without that, a
resumed build's binary was 16 bytes smaller than a fresh one (e2e
`session_resume_type_info_identity`).

This exposed several latent format bugs, fixed along the way:

- **Signed IDs**: `er_id` did not sign-extend, so `-1` sentinels (suffix-name
  ambiguity) came back as `4294967295`. Now `ID(i32(er_u32(r)))`.
- **Bit-fields**: format v1 dropped `Field.bit_offset/bit_width` and
  `Struct_Data.is_bit_field/bit_backing`, so bit-field literals emitted
  wrong after any restore. Format is now v2 (old entries are rejected with
  `Unsupported_Version` and fall back).
- **Procedure flags**: `is_global_init` (the emitter materializes that
  procedure's aggregate literals as static .data) and `is_disabled`
  (`@(disabled=true)` drops the calls) were not serialized. A resumed build
  emitted 32 bytes less data on OLS and actually called a disabled
  procedure. Format v8 carries both (found by `tools/incr_fuzz.py`).
- **Expression flags**: `is_union_tag` (a type-switch case over a union holds
  the variant tag in a typeid word: the emitter must neither canonicalize it
  as a type id nor count it as a type-info need), `is_branch_location`,
  `disabled_call`, `untyped_bool` and `arg_order` (named arguments evaluate in
  source order) were not serialized either. A resumed build needed four
  `bit_set` type-info entries a fresh check never asks for and emitted a
  528-byte larger data section. Format v10 carries them (found by
  `tools/incr_edit_fuzz.py`, `docs/incr_fuzz.md`).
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
  byte-identical; the delta save's hand-mirrored payload walk agrees with the
  export it wrote, and a delta export that copies every record reproduces the
  full export byte for byte; recheck against the imported session works).
  `driver.test_session_persist_probe` / `driver.test_preload_skeleton_fp`
  pin the header classification (valid current-version vs certainly-rejected) and the
  gate fingerprint's edit semantics (body edits keep it; signature, const
  and import edits change it; unparseable mains yield none).
- E2E (`tests/e2e.sh`): `session_resume_after_daemon_restart` (kill daemon,
  edit, resume, binary identical to a fresh build; also asserts the
  pre-load fingerprint matched),
  `session_corrupt_entry_recovers` (corrupted entry falls back to a full
  check and still produces the right program),
  `session_structural_edit_prunes` (a signature edit after a session save
  is gated before loading: preload mismatch in the debug output, pruning
  attempted, output identical to a clean build).
- Corpus differential (seed -> kill daemon -> comment edit -> resume vs
  fresh reference, two rounds, byte + behavior comparison): **total** -
  49 suites byte-identical with resume accepted on both rounds,
  `nbio`/`net` byte-identical via the `#load` fallback (section 8), and
  `http/server`/`sys/posix` pass as fail-equal (every mode rejects the
  merged program).
- Existing differentials still pass: `tools/incr_diff.py` (53/53) and
  `tools/emit_replay_diff.py` (subset).
- `tools/incr_stream.py` (hello/bst): the `revert` step, which restores the
  seed source after structural edits, went from a ~430-450 ms unpruned full
  check to a ~5-11 ms image-cache hit, and the structural steps' binaries
  now match clean builds byte for byte (previously layout-only
  differences); `body_edit_resume` still resumes through the session.
- Full suite: `TMPDIR=/var/tmp ODIN_ROOT=/home/server/code/Odin
  ODINC_NO_CACHE=1 ./tests/run.sh`.

## 7. Save cost (dirty-only export engagement)

The save runs after every daemon request and after every full build, so its
cost is paid constantly: ~92 ms on `tests/src/bst.odin` against a ~286 ms
resume build. Three independent causes were fixed; the on-disk format is
unchanged (the delta produces exactly the bytes a full export would, which
section 6's unit test asserts, so no version bump is needed).

1. **The delta never engaged.** `session_prev_proc_ranges` mirrors the
   payload layout by hand, and it skipped two booleans plus the three ints of
   each generic struct template where the export writes three booleans plus
   three ints. The walk desynchronized on the first generic struct and the
   save silently fell back to a full export on every program with one (bst:
   all 1873 procedure records re-serialized per save). Fixed, with the unit
   test above guarding the mirror: a one-byte drift now fails a test instead
   of only losing the optimization.
2. **The normalized type-table fingerprint was computed even when reused.**
   When the raw table bytes equal the previous entry's, the stored
   fingerprint is reused - but the expensive normalization (identity import
   into a scratch table + re-export, ~151 M instructions) ran before the
   check and its result was discarded. Now it only runs when the raw bytes
   changed. (The normalization was later dropped entirely as unused - M8.230 -
   and the table export itself is skipped when the table is unchanged -
   M8.229.)
3. **Every procedure was hashed twice per request.** The emission entry's
   save and the session identity block need the same per-procedure
   checked-content hashes, but each save built its own memo. One memo now
   serves both (the driver reuses the replay memo when it still covers the
   program; the daemon shares one for the emission and session saves).

Measured on this machine, `bst.odin`, 7 interleaved rounds, one body edit per
round, fresh process (`ODINC_NO_INCREMENTAL=1`), warm cache:

| metric | before | after |
| --- | ---: | ---: |
| session save ms | 91.8 | 34.2 |
| resume build total ms | 285.8 | 227.4 |
| daemon next-request wall ms (server 39.4 both) | 137.7 | 78.5 |
| resume build instructions (callgrind) | 3.09 B | 2.32 B |
| of which session save | 0.98 B | 0.20 B |

The daemon wall time is the next request's latency: saves run after the
reply, but the single-threaded daemon cannot serve the next request while it
saves, so the save cost leaks into the following build. What remained in the
save was dominated by the type-table export (~177 M), which the entry needed
to write and fingerprint; M8.229 (below) removes that export when the table is
unchanged.

## 8. Residual risks / next steps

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
- Save cost is now ~30 ms on bst (section 7 plus the table reuse below),
  dominated by the checked-program export and the identity block; the
  type-table export is skipped whenever the previous entry's table is
  verified to reconstruct the current one (M8.229).
- A restored session is not perfectly identical to a fresh one: the type
  table's main-package name was lost on import, so a daemon spawned from a
  resumed session emitted a binary a few 16-byte type-info blobs smaller
  than a fresh build's (same behavior; reported by `tools/incr_stream.py` as
  a size difference and found by `tools/incr_fuzz.py`). Fixed:
  `session_persist_import` restores the package name from the entry file
  (e2e `session_resume_type_info_identity`). Daemon-replayed emissions still
  differ from a fresh build by procedure layout (same size, non-canonical by
  design); `tools/incr_fuzz.py` classifies those as layout-only.

## M8.188 (tentative) - comment-insensitive entry identity and unchanged-entry save skip

Two costs remained on a real program (OLS, 5931 procedures) after the
emission replay work:

1. **Any edit rejected the entry.** The header stored the imported graph's
   content fingerprint, so a comment edit in a dependency made the session
   unreachable and the whole program was re-checked. Entry format v5 ends the
   identity section with one record per loaded package: resolved path, content
   fingerprint, and the package's *code identity* (token stream of its files,
   comments dropped and whitespace absent; `src/driver/code_identity.odin`).
   A record whose content changed is accepted when its code identity still
   matches; the header's content fingerprint stays as a fast path and may go
   stale after such a resume (records decide validity, never the header). The
   entry's own procedure hashes, type-table fingerprint and skeleton hash are
   still validated exactly as before, and the main file's procedures are still
   compared body by body, so only a comments/whitespace edit of a dependency
   can ride the new path.

2. **Every build rewrote the 58 MB entry.** The save now returns early when
   the previous entry already stores the current identity: every procedure's
   checked-content hash, the main body hashes, the program counts and the
   skeleton hash. The payload export (the dominant cost) and the write are
   skipped; the previous entry read remains. A daemon save has no package
   graph at hand and keeps the previous package records when the imported
   graph is unchanged.

Measured on OLS with two compiler binaries (this tree and its parent ceb8c6e),
file entry, 7 interleaved rounds, private caches, medians of the
`-show-timings` total:

| build | before ms | after ms |
| --- | ---: | ---: |
| cold | 1657.3 | 1752.4 |
| warm no-op | 8.8 | 8.1 |
| comment edit in a dependency | 1028.4 | **8.4** |
| one-proc code edit in a dependency | 1329.7 | 1378.2 |

The comment edit is now answered by the whole-program image cache before the
session is even consulted (docs/emit_replay.md, M8.188 section): its 1028 ms
included a full check (sema 443) and a 212 ms session save. Where the image
cache cannot answer, a comment edit resumes instead: the same edit with the
image entries removed measured 918 ms (before: ~1050) - the resume's 547 ms
replaces the 443 ms check, but the 212 ms save is skipped and the emission
replay reuses the resume's procedure hashes (68 -> 17 ms). The code edit is
parity within noise: it is rejected by the package identity (one package
re-tokenized, ~15 ms of entry load) and then does the full work; the save is
~209 ms on both sides.

The remaining resume cost, measured on the comment edit before the image
cache answered it: session entry load 26, **session import 449** (the 58 MB
payload deserialized into checked trees), type table validation 12, procedure
hashing 48 (shared with the emission replay memo), emit replay load 17. The
resume is only worth it once `sema.session_import` is cheaper than the check
it replaces (sema is ~440 ms on OLS): it is the next step, not a solved one.
What is solved: the save skip (an unchanged entry is not rewritten) and the
identity records (the foundation for re-checking edited imported procedures
instead of rejecting them). The import itself was then made ~4x cheaper in
the M8.218 section below.

## M8.200 (tentative) - dependency edits served from the live daemon

Status: implemented for the conservative case (body-only edits in imported
source files); every other dependency edit still falls back to the full check
exactly as before.

### The gap

The daemon keeps the whole checker session live, but its dependency check was
stat-based: `incremental_deps_unchanged` compared every manifest path's
metadata with the baseline and any imported-file change made it reply
"fallback" and exit, so the client did the full pipeline. A one-proc code edit
in an OLS dependency (file entry) measured ~1.15 s, of which the check half is
the dominant term: load packages 98, session entry load 27 (entry rejected by
the package records), sema 464, emit replay load 65, emission 33, link 88,
emission save 19, session save 220, image store 93, daemon spawn 33. The
on-disk session cannot win that back (section 8): importing it costs ~449 ms,
about the check it replaces, and a body edit changes the package code identity
so the entry is rejected anyway. The daemon does not need to import: it has
the session in memory, and its per-proc recheck path already re-checks a
single edited procedure.

### Design

The daemon now keeps a **dependency baseline** and can serve an edit of an
imported file:

- `Dep_File` (per imported source file, in source-id order): path, the source
  text the session was parsed from, stat metadata, package/file index,
  source id and the contiguous range of that file's procedures in the
  flattened AST. The texts are moved out of the load instead of being freed
  (the AST's strings point into them anyway); `Dir_Dep` records each
  dependency directory's metadata plus its regular-file names.
- The stat check classifies: a changed directory is accepted only when its
  file listing is unchanged (an editor's atomic save renames the file and
  bumps the directory timestamp); a changed `#load` target falls back; a
  changed source file becomes a candidate; a changed main file is still the
  old main-edit path (and main+dep together fall back).
- For each candidate file the daemon re-reads it, **re-parses it alone**
  (`packages.reparse_incremental_file`, the same lexer/parser/lowering seed
  the load used) and **re-rewrites it** with the package tables retained in
  the rewriting context (`rewrite_incremental_dep_file`). The context now
  keeps every package's symbols, import aliases (per file), lowering name
  sets and path - moved from the load when it is destroyed, borrowed when
  deferred bodies keep it alive - instead of a cloned subset.
- Guards, each mandatory: the file's procedure count is unchanged; its token
  stream is unchanged **outside procedure bodies** (comments included, so
  anything but body code rejects); every procedure's declaration fingerprint
  (skeleton + where/disabled/link-name attributes + when tag + enclosing
  name) is unchanged. Deferred bodies of the file are materialized first
  (`lazy_fetch`) so the comparison sees real bodies.
- Procedures whose body hash changed are spliced into the session AST (the
  re-parse is retained, like every main-file parse the daemon splices from)
  and re-checked through `recheck_session_procs`. Generic procedures, or
  procedures the session never checked, reject. The recheck must not grow
  the program's procedure/type/global/template/instantiation/group tables
  (compared with the baseline), or the daemon falls back.
- Emission reuses the existing partial replay with the changed procedures as
  the only re-emitted ones. The imports fingerprint is recomputed from the
  retained texts (the loader's fold, proven exact by a baseline self-check)
  so the whole-program image cache entry stays valid; the session is not
  re-saved after a dependency edit (its package identity records would be
  stale, and a reused record could accept edited content for reverted
  sources).

Everything else falls back: declaration/constant/type/import/attribute
changes, added or removed files, excluded files, generic procedures, nested
declarations that change, `#load` files, test mode, and any recheck that
appends program entries.

### Measurements

OLS, file entry, 5 interleaved rounds, private cache directories, medians of
the `-show-timings` total, two binaries interleaved per round: the branch base
plus only the folding capture fix, and this tree (the branch base itself
crashes on the code edit; see below):

| build | + fold fix ms | + dependency edits ms |
| --- | ---: | ---: |
| cold | 2207.7 | 2155.1 |
| warm no-op (daemon) | 239.9 | 232.3 |
| comment edit in a dependency | 8.7 | 9.7 |
| one-proc code edit in a dependency | 1202.7 | **241.6** |

The branch base itself cannot finish the code edit: it dies in the emission
replay with `Invalid slice indices: 474:475 is out of range 0..<474` (the
folding span bug fixed in this tree, described in docs/emit_replay.md); its
cold/warm/comment numbers match the other two within noise. With the replay
fixed, the 1203 ms is the old fallback: load packages 111, session entry load
27 (entry rejected by the package records), check 488, emit replay load 67,
emission 35, link 89, emission save 18, session save 217, image store 15,
daemon spawn 25. With dependency edits the daemon answers instead - one
verification run: parse 25.4 (re-read, re-parse and re-rewrite
the one changed file, then compare declarations and bodies), re-check 1.1,
emission replay + link 130.0 (3260 replayed, 1 emitted), output write 1.4,
server 158.0, client 158.1, total 158.6 (the table's 241.6 is the median under
benchmark load). The remaining cost is emission (the link alone is ~90 ms);
the check half is gone.

Directory entry (no daemon exists for it: `can_incremental` is file entries
only), same setup, fold-fix binary:

| build | + fold fix ms |
| --- | ---: |
| cold | 1414.1 |
| warm no-op | 6.7 |
| comment edit in a dependency | 6.9 |
| one-proc code edit in a dependency | 888.1 |

The directory entry gains nothing from dependency edits (891.7 ms in the same
run, within noise): there is no daemon to serve it, so its edit is the full
build path and the crash-to-888 change is the folding fix alone. The daemon is
what turns the file entry's edit from a full rebuild into a recheck of one
procedure.

Every served code edit was verified against a no-cache full build of the same
edited source: the served OLS binary behaves identically (`ols version`
output and exit code, 5 of 5 rounds) and answers an LSP `initialize`
identically (byte-identical reply). Byte identity of the binary is not
guaranteed for OLS - the incremental path re-emits the changed procedure into
the previous layout, so offsets after it can differ - but the manual OLS
edits run for this work happened to be byte-identical to their full builds;
the e2e case asserts byte equality on a small program.

### Verification

- Unit: `driver.test_dep_decl_text_guard` (the token guard accepts body and
  in-body comment edits, rejects constant, signature, outer-comment and
  added-declaration edits), `sema.test_session_roundtrip`.
- E2E: `incremental_dependency_body_edit` (dependency body edit served from
  the daemon, binary equal to a full build) plus the whole incremental
  section; `emit_replay_folded_fixup_spans` (a folded module with map fixups
  replays without indexing past its compacted lists, and matches a full
  build).
- `tools/incr_diff.py` on stdlib suites (byte-exact).
- The OLS binary built through the daemon runs (`ols version`) and answers an
  LSP initialize identically to a full build.


## M8.211 (tentative) - directory entries on the daemon path

Status: implemented for the conservative case. A directory entry (`odinc build
src/`) now talks to the same daemon as a file entry: body edits of imported
files and of the entry package's files beyond the first are served by the
per-file recheck path, the first entry file by the main-edit path. Everything
else falls back exactly as before.

### The gap and where the time went

`can_incremental` was `!entry.is_dir`, so a directory entry never created an
`Incremental_State`, never tried the daemon (`incremental_try_client` was also
skipped) and never spawned one at the end of a build. Every edit was therefore
the full pipeline. Measured on OLS (private cache, 5 interleaved rounds, medians
of `-show-timings` total, one-proc code edit in `src/common/fuzzy.odin`):

| build | file entry | directory entry |
| --- | ---: | ---: |
| one-proc code edit, before | 170.7 | 1263.0 |
| one-proc code edit, after | 166.6 | **73.0** |

The directory entry's edit was the full build. One instrumented run (837 ms
total, warmer cache than the benchmark) spent: load packages 95, sema 504
(bodies 332, ast_reach 72, signatures 34), emit replay load 69, emission 34,
dynamic link 12, emission save 16, image store 98, write 9; the benchmark's
1263 ms median is the same pipeline under load and with the comment edit
before it. The file entry's edit was already daemon-served after M8.200.

Why a directory entry could not use the daemon: the daemon's session describes
one *main file* (`state.main_abs`, re-read and re-parsed per request) plus a
list of imported files. A directory entry's entry package is a set of files
merged into one flattened AST (file 0 keeps source id 1, the rest get 2..N
before the imported files), so there was no single main file to key or edit.

### Design

- **The socket is keyed by the directory** (`incremental_socket_path(...,
  abs_src, ...)`, abs_src is the absolute entry path): `odinc build src/` and
  `odinc build src/main.odin` keep separate daemons, each with its own entry
  shape.
- **Entry file 0 is the main file**: `state.main_abs` is `entry.files[0].path`
  (the sorted first file), its baseline parses from its own text, and the
  existing main-edit path (skeleton/body hashes, const planning, per-proc
  recheck) applies unchanged. `main_counts` is that file's declaration count,
  and the flattened AST keeps its procedures first, so the existing index-based
  splice is exact.
- **The other entry files are dependency records**: `dep_files` starts with one
  `Dep_File` per extra entry file (`entry_dep_count`, package 0, their real
  file index, source id `j+1`), then the imported files with source ids
  continuing after them. They are re-parsed with the environment
  `parse_main_file` used (the file's own scanned name sets and lowering seed 0,
  `incremental_reparse_file`), re-written with the retained package-0 tables
  and spliced by the same guards as imported files.
- **The entry file set is pinned**: a sorted basename list of the entry
  package's `.odin` files is compared per request; an added, removed or renamed
  entry file falls back. Only `.odin` files count, so an output binary written
  into the directory does not invalidate anything.
- **The whole-program cache text is rebuilt**: `incremental_entry_text`
  reassembles the combined entry text (name, newline, file text, newline per
  file) from the retained per-file texts, so a daemon-served edit stores its
  image under the same context/seeds the next client will compute (the main
  handler previously used the first file's text only, which would have made
  every later no-op miss).
- **Session persistence stays file-entry only**: the on-disk session slot and
  its main-only-parse resume path are unchanged (`!entry.is_dir` gates), and
  the daemon does not re-save a directory entry's session.
- **Any doubt disables serving**: if the dependency baseline cannot be
  captured (or the main-file baseline parse fails), `serve_disabled` is set and
  no daemon is spawned - an entry file outside the baseline would otherwise go
  unnoticed.

A latent bug found on the way: after a *pure* emission replay (no changed
procedure) the daemon replaced `state.cache_arena` with the empty request
arena, destroying the storage the inherited emit cache points into; the
following `emit_persist_save` then crashed. Both handlers now swap the arena
only when the request actually stored a new cache (`new_cache_ar.total > 0`).

### Verification

- Unit: `driver.test_entry_combined_text` (the rebuilt entry text is byte-exact
  for a directory entry and a no-op for a file entry),
  `driver.test_dep_decl_text_guard`, `sema.test_session_roundtrip`.
- E2E: `incremental_directory_entry_daemon` (dependency body edit, entry file
  beyond the first, first entry file through the main path - each served from
  the daemon and byte-identical to a full build - and an added entry file
  falling back to a correct full build) plus the whole incremental section.
- `tools/incr_diff.py` on stdlib suites (byte-exact).
- The OLS binary built through the daemon runs (`ols version`) and answers an
  LSP initialize identically to a full build.

## M8.218 (tentative) - a session import cheaper than the check it replaces

Status: implemented. On OLS the session import is now ~2.5x cheaper than
before and ~2.2x cheaper than the full check it replaces.

### The gap

After M8.188 the resume was measured but not yet a win: the 58 MB OLS entry
took ~450-470 ms of payload import (595 ms including the entry load and the
type-table validation), about the same as the ~500-530 ms check it replaces,
so a fresh process (no daemon) gained nothing by resuming. Stage timings
(`ODINC_DEBUG_SESSION=1`, printed by `session_import` and `program_import`)
split the ~568 ms `session resume` on OLS (5977 procedures):

| stage | before ms |
| --- | ---: |
| type table identity import | 10 |
| checked program (5977 procedure records, 56 MB) | 428 |
| const environment | 12 |
| session tables (templates, instantiations, groups) | 18 |
| type-table fingerprint (re-export + hash) | 12 |
| per-procedure content hashes | 48 |
| session entry load (58 MB read + identity block) | 26 |

### Root cause

The checked program import was the dominant term, and inside it two costs
that had nothing to do with the data being large:

1. **Every scalar read was a function call around a byte loop.**
   `persist.get_u64` assembled the value with `for i in 0..<8 { v |= u64(b[i]) << ... }`
   over a slice returned by `r_raw`. The direct backend has no general
   inlining, does not unroll the loop and does not hoist the per-index bounds
   checks: callgrind measured **~527 instructions for one 8-byte read**, and
   `get_u64` with its callees was 30% of the whole resume build. The writer
   had the mirror image.
2. **The AST lookups were linear per record.** Re-attaching borrowed
   declarations (parameter/return defaults, generic templates, const
   environment entries) scanned the whole flattened file for every stored
   procedure or entry - O(procedures x declarations), ~8% of the build.

### Design

1. **persist scalar access** (`src/persist/persist.odin`): `get_u8/u16/u32/u64`
   and `put_u16/u32/u64` now do one unaligned machine access
   (`intrinsics.unaligned_load/store`) with a single bounds check on
   little-endian targets; the byte-wise path is kept under
   `when ODIN_ENDIAN == .Big`. `get_int`/`get_f64` are flattened onto
   `get_u64`. The wire format is untouched: the bytes are identical.
2. **Fixed-width runs decoded as one block** (`src/checked/serialize.odin`):
   an `Expr` record is `head(63 bytes) + variable fields + tail(48 bytes)`,
   a `Stmt` record `head(22) + ... + tail(28)`, a `Local` `head(39) + ...`.
   `#packed` mirrors of those runs (`Expr_Head`, `Expr_Tail`, `Stmt_Head`,
   `Stmt_Tail`, `Local_Head`) are read with a single `persist.get_block` and
   the fields are assigned from the mirror - no call per field, no bounds
   check per field. The writers are unchanged, so the format is identical;
   `#assert(size_of(...) == ...)` pins each mirror to the writer's widths, and
   any drift desynchronizes the record, which the exact-consumption check and
   the content hashes reject (fallback to a full check, never a wrong resume).
3. **Indexed AST lookups**: `checked.Ast_Proc_Index` (name -> first
   declaration, name -> the only declaration when unique) is built once per
   program import/export; `sema.Ast_Decl_Index` (name -> procedure,
   (name,position) -> const) once per session import. The lookup semantics are
   unchanged (first match wins; the template lookup still refuses a name with
   no or several declarations).

### Measurements

9 interleaved rounds, two compiler binaries (this tree and its parent
cd8d123c), private cache directories, medians of `-show-timings` values,
`ODINC_NO_INCREMENTAL=1` (fresh process, no daemon); each resume round starts
from a pristine seeded entry and applies one body edit to a live procedure.

OLS, file entry:

| metric | before ms | after ms |
| --- | ---: | ---: |
| session import (`session resume`) | 595.4 | **236.5** |
| full check (`sema`, session disabled) | 533.4 | 517.2 |
| resume total, one-proc edit | 1538.2 | **1140.2** |
| check total, same edit | 1570.0 | 1484.0 |
| warm no-op total | 1337.5 | 958.4 |

bst:

| metric | before ms | after ms |
| --- | ---: | ---: |
| session import | 111.6 | **63.0** |
| full check (`sema`) | 112.0 | 109.4 |
| resume total, one-proc edit | 345.4 | **303.8** |
| check total, same edit | 370.4 | 368.8 |
| warm no-op total | 295.5 | 254.9 |

In the callgrind profile of the baseline resume the session import was 70% of
the whole build's instructions; the remaining import is now 93 ms of
procedure records (265308 expressions), 10 ms of type table, 13 ms of
type-table validation and 48 ms of per-procedure content hashing. The check
total is unchanged (the persist speedups also help the cached paths
slightly, within noise here).

### Verification

- Unit: `sema.test_session_roundtrip` (export -> import -> re-export is
  byte-identical; the delta-save mirror agrees with the export),
  `driver.test_session_persist_probe`, the x64, ir and driver suites.
- E2E: the full suite (1477 cases, including the whole incremental section
  and the persistent daemon session cases) passes.
- `tools/incr_diff.py` on strings, fmt, slice and encoding/json: 4/4 agree,
  0 diverge (byte-exact).
- The OLS binary built through a resume runs (`ols version`) and answers an
  LSP `initialize` byte-identically to a full build (the binaries differ, as
  documented above: a resumed build re-emits into the previous layout).

## M8.223 (tentative) - resuming dependency body edits

Status: implemented for body-only edits of imported source files; every other
dependency edit still rejects the entry and runs the full check exactly as
before.

### The gap

After M8.218 the session import (236 ms on OLS) is cheaper than the check it
replaces (~520 ms), but an entry was still rejected for any edit of a
dependency: the per-package identity compared *code* identities (full token
streams), and a body edit changes them. A fresh-process one-proc edit in an
OLS dependency therefore paid the full pipeline (~1.0 s): entry load 26,
sema 477, emit replay load 65, session save 227.

### Root cause, and a latent record bug

Two independent problems:

1. The record only stored the full code identity, so a body edit and a
   declaration edit were indistinguishable - both had to be rejected.
2. `loaded.packages[i].path` was always `""` on an eager load (session
   candidate or daemon): `capture_rewriting_context` moves the paths into the
   rewriting context and clears the load context's fields, and
   `capture_loaded_packages` ran *after* it. Entries saved by a lazy build
   (the default) stored real paths while every resume runs eager, so the path
   comparison failed before any identity was consulted (the v5 code-identity
   path only matched when the entry itself came from an eager save). The two
   captures are now ordered the other way around.

### Design

The entry (format v6) stores one record per package and one record per source
file: the content hash (file bytes), the code identity (token stream), the
declaration identity (token stream outside the procedure bodies) and one body
identity per procedure (the token stream inside each body, in flattened-AST
order).

- The declaration identity masks exactly the bodies the flattened AST reports
  (source-id grouped per file, as `incremental_capture_dep_files` does), so a
  body edit - nested declarations inside a body included - leaves it
  unchanged, while a signature, constant, import, attribute or file-set change
  moves it. A file that declares nested procedures is refused (below): their
  bodies overlap the enclosing one. Positions are not hashed: a length-changing edit still matches.
- On load, a changed package is re-tokenized once per file. Content-equal files
  are unchanged, code-equal files were edited in comments/whitespace only
  (accepted as before), declaration-equal files were edited in bodies only:
  the entry is accepted and the file's per-procedure body identities name the
  edited procedures.
- After the import (which still validates every stored procedure hash, the
  type table and the program shape), the edited files go through the same
  per-file path a daemon request uses - re-parse, re-rewrite with the retained
  package tables, procedure count/name/declaration-fingerprint guards - and
  the edited procedures are re-checked with `recheck_session_procs`. The
  recheck must not grow the program's tables, and the session is not saved
  afterwards (its package records would describe the pre-edit sources).
- The entry's apd -> checked-proc mapping was recorded against the AST of its
  own build, which can have a different procedure layout (a pruned load
  synthesizes fewer declarations; OLS was off by 15). Before the re-check the
  edited file's procedures are re-mapped by their unique program name, so an
  edit can never be spliced into the wrong checked procedure.
- Any doubt falls back to the full check: a changed declaration identity, a
  procedure list that does not align, a file with nested procedures (their
  tokens overlap the enclosing body, so an edit could not be attributed),
  a generic or uncharted procedure, an ambiguous name, or a recheck failure.

### Measurements

OLS, file entry, 5 interleaved rounds, private cache directories, medians of the
`-show-timings` total, two binaries interleaved per round (this tree and its
parent fbf10d5b); one-proc code edit in `src/common/fuzzy.odin`:

| build | before ms | after ms |
| --- | ---: | ---: |
| cold | 1878.5 | 1898.1 |
| warm no-op | 556.8 | 564.4 |
| comment edit in a dependency | 7.4 | 8.2 |
| one-proc code edit in a dependency (fresh process) | 1266.9 | **496.2** |
| one-proc code edit in a dependency (daemon) | 71.9 | 71.3 |

The code edit is the row this round targets: before, the entry was rejected by
the package records and the build ran the full pipeline; after, it resumes and
re-checks one procedure. The comment row is the image cache answering; with
the image entries removed so the session decides, the same comment edit
measured over 3 interleaved rounds is 1345.6 -> 561.6 ms (before, the path
comparison rejected the entry; after, the code identity accepts it and
nothing is re-checked). One instrumented run of the edit, before: session entry
load 25.5, sema 476.8, emit replay load 65.4, session save 226.7, total 998.3.
After: entry load 29.3, session import ~190 (payload 124.3, type table 13.6,
5978 procedure hashes 52.4), the dependency re-parse/guards/re-check inside the
236 ms `session resume`, emit replay load 18.8 (1 changed), emit save 15.7,
total 487.6. What remains is the 58 MB payload import (M8.218) and the
per-procedure content hashing.

Cold builds pay for the richer entry: per-file records with body identities add
~1.9 MB to the OLS entry and ~40 ms to the save (431 -> 475 ms, ~2% of the
build). Warm no-ops, comment edits and daemon-served edits are unchanged within
noise - the daemon path never consults the entry.

The resumed binary was checked against a full build of the same source: `ols
version` output and exit code identical, and the LSP `initialize` reply
byte-identical (1260 bytes); the binary itself differs, as documented in
section 8 (a resumed build re-emits into the previous layout).

### Verification

- Unit: `driver.test_session_file_identity` (a body edit, length-changing
  included, keeps the declaration identity and moves exactly the edited body;
  signature, constant and nested-declaration edits behave as designed),
  `driver.test_session_pkg_record_match` (Match/Dirty/Reject verdicts and the
  per-procedure flags), `driver.test_session_body_ranges_nested` (a nested
  procedure marks its file), plus the existing session tests;
  `sema.test_session_roundtrip`.
- E2E: `session_dependency_body_edit_resumes` (a dependency body edit resumes
  from the saved entry, re-checks without a `sema` line, and the binary is
  byte-identical to a full build) and
  `session_dependency_declaration_edit_falls_back` (a declaration edit of the
  same file is rejected and still builds the right program). The full e2e
  suite passes (1485 cases).
- Suites: src/sema, src/driver, src/backend/x64 and src/ir unit tests pass.
- `tools/incr_diff.py` on strings, fmt, slice and encoding/json: 4/4 agree,
  0 diverge (byte-exact; the json test binary exits with SIGSEGV on both
  sides, as before).

## M8.227 (tentative) - a cheaper fresh-process resume

Status: implemented for the entry load, the validation and the manifest reuse;
the lazy procedure-record import is analyzed below but not implemented.

### The gap

After M8.223 a fresh-process one-proc code edit in an OLS dependency resumes,
but the resume itself still cost ~230 ms of a ~500-570 ms build (the numbers
in this section are medians of 5 interleaved rounds under a lock on a loaded
shared machine, so they sit above the M8.223 table's). Stage timings
(`ODINC_DEBUG_SESSION=1`, `-show-timings`):

| stage | before ms |
| --- | ---: |
| session entry load (58 MB read + identity records) | ~45 |
| session import payload (5977 procedure records) | ~112 |
| of which checked procedure records | ~89 |
| type table identity import | ~12 |
| per-procedure content hashes | ~47 |
| type-table fingerprint (re-export + hash) | ~12 |
| emit replay load | ~18 |
| emit replay save | ~14 |
| image store (manifest rewrite) | ~93 |

### Design

1. **Mapped entry** (`src/driver/mapped_file.odin`): the entry - and the
   previous entry a save reads - is mapped read-only instead of being read into
   the heap. The persistence reader already works on a byte slice, so the
   import parses straight out of the page cache. The mapping keeps the inode
   alive, and entries are only ever replaced by an atomic rename (never
   truncated in place), so the mapped bytes stay stable under a concurrent
   save. Entries that cannot be mapped fall back to the old read.
2. **Payload checksum instead of per-procedure re-hashing** (format v7, header
   124 bytes): the header now stores one 64-bit checksum of the payload
   (identity block + session export), computed at save. At load the payload is
   hashed once (four independent multiply-xor chains over 32-byte blocks) and a
   mismatch rejects the entry like any other failed check. The import is
   deterministic and the stored procedure hashes were computed from the trees
   the save serialized, so matching bytes imply the stored hashes match the
   restored trees: the 5977-procedure re-hash loop is gone and the stored
   hashes seed the emission-replay memo directly (the edit path clears the
   flags of re-checked procedures exactly as before). The delta save validates
   the previous entry's checksum before copying any record out of it - a
   record copied from a corrupt payload would otherwise be re-blessed by the
   new entry's own checksum.
3. **Type-table validation without a re-export**: the entry already stores the
   raw type-table hash. The import compares it against the stored bytes (the
   same bytes the identity import is about to consume) and then imports them
   as before; the re-export of the restored table that only existed to be
   hashed is skipped. A matching raw hash implies the stored normalized
   fingerprint, which was computed from those bytes at save.
4. **Manifest reuse across pruning variants** (`src/driver/cache.odin`): the
   whole-program manifest is keyed by the context key, and the driver appends
   a pruning marker to that key. A resumed build runs unpruned (a session
   candidate disables pruning), so it never found the manifest its own cold
   build wrote (pruned) and re-tokenized all 449 source files at image-store
   time (~90 ms). The manifest write now falls back to the sibling context key
   when its own manifest is missing: the per-file code identities do not depend
   on pruning (only the image/content keys do, and those are validated
   separately).

### Measurements

OLS, file entry, 5 interleaved rounds, private caches, medians of the
`-show-timings` total, two binaries interleaved per round (this tree and its
parent 9cb4b6c8); the no-op and comment-edit rounds remove the image entry so
the session decides:

| build | before ms | after ms |
| --- | ---: | ---: |
| one-proc code edit in a dependency (fresh process) | 567.9 | **422.5** |
| warm no-op (session decides) | 594.3 | **428.9** |
| comment edit in a dependency | 574.0 | **394.2** |

bst (`tests/src/bst.odin`, one body edit):

| build | before ms | after ms |
| --- | ---: | ---: |
| one-proc code edit | 222.2 | **166.7** |
| warm no-op | 202.4 | **151.5** |
| comment edit | 221.8 | **161.7** |

The session resume itself went from 230.6 to 170.7 ms (code edit), 216.2 to
161.7 (no-op) and 215.0 to 158.6 (comment edit); the image store from ~93 to
~12 ms.

### What remains

The 58 MB payload import (~113 ms, ~89 of it procedure records) is now the
largest resume term. Importing only the records the edit needs would have to
defer the checked trees of replayed procedures, and every consumer of a
procedure body (the checker during a re-check, the emitter, the save) reads
the struct fields directly - there is no accessor at which a deferred record
could be materialized, so a partial import could silently see an empty body.
Doing it safely needs an explicit materialization boundary around each
consumer first; it is left for a later slice.

### Verification

- Unit: `src/sema`, `src/driver`, `src/backend/x64` and `src/ir` test suites
  pass (including `sema.test_session_roundtrip` and the driver's session
  header/identity tests).
- E2E: the full suite passes (1491 cases, the whole incremental and session
  section included: resume after daemon restart, corrupt-entry recovery,
  structural-edit pruning, dependency body edits and their declaration-edit
  fallback).
- `tools/incr_diff.py` on strings, fmt, slice and encoding/json: 4/4 agree,
  0 diverge (byte-exact; the first run of slice/json was killed by the OOM
  killer while the e2e suite ran concurrently - re-run alone they agree).
- OLS built through a resume and through a full build of the same source:
  `ols version` output and exit code identical, and the LSP `initialize`
  reply byte-identical (1857 bytes of framed messages).
## M8.228 (tentative) - the daemon request floor

Status: implemented. A one-proc OLS dependency edit served by the daemon went
from ~75 ms to ~38-46 ms (median, file and directory entries), and a burst of
back-to-back edits no longer pays the post-reply cache saves between requests.

### The floor, measured

OLS, private cache, one-proc body edit in `src/common/fuzzy.odin`, directory
entry, `-show-timings` plus the daemon's request log (`ODINC_DEBUG_INC_LOG`)
with temporary stage timers:

| stage | before ms |
| --- | ---: |
| client setup + round trip | ~1 |
| dependency stat scan (449 files + dirs) | 4.2 |
| load gate (`load_gate_blocked`: whole-AST #load walk) | 14.5-21 |
| flattened `#load` fingerprint (main-edit skeleton compare) | 15-19 |
| re-read/re-parse/re-rewrite + declaration guards + body hashes | 2.2 |
| recheck of the edited procedure | 0.6 |
| emit replay: procedure loop / finish_module / store_cache | 10.4 / 14.8 / 4.4 |
| dynamic link (full, no cache) | 11-25 |
| output write (`O_TRUNC`, 5.5 MB) | 1.5-8.6 |
| **server total** | **~75** |
| post-reply, off the path: image store / emission entry | 12-94 / 65 |

The persistent daemon itself already worked: the socket
(`/tmp/odinc-inc-<fp>.sock`) is keyed by cache dir, absolute entry path, test
mode, compiler fingerprint and `ODIN_ROOT`; it idles out after five minutes;
a stale socket simply fails the client connect and the following full build
unlinks and rebinds it; a compiler rebuild changes the fingerprint and thus
the socket path. The spawn (~27 ms, measured at the end of a full build) is
paid once per daemon lifetime, not per invocation - the client-to-server delta
of a served request is ~1 ms. What was paid per request were the stages
above, two of them whole-program walks that repeated on every request.

### Design

1. **Load gate cache** (`incremental_load_gate`): `load_gate_blocked` walks
   every declaration and body of the flattened program to find `#load`
   expressions (~15 ms on OLS), and three request paths called it per
   request. The verdict only changes when the load structure of the sources
   changes: a dependency edit is rejected whenever its file contains any
   `#load` (resolvable or not), so it can only remove loads and the cached
   verdict stays valid; a served main-file edit that re-checked something
   clears the cache. The gate's semantics are unchanged - it still blocks
   every replay when an unresolvable `#load` exists.

2. **Flattened load fingerprint cache** (`incremental_fp_with_flattened_loads`):
   the main-edit path compares the new skeleton against the baseline with the
   flattened file's whole-file `#load` fingerprint mixed in - another
   whole-program walk, paid on every no-op request too. Cached under the same
   validity rules as the gate; a no-op request leaves both valid.

3. **Link cache on the dependency-edit path**: dependency edits rebuilt the
   whole dynamic link (~11 ms, 25 ms cold) although the main-edit path
   already reuses its previous link when the layout is unchanged. The handler
   now passes the same cache and keeps its arena exactly when a full link
   stored one (a hit allocates nothing).

4. **In-place output write** (`write_image_file`): `os.write_entire_file`
   opens with `O_TRUNC`, so the filesystem drops and reallocates every block
   of the multi-MB image on each build (measured ~8 ms vs <1 ms for the same
   6 MB image). The image is written over the existing file (a write past the
   old end extends it) and the tail truncated; the result is byte-identical,
   and the fallback is the old call. Used by the daemon handlers, the full
   build and the whole-program cache hit.

5. **Post-reply saves yield to a waiting request**: after replying, the
   daemon saved its whole emission entry (~65 ms on OLS, memo hashing
   included) and, for main edits, the session. A client that connected while
   the save ran waited for it. The saves are pure optimizations for later
   invocations and every entry is re-validated on load, so before starting
   them the daemon now waits 25 ms for a request: if one arrives it serves it
   and skips the save (the next request's save, or the last of a burst,
   refreshes the entries). The whole-program image store is not skipped: the
   next invocation's no-op cache hit depends on it (`incremental_dep_edit_rebuilds`).

6. **Replay capacity reserves**: the partial replay appended the module piece
   by piece into un-reserved dynamic arrays; reserving the cached totals first
   avoids regrowing them.

7. **Empty recheck early-out**: `recheck_session_procs` with no procedures to
   re-check still built the nested-declaration indexes over the whole program
   (~15 ms on OLS). It now returns immediately.

### Measurements

Two binaries (this branch and its base 9cb4b6c8) interleaved round by round,
7 rounds, private source copies and cache directories per side, medians of
the `-show-timings` totals; the OLS rows edit one procedure body in
`src/common/fuzzy.odin` (a dependency), bst edits one in `bench_proc`:

| scenario | before ms | after ms |
| --- | ---: | ---: |
| one-proc code edit, directory entry | 76.7 | **46.0** |
| one-proc code edit, file entry | 72.2 | **37.8** |
| warm no-op (daemon) | 64.3 | **21.2** |
| comment edit in a dependency | 42.2 | **13.3** |
| bst one-proc code edit | 23.6 | 22.9 |

Stage medians from the instrumented request log (one-proc OLS dependency
edit, directory entry):

| stage | before ms | after ms |
| --- | ---: | ---: |
| dependency stat scan (449 files + dirs) | 4.2 | 4.2 |
| load gate walk | 14.5-21 | cached after the first request (~0) |
| re-parse/re-rewrite/guards/body hashes | 2.2 | 2.2 |
| re-check | 0.6 | 0.5 |
| dynamic link | 11-25 | 1.5 |
| output write | 1.5-8.6 | 0.4-0.9 |

The directory row's write line (8.6 ms) is the benchmark's shared output
file growing from the previous scenario's smaller image; a same-size rewrite
is 0.4 ms (the file-entry row). bst is a main-file edit of a small program -
nothing whole-program to save, and its static link has no cache - so it is
unchanged. The remaining OLS cost is the emit replay itself (~25 ms: the
procedure loop, `finish_module` and the cache store).

Back-to-back edits (no gap, same entry, directory): the client-observed
time of the steady-state edits was 144-158 ms before (the daemon was still
running its post-reply saves when the next request arrived; the server side
itself was 62-72 ms) and 44-47 ms after (server 33-35 ms) - the saves now
yield to the queued request and run when the burst goes quiet.

### Verification

- Unit: `sema.test_session_roundtrip`, plus the src/sema, src/driver,
  src/backend/x64 and src/ir suites.
- E2E: the whole suite (1491 cases), including the incremental cache section, the
  persistent emission replay section and the persistent daemon session
  section. `incremental_dep_edit_rebuilds` caught the first version of the
  post-reply skip (it skipped the image store too, so the next build was not a
  cache hit): the store is now never skipped.
- `tools/incr_diff.py` on strings, fmt, slice and encoding/json: 4/4 agree,
  0 diverge (byte-exact).
- The OLS binary built through the daemon runs (`ols version`) and answers an
  LSP `initialize` byte-identically to a full build.

## M8.229 (tentative) - save-side type-table reuse

Status: implemented. An unchanged type table is no longer re-exported on save:
the previous entry's table bytes are verified to reconstruct the current table
and written verbatim. The save drops by ~10 ms on bst and ~8.5 ms on the merged
official fmt suite; load-side validation is unchanged.

### The gap

After the M8.188/M8.227 work the save was still dominated by the type-table
export: the delta copies unchanged procedure records, but the table is a
different payload field and was re-exported (and hashed, and normalized) on
every save whose entry identity changed at all - a body edit, a new local
variable, anything. On bst one body edit measured, with temporary stage timers:
save 42 ms = table export 11 + checked program 12 + const env 4 + raw table
hash 2 + identity 2 + concat 3 + checksum 1.5 + write 3 (+2.5 misc). The merged
fmt suite: save 46 ms with table export 11.5 and a 21 ms normalized-fingerprint
pass on top (the raw bytes changed relative to the previous entry only because
the entry was written by a pre-import-normalized table - see below).

### Design

`session_table_export_matches(t, data)` (src/sema/session_io.odin) answers:
*would importing `data` reconstruct this table?* It replays the export format
(types/export.odin) against the table and compares every stored value:

- Every array section (infos, structs, proc types, unions, proc infos,
  missing-member positions) is walked in order with its count pinned to the
  table's own length.
- Every map section is parsed the way the importer parses it (into a scratch
  map, so a duplicated key collapses exactly as it does there) and then
  normalized by the importer's own rule for that map: the intern maps drop
  values outside `[0, n_infos)` (`restore_map_id_id`/`restore_map_int_id`),
  string->ID maps apply the identity remap (`restore_map_string_id`: values past
  the stored infos become `INVALID`), and the rest are merged as-is. The
  normalized entries must equal the table's map: same count, same values.
  This mirroring matters in practice: a checked table can carry stale or
  dangling intern entries that the identity import normalizes away, so a
  byte-strict comparison would refuse the reuse after every resume.
- The walk must consume the stored bytes exactly, and the stored format
  version must be the one the mirror was written for
  (`SESSION_TABLE_EXPORT_VERSION`; `types.EXPORT_FORMAT_VERSION` is checked
  against it, so a future format bump disables the reuse until the mirror is
  updated instead of silently accepting a different format).

The driver passes the previous table bytes as an override to the delta export
only after the previous payload's checksum validated (`session_prev_payload_valid`,
the same gate the procedure-record copy uses). `session_export_impl` then
writes the borrowed bytes and leaves `table_data_out` nil (the caller must not
free them); the header's raw and normalized table fingerprints are taken from
the previous entry, which already stores them for exactly these bytes. When the
delta refuses, the driver resets the payload writer before the full export (a
partial delta used to be appended to) and drops any table bytes it produced.

### Why it is sound

The entry written by a reuse is not required to be a full export's bytes; it is
required to *restore what the session holds*. The verifier establishes exactly
that for every exported field, applying the same normalization the importer
applies, and everything else in the entry (checked program records, procedure
hashes, package records) is produced by the existing delta/main paths against
the same table. A resume from the entry runs the same validation as before -
payload checksum, raw table fingerprint against the stored bytes, identity
import, program shape - and then reconstructs the current table. A wrong
"true" would be the only way to break this, so the mirror fails closed on any
doubt: a version mismatch, a count mismatch, an unknown map entry, a
desynchronized walk or trailing bytes all mean "no reuse" and the real export
runs.

### Measurements

5 rounds, one body edit per round, fresh process (`ODINC_NO_INCREMENTAL=1`),
private caches per side, medians of the `session persist save` timing; before
is the base compiler, after this tree:

| program | before ms | after ms |
| --- | ---: | ---: |
| bst.odin | 38.9 | **28.6** |
| merged official fmt suite | 46.3 | **37.8** |

The verification itself costs ~3.5 ms on bst (648 KB table) against the ~11 ms
export it replaces; on a changed table it stops early or after the same walk
and the export runs as before.

### Verification

- Unit: `sema.test_session_table_export_matches` accepts a fresh export and a
  table restored from it, and rejects truncated, extended and version-mismatched
  data plus every export-visible field mutated one at a time on the restored
  table (info fields, field bit width, struct bit-field data, union tag size,
  proc type flags, proc infos, a map value, an added map entry, missing member
  positions).
- Unit: `sema.test_session_delta_export_matches_full` also asserts that a delta
  with the table override still writes the full export byte for byte and leaves
  the caller's table slice nil.
- E2E: `session_table_reuse_resumes` - a seeded session, then two body-edit
  rounds: the first save reports the reuse, both rounds resume (no rejection),
  and both binaries are byte-identical to clean builds.

## M8.230 (tentative) - drop the unused normalized table fingerprint

Status: implemented. A save whose type table changed is ~23 ms cheaper on bst.

The entry header stores a second table identity at offset 68: a hash of the
table's export after one identity import and re-export ("normalized"). It was
written so a resume could re-export the restored table and compare - but that
re-export was removed in M8.227 (the raw hash of the stored bytes proves the
same thing for the bytes the import consumes), and nothing has compared the
stored value since. It stayed in the save path as a pure cost: on every save
whose raw table bytes changed, an identity import plus a full re-export of the
table (~20-37 ms on bst and the fmt suite) ran to fill a field no reader
consults.

The save now stores the raw table hash at offset 68 (the identity the resume
actually re-checks, also stored at offset 92) and the normalization is gone.
The entry format is unchanged; a resume validates exactly what it did before.

bst, one type-adding body edit per round, 5 rounds x 3 runs, medians of the
`session persist save` timing: 59.7 ms before, 36.7 ms after.
