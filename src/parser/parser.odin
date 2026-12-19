package parser

import "base:runtime"
import "core:fmt"
import "core:strings"
import "../source"
import "../diag"
import "../lexer"
import "../ast"

// foreign_lib_dir returns the declaring file's directory, owned through
// p.owned_bytes so it lives as long as the AST (relative library paths).
// foreign_link_name joins a block's `link_prefix` with the entity name into
// bytes owned by the AST (p.owned_bytes), like every other parser string.
@(private)
foreign_link_name :: proc(p: ^Parser, prefix, name: string) -> string {
	buf := make([]u8, len(prefix) + len(name))
	copy(buf, prefix)
	copy(buf[len(prefix):], name)
	append_fast(&p.owned_bytes, buf)
	return string(buf)
}

@(private)
foreign_lib_dir :: proc(p: ^Parser, file: ^source.File) -> string {
	i := strings.last_index_byte(file.path, '/')
	if i < 0 {
		return ""
	}
	bytes := make([]u8, i)
	copy(bytes, file.path[:i])
	append_fast(&p.owned_bytes, bytes)
	return string(bytes)
}

@(private)
// stack_tokens backs a [dynamic] token list with caller-provided storage: the
// common few-name case never touches the allocator, and growth falls back to
// the normal heap path.
stack_tokens :: #force_inline proc(buf: []lexer.Token) -> [dynamic]lexer.Token {
	res: [dynamic]lexer.Token
	(^runtime.Raw_Dynamic_Array)(&res)^ = runtime.Raw_Dynamic_Array{
		data      = raw_data(buf),
		len       = 0,
		cap       = len(buf),
		allocator = context.allocator,
	}
	return res
}

@(private)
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

// append_fast is append() without the runtime call on the common path: the
// parser appends hundreds of thousands of nodes per check, and the
// append_elem wrapper + _append_elem pair costs more than the store.
@(private)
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

Parser :: struct {
	tokens: []lexer.Token,
	at: int,
	diags: ^diag.List,
	failed: bool,
	allow_dynamic_literals: bool,
	allow_using_stmt: bool,
	owned_stmts: [dynamic]^ast.Stmt,
	owned_types: [dynamic]^ast.Type_Expr,
	expr_chunks: [dynamic][]ast.Expr,
	expr_cur: []ast.Expr,
	expr_idx: int,
	stmt_chunks: [dynamic][]ast.Stmt,
	stmt_cur: []ast.Stmt,
	stmt_idx: int,
	type_chunks: [dynamic][]ast.Type_Expr,
	type_cur: []ast.Type_Expr,
	type_idx: int,
	call_loc_chunks: [dynamic][]ast.Call_Loc,
	call_loc_cur: []ast.Call_Loc,
	call_loc_idx: int,
	owned_bytes: [dynamic][]u8,
	range_counter: int,
	iter_counter: int,
	pending_is_test: bool,
	pending_is_builtin: bool,
	pending_is_init: bool,
	pending_is_fini: bool,
	pending_is_static: bool,
	cur_is_static: bool,
	pending_is_thread_local: bool,
	cur_is_thread_local: bool,
	pending_privacy_explicit: bool,
	pending_privacy: ast.Privacy,
	file_privacy: ast.Privacy,
	cur_when_cond: ^ast.Expr,
	cur_when_neg: bool,
	cur_foreign_lib_alias: string,
	pending_optional_ok: bool,
	pending_no_bounds_check: bool,
	pending_link_name: string,
	// `@(link_prefix="...")` on a foreign block: prepended to every foreign
	// entity name in the block that has no explicit link_name.
	pending_link_prefix: string,
	cur_foreign_link_prefix: string,
	pending_deferred_kind: ast.Deferred_Proc_Kind,
	pending_deferred_name: string,
	cur_proc_name: string,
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
	stmt_reverse: bool,
	poly_scope: [dynamic]string,
	when_frames: [dynamic]When_Frame,
	const_ints: map[string]int,
	defined_names: map[string]bool,
	type_names: map[string]bool,
	value_names: map[string]bool,
	// True while parsing a top-level condition/post expression that is followed
	// by a block brace; an identifier followed by '{' is then not a struct literal.

suppress_struct_literal: bool,
	in_where_cond: bool,
	has_caller_loc: bool,
	// proc_nesting counts enclosing procedure parses: bodies are only
	// deferred at nesting 1. A nested procedure's body must stay eager
	// because the enclosing body's mangle pass renames references inside it.
	proc_nesting: int,
	// lazy defers procedure bodies (see lazy.odin); nil disables deferral.
	lazy: ^Lazy_File,
}

	@(private)
privacy_value :: proc(p: ^Parser) -> ast.Privacy {
	if p.pending_privacy_explicit {
		return p.pending_privacy
	}
	return p.file_privacy
}

// file_privacy is the privacy a `#+private...` file tag gives every
// declaration of the file: `#+private file` wins over the package variants.
@(private)
file_privacy :: proc(file: ^source.File) -> ast.Privacy {
	if file.feature_private_file {
		return .File
	}
	if file.feature_private_package {
		return .Package
	}
	return .Public
}

skip_attributes :: proc(p: ^Parser, file: ^source.File) -> bool {
	found_test := false
	for peek_kind(p) == .At {
		skip(p)
		if peek_kind(p) == .Ident {
			an := text_of(file, peek(p)^)
			switch len(an) {
			case 4:
				if an == "test" {
					found_test = true
				} else if an == "init" {
					p.pending_is_init = true
				} else if an == "fini" {
					p.pending_is_fini = true
				}
			case 6:
				if an == "static" {
					p.pending_is_static = true
				}
			case 7:
				if an == "builtin" {
					p.pending_is_builtin = true
				}
			case 12:
				if an == "thread_local" {
					p.pending_is_thread_local = true
				}
			}
			skip(p)
			continue
		}
		if peek_kind(p) != .LParen {
			break
		}
		skip(p)
		depth := 1
		for depth > 0 && peek_kind(p) != .EOF {
			tok := advance(p)
			if tok.kind == .LParen {
				depth += 1
				continue
			}
			if tok.kind == .RParen {
				depth -= 1
				continue
			}
			if tok.kind != .Ident || depth != 1 {
				continue
			}
			tkname := text_of(file, tok)
			dk: ast.Deferred_Proc_Kind = .None
			switch len(tkname) {
			case 4:
				if tkname == "test" {
					found_test = true
				} else if tkname == "init" {
					p.pending_is_init = true
				} else if tkname == "fini" {
					p.pending_is_fini = true
				}
			case 6:
				if tkname == "static" {
					p.pending_is_static = true
				}
			case 7:
				if tkname == "builtin" {
					p.pending_is_builtin = true
				} else if tkname == "private" {
					p.pending_privacy_explicit = true
					p.pending_privacy = .Package
					if peek_kind(p) == .Assign && peek_next_kind(p) == .String_Lit && text_of(file, peek_next(p)^) == "\"file\"" {
						p.pending_privacy = .File
					}
				}
			case 9:
				if tkname == "link_name" && peek_kind(p) == .Assign && peek_next_kind(p) == .String_Lit {
					raw_ln := text_of(file, peek_next(p)^)
					if len(raw_ln) >= 2 {
						p.pending_link_name = raw_ln[1:len(raw_ln)-1]
					}
				}
			case 11:
				if tkname == "deferred_in" { dk = .In }
				if tkname == "link_prefix" && peek_kind(p) == .Assign && peek_next_kind(p) == .String_Lit {
					raw_lp := text_of(file, peek_next(p)^)
					if len(raw_lp) >= 2 {
						p.pending_link_prefix = raw_lp[1:len(raw_lp)-1]
					}
				}
			case 12:
				if tkname == "thread_local" {
					p.pending_is_thread_local = true
				} else if tkname == "deferred_out" { dk = .Out }
			case 15:
				if tkname == "deferred_in_out" { dk = .In_Out }
			case 18:
				if tkname == "deferred_in_by_ptr" { dk = .In_By_Ptr }
			case 19:
				if tkname == "deferred_out_by_ptr" { dk = .Out_By_Ptr }
			case 22:
				if tkname == "deferred_in_out_by_ptr" { dk = .In_Out_By_Ptr }
			}
			if dk != .None && peek_kind(p) == .Assign {
				advance(p) // '='
				if peek_kind(p) == .Ident {
					nm_tok := advance(p)
					nm_buf := make([dynamic]u8, 0, 16)
					nm_text := text_of(file, nm_tok)
					for chi in 0 ..< len(nm_text) { append_fast(&nm_buf, nm_text[chi]) }
					for peek_kind(p) == .Dot && peek_next_kind(p) == .Ident {
						advance(p) // '.'
						part_tok := advance(p)
						append_fast(&nm_buf, '.')
						part_text := text_of(file, part_tok)
						for chi in 0 ..< len(part_text) { append_fast(&nm_buf, part_text[chi]) }
					}
					p.pending_deferred_kind = dk
					p.pending_deferred_name = string(nm_buf[:])
				}
			}
		}
	}
	return found_test
}

@(private)
peek :: #force_inline proc(p: ^Parser) -> ^lexer.Token #no_bounds_check {
	return &p.tokens[p.at]
}

@(private)
peek_kind :: #force_inline proc(p: ^Parser) -> lexer.Token_Kind #no_bounds_check {
	return p.tokens[p.at].kind
}

@(private)
peek_next_kind :: #force_inline proc(p: ^Parser) -> lexer.Token_Kind #no_bounds_check {
	if p.at + 1 < len(p.tokens) {
		return p.tokens[p.at + 1].kind
	}
	return p.tokens[len(p.tokens) - 1].kind
}

@(private)
peek_next :: #force_inline proc(p: ^Parser) -> ^lexer.Token #no_bounds_check {
	if p.at + 1 < len(p.tokens) {
		return &p.tokens[p.at + 1]
	}
	return &p.tokens[len(p.tokens) - 1]
}

@(private)
advance :: #force_inline proc(p: ^Parser) -> lexer.Token #no_bounds_check {
	tok := p.tokens[p.at]
	if p.at + 1 < len(p.tokens) {
		p.at += 1
	}
	return tok
}

@(private)
skip :: #force_inline proc(p: ^Parser) #no_bounds_check {
	if p.at + 1 < len(p.tokens) {
		p.at += 1
	}
}

@(private)
fail :: proc(p: ^Parser, tok: lexer.Token, format: string, args: ..any) {
	diag.add(p.diags, int(tok.pos), format, ..args)
	p.failed = true
}

@(private)
expect :: #force_inline proc(p: ^Parser, kind: lexer.Token_Kind) -> (lexer.Token, bool) #no_bounds_check {
	// Manual inline of peek/advance: odinc does not inline (#force_inline is
	// ignored), and expect is one of the hottest calls in the parser.
	tok := p.tokens[p.at]
	if tok.kind == kind {
		if p.at + 1 < len(p.tokens) {
			p.at += 1
		}
		return tok, true
	}
	// The message is built directly: fmt's format parsing dominates the cost
	// of failed speculative expects, which are often discarded afterwards.
	{
		want := lexer.token_kind_name(kind)
		got := lexer.token_kind_name(tok.kind)
		prefix :: "expected "
		mid :: ", got "
		msg := make([]u8, len(prefix) + len(want) + len(mid) + len(got))
		copy(msg, prefix)
		copy(msg[len(prefix):], want)
		copy(msg[len(prefix) + len(want):], mid)
		copy(msg[len(prefix) + len(want) + len(mid):], got)
		diag.add_message(p.diags, int(tok.pos), string(msg))
	}
	p.failed = true
	return tok, false
}

@(private)
expect_ok :: #force_inline proc(p: ^Parser, kind: lexer.Token_Kind) -> bool #no_bounds_check {
	if p.tokens[p.at].kind == kind {
		if p.at + 1 < len(p.tokens) {
			p.at += 1
		}
		return true
	}
	return false
}

@(private)
expect_opt :: #force_inline proc(p: ^Parser, kind: lexer.Token_Kind) -> (lexer.Token, bool) #no_bounds_check {
	if peek_kind(p) == kind {
		return advance(p), true
	}
	return {}, false
}

@(private)
loc_from_tok :: #force_inline proc(file: ^source.File, tok: lexer.Token) -> (line, col: int) #no_bounds_check {
	text := file.text
	i := int(tok.pos)
	// Skip whole words with no newline: the scalar scan averages half a
	// source line per call. The has-zero mask has no false negatives, so a
	// zero mask proves the word is newline-free; otherwise fall back to the
	// scalar scan for the last few bytes.
	for i >= 8 {
		w := (^u64)(rawptr(uintptr(raw_data(text)) + uintptr(i - 8)))^
		x := w ~ 0x0A0A0A0A0A0A0A0A
		if ((x - 0x0101010101010101) & ~x & 0x8080808080808080) != 0 {
			break
		}
		i -= 8
	}
	for i > 0 && text[i - 1] != '\n' {
		i -= 1
	}
	return int(tok.line), int(tok.pos) - i + 1
}

@(private)
text_of :: #force_inline proc(file: ^source.File, tok: lexer.Token) -> string #no_bounds_check {
	return file.text[tok.pos:tok.end]
}

@(private)
alloc_expr :: proc(p: ^Parser) -> ^ast.Expr #no_bounds_check {
	if p.expr_idx >= len(p.expr_cur) {
		chunk := make([]ast.Expr, 128)
		p.expr_cur = chunk
		p.expr_idx = 0
		append_fast(&p.expr_chunks, chunk)
	}
	idx := p.expr_idx
	p.expr_idx += 1
	p.expr_cur[idx].dyn_literal_ok = p.allow_dynamic_literals
	return &p.expr_cur[idx]
}

@(private)
alloc_stmt_node :: proc(p: ^Parser) -> ^ast.Stmt #no_bounds_check {
	if p.stmt_idx >= len(p.stmt_cur) {
		chunk := make([]ast.Stmt, 64)
		p.stmt_cur = chunk
		p.stmt_idx = 0
		append_fast(&p.stmt_chunks, chunk)
	}
	idx := p.stmt_idx
	p.stmt_idx += 1
	return &p.stmt_cur[idx]
}

@(private)
alloc_type_node :: proc(p: ^Parser) -> ^ast.Type_Expr #no_bounds_check {
	if p.type_idx >= len(p.type_cur) {
		chunk := make([]ast.Type_Expr, 128)
		p.type_cur = chunk
		p.type_idx = 0
		append_fast(&p.type_chunks, chunk)
	}
	idx := p.type_idx
	p.type_idx += 1
	return &p.type_cur[idx]
}

@(private)
alloc_call_loc :: proc(p: ^Parser) -> ^ast.Call_Loc #no_bounds_check {
	if p.call_loc_idx >= len(p.call_loc_cur) {
		chunk := make([]ast.Call_Loc, 64)
		p.call_loc_cur = chunk
		p.call_loc_idx = 0
		append_fast(&p.call_loc_chunks, chunk)
	}
	idx := p.call_loc_idx
	p.call_loc_idx += 1
	return &p.call_loc_cur[idx]
}

@(private)
new_stmt :: proc(p: ^Parser, kind: ast.Stmt_Kind, pos: int) -> ^ast.Stmt #no_bounds_check {
	s := alloc_stmt_node(p)
	s.kind = kind
	s.pos = pos
	append_fast(&p.owned_stmts, s)
	return s
}

@(private)
new_type_expr :: proc(p: ^Parser, kind: ast.Type_Expr_Kind, pos: int) -> ^ast.Type_Expr #no_bounds_check {
	te := alloc_type_node(p)
	te.kind = kind
	te.pos = pos
	append_fast(&p.owned_types, te)
	return te
}

@(private)
is_grouped_param_start :: proc(p: ^Parser) -> bool {
	at := p.at
	if at >= len(p.tokens) || p.tokens[at].kind != .Ident {
		return false
	}
	at += 1
	for at + 1 < len(p.tokens) && p.tokens[at].kind == .Comma && p.tokens[at + 1].kind == .Ident {
		at += 2
	}
	return at < len(p.tokens) && p.tokens[at].kind == .Colon
}

@(private)
parse_type_arg_list :: proc(p: ^Parser, file: ^source.File) -> ([]^ast.Type_Expr, bool) {
	if open_ok := expect_ok(p, .LParen); !open_ok {
		return nil, false
	}
	args := make([dynamic]^ast.Type_Expr, 0, 2)
	if peek_kind(p) != .RParen {
		for {
			saved_at := p.at
			saved_diags := len(p.diags.items)
			saved_failed := p.failed
			te, te_ok := parse_type_expr(p, file)
			is_arg_ok := te_ok && (peek_kind(p) == .Comma || peek_kind(p) == .RParen)
			if !is_arg_ok {
				p.at = saved_at
				if len(p.diags.items) > saved_diags {
					resize(&p.diags.items, saved_diags)
				}
				p.failed = saved_failed
				ex, ex_ok := parse_expr_nested(p, file)
				if !ex_ok {
					delete(args)
					return nil, false
				}
				arg_te := new_type_expr(p, .Expr_Arg, ex.pos)
				arg_te.const_expr = ex
				append_fast(&args, arg_te)
			} else {
				append_fast(&args, te)
			}
			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RParen {
					break
				}
				continue
			}
			break
		}
	}
	if close_ok := expect_ok(p, .RParen); !close_ok {
		delete(args)
		return nil, false
	}
	return args[:], true
}

@(private)
type_expr_mentions_poly :: proc(p: ^Parser, te: ^ast.Type_Expr) -> bool {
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

when_cond_parse_time_safe :: proc(p: ^Parser, e: ^ast.Expr) -> bool {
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
		if p.const_ints != nil {
			_, ok := p.const_ints[e.name]
			return ok
		}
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
	case .Call:
		for a in e.args {
			if !when_cond_parse_time_safe(p, a) {
				return false
			}
		}
		return true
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

@(private)
parse_matrix_dim :: proc(p: ^Parser, file: ^source.File) -> (dim_len: int, dim_name: string, dim_expr: ^ast.Expr, ok: bool) {
	if peek_kind(p) == .Dollar {
		skip(p)
		tok_mchk, tok_ok_mchk := expect(p, .Ident)
		if !tok_ok_mchk {
			return 0, "", nil, false
		}
		return 0, fmt.aprintf("$%s", text_of(file, tok_mchk)), nil, true
	}
	if peek_kind(p) == .Ident && (peek_next_kind(p) == .Comma || peek_next_kind(p) == .RBracket) {
		return 0, text_of(file, advance(p)), nil, true
	}
	if peek_kind(p) == .Int_Lit && (peek_next_kind(p) == .Comma || peek_next_kind(p) == .RBracket) {
		len_tok_m := advance(p)
		return int(len_tok_m.num.int.value), "", nil, true
	}
	expr_m, expr_ok_m := parse_expr_nested(p, file)
	if !expr_ok_m {
		return 0, "", nil, false
	}
	if expr_m.kind == .Field && expr_m.left != nil && expr_m.left.kind == .Ident {
		return 0, expr_m.name, nil, true
	}
	if expr_m.kind == .Ident {
		return 0, expr_m.name, nil, true
	}
	if lv_m, lv_ok_m := eval_parser_const_int(p, expr_m); lv_ok_m {
		return lv_m, "", nil, true
	}
	return 0, "", expr_m, true
}

@(private)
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

@(private)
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

@(private)
type_bit_width :: proc(te: ^ast.Type_Expr) -> int {
	if te == nil {
		return 8
	}
	if te.kind == .Named {
		switch te.name {
		case "u8", "i8", "byte", "bool", "b8":
			return 8
		case "u16", "i16", "b16":
			return 16
		case "u32", "i32", "f32", "rune", "b32":
			return 32
		case "u64", "i64", "f64", "uint", "uintptr", "int", "b64":
			return 64
		case "u128", "i128":
			return 128
		}
	}
	return 8
}

parse_type_expr :: proc(p: ^Parser, file: ^source.File) -> (^ast.Type_Expr, bool) {
	if peek_kind(p) == .Dot_Dot {
		skip(p)
		if peek_kind(p) == .Dot {
			skip(p)
		}
		node := new_type_expr(p, .Named, int(peek(p).pos))
		node.name = "any"
		return node, true
	}
	if peek_kind(p) == .Bang {
		tok := advance(p)
		node := new_type_expr(p, .Named, int(tok.pos))
		node.name = "never"
		return node, true
	}
	if peek_kind(p) == .Dot && peek_next_kind(p) == .Ident {
		dot_tok := advance(p)
		member_tok := advance(p)
		node := new_type_expr(p, .Named, int(dot_tok.pos))
		buf_is := make([dynamic]u8, 0, 1 + len(text_of(file, member_tok)))
		append_fast(&buf_is, '.')
		for ch_is in 0 ..< len(text_of(file, member_tok)) { append_fast(&buf_is, text_of(file, member_tok)[ch_is]) }
		node.name = string(buf_is[:])
		return node, true
	}
	if peek_kind(p) == .Dollar {
		tok := advance(p)
		name_tok, name_ok := expect(p, .Ident)
		if !name_ok {
			return nil, false
		}
		node := new_type_expr(p, .Polymorphic, int(tok.pos))
		node.name = text_of(file, name_tok)
		if peek_kind(p) == .Slash {
			skip(p)
			constraint_te, constraint_ok := parse_type_expr(p, file)
			if !constraint_ok {
				return nil, false
			}
			node.elem = constraint_te
			return node, true
		}
		return node, true
	}
	if peek_kind(p) == .Hash {
		tok := advance(p)
		simd_tok, simd_ok := expect(p, .Ident)
		if !simd_ok {
			return nil, false
		}
		if text_of(file, simd_tok) == "sparse" {
			inner_te, inner_te_ok := parse_type_expr(p, file)
			if !inner_te_ok {
				return nil, false
			}
			if inner_te.kind == .Array {
				inner_te.is_sparse = true
			} else {
				fail(p, simd_tok, "expected an enumerated array type after '#sparse'")
				return nil, false
			}
			return inner_te, true
		}
		if text_of(file, simd_tok) == "row_major" || text_of(file, simd_tok) == "column_major" {
			inner_mt, inner_mt_ok := parse_type_expr(p, file)
			if !inner_mt_ok {
				return nil, false
			}
			inner_mt.mat_row_major = text_of(file, simd_tok) == "row_major"
			return inner_mt, true
		}
		if text_of(file, simd_tok) == "soa" {
			if peek_kind(p) == .Caret {
				skip(p)
				selem_p, selem_p_ok := parse_type_expr(p, file)
				if !selem_p_ok {
					return nil, false
				}
				node_p := new_type_expr(p, .Soa, int(tok.pos))
				node_p.elem = selem_p
				node_p.soa_ptr = true
				return node_p, true
			}
			if lb_ok := expect_ok(p, .LBracket); !lb_ok {
				return nil, false
			}
			skind: u8 = 1
			sn: int = 0
			sn_name: string = ""
			sn_expr: ^ast.Expr = nil
			if peek_kind(p) == .RBracket {
				skip(p)
				skind = 2
			} else if peek_kind(p) == .Ident && text_of(file, peek(p)^) == "dynamic" {
				skip(p)
				if peek_kind(p) == .Semicolon {
					skip(p)
					skind = 4
					dv, dn, de, dok := parse_matrix_dim(p, file)
					if !dok {
						return nil, false
					}
					sn = dv
					sn_name = dn
					sn_expr = de
				} else {
					skind = 3
				}
				if rb_ok := expect_ok(p, .RBracket); !rb_ok {
					return nil, false
				}
			} else {
				dv2, dn2, de2, dok2 := parse_matrix_dim(p, file)
				if !dok2 {
					return nil, false
				}
				sn = dv2
				sn_name = dn2
				sn_expr = de2
				if rb_ok := expect_ok(p, .RBracket); !rb_ok {
					return nil, false
				}
			}
			selem, selem_ok := parse_type_expr(p, file)
			if !selem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Soa, int(tok.pos))
			node.elem = selem
			node.soa_kind = skind
			node.array_len = sn
			node.array_len_name = sn_name
			node.array_len_expr = sn_expr
			return node, true
		}
		if text_of(file, simd_tok) == "type" {
			if peek_kind(p) == .LParen {
				skip(p)
				operand, operand_ok := parse_expr_nested(p, file)
				if !operand_ok {
					return nil, false
				}
				if close_ok := expect_ok(p, .RParen); !close_ok {
					ast.destroy_expr(operand)
					return nil, false
				}
				tnode := new_type_expr(p, .Type_Of_Expr, int(tok.pos))
				tnode.name = "type_of"
				tnode.array_len_expr = operand
				return tnode, true
			}
			return parse_type_expr(p, file)
		}
		if text_of(file, simd_tok) != "simd" {
			if peek_kind(p) == .LParen {
				depth := 0
				for peek_kind(p) != .EOF {
					inner_tok := advance(p)
					if inner_tok.kind == .LParen { depth += 1 }
					if inner_tok.kind == .RParen {
						depth -= 1
						if depth == 0 { break }
					}
				}
			}
			return parse_type_expr(p, file)
		}
		if text_of(file, simd_tok) != "simd" {
			fail(p, simd_tok, "expected 'simd' after '#'")
			return nil, false
		}
		if lb_ok := expect_ok(p, .LBracket); !lb_ok {
			return nil, false
		}
		simd_len_name := ""
		simd_len := 0
		simd_len_expr: ^ast.Expr = nil
		if peek_kind(p) == .Dollar {
			skip(p)
			simd_len_tok, simd_len_ok := expect(p, .Ident)
			if !simd_len_ok {
				return nil, false
			}
			simd_len_name = fmt.aprintf("$%s", text_of(file, simd_len_tok))
		} else if peek_kind(p) == .Question && peek_next_kind(p) == .RBracket {
			// `#simd[?]T{...}`: length inferred from the literal.
			skip(p)
			simd_len_name = "?"
		} else if peek_kind(p) == .Ident && peek_next_kind(p) == .RBracket {
			simd_len_name = text_of(file, advance(p))
		} else if peek_kind(p) == .Int_Lit && peek_next_kind(p) == .RBracket {
			len_tok := advance(p)
			simd_len = int(len_tok.num.int.value)
		} else if peek_kind(p) != .RBracket {
			len_expr, len_expr_ok := parse_expr_nested(p, file)
			if !len_expr_ok {
				return nil, false
			}
			if len_expr.kind == .Ident {
				simd_len_name = len_expr.name
			} else if lv, lv_ok := eval_parser_const_int(p, len_expr); lv_ok {
				simd_len = lv
			} else {
				simd_len_expr = len_expr
			}
		} else {
			/* empty */
		}
		if rb_ok := expect_ok(p, .RBracket); !rb_ok {
			return nil, false
		}
		elem, elem_ok := parse_type_expr(p, file)
		if !elem_ok {
			return nil, false
		}
		node := new_type_expr(p, .Simd, int(tok.pos))
		node.elem = elem
		node.array_len = simd_len
		node.array_len_name = simd_len_name
		node.array_len_expr = simd_len_expr
		return node, true
	}
	if peek_kind(p) == .LParen {
		skip(p)
		inner_te, inner_ok := parse_type_expr(p, file)
		if !inner_ok {
			return nil, false
		}
		if peek_kind(p) == .Kw_When {
			skip(p)
			cond_expr, cond_ok := parse_condition(p, file)
			if !cond_ok {
				return nil, false
			}
			take_first := eval_when_cond(p, cond_expr)
			ast.destroy_expr(cond_expr)
			if else_ok := expect_ok(p, .Kw_Else); !else_ok {
				return nil, false
			}
			else_te, else_ok := parse_type_expr(p, file)
			if !else_ok {
				return nil, false
			}
			if close_ok := expect_ok(p, .RParen); !close_ok {
				return nil, false
			}
			return inner_te if take_first else else_te, true
		}
		if close_ok := expect_ok(p, .RParen); !close_ok {
			return nil, false
		}
		return inner_te, true
	}
	if peek_kind(p) == .Ident && text_of(file, peek(p)^) == "matrix" && peek_next_kind(p) == .LBracket {
		tok := advance(p)
		advance(p) // [
		rows_v, rows_name, rows_expr, rows_ok := parse_matrix_dim(p, file)
		if !rows_ok {
			return nil, false
		}
		if comma_ok := expect_ok(p, .Comma); !comma_ok {
			return nil, false
		}
		cols_v, cols_name, cols_expr, cols_ok := parse_matrix_dim(p, file)
		if !cols_ok {
			return nil, false
		}
		if rb_ok := expect_ok(p, .RBracket); !rb_ok {
			return nil, false
		}
		elem_mt, elem_mt_ok := parse_type_expr(p, file)
		if !elem_mt_ok {
			return nil, false
		}
		node := new_type_expr(p, .Matrix, int(tok.pos))
		node.elem = elem_mt
		node.array_len = rows_v
		node.array_len_name = rows_name
		node.array_len_expr = rows_expr
		node.mat_cols = cols_v
		node.mat_cols_name = cols_name
		node.mat_cols_expr = cols_expr
		return node, true
	}
	if peek_kind(p) == .Ident && text_of(file, peek(p)^) == "bit_set" && peek_next_kind(p) == .LBracket {
		tok := advance(p)
		advance(p) // [
		is_range_bs := false
		{
			depth := 0
			for j := p.at; j < len(p.tokens); j += 1 {
				k := p.tokens[j].kind
				if k == .LParen || k == .LBracket || k == .LBrace {
					depth += 1
				} else if k == .RParen || k == .RBracket || k == .RBrace {
					if depth == 0 { break }
					depth -= 1
				} else if depth == 0 {
					if k == .Dot_Dot {
						is_range_bs = true
						break
					}
					if k == .Semicolon {
						break
					}
				}
			}
		}
		if is_range_bs {
			lower_expr, lower_ok := parse_expr_nested(p, file)
			if !lower_ok {
				return nil, false
			}
			if peek_kind(p) != .Dot_Dot {
				fail(p, peek(p)^, "expected '..<' or '..=' in bit_set range")
				ast.destroy_expr(lower_expr)
				return nil, false
			}
			advance(p) // '..'
			inclusive_bs := false
			if peek_kind(p) == .Lt {
				skip(p)
			} else if peek_kind(p) == .Assign {
				skip(p)
				inclusive_bs = true
			} else {
				fail(p, peek(p)^, "expected '..<' or '..=' in bit_set range")
				ast.destroy_expr(lower_expr)
				return nil, false
			}
			upper_expr, upper_ok := parse_expr_nested(p, file)
			if !upper_ok {
				ast.destroy_expr(lower_expr)
				return nil, false
			}
			node := new_type_expr(p, .Bit_Set, int(tok.pos))
			node.bitset_lower_expr = lower_expr
			node.bitset_upper_expr = upper_expr
			node.bitset_inclusive = inclusive_bs
			if peek_kind(p) == .Semicolon {
				skip(p)
				if peek_kind(p) == .Dollar {
					skip(p)
					under_tok, under_ok := expect(p, .Ident)
					if !under_ok {
						fail(p, peek(p)^, "expected bit_set underlying type name")
						return nil, false
					}
					node.bitset_underlying = fmt.aprintf("$%s", text_of(file, under_tok))
				} else if peek_kind(p) == .Ident {
					node.bitset_underlying = text_of(file, advance(p))
				} else if peek_kind(p) == .Int_Lit {
					skip(p)
				} else {
					// Array-backed range set: `bit_set[lo..<hi; [N]u64]`.
					back_te, back_ok := parse_type_expr(p, file)
					if !back_ok {
						return nil, false
					}
					_ = back_te
				}
			}
			if close_ok := expect_ok(p, .RBracket); !close_ok {
				return nil, false
			}
			return node, true
		}
		elem, elem_ok := parse_type_expr(p, file)
		if !elem_ok {
			return nil, false
		}
		nbits := 0
		underlying_name: string = ""
		if peek_kind(p) == .Semicolon {
			skip(p)
			if peek_kind(p) == .Dollar {
				skip(p)
				under_tok2, under_ok2 := expect(p, .Ident)
				if !under_ok2 {
					fail(p, peek(p)^, "expected bit_set underlying type name")
					return nil, false
				}
				underlying_name = fmt.aprintf("$%s", text_of(file, under_tok2))
			} else if peek_kind(p) == .Ident {
				underlying_name = text_of(file, advance(p))
				for peek_kind(p) == .Dot && peek_next_kind(p) == .Ident {
					skip(p)
					underlying_name = text_of(file, advance(p))
				}
			} else if peek_kind(p) == .Int_Lit {
				len_tok := advance(p)
				nbits = int(len_tok.num.int.value)
			} else {
				// Array-backed bit set: `bit_set[Elem; [N]u64]`. The backing
				// array type determines the bit capacity.
				back_te, back_ok := parse_type_expr(p, file)
				if !back_ok {
					return nil, false
				}
				if back_te.kind == .Array && back_te.array_len > 0 {
					nbits = back_te.array_len * type_bit_width(back_te.elem)
				} else if back_te.kind == .Named {
					nbits = type_bit_width(back_te)
				}
			}
		}
		if close_ok := expect_ok(p, .RBracket); !close_ok {
			return nil, false
		}
		node := new_type_expr(p, .Bit_Set, int(tok.pos))
		node.elem = elem
		node.array_len = nbits
		node.bitset_underlying = underlying_name
		return node, true
	}
	if peek_kind(p) == .Ident && text_of(file, peek(p)^) == "map" && peek_next_kind(p) == .LBracket {
		tok := advance(p)
		advance(p) // [
		key_elem, key_ok := parse_type_expr(p, file)
		if !key_ok {
			return nil, false
		}
		if close_ok := expect_ok(p, .RBracket); !close_ok {
			return nil, false
		}
		elem, elem_ok := parse_type_expr(p, file)
		if !elem_ok {
			return nil, false
		}
		node := new_type_expr(p, .Map, int(tok.pos))
		node.key_elem = key_elem
		node.elem = elem
		return node, true
	}
	if peek_kind(p) == .Kw_Proc {
		tok := advance(p)
		is_contextless := false
		if peek_kind(p) == .String_Lit {
			conv_tok := advance(p)
			decoded, decoded_ok := decode_string_literal(p, file, conv_tok)
			if !decoded_ok {
				return nil, false
			}
			if string(decoded) == "contextless" || string(decoded) == "c" {
				is_contextless = true
			}
			delete(decoded)
		}
		if open_ok := expect_ok(p, .LParen); !open_ok {
			return nil, false
		}
		params := make([dynamic]ast.Param, 0, 4)
		is_variadic := false
		if peek_kind(p) != .RParen {
			for {
				skip_directives(p, file)
				if peek_kind(p) == .Dollar {
					dollar_names_buf: [8]lexer.Token
					dollar_names := stack_tokens(dollar_names_buf[:])
					dollar_ok := true
					for {
						advance(p) // $
						pname_tok, pname_ok := expect(p, .Ident)
						if !pname_ok {
							dollar_ok = false
							break
						}
						append_fast(&dollar_names, pname_tok)
						if peek_kind(p) == .Comma && peek_next_kind(p) == .Dollar {
							skip(p)
							continue
						}
						break
					}
					if !dollar_ok {
						delete(params)
						return nil, false
					}
					if colon_ok := expect_ok(p, .Colon); !colon_ok {
						delete(params)
						return nil, false
					}
					constraint_te, constraint_ok := parse_type_expr(p, file)
					if !constraint_ok {
						delete(params)
						return nil, false
					}
					for peek_kind(p) == .Slash {
						skip(p)
						next_te, next_ok := parse_type_expr(p, file)
						if !next_ok {
							delete(params)
							return nil, false
						}
						constraint_te = next_te
					}
					for dnt in dollar_names {
						append_fast(&params, ast.Param{name = fmt.aprintf("$%s", text_of(file, dnt)), name_pos = int(dnt.pos), type_expr = constraint_te})
					}
					if peek_kind(p) == .Comma {
						skip(p)
						if peek_kind(p) == .RParen {
							break
						}
						continue
					}
					break
				}
				if is_grouped_param_start(p) {
			names_buf: [8]lexer.Token
			names := stack_tokens(names_buf[:])
					append_fast(&names, advance(p))
					for peek_kind(p) == .Comma && peek_next_kind(p) == .Ident {
						skip(p)
						append_fast(&names, advance(p))
					}
					if colon_ok := expect_ok(p, .Colon); !colon_ok {
						delete(params)
						return nil, false
					}
					if peek_kind(p) == .Dot_Dot {
						skip(p)
						if peek_kind(p) == .Dot {
							skip(p)
							if len(names) != 1 {
								fail(p, peek(p)^, "variadic parameter must have a single name")
								delete(params)
								return nil, false
							}
							if is_variadic {
								fail(p, peek(p)^, "multiple variadic parameters are not allowed")
								delete(params)
								return nil, false
							}
							any_te2 := new_type_expr(p, .Named, int(peek(p).pos))
							any_te2.name = "any"
							is_variadic = true
							append_fast(&params, ast.Param{name = text_of(file, names[0]), name_pos = int(names[0].pos), type_expr = any_te2, variadic = true})
						} else if len(names) != 1 {
							fail(p, peek(p)^, "variadic parameter must have a single name")
							delete(params)
							return nil, false
						} else {
						if is_variadic {
							fail(p, peek(p)^, "multiple variadic parameters are not allowed")
							delete(params)
							return nil, false
						}
						variadic_elem, variadic_elem_ok := parse_type_expr(p, file)
						if !variadic_elem_ok {
							delete(params)
							return nil, false
						}
						is_variadic = true
						append_fast(&params, ast.Param{name = text_of(file, names[0]), name_pos = int(names[0].pos), type_expr = variadic_elem, variadic = true})
						}
					} else {
						type_expr, type_ok := parse_type_expr(p, file)
						if !type_ok {
							delete(params)
							return nil, false
						}
						default_expr: ^ast.Expr = nil
						if peek_kind(p) == .Assign {
							skip(p)
							dexpr, dexpr_ok := parse_expr(p, file)
							if !dexpr_ok {
								delete(params)
								return nil, false
							}
							default_expr = dexpr
						}
						for nt in names {
							append_fast(&params, ast.Param{name = text_of(file, nt), name_pos = int(nt.pos), type_expr = type_expr, default_expr = default_expr})
						}
					}
				} else {
					pos := peek(p).pos
					if peek_kind(p) == .Ident && peek_next_kind(p) == .Colon_Equals {
						pname_tok2 := advance(p)
						advance(p) // :=
						dexpr4, dexpr4_ok := parse_expr(p, file)
						if !dexpr4_ok {
							delete(params)
							return nil, false
						}
						append_fast(&params, ast.Param{name = text_of(file, pname_tok2), name_pos = int(pname_tok2.pos), default_expr = dexpr4})
					} else if peek_kind(p) == .Dot_Dot {
						skip(p)
						if is_variadic {
							fail(p, peek(p)^, "multiple variadic parameters are not allowed")
							delete(params)
							return nil, false
						}
						variadic_elem, variadic_elem_ok := parse_type_expr(p, file)
						if !variadic_elem_ok {
							delete(params)
							return nil, false
						}
						is_variadic = true
						append_fast(&params, ast.Param{name = "", name_pos = int(pos), type_expr = variadic_elem, variadic = true})
					} else {
						type_expr, type_ok := parse_type_expr(p, file)
						if !type_ok {
							delete(params)
							return nil, false
						}
						default_expr2: ^ast.Expr = nil
						if peek_kind(p) == .Assign {
							skip(p)
							dexpr2, dexpr2_ok := parse_expr(p, file)
							if !dexpr2_ok {
								delete(params)
								return nil, false
							}
							default_expr2 = dexpr2
						}
						append_fast(&params, ast.Param{name = "", name_pos = int(pos), type_expr = type_expr, default_expr = default_expr2})
					}
				}
				if peek_kind(p) == .Comma {
					skip(p)
					if peek_kind(p) == .RParen {
						break
					}
					continue
				}
				break
			}
		}
		if close_ok := expect_ok(p, .RParen); !close_ok {
			delete(params)
			return nil, false
		}
		node := new_type_expr(p, .Procedure, int(tok.pos))
		node.proc_params = params[:]
		node.proc_variadic = is_variadic
		node.proc_contextless = is_contextless
		if _, arrow_ok := expect_opt(p, .Arrow); arrow_ok {
			if peek_kind(p) == .LParen {
				returns, returns_ok := parse_return_list_params(p, file)
				if !returns_ok {
					// node.proc_params aliases the params buffer and the node is
					// tracked in owned_types, so destroy_file frees it later.
					return nil, false
				}
				node.proc_returns = returns
			} else {
				rt_expr, rt_ok := parse_type_expr(p, file)
				if !rt_ok {
					return nil, false
				}
				rets := make([dynamic]ast.Param, 0, 1)
				append_fast(&rets, ast.Param{name = "", name_pos = rt_expr.pos, type_expr = rt_expr})
				node.proc_returns = rets[:]
			}
		}
		fixup_bare_poly_params(node.proc_params, node.proc_returns, nil, p.poly_scope[:])
		skip_where_clauses(p, file)
		return node, true
	}
	if peek_kind(p) == .Caret {
		tok := advance(p)
		elem, elem_ok := parse_type_expr(p, file)
		if !elem_ok {
			return nil, false
		}
		node := new_type_expr(p, .Pointer, int(tok.pos))
		node.elem = elem
		return node, true
	}
	if peek_kind(p) == .LBracket {
		tok := advance(p)
		if peek_kind(p) == .Ident && text_of(file, peek(p)^) == "dynamic" {
			skip(p)
			cap_v: int = 0
			cap_name: string = ""
			cap_expr: ^ast.Expr = nil
			is_fixed_dyn := false
			if peek_kind(p) == .Semicolon {
				skip(p)
				is_fixed_dyn = true
				cv, cn, ce, cok := parse_matrix_dim(p, file)
				if !cok {
					return nil, false
				}
				cap_v = cv
				cap_name = cn
				cap_expr = ce
			}
			if close_ok := expect_ok(p, .RBracket); !close_ok {
				return nil, false
			}
			elem, elem_ok := parse_type_expr(p, file)
			if !elem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Dynamic, int(tok.pos))
			node.elem = elem
			node.dyn_fixed = is_fixed_dyn
			node.array_len = cap_v
			node.array_len_name = cap_name
			node.array_len_expr = cap_expr
			return node, true
		}
		if peek_kind(p) == .Caret {
			skip(p)
			if close_ok := expect_ok(p, .RBracket); !close_ok {
				return nil, false
			}
			elem, elem_ok := parse_type_expr(p, file)
			if !elem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Multi_Pointer, int(tok.pos))
			node.elem = elem
			return node, true
		}
		if peek_kind(p) == .RBracket {
			skip(p)
			elem, elem_ok := parse_type_expr(p, file)
			if !elem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Slice, int(tok.pos))
			node.elem = elem
			return node, true
		}
		if peek_kind(p) == .Ident && peek_next_kind(p) == .RBracket {
			name_tok := advance(p)
			advance(p) // ]
			elem, elem_ok := parse_type_expr(p, file)
			if !elem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Array, int(tok.pos))
			node.elem = elem
			node.array_len_name = text_of(file, name_tok)
			return node, true
		}
		if peek_kind(p) == .Dollar && peek_next_kind(p) == .Ident {
			skip(p)
			len_name_tok := advance(p)
			if close_ok := expect_ok(p, .RBracket); !close_ok {
				return nil, false
			}
			elem, elem_ok := parse_type_expr(p, file)
			if !elem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Array, int(tok.pos))
			node.elem = elem
			node.array_len_name = fmt.aprintf("$%s", text_of(file, len_name_tok))
			return node, true
		}
		if peek_kind(p) == .Kw_Enum {
			idx_te, idx_te_ok := parse_type_expr(p, file)
			if !idx_te_ok {
				return nil, false
			}
			if close_ok := expect_ok(p, .RBracket); !close_ok {
				return nil, false
			}
			elem, elem_ok := parse_type_expr(p, file)
			if !elem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Array, int(tok.pos))
			node.elem = elem
			node.array_index_type = idx_te
			return node, true
		}
		if peek_kind(p) != .RBracket && peek_kind(p) != .Question {
			len_expr, len_expr_ok := parse_expr_nested(p, file)
			if !len_expr_ok {
				return nil, false
			}
			if len_expr.kind == .Ternary && len_expr.left != nil && when_cond_parse_time_safe(p, len_expr.left) {
				if eval_when_cond(p, len_expr.left) {
					len_expr = len_expr.right
				} else {
					len_expr = len_expr.low
				}
			}
			if close_ok := expect_ok(p, .RBracket); !close_ok {
				return nil, false
			}
			elem, elem_ok := parse_type_expr(p, file)
			if !elem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Array, int(tok.pos))
			node.elem = elem
			if len_expr.kind == .Field && len_expr.left != nil && len_expr.left.kind == .Ident {
				node.array_len_name = len_expr.name
				node.pkg = len_expr.left.name
			} else if len_expr.kind == .Ident {
				node.array_len_name = len_expr.name
			} else if lv, lv_ok := eval_parser_const_int(p, len_expr); lv_ok {
				node.array_len = lv
			} else {
				node.array_len_expr = len_expr
			}
			return node, true
		}
		if peek_kind(p) == .Question {
			skip(p)
			if close_ok := expect_ok(p, .RBracket); !close_ok {
				return nil, false
			}
			elem, elem_ok := parse_type_expr(p, file)
			if !elem_ok {
				return nil, false
			}
			node := new_type_expr(p, .Array, int(tok.pos))
			node.elem = elem
			node.array_len_name = "?"
			return node, true
		}
		len_tok, len_ok := expect(p, .Int_Lit)
		if !len_ok {
			return nil, false
		}
		if len_tok.num.int.value == 0 || len_tok.num.int.value > 0x7FFFFFFF {
			fail(p, len_tok, "array length must be between 1 and 2147483647")
			return nil, false
		}
		if close_ok := expect_ok(p, .RBracket); !close_ok {
			return nil, false
		}
		elem, elem_ok := parse_type_expr(p, file)
		if !elem_ok {
			return nil, false
		}
		node := new_type_expr(p, .Array, int(tok.pos))
		node.elem = elem
		node.array_len = int(len_tok.num.int.value)
		return node, true
	}
	if peek_kind(p) == .Ident && text_of(file, peek(p)^) == "bit_field" {
		tok2 := advance(p)
		under_te, under_ok := parse_type_expr(p, file)
		if !under_ok {
			return nil, false
		}
		_ = under_te
		if lb_ok := expect_ok(p, .LBrace); !lb_ok {
			return nil, false
		}
		fields2 := make([dynamic]ast.Param, 0, 8)
		for peek_kind(p) != .RBrace && peek_kind(p) != .EOF {
			_ = skip_attributes(p, file)
			fname_tok, fname_ok := expect(p, .Ident)
			if !fname_ok {
				delete(fields2)
				return nil, false
			}
			if colon_ok := expect_ok(p, .Colon); !colon_ok {
				delete(fields2)
				return nil, false
			}
			fte, fte_ok := parse_type_expr(p, file)
			if !fte_ok {
				delete(fields2)
				return nil, false
			}
			if peek_kind(p) == .Pipe {
				skip(p)
				if width_ok := expect_ok(p, .Int_Lit); !width_ok {
					// allow identifier widths too
					if ident_ok := expect_ok(p, .Ident); !ident_ok {
						delete(fields2)
						return nil, false
					}
				}
			}
			append_fast(&fields2, ast.Param{name = text_of(file, fname_tok), name_pos = int(fname_tok.pos), type_expr = fte})
			if peek_kind(p) == .Comma {
				skip(p)
				continue
			}
			break
		}
		if rb_ok := expect_ok(p, .RBrace); !rb_ok {
			delete(fields2)
			return nil, false
		}
		node := new_type_expr(p, .Anonymous_Struct, int(tok2.pos))
		node.anon_fields = fields2[:]
		return node, true
	}
	if peek_kind(p) == .Kw_Union {
		tok := advance(p)
		un_no_nil, un_shared_nil := parse_union_directives(p, file)
		if lb_ok := expect_ok(p, .LBrace); !lb_ok {
			return nil, false
		}
		variants := make([dynamic]^ast.Type_Expr, 0, 4)
		for peek_kind(p) != .RBrace {
			if peek_kind(p) == .EOF {
				fail(p, peek(p)^, "unterminated anonymous union; expected '}'")
				delete(variants)
				return nil, false
			}
			vte, vte_ok := parse_type_expr(p, file)
			if !vte_ok {
				delete(variants)
				return nil, false
			}
			append_fast(&variants, vte)
			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RBrace { break }
				continue
			}
			break
		}
		if rb_ok := expect_ok(p, .RBrace); !rb_ok {
			delete(variants)
			return nil, false
		}
		node := new_type_expr(p, .Anonymous_Union, int(tok.pos))
		node.union_no_nil = un_no_nil
		node.union_shared_nil = un_shared_nil
		node.anon_variants = variants[:]
		return node, true
	}
	if peek_kind(p) == .Kw_Struct {
		tok := advance(p)
		raw_union, packed_anon, _ := parse_struct_directives(p, file)
		if lb_ok := expect_ok(p, .LBrace); !lb_ok {
			return nil, false
		}
		fields, _, fields_ok := parse_struct_field_list(p, file)
		if !fields_ok {
			return nil, false
		}
		node := new_type_expr(p, .Anonymous_Struct, int(tok.pos))
		node.anon_fields = fields
		node.struct_raw_union = raw_union
		node.struct_packed = packed_anon
		return node, true
	}
	if peek_kind(p) == .Kw_Enum {
		tok := advance(p)
		skip_directives(p, file)
		underlying_te: ^ast.Type_Expr = nil
		if peek_kind(p) != .LBrace {
			ute, ute_ok := parse_type_expr(p, file)
			if !ute_ok {
				return nil, false
			}
			underlying_te = ute
		}
		if lb_ok := expect_ok(p, .LBrace); !lb_ok {
			return nil, false
		}
		members, members_ok := parse_enum_member_list(p, file)
		if !members_ok {
			return nil, false
		}
		node := new_type_expr(p, .Anonymous_Enum, int(tok.pos))
		node.elem = underlying_te
		node.anon_members = members
		return node, true
	}
	tok, tok_ok := expect(p, .Ident)
	if !tok_ok {
		return nil, false
	}
	node := new_type_expr(p, .Named, int(tok.pos))
	first_name := text_of(file, tok)
	if first_name == "type_of" && peek_kind(p) == .LParen {
		skip(p)
		operand, operand_ok := parse_expr_nested(p, file)
		if !operand_ok {
			return nil, false
		}
		if close_ok := expect_ok(p, .RParen); !close_ok {
			ast.destroy_expr(operand)
			return nil, false
		}
		tof_node := new_type_expr(p, .Type_Of_Expr, int(tok.pos))
		tof_node.name = "type_of"
		tof_node.array_len_expr = operand
		return tof_node, true
	}
	if peek_kind(p) == .Dot {
		skip(p)
		member_tok, member_ok := expect(p, .Ident)
		if !member_ok {
			return nil, false
		}
		node.pkg = first_name
		node.name = text_of(file, member_tok)
		// A '(' only starts a type argument list on the same line: a newline
		// ends the type, so `x: Token` followed by a parenthesized statement
		// must not parse as `Token(...)`.
		if peek_kind(p) == .LParen && peek(p).line == member_tok.line {
			type_args, ta_ok := parse_type_arg_list(p, file)
			if !ta_ok {
				return nil, false
			}
			node.type_args = type_args
		}
		return node, true
	}
	node.name = first_name
	if peek_kind(p) == .LParen && peek(p).line == tok.line {
		type_args, ta_ok := parse_type_arg_list(p, file)
		if !ta_ok {
			return nil, false
		}
		node.type_args = type_args
	}
	if len(node.type_args) == 0 {
		for n in p.poly_scope {
			if n == first_name {
				node.kind = .Polymorphic
				break
			}
		}
	}
	return node, true
}

@(private)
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

@(private)
triple_deindent :: proc(p: ^Parser, tok: lexer.Token, body: string) -> ([]u8, bool) {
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

// decode_string_literal turns the raw token contents (including quotes) into bytes.
// The returned buffer is owned by the caller.
decode_string_literal :: proc(p: ^Parser, file: ^source.File, tok: lexer.Token) -> ([]u8, bool) #no_bounds_check {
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

@(private)
is_local_decl_start :: proc(p: ^Parser) -> bool #no_bounds_check {
	if peek_kind(p) != .Ident {
		return false
	}
	i := p.at + 1
	for i + 1 < len(p.tokens) && p.tokens[i].kind == .Comma && p.tokens[i + 1].kind == .Ident {
		i += 2
	}
	if i >= len(p.tokens) {
		return false
	}
	return p.tokens[i].kind == .Colon_Equals || p.tokens[i].kind == .Colon
}

@(private)
is_named_return_group_start :: proc(p: ^Parser) -> bool {
	if peek_kind(p) != .Ident {
		return false
	}
	i := p.at + 1
	for i + 1 < len(p.tokens) && p.tokens[i].kind == .Comma && p.tokens[i + 1].kind == .Ident {
		i += 2
	}
	return i < len(p.tokens) && p.tokens[i].kind == .Colon
}

@(private)
parse_return_list_params :: proc(p: ^Parser, file: ^source.File) -> ([]ast.Param, bool) {
	if open_ok := expect_ok(p, .LParen); !open_ok {
		return nil, false
	}
	params := make([dynamic]ast.Param, 0, 4)
	if peek_kind(p) == .RParen {
		skip(p)
		return params[:], true
	}
	for {
		if peek_kind(p) == .Dot_Dot {
			skip(p)
			if peek_kind(p) == .Dot {
				skip(p)
			}
			break
		}
		if is_named_return_group_start(p) {
			names_buf: [8]lexer.Token
			names := stack_tokens(names_buf[:])
			first := advance(p)
			append_fast(&names, first)
			for peek_kind(p) == .Comma {
				if peek_next_kind(p) == .Ident {
					skip(p)
					append_fast(&names, advance(p))
					continue
				}
				if peek_next_kind(p) == .Hash && p.at + 3 < len(p.tokens) && p.tokens[p.at+2].kind == .Ident && text_of(file, p.tokens[p.at+2]) == "any_int" && p.tokens[p.at+3].kind == .Ident {
					advance(p) // comma
					skip_directives(p, file)
					append_fast(&names, advance(p))
					continue
				}
				break
			}
			if colon_ok := expect_ok(p, .Colon); !colon_ok {
				delete(params)
				return nil, false
			}
			type_expr, type_ok := parse_type_expr(p, file)
			if !type_ok {
				delete(params)
				return nil, false
			}
			ret_default: ^ast.Expr = nil
			if peek_kind(p) == .Assign {
				skip(p)
				dexpr3, dexpr3_ok := parse_expr(p, file)
				if !dexpr3_ok {
					delete(params)
					return nil, false
				}
				ret_default = dexpr3
			}
			for nt in names {
				append_fast(&params, ast.Param{
					name = text_of(file, nt),
					name_pos = int(nt.pos),
					type_expr = type_expr,
					default_expr = ret_default,
				})
			}
		} else {
			pos := peek(p).pos
			type_expr, type_ok := parse_type_expr(p, file)
			if !type_ok {
				delete(params)
				return nil, false
			}
			append_fast(&params, ast.Param{name = "", name_pos = int(pos), type_expr = type_expr})
		}
		if peek_kind(p) == .Comma {
			skip(p)
			if peek_kind(p) == .RParen {
				break
			}
			continue
		}
		break
	}
	if close_ok := expect_ok(p, .RParen); !close_ok {
		delete(params)
		return nil, false
	}
	return params[:], true
}

@(private)
is_assignment_token :: proc(kind: lexer.Token_Kind) -> bool {
	#partial switch kind {
	case .Assign, .Plus_Equals, .Minus_Equals, .Star_Equals, .Slash_Equals, .Percent_Equals,
	     .Amp_Equals, .Pipe_Equals, .Caret_Equals, .Amp_Tilde_Equals, .Lt_Lt_Equals, .Gt_Gt_Equals, .AndAnd_Equals, .OrOr_Equals, .Percent_Percent_Equals, .Tilde_Equals:
		return true
	}
	return false
}

@(private)
assign_op_from_token :: proc(kind: lexer.Token_Kind) -> (ast.Assign_Op, bool) {
	#partial switch kind {
	case .Assign:         return .Set, true
	case .Plus_Equals:    return .Add, true
	case .Minus_Equals:   return .Sub, true
	case .Star_Equals:    return .Mul, true
	case .Slash_Equals:   return .Quo, true
	case .Percent_Equals: return .Rem, true
	case .Amp_Equals:     return .And, true
	case .Amp_Tilde_Equals: return .AndNot, true
	case .Lt_Lt_Equals: return .Shl, true
	case .Gt_Gt_Equals: return .Shr, true
	case .AndAnd_Equals: return .LAnd, true
	case .OrOr_Equals: return .LOr, true
	case .Percent_Percent_Equals: return .Mod, true
	case .Pipe_Equals:    return .Or, true
	case .Caret_Equals:   return .Xor, true
	case .Tilde_Equals:   return .Xor, true
	}
	return .Set, false
}

@(private)
is_binary_op :: proc(kind: lexer.Token_Kind) -> (op: ast.Binary_Op, prec: int, ok: bool) {
	#partial switch kind {
	case .OrOr:
		return .LOr, 1, true
	case .AndAnd:
		return .LAnd, 2, true
	case .Eq:
		return .Eq, 3, true
	case .Ne:
		return .Ne, 3, true
	case .Lt:
		return .Lt, 3, true
	case .Le:
		return .Le, 3, true
	case .Gt:
		return .Gt, 3, true
	case .Ge:
		return .Ge, 3, true
	case .Kw_In:
		return .In, 3, true
	case .Kw_Not_In:
		return .Not_In, 3, true
	case .Pipe:
		return .Or, 8, true
	case .Tilde:
		return .Xor, 8, true
	case .Amp:
		return .And, 9, true
	case .Amp_Tilde:
		return .AndNot, 9, true
	case .Plus:
		return .Add, 8, true
	case .Minus:
		return .Sub, 8, true
	case .Star:
		return .Mul, 9, true
	case .Slash:
		return .Quo, 9, true
	case .Percent:
		return .Rem, 9, true
	case .Percent_Percent:
		return .Mod, 9, true
	case .Lt_Lt:
		return .Shl, 9, true
	case .Gt_Gt:
		return .Shr, 9, true
	}
	return .Add, 0, false
}

// parse consumes a token stream and returns an AST. On failure diagnostics are
// appended and nil, false is returned (all partial allocations are freed).
When_Frame :: struct {
	saved: [22]int,
	parent_included: bool,
	branch_taken: bool,
	included: bool,
	cond: ^ast.Expr,
	cond_neg: bool,
	deferred: bool,
	keep_consts_only: bool,
	prev_cond: ^ast.Expr,
	prev_neg: bool,
	// `when cond do <decl>`: the frame covers exactly one declaration and has
	// no closing brace, so it is popped once the declaration is parsed.
	do_single: bool,
	do_start_at: int,
	// Line the `do` body must start on: the condition's first token for
	// `when cond do`, the `else` token for `else do` (mirrors parse_do_body).
	do_anchor_pos: int,
	do_msg: string,
}

@(private)
when_operand_key :: proc(p: ^Parser, e: ^ast.Expr) -> (string, bool) {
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
	case .Call:
		if e.name == "size_of" && len(e.args) == 1 {
			tname := ""
			if e.args[0].type_expr != nil && e.args[0].type_expr.kind == .Named {
				tname = e.args[0].type_expr.name
			} else if e.args[0].kind == .Ident {
				tname = e.args[0].name
			}
			switch tname {
			case "rawptr", "int", "i64", "u64", "uintptr", "f64", "typeid":
				return "8", true
			case "string", "any", "slice":
				return "16", true
			case "i32", "u32", "f32", "rune":
				return "4", true
			case "i16", "u16":
				return "2", true
			case "i8", "u8", "byte", "bool":
				return "1", true
			}
			if e.args[0].type_expr != nil && e.args[0].type_expr.kind == .Pointer {
				return "8", true
			}
		}
		return "", false
	}
	return "", false
}

// Package-qualified #config constants are not resolvable during the
// file-local parse. core:crypto's COMPACT_IMPLS defaults to false; resolve it
// explicitly so mutually exclusive `when crypto.COMPACT_IMPLS` branches do not
// both contribute conflicting declarations to the AST.
@(private)
parser_when_field_bool :: proc(e: ^ast.Expr) -> (val: bool, known: bool) {
	if e == nil || e.kind != .Field || e.left == nil || e.left.kind != .Ident {
		return false, false
	}
	if e.left.name == "crypto" && e.name == "COMPACT_IMPLS" {
		return false, true
	}
	return false, false
}

@(private)
eval_when_cond :: proc(p: ^Parser, e: ^ast.Expr) -> bool {
	if e == nil {
		return true
	}
	#partial switch e.kind {
	case .Bool_Literal:
		return e.bool_value
	case .Ident:
		switch e.name {
		case "ODIN_NO_RTTI", "ODIN_DEBUG", "__ODIN_LLVM_F16_SUPPORTED", "NO_DEFAULT_TEMP_ALLOCATOR", "ODIN_NO_CRT", "ODIN_BEDROCK", "ODIN_VALGRIND_SUPPORT", "ODIN_NO_BOUNDS_CHECK", "ODIN_NO_TYPE_ASSERT", "ODIN_DEFAULT_TO_PANIC_ALLOCATOR", "ODIN_DEFAULT_TO_NIL_ALLOCATOR", "ODIN_TEST", "__ODIN_INTERNAL_BY_REFERENCE":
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


@(private)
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

@(private)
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

parse :: proc(file: ^source.File, tokens: []lexer.Token, diags: ^diag.List) -> (result: ^ast.File, ok: bool) {
	return parse_with_defined(file, tokens, diags, nil)
}

parse_with_defined :: proc(file: ^source.File, tokens: []lexer.Token, diags: ^diag.List, defined_names: map[string]bool, nested_seed: int = 0, type_names: map[string]bool = nil, value_names: map[string]bool = nil) -> (result: ^ast.File, ok: bool) {
	p := Parser{tokens = tokens, diags = diags, nested_counter = nested_seed, allow_dynamic_literals = file.feature_dynamic_literals, allow_using_stmt = file.feature_using_stmt, file_privacy = file_privacy(file), type_names = type_names, value_names = value_names}
	// Presize the ownership lists from the token count: a file's stmt/type
	// counts track its tokens, and doubling growth recopies them all.
	reserve(&p.owned_stmts, len(tokens) / 16 + 16)
	reserve(&p.owned_types, len(tokens) / 16 + 16)
	if lazy_bodies_enabled {
		p.lazy = lazy_create()
	}
	if defined_names != nil {
		p.defined_names = defined_names
	} else {
		p.defined_names = make(map[string]bool)
	}
	// Register this file's own top-level names for #defined() evaluation.
	{
		depth_dn := 0
		if defined_names == nil {
		if p.type_names == nil { p.type_names = make(map[string]bool) }
		if p.value_names == nil { p.value_names = make(map[string]bool) }
		for ti in 0 ..< len(tokens) {
			tk := tokens[ti]
			if tk.kind == .LBrace {
				depth_dn += 1
			} else if tk.kind == .RBrace {
				depth_dn -= 1
			} else if depth_dn == 0 && tk.kind == .Ident && ti + 1 < len(tokens) && tokens[ti + 1].kind == .Colon_Colon {
			cname_dn := strings.clone(text_of(file, tk), context.allocator)
			p.defined_names[cname_dn] = true
			// Classify for cast disambiguation (see packages scan).
			ki := ti + 2
			simd_dir_dn := false
			for ki < len(tokens) && tokens[ki].kind == .Hash {
				ki += 1
				if ki < len(tokens) && tokens[ki].kind == .Ident {
					if text_of(file, tokens[ki]) == "simd" { simd_dir_dn = true }
					ki += 1
				}
				if ki < len(tokens) && tokens[ki].kind == .LParen {
					ki = scan_matching(&p, ki, .LParen, .RParen) + 1
				}
			}
			if simd_dir_dn {
				p.type_names[cname_dn] = true
			} else if ki < len(tokens) {
				fk_dn := tokens[ki].kind
				#partial switch fk_dn {
				case .Kw_Struct, .Kw_Enum, .Kw_Union, .Kw_Distinct:
					p.type_names[cname_dn] = true
				case .Kw_Proc:
					ki2 := ki + 1
					is_value_proc := false
					if ki2 < len(tokens) && tokens[ki2].kind == .LParen {
						ki3 := scan_matching(&p, ki2, .LParen, .RParen) + 1
						if ki3 < len(tokens) && tokens[ki3].kind == .LBrace {
							is_value_proc = true
						}
					}
					if is_value_proc {
						p.value_names[cname_dn] = true
					} else {
						p.type_names[cname_dn] = true
					}
				case .Int_Lit, .Float_Lit, .String_Lit, .Char_Lit, .Kw_True, .Kw_False, .Kw_Nil, .LParen, .Minus, .Bang, .Tilde:
					p.value_names[cname_dn] = true
				case .Ident:
					wn_dn := text_of(file, tokens[ki])
					if wn_dn == "bit_set" || wn_dn == "bit_field" {
						p.type_names[cname_dn] = true
					} else if wn_dn == "true" || wn_dn == "false" || wn_dn == "nil" {
						p.value_names[cname_dn] = true
					}
				}
			}
			}
		}
		}
	}
	f := new(ast.File)
	procs := make([dynamic]ast.Proc, 0, 4)
	consts := make([dynamic]ast.Const_Decl, 0, 4)
	globals := make([dynamic]ast.Global_Decl, 0, 4)
	structs := make([dynamic]ast.Struct_Decl, 0, 4)
	enums := make([dynamic]ast.Enum_Decl, 0, 4)
	distincts := make([dynamic]ast.Distinct_Decl, 0, 4)
	proc_types := make([dynamic]ast.Proc_Type_Decl, 0, 4)
	proc_groups := make([dynamic]ast.Proc_Group_Decl, 0, 4)
	unions := make([dynamic]ast.Union_Decl, 0, 4)
	bit_sets := make([dynamic]ast.Bit_Set_Decl, 0, 4)
	simd_types := make([dynamic]ast.Simd_Decl, 0, 4)
	foreign_libs := make([dynamic]ast.Foreign_Lib, 0, 4)
	imports := make([dynamic]ast.Import_Decl, 0, 4)

	cleanup_failure :: proc(f: ^ast.File, procs: ^[dynamic]ast.Proc, consts: ^[dynamic]ast.Const_Decl, globals: ^[dynamic]ast.Global_Decl, structs: ^[dynamic]ast.Struct_Decl, enums: ^[dynamic]ast.Enum_Decl, distincts: ^[dynamic]ast.Distinct_Decl, proc_types: ^[dynamic]ast.Proc_Type_Decl, unions: ^[dynamic]ast.Union_Decl, bit_sets: ^[dynamic]ast.Bit_Set_Decl, simd_types: ^[dynamic]ast.Simd_Decl, foreign_libs: ^[dynamic]ast.Foreign_Lib, imports: ^[dynamic]ast.Import_Decl, p: ^Parser) {
		f.procs = procs[:]
		f.consts = consts[:]
		f.globals = globals[:]
		f.structs = structs[:]
		f.enums = enums[:]
		f.distincts = distincts[:]
		f.proc_types = proc_types[:]
		f.unions = unions[:]
		f.bit_sets = bit_sets[:]
		f.simd_types = simd_types[:]
		f.foreign_libs = foreign_libs[:]
		f.imports = imports[:]
		f.stmts_owned = p.owned_stmts[:]
		f.types_owned = p.owned_types[:]
		f.expr_chunks = p.expr_chunks[:]
		f.stmt_chunks = p.stmt_chunks[:]
		f.type_chunks = p.type_chunks[:]
		f.call_loc_chunks = p.call_loc_chunks[:]
		f.owned_bytes = p.owned_bytes[:]
		ast.destroy_file(f)
	}

	if _, pkg_ok := expect(&p, .Kw_Package); !pkg_ok {
		cleanup_failure(f, &procs, &consts, &globals, &structs, &enums, &distincts, &proc_types, &unions, &bit_sets, &simd_types, &foreign_libs, &imports, &p)
		return nil, false
	}
	name_tok, name_ok := expect(&p, .Ident)
	if !name_ok {
		cleanup_failure(f, &procs, &consts, &globals, &structs, &enums, &distincts, &proc_types, &unions, &bit_sets, &simd_types, &foreign_libs, &imports, &p)
		return nil, false
	}
	f.package_name = text_of(file, name_tok)
	f.package_pos = int(name_tok.pos)

	for peek_kind(&p) != .EOF {
		if peek_kind(&p) == .Kw_When {
			skip(&p)
			cond_expr, cond_ok := parse_condition(&p, file)
			if !cond_ok {
				break
			}
			cond_pos := cond_expr.pos
			safe_when := when_cond_parse_time_safe(&p, cond_expr)
			cond_val := eval_when_cond(&p, cond_expr)
			if safe_when {
				ast.destroy_expr(cond_expr)
			}
			is_do := peek_do(&p, file)
			if is_do {
				skip(&p)
				if peek_kind(&p) == .Semicolon {
					fail(&p, peek(&p)^, "expected a non-empty statement after 'do'")
					break
				}
				if peek_kind(&p) == .EOF {
					fail(&p, peek(&p)^, "expected a statement after 'do'")
					break
				}
				if peek_kind(&p) == .LBrace {
					fail(&p, peek(&p)^, "you cannot use a block statement in the file scope")
					break
				}
			} else if _, lb_ok := expect(&p, .LBrace); !lb_ok {
				break
			}
			parent_included := true
			if len(p.when_frames) > 0 {
				parent_included = p.when_frames[len(p.when_frames) - 1].included
			}
			included_now := parent_included && cond_val
			frame: When_Frame
			frame.saved = [22]int{len(procs), len(consts), len(globals), len(structs), len(enums), len(distincts), len(proc_types), len(proc_groups), len(unions), len(bit_sets), len(simd_types), len(foreign_libs), len(imports), len(p.nested_procs), len(p.nested_consts), len(p.nested_structs), len(p.nested_enums), len(p.nested_unions), len(p.nested_distincts), len(p.nested_bit_sets), len(p.nested_simd_types), len(p.nested_groups)}
			frame.parent_included = parent_included
			frame.prev_cond = p.cur_when_cond
			frame.prev_neg = p.cur_when_neg
			if safe_when {
				frame.branch_taken = included_now
				frame.included = included_now
			} else {
				// Defer to sema: keep both branches, tag decls with the
				// recorded condition (consts select via when_cond there).
				frame.deferred = true
				frame.cond = cond_expr
				frame.branch_taken = true
				frame.included = parent_included
				p.cur_when_cond = cond_expr
				p.cur_when_neg = false
			}
			if is_do {
				frame.do_single = true
				frame.do_start_at = p.at
				frame.do_anchor_pos = cond_pos
				frame.do_msg = "the when statement"
			}
			append_fast(&p.when_frames, frame)
			continue
		}
		pop_do_frame := false
		if len(p.when_frames) > 0 {
			top_frame := p.when_frames[len(p.when_frames) - 1]
			pop_do_frame = top_frame.do_single && p.at > top_frame.do_start_at
			if pop_do_frame {
				body_line, _ := source.location(file, int(p.tokens[top_frame.do_start_at].pos))
				anchor_line, _ := source.location(file, top_frame.do_anchor_pos)
				if body_line != anchor_line {
					fail(&p, p.tokens[top_frame.do_start_at], "the body of a 'do' must be on the same line as %s", top_frame.do_msg)
					break
				}
			}
		}
		if (peek_kind(&p) == .RBrace || pop_do_frame) && len(p.when_frames) > 0 {
			if !pop_do_frame && peek_kind(&p) == .RBrace {
				skip(&p)
			}
			frame := p.when_frames[len(p.when_frames) - 1]
			resize(&p.when_frames, len(p.when_frames) - 1)
			if frame.keep_consts_only {
				// Deferred else-branch: discard non-const decls (first branch
				// wins as before) but keep consts from both branches.
				resize(&procs, frame.saved[0])
				resize(&globals, frame.saved[2])
				resize(&structs, frame.saved[3])
				resize(&enums, frame.saved[4])
				resize(&distincts, frame.saved[5])
				resize(&proc_types, frame.saved[6])
				resize(&proc_groups, frame.saved[7])
				resize(&unions, frame.saved[8])
				resize(&bit_sets, frame.saved[9])
				resize(&simd_types, frame.saved[10])
				resize(&foreign_libs, frame.saved[11])
				resize(&imports, frame.saved[12])
				resize(&p.nested_procs, frame.saved[13])
				resize(&p.nested_structs, frame.saved[15])
				resize(&p.nested_enums, frame.saved[16])
				resize(&p.nested_unions, frame.saved[17])
				resize(&p.nested_distincts, frame.saved[18])
				resize(&p.nested_bit_sets, frame.saved[19])
				resize(&p.nested_simd_types, frame.saved[20])
				resize(&p.nested_groups, frame.saved[21])
			} else if !frame.included {
				resize(&procs, frame.saved[0])
				resize(&consts, frame.saved[1])
				resize(&globals, frame.saved[2])
				resize(&structs, frame.saved[3])
				resize(&enums, frame.saved[4])
				resize(&distincts, frame.saved[5])
				resize(&proc_types, frame.saved[6])
				resize(&proc_groups, frame.saved[7])
				resize(&unions, frame.saved[8])
				resize(&bit_sets, frame.saved[9])
				resize(&simd_types, frame.saved[10])
				resize(&foreign_libs, frame.saved[11])
				resize(&imports, frame.saved[12])
				resize(&p.nested_procs, frame.saved[13])
				resize(&p.nested_consts, frame.saved[14])
				resize(&p.nested_structs, frame.saved[15])
				resize(&p.nested_enums, frame.saved[16])
				resize(&p.nested_unions, frame.saved[17])
				resize(&p.nested_distincts, frame.saved[18])
				resize(&p.nested_bit_sets, frame.saved[19])
				resize(&p.nested_simd_types, frame.saved[20])
				resize(&p.nested_groups, frame.saved[21])
			}
			p.cur_when_cond = frame.prev_cond
			p.cur_when_neg = frame.prev_neg
			if pop_do_frame {
				// A `do` body is one declaration and does not have a closing
				// brace. Mirror expect_semicolon before a possible `else`.
				had_semi := false
				if peek_kind(&p) == .Semicolon {
					skip(&p)
					had_semi = true
				}
				if !had_semi && peek_kind(&p) == .Kw_Else && peek(&p).line == p.tokens[p.at - 1].line {
					fail(&p, peek(&p)^, "expected ';', got 'else'")
					break
				}
			}
			if peek_kind(&p) == .Kw_Else {
				else_tok := advance(&p)
				branch_included := frame.parent_included && !frame.branch_taken
				else_cond: ^ast.Expr = nil
				else_deferred := frame.deferred
				else_neg := true
				if peek_kind(&p) == .Kw_When {
					skip(&p)
					cond_expr, cond_ok := parse_condition(&p, file)
					if !cond_ok {
						break
					}
					if frame.deferred {
						not_node: ^ast.Expr = alloc_expr(&p)
						not_node.kind = .Unary
						not_node.unary_op = .Not
						not_node.left = frame.cond
						and_node: ^ast.Expr = alloc_expr(&p)
						and_node.kind = .Binary
						and_node.binary_op = .LAnd
						and_node.left = not_node
						and_node.right = cond_expr
						else_cond = and_node
						else_neg = false
						branch_included = frame.parent_included
					} else {
						cond_val := eval_when_cond(&p, cond_expr)
						ast.destroy_expr(cond_expr)
						branch_included = branch_included && cond_val
					}
				} else if frame.deferred {
					else_cond = frame.cond
					branch_included = frame.parent_included
				}
				else_is_do := peek_do(&p, file)
				if else_is_do {
					skip(&p)
				} else if _, lb_ok := expect(&p, .LBrace); !lb_ok {
					break
				}
				new_frame: When_Frame
				new_frame.saved = [22]int{len(procs), len(consts), len(globals), len(structs), len(enums), len(distincts), len(proc_types), len(proc_groups), len(unions), len(bit_sets), len(simd_types), len(foreign_libs), len(imports), len(p.nested_procs), len(p.nested_consts), len(p.nested_structs), len(p.nested_enums), len(p.nested_unions), len(p.nested_distincts), len(p.nested_bit_sets), len(p.nested_simd_types), len(p.nested_groups)}
				new_frame.parent_included = frame.parent_included
				new_frame.branch_taken = frame.branch_taken || branch_included
				new_frame.included = branch_included
				new_frame.prev_cond = frame.prev_cond
				new_frame.prev_neg = frame.prev_neg
				if else_deferred {
					new_frame.deferred = true
					new_frame.cond = else_cond
					new_frame.cond_neg = else_neg
					new_frame.keep_consts_only = true
					new_frame.included = branch_included
					new_frame.branch_taken = true
					p.cur_when_cond = else_cond
					p.cur_when_neg = else_neg
				}
				if else_is_do {
					new_frame.do_single = true
					new_frame.do_start_at = p.at
					new_frame.do_anchor_pos = int(else_tok.pos)
					new_frame.do_msg = "'else'"
				}
				append_fast(&p.when_frames, new_frame)
			}
			continue
		}
		if peek_kind(&p) == .Semicolon {
			skip(&p)
			continue
		}

		// Package imports.
		if peek_kind(&p) == .Ident && text_of(file, peek(&p)^) == "import" {
			import_tok := advance(&p)
			alias := ""
			import_pos := import_tok.pos
			if peek_kind(&p) == .Ident {
				alias_tok := advance(&p)
				alias = text_of(file, alias_tok)
				import_pos = alias_tok.pos
			}
			path_tok, path_ok := expect(&p, .String_Lit)
			if !path_ok {
				break
			}
			decoded, decoded_ok := decode_string_literal(&p, file, path_tok)
			if !decoded_ok {
				break
			}
			append_fast(&p.owned_bytes, decoded)
			append_fast(&imports, ast.Import_Decl{
				alias = alias,
				path = string(decoded),
				pos = int(import_pos),
			})
			continue
		}

		// Foreign library import and foreign procedure blocks.
		if peek_kind(&p) == .Ident && text_of(file, peek(&p)^) == "foreign" {
			skip(&p)
			if peek_kind(&p) == .LBrace {
				skip(&p)
				saved_fla := p.cur_foreign_lib_alias
				p.cur_foreign_lib_alias = ""
				for peek_kind(&p) != .RBrace && peek_kind(&p) != .EOF {
					handled, entry_ok := parse_one_foreign_entry(&p, file, &procs, &globals)
					if !entry_ok || !handled {
						break
					}
				}
				p.cur_foreign_lib_alias = saved_fla
				if p.failed {
					break
				}
				if _, close_ok := expect(&p, .RBrace); !close_ok {
					break
				}
				continue
			}
			if peek_kind(&p) == .String_Lit {
				spec_tok0 := advance(&p)
				decoded0, decoded0_ok := decode_string_literal(&p, file, spec_tok0)
				if !decoded0_ok {
					break
				}
				append_fast(&p.owned_bytes, decoded0)
				append_fast(&foreign_libs, ast.Foreign_Lib{
					alias = "",
					spec = string(decoded0),
					dir = foreign_lib_dir(&p, file),
					pos = int(spec_tok0.pos),
				})
				continue
			}
			kind_tok, kind_ok := expect(&p, .Ident)
			if !kind_ok {
				break
			}
			if text_of(file, kind_tok) == "import" {
				// The alias is optional: `foreign import "system:foo.lib"`.
				alias_name := ""
				alias_pos := kind_tok.pos
				if peek_kind(&p) == .Ident {
					alias_tok := advance(&p)
					alias_name = text_of(file, alias_tok)
					alias_pos = alias_tok.pos
				}
				if peek_kind(&p) == .LBrace {
					skip(&p)
					for peek_kind(&p) != .RBrace && peek_kind(&p) != .EOF {
						if peek_kind(&p) == .Comma || peek_kind(&p) == .Semicolon {
							skip(&p)
							continue
						}
						spec_tok, spec_ok := expect(&p, .String_Lit)
						if !spec_ok {
							break
						}
						decoded2, decoded2_ok := decode_string_literal(&p, file, spec_tok)
						if !decoded2_ok {
							break
						}
						append_fast(&p.owned_bytes, decoded2)
						append_fast(&foreign_libs, ast.Foreign_Lib{
							alias = alias_name,
							spec = string(decoded2),
							dir = foreign_lib_dir(&p, file),
							pos = int(alias_pos),
						})
						if peek_kind(&p) == .Comma {
							skip(&p)
						}
					}
					if _, close_ok := expect(&p, .RBrace); !close_ok {
						break
					}
					continue
				}
				lib_tok, lib_ok := expect(&p, .String_Lit)
				if !lib_ok {
					break
				}
				decoded, decoded_ok := decode_string_literal(&p, file, lib_tok)
				if !decoded_ok {
					break
				}
				append_fast(&p.owned_bytes, decoded)
				append_fast(&foreign_libs, ast.Foreign_Lib{
					alias = alias_name,
					spec = string(decoded),
					dir = foreign_lib_dir(&p, file),
					pos = int(alias_pos),
				})
				continue
			}
			if _, brace_ok := expect(&p, .LBrace); !brace_ok {
				break
			}
			saved_fla := p.cur_foreign_lib_alias
			p.cur_foreign_lib_alias = text_of(file, kind_tok)
			saved_flp := p.cur_foreign_link_prefix
			p.cur_foreign_link_prefix = p.pending_link_prefix
			p.pending_link_prefix = ""
			for peek_kind(&p) != .RBrace && peek_kind(&p) != .EOF {
				handled, entry_ok := parse_one_foreign_entry(&p, file, &procs, &globals)
				if !entry_ok || !handled {
					break
				}
			}
			p.cur_foreign_link_prefix = saved_flp
			p.cur_foreign_lib_alias = saved_fla
			if p.failed {
				break
			}
			if _, close_ok := expect(&p, .RBrace); !close_ok {
				break
			}
			continue
		}

		if peek_kind(&p) == .At {
			if skip_attributes(&p, file) {
				p.pending_is_test = true
			}
			continue
		}

		if peek_kind(&p) == .Hash {
			skip_directives(&p, file)
			continue
		}

		if peek_kind(&p) != .Ident && peek_kind(&p) != .Kw_Nil && peek_kind(&p) != .Kw_True && peek_kind(&p) != .Kw_False {
			fail(&p, peek(&p)^, "expected a top-level declaration")
			break
		}

		next := peek_next(&p)
		if next.kind == .Colon_Colon {
			third := p.tokens[p.at + 2] if p.at + 2 < len(p.tokens) else p.tokens[len(p.tokens) - 1]
			if third.kind == .Kw_Proc && p.at + 3 < len(p.tokens) && p.tokens[p.at + 3].kind == .LBrace {
				pgd, pgd_ok := parse_proc_group(&p, file)
				if !pgd_ok {
					break
				}
				append_fast(&proc_groups, pgd)
			} else if third.kind == .Kw_Proc && looks_like_proc_type_decl(&p, file) {
				ptd, ptd_ok := parse_proc_type_decl(&p, file)
				if !ptd_ok {
					break
				}
				append_fast(&proc_types, ptd)
			} else if third.kind == .Kw_Proc {
				top_proc, top_proc_ok := parse_proc(&p, file, false)
				if !top_proc_ok {
					break
				}
				append_fast(&procs, top_proc)
			} else if third.kind == .Kw_Struct {
				sd, sd_ok := parse_struct_decl(&p, file)
				if !sd_ok {
					break
				}
				append_fast(&structs, sd)
			} else if third.kind == .Kw_Enum {
				ed, ed_ok := parse_enum_decl(&p, file)
				if !ed_ok {
					break
				}
				append_fast(&enums, ed)
			} else if third.kind == .Hash && directives_lead_to_proc(&p, p.at + 2) {
				if looks_like_proc_type_decl(&p, file) {
					ptd, ptd_ok := parse_proc_type_decl(&p, file)
					if !ptd_ok {
						break
					}
					append_fast(&proc_types, ptd)
				} else {
					top_proc, top_proc_ok := parse_proc(&p, file, false)
					if !top_proc_ok {
						break
					}
					append_fast(&procs, top_proc)
				}
			} else if third.kind == .Hash && p.at + 3 < len(p.tokens) && p.tokens[p.at + 3].kind == .Ident && text_of(file, p.tokens[p.at + 3]) == "simd" && !simd_const_ahead(&p, file) {
				sd2, sd2_ok := parse_simd_decl(&p, file)
				if !sd2_ok {
					break
				}
				append_fast(&simd_types, sd2)
			} else if third.kind == .Ident && text_of(file, third) == "bit_set" && !bit_set_const_ahead(&p, file) {
				bd, bd_ok := parse_bit_set_decl(&p, file)
				if !bd_ok {
					break
				}
				append_fast(&bit_sets, bd)
			} else if third.kind == .Ident && text_of(file, third) == "bit_field" {
				bfd, bfd_ok := parse_bitfield_decl(&p, file)
				if !bfd_ok {
					break
				}
				append_fast(&structs, bfd)
			} else if third.kind == .Ident && text_of(file, third) == "asm" {
				apd, apd_ok := parse_asm_decl(&p, file)
				if !apd_ok {
					break
				}
				append_fast(&procs, apd)
			} else if third.kind == .Kw_Union {
				ud, ud_ok := parse_union_decl(&p, file)
				if !ud_ok {
					break
				}
				append_fast(&unions, ud)
			} else if third.kind == .Kw_Distinct {
				dd, dd_ok := parse_distinct_decl(&p, file)
				if !dd_ok {
					break
				}
				append_fast(&distincts, dd)
			} else {
				cd, cd_ok := parse_const(&p, file)
				if !cd_ok {
					break
				}
				append_fast(&consts, cd)
			}
			continue
		}

		if next.kind == .Comma && grouped_const_ahead(&p) {
			cds_g, cds_g_ok := parse_consts_group(&p, file)
			if !cds_g_ok {
				break
			}
			for cd_g in cds_g {
				append_fast(&consts, cd_g)
			}
			delete(cds_g)
			continue
		}
		if next.kind == .Colon || next.kind == .Colon_Equals || next.kind == .Comma {
			gds, gds_ok := parse_global(&p, file)
			if !gds_ok {
				break
			}
			for gd in gds {
				append_fast(&globals, gd)
			}
			continue
		}

		if peek_do(&p, file) {
			fail(&p, peek(&p)^, "expected a statement, got 'do'")
			break
		}
		fail(&p, next^, "expected a procedure, constant, or variable declaration")
		break
	}

	if p.failed {
		cleanup_failure(f, &procs, &consts, &globals, &structs, &enums, &distincts, &proc_types, &unions, &bit_sets, &simd_types, &foreign_libs, &imports, &p)
		return nil, false
	}
	for np in p.nested_procs {
		append_fast(&procs, np)
	}
	delete(p.nested_procs)
	for ng in p.nested_groups {
		append_fast(&proc_groups, ng)
	}
	delete(p.nested_groups)
	delete(p.when_frames)
	for nc in p.nested_consts {
		append_fast(&consts, nc)
	}
	delete(p.nested_consts)
	for ns in p.nested_structs {
		append_fast(&structs, ns)
	}
	delete(p.nested_structs)
	for ne in p.nested_enums {
		append_fast(&enums, ne)
	}
	delete(p.nested_enums)
	for nu in p.nested_unions {
		append_fast(&unions, nu)
	}
	delete(p.nested_unions)
	for nd in p.nested_distincts {
		append_fast(&distincts, nd)
	}
	delete(p.nested_distincts)
	for nb in p.nested_bit_sets {
		append_fast(&bit_sets, nb)
	}
	delete(p.nested_bit_sets)
	for ns2 in p.nested_simd_types {
		append_fast(&simd_types, ns2)
	}
	delete(p.nested_simd_types)
	for ng2 in p.nested_globals {
		append_fast(&globals, ng2)
	}
	delete(p.nested_globals)
	if p.has_caller_loc {
		for &pr_fx in procs {
			for bs_fx in pr_fx.body {
				fixup_location_stmt(bs_fx, file, procs[:])
			}
			for &pm_fx in pr_fx.params {
				fixup_location_expr(pm_fx.default_expr, file, procs[:])
			}
		}
		for &cd_fx in consts {
			fixup_location_expr(cd_fx.expr, file, procs[:])
		}
		for &gd_fx in globals {
			fixup_location_expr(gd_fx.expr, file, procs[:])
		}
	}
	f.procs = procs[:]
	f.consts = consts[:]
	f.globals = globals[:]
	f.structs = structs[:]
	f.enums = enums[:]
	f.distincts = distincts[:]
	f.proc_types = proc_types[:]
	f.proc_groups = proc_groups[:]
	f.unions = unions[:]
	f.bit_sets = bit_sets[:]
	f.simd_types = simd_types[:]
	f.foreign_libs = foreign_libs[:]
	f.imports = imports[:]
	f.stmts_owned = p.owned_stmts[:]
	f.types_owned = p.owned_types[:]
	f.expr_chunks = p.expr_chunks[:]
	f.stmt_chunks = p.stmt_chunks[:]
	f.type_chunks = p.type_chunks[:]
	f.call_loc_chunks = p.call_loc_chunks[:]
	f.owned_bytes = p.owned_bytes[:]
	if p.lazy != nil {
		if len(p.lazy.bodies) > 0 {
			// The file's allocator state lives on in the lazy state: bodies
			// are parsed after this function returns.
			p.lazy.p = p
			f.lazy_state = rawptr(p.lazy)
		} else {
			lazy_discard(p.lazy)
		}
	}
	return f, true
}

@(private)
expect_field_name :: proc(p: ^Parser, file: ^source.File) -> (lexer.Token, bool) {
	if peek_kind(p) == .Ident {
		return expect(p, .Ident)
	}
	#partial switch peek_kind(p) {
	case .Kw_Proc, .Kw_Struct, .Kw_Enum, .Kw_Union, .Kw_Distinct, .Kw_If, .Kw_Else, .Kw_For, .Kw_When, .Kw_Switch, .Kw_Case, .Kw_Return, .Kw_Break, .Kw_Continue, .Kw_Using, .Kw_Defer, .Kw_In:
		return advance(p), true
	}
	return expect(p, .Ident)
}

@(private)
parse_struct_field_list :: proc(p: ^Parser, file: ^source.File) -> ([]ast.Param, int, bool) {
	fields := make([dynamic]ast.Param, 0, 4)
	for peek_kind(p) != .RBrace {
		if peek_kind(p) == .EOF {
			fail(p, peek(p)^, "unterminated struct declaration; expected '}'")
			delete(fields)
			return nil, 0, false
		}
		_ = skip_attributes(p, file)
		is_subtype_field := false
		for peek_kind(p) == .Hash && peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "subtype" {
			skip(p)
			skip(p)
			is_subtype_field = true
		}
		is_soa_split_field := false
		for peek_kind(p) == .Hash && peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "soa_split" {
			skip(p)
			skip(p)
			is_soa_split_field = true
		}
		skip_directives(p, file)
		using_field := false
		if peek_kind(p) == .Kw_Using {
			skip(p)
			using_field = true
		}
		names_buf: [8]lexer.Token
		names := stack_tokens(names_buf[:])
		first, first_ok := expect_field_name(p, file)
		if !first_ok {
			delete(fields)
			return nil, 0, false
		}
		append_fast(&names, first)
		for peek_kind(p) == .Comma && peek_next_kind(p) == .Ident {
			skip(p)
			append_fast(&names, advance(p))
		}
		if colon_ok := expect_ok(p, .Colon); !colon_ok {
			delete(fields)
			return nil, 0, false
		}
		te, te_ok := parse_type_expr(p, file)
		if !te_ok {
			delete(fields)
			return nil, 0, false
		}
		field_tag := ""
		if peek_kind(p) == .String_Lit {
			tag_tok := advance(p)
			tag_bytes, tag_ok := decode_string_literal(p, file, tag_tok)
			if !tag_ok {
				delete(fields)
				return nil, 0, false
			}
			field_tag = string(tag_bytes)
		}
		if is_soa_split_field && field_tag == "" {
			field_tag = "soa_split"
		}
		for nt in names {
			append_fast(&fields, ast.Param{name = text_of(file, nt), name_pos = int(nt.pos), tag = field_tag, type_expr = te, is_using = using_field, is_subtype = is_subtype_field})
		}
		if peek_kind(p) == .Comma {
			skip(p)
			continue
		}
		break
	}
	end_tok, end_ok := expect(p, .RBrace)
	if !end_ok {
		delete(fields)
		return nil, 0, false
	}
	return fields[:], int(end_tok.pos), true
}

@(private)
parse_struct_decl :: proc(p: ^Parser, file: ^source.File) -> (sd: ast.Struct_Decl, ok: bool) {
	sd.privacy = privacy_value(p)
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	sd.name = text_of(file, name_tok)
	sd.name_pos = int(name_tok.pos)
	sd.pos = int(name_tok.pos)

	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok {
		return sd, false
	}
	if kw_ok := expect_ok(p, .Kw_Struct); !kw_ok {
		return sd, false
	}
	if peek_kind(p) == .LParen {
		skip(p)
		poly_names := make([dynamic]string, 0, 2)
		poly_defaults_sp := make([dynamic]^ast.Expr, 0, 2)
		poly_constraints_sp := make([dynamic]string, 0, 2)
		if peek_kind(p) != .RParen {
			for {
				// `$` is optional in struct polymorphic parameters
				// (`struct(T: typeid)` is accepted like `struct($T: typeid)`).
				if peek_kind(p) == .Dollar {
					skip(p)
				}
				pname_tok, pname_ok := expect(p, .Ident)
				if !pname_ok {
					delete(poly_names)
					return sd, false
				}
				append_fast(&poly_names, text_of(file, pname_tok))
				constraint_sp := ""
				default_expr_sp: ^ast.Expr = nil
				if peek_kind(p) == .Colon {
					skip(p)
					if peek_kind(p) == .Ident && (peek_next_kind(p) == .Comma || peek_next_kind(p) == .RParen || peek_next_kind(p) == .Assign) {
						constraint_tok_sp := advance(p)
						constraint_sp = text_of(file, constraint_tok_sp)
					} else {
						// Arbitrary type constraint, e.g. `[3]string` or
						// `map[string]int`; keep the name for simple named
						// types and otherwise leave the constraint open.
						cte_sp, cte_sp_ok := parse_type_expr(p, file)
						if !cte_sp_ok {
							delete(poly_names)
							return sd, false
						}
						if cte_sp.kind == .Named {
							constraint_sp = cte_sp.name
						}
					}
				}
				append_fast(&poly_constraints_sp, constraint_sp)
				if peek_kind(p) == .Assign {
					skip(p)
					dexpr_sp, dexpr_sp_ok := parse_expr_nested(p, file)
					if !dexpr_sp_ok {
						delete(poly_names)
						return sd, false
					}
					default_expr_sp = dexpr_sp
				}
				append_fast(&poly_defaults_sp, default_expr_sp)
				if peek_kind(p) == .Comma {
					skip(p)
					if peek_kind(p) == .RParen {
						break
					}
					continue
				}
				break
			}
		}
		if close_ok := expect_ok(p, .RParen); !close_ok {
			delete(poly_names)
			return sd, false
		}
		sd.poly_names = poly_names[:]
		sd.poly_defaults = poly_defaults_sp[:]
		sd.poly_constraints = poly_constraints_sp[:]
	}
	skip_where_clauses(p, file)
	sd.is_raw_union, sd.is_packed, sd.align_expr = parse_struct_directives(p, file)
	if lb_ok := expect_ok(p, .LBrace); !lb_ok {
		return sd, false
	}

	saved_poly_sd := len(p.poly_scope)
	for pn_sd in sd.poly_names { append_fast(&p.poly_scope, pn_sd) }
	fields, end_pos, fields_ok := parse_struct_field_list(p, file)
	resize(&p.poly_scope, saved_poly_sd)
	if !fields_ok {
		return sd, false
	}
	sd.fields = fields
	sd.end_pos = end_pos
	{
		intro_sd := make([dynamic]string, 0, len(p.poly_scope) + len(sd.poly_names))
		for n in p.poly_scope { append_fast(&intro_sd, n) }
		for n in sd.poly_names { append_fast(&intro_sd, n) }
		for &fld_sd in sd.fields { fixup_bare_poly_te(fld_sd.type_expr, intro_sd[:]) }
		delete(intro_sd)
	}
	return sd, true
}

@(private)
parse_enum_member_list :: proc(p: ^Parser, file: ^source.File) -> ([]ast.Enum_Field, bool) {
	fields := make([dynamic]ast.Enum_Field, 0, 4)
	for peek_kind(p) != .RBrace {
		if peek_kind(p) == .EOF {
			fail(p, peek(p)^, "unterminated enum declaration; expected '}'")
			delete(fields)
			return nil, false
		}
		ft, ft_ok := expect_field_name(p, file)
		if !ft_ok {
			delete(fields)
			return nil, false
		}
		ef := ast.Enum_Field{name = text_of(file, ft), name_pos = int(int(ft.pos)), pos = int(int(ft.pos))}
		if peek_kind(p) == .Assign {
			skip(p)
			val, val_ok := parse_expr_nested(p, file)
			if !val_ok {
				delete(fields)
				return nil, false
			}
			ef.value = val
		}
		append_fast(&fields, ef)
		if peek_kind(p) == .Comma {
			skip(p)
			if peek_kind(p) == .RBrace { break }
			continue
		}
		break
	}
	end_tok, end_ok := expect(p, .RBrace)
	if !end_ok {
		delete(fields)
		return nil, false
	}
	return fields[:], true
}

@(private)
parse_enum_decl :: proc(p: ^Parser, file: ^source.File) -> (ed: ast.Enum_Decl, ok: bool) {
	ed.privacy = privacy_value(p)
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	ed.name = text_of(file, name_tok)
	ed.name_pos = int(name_tok.pos)
	ed.pos = int(name_tok.pos)
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return ed, false }
	if kw_ok := expect_ok(p, .Kw_Enum); !kw_ok { return ed, false }
	if peek_kind(p) != .LBrace {
		ut, ut_ok := parse_type_expr(p, file)
		if !ut_ok { return ed, false }
		ed.underlying = ut
	}
	if lb_ok := expect_ok(p, .LBrace); !lb_ok { return ed, false }
	fields, fields_ok := parse_enum_member_list(p, file)
	if !fields_ok {
		return ed, false
	}
	ed.fields = fields
	return ed, true
}

@(private)
token_at :: proc(p: ^Parser, index: int) -> lexer.Token #no_bounds_check {
	if index >= len(p.tokens) {
		return p.tokens[len(p.tokens) - 1]
	}
	return p.tokens[index]
}

@(private)
scan_matching :: proc(p: ^Parser, start: int, open_kind, close_kind: lexer.Token_Kind) -> int #no_bounds_check {
	depth := 0
	for i := start; i < len(p.tokens); i += 1 {
		k := p.tokens[i].kind
		if k == open_kind {
			depth += 1
		} else if k == close_kind {
			depth -= 1
			if depth == 0 {
				return i
			}
		} else if k == .EOF {
			return len(p.tokens) - 1
		}
	}
	return len(p.tokens) - 1
}

@(private)
scan_type_tokens :: proc(p: ^Parser, file: ^source.File, start: int) -> int #no_bounds_check {
	i := start
	if i >= len(p.tokens) {
		return i
	}
	k := p.tokens[i].kind
	if k == .Dollar {
		return i + 2
	}
	if k == .Caret {
		return scan_type_tokens(p, file, i + 1)
	}
	if k == .LBrace {
		return i
	}
	if k == .Kw_Struct || k == .Kw_Enum || k == .Kw_Union || k == .Kw_Distinct {
		i += 1
		if i < len(p.tokens) && p.tokens[i].kind == .LBracket {
			i = scan_matching(p, i, .LBracket, .RBracket) + 1
		}
		if i < len(p.tokens) && p.tokens[i].kind == .LBrace {
			i = scan_matching(p, i, .LBrace, .RBrace) + 1
		} else if i < len(p.tokens) && p.tokens[i].kind != .RParen && p.tokens[i].kind != .RBrace && p.tokens[i].kind != .Comma {
			i = scan_type_tokens(p, file, i)
			if i < len(p.tokens) && p.tokens[i].kind == .LBrace {
				i = scan_matching(p, i, .LBrace, .RBrace) + 1
			}
		}
		return i
	}
	if k == .LBracket {
		j := scan_matching(p, i, .LBracket, .RBracket) + 1
		return scan_type_tokens(p, file, j)
	}
	if k == .Hash {
		i += 1
		is_type_dir := false
		is_type_prefix := false
		if i < len(p.tokens) && p.tokens[i].kind == .Ident {
			dir_name_hash := text_of(file, p.tokens[i])
			is_type_dir = dir_name_hash == "type"
			// Only genuine type directives prefix a type; others
			// (#force_inline, #hash, #file, ...) do not, so the scan
			// stops after the directive name.
			is_type_prefix = dir_name_hash == "simd" || dir_name_hash == "soa" || dir_name_hash == "sparse" || dir_name_hash == "row_major" || dir_name_hash == "column_major"
			i += 1
			if !is_type_dir && !is_type_prefix {
				return i
			}
		}
		if i < len(p.tokens) && p.tokens[i].kind == .LParen {
			i = scan_matching(p, i, .LParen, .RParen) + 1
		}
		if is_type_dir {
			return i
		}
		return scan_type_tokens(p, file, i)
	}
	if k == .Kw_Proc {
		i += 1
		if i < len(p.tokens) && p.tokens[i].kind == .LParen {
			i = scan_matching(p, i, .LParen, .RParen) + 1
		}
		if i < len(p.tokens) && p.tokens[i].kind == .Arrow {
			i += 1
			if i < len(p.tokens) && p.tokens[i].kind == .LParen {
				i = scan_matching(p, i, .LParen, .RParen) + 1
			} else {
				i = scan_type_tokens(p, file, i)
			}
		}
		return i
	}
	if k == .Ident {
		name_scan := text_of(file, p.tokens[i])
		if name_scan == "type_of" && i + 1 < len(p.tokens) && p.tokens[i + 1].kind == .LParen {
			return scan_matching(p, i + 1, .LParen, .RParen) + 1
		}
		if (name_scan == "map" || name_scan == "bit_set" || name_scan == "matrix") && i + 1 < len(p.tokens) && p.tokens[i + 1].kind == .LBracket {
			j_scan := scan_matching(p, i + 1, .LBracket, .RBracket) + 1
			return scan_type_tokens(p, file, j_scan)
		}
		i += 1
		had_dot := false
		if i + 1 < len(p.tokens) && p.tokens[i].kind == .Dot && p.tokens[i + 1].kind == .Ident {
			i += 2
			had_dot = true
		}
		if i < len(p.tokens) && p.tokens[i].kind == .LParen {
			if had_dot {
				i = scan_matching(p, i, .LParen, .RParen) + 1
				return i
			}
			first_byte := p.tokens[i - 1].pos
			_ = first_byte
			name_text := text_of(file, p.tokens[i - 1])
			if len(name_text) > 0 && name_text[0] >= 'A' && name_text[0] <= 'Z' {
				i = scan_matching(p, i, .LParen, .RParen) + 1
			}
		}
		return i
	}
	return i + 1
}

@(private)
directives_lead_to_proc :: proc(p: ^Parser, start: int) -> bool {
	i := start
	for i < len(p.tokens) && p.tokens[i].kind == .Hash {
		i += 1
		if i < len(p.tokens) && p.tokens[i].kind == .Ident {
			i += 1
		}
		if i < len(p.tokens) && p.tokens[i].kind == .LParen {
			i = scan_matching(p, i, .LParen, .RParen) + 1
		}
	}
	return i < len(p.tokens) && p.tokens[i].kind == .Kw_Proc
}

@(private)
looks_like_proc_type_decl :: proc(p: ^Parser, file: ^source.File) -> bool #no_bounds_check {
	// At Ident; expect Ident :: proc ( ... ) [-> ...] followed by neither { nor ---.
	i := p.at + 2
	for i < len(p.tokens) && p.tokens[i].kind == .Hash {
		i += 1
		if i < len(p.tokens) && p.tokens[i].kind == .Ident {
			i += 1
		}
		if i < len(p.tokens) && p.tokens[i].kind == .LParen {
			i = scan_matching(p, i, .LParen, .RParen) + 1
		}
	}
	if i >= len(p.tokens) || p.tokens[i].kind != .Kw_Proc {
		return false
	}
	i += 1
	if i < len(p.tokens) && p.tokens[i].kind == .String_Lit {
		i += 1
	}
	if i >= len(p.tokens) || p.tokens[i].kind != .LParen {
		return false
	}
	i = scan_matching(p, i, .LParen, .RParen) + 1
	if i < len(p.tokens) && p.tokens[i].kind == .Arrow {
		i += 1
		if i < len(p.tokens) && p.tokens[i].kind == .LParen {
			i = scan_matching(p, i, .LParen, .RParen) + 1
		} else {
			i = scan_type_tokens(p, file, i)
		}
	}
	if i >= len(p.tokens) {
		return true
	}
	for i < len(p.tokens) && p.tokens[i].kind == .Hash {
		i += 1
		if i < len(p.tokens) && p.tokens[i].kind == .Ident {
			i += 1
		}
		if i < len(p.tokens) && p.tokens[i].kind == .LParen {
			i = scan_matching(p, i, .LParen, .RParen) + 1
		}
	}
	for i < len(p.tokens) && p.tokens[i].kind == .Ident && text_of(file, p.tokens[i]) == "where" {
		i += 1
		depth := 0
		for i < len(p.tokens) {
			kk := p.tokens[i].kind
			if kk == .LParen || kk == .LBracket { depth += 1 }
			if kk == .RParen || kk == .RBracket { depth -= 1 }
			if depth == 0 {
				if kk == .LBrace || kk == .Minus {
					break
				}
				if kk == .Hash {
					is_type_hash := false
					if i + 1 < len(p.tokens) && p.tokens[i + 1].kind == .Ident {
						tname := text_of(file, p.tokens[i + 1])
						if tname == "simd" || tname == "type" || tname == "procedure" {
							is_type_hash = true
						}
					}
					if !is_type_hash {
						break
					}
				}
			}
			i += 1
		}
		for i < len(p.tokens) && p.tokens[i].kind == .Hash {
			i += 1
			if i < len(p.tokens) && p.tokens[i].kind == .Ident {
				i += 1
			}
			if i < len(p.tokens) && p.tokens[i].kind == .LParen {
				i = scan_matching(p, i, .LParen, .RParen) + 1
			}
		}
	}
	if i >= len(p.tokens) {
		return true
	}
	k := p.tokens[i].kind
	if k == .LBrace {
		return false
	}
	if k == .Minus && i + 2 < len(p.tokens) && p.tokens[i + 1].kind == .Minus && p.tokens[i + 2].kind == .Minus {
		return false
	}
	return true
}

@(private)
parse_asm_decl :: proc(p: ^Parser, file: ^source.File) -> (pd: ast.Proc, ok: bool) {
	name_tok := advance(p)
	pd.name = text_of(file, name_tok)
	pd.name_pos = int(name_tok.pos)
	pd.pos = int(name_tok.pos)
	pd.is_asm = true
	pd.contextless = true
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return pd, false }
	asm_tok, asm_ok := expect(p, .Ident)
	if !asm_ok || text_of(file, asm_tok) != "asm" {
		fail(p, asm_tok, "expected 'asm'")
		return pd, false
	}
	if open_ok := expect_ok(p, .LParen); !open_ok { return pd, false }
	params := make([dynamic]ast.Param, 0, 4)
	if peek_kind(p) != .RParen {
		for {
			skip_directives(p, file)
			if peek_kind(p) == .RParen { break }
			names_buf: [8]lexer.Token
			names := stack_tokens(names_buf[:])
			if peek_kind(p) == .Dollar {
				skip(p) // polymorphic asm parameter: `asm($K: i64)`
			}
			ntok, ntok_ok := expect(p, .Ident)
			if !ntok_ok { delete(params); return pd, false }
			append_fast(&names, ntok)
			for peek_kind(p) == .Comma && peek_next_kind(p) == .Ident && p.at + 3 < len(p.tokens) && (p.tokens[p.at + 3].kind == .Comma || p.tokens[p.at + 3].kind == .Colon || p.tokens[p.at + 3].kind == .RParen) {
				skip(p)
				append_fast(&names, advance(p))
			}
			te: ^ast.Type_Expr = nil
			if peek_kind(p) == .Colon {
				skip(p)
				te2, te2_ok := parse_type_expr(p, file)
				if !te2_ok { delete(params); return pd, false }
				te = te2
			} else {
				int_te := new_type_expr(p, .Named, int(ntok.pos))
				int_te.name = "uintptr"
				te = int_te
			}
			for nt in names {
				append_fast(&params, ast.Param{name = text_of(file, nt), name_pos = int(nt.pos), type_expr = te})
			}
			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RParen { break }
				continue
			}
			break
		}
	}
	if close_ok := expect_ok(p, .RParen); !close_ok { delete(params); return pd, false }
	pd.params = params[:]
	if _, arrow_ok := expect_opt(p, .Arrow); arrow_ok {
		if peek_kind(p) == .LParen {
			rets, rets_ok := parse_return_list_params(p, file)
			if !rets_ok { return pd, false }
			pd.returns = rets
		} else if peek_kind(p) == .Bang {
			// `-> !` marks a diverging asm procedure: no result value.
			skip(p)
		} else {
			rt, rt_ok := parse_type_expr(p, file)
			if !rt_ok { return pd, false }
			pd.return_type = rt
		}
	}
	skip_where_clauses(p, file)
	skip_directives(p, file)
	ins := make([dynamic]ast.Asm_Map, 0, 4)
	outs := make([dynamic]ast.Asm_Map, 0, 4)
	clobbers := make([dynamic]string, 0, 4)
	if peek_kind(p) == .LBracket {
		skip(p)
		for peek_kind(p) != .RBracket && peek_kind(p) != .EOF {
			if peek_kind(p) == .Semicolon || peek_kind(p) == .Comma {
				skip(p)
				continue
			}
			if peek_kind(p) == .Hash {
				skip(p)
				directive := ""
				if peek_kind(p) == .Ident { directive = text_of(file, advance(p)) }
				if peek_kind(p) == .Percent {
					// Register-named directive: `#clobber %rax`, `#preserve %rbx`.
					skip(p)
					if peek_kind(p) == .Ident {
						reg_name := text_of(file, advance(p))
						if directive == "clobber" {
							append_fast(&clobbers, fmt.aprintf("%%%s", reg_name))
						}
					}
				} else if directive == "clobber" && peek_kind(p) == .Ident {
					// Non-register clobber names: `#clobber memory`, `#clobber flags`.
					append_fast(&clobbers, text_of(file, advance(p)))
				}
				if peek_kind(p) == .LParen {
					depth := 0
					for peek_kind(p) != .EOF {
						itok := advance(p)
						if itok.kind == .LParen { depth += 1 }
						if itok.kind == .RParen {
							depth -= 1
							if depth == 0 { break }
						}
					}
				}
				continue
			}
			src_tok, src_ok := expect(p, .Ident)
			if !src_ok { delete(ins); delete(outs); delete(clobbers); return pd, false }
			src_name := text_of(file, src_tok)
			dst_name := ""
			if peek_kind(p) == .Arrow {
				skip(p)
				dst_tok, dst_ok := expect(p, .Ident)
				if !dst_ok { delete(ins); delete(outs); delete(clobbers); return pd, false }
				dst_name = text_of(file, dst_tok)
			}
			is_scratch := false
			if peek_kind(p) == .Colon {
				// Scratch declaration or register view: `[s: u64]`, `[sd: u32 = s]`.
				skip(p)
				if _, te_ok := parse_type_expr(p, file); !te_ok {
					delete(ins); delete(outs); delete(clobbers); return pd, false
				}
				is_scratch = true
			}
			reg_text := ""
			if peek_kind(p) == .Assign {
				skip(p)
				if peek_kind(p) == .Percent {
					skip(p)
					reg_tok, reg_ok := expect(p, .Ident)
					if !reg_ok { delete(ins); delete(outs); delete(clobbers); return pd, false }
					reg_text = fmt.aprintf("%%%s", text_of(file, reg_tok))
				} else if peek_kind(p) == .Ident {
					// Register view (`sd: u32 = s`): alias the named operand.
					reg_text = text_of(file, advance(p))
				} else {
					delete(ins); delete(outs); delete(clobbers); return pd, false
				}
			}
			if is_scratch {
				append_fast(&ins, ast.Asm_Map{name = src_name, reg = reg_text, is_scratch = true})
			} else if dst_name != "" {
				append_fast(&ins, ast.Asm_Map{name = src_name, reg = reg_text, pair = dst_name})
				append_fast(&outs, ast.Asm_Map{name = dst_name, reg = reg_text, pair = src_name})
			} else if reg_text != "" {
				is_result := false
				for r in pd.returns {
					if r.name == src_name { is_result = true }
				}
				if is_result {
					append_fast(&outs, ast.Asm_Map{name = src_name, reg = reg_text})
				} else {
					append_fast(&ins, ast.Asm_Map{name = src_name, reg = reg_text})
				}
			}
			if peek_kind(p) == .Comma {
				skip(p)
				continue
			}
			if peek_kind(p) != .RBracket {
				break
			}
		}
		if rb_ok := expect_ok(p, .RBracket); !rb_ok { delete(ins); delete(outs); delete(clobbers); return pd, false }
	}
	pd.asm_ins = ins[:]
	pd.asm_outs = outs[:]
	pd.asm_clobbers = clobbers[:]
	if lb_ok := expect_ok(p, .LBrace); !lb_ok { return pd, false }
	body_start := peek(p).pos
	depth := 1
	for peek_kind(p) != .EOF {
		if peek_kind(p) == .LBrace { depth += 1 }
		if peek_kind(p) == .RBrace {
			depth -= 1
			if depth == 0 { break }
		}
		skip(p)
	}
	body_end := p.tokens[p.at - 1].end if p.at > 0 else body_start
	if peek_kind(p) == .RBrace {
		body_end = peek(p).pos
		skip(p)
	}
	pd.asm_body = string(file.text[body_start:body_end])
	pd.end_pos = int(body_end)
	return pd, true
}

@(private)
parse_proc_group :: proc(p: ^Parser, file: ^source.File) -> (gd: ast.Proc_Group_Decl, ok: bool) {
	gd.privacy = privacy_value(p)
	gd.is_builtin_wrapper = p.pending_is_builtin
	p.pending_is_builtin = false
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	gd.name = text_of(file, name_tok)
	gd.name_pos = int(name_tok.pos)
	gd.pos = int(name_tok.pos)
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return gd, false }
	skip_directives(p, file)
	if proc_ok := expect_ok(p, .Kw_Proc); !proc_ok { return gd, false }
	if lb_ok := expect_ok(p, .LBrace); !lb_ok { return gd, false }
	members := make([dynamic]string, 0, 4)
	for peek_kind(p) != .RBrace && peek_kind(p) != .EOF {
		member_tok, member_ok := expect(p, .Ident)
		if !member_ok {
			delete(members)
			return gd, false
		}
		member_name_pg := text_of(file, member_tok)
		if peek_kind(p) == .Dot && peek_next_kind(p) == .Ident {
			skip(p)
			member_tok2 := advance(p)
			member_name_pg = fmt.aprintf("%s.%s", member_name_pg, text_of(file, member_tok2))
		}
		append_fast(&members, member_name_pg)
		if peek_kind(p) == .Ident && text_of(file, peek(p)^) == "where" {
			skip(p)
			depth := 0
			for peek_kind(p) != .EOF {
				kk := peek_kind(p)
				if kk == .LParen || kk == .LBracket { depth += 1 }
				if kk == .RParen || kk == .RBracket { depth -= 1 }
				if depth == 0 && (kk == .Comma || kk == .RBrace) {
					break
				}
				skip(p)
			}
		}
		if peek_kind(p) == .Comma {
			skip(p)
			continue
		}
		break
	}
	if rb_ok := expect_ok(p, .RBrace); !rb_ok {
		delete(members)
		return gd, false
	}
	gd.members = members[:]
	return gd, true
}

@(private)
parse_proc_type_decl :: proc(p: ^Parser, file: ^source.File) -> (ptd: ast.Proc_Type_Decl, ok: bool) {
	ptd.privacy = privacy_value(p)
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	ptd.name = text_of(file, name_tok)
	ptd.name_pos = int(name_tok.pos)
	ptd.pos = int(name_tok.pos)
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return ptd, false }
	te, te_ok := parse_type_expr(p, file)
	if !te_ok { return ptd, false }
	ptd.type_expr = te
	return ptd, true
}

@(private)
parse_union_decl :: proc(p: ^Parser, file: ^source.File) -> (ud: ast.Union_Decl, ok: bool) {
	ud.privacy = privacy_value(p)
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	ud.name = text_of(file, name_tok)
	ud.name_pos = int(name_tok.pos)
	ud.pos = int(name_tok.pos)
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return ud, false }
	if kw_ok := expect_ok(p, .Kw_Union); !kw_ok { return ud, false }
	if peek_kind(p) == .LParen {
		skip(p)
		poly_names := make([dynamic]string, 0, 2)
		if peek_kind(p) != .RParen {
			for {
				if peek_kind(p) != .Dollar {
					fail(p, peek(p)^, "expected '$' polymorphic parameter in union declaration")
					delete(poly_names)
					return ud, false
				}
				skip(p)
				pname_tok, pname_ok := expect(p, .Ident)
				if !pname_ok {
					delete(poly_names)
					return ud, false
				}
				append_fast(&poly_names, text_of(file, pname_tok))
				if peek_kind(p) == .Colon {
					skip(p)
					if constraint_ok := expect_ok(p, .Ident); !constraint_ok {
						delete(poly_names)
						return ud, false
					}
				}
				if peek_kind(p) == .Comma {
					skip(p)
					if peek_kind(p) == .RParen {
						break
					}
					continue
				}
				break
			}
		}
		if close_ok := expect_ok(p, .RParen); !close_ok {
			delete(poly_names)
			return ud, false
		}
		ud.poly_names = poly_names[:]
	}
	ud.no_nil, ud.shared_nil = parse_union_directives(p, file)
	if lb_ok := expect_ok(p, .LBrace); !lb_ok { return ud, false }
	saved_poly_ud := len(p.poly_scope)
	for pn_ud in ud.poly_names { append_fast(&p.poly_scope, pn_ud) }
	variants := make([dynamic]^ast.Type_Expr, 0, 4)
	for peek_kind(p) != .RBrace {
		if peek_kind(p) == .EOF {
			fail(p, peek(p)^, "unterminated union declaration; expected '}'")
			delete(variants)
			return ud, false
		}
		te: ^ast.Type_Expr
		if peek_kind(p) == .Kw_Nil {
			nil_tok := advance(p)
			te = new_type_expr(p, .Named, int(nil_tok.pos))
			te.name = "nil"
		} else {
			te_ok2 := false
			te, te_ok2 = parse_type_expr(p, file)
			if !te_ok2 {
				delete(variants)
				return ud, false
			}
		}
		append_fast(&variants, te)
		if peek_kind(p) == .Comma {
			skip(p)
			if peek_kind(p) == .RBrace { break }
			continue
		}
		break
	}
	resize(&p.poly_scope, saved_poly_ud)
	end_tok, end_ok := expect(p, .RBrace)
	if !end_ok {
		delete(variants)
		return ud, false
	}
	ud.variants = variants[:]
	ud.end_pos = int(end_tok.pos)
	{
		intro_ud := make([dynamic]string, 0, len(p.poly_scope) + len(ud.poly_names))
		for n in p.poly_scope { append_fast(&intro_ud, n) }
		for n in ud.poly_names { append_fast(&intro_ud, n) }
		for tv_ud in ud.variants { fixup_bare_poly_te(tv_ud, intro_ud[:]) }
		delete(intro_ud)
	}
	return ud, true
}

@(private)
parse_simd_decl :: proc(p: ^Parser, file: ^source.File) -> (sd: ast.Simd_Decl, ok: bool) {
	sd.privacy = privacy_value(p)
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	sd.name = text_of(file, name_tok)
	sd.name_pos = int(name_tok.pos)
	sd.pos = int(name_tok.pos)
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return sd, false }
	te, te_ok := parse_type_expr(p, file)
	if !te_ok { return sd, false }
	sd.type_expr = te
	if peek_kind(p) == .Kw_When && p.at > 0 && peek(p).line == p.tokens[p.at - 1].line {
		skip(p)
		cond_expr, cond_ok := parse_condition(p, file)
		if !cond_ok { return sd, false }
		if else_ok := expect_ok(p, .Kw_Else); !else_ok { return sd, false }
		else_te, else_ok := parse_type_expr(p, file)
		if !else_ok { return sd, false }
		if when_cond_parse_time_safe(p, cond_expr) {
			take_first := eval_when_cond(p, cond_expr)
			ast.destroy_expr(cond_expr)
			if !take_first {
				sd.type_expr = else_te
			}
		} else {
			// Defer branch selection to semantic registration.
			sd.when_cond = cond_expr
			sd.when_else = else_te
		}
	}
	return sd, true
}


@(private)
bit_set_const_ahead :: proc(p: ^Parser, file: ^source.File) -> bool {
	_ = file
	if p.at + 3 >= len(p.tokens) || p.tokens[p.at + 3].kind != .LBracket {
		return false
	}
	close_idx := scan_matching(p, p.at + 3, .LBracket, .RBracket)
	if close_idx + 1 >= len(p.tokens) {
		return false
	}
	return p.tokens[close_idx + 1].kind == .LBrace
}

@(private)
simd_const_ahead :: proc(p: ^Parser, file: ^source.File) -> bool {
	_ = file
	if p.at + 4 >= len(p.tokens) || p.tokens[p.at + 4].kind != .LBracket {
		return false
	}
	close_idx := scan_matching(p, p.at + 4, .LBracket, .RBracket)
	if close_idx + 1 >= len(p.tokens) {
		return false
	}
	line := p.tokens[close_idx].line
	idx := close_idx + 1
	for idx < len(p.tokens) && p.tokens[idx].kind != .EOF {
		if p.tokens[idx].line != line {
			return false
		}
		if p.tokens[idx].kind == .LBrace {
			return true
		}
		idx += 1
	}
	return false
}

@(private)
parse_one_foreign_entry :: proc(p: ^Parser, file: ^source.File, procs: ^[dynamic]ast.Proc, globals: ^[dynamic]ast.Global_Decl) -> (handled: bool, ok: bool) {
	_ = skip_attributes(p, file)
	skip_directives(p, file)
	if peek_kind(p) == .RBrace || peek_kind(p) == .EOF {
		return false, true
	}
	if peek_kind(p) == .Kw_When {
		taken := false
		for {
			skip(p) // 'when'
			cond_expr, cond_ok := parse_condition(p, file)
			if !cond_ok {
				return true, false
			}
			take := eval_when_cond(p, cond_expr)
			ast.destroy_expr(cond_expr)
			if lb_ok := expect_ok(p, .LBrace); !lb_ok {
				return true, false
			}
			active := take && !taken
			if take {
				taken = true
			}
			for {
				if active {
					h2, ok2 := parse_one_foreign_entry(p, file, procs, globals)
					if !ok2 {
						return true, false
					}
					if !h2 {
						break
					}
				} else {
					if !skip_foreign_block_body(p) {
						return true, false
					}
					break
				}
			}
			if rb_ok := expect_ok(p, .RBrace); !rb_ok {
				return true, false
			}
			if peek_kind(p) != .Kw_Else {
				break
			}
			skip(p) // 'else'
			if peek_kind(p) == .Kw_When {
				continue
			}
			if lb2_ok := expect_ok(p, .LBrace); !lb2_ok {
				return true, false
			}
			active2 := !taken
			for {
				if active2 {
					h3, ok3 := parse_one_foreign_entry(p, file, procs, globals)
					if !ok3 {
						return true, false
					}
					if !h3 {
						break
					}
				} else {
					if !skip_foreign_block_body(p) {
						return true, false
					}
					break
				}
			}
			if rb2_ok := expect_ok(p, .RBrace); !rb2_ok {
				return true, false
			}
			break
		}
		return true, true
	}
	if peek_kind(p) != .Ident {
		fail(p, peek(p)^, "expected a foreign procedure declaration")
		return true, false
	}
	if is_foreign_var_ahead(p, file) {
		fgd: ast.Global_Decl
		if !parse_foreign_var(p, file, &fgd) {
			return true, false
		}
		append(globals, fgd)
		return true, true
	}
	fpd, fpd_ok := parse_proc(p, file, true)
	if !fpd_ok {
		return true, false
	}
	append(procs, fpd)
	return true, true
}

@(private)
skip_foreign_block_body :: proc(p: ^Parser) -> bool {
	depth := 1
	for peek_kind(p) != .EOF {
		if peek_kind(p) == .LBrace {
			depth += 1
		} else if peek_kind(p) == .RBrace {
			depth -= 1
			if depth == 0 {
				return true
			}
		}
		skip(p)
	}
	return false
}

@(private)
parse_foreign_var :: proc(p: ^Parser, file: ^source.File, gd: ^ast.Global_Decl) -> bool {
	name_tok := advance(p)
	gd.name = text_of(file, name_tok)
	gd.is_foreign = true
	gd.foreign_link_name = p.pending_link_name if p.pending_link_name != "" else gd.name
	prefix_fv := p.pending_link_prefix if p.pending_link_prefix != "" else p.cur_foreign_link_prefix
	if p.pending_link_name == "" && prefix_fv != "" {
		gd.foreign_link_name = foreign_link_name(p, prefix_fv, gd.name)
	}
	p.pending_link_prefix = ""
	gd.foreign_lib_alias = p.cur_foreign_lib_alias
	p.pending_link_name = ""
	gd.name_pos = int(name_tok.pos)
	gd.pos = int(name_tok.pos)
	if colon_ok := expect_ok(p, .Colon); !colon_ok {
		return false
	}
	te, te_ok := parse_type_expr(p, file)
	if !te_ok {
		return false
	}
	gd.type_expr = te
	if peek_kind(p) == .Comma {
		skip(p)
	}
	return true
}

@(private)
is_foreign_var_ahead :: proc(p: ^Parser, file: ^source.File) -> bool {
	_ = file
	return peek_kind(p) == .Ident && p.at + 1 < len(p.tokens) && p.tokens[p.at + 1].kind == .Colon
}

@(private)
parse_bitfield_decl :: proc(p: ^Parser, file: ^source.File) -> (sd: ast.Struct_Decl, ok: bool) {
	name_tok := advance(p)
	sd.name = text_of(file, name_tok)
	sd.name_pos = int(name_tok.pos)
	sd.pos = int(name_tok.pos)
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return sd, false }
	te, te_ok := parse_type_expr(p, file)
	if !te_ok { return sd, false }
	if te.kind != .Anonymous_Struct {
		fail(p, peek(p)^, "expected bit_field body")
		return sd, false
	}
	fields_copy := make([dynamic]ast.Param, 0, len(te.anon_fields))
	for f in te.anon_fields {
		append_fast(&fields_copy, f)
	}
	sd.fields = fields_copy[:]
	return sd, true
}

@(private)
parse_bit_set_decl :: proc(p: ^Parser, file: ^source.File) -> (bd: ast.Bit_Set_Decl, ok: bool) {
	bd.privacy = privacy_value(p)
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	bd.name = text_of(file, name_tok)
	bd.name_pos = int(name_tok.pos)
	bd.pos = int(name_tok.pos)
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return bd, false }
	te, te_ok := parse_type_expr(p, file)
	if !te_ok { return bd, false }
	bd.type_expr = te
	return bd, true
}

@(private)
parse_distinct_decl :: proc(p: ^Parser, file: ^source.File) -> (dd: ast.Distinct_Decl, ok: bool) {
	dd.privacy = privacy_value(p)
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	dd.name = text_of(file, name_tok)
	dd.name_pos = int(name_tok.pos)
	dd.pos = int(name_tok.pos)
	if cc_ok := expect_ok(p, .Colon_Colon); !cc_ok { return dd, false }
	if kw_ok := expect_ok(p, .Kw_Distinct); !kw_ok { return dd, false }
	ut, ut_ok := parse_type_expr(p, file)
	if !ut_ok { return dd, false }
	dd.underlying = ut
	return dd, true
}

@(private)
eval_parser_const_int :: proc(p: ^Parser, e: ^ast.Expr) -> (int, bool) {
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

parse_const :: proc(p: ^Parser, file: ^source.File) -> (cd: ast.Const_Decl, ok: bool) {
	cd.when_cond = p.cur_when_cond
	cd.when_neg = p.cur_when_neg
	cd.privacy = privacy_value(p)
	p.pending_privacy_explicit = false
	name_tok := advance(p)
	cd.name = text_of(file, name_tok)
	cd.name_pos = int(name_tok.pos)
	cd.pos = int(name_tok.pos)
	if colon_ok := expect_ok(p, .Colon_Colon); !colon_ok {
		return cd, false
	}
	if peek_kind(p) == .Caret {
		te, te_ok := parse_type_expr(p, file)
		if !te_ok {
			return cd, false
		}
		type_node := alloc_expr(p)
		type_node.kind = .Int_Literal
		type_node.pos = te.pos
		type_node.type_expr = te
		cd.expr = type_node
		if p.const_ints == nil {
			p.const_ints = make(map[string]int)
		}
		return cd, true
	}
	{
		saved_at := p.at
		saved_failed := p.failed
		saved_diags := len(p.diags.items)
		te_c, te_c_ok := parse_type_expr(p, file)
		if te_c_ok && peek_kind(p) == .LBrace {
			lit_args, lit_keys, lit_has_keys, lit_ok := parse_array_literal_args(p, file, array_lit_keep_keys(te_c))
			if lit_ok {
				lit_node := alloc_expr(p)
				lit_node.kind = .Array_Literal
				lit_node.pos = te_c.pos
				lit_node.type_expr = te_c
				lit_node.args = lit_args
				lit_node.key_exprs = lit_keys
				{
					expr_tail := lit_node
					tail_ok := true
					for {
						tok2 := peek(p)
						bop, bprec, is_bin := is_binary_op(tok2.kind)
						if !is_bin || bprec < 1 {
							break
						}
						skip(p)
						right2, right2_ok := parse_binary(p, file, bprec + 1)
						if !right2_ok {
							tail_ok = false
							break
						}
						bnode := alloc_expr(p)
												bnode.kind = .Binary
						bnode.pos = int(tok2.pos)
						bnode.binary_op = bop
						bnode.left = expr_tail
						bnode.right = right2
						expr_tail = bnode
					}
					if !tail_ok {
						return cd, false
					}
					cd.expr = expr_tail
				}
				if p.const_ints == nil {
					p.const_ints = make(map[string]int)
				}
				return cd, true
			}
		}
		p.at = saved_at
		p.failed = saved_failed
		resize(&p.diags.items, saved_diags)
	}
	expr, expr_ok := parse_expr_nested(p, file)
	if !expr_ok {
		return cd, false
	}
	if expr.kind == .Ternary && expr.left != nil {
		if when_cond_parse_time_safe(p, expr.left) {
			if eval_when_cond(p, expr.left) {
				cd.expr = expr.right
			} else {
				cd.expr = expr.low
			}
		} else {
			cd.expr = expr
		}
	} else {
		cd.expr = expr
	}
	if p.const_ints == nil {
		p.const_ints = make(map[string]int)
	}
	if cv, cv_ok := eval_parser_const_int(p, cd.expr); cv_ok {
		p.const_ints[cd.name] = cv
	}
	return cd, true
}

// Lookahead for grouped const decls: Ident (',' Ident)+ '::'
@(private)
grouped_const_ahead :: proc(p: ^Parser) -> bool #no_bounds_check {
	if p.at >= len(p.tokens) || p.tokens[p.at].kind != .Ident {
		return false
	}
	i := p.at + 1
	names := 1
	for i + 1 < len(p.tokens) && p.tokens[i].kind == .Comma && p.tokens[i + 1].kind == .Ident {
		i += 2
		names += 1
	}
	return names > 1 && i < len(p.tokens) && p.tokens[i].kind == .Colon_Colon
}

@(private)
parse_consts_group :: proc(p: ^Parser, file: ^source.File) -> (cds: []ast.Const_Decl, ok: bool) {
	privacy := privacy_value(p)
	p.pending_privacy_explicit = false
	names_buf: [8]lexer.Token
	names := stack_tokens(names_buf[:])
	name_tok, name_ok := expect(p, .Ident)
	if !name_ok {
		return nil, false
	}
	append_fast(&names, name_tok)
	for peek_kind(p) == .Comma {
		skip(p)
		name_tok2, name_ok2 := expect(p, .Ident)
		if !name_ok2 {
			return nil, false
		}
		append_fast(&names, name_tok2)
	}
	if colon_ok := expect_ok(p, .Colon_Colon); !colon_ok {
		return nil, false
	}
	cds = make([]ast.Const_Decl, len(names))
	for name_tok3, i in names {
		cd := &cds[i]
		cd.name = text_of(file, name_tok3)
		cd.name_pos = int(name_tok3.pos)
		cd.pos = int(name_tok3.pos)
		cd.privacy = privacy
		cd.when_cond = p.cur_when_cond
		cd.when_neg = p.cur_when_neg
		expr, expr_ok := parse_expr_nested(p, file)
		if !expr_ok {
			return nil, false
		}
		if expr.kind == .Ternary && expr.left != nil && when_cond_parse_time_safe(p, expr.left) {
			if eval_when_cond(p, expr.left) {
				cd.expr = expr.right
			} else {
				cd.expr = expr.low
			}
		} else {
			cd.expr = expr
		}
		if p.const_ints == nil {
			p.const_ints = make(map[string]int)
		}
		if cv, cv_ok := eval_parser_const_int(p, cd.expr); cv_ok {
			p.const_ints[cd.name] = cv
		}
		if i + 1 < len(cds) {
			if comma_ok := expect_ok(p, .Comma); !comma_ok {
				return nil, false
			}
		}
	}
	return cds, true
}

parse_global :: proc(p: ^Parser, file: ^source.File) -> (gds: []ast.Global_Decl, ok: bool) {
	privacy := privacy_value(p)
	p.pending_privacy_explicit = false
	is_tls_global := p.pending_is_thread_local
	p.pending_is_thread_local = false
	names_buf: [8]lexer.Token
	names := stack_tokens(names_buf[:])
	append_fast(&names, advance(p))
	for peek_kind(p) == .Comma {
		skip(p)
		name_tok, name_ok := expect(p, .Ident)
		if !name_ok {
			return nil, false
		}
		append_fast(&names, name_tok)
	}

	type_expr: ^ast.Type_Expr = nil
	has_initializer := true
	typed_const := false
	#partial switch peek_kind(p) {
	case .Colon:
		skip(p)
		te, te_ok := parse_type_expr(p, file)
		if !te_ok {
			return nil, false
		}
		type_expr = te
		// The initializer is optional for typed globals; when absent the global
		// is zero-initialized. Do not consume the next declaration's token.
		// `name: type: value` (second colon) is a typed constant; `=` is a variable.
		if peek_kind(p) != .Assign && peek_kind(p) != .Colon {
			has_initializer = false
		} else {
			typed_const = peek_kind(p) == .Colon
			skip(p)
		}
	case .Colon_Equals:
		skip(p)
	case:
		fail(p, peek(p)^, "expected ':', ':=', or ':' after top-level name")
		return nil, false
	}

	gds = make([]ast.Global_Decl, len(names))
	for name_tok, i in names {
		gds[i].name = text_of(file, name_tok)
		gds[i].name_pos = int(name_tok.pos)
		gds[i].pos = int(name_tok.pos)
		gds[i].privacy = privacy
		gds[i].is_thread_local = is_tls_global
		gds[i].type_expr = type_expr
		gds[i].is_const = typed_const
	}
	if !has_initializer {
		return gds, true
	}
	if len(gds) == 1 {
		expr, expr_ok := parse_expr_nested(p, file)
		if !expr_ok {
			return nil, false
		}
		gds[0].expr = expr
		return gds, true
	}
	for i in 0 ..< len(gds) {
		expr, expr_ok := parse_expr_nested(p, file)
		if !expr_ok {
			return nil, false
		}
		gds[i].expr = expr
		if i + 1 < len(gds) {
			if comma_ok := expect_ok(p, .Comma); !comma_ok {
				return nil, false
			}
		}
	}
	return gds, true
}

@(private)
skip_where_clauses :: proc(p: ^Parser, file: ^source.File) -> ^ast.Expr {
	saved_in_where := p.in_where_cond
	p.in_where_cond = true
	defer p.in_where_cond = saved_in_where
	result: ^ast.Expr = nil
	for peek_kind(p) == .Ident && text_of(file, peek(p)^) == "where" {
		skip(p)
		for {
			cond, expr_ok := parse_condition(p, file)
			if !expr_ok {
				return result
			}
			if result == nil {
				result = cond
			} else {
				joined := alloc_expr(p)
				joined.kind = .Binary
				joined.binary_op = .LAnd
				joined.pos = cond.pos
				joined.left = result
				joined.right = cond
				result = joined
			}
			if peek_kind(p) == .Comma {
				skip(p)
				continue
			}
			break
		}
	}
	return result
}

@(private)
is_unnamed_param_ahead :: proc(p: ^Parser) -> bool #no_bounds_check {
	if peek_kind(p) != .Ident {
		return false
	}
	j := p.at
	for j + 2 < len(p.tokens) && p.tokens[j + 1].kind == .Comma && p.tokens[j + 2].kind == .Ident {
		j += 2
	}
	if j + 1 >= len(p.tokens) {
		return false
	}
	return p.tokens[j + 1].kind != .Colon && p.tokens[j + 1].kind != .Colon_Equals
}

@(private)
is_builtin_type_name_text :: proc(name: string) -> bool {
	return builtin_type_name_flags(name) & 1 != 0
}

// Length- and first-byte-first classification of the builtin type names that
// the parser treats specially. A flat string switch would compare every case
// for a miss; this rejects almost all identifier texts after one length check.
// Bit 0: basic named type, bit 1: Source_Code_Location, bit 2: never,
// bit 3: map/bit_set.
@(private)
builtin_type_name_flags :: #force_inline proc(name: string) -> u8 #no_bounds_check {
	switch len(name) {
	case 2:
		if name[0] == 'i' && name[1] == '8' { return 1 }
		if name[0] == 'u' && name[1] == '8' { return 1 }
	case 3:
		switch name[0] {
		case 'i':
			if name == "int" || name == "i16" || name == "i32" || name == "i64" { return 1 }
		case 'u':
			if name == "u16" || name == "u32" || name == "u64" { return 1 }
		case 'f':
			if name == "f32" || name == "f64" { return 1 }
		case 'a':
			if name == "any" { return 1 }
		case 'm':
			if name == "map" { return 8 }
		}
	case 4:
		switch name[0] {
		case 'u':
			if name == "uint" { return 1 }
		case 'b':
			if name == "byte" || name == "bool" { return 1 }
		case 'r':
			if name == "rune" { return 1 }
		}
	case 5:
		if name == "never" { return 4 }
	case 6:
		switch name[0] {
		case 's':
			if name == "string" { return 1 }
		case 't':
			if name == "typeid" { return 1 }
		case 'r':
			if name == "rawptr" { return 1 }
		}
	case 7:
		switch name[0] {
		case 'u':
			if name == "uintptr" { return 1 }
		case 'c':
			if name == "cstring" || name == "context" { return 1 }
		case 'C':
			if name == "Context" { return 1 }
		case 'b':
			if name == "bit_set" { return 8 }
		}
	case 9:
		if name == "complex64" { return 1 }
	case 10:
		if name == "complex128" { return 1 }
	case 20:
		if name == "Source_Code_Location" { return 2 }
	}
	return 0
}

@(private)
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

@(private)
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

@(private)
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

@(private)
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

@(private)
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

@(private)
mangle_nested_decls :: proc(p: ^Parser, body: []^ast.Stmt, snap_consts, snap_structs, snap_enums, snap_unions, snap_distincts, snap_bit_sets, snap_simds, snap_procs: int) {
	// Nothing to mangle (and no nested-proc aliases to hoist) when parsing the
	// body introduced no nested declarations at all: skip the whole walk.
	if len(p.nested_consts) == snap_consts &&
	   len(p.nested_structs) == snap_structs &&
	   len(p.nested_enums) == snap_enums &&
	   len(p.nested_unions) == snap_unions &&
	   len(p.nested_distincts) == snap_distincts &&
	   len(p.nested_bit_sets) == snap_bit_sets &&
	   len(p.nested_simd_types) == snap_simds &&
	   len(p.nested_procs) == snap_procs {
		return
	}
	apply :: proc(p2: ^Parser, body: []^ast.Stmt, from_name, to_name: string) {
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
	rewrite_all :: proc(p2: ^Parser, body: []^ast.Stmt, snap_procs2: int, from_name, to_name: string) {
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
	collect_stmts :: proc(p2: ^Parser, stmts: []^ast.Stmt, scope: Scope_Info, depth: int, ancestors: ^[dynamic]uintptr, markers: ^[dynamic]Marker, anc_pool: ^[dynamic]uintptr) {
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
	collect_stmt :: proc(p2: ^Parser, stmt: ^ast.Stmt, scope: Scope_Info, depth: int, ancestors: ^[dynamic]uintptr, markers: ^[dynamic]Marker, anc_pool: ^[dynamic]uintptr) {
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
	decl_name_of :: proc(p2: ^Parser, kind: u8, idx: int) -> string {
		switch kind {
		case 1: return p2.nested_consts[idx].name
		case 2: return p2.nested_structs[idx].name
		case 3: return p2.nested_enums[idx].name
		case 4: return p2.nested_unions[idx].name
		case 5: return p2.nested_distincts[idx].name
		case 6: return p2.nested_bit_sets[idx].name
		case 7: return p2.nested_simd_types[idx].name
		}
		return ""
	}
	set_decl_name :: proc(p2: ^Parser, kind: u8, idx: int, name: string) {
		switch kind {
		case 1: p2.nested_consts[idx].name = name
		case 2: p2.nested_structs[idx].name = name
		case 3: p2.nested_enums[idx].name = name
		case 4: p2.nested_unions[idx].name = name
		case 5: p2.nested_distincts[idx].name = name
		case 6: p2.nested_bit_sets[idx].name = name
		case 7: p2.nested_simd_types[idx].name = name
		}
	}
	rewrite_decl_exprs :: proc(p2: ^Parser, kind: u8, idx: int, from_name, to_name: string) {
		switch kind {
		case 1: rewrite_expr_ref_name(p2.nested_consts[idx].expr, from_name, to_name)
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
	for mi in 0 ..< len(markers) {
		mk := markers[mi]
		orig := decl_name_of(p, mk.kind, mk.idx)
		reuse_mangled := ""
		for pe in processed {
			if pe.scope_key == mk.scope_key && pe.orig == orig {
				reuse_mangled = pe.mangled
				break
			}
		}
		mangled := reuse_mangled
		if mangled == "" {
			p.nested_counter += 1
			mangled = nested_mangled_name(orig, p.nested_counter)
			set_decl_name(p, mk.kind, mk.idx, mangled)
			append_fast(&processed, Processed_Entry{scope_key = mk.scope_key, orig = orig, mangled = mangled})
			// Body references: scope subtree (or whole body for root scope).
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
			// Declaration expressions of decls in this scope or nested scopes.
			for mj in 0 ..< len(markers) {
				m2 := markers[mj]
				in_scope := mk.scope_key == 0 || m2.scope_key == mk.scope_key
				if !in_scope {
					for ai in m2.anc_off ..< m2.anc_off + m2.anc_len {
						if anc_pool[ai] == mk.scope_key { in_scope = true; break }
					}
				}
				if in_scope {
					rewrite_decl_exprs(p, m2.kind, m2.idx, orig, mangled)
				}
			}
			// Nested proc bodies in this batch may reference the decl.
			for ni in snap_procs ..< len(p.nested_procs) {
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

@(private)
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

@(private)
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

@(private)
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

@(private)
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

@(private)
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

@(private)
parse_proc_tail :: proc(p: ^Parser, file: ^source.File, pd: ^ast.Proc, is_foreign: bool) -> bool {
	// Body nesting: a procedure body parsed while another one is still open
	// (nested procedure, procedure literal) is never deferred - the enclosing
	// body's mangle pass renames references inside it after it is parsed.
	p.proc_nesting += 1
	defer p.proc_nesting -= 1
	if ok := expect_ok(p, .Kw_Proc); !ok {
		return false
	}
	if peek_kind(p) == .String_Lit {
		conv_tok := advance(p)
		decoded, decoded_ok := decode_string_literal(p, file, conv_tok)
		if !decoded_ok {
			return false
		}
		conv_name := string(decoded)
		if conv_name == "contextless" {
			pd.contextless = true
		} else if conv_name == "c" {
			pd.contextless = true
			pd.c_conv = true
		}
		delete(decoded)
	}
	if ok := expect_ok(p, .LParen); !ok {
		return false
	}

	params := make([dynamic]ast.Param, 0, 4)
	if peek_kind(p) != .RParen {
		for {
			any_int_param := false
			if peek_kind(p) == .Hash && peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "any_int" {
				any_int_param = true
			}
			skip_directives(p, file)
			if peek_kind(p) == .Dollar {
				dollar_names_buf: [8]lexer.Token
				dollar_names := stack_tokens(dollar_names_buf[:])
				dollar_ok := true
				for {
					advance(p) // $
					pname_tok, pname_ok := expect(p, .Ident)
					if !pname_ok {
						dollar_ok = false
						break
					}
					append_fast(&dollar_names, pname_tok)
					if peek_kind(p) == .Comma && peek_next_kind(p) == .Dollar {
						skip(p)
						continue
					}
					break
				}
				if !dollar_ok {
					delete(params)
					return false
				}
				if colon_ok := expect_ok(p, .Colon); !colon_ok {
					delete(params)
					return false
				}
				constraint_te, constraint_ok := parse_type_expr(p, file)
				if !constraint_ok {
					delete(params)
					return false
				}
				for peek_kind(p) == .Slash {
					skip(p)
					next_te, next_ok := parse_type_expr(p, file)
					if !next_ok {
						delete(params)
						return false
					}
					constraint_te = next_te
				}
				for dnt in dollar_names {
					append_fast(&params, ast.Param{name = fmt.aprintf("$%s", text_of(file, dnt)), name_pos = int(dnt.pos), type_expr = constraint_te})
				}
				if peek_kind(p) == .Comma {
					skip(p)
					if peek_kind(p) == .RParen {
						break
					}
					continue
				}
				break
			}
			if !any_int_param && (peek_kind(p) == .Caret || peek_kind(p) == .LBracket || peek_kind(p) == .Kw_Proc || peek_kind(p) == .Kw_Struct || peek_kind(p) == .Kw_Enum || peek_kind(p) == .Kw_Union || peek_kind(p) == .Kw_Distinct || peek_kind(p) == .Hash || is_unnamed_param_ahead(p)) {
				ute, ute_ok := parse_type_expr(p, file)
				if !ute_ok {
					delete(params)
					return false
				}
				append_fast(&params, ast.Param{name = "", name_pos = ute.pos, type_expr = ute})
				if peek_kind(p) == .Comma {
					skip(p)
					if peek_kind(p) == .RParen {
						break
					}
					continue
				}
				break
			}
			using_param := false
			if peek_kind(p) == .Kw_Using {
				skip(p)
				if !p.allow_using_stmt {
					fail(p, peek(p)^, "'using' has been disallowed as it is considered bad practice to use as a statement/procedure parameter outside of immediate refactoring")
					delete(params)
					return false
				}
				using_param = true
			}
			names_buf: [8]lexer.Token
			names := stack_tokens(names_buf[:])
			first, first_ok := expect(p, .Ident)
			if !first_ok {
				delete(params)
				return false
			}
			append_fast(&names, first)

			for peek_kind(p) == .Comma {
				if peek_next_kind(p) == .Ident {
					skip(p)
					append_fast(&names, advance(p))
					continue
				}
				if peek_next_kind(p) == .Hash && p.at + 3 < len(p.tokens) && p.tokens[p.at+2].kind == .Ident && text_of(file, p.tokens[p.at+2]) == "any_int" && p.tokens[p.at+3].kind == .Ident {
					skip(p)
					skip_directives(p, file)
					append_fast(&names, advance(p))
					continue
				}
				break
			}

			if any_int_param && peek_kind(p) != .Colon && peek_kind(p) != .Colon_Equals {
				int_te := new_type_expr(p, .Named, int(peek(p).pos))
				int_te.name = "int"
				for nm_ai in names {
					append_fast(&params, ast.Param{name = text_of(file, nm_ai), name_pos = int(nm_ai.pos), type_expr = int_te, any_int = true})
				}
				if peek_kind(p) == .Comma {
					skip(p)
					if peek_kind(p) == .RParen {
						break
					}
					continue
				}
				break
			}
			if peek_kind(p) == .Colon_Equals {
				skip(p)
				if len(names) != 1 {
					fail(p, peek(p)^, "multiple parameters cannot share a default value")
					delete(params)
					return false
				}
				default_expr, default_ok := parse_expr(p, file)
				if !default_ok {
					delete(params)
					return false
				}
				append_fast(&params, ast.Param{name = text_of(file, names[0]), name_pos = int(names[0].pos), default_expr = default_expr, any_int = any_int_param, is_using = using_param})
			} else {
				if colon_ok := expect_ok(p, .Colon); !colon_ok {
					delete(params)
					return false
				}
				if peek_kind(p) == .Dot_Dot {
					skip(p)
					if peek_kind(p) == .Dot {
						skip(p)
						if len(names) != 1 {
							fail(p, peek(p)^, "variadic parameter must have a single name")
							delete(params)
							return false
						}
						if pd.variadic {
							fail(p, peek(p)^, "multiple variadic parameters are not allowed")
							delete(params)
							return false
						}
						any_te := new_type_expr(p, .Named, int(peek(p).pos))
						any_te.name = "any"
						pd.variadic = true
						append_fast(&params, ast.Param{name = text_of(file, names[0]), name_pos = int(names[0].pos), type_expr = any_te, variadic = true})
						if peek_kind(p) == .Comma {
							skip(p)
							if peek_kind(p) == .RParen {
								break
							}
							continue
						}
						break
					}
					if len(names) != 1 {
						fail(p, peek(p)^, "variadic parameter must have a single name")
						delete(params)
						return false
					}
					if pd.variadic {
						fail(p, peek(p)^, "multiple variadic parameters are not allowed")
						delete(params)
						return false
					}
					variadic_elem, variadic_elem_ok := parse_type_expr(p, file)
					if !variadic_elem_ok {
						delete(params)
						return false
					}
					pd.variadic = true
					append_fast(&params, ast.Param{name = text_of(file, names[0]), name_pos = int(names[0].pos), type_expr = variadic_elem, variadic = true})
					if peek_kind(p) == .Comma {
						skip(p)
						if peek_kind(p) == .RParen {
							break
						}
						continue
					}
					break
				}
				type_expr, type_ok := parse_type_expr(p, file)
				if !type_ok {
					delete(params)
					return false
				}
				default_expr: ^ast.Expr = nil
				if peek_kind(p) == .Assign {
					skip(p)
					if len(names) != 1 {
						fail(p, peek(p)^, "multiple parameters cannot share a default value")
						delete(params)
						return false
					}
					dexpr, dexpr_ok := parse_expr(p, file)
					if !dexpr_ok {
						delete(params)
						return false
					}
					default_expr = dexpr
				}
				for nt in names {
					append_fast(&params, ast.Param{
						name = text_of(file, nt),
						name_pos = int(nt.pos),
						type_expr = type_expr,
						default_expr = default_expr,
						any_int = any_int_param,
						is_using = using_param,
					})
				}
			}

			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RParen {
					break
				}
				continue
			}
			break
		}
	}

	if ok := expect_ok(p, .RParen); !ok {
		delete(params)
		return false
	}

	if _, arrow_ok := expect_opt(p, .Arrow); arrow_ok {
		if peek_kind(p) == .LParen {
			returns, returns_ok := parse_return_list_params(p, file)
			if !returns_ok {
				delete(params)
				return false
			}
			pd.returns = returns
		} else {
			rt_expr, rt_ok := parse_type_expr(p, file)
			if !rt_ok {
				delete(params)
				return false
			}
			pd.return_type = rt_expr
		}
	}
	pd.poly_names = proc_poly_names_of(params[:], pd.returns, pd.return_type)[:]
	fixup_bare_poly_params(params[:], pd.returns, pd.return_type, p.poly_scope[:])

	pd.where_expr = skip_where_clauses(p, file)
	skip_directives(p, file, pd)
	if p.pending_optional_ok {
		pd.optional_ok = true
		p.pending_optional_ok = false
	}
	if p.pending_no_bounds_check {
		pd.no_bounds_check = true
		p.pending_no_bounds_check = false
	}

	if is_foreign {
		if ok := expect_ok(p, .Minus); !ok {
			delete(params)
			return false
		}
		if ok := expect_ok(p, .Minus); !ok {
			delete(params)
			return false
		}
		marker, marker_ok := expect(p, .Minus)
		if !marker_ok {
			delete(params)
			return false
		}
		pd.is_foreign = true
		pd.params = params[:]
		pd.end_pos = int(marker.pos)
		return true
	}

	if peek_kind(p) == .Minus && p.at + 2 < len(p.tokens) && p.tokens[p.at + 1].kind == .Minus && p.tokens[p.at + 2].kind == .Minus {
		skip(p)
		skip(p)
		marker := advance(p)
		pd.is_foreign = true
		pd.is_stub = !is_foreign
		pd.params = params[:]
		pd.end_pos = int(marker.pos)
		return true
	}

	pd.enclosing_poly_names = make([]string, len(p.poly_scope))
	copy(pd.enclosing_poly_names, p.poly_scope[:])
	saved_poly_scope := make([dynamic]string, 0, len(p.poly_scope))
	for n in p.poly_scope {
		append_fast(&saved_poly_scope, n)
	}
	{
		for on in pd.poly_names {
			found_on := false
			for n in p.poly_scope {
				if n == on {
					found_on = true
					break
				}
			}
			if !found_on {
				append_fast(&p.poly_scope, on)
			}
		}
	}
	snap_consts := len(p.nested_consts)
	snap_structs := len(p.nested_structs)
	snap_enums := len(p.nested_enums)
	snap_unions := len(p.nested_unions)
	snap_distincts := len(p.nested_distincts)
	snap_bit_sets := len(p.nested_bit_sets)
	snap_simds := len(p.nested_simd_types)
	snap_procs := len(p.nested_procs)
	if p.lazy != nil && p.proc_nesting == 1 {
		// Defer the body: the token span is recorded and parsed when sema
		// reaches this procedure (see lazy.odin). The poly scope is restored
		// right away; the deferred parse gets its own copy of the outer scope.
		if close_pos, id, deferred := lazy_defer_body(p, file); deferred {
			lb := p.lazy.bodies[id]
			lb.saved_poly_scope = make([dynamic]string, 0, len(saved_poly_scope))
			for s in saved_poly_scope {
				append_fast(&lb.saved_poly_scope, s)
			}
			p.poly_scope = saved_poly_scope
			pd.params = params[:]
			pd.end_pos = close_pos
			pd.lazy = ast.Lazy_Body_Hook{ctx = p.lazy, id = id, fetch = lazy_fetch}
			return true
		}
	}
	body, close_pos, body_ok := parse_block(p, file)
	if !body_ok {
		delete(params)
		return false
	}
	if len(p.poly_scope) > 0 {
		for &nc_pn in p.nested_consts[snap_consts:] {
			nc_pn.is_poly_nested = true
		}
	}
	mangle_nested_decls(p, body, snap_consts, snap_structs, snap_enums, snap_unions, snap_distincts, snap_bit_sets, snap_simds, snap_procs)
	delete(p.poly_scope)
	p.poly_scope = saved_poly_scope
	pd.params = params[:]
	pd.body = body
	pd.end_pos = close_pos
	return true
}

@(private)
parse_proc :: proc(p: ^Parser, file: ^source.File, is_foreign: bool) -> (pd: ast.Proc, ok: bool) {
	pd.privacy = privacy_value(p)
	pd.is_builtin_wrapper = p.pending_is_builtin
	p.pending_is_builtin = false
	p.pending_privacy_explicit = false
	link_name := p.pending_link_name
	p.pending_link_name = ""
	pd.is_test = p.pending_is_test && !is_foreign
	p.pending_is_test = false
	pd.is_init = p.pending_is_init && !is_foreign
	p.pending_is_init = false
	p.pending_is_static = false
	p.cur_is_static = false
	p.pending_is_thread_local = false
	p.cur_is_thread_local = false
	pd.is_fini = p.pending_is_fini && !is_foreign
	p.pending_is_fini = false
	prev_proc_name := p.cur_proc_name
	p.cur_proc_name = text_of(file, peek(p)^)
	defer p.cur_proc_name = prev_proc_name
	name_tok := advance(p)
	pd.name = text_of(file, name_tok)
	if is_foreign {
		prefix := p.pending_link_prefix if p.pending_link_prefix != "" else p.cur_foreign_link_prefix
		if link_name != "" {
			pd.foreign_link_name = link_name
		} else if prefix != "" {
			pd.foreign_link_name = foreign_link_name(p, prefix, pd.name)
		}
	}
	p.pending_link_prefix = ""
	pd.name_pos = int(name_tok.pos)
	pd.pos = int(name_tok.pos)
	pd.deferred_kind = p.pending_deferred_kind
	pd.deferred_name = p.pending_deferred_name
	p.pending_deferred_kind = .None
	p.pending_deferred_name = ""

	if ok := expect_ok(p, .Colon_Colon); !ok {
		return pd, false
	}
	skip_directives(p, file, &pd)
	ok_tail := parse_proc_tail(p, file, &pd, is_foreign)
	return pd, ok_tail
}

@(private)
parse_block :: proc(p: ^Parser, file: ^source.File) -> (stmts: []^ast.Stmt, close_pos: int, ok: bool) {
	// A block is required here, so report the missing '{' instead of failing
	// silently: a silent bail-out used to surface as "semantic check failed
	// without a diagnostic" from the driver.
	if _, open_ok := expect(p, .LBrace); !open_ok {
		return nil, 0, false
	}
	list := make([dynamic]^ast.Stmt, 0, 8)
	for peek_kind(p) != .RBrace {
		if peek_kind(p) == .EOF {
			fail(p, peek(p)^, "unterminated block; expected '}'")
			delete(list)
			return nil, 0, false
		}
		if peek_kind(p) == .Semicolon {
			skip(p)
			continue
		}
		nbc_stmt := peek_kind(p) == .Hash && peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "no_bounds_check"
		stmt, stmt_ok := parse_stmt(p, file)
		if !stmt_ok {
			delete(list)
			return nil, 0, false
		}
		if nbc_stmt {
			stmt.no_bounds_check = true
			p.pending_no_bounds_check = false
		}
		append_fast(&list, stmt)
	}
	end_tok := advance(p)
	return list[:], int(end_tok.pos), true
}

// peek_do reports whether the next token is the 'do' keyword. The production
// lexer has no keyword token for it (it lexes as an identifier), so the parser
// matches the text, like it does for other contextual words.
@(private)
peek_do :: #force_inline proc(p: ^Parser, file: ^source.File) -> bool #no_bounds_check {
	tok := p.tokens[p.at]
	return tok.kind == .Ident && text_of(file, tok) == "do"
}

// do_body_requires_semicolon mirrors the official parser: a simple statement
// used as a 'do' body still expects a statement terminator, which is why
// `if x do y = 1 else ...` on one line is rejected there. Defer bodies recurse
// because the deferred statement is the one that expects the terminator.
@(private)
do_body_requires_semicolon :: proc(stmt: ^ast.Stmt) -> bool {
	if stmt.kind == .Defer && len(stmt.body) == 1 {
		return do_body_requires_semicolon(stmt.body[0])
	}
	#partial switch stmt.kind {
	case .If, .When, .For, .For_Iter, .Switch, .Block, .Defer:
		return false
	}
	return true
}

// parse_do_body parses `do <stmt>` as a one-statement body. ctrl_pos is the
// offset of the controlling token (if/for/when/else); the official parser
// requires the body to start on that same line.
@(private)
parse_do_body :: proc(p: ^Parser, file: ^source.File, ctrl_pos: int, msg: string) -> ([]^ast.Stmt, bool) {
	do_tok := advance(p)
	if peek_kind(p) == .Semicolon {
		fail(p, do_tok, "expected a non-empty statement after 'do'")
		return nil, false
	}
	start := peek(p)
	stmt, stmt_ok := parse_stmt(p, file)
	if !stmt_ok {
		return nil, false
	}
	if stmt.kind == .Block {
		fail(p, start^, "expected a normal statement rather than a block statement")
		return nil, false
	}
	ctrl_line, _ := source.location(file, ctrl_pos)
	body_line, _ := source.location(file, int(start.pos))
	if ctrl_line != body_line {
		fail(p, start^, "the body of a 'do' must be on the same line as %s", msg)
		return nil, false
	}
	if do_body_requires_semicolon(stmt) {
		next := peek(p)
		last := p.tokens[p.at - 1]
		if next.kind != .Semicolon && next.kind != .RBrace && next.kind != .RParen && next.kind != .EOF && next.line == last.line {
			fail(p, next^, "expected ';', got %s", lexer.token_kind_name(next.kind))
			return nil, false
		}
	}
	body := make([]^ast.Stmt, 1)
	body[0] = stmt
	return body, true
}

// parse_body_or_do parses either a `{ ... }` block or a `do <stmt>` body.
@(private)
parse_body_or_do :: proc(p: ^Parser, file: ^source.File, ctrl_pos: int, msg: string) -> (body: []^ast.Stmt, ok: bool) {
	if peek_do(p, file) {
		return parse_do_body(p, file, ctrl_pos, msg)
	}
	body, _, ok = parse_block(p, file)
	return body, ok
}

@(private)
skip_directives :: proc(p: ^Parser, file: ^source.File, proc_out: ^ast.Proc = nil) -> bool {
	seen_reverse := false
	for peek_kind(p) == .Hash {
		skip(p)
		if peek_kind(p) == .Ident {
			dir_name_sd := text_of(file, peek(p)^)
			if dir_name_sd == "reverse" {
				seen_reverse = true
			}
			if dir_name_sd == "optional_ok" || dir_name_sd == "optional_allocator_error" {
				p.pending_optional_ok = true
			}
			if dir_name_sd == "no_bounds_check" {
				p.pending_no_bounds_check = true
			}
			if proc_out != nil {
				if dir_name_sd == "force_inline" {
					proc_out.force_inline = true
				}
				if dir_name_sd == "force_no_inline" {
					proc_out.force_no_inline = true
				}
			}
			skip(p)
		} else {
			break
		}
		if peek_kind(p) == .LParen {
			depth := 0
			for peek_kind(p) != .EOF {
				tok := advance(p)
				if tok.kind == .LParen { depth += 1 }
				if tok.kind == .RParen {
					depth -= 1
					if depth == 0 { break }
				}
			}
		}
	}
	return seen_reverse
}

@(private)
parse_struct_directives :: proc(p: ^Parser, file: ^source.File) -> (raw_union: bool, packed: bool, align_expr: ^ast.Expr) {
	for peek_kind(p) == .Hash {
		skip(p)
		if peek_kind(p) == .Ident {
			dir_name_sd := text_of(file, peek(p)^)
			if dir_name_sd == "raw_union" {
				raw_union = true
			}
			if dir_name_sd == "packed" {
				packed = true
			}
			if dir_name_sd == "align" && peek_next_kind(p) == .LParen {
				skip(p)
				skip(p)
				ae_sd, ae_ok_sd := parse_expr_nested(p, file)
				if ae_ok_sd {
					align_expr = ae_sd
				}
				if rp_ok_sd := expect_ok(p, .RParen); !rp_ok_sd {
					align_expr = nil
				}
				continue
			}
			skip(p)
		} else {
			break
		}
		if peek_kind(p) == .LParen {
			depth := 0
			for peek_kind(p) != .EOF {
				tok := advance(p)
				if tok.kind == .LParen { depth += 1 }
				if tok.kind == .RParen {
					depth -= 1
					if depth == 0 { break }
				}
			}
		}
	}
	return
}

@(private)
parse_union_directives :: proc(p: ^Parser, file: ^source.File) -> (no_nil, shared_nil: bool) {
	for peek_kind(p) == .Hash {
		skip(p)
		if peek_kind(p) == .Ident {
			name := text_of(file, peek(p)^)
			if name == "no_nil" { no_nil = true }
			if name == "shared_nil" { shared_nil = true }
			skip(p)
		} else {
			break
		}
		if peek_kind(p) == .LParen {
			depth := 0
			for peek_kind(p) != .EOF {
				tok := advance(p)
				if tok.kind == .LParen { depth += 1 }
				if tok.kind == .RParen {
					depth -= 1
					if depth == 0 { break }
				}
			}
		}
	}
	return
}


@(private)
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

@(private)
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

@(private)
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

@(private)
typed_const_scan :: proc(p: ^Parser) -> bool #no_bounds_check {
	// tokens: Ident Colon Type... Colon  (second colon at depth 0)
	depth := 0
	for i := p.at + 2; i < len(p.tokens); i += 1 {
		k := p.tokens[i].kind
		#partial switch k {
		case .LParen, .LBracket, .LBrace:
			depth += 1
		case .RParen, .RBracket:
			depth -= 1
			if depth < 0 { return false }
		case .RBrace:
			if depth == 0 { return false }
			depth -= 1
		case .Colon:
			if depth == 0 { return true }
		case .Assign, .Semicolon, .EOF, .Colon_Colon, .Colon_Equals:
			if depth == 0 { return false }
		}
	}
	return false
}

@(private)
parse_stmt :: proc(p: ^Parser, file: ^source.File) -> (^ast.Stmt, bool) {
	if peek_kind(p) == .Hash && peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "panic" {
		skip(p)
		skip(p)
		if open_ok := expect_ok(p, .LParen); !open_ok {
			return nil, false
		}
		msg_expr, msg_ok := parse_expr_nested(p, file)
		if !msg_ok {
			return nil, false
		}
		if close_ok := expect_ok(p, .RParen); !close_ok {
			ast.destroy_expr(msg_expr)
			return nil, false
		}
		panic_expr := alloc_expr(p)
		panic_expr.kind = .Panic
		panic_expr.pos = int(peek(p).pos)
		panic_expr.left = msg_expr
		s := new_stmt(p, .Expr, int(peek(p).pos))
		s.expr = panic_expr
		return s, true
	}


	if peek_kind(p) == .Hash && peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "assert" {
		skip(p)
		skip(p)
		if open_ok := expect_ok(p, .LParen); !open_ok {
			return nil, false
		}
		cond_expr, cond_ok := parse_expr_nested(p, file)
		if !cond_ok {
			return nil, false
		}
		if peek_kind(p) == .Comma {
			skip(p)
			msg_expr, msg_ok := parse_expr_nested(p, file)
			if !msg_ok {
				ast.destroy_expr(cond_expr)
				return nil, false
			}
			ast.destroy_expr(msg_expr)
		}
		if close_ok := expect_ok(p, .RParen); !close_ok {
			ast.destroy_expr(cond_expr)
			return nil, false
		}
		ast.destroy_expr(cond_expr)
		return new_stmt(p, .Block, int(peek(p).pos)), true
	}

	_ = skip_attributes(p, file)
	p.cur_is_static = p.pending_is_static
	p.pending_is_static = false
	p.cur_is_thread_local = p.pending_is_thread_local
	p.pending_is_thread_local = false
	p.stmt_reverse = skip_directives(p, file)
	tok := peek(p)
	if tok.kind == .Ident && text_of(file, tok^) == "do" {
		// 'do' only introduces a body for if/when/for/else; anywhere a
		// statement starts it is unattached.
		fail(p, tok^, "expected a statement, got 'do'")
		return nil, false
	}
	if tok.kind == .Ident && p.at + 3 < len(p.tokens) && p.tokens[p.at + 1].kind == .Colon_Colon && p.tokens[p.at + 2].kind == .Kw_Proc && p.tokens[p.at + 3].kind == .LBrace {
		pgd, pgd_ok := parse_proc_group(p, file)
		if !pgd_ok {
			return nil, false
		}
		append_fast(&p.nested_groups, pgd)
		return new_stmt(p, .Block, int(tok.pos)), true
	}
	if tok.kind == .Ident && p.at + 2 < len(p.tokens) && p.tokens[p.at + 1].kind == .Colon_Colon && p.tokens[p.at + 2].kind == .Ident && text_of(file, p.tokens[p.at + 2]) == "asm" {
		// Local asm procedure: `name :: asm(...) -> (...) [constraints] { ... }`.
		nested_pd, nested_ok := parse_asm_decl(p, file)
		if !nested_ok {
			return nil, false
		}
		p.nested_counter += 1
		orig_name := nested_pd.name
		mangled_name := fmt.aprintf("__odinc_nested_%d_%s", p.nested_counter, orig_name)
		nested_pd.name = mangled_name
		nested_pd.parent_proc_name = p.cur_proc_name
		append_fast(&p.nested_procs, nested_pd)
		s := new_stmt(p, .Var_Decl, nested_pd.pos)
		s.name = orig_name
		s.name_pos = nested_pd.name_pos
		s.expr = make_ident_expr(p, mangled_name, nested_pd.pos)
		return s, true
	}
	if tok.kind == .Ident && p.at + 2 < len(p.tokens) && p.tokens[p.at + 1].kind == .Colon_Colon && (p.tokens[p.at + 2].kind == .Kw_Proc || (p.tokens[p.at + 2].kind == .Hash && directives_lead_to_proc(p, p.at + 2))) {
		// Could be a nested proc-type alias (`Convert :: proc(...) -> T`
		// with no body) rather than a nested proc declaration. Try the
		// type-alias parse speculatively; a following '{', '---', 'where'
		// or trailing directive means it is a proc declaration.
		saved_at_pt := p.at
		saved_diags_pt := len(p.diags.items)
		saved_failed_pt := p.failed
		saved_priv_pt := p.pending_privacy_explicit
		saved_priv_val_pt := p.pending_privacy
		ptd, ptd_ok := parse_proc_type_decl(p, file)
		is_alias_pt := ptd_ok && peek_kind(p) != .LBrace && peek_kind(p) != .Minus && peek_kind(p) != .Hash && !(peek_kind(p) == .Ident && text_of(file, peek(p)^) == "where")
		if is_alias_pt {
			type_node_pt := alloc_expr(p)
			type_node_pt.kind = .Int_Literal
			type_node_pt.pos = ptd.type_expr.pos
			type_node_pt.type_expr = ptd.type_expr
			append_fast(&p.nested_consts, ast.Const_Decl{name = ptd.name, name_pos = ptd.name_pos, pos = ptd.pos, expr = type_node_pt})
			return new_stmt(p, .Block, int(tok.pos)), true
		}
		p.at = saved_at_pt
		resize(&p.diags.items, saved_diags_pt)
		p.failed = saved_failed_pt
		p.pending_privacy_explicit = saved_priv_pt
		p.pending_privacy = saved_priv_val_pt
		nested_pd, nested_ok := parse_proc(p, file, false)
		if !nested_ok {
			return nil, false
		}
		p.nested_counter += 1
		orig_name := nested_pd.name
		mangled_name := fmt.aprintf("__odinc_nested_%d_%s", p.nested_counter, orig_name)
		{
			param_shadow := false
			for prm_sr in nested_pd.params {
				if prm_sr.name == orig_name {
					param_shadow = true
				}
			}
			rewrite_stmts_self_refs(nested_pd.body, orig_name, mangled_name, param_shadow)
		}
		nested_pd.name = mangled_name
		nested_pd.parent_proc_name = p.cur_proc_name
		append_fast(&p.nested_procs, nested_pd)
		s := new_stmt(p, .Var_Decl, nested_pd.pos)
		s.name = orig_name
		s.name_pos = nested_pd.name_pos
		s.expr = make_ident_expr(p, mangled_name, nested_pd.pos)
		return s, true
	}

	// Typed constant `NAME: TYPE: value` inside a procedure: register as a
	// nested const so nested procedures can capture it (a plain local
	// variable would not be visible there).
	if tok.kind == .Ident && p.at + 1 < len(p.tokens) && p.tokens[p.at + 1].kind == .Colon && typed_const_scan(p) {
		saved_at_tc := p.at
		saved_failed_tc := p.failed
		saved_nd_tc := len(p.diags.items)
		nt_tc := advance(p)
		_, _ = expect(p, .Colon)
		te_tc, te_ok_tc := parse_type_expr(p, file)
		if te_ok_tc && peek_kind(p) == .Colon {
			skip(p)
			val_tc, val_ok_tc := parse_expr_nested(p, file)
			if !val_ok_tc { return nil, false }
			cd_tc := ast.Const_Decl{name = text_of(file, nt_tc), name_pos = int(int(nt_tc.pos)), pos = int(int(nt_tc.pos)), expr = val_tc, type_expr = te_tc, when_cond = p.cur_when_cond, when_neg = p.cur_when_neg, privacy = privacy_value(p)}
			p.pending_privacy_explicit = false
			marker_idx_tc := len(p.nested_consts)
			append_fast(&p.nested_consts, cd_tc)
			marker_tc := new_stmt(p, .Block, int(tok.pos))
			marker_tc.nested_kind = 1
			marker_tc.nested_idx = marker_idx_tc
			marker_tc.nested_count = 1
			marker_tc.name = cd_tc.name
			marker_tc.name_pos = cd_tc.name_pos
			return marker_tc, true
		}
		p.at = saved_at_tc
		p.failed = saved_failed_tc
		resize(&p.diags.items, saved_nd_tc)
		tok = peek(p)
	}

	if tok.kind == .Ident && grouped_const_ahead(p) {
		cds_l, cds_l_ok := parse_consts_group(p, file)
		if !cds_l_ok { return nil, false }
		marker_idx_gc := len(p.nested_consts)
		marker_count_gc := len(cds_l)
		for cd_l in cds_l {
			append_fast(&p.nested_consts, cd_l)
		}
		delete(cds_l)
		marker_gc := new_stmt(p, .Block, int(tok.pos))
		marker_gc.nested_kind = 1
		marker_gc.nested_idx = marker_idx_gc
		marker_gc.nested_count = marker_count_gc
		// Keep the declared names on the marker: the statement list only
		// holds the marker, so the unused-declaration diagnostic needs them.
		if marker_count_gc == 1 {
			marker_gc.name = cds_l[0].name
			marker_gc.name_pos = cds_l[0].name_pos
		} else {
			names_gc := make([]string, marker_count_gc)
			positions_gc := make([]int, marker_count_gc)
			for cd_gc, i_gc in cds_l {
				names_gc[i_gc] = cd_gc.name
				positions_gc[i_gc] = cd_gc.name_pos
			}
			marker_gc.names = names_gc
			marker_gc.name_positions = positions_gc
		}
		return marker_gc, true
	}

	if tok.kind == .Ident && p.at + 2 < len(p.tokens) && p.tokens[p.at + 1].kind == .Colon_Colon {
		third_kind := p.tokens[p.at + 2].kind
		if third_kind == .Kw_Struct {
			sd, sd_ok := parse_struct_decl(p, file)
			if !sd_ok { return nil, false }
			inject_nested_struct_poly_params(&sd)
			marker_idx_sd := len(p.nested_structs)
			append_fast(&p.nested_structs, sd)
			marker_sd := new_stmt(p, .Block, int(tok.pos))
			marker_sd.nested_kind = 2
			marker_sd.nested_idx = marker_idx_sd
			marker_sd.nested_count = 1
			return marker_sd, true
		}
		if third_kind == .Kw_Enum {
			ed, ed_ok := parse_enum_decl(p, file)
			if !ed_ok { return nil, false }
			marker_idx_ed := len(p.nested_enums)
			append_fast(&p.nested_enums, ed)
			marker_ed := new_stmt(p, .Block, int(tok.pos))
			marker_ed.nested_kind = 3
			marker_ed.nested_idx = marker_idx_ed
			marker_ed.nested_count = 1
			return marker_ed, true
		}
		if third_kind == .Kw_Union {
			ud, ud_ok := parse_union_decl(p, file)
			if !ud_ok { return nil, false }
			inject_nested_union_poly_params(&ud)
			marker_idx_ud := len(p.nested_unions)
			append_fast(&p.nested_unions, ud)
			marker_ud := new_stmt(p, .Block, int(tok.pos))
			marker_ud.nested_kind = 4
			marker_ud.nested_idx = marker_idx_ud
			marker_ud.nested_count = 1
			return marker_ud, true
		}
		if third_kind == .Kw_Distinct {
			dd, dd_ok := parse_distinct_decl(p, file)
			if !dd_ok { return nil, false }
			marker_idx_dd := len(p.nested_distincts)
			append_fast(&p.nested_distincts, dd)
			marker_dd := new_stmt(p, .Block, int(tok.pos))
			marker_dd.nested_kind = 5
			marker_dd.nested_idx = marker_idx_dd
			marker_dd.nested_count = 1
			return marker_dd, true
		}
		if third_kind == .Hash && p.at + 3 < len(p.tokens) && p.tokens[p.at + 3].kind == .Ident && text_of(file, p.tokens[p.at + 3]) == "simd" && !simd_const_ahead(p, file) {
			sd2, sd2_ok := parse_simd_decl(p, file)
			if !sd2_ok { return nil, false }
			marker_idx_sd2 := len(p.nested_simd_types)
			append_fast(&p.nested_simd_types, sd2)
			marker_sd2 := new_stmt(p, .Block, int(tok.pos))
			marker_sd2.nested_kind = 7
			marker_sd2.nested_idx = marker_idx_sd2
			marker_sd2.nested_count = 1
			return marker_sd2, true
		}
		if third_kind == .Ident && text_of(file, p.tokens[p.at + 2]) == "bit_field" {
			bfd2, bfd2_ok := parse_bitfield_decl(p, file)
			if !bfd2_ok { return nil, false }
			marker_idx_bfd := len(p.nested_structs)
			append_fast(&p.nested_structs, bfd2)
			marker_bfd := new_stmt(p, .Block, int(tok.pos))
			marker_bfd.nested_kind = 2
			marker_bfd.nested_idx = marker_idx_bfd
			marker_bfd.nested_count = 1
			return marker_bfd, true
		}
		if third_kind == .Ident && text_of(file, p.tokens[p.at + 2]) == "bit_set" && !bit_set_const_ahead(p, file) {
			bd, bd_ok := parse_bit_set_decl(p, file)
			if !bd_ok { return nil, false }
			marker_idx_bd := len(p.nested_bit_sets)
			append_fast(&p.nested_bit_sets, bd)
			marker_bd := new_stmt(p, .Block, int(tok.pos))
			marker_bd.nested_kind = 6
			marker_bd.nested_idx = marker_idx_bd
			marker_bd.nested_count = 1
			return marker_bd, true
		}
		cd, cd_ok := parse_const(p, file)
		if !cd_ok { return nil, false }
		marker_idx_cd := len(p.nested_consts)
		append_fast(&p.nested_consts, cd)
		marker_cd := new_stmt(p, .Block, int(tok.pos))
		marker_cd.nested_kind = 1
		marker_cd.nested_idx = marker_idx_cd
		marker_cd.nested_count = 1
		marker_cd.name = cd.name
		marker_cd.name_pos = cd.name_pos
		return marker_cd, true
	}

	if tok^.kind == .Ident && text_of(file, tok^) == "foreign" && (peek_next_kind(p) == .LBrace || (peek_next_kind(p) == .Ident && p.at + 2 < len(p.tokens) && p.tokens[p.at + 2].kind == .LBrace)) {
		skip(p)
		if peek_kind(p) == .Ident {
			skip(p)
		}
		if fo_ok := expect_ok(p, .LBrace); !fo_ok {
			return nil, false
		}
		for peek_kind(p) != .RBrace && peek_kind(p) != .EOF {
			handled, entry_ok := parse_one_foreign_entry(p, file, &p.nested_procs, &p.nested_globals)
			if !entry_ok {
				return nil, false
			}
			if !handled {
				break
			}
		}
		if close_ok := expect_ok(p, .RBrace); !close_ok {
			return nil, false
		}
		return new_stmt(p, .Block, int(tok.pos)), true
	}
	label_follower_ok := false
	if tok.kind == .Ident && p.at + 2 < len(p.tokens) && p.tokens[p.at + 1].kind == .Colon {
		j := p.at + 2
		for j < len(p.tokens) && p.tokens[j].kind == .Hash {
			j += 1
			if j < len(p.tokens) && p.tokens[j].kind == .Ident {
				j += 1
			}
			if j < len(p.tokens) && p.tokens[j].kind == .LParen {
				j = scan_matching(p, j, .LParen, .RParen) + 1
			}
		}
		if j < len(p.tokens) {
			fk := p.tokens[j].kind
			label_follower_ok = fk == .Kw_For || fk == .Kw_Switch || fk == .Kw_If || fk == .LBrace
		}
	}
	if label_follower_ok {
		label_tok := advance(p)
		advance(p) // ':'
		inner, inner_ok := parse_stmt(p, file)
		if !inner_ok {
			return nil, false
		}
		inner.label = text_of(file, label_tok)
		if inner.kind == .Block && len(inner.body) > 0 {
			last := inner.body[len(inner.body) - 1]
			if last.kind == .For || last.kind == .For_Iter {
				last.label = inner.label
			}
		}
		return inner, true
	}

	#partial switch tok.kind {
	case .Kw_Return:
		skip(p)
		s := new_stmt(p, .Return, int(tok.pos))
		next := peek(p)
		has_value := next.kind != .RBrace && next.kind != .Semicolon && next.kind != .EOF && next.line == tok.line
		if has_value {
			list, list_ok := parse_comma_expr_list(p, file)
			if !list_ok {
				return nil, false
			}
			if len(list) == 1 {
				s.expr = list[0]
				delete(list)
			} else {
				s.exprs = list
			}
		}
		return s, true

	case .Kw_If:
		skip(p)
		return parse_if_rest(p, file, int(tok.pos))

	case .Kw_When:
		skip(p)
		return parse_when_rest(p, file, int(tok.pos))

	case .Kw_For:
		skip(p)
		return parse_for_rest(p, file, int(tok.pos))

	case .Kw_Switch:
		skip(p)
		return parse_switch_rest(p, file, int(tok.pos))

	case .Kw_Break:
		skip(p)
		s := new_stmt(p, .Break, int(tok.pos))
		if peek_kind(p) == .Ident && peek(p).line == tok.line {
			s.name = text_of(file, advance(p))
		}
		return s, true

	case .Kw_Fallthrough:
		skip(p)
		return new_stmt(p, .Fallthrough, int(tok.pos)), true

	case .Kw_Continue:
		skip(p)
		s := new_stmt(p, .Continue, int(tok.pos))
		if peek_kind(p) == .Ident && peek(p).line == tok.line {
			s.name = text_of(file, advance(p))
		}
		return s, true

	case .Kw_Using:
		if !p.allow_using_stmt {
			fail(p, tok^, "'using' has been disallowed as it is considered bad practice to use as a statement/procedure parameter outside of immediate refactoring")
			return nil, false
		}
		skip(p)
		if is_local_decl_start(p) {
			// `using x := expr` / `using x: T = expr`: a declaration with the
			// using modifier, so the binding and the field promotion both
			// live in the enclosing scope.
			vd, vd_ok := parse_local_decl(p, file)
			if !vd_ok {
				return nil, false
			}
			vd.is_using = true
			return vd, true
		}
		s := new_stmt(p, .Using, int(tok.pos))
		expr, expr_ok := parse_expr_nested(p, file)
		if !expr_ok {
			return nil, false
		}
		s.expr = expr
		return s, true

	case .Kw_Defer:
		skip(p)
		s := new_stmt(p, .Defer, int(tok.pos))
		if peek_kind(p) == .LBrace {
			body, _, body_ok := parse_block(p, file)
			if !body_ok {
				return nil, false
			}
			s.body = body
			return s, true
		}
		inner, inner_ok := parse_stmt(p, file)
		if !inner_ok {
			return nil, false
		}
		body := make([]^ast.Stmt, 1)
		body[0] = inner
		s.body = body
		return s, true

	case .LBrace:
		s := new_stmt(p, .Block, int(tok.pos))
		body, _, body_ok := parse_block(p, file)
		if !body_ok {
			return nil, false
		}
		s.body = body
		return s, true

	case .Ident:
		if is_local_decl_start(p) {
			return parse_local_decl(p, file)
		}
		return parse_assign_or_expr(p, file)

	case .LParen, .Minus, .Bang, .Tilde, .Amp, .Star, .Kw_Proc:
		return parse_assign_or_expr(p, file)
	}

	fail(p, tok^, "expected a statement")
	return nil, false
}

@(private)
parse_comma_expr_list :: proc(p: ^Parser, file: ^source.File) -> ([]^ast.Expr, bool) {
	exprs := make([dynamic]^ast.Expr, 0, 2)
	for {
		expr, expr_ok := parse_expr_nested(p, file)
		if !expr_ok {
			for e in exprs {
				ast.destroy_expr(e)
			}
			delete(exprs)
			return nil, false
		}
		append_fast(&exprs, expr)
		if peek_kind(p) == .Comma {
			skip(p)
			// Trailing comma before a terminator (e.g. `return x, }` in a
			// when-branch) ends the list.
			nk := peek_kind(p)
			if nk == .RBrace || nk == .Semicolon || nk == .EOF || nk == .RParen || nk == .RBracket {
				break
			}
			continue
		}
		break
	}
	return exprs[:], true
}

@(private)
parse_local_decl :: proc(p: ^Parser, file: ^source.File) -> (^ast.Stmt, bool) {
	name_toks_buf: [8]lexer.Token
	name_toks := stack_tokens(name_toks_buf[:])
	first_tok := advance(p)
	append_fast(&name_toks, first_tok)
	for peek_kind(p) == .Comma && peek_next_kind(p) == .Ident {
		skip(p)
		append_fast(&name_toks, advance(p))
	}
	s := new_stmt(p, .Var_Decl, int(first_tok.pos))
	s.is_static = p.cur_is_static
	p.cur_is_static = false
	s.is_thread_local = p.cur_is_thread_local
	p.cur_is_thread_local = false
	if len(name_toks) == 1 {
		s.name = text_of(file, first_tok)
		s.name_pos = int(first_tok.pos)
	} else {
		names := make([]string, len(name_toks))
		positions := make([]int, len(name_toks))
		for nt, i in name_toks {
			names[i] = text_of(file, nt)
			positions[i] = int(nt.pos)
		}
		s.names = names
		s.name_positions = positions
	}

	has_initializer := true
	#partial switch peek_kind(p) {
	case .Colon_Equals:
		skip(p)
	case .Colon:
		skip(p)
		if peek_kind(p) == .Assign {
			skip(p)
		} else {
			te, te_ok := parse_type_expr(p, file)
			if !te_ok {
				return nil, false
			}
			s.type_expr = te
		}
		// Typed declarations may omit `= expr`; the local is then
		// zero-initialized. Leave the next statement/line terminator alone.
		if s.type_expr != nil && (peek_kind(p) == .Assign || peek_kind(p) == .Colon) {
			skip(p)
		} else if s.type_expr != nil {
			has_initializer = false
		}
	case:
		fail(p, peek(p)^, "expected ':=' or ':'")
		return nil, false
	}
	multi_names := len(name_toks) > 1

	if !has_initializer {
		return s, true
	}

	if multi_names {
		list, list_ok := parse_comma_expr_list(p, file)
		if !list_ok {
			return nil, false
		}
		if len(list) == 1 {
			s.expr = list[0]
			delete(list)
		} else {
			s.exprs = list
		}
		return s, true
	}

	expr, expr_ok := parse_expr_nested(p, file)
	if !expr_ok {
		return nil, false
	}
	s.expr = expr
	return s, true
}

@(private)
parse_assign_or_expr :: proc(p: ^Parser, file: ^source.File) -> (^ast.Stmt, bool) {
	start_tok := peek(p)
	lhs, lhs_ok := parse_expr_nested(p, file)
	if !lhs_ok {
		return nil, false
	}

	if peek_kind(p) == .Comma {
		lhs_list := make([dynamic]^ast.Expr, 0, 2)
		append_fast(&lhs_list, lhs)
		for peek_kind(p) == .Comma {
			skip(p)
			next_lhs, next_ok := parse_expr_nested(p, file)
			if !next_ok {
				for e in lhs_list {
					ast.destroy_expr(e)
				}
				delete(lhs_list)
				return nil, false
			}
			append_fast(&lhs_list, next_lhs)
		}
		tok := peek(p)
		if !is_assignment_token(tok.kind) {
			fail(p, tok^, "expected an assignment operator after expression list")
			for e in lhs_list {
				ast.destroy_expr(e)
			}
			delete(lhs_list)
			return nil, false
		}
		op_tok := advance(p)
		op, op_ok := assign_op_from_token(op_tok.kind)
		if !op_ok || op != .Set {
			fail(p, op_tok, "multiple assignment only supports '='")
			for e in lhs_list {
				ast.destroy_expr(e)
			}
			delete(lhs_list)
			return nil, false
		}
		rhs_list, rhs_ok := parse_comma_expr_list(p, file)
		if !rhs_ok {
			for e in lhs_list {
				ast.destroy_expr(e)
			}
			delete(lhs_list)
			return nil, false
		}
		s := new_stmt(p, .Assign, int(start_tok.pos))
		s.lhs_list = lhs_list[:]
		s.exprs = rhs_list
		s.assign_op = op
		return s, true
	}

	tok := peek(p)
	if is_assignment_token(tok.kind) {
		op_tok := advance(p)
		op, op_ok := assign_op_from_token(op_tok.kind)
		if !op_ok {
			ast.destroy_expr(lhs)
			return nil, false
		}
		rhs, rhs_ok := parse_expr(p, file)
		if !rhs_ok {
			ast.destroy_expr(lhs)
			return nil, false
		}
		s := new_stmt(p, .Assign, int(start_tok.pos))
		s.lhs = lhs
		s.expr = rhs
		s.assign_op = op
		return s, true
	}

	s := new_stmt(p, .Expr, int(start_tok.pos))
	s.expr = lhs
	return s, true
}

@(private)
parse_header_init :: proc(p: ^Parser, file: ^source.File) -> (^ast.Stmt, bool) {
	if is_local_decl_start(p) {
		return parse_local_decl(p, file)
	}
	return parse_assign_or_expr(p, file)
}

@(private)
wrap_init_block :: proc(p: ^Parser, init: ^ast.Stmt, inner: ^ast.Stmt, pos: int) -> ^ast.Stmt {
	if init == nil {
		return inner
	}
	block := new_stmt(p, .Block, pos)
	body := make([]^ast.Stmt, 2)
	body[0] = init
	body[1] = inner
	block.body = body
	return block
}

@(private)
parse_if_rest :: proc(p: ^Parser, file: ^source.File, if_pos: int) -> (^ast.Stmt, bool) {
	s := new_stmt(p, .If, if_pos)
	init_stmt: ^ast.Stmt = nil
	if for_header_has_semicolon(p, file) {
		init_ok: bool
		init_stmt, init_ok = parse_header_init(p, file)
		if !init_ok {
			return nil, false
		}
		if semi_ok := expect_ok(p, .Semicolon); !semi_ok {
			return nil, false
		}
	}
	cond, cond_ok := parse_condition(p, file)
	if !cond_ok {
		return nil, false
	}
	s.cond = cond

	is_do := peek_do(p, file)
	body, body_ok := parse_body_or_do(p, file, if_pos, "the if statement")
	if !body_ok {
		return nil, false
	}
	s.body = body
	if is_do && peek_kind(p) == .Semicolon && peek_next_kind(p) == .Kw_Else {
		skip(p)
	}

	if peek_kind(p) == .Kw_Else {
		else_tok := advance(p)
		if peek_kind(p) == .Kw_If {
			else_if_tok := advance(p)
			nested, nested_ok := parse_if_rest(p, file, int(else_if_tok.pos))
			if !nested_ok {
				return nil, false
			}
			else_body := make([]^ast.Stmt, 1)
			else_body[0] = nested
			s.else_body = else_body
		} else if peek_kind(p) == .Kw_When {
			else_when_tok := advance(p)
			nested, nested_ok := parse_when_rest(p, file, int(else_when_tok.pos))
			if !nested_ok {
				return nil, false
			}
			else_body := make([]^ast.Stmt, 1)
			else_body[0] = nested
			s.else_body = else_body
		} else if peek_do(p, file) {
			else_body, else_ok := parse_do_body(p, file, int(else_tok.pos), "'else'")
			if !else_ok {
				return nil, false
			}
			s.else_body = else_body
		} else {
			else_body, _, else_ok := parse_block(p, file)
			if !else_ok {
				return nil, false
			}
			s.else_body = else_body
		}
	}
	return wrap_init_block(p, init_stmt, s, if_pos), true
}

@(private)
parse_when_rest :: proc(p: ^Parser, file: ^source.File, when_pos: int) -> (^ast.Stmt, bool) {
	s := new_stmt(p, .When, when_pos)
	cond, cond_ok := parse_condition(p, file)
	if !cond_ok {
		return nil, false
	}
	s.cond = cond
	saved_wc := p.cur_when_cond
	saved_wn := p.cur_when_neg
	p.cur_when_cond = cond
	p.cur_when_neg = false
	is_do := peek_do(p, file)
	body, body_ok := parse_body_or_do(p, file, when_pos, "the when statement")
	p.cur_when_cond = saved_wc
	p.cur_when_neg = saved_wn
	if !body_ok {
		return nil, false
	}
	s.body = body
	if is_do && peek_kind(p) == .Semicolon && peek_next_kind(p) == .Kw_Else {
		skip(p)
	}
	if peek_kind(p) == .Kw_Else {
		else_tok := advance(p)
		if peek_kind(p) == .Kw_When {
			else_when_tok := advance(p)
			p.cur_when_cond = cond
			p.cur_when_neg = true
			p.cur_when_cond = cond
			p.cur_when_neg = true
			nested, nested_ok := parse_when_rest(p, file, int(else_when_tok.pos))
			p.cur_when_cond = saved_wc
			p.cur_when_neg = saved_wn
			p.cur_when_cond = saved_wc
			p.cur_when_neg = saved_wn
			if !nested_ok {
				return nil, false
			}
			else_body := make([]^ast.Stmt, 1)
			else_body[0] = nested
			s.else_body = else_body
		} else {
			p.cur_when_cond = cond
			p.cur_when_neg = true
			else_body: []^ast.Stmt
			else_ok: bool
			if peek_do(p, file) {
				else_body, else_ok = parse_do_body(p, file, int(else_tok.pos), "'else'")
			} else {
				else_body, _, else_ok = parse_block(p, file)
			}
			p.cur_when_cond = saved_wc
			p.cur_when_neg = saved_wn
			if !else_ok {
				return nil, false
			}
			s.else_body = else_body
		}
	}
	return s, true
}

@(private)
for_header_has_semicolon :: proc(p: ^Parser, file: ^source.File) -> bool #no_bounds_check {
	depth := 0
	for i := p.at; i < len(p.tokens); i += 1 {
		kind := p.tokens[i].kind
		#partial switch kind {
		case .LParen, .LBracket:
			depth += 1
		case .RParen, .RBracket:
			if depth > 0 {
				depth -= 1
			}
		case .Ident:
			// `for ... do` has no `{`; stop at the body marker instead of
			// scanning into later statements for a semicolon.
			if depth == 0 && text_of(file, p.tokens[i]) == "do" {
				return false
			}
		case .LBrace:
			if depth == 0 {
				return false
			}
		case .Semicolon:
			if depth == 0 {
				return true
			}
		case .EOF:
			return false
		}
	}
	return false
}

@(private)
parse_switch_rest :: proc(p: ^Parser, file: ^source.File, switch_pos: int) -> (^ast.Stmt, bool) {
	s := new_stmt(p, .Switch, switch_pos)
	if peek_kind(p) == .Amp && peek_next_kind(p) == .Ident && p.at + 2 < len(p.tokens) && p.tokens[p.at + 2].kind == .Kw_In {
		skip(p)
		var_tok := advance(p)
		advance(p) // in
		s.iter_ref = true
		s.switch_var = text_of(file, var_tok)
		s.switch_var_pos = int(var_tok.pos)
	}
	if peek_kind(p) == .Ident && peek_next_kind(p) == .Kw_In {
		var_tok := advance(p)
		advance(p) // in
		s.switch_var = text_of(file, var_tok)
		s.switch_var_pos = int(var_tok.pos)
	}
	init_stmt: ^ast.Stmt = nil
	if for_header_has_semicolon(p, file) {
		init_ok: bool
		init_stmt, init_ok = parse_header_init(p, file)
		if !init_ok {
			return nil, false
		}
		if semi_ok := expect_ok(p, .Semicolon); !semi_ok {
			return nil, false
		}
	}
	if peek_kind(p) != .LBrace {
		tag, tag_ok := parse_condition(p, file)
		if !tag_ok {
			return nil, false
		}
		s.expr = tag
	}
	if peek_do(p, file) {
		fail(p, peek(p)^, "expected '{', got 'do'")
		return nil, false
	}
	if _, open_ok := expect(p, .LBrace); !open_ok {
		return nil, false
	}

	cases := make([dynamic]ast.Switch_Case, 0, 4)
	for peek_kind(p) != .RBrace {
		if peek_kind(p) == .EOF {
			fail(p, peek(p)^, "unterminated switch; expected '}'")
			s.cases = cases[:]
			return nil, false
		}
		if peek_kind(p) == .Semicolon {
			skip(p)
			continue
		}
		case_tok := peek(p)
		if case_tok.kind != .Kw_Case {
			fail(p, case_tok^, "expected 'case' or '}' in switch")
			s.cases = cases[:]
			return nil, false
		}
		skip(p)
		values: []^ast.Expr = nil
		is_default := peek_kind(p) == .Colon
		if !is_default {
			is_type_values := s.switch_var != "" || (s.expr != nil && s.expr.kind == .Type_Assert && s.expr.type_switch)
			if is_type_values {
				list := make([dynamic]^ast.Expr, 0, 2)
				list_ok := true
				for {
					if peek_kind(p) == .Kw_Nil {
						nil_tok := advance(p)
						nil_node := alloc_expr(p)
												nil_node.kind = .Nil_Literal
						nil_node.pos = int(nil_tok.pos)
						append_fast(&list, nil_node)
						if peek_kind(p) == .Comma {
							skip(p)
							if peek_kind(p) == .Colon {
								break
							}
							continue
						}
						break
					}
					te, te_ok := parse_type_expr(p, file)
					if !te_ok {
						list_ok = false
						break
					}
					type_node := alloc_expr(p)
					type_node.kind = .Int_Literal
					type_node.pos = te.pos
					type_node.type_expr = te
					append_fast(&list, type_node)
					if peek_kind(p) == .Comma {
						skip(p)
						if peek_kind(p) == .Colon {
							break
						}
						continue
					}
					break
				}
				if !list_ok {
					for v in list {
						ast.destroy_expr(v)
					}
					delete(list)
					s.cases = cases[:]
					return nil, false
				}
				values = list[:]
			} else {
				list := make([dynamic]^ast.Expr, 0, 2)
				list_ok := true
				for {
					lo_expr, lo_ok := parse_expr_nested(p, file)
					if !lo_ok {
						list_ok = false
						break
					}
					if peek_kind(p) == .Dot_Dot {
						op_pos := int(peek(p)^.pos)
						skip(p)
						inclusive := false
						if peek_kind(p) == .Lt {
							skip(p)
						} else if peek_kind(p) == .Assign {
							skip(p)
							inclusive = true
						} else {
							fail(p, peek(p)^, "expected '..<' or '..=' in switch case range")
							ast.destroy_expr(lo_expr)
							list_ok = false
							break
						}
						hi_expr, hi_ok := parse_expr_nested(p, file)
						if !hi_ok {
							ast.destroy_expr(lo_expr)
							list_ok = false
							break
						}
						range_node := alloc_expr(p)
												range_node.kind = .Range_Expr
						range_node.pos = lo_expr.pos
						range_node.op_pos = op_pos
						range_node.left = lo_expr
						range_node.right = hi_expr
						range_node.assert_ok = inclusive
						append_fast(&list, range_node)
					} else {
						append_fast(&list, lo_expr)
					}
					if peek_kind(p) == .Comma {
						skip(p)
						if peek_kind(p) == .Colon {
							break
						}
						continue
					}
					break
				}
				if !list_ok {
					for v in list {
						ast.destroy_expr(v)
					}
					delete(list)
					s.cases = cases[:]
					return nil, false
				}
				values = list[:]
			}
		}
		if colon_ok := expect_ok(p, .Colon); !colon_ok {
			for v in values {
				ast.destroy_expr(v)
			}
			delete(values)
			s.cases = cases[:]
			return nil, false
		}

		body := make([dynamic]^ast.Stmt, 0, 4)
		body_ok := true
		for peek_kind(p) != .Kw_Case && peek_kind(p) != .RBrace {
			if peek_kind(p) == .EOF {
				fail(p, peek(p)^, "unterminated switch case; expected '}'")
				body_ok = false
				break
			}
			if peek_kind(p) == .Semicolon {
				skip(p)
				continue
			}
			stmt, stmt_ok := parse_stmt(p, file)
			if !stmt_ok {
				body_ok = false
				break
			}
			append_fast(&body, stmt)
		}
		if !body_ok {
			for v in values {
				ast.destroy_expr(v)
			}
			delete(values)
			delete(body)
			s.cases = cases[:]
			return nil, false
		}
		append_fast(&cases, ast.Switch_Case{
			values = values,
			body = body[:],
			pos = int(case_tok.pos),
			is_default = is_default,
		})
		s.cases = cases[:]
	}

	if close_ok := expect_ok(p, .RBrace); !close_ok {
		s.cases = cases[:]
		return nil, false
	}
	s.cases = cases[:]
	return wrap_init_block(p, init_stmt, s, switch_pos), true
}

@(private)
make_ident_expr :: proc(p: ^Parser, name: string, pos: int) -> ^ast.Expr {
	e := alloc_expr(p)
	e.kind = .Ident
	e.pos = pos
	e.name = name
	return e
}

@(private)
make_int_lit_expr :: proc(p: ^Parser, v: u64, pos: int) -> ^ast.Expr {
	e := alloc_expr(p)
	e.kind = .Int_Literal
	e.pos = pos
	e.int_value = v
	return e
}

@(private)
parse_for_rest :: proc(p: ^Parser, file: ^source.File, for_pos: int) -> (^ast.Stmt, bool) #no_bounds_check {
	reverse_flag := p.stmt_reverse
	p.stmt_reverse = false
	s := new_stmt(p, .For, for_pos)

	// Infinite loop: for { ... } / for do ...
	if peek_kind(p) == .LBrace || peek_do(p, file) {
		body, body_ok := parse_body_or_do(p, file, for_pos, "the for statement")
		if !body_ok {
			return nil, false
		}
		s.body = body
		return s, true
	}

	// Range and collection loops:
	//   for i in start..<end { ... } / start..=end
	//   for v in collection { ... }
	//   for v, i in collection { ... }
	//   for init; v [, i] in collection { ... }
	init_for_iter: ^ast.Stmt = nil
	{
		semi_idx := -1
		depth_fi := 0
		for si_fi := p.at; si_fi < len(p.tokens); si_fi += 1 {
			kk_fi := p.tokens[si_fi].kind
			if kk_fi == .LBrace && depth_fi == 0 { break }
			if kk_fi == .Ident && depth_fi == 0 && text_of(file, p.tokens[si_fi]) == "do" { break }
			if kk_fi == .LParen || kk_fi == .LBracket { depth_fi += 1 }
			if kk_fi == .RParen || kk_fi == .RBracket { depth_fi -= 1 }
			if kk_fi == .Semicolon && depth_fi == 0 { semi_idx = si_fi; break }
			if kk_fi == .EOF { break }
		}
		if semi_idx > p.at {
			j_fi := semi_idx + 1
			if j_fi < len(p.tokens) && p.tokens[j_fi].kind == .Amp { j_fi += 1 }
			iter_ahead_fi := false
			if j_fi + 1 < len(p.tokens) && p.tokens[j_fi].kind == .Ident && p.tokens[j_fi + 1].kind == .Kw_In {
				iter_ahead_fi = true
			} else if j_fi + 3 < len(p.tokens) && p.tokens[j_fi].kind == .Ident && p.tokens[j_fi + 1].kind == .Comma && p.tokens[j_fi + 2].kind == .Ident && p.tokens[j_fi + 3].kind == .Kw_In {
				iter_ahead_fi = true
			} else if j_fi + 4 < len(p.tokens) && p.tokens[j_fi].kind == .Ident && p.tokens[j_fi + 1].kind == .Comma && p.tokens[j_fi + 2].kind == .Amp && p.tokens[j_fi + 3].kind == .Ident && p.tokens[j_fi + 4].kind == .Kw_In {
				iter_ahead_fi = true
			}
			if iter_ahead_fi {
				init_fi: ^ast.Stmt
				init_fi_ok: bool
				if is_local_decl_start(p) {
					init_fi, init_fi_ok = parse_local_decl(p, file)
				} else {
					init_fi, init_fi_ok = parse_assign_or_expr(p, file)
				}
				if !init_fi_ok {
					return nil, false
				}
				if semi_fi_ok := expect_ok(p, .Semicolon); !semi_fi_ok {
					return nil, false
				}
				init_for_iter = init_fi
			}
		}
	}
	iter_ref := false
	if peek_kind(p) == .Amp && peek_next_kind(p) == .Ident {
		skip(p)
		iter_ref = true
	}
	if peek_kind(p) == .Ident {
		iter_form := 0 // 1 = `v in`, 2 = `v, i in`
		if peek_next_kind(p) == .Kw_In {
			iter_form = 1
		} else if peek_next_kind(p) == .Comma && p.at + 3 < len(p.tokens) &&
			p.tokens[p.at + 2].kind == .Ident &&
			p.tokens[p.at + 3].kind == .Kw_In {
			iter_form = 2
		} else if peek_next_kind(p) == .Comma && p.at + 4 < len(p.tokens) &&
			p.tokens[p.at + 2].kind == .Amp &&
			p.tokens[p.at + 3].kind == .Ident &&
			p.tokens[p.at + 4].kind == .Kw_In {
			iter_form = 2
		}

		if iter_form != 0 {
			first_tok := advance(p)
			second_tok: lexer.Token
			iter_ref2 := false
			if iter_form == 2 {
				advance(p) // ','
				if peek_kind(p) == .Amp {
					skip(p)
					iter_ref2 = true
				}
				second_tok = advance(p)
			}
			advance(p) // 'in'
			iter_expr, iter_ok := parse_condition(p, file)
			if !iter_ok {
				return nil, false
			}

			if peek_kind(p) == .Dot_Dot {
				skip(p)
				inclusive := false
				if peek_kind(p) == .Lt {
					skip(p)
				} else if peek_kind(p) == .Assign {
					skip(p)
					inclusive = true
				} else {
					fail(p, peek(p)^, "expected '..<' or '..=' in range loop")
					ast.destroy_expr(iter_expr)
					return nil, false
				}
				sup := p.suppress_struct_literal
				p.suppress_struct_literal = true
				end_expr, end_ok := parse_expr(p, file)
				p.suppress_struct_literal = sup
				if !end_ok {
					ast.destroy_expr(iter_expr)
					return nil, false
				}
				body, body_ok := parse_body_or_do(p, file, for_pos, "the for statement")
				if !body_ok {
					ast.destroy_expr(iter_expr)
					ast.destroy_expr(end_expr)
					return nil, false
				}

				// Lower to a block containing an end-bound temp and a regular for loop.
				p.range_counter += 1
				name_tok := first_tok
				var_name := text_of(file, name_tok)
				// `for v, i in a..<b` binds the range value and its 0-based
				// index; the index is a second counter advanced by the loop's
				// post statement (so `continue` still advances it).
				idx_name := ""
				if iter_form == 2 {
					second_name := text_of(file, second_tok)
					if second_name != "_" && second_name != var_name {
						idx_name = second_name
					}
				}
				if var_name == "_" {
					var_name = fmt.aprintf("__range_var_%d", p.range_counter)
					if idx_name == var_name {
						idx_name = ""
					}
				}
				end_name := fmt.aprintf("__range_end_%d", p.range_counter)

				// i := 0 (range index counter for `for v, i in ...`)
				idx_decl: ^ast.Stmt = nil
				if idx_name != "" {
					idx_decl = new_stmt(p, .Var_Decl, int(second_tok.pos))
					idx_decl.name = idx_name
					idx_decl.name_pos = int(second_tok.pos)
					idx_decl.expr = make_int_lit_expr(p, 0, int(second_tok.pos))
				}

				// __range_end := end_expr
				end_decl := new_stmt(p, .Var_Decl, int(name_tok.pos))
				end_decl.name = end_name
				end_decl.name_pos = int(name_tok.pos)
				end_decl.expr = end_expr

				// i := start_expr
				loop_init := new_stmt(p, .Var_Decl, int(name_tok.pos))
				loop_init.name = var_name
				loop_init.name_pos = int(name_tok.pos)
				loop_init.expr = iter_expr

				// i < / <= __range_end
				cond := alloc_expr(p)
				cond.kind = .Binary
				cond.pos = int(name_tok.pos)
				cond.binary_op = .Le if inclusive else .Lt
				cond.left = make_ident_expr(p, var_name, int(name_tok.pos))
				cond.right = make_ident_expr(p, end_name, int(name_tok.pos))

				// i += 1, or `v, idx = v + 1, idx + 1` when an index is bound.
				post := new_stmt(p, .Assign, int(name_tok.pos))
				if idx_name != "" {
					post.lhs_list = make([]^ast.Expr, 2)
					post.lhs_list[0] = make_ident_expr(p, var_name, int(name_tok.pos))
					post.lhs_list[1] = make_ident_expr(p, idx_name, int(second_tok.pos))
					post.exprs = make([]^ast.Expr, 2)
					inc_v := alloc_expr(p)
					inc_v.kind = .Binary
					inc_v.binary_op = .Add
					inc_v.pos = int(name_tok.pos)
					inc_v.left = make_ident_expr(p, var_name, int(name_tok.pos))
					inc_v.right = make_int_lit_expr(p, 1, int(name_tok.pos))
					post.exprs[0] = inc_v
					inc_i := alloc_expr(p)
					inc_i.kind = .Binary
					inc_i.binary_op = .Add
					inc_i.pos = int(second_tok.pos)
					inc_i.left = make_ident_expr(p, idx_name, int(second_tok.pos))
					inc_i.right = make_int_lit_expr(p, 1, int(second_tok.pos))
					post.exprs[1] = inc_i
				} else {
					post.assign_op = .Add
					post.lhs = make_ident_expr(p, var_name, int(name_tok.pos))
					post.expr = make_int_lit_expr(p, 1, int(name_tok.pos))
				}

				loop := new_stmt(p, .For, int(name_tok.pos))
				loop.init = loop_init
				loop.cond = cond
				loop.post = post
				loop.body = body

				block := new_stmt(p, .Block, int(name_tok.pos))
				base_count := 2
				if idx_decl != nil { base_count += 1 }
				if init_for_iter != nil { base_count += 1 }
				bl := make([]^ast.Stmt, base_count)
				bl_off := 0
				if init_for_iter != nil { bl[0] = init_for_iter; bl_off = 1 }
				if idx_decl != nil { bl[bl_off] = idx_decl; bl_off += 1 }
				bl[bl_off] = end_decl
				bl[bl_off + 1] = loop
				block.body = bl
				return block, true
			}

			if peek_kind(p) != .LBrace && !peek_do(p, file) {
				fail(p, peek(p)^, "expected '..<', '..=', '{', or 'do' after loop expression")
				ast.destroy_expr(iter_expr)
				return nil, false
			}
			body, body_ok := parse_body_or_do(p, file, for_pos, "the for statement")
			if !body_ok {
				ast.destroy_expr(iter_expr)
				return nil, false
			}

			iter_stmt := new_stmt(p, .For_Iter, int(first_tok.pos))
			iter_stmt.init = init_for_iter
			iter_stmt.iter_ref = iter_ref
			iter_stmt.iter_ref2 = iter_ref2
			iter_stmt.reverse = reverse_flag
			iter_stmt.expr = iter_expr
			iter_stmt.body = body
			if iter_form == 2 {
				names := make([]string, 2)
				positions := make([]int, 2)
				names[0] = text_of(file, first_tok)
				positions[0] = int(first_tok.pos)
				names[1] = text_of(file, second_tok)
				positions[1] = int(second_tok.pos)
				iter_stmt.names = names
				iter_stmt.name_positions = positions
			} else {
				names := make([]string, 1)
				positions := make([]int, 1)
				names[0] = text_of(file, first_tok)
				positions[0] = int(first_tok.pos)
				iter_stmt.names = names
				iter_stmt.name_positions = positions
			}
			return iter_stmt, true
		}
	}

	// C-style header: for init; cond; post { ... }
	if for_header_has_semicolon(p, file) {
		if peek_kind(p) != .Semicolon {
			init_stmt: ^ast.Stmt
			init_ok: bool
			if is_local_decl_start(p) {
				init_stmt, init_ok = parse_local_decl(p, file)
			} else {
				init_stmt, init_ok = parse_assign_or_expr(p, file)
			}
			if !init_ok {
				return nil, false
			}
			s.init = init_stmt
		}
		if semi_ok := expect_ok(p, .Semicolon); !semi_ok {
			return nil, false
		}
		if peek_kind(p) != .Semicolon {
			cond, cond_ok := parse_condition(p, file)
			if !cond_ok {
				return nil, false
			}
			s.cond = cond
		}
		if semi_ok := expect_ok(p, .Semicolon); !semi_ok {
			return nil, false
		}
		if peek_kind(p) != .LBrace && !peek_do(p, file) {
			saved_suppress := p.suppress_struct_literal
			p.suppress_struct_literal = true
			post, post_ok := parse_assign_or_expr(p, file)
			p.suppress_struct_literal = saved_suppress
			if !post_ok {
				return nil, false
			}
			s.post = post
		}
		body, body_ok := parse_body_or_do(p, file, for_pos, "the for statement")
		if !body_ok {
			return nil, false
		}
		s.body = body
		return s, true
	}

	// Condition loop: for cond { ... } / for cond do ...
	cond, cond_ok := parse_condition(p, file)
	if !cond_ok {
		return nil, false
	}
	s.cond = cond
	body, body_ok := parse_body_or_do(p, file, for_pos, "the for statement")
	if !body_ok {
		return nil, false
	}
	s.body = body
	return s, true
}

@(private)
parse_expr :: proc(p: ^Parser, file: ^source.File) -> (^ast.Expr, bool) {
	return parse_binary(p, file, 1)
}

@(private)
parse_expr_nested :: proc(p: ^Parser, file: ^source.File) -> (^ast.Expr, bool) {
	old := p.suppress_struct_literal
	p.suppress_struct_literal = false
	expr, expr_ok := parse_expr(p, file)
	p.suppress_struct_literal = old
	return expr, expr_ok
}

@(private)
parse_condition :: proc(p: ^Parser, file: ^source.File) -> (^ast.Expr, bool) {
	old := p.suppress_struct_literal
	p.suppress_struct_literal = true
	expr, expr_ok := parse_expr(p, file)
	p.suppress_struct_literal = old
	return expr, expr_ok
}

@(private)
parse_binary :: proc(p: ^Parser, file: ^source.File, min_prec: int) -> (^ast.Expr, bool) {
	left, left_ok := parse_unary(p, file)
	if !left_ok {
		return nil, false
	}

	tok: lexer.Token
	for {
		tok = peek(p)^
		#partial switch tok.kind {
		case .RParen, .Comma, .RBrace, .Semicolon, .Colon, .LBrace, .EOF:
			// Fast reject of the most common expression terminators without
			// paying the is_binary_op call (nothing is inlined by odinc).
			return left, true
		}
		op, prec, is_bin := is_binary_op(tok.kind)
		if !is_bin || prec < min_prec {
			break
		}
		skip(p)
		right, right_ok := parse_binary(p, file, prec + 1)
		if !right_ok {
			ast.destroy_expr(left)
			return nil, false
		}

		node := alloc_expr(p)
				node.kind = .Binary
		node.pos = int(tok.pos)
		node.binary_op = op
		node.left = left
		node.right = right
		left = node
	}
	if min_prec == 1 && tok.kind == .Kw_When && p.at > 0 && p.tokens[p.at].line == p.tokens[p.at - 1].line {
		when_tok := advance(p)
		cond_expr, cond_ok := parse_condition(p, file)
		if !cond_ok {
			return nil, false
		}
		if else_ok := expect_ok(p, .Kw_Else); !else_ok {
			ast.destroy_expr(cond_expr)
			return nil, false
		}
		else_expr, else_ok := parse_expr(p, file)
		if !else_ok {
			ast.destroy_expr(cond_expr)
			return nil, false
		}
		node := alloc_expr(p)
				node.kind = .Ternary
		node.pos = int(when_tok.pos)
		node.left = cond_expr
		node.right = left
		node.low = else_expr
		return node, true
	}

	if min_prec == 1 && tok.kind == .Kw_If && p.at > 0 && p.tokens[p.at].line == p.tokens[p.at - 1].line {
		if_tok := advance(p)
		cond_expr, cond_ok := parse_condition(p, file)
		if !cond_ok {
			return nil, false
		}
		if else_ok := expect_ok(p, .Kw_Else); !else_ok {
			ast.destroy_expr(cond_expr)
			return nil, false
		}
		else_expr, else_ok := parse_expr(p, file)
		if !else_ok {
			ast.destroy_expr(cond_expr)
			return nil, false
		}
		node := alloc_expr(p)
				node.kind = .Ternary
		node.pos = int(if_tok.pos)
		node.left = cond_expr
		node.right = left
		node.low = else_expr
		return node, true
	}

	if min_prec == 1 && tok.kind == .Question {
		q_tok := advance(p)
		then_expr, then_ok := parse_expr(p, file)
		if !then_ok {
			return nil, false
		}
		if colon_ok := expect_ok(p, .Colon); !colon_ok {
			ast.destroy_expr(then_expr)
			return nil, false
		}
		else_expr, else_ok := parse_expr(p, file)
		if !else_ok {
			ast.destroy_expr(then_expr)
			return nil, false
		}
		node := alloc_expr(p)
				node.kind = .Ternary
		node.pos = int(q_tok.pos)
		node.left = left
		node.right = then_expr
		node.low = else_expr
		return node, true
	}

	return left, true
}

@(private)
parse_unary_no_postfix :: proc(p: ^Parser, file: ^source.File) -> (^ast.Expr, bool) {
	tok := peek(p)
	if tok.kind == .Minus && p.at + 2 < len(p.tokens) && p.tokens[p.at + 1].kind == .Minus && p.tokens[p.at + 2].kind == .Minus {
		skip(p)
		skip(p)
		skip(p)
		node := alloc_expr(p)
				node.kind = .Uninitialized
		node.pos = int(tok.pos)
		return node, true
	}

	if tok.kind == .Minus || tok.kind == .Bang || tok.kind == .Tilde || tok.kind == .Amp || tok.kind == .Star {
		skip(p)
		operand, operand_ok := parse_unary_no_postfix(p, file)
		if !operand_ok {
			return nil, false
		}
		node := alloc_expr(p)
		#partial switch tok.kind {
		case .Minus:
						node.kind = .Unary
			node.pos = int(tok.pos)
			node.unary_op = .Neg
			node.left = operand
		case .Bang:
						node.kind = .Unary
			node.pos = int(tok.pos)
			node.unary_op = .Not
			node.left = operand
		case .Tilde:
						node.kind = .Unary
			node.pos = int(tok.pos)
			node.unary_op = .Complement
			node.left = operand
		case .Amp:
						node.kind = .Address_Of
			node.pos = int(tok.pos)
			node.left = operand
		case .Star:
						node.kind = .Deref
			node.pos = int(tok.pos)
			node.left = operand
		case:
		}
		return node, true
	}
	return parse_primary(p, file)
}

@(private)
parse_unary :: proc(p: ^Parser, file: ^source.File) -> (^ast.Expr, bool) #no_bounds_check {
	tok := peek(p)
	if tok.kind == .Minus && p.at + 2 < len(p.tokens) && p.tokens[p.at + 1].kind == .Minus && p.tokens[p.at + 2].kind == .Minus {
		skip(p)
		skip(p)
		skip(p)
		node := alloc_expr(p)
				node.kind = .Uninitialized
		node.pos = int(tok.pos)
		return node, true
	}

	if tok.kind == .Plus {
		skip(p)
		return parse_unary(p, file)
	}
	if tok.kind == .Minus || tok.kind == .Bang {
		skip(p)
		operand, operand_ok := parse_unary(p, file)
		if !operand_ok {
			return nil, false
		}
		node := alloc_expr(p)
		if tok.kind == .Minus {
						node.kind = .Unary
			node.pos = int(tok.pos)
			node.unary_op = .Neg
			node.left = operand
		} else {
						node.kind = .Unary
			node.pos = int(tok.pos)
			node.unary_op = .Not
			node.left = operand
		}
		return node, true
	}
	if tok.kind == .Tilde {
		skip(p)
		operand, operand_ok := parse_unary(p, file)
		if !operand_ok {
			return nil, false
		}
		node := alloc_expr(p)
				node.kind = .Unary
		node.pos = int(tok.pos)
		node.unary_op = .Complement
		node.left = operand
		return node, true
	}
	if tok.kind == .Amp {
		skip(p)
		operand, operand_ok := parse_unary(p, file)
		if !operand_ok {
			return nil, false
		}
		node := alloc_expr(p)
				node.kind = .Address_Of
		node.pos = int(tok.pos)
		node.left = operand
		return node, true
	}
	if tok.kind == .Star {
		skip(p)
		operand, operand_ok := parse_unary(p, file)
		if !operand_ok {
			return nil, false
		}
		node := alloc_expr(p)
				node.kind = .Deref
		node.pos = int(tok.pos)
		node.left = operand
		return node, true
	}
	return parse_postfix(p, file)
}

@(private)
parse_intrinsic_call_args :: proc(p: ^Parser, file: ^source.File, is_offset: bool, is_transmute: bool) -> ([]^ast.Expr, []string, bool) {
	if open_ok := expect_ok(p, .LParen); !open_ok {
		return nil, nil, false
	}
	args := make([dynamic]^ast.Expr, 0, 2)
	names := make([dynamic]string, 0, 2)
	if peek_kind(p) != .RParen {
		first_kind := peek_kind(p)
		if first_kind == .Ident || first_kind == .Caret || first_kind == .LBracket || first_kind == .Kw_Proc || first_kind == .Hash {
			saved_at := p.at
			saved_failed := p.failed
			saved_diags := len(p.diags.items)
			te, te_ok := parse_type_expr(p, file)
			looks_like_expr := false
			if te_ok {
				#partial switch peek_kind(p) {
				case .LBracket, .LParen, .Dot, .LBrace, .Caret, .Amp, .Minus, .Bang, .Tilde:
					looks_like_expr = true
				}
			}
			if !te_ok || looks_like_expr {
				p.at = saved_at
				p.failed = saved_failed
				resize(&p.diags.items, saved_diags)
				first2, first2_ok := parse_expr_nested(p, file)
				if !first2_ok {
					delete(args)
					return nil, nil, false
				}
				append_fast(&args, first2)
				append_fast(&names, "")
			} else {
			if !te_ok {
				delete(args)
				return nil, nil, false
			}
			type_node := alloc_expr(p)
			type_node.kind = .Int_Literal
			type_node.pos = te.pos
			type_node.type_expr = te
			append_fast(&args, type_node)
			append_fast(&names, "")
			}
		} else {
			first, first_ok := parse_expr_nested(p, file)
			if !first_ok {
				delete(args)
				return nil, nil, false
			}
			append_fast(&args, first)
			append_fast(&names, "")
		}
		// Parse any remaining comma-separated expression arguments. Semantic
		// checking reports arity errors for intrinsics.
		for peek_kind(p) == .Comma {
			skip(p)
			if peek_kind(p) == .RParen {
				break
			}
			arg_name2: string = ""
			if peek_kind(p) == .Ident && peek_next_kind(p) == .Assign {
				arg_name2 = text_of(file, advance(p))
				advance(p) // '='
			}
			arg, arg_ok := parse_expr_nested(p, file)
			if !arg_ok {
				for a in args {
					ast.destroy_expr(a)
				}
				delete(args)
				return nil, nil, false
			}
			append_fast(&args, arg)
			append_fast(&names, arg_name2)
		}
		if is_transmute && len(args) == 1 && peek_kind(p) == .RParen {
			advance(p) // ')' after the type: transmute(T)operand form
			operand, operand_ok := parse_unary(p, file)
			if !operand_ok {
				for a in args {
					ast.destroy_expr(a)
				}
				delete(args)
				return nil, nil, false
			}
			append_fast(&args, operand)
			append_fast(&names, "")
			return args[:], names[:], true
		}
	}
	if close_ok := expect_ok(p, .RParen); !close_ok {
		for a in args {
			ast.destroy_expr(a)
		}
		delete(args)
		return nil, nil, false
	}
	return args[:], names[:], true
}

@(private)
parse_call_args :: proc(p: ^Parser, file: ^source.File) -> ([]^ast.Expr, []string, bool) {
	if open_ok := expect_ok(p, .LParen); !open_ok {
		return nil, nil, false
	}
	args := make([dynamic]^ast.Expr, 0, 4)
	// Named arguments are rare: the parallel name list stays nil until the
	// first one appears, then it is backfilled to stay aligned with args.
	names: [dynamic]string
	if peek_kind(p) != .RParen {
		for {
			arg_name: string = ""
			if peek_kind(p) == .Dot_Dot {
				dot_tok := advance(p)
				spread_inner, spread_ok := parse_expr_nested(p, file)
				if !spread_ok {
					for a in args {
						ast.destroy_expr(a)
					}
					delete(args)
					return nil, nil, false
				}
				spread_node := alloc_expr(p)
								spread_node.kind = .Spread
				spread_node.pos = int(dot_tok.pos)
				spread_node.left = spread_inner
				append_fast(&args, spread_node)
				if arg_name != "" {
					if names == nil {
						names = make([dynamic]string, len(args) - 1)
					}
					append_fast(&names, arg_name)
				} else if names != nil {
					append_fast(&names, "")
				}
				if peek_kind(p) == .Comma {
					skip(p)
					if peek_kind(p) == .RParen {
						break
					}
					continue
				}
				break
			}
			if peek_kind(p) == .Ident && peek_next_kind(p) == .Assign {
				arg_name = text_of(file, advance(p))
				advance(p) // '='
			}
			arg, arg_ok := parse_expr_nested(p, file)
			if !arg_ok {
				for a in args {
					ast.destroy_expr(a)
				}
				delete(args)
				return nil, nil, false
			}
			append_fast(&args, arg)
			if arg_name != "" {
				if names == nil {
					names = make([dynamic]string, len(args) - 1)
				}
				append_fast(&names, arg_name)
			} else if names != nil {
				append_fast(&names, "")
			}

			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RParen {
					break
				}
				continue
			}
			break
		}
	}
	if close_ok := expect_ok(p, .RParen); !close_ok {
		for a in args {
			ast.destroy_expr(a)
		}
		delete(args)
		return nil, nil, false
	}
	return args[:], names[:], true
}

@(private)
clone_expr_deep :: proc(p: ^Parser, e: ^ast.Expr) -> ^ast.Expr {
	if e == nil {
		return nil
	}
	out := alloc_expr(p)
	out^ = e^
	if e.kind == .String_Literal && e.string_bytes != nil {
		out.string_bytes = make([]u8, len(e.string_bytes))
		copy(out.string_bytes, e.string_bytes)
	}
	if e.args != nil {
		out.args = make([]^ast.Expr, len(e.args))
		for a, i in e.args {
			out.args[i] = clone_expr_deep(p, a)
		}
	}
	if e.arg_names != nil {
		out.arg_names = make([]string, len(e.arg_names))
		copy(out.arg_names, e.arg_names)
	}
	out.left = clone_expr_deep(p, e.left)
	out.right = clone_expr_deep(p, e.right)
	out.low = clone_expr_deep(p, e.low)
	out.high = clone_expr_deep(p, e.high)
	return out
}

@(private)
parse_postfix :: proc(p: ^Parser, file: ^source.File) -> (^ast.Expr, bool) #no_bounds_check {
	base, base_ok := parse_primary(p, file)
	if !base_ok {
		return nil, false
	}
	for {
		tok := peek(p)
		if p.at > 0 && tok.line != p.tokens[p.at - 1].line {
			break
		}
		if tok.kind == .LBrace && base.kind == .Call && !p.suppress_struct_literal && ((base.left != nil && (base.left.kind == .Ident || base.left.kind == .Field)) || base.name != "") {
			// Generic compound literal: Type(args){...}
			callee_c := base.left
			te_c := new_type_expr(p, .Named, base.pos)
			if callee_c != nil {
				if callee_c.kind == .Field && callee_c.left != nil && callee_c.left.kind == .Ident {
					te_c.pkg = callee_c.left.name
					te_c.name = callee_c.name
				} else if callee_c.kind == .Ident {
					te_c.name = callee_c.name
				}
			} else {
				te_c.name = base.name
			}
			te_c.type_args = make([]^ast.Type_Expr, len(base.args))
			for arg_c, i_c in base.args {
				if arg_c.type_expr != nil {
					te_c.type_args[i_c] = arg_c.type_expr
				} else if arg_c.kind == .Ident {
					sub_c := new_type_expr(p, .Named, arg_c.pos)
					sub_c.name = arg_c.name
					te_c.type_args[i_c] = sub_c
				} else {
					sub_c := new_type_expr(p, .Expr_Arg, arg_c.pos)
					sub_c.const_expr = arg_c
					te_c.type_args[i_c] = sub_c
				}
			}
			fields_c, names_c, keys_c, fields_ok_c := parse_struct_literal_fields(p, file)
			if !fields_ok_c {
				return nil, false
			}
			node_c := alloc_expr(p)
			node_c.kind = .Struct_Literal
			node_c.pos = callee_c.pos if callee_c != nil else base.pos
			node_c.name = te_c.name
			node_c.type_expr = te_c
			node_c.args = fields_c
			node_c.arg_names = names_c
			node_c.key_exprs = keys_c
			base = node_c
			continue
		}
		if tok.kind == .Caret {
			skip(p)
			node := alloc_expr(p)
						node.kind = .Deref
			node.pos = int(tok.pos)
			node.left = base
			base = node
			continue
		}
		if tok^.kind == .Ident {
			word := text_of(file, tok^)
			if len(word) >= 3 && word[0] == 'o' && word[1] == 'r' && word[2] == '_' {
				switch word {
				case "or_return":
					skip(p)
					node := alloc_expr(p)
					node.kind = .Or_Return
					node.pos = int(tok.pos)
					node.left = base
					base = node
					continue
				case "or_break":
					skip(p)
					node := alloc_expr(p)
					node.kind = .Or_Break
					node.pos = int(tok.pos)
					node.left = base
					if peek_kind(p) == .Ident {
						if peek(p).line == tok.line {
							node.name = text_of(file, advance(p))
						}
					}
					base = node
					continue
				case "or_continue":
					skip(p)
					node := alloc_expr(p)
					node.kind = .Or_Continue
					node.pos = int(tok.pos)
					node.left = base
					if peek_kind(p) == .Ident {
						if peek(p).line == tok.line {
							node.name = text_of(file, advance(p))
						}
					}
					base = node
					continue
				case "or_else":
					skip(p)
					fallback, fallback_ok := parse_unary(p, file)
					if !fallback_ok {
						ast.destroy_expr(base)
						return nil, false
					}
					node := alloc_expr(p)
					node.kind = .Or_Else
					node.pos = int(tok.pos)
					node.left = base
					node.right = fallback
					base = node
					continue
				}
			}
		}
		if tok.kind == .Arrow {
			skip(p)
			field_tok2, field_ok2 := expect(p, .Ident)
			if !field_ok2 {
				ast.destroy_expr(base)
				return nil, false
			}
			node := alloc_expr(p)
						node.kind = .Field
			node.pos = int(tok.pos)
			node.name = text_of(file, field_tok2)
			node.left = base
			if peek_kind(p) == .LParen {
				cargs, cnames, cargs_ok := parse_call_args(p, file)
				if !cargs_ok {
					ast.destroy_expr(base)
					return nil, false
				}
				new_args := make([]^ast.Expr, 1 + len(cargs))
				new_args[0] = clone_expr_deep(p, base)
				copy(new_args[1:], cargs)
				new_names := make([]string, 1 + len(cnames))
				copy(new_names[1:], cnames)
				call_node := alloc_expr(p)
								call_node.kind = .Call
				call_node.pos = int(tok.pos)
				call_node.left = node
				call_node.args = new_args
				call_node.arg_names = new_names
				call_node.arrow_call = true
				base = call_node
				continue
			}
			base = node
			continue
		}
		if tok.kind == .Dot {
			skip(p)
			if peek_kind(p) == .Question {
				skip(p)
				node := alloc_expr(p)
								node.kind = .Type_Assert
				node.pos = int(tok.pos)
				node.left = base
				base = node
				continue
			}
			if peek_kind(p) == .LParen {
				skip(p)
				if peek_kind(p) == .Ident && text_of(file, peek(p)^) == "type" && peek_next_kind(p) == .RParen {
					skip(p)
					skip(p)
					node := alloc_expr(p)
										node.kind = .Type_Assert
					node.pos = int(tok.pos)
					node.left = base
					node.type_switch = true
					base = node
					continue
				}
				te, te_ok := parse_type_expr(p, file)
				if !te_ok {
					ast.destroy_expr(base)
					return nil, false
				}
				if close_ok := expect_ok(p, .RParen); !close_ok {
					ast.destroy_expr(base)
					return nil, false
				}
				node := alloc_expr(p)
								node.kind = .Type_Assert
				node.pos = int(tok.pos)
				node.left = base
				node.type_expr = te
				base = node
				continue
			}
			field_tok: lexer.Token
			field_ok := false
			if peek_kind(p) == .Ident {
				field_tok, field_ok = expect(p, .Ident)
			} else {
				#partial switch peek_kind(p) {
				case .Kw_Proc, .Kw_Struct, .Kw_Enum, .Kw_Union, .Kw_In, .Kw_For, .Kw_If, .Kw_Else, .Kw_Return, .Kw_Break, .Kw_Continue, .Kw_Using, .Kw_When, .Kw_Switch, .Kw_Case, .Kw_Defer, .Kw_Distinct:
					field_tok = advance(p)
					field_ok = true
				}
			}
			if !field_ok {
				ast.destroy_expr(base)
				return nil, false
			}
			node := alloc_expr(p)
						node.kind = .Field
			node.pos = int(tok.pos)
			node.name = text_of(file, field_tok)
			node.left = base
			base = node
			continue
		}
		if base.kind == .Field && base.left != nil && base.left.kind == .Ident {
			if tok.kind == .LBrace && !p.suppress_struct_literal {
				pkg_name := base.left.name
				// NOTE: base.left is allocated from the parser's expression
				// arena; it must not be freed individually here (doing so
				// corrupted the heap).
				base.left = nil
				base.kind = .Struct_Literal
				base.pkg = pkg_name
				args, arg_names, key_exprs, args_ok := parse_struct_literal_fields(p, file)
				if !args_ok {
					ast.destroy_expr(base)
					return nil, false
				}
				base.args = args
				base.arg_names = arg_names
				base.key_exprs = key_exprs
				continue
			}
		}
		if tok.kind == .LParen {
			args: []^ast.Expr
			arg_names: []string = nil
			args_ok := false
			// Package-qualified calls (e.g. types.size_of(tt, id)) are ordinary
			// calls; only unqualified builtin names use intrinsic argument parsing.
			args, arg_names, args_ok = parse_call_args(p, file)
			if !args_ok {
				ast.destroy_expr(base)
				return nil, false
			}
			node := alloc_expr(p)
						node.kind = .Call
			node.pos = int(tok.pos)
			node.left = base
			node.args = args
			node.arg_names = arg_names
			call_line, call_col := loc_from_tok(file, tok^)
			cl := alloc_call_loc(p)
			cl.file = file.path
			cl.line = call_line
			cl.col = call_col
			cl.proc_name = p.cur_proc_name
			node.call_loc = cl
			base = node
			continue
		}
		if tok.kind == .LBracket {
			skip(p)
			low: ^ast.Expr = nil
			high: ^ast.Expr = nil
			if peek_kind(p) != .Colon {
				first, first_ok := parse_expr_nested(p, file)
				if !first_ok {
					ast.destroy_expr(base)
					return nil, false
				}
				if peek_kind(p) == .Comma {
						skip(p)
						second_idx, second_ok := parse_expr_nested(p, file)
						if !second_ok {
							ast.destroy_expr(base)
							ast.destroy_expr(first)
							return nil, false
						}
						if close_ok := expect_ok(p, .RBracket); !close_ok {
							ast.destroy_expr(base)
							ast.destroy_expr(first)
							ast.destroy_expr(second_idx)
							return nil, false
						}
						node := alloc_expr(p)
						node.kind = .Index
						node.pos = int(tok.pos)
						node.left = base
						node.right = first
						node.args = make([]^ast.Expr, 1)
						node.args[0] = second_idx
						base = node
						continue
					}
				if peek_kind(p) != .Colon {
					if close_ok := expect_ok(p, .RBracket); !close_ok {
						ast.destroy_expr(base)
						ast.destroy_expr(first)
						return nil, false
					}
					node := alloc_expr(p)
										node.kind = .Index
					node.pos = int(tok.pos)
					node.left = base
					node.right = first
					base = node
					continue
				}
				low = first
			}
			if colon_ok := expect_ok(p, .Colon); !colon_ok {
				ast.destroy_expr(base)
				ast.destroy_expr(low)
				return nil, false
			}
			if peek_kind(p) != .RBracket {
				high_expr, high_ok := parse_expr_nested(p, file)
				if !high_ok {
					ast.destroy_expr(base)
					ast.destroy_expr(low)
					return nil, false
				}
				high = high_expr
			}
			if close_ok := expect_ok(p, .RBracket); !close_ok {
				ast.destroy_expr(base)
				ast.destroy_expr(low)
				ast.destroy_expr(high)
				return nil, false
			}
			node := alloc_expr(p)
						node.kind = .Slice_Expr
			node.pos = int(tok.pos)
			node.left = base
			node.low = low
			node.high = high
			base = node
			continue
		}
		break
	}
	return base, true
}

@(private)
cleanup_struct_literal_fields :: proc(args: ^[dynamic]^ast.Expr, arg_names: ^[dynamic]string, key_exprs: ^[dynamic]^ast.Expr) {
	for a in args^ {
		ast.destroy_expr(a)
	}
	for k in key_exprs^ {
		if k != nil {
			ast.destroy_expr(k)
		}
	}
	delete(args^)
	delete(arg_names^)
	delete(key_exprs^)
}

@(private)
parse_struct_literal_fields :: proc(p: ^Parser, file: ^source.File) -> ([]^ast.Expr, []string, []^ast.Expr, bool) {
	if lb_ok := expect_ok(p, .LBrace); !lb_ok {
		return nil, nil, nil, false
	}
	args := make([dynamic]^ast.Expr, 0, 4)
	// Names and keys are only kept when the literal has keyed fields:
	// positional entries are backfilled when the first keyed field appears.
	arg_names: [dynamic]string
	key_exprs: [dynamic]^ast.Expr
	keyed_seen := false
	positional_seen := false
	has_expr_key := false
	n_positional := 0
	if peek_kind(p) != .RBrace {
		for {
			entry_tok := peek(p)
			if entry_tok.kind == .Ident && peek_next_kind(p) == .Assign {
				// Named fields may follow positional fields (`T{1, b = 2}`).
				if !keyed_seen {
					for _ in 0 ..< n_positional {
						append_fast(&arg_names, "")
						append_fast(&key_exprs, nil)
					}
				}
				keyed_seen = true
				key_tok := advance(p)
				advance(p) // '='
				arg, arg_ok := parse_expr_nested(p, file)
				if !arg_ok {
					cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
					return nil, nil, nil, false
				}
				append_fast(&args, arg)
				append_fast(&arg_names, text_of(file, key_tok))
				append_fast(&key_exprs, nil)
			} else {
				first, first_ok := parse_expr_nested(p, file)
				if !first_ok {
					cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
					return nil, nil, nil, false
				}
				if peek_kind(p) == .Dot_Dot {
					// Range designator: lo..<hi = value (or lo..=hi).
					if positional_seen {
						fail(p, peek(p)^, "cannot mix keyed and positional fields in struct literal")
						ast.destroy_expr(first)
						cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
						return nil, nil, nil, false
					}
					op_pos := int(peek(p)^.pos)
					skip(p) // '..'
					inclusive := false
					if peek_kind(p) == .Lt {
						skip(p)
					} else if peek_kind(p) == .Assign {
						skip(p)
						inclusive = true
					} else {
						fail(p, peek(p)^, "expected '..<' or '..=' in literal range")
						ast.destroy_expr(first)
						cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
						return nil, nil, nil, false
					}
					bound, bound_ok := parse_expr_nested(p, file)
					if !bound_ok {
						ast.destroy_expr(first)
						cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
						return nil, nil, nil, false
					}
					if assign_ok := expect_ok(p, .Assign); !assign_ok {
						ast.destroy_expr(first)
						ast.destroy_expr(bound)
						cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
						return nil, nil, nil, false
					}
					arg, arg_ok := parse_expr_nested(p, file)
					if !arg_ok {
						ast.destroy_expr(first)
						ast.destroy_expr(bound)
						cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
						return nil, nil, nil, false
					}
					range_node := alloc_expr(p)
					range_node.kind = .Range_Expr
					range_node.pos = first.pos
					range_node.op_pos = op_pos
					range_node.left = first
					range_node.right = bound
					range_node.assert_ok = inclusive
					keyed_seen = true
					has_expr_key = true
					append(&args, arg)
					append(&arg_names, "")
					append(&key_exprs, range_node)
				} else if peek_kind(p) == .Assign {
					if positional_seen {
						fail(p, peek(p)^, "cannot mix keyed and positional fields in struct literal")
						ast.destroy_expr(first)
						cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
						return nil, nil, nil, false
					}
					keyed_seen = true
					has_expr_key = true
					advance(p) // '='
					arg, arg_ok := parse_expr_nested(p, file)
					if !arg_ok {
						ast.destroy_expr(first)
						cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
						return nil, nil, nil, false
					}
					append_fast(&args, arg)
					append_fast(&arg_names, "")
					append_fast(&key_exprs, first)
				} else {
					if keyed_seen {
						fail(p, entry_tok^, "cannot mix keyed and positional fields in struct literal")
						ast.destroy_expr(first)
						cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
						return nil, nil, nil, false
					}
					positional_seen = true
					append_fast(&args, first)
					n_positional += 1
				}
			}
			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RBrace {
					break
				}
				continue
			}
			break
		}
	}
	if rb_ok := expect_ok(p, .RBrace); !rb_ok {
		cleanup_struct_literal_fields(&args, &arg_names, &key_exprs)
		return nil, nil, nil, false
	}
	if !keyed_seen {
		return args[:], nil, nil, true
	}
	if !has_expr_key {
		delete(key_exprs)
		return args[:], arg_names[:], nil, true
	}
	return args[:], arg_names[:], key_exprs[:], true
}

// Whether array-literal designators must stay symbolic for the checker's
// key diagnostics. Slice, dynamic, matrix and #soa literals are placed by the
// positional path, so they keep the old slot compaction.
@(private)
array_lit_keep_keys :: proc(te: ^ast.Type_Expr) -> bool {
	if te == nil {
		return true
	}
	#partial switch te.kind {
	case .Slice, .Dynamic, .Matrix:
		return false
	case .Array:
		return te.soa_kind == 0
	}
	return true
}

@(private)
parse_array_literal_args :: proc(p: ^Parser, file: ^source.File, keep_keys := true) -> ([]^ast.Expr, []^ast.Expr, bool, bool) {
	if lb_ok := expect_ok(p, .LBrace); !lb_ok {
		return nil, nil, false, false
	}
	args := make([dynamic]^ast.Expr, 0, 8)
	key_exprs := make([dynamic]^ast.Expr, 0, 8)
	has_keys := false
	has_positional := false
	has_symbolic := false
	fail_cleanup := proc(p2: ^Parser, args2: ^[dynamic]^ast.Expr, keys2: ^[dynamic]^ast.Expr) {
		for a in args2^ {
			if a != nil {
				ast.destroy_expr(a)
			}
		}
		for k in keys2^ {
			if k != nil {
				ast.destroy_expr(k)
			}
		}
		delete(args2^)
		delete(keys2^)
	}
	if peek_kind(p) != .RBrace {
		for {
			first, first_ok := parse_expr_nested(p, file)
			if !first_ok {
				fail_cleanup(p, &args, &key_exprs)
				return nil, nil, false, false
			}
			is_range := peek_kind(p) == .Dot_Dot
			range_op_pos := 0
			if is_range {
				range_op_pos = int(peek(p)^.pos)
			}
			if is_range || peek_kind(p) == .Assign {
				if has_positional {
					fail(p, peek(p)^, "mixture of keyed and positional elements in array literal is not allowed")
					fail_cleanup(p, &args, &key_exprs)
					return nil, nil, false, false
				}
				has_keys = true
				lo, lo_ok := eval_parser_const_int(p, first)
				hi := lo + 1
				hi_ok := lo_ok
				bound_expr: ^ast.Expr = nil
				inclusive := false
				if is_range {
					advance(p) // ..
					if peek_kind(p) == .Lt {
						skip(p)
					} else if peek_kind(p) == .Assign {
						skip(p)
						inclusive = true
					} else {
						fail(p, peek(p)^, "expected '..<' or '..=' in array literal range")
						fail_cleanup(p, &args, &key_exprs)
						return nil, nil, false, false
					}
					bound_ok_parse := false
					bound_expr, bound_ok_parse = parse_expr_nested(p, file)
					if !bound_ok_parse {
						fail_cleanup(p, &args, &key_exprs)
						return nil, nil, false, false
					}
					bound_val, bound_val_ok := eval_parser_const_int(p, bound_expr)
					hi_ok = bound_val_ok && lo_ok
					hi = bound_val
					if inclusive {
						hi += 1
					}
				}
				if assign_ok := expect_ok(p, .Assign); !assign_ok {
					fail_cleanup(p, &args, &key_exprs)
					return nil, nil, false, false
				}
				if lo_ok && hi_ok && is_range && hi <= lo {
					// An exclusive range with equal bounds is empty; the
					// reference rejects it as an invalid interval.
					fail(p, peek(p)^, "array literal range is invalid")
					fail_cleanup(p, &args, &key_exprs)
					return nil, nil, false, false
				}
				// Once a keyed element is kept symbolically (or an earlier
				// numeric key cannot be compacted safely), later keys stay
				// keyed too: overwriting a slot would drop an earlier
				// designator, and the checker diagnoses duplicates. Ranges
				// stay keyed as well so the checker can report overlaps
				// against other designators exactly like the reference.
				compact := !keep_keys && lo_ok && hi_ok && !has_symbolic && !is_range
				if compact {
					if lo < 0 {
						fail(p, peek(p)^, "array literal range is invalid")
						fail_cleanup(p, &args, &key_exprs)
						return nil, nil, false, false
					}
					for slot := lo; slot < hi; slot += 1 {
						if slot < len(args) && args[slot] != nil {
							compact = false
							break
						}
					}
				}
				if compact {
					value_start := p.at
					for slot := lo; slot < hi; slot += 1 {
						for len(args) < slot {
							append_fast(&args, nil)
							append_fast(&key_exprs, nil)
						}
						if slot == lo {
							vv, vv_ok := parse_expr_nested(p, file)
							if !vv_ok {
								fail_cleanup(p, &args, &key_exprs)
								return nil, nil, false, false
							}
							if len(args) == slot {
								append_fast(&args, vv)
								append_fast(&key_exprs, nil)
							} else {
								if args[slot] != nil {
									ast.destroy_expr(args[slot])
								}
								args[slot] = vv
							}
						} else {
							p.at = value_start
							vv, vv_ok := parse_expr_nested(p, file)
							if !vv_ok {
								fail_cleanup(p, &args, &key_exprs)
								return nil, nil, false, false
							}
							if len(args) == slot {
								append_fast(&args, vv)
								append_fast(&key_exprs, nil)
							} else {
								if args[slot] != nil {
									ast.destroy_expr(args[slot])
								}
								args[slot] = vv
							}
						}
					}
				} else {
					has_symbolic = true
					vv, vv_ok := parse_expr_nested(p, file)
					if !vv_ok {
						fail_cleanup(p, &args, &key_exprs)
						return nil, nil, false, false
					}
					key_node := first
					if is_range {
						key_node = alloc_expr(p)
												key_node.kind = .Range_Expr
						key_node.pos = first.pos
						key_node.op_pos = range_op_pos
						key_node.left = first
						key_node.right = bound_expr
						key_node.assert_ok = inclusive
					}
					append_fast(&args, vv)
					append_fast(&key_exprs, key_node)
				}
			} else {
				if has_keys {
					fail(p, peek(p)^, "mixture of keyed and positional elements in array literal is not allowed")
					fail_cleanup(p, &args, &key_exprs)
					return nil, nil, false, false
				}
				has_positional = true
				append_fast(&args, first)
				append_fast(&key_exprs, nil)
			}
			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RBrace {
					break
				}
				continue
			}
			break
		}
	}
	if rb_ok := expect_ok(p, .RBrace); !rb_ok {
		fail_cleanup(p, &args, &key_exprs)
		return nil, nil, false, false
	}
	if !has_symbolic {
		delete(key_exprs)
		key_exprs = nil
	}
	return args[:], key_exprs[:], has_keys, true
}

@(private)
parse_brace_literal_args :: proc(p: ^Parser, file: ^source.File) -> ([]^ast.Expr, []string, bool, bool) {
	if lb_ok := expect_ok(p, .LBrace); !lb_ok {
		return nil, nil, false, false
	}
	args := make([dynamic]^ast.Expr, 0, 4)
	names := make([dynamic]string, 0, 4)
	has_keys := false
	if peek_kind(p) != .RBrace {
		for {
			arg_name: string = ""
			if peek_kind(p) == .Ident && peek_next_kind(p) == .Assign {
				arg_name = text_of(file, advance(p))
				advance(p) // '='
				has_keys = true
			}
			arg, arg_ok := parse_expr_nested(p, file)
			if !arg_ok {
				for a in args {
					ast.destroy_expr(a)
				}
				delete(args)
				return nil, nil, false, false
			}
			append_fast(&args, arg)
			if arg_name != "" {
				if names == nil {
					names = make([dynamic]string, len(args) - 1)
				}
				append_fast(&names, arg_name)
			} else if names != nil {
				append_fast(&names, "")
			}
			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RBrace {
					break
				}
				continue
			}
			break
		}
	}
	if rb_ok := expect_ok(p, .RBrace); !rb_ok {
		for a in args {
			ast.destroy_expr(a)
		}
		delete(args)
		return nil, nil, false, false
	}
	return args[:], names[:], has_keys, true
}

@(private)
parse_brace_expr_list :: proc(p: ^Parser, file: ^source.File) -> ([]^ast.Expr, bool) {
	if lb_ok := expect_ok(p, .LBrace); !lb_ok {
		return nil, false
	}
	args := make([dynamic]^ast.Expr, 0, 4)
	if peek_kind(p) != .RBrace {
		for {
			arg, arg_ok := parse_expr_nested(p, file)
			if !arg_ok {
				for a in args {
					ast.destroy_expr(a)
				}
				delete(args)
				return nil, false
			}
			append_fast(&args, arg)
			if peek_kind(p) == .Comma {
				skip(p)
				if peek_kind(p) == .RBrace {
					break
				}
				continue
			}
			break
		}
	}
	if rb_ok := expect_ok(p, .RBrace); !rb_ok {
		for a in args {
			ast.destroy_expr(a)
		}
		delete(args)
		return nil, false
	}
	return args[:], true
}

@(private)
parse_primary :: proc(p: ^Parser, file: ^source.File) -> (^ast.Expr, bool) #no_bounds_check {
	tok := peek(p)
	if p.in_where_cond {
		is_where_type := false
		#partial switch tok.kind {
		case .Caret, .LBracket, .Hash, .Kw_Proc, .Kw_Struct, .Kw_Enum, .Kw_Union, .Dollar:
			is_where_type = true
		}
		if tok^.kind == .Ident && (text_of(file, tok^) == "map" || text_of(file, tok^) == "bit_set" || text_of(file, tok^) == "matrix") && peek_next_kind(p) == .LBracket {
			is_where_type = true
		}
		if is_where_type {
			te, te_ok := parse_type_expr(p, file)
			if !te_ok {
				return nil, false
			}
			node := alloc_expr(p)
			node.kind = .Ident
			node.pos = int(tok.pos)
			node.name = "__type_expr"
			node.type_expr = te
			return node, true
		}
	}

	#partial switch tok.kind {
	case .Int_Lit:
		skip(p)
		node := alloc_expr(p)
		if .Imaginary in tok.flags {
			node.kind = .Imaginary_Literal
			node.pos = int(tok.pos)
			node.float_value = f64(tok.num.int.value)
			node.imag_component = int(tok.imag_component)
		} else {
			node.kind = .Int_Literal
			node.pos = int(tok.pos)
			node.int_value = tok.num.int.value
			node.int_hi = tok.num.int.hi
			node.int_overflow = .Int_Overflow in tok.flags
		}
		return node, true

	case .Float_Lit:
		skip(p)
		node := alloc_expr(p)
		if .Imaginary in tok.flags {
			node.kind = .Imaginary_Literal
			node.pos = int(tok.pos)
			node.float_value = tok.num.float.value
			node.imag_component = int(tok.imag_component)
		} else {
			node.kind = .Float_Literal
			node.pos = int(tok.pos)
			node.float_value = tok.num.float.value
			node.float_bits = tok.num.float.bits
			node.float_ndigits = tok.float_ndigits
		}
		return node, true

	case .Char_Lit:
		skip(p)
		node := alloc_expr(p)
		node.kind = .Char_Literal
		node.pos = int(tok.pos)
		node.int_value = tok.num.int.value
		return node, true

	case .Kw_True, .Kw_False:
		skip(p)
		node := alloc_expr(p)
		node.kind = .Bool_Literal
		node.pos = int(tok.pos)
		node.bool_value = tok.kind == .Kw_True
		return node, true

	case .Kw_Nil:
		skip(p)
		node := alloc_expr(p)
		node.kind = .Nil_Literal
		node.pos = int(tok.pos)
		return node, true

	case .String_Lit:
		skip(p)
		bytes, bytes_ok := decode_string_literal(p, file, tok^)
		if !bytes_ok {
			return nil, false
		}
		node := alloc_expr(p)
		node.kind = .String_Literal
		node.pos = int(tok.pos)
		node.string_bytes = bytes
		return node, true

	case .Dot:
		skip(p)
		member_tok, member_ok := expect(p, .Ident)
		if !member_ok {
			return nil, false
		}
		node := alloc_expr(p)
		node.kind = .Implicit_Selector
		// The reference points diagnostics at the member name, not the dot.
		node.pos = int(member_tok.pos)
		node.name = text_of(file, member_tok)
		return node, true

	case .LBrace:
		// Keyed array literal using implicit enum selectors: {.A = x, .B = y}
		if p.at + 3 < len(p.tokens) && p.tokens[p.at + 1].kind == .Dot && p.tokens[p.at + 2].kind == .Ident && p.tokens[p.at + 3].kind == .Assign {
			args, keys, _, args_ok := parse_array_literal_args(p, file)
			if !args_ok {
				return nil, false
			}
			node := alloc_expr(p)
			node.kind = .Array_Literal
			node.pos = int(tok.pos)
			node.args = args
			node.key_exprs = keys
			return node, true
		}
		args, arg_names, key_exprs, args_ok := parse_struct_literal_fields(p, file)
		if !args_ok {
			return nil, false
		}
		node := alloc_expr(p)
		if arg_names != nil || key_exprs != nil {
			node.kind = .Struct_Literal
			node.pos = int(tok.pos)
			node.args = args
			node.arg_names = arg_names
			node.key_exprs = key_exprs
		} else {
			node.kind = .Set_Literal
			node.pos = int(tok.pos)
			node.args = args
		}
		return node, true

	case .Kw_Union, .Kw_Enum, .Kw_Distinct:
		{
			te_u, te_u_ok := parse_type_expr(p, file)
			if !te_u_ok {
				return nil, false
			}
			type_node_u := alloc_expr(p)
			type_node_u.kind = .Int_Literal
			type_node_u.pos = te_u.pos
			type_node_u.type_expr = te_u
			return type_node_u, true
		}

	case .Kw_Struct:
		{
			te_s, te_s_ok := parse_type_expr(p, file)
			if !te_s_ok {
				return nil, false
			}
			if peek_kind(p) == .LBrace && !p.suppress_struct_literal {
				lit_args, lit_names, lit_keys, lit_ok := parse_struct_literal_fields(p, file)
				if !lit_ok {
					return nil, false
				}
				node := alloc_expr(p)
								node.kind = .Struct_Literal
				node.pos = te_s.pos
				node.type_expr = te_s
				node.args = lit_args
				node.arg_names = lit_names
				node.key_exprs = lit_keys
				return node, true
			}
			type_node := alloc_expr(p)
			type_node.kind = .Int_Literal
			type_node.pos = te_s.pos
			type_node.type_expr = te_s
			return type_node, true
		}

	case .Ident:
		name_tok := advance(p)
		nm := text_of(file, name_tok)
		if peek_kind(p) == .LBracket && (nm == "map" || nm == "bit_set" || nm == "matrix") {
			// Rewind and parse as a type (map/bit_set type used as a value argument).
			p.at -= 1
			te, te_ok := parse_type_expr(p, file)
			if !te_ok {
				return nil, false
			}
			if peek_kind(p) == .LBrace && !p.suppress_struct_literal && p.tokens[p.at-1].line == peek(p).line {
				if nm == "map" {
					lit_args_m, lit_names_m, lit_keys_m, lit_ok_m := parse_struct_literal_fields(p, file)
					if !lit_ok_m {
						return nil, false
					}
					lit_node_m := alloc_expr(p)
					lit_node_m.kind = .Struct_Literal
					lit_node_m.pos = te.pos
					lit_node_m.type_expr = te
					lit_node_m.args = lit_args_m
					lit_node_m.arg_names = lit_names_m
					lit_node_m.key_exprs = lit_keys_m
					return lit_node_m, true
				}
				lit_args, lit_keys, _, lit_ok := parse_array_literal_args(p, file, array_lit_keep_keys(te))
				if !lit_ok {
					return nil, false
				}
				lit_node := alloc_expr(p)
								lit_node.kind = .Array_Literal
				lit_node.pos = te.pos
				lit_node.type_expr = te
				lit_node.args = lit_args
				lit_node.key_exprs = lit_keys
				return lit_node, true
			}
			type_node := alloc_expr(p)
			type_node.kind = .Int_Literal
			type_node.pos = te.pos
			type_node.type_expr = te
			return type_node, true
		}
		if peek_kind(p) == .LBrace && !p.suppress_struct_literal && peek(p).line == name_tok.line {
			if p.at + 3 < len(p.tokens) && p.tokens[p.at + 1].kind == .Dot && p.tokens[p.at + 2].kind == .Ident && p.tokens[p.at + 3].kind == .Assign {
				// The named type is only resolved later: keep the old slot
				// compaction, implicit selectors stay symbolic anyway.
				args, keys, _, args_ok := parse_array_literal_args(p, file, false)
				if !args_ok {
					return nil, false
				}
				te := new_type_expr(p, .Named, int(name_tok.pos))
				te.name = text_of(file, name_tok)
				node := alloc_expr(p)
				node.kind = .Array_Literal
				node.pos = int(name_tok.pos)
				node.type_expr = te
				node.args = args
				node.key_exprs = keys
				return node, true
			}
			args, arg_names, key_exprs, args_ok := parse_struct_literal_fields(p, file)
			if !args_ok {
				return nil, false
			}
			node := alloc_expr(p)
			node.kind = .Struct_Literal
			node.pos = int(name_tok.pos)
			node.name = text_of(file, name_tok)
			node.args = args
			node.arg_names = arg_names
			node.key_exprs = key_exprs
			return node, true
		}
		if peek_kind(p) == .LParen {
			close_idx := scan_matching(p, p.at, .LParen, .RParen)
			first_arg_is_type := close_idx > p.at + 1 && (p.tokens[p.at + 1].kind == .Ident || p.tokens[p.at + 1].kind == .LBracket || p.tokens[p.at + 1].kind == .Caret || p.tokens[p.at + 1].kind == .Dollar || p.tokens[p.at + 1].kind == .Hash || p.tokens[p.at + 1].kind == .Kw_Proc)
			if first_arg_is_type && close_idx + 1 < len(p.tokens) && p.tokens[close_idx + 1].kind == .LBrace && p.tokens[close_idx + 1].line == name_tok.line && !p.suppress_struct_literal {
				type_args, ta_ok := parse_type_arg_list(p, file)
				if !ta_ok {
					return nil, false
				}
				args, arg_names, key_exprs, args_ok := parse_struct_literal_fields(p, file)
				if !args_ok {
					return nil, false
				}
				te_node := new_type_expr(p, .Named, int(name_tok.pos))
				te_node.name = text_of(file, name_tok)
				te_node.type_args = type_args
				node := alloc_expr(p)
				node.kind = .Struct_Literal
				node.pos = int(name_tok.pos)
				node.name = text_of(file, name_tok)
				node.args = args
				node.arg_names = arg_names
				node.key_exprs = key_exprs
				node.type_expr = te_node
				return node, true
			}
		}
		if nm == "auto_cast" && peek_kind(p) != .LParen {
			operand, operand_ok := parse_unary(p, file)
			if !operand_ok {
				return nil, false
			}
			node := alloc_expr(p)
			node.kind = .Call
			node.pos = int(name_tok.pos)
			node.name = "auto_cast"
			node.args = make([]^ast.Expr, 1)
			node.args[0] = operand
			return node, true
		}
		if peek_kind(p) != .LParen || peek(p).line != name_tok.line {
			node := alloc_expr(p)
			node.kind = .Ident
			node.pos = int(name_tok.pos)
			node.name = text_of(file, name_tok)
			return node, true
		}

		intrinsic_name := nm
		if intrinsic_name == "cast" && peek_kind(p) == .LParen {
			advance(p) // '('
			te, te_ok := parse_type_expr(p, file)
			if !te_ok {
				return nil, false
			}
			operand: ^ast.Expr
			operand_ok := false
			if peek_kind(p) == .Comma {
				skip(p)
				operand, operand_ok = parse_expr_nested(p, file)
				if !operand_ok {
					return nil, false
				}
				if close_ok := expect_ok(p, .RParen); !close_ok {
					return nil, false
				}
			} else {
				if close_ok := expect_ok(p, .RParen); !close_ok {
					return nil, false
				}
				operand, operand_ok = parse_unary(p, file)
				if !operand_ok {
					return nil, false
				}
			}
			node := alloc_expr(p)
			node.kind = .Cast
			node.pos = int(name_tok.pos)
			node.left = operand
			node.type_expr = te
			return node, true
		}
		args: []^ast.Expr
		arg_names: []string = nil
		args_ok: bool
		is_intrinsic_name := intrinsic_name == "transmute" || intrinsic_name == "make" || intrinsic_name == "make_slice" || intrinsic_name == "new" || intrinsic_name == "typeid_of" || intrinsic_name == "size_of" || intrinsic_name == "align_of" || intrinsic_name == "offset_of"
		shadowed_by_proc := p.defined_names != nil && p.defined_names[intrinsic_name]
		if is_intrinsic_name && !shadowed_by_proc {
			args, arg_names, args_ok = parse_intrinsic_call_args(p, file, intrinsic_name == "offset_of", intrinsic_name == "transmute")
		} else {
			args, arg_names, args_ok = parse_call_args(p, file)
		}
		if !args_ok {
			return nil, false
		}
		node := alloc_expr(p)
		node.kind = .Call
		node.pos = int(name_tok.pos)
		node.name = intrinsic_name
		node.args = args
		node.arg_names = arg_names
		call_line, call_col := loc_from_tok(file, name_tok)
		cl := alloc_call_loc(p)
		cl.file = file.path
		cl.line = call_line
		cl.col = call_col
		cl.proc_name = p.cur_proc_name
		node.call_loc = cl
		return node, true

	case .LParen:
		{
			type_end := scan_type_tokens(p, file, p.at + 1)
			paren_obvious_type := false
			if p.at + 1 < len(p.tokens) {
				fk_pt := p.tokens[p.at + 1].kind
				#partial switch fk_pt {
				case .Caret, .LBracket, .Kw_Proc, .Kw_Struct, .Kw_Enum, .Kw_Union, .Kw_Distinct, .Hash, .Dollar:
					paren_obvious_type = true
				case .Ident:
					tn_pt := text_of(file, p.tokens[p.at + 1])
					if builtin_type_name_flags(tn_pt) != 0 {
						paren_obvious_type = true
					} else if len(tn_pt) > 0 && tn_pt[0] >= 'A' && tn_pt[0] <= 'Z' {
						if p.type_names != nil && p.type_names[tn_pt] {
							paren_obvious_type = true
						} else if p.value_names == nil || !p.value_names[tn_pt] {
							paren_obvious_type = true
						}
					} else if p.at + 3 < len(p.tokens) && p.tokens[p.at + 2].kind == .Dot && p.tokens[p.at + 3].kind == .Ident {
						tn2_pt := text_of(file, p.tokens[p.at + 3])
						if len(tn2_pt) > 0 && tn2_pt[0] >= 'A' && tn2_pt[0] <= 'Z' {
							paren_obvious_type = true
						}
					}
				}
			}
			if paren_obvious_type && type_end + 1 < len(p.tokens) && p.tokens[type_end].kind == .RParen && p.tokens[type_end + 1].kind == .LBrace && p.tokens[type_end].line == p.tokens[type_end + 1].line {
				paren_lit_start := tok.pos
				advance(p) // '('
				te_pl, te_pl_ok := parse_type_expr(p, file)
				if !te_pl_ok {
					return nil, false
				}
				if close_pl_ok := expect_ok(p, .RParen); !close_pl_ok {
					return nil, false
				}
				use_array_args := te_pl.kind == .Array || te_pl.kind == .Slice || te_pl.kind == .Dynamic || te_pl.kind == .Bit_Set || te_pl.kind == .Simd || te_pl.kind == .Map
				node_pl := alloc_expr(p)
				node_pl.pos = int(paren_lit_start)
				node_pl.type_expr = te_pl
				if use_array_args {
					pl_args, pl_keys, _, pl_ok := parse_array_literal_args(p, file, array_lit_keep_keys(te_pl))
					if !pl_ok {
						return nil, false
					}
					node_pl.kind = .Array_Literal
					node_pl.args = pl_args
					node_pl.key_exprs = pl_keys
				} else {
					pl_args, pl_names, pl_keys, pl_ok := parse_struct_literal_fields(p, file)
					if !pl_ok {
						return nil, false
					}
					node_pl.kind = .Struct_Literal
					node_pl.args = pl_args
					node_pl.arg_names = pl_names
					node_pl.key_exprs = pl_keys
				}
				return node_pl, true
			}
			is_cast := false
			if type_end + 1 < len(p.tokens) && p.tokens[type_end].kind == .RParen && p.tokens[type_end].line == p.tokens[type_end + 1].line {
				first_kind := p.tokens[p.at + 1].kind
				obvious_type := false
				#partial switch first_kind {
				case .Caret, .LBracket, .Kw_Proc, .Kw_Struct, .Kw_Enum, .Kw_Union, .Kw_Distinct, .Hash, .Dollar:
					obvious_type = true
				case .Ident:
					type_name := text_of(file, p.tokens[p.at + 1])
					if builtin_type_name_flags(type_name) & 7 != 0 {
						obvious_type = true
					} else if len(type_name) > 0 && type_name[0] >= 'A' && type_name[0] <= 'Z' {
						if p.type_names != nil && p.type_names[type_name] {
							obvious_type = true
						} else if p.value_names == nil || !p.value_names[type_name] {
							obvious_type = true
						}
					}
				}
				if obvious_type {
					#partial switch p.tokens[type_end + 1].kind {
					case .LParen, .Ident, .Int_Lit, .Float_Lit, .String_Lit, .Char_Lit, .Minus, .Bang, .Tilde, .Amp, .LBracket, .LBrace, .Hash, .Kw_True, .Kw_False, .Kw_Nil:
						is_cast = true
					}
				}
			}
			if is_cast {
				advance(p) // '('
				te, te_ok := parse_type_expr(p, file)
				if !te_ok {
					return nil, false
				}
				if close_ok := expect_ok(p, .RParen); !close_ok {
					return nil, false
				}
				operand, operand_ok := parse_unary_no_postfix(p, file)
				if !operand_ok {
					return nil, false
				}
				node := alloc_expr(p)
								node.kind = .Cast
				node.pos = int(tok.pos)
				node.left = operand
				node.type_expr = te
				return node, true
			}
		}
		skip(p)
		expr, expr_ok := parse_expr_nested(p, file)
		if !expr_ok {
			return nil, false
		}
		if close_ok := expect_ok(p, .RParen); !close_ok {
			ast.destroy_expr(expr)
			return nil, false
		}
		return expr, true

	case .Kw_Proc:
	{
		// A proc *type* used as a value (no body follows) vs a proc literal.
		{
			saved_at := p.at
			saved_failed := p.failed
			saved_ndiag := len(p.diags.items)
			if te, te_ok := parse_type_expr(p, file); te_ok && te != nil && peek_kind(p) != .LBrace {
				type_node := alloc_expr(p)
				type_node.kind = .Int_Literal
				type_node.pos = int(tok.pos)
				type_node.type_expr = te
				return type_node, true
			}
			p.at = saved_at
			p.failed = saved_failed
			resize(&p.diags.items, saved_ndiag)
		}
		lit_pd: ast.Proc
		lit_pd.pos = int(tok.pos)
		lit_pd.name_pos = int(tok.pos)
		if !parse_proc_tail(p, file, &lit_pd, false) {
			return nil, false
		}
		p.nested_counter += 1
		path_hash := u64(5381)
		for i in 0 ..< len(file.path) {
			path_hash = path_hash * 33 + u64(file.path[i])
		}
		mangled := fmt.aprintf("__odinc_literal_%d_%d", path_hash, p.nested_counter)
		lit_pd.name = mangled
		lit_pd.parent_proc_name = p.cur_proc_name
		append_fast(&p.nested_procs, lit_pd)
		return make_ident_expr(p, mangled, int(tok.pos)), true
	}

	case .Hash:
		start_tok := peek(p)
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "run" {
			skip(p)
			skip(p)
			inner: ^ast.Expr
			inner_ok: bool
			if peek_kind(p) == .LParen {
				skip(p)
				inner, inner_ok = parse_expr_nested(p, file)
				if !inner_ok {
					return nil, false
				}
				if close_ok := expect_ok(p, .RParen); !close_ok {
					ast.destroy_expr(inner)
					return nil, false
				}
			} else {
				inner, inner_ok = parse_unary(p, file)
				if !inner_ok {
					return nil, false
				}
			}
			if inner == nil {
				fail(p, start_tok^, "expected an expression after '#run'")
				return nil, false
			}
			inner.is_run = true
			return inner, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "hash" {
			skip(p)
			skip(p)
			if open_ok := expect_ok(p, .LParen); !open_ok {
				return nil, false
			}
			value_expr, value_ok := parse_expr_nested(p, file)
			if !value_ok {
				return nil, false
			}
			if comma_ok := expect_ok(p, .Comma); !comma_ok {
				ast.destroy_expr(value_expr)
				return nil, false
			}
			algo_tok, algo_ok := expect(p, .String_Lit)
			if !algo_ok {
				ast.destroy_expr(value_expr)
				return nil, false
			}
			algo_bytes, algo_bytes_ok := decode_string_literal(p, file, algo_tok)
			if !algo_bytes_ok {
				ast.destroy_expr(value_expr)
				return nil, false
			}
			if close_ok := expect_ok(p, .RParen); !close_ok {
				ast.destroy_expr(value_expr)
				delete(algo_bytes)
				return nil, false
			}
			node := alloc_expr(p)
			node.kind = .Hash_Directive
			node.pos = int(start_tok.pos)
			node.left = value_expr
			node.name = string(algo_bytes)
			return node, true
		}
		if peek_next_kind(p) == .Ident && (text_of(file, peek_next(p)^) == "file" || text_of(file, peek_next(p)^) == "line" || text_of(file, peek_next(p)^) == "column" || text_of(file, peek_next(p)^) == "procedure") {
			dir_kind_name := text_of(file, peek_next(p)^)
			skip(p)
			skip(p)
			loc_line2, loc_col2 := loc_from_tok(file, start_tok^)
			node := alloc_expr(p)
			if dir_kind_name == "file" || dir_kind_name == "procedure" {
				node.kind = .String_Literal
				src_text := file.path if dir_kind_name == "file" else p.cur_proc_name
				bytes := make([]u8, len(src_text))
				copy(bytes, src_text)
				node.string_bytes = bytes
			} else {
				node.kind = .Int_Literal
				node.int_value = u64(loc_line2 if dir_kind_name == "line" else loc_col2)
			}
			node.pos = int(start_tok.pos)
			return node, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "caller_expression" {
			skip(p)
			skip(p)
			if open_ok := expect_ok(p, .LParen); !open_ok {
				return nil, false
			}
			expr_start := peek(p).pos
			inner_expr, inner_ok := parse_expr_nested(p, file)
			if !inner_ok {
				return nil, false
			}
			expr_end := p.tokens[p.at - 1].end
			if close_ok := expect_ok(p, .RParen); !close_ok {
				ast.destroy_expr(inner_expr)
				return nil, false
			}
			ast.destroy_expr(inner_expr)
			src_text := file.text[expr_start:expr_end]
			bytes := make([]u8, len(src_text))
			copy(bytes, src_text)
			node := alloc_expr(p)
			node.kind = .String_Literal
			node.string_bytes = bytes
			node.pos = int(start_tok.pos)
			return node, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "load" {
			skip(p)
			skip(p)
			if open_ok := expect_ok(p, .LParen); !open_ok {
				return nil, false
			}
			path_e, path_ok := parse_expr_nested(p, file)
			if !path_ok {
				return nil, false
			}
			if path_e.kind == .String_Literal && len(path_e.string_bytes) > 0 && string(path_e.string_bytes) != file.path {
				path_str_ld := string(path_e.string_bytes)
				if path_str_ld[0] != '/' {
					last_slash_ld := -1
					for li_ld in 0 ..< len(file.path) {
						if file.path[li_ld] == '/' { last_slash_ld = li_ld }
					}
					if last_slash_ld > 0 {
						joined_ld := fmt.aprintf("%s/%s", file.path[:last_slash_ld], path_str_ld)
						joined_bytes_ld := make([]u8, len(joined_ld))
						copy(joined_bytes_ld, joined_ld)
						// The node owns its string bytes (destroy_expr frees
						// them), so the old buffer must not stay owned twice.
						delete(path_e.string_bytes)
						path_e.string_bytes = joined_bytes_ld
					}
				}
			}
			node_ld := alloc_expr(p)
			node_ld.kind = .Load
			node_ld.pos = int(start_tok.pos)
			node_ld.args = make([]^ast.Expr, 1)
			node_ld.args[0] = path_e
			if peek_kind(p) == .Comma {
				skip(p)
				te_ld, te_ld_ok := parse_type_expr(p, file)
				if !te_ld_ok {
					return nil, false
				}
				node_ld.type_expr = te_ld
			}
			if close_ok := expect_ok(p, .RParen); !close_ok {
				return nil, false
			}
			return node_ld, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "directory" {
			skip(p)
			skip(p)
			if peek_kind(p) == .LParen {
				skip(p)
				if close_ok := expect_ok(p, .RParen); !close_ok {
					return nil, false
				}
			}
			dir_path := file.path
			last_slash_dir := -1
			for di in 0 ..< len(dir_path) {
				if dir_path[di] == '/' { last_slash_dir = di }
			}
			dir_str := dir_path[:last_slash_dir] if last_slash_dir > 0 else "."
			node := alloc_expr(p)
			node.kind = .String_Literal
			node.pos = int(start_tok.pos)
			dir_bytes := make([]u8, len(dir_str))
			copy(dir_bytes, dir_str)
			node.string_bytes = dir_bytes
			return node, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "location" {
			skip(p)
			skip(p)
			loc_arg_name: string = ""
			if peek_kind(p) == .LParen {
				skip(p)
				if peek_kind(p) != .RParen {
					arg_e, arg_ok := parse_expr_nested(p, file)
					if !arg_ok {
						return nil, false
					}
					if arg_e.kind == .Ident {
						loc_arg_name = arg_e.name
					} else if arg_e.kind == .Field && arg_e.left != nil && arg_e.left.kind == .Ident {
						loc_arg_name = fmt.aprintf("%s.%s", arg_e.left.name, arg_e.name)
					}
					ast.destroy_expr(arg_e)
				}
				if close_ok := expect_ok(p, .RParen); !close_ok {
					return nil, false
				}
			}
			loc_line3, loc_col3 := loc_from_tok(file, start_tok^)
			node := alloc_expr(p)
			node.kind = .Caller_Location
			p.has_caller_loc = true
			node.pos = int(start_tok.pos)
			node.name = loc_arg_name if loc_arg_name != "" else p.cur_proc_name
			node.pkg = loc_arg_name
			cl := alloc_call_loc(p)
			cl.file = file.path
			cl.line = loc_line3
			cl.col = loc_col3
			cl.proc_name = node.name
			node.call_loc = cl
			return node, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "caller_location" {
			skip(p)
			skip(p)
			loc_line, loc_col := loc_from_tok(file, start_tok^)
			node := alloc_expr(p)
			node.kind = .Caller_Location
			p.has_caller_loc = true
			node.pos = int(start_tok.pos)
			node.name = p.cur_proc_name
			cl := alloc_call_loc(p)
			cl.file = file.path
			cl.line = loc_line
			cl.col = loc_col
			cl.proc_name = p.cur_proc_name
			node.call_loc = cl
			return node, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "defined" {
			skip(p)
			skip(p)
			if open_ok := expect_ok(p, .LParen); !open_ok {
				return nil, false
			}
			name_tok_dn, name_ok := expect(p, .Ident)
			if !name_ok {
				return nil, false
			}
			defined_bare_dn := text_of(file, name_tok_dn)
			if peek_kind(p) == .Dot {
				skip(p)
				if qual_tok_dn, qual_ok := expect(p, .Ident); qual_ok {
					defined_bare_dn = text_of(file, qual_tok_dn)
				}
			}
			if close_ok := expect_ok(p, .RParen); !close_ok {
				return nil, false
			}
			defined_val_dn := false
			if p.defined_names != nil {
				defined_val_dn = p.defined_names[defined_bare_dn]
			}
			node := alloc_expr(p)
						node.kind = .Bool_Literal
			node.pos = int(start_tok.pos)
			node.bool_value = defined_val_dn
			return node, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "type" {
			skip(p)
			skip(p)
			te2, te2_ok := parse_type_expr(p, file)
			if !te2_ok {
				return nil, false
			}
			type_node2 := alloc_expr(p)
			type_node2.kind = .Int_Literal
			type_node2.pos = te2.pos
			type_node2.type_expr = te2
			return type_node2, true
		}
		if peek_next_kind(p) == .Ident && text_of(file, peek_next(p)^) == "config" {
			skip(p)
			skip(p)
			if open_ok := expect_ok(p, .LParen); !open_ok {
				return nil, false
			}
			if name_ok := expect_ok(p, .Ident); !name_ok {
				return nil, false
			}
			if peek_kind(p) == .Comma {
				skip(p)
			}
			default_expr, default_ok := parse_expr_nested(p, file)
			_ = default_expr
			if peek_kind(p) == .Comma {
				skip(p)
			}
			if !default_ok {
				return nil, false
			}
			if close_ok := expect_ok(p, .RParen); !close_ok {
				ast.destroy_expr(default_expr)
				return nil, false
			}
			return default_expr, true
		}
		if peek_next_kind(p) == .Ident {
			dir_name := text_of(file, peek_next(p)^)
			if dir_name == "partial" {
				skip(p)
				skip(p)
				inner, inner_ok := parse_expr_nested(p, file)
				if inner_ok && inner != nil {
					inner.literal_partial = true
				}
				return inner, inner_ok
			}
			if dir_name == "sparse" {
				te_sp, te_sp_ok := parse_type_expr(p, file)
				if !te_sp_ok {
					return nil, false
				}
				if peek_kind(p) != .LBrace {
					type_node := alloc_expr(p)
					type_node.kind = .Int_Literal
					type_node.pos = te_sp.pos
					type_node.type_expr = te_sp
					return type_node, true
				}
				args, key_exprs, has_keys, args_ok := parse_array_literal_args(p, file)
				if !args_ok {
					return nil, false
				}
				node := alloc_expr(p)
				node.kind = .Array_Literal
				// The reference positions the literal at its type expression
				// (`[E]int`), not at the `#sparse` directive.
				node.pos = te_sp.pos
				node.type_expr = te_sp
				node.args = args
				node.key_exprs = key_exprs
				if has_keys {
					node.arg_names = make([]string, 1)
					node.arg_names[0] = "keyed"
				}
				return node, true
			}
			if dir_name == "soa" {
				te_soa, te_soa_ok := parse_type_expr(p, file)
				if !te_soa_ok {
					return nil, false
				}
				if peek_kind(p) != .LBrace {
					type_node := alloc_expr(p)
					type_node.kind = .Int_Literal
					type_node.pos = te_soa.pos
					type_node.type_expr = te_soa
					return type_node, true
				}
				args_soa, keys_soa, has_keys_soa, args_soa_ok := parse_array_literal_args(p, file, false)
				if !args_soa_ok {
					return nil, false
				}
				node_soa := alloc_expr(p)
				node_soa.kind = .Array_Literal
				node_soa.pos = int(start_tok.pos)
				node_soa.type_expr = te_soa
				node_soa.args = args_soa
				node_soa.key_exprs = keys_soa
				if has_keys_soa {
					node_soa.arg_names = make([]string, 1)
					node_soa.arg_names[0] = "keyed"
				}
				return node_soa, true
			}
			if dir_name == "row_major" || dir_name == "column_major" {
				te_rm, te_rm_ok := parse_type_expr(p, file)
				if !te_rm_ok {
					return nil, false
				}
				if peek_kind(p) != .LBrace {
					type_node := alloc_expr(p)
					type_node.kind = .Int_Literal
					type_node.pos = te_rm.pos
					type_node.type_expr = te_rm
					return type_node, true
				}
				args_rm, keys_rm, has_keys_rm, args_rm_ok := parse_array_literal_args(p, file, array_lit_keep_keys(te_rm))
				if !args_rm_ok {
					return nil, false
				}
				node_rm := alloc_expr(p)
				node_rm.kind = .Array_Literal
				node_rm.pos = int(start_tok.pos)
				node_rm.type_expr = te_rm
				node_rm.args = args_rm
				node_rm.key_exprs = keys_rm
				if has_keys_rm {
					node_rm.arg_names = make([]string, 1)
					node_rm.arg_names[0] = "keyed"
				}
				return node_rm, true
			}
			if dir_name != "simd" && dir_name != "type" {
				skip(p)
				skip(p)
				if peek_kind(p) == .LParen {
					skip(p)
					inner, inner_ok := parse_expr_nested(p, file)
					if !inner_ok {
						return nil, false
					}
					if close_ok := expect_ok(p, .RParen); !close_ok {
						ast.destroy_expr(inner)
						return nil, false
					}
					return inner, true
				}
				return parse_unary(p, file)
			}
		}
		te, te_ok := parse_type_expr(p, file)
		if !te_ok {
			return nil, false
		}
		if peek_kind(p) != .LBrace || p.tokens[p.at-1].line != peek(p).line {
			type_node := alloc_expr(p)
			type_node.kind = .Int_Literal
			type_node.pos = te.pos
			type_node.type_expr = te
			return type_node, true
		}
		args, args_ok := parse_brace_expr_list(p, file)
		if !args_ok {
			return nil, false
		}
		node := alloc_expr(p)
				node.kind = .Array_Literal
		node.pos = int(start_tok.pos)
		node.type_expr = te
		node.args = args
		return node, true

	case .LBracket:
		start_tok := peek(p)
		te, te_ok := parse_type_expr(p, file)
		if !te_ok {
			return nil, false
		}
		if peek_kind(p) != .LBrace || p.tokens[p.at-1].line != peek(p).line {
			type_node := alloc_expr(p)
			type_node.kind = .Int_Literal
			type_node.pos = te.pos
			type_node.type_expr = te
			return type_node, true
		}
		args, key_exprs, has_keys, args_ok := parse_array_literal_args(p, file, array_lit_keep_keys(te))
		if !args_ok {
			return nil, false
		}
		node := alloc_expr(p)
				node.kind = .Array_Literal
		node.pos = int(start_tok.pos)
		node.type_expr = te
		node.args = args
		node.key_exprs = key_exprs
		if has_keys {
			node.arg_names = make([]string, 1)
			node.arg_names[0] = "keyed"
		}
		return node, true
	}

	// Bare type expressions used as values (type arguments: f(^int),
	// f(map[string]int), f(proc(int) -> int)). Only reached when no
	// expression form matched, so backtracking is safe.
	{
		saved_at := p.at
		saved_failed := p.failed
		saved_ndiag := len(p.diags.items)
		if te, te_ok := parse_type_expr(p, file); te_ok && te != nil {
			type_node := alloc_expr(p)
			type_node.kind = .Int_Literal
			type_node.pos = te.pos
			type_node.type_expr = te
			return type_node, true
		}
		p.at = saved_at
		p.failed = saved_failed
		resize(&p.diags.items, saved_ndiag)
	}

	fail(p, tok^, "expected an expression")
	return nil, false
}

// ---------------------------------------------------------------------------
// Public hooks for the experimental parser2 lowering frontend.
//
// src/parser2 lowers the official-shaped AST into ast.File. Rather than
// re-implementing the production parser's semantic layer, the lowering calls
// these wrappers so both frontends share one implementation (nested-decl
// mangling, parse-time `when` evaluation, polymorphic fixups, ...).

lower_decode_string :: proc(p: ^Parser, file: ^source.File, tok: lexer.Token) -> ([]u8, bool) {
	return decode_string_literal(p, file, tok)
}

lower_when_safe :: proc(p: ^Parser, e: ^ast.Expr) -> bool {
	return when_cond_parse_time_safe(p, e)
}

lower_when_value :: proc(p: ^Parser, e: ^ast.Expr) -> bool {
	return eval_when_cond(p, e)
}

lower_eval_const_int :: proc(p: ^Parser, e: ^ast.Expr) -> (int, bool) {
	return eval_parser_const_int(p, e)
}

lower_mangle_nested :: proc(p: ^Parser, body: []^ast.Stmt, snap_consts, snap_structs, snap_enums, snap_unions, snap_distincts, snap_bit_sets, snap_simds, snap_procs: int) {
	mangle_nested_decls(p, body, snap_consts, snap_structs, snap_enums, snap_unions, snap_distincts, snap_bit_sets, snap_simds, snap_procs)
}

lower_inject_struct_poly :: proc(sd: ^ast.Struct_Decl) {
	inject_nested_struct_poly_params(sd)
}

lower_inject_union_poly :: proc(ud: ^ast.Union_Decl) {
	inject_nested_union_poly_params(ud)
}

lower_collect_type_poly_names :: proc(te: ^ast.Type_Expr, names: ^[dynamic]string) {
	collect_type_poly_names(te, names)
}

lower_proc_poly_names :: proc(params: []ast.Param, returns: []ast.Param, return_type: ^ast.Type_Expr) -> [dynamic]string {
	return proc_poly_names_of(params, returns, return_type)
}

lower_fixup_bare_poly_params :: proc(params: []ast.Param, returns: []ast.Param, return_type: ^ast.Type_Expr, base: []string) {
	fixup_bare_poly_params(params, returns, return_type, base)
}

lower_fixup_bare_poly_te :: proc(te: ^ast.Type_Expr, introduced: []string) {
	fixup_bare_poly_te(te, introduced)
}

lower_rewrite_stmts_self_refs :: proc(stmts: []^ast.Stmt, from_name, to_name: string, shadowed: bool) {
	rewrite_stmts_self_refs(stmts, from_name, to_name, shadowed)
}

lower_rewrite_expr_ref_name :: proc(e: ^ast.Expr, from_name, to_name: string) {
	rewrite_expr_ref_name(e, from_name, to_name)
}

lower_fixup_location_stmt :: proc(stmt: ^ast.Stmt, file: ^source.File, procs: []ast.Proc) {
	fixup_location_stmt(stmt, file, procs)
}

lower_fixup_location_expr :: proc(e: ^ast.Expr, file: ^source.File, procs: []ast.Proc) {
	fixup_location_expr(e, file, procs)
}
