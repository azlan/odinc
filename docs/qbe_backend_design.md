# M8 design: an SSA optimizing backend for odinc

Status: design/research. Not wired into the pipeline.
Scope: `src/ir/` (new), `src/backend/x64/` (new files), `src/driver/` (flag only).
Reference: AGENTS.md / PLAN.md "M8 - QBE-class optimizing codegen".

## 1. Goals, non-goals, constraints

### Goals

- Build our own fast, compact optimizing backend inspired by QBE, in Odin, with
  no external tools: a small typed SSA/CFG IR, instruction selection, linear-scan
  register allocation with spilling, ABI/call lowering, and a handful of cheap
  optimization passes.
- Reuse what already works: the hand-written x86-64 encoder
  (`src/backend/x64/encoder.odin`), the SysV ABI classification
  (`classify_arguments` in `module_emit.odin`), the ELF/linker layers, and the
  runtime helper conventions of the direct emitter.
- Keep the direct stack-machine emitter as the bootstrap and self-host fallback.
  The SSA backend must never be a prerequisite for compiling or self-hosting.

### Non-goals for M8.0-M8.5

- No GVN, LICM, loop unrolling, auto-vectorization, or machine-level scheduling in
  the minimal pipeline (a fixed, tiny pass list only; see §5).
- No SSA repair of arbitrary IR: the builder produces valid SSA by construction.
- No second target: x86-64 only. The IR is kept target-neutral in spirit, but
  nothing is abstracted for portability until ARM64 becomes real work.
- No optimizer framework / dynamic pass manager. A fixed pipeline function.

### Project constraints that shape the design

- No LLVM, no external assembler or C compiler at build or run time.
- Compile-and-link speed is the primary feature. The SSA path gets its own
  budget; the default path's budget must not move.
- Quality of generated code is secondary: the SSA backend exists to eventually
  generate better code, but it is gated on equivalence and benchmarks.
- Deterministic output (no map iteration in passes; stable tie-breaking).
- One check + one emission per procedure. IR passes are allowed, but bounded and
  linear-ish.

## 2. Where the backend sits

```
checked.Procedure                    (per proc, demand-driven, src/checked)
      |
      | lower                          src/ir/lower.odin
      v
Function IR (typed SSA, CFG)
      |
      | passes: ssa_construct, simplify{const_fold, copy_prop, block_cleanup, dce}
      v
Function IR (optimized)
      |
      | legalize + select               src/backend/x64/ssa_select.odin
      v
Machine IR (virtual registers, encoder-shaped ops)
      |
      | linear-scan regalloc + spills   src/backend/x64/ssa_regalloc.odin
      v
Machine IR (physical registers, spill code)
      |
      | peepholes, then encode         existing src/backend/x64/encoder.odin
      v
code bytes -> existing ELF object/linker path
```

Driver integration is one branch in `emit_and_link_impl` (`src/driver/driver.odin`):
`-backend:ssa` calls `x64.emit_module_ssa(...)`, default keeps
`x64.emit_module_cached(...)` untouched. The checked tree remains the last
frontend representation; the IR exists only for one procedure at a time and is
discarded after emission, exactly like today's emitter state.

## 3. IR design

### Principles

1. **Typed enough for Odin, small enough to walk fast.** Every value carries a
   `types.ID` (the shared type table is already the source of truth for size,
   alignment and layout). There is no parallel type system in the IR.
2. **Aggregates are memory.** Like QBE, aggregate values are represented by an
   address; loads/stores are scalar, bulk copies are `blit`-style. This matches
   the checked tree, where aggregates already flow as addresses.
3. **A value is 1, 2, or "address" machine words.** Odin's 16-byte values
   (`string`, `[]T`, `any`, `i128`, `u128`, `complex128`, 16-byte bit sets) are
   first-class two-word values; everything larger is memory. This keeps lowering
   1:1 with checked expressions instead of forcing a split pass later.
4. **No hidden control flow.** Bounds checks, divide checks, nil checks and
   overflow checks are explicit compare + conditional branch to a trap block,
   produced by lowering. Passes stay simple and analyzable.
5. **Phi instructions, QBE-style.** SSA construction is the classic
   mem2reg/sealed-block algorithm; phis are ordinary instructions at block start.
6. **Arena allocation, dense IDs, slices over maps.** Values are `u32` IDs into
   a per-function array; operands live in one flat per-function `operands`
   array and an instruction stores a `(start, length)` range.

### 3.1 Value classes

`types.ID` says what a value means; `Val_Class` says how it is represented in
machine words. It is computed once when a value is created.

```odin
Val_Class :: enum u8 {
	Invalid,
	Int,        // 1 GP word: integers, bool, pointers, enums, typeid, rawptr,
	            // procedure pointers, cstring, f16 bits, bit sets <= 8 bytes
	Float,      // 1 SSE word: f32, f64, complex64 (two packed f32)
	Pair_Int,   // 2 GP words: string, slice, any, i128/u128, 16-byte bit sets
	Pair_Float, // 2 SSE words: complex128
	Mem,        // pointer to an in-memory object: structs, arrays, unions,
	            // dynamic arrays, maps, matrices, quaternions, simd, soa
}
```

Classification (single helper, used by lowering, selection and regalloc) is
size/kind based, mirroring `types.is_aggregate`, `types.size_of`,
`types.abi_word_count`:

- `F32`, `F64` -> `Float`; `Complex64` (8 bytes, two f32) -> `Float`.
- `Complex128` -> `Pair_Float`.
- `String`, `Slice`, `Any`, `I128`, `U128` -> `Pair_Int`; any `Bit_Set` of 16
  bytes -> `Pair_Int`.
- Aggregate kinds (`Struct`, `Array`, `Union`, `Dynamic`, `Map` when > 8 bytes,
  `Simd`, `Matrix`, `Quaternion*`, `Soa*`) -> `Mem`.
- Everything else -> `Int` (including `Context`, `Typeid`, `Rawptr`, pointers,
  `F16` bits, `Bool`, enums, procedure values).

`Mem` values are addresses, so register allocation treats them as `Int` words;
the pointee type only matters to `Load`/`Store`/`Blit`/`Elem_Ptr`.

### 3.2 Instructions

Instruction set, grouped (each has operands and a result type; `T` is a
`types.ID`):

```
constants/SSA   Const_Int(u64)            -> T
                Const_Float(f64)          -> T
                Const_Str(bytes, len)     -> string   (rodata symbol)
                Global_Addr(global idx)   -> ptr
                Proc_Addr(proc idx)       -> proc
                Undef(T)
                Phi(T, [(pred block, value)])
                Copy(T, value)
                Select(T, cond, a, b)

integer         Add Sub Mul SDiv UDiv SRem URem And Or Xor Shl Shr Sar Neg Not  (T,T[,T])
float           FAdd FSub FMul FDiv FNeg                                      (T,T[,T])
compare         ICmp(pred, T, T)  -> bool
                FCmp(pred, T, T)  -> bool
conversion      Ext(T,T, signed) Trunc Bitcast
                SIToFP UIToFP FPToSI FPToUI FPExt FPTrunc

memory          Alloca(size, align) -> ptr
                Load(ptr, T)  -> T          (scalar/float/pair classes only)
                Store(ptr, T, value)
                Blit(dst, src, size)        (constant size)
                Mem_Zero(ptr, size)
                Elem_Ptr(base, index, stride, offset) -> ptr   (gep, combined)
                Field_Ptr(base, offset) -> ptr
pair            Make_Pair(lo, hi) -> Pair_T
                Pair_Lo(pair) -> T ; Pair_Hi(pair) -> T

call            Call(callee, args: []Value, ret_types: []types.ID) -> results

control         Br(target)
                Cond_Br(cond, then, else)
                Switch(tag, cases, default)
                Ret(values: []Value)
                Unreachable
```

Notes:

- `Elem_Ptr` fuses Odin's pointer arithmetic: `addr = base + index*stride +
  offset`. `Field_Ptr` is the constant-stride special case. Both are pure and
  feed the selector's addressing-mode folding.
- `Load`/`Store` are only for register-representable classes. Copying an
  aggregate is `Blit`; creating one is `Alloca` + stores.
- `Call` stays high-level (Odin argument order, hidden sret/out buffer already
  materialized by lowering as an explicit first argument, exactly like the
  direct emitter). ABI placement is the selector's job, using the shared
  classifier.
- Endian types carry their `types.ID`; the selector swaps at memory boundaries
  only, reusing the direct emitter's `emit_endian_mem_swap` semantics.
- There is no implicit trap. `SDiv` is only created after lowering inserted the
  zero-divisor check the direct emitter performs today.

### 3.3 Values, instructions, blocks, functions

```odin
Value_ID :: distinct u32
Block_ID :: distinct u32

Inst :: struct {
	kind:       Inst_Kind,
	type:       types.ID,   // result type, types.INVALID for void
	op:         u8,         // sub-opcode: Cmp_Pred, signed Ext flag, ...
	result:     Value_ID,   // INVALID_VALUE for void instructions
	args_start: u32,        // range into Function.operands
	args_len:   u16,
	preds_start: u32,       // Phi only: range into Function.phi_preds
	int_value:   u64,       // Const_Int
	float_value: f64,       // Const_Float
	size:        i64,       // Alloca size, Blit size, Mem_Zero size
	align:       i64,       // Alloca alignment
}

Value :: struct {
	inst:  u32,             // defining instruction index (max for params)
	type:  types.ID,
	class: Val_Class,
}

Block :: struct {
	insts: [dynamic]u32,    // instruction indices; terminator is last
	preds: [dynamic]Block_ID,
	succs: [dynamic]Block_ID,
}

Function :: struct {
	name:      string,
	params:    []Value_ID,
	blocks:    [dynamic]Block,
	insts:     [dynamic]Inst,
	values:    [dynamic]Value,
	operands:  [dynamic]Value_ID,   // flat operand pool
	phi_preds: [dynamic]Block_ID,   // flat phi incoming-block pool
	arena:     arena.Arena,        // owns per-function data that outlives the builder
}
```

Design choices and rationale:

- **Flat instruction array per function, blocks own index lists.** Instruction
  indices are stable, so uses are just `Value_ID`s; passes sweep the flat array
  and block lists. No pointer chasing through per-instruction allocation.
- **Values are instruction results.** `values[v].inst` is the definition;
  block parameters of the entry block are pre-defined values. No use lists are
  maintained incrementally: passes that need use counts (DCE, copy prop)
  recompute them in one linear sweep. Maintaining use-def lists in the builder
  costs time on every mutation and is rarely needed.
- **Phi at block top.** `Block.insts` starts with `Phi` instructions, then
  regular instructions, then exactly one terminator. `phi_preds[i]` matches
  `args[i]` with `block.preds` order enforced by the verifier.
- **Function lifetime = procedure emission.** The arena is destroyed after the
  proc is emitted, matching `checked.Procedure`'s lifetime.
- **Entry block has no predecessors**, per QBE's rule; loops that jump back to
  the source-level start get a fresh preheader.

### 3.4 Memory model

- Every checked local gets an `Alloca` in the entry block (size/alignment from
  the types table). `mem2reg` promotes allocas whose address never escapes;
  addressed locals (`&local`, `is_ref`, soa/for-ref) stay in memory.
- Aggregate temporaries (struct/array literals, multi-return buffers, sret
  slots, slice backing) are allocas too; the selector's frame layout merges
  them with spill slots.
- Globals are `Global_Addr` (RIP-relative symbol) + Load/Store, exactly like the
  direct emitter. Thread-local globals become a helper call in lowering, as
  today.
- Aliasing is not modeled: passes never move or eliminate memory operations
  across each other (only DCE removes stores that are provably overwritten in
  the same block to the same address - optional, not minimal).

### 3.5 Calls

`Call` is kept high-level until selection:

- `callee` is a value (direct `Proc_Addr`, foreign symbol, or indirect proc
  pointer).
- `args` are Odin-order values. Hidden result pointers are already explicit
  leading arguments (lowering allocates the sret/out-buffer alloca and passes
  its address), mirroring `emit_call`'s current contract.
- `ret_types` lists every result (for multi-returns; actual results are loaded
  from the out buffer by lowering, so `Call` itself may return no SSA values
  when the out-buffer strategy is used).
- Variadic foreign calls carry an `is_variadic` flag; the selector computes
  `AL`, promotes `f32` -> `f64`, and spills stack args, reusing the direct
  emitter's logic.
- Selection converts each call to: argument moves into ABI locations (fixed
  intervals), the `Call` pseudo-op, then result moves out.

### 3.6 Verifier

Debug-only (`ODIN_DEBUG` / `-debug-ir`), O(n):

- every value defined once, operands defined before use in a valid dominance
  order (checked with block RPO + a simple dominator tree or the "defined in a
  dominating block" test via idom);
- phi arity == predecessor count, one incoming value per pred;
- each block ends in exactly one terminator and has no instructions after it;
- operand types match the instruction signature (class-level check);
- no uses of values from non-dominating blocks.

The verifier is the unit-test oracle for the builder and every pass.

### 3.7 Textual dump

A QBE-like dump (`-emit-ir` to stderr or `<out>.ir`) is a first-class debugging
tool and the basis of golden tests:

```
function $add() {
@entry:
	%0 =l const 1
	%1 =l const 2
	%2 =l add %0, %1
	%s =w icmp gt %2, %1
	jnz %s, @then, @else
@then:
	ret %2
@else:
	%3 =l const 0
	ret %3
}
```

## 4. Lowering from the checked tree

### 4.1 Strategy

`lower_procedure(tt: ^types.Table, pd: ^checked.Procedure) -> Function` walks the
checked tree with a `Lower_Env`:

- `local_addr: []Value_ID` - lazily created alloca per checked local
  (`checked.Procedure.locals`), plus `local_ssa: []Value_ID` for direct
  assignments that mem2reg will promote anyway.
- `block: Block_ID` - current insertion point.
- `defers: [dynamic]Defer_Entry` - checked defer statements with their scope
  marks, exactly like `Proc_Builder.defers`.
- `loops: [dynamic]Loop_Target` - break/continue targets with defer marks
  (mirrors `Loop_Target`).
- result handling: named result locals, return slots, sret/out pointers.

The direct emitter is the executable specification: lowering reproduces its
observable sequences (normalization, endian swaps, bounds checks, diagnostics)
wherever behavior is visible. Differential testing (§8.3) is the oracle.

**Proc-level fallback during bring-up.** If lowering meets a checked kind the
SSA path does not implement yet, the procedure is marked `use_direct` and emitted
by the existing emitter; the module already supports per-proc offsets, so one
binary can mix SSA and direct procs. This keeps `-backend:ssa` usable from the
first milestone and guarantees correctness while coverage grows. The fallback
list is printed with `-show-timings`/`-emit-ir-stats`, and the final gate
requires it to be empty on the e2e corpus (and reported, not silent, on stdlib).

### 4.2 Expressions

| checked.Expr kind | IR |
|---|---|
| `Int_Literal`, `Float_Literal`, `Bool_Literal`, `Nil_Literal` | `Const_Int` / `Const_Float` (normalized per type exactly as `emit_expr`) |
| `String_Literal` | `Const_Str` -> `Pair_Int` (rodata symbol + length) |
| `Local` | `Load` from alloca (mem2reg makes it an SSA value) |
| `Global` | `Global_Addr` + `Load` |
| `Address_Of` | `lower_addr(lvalue)` |
| `Deref` | `Load(lower_expr(ptr))` |
| `Field` | `Field_Ptr` + `Load` (or `Pair_Lo/Hi` for pair fields) |
| `Index` | bounds check (explicit blocks) + `Elem_Ptr` + `Load` |
| `Slice_Expr` | bounds check + `Make_Pair(Elem_Ptr(base, lo, stride), Sub(hi, lo))` |
| `Len` | `Pair_Hi` for string/slice; constant for arrays |
| `Cap` | pair cap field (slice has cap only in some reps; mirror emitter) |
| `Unary` | `Neg`/`Not`/`Complement`; `Abs`, `Sqrt`, `Count_*`, `Byte_Swap` -> helper call or legalized ops |
| `Binary` | arithmetic/bitwise IR ops; `LAnd`/`LOr` -> short-circuit blocks; string `Eq/Ne` and aggregate equality -> helper calls (same helpers the direct backend uses); string ordering -> helper |
| `Call` | `Call`, then ABI result extraction |
| `Conversion` | `Ext`/`Trunc`/`Bitcast`/`SIToFP`/...; aggregate conversions -> alloca + blit |
| `Struct_Literal`, `Array_Literal`, `Set_Literal` | alloca + per-field store/blit with the emitter's zero-fill semantics |
| `Assert`, `Panic` | `Cond_Br` to a fail block that writes the same message and exits (shared helper) |
| `Ternary` | blocks + phi (or `Select` when both arms are pure and cheap) |
| `Or_Return`, `Or_Else`, `Or_Break`, `Or_Continue` | evaluate once, test error per semantics (bool inverted, nil/zero), branch; error edge runs defers then returns/breaks |
| `Type_Assert`, `Type_Of`, `Type_Info_Of` | type-table runtime data + helper calls (staged) |
| `Make`, `New_Alloc`, `Free`, `Append`, `Pop`, `Clear`, `Reserve_Soa` | runtime helper calls (same helpers) |
| `Mem_Copy`, `Mem_Zero`, `Mem_Move`, `Mem_Compare` | `Blit`/`Mem_Zero`/helper |
| `Multi_Result` | read field from the cached out buffer (the checked tree already caches one buffer per call) |
| `Frame_Temp` | `Alloca` |
| `Spread`, `Variadic_Pack` | argument-list manipulation in lowering (no IR op) |
| `Proc_Value` | `Proc_Addr` or loaded proc pointer |
| `Raw_Data`, `Unaligned_Store`, `Atomic`, `Syscall` | helper call / specialized MIR op (staged) |
| `Simd_*`, `Swizzle`, `Shuffle`, `Map_*`, `Soa_*` | staged: memory-based lowering or helper; fallback proc until implemented |

### 4.3 Statements

| checked.Stmt kind | IR |
|---|---|
| `Init_Local`, `Init_Locals` | `Alloca` (entry) + `Store`; later mem2reg |
| `Assign` | `lower_addr(lhs)` + `Store`; compound ops load-op-store with the address evaluated once |
| `Multi_Assign` | evaluate the call or RHS list once, store each result to its target (out buffer for calls) |
| `Return` | cleanup chain for defers, then `Ret` |
| `Expr` | lower and discard |
| `If` | `Cond_Br`, then/else blocks, join block; init stmt in its own block |
| `For` | header/body/latch/exit blocks; `break`/`continue` targets carry defer marks |
| `Switch` | tag evaluated once; case chain of `ICmp`+`Cond_Br` (jump table later); fallthrough edges honor defers |
| `Block` | scope push/pop, defers on fallthrough |
| `Break`, `Continue` | cleanup chain then `Br` to loop target |
| `Defer` | pushed on the defer stack; emitted on every scope exit edge (§4.5) |
| `For_String` | decode loop (UTF-8/UTF-16 sequences matching `emit_expr`'s `For_String`) |
| `For_Map` | staged: helper iteration or fallback |
| `Soa_Merge` | staged: fallback |

### 4.4 Aggregates, ABI and copies

- Aggregate assignment/initialization is `Blit(dst, src, size)` with the same
  forward-copy semantics as `emit_copy_bytes` (overlap behavior identical).
- Aggregate parameters/returns are addresses in the ABI; the IR passes the
  address and the selector places it in registers/stack per the shared
  classifier.
- Small aggregates (<= 16 bytes) that the ABI passes in registers are kept as
  `Mem` values in the IR; selection loads the eightbytes at the call boundary.
  This is deliberately dumb and correct first; later a promotion pass can turn
  them into Pairs.
- Pair values (`string`, slice, `any`) participate in phi/copy like scalars.

### 4.5 Defer and or-return control flow

The direct emitter keeps a defer stack and emits cleanup at every scope exit.
The IR does the same, but shares cleanup:

- Each defer mark (scope depth) gets a **cleanup chain**: a sequence of blocks
  executing the deferred statements in LIFO order, then jumping to a target.
  Targets are parameterized by kind (`return`, `break <label>`, `continue
  <label>`, fallthrough). Chains are cached per (mark, target kind) so an early
  return inside a loop never duplicates the cleanup body per edge.
- A `Return` lowers to: evaluate/record result values, `Br` to the return
  cleanup chain, whose last block does `Ret`.
- `or_return` lowers to: call once, test the error component, `Cond_Br` to the
  continue block or to the return chain (named results already stored).
- `defer` inside `if` scopes are handled by the same scope marks: a defer runs
  at if-block exit, not proc exit (the direct emitter has a proc-scope defer
  trick for the statement-level `#no_bounds_check`; lowering just follows the
  scope stack).

### 4.6 Traps, checks and helpers

- Bounds failure, assert failure, panic: same stderr text and exit code as the
  direct emitter, via the same emitted helper procedures, so equivalence is by
  construction.
- Divide/remainder: zero-divisor check block before `SDiv/UDiv/SRem/URem`
  (Odin's min-int / -1 overflow behavior must match the direct emitter).
- Overflow ops (`Overflow_Op`): compare-based expansion matching the emitter.
- Deep equality/hash, 128-bit mul/div, f16 conversions: call the same helper
  procs the direct backend generates (`equal_offsets`, `hasher_offsets`, ...).
  The IR's `Call` can target these helper symbols directly.

### 4.7 Legalization of exotic types

A small `legalize` step (IR -> IR) expands what the selector cannot encode:

- `f16`: kept as `i16` bits (`Int` class); arithmetic expands to the same bit
  algorithms the emitter inlines, or a helper call. Comparisons via int ops.
- `i128/u128`: `Pair_Int`; add/sub/bitwise expand to two-word sequences;
  mul/div call helpers.
- `complex64/128`: `Float`/`Pair_Float`; arithmetic expands per component.
- SIMD/matrix/quaternion: `Mem` initially; loads/stores are memory ops;
  arithmetic is legalized to helper calls until vector ops land.
- Endian: selection inserts swaps at memory boundaries only (same as direct).

## 5. Passes

Fixed pipeline, no pass manager:

```
build -> ssa_construct -> simplify* (const_fold, copy_prop, block_cleanup, dce)
      -> legalize -> select
```

`simplify` repeats at most 3 times or until nothing changed (folding exposes
copies, copies expose dead blocks). Every pass is a linear sweep over the flat
instruction array plus block lists.

### 5.1 SSA construction (mem2reg)

- Promote allocas that are only loaded/stored (no escaping address) using the
  sealed-block algorithm (Braun, Buchwald, Hack, Leissa, Mallon, Zwinkau,
  "Simple and Efficient Construction of Static Single Assignment Form", 2013).
- Per block: local value numbering for memory cells; on unsealed predecessors,
  insert a phi and fill it when the block is sealed. No dominance-frontier
  precomputation.
- Addressed allocas stay in memory (loads/stores survive; later passes leave
  them alone).
- Cost target: <= 15% of IR build time. Expected near-linear.

### 5.2 Constant folding and propagation

- Worklist over instructions: fold arithmetic/bitwise/comparisons/conversions
  with constant operands; propagate constants through phi when all incoming
  values are the same constant; fold `Cond_Br` on a constant condition by
  marking one edge removable.
- No SCCP (too expensive); this simple version catches the majority.
- Cost target: <= 10% of IR build time.

### 5.3 Copy propagation

- Union-find over `Copy` and trivial `Phi` (single distinct incoming value or
  one incoming). Rewrite operands, keep canonical representatives.
- Cost target: <= 5%.

### 5.4 Dead code elimination

- Mark from side-effecting roots (`Store`, `Blit`, `Mem_Zero`, non-pure `Call`,
  terminators), walk operands and phi incoming values backwards, sweep
  unmarked pure instructions. Remove unreachable blocks first.
- Cost target: <= 10%.

### 5.5 Block cleanup

- Remove unreachable blocks (after constant-branch folding).
- Merge a block into its unique predecessor when the predecessor has one
  successor (and the block is not the entry): splice instructions, rewrite phi
  uses.
- Simplify `Cond_Br` with identical targets to `Br`; remove empty blocks with
  a single `Br` by retargeting preds (and fixing phi preds).
- Remove trivial phis (one incoming, or all incoming equal).
- Cost target: <= 10%.

### 5.6 Deliberately excluded (for now)

Local CSE, GVN, LICM, loop rotation, if-conversion, tail-call marking, and
memory optimizations. They can be added later behind measurements, never as
prerequisites.

### 5.7 Cost targets and measurement

Per-procedure ratios against the direct emitter on the same proc (measured,
not guessed):

| Stage | Target |
|---|---|
| IR build | <= 1.2x direct emit |
| ssa_construct | <= 0.15x build |
| simplify (all passes, <= 3 rounds) | <= 0.5x build |
| regalloc | <= 0.5x build |
| select + encode | <= 1.0x direct emit |
| **total SSA path** | <= 2.5x direct (aspirational <= 1.5x) |

A **per-proc guard** enforces the ceiling in production. The guard must be
deterministic (never wall-time based, or binaries would differ run to run): if
the function's IR instruction count exceeds a fixed multiple of its checked node
count, or the pass pipeline hits its iteration cap with change still pending, or
lowering reports an unsupported construct, the proc is discarded and re-emitted
directly. This bounds compile-time blowups structurally while keeping output
deterministic. Wall time is used for budgets and gating, not for fallback
decisions.

Default-path budgets (hello < 100 ms cold, bst check < 150 ms gate,
incremental hello < 15 ms) remain untouched and are enforced by the existing
tests; `-backend:ssa` gets separate recorded baselines.

## 6. Register allocation

### 6.1 Machine IR

A thin virtual-register layer over the encoder:

```odin
VReg :: distinct u32
M_Operand :: union { Phys_Reg, VReg, Stack_Slot, Imm, Block_Label }
M_Instr :: struct {
	op:   M_Op,      // Mov, Add, Sub, IMul, Idiv, And, Or, Xor, Shl, Sar, Cmp,
	                 // Setcc, Movsx, Movzx, Lea, Load, Store, Xmm_*, Call, Ret,
	                 // Jmp, Jcc, Phi_Copy, Stack_Alloc, Spill, Reload
	dst, src1, src2: M_Operand,
	imm:  i64,
	label: u32,
	// call metadata: arg locations, clobber mask, variadic flag
	extra: u32,      // index into a side table for calls/switches
}
```

Selection produces `M_Instr`s with virtual registers; regalloc rewrites them
to physical registers and adds spill/reload instructions; a final `resolve`
walks the list and calls the existing encoder functions
(`mov_r64_r64`, `add_r64_imm32`, `movss_xmm_xmm`, ...). The encoder is not
modified.

### 6.2 Liveness and intervals

- Block-level live-in/live-out with a backward dataflow over reverse postorder.
- Linear instruction numbering in RPO; live intervals `[start, end)` per value,
  extended to the end of the loop body when a value is live across a back edge.
- Pair values get a single interval with `size = 2`.

### 6.3 Linear scan

Wimmer-style linear scan with use positions and spill weights:

- Sort intervals by start; maintain an active list sorted by end.
- Expire intervals ending before the current position; free their registers.
- Assign a free register of the right bank; if none, split at the current
  position (second chance) or spill the interval with the lowest weight.
- Spill weight = sum over uses of `10^loop_depth / interval_length`;
  callee-saved registers get a bonus for intervals crossing calls (saving one
  prologue/epilogue pair is cheaper than spilling around every call).
- Registers: GP = rax, rcx, rdx, rsi, rdi, r8-r11 (caller-saved) and rbx,
  r12-r15 (callee-saved); rsp/rbp reserved. SSE = xmm0-xmm15 (all caller-saved
  under SysV).
- Fixed intervals (pre-colored): call argument/return registers, rax/rdx for
  div, rcx for shifts, rax for setcc results. They are placed first; ordinary
  intervals avoid them at the overlapping positions.
- Pair values need two free registers in the same bank, allocated together.

### 6.4 Call-clobbered handling

Each call is a clobber point for caller-saved registers. Values live across a
call either get a callee-saved register or a spill slot. This falls out of the
fixed-interval model: argument/return registers are fixed intervals at the call
position, and the clobber mask forbids caller-saved assignment to intervals
overlapping the call. Callee-saved registers used by the function are saved in
the prologue and restored in the epilogue.

### 6.5 Spilling and stack slots

- One spill slot per spilled interval; slots are reused when intervals do not
  overlap (sort by start, free list per size class: 8/16 bytes, alignment from
  the type).
- Insert `Reload` before each use, `Spill` after the def; rematerialize
  constants and `Global_Addr` instead of reloading.
- Final frame layout: callee-saved saves, spill slots, alloca slots, outgoing
  call area (max over calls), 16-byte alignment padding. Frame size is patched
  after the body, exactly like the direct emitter.

### 6.6 Parallel moves

Phi elimination and call ABI moves produce parallel copies; resolve with the
standard algorithm (dependency graph, break cycles with a scratch register,
topological emission). Moves are coalesced afterwards.

### 6.7 Post-allocation peepholes

- Remove self-moves and redundant moves (coalescing already did most).
- Fold a reload into the following use's memory operand when the encoder
  supports the addressing form.
- Fuse `Cmp` + `Jcc`.
- Eliminate redundant sign/zero extensions left by ABI moves.

## 7. Instruction selection

### 7.1 Encoder reuse

`src/backend/x64/encoder.odin` is the assembler and stays the single source of
encoding truth (byte-exact unit tests). Selection emits encoder-level ops
through MIR; `resolve` calls the encoder after regalloc. Shared pure helpers
(`classify_arguments`, endian swaps, type size/align, helper-call emission)
remain in package `x64` so both backends call them without an import cycle.
No encoder changes are needed initially; memory-operand forms are added only
when a pattern requires them.

### 7.2 Patterns

A table keyed by IR kind + value class + operand shape:

- `Add` -> `lea` for address math or `add`; `Mul` by constant -> `shl`/`lea`
  only when it matches the direct emitter's observable results.
- `Load(Elem_Ptr(base, idx, stride, off))` -> `[base + idx*scale + off]` when
  stride is 1/2/4/8 and idx is a register; otherwise materialize the address
  with `lea`.
- `ICmp + Cond_Br` -> `cmp + jcc` (fused).
- `Phi` -> copies on incoming edges (before regalloc: parallel copy pseudo-op).
- `Select` -> `cmov` for integer, branch+phi for float/aggregates.
- Conversions -> the same `movsx`/`movzx`/`cvtsi2sd`/`cvttsd2si` sequences the
  direct emitter uses.
- Calls -> ABI argument moves, `Call`, result moves (§3.5).
- 128-bit and f16 ops -> legalized in §4.7, so selection only sees supported ops.

### 7.3 Legalization boundary

`legalize` (IR -> IR) expands what the selector cannot encode: f16 arithmetic,
128-bit mul/div, complex arithmetic, aggregate equality helpers, SIMD helper
calls. Selection assumes only legal ops remain; anything unexpected is a
compiler bug diagnosed with the textual dump.

## 8. Integration and gating

### 8.1 Flag

- `odinc build ... -backend:ssa` (default `-backend:direct`). The e2e runner
  sets it through an env var (`ODINC_BACKEND=ssa`) for suite runs.
- `-emit-ir` (diagnostic) dumps the textual IR per procedure.
- No default behavior changes; `-backend:direct` is the existing code path.

### 8.2 Cache

The emit cache context key already hashes flags; the backend mode must be added
to the context key so cached procedure bytes from one backend are never replayed
into the other. Incremental daemon state is per backend mode.

### 8.3 Equivalence gate

- E2E suite run twice (direct and `ODINC_BACKEND=ssa`), comparing exit status,
  stdout and stderr per test; accept/reject tests must agree.
- Full official stdlib differential suite with the flag.
- Self-host: build `odinc` with the SSA backend; the SSA-built compiler must
  pass the suite, then build itself again: stage2 (built by stage1) and stage3
  (built by stage2) must be byte-identical if the SSA backend is deterministic,
  and stage2 must pass the suite.
- IR golden tests for lowering on minimized programs, plus verifier checks after
  each pass in debug builds.
- A tiny IR interpreter (walk the SSA form, execute with u64/f64 registers and a
  byte-addressed memory) for M8.1-M8.2: lowering can be validated against the
  checked tree *before* any codegen exists, and later it cross-checks selection
  on minimized cases. Interpreted results must match the direct emitter's
  observable behavior.

### 8.4 Benchmark gate

Recorded baselines: hello compile+link, bst check, medium incremental rebuild,
full self-build. The SSA path is gated on its own budgets (§5.7) and on the
default path never regressing. A PR that slows the default path fails.

### 8.5 Default-on criteria

Only when all hold:

1. Full equivalence and self-host green with the flag.
2. SSA path within the compile-speed budget (<= 1.2x direct on the corpus, target).
3. Generated code measurably better on runtime benchmarks (e.g. >= 10% on agreed
   workloads) or the maintainers decide the SSA path is simpler to extend.

Otherwise the SSA backend stays opt-in and the direct emitter remains the
default, per the project's "quality secondary, speed primary" policy.

## 9. Milestones and effort

| Milestone | Content | Estimate |
|---|---|---|
| M8.0 | Design doc, `src/ir` skeleton (structures, builder, verifier stubs) + unit tests | 2-3 days |
| M8.1 | Lowering for scalars/ints/floats, locals, if/for, dump; golden IR tests; no codegen | 1-2 weeks |
| M8.2 | MIR + selection + naive all-spilled allocation; hello/fib run; scalar differential | 2-3 weeks |
| M8.3 | Linear scan + spilling + ABI calls; strings/slices/structs/arrays/proc values; full e2e corpus with flag | 3-5 weeks |
| M8.4 | SSA construction + passes; benchmarks; per-proc guard | 1-2 weeks |
| M8.5 | Full stdlib differential, self-host with flag, tuning, peepholes | 3-6 weeks |
| M8.6 | Default-on review (gated, likely stays opt-in) | 1 week |

Total: roughly 3-5 months full-time for one experienced developer, with high
variance in M8.3/M8.5 (same order as the PLAN's effort table). The most
uncertain work is ABI/aggregate correctness and defer/return cleanup lowering,
not the IR itself.

## 10. Risks and mitigations

| Risk | Mitigation |
|---|---|
| Lowering diverges from the direct emitter's observable behavior | Differential suite as oracle; minimize fallback only after green; shared helper procs for traps/equality |
| Register allocation bugs (silent miscompiles) | Verifier after regalloc (no two live values share a register), stress corpus, differential runs, debug assertions |
| Compile-time blowup | Per-proc time guard with direct fallback; budgets; no superlinear passes |
| Scope creep into a full optimizer | Fixed pass list; M8 must not block stdlib parity or self-hosting |
| Encoder coupling | MIR layer isolates IR from encoder details; encoder unchanged |
| Mixing backends in one module | Per-proc fallback is explicit, reported, and tested for equivalence |

## 11. What we borrow from QBE (and what we do not)

Borrow: the minimal-typed IL philosophy, phi-based SSA, aggregates as memory
pointers, `blit`, calls carrying ABI types, no requirement that input be SSA,
and a textual dump as a first-class tool.

Do not borrow: QBE's 4-base-type system (we have the full `types.ID` table),
its non-SSA input tolerance (we construct SSA ourselves), and its environment
parameter (no closures in the initial design).
