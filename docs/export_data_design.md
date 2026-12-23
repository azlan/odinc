# Per-package checked interface cache ("Odin export data")

Design note plus working slices. Status: **S4 partially implemented** - the
type-declaration skip path, a driver-level keyed interface store and its suite test
exist; the store is on by default for `check` (section 20). The new code is
reached from tests, `tools/export_diff` and every cache-enabled `check`. Background and ranking: `docs/go_compiler_lessons.md` (rank 1). Go
reference: `cmd/compile/internal/noder/{writer,reader,linker}.go`, `internal/pkgbits`,
`cmd/go/internal/work` (action IDs).

## 0. Summary

Today every fresh `odinc check`/`build` process re-reads, re-parses and re-checks every
imported package from source. The existing whole-program cache only helps exact repeats,
and the stdlib validation stamp (`src/driver/driver.odin:126-199`) only prunes *bodies*
that were validated once, all-or-nothing per import graph.

The target is Go-style export data: each package P is checked once and its checked
surface is serialized, keyed by content, and loaded by importers instead of P's source.
This document specifies what P's interface must contain, how type identity survives a
process boundary, the format, keying, invalidation, how the checker consumes it, the
risks, and the slice plan. Section 11 records what S0 actually delivered.

## 1. Problem and constraints

Measured shape (from `docs/go_compiler_lessons.md`): bst check ~126-140 ms of which
discover ~25-30 ms, parse ~22-26 ms wall, sema ~48-55 ms; core:slice's combined test check
was ~5 min, now ~16 s after sema lookup work. Every one of those numbers is paid again by
every process that imports the same stdlib package.

Odin-specific constraints that make this harder than Go:

- **Flattening.** `packages.load_program` merges all imported files into one `ast.File`
  and mangles top-level names as `__pkgN$Name` (`src/packages/packages.odin:275-449`,
  `1872`). There is no package boundary left inside sema.
- **Per-specialization generics.** A generic proc is checked again per
  `(template, bounds, int/string bounds)` from its AST body (`instantiate_generic`,
  `src/sema/sema.odin:7729`). An interface
  that drops template bodies cannot specialize.
- **AST-driven checking.** Const values, array lengths, `when` conditions, default
  parameter values, struct layout and anonymous types all come from AST nodes.
- **Global interning table.** `types.Table` assigns append-only integer IDs and keeps
  per-kind interning maps (`src/types/types.odin:166-216`); an ID is meaningful only in
  one process.
- **Whole-program cache only.** `context_key` = compiler fingerprint + main path + flags,
  validated over file stats (`src/driver/cache.odin:177-215`, `266-350`). One changed file
  invalidates everything.
- `tests/run.sh` sets `ODINC_NO_CACHE=1`, so the test harness gets no interface cache for
  free; it needs a read-only interface store or prebuilt interfaces.

## 2. What a package interface must contain

An interface is the complete checked surface of one package: everything a later process
needs to resolve names, types, constants, globals and calls into P without reading P's
source.

| Category | Contents | Why |
| --- | --- | --- |
| Identity | canonical package path, package name, ordered file list with per-file content hash and `included` flag, import alias maps (file-scoped), platform/build-tag state | cache key, diagnostics, name resolution |
| Named types | every top-level type declaration: struct, enum, union, distinct, bit_set, SIMD, matrix, proc type. Fully qualified original name; kind; size/align; fields with names, types, offsets, tags, `using`/`subtype`; enum members and values; union variants and tag layout; bit-set element/range/underlying; distinct base; SOA shape | layout, member selection, conversions |
| Type table delta | every `types.Table` entry P created: `Info` rows, `Struct_Data`, `Proc_Data`, `Union_Data`, and the interning/alias maps that let importers re-find them | type identity across packages |
| Constants | name -> `Const_Value` (type ID, integer/float/bool/string/aggregate payload), including untyped values and the active `when` branch | const eval, array lengths |
| Globals | name -> type, `is_const`, thread-local, foreign link name, initializer form, init proc order | codegen, init order |
| Procedures | name -> signature (params with names/defaults, returns, variadic, contextless, foreign, never), plus body availability (see below) | calls, proc values, reachability |
| Proc groups | group name and members | overload resolution |
| Generic templates | template identity, polymorphic parameter names, defaults and constraints, and enough body representation to specialize | generic calls |
| Foreign libs | `foreign import` specs | linking |
| Init/fini | the list and order of `@(init)`/`@(fini)` procs | program behavior |
| Misc | anon enum members, `missing_member_positions` (only if AST is cached), enum info tables | diagnostics, member lookup |

**Exported vs file-visible vs private.** Top-level names in Odin are package-scoped: any
file of P sees all top-level declarations of P (subject to `@(private)`/`@(private="file")`
for *other* packages). Downstream packages only need P's exported surface, but:

- exported generic templates may call private helpers, so any private declaration
  reachable from an exported template must be in the interface (or the template body
  must be re-checked with P's private scope available);
- `@(init)`/`@(fini)` procs are private by nature but run, so they are part of the
  interface;
- constants used in array lengths or `when` conditions can be private and still leak
  into exported layouts.

The safe first rule is: **include every top-level declaration of P**, with a visibility
tag. Size is not the problem (an interface is kilobytes); missing a declaration is.

**Body forms for procedures.** Three options, in increasing order of complexity:

1. *Signature only* for non-generic procs. Bodies are not needed downstream unless the
   proc is generic (specialization re-checks the body) or the backend must emit it.
2. *Template AST* (serialized AST or the cached AST) for generic procs. This is the
   minimum for correctness with per-specialization checking.
3. *Pre-instantiated checked bodies* for the specializations P already produced, as a
   warm-start cache. This is rank 3 of the Go lessons (hash-keyed instantiation) and can
   come later.

For `odinc check`, option 1+2 is enough. For `odinc build`, emission still needs bodies
or a per-package object/emission cache; the interface alone speeds the front end.

## 3. Type identity across processes

### 3.1 The problem

`types.ID` is an index into an append-only per-program table. `table_init` produces a
deterministic builtin prefix (same compiler => same prefix), so IDs below that prefix
are process-stable. Every ID created while checking packages is not: it depends on what
else was checked before it, in what order.

Storing raw IDs in an interface and pasting them into another process's table would
alias unrelated types. The interface must store *portable references*.

### 3.2 Canonical type keys

Every type gets a canonical key, computed recursively and memoized per ID:

```
named      n:<package-path>#<DeclName>          (anchor; includes instantiations)
pointer    p:<k(elem)>
multi      mp:<k(elem)>
slice      sl:<k(elem)>
dynamic    dy:<k(elem)>                         (+ fixed-cap: dy:<cap>:<k(elem)>)
array      ar:<len>:<k(elem)>                   (+ <sparse>/enum index: ars:...)
enum-array ae:<k(index-enum)>:<k(elem)>
map        mp2:<k(key)>:<k(value)>
bit-set    bs:<k(elem)>:<lo>:<hi>:<k(underlying)>
simd       si:<lanes>:<k(elem)>
matrix     mx:<rows>:<cols>:<row-major>:<k(elem)>
proc       pr:<k(p0),...>-><k(r0),...>:<variadic>:<contextless>:<va-elem>:<va-index>:<never>
struct     st:<field name>:<k(type)>@<offset>,... ;<size>/<align>
union      un:<k(v0),...>:<no-nil>:<shared-nil>
distinct   di:<k(base)>   (named distincts use their named key)
soa        soa:<kind>:<n>:<k(elem)>
```

Two properties make this terminate and stay unambiguous:

- **Named types are anchors.** Recursion stops at any type registered by a
  fully-qualified name, so `Node` containing `^Node` is `n:...#Node` -> struct fields
  reference `p:n:...#Node` and never unfold `Node` again.
- **Anonymous recursive types are inexpressible in Odin source** without a named
  declaration in the cycle, so every cycle contains an anchor.

The key is used for identity, not equality of spelling: two structurally identical
anonymous types produce the same key, which is exactly what the existing in-process
interning maps already enforce (`pointer_ids`, `array_ids`, `slice_ids`, ...).

### 3.2.1 Names are program-local

The flattened program renames `foo.Bar` to `__pkgN$Bar`, where N is import discovery
order. Interfaces must store the *original* package path and declaration name; the
importer maps them to whatever `__pkgM$` prefix the current program assigned. Likewise
the interface's own internal name strings are stored unmangled and re-mangled (or kept
verbatim with an alias) on import. Prototype v0 sidesteps this by importing into a table
built by the same process's `table_init` and requiring the target to be a prefix, but
the format must not depend on `__pkgN$` staying stable.

### 3.3 Import algorithm (target design)

For an interface of P loaded into a table that already contains other packages:

1. **Read nodes** into a staging array. Node references are interface-local indices;
   scalar values and names are copied.
2. **Anchor pass.** For each named node, look up the fully-qualified name in the local
   `named_ids`/`aliases` (after mapping P's package path to the local prefix). If found,
   `remap[node] = local_id` and the node's payload is skipped (it must match; verify in
   debug builds). Named nodes are ordered by dependency (a struct field may name a type
   declared later, so this is a worklist, not a single pass).
3. **Materialize pass.** For each remaining node in dependency order, compute its
   canonical key from already-remapped children and look it up in the matching interning
   map. Hit: `remap[node] = existing`. Miss: call the same `add_*` constructor the
   checker uses, so the local interning maps stay authoritative, then record the new ID.
4. **Patch pass.** Aggregate placeholders are created early and patched late (the
   checker already does this: `add_struct_placeholder` then fill `Struct_Data`). After
   all nodes are materialized, rewrite every stored ID in field/variant/param lists
   through `remap`.
5. **Register maps.** Merge alias/name maps, constant maps, and enum member values.
6. **Verify.** Re-export the imported state and compare it with the input bytes
   (canonical format); mismatch means a bad interface, not a bad check.

This is what makes two packages that both import `foo` converge on the same local ID for
`foo.Bar`, which is the whole point.

### 3.4 What S0/S1 prove

S0 implements steps 1-5 in the degenerate case: the target table must already be a
prefix of the exported state (a fresh `table_init` table is the builtin prefix), so the
remap is the identity and no canonical-key pass is needed. It proves the format carries
every piece of table state faithfully and that IDs, interning maps and names come back
identical.

S1 implements the merge: the builtin prefix maps to identity, named nodes are reused by
name, composite nodes are looked up in the target's interning maps with already-resolved
child IDs (the in-process form of the canonical key), and aggregates are materialized as
placeholders and patched afterwards. Nodes resolve through a memoized recursive
worklist, so references are relocated from interface IDs to target IDs. This is
verified by importing A, then A+B into a table that already contains an unrelated
package, and asserting one shared ID for A's struct, semantic equality with an in-order
build, and idempotence.

Known S1 limits: generated names (`anon_struct_N`, `map_entry`) are only stable while
the table layout is; shape keys currently embed local type IDs, so cross-process
identity for anonymous aggregates needs canonical shape strings (S2). Self-referential
procedure types are rejected.

S2 adds the canonical key function (`type_key`) and the key-based package interface
format. A record is a recipe (properties + kind payload) whose references are builtin IDs
or canonical keys; import replays the checker's constructors, so the target table's
interning decides identity. Package origin is inferred from `__pkgN$` names plus the
reference graph (`origin_map`). Validated by capturing a real stdlib package
(`core:encoding/hex`) from a whole-program check, importing it into a fresh table, and
comparing every type of the package up to ID relocation (`type_equal_by_key`), plus
idempotence. The checker does not consume interfaces yet (S3).

## 4. Format

Versioned and flag-gated like Go's pkgbits (`internal/pkgbits/version.go`, `doc.go`):

```
header   magic[8] "ODINXD01"
         u16 format_version
         u16 flags                     // feature flags for core-payload fields
core     infos                         u32 count + rows
         structs / proc_types / unions u32 count + rows
         proc_infos                    u32 count + ids
         maps                          u32 count + sorted entries, one group per map
         enum member values            u32 count + (string,u64), keys copied into arena
         anon enum members             u32 count + (id, members)
         missing_member_positions      u32 count + ints
sections repeated (u16 id, u32 byte length, payload) until EOF
```

Rules:

- **Little-endian, fixed-width** in v0 (`u8/u16/u32/u64`, `bool` = 0/1, ID = u32,
  string = u32 length + bytes). v1 should move to uvarint/zigzag for IDs and counts.
- **Deterministic:** every map is sorted (numeric for ID keys, lexicographic for string
  keys) before writing. No pointers, addresses, mtimes or iteration order leak into the
  bytes. This makes the output usable as a content key and lets tests assert byte
  equality.
- **Flags gate fields, sections gate additions.** An unknown flag bit is rejected
  (`Unsupported_Flags`); an unknown trailing section is skipped. Bump the version for
  incompatible layout changes, add a flag/section for compatible ones.
- **Self-describing counts are bound-checked** against the remaining input before any
  allocation (`er_count`), so a corrupt file cannot request a huge allocation.
- **Future:** a string table (dedup of the many repeated type names), element offsets
  for lazy random access (the Go reader instantiates objects on demand and mmaps the
  file), and a checksum section. v0 reads linearly and does not mmap.

Format inventory in v0: `Info` (all 25 semantic fields), `Struct_Data`/`Field`,
`Proc_Data`, `Union_Data`, `proc_infos`, and the 19 persistent maps. Not serialized:

- `generic_structs`/`generic_unions` (AST-backed; `export_table` returns
  `Unsupported_State` when present) - they belong to the AST part of the interface;
- substitution stacks and their indexes (per-check state, empty at rest);
- `generic_insts`/`generic_union_insts`/`generic_struct_lookup` (per-session caches);
- `anon_struct_ids`/`anon_union_ids`/`anon_enum_ids` (keyed by AST pointer; the
  string-keyed `anon_struct_shapes` map *is* serialized, as it is the stable identity);
- `enum_key_arena` (rebuilt from the member-value keys on import).

## 5. Cache keying

Per-package action ID, in the spirit of Go's `buildActionID`:

```
interface_key(P) = H(
    compiler_fingerprint,          // includes format version
    package_path,                  // resolved absolute directory/file
    for each file of P in deterministic order:
        file_path, included_flag, content_bytes
    for each direct import Q: interface_key(Q)   // transitive by composition
    check-affecting flags (target OS/arch, defines, test mode)
)
```

Notes:

- This is the same information `packages.load_program` already accumulates into
  `ctx.fingerprint` (path + included flag + contents, `packages.odin:1413-1419`), but
  scoped per package instead of whole-program, and composed with dependency keys
  instead of the main file text.
- The compiler fingerprint today is stat-based (`size, mtime, inode` of
  `/proc/self/exe`, `cache.odin:156-174`). That is cheap but can miss a rebuilt binary
  with identical stats; a content hash (or embedded build ID) is the robust version.
  It is a global invalidation knob, so over-invalidating is safe.
- Storage is content-addressed: `key -> blob` under `ODINC_CACHE_DIR`, with a manifest
  of stat metadata per key (same trick as `cache.odin:266-350`) so a warm lookup costs
  one stat per file, not a re-hash.
- Unlike the whole-program `context_key`, the package key does **not** include the main
  file path or main text: stdlib interfaces are shared by every program.

## 6. Invalidation

| Change | Effect |
| --- | --- |
| Compiler rebuilt/changed | compiler fingerprint changes -> every interface key changes |
| File of P edited/added/removed | P's key changes; every dependent's key changes transitively (imported key is an input) |
| `when`/build-tag/platform change | per-file `included` flags and platform flags are in the key |
| `ODIN_ROOT`/collection roots change | resolved package paths change -> different keys |
| Dependency interface changes | propagated by key composition, no global flush |
| Corrupt/partial blob | magic/version/flags/length checks reject it; fall back to source check |
| Stale manifest entry | stat validation fails; blob is ignored (and may be trimmed by mtime like the existing cache) |

No manual invalidation and no version-wide flushes beyond the compiler fingerprint.

## 7. How sema consumes it (skip-check path)

Pragmatic staged path, keeping the flattened AST:

1. `packages.load_program` resolves imports as today, but for each package with a valid
   interface it records `(package index -> interface blob)` instead of parsing/merging
   that package's files. (Parsing is lazy already: files are queued and parsed by the
   pool; an interface hit removes jobs from the pool.)
2. In `check_impl`, after `types.table_init`, import interfaces in dependency order.
   This populates the type table, names, const values, globals and proc signatures
   exactly as if the declarations had been checked.
3. Declaration-collection loops skip declarations whose owning package has an
   imported interface. The loops are already per-decl; the new part is a package-origin
   marker on each decl (the loader knows which package each AST file came from).
4. Reachability seeds stay the same (`main`, `@(init)`, `@(fini)`, default context).
   Calls into an interfaced package resolve against imported signatures and never
   enqueue bodies. Generic calls still instantiate from the template AST, which means
   either keeping P's parsed AST available for templates or serializing the template
   AST into the interface.
5. On any inconsistency (missing name, type mismatch, version/flag mismatch), abandon
   the interface for that package and run the normal check path. Correctness never
   depends on the cache being right; only speed does.

The end state (Go-style) removes flattening for interfaced packages entirely: sema
checks the main package against interface-provided scopes. That is a much larger change
and is not required for the first wins.

For `build`, interfaces speed the front end; code emission for imported procs still
needs bodies or a package-level object cache. The incremental daemon's per-proc
emission replay is the natural partner.

## 8. Correctness strategy

- **Differential gate.** For every package, run the normal check and the
  interface-driven check in separate processes; compare diagnostics exactly and compare a
  canonical summary of the checked program (type-table export plus per-proc checked
  statement counts/names). Any divergence fails the gate.
- **Producer only from success.** An interface is written only from a check with zero
  diagnostics, into a temp file renamed atomically.
- **Self-validation.** Re-export imported state and compare bytes (already done in the
  S0 sema test). In debug builds, verify reused named types structurally.
- **Corpus.** The official Odin test sources and the stdlib differential suites already
  exercised by the project; they cover the weird corners (when, private, generics,
  foreign).

## 9. Risks

| Risk | Why it bites | Mitigation |
| --- | --- | --- |
| Semantic drift | when-conditions, file-scoped imports, private decls reachable from templates, proc groups, init order | include everything; differential gate; conservative fallback |
| Type identity bugs | duplicate types, wrong dedup, named vs anonymous mismatch | canonical-key audit; idempotence `export(import(export)) == export`; merge tests with two packages; compare IDs |
| Generics need AST bodies | specialization re-checks templates | carry template AST (serialized or cached parse) before claiming generic packages are cached |
| Diagnostics/positions | interface-only import has no source positions | keep positions AST-relative and only use them when the AST is cached, or map through a position table |
| Memory ownership | imported strings must outlive the input buffer | copy on import (S0 test overwrites the buffer to prove it) |
| Cache poisoning | a bad interface silently changes semantics | content-addressed key + checksum + self-validation + fallback |
| Complexity creep in sema | many skip points across a 29k-line checker | flag-gated, staged, default path untouched until differential green |
| ODINC_NO_CACHE in the suite | tests get no benefit | read-only interface store or prebuilt interfaces for the harness |
| Side-table coupling | `struct_index`/`proc_index`/`union_index` must line up | import materializes side tables exactly (S0 does) |

## 10. Slice plan

| Slice | Scope | Acceptance |
| --- | --- | --- |
| **S0 (done)** | design + type-table serializer/deserializer + unit tests + real-check round trip | round trip into a fresh table preserves IDs/properties; corruption rejected; suite green |
| **S1 (done)** | merge-capable importer: canonical keys, relocation, named-type reuse, patch pass | import A then B where B references A's type: one shared ID, idempotent, no prefix requirement |
| **S2 (done)** | canonical type keys, package-origin inference, key-based package interface format, real stdlib capture | interface of one stdlib package imports into a fresh table and every type matches up to ID relocation; idempotent |
| **S3 (partial)** | sema skip path for prechecked package interfaces behind an off-by-default parameter; differential harness | differential green on one stdlib package; proc/const/global payload and driver/cache integration remain |
| **S4 (partial)** | driver-level keyed interface store (`ODINC_CACHE=all`), per-package content fingerprints and dependency-composed keys, all-or-nothing import | store populated and reused; bst check measured; declaration payload (procs/globals/consts) still missing, so no latency win yet |
| S4 | generics: template AST retention, specialization warm start, hash-keyed instantiation cache | generic-heavy programs match |
| S5 | driver integration: per-package keys, manifest validation, daemon reuse, emission cache | warm build latency win, invalidation tests |

## 11. Prototype scope achieved (S0, S1, S2)

Delivered:

- `src/types/export.odin`
  - `export_table(t: ^Table) -> ([]u8, Export_Error)`
  - `import_table(t: ^Table, data: []u8) -> Export_Error`
  - `table_semantically_equal(a, b: ^Table) -> bool`
  - `Export_Error` enum with explicit failure classes; `EXPORT_FORMAT_VERSION`,
    `EXPORT_MAGIC`, flag/section constants.
  - Serializes every persistent part of the table listed in section 4; deterministic
    (sorted maps); bound-checked reads; unknown trailing sections skipped; imported
    strings copied; enum-key arena rebuilt.
  - Import contract: the target must contain the builtin prefix; everything beyond it
    is merged by identity. A fresh `table_init` table satisfies it, importing twice is
    idempotent, and a target whose builtin prefix is corrupted is rejected with
    `Prefix_Mismatch`.
- `src/types/import.odin`: the merge importer. Staged reads, a memoized recursive
  resolve worklist, identity for the builtin prefix, named-type reuse with a
  compatibility check, interning-map lookups for composites, proc-signature dedup, and
  an aggregate patch pass. Map state that the merge rebuilds by construction is not
  merged; names, aliases, constants and enum members are merged with relocated IDs.
- `src/types/export_test.odin` (9 tests, wired into `tests/run.sh`):
  corpus round trip over every composite kind and map, ID/interning spot checks,
  determinism, ownership (overwrite the input buffer after import), idempotence,
  corruption/truncation/version/flag rejection, unknown-section skipping, generic
  template rejection, prefix mismatch, and the S1 merge test (import A, then A+B into a
  target holding an unrelated package: one shared ID for A's struct, semantic equality
  with an in-order build, idempotence).
- `src/types/key.odin`: canonical type keys (`type_key`, `build_key_index`), package
  origin inference (`origin_of`, `origin_map`, `package_index_of_name`) and
  `type_equal_by_key` differential comparison up to ID relocation. Generated names are
  never keys: nominal types key by their stable name, everything else structurally.
- `src/types/package_interface.odin`: the key-based interface format.
  `interface_export(t, keep)` writes self-contained records for the selected nodes plus
  the package name/constant tables; `interface_import(t, data)` materializes them
  through the checker's constructors (reusing what already exists by key);
  `package_interface_nodes(t, pkg, include_dependencies)` selects a flattened package.
- `src/types/interface_test.odin` (2 tests): a B-only interface referencing A's named
  struct resolves to A's existing type after A was imported, is idempotent, and fails
  with `Missing_Key` without A; truncation and bad magic are rejected.
- `src/sema/stdlib_interface_test.odin`: captures `core:encoding/hex` out of a real
  whole-program check (official Odin tree via `ODIN_ROOT`, skipped otherwise), imports
  its interface into a fresh table and validates every type of that package up to ID
  relocation, then re-imports it idempotently.
- `src/sema/export_roundtrip_test.odin`: checks a real program (structs, union, enum,
  distinct, bit set, proc type, map, enum-indexed array, dynamic array, matrix, SIMD,
  SOA, double pointer, generic instantiation), exports its type table, imports into a
  fresh table and asserts semantic equality, identical ID count, byte-identical
  re-export, and identical interning results. The checked table is 93 infos, 5 structs,
  1 proc type, 1 union -> **14,083 bytes** of export data.

Evidence: `odin test src/types` 15/15; `odin test src/sema` passes the new tests. Full
`./tests/run.sh`: 474/475 e2e (the bst 150 ms gate is load-flaky; it measured
164-191 ms on both my worktree and a pristine main worktree in the same loaded window),
and the one failing sema unit test (`test_check_variadic_errors`) also fails identically
on pristine main in this environment, so neither is a regression from this change.

Limitations: the interface carries type records plus name/constant maps, not
declarations, generic templates, globals or procedure bodies; generic struct/union
templates are AST-backed and not included (instantiations are ordinary records);
`anon_struct_shapes` is not carried (its key embeds local type IDs); self-referential
procedure types are rejected; constants are not yet filtered per package; the checker
does not consume interfaces yet; no cache integration.

## 12. S3 delivered and recommended next slice

**S3 (done in part).** `sema.check` takes an optional `^Package_Interfaces`
(`map[flattened package index][]u8`), nil by default:

- interfaces are imported right after `types.table_init`, in sorted package order, so
  the table has them before any declaration is collected;
- struct/union placeholders and the enum/distinct/proc-type/bit-set/SIMD passes skip a
  declaration when its type already exists (generic declarations are always kept, as
  their templates are AST-backed);
- enum member info comes from the interface's enum payload (`Interface_Enum`);
- any failed import leaves partial but valid types behind and simply skips less;
  correctness never depends on the interface.

Differential evidence is `tools/export_diff` (run by `tests/run.sh` when `ODIN_ROOT`
is set): it checks a program importing `core:encoding/hex` twice, once normally and
once with hex's interface preloaded, and validates every reference type against the
interface program up to ID relocation. Result: 536/536 types equal, 10/10 runs stable,
27,647 interface bytes. The tool runs as a normal process with the driver's arena
allocator because checking stdlib in the unit-test environment hits a pre-existing
allocator/ownership bug that is unrelated to export data.

Remaining for the full S3 acceptance:

1. Declaration payload for procedures, globals and value constants, so their
   signatures/initializers can be skipped too (the enum payload exists already).
2. Per-package filtering of the name/constant maps (currently names are filtered by
   `keep`, constants are not).
3. Driver integration: store interfaces under package content keys
   (`compiler fingerprint + package content hash + imported interface ids`), load them
   in `load_program`, and replace the all-or-nothing validation stamp.
4. Measure the latency win on bst and core:slice once the driver uses it.

## 13. S4 delivered

- `packages.Loaded.packages`: per-package resolved path, content fingerprint (path +
  included flag + bytes, the same data the whole-program fingerprint hashes) and direct
  import indices, in discovery order.
- `src/driver/interface_cache.odin`: `interface_keys` composes each package key as
  `H(compiler fingerprint, package content fingerprint, interface keys of direct
  imports)` in dependency order; `interface_load` reads content-addressed blobs
  (`<cache>/iface/<key>.bin`, header binds magic+key+payload length); `interface_save`
  captures and stores a package interface after a successful check, only when absent.
  Selected by the `iface` ODINC_CACHE feature in cache-enabled builds (on by
  default for check since S11; off by default when this slice landed).
- `check_file` loads the interfaces into `sema.check` and saves them after a clean
  check. The import is all-or-nothing: every interface is first materialized into a
  scratch table, and the real table is only touched if all of them resolve, so a
  failed interface can never leave a partial type that name lookup mistakes for a
  complete declaration.
- `tests/run.sh` stores and reloads interfaces for a small stdlib import when
  `ODIN_ROOT` is set.

Measured on bst (median of interleaved runs, warm caches): baseline ~144 ms,
interface-enabled ~150 ms. No win yet - only type declarations are skipped and importing
the interfaces costs about what it saves. The store is the prerequisite for the
declaration payload, which is where the latency win lives.

S5 attempt note (negative result): storing dependency-only bodies (instead of each
package's reference closure) and importing in dependency order was tried and measured at
261-295 ms warm on bst versus ~150 ms for the closure form, so it was reverted. The
import cost is dominated by rebuilding a canonical-key index per imported package
(O(packages * table)), not by interface bytes; a shared key index across imports is the
prerequisite for that direction.

S6 attempt note (negative/inconclusive): a shared canonical-key index across all
interface imports (one `build_key_index` instead of one per package) was implemented and
measured on bst: baseline 370-458 ms vs interfaced 367-781 ms on a heavily loaded
machine (warm medians ~390 vs ~487 ms). No win, so it was reverted. With only type
declarations skipped, the saved index work is below the noise floor; the declaration
payload must land before another store-side measurement is meaningful.

Remaining for S5: declaration-level interface payload (procedure signatures, globals,
value constants), per-package filtering of constant maps, per-package (dependency-only,
not closure) interface bodies to cut the 26-package bst interface from ~6.9 MB, canonical
shape keys for `anon_struct_shapes`, and a core:slice latency measurement before the
validation stamp is retired.

## 14. S5 delivered: declaration payload

The interface now carries the declaration-level payload, so a cached package
skips real sema work instead of only recreating types.

Format (INTERFACE_FORMAT_VERSION 4, trailing section `IFACE_SECTION_DECLS`):

- one record per top-level procedure of the package: name, flags (foreign,
  variadic, context/context-local, never, optional-ok, stub, builtin wrapper,
  init/fini, asm, no-bounds-check), deferred kind/name, foreign link name,
  return type, parameter count, body local base, and the local/return lists
  (names, types via canonical-key refs, any-int flags);
- one record per global whose initializer has no runtime init descriptors:
  type, scalar/string/aggregate payload, zero-initialized and const/thread-local/
  foreign flags, and the constant value the normal pass recorded (so constant
  folding of other declarations sees the same `global_consts` entry);
- one record per resolved value constant (`Const_Value`: type, 128-bit integer,
  bool/float/imaginary payload, string and aggregate bytes);
- `anon_struct_shapes` entries (their key is now canonical: field types are
  canonical keys instead of local IDs) and the `const_array_lens` /
  `global_array_lens` maps, filtered to the package.

Unsupported declarations are simply omitted (asm procs with register maps,
globals with runtime init descriptors, constants that are type aliases):
the normal AST path re-checks them. Type references of the payload are added
as roots of the type selection (`package_interface_close_over`), so a
parameter type that no kept named type references is still in the blob.

Driver: `interface_save` captures the payload into the same content-addressed
blob. `check_file` passes the blobs to `sema.check`, which imports them before
any declaration pass.

Import and all-or-nothing: the probe table was removed. It cost a second full
import (about half the total interface overhead) to guarantee that a failure
never leaves partial types. Instead the import runs directly on the real table
(the only state that exists at that point) and, on any failure, the table is
destroyed and re-initialized, the imported declarations/enums/index are
dropped, and the check continues on the normal path. Same guarantee, one pass.

### 14.1 Negative and positive sub-results

- **Self-referential types rejected the whole import (fixed).** Every
  interface was discarded because `core:runtime`'s `Type_Info` graph contains
  pointer->struct cycles: the key importer resolved struct fields inline, so a
  pointer re-entered while still being materialized was reported as a cycle.
  The fix is the patch pass the S1 design already described: struct/union
  placeholders are created first, their fields/variants are filled afterwards
  (`patch_pending_aggregates`). This is why the earlier S4/S6 measurements saw
  no win: no interface was ever applied.
- **`array_len_consts` import is negative (dropped).** Inserting the whole
  program's entries (48,347 across 26 packages) into the table costs ~20 ms,
  while recomputing them from the retained AST (`eval_array_len_consts`) costs
  ~5 ms. The map is no longer carried; `string_consts` (89 entries) and
  `enum_member_values` (0; enums travel in the enum payload) stay.
- **The canonical key must prefer the declared name over aliases.** After
  per-package name filtering, a type whose lexicographically smallest alias
  came from another package keyed as that alias; materializing it registered
  the wrong name and the declaring package's AST lookup missed, creating a
  duplicate named type. `memo_nominal` now uses `named_ids` first and aliases
  only as a fallback.
- **Per-package filtering** of aliases/named ids and constant maps drops
  entries whose `__pkgN$` prefix belongs to another package (entries without a
  prefix stay).

### 14.2 Measured cost/benefit

bst check, best of 6 interleaved runs per phase, load average ~5.2 (the
machine is shared; absolute numbers are inflated by load, deltas are per-phase
minimums):

| phase | baseline ms | interface ms |
| --- | ---: | ---: |
| interface import (probe+real before this work) | - | 61 (27 probe + 34 import) |
| interface import (after patch pass + shared index) | - | 41 |
| interface import (final: no probe, no array_len map) | - | 20.6 |
| sema layout | 14.0 | 1.9 |
| sema const_eval | 11.5 | 6.4 |
| sema globals | 5.3 | 0.5 |
| sema decls | 7.5 | 2.9 |
| sema signatures | 3.5 | 2.0 |
| sema array_lengths + array_lens | 8.1 | 6.5 |
| sema enums | 1.5 | 0.9 |
| sema proc_prep | 1.8 | 1.3 |
| sema placeholders | 0.6 | 0.2 |
| **total** | **165.7** | **156.4** |

Net: about 9 ms (5-6%) on bst at that load, from ~30 ms of sema work saved
minus ~21 ms of interface import (2.2 ms of blob loading is on top and included
in the total). On a loaded machine the import and the saved work scale
together, so the ratio is the stable number: the import costs about two
thirds of what it saves. Further wins need the import itself to get cheaper or
the payload to cover more phases (array-length consts recompute, templates,
`ast_reach`), and the big one - removing parse/discover work for interfaced
packages - which is outside this slice.

Differential: `tools/export_diff` now captures the declaration payload and
compares, up to ID relocation, every type, procedure signature, global,
captured constant value, folded array length, enum member value and anonymous
struct shape of `core:encoding/hex` (538 types, 2 procs, 2 globals, 2 consts,
5 map entries) and `core:fmt` (1732 types, 80 procs, 5 globals, 8 consts,
14 map entries; 83,042 interface bytes) between a normal check and a check
with that package's interface preloaded.

Remaining: template AST retention/specialization, dependence-only (not
closure) interface bodies, an emission/package object cache so `build` can
benefit, and retiring the validation stamp for `check` once the payload covers
the remaining phases.

## 15. S6: skipping read/scan/parse for interface-covered packages

The store used to save only sema work: `load_program` read, scanned and parsed
every package file before the driver could consult an interface. This slice
moves the decision into discovery.

### 15.1 What was built

- **Per-package manifest** (`src/driver/interface_cache.odin`). Beside each
  content-addressed blob, one file per resolved package path holds: compiler
  fingerprint, flattened package index, package path/name, content
  fingerprint, `needs_runtime`, direct imports (alias + resolved path/dir, in
  discovery order), the full symbol table (original/scoped key -> flattened
  name) and the candidate `.odin` file list with `statx` metadata. Validation
  is the whole-program cache's trust model: magic/version/index/compiler
  check, exact file-list match, one `statx` per file compared on
  size/mtime/ctime/inode. A changed, added or removed file invalidates the
  entry; nothing is re-hashed.
- **Discovery/parse split** (`src/packages/packages.odin`). `discover_import`
  now resolves the package and hands it to `discover_resolved_target`, which
  asks an optional `Package_Pruner` before preparing files. On a manifest hit
  the package is registered with the stored fingerprint, symbol table and
  direct imports (recursively discovered in the stored order, which
  reproduces the same flattened indices); its files are never opened. The
  parse pool simply gets no jobs for it.
- **Checker synthesis** (`src/sema/interface_decls.odin`). For a package
  without AST, `synthesize_interface_ast` appends declaration shells (procs
  with parameter counts and flags, globals, constants, alias names) so the
  existing interface skip paths consume them exactly like parsed
  declarations. Checked signatures, types and values still come from the
  interface payload.
- **Skippability gate.** `interface_skippable_packages` only allows a
  package whose checker state is fully reconstructible: no generic
  templates, no proc groups, no default parameter expressions, no asm
  register maps, every global and constant covered (aliases via the alias
  map), no generic struct/union/SIMD `when` declarations.
  `checked.Program.iface_skippable` carries the result; the driver writes a
  manifest only for those packages.
- **Retry fallback** (`src/driver/driver.odin`). `check_file` now makes one
  optimistic attempt and, when a pruned package's blob is missing or the
  check fails/abandons an interface, re-parses the main file and runs a
  second attempt with all packages parsed. Correctness never depends on the
  manifest. The validation stamp is keyed on per-package identity instead of
  the raw import fingerprint so pruned and parsed runs share it.

### 15.2 Measured result

bst check (`ODINC_CACHE=all`), 8 interleaved rounds on a machine at
load average ~10-30, best/median of total ms:

| configuration | best | median |
| --- | ---: | ---: |
| store off | 191.8 | 208.8 |
| store on, pruning | 199.8 | 231.4 |
| store on, no manifests | 190.8 | 225.2 |

The prune is not a measurable win on bst: only `core:sys/valgrind` and
`core:c` satisfy the skippability gate (about 126 KB of source), which is
roughly 1 ms of parse work, while the interface import itself costs 20-40 ms.
The earlier documented 5-6% sema win is also inside this machine's noise.
There is no regression (the default path is unchanged and the store stays off
by default), but the parse-skip payoff requires covering more packages.

Why coverage is low: on bst's 26 imported packages, ~20 have generic procs,
~20 have default parameters and ~14 have proc groups, and the interface
carries only the reachable specializations, not generic templates. A package
with any generic template is conservatively excluded.

### 15.3 Evidence

- `tools/export_diff` differential: OK for `core:encoding/hex` (538 types, 2
  procs, 2 globals, 2 consts) and `core:fmt` (1732 types, 80 procs, 5 globals,
  8 consts) - unchanged by this slice.
- Checked-program dump (`ODINC_DEBUG_DUMP_PROGRAM`) comparison on bst: pruning vs
  no pruning is byte-identical (2803 canonical type/proc/global lines each).
- Retry: deleting a pruned package's blob, or editing main to call a
  previously unreachable procedure of an unchanged package, re-runs the check
  with full parsing and succeeds.
- Invalidation: adding a file to a pruned package makes the manifest reject
  and the file is parsed (its syntax error is reported).
- Full suite: unit tests as before (the known `test_check_variadic_errors`
  failure), e2e 510/511 with only the load-flaky bst 150 ms gate failing.

### 15.4 Remaining work

1. **Generic templates** are the blocker. The interface needs either
   serialized template AST (or retained source for lazy re-parse) or a
   portable hash-keyed instantiation cache (template identity + bounds as
   canonical type keys), so the same-program case resolves existing
   specializations without the template.
2. **Default parameter expressions**: carry their evaluated constant value
   (or AST text) and teach the call site to use it instead of `check_expr`.
3. **Proc groups**: a group payload (name, member names) plus group shells.
4. **Per-package retry** instead of the all-or-nothing second attempt, so one
   insufficient package does not throw away every other package's skip.
5. **Per-file pruning**: a package could parse only the files containing
   unsupported declarations; the interface already tolerates parsed and
   skipped declarations side by side.
6. Manifest pruning/trimming and a compiler-fingerprint sweep, like the
   whole-program cache.

## 16. S7: portable instantiation cache (generic templates)

Generic templates were the first blocker for package skipping: the interface
carried reachable specializations as ordinary proc records (`X$0`) but no
template, so an importer had no way to turn a call to `X` into `X$0`. This
slice gives specializations a portable identity, stores them as such, and lets
a pruned package resolve calls to them.

### 16.1 Canonical instantiation key

`types.instantiation_key` (`src/types/key.odin`, format marker `i1`) encodes:

```
i1|s<len>:<template name>|o<decl ordinal>
  |b<count>| {x | t<len>:<canonical type key of the bound>}
  |n<count>| {<len>:<int bound name>=<i64>}
  |z<count>| {<len>:<string bound name>=<len>:<value>}
```

- **Template identity** is the flattened declaration name (`__pkgN$Name`,
  which already carries the package) plus the ordinal of the declaration among
  same-named templates (overloads). The flattened name is index-bound, like
  every other name in the interface, and the store's key/manifest validation
  pins the same package indices.
- **Type bounds** are canonical type keys (the same function the type payload
  uses), so a specialization has the same identity in two processes with
  different table layouts. `x` marks a parameter bound by an int/string value
  instead of a type.
- **Int/string bounds** are sorted by name, so inference order does not leak
  into the identity.
- A bound whose key is not portable (a cycle with no nominal anchor, or an
  unknown kind) makes `type_key_ok` fail; the specialization is *not* stored
  and its package is marked not covered, so the package keeps its AST.

### 16.2 Interface payload

`Interface_Decls.insts` (`src/types/interface_decls.odin`, trailing part of
`IFACE_SECTION_DECLS`, `INTERFACE_FORMAT_VERSION` 5) holds one record per
specialization:

```
Interface_Inst { key: string, template: string, signature: Interface_Proc }
```

`signature` is the same proc record the declaration payload already writes for
top-level procedures (locals, returns, variadic, context, flags), so a stored
specialization is a complete callable signature. `template` is the template's
flattened name; `key` is the canonical key above. The record's type references
join `interface_decls_type_roots`, so the type payload is closed over them.

Capture (`sema.interface_capture_instantiations`, enabled only when the
interface cache is in play) walks the checker's `instantiations`, computes each
key and records `proc index -> (key, template)` on `checked.Program`
(`inst_keys`, `inst_templates`, `inst_covered`).

### 16.2.1 Cycles and invalid bounds

The key builder never recurses without an anchor: `type_key` stops at nominal
types and reports `#cycle` (plus the non-portable flag) for a malformed cycle.
Such a bound, an out-of-range bound ID, or an instantiation whose checked proc
is gone simply skips the record and marks the template's package uncovered.
Skipping is safe: the package is then not pruned, and a call into it is checked
from its AST.

### 16.3 Consuming a pruned package

When a package is served from its interface (no AST), its stored
specializations are attached to a synthetic procedure group named after the
template (`sema` import step). The existing overload resolution then matches a
call's checked argument types against the stored signatures. Rules:

- **Exact matches only.** A stored specialization may be selected only when
  every argument scores 0 (identical type, or a literal that adapts exactly).
  Implicit conversions are rejected because full inference would have chosen a
  different bound (e.g. a distinct type instead of its base) and the call
  would silently mean something else. Rejected matches leave the call
  unresolved, which fails the check, and the driver retries with every package
  parsed - the existing fallback, so correctness never depends on the cache.
- **Ambiguity is a miss.** Two specializations with the same parameter types
  tie; the retry checks from source instead of guessing.
- **Misses are misses.** A call with no matching specialization (new bounds,
  new arity, explicit type arguments) fails the pruned attempt and retries with
  source; nothing is silently mis-resolved.
- Imported specializations are never used as a fallback when an argument
  fails to check, and the first-member shortcut of a group skips them.

### 16.4 Skippability gate

`interface_skippable_packages` no longer rejects a package just for having
templates or polymorphic procs. It rejects it when `inst_covered[p]` is false:
some specialization of `p` could not be represented. Packages with templates
but no instantiation are allowed; a call with new bounds is handled by the
retry, not by a wrong answer.

### 16.5 Measured result

bst check, 10 interleaved rounds, whole-program cache warm in both
configurations, machine at load average ~8-10 on 8 cores (best/median ms):

| configuration | best | median |
| --- | ---: | ---: |
| store off | 164 | 172 |
| store on (pruning) | 163 | 170 |

No measurable win: on bst only `core:sys/valgrind` and `core:c` satisfy the
gate even with generics allowed. The remaining blockers are the other payload
gaps, not generics: missing constant/global records, default parameter
expressions, proc groups and generic structs. The feature is exercised by a
local generic package in `tests/run.sh` (second check prunes the package,
resolves both calls from stored specializations and does not retry).

### 16.6 Evidence

- `types` unit tests: canonical key determinism across table layouts,
  int/string bound order independence, distinct template/declaration/bound/
  value -> distinct keys, `INVALID` bound marker, and the declaration payload
  round trip now includes an instantiation record (18 tests).
- `tools/export_diff`: OK for `core:encoding/hex` and `core:fmt`; every stored
  specialization of `core:fmt` (6) is validated against the reference check
  (key exists, signature equal up to ID relocation), and coverage is asserted
  in the other direction (every reference specialization is stored).
- Checked-program dump on bst (`ODINC_DEBUG_DUMP_PROGRAM`, store on, pruning vs no
  pruning): 637 proc lines and 223 global lines identical; 1957 vs 1952 type
  lines - the 5 differences are anonymous enums created only while checking
  bodies of a pruned package in the AST run (they are not referenced by any
  declaration). Instantiation procs are printed by canonical key, so the
  global serial order does not leak into the comparison.
- Retry: a call with bounds that were never specialized (new argument types)
  fails the pruned attempt and succeeds on the retry with source.

### 16.7 Remaining work

1. The other payload gaps are now the limit: value constants and globals not
   captured, default parameter expressions, proc groups, generic struct/union
   templates. bst has at most one of these left per package, so no package
   beyond valgrind/c becomes prunable until they land.
2. Matching could use the canonical key directly if the call site could infer
   bounds without the template (e.g. by serializing a template signature
   pattern); today the key is storage identity and diagnostics, and matching is
   exact-signature over stored specializations.

## 17. S8: closing the remaining declaration gaps (constants, defaults, groups)

With generics representable, the next bst package still failed on other
declaration payload gaps. This slice closes the cheap ones in the order the
measurements suggested: constants, default arguments, procedure groups.

### 17.1 Constants

Two changes, no new payload:

- **When-guarded constants are captured from their active branch.**
  `interface_capture_const_values` now selects the active entry with the same
  `const_entry_active` the checker uses, first branch wins like `find_const`.
  The importing process has no AST to re-evaluate the condition, and the
  interface key already covers the platform/defines it depends on. The shell
  synthesized on import is a plain declaration, so the stored value applies.
- **Unresolved constants are tolerated, not rejected.** The checker's
  validation deliberately leaves procedure/builtin aliases, addresses, generic
  shims and group aliases unresolved (they are not values). An interface-only
  package has no AST expression for them, so the validation now skips a shell
  that is still `.Unresolved` (an *attempted* resolution that failed is still
  an error). The skippability gate uses the same criterion: a constant is
  covered when the payload has it, an alias has it, it is nested in a generic
  body, or its active entry is unresolved.

A use of such a constant from a parsed body fails to resolve and the driver
retries with source; nothing is silently substituted.

### 17.2 Default arguments

`Interface_Proc.defaults` (parallel to the parameter list) carries one record
per parameter:

- a constant `Interface_Const_Value`, replayed as a checked literal by
  `checked_expr_from_const_value` (integers, enums, exact builtin
  bool/float/string);
- a nil literal (typed by the parameter);
- `#caller_location` (filled from the call site exactly like the AST path);
- a `context.<field chain>` path, replayed as a field access over the caller's
  context local.

`proc_has_default` is the single "can this argument be omitted" predicate, used
by overload scoring, required-count computation and the call argument mapping.
A default that is none of the forms above (e.g. a reference to another
parameter) marks the package not covered, so it keeps its source.

### 17.3 Procedure groups

`Interface_Group` carries a group's name, wrapper flag and member list. A
member is either a plain procedure name or a template name:

- a plain member resolves with `find_proc`;
- a template member is re-linked with `find_generic_template` when this run has
  the template, otherwise the specializations stored for that template are
  attached as plain members and the group becomes *strict* (every argument
  must match exactly, because a coercion could otherwise pick a different
  overload than inference would).

A group with no resolvable member, or a missing plain member, makes the
interface incomplete and the driver retries. Groups are rebuilt before
`group_by_name` is populated, so the call path sees them like AST groups.

### 17.4 Result

bst, one check per process, warm whole-program cache, store on:

| package payload state | packages skippable |
| --- | ---: |
| before this slice (generics only) | 2 |
| + constants | 3 |
| + defaults | 12 |
| + groups | 16 |

The remaining 12 rejected packages need runtime-initialized globals (6),
defaults that are not replayable (4), or generic struct/union templates (4);
most overlap.

### 17.5 Latency

bst check, 16 interleaved rounds, warm cache, load average ~7 on 8 cores
(best/median of total ms):

| configuration | best | median |
| --- | ---: | ---: |
| store off (validation stamp only) | 182 | 216 |
| store on (16 packages pruned) | 141 | 178 |

18-22% off the best/median. A quieter run (load ~4, 14 rounds) of the same
configuration measured 150/158 vs 130/136 (14%), so the ratio is stable while
absolute numbers track machine load. The interface import (~30 ms) is now
smaller than the parse/discovery/sema work the pruned packages save.

### 17.6 Dump differential

`ODINC_DEBUG_DUMP_PROGRAM` with pruning vs no pruning, bst, warm cache: 223 global
lines identical; 2638 labels present in both dumps agree exactly (three
anonymous-enum keys differ only in how many duplicate entries the table
holds); the rest is presence only: 49 procs exist only in the pruned run
(interface declarations the warm AST run no longer reaches) and 40 procs plus
9 anonymous enum types exist only in the AST run (reached through a pruned
package's body graph, or created while checking skipped instantiation
bodies).

Exact set identity is not achievable while bodies are skipped: the interface
carries declarations, not the body-level reach closure, and an instantiation
body creates anonymous types that no stored declaration references. On a
controlled program whose whole import graph is covered by its interface
(one generic package), the dumps are byte-identical (80 lines).

### 17.7 Remaining

- **Runtime-initialized globals** (`G`): `Global_Init` descriptors reference
  globals by index and are consumed by the backend; carrying them needs
  name-based relocation and a defined initialization order (imported globals
  are appended in interface order, not declaration order). Not implemented.
- **Generic struct/union templates** (`s`): the type expression needs the
  template's poly names to map explicit type arguments to bounds; the
  instantiated records exist. Not implemented.
- Defaults that are not constants or context expressions.

## 18. S9: globals, generic template lookups and the last defaults

### 18.1 Runtime-initialized globals

`Interface_Global.inits` carries the backend-level runtime init descriptors
(`Global_Init`), with portable targets:

- globals and procedures are stored by flattened name, resolved to local
  indices after every declaration exists (a pending list patched at the end of
  the globals pass);
- string/cstring/slice-literal descriptors carry their bytes and length;
- a slice whose target is a compiler-created backing array carries that array
  inline (its data plus nested descriptors): the backing has no source
  declaration, and inlining avoids inventing a portable name for it. The
  importer recreates it exactly like the AST path (`__slice_data_<n>`) and
  recurses into nested descriptors.

Initialization order does not need to match the AST run: every descriptor
writes an address/header into its own global (proc address, `&global + offset`,
string data pointer), never reading another global's initialized value, and
all descriptors run before `main`. The imported globals are appended in
interface order, which is a different order from declaration order but
observably equivalent; the checked-program dump comparison confirms the set
of initialized globals is the same.

Globals whose initializer runs as *dynamic code* (maps, calls) are a different
mechanism (the `__odinc_global_init` wrapper built from checked statements).
They are now recorded on the program (`dyn_globals`) and make their package
non-skippable instead of being silently stored as zero-initialized - a latent
wrong-code hazard of the previous slice.

### 18.2 Generic struct/union templates

The template AST is still not carried. The interface carries:

- `Interface_Generic_Template {name, is_union, poly_names}`: the ordered
  polymorphic parameter names, which is all that is needed to map explicit
  type arguments to bounds;
- `Interface_Generic_Inst {key, template, id}`: every completed
  `generic_insts`/`generic_union_insts` entry, keyed by the same canonical
  instantiation key (type bounds + int bounds named by the poly parameter).

At a type-expression site `Foo(int, 3)` with no local template, the lookup
tries each argument as a type, then as a value (integer -> int bound, typeid ->
type bound), builds the key and returns the stored type. Defaults, string
bounds and partially applied arguments are misses (the normal path reports the
error and the driver retries with source).

Two identity fixes were needed once interfaces could be loaded for parsed
packages: `instantiate_generic_struct`/`_union` reuse an existing type with the
same instantiation name (the name encodes the bounds) instead of creating a
duplicate, and generic templates are only instantiated when the local template
exists.

### 18.3 Defaults

Two more replayable forms: `#caller_location` (filled from the call site) and
`context.<field chain>` (replayed as a field access over the caller's context
local). `{}` empty-set defaults replay as a zero literal when the parameter is
an integer, enum or bit set.

### 18.4 Coverage and latency

bst packages passing the gate: 2 (start of S8) -> 16 (S8) -> **22 of 30** after
S9. The remaining rejections: `core:runtime` (asm procedures with register
maps), one package with a non-replayable default, one with an unrepresentable
global descriptor, and one with both.

bst check, 16 interleaved rounds, warm cache, load average ~14 on 8 cores
(best/median of total ms):

| configuration | best | median |
| --- | ---: | ---: |
| store off (validation stamp only) | 186 | 203 |
| store on (22 packages pruned) | 122 | 128 |

About 37% off the median in this window; at a quieter load (~5) the same
configuration measured 182/216 vs 141/178 (18-22%). Absolute numbers track
machine load, the store-on side is less sensitive because it does less work,
and the ratio grows with the number of pruned packages (16 -> 22).

### 18.5 Evidence

- `tools/export_diff`: OK for hex and fmt (6 specializations validated).
- Unit tests: `src/types` 18/18, `src/sema` 36/36.
- Controlled program with a generic struct (`Box($T, $N)`), a generic union
  (`Maybe($T)`), a generic proc and a named struct: pruning vs no pruning
  dumps byte-identical (84 lines), single attempt.
- bst dump: 223 global lines identical; every shared label identical (only
  duplicate anonymous-enum counts differ); presence delta remains because
  instantiation bodies are skipped (see 17.6).
- Full suite: e2e green except the load-flaky bst timing gate; interface cache
  regression test passes with one attempt.

### 18.6 Remaining

1. Asm procedures with register maps (runtime).
2. Non-replayable defaults (a default that is a value of a proc or aggregate
   type, or references another parameter).
3. Global descriptors with a pointer into a backing array.
4. Generic conversions `Maybe(int)(x)` miss (the call path does not try the
   type-expression lookup for a callee); declaration forms work.
5. Enabling the store by default: the validation stamp would have to retire in
   favour of per-package interfaces for *all* packages, i.e. gaps 1-4 and the
   body-level reach closure (for dump identity) must close first. The
   recommendation is to keep the store opt-in until runtime's asm procs and the
   remaining default/global forms are representable.

## 19. S10: asm procedures, more defaults, and a serialization fix

### 19.1 Asm procedures

The interface already carries a procedure's asm body, register maps and
clobbers (main's asm frontend work), and the import path reconstructs them.
What still blocked `core:runtime` was policy, not payload:

- the capture loop skipped asm procedures with register maps;
- the gate rejected any package with asm maps;
- the gate rejected packages with `when`-guarded SIMD declarations (runtime has
  them). The active branch's type is in the interface and the interface key
  pins the platform, so the branch does not need to be re-selected.

All three are now allowed when the payload covers the declaration. With that,
`core:runtime` passes the gate and is served from its interface.

### 19.2 A duplicate global-inits record (serialization fix)

The merged tree wrote a global's runtime-init list twice while the reader read
it once. Every package whose globals had descriptors was misread afterwards
(observed as a bogus type reference in the shapes section of one package, which
abandoned the whole interface import). The writer is fixed; the payload layout
is unchanged (version 6 already covers it).

### 19.3 Defaults

- Bit-set literal defaults (`flags: Float_Flags = { .Plus }`) are folded member
  by member with the bit set's element enum as the expected type, then stored
  as one bit-set value.
- Template defaults no longer block a package: the stored specializations
  carry the evaluated defaults, and a call that misses retries.
- Defaults of procedures that were not materialized (unreachable) no longer
  block either; a call to one would make it reachable and retry.

### 19.4 Result

bst packages passing the gate: 22 (S9) -> **25 of 30**. The one remaining
rejected package has a global whose initializer runs as dynamic code in the
global-init wrapper (a map/call initializer); the wrapper is built from checked
AST statements and is not representable in the interface.

bst check, 16 interleaved rounds, warm cache, load average ~7.5 on 8 cores
(best/median of total ms):

| configuration | best | median |
| --- | ---: | ---: |
| store off (validation stamp only) | 189 | 237 |
| store on (25 packages pruned) | 98 | 148 |

About 37% off the median and 48% off the best; the same ratio held at 22
packages (~37% median) and at 16 packages (~18-22%), so the win grows with
coverage as expected.

### 19.5 Evidence

- Unit tests: `src/types` 18/18, `src/sema` 36/36.
- `tools/export_diff`: OK for hex and fmt (6 specializations validated).
- Controlled generic package (generic proc, generic struct, generic union):
  second check prunes, resolves and does not retry.
- bst dump, pruning vs no pruning: 223 global lines identical; all 2557
  shared labels identical (3 anonymous-enum keys differ only in duplicate
  count); the pruned program has every procedure of the AST run (482 extra
  interface materializations) and lacks 130 body-local types created inside
  skipped instantiation bodies.
- Full suite: e2e green except the load-flaky bst timing gate.

### 19.6 Recommendation on enabling by default

Keep `ODINC_CACHE` opt-in for now, but the win is real and large
(~37% median on bst check). Retiring the validation stamp needs:

1. the last dynamic-global package (or an accepted retry),
2. body-level reach closure in the interface if dump identity is required,
3. an emission/package object cache so `build` benefits too - pruning is
   wired into `check` only, and `build` still needs procedure bodies,
4. a corpus-wide differential (the suite runs with `ODINC_NO_CACHE=1`, so the
   interface path is exercised by one targeted test only).

The first two are small; the third is the real gate before making it default
for builds. For `check` alone, enabling by default after (1) and (4) is
reasonable.

## 20. S11: on by default for `check`

The interface cache is now the default for `odinc check` whenever the disk
cache is enabled: `ODINC_CACHE` unset means every feature on, `none` (or `0`)
disables them all, and a feature list such as `all,-iface` disables one.
`ODINC_NO_CACHE=1` still disables everything.
Builds are untouched: `compile_and_link` never consults the store (procedure
bodies are still required), so the default only changes the check pipeline.

### 20.1 Corpus-wide differential

Method: every official suite of the AGENTS.md passing list (53 directories)
is merged into one program with `tools/mk_official_test.py`, placed in a
mirrored tree so `#load` paths resolve, and checked in two configurations with
separate cache directories, each warmed twice:

- baseline: `ODINC_CACHE=all,-iface`;
- interface: `ODINC_CACHE` unset (the shipped default).

Compared: exit code, stdout, stderr (timings stripped) and the
`ODINC_DEBUG_DUMP_PROGRAM` dump (types by canonical key, signature locals, procs,
globals). Generated anonymous-type names are normalized before comparison
because two identical baseline runs differ in them.

Result: **53/53 suites agree**, 0 divergences. 40 suites retry once (the
generic-specialization matching gap: attempt 1 with interfaces misses a
specialization, the retry runs from source only), 13 do not. Four suites also
fail in both modes identically (os, math, odin, encoding/json - unsupported
features in the merged program, same diagnostics both ways).

### 20.2 Bugs the differential found (all fixed)

- `diag.destroy` freed the item array but left the header: the retry
  re-appended into the freed list and reported attempt-1 diagnostics against
  attempt-2. It now resets the list.
- The check retry still imported interfaces (only pruning was disabled), so a
  failed interface-assisted check could fail again with no diagnostic
  (encoding/asn1, nbio). `force_full` now disables the interface import too,
  and any failed check with interfaces in play retries once from source.
- Interface proc records stored body locals, not just signature locals.
- `context.<field>` default replay walked the opaque context handle instead of
  the runtime context struct; AST defaults were also preferred over interface
  defaults even when the AST exists. AST defaults now win, and the replay
  dereferences into the runtime context.
- Cross-check global state (`parent_statics_registry/list`, enum-info cache)
  survived into the retry and corrupted it; every full check now resets it.
- Named aliases of structural types (e.g. a local `V :: #simd[4]E`) were keyed
  nominally, so the same type could print/identify as `V$nested12` or as the
  structural SIMD depending on registration order. Only nominal kinds
  (distinct, enum, struct, union) keep their names as canonical keys now.

### 20.3 Latency

bst check, 16 interleaved rounds, warm cache, shared machine under load
(absolute numbers inflated, ratio stable):

| configuration | best ms | median ms |
| --- | ---: | ---: |
| `ODINC_CACHE=all,-iface` | 468.9 | 740.0 |
| default (interfaces on) | 213.4 | 380.2 |

~49% off the median, ~55% off the best in this window; the recorded quiet
measurements were 189/237 off vs 98/148 on (~37-48%).

### 20.4 Limits

Still open: generic calls with bounds the interface never specialized retry
once (correct, just slower), body-level reach closure is not in the interface
(dump presence deltas), and `build` does not benefit until an emission cache
lands. Every one of those degrades to a source check, never to a wrong result.

### 20.5 Re-validation after later sema/backend/parser work

Re-run on 2026-12-18 at main after the changes that landed since the flip
(exports, unions, bit sets, SSA, parser2, asm, CPU features), with the same
method as 20.1 and a fresh build of the compiler.

Result: **53/53 suites agree**, 0 divergences. 42 suites retry once (the
documented specialization-miss fallback), 11 do not, and only `odin` and `os`
fail in both modes identically (`math` and `encoding/json` now pass, they were
fail-equal at the time of the flip). The opt-out paths were checked on
`strings`, `encoding/cbor` and `slice`:

- `ODINC_CACHE=all,-iface` against a populated store equals the plain
  baseline (exit code, stdout, stderr, dump) and logs no `interface load`;
- `ODINC_NO_CACHE=1` against a populated store equals a fresh no-cache run,
  logs no `interface load`, and writes no interface file.

bst check, 20 interleaved rounds on this (loaded) machine: best 109.1 -> 73.4
ms, median 113.8 -> 75.3 ms off -> on, i.e. ~34% off the median and ~33% off
the best - the same range as the quiet measurements above.

## M8.199 (tentative) - generic specializations under their declared template name

Status: implemented. This removes the `unknown generic type 'Maybe'` reason
for the interface-pruned OLS build retry measured in `docs/emit_replay.md`
(M8.197).

### Root cause

`Maybe :: union($T: typeid) {T}` is a generic union template declared in
`base:runtime`, and it is a *predeclared* name: other packages write
`Maybe(bool)`, unqualified. The template itself was in runtime's payload
(`iface_generic_templates` resolves it by base name); what was missing were
its *specialization records*.

`instantiate_generic_struct`/`_union` find the template through the
`same_base_name` fallback but recorded the instantiation under the use-site
spelling:

```
Generic_Union_Instantiation{name = te.name, ...}   // "Maybe"
```

The interface identifies a specialization by its template's flattened name
(`types.instantiation_key`), and capture attributes it to a package with
`package_index_of_name(inst.name)`. `"Maybe"` has no `__pkgN$` prefix, so the
index was -1 and `interface_capture_generic_types` dropped every record.
runtime's payload therefore carried only the instantiations of runtime's own
`Maybe(...)` uses (`__pkg3$Maybe`, bound `int`, from `Type_Info`'s fields), and
a pruned importer could not resolve `Maybe(bool)`, `Maybe(Check_Request)`, ...
- after the stored-template lookup missed, the call fell into the struct
fallback and reported the unknown type.

The same naming split created duplicate types: `Maybe(int)` written in OLS
source was a distinct union type (`Maybe$int`) from runtime's
`__pkg3$Maybe$int`.

### Payload changes

- Instantiation records and generated instantiation type names use the
  template's declared name (`tmpl.name`) once it is resolved, never the
  spelling. This restores package attribution in capture, key equality with
  the importer's lookup (which uses the stored template name), dedup across
  spellings, and one type per (template, bounds).
- Alias targets are type-selection roots: `mem.Raw_Map :: runtime.Raw_Map` was
  dropped from `core:mem`'s payload because the name map only writes an alias
  entry whose target is kept.
- Default-parameter type inference for a field chain rooted at a pruned
  package's global consults the interface's global record
  (`Checker.iface_globals`): the globals pass that replays them runs after the
  signature pass.

The interface format is unchanged (no version bump): stored keys and type
names are already free-form strings, and the alias change only adds records to
the type selection.

### Evidence

OLS (`/var/tmp/ols_incr`), private cache, one-token edit in `main.odin` to miss
the whole-program cache while the package manifests stay valid:

- Before: the pruned attempt failed with 4 `unknown generic type 'Maybe'`
  diagnostics and was retried. After: no `Maybe` diagnostic; runtime's stored
  specialization set for `Maybe` grows from 1 key (`Maybe(int)`) to 17 keys,
  exactly the instantiations the full run creates.
- The retry count is unchanged (1): the remaining attempt reports 143
  diagnostics of other classes. The largest is generic *procedure* template
  members of a group that need a specialization the producing run never made
  (`mem.new(T, allocator)` inside OLS's `new_type$N`: 78 cascading undeclared
  identifiers plus 23 overload misses). Others: procedure alias constants
  (`filepath.ext :: os.ext`), builtin-wrapper group members
  (`non_zero_append_elems`), one anonymous enum member, and body-level name
  resolution in `core:odin/parser`. Closing those needs the generic procedure
  body (template AST retention), not more declaration payload.

Timings, 5 interleaved rounds per configuration, medians, one-token edit per
round, separate warm cache directories, machine held idle with flock:

| OLS build | median ms | min ms |
| --- | ---: | ---: |
| interfaces on (pruned attempt + retry) | 762.1 | 759.1 |
| interfaces off (`ODINC_CACHE=all,-iface`) | 768.1 | 766.1 |

No win yet: every round still retries once, and the pruned attempt costs
~390 ms (load 37 + interface load 43 + sema 312), thrown away by the retry. A
build whose pruned attempt succeeds would be ~515 ms (attempt plus emit
replay, link and store) - the prediction the remaining classes keep out of
reach. The produced binaries are byte-identical (`sha256 8a5b44b3...`) and the
OLS binary runs.

bst check, same method (5 rounds):

| bst check | median ms |
| --- | ---: |
| interfaces on | 72.8 |
| interfaces off | 107.8 |

No regression; the interface path is ~32% faster on bst.

Correctness: `odin test` for `src/sema` (57), `src/backend/x64` (129) and
`src/ir` (54) all pass; `tools/export_diff` OK for `core:encoding/hex` (545
types) and `core:fmt` (1772 types, 6 specializations); `tests/e2e.sh` is green
except the documented load-flaky `check_bst_under_150ms` gate (167 ms under 8
parallel jobs; it passed in the preceding run); `build_iface_*` cases green.

### Generic procedure template patterns (second round)

The first round removed the `Maybe` class, but the OLS pruned attempt still
retried with 143 diagnostics. The largest class was 22 procedure-group call
misses (`mem.new` with 2 arguments, `ast.new` with 3), and every one of them
had a stored specialization whose return type was `^T` for the call's type
argument: the specialization existed, the call could not be matched. A stored
specialization of `new :: proc($T: typeid, allocator, loc)` has locals
`[allocator, loc, context]` - the compile-time `$T` argument is not a runtime
parameter - so exact-signature matching maps the typeid argument onto
`allocator` and rejects every candidate.

The interface now carries a parameter pattern per generic procedure template
(`Interface_Proc_Template`, trailing part of `IFACE_SECTION_DECLS`,
`INTERFACE_FORMAT_VERSION` 7): the template name, its declaration ordinal,
its poly parameter names, and one entry per declared parameter:

- `Runtime`: an ordinary parameter, matched against the specialization;
- `Type`: `$T: typeid`, bound from a type argument and consumed at the call;
- `Poly_Type`: `x: $T`, bound to the argument's type.

Only templates whose every parameter is one of those three are recorded;
anything else (int/string bounds, poly names nested in composite types,
variadic parameters) keeps the exact-signature behaviour. A template recorded
twice with different patterns is marked ambiguous and never matched.

At a group call with no signature match, the checker (in order of the group's
member templates) infers the bounds from the pattern, rebuilds the canonical
`instantiation_key`, and looks for exactly one group member whose recorded key
equals it. It never guesses: every bound must be inferred from an argument,
the member must be unique, every supplied runtime argument must be
compatible with its parameter, and every omitted one must have a replayed
default. The consumed type arguments are then dropped from the call and the
normal argument check applies the conversions.

Result on the OLS probe: 143 -> 46 pruned-attempt diagnostics; the `mem.new`
and `ast.new` classes are gone (retry count still 1). bst check stays a clear
win: median 72.8 ms with interfaces vs 107.8 ms without (5 interleaved
rounds). The remaining 46 are separate payload classes: procedure alias
constants (`strings.compare :: runtime.string_cmp`,
`filepath.ext :: os.ext`), anonymous enum members, and a few
signature/shape records.

### Constant aliases to procedures (third round)

A top-level constant that names a procedure or template (`ext :: os.ext`,
`compare :: runtime.string_cmp`) has no value of its own: the checker re-checks
its expression on use. The declaration payload carried nothing for it, so a
pruned importer had no AST to re-check and the call failed. The alias target is
also the only edge into the target procedure: with the aliasing package
pruned, its body graph is never walked, so the target can be unreachable even
when its AST exists (`os.ext` was missing from the pruned program entirely).

Payload (trailing part of `IFACE_SECTION_DECLS`, `INTERFACE_FORMAT_VERSION` 8):
`Interface_Const_Alias {name, target}` for every constant whose expression is a
plain name and that has no value (or whose value is a procedure). Captured from
the const environment, filtered per package, merged into
`Table.iface_const_aliases`, and consumed in two places:

- `resolve_const` follows the alias chain (bounded) and re-links the target
  through `find_proc_or_runtime`; a target that is not in the program leaves
  the entry unresolved (never a guessed procedure);
- the alias targets seed reachability before `compute_ast_reachable`, the same
  way stored emission records do, so a target that only the skipped body graph
  named is checked (and becomes resolvable).

Resolved constants whose value is a procedure are no longer stored at all:
their `int_value` was a program-local procedure index, meaningless in another
process (a latent wrong-procedure hazard).

Evidence, OLS probe in the current checkout (Odin master fbea30ba6), one-token
edit, private cache: pruned-attempt diagnostics 51 -> 37 (the alias records,
the reach seeding, and the earlier pattern work together). `is_printable`,
`dir`, `base` re-link; a remaining class still resolves `strings.compare`
through the group seeding to `bytes.compare` before the constant hook runs
(the string -> []u8 conversion then fails only because the interface-backed
callee's argument check differs). Retry count is still 1.

The remaining attempt diagnostics, by class (probe log, 37 lines):
9 `constant '' has no value` (cascades: the value has an invalid type, so
they disappear with their producer), 6 `strings.compare` argument-type lines
above, 5 `argument 1 has type proc, expected Fd/Errno` (a procedure-valued
argument where an os file descriptor is expected - the argument's own type
came out wrong), 5 `ambiguous implicit selector` and 2 `Undeclared name
'Row_Major'` (anonymous enum members not carried), 4 `undeclared procedure`
(`stable_sort_by`/`to_dynamic`: aliases to templates, which have no concrete
procedure to re-link), and 5 single shape records (`map_entry` conversions,
a bit_set field, a declaration mismatch, an assignment to `errno`).

Timings, 5 interleaved rounds, medians: OLS build 679.7 ms with interfaces
(pruned attempt + retry) vs 689.7 ms with `ODINC_CACHE=all,-iface` - still no
win while the retry happens. bst check 61.6 ms vs 95.9 ms (~36% faster).

### Inline anonymous enum members (fourth round)

The `Row_Major` class: an enum declared inline in a struct field
(`layout: enum u8 { Column_Major, Row_Major }` in runtime's
`Type_Info_Matrix`) or as a bit-set element has no entry in
`program.enum_names` - only in the table's `anon_enum_members` - and the package
interface carried only `enum_names`. A pruned importer materialized the enum
type (it is a field type of a kept record) without any members, so
`.Row_Major` was undeclared.

`interface_enums` now folds `anon_enum_members` entries that `enum_names` does
not already cover into the enum payload; the per-package type selection still
decides which interfaces carry them, and the importer applies them like every
other enum record. OLS probe: 37 -> 35 attempt diagnostics.

Also this round: the procedure-group first-member seeding no longer fires when
a constant alias names the call (`compare :: runtime.string_cmp`), so an
explicit alias is never pre-empted by a same-named group member.

Byte-identity note for future measurements: `ODINC_NO_CACHE=1` leaves
`skip_stdlib_bodies` true, so it checks a *different* program slice (stdlib
bodies skipped) and its binary legitimately differs from a cached build's. The
reference for a pruned build is a cache-enabled unpruned build
(`ODINC_CACHE=all,-iface`): against it the pruned+retry OLS build is
byte-identical (`sha256 293f0536...`) and runs.

Updated timings (5 rounds, fresh processes): OLS 661.0 ms vs 674.2 ms
medians; bst check 60.9 ms vs 96.7 ms.

Correctness of the round: `odin test` for `src/sema` (57), `src/types` (21) and
`src/backend/x64` (135) pass; `src/ir` runs 53/54 with
`ir.test_pair_values_differential` (`union_map_key_deep_equal`: SSA backend
exit 42 vs direct 2) failing identically on main - a pre-existing SSA backend
bug, unrelated to the interface work. `tools/export_diff` OK (hex 545 types,
fmt 1801 types, 6 specializations); full `tests/e2e.sh` 1480 ok / 0 FAIL.

Correctness: `odin test` for `src/sema` (57), `src/types` (21),
`src/backend/x64` (133) and `src/ir` (54) pass; `tools/export_diff` OK
(`core:encoding/hex` 545 types, `core:fmt` 1801 types, 6 specializations); the
OLS binary is byte-identical to an unpruned build and runs.






### Constant aliases resolve before group scoring (fifth round)

The `strings.compare` class: in a pruned run the call `strings.compare(a, b)`
(a constant alias to `runtime.string_cmp`) was scored against a same-named
procedure group first, and `bytes.compare([]u8, []u8)` won through an
argument conversion before the constant hook could run - the checker then
reported `string` vs `[]u8`. A constant alias is a declaration, not a guess,
so it is now resolved (and marked `generic_resolved`) before the group
seeding and scoring. The oracle rejects the implicit `string` -> `[]u8`
conversion for a variable, which is why the full run cannot be taking the
bytes overload either.

OLS probe: 35 -> 29 attempt diagnostics. Timings (5 rounds, fresh
processes): OLS 656.5 ms vs 659.4 ms medians, bst 60.1 ms vs 93.2 ms. The
pruned+retry OLS binary is byte-identical to the cache-enabled unpruned
reference (`sha256 818747c3...`) and runs. `sema` 57/57, `types` 21/21,
`x64` 136/136, `export_diff` OK, full `tests/e2e.sh` 1480 ok / 0 FAIL.

Remaining 29: 9 `constant '' has no value` cascades, 6 `argument has type
proc, expected Fd/Errno` (a local in an os body gets a procedure type), 5
ambiguous selectors, 4 template aliases (`stable_sort_by`, `to_dynamic` -
targets are templates, not procedures), and 5 single shape records.

### Template aliases and the Fd/Errno class (sixth round)

- **Template aliases**: a constant alias to a generic template of a pruned
  package (`stable_sort_by :: sort_by`) has no procedure to re-link, but its
  specializations are stored under the template's own name. When the target
  has a procedure group in the current program and no local template AST, the
  call is matched under the target name (the AST node is already a per-call
  copy). `stable_sort_by` and `to_dynamic` now resolve; 29 -> 28 attempt
  diagnostics.
- **`proc` vs `Fd/Errno`** (documented, not a payload gap): the failing
  arguments are in `core:os` bodies that only become reachable in a pruned run
  (`_stat_at`, `_stat`, `_remove_all_open`,
  `_read_entire_pseudo_file_cstring`). There,
  `fd, errno := linux.openat(...)` is rewritten with the *declared local name*
  `fd` already mangled to the package-level procedure `__pkg27$fd`, so no local
  is declared and `linux.close(fd)` passes the procedure. That is the
  rewriter/scope handling of a name that collides with a package symbol, not a
  missing interface record; it is independent of pruning except that the
  bodies only get checked in a pruned run. The following `errno` uses and the
  `constant '' has no value` cascades come from the same declarations.

Timings (5 rounds, fresh processes): OLS 738.8 ms vs 671.8 ms medians (noisy
window; retry still 1 per round), bst 65.9 ms vs 103.1 ms. The pruned+retry OLS
binary is byte-identical to the cache-enabled unpruned reference
(`sha256 4800b5d7...`) and runs. `sema` 57/57, `types` 21/21, `x64` 137/137,
`export_diff` OK, full `tests/e2e.sh` 1487 ok with only the documented
load-flaky `check_bst_under_150ms` gate failing (155 ms under 8 parallel jobs).

### A dropped `is_zero` default flag (seventh round)

The Fd/Errno, ambiguous-selector and most constant-cascade diagnostics shared
one root: `interface_proc_record` converted a captured default argument to its
interface record without copying `is_zero`. An empty set literal default
(`mode: Mode = {}` on `linux.open`/`openat`) is captured as `is_zero`, but was
stored with `has = true` and no value; replaying it built an invalid constant
(`constant '' has no value` at the call), the call failed, `fd, errno` were
never declared, and `linux.close(fd)`, `errno != .NONE` and the following
constants all cascaded. One-line fix: copy `is_zero` like the other flags.

OLS probe: 28 -> 7 attempt diagnostics. Timings (5 rounds, fresh processes):
OLS 630.7 ms vs 645.6 ms medians, bst 56.6 ms vs 87.7 ms. The pruned+retry OLS
binary is byte-identical to the cache-enabled unpruned reference
(`sha256 8e7cdbb5...`) and runs. `sema` 57/57, `types` 22/22, `x64` 140/140,
`export_diff` OK, full `tests/e2e.sh` 1494 ok / 0 FAIL.

Remaining 7: two undeclared runtime builtin-wrapper members
(`non_zero_append_elems`, `new_clone`), two `map_entry` conversions with more
than one argument, a `SymbolStructTags` bit_set identity mismatch in both
directions, and one `Clear` declaration mismatch in OLS's `load_semantics`.

### Alias anchors vs declared names (eighth round)

`Value :: union { ..., Simple, ... }` in `core:encoding/cbor` reported
`type Simple is not a variant of union Value`: the union's variant had been
materialized from an interface keyed as `n:core:encoding/cbor#Atom`
(`Atom :: Simple`) while the AST declared `Simple` itself, creating a second
type for one declaration.

`memo_nominal` documents that aliases are only a fallback, but its aliases
loop let a lexicographically smaller alias replace an existing *declared*
anchor (`__pkg52$Atom` < `__pkg52$Simple`). The alias pass now only fills
types that have no declared name, deterministically (smallest alias per type,
applied after the scan). OLS probe: 10 -> 7 attempt diagnostics in this
checkout; the three union-variant diags are gone.

Timings (5 rounds, fresh processes): OLS 630.0 ms vs 637.9 ms medians (retry
still 1 per round), bst 57.7 ms vs 87.7 ms. The pruned+retry OLS binary is
byte-identical to the cache-enabled unpruned reference
(`sha256 8e7cdbb5...`) and runs. `sema` 57/57, `types` 22/22, `x64` 140/140,
`export_diff` OK, full `tests/e2e.sh` 1500 ok / 0 FAIL.

Remaining 7: the `SymbolStructTags` bit_set identity pair (two structurally
identical bit sets, 493 anonymous and 2624 named, that interning should have
merged), two `map_entry` conversions with more than one argument, two
undeclared runtime builtin-wrapper members (`new_clone`,
`non_zero_append_elems`), and one `Clear` declaration mismatch.

### Named bit sets intern like anonymous ones (ninth round)

`SymbolStructTags :: bit_set[SymbolStructTag]` and an inline
`bit_set[SymbolStructTag]` field were two types (an anonymous interned one and
a named one). `add_named_bit_set` appended a fresh `Bit_Set` record without
consulting `bit_set_ids` and without recording itself there, while
`add_bit_set` interns by (element, bits, range, backing type) - so a named bit
set was an alias that did not alias. The key builder is now shared
(`bit_set_key`), a named bit set reuses an interned type when one exists
(registering its name on it), and records itself when it creates one.

OLS probe: 7 -> 5 attempt diagnostics. Timings (5 rounds, fresh processes):
OLS 637.4 ms vs 653.8 ms medians (retry still 1 per round), bst 61.9 ms vs
100.2 ms. The pruned+retry OLS binary is byte-identical to the cache-enabled
unpruned reference (`sha256 c5417e83...`) and runs. `sema` 57/57, `types`
22/22, `x64` 140/140, `export_diff` OK, full `tests/e2e.sh` 1505 ok / 0 FAIL.

Remaining 5: two `map_entry` intrinsic calls and two unqualified runtime
wrapper calls (`new_clone`, `non_zero_append_elems`) that need the first
specialization of a generic builtin wrapper (no stored specialization when
the call is the first in the program - template AST retention), and one
`Clear` declaration mismatch in OLS's `load_semantics`.

### Design: signature templates for the first specialization (tenth round)

The last attempt diagnostics need a specialization that the producing run
never made - the *first* use of a generic builtin wrapper with given bounds.
A stored specialization record cannot help there; the checker needs enough of
the template to construct one. The design, and why it is not landed yet:

Mechanism (for @(builtin) wrappers only, which the backend lowers from name
and signature and never from a body):

1. Each generic procedure template stores a *signature template* in the
   payload: its poly parameter names, one **type pattern** per parameter and
   return, and one default descriptor per parameter (nil, #caller_location,
   context chain, zero, or a constant value).
2. A type pattern is a small tree: a poly variable (optionally with a
   constraint pattern), a concrete type reference, or a constructor
   (pointer, multi-pointer, slice, dynamic, array, map, bit set, SIMD,
   matrix, ...).
3. At a call that no stored specialization matches, the argument types are
   matched against the patterns to infer the bounds, the canonical
   instantiation key is rebuilt, and - only when the template is a builtin
   wrapper - a checked procedure is synthesized by substituting the bounds
   into the patterns, registered through the same path
   `instantiate_generic` uses (proc table + name index + an
   `Instantiation` record so later interfaces can store it), attached to the
   group, and used as the callee.
4. Anything the patterns cannot express keeps today's behaviour (exact
   signature matching, then a retry from source). The matcher never guesses:
   every bound must be inferred, and the key must be unique.

What blocks the remaining cases:

- `map_entry` (2): `m: ^$T/map[$K]$V` needs the *constraint* pattern of `$T`.
  The AST keeps poly constraints as source strings on the declaration
  (`ast.Proc.poly_constraints`), not as `Type_Expr` nodes - the parser lowers
  `map[$K]$V` but only stores text (and only for the simple Ident/Typeid
  forms). A constraint needs either a text parser for the constraint grammar
  or a parser change that keeps the lowered constraint node.
- `non_zero_append_elems` (1): `array: ^$T/[dynamic]$E` plus a variadic
  `args: ..E`; the signature template must model variadic parameters and bind
  `E` from the variadic argument list.
- `new_clone` (1): the only simple shape (`data: $T`, context allocator,
  caller location, returns `^T` and `Allocator_Error`). It would be covered by
  the mechanism above with a pattern tree of poly/ref/pointer nodes.
- `Clear` (1): separate; a `clear` call yields one value for a two-target
  declaration in OLS's `load_semantics`, not yet root-caused.

No partial fix was landed this round: a signature-template record without
constraint and variadic patterns covers only `new_clone`, while it adds a new
payload record, a matcher and a synthesis path to the most correctness-
sensitive part of the cache. The remaining classes are documented here so the
next round can start from the design.

### Signature templates: inference and synthesis (tenth round)

The design above is now implemented for the shapes the remaining calls need.

Payload: `Interface_Proc_Template` carries, besides the poly names and the
per-parameter descriptor (`Runtime` or `Type`, name, default flag), a list of
type-pattern nodes, one root per parameter and per return, one default
descriptor per parameter, and the template flags (variadic index, builtin
wrapper, contextless, optional ok). A pattern node is a poly parameter
(optionally with its constraint pattern, which `lower_type` keeps in
`te.elem` of a polymorphic type expression - no parser change was needed), a
concrete type reference, or a constructor (pointer, multi-pointer, slice,
dynamic, array, map, bit set, SIMD).

Inference matches each argument's checked type against its parameter's
pattern, binding poly parameters (a bound already set must agree). Concrete
`Ref` nodes do not constrain the match: the call check afterwards validates
the argument against the selected specialization (implicit conversions such
as `^Expr -> ^Node` are the checker's business, not the matcher's).

If no stored specialization carries the inferred key, a builtin wrapper's
specialization is synthesized: parameter and return types are the patterns
with the bounds substituted, defaults are the replayable ones, and the
procedure is registered like `instantiate_generic` does (proc table, name
index, attached to the group). Non-wrappers keep the retry. The final
unresolved-call fallback tries every template whose base name matches the
call, runtime package first.

Result on the OLS probe: 5 -> 4 attempt diagnostics (`new_clone` resolves).
Remaining: two `map_entry` calls and one `non_zero_append_elems` call -
their variadic arguments need literal adaptation during bound inference
(an untyped literal must adopt the element type already bound from the
container), which the matcher does not do - and the `Clear` mismatch. bst
check 58.8 ms vs 89.7 ms median. OLS build timing in a heavily loaded window:
1140.6 ms with interfaces vs 1033.8 ms off, retry still 1 per round, so the
conclusion is unchanged: no win until the attempt succeeds.

Correctness: `sema` 57/57, `types` 22/22, `x64` 140/140, `export_diff` OK,
full `tests/e2e.sh` 1504 ok with only the documented load-flaky
`check_bst_under_150ms` gate failing (150 ms under parallel load).

### Literal adaptation in bound inference (eleventh round)

`match_pattern` now receives the checked argument expression for the
top-level node. When a poly parameter is already bound (from a container
argument) and the argument is an untyped literal, `arg_compat_score` decides
whether the literal adapts to the bound type instead of requiring equality;
the call check re-verifies the literal against the final parameter type.
No diagnostic count change on the OLS probe (4), because the two remaining
template calls are blocked elsewhere:

- `map_entry` x2: the call never reaches the pattern hook. The fallback that
  treats an unresolved name as a type conversion finds the generated
  `map_entry` struct and reports "conversion expects exactly 1 argument"
  first. Moving the hook before that fallback regressed the probe badly
  (4 -> 63: it pre-empted builtin lowerings such as `new` with defaulted
  arguments), so the targeted placement - just before the conversion's
  argument-count check - is the next step.
- `non_zero_append_elems`: the speculative check of its arguments yields no
  usable type for the array argument in the pruned run, so the matcher never
  sees a type to bind from.
- `Clear`: still not root-caused.

`match_pattern` also treats `Ref` nodes as shape-only (no constraint): the
call check validates the argument against the selected specialization, which
is what made `^Expr -> ^Node` conversions match again.

### Twelfth round: attempted hooks and what remains

- `map_entry` x2: the conversion-site hook was implemented as planned (only
  when the resolved conversion would fail on argument count, so valid
  conversions and builtin lowerings are never pre-empted). It made both calls
  resolve, but the synthesized specialization was wrong for
  `Object :: distinct map[string]Value`: the returns came out as
  `^string, ^map[string]Value, bool, Allocator_Error` instead of
  `^string, ^Value, ...`. The stored poly name order for map_entry is
  `[T, V, K]` (the parser's collection order) and the pattern's map
  constraint binds `V` to the whole map type, so the constraint matching for
  distinct map types is not trustworthy yet; the hook was reverted (probe back
  to 4, no new diagnostics).
- `non_zero_append_elems`: the speculative argument check yields no usable
  type for the array argument in the pruned run, so the matcher has nothing
  to bind from (the call itself is failing earlier).
- `Clear`: not root-caused. The two-target declaration with a `clear`-kind
  call was not located in OLS; all `clear` lowerings return a single void
  value, so the two-target context is elsewhere (possibly an inlined body).

What remains to reach zero retry:
1. Map-constraint matching over distinct map types (fix the poly index
   handling evidenced above), then re-enable the conversion-site hook.
2. Make the signature-template matcher use the array argument's resolved type
   even when its speculative check reports an error.
3. Root-cause the `Clear` two-target declaration (instrument `check_multi_rhs`
   with the AST call name).

State: retry count 1, 4 attempt diagnostics. Suites: sema 57/57, types 22/22,
x64 141/141, export_diff OK.

### Distinct map constraints and spread arguments (thirteenth round)

- `map_entry` x2: the synthesis bug was in the pattern matcher, not the poly
  order. For a distinct map type (`Object :: distinct map[string]Value`) the
  table's element accessors on the distinct itself return its base, so the map
  pattern's value poly (`$V`) was bound to the whole map type and the
  synthesized returns came out as `^map[string]Value` instead of `^Value`. The
  Map (and Bit_Set) pattern nodes now strip the distinct before reading
  `key_elem`/`elem`/`bitset_elem`. With that, the guarded conversion-site hook
  (only when the resolved conversion fails on argument count) resolves both
  calls: 4 -> 2 attempt diagnostics.
- `non_zero_append_elems`: the blocker was a spread argument (`..args`), which
  the resolver rejected outright. The speculative check now checks the spread
  operand and hands its element type to the matcher. The call still fails, but
  only later: the pattern is reached (the template is in the map) and the match
  does not complete its bounds; further instrumentation is needed to say which
  node fails.

State: 2 attempt diagnostics (`non_zero_append_elems`, the `Clear` mismatch),
retry count 1. The pruned+retry OLS binary is byte-identical to the
cache-enabled unpruned reference (`sha256 cd33204d...`) and runs. `sema`
57/57, `types` 22/22, `x64` 141/141, `export_diff` OK.

### Variadic trailing parameters, delete_key, and the incomplete marker (fourteenth round)

- `non_zero_append_elems`: the argument-to-parameter mapping assumed that
  everything after a variadic parameter belongs to it, but Odin allows fixed
  parameters after it (`args: ..E, loc := #caller_location`).
  `pat_param_for_arg` maps the trailing arguments to their own parameters, so
  the pattern completes (`T = [dynamic]u8`, `E = u8`) and the call resolves.
- `Clear`: the two-target declaration is
  `old_key, old_value := delete_key(&semantics_store.unparsed, key)` in OLS's
  `load_semantics`. `delete_key` is a `@(builtin)` generic returning `(K, V)`:
  a full run resolves an instantiation of it, while a pruned run fell into the
  checker's `Clear` lowering (one void value). The call now tries the
  signature-template hook before that lowering, and the diagnostic is gone.
- The pruned attempt now checks clean (`ok=true`, no diagnostics), but the
  driver still retries because `interfaces.incomplete` is set. Instrumented
  causes: unresolved pruned names (`__pkg20$atomic_*` - atomics of a pruned
  package that the producing run never materialized - and `raw_data`) and one
  global-init target. The marker's exemptions were extended (conversions to
  any known type, core intrinsic names, declared builtin wrappers); the
  atomics are deliberately NOT exempted, because the base-name fallback could
  otherwise silently pick a different package's procedure.

State: the attempt is clean, retry count 1 (incomplete marker). OLS output is
byte-identical to the all,-iface reference (`sha256 cd33204d...`) and runs.
`sema` 58/58, `types` 22/22, `x64` 141/141, `export_diff` OK.

### Deferred pruned-name marker (fifteenth round)

The incomplete-interface marker was decided at the call site, before the
builtin lowerings ran, so a name that is lowered later (`max`, `min`, `int`,
`bool`, `assert`, `raw_data`, ...) always forced a retry. The marker now
records the name and the decision is made at the end of the check: a name that
resolved by then - an exact procedure or global, a materialized specialization
of the same package sharing the declared base name, or a type conversion - is
not a payload gap. `raw_data` joined the core intrinsic list, and before
guessing a same-named procedure the exact signature-template resolution is
tried, so a stored specialization is preferred over a base-name guess.

The pruned OLS attempt is now clean (`ok=true`, 0 attempt diagnostics). What
still sets `incomplete` (retry count 1):

- `__pkg20$atomic_*` (`core:sync` atomics): `core:sync`'s interface carries no
  `atomic_load`/`atomic_store`/... procedure at all - the producing run never
  materialized them, so the pruned run needs the first specialization of a
  generic wrapper. Only the template body can produce it.
- `__ptr_literal` global-init targets (six backing globals): they are created
  while checking bodies that a pruned run skips, and the init descriptors name
  them.

Both are the template/body-retention class, not more payload records. State:
attempt clean, retry count 1. OLS output is byte-identical to the all,-iface
reference (`sha256 cd33204d...`) and runs. `sema` 58/58, `types` 22/22,
`x64` 141/141, `export_diff` OK.

### The incomplete marker is load-bearing (fifteenth round)

The pruned OLS attempt now checks clean, so the next step was to clear the
`incomplete` marker's remaining causes (`__pkg20$atomic_*`, `raw_data`,
`__ptr_literal` init targets) and let the pruned attempt produce the build.
That is not sound yet.

Experiment: `raw_data` was exempted as a core intrinsic (it is lowered by
name) so the marker no longer forced a retry for it. The emission replay's
byte-identity test then failed - the replayed binary differed from an
independent full build - in the e2e replay cases, and a standalone repro of
`emit_replay_partial_with_helpers` confirmed it (`DIFFERS`), while the same
repro on main is `IDENTICAL`. The pruned attempt's checked program therefore
still diverges from a full check in some way, and the retry is exactly what
keeps the shipped binary correct. The change was reverted: no code lands this
round.

Consequence for the remaining work: closing the marker causes requires first
making the pruned attempt's checked program equal to the full one (the
divergence the marker protects against), not just clearing the marker. The
remaining causes are:

- `__pkg20$atomic_*`: constants of `core:sync` that alias compiler intrinsics
  (`atomic_load :: intrinsics.atomic_load`); the alias target is a builtin
  stub created by the checker, which the const environment cannot create.
- `__ptr_literal` global-init targets: backing globals created while checking
  bodies that a pruned run skips.
- `raw_data`: a core intrinsic lowered by name; exempting it alone already
  exposes the divergence above.

State: retry count 1, unchanged; OLS output remains the unpruned reference
(`sha256 cd33204d...`), `sema` 58/58, `types` 22/22, `x64` 141/141,
`export_diff` OK, full `tests/e2e.sh` green on the reverted tree.

### Where the pruned checked program diverges (sixteenth round)

The byte-identity break that the marker protects was narrowed with a
canonical checked-program dump (types by key, procedures, globals; the same
summary the check path prints) taken from the build path for the
`emit_replay_partial_with_helpers` repro with `raw_data` exempted:

- the persistent-session path reproduces the full check exactly: its binary is
  identical to a full build with interfaces disabled, and its dump equals the
  full dump;
- the interface-enabled build diverges from the full check: its checked
  program is missing 5 procedures (`__pkg10$div_u32`, `div_u64`, `div_uint`,
  `__pkg8$rune_count_in_slice`, `rune_count_in_string`) and ~40 types (array
  and bit-set instantiations those bodies create), while carrying 4 extra enum
  types materialized from interfaces. That is the documented presence delta of
  the interface path (it carries declarations, not the body-level reach
  closure), and here it is not benign: the emit-replay binary differs from a
  full build.

Per-procedure content hashes are not usable for this diff across processes:
they embed process-local type IDs, so nearly every procedure differs even
when the programs agree semantically. The canonical dump is the right tool.

Why it matters: with the marker in place the driver retries and ships the full
check's binary. Exempting `raw_data` let the interface build complete and
exposed the difference. Root cause of the *byte* difference (which missing
procedure or type changes the emitted image) is not yet pinpointed; the
reproduction is also sensitive to compiler rebuilds because the emission store
is keyed by the compiler fingerprint. Until the pruned check reproduces the
full check for every procedure it re-checks, the marker must stay.

### Type identity is the byte-identity blocker (seventeenth round)

The sixteenth round narrowed the divergence to a presence delta between a
pruned and a full checked program, but not which delta changed the emitted
image. The bisect is now automated in `tools/pruned_diff.sh`: it builds one
single-file source twice from one cache (the first build populates the
interface store; a copy of the source under a second main path is the pruned
build), dumps the canonical program (`ODINC_DEBUG_DUMP_PROGRAM` on the build
path), the `.data` global layout and the type-info closure
(`ODINC_DEBUG_EMIT_DUMP`), and diffs them. `ODINC_DEBUG_PRUNE_NO_RETRY=1`
(`--force`) lets the pruned attempt complete so the raw program can be
compared; without it the incomplete marker retries and the binaries stay
identical.

Repro (the `emit_replay_partial_with_helpers` source: a `map[string]int`, one
helper, `core:fmt`). With `--force` the binaries differ (420064 vs 427408
bytes) and the program delta is exactly the documented one:
`-5 proc` (`math/bits.div_u32/div_u64/div_uint`,
`unicode/utf16.rune_count_in_slice/rune_count_in_string`), `-161 type` (the
array/bit-set/pointer instantiations those bodies create) and `+7 type`
materialized from interfaces (4 anonymous enums, 3 map-cell structs).

The bisect result: the **needed type-info closure is identical by canonical
key** (152 keys in both runs), so none of the missing procedures or types is
itself needed for emission - forcing the missing calls into the source does
not change the shift classes below. What differs is their identity: **59 of
the 152 needed types carry a different type id** in discrete blocks (`+35`,
`+291` x6, `+501`, `+531` x4, `+532` x6, `+989` x41; 93 unchanged). The
largest block is `base:runtime`'s `Type_Info` family (`Type_Info` and its
union variants, `Map_Info`, pointers into them), materialized from runtime's
interface payload 989 ids earlier than a full declaration walk creates it.
`Type_Info.id` embeds that process-local id
(`put_field_u64(m, off, ti_struct, "id", u64(tid))`) and the runtime type
table is probed *by id*, so **every presence delta anywhere in the type
table shifts ids and changes the image bytes** - even a net-zero delta would
not help. Per-procedure content hashes are equally process-local (the
sixteenth round). Byte identity between a pruned and a full check therefore
needs canonical type ids, not one more payload record; the incomplete marker
stays as the only sound way to keep a build's emission equal to a full
check.

Two emission dependencies on check order were made canonical on the way
(both keep the runtime contract):

- `.data`/`.rodata` global layout is name-sorted, like the TLS template
  already was (`module_emit.odin`, `emit_module_full`). The set of globals is
  identical between the runs (224), but creation order is not; the layout
  diff drops to 0 rows (it was nonzero - every global shifted - before).
- The type-info pointer table is sized by the needed closure (max needed
  id + 1) instead of the whole type table. The runtime probe
  (`__type_info_of`) hashes modulo the table length and walks linearly, and
  every slot is filled (needed blob or the invalid entry), so any length
  covering every needed id works; the length stored in the `type_table`
  global is the same value. This removes the count of unrelated types from
  the image, and two runs of the same program dump byte-identical type-info
  data.

Still open: rodata string interning differs between the runs (string bytes
1873 vs 5042 in the repro) as another order-dependent term, and the id
assignment itself.

### Canonical image ids (eighteenth round)

The id assignment is now canonical. A type's id in the emitted image is
`types.type_image_id`: the FNV-1a 64 hash of its canonical key
(`types.type_key`), with the top bit cleared and 0 reserved for the invalid
type. `types.ID` stays a process-local table index everywhere inside the
checker; the image id is applied only where an id leaves the compiler:

- `typeid` literals (every direct-emitter literal path, the constant-right
  operand path and IR lowering for the SSA backend),
- `any` headers (boxing),
- type-assert targets,
- `Type_Info.id` (`ti_alloc`),
- the slots of the runtime type-info table,
- scalar `typeid` global values (`.data` and the TLS template),
- aggregate constant images (`aggregate_bytes`): typeid fields and `any`
  headers are rewritten recursively through the layout, including slice
  literal backing bytes (element type located by offset).

The runtime contract makes this sound: ids are opaque tokens. `__type_info_of`
hashes the id to a probe start and compares `ptr.id == id`; type assertions
compare the `any` header id with the target id; `typeid_base`/`typeid_core`
feed the returned `ti.id` back into the probe; nothing derives a table index
from the numeric value, so a content hash is as valid as a table index (and
`typeid` is already a hash in the reference compiler). The required range
constraint is real: the probe computes `((u128(id) << 1) * n) >> 64` and indexes
without a bounds check, which stays below `n` only for `id < 2^63` - hence the
mask.

The runtime type-info table is now built as an open-addressing table over the
image ids: entries are inserted in canonical key order at the runtime's probe
index with linear probing, the length is `2 * distinct_ids + 1` (same closure
implies same length), and every empty slot holds the invalid entry so the
runtime probe chain never breaks. Both backends implement the same probe for
the inlined dynamic lookup (the SSA selection is SSA-form, so its loop state
lives in alloca slots). Union type-switch case values are union tags, not type
ids: the checker now marks them (`checked.Expr.is_union_tag`) so no backend or
type-info need collector canonicalizes them.

Validation is a layout differential, not just the pruned/full comparison:
`ODINC_DEBUG_TYPE_ID_SHIFT=N` registers N dummy types right after the builtin
prefix, shifting every later table id by N. A build whose image ids are truly
canonical is byte-identical under any shift. Results (fresh cache disabled):
hello, bst, a program exercising `any`/`typeid` globals, struct fields, union
variants, slice literals and `@(rodata)` images, OLS (641 needed types) and
the self-built 20 MB `odinc` binary are all byte-identical between shift 0 and
shift 37.

On the `tools/pruned_diff.sh --force` repro the type-info closure now reports
**0 of 148 needed keys with a different id** (round 17: 59 of 152, max shift
989; the closure also shrank because union type-switch tags are no longer
counted as type-info needs). The
binary still differs, for two reasons that are not type identity: procedure
emission order (the pruned program's procedure list is package-grouped while a
full check interleaves declarations; the `.text` layout follows program order)
and the 5-procedure presence delta of the incomplete interface
(`math/bits.div_*`, `unicode/utf16.rune_count_*`). Both are visible in the
round-17 dump and are separate from the id work.

### Canonical program order (nineteenth round)

Procedure emission order is now canonical at the program level, not just at
the emitter: `checked.program_reorder_procs` sorts `program.procs` by the same
portable identity the program dump uses (a specialization's canonical
instantiation key, its name otherwise) at the end of `check_impl`, and remaps
every procedure index the program stores - `Expr.callee` (through each
procedure's expression ownership list), `Procedure.deferred_proc`, asm call
targets, `Global_Init.target` for procedure values, `global_init_procs`
(sorted afterwards), the `inst_keys`/`inst_templates`/`inst_procs`/
`default_values` maps and the per-name strtab indexes (rebuilt from the
reordered list). The session state kept outside the program is remapped with
the returned permutation: specialization `proc_index`es, procedure group
members and the `proc_index_of_apd` array.

Two supporting decisions:

- Capture instantiation keys in every build (`capture_insts` always on in the
  build path), not only when the interface cache is enabled. Without it a
  plain build sorted specializations by their process-local `$N` serial while
  a cached build sorted by the canonical key, and the two layouts differed
  (the `build_iface_refused_replay_never_emits_stub` probe/plain mismatch).
- A package-emission alias record is accepted only when this program would
  fold the same way: the target must come earlier in the canonical order (the
  fold's representative is the lowest index of its class) and the two
  procedures' checked content, name aside, must hash equally
  (`proc_content_hash(p, include_name = false)`).

The earlier round's remaining binary difference is gone:
`tools/pruned_diff.sh --force` now reports `binary: IDENTICAL` (0 of 148
type-info keys shifted), with the same 5-procedure presence delta in the
program dump - those procedures are not emitted, so they do not affect the
image. The seven emit-replay/session e2e cases that an emission-only order
change broke now pass.

The canonical order also exposed a latent helper-emission bug that the old
order happened to avoid: `ensure_type_hasher` materialized a component hasher
from the middle of its own body (complex/quaternion), appending the nested
helper's text inside the outer helper's span. The nested helper overwrote the
outer's frame slots, so the hasher for `quaternion64` jumped through a zero
pointer (`intrinsics.type_hasher_proc(quaternion64)`). The component hasher is
now materialized before the body is emitted, and the hasher oracle corpus
matches the reference line for line.

### Carrying synthetic init targets and clearing the marker causes (twentieth round)

The interface global-init descriptor now carries a synthetic target inline
instead of only its name. `core:math`'s pointer constants (`INT_ZERO`,
`INT_ONE`, `INT_NAN`, `INT_INF`, ...) are initialized from the address of an
aggregate literal, which the checker materializes as a compiler-created
`__ptr_literal` global; that global is neither uniquely named nor a
declaration, so a pruned check could not recreate it and the marker forced a
retry (bypassing the marker then trapped in `emit_global_inits` on target
-1). `global_init_to_interface` now sets `has_backing` with the target's
canonical type key, aggregate bytes and nested descriptors, the type is added
to the payload's root closure (`Interface_Decls.type_roots`), and the importer
recreates the global under a fresh local name before resolving it
(`append_interface_global_inits`). Interface format 11.

Two marker causes are compiler intrinsics, not missing declarations, and are
exempt on unqualified calls: `raw_data` and the `atomic_*` builtins that
`atomic_is_intrinsic_name` lists (the checker already lowers those to
`checked.Expr.Atomic` by name, so an unresolved call cannot mean anything
else in a full run). With the canonical program order in place the earlier
raw_data replay-identity failure does not recur: full e2e stays green and
`pruned_diff --force` stays byte-identical.

After these changes the OLS pruned check no longer sets the incomplete
marker. The build still retries, now only from package-emission replay
misses: a specialization without a portable instantiation key
(`__pkg3$delete_key$5521`, `inst false`), and procedures that the record-based
reach expansion marks reachable but that a full build never emits
(`__pkg19$getenv`, `__pkg3$_cleanup_runtime` - no record exists because they
are unreachable in the producing build). Both need the record/reach closure
to be complete or the replay to prove the call cannot happen; until then the
marker-less retry stays.

The synthetic target's name is content-derived (`__ptr_literal$<hash>` of
the type key, bytes and descriptor targets - synthetic nested targets by
content, since their names carry a process-local index), and the importer
reuses an existing global with that name before materializing a new one. A
small program reading `core:math/big`'s `INT_ZERO`/`INT_ONE`/`INT_NAN` then
has the same 244 globals with the same names and sizes in a pruned and a full
build (before, six names differed); the remaining 1026-byte layout difference
is five unrelated `__pkg10$so_*` globals reachable only in the full build, a
reachability gap of its own. Both binaries run with identical output.

### Reach edges from records, and the misses that remain (twenty-first round)

The record-based reach seeding was too wide. `pkg_emit_collect_reach` returned
every callee of every stored record of every pruned package, and the checker
seeded all of them as AST reachability roots - so a procedure was checked (and
then demanded a replay record) because some record in some package called it,
even when the calling procedure was never reachable in this program. The
driver now builds the record call graph (`pkg_emit_collect_reach_edges`,
caller name -> callee names) and sema follows an edge only when its caller is
popped as reachable (`Ast_Reach.reach_edges` in the reach worklist), which is
the same closure the emission-time expansion uses.

This did not by itself remove the OLS retry. The remaining package-emission
misses, with the marker already clear, are:

- `__pkg3$delete_key$<serial>`: a specialization created by the pruned check
  itself (`from_interface false`) that has no portable instantiation key
  (`inst false`), so the store record - which is keyed by the portable key -
  cannot be found. Declaring the payload's instantiation records for parsed
  template packages (assigning the key to an already-materialized procedure by
  its stored signature name, without touching procedure groups) did not match
  it either: it is not named by any stored instantiation record.
- `__pkg3$_cleanup_runtime`: no stored record exists for it (`by_name` has 187
  records, none for this procedure).
- `__pkg19$getenv`: a foreign stub with a zero-byte body; the miss line is
  harmless (foreign stubs are exempt from the strict replay invariant).

So the retry now needs the emission store to cover those procedures, or a
proof that their callers cannot be reached - neither is a type-identity or
ordering problem. The incomplete marker stays clear and the pruned/full
differential stays byte-identical.

### Keyless synthesized specializations and stub replay (twenty-second round)

A call that matched a stored template pattern but no stored specialization of
its bounds synthesized a signature-only shell for a builtin wrapper
(`synth_template_specialization`). The shell had no Instantiation record, so
it had no portable instantiation key - while the package emission store keys
its record by exactly that key, and a replay could not identify the
procedure (`__pkg3$delete_key$<serial>`, `inst false`). The key computed for
the bounds is now stored on the synthesized shell (`inst_keys`,
`inst_templates`, `inst_procs`), so the store record is found again.

Foreign stubs and stub declarations are no longer offered to the package
emission replay: they have no text of their own and the emitter lowers them
from name and signature exactly like a full build, so a lookup could only
report a miss (and a pruned package's stub must not abort on one). This
silences `__pkg19$getenv` and any stub without a record.

The round-21 reach-edge narrowing was reverted. Following record edges only
from reachable procedures made the check-time reach set narrower than the
emission-time expansion: `__pkg32$_is_terminal` was replayed while its callee
`core/os.is_tty` was never materialized (the replay then refused with
"unresolved call target"). The check-time seeding stays flat (every callee of
every stored record) so the procedures the emission-time expansion requires
exist.

The retry still remains. After these fixes the OLS replay aborts later, on
the next gap of the same kind: procedures of the entry package with no stored
record (`__pkg41$unmarshal`, `__pkg41$get_full_symbol_from_identifier`, ...)
and a stored call to a specialization the pruned program did not materialize
(`core/encoding/cbor.unmarshal_from_bytes`). Closing the retry needs the
pruned program's procedure/specialization set to equal the full check's, not
one more replay fix.
