# core:archive/zip performance audit

## Headline

The reported "~300x slower than the oracle" is an audit artifact: the
oracle-built merged zip suite takes **122 s**, not ~1 s. Measured head to head
on the same 71-test merged program (identical stdout, identical pass/fail
list), odinc takes **290 s**, i.e. **2.38x** slower, not 300x.

There is no single O(n^2) miscompile. The gap is the sum of three effects:

1. the direct emitter produces unoptimized scalar code (no register
   allocation, no inlining, no auto-vectorization),
2. CPU feature detection never turns on the hardware checksum/crypto paths,
   because `intrinsics.x86_cpuid` is an unimplemented builtin that silently
   returns zeros,
3. a few library-level hot spots amplify (1) and (2) (deflate window slide,
   inflate match copy, zero fill in the test's reader).

## Per-test times, merged suite (seconds)

assets for the zip suite are not present in this Odin checkout, so many tests
fail identically in both builds; times are still meaningful.

| test | oracle | odinc | ratio |
|---|---:|---:|---:|
| test_write_large | 91.39 | 202.55 | 2.2x |
| test_write_aes | 11.20 | 37.07 | 3.3x |
| test_write_stream_memory | 5.61 | 15.28 | 2.7x |
| test_write_streamed | 4.42 | 13.52 | 3.1x |
| test_stream_members | 2.29 | 3.19 | 1.4x |
| test_stream_threads | 1.50 | 2.23 | 1.5x |
| test_write_methods | 1.09 | 3.21 | 2.9x |
| test_write_lzma_streamed | 0.93 | 2.97 | 3.2x |
| test_legacy_bomb_memory | 0.75 | 2.12 | 2.8x |
| test_stream_progress | 0.73 | 1.69 | 2.3x |
| test_stream_forward_pass | 0.51 | 2.63 | 5.2x |
| test_write_aes_secrets_freed | 0.48 | 0.79 | 1.6x |
| test_write_many | 0.34 | 0.96 | 2.9x |
| test_write_errors | 0.16 | 0.42 | 2.6x |
| test_update_torn_stream | 0.10 | 0.40 | 4.1x |
| **all 71 tests** | **122.1** | **290.2** | **2.38x** |

`test_write_large` alone is 111 s of the 168 s excess: it writes 4.83 GB of
zeros through level-1 deflate and reads it back.

## Where test_write_large spends its time

Same program (zip write + extract of 512 MiB of zeros), both builds:

| phase | oracle | odinc | ratio |
|---|---:|---:|---:|
| write (deflate + crc32 + zero reader) | 8.51 s | 18.28 s | 2.15x |
| read (inflate + crc32) | 0.66 s | 3.66 s | 5.6x |

Component microbenchmarks over 512 MiB:

| component | oracle | odinc | ratio |
|---|---:|---:|---:|
| zero-fill loop (test reader) | 202 MB/s | 108 MB/s | 1.9x |
| `hash.crc32` | 1941 MB/s | 183 MB/s | 10.6x |
| scalar CRC-32 slicing-by-16 (standalone) | 199 MB/s | 224 MB/s | 1.1x faster |
| streaming deflate level 1 | 73.7 MB/s | 41.4 MB/s | 1.8x |
| one-shot deflate level 1 | 129.4 MB/s | 67.5 MB/s | 1.9x |
| inflate | ~1450 MB/s | ~210-415 MB/s | ~4x |

Retired instructions (perf stat, deterministic under machine load) for the
same 512 MiB workloads are the cleanest code-quality measure:

| workload | oracle | odinc (HEAD) | odinc (with the peephole below) |
|---|---:|---:|---:|
| zero fill | 19.90 G | 22.04 G | 22.05 G |
| `hash.crc32` | 1.27 G (hardware) | 21.51 G | 20.28 G |
| streaming deflate | 22.81 G | 79.65 G | 68.54 G |

So the deflate gap is a flat 3x in executed instructions, the crc32 gap is
16x (all of it the disabled hardware path), and the zero-fill loop is only
1.1x - its wall-time gap is memory-bound, not instruction-bound.

## Profiles

Mixed compress+inflate workload, per-function sample share (oracle from
`perf report`; odinc via an `ODINC_DEBUG_SYM_MAP` dump of procedure offsets):

| function | oracle | odinc |
|---|---:|---:|
| deflate_slide | 53.3% | 51.9% |
| deflate_block_quick | 6.8% | 9.4% |
| inflate_copy128 | 6.0% | 9.4% |
| inflate_decompress | 2.2% | 6.4% |
| inflate_store_u8x16 | 4.3% | 3.7% |
| deflate_load_u64 | 2.7% | 3.3% |
| inflate_copy_match | 2.9% | (inlined into copy128) |
| inflate_take_fast | 0.8% | 1.9% |
| total samples | 6107 | 9622 (1.58x) |

`deflate_slide` is a 64K-element `max(position - 32000, 0)` loop run every
32 KB: odinc emits ~40 instructions per element (bounds checks, push/pop
operand traffic, `movabs+imul` for `*2`, branches instead of `cmov`), the
oracle ~12. It is 52-57% of the write path in both builds.

## Root causes

1. **No optimizing backend.** The direct emitter is a stack machine: every
   intermediate value is stored to `[rbp-N]`, binary operands go through
   push/pop, helper procs are real calls (no inlining), loops are never
   vectorized and selects are branches, not `cmov`. That accounts for the
   broad 1.5-3x across all tests (and ~4x on inflate, whose hot helpers the
   oracle inlines).
2. **CPU feature detection is dead.** `intrinsics.x86_cpuid` has no backend
   implementation: sema creates a bodyless stub and the emitted call returns
   zeros (verified: `x86_cpuid(0,0)` returns max_leaf 0). Every runtime
   dispatch that consults CPU features - directly (`core:hash` crc32/adler32)
   or via `core:sys/info.cpu_features()` (AES, chacha20, SHA, JPEG) -
   therefore takes the portable fallback: CRC-32 stays on slicing-by-16
   (10x slower than pclmul/crc32), AES stays on `ct64` (test_write_aes 3.3x),
   adler32 and GHASH likewise.
   This is a real compiler bug, but it cannot be fixed by wiring up `cpuid`
   alone: `llvm.x86.*` foreign intrinsics (pclmulqdq, aesni, AVX2) are
   deliberately stubbed to return zero (`is_stub_runtime_foreign`), so
   enabling the hardware paths without implementing those instructions would
   produce wrong checksums and ciphertext. The correct fix is to implement
   `cpuid`/`xgetbv` and the 128-bit pclmul/aesni instruction lowering (this
   CPU has no AVX-512/VAES/vpclmulqdq, so the 128-bit paths suffice here),
   then re-audit every consumer of `cpu_features()` (chacha20 AVX2, JPEG,
   SHA, adler32 ... have 256-bit paths that odinc cannot execute in YMM).

## What was fixed in this session

- `src/backend/x64/encoder.odin`, `module_emit.odin`: integer binary
  expressions with an `Int_Literal` right operand now use immediate
  instruction forms (`add/sub/and/or/xor/cmp r64, imm32`, `imul r64,r64,imm32`,
  `shl/shr/sar r64, imm8`) instead of push/evaluate/pop through the stack.
  Semantics are unchanged (same normalization, shift counts >= 64 fall back to
  the generic path); verified by a 5364-line differential program compiled by
  the old and new compilers (byte-identical) and by the full test suite.
  Instruction-count effect (perf stat, deterministic under machine load):

  | workload (512 MiB) | before | after |
  |---|---:|---:|
  | deflate stream | 79.65 G | 68.54 G (-14%) |
  | crc32 | 21.51 G | 20.28 G (-5.6%) |
  | zero fill | 22.04 G | 22.05 G (unchanged) |
  | zip write+read benchmark | 152.95 G | 138.90 G (-9.2%) |

- `src/backend/x64/emit_cache.odin`: `ODINC_DEBUG_SYM_MAP=<file>` writes
  `offset name` for every emitted procedure, so perf profiles of odinc output
  (which has no symbol table) can be symbolized. Text base is 0x400000 plus
  the text file offset; for dynamic executables `text_off = align16(e_entry -
  0x400000 + 33)`.

## Follow-ups (not done here)

- Implement `cpuid`/`xgetbv` and the 128-bit pclmulqdq/aesni LLVM intrinsics,
  then re-run the zip and crypto suites before enabling detection.
- `deflate_slide` would benefit hugely from vectorizing simple elementwise
  array loops (or from a library rewrite), and inline heuristics for small
  procs would help inflate.
- Pre-existing shift semantics difference found while validating (unchanged
  by this work): for shift counts >= 64 on narrow types the oracle yields
  the mathematically correct 0 (or sign) while odinc emits the x86-masked
  result, e.g. `u8(x) << 64` returns `x` in odinc and `0` in the oracle. The
  dynamic shift path only guards `.Int/.I64/.U64`.
- `ir.test_pair_values_differential` fails identically with and without
  these changes at HEAD (`pair_string_eq (linear): ssa backend exit 10 !=
  direct emitter exit 15`), and `check_bst_under_150ms` misses its gate on a
  loaded machine - neither is caused by this work.
