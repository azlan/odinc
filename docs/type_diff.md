# Type-introspection differential sweep (`tools/type_diff_gen.py`)

A deterministic program generator plus differential harness for the type
table, type-info emission and reflect layer. Each seed produces exactly one
Odin program (a local splitmix64 PRNG, independent of Python's `random`), so a
failed sweep can be re-run with just its seed.

The generator declares a random pool of composite types and introspects every
one of them at runtime, printing one line per property. The same program is
built by odinc with `-backend:direct`, by odinc with `-backend:ssa` and by the
official compiler, and the three outputs must agree on stdout and exit code.

## Usage

```sh
python3 tools/type_diff_gen.py --seed 0                    # print one program
python3 tools/type_diff_gen.py --sweep 0 --count 500 --jobs 2 \
    --oracle /home/server/code/Odin/odin                   # differential sweep
python3 tools/type_diff_gen.py --minimize prog.odin        # ddmin a divergence
```

The sweep writes each seed's program under `--keep` (default: a fresh
directory under `$TMPDIR`) and, for diverging seeds, the stdout of every
compiler. `--minimize` removes lines while the direct/SSA/oracle divergence
persists. A program no compiler builds is reported as INVALID, never clean.

## Coverage

Per program (7-10 declared types plus a self-recursive struct and union):

- **structs** with 0-4 fields of mixed sizes and alignment gaps, `#packed`
  structs, `#align(N)` structs, `struct #raw_union`;
- **distinct** types over distinct types and over every other shape;
- **unions**, tagged and `#no_nil`;
- **fixed arrays** (including zero-length), **enum-indexed arrays**;
- **bit sets** over ranges and over enums, with the default and with explicit
  endian-distinct backing types;
- **enums** with explicit backing types (signed and unsigned) and non-zero
  first members;
- **pointers, rawptr, uintptr, multi-pointers**, slices, dynamic arrays,
  fixed-capacity dynamic arrays, maps;
- `#soa` arrays of structs, `#simd` vectors, matrices;
- **procedure types**, whose params/results are Odin's only tuple types.

Every type is printed through:

```
dump(label, T, check_base):
  sz= al= id=%v kind=%v            size_of/align_of via type_info_of, type name, reflect kind
  base sz= al= kind=%v same=%v     type_info_base: size/align/(kind, id equality)
  <variant fields>                struct field table (name, offset, field size/align) via
                                  reflect.struct_field_at, union variant count/tag offset/tag size,
                                  enum names/values, proc params/results, bit-set elem/range/
                                  underlying, array/map/slice/dynamic/pointer/matrix fields,
                                  #soa kind/length, named wrapper name
  elem %v                         reflect.typeid_elem
```

plus, per type:

- `offset_of` for every struct field (raw unions and normal structs);
- enum member values and the enum zero value;
- a zero-value roundtrip through `any`: assertion back to `T`, `==` against a
  zero value where the type is simply comparable, a byte dump of the asserted
  value for small fixed-size types, and a guaranteed-failure assertion to
  another pool type;
- for unions, one roundtrip per member: assign the member, assert it back,
  then a type switch printing which case matched.

Type ids are opaque: odinc's are FNV-1a content hashes of the canonical type
key (process independent, not equal to the reference's values), so the program
never prints a raw id. It prints names (`%v`), element/base ids through the
public reflect helpers (also names) and id *equality* as booleans.

## Known differences excluded from the comparison

- **Base id of a named aggregate.** The reference gives the anonymous base
  type its own typeid; odinc's type table keeps one entry per named aggregate
  and the emitted `Type_Info_Named.base` carries the same id
  (`docs/any_diff.md`, "Documented odinc/reference difference"). The
  generator prints the base's size/align for those types but not its id,
  kind or the id-equality flag.
- **Parameters tuple id.** `Type_Info_Procedure.params/.results` carry real
  type ids in the reference (`reflect.size_of_typeid(v.params.id)` is the
  tuple size); odinc emits the parameters blob with id 0 because procedure
  params are stored as type-id lists and tuples are not entries of the type
  table. The generator prints the tuple length and each parameter's id/size,
  not the tuple's own id. Everything else about the blob (size, align,
  member types, names) matches.

## Validity rules learned from the reference

Shapes the reference rejects are not generated: `distinct` over a SIMD
vector; a non-contiguous enum as an enumerated-array index (no `#sparse`);
`==` on a raw union holding a float/complex member; a bit-set backing type
too small for the set's range.

## Findings fixed

Each one was first seen as a diverging seed, then minimized by hand and
confirmed against the oracle.

| shape | root cause | fix |
|-------|------------|-----|
| `bit_set[0..<21]`: `sz=4 al=3` (oracle `al=4`); `bit_set[0..<33]`: `al=5..8` | `add_bit_set`/`add_named_bit_set` took `align` from the raw byte count `(nbits+7)/8` before rounding the size up to the machine word | `src/types/types.odin`: alignment is the rounded size; e2e `bit_set_align_rounded(_ssa)` |
| `struct #align(2) { q: quaternion128 }`: `al=4`, nested offset 4, size 20 (oracle `al=2`, offset 2, size 18) | `#align(N)` only ever raised the struct's alignment (`if N > max_align`), in both the ordinary and the generic layout path | `src/sema/sema.odin`: the attribute sets the alignment exactly (field offsets keep each field's own alignment); e2e `struct_align_caps(_ssa)` |
| `P :: proc(x: u8)`: `typeid_of(P) == typeid_of(proc(x: u8))`, a boxed `P` asserted as the signature, `P == Q` | the canonical key treated named procedure types as aliases; `add_proc_type` also interned a signature onto an already-named entry, so identity depended on declaration order; the Type_Info was not wrapped in `Named` | `src/types/key.odin` (`is_alias_name`), `src/types/types.odin` (interning skips named entries), `src/backend/x64/module_emit.odin` (`ti_is_named_aggregate` includes named procedures); e2e `named_proc_identity(_ssa)` |
| `[dynamic; 1]i128`: `sz=24` (oracle 32); `[dynamic; 3]i128`: 56 (oracle 64) | the fixed-capacity dynamic array size was `len_offset + 8` without rounding to the array's own alignment (both in `add_fixed_dynamic` and in sema's late layout fixpoint) | `src/types/types.odin` `fixed_cap_layout`, used by `src/sema/sema.odin`; e2e `fixed_cap_dynamic_layout(_ssa)` |
| `U :: union { rawptr, i32 }; A1 :: [1]U; S1 :: struct { a: A1 }`: `S1 sz=0 al=1` (oracle 16/8) | a struct field of a named array type did not force the union behind the array to be laid out; the union's placeholder size 0 was baked into the struct's cached layout | `src/sema/sema.odin` `named_type_dependencies_ready` recurses through arrays and distinct chains; e2e `named_array_union_layout(_ssa)` |

The named-aggregate base-id difference above is a known, documented
limitation, not newly found here; the parameters tuple id is a remaining
gap (see above).

## Results

Final sweep on the finished tree: seeds `0..499` (500 seeds, jobs 2, with
`--oracle`) is **500 clean, 0 diverged, 0 INVALID** (2026-12-23). The record was
re-verified without rebuilding by re-running the kept binaries of every seed:
direct, SSA and the official compiler agree on exit code and stdout for all
500. (The machine was shared and loaded, so wall times are not meaningful.)

Earlier sweeps on the way: the first 500-seed run was 491 clean, 8 diverged and
1 INVALID, which surfaced the fixed-cap dynamic array size and the named array
of unions (both fixed); the next run after those fixes was 499 clean with one
divergence left (seed 46, the `#align` fixpoint), and the three earlier
30-seed runs found the bit-set alignment, the `#align` cap and the named
procedure identity.
