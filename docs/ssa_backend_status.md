# M8.2 status: SSA backend MIR, selection, all-spilled allocation

Status: M8.2 complete for the scalar subset lowered by `src/ir/lower.odin`.
Opt-in via `-backend:ssa` (or `ODINC_BACKEND=ssa`); the direct emitter stays
the default backend.

## What the SSA backend compiles today

Per procedure: lower checked -> SSA IR -> MIR -> all-spilled allocation ->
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
`timings: ssa backend: N proc(s) emitted, M fell back to direct`.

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

## Evidence

- Differential: the 26 cases of `src/ir/lower_test.odin` (the same list the
  IR interpreter validates) are compiled with `-backend:ssa` and compared
  against both the interpreter and the direct emitter: identical exit codes,
  and every case is fully SSA-emitted (zero fallbacks). See
  `test_interp_matches_direct_emitter`.
- Full e2e under `ODINC_BACKEND=ssa`: all code-generation tests agree with
  the direct emitter; the only failures are the two incremental-daemon tests
  (the daemon is intentionally bypassed for `-backend:ssa`).
- Stress programs beyond the 26 cases (8+ int args, 10 float args, mixed
  int/float args, narrow-int conversions, u64<->f64, transmute, pointer
  params, loops) match the direct emitter.

## M8.3 recommendation: linear-scan register allocation

1. Add liveness: block live-in/live-out over RPO, then live intervals
   `[start, end)` per vreg with loop extension for values live across a back
   edge. MIR is already a flat instruction list with labels, so a block
   boundary table (first instruction of each label) is the only structural
   addition needed.
2. Linear scan with the register banks from the design (GP caller/callee
   saved, XMM), pre-colored fixed intervals for call ABI registers and
   rax/rdx/rcx fixed uses, spill weights with loop depth.
3. Keep the all-spilled path as the reference: a `-ssa-regalloc=spill` switch
   (or per-proc fallback when allocation finds no register) makes every
   regalloc change differentially testable against today's correct code.
4. Parallel-move resolution for phi copies and call ABI moves (cycle
   breaking), then move coalescing.
5. Extend MIR memory operands so reloads fold into uses; keep pairing this
   with the 26-case differential list plus the e2e suite under
   `ODINC_BACKEND=ssa`.

The current MIR interface (`M_Instr` with vreg operands, `M_Alloc.slots`)
already isolates allocation from selection and encoding, so linear scan can
land without touching either.
