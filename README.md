# odinc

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
