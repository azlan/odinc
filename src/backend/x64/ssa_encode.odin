package x64

import ir "../../ir"
import types "../../types"
import checked "../../checked"
import elf "../../object/elf"
import "core:fmt"
import "core:os"

// M8.2: encode MIR to machine code with the existing encoder primitives.
//
// With all-spilled allocation no value is live in a register across MIR
// instructions, so every instruction may use the whole caller-saved register
// file as scratch. The encoding of one MIR instruction is a short fixed
// sequence: load sources into scratch registers, apply the operation, store the
// destination back to its frame slot.
//
// Labels are resolved at the end of the function with relative displacements
// patched into the emitted bytes. Calls and procedure/global addresses become
// the same fixups and relocations the direct emitter uses, so the linker stage
// is shared.

@(private)
M_Encoder :: struct {
	m:      ^Module_Builder,
	fn:     ^M_Function,
	slots:  []i32,
	labels: [dynamic]int, // -1 when unbound
	fixups: [dynamic]Jump_Fixup,
	tt:     ^types.Table,
	tmp_pb: Proc_Builder, // for helper sequences that take a Proc_Builder
	folds:  int,          // reloads folded into memory operands
	// Displacement of the saved original rbp from the (rounded) frame pointer,
	// or 0 when the frame is not over-aligned. Stack_Addr walks from the
	// original rbp, like the direct emitter.
	rbp_save_disp: i32,
	// Byte ranges emitted by shared helper sequences that patch their own
	// internal branches immediately (helper_patch_labels): a branch inside
	// one is never re-encoded, so its self-patched displacements stay valid
	// when the code around the range is compacted.
	opaque: [dynamic]Code_Range,
}

@(private)
Code_Range :: struct {
	lo, hi: int,
}

@(private)
enc_mark_opaque :: proc(s: ^M_Encoder, lo: int) {
	append(&s.opaque, Code_Range{lo = lo, hi = len(s.m.e.code)})
}

@(private)
enc_in_opaque :: proc(s: ^M_Encoder, pos: int) -> bool {
	for r in s.opaque {
		if pos >= r.lo && pos < r.hi {
			return true
		}
	}
	return false
}

// --- Labels ---

@(private)
enc_new_label :: proc(s: ^M_Encoder) -> u32 {
	append(&s.labels, -1)
	return u32(len(s.labels) - 1)
}

@(private)
enc_bind :: proc(s: ^M_Encoder, id: u32) {
	for len(s.labels) <= int(id) {
		append(&s.labels, -1)
	}
	assert(s.labels[int(id)] == -1, "MIR label bound twice")
	s.labels[int(id)] = len(s.m.e.code)
}

@(private)
enc_jmp :: proc(s: ^M_Encoder, id: u32) {
	off := jmp_rel32(&s.m.e)
	append(&s.fixups, Jump_Fixup{disp_offset = off, label = int(id), kind = .Jmp})
}

@(private)
enc_jcc :: proc(s: ^M_Encoder, cond: Condition, id: u32) {
	off := jcc_rel32(&s.m.e, cond)
	append(&s.fixups, Jump_Fixup{disp_offset = off, label = int(id), kind = .Jcc, cond = cond})
}

// SSA_Emit_Lens snapshots the position-bearing lists at the start of a
// procedure's encoding, so relaxation can re-base exactly the entries it
// recorded (entries of earlier procedures are untouched).
@(private)
SSA_Emit_Lens :: struct {
	relocations:         int,
	hasher_value_fixups: int,
	proc_value_fixups:   int,
	call_fixups:         int,
	helper_call_fixups:  int,
	deep_eq_pending:     int,
	memcmp_fixups:       int,
	bounds_fixups:       int,
}

@(private)
enc_capture_lens :: proc(m: ^Module_Builder) -> SSA_Emit_Lens {
	return SSA_Emit_Lens{
		relocations = len(m.relocations),
		hasher_value_fixups = len(m.hasher_value_fixups),
		proc_value_fixups = len(m.proc_value_fixups),
		call_fixups = len(m.call_fixups),
		helper_call_fixups = len(m.helper_call_fixups),
		deep_eq_pending = len(m.deep_eq_pending),
		memcmp_fixups = len(m.memcmp_fixups),
		bounds_fixups = len(m.bounds_fixups),
	}
}

// enc_relax_and_patch is the SSA encoder's counterpart of the direct
// emitter's relax_and_patch_jumps (M8.193): once the procedure body is
// complete every MIR label is bound, so a branch whose displacement fits in 8
// bits is re-encoded in its rel8 form, the procedure text is compacted, and
// every position recorded while encoding it is re-based.
@(private)
enc_relax_and_patch :: proc(s: ^M_Encoder, proc_start: int, lens: SSA_Emit_Lens) {
	m := s.m
	proc_end := len(m.e.code)
	if len(s.fixups) == 0 {
		return
	}
	shapes := make([]Jump_Relax, len(s.fixups), context.temp_allocator)
	for fix, i in s.fixups {
		assert(fix.label >= 0 && fix.label < len(s.labels), "MIR jump to unknown label")
		label := s.labels[fix.label]
		assert(label >= 0, "unbound MIR label")
		is_jmp := fix.kind == .Jmp
		shapes[i] = Jump_Relax{
			start = fix.disp_offset - (1 if is_jmp else 2),
			old_len = 5 if is_jmp else 6,
			target = label,
			kind = fix.kind,
			cond = fix.cond,
		}
	}

	// Fixpoint over the short/long decision (monotone: shortening a branch
	// never increases another branch's distance to its target).
	cuts := make([dynamic]int, context.temp_allocator)
	removed := make([dynamic]int, context.temp_allocator)
	changed := true
	for changed {
		changed = false
		probe := pos_map_build(shapes, &cuts, &removed)
		for &sh in shapes {
			if sh.short || enc_in_opaque(s, sh.start) {
				continue
			}
			disp := pos_map_pos(probe, sh.target) - (pos_map_pos(probe, sh.start) + 2)
			if sh.target > sh.start {
				disp -= sh.old_len - 2
			}
			if disp >= -128 && disp <= 127 {
				sh.short = true
				changed = true
			}
		}
	}
	pm := pos_map_build(shapes, &cuts, &removed)

	if len(pm.cuts) > 0 {
		// Compact: copy unchanged stretches, write shortened branches.
		span := proc_end - proc_start
		new_span := span - pm.removed[len(pm.removed) - 1]
		src := m.e.code[proc_start:proc_end]
		buf := make([]u8, new_span, context.temp_allocator)
		si, di := 0, 0
		for sh in shapes {
			if !sh.short {
				continue
			}
			n := sh.start - proc_start - si
			copy(buf[di:di + n], src[si:si + n])
			si += n
			di += n
			buf[di] = 0xEB if sh.kind == .Jmp else 0x70 + u8(sh.cond)
			disp := pos_map_pos(pm, sh.target) - (pos_map_pos(pm, sh.start) + 2)
			buf[di + 1] = u8(disp & 0xFF)
			di += 2
			si += sh.old_len
		}
		copy(buf[di:], src[si:])
		peep_resize(&m.e, proc_start)
		append(&m.e.code, ..buf)
	}

	// Patch every branch; the decision is final, so assert the fixpoint.
	for sh in shapes {
		ns := pos_map_pos(pm, sh.start)
		nt := pos_map_pos(pm, sh.target)
		disp := nt - (ns + 2)
		if !sh.short && sh.target > sh.start {
			disp -= sh.old_len - 2
		}
		if (disp >= -128 && disp <= 127) != sh.short {
			panic("ssa relax: not a fixpoint")
		}
		disp = nt - (ns + (2 if sh.short else sh.old_len))
		if sh.short {
			m.e.code[ns + 1] = u8(disp & 0xFF)
		} else {
			patch_u32(&m.e, ns + (1 if sh.kind == .Jmp else 2), u32(i32(disp)))
		}
	}

	if m.dbg_jumps {
		for sh in shapes {
			if sh.kind == .Jmp {
				m.dbg_jmp_count += 1
				if sh.short { m.dbg_jmp_short += 1 }
			} else {
				m.dbg_jcc_count += 1
				if sh.short { m.dbg_jcc_short += 1 }
			}
		}
		if len(pm.removed) > 0 {
			m.dbg_jump_saved += pm.removed[len(pm.removed) - 1]
		}
	}

	if len(pm.cuts) == 0 {
		return
	}
	// Re-base every position recorded while this procedure was encoded.
	for &rel in m.relocations[lens.relocations:] {
		rel.offset = u64(pos_map_pos(pm, int(rel.offset)))
	}
	for &fix in m.hasher_value_fixups[lens.hasher_value_fixups:] {
		fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
	}
	for &fix in m.proc_value_fixups[lens.proc_value_fixups:] {
		fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
	}
	for &fix in m.call_fixups[lens.call_fixups:] {
		fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
	}
	for &fix in m.helper_call_fixups[lens.helper_call_fixups:] {
		fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
	}
	for &fix in m.deep_eq_pending[lens.deep_eq_pending:] {
		fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
	}
	for &fix in m.memcmp_fixups[lens.memcmp_fixups:] {
		fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
	}
	for &fix in m.bounds_fixups[lens.bounds_fixups:] {
		fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
	}
	rebase_text_map(&m.hasher_offsets, pm)
	rebase_text_map(&m.equal_offsets, pm)
	rebase_text_map(&m.map_info_offsets, pm)
	rebase_text_map(&m.map_cell_offsets, pm)
	rebase_text_map(&m.memcmp_offsets, pm)
	rebase_text_scalar(&m.hash_bytes_off, pm)
	rebase_text_scalar(&m.eq_bytes_off, pm)
	rebase_text_scalar(&m.hash_cstr_off, pm)
	rebase_text_scalar(&m.eq_cstr_off, pm)
	rebase_text_scalar(&m.hash_cstr16_off, pm)
	rebase_text_scalar(&m.eq_cstr16_off, pm)
	rebase_text_scalar(&m.tls_addr_off, pm)
}

// enc_cpuid_feature_filter clears the feature bits CPU_FEATURE_CLEARS lists
// from the cpuid results in eax/ebx/ecx/edx, with the queried leaf/subleaf in
// r8d/r9d preserved across it. The SSA encoder's version of the direct
// emitter's emit_cpuid_feature_filter: the skips are MIR labels resolved by
// enc_patch at the end of the function.
@(private)
enc_cpuid_feature_filter :: proc(s: ^M_Encoder) {
	e := &s.m.e
	for entry in CPU_FEATURE_CLEARS {
		next := enc_new_label(s)
		cmp_r32_imm32(e, .R8, entry.leaf)
		enc_jcc(s, .NE, next)
		if entry.has_subleaf {
			cmp_r32_imm32(e, .R9, entry.subleaf)
			enc_jcc(s, .NE, next)
		}
		and_r32_imm32(e, entry.reg, ~entry.mask)
		enc_bind(s, next)
	}
}

@(private)
cond_of_pred :: proc(pred: ir.Cmp_Pred) -> Condition {
	switch pred {
	case .Eq:  return .E
	case .Ne:  return .NE
	case .Lt:  return .L
	case .Le:  return .LE
	case .Gt:  return .G
	case .Ge:  return .GE
	case .Ult: return .B
	case .Ule: return .BE
	case .Ugt: return .A
	case .Uge: return .AE
	}
	return .E
}

// cond_of_fpred maps a comparison predicate to the flag condition after
// ucomis*, which sets CF/ZF/PF like an unsigned compare (the direct emitter
// uses the same B/BE/A/AE conditions for float comparisons).
@(private)
cond_of_fpred :: proc(pred: ir.Cmp_Pred) -> Condition {
	switch pred {
	case .Eq:  return .E
	case .Ne:  return .NE
	case .Lt:  return .B
	case .Le:  return .BE
	case .Gt:  return .A
	case .Ge:  return .AE
	case .Ult: return .B
	case .Ule: return .BE
	case .Ugt: return .A
	case .Uge: return .AE
	}
	return .E
}

// --- Operand moves ---

@(private)
enc_slot_disp :: proc(s: ^M_Encoder, v: u32, word: u8 = 0) -> i32 {
	assert(int(v) < len(s.slots), "MIR vreg has no slot")
	// Slots grow downwards; the second word of a 2-word value sits 8 bytes
	// above the first.
	return -(s.slots[int(v)] - i32(8 * word))
}

@(private)
mov_imm_gp :: proc(e: ^Emitter, reg: Reg, imm: u64) {
	if imm <= 0xffff_ffff {
		mov_r32_imm32(e, reg, u32(imm))
	} else {
		mov_r64_imm64(e, reg, imm)
	}
}

@(private)
enc_load_gp :: proc(s: ^M_Encoder, op: M_Operand, reg: Reg) {
	e := &s.m.e
	switch op.kind {
	case .VReg:
		mov_r64_m64(e, reg, .RBP, enc_slot_disp(s, op.id, op.word))
	case .GP:
		if Reg(op.id) != reg {
			mov_r64_r64(e, reg, Reg(op.id))
		}
	case .Frame:
		mov_r64_m64(e, reg, .RBP, -op.disp)
	case .Stack:
		mov_r64_m64(e, reg, .RSP, op.disp)
	case .Imm:
		mov_imm_gp(e, reg, u64(op.imm))
	case .XMM, .Frame_Addr, .None:
		panic("ssa: invalid GP operand")
	}
}

@(private)
enc_store_gp :: proc(s: ^M_Encoder, op: M_Operand, reg: Reg) {
	e := &s.m.e
	switch op.kind {
	case .VReg:
		mov_m64_r64(e, .RBP, enc_slot_disp(s, op.id, op.word), reg)
	case .GP:
		if Reg(op.id) != reg {
			mov_r64_r64(e, Reg(op.id), reg)
		}
	case .Frame:
		mov_m64_r64(e, .RBP, -op.disp, reg)
	case .Stack:
		mov_m64_r64(e, .RSP, op.disp, reg)
	case .Imm, .XMM, .Frame_Addr, .None:
		panic("ssa: invalid GP destination")
	}
}

// enc_addr resolves a memory-address operand to a base register and the
// total displacement: a folded frame address needs no register at all, an
// allocated register is used as is, and anything else is loaded into
// `scratch`. `disp` is the instruction's own displacement, added to the
// folded address when there is one.
@(private)
enc_addr :: proc(s: ^M_Encoder, op: M_Operand, scratch: Reg, disp: i32) -> (base: Reg, off: i32) {
	if op.kind == .Frame_Addr {
		return .RBP, -op.disp + disp
	}
	if op.kind == .GP {
		return Reg(u8(op.id)), disp
	}
	enc_load_gp(s, op, scratch)
	return scratch, disp
}

// enc_plain_int_mem reports whether a load/store of `t` is a plain integer or
// pointer word whose base and destination registers are free: not a vector,
// packed complex, float, bit_set or big-endian value (those keep the fixed
// RAX/XMM0 staging because their swap and mask helpers are register-fixed).
@(private)
enc_plain_int_mem :: proc(s: ^M_Encoder, t: types.ID) -> bool {
	if ir.value_class(s.tt, t) == .Vec128 {
		return false
	}
	if effective_endian(s.tt, t) == 2 {
		return false
	}
	#partial switch types.kind_of(s.tt, t) {
	case .Bit_Set, .Complex64, .F32, .F64:
		return false
	}
	return true
}

@(private)
enc_load_xmm :: proc(s: ^M_Encoder, op: M_Operand, xmm: Xmm, is_f32: bool) {
	e := &s.m.e
	switch op.kind {
	case .VReg:
		disp := enc_slot_disp(s, op.id, op.word)
		if is_f32 {
			movss_xmm_m32(e, xmm, .RBP, disp)
		} else {
			movsd_xmm_m64(e, xmm, .RBP, disp)
		}
	case .XMM:
		if Xmm(op.id) != xmm {
			// Stage through RAX, preserving it: parallel-move groups can
			// read a live RAX source in a neighbouring move.
			push_r64(e, .RAX)
			movq_r64_xmm(e, .RAX, Xmm(op.id))
			movq_xmm_r64(e, xmm, .RAX)
			pop_r64(e, .RAX)
		}
	case .Frame:
		if is_f32 {
			movss_xmm_m32(e, xmm, .RBP, -op.disp)
		} else {
			movsd_xmm_m64(e, xmm, .RBP, -op.disp)
		}
	case .Stack:
		if is_f32 {
			movss_xmm_m32(e, xmm, .RSP, op.disp)
		} else {
			movsd_xmm_m64(e, xmm, .RSP, op.disp)
		}
	case .Imm:
		mov_imm_gp(e, .RAX, u64(op.imm))
		movq_xmm_r64(e, xmm, .RAX)
	case .GP, .Frame_Addr, .None:
		panic("ssa: invalid XMM operand")
	}
}

@(private)
enc_store_xmm :: proc(s: ^M_Encoder, op: M_Operand, xmm: Xmm, is_f32: bool) {
	e := &s.m.e
	switch op.kind {
	case .VReg:
		disp := enc_slot_disp(s, op.id, op.word)
		if is_f32 {
			movss_m32_xmm(e, .RBP, disp, xmm)
		} else {
			movsd_m64_xmm(e, .RBP, disp, xmm)
		}
	case .XMM:
		if Xmm(op.id) != xmm {
			push_r64(e, .RAX)
			movq_r64_xmm(e, .RAX, xmm)
			movq_xmm_r64(e, Xmm(op.id), .RAX)
			pop_r64(e, .RAX)
		}
	case .Frame:
		if is_f32 {
			movss_m32_xmm(e, .RBP, -op.disp, xmm)
		} else {
			movsd_m64_xmm(e, .RBP, -op.disp, xmm)
		}
	case .Stack:
		if is_f32 {
			movss_m32_xmm(e, .RSP, op.disp, xmm)
		} else {
			movsd_m64_xmm(e, .RSP, op.disp, xmm)
		}
	case .GP, .Imm, .Frame_Addr, .None:
		panic("ssa: invalid XMM destination")
	}
}

// --- 16-byte SIMD (Vec128) moves ------------------------------------------
//
// A Vec128 value is one whole XMM register: every move to or from memory is
// one 16-byte movups (unaligned is always allowed and the spill slots are only
// 8-byte aligned). Narrow scalar helpers (movsd/movss) must never be used for
// it: they would move half the value.

@(private)
enc_load_vec :: proc(s: ^M_Encoder, op: M_Operand, xmm: Xmm) {
	e := &s.m.e
	switch op.kind {
	case .VReg:
		movups_xmm_m128(e, xmm, .RBP, enc_slot_disp(s, op.id))
	case .XMM:
		if Xmm(op.id) != xmm {
			movups_xmm_xmm(e, xmm, Xmm(op.id))
		}
	case .Frame:
		movups_xmm_m128(e, xmm, .RBP, -op.disp)
	case .Stack:
		movups_xmm_m128(e, xmm, .RSP, op.disp)
	case .Imm, .GP, .Frame_Addr, .None:
		panic("ssa: invalid Vec128 source")
	}
}

@(private)
enc_store_vec :: proc(s: ^M_Encoder, op: M_Operand, xmm: Xmm) {
	e := &s.m.e
	switch op.kind {
	case .VReg:
		movups_m128_xmm(e, .RBP, enc_slot_disp(s, op.id), xmm)
	case .XMM:
		if Xmm(op.id) != xmm {
			movups_xmm_xmm(e, Xmm(op.id), xmm)
		}
	case .Frame:
		movups_m128_xmm(e, .RBP, -op.disp, xmm)
	case .Stack:
		movups_m128_xmm(e, .RSP, op.disp, xmm)
	case .Imm, .GP, .Frame_Addr, .None:
		panic("ssa: invalid Vec128 destination")
	}
}

// enc_vec_elem_size returns the lane size of a SIMD type (through distincts).
@(private)
enc_vec_elem_size :: proc(s: ^M_Encoder, t: types.ID) -> int {
	ty := t
	for types.is_distinct(s.tt, ty) {
		ty = types.elem_of(s.tt, ty)
	}
	return types.size_of(s.tt, types.elem_of(s.tt, ty))
}

// enc_vec_lane_kind returns the lane kind of a SIMD type (through distincts).
@(private)
enc_vec_lane_kind :: proc(s: ^M_Encoder, t: types.ID) -> types.Kind {
	ty := t
	for types.is_distinct(s.tt, ty) {
		ty = types.elem_of(s.tt, ty)
	}
	return types.kind_of(s.tt, types.elem_of(s.tt, ty))
}

// enc_vec_mov encodes a 16-byte move (the .Mov op with a Vec128 type).
@(private)
enc_vec_mov :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	if inst.dst.kind == .XMM {
		enc_load_vec(s, inst.a, Xmm(u8(inst.dst.id)))
	} else if inst.a.kind == .XMM {
		enc_store_vec(s, inst.dst, Xmm(u8(inst.a.id)))
	} else {
		// Memory to memory: stage the whole value through XMM0.
		enc_load_vec(s, inst.a, .XMM0)
		enc_store_vec(s, inst.dst, .XMM0)
	}
}

// enc_vec_alu encodes one packed element-wise vector operation: the second
// source is read into XMM1 (always a scratch register) and the first is
// accumulated in the destination when it is an XMM register, else in XMM0.
@(private)
enc_vec_alu :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	acc := Xmm.XMM0
	if inst.dst.kind == .XMM {
		acc = Xmm(u8(inst.dst.id))
	}
	// Load the second source first: it may live in the accumulator's register.
	// A scalar shift count is a GP word, loaded by the shift encoder itself.
	is_shift := inst.op == .Vec_Shl || inst.op == .Vec_Shr || inst.op == .Vec_Shr_A
	if !(is_shift && inst.op2 == 1) {
		enc_load_vec(s, inst.b, .XMM1)
	}
	enc_load_vec(s, inst.a, acc)
	esize := enc_vec_elem_size(s, inst.type)
	lane := enc_vec_lane_kind(s, inst.type)
	is_f32 := lane == .F32
	is_float := is_f32 || lane == .F64
	#partial switch inst.op {
	case .Vec_Add:
		if is_float {
			if is_f32 { addps_xmm_xmm(e, acc, .XMM1) } else { addpd_xmm_xmm(e, acc, .XMM1) }
		} else {
			switch esize {
			case 1: paddb_xmm_xmm(e, acc, .XMM1)
			case 2: paddw_xmm_xmm(e, acc, .XMM1)
			case 4: paddd_xmm_xmm(e, acc, .XMM1)
			case 8: paddq_xmm_xmm(e, acc, .XMM1)
			case:   panic("ssa: unsupported vector add width")
			}
		}
	case .Vec_Sub:
		if is_float {
			if is_f32 { subps_xmm_xmm(e, acc, .XMM1) } else { subpd_xmm_xmm(e, acc, .XMM1) }
		} else {
			switch esize {
			case 1: psubb_xmm_xmm(e, acc, .XMM1)
			case 2: psubw_xmm_xmm(e, acc, .XMM1)
			case 4: psubd_xmm_xmm(e, acc, .XMM1)
			case 8: psubq_xmm_xmm(e, acc, .XMM1)
			case:   panic("ssa: unsupported vector sub width")
			}
		}
	case .Vec_Mul:
		if is_f32 { mulps_xmm_xmm(e, acc, .XMM1) } else if lane == .F64 { mulpd_xmm_xmm(e, acc, .XMM1) } else { panic("ssa: integer vector multiply") }
	case .Vec_Div:
		if is_f32 { divps_xmm_xmm(e, acc, .XMM1) } else if lane == .F64 { divpd_xmm_xmm(e, acc, .XMM1) } else { panic("ssa: integer vector divide") }
	case .Vec_And: pand_xmm_xmm(e, acc, .XMM1)
	case .Vec_Or:  por_xmm_xmm(e, acc, .XMM1)
	case .Vec_Xor: pxor_xmm_xmm(e, acc, .XMM1)
	case .Vec_Pclmulqdq: pclmulqdq_xmm_xmm(e, acc, .XMM1, u8(inst.imm))
	case .Vec_Psadbw: psadbw_xmm_xmm(e, acc, .XMM1)
	case .Vec_Pmaddwd: pmaddwd_xmm_xmm(e, acc, .XMM1)
	case .Vec_Pmaddubsw: pmaddubsw_xmm_xmm(e, acc, .XMM1)
	case .Vec_Aesenc:      aesenc_xmm_xmm(e, acc, .XMM1)
	case .Vec_Aesenclast:  aesenclast_xmm_xmm(e, acc, .XMM1)
	case .Vec_Aesdec:      aesdec_xmm_xmm(e, acc, .XMM1)
	case .Vec_Aesdeclast:  aesdeclast_xmm_xmm(e, acc, .XMM1)
	case .Vec_Pshufb:      pshufb_xmm_xmm(e, acc, .XMM1)
	case .Vec_Sha1nexte:   sha1nexte_xmm_xmm(e, acc, .XMM1)
	case .Vec_Sha1msg1:    sha1msg1_xmm_xmm(e, acc, .XMM1)
	case .Vec_Sha1msg2:    sha1msg2_xmm_xmm(e, acc, .XMM1)
	case .Vec_Sha256msg1:  sha256msg1_xmm_xmm(e, acc, .XMM1)
	case .Vec_Sha256msg2:  sha256msg2_xmm_xmm(e, acc, .XMM1)
	case .Vec_Sha1rnds4:   sha1rnds4_xmm_xmm(e, acc, .XMM1, u8(inst.imm) & 0x3)
	case .Vec_Cvtsd2ss:    cvtsd2ss_xmm_xmm(e, acc, .XMM1)
	case .Vec_Shl, .Vec_Shr, .Vec_Shr_A:
		enc_vec_shift(s, inst, acc, esize)
		enc_store_vec(s, inst.dst, acc)
		return
	}
	enc_store_vec(s, inst.dst, acc)
}

// enc_vec_intr_unary encodes the unary 128-bit intrinsics (aesimc,
// aeskeygenassist): the operand accumulates in the destination register
// (or XMM0) and the instruction rewrites it in place, like the direct
// emitter's emit_aesimc/emit_aeskeygenassist.
@(private)
enc_vec_intr_unary :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	acc := Xmm.XMM0
	if inst.dst.kind == .XMM {
		acc = Xmm(u8(inst.dst.id))
	}
	enc_load_vec(s, inst.a, acc)
	#partial switch inst.op {
	case .Vec_Aesimc:          aesimc_xmm_xmm(e, acc, acc)
	case .Vec_Aeskeygenassist: aeskeygenassist_xmm_xmm(e, acc, acc, u8(inst.imm))
	}
	enc_store_vec(s, inst.dst, acc)
}

// enc_sha256rnds2 encodes SHA256RNDS2: the instruction reads its message
// operand implicitly from XMM0 (k, in `c`), takes a from XMM1 and b from
// XMM2, and leaves the result in XMM1 (the direct emitter's
// emit_sha256rnds2 shape).
@(private)
enc_sha256rnds2 :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	enc_load_vec(s, inst.c, .XMM0)
	enc_load_vec(s, inst.a, .XMM1)
	enc_load_vec(s, inst.b, .XMM2)
	sha256rnds2_xmm_xmm(e, .XMM1, .XMM2)
	enc_store_vec(s, inst.dst, .XMM1)
}

// enc_vec_shift encodes a lane shift of `acc` by the vector count in XMM1.
// For 4-byte lanes the packed form is used when every lane holds the same
// count and that count is < 32 (the direct emitter fast-path condition; the
// packed instruction takes its count from the low 64 bits of the operand).
// Otherwise the lanes are shifted one by one with the direct emitter scalar
// semantics: the lane is widened to 64 bits, shifted by the count modulo 64,
// then truncated back. The scratch area is the red zone below rsp: nothing
// between the writes and the read can call out, and no signal frame touches
// it.
@(private)
enc_vec_shift :: proc(s: ^M_Encoder, inst: ^M_Instr, acc: Xmm, esize: int) {
	e := &s.m.e
	scalar_count := inst.op2 == 1
	if scalar_count {
		// simd.shl(v, n): broadcast the scalar count into every lane so the
		// packed path and the scalar fallback both see a uniform vector.
		enc_load_gp(s, inst.b, .RAX)
		movd_xmm_r32(e, .XMM1, .RAX)
		pshufd_xmm_xmm_imm(e, .XMM1, .XMM1, 0)
	}
	use_packed := esize == 4
	done := enc_new_label(s)
	if use_packed {
		slow := enc_new_label(s)
		if scalar_count {
			cmp_r64_imm32(e, .RAX, 31)
		} else {
			// if (count != broadcast(count[0])) goto slow
			pshufd_xmm_xmm_imm(e, .XMM2, .XMM1, 0)
			pcmpeqd_xmm_xmm(e, .XMM2, .XMM1)
			pmovmskb_r32_xmm(e, .RAX, .XMM2)
			cmp_r64_imm32(e, .RAX, 0xffff)
			enc_jcc(s, .NE, slow)
			// if (count[0] > 31) goto slow
			movd_r32_xmm(e, .RAX, .XMM1)
			cmp_r64_imm32(e, .RAX, 31)
		}
		enc_jcc(s, .A, slow)
		// Reduce the broadcast count to one dword and shift every lane.
		movd_xmm_r32(e, .XMM1, .RAX)
		#partial switch inst.op {
		case .Vec_Shl: pslld_xmm_xmm(e, acc, .XMM1)
		case .Vec_Shr: psrld_xmm_xmm(e, acc, .XMM1)
		case .Vec_Shr_A: psrad_xmm_xmm(e, acc, .XMM1)
		}
		enc_jmp(s, done)
		enc_bind(s, slow)
	}
	// [rsp-32, rsp-16) = value, [rsp-16, rsp) = counts.
	movups_m128_xmm(e, .RSP, -32, acc)
	movups_m128_xmm(e, .RSP, -16, .XMM1)
	for i in 0 ..< 16 / esize {
		off := i32(i * esize)
		switch esize {
		case 1:
			movzx_r64_m8(e, .RAX, .RSP, -32 + off)
			movzx_r64_m8(e, .RCX, .RSP, -16 + off)
		case 2:
			movzx_r64_m16(e, .RAX, .RSP, -32 + off)
			movzx_r64_m16(e, .RCX, .RSP, -16 + off)
		case 4:
			mov_r32_m32(e, .RAX, .RSP, -32 + off)
			mov_r32_m32(e, .RCX, .RSP, -16 + off)
		case 8:
			mov_r64_m64(e, .RAX, .RSP, -32 + off)
			mov_r64_m64(e, .RCX, .RSP, -16 + off)
		}
		#partial switch inst.op {
		case .Vec_Shl:
			shl_r64_cl(e, .RAX)
		case .Vec_Shr:
			shr_r64_cl(e, .RAX)
		case .Vec_Shr_A:
			switch esize {
			case 1: movsx_r64_r8(e, .RAX, .RAX)
			case 2: movsx_r64_r16(e, .RAX, .RAX)
			case 4: movsxd_r64_r32(e, .RAX, .RAX)
			case:
			}
			sar_r64_cl(e, .RAX)
		}
		switch esize {
		case 1: mov_m8_r64(e, .RSP, -32 + off, .RAX)
		case 2: mov_m16_r64(e, .RSP, -32 + off, .RAX)
		case 4: mov_m32_r64(e, .RSP, -32 + off, .RAX)
		case 8: mov_m64_r64(e, .RSP, -32 + off, .RAX)
		}
	}
	movups_xmm_m128(e, acc, .RSP, -32)
	if use_packed {
		enc_bind(s, done)
	}
}

// enc_vec_reduce reduces all lanes of a Vec128 source to one scalar lane.
// Bitwise reductions of byte lanes fold the register halves with shifts; every
// other op walks the lanes through the red zone exactly like the direct
// emitter.
@(private)
enc_vec_reduce :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	enc_load_vec(s, inst.a, .XMM0)
	lane := types.kind_of(s.tt, inst.type)
	esize := types.size_of(s.tt, inst.type)
	if esize <= 0 {
		esize = 1
	}
	op := ir.Vec_Reduce_Op(inst.op2)
	if lane == .F32 || lane == .F64 {
		// Float lanes fold in XMM0 exactly like the direct emitter: one scalar
		// SSE load per lane from the red-zone copy and the scalar min/max/add/
		// mul forms (minss/maxss keep the second operand on NaN or equality).
		// The checker rejects bitwise reductions of float lanes.
		is64 := lane == .F64
		lanes := 16 / esize
		movups_m128_xmm(e, .RSP, -16, .XMM0)
		if is64 { movsd_xmm_m64(e, .XMM0, .RSP, -16) } else { movss_xmm_m32(e, .XMM0, .RSP, -16) }
		for li in 1 ..< lanes {
			if is64 {
				movsd_xmm_m64(e, .XMM1, .RSP, -16 + i32(li * esize))
			} else {
				movss_xmm_m32(e, .XMM1, .RSP, -16 + i32(li * esize))
			}
			#partial switch op {
			case .Add:
				if is64 { addsd_xmm_xmm(e, .XMM0, .XMM1) } else { addss_xmm_xmm(e, .XMM0, .XMM1) }
			case .Mul:
				if is64 { mulsd_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
			case .Min:
				if is64 { minsd_xmm_xmm(e, .XMM0, .XMM1) } else { minss_xmm_xmm(e, .XMM0, .XMM1) }
			case .Max:
				if is64 { maxsd_xmm_xmm(e, .XMM0, .XMM1) } else { maxss_xmm_xmm(e, .XMM0, .XMM1) }
			case:
			}
		}
		enc_store_xmm(s, inst.dst, .XMM0, !is64)
		return
	}
	if esize == 1 && (op == .And || op == .Or || op == .Xor) {
		// After folding by 8,4,2,1 every byte holds the OR (AND/XOR) of all
		// bytes, so the low byte is the whole reduction.
		for shift := 8; shift >= 1; shift /= 2 {
			movaps_xmm_xmm(e, .XMM1, .XMM0)
			psrldq_xmm_imm(e, .XMM1, u8(shift))
			#partial switch op {
			case .And: pand_xmm_xmm(e, .XMM0, .XMM1)
			case .Or:  por_xmm_xmm(e, .XMM0, .XMM1)
			case .Xor: pxor_xmm_xmm(e, .XMM0, .XMM1)
			}
		}
		movd_r32_xmm(e, .RAX, .XMM0)
		emit_normalize_rax(e, lane)
	} else {
		lanes := 16 / esize
		// The vector lives in the red zone below rsp; every lane access is
		// rsp-relative (the frame itself is rbp-relative).
		movups_m128_xmm(e, .RSP, -16, .XMM0)
		emit_load_int_from_mem(e, lane, .RSP, -16)
		for li in 1 ..< lanes {
			emit_load_int_from_mem_to_reg(e, lane, .RCX, .RSP, -16 + i32(li * esize))
			#partial switch op {
			case .Add: add_r64_r64(e, .RAX, .RCX)
			case .Mul: imul_r64_r64(e, .RAX, .RCX)
			case .And: and_r64_r64(e, .RAX, .RCX)
			case .Or:  or_r64_r64(e, .RAX, .RCX)
			case .Xor: xor_r64_r64(e, .RAX, .RCX)
			case .Min, .Max:
				cmp_r64_r64(e, .RAX, .RCX)
				keep := enc_new_label(s)
				if op == .Min {
					if is_signed_int_kind(lane) { enc_jcc(s, .LE, keep) } else { enc_jcc(s, .BE, keep) }
				} else {
					if is_signed_int_kind(lane) { enc_jcc(s, .GE, keep) } else { enc_jcc(s, .AE, keep) }
				}
				mov_r64_r64(e, .RAX, .RCX)
				enc_bind(s, keep)
			}
		}
		emit_normalize_rax(e, lane)
	}
	enc_store_gp(s, inst.dst, .RAX)
}

// enc_vec_cmp encodes a lane-wise vector comparison to a mask (all bits set
// in lanes where the predicate holds). Float lanes use the packed compare with
// IEEE semantics (NaN unordered: Ne true, every ordered predicate false);
// integer lanes use the signed packed greater-than, with a sign-bit flip for
// the unsigned predicates. The mask width follows the lane width.
@(private)
enc_vec_cmp :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	acc := Xmm.XMM0
	if inst.dst.kind == .XMM {
		acc = Xmm(u8(inst.dst.id))
	}
	pred := ir.Cmp_Pred(inst.op2)
	lane := enc_vec_lane_kind(s, inst.type)
	esize := enc_vec_elem_size(s, inst.type)
	// Load the second source first: it may live in the accumulator's register.
	enc_load_vec(s, inst.b, .XMM1)
	enc_load_vec(s, inst.a, acc)
	if lane == .F32 || lane == .F64 {
		// cmpps/cmppd immediates: 0 = ordered equal, 4 = unordered not equal,
		// 1 = ordered less-than, 2 = ordered less-or-equal. The legacy SSE
		// compare only decodes the low three immediate bits, so there is no
		// ordered greater-than: Gt/Ge swap the operands and use Lt/Le.
		imm: u8
		#partial switch pred {
		case .Eq: imm = 0
		case .Ne: imm = 4
		case .Lt, .Ult: imm = 1
		case .Le, .Ule: imm = 2
		case .Gt, .Ugt, .Ge, .Uge:
			imm = pred == .Gt || pred == .Ugt ? 1 : 2
			movaps_xmm_xmm(e, .XMM2, acc)
			movaps_xmm_xmm(e, acc, .XMM1)
			movaps_xmm_xmm(e, .XMM1, .XMM2)
		}
		if lane == .F32 {
			cmpps_xmm_xmm_imm(e, acc, .XMM1, imm)
		} else {
			cmppd_xmm_xmm_imm(e, acc, .XMM1, imm)
		}
		enc_store_vec(s, inst.dst, acc)
		return
	}
	if pred == .Eq || pred == .Ne {
		switch esize {
		case 1: pcmpeqb_xmm_xmm(e, acc, .XMM1)
		case 2: pcmpeqw_xmm_xmm(e, acc, .XMM1)
		case 4: pcmpeqd_xmm_xmm(e, acc, .XMM1)
		case 8:
			// Two 32-bit compares: a 64-bit lane matches when both dwords do.
			pcmpeqd_xmm_xmm(e, acc, .XMM1)
			pshufd_xmm_xmm_imm(e, .XMM2, acc, 0xB1)
			pand_xmm_xmm(e, acc, .XMM2)
		case:
			panic("ssa: unsupported vector compare width")
		}
		if pred == .Ne {
			pcmpeqd_xmm_xmm(e, .XMM2, .XMM2)
			pxor_xmm_xmm(e, acc, .XMM2)
		}
		enc_store_vec(s, inst.dst, acc)
		return
	}
	if esize == 8 {
		// 64-bit lanes: SSE2 has no packed 64-bit compare. Walk the two lanes
		// scalar through the red zone, exactly like the direct emitter's lane
		// loop: compare the full 64-bit values, set the condition, and store
		// an all-ones or zero mask lane.
		movups_m128_xmm(e, .RSP, -32, acc)
		movups_m128_xmm(e, .RSP, -16, .XMM1)
		for i in 0 ..< 2 {
			off := i32(i * 8)
			mov_r64_m64(e, .RAX, .RSP, -32 + off)
			mov_r64_m64(e, .RCX, .RSP, -16 + off)
			cmp_r64_r64(e, .RAX, .RCX)
			cond: Condition
			#partial switch pred {
			case .Lt:  cond = .L
			case .Le:  cond = .LE
			case .Gt:  cond = .G
			case .Ge:  cond = .GE
			case .Ult: cond = .B
			case .Ule: cond = .BE
			case .Ugt: cond = .A
			case .Uge: cond = .AE
			case:
				panic("ssa: unsupported vector compare predicate")
			}
			emit_bool_from_flags(e, cond)
			// setcc writes the low byte only: the loaded lane still holds its
			// upper bits in rax, so zero-extend before negating to a mask.
			movzx_r64_r8(e, .RAX, .RAX)
			neg_r64(e, .RAX)
			mov_m64_r64(e, .RSP, -32 + off, .RAX)
		}
		movups_xmm_m128(e, acc, .RSP, -32)
		enc_store_vec(s, inst.dst, acc)
		return
	}
	// Ordered integer predicate: pcmpgt is signed, so unsigned lanes flip
	// their sign bit first (the only difference between the two orders).
	signed := pred == .Lt || pred == .Le || pred == .Gt || pred == .Ge
	if !signed {
		sign: u32
		switch esize {
		case 1: sign = 0x8080_8080
		case 2: sign = 0x8000_8000
		case 4: sign = 0x8000_0000
		case:   panic("ssa: unsupported vector compare width")
		}
		mov_r32_imm32(e, .RAX, sign)
		movd_xmm_r32(e, .XMM2, .RAX)
		pshufd_xmm_xmm_imm(e, .XMM2, .XMM2, 0)
		pxor_xmm_xmm(e, acc, .XMM2)
		pxor_xmm_xmm(e, .XMM1, .XMM2)
	}
	swap := pred == .Lt || pred == .Ult || pred == .Ge || pred == .Uge
	if swap {
		// acc = b > a, i.e. a < b
		switch esize {
		case 1: pcmpgtb_xmm_xmm(e, .XMM1, acc)
		case 2: pcmpgtw_xmm_xmm(e, .XMM1, acc)
		case 4: pcmpgtd_xmm_xmm(e, .XMM1, acc)
		case:   panic("ssa: unsupported vector compare width")
		}
		movaps_xmm_xmm(e, acc, .XMM1)
	} else {
		switch esize {
		case 1: pcmpgtb_xmm_xmm(e, acc, .XMM1)
		case 2: pcmpgtw_xmm_xmm(e, acc, .XMM1)
		case 4: pcmpgtd_xmm_xmm(e, acc, .XMM1)
		case:   panic("ssa: unsupported vector compare width")
		}
	}
	#partial switch pred {
	case .Le, .Ule, .Ge, .Uge:
		pcmpeqd_xmm_xmm(e, .XMM2, .XMM2)
		pxor_xmm_xmm(e, acc, .XMM2)
	}
	enc_store_vec(s, inst.dst, acc)
}

// --- Scratch clobbers ---
//
// Every register except rsp/rbp can be allocated (see ssa_regalloc), so an
// encoding sequence must never clobber a value that is live around it. This
// function reports the registers one instruction writes as scratch; the
// allocator treats them as fixed clobbers over the instruction's position, so
// no live value - operand or bystander - can sit in them there. Explicit
// operands of the instruction (an ABI destination register, rax for a return)
// are not scratch: they are written on purpose.

@(private)
mgp :: proc(regs: ..Reg) -> u16 {
	m: u16
	for r in regs {
		m |= u16(1) << u16(r)
	}
	return m
}

@(private)
mxmm :: proc(regs: ..Xmm) -> u16 {
	m: u16
	for x in regs {
		m |= u16(1) << u16(x)
	}
	return m
}

@(private)
MASK_ALL_GP :: u16(0xffff)

@(private)
m_instr_scratch :: proc(inst: ^M_Instr, tt: ^types.Table) -> (gp, xmm: u16) {
	kind := types.Kind.Invalid
	if tt != nil {
		kind = types.kind_of(tt, inst.type)
	}
	// complex64 is one 8-byte word held in XMM as well.
	is_float := kind == .F32 || kind == .F64 || kind == .Complex64
	is_vec := tt != nil && ir.value_class(tt, inst.type) == .Vec128
	#partial switch inst.op {
	case .Label, .Jmp, .Jcc, .Ret, .Ud2, .Call, .Call_Indirect, .Helper_Call, .Int3:
		// No scratch (call clobbers are handled as call-crossing values).
	case .Stack_Addr:
		// The address is computed in rax and then stored.
		gp = mgp(.RAX)
	case .Rdtsc:
		// rdtsc writes eax/edx; the counter is combined in rax.
		gp = mgp(.RAX, .RDX)
	case .Cpuid:
		// eax/ebx/ecx/edx hold the results, r8/r9 the queried leaf/subleaf
		// for the feature filter, r10 the result buffer (rbx is pushed).
		gp = mgp(.RAX, .RBX, .RCX, .RDX, .R8, .R9, .R10)
	case .Xgetbv:
		// ecx selects the component, eax/edx hold the results, r10 the
		// result buffer.
		gp = mgp(.RAX, .RCX, .RDX, .R10)
	case .Abort:
		// The write/exit sequence sets rax/rdi/rsi/rdx and the syscall
		// clobbers rcx/r11. The message operand is live here, so it must not
		// sit in any of them.
		gp = mgp(.RAX, .RCX, .RDX, .RSI, .RDI, .R11)
	case .Syscall:
		// The syscall reads its ABI argument registers (written by the
		// preceding parallel group) and clobbers rax/rcx/r11. Declaring them
		// all here keeps values live across the syscall out of them.
		gp = mgp(.RAX, .RCX, .R11, .RDI, .RSI, .RDX, .R10, .R8, .R9)
	case .Rep_Zero:
		// rdi = address, rcx = count, rax = the stored byte (rep stosb).
		gp = mgp(.RAX, .RCX, .RDI)
	case .Rep_Copy:
		// rdi = destination, rsi = source, rcx = count (rep movsb).
		gp = mgp(.RCX, .RSI, .RDI)
	case .Rep_Zero_Dyn:
		// rdi = address, rcx = count operand, rax = the stored byte.
		gp = mgp(.RAX, .RCX, .RDI)
	case .Rep_Copy_Dyn:
		// rdi = destination, rsi = source, rcx = count operand (rep movsb).
		gp = mgp(.RCX, .RSI, .RDI)
	case .Clz, .Ctz:
		gp = mgp(.RAX, .RCX)
	case .Popcnt:
		gp = mgp(.RAX, .RCX)
	case .Bswap:
		gp = mgp(.RAX, .RCX)
	case .Cmp:
		gp = mgp(.RAX, .RCX)
	case .UCmp:
		xmm = mxmm(.XMM0, .XMM1)
	case .Test, .Setcc, .Setcc_F:
		gp = mgp(.RAX)
	case .Mov:
		if is_vec {
			// Vec128 moves stage memory-to-memory through XMM0.
			if inst.dst.kind != .XMM && inst.a.kind != .XMM {
				xmm = mxmm(.XMM0)
			}
		} else if is_float {
			if inst.dst.kind == .XMM {
				if inst.a.kind == .Imm {
					gp = mgp(.RAX) // materialize the immediate bits
				}
			} else {
				xmm = mxmm(.XMM0)
				if inst.a.kind == .Imm {
					gp = mgp(.RAX)
				}
			}
		} else if inst.dst.kind != .GP {
			gp = mgp(.RAX)
		}
	case .Mov_Imm:
		if is_vec {
			xmm = mxmm(.XMM0) // pxor zeroes the vector
		} else {
			gp = mgp(.RAX)
			if is_float {
				xmm = mxmm(.XMM0)
			}
		}
	case .Lea:
		if inst.dst.kind != .GP {
			gp = mgp(.RAX)
		}
	case .Alloca:
		if inst.size < 0 && inst.b.kind != .None {
			// The runtime-alignment sequence works in rax/rcx/rdx/r10.
			gp = mgp(.RAX, .RCX, .RDX, .R10)
		} else if inst.dst.kind != .GP {
			gp = mgp(.RAX)
		}
	case .Global_Addr, .Proc_Addr, .Hasher_Addr, .Rodata_Addr, .Map_Info_Addr, .Type_Info_Addr, .Type_Info_Table_Addr:
		if inst.dst.kind != .GP {
			gp = mgp(.RAX)
		}
	case .Tls_Addr:
		// The TLS address sequence (shared with the direct emitter)
		// accumulates in rax even when the destination is a register, and the
		// freestanding registry helper takes its offset in rdi (it restores
		// every other register it touches, but rdi is its argument).
		gp = mgp(.RAX, .RDI)
	case .F16_To_F32_Bits, .F32_To_F16_Bits:
		// The shared conversion helpers use most of the GP file.
		gp = MASK_ALL_GP
	case .Atomic_RMW:
		// rax = value/result, rcx = address; the and/or/xor loop also uses
		// rdx and r8.
		gp = mgp(.RAX, .RCX, .RDX, .R8)
	case .Atomic_CAS:
		// rax = expected/result, rdx = new, rcx = address.
		gp = mgp(.RAX, .RDX, .RCX)
	case .Add, .Sub, .Adc, .Sbb, .IMul, .And, .Or, .Xor:
		if inst.dst.kind == .GP {
			gp = mgp(.RCX) // accumulator is the destination
		} else {
			gp = mgp(.RAX, .RCX)
		}
	case .MulHi:
		// RAX multiplied by the second operand; the high half lands in RDX.
		gp = mgp(.RAX, .RDX, .RCX)
	case .Div, .Rem:
		gp = mgp(.RAX, .RDX, .RCX)
	case .Shl, .Shr, .Sar:
		gp = mgp(.RAX, .RCX)
	case .Neg, .Not:
		gp = mgp(.RAX)
	case .Elem_Ptr:
		gp = mgp(.RAX, .RCX, .RDX)
	case .FAdd, .FSub, .FMul, .FDiv:
		if inst.dst.kind == .XMM {
			xmm = mxmm(.XMM1)
		} else {
			xmm = mxmm(.XMM0, .XMM1)
		}
	case .Vec_Add, .Vec_Sub, .Vec_Mul, .Vec_Div, .Vec_And, .Vec_Or, .Vec_Xor, .Vec_Pclmulqdq, .Vec_Psadbw, .Vec_Pmaddwd, .Vec_Pmaddubsw,
	     .Vec_Aesenc, .Vec_Aesenclast, .Vec_Aesdec, .Vec_Aesdeclast, .Vec_Pshufb,
	     .Vec_Sha1nexte, .Vec_Sha1msg1, .Vec_Sha1msg2, .Vec_Sha256msg1, .Vec_Sha256msg2,
	     .Vec_Sha1rnds4, .Vec_Cvtsd2ss:
		// Accumulates in the destination when it is an XMM register, else in
		// XMM0; the second source is read into XMM1.
		if inst.dst.kind == .XMM {
			xmm = mxmm(.XMM1)
		} else {
			xmm = mxmm(.XMM0, .XMM1)
		}
	case .Vec_Shl, .Vec_Shr, .Vec_Shr_A:
		// Same accumulator, plus the uniformity check (XMM2, rax) and the
		// scalar slow path (rax, rcx).
		gp = mgp(.RAX, .RCX)
		if inst.dst.kind == .XMM {
			xmm = mxmm(.XMM1, .XMM2)
		} else {
			xmm = mxmm(.XMM0, .XMM1, .XMM2)
		}
	case .Vec_Shuffle:
		if inst.dst.kind != .XMM {
			xmm = mxmm(.XMM0)
		}
	case .Vec_Aesimc, .Vec_Aeskeygenassist:
		// Unary intrinsics accumulate in the destination (or XMM0).
		if inst.dst.kind != .XMM {
			xmm = mxmm(.XMM0)
		}
	case .Vec_Sha256rnds2:
		// Reads k from XMM0 (implicit), a from XMM1, b from XMM2; the
		// result lands in XMM1. The destination register itself is an
		// explicit operand, not scratch.
		xmm = mxmm(.XMM0, .XMM1, .XMM2)
		if inst.dst.kind == .XMM {
			xmm = mxmm(.XMM0, .XMM1, .XMM2) &~ mxmm(Xmm(u8(inst.dst.id)))
		}
	case .Crc32:
		// The accumulator is staged in RAX, the source in RCX.
		gp = mgp(.RAX, .RCX)
	case .Vec_Reduce:
		// Horizontal reduction: scalar walk (rax, rcx) over the vector in
		// xmm0/xmm1.
		gp = mgp(.RAX, .RCX)
		xmm = mxmm(.XMM0, .XMM1)
	case .Vec_Cmp:
		// XMM1 holds the second source; XMM2 serves the 64-bit, Ne and
		// ordering forms. The unsigned integer ordering compare broadcasts
		// its sign mask from rax.
		if inst.dst.kind == .XMM {
			xmm = mxmm(.XMM1, .XMM2)
		} else {
			xmm = mxmm(.XMM0, .XMM1, .XMM2)
		}
		if tt != nil {
			lane_ty := inst.type
			for types.is_distinct(tt, lane_ty) {
				lane_ty = types.elem_of(tt, lane_ty)
			}
			lane := types.kind_of(tt, types.elem_of(tt, lane_ty))
			pred := ir.Cmp_Pred(inst.op2)
			if pred != .Eq && pred != .Ne && lane != .F32 && lane != .F64 && lane != .F16 {
				// 64-bit ordered compares walk the lanes scalar (rax, rcx);
				// the narrower ones broadcast their sign mask from rax.
				if types.size_of(tt, types.elem_of(tt, lane_ty)) == 8 {
					gp = mgp(.RAX, .RCX)
				} else {
					gp = mgp(.RAX)
				}
			}
		}
	case .FNeg, .Sqrt:
		xmm = mxmm(.XMM0)
		gp = mgp(.RAX, .RCX)
	case .Ext, .Trunc, .Normalize:
		gp = mgp(.RAX)
	case .Bitcast_Int_Float, .SIToFP, .UIToFP:
		gp = mgp(.RAX)
		xmm = mxmm(.XMM0)
		if inst.op == .UIToFP && tt != nil && types.kind_of(tt, inst.type2) == .U64 {
			gp = mgp(.RAX, .RCX, .RDX) // halve-and-double sequence
		}
	case .Bitcast_Float_Int, .FPToSI, .FPToUI:
		gp = mgp(.RAX)
		xmm = mxmm(.XMM0)
	case .FPExt, .FPTrunc:
		xmm = mxmm(.XMM0)
	case .Load:
		gp = mgp(.RAX)
		if is_float || is_vec {
			xmm = mxmm(.XMM0)
		}
		if tt != nil && (types.info_of(tt, inst.type).endian != 0 || (kind == .Bit_Set && bitset_be_elem_size(tt, inst.type) > 1)) {
			// The endian swap (whole-value or per-element chunks) clobbers
			// R10/R11 as scratch.
			gp = MASK_ALL_GP
		}
	case .Store:
		gp = mgp(.R10, .RAX)
		if is_float || is_vec {
			xmm = mxmm(.XMM0)
		}
		if tt != nil && (types.info_of(tt, inst.type).endian != 0 || (kind == .Bit_Set && bitset_be_elem_size(tt, inst.type) > 1)) {
			gp = MASK_ALL_GP
		}
	case .Store_Stack:
		if is_float {
			xmm = mxmm(.XMM0)
		} else {
			gp = mgp(.RAX)
		}
		if tt != nil && kind == .Bit_Set && bitset_be_elem_size(tt, inst.type) > 1 {
			gp = MASK_ALL_GP
		}
	}
	return
}

// --- Whole-function encoding ---

@(private)
encode_mir :: proc(m: ^Module_Builder, fn: ^M_Function, alloc: ^M_Alloc) {
	s := M_Encoder{m = m, fn = fn, slots = alloc.slots, tt = &m.program.types}
	s.tmp_pb = Proc_Builder{m = m}
	if alloc.frame_align > 16 {
		s.rbp_save_disp = -alloc.rbp_save_disp
	}
	defer delete(s.labels)
	defer delete(s.fixups)
	defer delete(s.opaque)
	// Labels created during selection occupy 0..<fn.next_label; reserve them
	// so labels created while encoding (helper sequences) get fresh ids.
	for _ in 0 ..< fn.next_label {
		append(&s.labels, -1)
	}
	// ODINC_DEBUG_SSA_DUMP_OFFSETS prints each MIR instruction with its code offset
	// (relative to the module's code start): needed to map a crash or trap
	// address back to the instruction that produced it.
	dump_offsets := os.get_env("ODINC_DEBUG_SSA_DUMP_OFFSETS", context.temp_allocator) != ""
	proc_start := len(m.e.code)
	lens := enc_capture_lens(m)
	for &inst, i in fn.insts {
		if dump_offsets {
			fmt.eprintfln("off %d @%d %v", i, len(m.e.code), inst.op)
		}
		if inst.op == .Ret && i == len(fn.insts) - 1 {
			// The epilogue is emitted right after the instruction list: a
			// trailing Ret's jump to it is a fallthrough.
			continue
		}
		enc_inst(&s, &inst)
	}
	enc_bind(&s, fn.epilogue)
	// Restore callee-saved registers the allocator used, then tear down the
	// frame. rbp is still valid here; every Ret jumps to this label.
	for i in 0 ..< alloc.saved_count {
		mov_r64_m64(&m.e, alloc.saved_gp[i], .RBP, -alloc.saved_disp[i])
	}
	if alloc.frame_align > 16 {
		// Over-aligned frame: rbp was rounded down, so the original stack
		// pointer comes from its save slot.
		mov_r64_m64(&m.e, .RSP, .RBP, -alloc.rbp_save_disp)
		pop_r64(&m.e, .RBP)
	} else {
		leave(&m.e)
	}
	ret(&m.e)
	enc_relax_and_patch(&s, proc_start, lens)
	alloc.folds += s.folds
}

// enc_f16_xmm_mov moves a half between an XMM register and an integer
// location. The SSA value is a normalized 16-bit word in a GPR/slot; the ABI
// carries it in the low half of an XMM register.
@(private)
enc_f16_xmm_mov :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	if inst.dst.kind == .XMM {
		x := Xmm(u8(inst.dst.id))
		#partial switch inst.a.kind {
		case .XMM:
			if x != Xmm(u8(inst.a.id)) {
				movss_xmm_xmm(e, x, Xmm(u8(inst.a.id)))
			}
		case .GP:
			movd_xmm_r32(e, x, Reg(u8(inst.a.id)))
		case .Imm:
			// Preserve rax: a neighbouring move of the same group may still
			// read it.
			push_r64(e, .RAX)
			mov_imm_gp(e, .RAX, u64(inst.a.imm))
			movd_xmm_r32(e, x, .RAX)
			pop_r64(e, .RAX)
		case .VReg:
			movss_xmm_m32(e, x, .RBP, enc_slot_disp(s, inst.a.id, inst.a.word))
		case .Stack:
			movss_xmm_m32(e, x, .RSP, inst.a.disp)
		case:
			movss_xmm_m32(e, x, .RBP, -inst.a.disp)
		}
		return
	}
	x := Xmm(u8(inst.a.id))
	if inst.dst.kind == .GP {
		reg := Reg(u8(inst.dst.id))
		movd_r32_xmm(e, reg, x)
		emit_normalize_reg(e, .F16, reg)
		return
	}
	// Frame/stack/vreg destination: stage through rax, preserving it. The
	// push shifts rsp, so a stack destination is adjusted.
	push_r64(e, .RAX)
	movd_r32_xmm(e, .RAX, x)
	emit_normalize_rax(e, .F16)
	if inst.dst.kind == .Stack {
		mov_m64_r64(e, .RSP, inst.dst.disp + 8, .RAX)
	} else {
		enc_store_gp(s, inst.dst, .RAX)
	}
	pop_r64(e, .RAX)
}

// enc_helper_labels runs a Proc_Builder-style helper sequence (shared with
// the direct emitter), patches its internal jumps, and drops its labels and
// fixups so the next helper starts from a clean builder.
@(private)
enc_helper_labels :: proc(s: ^M_Encoder, helper: proc(p: ^Proc_Builder)) {
	pb := &s.tmp_pb
	labels_lo := len(pb.labels)
	fix_lo := len(pb.jump_fixups)
	opaque_lo := len(s.m.e.code)
	helper(pb)
	// The helper's internal branches are patched to rel32 right here; keep
	// relaxation out of its bytes so those displacements stay exact.
	enc_mark_opaque(s, opaque_lo)
	helper_patch_labels(s.m, pb)
	resize(&pb.labels, labels_lo)
	resize(&pb.jump_fixups, fix_lo)
}

// alu_fold_plan decides whether an ALU instruction's operands can fold into
// the instruction's memory form: only ops with a memory encoding in the fold
// switch do. Adc/Sbb never fold - they have no memory form there, so folding
// either operand would silently drop the instruction and its carry.
@(private)
alu_fold_plan :: proc(op: M_Op, a_kind, b_kind: M_Operand_Kind) -> (fold: bool, swapped: bool) {
	has_mem_form := false
	#partial switch op {
	case .Add, .Sub, .And, .Or, .Xor, .IMul:
		has_mem_form = true
	}
	if !has_mem_form {
		return false, false
	}
	if b_kind == .Frame {
		return true, false
	}
	// The first operand is spilled: compute b into the accumulator and fold
	// the reload of a into the (commutative) memory form.
	if op != .Sub && a_kind == .Frame {
		return true, true
	}
	return false, false
}

// enc_mov_high merges 8 bytes into the upper half of the destination XMM
// register (the low half, loaded by an earlier move, stays). Sources may be a
// second XMM register (punpcklqdq), memory, a GP register or an immediate; the
// GP and immediate forms stage through the red zone so no register other than
// the declared destination is clobbered (parallel-move groups rely on that).
@(private)
enc_mov_high :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	dst := Xmm(u8(inst.dst.id))
	switch inst.a.kind {
	case .XMM:
		punpcklqdq_xmm_xmm(e, dst, Xmm(u8(inst.a.id)))
	case .VReg:
		// All-spilled reference: the source lives in its frame slot.
		movhps_xmm_m64(e, dst, .RBP, enc_slot_disp(s, inst.a.id, inst.a.word))
	case .Frame:
		movhps_xmm_m64(e, dst, .RBP, -inst.a.disp)
	case .Stack:
		movhps_xmm_m64(e, dst, .RSP, inst.a.disp)
	case .GP:
		mov_m64_r64(e, .RSP, -8, Reg(u8(inst.a.id)))
		movhps_xmm_m64(e, dst, .RSP, -8)
	case .Imm:
		push_r64(e, .RAX)
		mov_imm_gp(e, .RAX, u64(inst.a.imm))
		mov_m64_r64(e, .RSP, -8, .RAX)
		movhps_xmm_m64(e, dst, .RSP, -8)
		pop_r64(e, .RAX)
	case .Frame_Addr, .None:
		panic("ssa: invalid mov_high source")
	}
}

// enc_high_out captures the upper eightbytes of the XMM register `a` into the
// low half of `dst` (the inverse of Mov_High). A GP destination stages through
// the red zone.
@(private)
enc_high_out :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	src := Xmm(u8(inst.a.id))
	switch inst.dst.kind {
	case .XMM:
		d := Xmm(u8(inst.dst.id))
		if d == src {
			pshufd_xmm_xmm_imm(e, d, src, 0x4E)
		} else {
			movhlps_xmm_xmm(e, d, src)
		}
	case .VReg:
		// All-spilled reference: the destination lives in its frame slot.
		movhps_m64_xmm(e, .RBP, enc_slot_disp(s, inst.dst.id, inst.dst.word), src)
	case .Frame:
		movhps_m64_xmm(e, .RBP, -inst.dst.disp, src)
	case .Stack:
		movhps_m64_xmm(e, .RSP, inst.dst.disp, src)
	case .GP:
		movhps_m64_xmm(e, .RSP, -8, src)
		mov_r64_m64(e, Reg(u8(inst.dst.id)), .RSP, -8)
	case .Imm, .Frame_Addr, .None:
		panic("ssa: invalid high_out destination")
	}
}

@(private)
enc_inst :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	kind := types.kind_of(s.tt, inst.type)
	is_f32 := kind == .F32
	switch inst.op {
	case .Label:
		enc_bind(s, u32(inst.imm))

	case .Jmp:
		enc_jmp(s, u32(inst.imm))

	case .Jcc:
		enc_jcc(s, cond_of_pred(ir.Cmp_Pred(inst.op2)), u32(inst.imm))

	case .Cmp:
		// Compare the operands' own registers when they are GPs: the staged
		// form moved both into RAX/RCX first. The operand order (a - b) is
		// preserved, so the flags and every predicate on them are unchanged.
		a := Reg.RAX
		if inst.a.kind == .GP {
			a = Reg(u8(inst.a.id))
		} else {
			enc_load_gp(s, inst.a, .RAX)
		}
		if inst.b.kind == .Frame {
			// Fold the reload of the second operand into the compare.
			cmp_reg_r64_m64(e, a, .RBP, -inst.b.disp)
			s.folds += 1
		} else if inst.b.kind == .GP {
			cmp_r64_r64(e, a, Reg(u8(inst.b.id)))
		} else if inst.b.kind == .Imm && i64(inst.b.imm) == i64(i32(inst.b.imm)) {
			// The encoding sign-extends imm32; an exact i32 value compares
			// exactly like the materialized register would.
			cmp_r64_imm32(e, a, u32(inst.b.imm))
		} else {
			enc_load_gp(s, inst.b, .RCX)
			cmp_r64_r64(e, a, .RCX)
		}

	case .UCmp:
		enc_load_xmm(s, inst.a, .XMM0, is_f32)
		enc_load_xmm(s, inst.b, .XMM1, is_f32)
		if is_f32 {
			ucomiss_xmm_xmm(e, .XMM0, .XMM1)
		} else {
			ucomisd_xmm_xmm(e, .XMM0, .XMM1)
		}

	case .Test:
		if inst.a.kind == .GP {
			r := Reg(u8(inst.a.id))
			test_r64_r64(e, r, r)
		} else {
			enc_load_gp(s, inst.a, .RAX)
			test_r64_r64(e, .RAX, .RAX)
		}

	case .Setcc:
		cond := cond_of_pred(ir.Cmp_Pred(inst.op2))
		if inst.dst.kind == .GP && inst.dst.word == 0 {
			// Materialize directly in the destination: setcc al + movzx +
			// mov dst, rax becomes setcc dst + movzx dst, dst.
			d := Reg(u8(inst.dst.id))
			setcc_reg(e, cond, d)
			movzx_r32_r8(e, d, d)
		} else {
			emit_bool_from_flags(e, cond)
			enc_store_gp(s, inst.dst, .RAX)
		}

	case .Setcc_F:
		pred := ir.Cmp_Pred(inst.op2)
		unordered := enc_new_label(s)
		done := enc_new_label(s)
		enc_jcc(s, .P, unordered)
		emit_bool_from_flags(e, cond_of_fpred(pred))
		enc_jmp(s, done)
		enc_bind(s, unordered)
		if pred == .Ne {
			mov_r32_imm32(e, .RAX, 1)
		} else {
			xor_r32_r32(e, .RAX, .RAX)
		}
		enc_bind(s, done)
		enc_store_gp(s, inst.dst, .RAX)

	case .Mov:
		if ir.value_class(s.tt, inst.type) == .Vec128 {
			enc_vec_mov(s, inst)
			return
		}
		if kind == .F16 && (inst.dst.kind == .XMM || inst.a.kind == .XMM) {
			enc_f16_xmm_mov(s, inst)
			return
		}
		// Never route a move through a scratch register when both ends are
		// concrete locations: boundary moves run next to instructions that
		// still read fixed ABI registers (a call's return in RAX/XMM0), and a
		// scratch write would destroy the value.
		// A complex32 word moves at f32 width: only its low 4 bytes are
		// the value, and narrow moves keep everything above them
		// canonical zero instead of propagating stale slot bits.
		mov_narrow := is_f32 || (kind == .Complex64 && types.size_of(s.tt, inst.type) <= 4)
		if inst.dst.kind == .XMM {
			enc_load_xmm(s, inst.a, Xmm(u8(inst.dst.id)), mov_narrow)
		} else if inst.a.kind == .XMM {
			enc_store_xmm(s, inst.dst, Xmm(u8(inst.a.id)), mov_narrow)
		} else if inst.dst.kind == .GP {
			enc_load_gp(s, inst.a, Reg(u8(inst.dst.id)))
		} else if inst.a.kind == .GP {
			enc_store_gp(s, inst.dst, Reg(u8(inst.a.id)))
		} else if (inst.dst.kind == .Frame || inst.dst.kind == .Stack) && (inst.a.kind == .Frame || inst.a.kind == .Stack) {
			// Memory to memory. When both ends are frame slots the stack
			// itself is the temporary: push the source word and pop it into
			// the destination, two instructions that clobber no register
			// instead of the RAX staging below. (Stack-relative operands keep
			// the staged path: its rsp-shift bookkeeping is already proven.)
			if !mov_narrow && inst.dst.kind == .Frame && inst.a.kind == .Frame {
				push_m64(e, .RBP, -inst.a.disp)
				pop_m64(e, .RBP, -inst.dst.disp)
			} else {
				// Memory to memory: stage through RAX saved on the stack (the
				// stack absorbs the temporary; rsp-relative operands shift by
				// the pushed word).
				push_r64(e, .RAX)
				src := inst.a
				dst := inst.dst
				sd := src.kind == .Stack ? src.disp + 8 : -src.disp
				dd := dst.kind == .Stack ? dst.disp + 8 : -dst.disp
				sb := src.kind == .Stack ? Reg.RSP : Reg.RBP
				db := dst.kind == .Stack ? Reg.RSP : Reg.RBP
				if mov_narrow {
					mov_r32_m32(e, .RAX, sb, sd)
					mov_m32_r64(e, db, dd, .RAX)
				} else {
					mov_r64_m64(e, .RAX, sb, sd)
					mov_m64_r64(e, db, dd, .RAX)
				}
				pop_r64(e, .RAX)
			}
		} else if kind == .F32 || kind == .F64 || kind == .Complex64 {
			enc_load_xmm(s, inst.a, .XMM0, mov_narrow)
			enc_store_xmm(s, inst.dst, .XMM0, mov_narrow)
		} else {
			enc_load_gp(s, inst.a, .RAX)
			enc_store_gp(s, inst.dst, .RAX)
		}

	case .Mov_Imm:
		if ir.value_class(s.tt, inst.type) == .Vec128 {
			// Only the all-zero vector has an immediate form (selected that
			// way): pxor. Zero the destination register directly when it is
			// one; only a memory destination needs the XMM0 staging.
			if inst.imm != 0 {
				panic("ssa: non-zero vector immediate")
			}
			if inst.dst.kind == .XMM {
				x := Xmm(u8(inst.dst.id))
				pxor_xmm_xmm(e, x, x)
			} else {
				pxor_xmm_xmm(e, .XMM0, .XMM0)
				enc_store_vec(s, inst.dst, .XMM0)
			}
			return
		}
		if kind == .F32 || kind == .F64 || kind == .Complex64 {
			// One XMM word: a complex32 constant is 4 bytes (movd), a
			// complex64 one 8 (movq).
			bits := u64(inst.imm)
			narrow := types.size_of(s.tt, inst.type) <= 4
			if narrow {
				mov_r32_imm32(e, .RAX, u32(bits))
				movd_xmm_r32(e, .XMM0, .RAX)
			} else {
				mov_r64_imm64(e, .RAX, bits)
				movq_xmm_r64(e, .XMM0, .RAX)
			}
			enc_store_xmm(s, inst.dst, .XMM0, narrow)
		} else {
			mov_imm_gp(e, .RAX, u64(inst.imm))
			enc_store_gp(s, inst.dst, .RAX)
		}

	case .Mov_High:
		enc_mov_high(s, inst)

	case .High_Out:
		enc_high_out(s, inst)

	case .Lea:
		// Accumulate in the destination when it is a register: no scratch.
		acc := Reg.RAX
		if inst.dst.kind == .GP {
			acc = Reg(u8(inst.dst.id))
		}
		if inst.a.kind == .Stack {
			// The address of an outgoing stack slot (aggregate argument
			// staging): lea rsp+disp, not the value stored there.
			lea_r64_m64(e, acc, .RSP, inst.a.disp + i32(inst.imm))
		} else {
			if inst.a.kind == .Frame {
				// The base lives in a spill slot: load its value, not its address.
				mov_r64_m64(e, acc, .RBP, -inst.a.disp)
			} else {
				enc_load_gp(s, inst.a, acc)
			}
			if inst.imm != 0 {
				lea_r64_m64(e, acc, acc, i32(inst.imm))
			}
		}
		enc_store_gp(s, inst.dst, acc)

	case .Alloca:
		if inst.size < 0 && inst.b.kind != .None {
			// Dynamic alloca with a runtime alignment operand (M8.169):
			// clamp the alignment to at least 16 (signed) and round it up
			// to a power of two in rcx, then run the immediate form's
			// arithmetic in registers: rax = align_up(size, rcx) plus the
			// outgoing-area reserve aligned up to rcx, rsp -= rax,
			// rsp &= -rcx, block = rsp + reserve. The reserve is a
			// multiple of the runtime alignment, so the block keeps the
			// alignment rsp was rounded to, and the epilogue's rsp
			// restore reclaims every block at once (M8.149 invariants).
			enc_load_gp(s, inst.a, .RAX)
			enc_load_gp(s, inst.b, .RCX)
			cmp_r64_imm32(e, .RCX, 16)
			clamp_off := jcc_rel32(e, .GE)
			mov_r64_imm64(e, .RCX, 16)
			patch_u32(e, clamp_off, u32(i32(len(e.code) - (clamp_off + 4))))
			add_r64_imm32(e, .RCX, 0xFFFF_FFFF) // rcx -= 1, for the bit smear
			smear_shifts := [5]u8{1, 2, 4, 8, 16}
			for shift in smear_shifts {
				mov_r64_r64(e, .RDX, .RCX)
				shr_r64_imm8(e, .RDX, shift)
				or_r64_r64(e, .RCX, .RDX)
			}
			add_r64_imm32(e, .RCX, 1) // rcx = effective alignment (pow2, >= 16)
			mov_r64_r64(e, .R10, .RCX)
			add_r64_imm32(e, .R10, 0xFFFF_FFFF) // r10 = rcx - 1
			mov_r64_r64(e, .RDX, .RCX)
			neg_r64(e, .RDX) // rdx = -rcx
			add_r64_r64(e, .RAX, .R10)
			and_r64_r64(e, .RAX, .RDX) // rax = align_up(size, rcx)
			reserve_rt := s.fn.outgoing > 0
			if reserve_rt {
				mov_r64_imm64(e, .RDX, u64(s.fn.outgoing))
				add_r64_r64(e, .RDX, .R10)
				mov_r64_r64(e, .R10, .RCX)
				neg_r64(e, .R10) // r10 = -rcx
				and_r64_r64(e, .RDX, .R10) // rdx = align_up(outgoing, rcx)
				add_r64_r64(e, .RAX, .RDX)
			}
			sub_rsp_rax(e)
			neg_r64(e, .RCX)
			and_r64_r64(e, .RSP, .RCX)
			mov_r64_rsp(e, .RAX)
			if reserve_rt {
				add_r64_r64(e, .RAX, .RDX)
			}
			enc_store_gp(s, inst.dst, .RAX)
			break
		}
		if inst.size < 0 {
			// Dynamic alloca: lower rsp by the byte count rounded up to
			// the alignment (and to 16, keeping the call-site rsp
			// alignment), align rsp itself, and record the bump point.
			// The shared epilogue restores rsp from rbp, reclaiming every
			// dynamic block at once. No stack probing, like the direct
			// emitter's alloca.
			align := inst.align
			if align < 16 {
				align = 16
			}
			// Reserve the procedure's outgoing-stack area below the
			// block: with rsp lowered past the frame, the next call
			// stages its stack arguments at [rsp+off] and the callee
			// reads them there, so the block must sit above a gap of
			// `outgoing` bytes (a multiple of the alignment, keeping
			// the block aligned). Older blocks' gaps are dead space.
			reserve := i64(0)
			if s.fn.outgoing > 0 {
				reserve = i64(align_up_int(s.fn.outgoing, int(align)))
			}
			enc_load_gp(s, inst.a, .RAX)
			add_r64_imm32(e, .RAX, u32(align - 1))
			and_r64_imm32(e, .RAX, u32(-align))
			if reserve != 0 {
				add_r64_imm32(e, .RAX, u32(reserve))
			}
			sub_rsp_rax(e)
			if inst.align > 1 {
				and_r64_imm32(e, .RSP, u32(-inst.align))
			}
			mov_r64_rsp(e, .RAX)
			if reserve != 0 {
				add_r64_imm32(e, .RAX, u32(reserve))
			}
			enc_store_gp(s, inst.dst, .RAX)
			break
		}
		if inst.dst.kind == .GP {
			lea_r64_m64(e, Reg(u8(inst.dst.id)), .RBP, -i32(inst.imm))
		} else {
			lea_r64_m64(e, .RAX, .RBP, -i32(inst.imm))
			enc_store_gp(s, inst.dst, .RAX)
		}

	case .Add, .Sub, .Adc, .Sbb, .And, .Or, .Xor, .IMul:
		// Accumulate directly in the destination register when it is one
		// (2-address form), and fold a spilled second operand into the
		// instruction's memory form instead of reloading it into rcx.
		acc := Reg.RAX
		have_acc := inst.dst.kind == .GP
		if have_acc {
			acc = Reg(u8(inst.dst.id))
		}
		// A constant second operand takes the immediate form (0x83/0x81, or
		// imul's three-operand 69 /r id): no register is materialized for it,
		// and for imul the copy of `a` into the destination disappears too.
		// The immediate is sign-extended by the encoding, so it must be an
		// exact i32 value.
		if inst.b.kind == .Imm && i64(inst.b.imm) == i64(i32(inst.b.imm)) {
			imm := u32(inst.b.imm)
			if inst.op == .IMul && inst.a.kind == .GP && have_acc {
				imul_r64_r64_imm32(e, acc, Reg(u8(inst.a.id)), imm)
			} else if inst.op == .IMul && inst.a.kind == .Frame {
				// The multiplicand is spilled: multiply it in place.
				imul_r64_m64_imm32(e, acc, .RBP, -inst.a.disp, imm)
			} else {
				enc_load_gp(s, inst.a, acc)
				#partial switch inst.op {
				case .Add:  add_r64_imm32(e, acc, imm)
				case .Sub:  sub_r64_imm32(e, acc, imm)
				case .Adc:  adc_r64_imm32(e, acc, imm)
				case .Sbb:  sbb_r64_imm32(e, acc, imm)
				case .And:  and_r64_imm32(e, acc, imm)
				case .Or:   or_r64_imm32(e, acc, imm)
				case .Xor:  xor_r64_imm32(e, acc, imm)
				case .IMul: imul_r64_r64_imm32(e, acc, acc, imm)
				}
			}
			emit_normalize_reg(e, kind, acc)
			enc_store_gp(s, inst.dst, acc)
			break
		}
		// The second source already sits in the accumulator. For the
		// commutative ops the roles swap: accumulate the first source into it
		// instead of copying both operands around (the flags are identical).
		if inst.b.kind == .GP && Reg(u8(inst.b.id)) == acc && inst.op != .Sub && inst.op != .Adc && inst.op != .Sbb {
			#partial switch inst.a.kind {
			case .GP:
				r := Reg(u8(inst.a.id))
				#partial switch inst.op {
				case .Add:  add_r64_r64(e, acc, r)
				case .And:  and_r64_r64(e, acc, r)
				case .Or:   or_r64_r64(e, acc, r)
				case .Xor:  xor_r64_r64(e, acc, r)
				case .IMul: imul_r64_r64(e, acc, r)
				}
			case .Frame:
				#partial switch inst.op {
				case .Add:  add_r64_m64(e, acc, .RBP, -inst.a.disp)
				case .And:  and_r64_m64(e, acc, .RBP, -inst.a.disp)
				case .Or:   or_r64_m64(e, acc, .RBP, -inst.a.disp)
				case .Xor:  xor_r64_m64(e, acc, .RBP, -inst.a.disp)
				case .IMul: imul_r64_m64(e, acc, .RBP, -inst.a.disp)
				}
			case .Imm:
				imm := u32(inst.a.imm)
				if i64(inst.a.imm) == i64(i32(inst.a.imm)) {
					#partial switch inst.op {
					case .Add:  add_r64_imm32(e, acc, imm)
					case .And:  and_r64_imm32(e, acc, imm)
					case .Or:   or_r64_imm32(e, acc, imm)
					case .Xor:  xor_r64_imm32(e, acc, imm)
					case .IMul: imul_r64_r64_imm32(e, acc, acc, imm)
					}
				} else {
					enc_load_gp(s, inst.a, .RCX)
					#partial switch inst.op {
					case .Add:  add_r64_r64(e, acc, .RCX)
					case .And:  and_r64_r64(e, acc, .RCX)
					case .Or:   or_r64_r64(e, acc, .RCX)
					case .Xor:  xor_r64_r64(e, acc, .RCX)
					case .IMul: imul_r64_r64(e, acc, .RCX)
					}
				}
			case:
				enc_load_gp(s, inst.a, .RCX)
				#partial switch inst.op {
				case .Add:  add_r64_r64(e, acc, .RCX)
				case .And:  and_r64_r64(e, acc, .RCX)
				case .Or:   or_r64_r64(e, acc, .RCX)
				case .Xor:  xor_r64_r64(e, acc, .RCX)
				case .IMul: imul_r64_r64(e, acc, .RCX)
				}
			}
			emit_normalize_reg(e, kind, acc)
			enc_store_gp(s, inst.dst, acc)
			break
		}
		fold, swapped := alu_fold_plan(inst.op, inst.a.kind, inst.b.kind)
		// The second source can be used where it already is when it is a GP
		// register other than the accumulator (loading `a` into the
		// accumulator would clobber it otherwise); the staged RCX copy is
		// then one move shorter.
		b_reg := Reg.RCX
		if !fold && inst.b.kind == .GP && Reg(u8(inst.b.id)) != acc {
			b_reg = Reg(u8(inst.b.id))
		}
		if fold {
			enc_load_gp(s, swapped ? inst.b : inst.a, acc)
		} else if have_acc {
			// Load b first: it may live in the accumulator's register.
			if b_reg == .RCX {
				enc_load_gp(s, inst.b, .RCX)
			}
			enc_load_gp(s, inst.a, acc)
		} else {
			enc_load_gp(s, inst.a, acc)
			if b_reg == .RCX {
				enc_load_gp(s, inst.b, .RCX)
			}
		}
		if fold {
			mem := inst.b
			if swapped {
				mem = inst.a
			}
			#partial switch inst.op {
			case .Add:  add_r64_m64(e, acc, .RBP, -mem.disp)
			case .Sub:  sub_r64_m64(e, acc, .RBP, -mem.disp)
			case .And:  and_r64_m64(e, acc, .RBP, -mem.disp)
			case .Or:   or_r64_m64(e, acc, .RBP, -mem.disp)
			case .Xor:  xor_r64_m64(e, acc, .RBP, -mem.disp)
			case .IMul: imul_r64_m64(e, acc, .RBP, -mem.disp)
			}
			s.folds += 1
		} else {
			#partial switch inst.op {
			case .Add:  add_r64_r64(e, acc, b_reg)
			case .Sub:  sub_r64_r64(e, acc, b_reg)
			case .Adc:  adc_r64_r64(e, acc, b_reg)
			case .Sbb:  sbb_r64_r64(e, acc, b_reg)
			case .And:  and_r64_r64(e, acc, b_reg)
			case .Or:   or_r64_r64(e, acc, b_reg)
			case .Xor:  xor_r64_r64(e, acc, b_reg)
			case .IMul: imul_r64_r64(e, acc, b_reg)
			}
		}
		emit_normalize_reg(e, kind, acc)
		enc_store_gp(s, inst.dst, acc)

	case .MulHi:
		// RDX:RAX = RAX * b; the result is the high half.
		enc_load_gp(s, inst.a, .RAX)
		enc_load_gp(s, inst.b, .RCX)
		mul_r64(e, .RCX)
		enc_store_gp(s, inst.dst, .RDX)

	case .Div, .Rem:
		if inst.b.kind == .GP && (Reg(inst.b.id) == .RAX || Reg(inst.b.id) == .RDX) {
			panic("ssa: divisor in rax/rdx")
		}
		enc_load_gp(s, inst.a, .RAX)
		enc_load_gp(s, inst.b, .RCX)
		// Divisor == 0: ud2 under the default trap, else the
		// -integer-division-by-zero mode's defined result.
		div_done := enc_new_label(s)
		div_ok := enc_new_label(s)
		test_r64_r64(e, .RCX, .RCX)
		enc_jcc(s, .NE, div_ok)
		switch checked.int_div_zero_mode {
		case .Trap:
			ud2(e)
		case .Zero:
			if inst.op == .Div { xor_r32_r32(e, .RAX, .RAX) }
			enc_jmp(s, div_done)
		case .Self:
			if inst.op == .Rem { xor_r32_r32(e, .RAX, .RAX) }
			enc_jmp(s, div_done)
		case .AllBits:
			if inst.op == .Div { mov_r64_imm64(e, .RAX, ~u64(0)) }
			enc_jmp(s, div_done)
		}
		enc_bind(s, div_ok)
		if inst.op2 == 1 {
			// min(T) / -1 wraps to min(T) (Odin's arithmetic wraps); idiv
			// would raise #DE for the one overflowing case.
			norm_l := enc_new_label(s)
			cmp_r64_imm32(e, .RCX, 0xFFFF_FFFF)
			enc_jcc(s, .NE, norm_l)
			if inst.op == .Div {
				neg_r64(e, .RAX)
			} else {
				xor_r32_r32(e, .RAX, .RAX)
			}
			enc_jmp(s, div_done)
			enc_bind(s, norm_l)
			cqo(e)
		} else {
			xor_r32_r32(e, .RDX, .RDX)
		}
		if inst.op2 == 1 {
			idiv_r64(e, .RCX)
		} else {
			div_r64(e, .RCX)
		}
		if inst.op == .Rem {
			mov_r64_r64(e, .RAX, .RDX)
		}
		enc_bind(s, div_done)
		emit_normalize_rax(e, kind)
		enc_store_gp(s, inst.dst, .RAX)

	case .Shl, .Shr, .Sar:
		enc_load_gp(s, inst.a, .RAX)
		if inst.b.kind == .Imm {
			// A constant count needs no width clamp: the defined result for
			// a count at or past the width is emitted directly (zero, or the
			// sign fill for an arithmetic right shift).
			count := inst.b.imm
			width := i64(kind_bit_width(kind))
			if count < 0 || count >= width {
				if inst.op == .Sar {
					sar_r64_imm8(e, .RAX, 63)
				} else {
					xor_r32_r32(e, .RAX, .RAX)
				}
			} else if count > 0 {
				#partial switch inst.op {
				case .Shl: shl_r64_imm8(e, .RAX, u8(count))
				case .Shr: shr_r64_imm8(e, .RAX, u8(count))
				case .Sar: sar_r64_imm8(e, .RAX, u8(count))
				}
			}
		} else {
			enc_load_gp(s, inst.b, .RCX)
			enc_shift_checked(s, kind, inst.op == .Shl, inst.op == .Sar)
		}
		emit_normalize_rax(e, kind)
		enc_store_gp(s, inst.dst, .RAX)

	case .Neg:
		enc_load_gp(s, inst.a, .RAX)
		neg_r64(e, .RAX)
		emit_normalize_rax(e, kind)
		enc_store_gp(s, inst.dst, .RAX)

	case .Not:
		enc_load_gp(s, inst.a, .RAX)
		not_r64(e, .RAX)
		emit_normalize_rax(e, kind)
		enc_store_gp(s, inst.dst, .RAX)

	case .Elem_Ptr:
		enc_load_gp(s, inst.a, .RAX)
		enc_load_gp(s, inst.b, .RCX)
		stride := inst.size
		if stride != 1 {
			if stride > 0 && (stride & (stride - 1)) == 0 {
				shift: u8 = 0
				t := stride
				for t > 1 {
					t >>= 1
					shift += 1
				}
				shl_r64_imm8(e, .RCX, shift)
			} else {
				mov_r64_imm64(e, .RDX, u64(stride))
				imul_r64_r64(e, .RCX, .RDX)
			}
		}
		add_r64_r64(e, .RAX, .RCX)
		if inst.align > 0 {
			add_r64_imm32(e, .RAX, u32(inst.align))
		} else if inst.align < 0 {
			sub_r64_imm32(e, .RAX, u32(-inst.align))
		}
		enc_store_gp(s, inst.dst, .RAX)

	case .FAdd, .FSub, .FMul, .FDiv:
		// Same shape as the integer ALU case: accumulate in the destination
		// XMM register when there is one, and fold a spilled second operand
		// into the SSE memory form. Unlike integer adds, float adds are NOT
		// order-free even when commutative: when both operands are NaN the
		// destination operand's payload wins, so folding a spilled `a` as the
		// memory operand (with `b` loaded into the destination) would flip
		// the result bits against the direct emitter. Only `b` is folded.
		acc := Xmm.XMM0
		have_acc := inst.dst.kind == .XMM
		if have_acc {
			acc = Xmm(u8(inst.dst.id))
		}
		fold := inst.b.kind == .Frame
		if fold {
			enc_load_xmm(s, inst.a, acc, is_f32)
		} else if have_acc {
			enc_load_xmm(s, inst.b, .XMM1, is_f32)
			enc_load_xmm(s, inst.a, acc, is_f32)
		} else {
			enc_load_xmm(s, inst.a, acc, is_f32)
			enc_load_xmm(s, inst.b, .XMM1, is_f32)
		}
		if fold {
			if is_f32 {
				#partial switch inst.op {
				case .FAdd: addss_xmm_m32(e, acc, .RBP, -inst.b.disp)
				case .FSub: subss_xmm_m32(e, acc, .RBP, -inst.b.disp)
				case .FMul: mulss_xmm_m32(e, acc, .RBP, -inst.b.disp)
				case .FDiv: divss_xmm_m32(e, acc, .RBP, -inst.b.disp)
				}
			} else {
				#partial switch inst.op {
				case .FAdd: addsd_xmm_m64(e, acc, .RBP, -inst.b.disp)
				case .FSub: subsd_xmm_m64(e, acc, .RBP, -inst.b.disp)
				case .FMul: mulsd_xmm_m64(e, acc, .RBP, -inst.b.disp)
				case .FDiv: divsd_xmm_m64(e, acc, .RBP, -inst.b.disp)
				}
			}
			s.folds += 1
		} else {
			if is_f32 {
				#partial switch inst.op {
				case .FAdd: addss_xmm_xmm(e, acc, .XMM1)
				case .FSub: subss_xmm_xmm(e, acc, .XMM1)
				case .FMul: mulss_xmm_xmm(e, acc, .XMM1)
				case .FDiv: divss_xmm_xmm(e, acc, .XMM1)
				}
			} else {
				#partial switch inst.op {
				case .FAdd: addsd_xmm_xmm(e, acc, .XMM1)
				case .FSub: subsd_xmm_xmm(e, acc, .XMM1)
				case .FMul: mulsd_xmm_xmm(e, acc, .XMM1)
				case .FDiv: divsd_xmm_xmm(e, acc, .XMM1)
				}
			}
		}
		enc_store_xmm(s, inst.dst, acc, is_f32)

	case .FNeg:
		enc_load_xmm(s, inst.a, .XMM0, is_f32)
		if is_f32 {
			movd_r32_xmm(e, .RAX, .XMM0)
			mov_r64_imm64(e, .RCX, 0x8000_0000)
			xor_r64_r64(e, .RAX, .RCX)
			movd_xmm_r32(e, .XMM0, .RAX)
		} else {
			movq_r64_xmm(e, .RAX, .XMM0)
			mov_r64_imm64(e, .RCX, 0x8000_0000_0000_0000)
			xor_r64_r64(e, .RAX, .RCX)
			movq_xmm_r64(e, .XMM0, .RAX)
		}
		enc_store_xmm(s, inst.dst, .XMM0, is_f32)

	case .Sqrt:
		enc_load_xmm(s, inst.a, .XMM0, is_f32)
		if is_f32 {
			sqrtss_xmm_xmm(e, .XMM0, .XMM0)
		} else {
			sqrtsd_xmm_xmm(e, .XMM0, .XMM0)
		}
		enc_store_xmm(s, inst.dst, .XMM0, is_f32)

	case .Vec_Add, .Vec_Sub, .Vec_Mul, .Vec_Div, .Vec_And, .Vec_Or, .Vec_Xor, .Vec_Shl, .Vec_Shr, .Vec_Shr_A, .Vec_Pclmulqdq, .Vec_Psadbw, .Vec_Pmaddwd, .Vec_Pmaddubsw,
	     .Vec_Aesenc, .Vec_Aesenclast, .Vec_Aesdec, .Vec_Aesdeclast, .Vec_Pshufb,
	     .Vec_Sha1nexte, .Vec_Sha1msg1, .Vec_Sha1msg2, .Vec_Sha256msg1, .Vec_Sha256msg2,
	     .Vec_Sha1rnds4, .Vec_Cvtsd2ss:
		enc_vec_alu(s, inst)

	case .Vec_Aesimc, .Vec_Aeskeygenassist:
		enc_vec_intr_unary(s, inst)

	case .Vec_Sha256rnds2:
		enc_sha256rnds2(s, inst)

	case .Crc32:
		enc_load_gp(s, inst.a, .RAX)
		enc_load_gp(s, inst.b, .RCX)
		crc32_reg_reg(e, .RAX, .RCX, int(inst.imm))
		enc_store_gp(s, inst.dst, .RAX)

	case .Vec_Shuffle:
		acc := Xmm.XMM0
		if inst.dst.kind == .XMM {
			acc = Xmm(u8(inst.dst.id))
		}
		enc_load_vec(s, inst.a, acc)
		pshufd_xmm_xmm_imm(e, acc, acc, u8(inst.imm))
		enc_store_vec(s, inst.dst, acc)

	case .Vec_Reduce:
		enc_vec_reduce(s, inst)

	case .Vec_Cmp:
		enc_vec_cmp(s, inst)

	case .Ext:
		enc_load_gp(s, inst.a, .RAX)
		src_kind := types.kind_of(s.tt, inst.type2)
		if inst.op2 == 1 {
			#partial switch src_kind {
			case .I8:  movsx_r64_r8(e, .RAX, .RAX)
			case .I16: movsx_r64_r16(e, .RAX, .RAX)
			case .I32: movsxd_r64_r32(e, .RAX, .RAX)
			}
		} else {
			#partial switch src_kind {
			case .Bool, .U8: movzx_r64_r8(e, .RAX, .RAX)
			case .U16, .F16: movzx_r64_r16(e, .RAX, .RAX)
			case .U32: mov_r32_r32(e, .RAX, .RAX)
			}
		}
		emit_normalize_rax(e, kind)
		enc_store_gp(s, inst.dst, .RAX)

	case .Trunc:
		enc_load_gp(s, inst.a, .RAX)
		emit_normalize_rax(e, kind)
		enc_store_gp(s, inst.dst, .RAX)

	case .Bitcast_Int_Float:
		// A complex32 destination is one 4-byte XMM word like f32: move
		// only the low dword so the upper bits stay canonical zero.
		narrow_dst := is_f32 || (kind == .Complex64 && types.size_of(s.tt, inst.type) <= 4)
		enc_load_gp(s, inst.a, .RAX)
		if narrow_dst {
			movd_xmm_r32(e, .XMM0, .RAX)
		} else {
			movq_xmm_r64(e, .XMM0, .RAX)
		}
		enc_store_xmm(s, inst.dst, .XMM0, narrow_dst)

	case .Bitcast_Float_Int:
		// A complex32 source is one 4-byte XMM word like f32.
		src_f32 := types.kind_of(s.tt, inst.type2) == .F32 ||
			(types.kind_of(s.tt, inst.type2) == .Complex64 && types.size_of(s.tt, inst.type2) <= 4)
		enc_load_xmm(s, inst.a, .XMM0, src_f32)
		if src_f32 {
			movd_r32_xmm(e, .RAX, .XMM0)
		} else {
			movq_r64_xmm(e, .RAX, .XMM0)
		}
		enc_store_gp(s, inst.dst, .RAX)

	case .SIToFP:
		enc_load_gp(s, inst.a, .RAX)
		if is_f32 {
			cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
		} else {
			cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
		}
		enc_store_xmm(s, inst.dst, .XMM0, is_f32)

	case .UIToFP:
		enc_load_gp(s, inst.a, .RAX)
		if types.kind_of(s.tt, inst.type2) == .U64 {
			enc_u64_to_float(s, is_f32)
		} else if is_f32 {
			cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
		} else {
			cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
		}
		enc_store_xmm(s, inst.dst, .XMM0, is_f32)

	case .FPToSI, .FPToUI:
		src_f32 := types.kind_of(s.tt, inst.type2) == .F32
		enc_load_xmm(s, inst.a, .XMM0, src_f32)
		if src_f32 {
			cvttss2si_r64_xmm(e, .RAX, .XMM0)
		} else {
			cvttsd2si_r64_xmm(e, .RAX, .XMM0)
		}
		emit_normalize_rax(e, kind)
		enc_store_gp(s, inst.dst, .RAX)

	case .FPExt:
		enc_load_xmm(s, inst.a, .XMM0, true)
		cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
		enc_store_xmm(s, inst.dst, .XMM0, false)

	case .FPTrunc:
		enc_load_xmm(s, inst.a, .XMM0, false)
		cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
		enc_store_xmm(s, inst.dst, .XMM0, true)

	case .Normalize:
		enc_load_gp(s, inst.a, .RAX)
		emit_normalize_rax(e, kind)
		enc_store_gp(s, inst.dst, .RAX)

	case .F16_To_F32_Bits:
		enc_load_gp(s, inst.a, .RAX)
		enc_helper_labels(s, emit_f16_to_f32_bits_rax)
		enc_store_gp(s, inst.dst, .RAX)

	case .F32_To_F16_Bits:
		enc_load_gp(s, inst.a, .RAX)
		enc_helper_labels(s, emit_f32_to_f16_bits_rax)
		enc_store_gp(s, inst.dst, .RAX)

	case .Global_Addr:
		gi := int(inst.imm)
		if gi < 0 || gi >= len(s.m.program.globals) {
			panic("ssa: global index out of range")
		}
		reg := Reg.RAX
		if inst.dst.kind == .GP {
			reg = Reg(u8(inst.dst.id))
		}
		if s.m.program.globals[gi].is_foreign {
			// An imported data symbol has no storage in this module: load its
			// address from the GOT slot, exactly like the direct emitter's
			// foreign-global path.
			g := &s.m.program.globals[gi]
			symbol := g.foreign_link_name
			if symbol == "" {
				symbol = g.name
			}
			symbol = foreign_symbol_name(symbol)
			off := mov_r64_rip_m64(e, reg)
			append(&s.m.relocations, elf.Relocation{
				offset = u64(off), kind = .GOTPCREL, target = .Symbol, symbol = symbol, addend = -4,
			})
			enc_store_gp(s, inst.dst, reg)
			return
		}
		if gi < 0 || s.m.global_offsets == nil || gi >= len(s.m.global_offsets) {
			panic("ssa: global index out of range")
		}
		off := lea_reg_rip(e, reg)
		append(&s.m.relocations, elf.Relocation{
			offset = u64(off), kind = .PC32, target = global_section(s.m, gi), addend = i64(s.m.global_offsets[gi]) - 4,
		})
		enc_store_gp(s, inst.dst, reg)

	case .Tls_Addr:
		// The address sequence is the direct emitter's own (fs-relative
		// PT_TLS offset for dynamic executables, the mmap registry helper for
		// freestanding ones), including the tls bookkeeping and relocations.
		gi := int(inst.imm)
		if gi < 0 || gi >= len(s.m.tls_offsets) || s.m.tls_offsets[gi] < 0 {
			panic("ssa: thread-local global without a TLS offset")
		}
		opaque_lo := len(s.m.e.code)
		emit_tls_addr(&s.tmp_pb, gi)
		// The freestanding/shared TLS path emits the registry helper inline,
		// with its internal branches already patched: keep relaxation out.
		enc_mark_opaque(s, opaque_lo)
		enc_store_gp(s, inst.dst, .RAX)

	case .Atomic_RMW:
		asz := int(types.size_of(s.tt, inst.type))
		enc_load_gp(s, inst.a, .RCX)
		enc_load_gp(s, inst.b, .RAX)
		#partial switch ir.Atomic_RMW_Op(inst.op2) {
		case .Add:
			emit_lock_xadd_rcx(e, .RAX, asz)
		case .Sub:
			neg_r64(e, .RAX)
			emit_lock_xadd_rcx(e, .RAX, asz)
		case .Xchg:
			emit_lock_xchg_mem_rcx(e, .RAX, asz)
		case .And, .Or, .Xor, .Nand:
			// lock or/and/xor/nand do not return the old value: a CAS loop.
			mov_r64_r64(e, .R8, .RAX)
			if kind == .Bit_Set {
				// Load at the storage width (zero-extended), never the
				// 8-byte read the kind fallback below would make: the
				// bytes past a narrow set belong to a neighbouring
				// field and must not enter the result or the compare
				// (the direct emitter's loop reads a full word here;
				// the compare/write widths already match asz).
				enc_load_bitset_raw(s, inst.type, .RCX, 0)
			} else {
				emit_load_int_from_mem_to_reg(e, kind, .RAX, .RCX, 0)
			}
			loop := enc_new_label(s)
			enc_bind(s, loop)
			mov_r64_r64(e, .RDX, .RAX)
			#partial switch ir.Atomic_RMW_Op(inst.op2) {
			case .And: and_r64_r64(e, .RDX, .R8)
			case .Or:  or_r64_r64(e, .RDX, .R8)
			case .Xor: xor_r64_r64(e, .RDX, .R8)
			case .Nand:
				and_r64_r64(e, .RDX, .R8)
				not_r64(e, .RDX)
			case:     panic("ssa: invalid atomic operation")
			}
			emit_lock_cmpxchg_mem_rcx(e, .RDX, asz)
			enc_jcc(s, .NE, loop)
		}
		if kind == .Bit_Set {
			// The old value leaves the operation in the low storage
			// bytes only; mask to the set's member bits like every
			// SSA bit-set load does.
			emit_mask_bits(&s.tmp_pb, inst.type)
		} else if is_int_scalar_kind(kind) {
			emit_normalize_rax(e, kind)
		}
		enc_store_gp(s, inst.dst, .RAX)

	case .Atomic_CAS:
		// expected is in RAX and new in RDX (the parallel group before this);
		// cmpxchg leaves the old memory value in RAX either way.
		asz := int(types.size_of(s.tt, inst.type))
		enc_load_gp(s, inst.a, .RCX)
		emit_lock_cmpxchg_mem_rcx(e, .RDX, asz)
		if kind == .Bit_Set {
			emit_mask_bits(&s.tmp_pb, inst.type)
		} else if is_int_scalar_kind(kind) {
			emit_normalize_rax(e, kind)
		}
		enc_store_gp(s, inst.dst, .RAX)

	case .Map_Info_Addr:
		reg := Reg.RAX
		if inst.dst.kind == .GP {
			reg = Reg(u8(inst.dst.id))
		}
		off := lea_reg_rip(e, reg)
		append(&s.m.relocations, elf.Relocation{
			offset = u64(off), kind = .PC32, target = .Data, addend = 0,
		})
		append(&s.m.map_info_fixups, Data_Reloc_Fixup{reloc_index = len(s.m.relocations) - 1, tid = types.ID(inst.imm)})
		enc_store_gp(s, inst.dst, reg)

	case .Hasher_Addr:
		// Address of the generated type hasher helper: the helper is emitted
		// after procedure emission (with the module's other helpers), so the
		// displacement is patched in finish_module like the direct emitter's
		// type_hasher_proc sentinel.
		reg := Reg.RAX
		if inst.dst.kind == .GP {
			reg = Reg(u8(inst.dst.id))
		}
		off := lea_reg_rip(e, reg)
		append(&s.m.hasher_value_fixups, Hasher_Fixup{disp_offset = off, tid = types.ID(inst.imm)})
		enc_store_gp(s, inst.dst, reg)

	case .Type_Info_Addr:
		reg := Reg.RAX
		if inst.dst.kind == .GP {
			reg = Reg(u8(inst.dst.id))
		}
		off := lea_reg_rip(e, reg)
		append(&s.m.relocations, elf.Relocation{
			offset = u64(off), kind = .PC32, target = .Data, addend = -4,
		})
		append(&s.m.ti_fixups, Ti_Fixup{reloc_index = len(s.m.relocations) - 1, tid = types.ID(inst.imm)})
		enc_store_gp(s, inst.dst, reg)

	case .Type_Info_Table_Addr:
		// The runtime type-info table base: patched by the linker like the
		// direct emitter's dynamic type_info_of address.
		reg := Reg.RAX
		if inst.dst.kind == .GP {
			reg = Reg(u8(inst.dst.id))
		}
		off := lea_reg_rip(e, reg)
		append(&s.m.relocations, elf.Relocation{
			offset = u64(off), kind = .PC32, target = .Data, addend = -4,
		})
		append(&s.m.ti_table_relocs, len(s.m.relocations) - 1)
		enc_store_gp(s, inst.dst, reg)

	case .Rodata_Addr:
		// Emitted at encode time (selection runs during planning too, so
		// appending to .rodata there would duplicate bytes). Intern by
		// content through the module's shared map like the direct emitter:
		// the same literal in a static initializer and in code must have one
		// address (the reference merges constants, and a union's byte
		// representation is observable through transmute).
		bytes := s.fn.strings[int(inst.imm)]
		str_off := rodata_string(s.m, bytes)
		reg := Reg.RAX
		if inst.dst.kind == .GP {
			reg = Reg(u8(inst.dst.id))
		}
		off := lea_reg_rip(e, reg)
		append(&s.m.relocations, elf.Relocation{
			offset = u64(off), kind = .PC32, target = .Rodata, addend = i64(str_off) - 4,
		})
		enc_store_gp(s, inst.dst, reg)

	case .Proc_Addr:
		reg := Reg.RAX
		if inst.dst.kind == .GP {
			reg = Reg(u8(inst.dst.id))
		}
		off := lea_reg_rip(e, reg)
		callee := int(inst.imm)
		if callee >= 0 && callee < len(s.m.program.procs) && s.m.program.procs[callee].is_foreign &&
		   !is_stub_runtime_foreign(&s.m.program.procs[callee]) {
			// A C callee has no code in this module: the address is an
			// external symbol reference, like the direct emitter's
			// Proc_Value path. A stub-runtime foreign callee (an
			// llvm.x86.* intrinsic the selector intercepts inline) is
			// emitted as an internal stub proc instead: an inlined
			// wrapper leaves a dead Proc_Addr for it behind, and an
			// external reference would never resolve.
			cp := &s.m.program.procs[callee]
			symbol := cp.foreign_link_name
			if symbol == "" {
				symbol = cp.name
			}
			symbol = foreign_symbol_name(symbol)
			append(&s.m.relocations, elf.Relocation{
				offset = u64(off),
				kind = .PLT32,
				target = .Symbol,
				symbol = symbol,
				addend = -4,
			})
		} else {
			append(&s.m.proc_value_fixups, Call_Fixup{disp_offset = off, callee = callee})
		}
		enc_store_gp(s, inst.dst, reg)

	case .Load:
		// imm is a byte displacement from the address operand (the selector's
		// unrolled blits use it instead of a Lea per word); 0 for plain loads.
		disp := i32(inst.imm)
		// Plain integer/pointer loads do not need the fixed RAX staging: the
		// address operand can be the ModRM base itself and the destination the
		// loaded register. The staged form cost a copy into RAX before and a
		// copy out of RAX after every load.
		if enc_plain_int_mem(s, inst.type) {
			base, off := enc_addr(s, inst.a, .RAX, disp)
			dst := Reg.RAX
			if inst.dst.kind == .GP {
				dst = Reg(u8(inst.dst.id))
			}
			emit_load_int_from_mem_to_reg(e, kind, dst, base, off)
			enc_store_gp(s, inst.dst, dst)
			return
		}
		if ir.value_class(s.tt, inst.type) == .Vec128 {
			// Use the address and destination registers the allocator chose:
			// the fixed RAX/XMM0 staging cost a copy in and a copy out.
			base, off := enc_addr(s, inst.a, .RAX, disp)
			if inst.dst.kind == .XMM {
				movups_xmm_m128(e, Xmm(u8(inst.dst.id)), base, off)
			} else {
				movups_xmm_m128(e, .XMM0, base, off)
				enc_store_vec(s, inst.dst, .XMM0)
			}
			return
		}
		base, off := enc_addr(s, inst.a, .RAX, disp)
		if kind == .Complex64 {
			// Packed components in one XMM word: complex64 is 8 bytes,
			// complex32 only 4 (never read past its own object).
			if types.size_of(s.tt, inst.type) <= 4 {
				movss_xmm_m32(e, .XMM0, base, off)
				enc_store_xmm(s, inst.dst, .XMM0, true)
			} else {
				movsd_xmm_m64(e, .XMM0, base, off)
				enc_store_xmm(s, inst.dst, .XMM0, false)
			}
		} else if kind == .F32 || kind == .F64 {
			if types.info_of(s.tt, inst.type).endian == 2 {
				// Big-endian float (f32be/f64be): load the bits as an
				// integer, byte-swap to host order, then move to XMM
				// (the direct emitter's emit_load_typed_float).
				if kind == .F32 {
					mov_r32_m32(e, .RAX, base, off)
					emit_endian_mem_swap(&s.tmp_pb, inst.type)
					movd_xmm_r32(e, .XMM0, .RAX)
				} else {
					mov_r64_m64(e, .RAX, base, off)
					emit_endian_mem_swap(&s.tmp_pb, inst.type)
					movq_xmm_r64(e, .XMM0, .RAX)
				}
			} else {
				emit_load_float_at_reg(e, kind, base, off)
			}
			enc_store_xmm(s, inst.dst, .XMM0, is_f32)
		} else {
			#partial switch kind {
			case .Pointer, .Multi_Pointer, .Rawptr, .Procedure, .CString, .Typeid, .Context:
				mov_r64_m64(e, .RAX, base, off)
			case .Bit_Set:
				enc_load_bitset_raw(s, inst.type, base, off)
			case:
				emit_load_int_from_mem(e, kind, base, off)
			}
			if kind == .Bit_Set {
				// Layout-aware BE swap: whole value for scalar backings,
				// per-element chunks for array backings (the direct
				// emitter's emit_bitset_endian_swap).
				enc_bitset_word_swap(e, s.tt, inst.type)
			} else {
				emit_endian_mem_swap(&s.tmp_pb, inst.type)
			}
			if kind == .Bit_Set {
				// Out-of-range bits are not part of the value (the direct
				// emitter masks them on every load).
				emit_mask_bits(&s.tmp_pb, inst.type)
			}
			enc_store_gp(s, inst.dst, .RAX)
		}

	case .Store:
		// imm is a byte displacement from the address operand (see .Load).
		disp := i32(inst.imm)
		// Plain integer/pointer stores likewise skip the fixed R10/RAX
		// staging when both operands are already in registers.
		if enc_plain_int_mem(s, inst.type) {
			addr, off := enc_addr(s, inst.a, .R10, disp)
			val := Reg.RAX
			if inst.b.kind == .GP {
				val = Reg(u8(inst.b.id))
			} else {
				// The value goes through a scratch register: never clobber a
				// register that already holds the address.
				scratch := Reg.RAX
				if addr == .RAX {
					scratch = .RCX
				}
				enc_load_gp(s, inst.b, scratch)
				val = scratch
			}
			emit_store_int_reg_to_mem(e, kind, addr, off, val)
			return
		}
		if ir.value_class(s.tt, inst.type) == .Vec128 {
			// Same as the load: no fixed R10/XMM0 staging when the operands
			// already are registers.
			addr, off := enc_addr(s, inst.a, .R10, disp)
			if inst.b.kind == .XMM {
				movups_m128_xmm(e, addr, off, Xmm(u8(inst.b.id)))
			} else {
				enc_load_vec(s, inst.b, .XMM0)
				movups_m128_xmm(e, addr, off, .XMM0)
			}
			return
		}
		addr, off := enc_addr(s, inst.a, .R10, disp)
		if kind == .Complex64 {
			narrow := types.size_of(s.tt, inst.type) <= 4
			enc_load_xmm(s, inst.b, .XMM0, narrow)
			if narrow {
				movss_m32_xmm(e, addr, off, .XMM0)
			} else {
				movsd_m64_xmm(e, addr, off, .XMM0)
			}
		} else if kind == .F32 || kind == .F64 {
			enc_load_xmm(s, inst.b, .XMM0, is_f32)
			if types.info_of(s.tt, inst.type).endian == 2 {
				// Big-endian float (f32be/f64be): move the bits to an
				// integer register, byte-swap to memory order, store
				// (the direct emitter's emit_store_typed_float). The swap
				// works in RAX, so the address is resolved afterwards.
				if kind == .F32 {
					movd_r32_xmm(e, .RAX, .XMM0)
					emit_endian_mem_swap(&s.tmp_pb, inst.type)
					addr2, off2 := enc_addr(s, inst.a, .R10, disp)
					mov_m32_r64(e, addr2, off2, .RAX)
				} else {
					movq_r64_xmm(e, .RAX, .XMM0)
					emit_endian_mem_swap(&s.tmp_pb, inst.type)
					addr2, off2 := enc_addr(s, inst.a, .R10, disp)
					mov_m64_r64(e, addr2, off2, .RAX)
				}
			} else {
				emit_store_float_at_reg(e, kind, addr, off)
			}
		} else {
			enc_load_gp(s, inst.b, .RAX)
			if kind == .Bit_Set {
				// Per-element chunk swap for array-backed BE sets (the
				// whole-value swap for scalar backings). The chunk swap
				// clobbers R10/R11, so resolve the address afterwards.
				enc_bitset_word_swap(e, s.tt, inst.type)
				addr2, off2 := enc_addr(s, inst.a, .R10, disp)
				enc_store_bitset(s, inst.type, addr2, off2)
			} else {
				emit_endian_mem_swap(&s.tmp_pb, inst.type)
				emit_store_int_reg_to_mem(e, kind, addr, off, .RAX)
			}
		}

	case .Store_Stack:
		disp := inst.a.disp
		if kind == .Complex64 {
			// A stack-passed packed complex word: complex32 is 4 bytes
			// (movss), complex64 one 8 (movsd) - like .Store.
			narrow := types.size_of(s.tt, inst.type) <= 4
			enc_load_xmm(s, inst.b, .XMM0, narrow)
			if narrow {
				movss_m32_xmm(e, .RSP, disp, .XMM0)
			} else {
				movsd_m64_xmm(e, .RSP, disp, .XMM0)
			}
		} else if kind == .F32 || kind == .F64 {
			enc_load_xmm(s, inst.b, .XMM0, is_f32)
			if is_f32 {
				movss_m32_xmm(e, .RSP, disp, .XMM0)
			} else {
				movsd_m64_xmm(e, .RSP, disp, .XMM0)
			}
		} else {
			enc_load_gp(s, inst.b, .RAX)
			if kind == .Bit_Set {
				enc_bitset_word_swap(e, s.tt, inst.type)
				enc_store_bitset(s, inst.type, .RSP, disp)
			} else {
				emit_endian_mem_swap(&s.tmp_pb, inst.type)
				emit_store_int_reg_to_mem(e, kind, .RSP, disp, .RAX)
			}
		}

	case .Rep_Zero:
		// The selector only emits this above the unrolled cap; the count is a
		// constant. cld like the direct emitter's runtime copies: the ABI
		// keeps DF clear, but rep stosb's direction must never depend on it.
		enc_load_gp(s, inst.a, .RDI)
		mov_imm_gp(e, .RCX, u64(inst.imm))
		xor_r32_r32(e, .RAX, .RAX)
		code_u8(&e.code, 0xFC)       // cld
		code_u8(&e.code, 0xF3); code_u8(&e.code, 0xAA) // rep stosb

	case .Rep_Zero_Dyn:
		// The count is a live operand: the scratch mask keeps it out of
		// rdi/rcx/rax, so loading the address first cannot clobber it.
		enc_load_gp(s, inst.a, .RDI)
		enc_load_gp(s, inst.c, .RCX)
		xor_r32_r32(e, .RAX, .RAX)
		code_u8(&e.code, 0xFC)       // cld
		code_u8(&e.code, 0xF3); code_u8(&e.code, 0xAA) // rep stosb

	case .Rep_Copy_Dyn:
		if inst.a.kind == .Stack {
			// Destination is the outgoing call area (see .Rep_Copy).
			lea_r64_m64(e, .RDI, .RSP, inst.a.disp)
		} else {
			enc_load_gp(s, inst.a, .RDI)
		}
		enc_load_gp(s, inst.b, .RSI)
		enc_load_gp(s, inst.c, .RCX)
		code_u8(&e.code, 0xFC)       // cld
		code_u8(&e.code, 0xF3); code_u8(&e.code, 0xA4) // rep movsb

	case .Rep_Copy:
		if inst.a.kind == .Stack {
			// Destination is the outgoing call area: copy to its address,
			// not to the value stored there. The source address is a live
			// vreg at this instruction, so the allocator keeps it out of the
			// rdi/rsi/rcx scratch set.
			lea_r64_m64(e, .RDI, .RSP, inst.a.disp)
		} else {
			enc_load_gp(s, inst.a, .RDI)
		}
		enc_load_gp(s, inst.b, .RSI)
		mov_imm_gp(e, .RCX, u64(inst.imm))
		code_u8(&e.code, 0xFC)       // cld
		code_u8(&e.code, 0xF3); code_u8(&e.code, 0xA4) // rep movsb

	case .Call:
		off := call_rel32(e)
		callee := int(inst.imm)
		if callee >= 0 && callee < len(s.m.program.procs) && s.m.program.procs[callee].is_foreign {
			// A C callee has no code in this module: patch the displacement as
			// an external symbol reference, like the direct emitter.
			cp := &s.m.program.procs[callee]
			symbol := cp.foreign_link_name
			if symbol == "" {
				symbol = cp.name
			}
			symbol = foreign_symbol_name(symbol)
			append(&s.m.relocations, elf.Relocation{
				offset = u64(off),
				kind = .PLT32,
				target = .Symbol,
				symbol = symbol,
				addend = -4,
			})
		} else {
			append(&s.m.call_fixups, Call_Fixup{disp_offset = off, callee = callee})
		}

	case .Call_Indirect:
		call_r64(e, Reg(u8(inst.a.id)))

	case .Helper_Call:
		// Call to a shared helper emitted in finish_module: a memcmp helper
		// (one per class key, displacement patched there like a hasher
		// call), or — for a negative deep_eq_key — a per-type equality
		// helper, recorded in deep_eq_pending and materialized by
		// ensure_type_equal there, like the direct emitter's cut-overs.
		off := call_rel32(e)
		if inst.imm < 0 {
			append(&s.m.deep_eq_pending, Deep_Eq_Pending{disp_offset = off, tid = types.ID(-1 - int(inst.imm))})
		} else {
			append(&s.m.memcmp_fixups, Memcmp_Fixup{disp_offset = off, key = int(inst.imm)})
		}

	case .Syscall:
		syscall(e)

	case .Stack_Addr:
		// The direct emitter's sequence: rsp for stack_pointer; otherwise rbp
		// walked `level` frames up the saved-frame chain, then [rax+8] for the
		// return address or rax+8 for its address.
		source := ir.Stack_Source(inst.op2)
		if source == .Stack_Pointer {
			mov_r64_r64(e, .RAX, .RSP)
		} else {
			mov_r64_r64(e, .RAX, .RBP)
			if s.rbp_save_disp != 0 {
				// Over-aligned frame: rbp is rounded down and the original
				// frame pointer lives in its save slot. Walk from that one so
				// level 0 matches the direct emitter and the chain is real.
				mov_r64_m64(e, .RAX, .RAX, s.rbp_save_disp)
			}
			for _ in 0 ..< int(inst.imm) {
				mov_r64_m64(e, .RAX, .RAX, 0)
			}
			#partial switch source {
			case .Return_Address:
				mov_r64_m64(e, .RAX, .RAX, 8)
			case .Address_Of_Return_Address:
				add_r64_imm32(e, .RAX, 8)
			case .Stack_Pointer, .Frame_Address:
			}
		}
		enc_store_gp(s, inst.dst, .RAX)

	case .Rdtsc:
		rdtsc(e)
		shl_r64_imm8(e, .RDX, 32)
		or_r64_r64(e, .RAX, .RDX)
		enc_store_gp(s, inst.dst, .RAX)

	case .Int3:
		code_u8(&e.code, 0xCC)

	case .Cpuid:
		// The direct emitter's emit_cpuid_call: leaf/subleaf are already in
		// eax/ecx; keep them for the feature filter, save rbx (callee-saved),
		// run cpuid, filter, then store the four results into the buffer.
		mov_r32_r32(e, .R8, .RAX)
		mov_r32_r32(e, .R9, .RCX)
		push_r64(e, .RBX)
		cpuid(e)
		enc_cpuid_feature_filter(s)
		enc_load_gp(s, inst.a, .R10)
		mov_m32_r64(e, .R10, i32(ir.unpack_slot_offset(u64(inst.imm), 0)), .RAX)
		mov_m32_r64(e, .R10, i32(ir.unpack_slot_offset(u64(inst.imm), 1)), .RBX)
		mov_m32_r64(e, .R10, i32(ir.unpack_slot_offset(u64(inst.imm), 2)), .RCX)
		mov_m32_r64(e, .R10, i32(ir.unpack_slot_offset(u64(inst.imm), 3)), .RDX)
		pop_r64(e, .RBX)

	case .Xgetbv:
		xgetbv(e)
		enc_load_gp(s, inst.a, .R10)
		mov_m32_r64(e, .R10, i32(ir.unpack_slot_offset(u64(inst.imm), 0)), .RAX)
		mov_m32_r64(e, .R10, i32(ir.unpack_slot_offset(u64(inst.imm), 1)), .RDX)

	case .Ret:
		enc_jmp(s, s.fn.epilogue)

	case .Trap:
		// Same shared bounds-failure helper as the direct emitter: the call is
		// patched to the module's helper, which writes the diagnostic and exits.
		off := call_rel32(e)
		append(&s.m.bounds_fixups, Bounds_Fixup{disp_offset = off})
		ud2(e)

	case .Clz:
		enc_load_gp(s, inst.a, .RAX)
		enc_count_zeros(s, inst, true)
		enc_store_gp(s, inst.dst, .RAX)

	case .Ctz:
		enc_load_gp(s, inst.a, .RAX)
		enc_count_zeros(s, inst, false)
		enc_store_gp(s, inst.dst, .RAX)

	case .Popcnt:
		enc_load_gp(s, inst.a, .RAX)
		enc_popcount(s, inst)
		enc_store_gp(s, inst.dst, .RAX)

	case .Bswap:
		enc_load_gp(s, inst.a, .RAX)
		enc_byte_swap(s, inst)
		enc_store_gp(s, inst.dst, .RAX)

	case .Abort:
		// write(2, msg, imm); exit(1); ud2 - the message was placed in
		// .rodata by the Const_Str operand's Rodata_Addr.
		enc_load_gp(s, inst.a, .RSI)
		mov_r32_imm32(e, .RDI, 2)
		mov_r32_imm32(e, .RDX, u32(inst.imm))
		mov_r32_imm32(e, .RAX, 1) // SYS_write
		syscall(e)
		mov_r32_imm32(e, .RDI, 1)
		mov_r32_imm32(e, .RAX, 60) // SYS_exit
		syscall(e)
		ud2(e)

	case .Ud2:
		ud2(e)

	case .Invalid:
		panic("ssa: invalid MIR instruction")
	}
}

// enc_shift_checked shifts RAX left (or right) by CL with Odin's defined
// out-of-range semantics, mirroring the direct emitter's emit_shift_checked: a
// count at or above the operand bit width gives zero, or the sign fill for an
// arithmetic right shift. RAX holds the value in its normalized (sign-extended
// for signed kinds) form.
@(private)
enc_shift_checked :: proc(s: ^M_Encoder, kind: types.Kind, is_left: bool, arithmetic: bool) {
	e := &s.m.e
	ok := enc_new_label(s)
	done := enc_new_label(s)
	cmp_r64_imm32(e, .RCX, u32(kind_bit_width(kind)))
	enc_jcc(s, .B, ok)
	if !is_left && arithmetic {
		// RAX is sign extended for the kind, so shifting by 63 is the fill.
		mov_r64_imm64(e, .RCX, 63)
		sar_r64_cl(e, .RAX)
	} else {
		xor_r32_r32(e, .RAX, .RAX)
	}
	enc_jmp(s, done)
	enc_bind(s, ok)
	if is_left {
		shl_r64_cl(e, .RAX)
	} else if arithmetic {
		sar_r64_cl(e, .RAX)
	} else {
		shr_r64_cl(e, .RAX)
	}
	enc_bind(s, done)
}

// enc_count_zeros counts the leading (or trailing) zero bits of RAX within the
// operand type's bit width, leaving the count in RAX: the direct emitter's
// zero-masked bsr/bsf sequence.
@(private)
enc_count_zeros :: proc(s: ^M_Encoder, inst: ^M_Instr, leading: bool) {
	e := &s.m.e
	bits := types.size_of(&s.m.program.types, inst.type2) * 8
	if bits < 64 {
		mov_r64_imm64(e, .RCX, (u64(1) << u64(bits)) - 1)
		and_r64_r64(e, .RAX, .RCX)
	}
	zero_l := enc_new_label(s)
	done_l := enc_new_label(s)
	test_r64_r64(e, .RAX, .RAX)
	enc_jcc(s, .E, zero_l)
	if leading {
		bsr_r64_r64(e, .RAX, .RAX)
		mov_r64_imm64(e, .RCX, u64(bits - 1))
		xor_r64_r64(e, .RAX, .RCX)
	} else {
		bsf_r64_r64(e, .RAX, .RAX)
	}
	enc_jmp(s, done_l)
	enc_bind(s, zero_l)
	mov_r64_imm64(e, .RAX, u64(bits))
	enc_bind(s, done_l)
	if kind := types.kind_of(&s.m.program.types, inst.type); is_int_scalar_kind(kind) {
		emit_normalize_rax(e, kind)
	}
}

// enc_swap_chunks swaps the bytes within each elem_size-byte chunk of reg
// (byte_width <= 8) in place, using R10/R11 as scratch. Unlike the direct
// emitter's emit_bitset_swap_chunks it clears each chunk before OR-ing the
// swapped value back - including a full-width chunk, where the direct
// helper ORs the swap into the unmodified register (corrupting 8-byte
// scalar-BE words and [2]u64be pair words with host|BE duplicates, e.g.
// the direct emitter's BS8BE equality answers).
@(private)
enc_swap_chunks :: proc(e: ^Emitter, reg: Reg, byte_width, elem_size: int) {
	if elem_size <= 1 {
		return
	}
	for off := 0; off < byte_width; off += elem_size {
		chunk := elem_size
		if off + chunk > byte_width {
			chunk = byte_width - off
		}
		mov_r64_r64(e, .R10, reg)
		if off > 0 {
			shr_r64_imm8(e, .R10, u8(8 * off))
		}
		if chunk < 8 {
			chunk_mask := (u64(1) << uint(8 * chunk)) - 1
			if chunk_mask <= 0xFFFF_FFFF {
				and_r64_imm32(e, .R10, u32(chunk_mask))
			} else {
				mov_r64_imm64(e, .R11, chunk_mask)
				and_r64_r64(e, .R10, .R11)
			}
		}
		bswap_r64(e, .R10)
		if chunk < 8 {
			shr_r64_imm8(e, .R10, u8(64 - 8 * chunk))
		}
		if off > 0 {
			shl_r64_imm8(e, .R10, u8(8 * off))
		}
		if chunk == 8 && off == 0 {
			mov_r64_r64(e, reg, .R10)
		} else {
			clear_mask := ~(((u64(1) << uint(8 * chunk)) - 1) << uint(8 * off))
			mov_r64_imm64(e, .R11, clear_mask)
			and_r64_r64(e, reg, .R11)
			or_r64_r64(e, reg, .R10)
		}
	}
}

// enc_bitset_word_swap swaps RAX between host order and the BE memory image
// of a one-word bit set (whole value for scalar backings, per-element
// chunks for array backings). Self-inverse.
@(private)
enc_bitset_word_swap :: proc(e: ^Emitter, tt: ^types.Table, type_id: types.ID) {
	es := bitset_be_elem_size(tt, type_id)
	if es <= 1 {
		return
	}
	size := types.size_of(tt, type_id)
	enc_swap_chunks(e, .RAX, size, es)
}

// enc_load_bitset_raw loads a one-word bit set from [base + disp] into RAX by
// its storage size (the masking is the caller's, after any endian swap, like
// the direct emitter's emit_load_bitset_from_mem).
@(private)
enc_load_bitset_raw :: proc(s: ^M_Encoder, type_id: types.ID, base: Reg, disp: i32) {
	e := &s.m.e
	switch types.size_of(&s.m.program.types, type_id) {
	case 1:
		movzx_r32_m8(e, .RAX, base, disp)
	case 2:
		movzx_r64_m16(e, .RAX, base, disp)
	case 4:
		mov_r32_m32(e, .RAX, base, disp)
	case:
		mov_r64_m64(e, .RAX, base, disp)
	}
}

// enc_store_bitset stores RAX as a one-word bit set at [base + disp] by its
// storage size.
@(private)
enc_store_bitset :: proc(s: ^M_Encoder, type_id: types.ID, base: Reg, disp: i32) {
	e := &s.m.e
	switch types.size_of(&s.m.program.types, type_id) {
	case 1:
		mov_m8_r64(e, base, disp, .RAX)
	case 2:
		mov_m16_r64(e, base, disp, .RAX)
	case 4:
		mov_m32_r64(e, base, disp, .RAX)
	case:
		mov_m64_r64(e, base, disp, .RAX)
	}
}

// enc_popcount counts the one bits of RAX within type2's bit width, masking
// the operand to that width first (the direct emitter's Count_Ones sequence).
@(private)
enc_popcount :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	bits := types.size_of(&s.m.program.types, inst.type2) * 8
	if bits > 0 && bits < 64 {
		mov_r64_imm64(e, .RCX, (u64(1) << u64(bits)) - 1)
		and_r64_r64(e, .RAX, .RCX)
	}
	popcnt_r64_r64(e, .RAX, .RAX)
	if kind := types.kind_of(&s.m.program.types, inst.type); is_int_scalar_kind(kind) {
		emit_normalize_rax(e, kind)
	}
}

// enc_byte_swap reverses RAX's bytes within the operand width (the direct
// emitter's Byte_Swap): bswap then shift down when narrower than 64 bits.
@(private)
enc_byte_swap :: proc(s: ^M_Encoder, inst: ^M_Instr) {
	e := &s.m.e
	bswap_r64(e, .RAX)
	bits := types.size_of(&s.m.program.types, inst.type) * 8
	if bits > 0 && bits < 64 {
		mov_r64_imm64(e, .RCX, u64(64 - bits))
		shr_r64_cl(e, .RAX)
	}
	if kind := types.kind_of(&s.m.program.types, inst.type); is_int_scalar_kind(kind) {
		emit_normalize_rax(e, kind)
	}
}

// enc_u64_to_float converts RAX (unsigned 64-bit) to XMM0 as f32/f64 using the
// same halve-and-double sequence as the direct emitter's emit_u64_to_float.
@(private)
enc_u64_to_float :: proc(s: ^M_Encoder, to_f32: bool) {
	e := &s.m.e
	done := enc_new_label(s)
	end := enc_new_label(s)
	test_r64_r64(e, .RAX, .RAX)
	enc_jcc(s, .GE, done)
	mov_r64_r64(e, .RCX, .RAX)
	mov_r64_imm64(e, .RDX, 1)
	and_r64_r64(e, .RCX, .RDX)
	shr_r64_imm8(e, .RAX, 1)
	or_r64_r64(e, .RAX, .RCX)
	if to_f32 {
		cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
		addss_xmm_xmm(e, .XMM0, .XMM0)
	} else {
		cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
		addsd_xmm_xmm(e, .XMM0, .XMM0)
	}
	enc_jmp(s, end)
	enc_bind(s, done)
	if to_f32 {
		cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
	} else {
		cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
	}
	enc_bind(s, end)
}
