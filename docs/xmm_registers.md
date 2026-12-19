# XMM registers in the direct emitter (survey + design)

Status: survey and smallest prototype. No allocator exists for XMM values in
the direct path; the SSA backend allocates XMM for scalar floats only.

## What exists today

- **SIMD values are memory objects.** A `#simd [4]u32` or `[4]u32` value is an
  aggregate: every expression that produces one yields its *address* in RAX,
  and every consumer reads from that address. Locals live in frame slots
  (`local_offsets`), results go to `alloc_temp` slots.
- **XMM registers are fixed scratch, not allocated.** `module_emit.odin`
  references XMM0 (580 times), XMM1 (287), XMM2 (86), XMM3 (42), XMM4 (22),
  XMM5 (12). Each helper has its own convention: `emit_simd_arith_mem` loads
  the two operands into XMM0/XMM1, computes in place and stores the result;
  `emit_swizzle_expr`, the shift path and the AES-NI intrinsic wrappers do the
  same. No value survives from one helper invocation to the next: between two
  vector operations the value is always stored to a slot and reloaded.
- **No clobber tracking.** A helper may clobber any XMM it likes; callers
  never hold a value in an XMM across a helper call. Calls to procedures
  clobber everything.
- **The SSA backend** has a real register allocator with GP and XMM banks
  (`ssa_regalloc.odin`) but only for scalar value classes - `F32`/`F64` in
  XMM. SIMD and matrix locals are rejected during IR lowering
  (`src/ir/lower.odin`: "simd/matrix local in '<proc>'"), so every procedure
  that touches a SIMD local falls back to the direct emitter.

## Where the instructions go

For one `v0 = simd.add(v0, v1)` after inlining `core:simd.add`:

| part | instructions |
| --- | ---: |
| parameter initializations (2 x 16-byte copy) | ~12 |
| operand address setup + packed add | ~7 |
| result temp store + copy back to `v0` | ~8 |

So ~4 arithmetic instructions against ~23 moves. The copies are 16-byte
`emit_copy_bytes` calls: two 8-byte GPR load/store pairs each.

## Candidate designs, smallest first

1. **XMM copies for 16-byte moves.** `emit_copy_bytes` copies 16 bytes with
   2x(mov r8,[rax]; mov [rcx],r8). One `movups xmm,[rax]; movups [rcx],xmm`
   pair halves that. Cheap, general, but only touches the copy traffic.
2. **Destination forwarding.** In `v0 = <simd expr>` the statement knows the
   target slot; a hint on `Proc_Builder` lets the vector helper write the
   result there instead of a temp that is then copied. Saves one copy per
   vector op.
3. **XMM0 shadow cache.** Remember "XMM0 currently holds slot S" between
   helper invocations, so a store-then-reload of S is elided. Sound only with
   complete clobber tracking: every XMM0 writer (including float paths and
   calls) must invalidate. There is no central instruction-emission point to
   hook, so this needs an explicit policy and an audit of every XMM user.
4. **SSA lowering of SIMD locals.** The end state: lower SIMD aggregate
   locals to vector values in `src/ir`, and let the existing XMM bank in the
   register allocator do the work. This is what makes `_dq_round_simd128`
   and `gctr_hw` fast, and it also fixes SSA fallback coverage.

Prototype taken this round: (1), as the smallest change that reduces the
aggregate traffic around every vector operation without changing any value
semantics. Designs (2)-(4) are the follow-up.
