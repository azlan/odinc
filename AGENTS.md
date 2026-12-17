# AGENTS.md — odinc reference for agents

> Agent reference doc for `odinc`. Merged from `README.md` (implemented subset / user-facing surface) and `PLAN.md` (architecture, constraints, milestones). README is for end users later; this file is the canonical working reference. Keep it updated as state moves.
>
> **Goal:** an independent Odin compiler, written in Odin, that compiles Odin source directly to native x86-64 machine code and executables without LLVM, an external assembler, or a C compiler. **Compile-and-link speed is the primary feature.** Quality of generated code is secondary. Long-term codegen end goal: own QBE-class optimizing backend (M8).
>
> **Main purpose — fast code iteration:** `odinc` exists to make the edit → build → run loop as fast as possible (seconds-to-milliseconds feedback while developing). It is **not** the production/release compiler: final release/production binaries are built with the official Odin compiler (LLVM). Therefore runtime performance/size of `odinc`-generated code is not the optimization target — compile-and-link latency, incremental rebuilds, and behavioral correctness (so iteration is trustworthy) are. Do not trade compile speed for generated-code quality; when in doubt, keep the direct emitter simple and fast.
>
> **Session objective:** able to handle all Odin's standard library, then real incremental compilation implementation.
>
> Reference compiler for language semantics: official Odin `dev-2026-12:2666f9c85` (source/tests at `/home/server/code/Odin`). Oracle for behavior, not a code-generation model.

## Quick commands

```sh
./build.sh                                    # official odin build cmd/odinc -o:minimal -> bin/odinc (~1.4s)
./bin/odinc version
ODIN_ROOT=/home/server/code/Odin ODINC_NO_CACHE=1 ./tests/run.sh   # full suite; must stay green
./bin/odinc check <file.odin> [-show-timings]
ODIN_ROOT=/home/server/code/Odin /home/server/code/Odin/odin build <file> -file -out:<bin>  # oracle
```

Perf targets (quiet machine, minimal binary): cold `hello` <100ms, binary <500KB, real incremental `hello.odin` edit <15ms, `odinc check tests/src/bst.odin` under 150ms gate (in `tests/e2e.sh`). Optimize algorithmically; `build.sh` uses `-o:minimal` by user decision — do not rely on `-o:speed`.

Official-test harness (not in repo): `/tmp/opencode/run_off_tests.sh <dir>` regenerates `/tmp/opencode/offtests2/<name>.odin` (oracle vs ours); converter `/tmp/opencode/mk_official_test.py`. Minimized repros: `/tmp/opencode/t_*.odin`.

Self-host fixed-point check (parity = byte-identical stage1 built by itself):
`./bin/odinc build cmd/odinc/main.odin -o /tmp/opencode/odinc_self1` then `/tmp/opencode/odinc_self1 build cmd/odinc/main.odin -o /tmp/opencode/odinc_self2` then `cmp`. Official-LLVM-built stage1 legitimately differs.

Testing: `./tests/run.sh`, differential conformance vs oracle (accept/reject + exit/stdout/stderr; messages not compared), encoder byte tests, ABI probes (`size_of`/`align_of`/`offset_of`). Every bug gets a minimized test. Known failures quarantined by name, never silently skipped.

## Non-negotiable constraints

- **No LLVM in `odinc`.** Not at build time, not at run time, not as an optional first backend. (Production/release builds are explicitly out of `odinc`'s scope — those use the official Odin compiler with LLVM; see Goal.)
- **No external assembler or C compiler in the normal pipeline.** No per-compilation toolchain subprocesses. `PATH=/nonexistent odinc build ...` must succeed (static and dynamic).
- **Linux x86-64 first.** Windows x64 / ARM64 only after real programs + self-hosting.
- **Unmodified official runtime/core.** Do not build a parallel stdlib. Tiny embedded startup stub only until official runtime works.
- **Correct before clever.** Simple stack-machine value model; local peepholes only when justified by measurements. Direct stack emitter stays as bootstrap/self-host fallback; QBE-class backend (M8) is tracked long-term, gated on equivalence + benchmarks, must not block stdlib parity or self-hosting.
- Prefer smaller logical commits; commit from time to time.

Not in scope for v1: DWARF-quality debug info, IDE/LSP, formatter, package manager, aggressive optimization, bug-for-bug diagnostic compatibility. `#run` intentionally late.

## What "fast" means

Optimize **end-to-end wall time** for `odinc build`. Measure: (1) compile-only, (2) compile+link, (3) incremental edit-build, (4) full self-build.

Design rules:
- **Demand-driven:** only parse/check/emit reachable packages/procs/specializations. Unused procs never emitted. Lazily resolve signatures/types.
- **One check + one emission per proc.** No whole-program passes / fixpoint re-checking. Memoize constants, decls, specializations.
- **Direct emission:** checked proc walk appends bytes + fixups; labels/relocations patched once. No IR/pass manager on default path.
- **Built-in linker** (static + dynamic) — no `ld` subprocess cost.
- **Do not recompile stdlib every build.** Cache keyed by compiler fingerprint + flags + source hashes. `odinc check` fast path: `reachable_only=true`; stdlib-only body skip via `ast.Proc.is_stdlib`, validated cache keyed by compiler fingerprint + `loaded.imports_fp`; invalidate on edit; local imported package bodies still validated.
- **Lazy metadata:** no debug info by default; type/reflect data only when used.
- **Low-overhead structures:** arena allocation, interned ids, slices over hash maps in hot paths, open-addressed symbol tables, no AST copying.
- **Deterministic output** required if parallelism added.

Budgets from measured baselines; enforce as regression tests (see e2e gates).

## Current status (agent-maintained snapshot)

- Direct x86-64 emitter, built-in static/dynamic linkers, whole-program cache, incremental daemon, and self-hosted stage builds working. E2E suite green (459 cases at last full green run); differential stdlib checks cover fmt/strconv/json/strings/bytes/ini/uuid/sort/crypto and many others (see Remaining audit below).
- Self-host parity = fixed point byte-identical (re-verified after nested-seed + #hash + simd/slice-const work: self1/self2 `cmp` identical; self-built compiler passes xxhash/unique minimals).
- Minimal-binary perf: enums 40→2ms, const_eval 23→5ms, globals 22→5ms, discover 42→20–30ms; bst check best ~126ms (gate 150ms; noisy on loaded machines). Recent timing work cut ast_reach 16.6→8.2ms, packed lexer Token, trimmed the unused-const validation tail 11.5→2.9ms. Phases approx: discover 25–30ms, parse 20–26ms wall (lex+parse CPU ~340ms across pool), rewrite ~6.5ms, decls ~8ms, layout ~5.4ms, ast_reach ~8ms.
- Recent landed: f16 (`b5cc16a`), ODIN_ENDIAN parse-time fix (`2768a0e`), `-o:minimal` (`b4533fa`), parser/types batch sparse/partial/bit-set ranges/map literals/string16/complex32/quaternion/#no_bounds_check plumbing (`09aa97a`), sema batch + perf (`c84a3ac`), backend batch endian/i128/float/bitset128/deep-eq/transcoding (`a9badcd`), e2e language_batch_regressions (`14b39ed`), scan prefix-seed (`e2b06b3`), bst gate 150ms (`980b018`), generic aliases + nested proc-type aliases (`58d55e9`), total timings in `check -show-timings` (`b89adf4`+`da5f797`), nested-name seed fix + bodies int_subst snapshot/restore (`7af71ea`).
- Landed since `7af71ea`: `#hash` directive (adler32/fnv32/fnv32a/fnv64/fnv64a/murmur32 seed `0x9747b28c`; `hash_directive_value`, `resolve_const_path` for `V[i].s` operands), `constant_log2`/`log2` in const_eval + cheap evaluator, `has_target_feature` with const-string ident args (`types.Table.string_consts` registry for env-less evaluators, const_eval/check_expr resolution), `#simd` scalar broadcast in binary + compound ops (`simd_broadcast_coerce`) and per-lane `#simd`->`#simd` conversions + scalar-count `simd_shr/shl` in backend (fixes core:hash/xxhash long-path), slice-const per-reference materialization (slice/dynamic consts re-check decl expr instead of sharing one synthesized global; fixes slice `test_unique`), `&{}` expected-pointee propagation (fixes unicode `utf8string.init(&{}, s)`), bare enum members rejected outside enum decls (matches oracle), silent const-eval call rejection with diagnostics restored at global-init/final-const/`when` sites (`expr_has_proc_call`).
- Official suites passing (oracle-matching via run_off_tests.sh): strings, csv, hex, base32, varint, endian, hash, time, thread, sync, os, reflect, fmt, net, path/filepath, text/regex, text/scanner, testing, entity(14), pem(21), math(86), nbio(63), diff(83), http/server(80), odin(20), simd(4), terminal/ansi(2), c/libc(4), archive/tar, archive/sevenz, json, ini, strconv, uuid (oracle SIGILLs in harness), bytes, sort, crypto (oracle timeout in harness), unicode.
- Newly audited after the dev-harness converter started renaming colliding private names: encoding/asn1 PASS(42), encoding/base64 PASS(41), flags PASS(74). New real bugs found: encoding/cbor build fails (`bit_set underlying type must be an integer type, got 'Backing'`), container build fails (`cannot infer polymorphic type arguments for '__pkg44$append'`), mem builds but segfaults at run time.
- Known failing/differing suites: slice (combined test file now builds and runs PASSED 18/18, but the build takes ~5min vs the harness 240s timeout - sema throughput is the blocker), archive/zip and compress get SIGKILLed (memory blowup; oracle completes/times out), encoding/hxa (missing asset tests/core/assets/HXA/teapot.hxa in the Odin checkout), encoding/xml (both binaries segfault identically).

- Harness limitations (not compiler bugs): uuid oracle SIGILLs (expect_assert tests), crypto oracle times out, base64/asn1/cbor/flags converter duplicate private names (oracle identical), dynlib pulls Windows-only test on Linux, sys/text have no top-level test files, container/mem/math/big fail from converter duplicate private names (oracle identical), path has no test files.

**Next:** (1) finish core:slice (test_sort_integers failures; make the harness build fit its timeout), core:runtime aggregate returns, archive/zip + compress memory blowups; (2) real per-proc incremental compilation on source edits (session objective, second half); keep `./tests/run.sh` + self-host fixed point green. Recently cherry-picked from dev-fedora/dev2: matrix/quaternion consts, foreign variadic string/nil/bit-set args, where clauses, proc-group values, aggregate conversions, complex abs edge cases, generic identity/nested decls, newline-aware type literals, bit-set poly backing, spread proc groups, ternary integer result coercion, generic compound literals, saturated big literals, distinct poly bounds, over-aligned frame realignment.

### Implemented subset (summary; full list in README section below)

Multi-proc programs (any order, mutual recursion), package constants (lazy, forward refs, cycles, folding, short-circuit), package variables (`.data` direct for scalar/struct/array const inits; string/cstring/pointer/slice globals need runtime init), SysV AMD64 ABI (6 GP + 8 XMM regs, stack args, aggregate classification, hidden `rdi` sret for large returns, ≤16B returns in `rax:rdx`), types (int/fixed-width/f32/f64/bool/cstring/string/slices/pointers/multi-pointers/rawptr/typeid/arrays/named structs/distinct/enums/bit_sets/unions/#simd), named/multiple results, `nil` coercion, overload groups, proc types/values + indirect calls, `or_return`/`or_break`/`or_continue`/`or_else`, expressions (calls, arithmetic/bitwise `~`=XOR/`&~`=and-not, comparisons, short-circuit, `size_of`/`align_of`/`offset_of`, `assert`/`panic`, `transmute`), strings/slices (len/index/slice/concat/content-eq/lex-order, bounds checks → stderr+exit1), foreign imports (multiple libs, DT_NEEDED, variadic foreign), packages/imports (multi-file, qualified refs, transitive, mangled flattening), statements (typed decls, compound assign evaluating target once, if/for/range/collection loops, switch tagged/tagless, break/continue, defer LIFO with return preservation, nested blocks/shadowing), integer literals dec/0x/0o/0b with underscores, `@init`/`@fini`, len/cap/bytes etc.

Accepted limitations: `#partial` completeness not enforced; generic proc-type alias instantiation (`Gen(int)` where `Gen :: proc($T: typeid) -> T`) unsupported; runtime-variable string-encoding casts rejected (matches oracle); f32/f16 conversion of huge (>2^64) const ints may double-round via f64; 64-bit float→int overflow semantics differ from oracle artifacts; f16 aggregate equality is bitwise; 32-byte foreign SIMD args use stack passing without alignment guarantee; dynamic images use one RWX PT_LOAD; slice global bases must be global arrays with const bounds; pointer initializers must be `&` global lvalues; string concat uses raw mmap, no free.

## Layout

- `cmd/odinc/` — CLI entry point (`main.odin`)
- `src/source/` — source files and line/column mapping
- `src/types/` — canonical type table: primitives, pointers, arrays, structs/layout. Builtin IDs: `STRING16=40`, `CSTRING16=41`, `COMPLEX32=42` (after `F16=39`). `Info` carries `string_encoding`/`is_sparse`/`enum_min_value`/`array_len`; `Struct_Data.is_raw_union`; `Table.enum_key_arena`.
- `src/diag/` — diagnostics
- `src/lexer/` — tokenizer (number scanning, imaginary suffixes i/j/k, invalid-digit diags)
- `src/ast/` — syntax tree (`Hash_Directive`, `Type_Expr.is_sparse`/bitset/anon-index, `Expr.imag_component`)
- `src/parser/` — recursive-descent parser + error recovery (`#sparse`/`#partial`, bit_set ranges, nested decl mangling with per-(package,file) `nested_seed_for_path`, `#hash`, proc-type `$param`)
- `src/checked/` — procedure-local checked tree (`.Map_Literal`, `.For_String`, `no_bounds_check` on Stmt/Procedure)
- `src/sema/` — packages, entities, types, layout, constants, `when`, overload resolution, monomorphization, checked bodies. Key: `find_const_at` fast path, `cheap_const_u64`, `constant_log2`, `#hash` eval, bare-enum fallback, `eval_bool_expr2`/`eval_array_len_expr2`.
- `src/backend/x64/` (`module_emit.odin`) — encoder + direct emitter: endian swaps at memory boundaries only (`emit_endian_mem_swap`), i128↔float, bitset128, deep aggregate equality (depth-8 byte-compare fallback), UTF-8/UTF-16 `For_String` decode, string transcoding (compile-time-only for literals per oracle), switch binding, aggregate conversions, Type_Info generation.
- `src/object/elf/` — ELF64 executable + relocatable object writers
- `src/packages/` (`packages.odin`) — import loader, mangling, AST flattening; `scan_source_meta` optimizations, `nested_seed_for_path(pkg.path,fi)=(fnv(pkg.path)&0x3fffffff)*100000+fi*1000`, parallel parse pool, rewrite traversal for new Type_Expr fields. Package imports are file-scoped; `Package.file_aliases` indexed by compact included file index.
- `src/linker/` — built-in static linker (`linker.odin`) + dynamic linker (`dynamic.odin`: PT_INTERP/PT_DYNAMIC, SysV hash, dynsym/dynstr, PLT/GOT, eager JUMP_SLOT, crt1-style `_start` → `__libc_start_main`)
- `src/driver/` — pipeline, static/dynamic link selection, executable output; `check_file` total-timings line (proc-scope defer)
- `src/spike/` — temporary hard-coded raw-syscall program (`odinc _spike`)
- `tests/` — unit + e2e (`e2e.sh`, 423 cases incl. `language_batch_regressions`, `bst.odin` 150ms gate) + `tests/src/bst.odin`
- `tools/bench.sh` — repeatable hello compile+link timing (`REPS=20`)

## Architecture / pipeline

```
cmd/odinc/  CLI
src/ source/ types/ lexer/ ast/ parser/ sema/ codegen/x64/ object/ linker/ packages/ driver/
tests/ unit/ conformance/ ; tools/
```

Default v1 pipeline: source → lexer/parser → AST → declaration collection (package graph, signatures, top-level names) → reachable procs only: check body → procedure-local checked tree → emit directly → x86-64 bytes + labels/fixups/relocs → section buffers + symbols → ELF64 relocatable object → built-in linker → executable. **No whole-program HIR/MIR/SSA/optimizer pass by default.** Checked tree is last representation before machine code, used once, discarded. Generic code checked+emitted once per specialization. Calls to not-yet-checked procs use symbol relocations (callee queued, never rewrite call sites).

Frontend is lazy/demand-driven (Odin is order-independent; imports cross packages; constants/`when` affect code existence): parse each reachable file once → collect decls/signatures without bodies → on root request check body, resolving referenced decls on demand in dependency order (cached, cycle-rejecting) → emit proc as soon as body checked.

Semantic checker must cover exact constant arithmetic, `when`, builtins, coercions, proc groups/overload resolution, `using`, monomorphization before codegen needs them. One shared layout module for sema + backend.

### Native backend (x86-64, TCC-style)

1. **Encoder:** hand-written machine-code emitter (typed ops over regs/mem/immediates/labels). Central REX/ModRM/SIB/displacement/immediate/operand-size/SSE handling. rel32 for forward branches (no relaxation initially). Byte-exact unit tests; `objdump` in tests only.
2. **Emitter:** deterministic stack-machine generator. Canonical result locations (GP in `rax`, float in `xmm0`, aggregates by address); subexpressions spilled to fixed slots; scratch regs `rax,rcx,rdx,r8–r11,xmm0–xmm3`; locals in frame slots, prologue frame-size patched after body. Calls flush temporaries, load ABI locations, call, reload.
3. **Odin lowering in-emitter:** `defer` scope cleanup, multiple/named results, `or_return`/`or_else`, proc values, `context`, bounds/overflow/divide checks, `assert`/`panic`, aggregate copies/zero-init, compound assign, short-circuit, switches, conversions, intrinsics/runtime hooks (atomics, fences, type queries, 128-bit helpers, SIMD).
4. **ABI module:** SysV AMD64 first (INTEGER/SSE eightbytes, stack args, 16B alignment, aggregates by value, hidden return pointers, C variadics, `cstring`). Mirror official conventions at runtime-observable boundaries.
5. **Object/startup/link:** ELF64 relocatable objects directly (`.text`/`.rodata`/`.data`/symbols/relocs PC32/PLT32/64/32S). Built-in linker: static/freestanding → archives → dynamic. System `ld` explicit fallback only. No DWARF by default.

### Package/model notes (learned)

- Nested-name mangling seeded per (package,file); deterministic given discover order. Private-name shadowing: `.Ident` fallback tries mangled segments (before first `$`, middle, suffix) so locals shadow file-private procs.
- Anonymous struct/enum/union identity cached by AST pointer (`uintptr`) in types table maps only when `!type_expr_has_polymorphic(te)`.
- Enum-indexed arrays preserve index enum in `Info.key_elem`; min/max/span in `enum_min_value`/`enum_max_value`/`array_len`; indexing/literals subtract min.
- Endian types: host-order values in registers; swap only at memory boundaries. Transmute between differing-endian types byteswaps (storage reinterpretation); conversions do not swap.
- `f16`: raw 16-bit bits in GP/`rax`, converted via inline IEEE bit algorithms. `complex32`: kind `.Complex64`, elem `F16`, size 4/align 2. `string16`/`cstring16`: kinds `.String`/`.CString` + `Info.string_encoding=1`.
- Struct/array equality deep member-wise (`emit_deep_eq`), float fields bitwise (NaN==NaN in aggregates), depth-8 byte-compare fallback for recursive types.
- Const aggregates containing strings/pointers cannot round-trip through const byte images; use sites fall back to re-checking const decl expression.
- `#no_bounds_check` works at proc and statement level (defer-in-if scoping bug fixed via proc-scope defer in `check_stmt` depth wrap).
- ast_reach pruning: when validated stdlib cache active, skip body walks of validated stdlib procs (params/defaults/decl pre-walks retained); do NOT mark all stdlib procs needed.
- Overload resolution maps named args to candidate param slots, validates required/default params. Generic proc-group calls prefer exact-matching plain member over templates. Union variant selection prefers exact type match over literal-kind match. Type-switch ref bindings (`&impl`) alias original lvalue storage.
- Diagnostics from imported stdlib AST often print mapped against main-file lines — use tiny repros to isolate.

## Odin language gotchas (for writing compiler code in Odin)

- `defer` inside an `if` block runs at if-scope exit, not proc exit — use proc-scope `defer if cond { ... }`.
- XOR operator is `~` (not `^`); and-not is `&~`; xor-assign written as `x = x ~ y`. `return a ^ b, true` parses wrong — parenthesize/assign first.
- Cast `(Type)operand` heuristic requires same-line operand.
- `when !testing.INLINE` blocks: harness converter skips them.


---

## README.md (user-facing; implemented subset in detail)

An Odin compiler written in Odin with its own fast x86-64 native backend. No LLVM,
no external assembler, no external linker, and no C compiler. Self-contained programs
are linked by the built-in static linker; programs using foreign shared-library
procedures are linked by the built-in dynamic linker, which writes ELF dynamic
metadata with multiple `DT_NEEDED` libraries, PLT/GOT, JUMP_SLOT relocations, and a
crt1-style `_start` stub that enters libc through `__libc_start_main`.

**Current state:** M4 frontier — `base:runtime`, `core:mem`, `core:io`,
`core:slice`, `core:strings`, `core:bytes`, `core:os` and most other `core:*`
packages compile and run clean (0 checker errors; import-only binaries run).
`core:fmt` compiles clean but its runtime printing path (`fmt.println` through
`io.Writer` streams) is not yet correct. Self-hosting (M6) is close: `odinc`
parses its own full source tree and fails only at semantic registration
(5 field-type resolution errors in recursive/alias-heavy declarations). `odinc build file.odin -o prog`
compiles multiple procedures with parameters, calls, recursion, booleans, control
flow, 64-bit integers, 8-bit bytes (`u8`), `f32`/`f64` IEEE floating point,
pointers, structs, arrays, strings, slices, aggregate globals and value
parameters/returns, package-level constants/variables, imports/qualified package
references, and foreign libc/libm calls. Both static and dynamic builds run with
no external tools at all.

## Build

Requires the official Odin compiler only to build `odinc` itself (bootstrap):

```sh
./build.sh
# For a faster compiler binary:
./build.sh -o:speed
./bin/odinc version
```

## Test

```sh
./tests/run.sh
```

Runs unit tests (x64 encoder, ELF executable/object writers, linker, lexer, parser,
sema), the raw-syscall spike, and 369 end-to-end compile/run/reject tests.

## Use

```sh
cat > /tmp/hello.odin <<'EOF'
package main

foreign import libc "system:c"
foreign libc {
    puts :: proc(s: cstring) -> i32 ---
}

fib :: proc(n: int) -> int {
    if n < 2 { return n }
    return fib(n - 1) + fib(n - 2)
}

main :: proc() {
    if fib(10) == 55 {
        puts("hello from odinc")
    }
}
EOF

./bin/odinc build /tmp/hello.odin -o /tmp/hello
/tmp/hello
./bin/odinc check /tmp/hello.odin
```

`tools/bench.sh` runs a repeatable hello-world compile+link timing benchmark
(`REPS=20` by default).

## Implemented subset

- Multiple top-level procedures, declared in any order; mutual recursion works.
- Package-level constants: `NAME :: expr`, evaluated at compile time. Supports
  forward references and cycle detection; integer, float, boolean, and cstring
  constants; constant unary/binary/logical operators with short-circuiting;
  division-by-zero diagnostics. Constants are usable in expressions wherever a
  value is expected.
- Package-level variables: `name: Type = expr`, `name := expr`, or
  zero-initialized `name: Type`, with compile-time constant initializers. `int`/`bool`/`u8`/`f32`/`f64` and
  struct/array values (composed of those scalar leaf types, including nested
  aggregates) are initialized directly in `.data`; `cstring`/`string` globals and
  string/cstring leaves inside aggregate globals are initialized in the entry
  wrapper with rodata/PC32 relocations. Pointer globals/fields can be initialized
  with `&` of a global lvalue (including forward references and constant
  field/index chains). Slice globals can be initialized from slices of global arrays
  with constant bounds. Globals are loaded/stored with RIP-relative instructions
  and `R_X86_64_PC32` relocations; locals may shadow them.
- Parameters (individually typed or grouped, e.g. `a, b: int`), using SysV AMD64
  integer argument classification: the first six integer register words, then
  stack-passed arguments. `string`/slice values and small aggregates take one/two
  consecutive register words if they fit, otherwise the whole aggregate moves to
  the stack; structs/arrays larger than 16 bytes are stack-passed, and large
  aggregate returns use a hidden result pointer in `rdi`. Aggregate returns up to
  16 bytes use `rax:rdx`.
- Types: `int` (signed 64-bit), fixed-width integers `i8`/`i16`/`i32`/`i64` and
  `u8`/`u16`/`u32`/`u64` (Temporary aliases: `uint`=`u64`, `byte`=`u8`,
  `rune`=`i32`, `uintptr`=`u64`), `f32`
  (4-byte float), `f64` (8-byte double), `bool` (1-byte ABI-compatible layout),
  `cstring` (pointer to NUL-terminated bytes, 64-bit), multi-pointer `[^]T`
  (raw element pointer without runtime length), `rawptr` (untyped pointer,
  coercible to/from pointer-family types), `typeid` (type identifier values from
  `typeid_of(T)`), `string` (16-byte
  `{data, len}` value), slices `[]T` (16-byte `{data, len}` value), pointers `^T`
  to any supported type (arbitrary pointer depth), arrays `[N]T`, and named
  structs. Return types may also be empty (void). A per-program type table
  (`src/types/`) owns canonical type IDs, sizes, alignment, and struct field
  offsets; pointers, arrays, and slices are interned.
- Multiple/named results: return type tuples `-> (T1, T2)` or
  `-> (a, b: T)` with zero-initialized named result locals, `return a, b`, bare
  `return` for named results, `return f()` spread for matching result types,
  multi-assignment/declaration `a, b := f()`/`a, b = f()`, and multi-expression
  assignments like `a, b = b, a`. Multiple returns use a hidden caller-provided
  result buffer pointer in `rdi`.
- `main :: proc()` exits with status 0. `main :: proc() -> int` is a temporary
  extension whose return value becomes the exit status (low 8 bits).
- `nil` literals coerced in typed contexts to pointers, slices, strings, and
  cstrings (including aggregate fields, args/returns, assignments, and `==`/`!=`
  nil comparisons for pointer/slice/string/cstring values).
- Procedure overload groups: multiple procedures may share a name and are
  selected by arity and argument-type compatibility (ambiguous calls and
  ambiguous group values are diagnosed).
- Procedure types/values: anonymous `proc(int) -> int` and named
  `Op :: proc(int) -> int` types; procedure names are values that can be stored in
  locals, globals, struct fields and arrays, passed/returned, compared to `nil`,
  and called indirectly (including multiple-return targets and foreign procs).
- `or_return` postfix: `call() or_return` as a statement and
  `x := call() or_return` / nested expressions for multi-return calls; bool errors
  continue on `true`, other nilable/zero errors continue on nil/zero, otherwise the
  error is returned from the enclosing procedure (running defers).
- Expressions: calls, identifiers, integer/float/boolean/string literals,
  parentheses, unary `-`, `!`, prefix address-of `&lvalue`, postfix dereference
  `expr^`, arithmetic `+ - * / %`, bitwise `& | ~` (XOR is `~`, matching Odin),
  comparisons `== != < <= > >=` (including pointer equality and float
  comparisons), and short-circuiting `&& ||`. Compile-time type queries
  `size_of(T)`, `align_of(T)`, and `offset_of(T, field)` work in expressions and
  constants (field may be an identifier or string literal). Runtime `assert(cond)`
  / `assert(cond, "message")` and `panic("message")` write diagnostics to stderr and
  exit with status 1. `transmute(T, x)` reinterprets same-size scalar types
  bitwise (e.g. `int`↔`f64`, `u8`↔`bool`).
- Floating point: decimal float literals (`1.5`, `1e3`, `1.5e-2`), `f32`/`f64`
  locals, globals, constants, struct/array fields and value parameters/returns
  using scalar SSE instructions. `f32`/`f64` are distinct widths; literals coerce
  to the expected float type. Numeric conversion calls (`int`, `i32`, `i64`, `u8`,
  `f32`, `f64`) handle integer/float conversion, truncation, and `u8` wrapping.
  Foreign calls with `f64` arguments/returns work (e.g. `sqrt`, `sin`, `pow` from
  `system:m`). SysV SSE/INTEGER eightbyte classification is implemented for
  by-value aggregates up to 16 bytes; larger aggregates use stack/sret. Basic
  `#simd[N]T` vectors (16/32 bytes) support literals, packed float/integer
  arithmetic, bitwise ops, unary `-`/`~`, compound assignment, transmute to
  arrays, and all-lanes `==`/`!=` returning a scalar `bool`.
- Character literals `'a'`, with escapes `\n \r \t \\ \" \' \0 \xNN`, have
  type `u8`; untyped integer literals in `0..255` coerce to `u8` in typed
  contexts.
- String literals with escapes `\n \r \t \\ \" \' \0 \xNN`; string data is
  NUL-terminated and placed in `.rodata`. A string literal has type `string`
  (`{data, len}`) and implicitly converts to `cstring` in typed cstring contexts
  (foreign calls, cstring variables/fields/returns). The builtin `cstring(s)`
  converts a `string` value to its data pointer.
- Strings and slices: `len(s)` runtime length for strings/slices (compile-time
  length for arrays), slicing `s[lo:hi]`, `s[lo:]`, `s[:hi]`, `s[:]` for arrays,
  strings, and slices, indexing `s[i]` for slices and strings (string indexing
  yields a byte unlike slices, so strings are not assignable via `s[i]`), and
  content equality/inequality `==`/`!=` for strings (also folded in constant
  expressions) and lexicographic ordered comparisons (`< <= > >=`). Slices alias
  their backing array/string and can be passed to and returned from procedures. String globals are initialized in the entry stub/wrapper
  with a 16-byte `{data, len}` cell. Indexing and slicing are bounds-checked at
  runtime (`0 <= low <= high <= len`); a failure writes `odinc: index out of bounds`
  to stderr and exits with status 1.
- `string` and slice locals/fields/elements work as 16-byte memory aggregates and
  copy independently. Slices of structs and arrays of strings are supported.
- Foreign calls:
  ```odin
  foreign import libc "system:c"
  foreign libc {
      puts :: proc(s: cstring) -> i32 ---
      strlen :: proc(s: cstring) -> int ---
  }
  ```
  Foreign procedures emit no code; calls become `R_X86_64_PLT32` relocations and
  use the SysV integer/SSE calling convention. Foreign procedures returning `bool`
  are rejected for now. Variadic foreign declarations use syntax
  `proc(fmt: cstring, args: ..any) ---` and support SysV varargs (`AL` vector
  count, scalar/cstring/float arguments, `f32`→`f64` promotion, stack-spilled
  variadic args). Multiple `foreign import`
  libraries are honored: `system:c`, `system:m`, `system:pthread`, `system:dl`,
  and `system:rt` map to their Linux sonames, while other specs are emitted as
  written, each as a deduplicated ELF `DT_NEEDED` entry (libc is always included).
- Packages/imports: `import "path"` and `import alias "path"` resolve relative to
  the importing file/package directory, accepting a `.odin` file or a directory of
  `.odin` package files. Multi-file packages share package-wide top-level symbols,
  imports, and aliases across files; package-name mismatches are diagnosed. Default
  aliases use the imported package's `package` name. Qualified calls
  (`pkg.fn(...)`), constants/globals/member access, named types (`pkg.Type`), and
  struct literals (`pkg.Type{...}`) work across packages, including transitive
  imports. The loader (`src/packages/`) flattens packages with unique mangled
  top-level names, rewrites references, supports foreign imports in imported
  packages, and reports missing packages/members and import cycles. Loader/import/
  parse diagnostics include the imported file path and line/column; semantic
  diagnostics from flattened imported nodes still use the main-file mapping.
- Statements: local declarations `x := expr` / `x: int = expr` /
  zero-initialized `x: int` (and grouped `a, b: int`), assignment to any
  lvalue (`x = e`, `p^ = e`, `g = e`), compound assignment `+=` etc. (evaluating
  the target address once), expression statements (procedure calls),
  `if` / `else if` / `else`, `for {}`, `for cond {}`, `for init; cond; post {}`,
  `for i in a..<b {}` and `for i in a..=b {}` range loops,
  `for v in arr {}` / `for i, v in arr {}` collection iteration over arrays, slices,
  and strings,
  `switch` (tagged over int/u8/bool/f32/f64/string/cstring or tagless bool
  conditions, comma-separated cases, `case:` default, no fallthrough),
  `break`, `continue`, `defer call(...)` / `defer { ... }` with LIFO scope cleanup
  on block exit/return/break/continue, and nested blocks.
- Lexical scoping with shadowing in nested blocks; redeclaration in the same scope is
  an error. Return-path checking rejects non-void procedures that can fall through.
- Integer literals in decimal, `0x`, `0o`, `0b` with underscores (signed 64-bit
  range), line and nested block comments, and `file:line:col` diagnostics.

- Distinct types: `Meters :: distinct int` with distinct identity (no implicit
  mixing/conversion with other types), underlying layout/operators, literal
  coercion, explicit conversion `Meters(5)`/`int(m)`, and struct/package support.
- Enum declarations: `Color :: enum { Red, Green, Blue = 5 }` or
  `Color :: enum u8 { ... }`, with member access `Color.Red`, explicit conversion
  `Color(5)`/`int(c)`, enum-typed globals/fields/params/switch tags, and package
  imports.
- Struct declarations: `Point :: struct { x, y: int }` with grouped fields,
  forward by-value references, pointer-recursive structs (mutual pointers work),
  duplicate-field diagnostics, and by-value cycle detection.
- Struct literals `Point{40, 2}` (positional, all fields required), keyed and
  partial literals `Point{x = 1}` with omitted fields zero-initialized, field
  access `p.x` (auto-dereferences `^Point`), nested fields, field addresses, and
  `using` value-field promotion (`using inner: Inner` exposes nested fields).
- Array types `[N]T` (including nested arrays and arrays of structs), array literals
  `[3]int{10, 20, 12}` (positional, exact length), indexing `a[i]` with a runtime
  `int` index, element addresses, and `len(a)` for arrays. Indexing and slicing
  are bounds-checked at runtime.
- Whole aggregate copies on initialization and assignment copy the bytes, so copies
  are independent. Aggregates can be locals, struct fields, array elements, and
  pointer targets (address-of/auto-deref field access).

Pointers can be used in locals, globals (including `&global` constant
initializers), parameters, and return types. Struct and array values of any size
are supported as procedure parameters/returns (small values in registers, large
values on the stack/through a hidden return pointer) and as global variables.
`u8` and `bool` both have exact 1-byte layouts, so primitive and aggregate field
layout is C/Odin ABI-compatible, with SysV INTEGER/SSE eightbyte classification for
by-value aggregates up to 16 bytes. Address-of works on locals, globals, and
pointer dereferences; dereferences are lvalues and may be chained.

Not implemented yet: method syntax,
runtime/compiler intrinsics beyond type queries/assert/panic, official
runtime/core, inline asm, DWARF.

## Toolchain and speed

- **Built-in static linker** (`src/linker/linker.odin`): for programs with no
  foreign declarations, `odinc` emits a freestanding `_start` stub, lays out
  text/rodata/data segments on consecutive page boundaries, resolves its own
  `R_X86_64_PC32` relocations, and writes a static ELF executable directly. Compile+link for a small program is about
  0.9 ms with no subprocesses.
- **Built-in dynamic linker** (`src/linker/dynamic.odin`): for programs declaring
  foreign procedures, `odinc` emits a dynamic `ET_EXEC` image with `PT_INTERP`,
  `PT_DYNAMIC`, a SysV hash table, dynamic symbol/string tables, PLT stubs, GOT
  slots, eager `R_X86_64_JUMP_SLOT` relocations, and a `_start` stub modelled on
  glibc's `crt1.o` that calls `__libc_start_main`. It emits deduplicated
  `DT_NEEDED` entries for libc and each `foreign import` library. The system
  dynamic loader and shared libraries are used at runtime, but linking needs no
  `ld` or other tool subprocess.
- **No external toolchain**: `PATH=/nonexistent odinc build ...` succeeds for both
  static and libc-using programs.
- The separate `odinc _spike` command still emits a static raw-syscall ELF
  executable directly without `ld`.

## Layout

- `cmd/odinc/` — CLI entry point
- `src/source/` — source files and line/column mapping
- `src/types/` — canonical type table: primitives, pointers, arrays, structs/layout
- `src/diag/` — diagnostics
- `src/lexer/` — tokenizer
- `src/ast/`, `src/parser/` — syntax tree and parser
- `src/checked/`, `src/sema/` — procedure-local checked tree and checker
- `src/backend/x64/` — instruction encoder and direct code emitter
- `src/object/elf/` — ELF64 executable writer and relocatable object writer
- `src/packages/` — import loader, package name mangling, and AST flattening
- `src/linker/` — built-in static linker and built-in dynamic shared-library linker
- `src/driver/` — pipeline, static/dynamic link selection, and executable output
- `src/spike/` — temporary hard-coded raw-syscall program
- `tests/` — unit and end-to-end test scripts
- `PLAN.md` — full architecture, speed constraints, and milestones

---

## PLAN.md (architecture, milestones, testing strategy)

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
