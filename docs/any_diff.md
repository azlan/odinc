# `any`-conversion differential sweep (`tools/any_diff_gen.py`)

A deterministic program generator plus differential harness for the `any`
family of backend/checker bugs: boxing values into `any` (implicit and
explicit), unboxing with assertions and type switches, `any` stored in
aggregates, nested `any`, `core:reflect` queries and `fmt` printing. Each seed
produces exactly one Odin program (a local splitmix64 PRNG, independent of
Python's `random`), prints one hex line per boxing and a final state line, and
can be rebuilt with either backend; any stdout difference between
`-backend:direct` and `-backend:ssa` is a bug.

This is the dedicated follow-up to the `any_uninit_named_struct_field`
regression (commit `b6af5046`): a stale frame-address record in the direct
emitter's peephole made the implicit `any` conversion of a struct field box a
nil data pointer on the first read, so printing showed `<nil>` and an
assertion crashed.

## Usage

```sh
python3 tools/any_diff_gen.py --seed 0                    # print one program
python3 tools/any_diff_gen.py --seed 0 --out p.odin
python3 tools/any_diff_gen.py --sweep 0 --count 800 --jobs 2 \
    --oracle /home/server/code/Odin/odin                  # differential sweep
python3 tools/any_diff_gen.py --sweep 0 --count 100 --oracle-all \
    --oracle /home/server/code/Odin/odin                  # also compare every seed to the oracle
python3 tools/any_diff_gen.py --minimize p.odin           # ddmin a divergence
```

The sweep builds every program twice (`ODINC_NO_CACHE=1`, `-no-cache`, one
build/run timeout each), compares exit code and stdout, and keeps the diverging
programs under `--keep` (default: a fresh directory under `$TMPDIR`). With
`--oracle` the official compiler also builds diverging programs, so a finding
is classified as "odinc wrong" or "oracle quirk" immediately; `--oracle-all`
additionally builds the oracle for every agreeing seed, which catches
differences both odinc backends share (type names, type identity) - the
`uintptr` finding below is of that kind. A program that fails to build under
*both* backends is reported as INVALID, never counted clean. `--minimize`
removes whole `// op` blocks while the direct/SSA divergence persists.

## Coverage

Per seed the program declares a struct `S` with 3-5 fields of randomized
types (`i32/u64/u8/i16/u32/bool/string` - the layout changes the stack slots
the trigger depends on), a struct `AS` carrying two `any` fields, a union `U`
of `i32/u64/S/string` and an enum `E`, plus a content hash per dynamic type
and helper procedures (`take(a: any)`, `ret_s`, `ret_u`, `ret_arr`,
`ret_i32`) so values also cross the ABI.

14-25 randomized operations (`// op` blocks) mix:

- implicit `av = expr` and explicit `av = any(expr)`, probing the *same* field
  2-4 times with other reads interleaved (the just-fixed trigger), plus
  `probe(s.f)` as a direct argument conversion and `take(s.f)`;
- zero-valued (uninitialized) named structs, fields read first and repeatedly;
- initialized and zero locals of scalar type, with mutation after boxing
  (`any` aliases the source storage);
- array elements, slice elements, map lookups (hit, repeat, comma-ok miss),
  whole maps and slices boxed and mutated afterwards, pointer dereferences
  (`p^`, `p.field`, `pi^` with the pointee mutated after boxing);
- union members assigned and boxed, asserted back, and asserted with a
  guaranteed-failure `ok` form; proc results of every shape;
- assertions: `v, ok := x.(T)`, a guaranteed-success `x.(T)`, a guaranteed
  failure to `string`/`^S`, and assertions of field-boxed `any`;
- type switches with cases for `nil/i32/u64/S/string/[]i32/[4]i32/E` and a
  default;
- `any` stored in struct fields, arrays, slices of `any` and maps, then read
  back, re-boxed and asserted;
- nested `any` (`outer: any = inner`) and `any` copied through variables;
- `core:reflect`: `any_base` (base digest by size/align), `any_data` (nilness,
  id equality), `type_info_of(a.id)` size/align, `is_nil`, `typeid_of` equality
  against the static type and other types;
- `fmt` printing of `any` values (`%v`, `%T`).

Every boxing prints `L%03d <dynamic type name> <content hash> nil=<bool>`;
`fmt` operations print `V...` lines. The final line hashes the whole state
(`av`, `av2`, `s`, `arr`, `m`, `u`, `as.val`, `as.alt`, `any_sl`, `any_arr`).

## Results

Final revision sweep with the peephole invariant checker enabled
(`ODINC_DEBUG_PEEP=1`): `0..799` (800 seeds, jobs 2, ~12 min) -
**800 clean, 0 diverged, 0 INVALID, 0 TIMEOUT** (2026-12-23). Earlier
revisions: 1024 seeds (`0..1023`, jobs 2, the revision before `case nil` was
added to the generator) clean as well, plus 224 seeds compared pairwise
against the oracle with `--oracle-all`.

Findings fixed during this round:

| finding | minimized shape | root cause | fix |
|---------|-----------------|------------|-----|
| default case of a type switch | `switch v in x { case string: ...; case: print(v) }` with `x: any` (nil crashed) | direct emitter bound the case variable by dereferencing the boxed data pointer; the default binds the base value itself. SSA blitted the payload for `case nil` | `src/backend/x64/module_emit.odin` switch binding, `src/ir/lower.odin` `lower_type_switch_bind`; e2e `any_switch_default_binding(_ssa)`, `any_switch_nil_case(_ssa)` |
| `case nil` binding | `switch v in x { case nil: if v == nil { ... } }` | sema bound `void`, so `v == nil` was a type error; the reference binds the base value | `src/sema/sema.odin` |
| `uintptr` identity | `%T` of a boxed `u64` printed `uintptr`; `typeid_of(uintptr) == typeid_of(u64)` | the builtin-name table mapped `uintptr` to `u64` | `src/types/types.odin`, `src/sema/sema.odin`; e2e `uintptr_distinct(_ssa)` |

## Documented odinc/reference difference (not matched blindly)

`reflect.any_base(v)` yields the *base* type of a named type. For a named
aggregate the reference returns the anonymous base type (`%T` prints
`struct {a: i32, b: u64}`), while odinc returns the named type again (`S`):
its type table keeps one entry per named aggregate and has no separate
anonymous base id, so the emitted `Type_Info_Named.base` carries the same
typeid. The base's size and alignment agree, so the generator's base digest
only depends on those and not on the base type *name*.
