# Math differential sweep (`tools/math_diff_gen.py`)

A deterministic program generator plus three-way differential harness for the
math types: `matrix[I, J]` of f16/f32/f64 (including the `core:math/linalg`
aliases `Matrix2f32`/`Matrix3f32`/`Matrix4f32`), `quaternion64/128/256`,
`complex64/128` and fixed vectors `[N]f`. Each seed produces exactly one Odin
program from a local splitmix64 PRNG (independent of Python's `random`), and
every expression prints the exact bit pattern of its result, so a single
differing bit is visible.

## Usage

```sh
python3 tools/math_diff_gen.py --seed 7                  # print one program
python3 tools/math_diff_gen.py --seed 7 --out p.odin
python3 tools/math_diff_gen.py --sweep 0 --count 500 --jobs 2 \
    --odin-root /home/server/code/Odin                  # 3-way differential
python3 tools/math_diff_gen.py --minimize p.odin --odin-root /home/server/code/Odin
```

The sweep builds every program with `-backend:direct` and `-backend:ssa`
(`ODINC_NO_CACHE=1`, one build/run timeout each) and, when an oracle is
available (`--oracle` or `$ODIN_ROOT/odin`), with the official compiler too,
then compares exit code and stdout pairwise. Diverging programs are kept under
`--keep` (default: a fresh directory under `$TMPDIR`) with their outputs; a
program that fails to build under every compiler is reported as INVALID and
never counted clean. With `--oracle`, `--minimize` ddmin's a program while any
odinc/oracle (or direct/SSA) disagreement persists, dropping whole `// op`
blocks; without it, only direct/SSA divergence is minimized.

## Exactness conventions

- Every value is printed as the hex of the integer it transmutes to: f16 as
  `%04x`, f32 as `%08x`, f64 as `%016x`; matrices and vectors element by element
  in storage order, quaternions as x/y/z/w, complexes as real/imag.
- NaNs are canonicalized before printing (any NaN prints as the quiet NaN bit
  pattern): the language does not specify NaN payloads, so a payload difference
  is not a divergence. Everything else - signed zeros, infinities, subnormals -
  is compared exactly.
- Random runtime values are exact integer bit patterns transmuted into the
  math type (finite exponents, occasional zeros/subnormals/powers of two), so
  the source literal cannot round differently.
- File-scope constants use decimal literals that are exactly representable
  (small integers, dyadics) plus deliberately inexact ones (`0.1`,
  `1.0/3.0`) to exercise constant rounding; the reference evaluates constant
  expressions exactly and rounds once.

## Coverage

Per seed (chosen by the seed): file-scope constants of a random matrix type -
a literal, a scalar broadcast `M(2)`, and a broadcast of a folded constant
`M(1.0/3.0)` - plus quaternion and complex constants (`1+2i+3j+4k`,
`quaternion(imag=..., ...)`, products, `conj`), a vector constant, and a
constant folded into a runtime expression.

Then three random square matrix blocks, each exercising `+ - *` (matrix
product), unary `-`, scalar multiply in both orders, scalar broadcast,
matrix*vector and vector*matrix, transpose, determinant and inverse (on a
diagonally dominant matrix), hadamard product, `==`/`!=` against a matrix and
against a broadcast, compound assignments (`+= -= *=` with a matrix and `*= 2`
with a scalar), and an element-type conversion; a rectangular block
(`[2,3]x[3,2]`, `[3,4]x[4,2]`) with both product directions when the shapes
compose, matrix*vector, transpose, hadamard and outer product; one or two
quaternion blocks (`+ - * /`, unary `-`, scalar multiply, `conj`, `abs`,
`real/imag/jmag/kmag`, dot, length, normalize, rotate a vector, `.xyz`/`.w`,
equality, compound assignments, conversions between quaternion types); one or
two complex blocks (the same arithmetic, `conj`, `abs`, `real`, `imag`,
equality, compound assignments, conversions); and a vector block
(`+ - *`, unary `-`, dot, length, normalize, cross for `[3]`, outer product,
equality, compound assignment).

## Results

With the generator revision of this document, sweep `0..519` (520 seeds, jobs 2,
`--oracle`, three-way comparison) is **520 clean, 0 diverged, 0 INVALID,
0 TIMEOUT** (2026-12-23). The development rounds that led there: the first
sweep of 30 seeds found the quaternion `abs` 1-ulp divergence (seeds 7, 22); a
10-seed sweep after adding compound assignments found the f16 matrix `*=` NaN
divergence; before the first fixes, seed 0 alone carried two classes
(matrix 4x4 f32 product rounding and quaternion division rounding).


## Divergences found and fixed

Each entry: shape, root cause, fix, e2e twin (direct + SSA).

| shape | root cause | fix | e2e |
|-------|------------|-----|-----|
| `K :: matrix[3,3]f16{0, -3, ..., 0.25, ...}` | a float literal in a constant aggregate kept its default f64 type; the 2-byte slot writer truncated the f64 bit pattern instead of rounding to f16 (only integral elements survived) | `const_value_coerce_scalar` narrows float-to-float constants to the target; `write_const_value_bytes` handles a 2-byte f64 slot as f16 | `f16_matrix_const_aggregate` |
| `K :: (matrix[2,2]f32)(2)` | the constant `.Cast` path had no matrix branch (the conversion-call path did), so the parenthesized cast of a scalar to a matrix was rejected | `const_matrix_from_scalar` shared by the conversion and cast paths | `matrix_const_cast_broadcast` |
| `m := ...; m * -16` | a negated literal was typed `int`, not treated as an untyped constant, so the matrix scalar-operand test failed | `is_negated_numeric_literal` / `const_numeric_operand` accept negated literals and folded constant expressions | `matrix_scalar_neg_diag` |
| `m * (1.0/3.0)`, `c * (1.0/3.0)` | folded constant expressions were not recognized as untyped operands | same helper for matrix operands; complex operand coercion accepts untyped float constant expressions | `matrix_scalar_neg_diag`, `complex_scalar_const_expr` |
| `matrix[2,2]f16(m)`, `M2h(m)` | matrix-to-matrix element-type conversions were rejected by both the cast and the conversion-call paths and unimplemented in both backends | sema accepts same-shape numeric element conversions; the direct emitter converts each element into its destination slot; the SSA backend lowers the same loop | `matrix_convert_elem` |
| `m * 2` with `Inf` elements | the scalar operand was multiplied element-wise; the reference converts it to the diagonal matrix, so off-diagonal `Inf*0` is a NaN | sema desugars matrix `*` scalar into `* diagonal`; the matrix product then follows the reference | `matrix_scalar_neg_diag` |
| `m *= 2`, `m += 2`, `m -= 2` | compound assignment broadcast the scalar element-wise instead of using the diagonal matrix | the compound path converts the scalar operand to the matrix type like the binary path | `matrix_scalar_neg_diag` |
| `matrix[4,4]f32 * matrix[4,4]f32` 1-ulp | the reference's SIMD-able matrix product reduces dot products pairwise (`llvm_vector_mul_pairwise_reduce_add`), odinc accumulated left to right | `types.matrix_is_simdable` + the pairwise tree in the direct emitter's and the SSA lowerer's matrix product | `matrix_simd_dot_order` |
| `q0 / q1` 1-ulp | odinc divided the conjugate product by the squared norm; the reference runtime (`quo_quaternionN`) computes `invmag2` first and evaluates each part left to right | the direct emitter evaluates the runtime's exact expression (f16 quaternions in f32, narrowed once) | `quaternion_div_abs_rounding` |
| `q0 * q1` 1-ulp (f32/f16) | the term order in the product differed from `mul_quaternionN` (`r0*q0 - r1*q1 - ...`, first product as the start) | same expression, matching signs and order | `quaternion_div_abs_rounding` (via the division) |
| `abs(q)` 1-ulp | the magnitude summed in storage order (x, y, z, w); the runtime sums real, imag, jmag, kmag | reordered the f16/f32/f64 abs accumulation | `quaternion_div_abs_rounding` |
| `K :: conj(1.5+2.5i)` | `conj` was not constant-evaluable | added to the constant evaluator (negates the imaginary parts, exact values included) | (covered by `constant_section` seeds) |

## Documented remaining gaps (not odinc bugs fixed here)

- **Cross-shape matrix conversions**: the reference accepts same-element-count
  conversions between different shapes (`matrix[2,3]` <-> `matrix[3,2]`,
  square -> bigger square with an identity-completed diagonal, ...). Its
  semantics come from the reference's LLVM lowering and are shape-dependent
  (probes show raw storage reinterpretation for `[2,3] -> [3,2]` but an
  identity-completed logical copy for `[1,4] -> [2,2]`). odinc only converts
  same-shape matrices; the other shapes are rejected.
- **Complex matrix element conversions** (`matrix[2,2]f32` -> `matrix[2,2]complex64`):
  the element rule would need complex lane conversion in both codegens.
- **`#row_major` matrices** are not generated: the reference does not mix them
  with column-major operands in binary expressions either, and the layout
  surface is covered by the operand generator's struct work.
- **Typed scalar operands**: the reference allows only *untyped* scalars as
  matrix/quaternion/complex operands (`m * f32(2)` is rejected, `m * 2` is
  not). odinc still accepts a typed scalar whose type equals the element type;
  it computes the same value, so this is a conformance gap, not a
  miscomputation. The generator only emits untyped operands.
- **Complex matrices** (`matrix[I,J]complex64`) are not generated; the complex
  scalar and quaternion surfaces are.
