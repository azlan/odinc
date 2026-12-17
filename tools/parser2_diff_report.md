# parser2 differential report

Generated: 2026-12-17 13:18 UTC

Command:

```sh
tools/parser2_diff.sh --sample 400 --report tools/parser2_diff_report.md --quiet
```

Summary:

```
files                 435
oracle accept (check-clean) 271
oracle accept (check-errors, parse ok) 163

oracle vs parser2
  accept/accept         357  agree
  accept/reject          76  INCOMPLETE (parser2 rejects valid code)
  reject/accept           1  UNSOUND (parser2 accepts invalid code)
  reject/reject           0  agree
  lexer rejects           0  (not attributable to parser2)
  parser2 crash           1
  oracle timeout          0
  parser2 accept rate on oracle-accepted: 357/433 (82.4%)

oracle vs production parser (same corpus)
  accept/accept         387
  accept/reject           8
  reject/accept           0
  reject/reject           0
  production crash       40
  production accept rate on oracle-accepted: 387/395 (98.0%)

top parser2 diagnostics on INCOMPLETE files (oracle accepts, parser2 rejects)
     33 Foreign blocks only allow procedure and variable declarations
     13 Missing variable type or initialization
      8 Expected an operand
      6 Expected ';', got identifier
      3 Expected ';', got defer
      2 Specialization of typeid is not allowed without polymorphic names
      2 Expected a value or foreign declaration after an attribute
      2 Expected a type, got 'matrix'
      2 Expected '{', got ';'
      1 force_inline must be followed by a procedure literal or call
      1 Unknown tag directive used: 'force_inline'
      1 Expected a comma, got a newline
      1 Expected ';', got if
      1 Expected ';', got for

top oracle diagnostics on UNSOUND files (oracle rejects, parser2 accepts)
      1 Syntax Error: Path does not exist: ../alias 

UNSOUND files (oracle rejects, parser2 accepts)
  /home/server/code/Odin/tests/issues/test_paths_identity/main/main.odin  [Syntax Error: Path does not exist: ../alias ]

files where a parser crashed (per-file process isolation)
  /tmp/opencode/wt_portdiff/src/driver/cache.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /tmp/opencode/wt_portdiff/src/parser2/official_test.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /tmp/opencode/wt_portdiff/src/sema/sema.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/archive/example/mini.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/archive/sevenz/example/o7.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/archive/tar/tar_os.odin  [production: driver crashed (exit 139)]
  /home/server/code/Odin/core/archive/zip/reader.odin  [production: parser timed out after 10s]
  /home/server/code/Odin/core/hash/crc32_amd64.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/hash/crc.odin  [production: driver crashed (exit 139)]
  /home/server/code/Odin/core/image/png/example.odin  [production: driver crashed (exit 134): malloc(): unsorted double linked list corrupted ]
  /home/server/code/Odin/core/math/linalg/hlsl/linalg_hlsl.odin  [parser2: parser timed out after 10s]
  /home/server/code/Odin/core/os/process_posix.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/rexcode/isa/arm32/tablegen/generated/decode_tables.odin  [production: driver crashed (exit 139)]
  /home/server/code/Odin/core/rexcode/isa/arm64/tablegen/generated/decode_tables.odin  [production: driver crashed (exit 139)]
  /home/server/code/Odin/core/rexcode/isa/arm64/tests/pipeline_smoke.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/rexcode/isa/mos6502/tools/gen_mnemonic_builders.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/rexcode/isa/ppc/mnemonic_builders.odin  [production: driver crashed (exit 139)]
  /home/server/code/Odin/core/rexcode/isa/ppc/tools/gen_mnemonic_builders.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/rexcode/isa/riscv/tests/pipeline_smoke.odin  [production: driver crashed (exit 134): free(): invalid pointer ]
  /home/server/code/Odin/core/rexcode/isa/rsp/tablegen/gen.odin  [production: driver crashed (exit 134): free(): invalid pointer ]

INCOMPLETE files by corpus area
     23 core/sys
     10 tests/issues
      7 tests/core
      7 core/rexcode
      3 tests/internal
      3 core/simd
      3 core/c
      2 core/mem
      2 core/compress
      1 src/parser2
      1 src/packages
      1 src/driver
      1 core/text
      1 core/sync
      1 core/strconv
```

Corpus: 435 files (repo corpus: 1, official sample: 400).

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
