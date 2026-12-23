// Exact untyped-float constants.
//
// An untyped float constant is exact in Odin: `0.1 + 0.2 == 0.3` holds
// because the decimal values are exact decimal fractions, not their f64
// approximations. f64 alone cannot represent most decimal fractions, so a
// Const_Value carries an optional exact rational (`Const_Value.exact`) next
// to the f64. The f64 is always the correctly rounded value of the exact
// one; it is what every consumer that does not ask for exactness sees.
//
// To keep the constant evaluator fast, `exact` is only populated for values
// that are NOT exactly representable as f64, or for results computed from
// such a value. A value without `exact` whose f64 is the true value converts
// back to an exact rational on demand (`exact_of_const`).
//
// Folding is bounded: past EXACT_FLOAT_MAX_BITS the exact value is dropped
// and the constant continues as its rounded f64 (`float_rounded`), so a
// pathological expression (repeatedly squaring a non-dyadic fraction) cannot
// grow the numerator/denominator without limit.

package sema

import big "core:math/big"
import "../ast"
import "../types"

// Maximum combined bit length of an exact rational's numerator and
// denominator. A few kilobytes per value; past it folding falls back to f64.
EXACT_FLOAT_MAX_BITS :: 4096

// exact_new_rat allocates an empty rational from the compilation allocator
// (an arena in the driver, so it lives as long as the other const payloads).
@(private)
exact_new_rat :: proc() -> ^big.Rat {
	return new(big.Rat)
}

// exact_from_f64 returns the exact rational value of a finite f64, or nil for
// an infinity or NaN.
@(private)
exact_from_f64 :: proc(f: f64) -> ^big.Rat {
	if f != f || (f - f) != 0 {
		return nil
	}
	r := exact_new_rat()
	big.rat_set_f64(r, f)
	return r
}

// exact_from_u128 returns hi*2^64+lo as an exact rational, negated if asked.
@(private)
exact_from_u128 :: proc(lo, hi: u64, negative: bool) -> ^big.Rat {
	m := (u128(hi) << 64) | u128(lo)
	if m == 0 {
		return exact_from_f64(0)
	}
	num: big.Int
	buf: [40]u8
	digits := u128_to_decimal(buf[:], m)
	big.string_to_int(&num, digits, 10)
	r := exact_new_rat()
	big.rat_set_int(r, &num)
	if negative {
		big.rat_neg(r, r)
	}
	return r
}

@(private)
u128_to_decimal :: proc(buf: []u8, v: u128) -> string {
	// Decimal digits, most significant first, without core:fmt's formatting
	// machinery (this is only ever a plain unsigned integer).
	if v == 0 {
		buf[0] = '0'
		return string(buf[:1])
	}
	tmp: [40]u8
	n := 0
	rest := v
	for rest > 0 {
		tmp[n] = u8('0' + u8(rest % 10))
		n += 1
		rest /= 10
	}
	for i in 0 ..< n {
		buf[i] = tmp[n - 1 - i]
	}
	return string(buf[:n])
}

// exact_int_mul_pow10 multiplies x by 10^k.
@(private)
exact_int_mul_pow10 :: proc(x: ^big.Int, k: int) {
	left := k
	for left >= 19 {
		big.int_mul_digit(x, x, big.DIGIT(10_000_000_000_000_000_000))
		left -= 19
	}
	if left <= 0 {
		return
	}
	p: u64 = 1
	for _ in 0 ..< left {
		p *= 10
	}
	big.int_mul_digit(x, x, big.DIGIT(p))
}

// decimal_is_f64_exact is a cheap sufficient test that m * 10^exp is exactly
// representable as f64. It is conservative: false only means "unknown", the
// caller then checks the full rational.
@(private)
decimal_is_f64_exact :: proc(mant: u128, exp: i32) -> bool {
	m := mant
	e := i64(exp)
	if m == 0 {
		return true
	}
	for m % 10 == 0 {
		m /= 10
		e += 1
	}
	c2 := i64(0)
	for m % 2 == 0 {
		m /= 2
		c2 += 1
	}
	c5 := i64(0)
	for m % 5 == 0 {
		m /= 5
		c5 += 1
	}
	k5 := c5 + e
	e2 := c2 + e
	if k5 < 0 {
		return false
	}
	for _ in 0 ..< k5 {
		if m > max(u128) / 5 {
			return false
		}
		m *= 5
	}
	// Stay well inside the normal f64 range: outside it the simple 53-bit
	// significand test is no longer sufficient (subnormals, overflow).
	if m >= (u128(1) << 53) || e2 < -1000 || e2 > 900 {
		return false
	}
	return true
}

// exact_from_decimal builds mant * 10^exp exactly, or nil when the value cannot
// be held within the folding cap (so the caller keeps the f64).
@(private)
exact_from_decimal :: proc(mant_lo, mant_hi: u64, exp: i32) -> ^big.Rat {
	m := (u128(mant_hi) << 64) | u128(mant_lo)
	if m == 0 {
		return exact_from_f64(0)
	}
	abs_exp := i64(exp) if exp >= 0 else -i64(exp)
	// 4 bits per decimal digit is an upper bound for log2(10) = 3.32.
	if abs_exp * 4 + 128 > EXACT_FLOAT_MAX_BITS {
		return nil
	}
	num, den: big.Int
	buf: [40]u8
	big.string_to_int(&num, u128_to_decimal(buf[:], m), 10)
	big.set(&den, u64(1))
	if exp >= 0 {
		exact_int_mul_pow10(&num, int(exp))
	} else {
		exact_int_mul_pow10(&den, int(-exp))
	}
	r := exact_new_rat()
	big.rat_set_frac_int(r, &num, &den)
	return r
}

@(private)
exact_is_zero :: proc(r: ^big.Rat) -> bool {
	return big.rat_is_zero(r)
}

@(private)
exact_is_negative :: proc(r: ^big.Rat) -> bool {
	return r.a.sign == .Negative
}

// exact_binary applies one rational arithmetic operator; nil only when the
// operator is not an arithmetic one.
@(private)
exact_binary :: proc(op: ast.Binary_Op, a, b: ^big.Rat) -> ^big.Rat {
	res := exact_new_rat()
	#partial switch op {
	case .Add:
		big.rat_add_rat(res, a, b)
	case .Sub:
		big.rat_sub_rat(res, a, b)
	case .Mul:
		big.rat_mul_rat(res, a, b)
	case .Quo:
		big.rat_div_rat(res, a, b)
	case:
		return nil
	}
	return res
}

@(private)
exact_neg :: proc(r: ^big.Rat) -> ^big.Rat {
	out := exact_new_rat()
	big.rat_neg(out, r)
	return out
}

@(private)
exact_abs :: proc(r: ^big.Rat) -> ^big.Rat {
	out := exact_new_rat()
	big.rat_abs(out, r)
	return out
}

// exact_compare returns -1, 0 or 1 for a < b, a == b, a > b.
@(private)
exact_compare :: proc(a, b: ^big.Rat) -> int {
	cmp, _ := big.rat_compare(a, b)
	return cmp
}

// exact_to_f64 rounds to the nearest f64 (ties to even), correctly.
@(private)
exact_to_f64 :: proc(r: ^big.Rat) -> f64 {
	f, _, _ := big.rat_to_f64(r)
	return f
}

// exact_over_cap reports whether the numerator plus denominator outgrew the
// folding cap.
@(private)
exact_over_cap :: proc(r: ^big.Rat) -> bool {
	nb, _ := big.count_bits(&r.a)
	db, _ := big.count_bits(&r.b)
	return nb + db > EXACT_FLOAT_MAX_BITS
}

// exact_to_u128 truncates toward zero and reports whether the magnitude fits
// 128 bits. `negative` is the value's sign.
@(private)
exact_to_u128 :: proc(r: ^big.Rat) -> (lo, hi: u64, negative: bool, ok: bool) {
	negative = exact_is_negative(r)
	if exact_is_zero(r) {
		return 0, 0, false, true
	}
	mag := exact_abs(r)
	q, rem: big.Int
	big.int_divmod(&q, &rem, &mag.a, &mag.b)
	if bits, _ := big.count_bits(&q); bits > 128 {
		return 0, 0, negative, false
	}
	digits, _ := big.int_to_string(&q)
	v: u128
	for ch in digits {
		if ch < '0' || ch > '9' {
			continue
		}
		d := u128(ch - '0')
		if v > (max(u128) - d) / 10 {
			return 0, 0, negative, false
		}
		v = v * 10 + d
	}
	return u64(v), u64(v >> 64), negative, true
}

// exact_midpoint returns the exact midpoint of two finite f64 values.
@(private)
exact_midpoint :: proc(lo, hi: f64) -> ^big.Rat {
	a := exact_from_f64(lo)
	b := exact_from_f64(hi)
	sum := exact_new_rat()
	big.rat_add_rat(sum, a, b)
	two := exact_new_rat()
	big.rat_set_u64(two, 2)
	out := exact_new_rat()
	big.rat_div_rat(out, sum, two)
	return out
}

@(private)
f32_next_up :: proc(x: f32) -> f32 {
	return transmute(f32)(transmute(u32)x + 1)
}

@(private)
f32_prev_down :: proc(x: f32) -> f32 {
	return transmute(f32)(transmute(u32)x - 1)
}

// exact_round_f32 rounds the magnitude of r (non-negative) to the nearest
// f32, ties to even, in one step (no double rounding through f64).
@(private)
exact_round_f32 :: proc(r: ^big.Rat) -> f32 {
	f := exact_to_f64(r)
	c := f32(f)
	if (f - f) != 0 || (f64(c) - f64(c)) != 0 { // infinity
		return c
	}
	for {
		cr := exact_from_f64(f64(c))
		cmp := exact_compare(r, cr)
		if cmp == 0 {
			return c
		}
		if cmp > 0 {
			next := f32_next_up(c)
			if (f64(next) - f64(next)) != 0 {
				return c
			}
			mid := exact_midpoint(f64(c), f64(next))
			mc := exact_compare(r, mid)
			if mc < 0 {
				return c
			}
			if mc > 0 {
				c = next
				continue
			}
			return next if (transmute(u32)c & 1) == 1 else c
		}
		prev := f32_prev_down(c)
		mid := exact_midpoint(f64(prev), f64(c))
		mc := exact_compare(r, mid)
		if mc > 0 {
			return c
		}
		if mc < 0 {
			c = prev
			continue
		}
		return c if (transmute(u32)c & 1) == 0 else prev
	}
}

@(private)
f16_next_up :: proc(x: f16) -> f16 {
	return transmute(f16)(transmute(u16)x + 1)
}

@(private)
f16_prev_down :: proc(x: f16) -> f16 {
	return transmute(f16)(transmute(u16)x - 1)
}

// exact_round_f16 rounds the magnitude of r (non-negative) to the nearest
// f16, ties to even, in one step.
@(private)
exact_round_f16 :: proc(r: ^big.Rat) -> f16 {
	f := exact_to_f64(r)
	c := transmute(f16)u16(types.f64_to_f16_bits(f))
	if (f - f) != 0 || (types.f16_bits_to_f64(transmute(u16)c) - types.f16_bits_to_f64(transmute(u16)c)) != 0 { // infinity
		return c
	}
	for {
		cr := exact_from_f64(types.f16_bits_to_f64(transmute(u16)c))
		cmp := exact_compare(r, cr)
		if cmp == 0 {
			return c
		}
		if cmp > 0 {
			next := f16_next_up(c)
			if (types.f16_bits_to_f64(transmute(u16)next) - types.f16_bits_to_f64(transmute(u16)next)) != 0 {
				return c
			}
			mid := exact_midpoint(types.f16_bits_to_f64(transmute(u16)c), types.f16_bits_to_f64(transmute(u16)next))
			mc := exact_compare(r, mid)
			if mc < 0 {
				return c
			}
			if mc > 0 {
				c = next
				continue
			}
			return next if (transmute(u16)c & 1) == 1 else c
		}
		prev := f16_prev_down(c)
		mid := exact_midpoint(types.f16_bits_to_f64(transmute(u16)prev), types.f16_bits_to_f64(transmute(u16)c))
		mc := exact_compare(r, mid)
		if mc > 0 {
			return c
		}
		if mc < 0 {
			c = prev
			continue
		}
		return c if (transmute(u16)c & 1) == 0 else prev
	}
}

// exact_round_to_kind rounds r to the precision of an F16/F32/F64 type,
// returning the f64 image of the rounded value.
@(private)
exact_round_to_kind :: proc(r: ^big.Rat, kind: types.Kind) -> f64 {
	negative := exact_is_negative(r)
	mag := exact_abs(r)
	value: f64
	#partial switch kind {
	case .F16:
		value = types.f16_bits_to_f64(transmute(u16)exact_round_f16(mag))
	case .F32:
		value = f64(exact_round_f32(mag))
	case:
		value = exact_to_f64(mag)
	}
	return -value if negative else value
}

// exact_of_const returns the exact rational value of a float Const_Value, or
// false when only a rounded f64 magnitude is known (a wide integer coerced to
// float, a typed float, or a value dropped by the folding cap).
@(private)
exact_of_const :: proc(v: Const_Value) -> (^big.Rat, bool) {
	if v.exact != nil {
		return v.exact, true
	}
	if v.float_rounded {
		return nil, false
	}
	r := exact_from_f64(v.float_value)
	if r == nil {
		return nil, false
	}
	return r, true
}

// const_with_exact wraps a rational result as a float Const_Value of the
// given type, applying the folding cap.
@(private)
const_with_exact :: proc(type_id: types.ID, r: ^big.Rat) -> Const_Value {
	out := Const_Value {
		type        = type_id,
		float_value = exact_to_f64(r),
		exact       = r,
	}
	if exact_over_cap(r) {
		out.exact = nil
		out.float_rounded = true
	}
	return out
}

// const_float_literal builds the Const_Value of a float literal, keeping the
// exact decimal value only when f64 is not exact.
@(private)
const_float_literal :: proc(e: ^ast.Expr) -> Const_Value {
	out := Const_Value{type = types.F64, float_value = e.float_value}
	if !e.float_exact {
		return out
	}
	mant := (u128(e.float_mant_hi) << 64) | u128(e.float_mant_lo)
	if decimal_is_f64_exact(mant, e.float_exp10) {
		// The f64 is the exact value: keep the fast path.
		return out
	}
	r := exact_from_decimal(e.float_mant_lo, e.float_mant_hi, e.float_exp10)
	if r == nil {
		return out
	}
	fv, is_exact, _ := big.rat_to_f64(r)
	if is_exact {
		return out
	}
	out.float_value = fv
	out.exact = r
	return out
}

// const_float_compare compares two float constants exactly when at least one
// carries an exact value; ok=false means fall back to the f64 images.
@(private)
const_float_compare :: proc(a, b: Const_Value) -> (cmp: int, ok: bool) {
	if a.exact == nil && b.exact == nil {
		return 0, false
	}
	ar, a_ok := exact_of_const(a)
	if !a_ok {
		return 0, false
	}
	br, b_ok := exact_of_const(b)
	if !b_ok {
		return 0, false
	}
	return exact_compare(ar, br), true
}

// const_float_binary_exact evaluates an arithmetic operator exactly when at
// least one operand carries an exact value.
@(private)
const_float_binary_exact :: proc(op: ast.Binary_Op, a, b: Const_Value, type_id: types.ID) -> (Const_Value, bool) {
	if a.exact == nil && b.exact == nil {
		return {}, false
	}
	ar, a_ok := exact_of_const(a)
	if !a_ok {
		return {}, false
	}
	br, b_ok := exact_of_const(b)
	if !b_ok {
		return {}, false
	}
	r := exact_binary(op, ar, br)
	if r == nil {
		return {}, false
	}
	return const_with_exact(type_id, r), true
}

// const_int_to_untyped_float converts an integer constant to an untyped float
// constant, exactly when the integer's value is exactly known.
@(private)
const_int_to_untyped_float :: proc(tt: ^types.Table, v: Const_Value) -> Const_Value {
	if types.is_float(tt, v.type) {
		return v
	}
	out := Const_Value{type = types.F64}
	r, r_ok := exact_of_int_const(tt, v)
	if r_ok {
		out.exact = r
		out.float_value = exact_to_f64(r)
	} else {
		out.float_value = v.float_value
		out.float_rounded = true
	}
	return out
}

// exact_of_int_const returns the exact value of an integer constant, or false
// for a wide integer whose exact magnitude is no longer stored.
@(private)
exact_of_int_const :: proc(tt: ^types.Table, v: Const_Value) -> (^big.Rat, bool) {
	if v.int_wide && v.float_value != 0 {
		// Beyond 128 bits: only the float magnitude is known.
		return nil, false
	}
	neg := const_small_value_is_negative(tt, v)
	lo, hi := v.int_value, v.int_hi
	if neg {
		if types.integer_size(tt, v.type) < 16 {
			// Narrow values are sign-extended in the low word.
			m := u128(-i128(i64(v.int_value)))
			lo, hi = u64(m), u64(m >> 64)
		} else {
			m_lo := 0 - lo
			m_hi := 0 - hi - (u64(1) if lo != 0 else u64(0))
			lo, hi = m_lo, m_hi
		}
	}
	r := exact_from_u128(lo, hi, neg)
	return r, r != nil
}

// ---- Complex and quaternion lanes ----
//
// A complex/quaternion constant keeps one f64 per component plus an optional
// exact rational per component: `exact` is the real (w) lane, the Const_Value
// fields imag_exact/j_exact/k_exact are the x/y/z lanes. Exactness is only
// tracked where it is known: a lane without an exact rational is the f64
// itself, unless float_rounded says the value was rounded (then the f64 is an
// image of an unknown exact value).

// exact_lane_count is the number of meaningful components of a numeric type.
@(private)
exact_lane_count :: proc(tt: ^types.Table, type_id: types.ID) -> int {
	if types.is_quaternion(tt, type_id) { return 4 }
	if types.is_complex(tt, type_id) { return 2 }
	return 1
}

// exact_lane_of returns component `lane` of v exactly, when known. Lanes past
// the value's component count are zero.
@(private)
exact_lane_of :: proc(tt: ^types.Table, v: Const_Value, lane: int) -> (^big.Rat, bool) {
	if lane >= exact_lane_count(tt, v.type) {
		return exact_new_rat(), true // zero
	}
	if lane == 0 {
		if types.is_integer(tt, v.type) || types.is_enum(tt, v.type) {
			return exact_of_int_const(tt, v)
		}
		return exact_of_const(v)
	}
	ex: ^big.Rat
	f: f64
	switch lane {
	case 1: ex, f = v.imag_exact, v.imag_value
	case 2: ex, f = v.j_exact, v.j_value
	case 3: ex, f = v.k_exact, v.k_value
	}
	if ex != nil {
		return ex, true
	}
	if v.float_rounded {
		return nil, false
	}
	r := exact_from_f64(f)
	return r, r != nil
}

// exact_lanes_of returns all four components of v exactly, padded with zeros.
@(private)
exact_lanes_of :: proc(tt: ^types.Table, v: Const_Value) -> (lanes: [4]^big.Rat, ok: bool) {
	for i in 0 ..< 4 {
		r, r_ok := exact_lane_of(tt, v, i)
		if !r_ok {
			return lanes, false
		}
		lanes[i] = r
	}
	return lanes, true
}

// exact_has_lanes reports whether any component of v carries an exact value.
@(private)
exact_has_lanes :: proc(v: Const_Value) -> bool {
	return v.exact != nil || v.imag_exact != nil || v.j_exact != nil || v.k_exact != nil
}

@(private)
exact_set_lane :: proc(v: ^Const_Value, lane: int, r: ^big.Rat) {
	switch lane {
	case 0: v.exact = r
	case 1: v.imag_exact = r
	case 2: v.j_exact = r
	case 3: v.k_exact = r
	}
}

@(private)
exact_add :: proc(a, b: ^big.Rat) -> ^big.Rat {
	return exact_binary(.Add, a, b)
}

@(private)
exact_sub :: proc(a, b: ^big.Rat) -> ^big.Rat {
	return exact_binary(.Sub, a, b)
}

@(private)
exact_mul :: proc(a, b: ^big.Rat) -> ^big.Rat {
	return exact_binary(.Mul, a, b)
}

@(private)
exact_div :: proc(a, b: ^big.Rat) -> ^big.Rat {
	return exact_binary(.Quo, a, b)
}

// exact_quat_mul multiplies two four-lane quaternions (complex operands are
// their first two lanes).
@(private)
exact_quat_mul :: proc(a, b: [4]^big.Rat) -> [4]^big.Rat {
	return [4]^big.Rat{
		exact_sub(exact_sub(exact_sub(exact_mul(a[0], b[0]), exact_mul(a[1], b[1])), exact_mul(a[2], b[2])), exact_mul(a[3], b[3])),
		exact_sub(exact_add(exact_add(exact_mul(a[0], b[1]), exact_mul(a[1], b[0])), exact_mul(a[2], b[3])), exact_mul(a[3], b[2])),
		exact_sub(exact_add(exact_add(exact_mul(a[0], b[2]), exact_mul(a[2], b[0])), exact_mul(a[3], b[1])), exact_mul(a[1], b[3])),
		exact_sub(exact_add(exact_add(exact_mul(a[0], b[3]), exact_mul(a[3], b[0])), exact_mul(a[1], b[2])), exact_mul(a[2], b[1])),
	}
}

// const_cq_from_lanes builds a complex/quaternion constant from exact
// components. A component past the folding cap keeps only its rounded f64.
// A float image that is negative zero.  big.Rat has no signed zero, so an
// exactly-zero component keeps the sign of the IEEE evaluation instead.
@(private)
f64_is_neg_zero :: proc(x: f64) -> bool {
	return x == 0 && transmute(u64)(x) >> 63 == 1
}

@(private)
const_cq_from_lanes :: proc(type_id: types.ID, lanes: [4]^big.Rat, ieee: [4]f64 = {}) -> Const_Value {
	out := Const_Value{type = type_id}
	images: [4]f64
	for r, i in lanes {
		if r == nil { continue }
		images[i] = exact_to_f64(r)
		if exact_is_zero(r) && f64_is_neg_zero(ieee[i]) {
			images[i] = ieee[i]
		}
		if exact_over_cap(r) {
			out.float_rounded = true
			continue
		}
		exact_set_lane(&out, i, r)
	}
	out.float_value = images[0]
	out.imag_value = images[1]
	out.j_value = images[2]
	out.k_value = images[3]
	return out
}

// const_cq_binary_exact folds a complex/quaternion arithmetic operator
// exactly when every component of both operands is exactly known.
@(private)
const_cq_binary_exact :: proc(tt: ^types.Table, op: ast.Binary_Op, a, b: Const_Value, type_id: types.ID) -> (Const_Value, bool) {
	la, la_ok := exact_lanes_of(tt, a)
	lb, lb_ok := exact_lanes_of(tt, b)
	if !la_ok || !lb_ok {
		return {}, false
	}
	if !exact_has_lanes(a) && !exact_has_lanes(b) {
		return {}, false
	}
	res: [4]^big.Rat
	fa := [4]f64{a.float_value, a.imag_value, a.j_value, a.k_value}
	fb := [4]f64{b.float_value, b.imag_value, b.j_value, b.k_value}
	ieee: [4]f64
	#partial switch op {
	case .Add:
		for i in 0 ..< 4 { res[i] = exact_add(la[i], lb[i]) }
		for i in 0 ..< 4 { ieee[i] = fa[i] + fb[i] }
	case .Sub:
		for i in 0 ..< 4 { res[i] = exact_sub(la[i], lb[i]) }
		for i in 0 ..< 4 { ieee[i] = fa[i] - fb[i] }
	case .Mul:
		res = exact_quat_mul(la, lb)
		if types.is_complex(tt, type_id) {
			ieee[0] = fa[0]*fb[0] - fa[1]*fb[1]
			ieee[1] = fa[0]*fb[1] + fa[1]*fb[0]
		} else {
			ieee[0] = fa[0]*fb[0] - fa[1]*fb[1] - fa[2]*fb[2] - fa[3]*fb[3]
			ieee[1] = fa[0]*fb[1] + fa[1]*fb[0] + fa[2]*fb[3] - fa[3]*fb[2]
			ieee[2] = fa[0]*fb[2] - fa[1]*fb[3] + fa[2]*fb[0] + fa[3]*fb[1]
			ieee[3] = fa[0]*fb[3] + fa[1]*fb[2] - fa[2]*fb[1] + fa[3]*fb[0]
		}
	case .Quo:
		den := exact_add(exact_add(exact_mul(lb[0], lb[0]), exact_mul(lb[1], lb[1])), exact_add(exact_mul(lb[2], lb[2]), exact_mul(lb[3], lb[3])))
		if exact_is_zero(den) {
			return {}, false
		}
		conj := [4]^big.Rat{lb[0], exact_neg(lb[1]), exact_neg(lb[2]), exact_neg(lb[3])}
		prod := exact_quat_mul(la, conj)
		for i in 0 ..< 4 { res[i] = exact_div(prod[i], den) }
	case:
		return {}, false
	}
	return const_cq_from_lanes(type_id, res, ieee), true
}

// const_cq_equal_exact compares two complex/quaternion constants exactly.
// ok=false means the comparison could not be made exact (NaN or an unknown
// rounded component): the caller falls back to the f64 images.
@(private)
const_cq_equal_exact :: proc(tt: ^types.Table, a, b: Const_Value) -> (equal: bool, ok: bool) {
	la, la_ok := exact_lanes_of(tt, a)
	lb, lb_ok := exact_lanes_of(tt, b)
	if !la_ok || !lb_ok {
		return false, false
	}
	for i in 0 ..< 4 {
		if exact_compare(la[i], lb[i]) != 0 {
			return false, true
		}
	}
	return true, true
}

// const_cq_round_lanes rounds every component of v to the precision of a
// concrete element kind and drops the exact values: a typed constant is no
// longer exact, and later arithmetic happens in the type's precision.
@(private)
const_cq_round_lanes :: proc(tt: ^types.Table, v: Const_Value, kind: types.Kind) -> Const_Value {
	out := v
	lanes: [4]^big.Rat
	for i in 0 ..< 4 {
		r, r_ok := exact_lane_of(tt, v, i)
		if !r_ok {
			continue
		}
		rounded := exact_round_to_kind(r, kind)
		if exact_is_zero(r) {
			// keep a negative zero from the IEEE image (big.Rat has none)
			switch i {
			case 0: if f64_is_neg_zero(out.float_value) { rounded = out.float_value }
			case 1: if f64_is_neg_zero(out.imag_value) { rounded = out.imag_value }
			case 2: if f64_is_neg_zero(out.j_value) { rounded = out.j_value }
			case 3: if f64_is_neg_zero(out.k_value) { rounded = out.k_value }
			}
		}
		switch i {
		case 0: out.float_value = rounded
		case 1: out.imag_value = rounded
		case 2: out.j_value = rounded
		case 3: out.k_value = rounded
		}
	}
	out.exact = nil
	out.imag_exact = nil
	out.j_exact = nil
	out.k_exact = nil
	out.float_rounded = true
	return out
}
