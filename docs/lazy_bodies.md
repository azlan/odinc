# Lazy procedure bodies (parser2)

Status: **experimental prototype**, on by default with parser2 since the
frontend flip: `-lazy-bodies:off` (or `ODINC_LAZY_BODIES=off`) disables it.

## Motivation

`odinc check` only checks procedures reachable from the program roots
(`main`, `@(init)`/`@(fini)`, constants, globals, type defaults...), but the
frontend parses and lowers every procedure body of every imported package
first. On a 1 MB source file parser2's parse+lower is roughly twice the
production parser's; most of that work is thrown away by the reachability
pruning that runs later in sema.

The official compiler also parses everything. Our cheap way to win is doing
less: keep the body of a procedure as a token span, and parse + lower it only
when the checker's reachability analysis first asks for it.

## What is deferred

`parse_body_lazy` (src/parser2/lazy.odin) replaces `parse_body` for a
procedure literal only when **all** of these hold:

1. `p.curr_proc == nil`: the literal is at file scope (a top-level procedure
   declaration, or a file-scope value expression). Procedure literals nested
   inside another body are always parsed eagerly, so a deferred body can never
   contain another deferred body.
2. The procedure is not generic (`type_.is_generic`): generic procedures are
   kept as templates and their body is checked at every instantiation, long
   after the reachability pass.
3. The parser is not inside a foreign block.
4. A single brace-matching token scan of the body finds nothing with
   parse-time side effects ("safe span").

The safe-span scan rejects a body containing any of:

| token | why |
| --- | --- |
| `::` (two adjacent `:`) | nested declaration hoisting, mangling, counter use |
| `proc` | procedure literals/types create nested procedures |
| `when` | branch selection at parse time, hoists declarations |
| `..<`, `..=` | range-loop desugaring consumes `range_counter` |
| `struct`, `enum`, `union`, `bit_set`, `distinct` | nested type declarations |
| `foreign`, `import` | nested foreign blocks / imports |
| `#assert`, `#load`, `#directory`, `#exists`, `#file`, `#line`, `#column`, `#procedure`, `#location`, `#caller_location`, `#caller_expression` | file IO, location fixups, const evaluation at parse time |

Everything else is parsed eagerly exactly as before, so the fallback never
changes behaviour - it only gives up the optimization.

## Retained state

A deferred body needs, after the parse pool is done:

- the token stream (lexer2 `[]Token`, whose text points into the source),
- the parser2 tree (headers and eager bodies),
- the source text,
- the parser state at the body's opening brace (a `Parser` snapshot: the
  deferred parse resumes with the same context flags the eager parse had),
- the lowering environment (file-scope `when` tags, current procedure name,
  polymorphic scope, constant environment, counters, chunk allocators).

All of it lives in `Lazy_File`, one per source file, referenced from
`ast.Proc.lazy` (an `ast.Lazy_Body_Hook`: opaque context, body id and a fetch
callback). The hook travels with the `ast.Proc` value through package
flattening, so the merged program can still materialize the body.

## Materialization

The checker calls the fetch hook at every point where it reads a body:

- `compute_ast_reachable` (the reachability worklist): before scanning a
  reached procedure's statements. This is the only place pruning needs it,
  and it is exact: a procedure is materialized exactly once, when it is first
  marked reachable, and its body is then scanned for callees like any other.
- the body-checking reach loop in `check_impl` (defensive).
- when `reachable_only` is false (every procedure is checked), all deferred
  bodies are materialized before the signature loop.

Materialization re-runs `parse_body` on the retained token stream with the
recorded snapshot, copies the result over the placeholder node, then lowers
it with the recorded environment and patches `file.procs[i].body`. It is
memoized per body (`done`/`failed`), so a body is parsed at most once.

### Late name rewriting

The package flattening pass (`packages.rewrite_all_files`) rewrites qualified
names like `fmt.println` to their flattened form *before* the checker runs, so
a body lowered later would keep un-mangled names. `packages` therefore keeps
the rewrite inputs for such files (`Lazy_Rewrite_State`: package table,
package/file index, source location) and replays `rewrite_stmt` on each
materialized body through the hook's `rewrite` callback. Positions that the
rewrite records as "missing package member" are appended to the merged
file's `missing_member_nodes`; `check_impl` merges the new entries into the
type table right after the reachability pass so the checker reports them with
the same message and position as the eager path. Because the late rewrite
needs the package tables, `destroy_context` is skipped when a file was
retained (`Load_Context.lazy_retained`).

## Correctness

Deferral changes *when* the AST is built, not *how*: the same parser and
lowering functions run on the same tokens with the same recorded state.

Verified:

- `./tests/run.sh` (production parser via `ODINC_PARSER=production`): unchanged behaviour (only
  the pre-existing failures: the load-flaky `check_bst_under_150ms` timing
  gate and the pre-existing `sema.test_check_variadic_errors` unit test).
- `./tests/run.sh` with `ODINC_PARSER=parser2 ODINC_LAZY_BODIES=on`: all
  unit tests and 514/515 e2e cases pass; the only failure is the same
  load-flaky `check_bst_under_150ms` gate.
- `ODINC_DEBUG_DUMP_PROGRAM` comparisons with `ODINC_DEBUG_FULL_CHECK=1` (pruning off, so
  every body is materialized): byte-identical on files without generic/when
  heavy imports (e.g. a 100-procedure test file, a two-package program).

### Known caveat: generated names

The parser derives some internal names from per-file counters
(`__range_var_%d`, `%s$nested%d`, `__odinc_literal_%d_%d`). Counter values
depend on the parse order of *all* bodies, including bodies that are never
lowered by the lazy path (unreachable procedures, procedures in dropped
`when` branches). A deferred body itself never consumes a counter (the scan
rejects bodies containing the constructs that do), but a body that eager
parsing would have consumed counters for can stay unparsed, shifting the
numbers of later names. Whole-program dumps can therefore differ in these
generated names even though the program is structurally identical. The type
table's first-interned-name-wins naming adds a second, pre-existing source of
order dependence (two runs of the same eager binary can differ too). Treat
`ODINC_DEBUG_DUMP_PROGRAM` diffs in `$nested`/`__range_*`/`__odinc_literal_*` names
as cosmetic unless something else differs.

## Measurements

Whole-check instruction counts (`perf stat`, best of runs, minimal build):

| workload | lazy off | lazy on | delta |
| --- | --- | --- | --- |
| `check src/sema/sema.odin` (1 MB, no main; few bodies reached) | 2.619e9 | 2.266e9 | **-13.5%** |
| `check tests/src/bst.odin` (stdlib-heavy) | 2.142e9 | 2.083e9 | **-2.7%** |
| synthetic file, every body reachable | 20.76e6 | 21.84e6 | +5.2% |

`bst` timings, best of 8 (`-show-timings`):

| phase | off | on |
| --- | --- | --- |
| packages parse | 37.3 ms | 18.4 ms |
| sema ast_reach (now includes materialization) | 11.1 ms | 41.6 ms |
| total | 219.1 ms | 205.9 ms |

Body statistics: on `bst` 2697 of 3676 parsed bodies are deferred and 769 of
the deferred ones are materialized (the rest are pruned); on `sema.odin` 498
of 839 are deferred.

### Reading the numbers

- The parse phase gets ~2x cheaper, but the saved work moves into the serial
  reachability phase: eager parsing runs on the 7-worker parse pool, while
  materialization runs on the checking thread. On stdlib-heavy builds this
  mostly cancels out.
- On workloads where few bodies are reached (large files checked without a
  `main`, library checks) the instruction win is real and double-digit.
- When every body is reachable the late path is strictly slower: deferral
  pays a fixed per-body overhead (snapshot, hook plumbing, late rewrite) for
  nothing.

## Remaining work

- Parallel materialization (or computing reachability before the parse pool
  drains) to keep the saved work off the critical path.
- Widen the safe set: most large stdlib bodies contain `::`/`proc`/`when`.
  A token-level `::` classifier (statement position vs. expression) or
  hoisting nested declarations lazily would cover them.
- Counter-exact naming: assign `nested_counter`/`range_counter` values
  independently of lowering order (e.g. position-derived names), so dumps are
  exactly comparable.
- Retained state is never freed explicitly: the parser2 tree and token stream
  live until process exit (the parse worker arenas are not reclaimed today).
  A `Lazy_File` destructor at the end of the check is straightforward.
- Parse errors inside a never-materialized body are not reported (the eager
  parser reports every syntax error regardless of reachability). An opt-out
  or an "error scan" mode would restore that.
- Interface cache interaction (procedures served from a saved interface never
  have deferred bodies; the save path is not exercised with lazy bodies).
