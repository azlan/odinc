# Constant-expression differential sweep (`tools/const_diff_gen.py`)

A deterministic program generator plus differential harness for compile-time
constant evaluation. Each seed produces exactly one self-contained Odin
program (a local splitmix64 PRNG, independent of Python's `random`), where
every printed value is decided at compile time by a constant expression. The
program is built by odinc's direct backend, by odinc's SSA backend and by the
official compiler; exit code and stdout of all three must agree.

## Usage

```sh
python3 tools/const_diff_gen.py --seed 7                        # print one program
python3 tools/const_diff_gen.py --sweep 0 --count 200 --jobs 2 \
    --oracle /home/server/code/Odin/odin                        # differential sweep
python3 tools/const_diff_gen.py --minimize prog.odin            # ddmin a divergence
```

The sweep builds every program three times (`ODINC_NO_CACHE=1` for odinc,
`-no-cache`, one build/run timeout each), compares exit code and stdout, and
keeps the diverging programs under `--keep`. Divergences are classified:

- `VALUE` - odinc and the oracle both build, but print different values
  (or exit differently): a wrong constant;
- `REJECT` - odinc refuses a program the oracle accepts: a missing constant
  form;
- `BACKEND` - direct and SSA backends of odinc disagree;
- `INVALID` - the oracle refuses the generated program: a generator bug,
  never counted clean;
- `TIMEOUT`.

`--minimize` removes whole `// unit`/`// print` block pairs while the
divergence persists and writes the smallest reproducing program.

## Coverage

Every program declares `E8 :: enum u8 { ea, eb = 7, ec }`, `E16 :: enum i16
{ xa = -3, xb, xc = 10 }`, `BS16 :: bit_set[0..<16]`, `BSE :: bit_set[E8]`,
`S0 :: struct { a: u8, b: u32, c: u16 }`, `M22`/`M44` distinct `f32` matrix
types, `DA :: distinct u16` and `DB :: distinct i8`, then emits 20-34
independent units. Each unit prints its own lines (a runtime variable is
initialized from the constant, so printing never re-folds it), and the program
ends with an `END` line.

Unit kinds (weighted):

- **same-type integer arithmetic** on a random int type from 8 to 128 bits,
  signed and unsigned: `+ - * / % & | ~ &~ << >>`, complement, chained.
  Operands are range-checked in Python first: typed constant arithmetic that
  overflows is a compile error in Odin, so the generator only emits operations
  whose exact result fits the type (and never division by zero, and never
  `min / -1`).
- **untyped operand arithmetic**: a typed constant combined with an untyped
  literal that is representable in its type (`u8(200) + 55`, `i32(-5) + 5`,
  `u64(1) << 63`), plus untyped comparisons.
- **mixed-width/sign arithmetic**: operands widened to a common type, then a
  masked narrowing back into a smaller type (`u8(u16(...) & 0xff)`, signed
  forms through `i128` with an offset).
- **narrowing conversions**: mask-and-cast and modulo-and-cast from a wide
  type into a smaller one, including signed targets.
- **shifts**: by literals, by typed constants of another width, and by
  constant expressions; left and right; 128-bit left operands.
- **bit operations** on full-range values of every width: `& | ~ &~` and
  complement.
- **division and modulo** with signed negatives and 128-bit values.
- **comparisons** of all int types.
- **128-bit arithmetic** `u128`/`i128`.
- **untyped big-integer arithmetic** within the exact 128-bit range
  (`1 << k`, `((1 << 64) + a) * b`, big comparisons, `u128` shifts).
- **float arithmetic** for `f16`/`f32`/`f64`, mixed-precision chains with
  explicit conversions, and float casts (int to float, float precision
  changes).
- **float builtins**: `min`, `max`, `abs`, `clamp`.
- **complex** `complex64`/`complex128` construction and `+ - * /`, with
  `real()` of the result.
- **quaternion** `quaternion128` arithmetic and component fields.
- **bit sets**: `BS16`, `BSE` (enum elements) and a `u32`-backed set with
  `| & ~ - &~`, complement, membership and equality.
- **enums**: members (with explicit and implicit values), comparisons,
  `min`/`max`, mixed with integer conversions.
- **strings**: `len`, constant indexing, slicing, concatenation and
  comparison (`<`, `==`, `!=`, `>=`).
- **arrays**: literals of int and float element types, `len`, constant
  element access, and array lengths inferred from `len("...")`.
- **when groups**: two or three branches keyed on int comparisons, enum
  equality, bit-set membership, `ODIN_OS`, bit tests, string lengths,
  parenthesized constant arithmetic, or a previously computed constant; each
  branch declares the same constant, which is then printed.
- **`#assert`** on constants (`#assert(C == <exact value>)`,
  `#assert(size_of(T) == n)`), where the expected value comes from the
  generator's exact integer model.
- **matrix constants**: distinct-matrix scalar conversions (the diagonal
  matrix) and matrix literals, printed element by element.
- **misc builtins**: integer `min`, `max`, `abs`, `clamp`; `size_of`,
  `align_of`, `offset_of`; distinct-type arithmetic; boolean constants.
- **global initializers**: a global variable initialized from a constant
  expression and printed.

## Results

Final sweep on the fixed compiler: `0..899` (900 seeds, jobs 2, direct and SSA
against the oracle) is **900 clean, 0 diverged** - every seed builds and runs
identically under `-backend:direct`, `-backend:ssa` and the official compiler.
Earlier intermediate sweeps (`0..99`, then `100..899`) found the bugs below;
seed numbers refer to the generator revision that found them.

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| 6 | `i128(170141183460469231731687303715884105727) >> 87` | the untyped-shift path sign-extended a 16-byte left operand from its low word whenever `int_wide` was false; 128-bit typed constants were built with `int_wide` false (the flag means "not an i64"), so a positive value whose low word had bit 63 set was read as negative (`-1` instead of `2^40-1`) | `src/sema/sema.odin` shift path: only sign-extend operands narrower than 16 bytes; `const_int_to_type`/`const_from_u128` keep `int_wide` exact for word pairs that are not an i64 sign extension (`const_words_fit_i64`) |
| 27 | `u64(1 << 128 >> 65)` | untyped constants are arbitrary precision in Odin; odinc's 128-bit representation wraps beyond 128 bits (documented limitation, see below) | documented, not fixed |
| 13, 77 | `f32(i128(71734763675149074581018552789))` | int-to-float conversion read only the low word (and used the low-word sign) for 128-bit constants | `const_int_to_f64` (full 128-bit magnitude, true sign) used by the conversion path, `const_run_convert` and `const_scalar_to_f64` |
| 44, 65, 80, 89 | `u128(0xdfa46e9f1d094ccc6af9dbdd3766e6f1 >> 64)` | same `int_wide` sign confusion in the untyped shift path (top bit of a 128-bit literal) | same as seed 6 (values below 2^127 agree exactly; see the limitation) |
| - | `min(u64(0xFFFFFFFFFFFFFFFF), u64(5))` | `min`/`max` compared integer constants as `i64`, so unsigned values above `max(i64)` ordered as negative (found by inspection while adding the shape to the generator) | `const_int_compare` compares in the operands' signedness domain over the full 128-bit words; `min`/`max` use it |
| 13 | `clamp(i8(7), i8(20), i8(26))` | integer `clamp` was not folded at all (the constant path only handled floats) | integer branch in the `clamp` constant evaluator |
| - | `BS{1, 3} &~ BS{5}` | bit-set `&~` was missing from the constant bit-set operations (all other set algebra was there) | `.AndNot` in the bit-set constant path |
| - | `M :: distinct matrix[2,2]f32; X :: M(3)` | scalar-to-matrix conversion checked `kind_of(target) == .Matrix`, which is false for a distinct matrix type, so the constant path was skipped (`X` was "not a compile-time constant") | strip the distinct wrapper for the matrix target check |
| 561 | `Y :: ~u32(0xa5f8972)`; `when Y <= u32(0xf5a0768e)` | the unary complement of a narrow constant left the bits above the type width set in the internal i64 image (materialization truncated them, comparisons did not): `Y == u32(0xf5a0768d)` was false | mask the complement with `wrap_int_value` to the type width |
| 313 | `complex128(-1.5) * complex128(-1.5)` printed `2.25+0i` instead of `2.25-0i` | `big.Rat` has no signed zero, and the exact lane overwrote the IEEE `-0.0` image with `+0.0`; the complex product also ran the quaternion formula whose extra zero terms flip the sign | the exact complex/quaternion builder takes the IEEE lanes for the sign, the complex product uses its two-term formula, and lane rounding keeps a negative-zero image |

The sweep also covers the float, complex, quaternion, enum, bit-set, string,
array, `when`, `#assert`, `size_of`/`offset_of` and global-initializer shapes
listed above without finding further divergences.

## Known limitations (documented, not fixed)

Untyped integer constants in Odin are arbitrary precision.  odinc represents
them in 128 bits, with a float magnitude kept for values that do not fit (see
`const_shl_beyond_128`).  Two consequences, both reproduced by the generator
before it was restricted to the exact range:

- beyond 128 bits only the low 128 bits are exact: `u64(1 << 128 >> 65)` is
  `0` under odinc and `2^63` under the oracle (`1 << 128` wraps to 0);
- values in `[2^127, 2^128)` are read as negative because the representation is
  two's complement; the oracle keeps them positive:
  `u128(0xdfa46e9f1d094ccc6af9dbdd3766e6f1 >> 64)` is
  `0xFFFFFFFFFFFFFFFFdfa46e9f1d094ccc` under odinc and
  `0x0000000000000000dfa46e9f1d094ccc` under the oracle.  Values below
  `2^127` agree exactly.

Fixing this needs an arbitrary-precision constant representation, not a local
change; the generator stays within `[0, 2^127)` for untyped big-integer shapes
so every remaining divergence is a real bug.

## Conformance gaps (odinc accepts what the oracle rejects)

These were found while validating shapes against the oracle.  They are
acceptance gaps (odinc is missing a range check), not wrong values, and the
generator does not emit them. The 2026-12-25 over-acceptance round
(`docs/langtest_sweep.md`) closed the range-check items:

- constant conversions between integer types do not check the value range:
  `i8(u8(200))`, `u64(i8(-1))` — **fixed** (all constant cast/conversion
  range checks, including float targets and fractional float constants);
- `transmute` of a constant, and `cond ? a : b` with a constant condition, are
  folded (the oracle rejects both as "not a compile-time known constant") —
  **still open**: multiple const evaluators are involved and parser2 lowers
  `a when cond else b` and `cond ? a : b` to the same Ternary node, while the
  reference const-evaluates only the former (see `docs/langtest_sweep.md`);
- arithmetic overflow is not diagnosed: `u8(1) << 8`, `abs(i32 min)`,
  `i32 min / i32(-1)`, `f16(1e10)` — **fixed** except the division-overflow
  form, which the constant evaluator already diagnosed;
- a signed shift amount is accepted (`x >> i64(1)`) — **fixed**.

Remaining rejection gaps not fixed here: unary `-` on a complex constant and
complex division by zero (both accepted by the oracle; the former is a general
unary-operator rule, the latter yields NaN/Inf components).  A wide bit set
with an array backing (`bit_set[0..<130; [3]u64]`) prints the backing type as
`[3]uintptr` under odinc where the oracle prints `[3]u64`; the values agree.

