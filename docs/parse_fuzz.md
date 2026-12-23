# Frontend robustness fuzzing (`tools/parse_fuzz.py`)

The frontend (parser2 over lexer2) accepts the whole official corpus, but a
compiler must also stay well-behaved on *arbitrary* input: every input must end
in success or a clean diagnostic (exit 1) - never a crash (signal, panic,
assert) and never a hang. `tools/parse_fuzz.py` fuzzes that contract.

## Harness

Seeds are the repo's `tests/src` programs, a fixed list of official stdlib
files from `$ODIN_ROOT` (truncated at a line boundary to `--max-seed-bytes`,
16 KiB by default), and small built-in programs covering generics, unions,
`when`, `bit_set`, `defer` and structs.

Each fuzz input is a pure function of its seed: a local splitmix64 PRNG picks a
base program, then applies 1-4 mutations from a weighted pool:

| family | examples |
| --- | --- |
| byte edits | bit/byte flips, random junk insertion |
| span edits | delete, duplicate, swap, truncate |
| token edits | insert a nasty token (`{`, `"`, `/*`, `#assert`, `map[`, ...), delete/duplicate/swap tokens |
| unterminated | strings, runes, raw strings, comments and brackets (opened, or the closer removed) |
| depth | 100-500 repeated openers at a random position |
| encoding | invalid / exotic UTF-8 (surrogates, overlongs, BOM, RTL override, emoji), NUL bytes, CRLF |
| structure | line delete/duplicate/swap, identifier renames, adversarial number and string literals |
| header | prepend a `package main` line to broken files so they parse further |

The input for a seed is reproducible exactly:

    tools/parse_fuzz.py --dump 12345 > /var/tmp/case.odin

and a sweep is a contiguous seed range:

    tools/parse_fuzz.py --count 2000 --jobs 2 --keep /var/tmp/findings

## Classification

Every `odinc check <file>` runs with `ODINC_NO_CACHE=1` under `--timeout`
(10 s by default) and is classified by its outcome:

- `ok` - exit 0 (the input is accepted);
- `error` - exit 1: a clean diagnostic, the expected outcome for bad input;
- `CRASH` - a signal (panic/assert end in the runtime's `trap()`), or any
  unexpected exit code;
- `HANG` - the timeout expired.

`CRASH` and `HANG` inputs are saved under `--keep`, minimized with ddmin on
bytes (still reproducing the same class), and the minimized input is saved as
`seed<N>_<kind>.min.odin`. With `--oracle` the official compiler is also run on
each finding: if it accepts an input odinc crashed on, that is a valid-syntax
rejection on top of the robustness bug.

## Findings

Sweeps run on this checkout (each `--count` is a contiguous seed range; the
fuzzer's default seed base is 1):

| sweep | seeds | inputs | binary | result |
| --- | --- | --- | --- | --- |
| 1 | 1-800 | 800 | first build | HANG seeds 153, 282 |
| 2 | 2001-4000 | 2000 | after the hang fix | clean |
| 3 | 4001-7000 | 3000 | after the nesting fix | clean |
| 4 | 1-2000 | 2000 | after the nesting fix, `--oracle` | CRASH seed 1610 |
| 5 | 7001-11000 | 4000 | after the Field_Value fix | HANG seed 8906 |
| 6 | 11001-15000 | 4000 | after the foreign-block fix | clean |

That is 15800 mutated inputs, plus targeted hand-written probes for constructs
random mutation reaches rarely (100000-deep nesting of parens, blocks,
statements, types, attributes, `struct`/`map`/pointer chains, `#assert`,
`where`).

The bugs found share one shape: a malformed construct makes a parser helper
return nothing (or the parser keep descending), and the caller assumed
otherwise.

### HANG: statement list retried a no-progress statement forever

Seed 153 minimized to 18 bytes:

```
package e
when i){
```

A `when` body that starts with a file-scope block statement (`{`) reports
"You cannot use a block statement in the file scope" and returns without
consuming a token; `parse_stmt_list` then retried the same token forever,
allocating a diagnostic on each iteration until the process was killed.
Fixed by guaranteeing forward progress in `parse_stmt_list` (resynchronize
with `fix_advance_to_next_stmt`, and advance as a last resort). Regression:
e2e `when_block_no_progress`, `when_block_no_progress_nested`.

### CRASH: stack overflow past the nesting limit

100000 nested parentheses (`x := ((((...1...))))`) killed the compiler with
SIGSEGV. `parse_check_nesting` reported the depth error but parsing kept
descending, so the recursive descent exhausted the stack; the official
parser exits at the limit for exactly this reason. Fixed by draining the
remaining file to EOF once the limit is first exceeded, so every enclosing
frame sees the end and returns. Regression: e2e `deep_nesting`.

The oracle rejects this input cleanly, so it is not a valid-syntax
rejection - purely a robustness bug.

### CRASH: nil name in a keyed argument

Seed 1610 minimized to 15 bytes:

```
package a
f:s(=
```

The `=` is reported, `parse_expr` at EOF returns nil, and
`ast_field_value` dereferenced the nil name node - SIGSEGV. Fixed by
building the node with the separator's position when a side is nil (the
same guard `ast_enum_field_value` already had). Regression: e2e
`field_value_nil_name`. The oracle rejects it cleanly too.

### HANG: foreign block retried a no-progress statement

Seed 8906 minimized to 24 bytes:

```
package m
foreign{switch
```

`switch` at file scope reports an error and consumes nothing; the statement
loop of `parse_foreign_block` then retried it forever. The forward-progress
guarantee was moved from `parse_stmt_list` into `parse_stmt` itself so every
statement loop is covered by one place. Regression: e2e
`foreign_block_no_progress`.

