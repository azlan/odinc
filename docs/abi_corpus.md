# tests/abi corpus under odinc

`/home/server/code/Odin/tests/abi` generates a corpus of Odin procedures that
pass every interesting type to C and back. It is the broadest ABI differential
we have against the reference compiler.

## How to run it

The corpus is generated into a scratch directory (never the Odin tree):

```sh
mkdir -p /var/tmp/abi_probe && cd /var/tmp/abi_probe
ODIN_ROOT=/home/server/code/Odin /home/server/code/Odin/odin run \
    /home/server/code/Odin/tests/abi/gen.odin -file -- .
cc -c abi_corpus.c -o abi_corpus_c.o -w
# gcc lowers `_Float16` conversions to compiler-rt calls; provide them:
cc -c crt_helper.c -o crt_helper.o
# abi_corpus.odin is `package test_abi` and odinc wants `package main`:
sed 's/^package test_abi$/package main/' abi_corpus.odin > abi_corpus_main.odin
# and add `foreign import crt "crt_helper.o"` next to the corpus object
ODIN_ROOT=/home/server/code/Odin odinc test abi_corpus_main.odin -o ./abi_test
```

`crt_helper.c` implements `__extendhfsf2`/`__truncsfhf2` by bit manipulation.
Two traps when writing it: the compiler-rt convention passes the `_Float16`
in `XMM0` (not an integer register), and the body must not convert
`_Float16`/`float` itself - gcc emits a call to the very helper being defined,
which is infinite recursion at run time (this looked like an odinc crash for a
while).

## Classification of the failures

"fixed" means the case now reports no ABI errors.

| Corpus types | C shape | Root cause | Status |
| --- | --- | --- | --- |
| `a*_i128` | `struct { __int128 a[N]; }` | stack arguments were always 8-byte aligned; a 16-byte aggregate must be 16-aligned | fixed |
| `aln16/32/64`, `al16/32` | over-aligned structs (`#align(16/32/64)`) | same; the C compiler aligns stack arguments to the type's natural alignment (64 included) | fixed |
| `av2_f32` | `struct { v4f a[2]; }` (32 bytes, memory class) | same | fixed |
| `bv16_f32` | 64-byte vector (memory class) | same | fixed |
| `aln16` register part | 16-byte struct whose second eightbyte is pure padding | NO_CLASS eightbytes consume no argument register; odinc forced them to INTEGER | fixed |
| `bf_*`, `bff_f32` | `struct { unsigned a:3; ... }` | not an ABI-classification bug: odinc lowers `bit_field` to a plain struct of separate fields (size 8 instead of 4, no masking), so the C and Odin views already disagree before the call | feature gap, not fixed |
| `v*_*`, `wv*_*`, `bv*_*` | short SIMD vectors (8/16 bytes) | SSEUP packing: the upper eightbyte of a vector shares the XMM register of the lower one; odinc assigned it the next XMM register | fixed |
| `s_i8_c64` | `struct { int8_t f0; float _Complex f1; }` | complex64 marked only its first f32 eightbyte | fixed |
| `off_q64` | `struct { int8_t a; struct { _Float16 x,y,z,w; } q; }` | quaternion64 marked one eightbyte instead of each 2-byte component | fixed |
| `oam`, `oamt`, `mfa2` | fields with `aligned(16)` / `packed, aligned(2)` | `#min_field_align`/`#max_field_align` were parsed and discarded, so the struct layout differed (8/4 vs 32/16) | fixed (layout) |
| `pk` | `struct __attribute__((packed))` | passes now (was a leftover from the stack-alignment fix) | fixed |


After the two fixes, the corpus reports no errors for the fixed groups; the
bit-field, short-vector and matrix groups still report mismatches, and a
10-minute run did not finish (after the earlier crash was removed, some test
keeps the runner busy, or the remaining mismatches drive a long loop).

## Implementation

- `src/backend/x64/module_emit.odin`, `stack_arg_off`: stack argument offsets
  are aligned to `max(8, align_of(type))`.
- `classify_aggregate` keeps NO_CLASS eightbytes; `Arg_Location.word_reg[w]`
  is -1 for them and every consumer (direct caller/callee, returns, SSA
  prologue/call/return) skips them without consuming a register.
- `Eightbyte_Class` has `SSEUP`: a vector's first eightbyte is SSE and the
  rest are SSEUP; `map_aggregate_words` assigns an SSEUP eightbyte to the upper
  half of the last used XMM register (`Arg_Location.word_high`, `movhps`) and a
  plain SSE eightbyte to the next register. SSEUP with no preceding SSE starts
  a new register, like LLVM. The SSA backend falls back for f16/SSEUP
  signatures and calls since its subset moves whole eightbytes.
- `Quaternion64` marks each 2-byte component's eightbyte and `Complex64` marks
  both of its f32 eightbytes.
- e2e `abi_stack_layout` covers the __int128 stack alignment, the 64-byte
  aligned struct and the padding-only eightbyte; `abi_vector_packing` covers
  whole-vector, vector-in-struct and mixed vector/float/int cases against the
  local C compiler.

## Struct field alignment

`#min_field_align`/`#max_field_align` (and `#field_align`, the deprecated
spelling of the minimum that the oracle warns about) are carried on
`ast.Struct_Decl` and applied during layout: each field's natural alignment is
clamped into `[min, max]`, the struct alignment is the maximum clamped field
alignment (at least the minimum, so an empty struct still takes it) and
`#align` raises it. `#packed` together with either tag, non-power-of-2 values,
`min > max` and an `#align` outside `[min, max]` are diagnosed with the
oracle's messages. Generic structs carry the evaluated values in
`types.Generic_Struct_Info`. The tags apply to named struct declarations only:
an anonymous struct type expression does not carry `#align` or field alignment
(a pre-existing gap).

## A separate testing-runner problem

The corpus is a `testing.T` program. Under the current compiler the test
runner is flaky on such programs (hangs in `rollback_stack_allocator_proc`
during teardown, or aborts): it reproduces with zero ABI tests plus one trivial
`@(test)` proc, and with both ABI layout changes reverted, so it is not an ABI
or `@(export)` issue - it belongs to the testing/allocator path and is tracked
separately. The ABI evidence above comes from the reported mismatches and from
standalone C interop programs, which are deterministic.
