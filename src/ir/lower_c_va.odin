package ir

import "../checked"
import "../types"

// Lowering of the C-varargs intrinsics of a `#c_vararg` procedure:
// __builtin$c_va_start / c_va_arg / c_va_copy / c_va_end.
//
// The frontend materializes an Odin `#c_vararg args: ..any` parameter as an
// ordinary []any slice argument, so the callee never sees the raw argument
// registers. c_va_start therefore fabricates a SysV va_list from the slice
// exactly like the direct x86-64 emitter does - a 176-byte register save area
// (6 GP + 8 SSE slots) followed by the overflow area - and c_va_arg reads it
// back with the SysV classification. Porting the same algorithm keeps the two
// backends observably identical.

// CVa_Path is the save-area class of one element type in the c_va_start
// dispatch, mirroring the direct emitter's static path classification.
@(private)
CVa_Path :: enum u8 { Default, F16, F32, F64, Pair, Overflow }

// cva_path_for_type classifies one type id like the direct emitter's
// any-dispatch: floats go to the SSE save area, string/slice headers take two
// GP slots, aggregates larger than one eightbyte go to the overflow area, and
// everything else is one GP slot.
@(private)
cva_path_for_type :: proc(tt: ^types.Table, id: types.ID) -> CVa_Path {
	k := types.kind_of(tt, id)
	#partial switch k {
	case .F16:
		return .F16
	case .F32:
		return .F32
	case .F64:
		return .F64
	case .String, .Slice:
		return .Pair
	case .Struct, .Array, .Union, .Matrix, .Simd, .Complex64, .Complex128, .Quaternion64, .Quaternion128, .Quaternion256:
		if types.size_of(tt, id) > 8 {
			return .Overflow
		}
	}
	return .Default
}

// --- small IR helpers -------------------------------------------------------

@(private)
cva_int_slot :: proc(l: ^Lowerer) -> Value_ID {
	return alloca(&l.b, types.INT)
}

@(private)
cva_ptr_slot :: proc(l: ^Lowerer) -> Value_ID {
	return alloca(&l.b, types.RAWPTR)
}

@(private)
cva_get :: proc(l: ^Lowerer, slot: Value_ID, ty: types.ID) -> Value_ID {
	return load(&l.b, slot, ty)
}

@(private)
cva_put :: proc(l: ^Lowerer, slot: Value_ID, v: Value_ID) {
	store(&l.b, slot, v)
}

// cva_byte_ptr computes base + index*stride + offset as a byte address. The
// result is a ^u8 (the verifier wants a real pointer kind for Elem_Ptr); the
// address is only consumed by loads/stores/blits and pointer adds.
@(private)
cva_byte_ptr :: proc(l: ^Lowerer, base, index: Value_ID, stride, offset: int) -> Value_ID {
	return elem_ptr(&l.b, base, index, stride, offset, types.add_pointer(l.tt, types.U8))
}

// cva_ptr_add adds a constant byte offset to a raw address.
@(private)
cva_ptr_add :: proc(l: ^Lowerer, base: Value_ID, n: int) -> Value_ID {
	return add(&l.b, types.RAWPTR, base, const_int(&l.b, types.RAWPTR, u64(n)))
}

// cva_typed_ptr retypes a raw address as ^ty without emitting code.
@(private)
cva_typed_ptr :: proc(l: ^Lowerer, addr: Value_ID, ty: types.ID) -> Value_ID {
	return field_ptr(&l.b, addr, 0, types.add_pointer(l.tt, ty))
}

@(private)
cva_load :: proc(l: ^Lowerer, addr: Value_ID, ty: types.ID) -> Value_ID {
	return load(&l.b, cva_typed_ptr(l, addr, ty), ty)
}

@(private)
cva_store :: proc(l: ^Lowerer, addr: Value_ID, ty: types.ID, v: Value_ID) {
	store(&l.b, cva_typed_ptr(l, addr, ty), v)
}

// cva_mmap allocates `size` bytes with the Linux mmap syscall, exactly like
// the direct emitter's emit_mmap_alloc (anonymous, private, read/write).
@(private)
cva_mmap :: proc(l: ^Lowerer, size: Value_ID) -> Value_ID {
	args := [7]Value_ID{
		const_int(&l.b, types.INT, 9), // SYS_mmap
		const_int(&l.b, types.INT, 0), // addr
		size,
		const_int(&l.b, types.INT, 3), // PROT_READ | PROT_WRITE
		const_int(&l.b, types.INT, 0x22), // MAP_PRIVATE | MAP_ANONYMOUS
		const_int(&l.b, types.INT, ~u64(0)), // fd = -1
		const_int(&l.b, types.INT, 0), // offset
	}
	start := u32(len(l.fn.operands))
	append(&l.fn.operands, ..args[:])
	return append_inst(&l.b, Inst{kind = .Syscall, type = types.RAWPTR, args_start = start, args_len = u16(len(args))})
}

// cva_branch_if emits `cond_br(cond, then_bb, else_bb)` and continues in
// then_bb, where the first path's body is emitted.
@(private)
cva_branch_if :: proc(l: ^Lowerer, cond: Value_ID, then_bb, else_bb: Block_ID) {
	cond_br(&l.b, cond, then_bb, else_bb)
	switch_block(&l.b, then_bb)
	l.terminated = false
}

// cva_stub_name reports whether `name` is one of the C-varargs intrinsic
// stubs. Their call sites are fully expanded by this file, so their checked
// stub bodies can be lowered too (the direct emitter emits them as the empty
// body / trap they are).
@(private)
cva_stub_name :: proc(name: string) -> bool {
	switch name {
	case "__builtin$c_va_start", "__builtin$c_va_arg", "__builtin$c_va_copy", "__builtin$c_va_end":
		return true
	}
	return false
}

// --- c_va_start -------------------------------------------------------------

@(private)
CVa_Start :: struct {
	l:      ^Lowerer,
	block:  Value_ID, // base of the fabricated block
	gp:     Value_ID, // ^int slot: next GP save-area index
	fp:     Value_ID, // ^int slot: next SSE save-area index
	ov:     Value_ID, // ^int slot: overflow area byte offset
	i:      Value_ID, // ^int slot: slice element index
	next_l: Block_ID, // join of every element path
}

@(private)
cva_start_gp1 :: proc(v: ^CVa_Start, vptr: Value_ID) {
	l := v.l
	gp := cva_get(l, v.gp, types.INT)
	ov_bb := create_block(&l.b)
	reg_bb := create_block(&l.b)
	has_room := icmp(&l.b, .Lt, types.BOOL, gp, const_int(&l.b, types.INT, 6))
	cva_branch_if(l, has_room, reg_bb, ov_bb)
	// Register save area: one 8-byte GP slot.
	dst := cva_byte_ptr(l, v.block, gp, 8, 0)
	blit(&l.b, dst, vptr, 8)
	cva_put(l, v.gp, add(&l.b, types.INT, gp, const_int(&l.b, types.INT, 1)))
	br(&l.b, v.next_l)
	// Overflow area.
	switch_block(&l.b, ov_bb)
	l.terminated = false
	ov := cva_get(l, v.ov, types.INT)
	dst_ov := cva_byte_ptr(l, v.block, ov, 1, 176)
	blit(&l.b, dst_ov, vptr, 8)
	cva_put(l, v.ov, add(&l.b, types.INT, ov, const_int(&l.b, types.INT, 8)))
	br(&l.b, v.next_l)
}

@(private)
cva_start_gp2 :: proc(v: ^CVa_Start, vptr: Value_ID) {
	l := v.l
	gp := cva_get(l, v.gp, types.INT)
	ov_bb := create_block(&l.b)
	reg_bb := create_block(&l.b)
	has_room := icmp(&l.b, .Ule, types.BOOL, gp, const_int(&l.b, types.INT, 4)) // gp + 2 <= 6
	cva_branch_if(l, has_room, reg_bb, ov_bb)
	dst := cva_byte_ptr(l, v.block, gp, 8, 0)
	blit(&l.b, dst, vptr, 16)
	cva_put(l, v.gp, add(&l.b, types.INT, gp, const_int(&l.b, types.INT, 2)))
	br(&l.b, v.next_l)
	switch_block(&l.b, ov_bb)
	l.terminated = false
	ov := cva_get(l, v.ov, types.INT)
	dst_ov := cva_byte_ptr(l, v.block, ov, 1, 176)
	blit(&l.b, dst_ov, vptr, 16)
	cva_put(l, v.ov, add(&l.b, types.INT, ov, const_int(&l.b, types.INT, 16)))
	br(&l.b, v.next_l)
}

// cva_start_float writes one floating argument as a double into the SSE save
// area (the C default promotion happens here), or into the overflow area when
// the SSE slots are exhausted.
@(private)
cva_start_float :: proc(v: ^CVa_Start, vptr: Value_ID, fty: types.ID) {
	l := v.l
	// The widened value is needed on both paths: compute it before the split.
	wide := cva_widen_to_f64(l, vptr, fty)
	fp := cva_get(l, v.fp, types.INT)
	ov_bb := create_block(&l.b)
	reg_bb := create_block(&l.b)
	has_room := icmp(&l.b, .Lt, types.BOOL, fp, const_int(&l.b, types.INT, 8))
	cva_branch_if(l, has_room, reg_bb, ov_bb)
	dst := cva_byte_ptr(l, v.block, fp, 16, 48)
	cva_store(l, dst, types.F64, wide)
	cva_put(l, v.fp, add(&l.b, types.INT, fp, const_int(&l.b, types.INT, 1)))
	br(&l.b, v.next_l)
	switch_block(&l.b, ov_bb)
	l.terminated = false
	ov := cva_get(l, v.ov, types.INT)
	dst_ov := cva_byte_ptr(l, v.block, ov, 1, 176)
	// The direct emitter copies the raw bytes here; keeping the promoted
	// double is what va_arg's overflow path actually reads back.
	cva_store(l, dst_ov, types.F64, wide)
	cva_put(l, v.ov, add(&l.b, types.INT, ov, const_int(&l.b, types.INT, 8)))
	br(&l.b, v.next_l)
}

// cva_widen_to_f64 loads a floating value of type fty from `vptr` and widens
// it to f64.
@(private)
cva_widen_to_f64 :: proc(l: ^Lowerer, vptr: Value_ID, fty: types.ID) -> Value_ID {
	v := cva_load(l, vptr, fty)
	k := types.kind_of(l.tt, fty)
	if k == types.Kind.F64 {
		return v
	}
	if k == types.Kind.F32 {
		return convert(&l.b, .FPExt, types.F64, v)
	}
	w := convert(&l.b, .FPExt, types.F32, v)
	return convert(&l.b, .FPExt, types.F64, w)
}

@(private)
cva_start_overflow :: proc(v: ^CVa_Start, vptr: Value_ID) {
	l := v.l
	ov := cva_get(l, v.ov, types.INT)
	dst := cva_byte_ptr(l, v.block, ov, 1, 176)
	blit(&l.b, dst, vptr, 16)
	cva_put(l, v.ov, add(&l.b, types.INT, ov, const_int(&l.b, types.INT, 16)))
	br(&l.b, v.next_l)
}

@(private)
lower_c_va_start :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if len(e.args) != 2 {
		lower_fail(l, "c_va_start with the wrong argument count")
		return INVALID_VALUE
	}
	gp0 := int(e.or_index & 0xffff)
	fp0 := int((e.or_index >> 16) & 0xffff)
	if gp0 > 6 || fp0 > 8 {
		lower_fail(l, "c_va_start outside a C-variadic procedure signature")
		return INVALID_VALUE
	}
	list := lower_expr(l, e.args[0])
	if l.failed {
		return INVALID_VALUE
	}
	sl := lower_expr(l, e.args[1])
	if l.failed {
		return INVALID_VALUE
	}
	slice_ty := resolve_distinct_type(l.tt, e.args[1].type)
	elem_ty := types.elem_of(l.tt, slice_ty)
	elem_base := resolve_distinct_type(l.tt, elem_ty)
	if types.kind_of(l.tt, elem_base) != .Any {
		// Only the materialized `..any` form is understood: the direct
		// emitter's other element paths have no IR counterpart yet.
		lower_failf(l, "c_va_start of a variadic slice of '%s' (only '..any' is supported)", types.name_of(l.tt, elem_ty))
		return INVALID_VALUE
	}
	esz := types.size_of(l.tt, elem_ty)
	if esz != 16 {
		lower_failf(l, "c_va_start of a %d-byte 'any' element", esz)
		return INVALID_VALUE
	}
	data := pair_lo(&l.b, types.RAWPTR, sl)
	length := pair_hi(&l.b, types.INT, sl)

	v: CVa_Start
	v.l = l
	v.gp = cva_int_slot(l)
	v.fp = cva_int_slot(l)
	v.ov = cva_int_slot(l)
	v.i = cva_int_slot(l)
	v.next_l = create_block(&l.b)
	// Register save area (176 bytes) plus 16 bytes per variadic argument.
	scaled := binary(&l.b, .Mul, types.INT, length, const_int(&l.b, types.INT, 16))
	size := add(&l.b, types.INT, scaled, const_int(&l.b, types.INT, 176))
	v.block = cva_mmap(l, size)
	cva_put(l, v.gp, const_int(&l.b, types.INT, u64(gp0)))
	cva_put(l, v.fp, const_int(&l.b, types.INT, u64(fp0)))
	cva_put(l, v.ov, const_int(&l.b, types.INT, 0))
	cva_put(l, v.i, const_int(&l.b, types.INT, 0))

	loop_bb := create_block(&l.b)
	body_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	br(&l.b, loop_bb)
	switch_block(&l.b, loop_bb)
	l.terminated = false
	idx := cva_get(l, v.i, types.INT)
	more := icmp(&l.b, .Ult, types.BOOL, idx, length)
	cva_branch_if(l, more, body_bb, done_bb)

	// Element body: fetch the any header, then dispatch on its runtime type id.
	switch_block(&l.b, body_bb)
	l.terminated = false
	idx = cva_get(l, v.i, types.INT)
	vptr := cva_load(l, cva_byte_ptr(l, data, idx, 16, 0), types.RAWPTR)
	tid := cva_load(l, cva_byte_ptr(l, data, idx, 16, 8), types.U64)

	paths := [5]CVa_Path{.F16, .F32, .F64, .Pair, .Overflow}
	path_bb: [5]Block_ID
	present: [5]bool
	for id in 0 ..< len(l.tt.infos) {
		p := cva_path_for_type(l.tt, types.ID(id))
		if p == .Default {
			continue
		}
		present[int(p) - 1] = true
	}
	if present[0] { path_bb[0] = create_block(&l.b) }
	if present[1] { path_bb[1] = create_block(&l.b) }
	if present[2] { path_bb[2] = create_block(&l.b) }
	if present[3] { path_bb[3] = create_block(&l.b) }
	if present[4] { path_bb[4] = create_block(&l.b) }
	for id in 0 ..< len(l.tt.infos) {
		p := cva_path_for_type(l.tt, types.ID(id))
		if p == .Default {
			continue
		}
		next := create_block(&l.b)
		// The runtime id is a canonical image id, not a table index.
		match := icmp(&l.b, .Eq, types.BOOL, tid, const_int(&l.b, types.U64, lower_image_id(l, types.ID(id))))
		cond_br(&l.b, match, path_bb[int(p) - 1], next)
		switch_block(&l.b, next)
		l.terminated = false
	}
	// Default: one GP slot.
	cva_start_gp1(&v, vptr)

	for p, pi in paths {
		if !present[pi] {
			continue
		}
		switch_block(&l.b, path_bb[pi])
		l.terminated = false
		#partial switch p {
		case .F16:
			cva_start_float(&v, vptr, types.F16)
		case .F32:
			cva_start_float(&v, vptr, types.F32)
		case .F64:
			cva_start_float(&v, vptr, types.F64)
		case .Pair:
			cva_start_gp2(&v, vptr)
		case .Overflow:
			cva_start_overflow(&v, vptr)
		}
	}

	switch_block(&l.b, v.next_l)
	l.terminated = false
	idx = cva_get(l, v.i, types.INT)
	cva_put(l, v.i, add(&l.b, types.INT, idx, const_int(&l.b, types.INT, 1)))
	br(&l.b, loop_bb)

	// Done: fill the va_list fields from the initial fixed-parameter counts.
	switch_block(&l.b, done_bb)
	l.terminated = false
	cva_store(l, field_ptr(&l.b, list, 0, types.add_pointer(l.tt, types.U32)), types.U32, const_int(&l.b, types.U32, u64(gp0 * 8)))
	cva_store(l, field_ptr(&l.b, list, 4, types.add_pointer(l.tt, types.U32)), types.U32, const_int(&l.b, types.U32, u64(48 + fp0 * 16)))
	ovp := field_ptr(&l.b, list, 8, types.add_pointer(l.tt, types.RAWPTR))
	store(&l.b, ovp, cva_ptr_add(l, v.block, 176))
	regp := field_ptr(&l.b, list, 16, types.add_pointer(l.tt, types.RAWPTR))
	store(&l.b, regp, v.block)
	return INVALID_VALUE
}

// --- c_va_arg ---------------------------------------------------------------

@(private)
lower_c_va_arg :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if len(e.args) != 1 {
		lower_fail(l, "c_va_arg with the wrong argument count")
		return INVALID_VALUE
	}
	list := lower_expr(l, e.args[0])
	if l.failed {
		return INVALID_VALUE
	}
	tid := resolve_distinct_type(l.tt, e.type)
	if tid == types.INVALID || types.kind_of(l.tt, tid) == .Void {
		lower_fail(l, "c_va_arg of an unsupported type")
		return INVALID_VALUE
	}
	tk := types.kind_of(l.tt, tid)
	tsize := types.size_of(l.tt, tid)
	if tsize == 0 {
		lower_failf(l, "c_va_arg of a zero-sized type '%s'", types.name_of(l.tt, tid))
		return INVALID_VALUE
	}
	gp_s := cva_int_slot(l)
	fp_s := cva_int_slot(l)
	ovp_s := cva_ptr_slot(l)
	regp_s := cva_ptr_slot(l)

	gp32 := load(&l.b, field_ptr(&l.b, list, 0, types.add_pointer(l.tt, types.U32)), types.U32)
	gp := convert(&l.b, .Ext, types.INT, gp32, 0)
	cva_put(l, gp_s, gp)
	fp32 := load(&l.b, field_ptr(&l.b, list, 4, types.add_pointer(l.tt, types.U32)), types.U32)
	fp := convert(&l.b, .Ext, types.INT, fp32, 0)
	cva_put(l, fp_s, fp)
	ovp := load(&l.b, field_ptr(&l.b, list, 8, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	cva_put(l, ovp_s, ovp)
	regp := load(&l.b, field_ptr(&l.b, list, 16, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	cva_put(l, regp_s, regp)

	cls := value_class(l.tt, tid)
	is_float := tk == .F16 || tk == .F32 || tk == .F64
	is_pair := tk == .String || tk == .Slice || tk == .Any || tk == .Dynamic || tk == .Map || tk == .Soa_Pointer
	done_bb := create_block(&l.b)
	ov_bb := create_block(&l.b)

	// The result: a typed slot for register-class results, a typed temp
	// object for memory-class ones (whose value is its address).
	res_s := Value_ID(INVALID_VALUE)
	temp := Value_ID(INVALID_VALUE)
	copy_n := 0
	if is_float || !(is_pair || tsize > 8) {
		res_s = alloca(&l.b, tid)
	} else {
		copy_n = max(tsize, 1)
		temp = alloca(&l.b, tid)
	}

	if is_float {
		fp = cva_get(l, fp_s, types.INT)
		has_room := icmp(&l.b, .Ult, types.BOOL, fp, const_int(&l.b, types.INT, 176))
		reg_bb := create_block(&l.b)
		cva_branch_if(l, has_room, reg_bb, ov_bb)
		regp = cva_get(l, regp_s, types.RAWPTR)
		addr := cva_byte_ptr(l, regp, fp, 1, 0)
		d := cva_load(l, addr, types.F64)
		cva_put(l, res_s, cva_narrow_from_f64(l, d, tid))
		cva_put(l, fp_s, add(&l.b, types.INT, fp, const_int(&l.b, types.INT, 16)))
		br(&l.b, done_bb)
		switch_block(&l.b, ov_bb)
		l.terminated = false
		ovp = cva_get(l, ovp_s, types.RAWPTR)
		d = cva_load(l, ovp, types.F64)
		cva_put(l, res_s, cva_narrow_from_f64(l, d, tid))
		cva_put(l, ovp_s, cva_ptr_add(l, ovp, 8))
		br(&l.b, done_bb)
	} else if is_pair || tsize > 8 {
		gp = cva_get(l, gp_s, types.INT)
		room := add(&l.b, types.INT, gp, const_int(&l.b, types.INT, u64(copy_n)))
		has_room := icmp(&l.b, .Ule, types.BOOL, room, const_int(&l.b, types.INT, 48))
		reg_bb := create_block(&l.b)
		cva_branch_if(l, has_room, reg_bb, ov_bb)
		regp = cva_get(l, regp_s, types.RAWPTR)
		src := cva_byte_ptr(l, regp, gp, 1, 0)
		blit(&l.b, temp, src, i64(copy_n))
		step := (copy_n + 7) / 8 * 8
		cva_put(l, gp_s, add(&l.b, types.INT, gp, const_int(&l.b, types.INT, u64(step))))
		br(&l.b, done_bb)
		switch_block(&l.b, ov_bb)
		l.terminated = false
		ovp = cva_get(l, ovp_s, types.RAWPTR)
		blit(&l.b, temp, ovp, i64(copy_n))
		cva_put(l, ovp_s, cva_ptr_add(l, ovp, step))
		br(&l.b, done_bb)
	} else {
		gp = cva_get(l, gp_s, types.INT)
		has_room := icmp(&l.b, .Ult, types.BOOL, gp, const_int(&l.b, types.INT, 48))
		reg_bb := create_block(&l.b)
		cva_branch_if(l, has_room, reg_bb, ov_bb)
		regp = cva_get(l, regp_s, types.RAWPTR)
		addr := cva_byte_ptr(l, regp, gp, 1, 0)
		cva_put(l, res_s, cva_load(l, addr, tid))
		cva_put(l, gp_s, add(&l.b, types.INT, gp, const_int(&l.b, types.INT, 8)))
		br(&l.b, done_bb)
		switch_block(&l.b, ov_bb)
		l.terminated = false
		ovp = cva_get(l, ovp_s, types.RAWPTR)
		cva_put(l, res_s, cva_load(l, ovp, tid))
		cva_put(l, ovp_s, cva_ptr_add(l, ovp, 8))
		br(&l.b, done_bb)
	}

	// Store the advanced offsets back into the list.
	switch_block(&l.b, done_bb)
	l.terminated = false
	gp = cva_get(l, gp_s, types.INT)
	gp_u32 := convert(&l.b, .Trunc, types.U32, gp)
	store(&l.b, field_ptr(&l.b, list, 0, types.add_pointer(l.tt, types.U32)), gp_u32)
	fp = cva_get(l, fp_s, types.INT)
	fp_u32 := convert(&l.b, .Trunc, types.U32, fp)
	store(&l.b, field_ptr(&l.b, list, 4, types.add_pointer(l.tt, types.U32)), fp_u32)
	ovp = cva_get(l, ovp_s, types.RAWPTR)
	store(&l.b, field_ptr(&l.b, list, 8, types.add_pointer(l.tt, types.RAWPTR)), ovp)
	regp = cva_get(l, regp_s, types.RAWPTR)
	store(&l.b, field_ptr(&l.b, list, 16, types.add_pointer(l.tt, types.RAWPTR)), regp)
	if temp != INVALID_VALUE {
		if cls == .Mem {
			return temp
		}
		return load(&l.b, temp, tid)
	}
	return load(&l.b, res_s, tid)
}

// cva_narrow_from_f64 converts a double read from the va_list to the requested
// floating type (the inverse of the promotion c_va_start applied).
@(private)
cva_narrow_from_f64 :: proc(l: ^Lowerer, d: Value_ID, ty: types.ID) -> Value_ID {
	k := types.kind_of(l.tt, ty)
	if k == types.Kind.F64 {
		return d
	}
	f := convert(&l.b, .FPTrunc, types.F32, d)
	if k == types.Kind.F32 {
		return f
	}
	return convert(&l.b, .FPTrunc, ty, f)
}

// --- c_va_copy / c_va_end ---------------------------------------------------

@(private)
lower_c_va_copy :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if len(e.args) != 2 {
		lower_fail(l, "c_va_copy with the wrong argument count")
		return INVALID_VALUE
	}
	dst := lower_expr(l, e.args[0])
	if l.failed {
		return INVALID_VALUE
	}
	src := lower_expr(l, e.args[1])
	if l.failed {
		return INVALID_VALUE
	}
	blit(&l.b, dst, src, 24)
	return INVALID_VALUE
}
