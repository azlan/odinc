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
only accepts `#unroll(1)`.

The oracle's observable `lane` sequence is `i % N` for every accepted form:
groups use `lane = 0..N-1`, and the default `.Loop` tail continues the same
`i % N` pattern (so `#unroll(2)` over five elements yields lanes
`0,1,0,1,0`).

## Where odinc implements it

- `ast.Stmt` stores `unroll` (the directive was applied), and `unroll_args`,
  the raw argument expressions in source order (`ast.Unroll_Arg` keeps a named
  argument's name). The production parser is frozen and drops the directive,
  so this information is only filled in by parser2.
- `sema.check_stmt` resolves the arguments (`resolve_unroll_args`): count and
  `tail` are validated like the oracle, and the lane restrictions are checked.
- The lane is declared by each `for in` desugar that can bind it: the general
  collection loop (arrays, slices, dynamic arrays, SOA), enum iteration, and
  parser2's range desugar. String, map and bit-set iteration reject `#unroll`
  exactly like the oracle.

## Known gaps

odinc does not actually unroll: the loop runs one iteration at a time, so
`lane = i % N` matches the oracle's observable values for `tail=.Loop` and
`tail=.Unrolled` but `tail=.None` never traps at runtime, and `tail=.Unrolled`
does not get its bounds-check differences. Compile-time count checks for
`tail=.None` exist for fixed arrays, enums and fixed SOA; runtime lengths are
not checked. Range loops are desugared by parser2 before sema, so their
`#unroll` arguments (other than the lane) are not validated - only the lane
itself is.
Lane (and every other loop variable) is writable in odinc: official Odin
rejects `lane = 1`. A count that is only a local constant is not resolved yet
(file-scope constants are).
