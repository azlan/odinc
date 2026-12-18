# Unused-declaration checking

Status: the always-on rule the reference compiler applies by default is
implemented in `src/sema` (`check_unused_single_decl`). The reference
compiler's opt-in `-vet` checks are **not** implemented by odinc.

Reference compiler: official Odin `dev-2026-12`, `src/check_stmt.cpp`
(`check_block_stmt_for_errors`), `src/checker.cpp` (`check_scope_usage`),
`src/build_settings.cpp` (`VetFlags`).

## The default rule (always on)

It is *not* a general unused-variable check. It only fires for a `BlockStmt`
that is the direct body of `if` / `else` / `for` / range-for / `switch` /
type-switch, has at least one declared entity, and contains **exactly one**
statement, which must be a value declaration (`:=`, `: T`, `: T = v`, or a
local `::` constant). One error per declared name, at the name's position:

```
Error: 'x' declared but not used
```

The check ignores whether the name is later referenced - a single-statement
block cannot reference it afterwards anyway - and it is emitted even when the
declaration's initializer has its own errors.

## Oracle matrix (official `odin check file -file`)

| case | oracle |
| --- | --- |
| `x := 4` as the whole procedure body | accepted (no vet by default) |
| `x := 4` in a plain `{ }` block | accepted |
| `x := 4` sole stmt of `if` body | **rejected** |
| `x := 4` sole stmt of `else` body | **rejected** |
| `x := 4` sole stmt of `for` body (incl. `for { }`) | **rejected** |
| `x := 4` sole stmt of range body (`for v in arr`) | **rejected** |
| `x := 4` sole stmt after a `switch`/type-switch case label | accepted (case bodies are not `BlockStmt`) |
| `x := 4` sole stmt of `when` body | accepted |
| `x := 4` sole stmt of `defer` body | accepted |
| `{ x := 4 }` sole stmt of an `if` body | accepted (inner block's parent is a block) |
| `x := 4` plus any second statement in the block | accepted |
| `x: int` (no initializer) as sole stmt | **rejected** |
| `x: int = 4` as sole stmt | **rejected** |
| `x :: 4` local constant as sole stmt | **rejected** |
| `x, y := 1, 2` as sole stmt | **rejected** twice (x at 4:3, y at 4:6) |
| `x, _ := 1, 2` as sole stmt | **rejected** for x only |
| `_ = 4` as sole stmt | accepted (assignment, not a declaration) |
| `_ := 4` | separate error: `No new declarations on the left hand side` |
| `_x := 4` as sole stmt | **rejected** (`_x` is not `_`) |
| `using s: S` as sole stmt | **rejected** |
| unused proc parameter | accepted |
| unused range / for-loop variables | accepted |
| unused named return `(r: int)` | accepted |
| `x := 4` in `if`/`for` *init* clause (`if x := 1; ...`) | accepted |
| `if true { if true { x := 4 } }` | rejected for the inner body only |

## Opt-in `-vet` behavior (not implemented in odinc)

With `-vet` (or `-vet-unused`, `-vet-unused-variables`, `-vet-unused-imports`,
`-vet-shadowing`, ...) the reference compiler performs the general scope-based
check in `check_scope_usage`:

- every local variable entity never marked used, in any scope, reported as
  `'x' declared but not used`;
- `Entity_ImportName` / `Entity_LibraryName` never used, reported as
  `'fmt' declared but not used` (this is the unused-import error);
- `-vet-unused-procedures` reports unused file-private procedures;
- `-vet-shadowing` reports `Declaration of 'x' shadows declaration at line N`
  and combines with unused into `declared but not used, possibly shadows...`.

By default the vet flags are zero, so the oracle accepts unused locals,
parameters and imports; odinc matches that default. odinc has no `-vet` flags.

## Implementation

- `sema.check_unused_single_decl(c, stmts)` reproduces the block heuristic: it
  counts non-nil statements, requires exactly one value declaration, and emits
  the official message per non-`_` name. It returns `false` when it reported,
  and callers fold that into the block's success so the compile fails (odinc
  only prints diagnostics for a failed check attempt).
- Call sites: `if` body and `else` body, `for` body, range body (both direct
  branches and the synthesized wrapper block, marked with
  `ast.Stmt.range_body`), and marker blocks for local constants.
- Local `::` constants are markers in odinc's AST (the parser keeps them in a
  file-level list), so the parser records the declared name(s) on the marker
  block for the diagnostic.

Known divergence: a local proc-type alias (`Convert :: proc(...) -> T`)
without a body is an unmarked `Block` marker in odinc, so the oracle's
`'Convert' declared but not used` for that exact single-statement-block shape
is not reproduced.
