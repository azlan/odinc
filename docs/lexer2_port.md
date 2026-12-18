# lexer2: the official tokenizer, ported

`src/lexer2` is a faithful Odin port of the reference compiler's tokenizer
(`src/tokenizer.cpp` in the official Odin tree). It exists so the experimental
parser2 frontend can consume the *official* token stream directly instead of
adapting the production lexer's output.

## Why a second lexer

The production lexer (`src/lexer`) is tuned for the default pipeline: it drops
comments and `#+` file tags as trivia, has its own 87-kind token enum, and does
not insert semicolons at newlines. The official parser, which parser2 ports,
expects the opposite:

- comments and file tags are real tokens (they carry documentation and build
  tags),
- every newline that ends a statement becomes a `Token_Semicolon` with text
  `"\n"`,
- there is one flat enum with ~120 kinds, including range markers used with
  `is_between`.

`src/parser2/token.odin` used to bridge the two with `adapt_tokens`, an
allocation-heavy second pass over the production token stream. It could never
recover comments, and it had to re-guess keywords, `::`/`:=` splitting,
`..<`/`..=`/`---` merging and semicolon insertion. lexer2 removes that whole
class of approximation.

## Shape of the port

`src/lexer2/lexer2.odin` follows the C++ original closely: the same
`Token_Kind` list in the same order (range markers included), the same
`Lexer` state (`curr_rune`, `curr`, `read_curr`, `column_minus_one`,
`line_count`, `insert_semicolon`), and the same procedures (`advance_to_next_rune`,
`scan_mantissa`, `scan_number_to_token`, `scan_escape`, `tokenizer_get_token`,
`semicolon_check`, ...). The keyword lookup is the official hash table
(`keyword_hash`, 512 entries, `could_be_keyword` prefilter), including the legacy
`notin` spelling that reports "Did you mean 'not_in'?".

`Token` is the official token shape reduced to what our pipeline reads:

```odin
Token :: struct {
    kind: Token_Kind,
    text: string, // source slice; "\n" for inserted semicolons
    pos:  int,    // byte offset
    end:  int,
    line: int,    // 1-based line at the token start
}
```

The official `TokenPos.column`/`file_id` and `TokenFlag`s are not carried yet;
`line` is enough for the parser's newline logic and diagnostics map `pos` back
through `source.location`.

API:

```odin
// caller owns tokens (delete) and diags (diag.destroy)
lex_file :: proc(file: ^source.File) -> (tokens: []Token, diags: diag.List)

// pipeline-friendly variant: appends lexer errors to an existing list
lex_all :: proc(file: ^source.File, diags: ^diag.List) -> []Token
```

## parser2 integration

- `parser2.Kind`/`parser2.Token` are aliases of `lexer2.Token_Kind`/`lexer2.Token`.
- `parse_official` takes `[]lexer2.Token`; `parse_official_adapted` keeps the
  old adapter path.
- The `parser2` package now consumes `Token_Comment` in `advance_token` the way
  the official parser does (comments are grouped/consumed; our AST has no
  comment fields yet), and `parse_file` collects `Token_FileTag` tokens from the
  stream and applies them after the package clause, like the reference parser.
- The driver and package loader use lexer2 whenever parser2 is selected
  (`-parser:parser2` / `ODINC_PARSER=parser2`); `-parser2-lexer:legacy`
  (or `ODINC_PARSER2_LEXER=legacy`) switches back to the adapter.
- parser2 is the default frontend (set at startup through
  `driver.set_parser_choice(.Parser2)`, so the package loader sees it too);
  `-parser:production` / `ODINC_PARSER=production` selects the production
  parser, which still consumes `src/lexer`.

Lowering (`parser2.lower_file`) still takes `[]lexer.Token` for literal values
(integer/float payloads, imaginary flags), so the parser2 path currently lexes
twice. Retiring that is the main remaining integration step.

## Validation

- Unit tests: `src/lexer2/lexer2_test.odin` covers numbers (all bases,
  hex-floats, leading-dot floats, exponents, imaginary suffixes, `1..2`),
  strings/raw/triple-quoted strings, escapes, runes, comments (line, nested
  block, `#!`), file tags, every multi-character operator, semicolon insertion
  (including the block-comment-swallows-newline quirk), line continuations, BOM
  handling and keyword classification.
- Differential token stream: `tools/lexer2_diff.sh` compares lexer2 against
  `adapt_tokens(lexer.lex_all(...))` over this repo and the whole official
  `core/` + `tests/` corpus. Kind/text/line must agree; comments and file tags
  are excluded because the old path cannot produce them.
  - official corpus: 2464 files, 9,440,716 tokens, 0 mismatches
    (370 known old-lexer divergences: imaginary-suffix kinds, `**`, and the
    old lexer stopping at invalid escapes),
  - repo corpus: 68 files, 808,594 tokens, 0 mismatches.
- `tools/parser2_diff.sh --full`: 2532+ files after merging main, parser2
  accepts 2526/2526 oracle-accepted files (100%) with 0 parser2 crashes. The 5
  UNSOUND rows are all `tests/issues/test_paths_*` files where the oracle
  rejects on import-path resolution (NUL byte / missing path) and parser2
  deliberately does not resolve imports.

## Performance

`tools/lexer_bench` lexes a ~1 MB file (`src/sema/sema.odin`, 1,017,510 bytes,
264,133 lexer2 tokens) and reports best-of-N thread-CPU time (wall clock is
shown too; the machine is shared, so CPU time is the stable metric).

| pipeline      | `-o:minimal` CPU ms | `-o:speed` CPU ms | tokens |
| ------------- | ------------------: | ----------------: | -----: |
| lexer         |              18.731 |             7.120 | 238316 |
| lexer2        |              21.987 |             8.754 | 264133 |
| lexer+adapter |              91.241 |            41.613 | 263552 |

lexer2 is ~1.2x the production lexer at both optimization levels and 4-5x
faster than lexer+adapter. It also produces ~11% more tokens (comments,
semicolons, file tags), which is the point of the port. Initial measurement was
~2x the lexer at `-o:minimal`; sizing the token buffer from the file length
(avoiding an append-doubling regrow) and inlining the per-token semicolon/span
helpers brought it down.

## Known differences from the old path

- The old lexer/adaptor loses comments and file tags; lexer2 keeps them.
- Imaginary literals are `Token_Imag` officially (old adapter: Integer/Float).
- `**` is `Token_MulMul` officially (old: two `*`).
- Malformed literals keep the official token kind (e.g. an unterminated string
  is still `Token_String`) and report a diagnostic; the old lexer returns
  `Invalid` and stops.
- The official tokenizer's start line is used for multi-line tokens; the old
  lexer reported the end line (the adapter has since been normalized to start
  lines as well).
