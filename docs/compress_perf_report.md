# inflate_sinks_fuzz / compress performance audit

## Headline

The compress suite's `inflate_sinks_fuzz` outlier (odinc 17 s vs oracle
1.4 s in the chunked run) is dominated by two specific codegen
deficiencies, both now fixed:

1. **Variable-size copies were byte-at-a-time.** `mem_copy`/`mem_move`,
   the `copy` builtin (via `runtime.copy_slice_raw`), append growth and
   aggregate assignment all go through `emit_runtime_byte_copy`, which
   emitted a one-byte load/store loop. The oracle calls libc
   `memmove`/`memcpy`.
2. **Thread-local globals cost a `gettid` syscall each.** Every access to
   a `@(thread_local)` global (including `context`, which the runtime and
   every allocator/random call reads) called the TLS registry helper:
   `gettid` + spinlock + linear scan of the block registry. A focused run
   made **3.42 million `gettid` calls**; the oracle makes none.

After both fixes, a fixed-seed copy of `inflate_sinks_fuzz` goes from
**6.57 s / 41.3 G instructions** to **2.84 s / 22.4 G** (oracle:
**1.19 s / 9.1 G**). The remaining 2.4x is inherent to the direct
emitter (no inliner, no register allocator, no auto-vectorization), see
"What remains inherent" below.

## Method

- Focused program: `tools/mk_official_test.py --chunk 1 1` over
  `tests/core/compress`, with `main` reduced to one `inflate_sinks_fuzz`
  call, plus `rand.reset(1234)` for a deterministic workload (the test
  otherwise seeds the chacha8 generator from system entropy, so every run
  does a different amount of work).
- Oracle: official `odin` from `/home/server/code/Odin`, same source.
- odinc profiles are symbolized through `ODINC_DEBUG_SYM_MAP` (procedure
  offsets) and a `.symtab` appended to the emitted ELF; text base is
  `0x400000 + align16(e_entry - 0x400000 + 33)` for dynamic executables.
- Instruction counts: `perf stat -e instructions:u` (deterministic, unlike
  wall time on a loaded machine).

## Instruction counts (fixed seed, same program)

| build | instructions | branches | wall |
|---|---:|---:|---:|
| oracle | 9.14 G | 1.18 G | 1.19 s |
| odinc before | 41.32 G | 7.57 G | 6.57 s |
| odinc with both fixes | 22.39 G | 1.99 G | 2.84 s |

`gettid` alone: 3,420,031 syscalls per run (odinc before), 0 for the
oracle (`strace -c`).

## Profiles (self time, fixed seed)

oracle:

| function | share |
|---|---:|
| runtime::default_random_generator_proc | 10.7% |
| deflate_find_match (Deflate + Deflate64) | 16.5% |
| runtime::assert | 7.6% |
| runtime::_append_elem | 5.4% |
| rand::int63_max | 5.2% |
| __memmove_avx_unaligned_erms | 4.7% |
| deflate_block_level | 7.5% |
| runtime::conditional_mem_zero | 4.1% |
| chacha8rand_refill_simd128 | 2.0% |

odinc before:

| function | share |
|---|---:|
| [kernel, unresolved: gettid] | ~26% |
| __odinc_literal_... (quarter_round, not inlined) | 7.0% |
| default_random_generator_proc | 5.4% |
| copy_slice_raw (byte loop) | 27.1% |
| deflate_block_level | 2.6% |
| deflate_find_match | 2.4% |
| crc32 (software) | 2.1% |

odinc after:

| function | share |
|---|---:|
| __odinc_literal_... (quarter_round) | 19.0% |
| default_random_generator_proc | 15.6% |
| copy_slice_raw | 9.1% |
| deflate_block_level$173 | 6.7% |
| deflate_find_match$166 | 5.7% |
| crc32 | 4.0% |
| equal | 3.4% |
| deflate_slide | 2.4% |
| conditional_mem_zero | 2.3% |
| adler32 | 2.0% |

No kernel samples remain in the odinc profile after the TLS fix.

## Root causes

1. `src/backend/x64/module_emit.odin`, `emit_runtime_byte_copy`: a
   one-byte loop. Fixed with an eight-byte block loop and a `rep movsb`
   path for copies of 128 bytes and more (ERMS/FSRM do wide block moves
   in hardware), keeping the byte loop for the tail. This is the
   primitive behind `copy`/`mem_copy`/`mem_move`, append growth and
   aggregate copies.
2. Thread-local storage: dynamic executables now get a real `PT_TLS`
   segment from the built-in linker, and accesses are `mov rax, fs:[0]` +
   `lea rax, [rax - disp]` against the thread pointer, exactly like the
   oracle. `gettid`/registry is kept only for freestanding outputs (no
   loader to set up TLS). This also removes the 128 KiB registry from
   `.data` in dynamic outputs.

## What remains inherent

- **No inliner.** `quarter_round` is `#force_inline` in the runtime's
  chacha8 SIMD refill; odinc emits it as a real procedure, and it is now
  the top self-time entry (19%). Same for `__memmove`-style library
  helpers.
- **Stack-machine codegen.** Every intermediate goes through `[rbp-N]`;
  operand pushes/pops, no register allocation, no CSE, no strength
  reduction. This is the bulk of the remaining 2.4x.
- **No CPU feature detection.** `intrinsics.x86_cpuid` is a stub, so
  `crc32`/`adler32` stay on the software paths (crc32 4.0%, adler32 2.0%
  here; the gap is much larger on checksum-heavy workloads).
- **No vectorization.** deflate/inflate helpers that the oracle
  auto-vectorizes stay scalar.

## Files changed

- `src/backend/x64/module_emit.odin`: block/`rep movsb` copy;
  `fs`-relative TLS for dynamic outputs; PT_TLS metadata; registry only
  when freestanding.
- `src/backend/x64/emit_cache.odin`: cache the TLS alignment.
- `src/linker/dynamic.odin`: emit `PT_TLS`.
- `src/driver/driver.odin`: pass the TLS image to the linker.
- `tests/e2e.sh`: `mem_copy_block_and_tail` regression (block/tail sizes,
  unaligned destinations, both overlap directions, a 100 KB copy); the
  existing `thread_local_local` (freestanding registry) and
  `thread_local_isolation` (dynamic `fs` path) cover TLS.
