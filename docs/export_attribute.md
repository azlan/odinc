# `@(export)` and `@(link_name)`

`@(export)` makes a declaration part of the program's external interface: its
linker symbol is published unmangled, and the declaration is kept even when no
Odin code references it. It is what lets C code (a callback, a library calling
back into Odin, `tests/abi`) call into Odin code, and what lets C read and write
Odin globals. `@(link_name="x")` names that symbol explicitly.

Implemented for **procedures and variables**; types/constants cannot carry the
attribute (see Limits).

## Oracle rule table

Probed against the reference compiler `dev-2026-12:210bf08f5`. "Symbol" means
the name in the final executable's symbol table (`nm`).

### Procedures

| Case | Oracle behaviour |
| --- | --- |
| `@(export) foo :: proc() {}` | Symbol `foo`, global (`T`), kept though never called. |
| `@(export) @(link_name="bar") baz :: proc() {}` | Symbol `bar`. |
| `@(link_name="qux") lonely :: proc() {}` (never called) | Dropped by dead-code elimination; not a root. |
| `@(link_name="q") helper :: proc() {}` (called) | Symbol `q`, but **local** (`t`): link_name alone does not export. |
| `@(export) @(private) hidden :: proc() {}` | Still exported as `hidden`: privacy does not cancel export. |
| `@(export=false) a :: proc() {}` | Accepted; no export. |
| `@(export=true) a :: proc() {}` / `@(export=CONST_TRUE)` / `@(export=1 == 1)` | Exported (the value is constant-evaluated). |
| `@(export=1)` | Error: "Expected either a boolean or no parameter for 'export'". |
| `@(export=S)` (string constant) | Same boolean error. |
| `@(export=NOPE)` (undeclared) | Error: "Undeclared name: NOPE". |
| `@(export=x)` (`x` a variable) | Error: "Expected a constant attribute element". |
| `@(export)` on a `foreign` proc | Error: "A foreign procedure cannot have an 'export' tag". |
| `@(export) nope :: proc() ---` | Error: "Foreign export procedures must have a body". |
| `@(export) main :: proc() {}` | Error: "The link name 'main' is reserved for internal use". |
| `@(link_name="main") helper :: proc() {}` | Same reserved-name error, no export needed. |
| `@(export) _ :: proc() {}` | Error: "An @(export) procedure must not use a blank identifier as its name". |
| Two procs with the same export/link name (same or different packages) | Error: "Non-unique linking name for procedure 'x'". |
| `@(export)` in an imported package, even blank-imported | Root: the procedure is checked and emitted. |
| `@(export) id :: proc(x: $T) -> T` | Ignored: specializations stay mangled and local. |
| `@(export) nested :: proc() {}` inside a proc | Ignored: no symbol is published. |

### Variables

| Case | Oracle behaviour |
| --- | --- |
| `@(export) gvar: i32 = 42` | Data symbol `gvar` (`D`, size 4), kept though never referenced. |
| `@(export) gzero: i64` | Zero-initialized symbol (`B`), size 8. |
| `@(export) @(link_name="renamed") g: u8 = 7` | Symbol `renamed` only. |
| `@(export) ginfer := 99` | Symbol `ginfer`, size 8. |
| `@(export) gstr: string = "hello"` | 16-byte data symbol; the runtime initializer fills it before `main`. |
| `@(export=CONST_TRUE) g: i32 = 4` | Exported. |
| `@(export=false) g: i32 = 3` | Accepted; no export. |
| `@(export) @(thread_local) tls: i32` | Error: "An exported variable cannot be thread local". |
| `@(export) C: i32 : 1` (typed constant) | Error: "Unknown attribute element name 'export'". |
| `@(export) CVAL :: 42` (constant) | Same unknown-attribute error. |
| `@(export)` on a variable in a `foreign` block | Accepted, but imports no definition: no symbol is exported. |
| `@(export) main: i32 = 5` | Error: `main` is reserved in the entry scope. |
| `@(link_name="main") x: i32 = 5` | Accepted by the oracle (variables are exempt from the reserved-name check). |
| Two exported variables with one link name and the same type | *Not* diagnosed; one symbol survives. Different types are diagnosed. |

The reserved `main` check does not apply to the runtime package (it defines the
entry point).

### Export vs foreign

A foreign declaration and an exported procedure may share one link name:

| Case | Oracle behaviour |
| --- | --- |
| Same signature (`puts :: proc(s: cstring) -> i32 ---` vs `@(export) @(link_name="puts") my_puts :: proc "c" (s: cstring) -> i32`) | Accepted: the export interposes the foreign symbol. |
| Different signatures (extra parameter) | Error: "Redeclaration of foreign procedure 'puts' with different type signatures". |

### Dynamic symbols

`nm -D` shows the oracle's exported procedure and variable symbols **are not**
in `.dynsym` of a normal executable; only imported symbols are. A shared
library calling back into the executable therefore does not resolve against an
oracle-built executable either.

## Implementation in odinc

- `src/parser2/lower.odin`, `lower_proc.odin`: `@(export)` (bare, a literal
  boolean, or a value expression) and `@(link_name=...)` are recorded on
  `ast.Proc`/`ast.Global_Decl`. The export name is computed from the
  declaration name *before* the package mangler prefixes it (`__pkgN$`), so an
  imported package exports its source name, not its flattened one. A value
  expression is lowered only where its declaration is consumed, so a pruned
  `when` branch never allocates it.
- `src/sema/sema.odin`: `resolve_export_exprs` constant-evaluates deferred
  `@(export=EXPR)` values against the checker's constant environment;
  `check_export_link_names` validates the rules above over every non-template
  file-scope declaration; `check_export_foreign_clashes` compares an exported
  procedure with a foreign declaration of the same link name. Exported
  procedures are seeded as roots in `compute_ast_reachable` and in the checked
  reach pass, so their bodies are checked and kept. A foreign declaration that
  shares an export's link name is force-checked so the clash can be compared.
- `src/backend/x64/module_emit.odin`: `compute_reachable_procs` seeds exported
  procedures and globals, and `finish_module` appends one global `STT_FUNC`
  symbol per exported procedure at its code offset and one `STT_OBJECT` symbol
  per exported global at its `.data` offset. The built-in linker then resolves
  foreign-object references to them, exactly like `main`.
- `src/checked/checked.odin`, `src/backend/x64/proc_hash.odin`,
  `src/driver/incremental.odin`, `src/driver/emit_persist.odin`,
  `src/sema/interface_decls.odin`, `src/types/interface_decls.odin`: export
  state travels through the checked tree, the incremental skeleton hash, the
  emission-cache content hash and the package-interface payload, so
  cached/incremental paths cannot lose a root or reuse stale code.

## Evidence

- C source compiled with `cc` into an object in a scratch directory, with the
  Odin program calling a C entry that calls back into `@(export) odin_add` and
  `@(export) @(link_name="odin_renamed")`: built with the built-in linker and
  ran (exit 0). The same program through `-backend:ssa`: built and ran.
- C reads and writes `@(export)` globals (plain, zero-initialized and
  `@(link_name)`-renamed) and sees their `.data` initial values; works with
  default and `-fPIC` C objects. `@(export=NO)` really does not export: the C
  reference stays undefined and the link fails.
- `tests/abi` corpus (generated by `gen.odin`, C compiled with `cc`): all 458
  exported callbacks resolve at link time and the test runner starts. The
  default backend then traps in `f16` codegen (an unrelated backend gap); with
  `-backend:ssa` most of the corpus executes, reporting ordinary ABI
  mismatches on aggregate passing (also unrelated to `@(export)`) before a
  segfault. No failure was an unresolved or mis-named export.
- Exported procedures in a blank-imported package resolve from C.
- A `@(export)` variable edited between builds is re-emitted: incremental
  daemon and persistent-emission-replay rebuilds pick up the change; unchanged
  rebuilds are cache hits.
- e2e regressions in `tests/e2e.sh` cover the accept/reject rules
  (`export_uncalled`, `export_link_name`, `export_body_checked`,
  `export_foreign`, `export_no_body`, `export_duplicate`,
  `export_main_reserved`, `export_blank`, `export_bad_value`, `export_false`,
  `export_const_true`, `export_const_undeclared`, `export_const_non_bool`,
  `export_var_thread_local`, `export_var_const`, `export_var_duplicate`,
  `export_foreign_clash`, `export_foreign_same_signature`,
  `export_c_callback`, `export_c_data`).

## Limits

- `@(export)` on types and constants is not supported; the attribute is
  ignored there (the oracle rejects constants with "Unknown attribute element
  name" - odinc diagnoses the typed-constant form, not `CVAL :: 42`).
- `@(export)` on a foreign variable is accepted but exports nothing (matching
  the oracle: a foreign declaration has no definition to export).
- Duplicate data link names are always rejected, while the oracle allows two
  variables of the same type to share one (and keeps a single symbol).
- A `@(link_name="main")` variable is rejected; the oracle allows it (it is
  exempt from the reserved-name check) but its binary keeps only the text
  `main` symbol.
- Only the `parser2` frontend records the attribute; the frozen production
  parser ignores it (it remains the `-parser:production` fallback).
- Exported symbols are defined in the executable's static symbol space, not
  in `.dynsym`: a *shared library* calling back into the executable would not
  find them. The oracle has the same property, so this matches it; enabling
  `-rdynamic`-style export would be a separate feature.
