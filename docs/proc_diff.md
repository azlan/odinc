# Procedure-value differential (`tools/proc_diff_gen.py`)

Deterministic differential over procedure values: proc literals and
named procs stored in variables, aggregates and maps, passed as
callbacks, returned, copied, compared and called back out.  Every
program prints only observable values - call results built from
globals, global counters, and equality/nil booleans between procedure
values (never addresses except through those booleans).  The harness
compares `-backend:direct` (odinc), `-backend:ssa` (odinc) and the
official compiler on stdout + exit code:

    tools/proc_diff_gen.py --sweep 0 --count 400 --jobs 2 \
        --oracle /home/server/code/Odin/odin
    tools/proc_diff_gen.py --minimize prog.odin

Each seed is a splitmix64 PRNG stream (no Python `random`); a program
is 7-10 independent `// op` blocks in `main` over a fixed header of
named procs and callback helpers (apply/map/filter/reduce/sort
shapes).  Oracle checkout for the recorded sweep:
`dev-2026-12:fbea30ba6`.

Classification: direct/SSA disagreement (or one backend failing to
build) is DIVERGE; both odinc backends agreeing against the oracle is
ORACLE-DIFF; no compiler accepting the program is INVALID.

## Shape families (45 ops)

Each family was probed against the oracle before generation; only
oracle-accepted deterministic shapes are generated.

| family | shapes |
|---|---|
| `lit_var` / `named_to_var` / `lit_immediate` | proc literals assigned to typed variables (typed and inferred), named procs assigned to vars, immediate `(proc...)(x)` calls, copies |
| `struct_field_lit` / `struct_ptr_field` / `struct_array_fields` | proc-typed struct fields initialized from literals/named, mutated (directly and through a pointer) then called; arrays of such structs folded in a loop |
| `array_lits` / `array_named_mutate` | `[3]proc` arrays of literals and named procs, calls by computed index, element reassignment |
| `slice_lits` / `slice_copy_mutate` | `[]proc` slice literals, element calls and mutation; slice copies share the backing (mutation through the copy observed through the original) |
| `map_assign_call` / `map_literal` | `map[string]proc` built by assignment and by literal (`#+feature dynamic-literals`), calls by computed key, missing-key `== nil` probe, map copy mutation |
| `enum_array` | `[E]proc` enum-indexed arrays, called through a variable enum |
| `callback_concrete` / `callback_poly` | `apply_int(x, f)` and polymorphic `poly_apply(x: $T, f: proc(T) -> T)` with int/string callbacks, named and literal |
| `map_shape` / `filter_shape` / `reduce_shape` | sum-with, count-if and reduce helpers driven by literal callbacks that touch globals in loop order |
| `sort_cmp_lit` / `sort_cmp_named` | deterministic bubble sort of small arrays with a counting comparator (literal and named) |
| `returning_proc_named` / `returning_proc_lit` | procs returning named procs and proc literals; stored, copied and immediately called results |
| `table_from_call` | arrays/slices of procs returned from helpers, called by index including directly on the returned temporary |
| `recursive_global` / `recursive_named_var` | a global proc variable whose literal recurses through the global; named recursive procs (`fib`, `fact`) copied into local vars |
| `equality_copies` / `equality_named` | `==`/`!=` between copies of one value (true), distinct literals with identical bodies (false), named-vs-named and named-vs-copy |
| `nil_zero_reassign` | zero proc value `== nil`, assignment of literal/`nil`/named in sequence |
| `copies_chain` | copy-of-copy chains with a middle reassignment; equality probes after |
| `contextless_var` | `proc "contextless"` variables, literals, copies, contextless named procs, passed to contextful and contextless appliers |
| `context_user` | contextful literals reading `context.user_index`, called directly and through a helper, before/after changing it |
| `multi_return` | proc values returning `(int, int)` |
| `variadic_value` | variadic proc values called with arguments and with a slice spread |
| `explicit_nil_param` | `nil` and zero proc values passed to a helper that nil-checks its callback |
| `union_proc` | proc values boxed in a union with an `int` variant, extracted by type switch, then replaced by the int |
| `distinct_proc` | `distinct proc(int) -> int` values called directly and converted to the plain proc type |
| `group_callback` | a proc group used as a callback argument and assigned to an exactly-typed proc variable (the oracle accepts both when one member matches) |
| `generic_named_value` | a polymorphic named proc assigned to a concrete proc variable, called directly, passed to a concrete applier and to a polymorphic applier |
| `defer_proc` | a proc variable called from a deferred `fmt.println` after reassignment |
| `callback_mutates_global` | callbacks that mutate globals, observed after the applying helper returns |
| `nested_callback` | literals whose body calls another applier/callback |
| `proc_arg_reassign_seq` | named -> literal -> named reassignment sequence on one variable |
| `aggregate_equality` | struct values containing proc fields compared whole, before/after a field reassignment |
| `map_key_proc` | proc values as map keys, looked up by copy and by the named proc |
| `any_proc` | a proc value boxed in `any` and recovered by type assertion |

## Oracle rejects (probed, not generated)

- **Cross-contextless assignment.** Assigning a `proc "contextless"`
  value to a `proc(...)` variable (and vice versa) is rejected by the
  oracle in every position tried: variable assignment, procedure
  argument, return, struct-literal field and union boxing
  ("calling conventions differ").  odinc formerly accepted these and
  the value then miscompiled when called through the mismatched type
  (garbage results).  Fixed with the `same_proc_signature` contextless
  check below; the generator never emits cross-contextless shapes.
- **Bare group values.** `fmt.println(g)` for a proc group is rejected
  by both compilers; a group is only used as a value where the target
  type selects exactly one member.
- **Local self-recursion in an initializer.** `f := proc(...) { f() }`
  is rejected by both (the name is not in scope in its own
  initializer); recursion goes through a global variable instead.
- **Calling a nil proc value** is undefined behavior: the oracle
  exits 0 silently, odinc segfaults.  Never generated (nil values are
  only compared or nil-checked).
- **`f := poly_proc` with no declared type** is rejected by the oracle
  ("non-specialized polymorphic type"); odinc accepts it as an
  extension.  The generator only binds generic procs to concrete proc
  types.  Likewise a mutable proc local passed to a `$f` polymorphic
  parameter is rejected by the oracle while odinc's alias bookkeeping
  accepts it - a known acceptance gap, not generated.
- **Returning a slice literal of procs** from a helper is rejected by
  the oracle (stack memory); the generator returns a slice of a
  global backing array instead.
- Map literals need `#+feature dynamic-literals` (both compilers
  reject them without it); the header sets the flag.

## Divergences found and fixed

1. **Reassigned proc locals kept calling their initializer.** A local
   initialized from a named proc or proc literal was entered in
   `proc_aliases`, and calls through it were rewritten to direct calls
   to the initializer proc, ignoring every later assignment - in
   straight-line code, on loop back-edges (assignment later in the
   body), in branches, and for writes through `&local`.  Value loads
   (passing the variable, comparing it) were correct; only direct
   calls were stale.  Both backends agreed, so this was an
   ORACLE-DIFF in the sweep classification.

   ```odin
   add1 :: proc(x: int) -> int { return x + 1 }
   neg  :: proc(x: int) -> int { return -x }
   main :: proc() {
       f: proc(int) -> int = add1
       f = neg
       f(10)   // odinc: 11 (add1); oracle: -10
   }
   ```

   Fix (`src/sema/sema.odin`): a flow-insensitive scan of the
   enclosing body collects every `Var_Decl` local that is assigned or
   has its address taken anywhere in the body (branches, loops and
   defer bodies included; nested proc bodies are separate AST procs
   and cannot touch these locals).  Such locals never enter
   `proc_aliases`, so calls load the variable.  E2E twins:
   `proc_var_reassigned_direct_call`,
   `proc_var_reassigned_loop_and_address`,
   `proc_var_reassigned_generic_value` (each direct + SSA).

2. **Contextless/contextful proc values were interchangeable.**
   `same_proc_signature` (and the covariance path in
   `proc_assignable`) ignored `is_contextless`, so a contextless proc
   assigned to a contextful proc type compiled and then produced
   garbage when called through the mismatched type in positions other
   than an aliased direct call.  The reference rejects all of these
   ("calling conventions differ").  Fix: both helpers now require
   equal contextless-ness, which also gates group-as-value member
   selection, global proc initializers and union variant matching.

## Sweep results

Recorded with both fixes above (direct == SSA == oracle on every seed):

- accept: 400 seeds from 0 — 400 clean, 0 diverged, 0 oracle-diff,
  0 invalid, 0 timeout.
- Before the alias fix, seed 0 already diverged from the oracle on
  `proc_arg_reassign_seq` (both odinc backends kept calling the
  initializer); before the contextless fix the probe battery showed
  garbage results for escaped cross-convention values.

