# Global initialization differential

`tools/global_init_diff_gen.py` generates deterministic programs
(splitmix64 seed) that print an initialization trace and the values of
their globals, and compares odinc's direct backend, odinc's SSA
backend and the official compiler (oracle) on stdout and exit code.
A separate battery compares accept/reject only for shapes the oracle
refuses.

```
tools/global_init_diff_gen.py --seed 7
tools/global_init_diff_gen.py --sweep 0 --count 400 --jobs 2 --oracle /home/server/code/Odin/odin
tools/global_init_diff_gen.py --reject-sweep --oracle /home/server/code/Odin/odin
tools/global_init_diff_gen.py --minimize prog.odin
```

## Observation method

Initializers call a `contextless` probe procedure that appends a tag
to a global buffer and bumps a counter. The trace buffer content and
the counter are printed by `main`, so both values and the exact
runtime initialization order are observable. Contextful procedures
cannot be called at global scope (the oracle rejects them), which is
why probes must be `proc "contextless"` and cannot use `core:fmt`.

## Probed oracle rules

Established by probing the oracle at `fbea30ba6` (and reading
`calculate_global_init_order_worker` in its checker):

- Initialization order is dependency order with a source-order
  tie-break, evaluated as a Kahn priority queue: repeatedly, among
  the globals whose dependencies have all run, the earliest in source
  order runs next (package order, then file name within a package,
  then declaration order). It is *not* level-by-level: in
  `x; y := f(x); z`, the order is `x, y, z`, not `x, z, y`.
- Dependencies include globals read through called procedures
  (a helper returning another global makes the caller depend on it),
  but not globals merely mutated by a helper: a reader and a setter
  of the same plain global order by source position only.
- A global variable initializer that loads another variable is
  evaluated at startup in that order, even between pure reads; only
  compile-time constant initializers are folded statically.
- `@(init)` procedures run after all global initializers, in source
  order; `@(fini)` procedures run in reverse source order, also
  after `main`. Both must be `contextless`, parameterless and
  declared at file scope.
- Cycles through direct initializer references are errors
  ("Illegal declaration cycle"). Cycles that exist only through
  procedure bodies are accepted: the remaining globals are emitted
  fewest-remaining-dependencies first, reading zero-initialized
  state for the not-yet-run side.
- A constant declaration (`A :: expr`, typed constants, `when`
  conditions, enum values, array lengths) is stricter than a global
  variable initializer: user procedure calls, `#run`, reads of
  variable globals and float/enum/aggregate `transmute` are not
  compile-time constants there. Integer-family `transmute`
  (int <-> int/bit_set) is a constant. The same expressions are
  legal in global variable initializers (constant-folded when pure,
  run at startup otherwise). Two deliberate odinc extensions diverge
  here and are kept: `#run` in constant declarations (the IR test
  suite depends on it) and thread_local initializers / contextful
  `@(init)` procedures (covered by existing e2e tests).
- `@(thread_local)` globals cannot have initializers. (odinc
  intentionally accepts them as an extension - see below.)
- `@(rodata)` globals must have constant initialization: reading a
  variable global, or addressing one from an aggregate initializer,
  is rejected. (odinc additionally accepts a scalar `@(rodata)`
  pointer to a writable global - existing e2e coverage depends on
  it - diverging from the oracle there.)

Because the oracle order is fully deterministic (not unspecified),
trace-only differences are real divergences; value-only observables
are not needed to separate them.

## Shapes covered

Value sweep families (one per seed, sometimes two combined, about
one seed in eight multi-file): independent probe globals; random
dependency DAGs with shuffled declaration order; constant chains
(typed and untyped, including >32-long reverse chains); constant
declarations depending on constants, `size_of`, `align_of`,
`offset_of`, `len`; aggregate globals with probe-call elements and
with elements reading later dynamic globals; slice globals from
probe elements and over dynamic arrays; setter/helper procedures
mutating shared globals with direct and through-proc readers;
transitive reads through helper procedures; string/cstring/bool/
float globals from probe-variant procedures; `any` globals from
probe calls and from dynamic globals; pointer globals to dynamic
globals and their fields; `@(init)` procedure ordering;
`thread_local` globals set and read by initializers; mutually
recursive helper procedures called from initializers; `@(rodata)`
constants read by dynamic globals; union globals; scalar
`transmute` globals. Multi-file seeds split one DAG across
`a_part.odin`/`m_main.odin`/`z_part.odin`.

The reject battery (24 shapes) covers contextful calls at global
scope, procedure calls / transmutes / variable reads / `#run` in
constant declarations, enum and array-length procedure calls,
`when` procedure conditions (file scope and in-body), thread_local
initializers, `@(rodata)` dynamic/variable/pointer initializers,
dynamic and scalar and self cycles, constant cycles, `make` at
global scope, non-contextless `@(init)`, and typed-constant
procedure calls.

## Divergences found and fixed

Each item lists a minimized shape and the fixing commit on
`test/global-init-fuzz`.

1. **Const-folded probe calls dropped side effects.** A contextless
   helper called as a statement (`note(tag); return v`) that assigns
   globals was folded away: the const interpreter swallowed the
   inner call's failure. Traces came out empty with correct values.
   The interpreter now fails the outer call (synthetic `__` calls
   exempt), so such initializers run at startup.

2. **Retry-cap miscompilation and accepted cycles.** The 32-pass
   retry cap folded acyclic chains longer than 32 with placeholder
   zeroes (a 40-long reverse chain printed 1 instead of 41) and
   accepted declaration cycles. Retry is now progress-based; a pass
   completing nothing is a cyclic-initialization error.

3. **Aggregate/slice/`any` globals with runtime elements rejected or
   misread.** `[3]int{probe(...), ...}`, struct globals with probe
   fields, slice literals with probe elements, aggregate elements
   reading later dynamic globals (read as 0), and `any` globals
   from probe calls were rejected or folded with stale zeroes.
   These now become runtime initializers (with a static `any`
   header over a backing global assigned at startup, since boxing
   the initializer temporary in the init frame dangled).

4. **Reads of mutable globals folded to a snapshot.** `d := shared`
   after a setter initializer folded to the static 0 instead of
   reading the mutated value. Any initializer that loads a variable
   global now runs at startup in dependency order.

5. **Initialization order was pass-level, not source-tie-broken.**
   `x; y := f(x); z` traced `x;z;y` (and reads through helpers were
   unordered: `g2 := probe(...) + via()` ran before `g1`). The
   synthetic init procedure's statements are now reordered after
   checking: Kahn's algorithm over transitive dependencies
   (direct reads, called-procedure reads, descriptor targets), ties
   by declaration order; direct-reference cycles are errors,
   procedure-mediated cycles fall back like the reference.
   Multi-file programs also ordered by the flattened declaration
   order rather than per-file source offsets.

6. **`@(init)`/`@(fini)` ran in name order.** The entry stub scanned
   the canonically name-sorted proc list. The checker records
   declaration-ordered init/fini lists (persisted, remapped across
   the canonical reorder); both stubs call in list order.

7. **Type inference for forward slice/index/field reads.** An
   untyped global reading a later slice global (`bg := bsl[1]`)
   never got a type: `infer_global_type` had no Index/Field case.
   Element/field types now follow from the base type. The const
   evaluator also gained the slice case for byte-backed slices.

8. **Scalar transmute globals emitted zero.** The transmute
   special case stored the byte image but scalar emission uses the
   native fields. The fields are now mirrored from the bytes.

9. **Over-acceptance in constant declarations.** Procedure calls,
   float/enum transmutes, variable reads and address-of constants
   were accepted in `::` declarations and `when` conditions.
   Constant evaluation in declarations and `when` conditions is now
   strict (integer-family transmute stays constant, as stdlib
   requires). `@(init)`/`@(fini)` procedures must also have no
   parameters or results and be file-scope. `#run` in constant
   declarations, thread_local initializers and contextful `@(init)`
   procedures remain accepted as deliberate odinc extensions
   (existing e2e/IR tests depend on them), diverging from the
   oracle; they are excluded from the reject battery.

## Sweep results

Baseline (before the fixes): 2/40 clean at seeds 0..39 with values
agreeing but traces folded away; reject battery 11/28 divergences.

Final (seeds 0..399): 400 clean (direct, SSA and oracle agree on
stdout and exit code for every seed). Reject battery: 28 shapes,
0 divergences. A few shapes remain known-unobservable or uncovered:
`@(fini)` order cannot be observed from `main` in this harness
(fini runs after it) and is matched by construction to the
reference's reverse-source sort; a file-scope `when` condition that
reads a variable global by name is not diagnosed (the strict
evaluator still defaults such conditions to the active branch);
reads through pointer aliases to globals are not ordered
transitively.
