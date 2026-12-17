# M8.3 status: SSA backend MIR, selection, linear-scan allocation

Status: M8.3 complete for the scalar subset lowered by `src/ir/lower.odin`.
Opt-in via `-backend:ssa` (or `ODINC_BACKEND=ssa`); the direct emitter stays
the default backend. The register allocator is selectable with
`-ssa-regalloc:linear` (default) or `-ssa-regalloc:spill` (the M8.2 reference).

## What the SSA backend compiles today

Per procedure: lower checked -> SSA IR -> MIR -> register allocation ->
machine code through the existing encoder.

Covered operations (one-word `Int` and `Float` value classes):

- constants (int/float), `Copy`, `Phi`, `Select`, `Undef`;
- integer add/sub/mul/div/rem (signed and unsigned), and/or/xor, shifts,
  negate, complement;
- float add/sub/mul/div/negate (f32 and f64);
- integer and float comparisons (`Setcc`, with the unordered handling the
  direct emitter uses; `ICmp` feeding a `Cond_Br` is fused into `Cmp`+`Jcc`
  when the compare has a single use);
- scalar conversions: extend/truncate, bitcast int<->float, int<->float,
  f32<->f64;
- `Alloca`, `Load`, `Store`, `Field_Ptr`, `Elem_Ptr` (base + index*stride +
  offset), `Global_Addr`, `Proc_Addr`;
- direct calls with the shared SysV classifier (`classify_arguments`):
  register and stack arguments, integer and SSE banks, context slot, one
  scalar result;
- `Br`, `Cond_Br`, `Ret`, `Unreachable`; phis become edge copies with
  trampolines for conditional edges.

Everything else falls back per procedure to the direct emitter. The fallback
count is printed with `-show-timings` as
`timings: ssa backend: N proc(s) emitted, M fell back to direct, ...`.

## Per-procedure fallback policy

A procedure is emitted by the SSA backend only when it lowers, selects, and
*every procedure it calls* is also SSA-emittable (greatest fixpoint over the
call graph, recursion allowed). SSA procedures do not carry a context value,
so this rule guarantees an SSA caller never calls a direct-emitted callee
that might use its context. Direct code may call SSA procedures (the SSA side
ignores the context register).

F16 arithmetic, bit sets, pairs (string/slice/any/i128), aggregates,
defer/or-return, switches, foreign calls, multi-returns and anything else the
IR lowering does not support fall back today.

## Register allocation (M8.3)

`src/backend/x64/ssa_regalloc.odin`:

- **Liveness**: block table over the flat MIR list (every `Label` starts a
  block), CFG edges from every branch in a block (a block may hold a `Jcc`
  followed by more code and a `Jmp`), and standard backward dataflow for
  block live-in/live-out sets.
- **Live intervals**: per vreg over doubled instruction positions (`[start,
  end)` half-open; a def starts at `2p+1`, a use ends at `2p+1`, and all
  members of a parallel-move group sit at `2p`, so a group's destinations
  interfere with all of its sources while an ordinary copy's destination
  may coalesce with its source). Loop extension across back edges plus a
  backward extension for values live-in to a block but defined later in
  layout order (loop-carried values and phi results).
- **Banks**: GP and XMM. The encoder's scratch registers are reserved
  (`rax rcx rdx r10 r11`, `xmm0 xmm1 xmm15`), leaving 9 GP and 13 SSE
  registers allocatable. rsp/rbp are reserved.
- **Fixed ABI intervals**: calls are clobber points occupying both halves of
  their position for every caller-saved register. A value whose interval
  covers a call can only take a callee-saved GP register (all XMM registers
  are caller-saved, so XMM values crossing calls spill). Used callee-saved
  registers are saved in the prologue and restored in the epilogue.
- **Spill weights**: `10^loop_depth` per use, normalized by interval length,
  with a `1 + 2*calls_crossed` bonus for call-crossing values. Lowest-weight
  eviction, whole-interval spilling (no splitting yet), and spill slot reuse
  for non-overlapping intervals (8/16-byte slots).
- **Pairs**: 2-word values (`Pair_Int`/`Pair_Float`) get one interval with two
  registers from the same bank, or a 16-byte slot. The M8.3 encoder subset has
  no pair operations yet, so this is exercised by unit tests only.
- **Move hints**: `Mov dst, src` pairs prefer each other's register (checked
  against interference), and self-moves are eliminated after assignment.
- **Parallel moves**: phi edge groups and ABI argument groups are resolved
  after allocation (dependency ordering, cycle breaking through
  `r11`/`xmm15`, self-move elimination).
- **Prologue**: entry parameters are one parallel copy from the ABI registers
  to their assigned locations (registers or slots), then stack parameters are
  loaded. The epilogue restores callee-saved registers before tearing down
  the frame.

The reference allocator stays available with `-ssa-regalloc:spill`; its
output is byte-identical to M8.2 (verified against the pre-change compiler).

### Encoder support

`src/backend/x64/ssa_encode.odin` keeps using fixed scratch registers, which
are never allocated, so every M8.2 sequence stays valid for any assignment.
ALU and SSE operations accumulate in the destination register when it has
one (2-address form) and fold a spilled second (or, for commutative ops,
first) operand into the instruction's memory form; the fold count is reported
as `folded reload(s)`.

## Evidence

- **Differential**: the 26 cases of `src/ir/lower_test.odin` (the same list
  the IR interpreter validates) are compiled with `-backend:ssa` under both
  `-ssa-regalloc:linear` and `-ssa-regalloc:spill` and compared against both
  the interpreter and the direct emitter: identical exit codes, every case
  fully SSA-emitted (zero fallbacks). Across the corpus linear scan keeps 290
  of 300 vregs in registers with 0 spills (7 coalesced moves); the reference
  spills all 300. The test asserts the strict improvement, so it cannot pass
  vacuously.
- **Full e2e under `ODINC_BACKEND=ssa`**: 471 passed, 4 failed - the three
  incremental-daemon tests (the daemon is intentionally bypassed for SSA) and
  the load-flaky bst timing gate.
- **Full suite (default backend)**: 474 e2e passed, the bst timing gate is
  load-flaky on shared machines (1 failure under load); unit packages green
  except the pre-existing `sema.test_check_variadic_errors` failure on main.
- **Stress programs** beyond the 26 cases (8+ int args, 10 float args, mixed
  int/float args, loops with calls, pointer swaps, u8/u32 narrowing, deep
  recursion, 24 simultaneous live values forcing spills): identical exit
  codes with both allocators.
- **Runtime** (best of 5, small programs): fib(30) direct 26 ms, SSA+linear
  19 ms, SSA+spill 28 ms; a call-heavy integer loop direct 90 ms, SSA+linear
  77 ms, SSA+spill 104 ms. Linear scan recovers roughly a quarter to a third
  of the all-spilled overhead and beats the direct emitter here; these are
  not gates.

## Known gaps / next

1. Interval splitting at spill points (Wimmer's second chance) instead of
   whole-interval spilling; rematerialization of constants/addresses.
2. Fixed-register constraints for div/shift/setcc chains: today the encoder's
   scratch registers are simply reserved, which costs a few registers but
   needs no constraint machinery.
3. Pair legalization in selection (strings/slices/any) so pair intervals are
   exercised end to end.
4. SSA construction and the simplify passes (mem2reg especially): today every
   local is an alloca, so most long-lived values are addresses and linear scan
   has little to do; mem2reg is the highest-value next step.
5. Peepholes after allocation (redundant extension elimination, Cmp+Jcc
   fusion at the machine level) and a machine-level verifier for debug builds.
