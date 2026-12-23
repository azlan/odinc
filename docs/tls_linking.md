# Thread-local storage in the built-in linker

Status: **executables support static TLS for every x86-64 model, including
TLSDESC (relaxed to local-exec)**. Shared-library output keeps its own module
TLS helper instead (see `shared_library_output.md`). Implementation:
`src/linker/dynamic.odin` (the "Static TLS block" section and the TLS branch of
the relocation loop).

## Layout

An executable gets one `PT_TLS` block:

- the executable's own template (Odin `@(thread_local)` globals) starts at
  template offset 0 - its accesses are emitted relative to it;
- archive/object members' `.tdata`/`.tbss` follows at `tls_arch_base`,
  aligned for their maximum alignment; `.tbss` is merged as its exact
  zero-filled contents.

The ABI (x86-64 variant II) puts the block below the thread pointer, so a
symbol at template offset `o` has

```
tpoff = o - tls_base        tls_base = align_up(total_size, max_align)
```

which is also how the loader lays the block out for `PT_TLS`'s
`p_memsz = tls_base`. The main executable is dynamic module 1.

## Supported models

| model | relocations | resolution |
| --- | --- | --- |
| local-exec | `TPOFF32`, `TPOFF64` | `tpoff` baked into the instruction |
| initial-exec | `GOTTPOFF` | a GOT slot holds `tpoff` |
| general-dynamic | `TLSGD`, `TLSLD`, `DTPMOD64`, `DTPOFF32`, `DTPOFF64` | link-time `tls_index` pair `{1, offset}` for `__tls_get_addr` |
| TLSDESC | `GOTPC32_TLSDESC`, `TLSDESC_CALL`, `TLSDESC` | relaxed to local-exec (below) |

## TLSDESC

Modern `-fPIC` C code compiled with `-mtls-dialect=gnu2` (gcc's TLSDESC
dialect) uses a descriptor:

```
lea    descriptor(%rip), %rax   # R_X86_64_GOTPC32_TLSDESC
call   *(%rax)                  # R_X86_64_TLSDESC_CALL
...    %fs:(%rax), ...          # the resolver's return value is the offset
```

For an executable every offset is known at link time, so `ld` relaxes the
sequence: the `lea` becomes `mov $tpoff, %eax`, the call becomes a 2-byte nop,
and no descriptor is emitted at all. odinc does the same
(`tlsdesc_relax_lea`): the `48 8d 05` lea is rewritten to `48 c7 c0` with the
`tpoff` as imm32, and `TLSDESC_CALL` is nopped. The lea's `-4` addend is
PC-relative displacement bookkeeping, not part of the offset, so it is
dropped.

If a descriptor relocation (`R_X86_64_TLSDESC`) is present anyway, the
`{resolver, argument}` pair is filled local-exec style: resolver 0, argument
`tpoff`. A relaxed call site never dereferences it.

## Limits

- TLSDESC (like every other TLS model) only works for symbols defined in the
  executable or its archives/objects. A thread-local that only a shared
  library defines is a link error with a clear message: the built-in linker
  does not load TLS modules besides the main executable's.
- Shared-library output (`-build-mode:dll`) rejects TLS relocations from
  inputs; the module's own thread-locals go through its registry helper.
- The relaxation only accepts the standard `lea %rax, [rip+disp32]` form.
  Any other instruction at a `GOTPC32_TLSDESC` field is a link error rather
  than a silently wrong binary.
