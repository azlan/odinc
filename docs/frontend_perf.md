# Frontend performance: lexer2 and parser2

Date: 2026-12-21. Branch `perf/lexer-parser` off `25e4cb10`. Oracle:
`/home/server/code/Odin` (`dev-2026-12:210bf08f5`) for semantics only - every
number below is odinc's own.

The perf freeze on the frontend was lifted on 2026-12-21, so this note
re-measures where `src/lexer2` and `src/parser2` spend their time and records
what was changed and what was deliberately left alone.

## How it was measured

- **Whole compiler**: `-o:speed` and the `-o:minimal` gate build, cold
  (`ODINC_NO_CACHE=1`, `ODIN_ROOT=/home/server/code/Odin`), on
  `check tests/src/bst.odin` and a `hello` program importing `core:fmt`.
  `perf stat -e instructions:u` is the primary metric (load independent);
  wall clock is best-of-N interleaved (this box is shared, so wall moves
  ±1-2% run to run).
- **Frontend in isolation**: the existing `tools/lex2_bench` and
  `tools/parser2_bench` micro-benchmarks (`-o:speed`, best of 30 iterations,
  thread CPU time), the `tools/lex2_dump` token-stream differential, and
  `valgrind --tool=callgrind` on a `-debug -o:speed` compiler build for
  line-level attribution of one bst check (416.4 M Ir).

## Where the frontend cost is (bst check)

Callgrind Ir shares of one cold bst check; inlined callees are attributed to
their own source file, so these are true per-package totals.

| component | share |
| --- | ---: |
| lexer2 | **13.0%** (54.0 M) |
| parser2 | **28.6%** (119.1 M) |

parser2 breaks down as:

| part | share |
| --- | ---: |
| parsing - `parser.odin` 10.66, `types.odin` 3.17, `decls.odin` 1.24 | 15.1% |
| post-lowering passes - `shared.odin` (mangle/rewrite/fixup/poly names) | 3.9% |
| lowering - `lower_*.odin` 6.3, `ast.odin` 1.3, `literal_scan.odin` 1.4, `lazy.odin` 0.6 | 9.6% |

The parser2 bench on `src/sema/sema.odin` (1.8 MB) splits the frontend
`lex 6.4 ms / parse 3.1 ms / lower 21.9 ms`: lowering is ~70% of the frontend
work, the parse walk ~10%, lexing ~20%.

Inside the lexer no single line exceeds ~6%: identifier scanning, the
whitespace loop, the four-word token write and the dispatch switch are each
in the 5-12% band. Inside parser2 it is even flatter - the largest single
line is the 32-byte `p.curr_token = p.tokens[i]` copy at 0.76% of the whole
check. There is no hotspot to fix, only constant factors.

## Changes landed

`lexer2` (commit `33547111`):

- identifiers are scanned four bytes per iteration with two independent u16
  lookups into the `ASCII_IDENT_CONTINUE2` table (was one serially
  dependent pair), so the load chain halves and long identifiers take a
  quarter of the iterations;
- `scan_mantissa` walks bytes through a `DIGIT_VALUE` table instead of the
  per-digit rune machine (non-ASCII and NUL still go through
  `advance_to_next_rune`, exactly where the rune loop stopped);
- NUL / non-ASCII token starts are marked `DISPATCH_RUNE` in the dispatch
  table, removing the per-token `b0` range test.

`parser2` (commit `75504375`): a quoted string whose text starts and ends
with its quote is terminated, so `lower_basic_lit` decodes it straight from
the node span instead of re-scanning the literal first to find the end.

## Results

`lex2_bench` on the bst import graph (261 files, 3.09 MB, 557 853 tokens):

| | wall | instructions |
| --- | ---: | ---: |
| before | 9.29 ms | 1.670 B |
| after | 7.6 ms | 1.600 B |

`odinc check tests/src/bst.odin` (cold, `-o:speed`): **404.5 M -> 402.3 M
instructions (-0.55%)**, wall -1%. The `-o:minimal` gate build: 1007.4 M ->
1004.2 M (-0.32%).

The parse phase (`-show-timings`) moves from a ~17.6 ms median to ~17.2 ms:
the phase is wall-bound by the parse pool, and the lexer is only a third of
the frontend CPU, so the instruction win is diluted. Hello is the same shape
(401.9 M -> 399.6 M).

Correctness: token stream byte-identical over 3495 official files (14.8 M
token lines), `tools/parser2_diff.sh --full` at 100% parser2 accept rate on
oracle-accepted files (2211/2211, 0 incomplete), and hello/bst/merged-slice
output binaries byte-identical before and after.

## Found but deliberately left alone

- **Token is 32 bytes.** Dropping `text` (deriving it from `pos`/`end`, with
  the "\n" semicolon special case) would halve the token stream and every
  token copy - but it touches every consumer in lexer2/parser2 for an
  estimated ~1-1.5% of bst. MEASURED 2026-12-22 and reverted: the full
  change (Token = {pos, end, line, kind}, `token_text(tok, src)`) is
  byte-identical in token stream and output binaries, but the minimal
  backend does not inline the accessor (84 out-of-line call sites, ~35M
  instructions under callgrind vs ~7M saved by the smaller copies): bst
  check +5.6% on the minimal gate build, -0.53% at `-o:speed`. Worth
  retrying only if the checker inliner learns to splice the accessor.
  FOLLOW-UP 2026-12-23: the checker inliner now folds a straight-line
  if-return chain into one ternary (`if pos == end { return "\n" };
  return src[pos:end]` -> `pos == end ? "\n" : src[pos:end]`, commit
  `8f8d8ac`, `src/sema/inline.odin`), so the accessor shape inlines: a
  20M-call micro-loop builds to 1.587B instructions instead of 2.180B
  (-27.2%), within 0.4% of the already-inlined single-return control
  (1.580B). The Token shrink was retried on top of that and REVERTED AGAIN
  (2026-12-23): the measured `bin/odinc` is built by the ORACLE compiler,
  whose minimal inliner cannot see odinc's own inliner extension, so the
  gate build still pays for the derived-text accessor - bst minimal +4.0%,
  `-o:speed` -0.8% (correctness gates all green: 16.8M token lines
  byte-identical, hello/bst sha256 identical, lexer2/parser2 unit tests).
  The inliner extension itself is still a win for code compiled BY odinc
  (accessor-heavy programs), just not for odinc's own oracle-built binary.
- **ast.Expr is 280 bytes, Stmt/Type_Expr 352.** Field reordering (Odin does
  not reorder) would cut the zeroing of each chunk and improve density; the
  structs are consumed by the whole compiler, so this needs its own round.
- **`packages::scan_source_meta`** is another full text scan per file
  (2.6%, plus memchr) - separate from the lexer, in `src/packages`. Its line
  walk now also produces the file's line table (see below), but the scan
  itself remains: a word-at-a-time newline scan was measured *slower* than
  the AVX2 memchr it already uses (0.93 ms vs 0.62 ms per pass over
  `src/sema/sema.odin`), and the per-line logic is flat (no hotspot). Removing
  it for good means deriving the names/imports from the lexer's token stream,
  which is a lexer2-side change.
- **`proc_convention_text`** re-read source per procedure although the
  parser already recorded the convention enum on the proc-type node. LANDED
  2026-12-23, see the last section.
- **Whitespace loop.** A SWAR space/tab run was tried and measured slower:
  most runs are one or two bytes, so the mask cost dominates.
- **The mangle/rewrite passes** re-walked a body once per renamed nested
  declaration (quadratic in nesting depth). They are now one fused rename
  walk that reproduces the old shadowing order exactly - see
  `docs/parser2_mangle_semantics.md` for the semantics and the numbers
  (`src/parser2/mangle.odin`).
- **Two-phase frontend.** parse-to-Node-tree then lower-to-ast is inherently
  about twice the oracle's one-pass parser; the "47% cheaper" figure in
  AGENTS.md is about the retired production parser, not this port.
- The bst timing gate in `tests/e2e.sh` stays load-flaky: it measures
  `odinc check` wall clock while the suite's own unit tests run, and reads
  340-460 ms under that load while the same binary does 80-90 ms alone.

## Line table built once (2026-12-22)

`source.ensure_line_starts` built a file's line table with one memchr per
line, and a file's table was built twice when a `Lazy_File` held its own
`source.File` copy (~1.5% of bst plus memchr). Fixed in `src/packages`, not
by changing the scan: `scan_source_meta_impl` already walks every line of
every included file in the prep phase, so it now also collects the
line-start table (identical semantics: 0 for non-empty text, then every
newline offset + 1) with one capacity reserve. `parse_pending_file` moves
the table into its `source.File`, so lowering and `line_index_make` reuse
it, the `Lazy_File`'s source copy gets an owned copy instead of a rebuild,
and `File_Loc` keeps ownership as before.

`odinc check tests/src/bst.odin` (cold, minimal build, instructions:u,
interleaved 5x): **1.030 B -> 1.0225 B (-0.72%)**. The alternative - a
word-at-a-time newline scan in `ensure_line_starts` - was measured slower
than the memchr loop it would replace (see above) and was not kept.

## Two-phase lowering assessment (2026-12-23)

Question: can a meaningful part of `parser2` lowering (Node tree -> `ast.File`)
be fused into parsing or skipped after it? Measured with callgrind on
`odinc check tests/src/bst.odin` (`-o:speed` build, 417.9 M Ir) and on
`tools/parser2_bench src/sema/sema.odin --mode loweronly` (348 096 Node nodes,
131.2 M Ir of lowering), attributed per `lower_*` function and per construct,
plus a Node-kind/literal-shape probe over the bst import closure.

### What lowering actually costs

bst check: frontend 189.3 M = lexer2 55.5, parse-to-Node 71.6 (including the
mangle/rewrite passes), lowering 62.2 M - **14.9% of the check, 33% of the
frontend**. The lowering walk is flat: the largest single function is
`lower_expr'2` at 1.28% of the check, `lower_call` 1.04%, `lower_proc_lit`
0.77%, `lower_basic_lit` 0.77%, and no other function reaches 0.6%. The
`lower_*` self costs sum to 29.7 M; the rest is recursion, inlined allocation
helpers and shared decoding.

By construct on bst: procedure declarations 34.1 M (of which body statement
lowering 14.9, the nested-declaration mangle fixup 10.1, signature/field
params 5.5, poly-name fixups 2.5), globals 8.1, consts 3.3, foreign 1.4, and
per-file setup - the `when` guarded-name collection 1.57 and the
caller-location fixup 1.96.

The bench's lower-only number (18.4 ms best vs 9.8 parse, 5.7 lex) is
dominated by allocator behaviour, not the walk: ~79 M of its 131 M is the
zeroing of the 80 MB of ast node chunks, which the repeated-iteration loop
pays because malloc recycles the same blocks (glibc stops mmapping them). A
fresh bst check, which keeps much more memory live, shows 5.1 M memset in the
whole program. The genuine lowering cost is the walk: ~52 M for 323 k nodes,
~160 instructions per node.

### Decision: no ast-emitting fusion this round

- Fusion can only remove the **Node side** (allocate, fill, read once), never
  the ast construction - the ast nodes must be built anyway. It therefore
  cannot cut lowering's own work by a meaningful fraction; it would shrink
  the parse term instead.
- It is blocked for almost every construct: the mangle/rewrite passes run
  *after* parsing and rewrite the names the ast consumes (the per-body
  nested-decl mangle alone is 16% of bst lowering). Eagerly lowering
  identifiers/expressions would freeze pre-rename names.
- What genuinely needs the whole tree stays: file-scope `when` evaluation and
  tagging, nested declaration hoisting/mangling, poly names, attributes.
- The rest of lowering is semantic work (paren dropping, keyword literals,
  intrinsic and attribute handling) or re-derived from source because the
  Node kept only text (literal values, convention text, assert condition
  text, call-location lines).

The concrete fusion design that would pay off - the parser building ast nodes
directly for everything and deleting the Node tree for those constructs - is
a frontend redesign of several rounds, not a slice, and it must move the
mangle/rewrite passes first.

### Kept slice: skip the auxiliary post-walks that have nothing to fix

Three small changes, each exactly preserving the lowered AST:

- **caller-location fixup** (`f9805560`): `fixup_location_expr` only rewrites
  `#caller_location` expressions with an explicit procedure argument, but the
  walk was gated on the file using `#caller_location` at all - nearly every
  core file does, for parameter defaults. core/base/vendor contain no such
  argument (only a few tests use `#location(proc)`).
  Gate on a recorded `has_caller_loc_arg`: -1.96 M.
- **`when` guarded-name collection** (`6d91e399`): the full declaration walk
  is skipped unless the parser recorded a `When_Stmt` (`has_when_stmt`); the
  guarded-name checks all test `len() == 0` first, so the set being empty is
  provably equivalent: -1.57 M.
- **prefixed integer literals** (`d9912266`): `lower_basic_lit` re-ran the
  production literal scanner for every literal it could not classify from
  text alone; hex is the most common such shape (17 866 of 21 679 slow
  literals in the bst closure vs 25 269 plain ints). A 0x/0o/0b decoder with
  no suffix and a provable u64 range skips it: ~-5.0 M.

`odinc check tests/src/bst.odin` (cold, minimal build, instructions:u,
interleaved 5x): **1 037.4 M -> 1 028.3 M (-0.89%)**. `parser2_bench` on
`sema.odin` is noise-level unchanged (lower only 18.41 -> 18.33 ms best;
sema.odin has 120 hex literals and no named caller-location) - no regression.

Correctness: the lowered `ast.File` dump is identical old vs new over 2606
files (official tests+core, odinc src, tests/src; the 5 compiler sources this
round edits were re-checked from their pre-edit snapshot), and hello/bst
output binaries are sha256-identical. The full suite is green except the two
known acceptable failures: `llvm.test_emit_llvm_scalar_corpus` (pre-existing)
and the load-flaky `check_bst_under_150ms` gate, which reads 140 ms
standalone against its 150 ms limit (unchanged from the baseline binary).

## Leftover round: convention enum + lazy array-literal keys (2026-12-23)

Re-profiled the lowering walk after the two-phase assessment. It is still
flat: under callgrind on `odinc check tests/src/bst.odin` (`-o:speed` build,
413.3 M Ir) no lowering function exceeds ~1.1% self, the largest are
`lower_expr` ~1.1%, `lower_basic_lit` ~1.0%, `lower_proc_lit` 0.57%,
`lower_field_params` 0.48%, `mangle_nested_decls` 2.5% inclusive. Two
measured wins were kept:

- **Procedure convention from the recorded enum.** `proc_convention_text`
  scanned the source text after every `proc` (once per procedure and once
  per proc type) although `parse_proc_type` already records the
  `Proc_Calling_Convention` on the node. The production AST flags
  (`contextless`, `c_conv`, `naked`) are now derived from `Node.cc`
  (`proc_convention_flags`): only an explicit convention is represented, so
  `"odin"`, the foreign-block default and the asm signature leave every flag
  unset; `"c"`/`"cdecl"`/`"system"` map to CDecl and `"com"` to COM.
  `odinc check tests/src/bst.odin` (cold, minimal build, instructions:u,
  interleaved 5x): **1 027.9 M -> 1 025.1 M (-0.28%)**.
- **Array-literal keys allocated only when needed.** `lower_array_literal_elems`
  allocated the index-aligned `keys` array for every array literal and
  discarded it again unless a keyed element made it symbolic. It is now
  allocated on the first keyed element (backfilling nils for the elements
  already lowered), so an ordinary unkeyed literal pays no allocation:
  **1 025.2 M -> 1 023.3 M (-0.19%, min -0.20%)**.

Correctness: the lowered `ast.File` dump is identical old vs new over 2606
files (official tests+core, odinc src, tests/src); the bst output binary is
sha256-identical. The hello binary differs in three embedded type-id/size
immediates: registration order of lazily created types is sensitive to the
heap layout of the compiler process (a semantically null `+1` capacity change
reproduces the same class of program-dump difference), the produced program
behaves identically.

Deliberately not changed: `lower_call` fills a `Call_Loc` (chunk node +
line/column from the line index) for **every** call expression, ~0.5% of bst
(measured by removing it). It cannot be gated exactly: apart from the
assert/panic/ensure builtins, sema also fills `#caller_location` parameter
defaults of arbitrary callees (sema.odin `is_caller_loc`), which lowering
cannot know. Making it lazy means moving location resolution into sema with
source access, a cross-package change.
