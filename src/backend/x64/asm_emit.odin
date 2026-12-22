package x64

// Inline assembly code generation for `asm` procedures.
//
// An asm procedure body is opaque source text: a sequence of x86-64
// instructions whose operands may name the procedure's parameters, results,
// scratch registers and constraint-pinned registers. This file tokenizes that
// text, binds operand names to registers according to the asm constraint list,
// and encodes the instructions with the shared Emitter.
//
// The supported subset is the integer/address core of the ISA used by
// syscall, atomic, cpuid and rdtsc style code, plus the common SSE/AVX
// scalar and packed forms (float and #simd operands marshal through
// XMM/YMM registers) and the basic x87 memory/stack forms. Anything that
// cannot be encoded emits UD2 so unsupported code faults loudly instead of
// silently running the wrong instruction.

import "core:fmt"

import checked "../../checked"
import types "../../types"
import elf "../../object/elf"

// ---------------------------------------------------------------------------
// Operand model
// ---------------------------------------------------------------------------

@(private)
Asm_Op_Kind :: enum u8 {
	None,
	Reg,
	Imm,
	Mem,
	Label,
	// A procedure named as a call target (`call my_proc`).
	Proc,
}

@(private)
Asm_Operand :: struct {
	kind: Asm_Op_Kind,
	// Register operand (GPR, XMM or control register).
	reg: Reg,
	width: u8, // 1, 2, 4 or 8 bytes; 0 when unknown
	is_xmm: bool,
	xmm: Xmm,
	is_cr: bool,
	// x87 stack register st(i); `st` is the index.
	is_st: bool,
	st: u8,
	// Immediate operand.
	imm: i64,
	// Memory operand: [base + index*scale + disp], or RIP-relative to a
	// local label when rip_label is set.
	has_base: bool,
	base: Reg,
	has_index: bool,
	index: Reg,
	// The index term was negated ([base - index*scale + disp]); rewritten
	// through a scratch register at line emission (no SIB form exists).
	neg_index: bool,
	scale: u8,
	disp: i64,
	rip_label: string,
	// Branch/call target label.
	label: string,
	// Checked procedure index for a .Proc operand.
	proc_index: int,
}

@(private)
Asm_Binding :: struct {
	name: string,
	reg: Reg,
	width: u8,
	is_xmm: bool,
	xmm: Xmm,
	is_scratch: bool,
}

@(private)
Asm_Label :: struct {
	name: string,
	offset: int,
	bound: bool,
}

@(private)
Asm_Fixup :: struct {
	offset: int,
	label: string,
	addend: i32,
}

@(private)
Asm_State :: struct {
	p: ^Proc_Builder,
	e: ^Emitter,
	tt: ^types.Table,
	bindings: [dynamic]Asm_Binding,
	labels: [dynamic]Asm_Label,
	fixups: [dynamic]Asm_Fixup,
	// Compile-time constants named in the body, as immediate operands.
	consts: []checked.Asm_Const,
	// Procedures named as call targets in the body.
	call_targets: []checked.Asm_Call_Target,
	// A prefix standing alone on its own line (rep/lock/...) applies to
	// the next instruction line.
	pending_prefix: u8,
}

// ---------------------------------------------------------------------------
// Register names
// ---------------------------------------------------------------------------

@(private)
asm_gpr_from_name :: proc(name: string) -> (Reg, u8, bool) {
	n := name
	if len(n) > 0 && n[0] == '%' {
		n = n[1:]
	}
	switch n {
	case "rax": return .RAX, 8, true
	case "eax": return .RAX, 4, true
	case "ax":  return .RAX, 2, true
	case "al":  return .RAX, 1, true
	case "rcx": return .RCX, 8, true
	case "ecx": return .RCX, 4, true
	case "cx":  return .RCX, 2, true
	case "cl":  return .RCX, 1, true
	case "rdx": return .RDX, 8, true
	case "edx": return .RDX, 4, true
	case "dx":  return .RDX, 2, true
	case "dl":  return .RDX, 1, true
	case "rbx": return .RBX, 8, true
	case "ebx": return .RBX, 4, true
	case "bx":  return .RBX, 2, true
	case "bl":  return .RBX, 1, true
	case "rsp": return .RSP, 8, true
	case "esp": return .RSP, 4, true
	case "sp":  return .RSP, 2, true
	case "spl": return .RSP, 1, true
	case "rbp": return .RBP, 8, true
	case "ebp": return .RBP, 4, true
	case "bp":  return .RBP, 2, true
	case "bpl": return .RBP, 1, true
	case "rsi": return .RSI, 8, true
	case "esi": return .RSI, 4, true
	case "si":  return .RSI, 2, true
	case "sil": return .RSI, 1, true
	case "rdi": return .RDI, 8, true
	case "edi": return .RDI, 4, true
	case "di":  return .RDI, 2, true
	case "dil": return .RDI, 1, true
	case "r8":  return .R8, 8, true
	case "r8d": return .R8, 4, true
	case "r8w": return .R8, 2, true
	case "r8b": return .R8, 1, true
	case "r9":  return .R9, 8, true
	case "r9d": return .R9, 4, true
	case "r9w": return .R9, 2, true
	case "r9b": return .R9, 1, true
	case "r10": return .R10, 8, true
	case "r10d": return .R10, 4, true
	case "r10w": return .R10, 2, true
	case "r10b": return .R10, 1, true
	case "r11": return .R11, 8, true
	case "r11d": return .R11, 4, true
	case "r11w": return .R11, 2, true
	case "r11b": return .R11, 1, true
	case "r12": return .R12, 8, true
	case "r12d": return .R12, 4, true
	case "r12w": return .R12, 2, true
	case "r12b": return .R12, 1, true
	case "r13": return .R13, 8, true
	case "r13d": return .R13, 4, true
	case "r13w": return .R13, 2, true
	case "r13b": return .R13, 1, true
	case "r14": return .R14, 8, true
	case "r14d": return .R14, 4, true
	case "r14w": return .R14, 2, true
	case "r14b": return .R14, 1, true
	case "r15": return .R15, 8, true
	case "r15d": return .R15, 4, true
	case "r15w": return .R15, 2, true
	case "r15b": return .R15, 1, true
	}
	return .RAX, 0, false
}

@(private)
asm_simd_reg_from_name :: proc(name: string) -> (Xmm, u8, bool) {
	n := name
	if len(n) > 0 && n[0] == '%' {
		n = n[1:]
	}
	width: u8
	digits: string
	if len(n) >= 4 && n[0] == 'x' && n[1] == 'm' && n[2] == 'm' {
		width = 16
		digits = n[3:]
	} else if len(n) >= 4 && n[0] == 'y' && n[1] == 'm' && n[2] == 'm' {
		width = 32
		digits = n[3:]
	} else {
		return .XMM0, 0, false
	}
	v := 0
	for c in digits {
		if c < '0' || c > '9' {
			return .XMM0, 0, false
		}
		v = v * 10 + int(c - '0')
	}
	if v > 15 {
		return .XMM0, 0, false
	}
	return Xmm(v), width, true
}

@(private)
asm_xmm_from_name :: proc(name: string) -> (Xmm, bool) {
	x, _, ok := asm_simd_reg_from_name(name)
	return x, ok
}

@(private)
asm_st_from_name :: proc(name: string) -> (u8, bool) {
	n := name
	if len(n) > 0 && n[0] == '%' {
		n = n[1:]
	}
	if len(n) < 2 || n[0] != 's' || n[1] != 't' {
		return 0, false
	}
	if len(n) == 2 {
		return 0, true
	}
	rest := n[2:]
	if len(rest) == 1 && rest[0] >= '0' && rest[0] <= '7' {
		return rest[0] - '0', true
	}
	if len(rest) == 3 && rest[0] == '(' && rest[2] == ')' && rest[1] >= '0' && rest[1] <= '7' {
		return rest[1] - '0', true
	}
	return 0, false
}

@(private)
asm_cr_from_name :: proc(name: string) -> (u8, bool) {
	n := name
	if len(n) > 0 && n[0] == '%' {
		n = n[1:]
	}
	if len(n) < 3 || n[0] != 'c' || n[1] != 'r' {
		return 0, false
	}
	v := 0
	for c in n[2:] {
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + int(c - '0')
	}
	if v > 15 {
		return 0, false
	}
	return u8(v), true
}

// ---------------------------------------------------------------------------
// Binding lookup
// ---------------------------------------------------------------------------

@(private)
asm_find_binding :: proc(s: ^Asm_State, name: string) -> (Asm_Binding, bool) {
	for b in s.bindings {
		if b.name == name {
			return b, true
		}
	}
	return {}, false
}

@(private)
asm_set_binding :: proc(s: ^Asm_State, b: Asm_Binding) {
	for &x in s.bindings {
		if x.name == b.name {
			x = b
			return
		}
	}
	append(&s.bindings, b)
}

@(private)
asm_condition_from_name :: proc(name: string) -> (Condition, bool) {
	switch name {
	case "o":   return .O, true
	case "no":  return .NO, true
	case "b", "c", "nae": return .B, true
	case "ae", "nb", "nc": return .AE, true
	case "e", "z": return .E, true
	case "ne", "nz": return .NE, true
	case "be", "na": return .BE, true
	case "a", "nbe": return .A, true
	case "s":   return .S, true
	case "ns":  return .NS, true
	case "p", "pe": return .P, true
	case "np", "po": return .NP, true
	case "l", "nge": return .L, true
	case "ge", "nl": return .GE, true
	case "le", "ng": return .LE, true
	case "g", "nle": return .G, true
	}
	return .E, false
}

// ---------------------------------------------------------------------------
// Encoding primitives
// ---------------------------------------------------------------------------

@(private)
asm_put :: proc(e: ^Emitter, bytes: ..u8) {
	// An asm template owns its instruction stream: drop the value cache (it
	// can write any register or frame slot).
	peep_cache_clear(e)
	for b in bytes {
		code_u8(&e.code, b)
	}
}

@(private)
asm_rex :: proc(s: ^Asm_State, w: bool, r: bool, x: bool, b: bool, force: bool) {
	if !(w || r || x || b || force) {
		return
	}
	rex := u8(0x40)
	if w { rex |= 0x08 }
	if r { rex |= 0x04 }
	if x { rex |= 0x02 }
	if b { rex |= 0x01 }
	code_u8(&s.e.code, rex)
}

// asm_emit_rm emits `opcode` followed by a ModRM operand for `rm` (register or
// memory), with `reg_field` in ModRM.reg. The width selects the operand-size
// prefix and REX.W.
@(private)
asm_emit_rm :: proc(s: ^Asm_State, width: u8, reg_field: u8, rm: Asm_Operand, opcode: ..u8) {
	e := s.e
	if width == 2 {
		code_u8(&e.code, 0x66)
	}
	rex_r := (reg_field & 0x08) != 0
	rex_x := false
	rex_b := false
	if rm.kind == .Reg {
		rex_b = (u8(rm.reg) & 0x08) != 0
	} else if rm.kind == .Mem {
		if rm.has_base { rex_b = (u8(rm.base) & 0x08) != 0 }
		if rm.has_index { rex_x = (u8(rm.index) & 0x08) != 0 }
	}
	force := width == 1 // 8-bit operands always get REX for spl/bpl/sil/dil
	asm_rex(s, width == 8, rex_r, rex_x, rex_b, force)
	for b in opcode {
		code_u8(&e.code, b)
	}
	if rm.kind == .Reg {
		code_u8(&e.code, 0xC0 | ((reg_field & 0x07) << 3) | (u8(rm.reg) & 0x07))
	} else {
		asm_emit_mem(s, reg_field, rm)
	}
}

@(private)
asm_emit_mem :: proc(s: ^Asm_State, reg_field: u8, mem: Asm_Operand) {
	e := s.e
	if mem.rip_label != "" {
		code_u8(&e.code, ((reg_field & 0x07) << 3) | 0x05) // mod=00 rm=101
		off := len(e.code)
		emit_u32(e, u32(i32(mem.disp)))
		append(&s.fixups, Asm_Fixup{offset = off, label = mem.rip_label, addend = i32(mem.disp)})
		return
	}
	disp := mem.disp
	has_base := mem.has_base
	has_index := mem.has_index
	if !has_base && !has_index {
		// Absolute [disp32] through a SIB (mod=00 rm=101 is RIP-relative).
		code_u8(&e.code, ((reg_field & 0x07) << 3) | 0x04)
		code_u8(&e.code, 0x25) // no index, no base
		emit_u32(e, u32(i32(disp)))
		return
	}
	mod: u8
	if has_base {
		base_low := u8(mem.base) & 0x07
		if disp == 0 && base_low != 5 {
			mod = 0
		} else if disp >= -128 && disp <= 127 {
			mod = 1
		} else {
			mod = 2
		}
	}
	need_sib := has_index || (has_base && (u8(mem.base) & 0x07) == 4)
	if !has_base {
		need_sib = true
	}
	rm: u8 = 4 if need_sib else (u8(mem.base) & 0x07)
	code_u8(&e.code, (mod << 6) | ((reg_field & 0x07) << 3) | rm)
	if need_sib {
		scale_bits := u8(0)
		switch mem.scale {
		case 0, 1: scale_bits = 0
		case 2:   scale_bits = 1
		case 4:   scale_bits = 2
		case 8:   scale_bits = 3
		}
		index: u8 = has_index ? (u8(mem.index) & 0x07) : 4
		base_field: u8 = has_base ? (u8(mem.base) & 0x07) : 5
		code_u8(&e.code, (scale_bits << 6) | (index << 3) | base_field)
	}
	if mod == 1 {
		code_u8(&e.code, u8(i8(disp)))
	} else if mod == 2 || (mod == 0 && (!has_base || (u8(mem.base) & 0x07) == 5)) {
		emit_u32(e, u32(i32(disp)))
	}
}

// asm_rm_reg_num returns the hardware number of a register operand, whether
// it names a GPR or an XMM/YMM register.
@(private)
asm_rm_reg_num :: proc(op: Asm_Operand) -> u8 {
	if op.is_xmm {
		return u8(op.xmm)
	}
	return u8(op.reg)
}

// asm_emit_sse_rm emits a legacy SSE instruction: optional mandatory prefix,
// REX (R from `reg_field`, X/B from the r/m operand), opcode bytes, then the
// ModRM/SIB/displacement for `rm`. `reg_field` is a hardware register number
// (GPR or XMM); `wide` sets REX.W.
@(private)
asm_emit_sse_rm :: proc(s: ^Asm_State, prefix: u8, reg_field: u8, rm: Asm_Operand, wide: bool, opcode: ..u8) {
	e := s.e
	if prefix != 0 {
		code_u8(&e.code, prefix)
	}
	rex_r := (reg_field & 0x08) != 0
	rex_x := false
	rex_b := false
	if rm.kind == .Reg {
		rex_b = (asm_rm_reg_num(rm) & 0x08) != 0
	} else if rm.kind == .Mem {
		if rm.has_base { rex_b = (u8(rm.base) & 0x08) != 0 }
		if rm.has_index { rex_x = (u8(rm.index) & 0x08) != 0 }
	}
	asm_rex(s, wide, rex_r, rex_x, rex_b, false)
	for b in opcode {
		code_u8(&e.code, b)
	}
	if rm.kind == .Reg {
		code_u8(&e.code, 0xC0 | ((reg_field & 0x07) << 3) | (asm_rm_reg_num(rm) & 0x07))
	} else {
		asm_emit_mem(s, reg_field, rm)
	}
}

@(private)
asm_emit_sse_rm_imm :: proc(s: ^Asm_State, prefix: u8, reg_field: u8, rm: Asm_Operand, wide: bool, imm: u8, opcode: ..u8) {
	asm_emit_sse_rm(s, prefix, reg_field, rm, wide, ..opcode)
	code_u8(&s.e.code, imm)
}

// asm_emit_vex_rm emits a 3-byte-VEX instruction. `vex_map` is the opcode-map
// selector (1 = 0F, 2 = 0F38, 3 = 0F3A), `pp` the mandatory-prefix selector
// (0 none, 1 66, 2 F3, 3 F2). `dst` is the ModRM.reg operand; for three-
// operand forms `src1` goes in VEX.vvvv, otherwise vvvv is all ones.
@(private)
asm_emit_vex_rm :: proc(s: ^Asm_State, vex_map: u8, w: bool, l: bool, pp: u8, dst: Xmm, src1: Xmm, has_src1: bool, rm: Asm_Operand, opcode: ..u8) {
	e := s.e
	r_bit := (u8(dst) >> 3) & 1
	x_bit: u8 = 0
	b_bit: u8 = 0
	if rm.kind == .Reg {
		b_bit = (asm_rm_reg_num(rm) >> 3) & 1
	} else if rm.kind == .Mem {
		if rm.has_index { x_bit = (u8(rm.index) >> 3) & 1 }
		if rm.has_base { b_bit = (u8(rm.base) >> 3) & 1 }
	}
	byte2 := ((1 - r_bit) << 7) | ((1 - x_bit) << 6) | ((1 - b_bit) << 5) | (vex_map & 3)
	vvvv: u8 = 0x0F
	if has_src1 {
		vvvv = (~u8(src1)) & 0x0F
	}
	byte3 := (u8(1 if w else 0) << 7) | (vvvv << 3) | (u8(1 if l else 0) << 2) | (pp & 3)
	asm_put(e, 0xC4, byte2, byte3)
	for b in opcode {
		code_u8(&e.code, b)
	}
	if rm.kind == .Reg {
		code_u8(&e.code, 0xC0 | ((u8(dst) & 7) << 3) | (asm_rm_reg_num(rm) & 0x07))
	} else {
		asm_emit_mem(s, u8(dst), rm)
	}
}

@(private)
asm_emit_vex_rm_imm :: proc(s: ^Asm_State, vex_map: u8, w: bool, l: bool, pp: u8, dst: Xmm, src1: Xmm, has_src1: bool, rm: Asm_Operand, imm: u8, opcode: ..u8) {
	asm_emit_vex_rm(s, vex_map, w, l, pp, dst, src1, has_src1, rm, ..opcode)
	code_u8(&s.e.code, imm)
}

@(private)
asm_emit_imm :: proc(e: ^Emitter, width: u8, imm: i64) {
	if width == 1 {
		code_u8(&e.code, u8(imm))
	} else if width == 2 {
		code_u8(&e.code, u8(imm)); code_u8(&e.code, u8(u16(imm) >> 8))
	} else {
		emit_u32(e, u32(imm))
	}
}

@(private)
asm_pick_width :: proc(ops: []Asm_Operand) -> u8 {
	for op in ops {
		if op.width != 0 {
			return op.width
		}
	}
	return 8
}

@(private)
asm_is_rm :: proc(op: Asm_Operand) -> bool {
	return op.kind == .Reg || op.kind == .Mem
}

@(private)
asm_fail :: proc(s: ^Asm_State) {
	// Unsupported instruction or operand: fault loudly at run time.
	asm_put(s.e, 0x0F, 0x0B)
}

// ---------------------------------------------------------------------------
// Common instruction shapes
// ---------------------------------------------------------------------------

@(private)
Asm_Alu :: struct {
	rr: u8, // r/m <- r, 8-bit base opcode
	mr: u8, // r <- r/m, 8-bit base opcode
	ext: u8, // group 1 extension
}

@(private)
asm_alu_info :: proc(mnemonic: string) -> (Asm_Alu, bool) {
	switch mnemonic {
	case "add": return Asm_Alu{rr = 0x00, mr = 0x02, ext = 0}, true
	case "or":  return Asm_Alu{rr = 0x08, mr = 0x0A, ext = 1}, true
	case "adc": return Asm_Alu{rr = 0x10, mr = 0x12, ext = 2}, true
	case "sbb": return Asm_Alu{rr = 0x18, mr = 0x1A, ext = 3}, true
	case "and": return Asm_Alu{rr = 0x20, mr = 0x22, ext = 4}, true
	case "sub": return Asm_Alu{rr = 0x28, mr = 0x2A, ext = 5}, true
	case "xor": return Asm_Alu{rr = 0x30, mr = 0x32, ext = 6}, true
	case "cmp": return Asm_Alu{rr = 0x38, mr = 0x3A, ext = 7}, true
	}
	return {}, false
}

// asm_imm_out_of_range reports an immediate that does not fit the field of
// the encoding form (already matched by the operand shapes). The module is
// marked invalid so no binary is produced from the aborted encoding.
@(private)
asm_imm_out_of_range :: proc(s: ^Asm_State, mnemonic: string, operand_index, bits: int, imm: i64) {
	mag := u64(imm)
	if imm < 0 {
		mag = u64(0) - mag
	}
	nbits := 1
	for v := mag; v > 1; v >>= 1 {
		nbits += 1
	}
	if imm < 0 {
		nbits += 1
	}
	fmt.eprintfln("error: '%s' operand-%d is a %d-bit immediate value, but the value %d does not fit in the %d-bit immediate this form encodes", mnemonic, operand_index, nbits, imm, bits)
	s.p.m.asm_error = true
}

// asm_emit_binop handles the two-operand integer forms shared by mov and the
// ALU group. `width` is the operand size in bytes.
@(private)
asm_emit_alu :: proc(s: ^Asm_State, mnemonic: string, info: Asm_Alu, dst, src: Asm_Operand) {
	width := asm_pick_width([]Asm_Operand{dst, src})
	w8 := u8(0) if width == 1 else u8(1)
	if dst.kind == .Reg && asm_is_rm(src) {
		if src.kind == .Reg {
			asm_emit_rm(s, width, u8(src.reg), dst, info.rr + w8)
		} else {
			asm_emit_rm(s, width, u8(dst.reg), src, info.mr + w8)
		}
	} else if dst.kind == .Mem && src.kind == .Reg {
		asm_emit_rm(s, width, u8(src.reg), dst, info.rr + w8)
	} else if asm_is_rm(dst) && src.kind == .Imm {
		asm_emit_alu_imm(s, mnemonic, info.ext, dst, src.imm, width, false)
	} else {
		asm_fail(s)
	}
}

@(private)
asm_emit_alu_imm :: proc(s: ^Asm_State, mnemonic: string, ext: u8, dst: Asm_Operand, imm: i64, width: u8, is_test: bool) {
	e := s.e
	if width == 8 && !(imm >= -2147483648 && imm <= 2147483647) {
		// The immediate forms sign-extend imm32: a wider value has no
		// encoding for this form.
		asm_imm_out_of_range(s, mnemonic, 1, 32, imm)
		asm_fail(s)
		return
	}
	if width == 4 && !(imm >= -2147483648 && imm <= 4294967295) {
		asm_imm_out_of_range(s, mnemonic, 1, 32, imm)
		asm_fail(s)
		return
	}
	op_imm8 := u8(0x83)
	op_imm := u8(0x81)
	op_8_imm8 := u8(0x80)
	if is_test {
		op_imm8 = 0xF7
		op_imm = 0xF7
		op_8_imm8 = 0xF6
	}
	if width == 1 {
		asm_emit_rm(s, width, ext, dst, op_8_imm8)
		asm_emit_imm(e, width, imm)
	} else if imm >= -128 && imm <= 127 && !is_test {
		asm_emit_rm(s, width, ext, dst, op_imm8)
		asm_emit_imm(e, 1, imm)
	} else {
		asm_emit_rm(s, width, ext, dst, op_imm)
		asm_emit_imm(e, 2 if width == 2 else 4, imm)
	}
}


@(private)
asm_emit_unary :: proc(s: ^Asm_State, ext: u8, op: Asm_Operand) {
	width := op.width if op.width != 0 else u8(8)
	asm_emit_rm(s, width, ext, op, 0xF6 + (1 if width != 1 else 0))
}

@(private)
asm_emit_shift :: proc(s: ^Asm_State, mnemonic: string, ext: u8, op: Asm_Operand, count: Asm_Operand) {
	width := op.width if op.width != 0 else u8(8)
	rex_op := u8(0xD0) + (1 if width != 1 else 0)
	rex_op_cl := u8(0xD2) + (1 if width != 1 else 0)
	rex_op_imm := u8(0xC0) + (1 if width != 1 else 0)
	if count.kind == .Imm {
		if !(count.imm >= 0 && count.imm <= 255) {
			asm_imm_out_of_range(s, mnemonic, 1, 8, count.imm)
			asm_fail(s)
			return
		}
		if count.imm == 1 {
			asm_emit_rm(s, width, ext, op, rex_op)
		} else {
			asm_emit_rm(s, width, ext, op, rex_op_imm)
			code_u8(&s.e.code, u8(count.imm))
		}
	} else if count.kind == .Reg && count.reg == .RCX {
		asm_emit_rm(s, width, ext, op, rex_op_cl)
	} else {
		asm_fail(s)
	}
}

// ---------------------------------------------------------------------------
// Operand text parsing
// ---------------------------------------------------------------------------

@(private)
asm_trim :: proc(s: string) -> string {
	i := 0
	j := len(s)
	for i < j && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n') {
		i += 1
	}
	for j > i && (s[j - 1] == ' ' || s[j - 1] == '\t' || s[j - 1] == '\r' || s[j - 1] == '\n') {
		j -= 1
	}
	return s[i:j]
}

@(private)
asm_parse_uint :: proc(text: string, base: u64) -> (u64, bool) {
	if len(text) == 0 {
		return 0, false
	}
	v: u64 = 0
	for c in text {
		d: u64
		switch {
		case c >= '0' && c <= '9': d = u64(c - '0')
		case c >= 'a' && c <= 'f': d = u64(c - 'a' + 10)
		case c >= 'A' && c <= 'F': d = u64(c - 'A' + 10)
		case: return 0, false
		}
		if d >= base {
			return 0, false
		}
		v = v * base + d
	}
	return v, true
}

// asm_parse_number parses decimal, 0x, 0b and 0o literals with an optional sign.
@(private)
asm_parse_number :: proc(text: string) -> (i64, bool) {
	t := asm_trim(text)
	if len(t) == 0 {
		return 0, false
	}
	neg := false
	i := 0
	if t[0] == '-' {
		neg = true
		i = 1
	} else if t[0] == '+' {
		i = 1
	}
	if i >= len(t) {
		return 0, false
	}
	v: u64
	ok: bool
	if i + 2 <= len(t) && t[i] == '0' && (t[i + 1] == 'x' || t[i + 1] == 'X') {
		v, ok = asm_parse_uint(t[i + 2:], 16)
	} else if i + 2 <= len(t) && t[i] == '0' && (t[i + 1] == 'b' || t[i + 1] == 'B') {
		v, ok = asm_parse_uint(t[i + 2:], 2)
	} else if i + 2 <= len(t) && t[i] == '0' && (t[i + 1] == 'o' || t[i + 1] == 'O') {
		v, ok = asm_parse_uint(t[i + 2:], 8)
	} else {
		v, ok = asm_parse_uint(t[i:], 10)
	}
	if !ok {
		return 0, false
	}
	iv := i64(v)
	if neg {
		iv = -iv
	}
	return iv, true
}

// asm_parse_char parses a single-character literal such as 'a'.
@(private)
asm_parse_char :: proc(text: string) -> (i64, bool) {
	if len(text) < 3 || text[0] != '\'' {
		return 0, false
	}
	if text[1] == '\\' {
		if len(text) < 4 || text[len(text) - 1] != '\'' {
			return 0, false
		}
		switch text[2] {
		case 'n': return i64('\n'), true
		case 'r': return i64('\r'), true
		case 't': return i64('\t'), true
		case '0': return 0, true
		case '\\': return i64('\\'), true
		case '\'': return i64('\''), true
		}
		return 0, false
	}
	if text[2] != '\'' {
		return 0, false
	}
	return i64(text[1]), true
}

@(private)
asm_width_from_type_name :: proc(name: string) -> u8 {
	switch name {
	case "u8", "i8", "bool", "b8": return 1
	case "u16", "i16", "f16": return 2
	case "u32", "i32", "f32": return 4
	case "u64", "i64", "f64", "int", "uint", "uintptr", "rawptr", "ptr": return 8
	}
	return 0
}

// asm_parse_register_operand resolves a register spelling (with or without %).
@(private)
asm_parse_register_operand :: proc(text: string) -> (Asm_Operand, bool) {
	if r, w, ok := asm_gpr_from_name(text); ok {
		return Asm_Operand{kind = .Reg, reg = r, width = w}, true
	}
	if x, w, ok := asm_simd_reg_from_name(text); ok {
		return Asm_Operand{kind = .Reg, is_xmm = true, xmm = x, width = w}, true
	}
	if st, ok := asm_st_from_name(text); ok {
		return Asm_Operand{kind = .Reg, is_st = true, st = st}, true
	}
	if cr, ok := asm_cr_from_name(text); ok {
		return Asm_Operand{kind = .Reg, is_cr = true, reg = Reg(cr), width = 8}, true
	}
	return {}, false
}

// asm_parse_operand turns one operand token into an operand. Named operands
// (parameters, results, scratch and pinned registers) resolve through the
// bindings table; `$name` is accepted as an explicit template placeholder.
// `$name` is an odinc extension (the official grammar only accepts the bare
// name); parser2 accepts the `$` spelling too so both frontends agree.
@(private)
asm_parse_operand :: proc(s: ^Asm_State, text_in: string) -> Asm_Operand {
	text := asm_trim(text_in)
	if len(text) == 0 {
		return {}
	}
	if text[0] == '[' {
		return asm_parse_memory(s, text)
	}
	if text[0] == '.' {
		return Asm_Operand{kind = .Label, label = text}
	}
	if text[0] == '%' {
		if op, ok := asm_parse_register_operand(text); ok {
			return op
		}
		return {}
	}
	if b, ok := asm_find_binding(s, text); ok {
		return asm_binding_operand(b)
	}
	if op, ok := asm_parse_register_operand(text); ok {
		return op
	}
	if v, ok := asm_parse_number(text); ok {
		return Asm_Operand{kind = .Imm, imm = v}
	}
	if v, ok := asm_parse_char(text); ok {
		return Asm_Operand{kind = .Imm, imm = v}
	}
	for ac in s.consts {
		if ac.name == text {
			return Asm_Operand{kind = .Imm, imm = ac.value}
		}
	}
	// A procedure named as a call target, resolved by the checker.
	for ct in s.call_targets {
		if ct.name == text {
			return Asm_Operand{kind = .Proc, proc_index = ct.proc_index}
		}
	}
	return {}
}

@(private)
asm_binding_operand :: proc(b: Asm_Binding) -> Asm_Operand {
	if b.is_xmm {
		return Asm_Operand{kind = .Reg, is_xmm = true, xmm = b.xmm, width = b.width}
	}
	return Asm_Operand{kind = .Reg, reg = b.reg, width = b.width}
}

// asm_parse_memory parses `[base + index*scale + disp]` and the optional
// `:type` width suffix.
@(private)
asm_parse_memory :: proc(s: ^Asm_State, text: string) -> Asm_Operand {
	close := -1
	depth := 0
	for i in 0 ..< len(text) {
		if text[i] == '[' {
			depth += 1
		} else if text[i] == ']' {
			depth -= 1
			if depth == 0 {
				close = i
				break
			}
		}
	}
	if close < 0 {
		return {}
	}
	inner := text[1:close]
	mem := Asm_Operand{kind = .Mem, scale = 1}
	rest := asm_trim(text[close + 1:])
	if len(rest) > 0 && rest[0] == ':' {
		mem.width = asm_width_from_type_name(rest[1:])
	}

	// Split on top-level + and -.
	term_start := 0
	sign: i64 = 1
	i := 0
	for i <= len(inner) {
		is_sep := i < len(inner) && (inner[i] == '+' || inner[i] == '-')
		if i == len(inner) || is_sep {
			term := asm_trim(inner[term_start:i])
			if len(term) > 0 {
				if !asm_parse_mem_term(s, &mem, term, sign) {
					return {}
				}
			}
			if is_sep {
				sign = 1 if inner[i] == '+' else -1
				term_start = i + 1
			}
		}
		i += 1
	}
	return mem
}

@(private)
asm_parse_mem_term :: proc(s: ^Asm_State, mem: ^Asm_Operand, term: string, sign: i64) -> bool {
	// Split the term on top-level '*'.
	factors: [3]string
	nf := 0
	start := 0
	for i in 0 ..< len(term) {
		if term[i] == '*' && nf < 2 {
			factors[nf] = asm_trim(term[start:i])
			nf += 1
			start = i + 1
		}
	}
	factors[nf] = asm_trim(term[start:])
	nf += 1

	if nf == 1 {
		f := factors[0]
		if op := asm_parse_operand(s, f); op.kind != .None {
			switch op.kind {
			case .Imm:
				mem.disp += sign * op.imm
				return true
			case .Reg:
				if sign < 0 {
					// Negative index term ([base - index + disp]): no SIB
					// form exists, so record it and let line emission
					// rewrite it through a negated scratch copy.
					if mem.has_index || mem.neg_index {
						return false
					}
					mem.index = op.reg
					mem.has_index = true
					mem.neg_index = true
					mem.scale = 1
					return true
				}
				if !mem.has_base {
					mem.base = op.reg
					mem.has_base = true
				} else if !mem.has_index {
					mem.index = op.reg
					mem.has_index = true
					mem.scale = 1
				} else {
					return false
				}
				return true
			case .Label:
				if sign < 0 {
					return false
				}
				mem.rip_label = op.label
				return true
			case .Proc:
				// A procedure address is not a displacement.
				return false
			case .None, .Mem:
				return false
			}
		}
		return false
	}
	if nf == 2 {
		// register * scale
		a := asm_parse_operand(s, factors[0])
		b := asm_parse_operand(s, factors[1])
		if a.kind == .None || b.kind == .None {
			return false
		}
		reg: Asm_Operand
		imm: Asm_Operand
		if a.kind == .Reg && b.kind == .Imm {
			reg = a
			imm = b
		} else if b.kind == .Reg && a.kind == .Imm {
			reg = b
			imm = a
		} else {
			return false
		}
		if mem.has_index {
			return false
		}
		scale := imm.imm
		if scale != 1 && scale != 2 && scale != 4 && scale != 8 {
			return false
		}
		mem.index = reg.reg
		mem.has_index = true
		mem.neg_index = sign < 0
		mem.scale = u8(scale)
		return true
	}
	return false
}

// ---------------------------------------------------------------------------
// SSE / AVX / x87 dispatch
// ---------------------------------------------------------------------------

@(private)
asm_is_xmm_reg :: proc(op: Asm_Operand) -> bool {
	return op.kind == .Reg && op.is_xmm
}

@(private)
asm_is_xmm_rm :: proc(op: Asm_Operand) -> bool {
	return (op.kind == .Reg && op.is_xmm) || op.kind == .Mem
}

@(private)
asm_is_gp_reg :: proc(op: Asm_Operand) -> bool {
	return op.kind == .Reg && !op.is_xmm && !op.is_cr && !op.is_st
}

@(private)
asm_is_256 :: proc(ops: []Asm_Operand) -> bool {
	for op in ops {
		if op.width == 32 {
			return true
		}
	}
	return false
}

// Legacy packed-integer opcode (0F map, 66 prefix) by mnemonic, shared by the
// SSE2 and VEX (leading 'v') forms.
@(private)
asm_packed_int_opcode :: proc(mnemonic: string) -> (u8, bool) {
	switch mnemonic {
	case "paddb": return 0xFC, true
	case "paddw": return 0xFD, true
	case "paddd": return 0xFE, true
	case "paddq": return 0xD4, true
	case "psubb": return 0xF8, true
	case "psubw": return 0xF9, true
	case "psubd": return 0xFA, true
	case "psubq": return 0xFB, true
	case "pand":  return 0xDB, true
	case "pandn": return 0xDF, true
	case "por":   return 0xEB, true
	case "pxor":  return 0xEF, true
	case "pcmpeqb": return 0x74, true
	case "pcmpeqw": return 0x75, true
	case "pcmpeqd": return 0x76, true
	case "pcmpgtb": return 0x64, true
	case "pcmpgtw": return 0x65, true
	case "pcmpgtd": return 0x66, true
	}
	return 0, false
}

// asm_dispatch_simd handles SSE/AVX/x87 mnemonics; returns false when the
// mnemonic is not one of them (the caller then falls through to the integer
// dispatch). A recognized mnemonic with bad operands emits UD2.
@(private)
asm_dispatch_simd :: proc(s: ^Asm_State, mnemonic: string, ops: []Asm_Operand) -> bool {
	// x87 zero-operand stack forms and constants.
	if len(ops) == 0 {
		switch mnemonic {
		case "faddp":  asm_put(s.e, 0xDE, 0xC1); return true
		case "fmulp":  asm_put(s.e, 0xDE, 0xC9); return true
		case "fsubrp": asm_put(s.e, 0xDE, 0xE1); return true
		case "fsubp":  asm_put(s.e, 0xDE, 0xE9); return true
		case "fdivrp": asm_put(s.e, 0xDE, 0xF1); return true
		case "fdivp":  asm_put(s.e, 0xDE, 0xF9); return true
		case "fld1":   asm_put(s.e, 0xD9, 0xE8); return true
		case "fldl2t": asm_put(s.e, 0xD9, 0xE9); return true
		case "fldl2e": asm_put(s.e, 0xD9, 0xEA); return true
		case "fldpi":  asm_put(s.e, 0xD9, 0xEB); return true
		case "fldlg2": asm_put(s.e, 0xD9, 0xEC); return true
		case "fldln2": asm_put(s.e, 0xD9, 0xED); return true
		case "fldz":   asm_put(s.e, 0xD9, 0xEE); return true
		case "fyl2x":  asm_put(s.e, 0xD9, 0xE1); return true
		case "f2xm1":  asm_put(s.e, 0xD9, 0xF0); return true
		case "fprem":  asm_put(s.e, 0xD9, 0xF8); return true
		case "fincstp": asm_put(s.e, 0xD9, 0xF7); return true
		case "fdecstp": asm_put(s.e, 0xD9, 0xF6); return true
		case "fnop": asm_put(s.e, 0xD9, 0xD0); return true
		case "finit", "fninit": asm_put(s.e, 0xDB, 0xE3); return true
		case "vzeroupper": asm_put(s.e, 0xC5, 0xF8, 0x77); return true
		case "vzeroall": asm_put(s.e, 0xC5, 0xFC, 0x77); return true
		case "emms": asm_put(s.e, 0x0F, 0x77); return true
		}
		return false
	}

	// x87 forms.
	{
		x87_mem_op: u8 = 0
		x87_mem_ext: u8 = 0
		is_x87 := true
		switch mnemonic {
		case "fld":    x87_mem_op, x87_mem_ext = 0xD9, 0
		case "fstp":   x87_mem_op, x87_mem_ext = 0xD9, 3
		case "fst":    x87_mem_op, x87_mem_ext = 0xD9, 2
		case "fild":   x87_mem_op, x87_mem_ext = 0xDB, 0
		case "fistp":  x87_mem_op, x87_mem_ext = 0xDB, 3
		case "fist":   x87_mem_op, x87_mem_ext = 0xDB, 2
		case "fadd":   x87_mem_op, x87_mem_ext = 0xD8, 0
		case "fmul":   x87_mem_op, x87_mem_ext = 0xD8, 1
		case "fcom":   x87_mem_op, x87_mem_ext = 0xD8, 2
		case "fcomp":  x87_mem_op, x87_mem_ext = 0xD8, 3
		case "fsub":   x87_mem_op, x87_mem_ext = 0xD8, 4
		case "fsubr":  x87_mem_op, x87_mem_ext = 0xD8, 5
		case "fdiv":   x87_mem_op, x87_mem_ext = 0xD8, 6
		case "fdivr":  x87_mem_op, x87_mem_ext = 0xD8, 7
		case: is_x87 = false
		}
		if is_x87 {
			if len(ops) == 2 && ops[0].kind == .Reg && ops[0].is_st && ops[1].kind == .Reg && ops[1].is_st && ops[1].st == 0 && x87_mem_op == 0xD8 {
				asm_put(s.e, 0xDC, 0xC0 | (x87_mem_ext << 3) | ops[0].st)
				return true
			}
			if len(ops) != 1 { asm_fail(s); return true }
			op := ops[0]
			if op.kind == .Reg && op.is_st {
				// Register-stack forms (D8/DC/DE/D9/DD with mod=11).
				switch mnemonic {
				case "fld":  asm_put(s.e, 0xD9, 0xC0 | op.st)
				case "fstp": asm_put(s.e, 0xDD, 0xD8 | op.st)
				case "fst":  asm_put(s.e, 0xDD, 0xD0 | op.st)
				case "fadd": asm_put(s.e, 0xD8, 0xC0 | op.st)
				case "fmul": asm_put(s.e, 0xD8, 0xC8 | op.st)
				case "fcom": asm_put(s.e, 0xD8, 0xD0 | op.st)
				case "fcomp": asm_put(s.e, 0xD8, 0xD8 | op.st)
				case "fsub": asm_put(s.e, 0xD8, 0xE0 | op.st)
				case "fsubr": asm_put(s.e, 0xD8, 0xE8 | op.st)
				case "fdiv": asm_put(s.e, 0xD8, 0xF0 | op.st)
				case "fdivr": asm_put(s.e, 0xD8, 0xF8 | op.st)
				case: asm_fail(s)
				}
				return true
			}
			if op.kind != .Mem { asm_fail(s); return true }
			w := op.width
			base := x87_mem_op
			ext := x87_mem_ext
			switch mnemonic {
			case "fld", "fstp", "fst":
				if w == 4 {
					base = 0xD9
				} else if w == 10 {
					base = 0xDB
					ext = 5 if mnemonic == "fld" else (7 if mnemonic == "fstp" else 6)
				} else {
					base = 0xDD
				}
			case "fild", "fistp", "fist":
				if w == 2 {
					base = 0xDF
					ext = 0 if mnemonic == "fild" else (3 if mnemonic == "fistp" else 2)
				} else if w == 8 {
					base = 0xDF
					ext = 5 if mnemonic == "fild" else (7 if mnemonic == "fistp" else 6)
				} else {
					base = 0xDB
				}
			case "fadd", "fmul", "fcom", "fcomp", "fsub", "fsubr", "fdiv", "fdivr":
				base = 0xDC if w == 8 else 0xD8
			}
			asm_emit_sse_rm(s, 0, ext, op, false, base)
			return true
		}
		// *p stack forms with an explicit st(i), and misc st(i) forms.
		st_ext: u8 = 0
		st_map: u8 = 0
		switch mnemonic {
		case "faddp":  st_map, st_ext = 0xDE, 0
		case "fmulp":  st_map, st_ext = 0xDE, 1
		case "fsubrp": st_map, st_ext = 0xDE, 4
		case "fsubp":  st_map, st_ext = 0xDE, 5
		case "fdivrp": st_map, st_ext = 0xDE, 6
		case "fdivp":  st_map, st_ext = 0xDE, 7
		case "fxch":   st_map, st_ext = 0xD9, 1
		case "ffree":  st_map, st_ext = 0xDD, 0
		case "fucomip": st_map, st_ext = 0xDF, 5
		case "fcomip": st_map, st_ext = 0xDF, 6
		}
		if st_map != 0 {
			if len(ops) == 1 && ops[0].kind == .Reg && ops[0].is_st {
				asm_put(s.e, st_map, 0xC0 | (st_ext << 3) | ops[0].st)
			} else if len(ops) == 2 && ops[0].kind == .Reg && ops[0].is_st && ops[1].kind == .Reg && ops[1].is_st && ops[1].st == 0 {
				asm_put(s.e, st_map, 0xC0 | (st_ext << 3) | ops[0].st)
			} else {
				asm_fail(s)
			}
			return true
		}
		if mnemonic == "fadd" || mnemonic == "fmul" || mnemonic == "fsub" || mnemonic == "fsubr" || mnemonic == "fdiv" || mnemonic == "fdivr" {
			// Two-operand st(i), st forms (DC map).
			if len(ops) == 2 && ops[0].is_st && ops[1].is_st && ops[1].st == 0 {
				ext2: u8 = 0
				switch mnemonic {
				case "fadd": ext2 = 0
				case "fmul": ext2 = 1
				case "fsub": ext2 = 4
				case "fsubr": ext2 = 5
				case "fdiv": ext2 = 6
				case "fdivr": ext2 = 7
				}
				asm_put(s.e, 0xDC, 0xC0 | (ext2 << 3) | ops[0].st)
				return true
			}
		}
	}

	// VEX forms (leading 'v'): three-operand FP arithmetic, packed-integer
	// arithmetic, two-operand moves/sqrt and scalar move merges.
	if len(mnemonic) > 1 && mnemonic[0] == 'v' {
		rest := mnemonic[1:]
		// Moves: vmovaps/vm ovupd/... and vmovss/vmovsd (2- or 3-operand).
		move_load: u8 = 0
		move_store: u8 = 0
		move_pp: u8 = 0
		is_move := true
		switch rest {
		case "movaps": move_load, move_store, move_pp = 0x28, 0x29, 0
		case "movapd": move_load, move_store, move_pp = 0x28, 0x29, 1
		case "movups": move_load, move_store, move_pp = 0x10, 0x11, 0
		case "movupd": move_load, move_store, move_pp = 0x10, 0x11, 1
		case "movdqa": move_load, move_store, move_pp = 0x6F, 0x7F, 1
		case "movdqu": move_load, move_store, move_pp = 0x6F, 0x7F, 2
		case "movss":  move_load, move_store, move_pp = 0x10, 0x11, 2
		case "movsd":  move_load, move_store, move_pp = 0x10, 0x11, 3
		case "movlps": move_load, move_store, move_pp = 0x12, 0x13, 0
		case "movhps": move_load, move_store, move_pp = 0x16, 0x17, 0
		case: is_move = false
		}
		if is_move {
			l := asm_is_256(ops)
			if len(ops) == 3 && (rest == "movss" || rest == "movsd") {
				if asm_is_xmm_reg(ops[0]) && asm_is_xmm_reg(ops[1]) && asm_is_xmm_rm(ops[2]) {
					asm_emit_vex_rm(s, 1, false, false, move_pp, ops[0].xmm, ops[1].xmm, true, ops[2], move_load)
				} else { asm_fail(s) }
				return true
			}
			if len(ops) == 2 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
				asm_emit_vex_rm(s, 1, false, l, move_pp, ops[0].xmm, .XMM0, false, ops[1], move_load)
			} else if len(ops) == 2 && ops[0].kind == .Mem && asm_is_xmm_reg(ops[1]) {
				asm_emit_vex_rm(s, 1, false, l, move_pp, ops[1].xmm, .XMM0, false, ops[0], move_store)
			} else { asm_fail(s) }
			return true
		}
		// Three-operand FP arithmetic/logic and packed-integer arithmetic.
		pp: u8 = 0
		vex_op: u8 = 0
		is_vex3 := true
		suffix := ""
		if len(rest) >= 2 {
			suffix = rest[len(rest) - 2:]
		}
		base_name := rest
		if len(rest) > 2 {
			base_name = rest[:len(rest) - 2]
		}
		switch suffix {
		case "ps": pp = 0
		case "pd": pp = 1
		case "ss": pp = 2
		case "sd": pp = 3
		case: is_vex3 = false
		}
		if is_vex3 {
			switch base_name {
			case "add": vex_op = 0x58
			case "sub": vex_op = 0x5C
			case "mul": vex_op = 0x59
			case "div": vex_op = 0x5E
			case "min": vex_op = 0x5D
			case "max": vex_op = 0x5F
			case "and": vex_op = 0x54
			case "or": vex_op = 0x56
			case "andn": vex_op = 0x55
			case "xor": vex_op = 0x57
			case: is_vex3 = false
			}
			// Scalar logic ops do not exist; only packed forms.
			if is_vex3 && (suffix == "ss" || suffix == "sd") && (base_name == "and" || base_name == "or" || base_name == "andn" || base_name == "xor") {
				is_vex3 = false
			}
		}
		if is_vex3 && mnemonic == "vpxor" {
			is_vex3 = false
		}
		if is_vex3 {
			if len(ops) == 3 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_reg(ops[1]) && asm_is_xmm_rm(ops[2]) {
				l := asm_is_256(ops)
				if (suffix == "ss" || suffix == "sd") && l { asm_fail(s); return true }
				asm_emit_vex_rm(s, 1, false, l, pp, ops[0].xmm, ops[1].xmm, true, ops[2], vex_op)
			} else { asm_fail(s) }
			return true
		}
		if opcode_i, ok := asm_packed_int_opcode(rest); ok {
			if len(ops) == 3 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_reg(ops[1]) && asm_is_xmm_rm(ops[2]) {
				asm_emit_vex_rm(s, 1, false, asm_is_256(ops), 1, ops[0].xmm, ops[1].xmm, true, ops[2], opcode_i)
			} else { asm_fail(s) }
			return true
		}
		// Two-operand VEX sqrt / ucomi / converts (packed forms).
		{
			vp: u8 = 0
			vop: u8 = 0
			vok := true
			switch rest {
			case "sqrtps": vp, vop = 0, 0x51
			case "sqrtpd": vp, vop = 1, 0x51
			case "ucomiss": vp, vop = 0, 0x2E
			case "ucomisd": vp, vop = 1, 0x2E
			case "comiss": vp, vop = 0, 0x2F
			case "comisd": vp, vop = 1, 0x2F
			case "cvtps2pd": vp, vop = 0, 0x5A
			case "cvtpd2ps": vp, vop = 1, 0x5A
			case "cvtps2dq": vp, vop = 1, 0x5B
			case "cvttps2dq": vp, vop = 2, 0x5B
			case "cvtdq2ps": vp, vop = 0, 0x5B
			case: vok = false
			}
			if vok {
				if len(ops) == 2 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
					asm_emit_vex_rm(s, 1, false, asm_is_256(ops), vp, ops[0].xmm, .XMM0, false, ops[1], vop)
				} else { asm_fail(s) }
				return true
			}
		}
		// Scalar sqrt / converts are three-operand VEX forms.
		{
			vp: u8 = 0
			vop: u8 = 0
			vok := true
			switch rest {
			case "sqrtss": vp, vop = 2, 0x51
			case "sqrtsd": vp, vop = 3, 0x51
			case "cvtss2sd": vp, vop = 2, 0x5A
			case "cvtsd2ss": vp, vop = 3, 0x5A
			case: vok = false
			}
			if vok {
				if len(ops) == 3 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_reg(ops[1]) && asm_is_xmm_rm(ops[2]) {
					asm_emit_vex_rm(s, 1, false, false, vp, ops[0].xmm, ops[1].xmm, true, ops[2], vop)
				} else if len(ops) == 2 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
					asm_emit_vex_rm(s, 1, false, false, vp, ops[0].xmm, .XMM0, false, ops[1], vop)
				} else { asm_fail(s) }
				return true
			}
		}
		// Unrecognized VEX mnemonic: fall through to UD2 in the caller.
		return false
	}

	// Legacy SSE moves (load/store direction by operand kinds).
	{
		mv_load: u8 = 0
		mv_store: u8 = 0
		mv_prefix: u8 = 0
		is_mv := true
		switch mnemonic {
		case "movss":  mv_load, mv_store, mv_prefix = 0x10, 0x11, 0xF3
		case "movsd":  mv_load, mv_store, mv_prefix = 0x10, 0x11, 0xF2
		case "movaps": mv_load, mv_store, mv_prefix = 0x28, 0x29, 0
		case "movapd": mv_load, mv_store, mv_prefix = 0x28, 0x29, 0x66
		case "movups": mv_load, mv_store, mv_prefix = 0x10, 0x11, 0
		case "movupd": mv_load, mv_store, mv_prefix = 0x10, 0x11, 0x66
		case "movdqa": mv_load, mv_store, mv_prefix = 0x6F, 0x7F, 0x66
		case "movdqu": mv_load, mv_store, mv_prefix = 0x6F, 0x7F, 0xF3
		case "movlps": mv_load, mv_store, mv_prefix = 0x12, 0x13, 0
		case "movhps": mv_load, mv_store, mv_prefix = 0x16, 0x17, 0
		case "movlhps": mv_load, mv_store, mv_prefix = 0x12, 0x12, 0
		case: is_mv = false
		}
		if is_mv {
			if len(ops) == 2 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
				asm_emit_sse_rm(s, mv_prefix, u8(ops[0].xmm), ops[1], false, 0x0F, mv_load)
			} else if len(ops) == 2 && ops[0].kind == .Mem && asm_is_xmm_reg(ops[1]) {
				asm_emit_sse_rm(s, mv_prefix, u8(ops[1].xmm), ops[0], false, 0x0F, mv_store)
			} else { asm_fail(s) }
			return true
		}
	}

	// Legacy SSE two-operand arithmetic/logic/converts: dst xmm, src xmm/mem.
	{
		prefix: u8 = 0
		opcode: u8 = 0
		is_sse2 := true
		switch mnemonic {
		case "addss": prefix, opcode = 0xF3, 0x58
		case "addsd": prefix, opcode = 0xF2, 0x58
		case "subss": prefix, opcode = 0xF3, 0x5C
		case "subsd": prefix, opcode = 0xF2, 0x5C
		case "mulss": prefix, opcode = 0xF3, 0x59
		case "mulsd": prefix, opcode = 0xF2, 0x59
		case "divss": prefix, opcode = 0xF3, 0x5E
		case "divsd": prefix, opcode = 0xF2, 0x5E
		case "minss": prefix, opcode = 0xF3, 0x5D
		case "maxss": prefix, opcode = 0xF3, 0x5F
		case "minsd": prefix, opcode = 0xF2, 0x5D
		case "maxsd": prefix, opcode = 0xF2, 0x5F
		case "sqrtss": prefix, opcode = 0xF3, 0x51
		case "sqrtsd": prefix, opcode = 0xF2, 0x51
		case "addps": prefix, opcode = 0, 0x58
		case "addpd": prefix, opcode = 0x66, 0x58
		case "subps": prefix, opcode = 0, 0x5C
		case "subpd": prefix, opcode = 0x66, 0x5C
		case "mulps": prefix, opcode = 0, 0x59
		case "mulpd": prefix, opcode = 0x66, 0x59
		case "divps": prefix, opcode = 0, 0x5E
		case "divpd": prefix, opcode = 0x66, 0x5E
		case "minps": prefix, opcode = 0, 0x5D
		case "minpd": prefix, opcode = 0x66, 0x5D
		case "maxps": prefix, opcode = 0, 0x5F
		case "maxpd": prefix, opcode = 0x66, 0x5F
		case "sqrtps": prefix, opcode = 0, 0x51
		case "sqrtpd": prefix, opcode = 0x66, 0x51
		case "andps": prefix, opcode = 0, 0x54
		case "andpd": prefix, opcode = 0x66, 0x54
		case "orps": prefix, opcode = 0, 0x56
		case "orpd": prefix, opcode = 0x66, 0x56
		case "andnps": prefix, opcode = 0, 0x55
		case "andnpd": prefix, opcode = 0x66, 0x55
		case "xorps": prefix, opcode = 0, 0x57
		case "xorpd": prefix, opcode = 0x66, 0x57
		case "cvtss2sd": prefix, opcode = 0xF3, 0x5A
		case "cvtsd2ss": prefix, opcode = 0xF2, 0x5A
		case "cvtps2pd": prefix, opcode = 0, 0x5A
		case "cvtpd2ps": prefix, opcode = 0x66, 0x5A
		case "cvttps2dq": prefix, opcode = 0xF3, 0x5B
		case "cvtps2dq": prefix, opcode = 0x66, 0x5B
		case "cvtdq2ps": prefix, opcode = 0, 0x5B
		case "ucomiss": prefix, opcode = 0, 0x2E
		case "ucomisd": prefix, opcode = 0x66, 0x2E
		case "comiss": prefix, opcode = 0, 0x2F
		case "comisd": prefix, opcode = 0x66, 0x2F
		case: is_sse2 = false
		}
		if !is_sse2 {
			if opcode_i, ok := asm_packed_int_opcode(mnemonic); ok {
				prefix, opcode, is_sse2 = 0x66, opcode_i, true
			}
		}
		if is_sse2 {
			if len(ops) == 2 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
				asm_emit_sse_rm(s, prefix, u8(ops[0].xmm), ops[1], false, 0x0F, opcode)
			} else { asm_fail(s) }
			return true
		}
	}

	// GP <-> XMM moves and converts.
	switch mnemonic {
	case "movd", "movq":
		wide := mnemonic == "movq"
		if len(ops) == 2 && asm_is_xmm_reg(ops[0]) && !ops[1].is_st && (asm_is_gp_reg(ops[1]) || ops[1].kind == .Mem) {
			if ops[1].kind == .Reg && ops[1].is_xmm { asm_fail(s); return true }
			asm_emit_sse_rm(s, 0x66, u8(ops[0].xmm), ops[1], wide, 0x0F, 0x6E)
		} else if len(ops) == 2 && asm_is_xmm_reg(ops[1]) && (asm_is_gp_reg(ops[0]) || ops[0].kind == .Mem) {
			asm_emit_sse_rm(s, 0x66, u8(ops[1].xmm), ops[0], wide, 0x0F, 0x7E)
		} else if len(ops) == 2 && asm_is_xmm_reg(ops[0]) && asm_is_xmm_reg(ops[1]) && wide {
			// movq xmm, xmm: F3 0F 7E.
			asm_emit_sse_rm(s, 0xF3, u8(ops[1].xmm), ops[0], false, 0x0F, 0x7E)
		} else { asm_fail(s) }
		return true
	case "cvtsi2ss", "cvtsi2sd":
		prefix: u8 = 0xF3 if mnemonic == "cvtsi2ss" else 0xF2
		if len(ops) == 2 && asm_is_xmm_reg(ops[0]) && (asm_is_gp_reg(ops[1]) || ops[1].kind == .Mem) {
			wide := ops[1].width == 8
			asm_emit_sse_rm(s, prefix, u8(ops[0].xmm), ops[1], wide, 0x0F, 0x2A)
		} else { asm_fail(s) }
		return true
	case "cvtss2si", "cvtsd2si", "cvttss2si", "cvttsd2si":
		prefix: u8 = 0
		opcode: u8 = 0x2D
		switch mnemonic {
		case "cvtss2si": prefix, opcode = 0xF3, 0x2D
		case "cvtsd2si": prefix, opcode = 0xF2, 0x2D
		case "cvttss2si": prefix, opcode = 0xF3, 0x2C
		case "cvttsd2si": prefix, opcode = 0xF2, 0x2C
		}
		if len(ops) == 2 && asm_is_gp_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
			wide := ops[0].width == 8
			asm_emit_sse_rm(s, prefix, u8(ops[0].reg), ops[1], wide, 0x0F, opcode)
		} else { asm_fail(s) }
		return true
	case "movmskps", "movmskpd":
		prefix: u8 = 0x66 if mnemonic == "movmskpd" else 0
		if len(ops) == 2 && asm_is_gp_reg(ops[0]) && asm_is_xmm_reg(ops[1]) {
			asm_emit_sse_rm(s, prefix, u8(ops[0].reg), ops[1], false, 0x0F, 0x50)
		} else { asm_fail(s) }
		return true
	case "pmovmskb":
		if len(ops) == 2 && asm_is_gp_reg(ops[0]) && asm_is_xmm_reg(ops[1]) {
			asm_emit_sse_rm(s, 0x66, u8(ops[0].reg), ops[1], false, 0x0F, 0xD7)
		} else { asm_fail(s) }
		return true
	}

	// Immediate forms: dst, src, imm8.
	if len(ops) == 3 && ops[2].kind == .Imm {
		imm := u8(ops[2].imm)
		switch mnemonic {
		case "pinsrb":
			if asm_is_xmm_reg(ops[0]) && (asm_is_gp_reg(ops[1]) || ops[1].kind == .Mem) {
				asm_emit_sse_rm_imm(s, 0x66, u8(ops[0].xmm), ops[1], false, imm, 0x0F, 0x3A, 0x20)
			} else { asm_fail(s) }
			return true
		case "pextrb":
			if asm_is_xmm_reg(ops[1]) && (asm_is_gp_reg(ops[0]) || ops[0].kind == .Mem) {
				asm_emit_sse_rm_imm(s, 0x66, u8(ops[1].xmm), ops[0], false, imm, 0x0F, 0x3A, 0x14)
			} else { asm_fail(s) }
			return true
		case "pinsrw":
			if asm_is_xmm_reg(ops[0]) && (asm_is_gp_reg(ops[1]) || ops[1].kind == .Mem) {
				asm_emit_sse_rm_imm(s, 0x66, u8(ops[0].xmm), ops[1], false, imm, 0x0F, 0xC4)
			} else { asm_fail(s) }
			return true
		case "pextrw":
			if asm_is_xmm_reg(ops[1]) && (asm_is_gp_reg(ops[0]) || ops[0].kind == .Mem) {
				asm_emit_sse_rm_imm(s, 0x66, u8(ops[1].xmm), ops[0], false, imm, 0x0F, 0xC5)
			} else { asm_fail(s) }
			return true
		case "pinsrd", "pinsrq":
			if asm_is_xmm_reg(ops[0]) && (asm_is_gp_reg(ops[1]) || ops[1].kind == .Mem) {
				asm_emit_sse_rm_imm(s, 0x66, u8(ops[0].xmm), ops[1], mnemonic == "pinsrq", imm, 0x0F, 0x3A, 0x22)
			} else { asm_fail(s) }
			return true
		case "pextrd", "pextrq":
			if asm_is_xmm_reg(ops[1]) && (asm_is_gp_reg(ops[0]) || ops[0].kind == .Mem) {
				asm_emit_sse_rm_imm(s, 0x66, u8(ops[1].xmm), ops[0], mnemonic == "pextrq", imm, 0x0F, 0x3A, 0x16)
			} else { asm_fail(s) }
			return true
		case "pshufd", "pshuflw", "pshufhw":
			prefix: u8 = 0x66
			if mnemonic == "pshuflw" { prefix = 0xF2 }
			if mnemonic == "pshufhw" { prefix = 0xF3 }
			if asm_is_xmm_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
				asm_emit_sse_rm_imm(s, prefix, u8(ops[0].xmm), ops[1], false, imm, 0x0F, 0x70)
			} else { asm_fail(s) }
			return true
		case "shufps", "shufpd", "cmpps", "cmppd", "cmpss", "cmpsd":
			prefix: u8 = 0
			opcode: u8 = 0xC6
			switch mnemonic {
			case "shufpd": prefix = 0x66
			case "cmppd": prefix, opcode = 0x66, 0xC2
			case "cmpps": opcode = 0xC2
			case "cmpss": prefix, opcode = 0xF3, 0xC2
			case "cmpsd": prefix, opcode = 0xF2, 0xC2
			}
			if asm_is_xmm_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
				asm_emit_sse_rm_imm(s, prefix, u8(ops[0].xmm), ops[1], false, imm, 0x0F, opcode)
			} else { asm_fail(s) }
			return true
		case "roundps", "roundpd", "blendps", "blendpd":
			opcode: u8 = 0x08
			switch mnemonic {
			case "roundpd": opcode = 0x09
			case "blendps": opcode = 0x0C
			case "blendpd": opcode = 0x0D
			}
			if asm_is_xmm_reg(ops[0]) && asm_is_xmm_rm(ops[1]) {
				asm_emit_sse_rm_imm(s, 0x66, u8(ops[0].xmm), ops[1], false, imm, 0x0F, 0x3A, opcode)
			} else { asm_fail(s) }
			return true
		}
	}

	// Whole-register immediate shifts: psrldq/pslldq xmm, imm8.
	if (mnemonic == "psrldq" || mnemonic == "pslldq") && len(ops) == 2 && asm_is_xmm_reg(ops[0]) && ops[1].kind == .Imm {
		ext: u8 = 3 if mnemonic == "psrldq" else 7
		asm_emit_sse_rm_imm(s, 0x66, ext, ops[0], false, u8(ops[1].imm), 0x0F, 0x73)
		return true
	}

	return false
}

// ---------------------------------------------------------------------------
// Instruction dispatch
// ---------------------------------------------------------------------------

@(private)
asm_dispatch :: proc(s: ^Asm_State, mnemonic: string, ops: []Asm_Operand, prefix: u8) {
	e := s.e
	// String instructions with no operands (movsb, stosq, ...): the mnemonics
	// overlap with SSE and extension forms that take operands.
	if len(ops) == 0 {
		switch mnemonic {
		case "movsb", "movsw", "movsd", "movsq", "movs", "stosb", "stosw", "stosd", "stosq", "stos",
		     "lodsb", "lodsw", "lodsd", "lodsq", "lods", "scasb", "scasw", "scasd", "scasq", "scas",
		     "cmpsb", "cmpsw", "cmpsd", "cmpsq", "cmps":
			if prefix != 0 {
				code_u8(&e.code, prefix)
			}
			asm_string_op(s, mnemonic)
			return
		}
	}
	// String instructions and anywhere a prefix applies first.
	if prefix != 0 {
		code_u8(&e.code, prefix)
	}

	if info, ok := asm_alu_info(mnemonic); ok {
		if len(ops) == 2 {
			asm_emit_alu(s, mnemonic, info, ops[0], ops[1])
		} else {
			asm_fail(s)
		}
		return
	}

	if asm_dispatch_simd(s, mnemonic, ops) {
		return
	}

	switch mnemonic {
	case "mov":
		asm_emit_mov(s, ops)
	case "in", "out":
		// Port I/O. With no operands the accumulator/port come from the
		// template's pinned registers (e.g. `[port = %dx, r = %al]`); the
		// explicit `in al, dx` / `out dx, eax` / `in al, 0x60` forms are
		// parsed directly.
		acc_width: u8 = 1
		for b in s.bindings {
			if b.reg == .RAX && !b.is_xmm && b.width != 0 {
				acc_width = b.width
			}
		}
		if len(ops) == 0 {
			if mnemonic == "in" {
				asm_put(e, 0xEC if acc_width == 1 else 0xED)
			} else {
				asm_put(e, 0xEE if acc_width == 1 else 0xEF)
			}
			return
		}
		if len(ops) == 2 && ops[0].kind == .Reg && ops[1].kind == .Reg {
			// in acc, dx  |  out dx, acc
			acc, port := ops[0], ops[1]
			if mnemonic == "out" {
				acc, port = ops[1], ops[0]
			}
			if port.reg != .RDX {
				asm_fail(s)
				return
			}
			w := acc.width
			if w == 2 {
				asm_put(e, 0x66)
			}
			if mnemonic == "in" {
				asm_put(e, 0xEC if w == 1 else 0xED)
			} else {
				asm_put(e, 0xEE if w == 1 else 0xEF)
			}
			return
		}
		if len(ops) == 2 && ops[0].kind == .Reg && ops[1].kind == .Imm {
			// in acc, imm8  |  out imm8, acc
			acc, port := ops[0], ops[1]
			if mnemonic == "out" {
				acc, port = ops[1], ops[0]
			}
			w := acc.width
			if w == 2 {
				asm_put(e, 0x66)
			}
			if mnemonic == "in" {
				asm_put(e, 0xE4 if w == 1 else 0xE5, u8(port.imm))
			} else {
				asm_put(e, 0xE6 if w == 1 else 0xE7, u8(port.imm))
			}
			return
		}
		asm_fail(s)
	case "vaddps", "vaddpd", "vsubps", "vsubpd", "vmulps", "vmulpd", "vdivps", "vdivpd":
		if len(ops) != 3 || ops[0].kind != .Reg || !ops[0].is_xmm || ops[1].kind != .Reg || !ops[1].is_xmm || !(ops[2].kind == .Reg && ops[2].is_xmm || ops[2].kind == .Mem) {
			asm_fail(s)
			return
		}
		vex_op: u8 = 0x58
		switch mnemonic {
		case "vaddps", "vaddpd": vex_op = 0x58
		case "vsubps", "vsubpd": vex_op = 0x5C
		case "vmulps", "vmulpd": vex_op = 0x59
		case "vdivps", "vdivpd": vex_op = 0x5E
		}
		pp_v: u8 = 1 if mnemonic == "vaddpd" || mnemonic == "vsubpd" || mnemonic == "vmulpd" || mnemonic == "vdivpd" else 0
		l_v: u8 = 1 if (ops[0].width == 32 || ops[1].width == 32 || ops[2].width == 32) else 0
		r_v := (u8(ops[0].xmm) >> 3) & 1
		x_v: u8 = 0
		b_v: u8 = 0
		if ops[2].kind == .Reg {
			b_v = (u8(ops[2].xmm) >> 3) & 1
		} else {
			if ops[2].has_index { x_v = (u8(ops[2].index) >> 3) & 1 }
			if ops[2].has_base { b_v = (u8(ops[2].base) >> 3) & 1 }
		}
		asm_put(e, 0xC4, ((1 - r_v) << 7) | ((1 - x_v) << 6) | ((1 - b_v) << 5) | 1, ((~(u8(ops[1].xmm) & 0xF) & 0xF) << 3) | (l_v << 2) | pp_v, vex_op)
		if ops[2].kind == .Reg {
			asm_put(e, 0xC0 | ((u8(ops[0].xmm) & 7) << 3) | (u8(ops[2].xmm) & 7))
		} else {
			asm_emit_mem(s, u8(ops[0].xmm), ops[2])
		}
	case "xorps", "xorpd":
		if len(ops) != 2 || ops[0].kind != .Reg || !ops[0].is_xmm || ops[1].kind != .Reg || !ops[1].is_xmm {
			asm_fail(s)
			return
		}
		if mnemonic == "xorpd" {
			asm_put(e, 0x66)
		}
		asm_rex(s, false, (u8(ops[0].xmm) & 8) != 0, false, (u8(ops[1].xmm) & 8) != 0, false)
		asm_put(e, 0x0F, 0x57, 0xC0 | ((u8(ops[0].xmm) & 7) << 3) | (u8(ops[1].xmm) & 7))
	case "test":
		if len(ops) != 2 { asm_fail(s); return }
		if asm_is_rm(ops[0]) && ops[1].kind == .Reg {
			width := asm_pick_width(ops[:])
			asm_emit_rm(s, width, u8(ops[1].reg), ops[0], 0x84 + (1 if width != 1 else 0))
		} else if asm_is_rm(ops[0]) && ops[1].kind == .Imm {
			width := asm_pick_width(ops[:])
			asm_emit_alu_imm(s, "test", 0, ops[0], ops[1].imm, width, true)
		} else {
			asm_fail(s)
		}
	case "lea":
		if len(ops) == 2 && ops[0].kind == .Reg && ops[1].kind == .Mem {
			width := ops[0].width if ops[0].width != 0 else u8(8)
			asm_emit_rm(s, width, u8(ops[0].reg), ops[1], 0x8D)
		} else {
			asm_fail(s)
		}
	case "inc", "dec":
		if len(ops) != 1 { asm_fail(s); return }
		ext := u8(0) if mnemonic == "inc" else u8(1)
		width := ops[0].width if ops[0].width != 0 else u8(8)
		asm_emit_rm(s, width, ext, ops[0], 0xFE + (1 if width != 1 else 0))
	case "neg", "not", "mul", "imul", "div", "idiv":
		ext := u8(0)
		switch mnemonic {
		case "neg": ext = 3
		case "not": ext = 2
		case "mul": ext = 4
		case "imul": ext = 5
		case "div": ext = 6
		case "idiv": ext = 7
		}
		if mnemonic == "imul" && len(ops) == 2 {
			// imul r, r/m
			if ops[0].kind == .Reg && asm_is_rm(ops[1]) {
				width := ops[0].width if ops[0].width != 0 else u8(8)
				asm_emit_rm(s, width, u8(ops[0].reg), ops[1], 0x0F, 0xAF)
			} else {
				asm_fail(s)
			}
			return
		}
		if mnemonic == "imul" && len(ops) == 3 {
			if ops[0].kind == .Reg && asm_is_rm(ops[1]) && ops[2].kind == .Imm {
				width := ops[0].width if ops[0].width != 0 else u8(8)
				if ops[2].imm >= -128 && ops[2].imm <= 127 {
					asm_emit_rm(s, width, u8(ops[0].reg), ops[1], 0x6B)
					code_u8(&e.code, u8(ops[2].imm))
				} else {
					asm_emit_rm(s, width, u8(ops[0].reg), ops[1], 0x69)
					asm_emit_imm(e, 4, ops[2].imm)
				}
			} else {
				asm_fail(s)
			}
			return
		}
		if len(ops) == 1 {
			asm_emit_unary(s, ext, ops[0])
		} else {
			asm_fail(s)
		}
	case "shl", "sal", "shr", "sar", "rol", "ror", "rcl", "rcr":
		if len(ops) != 2 { asm_fail(s); return }
		ext := u8(4)
		switch mnemonic {
		case "rol": ext = 0
		case "ror": ext = 1
		case "rcl": ext = 2
		case "rcr": ext = 3
		case "shl", "sal": ext = 4
		case "shr": ext = 5
		case "sar": ext = 7
		}
		asm_emit_shift(s, mnemonic, ext, ops[0], ops[1])
	case "push":
		if len(ops) != 1 { asm_fail(s); return }
		if ops[0].kind == .Reg {
			push_r64(e, ops[0].reg)
		} else if ops[0].kind == .Imm {
			code_u8(&e.code, 0x68)
			asm_emit_imm(e, 4, ops[0].imm)
		} else if ops[0].kind == .Mem {
			asm_emit_rm(s, 8, 6, ops[0], 0xFF)
		} else {
			asm_fail(s)
		}
	case "pop":
		if len(ops) != 1 { asm_fail(s); return }
		if ops[0].kind == .Reg {
			pop_r64(e, ops[0].reg)
		} else if ops[0].kind == .Mem {
			asm_emit_rm(s, 8, 0, ops[0], 0x8F)
		} else {
			asm_fail(s)
		}
	case "xchg":
		if len(ops) != 2 || !asm_is_rm(ops[0]) || ops[1].kind != .Reg { asm_fail(s); return }
		width := asm_pick_width(ops[:])
		asm_emit_rm(s, width, u8(ops[1].reg), ops[0], 0x86 + (1 if width != 1 else 0))
	case "xadd":
		if len(ops) != 2 || !asm_is_rm(ops[0]) || ops[1].kind != .Reg { asm_fail(s); return }
		width := asm_pick_width(ops[:])
		asm_emit_rm(s, width, u8(ops[1].reg), ops[0], 0x0F, 0xC0 + (1 if width != 1 else 0))
	case "cmpxchg":
		if len(ops) != 2 || !asm_is_rm(ops[0]) || ops[1].kind != .Reg { asm_fail(s); return }
		width := asm_pick_width(ops[:])
		asm_emit_rm(s, width, u8(ops[1].reg), ops[0], 0x0F, 0xB0 + (1 if width != 1 else 0))
	case "cmpxchg8b":
		if len(ops) != 1 { asm_fail(s); return }
		asm_emit_rm(s, 4, 1, ops[0], 0x0F, 0xC7)
	case "cmpxchg16b":
		if len(ops) != 1 { asm_fail(s); return }
		asm_emit_rm(s, 8, 1, ops[0], 0x0F, 0xC7)
	case "movzx", "movzb", "movzw":
		if len(ops) != 2 || ops[0].kind != .Reg || !asm_is_rm(ops[1]) { asm_fail(s); return }
		sw := ops[1].width
		if sw == 0 { sw = 1 }
		opcode := u8(0xB6) if sw == 1 else u8(0xB7)
		asm_emit_rm(s, ops[0].width, u8(ops[0].reg), ops[1], 0x0F, opcode)
	case "movsx":
		if len(ops) != 2 || ops[0].kind != .Reg || !asm_is_rm(ops[1]) { asm_fail(s); return }
		sw := ops[1].width
		if sw == 0 { sw = 1 }
		opcode := u8(0xBE) if sw == 1 else u8(0xBF)
		asm_emit_rm(s, ops[0].width, u8(ops[0].reg), ops[1], 0x0F, opcode)
	case "movsxd":
		if len(ops) != 2 || ops[0].kind != .Reg || !asm_is_rm(ops[1]) { asm_fail(s); return }
		asm_emit_rm(s, ops[0].width, u8(ops[0].reg), ops[1], 0x63)
	case "bswap":
		if len(ops) != 1 || ops[0].kind != .Reg { asm_fail(s); return }
		width := ops[0].width if ops[0].width != 0 else u8(8)
		asm_rex(s, width == 8, false, false, (u8(ops[0].reg) & 8) != 0, false)
		asm_put(e, 0x0F, 0xC8 + (u8(ops[0].reg) & 0x07))
	case "bsf", "bsr", "popcnt", "lzcnt", "tzcnt":
		if len(ops) != 2 || ops[0].kind != .Reg || !asm_is_rm(ops[1]) { asm_fail(s); return }
		width := ops[0].width if ops[0].width != 0 else u8(8)
		opcode := u8(0xBC)
		mandatory := u8(0)
		switch mnemonic {
		case "bsf": opcode = 0xBC
		case "bsr": opcode = 0xBD
		case "popcnt": opcode = 0xB8; mandatory = 0xF3
		case "lzcnt": opcode = 0xBD; mandatory = 0xF3
		case "tzcnt": opcode = 0xBC; mandatory = 0xF3
		}
		if mandatory != 0 {
			code_u8(&e.code, mandatory)
		}
		asm_emit_rm(s, width, u8(ops[0].reg), ops[1], 0x0F, opcode)
	case "setcc", "sete", "setne", "setz", "setnz", "setl", "setle", "setg", "setge", "setb", "setae", "setbe", "seta", "sets", "setns", "seto", "setno", "setp", "setnp":
		if len(ops) != 1 || !asm_is_rm(ops[0]) { asm_fail(s); return }
		cond, ok := asm_condition_from_name(mnemonic[3:])
		if !ok { asm_fail(s); return }
		asm_emit_rm(s, 1, 0, ops[0], 0x0F, 0x90 + u8(cond))
	case "cmovcc", "cmove", "cmovne", "cmovz", "cmovnz", "cmovl", "cmovle", "cmovg", "cmovge", "cmovb", "cmovae", "cmovbe", "cmova", "cmovs", "cmovns", "cmovo", "cmovno", "cmovp", "cmovnp":
		if len(ops) != 2 || ops[0].kind != .Reg || !asm_is_rm(ops[1]) { asm_fail(s); return }
		cond, ok := asm_condition_from_name(mnemonic[4:])
		if !ok { asm_fail(s); return }
		width := ops[0].width if ops[0].width != 0 else u8(8)
		if width == 1 { asm_fail(s); return }
		asm_emit_rm(s, width, u8(ops[0].reg), ops[1], 0x0F, 0x40 + u8(cond))
	case "jmp":
		asm_emit_branch(s, ops, -1)
	case "call":
		if len(ops) != 1 { asm_fail(s); return }
		if ops[0].kind == .Label {
			off := call_rel32(e)
			append(&s.fixups, Asm_Fixup{offset = off, label = ops[0].label})
		} else if ops[0].kind == .Proc {
			off := call_rel32(e)
			callee_pd := &s.p.m.program.procs[ops[0].proc_index]
			if callee_pd.is_foreign && !is_stub_runtime_foreign(callee_pd) {
				// Foreign (extern) target: no body is placed in this
				// module, so the call goes through the PLT like a normal
				// direct foreign call instead of an internal fixup.
				symbol := callee_pd.foreign_link_name
				if symbol == "" {
					symbol = callee_pd.name
				}
				symbol = foreign_symbol_name(symbol)
				append(&s.p.m.relocations, elf.Relocation{
					offset = u64(off),
					kind = .PLT32,
					target = .Symbol,
					symbol = symbol,
					addend = -4,
				})
			} else {
				append(&s.p.m.call_fixups, Call_Fixup{disp_offset = off, callee = ops[0].proc_index})
			}
		} else if ops[0].kind == .Reg {
			asm_emit_rm(s, 8, 2, ops[0], 0xFF)
		} else if ops[0].kind == .Mem {
			asm_emit_rm(s, 8, 2, ops[0], 0xFF)
		} else {
			asm_fail(s)
		}
	case "ret", "retq":
		if len(ops) == 0 {
			ret(e)
		} else if len(ops) == 1 && ops[0].kind == .Imm {
			code_u8(&e.code, 0xC2)
			code_u8(&e.code, u8(ops[0].imm)); code_u8(&e.code, u8(u16(ops[0].imm) >> 8))
		} else {
			asm_fail(s)
		}
	case "leave":
		code_u8(&e.code, 0xC9)
	case "nop":
		nop(e)
	case "hlt":
		code_u8(&e.code, 0xF4)
	case "int3":
		code_u8(&e.code, 0xCC)
	case "int":
		if len(ops) == 1 && ops[0].kind == .Imm {
			code_u8(&e.code, 0xCD); code_u8(&e.code, u8(ops[0].imm))
		} else {
			asm_fail(s)
		}
	case "ud2":
		ud2(e)
	case "syscall":
		syscall(e)
	case "sysret":
		asm_put(e, 0x0F, 0x07)
	case "cpuid":
		asm_put(e, 0x0F, 0xA2)
	case "rdtsc":
		asm_put(e, 0x0F, 0x31)
	case "rdtscp":
		asm_put(e, 0x0F, 0x01, 0xF9)
	case "pause":
		asm_put(e, 0xF3, 0x90)
	case "lfence":
		asm_put(e, 0x0F, 0xAE, 0xE8)
	case "mfence":
		asm_put(e, 0x0F, 0xAE, 0xF0)
	case "sfence":
		asm_put(e, 0x0F, 0xAE, 0xF8)
	case "cld":
		asm_put(e, 0xFC)
	case "std":
		asm_put(e, 0xFD)
	case "cli":
		asm_put(e, 0xFA)
	case "sti":
		asm_put(e, 0xFB)
	case "clc":
		asm_put(e, 0xF8)
	case "stc":
		asm_put(e, 0xF9)
	case "cmc":
		asm_put(e, 0xF5)
	case "pushf":
		// Unsuffixed pushf is the 16-bit form (66 9C), as in the reference
		// assembler's AT&T-style defaults; pushfq is the 64-bit form.
		asm_put(e, 0x66, 0x9C)
	case "pushfq":
		asm_put(e, 0x9C)
	case "popf":
		asm_put(e, 0x66, 0x9D)
	case "popfq":
		asm_put(e, 0x9D)
	case "xgetbv":
		asm_put(e, 0x0F, 0x01, 0xD0)
	case "xsetbv":
		asm_put(e, 0x0F, 0x01, 0xD1)
	case "wrmsr":
		asm_put(e, 0x0F, 0x30)
	case "rdmsr":
		asm_put(e, 0x0F, 0x32)
	case "swapgs":
		asm_put(e, 0x0F, 0x01, 0xF8)
	case "cqo":
		asm_put(e, 0x48, 0x99)
	case "cdq":
		asm_put(e, 0x99)
	case "cwd":
		asm_put(e, 0x66, 0x99)
	case "cbw":
		asm_put(e, 0x66, 0x98)
	case "cwde":
		asm_put(e, 0x98)
	case "cdqe":
		asm_put(e, 0x48, 0x98)
	case "movsb", "movsw", "movsd", "movsq", "movs":
		if len(ops) == 0 {
			asm_string_op(s, mnemonic)
		} else {
			asm_fail(s)
		}
	case "crc32":
		// crc32 r32/r64, r/m8|16|32|64: F2 0F38 F0 (8-bit) / F1 (others).
		// asm_emit_sse_rm gives the right REX.R (dst) and REX.B/X (src).
		if len(ops) == 2 && asm_is_gp_reg(ops[0]) && (asm_is_gp_reg(ops[1]) || ops[1].kind == .Mem) {
			sw := ops[1].width
			op2: u8 = 0xF0 if sw == 1 else 0xF1
			if sw == 2 {
				asm_put(e, 0x66)
			}
			asm_emit_sse_rm(s, 0xF2, u8(ops[0].reg), ops[1], sw == 8, 0x0F, 0x38, op2)
		} else {
			asm_fail(s)
		}
	case "stosb", "stosw", "stosd", "stosq", "stos":
		asm_string_op(s, mnemonic)
	case "lodsb", "lodsw", "lodsd", "lodsq", "lods":
		asm_string_op(s, mnemonic)
	case "scasb", "scasw", "scasd", "scasq", "scas":
		asm_string_op(s, mnemonic)
	case "cmpsb", "cmpsw", "cmpsd", "cmpsq", "cmps":
		if len(ops) == 0 {
			asm_string_op(s, mnemonic)
		} else {
			asm_fail(s)
		}
	case "clflush":
		if len(ops) == 1 && ops[0].kind == .Mem {
			asm_emit_rm(s, 0, 7, ops[0], 0x0F, 0xAE)
		} else {
			asm_fail(s)
		}
	case "bt", "bts", "btr", "btc":
		if len(ops) != 2 { asm_fail(s); return }
		if ops[1].kind == .Imm {
			ext := u8(4)
			switch mnemonic {
			case "bt": ext = 4
			case "bts": ext = 5
			case "btr": ext = 6
			case "btc": ext = 7
			}
			asm_emit_rm(s, 8, ext, ops[0], 0x0F, 0xBA)
			code_u8(&e.code, u8(ops[1].imm))
		} else if ops[1].kind == .Reg {
			opcode := u8(0xA3)
			switch mnemonic {
			case "bt": opcode = 0xA3
			case "bts": opcode = 0xAB
			case "btr": opcode = 0xB3
			case "btc": opcode = 0xBB
			}
			asm_emit_rm(s, 8, u8(ops[1].reg), ops[0], 0x0F, opcode)
		} else {
			asm_fail(s)
		}
	case "shld", "shrd":
		if len(ops) != 3 || !asm_is_rm(ops[0]) || ops[1].kind != .Reg { asm_fail(s); return }
		width := ops[0].width if ops[0].width != 0 else u8(8)
		opcode := u8(0xA4) if mnemonic == "shld" else u8(0xAC)
		if ops[2].kind == .Imm {
			asm_emit_rm(s, width, u8(ops[1].reg), ops[0], 0x0F, opcode)
			code_u8(&e.code, u8(ops[2].imm))
		} else if ops[2].kind == .Reg && ops[2].reg == .RCX {
			asm_emit_rm(s, width, u8(ops[1].reg), ops[0], 0x0F, opcode + 1)
		} else {
			asm_fail(s)
		}
	case "enter":
		if len(ops) == 2 && ops[0].kind == .Imm && ops[1].kind == .Imm {
			code_u8(&e.code, 0xC8); code_u8(&e.code, u8(ops[0].imm)); code_u8(&e.code, u8(u16(ops[0].imm) >> 8)); code_u8(&e.code, u8(ops[1].imm))
		} else {
			asm_fail(s)
		}
	case:
		asm_fail(s)
	}
}

@(private)
asm_emit_branch :: proc(s: ^Asm_State, ops: []Asm_Operand, cond: i32) {
	e := s.e
	if len(ops) != 1 { asm_fail(s); return }
	if ops[0].kind == .Label {
		if cond < 0 {
			off := jmp_rel32(e)
			append(&s.fixups, Asm_Fixup{offset = off, label = ops[0].label})
		} else {
			off := jcc_rel32(e, Condition(u8(cond)))
			append(&s.fixups, Asm_Fixup{offset = off, label = ops[0].label})
		}
	} else if ops[0].kind == .Reg && cond < 0 {
		asm_emit_rm(s, 8, 4, ops[0], 0xFF)
	} else {
		asm_fail(s)
	}
}

// asm_emit_jcc handles all j<cc> mnemonics.
@(private)
asm_emit_jcc :: proc(s: ^Asm_State, mnemonic: string, ops: []Asm_Operand) {
	name := mnemonic[1:]
	if name == "mp" {
		asm_emit_branch(s, ops, -1)
		return
	}
	if name == "cxz" || name == "ecxz" || name == "rcxz" {
		asm_fail(s)
		return
	}
	cond, ok := asm_condition_from_name(name)
	if !ok {
		asm_fail(s)
		return
	}
	asm_emit_branch(s, ops, i32(cond))
}

@(private)
asm_string_op :: proc(s: ^Asm_State, mnemonic: string) {
	e := s.e
	op: u8
	w: u8 = 0
	switch mnemonic {
	case "movsb", "movs": op = 0xA4
	case "movsw": op = 0xA5; w = 2
	case "movsd": op = 0xA5
	case "movsq": op = 0xA5; w = 8
	case "stosb", "stos": op = 0xAA
	case "stosw": op = 0xAB; w = 2
	case "stosd": op = 0xAB
	case "stosq": op = 0xAB; w = 8
	case "lodsb", "lods": op = 0xAC
	case "lodsw": op = 0xAD; w = 2
	case "lodsd": op = 0xAD
	case "lodsq": op = 0xAD; w = 8
	case "scasb", "scas": op = 0xAE
	case "scasw": op = 0xAF; w = 2
	case "scasd": op = 0xAF
	case "scasq": op = 0xAF; w = 8
	case "cmpsb", "cmps": op = 0xA6
	case "cmpsw": op = 0xA7; w = 2
	case "cmpsd": op = 0xA7
	case "cmpsq": op = 0xA7; w = 8
	case: asm_fail(s); return
	}
	if w == 2 {
		code_u8(&e.code, 0x66)
	} else if w == 8 {
		code_u8(&e.code, 0x48)
	}
	code_u8(&e.code, op)
}

// asm_emit_mov covers register, memory and immediate moves.
@(private)
asm_emit_mov :: proc(s: ^Asm_State, ops: []Asm_Operand) {
	e := s.e
	if len(ops) != 2 { asm_fail(s); return }
	dst := ops[0]
	src := ops[1]

	// Control-register transfers: mov r64, crN / mov crN, r64.
	if dst.kind == .Reg && src.kind == .Reg && (dst.is_cr || src.is_cr) {
		gpr := dst.reg if src.is_cr else src.reg
		cr := src.reg if src.is_cr else dst.reg
		asm_rex(s, false, false, false, (u8(gpr) & 8) != 0, false)
		if src.is_cr {
			asm_put(e, 0x0F, 0x20)
			code_u8(&e.code, 0xC0 | ((u8(cr) & 7) << 3) | (u8(gpr) & 7))
		} else {
			asm_put(e, 0x0F, 0x22)
			code_u8(&e.code, 0xC0 | ((u8(cr) & 7) << 3) | (u8(gpr) & 7))
		}
		return
	}

	if (dst.kind == .Reg && dst.is_xmm) || (src.kind == .Reg && src.is_xmm) {
		asm_emit_mov_xmm(s, dst, src)
		return
	}

	width := asm_pick_width(ops)

	if dst.kind == .Reg && src.kind == .Reg {
		asm_emit_rm(s, width, u8(src.reg), dst, 0x88 + (1 if width != 1 else 0))
	} else if dst.kind == .Reg && src.kind == .Mem {
		asm_emit_rm(s, width, u8(dst.reg), src, 0x8A + (1 if width != 1 else 0))
	} else if dst.kind == .Mem && src.kind == .Reg {
		asm_emit_rm(s, width, u8(src.reg), dst, 0x88 + (1 if width != 1 else 0))
	} else if dst.kind == .Reg && src.kind == .Imm {
		if width == 1 {
			asm_rex(s, false, false, false, (u8(dst.reg) & 8) != 0, true)
			code_u8(&e.code, 0xB0 + (u8(dst.reg) & 7))
			code_u8(&e.code, u8(src.imm))
		} else if width == 2 {
			code_u8(&e.code, 0x66)
			asm_rex(s, false, false, false, (u8(dst.reg) & 8) != 0, false)
			code_u8(&e.code, 0xB8 + (u8(dst.reg) & 7))
			code_u8(&e.code, u8(src.imm)); code_u8(&e.code, u8(u16(src.imm) >> 8))
		} else if width == 4 {
			asm_rex(s, false, false, false, (u8(dst.reg) & 8) != 0, false)
			code_u8(&e.code, 0xB8 + (u8(dst.reg) & 7))
			emit_u32(e, u32(src.imm))
		} else {
			mov_r64_imm64(e, dst.reg, u64(src.imm))
		}
	} else if dst.kind == .Mem && src.kind == .Imm {
		if width == 8 && !(src.imm >= -2147483648 && src.imm <= 2147483647) {
			// mov r/m64, imm32 sign-extends; there is no wider immediate form.
			asm_imm_out_of_range(s, "mov", 1, 32, src.imm)
			asm_fail(s)
			return
		}
		asm_emit_rm(s, width, 0, dst, 0xC6 + (1 if width != 1 else 0))
		asm_emit_imm(e, width, src.imm)
	} else {
		asm_fail(s)
	}
}

@(private)
asm_emit_mov_xmm :: proc(s: ^Asm_State, dst, src: Asm_Operand) {
	// xmm <- xmm/mem (loads), mem <- xmm (stores), xmm <-> GP (movd/movq).
	if asm_is_xmm_reg(dst) && asm_is_xmm_rm(src) {
		w := src.width if src.width != 0 else dst.width
		switch w {
		case 4:  asm_emit_sse_rm(s, 0xF3, u8(dst.xmm), src, false, 0x0F, 0x10)
		case 8:  asm_emit_sse_rm(s, 0xF2, u8(dst.xmm), src, false, 0x0F, 0x10)
		case 32: asm_emit_vex_rm(s, 1, false, true, 0, dst.xmm, .XMM0, false, src, 0x10)
		case:    asm_emit_sse_rm(s, 0, u8(dst.xmm), src, false, 0x0F, 0x28)
		}
		return
	}
	if dst.kind == .Mem && asm_is_xmm_reg(src) {
		w := dst.width if dst.width != 0 else src.width
		switch w {
		case 4:  asm_emit_sse_rm(s, 0xF3, u8(src.xmm), dst, false, 0x0F, 0x11)
		case 8:  asm_emit_sse_rm(s, 0xF2, u8(src.xmm), dst, false, 0x0F, 0x11)
		case 32: asm_emit_vex_rm(s, 1, false, true, 0, src.xmm, .XMM0, false, dst, 0x11)
		case:    asm_emit_sse_rm(s, 0, u8(src.xmm), dst, false, 0x0F, 0x29)
		}
		return
	}
	if asm_is_xmm_reg(dst) && asm_is_gp_reg(src) {
		w := src.width
		if w == 4 {
			asm_emit_sse_rm(s, 0x66, u8(dst.xmm), src, false, 0x0F, 0x6E)
		} else if w == 8 {
			asm_emit_sse_rm(s, 0x66, u8(dst.xmm), src, true, 0x0F, 0x6E)
		} else { asm_fail(s) }
		return
	}
	if asm_is_gp_reg(dst) && asm_is_xmm_reg(src) {
		w := dst.width
		if w == 4 {
			asm_emit_sse_rm(s, 0x66, u8(src.xmm), dst, false, 0x0F, 0x7E)
		} else if w == 8 {
			asm_emit_sse_rm(s, 0x66, u8(src.xmm), dst, true, 0x0F, 0x7E)
		} else { asm_fail(s) }
		return
	}
	asm_fail(s)
}

// ---------------------------------------------------------------------------
// Body text parsing
// ---------------------------------------------------------------------------

@(private)
asm_split_operands :: proc(text: string) -> [dynamic]string {
	out := make([dynamic]string, 0, 4)
	depth := 0
	in_char := false
	start := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if in_char {
			if c == '\'' && (i == 0 || text[i - 1] != '\\') {
				in_char = false
			}
			continue
		}
		switch c {
		case '\'':
			in_char = true
		case '[', '(':
			depth += 1
		case ']', ')':
			if depth > 0 { depth -= 1 }
		case ',':
			if depth == 0 {
				append(&out, asm_trim(text[start:i]))
				start = i + 1
			}
		}
	}
	if tail := asm_trim(text[start:]); len(tail) > 0 {
		append(&out, tail)
	}
	return out
}

@(private)
asm_define_label :: proc(s: ^Asm_State, name: string) {
	for &l in s.labels {
		if l.name == name {
			if !l.bound {
				l.offset = len(s.e.code)
				l.bound = true
			}
			return
		}
	}
	append(&s.labels, Asm_Label{name = name, offset = len(s.e.code), bound = true})
}

@(private)
asm_resolve_fixups :: proc(s: ^Asm_State) {
	for f in s.fixups {
		target := -1
		for l in s.labels {
			if l.name == f.label && l.bound {
				target = l.offset
				break
			}
		}
		if target < 0 {
			continue // undefined label: leave the zero displacement
		}
		if s.p != nil {
			// Inside a procedure the bytes around the reference may still move
			// (jump relaxation): record the resolved target and patch later.
			append(&s.p.asm_fixups, Asm_Resolved_Fixup{disp_offset = f.offset, target = target, addend = f.addend})
			continue
		}
		diff := i32(target + int(f.addend) - (f.offset + 4))
		patch_u32(s.e, f.offset, u32(diff))
	}
}

// asm_pick_index_scratch picks a GP the template does not bind and the
// current instruction does not otherwise use, for negated-index rewrites.
@(private)
asm_pick_index_scratch :: proc(s: ^Asm_State, ops: []Asm_Operand) -> (Reg, bool) {
	candidates := [8]Reg{.R11, .R10, .R8, .R9, .RCX, .RDX, .RSI, .RDI}
	for cand in candidates {
		used := false
		for b in s.bindings {
			if !b.is_xmm && b.reg == cand {
				used = true
				break
			}
		}
		if used { continue }
		for op in ops {
			if op.kind == .Reg && !op.is_xmm && op.reg == cand { used = true; break }
			if op.kind == .Mem && ((op.has_base && op.base == cand) || (op.has_index && op.index == cand)) { used = true; break }
		}
		if !used {
			return cand, true
		}
	}
	return .RAX, false
}

// asm_emit_line encodes one statement of the body. Returns false when the
// statement could not be represented.
@(private)
asm_emit_line :: proc(s: ^Asm_State, line_in: string) {
	line := asm_trim(line_in)
	if len(line) == 0 {
		return
	}
	// Label definition, possibly followed by an instruction on the same line.
	if line[0] == '.' {
		end := 0
		for end < len(line) && line[end] != ':' && line[end] != ' ' && line[end] != '\t' {
			end += 1
		}
		if end < len(line) && line[end] == ':' {
			asm_define_label(s, line[:end])
			asm_emit_line(s, line[end + 1:])
			return
		}
	}
	if line[0] == '#' {
		asm_emit_directive(s, line)
		return
	}
	// Mnemonic and optional instruction prefixes.
	cur := line
	prefix: u8 = s.pending_prefix
	s.pending_prefix = 0
	for {
		end := 0
		for end < len(cur) && cur[end] != ' ' && cur[end] != '\t' {
			end += 1
		}
		mnemonic := cur[:end]
		rest := asm_trim(cur[end:])
		if len(mnemonic) == 0 {
			if prefix != 0 {
				s.pending_prefix = prefix
			}
			return
		}
		is_prefix := true
		switch mnemonic {
		case "lock":
			prefix = 0xF0
		case "rep", "repe", "repz":
			prefix = 0xF3
		case "repne", "repnz":
			prefix = 0xF2
		case "data16":
			prefix = 0x66
		case:
			is_prefix = false
		}
		if is_prefix {
			cur = rest
			continue
		}
		op_toks := asm_split_operands(rest)
		defer delete(op_toks)
		ops := make([]Asm_Operand, len(op_toks))
		defer delete(ops)
		for t, i in op_toks {
			ops[i] = asm_parse_operand(s, t)
		}
		// Rewrite negated index terms through a scratch copy: copy the
		// index register, bitwise-complement the copy, and use the copy
		// as the SIB index. Because -x == ~x + 1, the displacement grows
		// by the scale: [base - index*scale + disp] ==
		// [base + ~index*scale + disp + scale]. `not` leaves the flags
		// alone (unlike `neg`), so a flag-reading instruction (adc, sbb,
		// setcc, cmovcc, jcc, ...) with a negated index stays correct.
		// The original index register is left untouched.
		for oi in 0 ..< len(ops) {
			if ops[oi].kind != .Mem || !ops[oi].neg_index || !ops[oi].has_index {
				continue
			}
			scratch, sok := asm_pick_index_scratch(s, ops)
			if !sok {
				asm_fail(s)
				return
			}
			if scratch != ops[oi].index {
				mov_r64_r64(s.e, scratch, ops[oi].index)
			}
			not_r64(s.e, scratch)
			ops[oi].disp += i64(ops[oi].scale)
			ops[oi].index = scratch
			ops[oi].neg_index = false
		}
		if len(mnemonic) > 1 && mnemonic[0] == 'j' {
			if _, is_jcc := asm_condition_from_name(mnemonic[1:]); is_jcc || mnemonic == "jmp" {
				asm_emit_jcc(s, mnemonic, ops)
				return
			}
		}
		asm_dispatch(s, mnemonic, ops, prefix)
		return
	}
}

@(private)
asm_emit_directive :: proc(s: ^Asm_State, line: string) {
	// Only `#byte <values>` is meaningful inside a body today.
	if len(line) < 5 || line[1:5] != "byte" {
		return
	}
	rest := asm_trim(line[5:])
	vals := asm_split_operands(rest)
	defer delete(vals)
	for v in vals {
		if n, ok := asm_parse_number(v); ok {
			code_u8(&s.e.code, u8(n))
		} else if n, ok := asm_parse_char(v); ok {
			code_u8(&s.e.code, u8(n))
		}
	}
}

// ---------------------------------------------------------------------------
// Procedure emission
// ---------------------------------------------------------------------------

@(private)
asm_pick_free :: proc(used: []bool, prefer: Reg, pool: []Reg) -> Reg {
	if !used[u8(prefer)] {
		used[u8(prefer)] = true
		return prefer
	}
	for r in pool {
		if !used[u8(r)] {
			used[u8(r)] = true
			return r
		}
	}
	return prefer
}

@(private)
asm_callee_saved :: proc(r: Reg) -> bool {
	#partial switch r {
	case .RBX, .R12, .R13, .R14, .R15:
		return true
	}
	return false
}

@(private)
asm_local_width :: proc(tt: ^types.Table, type_id: types.ID) -> u8 {
	size := types.size_of(tt, type_id)
	switch size {
	case 0, 1: return 1
	case 2: return 2
	case 3, 4: return 4
	case: return 8
	}
}

// asm_is_xmm_type reports whether values of this type marshal through an
// XMM/YMM register in an asm template: scalar floats and vectors. Other
// sizes fall back to the GP path.
@(private)
asm_is_xmm_type :: proc(tt: ^types.Table, type_id: types.ID) -> bool {
	kind := types.kind_of(tt, type_id)
	if kind != .F32 && kind != .F64 && kind != .Simd {
		return false
	}
	switch types.size_of(tt, type_id) {
	case 4, 8, 16, 32: return true
	}
	return false
}

@(private)
asm_type_size_width :: proc(tt: ^types.Table, type_id: types.ID) -> u8 {
	switch types.size_of(tt, type_id) {
	case 1: return 1
	case 2: return 2
	case 4: return 4
	case 8: return 8
	case 16: return 16
	case 32: return 32
	case: return 8
	}
}

@(private)
asm_pick_free_xmm :: proc(used: []bool, prefer: Xmm) -> Xmm {
	if !used[u8(prefer)] {
		used[u8(prefer)] = true
		return prefer
	}
	for i in 0 ..< 16 {
		if !used[i] {
			used[i] = true
			return Xmm(i)
		}
	}
	return prefer
}

@(private)
asm_mem_rbp :: proc(disp: i32, width: u8) -> Asm_Operand {
	return Asm_Operand{kind = .Mem, scale = 1, has_base = true, base = .RBP, disp = i64(disp), width = width}
}

// Load one xmm-class parameter from its frame slot.
@(private)
asm_load_param_xmm :: proc(s: ^Asm_State, pd: ^checked.Procedure, local: int, dst: Xmm, local_offsets: []int) {
	size := types.size_of(s.tt, pd.locals[local].type)
	disp := -i32(local_offsets[local])
	mem := asm_mem_rbp(disp, u8(size))
	switch size {
	case 4:  asm_emit_sse_rm(s, 0xF3, u8(dst), mem, false, 0x0F, 0x10)
	case 8:  asm_emit_sse_rm(s, 0xF2, u8(dst), mem, false, 0x0F, 0x10)
	case 16: asm_emit_sse_rm(s, 0, u8(dst), mem, false, 0x0F, 0x10)
	case 32: asm_emit_vex_rm(s, 1, false, true, 0, dst, .XMM0, false, mem, 0x10)
	case:
		mov_r64_m64(s.e, .RAX, .RBP, disp)
		if size <= 4 {
			movd_xmm_r32(s.e, dst, .RAX)
		} else {
			movq_xmm_r64(s.e, dst, .RAX)
		}
	}
}

// Store one xmm-class result to its named-result slot (or the multi-result
// buffer when there is no local).
@(private)
asm_store_result_xmm :: proc(s: ^Asm_State, pd: ^checked.Procedure, p: ^Proc_Builder, ret_index: int, src: Xmm, local_offsets: []int) {
	ret := pd.returns[ret_index]
	size := types.size_of(s.tt, ret.type)
	mem: Asm_Operand
	if ret.local >= 0 {
		mem = asm_mem_rbp(-i32(local_offsets[ret.local]), u8(size))
	} else if p.is_multi_return {
		mov_r64_m64(s.e, .RCX, .RBP, -i32(p.out_ptr_offset))
		mem = Asm_Operand{kind = .Mem, scale = 1, has_base = true, base = .RCX, disp = i64(p.return_offsets[ret_index]), width = u8(size)}
	} else {
		return
	}
	switch size {
	case 4:  asm_emit_sse_rm(s, 0xF3, u8(src), mem, false, 0x0F, 0x11)
	case 8:  asm_emit_sse_rm(s, 0xF2, u8(src), mem, false, 0x0F, 0x11)
	case 16: asm_emit_sse_rm(s, 0, u8(src), mem, false, 0x0F, 0x11)
	case 32: asm_emit_vex_rm(s, 1, false, true, 0, src, .XMM0, false, mem, 0x11)
	case:
		if size <= 4 {
			movd_r32_xmm(s.e, .RAX, src)
		} else {
			movq_r64_xmm(s.e, .RAX, src)
		}
		mov_m64_r64(s.e, mem.base, i32(mem.disp), .RAX)
	}
}

@(private)
asm_load_param :: proc(s: ^Asm_State, pd: ^checked.Procedure, local: int, dst: Reg, local_offsets: []int) {
	e := s.e
	kind := types.kind_of(s.tt, pd.locals[local].type)
	disp := -i32(local_offsets[local])
	#partial switch kind {
	case .Bool, .U8, .I8, .U16, .I16, .U32, .I32, .Int, .I64, .U64, .I128, .U128:
		emit_load_int_from_mem(e, kind, .RBP, disp)
		if dst != .RAX {
			mov_r64_r64(e, dst, .RAX)
		}
	case:
		// Pointer-like and other one-word values.
		mov_r64_m64(e, dst, .RBP, disp)
	}
}

@(private)
asm_store_result :: proc(s: ^Asm_State, pd: ^checked.Procedure, p: ^Proc_Builder, ret_index: int, src: Reg, local_offsets: []int) {
	e := s.e
	ret := pd.returns[ret_index]
	kind := types.kind_of(s.tt, ret.type)
	if ret.local >= 0 {
		disp := -i32(local_offsets[ret.local])
		#partial switch kind {
		case .Bool, .U8, .I8, .U16, .I16, .U32, .I32, .Int, .I64, .U64, .I128, .U128, .CString, .Pointer, .Multi_Pointer, .Procedure, .Typeid, .Rawptr:
			emit_store_int_reg_to_mem(e, kind, .RBP, disp, src)
		case:
			mov_m64_r64(e, .RBP, disp, src)
		}
	} else if p.is_multi_return {
		mov_r64_m64(e, .RCX, .RBP, -i32(p.out_ptr_offset))
		emit_store_int_reg_to_mem(e, kind, .RCX, i32(p.return_offsets[ret_index]), src)
	}
}

@(private)
asm_find_param :: proc(pd: ^checked.Procedure, name: string) -> int {
	for i in 0 ..< pd.param_count {
		if pd.locals[i].name == name {
			return i
		}
	}
	return -1
}

@(private)
asm_find_return :: proc(pd: ^checked.Procedure, name: string) -> int {
	for r, i in pd.returns {
		if r.name == name {
			return i
		}
	}
	return -1
}

// asm_pick_scratch picks a caller-saved register the template neither binds
// nor clobbers, for internal sequences such as the #align_stack wrapper.
@(private)
asm_pick_scratch :: proc(s: ^Asm_State, clobbers: []string) -> Reg {
	candidates := [8]Reg{.R11, .R10, .RCX, .RDX, .RSI, .RDI, .R8, .R9}
	for c in candidates {
		used := false
		for b in s.bindings {
			if b.reg == c {
				used = true
				break
			}
		}
		if !used {
			for cl in clobbers {
				if reg, _, ok := asm_gpr_from_name(cl); ok && reg == c {
					used = true
					break
				}
			}
		}
		if !used {
			return c
		}
	}
	return .R11
}

// asm_emit_procedure emits the loads, body, stores and any callee-saved
// register preservation for one asm procedure.
@(private)
asm_emit_procedure :: proc(p: ^Proc_Builder, pd: ^checked.Procedure, local_offsets: []int) {
	s := Asm_State{
		p = p,
		e = &p.m.e,
		tt = &p.m.program.types,
		consts = pd.asm_consts[:],
		call_targets = pd.asm_call_targets[:],
	}
	defer delete(s.bindings)
	defer delete(s.labels)
	defer delete(s.fixups)

	n_params := pd.param_count
	n_rets := len(pd.returns)
	in_regs := make([]Reg, n_params)
	defer delete(in_regs)
	in_assigned := make([]bool, n_params)
	defer delete(in_assigned)
	out_regs := make([]Reg, n_rets)
	defer delete(out_regs)
	out_assigned := make([]bool, n_rets)
	defer delete(out_assigned)
	in_is_xmm := make([]bool, n_params)
	defer delete(in_is_xmm)
	in_xmms := make([]Xmm, n_params)
	defer delete(in_xmms)
	out_is_xmm := make([]bool, n_rets)
	defer delete(out_is_xmm)
	out_xmms := make([]Xmm, n_rets)
	defer delete(out_xmms)
	used := make([]bool, 16)
	defer delete(used)
	used_xmm := make([]bool, 16)
	defer delete(used_xmm)

	pool := [8]Reg{.RCX, .RDX, .RSI, .RDI, .R8, .R9, .R10, .R11}

	// Explicitly pinned operands (GP or XMM/YMM register).
	for m in pd.asm_ins {
		if m.is_scratch { continue }
		idx := asm_find_param(pd, m.name)
		if idx < 0 { continue }
		if x, _, ok := asm_simd_reg_from_name(m.reg); ok {
			in_xmms[idx] = x
			in_is_xmm[idx] = true
			in_assigned[idx] = true
			used_xmm[u8(x)] = true
		} else if r, _, ok := asm_gpr_from_name(m.reg); ok {
			in_regs[idx] = r
			in_assigned[idx] = true
			used[u8(r)] = true
		}
	}
	for m in pd.asm_outs {
		idx := asm_find_return(pd, m.name)
		if idx < 0 { continue }
		if x, _, ok := asm_simd_reg_from_name(m.reg); ok {
			out_xmms[idx] = x
			out_is_xmm[idx] = true
			out_assigned[idx] = true
			used_xmm[u8(x)] = true
		} else if r, _, ok := asm_gpr_from_name(m.reg); ok {
			out_regs[idx] = r
			out_assigned[idx] = true
			used[u8(r)] = true
		}
	}
	// Tied in-out pairs share one register.
	for m in pd.asm_ins {
		if m.pair == "" { continue }
		pi := asm_find_param(pd, m.name)
		ri := asm_find_return(pd, m.pair)
		if pi < 0 || ri < 0 { continue }
		if in_assigned[pi] && !out_assigned[ri] {
			out_is_xmm[ri] = in_is_xmm[pi]
			out_xmms[ri] = in_xmms[pi]
			out_regs[ri] = in_regs[pi]
			out_assigned[ri] = true
		} else if !in_assigned[pi] && out_assigned[ri] {
			in_is_xmm[pi] = out_is_xmm[ri]
			in_xmms[pi] = out_xmms[ri]
			in_regs[pi] = out_regs[ri]
			in_assigned[pi] = true
		} else if !in_assigned[pi] && !out_assigned[ri] {
			if asm_is_xmm_type(s.tt, pd.locals[pi].type) || asm_is_xmm_type(s.tt, pd.returns[ri].type) {
				x := asm_pick_free_xmm(used_xmm, .XMM0)
				in_xmms[pi] = x
				in_is_xmm[pi] = true
				in_assigned[pi] = true
				out_xmms[ri] = x
				out_is_xmm[ri] = true
				out_assigned[ri] = true
			} else {
				r := asm_pick_free(used, .RCX, pool[:])
				in_regs[pi] = r
				in_assigned[pi] = true
				out_regs[ri] = r
				out_assigned[ri] = true
			}
		}
	}
	// Remaining results default to RAX (then the pool); float/vector
	// results take XMM registers.
	for i in 0 ..< n_rets {
		if out_assigned[i] { continue }
		if asm_is_xmm_type(s.tt, pd.returns[i].type) {
			out_xmms[i] = asm_pick_free_xmm(used_xmm, .XMM0)
			out_is_xmm[i] = true
		} else {
			out_regs[i] = asm_pick_free(used, .RAX, pool[:])
		}
		out_assigned[i] = true
	}
	// Remaining parameters take free registers.
	for i in 0 ..< n_params {
		if in_assigned[i] { continue }
		if asm_is_xmm_type(s.tt, pd.locals[i].type) {
			in_xmms[i] = asm_pick_free_xmm(used_xmm, .XMM0)
			in_is_xmm[i] = true
		} else {
			in_regs[i] = asm_pick_free(used, .RCX, pool[:])
		}
		in_assigned[i] = true
	}

	// Bind operand names for the body: parameters, results, scratch
	// declarations and register views (`[sd: u32 = s]`).
	for i in 0 ..< n_params {
		name := pd.locals[i].name
		if name == "" || name == "_" { continue }
		if in_is_xmm[i] {
			append(&s.bindings, Asm_Binding{
				name = name,
				reg = in_regs[i],
				width = asm_type_size_width(s.tt, pd.locals[i].type),
				is_xmm = true,
				xmm = in_xmms[i],
			})
		} else {
			append(&s.bindings, Asm_Binding{
				name = name,
				reg = in_regs[i],
				width = asm_local_width(s.tt, pd.locals[i].type),
			})
		}
	}
	for i in 0 ..< n_rets {
		name := pd.returns[i].name
		if name == "" || name == "_" { continue }
		if out_is_xmm[i] {
			append(&s.bindings, Asm_Binding{
				name = name,
				reg = out_regs[i],
				width = asm_type_size_width(s.tt, pd.returns[i].type),
				is_xmm = true,
				xmm = out_xmms[i],
			})
		} else {
			append(&s.bindings, Asm_Binding{
				name = name,
				reg = out_regs[i],
				width = asm_local_width(s.tt, pd.returns[i].type),
			})
		}
	}
	for m in pd.asm_ins {
		if !m.is_scratch { continue }
		if m.reg != "" {
			if x, ww, ok := asm_simd_reg_from_name(m.reg); ok {
				used_xmm[u8(x)] = true
				w := ww
				if m.view_type != types.INVALID && asm_is_xmm_type(s.tt, m.view_type) {
					w = asm_type_size_width(s.tt, m.view_type)
				}
				asm_set_binding(&s, Asm_Binding{name = m.name, width = w, is_xmm = true, xmm = x, is_scratch = true})
			} else if rr, ww, ok := asm_gpr_from_name(m.reg); ok {
				used[u8(rr)] = true
				asm_set_binding(&s, Asm_Binding{name = m.name, reg = rr, width = ww, is_scratch = true})
			}
			// Otherwise it is a register view (`sd: u32 = s`), resolved below.
			continue
		}
		if m.view_type != types.INVALID && asm_is_xmm_type(s.tt, m.view_type) {
			x := asm_pick_free_xmm(used_xmm, .XMM0)
			asm_set_binding(&s, Asm_Binding{name = m.name, width = asm_type_size_width(s.tt, m.view_type), is_xmm = true, xmm = x, is_scratch = true})
			continue
		}
		r := asm_pick_free(used, .RCX, pool[:])
		w := u8(8)
		if m.view_type != types.INVALID {
			w = asm_local_width(s.tt, m.view_type)
		}
		asm_set_binding(&s, Asm_Binding{name = m.name, reg = r, width = w, is_scratch = true})
	}
	// Register views alias another operand's register. Resolve to a fixed point
	// so views may be declared before their target.
	for _ in 0 ..< len(pd.asm_ins) {
		progress := false
		for m in pd.asm_ins {
			if m.reg == "" || m.reg[0] == '%' {
				continue
			}
			if _, already := asm_find_binding(&s, m.name); already {
				continue
			}
			if b, ok := asm_find_binding(&s, m.reg); ok {
				w := b.width
				if m.view_type != types.INVALID {
					if b.is_xmm && asm_is_xmm_type(s.tt, m.view_type) {
						w = asm_type_size_width(s.tt, m.view_type)
					} else if !b.is_xmm {
						w = asm_local_width(s.tt, m.view_type)
					}
				}
				append(&s.bindings, Asm_Binding{name = m.name, reg = b.reg, width = w, is_xmm = b.is_xmm, xmm = b.xmm})
				progress = true
			} else if x, ww, ok := asm_simd_reg_from_name(m.reg); ok {
				w := ww
				if m.view_type != types.INVALID && asm_is_xmm_type(s.tt, m.view_type) {
					w = asm_type_size_width(s.tt, m.view_type)
				}
				append(&s.bindings, Asm_Binding{name = m.name, width = w, is_xmm = true, xmm = x})
				progress = true
			} else if r, w, ok := asm_gpr_from_name(m.reg); ok {
				if m.view_type != types.INVALID {
					w = asm_local_width(s.tt, m.view_type)
				}
				append(&s.bindings, Asm_Binding{name = m.name, reg = r, width = w})
				progress = true
			}
		}
		if !progress {
			break
		}
	}

	// Preserve callee-saved registers that the body clobbers or that operands
	// occupy. Saved into frame slots so rsp alignment is untouched.
	save_regs := make([dynamic]Reg, 0, 4)
	defer delete(save_regs)
	save_offsets := make([dynamic]int, 0, 4)
	defer delete(save_offsets)
	for name in pd.asm_clobbers {
		if r, _, ok := asm_gpr_from_name(name); ok && asm_callee_saved(r) {
			already := false
			for x in save_regs {
				if x == r { already = true }
			}
			if !already {
				append(&save_regs, r)
			}
		}
	}
	for r in in_regs {
		if asm_callee_saved(r) {
			already := false
			for x in save_regs {
				if x == r { already = true }
			}
			if !already {
				append(&save_regs, r)
			}
		}
	}
	for r in out_regs {
		if asm_callee_saved(r) {
			already := false
			for x in save_regs {
				if x == r { already = true }
			}
			if !already {
				append(&save_regs, r)
			}
		}
	}
	for b in s.bindings {
		if asm_callee_saved(b.reg) {
			already := false
			for x in save_regs {
				if x == b.reg { already = true }
			}
			if !already {
				append(&save_regs, b.reg)
			}
		}
	}
	for r in save_regs {
		off := alloc_temp(p, 8)
		append(&save_offsets, off)
		mov_m64_r64(s.e, .RBP, -i32(off), r)
	}

	// Load parameters: %rax-targeted values last so the load sequence's use of
	// rax as scratch cannot clobber a live input.
	for pass in 0 ..< 2 {
		for i in 0 ..< n_params {
			if in_is_xmm[i] {
				if pass == 1 { continue }
				asm_load_param_xmm(&s, pd, i, in_xmms[i], local_offsets)
				continue
			}
			is_rax := in_regs[i] == .RAX
			if pass == 0 && is_rax { continue }
			if pass == 1 && !is_rax { continue }
			asm_load_param(&s, pd, i, in_regs[i], local_offsets)
		}
	}

	// Body. A template that declares '#align_stack' may use the stack: align
	// the stack pointer for the whole body (the template keeps it balanced)
	// and restore it afterwards, so calls see the ABI alignment.
	align_scratch: Reg
	if pd.asm_align_stack {
		align_scratch = asm_pick_scratch(&s, pd.asm_clobbers[:])
		mov_r64_r64(s.e, align_scratch, .RSP)
		// and %rsp, -16
		asm_put(s.e, 0x48, 0x83, 0xE4, 0xF0)
	}
	body := pd.asm_body
	stmt_start := 0
	i := 0
	for i < len(body) {
		c := body[i]
		if c == '\n' || c == ';' {
			asm_emit_line(&s, body[stmt_start:i])
			stmt_start = i + 1
		} else if c == '/' && i + 1 < len(body) && body[i + 1] == '/' {
			asm_emit_line(&s, body[stmt_start:i])
			for i < len(body) && body[i] != '\n' {
				i += 1
			}
			stmt_start = i + 1
		}
		i += 1
	}
	if stmt_start < len(body) {
		asm_emit_line(&s, body[stmt_start:])
	}
	if pd.asm_align_stack {
		mov_r64_r64(s.e, .RSP, align_scratch)
	}

	asm_resolve_fixups(&s)

	// Store results.
	for i in 0 ..< n_rets {
		if out_is_xmm[i] {
			asm_store_result_xmm(&s, pd, p, i, out_xmms[i], local_offsets)
		} else {
			asm_store_result(&s, pd, p, i, out_regs[i], local_offsets)
		}
	}

	// Restore preserved registers.
	for r, i in save_regs {
		mov_r64_m64(s.e, r, .RBP, -i32(save_offsets[i]))
	}
}
