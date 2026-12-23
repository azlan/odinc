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

(recorded per sweep round below)
