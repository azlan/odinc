# Overload-resolution differential (`tools/overload_diff_gen.py`)

Systematic differential over procedure-group overload shapes and
polymorphic specializations: which candidate wins, whether a call is
accepted at all, and what value comes back are all observable.  Every
generated candidate prints a tag naming itself from inside its body and
returns a value computed from its arguments, so stdout identifies the
winner and the returned value.  The harness compares
`-backend:direct` (odinc), `-backend:ssa` (odinc) and the official
compiler on stdout + exit code for accept shapes, and on
accept/reject only (never diagnostic text) for reject shapes.

    tools/overload_diff_gen.py --sweep 0 --count 400 --jobs 2 \
        --oracle /home/server/code/Odin/odin
    tools/overload_diff_gen.py --reject-sweep 0 --count 250 --jobs 2 \
        --oracle /home/server/code/Odin/odin
    tools/overload_diff_gen.py --minimize prog.odin [--reject]

Each seed is a splitmix64 PRNG stream (no Python `random`), so a seed
reproduces exactly one program.  Programs are 9-12 independent blocks;
group member declaration order is shuffled per seed, so an
order-dependent winner appears as a divergence.  Oracle checkout for
the recorded sweep: `dev-2026-12:fbea30ba6`.

## Shape families (accept battery)

31 families, each probed against the oracle before generation (only
shapes the oracle accepts with a deterministic winner are generated):

| family | shapes |
|---|---|
| `argc` | arity 1/2/3 same-name group members |
| `widths_typed` | i8/i16/i32/i64/u8/u16/u32/u64 exact typed variables |
| `untyped_int` | untyped literals: default-type preference, family preference, overflow/negative discrimination (`300` to {u8,i64}, `-1` to {u8,i16}) |
| `untyped_float` | untyped floats to {f32,f64}/{f16,f64}/{int,f64}, complex |
| `float_typed` | typed f16/f32/f64 variables and typed constants `f32(1)` |
| `distinct_typed` | distinct int/i32/u64/f64/string vs plain, typed variables |
| `distinct_untyped` | untyped literal to distinct-over-default vs wider/cross-family member |
| `enum` | enum (default/u8/i64 backing) vs plain integer, typed vars + `.C` selector |
| `string_family` | string/cstring/[]byte: literal picks string, typed vars pick theirs |
| `ptr_value` | int vs ^int vs ^^int |
| `nil` | deterministic nil winners: ptr/slice/cstring/rawptr/any/map/proc vs string, ^int vs int, union vs int |
| `arrays` | [2]int/[3]int typed + literals, [2]int/[2]f64 typed, named `[3]u8` |
| `structs` | same-shape named structs (typed), different-field structs (keyed literals) |
| `proc_arg` | procedure-typed parameters, named proc values |
| `variadic` | fixed vs variadic, exact vs variadic tail, ..int vs ..f64 elements |
| `defaults` | exact-arity vs defaulted sibling; fewer-synthesised-defaults precedence |
| `any_union` | int vs any, int vs union{int,string}, string vs any |
| `bool_rune` | bool vs int, rune vs int (char literals), bool vs b32 |
| `slice_dynamic` | []int vs [dynamic]int typed variables |
| `matrix` | matrix[2,2]f64 vs matrix[3,3]f64 |
| `multiarg` | (i32,f64) vs (f64,i32) with a typed first/second argument; (int,string) vs (string,int) |
| `named_args` | named arguments selecting by parameter name |
| `using` | struct with a `using` field vs the promoted field type |
| `bitset` | bit_set enum vs int, `{}`-style set literals |
| `empty_literal` | bare `{}` with exactly one arity-viable candidate |
| `poly_scalar` | `proc($T: typeid, x: T)` with `when T == ...` and `switch typeid_of(T)` tags |
| `poly_array_slice` | `[$N]$T` (typed, named `[4]u8`, f64), `[]$T`, `map[$K]$V` |
| `poly_group` | plain vs generic, value-poly `$x` vs plain, `$T: typeid` vs value member, `[$N]$T` vs `[3]int` |
| `poly_constraint` | `$T: typeid/[]$E` vs `$T: typeid/[dynamic]$E` container constraints |
| `nested_generic` | generic calling a group; generic proc value adapting to proc-typed group members |
| `spread_multi` | spread arguments into variadic members; multi-return call into a group |

Reject battery (25 families, one per shape): ambiguous untyped
constants ({i32,u32}, {i8,i64}, {f16,f32}, {f32,f64} with `1`), ambiguous
nil pairs, typed-i64-to-{i32,u32}, no-match calls, identical-struct and
same-member enum selector ambiguity, return-only and duplicate-signature
group members, distinct-vs-plain untyped ties (int/float/string),
ambiguous bare `{}`, multi-arg cross ties, overflowing single-candidate
constants, untyped literal to a single enum parameter,
same-signature defaulted members, and `switch T` over a `$T: typeid`
parameter.

## Divergences found and fixed

All in `src/sema/sema.odin` group scoring / coercion; minimized sources
below (each also has an e2e case in `tests/e2e.sh`).

1. **Distinct type vs its plain base for untyped literals.** The
   reference cannot separate `int` from `distinct int` for the literal
   `5` (ambiguous), yet the distinct member beats a wider `i64` member.
   odinc scored the plain type exact (0) and the distinct type 1, so it
   silently picked plain.  Fix: an untyped literal (decided from the AST
   form, so typed constants `K :: int(5)` keep exact-type scoring)
   scores 0 against a distinct type over its default type.

   ```odin
   MyInt :: distinct int
   fa :: proc(x: MyInt) -> int { return int(x) }
   fb :: proc(x: int) -> int { return x }
   g :: proc{fa, fb}
   main :: proc() { return g(5) }   // reference: ambiguous; odinc: fb
   ```

2. **Untyped integer constants bound to enum parameters.** The
   reference rejects `f(2)` for `proc(x: E)`, `e: E = 2` and
   `return 2` from an E-returning proc (integer literals and character
   literals alike).  odinc accepted all three (an enum's kind is its
   backing integer kind) and, in groups, tied the enum member with the
   backing-integer member.  Fix: enum (after stripping distincts)
   targets are not viable for integer/negative/char literals in
   `arg_compat_score`, and `coerce_expr` no longer coerces integer
   constants to enum types (including boxing into an enum union
   variant).  `group(2)` over {E(enum u8), u8} now picks u8 like the
   reference.

3. **Bare `{}` privileged its first-converted candidate.** `{}` is the
   zero value of every type, so the reference reports every pair of
   viable members ambiguous ({S, []int}, {string, int}, {[2]int,
   []int}...).  odinc materialized the checked argument against the
   first candidate its brace retry accepted and scored that candidate
   exact.  Fix: in group scoring a bare empty literal (AST
   `Set_Literal`, no name/type) scores 1 for every candidate, so other
   arguments or arity must decide.

4. **nil to cstring ranked with string.** The reference ties cstring
   with the pointer family for nil and ranks it above string
   (`nil` over {cstring, ^int} is ambiguous; over {cstring, string}
   picks cstring).  odinc scored cstring 2 (with string) and pointer
   1.  Fix: cstring nil score 1, string stays 2.

5. **Template-group ranking depended on member order.** A
   `$T: typeid` member consuming a type argument must outrank an
   equally ranked `proc(x: $T)` member that inferred its type as
   `typeid`, in either declaration order; odinc kept the first viable
   template.

   ```odin
   v :: proc(x: $T) -> int { return 2 }
   t :: proc($T: typeid) -> int { return 1 }
   g :: proc{v, t}
   main :: proc() { return g(int) }  // reference: t; odinc: v
   ```

6. **`switch T` over a `$T: typeid` parameter was accepted.** The
   reference rejects it ("'T' is not an expression but a type");
   `typeid_of(T)` is the accepted form.  odinc treated the parameter
   name as a typeid value.  Fix: a switch tag that is a bare identifier
   naming a substituted polymorphic type parameter (and no local) is
   rejected at the switch site.

## Documented divergences (odinc extensions / accepted gaps)

- **Same-name overloads.** `f :: proc...` declared twice is an odinc
  extension (documented in README since the first overload work); the
  reference rejects the redeclaration.  The generator only emits the
  reference's group form `g :: proc{...}`, so this never enters the
  differential.  Not changed: existing e2e cases
  (`procedure_overloads`, `overload_ambiguous`, ...) pin the extension.
- **`#run`.** The reference checkout used for the sweep
  (`fbea30ba6`) rejects `#run` as an unknown directive; odinc retains
  it as an extension (existing `run_*` e2e cases).  `#run` group
  selection therefore cannot be differentially tested against this
  oracle and is not generated.
## Sweep results

Recorded with the fixes above (direct == SSA == oracle on every seed;
reject battery compares accept/reject only):

- accept: 400 seeds from 0 — 400 clean, 0 diverged, 0 invalid.
- reject: 250 seeds from 0 — 250 clean (oracle rejects, odinc rejects),
  0 diverged, 0 invalid.
