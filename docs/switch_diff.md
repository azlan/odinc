# Switch differential (`tools/switch_diff_gen.py`)

Deterministic differential over Odin `switch`: tagged, tagless, type and
`#partial` switches whose tag expressions, case expressions and interval
bounds carry probe counters (`GT` theirs tag calls, `GC` theirs case
calls). Every program prints only matched-case labels and observable
counter values, so a backend that re-evaluates the tag, evaluates case or
bound expressions out of order, or fails to short-circuit diverges in the
output. The harness compares `-backend:direct` (odinc), `-backend:ssa`
(odinc) and the official compiler on stdout + exit code:

    tools/switch_diff_gen.py --sweep 0 --count 400 --jobs 2 \
        --oracle /home/server/code/Odin/odin
    tools/switch_diff_gen.py --reject-battery --oracle /home/server/code/Odin/odin
    tools/switch_diff_gen.py --minimize prog.odin

Each seed is a splitmix64 PRNG stream (no Python `random`); a program is
9-12 independent `// op` blocks in `main` over a fixed header of probe
procs and helpers. Oracle checkout for the recorded sweep:
`dev-2026-12:fbea30ba6`.

Classification: direct/SSA disagreement (or one backend failing to build)
is DIVERGE; both odinc backends agreeing against the oracle is
ORACLE-DIFF; no compiler accepting the program is INVALID.

## Shape families (44 ops)

Each family was probed against the oracle before generation; only
oracle-accepted deterministic shapes are generated.

| family | shapes |
|---|---|
| `int_tag_sideeffect` / `int_case_order` / `int_multi_value` | probe-counted tag and multi-value cases in shuffled order, match at first/middle/last/none, `GT` proves single tag evaluation |
| `tag_mutated_by_case` | the tag is a global a case probe overwrites (`switch GV { case setter(..) }`): proves the tag is snapshotted once |
| `narrow_tags` | `u8`/`i8`/`i64`/`u32` tags at extremes (255, -128, ±5e9) with literal cases |
| `enum_switch` / `enum_partial_and_neg` / `enum_range` | exhaustive `Color`/`Gap` switches via a counted tag proc, `#partial` gap enum, negative-member enum, implicit selectors, enum interval cases covering members by value |
| `string_tag` / `cstring_tag` / `string16_tags` | counted string/cstring tags and case probes, the empty string, `string16`/`cstring16` equality and a `string16` interval |
| `bool_tag` | counted bool tags with probe cases, `distinct bool`, `b32` tags |
| `rune_tag` | rune tags and cases incl. `'é'` and `'\n'` |
| `float_tag` | `f64` probes, `f32`, runtime NaN tag (matches nothing, not even itself), `-0.0 == 0.0` |
| `typeid_tag` | `switch typeid_of(T)` over five types in shuffled case order |
| `distinct_tags` | `distinct int`/`distinct string` tags with typed and untyped-literal cases |
| `bitset_tag` | `bit_set[Color]` tags: single, pair, empty and full sets |
| `proc_ptr_tags` | proc-value, pointer (incl. `nil`) and `i128`/`u128` tags |
| `complex_quat_tags` | `complex128`/`complex64` and `quaternion64/128/256` equality tags, a NaN-component complex tag |
| `range_int_sideeffect` | interval cases with counted bounds, inclusive and half-open, plus a mixed `case 40, 1..<4, 20:` list |
| `range_string_sideeffect` / `range_cstring_float` / `range_enum_rune` | counted string/cstring/float/rune interval bounds; `GC` proves both bounds evaluate even when the first excludes the tag |
| `default_positions` | default first/middle/last, hit and miss |
| `empty_switch_cases` | empty switch, empty case bodies, fallthrough into an empty case |
| `fallthrough_chain` | 1→2→3→default chains, fallthrough out of the default clause, fallthrough in the last case |
| `fallthrough_block_when` | trailing fallthrough nested in a bare block and in `when true`/`when false` |
| `nested_switch` | inner switch with its own fallthrough and `break` |
| `init_stmt` | `switch v := f(); v`, `switch x = v; x`, and init with a tagless condition |
| `tagless_switch` | counted bool conditions, short-circuit count |
| `break_continue_loop` | `continue`/`break` inside a switch inside a loop |
| `labeled_breaks` | labeled switch broken from a nested loop; labeled loop broken from a switch |
| `defer_in_case` | defers inside cases (run at case end, also across a fallthrough) |
| `return_in_case_helper` | `return`/`break` inside switch cases of a helper proc |
| `type_switch_union` | union bindings for every variant plus the zero (nil) union with `case nil` |
| `type_switch_partial` | `#partial` union type switch with a default binding |
| `type_switch_multi` | one case listing two variants; the binding prints the union value |
| `type_switch_any` | `any` holding int/string/bool/struct/distinct/float/nil; `case nil` binding `== nil` |
| `type_switch_ref` | `switch &v in u` mutating the stored variant through the reference binding |
| `type_switch_bases` | type switches on a call temporary, a plain local, `p^`, and a struct field |
| `union_value_switch` | tagged (non-type) switch on a union value, `case U(42):`, `case nil:` |
| `poly_switches` | polymorphic procs switching on a `$T` value (int, string, enum, rune instantiations) |
| `switch_in_if` | switches in both arms of an if/else |
| `case_value_exprs` | case values `1+1`, untyped consts `K1`/`K2`, and a variable |

## Divergences found and fixed

Probing compared the oracle against both odinc backends per shape; the
oracle checkout above is the reference. Fixed items are covered by direct
+ SSA e2e twins (`switch_*` in `tests/e2e.sh`) or `expect_reject` cases, and
by the reject battery.

1. **Interval bounds were short-circuited.** A failing lower bound skipped
   the upper-bound expression in both backends (string/cstring intervals
   in the direct backend too); the reference evaluates both bounds of
   every interval case unconditionally (`GC` differed: 3 vs the oracle's
   4).

   ```odin
   switch 2 {
   case pb(5) ..< pb(9): ...   // pb(9) ran in the oracle, not in odinc
   case pb(1) ..< pb(3): ...
   }
   ```

   Fix: both bounds evaluate into temps before either compare (direct
   int/string/cstring; SSA evaluates both in the entry block). E2E:
   `switch_range_bounds_eval_order`, `switch_string_range_bounds_order`
   (direct + SSA).

2. **Float interval cases were broken both ways.** The direct backend
   compared float bits as integers against a garbage register (always
   default); SSA lowered `icmp` on a float and panicked in the encoder
   (`ssa_encode.odin: invalid GP operand`) instead of falling back. The
   oracle accepts float intervals. Fix: parity-aware `ucomiss/ucomisd`
   compares in direct; `lower_binary` float compares in SSA. E2E:
   `switch_float_range_and_nan`.

3. **NaN matched the first float case in the direct backend.** `ucomiss`
   sets ZF on unordered compares, so a NaN tag took the `.E` jump:

   ```odin
   x := 0.0 / 0.0  // runtime NaN: odinc printed the 1.5 case, oracle: default
   switch x { case 1.5: ...; case: ... }
   ```

   Fix: parity (`jp`) fails the match before the equality jump, in float
   equality and interval compares. Covered by the same e2e twin.

4. **Complex/quaternion tags were rejected.** Sema's tag-kind list omitted
   them while the oracle accepts equality switches on `complex64/128`
   and `quaternion64/128/256` (a NaN component never matches). Fix:
   accept the kinds in sema and compare componentwise with parity-aware
   float compares in the direct backend (SSA's `lower_binary` equality
   already handled them once sema let them through). E2E:
   `switch_complex_quaternion_tags`.

5. **`fallthrough` placement was unenforced, and the backends disagreed.**
   Mid-case, nested-in-`if` and in-a-`defer` fallthroughs are illegal in
   the reference; odinc accepted them and the direct backend ignored the
   nested ones while SSA honored them (three different outputs). Type
   switches reject `fallthrough` outright in the reference; odinc
   accepted and honored it. Conversely a trailing fallthrough nested in
   a bare block or a `when` branch is legal and honored by the oracle and
   SSA, but the direct backend's top-level scan missed it. Fix: sema
   validates fallthrough position per case clause (tail only, through
   blocks/`when`; never in a type switch; no label) and computes
   `has_fallthrough` by scanning the checked tail through blocks. E2E:
   `switch_fallthrough_block_tail`; rejects:
   `switch_fallthrough_mid_case`, `switch_fallthrough_nested_if`,
   `switch_fallthrough_type_switch`.

6. **Enum/union exhaustiveness and `#partial` domains were unchecked.**
   Parser2 lowering dropped `is_partial`, so a non-partial enum switch
   missing members (even with a `default` — a default does not count) and
   a union type switch missing variants compiled and ran, and
   `#partial` was accepted on ints, bools, tagless switches and `any`
   type switches. The reference rejects all of these. Fix: thread
   `is_partial` through `ast.Stmt`; sema enforces the domains (`#partial`
   only on enum switches and union type switches) and exhaustiveness
   (only constant cases cover; enum ranges expand over their interval;
   non-constant bounds cover nothing). Rejects:
   `switch_enum_missing_case`, `switch_enum_missing_with_default`,
   `switch_union_missing_variant`, `switch_partial_on_int`,
   `switch_partial_on_any`; accept twin `switch_enum_range_exhaustive`.

7. **Duplicate interval bounds escaped the seen-set.** Ranges added no
   keys, so `case 1..<5:` followed by `case 1..<9:` (duplicate lower
   bound) and an enum member case inside an earlier enum range were
   accepted. Fix: range bounds enter the duplicate set (both bounds when
   inclusive; enum ranges expand). Reject: `switch_duplicate_range_lo`.

8. **Untyped constants converted to enum tags.** `case 2:`, `case K:`
   (`K :: 2`), `case 1+1:` and `case int(2):` on an enum switch were
   accepted and matched by value; the reference cannot convert untyped
   (or plain `int`) values to an enum type ("Cannot convert untyped value
   '2' to 'Gap'"). Fix: the const-int exemption in the switch case check
   no longer applies to enum tags (typed enum conversions still work and
   cover exhaustiveness). Reject: `switch_enum_untyped_int_case`.

9. **Distinct-stripped case types compared equal.** `case Color.Green:`
   on a `distinct Color` tag (and vice versa), a plain `int`/`string`
   variable on a distinct tag, and typed constants of the base type were
   accepted via the generic coerce; the reference reports comparison
   type mismatches. Untyped literals and untyped consts still convert to
   distinct tags. Fix: sema rejects base-typed case values on distinct
   enum tags outright, and on other distinct tags when the value is not
   an untyped constant (variables, conversions, typed consts). Reject:
   `switch_distinct_case_mismatch`.

10. **Interval cases on unordered tags were accepted with garbage
    results** (bool ranges compared as integers; complex ranges hit the
    tag-kind rejection for the wrong reason). The reference rejects
    interval cases on unordered types. Fix: sema diagnoses
    "Unordered type ..., is invalid for an interval expression" for
    range cases whose tag is not an integer, float, string, cstring,
    pointer or enum type. Reject: `switch_bool_range_case`.

11. **Plain `..` infix ranges were accepted in switch cases.** The
    official parser rejects `..` ("did you mean '..<' or '..='?"); odinc
    already diagnosed it for `for` ranges but switch-case (and other
    infix) ranges slipped through `lower_binary`. Fix: diagnose it
    there. Reject: `switch_plain_dotdot_range`.

12. **Constant-evaluated switch intervals never matched.** In odinc's
    const-proc extension (`X :: f()`), float and string interval cases
    computed the default arm, and complex const equality ignored the
    imaginary components. Fix: `const_exec` switch compares interval
    bounds with a const ordering helper (ints incl. 128-bit, floats,
    strings; NaN never matches), and const equality includes every
    component. (The oracle rejects the const-proc form itself; see
    below.)

## Documented oracle oddities and odinc extensions (not fixed)

- **Switch is statement-only in both compilers.** `x := switch ...`,
  `return switch ...` and switch-as-argument are syntax errors in the
  oracle and in odinc; the battery pins the agreement. (The sweep brief's
  "switch-as-expression" premise does not exist in this oracle version.)
- **`#partial` exhaustiveness is value-based in the oracle:** a default
  clause does not cover missing enum members or union variants, and
  non-constant case values (probe calls, variable bounds) cover nothing.
  odinc now matches (fixed item 6).
- **`switch $T` on polymorphic type parameters.** `proc($T: type)` with
  `switch $T`, and `proc(x: $T)` with `switch $T`, are accepted by odinc
  (both backends agree) and rejected by the oracle ("Expected a constant
  value for this polymorphic name parameter" / "'$T' is not a type").
  Battery entries `switch_dollar_type_param`,
  `switch_dollar_value_param` (expect `odinc-accepts`).
- **Constant proc calls in declarations.** `X :: f()` for a contextless
  `f` and `#run f()` in value position const-evaluate in odinc; the
  oracle rejects both ("not a compile-time known constant" / syntax
  error). Battery entries `const_proc_call_decl`, `run_directive_decl`.
  The const-evaluator's switch results still had to be correct for
  odinc's own semantics (fixed item 12).
- **Pointer interval cases are address-ordered** in the oracle (locals'
   addresses decide), so they are not generated (nondeterministic across
   layouts); sema still treats pointer tags as ordered, like the
   reference.
- **`f16` tags** work in both backends (equality and intervals probed);
  no divergence.
- **Case expressions calling procs with defers are accepted** by both
  compilers (the deferred-processing restriction does not apply to a
  call inside the case proc's own frame); not generated.

## Reject battery

`--reject-battery` builds 42 snippets with direct, SSA and the oracle and
compares accept/reject only: 38 must reject everywhere (exhaustiveness,
`#partial` domains, fallthrough placement, duplicates incl. ranges,
unordered intervals, plain `..`, switch-expression syntax, type cases in
plain switches, struct tags, multiple defaults, enum/distinct case type
rules) and 4 are the documented odinc extensions above. Recorded result:
0 mismatches.

## Sweep results

Recorded with all fixes above (direct == SSA == oracle on every seed):

- accept: 400 seeds from 0 — 400 clean, 0 diverged, 0 oracle-diff,
  0 invalid, 0 timeout.
- reject battery: 42 entries — 38 reject everywhere, 4 documented
  odinc extensions accepted by both odinc backends and rejected by the
  oracle.

Before the fixes, the probe families behind items 1-11 each produced a
direct/SSA/oracle disagreement (e.g. seed shapes for mid-case
fallthrough printed three different outputs across the three compilers).
