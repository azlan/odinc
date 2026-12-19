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

## Prototypes taken

1. **XMM copies.** `emit_copy_bytes` moves 16-byte blocks with one
   `movups` load/store through XMM15 (the only XMM the direct emitter never
   allocates). Deterministic bench: 12,807.9 -> 12,662.1 M (-1.14%).
2. **Destination forwarding.** When a vector binary is the whole RHS of an
   assignment to a local, the helper writes its result straight to the
   destination slot instead of a temporary that is copied afterwards. The
   hint is set only for a top-level `.Binary` RHS, only the outermost vector
   operation may consume it (operand evaluation clears it, so a nested op
   cannot write the destination while an enclosing expression still reads
   it), and the consumed flag is cleared for every statement. Deterministic
   bench: 12,662.1 -> 12,473.6 M (-1.49%); merged crypto suite 996.7 G and
   57/57.

   The crypto suite caught a real pitfall in the first version: the
   "consumed" flag was only reset when a hint was set, so a later statement
   could read a stale `true` and skip its store (`test_aead` failed). It also
   caught a nested-consumption case when the hint was set for any RHS, which
   is why the hint is now limited to a top-level binary.

3. **Destination forwarding for swizzles.** A top-level swizzle/shuffle RHS
   also writes its result to the destination, but only when the `pshufd`
   fast path handles it: that path reads the whole source before storing. The
   general lane-copy path keeps a temporary because it interleaves reads and
   writes - with the destination aliasing the source it would read lanes it
   had already overwritten (the crypto suite's AEAD test caught exactly that
   in the first version). Deterministic bench: 12,473.6 -> 12,450.0 M
   (-0.19%).

Designs (3) and (4) are the follow-up: the shadow cache needs complete
clobber tracking, and lowering SIMD locals in the SSA backend is the end
state. Scalar register allocation is untouched.
