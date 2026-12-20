# f16 support

`f16` (IEEE binary16) is the smallest Odin float. x86-64 has no scalar f16
arithmetic, so odinc carries an f16 value as its raw 16 bits in `RAX`
(integer-like), and arithmetic widens both operands to f32, operates with SSE,
and narrows back (`emit_f16_binary`, `emit_f32_to_f16_bits_rax`,
`emit_f16_to_f32_bits_rax`). That internal representation is unchanged.

## The gap: the C ABI

The SysV AMD64 ABI classifies `_Float16` as **SSE**, exactly like `float` and
`double`: a scalar f16 argument occupies one XMM register, a scalar f16 result
comes back in `XMM0`, and an aggregate's eightbytes merge f16 as SSE (so
`struct { _Float16 a; _Float16 b; }` is one SSE eightbyte, not INTEGER).

odinc classified f16 as an INTEGER everywhere:

- `classify_type_into` marked `.F16` eightbytes as `.Integer`, so aggregates of
  f16 were passed in GPRs instead of XMM registers.
- `classify_arguments` put scalar f16 arguments in the integer bank.
- a scalar f16 call result was read from `RAX` (where only odinc's own
  convention put it) instead of `XMM0`;
- a procedure returning f16 left the value in `RAX`, so a C caller read
  garbage from `XMM0`.

`quaternion64` (4×f16, 8 bytes) was also classified INTEGER; it is SSE.

## Fixes

- `classify_type_into`: `.F16` joins `.F32`/`.F64` as SSE; `Quaternion64` is
  SSE; `classify_arguments` puts scalar f16 in the XMM bank (loaded with
  `movss`).- Scalar f16 results are canonicalized at the boundary: after any call the
  value moves `XMM0 -> RAX`, and before returning from an f16 procedure it
  moves `RAX -> XMM0`. Internally the value stays in `RAX`, so all existing f16
  code (arithmetic, conversions, comparisons) is unchanged.
- SSA: the SSA subset models f16 as an integer-class value (a normalized
  16-bit word) and converts at the ABI boundary: an XMM argument moves into the
  integer location with `movd`/`movss`, and a result comes back from `XMM0`
  with `movd` plus a 16-bit normalize. Half arithmetic widens to f32 and
  narrows back through the same conversion helpers, and conversions reuse them
  too. `#simd` f16 lanes still fall back (there are no packed half forms).

## Evidence

- `f16_c_abi` e2e and a scratch probe against the oracle: scalar, `[1]f16`,
  `[2]f16`, mixed `{f16, i32}`, `#simd[4]f16`, stack-passed f16 (9th/10th
  argument), exported f16 callbacks called from C - identical results under
  odinc and the reference compiler.
- A pure-Odin f16 battery (arith, comparisons, unary minus, conversions,
  structs, arrays, slices, globals, `#simd`, `math.sqrt`, `abs`, `min`, `max`)
  prints the same result under both compilers.
- `tests/abi` corpus: the f16 tests no longer trap (a1_f16 and friends run);
  the corpus still reports unrelated aggregate-ABI mismatches (bit fields,
  64-byte vectors, bit sets) and later crashes in a runtime helper.
- `-backend:ssa` builds and runs the same C-ABI probes.

## Limits

- C variadic calls with f16 arguments are not promoted the way C's default
  argument promotions require.
- The remaining `tests/abi` failures are outside f16: bit fields, wide vectors,
  bit sets and some aggregate passing.
