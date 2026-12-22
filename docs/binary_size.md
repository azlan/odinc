## M8.205 (tentative) - direct backend: arena base after asm, cpuid staging

Two regressions from the M8.201/M8.204 direct-backend rounds, found by the e2e
cases `asm_named_register_clobbers`, `cpuid_xgetbv` and `ssa_machine_builtins`
after the merge batch.

### R15 (temp-arena base) clobbered by asm

The temp arena addresses its slots through R15 = rbp - arena_top -
ARENA_BIAS. A call to an asm template (or an indirect call, which may target
one) can clobber any register including R15, so the call path already
re-established it with `lea r15, [rbp - (arena_top + ARENA_BIAS)]` - but that
lea went through the encoder's arena rebase, which rewrites exactly that
access onto `[r15 + 0]`: the reload was a self-move, a no-op. With
`trash :: asm() [#volatile] { mov %r15, 0 }` called mid-procedure, the next
arena access faulted (r15 = 0, `mov %rax,0x78(%r15)`).

Fix: `reload_arena_base` (encoder.odin) emits the lea raw ([rbp + disp32]),
never rebased, and is called after asm/indirect calls in the direct emitter.
The arena stays enabled: the base is re-established immediately after the
call returns (the epilogue also restores the caller's R15 from [rbp-8]).

### cpuid/xgetbv arguments staged on the stack

Push staging stages one-word GP arguments on the machine stack and pops them
into their argument registers, leaving `stage_offsets` unset. cpuid/xgetbv
are lowered after staging and read their arguments back from the staged frame
slots, so they read `[rbp]` (the saved frame pointer) as leaf/subleaf: cpuid 0
reported a bogus max leaf, and xgetbv with a garbage ECX #GP-faulted (the
direct twin of `ssa_machine_builtins` segfaulted).

Fix: `inline_lowered_stub` disables push/simple staging for cpuid/xgetbv, so
their arguments stay in frame temps.

### Coverage

- encoder unit test `test_reload_arena_base`: the reload encodes raw
  RBP-relative (`4C 8D BD <disp32>`) while a normal arena access still
  rebases onto R15.
- e2e `asm_indirect_call_clobbers_arena`: the same R15 clobber reached
  through a procedure value (the indirect-call branch of the reload), next to
  the existing direct-call case.

### Results

- The three cases: before segfault (asm), `cpuid leaf 0 max < 1` exit 1,
  and direct exit 139 / ssa 42; after all pass (42 / `cpuid_ok` /
  ssa output identical to direct, exit 42).
- `tests/e2e.sh` (full): 1,472 cases pass, 0 fail.
- `odin test src/backend/x64`: 133 pass; `src/ir`: 54 pass; `src/sema`: 57.
- hello (`fmt.println("hi")`, direct): prints `hi`, 498,032 bytes (unchanged).
- OLS builds and runs (`ols version dev`, 7,679,968 bytes).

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
