## M8.204 (tentative) - direct backend: zero fills, failure staging and leaf arguments

Round 4 of the hello-world size work (`fmt.println("hi")`, DEFAULT/direct
backend; `src/backend/x64/module_emit.odin` + `encoder.odin`). Baseline in this
worktree at main 25fdcad7, `ODINC_NO_CACHE=1`: executable **526,704** bytes
(text 445,566 / rodata 27,473 / data 45,848); the reference compiler builds the
same program at 443,440.

### Attribution

- `mov` was still 56% of the text (57.5 K instructions, 251 KB); frame
  loads/stores through RBP were ~153 KB of it.
- 28,966 RBP memory operands, 12,861 of them disp32 (89 KB of encoding vs
  63 KB for the disp8 ones).
- 2,256 consecutive 8-byte zero stores grouped in runs (15.2 KB): large
  zero-initialized locals were stored one word at a time (single runs of 128
  to 173 stores = 1-1.4 KB each).
- Every index bounds check emitted two identical out-of-line staging blocks
  (store index/count into the shared slots, jump to the stub), each preceded
  by a load-back pair that nothing read.
- `ODINC_DEBUG_FRAME` showed the 256-byte temp arena saturating in 40 of 409
  procedures. The window was filled by slots pinned for the procedure's
  lifetime (an address taken with `lea` is assumed to escape), after which
  every later statement's temps spilled permanently (24,848 bytes of
  permanent temps across 55 procedures).

### Changes

All direct-backend only except where the encoder is shared (the SSA backend
keeps `peep.enabled` false, so the branch fold never applies there).

1. **Long zero fills as a string store.** `emit_zero_bytes_at_rbp` keeps the
   per-word stores below 32 bytes; above that it emits
   `push rdi; push rcx; lea rdi; xor eax; mov ecx; cld; rep stosq
   [; rep stosb tail]; pop rcx; pop rdi` - ~20 bytes for any size. RDI/RCX
   are borrowed and restored; RAX stays the caller-visible scratch.
2. **Bounds-failure staging.** The failure stub already reads index/count
   from the shared slots, so the check sites store them and jump: the
   load-back pair before the jump is gone, the index is stored from its own
   register (no round trip through RAX), and the low and high checks of one
   index check share a single staging block (the low check jumps to it).
   Slice checks that just stored lo/hi/len jump to their stub directly.
3. **Bool-chain branch fold** (encoder). `setcc al; movzx eax, al` followed
   immediately by `test rax, rax; jcc` branches on the original flags
   instead: the two materialization instructions and the test are dropped
   (neither setcc nor movzx changes flags; the chain is anchored on byte
   length and invalidated by label binds). 482 sites.
4. **Direct staging copies.** Aggregate copies that wrote into a frame slot
   via `lea rcx, [slot]; copy [rax] -> [rcx]` now copy straight to
   `[rbp + disp]` (`emit_copy_bytes_to`): shorter by the lea and no longer
   pinning the slot (the address never escapes).
5. **Simple leaf call arguments.** A one-word GP argument that is a scalar
   local or literal loads straight into its argument register after the
   staged pops instead of `mov->rax; push; ...; pop`. It only defers when no
   later-evaluated argument can have a side effect (a call could change the
   leaf's storage before the deferred load), preserving left-to-right
   evaluation.
6. **Switch case-value temps** are released at the end of each case-value
   comparison (arena scope), so per-case comparison temps no longer fill the
   window for the whole switch.

Text and executable after each step (the executable is page-granular in the
LOAD segments, so a few KB of text change may not move it; text is the
fine-grained metric):

| step | text | executable |
|---|---|---|
| baseline | 445,566 | 526,704 |
| zero fills as rep stosq | - | 518,512 |
| bool-chain branch fold | - | 514,457 |
| bounds staging / nil compare | - | 510,361 |
| direct staging copies | - | 506,266 |
| simple leaf arguments | 424,888 | 506,224 |
| one staging block per index check, direct slice jumps | 415,686 | 493,936 |
| argument-order-safe simple leaves | **416,784** | **498,032** |

Final: executable 526,704 -> **498,032** (-28,672, -5.4%), text 445,566 ->
416,784 (-28,782, -6.5%). Target met: 1,968 bytes under 500,000 and 13,968
under 512,000 (500 KiB).

### The pin problem (measured, not fixed)

`ODINC_DEBUG_FRAME` counts set granules in the arena bitmap at procedure end:
in `write_type_writer` 31 of 32 granules stay set while the pin bitmap is
empty - a `lea`-pinned slot stays allocated after its statement releases,
consuming the window forever. `write_type_writer` keeps 11.8 KB of permanent
temps this way (frame 17,816 = 592 locals + 256 arena + 11,816 permanent).
A second window (R14) would double the recyclable space at ~17 bytes per
procedure; not implemented here.

Moving the shared bounds slots out of the arena (they are pinned for the whole
procedure) was measured and rejected: their accesses then need RBP disp32 and
the executable grew 526,704 -> 543,130.

### Suites

- `odin test src/backend/x64`: 129 pass; `src/ir`: 54 pass (also with
  `ODINC_BIN` pointing at the built odinc); `src/sema`: 57 pass.
- `tests/run.sh` (full, `E2E_TIMEOUT=7200`): 1,467 e2e cases pass, 3 fail
  (`ssa_machine_builtins`, `asm_named_register_clobbers`, `cpuid_xgetbv`) -
  all three fail identically with the base compiler at 25fdcad7 (two
  pre-existing direct-backend segfaults, and cpuid reporting no leaf 0), so
  they are not regressions. The `src/backend/llvm` unit package also fails
  (`opt verify failed`, the paused LLVM backend), likewise unrelated.
- hello prints `hi`; an out-of-range index reports `odinc: index out of
  bounds` and exits 1 (the with-context message path segfaults identically
  on the base compiler - pre-existing).
- OLS (`/var/tmp/ols_incr`, `build src -collection:src=src
  -no-bounds-check`): 7,667,680 bytes (M8.201: 8,196,080; pre-round-3
  8,880,112), and the binary runs (`ols version` -> `ols version dev`).
