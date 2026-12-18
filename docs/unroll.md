# `#unroll` and the `lane` loop variable

`#unroll[(args)]` is a loop directive. On a `for ... in` statement it asks the
compiler to process the iterations in groups of `N`:

```odin
#unroll(4) for x, i, lane in s { ... }
```

- `N` is a constant integer `1 <= N <= 1024`.
- `i` is the 0-based index as usual, and `lane` (the third loop variable) is
  the index within the current unroll group: `lane == i % N`.
- `lane` is only allowed when there is a count: a plain loop or a bare
  `#unroll for` binds at most a value and an index.
- `tail=<Unroll_Tail>` selects what happens to a final partial group:
  `tail=.Loop` (default) runs the remainder one at a time, `tail=.Unrolled`
  runs it as one shorter unrolled block, and `tail=.None` is a runtime error
  (or a compile-time error when the element count is known and is not a
  multiple of `N`).

`#unroll` with a count is only valid on `for ... in` loops over a collection
whose shape the compiler can handle: arrays, slices, dynamic arrays, fixed
`#soa` arrays (or any `#soa` with a count), ranges and enum types. Strings take
no count, maps and bit sets cannot be unrolled at all, and a non-`for in` loop
only accepts `#unroll(1)`. A `bit_set` binds only its element (one loop
variable), like the oracle.

The oracle's observable `lane` sequence is `i % N` for every accepted form:
groups use `lane = 0..N-1`, and the default `.Loop` tail continues the same
`i % N` pattern (so `#unroll(2)` over five elements yields lanes
`0,1,0,1,0`).

For-in loop variables are immutable, like the oracle: the value, index, lane,
map key and map value cannot be assigned, field-assigned or addressed (in any
scope), and `&index`, `&map key`, `&range element` and `&string rune` in the
loop header are rejected. A `&` value is a reference and stays mutable, and
indexing, dereferencing or a field through a pointer still reaches mutable
storage.

## Where odinc implements it

- `ast.Stmt` stores `unroll` (the directive was applied), and `unroll_args`,
  the raw argument expressions in source order (`ast.Unroll_Arg` keeps a named
  argument's name and the directive's source location). The production parser
  is frozen and drops the directive, so this information is only filled in by
  parser2.
- `sema.check_stmt` resolves the arguments (`resolve_unroll_args`): count and
  `tail` are validated like the oracle, and the lane restrictions are checked.
  A count or tail that is a local constant resolves through the nested
  constant environment.
- The lane is declared by each `for in` desugar that can bind it: the general
  collection loop (arrays, slices, dynamic arrays, SOA), enum iteration, and
  parser2's range desugar. String, map and bit-set iteration reject `#unroll`
  exactly like the oracle.
- Loop variables are declared as immutable locals (`checked.Local.immutable`)
  and assignments/address-of to them are rejected.
- `tail=.None` runs the whole groups and then calls the runtime's
  `unroll_tail_error_*`, which reports the leftover at the `#unroll` position
  (file, line and column) and bounds-traps (SIGILL). The same check is emitted
  for parser2-desugared ranges, with the same compile-time multiple check for
  constant ranges. With `#no_bounds_check` the leftover elements are skipped
  instead, as the oracle does.

## Known gaps

odinc does not actually unroll: the loop runs one iteration at a time, so
`lane = i % N` matches the oracle's observable values for `tail=.Loop` and
`tail=.Unrolled`, and `tail=.Unrolled` does not get its bounds-check
differences. The runtime location prints the path as given on the command line
(the oracle resolves it to an absolute path). Range loops are desugared by
parser2 before sema, so their `#unroll` count is not validated (the lane, the
tail check, the constant-range multiple check and `#reverse` are handled).
