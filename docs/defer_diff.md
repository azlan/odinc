# defer / errdefer / error-propagation differential sweep (`tools/defer_diff_gen.py`)

A deterministic program generator plus three-way differential harness for the
`defer` family of semantics: deferred statements interacting with returns,
named results, loops, nested scopes and error propagation (`or_return`,
`or_else`, `or_break`, `or_continue`, error unions). Each seed produces exactly
one Odin program (a local splitmix64 PRNG, independent of Python's `random`),
every event appends one digit to a global trace, and the program ends with a
final state line. Any stdout or exit-code difference between
`-backend:direct`, `-backend:ssa` and the official compiler is a bug.

## Usage

```sh
python3 tools/defer_diff_gen.py --seed 205                 # print one program
python3 tools/defer_diff_gen.py --sweep 0 --count 600 --jobs 2 \
    --oracle /home/server/code/Odin/odin --oracle-all      # three-way sweep
python3 tools/defer_diff_gen.py --minimize prog.odin       # ddmin a divergence
```

The sweep builds every program with the direct and the SSA backend
(`ODINC_NO_CACHE=1`, `-no-cache`, one build/run timeout each) and compares exit
code and stdout. With `--oracle` the official compiler is consulted for
diverging seeds (to classify which backend is wrong) and with `--oracle-all`
for every seed (a shared frontend bug is invisible to direct-vs-SSA alone).
Interesting programs stay in `--keep`; `--minimize` removes whole `// op`
statement groups while the disagreement persists.

## Generated shapes

Per program: the fixed helpers `mark` (append one digit to the trace and add it
to a counter), `bump` (mutate a global through a pointer while deferred),
`gi`/`gb`/`ge`/`gu` (plain int, `(int, bool)`, `(int, Error)` and
`union { int, Error, [32]u8 }` callees), and the error-propagating chains
`gchain`/`gbool_chain`/`uchain`, each with its own defers. Then 3-5 generated
procedures of mixed result kinds - `int`, `(res: int, ok: bool)`,
`(res: int, err: Error)`, `(res: EU)`, `(res: EU, err: Error)` - each built
from 8-19 randomized statements, and a `main` that calls every procedure for
`x` in `0..=6` and prints each result before the final `FINAL n=.. trace=..`
line.

The statement vocabulary:

- `defer mark(k)` - the operand is captured at defer time;
- `defer { mark(acc) }` - the variable is read when the defer runs;
- a loop that registers both shapes per iteration over a local and the loop
  variable, plus a pointer captured at defer time and read at exit
  (`pr := &k; defer mark(pr^)`), with `continue` on one iteration;
- `defer bump(&n, k)` - a deferred call with a side effect;
- deferred blocks containing marks, conditionals, loops with their own
  `break`/`continue`, nested defers (which run at the end of the deferred
  block), reads of `acc`/`err`/`res`, and calls to earlier generated
  procedures;
- the errdefer idiom `defer { if err != .None { ... } }` and
  `defer if err != .None { ... }`, fired by an explicit `return err` and by
  `or_return`; the union form inspects `res.(Error)`;
- named results mutated by a defer - compound (`res += k`, `res *= 2`),
  through a pointer (`rp := &res; defer rp^ -= k`), and (for unions) through
  a nested type assertion - which the reference evaluates *before* the defers
  run, so the mutation must stay invisible to the caller but is visible to
  later defers;
- `or_return` on `(int, Error)`, `(int, bool)` and union callees, including
  from inside nested blocks and loop bodies with pending defers at several
  levels;
- `or_else` (on both multi-result callees) with a defer in scope;
- `or_break`/`or_continue` from a loop whose body also registers defers;
- plain calls handled by if/else, type switch over the error union, and
  chained calls into earlier generated procedures;
- early returns from nested blocks, `if` bodies and loops, and error returns
  (`return v, .Bad`, `return EU(Error.Worse)`, bare `return` after setting a
  named error);
- memory-class return snapshot shapes: a local aggregate returned while a
  defer mutates it, at block scope and at proc scope.

Nothing generated can panic: every index is in bounds, there is no division by
a runtime value, and all loops are bounded.

## Results

With the final generator revision, sweeps `0..599` and `600..1199` (1200
seeds total, jobs 2, `--oracle-all`, 2026-12-23/24) are both **600 clean,
0 diverged, 0 oracle-diff, 0 INVALID, 0 TIMEOUT**: for every seed the direct
backend, the SSA backend and the official compiler produce identical stdout
and exit code. Earlier revisions of the generator (fewer shapes, the same
harness) were also clean on `0..99` and `0..599`, so no divergence has been
found by this fuzzer yet; the shapes are kept as a regression net for the
`defer`/return/error-propagation area.

## Oracle quirk (not matched): context-slot reuse in deferred statements

A hand probe (not generated; the generator does not emit `context` writes)
shows the reference compiler violating its own documented rule that a
deferred statement runs with the `context` from the defer statement:

```odin
f :: proc() {
	{
		context.user_index = 3
		defer fmt.println("A body sees", context.user_index)
		defer fmt.println("B arg", context.user_index)
		context.user_index = 5
		fmt.println("now", context.user_index)
	}
}
g :: proc() {
	{
		context.user_index = 3
		defer fmt.println("C body sees", context.user_index)
		fmt.println("now2", context.user_index)
		context.user_index = 5
	}
}
```

The oracle prints `now 5 / B arg 5 / A body sees 5 / now2 3 / C body sees 3`
while direct and SSA print `now 5 / B arg 3 / A body sees 3 / now2 3 /
C body sees 3`. The reference copies the context on every context-field
assignment and reuses that copy while nothing has read it yet ("reuse unused
`context` variables to minimize stack usage", `llvm_backend_general.cpp`);
deferred statements truncate the context stack to their registration count, so
when the copy was reused they observe the newer value. Reading the context
between the defer and the assignment forces a fresh copy and the defer sees
the old value - hence `g` agrees. odinc always runs a defer with the context
captured at the defer statement, which is the documented semantics and is
what its `defer_context_capture` e2e test encodes; matching the reuse artifact
would mean replicating an allocation heuristic, so it is deliberately not
matched.
