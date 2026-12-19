# Foreign procedures with multiple return values

A `foreign` procedure declared with more than one result (`foreign { f :: proc() -> (u64, u32) --- }`)
uses the C ABI for its results, exactly like the reference compiler: the results form a
tuple laid out like a struct (each field at its natural alignment), and the SysV x86-64
classification of that tuple decides how it comes back.

## ABI rule table

Classification of the tuple's eightbytes (`INTEGER` = general-purpose register,
`SSE` = vector register; a mixed eightbyte merges to `INTEGER`):

| Tuple shape | Tuple size | Eightbyte classes | Returned in |
|---|---|---|---|
| `(u64, u32)`, `(int, bool)`, `(u32, u64)`, `(u64, u64)` | 16 | INT, INT | RAX, RDX |
| `(u32, u32)`, `(i32, bool)`, `(u8, u8)`, `(f32, i32)` | <= 8 | INT (mixed wins) | RAX |
| `(f64, f64)`, `(f64, f32)` | 16 | SSE, SSE | XMM0, XMM1 |
| `(f32, f32)`, `(f32, f32, f32)` (12 bytes) | <= 16 | SSE, SSE | XMM0, XMM1 |
| `(i64, f64)` | 16 | INT, SSE | RAX, XMM0 |
| `(f64, i64)` | 16 | SSE, INT | XMM0, RAX |
| `(u64, f32, f32)` | 16 | INT, SSE | RAX, XMM0 |
| `(u64, u64, u64)`, `(u64, u32, u32, u32, u32)`, any tuple > 16 bytes | > 16 | MEMORY | hidden pointer in RDI (sret) |

The register order per class is the SysV one: the first `INTEGER` eightbyte goes in
RAX, the second in RDX; the first `SSE` eightbyte in XMM0, the second in XMM1.

## Implementation

The internal multi-result buffer layout (`ir.multi_return_slot_offset`: each result
8-byte aligned) is not the C tuple layout (e.g. `(u32, u32)` is `0, 4` in C but
`0, 8` internally), so the call site stages the C result and scatters it:

- sema: the declaration is accepted (`src/sema/sema.odin`); the return list is the
  same `checked.Procedure.returns` used by Odin procedures.
- direct backend (`emit_call` in `src/backend/x64/module_emit.odin`): parameter
  passing reuses the existing SysV argument classifier. For the results,
  `foreign_return_layout` builds the tuple layout and eightbyte classes; register
  results are spilled to a staging area and copied into the internal buffer slots,
  memory results are passed as a hidden RDI pointer to a staging area and copied the
  same way. Everything after the call (multi-assign, spread arguments, optional-ok,
  `or_return`) keeps working on the internal buffer.
- SSA (`-backend:ssa`): the IR lowering already refuses foreign calls and the
  procedure falls back to the direct emitter, so the SSA backend needs no changes.

## Remaining limits

- Calling a foreign procedure *indirectly* (through a `proc` value) still uses the
  Odin convention: the calling convention is not part of `types.Proc_Data`, so a
  `proc "c"` value cannot be distinguished from an Odin one. Direct calls, which is
  how foreign declarations are normally used, are fully C-ABI.
- llvm.x86 intrinsics with multiple results (`llvm.x86.rdtscp`, `llvm.x86.rdrand.*`,
  `llvm_addcarry_*`) now type-check but are stub-lowered like other unimplemented
  llvm intrinsics; their instruction lowering is separate from the C ABI work.
- `@(export)` Odin procedures with multiple results keep the Odin convention, so C
  code cannot call them with the C ABI (pre-existing).
