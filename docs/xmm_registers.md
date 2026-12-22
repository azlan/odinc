# XMM registers in the direct emitter (survey + design)

Status: survey and smallest prototype. No allocator exists for XMM values in
the direct path; the SSA backend allocates XMM for scalar floats and, since
the Vec128 slice, 16-byte SIMD values (see the slice section at the end).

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
   `movups` load/store through XMM6 (the only XMM the direct emitter never
   allocates; XMM6 rather than XMM15 because XMM8-15 need a REX prefix on
   every instruction - see docs/binary_size.md M8.233). Deterministic bench:
   12,807.9 -> 12,662.1 M (-1.14%).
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

4. **Aliasing read-only aggregate parameters.** When an inlined callee only
   reads a by-value aggregate parameter, the spliced body uses the caller's
   value directly instead of a fresh local plus a copy. The parameter
   qualifies only when the argument is a plain local of the exact parameter
   type, no other argument mentions that local, and the callee can neither
   write the parameter nor observe its address: never an assignment target,
   never addressed or sliced, never a reference loop variable, and no call
   passes it to a `#by_ptr` parameter. Residual assumption (the same one any
   local inliner makes): the caller local is not otherwise reachable by the
   callee. Deterministic bench: 12,450.0 -> 12,428.5 M (-0.17%).

Designs (3) and (5) are the follow-up: the shadow cache needs complete
clobber tracking, and lowering SIMD locals in the SSA backend is the end
state. Scalar register allocation is untouched.

## What blocks SSA lowering of SIMD locals

Survey of the SSA path (`src/ir`):

- `lower.odin` rejects any procedure with a SIMD or matrix local or result up
  front ("simd/matrix local in '<proc>'"), before attempting anything else.
- The IR value model already has a memory-object class: `Val_Class` is
  `Int`, `Float`, `Pair_Int`, `Pair_Float` or `Mem`, and `value_class`
  classifies SIMD types as `Mem` (address of an in-memory object). Lowering and
  the allocator handle `Mem` values for aggregates today, so a SIMD value can
  ride the existing aggregate path.
- The real blockers are the SIMD-specific expression kinds: vector literals,
  element-wise binary ops, shifts, swizzles/shuffles, `simd.extract/replace`,
  reductions and permutes are either not lowered or fall to "unsupported
  expression". Each has to be lowered to MIR before the blanket rejection can
  go.
- For the performance end state the vector should not stay `Mem`: a new
  `Vec128` class (one XMM register) would let the existing XMM bank in
  `ssa_regalloc.odin` keep it in a register across the loop body, with the
  packed SSE encoders added in this workstream (`paddd`, `pxor`, `pslld`,
  `pshufd`, `movups`) as the machine side.
- The backend falls back per procedure, so coverage only moves when a
  procedure's *whole* body is covered.

Measured first step: removing the up-front rejection changes nothing - the
merged crypto program emits the same 1013 procedures and falls back on the
same 678 (identical `-show-timings` line). The remaining reasons are
specific: `Unaligned_Store` (49), `Shuffle` (23), aggregate literals (26),
`Make` (27), multi-return assignment (58), plus the SIMD intrinsic kinds. So
the `Vec128` class and the per-kind lowering have to land together (or a
procedure has to be chosen and its kinds covered as a set) before any
procedure flips; a partial class-only change would add risk to the SSA
backend without a measurable effect.

### The `_dq_round_simd128` slice (kind list and plan)

`_dq_round_simd128` (chacha simd128 double quarter round) is the chosen
target. Its first SSA failure is `aggregate binary operation
(__pkg13$u32x4)`; after that it uses, in order:

| kind | source shape |
| --- | --- |
| aggregate local init/copy | `v0, v1, v2, v3 := v0, v1, v2, v3` |
| vector add | `simd.add(v0, v1)` on `u32x4` |
| vector xor | `simd.bit_xor(v3, v0)` |
| vector shift | `simd.shl/shr(v, _ROT_16)` - count is a `u32x4` global |
| swizzle/shuffle | `simd.shuffle(v1, v1, 1, 2, 3, 0)` |
| multi-return | `return v0, v1, v2, v3` |

Planned implementation, in dependency order:

1. `src/ir/ir.odin`: `Val_Class.Vec128` (one XMM word); `value_class` maps
   16-byte SIMD to it. Update the class switches in `interp.odin`,
   `lower.odin` and `verify.odin` (Odin's exhaustive switches find them).
2. `src/ir/lower.odin`: local/init/store paths treat `Vec128` like a 1-word
   register class; lower vector `Add`/`Xor` to `Binary`; lower vector shifts
   to `Shl`/`Shr`; a new `Vec_Shuffle` instruction (imm8) for the swizzle.
3. `src/backend/x64/ssa_select.odin`: `Vec128` operands are XMM; `Load`,
   `Store`, `Mov` select `M_Load_Vec128`/`M_Store_Vec128`/`M_Mov_Vec128`;
   binary/shift/shuffle select new MIR ops carrying the packed opcode.
4. `src/backend/x64/ssa_encode.odin`: `movups` for the memory ops and the
   packed SSE encoders already added in this workstream (`paddd`, `pxor`,
   `pslld`/`psrld`, `pshufd`) for the arithmetic.
5. `src/backend/x64/ssa_regalloc.odin`: `ra_vreg_is_float` (the XMM bank)
   includes `Vec128`; one word; the spill slot must be 16 bytes, not 8.
6. `src/backend/x64/ssa_verify.odin`: bank and word checks accept `Vec128`
   in XMM.

Acceptance: `ssa emit: __pkg44$_dq_round_simd128$file0` appears in
`-show-timings`/debug output, the crypto program's SSA output still matches
the oracle for everything except the recorded `test_argon2id` miscompile
(not part of this slice), and the deterministic bench does not regress.

### Landed

The five steps above are implemented. The kind table is covered end to end
(the evidence, including what flipped and the instruction counts, is in
`docs/ssa_backend_status.md`, "Vec128 slice evidence"): the merged crypto
suite's SSA coverage moves 1013/678 -> 1036/655 emitted/fell back (the
AES-NI/SHA-NI vector helpers), and `_dq_round_simd128` itself is
SSA-emittable - it is `#force_inline` and inlined at every call site, so no
standalone `ssa emit:` line exists for it; `tests/e2e.sh`'s `vec128_ssa`
case replicates its kind set in callable procedures and asserts the
procedures are really SSA-emitted.

Lane shifts turned out to need more than one packed instruction: the SSE
packed shift takes its count from the *low 64 bits* of the count operand, so
a broadcast count vector is not a valid count. The encoder reduces the count
to one dword and uses the packed shift only when all lanes agree and are
< 32 (the direct emitter's fast-path condition), otherwise it shifts the
lanes one by one with the direct emitter's 64-bit semantics.

Follow-up kinds landed after the slice: general lane-granular shuffles
(multi-source and sub-dword, expanded through memory temps), scalar shift
counts (`simd.shl(v, n)`), float-lane add/sub/mul/div (`addps`/`addpd`/...),
lane extract/replace, and the compare/select/reduce family (`pcmpeq*`,
bitwise select, horizontal reductions). The merged crypto program gains
eight procedures from the general shuffle and the byte scan (1045 emitted /
646 fell back): the AES/SHA vector helpers plus `bytes.index_byte` and
`bytes.last_index_byte`; the other kinds are not used there. Vectors wider
than 16 bytes remain open: the reachable cases also need foreign VAES
intrinsics, which the SSA backend rejects regardless of width.
