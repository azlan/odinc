# Production parser: corpus robustness pass

parser2 (`src/parser2`, a port of the official parser) is the only
frontend since 2026-12-19: the production parser, `-parser:` and
`ODINC_PARSER` were removed. The pass below was done on the production
parser before that. Running
`tools/parser2_diff.sh --full` over the official corpus (2539 files: the Odin
checkout's `tests/` + `core/` plus this repo) used to show crashes and
rejections of files the official compiler accepts. This pass fixed all of them
in the production parser:

| Metric (production parser) | Before | After |
| --- | --- | --- |
| Crashes (per-file process isolation) | 77 | 0 |
| Rejected oracle-accepted files | 33 | 0 |
| Accept rate on oracle-accepted | 2420/2453 (98.7%) | 2528/2528 (100%) |

parser2 is unchanged by this work: 2528/2528 accepted, 0 crashes, before and
after.

## Crash categories (77 files)

All crashes were heap corruption at AST teardown, from three ownership bugs:

| Category | Files | Root cause | Fix |
| --- | --- | --- | --- |
| `free(): invalid pointer` | 51 | `ast.destroy_file` freed the parser's expression chunks before destroying const/global/enum initializer expressions that point into them (use-after-free, then a bogus `free`) | destroy declaration expressions before the chunks |
| SIGSEGV (`exit 139`) | 19 | same use-after-free, walking a garbage child pointer | same |
| `double free or corruption` | 5 | `#load`/`#directory` bytes were owned twice: `Expr.string_bytes` and `File.owned_bytes` | single owner (`string_bytes`) |
| `free(): invalid size` | 2 | procedure-type parameter buffer freed on the parse error path after `Type_Expr.proc_params` took the same buffer | let `destroy_file` free it once |

## Reject categories (33 oracle-accepted files)

| Construct | Files | Fix |
| --- | --- | --- |
| `foreign import "..."` without an alias | 13 | alias is optional |
| asm declaration forms: local `name :: asm`, `asm($K: ...)`, `-> !`, `#clobber %rax` / `#preserve %rbx`, `[r = %rax]` | 7 | extended `parse_asm_decl` and statement-level asm |
| struct polymorphic params: `struct(T: typeid)` (no `$`), `struct($s: [3]string)` (arbitrary constraint) | 3 | accept optional `$`, parse any constraint type |
| `bit_set[E; [4]u64]` array-backed sets | 2 | parse the backing type and derive the bit capacity |
| `#simd[?]T{...}` dynamic length | 1 | accept `?` as the length |
| `for v, i in a..<b` | 1 | index counter advanced by the loop post statement |
| prefix `*` dereference (`**arr`) | 1 | parse `*expr` as Deref |
| `defer proc(...) { ... }(...)` | 1 | proc literals can start a statement |
| `using x := expr` | 1 | declaration with the using modifier (`Stmt.is_using`) |
| `T{1, b = 2}` positional then named fields | 1 | parser and sema accept the mix |
| `Foo(4){...}` compound literal after a call | 1 | callee taken from the call's name |
| `if ... { } else when ... { }` and the same inside `foreign { }` blocks | 1 | when-chains in both positions |

## Remaining oracle/production disagreements

Eight files are accepted by the production parser but rejected by the oracle,
unchanged from before this pass (five are import-path resolution errors that
belong to the loader, three are pre-existing grammar laxities: a missing
operand, the nesting limit, and parenthesization of `or_continue`).
