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
// syscall, atomic, cpuid and rdtsc style code. Anything that cannot be encoded
// emits UD2 so unsupported code faults loudly instead of silently running the
// wrong instruction.

import "core:fmt"

import checked "../../checked"
import types "../../types"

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
	// Immediate operand.
	imm: i64,
	// Memory operand: [base + index*scale + disp], or RIP-relative to a
	// local label when rip_label is set.
	has_base: bool,
	base: Reg,
	has_index: bool,
	index: Reg,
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
asm_xmm_from_name :: proc(name: string) -> (Xmm, bool) {
	n := name
	if len(n) > 0 && n[0] == '%' {
		n = n[1:]
	}
	if len(n) < 4 || n[0] != 'x' || n[1] != 'm' || n[2] != 'm' {
		return .XMM0, false
	}
	digits := n[3:]
	v := 0
	for c in digits {
		if c < '0' || c > '9' {
			return .XMM0, false
		}
		v = v * 10 + int(c - '0')
	}
	if v > 15 {
		return .XMM0, false
	}
	return Xmm(v), true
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
	for b in bytes {
		append(&e.code, b)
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
	append(&s.e.code, rex)
}

// asm_emit_rm emits `opcode` followed by a ModRM operand for `rm` (register or
// memory), with `reg_field` in ModRM.reg. The width selects the operand-size
// prefix and REX.W.
@(private)
asm_emit_rm :: proc(s: ^Asm_State, width: u8, reg_field: u8, rm: Asm_Operand, opcode: ..u8) {
	e := s.e
	if width == 2 {
		append(&e.code, 0x66)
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
		append(&e.code, b)
	}
	if rm.kind == .Reg {
		append(&e.code, 0xC0 | ((reg_field & 0x07) << 3) | (u8(rm.reg) & 0x07))
	} else {
		asm_emit_mem(s, reg_field, rm)
	}
}

@(private)
asm_emit_mem :: proc(s: ^Asm_State, reg_field: u8, mem: Asm_Operand) {
	e := s.e
	if mem.rip_label != "" {
		append(&e.code, ((reg_field & 0x07) << 3) | 0x05) // mod=00 rm=101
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
		append(&e.code, ((reg_field & 0x07) << 3) | 0x04)
		append(&e.code, 0x25) // no index, no base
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
	append(&e.code, (mod << 6) | ((reg_field & 0x07) << 3) | rm)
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
		append(&e.code, (scale_bits << 6) | (index << 3) | base_field)
	}
	if mod == 1 {
		append(&e.code, u8(i8(disp)))
	} else if mod == 2 || (mod == 0 && (!has_base || (u8(mem.base) & 0x07) == 5)) {
		emit_u32(e, u32(i32(disp)))
	}
}

@(private)
asm_emit_imm :: proc(e: ^Emitter, width: u8, imm: i64) {
	if width == 1 {
		append(&e.code, u8(imm))
	} else if width == 2 {
		append(&e.code, u8(imm), u8(u16(imm) >> 8))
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
			append(&s.e.code, u8(count.imm))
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
	if x, ok := asm_xmm_from_name(text); ok {
		return Asm_Operand{kind = .Reg, is_xmm = true, xmm = x, width = 16}, true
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
					return false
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
		if sign < 0 || mem.has_index {
			return false
		}
		scale := imm.imm
		if scale != 1 && scale != 2 && scale != 4 && scale != 8 {
			return false
		}
		mem.index = reg.reg
		mem.has_index = true
		mem.scale = u8(scale)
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
		case "movsb", "movsw", "movsd", "movsq", "stosb", "stosw", "stosd", "stosq",
		     "lodsb", "lodsw", "lodsd", "lodsq", "scasb", "scasw", "scasd", "scasq",
		     "cmpsb", "cmpsw", "cmpsd", "cmpsq":
			if prefix != 0 {
				append(&e.code, prefix)
			}
			asm_string_op(s, mnemonic)
			return
		}
	}
	// String instructions and anywhere a prefix applies first.
	if prefix != 0 {
		append(&e.code, prefix)
	}

	if info, ok := asm_alu_info(mnemonic); ok {
		if len(ops) == 2 {
			asm_emit_alu(s, mnemonic, info, ops[0], ops[1])
		} else {
			asm_fail(s)
		}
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
					append(&e.code, u8(ops[2].imm))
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
			append(&e.code, 0x68)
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
			append(&e.code, mandatory)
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
			append(&s.p.m.call_fixups, Call_Fixup{disp_offset = off, callee = ops[0].proc_index})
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
			append(&e.code, 0xC2)
			append(&e.code, u8(ops[0].imm), u8(u16(ops[0].imm) >> 8))
		} else {
			asm_fail(s)
		}
	case "leave":
		append(&e.code, 0xC9)
	case "nop":
		nop(e)
	case "hlt":
		append(&e.code, 0xF4)
	case "int3":
		append(&e.code, 0xCC)
	case "int":
		if len(ops) == 1 && ops[0].kind == .Imm {
			append(&e.code, 0xCD, u8(ops[0].imm))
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
	case "pushf", "pushfq":
		asm_put(e, 0x9C)
	case "popf", "popfq":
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
	case "movsb", "movsw", "movsd", "movsq":
		if len(ops) == 0 {
			asm_string_op(s, mnemonic)
		} else {
			asm_fail(s)
		}
	case "stosb", "stosw", "stosd", "stosq":
		asm_string_op(s, mnemonic)
	case "lodsb", "lodsw", "lodsd", "lodsq":
		asm_string_op(s, mnemonic)
	case "scasb", "scasw", "scasd", "scasq":
		asm_string_op(s, mnemonic)
	case "cmpsb", "cmpsw", "cmpsd", "cmpsq":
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
			append(&e.code, u8(ops[1].imm))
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
			append(&e.code, u8(ops[2].imm))
		} else if ops[2].kind == .Reg && ops[2].reg == .RCX {
			asm_emit_rm(s, width, u8(ops[1].reg), ops[0], 0x0F, opcode + 1)
		} else {
			asm_fail(s)
		}
	case "enter":
		if len(ops) == 2 && ops[0].kind == .Imm && ops[1].kind == .Imm {
			append(&e.code, 0xC8, u8(ops[0].imm), u8(u16(ops[0].imm) >> 8), u8(ops[1].imm))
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
	case "movsb": op = 0xA4
	case "movsw": op = 0xA5; w = 2
	case "movsd": op = 0xA5
	case "movsq": op = 0xA5; w = 8
	case "stosb": op = 0xAA
	case "stosw": op = 0xAB; w = 2
	case "stosd": op = 0xAB
	case "stosq": op = 0xAB; w = 8
	case "lodsb": op = 0xAC
	case "lodsw": op = 0xAD; w = 2
	case "lodsd": op = 0xAD
	case "lodsq": op = 0xAD; w = 8
	case "scasb": op = 0xAE
	case "scasw": op = 0xAF; w = 2
	case "scasd": op = 0xAF
	case "scasq": op = 0xAF; w = 8
	case "cmpsb": op = 0xA6
	case "cmpsw": op = 0xA7; w = 2
	case "cmpsd": op = 0xA7
	case "cmpsq": op = 0xA7; w = 8
	case: asm_fail(s); return
	}
	if w == 2 {
		append(&e.code, 0x66)
	} else if w == 8 {
		append(&e.code, 0x48)
	}
	append(&e.code, op)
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
			append(&e.code, 0xC0 | ((u8(cr) & 7) << 3) | (u8(gpr) & 7))
		} else {
			asm_put(e, 0x0F, 0x22)
			append(&e.code, 0xC0 | ((u8(cr) & 7) << 3) | (u8(gpr) & 7))
		}
		return
	}

	width := asm_pick_width(ops)

	if dst.kind == .Reg && src.kind == .Reg {
		if dst.is_xmm || src.is_xmm {
			asm_emit_mov_xmm(s, dst, src)
			return
		}
		asm_emit_rm(s, width, u8(src.reg), dst, 0x88 + (1 if width != 1 else 0))
	} else if dst.kind == .Reg && src.kind == .Mem {
		asm_emit_rm(s, width, u8(dst.reg), src, 0x8A + (1 if width != 1 else 0))
	} else if dst.kind == .Mem && src.kind == .Reg {
		asm_emit_rm(s, width, u8(src.reg), dst, 0x88 + (1 if width != 1 else 0))
	} else if dst.kind == .Reg && src.kind == .Imm {
		if width == 1 {
			asm_rex(s, false, false, false, (u8(dst.reg) & 8) != 0, true)
			append(&e.code, 0xB0 + (u8(dst.reg) & 7))
			append(&e.code, u8(src.imm))
		} else if width == 2 {
			append(&e.code, 0x66)
			asm_rex(s, false, false, false, (u8(dst.reg) & 8) != 0, false)
			append(&e.code, 0xB8 + (u8(dst.reg) & 7))
			append(&e.code, u8(src.imm), u8(u16(src.imm) >> 8))
		} else if width == 4 {
			asm_rex(s, false, false, false, (u8(dst.reg) & 8) != 0, false)
			append(&e.code, 0xB8 + (u8(dst.reg) & 7))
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
	e := s.e
	if dst.kind == .Reg && src.kind == .Reg && dst.is_xmm && src.is_xmm {
		// movaps xmm, xmm
		asm_rex(s, false, (u8(dst.xmm) & 8) != 0, false, (u8(src.xmm) & 8) != 0, false)
		asm_put(e, 0x0F, 0x28, 0xC0 | ((u8(dst.xmm) & 7) << 3) | (u8(src.xmm) & 7))
		return
	}
	if dst.kind == .Reg && dst.is_xmm && src.kind == .Reg && !src.is_xmm {
		// movq xmm, r64
		asm_put(e, 0x66)
		asm_rex(s, true, (u8(dst.xmm) & 8) != 0, false, (u8(src.reg) & 8) != 0, false)
		asm_put(e, 0x0F, 0x6E, 0xC0 | ((u8(dst.xmm) & 7) << 3) | (u8(src.reg) & 7))
		return
	}
	if dst.kind == .Reg && !dst.is_xmm && src.kind == .Reg && src.is_xmm {
		// movq r64, xmm
		asm_put(e, 0x66)
		asm_rex(s, true, (u8(src.xmm) & 8) != 0, false, (u8(dst.reg) & 8) != 0, false)
		asm_put(e, 0x0F, 0x7E, 0xC0 | ((u8(src.xmm) & 7) << 3) | (u8(dst.reg) & 7))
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
		diff := i32(target + int(f.addend) - (f.offset + 4))
		patch_u32(s.e, f.offset, u32(diff))
	}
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
			append(&s.e.code, u8(n))
		} else if n, ok := asm_parse_char(v); ok {
			append(&s.e.code, u8(n))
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
	used := make([]bool, 16)
	defer delete(used)

	pool := [8]Reg{.RCX, .RDX, .RSI, .RDI, .R8, .R9, .R10, .R11}

	// Explicitly pinned operands.
	for m in pd.asm_ins {
		if m.is_scratch { continue }
		idx := asm_find_param(pd, m.name)
		if idx < 0 { continue }
		if r, _, ok := asm_gpr_from_name(m.reg); ok {
			in_regs[idx] = r
			in_assigned[idx] = true
			used[u8(r)] = true
		}
	}
	for m in pd.asm_outs {
		idx := asm_find_return(pd, m.name)
		if idx < 0 { continue }
		if r, _, ok := asm_gpr_from_name(m.reg); ok {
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
			out_regs[ri] = in_regs[pi]
			out_assigned[ri] = true
		} else if !in_assigned[pi] && out_assigned[ri] {
			in_regs[pi] = out_regs[ri]
			in_assigned[pi] = true
		} else if !in_assigned[pi] && !out_assigned[ri] {
			r := asm_pick_free(used, .RCX, pool[:])
			in_regs[pi] = r
			in_assigned[pi] = true
			out_regs[ri] = r
			out_assigned[ri] = true
		}
	}
	// Remaining results default to RAX (then the pool).
	for i in 0 ..< n_rets {
		if out_assigned[i] { continue }
		out_regs[i] = asm_pick_free(used, .RAX, pool[:])
		out_assigned[i] = true
	}
	// Remaining parameters take free registers.
	for i in 0 ..< n_params {
		if in_assigned[i] { continue }
		in_regs[i] = asm_pick_free(used, .RCX, pool[:])
		in_assigned[i] = true
	}

	// Bind operand names for the body: parameters, results, scratch
	// declarations and register views (`[sd: u32 = s]`).
	for i in 0 ..< n_params {
		name := pd.locals[i].name
		if name == "" || name == "_" { continue }
		append(&s.bindings, Asm_Binding{
			name = name,
			reg = in_regs[i],
			width = asm_local_width(s.tt, pd.locals[i].type),
		})
	}
	for i in 0 ..< n_rets {
		name := pd.returns[i].name
		if name == "" || name == "_" { continue }
		append(&s.bindings, Asm_Binding{
			name = name,
			reg = out_regs[i],
			width = asm_local_width(s.tt, pd.returns[i].type),
		})
	}
	for m in pd.asm_ins {
		if !m.is_scratch { continue }
		if m.reg != "" {
			if rr, ww, ok := asm_gpr_from_name(m.reg); ok {
				used[u8(rr)] = true
				asm_set_binding(&s, Asm_Binding{name = m.name, reg = rr, width = ww, is_scratch = true})
			}
			// Otherwise it is a register view (`sd: u32 = s`), resolved below.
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
					w = asm_local_width(s.tt, m.view_type)
				}
				append(&s.bindings, Asm_Binding{name = m.name, reg = b.reg, width = w, is_xmm = b.is_xmm, xmm = b.xmm})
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
		asm_store_result(&s, pd, p, i, out_regs[i], local_offsets)
	}

	// Restore preserved registers.
	for r, i in save_regs {
		mov_r64_m64(s.e, r, .RBP, -i32(save_offsets[i]))
	}
}
