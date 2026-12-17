# parser2 differential report

Generated: 2026-12-17 13:55 UTC

Command:

```sh
tools/parser2_diff.sh --full --jobs 8 --report tools/parser2_diff_report.md --quiet
```

Summary:

```
files                 2501
oracle accept (check-clean) 1409
oracle accept (check-errors, parse ok) 1081

oracle vs parser2
  accept/accept        2490  agree
  accept/reject           0  INCOMPLETE (parser2 rejects valid code)
  reject/accept           5  UNSOUND (parser2 accepts invalid code)
  reject/reject           3  agree
  lexer rejects           3  (not attributable to parser2)
  parser2 crash           0
  oracle timeout          0
  parser2 accept rate on oracle-accepted: 2490/2490 (100.0%)

oracle vs production parser (same corpus)
  accept/accept        2382
  accept/reject          33
  reject/accept           6
  reject/reject           0
  production crash       77
  production accept rate on oracle-accepted: 2382/2415 (98.6%)

top parser2 diagnostics on INCOMPLETE files (oracle accepts, parser2 rejects)

top oracle diagnostics on UNSOUND files (oracle rejects, parser2 accepts)
      2 Syntax Error: Invalid path: it contains a NUL byte 
      1 Syntax Error: Path does not exist: helper 
      1 Syntax Error: Path does not exist: ../alias 
      1 Syntax Error: Path does not exist: ../PKG 

UNSOUND files (oracle rejects, parser2 accepts)
```

Corpus: 2501 files (repo corpus: 1, official sample: 2464).

Notes:

- Oracle is `odin check <file> -file -no-entry-point`. `ok*` (ACCEPT_CHECK) means the
  file parsed but semantic checking failed (expected for single files pulled out of
  a package); it still counts as parse-accepted.
- Import-path resolution errors (`Syntax Error: Path does not exist`) are reported by
  the official parser but are loader concerns, not grammar: parser2 does not resolve
  imports, so these show up as UNSOUND even though the file's syntax is valid.
- Each parser runs in its own process per file, so crashes are attributed to the
  file and parser that caused them; production-parser crashes listed above are
  pre-existing heap-corruption bugs in src/parser, independent of parser2.
- Results are cached under `/home/server/.cache/parser2_diff` keyed by file content and
  parser source fingerprints; use `--no-cache` to force a fresh run.
