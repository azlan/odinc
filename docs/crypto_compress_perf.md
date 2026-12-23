# crypto / compress runtime performance plan

Status note: both suites are *correct* under odinc (differential-tested
against the oracle); they are slow. This document records the plan to close
the runtime gap. It does not change any defaults.

## Baseline facts

| suite | odinc | oracle | ratio |
| --- | --- | --- | --- |
| core:crypto (official tests, merged) | 216-271 s | 33-39 s | 5.4x instructions (~5.5x wall); see Phase 0 below |
| core:compress (official tests, merged) | 5848.2 G (N=2) | 2885.3 G (N=2) | 2.03x instructions (~1.7x wall); see "Phase 0 results (compress)" |

Both binaries run the same Odin source; the difference is generated-code
quality. The oracle compiles with LLVM at Odin's default `-o:minimal`, which
already runs mem2reg, SROA, early-cse, always-inline and simplifycfg (at
`-o:speed` it is another 4.9x fewer instructions on crypto). odinc's default
backend is the direct x64 emitter: a non-optimizing stack machine where every
local lives in a stack slot and is spilled after each operation.

## Where the time goes (hypotheses, to be confirmed by profiling)

The hot paths are bit readers/writers, Huffman code construction, CRC table
lookups, memcpy-style loops, block-cipher rounds, hash mixers and big-integer
helpers. All are tight loops built from:

- tiny procedures (`#force_inline` helpers) that are real calls in
  `-o:minimal` builds;
- repeated slice-header loads (`s.len`, pointers) that are never kept in
  registers;
- bounds checks on every indexed access;
- shifts/masks/multiplies with no strength reduction or CSE;
- byte/word swaps and table lookups with no addressing-mode folding.

## Measurement harness (phase 0 - do this first)

The machine is shared, so wall time is not an arbiter. Use:

```sh
# build the suite binary both ways
ODIN_ROOT=/home/server/code/Odin ./bin/odinc build <suite> -o /tmp/crypto_direct
ODIN_ROOT=/home/server/code/Odin ./bin/odinc build <suite> -o /tmp/crypto_ssa -backend:ssa
perf stat -e instructions:u -r 5 /tmp/crypto_direct
perf record -g -- /tmp/crypto_direct
```

Record for each suite: retired instructions, top-20 self-cost procedures,
and the per-procedure direct-vs-SSA instruction delta for the hot set.
Also confirm the oracle harness's build mode (`-o:speed` vs debug): if the
official suite is built at `-o:speed` and odinc is measured at `-o:minimal`,
part of the ratio is a build-mode handicap and the comparison must be
like-for-like.

## Phase 0 results (2026-12-19)

Measurement only - no compiler change came out of this round. Artifacts
(merged sources, binaries, perf data, emit maps) live in `/var/tmp/phase0-crypto`.

### Setup and the like-for-like check

- The official crypto test directory is merged into one program with
  `tools/mk_official_test.py --chunk 1 1` (57 tests, assets mirrored as
  `tools/official_chunks.sh` does), then built once per backend from that one
  source.
- Oracle: `/home/server/code/Odin/odin` (dev-2026-12:210bf08f5). odinc: this
  worktree.
- **Oracle build mode: the default, `-o:minimal`.** The harness passes no
  `-o` flag, and Odin defaults to optimization level 0 (not `-o:speed`, not
  `-debug`). LLVM at level 0 is not an unoptimized build either: it runs
  mem2reg, early-cse, always-inline, SROA and simplifycfg, so the oracle
  baseline already includes the passes that matter most here. odinc has a
  single codegen mode; `-o:` flags do not select optimizations.
- Instruction counts (`perf stat -e instructions:u`) decide: the tests draw
  random keys/nonces, so instructions vary 10-25% between runs of the same
  binary. Wall time is on a shared machine and only indicative.
- Machine: Intel i7-7820HQ (8 threads), Linux x86-64.

### Measurements

| build | instructions (perf stat, mean of N) | wall | N |
| --- | --- | --- | --- |
| oracle `-o:speed` (optimized ceiling) | 62.9 G +-24% | 6.6 s | 2 |
| oracle `-o:minimal` (harness default) | 308.6 G +-9.6% | 32.9 s | 3 |
| odinc direct | 1657.7 G +-10.8% | 271 s (loaded machine; 216 s on the first harness run) | 2 |
| odinc `-backend:ssa` | not runnable: segfault | 2.0 s before the crash | 2 |

(Re-check at main `a079e39`: SSA runs the suite but fails `test_argon2id`;
1675 G vs 1514 G for direct at that HEAD, single runs - no win. Details in
"SSA experiment".)

Ratios: odinc direct / oracle default = **5.4x instructions** (~5.5x wall);
odinc direct / oracle `-o:speed` = **26x**; oracle default / oracle speed =
4.9x. The old "~8x" baseline was a wall-time measurement (330 s vs 42 s); with
the current tree the wall ratio is 5.5x and the instruction ratio 5.4x.

### Where the instructions go (odinc direct, top self cost)

`perf record -e instructions:u -F 999 -g` over a full run, 252,295 samples
(99.99% mapped to procedures) through the emit map (`ODINC_DEBUG_SYM_MAP` offsets, text
base from prologue consensus; no symbol table is linked into odinc output).

| # | odinc direct | share | SSA-emittable? | static size direct -> SSA |
| --- | --- | ---: | --- | --- |
| 1 | `__pkg9$add_u64` (math/bits) | 34.1% | no - multi-return assignment | 384 -> 384 B |
| 2 | `__pkg9$mul_u64` (math/bits) | 16.6% | no - 2-word arithmetic | 300 -> 300 B |
| 3 | `__pkg44$_dq_round_simd128` (chacha simd) | 8.9% | no | 6388 -> 6388 B |
| 4 | `__pkg65$keccak_permute` (sha3) | 4.1% | yes | 2648 -> 2788 B (worse) |
| 5 | `__pkg103$_fma2` (crypto bigint) | 3.4% | yes | 862 -> 416 B |
| 6 | `__pkg79$fe_carry_mul` (curve448) | 3.3% | yes | 33443 -> 24781 B |
| 7 | `__pkg52$_mm_aesenc_si128` | 2.6% | no | - |
| 8 | `__pkg103$_i62_montymul` | 2.4% | no | 4594 -> 4594 B |
| 9 | `__pkg103$div_rem_u32` | 2.1% | yes | 1062 -> 556 B |
| 10 | `__pkg53$gctr_hw` (AES-GCM) | 2.1% | no | - |
| 11 | `__pkg79$fe_carry_square` | 1.7% | yes | 18794 -> 14317 B |
| 12 | an anonymous literal proc | 1.5% | no | - |
| 13 | `__pkg43$csel_u32` (subtle) | 1.3% | yes | 92 -> 90 B |
| 14 | `__pkg61$fe_carry_mul` (poly1305) | 1.3% | yes | 3216 -> 2359 B |
| 15 | `__pkg43$u32_gt` | 1.2% | yes | 116 -> 112 B |

By package: `__pkg9` (math/bits) alone is **52%** of all instructions,
chacha simd 9.7%, crypto bigint 8.6%, curve448 field 5.3%, sha3 4.4%.

Against the oracle profile (same source, symbol-bearing binary):

| procedure | oracle % | oracle G | odinc % | odinc G | ratio |
| --- | ---: | ---: | ---: | ---: | ---: |
| math_bits::add_u64 | 30.5 | 94.1 | 34.1 | 564.5 | 6.0x |
| math_bits::mul_u64 | 7.4 | 22.7 | 16.6 | 274.9 | 12.1x |
| sha3 keccak_permute | 11.9 | 36.7 | 4.1 | 68.5 | 1.9x |
| field_curve448::fe_carry_mul | 6.2 | 19.3 | 3.3 | 54.0 | 2.8x |
| bigint _i62_montymul | 4.9 | 15.0 | 2.4 | 40.4 | 2.7x |
| bigint div_rem_u32 | 4.3 | 13.4 | 2.1 | 35.5 | 2.6x |
| field_curve448::fe_carry_square | 2.9 | 8.9 | 1.7 | 27.4 | 3.1x |
| field_poly1305::fe_carry_mul | 2.3 | 7.1 | 1.3 | 20.7 | 2.9x |
| subtle::csel_u32 | 1.2 | 3.7 | 1.3 | 21.4 | 5.7x |
| aes gctr_hw | 1.2 | 3.7 | 2.1 | 35.3 | 9.5x |
| ghash | 0.9 | 2.6 | 1.0 | 16.6 | 6.3x |
| sha2_transf | 1.3 | 4.0 | 0.9 | 14.1 | 3.6x |

(Per-procedure G = share x total instructions; shares from different runs of
a random workload, so the ratio carries a few percent error. The oracle's
5.8% `runtime::bounds_check_error_contextless` entry is a symbol-smear
artifact - nothing can call the bounds panic that often and still pass.)

### Per-test split

One timed run each (the merged harness wraps every test with `MERGE_TIME`;
odinc's column ran under load, so its numbers are inflated uniformly, but
the ranking and ratios are indicative):

| test | oracle s | odinc s | ratio |
| --- | ---: | ---: | ---: |
| test_supported_protocols | 18.46 | 213.3 | 11.6x |
| test_ecdsa | 2.53 | 47.6 | 18.8x |
| test_rsa_private_key | 4.15 | 20.7 | 5.0x |
| test_turboshake | 3.62 | 8.9 | 2.5x |
| test_hash | 3.15 | 8.5 | 2.7x |
| test_pbkdf2 | 0.71 | 3.4 | 4.8x |
| test_p384_scalar_mul | 0.32 | 2.3 | 7.3x |
| test_chacha20 | 0.14 | 1.8 | 13.2x |
| test_aes | 0.13 | 1.5 | 11.6x |
| test_aes_ctr_counters | 0.14 | 1.3 | 9.0x |
| test_ecdh | 0.04 | 0.9 | 22.2x |
| test_rsa_dec_pms | 0.04 | 0.9 | 21.8x |
| ... | | | |
| total (57 tests) | 34.0 | 314.3 | 9.2x |

`test_supported_protocols` is 54% of the oracle time and 68% of odinc's -
it is the suite's own driver over every registered protocol/vector, so the
big-integer and field kernels below are mostly its work.

### Attribution

The total gap is 1349 G instructions (all odinc numbers in this section are
at a3615fa, the worktree HEAD; the SSA re-check below is at a079e39). Of that:

- **`add_u64` + `mul_u64`: +723 G = 54% of the gap.** These are 5-10 line
  multi-return helpers called from every big-int/field operation. The direct
  emitter gives each one a 160-byte frame, spills every argument and result
  through `[rbp-N]`, and the caller spills around the call as well (384/300
  bytes of code vs the oracle's 53/27). Neither the inliner nor SSA can touch
  them today.
- **Stack-machine overhead everywhere else** (spills, no CSE, no addressing
  modes, no strength reduction): the remaining procs are each 2-10x the
  oracle's count - field mul 2.8x, montymul 2.7x, div 2.6x, ghash 6.3x,
  csel 5.7x, chacha quarter-round ~40x (147 G vs ~3 G; the oracle inlines it
  into stream_blocks).
- **Bounds checks: ~0.2% of instructions** (8407 static check sites; only
  0.11% of samples land on a check branch, x2 for its compare). The hot
  crypto loops index fixed-size arrays with unrolled/constant indices, so
  most checks are already elided. Not a lever for this suite.
- **SSA**: see below - even ignoring the crash, its reach is a quarter of
  the instructions.

### SSA experiment

Coverage from `-show-timings`: **872 procedures SSA-emitted, 863 fell back to
the direct emitter** (50.2%). Static code: the 872 emitted procedures shrink
1.38x (1.126 MB -> 0.814 MB); the 887 fallback procedures are 2.734 MB of
unchanged direct code (71% of all code bytes).

Main fallback reasons: multi-return calls (63), unsupported lvalue (43),
`Unaligned_Store` (40), `Make` (28), runtime type id (18), `Mem_Zero` (16),
multi-return assignment (14), `Free` (8), aggregate literals (8).

`-backend:ssa` **cannot run the suite**: it segfaults (or asserts) in at
least 15 of the 57 tests - test_aead, test_aes, test_aes_ctr_counters,
test_noise_read_message_error_allocator, test_ecdh, test_ecdh_scalar_basemult,
test_edwards25519_sqrt_ratio_m1, test_ristretto255, test_ecdsa, test_ed25519,
test_poly1305, test_supported_protocols (54% of the suite's time), test_mldsa,
test_p384_sc_inv, test_p256_sc_inv. The first crash is in
`__pkg55$interleave_in` (AES bitslice), and `ODINC_DEBUG_SSA_SKIP=interleave_in`
still crashes. So there is no SSA-vs-direct delta to report for the suite;
the measured portion before the first crash is 4.6 G instructions in 2 s.

Weighting the direct profile by SSA reach: only **24.9% of executed
instructions are in procedures SSA can emit**. Even if those all got the
static 1.38x reduction, the suite would shrink by at most ~7%. And the two
hottest procedures (50.6% of instructions) are among the fallbacks.

Re-check at main `a079e39` (after M8.52: wider call-graph rule, two
parallel-copy fixes): coverage rises to **1093 emitted / 642 fell back
(63%)**, the suite now runs to completion instead of crashing, but
`test_argon2id` fails (1 error) and a single run takes 1675 G instructions
against 1514 G for the direct build at the same HEAD - no win, inside the
+-10% workload noise. The dominant fallbacks are unchanged: `add_u64`
(multi-return assignment), `mul_u64` (2-word arithmetic), and the SIMD
procedures (`_dq_round_simd128`, `gctr_hw`: simd/matrix locals).

### Inliner

A measurement-only build with the checked-tree inliner disabled
(`ODINC_NO_INLINE=1`; the patch was reverted, nothing is kept) runs the suite
in **1696.5 G instructions vs 1657.7 G with it (+2.3%)** - within the
+-7.5% run-to-run noise of this random workload. So the current inliner is
worth at most a few percent here. It removes 208 procedures from the final
program (1967 -> 1759 emitted) and grows the binary by 135 KB (4.91 -> 5.04
MB), yet cannot touch the dominant costs: `add_u64`/`mul_u64` are
multi-return procedures, and multi-return callees are on the inliner's
never-inline list by design. Those two are 50.6% of all instructions.

### Recommended next step

**Make the 64-bit add/mul helpers cheap** - they are half of all executed
instructions and 6-12x the oracle per procedure. `math_bits::add_u64` and
`mul_u64` are tiny multi-return procedures; the inliner skips multi-return
callees by design and the SSA backend cannot lower them. Two routes, both
verifiable on their own:

1. Backend intrinsic lowering (smallest change): lower
   `intrinsics.overflow_add`/`overflow_mul` - the whole body of these two -
   directly at the call site (add/adc/setc, mul), without a call frame. The
   direct emitter already knows both operations.
2. Or extend the checked-tree inliner to multi-return statement splicing
   (`sum, carry = f(x)`), which also covers other multi-return helpers.

Expected payoff: these two procedures are 50.6% of instructions with a
measured 6x/12x gap; removing the call, frame and argument/result spills
should cut their cost by a large fraction - a conservative 30% would be
~15% of the whole suite. Then re-assess SSA: it is currently no faster than
direct even where it runs (63% coverage at main), it fails `test_argon2id`,
and its ceiling is ~7% until multi-return assignment, 2-word arithmetic and
SIMD locals are covered. Inlining as it exists today is not a lever
(a few percent at most).

## Phase 1 results (2026-12-19): the add/mul helpers

Four direct-emitter changes on top of phase 0. Every number is
`perf stat -e instructions:u`; deltas the crypto suite cannot resolve (its
tests draw random keys, and one test alone - `test_ecdsa` - swings 4.7x
between runs) are decided on a deterministic bench: sha256 8 MiB,
chacha20 8 MiB, poly1305 8 MiB, 300x 2048-bit `big.Int` multiply, which
repeats to +-0.00%.

| step | crypto suite | det bench |
| --- | ---: | ---: |
| main baseline | 1657.1 G (N=2) | 14,188.9 M |
| 1. multi-assign results straight into simple locals (`98f69e8`) | 1339.0 G (N=2) | 14,089.3 M (-0.7%) |
| 2+3. CF-based overflow flag; overflow results into locals | 1232.4 G (N=2), rerun 1283.0 G | - |
| 4. multi-assign (separate RHS) stores into locals | 1323.1 G (N=2) | 13,928.9 M (2+3+4: -1.1% vs step 1) |
| 5. plain local assignment stores directly | 1430.9 G (N=4) | 13,853.7 M (-0.5%) |

The suite's random-input noise (+-10-25% per run) swamps everything after
step 1: the N=4 means of steps 1-3 and 1-5 differ by 12%, yet the
deterministic bench and a per-test timing comparison (all deterministic
tests agree within one shared load factor) show no regression - the
difference sits in the random-key tests. Static code size decreases at every
step (5.04 MB baseline -> 4.99 MB final), and `add_u64`'s emitted body went
384 -> 226 bytes (1.70x), `mul_u64` 300 -> 272.

The shipped state keeps all five changes:
- full e2e suite green (846/846; the bst timing gate is load-flaky and one
  `ir.test_passes_idempotent` segfault did not reproduce on rerun);
- self-host fixed point byte-identical (stage1 == stage2);
- official crypto suite differential pass: outputs identical to the oracle,
  0 failing tests (odinc 202 s vs oracle 31 s on that run).

Remaining gap: the final state is ~1431 G vs the oracle's 308.6 G (~4.6x by
instructions; 5.5x before phase 1). The two helpers are still the top self
cost procedures: their bodies are now mostly prologue/epilogue, argument
shuffling and the named-result return copies. Next levers, in order:
inline multi-return helpers (the call/frame overhead is now the majority of
their cost), then SIMD locals (`_dq_round_simd128`, `gctr_hw`) and the
register allocator.

## Phase 2 results (2026-12-19): multi-return helper inlining

`sema/inline.odin` now splices calls that produce several results instead
of leaving them as calls:

- the handled statement forms are `Multi_Assign` and `Init_Locals` (the
  checker desugars `a, b := f()` into the latter);
- one caller temp per result; every `return` in the callee body becomes
  assignments to those temps plus a labeled break out of a wrapper block
  (bare returns of named results are already desugared by the checker);
- the callee body is copied with its locals renumbered (existing machinery).
- Multi-return splicing is limited to straight-line callee bodies. Without
  that restriction an experimental revision did not self-host: the stage-1
  compiler segfaulted checking itself (invalid read in sema, a corrupted
  parameter). The trigger was a `#force_inline` multi-return helper
  containing a loop (`const_lookup_suffix`, which was never spliced before),
  so returns inside loops are unsupported for now.
- Automatic splicing (no `#force_inline`) applies to tiny helpers only
  (`INLINE_AUTO_STMT_MAX_NODES = 64` nodes), e.g. `math/bits.add_u64` (22
  nodes) and `mul_u64` (18).

| | crypto suite (instructions) | det bench | binary |
| --- | ---: | ---: | ---: |
| phase 1 final | 1430.9 G (N=4) | 13,853.7 M | 4.99 MB |
| phase 2 | **981.5 G (N=2, +-0.02%)** | **13,470.6 M** | 5.72 MB |

The suite drops **31.4%** and the deterministic bench 2.8%; the binary grows
14.8% (inlined copies). `add_u64` disappears from the det program entirely
(17 call sites inlined) and `mul_u64` keeps 2 of 14; in the crypto program 3
and 4 call sites remain. Compile time for the merged crypto program: 0.99 s
(was 0.82 s).

Remaining gap to the oracle: **981.5 / 308.6 = 3.2x** instructions (was 5.4x
before phase 1). Verified: official crypto output differential identical
(0 failing tests), self-host fixed point byte-identical.

## Phase 3 results (2026-12-19): multi-return sentinels, packed SIMD

### The self-host crash in multi-return splicing: root cause

`new_stmt` leaves `local`/`key_local`/`value_local` at 0, but -1 means
"absent". A spliced callee containing `for ch in s` (no key variable) was
copied with `key_local == 0`, so the For_String emitter wrote the
string-iteration state into the caller's local 0 - a parameter. That is a
layout-dependent corruption, which is why it crashed only in some compiler
builds. `45040fa` preserves the -1 sentinels (and copies `no_defer_scope`).

With the fix, multi-return splicing reaches a byte-identical self-host fixed
point even with the straight-line restriction removed. The restriction
stays anyway: without it the merged crypto suite still miscompiles
(`crypto/noise` panics with "invalid state for WriteMessage"), a second,
still open bug.

### Packed SIMD integer ops

`emit_simd_arith_mem` scalarized integer vectors lane by lane (a `u32x4`
add was 4 lanes x ~6 instructions) although float vectors already used SSE.
Every 16-byte chunk now uses the SSE2 packed op when the operation is
exactly element-wise (`paddb/w/d/q`, `psubb/w/d/q`, `pand`, `por`, `pxor`);
tail lanes stay scalar.

| | det bench | crypto suite |
| --- | ---: | ---: |
| before | 13,470.6 M | 981.5 G (N=2, phase 2) |
| packed SIMD | **13,086.3 M (-2.85%)** | 1107.1 G (N=2, +-13.4%) |

The deterministic bench repeats to +-0.00%, so its 2.85% is a real,
repeatable win; the suite difference is inside its random-input noise and
cannot resolve it. What remains in `_dq_round_simd128` is the rotates
(vector-count shifts, still scalar per lane) and the shuffles.

## Phase 4 results (2026-12-19): packed shifts and swizzles

Two more per-lane SIMD paths became real SSE:

- `emit_swizzle_expr` (the `simd.shuffle` shape) copied one element at a
  time. A 128-bit dword swizzle whose lanes all come from one operand is now
  a single `pshufd`.
- `emit_simd_binary`'s shift path shifted each lane separately. For one
  128-bit vector of dword lanes it checks that every count lane agrees
  (`pcmpeqd` + `pmovmskb`) and that the count is 0..31 (the scalar path masks
  the count by the hardware's 63, so larger counts keep the scalar path for
  exactness), then uses `pslld`/`psrld`/`psrad`. The count must be one dword
  with the rest zero: the packed shift reads its count from the low 64 bits,
  a broadcast vector would shift by a huge count.

| | det bench |
| --- | ---: |
| phase 3 end | 13,470.6 M |
| `pshufd` swizzle | 12,756.0 M |
| packed shifts | **12,630.2 M (-6.2% total)** |

The merged crypto suite passes (57/57); as before, its random-input noise
cannot resolve a few percent, so the deterministic bench decides.

### The second multi-return splicing bug: status

With the straight-line restriction removed (and the phase-3 sentinel fix),
the merged crypto suite misbehaves (`crypto/noise` panics: "invalid state for
WriteMessage") and the compiler segfaults compiling the noise-only program.
The crash is in `lex_tokens`, after `map_alloc_dynamic`, with a broken frame
chain and a rip that decodes as a privileged `in` instruction - i.e. memory
corruption, not a simple wrong value. Not root-caused. A lead: the spliced
locals are only partially copied (`Local` metadata such as `immutable`,
`by_ptr` and constant-value fields is dropped); a build that copies the whole
`Local` and rejects `#by_ptr` callees was made but could not be verified in
time. The straight-line restriction therefore stays.

The reported `@(test)`/testing.runner failures could not be reproduced with a
correctly built compiler: the e2e test-mode program and the minimal
`@(test) proc(t: ^testing.T)` repro ran 50-100 times each, unloaded and under
eight CPU hogs, without a hang or crash. Every failure observed during this
work happened while `bin/odinc` was being rebuilt concurrently (a build
rewrites the compiler in place while test runs exec it), which produces
exactly these hang/SIGILL/SIGSEGV-in-random-proc symptoms. Re-test after a
clean rebuild with no concurrent builds.

## Phase 5 results (2026-12-19): multi-return splicing fixed

The second splicing bug is fixed by copying the whole `checked.Local` for
every spliced callee local (instead of name/type/pos/any_int only) and by
rejecting `#by_ptr` callees. With both, the straight-line restriction is gone
and:

- the merged crypto suite passes, 57/57 (it miscompiled `crypto/noise`
  before);
- the self-host fixed point stays byte-identical (stage1 == stage2);
- the full e2e suite is 908 passed with only the two test-mode flakes
  (`odinc_test_mode_threaded_pool`, `odinc_test_mode_relative_output`);
- the deterministic bench is unchanged: 12,807.9 M both with and without the
  restriction on this tree, repeatable to +-0.00%.

So the additional inlining neither helps nor hurts the arbiter, and the
correctness fix lets the splicer take the general case.

Remaining per-lane SIMD paths (`_dq_ramp`-style multi-source swizzles,
`gctr_hw`'s 128-bit aggregate traffic around AES-NI intrinsics) were not
addressed in this round; they need a register-allocation story for XMM
values rather than more per-op peepholes. See `docs/xmm_registers.md` for
the survey and design.

One prototype from that direction landed: `emit_copy_bytes` copies 16-byte
blocks through XMM15 (`movups` load/store) instead of two GPR pairs, which
halves the cost of every 16-byte aggregate copy around a vector operation.

| | det bench | crypto suite |
| --- | ---: | ---: |
| before | 12,807.9 M | |
| XMM 16-byte copies | **12,662.1 M (-1.14%)** | 1041.9 G (N=2, +-5.2%), 57/57 |

The bench repeats to +-0.00%; the suite is inside its random-input noise.
Self-host fixed point byte-identical; full e2e 910 passed with only the
load-flaky bst timing gate failing (282 ms under load).

## Phase 0 results (compress, 2026-12-19)

Measurement only - no compiler change came out of this round. Artifacts
(merged sources, binaries, perf data, sym maps, matrix) live in
`/var/tmp/phase0-compress`.

### Setup and the like-for-like check

- The official compress test directory (41 files, 284 tests) is merged into
  one program with `tools/mk_official_test.py`, mirroring the test tree with
  symlinks so `#load` paths resolve (the same strategy as
  `tools/official_chunks.sh`). The merged `main` is generated with
  `MERGE_TIME=1`, so one run yields both the instruction count and per-test
  wall times; the timing wrapper costs a few microseconds per test and does
  not move the instruction counts.
- Oracle: `/home/server/code/Odin/odin` (dev-2026-12:210bf08f5). odinc: this
  worktree at `0e0ba89`.
- **Oracle build mode: the default, `-o:minimal`.** Neither the official
  test harness nor `odin test` passes an `-o` flag, and
  `src/build_settings.cpp` (2209-2216) sets `optimization_level = 0` when no
  `-o` flag and no `-debug` is given. LLVM at level 0 still runs mem2reg,
  SROA, always-inline, early-cse and simplifycfg, so the oracle baseline
  already includes the passes that matter most here. odinc has a single
  codegen mode; `-o:` flags do not select optimizations.
- Instruction counts (`perf stat -e instructions:u`) decide. Wall time is
  only indicative: the machine is shared (8 threads, load average ~9 during
  these runs).
- Profiles are `perf record -e instructions:u -c 10000000` (fixed period, no
  lost samples, so total = samples x 10M), symbolized through
  `ODINC_DEBUG_SYM_MAP` with the text base recovered by prologue consensus
  (`0x400620`).

### Measurements (full merged suite, 284 tests)

| build | instructions | wall | N |
| --- | ---: | ---: | ---: |
| oracle `-o:minimal` (harness default) | 2890.8 / 2879.7 G (mean 2885.3) | 506.6 / 464.1 s | 2 |
| odinc direct | 5924.9 / 5771.4 G (mean 5848.2) | 837 / 830 s | 2 |
| odinc `-backend:ssa` | crashes after 8 tests | 0.6 s | 3 |

The direct/oracle ratio is **2.03x instructions** on the N=2 means (2.05x /
2.00x per run pair; wall 1.65x / 1.79x; the chunked harness measured 1.89x
wall). The "~3.6x" in the agent notes is a stale wall figure from before the
byte-copy and TLS fixes; the current gap is ~2x.

The top-10 heaviest tests (58% of the suite's wall time) were also measured
three times as a subset: direct 3012.3 / 2932.8 / 2931.8 G = **2958.9 G mean,
+-1.4%**.

### Per-test split (12 heaviest tests, each built as an isolated program)

G instructions, one run each (N=1); `exits` are oracle/direct/SSA. A `*`
marks an SSA cell where the binary crashed or panicked - the count is the
work done before the fault and is not comparable.

| test | oracle | direct | SSA | exits |
| --- | ---: | ---: | ---: | --- |
| codec_truncated | 239.8 | 657.2 | 663.2 | ok/ok/ok |
| codec_sinks_round_trip | 122.3 | 261.4 | 257.9 | ok/ok/ok |
| codec_writer_bzip2_identity | 305.4 | 415.3 | 363.6 | ok/ok/ok |
| codec_sinks_fuzz | 109.2 | 375.2 | 0.3* | ok/ok/panic |
| lzma_writer_identity | 105.5 | 288.3 | 250.9 | ok/ok/ok |
| deflate64_fuzz_crafted | 162.8 | 323.0 | 365.8 | ok/ok/ok |
| test_xz_stream_errors | 103.3 | 279.5 | 250.6 | ok/ok/ok |
| ppmd_writer_identity | 39.9 | 90.8 | 157.1* | ok/ok/segv |
| codec_sinks_vectors | 109.7 | 181.1 | 182.4 | ok/ok/ok |
| codec_writer_lz4_identity | 94.2 | 155.2 | 23.8* | ok/ok/panic |
| deflate_output_limit | 107.1 | 168.1 | 0.03* | ok/ok/segv |
| ppmd_stream_fuzz | 18.6 | 59.6 | 6.6* | ok/ok/segv |

Weighted over the 12: direct/oracle = 2.01x, consistent with the suite. The
spread of the per-test ratios (1.36x bzip2 identity .. 3.44x
codec_sinks_fuzz) is the per-algorithm picture: bzip2 and lz4 are closest to
the oracle, the ppmd/fuzz/truncation tests are farthest.

### Where the instructions go (odinc direct)

Top-20 self cost, 592,491 samples over the full suite (37 outside the emit
map). `rbp-mem` is the share of the procedure's instructions with an
rbp-relative memory operand (stack-slot spill/reload); static size is bytes
in the direct vs the SSA build.

| # | proc | share | G | static B dir -> SSA | rbp-mem | calls | SSA |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | --- |
| 1 | `__pkg46$bzip2_decode_block` | 17.3% | 1023.5 | 12776 -> 12776 | 40% | 69 | fallback: `or_*` on a multi-return call |
| 2 | `__pkg50$mf_skip` | 6.3% | 372.5 | 6001 -> 4823 | 28% | 3 | ssa |
| 3 | `__pkg46$bzip2_generate_mtf_values` | 3.3% | 197.8 | 4892 -> 4081 | 26% | 66 | ssa |
| 4 | `__pkg50$mf_get_matches` | 2.6% | 154.4 | 13116 -> 12781 | 32% | 4 | ssa |
| 5 | `__pkg42$deflate_block_level$240` | 2.5% | 147.8 | 15271 -> 17167 | 28% | 33 | ssa |
| 6 | `__pkg46$bzip2_fallback_sort` | 2.3% | 136.1 | 7305 -> 7305 | 34% | 55 | fallback: memory zero |
| 7 | `__pkg42$deflate_block_level$335` | 2.2% | 127.7 | 15854 -> 18147 | 28% | 34 | ssa |
| 8 | `__pkg48$lz4_gather$268` | 1.9% | 115.3 | 1571 -> 1578 | 34% | 4 | ssa |
| 9 | `__pkg52$sha2_transf$file0$121` | 1.6% | 96.8 | 5025 -> 3004 | 21% | 12 | ssa |
| 10 | `__pkg50$rc_literal$140` | 1.6% | 95.3 | 910 -> 919 | 31% | 0 | ssa |
| 11 | `__pkg2$memset` | 1.6% | 95.0 | 238 -> 238 | 36% | 0 | fallback: unsupported kind |
| 12 | `__pkg42$deflate_find_match$242` | 1.5% | 91.3 | 3703 -> 2850 | 24% | 9 | ssa |
| 13 | `__pkg2$copy_slice_raw` | 1.5% | 91.2 | 345 -> 345 | 27% | 0 | fallback: unsupported kind |
| 14 | `__pkg22$equal` | 1.5% | 86.6 | 215 -> 261 | 24% | 0 | ssa |
| 15 | `__pkg57$i_decode_symbol` | 1.4% | 85.5 | 11799 -> 8590 | 37% | 25 | ssa |
| 16 | `__pkg50$lit_encode` | 1.4% | 84.5 | 1041 -> 642 | 45% | 1 | ssa |
| 17 | `__pkg46$bzip2_fallback_qsort3` | 1.4% | 81.4 | 7532 -> 7532 | 34% | 85 | fallback: memory zero |
| 18 | `__pkg42$deflate_load_u64` | 1.2% | 74.0 | 48 -> 49 | 40% | 0 | ssa |
| 19 | `__pkg41$refill_window` | 1.2% | 73.6 | 2076 -> 2076 | 33% | 2 | fallback: multi-return assignment |
| 20 | `__pkg57$h_decode_symbol` | 1.2% | 71.2 | 10981 -> 7961 | 38% | 31 | ssa |

By package family (prefix): bzip2 34.0%, lzma 21.7%, deflate 15.7%, ppmd
7.1%, lz4 6.0%, runtime 5.7%, sha2 1.6%, bytes.equal 1.5%, compress context
1.4%.

### Attribution

- **Spills (stack-slot traffic): 33.1% of all instructions** in the top-20
  procedures are rbp-relative loads/stores (weighted by sample share; the
  top-20 cover 62.7%). This is a lower bound on the spill cost - the
  register moves around each stack slot access are extra. Worst:
  `lit_encode` 45%, `bzip2_decode_block` 40%, `deflate_load_u64` 40%,
  `h_decode_symbol` 38%, `i_decode_symbol` 37%.
- **Missing inlining: 5.7%** of instructions are in tiny helpers that are
  real calls: `memset` 1.6% (238 B), `copy_slice_raw` 1.5% (345 B),
  `equal` 1.5% (215 B), `deflate_load_u64` 1.2% (48 B). `bzip2_decode_block`
  alone makes 69 calls in 2700 instructions.
- **Bounds checks: not a lever.** 12,282 static check sites; samples landing
  exactly on a check's conditional jump are 0.048% (0.096% doubled for the
  compare that precedes it; a lower bound - perf skid loses exact hits). The
  crypto phase 0 measured the same way and found the same non-result.
- **SSA reach: 58.3% of executed instructions at most** (procedures outside
  the initial lowering-failure set), before the call-graph fixpoint demotes
  more.

Weighted by family on the top-10 subset (the same program built and profiled
with both compilers; oracle and direct N=1 each, totals cross-checked against
independent runs within 1%; direct total 2982.2 G vs oracle 1406.6 G = 2.12x
there):

| family | oracle G | direct G | ratio | gap G |
| --- | ---: | ---: | ---: | ---: |
| bzip2 | 682.3 | 1680.8 | 2.46 | 998.4 |
| lzma | 187.4 | 437.3 | 2.33 | 250.0 |
| lz4 | 120.4 | 197.5 | 1.64 | 77.1 |
| ppmd | 31.4 | 74.3 | 2.37 | 42.9 |
| deflate | 37.7 | 73.0 | 1.94 | 35.3 |
| runtime | 121.7 | 187.1 | 1.54 | 65.4 |
| other | 99.2 | 332.2 | 3.35 | 233.0 |
| bounds-panic entry (symbol smear) | 124.6 | - | - | - |

bzip2 alone is **~63% of the total instruction gap** (998 G of 1576 G), and no
family is below 1.5x. The oracle's 8.9% `bounds_check_error*` entry is the
same symbol-smear artifact the crypto phase 0 saw (nothing can call the panic
that often and still pass); the "other" row is not a clean comparison
(direct shows separate `equal`/`sha2`/`xxhash`/context procedures that the
oracle inlines into callers).

### SSA experiment

Coverage (`-show-timings`): the full merged suite builds **989 procedures
SSA-emitted, 1126 fell back to direct** (46.8%); the top-10 subset
631/527. Static code: 11.78 MB direct vs 11.97 MB SSA (+1.6%). SSA shrinks
the ppmd symbol codecs (`i_decode_symbol` 11.8 -> 8.6 KB,
`h_decode_symbol` 11.0 -> 8.0 KB), the lzma match finder (`mf_skip`
6.0 -> 4.8 KB) and others 1.2-1.4x, but grows many small procedures (some
readers 4x).

The SSA build **cannot run the suite**: it segfaults after 8 tests
(`branch_init_bad_arch`) in `__pkg42$deflate_put_bits$227` (`movslq (%rax)`);
the per-test matrix adds segfaults/panics on `codec_sinks_fuzz`,
`ppmd_writer_identity`, `codec_writer_lz4_identity`, `deflate_output_limit`
and `ppmd_stream_fuzz`.

Of the 12 heaviest tests, 7 complete under SSA: **net -3.0%** instructions
(wins: `codec_writer_bzip2_identity` -12.4%, `lzma_writer_identity` -13.0%,
`test_xz_stream_errors` -10.3%, `codec_sinks_round_trip` -1.3%; losses:
`deflate64_fuzz_crafted` +13.3%, `codec_truncated` +0.9%,
`codec_sinks_vectors` +0.7%). A wash - and it cannot reach the hottest
procedure.

Main fallback reasons (attempted procedures): `Free` 145, `Make` 93,
`Append` 75, `Unaligned_Store` 68, `or_*` on multi-return call 56,
`New_Alloc` 29, multi-return assignment 27, set literal 23, multi-value init
23, `Load_Data` 21. Weighted by executed instructions the largest single gap
is **`or_*` on a multi-return call: 17.4%**, all of it in
`bzip2_decode_block`.

### Recommended next step

The compress gap is ~2x, spread over bzip2 (34%), lzma (22%), deflate (16%),
ppmd (7%) and lz4 (6%): there is no single helper to fix like crypto's
add/mul. Ranked:

1. **Fix the SSA miscompiles** that kill it on this suite
   (`deflate_put_bits$227` segv, ppmd segv/panic, lz4 panic). They are
   backend bugs, not compress ones (crypto has the same class:
   `test_argon2id`), and until they are fixed SSA cannot be measured end to
   end on either suite.
2. **Extend SSA lowering to `or_*` on multi-return calls** - the largest
   fallback by executed instructions (17.4%), all in `bzip2_decode_block`.
   Then re-measure bzip2 (a third of the suite) under SSA.
3. The general lever is spill traffic (33%): direct-emitter peepholes
   (load-after-store folding, address modes) or wider SSA coverage with the
   linear-scan allocator.
4. Inline the tiny hot helpers (`deflate_load_u64` is 48 bytes yet 1.2%).

## Phase 1 results (compress, 2026-12-19): SSA miscompiles fixed

The SSA crashers of phase 0 are fixed, and `-backend:ssa` now runs the whole
official compress suite with the same pass/fail list as the direct build and
**6.4% fewer instructions than direct** (1.90x the oracle instead of 2.03x).
The default backend is unchanged; the wins are all in the opt-in SSA path.

### Fixed miscompiles

Each was minimized from a single official compress test, root-caused, and
covered by an `src/ir` corpus case where the bug is in the IR lowering.

1. **Split spill store at a block label** (`x64: SSA split spill store
   dominance must use the block that executes it`, `e9d7969`,
   `ssa_regalloc.odin`). `ra_split_victim` emits the spill store *before*
   instruction `p/2`; at a label that is the end of the previous block. The
   dominance check used the block the label starts, so a loop header entered
   from a back edge passed the check while the store sat in the preheader and
   never ran: the reload read a reused slot's stale value. First seen as
   `deflate_put_bits` receiving `s=1` in `zlib_header_level`; also
   `deflate_output_limit`.
2. **Enumerated array index** (`ir: fix four SSA-lowering miscompiles...`,
   `54e21c4`, `lower.odin`). `[E]T` is dense from the enum's minimum member:
   the direct emitter subtracts `enum_min_value` before the bounds check, the
   IR used the raw enum value and trapped on
   `LZ4_LEVELS[clamp(level, .Fastest, .Best)]` (index 12 of 12). Fixed
   `codec_sinks_fuzz` and `codec_writer_lz4_identity`.
3. **Multi-assignment through memory objects** (`54e21c4`,
   `lower.odin`). A memory-class RHS is an address, not a copy, so
   `a^, b^ = b^, a^` stored over the second source (both end equal to
   `b^`). The lowering now copies such values to temporaries before the
   first store. Fixed the `ppmd_writer_identity` and `ppmd_stream_fuzz`
   segfaults (`swap_states`).
4. **`or_*` on a multi-return call** (`54e21c4`, `lower.odin`). The trailing
   error is consumed by the check (a union is read through the result
   buffer), so only the other results must be plain values. Coverage: 989 ->
   1014 emitted (46.8% -> 47.9%); `bzip2_decode_block` now lowers (it still
   falls back on a 1024-byte `mem_zero`, above the 256-byte selection cap).
5. **Named results before defers** (`54e21c4`, `lower.odin`). A return in a
   multi-result procedure filled only the hidden result buffer, so
   `defer pw.err = err` read the old value (`ppmd_writer_lifecycle`).

Corpus: `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1`, including
new cases `enum_array_index`, `multi_assign_swap_mem`,
`or_return_multi_union_err` and `defer_reads_named_result`.

### Measurements

| build | instructions | ratio to oracle | N |
| --- | ---: | ---: | ---: |
| oracle `-o:minimal` | 2885.3 G | 1.00x | 2 (phase 0) |
| odinc direct | 5848.2 G | 2.03x | 2 (phase 0) |
| odinc `-backend:ssa` (now runs) | 5471.5 G | 1.90x | 1 |

Same workload: SSA's FAILTEST/FAILED lines are identical to direct's (20
pre-existing failing tests), so the -6.4% is like-for-like. The top-10 subset
(N=3, the arbiter for repeatability): SSA 2943.5 / 2822.0 / 2814.9 G = 2860.1 G
mean vs direct 2958.9 G mean = **-3.3%** - smaller than the suite figure but
the same sign, and its spread (+-2.2%) just overlaps the direct spread
(+-1.4%).

Per procedure (share x total, +-7% run noise from the suite's random inputs):
the lzma match finder improves most (`mf_skip` 368 -> 258 G, -30%),
`i_decode_symbol`/`h_decode_symbol` shrink 1.37/1.38x statically, but
`bytes.equal` regresses (85 -> 203 G, static 215 -> 261 B) - the SSA code for
it is worse than the direct emitter's. `bzip2_decode_block` is unchanged
(still a fallback, 17% of all instructions).

### Per-test split (12 heaviest tests, isolated programs, G instructions)

All 12 now run to completion under SSA (phase 0 crashed on 5 of them);
oracle/direct are the phase-0 single runs, SSA is a fresh single run. The
fuzz/random-input tests vary between runs, so per-test SSA-vs-direct ratios
of a few percent are not resolvable individually - the suite and subset
totals are.

| test | oracle | direct | SSA | SSA vs direct |
| --- | ---: | ---: | ---: | ---: |
| codec_truncated | 239.8 | 657.2 | 666.4 | +1.4% |
| codec_sinks_round_trip | 122.3 | 261.4 | 273.0 | +4.4% |
| codec_writer_bzip2_identity | 305.4 | 415.3 | 363.7 | -12.4% |
| codec_sinks_fuzz | 109.2 | 375.2 | 185.5 | -50.6% |
| lzma_writer_identity | 105.5 | 288.3 | 250.9 | -13.0% |
| deflate64_fuzz_crafted | 162.8 | 323.0 | 362.6 | +12.3% |
| test_xz_stream_errors | 103.3 | 279.5 | 254.0 | -9.1% |
| ppmd_writer_identity | 39.9 | 90.8 | 79.0 | -13.0% |
| codec_sinks_vectors | 109.7 | 181.1 | 183.9 | +1.6% |
| codec_writer_lz4_identity | 94.2 | 155.2 | 159.3 | +2.6% |
| deflate_output_limit | 107.1 | 168.1 | 149.7 | -10.9% |
| ppmd_stream_fuzz | 18.6 | 59.6 | 71.0 | +19.1% |
| total (12) | 1617.8 | 3254.7 | 2999.0 | -7.9% |

### Remaining gap

SSA is 1.90x the oracle; direct is 2.03x. The biggest single item is still
`bzip2_decode_block` (17% of instructions, fallback on `mem_zero` 1024), then
the general spill traffic (33% of instructions in the hot set are
rbp-relative slot accesses). `bytes.equal` is the one measured SSA
regression. Next steps: raise the `mem_zero` selection cap (or emit a loop)
so `bzip2_decode_block` can be SSA; investigate `equal`'s SSA code; keep the
SSA path opt-in until the subset delta is clearly repeatable.

## Phase 2 results (compress, 2026-12-19): word-wise string equality

### `bytes.equal` (the SSA regression)

`bytes.equal(a, b)` is `string(a) == string(b)`, lowered by `lower_string_eq`
in `src/ir/lower.odin`: one byte per iteration with two `elem_ptr` address
computations, a phi and a materialized bool. On a deterministic bench
(400 x 1 MiB comparisons, half identical and half differing in the last
byte; repeatable to +-1 instruction):

| build | instructions | vs direct |
| --- | ---: | ---: |
| direct | 5.930 G | 1.00x |
| SSA before | 13.899 G | 0.43x |
| SSA after | 1.945 G | 3.05x |

Byte strings now compare 8 bytes at a time: a bitcast of the byte address to
`^u64` is a plain unaligned load on x86 (the IR verifier only requires the
pointee to match the result type), and the byte loop finishes the tail. The
regression was real (2.34x) and the fix is 7.1x over the old SSA code and
3.05x over the direct emitter's byte loop. Corpus case
`string_eq_word_tail` covers word and tail mismatches.

### `bzip2_decode_block`: raising the cap (measured, reverted)

Raising `BLIT_MAX_UNROLL`/`MEM_ZERO_MAX_UNROLL` from 256 to 1024 bytes makes
`bzip2_decode_block` SSA-emittable (the 17.3% top procedure; 1 KiB table
zeroing and copies): coverage 1033 -> 1062 procedures. The full-suite runs
with the caps landed at 5452.8 G (and 5306.8 G together with the equality
fix) against 5471.5 / 5405.4 G without them - the suite's +-2-3% run-to-run
noise cannot resolve the difference (paired comparisons span -1.8% to
+0.3%), at **+90 KB** of code. Reverted per keep-only-repeatable-wins; the
procedure stays a fallback until large copies have a cheap encoding (a
`rep movsb` MIR op would keep the code small, but the instruction delta
gives no evidence of a win).

### Final SSA totals

| build | instructions | vs oracle |
| --- | ---: | ---: |
| oracle `-o:minimal` | 2885.3 G | 1.00x |
| odinc direct | 5848.2 G | 2.03x |
| odinc `-backend:ssa` (final) | 5405.4 G | 1.87x |

The four full-suite SSA runs spread 5306.8-5471.5 G (the suite draws random
inputs, +-2-3%); the final kept state is **5405.4 G, -7.6% vs direct**. On the
top-10 subset (N=3) SSA is **2839.5 G vs direct 2958.9 G = -4.0%**. The equal
win is proved deterministically by the bench above; the suite totals confirm
it and carry the noise.

## Phase 3 results (compress, 2026-12-19): rep copies for large blits; the ppmd "regression" was noise

### `ppmd_stream_fuzz`: no SSA regression at this HEAD

The phase-1 per-test table reported `ppmd_stream_fuzz` at +18.9% under SSA
vs direct. That table had one run each, and the test seeds `math/rand` from
runtime entropy, so two runs are not comparable. With the seed fixed
(`rand.reset_u64` injected into the merged main, the same source built by
both backends), three seeds give:

| seed | direct | SSA | SSA vs direct |
| ---: | ---: | ---: | ---: |
| 42 | 88.46 G | 73.35 G | -17.1% |
| 7 | 115.85 G | 96.61 G | -16.6% |
| 1234 | 80.69 G | 70.82 G | -12.2% |

(each repeats to +-0.001% with `perf stat -e instructions:u`). The
per-procedure profile (seed 42, fixed-period sampling symbolized through the
emit map) agrees: no procedure is worse under SSA - `h_restart_model`
1665 -> 1051 samples, `h_decode_symbol` 2273 -> 1797, `i_decode_symbol`
1187 -> 982 - and the direct-only `memset` fallback is unchanged
(1423 -> 1418). There is nothing to fix; the reported regression was
random-input noise.

### Large `mem_zero`/`blit`: `rep stosb` / `rep movsb`

The one copy-size fallback in the hot set was `bzip2_decode_block` (17.3% of
the whole suite in phase 0): its `cftab: [256]u32 = ---` and
`d.counts = {}` are 1024-byte `Mem_Zero`s, above the 256-byte unroll cap.
Raising the cap was measured before and reverted (+90 KB code, no repeatable
win). Instead the selector now lowers copies above the cap to two new MIR
ops, `Rep_Zero` and `Rep_Copy`, encoded as `rep stosb` / `rep movsb` - the
instruction the direct emitter's own runtime copy loop already uses for
>= 128-byte copies. The string registers are modeled as per-instruction
clobbers (rdi/rcx/rax and rdi/rsi/rcx), so the allocator keeps live values
out of them; `cld` precedes the rep exactly like the direct emitter.

Deterministic per-test measurements (`perf stat -e instructions:u`, each
repeated three times, spread < 0.2%; "SSA before" is a compiler built from
the same source without the change):

| program | direct | SSA before | SSA after |
| --- | ---: | ---: | ---: |
| `codec_writer_bzip2_identity` | 415.4 G | 363.3 G | **338.3 G** |
| `bzip2_round_trip` | 9.023 G | 8.075 G | **7.598 G** |

The bzip2 identity test is -18.5% vs direct (-6.9% vs SSA before); the round
trip -15.8% (-5.9%). Coverage: `codec_writer_bzip2_identity` 258 -> 267,
`bzip2_round_trip` 239 -> 250, the merged suite 1026 -> 1075 procedures
SSA-emitted (all deterministic).

Corpus: `large_mem_zero_blit` (a 640-byte struct zero and copy) asserts zero
fallbacks in all three SSA configurations and agreement with the interpreter
and the direct emitter. The same case falls back once in every configuration
with the pre-change compiler, so it covers the change.

### Suite totals

Seeded suite (the merged main with `rand.reset_u64(42)`, so both runs execute
exactly the same workload; 20 pre-existing FAILTESTs in both, identical set):

| build | instructions | vs oracle |
| --- | ---: | --- |
| oracle `-o:minimal` | 2885.3 G | 1.00x |
| odinc direct | 5848.2 G | 2.03x |
| odinc `-backend:ssa` (phase 2, random inputs) | 5405.4 G | 1.87x |
| odinc `-backend:ssa` (this phase, seeded) | **5187.4 G** | **1.80x** |

On the seeded suite the baseline compiler measures 5376.9 G: the rep copies
are **-3.5% (189 G instructions) on the whole compress suite**, exact because
the seed fixes the workload. The phase-2 random-input total sits between the
two, consistent with its +-2-3% run-to-run spread.

## Workstreams, ranked by expected payoff

*Phase 0 re-ranks these: SSA reaches only ~25% of executed instructions and is
no faster where it runs; the multi-return math helpers are the largest
direct-path target; bounds checks are already negligible.*

### 1. SSA backend for the hot procedures (cheapest experiment)

Linear-scan regalloc already beats the direct emitter on some workloads
(fib30 19 vs 26 ms; call-heavy loop 77 vs 90 ms). The SSA backend falls back
per procedure, so even partial coverage helps. Measure the two suites with
`-backend:ssa`; if they win, the backend policy already allows enabling SSA
per program when benchmarks justify it.

### 2. Inlining of small procedures

Inline `#force_inline` (and small non-recursive) procedures in the direct
path and in SSA. Bit readers and hash mixers are exactly this shape and are
called millions of times. This is likely the single largest direct-path win.

### 3. Bounds-check elimination

Prove `i < len(a)` from loop structure (`for i in 0..<len(a)`, `i+1 < len`)
and drop the check. Implement in the SSA backend first (it has the CFG), then
any simple direct-path cases. Must never remove a check that can fire.

### 4. SSA optimization passes

Copy propagation, CSE, strength reduction (shifts/multiplies by constants),
load hoisting for slice headers, then the existing mem2reg/GVN. Each pass is
measured on the hot set from phase 0.

### 5. Peepholes in the direct emitter

Fold `load` after `store` of the same slot, keep the address computation in
the addressing mode, avoid redundant flag-setting. These are local,
low-risk, and help every program.

## Acceptance criteria

- No behavioral change: the 53-suite corpus differential and the full e2e
  suite stay green; crypto/compress outputs stay oracle-identical.
- Instruction counts (not wall time) decide each change; a win is kept only
  if it is repeatable beyond noise.
- Target order: first halve the gap on the hot procedures, then reassess.

## Non-goals

- No changes to core:crypto or core:compress sources.
- No architecture-specific tricks that only help these two suites.
- No default flip of `-backend:ssa` until its differential evidence is total.
## M8.187 (tentative) direct-emitter peepholes: -23% instructions on the compress suite

The default (direct) backend is a stack machine: every intermediate goes
through RAX and the machine stack, and locals live in frame slots. This round
removed five recurring sources of pure overhead in that scheme. No language,
stdlib or ABI change; the fixes are in `src/backend/x64/module_emit.odin` plus
one new encoder helper in `src/backend/x64/encoder.odin`.

### What changed

1. **Leaf right operand in binary ops** (`emit_simple_operand_to_reg`). The
   generic binary path did `emit left; push; emit right; mov rcx, rax; pop`.
   When the right operand is a leaf - an int/bool literal or a scalar local -
   it is now evaluated straight into RCX (`mov rcx, [rbp-i]`), dropping the
   push, the move and the pop. `a + b` is 3 instructions instead of 6.
2. **Branch on a comparison** (`want_branch_flags` / `pending_cc`). An `if`,
   `for`, ternary or `assert` condition that lowered to a plain scalar
   comparison emitted `cmp; setcc; movzx; test; jcc`. The flags are now left
   live and the consumer emits `cmp; jcc` directly. The branch context is
   consumed by the first `emit_expr` entered, so it can never leak into a
   nested expression (a nested comparison always materializes its value).
3. **Leaf index fast path in indexing** (`emit_lvalue_addr`). A leaf index is
   evaluated into RDX, so the data pointer and length stay in RAX/RCX instead
   of round-tripping through the machine stack, and the element-stride
   multiply folds into one `lea` (SIB form, new `lea_r64_m64_indexed`).
   `a[i]` loses two pushes, two pops, a `movabs` and an `imul`.
4. **Strength-reduced strides** (`emit_scale_reg`). Every `movabs rcx, n;
   imul` stride computation became a shift for powers of two (or nothing for
   stride 1) and `imul r, r, imm` otherwise - across indexing, slicing,
   append growth and simd extracts.
5. **Compound assignment to a simple local**. `x += e` took the address of
   `x` through a frame temp first; it now reads the old value from the slot
   and stores the result back to it directly (the old value is still read
   before the RHS runs, which may alias the slot through a pointer).

### Evidence: instructions per compress chunk

`perf stat -e instructions:u`, one run per binary, G instructions (the
deterministic arbiter; the suite draws random inputs, so single runs carry a
few percent of noise). The `oracle` and `before` columns are the same cached
chunk binaries from `tools/official_chunks.sh --chunks 16 --jobs 2`
(workdir `/var/tmp/wt10_compress`); `after` is the same chunk source rebuilt
with the final compiler (all 16 outputs byte-identical to the oracle's).

| chunk | oracle | before | after | after vs before | after / oracle |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1/16 | 139.0 | 253.8 | 207.2 | -18.4% | 1.49x |
| 2/16 | 25.0 | 55.8 | 44.2 | -20.6% | 1.77x |
| 3/16 | 152.8 | 392.3 | 230.2 | -41.3% | 1.51x |
| 4/16 | 384.7 | 970.6 | 748.0 | -22.9% | 1.94x |
| 5/16 | 260.0 | 527.0 | 425.5 | -19.3% | 1.64x |
| 6/16 | 157.6 | 299.4 | 236.3 | -21.1% | 1.50x |
| 7/16 | 127.7 | 406.1 | 255.8 | -37.0% | 2.00x |
| 8/16 | 432.5 | 685.7 | 529.2 | -22.8% | 1.22x |
| 9/16 | 185.1 | 356.7 | 286.8 | -19.6% | 1.55x |
| 10/16 | 67.1 | 111.6 | 86.1 | -22.9% | 1.28x |
| 11/16 | 125.4 | 328.1 | 252.8 | -23.0% | 2.02x |
| 12/16 | 67.9 | 115.4 | 100.1 | -13.3% | 1.47x |
| 13/16 | 56.6 | 127.7 | 106.0 | -17.0% | 1.87x |
| 14/16 | 375.6 | 652.8 | 528.5 | -19.0% | 1.41x |
| 15/16 | 201.4 | 420.6 | 324.5 | -22.9% | 1.61x |
| 16/16 | 214.9 | 431.1 | 344.0 | -20.2% | 1.60x |
| total | 2973.5 | 6134.7 | 4704.9 | -23.3% | 1.58x |

The baseline harness wall times were oracle 213 s / odinc 473 s (2.22x) for
the full 16-chunk set; wall tracks instructions at roughly the same ratio.

A deterministic mixed benchmark (indexed slice loops, byte scans, histogram,
copy loops and eight bzip2 round trips of a 64 KiB LCG-filled buffer)
measures 15.754 G -> 12.278 G instructions (-22.1%), repeatable to the
instruction.

Per-proc profiles of chunks 4 and 8 keep the same shape before and after
(`bzip2_decode_block` 53.8% of chunk 4, the bzip2 sort/MTF procedures for
chunk 8), so the gain is spread over all hot procedures rather than one.

### Attribution: what the remaining gap is

- The oracle at `-o:minimal` is not an unoptimized build: LLVM still runs
  mem2reg, SROA, always-inline and simplifycfg. Its chunk-4 profile is
  `bzip2_decode_block` 55.4% of 384.7 G where ours is 53.8% of 755.6 G (1.9x
  within the top procedure itself) - there is no single algorithm to fix.
- What remains is what a stack machine costs: spill traffic around every
  operation, no CSE of slice-header loads, and call overhead for helpers the
  oracle inlines. `next_symbol` in bzip2 is a local proc literal called
  through `or_return`, which the checked-tree inliner does not handle, so it
  stays a real call (5.9% of chunk 4 on its own).
- Bounds checks are a smaller share than they look: each check is
  `test/jge/cmp/jl` plus an out-of-line failure block. The low check is now
  elided for unsigned indexes and non-negative literals (with an unsigned
  high compare there). Range-based elimination (`for i in 0..<len(a)`) is the
  next real step and needs a signed-range analysis the emitter does not have.
- SSA already strength-reduces strides (`shl $2` on the index multiply), so
  items 3/4 do not apply there; the `-backend:ssa` gap on this suite is a
  separate, documented follow-up (SSA is ~1.8x the oracle here).

### Correctness

- All 16 compress chunks produce byte-identical output to the oracle's
  (compared against the saved oracle outputs built from the same chunk
  sources by `tools/official_chunks.sh`).
- `tests/e2e.sh` full run, plus the `src/backend/x64` (115 tests) and
  `src/ir` (54 tests) unit suites.
- An early version of the index fast path clobbered the base pointer in the
  empty failure block of `#no_bounds_check` regions; the e2e cases
  `no_bounds_check_value_decl` and `range_header_alias_write` caught it, and
  the move is now guarded by `!p.no_bounds_check` (and the high compare is
  unsigned exactly when the low check is skipped).

## M8.208 (tentative) stack-machine peepholes round 2: single-compare bounds checks, direct header loads

Baseline first, on the current tree: the 16 chunk binaries of the compress
suite measure **oracle 2968.9 G vs odinc 4539.9 G = 1.53x** (the M8.187 round
ended at 4704.9 G / 1.58x; later direct-backend work had already moved it to
4539.9 G). Two correctness bugs were found before any perf work: chunks 7 and
8 came out DIFF (`bzip2_format_errors`) with the 8-byte arena packing. Both are
fixed (see below), and every number here is with the fixes in.

### What changed

All in the direct emitter (`src/backend/x64/module_emit.odin` plus two encoder
helpers):

1. **One unsigned compare per bounds check.** A negative index is a huge
   unsigned value, so `cmp idx, len; jb ok` replaces the old sign check plus
   the high compare. The shared failure stub stages the same index/count at
   the check site either way, so the error message is unchanged. Fixed-size
   arrays compare against the length immediate instead of materializing it in
   RCX first.
2. **Slice/string headers load straight from the frame slot.** For a local
   base, `lea rax,[rbp-d]; mov rcx,[rax+8]; mov rax,[rax]` became
   `mov rcx,[rbp-d+8]; mov rax,[rbp-d]` (also for `len`).
3. **Leaf operands** (`emit_simple_operand_to_reg`) now also cover
   `local ± literal` (the `i - 1` index shape; the binary form fully validates
   before emitting anything), `&local`, and scalar struct fields of a local.
4. **Compound assignment targets.** `x op= leaf` no longer stages the old
   value through a temp (a leaf cannot write the slot), and `a[i] op= leaf`
   keeps the target address in R8 instead of an address temp plus an
   old-value temp.
5. **Big-endian sub-word swaps** use immediate shifts instead of CL (the RCX
   push/pop is gone) and `xchg` for the 16-byte case.
6. **Redundant canonicalization dropped** after right shifts (arithmetic and
   logical shifts preserve the canonical sign/zero extension) and after masks
   that cannot reach the kind's sign bit.

### Correctness fixes found validating the baseline

- `arena_release_stmt` scanned pin levels `a.start ..= a.end`, but `a.start`
  is the *neighbouring* slot's address level (a pin belongs to the slot whose
  end is at that level). A nested release could consume a still-live
  neighbour's pin and recycle its slot. Scan `(start, end]`.
- Addresses materialized as `lea` through the R15 arena base were never
  pinned (only RBP-based ones were), so a kept pointer into the arena could
  be recycled.
- A `switch` on a u128/i128 tag staged it in an 8-byte temp with a 16-byte
  store; the slot now holds the whole tag.

### Evidence: instructions per compress chunk

`perf stat -e instructions:u`, one run per binary, G instructions. The suite
draws random inputs, so single runs carry a few percent of noise; the
deterministic benchmarks below are exact. `before` is the same 16 chunk
binaries built with the baseline compiler, `after` with the final one - all 16
outputs byte-identical to the oracle's.

| chunk | oracle | before | after | after vs before | after / oracle |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1/16 | 139.3 | 197.8 | 179.9 | -9.1% | 1.29x |
| 2/16 | 25.0 | 42.7 | 39.1 | -8.5% | 1.56x |
| 3/16 | 147.4 | 217.7 | 180.9 | -16.9% | 1.23x |
| 4/16 | 384.7 | 736.2 | 576.6 | -21.7% | 1.50x |
| 5/16 | 259.2 | 420.9 | 386.9 | -8.1% | 1.49x |
| 6/16 | 157.3 | 231.8 | 214.3 | -7.5% | 1.36x |
| 7/16 | 146.2 | 213.1 | 167.5 | -21.4% | 1.15x |
| 8/16 | 433.8 | 507.3 | 448.1 | -11.7% | 1.03x |
| 9/16 | 185.3 | 286.4 | 265.4 | -7.3% | 1.43x |
| 10/16 | 67.1 | 84.3 | 76.7 | -9.0% | 1.14x |
| 11/16 | 125.3 | 246.4 | 228.8 | -7.1% | 1.83x |
| 12/16 | 65.8 | 92.5 | 87.3 | -5.6% | 1.33x |
| 13/16 | 56.7 | 100.9 | 94.2 | -6.6% | 1.66x |
| 14/16 | 372.4 | 514.5 | 485.7 | -5.6% | 1.30x |
| 15/16 | 187.0 | 311.8 | 287.1 | -7.9% | 1.53x |
| 16/16 | 216.4 | 335.3 | 299.1 | -10.8% | 1.38x |
| total | 2968.9 | 4539.9 | 4017.7 | -11.5% | 1.35x |

A deterministic mixed benchmark (indexed slice loops, byte scans, a
histogram, copy loops, the bzip2 MTF shift loop, and eight bzip2 round trips
of a fixed LCG-filled 64 KiB buffer) measures **6.384 G -> 4.756 G
(-25.5%)**, repeatable to the instruction. The bzip2 MTF shift loop alone
(`for k := n; k > 0; k -= 1 { table[k] = table[k-1] }` over a fixed array
reached through a pointer) measures **0.887 G -> 0.579 G (-34.7%)**.
Cumulative bench steps: header loads -0.4%, single-compare bounds checks
-9.6%, immediate array length -8.0%, compound-local leaf -8.1%, indexed
compound leaf -0.6%, in-place compare -1.5%. The endian-swap and
canonicalization changes are below bench resolution (they are general
instruction-count wins, not compress wins).

### Profile: where the remaining gap is

`perf record -e instructions:u` on chunk 4 (the largest absolute gap), with
module offsets resolved through `ODINC_DEBUG_SYM_MAP`: `bzip2_decode_block`
is 52% of the chunk, and most of that is the MTF shift loop above - ~25
instructions per byte moved after this round (the oracle's LLVM build does
the same loop in ~6, keeping the table base and the index in registers).
There is no algorithmic difference to fix: it is the cost of a stack machine
without register allocation. The next-largest entries are the nested
`next_symbol` call (6.0%; it is `#force_inline` but called through
`or_return`, which the checked-tree inliner does not handle) and
`bzip2_decode_symbol` (3.9%).

### SSA comparison

With the SSA backend on the same chunk sources: chunk 4 is **713.1 G with
SSA vs 576.6 G direct** after this round, and chunk 2 is 38.2 G SSA vs
39.1 G direct. SSA is still slightly ahead on some chunks, but it loses
badly where the new direct peepholes bite (it does not share them), so
flipping the default is not justified by this suite.

### Correctness

- All 16 compress chunks produce byte-identical output to the oracle's
  (`tools/official_chunks.sh --chunks 16 --jobs 2`).
- `tests/run.sh`: unit packages, native spike, e2e and the incremental/
  session/export sections all pass (`src/backend/llvm`'s LLVM-IR corpus test
  failed once from a shared `/tmp` collision with a concurrent run and
  passes standalone).
- `src/backend/x64` (133 tests) and `src/ir` (54 tests) under ODINC_BIN.
- The arena fixes were found by a temporary emission-time invariant check
  (a wide access must fit in one live arena slot) plus bisecting the
  official compress chunks; both are covered by the compress suite now.

## M8.216 (tentative) direct-emitter round 3: branch-shaped conditions, store paths, SIB leaves

Baseline on the current tree reproduces the M8.208 snapshot: the 16 chunk
binaries measure **oracle 2952.9 G vs odinc 4007.6 G = 1.36x** instructions:u.
Chunk 11 (the LZMA match finder) is still the worst single chunk at 226.5 G vs
125.4 G = 1.81x, and its profile is `mf_skip` 21%, `mf_get_matches` 17%,
`lit_encode` 15%, `rc_literal` 6.4%, `re_bit_local` 5.4%. At the end of the
round the suite is **oracle 3010.1 G vs odinc 3513.6 G = 1.17x** (median of
three runs). All fixes below are in the direct emitter
(`src/backend/x64/module_emit.odin` + `encoder.odin`); no language or stdlib
change.

### What changed

1. **`&&` / `||` conditions lower as short-circuit branches.** `if`, `for`,
   `assert` and ternary conditions went through `emit_expr`, which
   materialized every operand of a compound condition as a 0/1 bool
   (`setcc` + `movzx`) and tested it again - for the operand tests *and* the
   merged value. `emit_cond_branch` recurses over `LAnd`/`LOr` and branches
   each leaf comparison on its flags, so a compound condition costs one
   compare and one `jcc` per operand and materializes nothing.
2. **Dead bounds compares.** In a `#no_bounds_check` procedure the bounds
   check has no failure path, so jump relaxation already dropped its `jcc`
   but the `cmp` stayed: one dead compare before every indexed access in
   unchecked code (LZMA's whole hot path). The check is now not emitted at
   all, and a slice index in unchecked code no longer loads the length.
3. **32-bit ALU forms for u32.** `add/sub/and/or/xor/mul` on u32 use the
   32-bit form: it zero-extends into the full register, which *is* the
   canonical u32 form, so the trailing `mov eax, eax` disappears (binary ops
   and compound assignments, via `emit_int_alu_norm`).
4. **Store paths.** A leaf RHS store (`lvalue = leaf`) keeps the address in
   R8 (`mov [r8], rcx`) instead of staging it through an arena temp; for a
   direct field chain the accumulated offset becomes the store
   displacement (`mov [rax+off], rcx`). A compound field assign
   (`p.f op= x`) addresses the field the same way, and a literal RHS is one
   memory-immediate ALU op (`add dword [rax+off], imm`). A compound local
   with a literal RHS is one `op dword [rbp-d], imm`.
5. **Leaf operands** (the right side of a binary op, evaluated without RAX
   or the machine stack) now also cover `p.field` through a scalar pointer
   local, `literal + leaf`, indexed loads `p[i]` (base in the destination,
   index in R11, one SIB load - `emit_load_sib` in the encoder), and
   int-to-int conversions whose target form is already implied.
6. **Field addressing folds.** Field offsets are materialized with `lea`
   instead of `add`, so the existing address peephole folds them into the
   following load's displacement (`mov r32, [rax+off]`), and `a[0]` in
   unchecked code skips the index materialization and the scaled add.
7. **Smaller wins:** unsigned literal loads skip their (no-op)
   normalization; conversion fixups are range-aware
   (`conversion_needs_normalize`); zero fills of small temps use dword/word
   stores instead of one byte store per leftover byte; a commutative binary
   op pops its left operand straight into RCX instead of moving the right
   one there.

### Evidence: chunk 11 through the round

Cumulative checkpoints, `perf stat -e instructions:u`, same chunk source,
output byte-identical to the oracle at every step:

| step | G | vs previous |
| --- | ---: | ---: |
| baseline (main cacf4dc5) | 226.5 | - |
| dead bounds compare, field lea fold, literal ext, ptr.field leaf | 216.8 | -4.3% |
| u32 ALU forms, memory-immediate compound | 203.7 | -6.0% |
| `&&`/`||` branch lowering | 193.0 | -5.3% |
| conversion fixups, literal+leaf, a[0] | 187.3 | -3.0% |
| leaf RHS stores | 185.5 | -1.0% |
| indexed loads as leaves | 179.1 | -3.5% |
| word-wide zero fills, commutative staging | 172.0 | -3.9% |
| compound field assigns | 170.7 | -0.8% |
| slice length skip, conversion leaf | 167.7 | -1.8% |

### Evidence: instructions per compress chunk

`perf stat -e instructions:u`, median of three runs per binary (the suite
draws random inputs, so single runs carry up to tens of percent of noise on
the small chunks; the median is the stable arbiter). All 16 outputs are
byte-identical to the oracle's.

| chunk | oracle | odinc | odinc / oracle |
| --- | ---: | ---: | ---: |
| 1/16 | 139.0 | 151.1 | 1.09x |
| 2/16 | 24.9 | 33.5 | 1.34x |
| 3/16 | 149.8 | 160.8 | 1.07x |
| 4/16 | 384.3 | 489.0 | 1.27x |
| 5/16 | 257.6 | 336.7 | 1.31x |
| 6/16 | 157.0 | 178.6 | 1.14x |
| 7/16 | 173.2 | 236.9 | 1.37x |
| 8/16 | 434.0 | 391.6 | 0.90x |
| 9/16 | 185.2 | 222.8 | 1.20x |
| 10/16 | 67.1 | 62.2 | 0.93x |
| 11/16 | 125.4 | 167.7 | 1.34x |
| 12/16 | 66.7 | 73.2 | 1.10x |
| 13/16 | 56.6 | 79.7 | 1.41x |
| 14/16 | 383.1 | 435.4 | 1.14x |
| 15/16 | 190.0 | 234.7 | 1.24x |
| 16/16 | 216.2 | 259.7 | 1.20x |
| total | 3010.1 | 3513.6 | 1.17x |

The worst chunk is now 13 at 1.41x (bzip2/inflate/IO mix) instead of chunk 11
at 1.81x; chunk 11 itself is 1.34x. Chunks 8 and 10 are already faster than
the oracle.

### Deterministic benchmarks

The round-2 mixed benchmark (indexed slice loops, byte scans, a histogram,
copy loops, the bzip2 MTF shift loop and eight bzip2 round trips of a fixed
LCG-filled 64 KiB buffer) measures **4,637,142,038 -> 4,008,927,610
instructions (-13.5%)**, repeatable to the instruction; the MTF loop alone
goes **553,719,119 -> 477,222,263 (-13.8%)**.

### Correctness

- All 16 compress chunks produce byte-identical output to the oracle's
  (`tools/official_chunks.sh --chunks 16 --jobs 2`, run at the end of the
  round and at intermediate commits; chunk 11's output was also compared
  after every individual step).
- `tests/e2e.sh` passes in full at the end of the round (all e2e cases plus
  the incremental, emission-replay, build-interface and daemon-session
  sections).
- `src/backend/x64` (136 tests) and `src/ir` (54 tests) pass under
  ODINC_BIN after every commit.
- Focused differential programs (narrow-width compound assignment on every
  integer width, stores through pointer fields / nested fields / slice,
  array, dynamic and pointer indexes) exit identically to the oracle's
  build.
- The field-offset shortcut for `p.a.b` is only valid while every chain
  segment nests in struct values; a pointer field's value is the pointee
  address, not an offset from the parent. The first version missed that and
  chunk 11 looped on a corrupted pointer field - both the store path and
  the `p.field` leaf now check it.
- Note for future suite runs: a cached build can differ from a no-cache
  build (pre-existing), and a stale entry in the shared default cache made
  an SSA differential test fail once and produced one bad cached binary;
  both disappear with `ODINC_NO_CACHE=1` or a fresh cache dir, so run the
  suites the way `tests/run.sh` does (it exports `ODINC_NO_CACHE=1`).

## M8.232 (tentative) direct-emitter round 4: unchecked slices, word-wise memory, inliner re-walk

Baseline on the current tree: the 16 chunk binaries of the compress suite
measure **oracle 2955.1 G vs odinc 3462.9 G = 1.17x** instructions:u (one run
per chunk; the M8.216 snapshot was 3010.1 vs 3513.6 = 1.17x, so the baseline
reproduces). Chunk 13 is the worst at 1.41x; chunks 8 and 10 are already
faster than the oracle.

At the end of the round the suite is **oracle 2980.1 G vs odinc 3260.6 G =
1.09x** (mean of two runs per chunk of the same 16 chunk sources), a 5.8%
drop in odinc instructions.

### Profile first: chunk 13 (the worst, 79.5 G)

Top self cost: `refill_window` 6.7 G, `mf_get_matches` 6.7, `re_bit_local`
4.9, `mf_skip` 4.6, `copy_slice_raw` 4.6, `equal` (bytes.equal's string
compare) 3.9. Mnemonic mix over the whole chunk: `mov` 40.6% (frame loads
13.6 + frame stores 12.3), `movups` 12.7, `alu` 13.8, `cmp/test` 8.7,
`push/pop` 7.5, `movzx` 4.1, `movsxd` 2.1.

The oracle binary keeps its symbols, so the same chunk profiles
like-for-like: the gap was concentrated in generic plumbing, not in the
compress algorithms. `refill_window` is 8.5% of our run vs 4.3% of the
oracle's, `copy_slice_raw` 5.8% vs 1.7% (the oracle's copies run in libc
memmove, another 3.7%), and `bytes.equal`'s byte-wise string compare does not
exist there (LLVM turns it into a word compare). The LZMA match finder is
actually ahead: `mf_get_matches` 8.4% vs 11.0%, `mf_skip` 5.8% vs 7.6%.

### What changed

1. **No slice bounds checks in `#no_bounds_check` code** (`emit_slice_expr`).
   The three checks (high <= len, low >= 0, low <= high) and the length load
   were emitted even in unchecked procedures, where the failure path only
   staged dead index values. Chunk 13: **79.48 -> 78.06 G (-1.8%)**.
2. **Word-wise string equality** (`emit_string_comparison`). `==`/`!=` on
   strings ran the full lexicographic byte loop. Equality now compares the
   lengths once and then the bytes eight at a time (4/2/1 tail); the ordering
   operators keep the byte loop. Chunk 13: **78.06 -> 74.36 G (-4.7%)**.
3. **Overlap-safe word-wise copy primitive** (`emit_runtime_byte_copy`) and
   the memory ops on it. The overlapping direction (dst > src, an LZ match
   shorter than its distance) was a byte loop; it now copies eight bytes per
   iteration. `intrinsics.mem_move`'s separate backward byte loop is deleted
   (the primitive is overlap-safe in both directions) and `mem_zero` fills
   words instead of bytes. Chunk 13: **74.36 -> 72.42 G (-2.6%)**. A
   differential program (sizes 0..300 x distances 0..40, both directions,
   checked against a reference byte loop) exits identically to the oracle's
   build.
4. **Idempotent canonicalization collapse** (`encoder.odin`). A sign/zero
   extension or 32-bit move repeated on the same registers with no
   intervening write reproduces its own output, so the repeat is dropped.
   The record is invalidated by any write to either register, by calls and
   by label binds; only flag-neutral instructions are tracked. Chunk 13:
   **72.42 -> 72.30 G (-0.2%)**.
5. **The inliner re-walks spliced bodies** (`sema/inline.odin`, up to four
   levels). A `#force_inline` helper called from a body that was itself just
   spliced was never revisited, so `re_bit -> re_bit_local` stayed a real
   call (29 call sites in chunk 13's binary). The per-proc call budget bounds
   the total expansion. Chunk 13: **72.30 -> 71.71 G (-0.8%)**; chunk 11:
   **167.45 -> 164.37 G (-1.8%)**.

Also in the encoder's value cache: a store through the temp-arena base
register (R15) no longer drops the cached frame-slot values - the arena sits
below the named slots, so it cannot alias them.

### Evidence: instructions per compress chunk

`perf stat -e instructions:u`, mean of two runs per binary, G instructions.
The suite draws random inputs, so the per-chunk oracle varies by a few
percent between runs (the totals are the stable arbiter). All 16 outputs are
byte-identical to the oracle's.

| chunk | oracle | odinc | odinc / oracle |
| --- | ---: | ---: | ---: |
| 1/16 | 139.1 | 142.9 | 1.03x |
| 2/16 | 25.0 | 32.1 | 1.28x |
| 3/16 | 169.4 | 171.9 | 1.01x |
| 4/16 | 384.7 | 477.2 | 1.24x |
| 5/16 | 258.5 | 317.6 | 1.23x |
| 6/16 | 156.9 | 168.2 | 1.07x |
| 7/16 | 145.9 | 150.2 | 1.03x |
| 8/16 | 434.0 | 365.5 | 0.84x |
| 9/16 | 184.9 | 208.7 | 1.13x |
| 10/16 | 67.1 | 59.6 | 0.89x |
| 11/16 | 125.4 | 164.4 | 1.31x |
| 12/16 | 67.5 | 69.3 | 1.03x |
| 13/16 | 56.6 | 71.7 | 1.27x |
| 14/16 | 360.0 | 409.4 | 1.14x |
| 15/16 | 188.8 | 219.9 | 1.16x |
| 16/16 | 216.1 | 231.9 | 1.07x |
| total | 2980.1 | 3260.6 | 1.09x |

The worst chunk is now 11 at 1.31x (it was 13 at 1.41x; the per-chunk ratios
move with the random inputs, the total does not).

### Deterministic component benchmark

Six components measured separately with `perf stat -e instructions:u`
(repeatable to the instruction), base 960ae3f4 -> this round: indexed slice
loops -0.31%, string compare -3.31%, byte scan -0.10%, histogram -0.11%,
copy loops (overlapping and not, sizes 1..256) **-36.14%**, match-length loop
-3.35%, MTF shift loop -2.30%. A mixed benchmark that includes eight bzip2
round trips moves -0.04%: the round's wins are in generic memory/header
plumbing, not in bzip2's own loops.

### Correctness

- All 16 compress chunks produce byte-identical output to the oracle's at
  the final commit (`tools/official_chunks.sh --chunks 16 --jobs 2`,
  "CHUNKED PASS (16/16 chunks)", 0 failing tests, 0 diff lines), and at every
  intermediate measured commit for chunks 11 and 13.
- `tests/e2e.sh` full run passes (exit 0) with the final compiler.
- `src/backend/x64` (140 tests) and `src/ir` (54 tests) pass under ODINC_BIN.
- The copy primitive and the string equality were additionally validated by
  differential programs against the oracle's build (overlap x size grid;
  656 string comparisons over lengths 0..20 including first-difference
  positions and ordering operators).

## M8.234 (tentative) direct-emitter round 5: shift forms, leaf immediates, RBX staging

Baseline on the current tree: the 16 chunk binaries of the compress suite
measure **oracle 3018.1 G vs odinc 3264.2 G = 1.08x** instructions:u (mean of
two runs per chunk; the M8.232 snapshot was 2980.1 vs 3260.6 = 1.09x). The
worst chunks are 11 (1.31x), 2 (1.29x), 13 (1.26x), 4 (1.24x) and 5 (1.22x);
chunks 8 (0.84x) and 10 (0.89x) still beat the oracle.

### Profile: chunk 11 (the worst)

Top self cost: `mf_skip` 20.5%, `mf_get_matches` 16.5%, `lit_encode` 15.0%,
`code_one_block` 6.7%, `rc_literal` 5.9%, `get_optimum_fast` 4.2%,
`get_optimum` 4.1%. The oracle binary keeps its symbols, so the same chunk
profiles like-for-like: `mf_skip` 25.2%, `mf_get_matches` 20.4%,
`decode_real` 12.8%, `lit_encode` 6.4%, `code_one_block` 3.7%. In absolute
terms the LZMA match finder is at parity (mf_skip 32.4 G vs 31.6 G,
mf_get_matches 26.0 G vs 25.6 G) - the remaining gap is concentrated in the
range coder: `lit_encode` 23.7 G vs 8.0 G (3.0x) and `code_one_block` 10.6 G
vs 4.6 G (2.3x).

Dynamic mnemonic mix of the chunk at the baseline: `mov` 53.1% (frame
stores 23.9, frame loads 17.2, reg-reg 5.6, memory 4.5), `cmp` 8.3, `add`
6.9, `movzbl` 3.7, `push` 3.5, `sub` 2.8, `xor` 2.5, `test` 2.3, `pop` 2.3,
`lea` 1.8, `movups` 1.2. Frame traffic is ~42% of the run: the stack machine
itself is the remaining cost, and the range coder is where it bites hardest
- a `re_bit_local` iteration spills every intermediate (ttt, bound, mask, r,
prob) to a frame slot and reloads it, while the oracle keeps them in
registers. After this round `push`+`pop` are down to 2.7% (from 5.8%).

### What changed

All in the direct emitter (`src/backend/x64/module_emit.odin`, new helpers in
`encoder.odin`); no language or stdlib change.

1. **u32 shift forms.** A u32 shift now uses the 32-bit instruction: it
   truncates to 32 bits and zero-extends in one go, which *is* the canonical
   u32 form, so the trailing `mov eax,eax` normalization disappears (checked
   shifts, immediate shifts, compound shifts, simd lanes). A left shift by a
   count >= the width emits `xor eax,eax` instead of shift-plus-truncate.
2. **Leaf immediates.** The leaf-operand grammar (`emit_simple_operand_to_reg`)
   used to cover only `leaf +/- literal`. It now covers every integer ALU op
   by an immediate - `and/or/xor/mul/shl/shr`, with the literal on either side
   for the commutative ones - so shapes like `u32(cur[1]) << 8` or `x & mask`
   as the right operand of a binary op no longer stage through push/pop. u32
   accepts any 32-bit immediate in its 32-bit form.
3. **Compound shifts by a literal.** `x <<= 1` was a full staging temp plus a
   count-register guard; it is now load, one immediate shift, store.
4. **RBX staging.** The generic binary path saved the left operand with
   push/pop while the right operand evaluated. RBX is callee-saved and unused
   by ordinary emission, so the outer staging level keeps it there:
   commutative ops read it as the second operand directly (one instruction
   less), the others swap it back into RAX/RCX exactly like the pop path (same
   count, no memory traffic). It is gated on `expr_can_clobber_stage` - a
   conservative whitelist of call-free shapes - because a callee staging in
   the same register would overwrite it; and it is only enabled for the
   direct backend, since in an SSA module the SSA-emitted procedures keep
   their own values in RBX across calls to direct-emitted helpers (the first
   version clobbered them and broke four SSA unit tests). The wide
   fixed-point division, which used RBX/R13/R14 as scratch, now saves them
   like R15.
5. **Canonical call returns.** A call to a known Odin procedure returns its
   value already canonical (the return path normalizes it), so the
   `mov eax,eax` / `movsxd` after the call is only emitted for a foreign
   callee or an indirect call whose target is unknown.
6. **Store through the lvalue address.** A leaf RHS store kept the target
   address in R8 before evaluating the operand; the leaf path never touches
   RAX, so the address stays there and the copy disappears.

### Evidence: chunk 11 checkpoints

`perf stat -e instructions:u`, mean of two runs of the same chunk source
(chunk sources draw random inputs, so single-chunk deltas carry a few percent
of noise; the full-suite table below is the stable arbiter).

| step | G | vs previous |
| --- | ---: | ---: |
| baseline | 164.24 | - |
| 32-bit u32 shift forms + leaf immediates | 161.08 | -1.9% |
| RBX staging | 160.08 | -0.6% |
| compound shifts by a literal | 158.42 | -1.0% |
| canonical call returns | 158.28 | -0.1% |
| store through the lvalue address | 156.96 | -0.8% |

Chunk 13 (the other worst chunk): 71.47 -> 70.63 after the first step (-1.2%)
and 70.40 after RBX staging (-0.3%).

### Evidence: instructions per chunk

`perf stat -e instructions:u`, mean of two runs per binary, G
instructions. The suite draws random inputs, so the per-chunk oracle
varies by a few percent between runs (the totals are the stable
arbiter). All 16 outputs are byte-identical to the oracle's.

| chunk | oracle | odinc | odinc / oracle |
| --- | ---: | ---: | ---: |
| 1/16 | 139.3 | 137.5 | 0.99x |
| 2/16 | 25.1 | 31.2 | 1.24x |
| 3/16 | 147.0 | 142.9 | 0.97x |
| 4/16 | 384.2 | 468.6 | 1.22x |
| 5/16 | 258.1 | 307.7 | 1.19x |
| 6/16 | 156.8 | 162.7 | 1.04x |
| 7/16 | 152.8 | 181.8 | 1.19x |
| 8/16 | 434.0 | 350.4 | 0.81x |
| 9/16 | 184.6 | 201.4 | 1.09x |
| 10/16 | 67.1 | 57.3 | 0.85x |
| 11/16 | 125.4 | 157.0 | 1.25x |
| 12/16 | 67.8 | 68.1 | 1.00x |
| 13/16 | 56.6 | 69.7 | 1.23x |
| 14/16 | 375.5 | 380.3 | 1.01x |
| 15/16 | 189.9 | 213.4 | 1.12x |
| 16/16 | 216.1 | 224.7 | 1.04x |
| total | 2980.3 | 3154.7 | 1.06x |

The total moves from **1.08x to 1.06x** (odinc 3264.2 G -> 3154.7 G,
-3.4%). The worst chunk is still 11 at 1.25x (was 1.31x); chunks 1, 3,
8 and 10 are now faster than the oracle and chunk 12 is at parity.

### Correctness

- All 16 compress chunks produce byte-identical output to the oracle's
  (`tools/official_chunks.sh --chunks 16 --jobs 2`, "CHUNKED PASS (16/16
  chunks)", 0 failing tests, 0 diff lines) with the final compiler.
- `src/backend/x64` (141 tests) passes under ODINC_BIN; `src/ir` (54 tests)
  passes (two SSA tests failed once while the chunk suite was running and
  pass standalone - they are memory-hungry, not affected by the direct
  emitter).
- The full e2e suite passes.
- A differential program over every integer width and every immediate op
  (`x << k`, `x >> k`, `x & k`, `x | k`, `x ~ k`, `x * k` as the right
  operand of an outer op, indexed loads and conversions as leaves, shift
  counts at and past the width, compound shifts) produces identical output
  under both compilers.

## M8.238 (tentative) direct-emitter round 6: memory-destination ALU, 32-bit immediate forms

Baseline on the current tree: the 16 chunk binaries measure **oracle 2980.4 G
vs odinc 3193.9 G = 1.07x** instructions:u (mean of two runs per binary; the
oracle side is the same binaries as the M8.234 table, which are unchanged).
Chunk 11 (1.25x at the baseline, and the worst chunk of the M8.234 table;
chunk 7 was the worst single chunk here at 1.42x) is where the range coder
lives: `mf_skip` 21.3%, `mf_get_matches` 17.4%, `lit_encode` 14.0%,
`code_one_block` 6.35%, `rc_literal` 6.0%, `get_optimum` 4.2%. The M8.234
like-for-like comparison still holds - the LZMA match finder is at parity with
the oracle and the range coder is 2-3x (`lit_encode` 3.0x,
`code_one_block` 2.3x) - so this round keeps attacking the per-bit spill
traffic of the bit coder and the generic stack-machine plumbing around it.

### What changed

All in the direct emitter (`src/backend/x64/module_emit.odin` + one helper in
`encoder.odin`); no language or stdlib change.

1. **Memory-destination ALU for compound assignment.** `x op= y` for a
   group-1 op (add/sub/and/or/xor) used to load the old value, apply the op in
   a register and store it back. When the target is addressable, the encoder's
   new `emit_alu_mem_reg` turns it into one read-modify-write
   (`add [rax+off], rcx`): the simple-local form, the direct field chain and
   the generic lvalue all use it. A range-coder `rc.low += u64(mask)` drops
   from five instructions to two.
2. **No-alias commutative compound.** If the RHS cannot write memory (the
   same conservative call-free whitelist as the RBX staging,
   `expr_can_clobber_stage`), it cannot alias the target, so no old value has
   to be read first: the RHS is evaluated and applied straight to the slot
   (`[x] op= rax`). `x += a & b` loses its staging temp entirely.
3. **32-bit immediate ALU forms for u32.** The constant-right binary path
   still used the 64-bit immediate form plus `mov eax,eax` for add/sub/and/
   or/xor/mul on u32; the 32-bit form zero-extends, so one instruction
   disappears per op (`sub $1,%eax` instead of `sub $1,%rax; mov %eax,%eax`).
4. **Literal index as a displacement.** In the leaf-operand path `p[3]` now
   becomes `p+12` in the load's displacement instead of materializing the
   index in R11 and using a SIB form.
5. **Literal-literal folding.** A constant subexpression the checker left
   unfolded (`2048 - 31`) folds at emit time with the language's wrapping
   semantics. On this suite it is a no-op (the checker already folds these in
   the current tree), kept because it is general.
6. **The target address stays in RBX for a generic store.** For a `.Set`
   whose RHS is not a leaf, the target address was saved to a frame temp and
   reloaded after the RHS. When the RHS cannot enter another procedure the
   address survives in RBX instead: no temp store, no reload.

### Evidence: chunk 11 checkpoints

`perf stat -e instructions:u`, mean of two runs of the same chunk source
(chunk sources draw random inputs, so single-chunk deltas carry a few percent
of noise; the full-suite table below is the stable arbiter).

| step | G | vs previous |
| --- | ---: | ---: |
| baseline | 156.61 | - |
| memory-destination ALU | 152.98 | -2.3% |
| 32-bit immediate ALU forms for u32 | 152.33 | -0.4% |
| literal index as a displacement | 150.91 | -0.9% |
| literal-literal folding | 150.90 | -0.0% |
| no-alias commutative compound | 149.04 | -1.2% |
| RBX keeps the generic store address | 148.20 | -0.6% |

Chunks 13 and 4 at the end of the round: 70.11 -> 67.93 G (-3.1%) and
469.46 -> 446.63 G (-4.9%).

### Evidence: instructions per chunk

`perf stat -e instructions:u`, mean of two runs per binary, G
instructions. The oracle side is the same untouched binaries as the
M8.234 table; the suite draws random inputs, so the per-chunk ratios
move a few percent between runs and the total is the arbiter. All 16
outputs are byte-identical to the oracle's.

| chunk | oracle | odinc | odinc / oracle |
| --- | ---: | ---: | ---: |
| 1/16 | 139.3 | 134.3 | 0.96x |
| 2/16 | 25.1 | 30.0 | 1.20x |
| 3/16 | 147.0 | 157.0 | 1.07x |
| 4/16 | 384.2 | 447.6 | 1.17x |
| 5/16 | 258.1 | 300.5 | 1.16x |
| 6/16 | 156.8 | 156.8 | 1.00x |
| 7/16 | 152.8 | 198.5 | 1.30x |
| 8/16 | 434.0 | 340.5 | 0.78x |
| 9/16 | 184.6 | 193.1 | 1.05x |
| 10/16 | 67.1 | 54.2 | 0.81x |
| 11/16 | 125.4 | 148.2 | 1.18x |
| 12/16 | 67.8 | 64.3 | 0.95x |
| 13/16 | 56.6 | 68.0 | 1.20x |
| 14/16 | 375.5 | 387.4 | 1.03x |
| 15/16 | 189.9 | 198.7 | 1.05x |
| 16/16 | 216.1 | 218.7 | 1.01x |
| total | 2980.3 | 3097.8 | 1.04x |

The total moves from **1.07x to 1.04x** (odinc 3193.9 G -> 3097.7 G,
-3.0%). The worst chunk is 7 at 1.30x (its own instructions fell 8.6%,
from 217.2 G to 198.5 G - the ratio moved because the oracle's chunk-7
input draw varies); chunk 11 is 1.18x (was 1.25x), and chunks 1, 8, 10
and 12 are faster than the oracle.

### Correctness

- All 16 compress chunks produce byte-identical output to the oracle's
  (`tools/official_chunks.sh --chunks 16 --jobs 4`, "CHUNKED PASS (16/16
  chunks)", 0 failing tests, 0 diff lines).
- `src/backend/x64` (143 tests) passes under ODINC_BIN; `src/ir` (54 tests)
  passes.

## M8.239 (tentative) direct-emitter round 7: constant right operands

Baseline on the current tree (rebased onto main 9b64e8e3): the 16 chunk
binaries measure **oracle 2980.4 G vs odinc 3080.6 G = 1.03x**
instructions:u (mean of two runs per binary). Chunk 11, the range-coder
chunk, is 148.2 G against the oracle's 125.4 G.

### Findings

Chunk 11's bit-coder loop is down to ~30 instructions per bit, and the
largest remaining single items were *constant materializations*:

```
mov $0x7e1,%eax ; and %eax,-0x10(%rbp)      ; mask &= BIT_MODEL_TOTAL - ((1 << NUM_MOVE_BITS) - 1)
push $0x1f ; pop %rax ; add %eax,-0x10(%rbp) ; mask += (1 << NUM_MOVE_BITS) - 1
```

`2048 - 31` and `32 - 1` are constant expressions, but the checker folds
them to a value while keeping an expression tree around it (the conversion
to the target type, or the folded arithmetic itself). The compound
assignment fast paths test for a bare `Int_Literal`, so they missed these and
fell back to "materialize the constant in a register, then apply the op to
the slot" instead of the one-instruction read-modify-write.

### What changed

`peel_int_literal` (module_emit.odin) recognizes a constant integer
expression - a literal under value-preserving conversions and folded
arithmetic - applying every conversion and every op at its own kind with the
language's wrapping semantics. The compound local ALU and shift paths, the
field-chain compound path and the constant-right binary path use it. The two
lines above become `andl $0x7e1,-0x10(%rbp)` and `addl $0x1f,-0x10(%rbp)`.

### Evidence: chunk 11

`perf stat -e instructions:u`, interleaved three runs of each binary:

| binary | mean G |
| --- | ---: |
| baseline | 148.20 |
| constant right operands | 147.36 (-0.57%) |

### Evidence: instructions per chunk

`perf stat -e instructions:u`, mean of two runs per binary, G instructions;
the oracle side is the same untouched binaries as the M8.234 table. All 16
outputs are byte-identical to the oracle's.

| chunk | oracle | odinc | odinc / oracle |
| --- | ---: | ---: | ---: |
| 1/16 | 139.3 | 133.8 | 0.96x |
| 2/16 | 25.1 | 29.8 | 1.19x |
| 3/16 | 147.0 | 154.0 | 1.05x |
| 4/16 | 384.2 | 445.8 | 1.16x |
| 5/16 | 258.1 | 298.3 | 1.16x |
| 6/16 | 156.8 | 156.2 | 1.00x |
| 7/16 | 152.8 | 205.0 | 1.34x |
| 8/16 | 434.0 | 339.4 | 0.78x |
| 9/16 | 184.6 | 193.1 | 1.05x |
| 10/16 | 67.1 | 54.1 | 0.81x |
| 11/16 | 125.4 | 147.3 | 1.18x |
| 12/16 | 67.8 | 64.9 | 0.96x |
| 13/16 | 56.6 | 67.7 | 1.20x |
| 14/16 | 375.5 | 382.9 | 1.02x |
| 15/16 | 189.9 | 205.6 | 1.08x |
| 16/16 | 216.1 | 218.7 | 1.01x |
| total | 2980.4 | 3096.7 | 1.04x |

The suite total is unchanged within the per-chunk input randomness (the
baseline run totalled 3080.6 G, this one 3096.7 G - single chunks move by a
few percent between runs, the total by ~0.5%).

### What remains

The bit-coder loop still reloads every intermediate from its frame slot:
`ttt`, `bound`, `mask`, `r` and the `rc` fields each live in memory and are
re-read after every operation, because the direct emitter has no register
allocator for locals. The oracle keeps the whole coder state in registers.
Closing that needs a block-local register allocator (keep plain, non-escaped
locals in callee-saved registers, flush at label binds and direct-slot
accesses), which is the next real step and not a peephole.

The largest absolute gaps are now the bzip2 chunks (4 and 7): their
`bzip2_decode_block` MTF shift loop costs ~15 instructions per byte moved
(two bounds checks, a memory-resident loop counter and a recomputed field
address) against the oracle's ~6.

### Correctness

- All 16 compress chunks produce byte-identical output to the oracle's
  (`tools/official_chunks.sh --chunks 16 --jobs 4`, "CHUNKED PASS (16/16
  chunks)", 0 failing tests, 0 diff lines).
- `src/backend/x64` (143 tests) and `src/ir` (54 tests) pass under ODINC_BIN.
- Differential programs against the oracle's build: every integer width for
  constant-expression right operands (masks, shifts, compound ops) and the
  round-5/6 leaf and compound-operand grid produce identical output.

## M8.242 (tentative) direct backend + inliner round 8: constant moves, named-result and tiny-call splicing

Baseline on the current tree: the 16 official compress chunks measure
**oracle 3000.9 G vs odinc 3094.3 G = 1.03x** `instructions:u` (one run per
chunk). This reproduces the M8.239 snapshot (1.04x); the "~2x" figure in older
notes is stale. The seeded differential below is the arbiter for this round.

### Seeded differential (exact, repeatable)

The official suite's few entropy-seeded tests make single runs noisy, so each
of the 16 merged chunk sources was copied with `rand.reset_u64(42)` inserted
at the start of `main` and built three ways: the baseline compiler (this
branch's parent), the final compiler, and the official compiler. `perf stat
-e instructions:u` on the fixed workload is repeatable to the instruction.

| chunk | oracle | before | after | after vs before | after / oracle |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1/16 | 414.8 | 487.3 | 476.6 | -2.2% | 1.15x |
| 2/16 | 72.9 | 96.1 | 93.0 | -3.2% | 1.28x |
| 3/16 | 101.1 | 91.3 | 90.4 | -1.0% | 0.89x |
| 4/16 | 355.0 | 399.4 | 396.2 | -0.8% | 1.12x |
| 5/16 | 145.9 | 164.0 | 161.9 | -1.3% | 1.11x |
| 6/16 | 146.2 | 140.6 | 138.3 | -1.6% | 0.95x |
| 7/16 | 160.7 | 186.5 | 184.6 | -1.0% | 1.15x |
| 8/16 | 331.7 | 234.2 | 231.5 | -1.2% | 0.70x |
| 9/16 | 124.0 | 118.2 | 116.7 | -1.3% | 0.94x |
| 10/16 | 184.7 | 185.8 | 181.3 | -2.4% | 0.98x |
| 11/16 | 229.9 | 270.7 | 260.5 | -3.8% | 1.13x |
| 12/16 | 175.7 | 161.9 | 159.5 | -1.5% | 0.91x |
| 13/16 | 58.8 | 70.1 | 68.6 | -2.2% | 1.17x |
| 14/16 | 232.8 | 210.6 | 204.6 | -2.8% | 0.88x |
| 15/16 | 168.5 | 185.9 | 181.2 | -2.5% | 1.08x |
| 16/16 | 140.3 | 155.5 | 153.3 | -1.4% | 1.09x |
| total | 3043.0 | 3158.2 | 3098.3 | **-1.9%** | **1.02x** |

The like-for-like ratio goes from **1.038x to 1.018x**. Unseeded, two final
runs measured 3063.7 / 3073.4 G against 3084.1 / 3028.1 G for the oracle
(0.993x and 1.015x; a wash inside the random-input spread, as the seeded
table predicts).

### What changed

1. **Constant moves are one instruction** (`encoder.odin`). A constant that
   fits imm8 was materialized as `push imm8; pop reg` (two instructions,
   3-4 bytes) instead of `mov r32, imm32` (one, 5-6 bytes). Instruction count
   is the metric here, and the pair appeared in every hot procedure (loop
   bounds, masks, bit-coder constants). Seeded suite: **-1.06%**.
2. **Named-result statement splicing** (`sema/inline.odin`). Statement
   splicing required unnamed results, so `#force_inline` helpers such as the
   LZMA range-coder `rc_literal`/`rc_tree`/`rc_bit_select` stayed real calls
   even when their returns were fully explicit. A named result is just a
   callee local; the splicer now accepts it when every return spells out its
   results (the checker desugars bare returns). Seeded suite: **-0.65%**.
   Chunk 11 alone: 270.7 -> 260.5 G.
3. **Tiny single-result calls splice too** (`sema/inline.odin`). Automatic
   statement splicing was limited to multi-result calls; a tiny single-result
   helper (<= 64 checked nodes) now splices on the same terms. Void callees
   stay call-only unless `#force_inline`: splicing them exposed
   address-taken locals to mem2reg in a shape where a second pass still
   promoted an alloca (the `src/ir` idempotence test). Seeded suite:
   **-0.16%** net.
4. **Expression inline cap 12 -> 24 nodes** (`sema/inline.odin`): **-0.04%**.

Cumulative: **-1.90%** seeded instructions. A bounds guard in `inline_copy_stmt`
(a statement kind that leaves `local` at zero with a zero-local callee) was
found by e2e and is covered by the suite.

### Profile after the round: chunk 11

`perf record -e instructions:u` on chunk 11, resolved through
`ODINC_DEBUG_SYM_MAP` (final 258.4 G, oracle 229.0 G = 1.13x):

| procedure | final | oracle |
| --- | ---: | ---: |
| LZMA `decode_real` (self, helpers now spliced in) | 69.6 G (26.9%) | 80.2 G (35.0%) |
| deflate block level | 32.8 G (12.7%) | 13.6 G (5.9%) |
| deflate find match | 18.6 G (7.2%) | 37.2 G (16.3%) |
| LZMA `rc_tree` | 9.2 G (3.6%) | inlined above |
| deflate load u64 | 8.3 G (3.2%) | 9.0 G (3.9%) |
| SHA-256 transform | 7.4 G (2.9%) | inlined |
| LZMA `rc_bit` | 6.7 G (2.6%) | inlined above |
| refill window | 6.1 G (2.4%) | 2.8 G (1.2%) |

The profile shape now matches the oracle's: `decode_real` is the top entry on
both sides and the range-coder helpers no longer appear as separate hot
procedures. What remains is the direct emitter's stack-machine cost (frame
traffic around every value) plus oracle-side inlining of runtime assertions
and small helpers; the deflate match finder is already ahead of the oracle.

### Rejected experiments

- Clearing `is_builtin_wrapper` for runtime nested declarations/literals
  (so `quarter_round` and friends inline): **-0.10%** seeded, but it broke the
  interface-pruning invariant - a pruned build could not inline a body that a
  plain build could, and the e2e `build_iface_refused_replay_never_emits_stub`
  binaries differed in size. Reverted.
- Automatic splicing of tiny void callees: **-0.44%** seeded, but it exposed
  a non-idempotent mem2reg shape (`src/ir.test_passes_idempotent`: the second
  pass promoted one alloca). Restricted to non-void callees.

### Correctness

- All 16 compress chunks: outputs byte-identical to the oracle
  (`tools/official_chunks.sh --chunks 16 --jobs 4`, "CHUNKED PASS", 0
  failing tests, 0 diff lines).
- `src/sema` 64/64, `src/backend/x64` 156/156, `src/ir` 54/54 under
  `ODINC_BIN`.
- Full `tests/e2e.sh`: 1595 ok, 0 failed (including the interface-cache cases
  above).
- OLS test suite under the direct backend: 1115/1115, exit 0.
- hello output identical to the oracle. bst output matches the oracle except
  the leak report's caller-location text (`(0)` instead of
  `bst.odin(17:7)`), which the baseline compiler prints identically - a
  pre-existing gap, unchanged by this round.
