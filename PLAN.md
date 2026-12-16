# odinc — a fast Odin compiler in Odin with its own native backend

**Goal:** an independent Odin compiler, written in Odin, that compiles Odin source
directly to native x86-64 machine code and executables without LLVM, an external
assembler, or a C compiler. **Compile-and-link speed is the primary feature.**
Quality of generated code is secondary.

**Code-generation end state (long-term):** build our own fast optimizing backend
in the spirit of [QBE](https://c9x.me/compile/) — a compact SSA/CFG IR with
linear-scan register allocation, spilling, instruction selection, and cheap
optimization passes (constant folding, copy propagation, DCE) that still compiles
quickly. The current direct stack-machine x86-64 emitter remains the bootstrap
and self-hosting baseline; the QBE-class backend is the intended end state once
it beats the direct path on generated-code and runtime benchmarks without giving
up our compile-speed contract.

Reference compiler for language semantics: official Odin `dev-2026-12:2666f9c85`
(source and tests at `/home/yuzer/code/odin`). It is an oracle for behavior, not a
code-generation model.

## Current status

Update (2026-12-16): the direct x86-64 emitter, built-in static/dynamic linkers,
whole-program cache, incremental daemon, and self-hosted stage builds are
working; the e2e suite is at 400 passing cases and differential stdlib checks
cover fmt/strconv/reflect/json, math/time/sort/os/encoding, and a broad set of
`core:crypto` algorithms. Long-term backend work is tracked by M8 below: a
QBE-class optimizing IR/codegen backend owned by this project.

Update (historical): M4 core frontier is nearly complete. `base:runtime`, `core:mem`,
`core:io`, `core:slice`, `core:strings`, `core:bytes`, `core:os`, `core:sys/posix`,
`core:math`, `core:strconv`, `core:time`, `core:sync`, `core:unicode/utf8` and
`core:container/queue` all compile with 0 checker errors and their binaries run.
`core:fmt` compiles with 0 errors; `fmt.println`/`io.Writer` runtime output is
still broken (assert/segfault in the indirect stream-call chain). `@init`/`@fini`
procedures now run at startup/exit. M6 self-hosting: `odinc` parses its entire
own source tree and semantic registration now completes for all packages
including `core:testing`/`chan` aliases, but the full self-build crashes
(segfault) inside sema at scale — latent heap-corruption bugs in the checker
(dangling slice-element pointers across type-resolution appends) exposed only
by loading the compiler's own large source tree. Smaller imports of the
compiler's packages (e.g. `src/sema` alone) also crash intermittently. Full `context` struct semantics (real multi-field
`Context` value passed by value) remains the main known limitation behind the
fmt runtime issues.

The working tree contains the M0 skeleton through a growing M3/M4/M5 vertical slice:

- x86-64 encoder, ELF64 executable writer, ELF64 relocatable object writer, and
  **built-in static and dynamic linkers**. Static path: no foreign declarations,
  freestanding `_start`, PC32 resolution, direct ELF output. Dynamic path:
  `PT_INTERP`/`PT_DYNAMIC`, SysV hash, dynsym/dynstr, PLT/GOT, eager JUMP_SLOT
  relocations, multiple `DT_NEEDED` shared libraries from `foreign import` specs,
  crt1-style `_start` calling `__libc_start_main`; no `ld`, C compiler, or other
  tool subprocess is used. Both static and libc-using builds succeed with
  `PATH=/nonexistent`.
- Type table (`src/types/`): primitives (including 1-byte `u8`, `f32`, `f64`),
  interned pointers/arrays/slices, strings, structs with field offsets/alignment
  and DFS layout, by-value cycle detection.
- Lexer, parser, semantic checker, and direct x86-64 emitter for:
  - procedures in any order, calls, recursion, mutual recursion;
  - `int` (signed 64), fixed-width signed/unsigned integer types
    `i8`/`i16`/`i32`/`i64` and `u8`/`u16`/`u32`/`u64` (signed/unsigned arithmetic,
    division, comparisons, wrapping, conversions, temporaries `uint`/`byte`/`rune`/
    `uintptr` aliases), `f32`, `f64`
    (SSE scalar arithmetic/comparisons, literals, globals and aggregate leaves),
    `bool` (1-byte ABI-compatible layout), `cstring`, `string`, pointers `^T`,
    slices `[]T`, arrays `[N]T`, structs, and void; SysV AMD64 argument classification: six integer registers
    plus eight XMM registers, then stack-passed arguments (string/slice and small
    aggregates consume two/one integer words or move wholly to the stack if they
    do not fit; large structs/arrays are stack-passed and large returns use a
    hidden `rdi` result pointer); aggregate returns up to 16 bytes in `rax:rdx`,
    floats return in `xmm0`;
  - package-level constants (lazy evaluation, forward refs, cycles, folding) and
    variables (initialized `.data`; int/bool/u8/f32/f64 and struct/array constant
    initializers direct; aggregate globals with string/cstring leaves, pointer
    globals/fields to global lvalues with forward refs, and slice globals over
    global arrays with constant bounds via runtime/PC32 initializers; RIP-relative
    access; local shadowing);
  - pointers, address-of/dereference, pointer equality, general lvalue assignment,
    compound assignment evaluating target address once;
  - distinct type declarations `Meters :: distinct int` with explicit
    conversions, underlying layout/operators, literal coercion, and struct/package
    support;
  - multi-pointers `[^]T` (raw without-length element pointer, indexing without
    upper length bound, `&elem` coercion, nil support);
  - `or_return` postfix on calls (single-error statement form and multi-return
    assignment/nested-expression form, bool inverted-ok semantics, nil/zero
    semantics for other types, named-result preservation, defer execution);
  - procedure overload groups (same-name procedures resolved by arity and
    argument-type compatibility scoring, with ambiguity diagnostics);
  - procedure types `proc(...) -> ...` (anonymous and named aliases
    `Op :: proc(...)`), procedure values (direct proc names, foreign procs,
    locals/globals/struct fields/array elements), indirect calls, multi-return
    indirect calls, and nil proc values;
  - enum declarations `E :: enum [Underlying] { A, B = 5 }` with integer
    underlying types, enum member access `E.A`, explicit conversions `E(5)` and
    `int(e)`, enum globals/fields/switches/packages;
  - structs, positional and keyed/partial zero-filled struct literals (`P{x = 1}`),
    `using` value-field promotion (multi-level and through pointers), field
    access/pointer auto-deref, nested aggregates, aggregate copies; arrays
    with literals, indexing, and `len`;
  - real `string` values `{data,len}`, implicit literal-to-cstring conversion,
    `cstring(s)` builtin, `len(string)`, string slicing, string globals, string
    indexing to `u8`, concatenation (`+` runtime via mmap and constant folding),
    content equality/inequality and lexicographic ordered comparisons
    (`< <= > >=`), including in constant expressions;
  - numeric conversion calls (`int(...)`, `i32(...)`, `i64(...)`, `u8(...)`,
    `f32(...)`, `f64(...)`) with wrapping/truncation and constant folding;
  - multiple returns `-> (T1, T2)` and named zero-initialized results
    `-> (a, b: T)` with tuple returns, bare named returns, multi-assignment
    `a, b := f()`/`a, b = f()`, multi-expression swap assignment, `return f()`
    spread, and hidden out-pointer ABI;
  - compile-time type query builtins `size_of(T)`, `align_of(T)`, and
    `offset_of(T, field)` usable in expressions and constants;
  - runtime `assert(cond[, "message"])` and `panic("message")` builtins writing
    diagnostics to stderr and exiting with status 1;
  - scalar `transmute(T, x)` bit-reinterpretation for same-size scalar types;
  - slices from arrays/strings/slices (`s[lo:hi]`, `s[lo:]`, `s[:hi]`, `s[:]`),
    slice indexing/mutation, slices of structs, slices as parameters/returns, ABI
    two-word argument/return handling;
  - packages/imports: `import "pkg"` / `import alias "pkg"` with relative file or
    multi-file directory resolution, package-name consistency checking, default
    alias from package name, transitive imports, duplicate/cycle/missing
    diagnostics, qualified calls, constants, globals, types and struct literals,
    package-wide cross-file symbols/imports, and name-mangled flattening into one
    checked program;
  - runtime bounds checks for array/slice/string indexing and slicing (`0 <= low
    <= high <= len`) with a shared failure helper writing to stderr and exiting 1;
  - zero-initialized typed local/global declarations (`x: T`, `a, b: T`) for
    scalars, strings, slices, pointers and aggregates;
  - untyped `nil` literal coercible to pointers, slices, strings and cstrings
    (locals, globals, aggregates, args/returns, assignments, `==`/`!=` nil checks);
  - control flow (`if`, `else if`, `else`, `for` forms including `for i in a..<b`
    and `a..=b` range loops and `for v in arr` / `for i, v in arr` collection
    iteration over arrays/slices/strings, tagged/tagless `switch`
    with multi-value cases/default and `break`, `break`, `continue`, blocks,
    shadowing), `defer` call/block statements with LIFO scope cleanup on
    normal exit/return/break/continue and return-value preservation;
    integer/float arithmetic, bitwise/comparison/logical operators,
    string/character/float literals with escapes, `foreign import` blocks with
    libc and other shared library calls;
  - variadic foreign calls (`proc(format: cstring, args: ..any) ---`) with SysV
    vector-register count in `AL`, `f32`→`f64` vararg promotion, and stack-spilled
    variadic arguments;
  - direct emission with label/call fixups, stack-alignment tracking, lazy frame
    temporaries, prologue frame-size patching.
- `odinc check <file.odin>` frontend-only validation and `tools/bench.sh` repeatable
  hello compile+link benchmark harness are available.
- 87 unit tests and 356 end-to-end compile/run/reject tests pass via
  `./tests/run.sh`, including `PATH=/nonexistent` static and dynamic builds,
  libc `puts`/`strlen`/`strcmp`/`exit`, multi-library dynamic linking
  (`system:m`, `system:pthread`, missing custom sonames), `f32`/`f64` arithmetic,
  parameters, stack arguments, globals, aggregates and foreign `libm` calls
  (`sin`/`pow`/`sqrt`), strings/slices and their ABI, struct/array globals and
  value parameters/returns (including stack-passed args and large hidden-pointer
  returns), string indexing/equality, bounds-check failures (static and dynamic),
  `u8` storage and byte copies, structs, arrays, pointers, constants/globals,
  packages/imports (aliases, multi-file packages, cross-file symbols and imports,
  structs/globals/types, foreign calls in imported packages, missing
  imports/members, name mismatches and cycles, per-file parse diagnostic paths),
  1-byte bool layout, variadic `printf` calls with `f32` promotion, keyed/partial
  struct literals, ordered string comparisons, numeric conversions, SysV SSE
  aggregate parameter/return classification, defer ordering/return/loop tests,
  type query intrinsics, string concatenation (static and printf/dynamic),
  aggregate string/cstring globals, pointer globals/fields, slice globals,
  multiple/named returns, tagged/tagless switches, assert/panic runtime failures,
  zero-initialized declarations, nil literals/nil comparisons, transmute builtin,
  `using` field promotion, range/collection loops, enums/distinct types,
  fixed-width integer types, procedure types/values and indirect calls, when/if/
  switch init statements, using statements, or_return/or_break/or_continue/or_else,
  blank identifiers, typeid/typeid_of, rawptr, and loader rejection of unresolved
  symbols.
- Temporary limitations: 32-byte foreign SIMD arguments use stack passing
  without 16/32-byte slot alignment guarantees; array literals
  are positional; slice global bases must be global arrays (not locals/slices) with
  compile-time bounds; pointer initializers must be `&` global lvalues; string
  concatenation allocations use raw `mmap` with no deallocation and no mmap failure
  handling; loader/import/parse diagnostics carry per-file locations, while sema
  diagnostics from flattened imported AST nodes still use local offsets; dynamic
  images use one RWX `PT_LOAD` segment; shared-library lookup relies on the system
  dynamic loader and a small `system:*` soname map; the static linker lays out
  text/rodata/data segments on consecutive page boundaries for programs of any
  size.
- `main :: proc()` exits 0; `main :: proc() -> int` remains a temporary extension
  whose return value becomes the exit status.

Next up: SSE/SIMD vectors, method-like/parser surface, remaining runtime
intrinsics, and then official runtime/core work.

## Non-negotiable constraints

- **No LLVM.** Not at build time, not at run time, not as an optional first backend.
- **No SSA, no global IR, no optimizer pipeline in v1.** Checked code is emitted to
  machine code directly; there is no intermediate representation that survives a
  procedure. **Later note:** a MIR/SSA/optimizer pipeline will probably be needed
  eventually for runtime performance. Keep the direct emitter isolated so an optional
  optimized path can be added behind a flag without slowing the default path. Do not
  build it now.
- **No external assembler or C compiler in the normal pipeline.** System `ld`/`lld`
  is allowed only as a temporary linker during bring-up; the built-in linker replaces
  it.
- **Linux x86-64 first.** Windows x64 and ARM64 come only after real programs and
  self-hosting work.
- **Unmodified official runtime/core.** Do not build a parallel Odin standard
  library. A tiny embedded startup stub is used only until the official runtime works.
- **Correct before clever.** The backend uses a simple stack-machine value model.
  Runtime speed can be improved later with local peepholes, not by adding an
  optimizer to the critical path.

Not in scope for v1: DWARF-quality debug info, IDE/LSP, formatter, package manager,
aggressive optimization, bug-for-bug diagnostic compatibility.

## What "fast" means

Optimize **end-to-end wall time** for `odinc build`, not just frontend time.
Measure separately:

1. compile-only (source to relocatable object, no link);
2. compile+link (normal build);
3. incremental edit-build of a medium multi-package program;
4. full self-build.

Design rules that protect speed:

- **Demand-driven compilation.** Only parse/check/emit packages, procedures, and
  polymorphic specializations that are reachable from the roots. Unused procedures
  are never emitted. Declaration signatures and types are resolved lazily.
- **One semantic check per procedure, one emission per procedure.** No repeated
  whole-program passes, no fixpoint re-checking of bodies, no late generic
  re-analysis. Memoize constants, declarations, and specializations.
- **Direct emission.** While a checked procedure is walked, backend calls append bytes
  to section buffers and fixups to small arrays. Labels and relocations are patched
  once, not run through an IR or pass manager.
- **No per-compilation toolchain subprocesses.** A 20 ms `ld` invocation can be
  larger than the whole compile. The built-in linker is therefore part of the main
  project, not a cosmetic extra.
- **Do not compile the standard library on every build.** After correctness, cache
  compiled runtime/core objects keyed by compiler build, target, build flags, and
  source hashes. Generic/core code that must be specialized per program is still
  compiled as needed.
- **Lazy metadata.** No debug info by default. Generate type information, reflection
  data, and tables only when the program uses them.
- **Low-overhead data structures.** Arena allocation, interned identifiers, slices
  instead of hash maps in hot paths, open-addressed tables for symbol lookup, and no
  copying of parsed ASTs.
- **Single-threaded first.** Parallel proc emission is added only if profiles justify
  it, and must produce deterministic output.

Budgets are set from measured baselines, not guessed up front. Initial targets to
validate at M3: compile-only `hello world` in single-digit milliseconds; full
compile+link in tens of milliseconds. Tighten or adjust once real measurements exist,
then enforce them as regression tests.

## Architecture

```
cmd/odinc/                 CLI entry point
src/
  source/                  file loading, positions, diagnostics
  types/                   canonical type table and layout
  lexer/
  ast/                     syntax tree
  parser/                  recursive descent + error recovery
  sema/                    packages, entities, types, layout, constants, when,
                           overload resolution, monomorphization, checked bodies
  codegen/x64/             instruction encoder, procedure emitter,
                           SysV AMD64 ABI, Odin runtime hooks, inline asm later
  object/                  sections, symbols, relocations, ELF64 writer
  linker/                  built-in linker (static first, then dynamic libc)
  packages/               import loading, name mangling, and AST flattening
  driver/                  build graph, target selection, cache, link invocation
tests/
  unit/                    encoder bytes, layout, constant eval, parser
  conformance/             differential tests against the official compiler
tools/                     conformance runner, benchmarks
```

### Pipeline

```
source files
  -> lexer/parser -> AST
  -> declaration collection: package graph, signatures, top-level names
  -> reachable procedures only:
       check body -> procedure-local checked tree
       emit directly -> x86-64 bytes + labels/fixups/relocations
       discard checked tree
  -> section buffers + symbol table + relocations
  -> ELF64 relocatable object
  -> built-in linker (or system ld during bring-up) -> executable
```

In the default v1 pipeline there is **no whole-program HIR, no MIR, no SSA, and no
optimization pass**. A future optional MIR/SSA/optimizer path is noted above, but it is
not part of the critical path. A procedure-local checked tree is the last representation before machine code; it is
kept small, used once, and discarded. A checked procedure is never revisited except
to patch fixups. Generic code is checked and emitted once per specialization.

### Frontend (still multi-phase, but only where Odin requires it)

Odin declarations are order-independent, imports cross packages, and constants and
`when` affect what code exists, so a literal single-pass TCC frontend is not possible.
The fast equivalent is lazy, demand-driven analysis:

1. Parse each reachable file once.
2. Collect package-level declarations and signatures without checking bodies.
3. When a root (normally `main`, exported procedures, or tests) is requested, check
   its body; resolve referenced declarations on demand in dependency order, caching
   each result and rejecting cycles.
4. Emit a procedure as soon as its body is checked. Calls to not-yet-checked
   procedures use a symbol relocation; the callee is queued for checking/emission and
   patched in the symbol table, never by rewriting call sites.

The semantic checker must cover exact constant arithmetic, `when`, builtins,
coercions, procedure groups/overload resolution, `using`, and monomorphization
before codegen needs them. Layout is computed by one shared layout module used by both
semantics and the backend.

## Native backend design (x86-64, TCC-style)

### 1. Instruction encoder

A hand-written x86-64 machine-code emitter, not a text assembler. It exposes typed
operations (for example `mov`, `add`, `cmp`, `jcc`, `call`, `movss`, `cvtsi2sd`)
over registers, memory operands, immediates, and labels.

- Central handling of REX, ModRM/SIB, displacement sizes, immediate sizes, operand
  size prefixes, SSE prefixes, and high-register encodings.
- Labels and branches emit fixups; short/near jump relaxation is not needed at first
  (always emit rel32 for forward branches) so procedures are emitted in one pass.
- Unit tests assert exact byte sequences; `objdump`/`llvm-objdump` may be used in
  tests only as an independent decoder, never in the compiler.
- Supports integer, SSE scalar floating point, and the instructions required by
  atomics and compiler intrinsics as those features arrive.

### 2. Procedure emitter

A simple, deterministic stack-machine code generator:

- Every expression produces its result in a canonical location (integer in `rax`,
  float in `xmm0`, aggregates by address); subexpressions that would clobber it are
  spilled to fixed stack slots.
- A small set of scratch registers (`rax`, `rcx`, `rdx`, `r8`–`r11`, `xmm0`–`xmm3`)
  is used without a register allocator. Locals live in frame slots assigned while
  emitting; the prologue frame size is patched after the body is complete.
- Calls flush live temporaries, evaluate arguments into ABI locations, call, and
  reload. This produces correct if unoptimized code and keeps the emitter small.
- Cheap local improvements (skip redundant load-after-store, direct use of a known
  slot, constant materialization without a spill) are allowed only when they do not
  add a pass. A peephole pass is optional and must be justified by measurements.

### 3. Odin lowering inside the emitter

These are handled while walking each checked procedure; no separate lowering IR:

- `defer`: scope cleanup stack emitted on return, break, continue, and block exit.
- Multiple returns, named results, tuples: result slots plus ABI-aware return/out
  parameters.
- `or_return` / `or_else`, optional and error-result patterns, procedure values,
  method-like calls, implicit `context`.
- Bounds checks, overflow/divide checks, `assert`, and panics: compare/branch to
  runtime hook symbols; disabled or simplified under relevant build flags.
- Aggregate copies, zero initialization, compound assignment, short-circuit logic,
  switches, and conversions.
- Intrinsics and runtime hooks used by `base:runtime` and `core:*` (atomics, fences,
  type/reflection queries, 128-bit helpers, later SIMD).

Feature completeness is driven by what unmodified core actually requires, in
dependency order.

### 4. ABI and calls

A separate ABI module decides argument locations and return lowering; the emitter
encodes them.

- System V AMD64 first: INTEGER/SSE registers, stack arguments, 16-byte stack
  alignment, aggregates by value, hidden return pointers, C variadics, `cstring`.
- Foreign blocks, exported procedures, callbacks, and procedure types with explicit
  calling conventions must be ABI-correct because libc, vendor libraries, and the
  official runtime observe them.
- Odin's implicit `context` and internal call details must match wherever unmodified
  runtime code, inline assembly, or callbacks can observe them. Mirror the official
  conventions at those boundaries; do not invent incompatible ones.

### 5. Object output, startup, and linking

- Emit ELF64 relocatable objects directly from in-memory section buffers: `.text`,
  `.rodata`, `.data`, symbols, and x86-64 relocations (`R_X86_64_PC32`,
  `PLT32`, `64`, `32S`, etc. as needed).
- Bring-up path: system `ld` or `lld` invoked directly (never through a C compiler
  driver). First executable uses an embedded freestanding startup stub and raw
  `write`/`exit` syscalls. Once foreign libc calls work, link with the normal C
  runtime/startup files; eventually the official Odin startup/runtime replaces the
  stub.
- Built-in linker for the default path:
  1. static/freestanding: resolve our objects, lay out PT_LOAD segments, emit an ELF
     executable with no external tool;
  2. archive/core objects: pull in needed members and apply relocations;
  3. dynamic executables: resolve symbols against libc and foreign shared libraries,
     emit PLT/GOT and dynamic tables so normal Odin programs need no `ld`.
  System `ld` remains an explicit fallback until the built-in linker covers every
  supported link mode.
- Debugging starts with symbols and optional source-line maps we control. Full DWARF
  generation is a later feature; no debug info is emitted by default.

## Milestones

### M0 — Skeleton, oracle, and benchmark harness

- Repo skeleton, build with official Odin, `odinc version`.
- Conformance runner comparing `odinc` with the reference compiler on accept/reject
  and runtime stdout/stderr/exit code. Normalize paths/addresses/timing.
- Benchmark harness with fixed workloads and repeatable timing. Record the official
  compiler as an external baseline, not as a target for output parity.
- Small tier-0 suite and a fast single-test workflow.

**Exit:** one command builds the stub; harness and benchmarks run; no backend needed.

### M1 — Lexer and full-surface parser

- Source positions, UTF-8 identifiers, all literal forms, comments, attributes,
  foreign blocks, inline asm parsed as opaque syntax.
- Error recovery and located diagnostics; AST dump for debugging.
- Parse coverage report over the official test tree.

**Exit:** every positive-language file in the official corpus parses; malformed input
never crashes the compiler.

### M2 — Package model and semantic checker

Build in dependency order:

1. Packages/imports, declaration collection, forward references, cycle detection.
2. Types and one shared layout engine: integers/floats, booleans, strings, pointers,
   slices, arrays, structs, unions/enums, tuples/multiple results, procedures,
   `distinct`, `using`, packed structs.
3. Exact constants, untyped coercion, `when`, compile-time builtins.
4. Bodies, conversions, procedure groups and overload resolution, parametric
   polymorphism with cached monomorphization.
5. `defer`, `or_return`/`or_else`, `context`, procedure values, iterators, intrinsics.

Emit typed, fully resolved procedure-local trees only for procedures the driver
requests. Unsupported constructs produce a clear diagnostic at a source location.

**Exit:** `odinc check` agrees with the reference compiler on a curated accept/reject
corpus; layout and constant probes agree on values. Benchmarks show checking time is
dominated by real work, not repeated passes.

### M3 — Native x86-64 backend, ELF output, first real executables

This is the highest-risk milestone; de-risk it early with a spike in parallel with
M1/M2: hard-code emission of one tiny procedure through the encoder, ELF writer, and
linker, and run it.

- Instruction encoder with byte-exact tests; procedure emitter with the stack-machine
  model; section/symbol/relocation tables; ELF64 writer.
- Bring-up linker via system `ld`/`lld`; embedded startup stub; freestanding syscall
  output and exit.
- Then connect checker to emitter: exit codes, arithmetic, branches/loops, internal
  calls, locals, pointers, structs, arrays, strings, slices, procedure values,
  multiple returns, `defer`, checks/panics.
- Foreign libc call path and dynamic linking through system linker.
- First simple benchmark: hello-world compile-only and compile+link.

**Exit:** curated programs compile through `odinc` and match reference observable
behavior on Linux x86-64; encoder tests pass; compile-only hello meets the initial
single-digit-millisecond target or the target is explicitly revised with data.

### M4 — Official runtime and core compatibility

- Implement the ABI and intrinsic surface required to compile unmodified official
  `base:runtime` and a growing set of `core:*` packages: `fmt`, `os`, `strings`,
  `strconv`, `slice`, `mem`, `math`, `testing`, then the rest.
- Add atomics, floating-point conversions, 128-bit helpers, minimal inline `asm`
  support required by official runtime/SIMD files, and missing runtime hooks.
- Replace the temporary startup stub with the official startup/runtime path.
- Add `odinc test`; make a large, tracked subset of the official tests runnable
  differentially.

**Exit:** ordinary multi-package programs using official core build and behave like
reference output on Linux x86-64. Profiles identify compile-time hotspots.

### M5 — Speed hardening and built-in linker

- Built-in ELF linker: static/freestanding first, then core/runtime archives, then
  dynamic libc/foreign shared libraries. Keep `-linker:system` as fallback/debug.
- Runtime/core object cache keyed by compiler hash, target, flags, and source hashes.
  First build pays; edit-build reuses unchanged standard-library code.
- Eliminate measured hot spots in lexing, parsing, type lookup, and symbol lookup;
  add no speculative optimization passes.
- Publish benchmark budgets for hello-world compile-only, compile+link, medium
  program rebuild, and self-build. Gate PRs on significant regressions.
- Optional low-risk peepholes only if runtime benchmarks warrant them.

**Exit:** default Linux build runs with no external linker or LLVM tools; benchmark
targets are enforced; the compiler is measurably fast relative to its recorded
baseline and the reference LLVM compiler on the same workloads.

### M6 — Self-hosting

- Restrict compiler source to a tracked **bootstrap subset** that `odinc` handles.
- stage0 = official Odin builds `odinc`; stage1 = stage0-built compiler compiles the
  source; stage2 = stage1-built compiler compiles it again.
- Run conformance with stage1 and stage2; compare behavior, and bytes where output is
  deterministic.
- The official compiler stays available only as an oracle; `odinc` must never invoke
  or depend on it at runtime.

**Exit:** `odinc` builds itself, and the self-built compiler passes the active
conformance gate with no LLVM or official compiler in the process.

### M7 — Parity and breadth

Ongoing, driven by the conformance dashboard:

- Remaining language features, full inline `asm` support, compile-time `#run`
  (a small interpreter/JIT using our own backend), SIMD, full core/vendor coverage.
- Better generated code only where benchmarks justify it: cheap peepholes now;
  the long-term path is the QBE-class optimizing backend in M8. The direct path
  remains the bootstrap/self-hosting fallback, and the optimized path must never be
  a prerequisite for compiling or self-hosting until it is proven faster and stable.
- Additional targets: Windows x64 (different ABI, PE/COFF object writer and linker),
  ARM64 Linux (new encoder/emitter and ELF machine support), then others on demand.
- Debug info (own line-table format, optional DWARF), build modes, library outputs,
  cross-compilation.
- `#run` and compile-time execution are intentionally late: they are not needed to
  run ordinary programs or self-host.

### M8 — QBE-class optimizing codegen (long-term end goal)

- Build our own fast, compact optimizing backend inspired by
  [QBE](https://c9x.me/compile/), in Odin and without external tools: a small
  typed SSA/CFG IR, target instruction selection, linear-scan register allocation
  with spilling, ABI/call lowering, and inexpensive optimization passes
  (constant folding/propagation, copy elision, dead-code elimination, simple
  block cleanup).
- Target x86-64 first, then share the IR with additional targets. Keep the
  existing direct stack emitter as the bootstrap and self-host fallback and for
  differential verification.
- Gate the QBE-class backend on output equivalence, correctness suites, and
  benchmarks: switch it to the default only when it improves generated code and
  runtime without violating compile-speed budgets. Do not let optimizer
  complexity block stdlib parity or self-hosting.

**Exit:** `odinc` can lower its checked IR through its own QBE-class backend,
produces faster/smaller code than the direct emitter on agreed benchmarks,
compiles itself with that backend, and keeps all conformance/self-host tests
green with no external assembler, compiler, or LLVM.

## Testing strategy

- **Encoder unit tests:** expected bytes for every instruction form and tricky
  encodings; independent disassembly in tests; randomized/structured operand tests.
- **ABI probes:** programs print `size_of`, `align_of`, `offset_of`, and call C/foreign
  functions with scalar, aggregate, and variadic arguments; compare with the reference
  compiler.
- **Differential conformance:** negative programs must both reject; positive programs
  must both compile and agree on exit code/stdout/stderr. Messages are not compared.
- **Runtime tests run the emitted binary** before and after linking, and test both
  `ld` fallback and built-in linker output.
- **Tiers:** smoke (<30 s, every edit), PR (minutes), nightly (broad official suite,
  self-host, benchmarks). Known failures are quarantined by name, never silently
  skipped.
- **Bugs:** every semantic or encoding bug gets a minimized test; backend tests also
  cover exact byte/fixup behavior where practical.

## Effort estimate

For one experienced developer full-time, order-of-magnitude only:

| Stage | Rough time |
|---|---|
| M0–M3: parser, checker, working native compiler | 3–5 months |
| M4: official runtime/core compatibility | 3–5 additional months |
| M5–M6: built-in linker, speed work, self-hosting | 2–4 additional months |
| M7: broad parity and additional targets | ongoing, multi-year |

The hand-written backend increases correctness risk compared with an LLVM glue
backend, especially ABI and instruction encoding. Byte-level encoder tests, ABI
probes, and the early hand-emitted spike are the main mitigations. Re-estimate after
M3 and again after M4.

## Immediate next steps

1. Accept the speed contract: unoptimized but correct machine code, simple stack
   value model, no IR/optimizer, built-in linker as a required milestone.
2. Build M0: conformance runner and benchmark harness.
3. Start the backend spike immediately: encoder -> ELF writer -> system `ld` ->
   a program that writes "ok" and exits 0, with no parser/checker involved.
4. Start M1's lexer/parser in parallel, targeting the syntax needed by M3 test
   programs while covering the full grammar from the start.
5. Before writing call lowering, build the ABI/layout probe harness so SysV aggregate
   classification and Odin layout can be validated continuously.
