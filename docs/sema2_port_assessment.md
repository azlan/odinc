# sema2: assessment of porting the official Odin checker

Status: assessment only. The checker port is deferred by project decision;
this document records the scale, architecture and slice plan for when it is
picked up again.
References: official Odin `dev-2026-12` checkout at `/home/server/code/Odin`
(`src/checker*.cpp/hpp`, `src/check_*.cpp`, `src/entity.cpp`, `src/types.cpp`,
`src/exact_value.cpp`), our checker `src/sema/sema.odin`, and the experimental
parser port `src/parser2/`.

## 1. Summary

The official checker is about **60k lines of C++** (47k excluding inline asm,
atomics and escape analysis), built around a small, dense core data model:
`Type`, `Entity`, `Scope`, `DeclInfo`, `Operand`, `CheckerContext`,
`CheckerInfo`. It is a *whole-program, demand-driven, order-independent*
checker: declarations are collected first, then each entity is resolved lazily
(with cycle detection and specialization caching) as something needs it.

Our existing `src/sema/sema.odin` (29k lines) checks the same language with a
different, home-grown model (`Scopes` as flat entry lists, `Const_Env`,
`Generic_Template`/`Instantiation`, `Proc_Group_Info`, `Reach_State`,
`Session`). It works for the supported subset, but it is not a port of the
official design, so its behaviour is derived from tests rather than from the
reference algorithm.

A `sema2` port would consume `parser2`'s generic AST, mirror the official
Entity/Scope/Type model, and be filled in node-kind by node-kind. This is a
**multi-month project**: I estimate **45-70 slices** for parity with the
official checker (see §8). A planned first slice would cover the core data
structures, scope handling, top-level entity collection, checking of
constant, type, variable and procedure declarations, and expression-statement
checking for a trivial file; it is described in §9 but was deferred before
implementation.

## 2. Scale of the official checker (measured)

| File | Lines | Role |
|---|---:|---|
| `checker.hpp` | 1,109 | core structs: `ExprInfo`, `Operand`, `DeclInfo`, `ProcInfo`, `Scope`, `CheckerContext`, `CheckerInfo`, `Checker` |
| `checker_builtin_procs.hpp` | 834 | builtin/intrinsic procedure table |
| `types.cpp` | 6,445 | canonical `Type` (37 variants), basic types, interning, equality, layout (size/align) |
| `entity.cpp` | 677 | `Entity` kinds/flags/state and allocators |
| `exact_value.cpp` | 1,495 | compile-time exact values (big ints/rats, floats, strings, compound values, procedures) |
| `checker.cpp` | 8,559 | scopes, entity collection, import graph, global entity checking, proc-body queue, vetting, polymorph specialization, driver |
| `checker_global.cpp` | 2,525 | global init order, type-info generation, minimum dependency set |
| `check_type.cpp` | 5,838 | type expressions (struct/union/enum/bit_set/proc/array/map/SOA/matrix/generic/poly records) |
| `check_decl.cpp` | 2,740 | per-entity declaration checking, signature comparison for overloads, cycle detection |
| `check_expr.cpp` | 15,844 | expression checking: operands, conversions, selectors, calls, overload resolution, compound literals, or_else/or_return, polymorphic calls |
| `check_stmt.cpp` | 3,464 | statement checking |
| `check_builtin.cpp` | 9,325 | builtins (`len`, `make`, `append`, ...) and intrinsics |
| `check_asm.cpp` | 4,145 | inline asm templates |
| `check_atomics.cpp` | 1,957 | atomics |
| `check_escape.cpp` | 6,694 | escape analysis |
| **Total** | **~59,700** | (+ headers) |

Caveat: the C++ is written with a heavy macro style (`case_ast_node`,
`GB_ASSERT`), so a straight Odin port is likely *not* shorter. Odin's
explicit error handling and lack of templates for the AST union will add code;
on the other hand Odin's `union`, slices and `defer` remove some boilerplate.
Plan for **50-70k lines of Odin** for the finished port.

## 3. The official architecture

### 3.1 Type (`types.cpp`)

One tagged union `Type { TypeKind kind; flags; cached_size; cached_align; union of 37 variants }`.
Interesting properties:

- Types are **canonical**: created through the type table so structurally
  equal types are pointer-equal (`^Type` comparisons are the equality test).
- `Type_Basic` covers every primitive, including *untyped* variants
  (`Basic_UntypedBool/Integer/Float/String/Nil`), which is how literals flow
  through the checker before conversion.
- `Type_Named` wraps a base type and points at its declaring `Entity`; most of
  the language is expressed by wrapping (distinct, enums, structs...).
- Procedures are `Type_Proc { params: ^Type (Tuple), results: ^Type (Tuple) }`
  where tuples hold `Entity_Variable` parameter/result entities (names live on
  entities, not on the type).
- Layout (size/align/offsets) is computed lazily and cached on the type.

### 3.2 Entity (`entity.cpp`)

An `Entity` is any named thing: constant, variable, type name, procedure,
proc group, builtin, import name, library name, nil, label, asm template. Key
fields: `kind`, `flags`, `state` (`Unresolved → InProgress → Resolved`),
`token` (name/position), `scope`, `type`, `identifier` (AST node), `decl_info`,
`parent_proc_decl`, `file`, `pkg`, plus a kind-specific union payload.

The `state` field is what makes Odin order-independent: resolving an entity
walks into its declaration; a second reference either waits (parallel build) or
reports a declaration cycle.

### 3.3 Scope (`checker.hpp`)

`Scope { node; parent; children; index; elements (open-addressed name→Entity);
decl_info; flags; union { pkg; file; procedure_entity } }`
with flags `Pkg`, `Builtin`, `Global`, `File`, `Init`, `Proc`, `Type`,
`ProcSignature`, `ReadOnly`, `ContextDefined`, `HasBeenImported`.
File scopes are the importable unit; procedure scopes nest under them.

### 3.4 Context and driver

- `DeclInfo` links a declaration node to its scope, type/init expr, attributes,
  proc literal and dependency set.
- `Operand` is the result of `check_expr`: `{mode: AddressingMode, type,
  value: ExactValue, expr, builtin_id, proc_group}`. `AddressingMode`
  (`Value`, `Variable`, `Constant`, `Type`, `Builtin`, `ProcGroup`,
  `OptionalOk`, ...) is how the checker distinguishes rvalues, lvalues, type
  operands and builtins.
- `CheckerContext` is the per-check state: current pkg/file/scope/decl, type
  hint, proc context, `in_defer`, `stmt_flags`, polymorphism flags.
- `CheckerInfo`/`Checker` own the whole-program symbol information, entity
  queues, type-info requests and the work queues.

### 3.5 Phases (`check_parsed_files`, checker.cpp:8186)

1. Map files/packages to scopes; set up init/runtime packages.
2. Import entities (`check_import_entities`) - build import scopes.
3. Correct type aliases; add entities from files (`check_add_entities_from_files`)
   - this is the declaration collection (`check_collect_value_decl`,
   `check_collect_entities`).
4. Export entities; scopes become read-only.
5. Check all global entities (`check_entity_decl` dispatch, lazy + cycle
   detection): type names, constants, globals, procedures, proc groups.
6. Check file-scope directives.
7. Check procedure bodies (`check_procedure_bodies`): each procedure body is
   checked once, specializing polymorphic procs on demand.
8. Check deferred procedures, objc providers.
9. Scope usage vetting (unused variables...), type/inline cycle checks,
   global init order graph, minimum dependency set, entry point.

### 3.6 Expression/statement/type checking

`check_expr` / `check_expr_base` (check_expr.cpp) dispatch on AST kind; the
type checker (`check_type_expr`) and statement checker (`check_stmt`) are
mutually recursive with it (a proc literal in an expression contains
statements; a `when` statement contains declarations; a type expression is an
expression in operand position). **The three cannot be sliced by file** - they
must be sliced by AST node kind.

## 4. What the official checker does that our sema does not

Our sema implements a working subset for the language features listed in
`AGENTS.md` (types, constants, globals, procedures, part of overload groups,
part of monomorphization, `when`, unions, matrices, simd, bit sets, parts of
SOA/atomics/intrinsics). Compared with the official checker it does not
implement (by design or by degree):

- the official Entity/Scope/DeclInfo model with per-file scopes, import
  scopes, read-only scopes, `when`-trial entity collection and proc groups as
  first-class entities;
- full polymorphism: `$T` parameters, polymorphic records, specialization
  caching and de-duplication, parametric type instantiation as the official
  checker does it;
- full overload resolution/scoring across procedure groups;
- the complete expression surface (implicit selectors, ternary, matrix
  indexing/swizzles, type assertions, `or_else`/`or_return` in all positions,
  compound literals in all forms, full conversion matrix, untyped-expression
  bookkeeping);
- the complete type surface (maps, bit fields, generic types, enum arrays,
  `#soa`, matrix, simd, poly records...);
- builtins and intrinsics parity (`check_builtin.cpp` alone is 9.3k lines);
- `context` semantics, `@init`/`@fini` ordering, entry-point selection;
- vetting (unused variables, shadowing), escape analysis, atomics, inline asm
  templates, Objective-C interop;
- runtime type-info generation, minimum dependency set and global init order;
- exact compile-time arithmetic at official parity (big integers/rationals).

## 5. Mapping onto parser2's AST

`src/parser2` already produces a generic `Node` mirroring the official `Ast`
(one tagged struct; currently 100% accept rate on the official corpus per
`tools/parser2_diff.sh`). This is the right input: the official checker is
written against exactly that shape.

Two gaps must be solved by sema2:

1. **AST annotations.** The official AST carries checker state: `Ast.tav`
   (Type/Value/AddressingMode on every expression), `Ast_Ident.entity`, and
   `Ast.state_flags`. `parser2.Node` has no such fields (and must not import
   sema2 - that would be an import cycle, since the checker imports the AST).
   First slice: sema2 keeps *side tables* keyed by `^parser2.Node`
   (`Checker.expr_info`). Later: either grow `parser2.Node` with opaque
   `rawptr` slots (mirroring the official layout, at the cost of type safety),
   or move `Node` into a shared `ast2` package that both parser2 and sema2
   import and that declares its own minimal forward types. Recommendation:
   keep side tables until profiling shows them hot; the official checker uses
   inline fields mostly for iteration and cache locality.
2. **Tokens/positions.** `parser2.Node` keeps `begin`/`end` byte offsets and
   `text` for identifiers/literals, which is enough for diagnostics
   (`diag.add(pos, ...)`) and entity names; sema2 does not need the full token
   stream.

Entity names come from `Ident.text`; type expressions are the same node kinds
(`Pointer_Type`, `Proc_Type`, `Field_List`, `Field`, ...); declarations are
`Value_Decl` nodes (`list` = names, `a` = type expr, `list2` = init values,
`is_mutable`); procedure bodies are `Proc_Lit.a/b` = type/body.

## 6. Dependency ordering

Strictly bottom-up, because the official checker is one giant mutually
recursive unit and we need working compilable slices:

1. **Infrastructure**: `types` (canonical Type subset + layout), `entity`,
   `scope`, `decl_info`, `operand`, `checker context`, diagnostics,
   exact values.
2. **`check_type`**: type expressions over parser2 nodes (structs, enums,
   pointers, procs, arrays, slices...). Needed by everything else.
3. **`check_decl`**: entity declaration dispatch (constants, type names,
   globals, procs, proc groups), signature comparison, cycle detection.
4. **`check_expr`**: expression dispatch, conversions, calls, overload
   resolution, polymorphic instantiation.
5. **`check_stmt`**: statements, blocks, control flow, defer, when, for,
   switch, using.
6. **`check_builtin`**: builtins and intrinsics (can trail; needed for stdlib).
7. **Runtime/stdlib tail**: type info, init order, minimum dependency set,
   vetting; then asm/atomics/escape (each is its own 2-7k line project).

Because 2-4 are mutually recursive, each slice should add a set of node kinds
together (e.g. "idents, literals, unary/binary arithmetic" across type/expr/
stmt) with tests, rather than porting one C++ file completely.

## 7. Risk list

- **Polymorphism** (highest): `$` parameters, polymorphic records, specialization
  recursion, caching and identity. Spread through check_type/check_expr/
  check_decl/checker.cpp.
- **Overloading / proc groups**: scoring, ambiguity, defaults, variadic,
  overloaded types. Deep in check_expr + signature comparison.
- **`context` semantics**: implicit parameter, `context` types, scopes
  (`ContextDefined`), used by stdlib heavily.
- **`when` conditions and global `when` trials**: entities from untaken
  branches must not leak; affects collection order.
- **Builtins/intrinsics** (9.3k lines + runtime hooks): needed for stdlib;
  table-driven, lower risk per item, but a long tail.
- **Exact values**: big integer/rational arithmetic, float exactness, compound
  values, `transmute`, constant procedures.
- **Entity graph / init order / min dependency set**: subtle and needed for
  correct globals; can be simplified initially (sequential order) but must be
  revisited.
- **Escape analysis, atomics, inline asm**: separate large subprojects; inline
  asm also needs the asm IR agreement with the backend.
- **Vetting/flags** (`-vet`): behavior visible in tests; low risk, late.
- **ObjC interop**: platform-specific; can be deferred indefinitely on Linux.
- **Performance**: the official checker is heavily optimized (custom hash
  maps, interning, atomics, parallel entity graph). A straightforward Odin
  port will be slower; compile speed is odinc's primary feature, so profiling
  and data-structure choices matter early (arena allocation, interned strings,
  open-addressed scope maps).

## 8. Effort estimate

Counting a "slice" as a self-contained feature landing with tests (like this
one), assuming a capable agent working continuously:

| Area | Slices | Notes |
|---|---:|---|
| Types + exact values + entity/scope/decl infra | 8-12 | layout, canonicalization, exact arithmetic grows over time |
| check_type (all type expressions) | 8-12 | structs/unions/enums first, then map/SOA/matrix/simd/generic |
| check_decl (entity declarations) | 5-8 | constants, type names, globals, proc signatures, groups |
| check_expr (core) | 10-15 | operands/conversions/calls/selectors/literals |
| Polymorphism + overload resolution | 4-8 | the hardest part |
| check_stmt | 4-6 | |
| builtins/intrinsics | 6-10 | long tail, table-driven |
| Type info / init order / min deps / vetting | 3-5 | |
| asm templates, atomics, escape analysis | 6-10 | optional for a first usable checker |
| **Total** | **~55-85** | parity; a "usable on small programs" milestone is ~15-25 |

Rough wall-clock for one experienced developer: **4-8 months** to parity with
the official checker's core, longer including asm/escape/atomics and
performance tuning.

## 9. Skeleton design (deferred, not implemented)

The planned first slice (`src/sema2/`, not wired into the pipeline) was:

- `types.odin` - `Type` with a `Type_Kind` subset (`Invalid`, `Basic`,
  `Named`, `Pointer`, `Proc`, `Tuple`) mirroring the official variant names,
  `Basic_Kind` subset, a `Type_Table` owning the basic types
  (`int`, `bool`, `string`, untyped variants) and constructors for pointer,
  proc, tuple and named types.
- `entity.odin` - `Entity` with the official kind/flag/state model and a
  payload union subset (`Constant`, `Variable`, `Type_Name`, `Procedure`,
  `Proc_Group`, `Builtin`), plus the official-style allocators.
- `scope.odin` - `Scope` with parent chain, name→entity map, official
  `Scope_Flag` bitset, `scope_insert`/`scope_lookup`/`scope_open`/
  `scope_close`.
- `checker.odin` - `Decl_Info`, `Checker_Info`, `Checker_Context`, `Checker`,
  `Operand`/`Expr_Info` side table and a driver `check_parsed_files` that
  creates init/file/package/universe scopes, collects entities from
  `parser2.File.decls`, checks all global entities, then checks procedure
  bodies.
- `check_decl.odin` - `check_collect_value_decl`, `check_entity_decl`,
  `check_const_decl`, `check_type_decl`, `check_global_variable_decl`,
  `check_proc_decl`, `check_proc_body`.
- `check_expr.odin` - `check_expr` for identifiers and basic literals,
  `check_ident`, `default_type`, `convert_to_typed` (untyped int/bool/string to
  matching basic or named types).
- `check_stmt.odin` - `check_stmt` for expression statements and blocks.
- `sema2_test.odin` - unit tests: scope shadowing, basic types, top-level
  entity collection, type alias resolution (`^int`), procedure signatures, and
  expression statements in procedure bodies.

This slice would only prove the data model and driver shape; attributes,
imports, proc groups, aggregates, calls, most statements and diagnostics
parity would all still be missing. It is not implemented: the project lead
deferred the checker port in favour of the parser port.

## 10. Recommended next slices (when the port resumes)

1. **Sema2 slice 2 - struct/enum/array/slice types + compound literals +
   field selection**: `check_type` for `Struct_Type`, `Enum_Type`,
   `Array_Type`, `Dynamic_Array_Type`; `check_expr` for `Compound_Lit`,
   `Selector_Expr`; layout (size/align/offsets) in the type table.
2. **Slice 3 - calls and basic procedure groups**: `Call_Expr`,
   procedure-group entity creation in collection, argument matching, simple
   overload scoring, multi-results.
3. **Slice 4 - statements**: `Assign_Stmt`/`Value_Decl` locals, `if`, `for`,
   `return`, `switch`; scope open/close parity.
4. **Slice 5 - untyped bookkeeping and conversions**: the official
   `untyped` map, `convert_to_typed`, `check_is_expressible`, exact value
   arithmetic (start with integers, then floats/strings).
5. **Slice 6 - `when` statements and global `when` trials**; then imports and
   foreign blocks; then polymorphism, in its own multi-slice project.
