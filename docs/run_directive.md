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

- Scalar values only at the boundary: integers, floats, booleans and enums
  (arguments and result).
- Procedure bodies: parameters (positional, named and defaulted), locals,
  assignments including `a, b = b, a+b` and compound `+=`-style operators,
  `if`/`when`/`switch` (with `fallthrough`)/`for` (including `..<`/`..=` range
  loops, which the parser desugars into `for`), `break`/`continue`, `return`,
  blocks, and direct calls (including recursion).
- Procedures may carry an implicit context parameter as long as their body
  never uses `context`.

## Rejected with a diagnostic

- Foreign procedures; generic procedures and procedure groups (overloads);
  variadic procedures; multiple return values; procedures returning no value.
- Procedures that use the runtime context.
- Arguments or results that are aggregates, strings, slices, maps, pointers,
  or procedure values.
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
