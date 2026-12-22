# Optional LLVM backend: lowering `src/ir` to LLVM IR

Status: L0 implemented (`src/backend/llvm`, `-emit-llvm` / `-backend:llvm`):
the scalar subset lowers to textual LLVM IR, verified and differentially
tested against the direct emitter at `-O0`/`-O2`. L1+ is still design.
Scope: a new `src/backend/llvm/` package, one flag in `cmd/odinc` / `src/driver/`,
and a small export change in `src/backend/x64/` (ABI classifier). The direct
emitter and the SSA backend remain the shipping paths.

Reference: AGENTS.md non-negotiables ("No LLVM in the default pipeline") and the
backend policy; `docs/qbe_backend_design.md` (IR and SSA backend design);
`docs/ssa_backend_status.md` (what the IR covers today).

## 1. Goals, non-goals, invariants

### Goals

- A third, **opt-in** code generator that lowers the typed SSA IR (`src/ir`) to
  LLVM IR text and compiles it with an external `clang`/`llc` **only when the user
  explicitly asks for it** (`-backend:llvm`).
- Use LLVM as a reference-quality backend to (a) measure how far our own SSA
  output is from a mature optimizer on the same IR, (b) shake out IR/ABI
  semantic bugs by executing the same IR through an independent codegen, and
  (c) give users an escape hatch when runtime performance matters more than
  compile speed.
- Reuse everything the IR already provides: demand-driven lowering, the fixed
  pass pipeline, the verifier, the textual dump, the interpreter (as a
  differential oracle), and the shared ABI classifier.

### Non-goals

- LLVM as a build or run dependency of `odinc`: never in `build.sh`, never in
  self-hosting, never in `tests/run.sh`, never in the default pipeline.
- Lowering from the x64 machine IR (`src/backend/x64/ssa_mir.odin`). Per the
  project policy the LLVM path lowers from `src/ir` only.
- Using LLVM's own SysV classification for Odin-internal calls (see §6).
- Replacing or retiring the direct emitter or the SSA backend.
- Precompiled runtime bitcode (see §8).
- Bitcode output, JIT, or debug info in the first milestones (text IR only).

### Invariants the implementation must preserve

- `PATH=/nonexistent ./bin/odinc build hello.odin` keeps succeeding: the LLVM
  code path may only execute an external tool after `-backend:llvm` is parsed.
- The direct emitter stays the reference: the LLVM path must match its
  observable behavior (exit code, stdout, stderr) on the shared corpus.
- The LLVM toolchain is located by PATH at use time and reported clearly when
  missing; nothing is vendored or linked.
- IR text output is deterministic (no map iteration, stable value/block names).
- Any ABI change is made in `classify_arguments` and the direct emitter first;
  LLVM never drives an ABI change.

## 2. Where the backend sits

```
checked.Procedure                       (per proc, demand-driven, src/checked)
      |
      | lower_module_proc                src/ir/lower.odin
      v
Function IR (typed SSA, CFG, Val_Class)
      |
      | run_passes: mem2reg, const_fold, copy_prop, gvn, store_forward,
      |             block_cleanup, dce          src/ir/passes.odin
      v
Function IR (optimized)
      |
      | emit_function                    src/backend/llvm/emit.odin   (new)
      v
LLVM IR text (.ll)                       one module for the whole program
      |
      | external: clang / llc / opt      only with -backend:llvm
      v
ELF object / executable
```

Two properties are worth stating up front:

1. **The IR is the contract.** The LLVM backend is just another consumer of
   `ir.Function`, next to the SSA selector and the interpreter. Any construct
   missing from the IR is missing for all three; adding it once in lowering
   benefits all of them.
2. **The backend owns text generation, not optimization.** We emit valid,
   conservatively-annotated LLVM IR and let LLVM's passes do the optimizing.
   We do not duplicate our own GVN/DCE after mapping; running the IR pipeline
   first is enough to keep the module small.

## 3. Entry point: lower from `src/ir`, not `src/checked`

### What the IR is today

`src/ir/ir.odin` defines a per-function typed SSA form over `types.ID`:
values carry a `Val_Class` (`Int`, `Float`, `Pair_Int`, `Pair_Float`, `Mem`),
blocks own instruction lists, phis sit at block starts, and the instruction set
already covers constants, integer/float arithmetic, comparisons, conversions,
`Alloca`/`Load`/`Store`/`Blit`/`Mem_Zero`/`Elem_Ptr`/`Field_Ptr`, pair
construction/extraction, `Call`, and all terminators including `Trap`.

`src/ir/lower.odin` lowers a checked procedure lazily, one at a time, with a
clean per-procedure failure reason when it meets an unsupported construct. That
fallback is what makes the SSA backend usable today: a procedure is either
emitted by the new backend or by the direct emitter, and the split is reported,
never silent.

### Comparison

| | Lower from `src/checked` | Lower from `src/ir` |
|---|---|---|
| Input nature | Tree, not SSA; locals are explicit | Typed SSA with phis |
| Mapping to LLVM | Must invent SSA (or rely on LLVM mem2reg over alloca-heavy code) | Nearly 1:1 (`Phi` -> `phi`, `Br`/`Cond_Br` -> `br`, `Load`/`Store` -> `load`/`store`) |
| Reuses existing lowering | No: a second full lowerer | Yes: `lower.odin` |
| Reuses passes/verifier/interpreter | No | Yes |
| Coverage today | Every checked node (but no IR semantics encoded) | Subset with explicit fallback |
| Differential oracle | Direct emitter only | Direct emitter **and** IR interpreter **and** SSA backend on the same IR |
| ABI classification | Already available at checked level | Available through the checked procedure the IR came from |
| Policy fit | Violates "lower from src/ir" | Exactly the stated entry point |
| Maintenance | Two lowerings to keep in sync (direct + LLVM); SSA has a third | Two lowerings total (direct + IR); SSA and LLVM share the IR |

### Decision

**Lower from `src/ir`.** The checked-tree route is tempting because it can see
every construct immediately, but it duplicates the single largest piece of work
already invested in the SSA backend (M8.1-M8.11: bounds checks, pairs,
multi-return buffers, ABI words, switches, and the rest), and it forks the
behavioral oracle. Lowering from the IR means every improvement to coverage is
shared, and a bug in the LLVM path can be triaged as "IR is wrong" (the
interpreter and SSA backend disagree too) or "LLVM mapping is wrong" (only LLVM
disagrees), which is exactly the kind of isolation an optional research backend
needs.

The IR's machine-word view (`Val_Class`) is used as a *hint*, not as the LLVM
type system: the LLVM backend derives a richer representation from `types.ID`
(§4) so that `i128`, `string`, `slice` and `any` become native LLVM types
instead of two anonymous words. This keeps the IR target-neutral while not
pessimizing LLVM.

Consequence to accept: the LLVM backend inherits the IR's current coverage
limits. That is the same trade the SSA backend already made, and the per-proc
fallback policy keeps mixed programs correct while coverage grows.

## 4. Value and type mapping

### 4.1 Representation is per `types.ID`, not per `Val_Class`

`Val_Class` exists so the register allocator knows how many machine words a
value needs. LLVM has real types for those words, so the backend defines:

```odin
// A value representation: the LLVM type a value of a given types.ID has.
llvm_type_of(tt: ^types.Table, id: types.ID) -> string
```

and only falls back to `Val_Class` for kinds without a native representation.

### 4.2 `types.Kind` -> LLVM type (value representation)

| `types.Kind` | `Val_Class` | LLVM type | Notes |
|---|---|---|---|
| `Invalid`, `Void` | `Invalid` | `void` | only as a result type |
| `Int` | `Int` | `i64` | Odin `int` is 64-bit here |
| `Bool` | `Int` | `i1` values, `i8` memory/ABI | `br`/`select` consume `i1`; `zext`/`trunc` at boundaries |
| `U8`, `I8` | `Int` | `i8` | |
| `U16`, `I16`, `F16` | `Int` | `i16` | `f16` stays integer bits in the IR |
| `U32`, `I32` | `Int` | `i32` | |
| `U64`, `I64`, `Typeid` | `Int` | `i64` | |
| `F32` | `Float` | `float` | |
| `F64` | `Float` | `double` | |
| `CString`, `Pointer`, `Multi_Pointer`, `Rawptr`, `Procedure` | `Int` | `ptr` | opaque pointers (LLVM >= 15) |
| `I128`, `U128` | `Pair_Int` | `i128` | native; pair ops legalized (§5) |
| `String`, `Slice` | `Pair_Int` | `{ ptr, i64 }` | data, len |
| `Any` | `Pair_Int` | `{ ptr, i64 }` | data, typeid |
| `Bit_Set` | `Int`/`Pair_Int` | `iN` (N = 8*size, <= 128) | |
| `Complex64` | `Float` | `{ float, float }` | one SSE eightbyte in the ABI |
| `Complex128` | `Pair_Float` | `{ double, double }` | two SSE eightbytes |
| `Array`, `Struct`, `Union` | `Mem` | `[size x i8]` in v1 | exact storage; byte GEP |
| `Dynamic`, `Map`, `Matrix`, `Quaternion*`, `Soa`, `Soa_Pointer` | `Mem` | `[size x i8]` | storage only until structured |
| `Context` | `Mem` | `[size x i8]` in memory, `ptr` at the ABI | the implicit context argument is a pointer |
| `Simd` | `Mem` | `[size x i8]` in v1; `<N x T>` later | |

`Mem` values are addresses in the IR, so they map to `ptr`. Aggregates are
opaque storage in v1 (`[size x i8]`): every field/index access is already a
byte-offset `Field_Ptr`/`Elem_Ptr`, so layout fidelity is automatic and LLVM's
own struct layout can never disagree with `types`. Structured LLVM types (with
explicit padding) are a later refinement for SROA-quality output, not a
correctness requirement.

Alignment always comes from `types.align_of`; loads/stores carry it
explicitly, and unaligned accesses use `align 1`.

### 4.3 Pair representations and their operations

`Make_Pair`, `Pair_Lo` and `Pair_Hi` are type-directed:

| Pair type | LLVM rep | `Make_Pair(lo, hi)` | `Pair_Lo` | `Pair_Hi` |
|---|---|---|---|---|
| `String`, `Slice`, `Any` | `{ ptr, i64 }` | `insertvalue` twice | `extractvalue 0` | `extractvalue 1` |
| `I128`, `U128`, 16-byte bitset | `i128` | `or (shl (zext hi, 64), zext lo)` | `trunc` | `trunc (lshr 64)` |
| `Complex128` | `{ double, double }` | `insertvalue` twice | `extractvalue 0` | `extractvalue 1` |

If a case gets hairy the fallback is the uniform `{ i64, i64 }` /
`{ double, double }` pair, which is representation-faithful and always correct;
the native forms are an optimization we can adopt incrementally.

## 5. Instruction mapping

`T` below is `llvm_type_of` of the instruction's result type; `op(T, x)` means
the operand is converted to `T` first if the IR left a different but
compatible width (the IR does this for shift counts, for example).

### 5.1 Constants and SSA bookkeeping

| IR | LLVM |
|---|---|
| `Const_Int(v)` | integer constant truncated to the type's width (`i8 -1`, `i64 42`); pointer-typed: `null` when 0, else `inttoptr` |
| `Const_Float(v)` | `float`/`double` constant, printed in exact hex form (f32 rounded first, as lowering does) |
| `Const_Str(bytes)` | private global `@.str.<n> = constant [N+1 x i8]` plus the pair/pointer constant |
| `Global_Addr(idx)` | `@<global symbol>` |
| `Proc_Addr(idx)` | `@<proc symbol>` (function pointer, opaque `ptr`) |
| `Undef` | `undef` (not `poison`; see §5.6) |
| `Phi` | `phi T [ %v, %pred ], ...` in predecessor order |
| `Copy` | no instruction: the emitter's value map aliases the source |
| `Select` | `select i1 %c, T %a, T %b` |

### 5.2 Integer, bit and float arithmetic

| IR | LLVM |
|---|---|
| `Add`, `Sub`, `Mul` | `add`, `sub`, `mul` - **never** `nsw`/`nuw` (Odin arithmetic wraps) |
| `SDiv`, `UDiv`, `SRem`, `URem` | guards (§5.6) then `sdiv`, `udiv`, `srem`, `urem` |
| `And`, `Or`, `Xor` | `and`, `or`, `xor` |
| `Shl`, `Shr`, `Sar` | `and` the count with `bitwidth-1`, then `shl`, `lshr`, `ashr` (x86 masks counts; LLVM poisons) |
| `Neg` | `sub T 0, %x` |
| `Not` | `xor T %x, -1` |
| `FAdd`..`FDiv` | `fadd`, `fsub`, `fmul`, `fdiv` |
| `FNeg` | `fneg` |

### 5.3 Comparisons and conversions

| IR | LLVM |
|---|---|
| `ICmp(pred)` | `icmp eq/ne/slt/sle/sgt/sge/ult/ule/ugt/uge` |
| `FCmp(pred)` | `fcmp oeq/une/olt/ole/ogt/oge` (ordered except `Ne`, which is `une` to match IEEE/x86 NaN behavior; pinned by differential tests) |
| `Ext(signed)` | `sext` when `op != 0`, else `zext` |
| `Trunc` | `trunc` |
| `Bitcast` | `bitcast` (same size; vector<->integer uses `bitcast`) |
| `SIToFP`, `UIToFP` | `sitofp`, `uitofp` |
| `FPToSI`, `FPToUI` | `fptosi`, `fptoui` (range semantics, §5.6) |
| `FPExt`, `FPTrunc` | `fpext`, `fptrunc` |

### 5.4 Memory

| IR | LLVM |
|---|---|
| `Alloca(T, size, align)` | `alloca T, align A` (hoisted to the entry block); `alloca_raw` -> `alloca i8, i64 size, align A` |
| `Load(ptr, T)` | `load T, ptr %p, align A` |
| `Store(ptr, value)` | `store T %v, ptr %p, align A` |
| `Blit(dst, src, size)` | `call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 size, i1 false)` (the direct emitter copies forward, memcpy semantics) |
| `Mem_Zero(ptr, size)` | `call void @llvm.memset.p0.i64(ptr %p, i8 0, i64 size, i1 false)` |
| `Elem_Ptr(base, idx, stride, off)` | `getelementptr i8, ptr %base, i64 (idx*stride + off)` - arithmetic kept in `i64`; no `inbounds` |
| `Field_Ptr(base, off)` | `getelementptr i8, ptr %base, i64 off` |

`Blit` and `Mem_Zero` exist in the IR vocabulary but `lower.odin` does not
produce them yet; the mapping is specified now so lowering can start using them
without touching the LLVM backend.

Aggregate `Load`/`Store` (a `Mem`-class result) are rejected in v1: lowering
does not produce them (aggregate locals are not materialized), and the IR's
"Mem means address" convention does not match an LLVM aggregate rvalue. The
fallback covers such a procedure.

### 5.5 Calls and control flow

| IR | LLVM |
|---|---|
| `Call` | `call <abi-ret> @callee(<abi args>)` or an indirect `call ... %fn(...)`; `op == 1` (multi-out): `call void @callee(ptr %out, ptr %ctx, ...)` |
| `Br(bb)` | `br label %bb` |
| `Cond_Br(cond, t, f)` | `br i1 %cond, label %t, label %f` |
| `Switch` | `switch i64 %tag, label %default [ i64 v, label %case ... ]` (not produced by lowering yet; string switches stay compare chains) |
| `Ret(v)` | `ret T %v`, or the ABI word tuple (§6), or `ret void` |
| `Unreachable` | `unreachable` |
| `Trap(reason)` | `call void @odinc.trap.bounds()` then `unreachable` |

The trap helper mirrors the direct emitter's message and exit code exactly
(`odinc: index out of bounds` on stderr, exit 1) - `llvm.trap` is wrong here
because it raises SIGILL (exit 132). In a hybrid link the helper can be the
direct object's symbol; in a pure LLVM module it is emitted into the module.

### 5.6 UB-sensitive mappings

These are the places where a naive mapping would silently change behavior;
each gets a differential test with edge values:

- **Shifts**: LLVM shift counts `>= bitwidth` are poison; x86 masks to 5/6 bits.
  Mask explicitly, always.
- **Division/remainder**: LLVM `sdiv` is UB on zero and on `INT_MIN / -1`.
  Insert the same zero-divisor check the direct emitter emits, and a
  `min / -1` guard (result `min`, remainder 0) matching x86/Odin behavior.
- **Float -> int**: `fptosi`/`fptoui` are poison out of range; x86
  `cvttsd2si` yields the "integer indefinite" value. Compare with the direct
  emitter on NaN/overflow and either guard or use `llvm.fptosi.sat` if Odin's
  semantics are saturating (to be determined by the differential test, not
  assumed).
- **`undef` vs `poison`**: use `undef` in v1; `poison` can turn an
  uninitialized read into time-travel UB that the direct emitter does not have.
- **Alignment**: state the real alignment from `types.align_of`; use `align 1`
  for `unaligned_store`/packed accesses.
- **Overflow flags**: no `nsw`/`nuw`/`exact` anywhere unless a checked IR op
  proves it.

## 6. Type and ABI strategy

### 6.1 Our lowering owns ABI classification

`classify_arguments` (`src/backend/x64/module_emit.odin`) is the single source
of truth for the Odin calling convention: hidden sret/multi-out pointer in the
first integer register, context pointer after it, per-argument register/stack
assignment, per-eightbyte INTEGER/SSE split for <=16-byte aggregates, and
whole-argument spill to the stack when registers run out.

LLVM's own SysV classification cannot be trusted to reproduce this:

- Odin's internal `Simd` aggregates are split across two XMM registers, while
  LLVM classifies a 16-byte vector as one XMM (SSE + SSEUP). The direct
  emitter's *foreign* vector rule is one XMM - the opposite choice for the
  same bytes.
- The context and multi-out pointers are extra integer arguments LLVM knows
  nothing about.
- Our all-or-nothing rule for a 2-word argument under register pressure must
  match exactly, or LLVM-compiled and direct-compiled functions disagree at
  the call boundary.

**Decision: the LLVM backend computes the signature with `classify_arguments`
and materializes it as a scalarized LLVM signature.** LLVM only performs the
mechanical register/stack placement, which then provably coincides with ours.

### 6.2 Signature synthesis

The ABI signature is derived from the checked procedure (`classify_arguments`
takes its parameter types, return type, multi-return flag and context flag);
the IR function is its shadow (entry params, `return_types`, `multi_out`) and
supplies the body. For each Odin argument, `classify_arguments` yields `words` and, per word,
whether it is an SSE eightbyte (`word_is_float`) or an integer one. The LLVM
parameter type for the whole argument is:

- 1 word: the natural scalar type when the argument is scalar
  (`i64`/`i32`/`i8`/`float`/`double`/`ptr`), or `i64`/`double` for an aggregate
  eightbyte;
- 2 words: one aggregate type `{ T0, T1 }` with `Ti = double` for an SSE
  eightbyte and `i64` (or `ptr`) for an INTEGER one;
- > 2 words (always stack): `[ceil(size/8) x i64]`, which keeps 8-byte stack
  spacing identical to `align_up(size, 8)`.

The one-type-per-argument rule is essential: LLVM applies the SysV all-or-
nothing rule per aggregate, which is exactly our classifier's rule for a
multi-word argument. Declaring the words as separate scalar parameters would
let LLVM put the first word in the last remaining register and the second on
the stack - a divergence our classifier forbids.

Return values use the same construction: a single ABI word as a scalar, two
words as `{ T0, T1 }` (LLVM returns `{i64,i64}` in RAX:RDX, `{double,double}`
in XMM0:XMM1 and `{i64,double}` in RAX:XMM0 - matching the direct emitter),
`void` when the callee uses sret or a multi-out buffer. **No LLVM aggregate is
ever declared as a return type**; that would let LLVM apply its own sret.

Aggregate ABI words are always full 8-byte cells (`i64`/`double`), because the
direct emitter moves 8 bytes per word. Scalar words use the scalar's natural
type; both sides truncate/extend at their boundary (the direct callee stores
the exact width, the LLVM side uses its declared width), so they agree.

`classify_arguments` is currently `@(private)` in `module_emit.odin`. Slice L2
exports it (or moves `Call_Layout`/`Arg_Location`/`classify_arguments` into a
small shared `src/abi/` package) so the LLVM backend can use it without
importing the x64 code generator.

### 6.3 Foreign calls

Foreign procedures are the exception: their ABI *is* the platform C ABI, and
LLVM implements it natively (including variadic promotion and `AL` for vector
counts). Lowering currently rejects foreign calls, but when it supports them
the LLVM backend should declare the true C prototype from `types.proc_data`
(with explicit-padding struct types for aggregates) and let LLVM own that call.
This is the one boundary where LLVM's classifier is the correct one.

### 6.4 Indirect calls and procedure values

`Procedure` values map to opaque `ptr`. A call site derives its LLVM function
type from the procedure type (`types.proc_data`): params, returns, variadic and
contextless flags - the same information the direct emitter uses. Direct calls
may be emitted as `call @symbol` when the callee operand is a `Proc_Addr`, or
uniformly through the pointer; v1 does the latter (LLVM devirtualizes).

## 7. Module-level data

A pure-LLVM program is more than its functions:

- **Globals**: each reachable `checked.Global` becomes an LLVM global of its
  value type with the initialized bytes from `aggregate_bytes`/scalar fields
  (`zeroinitializer` when `zero_initialized`). Foreign globals are `external`
  declarations. Thread-locals need `thread_local` plus agreement with the
  runtime's TLS model (staged, §8).
- **Rodata**: string/cstring bytes, type-info blobs and constant aggregates.
  `Const_Str` data is private per function; shared constants are deduplicated
  by content when cheap.
- **Global initialization**: `checked.Global_Init` descriptors (strings,
  pointers, slices) are applied by the entry wrapper today. The LLVM entry
  wrapper must either call the same `global_init_procs` or perform the same
  stores; the direct object owns them in a hybrid link.
- **Entry wrapper**: mirrors `emit_module`'s entry code - a C-ABI `main`
  that initializes `runtime.args__` from argc/argv, runs global inits, init
  procs, calls the Odin `main` with a null context, runs fini procs and
  returns the int result; or a freestanding `_start` with the raw exit
  syscall. The Odin `main` is renamed (`@"main$odin"` or similar) so the
  wrapper can take the `main` symbol.
- **Type info**: `emit_type_info_blobs` synthesizes reflection data in the
  direct emitter. Any program using `any`, maps or reflection needs the same
  bytes and relocations. In a hybrid link they live in the direct object; in a
  pure-LLVM module they must be emitted as LLVM globals with the same layout.
  This is a shared-data problem, not an LLVM-specific one, and the honest v1
  answer is: stage it.

## 8. Runtime hooks: the hard part

### 8.1 What "the runtime" means in odinc

Three separate things, often conflated:

1. **`base:runtime`**, ordinary Odin source compiled into the program when it
   is imported (maps, `any` helpers, context, entry). It is specialized per
   program (map instantiations, the program's `Context` type) - there is no
   precompiled `libruntime.a` to link.
2. **Compiler-emitted helpers** (`odinc`'s own codegen): bounds-failure stub,
   per-type hasher/equality routines, TLS address helper, type-info blobs.
   These are part of the emitted module, not of `base:runtime`.
3. **Foreign symbols** (libc, libm) in the dynamic-linking mode, plus the C
   startup files the system provides.

### 8.2 The three options

**A. Whole-program LLVM.** Lower every reachable procedure - user code *and*
`base:runtime` - to LLVM IR and let clang link against the CRT/libc.

- Pro: one module, one toolchain invocation, no cross-object ABI.
- Con: requires IR lowering to cover everything the runtime uses: maps,
  context, atomics, `Syscall` (raw syscalls in freestanding mode), foreign
  calls, `asm` procedures, type info, `any`, defer/or-return, `#force_inline`
  and more. That is the project's main stdlib-parity objective, not a side
  quest - but it means the LLVM backend cannot handle real programs before the
  IR does. In practice this option is "wait for IR coverage", with the LLVM
  experiment limited to runtime-free programs.

**B. Hybrid: LLVM for eligible procedures, direct emitter for the rest, linked
as ELF objects.**

- The direct side emits the runtime, the entry wrapper, globals, type info and
  every fallback procedure into an ET_REL object (`src/object/elf/object_writer.odin`
  already writes ELF64 relocatable objects with symbol relocations; it is
  currently used by tests only).
- The LLVM side emits the eligible procedures as a second object.
- `clang` (or `ld`) links the two with the CRT/libc.
- Pro: real programs (fmt, maps) work with today's IR coverage; the direct
  emitter remains the reference for everything not lowered.
- Con: this is the expensive route. The direct emitter's fixups are
  section-relative today (calls are patched displacements, rodata/data
  references are `.Text`/`.Rodata`/`.Data` addends, one exported `main`
  symbol). Cross-object interop needs symbol-level relocations for every
  call/global/rodata/helper reference, unique mangled names on both sides,
  exactly one definition of shared data (globals, type info, TLS block),
  agreement on the entry wrapper, and a per-proc fallback report. Weeks of
  careful work, all of it in the opt-in path.

**C. Precompiled runtime bitcode.** Compile `base:runtime` once to `.bc` and
link it into every LLVM module.

- Rejected: the runtime is specialized per program (map key/value types, the
  context type, type info depends on the program's types), so "the runtime"
  is not a fixed artifact. Caching specialized bitcode is conceivable later,
  but it adds a second build product to keep in sync with the runtime source
  for a small compile-time win. Not worth it.

### 8.3 Recommendation

- **V1 (experiment):** runtime-free freestanding programs (no imports), whole-
  program LLVM (A restricted to user code + our own entry stub). This validates
  types, ABI, traps and the toolchain with nothing external.
- **V2:** decide after the experiment whether the backend is worth the hybrid
  work (B). If yes, build the ET_REL path; it is the only bounded route to
  real programs until IR coverage reaches the runtime.
- **Long term:** as the project's main objective (full stdlib through the IR)
  progresses, the direct remainder shrinks for free. If it ever reaches zero,
  option A falls out and the hybrid machinery becomes optional. LLVM is never
  the gate for that progress.

Honest summary: the function-level mapping is a few weeks of work; the runtime
is the multi-month part, and it is mostly *not* LLVM-specific - it is IR
coverage plus object-level interop.

## 9. Driver, flags and cache

### 9.1 Flag

- `-backend:llvm` (and `ODINC_BACKEND=llvm` for the test runner), parsed next
  to `-backend:ssa` in `cmd/odinc/main.odin`. `-backend:direct` stays the
  default; `-backend:ssa` is unchanged.
- `-emit-llvm` (diagnostic): write the `.ll` text next to the output (or print
  with `-emit-llvm:-`), analogous to the IR dump (`ODINC_DEBUG_IR_DUMP`). This works
  without any LLVM toolchain installed.
- The backend runs `clang` from PATH at `-O2`; `-keep-ll` keeps the generated
  file for inspection.
- `-ssa-passes:basic|off` keeps its meaning (the IR pipeline runs before the
  LLVM mapping). `-ssa-regalloc` is ignored by this backend (LLVM allocates).

### 9.2 Invocation

Only `src/driver/` runs processes. When (and only when) the backend is
`.LLVM`:

1. Lower/optimize reachable procedures to IR with the existing pipeline.
2. Render one LLVM module (all functions, globals) to text.
3. Write it to `<out>.ll` (TMPDIR or next to the output) and invoke
   `clang -Wno-override-module -x ir <file>.ll -o <out> [-O2]` (plus
   `-nostdlib -static` for freestanding mode, mirroring the direct linker's
   choice).
4. On tool failure, print clang's stderr verbatim and exit non-zero.
5. Missing tool: `odinc: -backend:llvm requires 'clang' on PATH`.
   Never attempt to install or fall back silently to the direct backend -
   a silent fallback would make benchmark results lie.

`build.sh`, self-hosting and `tests/run.sh` never pass the flag, so no external
tool is ever invoked there.

### 9.3 Cache

The compiler's whole-program cache and the incremental daemon are keyed on
odinc's own output. LLVM output additionally depends on the external toolchain
(version, optimization level, flags), so v1 **bypasses both** for
`-backend:llvm`: no daemon, no image cache. If caching is wanted later, the
clang version string and the flags must be folded into `Cache_Context`'s
`context_key`/`seed_fp` exactly as the SSA flags are today
(`src/driver/driver.odin`). The LLVM backend must never read or write SSA/direct
cache entries.

## 10. Testing and gating

- **Mapping goldens**: `-emit-llvm` output for minimized programs, checked by
  `FileCheck`-style substring tests or exact goldens (deterministic text).
- **LLVM verifier**: every emitted module goes through `opt -passes=verify`
  (or clang's parser) in tests; malformed IR fails loudly.
- **Differential execution**: the `src/ir` interpreter corpus (26+ cases in
  `src/ir/lower_test.odin`) compiled with `-backend:llvm` at `-O0` and `-O2`,
  comparing exit codes with the direct emitter and the interpreter. `-O0` is
  the faithful mapping check; `-O2` catches UB the mapping introduced.
- **ABI differential**: programs with mixed argument kinds (ints, floats,
  strings, structs of 1/2 eightbytes, sret, multi-return, context) cross-checked
  direct vs LLVM. In a hybrid build, both directions (LLVM caller -> direct
  callee and vice versa).
- **E2E under `ODINC_BACKEND=llvm`**: the same harness as `ODINC_BACKEND=ssa`,
  once the runtime question is solved; until then, only the runtime-free
  subset.
- **Self-host**: not a goal. If the LLVM-built compiler ever passes the suite,
  that is a bonus; the gate is the direct emitter's suite.

## 11. Risks and mitigations

| Risk | Mitigation |
|---|---|
| ABI drift at the LLVM/direct boundary (silent miscompiles) | One LLVM type per argument so LLVM's all-or-nothing matches ours; differential ABI tests; heavy register-pressure cases |
| UB introduced by the mapping (div, shifts, fptosi, poison) | Explicit guards; no `nsw`/`nuw`; `undef` not `poison`; `-O0` vs `-O2` differentials |
| Aggregate layout diverges from `types` | `[size x i8]` storage + byte GEP + explicit alignment; never rely on LLVM struct layout in v1 |
| LLVM's sret/vector classification overrides ours | Scalarized signatures, no aggregate returns, foreign calls only where C ABI is intended |
| Runtime interop (hybrid) is under-scoped | ET_REL slice is explicit and estimated; symbols/shared data/entry designed before coding; type info staged |
| Toolchain version drift | Emit opaque-pointer IR for LLVM >= 15; pin the tested clang (21.1.8 here); verifier in CI of the opt-in path; cache bypassed |
| External process dependency | Only in the opt-in path; clear diagnostic; never in build/self-host/test default |
| Compile-time or code-size regressions | Not a gate for an opt-in backend, but record clang `-O2` times; the default path is untouched |
| Scope creep / never finishing | Slices are gated: after L1 the experiment either shows value or the backend stays a research tool |

## 12. Effort estimate (slices)

Rough, for one experienced developer, off the current tree. Durations are
ranges, not commitments.

| Slice | Content | Estimate |
|---|---|---|
| L0 | `src/backend/llvm` skeleton: text writer, `llvm_type_of`, constants, function/block/value naming, `-emit-llvm` dump, golden tests | 3-5 days |
| L1 | Scalar function lowering for the current IR subset (Int/Float, arithmetic, compares, conversions, alloca/load/store, br/cond_br/ret/unreachable, direct calls), entry stub, clang invocation, differential harness on the interpreter corpus | 1-2 weeks |
| L2 | ABI synthesis: export/move `classify_arguments`, parameter/return cell types, pairs (string/slice/any/i128/complex128), context slot, multi-return buffers, sret, indirect calls | 2-3 weeks |
| L3 | Memory aggregates and correctness guards: `Blit`/`Mem_Zero`, aggregate allocas/field/elem, `Trap` helper, div/shift/fptosi guards, unaligned access | 2-3 weeks |
| L4 | Module data: globals, rodata, string constants, global init, entry wrapper parity (freestanding `_start` and C `main`), TLS staging, type-info staging | 2-4 weeks |
| L5 | Hybrid object interop: ET_REL output from the direct emitter with symbol relocations, shared data/entry ownership, clang link, per-proc fallback reporting | 3-6 weeks |
| L6 | Runtime coverage: as IR coverage grows (the project's main objective), run the full e2e corpus under `-backend:llvm`; stdlib subset; optional self-host attempt | open-ended (months), gated by IR progress |

Total to "real programs with the runtime": roughly 3-5 months (L0-L5). Total to
"everything": bounded by IR coverage, not by LLVM.

## 13. Recommended first experiment

**Goal:** prove the mapping on a tiny scalar program end to end, in a day or
two, before designing anything bigger.

1. Take a runtime-free program that the IR already lowers, e.g.

   ```odin
   main :: proc() -> int {
       x := 0
       for i := 0; i < 10; i += 1 {
           x += i * i
       }
       return x
   }
   ```

2. In the worktree, add a throwaway path (`-emit-llvm` in L0 form) that lowers
   `main` through `ir.Lower_Module` and renders:

   ```llvm
   ; ModuleID = 'odinc.main'
   target triple = "x86_64-pc-linux-gnu"

   define i64 @"main$odin"(ptr %ctx) {
   entry:
     %x = alloca i64
     store i64 0, ptr %x
     %i = alloca i64
     store i64 0, ptr %i
     br label %header
   header:
     %i1 = load i64, ptr %i
     %c = icmp slt i64 %i1, 10
     br i1 %c, label %body, label %exit
   body:
     %i2 = load i64, ptr %i
     %sq = mul i64 %i2, %i2
     %x1 = load i64, ptr %x
     %x2 = add i64 %x1, %sq
     store i64 %x2, ptr %x
     br label %post
   post:
     %i3 = load i64, ptr %i
     %i4 = add i64 %i3, 1
     store i64 %i4, ptr %i
     br label %header
   exit:
     %r = load i64, ptr %x
     ret i64 %r
   }

   define i32 @main() {
   entry:
     %r = call i64 @"main$odin"(ptr null)
     %t = trunc i64 %r to i32
     ret i32 %t
   }
   ```

3. `clang -Wno-override-module -x ir t.ll -o /tmp/t && /tmp/t; echo $?` and
   compare with `./bin/odinc build t.odin -o:/tmp/t0 && /tmp/t0; echo $?`
   (the loop computes 285; the process exit status is 285 mod 256 = 29). This
   exact sketch verifies with LLVM 21 (`opt -passes=verify`) and runs with
   clang at `-O0` and `-O2`.
4. Repeat at `-O0` and `-O2`, and run `opt -passes=verify t.ll -o /dev/null`.

**Acceptance:** identical exit codes at both optimization levels for the
whole interpreter corpus that lowers, a clean LLVM verifier run, and
`-emit-llvm` output that a reviewer can read. Only then start L1/L2.

**What would kill the idea early:** systematic ABI disagreement that cannot be
fixed by signature synthesis, or UB mismatches that require guards so pervasive
that the mapping stops being simple. Both would be visible in this experiment
on scalar code.

## 14. L0 results (implemented)

`src/backend/llvm/emit.odin` lowers the scalar subset of the IR and renders one
LLVM module per program:

- one-word `Int`/`Float` values (bool as `i1` with `i8` memory/ABI boundaries,
  integers of every width, `f32`/`f64`, pointers), `Const_Int`, `Const_Float`,
  `Global_Addr`, `Proc_Addr`, `Undef`, `Phi`, `Copy`, `Select`;
- integer/float arithmetic, compares, conversions (with masked shift counts),
  `Alloca`/`Load`/`Store`/`Field_Ptr`/`Elem_Ptr`, `Blit`/`Mem_Zero`, direct
  calls, `Br`/`Cond_Br`/`Ret`/`Unreachable`/`Trap`;
- scalar globals, the C `main` wrapper (Odin `main` renamed `odinc.main`, null
  context), and the bounds-check helper (`write(2, msg)`, `exit(1)`).

Everything else fails with a named reason (pairs, aggregates, multi-returns,
sret, foreign calls, indirect calls, `Switch`, runtime initialization, TLS).
The LLVM signature is one LLVM type per scalar argument plus the context word;
`classify_arguments`-based synthesis for aggregates is still L2.

Testing: `src/backend/llvm/emit_test.odin` runs the 27 scalar snippets of the
`src/ir` interpreter corpus (minus the multi-return case) plus a bool-global
case through the frontend,
lowering and LLVM text emission, verifies each module with `opt -passes=verify`,
compiles with clang at `-O0` and `-O2`, runs them, and compares exit codes with
the direct emitter. It also pins a golden `.ll` dump and executes the trap
helper (stderr text + exit 1). The test skips when `ODINC_BIN` or clang is
missing, so LLVM is never a test dependency. `tests/e2e.sh` has one
`-backend:llvm` build-and-run case, likewise skipped without clang.

Known failing test (2026-12-22, main 5db9638e): `llvm.test_emit_llvm_scalar_corpus`
fails deterministically (3/3 with a private TMPDIR, so not the fixed-tmp-name
collision flake) on the shift cases (`unsigned_shift`, `signed_shift`,
`u8_shift`): the shift-count mask emits `and` with the result type while the
count operand is the widened `i64` constant, e.g. `%v7 = zext i32 4 to i64` then
`%t0 = and i32 %v7, 31`, which `opt -passes=verify` rejects (LLVM 23.1.8).
The rest of the gate is green. Repro: the `unsigned_shift` snippet of
`emit_test.odin`, built with `odinc build main.odin -backend:llvm -emit-llvm -o main.ll`.

Known L0 gaps, in the order L1 should take them: pair values
(`string`/`slice`/`any`/`i128`/`complex128`) and the `Make_Pair`/`Pair_Lo`/
`Pair_Hi` mapping; division/`min/-1` guards (LLVM UB vs the direct emitter's
hardware trap); `fptosi` range semantics; `classify_arguments`-based signatures
for aggregates, sret and multi-return buffers; then defers/or-return and the
runtime (§8).
