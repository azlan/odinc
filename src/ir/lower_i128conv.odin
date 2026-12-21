package ir

import "../types"

// Exact 128-bit integer <-> floating-point conversions (M8.147).
//
// The direct emitter's sequences (emit_i128_mag_to_f64 /
// emit_f64x_to_i128 in module_emit.odin) are branched, so they cannot be
// selected as single MIR ops; here they are mirrored as branchless IR
// instruction sequences over the two 64-bit words, so both selection and
// the interpreter execute them with ordinary scalar ops:
//
//   - i128/u128 -> f64 extracts the top 53 bits of the magnitude with a
//     guard bit and a sticky OR of the discarded low bits, rounds ties to
//     even, and renormalizes a mantissa that rounds up to 2^53. The
//     conversion to f32 then truncates that f64, exactly as the direct
//     emitter does (cvtsd2ss): the oracle double-rounds identically, so
//     this is bit-exact against both backends.
//   - f32/f64 -> i128/u128 widens to f64, saturates at 2^127 (signed) or
//     2^128 (unsigned), and rebuilds the magnitude as hi = trunc(a*2^-64),
//     lo = trunc(a - f64(hi)*2^64). hi is exact because it derives from a
//     53-bit mantissa (f64(hi) never rounds), and the subtraction is exact
//     because both terms are multiples of 2^(E-52) (E = exponent of a),
//     so the remainder needs at most 52 significand bits. Every shift in
//     the branchless form keeps its selected amount below 64, which is
//     what makes the checked-shift (selection) and masked-shift (interp)
//     semantics agree on the selected values.
//
// NaN follows the direct emitter bit-for-bit (the cvttsd2si indefinite
// value leaks through the unordered-compare path): +NaN converts as if
// it were 2^63 in magnitude. The oracle instead saturates NaN by sign,
// like an overflow; that divergence is pre-existing in the direct
// backend and the SSA expansion deliberately matches the direct one.

@(private)
conv128_is_i128 :: proc(l: ^Lowerer, t: types.ID) -> bool {
	k := types.kind_of(l.tt, t)
	return k == .I128 || k == .U128
}

@(private)
conv128_u64 :: proc(l: ^Lowerer, v: u64) -> Value_ID {
	return const_int(&l.b, types.U64, v)
}

@(private)
conv128_f64_bits :: proc(l: ^Lowerer, bits: u64) -> Value_ID {
	return convert(&l.b, .Bitcast, types.F64, conv128_u64(l, bits))
}

// conv128_nz_bit is 1 when x != 0 else 0, as a U64 value.
@(private)
conv128_nz_bit :: proc(l: ^Lowerer, x: Value_ID) -> Value_ID {
	neg := binary(&l.b, .Sub, types.U64, conv128_u64(l, 0), x)
	o := binary(&l.b, .Or, types.U64, x, neg)
	return binary(&l.b, .Shr, types.U64, o, conv128_u64(l, 63))
}

// conv128_mag_to_f64 converts the unsigned magnitude (lo, hi) to f64 with
// round-to-nearest-even. The discarded hi == 0 case (where the shift
// count computed from clz wraps) is overwritten by the plain u64 path at
// the end, mirroring the direct emitter's u64 shortcut.
@(private)
conv128_mag_to_f64 :: proc(l: ^Lowerer, lo, hi: Value_ID) -> Value_ID {
	b := &l.b
	clz := unary(b, .Clz, types.U64, hi)
	hb := binary(b, .Sub, types.U64, conv128_u64(l, 63), clz)
	// s = total_bits - 53 = hb + 12: the magnitude is shifted right by s
	// to land its top 53 bits in mant.
	s := binary(b, .Add, types.U64, hb, conv128_u64(l, 12))
	s_hi := icmp(b, .Uge, types.BOOL, s, conv128_u64(l, 64))
	// The guard/sticky split is at s > 64, not s >= 64: at s == 64 the
	// guard bit is lo's top bit (the direct emitter's s2 == 0 case).
	s_gt := icmp(b, .Ugt, types.BOOL, s, conv128_u64(l, 64))
	// mantissa, split on whether the shift crosses the word boundary
	s64 := binary(b, .Sub, types.U64, s, conv128_u64(l, 64))
	mant_hi := binary(b, .Shr, types.U64, hi, s64)
	shl_amt := binary(b, .Sub, types.U64, conv128_u64(l, 64), s)
	mant_lo := binary(b, .Or, types.U64,
		binary(b, .Shl, types.U64, hi, shl_amt),
		binary(b, .Shr, types.U64, lo, s))
	mant := select_value(b, types.U64, s_hi, mant_hi, mant_lo)
	// guard bit: the first discarded bit, at position s-1
	g_lo_amt := binary(b, .Sub, types.U64, s, conv128_u64(l, 1))
	guard_lo := binary(b, .And, types.U64,
		binary(b, .Shr, types.U64, lo, g_lo_amt), conv128_u64(l, 1))
	guard_hi := binary(b, .And, types.U64,
		binary(b, .Shr, types.U64, hi, binary(b, .Sub, types.U64, s, conv128_u64(l, 65))),
		conv128_u64(l, 1))
	guard := select_value(b, types.U64, s_gt, guard_hi, guard_lo)
	// sticky: any discarded bit below the guard set
	mask_lo := binary(b, .Sub, types.U64,
		binary(b, .Shl, types.U64, conv128_u64(l, 1), g_lo_amt), conv128_u64(l, 1))
	sticky_lo := conv128_nz_bit(l, binary(b, .And, types.U64, lo, mask_lo))
	mask_hi := binary(b, .Sub, types.U64,
		binary(b, .Shl, types.U64, conv128_u64(l, 1), binary(b, .Sub, types.U64, s64, conv128_u64(l, 1))),
		conv128_u64(l, 1))
	sticky_hi := binary(b, .Or, types.U64,
		conv128_nz_bit(l, binary(b, .And, types.U64, hi, mask_hi)),
		conv128_nz_bit(l, lo))
	sticky := select_value(b, types.U64, s_gt, sticky_hi, sticky_lo)
	// round ties to even: increment iff guard && (sticky || mant odd)
	round_up := binary(b, .And, types.U64, guard,
		binary(b, .Or, types.U64, sticky, binary(b, .And, types.U64, mant, conv128_u64(l, 1))))
	mant_r := binary(b, .Add, types.U64, mant, round_up)
	// a mantissa that rounds up to 2^53 renormalizes to 2^52, exp + 1
	mant_of := icmp(b, .Eq, types.BOOL, mant_r, conv128_u64(l, 0x20000000000000))
	mant_f := select_value(b, types.U64, mant_of,
		binary(b, .Shr, types.U64, mant_r, conv128_u64(l, 1)), mant_r)
	exp_hb := select_value(b, types.U64, mant_of,
		binary(b, .Add, types.U64, hb, conv128_u64(l, 1)), hb)
	// biased exponent field: (hb + 1 leading bit at 64+hb) + 1023
	exp_bits := binary(b, .Shl, types.U64,
		binary(b, .Add, types.U64, exp_hb, conv128_u64(l, 1087)), conv128_u64(l, 52))
	bits := binary(b, .Or, types.U64, exp_bits,
		binary(b, .Sub, types.U64, mant_f, conv128_u64(l, 0x10000000000000)))
	f := convert(b, .Bitcast, types.F64, bits)
	f64_lo := convert(b, .UIToFP, types.F64, lo)
	zero_hi := icmp(b, .Eq, types.BOOL, hi, conv128_u64(l, 0))
	return select_value(b, types.F64, zero_hi, f64_lo, f)
}

// conv128_i128_to_f64 converts a 2-word integer value to f64: negate the
// magnitude for signed negatives and set the sign bit afterwards, as
// emit_i128_to_f64 does.
@(private)
conv128_i128_to_f64 :: proc(l: ^Lowerer, x: Value_ID, signed: bool) -> Value_ID {
	b := &l.b
	lo := pair_lo(b, types.U64, x)
	hi := pair_hi(b, types.U64, x)
	if !signed {
		return conv128_mag_to_f64(l, lo, hi)
	}
	neg_c := icmp(b, .Lt, types.BOOL, hi, conv128_u64(l, 0))
	neg_lo := binary(b, .Sub, types.U64, conv128_u64(l, 0), lo)
	neg_hi := binary(b, .Sub, types.U64,
		binary(b, .Sub, types.U64, conv128_u64(l, 0), hi), conv128_nz_bit(l, lo))
	mag_lo := select_value(b, types.U64, neg_c, neg_lo, lo)
	mag_hi := select_value(b, types.U64, neg_c, neg_hi, hi)
	f := conv128_mag_to_f64(l, mag_lo, mag_hi)
	bits := convert(b, .Bitcast, types.U64, f)
	sign_bit := select_value(b, types.U64, neg_c,
		conv128_u64(l, 0x8000000000000000), conv128_u64(l, 0))
	bits = binary(b, .Or, types.U64, bits, sign_bit)
	return convert(b, .Bitcast, types.F64, bits)
}

// conv128_f64_to_u64 is trunc(af) as U64 for af >= 0 (the direct emitter's
// emit_f64x_to_u64): at or above 2^63 the exact subtract-2^63 step avoids
// cvttsd2si's saturation. NaN takes the plain cvtt path, reproducing the
// direct emitter's indefinite-value result.
@(private)
conv128_f64_to_u64 :: proc(l: ^Lowerer, af: Value_ID) -> Value_ID {
	b := &l.b
	big := fcmp(b, .Ge, af, conv128_f64_bits(l, 0x43E0000000000000)) // 2^63
	t_u := convert(b, .Bitcast, types.U64, convert(b, .FPToSI, types.I64, af))
	shifted := binary(b, .FSub, types.F64, af, conv128_f64_bits(l, 0x43E0000000000000))
	a_u := convert(b, .Bitcast, types.U64, convert(b, .FPToSI, types.I64, shifted))
	a_u = binary(b, .Xor, types.U64, a_u, conv128_u64(l, 0x8000000000000000))
	return select_value(b, types.U64, big, a_u, t_u)
}

// conv128_f64_to_i128 converts an f64 value to the 128-bit integer type
// dst, mirroring emit_f64x_to_i128: sign split, saturation at the target
// limit, hi/lo reconstruction of the magnitude, conditional negation.
@(private)
conv128_f64_to_i128 :: proc(l: ^Lowerer, f: Value_ID, dst: types.ID) -> Value_ID {
	b := &l.b
	signed := types.is_signed_integer(l.tt, dst)
	bits := convert(b, .Bitcast, types.U64, f)
	sign_bit := binary(b, .And, types.U64, bits, conv128_u64(l, 0x8000000000000000))
	sign_c := icmp(b, .Ne, types.BOOL, sign_bit, conv128_u64(l, 0))
	abs_bits := binary(b, .And, types.U64, bits, conv128_u64(l, 0x7fffffffffffffff))
	af := convert(b, .Bitcast, types.F64, abs_bits)
	// magnitude: below 2^64 the truncating u64 conversion is the whole
	// value; at or above it, hi = trunc(af * 2^-64) and the exact
	// remainder af - f64(hi) * 2^64 supplies lo.
	big := fcmp(b, .Ge, af, conv128_f64_bits(l, 0x43F0000000000000)) // 2^64
	small_lo := conv128_f64_to_u64(l, af)
	scaled := binary(b, .FMul, types.F64, af, conv128_f64_bits(l, 0x3BF0000000000000)) // 2^-64
	hi := conv128_f64_to_u64(l, scaled)
	hi_f := convert(b, .UIToFP, types.F64, hi)
	rem := binary(b, .FSub, types.F64, af,
		binary(b, .FMul, types.F64, hi_f, conv128_f64_bits(l, 0x43F0000000000000)))
	lo := select_value(b, types.U64, big, conv128_f64_to_u64(l, rem), small_lo)
	hi_v := select_value(b, types.U64, big, hi, conv128_u64(l, 0))
	sat_c: Value_ID
	sat_lo: Value_ID
	sat_hi: Value_ID
	if signed {
		// |f| >= 2^127 saturates: max for positive, min (-2^127) for
		// negative. NaN compares unordered and skips saturation, as in
		// the direct emitter's ucomisd path.
		sat_c = fcmp(b, .Ge, af, conv128_f64_bits(l, 0x47E0000000000000)) // 2^127
		sat_lo = select_value(b, types.U64, sign_c,
			conv128_u64(l, 0), conv128_u64(l, 0xffffffffffffffff))
		sat_hi = select_value(b, types.U64, sign_c,
			conv128_u64(l, 0x8000000000000000), conv128_u64(l, 0x7fffffffffffffff))
		neg_lo := binary(b, .Sub, types.U64, conv128_u64(l, 0), lo)
		neg_hi := binary(b, .Sub, types.U64,
			binary(b, .Sub, types.U64, conv128_u64(l, 0), hi_v), conv128_nz_bit(l, lo))
		lo = select_value(b, types.U64, sign_c, neg_lo, lo)
		hi_v = select_value(b, types.U64, sign_c, neg_hi, hi_v)
	} else {
		// Any negative saturates to 0; |f| >= 2^128 saturates to max.
		over := fcmp(b, .Ge, af, conv128_f64_bits(l, 0x47F0000000000000)) // 2^128
		sat_c = binary(b, .Or, types.BOOL, sign_c, over)
		sat_lo = select_value(b, types.U64, sign_c,
			conv128_u64(l, 0), conv128_u64(l, 0xffffffffffffffff))
		sat_hi = select_value(b, types.U64, sign_c,
			conv128_u64(l, 0), conv128_u64(l, 0xffffffffffffffff))
	}
	lo = select_value(b, types.U64, sat_c, sat_lo, lo)
	hi_v = select_value(b, types.U64, sat_c, sat_hi, hi_v)
	return make_pair(b, dst, lo, hi_v)
}

// conv128_to_float converts a 128-bit integer value (src) to the float
// type dst (f32 or f64): the exact f64 conversion, truncated for f32.
@(private)
conv128_to_float :: proc(l: ^Lowerer, x: Value_ID, src, dst: types.ID) -> Value_ID {
	f := conv128_i128_to_f64(l, x, types.is_signed_integer(l.tt, src))
	if types.kind_of(l.tt, dst) == .F32 {
		return convert(&l.b, .FPTrunc, dst, f)
	}
	return f
}

// conv128_from_float converts a float value (src: f16/f32/f64) to the
// 128-bit integer type dst, widening through f64 exactly as the direct
// emitter does.
@(private)
conv128_from_float :: proc(l: ^Lowerer, x: Value_ID, src, dst: types.ID) -> Value_ID {
	f := x
	sk := types.kind_of(l.tt, src)
	if sk == .F16 {
		f = convert(&l.b, .FPExt, types.F64, convert(&l.b, .FPExt, types.F32, x))
	} else if sk == .F32 {
		f = convert(&l.b, .FPExt, types.F64, x)
	}
	return conv128_f64_to_i128(l, f, dst)
}
