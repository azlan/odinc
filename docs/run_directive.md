# `#run` - compile-time procedure execution

Status: **implemented for the scalar subset** by the constant-expression
interpreter in `src/sema`. The official Odin compiler has no `#run` (searched
`dev-2026-12`/current master: no parser, checker, core or test reference), so
odinc defines the semantics below; values are cross-checked against the same
procedures executed at runtime and, in `src/ir`, against the IR interpreter.

## Syntax

```odin
X :: #run fib(10)     // directive followed by a primary expression
Y :: #run(fib(10))    // parenthesized operand
```

`#run` binds to the primary/unary expression on its right, not to a whole
binary expression: `#run f(1) + 2` is `(#run f(1)) + 2`. The operand must be a
call to a named procedure.

## Semantics

- The call is executed while the compiler checks the program, and the
  expression is replaced by the call's result as a constant.
- The result is usable anywhere a constant is: constant declarations, array
  lengths, enum member values, `when` conditions, global initializers, and
  ordinary expressions inside procedures.
- The result is converted to the procedure's declared return type (so `-> u8`
  and `-> f32` procedures yield the same value a runtime call would).
- Execution is deterministic and side-effect free: globals cannot be read or
  written, no foreign calls, no runtime state.

## Supported subset

- Scalar values only at the boundary: integers, floats, booleans, enums and
  `typeid` (arguments and result; `typeid` exists for polymorphic parameters).
- Procedure bodies: parameters (positional, named and defaulted), locals,
  assignments including `a, b = b, a+b` and compound `+=`-style operators,
  `if`/`when`/`switch` (with `fallthrough`)/`for` (including `..<`/`..=` range
  loops, which the parser desugars into `for`), `break`/`continue`, `return`,
  blocks, and direct calls (including recursion).
- Procedures may carry an implicit context parameter as long as their body
  never uses `context`.
- Generic callees: the polymorphic parameters are bound from explicitly
  supplied arguments (`$T: typeid`, `$N: int`, `$S: string`), both for the
  directive's own callee and for calls inside an executed body. Inference
  (`first(3)` for `first :: proc($T: typeid, x: T)`) is not implemented and is
  rejected with `cannot infer polymorphic parameter`.
- Multi-value results: `a, b := #run f()` and `a, b = #run f()` execute the
  procedure once and assign each result; `return #run f()` forwards several
  results from a multi-result procedure. Single-value contexts reject
  multi-value procedures.
- Type-level constant positions: named and anonymous array lengths (locals,
  globals, struct fields, procedure parameters), bit_set interval bounds,
  matrix dimensions, enum member values, and `when` conditions at file or
  procedure scope.

## Rejected with a diagnostic

- Foreign procedures; procedure groups (overloads); generic calls that would
  need parameter inference; variadic procedures; procedures returning no
  value; multi-value procedures in a single-value context.
- Procedures that use the runtime context.
- Arguments or results that are aggregates, strings, slices, maps, pointers,
  or procedure values (aggregate results are rejected with a clear
  diagnostic instead of being half-represented).
- Access to global variables (including their cached constant values).
- Anything the interpreter cannot represent: indirect calls, `defer`,
  or-return, dynamic memory, unions/structs at the boundary, ...

## Limits

- Call depth: 32 nested procedure calls (`Const_Env.call_depth`).
- Work: 1,000,000 statements/loop iterations per `#run` (`RUN_MAX_STEPS`);
  exceeding it is a compile-time error, never a compiler hang.
- Recursion and the step budget are the only non-termination guards: an
  unsupported statement fails immediately.

## Implementation

- `src/ast`: `Expr.is_run` marks the operand (set by the production parser and
  by parser2 lowering, which only accepts the official parenthesized form).
- `src/sema`: `const_eval_expr` dispatches marked calls to `const_eval_run`,
  which validates the callee and executes it through `const_run_execute` -
  the ordinary constant evaluator with the marker removed, procedure calls
  enabled and the budget applied. `const_exec_stmts` was extended with loops,
  switches, multi-assignment and compound assignment to give the interpreter
  a usable statement subset. `check_expr_impl` folds `#run` to a literal in
  expression positions.
- `eval_array_len_consts` executes `#run` constants through a minimal
  constant environment so `N :: #run f(); [N]T` resolves during layout.
  `seed_const_env` attaches the AST file of the running check
  (`active_ast_file`), and a `#run` without a constant environment installs a
  temporary entry table over the file's constants, so type-resolution
  positions can execute it too.
- The IR interpreter (`src/ir/interp.odin`) is not on this path: `#run` is
  evaluated while constants are resolved, before checked procedure bodies
  exist (the checked tree is built later, in the reachability pass). The IR
  interpreter instead validates `#run` values differentially in
  `src/ir/lower_test.odin` (`test_run_directive_matches_interp`), where a
  fully checked program can be lowered and executed.

## Tests

- `tests/e2e.sh`: `run_basic`, `run_matches_runtime`, `run_recursion_and_float`,
  `run_bool_when`, `run_array_len`, `run_enum_switch`, `run_nested_calls`,
  `run_in_proc_body`, `run_parser2`, and the `run_reject_*` cases.
- `src/parser/parser_test.odin`: `test_parse_run_directive`.
- `src/ir/lower_test.odin`: `test_run_directive_matches_interp`.
- e2e also covers generics (`run_generic`, `run_reject_generic_inference`),
  multi-value results (`run_multi_return`) and type-level positions
  (`run_type_contexts`, `run_anon_len_const`).
