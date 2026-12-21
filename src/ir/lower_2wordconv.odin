package ir

import "../types"

// Scalar -> complex, scalar -> quaternion and complex -> quaternion
// conversions for sources the shared conversion path cannot express (M8.181).
//
// A complex destination converts the source to its component type and packs
// it with a +0 imaginary part. f32/f64 and integer sources already go through
// lower_conversion; an f16 source is a raw 16-bit pattern in this IR, so its
// conversion has to widen through f32 explicitly (lower_f16_conversion).
//
// The direct emitter's numeric -> complex path instead handed the raw f16 bits
// to cvtsi2ss/cvtsi2sd (complex64(f16(1.5)) was 15872+0i, the bit pattern read
// as an integer). It now widens a half like this lowering does; the oracle
// always did.
//
// A quaternion destination is a memory object stored [i, j, k, real]: the
// converted source is the real component and the other three slots are zero,
// exactly the direct emitter's scalar -> quaternion shape.

@(private)
conv2w_f16_to_complex :: proc(l: ^Lowerer, x: Value_ID, dst: types.ID) -> Value_ID {
	delem := types.elem_of(l.tt, resolve_distinct_type(l.tt, dst))
	re := lower_f16_conversion(l, types.F16, delem, x)
	if l.failed {
		return INVALID_VALUE
	}
	return complex_pack(l, dst, re, const_float(&l.b, delem, 0))
}

@(private)
conv2w_scalar_to_quaternion :: proc(l: ^Lowerer, x: Value_ID, src, dst: types.ID) -> Value_ID {
	dbase := resolve_distinct_type(l.tt, dst)
	delem := types.elem_of(l.tt, dbase)
	dsize := types.size_of(l.tt, delem)
	sz := (types.size_of(l.tt, dbase) + 7) &~ 7
	buf := alloca_raw(&l.b, sz, max(types.align_of(l.tt, dbase), 8))
	mem_zero(&l.b, buf, i64(sz))
	re := convert_component(l, x, src, delem)
	if l.failed {
		return INVALID_VALUE
	}
	store(&l.b, field_ptr(&l.b, buf, 3 * dsize, types.add_pointer(l.tt, delem)), re)
	return as_type(l, buf, types.add_pointer(l.tt, dst))
}

// conv2w_complex_to_quaternion converts a complex value (complex64/complex128)
// to a quaternion: the real part lands in the real slot (last) and the
// imaginary part in the i slot, [imag, 0, 0, real] - the direct emitter's
// complex -> quaternion layout.
@(private)
conv2w_complex_to_quaternion :: proc(l: ^Lowerer, x: Value_ID, src, dst: types.ID) -> Value_ID {
	dbase := resolve_distinct_type(l.tt, dst)
	delem := types.elem_of(l.tt, dbase)
	dsize := types.size_of(l.tt, delem)
	sz := (types.size_of(l.tt, dbase) + 7) &~ 7
	buf := alloca_raw(&l.b, sz, max(types.align_of(l.tt, dbase), 8))
	mem_zero(&l.b, buf, i64(sz))
	selem := types.elem_of(l.tt, resolve_distinct_type(l.tt, src))
	re := convert_component(l, complex_component(l, x, src, 0), selem, delem)
	im := convert_component(l, complex_component(l, x, src, 1), selem, delem)
	if l.failed {
		return INVALID_VALUE
	}
	dptr := types.add_pointer(l.tt, delem)
	store(&l.b, field_ptr(&l.b, buf, 3 * dsize, dptr), re)
	store(&l.b, field_ptr(&l.b, buf, 0, dptr), im)
	return as_type(l, buf, types.add_pointer(l.tt, dst))
}
