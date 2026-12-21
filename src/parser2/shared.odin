// Shared semantic helpers used by the parser2 lowering.
//
// parser2 lowers the official-shaped AST into ast.File, and the semantic
// layer it needs (nested-declaration mangling, parse-time `when` evaluation,
// polymorphic fixups, location fixups, string decoding) lives here. These
// helpers were originally shared with the retired production parser; the
// Helper struct below carries exactly the state they operate on, which the
// Lower also maintains.

package parser2

import "../ast"
import "../diag"
import "../source"
import "base:runtime"
import "core:fmt"

// Helper is the state the shared lowering helpers operate on. The Lower keeps
// one and fills the fields per file / per deferred body.
Helper :: struct {
	diags: ^diag.List,
	failed: bool,
	poly_scope: [dynamic]string,
	const_ints: map[string]int,
	defined_names: map[string]bool,
	type_names: map[string]bool,
	value_names: map[string]bool,
	nested_procs: [dynamic]ast.Proc,
	nested_groups: [dynamic]ast.Proc_Group_Decl,
	nested_consts: [dynamic]ast.Const_Decl,
	nested_structs: [dynamic]ast.Struct_Decl,
	nested_enums: [dynamic]ast.Enum_Decl,
	nested_unions: [dynamic]ast.Union_Decl,
	nested_distincts: [dynamic]ast.Distinct_Decl,
	nested_globals: [dynamic]ast.Global_Decl,
	nested_bit_sets: [dynamic]ast.Bit_Set_Decl,
	nested_simd_types: [dynamic]ast.Simd_Decl,
	nested_counter: int,
	// Original -> hoisted name for nested procedure declarations, so a
	// nested procedure group's members can name the hoisted procedures.
	nested_proc_names: map[string]string,
	has_caller_loc: bool,
}

// Shared_Token is the minimal token shape the moved helpers need: they only
// ever read the source span.
Shared_Token :: struct {
	pos: u32,
	end: u32,
}


stack_strings :: #force_inline proc(buf: []string) -> [dynamic]string {
	res: [dynamic]string
	(^runtime.Raw_Dynamic_Array)(&res)^ = runtime.Raw_Dynamic_Array{
		data      = raw_data(buf),
		len       = 0,
		cap       = len(buf),
		allocator = context.allocator,
	}
	return res
}

append_fast :: #force_inline proc(arr: ^[dynamic]$T, v: T) #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(arr)
	if raw.len < raw.cap {
		data := transmute([^]T)raw.data
		data[raw.len] = v
		raw.len += 1
	} else {
		append(arr, v)
	}
}

fail :: proc(p: ^Helper, tok: Shared_Token, format: string, args: ..any) {
	diag.add(p.diags, int(tok.pos), format, ..args)
	p.failed = true
}

type_expr_mentions_poly :: proc(p: ^Helper, te: ^ast.Type_Expr) -> bool {
	if te == nil {
		return false
	}
	if te.kind == .Polymorphic {
		return true
	}
	if te.kind == .Named {
		for n in p.poly_scope {
			if n == te.name { return true }
		}
	}
	if type_expr_mentions_poly(p, te.elem) { return true }
	if type_expr_mentions_poly(p, te.key_elem) { return true }
	for ta in te.type_args {
		if type_expr_mentions_poly(p, ta) { return true }
	}
	for &pr in te.proc_params {
		if type_expr_mentions_poly(p, pr.type_expr) { return true }
	}
	for &pr in te.proc_returns {
		if type_expr_mentions_poly(p, pr.type_expr) { return true }
	}
	for &fld in te.anon_fields {
		if type_expr_mentions_poly(p, fld.type_expr) { return true }
	}
	for tv in te.anon_variants {
		if type_expr_mentions_poly(p, tv) { return true }
	}
	return false
}

when_cond_parse_time_safe :: proc(p: ^Helper, e: ^ast.Expr) -> bool {
	if e == nil {
		return true
	}
	if e.type_expr != nil && type_expr_mentions_poly(p, e.type_expr) {
		return false
	}
	#partial switch e.kind {
	case .Ident:
		for n in p.poly_scope {
			if n == e.name { return false }
		}
		switch e.name {
		case "ODIN_ARCH", "ODIN_OS", "ODIN_ENDIAN", "ODIN_NO_RTTI", "ODIN_PLATFORM_SUBTARGET", "ODIN_DEFAULT_CALLING_CONVENTION", "true", "false",
			"ODIN_DEBUG", "__ODIN_LLVM_F16_SUPPORTED", "NO_DEFAULT_TEMP_ALLOCATOR", "ODIN_NO_CRT", "ODIN_BEDROCK", "ODIN_VALGRIND_SUPPORT", "ODIN_NO_BOUNDS_CHECK", "ODIN_NO_TYPE_ASSERT", "ODIN_DEFAULT_TO_PANIC_ALLOCATOR", "ODIN_DEFAULT_TO_NIL_ALLOCATOR", "__ODIN_INTERNAL_BY_REFERENCE":
			return true
		}
		// A file-scope constant is not a parse-time fact: it may be declared
		// later, under a `when`, or changed by one. Such conditions are
		// deferred to sema, which evaluates them with the full constant
		// environment (and detects cycles between `when` branches).
		return false
	case .Unary:
		return when_cond_parse_time_safe(p, e.left)
	case .Binary:
		if e.binary_op == .Eq || e.binary_op == .Ne {
			_, lok := when_operand_key(p, e.left)
			_, rok := when_operand_key(p, e.right)
			if lok && rok {
				return true
			}
			// Fall through to operand recursion for builtin comparisons
			// whose keys eval_when_cond also understands.
		}
		if e.binary_op != .LAnd && e.binary_op != .LOr && e.binary_op != .Eq && e.binary_op != .Ne {
			return false
		}
		return when_cond_parse_time_safe(p, e.left) && when_cond_parse_time_safe(p, e.right)
	case .Bool_Literal, .Int_Literal, .Char_Literal, .Nil_Literal:
		return true
	case .Field:
		if _, known := parser_when_field_bool(e); known {
			return true
		}
		return when_cond_parse_time_safe(p, e.left)
	case .Implicit_Selector:
		return true
	}
	return false
}

fixup_bare_poly_te :: proc(te: ^ast.Type_Expr, introduced: []string) {
	if te == nil {
		return
	}
	if te.kind == .Named && te.pkg == "" && len(te.type_args) == 0 {
		for n in introduced {
			if n == te.name {
				te.kind = .Polymorphic
				break
			}
		}
	}
	if te.elem != nil { fixup_bare_poly_te(te.elem, introduced) }
	if te.anon_bit_backing != nil { fixup_bare_poly_te(te.anon_bit_backing, introduced) }
	if te.key_elem != nil { fixup_bare_poly_te(te.key_elem, introduced) }
	fixup_bare_poly_te(te.array_index_type, introduced)
	for ta in te.type_args {
		fixup_bare_poly_te(ta, introduced)
	}
	for &fld in te.anon_fields {
		fixup_bare_poly_te(fld.type_expr, introduced)
	}
	for tv in te.anon_variants {
		fixup_bare_poly_te(tv, introduced)
	}
	if len(te.proc_params) > 0 || len(te.proc_returns) > 0 {
		intro2_buf: [32]string
		intro2 := stack_strings(intro2_buf[:])
		for n in introduced { append_fast(&intro2, n) }
		for &pr in te.proc_params {
			fixup_bare_poly_te(pr.type_expr, intro2[:])
			if len(pr.name) > 1 && pr.name[0] == '$' {
				append_fast(&intro2, pr.name[1:])
			}
			collect_type_poly_names(pr.type_expr, &intro2)
		}
		for &pr in te.proc_returns {
			fixup_bare_poly_te(pr.type_expr, intro2[:])
		}
		if raw_data(intro2) != raw_data(intro2_buf[:]) {
			delete(intro2)
		}
	}
}

fixup_bare_poly_params :: proc(params: []ast.Param, returns: []ast.Param, return_type: ^ast.Type_Expr, base: []string) {
	introduced_buf: [32]string
	introduced := stack_strings(introduced_buf[:])
	for n in base { append_fast(&introduced, n) }
	for &param in params {
		fixup_bare_poly_te(param.type_expr, introduced[:])
		if len(param.name) > 1 && param.name[0] == '$' {
			append_fast(&introduced, param.name[1:])
		}
		collect_type_poly_names(param.type_expr, &introduced)
	}
	for &rp in returns {
		fixup_bare_poly_te(rp.type_expr, introduced[:])
		collect_type_poly_names(rp.type_expr, &introduced)
	}
	fixup_bare_poly_te(return_type, introduced[:])
	if raw_data(introduced) != raw_data(introduced_buf[:]) {
		delete(introduced)
	}
}

hex_digit_value :: proc(c: u8) -> (u64, bool) {
	switch {
	case c >= '0' && c <= '9':
		return u64(c - '0'), true
	case c >= 'a' && c <= 'f':
		return u64(c - 'a' + 10), true
	case c >= 'A' && c <= 'F':
		return u64(c - 'A' + 10), true
	}
	return 0, false
}

triple_deindent :: proc(p: ^Helper, tok: Shared_Token, body: string) -> ([]u8, bool) {
	first_nl := 0
	for first_nl < len(body) && body[first_nl] != '\n' {
		first_nl += 1
	}
	for i in 0 ..< first_nl {
		c := body[i]
		if c != ' ' && c != '\t' && c != '\r' {
			fail(p, tok, "A multi-line string literal must begin on the line after the opening delimiter")
			return nil, false
		}
	}
	last_nl := len(body) - 1
	for last_nl >= 0 && body[last_nl] != '\n' {
		last_nl -= 1
	}
	indent := body[last_nl + 1:]
	for i in 0 ..< len(indent) {
		c := indent[i]
		if c != ' ' && c != '\t' {
			fail(p, tok, "The closing delimiter of a multi-line string literal must be on its own line")
			return nil, false
		}
	}
	if last_nl < first_nl + 1 {
		return make([dynamic]u8, 0, 1)[:], true
	}
	content := body[first_nl + 1:last_nl]
	out_td := make([dynamic]u8, 0, len(content) + 1)
	li := 0
	for {
		le := li
		for le < len(content) && content[le] != '\n' {
			le += 1
		}
		line_len := le - li
		if line_len > 0 && content[li + line_len - 1] == '\r' {
			line_len -= 1
		}
		blank := true
		for k in 0 ..< line_len {
			c := content[li + k]
			if c != ' ' && c != '\t' {
				blank = false
				break
			}
		}
		if !blank {
			mismatch := false
			under := false
			for k in 0 ..< len(indent) {
				if k >= line_len || content[li + k] != indent[k] {
					if k < line_len && (content[li + k] == ' ' || content[li + k] == '\t') {
						mismatch = true
					} else {
						under = true
					}
					break
				}
			}
			if mismatch {
				fail(p, tok, "The indentation of this line does not match the closing delimiter of the multi-line string literal")
				delete(out_td)
				return nil, false
			}
			if under {
				fail(p, tok, "This line is indented less than the closing delimiter of the multi-line string literal")
				delete(out_td)
				return nil, false
			}
			for k in len(indent) ..< line_len {
				append_fast(&out_td, content[li + k])
			}
		}
		if le >= len(content) {
			break
		}
		append_fast(&out_td, '\n')
		li = le + 1
	}
	return out_td[:], true
}

decode_string_literal :: proc(p: ^Helper, file: ^source.File, tok: Shared_Token) -> ([]u8, bool) #no_bounds_check {
	raw: string = ""
	is_triple := int(tok.end) - int(tok.pos) >= 6 && int(tok.pos) + 2 < len(file.text) && file.text[tok.pos + 1] == file.text[tok.pos] && file.text[tok.pos + 2] == file.text[tok.pos]
	if is_triple {
		quote_td := file.text[tok.pos]
		body_td := file.text[tok.pos + 3:tok.end - 3]
		has_nl := false
		for bi_td in 0 ..< len(body_td) {
			if body_td[bi_td] == '\n' {
				has_nl = true
				break
			}
		}
		if !has_nl {
			if quote_td == '`' {
				out_td2 := make([]u8, len(body_td))
				copy(out_td2, body_td)
				return out_td2, true
			}
			raw = body_td
		} else {
			content_td, content_ok_td := triple_deindent(p, tok, body_td)
			if !content_ok_td {
				return nil, false
			}
			if quote_td == '`' {
				return content_td, true
			}
			raw = string(content_td)
		}
	} else if int(tok.pos) < len(file.text) && file.text[tok.pos] == '`' {
		raw = file.text[tok.pos + 1:tok.end - 1]
		out := make([]u8, len(raw))
		copy(out, raw)
		return out, true
	} else {
		raw = file.text[tok.pos + 1:tok.end - 1]
	}
	// Decode into one presized buffer: an append per byte costs an order of
	// magnitude more than a store (escapes never expand past the raw length).
	out := make([]u8, len(raw))
	oi := 0
	i := 0
	for i < len(raw) {
		c := raw[i]
		if c != '\\' {
			out[oi] = c
			oi += 1
			i += 1
			continue
		}
		i += 1
		if i >= len(raw) {
			fail(p, tok, "invalid escape sequence")
			delete(out)
			return nil, false
		}
		e := raw[i]
		i += 1
		switch e {
		case 'n':  out[oi] = '\n'; oi += 1
		case 'r':  out[oi] = '\r'; oi += 1
		case 't':  out[oi] = '\t'; oi += 1
		case '\\': out[oi] = '\\'; oi += 1
		case '"': out[oi] = '"'; oi += 1
		case '\'': out[oi] = '\''; oi += 1
		case 'a':  out[oi] = 7; oi += 1
		case 'b':  out[oi] = 8; oi += 1
		case 'f':  out[oi] = 12; oi += 1
		case 'v':  out[oi] = 11; oi += 1
		case 'e':  out[oi] = 27; oi += 1
		case '0', '1', '2', '3', '4', '5', '6', '7':
			ov: u32 = u32(e - '0')
			for d in 0 ..< 2 {
				if i < len(raw) && raw[i] >= '0' && raw[i] <= '7' {
					ov = (ov << 3) | u32(raw[i] - '0')
					i += 1
				} else {
					break
				}
			}
			out[oi] = u8(ov)
			oi += 1
		case 'x':
			if i + 1 >= len(raw) {
				fail(p, tok, "incomplete hex escape sequence")
				delete(out)
				return nil, false
			}
			hi, hi_ok := hex_digit_value(raw[i])
			lo, lo_ok := hex_digit_value(raw[i + 1])
			if !hi_ok || !lo_ok {
				fail(p, tok, "invalid hex escape sequence")
				delete(out)
				return nil, false
			}
			out[oi] = u8((hi << 4) | lo)
			oi += 1
			i += 2
		case 'u', 'U':
			ndigits := 4 if e == 'u' else 8
			if i + ndigits > len(raw) {
				fail(p, tok, "incomplete unicode escape sequence")
				delete(out)
				return nil, false
			}
			cp: u32 = 0
			valid := true
			for d in 0 ..< ndigits {
				dv, dv_ok := hex_digit_value(raw[i + d])
				if !dv_ok { valid = false }
				cp = (cp << 4) | u32(dv)
			}
			if !valid || cp > 0x10FFFF {
				fail(p, tok, "invalid unicode escape sequence")
				delete(out)
				return nil, false
			}
			i += ndigits
			if cp < 0x80 {
				out[oi] = u8(cp); oi += 1
			} else if cp < 0x800 {
				out[oi] = u8(0xC0 | (cp >> 6)); oi += 1
				out[oi] = u8(0x80 | (cp & 0x3F)); oi += 1
			} else if cp < 0x10000 {
				out[oi] = u8(0xE0 | (cp >> 12)); oi += 1
				out[oi] = u8(0x80 | ((cp >> 6) & 0x3F)); oi += 1
				out[oi] = u8(0x80 | (cp & 0x3F)); oi += 1
			} else {
				out[oi] = u8(0xF0 | (cp >> 18)); oi += 1
				out[oi] = u8(0x80 | ((cp >> 12) & 0x3F)); oi += 1
				out[oi] = u8(0x80 | ((cp >> 6) & 0x3F)); oi += 1
				out[oi] = u8(0x80 | (cp & 0x3F)); oi += 1
			}
		case:
			fail(p, tok, "unsupported escape sequence '\\%c'", rune(e))
			delete(out)
			return nil, false
		}
	}
	return out[:oi], true
}

when_operand_key :: proc(p: ^Helper, e: ^ast.Expr) -> (string, bool) {
	if e == nil {
		return "", false
	}
	#partial switch e.kind {
	case .Ident:
		switch e.name {
		case "ODIN_ARCH": return "amd64", true
		case "ODIN_OS": return "linux", true
		case "ODIN_ENDIAN": return "little", true
		case "ODIN_PLATFORM_SUBTARGET": return "freestanding", true
		case "ODIN_NO_RTTI": return "false", true
		}
		return "", false
	case .Field:
		if v, ok := parser_when_field_bool(e); ok {
			return "true" if v else "false", true
		}
		return "", false
	case .Implicit_Selector:
		lowered := make([]u8, len(e.name))
		for ch, ci in e.name {
			lowered[ci] = u8(ch) if (ch < 'A' || ch > 'Z') else u8(ch + 32)
		}
		return string(lowered), true
	case .Bool_Literal:
		return "true" if e.bool_value else "false", true
	case .Int_Literal:
		return fmt.aprintf("%d", i64(e.int_value)), true
	case .String_Literal:
		return string(e.string_bytes), true
	}
	return "", false
}

parser_when_field_bool :: proc(e: ^ast.Expr) -> (val: bool, known: bool) {
	if e == nil || e.kind != .Field || e.left == nil || e.left.kind != .Ident {
		return false, false
	}
	if e.left.name == "crypto" && e.name == "COMPACT_IMPLS" {
		return false, true
	}
	return false, false
}

eval_when_cond :: proc(p: ^Helper, e: ^ast.Expr) -> bool {
	if e == nil {
		return true
	}
	#partial switch e.kind {
	case .Bool_Literal:
		return e.bool_value
	case .Ident:
		switch e.name {
		case "ODIN_NO_RTTI", "ODIN_DEBUG", "NO_DEFAULT_TEMP_ALLOCATOR", "ODIN_NO_CRT", "ODIN_BEDROCK", "ODIN_VALGRIND_SUPPORT", "ODIN_NO_BOUNDS_CHECK", "ODIN_NO_TYPE_ASSERT", "ODIN_DEFAULT_TO_PANIC_ALLOCATOR", "ODIN_DEFAULT_TO_NIL_ALLOCATOR", "ODIN_TEST", "__ODIN_INTERNAL_BY_REFERENCE":
			return false
		}
		// A constant the parser has already evaluated (when_cond_parse_time_safe
		// only defers to this evaluator for those): use its value instead of
		// assuming the branch is taken.
		if p.const_ints != nil {
			if v, ok := p.const_ints[e.name]; ok {
				return v != 0
			}
		}
		return true
	case .Field:
		if v, ok := parser_when_field_bool(e); ok {
			return v
		}
		return true
	case .Unary:
		if e.unary_op == .Not {
			return !eval_when_cond(p, e.left)
		}
		return true
	case .Binary:
		if e.binary_op == .LAnd {
			return eval_when_cond(p, e.left) && eval_when_cond(p, e.right)
		}
		if e.binary_op == .LOr {
			return eval_when_cond(p, e.left) || eval_when_cond(p, e.right)
		}
		if e.binary_op == .Eq || e.binary_op == .Ne {
			lk, lok := when_operand_key(p, e.left)
			rk, rok := when_operand_key(p, e.right)
			if lok && rok {
				eq := lk == rk
				return eq if e.binary_op == .Eq else !eq
			}
			return true
		}
		return true
	}
	return true
}

fixup_location_expr :: proc(e: ^ast.Expr, file: ^source.File, procs: []ast.Proc) {
	if e == nil {
		return
	}
	if e.kind == .Caller_Location && e.call_loc != nil && e.pkg != "" {
		for pr in procs {
			match_loc := pr.name == e.pkg
			if !match_loc {
				suf_loc := fmt.aprintf("_%s", e.pkg)
				if len(pr.name) > len(suf_loc) && pr.name[len(pr.name) - len(suf_loc):] == suf_loc {
					match_loc = true
				}
			}
			if match_loc {
				line_loc := 1
				last_nl_loc := -1
				for bi_loc in 0 ..< pr.name_pos {
					if file.text[bi_loc] == '\n' {
						line_loc += 1
						last_nl_loc = bi_loc
					}
				}
				e.call_loc.file = file.path
				e.call_loc.line = line_loc
				e.call_loc.col = pr.name_pos - last_nl_loc
				e.call_loc.proc_name = pr.name
				e.name = pr.name
				break
			}
		}
	}
	if e.left != nil { fixup_location_expr(e.left, file, procs) }
	if e.right != nil { fixup_location_expr(e.right, file, procs) }
	if e.low != nil { fixup_location_expr(e.low, file, procs) }
	if e.high != nil { fixup_location_expr(e.high, file, procs) }
	for a in e.args {
		fixup_location_expr(a, file, procs)
	}
	for a in e.key_exprs {
		fixup_location_expr(a, file, procs)
	}
}

fixup_location_stmt :: proc(stmt: ^ast.Stmt, file: ^source.File, procs: []ast.Proc) {
	if stmt == nil {
		return
	}
	if stmt.lhs != nil { fixup_location_expr(stmt.lhs, file, procs) }
	for le in stmt.lhs_list {
		fixup_location_expr(le, file, procs)
	}
	if stmt.expr != nil { fixup_location_expr(stmt.expr, file, procs) }
	for ee in stmt.exprs {
		fixup_location_expr(ee, file, procs)
	}
	fixup_location_expr(stmt.cond, file, procs)
	fixup_location_stmt(stmt.init, file, procs)
	fixup_location_stmt(stmt.post, file, procs)
	for bs in stmt.body {
		fixup_location_stmt(bs, file, procs)
	}
	for bs in stmt.else_body {
		fixup_location_stmt(bs, file, procs)
	}
	for c in stmt.cases {
		for v in c.values {
			fixup_location_expr(v, file, procs)
		}
		for bs in c.body {
			fixup_location_stmt(bs, file, procs)
		}
	}
}

// expr_has_ident reports whether e names anything. A compound constant that
// contains a name is left for sema: only sema knows whether the name is a
// polymorphic parameter shadowing a package-level constant.
expr_has_ident :: proc(e: ^ast.Expr) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Ident {
		return true
	}
	if expr_has_ident(e.left) || expr_has_ident(e.right) || expr_has_ident(e.low) || expr_has_ident(e.high) {
		return true
	}
	for a in e.args {
		if expr_has_ident(a) {
			return true
		}
	}
	return false
}

// expr_refs_poly_scope reports whether e names a polymorphic parameter that is
// in scope, so a parse-time constant fold must not resolve the name against a
// package-level constant of the same name (`[3*N]int` in a `proc($N: int)` body
// with a global `N`).
expr_refs_poly_scope :: proc(p: ^Helper, e: ^ast.Expr) -> bool {
	if e == nil || len(p.poly_scope) == 0 {
		return false
	}
	#partial switch e.kind {
	case .Ident:
		name := e.name
		for pn in p.poly_scope {
			if pn == name {
				return true
			}
			if len(pn) > 0 && pn[0] == '$' && pn[1:] == name {
				return true
			}
			if len(name) > 0 && name[0] == '$' && name[1:] == pn {
				return true
			}
		}
	}
	if expr_refs_poly_scope(p, e.left) || expr_refs_poly_scope(p, e.right) ||
	   expr_refs_poly_scope(p, e.low) || expr_refs_poly_scope(p, e.high) {
		return true
	}
	for a in e.args {
		if expr_refs_poly_scope(p, a) {
			return true
		}
	}
	return false
}

eval_parser_const_int :: proc(p: ^Helper, e: ^ast.Expr) -> (int, bool) {
	if e == nil {
		return 0, false
	}
	#partial switch e.kind {
	case .Int_Literal:
		return int(e.int_value), true
	case .Char_Literal:
		return int(e.int_value), true
	case .Ident:
		if p.const_ints == nil {
			return 0, false
		}
		v, ok := p.const_ints[e.name]
		return v, ok
	case .Unary:
		v, ok := eval_parser_const_int(p, e.left)
		if !ok {
			return 0, false
		}
		if e.unary_op == .Neg {
			return -v, true
		}
	case .Binary:
		lv, lok := eval_parser_const_int(p, e.left)
		rv, rok := eval_parser_const_int(p, e.right)
		if !lok || !rok {
			return 0, false
		}
		#partial switch e.binary_op {
		case .Add: return lv + rv, true
		case .Sub: return lv - rv, true
		case .Mul: return lv * rv, true
		case .Quo:
			if rv == 0 { return 0, false }
			return lv / rv, true
		case .Rem:
			if rv == 0 { return 0, false }
			return lv % rv, true
		case .Shl:
			if rv < 0 || rv >= 64 { return 0, false }
			return lv << u8(rv), true
		case .Shr:
			if rv < 0 || rv >= 64 { return 0, false }
			return lv >> u8(rv), true
		}
	}
	return 0, false
}

rewrite_type_ref_name :: proc(te: ^ast.Type_Expr, from_name, to_name: string) {
	if te == nil {
		return
	}
	if te.kind == .Named {
		if te.pkg == "" && len(te.name) == len(from_name) && te.name == from_name {
			te.name = to_name
		}
		if len(te.array_len_name) == len(from_name) && te.array_len_name == from_name {
			te.array_len_name = to_name
		}
		if len(te.bitset_underlying) == len(from_name) && te.bitset_underlying == from_name {
			te.bitset_underlying = to_name
		}
		for ta in te.type_args {
			rewrite_type_ref_name(ta, from_name, to_name)
		}
		return
	}
	if te.kind == .Pointer || te.kind == .Slice || te.kind == .Multi_Pointer {
		rewrite_type_ref_name(te.elem, from_name, to_name)
		return
	}
	if len(te.array_len_name) == len(from_name) && te.array_len_name == from_name {
		te.array_len_name = to_name
	}
	if len(te.bitset_underlying) == len(from_name) && te.bitset_underlying == from_name {
		te.bitset_underlying = to_name
	}
	rewrite_type_ref_name(te.elem, from_name, to_name)
	rewrite_type_ref_name(te.key_elem, from_name, to_name)
	rewrite_type_ref_name(te.array_index_type, from_name, to_name)
	rewrite_expr_ref_name(te.bitset_lower_expr, from_name, to_name)
	rewrite_expr_ref_name(te.bitset_upper_expr, from_name, to_name)
	for ta in te.type_args {
		rewrite_type_ref_name(ta, from_name, to_name)
	}
	for &pr in te.proc_params {
		rewrite_type_ref_name(pr.type_expr, from_name, to_name)
	}
	for &pr in te.proc_returns {
		rewrite_type_ref_name(pr.type_expr, from_name, to_name)
	}
	for &fld in te.anon_fields {
		rewrite_type_ref_name(fld.type_expr, from_name, to_name)
	}
	for tv in te.anon_variants {
		rewrite_type_ref_name(tv, from_name, to_name)
	}
	rewrite_expr_ref_name(te.array_len_expr, from_name, to_name)
	rewrite_expr_ref_name(te.const_expr, from_name, to_name)
}

rewrite_expr_ref_name :: proc(e: ^ast.Expr, from_name, to_name: string) {
	if e == nil {
		return
	}
	#partial switch e.kind {
	case .Ident:
		if len(e.name) == len(from_name) && e.name == from_name {
			e.name = to_name
		}
		if e.type_expr != nil { rewrite_type_ref_name(e.type_expr, from_name, to_name) }
		return
	case .Int_Literal, .Float_Literal, .Char_Literal, .Bool_Literal, .Nil_Literal,
	     .String_Literal, .Imaginary_Literal, .Implicit_Selector,
	     .Caller_Location, .Uninitialized:
		if e.type_expr != nil { rewrite_type_ref_name(e.type_expr, from_name, to_name) }
		return
	case .Unary, .Address_Of, .Deref, .Or_Return, .Or_Break, .Or_Continue, .Spread, .Field:
		if e.left != nil { rewrite_expr_ref_name(e.left, from_name, to_name) }
		if e.type_expr != nil { rewrite_type_ref_name(e.type_expr, from_name, to_name) }
		return
	case .Cast, .Type_Assert:
		if e.left != nil { rewrite_expr_ref_name(e.left, from_name, to_name) }
		if e.type_expr != nil { rewrite_type_ref_name(e.type_expr, from_name, to_name) }
		return
	case .Binary, .Or_Else, .Range_Expr:
		if e.left != nil { rewrite_expr_ref_name(e.left, from_name, to_name) }
		if e.right != nil { rewrite_expr_ref_name(e.right, from_name, to_name) }
		if e.type_expr != nil { rewrite_type_ref_name(e.type_expr, from_name, to_name) }
		return
	case .Ternary:
		if e.left != nil { rewrite_expr_ref_name(e.left, from_name, to_name) }
		if e.right != nil { rewrite_expr_ref_name(e.right, from_name, to_name) }
		if e.low != nil { rewrite_expr_ref_name(e.low, from_name, to_name) }
		if e.type_expr != nil { rewrite_type_ref_name(e.type_expr, from_name, to_name) }
		return
	case .Slice_Expr:
		if e.left != nil { rewrite_expr_ref_name(e.left, from_name, to_name) }
		if e.low != nil { rewrite_expr_ref_name(e.low, from_name, to_name) }
		if e.high != nil { rewrite_expr_ref_name(e.high, from_name, to_name) }
		if e.type_expr != nil { rewrite_type_ref_name(e.type_expr, from_name, to_name) }
		return
	}
	if (e.kind == .Call || e.kind == .Struct_Literal) && len(e.name) == len(from_name) && e.name == from_name {
		e.name = to_name
	}
	if e.left != nil { rewrite_expr_ref_name(e.left, from_name, to_name) }
	if e.right != nil { rewrite_expr_ref_name(e.right, from_name, to_name) }
	if e.low != nil { rewrite_expr_ref_name(e.low, from_name, to_name) }
	if e.high != nil { rewrite_expr_ref_name(e.high, from_name, to_name) }
	for a in e.args {
		rewrite_expr_ref_name(a, from_name, to_name)
	}
	for a in e.key_exprs {
		rewrite_expr_ref_name(a, from_name, to_name)
	}
	if e.type_expr != nil { rewrite_type_ref_name(e.type_expr, from_name, to_name) }
}

rewrite_stmt_ref_name :: proc(stmt: ^ast.Stmt, from_name, to_name: string, shadowed: bool = false) {
	if stmt == nil || shadowed {
		return
	}
	#partial switch stmt.kind {
	case .Break, .Continue, .Fallthrough:
		return
	case .Expr:
		if stmt.expr != nil { rewrite_expr_ref_name(stmt.expr, from_name, to_name) }
		return
	case .Return:
		if stmt.expr != nil { rewrite_expr_ref_name(stmt.expr, from_name, to_name) }
		for ee in stmt.exprs {
			rewrite_expr_ref_name(ee, from_name, to_name)
		}
		return
	case .Var_Decl:
		if stmt.type_expr != nil { rewrite_type_ref_name(stmt.type_expr, from_name, to_name) }
		if stmt.expr != nil { rewrite_expr_ref_name(stmt.expr, from_name, to_name) }
		for ee in stmt.exprs {
			rewrite_expr_ref_name(ee, from_name, to_name)
		}
		return
	case .Assign:
		if stmt.lhs != nil { rewrite_expr_ref_name(stmt.lhs, from_name, to_name) }
		for le in stmt.lhs_list {
			rewrite_expr_ref_name(le, from_name, to_name)
		}
		if stmt.expr != nil { rewrite_expr_ref_name(stmt.expr, from_name, to_name) }
		for ee in stmt.exprs {
			rewrite_expr_ref_name(ee, from_name, to_name)
		}
		return
	case .Using:
		if stmt.expr != nil { rewrite_expr_ref_name(stmt.expr, from_name, to_name) }
		return
	case .Defer, .Block:
		rewrite_stmts_ref_name(stmt.body, from_name, to_name, shadowed)
		return
	case .If:
		if stmt.cond != nil { rewrite_expr_ref_name(stmt.cond, from_name, to_name) }
		if stmt.init != nil { rewrite_stmt_ref_name(stmt.init, from_name, to_name) }
		if stmt.post != nil { rewrite_stmt_ref_name(stmt.post, from_name, to_name) }
		rewrite_stmts_ref_name(stmt.body, from_name, to_name, shadowed)
		rewrite_stmts_ref_name(stmt.else_body, from_name, to_name, shadowed)
		return
	}
	if stmt.type_expr != nil { rewrite_type_ref_name(stmt.type_expr, from_name, to_name) }
	if stmt.lhs != nil { rewrite_expr_ref_name(stmt.lhs, from_name, to_name) }
	for le in stmt.lhs_list {
		rewrite_expr_ref_name(le, from_name, to_name)
	}
	if stmt.expr != nil { rewrite_expr_ref_name(stmt.expr, from_name, to_name) }
	for ee in stmt.exprs {
		rewrite_expr_ref_name(ee, from_name, to_name)
	}
	// #unroll arguments (parser2 lowering) hold expressions like any other
	// statement field and can name a nested constant.
	for arg in stmt.unroll_args {
		rewrite_expr_ref_name(arg.expr, from_name, to_name)
	}
	if stmt.cond != nil { rewrite_expr_ref_name(stmt.cond, from_name, to_name) }
	if stmt.init != nil { rewrite_stmt_ref_name(stmt.init, from_name, to_name) }
	if stmt.post != nil { rewrite_stmt_ref_name(stmt.post, from_name, to_name) }
	body_shadow_rn := shadowed
	if stmt.kind == .For_Iter {
		for n in stmt.names {
			if len(n) == len(from_name) && n == from_name {
				body_shadow_rn = true
			}
		}
	}
	if len(stmt.switch_var) == len(from_name) && stmt.switch_var == from_name {
		body_shadow_rn = true
	}
	rewrite_stmts_ref_name(stmt.body, from_name, to_name, body_shadow_rn)
	rewrite_stmts_ref_name(stmt.else_body, from_name, to_name, body_shadow_rn)
	for c in stmt.cases {
		for v in c.values {
			rewrite_expr_ref_name(v, from_name, to_name)
		}
		rewrite_stmts_ref_name(c.body, from_name, to_name, body_shadow_rn)
	}
}

rewrite_stmts_ref_name :: proc(stmts: []^ast.Stmt, from_name, to_name: string, shadowed: bool) {
	shadow := shadowed
	for bs in stmts {
		if bs == nil {
			continue
		}
		rewrite_stmt_ref_name(bs, from_name, to_name, shadow)
		if bs.kind == .Var_Decl {
			if len(bs.name) == len(from_name) && bs.name == from_name {
				shadow = true
			}
			for n in bs.names {
				if len(n) == len(from_name) && n == from_name {
					shadow = true
				}
			}
		}
	}
}

nested_mangled_name :: proc(orig: string, counter: int) -> string {
	// Same text as fmt.aprintf("%s$nested%d", orig, counter) without fmt's
	// runtime format parsing: this runs once per nested declaration.
	digits := 1
	v := counter
	for v >= 10 {
		v /= 10
		digits += 1
	}
	suffix :: "$nested"
	buf := make([]u8, len(orig) + len(suffix) + digits)
	copy(buf, orig)
	copy(buf[len(orig):], suffix)
	i := len(buf)
	v = counter
	for _ in 0 ..< digits {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
	}
	return string(buf)
}

mangle_nested_decls :: proc(p: ^Helper, body: []^ast.Stmt, snap_consts, snap_structs, snap_enums, snap_unions, snap_distincts, snap_bit_sets, snap_simds, snap_procs, snap_groups: int) {
	// Nothing to mangle (and no nested-proc aliases to hoist) when parsing the
	// body introduced no nested declarations at all: skip the whole walk.
	if len(p.nested_consts) == snap_consts &&
	   len(p.nested_structs) == snap_structs &&
	   len(p.nested_enums) == snap_enums &&
	   len(p.nested_unions) == snap_unions &&
	   len(p.nested_distincts) == snap_distincts &&
	   len(p.nested_bit_sets) == snap_bit_sets &&
	   len(p.nested_simd_types) == snap_simds &&
	   len(p.nested_procs) == snap_procs &&
	   len(p.nested_groups) == snap_groups {
		return
	}
	apply :: proc(p2: ^Helper, body: []^ast.Stmt, from_name, to_name: string) {
		for bs in body {
			rewrite_stmt_ref_name(bs, from_name, to_name)
		}
		for np, ni in p2.nested_procs {
			_ = np
			_ = ni
		}
	}
	_ = apply
	// Bodies of nested procs added during this body also see these names.
	rewrite_all :: proc(p2: ^Helper, body: []^ast.Stmt, snap_procs2: int, from_name, to_name: string) {
		rewrite_stmts_ref_name(body, from_name, to_name, false)
		for &nc2 in p2.nested_consts {
			rewrite_expr_ref_name(nc2.expr, from_name, to_name)
		}
		for &ns2 in p2.nested_structs {
			for &fld2 in ns2.fields {
				rewrite_type_ref_name(fld2.type_expr, from_name, to_name)
			}
		}
		for &ne2 in p2.nested_enums {
			rewrite_type_ref_name(ne2.underlying, from_name, to_name)
			for &ef2 in ne2.fields {
				rewrite_expr_ref_name(ef2.value, from_name, to_name)
			}
		}
		for &nu2 in p2.nested_unions {
			for tv2 in nu2.variants {
				rewrite_type_ref_name(tv2, from_name, to_name)
			}
		}
		for &nd2 in p2.nested_distincts {
			rewrite_type_ref_name(nd2.underlying, from_name, to_name)
		}
		for &nb2 in p2.nested_bit_sets {
			rewrite_type_ref_name(nb2.type_expr, from_name, to_name)
		}
		for &nsimd2 in p2.nested_simd_types {
			rewrite_type_ref_name(nsimd2.type_expr, from_name, to_name)
		}
		for ni in snap_procs2 ..< len(p2.nested_procs) {
			np := &p2.nested_procs[ni]
			for &pr in np.params {
				rewrite_type_ref_name(pr.type_expr, from_name, to_name)
			}
			for &pr in np.returns {
				rewrite_type_ref_name(pr.type_expr, from_name, to_name)
			}
			rewrite_type_ref_name(np.return_type, from_name, to_name)
			{
				param_shadow_rn := false
				for prm_rn in np.params {
					if len(prm_rn.name) == len(from_name) && prm_rn.name == from_name {
						param_shadow_rn = true
					}
				}
				rewrite_stmts_ref_name(np.body, from_name, to_name, param_shadow_rn)
			}
		}
	}
	Scope_Info :: struct {
		key: uintptr,
		stmt: ^ast.Stmt,
		stmts: []^ast.Stmt,
	}
	Marker :: struct {
		kind: u8,
		idx: int,
		scope_key: uintptr,
		scope_stmt: ^ast.Stmt,
		scope_stmts: []^ast.Stmt,
		depth: int,
		// Ancestor scope keys are stored in one shared pool (off/len) instead
		// of a per-marker dynamic array: the walk creates a marker for every
		// nested declaration and the copies dominated its cost.
		anc_off: int,
		anc_len: int,
	}
	markers := make([dynamic]Marker, 0, 8)
	defer delete(markers)
	anc_pool := make([dynamic]uintptr, 0, 64)
	defer delete(anc_pool)
	ancestors := make([dynamic]uintptr, 0, 16)
	defer delete(ancestors)
	collect_stmts :: proc(p2: ^Helper, stmts: []^ast.Stmt, scope: Scope_Info, depth: int, ancestors: ^[dynamic]uintptr, markers: ^[dynamic]Marker, anc_pool: ^[dynamic]uintptr) {
		for stmt in stmts {
			if stmt.nested_kind != 0 {
				for k in 0 ..< stmt.nested_count {
					anc_off := len(anc_pool^)
					append(anc_pool, ..ancestors[:])
					append(markers, Marker{kind = stmt.nested_kind, idx = stmt.nested_idx + k, scope_key = scope.key, scope_stmt = scope.stmt, scope_stmts = scope.stmts, depth = depth, anc_off = anc_off, anc_len = len(ancestors^)})
				}
			}
			collect_stmt(p2, stmt, scope, depth, ancestors, markers, anc_pool)
		}
	}
	collect_stmt :: proc(p2: ^Helper, stmt: ^ast.Stmt, scope: Scope_Info, depth: int, ancestors: ^[dynamic]uintptr, markers: ^[dynamic]Marker, anc_pool: ^[dynamic]uintptr) {
		if stmt == nil { return }
		if stmt.kind == .When {
			collect_stmts(p2, stmt.body, scope, depth, ancestors, markers, anc_pool)
			collect_stmts(p2, stmt.else_body, scope, depth, ancestors, markers, anc_pool)
			if stmt.init != nil { collect_stmt(p2, stmt.init, scope, depth, ancestors, markers, anc_pool) }
			if stmt.post != nil { collect_stmt(p2, stmt.post, scope, depth, ancestors, markers, anc_pool) }
			return
		}
		append(ancestors, uintptr(rawptr(stmt)))
		collect_stmts(p2, stmt.body, Scope_Info{key = uintptr(rawptr(stmt)), stmt = stmt}, depth + 1, ancestors, markers, anc_pool)
		collect_stmts(p2, stmt.else_body, Scope_Info{key = uintptr(rawptr(stmt)), stmt = stmt}, depth + 1, ancestors, markers, anc_pool)
		for ci in 0 ..< len(stmt.cases) {
			case_key := uintptr(rawptr(&stmt.cases[ci]))
			append(ancestors, case_key)
			collect_stmts(p2, stmt.cases[ci].body, Scope_Info{key = case_key, stmts = stmt.cases[ci].body}, depth + 1, ancestors, markers, anc_pool)
			pop(ancestors)
		}
		pop(ancestors)
		if stmt.init != nil { collect_stmt(p2, stmt.init, scope, depth, ancestors, markers, anc_pool) }
		if stmt.post != nil { collect_stmt(p2, stmt.post, scope, depth, ancestors, markers, anc_pool) }
	}
	collect_stmts(p, body, Scope_Info{}, 0, &ancestors, &markers, &anc_pool)
	// Process deepest/latest markers first so inner-scope renames win their subtree.
	for i in 0 ..< len(markers) {
		for j in i + 1 ..< len(markers) {
			if markers[j].depth > markers[i].depth {
				tmp_m := markers[i]
				markers[i] = markers[j]
				markers[j] = tmp_m
			}
		}
	}
	decl_name_of :: proc(p2: ^Helper, kind: u8, idx: int) -> string {
		switch kind {
		case 1: return p2.nested_consts[idx].name
		case 2: return p2.nested_structs[idx].name
		case 3: return p2.nested_enums[idx].name
		case 4: return p2.nested_unions[idx].name
		case 5: return p2.nested_distincts[idx].name
		case 6: return p2.nested_bit_sets[idx].name
		case 7: return p2.nested_simd_types[idx].name
		case 8: return p2.nested_groups[idx].name
		}
		return ""
	}
	set_decl_name :: proc(p2: ^Helper, kind: u8, idx: int, name: string) {
		switch kind {
		case 1: p2.nested_consts[idx].name = name
		case 2: p2.nested_structs[idx].name = name
		case 3: p2.nested_enums[idx].name = name
		case 4: p2.nested_unions[idx].name = name
		case 5: p2.nested_distincts[idx].name = name
		case 6: p2.nested_bit_sets[idx].name = name
		case 7: p2.nested_simd_types[idx].name = name
		case 8: p2.nested_groups[idx].name = name
		}
	}
	rewrite_decl_exprs :: proc(p2: ^Helper, kind: u8, idx: int, from_name, to_name: string) {
		switch kind {
		case 1:
			rewrite_type_ref_name(p2.nested_consts[idx].type_expr, from_name, to_name)
			rewrite_expr_ref_name(p2.nested_consts[idx].expr, from_name, to_name)
		case 2:
			for &fld2 in p2.nested_structs[idx].fields { rewrite_type_ref_name(fld2.type_expr, from_name, to_name) }
		case 3:
			rewrite_type_ref_name(p2.nested_enums[idx].underlying, from_name, to_name)
			for &ef2 in p2.nested_enums[idx].fields { rewrite_expr_ref_name(ef2.value, from_name, to_name) }
		case 4:
			for tv2 in p2.nested_unions[idx].variants { rewrite_type_ref_name(tv2, from_name, to_name) }
		case 5: rewrite_type_ref_name(p2.nested_distincts[idx].underlying, from_name, to_name)
		case 6: rewrite_type_ref_name(p2.nested_bit_sets[idx].type_expr, from_name, to_name)
		case 7: rewrite_type_ref_name(p2.nested_simd_types[idx].type_expr, from_name, to_name)
		}
	}
	Processed_Entry :: struct {
		scope_key: uintptr,
		orig: string,
		mangled: string,
	}
	processed := make([dynamic]Processed_Entry, 0, 8)
	defer delete(processed)
	// Scope of each batch nested proc, from its alias declaration in this
	// body, so a marker rename only rewrites procs that can actually see
	// the declaration (same scope or a nested scope under it). Without
	// this, a same-named decl in a sibling block rewrites the other
	// block's procs to the wrong mangled type.
	Proc_Scope_Entry :: struct {
		proc_idx: int,
		orig: string,
		mangled: string,
		scope_key: uintptr,
		anc: []uintptr,
	}
	proc_scopes := make([dynamic]Proc_Scope_Entry, 0, 8)
	defer {
		for pse_free in proc_scopes {
			delete(pse_free.anc)
		}
		delete(proc_scopes)
	}
	alias_ancestors := make([dynamic]uintptr, 0, 16)
	defer delete(alias_ancestors)
	alias_collect_stmts :: proc(p2: ^Helper, stmts: []^ast.Stmt, scope_key: uintptr, ancestors: ^[dynamic]uintptr, entries: ^[dynamic]Proc_Scope_Entry, snap_procs_a: int) {
		for stmt in stmts {
			if stmt != nil && stmt.kind == .Var_Decl && stmt.expr != nil && stmt.expr.kind == .Ident && len(stmt.expr.name) > 15 && stmt.expr.name[:15] == "__odinc_nested_" {
				for ni_a in snap_procs_a ..< len(p2.nested_procs) {
					if p2.nested_procs[ni_a].name == stmt.expr.name {
						anc_copy := make([]uintptr, len(ancestors^))
						copy(anc_copy, ancestors^[:])
						append(entries, Proc_Scope_Entry{proc_idx = ni_a, orig = stmt.name, mangled = stmt.expr.name, scope_key = scope_key, anc = anc_copy})
						break
					}
				}
			}
			alias_collect_stmt(p2, stmt, scope_key, ancestors, entries, snap_procs_a)
		}
	}
	alias_collect_stmt :: proc(p2: ^Helper, stmt: ^ast.Stmt, scope_key: uintptr, ancestors: ^[dynamic]uintptr, entries: ^[dynamic]Proc_Scope_Entry, snap_procs_a: int) {
		if stmt == nil { return }
		if stmt.kind == .When {
			alias_collect_stmts(p2, stmt.body, scope_key, ancestors, entries, snap_procs_a)
			alias_collect_stmts(p2, stmt.else_body, scope_key, ancestors, entries, snap_procs_a)
			if stmt.init != nil { alias_collect_stmt(p2, stmt.init, scope_key, ancestors, entries, snap_procs_a) }
			if stmt.post != nil { alias_collect_stmt(p2, stmt.post, scope_key, ancestors, entries, snap_procs_a) }
			return
		}
		append(ancestors, uintptr(rawptr(stmt)))
		alias_collect_stmts(p2, stmt.body, uintptr(rawptr(stmt)), ancestors, entries, snap_procs_a)
		alias_collect_stmts(p2, stmt.else_body, uintptr(rawptr(stmt)), ancestors, entries, snap_procs_a)
		for ci_a in 0 ..< len(stmt.cases) {
			case_key_a := uintptr(rawptr(&stmt.cases[ci_a]))
			append(ancestors, case_key_a)
			alias_collect_stmts(p2, stmt.cases[ci_a].body, case_key_a, ancestors, entries, snap_procs_a)
			pop(ancestors)
		}
		pop(ancestors)
		if stmt.init != nil { alias_collect_stmt(p2, stmt.init, scope_key, ancestors, entries, snap_procs_a) }
		if stmt.post != nil { alias_collect_stmt(p2, stmt.post, scope_key, ancestors, entries, snap_procs_a) }
	}
	alias_collect_stmts(p, body, 0, &alias_ancestors, &proc_scopes, snap_procs)
	np_has_scope := make([]bool, len(p.nested_procs))
	defer delete(np_has_scope)
	for pse_seen in proc_scopes {
		np_has_scope[pse_seen.proc_idx] = true
	}
	for mi in 0 ..< len(markers) {
		mk := markers[mi]
		orig := decl_name_of(p, mk.kind, mk.idx)
		reuse_mangled := ""
		// Procedure groups are always renamed: bodies from different
		// procedures of one file share the file-level group table, so an
		// unrenamed group would merge with every same-named group.
		if mk.kind != 8 {
			for pe in processed {
				if pe.scope_key == mk.scope_key && pe.orig == orig {
					reuse_mangled = pe.mangled
					break
				}
			}
		}
		mangled := reuse_mangled
		if mangled == "" {
			p.nested_counter += 1
			mangled = nested_mangled_name(orig, p.nested_counter)
			set_decl_name(p, mk.kind, mk.idx, mangled)
			append_fast(&processed, Processed_Entry{scope_key = mk.scope_key, orig = orig, mangled = mangled})
			// Body references: scope subtree (or whole body for root scope).
			// The blank identifier is never a reference to the declaration:
			// `_ :: 3` declares nothing, so `_ = 3` must not be rewritten to
			// the mangled name (the reference would then be an assignment to
			// a constant).
			if orig != "_" {
				if mk.scope_stmt != nil {
					rewrite_stmt_ref_name(mk.scope_stmt, orig, mangled)
				} else if mk.scope_stmts != nil {
					for cs in mk.scope_stmts {
						rewrite_stmt_ref_name(cs, orig, mangled)
					}
				} else {
					for bs in body {
						rewrite_stmt_ref_name(bs, orig, mangled)
					}
				}
			}
			// Declaration expressions of decls in this scope or nested scopes.
			for mj in 0 ..< len(markers) {
				m2 := markers[mj]
				in_scope := mk.scope_key == 0 || m2.scope_key == mk.scope_key
				if !in_scope {
					for ai in m2.anc_off ..< m2.anc_off + m2.anc_len {
						if anc_pool[ai] == mk.scope_key { in_scope = true; break }
					}
				}
				if in_scope && orig != "_" {
					rewrite_decl_exprs(p, m2.kind, m2.idx, orig, mangled)
				}
			}
			// Nested proc bodies in this batch may reference the decl, but
			// only procs declared in this marker's scope (or a nested scope
			// under it) see it: a same-named decl in a sibling block must
			// not rewrite them. Procs with no alias in this body keep the
			// previous unconditional rewrite.
			for pse_np in proc_scopes {
				in_s_np := mk.scope_key == 0 || pse_np.scope_key == mk.scope_key
				if !in_s_np {
					for anc_np in pse_np.anc {
						if anc_np == mk.scope_key { in_s_np = true; break }
					}
				}
				if in_s_np && orig != "_" {
					np := &p.nested_procs[pse_np.proc_idx]
					for &pr in np.params { rewrite_type_ref_name(pr.type_expr, orig, mangled) }
					for &pr in np.returns { rewrite_type_ref_name(pr.type_expr, orig, mangled) }
					rewrite_type_ref_name(np.return_type, orig, mangled)
					{
						psh4365 := false
						for prm4365 in np.params { if prm4365.name == orig { psh4365 = true } }
						rewrite_stmts_ref_name(np.body, orig, mangled, psh4365)
					}
				}
			}
			for ni in snap_procs ..< len(p.nested_procs) {
				if np_has_scope[ni] || orig == "_" {
					continue
				}
				np := &p.nested_procs[ni]
				for &pr in np.params { rewrite_type_ref_name(pr.type_expr, orig, mangled) }
				for &pr in np.returns { rewrite_type_ref_name(pr.type_expr, orig, mangled) }
				rewrite_type_ref_name(np.return_type, orig, mangled)
				{
					psh4365 := false
					for prm4365 in np.params { if prm4365.name == orig { psh4365 = true } }
					rewrite_stmts_ref_name(np.body, orig, mangled, psh4365)
				}
			}
		} else {
			set_decl_name(p, mk.kind, mk.idx, mangled)
		}
		// A local constant hoisted to file scope may alias (or otherwise
		// mention) a procedure declared later in the same body: the alias is
		// only known after the body is lowered, so rewrite those references
		// to the hoisted procedure name now.
		if mk.kind == 1 {
			cd_pn := &p.nested_consts[mk.idx]
			if cd_pn.expr != nil {
				for pse_n in proc_scopes {
					vis_n := pse_n.scope_key == 0 || pse_n.scope_key == mk.scope_key
					if !vis_n {
						for ai_n in mk.anc_off ..< mk.anc_off + mk.anc_len {
							if anc_pool[ai_n] == pse_n.scope_key { vis_n = true; break }
						}
					}
					if vis_n {
						rewrite_expr_ref_name(cd_pn.expr, pse_n.orig, pse_n.mangled)
					}
				}
			}
		}
	}
	// A group declared before its member procedures in the same body: at
	// lowering time the members were not yet in nested_proc_names, so their
	// names stayed plain instead of the hoisted __odinc_nested_N_<name>.
	// Now that the whole body is lowered, rewrite this batch's group
	// members through the body's own nested-proc aliases, falling back to
	// the file-wide map for members declared in an enclosing body.
	if len(p.nested_groups) > snap_groups {
		for gi_a in snap_groups ..< len(p.nested_groups) {
			// The group's own marker gives its scope; a member proc is
			// visible to it when declared in the same scope, an enclosing
			// scope, or a scope nested under the group's.
			gscope_a: uintptr = 0
			ganc_off_a, ganc_len_a := 0, 0
			for mk_g in markers {
				if mk_g.kind == 8 && mk_g.idx == gi_a {
					gscope_a = mk_g.scope_key
					ganc_off_a = mk_g.anc_off
					ganc_len_a = mk_g.anc_len
					break
				}
			}
			for &mem_a in p.nested_groups[gi_a].members {
				found_a := false
				for pse_g in proc_scopes {
					if pse_g.orig != mem_a {
						continue
					}
					visible_g := pse_g.scope_key == 0 || pse_g.scope_key == gscope_a
					if !visible_g {
						for anc_g in pse_g.anc {
							if anc_g == gscope_a { visible_g = true; break }
						}
					}
					if !visible_g {
						for ai_g in ganc_off_a ..< ganc_off_a + ganc_len_a {
							if anc_pool[ai_g] == pse_g.scope_key { visible_g = true; break }
						}
					}
					if visible_g {
						mem_a = pse_g.mangled
						found_a = true
						break
					}
				}
				if !found_a {
					for pse_g2 in proc_scopes {
						if pse_g2.orig == mem_a {
							mem_a = pse_g2.mangled
							found_a = true
							break
						}
					}
				}
				if !found_a && p.nested_proc_names != nil {
					if hoisted_a, ok_a := p.nested_proc_names[mem_a]; ok_a {
						mem_a = hoisted_a
					}
				}
			}
		}
	}
	// Sibling nested procs may call each other by their original names.
	for ni in snap_procs ..< len(p.nested_procs) {
		full_name := p.nested_procs[ni].name
		orig_np := ""
		if len(full_name) > 15 && full_name[:15] == "__odinc_nested_" {
			ci7 := 15
			for ci7 < len(full_name) && full_name[ci7] >= '0' && full_name[ci7] <= '9' {
				ci7 += 1
			}
			if ci7 < len(full_name) && full_name[ci7] == '_' && ci7 + 1 < len(full_name) {
				orig_np = full_name[ci7+1:]
			}
		}
		if orig_np == "" {
			continue
		}
		for nj in snap_procs ..< len(p.nested_procs) {
			if nj == ni {
				continue
			}
			{
				psh4394 := false
				for prm4394 in p.nested_procs[nj].params { if prm4394.name == orig_np { psh4394 = true } }
				rewrite_stmts_ref_name(p.nested_procs[nj].body, orig_np, full_name, psh4394)
			}
			for &pr in p.nested_procs[nj].params {
				if pr.default_expr != nil {
					rewrite_expr_ref_name(pr.default_expr, orig_np, full_name)
				}
			}
		}
	}
	hoist_nested_aliases(body)
}

hoist_nested_alias_list :: proc(list: []^ast.Stmt) {
	if len(list) < 2 {
		return
	}
	// Stable partition: nested-proc alias declarations first.
	out_list := make([]^ast.Stmt, len(list))
	defer delete(out_list)
	w := 0
	for bs in list {
		if bs.kind == .Var_Decl && bs.expr != nil && bs.expr.kind == .Ident && len(bs.expr.name) > 15 && bs.expr.name[:15] == "__odinc_nested_" {
			out_list[w] = bs
			w += 1
		}
	}
	if w == 0 {
		return
	}
	for bs in list {
		if !(bs.kind == .Var_Decl && bs.expr != nil && bs.expr.kind == .Ident && len(bs.expr.name) > 15 && bs.expr.name[:15] == "__odinc_nested_") {
			out_list[w] = bs
			w += 1
		}
	}
	copy(list, out_list)
}

hoist_nested_aliases :: proc(list: []^ast.Stmt) {
	hoist_nested_alias_list(list)
	for bs in list {
		if len(bs.body) > 0 {
			hoist_nested_aliases(bs.body)
		}
		if len(bs.else_body) > 0 {
			hoist_nested_aliases(bs.else_body)
		}
		for &case_h in bs.cases {
			if len(case_h.body) > 0 {
				hoist_nested_aliases(case_h.body)
			}
		}
	}
}

inject_nested_struct_poly_params :: proc(sd: ^ast.Struct_Decl) {
	extra := make([dynamic]string, 0, 2)
	for &f in sd.fields {
		collect_type_poly_names(f.type_expr, &extra)
	}
	if len(extra) == 0 { delete(extra); return }
	merged := make([dynamic]string, 0, len(sd.poly_names) + len(extra))
	for n in sd.poly_names { append_fast(&merged, n) }
	for n in extra {
		found := false
		for m in merged { if m == n { found = true; break } }
		if !found { append_fast(&merged, n) }
	}
	delete(extra)
	if len(merged) > len(sd.poly_names) {
		sd.poly_names = merged[:]
	} else {
		delete(merged)
	}
}

inject_nested_union_poly_params :: proc(ud: ^ast.Union_Decl) {
	extra := make([dynamic]string, 0, 2)
	for v in ud.variants {
		collect_type_poly_names(v, &extra)
	}
	if len(extra) == 0 { delete(extra); return }
	merged := make([dynamic]string, 0, len(ud.poly_names) + len(extra))
	for n in ud.poly_names { append_fast(&merged, n) }
	for n in extra {
		found := false
		for m in merged { if m == n { found = true; break } }
		if !found { append_fast(&merged, n) }
	}
	delete(extra)
	if len(merged) > len(ud.poly_names) {
		ud.poly_names = merged[:]
	} else {
		delete(merged)
	}
}

collect_type_poly_names :: proc(te: ^ast.Type_Expr, names: ^[dynamic]string) {
	if te == nil {
		return
	}
	if te.kind == .Polymorphic {
		found := false
		for n in names^ {
			if n == te.name {
				found = true
				break
			}
		}
		if !found {
			append(names, te.name)
		}
	}
	if len(te.array_len_name) > 1 && te.array_len_name[0] == '$' {
		found := false
		for n in names^ {
			if n == te.array_len_name[1:] {
				found = true
				break
			}
		}
		if !found {
			append(names, te.array_len_name[1:])
		}
	}
	if len(te.bitset_underlying) > 1 && te.bitset_underlying[0] == '$' {
		found := false
		for n in names^ {
			if n == te.bitset_underlying[1:] {
				found = true
				break
			}
		}
		if !found {
			append(names, te.bitset_underlying[1:])
		}
	}
	if te.elem != nil { collect_type_poly_names(te.elem, names) }
	if te.anon_bit_backing != nil { collect_type_poly_names(te.anon_bit_backing, names) }
	if te.key_elem != nil { collect_type_poly_names(te.key_elem, names) }
	for ta in te.type_args {
		collect_type_poly_names(ta, names)
	}
	for &pr in te.proc_params {
		collect_type_poly_names(pr.type_expr, names)
	}
	for &pr in te.proc_returns {
		collect_type_poly_names(pr.type_expr, names)
	}
	for &fld in te.anon_fields {
		collect_type_poly_names(fld.type_expr, names)
	}
	for tv in te.anon_variants {
		collect_type_poly_names(tv, names)
	}
}

proc_poly_names_of :: proc(params: []ast.Param, returns: []ast.Param, return_type: ^ast.Type_Expr) -> [dynamic]string {
	// Grow on first use: most procedures are not polymorphic and would pay
	// for an empty allocation otherwise.
	names: [dynamic]string
	for &param in params {
		collect_type_poly_names(param.type_expr, &names)
		if len(param.name) > 1 && param.name[0] == '$' {
			pn := param.name[1:]
			found := false
			for n in names {
				if n == pn {
					found = true
					break
				}
			}
			if !found {
				append_fast(&names, pn)
			}
		}
	}
	for &rp in returns {
		collect_type_poly_names(rp.type_expr, &names)
	}
	collect_type_poly_names(return_type, &names)
	return names
}

rewrite_expr_self_refs :: proc(e: ^ast.Expr, from_name, to_name: string) {
	if e == nil {
		return
	}
	if (e.kind == .Ident || e.kind == .Call) && len(e.name) == len(from_name) && e.name == from_name {
		e.name = to_name
	}
	rewrite_expr_self_refs(e.left, from_name, to_name)
	rewrite_expr_self_refs(e.right, from_name, to_name)
	rewrite_expr_self_refs(e.low, from_name, to_name)
	rewrite_expr_self_refs(e.high, from_name, to_name)
	for a in e.args {
		rewrite_expr_self_refs(a, from_name, to_name)
	}
}

rewrite_stmt_self_refs :: proc(stmt: ^ast.Stmt, from_name, to_name: string, shadowed: bool = false) {
	if stmt == nil || shadowed {
		return
	}
	rewrite_expr_self_refs(stmt.lhs, from_name, to_name)
	for e in stmt.lhs_list {
		rewrite_expr_self_refs(e, from_name, to_name)
	}
	rewrite_expr_self_refs(stmt.expr, from_name, to_name)
	for e in stmt.exprs {
		rewrite_expr_self_refs(e, from_name, to_name)
	}
	// #unroll arguments (parser2 lowering) hold expressions like any other
	// statement field and can name a nested constant.
	for arg in stmt.unroll_args {
		rewrite_expr_self_refs(arg.expr, from_name, to_name)
	}
	rewrite_expr_self_refs(stmt.cond, from_name, to_name)
	rewrite_stmt_self_refs(stmt.init, from_name, to_name)
	rewrite_stmt_self_refs(stmt.post, from_name, to_name)
	body_shadow := shadowed
	if stmt.kind == .For_Iter {
		for n in stmt.names {
			if len(n) == len(from_name) && n == from_name {
				body_shadow = true
			}
		}
	}
	if len(stmt.switch_var) == len(from_name) && stmt.switch_var == from_name {
		body_shadow = true
	}
	rewrite_stmts_self_refs(stmt.body, from_name, to_name, body_shadow)
	rewrite_stmts_self_refs(stmt.else_body, from_name, to_name, body_shadow)
	for c in stmt.cases {
		for v in c.values {
			rewrite_expr_self_refs(v, from_name, to_name)
		}
		rewrite_stmts_self_refs(c.body, from_name, to_name, body_shadow)
	}
}

rewrite_stmts_self_refs :: proc(stmts: []^ast.Stmt, from_name, to_name: string, shadowed: bool) {
	shadow := shadowed
	for bs in stmts {
		if bs == nil {
			continue
		}
		rewrite_stmt_self_refs(bs, from_name, to_name, shadow)
		if bs.kind == .Var_Decl {
			if len(bs.name) == len(from_name) && bs.name == from_name {
				shadow = true
			}
			for n in bs.names {
				if len(n) == len(from_name) && n == from_name {
					shadow = true
				}
			}
		}
	}
}
