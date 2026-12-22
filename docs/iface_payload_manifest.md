# Interface payload manifest: the remaining declaration classes

Status: **phase 1 landed** (builtin-wrapper groups re-link from imported
specialization records). The rest is the phased design below. Companion to
`docs/export_data_design.md` (interface store) and `docs/emit_replay.md`
(emission replay, interface-pruned builds).

The rule that shapes every entry: **a manifest miss is a retry from source,
never a stub.** The payload is an optimization; the checked program must never
contain a declaration whose body was not either checked in this run or
replayed from emitted code.

## 1. Where the classes come from

A pruned package contributes declarations through the interface payload
instead of its AST. Anything the checker or the backend would have produced
*while checking its bodies* is missing unless the payload carries it. The
measured miss classes (bst, `docs/emit_replay.md` S8.3) are:

| class | example | why it is missing |
| --- | --- | --- |
| builtin-wrapper group of templates | `runtime.copy` = `proc{copy_slice, ...}` | members are generic templates; no template AST in a pruned run |
| compiler-generated init/context proc | `__init_context` | created while checking a body |
| TLS layout identity | `temp_allocator_fini` | offsets depend on the global order, which differs between pruned and full runs |
| file-scoped generated proc | `get_args$file21` | name suffix is not a generic specialization |
| allocator / helper-using proc | `tracking_allocator_proc` | its code references shared map helpers |
| specialization with non-portable bounds | `get_args` instantiations | `types.instantiation_key` fails on some bounds |

## 2. Identity and hashing rules

- Every record is identified by a **canonical key**, never by a program-local
  index: named types by fully-qualified name, composites by structural key
  (`types.type_key`), specializations by `types.instantiation_key`, groups by
  their flattened name, globals and procedures by flattened name. A
  package's aliases are part of its interface with their targets: the type
  selection is closed over the targets of the package's own aliases
  (`mem.Raw_Map :: runtime.Raw_Map`), because the name map only writes an
  alias whose target is kept.
- The entry key stays `H(compiler fingerprint, package index, package content
  fingerprint, direct import keys)`; the package index is part of it because
  flattened names embed `__pkgN$`.
- Entries are immutable and content-addressed (first writer wins). A writer
  must therefore never store a record it is not sure about; there is no
  "repair later".
- A record is only replayed when every symbolic reference resolves in the
  current program (procedure by name/instantiation key, global by name, type by
  canonical key, TLS layout when used). Any failure is a miss.

- **Attributes of a global travel with its record.** A skipped package's
  synthesized AST shells have no attributes, so any `@(...)` that changes a
  global's storage or initialization must be part of the payload. `@(rodata)`
  is carried (`Interface_Global.is_rodata`): without it a rodata global was
  materialized as an ordinary `.data` global - a different section, runtime
  initialization instead of a static image, and a different index in every run
  (`docs/emit_replay.md` S8.3).

## 3. Phased design

### Phase 1 (landed): re-link specialization records into groups

`Interface_Decls.insts` already carries `(key, template, signature)` per
specialization. The importer now registers *both* `inst_keys` and
`inst_templates` (they were previously half-registered), so the group rebuild
attaches stored specializations to template members instead of dropping the
group. On bst this turned a failed pruned check into a successful one and
removed the `__init_context` and `copy_slice` misses.

Remaining in this class: a template member that was *never instantiated* in
the producing run still has no members. The manifest entry for a group should
carry, per template member, either the stored specializations or an explicit
"not instantiated" marker; a call that needs a non-instantiated member is a
miss (retry), which is the current behaviour and is safe.

Specializations are recorded under the template's *declared* flattened name
(M8.199, `docs/export_data_design.md`): a predeclared template used
unqualified (`Maybe(bool)`, from `base:runtime`) used to produce a record named
`Maybe`, attributed to no package, so the template re-link saw no members even
when the producing run had instantiated them. The declared name is also the
identity the canonical instantiation key is built from.

Generic *procedure* templates additionally carry a parameter pattern
(`Interface_Proc_Template`: poly parameter names and, per parameter, whether it
is runtime, a `$T: typeid` type parameter or an `x: $T` poly-type parameter).
A call that no stored signature matches is resolved by inferring its bounds
from the pattern and selecting the unique member whose canonical key equals the
rebuilt one; the consumed type arguments are dropped from the call. Templates
with any other parameter shape keep the exact-signature rule (a miss is a
retry).

A constant that names a procedure or template has no value: it is carried as
an alias (`Interface_Const_Alias`, name -> target flattened name). The importer
re-links the target through `find_proc_or_runtime` (following alias chains,
never guessing) and the targets seed reachability, because the skipped body
graph was the only edge into them (`ext :: os.ext` left `os.ext` unreachable in
a pruned program). A target that cannot be resolved keeps the constant
unresolved, and a use fails into the retry.

### Phase 2: file-scoped and generated procedures

- `$fileN` suffixes are file-private names, not generic specializations. The
  specialization test now excludes `$fileN`/`$nestedN`, so their records are
  stored by name like any other procedure. The package manifest already pins
  the file list the index refers to.
- Compiler-generated init/context procedures (`__init_context`, `$default_context`
  helpers) are created inside body checking. Manifest entry: a *generated*
  record `(kind, flattened name, signature)` that the importer recreates
  through the same constructor the checker uses, marked `generated` so it is
  never emitted from an empty body unless replayed.

### Phase 3: TLS layout identity

The baked TLS displacement is `tls_offset(global) - aligned_template_size`.
The layout is currently assigned in program order, which differs between a
pruned and a full run. Two options, in order of preference:

1. **Make the layout reproducible**: assign TLS offsets in a canonical order
   (sorted by global name) in every run. Then the layout is a function of the
   TLS global set, not its order, and the existing entry-wide fingerprint
   matches. Requires the template size/alignment to be canonical too.
2. **Carry the layout**: store `(name, offset)` pairs, template size and
   alignment in the entry; a pruned build adopts the stored layout when it
   covers exactly the current TLS globals, otherwise retries.

### Phase 4: helper-code records

The last and largest class: a procedure whose code references shared helpers
(type hasher/equality routines, map info, map cells). Design:

- the record stores each helper reference as `(disp/reloc index, helper kind,
  canonical type key)` instead of an offset;
- at replay, the module ensures the helper exists (`ensure_type_hasher`,
  `ensure_map_info`, ...) keyed by the type, which is already memoized per
  module, and patches the reference to the resulting offset;
- helper text/data is emitted into the module exactly as in a full run, so
  later procedures find it memoized.

This removes the `map info/cell fixups`, `hasher value fixups` and
`helper call fixups` rejections, which today exclude most of `fmt` and the
tracking allocator.

### Phase 5: specialization keys for non-portable bounds

`types.instantiation_key` returns `ok=false` when a bound has no portable key
(no nominal anchor, unknown kind). Manifest entry: mark the specialization
`unkeyed`; the package stays covered only if every call into it is a miss
(never guessed). Alternatively extend the key with a structural fallback for
the remaining shapes.

## 4. Fallback rules (all phases)

- Any missing record, unresolved reference, TLS mismatch or group member that
  cannot be re-linked marks the attempt failed; the driver retries once from
  source (`compile_and_link(..., prune = false)`) and never loops.
- Pruned attempts never write to the package emission store (interface-backed
  procedures have no checked body).
- The strict replay invariant covers every reachable non-foreign procedure of
  a pruned package except foreign stubs, builtin wrappers and stubs that emit
  no procedure text at all (the backend lowers them from name and signature).
- A pruned image is stored in its own whole-program key space, never the full
  build's.
- The "a pruned package declares this unresolved call name" test is a
  heuristic over a union of names, not a proof: a plain builtin call
  (`make`, `len`, `delete`, ...) or a conversion into a pruned package's type
  is lowered identically with or without the package's AST, so it never marks
  the interface incomplete (the conversion branch resolves its target from the
  type payload). Any other unresolved name stays a retry.
- For builds, the remaining structural-edit blocker is the package emission
  store, not the payload: `pkg_proc_cacheable` rejects procedures with
  unclassifiable relocations or helper fixups, and a pruned build that reaches
  one aborts by design and retries from source (measured on bst: 624 rejected
  procedures across 24 packages - 548 of them unreachable procedures with no
  emitted text, which are not coverage gaps, and 76 reachable ones). The
  reachable rejects were cross-procedure `.rodata` string references; format v8
  of the store now carries them by content (docs/package_emit_cache.md S4).
  Closing the remaining helper classes is the Phase 4 work above; the `check`
  path, which has no emission, completes pruned.
