# Indexing a multi-lane swizzle (`s[1].wz[j]`)

Date: 2026-12-22. Oracle: `/home/server/code/Odin` at `fbea30ba6`.

## Symptom

Indexing an `#soa` element swizzle with a runtime index returned the base
element's lanes instead of the swizzled ones: for `fixed: #soa[3][4]u16` with
`fixed[1] = {1, 2, 3, 4}` and `j := 1`, `fixed[1].wz[j]` gave 2 (lane 1, `y`)
where the oracle gives 3 (`wz[1]` is `z`). Constant indices were correct, and
both backends agreed, so the checked tree was the suspect.

The same defect also made `for c in fixed[1].wz` iterate the base lanes: the
range lowering re-indexes a multi-leaf `#soa` expression
(`reindex_ml`, sema.odin For_Iter) as `stmt.expr[__idx_]`, i.e.
`fixed[1].wz[__idx_]` with a runtime index, so the official
`test_soa_array_elem_swizzle` failed on that group as well.

## Root cause

A multi-lane swizzle is an intermediate array value. The checked tree keeps
`Index(Swizzle(base, lanes), j)` and both backends' address paths walk through
the `.Swizzle` without composing its lane map (`soa_target` in the direct
emitter, `soa_root_index`/`lower_soa_chain_addr` in the SSA backend): they see
an `#soa` element access with a dynamic lane and address column `j` of the
element. That is right only for the identity lane map, which is why `.xy`
looked correct and `.wz`/`.yx` did not.

The reference compiler instead materializes the swizzle (an array temporary of
the selected lanes) and indexes that temporary, which is also why it rejects
assignment, address-of and slicing of an indexed swizzle:
`fixed[1].wz[j] = v`, `&fixed[1].wz[j]`, `fixed[1].wz[0:1]` are all errors
("Cannot assign to ...", "Cannot take the pointer address of ..."), while a
direct swizzle store (`fixed[1].wz = v`) is allowed.

## Fix (sema only)

`src/sema/sema.odin`:

- `.Index` checking: when the base is a multi-lane array `.Swizzle` and the
  index is not a constant literal, wrap the swizzle in a same-type
  `.Conversion` before building the `Index`. Both backends emit a same-type
  conversion as a no-op over the swizzle's value, and the swizzle value path
  already applies the lane map (and composes chained swizzles) into a
  temporary; the index then applies to that temporary. The base expression is
  still evaluated once.
- `is_place`: an `Index` whose base is a multi-lane `.Swizzle` is a value, not
  a place (the constant-index shape keeps its existing, correct emission).
  This is what rejects assignment, compound assignment, address-of and
  slicing exactly like the reference, with the reference's messages.

Constant indices keep the old tree shape and code path, so they stay as
efficient as before; runtime element indices on direct swizzle stores
(`s[i].wz = v`) are untouched.

## Verification

- Minimized reproductions (fixed/dynamic/slice/`#soa^` pointer, chained
  `.wz.yx[j]`, repeated lanes `.xx[j]`, array-of-array elements, struct field
  arrays, range over a swizzle) match the oracle on both backends.
- `tools/official_chunks.sh` on `tests/core/runtime`: 4/4 chunks match the
  oracle, including `test_soa_array_elem_swizzle`.
- e2e regressions: `soa_swizzle_runtime_index` (+ `_ssa`),
  `soa_swizzle_index_assign`, `soa_swizzle_index_assign_const`,
  `soa_swizzle_index_compound`, `soa_swizzle_index_addr`.

## Remaining

Slicing a multi-lane swizzle (`a.xy[0:1]`) is still accepted because
`is_place(Swizzle)` is true for array swizzles - the direct swizzle store path
(e.g. `s[1].xy = v`) relies on that. The reference rejects it; a full fix
would special-case swizzle assignment targets instead of treating the swizzle
as a place.
