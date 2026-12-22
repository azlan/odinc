// asm_validate.odin: checking of inline `asm` template bodies.
//
// The asm body is opaque text for the emitter, but it is still a program: the
// reference checker validates every instruction against the target's encoding
// table, follows the template's control flow (a `-> !` template must not fall
// through, a returning one needs a path that returns), and proves that every
// output is written on every path that leaves the template. odinc used to
// accept all of it and let the emitter emit UD2 for an unmatched form, so a
// mistake in a template was a runtime SIGILL instead of a compile error.
//
// This port covers the amd64 mnemonics odinc encodes. A mnemonic outside the
// form table is only checked for existence (its operand forms are left to the
// emitter), so the table can grow without touching the rest of the machinery.
package sema

import "core:fmt"
import "core:strings"
import "../ast"
import "../checked"
import "../diag"
import "../types"

// ---------------------------------------------------------------------------
// Scanning the body text

@(private="file")
Asm_OKind :: enum u8 {
	Invalid,
	Register, // %rax, %xmm0, ...
	Ident,    // parameter, constant, procedure or label name
	Immediate,
	Memory,
	Label, // .done
	Shift, // r << 2, r >> cl
	Lane,  // v[1]
	Group, // {a, b}
	Paren,
	Other,
}

@(private="file")
Asm_Term :: struct {
	text: string,
	scale: i64,
	scale_op: u8, // 0 none, '*', '<', '>'
	sign: i8,
}

@(private="file")
Asm_Op :: struct {
	kind: Asm_OKind,
	text: string,
	pos: int,
	// Memory operand: base/index/displacement terms plus `[...]:type` and
	// `#pre`/`#post` writeback.
	mem_writeback: u8, // 0 none, 1 pre, 2 post
	mem_terms: [4]Asm_Term,
	mem_term_count: u8,
	mem_type: string,
	// Shift operand.
	shift_op: u8,
	shift_amt: string,
}

@(private="file")
Asm_Instr :: struct {
	prefix: string,
	mnemonic: string,
	pos: int,
	ops: [6]Asm_Op,
	op_count: u8,
	// Label declaration (`.name:`) or directive (`#name ...`) line.
	label: string,
	label_pos: int,
	is_directive: bool,
	directive: string,
}

@(private="file")
asm_is_ident_start :: proc(ch: u8) -> bool {
	return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
}

@(private="file")
asm_is_ident_char :: proc(ch: u8) -> bool {
	return asm_is_ident_start(ch) || (ch >= '0' && ch <= '9') || ch == '$'
}

@(private="file")
asm_skip_ws :: proc(s: string) -> int {
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r') {
		i += 1
	}
	return i
}

@(private="file")
asm_trim_right :: proc(s: string) -> string {
	end := len(s)
	for end > 0 && (s[end-1] == ' ' || s[end-1] == '\t' || s[end-1] == '\r') {
		end -= 1
	}
	return s[:end]
}

@(private="file")
asm_read_word :: proc(s: string) -> (word: string, n: int) {
	if len(s) == 0 || !asm_is_ident_start(s[0]) {
		return "", 0
	}
	i := 1
	for i < len(s) && asm_is_ident_char(s[i]) {
		i += 1
	}
	return s[:i], i
}

@(private="file")
asm_parse_int :: proc(text: string) -> (i64, bool) {
	s := text
	sign: i64 = 1
	if len(s) > 0 && (s[0] == '-' || s[0] == '+') {
		if s[0] == '-' {
			sign = -1
		}
		s = s[1:]
	}
	if len(s) == 0 {
		return 0, false
	}
	if s[0] == '\'' && len(s) >= 3 && s[len(s)-1] == '\'' {
		// rune literal
		v, ok := asm_rune_value(s)
		if !ok {
			return 0, false
		}
		return sign * i64(v), true
	}
	base: i64 = 10
	if len(s) > 2 && s[0] == '0' {
		switch s[1] {
		case 'x', 'X': base = 16; s = s[2:]
		case 'b', 'B': base = 2; s = s[2:]
		case 'o', 'O': base = 8; s = s[2:]
		}
	}
	v: i64 = 0
	for ch in s {
		d: i64
		switch {
		case ch >= '0' && ch <= '9': d = i64(ch - '0')
		case ch >= 'a' && ch <= 'f': d = i64(ch - 'a' + 10)
		case ch >= 'A' && ch <= 'F': d = i64(ch - 'A' + 10)
		case ch == '_': continue
		case: return 0, false
		}
		if d >= base {
			return 0, false
		}
		v = v * base + d
	}
	return sign * v, true
}

// asm_rune_value decodes a simple rune literal.
@(private="file")
asm_rune_value :: proc(s: string) -> (v: u32, ok: bool) {
	if len(s) < 3 || s[0] != '\'' {
		return 0, false
	}
	ch := s[1]
	if ch == '\\' && len(s) >= 4 {
		switch s[2] {
		case 'n': return u32('\n'), true
		case 't': return u32('\t'), true
		case 'r': return u32('\r'), true
		case '0': return 0, true
		case '\\': return u32('\\'), true
		case '\'': return u32('\''), true
		}
		return 0, false
	}
	return u32(ch), true
}

@(private="file")
asm_parse_memory :: proc(op: ^Asm_Op, text: string) {
	// text starts with '[' at op.pos.
	close := len(text) - 1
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
	inside := text[1:close]
	rest := text[close+1:]
	if lead := asm_skip_ws(rest); lead < len(rest) && rest[lead] == ':' {
		op.mem_type = strings.trim_space(rest[lead+1:])
	}
	// Split the terms on top-level '+'/'-'.
	start := 0
	sign: i8 = 1
	depth = 0
	for k in 0 ..= len(inside) {
		split := k == len(inside)
		if !split && depth == 0 {
			split = inside[k] == '+' || inside[k] == '-'
		}
		if !split {
			switch inside[k] {
			case '[', '(', '{': depth += 1
			case ']', ')', '}': depth -= 1 if depth > 0 else 0
			}
			continue
		}
		term_text := strings.trim_space(inside[start:k])
		if len(term_text) > 0 && op.mem_term_count < 4 {
			term := Asm_Term{sign = sign}
			// A scale operator inside the term.
			scale_at := -1
			scale_len := 0
			scale_op: u8 = 0
			d2 := 0
			for i in 0 ..< len(term_text) {
				ch := term_text[i]
				if ch == '[' || ch == '(' {
					d2 += 1
				} else if ch == ']' || ch == ')' {
					d2 -= 1 if d2 > 0 else 0
				} else if d2 == 0 && ch == '*' {
					scale_at = i; scale_len = 1; scale_op = '*'
					break
				} else if d2 == 0 && (ch == '<' || ch == '>') && i+1 < len(term_text) && term_text[i+1] == ch {
					scale_at = i; scale_len = 2; scale_op = ch
					break
				}
			}
			if scale_at >= 0 {
				term.text = strings.trim_space(term_text[:scale_at])
				if v, ok := asm_parse_int(strings.trim_space(term_text[scale_at+scale_len:])); ok {
					term.scale = v
				}
				term.scale_op = scale_op
			} else {
				term.text = term_text
			}
			op.mem_terms[op.mem_term_count] = term
			op.mem_term_count += 1
		}
		if k < len(inside) {
			sign = 1 if inside[k] == '+' else -1
			start = k + 1
		}
	}
}

@(private="file")
asm_parse_op :: proc(text_in: string, pos: int) -> Asm_Op {
	op := Asm_Op{pos = pos}
	text := asm_trim_right(text_in)
	op.text = text
	if len(text) == 0 {
		return op
	}
	if text[0] == '#' {
		word, n := asm_read_word(text[1:])
		if word == "pre" || word == "post" {
			op.mem_writeback = 1 if word == "pre" else 2
			rest := text[1+n:]
			lead := asm_skip_ws(rest)
			rest = rest[lead:]
			if len(rest) > 0 && rest[0] == '[' {
				mem := asm_parse_op(rest, pos + 1 + n + lead)
				mem.mem_writeback = op.mem_writeback
				return mem
			}
		}
		op.kind = .Other
		return op
	}
	switch {
	case text[0] == '[':
		op.kind = .Memory
		asm_parse_memory(&op, text)
	case text[0] == '%':
		op.kind = .Register
		word, _ := asm_read_word(text[1:])
		op.text = word
	case text[0] == '.':
		op.kind = .Label
		word, _ := asm_read_word(text[1:])
		op.text = word
	case text[0] == '{':
		op.kind = .Group
	case text[0] == '(':
		op.kind = .Paren
	case text[0] == '\'':
		op.kind = .Immediate
	case text[0] == '-' || text[0] == '+' || (text[0] >= '0' && text[0] <= '9'):
		op.kind = .Immediate
	case asm_is_ident_start(text[0]):
		word, n := asm_read_word(text)
		rest := text[n:]
		if len(rest) > 0 && rest[0] == '.' && text[0] != '.' {
			// package-qualified name: libc.strlen
			op.kind = .Ident
			op.text = text
			return op
		}
		lead := asm_skip_ws(rest)
		rest = rest[lead:]
		if len(rest) >= 2 && rest[0] == '<' && rest[1] == '<' {
			op.kind = .Shift
			op.shift_op = '<'
			op.shift_amt = strings.trim_space(rest[2:])
			op.text = word
		} else if len(rest) >= 2 && rest[0] == '>' && rest[1] == '>' {
			op.kind = .Shift
			op.shift_op = '>'
			op.shift_amt = strings.trim_space(rest[2:])
			op.text = word
		} else if len(rest) > 0 && rest[0] == '[' {
			op.kind = .Lane
			op.text = word
		} else {
			op.kind = .Ident
			op.text = word
		}
	case:
		op.kind = .Other
	}
	return op
}

@(private="file")
asm_scan_line :: proc(out: ^[dynamic]Asm_Instr, line: string, base: int) {
	rest := line
	pos := base
	s := asm_skip_ws(rest)
	rest = rest[s:]
	pos += s
	// Leading labels (possibly several, and a trailing instruction).
	for len(rest) > 0 && rest[0] == '.' {
		colon := strings.index_byte(rest, ':')
		if colon < 0 {
			break
		}
		append(out, Asm_Instr{label = rest[1:colon], label_pos = pos})
		rest = rest[colon+1:]
		s = asm_skip_ws(rest)
		rest = rest[s:]
		pos += colon + 1 + s
	}
	if len(rest) == 0 {
		return
	}
	if rest[0] == '#' {
		word, _ := asm_read_word(rest[1:])
		append(out, Asm_Instr{is_directive = true, directive = word, pos = pos})
		return
	}
	// Prefix words (`lock`, `rep`, ...) stand on their own or before a mnemonic.
	prefix := ""
	for {
		word, n := asm_read_word(rest)
		if n == 0 || !asm_is_prefix_word(word) {
			break
		}
		after := rest[n:]
		if len(strings.trim_space(after)) == 0 {
			// A prefix alone on its line applies to the next instruction.
			append(out, Asm_Instr{prefix = word, mnemonic = "", pos = pos})
			return
		}
		prefix = word
		s = asm_skip_ws(after)
		rest = after[s:]
		pos += n + s
	}
	mnemonic, mlen := asm_read_word(rest)
	if mlen == 0 {
		return
	}
	instr := Asm_Instr{prefix = prefix, mnemonic = mnemonic, pos = pos}
	rest = rest[mlen:]
	base_ops := pos + mlen
	// Split the operands on top-level commas.
	start := 0
	depth := 0
	for k in 0 ..= len(rest) {
		split := k == len(rest)
		if !split && depth == 0 {
			split = rest[k] == ','
		}
		if !split {
			switch rest[k] {
			case '[', '(', '{': depth += 1
			case ']', ')', '}': depth -= 1 if depth > 0 else 0
			}
			continue
		}
		part := rest[start:k]
		lead := asm_skip_ws(part)
		part = part[lead:]
		if len(part) > 0 && instr.op_count < 6 {
			instr.ops[instr.op_count] = asm_parse_op(part, base_ops + start + lead)
			instr.op_count += 1
		}
		start = k + 1
	}
	append(out, instr)
}

@(private="file")
asm_scan_body :: proc(out: ^[dynamic]Asm_Instr, body: string, body_pos: int) {
	line_start := 0
	for i in 0 ..= len(body) {
		if i < len(body) && body[i] != '\n' && body[i] != ';' {
			continue
		}
		line := body[line_start:i]
		line_pos := line_start
		line_start = i + 1
		if ci := strings.index(line, "//"); ci >= 0 {
			line = line[:ci]
		}
		asm_scan_line(out, line, body_pos + line_pos)
	}
}

@(private="file")
asm_is_prefix_word :: proc(w: string) -> bool {
	switch w {
	case "lock", "rep", "repe", "repz", "repne", "repnz", "data16", "rex", "vex", "evex",
	     "es", "cs", "ss", "ds", "fs", "gs":
		return true
	}
	return false
}

// ---------------------------------------------------------------------------
// Bindings: the template's parameters, outputs, scratch and view declarations

@(private="file")
Asm_Reg_Class :: enum u8 { None, Gpr, Xmm, Ymm, Mask, St, Mmx }

@(private="file")
Asm_Bind :: struct {
	name: string,
	reg: string, // canonical register family, "" when unpinned
	width: int, // declared width in bits
	class: Asm_Reg_Class,
	is_output: bool,
	is_tied: bool,
	is_scratch: bool,
	pos: int,
	is_never: bool, // procedure-typed parameter returning !
}

@(private="file")
asm_type_width :: proc(tt: ^types.Table, id: types.ID) -> int {
	if id == types.INVALID || id == types.VOID {
		return 0
	}
	sz := types.size_of(tt, id)
	if sz <= 0 {
		return 0
	}
	return sz * 8
}

@(private="file")
asm_type_class :: proc(tt: ^types.Table, id: types.ID) -> Asm_Reg_Class {
	if id == types.INVALID {
		return .None
	}
	k := types.kind_of(tt, id)
	#partial switch k {
	case .F32, .F64, .F16, .Complex64, .Complex128:
		return .Xmm
	case .Simd:
		w := asm_type_width(tt, id)
		if w > 128 {
			return .Ymm
		}
		return .Xmm
	case .Bit_Set:
		return .Gpr
	case:
		return .Gpr
	}
}

// asm_proc_type_expr_is_never reports whether a `proc(...) -> !` type
// expression returns never.
@(private="file")
asm_proc_type_expr_is_never :: proc(te: ^ast.Type_Expr) -> bool {
	if te == nil || te.kind != .Procedure {
		return false
	}
	for r in te.proc_returns {
		if r.type_expr != nil && r.type_expr.kind == .Named && r.type_expr.name == "never" {
			return true
		}
	}
	return false
}

@(private="file")
asm_find_bind :: proc(binds: []Asm_Bind, name: string) -> int {
	for b, i in binds {
		if b.name == name {
			return i
		}
	}
	return -1
}

@(private="file")
asm_build_bindings :: proc(c: ^Checker, apd: ^ast.Proc, cp: ^checked.Procedure, out: ^[dynamic]Asm_Bind) {
	tt := &c.program.types
	local_type :: proc(cp: ^checked.Procedure, name: string) -> types.ID {
		for l in cp.locals {
			if l.name == name {
				return l.type
			}
		}
		return types.INVALID
	}
	pin_of :: proc(apd: ^ast.Proc, name: string) -> (reg: string, tied: bool, scratch: bool) {
		for am in apd.asm_ins {
			if am.name == name {
				return am.reg, am.pair != "", am.is_scratch
			}
		}
		for am in apd.asm_outs {
			if am.name == name {
				return am.reg, am.pair != "", am.is_scratch
			}
		}
		return "", false, false
	}

	for p in apd.params {
		nm := p.name
		if len(nm) > 1 && nm[0] == '$' {
			nm = nm[1:]
		}
		if nm == "" || nm == "_" {
			continue
		}
		b := Asm_Bind{name = nm, pos = p.name_pos}
		tid := local_type(cp, nm)
		b.width = asm_type_width(tt, tid)
		b.class = asm_type_class(tt, tid)
		b.reg, b.is_tied, b.is_scratch = pin_of(apd, nm)
		b.reg = asm_reg_canonical(b.reg) if b.reg != "" else ""
		b.is_never = asm_proc_type_expr_is_never(p.type_expr)
		// A width view (`[sd: u32 = s]`) overrides the declared width.
		for am, ai in apd.asm_ins {
			if am.name == nm && ai < len(cp.asm_ins) && cp.asm_ins[ai].view_type != types.INVALID {
				b.width = asm_type_width(tt, cp.asm_ins[ai].view_type)
				b.class = asm_type_class(tt, cp.asm_ins[ai].view_type)
			}
		}
		append(out, b)
	}
	for r in apd.returns {
		if r.name == "" || r.name == "_" {
			continue
		}
		if asm_find_bind(out[:], r.name) >= 0 {
			continue
		}
		b := Asm_Bind{name = r.name, pos = r.name_pos, is_output = true}
		tid := local_type(cp, r.name)
		b.width = asm_type_width(tt, tid)
		b.class = asm_type_class(tt, tid)
		b.reg, b.is_tied, b.is_scratch = pin_of(apd, r.name)
		b.reg = asm_reg_canonical(b.reg) if b.reg != "" else ""
		append(out, b)
	}
	// Scratch declarations, views and tied inputs that are not parameters.
	for am, ai in apd.asm_ins {
		if am.name == "" || am.name == "_" || asm_find_bind(out[:], am.name) >= 0 {
			continue
		}
		b := Asm_Bind{name = am.name, pos = apd.pos, is_scratch = am.is_scratch, is_tied = am.pair != ""}
		tid := local_type(cp, am.name)
		b.width = asm_type_width(tt, tid)
		b.class = asm_type_class(tt, tid)
		if ai < len(cp.asm_ins) && cp.asm_ins[ai].view_type != types.INVALID {
			b.width = asm_type_width(tt, cp.asm_ins[ai].view_type)
			b.class = asm_type_class(tt, cp.asm_ins[ai].view_type)
		}
		b.reg = asm_reg_canonical(am.reg) if am.reg != "" else ""
		append(out, b)
	}
	// A view's `reg` field names its source binding, not a register: inherit
	// the source's pin (the reference checker resolves a view to its source).
	for &b in out {
		for _ in 0 ..< 4 {
			if b.reg == "" {
				break
			}
			if w, _, _ := asm_reg_info(b.reg); w != 0 {
				break
			}
			si := asm_find_bind(out[:], b.reg)
			if si < 0 || out[si].reg == "" || out[si].reg == b.reg {
				break
			}
			b.reg = out[si].reg
		}
	}
}

// ---------------------------------------------------------------------------
// Register names

@(private="file")
asm_reg_info :: proc(name_in: string) -> (width: int, class: Asm_Reg_Class, high_byte: bool) {
	name := name_in
	if len(name) > 0 && name[0] == '%' {
		name = name[1:]
	}
	switch name {
	case "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil", "r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b":
		return 8, .Gpr, false
	case "ah", "ch", "dh", "bh":
		return 8, .Gpr, true
	case "ax", "cx", "dx", "bx", "sp", "bp", "si", "di", "r8w", "r9w", "r10w", "r11w", "r12w", "r13w", "r14w", "r15w":
		return 16, .Gpr, false
	case "eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi", "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d":
		return 32, .Gpr, false
	case "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15":
		return 64, .Gpr, false
	}
	if strings.has_prefix(name, "xmm") {
		return 128, .Xmm, false
	}
	if strings.has_prefix(name, "ymm") {
		return 256, .Ymm, false
	}
	if strings.has_prefix(name, "zmm") {
		return 512, .Ymm, false
	}
	if strings.has_prefix(name, "st") {
		return 80, .St, false
	}
	if strings.has_prefix(name, "mm") {
		return 64, .Mmx, false
	}
	if len(name) >= 2 && name[0] == 'k' && name[1] >= '0' && name[1] <= '7' {
		return 64, .Mask, false
	}
	if strings.has_prefix(name, "cr") || strings.has_prefix(name, "dr") {
		return 64, .Gpr, false
	}
	if name == "rflags" || name == "flags" || name == "eflags" {
		return 64, .Gpr, false
	}
	return 0, .None, false
}

// asm_operand_reg is the physical register family an operand names, directly
// or through its pin.
@(private="file")
asm_operand_reg :: proc(op: ^Asm_Op, binds: []Asm_Bind) -> string {
	if op.kind == .Register {
		return asm_reg_canonical(op.text)
	}
	if op.kind == .Ident {
		if bi := asm_find_bind(binds, op.text); bi >= 0 {
			return binds[bi].reg
		}
	}
	return ""
}

// ---------------------------------------------------------------------------
// Mnemonic set and encoding forms

@(private="file")
asm_is_known_mnemonic :: proc(m: string) -> bool {
	for known in asm_amd64_mnemonics {
		if known == m {
			return true
		}
	}
	return false
}

@(private="file")
Asm_Slot :: enum u8 {
	None,
	R8, R16, R32, R64,
	RM8, RM16, RM32, RM64, RM,
	Mem, Mem8, Mem16, Mem32, Mem64,
	Imm8, Imm16, Imm32, Imm64, Imm,
	Cl,
	Xmm, XmmRM, Ymm, YmmRM,
	Reg, Rel8, Rel32, Label,
}

@(private="file")
Asm_Form :: struct {
	a, b, c, d: Asm_Slot,
}

@(private="file")
Asm_Slot_Kind :: enum u8 { None, Register, Reg_Or_Mem, Memory, Immediate, Named_Cl, Label }

@(private="file")
asm_slot_info :: proc(slot: Asm_Slot) -> (kind: Asm_Slot_Kind, width: int, class: Asm_Reg_Class) {
	switch slot {
	case .None:
		return .None, 0, .None
	case .R8:
		return .Register, 8, .Gpr
	case .R16:
		return .Register, 16, .Gpr
	case .R32:
		return .Register, 32, .Gpr
	case .R64:
		return .Register, 64, .Gpr
	case .RM8:
		return .Reg_Or_Mem, 8, .Gpr
	case .RM16:
		return .Reg_Or_Mem, 16, .Gpr
	case .RM32:
		return .Reg_Or_Mem, 32, .Gpr
	case .RM64:
		return .Reg_Or_Mem, 64, .Gpr
	case .RM:
		return .Reg_Or_Mem, 0, .Gpr
	case .Mem:
		return .Memory, 0, .None
	case .Mem8:
		return .Memory, 8, .None
	case .Mem16:
		return .Memory, 16, .None
	case .Mem32:
		return .Memory, 32, .None
	case .Mem64:
		return .Memory, 64, .None
	case .Imm8:
		return .Immediate, 8, .None
	case .Imm16:
		return .Immediate, 16, .None
	case .Imm32:
		return .Immediate, 32, .None
	case .Imm64:
		return .Immediate, 64, .None
	case .Imm:
		return .Immediate, 0, .None
	case .Cl:
		return .Named_Cl, 8, .Gpr
	case .Xmm:
		return .Register, 0, .Xmm
	case .XmmRM:
		return .Reg_Or_Mem, 0, .Xmm
	case .Ymm:
		return .Register, 0, .Ymm
	case .YmmRM:
		return .Reg_Or_Mem, 0, .Ymm
	case .Reg:
		return .Register, 0, .Gpr
	case .Rel8:
		return .Immediate, 8, .None
	case .Rel32:
		return .Immediate, 32, .None
	case .Label:
		return .Label, 0, .None
	}
	return .None, 0, .None
}

@(private="file")
asm_form_op_count :: proc(f: Asm_Form) -> int {
	n := 0
	for i in 0 ..< 4 {
		if asm_form_slot(f, i) == .None {
			break
		}
		n += 1
	}
	return n
}

@(private="file")
asm_form_slot :: proc(f: Asm_Form, i: int) -> Asm_Slot {
	switch i {
	case 0:
		return f.a
	case 1:
		return f.b
	case 2:
		return f.c
	case 3:
		return f.d
	}
	return .None
}

@(private="file")
asm_has_accumulator_short :: proc(m: string) -> bool {
	switch m {
	case "add", "adc", "sub", "sbb", "and", "or", "xor", "cmp", "test", "mov", "movabs", "xchg":
		return true
	}
	return false
}

@(private="file")
forms_alu := [?]Asm_Form{
	{.RM8, .R8, .None, .None},
	{.RM16, .R16, .None, .None},
	{.RM32, .R32, .None, .None},
	{.RM64, .R64, .None, .None},
	{.R8, .RM8, .None, .None},
	{.R16, .RM16, .None, .None},
	{.R32, .RM32, .None, .None},
	{.R64, .RM64, .None, .None},
	{.RM8, .Imm8, .None, .None},
	{.RM16, .Imm16, .None, .None},
	{.RM32, .Imm32, .None, .None},
	{.RM64, .Imm32, .None, .None},
	{.RM16, .Imm8, .None, .None},
	{.RM32, .Imm8, .None, .None},
	{.RM64, .Imm8, .None, .None},
}

@(private="file")
forms_mov := [?]Asm_Form{
	{.RM8, .R8, .None, .None},
	{.RM16, .R16, .None, .None},
	{.RM32, .R32, .None, .None},
	{.RM64, .R64, .None, .None},
	{.R8, .RM8, .None, .None},
	{.R16, .RM16, .None, .None},
	{.R32, .RM32, .None, .None},
	{.R64, .RM64, .None, .None},
	{.R8, .Imm8, .None, .None},
	{.R16, .Imm16, .None, .None},
	{.R32, .Imm32, .None, .None},
	{.R64, .Imm64, .None, .None},
	{.RM8, .Imm8, .None, .None},
	{.RM16, .Imm16, .None, .None},
	{.RM32, .Imm32, .None, .None},
	{.RM64, .Imm32, .None, .None},
	{.RM16, .Reg, .None, .None},
	{.RM64, .Reg, .None, .None},
	{.Reg, .RM16, .None, .None},
	{.Reg, .RM64, .None, .None},
	{.R64, .Reg, .None, .None},
	{.Reg, .R64, .None, .None},
}

@(private="file")
forms_movabs := [?]Asm_Form{
	{.R64, .Imm64, .None, .None},
}

@(private="file")
forms_xchg := [?]Asm_Form{
	{.RM8, .R8, .None, .None},
	{.RM16, .R16, .None, .None},
	{.RM32, .R32, .None, .None},
	{.RM64, .R64, .None, .None},
}

@(private="file")
forms_movzx := [?]Asm_Form{
	{.R16, .RM8, .None, .None},
	{.R32, .RM8, .None, .None},
	{.R64, .RM8, .None, .None},
	{.R32, .RM16, .None, .None},
	{.R64, .RM16, .None, .None},
}

@(private="file")
forms_movsx := [?]Asm_Form{
	{.R16, .RM8, .None, .None},
	{.R32, .RM8, .None, .None},
	{.R64, .RM8, .None, .None},
	{.R32, .RM16, .None, .None},
	{.R64, .RM16, .None, .None},
}

@(private="file")
forms_movsxd := [?]Asm_Form{
	{.R64, .RM32, .None, .None},
}

@(private="file")
forms_lea := [?]Asm_Form{
	{.R16, .Mem, .None, .None},
	{.R32, .Mem, .None, .None},
	{.R64, .Mem, .None, .None},
}

@(private="file")
forms_unary := [?]Asm_Form{
	{.RM8, .None, .None, .None},
	{.RM16, .None, .None, .None},
	{.RM32, .None, .None, .None},
	{.RM64, .None, .None, .None},
}

@(private="file")
forms_push := [?]Asm_Form{
	{.RM64, .None, .None, .None},
	{.RM16, .None, .None, .None},
	{.Imm8, .None, .None, .None},
	{.Imm32, .None, .None, .None},
}

@(private="file")
forms_pop := [?]Asm_Form{
	{.RM64, .None, .None, .None},
	{.RM16, .None, .None, .None},
}

@(private="file")
forms_shift := [?]Asm_Form{
	{.RM8, .None, .None, .None},
	{.RM16, .None, .None, .None},
	{.RM32, .None, .None, .None},
	{.RM64, .None, .None, .None},
	{.RM8, .Cl, .None, .None},
	{.RM16, .Cl, .None, .None},
	{.RM32, .Cl, .None, .None},
	{.RM64, .Cl, .None, .None},
	{.RM8, .Imm8, .None, .None},
	{.RM16, .Imm8, .None, .None},
	{.RM32, .Imm8, .None, .None},
	{.RM64, .Imm8, .None, .None},
}

@(private="file")
forms_double_shift := [?]Asm_Form{
	{.RM16, .R16, .Imm8, .None},
	{.RM32, .R32, .Imm8, .None},
	{.RM64, .R64, .Imm8, .None},
	{.RM16, .R16, .Cl, .None},
	{.RM32, .R32, .Cl, .None},
	{.RM64, .R64, .Cl, .None},
}

@(private="file")
forms_str := [?]Asm_Form{
	{.RM16, .None, .None, .None},
	{.R32, .None, .None, .None},
	{.R64, .None, .None, .None},
}

@(private="file")
forms_mul := [?]Asm_Form{
	{.RM8, .None, .None, .None},
	{.RM16, .None, .None, .None},
	{.RM32, .None, .None, .None},
	{.RM64, .None, .None, .None},
}

@(private="file")
forms_imul := [?]Asm_Form{
	{.RM8, .None, .None, .None},
	{.RM16, .None, .None, .None},
	{.RM32, .None, .None, .None},
	{.RM64, .None, .None, .None},
	{.R16, .RM16, .None, .None},
	{.R32, .RM32, .None, .None},
	{.R64, .RM64, .None, .None},
	{.R16, .RM16, .Imm8, .None},
	{.R32, .RM32, .Imm8, .None},
	{.R64, .RM64, .Imm8, .None},
	{.R16, .Imm8, .None, .None},
	{.R32, .Imm8, .None, .None},
	{.R64, .Imm8, .None, .None},
}

@(private="file")
forms_sse2 := [?]Asm_Form{
	{.Xmm, .XmmRM, .None, .None},
}

@(private="file")
forms_sse2_store := [?]Asm_Form{
	{.XmmRM, .Xmm, .None, .None},
}

@(private="file")
forms_avx3 := [?]Asm_Form{
	{.Xmm, .Xmm, .XmmRM, .None},
	{.Ymm, .Ymm, .YmmRM, .None},
}

@(private="file")
asm_x64_forms :: proc(m: string) -> []Asm_Form {
	switch m {
	case "add", "adc", "sub", "sbb", "and", "or", "xor", "cmp", "test":
		return forms_alu[:]
	case "mov":
		return forms_mov[:]
	case "movabs":
		return forms_movabs[:]
	case "xchg":
		return forms_xchg[:]
	case "movzx":
		return forms_movzx[:]
	case "movsx":
		return forms_movsx[:]
	case "movsxd":
		return forms_movsxd[:]
	case "lea":
		return forms_lea[:]
	case "inc", "dec", "neg", "not":
		return forms_unary[:]
	case "push":
		return forms_push[:]
	case "pop":
		return forms_pop[:]
	case "shl", "sal", "shr", "sar", "rol", "ror", "rcl", "rcr":
		return forms_shift[:]
	case "shld", "shrd":
		return forms_double_shift[:]
	case "str":
		return forms_str[:]
	case "mul", "div", "idiv":
		return forms_mul[:]
	case "imul":
		return forms_imul[:]
	case "movaps", "movups", "movapd", "movupd", "movdqa", "movdqu",
	     "addps", "addpd", "addss", "addsd", "subps", "subpd", "mulps", "mulpd",
	     "divps", "divpd", "xorps", "xorpd", "andps", "andpd", "orps", "orpd",
	     "pxor", "pand", "por", "pandn", "sqrtps", "sqrtpd", "rcpps", "rsqrtps",
	     "minps", "maxps", "minpd", "maxpd":
		return forms_sse2[:]
	case "movntps", "movntpd", "movntdq", "movntdqa":
		return forms_sse2_store[:]
	case "vaddps", "vaddpd", "vaddss", "vaddsd", "vsubps", "vsubpd", "vsubss", "vsubsd",
	     "vmulps", "vmulpd", "vmulss", "vmulsd", "vdivps", "vdivpd", "vdivss", "vdivsd",
	     "vxorps", "vxorpd", "vandps", "vandpd", "vorps", "vorpd":
		return forms_avx3[:]
	}
	return nil
}

@(private="file")
asm_mnemonic_feature :: proc(m: string) -> string {
	switch m {
	case "vaddps", "vaddpd", "vaddss", "vaddsd", "vsubps", "vsubpd", "vsubss", "vsubsd",
	     "vmulps", "vmulpd", "vmulss", "vmulsd", "vdivps", "vdivpd", "vdivss", "vdivsd",
	     "vxorps", "vxorpd", "vandps", "vandpd", "vorps", "vorpd",
	     "vzeroall", "vzeroupper", "vmovaps", "vmovups", "vmovdqa", "vmovdqu":
		return "avx"
	}
	return ""
}

// ---------------------------------------------------------------------------
// Operand matching against a slot

@(private="file")
Asm_Mismatch :: enum u8 { None, Kind, Size, Class, Implicit_Reg, Imm_Range }

@(private="file")
Asm_Fit :: struct {
	mismatch: Asm_Mismatch,
	want_bits: int,
	got_bits: int,
}

@(private="file")
Asm_Op_Info :: struct {
	kind: Asm_Slot_Kind,
	width: int,
	class: Asm_Reg_Class,
	reg: string,
	high_byte: bool,
	imm: i64,
	has_imm: bool,
}

@(private="file")
asm_op_info :: proc(op: ^Asm_Op, binds: []Asm_Bind, tt: ^types.Table) -> Asm_Op_Info {
	oi := Asm_Op_Info{}
	#partial switch op.kind {
	case .Register:
		oi.kind = .Register
		oi.width, oi.class, oi.high_byte = asm_reg_info(op.text)
		oi.reg = asm_reg_canonical(op.text)
	case .Ident:
		if bi := asm_find_bind(binds, op.text); bi >= 0 {
			b := binds[bi]
			oi.kind = .Register
			oi.reg = b.reg
			oi.width = b.width
			oi.class = b.class
			if b.reg != "" {
				w, cl, hb := asm_reg_info(b.reg)
				oi.high_byte = hb
				if oi.width == 0 {
					oi.width = w
				}
				if oi.class == .None {
					oi.class = cl
				}
			}
		} else {
			// A constant or $ immediate known by the checker.
			oi.kind = .Immediate
			if v, ok := asm_parse_int(op.text); ok {
				oi.imm = v
				oi.has_imm = true
			}
			oi.width = 64
		}
	case .Immediate:
		oi.kind = .Immediate
		if v, ok := asm_parse_int(op.text); ok {
			oi.imm = v
			oi.has_imm = true
		}
		oi.width = 64
	case .Memory:
		oi.kind = .Memory
		oi.width = asm_mem_type_width(op.mem_type)
	case .Label:
		oi.kind = .Label
	case:
		oi.kind = .None
	}
	return oi
}

@(private="file")
asm_mem_type_width :: proc(type_text: string) -> int {
	t := type_text
	switch t {
	case "u8", "i8", "bool", "b8", "byte":
		return 8
	case "u16", "i16", "f16", "b16":
		return 16
	case "u32", "i32", "f32", "b32":
		return 32
	case "u64", "i64", "f64", "int", "uint", "uintptr", "rawptr", "b64", "ptr":
		return 64
	}
	return 0
}

@(private="file")
asm_imm_fits :: proc(v: i64, bits: int) -> bool {
	if bits <= 0 || bits >= 64 {
		return true
	}
	// Both the signed and the unsigned reading of the bit pattern fit.
	min_s := -(i64(1) << uint(bits - 1))
	max_s := (i64(1) << uint(bits - 1)) - 1
	max_u := (i64(1) << uint(bits)) - 1
	return (v >= min_s && v <= max_s) || (v >= 0 && v <= max_u)
}

@(private="file")
asm_match_slot :: proc(slot: Asm_Slot, oi: Asm_Op_Info) -> (ok: bool, fit: Asm_Fit) {
	kind, width, class := asm_slot_info(slot)
	fit.want_bits = width
	fit.got_bits = oi.width
	switch kind {
	case .None:
		return false, {mismatch = .Kind}
	case .Register:
		if oi.kind != .Register {
			return false, {mismatch = .Kind, want_bits = width, got_bits = oi.width}
		}
		if class == .Gpr && oi.class != .Gpr {
			return false, {mismatch = .Class, want_bits = width, got_bits = oi.width}
		}
		if class == .Xmm && oi.class != .Xmm {
			return false, {mismatch = .Class, want_bits = width, got_bits = oi.width}
		}
		if class == .Ymm && oi.class != .Ymm && oi.class != .Xmm {
			return false, {mismatch = .Class, want_bits = width, got_bits = oi.width}
		}
		if width > 0 && oi.width > 0 && oi.width != width {
			return false, {mismatch = .Size, want_bits = width, got_bits = oi.width}
		}
		return true, {}
	case .Reg_Or_Mem:
		if oi.kind == .Memory {
			if width == 0 || oi.width == 0 || oi.width == width {
				return true, {}
			}
			return false, {mismatch = .Size, want_bits = width, got_bits = oi.width}
		}
		if oi.kind != .Register {
			return false, {mismatch = .Kind, want_bits = width, got_bits = oi.width}
		}
		if class == .Gpr && oi.class != .Gpr {
			return false, {mismatch = .Class, want_bits = width, got_bits = oi.width}
		}
		if class == .Xmm && oi.class != .Xmm {
			return false, {mismatch = .Class, want_bits = width, got_bits = oi.width}
		}
		if class == .Ymm && oi.class != .Ymm && oi.class != .Xmm {
			return false, {mismatch = .Class, want_bits = width, got_bits = oi.width}
		}
		if width > 0 && oi.width > 0 && oi.width != width {
			return false, {mismatch = .Size, want_bits = width, got_bits = oi.width}
		}
		return true, {}
	case .Memory:
		if oi.kind != .Memory {
			return false, {mismatch = .Kind, want_bits = width, got_bits = oi.width}
		}
		if width > 0 && oi.width > 0 && oi.width != width {
			return false, {mismatch = .Size, want_bits = width, got_bits = oi.width}
		}
		return true, {}
	case .Immediate:
		if oi.kind != .Immediate {
			return false, {mismatch = .Kind, want_bits = width, got_bits = oi.width}
		}
		if oi.has_imm && !asm_imm_fits(oi.imm, width) {
			return false, {mismatch = .Imm_Range, want_bits = width, got_bits = 64}
		}
		return true, {}
	case .Named_Cl:
		if oi.kind != .Register {
			return false, {mismatch = .Kind, want_bits = width, got_bits = oi.width}
		}
		if oi.reg == "rcx" && oi.width == 8 && !oi.high_byte {
			return true, {}
		}
		return false, {mismatch = .Implicit_Reg, want_bits = width, got_bits = oi.width}
	case .Label:
		if oi.kind == .Label {
			return true, {}
		}
		return false, {mismatch = .Kind}
	}
	return false, {mismatch = .Kind}
}

@(private="file")
asm_slot_desc :: proc(slot: Asm_Slot) -> string {
	switch slot {
	case .None: return ""
	case .R8: return "r8"
	case .R16: return "r16"
	case .R32: return "r32"
	case .R64: return "r64"
	case .RM8: return "r/m8"
	case .RM16: return "r/m16"
	case .RM32: return "r/m32"
	case .RM64: return "r/m64"
	case .RM: return "r/m"
	case .Mem: return "m"
	case .Mem8: return "m8"
	case .Mem16: return "m16"
	case .Mem32: return "m32"
	case .Mem64: return "m64"
	case .Imm8: return "imm8"
	case .Imm16: return "imm16"
	case .Imm32: return "imm32"
	case .Imm64: return "imm64"
	case .Imm: return "imm"
	case .Cl: return "%cl"
	case .Xmm: return "xmm"
	case .XmmRM: return "xmm/m"
	case .Ymm: return "ymm"
	case .YmmRM: return "ymm/m"
	case .Reg: return "reg"
	case .Rel8: return "rel8"
	case .Rel32: return "rel32"
	case .Label: return "label"
	}
	return "?"
}

@(private="file")
asm_describe_form :: proc(f: Asm_Form) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	n := asm_form_op_count(f)
	for i in 0 ..< n {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, asm_slot_desc(asm_form_slot(f, i)))
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Closest-form diagnostics

@(private="file")
asm_possible_forms_text :: proc(mnemonic: string, forms: []Asm_Form) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, "Possible forms for '%s':\n\t\t(r: int, v: vector, f: float, k: mask, m: memory,\n\t\t r/m: reg-or-mem, imm: immediate; number: bit=width)", mnemonic)
	seen := make(map[string]bool, 8)
	defer delete(seen)
	total := 0
	lines: [64]string
	for f in forms {
		desc := asm_describe_form(f)
		if seen[desc] {
			continue
		}
		seen[desc] = true
		if total < len(lines) {
			lines[total] = desc
		}
		total += 1
	}
	MAX_SHOWN :: 32
	for i in 0 ..< min(total, MAX_SHOWN) {
		fmt.sbprintf(&b, "\n\t\t%s %s", mnemonic, lines[i])
	}
	if total > MAX_SHOWN {
		fmt.sbprintf(&b, "\n\t\t... and %d more forms", total - MAX_SHOWN)
	}
	return strings.to_string(b)
}

@(private="file")
asm_closest_form :: proc(mnemonic: string, forms: []Asm_Form, best: int) -> string {
	if best < 0 || best >= len(forms) {
		return ""
	}
	return fmt.aprintf("%s %s", mnemonic, asm_describe_form(forms[best]))
}

// ---------------------------------------------------------------------------
// Instruction checking

@(private="file")
asm_check_instruction :: proc(c: ^Checker, apd: ^ast.Proc, ins: ^Asm_Instr, binds: []Asm_Bind, tt: ^types.Table) {
	if ins.mnemonic == "" {
		return
	}
	known := asm_is_known_mnemonic(ins.mnemonic)
	if !known {
		asm_report_unknown_mnemonic(c, ins)
	}
	// #pre/#post writeback memory operands do not exist on amd64.
	for k in 0 ..< int(ins.op_count) {
		op := &ins.ops[k]
		if op.kind == .Memory && op.mem_writeback != 0 {
			diag.add(c.diags, op.pos, "#pre/#post asm memory operands are not supported by the target platform")
			c.ok = false
		}
	}
	if !known {
		return
	}
	if feat := asm_mnemonic_feature(ins.mnemonic); feat != "" {
		if !asm_template_enables_feature(apd, feat) {
			diag.add(c.diags, ins.pos, "'%s' requires the target feature '%s', which is not enabled; enable it on this 'asm' template (e.g. @(enable_target_feature=\"%s\")), or globally via '-target-features:\"%s\"' or a matching micro-architecture", ins.mnemonic, feat, feat, feat)
			c.ok = false
		}
	}
	forms := asm_x64_forms(ins.mnemonic)
	if len(forms) == 0 {
		return
	}
	asm_match_instruction(c, ins, forms, binds, tt)
}

@(private="file")
asm_report_unknown_mnemonic :: proc(c: ^Checker, ins: ^Asm_Instr) {
	c.ok = false
	// Suggestions: closest names by edit distance.
	MAX_DIST :: 3
	LIMIT :: 10
	cands: [64]struct{ dist: int, idx: int }
	n_cand := 0
	key := ins.mnemonic
	for m, idx in asm_amd64_mnemonics {
		d := asm_levenshtein(key, m)
		if d > MAX_DIST {
			continue
		}
		// keep the closest 64 by insertion
		if n_cand < len(cands) {
			cands[n_cand] = {d, idx}
			n_cand += 1
		} else {
			worst := 0
			for i in 1 ..< n_cand {
				if cands[i].dist > cands[worst].dist {
					worst = i
				}
			}
			if d < cands[worst].dist {
				cands[worst] = {d, idx}
			}
		}
	}
	// insertion sort by (dist, idx)
	for i in 1 ..< n_cand {
		v := cands[i]
		j := i - 1
		for j >= 0 && (cands[j].dist > v.dist || (cands[j].dist == v.dist && cands[j].idx > v.idx)) {
			cands[j+1] = cands[j]
			j -= 1
		}
		cands[j+1] = v
	}
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	if ins.op_count == 0 {
		fmt.sbprintf(&b, "Unknown mnemonic/prefix for this target platform: %s", ins.mnemonic)
	} else {
		fmt.sbprintf(&b, "Unknown mnemonic for this target platform: %s", ins.mnemonic)
	}
	if n_cand > 0 {
		strings.write_string(&b, "\n\tSuggestion: Did you mean?")
		shown := 0
		for i in 0 ..< n_cand {
			if shown == LIMIT {
				fmt.sbprintf(&b, "\n\t\t... and %d more ...", n_cand - LIMIT)
				break
			}
			fmt.sbprintf(&b, "\n\t\t%s", asm_amd64_mnemonics[cands[i].idx])
			shown += 1
		}
	}
	diag.add(c.diags, ins.pos, "%s", strings.to_string(b))
}

@(private="file")
asm_levenshtein :: proc(a, b: string) -> int {
	if len(a) == 0 {
		return len(b)
	}
	if len(b) == 0 {
		return len(a)
	}
	prev := make([]int, len(b) + 1, context.temp_allocator)
	cur := make([]int, len(b) + 1, context.temp_allocator)
	for j in 0 ..= len(b) {
		prev[j] = j
	}
	for i in 1 ..= len(a) {
		cur[0] = i
		for j in 1 ..= len(b) {
			cost := 1
			if asm_lower(a[i-1]) == asm_lower(b[j-1]) {
				cost = 0
			}
			cur[j] = min(prev[j] + 1, cur[j-1] + 1, prev[j-1] + cost)
		}
		prev, cur = cur, prev
	}
	return prev[len(b)]
}

@(private="file")
asm_lower :: proc(ch: u8) -> u8 {
	if ch >= 'A' && ch <= 'Z' {
		return ch + 32
	}
	return ch
}

@(private="file")
asm_match_instruction :: proc(c: ^Checker, ins: ^Asm_Instr, forms: []Asm_Form, binds: []Asm_Bind, tt: ^types.Table) {
	min_count := max(int)
	max_count := -1
	for f in forms {
		n := asm_form_op_count(f)
		min_count = min(min_count, n)
		max_count = max(max_count, n)
	}
	if max_count < 0 {
		min_count = 0
		max_count = 0
	}
	op_count := int(ins.op_count)
	omits_accumulator := asm_has_accumulator_short(ins.mnemonic) && op_count == 1 && op_count < min_count

	if op_count < min_count || op_count > max_count {
		c.ok = false
		msg: string
		if omits_accumulator {
			msg = fmt.aprintf("'%s' takes no implicit accumulator; write the register as an operand (e.g. %%rax, or a parameter pinned to it)", ins.mnemonic)
		} else if min_count == max_count {
			msg = fmt.aprintf("The asm instruction '%s' expects %d operands, got %d", ins.mnemonic, max_count, op_count)
		} else {
			msg = fmt.aprintf("The asm instruction '%s' expects %d..=%d operands, got %d", ins.mnemonic, min_count, max_count, op_count)
		}
		if pf := asm_possible_forms_text(ins.mnemonic, forms); pf != "" {
			msg = fmt.aprintf("%s\n\t%s", msg, pf)
		}
		diag.add(c.diags, ins.pos, "%s", msg)
		return
	}

	op_infos: [6]Asm_Op_Info
	for k in 0 ..< op_count {
		op_infos[k] = asm_op_info(&ins.ops[k], binds, tt)
	}

	matched := false
	best := -1
	best_score := -1
	best_dist := max(int)
	best_pref := -1
	for f, fi in forms {
		if asm_form_op_count(f) != op_count {
			continue
		}
		score := 0
		dist := 0
		pref := 0
		for k in 0 ..< op_count {
			ok, fit := asm_match_slot(asm_form_slot(f, k), op_infos[k])
			_, w, _ := asm_slot_info(asm_form_slot(f, k))
			pref += w
			if ok {
				score += 2
			} else if fit.mismatch != .Implicit_Reg && fit.mismatch != .Kind {
				// The operand kind fits; only its size/class/value failed.
				score += 1
				if fit.mismatch == .Size || fit.mismatch == .Imm_Range {
					if fit.want_bits > 0 && fit.got_bits > 0 {
						d := fit.want_bits - fit.got_bits
						dist += abs(d)
					}
				}
			}
		}
		if score == op_count * 2 {
			matched = true
			break
		}
		better := false
		if score != best_score {
			better = score > best_score
		} else if dist != best_dist {
			better = dist < best_dist
		} else {
			better = pref > best_pref
		}
		if better {
			best = fi
			best_score = score
			best_dist = dist
			best_pref = pref
		}
	}
	if matched {
		return
	}

	c.ok = false
	nearly := best_score >= max(op_count*2 - 2, 0)
	msg: string
	if nearly {
		msg = fmt.aprintf("'%s' operands nearly matched the expected encoding forms", ins.mnemonic)
	} else {
		msg = fmt.aprintf("'%s' operands matched none of the expected encoding forms", ins.mnemonic)
	}
	diag.add(c.diags, ins.pos, "%s", msg)
	if best >= 0 {
		closest := asm_closest_form(ins.mnemonic, forms, best)
		for k in 0 ..< op_count {
			ok, fit := asm_match_slot(asm_form_slot(forms[best], k), op_infos[k])
			if ok {
				continue
			}
			switch fit.mismatch {
			case .Implicit_Reg:
				diag.add(c.diags, ins.ops[k].pos, "'%s' operand-%d must be %%cl or an %d-bit operand pinned to %%rcx\n\tClosest form: '%s'", ins.mnemonic, k, fit.want_bits, closest)
			case .Size:
				diag.add(c.diags, ins.ops[k].pos, "'%s' operand-%d has the wrong size: expected a %d-bit operand, got %d-bit", ins.mnemonic, k, fit.want_bits, fit.got_bits)
			case .Class:
				diag.add(c.diags, ins.ops[k].pos, "'%s' operand-%d is in the wrong register class", ins.mnemonic, k)
			case .Imm_Range:
				diag.add(c.diags, ins.ops[k].pos, "'%s' operand-%d is an immediate value that does not fit in the %d-bit immediate this form encodes", ins.mnemonic, k, fit.want_bits)
			case .Kind:
				diag.add(c.diags, ins.ops[k].pos, "'%s' operand-%d has an invalid kind", ins.mnemonic, k)
			case .None:
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Target features

@(private="file")
asm_template_enables_feature :: proc(apd: ^ast.Proc, feat: string) -> bool {
	for f in apd.target_features {
		if f == feat {
			return true
		}
	}
	return target_feature_present(feat)
}

// asm_check_call_site_features rejects a call to an inline asm template that
// enables a target feature the call site does not have. A template is inlined
// into its caller, so a feature it enables must be enabled there too: globally
// at file scope, or by the calling procedure.
@(private)
asm_check_call_site_features :: proc(c: ^Checker, callee_index: int, callee_name: string, pos: int) {
	if callee_index < 0 || c.program == nil || callee_index >= len(c.program.procs) {
		return
	}
	callee := &c.program.procs[callee_index]
	if !callee.is_asm {
		return
	}
	features := callee.target_features[:]
	if len(features) == 0 && c.const_env != nil && c.const_env.ast_file != nil {
		if ai, ok := c.const_env.ast_proc_by_name[callee_name]; ok && ai >= 0 && ai < len(c.const_env.ast_file.procs) {
			features = c.const_env.ast_file.procs[ai].target_features
		}
	}
	for feat in features {
		if target_feature_present(feat) {
			continue
		}
		if c.procedure != nil && c.procedure.name != "__odinc_global_init" {
			enabled := false
			for f in c.procedure.target_features {
				if f == feat {
					enabled = true
					break
				}
			}
			if enabled {
				continue
			}
			diag.add(c.diags, pos, "Called inline 'asm' template enables target feature '%s', this requires the calling procedure to at least enable the same feature, as the template is inlined into it", feat)
		} else {
			diag.add(c.diags, pos, "Called inline 'asm' template enables target feature '%s', which must be enabled globally to call it at file scope", feat)
		}
		c.ok = false
	}
}

// ---------------------------------------------------------------------------
// Control flow

@(private="file")
Asm_Edge :: struct {
	to: int,
	from: int,
}

@(private="file")
Asm_Cfg_Block :: struct {	first: int, // index into the instruction list
	last: int,
	succs: [2]int,
	succ_count: int,
	reachable: bool,
	leaves: bool, // falls through the end of the template (or jumps to it)
}

@(private="file")
asm_instr_is_call :: proc(ins: ^Asm_Instr) -> bool {
	return ins.mnemonic == "call"
}

@(private="file")
asm_instr_is_control :: proc(ins: ^Asm_Instr) -> bool {
	m := ins.mnemonic
	if m == "call" || m == "jmp" || m == "ret" || m == "iret" || m == "iretd" || m == "iretq" ||
	   m == "syscall" || m == "sysret" || m == "sysenter" || m == "sysexit" ||
	   m == "hlt" || m == "ud2" || m == "int" || m == "int3" || m == "into" {
		return true
	}
	if asm_is_jcc(m) {
		return true
	}
	return false
}

@(private="file")
asm_is_jcc :: proc(m: string) -> bool {
	if m == "jmp" {
		return false
	}
	if len(m) >= 2 && m[0] == 'j' {
		return true
	}
	switch m {
	case "loop", "loope", "loopne", "loopz", "loopnz":
		return true
	}
	return false
}

@(private="file")
asm_instr_is_terminal :: proc(c: ^Checker, ins: ^Asm_Instr, binds: []Asm_Bind) -> bool {
	m := ins.mnemonic
	switch m {
	case "ret", "iret", "iretd", "iretq", "sysret", "sysexit", "hlt", "ud2", "int3", "int", "into":
		return true
	case "jmp":
		return true
	case "call":
		// A call to a diverging procedure never returns.
		if ins.op_count == 0 {
			return false
		}
		target := ins.ops[0].text
		if ins.ops[0].kind == .Label {
			return false
		}
		if ins.ops[0].kind == .Ident {
			if bi := asm_find_bind(binds, target); bi >= 0 {
				return binds[bi].is_never
			}
			if pi := find_proc(c.program, target); pi >= 0 {
				return c.program.procs[pi].is_never
			}
		}
		return false
	}
	if asm_is_jcc(m) {
		return false
	}
	return false
}

@(private="file")
asm_check_control_flow :: proc(c: ^Checker, apd: ^ast.Proc, cp: ^checked.Procedure, instrs: []Asm_Instr, binds: []Asm_Bind, tt: ^types.Table) {
	// Instructions taking part in the CFG (labels and directives are not).
	insts := make([dynamic]int, 0, 16)
	defer delete(insts)
	label_block := make(map[string]int, 8)
	defer delete(label_block)
	blocks := make([dynamic]Asm_Cfg_Block, 0, 8)
	defer delete(blocks)

	need_leader := true
	for ins, idx in instrs {
		if ins.label != "" {
			label_block[ins.label] = len(blocks)
			need_leader = true
			continue
		}
		if ins.is_directive || ins.mnemonic == "" {
			continue
		}
		if need_leader || len(blocks) == 0 {
			append(&blocks, Asm_Cfg_Block{first = len(insts), last = len(insts)})
			need_leader = false
		}
		blocks[len(blocks)-1].last = len(insts)
		append(&insts, idx)
		if asm_instr_is_control(&instrs[idx]) {
			need_leader = true
		}
	}

	saw_any := len(blocks) > 0
	diverging := cp.is_never
	if !saw_any {
		if diverging {
			diag.add(c.diags, apd.name_pos, "This 'asm' template is declared as diverging (-> !) but its body is empty and cannot diverge")
			c.ok = false
		}
		return
	}

	for &b, bi in blocks {
		last := &instrs[insts[b.last]]
		falls := true
		branch := -1
		if asm_instr_is_control(last) {
			if last.op_count > 0 && last.ops[0].kind == .Label {
				if t, ok := label_block[last.ops[0].text]; ok {
					if t < len(blocks) {
						branch = t
					} else {
						b.leaves = true
					}
				}
			}
			if asm_instr_is_terminal(c, last, binds) {
				falls = false
			}
		}
		if branch >= 0 {
			b.succs[b.succ_count] = branch
			b.succ_count += 1
		}
		if falls {
			if bi + 1 < len(blocks) {
				b.succs[b.succ_count] = bi + 1
				b.succ_count += 1
			} else {
				b.leaves = true
			}
		}
	}

	// Reachability.
	blocks[0].reachable = true
	changed := true
	for changed {
		changed = false
		for &b in blocks {
			if !b.reachable {
				continue
			}
			for s in b.succs[:b.succ_count] {
				if !blocks[s].reachable {
					blocks[s].reachable = true
					changed = true
				}
			}
		}
	}

	any_exit := false
	for b in blocks {
		if b.reachable && b.leaves {
			any_exit = true
			break
		}
	}

	if diverging {
		if any_exit {
			diag.add(c.diags, apd.name_pos, "This 'asm' template is declared diverging (-> !) but a reachable path can fall through the end; end every path with an unconditional jump, return, halt, or call to a diverging (-> !) procedure")
			c.ok = false
		}
		return
	}
	if !any_exit {
		// An unconditional self-loop gets its own message.
		for &b, bi in blocks {
			if !b.reachable {
				continue
			}
			if b.succ_count == 1 && b.succs[0] == bi {
				diag.add(c.diags, instrs[insts[b.first]].pos, "This asm instruction forms an unconditional self-loop and can never exit; if the template is meant never to return, declare it diverging (-> !)")
				c.ok = false
				return
			}
		}
		diag.add(c.diags, apd.name_pos, "This 'asm' template has no reachable path that returns or falls through the end; if this is intended, declare it diverging (-> !)")
		c.ok = false
		return
	}

	asm_check_outputs_assigned(c, apd, cp, instrs, insts[:], blocks[:], binds, tt)
}

// asm_check_outputs_assigned proves that every output is written on every path
// that leaves the template (forward must-analysis over the CFG).
@(private="file")
asm_check_outputs_assigned :: proc(c: ^Checker, apd: ^ast.Proc, cp: ^checked.Procedure, instrs: []Asm_Instr, insts: []int, blocks: []Asm_Cfg_Block, binds: []Asm_Bind, tt: ^types.Table) {
	out_idx := make([dynamic]int, 0, 8) // binding index per output bit
	defer delete(out_idx)
	for b, bi in binds {
		if b.is_output && !b.is_tied {
			append(&out_idx, bi)
		}
	}
	if len(out_idx) == 0 {
		return
	}
	if len(out_idx) > 63 {
		return
	}
	all_mask := (u64(1) << uint(len(out_idx))) - 1

	// Def mask of one instruction. Heap-allocated: a 4096-entry stack array
	// put 32 KB in this procedure's frame (the largest SSA frame in the
	// compiler's own build), while an asm template normally has only a
	// handful of instructions.
	instr_defs := make([]u64, len(insts))
	defer delete(instr_defs)
	for ii in 0 ..< len(insts) {
		ins := &instrs[insts[ii]]
		mask: u64 = 0
		if asm_instr_is_call(ins) {
			mask = all_mask
		} else if asm_is_known_mnemonic(ins.mnemonic) {
			if !asm_mnemonic_read_only(ins.mnemonic) {
				for &op in ins.ops[:ins.op_count] {
					reg := asm_operand_reg(&op, binds)
					for ob, bit in out_idx {
						b := binds[ob]
						if b.reg != "" && reg != "" && b.reg == reg {
							mask |= u64(1) << uint(bit)
						} else if b.reg == "" && op.kind == .Ident && op.text == b.name {
							mask |= u64(1) << uint(bit)
						}
					}
				}
			}
			// Instructions with an implicit register write (the accumulator
			// of `in`, the rax:rdx pair of mul/div, ...).
			for ob, bit in out_idx {
				b := binds[ob]
				if b.reg == "" {
					continue
				}
				if asm_implicit_writes(ins.mnemonic, b.reg) {
					mask |= u64(1) << uint(bit)
				}
			}
		}
		instr_defs[ii] = mask
	}

	ins := make([]u64, len(blocks))
	block_out := make([]u64, len(blocks))
	entry: u64 = 0
	// Inputs pinned to the same register as an output define it on entry,
	// like the reference checker's entry register set.
	for ob, bit in out_idx {
		b := binds[ob]
		if b.reg == "" {
			continue
		}
		for ib in binds {
			if !ib.is_output && ib.reg == b.reg {
				entry |= u64(1) << uint(bit)
				break
			}
		}
	}
	// A tied output is also an input, so it is defined on entry.
	for b, bi in binds {
		if !(b.is_output && b.is_tied) {
			continue
		}
		for ob, bit in out_idx {
			if ob == bi {
				entry |= u64(1) << uint(bit)
			}
		}
	}
	for &b, bi in blocks {
		ins[bi] = entry if bi == 0 else all_mask
		block_out[bi] = ins[bi]
		for ii in b.first ..= b.last {
			block_out[bi] |= instr_defs[ii]
		}
	}
	// Forward must-analysis: a block's `in` is the meet of its *predecessors'*
	// out sets. Edges are {to, from}; only reachable blocks participate.
	edges := make([dynamic]Asm_Edge, 0, len(blocks) * 2)
	defer delete(edges)
	for &b, bi in blocks {
		if !b.reachable {
			continue
		}
		for s in b.succs[:b.succ_count] {
			append(&edges, Asm_Edge{to = s, from = bi})
		}
	}
	changed := true
	for changed {
		changed = false
		for &b, bi in blocks {
			if bi == 0 || !b.reachable {
				continue
			}
			defs := all_mask
			has_pred := false
			for e in edges {
				if e.to == bi {
					defs &= block_out[e.from]
					has_pred = true
				}
			}
			if !has_pred || defs == ins[bi] {
				continue
			}
			ins[bi] = defs
			block_out[bi] = defs
			for ii in b.first ..= b.last {
				block_out[bi] |= instr_defs[ii]
			}
			changed = true
		}
	}
	// Meet over the paths that leave the template.
	exit := all_mask
	for &b, bi in blocks {
		if b.reachable && b.leaves {
			exit &= block_out[bi]
		}
	}
	for ob, bit in out_idx {
		if (exit & (u64(1) << uint(bit))) != 0 {
			continue
		}
		b := binds[ob]
		diag.add(c.diags, b.pos, "'asm' output parameter '%s' is not assigned on all paths through this template; its value is undefined", b.name)
		c.ok = false
	}
}

// asm_implicit_writes reports whether `m` writes the register family `reg`
// without naming it as an operand.
@(private="file")
asm_implicit_writes :: proc(m: string, reg: string) -> bool {
	switch m {
	case "in":
		return reg == "rax"
	case "mul", "div", "idiv", "imul":
		return reg == "rax" || reg == "rdx"
	case "cpuid":
		return reg == "rax" || reg == "rbx" || reg == "rcx" || reg == "rdx"
	case "rdtsc", "rdtscp", "rdpmc", "xgetbv":
		return reg == "rax" || reg == "rdx"
	case "cwd", "cdq", "cqo":
		return reg == "rdx"
	case "cbw", "cwde", "cdqe":
		return reg == "rax"
	case "lods", "lodsb", "lodsw", "lodsd", "lodsq":
		return reg == "rax"
	case "stos", "stosb", "stosw", "stosd", "stosq":
		return reg == "rax"
	case "scas", "scasb", "scasw", "scasd", "scasq":
		return reg == "rax"
	case "xlat", "xlatb":
		return reg == "rax"
	}
	return false
}

@(private="file")
asm_mnemonic_read_only :: proc(m: string) -> bool {	switch m {
	case "cmp", "test", "push", "nop", "ret", "hlt", "bt", "jmp", "call",
	     "movs", "movsb", "movsw", "movsd", "movsq", "cmps", "scas", "lods",
	     "prefetchnta", "prefetcht0", "prefetcht1", "prefetcht2":
		return true
	}
	if asm_is_jcc(m) {
		return true
	}
	return false
}

// ---------------------------------------------------------------------------
// Entry point

@(private)
validate_asm_template :: proc(c: ^Checker, apd: ^ast.Proc, cp: ^checked.Procedure) {
	if !apd.is_asm || len(apd.asm_body) == 0 {
		return
	}
	tt := &c.program.types
	instrs := make([dynamic]Asm_Instr, 0, 16)
	defer delete(instrs)
	asm_scan_body(&instrs, apd.asm_body, apd.asm_body_pos)
	binds := make([dynamic]Asm_Bind, 0, 8)
	defer delete(binds)
	asm_build_bindings(c, apd, cp, &binds)
	for &ins in instrs {
		if ins.label != "" || ins.is_directive || ins.mnemonic == "" {
			continue
		}
		asm_check_instruction(c, apd, &ins, binds[:], tt)
	}
	asm_check_control_flow(c, apd, cp, instrs[:], binds[:], tt)
}
