# `bit_field` lowering

## Semantics (reference compiler, probed)

- `bit_field Backing { name: FieldType | Width, ... }`: the type's size and
  alignment are the backing integer's. Fields pack LSB-first in declaration
  order.
- A read returns the field's bits, sign-extended from `Width` when the field
  type is signed (a `i32 | 5` holding 29 reads `-3`).
- A write masks the value to `Width` and leaves neighbouring fields alone.
  Untyped constants that do not fit are a compile error ("The maximum value
  that can be represented with that bit_field's field ..."); runtime values
  are truncated.
- `&x.f` is rejected: "Cannot take the pointer address of 'x.f' which is a
  bit_field's field".
- Field types may be integers or `bool`; the backing type must be an integer.
- ABI: the whole type is the backing integer (INTEGER eightbyte).

## Implemented

- AST: `ast.Struct_Decl.is_bit_field`, `bit_field_backing` and `bit_sizes`
  (parallel to the fields); anonymous `bit_field` type expressions carry
  `anon_bit_backing`/`anon_bit_sizes` on `ast.Type_Expr`. Both are filled by
  the parser2 lowering (`lower_bit_sizes`, `lower_bit_field_params`).
- Types: `types.Field.bit_offset/bit_width`, `types.Struct_Data.is_bit_field`
  and `bit_backing`. The canonical type key, the package-interface payload
  and the emission-cache fingerprint include them.
- Sema layout (`layout_bit_field`): backing size/align, per-field bit offsets
  with width checks (1..bits of the field type, total within the backing),
  duplicate names. It is used for named declarations and anonymous struct
  type expressions (interned by a shape key that includes the packing).
- Sema selector: a bit-field member resolves to a `.Field` expression carrying
  `bit_offset`/`bit_width`, including through `using` promotion
  (`find_promoted_field` reports the packing). Address-of is rejected.
- Backend (direct x64): reads load the storage word, shift, mask and
  sign-extend; writes are a read-modify-write of the storage. Compound
  assignments (`+=`, ...) compute the new field value from the masked old one
  first. Covered forms: `.Assign` (set and compound), `.Multi_Assign`, struct
  literals (packed into the zeroed storage), `any` boxing (materializes the
  masked value in a temp instead of aliasing the storage).
- The SSA backend falls back to the direct emitter for bit-field operations it
  cannot express (it already falls back for f16 and unsupported IR).

## Verified

- `bfprobe`/`bfdiff`/`bfmore`/`bfanon` produce byte-identical results to the
  oracle: size/align, signed reads, cross-byte fields, neighbour preservation,
  compound assignment, pointers, arrays, slices, nesting, two bit fields in
  one struct, by-value/pointer passing, struct literals, multi-assign,
  equality, anonymous bit fields.
- C ABI (`mbf` + `cbf.c`): `u32` and `u64` backing, a mixed struct, arguments
  and results, register and stack - all match the C compiler.
- e2e: `bit_field_layout_and_access`, `bit_field_literals_and_multi`,
  `bit_field_c_abi`, plus the pre-existing `bitfield_bitset_const_type_alias`
  (promoted `using` access) and the reject cases for width, backing overflow,
  non-integer field and address-of.

## Remaining limits

- Backings wider than 64 bits (`bit_field u128`) are rejected: the emitter
  carries one machine word.
- The untyped-constant range check on assignment is not implemented; the
  value is truncated like a runtime value.
- Zero-length-array / zero-size field edge cases and `#soa` flattening of bit
  fields are untested.
