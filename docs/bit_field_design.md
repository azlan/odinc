# `bit_field` lowering - scoped design

## Current state

`bit_field u32 { a: u32 | 3, b: u32 | 5 }` is lowered by
`parser2.lower_bit_field_params` into an ordinary struct of its fields
(`{ a: u32, b: u32 }`): the backing type and the bit widths are dropped. The
result has the wrong size (8 instead of 4), the wrong alignment for the ABI,
and no masking - every field is a full storage unit. That is why the `bf_*`
group of the abi corpus disagrees with C before any call happens.

## Target semantics (reference compiler)

- The type is `bit_field BackingType { name: FieldType | Width, ... }`; the
  backing type may be any integer type (`u8`..`u128`) and sets the type's
  size and alignment.
- Fields are laid out LSB-first in declaration order; a field's bit offset is
  the running sum of the previous widths.
- `Width` is a constant expression, `0 < width <= bits of FieldType`.
- A read of `x.f` is `(storage >> off) & mask`, a write is
  `storage = (storage & ~(mask << off)) | ((value & mask) << off)`.
- A bit-field value has no address: `&x.f`, `x.f += 1`, `x.f, ok = ...` go
  through the checker's lvalue rules (compound assignment must be
  read-modify-write, address-of is an error).
- ABI: the whole type is an integer-class aggregate of the backing type, so
  a `u32` bit_field is one INTEGER eightbyte in RDI (or the stack).
- Struct literals, comparisons, hashing and copy operate on the backing
  storage.

## Work items

1. AST: `ast.Struct_Decl` gains `is_bit_field: bool`, `bit_field_backing:
   ^Type_Expr` and per-field `bit_size: ^Expr` (`ast.Param` already has
   `tag`; add `bit_size` there or a parallel slice).
2. Lowering: keep the fields as declared (do not synthesize separate storage
   fields); record the backing type.
3. Types: `Struct_Data` stays the field list; add `bit_offset`/`bit_width`
   to `types.Field` (only meaningful for bit fields) and a `is_bit_field`
   flag on the struct info. Size/align come from the backing type.
4. Sema layout: compute bit offsets with constant evaluation, validate widths,
   set `size = size_of(backing)`, `align = align_of(backing)`.
5. Sema field access: a read selector builds the shift/mask expression; an
   assignment selector is an lvalue with a read-modify-write store. Reject
   address-of and `&`-taking forms.
6. Backends: the direct emitter needs the RMW store (load storage, mask,
   shift, or, store); SSA can fall back initially (the operations are plain
   integer IR nodes, so it may just work).
7. ABI: classification sees the backing integer, so no special case after
   (4); add the `bf_*` corpus group and e2e coverage (sizes, offsets, C
   interop with `struct { unsigned a:3; ... }`).

## Safety assessment

Items 1-4 are contained. Item 5 is the risky part: it changes lvalue
semantics for a new class of selectors and every assignment form (plain,
compound, inc/dec, multiple assignment, `or_return`) must go through the RMW
path. Recommended split: 1-4 + read-only access first (with a clear error on
assignment), then the RMW store as a second commit. Not started in this
round.
