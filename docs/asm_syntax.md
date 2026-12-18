# asm template syntax: official grammar only

Both frontends - the production parser (`src/parser`) and the parser2 port of
the official parser (`src/parser2`) - follow the official Odin C++ grammar for
asm templates. No odinc-specific extensions are accepted.

- A template parameter is referenced by its bare name in instruction operands,
  e.g. `asm($K: i64) -> (r: u64) { mov r, K }`.
- `$name` is NOT valid in an asm operand: the official parser rejects it
  (`parse_asm_operand`, parser.cpp) and the x64 emitter
  (`src/backend/x64/asm_emit.odin`) does not resolve it either.
- A scaled memory term must be `register*constant` (official sema rule), e.g.
  `mov r, [p + i*8]` with `i` bound to a register by a constraint.

The asm e2e cases run through both frontends (`build_and_run_both` in
`tests/e2e.sh`).
