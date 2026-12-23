package x64

import ir "../../ir"
import types "../../types"
import "core:fmt"
import "core:os"

// M8.2: instruction selection from the typed SSA IR (src/ir) to MIR.
//
// The selector covers the scalar subset that src/ir/lower.odin already lowers:
// one-word integers, booleans, pointers and floats, with alloca/load/store,
// field and element pointers, globals, direct calls, branches, phis and
// returns. Anything outside the subset fails cleanly (`ok = false`) so the
// caller can fall back to the direct emitter for that procedure. Selection
// never emits code: a failed selection leaves no trace.
//
// Patterns applied here:
// - ICmp feeding a Cond_Br is fused: Cmp sets flags, Jcc consumes them, and no
//   boolean is materialized (only when the compare has no other use).
// - Elem_Ptr becomes one MIR instruction the encoder expands to
//   base + index*stride + offset.
// - Calls expand to ABI moves (classify_arguments), the Call pseudo-op, and
//   result moves out of the ABI return registers.
// - Phi nodes become copies on the incoming edges (edge trampolines split
//   conditional edges so copies only run on their own edge).

@(private)
Sel :: struct {
	m:         ^Module_Builder,
	fn:        ^ir.Function,
	mir:       ^M_Function,
	tt:        ^types.Table,
	vreg_of:   []VReg, // per IR value; INVALID_VREG when not materialized yet
	use_count: []int,  // per IR value
	fused:     []bool, // ICmp fused into the following Cond_Br
	elided:    []bool, // Proc_Addr used only as a call callee: no code
	failed:    bool,
	reason:    string,
}

@(private)
sel_fail :: proc(s: ^Sel, reason: string) {
	if !s.failed {
		s.failed = true
		s.reason = reason
	}
}

// High_Merge is one deferred SSEUP merge: after a parallel argument/result
// move group, the upper half of XMM `reg` is filled from the low half of `src`.
@(private)
High_Merge :: struct {
	reg: Xmm,
	src: VReg,
}

// select_function lowers `fn` into `mir`. Returns false (with a reason) when the
// function uses a construct outside the M8.2 subset; `mir` may hold a partial
// instruction list, which the caller discards.
select_function :: proc(m: ^Module_Builder, fn: ^ir.Function, mir: ^M_Function) -> (ok: bool, reason: string) {
	s := Sel{m = m, fn = fn, mir = mir, tt = &m.program.types}
	mir.tt = &m.program.types
	mir.hidden_out = INVALID_VREG
	mir.context_param = INVALID_VREG
	// Block ids double as label ids: reserve them before any trampoline or
	// select label is allocated, so the two id spaces cannot collide.
	if u32(len(fn.blocks)) > mir.next_label {
		mir.next_label = u32(len(fn.blocks))
	}
	s.vreg_of = make([]VReg, len(fn.values))
	defer delete(s.vreg_of)
	for &v in s.vreg_of {
		v = INVALID_VREG
	}
	s.use_count = make([]int, len(fn.values))
	defer delete(s.use_count)
	s.fused = make([]bool, len(fn.values))
	defer delete(s.fused)
	s.elided = make([]bool, len(fn.values))
	defer delete(s.elided)
	sel_prepare(&s)

	// Entry parameters are pre-defined values; give each one a vreg so the
	// prologue can store incoming ABI locations into its slot. The hidden
	// result-buffer pointer of a multi-return procedure is not part of the
	// declared parameter ABI list.
	for p, pi in fn.params {
		v := sel_vreg(&s, p)
		if s.failed {
			break
		}
		if fn.multi_out != ir.INVALID_VALUE && p == fn.multi_out {
			mir.hidden_out = v
			continue
		}
		if fn.context_param != ir.INVALID_VALUE && p == fn.context_param {
			mir.context_param = v
			continue
		}
		append(&mir.params, v)
		dst := INVALID_VREG
		if pi < len(fn.param_dsts) && fn.param_dsts[pi] != ir.INVALID_VALUE {
			dst = sel_vreg(&s, fn.param_dsts[pi])
			if s.failed {
				break
			}
		}
		append(&mir.param_dsts, dst)
	}
	for &blk, bi in fn.blocks {
		if s.failed {
			break
		}
		m_emit(mir, M_Instr{op = .Label, imm = i64(bi)})
		for ii in 0 ..< len(blk.insts) {
			inst := &fn.insts[int(blk.insts[ii])]
			if inst.kind == .Phi {
				_ = sel_vreg(&s, inst.result)
				continue
			}
			if ir.is_terminator(inst.kind) {
				sel_terminator(&s, ir.Block_ID(bi), inst)
			} else {
				sel_inst(&s, inst)
			}
			if s.failed {
				break
			}
		}
	}
	if s.failed {
		return false, s.reason
	}
	// The shared epilogue label is allocated after every block label (block
	// ids double as label ids).
	if u32(len(fn.blocks)) > mir.next_label {
		mir.next_label = u32(len(fn.blocks))
	}
	mir.epilogue = m_new_label(mir)
	return true, ""
}

@(private)
sel_prepare :: proc(s: ^Sel) {
	fn := s.fn
	for ii in 0 ..< len(fn.insts) {
		inst := &fn.insts[ii]
		for a in ir.inst_args(fn, inst) {
			if int(a) < len(s.use_count) {
				s.use_count[int(a)] += 1
			}
		}
	}
	// Fused compares: an ICmp whose only use is the Cond_Br right after it in
	// the same block. Flags survive exactly to that branch.
	for &blk in fn.blocks {
		if len(blk.insts) < 2 {
			continue
		}
		for ii in 0 ..< len(blk.insts) - 1 {
			inst := &fn.insts[int(blk.insts[ii])]
			nxt := &fn.insts[int(blk.insts[ii + 1])]
			if inst.kind != .ICmp || inst.result == ir.INVALID_VALUE || nxt.kind != .Cond_Br {
				continue
			}
			nxt_args := ir.inst_args(fn, nxt)
			if len(nxt_args) == 3 && nxt_args[0] == inst.result && s.use_count[int(inst.result)] == 1 {
				s.fused[int(inst.result)] = true
			}
		}
	}
	// Elidable Proc_Addr: single use as a call callee. The Call encodes the
	// callee index directly, so the address value needs no code.
	for &blk in fn.blocks {
		for inst_idx in blk.insts {
			inst := &fn.insts[int(inst_idx)]
			if inst.kind != .Call {
				continue
			}
			args := ir.inst_args(fn, inst)
			if len(args) == 0 {
				continue
			}
			callee := args[0]
			if int(callee) >= len(s.use_count) || s.use_count[int(callee)] != 1 {
				continue
			}
			def := fn.values[int(callee)].inst
			if def == max(u32) || fn.insts[int(def)].kind != .Proc_Addr {
				continue
			}
			s.elided[int(callee)] = true
		}
	}
}

@(private)
sel_class :: proc(s: ^Sel, type_id: types.ID) -> (ir.Val_Class, bool) {
	if type_id == types.INVALID {
		return .Invalid, false
	}
	cls := ir.value_class(s.tt, type_id)
	if cls == .Mem {
		// An aggregate value is an address: one GP word.
		return .Int, true
	}
	return cls, cls == .Int || cls == .Float || cls == .Pair_Int || cls == .Pair_Float || cls == .Vec128
}

@(private)
sel_vreg :: proc(s: ^Sel, value: ir.Value_ID) -> VReg {
	if s.failed {
		return INVALID_VREG
	}
	vi := int(value)
	if vi < 0 || vi >= len(s.vreg_of) {
		sel_fail(s, "value index out of range")
		return INVALID_VREG
	}
	if s.vreg_of[vi] != INVALID_VREG {
		return s.vreg_of[vi]
	}
	info := s.fn.values[vi]
	cls, ok := sel_class(s, info.type)
	if !ok {
		sel_fail(s, "value class not supported by the SSA backend")
		return INVALID_VREG
	}
	v := m_new_vreg(s.mir, cls, info.type)
	s.vreg_of[vi] = v
	return v
}

// sel_pair_operand reports whether a value is a 2-word value: instructions
// that are not explicitly pair-aware must fail rather than silently use one
// word of it.
@(private)
sel_pair_operand :: proc(s: ^Sel, v: ir.Value_ID) -> bool {
	if int(v) >= len(s.fn.values) {
		return false
	}
	cls := ir.value_class(s.tt, s.fn.values[int(v)].type)
	return cls == .Pair_Int || cls == .Pair_Float
}

@(private)
sel_kind :: proc(s: ^Sel, type_id: types.ID) -> types.Kind {
	return types.kind_of(s.tt, type_id)
}

@(private)
sel_is_float :: proc(s: ^Sel, type_id: types.ID) -> bool {
	k := sel_kind(s, type_id)
	return k == .F32 || k == .F64
}

// sel_is_vec reports whether value `v` is a 16-byte SIMD value (one XMM word).
@(private)
sel_is_vec :: proc(s: ^Sel, v: ir.Value_ID) -> bool {
	return int(v) < len(s.fn.values) && ir.value_class(s.tt, s.fn.values[int(v)].type) == .Vec128
}

// is_pair_class reports whether a value class is one of the 2-word forms.
@(private)
is_pair_class :: proc(cls: ir.Val_Class) -> bool {
	return cls == .Pair_Int || cls == .Pair_Float
}

// sel_mem_kind_ok reports whether Load/Store can encode a value of this type:
// one machine word, no bit-set masking, no aggregates. F16 is a raw 16-bit move
// at memory boundaries, so it is allowed here.
@(private)
sel_mem_kind_ok :: proc(s: ^Sel, type_id: types.ID) -> bool {
	k := sel_kind(s, type_id)
	#partial switch k {
	case .F32, .F64:
		return true
	case .Complex64:
		// One 8-byte word held in an XMM register (two packed f32 components).
		return true
	case .Bit_Set:
		// One-word sets move as their storage integer; wider sets are 2-word
		// values and take the pair path instead.
		return types.size_of(s.tt, type_id) <= 8
	case .Bool, .U8, .I8, .U16, .I16, .U32, .I32, .Int, .I64, .U64, .F16,
	     .Pointer, .Multi_Pointer, .Rawptr, .Procedure, .CString, .Typeid, .Context:
		return true
	}
	return false
}

// sel_arith_type_ok reports whether arithmetic/comparison/conversion ops have
// correct SSA semantics for this type. F16 needs legalization (its arithmetic
// is float arithmetic, not integer arithmetic on the bits) and Bit_Set needs
// range masking; both are outside M8.2 and fall back to the direct emitter.
@(private)
sel_arith_type_ok :: proc(s: ^Sel, type_id: types.ID) -> bool {
	k := sel_kind(s, type_id)
	if k == .F16 || k == .Bit_Set {
		return false
	}
	return true
}

// sel_atomic_type_ok reports whether Atomic_RMW/Atomic_CAS can encode this
// type. Unlike sel_arith_type_ok it admits one-word bit sets (the lock
// operations work on the storage word at widths 1/2/4/8, exactly like the
// direct emitter's size_of(elem) dispatch — core:thread's
// bit_set[Thread_State; u8] flags are the motivating case, M8.142) and f16
// (the lock operations work on its bits and the encoder normalizes the
// result to 16 bits). Bit sets wider than one word stay declined: the
// direct emitter's helpers silently truncate those to 8 bytes, so there is
// no correct width to match.
@(private)
sel_atomic_type_ok :: proc(s: ^Sel, type_id: types.ID) -> bool {
	#partial switch sel_kind(s, type_id) {
	case .Bit_Set:
		switch types.size_of(s.tt, type_id) {
		case 1, 2, 4, 8:
			return true
		}
		return false
	case .F16:
		return types.size_of(s.tt, type_id) == 2
	}
	return sel_arith_type_ok(s, type_id)
}

// BLIT_MAX_UNROLL / ZERO_MAX_UNROLL bound the unrolled expansion of
// Blit/Mem_Zero into MIR: larger copies use the compact `rep movsb`/
// `rep stosb` MIR ops instead of bloating the code with unrolled
// loads/stores. Measured on a Ryzen 7 5700X (Zen 3, ERMS+FSRM), hot loop,
// SSA backend (docs/ssa_backend_status.md M8.130): the 16-byte unroll wins
// for copies up to 512 bytes (768 B is within noise, 1024 B rep movsb is
// ahead) and for zero fills up to 1024 bytes (rep stosb startup dominates
// well past 512 B there). Stack-passed aggregate arguments stage through
// the same sel_blit copy (M8.135), so they share the copy cap.
BLIT_MAX_UNROLL :: i64(512)
ZERO_MAX_UNROLL :: i64(1024)

// sel_blit copies `size` bytes from the address `src` to the address `dst`:
// 16-byte Vec128 load/store pairs (one movups each way, like the direct
// emitter's emit_copy_bytes) with the offset as the MIR displacement, then
// GP words and bytes for the tail - up to the cap, and as one `rep movsb`
// above it. Forward semantics: overlapping copies behave exactly like the
// old word-at-a-time expansion.
@(private)
sel_blit :: proc(s: ^Sel, dst, src: VReg, size: i64) -> bool {
	if size < 0 {
		return false
	}
	if size > BLIT_MAX_UNROLL {
		m_emit(s.mir, M_Instr{op = .Rep_Copy, a = m_vreg(dst), b = m_vreg(src), imm = size})
		return true
	}
	off := i64(0)
	if size >= 16 {
		vec_t := types.add_simd(s.tt, types.U8, 16)
		val := m_new_vreg(s.mir, .Vec128, vec_t)
		for off + 16 <= size {
			m_emit(s.mir, M_Instr{op = .Load, type = vec_t, dst = m_vreg(val), a = m_vreg(src), imm = off})
			m_emit(s.mir, M_Instr{op = .Store, type = vec_t, a = m_vreg(dst), b = m_vreg(val), imm = off})
			off += 16
		}
	}
	if off + 8 <= size {
		val := m_new_vreg(s.mir, .Int, types.INT)
		for off + 8 <= size {
			m_emit(s.mir, M_Instr{op = .Load, type = types.INT, dst = m_vreg(val), a = m_vreg(src), imm = off})
			m_emit(s.mir, M_Instr{op = .Store, type = types.INT, a = m_vreg(dst), b = m_vreg(val), imm = off})
			off += 8
		}
	}
	if off < size {
		byte := m_new_vreg(s.mir, .Int, types.U8)
		for off < size {
			m_emit(s.mir, M_Instr{op = .Load, type = types.U8, dst = m_vreg(byte), a = m_vreg(src), imm = off})
			m_emit(s.mir, M_Instr{op = .Store, type = types.U8, a = m_vreg(dst), b = m_vreg(byte), imm = off})
			off += 1
		}
	}
	return true
}

// sel_mem_zero writes `size` zero bytes at the address `ptr`: unrolled
// 16-byte vector stores (plus GP words and bytes for the tail) up to the
// cap, one `rep stosb` above it.
@(private)
sel_mem_zero :: proc(s: ^Sel, ptr: VReg, size: i64) -> bool {
	if size < 0 {
		return false
	}
	if size > ZERO_MAX_UNROLL {
		m_emit(s.mir, M_Instr{op = .Rep_Zero, a = m_vreg(ptr), imm = size})
		return true
	}
	off := i64(0)
	if size >= 16 {
		vec_t := types.add_simd(s.tt, types.U8, 16)
		zero := m_new_vreg(s.mir, .Vec128, vec_t)
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = vec_t, dst = m_vreg(zero), imm = 0})
		for off + 16 <= size {
			m_emit(s.mir, M_Instr{op = .Store, type = vec_t, a = m_vreg(ptr), b = m_vreg(zero), imm = off})
			off += 16
		}
	}
	if off + 8 <= size {
		zero := m_new_vreg(s.mir, .Int, types.INT)
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(zero), imm = 0})
		for off + 8 <= size {
			m_emit(s.mir, M_Instr{op = .Store, type = types.INT, a = m_vreg(ptr), b = m_vreg(zero), imm = off})
			off += 8
		}
	}
	if off < size {
		byte := m_new_vreg(s.mir, .Int, types.U8)
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.U8, dst = m_vreg(byte), imm = 0})
		for off < size {
			m_emit(s.mir, M_Instr{op = .Store, type = types.U8, a = m_vreg(ptr), b = m_vreg(byte), imm = off})
			off += 1
		}
	}
	return true
}

// --- Instruction selection ---

// sel_vec_of maps an integer MIR op to its packed SIMD form.
@(private)
sel_vec_of :: proc(op: M_Op) -> M_Op {
	#partial switch op {
	case .Add: return .Vec_Add
	case .Sub: return .Vec_Sub
	case .IMul: return .Vec_Mul
	case .Div: return .Vec_Div
	case .And: return .Vec_And
	case .Or:  return .Vec_Or
	case .Xor: return .Vec_Xor
	case .Shl: return .Vec_Shl
	case .Shr: return .Vec_Shr
	case .Sar: return .Vec_Shr_A
	}
	return .Invalid
}

// sel_vec_lane returns the lane type of a SIMD type (through distincts).
@(private)
sel_vec_lane :: proc(s: ^Sel, type_id: types.ID) -> types.ID {
	t := type_id
	for types.is_distinct(s.tt, t) {
		t = types.elem_of(s.tt, t)
	}
	return types.elem_of(s.tt, t)
}

// sel_vec_elem_kind returns the lane kind of a SIMD type (through distincts).
@(private)
sel_vec_elem_kind :: proc(s: ^Sel, type_id: types.ID) -> types.Kind {
	return types.kind_of(s.tt, sel_vec_lane(s, type_id))
}

// sel_vec_bin selects a packed element-wise operation on 16-byte vectors.
@(private)
sel_vec_bin :: proc(s: ^Sel, inst: ^ir.Inst, op: M_Op) {
	args := ir.inst_args(s.fn, inst)
	vop := sel_vec_of(op)
	if vop == .Invalid {
		sel_fail(s, "unsupported vector operation")
		return
	}
	if !sel_is_vec(s, args[0]) {
		// A scalar first operand has no Vec128 encoding: fall back to the
		// direct emitter for the procedure.
		sel_fail(s, "scalar operand to a vector operation")
		return
	}
	scalar_count := false
	if !sel_is_vec(s, args[1]) {
		// Shift counts may be a scalar (simd.shl(v, 16)): the encoder
		// broadcasts it. Anything else stays unsupported.
		is_shift := vop == .Vec_Shl || vop == .Vec_Shr || vop == .Vec_Shr_A
		if !is_shift || ir.value_class(s.tt, s.fn.values[int(args[1])].type) != .Int {
			sel_fail(s, "scalar operand to a vector operation")
			return
		}
		scalar_count = true
	}
	ek := sel_vec_elem_kind(s, inst.type)
	if ek == .F16 {
		// f16 is carried as an integer-class bit pattern: the packed integer
		// forms would add the bit patterns, not the halves.
		sel_fail(s, "f16 vector operation")
		return
	}
	is_float := ek == .F32 || ek == .F64
	if !is_int_scalar_kind(ek) && !is_float {
		sel_fail(s, "unsupported vector element type")
		return
	}
	if is_float {
		// Float lanes: add/sub/mul/div use the packed float forms; bitwise
		// ops are lane-agnostic. Shifts are integer-only.
		#partial switch vop {
		case .Vec_Add, .Vec_Sub, .Vec_Mul, .Vec_Div, .Vec_And, .Vec_Or, .Vec_Xor:
		case:
			sel_fail(s, "unsupported float vector operation")
			return
		}
	} else {
		// Integer lanes: no packed integer multiply/divide in SSE2.
		#partial switch vop {
		case .Vec_Mul, .Vec_Div:
			sel_fail(s, "unsupported integer vector operation")
			return
		}
	}
	esize := types.size_of(s.tt, sel_vec_lane(s, inst.type))
	if vop == .Vec_Shl || vop == .Vec_Shr || vop == .Vec_Shr_A {
		// Every integer lane width has a scalar fallback; the packed form
		// exists for 2/4/8-byte lanes.
		if esize != 1 && esize != 2 && esize != 4 && esize != 8 {
			sel_fail(s, "unsupported vector shift width")
			return
		}
	}
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	m_emit(s.mir, M_Instr{op = vop, type = inst.type, dst = m_vreg(v), a = m_vreg(a), b = m_vreg(b), op2 = u8(1) if scalar_count else u8(0)})
}

// sel_vec_lane_int_type returns the unsigned integer type used to copy one
// shuffle lane byte-exactly.
@(private)
sel_vec_lane_int_type :: proc(esize: int) -> types.ID {
	switch esize {
	case 1: return types.U8
	case 2: return types.U16
	case 4: return types.U32
	case 8: return types.U64
	}
	return types.INVALID
}

// sel_vec_shuffle_general expands a lane-granular vector shuffle through two
// memory temps: the sources are stored side by side and every output lane is
// copied from its source lane. Every MIR op used here already exists - the
// shuffle is a compile-time unrolled copy.
@(private)
sel_vec_shuffle_general :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	esize := int(inst.size)
	lane_t := sel_vec_lane_int_type(esize)
	if lane_t == types.INVALID || !sel_is_vec(s, inst.result) {
		sel_fail(s, "unsupported general shuffle")
		return
	}
	src_tmp := m_new_vreg(s.mir, .Int, types.RAWPTR)
	m_emit(s.mir, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(src_tmp), size = i64(16 * len(args)), align = 16})
	for a, i in args {
		if !sel_is_vec(s, a) {
			sel_fail(s, "general shuffle of a non-vector operand")
			return
		}
		av := sel_vreg(s, a)
		if s.failed {
			return
		}
		addr := m_new_vreg(s.mir, .Int, types.RAWPTR)
		m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(addr), a = m_vreg(src_tmp), imm = i64(16 * i)})
		m_emit(s.mir, M_Instr{op = .Store, type = s.fn.values[int(a)].type, a = m_vreg(addr), b = m_vreg(av)})
	}
	out_tmp := m_new_vreg(s.mir, .Int, types.RAWPTR)
	m_emit(s.mir, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(out_tmp), size = 16, align = 16})
	for src_lane, lane in inst.bytes {
		src_addr := m_new_vreg(s.mir, .Int, types.RAWPTR)
		m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(src_addr), a = m_vreg(src_tmp), imm = i64(int(src_lane) * esize)})
		lane_v := m_new_vreg(s.mir, .Int, lane_t)
		m_emit(s.mir, M_Instr{op = .Load, type = lane_t, dst = m_vreg(lane_v), a = m_vreg(src_addr)})
		dst_addr := m_new_vreg(s.mir, .Int, types.RAWPTR)
		m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(dst_addr), a = m_vreg(out_tmp), imm = i64(lane * esize)})
		m_emit(s.mir, M_Instr{op = .Store, type = lane_t, a = m_vreg(dst_addr), b = m_vreg(lane_v)})
	}
	dst := sel_vreg(s, inst.result)
	if s.failed {
		return
	}
	m_emit(s.mir, M_Instr{op = .Load, type = inst.type, dst = m_vreg(dst), a = m_vreg(out_tmp)})
}

@(private)
sel_bin :: proc(s: ^Sel, inst: ^ir.Inst, op: M_Op) {
	args := ir.inst_args(s.fn, inst)
	if sel_is_vec(s, inst.result) || sel_is_vec(s, args[0]) || sel_is_vec(s, args[1]) {
		sel_vec_bin(s, inst, op)
		return
	}
	if is_pair_class(ir.value_class(s.tt, inst.type)) || is_pair_class(ir.value_class(s.tt, s.fn.values[int(args[0])].type)) || is_pair_class(ir.value_class(s.tt, s.fn.values[int(args[1])].type)) {
		sel_fail(s, fmt.tprintf("arithmetic on a 2-word value (%v: %s, %s)", inst.kind, types.name_of(s.tt, s.fn.values[int(args[0])].type), types.name_of(s.tt, s.fn.values[int(args[1])].type)))
		return
	}
	if !sel_arith_type_ok(s, inst.type) || !sel_arith_type_ok(s, s.fn.values[int(args[0])].type) || !sel_arith_type_ok(s, s.fn.values[int(args[1])].type) {
		sel_fail(s, "unsupported arithmetic type")
		return
	}
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	m_emit(s.mir, M_Instr{op = op, type = inst.type, dst = m_vreg(v), a = m_vreg(a), b = m_vreg(b)})
}

@(private)
sel_un :: proc(s: ^Sel, inst: ^ir.Inst, op: M_Op) {
	args := ir.inst_args(s.fn, inst)
	if op != .Mov && (sel_is_vec(s, inst.result) || sel_is_vec(s, args[0])) {
		// Only whole-value copies have a Vec128 encoding; unary arithmetic
		// on vectors is not selected.
		sel_fail(s, "unsupported vector unary operation")
		return
	}
	if is_pair_class(ir.value_class(s.tt, inst.type)) || is_pair_class(ir.value_class(s.tt, s.fn.values[int(args[0])].type)) {
		sel_fail(s, fmt.aprintf("unary operation on a 2-word value (%v)", inst.kind))
		return
	}
	if !sel_arith_type_ok(s, inst.type) || !sel_arith_type_ok(s, s.fn.values[int(args[0])].type) {
		sel_fail(s, "unsupported unary type")
		return
	}
	#partial switch op {
	case .Neg, .Not, .Clz, .Ctz, .Popcnt, .Bswap:
		if ir.value_class(s.tt, inst.type) == .Float || ir.value_class(s.tt, s.fn.values[int(args[0])].type) == .Float {
			// These GP unary ops load GP operands; a float-class value
			// (complex64 is one packed XMM word) has no GP encoding, so
			// decline instead of letting the encoder panic (M8.184).
			sel_fail(s, fmt.aprintf("integer unary operation on a float value (%v)", inst.kind))
			return
		}
	}
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	if s.failed {
		return
	}
	m_emit(s.mir, M_Instr{op = op, type = inst.type, type2 = s.fn.values[int(args[0])].type, dst = m_vreg(v), a = m_vreg(a)})
}

@(private)
sel_inst :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	#partial switch inst.kind {
	case .Const_Int:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		if cls := ir.value_class(s.tt, inst.type); cls == .Vec128 {
			// Only the all-zero vector has an immediate form (pxor).
			if inst.int_value != 0 {
				sel_fail(s, "non-zero vector constant")
				return
			}
			m_emit(s.mir, M_Instr{op = .Mov_Imm, type = inst.type, dst = m_vreg(v), imm = 0})
			return
		}
		if cls := ir.value_class(s.tt, inst.type); cls == .Pair_Int || cls == .Pair_Float {
			if inst.int_value != 0 {
				sel_fail(s, "non-zero 2-word constant")
				return
			}
			wt := cls == .Pair_Float ? types.F64 : types.INT
			for w in 0 ..< 2 {
				m_emit(s.mir, M_Instr{op = .Mov_Imm, type = wt, dst = m_vreg_word(v, w), imm = 0})
			}
			return
		}
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = inst.type, dst = m_vreg(v), imm = i64(inst.int_value)})

	case .Const_Float:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		bits: u64
		if sel_kind(s, inst.type) == .F32 || (sel_kind(s, inst.type) == .Complex64 && types.size_of(s.tt, inst.type) <= 4) {
			// A 4-byte float-class constant (f32, or complex32) is stored
			// widened to f64: the packed word is the f32 bit pattern, not
			// the low half of the f64 bits (which is zero for a widened
			// f32). Materializing the f64 bits made every constant
			// complex32 argument arrive as zero (M8.166).
			bits = u64(transmute(u32)f32(inst.float_value))
		} else {
			bits = transmute(u64)inst.float_value
		}
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = inst.type, dst = m_vreg(v), imm = i64(bits)})

	case .Map_Info:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Map_Info_Addr, dst = m_vreg(v), imm = i64(inst.int_value)})

	case .Hasher_Addr:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Hasher_Addr, dst = m_vreg(v), imm = i64(inst.int_value)})

	case .Type_Info:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Type_Info_Addr, dst = m_vreg(v), imm = i64(inst.int_value)})

	case .Type_Info_Dynamic:
		// type_info_of(id) for a runtime id: probe the runtime type table
		// exactly like __type_info_of (base/runtime/core.odin). The table is
		// an open-addressing hash table over the canonical image ids, so
		// hash the id, walk linearly comparing ptr.id and stop at the table
		// bound. Loop state lives in alloca slots: this selection is
		// SSA-form and cannot reassign a vreg on a back edge. An unknown id
		// falls back to type_table[0].
		idx := sel_vreg(s, args[0])
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		id_off: i64 = 24 // Type_Info header: size, align, flags, id
		if ti_s := types.find_by_suffix(s.tt, "$Type_Info"); ti_s != types.INVALID {
			if io_s := ti_field_off(s.tt, ti_s, "id"); io_s >= 0 {
				id_off = i64(io_s)
			}
		}
		tab := m_new_vreg(s.mir, .Int, types.RAWPTR) // &type_table header
		base := m_new_vreg(s.mir, .Int, types.RAWPTR)
		len_addr := m_new_vreg(s.mir, .Int, types.RAWPTR)
		len_v := m_new_vreg(s.mir, .Int, types.U64)
		x_v := m_new_vreg(s.mir, .Int, types.U64)
		slot0 := m_new_vreg(s.mir, .Int, types.U64)
		zero_v := m_new_vreg(s.mir, .Int, types.U64)
		i_slot := m_new_vreg(s.mir, .Int, types.RAWPTR)
		tries_slot := m_new_vreg(s.mir, .Int, types.RAWPTR)
		res_slot := m_new_vreg(s.mir, .Int, types.RAWPTR)
		invalid_l := m_new_label(s.mir)
		loop_l := m_new_label(s.mir)
		done_l := m_new_label(s.mir)
		wrap_l := m_new_label(s.mir)
		store_l := m_new_label(s.mir)

		m_emit(s.mir, M_Instr{op = .Type_Info_Table_Addr, type = types.RAWPTR, dst = m_vreg(tab)})
		m_emit(s.mir, M_Instr{op = .Load, type = types.RAWPTR, dst = m_vreg(base), a = m_vreg(tab)})
		m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(len_addr), a = m_vreg(tab), imm = 8})
		m_emit(s.mir, M_Instr{op = .Load, type = types.U64, dst = m_vreg(len_v), a = m_vreg(len_addr)})
		m_emit(s.mir, M_Instr{op = .Shl, type = types.U64, dst = m_vreg(x_v), a = m_vreg(idx), b = m_imm(1)})
		m_emit(s.mir, M_Instr{op = .MulHi, type = types.U64, dst = m_vreg(slot0), a = m_vreg(x_v), b = m_vreg(len_v)})
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.U64, dst = m_vreg(zero_v), imm = 0})
		m_emit(s.mir, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(i_slot), size = 8, align = 8})
		m_emit(s.mir, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(tries_slot), size = 8, align = 8})
		m_emit(s.mir, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(res_slot), size = 8, align = 8})
		m_emit(s.mir, M_Instr{op = .Store, type = types.U64, a = m_vreg(i_slot), b = m_vreg(slot0)})
		m_emit(s.mir, M_Instr{op = .Store, type = types.U64, a = m_vreg(tries_slot), b = m_vreg(zero_v)})

		m_emit(s.mir, M_Instr{op = .Label, imm = i64(loop_l)})
		tries_v := m_new_vreg(s.mir, .Int, types.U64)
		m_emit(s.mir, M_Instr{op = .Load, type = types.U64, dst = m_vreg(tries_v), a = m_vreg(tries_slot)})
		m_emit(s.mir, M_Instr{op = .Cmp, type = types.U64, a = m_vreg(tries_v), b = m_vreg(len_v)})
		m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(invalid_l), op2 = u8(ir.Cmp_Pred.Uge)})
		i_v := m_new_vreg(s.mir, .Int, types.U64)
		m_emit(s.mir, M_Instr{op = .Load, type = types.U64, dst = m_vreg(i_v), a = m_vreg(i_slot)})
		scaled := m_new_vreg(s.mir, .Int, types.U64)
		m_emit(s.mir, M_Instr{op = .Shl, type = types.U64, dst = m_vreg(scaled), a = m_vreg(i_v), b = m_imm(3)})
		addr := m_new_vreg(s.mir, .Int, types.RAWPTR)
		m_emit(s.mir, M_Instr{op = .Add, type = types.RAWPTR, dst = m_vreg(addr), a = m_vreg(base), b = m_vreg(scaled)})
		ptr := m_new_vreg(s.mir, .Int, types.RAWPTR)
		m_emit(s.mir, M_Instr{op = .Load, type = types.RAWPTR, dst = m_vreg(ptr), a = m_vreg(addr)})
		m_emit(s.mir, M_Instr{op = .Cmp, type = types.RAWPTR, a = m_vreg(ptr), b = m_imm(0)})
		m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(invalid_l), op2 = u8(ir.Cmp_Pred.Eq)})
		id_addr := m_new_vreg(s.mir, .Int, types.RAWPTR)
		m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(id_addr), a = m_vreg(ptr), imm = id_off})
		ptr_id := m_new_vreg(s.mir, .Int, types.U64)
		m_emit(s.mir, M_Instr{op = .Load, type = types.U64, dst = m_vreg(ptr_id), a = m_vreg(id_addr)})
		m_emit(s.mir, M_Instr{op = .Cmp, type = types.U64, a = m_vreg(ptr_id), b = m_vreg(idx)})
		notfound_l := m_new_label(s.mir)
		m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(notfound_l), op2 = u8(ir.Cmp_Pred.Ne)})
		m_emit(s.mir, M_Instr{op = .Store, type = types.RAWPTR, a = m_vreg(res_slot), b = m_vreg(ptr)})
		m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(done_l)})
		m_emit(s.mir, M_Instr{op = .Label, imm = i64(notfound_l)})
		tries_n := m_new_vreg(s.mir, .Int, types.U64)
		m_emit(s.mir, M_Instr{op = .Add, type = types.U64, dst = m_vreg(tries_n), a = m_vreg(tries_v), b = m_imm(1)})
		m_emit(s.mir, M_Instr{op = .Store, type = types.U64, a = m_vreg(tries_slot), b = m_vreg(tries_n)})
		i_n := m_new_vreg(s.mir, .Int, types.U64)
		m_emit(s.mir, M_Instr{op = .Add, type = types.U64, dst = m_vreg(i_n), a = m_vreg(i_v), b = m_imm(1)})
		m_emit(s.mir, M_Instr{op = .Cmp, type = types.U64, a = m_vreg(i_n), b = m_vreg(len_v)})
		m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(wrap_l), op2 = u8(ir.Cmp_Pred.Uge)})
		m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(store_l)})
		m_emit(s.mir, M_Instr{op = .Label, imm = i64(wrap_l)})
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.U64, dst = m_vreg(i_n), imm = 0})
		m_emit(s.mir, M_Instr{op = .Label, imm = i64(store_l)})
		m_emit(s.mir, M_Instr{op = .Store, type = types.U64, a = m_vreg(i_slot), b = m_vreg(i_n)})
		m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(loop_l)})

		m_emit(s.mir, M_Instr{op = .Label, imm = i64(invalid_l)})
		inv := m_new_vreg(s.mir, .Int, types.RAWPTR)
		m_emit(s.mir, M_Instr{op = .Load, type = types.RAWPTR, dst = m_vreg(inv), a = m_vreg(base)})
		m_emit(s.mir, M_Instr{op = .Store, type = types.RAWPTR, a = m_vreg(res_slot), b = m_vreg(inv)})
		m_emit(s.mir, M_Instr{op = .Label, imm = i64(done_l)})
		found := m_new_vreg(s.mir, .Int, types.RAWPTR)
		m_emit(s.mir, M_Instr{op = .Load, type = types.RAWPTR, dst = m_vreg(found), a = m_vreg(res_slot)})
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(v), a = m_vreg(found)})

	case .Const_Str:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		if len(inst.bytes) == 0 && ir.value_class(s.tt, inst.type) == .Pair_Int {
			// The empty string literal is the nil header, like the direct
			// emitter and the official compiler (raw_data("") == nil): a
			// rodata address here would make "" compare unequal to nil.
			m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.RAWPTR, dst = m_vreg_word(v, 0)})
			m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg_word(v, 1)})
			return
		}
		str_idx := i64(len(s.mir.strings))
		append(&s.mir.strings, inst.bytes)
		m_emit(s.mir, M_Instr{op = .Rodata_Addr, type = inst.type, dst = m_vreg_word(v, 0), imm = str_idx})
		if ir.value_class(s.tt, inst.type) == .Pair_Int {
			// A distinct string type resolves to its base before the element
			// type is read (elem_of of a distinct gives the underlying type).
			str_ty := inst.type
			for types.is_distinct(s.tt, str_ty) {
				str_ty = types.elem_of(s.tt, str_ty)
			}
			elem := types.elem_of(s.tt, str_ty)
			esize := types.size_of(s.tt, elem)
			if esize <= 0 {
				sel_fail(s, "string literal of zero-sized element")
				return
			}
			m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg_word(v, 1), imm = i64(len(inst.bytes) / esize)})
		}

	case .Undef:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = inst.type, dst = m_vreg(v)})

	case .Copy:
		if is_pair_class(ir.value_class(s.tt, inst.type)) {
			sel_pair_mov(s, inst.result, args[0])
		} else {
			sel_un(s, inst, .Mov)
		}

	case .Add, .Sub:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) || sel_pair_operand(s, args[1]) {
			// A bit set is a pair of machine words but `+`/`-` are set union
			// and difference, not integer addition: the direct emitter maps
			// them to or / and-not for the same reason.
			if sel_kind(s, inst.type) == .Bit_Set {
				if inst.kind == .Add {
					sel_pair_bin(s, inst, .Or)
				} else {
					sel_pair_andnot(s, inst)
				}
			} else {
				sel_pair_addsub(s, inst)
			}
			return
		}
		if sel_kind(s, inst.type) == .Bit_Set {
			sel_bitset_word_bin(s, inst, inst.kind == .Add ? .Or : .Sub)
			return
		}
		sel_bin(s, inst, inst.kind == .Add ? .Add : .Sub)
	case .Mul:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) || sel_pair_operand(s, args[1]) {
			sel_pair_mul(s, inst)
			return
		}
		sel_bin(s, inst, .IMul)
	case .And, .Or, .Xor:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) || sel_pair_operand(s, args[1]) {
			op := M_Op.And
			if inst.kind == .Or {
				op = .Or
			} else if inst.kind == .Xor {
				op = .Xor
			}
			sel_pair_bin(s, inst, op)
			return
		}
		if sel_kind(s, inst.type) == .Bit_Set {
			op := M_Op.And
			if inst.kind == .Or {
				op = .Or
			} else if inst.kind == .Xor {
				op = .Xor
			}
			sel_bitset_word_bin(s, inst, op)
			return
		}
		sel_bin(s, inst, inst.kind == .And ? .And : (inst.kind == .Or ? .Or : .Xor))
	case .Shl:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) {
			sel_pair_shift(s, inst, true, false)
			return
		}
		sel_bin(s, inst, .Shl)
	case .Shr:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) {
			sel_pair_shift(s, inst, false, false)
			return
		}
		sel_bin(s, inst, .Shr)
	case .Sar:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) {
			sel_pair_shift(s, inst, false, true)
			return
		}
		sel_bin(s, inst, .Sar)
	case .Neg:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) {
			sel_pair_neg(s, inst)
			return
		}
		sel_un(s, inst, .Neg)
	case .Not:   sel_un(s, inst, .Not)
	case .Clz:   sel_un(s, inst, .Clz)
	case .Ctz:   sel_un(s, inst, .Ctz)
	case .Popcount: sel_un(s, inst, .Popcnt)
	case .Byte_Swap:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) {
			sel_pair_byte_swap(s, inst)
			return
		}
		sel_un(s, inst, .Bswap)

	case .SDiv, .UDiv, .SRem, .URem:
		signed := inst.kind == .SDiv || inst.kind == .SRem
		op := M_Op.Div if inst.kind == .SDiv || inst.kind == .UDiv else M_Op.Rem
		sel_bin(s, inst, op)
		if s.failed {
			return
		}
		s.mir.insts[len(s.mir.insts) - 1].op2 = u8(1) if signed else u8(0)

	case .FAdd: sel_bin(s, inst, .FAdd)
	case .FSub: sel_bin(s, inst, .FSub)
	case .FMul: sel_bin(s, inst, .FMul)
	case .FDiv: sel_bin(s, inst, .FDiv)
	case .FNeg: sel_un(s, inst, .FNeg)
	case .Sqrt: sel_un(s, inst, .Sqrt)

	case .ICmp:
		if sel_is_vec(s, args[0]) || sel_is_vec(s, args[1]) {
			sel_fail(s, "vector comparison")
			return
		}
		if sel_pair_operand(s, args[0]) || sel_pair_operand(s, args[1]) {
			sel_pair_icmp(s, inst)
			return
		}
		if !sel_arith_type_ok(s, s.fn.values[int(args[0])].type) {
			sel_fail(s, "comparison of unsupported type")
			return
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, args[0])
		b := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Cmp, type = inst.type, a = m_vreg(a), b = m_vreg(b)})
		if !s.fused[int(inst.result)] {
			m_emit(s.mir, M_Instr{op = .Setcc, type = inst.type, dst = m_vreg(v), op2 = inst.op})
		}

	case .FCmp:
		if sel_is_vec(s, args[0]) || sel_is_vec(s, args[1]) {
			sel_fail(s, "vector comparison")
			return
		}
		if sel_pair_operand(s, args[0]) || sel_pair_operand(s, args[1]) {
			sel_fail(s, "comparison of a 2-word value")
			return
		}
		if !sel_is_float(s, s.fn.values[int(args[0])].type) {
			sel_fail(s, "float comparison of unsupported type")
			return
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, args[0])
		b := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .UCmp, type = s.fn.values[int(args[0])].type, a = m_vreg(a), b = m_vreg(b)})
		m_emit(s.mir, M_Instr{op = .Setcc_F, type = inst.type, dst = m_vreg(v), op2 = inst.op})

	case .Ext:
		if sel_is_vec(s, inst.result) || sel_is_vec(s, args[0]) {
			sel_fail(s, "extend of a vector value")
			return
		}
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) {
			sel_fail(s, "extend of a 2-word value")
			return
		}
		if !sel_arith_type_ok(s, inst.type) || !sel_arith_type_ok(s, s.fn.values[int(args[0])].type) {
			sel_fail(s, "unsupported extend")
			return
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Ext, type = inst.type, type2 = s.fn.values[int(args[0])].type, dst = m_vreg(v), a = m_vreg(a), op2 = inst.op & 1})

	case .Trunc:
		if sel_is_vec(s, inst.result) || sel_is_vec(s, args[0]) {
			sel_fail(s, "truncate of a vector value")
			return
		}
		if sel_pair_operand(s, inst.result) {
			sel_fail(s, "truncate of a 2-word value")
			return
		}
		if sel_pair_operand(s, args[0]) {
			// 128 -> at most 64 bits: truncation keeps the low word for both
			// signednesses (two's complement), which is the pair's word 0.
			// A float pair (complex128) is not an integer and has no such
			// meaning; the interpreter rejects it too.
			if ir.value_class(s.tt, s.fn.values[int(args[0])].type) != .Pair_Int {
				sel_fail(s, "truncate of a 2-word value")
				return
			}
			v := sel_vreg(s, inst.result)
			x := sel_vreg(s, args[0])
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(v), a = m_vreg_word(x, 0)})
			return
		}
		if !sel_arith_type_ok(s, inst.type) || !sel_arith_type_ok(s, s.fn.values[int(args[0])].type) {
			sel_fail(s, "unsupported truncate")
			return
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Trunc, type = inst.type, dst = m_vreg(v), a = m_vreg(a)})

	case .Bitcast:
		if (sel_is_vec(s, inst.result) || sel_is_vec(s, args[0])) &&
		   !(sel_is_vec(s, inst.result) && sel_is_vec(s, args[0])) {
			// Vector <-> non-vector reinterpretation needs a memory hop the
			// selector does not build; vector <-> vector is a whole-XMM move.
			sel_fail(s, "bitcast between a vector and a non-vector value")
			return
		}
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[0]) {
			// Same-size 2-word reinterpretations (string <-> []u8, ...) are
			// just a word copy; anything else falls back.
			if ir.value_class(s.tt, inst.type) == ir.value_class(s.tt, s.fn.values[int(args[0])].type) {
				sel_pair_mov(s, inst.result, args[0])
			} else {
				sel_fail(s, "bitcast of a 2-word value")
			}
			return
		}
		src_type := s.fn.values[int(args[0])].type
		if (sel_kind(s, src_type) == .Bit_Set || sel_kind(s, inst.type) == .Bit_Set ||
		    sel_kind(s, src_type) == .F16 || sel_kind(s, inst.type) == .F16) &&
		   types.size_of(s.tt, src_type) == types.size_of(s.tt, inst.type) {
			// A bit set or an f16 is an integer word in a register:
			// reinterpreting it as an integer of the same size (and back) is a
			// move plus a normalize to the storage width (a no-op for the
			// integer side).
			v := sel_vreg(s, inst.result)
			a := sel_vreg(s, args[0])
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(v), a = m_vreg(a)})
			m_emit(s.mir, M_Instr{op = .Normalize, type = inst.type, dst = m_vreg(v), a = m_vreg(v)})
			return
		}
		if !sel_arith_type_ok(s, inst.type) || !sel_arith_type_ok(s, s.fn.values[int(args[0])].type) {
			sel_fail(s, "unsupported bitcast")
			return
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		src_cls, _ := sel_class(s, src_type)
		dst_cls, _ := sel_class(s, inst.type)
		op := M_Op.Mov
		if src_cls == .Int && dst_cls == .Float {
			op = .Bitcast_Int_Float
		} else if src_cls == .Float && dst_cls == .Int {
			op = .Bitcast_Float_Int
		}
		m_emit(s.mir, M_Instr{op = op, type = inst.type, type2 = src_type, dst = m_vreg(v), a = m_vreg(a)})

	case .Make_Pair:
		v := sel_vreg(s, inst.result)
		lo := sel_vreg(s, args[0])
		hi := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg_word(v, 0), a = m_vreg(lo)})
		m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg_word(v, 1), a = m_vreg(hi)})

	case .Pair_Lo, .Pair_Hi:
		v := sel_vreg(s, inst.result)
		x := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		word := 0
		if inst.kind == .Pair_Hi {
			word = 1
		}
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(v), a = m_vreg_word(x, word)})

	case .Vec_Cmp:
		if !sel_is_vec(s, args[0]) || !sel_is_vec(s, args[1]) {
			sel_fail(s, "vec_cmp of a non-vector value")
			return
		}
		pred := ir.Cmp_Pred(inst.op)
		lane := sel_vec_elem_kind(s, inst.type)
		if lane == .F16 {
			// f16 masks are built lane by lane at lowering (the packed
			// compare would need a widening pass first).
			sel_fail(s, "f16 vector comparison")
			return
		}
		#partial switch pred {
		case .Eq, .Ne:
		case .Lt, .Le, .Gt, .Ge, .Ult, .Ule, .Ugt, .Uge:
		case:
			sel_fail(s, "unsupported vector comparison")
			return
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, args[0])
		b := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Vec_Cmp, type = inst.type, op2 = inst.op, dst = m_vreg(v), a = m_vreg(a), b = m_vreg(b)})

	case .Vec_Select:
		if len(args) != 3 || !sel_is_vec(s, args[0]) || !sel_is_vec(s, args[1]) || !sel_is_vec(s, args[2]) {
			sel_fail(s, "vec_select of non-vector operands")
			return
		}
		v := sel_vreg(s, inst.result)
		mask := sel_vreg(s, args[0])
		x := sel_vreg(s, args[1])
		y := sel_vreg(s, args[2])
		if s.failed {
			return
		}
		// Bitwise select, dst = y ^ ((x ^ y) & mask), built from existing Vec
		// ops (no dedicated MIR op). The mask lanes of a comparison are all
		// ones or all zeros, so this equals the per-lane choice.
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(v), a = m_vreg(y)})
		m_emit(s.mir, M_Instr{op = .Vec_Xor, type = inst.type, dst = m_vreg(v), a = m_vreg(v), b = m_vreg(x)})
		m_emit(s.mir, M_Instr{op = .Vec_And, type = inst.type, dst = m_vreg(v), a = m_vreg(v), b = m_vreg(mask)})
		m_emit(s.mir, M_Instr{op = .Vec_Xor, type = inst.type, dst = m_vreg(v), a = m_vreg(v), b = m_vreg(y)})

	case .Vec_Reduce:
		if !sel_is_vec(s, args[0]) {
			sel_fail(s, "vec_reduce of a non-vector value")
			return
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Vec_Reduce, type = inst.type, op2 = inst.op, dst = m_vreg(v), a = m_vreg(a)})

	case .Vec_Shuffle:
		if inst.bytes != nil {
			sel_vec_shuffle_general(s, inst)
			return
		}
		if !sel_is_vec(s, inst.result) || !sel_is_vec(s, args[0]) {
			sel_fail(s, "vec_shuffle of a non-vector value")
			return
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Vec_Shuffle, type = inst.type, dst = m_vreg(v), a = m_vreg(a), imm = i64(inst.op)})

	case .SIToFP: sel_un(s, inst, .SIToFP)
	case .UIToFP: sel_un(s, inst, .UIToFP)
	case .FPToSI: sel_un(s, inst, .FPToSI)
	case .FPToUI: sel_un(s, inst, .FPToUI)
	case .FPExt:
		if sel_kind(s, s.fn.values[int(args[0])].type) == .F16 {
			// f16 is an integer-class bit pattern: convert the bits, then
			// reinterpret as f32. The narrowing/widening pair is built for
			// exactly f16 <-> f32.
			if sel_kind(s, inst.type) != .F32 {
				sel_fail(s, "f16 extension to a non-f32 type")
				return
			}
			bits := m_new_vreg(s.mir, .Int, types.U32)
			src := sel_vreg(s, args[0])
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .F16_To_F32_Bits, type = types.U32, dst = m_vreg(bits), a = m_vreg(src)})
			v := sel_vreg(s, inst.result)
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .Bitcast_Int_Float, type = inst.type, type2 = types.U32, dst = m_vreg(v), a = m_vreg(bits)})
			return
		}
		sel_un(s, inst, .FPExt)
	case .FPTrunc:
		if sel_kind(s, inst.type) == .F16 {
			if sel_kind(s, s.fn.values[int(args[0])].type) != .F32 {
				sel_fail(s, "f16 truncation from a non-f32 type")
				return
			}
			bits := m_new_vreg(s.mir, .Int, types.U32)
			src := sel_vreg(s, args[0])
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .Bitcast_Float_Int, type = types.U32, type2 = s.fn.values[int(args[0])].type, dst = m_vreg(bits), a = m_vreg(src)})
			v := sel_vreg(s, inst.result)
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .F32_To_F16_Bits, type = inst.type, dst = m_vreg(v), a = m_vreg(bits)})
			return
		}
		sel_un(s, inst, .FPTrunc)

	case .Alloca:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		if inst.size < 0 {
			// Dynamic alloca: the size operand rides in `a`; the encoder
			// lowers rsp by the rounded count (the epilogue's rsp restore
			// reclaims it). size < 0 keeps it out of the static frame
			// layout in the allocator. A second operand is a runtime
			// alignment in `b` (the IR align field is 0 then).
			args := ir.inst_args(s.fn, inst)
			if len(args) != 1 && len(args) != 2 {
				sel_fail(s, "dynamic alloca without a size operand")
				return
			}
			sz := sel_vreg(s, args[0])
			if s.failed {
				return
			}
			mi := M_Instr{op = .Alloca, type = inst.type, dst = m_vreg(v), a = m_vreg(sz), size = -1, align = inst.align}
			if len(args) == 2 {
				al := sel_vreg(s, args[1])
				if s.failed {
					return
				}
				mi.b = m_vreg(al)
			}
			m_emit(s.mir, mi)
			return
		}
		// Any alignment is accepted: an alloca aligned beyond 16 makes the
		// frame over-aligned (ra_layout_frame realigns rbp in the prologue).
		m_emit(s.mir, M_Instr{op = .Alloca, type = inst.type, dst = m_vreg(v), size = inst.size, align = inst.align})

	case .Load:
		if sel_pair_operand(s, args[0]) {
			sel_fail(s, "load through a 2-word address")
			return
		}
		v := sel_vreg(s, inst.result)
		p := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		if vc := ir.value_class(s.tt, inst.type); vc == .Pair_Int || vc == .Pair_Float {
			sel_pair_load(s, v, p, s.fn.values[int(args[0])].type, inst.type)
			return
		}
		if ir.value_class(s.tt, inst.type) == .Vec128 {
			m_emit(s.mir, M_Instr{op = .Load, type = inst.type, dst = m_vreg(v), a = m_vreg(p)})
			return
		}
		if !sel_mem_kind_ok(s, inst.type) {
			sel_fail(s, fmt.tprintf("load of unsupported type %s (%%%d from %%%%d: %s; kind %v size %d class %v)", types.name_of(s.tt, inst.type), u32(v), u32(args[0]), types.name_of(s.tt, s.fn.values[int(args[0])].type), sel_kind(s, inst.type), types.size_of(s.tt, inst.type), ir.value_class(s.tt, inst.type)))
			return
		}
		m_emit(s.mir, M_Instr{op = .Load, type = inst.type, dst = m_vreg(v), a = m_vreg(p)})

	case .Store:
		if sel_pair_operand(s, args[0]) {
			sel_fail(s, "store through a 2-word address")
			return
		}
		p := sel_vreg(s, args[0])
		val := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		vt := s.fn.values[int(args[1])].type
		if vc := ir.value_class(s.tt, vt); vc == .Pair_Int || vc == .Pair_Float {
			sel_pair_store(s, p, val, s.fn.values[int(args[0])].type, vt)
			return
		}
		if ir.value_class(s.tt, vt) == .Vec128 {
			m_emit(s.mir, M_Instr{op = .Store, type = vt, a = m_vreg(p), b = m_vreg(val)})
			return
		}
		if !sel_mem_kind_ok(s, vt) {
			sel_fail(s, fmt.aprintf("store of unsupported type (%s)", types.name_of(s.tt, vt)))
			return
		}
		m_emit(s.mir, M_Instr{op = .Store, type = vt, a = m_vreg(p), b = m_vreg(val)})

	case .Blit:
		dst := sel_vreg(s, args[0])
		src := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		if !sel_blit(s, dst, src, inst.size) {
			sel_fail(s, "blit of unsupported size")
		}

	case .Mem_Zero:
		ptr := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		if !sel_mem_zero(s, ptr, inst.size) {
			sel_fail(s, "memory zero of unsupported size")
		}

	case .Mem_Copy_Dyn:
		// Runtime byte count: one rep movsb at every size. The direct
		// emitter word-loops below 128 bytes, but the SSA alternative it
		// replaces here is an IR byte loop, which loses to rep movsb at
		// every size measured (M8.130); a selector-side small-size word
		// loop would need its own CFG.
		dst := sel_vreg(s, args[0])
		src := sel_vreg(s, args[1])
		count := sel_vreg(s, args[2])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Rep_Copy_Dyn, a = m_vreg(dst), b = m_vreg(src), c = m_vreg(count)})

	case .Mem_Zero_Dyn:
		ptr := sel_vreg(s, args[0])
		count := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Rep_Zero_Dyn, a = m_vreg(ptr), c = m_vreg(count)})

	case .Field_Ptr:
		if sel_pair_operand(s, args[0]) {
			sel_fail(s, "field pointer on a 2-word value")
			return
		}
		v := sel_vreg(s, inst.result)
		base := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		if inst.size == 0 {
			m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(v), a = m_vreg(base)})
		} else {
			m_emit(s.mir, M_Instr{op = .Lea, type = inst.type, dst = m_vreg(v), a = m_vreg(base), imm = inst.size})
		}

	case .Elem_Ptr:
		if sel_pair_operand(s, args[0]) || sel_pair_operand(s, args[1]) {
			sel_fail(s, "element pointer on a 2-word value")
			return
		}
		v := sel_vreg(s, inst.result)
		base := sel_vreg(s, args[0])
		idx := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Elem_Ptr, type = inst.type, dst = m_vreg(v), a = m_vreg(base), b = m_vreg(idx), size = inst.size, align = inst.align})

	case .Global_Addr:
		gi := int(inst.int_value)
		if gi < 0 || gi >= len(s.m.program.globals) {
			sel_fail(s, "global index out of range")
			return
		}
		// Thread-local globals live in the PT_TLS block, not .data: their
		// address is fs-relative and their global offset is -1.
		if s.m.program.globals[gi].is_thread_local {
			v := sel_vreg(s, inst.result)
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .Tls_Addr, type = inst.type, dst = m_vreg(v), imm = i64(inst.int_value)})
			return
		}
		// Emit-layout offsets are known before procedures are emitted; a
		// negative offset means the global was not laid out (unreachable), in
		// which case the direct emitter is the safe path. A foreign global has
		// no emit slot by design: its address is a GOT load of the imported
		// symbol, which the encoder emits.
		if !s.m.program.globals[gi].is_foreign && s.m.global_offsets != nil && (gi >= len(s.m.global_offsets) || s.m.global_offsets[gi] < 0) {
			sel_fail(s, "global without an emit slot")
			return
		}
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Global_Addr, type = inst.type, dst = m_vreg(v), imm = i64(inst.int_value)})

	case .Proc_Addr:
		if s.elided[int(inst.result)] {
			return
		}
		pi := int(inst.int_value)
		if pi < 0 || pi >= len(s.m.program.procs) {
			sel_fail(s, "unsupported procedure address")
			return
		}
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Proc_Addr, type = inst.type, dst = m_vreg(v), imm = i64(inst.int_value)})

	case .Select:
		if sel_pair_operand(s, inst.result) || sel_pair_operand(s, args[1]) || sel_pair_operand(s, args[2]) {
			sel_pair_select(s, inst)
			return
		}
		v := sel_vreg(s, inst.result)
		cond := sel_vreg(s, args[0])
		x := sel_vreg(s, args[1])
		y := sel_vreg(s, args[2])
		if s.failed {
			return
		}
		then_l := m_new_label(s.mir)
		done_l := m_new_label(s.mir)
		m_emit(s.mir, M_Instr{op = .Test, type = inst.type, a = m_vreg(cond)})
		m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(then_l), op2 = u8(ir.Cmp_Pred.Ne)})
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(v), a = m_vreg(y)})
		m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(done_l)})
		m_emit(s.mir, M_Instr{op = .Label, imm = i64(then_l)})
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(v), a = m_vreg(x)})
		m_emit(s.mir, M_Instr{op = .Label, imm = i64(done_l)})

	case .Stack_Addr:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Stack_Addr, dst = m_vreg(v), op2 = inst.op, imm = i64(inst.int_value)})

	case .Read_Cycle_Counter:
		v := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Rdtsc, dst = m_vreg(v)})

	case .Debug_Trap:
		m_emit(s.mir, M_Instr{op = .Int3})

	case .Cpuid:
		if len(args) != 3 {
			sel_fail(s, "cpuid argument count")
			return
		}
		leaf := sel_vreg(s, args[0])
		subleaf := sel_vreg(s, args[1])
		buf := sel_vreg(s, args[2])
		if s.failed {
			return
		}
		// The leaf and subleaf go to eax/ecx as one parallel group so a swap
		// between their locations is ordered; the encoding reads them there.
		s.mir.next_par += 1
		par := s.mir.next_par
		m_emit(s.mir, M_Instr{op = .Mov, type = types.U32, dst = m_gp(.RAX), a = m_vreg(leaf), par = par})
		m_emit(s.mir, M_Instr{op = .Mov, type = types.U32, dst = m_gp(.RCX), a = m_vreg(subleaf), par = par})
		m_emit(s.mir, M_Instr{op = .Cpuid, a = m_vreg(buf), imm = i64(inst.int_value)})

	case .Xgetbv:
		if len(args) != 2 {
			sel_fail(s, "xgetbv argument count")
			return
		}
		index := sel_vreg(s, args[0])
		buf := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		s.mir.next_par += 1
		par := s.mir.next_par
		m_emit(s.mir, M_Instr{op = .Mov, type = types.U32, dst = m_gp(.RCX), a = m_vreg(index), par = par})
		m_emit(s.mir, M_Instr{op = .Xgetbv, a = m_vreg(buf), imm = i64(inst.int_value)})

	case .Syscall:
		// Linux x86-64: number in rax, arguments in rdi, rsi, rdx, r10, r8, r9
		// (7 = the number plus six arguments). The moves form one parallel
		// group so argument registers that feed each other are ordered.
		if len(args) < 1 || len(args) > 7 {
			sel_fail(s, "syscall argument count")
			return
		}
		if inst.result != ir.INVALID_VALUE && sel_pair_operand(s, inst.result) {
			sel_fail(s, "2-word syscall result")
			return
		}
		s.mir.next_par += 1
		par := s.mir.next_par
		arg_regs := [6]Reg{.RDI, .RSI, .RDX, .R10, .R8, .R9}
		for a, i in args {
			v := sel_vreg(s, a)
			if s.failed {
				return
			}
			dst := i == 0 ? m_gp(.RAX) : m_gp(arg_regs[i - 1])
			m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = dst, a = m_vreg(v), par = par})
		}
		m_emit(s.mir, M_Instr{op = .Syscall})
		if inst.result != ir.INVALID_VALUE {
			v := sel_vreg(s, inst.result)
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RAX)})
		}

	case .Atomic_Load:
		v := sel_vreg(s, inst.result)
		p := sel_vreg(s, args[0])
		if s.failed {
			return
		}
		if !sel_mem_kind_ok(s, inst.type) {
			sel_fail(s, fmt.aprintf("atomic load of unsupported type (%s)", types.name_of(s.tt, inst.type)))
			return
		}
		m_emit(s.mir, M_Instr{op = .Load, type = inst.type, dst = m_vreg(v), a = m_vreg(p)})

	case .Atomic_Store:
		p := sel_vreg(s, args[0])
		val := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		vt := s.fn.values[int(args[1])].type
		if !sel_mem_kind_ok(s, vt) {
			sel_fail(s, fmt.aprintf("atomic store of unsupported type (%s)", types.name_of(s.tt, vt)))
			return
		}
		m_emit(s.mir, M_Instr{op = .Store, type = vt, a = m_vreg(p), b = m_vreg(val)})

	case .Atomic_RMW:
		if sel_pair_operand(s, inst.result) || !sel_atomic_type_ok(s, inst.type) {
			sel_fail(s, fmt.aprintf("atomic read-modify-write of unsupported type (%s)", types.name_of(s.tt, inst.type)))
			return
		}
		v := sel_vreg(s, inst.result)
		p := sel_vreg(s, args[0])
		val := sel_vreg(s, args[1])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Atomic_RMW, type = inst.type, dst = m_vreg(v), a = m_vreg(p), b = m_vreg(val), op2 = inst.op})

	case .Atomic_CAS:
		if sel_pair_operand(s, inst.result) || !sel_atomic_type_ok(s, inst.type) {
			sel_fail(s, fmt.aprintf("atomic compare-exchange of unsupported type (%s)", types.name_of(s.tt, inst.type)))
			return
		}
		v := sel_vreg(s, inst.result)
		p := sel_vreg(s, args[0])
		expected := sel_vreg(s, args[1])
		new := sel_vreg(s, args[2])
		if s.failed {
			return
		}
		// The expected/new values stage into the ABI registers as one
		// parallel group; the CAS itself reads them and writes the old value.
		s.mir.next_par += 1
		par := s.mir.next_par
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_gp(.RAX), a = m_vreg(expected), par = par})
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_gp(.RDX), a = m_vreg(new), par = par})
		m_emit(s.mir, M_Instr{op = .Atomic_CAS, type = inst.type, dst = m_vreg(v), a = m_vreg(p)})

	case .Atomic_Fence:
		// x86-64: a plain load is an acquire and a plain store a release; a
		// locked RMW is seq_cst. A standalone fence needs no instruction.

	case .Mem_Cmp:
		sel_mem_cmp(s, inst)
	case .Deep_Eq:
		sel_deep_eq(s, inst)
	case .Call:
		sel_call(s, inst)

	case:
		sel_fail(s, "unsupported IR instruction")
	}
}

// sel_mem_cmp selects a Mem_Cmp to one parallel move into the helper's
// argument registers (RDI, RSI, RDX, RCX), a Helper_Call, and the result
// move out of RAX — the shared-helper shape of M8.127.
@(private)
sel_mem_cmp :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	if len(args) != 4 {
		sel_fail(s, "mem_cmp without four operands")
		return
	}
	mode := ir.Mem_Cmp_Mode(inst.op)
	unit := int(inst.size)
	if unit != 1 && unit != 2 && unit != 4 && unit != 8 {
		sel_fail(s, "mem_cmp with an unsupported unit size")
		return
	}
	if mode != .Lex && mode != .C_Str {
		sel_fail(s, "mem_cmp with an unknown mode")
		return
	}
	v := sel_vreg(s, inst.result)
	s.mir.next_par += 1
	par := s.mir.next_par
	for i in 0 ..< 4 {
		av := sel_vreg(s, args[i])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_gp(ARG_REGS[i]), a = m_vreg(av), par = par})
	}
	m_emit(s.mir, M_Instr{op = .Helper_Call, imm = i64(memcmp_key(unit, mode))})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RAX)})
}

// sel_const_u8 resolves a value that must be a compile-time byte (the
// imm8 of a pclmulqdq intrinsic call) through the Copy/Ext/Trunc chain
// the lowering puts around the cast(u8)IMM8 argument. Anything else
// (a phi, a parameter, arithmetic) is a runtime immediate.
@(private)
sel_const_u8 :: proc(s: ^Sel, v: ir.Value_ID) -> (u8, bool) {
	cur := v
	for _ in 0 ..< 8 {
		if int(cur) < 0 || int(cur) >= len(s.fn.values) {
			return 0, false
		}
		def := s.fn.values[int(cur)].inst
		if def == max(u32) || int(def) >= len(s.fn.insts) {
			return 0, false
		}
		di := &s.fn.insts[int(def)]
		#partial switch di.kind {
		case .Const_Int:
			return u8(di.int_value), true
		case .Copy, .Trunc, .Ext:
			a := ir.inst_args(s.fn, di)
			if len(a) != 1 {
				return 0, false
			}
			cur = a[0]
		case:
			return 0, false
		}
	}
	return 0, false
}

// sel_llvm_pclmulqdq selects a call to the stub-runtime foreign
// intrinsic llvm.x86.pclmulqdq (the _mm_clmulepi64_si128 wrapper body:
// proc(a, b: __m128i, imm8: u8) -> __m128i, and with it the crc32 fold
// wrappers built on it) to one Vec_Pclmulqdq MIR instruction, mirroring
// the direct emitter's emit_pclmulqdq. Returns false without failing
// when the callee is not that intrinsic; a pclmulqdq-shaped call that
// cannot be encoded fails selection with a precise reason so the
// procedure falls back whole. The .256 form is taken by the wide
// intercept below (lane-wise); the .512 form stays unsupported: wider
// vectors are memory objects, not Vec128 values.
@(private)
sel_llvm_pclmulqdq :: proc(s: ^Sel, inst: ^ir.Inst, args: []ir.Value_ID, callee_idx: int) -> bool {
	callee := &s.m.program.procs[callee_idx]
	if callee.foreign_link_name != "llvm.x86.pclmulqdq" {
		return false
	}
	if inst.op == 1 || inst.op == 2 || inst.result == ir.INVALID_VALUE {
		sel_fail(s, "pclmulqdq call with a hidden result buffer (llvm.x86.pclmulqdq)")
		return true
	}
	if callee.has_context {
		sel_fail(s, "pclmulqdq call with a context argument (llvm.x86.pclmulqdq)")
		return true
	}
	if len(args) != 4 {
		sel_fail(s, fmt.aprintf("pclmulqdq call with %d arguments (llvm.x86.pclmulqdq)", len(args) - 1))
		return true
	}
	a_v, b_v, imm_v := args[1], args[2], args[3]
	if !sel_is_vec(s, a_v) || !sel_is_vec(s, b_v) || !sel_is_vec(s, inst.result) {
		sel_fail(s, "pclmulqdq on a non-128-bit operand (llvm.x86.pclmulqdq)")
		return true
	}
	imm, ok := sel_const_u8(s, imm_v)
	if !ok {
		sel_fail(s, "pclmulqdq with a non-constant immediate (llvm.x86.pclmulqdq)")
		return true
	}
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, a_v)
	b := sel_vreg(s, b_v)
	if s.failed {
		return true
	}
	m_emit(s.mir, M_Instr{op = .Vec_Pclmulqdq, type = inst.type, dst = m_vreg(v), a = m_vreg(a), b = m_vreg(b), imm = i64(imm)})
	return true
}

// sel_llvm_scalar_intrinsics selects calls to the remaining stub-runtime
// foreign intrinsics the direct emitter lowers at call sites
// (intrinsics.odin): SSE4.2 scalar crc32, AES-NI, SSSE3 pshufb, SHA-NI, and
// the SSE2 cvtsd2ss scalar conversion. Like sel_llvm_pclmulqdq it returns
// false without failing when the callee is not one of them; a shaped call
// that cannot be encoded fails selection with a precise reason. The
// .256 forms of the AES-NI binary intrinsics are taken by the wide
// intercept below (lane-wise); the .512 forms stay unsupported (wider
// vectors are memory objects).
@(private)
sel_llvm_scalar_intrinsics :: proc(s: ^Sel, inst: ^ir.Inst, args: []ir.Value_ID, callee_idx: int) -> bool {
	callee := &s.m.program.procs[callee_idx]
	link := callee.foreign_link_name
	op: M_Op
	crc_size: i64
	is_crc := false
	switch link {
	case "llvm.x86.aesni.aesenc":          op = .Vec_Aesenc
	case "llvm.x86.aesni.aesenclast":      op = .Vec_Aesenclast
	case "llvm.x86.aesni.aesdec":          op = .Vec_Aesdec
	case "llvm.x86.aesni.aesdeclast":      op = .Vec_Aesdeclast
	case "llvm.x86.aesni.aesimc":          op = .Vec_Aesimc
	case "llvm.x86.aesni.aeskeygenassist": op = .Vec_Aeskeygenassist
	case "llvm.x86.ssse3.pshuf.b.128":     op = .Vec_Pshufb
	case "llvm.x86.sha1nexte":             op = .Vec_Sha1nexte
	case "llvm.x86.sha1msg1":              op = .Vec_Sha1msg1
	case "llvm.x86.sha1msg2":              op = .Vec_Sha1msg2
	case "llvm.x86.sha256msg1":            op = .Vec_Sha256msg1
	case "llvm.x86.sha256msg2":            op = .Vec_Sha256msg2
	case "llvm.x86.sha1rnds4":             op = .Vec_Sha1rnds4
	case "llvm.x86.sha256rnds2":           op = .Vec_Sha256rnds2
	case "llvm.x86.sse2.cvtsd2ss":         op = .Vec_Cvtsd2ss
	case "llvm.x86.sse42.crc32.32.8":      is_crc, crc_size = true, 1
	case "llvm.x86.sse42.crc32.32.16":     is_crc, crc_size = true, 2
	case "llvm.x86.sse42.crc32.32.32":     is_crc, crc_size = true, 4
	case "llvm.x86.sse42.crc32.64.64":     is_crc, crc_size = true, 8
	case: return false
	}
	if inst.op == 1 || inst.op == 2 || inst.result == ir.INVALID_VALUE {
		sel_fail(s, fmt.aprintf("intrinsic call with a hidden result buffer (%s)", link))
		return true
	}
	if callee.has_context {
		sel_fail(s, fmt.aprintf("intrinsic call with a context argument (%s)", link))
		return true
	}
	// Expected user arguments (args[0] is the callee).
	want_args := 3
	if op == .Vec_Aesimc {
		want_args = 2
	} else if op == .Vec_Aeskeygenassist {
		want_args = 3
	} else if op == .Vec_Sha256rnds2 || op == .Vec_Sha1rnds4 {
		want_args = 4
	}
	if len(args) != want_args {
		sel_fail(s, fmt.aprintf("intrinsic call with %d arguments (%s)", len(args) - 1, link))
		return true
	}
	if is_crc {
		acc_v, src_v := args[1], args[2]
		if sel_is_vec(s, acc_v) || sel_is_vec(s, src_v) || sel_is_vec(s, inst.result) ||
		   sel_pair_operand(s, acc_v) || sel_pair_operand(s, src_v) || sel_pair_operand(s, inst.result) {
			sel_fail(s, fmt.aprintf("crc32 on a non-scalar operand (%s)", link))
			return true
		}
		rk := sel_kind(s, s.fn.values[int(inst.result)].type)
		ak := sel_kind(s, s.fn.values[int(acc_v)].type)
		if (rk != .U32 && rk != .U64) || ak != rk || i64(types.size_of(s.tt, s.fn.values[int(src_v)].type)) != crc_size {
			sel_fail(s, fmt.aprintf("crc32 with mismatched operand shapes (%s)", link))
			return true
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, acc_v)
		b := sel_vreg(s, src_v)
		if s.failed {
			return true
		}
		m_emit(s.mir, M_Instr{op = .Crc32, type = inst.type, dst = m_vreg(v), a = m_vreg(a), b = m_vreg(b), imm = crc_size})
		return true
	}
	// Vector forms: every operand and the result are 128-bit Vec128 values.
	all_vec := sel_is_vec(s, inst.result)
	for i in 1 ..< len(args) {
		if op == .Vec_Aeskeygenassist && i == 2 { continue }
		if op == .Vec_Sha1rnds4 && i == 3 { continue }
		all_vec = all_vec && sel_is_vec(s, args[i])
	}
	if !all_vec {
		sel_fail(s, fmt.aprintf("intrinsic on a non-128-bit operand (%s)", link))
		return true
	}
	imm: i64
	if op == .Vec_Aeskeygenassist || op == .Vec_Sha1rnds4 {
		im_v := args[len(args) - 1]
		iv, ok := sel_const_u8(s, im_v)
		if !ok {
			sel_fail(s, fmt.aprintf("intrinsic with a non-constant immediate (%s)", link))
			return true
		}
		imm = i64(iv)
	}
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[1])
	b: VReg
	c: VReg
	if len(args) >= 3 && op != .Vec_Aeskeygenassist {
		b = sel_vreg(s, args[2])
	}
	if op == .Vec_Sha256rnds2 {
		c = sel_vreg(s, args[3])
	}
	if s.failed {
		return true
	}
	mi := M_Instr{op = op, type = inst.type, dst = m_vreg(v), a = m_vreg(a), imm = imm}
	if op != .Vec_Aesimc && op != .Vec_Aeskeygenassist {
		mi.b = m_vreg(b)
	}
	if op == .Vec_Sha256rnds2 {
		mi.c = m_vreg(c)
	}
	m_emit(s.mir, mi)
	return true
}
// sel_deep_eq selects a Deep_Eq to one parallel move of the two object
// addresses into the per-type equality helper's argument registers (RDI,
// RSI), a Helper_Call keyed by the compared type id, and the 1/0 result
// move out of RAX — the shared-helper shape of M8.127, with the helper ABI
// (lhs_addr, rhs_addr) -> bool of ensure_type_equal.
@(private)
sel_deep_eq :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	if len(args) != 2 {
		sel_fail(s, "deep_eq without two operands")
		return
	}
	v := sel_vreg(s, inst.result)
	s.mir.next_par += 1
	par := s.mir.next_par
	for i in 0 ..< 2 {
		av := sel_vreg(s, args[i])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_gp(ARG_REGS[i]), a = m_vreg(av), par = par})
	}
	m_emit(s.mir, M_Instr{op = .Helper_Call, imm = i64(deep_eq_key(int(inst.int_value)))})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RAX)})
}

// sel_is_wide256_addr reports whether value `v` is a single-word
// address (the operand/result shape of a 256-bit SIMD intrinsic call:
// the lowering stages wide operands in 32-byte allocas and passes
// their addresses, sometimes through a transmute to ^u8, so the
// 32-byte shape is validated on the callee signature instead).
@(private)
sel_is_wide256_addr :: proc(s: ^Sel, v: ir.Value_ID) -> bool {
	if int(v) >= len(s.fn.values) {
		return false
	}
	cls, ok := sel_class(s, s.fn.values[int(v)].type)
	return ok && cls == .Int
}

// sel_llvm_wide_intrinsic selects the packed multiply-add / absolute-sum
// intrinsics behind adler32_simd (M8.149) and the VAES 256-bit AES-NI
// forms (M8.159), following the pclmulqdq intercept above: the 128-bit
// SSE2/SSSE3 forms (_mm_sad_epu8, _mm_madd_epi16, _mm_maddubs_epi16)
// select to one Vec_Psadbw / Vec_Pmaddwd / Vec_Pmaddubsw MIR instruction
// over Vec128 values, and the 256-bit AVX2/VAES forms (_mm256_sad_epu8,
// _mm256_madd_epi16, _mm256_maddubs_epi16, _mm256_clmulepi64_epi128,
// _mm256_aesenc/aesenclast/aesdec/aesdeclast_epi128) select as two
// lane-wise applications of the same 128-bit ops: a 256-bit value is a
// memory object in the IR and the AVX2/VAES instructions are lane-local,
// so each 16-byte lane is loaded from the operand address, operated on,
// and stored to the hidden result buffer lane (read-before-write per
// lane, so an output buffer aliasing an input still behaves). Returns
// false without failing when the callee is not one of these intrinsics;
// a recognized intrinsic whose call shape cannot be encoded fails
// selection with a precise reason so the procedure falls back whole.
// core:simd/x86 declares no aesimc.256/aeskeygenassist.256 forms
// (those instructions exist only at 128 bits), so the four binary
// VAES ops are the whole .256 AES surface; the .512 forms stay
// declined by the generic stub-runtime gate below.
@(private)
sel_llvm_wide_intrinsic :: proc(s: ^Sel, inst: ^ir.Inst, args: []ir.Value_ID, callee_idx: int) -> bool {
	callee := &s.m.program.procs[callee_idx]
	link := callee.foreign_link_name
	op: M_Op
	wide := false
	has_imm := false
	switch link {
	case "llvm.x86.sse2.psad.bw":         op = .Vec_Psadbw
	case "llvm.x86.sse2.pmadd.wd":        op = .Vec_Pmaddwd
	case "llvm.x86.ssse3.pmadd.ub.sw.128": op = .Vec_Pmaddubsw
	case "llvm.x86.avx2.psad.bw":         op = .Vec_Psadbw; wide = true
	case "llvm.x86.avx2.pmadd.wd":        op = .Vec_Pmaddwd; wide = true
	case "llvm.x86.avx2.pmadd.ub.sw":     op = .Vec_Pmaddubsw; wide = true
	case "llvm.x86.pclmulqdq.256":        op = .Vec_Pclmulqdq; wide = true; has_imm = true
	case "llvm.x86.aesni.aesenc.256":     op = .Vec_Aesenc; wide = true
	case "llvm.x86.aesni.aesenclast.256": op = .Vec_Aesenclast; wide = true
	case "llvm.x86.aesni.aesdec.256":     op = .Vec_Aesdec; wide = true
	case "llvm.x86.aesni.aesdeclast.256": op = .Vec_Aesdeclast; wide = true
	case: return false
	}
	if callee.has_context {
		sel_fail(s, fmt.aprintf("intrinsic call with a context argument (%s)", link))
		return true
	}
	if !wide {
		if inst.op == 1 || inst.op == 2 || inst.result == ir.INVALID_VALUE {
			sel_fail(s, fmt.aprintf("intrinsic call with a hidden result buffer (%s)", link))
			return true
		}
		if len(args) != 3 {
			sel_fail(s, fmt.aprintf("intrinsic call with %d arguments (%s)", len(args) - 1, link))
			return true
		}
		a_v, b_v := args[1], args[2]
		if !sel_is_vec(s, a_v) || !sel_is_vec(s, b_v) || !sel_is_vec(s, inst.result) {
			sel_fail(s, fmt.aprintf("intrinsic on a non-128-bit operand (%s)", link))
			return true
		}
		v := sel_vreg(s, inst.result)
		a := sel_vreg(s, a_v)
		b := sel_vreg(s, b_v)
		if s.failed {
			return true
		}
		m_emit(s.mir, M_Instr{op = op, type = inst.type, dst = m_vreg(v), a = m_vreg(a), b = m_vreg(b)})
		return true
	}
	// Wide form: the foreign intrinsic returns a 32-byte memory object
	// through a hidden result buffer (args[1]), with the two operands
	// as 32-byte memory objects behind it.
	if inst.op != 1 || inst.result != ir.INVALID_VALUE {
		sel_fail(s, fmt.aprintf("wide intrinsic without a hidden result buffer (%s)", link))
		return true
	}
	want := 4
	if has_imm {
		want = 5
	}
	if len(args) != want {
		sel_fail(s, fmt.aprintf("wide intrinsic call with %d arguments (%s)", len(args) - 1, link))
		return true
	}
	out_v, a_v, b_v := args[1], args[2], args[3]
	// The 32-byte shape lives on the callee signature (two 32-byte
	// vector parameters, a 32-byte result, plus the imm8 byte for
	// pclmulqdq.256); the call operands are single-word addresses.
	sig_ok := types.size_of(s.tt, callee.return_type) == 32 && callee.param_count == want - 2 && len(callee.locals) >= callee.param_count
	if sig_ok {
		for i in 0 ..< callee.param_count {
			want_size := 32
			if has_imm && i == callee.param_count - 1 {
				want_size = 1
			}
			if types.size_of(s.tt, callee.locals[i].type) != want_size {
				sig_ok = false
			}
		}
	}
	if !sig_ok || !sel_is_wide256_addr(s, out_v) || !sel_is_wide256_addr(s, a_v) || !sel_is_wide256_addr(s, b_v) {
		sel_fail(s, fmt.aprintf("wide intrinsic on a non-256-bit operand (%s)", link))
		return true
	}
	imm: u8 = 0
	if has_imm {
		ok: bool
		imm, ok = sel_const_u8(s, args[4])
		if !ok {
			sel_fail(s, fmt.aprintf("wide intrinsic with a non-constant immediate (%s)", link))
			return true
		}
	}
	out_r := sel_vreg(s, out_v)
	a_r := sel_vreg(s, a_v)
	b_r := sel_vreg(s, b_v)
	if s.failed {
		return true
	}
	vec_t := types.add_simd(s.tt, types.U8, 16)
	for lane in 0 ..< 2 {
		off := i64(lane * 16)
		av := m_new_vreg(s.mir, .Vec128, vec_t)
		bv := m_new_vreg(s.mir, .Vec128, vec_t)
		rv := m_new_vreg(s.mir, .Vec128, vec_t)
		m_emit(s.mir, M_Instr{op = .Load, type = vec_t, dst = m_vreg(av), a = m_vreg(a_r), imm = off})
		m_emit(s.mir, M_Instr{op = .Load, type = vec_t, dst = m_vreg(bv), a = m_vreg(b_r), imm = off})
		m_emit(s.mir, M_Instr{op = op, type = vec_t, dst = m_vreg(rv), a = m_vreg(av), b = m_vreg(bv), imm = i64(imm)})
		m_emit(s.mir, M_Instr{op = .Store, type = vec_t, a = m_vreg(out_r), b = m_vreg(rv), imm = off})
	}
	return true
}

// sel_is_llvm_f16_intrinsic reports whether a foreign link name is an
// llvm.*.f16 intrinsic: those link to the f32 libm function and need the
// direct emitter's f16 <-> f32 wrapping around the call.
@(private)
sel_is_llvm_f16_intrinsic :: proc(name: string) -> bool {
	return len(name) > 9 && name[:5] == "llvm." && name[len(name)-4:] == ".f16"
}

sel_call :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	if len(args) < 1 {
		sel_fail(s, "call without a callee")
		return
	}
	callee_v := args[0]
	// A multi-return call passes its result buffer as args[1]. op = 1 is the
	// Odin hidden-buffer convention; op = 2 is a foreign (C ABI) multi-result
	// call whose C tuple return is scattered into that buffer.
	has_out := inst.op == 1 || inst.op == 2
	foreign_multi := inst.op == 2
	arg_base := 1
	if has_out {
		arg_base = 2
	}
	// Resolve the callee: a direct procedure address, or a procedure value
	// whose procedure type carries the signature.
	callee_idx := -1
	def := s.fn.values[int(callee_v)].inst
	if def != max(u32) {
		callee_inst := &s.fn.insts[int(def)]
		if callee_inst.kind == .Proc_Addr {
			callee_idx = int(callee_inst.int_value)
		}
	}
	callee_name := "<indirect>"
	has_ctx := false
	is_foreign := false
	// sret_ok: the callee's hidden result-buffer pointer (RDI) cannot be
	// retained past the return, so the frame layout may share the
	// buffer's slot outside its span (M8.139). Set for direct internal
	// callees (the hidden pointer is not user-visible in the callee) and
	// for indirect multi-return callees (a conforming callee implements
	// the Odin hidden-buffer convention, which only Odin-generated procs
	// do). Left clear for direct foreign and indirect single-result
	// callees, where a C SysV sret callee is possible (conservative).
	sret_ok := false
	// variadic_foreign: the variadic tail is passed flat, after the fixed
	// parameters (a C variadic call), so more arguments than parameters are
	// legal. variadic_al: AL carries the vector-register count before the call
	// (SysV AMD64 requires it for every variadic C call).
	variadic_foreign := false
	variadic_al := false
	ret_type := types.VOID
	param_count := 0
	// C tuple return layout of a foreign multi-result call (op = 2): the
	// SysV classes and per-result offsets of the tuple the C ABI returns.
	foreign_layout: Foreign_Return_Layout
	defer if foreign_multi {
		delete(foreign_layout.offsets)
	}
	arg_types: []types.ID
	arg_types_owned := false
	defer if arg_types_owned {
		delete(arg_types)
	}
	if callee_idx >= 0 {
		if callee_idx >= len(s.m.program.procs) {
			sel_fail(s, "callee index out of range")
			return
		}
		callee := &s.m.program.procs[callee_idx]
		// The 128-bit pclmulqdq intrinsic lowers inline (M8.148) and the
		// packed sad/madd intrinsics behind adler32_simd and the VAES
		// 256-bit AES intrinsics lower inline in both widths (M8.149,
		// M8.159); every other stub-runtime foreign callee keeps the
		// precise decline below, naming its LLVM intrinsic when it has one.
		if callee.is_foreign && is_stub_runtime_foreign(callee) && (sel_llvm_pclmulqdq(s, inst, args, callee_idx) || sel_llvm_wide_intrinsic(s, inst, args, callee_idx)) {
			return
		}
		if callee.is_foreign && is_stub_runtime_foreign(callee) && sel_llvm_scalar_intrinsics(s, inst, args, callee_idx) {
			return
		}
		if callee.is_asm || callee.is_stub || (callee.is_foreign && is_stub_runtime_foreign(callee)) {
			if callee.is_foreign && len(callee.foreign_link_name) > 5 && callee.foreign_link_name[:5] == "llvm." {
				sel_fail(s, fmt.aprintf("call to unsupported LLVM intrinsic (%s, %s)", callee.foreign_link_name, callee.name))
			} else {
				sel_fail(s, fmt.aprintf("call to unsupported procedure kind (%s)", callee.name))
			}
			return
		}
		is_foreign = callee.is_foreign
		if is_foreign && sel_is_llvm_f16_intrinsic(callee.foreign_link_name) {
			// llvm.*.f16 intrinsics link to the f32 libm function: the direct
			// emitter widens every f16 argument to f32 and narrows the result,
			// but the selector classification and result capture here are
			// f16-shaped, so a call emitted as-is would pass garbage. Decline
			// the procedure to the direct emitter instead of emitting it wrong.
			sel_fail(s, fmt.aprintf("call to an f16 LLVM intrinsic (%s)", callee.foreign_link_name))
			return
		}
		sret_ok = !is_foreign
		if foreign_multi {
			if !is_foreign {
				sel_fail(s, "foreign multi-result call to a non-foreign procedure")
				return
			}
			foreign_layout = foreign_return_layout(s.tt, callee.returns[:])
		}
		// A variadic C callee takes the extra arguments flat, after the fixed
		// parameters (the lowerer keeps them that way and promotes them).
		variadic_foreign = is_foreign && callee.is_variadic
		variadic_al = variadic_foreign
		if len(callee.returns) > 1 && !has_out {
			sel_fail(s, "call with multiple results")
			return
		}
		callee_name = callee.name
		has_ctx = callee.has_context
		ret_type = callee.return_type
		param_count = callee.param_count
		append(&s.mir.calls, callee_idx)
	} else {
		cty := s.fn.values[int(callee_v)].type
		for types.kind_of(s.tt, cty) == .Pointer {
			cty = types.elem_of(s.tt, cty)
		}
		if !types.is_proc_type(s.tt, cty) {
			sel_fail(s, "indirect call of a non-procedure value")
			return
		}
		pd := types.proc_data(s.tt, cty)
		if pd.is_variadic && pd.variadic_index < 0 {
			// A foreign procedure value: the C variadic tail is flat after
			// the fixed parameters, like a direct C variadic call.
			if !pd.is_contextless {
				sel_fail(s, "indirect variadic call to a procedure with a context")
				return
			}
			variadic_foreign = true
			variadic_al = true
		}
		// A variadic procedure type with variadic_index >= 0 passes its tail
		// packed as one slice argument (an Odin `..T` parameter): it is an
		// ordinary argument and needs neither the count exception nor AL.
		if len(pd.returns) > 1 && !has_out {
			sel_fail(s, "call with multiple results")
			return
		}
		has_ctx = !pd.is_contextless
		sret_ok = len(pd.returns) > 1
		if len(pd.returns) == 1 {
			ret_type = pd.returns[0]
		}
		param_count = len(pd.params)
		arg_types = pd.params[:]
	}
	if foreign_multi && callee_idx < 0 {
		// The C tuple return layout needs the callee's declared results; a
		// procedure value carries no foreign-ness to apply it to.
		sel_fail(s, "foreign multi-result call through a procedure value")
		return
	}
	// A context-taking callee gets one extra IR argument at the end: the
	// address of the caller's context local.
	arg_count := len(args) - arg_base - (1 if has_ctx else 0)
	if callee_idx >= 0 && !has_ctx && !variadic_foreign && arg_count == param_count + 1 {
		// A contextless callee called through a contextful procedure value
		// (an Allocator_Proc field holding a contextless allocator): the
		// caller passed a trailing context the callee ignores.
		arg_count -= 1
	}
	if arg_count < param_count || (arg_count != param_count && !variadic_foreign) {
		sel_fail(s, "call argument count mismatch")
		return
	}
	if callee_idx >= 0 {
		// The fixed parameters take their declared types; the variadic tail
		// of a C call is classified from the lowered value types (already
		// carrying the default argument promotions).
		callee := &s.m.program.procs[callee_idx]
		arg_types = make([]types.ID, arg_count)
		arg_types_owned = true
		for i in 0 ..< param_count {
			arg_types[i] = callee.locals[i].type
		}
		for i in param_count ..< arg_count {
			arg_types[i] = s.fn.values[int(args[arg_base + i])].type
		}
	} else if arg_count > param_count {
		// The same flat C variadic tail on a procedure value: the fixed
		// parameters keep the procedure type's declared types, the tail is
		// classified from the lowered value types.
		ext := make([]types.ID, arg_count)
		arg_types_owned = true
		for i in 0 ..< param_count {
			ext[i] = arg_types[i]
		}
		for i in param_count ..< arg_count {
			ext[i] = s.fn.values[int(args[arg_base + i])].type
		}
		arg_types = ext
	}
	// A foreign multi-result call does not use the Odin hidden-buffer convention:
	// its C tuple is returned in registers, or through a hidden pointer when
	// the tuple is MEMORY class (force_sret).
	layout := classify_arguments(s.tt, ret_type, has_out && !foreign_multi, arg_types, has_ctx, is_foreign, foreign_multi && foreign_layout.uses_memory)
	defer delete(layout.locations)
	// Indirect calls with stack-passed aggregate arguments are emitted: the
	// comparator call of the sort network (two stack aggregates) used to
	// produce a null callee, which the allocator soundness fixes resolved
	// (docs/ssa_backend_status.md, the append/allocator section).
	// 16-byte SIMD is SSE + SSEUP in one whole XMM register, which the Vec128
	// moves handle. Aggregates whose upper eightbyte is SSEUP (the upper half
	// of the lower eightbyte's XMM register: a struct holding a 16-byte vector,
	// or a vector straddling the eightbyte boundary) are staged word by word
	// and merged into the register with Mov_High after the argument moves.
	// (f16 is integer-classed inside the SSA subset but ABI-passed in XMM: the
	// cross-bank moves are f16 moves in the encoder.)
	// Foreign (C ABI) calls share this path: the layout comes from the same
	// classify_arguments as the direct emitter, aggregate arguments stage
	// their eightbytes from the value's address like any Odin aggregate, and
	// small aggregate results are reassembled from rax:rdx/xmm0:xmm1 below.
	if os.get_env("ODINC_DEBUG_SSA_DUMP_LAYOUT", context.temp_allocator) != "" {
		// One line per call: the ABI decision for every argument, for
		// comparing a call's parallel group with the layout it should realize.
		fmt.eprintfln("call %s: has_out=%v ctx_reg=%d sret=%v multi_out=%v", callee_name, has_out, layout.context_reg, layout.uses_sret, layout.uses_multi_out)
		for loc, i in layout.locations {
			fmt.eprintfln("  arg %d kind=%v words=%d regs=[%d,%d] stack_off=%d", i, loc.kind, loc.words, loc.word_reg[0], loc.word_reg[1], loc.stack_offset)
		}
	}
	if layout.uses_multi_out && !has_out {
		sel_fail(s, "call with hidden result pointer")
		return
	}
	stack_total := align_up_int(layout.stack_bytes, 16)
	if stack_total > s.mir.outgoing {
		s.mir.outgoing = stack_total
	}
	// Note: with a dynamic alloca live, rsp is lowered and the outgoing
	// area at [rsp+off] would land inside the dynamic block. The encoder
	// reserves `outgoing` bytes below every dynamic block for exactly
	// this (see the .Alloca encode), so rsp-relative staging stays sound.

	// External multi-result calls: args[1] is the internal buffer the results
	// are scattered into, and the C tuple needs its own staging image (the
	// hidden pointer or the returned registers write the C layout there).
	out_ptr := INVALID_VREG
	if has_out {
		out_ptr = sel_vreg(s, args[1])
		if s.failed {
			return
		}
	}
	c_ptr := INVALID_VREG
	if foreign_multi {
		c_ptr = m_new_vreg(s.mir, .Int, types.RAWPTR)
		c_size := max(foreign_layout.size, 8)
		c_size = (c_size + 7) &~ 7
		m_emit(s.mir, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(c_ptr), size = i64(c_size), align = 8})
	}

	// Register-passed aggregate arguments are addresses: load each ABI word
	// into a temp first (before any parallel argument move can overwrite the
	// address register), then move the temps like scalar arguments.
	// Stack-passed aggregates skip the temps at every size: the
	// stack-argument pass below copies them straight to the outgoing area
	// with sel_blit (Vec128 unroll up to BLIT_MAX_UNROLL, one `rep movsb`
	// above it), so no size cap applies (M8.135).
	agg_total := 0
	agg_off := make([]int, arg_count)
	defer delete(agg_off)
	for loc, i in layout.locations {
		agg_off[i] = -1
		if ir.value_class(s.tt, arg_types[i]) == .Mem && loc.kind == .Register {
			if loc.size > 16 {
				// The classifier only register-passes aggregates of at most
				// 16 bytes (two eightbytes); anything wider is on the stack.
				sel_fail(s, "register-passed aggregate wider than 16 bytes")
				return
			}
			agg_off[i] = agg_total
			agg_total += loc.words
		}
	}
	agg_temps := make([]VReg, agg_total)
	defer delete(agg_temps)
	for loc, i in layout.locations {
		if agg_off[i] < 0 {
			continue
		}
		av := sel_vreg(s, args[arg_base + i])
		if s.failed {
			return
		}
		src := av
		if loc.size % 8 != 0 {
			// The last eightbyte is partial: stage the aggregate into a padded
			// frame temp first, so loading a whole eightbyte never reads past
			// the value (a source ending at a page boundary would fault).
			staged := m_new_vreg(s.mir, .Int, types.RAWPTR)
			m_emit(s.mir, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(staged), size = i64((loc.size + 7) &~ 7), align = 8})
			m_emit(s.mir, M_Instr{op = .Rep_Copy, a = m_vreg(staged), b = m_vreg(av), imm = i64(loc.size)})
			src = staged
		}
		for w in 0 ..< loc.words {
			if loc.kind == .Register && loc.word_reg[w] < 0 {
				// Padding eightbyte: no register carries it.
				agg_temps[agg_off[i] + w] = INVALID_VREG
				continue
			}
			is_f := loc.kind == .Register && loc.word_is_float[w]
			wt := is_f ? types.F64 : types.INT
			temp := m_new_vreg(s.mir, is_f ? ir.Val_Class.Float : .Int, wt)
			addr_t := m_new_vreg(s.mir, .Int, types.RAWPTR)
			m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(addr_t), a = m_vreg(src), imm = i64(8 * w)})
			m_emit(s.mir, M_Instr{op = .Load, type = wt, dst = m_vreg(temp), a = m_vreg(addr_t)})
			agg_temps[agg_off[i] + w] = temp
		}
	}

	// Stack-passed arguments first, so scratch registers used by their copies
	// do not clobber incoming register arguments.
	for loc, i in layout.locations {
		if loc.kind != .Stack {
			continue
		}
		if ir.value_class(s.tt, arg_types[i]) == .Mem {
			// Stack-passed by-value aggregate of any size: materialize the
			// outgoing slot's address (a Lea off rsp) and copy with sel_blit
			// - 16-byte Vec128 pairs up to BLIT_MAX_UNROLL, one rep movsb
			// above it, exact byte tails for partial eightbytes (no read
			// past the value). The source address is a live vreg at these
			// instructions, so the allocator keeps it out of the scratch
			// sets the copies use.
			av := sel_vreg(s, args[arg_base + i])
			if s.failed {
				return
			}
			dst := m_new_vreg(s.mir, .Int, types.RAWPTR)
			m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(dst), a = m_stack(loc.stack_offset)})
			if !sel_blit(s, dst, av, i64(loc.size)) {
				sel_fail(s, "stack aggregate argument copy failed")
				return
			}
			continue
		}
		av := sel_vreg(s, args[arg_base + i])
		if s.failed {
			return
		}
		if ir.value_class(s.tt, arg_types[i]) == .Vec128 {
			// One whole XMM word: a single 16-byte store, not per-word moves.
			m_emit(s.mir, M_Instr{op = .Mov, type = arg_types[i], dst = m_stack(loc.stack_offset), a = m_vreg(av)})
			continue
		}
		words := int(ra_vreg_words(s.mir, int(av)))
		if words != loc.words {
			sel_fail(s, "stack argument word count mismatch")
			return
		}
		// A BE bit-set pair passes its memory image on the stack: swap the
		// words to BE order in temps (whole-value exchange for a scalar
		// backing, per-element chunks for an array backing), matching the
		// typed store the direct emitter uses for stack arguments. The
		// callee's stack-parameter load swaps back.
		stack_words := [2]VReg{INVALID_VREG, INVALID_VREG}
		if words > 1 {
			if es := bitset_be_elem_size(s.tt, arg_types[i]); es >= 16 {
				stack_words[0] = m_new_vreg(s.mir, .Int, types.U64)
				stack_words[1] = m_new_vreg(s.mir, .Int, types.U64)
				m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = m_vreg(stack_words[0]), a = m_vreg_word(av, 1)})
				m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = m_vreg(stack_words[1]), a = m_vreg_word(av, 0)})
			} else if es > 1 {
				for w in 0 ..< 2 {
					stack_words[w] = m_new_vreg(s.mir, .Int, types.U64)
					sel_bitset_word_chunk_swap(s, m_vreg(stack_words[w]), m_vreg_word(av, w), es)
				}
			}
		}
		for w in 0 ..< words {
			// Each word of a 2-word stack argument is a plain machine word:
			// the pair type itself is not a memory-encodable kind.
			wt := words > 1 ? types.INT : arg_types[i]
			if !sel_mem_kind_ok(s, wt) && words == 1 {
				sel_fail(s, "stack argument of unsupported type")
				return
			}
			b_op := m_vreg_word(av, w)
			if stack_words[w] != INVALID_VREG {
				b_op = m_vreg(stack_words[w])
			}
			m_emit(s.mir, M_Instr{op = .Store_Stack, type = wt, a = m_stack(loc.stack_offset + 8 * w), b = b_op})
		}
	}
	// Register arguments (and the context slot) are one parallel move: a
	// source may already sit in another argument's destination register.
	// SSEUP words cannot join it: they merge into the upper half of the XMM
	// register the lower word was just moved to, which must happen after the
	// whole group (a group member reading that register must see its old
	// value first). They are collected and emitted right after the group.
	high_merges := make([dynamic]High_Merge)
	defer delete(high_merges)
	s.mir.next_par += 1
	par := s.mir.next_par
	for loc, i in layout.locations {
		if loc.kind != .Register {
			continue
		}
		av := sel_vreg(s, args[arg_base + i])
		if s.failed {
			return
		}
		if loc.float_reg {
			// A scalar float argument: one XMM word.
			m_emit(s.mir, M_Instr{op = .Mov, type = arg_types[i], dst = m_xmm(Xmm(u8(loc.reg_start))), a = m_vreg_word(av, 0), par = par})
			continue
		}
		if ir.value_class(s.tt, arg_types[i]) == .Vec128 {
			// One whole XMM register carries the vector (SSE + SSEUP).
			m_emit(s.mir, M_Instr{op = .Mov, type = arg_types[i], dst = m_xmm(Xmm(u8(loc.word_reg[0]))), a = m_vreg(av), par = par})
			continue
		}
		if agg_off[i] >= 0 {
			for w in 0 ..< loc.words {
				if loc.word_reg[w] < 0 {
					continue
				}
				wt := loc.word_is_float[w] ? types.F64 : types.INT
				if loc.word_high[w] {
					// SSEUP: the upper half of word w-1's XMM register.
					append(&high_merges, High_Merge{reg = Xmm(u8(loc.word_reg[w])), src = agg_temps[agg_off[i] + w]})
				} else if loc.word_is_float[w] {
					m_emit(s.mir, M_Instr{op = .Mov, type = wt, dst = m_xmm(Xmm(u8(loc.word_reg[w]))), a = m_vreg(agg_temps[agg_off[i] + w]), par = par})
				} else {
					m_emit(s.mir, M_Instr{op = .Mov, type = wt, dst = m_gp(ARG_REGS[loc.word_reg[w]]), a = m_vreg(agg_temps[agg_off[i] + w]), par = par})
				}
			}
			continue
		}
		words := int(ra_vreg_words(s.mir, int(av)))
		if words != loc.words {
			sel_fail(s, "call argument word count mismatch")
			return
		}
		for w in 0 ..< words {
			if loc.word_reg[w] < 0 {
				continue
			}
			wt := arg_types[i]
			if words > 1 {
				wt = loc.word_is_float[w] ? types.F64 : types.INT
			}
			if loc.word_is_float[w] {
				m_emit(s.mir, M_Instr{op = .Mov, type = wt, dst = m_xmm(Xmm(u8(loc.word_reg[w]))), a = m_vreg_word(av, w), par = par})
			} else {
				m_emit(s.mir, M_Instr{op = .Mov, type = wt, dst = m_gp(ARG_REGS[loc.word_reg[w]]), a = m_vreg_word(av, w), par = par})
			}
		}
	}
	if has_out {
		// Hidden result buffer, in the first argument register like the
		// direct emitter's multi-return ABI. A foreign multi-result call
		// passes the C staging image instead when the tuple is MEMORY class
		// (the callee writes the C layout there); otherwise the tuple comes
		// back in registers.
		if foreign_multi {
			if foreign_layout.uses_memory {
				m_emit(s.mir, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(ARG_REGS[0]), a = m_vreg(c_ptr), par = par, sret = true})
			}
		} else {
			// sret_ok (computed during callee resolution) marks the
			// callees whose hidden-buffer pointer cannot be retained
			// past the return (M8.139); see sel_call.
			m_emit(s.mir, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(ARG_REGS[0]), a = m_vreg_word(out_ptr, 0), par = par, sret = sret_ok})
		}
	}
	if layout.has_context {
		// The callee copies the context from the address we pass.
		ctx_v := sel_vreg(s, args[len(args) - 1])
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(ARG_REGS[layout.context_reg]), a = m_vreg(ctx_v), par = par})
	}
	if len(high_merges) > 0 {
		// After the parallel group the low halves are in their XMM registers and
		// nothing reads those registers again before the call, so the SSEUP
		// upper halves can be merged (movhps/punpcklqdq: no scratch register).
		for hm in high_merges {
			m_emit(s.mir, M_Instr{op = .Mov_High, type = types.F64, dst = m_xmm(hm.reg), a = m_vreg(hm.src)})
		}
	}
	if callee_idx >= 0 {
		if variadic_al {
			sel_emit_variadic_al(s, layout)
		}
		m_emit(s.mir, M_Instr{op = .Call, imm = i64(callee_idx)})
	} else {
		// The callee address goes through R11 in the same parallel group, so
		// the argument moves cannot clobber it (and it cannot clobber them).
		cv := sel_vreg(s, callee_v)
		if s.failed {
			return
		}
		m_emit(s.mir, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(.R11), a = m_vreg(cv), par = par})
		if variadic_al {
			// After the callee move: the callee value may live in RAX, and
			// the AL write clobbers it.
			sel_emit_variadic_al(s, layout)
		}
		m_emit(s.mir, M_Instr{op = .Call_Indirect, a = m_gp(.R11)})
	}

	if foreign_multi {
		// The C tuple return: register eightbytes are spilled into the
		// staging image (the callee already wrote it for MEMORY class),
		// then every result is copied from its C tuple offset into its
		// internal Odin slot.
		words_map: [2]Abi_Word
		if !foreign_layout.uses_memory {
			words_map, _, _ = map_aggregate_words(foreign_layout.classes, foreign_layout.words)
			temps := make([]VReg, foreign_layout.words)
			defer delete(temps)
			s.mir.next_par += 1
			par := s.mir.next_par
			for w in 0 ..< foreign_layout.words {
				wm := words_map[w]
				if wm.reg < 0 {
					temps[w] = INVALID_VREG
					continue
				}
				if wm.is_float {
					if wm.high {
						temps[w] = m_new_vreg(s.mir, .Int, types.INT)
						m_emit(s.mir, M_Instr{op = .High_Out, type = types.F64, dst = m_vreg(temps[w]), a = m_xmm(Xmm(u8(wm.reg))), par = par})
					} else {
						temps[w] = m_new_vreg(s.mir, .Float, types.F64)
						m_emit(s.mir, M_Instr{op = .Mov, type = types.F64, dst = m_vreg(temps[w]), a = m_xmm(Xmm(u8(wm.reg))), par = par})
					}
				} else {
					temps[w] = m_new_vreg(s.mir, .Int, types.INT)
					reg := wm.reg == 0 ? Reg.RAX : Reg.RDX
					m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(temps[w]), a = m_gp(reg), par = par})
				}
			}
			for w in 0 ..< foreign_layout.words {
				if temps[w] == INVALID_VREG {
					continue
				}
				addr := m_new_vreg(s.mir, .Int, types.RAWPTR)
				m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(addr), a = m_vreg(c_ptr), imm = i64(8 * w)})
				wt := words_map[w].is_float && !words_map[w].high ? types.F64 : types.INT
				m_emit(s.mir, M_Instr{op = .Store, type = wt, a = m_vreg(addr), b = m_vreg(temps[w])})
			}
		}
		cursor := 0
		callee := &s.m.program.procs[callee_idx]
		for ret, i in callee.returns {
			slot := ir.multi_return_slot_offset(s.tt, ret.type, &cursor)
			size := types.size_of(s.tt, ret.type)
			if size <= 0 {
				continue
			}
			src := m_new_vreg(s.mir, .Int, types.RAWPTR)
			dst := m_new_vreg(s.mir, .Int, types.RAWPTR)
			m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(src), a = m_vreg(c_ptr), imm = i64(foreign_layout.offsets[i])})
			m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(dst), a = m_vreg(out_ptr), imm = i64(slot)})
			m_emit(s.mir, M_Instr{op = .Rep_Copy, a = m_vreg(dst), b = m_vreg(src), imm = i64(size)})
		}
		return
	}

	if inst.result != ir.INVALID_VALUE {
		rv := sel_vreg(s, inst.result)
		if s.failed {
			return
		}
		cls, ok := sel_class(s, inst.type)
		if !ok {
			sel_fail(s, "call result of unsupported type")
			return
		}
		if ir.value_class(s.tt, inst.type) == .Mem {
			// Small aggregate return: words arrive in rax:rdx / xmm0:xmm1.
			// Move them into temps first: the alloca/lea encodings use RAX
			// as scratch in spill mode and would destroy word 0. Then spill
			// the temps into a temp object whose address is the result.
			// An SSEUP word is the upper half of the preceding XMM register:
			// it is captured with High_Out into an integer temp.
			size := types.size_of(s.tt, inst.type)
			classes, words := classify_aggregate(s.tt, inst.type)
			words_map, _, _ := map_aggregate_words(classes, words)
			temps := make([]VReg, words)
			defer delete(temps)
			s.mir.next_par += 1
			par := s.mir.next_par
			for w in 0 ..< words {
				wm := words_map[w]
				if wm.reg < 0 {
					// Padding eightbyte: no register carries it.
					temps[w] = INVALID_VREG
					continue
				}
				if wm.is_float {
					if wm.high {
						temps[w] = m_new_vreg(s.mir, .Int, types.INT)
						m_emit(s.mir, M_Instr{op = .High_Out, type = types.F64, dst = m_vreg(temps[w]), a = m_xmm(Xmm(u8(wm.reg))), par = par})
					} else {
						temps[w] = m_new_vreg(s.mir, .Float, types.F64)
						m_emit(s.mir, M_Instr{op = .Mov, type = types.F64, dst = m_vreg(temps[w]), a = m_xmm(Xmm(u8(wm.reg))), par = par})
					}
				} else {
					temps[w] = m_new_vreg(s.mir, .Int, types.INT)
					reg := wm.reg == 0 ? Reg.RAX : Reg.RDX
					m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(temps[w]), a = m_gp(reg), par = par})
				}
			}
			tmp := m_new_vreg(s.mir, .Int, types.RAWPTR)
			// At least one eightbyte: a zero-sized aggregate still gets a
			// valid address and its (padding) word is written below.
			object_size := (size + 7) &~ 7
			if object_size < 8 {
				object_size = 8
			}
			m_emit(s.mir, M_Instr{op = .Alloca, type = types.add_pointer(s.tt, inst.type), dst = m_vreg(tmp), size = i64(object_size), align = 8})
			for w in 0 ..< words {
				addr_t := m_new_vreg(s.mir, .Int, types.RAWPTR)
				m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(addr_t), a = m_vreg(tmp), imm = i64(8 * w)})
				if temps[w] == INVALID_VREG {
					// Padding eightbyte: the direct emitter stores zero here,
					// and the whole result object (padding included) may be
					// read back through a transmute.
					zero := m_new_vreg(s.mir, .Int, types.INT)
					m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(zero), imm = 0})
					m_emit(s.mir, M_Instr{op = .Store, type = types.INT, a = m_vreg(addr_t), b = m_vreg(zero)})
					continue
				}
				wt := words_map[w].is_float && !words_map[w].high ? types.F64 : types.INT
				m_emit(s.mir, M_Instr{op = .Store, type = wt, a = m_vreg(addr_t), b = m_vreg(temps[w])})
			}
			m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(rv), a = m_vreg(tmp)})
		} else {
			#partial switch cls {
			case .Pair_Int:
				s.mir.next_par += 1
				par := s.mir.next_par
				m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg_word(rv, 0), a = m_gp(.RAX), par = par})
				m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg_word(rv, 1), a = m_gp(.RDX), par = par})
			case .Pair_Float:
				s.mir.next_par += 1
				par := s.mir.next_par
				m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg_word(rv, 0), a = m_xmm(.XMM0), par = par})
				m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg_word(rv, 1), a = m_xmm(.XMM1), par = par})
			case .Float:
				m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(rv), a = m_xmm(.XMM0)})
			case .Vec128:
				// 16-byte vector result: the whole value is in XMM0.
				m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(rv), a = m_xmm(.XMM0)})
			case .Int:
				if sel_kind(s, inst.type) == .F16 {
					// The ABI returns a half in XMM0; the SSA value is an
					// integer-class bit pattern (the move normalizes it).
					m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(rv), a = m_xmm(.XMM0)})
				} else {
					m_emit(s.mir, M_Instr{op = .Normalize, type = inst.type, dst = m_vreg(rv), a = m_gp(.RAX)})
				}
			case:
				m_emit(s.mir, M_Instr{op = .Normalize, type = inst.type, dst = m_vreg(rv), a = m_gp(.RAX)})
			}
		}
	}
}

// sel_emit_variadic_al sets AL to the number of vector registers used by the
// arguments of a variadic C call. SysV AMD64 requires it so the callee's
// va_start knows where the register save area ends; it is an upper bound (the
// callee may spill all of XMM0-XMM7), clamped to 8.
@(private)
sel_emit_variadic_al :: proc(s: ^Sel, layout: Call_Layout) {
	xmm_used := 0
	for loc in layout.locations {
		if loc.kind != .Register {
			continue
		}
		if loc.float_reg {
			xmm_used += 1
		} else {
			for w in 0 ..< loc.words {
				if loc.word_is_float[w] {
					xmm_used += 1
				}
			}
		}
	}
	if xmm_used > 8 {
		xmm_used = 8
	}
	m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.U32, dst = m_gp(.RAX), imm = i64(xmm_used)})
}

// --- Terminators ---

@(private)
sel_block_has_phi :: proc(s: ^Sel, block: ir.Block_ID) -> bool {
	if int(block) >= len(s.fn.blocks) || len(s.fn.blocks[int(block)].insts) == 0 {
		return false
	}
	first := s.fn.insts[int(s.fn.blocks[int(block)].insts[0])]
	return first.kind == .Phi
}

// sel_phi_copies emits the moves for the phis of `to` on the edge from `from`.
// `edge` distinguishes the two edges of a Cond_Br (0 = then, 1 = else) since a
// block can be both targets. All moves of one edge form a parallel-move group:
// they must all read their sources before writing any destination.
@(private)
sel_phi_copies :: proc(s: ^Sel, from, to: ir.Block_ID, edge: int) {
	if s.failed || int(to) >= len(s.fn.blocks) {
		return
	}
	par: u32
	has_par := false
	for inst_idx in s.fn.blocks[int(to)].insts {
		inst := &s.fn.insts[int(inst_idx)]
		if inst.kind != .Phi {
			break
		}
		preds := ir.inst_phi_preds(s.fn, inst)
		incoming := ir.inst_args(s.fn, inst)
		// `edge` only selects between occurrences when the predecessor appears
		// twice in the phi (a Cond_Br whose targets are the same block). A
		// block listed once is the same edge for both, so the single
		// occurrence always matches.
		from_count := 0
		for p in preds {
			if p == from {
				from_count += 1
			}
		}
		occ := 0
		for p, i in preds {
			if p != from {
				continue
			}
			if occ != edge && from_count > 1 {
				occ += 1
				continue
			}
			dst := sel_vreg(s, inst.result)
			src := sel_vreg(s, incoming[i])
			if s.failed {
				return
			}
			if !has_par {
				s.mir.next_par += 1
				par = s.mir.next_par
				has_par = true
			}
			if is_pair_class(ir.value_class(s.tt, inst.type)) {
				for w in 0 ..< 2 {
					m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg_word(dst, w), a = m_vreg_word(src, w), par = par})
				}
			} else {
				m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg(dst), a = m_vreg(src), par = par})
			}
			break
		}
	}
}

@(private)
sel_terminator :: proc(s: ^Sel, from: ir.Block_ID, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	#partial switch inst.kind {
	case .Br:
		to := ir.Block_ID(args[0])
		sel_phi_copies(s, from, to, 0)
		m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(u32(to))})

	case .Cond_Br:
		cond := args[0]
		then_b := ir.Block_ID(args[1])
		else_b := ir.Block_ID(args[2])
		need_t := sel_block_has_phi(s, then_b)
		need_e := sel_block_has_phi(s, else_b)
		pred := ir.Cmp_Pred.Ne
		fused := s.fused[int(cond)]
		if fused {
			def := s.fn.values[int(cond)].inst
			pred = ir.Cmp_Pred(s.fn.insts[int(def)].op)
		} else {
			cv := sel_vreg(s, cond)
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .Test, a = m_vreg(cv)})
		}
		if !need_t && !need_e {
			m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(u32(then_b)), op2 = u8(pred)})
			m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(u32(else_b))})
			return
		}
		t_edge := m_new_label(s.mir)
		m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(t_edge), op2 = u8(pred)})
		if need_e {
			sel_phi_copies(s, from, else_b, 1)
		}
		m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(u32(else_b))})
		m_emit(s.mir, M_Instr{op = .Label, imm = i64(t_edge)})
		sel_phi_copies(s, from, then_b, 0)
		m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(u32(then_b))})

	case .Ret:
		if len(args) == 1 {
			t := s.fn.values[int(args[0])].type
			// An aggregate return value is an address typed ^T; classify by
			// the declared result type when the function has one.
			if len(s.fn.return_types) > 0 {
				t = s.fn.return_types[0]
			} else if types.kind_of(s.tt, t) == .Pointer && ir.value_class(s.tt, types.elem_of(s.tt, t)) == .Mem {
				t = types.elem_of(s.tt, t)
			}
			cls := ir.value_class(s.tt, t)
			v := sel_vreg(s, args[0])
			if s.failed {
				return
			}
			#partial switch cls {
			case .Mem:
				// Small aggregate return: load each word from the address,
				// then move them to rax:rdx / xmm0:xmm1 in one parallel group.
				// An SSEUP word is the upper half of the preceding XMM
				// register: it is merged after the group (nothing reads that
				// register afterwards).
				classes, words := classify_aggregate(s.tt, t)
				words_map, _, _ := map_aggregate_words(classes, words)
				temps := make([]VReg, words)
				defer delete(temps)
				for w in 0 ..< words {
					is_f := words_map[w].is_float
					wt := is_f ? types.F64 : types.INT
					temps[w] = m_new_vreg(s.mir, is_f ? ir.Val_Class.Float : .Int, wt)
					addr_t := m_new_vreg(s.mir, .Int, types.RAWPTR)
					m_emit(s.mir, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(addr_t), a = m_vreg(v), imm = i64(8 * w)})
					m_emit(s.mir, M_Instr{op = .Load, type = wt, dst = m_vreg(temps[w]), a = m_vreg(addr_t)})
				}
				s.mir.next_par += 1
				par := s.mir.next_par
				high_merges := make([dynamic]High_Merge)
				defer delete(high_merges)
				for w in 0 ..< words {
					wm := words_map[w]
					if wm.reg < 0 {
						continue
					}
					if wm.is_float {
						if wm.high {
							append(&high_merges, High_Merge{reg = Xmm(u8(wm.reg)), src = temps[w]})
						} else {
							m_emit(s.mir, M_Instr{op = .Mov, type = types.F64, dst = m_xmm(Xmm(u8(wm.reg))), a = m_vreg(temps[w]), par = par})
						}
					} else {
						reg := wm.reg == 0 ? Reg.RAX : Reg.RDX
						m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_gp(reg), a = m_vreg(temps[w]), par = par})
					}
				}
				for hm in high_merges {
					m_emit(s.mir, M_Instr{op = .Mov_High, type = types.F64, dst = m_xmm(hm.reg), a = m_vreg(hm.src)})
				}
			case .Pair_Int:
				// SysV returns a 16-byte integer-class aggregate in rax:rdx.
				// One parallel group: the source pair may hold rax and rdx
				// crossed.
				s.mir.next_par += 1
				par := s.mir.next_par
				m_emit(s.mir, M_Instr{op = .Mov, type = t, dst = m_gp(.RAX), a = m_vreg_word(v, 0), par = par})
				m_emit(s.mir, M_Instr{op = .Mov, type = t, dst = m_gp(.RDX), a = m_vreg_word(v, 1), par = par})
			case .Pair_Float:
				s.mir.next_par += 1
				par := s.mir.next_par
				m_emit(s.mir, M_Instr{op = .Mov, type = t, dst = m_xmm(.XMM0), a = m_vreg_word(v, 0), par = par})
				m_emit(s.mir, M_Instr{op = .Mov, type = t, dst = m_xmm(.XMM1), a = m_vreg_word(v, 1), par = par})
			case .Float:
				m_emit(s.mir, M_Instr{op = .Mov, type = t, dst = m_xmm(.XMM0), a = m_vreg(v)})
			case .Vec128:
				// 16-byte vector return: the whole value goes to XMM0.
				m_emit(s.mir, M_Instr{op = .Mov, type = t, dst = m_xmm(.XMM0), a = m_vreg(v)})
			case .Int:
				if sel_kind(s, t) == .F16 {
					// A half returns in XMM0; the SSA value is integer-class.
					m_emit(s.mir, M_Instr{op = .Mov, type = t, dst = m_xmm(.XMM0), a = m_vreg(v)})
				} else {
					rt := t
					if len(s.fn.return_types) > 0 {
						rt = s.fn.return_types[0]
					}
					m_emit(s.mir, M_Instr{op = .Normalize, type = rt, dst = m_gp(.RAX), a = m_vreg(v)})
				}
			case:
				rt := t
				if len(s.fn.return_types) > 0 {
					rt = s.fn.return_types[0]
				}
				m_emit(s.mir, M_Instr{op = .Normalize, type = rt, dst = m_gp(.RAX), a = m_vreg(v)})
			}
		}
		m_emit(s.mir, M_Instr{op = .Ret})

	case .Unreachable:
		m_emit(s.mir, M_Instr{op = .Ud2})

	case .Trap:
		if len(args) == 1 {
			// assert/panic: the message lives in .rodata (a Const_Str
			// operand); the abort sequence writes it and exits.
			a := sel_vreg(s, args[0])
			if s.failed {
				return
			}
			m_emit(s.mir, M_Instr{op = .Abort, a = m_vreg(a), imm = inst.size})
		} else {
			m_emit(s.mir, M_Instr{op = .Trap})
		}

	case:
		sel_fail(s, "unsupported terminator")
	}
}

// --- 2-word (pair) legalization ---
//
// The MIR operand model is one machine word per operand, so a 2-word value is
// legalized into one instruction per word: both words belong to the same vreg
// and therefore to one pair live interval (two registers or a 16-byte slot),
// which is what exercises pair allocation end to end.

@(private)
sel_pair_mov :: proc(s: ^Sel, dst, src: ir.Value_ID) {
	d := sel_vreg(s, dst)
	x := sel_vreg(s, src)
	if s.failed {
		return
	}
	s.mir.next_par += 1
	par := s.mir.next_par
	type_id := s.fn.values[int(dst)].type
	// One parallel-move group: both words are read before either is written,
	// so crossed register assignments resolve correctly.
	for w in 0 ..< 2 {
		m_emit(s.mir, M_Instr{op = .Mov, type = type_id, dst = m_vreg_word(d, w), a = m_vreg_word(x, w), par = par})
	}
}

// sel_pair_select legalizes a 2-word select into one branch that moves both
// words of the chosen arm: the condition is a single word, so the test is
// shared and each arm copies its two words.
@(private)
sel_pair_select :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	if !sel_pair_operand(s, inst.result) || !sel_pair_operand(s, args[1]) || !sel_pair_operand(s, args[2]) {
		sel_fail(s, "select mixing 2-word and 1-word values")
		return
	}
	v := sel_vreg(s, inst.result)
	cond := sel_vreg(s, args[0])
	x := sel_vreg(s, args[1])
	y := sel_vreg(s, args[2])
	if s.failed {
		return
	}
	then_l := m_new_label(s.mir)
	done_l := m_new_label(s.mir)
	m_emit(s.mir, M_Instr{op = .Test, type = s.fn.values[int(args[0])].type, a = m_vreg(cond)})
	m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(then_l), op2 = u8(ir.Cmp_Pred.Ne)})
	for w in 0 ..< 2 {
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg_word(v, w), a = m_vreg_word(y, w)})
	}
	m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(done_l)})
	m_emit(s.mir, M_Instr{op = .Label, imm = i64(then_l)})
	for w in 0 ..< 2 {
		m_emit(s.mir, M_Instr{op = .Mov, type = inst.type, dst = m_vreg_word(v, w), a = m_vreg_word(x, w)})
	}
	m_emit(s.mir, M_Instr{op = .Label, imm = i64(done_l)})
}

// sel_pair_addsub legalizes a 2-word add/sub into a low-word Add/Sub (which
// sets the carry/borrow) and a high-word Adc/Sbb. Nothing between the two may
// write flags: the rewrite only inserts mov/lea, which do not.
@(private)
sel_pair_addsub :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	is_add := inst.kind == .Add
	m_emit(s.mir, M_Instr{op = is_add ? .Add : .Sub, type = types.INT, dst = m_vreg_word(v, 0), a = m_vreg_word(a, 0), b = m_vreg_word(b, 0)})
	m_emit(s.mir, M_Instr{op = is_add ? .Adc : .Sbb, type = types.INT, dst = m_vreg_word(v, 1), a = m_vreg_word(a, 1), b = m_vreg_word(b, 1)})
}

// sel_pair_icmp legalizes equality of 2-word values word by word: both words
// must match (Eq) or either may differ (Ne). Ordered comparisons need a
// high-word-first branch and fall back. Strings are the exception: their words
// are a data pointer and a length, so equality is content equality and goes
// through sel_string_icmp.
@(private)
sel_pair_icmp :: proc(s: ^Sel, inst: ^ir.Inst) {
	pred := ir.Cmp_Pred(inst.op)
	// The legalized sequence ends with and/or, which clobbers the compare
	// flags: the branch must test the materialized boolean.
	s.fused[int(inst.result)] = false
	args := ir.inst_args(s.fn, inst)
	if sel_kind(s, s.fn.values[int(args[0])].type) == .String {
		sel_string_icmp(s, inst, pred)
		return
	}
	if sel_kind(s, s.fn.values[int(args[0])].type) == .Bit_Set && pred != .Eq && pred != .Ne {
		sel_pair_bitset_icmp(s, inst, pred)
		return
	}
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	if pred == .Eq || pred == .Ne {
		e0 := m_new_vreg(s.mir, .Int, types.BOOL)
		e1 := m_new_vreg(s.mir, .Int, types.BOOL)
		wp := pred == .Eq ? ir.Cmp_Pred.Eq : ir.Cmp_Pred.Ne
		m_emit(s.mir, M_Instr{op = .Cmp, type = types.INT, a = m_vreg_word(a, 0), b = m_vreg_word(b, 0)})
		m_emit(s.mir, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(e0), op2 = u8(wp)})
		m_emit(s.mir, M_Instr{op = .Cmp, type = types.INT, a = m_vreg_word(a, 1), b = m_vreg_word(b, 1)})
		m_emit(s.mir, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(e1), op2 = u8(wp)})
		m_emit(s.mir, M_Instr{op = pred == .Eq ? .And : .Or, type = types.BOOL, dst = m_vreg(v), a = m_vreg(e0), b = m_vreg(e1)})
		return
	}
	// Ordered: compare the high words first, then the low words only when the
	// high words are equal. The high comparison follows the signedness of the
	// value; the low word is always compared unsigned (lexicographic order on
	// two's-complement words).
	signed := false
	#partial switch ir.Cmp_Pred(inst.op) {
	case .Lt, .Le, .Gt, .Ge:
		signed = true
	}
	hi_pred: ir.Cmp_Pred
	lo_pred: ir.Cmp_Pred
	// Every ordered predicate, signed or unsigned, must be mapped: an
	// unmapped one leaves hi_pred/lo_pred at Eq, which silently compares
	// only the high words (bit_set ordering lowers to Ult/Ugt).
	#partial switch pred {
	case .Lt, .Le, .Ult, .Ule:
		hi_pred = signed ? .Lt : .Ult
		lo_pred = pred == .Lt || pred == .Ult ? .Ult : .Ule
	case .Gt, .Ge, .Ugt, .Uge:
		hi_pred = signed ? .Gt : .Ugt
		lo_pred = pred == .Gt || pred == .Ugt ? .Ugt : .Uge
	}
	eh := m_new_vreg(s.mir, .Int, types.BOOL)
	ee := m_new_vreg(s.mir, .Int, types.BOOL)
	el := m_new_vreg(s.mir, .Int, types.BOOL)
	m_emit(s.mir, M_Instr{op = .Cmp, type = types.INT, a = m_vreg_word(a, 1), b = m_vreg_word(b, 1)})
	m_emit(s.mir, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(eh), op2 = u8(hi_pred)})
	m_emit(s.mir, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(ee), op2 = u8(ir.Cmp_Pred.Eq)})
	m_emit(s.mir, M_Instr{op = .Cmp, type = types.INT, a = m_vreg_word(a, 0), b = m_vreg_word(b, 0)})
	m_emit(s.mir, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(el), op2 = u8(lo_pred)})
	m_emit(s.mir, M_Instr{op = .And, type = types.BOOL, dst = m_vreg(ee), a = m_vreg(ee), b = m_vreg(el)})
	m_emit(s.mir, M_Instr{op = .Or, type = types.BOOL, dst = m_vreg(v), a = m_vreg(eh), b = m_vreg(ee)})
}

// sel_pair_bin applies a word-wise binary operation (bitwise) to both words.
@(private)
sel_pair_bin :: proc(s: ^Sel, inst: ^ir.Inst, op: M_Op) {
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	for w in 0 ..< 2 {
		m_emit(s.mir, M_Instr{op = op, type = types.INT, dst = m_vreg_word(v, w), a = m_vreg_word(a, w), b = m_vreg_word(b, w)})
	}
}

// sel_string_icmp compares string contents byte by byte. Word equality would
// only compare the data pointer and length: two strings with equal contents in
// distinct buffers must still compare equal. Lengths are compared first, then
// the bytes. Only Eq/Ne are reasoned about here; ordered string comparison
// falls back to the direct emitter rather than silently comparing headers.
@(private)
sel_string_icmp :: proc(s: ^Sel, inst: ^ir.Inst, pred: ir.Cmp_Pred) {
	if pred != .Eq && pred != .Ne {
		sel_fail(s, "ordered comparison of strings")
		return
	}
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	// Strings of u16 code units (string16) count length in elements, so the
	// loop loads and steps by the element type, not by bytes.
	str_ty := s.fn.values[int(args[0])].type
	for types.is_distinct(s.tt, str_ty) {
		str_ty = types.elem_of(s.tt, str_ty)
	}
	elem := types.elem_of(s.tt, str_ty)
	elem_size := types.size_of(s.tt, elem)
	if elem_size <= 0 {
		sel_fail(s, "string of unsupported element type")
		return
	}
	// Loop state: both data pointers and the remaining length. Fresh vregs
	// keep the operands live for their later uses.
	lp := m_new_vreg(s.mir, .Int, types.RAWPTR)
	rp := m_new_vreg(s.mir, .Int, types.RAWPTR)
	n := m_new_vreg(s.mir, .Int, types.INT)
	cl := m_new_vreg(s.mir, .Int, elem)
	cr := m_new_vreg(s.mir, .Int, elem)
	loop_l := m_new_label(s.mir)
	eq_l := m_new_label(s.mir)
	ne_l := m_new_label(s.mir)
	done_l := m_new_label(s.mir)
	eq_imm: i64 = pred == .Eq ? 1 : 0
	ne_imm: i64 = pred == .Eq ? 0 : 1
	m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(lp), a = m_vreg_word(a, 0)})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(rp), a = m_vreg_word(b, 0)})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(n), a = m_vreg_word(a, 1)})
	m_emit(s.mir, M_Instr{op = .Cmp, type = types.INT, a = m_vreg_word(a, 1), b = m_vreg_word(b, 1)})
	m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(ne_l), op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(s.mir, M_Instr{op = .Label, imm = i64(loop_l)})
	m_emit(s.mir, M_Instr{op = .Test, type = types.INT, a = m_vreg(n)})
	m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(eq_l), op2 = u8(ir.Cmp_Pred.Eq)})
	m_emit(s.mir, M_Instr{op = .Load, type = elem, dst = m_vreg(cl), a = m_vreg(lp)})
	m_emit(s.mir, M_Instr{op = .Load, type = elem, dst = m_vreg(cr), a = m_vreg(rp)})
	m_emit(s.mir, M_Instr{op = .Cmp, type = elem, a = m_vreg(cl), b = m_vreg(cr)})
	m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(ne_l), op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(s.mir, M_Instr{op = .Add, type = types.INT, dst = m_vreg(lp), a = m_vreg(lp), b = m_imm(i64(elem_size))})
	m_emit(s.mir, M_Instr{op = .Add, type = types.INT, dst = m_vreg(rp), a = m_vreg(rp), b = m_imm(i64(elem_size))})
	m_emit(s.mir, M_Instr{op = .Sub, type = types.INT, dst = m_vreg(n), a = m_vreg(n), b = m_imm(1)})
	m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(loop_l)})
	m_emit(s.mir, M_Instr{op = .Label, imm = i64(eq_l)})
	m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.BOOL, dst = m_vreg(v), imm = eq_imm})
	m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(done_l)})
	m_emit(s.mir, M_Instr{op = .Label, imm = i64(ne_l)})
	m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.BOOL, dst = m_vreg(v), imm = ne_imm})
	m_emit(s.mir, M_Instr{op = .Label, imm = i64(done_l)})
}

// sel_pair_shift legalizes a 2-word shift by a one-word count, mirroring the
// direct emitter's emit_int128_binary: the count is an unsigned 64-bit number,
// 0 copies the value, >= 128 gives zero (or the sign fill for an arithmetic
// right shift), 64..127 shifts the other word and 1..63 cross-shifts. Every
// partial shift is by a count in 1..63, so the scalar checked-shift semantics
// only ever fire on the complementary count 64-cnt, where the x86-masked
// result would be the identity: zero is exactly what the composition wants.
@(private)
sel_pair_shift :: proc(s: ^Sel, inst: ^ir.Inst, is_left, signed_right: bool) {
	if ir.value_class(s.tt, inst.type) == .Pair_Float {
		sel_fail(s, "shift of a float pair")
		return
	}
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	c := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	cnt := m_new_vreg(s.mir, .Int, types.U64)
	rlo := m_new_vreg(s.mir, .Int, types.U64)
	rhi := m_new_vreg(s.mir, .Int, types.U64)
	m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = m_vreg(cnt), a = m_vreg(c)})
	done_l := m_new_label(s.mir)
	nz_l := m_new_label(s.mir)
	m_emit(s.mir, M_Instr{op = .Test, type = types.U64, a = m_vreg(cnt)})
	m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(nz_l), op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = m_vreg(rlo), a = m_vreg_word(a, 0)})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = m_vreg(rhi), a = m_vreg_word(a, 1)})
	m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(done_l)})

	m_emit(s.mir, M_Instr{op = .Label, imm = i64(nz_l)})
	lt128_l := m_new_label(s.mir)
	m_emit(s.mir, M_Instr{op = .Cmp, type = types.U64, a = m_vreg(cnt), b = m_imm(128)})
	m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(lt128_l), op2 = u8(ir.Cmp_Pred.Ult)})
	if signed_right {
		m_emit(s.mir, M_Instr{op = .Sar, type = types.U64, dst = m_vreg(rhi), a = m_vreg_word(a, 1), b = m_imm(63)})
		m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = m_vreg(rlo), a = m_vreg(rhi)})
	} else {
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.U64, dst = m_vreg(rlo), imm = 0})
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.U64, dst = m_vreg(rhi), imm = 0})
	}
	m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(done_l)})

	m_emit(s.mir, M_Instr{op = .Label, imm = i64(lt128_l)})
	lt64_l := m_new_label(s.mir)
	m_emit(s.mir, M_Instr{op = .Cmp, type = types.U64, a = m_vreg(cnt), b = m_imm(64)})
	m_emit(s.mir, M_Instr{op = .Jcc, imm = i64(lt64_l), op2 = u8(ir.Cmp_Pred.Ult)})
	cnt64 := m_new_vreg(s.mir, .Int, types.U64)
	m_emit(s.mir, M_Instr{op = .Sub, type = types.U64, dst = m_vreg(cnt64), a = m_vreg(cnt), b = m_imm(64)})
	if is_left {
		m_emit(s.mir, M_Instr{op = .Shl, type = types.U64, dst = m_vreg(rhi), a = m_vreg_word(a, 0), b = m_vreg(cnt64)})
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.U64, dst = m_vreg(rlo), imm = 0})
	} else if signed_right {
		m_emit(s.mir, M_Instr{op = .Sar, type = types.U64, dst = m_vreg(rhi), a = m_vreg_word(a, 1), b = m_imm(63)})
		m_emit(s.mir, M_Instr{op = .Sar, type = types.U64, dst = m_vreg(rlo), a = m_vreg_word(a, 1), b = m_vreg(cnt64)})
	} else {
		m_emit(s.mir, M_Instr{op = .Shr, type = types.U64, dst = m_vreg(rlo), a = m_vreg_word(a, 1), b = m_vreg(cnt64)})
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.U64, dst = m_vreg(rhi), imm = 0})
	}
	m_emit(s.mir, M_Instr{op = .Jmp, imm = i64(done_l)})

	m_emit(s.mir, M_Instr{op = .Label, imm = i64(lt64_l)})
	comp := m_new_vreg(s.mir, .Int, types.U64)
	m_emit(s.mir, M_Instr{op = .Sub, type = types.U64, dst = m_vreg(comp), a = m_imm(64), b = m_vreg(cnt)})
	t := m_new_vreg(s.mir, .Int, types.U64)
	if is_left {
		m_emit(s.mir, M_Instr{op = .Shl, type = types.U64, dst = m_vreg(rlo), a = m_vreg_word(a, 0), b = m_vreg(cnt)})
		m_emit(s.mir, M_Instr{op = .Shr, type = types.U64, dst = m_vreg(t), a = m_vreg_word(a, 0), b = m_vreg(comp)})
		m_emit(s.mir, M_Instr{op = .Shl, type = types.U64, dst = m_vreg(rhi), a = m_vreg_word(a, 1), b = m_vreg(cnt)})
		m_emit(s.mir, M_Instr{op = .Or, type = types.U64, dst = m_vreg(rhi), a = m_vreg(rhi), b = m_vreg(t)})
	} else {
		m_emit(s.mir, M_Instr{op = .Shr, type = types.U64, dst = m_vreg(rlo), a = m_vreg_word(a, 0), b = m_vreg(cnt)})
		m_emit(s.mir, M_Instr{op = .Shl, type = types.U64, dst = m_vreg(t), a = m_vreg_word(a, 1), b = m_vreg(comp)})
		m_emit(s.mir, M_Instr{op = .Or, type = types.U64, dst = m_vreg(rlo), a = m_vreg(rlo), b = m_vreg(t)})
		op := signed_right ? M_Op.Sar : M_Op.Shr
		m_emit(s.mir, M_Instr{op = op, type = types.U64, dst = m_vreg(rhi), a = m_vreg_word(a, 1), b = m_vreg(cnt)})
	}

	m_emit(s.mir, M_Instr{op = .Label, imm = i64(done_l)})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = m_vreg_word(v, 0), a = m_vreg(rlo)})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = m_vreg_word(v, 1), a = m_vreg(rhi)})
}

// sel_pair_neg negates a 2-word value: an integer pair is ~x + 1 with the carry
// chained from the low word, a float pair (complex128) is component negate.
@(private)
sel_pair_neg :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	if s.failed {
		return
	}
	if ir.value_class(s.tt, inst.type) == .Pair_Float {
		m_emit(s.mir, M_Instr{op = .FNeg, type = types.F64, dst = m_vreg_word(v, 0), a = m_vreg_word(a, 0)})
		m_emit(s.mir, M_Instr{op = .FNeg, type = types.F64, dst = m_vreg_word(v, 1), a = m_vreg_word(a, 1)})
		return
	}
	m_emit(s.mir, M_Instr{op = .Not, type = types.U64, dst = m_vreg_word(v, 0), a = m_vreg_word(a, 0)})
	m_emit(s.mir, M_Instr{op = .Not, type = types.U64, dst = m_vreg_word(v, 1), a = m_vreg_word(a, 1)})
	m_emit(s.mir, M_Instr{op = .Add, type = types.U64, dst = m_vreg_word(v, 0), a = m_vreg_word(v, 0), b = m_imm(1)})
	m_emit(s.mir, M_Instr{op = .Adc, type = types.U64, dst = m_vreg_word(v, 1), a = m_vreg_word(v, 1), b = m_imm(0)})
}

// sel_pair_mul multiplies two 2-word integer values (the low 128 bits are the
// same for signed and unsigned): hi = high(a_lo*b_lo) + a_lo*b_hi + a_hi*b_lo.
// A float pair is complex multiplication, which is not lowered.
@(private)
sel_pair_mul :: proc(s: ^Sel, inst: ^ir.Inst) {
	if ir.value_class(s.tt, inst.type) == .Pair_Float {
		sel_fail(s, "complex multiply")
		return
	}
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	lo := m_new_vreg(s.mir, .Int, types.U64)
	hi := m_new_vreg(s.mir, .Int, types.U64)
	t1 := m_new_vreg(s.mir, .Int, types.U64)
	t2 := m_new_vreg(s.mir, .Int, types.U64)
	m_emit(s.mir, M_Instr{op = .IMul, type = types.U64, dst = m_vreg(lo), a = m_vreg_word(a, 0), b = m_vreg_word(b, 0)})
	m_emit(s.mir, M_Instr{op = .MulHi, type = types.U64, dst = m_vreg(hi), a = m_vreg_word(a, 0), b = m_vreg_word(b, 0)})
	m_emit(s.mir, M_Instr{op = .IMul, type = types.U64, dst = m_vreg(t1), a = m_vreg_word(a, 0), b = m_vreg_word(b, 1)})
	m_emit(s.mir, M_Instr{op = .Add, type = types.U64, dst = m_vreg(hi), a = m_vreg(hi), b = m_vreg(t1)})
	m_emit(s.mir, M_Instr{op = .IMul, type = types.U64, dst = m_vreg(t2), a = m_vreg_word(a, 1), b = m_vreg_word(b, 0)})
	m_emit(s.mir, M_Instr{op = .Add, type = types.U64, dst = m_vreg(hi), a = m_vreg(hi), b = m_vreg(t2)})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = m_vreg_word(v, 0), a = m_vreg(lo)})
	m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = m_vreg_word(v, 1), a = m_vreg(hi)})
}

// sel_pair_andnot applies a &~ b word by word (bit-set difference).
@(private)
sel_pair_andnot :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	for w in 0 ..< 2 {
		t := m_new_vreg(s.mir, .Int, types.INT)
		m_emit(s.mir, M_Instr{op = .Not, type = types.INT, dst = m_vreg(t), a = m_vreg_word(b, w)})
		m_emit(s.mir, M_Instr{op = .And, type = types.INT, dst = m_vreg_word(v, w), a = m_vreg_word(a, w), b = m_vreg(t)})
	}
}

// sel_pair_byte_swap reverses the bytes of a 2-word value: each word byte
// swapped and the words exchanged (the direct emitter's 16-byte Byte_Swap).
@(private)
sel_pair_byte_swap :: proc(s: ^Sel, inst: ^ir.Inst) {
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	if s.failed {
		return
	}
	m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = m_vreg_word(v, 0), a = m_vreg_word(a, 1)})
	m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = m_vreg_word(v, 1), a = m_vreg_word(a, 0)})
}

// sel_bitset_word_bin applies a bitwise operation to a one-word bit set:
// union/intersection are or/and on the storage word, difference is and-not.
// The arithmetic-type check is bypassed because it rejects bit sets (their
// ordered comparisons are lowered earlier, as set tests).
@(private)
sel_bitset_word_bin :: proc(s: ^Sel, inst: ^ir.Inst, op: M_Op) {
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	if op == .Sub {
		nb := m_new_vreg(s.mir, .Int, inst.type)
		m_emit(s.mir, M_Instr{op = .Not, type = inst.type, dst = m_vreg(nb), a = m_vreg(b)})
		m_emit(s.mir, M_Instr{op = .And, type = inst.type, dst = m_vreg(v), a = m_vreg(a), b = m_vreg(nb)})
		return
	}
	m_emit(s.mir, M_Instr{op = op, type = inst.type, dst = m_vreg(v), a = m_vreg(a), b = m_vreg(b)})
}

// sel_pair_bitset_icmp compares 2-word bit sets as sets, not as numbers:
// `<=`/`<` are subset (a &~ b == {}), `>=`/`>` are superset (b &~ a == {}),
// and the strict forms also require a != b. The IR lowers bit-set ordering to
// the unsigned predicates, but the signed spellings are accepted too.
@(private)
sel_pair_bitset_icmp :: proc(s: ^Sel, inst: ^ir.Inst, pred: ir.Cmp_Pred) {
	args := ir.inst_args(s.fn, inst)
	v := sel_vreg(s, inst.result)
	a := sel_vreg(s, args[0])
	b := sel_vreg(s, args[1])
	if s.failed {
		return
	}
	subset := pred == .Lt || pred == .Le || pred == .Ult || pred == .Ule
	strict := pred == .Lt || pred == .Gt || pred == .Ult || pred == .Ugt
	lhs, rhs := a, b
	if !subset {
		lhs, rhs = b, a
	}
	// (lhs &~ rhs) == {} over both words.
	d: [2]VReg
	for w in 0 ..< 2 {
		n := m_new_vreg(s.mir, .Int, types.INT)
		m_emit(s.mir, M_Instr{op = .Not, type = types.INT, dst = m_vreg(n), a = m_vreg_word(rhs, w)})
		d[w] = m_new_vreg(s.mir, .Int, types.INT)
		m_emit(s.mir, M_Instr{op = .And, type = types.INT, dst = m_vreg(d[w]), a = m_vreg_word(lhs, w), b = m_vreg(n)})
	}
	dz := m_new_vreg(s.mir, .Int, types.INT)
	m_emit(s.mir, M_Instr{op = .Or, type = types.INT, dst = m_vreg(dz), a = m_vreg(d[0]), b = m_vreg(d[1])})
	sub := m_new_vreg(s.mir, .Int, types.BOOL)
	m_emit(s.mir, M_Instr{op = .Cmp, type = types.INT, a = m_vreg(dz), b = m_imm(0)})
	m_emit(s.mir, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(sub), op2 = u8(ir.Cmp_Pred.Eq)})
	if !strict {
		m_emit(s.mir, M_Instr{op = .Mov, type = types.BOOL, dst = m_vreg(v), a = m_vreg(sub)})
		return
	}
	// Strict forms: also a != b.
	diff: [2]VReg
	for w in 0 ..< 2 {
		diff[w] = m_new_vreg(s.mir, .Int, types.INT)
		m_emit(s.mir, M_Instr{op = .Xor, type = types.INT, dst = m_vreg(diff[w]), a = m_vreg_word(a, w), b = m_vreg_word(b, w)})
	}
	xz := m_new_vreg(s.mir, .Int, types.INT)
	m_emit(s.mir, M_Instr{op = .Or, type = types.INT, dst = m_vreg(xz), a = m_vreg(diff[0]), b = m_vreg(diff[1])})
	neq := m_new_vreg(s.mir, .Int, types.BOOL)
	m_emit(s.mir, M_Instr{op = .Cmp, type = types.INT, a = m_vreg(xz), b = m_imm(0)})
	m_emit(s.mir, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(neq), op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(s.mir, M_Instr{op = .And, type = types.BOOL, dst = m_vreg(v), a = m_vreg(sub), b = m_vreg(neq)})
}

// sel_bitset_range_mask masks a two-word bit set's high word to the set's
// element range (the direct emitter's emit_mask_bits): with more than one
// storage word the low word is untouched, and a set whose elements all fit
// the low word keeps a zero high word.
@(private)
sel_bitset_range_mask :: proc(s: ^Sel, v: VReg, ty: types.ID) {
	nbits := types.info_of(s.tt, strip_distinct_mat(s.tt, ty)).array_len
	if nbits <= 64 {
		m_emit(s.mir, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg_word(v, 1), imm = 0})
	} else if nbits < 128 {
		mask := (u64(1) << uint(nbits - 64)) - 1
		m_emit(s.mir, M_Instr{op = .And, type = types.INT, dst = m_vreg_word(v, 1), a = m_vreg_word(v, 1), b = m_imm(i64(mask))})
	}
}

// sel_bitset_word_chunk_swap writes dst = src with the bytes swapped within
// each es-byte chunk of the word (es 2, 4 or 8): the per-element BE swap of
// one word of a bit set's memory image to or from host order. The swap is an
// involution, so loads and stores share it.
@(private)
sel_bitset_word_chunk_swap :: proc(s: ^Sel, dst: M_Operand, src: M_Operand, es: int) {
	if es == 8 {
		m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = dst, a = src})
		return
	}
	// Swap adjacent bytes within each 16-bit lane.
	a := m_new_vreg(s.mir, .Int, types.U64)
	b := m_new_vreg(s.mir, .Int, types.U64)
	x := m_new_vreg(s.mir, .Int, types.U64)
	m_emit(s.mir, M_Instr{op = .Shr, type = types.U64, dst = m_vreg(a), a = src, b = m_imm(8)})
	m_emit(s.mir, M_Instr{op = .And, type = types.U64, dst = m_vreg(a), a = m_vreg(a), b = m_imm(i64(0x00FF_00FF_00FF_00FF))})
	m_emit(s.mir, M_Instr{op = .Shl, type = types.U64, dst = m_vreg(b), a = src, b = m_imm(8)})
	m_emit(s.mir, M_Instr{op = .And, type = types.U64, dst = m_vreg(b), a = m_vreg(b), b = m_imm(transmute(i64)u64(0xFF00_FF00_FF00_FF00))})
	m_emit(s.mir, M_Instr{op = .Or, type = types.U64, dst = m_vreg(x), a = m_vreg(a), b = m_vreg(b)})
	if es == 2 {
		m_emit(s.mir, M_Instr{op = .Mov, type = types.U64, dst = dst, a = m_vreg(x)})
		return
	}
	// Swap the 16-bit halves within each 32-bit lane (es == 4).
	c := m_new_vreg(s.mir, .Int, types.U64)
	d := m_new_vreg(s.mir, .Int, types.U64)
	m_emit(s.mir, M_Instr{op = .Shr, type = types.U64, dst = m_vreg(c), a = m_vreg(x), b = m_imm(16)})
	m_emit(s.mir, M_Instr{op = .And, type = types.U64, dst = m_vreg(c), a = m_vreg(c), b = m_imm(i64(0x0000_FFFF_0000_FFFF))})
	m_emit(s.mir, M_Instr{op = .Shl, type = types.U64, dst = m_vreg(d), a = m_vreg(x), b = m_imm(16)})
	m_emit(s.mir, M_Instr{op = .And, type = types.U64, dst = m_vreg(d), a = m_vreg(d), b = m_imm(transmute(i64)u64(0xFFFF_0000_FFFF_0000))})
	m_emit(s.mir, M_Instr{op = .Or, type = types.U64, dst = dst, a = m_vreg(c), b = m_vreg(d)})
}

// sel_pair_load_bitset loads a 9..15-byte bit set: the low word, then the
// exact tail bytes zero-extended into the high word (the direct emitter's
// emit_load_bitset_tail). Loading a whole second word would read past the
// object and leave stale bits in the pair; the range mask then clears bits no
// element names.
@(private)
sel_pair_load_bitset :: proc(s: ^Sel, dst: VReg, addr: VReg, addr_type: types.ID, ty: types.ID) {
	size := types.size_of(s.tt, ty)
	base := m_new_vreg(s.mir, .Int, addr_type)
	m_emit(s.mir, M_Instr{op = .Mov, type = addr_type, dst = m_vreg(base), a = m_vreg(addr)})
	m_emit(s.mir, M_Instr{op = .Load, type = types.INT, dst = m_vreg_word(dst, 0), a = m_vreg(base)})
	hi := m_vreg_word(dst, 1)
	remaining := size - 8
	off := 8
	shift: u8
	if remaining >= 4 {
		a := m_new_vreg(s.mir, .Int, addr_type)
		m_emit(s.mir, M_Instr{op = .Lea, type = addr_type, dst = m_vreg(a), a = m_vreg(base), imm = i64(off)})
		m_emit(s.mir, M_Instr{op = .Load, type = types.U32, dst = hi, a = m_vreg(a)})
		remaining -= 4
		off += 4
		shift = 32
	} else if remaining >= 2 {
		a := m_new_vreg(s.mir, .Int, addr_type)
		m_emit(s.mir, M_Instr{op = .Lea, type = addr_type, dst = m_vreg(a), a = m_vreg(base), imm = i64(off)})
		m_emit(s.mir, M_Instr{op = .Load, type = types.U16, dst = hi, a = m_vreg(a)})
		remaining -= 2
		off += 2
		shift = 16
	} else {
		a := m_new_vreg(s.mir, .Int, addr_type)
		m_emit(s.mir, M_Instr{op = .Lea, type = addr_type, dst = m_vreg(a), a = m_vreg(base), imm = i64(off)})
		m_emit(s.mir, M_Instr{op = .Load, type = types.U8, dst = hi, a = m_vreg(a)})
		remaining -= 1
		off += 1
		shift = 0
	}
	if remaining >= 2 {
		a := m_new_vreg(s.mir, .Int, addr_type)
		m_emit(s.mir, M_Instr{op = .Lea, type = addr_type, dst = m_vreg(a), a = m_vreg(base), imm = i64(off)})
		t := m_new_vreg(s.mir, .Int, types.INT)
		m_emit(s.mir, M_Instr{op = .Load, type = types.U16, dst = m_vreg(t), a = m_vreg(a)})
		m_emit(s.mir, M_Instr{op = .Shl, type = types.INT, dst = m_vreg(t), a = m_vreg(t), b = m_imm(i64(shift))})
		m_emit(s.mir, M_Instr{op = .Or, type = types.INT, dst = hi, a = hi, b = m_vreg(t)})
		remaining -= 2
		off += 2
		shift += 16
	}
	if remaining >= 1 {
		a := m_new_vreg(s.mir, .Int, addr_type)
		m_emit(s.mir, M_Instr{op = .Lea, type = addr_type, dst = m_vreg(a), a = m_vreg(base), imm = i64(off)})
		t := m_new_vreg(s.mir, .Int, types.INT)
		m_emit(s.mir, M_Instr{op = .Load, type = types.U8, dst = m_vreg(t), a = m_vreg(a)})
		if shift > 0 {
			m_emit(s.mir, M_Instr{op = .Shl, type = types.INT, dst = m_vreg(t), a = m_vreg(t), b = m_imm(i64(shift))})
		}
		m_emit(s.mir, M_Instr{op = .Or, type = types.INT, dst = hi, a = hi, b = m_vreg(t)})
	}
	// No range mask here: sel_pair_load applies it after any BE chunk swap,
	// since the mask is in logical bit positions.
}

// sel_pair_store_bitset stores a 9..15-byte bit set: the low word, then only
// the exact tail bytes of the high word - a whole second word would overwrite
// memory past the object.
@(private)
sel_pair_store_bitset :: proc(s: ^Sel, addr: VReg, val: VReg, addr_type: types.ID, ty: types.ID) {
	size := types.size_of(s.tt, ty)
	base := m_new_vreg(s.mir, .Int, addr_type)
	m_emit(s.mir, M_Instr{op = .Mov, type = addr_type, dst = m_vreg(base), a = m_vreg(addr)})
	m_emit(s.mir, M_Instr{op = .Store, type = types.INT, a = m_vreg(base), b = m_vreg_word(val, 0)})
	hi := m_new_vreg(s.mir, .Int, types.INT)
	m_emit(s.mir, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(hi), a = m_vreg_word(val, 1)})
	remaining := size - 8
	off := 8
	for remaining > 0 {
		a := m_new_vreg(s.mir, .Int, addr_type)
		m_emit(s.mir, M_Instr{op = .Lea, type = addr_type, dst = m_vreg(a), a = m_vreg(base), imm = i64(off)})
		if remaining >= 4 {
			m_emit(s.mir, M_Instr{op = .Store, type = types.U32, a = m_vreg(a), b = m_vreg(hi)})
			m_emit(s.mir, M_Instr{op = .Shr, type = types.INT, dst = m_vreg(hi), a = m_vreg(hi), b = m_imm(32)})
			remaining -= 4
			off += 4
		} else if remaining >= 2 {
			m_emit(s.mir, M_Instr{op = .Store, type = types.U16, a = m_vreg(a), b = m_vreg(hi)})
			m_emit(s.mir, M_Instr{op = .Shr, type = types.INT, dst = m_vreg(hi), a = m_vreg(hi), b = m_imm(16)})
			remaining -= 2
			off += 2
		} else {
			m_emit(s.mir, M_Instr{op = .Store, type = types.U8, a = m_vreg(a), b = m_vreg(hi)})
			remaining -= 1
			off += 1
		}
	}
}

@(private)
sel_pair_load :: proc(s: ^Sel, dst: VReg, addr: VReg, addr_type: types.ID, val_type: types.ID) {
	if bitset_is_pair(s.tt, val_type) && types.size_of(s.tt, val_type) < 16 {
		sel_pair_load_bitset(s, dst, addr, addr_type, val_type)
		if es := bitset_be_elem_size(s.tt, val_type); es > 1 {
			// Array-backed BE set: swap each word's bytes within its
			// backing elements (8 is a multiple of every es < 16 here,
			// and the zero-extended tail chunks stay aligned).
			sel_bitset_word_chunk_swap(s, m_vreg_word(dst, 0), m_vreg_word(dst, 0), es)
			sel_bitset_word_chunk_swap(s, m_vreg_word(dst, 1), m_vreg_word(dst, 1), es)
		}
		sel_bitset_range_mask(s, dst, val_type)
		return
	}
	// Two address temporaries: the first word's destination may reuse the
	// address register (their intervals do not overlap), so the second word
	// must read an address that is still live.
	lo := m_new_vreg(s.mir, .Int, addr_type)
	hi := m_new_vreg(s.mir, .Int, addr_type)
	wt := types.INT
	if s.mir.vregs[int(dst)].class == .Pair_Float {
		wt = types.F64
	}
	m_emit(s.mir, M_Instr{op = .Mov, type = addr_type, dst = m_vreg(lo), a = m_vreg(addr)})
	m_emit(s.mir, M_Instr{op = .Lea, type = addr_type, dst = m_vreg(hi), a = m_vreg(lo), imm = 8})
	if wt == types.INT && (effective_endian(s.tt, val_type) == 2 || bitset_be_elem_size(s.tt, val_type) >= 16) {
		// Big-endian pair (u128be/i128be, 16-byte BE bit set): the high
		// word's bytes come first, each word byte-swapped - the direct
		// emitter's 16-byte endian swap. The word stores below are plain
		// host-order INT stores, so the swap happens here.
		w0 := m_new_vreg(s.mir, .Int, types.U64)
		w1 := m_new_vreg(s.mir, .Int, types.U64)
		m_emit(s.mir, M_Instr{op = .Load, type = wt, dst = m_vreg(w0), a = m_vreg(lo)})
		m_emit(s.mir, M_Instr{op = .Load, type = wt, dst = m_vreg(w1), a = m_vreg(hi)})
		m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = m_vreg_word(dst, 0), a = m_vreg(w1)})
		m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = m_vreg_word(dst, 1), a = m_vreg(w0)})
		return
	}
	m_emit(s.mir, M_Instr{op = .Load, type = wt, dst = m_vreg_word(dst, 0), a = m_vreg(lo)})
	m_emit(s.mir, M_Instr{op = .Load, type = wt, dst = m_vreg_word(dst, 1), a = m_vreg(hi)})
	if es := bitset_be_elem_size(s.tt, val_type); es > 1 && wt == types.INT {
		// Array-backed BE pair ([2]u64be, [4]u32be, ...): swap within
		// each backing element, words stay in place.
		sel_bitset_word_chunk_swap(s, m_vreg_word(dst, 0), m_vreg_word(dst, 0), es)
		sel_bitset_word_chunk_swap(s, m_vreg_word(dst, 1), m_vreg_word(dst, 1), es)
	}
}

@(private)
sel_pair_store :: proc(s: ^Sel, addr: VReg, val: VReg, addr_type: types.ID, val_type: types.ID) {
	if bitset_is_pair(s.tt, val_type) && types.size_of(s.tt, val_type) < 16 {
		if es := bitset_be_elem_size(s.tt, val_type); es > 1 {
			// Swap to the memory image in a temp pair first; the tail
			// store then writes the exact BE tail bytes.
			tmp := m_new_vreg(s.mir, .Pair_Int, types.INT)
			sel_bitset_word_chunk_swap(s, m_vreg_word(tmp, 0), m_vreg_word(val, 0), es)
			sel_bitset_word_chunk_swap(s, m_vreg_word(tmp, 1), m_vreg_word(val, 1), es)
			sel_pair_store_bitset(s, addr, tmp, addr_type, val_type)
			return
		}
		sel_pair_store_bitset(s, addr, val, addr_type, val_type)
		return
	}
	lo := m_new_vreg(s.mir, .Int, addr_type)
	hi := m_new_vreg(s.mir, .Int, addr_type)
	wt := types.INT
	if s.mir.vregs[int(val)].class == .Pair_Float {
		wt = types.F64
	}
	m_emit(s.mir, M_Instr{op = .Mov, type = addr_type, dst = m_vreg(lo), a = m_vreg(addr)})
	m_emit(s.mir, M_Instr{op = .Lea, type = addr_type, dst = m_vreg(hi), a = m_vreg(lo), imm = 8})
	if wt == types.INT && (effective_endian(s.tt, val_type) == 2 || bitset_be_elem_size(s.tt, val_type) >= 16) {
		// Big-endian pair (u128be/i128be, 16-byte BE bit set): store the
		// byte-swapped high word first, then the byte-swapped low word
		// (the direct emitter's 16-byte endian swap). The word stores
		// are plain host-order INT stores, so swap here.
		w0 := m_new_vreg(s.mir, .Int, types.U64)
		w1 := m_new_vreg(s.mir, .Int, types.U64)
		m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = m_vreg(w0), a = m_vreg_word(val, 1)})
		m_emit(s.mir, M_Instr{op = .Bswap, type = types.U64, dst = m_vreg(w1), a = m_vreg_word(val, 0)})
		m_emit(s.mir, M_Instr{op = .Store, type = wt, a = m_vreg(lo), b = m_vreg(w0)})
		m_emit(s.mir, M_Instr{op = .Store, type = wt, a = m_vreg(hi), b = m_vreg(w1)})
		return
	}
	if es := bitset_be_elem_size(s.tt, val_type); es > 1 && wt == types.INT {
		// Array-backed BE pair: swap within each backing element.
		w0 := m_new_vreg(s.mir, .Int, types.U64)
		w1 := m_new_vreg(s.mir, .Int, types.U64)
		sel_bitset_word_chunk_swap(s, m_vreg(w0), m_vreg_word(val, 0), es)
		sel_bitset_word_chunk_swap(s, m_vreg(w1), m_vreg_word(val, 1), es)
		m_emit(s.mir, M_Instr{op = .Store, type = wt, a = m_vreg(lo), b = m_vreg(w0)})
		m_emit(s.mir, M_Instr{op = .Store, type = wt, a = m_vreg(hi), b = m_vreg(w1)})
		return
	}
	m_emit(s.mir, M_Instr{op = .Store, type = wt, a = m_vreg(lo), b = m_vreg_word(val, 0)})
	m_emit(s.mir, M_Instr{op = .Store, type = wt, a = m_vreg(hi), b = m_vreg_word(val, 1)})
}
