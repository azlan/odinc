# CPU feature detection audit

`intrinsics.x86_cpuid` and `intrinsics.x86_xgetbv` were stub procedures that
returned zero, so `core:sys/info.cpu_features()` was empty and every CPUID
consumer took a fallback path. The backend now emits the real `cpuid` and
`xgetbv` instructions (`emit_cpuid_call` / `emit_xgetbv_call` in
`src/backend/x64/module_emit.odin`).

Running real CPUID is only safe because the feature bits it reports are
filtered: the stdlib picks hardware paths at startup from those bits, and most
of the `llvm.x86.*` declarations they lead to are stubs whose bodies return
zero. `CPU_FEATURE_CLEARS` (`src/backend/x64/intrinsics.odin`) clears a feature
bit while the instructions behind it are not lowered, so CPUID executes for
real but consumers stay on their verified fallback. `emit_lowered_intrinsic`
implements the intrinsics that *are* lowered; a feature is removed from the
clear list only once its whole hardware path is lowered and verified.

## Consumers

| Consumer | Feature check | Underlying intrinsics | Status |
| --- | --- | --- | --- |
| `core/sys/info` `cpu_features()` | CPUID leaves 0/1/7 + XGETBV | `x86_cpuid`, `x86_xgetbv` | real CPUID; unsafe bits masked |
| `core/hash/crc32_amd64.odin` | `pclmulqdq`, `sse4.1`, `xsave`/`osxsave`/`avx`, `avx2`, `vpclmulqdq`, XGETBV | `pclmulqdq`, 128-bit SIMD, AVX2/VPCLMULQDQ | 128-bit path **enabled and verified**; 256-bit path off (`avx2` masked) |
| `core/hash/crc64_xz_amd64.odin` | same as CRC-32 | same | 128-bit path **enabled and verified**; 256-bit off |
| `core/hash/adler32_amd64.odin` | `osxsave`, `avx`, XGETBV, `avx2` | AVX2 integer ops (`vpsadbw`, `vpmaddubsw`, ...) | off (`avx`, `avx2` masked) |
| `core/crypto/_aes/hw` `is_supported` | `sse2`, `ssse3`, `sse4.1`, `aes` | AES-NI (`aesenc`, `aesdec`, `aesimc`, `aeskeygenassist`) | off (`aes` masked) |
| `core/crypto/_aes/hw` `is_ghash_supported` | above + `pclmulqdq` | `pclmulqdq`, AES-NI | off (requires `aes`) |
| `core/crypto/_aes/hw` `is_vaes_supported` | above + `avx`, `avx2`, `vaes` | VAES/AVX2 | off |
| `core/crypto/_chacha20/simd128` | `sse2`, `ssse3` | 128-bit SIMD add/xor/rotate/shuffle | **enabled** (output identical to oracle) |
| `core/crypto/_chacha20/simd256` | `avx`, `avx2` | AVX2 | off |
| `core/crypto/legacy/sha1` hw intel | `sse2`, `ssse3`, `sse4.1`, `sha` | SHA-NI + SSE4.1 | off (`sha` masked) |
| `core/crypto/sha2` sha256/sha512 hw intel | `sse2`, `ssse3`, `sse4.1`, `sha` | SHA-NI | off |
| `core/image/jpeg` `jpeg_save_avx2` | `avx`, `avx2` | AVX2 | off |
| `core/time/perf` `x86_has_invariant_tsc` | CPUID leaf `0x8000_0007` EDX bit 8 | `x86_cpuid` | **enabled** (real value; RD(T)SC is implemented) |
| `base/runtime/procs_uefi_amd64.odin` | XSAVE setup | `x86_cpuid`, `x86_xgetbv` | UEFI only, not a Linux target |

## Feature bits

| Register | Cleared | Kept (real CPUID) |
| --- | --- | --- |
| leaf 1 ECX | fma, aes, avx, f16c, rdrand | sse3, pclmulqdq, ssse3, sse4.1, sse4.2, popcnt, xsave, osxsave |
| leaf 1 EDX | - | all |
| leaf 7/0 EBX | bmi1, avx2, bmi2, avx512f/dq/ifma/pf/er/cd/bw/vl, rdseed, adx, sha | erms, ... |
| leaf 7/0 ECX | avx512vbmi/vbmi2, vaes, vpclmulqdq, avx512vnni/bitalg/vpopcntdq | prefetch, pku, ... |
| leaf 7/0 EDX | avx512vp2intersect, avx512fp16 | ... |
| leaf 7/1 EAX | avx512bf16 | ... |

`xgetbv` is not filtered: XCR0 is OS state, and every AVX consumer also checks
an AVX feature bit, which is masked.

## Lowered intrinsics

`src/backend/x64/intrinsics.odin`:

- `llvm.x86.pclmulqdq` - `pclmulqdq`; the immediate is constant at all stdlib
  call sites, with a four-way runtime dispatch otherwise.
- `llvm.x86.sse42.crc32.32.8`, `.32.16`, `.32.32`, `.64.64` - the SSE4.2
  `crc32` instruction (CRC32C polynomial, *not* the IEEE polynomial
  `core:hash` uses for zip/gzip; the stdlib CRC-32 never calls it).

## Also fixed: bit set ordering

`cpu_features() >= required` relied on `<=`/`>=` meaning subset/superset for
bit sets, but the backend compared the backing integers numerically, so e.g.
`{c} >= {a, b}` was true (4 >= 3). Without the fix the masking above would not
even be consulted correctly. See commit `x64: bit set ordering compares by
subset/superset`.

## Verification

- `core:hash` official suite: 25/25 pass, identical to the oracle, with the
  128-bit CRC-32/CRC-64 hardware path enabled.
- `core:crypto` official suite: no failing tests up to the pre-existing
  `crypto/noise` abort (also present in the baseline build).
- `core:time` official suite: identical output.
- `core:archive/zip` official suite (assets absent in this checkout): our
  output is byte-identical to the oracle's.
- `ozip` example built with both compilers: archives byte-identical, members
  identical, list/test/unpack agree.
- e2e regressions: `cpuid_xgetbv`, `crc32_hw_matches_bitwise`,
  `crc32c_instruction`, `bitset_subset_compare`.

## Instruction counts

`perf stat -e instructions`, 20 x 16 MiB buffer, odinc before (CPUID stub)
vs after:

| Workload | Before | After | Change |
| --- | --- | --- | --- |
| `hash.crc32` | 13.42 G | 10.53 G | -22% |
| `hash.crc64_xz` | 13.69 G | 9.93 G | -27% |
| `hash.adler32` | 6.31 G | 6.32 G | unchanged (AVX2 path off) |
| `ozip create` (80 MB) | 229.0 G | 228.3 G | -0.3% (deflate dominates) |
| `ozip test` (80 MB) | 9.54 G | 8.81 G | -8% |

Checksums are identical before and after in all cases.

## Remaining hardware paths

AES-NI (and therefore GHASH/VAES), SHA-NI, and every AVX/AVX2/AVX-512 path
(adler32 SIMD, 256-bit CRC folding, ChaCha20 256-bit, JPEG save). Each stays off
until its intrinsics are lowered; enabling one means implementing its whole
instruction path and removing the bit from `CPU_FEATURE_CLEARS`.
