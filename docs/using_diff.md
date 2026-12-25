# `using` name-resolution differential sweep (`tools/using_diff_gen.py`)

A deterministic program generator plus differential harness for `using`
scope resolution: which binding wins when a name is provided by a local,
a parameter, a named result, a struct field through `using`, an enum
member, a package declaration, or a global. Each seed produces exactly
one Odin program (a local splitmix64 PRNG) whose printed values carry a
distinct value per candidate binding, in the value sweep. The sweep
builds every program with `-backend:direct` and `-backend:ssa`
(`ODINC_NO_CACHE=1`) and, with `--oracle`, with the official compiler;
it compares stdout and exit code (value battery) or accept/reject
(reject battery), classifying seeds clean / DIVERGE (odinc backends
disagree) / ORACLE-DIFF (odinc backends agree, oracle differs) /
INVALID / TIMEOUT. `--minimize` removes `// op` blocks while any
disagreement persists.

## Usage

```sh
python3 tools/using_diff_gen.py --seed 7                 # print one program
python3 tools/using_diff_gen.py --seed 7 --battery reject
python3 tools/using_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --oracle /home/server/code/Odin/odin                 # value sweep
python3 tools/using_diff_gen.py --sweep 0 --count 98 --battery reject \
    --jobs 2 --oracle /home/server/code/Odin/odin        # reject battery
python3 tools/using_diff_gen.py --minimize p.odin        # ddmin a divergence
```

## Reference semantics (probed against oracle `fbea30ba6`)

From `check_stmt.cpp` (`check_using_stmt_entity`, `scope_insert_with_name`)
and verified family by family:

- A `using` statement or `using` parameter requires
  `#+feature using-stmt` in its file; `using x := expr` declarations and
  `using` struct fields are not gated.
- The operand must be an entity: an identifier or a selector
  (`o.inner`, `s[1].inner`, `time.Month`). `&p`, `*q`, `s[1]`, `m[k]`,
  call results and literals are rejected.
- Accepted entities: a struct/`^struct` variable (fields inserted,
  including promoted through `using` fields), an enum type (members
  inserted), an import name (exported declarations inserted).
  Constants, procedures, procedure groups, `nil`, non-enum types,
  unions and non-struct variables are rejected.
- Insertions go into the current scope and collide with any binding
  already in that scope (locals, earlier usings) and with declarations
  made later in the same scope; inserting into the body scope also
  collides with named results. Re-inserting the *same* entity (the
  same enum or package twice) is idempotent, but using the same
  variable twice collides (fresh using-variables each time).
- Bindings in inner scopes shadow outer ones regardless of kind, so a
  `using` in a nested block shadows an outer local/parameter, and a
  local in a nested block shadows an outer using. Uses before the
  `using` in a scope resolve to outer bindings.

## Coverage

Value battery (56 op kinds, 6-9 per program): struct variable usings
(read/write/compound/address-of, through `^T` locals and globals,
globals), nested selector and double usings, promotion through
`using` fields (one and two levels), block/if/for/switch/when/defer
scope entry and expiry, inner-block shadowing in both directions,
parameter-vs-field, `using` parameters (value/pointer/two disjoint/
polymorphic), named-result inner shadowing, enum usings (values,
exhaustive switches, global-const and local shadowing both ways, two
enums nested, using twice), package usings (bare procs/constants/
globals, import alias, `time.Month` by selector, a type name in a
local declaration, inner-block shadowing, shadowing a file procedure,
using twice), union variant using in an exhaustive type switch,
for-&/for-value loop usings, slice/map elements copied to variables,
`using v := expr` (including call results), proc-typed fields called
unqualified against a same-named global proc, use-before-using against
a global, distinct/anonymous structs.

Reject battery (48 templates): no-feature statements/parameters,
non-entity operands, and every same-layer collision family (local
before/after, two overlapping usings, comma-list collision, named
result in body, parameter collisions, local constants colliding with
usings/results, enum and import collisions), constant/procedure/
group/type/union/primitive/slice operands, blank identifier, file
scope using, use after scope exit, use before using, switch-variable
assignment (direct and through using).

## Results

- Value sweep `0..399` (400 seeds, jobs 2, `--oracle`, 2026-12-25):
  **400 clean, 0 diverged, 0 oracle-diff, 0 invalid, 0 timeout** -
  direct, SSA and the oracle agree on stdout and exit code for every
  seed. (The first chunked run was interrupted by the harness timeout
  after seed 188 with no failure reports; seeds 189-399 and a re-run of
  180-188 completed the range.)
- Reject battery `0..48` (49 seeds covering all 48 templates):
  **49 clean** - every template is rejected by direct, SSA and the
  oracle alike.
- The 20-seed bring-up sweep found items 9 (using-decl base), 10
  (switch-var mutability) and the generator-side shapes for the
  immutable switch variable; the bit-field op was removed from the
  value battery for the pre-existing SSA bug below.
- Full suite (`tests/run.sh`, this branch): unit packages pass except
  the pre-existing `llvm.test_emit_llvm_scalar_corpus`; e2e 1823 ok /
  5 failed - three `expect_reject` needle-quoting bugs in the new cases
  (fixed and verified individually), the pre-existing
  `soa_using_columns_and_split_sizes` case missing the feature tag its
  using parameter now requires (fixed), and the load-flaky
  `check_bst_under_150ms` gate (1067 ms under parallel-suite load in
  the suite; standalone best-of-5 ~150 ms, identical to the main
  checkout's binary under the same load - no regression).

## Divergences found and fixed

All minimized from the probe families behind the generator; each has
e2e twins (`build_and_run`/`build_and_run_ssa`) or `expect_reject`
cases in `tests/e2e.sh`.

1. **Flat lookup order** (value): locals of every layer were searched
   before usings of every layer, so an outer local/parameter/named
   result beat an inner block's `using` field, and a bare call found a
   global procedure before a using field. Resolution is now layered
   per scope (locals, entity usings, struct usings per layer) for
   identifiers and bare callees. E.g. `x := 111; { using p; x }` printed
   the local instead of `p.x`.
2. **Feature gate missing**: `using` statements and `using` parameters
   were accepted without `#+feature using-stmt`. The bit is carried on
   the lowered statement/parameter (`ast.Stmt.using_ok`,
   `ast.Param.using_ok`, from parser2 feature flags, incl. lazy bodies).
3. **Non-entity operands accepted**: `using &p`, `using *q`,
   `using s[1]`, `using make_p()` were accepted. Operands are now
   restricted to identifiers/selectors, blank rejected explicitly.
4. **Same-layer collisions not diagnosed**: local declared before or
   after a `using` of the same name, two overlapping usings, using a
   struct whose field matches the variable's own name, promoted-field
   collisions, named-result collisions in the body layer, and local
   constant declarations colliding with any of these were accepted
   (last binding silently won). Insertions and declarations now check
   the current layer.
5. **Comma lists dropped**: only the first operand of
   `using a, b` was lowered. All operands are kept and checked in order.
6. **Enum and package usings missing**: `using E`, `using time.Month`,
   `using fmt` and import aliases were rejected. Enum members and
   exported package declarations are now layered entity bindings
   (idempotent for the same source entity); the loader marks
   `using <alias>` operands with the package prefix and records the
   exported members, and the reachability pass marks a using'd
   package's procedures needed so their signatures register with the
   transitive closure (bare references are invisible to the name walk).
   A plain type name in a local declaration resolves through an
   imported type entity (`using time` then `m: Month`).
7. **`using` of constants accepted**: `using g` for a struct constant
   (global or local) now rejects like the reference.
8. **`using` parameters unchecked**: collisions with explicit
   parameters, other using parameters and named results were accepted
   (the last using parameter won); the promoted names are now checked
   against the procedure scope.
9. **`using w := s` bound the initializer**: bare field writes went to
   `s`; the reference binds the new variable `w` (a copy), so
   `using w := s; x = 99` leaves `s.x` unchanged.
10. **Type-switch variables were mutable**: `v.x = 88` (and through
    `using v`) was accepted; bound switch variables are now immutable
    unless the `&` form is used, like loop variables.
11. **SOA statement using rejected**: `using` of an `#soa[]P` value was
    rejected by the gate; it is accepted now (see the pre-existing
    direct-backend SOA note below).

## Pre-existing divergences documented, not fixed

Found while probing; each reproduces without any `using` (except where
noted) and is excluded from the generator's shapes:

- **SSA bit-field member reads** return the whole storage word masked
  by the wrong member (e.g. `s.a.y` reads as `s.a.x`'s bits). Plain
  selectors reproduce it on SSA; direct and the oracle agree. The
  generator's bit-field op was removed for this reason.
- **Direct-backend `#soa[]P` column slices** have a garbage length
  (`s.x` prints unbounded): `s.x` plain selector reproduces it;
  SSA prints correctly. Statement/parameter `#soa` usings therefore
  diverge on direct only when a column slice is printed.
- **Switch exhaustiveness leniency**: odinc accepts non-exhaustive
  enum/union switches that the oracle rejects (`#partial` required),
  with or without a default case.
- **Nil pointer field read in `any` context**: the oracle prints
  `<nil>` for `fmt.println(p.x)` with `p` nil (plain selector too);
  odinc's binary faults on the load.
- **`type_of` of a using-bound name**: the oracle rejects
  `type_of(x)` for a field/member bound through `using`; odinc accepts
  and prints the type.
- **`*q` assignment syntax**: odinc accepts `*q = v` as a dereference
  assignment; the oracle rejects the syntax.
