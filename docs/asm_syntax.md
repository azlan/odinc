# asm template syntax: frontend parity

Both frontends - the production parser (`src/parser`) and the experimental
parser2 port of the official parser (`src/parser2`) - must accept the same asm
template syntax on the way to the x64 emitter.

- Official Odin grammar: a template parameter is referenced by its bare name in
  instruction operands, e.g.
  `asm($K: i64) -> (r: u64) { mov r, K }`.
- odinc extension: `$name` is also accepted as an explicit placeholder in an
  operand, e.g. `mov r, [p + $i*8]`. The official parser rejects `$` there.
  The production frontend keeps the asm body as raw text and the x64 emitter
  resolves `$name` (`asm_parse_operand` in `src/backend/x64/asm_emit.odin`);
  parser2 accepts the `$` spelling explicitly in
  `parse_asm_operand` (`src/parser2/types.odin`).

The asm e2e cases run through both frontends (`build_and_run_both` in
`tests/e2e.sh`), and `src/parser2/lower_test.odin` has a focused `$`-operand
test, so the two frontends stay in agreement.
