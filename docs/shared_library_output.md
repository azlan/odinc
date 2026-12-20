# Shared-library output (`-build-mode:dll`)

Status: first round landed. `-build-mode:dll` (official aliases `shared` and
`dynamic`) produces a working ET_DYN shared object on Linux x86-64, an
application can link against it, and both multi-package recipes that were
blocked on it pass:

- `tests/issues/test_paths_needed` - build `lib` as a `.so`, build `app`
  against it, run it, and `readelf -d` shows exactly one
  `DT_NEEDED [libtpneeded.so]`;
- `tests/issues/test_issue_4273` - the same with `-use-separate-modules`, a
  library that uses `core:fmt`, `core:crypto/hash` and its own runtime, and a
  `readelf --dyn-syms` check that neither binary exports an Odin `::` name.

Verified with the committed sweep runner:

```sh
python3 tools/sweep_issues.py --odin-root /home/server/code/Odin \
    --odinc bin/odinc --work /var/tmp/sweep test_paths_needed test_issue_4273
# test_issue_4273  recipe:odinc  PASS  no Odin :: symbols in the shared library or the executable
# test_paths_needed recipe:odinc PASS  DT_NEEDED names libtpneeded.so once
```

and a direct end-to-end check:

```sh
odinc build lib/lib.odin -build-mode:dll -out:lib/libtpneeded.so
odinc build app/app.odin -out:lib/app
./lib/app
```

## What the build does

`-build-mode:dll` is accepted by `build`, `test` and `check`. It sets:

- `ODIN_BUILD_MODE` to `.Dynamic` in the checker (both the constant table and
  the `#config`-style identifier path), so `when ODIN_BUILD_MODE == .Dynamic`
  takes the reference branch;
- no entry-point requirement: a library needs no `main` procedure (the
  reference only requires one outside dynamic-library mode);
- the backend's `shared` mode:
  - the text starts with a library initializer instead of the C `main`
    wrapper or the freestanding `_start`: it runs global initialization and
    every `@(init)` procedure, then returns. The dynamic linker publishes it
    as `DT_INIT`, so the loader runs it when it maps the object;
  - no `main` symbol is published;
  - thread-local globals use the module's mmap-based registry helper (the
    same one freestanding output uses) instead of `fs:`-relative accesses.
    A shared object does not know its TLS module offset at link time, so a
    local-exec sequence would be wrong; the helper keeps each module's TLS
    private to that module, which is also the semantics `-use-separate-modules`
    asks for.

`-use-separate-modules` is accepted as a no-op: odinc always compiles one
program whose non-exported symbols stay private to each module, and only
`@(export)` names are published in a shared object's `.dynsym`.

## The shared ELF image

The built-in dynamic linker (`src/linker/dynamic.odin`) grew a `shared` mode.
Compared with the executable output:

- ELF header `ET_DYN`, `e_entry = 0`, no `PT_INTERP` and no `_start` stub;
- a `.dynsym` that contains the undefined imports *and* the program's
  `@(export)` definitions (`st_value = section vaddr + offset`, a real
  section index, so the loader adds its load bias);
- a minimal section header table (`.text`, `.rodata`, `.data`, `.dynsym`,
  `.dynstr`, `.hash`, `.rela.dyn`, `.dynamic`, `.shstrtab`) because the
  loader honours `st_shndx` and `readelf --dyn-syms` reads the tables
  through it;
- `R_X86_64_RELATIVE` entries for every absolute address the image stores
  (module `R_X86_64_64` relocations and local GOT slots), with the field
  pre-filled with the link-time address. If an absolute address lands in
  executable text the image sets `DT_TEXTREL`/`DF_TEXTREL`;
- `DT_INIT` for the library initializer and `DT_RUNPATH` (`$ORIGIN` by
  default);
- `.rodata` stays in the writable `PT_LOAD` segment: it holds type-info
  tables with absolute addresses, and the loader must be able to write the
  relocated values there.

The image is still laid out at the `DYNAMIC_BASE` (4 MiB) virtual base; the
loader adds its load bias to every dynamic value. Nothing in emitted code
depends on the base (all internal references are PC-relative).

## Executable side

Nothing special is needed from the application:

- `foreign import tp "../lib/libtpneeded.so"` resolves through
  `resolve_foreign_lib_spec`, which uses the library's SONAME or its base
  name for `DT_NEEDED` (the produced `.so` has no `DT_SONAME`, so the base
  name is used, matching the recipe's expectation);
- imported procedures get PLT/GOT entries exactly like libc functions;
- dynamic executables now get a `$ORIGIN` `DT_RUNPATH` by default, like the
  reference compiler, so a binary next to its library runs without
  `LD_LIBRARY_PATH`. `-no-rpath` suppresses it.

## Limitations and next steps

- `-build-mode:dll` builds bypass the image cache and the incremental daemon
  (they are keyed by the program, not by the output kind). Adding the build
  mode to the cache identity is the obvious follow-up.
- No `DT_SONAME` is written. The loader falls back to the file name, which is
  enough for the recipes; a versioned library name needs one.
- No `DT_FINI`/`DT_FINI_ARRAY`: `@(fini)` procedures of a library are not run
  at unload.
- TLS from archive members (static archives pulled into a `.so`) is rejected
  with a link error; the module's own TLS works through the registry helper.
  A future general-dynamic TLS model would let the module use the loader's
  TLS block like the reference does.
- Text relocations are supported through `DT_TEXTREL`, but no attempt is made
  to avoid them; the PIC audit so far found only data-side absolute addresses
  in emitted code.
- The SysV hash table is used (no GNU hash), and no symbol versioning.
- Directory arguments are not supported by the CLI (`odinc build <dir>`); the
  sweep recipes pass the entry file. This is pre-existing.
- Only Linux x86-64, direct backend validated; the SSA backend inherits the
  same relocation handling but is not part of the dll test coverage.
