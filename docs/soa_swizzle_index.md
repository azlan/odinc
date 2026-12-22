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

## Follow-up: slicing and constant indices (2026-12-23)

The two leftovers are closed.

### Slicing a multi-lane swizzle

`is_place(Swizzle)` used to stay true for array swizzles because the direct
swizzle store path (`s[1].xy = v`) relies on it, so `a.xy[0:1]` was accepted.
`is_place` now returns false for a multi-lane array swizzle (a single lane is
an ordinary selection and keeps its base's place-ness), and a new
`is_swizzle_store_target` predicate - a multi-lane swizzle whose base is a
place, recursively through chained swizzles - is what `is_lvalue` accepts for
direct stores and compound assignment. Address-of is unaffected: the
existing swizzle check rejects it before `is_lvalue`, with the reference's
"which is a swizzle intermediate array value" message.

### Constant swizzle indices

A constant out-of-range index into a multi-lane swizzle was only a runtime
trap; the reference rejects it at compile time (`check_index_value` bounds-
checks every array index whose length is known). The `.Index` check now
bounds-checks a constant index against the swizzled lane count with the
reference's messages, and keeps the check off enum-keyed arrays and
`#no_bounds_check` scopes exactly where the reference differs. Non-constant
indices keep the runtime bounds check (a trap, as in the reference).

This is deliberately scoped to swizzles: constant out-of-range indices into
ordinary arrays (`a[5]` for `[4]T`) are still accepted and trap at runtime, a
pre-existing general gap tracked separately.

### Behavior matrix (oracle-matched)

| expression | reference | odinc |
|---|---|---|
| `a.xy[0]`, `a.xy[j]` read | ok | ok |
| `a.xy[j]` with `j` out of range | runtime trap | runtime trap |
| `a.xy = v`, `a.xy += v`, `a.xx = v`, `a.xy.yx = v` | ok | ok |
| `a.xy[0] = v`, `a.xy[j] = v`, `a.xy[j] += v` | Cannot assign to | Cannot assign to |
| `&a.xy` | swizzle intermediate array value | same |
| `&a.xy[0]`, `&a.xy[j]` | Cannot take the pointer address | same |
| `&a.x` (single lane) | ok | ok |
| `a.xy[0:1]`, `a.xy[:]`, `a.xx[0:1]`, `p.xy[0:1]`, `s[1].wz[0:1]` | Cannot slice array, value is not addressable | same |
| `a.xy[2]` (2 lanes) | Index '2' is out of bounds range 0..<2, got 2 | same |
| `a.xy[N]` (`N :: 2`) | Index 'N' is out of bounds range 0..<2, got 2 | same |
| `a.xy[-1]` | Index '-1' cannot be a negative value, got -1 | same |

e2e regressions: `swizzle_slice_not_addressable`,
`soa_swizzle_slice_not_addressable`, `swizzle_index_oob_const`,
`swizzle_index_negative`, `swizzle_index_runtime_oob`; the existing
`soa_swizzle_runtime_index` (+ `_ssa`), `swizzle_lane_store`,
`swizzle_multi_assign_swap`, `swizzle_of_swizzle_assign` and
`swizzle_compound_assign` keep the accepted shapes covered.

### Remaining

- `a[5]` on a plain `[4]T` is still a runtime trap instead of the reference's
  compile error (general constant index bounds checking).
- `a.xy[1 + 1]` reports `Index '<expr>'` (the `expr_text` binary rendering) and
  the operator's position instead of the reference's `'1 + 1'` at the operand.
- Slicing a single-lane swizzle of a scalar (`a.x[0:1]`) uses the generic
  "slicing requires an array, string, or slice" message instead of the
  reference's "Cannot slice 'a.x' of type 'u8'" (same for any scalar slice).
