# odinc

A fast Odin compiler with its own x86-64 native backend. It compiles Odin source
directly to machine code and executables without LLVM, an external assembler, an
external linker, or a C compiler. Programs are linked by the built-in linker:
self-contained programs use the static linker; programs that call shared
libraries use the dynamic linker, which writes ELF dynamic metadata (multiple
`DT_NEEDED` libraries, PLT/GOT, `JUMP_SLOT` relocations, and a crt1-style
`_start` that enters libc through `__libc_start_main`).

## Build

The official Odin compiler is required only to build `odinc` itself:

```sh
./build.sh              # minimal binary -> bin/odinc
./build.sh -o:speed     # faster compiler binary
./bin/odinc version
```

## Usage

```sh
odinc build <file.odin> [-o <path>] [options]
odinc check <file.odin> [-show-timings]
odinc test  <file.odin> [-o <path>] [options]
odinc version
odinc help
```

`build` compiles and links an executable (default output name derived from the
input). `check` runs the frontend only (parse + type check) without generating
code. `test` builds and runs a test file.

### Options

| Option | Meaning |
| --- | --- |
| `-o <path>` | Output executable path |
| `-show-timings` | Print per-phase timing information |
| `-no-cache` | Disable the on-disk cache for this invocation |
| `-backend:ssa\|direct\|llvm` | Code generator: the direct x86-64 emitter (default), the SSA backend, or the optional LLVM text backend |
| `-emit-llvm` | Emit LLVM IR text instead of an executable (with `-backend:llvm`) |
| `-ssa-regalloc:linear\|spill` | SSA backend register allocation: linear scan (default) or all-spilled reference |
| `-ssa-passes:basic\|off` | SSA backend optimization passes |
| `-parser:parser2\|production` | Frontend: the default parser2 port of the official parser, or the production parser |
| `-parser2-lexer:lexer2\|legacy` | Tokenizer used with parser2: the official-tokenizer port (default) or the legacy adapter |
| `-lazy-bodies:on\|off` | Parse procedure bodies on demand |

### Environment variables

| Variable | Meaning |
| --- | --- |
| `ODIN_ROOT` | Odin installation root (standard library, runtime) |
| `ODINC_CACHE_DIR` | Cache directory (default `$XDG_CACHE_HOME/odinc`) |
| `ODINC_NO_CACHE` | `1` disables all caching |
| `ODINC_INTERFACE_CACHE` | `0` disables the per-package interface cache |
| `ODINC_BUILD_IFACE` | `0` disables interface-pruned builds (on by default) |
| `ODINC_EMIT_REPLAY` | `0` disables persistent emission replay (on by default) |
| `ODINC_PKG_EMIT_CACHE` | `0` disables the package emission store (on by default) |
| `ODINC_PARSER` | `parser2` or `production` |
| `ODINC_BACKEND` | `direct`, `ssa` or `llvm` |
| `ODINC_SSA_REGALLOC` | `linear` or `spill` |
| `ODINC_SSA_PASSES` | `basic` or `off` |
| `ODINC_LAZY_BODIES` | `on` or `off` |
| `ODINC_LLVM_CC`, `ODINC_LLVM_OPT` | C compiler and optimization flag used by the LLVM backend |

## Example

```odin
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
```

```sh
./bin/odinc build hello.odin -o hello
./hello
./bin/odinc check hello.odin
```

`tools/bench.sh` runs a repeatable hello-world compile+link benchmark
(`REPS=20` by default).

## Notes

- Target: Linux x86-64.
- No external toolchain is needed at compile or link time: `PATH=/nonexistent
  odinc build ...` succeeds, for both static and libc-using programs. The system
  dynamic loader and shared libraries are used only at run time by the produced
  executable.
- The compiler is self-hosting: `odinc` can build itself from source.
