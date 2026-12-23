// EXPERIMENTAL: first slice of a direct port of the official Odin parser
// (src/parser.cpp of the reference compiler, ~8085 lines of C++).
//
// This file ports the parser core (token machinery, diagnostics/recovery
// helpers) and the expression grammar. The statement/declaration grammar lives
// in decls.odin. Function names and control flow deliberately mirror the C++
// original so later slices can be ported by diffing against parser.cpp.
//
// The port operates on our lexer tokens through the adapter in token.odin and
// produces the generic AST in ast.odin. It is NOT wired into the default
// pipeline: nothing in cmd/odinc imports this package.
package parser2

import "core:mem"

import "../diag"
import "../source"

MAX_NESTING_DEPTH :: 100

// Parser merges the official AstFile parser state (curr/prev token, expr
// level, context flags) with the parser driver state.
Parser :: struct {
	file:  ^source.File,
	out:   ^File,
	diags: ^diag.List,

	tokens:     []Token,
	curr_index: int,
	curr_token: Token,
	prev_index: int,

	error_count: int,
	nesting_depth: int,
	nesting_peak:  int,
	nesting_error_reported: bool,

	// Context flags, ported from AstFile: they change how ambiguities are
	// resolved (newline sensitivity, range/in operators, type context, ...).
	expr_level:     int,
	allow_range:    bool,
	allow_in_expr:  bool,
	allow_newline:  bool,
	allow_type:     bool,
	// Set while parsing the RHS of `x in expr` headers: a type-shaped operand
	// followed by `{` is a literal there even though expr_level is -1.
	allow_unambiguous_literal: bool,
	in_foreign_block: bool,
	in_when_statement: bool,
	// Set while parsing a `do` body statement: a simple statement there
	// still expects its terminator before a following `else` on the line.
	in_do_body: bool,
	// Position of the last `do`-body semicolon error, to report it once
	// even though both parse_value_decl and parse_stmt_inner check.
	do_semi_err_pos: u32,
	curr_proc:      ^Node,

	// Small model of the official build context used by `#+` file tags.
	build_ctx:          Build_Context,
	// Official parse_file special-cases `package runtime` for the runtime
	// package; a loader would set this. Standalone file parsing leaves it false.
	package_is_runtime: bool,

	// lazy_bodies defers procedure bodies that the checker may never reach
	// (see lazy.odin). Off for standalone parsing and nested re-parses.
	lazy_bodies: bool,

	fix_prev_pos: u32,
	fix_count:    int,
}

// ---------------------------------------------------------------------------
// Diagnostics

syntax_error :: proc(p: ^Parser, tok: Token, format: string, args: ..any) {
	p.error_count += 1
	diag.add(p.diags, int(tok.pos), format, ..args)
}

syntax_error_at :: proc(p: ^Parser, pos: int, format: string, args: ..any) {
	p.error_count += 1
	diag.add(p.diags, pos, format, ..args)
}

// ---------------------------------------------------------------------------
// Token machinery (port of parser.cpp's token helpers)

token_pos_end :: proc(tok: Token) -> Token {
	t := tok
	t.pos = tok.end
	return t
}

token_to_string :: proc(tok: Token) -> string {
	if token_is_newline(tok) {
		return "newline"
	}
	if s := token_string(tok.kind); s != "" {
		return s
	}
	return tok.text
}

file_allow_newline :: proc(p: ^Parser) -> bool {
	// The official version is `!strict_style`; we never run in strict style.
	return true
}

ignore_newlines :: #force_inline proc(p: ^Parser) -> bool {
	return p.expr_level > 0
}

next_token0 :: #force_inline proc(p: ^Parser) -> bool #no_bounds_check {
	if p.curr_token.kind == .Token_EOF {
		syntax_error(p, p.curr_token, "Token is EOF")
		return false
	}
	p.curr_index += 1
	if p.curr_index >= len(p.tokens) {
		p.curr_token = Token{kind = .Token_EOF}
		return false
	}
	p.curr_token = p.tokens[p.curr_index]
	return true
}

// advance_token moves to the next token and returns the index of the token
// that was current before the move. Callers that need the token itself index
// p.tokens with the result: the Token is never copied by the advance path
// itself.
//
// The common case (the next token is ordinary code) is handled inline and
// falls straight through; comment runs and newline skipping inside
// expressions go to the cold loop below, which mirrors one level of the
// original recursive advance_token (updating prev_index exactly like the
// recursive call did).
advance_token :: #force_inline proc(p: ^Parser) -> int #no_bounds_check {
	prev := p.curr_index
	p.prev_index = prev

	if p.curr_token.kind == .Token_EOF {
		syntax_error(p, p.curr_token, "Token is EOF")
		return prev
	}
	i := prev + 1
	if i >= len(p.tokens) {
		p.curr_index = i
		p.curr_token = Token{kind = .Token_EOF}
		return prev
	}
	p.curr_index = i
	p.curr_token = p.tokens[i]
	if p.curr_token.kind != .Token_Comment && p.curr_token.kind != .Token_Semicolon {
		return prev
	}
	advance_token_slow(p)
	return prev
}

advance_token_slow :: proc(p: ^Parser) #no_bounds_check {
	for {
		if p.curr_token.kind == .Token_Comment {
			// The official parser groups and records comments here
			// (consume_comment_groups); our AST has no comment fields yet,
			// so consume them like it does and keep only the token position.
			for p.curr_token.kind == .Token_Comment {
				next_token0(p)
			}
			if p.curr_token.kind == .Token_Semicolon && ignore_newlines(p) && p.curr_token.text == "\n" {
				p.prev_index = p.curr_index
				next_token0(p)
				continue
			}
		} else if p.curr_token.kind == .Token_Semicolon {
			if ignore_newlines(p) && p.curr_token.text == "\n" {
				p.prev_index = p.curr_index
				next_token0(p)
				continue
			}
		}
		break
	}
}

peek_token_n :: proc(p: ^Parser, n: int) -> Token #no_bounds_check {
	i := p.curr_index + 1
	remaining := n
	// Fast path for the overwhelmingly common case: look one token ahead and
	// it is not a comment, so no skipping loop is needed.
	if n == 0 && i < len(p.tokens) && p.tokens[i].kind != .Token_Comment {
		return p.tokens[i]
	}
	for i < len(p.tokens) {
		tok := p.tokens[i]
		if tok.kind == .Token_Comment {
			i += 1
			continue
		}
		if remaining == 0 {
			return tok
		}
		remaining -= 1
		if tok.kind == .Token_EOF {
			return Token{}
		}
		i += 1
	}
	return Token{}
}

peek_token :: proc(p: ^Parser) -> Token {
	return peek_token_n(p, 0)
}

// peek_token_kind is peek_token for the many call sites that only inspect the
// kind: the Token is never materialized.
peek_token_kind :: #force_inline proc(p: ^Parser) -> Kind #no_bounds_check {
	i := p.curr_index + 1
	if i < len(p.tokens) && p.tokens[i].kind != .Token_Comment {
		return p.tokens[i].kind
	}
	return peek_token_n(p, 0).kind
}

peek_raw_token :: proc(p: ^Parser) -> Token {
	if p.curr_index + 1 >= len(p.tokens) {
		return p.curr_token
	}
	return p.tokens[p.curr_index+1]
}

skip_possible_newline :: proc(p: ^Parser) -> bool {
	if token_is_newline(p.curr_token) {
		advance_token(p)
		return true
	}
	return false
}

skip_possible_newline_for_literal :: proc(p: ^Parser, ignore_strict_style := false) -> bool {
	if token_is_newline(p.curr_token) {
		next := peek_token(p)
		if p.curr_token.line + 1 >= next.line {
			#partial switch next.kind {
			case .Token_OpenBrace, .Token_else, .Token_where:
				advance_token(p)
				return true
			}
		}
	}
	return false
}

// expect_token_error reports a missing `kind` at the current token.
expect_token_error :: proc(p: ^Parser, kind: Kind) {
	c := token_string(kind)
	pp := token_to_string(p.curr_token)
	syntax_error(p, p.curr_token, "Expected '%s', got '%s'", c, pp)
	if kind == .Token_Ident {
		#partial switch p.curr_token.kind {
		case .Token_context:
			// Suggestion omitted (error_line port not needed for the slice).
		case .Token_package:
		}
	}
}

// expect_token_only consumes the current token, requiring it to be `kind`.
// It is the form for call sites that do not need the consumed token back;
// expect_token returns it (a Token by value) for the sites that do.
expect_token_only :: proc(p: ^Parser, kind: Kind) {
	if p.curr_token.kind != kind {
		expect_token_error(p, kind)
	}
	if p.curr_token.kind != .Token_EOF {
		advance_token(p)
	}
}

// expect_token_ptr consumes the current token like expect_token but returns a
// pointer into the token stream instead of a copy of the token.
expect_token_ptr :: proc(p: ^Parser, kind: Kind) -> ^Token #no_bounds_check {
	if p.curr_token.kind != kind {
		expect_token_error(p, kind)
	}
	if p.curr_token.kind == .Token_EOF {
		return &p.curr_token
	}
	// Capture the index before advancing: advance_token can move prev_index
	// past skipped comments/newlines.
	idx := p.curr_index
	advance_token(p)
	return &p.tokens[idx]
}

expect_token :: proc(p: ^Parser, kind: Kind) -> Token {
	prev := p.curr_token
	if prev.kind != kind {
		expect_token_error(p, kind)
	}
	if prev.kind != .Token_EOF {
		advance_token(p)
	}
	return prev
}

expect_token_after :: proc(p: ^Parser, kind: Kind, msg: string) -> Token {
	curr := p.curr_token
	if curr.kind != kind {
		pp := token_to_string(curr)
		token := curr
		if token_is_newline(curr) {
			skip_possible_newline(p)
		}
		syntax_error(p, token, "Expected '%s' after %s, got '%s'", token_string(kind), msg, pp)
	}
	advance_token(p)
	return curr
}

allow_token :: #force_inline proc(p: ^Parser, kind: Kind) -> bool {
	if p.curr_token.kind == kind {
		advance_token(p)
		return true
	}
	return false
}

expect_operator :: proc(p: ^Parser) -> Token {
	prev := p.curr_token
	if (prev.kind == .Token_in || prev.kind == .Token_not_in) && (p.expr_level >= 0 || p.allow_in_expr) {
		// okay
	} else if prev.kind == .Token_if || prev.kind == .Token_when {
		// okay
	} else if prev.kind == .Token_or_else || prev.kind == .Token_or_return ||
	          prev.kind == .Token_or_break || prev.kind == .Token_or_continue {
		// okay
	} else if !token_is_operator(prev.kind) {
		pp := token_to_string(prev)
		syntax_error(p, prev, "Expected an operator, got '%s'", pp)
	} else if !p.allow_range && is_token_range(prev.kind) {
		pp := token_to_string(prev)
		syntax_error(p, prev, "Expected an non-range operator, got '%s'", pp)
	}
	advance_token(p)
	return prev
}

expect_closing :: proc(p: ^Parser, kind: Kind, ctx: string) -> Token {
	if p.curr_token.kind != kind &&
	   p.curr_token.kind == .Token_Semicolon &&
	   (p.curr_token.text == "\n" || p.curr_token.kind == .Token_EOF) {
		if p.allow_newline {
			syntax_error(p, token_pos_end(p.tokens[p.prev_index]), "Missing ',' before newline in %s", ctx)
		}
		advance_token(p)
	}
	return expect_token(p, kind)
}

expect_closing_brace_of_field_list :: proc(p: ^Parser) -> Token {
	token := p.curr_token
	if allow_token(p, .Token_CloseBrace) {
		return token
	}
	ok := true
	if p.allow_newline {
		ok = !skip_possible_newline(p)
	}
	if ok && p.curr_token.kind == .Token_Semicolon {
		pp := token_to_string(token)
		syntax_error(p, token_pos_end(p.tokens[p.prev_index]), "Expected a comma, got a %s", pp)
		advance_token(p)
	}
	return expect_token(p, .Token_CloseBrace)
}

expect_semicolon :: proc(p: ^Parser) {
	if allow_token(p, .Token_Semicolon) {
		return
	}
	#partial switch p.curr_token.kind {
	case .Token_CloseBrace, .Token_CloseParen:
		if p.curr_token.line == p.tokens[p.prev_index].line {
			return
		}
	case:
	}
	if p.tokens[p.prev_index].kind == .Token_Semicolon {
		return
	}
	if p.curr_token.kind == .Token_EOF {
		return
	}
	if p.curr_token.line == p.tokens[p.prev_index].line {
		if p.in_do_body {
			// Production wording for a `do` body statement missing its
			// terminator (`if x do y = 1 else ...`): report at the
			// offending token and leave it for the enclosing if/when.
			if p.do_semi_err_pos != p.curr_token.pos {
				p.do_semi_err_pos = p.curr_token.pos
				pp := token_to_string(p.curr_token)
				syntax_error(p, p.curr_token, "expected ';', got '%s'", pp)
			}
			return
		}
		pp := token_to_string(p.curr_token)
		syntax_error(p, token_pos_end(p.tokens[p.prev_index]), "Expected ';', got %s", pp)
		fix_advance_to_next_stmt(p)
	}
}

// NOTE: ported from parser.cpp. Go to next statement to prevent numerous
// error messages popping up.
fix_advance_to_next_stmt :: proc(p: ^Parser) {
	for {
		t := p.curr_token
		#partial switch t.kind {
		case .Token_EOF, .Token_Semicolon:
			return
		case .Token_package, .Token_foreign, .Token_import,
		     .Token_if, .Token_for, .Token_when, .Token_return, .Token_switch,
		     .Token_defer, .Token_using,
		     .Token_break, .Token_continue, .Token_fallthrough,
		     .Token_Hash:
			if t.pos == p.fix_prev_pos && p.fix_count < 8 {
				p.fix_count += 1
				return
			}
			if p.fix_prev_pos < t.pos {
				p.fix_prev_pos = t.pos
				p.fix_count = 0
				return
			}
		}
		if p.curr_token.kind == .Token_EOF {
			return
		}
		advance_token(p)
	}
}

allow_field_separator :: proc(p: ^Parser) -> bool {
	if allow_token(p, .Token_Comma) {
		return true
	}
	if p.curr_token.kind == .Token_Semicolon {
		ok := false
		if file_allow_newline(p) && token_is_newline(p.curr_token) {
			next := peek_token_kind(p)
			#partial switch next {
			case .Token_CloseBrace, .Token_CloseParen:
				ok = true
			}
		}
		if !ok {
			pp := token_to_string(p.curr_token)
			syntax_error(p, token_pos_end(p.tokens[p.prev_index]), "Expected a comma, got a %s", pp)
		}
		advance_token(p)
		return true
	}
	return false
}

parse_nesting_push :: #force_inline proc(p: ^Parser) {
	p.nesting_depth += 1
	if p.nesting_depth > p.nesting_peak {
		p.nesting_peak = p.nesting_depth
	}
	// The token is only needed to report the error, so the common path never
	// copies it into the check.
	if p.nesting_depth > MAX_NESTING_DEPTH {
		parse_check_nesting(p, p.nesting_depth, p.curr_token)
	}
}

parse_nesting_pop :: #force_inline proc(p: ^Parser) {
	p.nesting_depth -= 1
}

parse_check_nesting :: proc(p: ^Parser, depth: int, token: Token) {
	if depth > MAX_NESTING_DEPTH && !p.nesting_error_reported {
		p.nesting_error_reported = true
		syntax_error(p, token, "Code nested too deeply: the limit is %d levels. Break it apart into smaller pieces", MAX_NESTING_DEPTH)
		// Recovery: give up on the rest of the file instead of unwinding
		// through the remaining recursion.  The limit exists precisely because
		// the recursive descent would otherwise exhaust the stack on hostile
		// input (the official parser exits here for the same reason); draining
		// to EOF lets every enclosing frame see the end and return.
		for p.curr_token.kind != .Token_EOF {
			advance_token(p)
		}
	}
}

// ---------------------------------------------------------------------------
// Generic AST constructors (port of the ast_* helpers in parser.cpp)

ast_bad_expr :: proc(p: ^Parser, begin: Token, end: Token) -> ^Node {
	n := new_node(p.out, .Bad_Expr, begin.pos)
	n.end = end.end
	return n
}

ast_bad_stmt :: proc(p: ^Parser, begin: Token, end: Token) -> ^Node {
	n := new_node(p.out, .Bad_Stmt, begin.pos)
	n.end = end.end
	return n
}

ast_bad_decl :: proc(p: ^Parser, begin: Token, end: Token) -> ^Node {
	n := new_node(p.out, .Bad_Decl, begin.pos)
	n.end = end.end
	return n
}

ast_ident :: proc(p: ^Parser, token: Token) -> ^Node {
	n := new_node(p.out, .Ident, token.pos)
	n.text = token.text
	n.end = token.end
	return n
}

ast_basic_lit :: proc(p: ^Parser, token: ^Token) -> ^Node {
	n := new_node(p.out, .Basic_Lit, token.pos)
	n.text = token.text
	n.end = token.end
	return n
}

ast_implicit :: proc(p: ^Parser, token: Token) -> ^Node {
	n := new_node(p.out, .Implicit, token.pos)
	// Keep the keyword text: the checker reports it by name ("... got
	// 'context'") and named-argument/field-key lowering reads `.text`.
	n.text = token.text
	n.end = token.end
	return n
}

ast_uninit :: proc(p: ^Parser, token: Token) -> ^Node {
	n := new_node(p.out, .Uninit, token.pos)
	n.end = token.end
	return n
}

ast_poly_type :: proc(p: ^Parser, token: Token, type_: ^Node, specialization: ^Node) -> ^Node {
	n := new_node(p.out, .Poly_Type, token.pos)
	n.a = type_
	n.b = specialization
	return n
}

ast_unary_expr :: proc(p: ^Parser, op: ^Token, expr: ^Node) -> ^Node {
	n := new_node(p.out, .Unary_Expr, op.pos)
	n.op = op.kind
	n.a = expr
	return n
}

ast_binary_expr :: proc(p: ^Parser, op: ^Token, left: ^Node, right: ^Node) -> ^Node {
	n := new_node(p.out, .Binary_Expr, op.pos)
	n.op = op.kind
	n.a = left
	n.b = right
	return n
}

ast_paren_expr :: proc(p: ^Parser, expr: ^Node, open: ^Token, close: ^Token) -> ^Node {
	n := new_node(p.out, .Paren_Expr, open.pos)
	n.a = expr
	n.end = close.end
	return n
}

ast_call_expr :: proc(p: ^Parser, proc_: ^Node, args: []^Node, open: ^Token, close: ^Token) -> ^Node {
	n := new_node(p.out, .Call_Expr, open.pos)
	n.a = proc_
	n.list = args
	n.end = close.end
	return n
}

ast_selector_expr :: proc(p: ^Parser, token: ^Token, expr: ^Node, selector: ^Node) -> ^Node {
	n := new_node(p.out, .Selector_Expr, token.pos)
	n.op = token.kind
	n.a = expr
	n.b = selector
	return n
}

ast_selector_call_expr :: proc(p: ^Parser, token: ^Token, expr: ^Node, call: ^Node) -> ^Node {
	n := new_node(p.out, .Selector_Call_Expr, token.pos)
	n.a = expr
	n.b = call
	return n
}

ast_implicit_selector_expr :: proc(p: ^Parser, token: ^Token, selector: ^Node) -> ^Node {
	n := new_node(p.out, .Implicit_Selector_Expr, token.pos)
	n.b = selector
	return n
}

ast_index_expr :: proc(p: ^Parser, expr: ^Node, index: ^Node, open: ^Token, close: ^Token) -> ^Node {
	n := new_node(p.out, .Index_Expr, open.pos)
	n.a = expr
	n.b = index
	n.end = close.end
	return n
}

ast_slice_expr :: proc(p: ^Parser, expr: ^Node, open: Token, close: Token, interval_kind: Kind, low: ^Node, high: ^Node) -> ^Node {
	n := new_node(p.out, .Slice_Expr, open.pos)
	n.a = expr
	n.b = low
	n.c = high
	n.op = interval_kind
	n.end = close.end
	return n
}

ast_matrix_index_expr :: proc(p: ^Parser, expr: ^Node, open: Token, close: Token, row: ^Node, column: ^Node) -> ^Node {
	n := new_node(p.out, .Matrix_Index_Expr, open.pos)
	n.a = expr
	n.b = row
	n.c = column
	n.end = close.end
	return n
}

ast_deref_expr :: proc(p: ^Parser, expr: ^Node, op: ^Token) -> ^Node {
	n := new_node(p.out, .Deref_Expr, op.pos)
	n.a = expr
	n.op = op.kind
	return n
}

ast_or_else_expr :: proc(p: ^Parser, x: ^Node, token: ^Token, y: ^Node) -> ^Node {
	n := new_node(p.out, .Or_Else_Expr, token.pos)
	n.a = x
	n.b = y
	return n
}

ast_or_return_expr :: proc(p: ^Parser, expr: ^Node, token: ^Token) -> ^Node {
	n := new_node(p.out, .Or_Return_Expr, token.pos)
	n.a = expr
	return n
}

ast_or_branch_expr :: proc(p: ^Parser, expr: ^Node, token: ^Token, label: ^Node) -> ^Node {
	n := new_node(p.out, .Or_Branch_Expr, token.pos)
	n.op = token.kind
	n.a = expr
	n.b = label
	return n
}

ast_type_assertion :: proc(p: ^Parser, expr: ^Node, dot: ^Token, type_: ^Node) -> ^Node {
	n := new_node(p.out, .Type_Assertion, dot.pos)
	n.a = expr
	n.b = type_
	return n
}

ast_type_cast :: proc(p: ^Parser, token: ^Token, type_: ^Node, expr: ^Node) -> ^Node {
	n := new_node(p.out, .Type_Cast, token.pos)
	n.a = type_
	n.b = expr
	return n
}

ast_auto_cast :: proc(p: ^Parser, token: ^Token, expr: ^Node) -> ^Node {
	n := new_node(p.out, .Auto_Cast, token.pos)
	n.a = expr
	return n
}

ast_ternary_if_expr :: proc(p: ^Parser, x: ^Node, cond: ^Node, y: ^Node) -> ^Node {
	n := new_node(p.out, .Ternary_If_Expr, u32(cond.begin))
	n.a = cond
	n.b = x
	n.c = y
	return n
}

ast_ternary_when_expr :: proc(p: ^Parser, x: ^Node, cond: ^Node, y: ^Node) -> ^Node {
	n := new_node(p.out, .Ternary_When_Expr, u32(cond.begin))
	n.a = cond
	n.b = x
	n.c = y
	return n
}

ast_field_value :: proc(p: ^Parser, field: ^Node, value: ^Node, eq: ^Token) -> ^Node {
	// Both sides can be nil after a syntax error (`f:s(=`): keep the node with
	// the separator's position instead of dereferencing nil.
	pos: u32
	if field != nil {
		pos = u32(field.begin)
	} else if eq != nil {
		pos = eq.pos
	} else if value != nil {
		pos = u32(value.begin)
	}
	n := new_node(p.out, .Field_Value, pos)
	n.a = field
	n.b = value
	return n
}

ast_field :: proc(p: ^Parser, names: []^Node, type_: ^Node, default_value: ^Node, flags: Field_Flags, tag: ^Token) -> ^Node {
	begin: u32 = 0
	if len(names) > 0 {
		begin = names[0].begin
	} else if type_ != nil {
		begin = type_.begin
	}
	n := new_node(p.out, .Field, begin)
	n.list = names
	n.a = type_
	n.b = default_value
	n.flags = flags
	n.text = tag.text
	return n
}

ast_field_list :: proc(p: ^Parser, begin: ^Token, params: []^Node) -> ^Node {
	n := new_node(p.out, .Field_List, begin.pos)
	n.list = params
	return n
}

ast_ellipsis :: proc(p: ^Parser, token: ^Token, expr: ^Node) -> ^Node {
	n := new_node(p.out, .Ellipsis, token.pos)
	n.a = expr
	return n
}

ast_proc_type :: proc(p: ^Parser, proc_token: ^Token, params: ^Node, results: ^Node) -> ^Node {
	n := new_node(p.out, .Proc_Type, proc_token.pos)
	n.a = params
	n.b = results
	return n
}

ast_proc_lit :: proc(p: ^Parser, type_: ^Node, body: ^Node, tags: u32, where_token: ^Token, where_clauses: []^Node) -> ^Node {
	n := new_node(p.out, .Proc_Lit, u32(type_.begin))
	n.a = type_
	n.b = body
	n.tags = tags
	n.list2 = where_clauses
	return n
}

ast_proc_group :: proc(p: ^Parser, token: Token, open: Token, close: Token, args: []^Node) -> ^Node {
	n := new_node(p.out, .Proc_Group, token.pos)
	n.list = args
	n.end = close.end
	return n
}

ast_asm_group :: proc(p: ^Parser, token: Token, open: Token, close: Token, args: []^Node) -> ^Node {
	n := new_node(p.out, .Asm_Group_Expr, token.pos)
	n.list = args
	n.end = close.end
	return n
}

ast_asm_template :: proc(p: ^Parser, token: Token, signature: ^Node, specs: []^Node, clobbers: []^Node, instructions: []^Node) -> ^Node {
	n := new_node(p.out, .Asm_Template, token.pos)
	n.a = signature
	n.list = specs
	n.list2 = clobbers
	n.end = p.tokens[p.prev_index].end
	return n
}

ast_asm_register :: proc(p: ^Parser, token: Token, name: Token, flag: Token) -> ^Node {
	n := new_node(p.out, .Asm_Register, token.pos)
	n.text = name.text
	n.op = flag.kind
	n.end = name.end
	return n
}

ast_asm_label_decl :: proc(p: ^Parser, token: Token, name: ^Node) -> ^Node {
	n := new_node(p.out, .Asm_Label_Decl, token.pos)
	n.a = name
	return n
}

ast_asm_memory_term :: proc(p: ^Parser, op: Token, operand: ^Node, scale_op: Token, scale: ^Node) -> ^Node {
	n := new_node(p.out, .Asm_Memory_Term, op.pos)
	n.op = op.kind
	n.a = operand
	n.b = scale
	return n
}

ast_asm_memory_operand :: proc(p: ^Parser, open: Token, segment_override: ^Node, terms: []^Node, close: Token, type_: ^Node) -> ^Node {
	n := new_node(p.out, .Asm_Memory_Operand, open.pos)
	n.a = segment_override
	n.list = terms
	n.b = type_
	n.end = close.end
	return n
}

ast_asm_register_group :: proc(p: ^Parser, open: Token, registers: []^Node, range_token: Token, close: Token, type_: ^Node) -> ^Node {
	n := new_node(p.out, .Asm_Register_Group, open.pos)
	n.list = registers
	n.op = range_token.kind
	n.b = type_
	n.end = close.end
	return n
}

ast_asm_instruction :: proc(p: ^Parser, name: ^Node, operands: []^Node) -> ^Node {
	n := new_node(p.out, .Asm_Instruction, u32(name.begin))
	n.a = name
	n.list = operands
	return n
}

ast_asm_directive :: proc(p: ^Parser, token: Token, name: Token, operands: []^Node) -> ^Node {
	n := new_node(p.out, .Asm_Directive, token.pos)
	n.text = name.text
	n.list = operands
	return n
}

ast_asm_spec :: proc(p: ^Parser, name: ^Node, tied_name: ^Node, type_: ^Node, value: ^Node, directives: []^Node) -> ^Node {
	n := new_node(p.out, .Asm_Spec, u32(name.begin))
	n.a = name
	n.b = tied_name
	n.c = type_
	n.d = value
	n.list = directives
	return n
}

ast_asm_clobber :: proc(p: ^Parser, token: Token, name: Token, value: ^Node) -> ^Node {
	n := new_node(p.out, .Asm_Clobber, token.pos)
	n.text = name.text
	n.a = value
	return n
}

ast_pointer_type :: proc(p: ^Parser, token: ^Token, elem: ^Node) -> ^Node {
	n := new_node(p.out, .Pointer_Type, token.pos)
	n.a = elem
	return n
}

ast_multi_pointer_type :: proc(p: ^Parser, token: ^Token, elem: ^Node) -> ^Node {
	n := new_node(p.out, .Multi_Pointer_Type, token.pos)
	n.a = elem
	return n
}

ast_array_type :: proc(p: ^Parser, token: ^Token, count: ^Node, elem: ^Node) -> ^Node {
	n := new_node(p.out, .Array_Type, token.pos)
	n.a = count
	n.b = elem
	return n
}

ast_dynamic_array_type :: proc(p: ^Parser, token: ^Token, elem: ^Node) -> ^Node {
	n := new_node(p.out, .Dynamic_Array_Type, token.pos)
	n.a = elem
	return n
}

ast_fixed_capacity_dynamic_array_type :: proc(p: ^Parser, token: ^Token, capacity: ^Node, elem: ^Node) -> ^Node {
	n := new_node(p.out, .Fixed_Capacity_Dynamic_Array_Type, token.pos)
	n.a = capacity
	n.b = elem
	return n
}

ast_map_type :: proc(p: ^Parser, token: ^Token, key: ^Node, value: ^Node) -> ^Node {
	n := new_node(p.out, .Map_Type, token.pos)
	n.a = key
	n.b = value
	return n
}

ast_matrix_type :: proc(p: ^Parser, token: ^Token, row_count: ^Node, column_count: ^Node, elem: ^Node) -> ^Node {
	n := new_node(p.out, .Matrix_Type, token.pos)
	n.a = row_count
	n.b = column_count
	n.c = elem
	return n
}

ast_bit_field_type :: proc(p: ^Parser, token: Token, backing_type: ^Node, fields: []^Node, close: Token) -> ^Node {
	n := new_node(p.out, .Bit_Field_Type, token.pos)
	n.a = backing_type
	n.list = fields
	n.end = close.end
	return n
}

ast_bit_field_field :: proc(p: ^Parser, name: ^Node, type_: ^Node, bit_size: ^Node, tag: Token) -> ^Node {
	n := new_node(p.out, .Bit_Field_Field, u32(name.begin))
	n.a = name
	n.b = type_
	n.c = bit_size
	n.text = tag.text
	return n
}

ast_struct_type :: proc(p: ^Parser, token: ^Token, fields: []^Node, where_token: ^Token, where_clauses: []^Node) -> ^Node {
	n := new_node(p.out, .Struct_Type, token.pos)
	n.list = fields
	n.list2 = where_clauses
	return n
}

ast_union_type :: proc(p: ^Parser, token: ^Token, variants: []^Node, where_token: ^Token, where_clauses: []^Node) -> ^Node {
	n := new_node(p.out, .Union_Type, token.pos)
	n.list = variants
	n.list2 = where_clauses
	return n
}

ast_enum_type :: proc(p: ^Parser, token: ^Token, base_type: ^Node, fields: []^Node) -> ^Node {
	n := new_node(p.out, .Enum_Type, token.pos)
	n.a = base_type
	n.list = fields
	return n
}

ast_bit_set_type :: proc(p: ^Parser, token: ^Token, elem: ^Node, underlying: ^Node) -> ^Node {
	n := new_node(p.out, .Bit_Set_Type, token.pos)
	n.a = elem
	n.b = underlying
	return n
}

ast_distinct_type :: proc(p: ^Parser, token: ^Token, type_: ^Node) -> ^Node {
	n := new_node(p.out, .Distinct_Type, token.pos)
	n.a = type_
	return n
}

ast_typeid_type :: proc(p: ^Parser, token: ^Token, specialization: ^Node) -> ^Node {
	n := new_node(p.out, .Typeid_Type, token.pos)
	n.a = specialization
	return n
}

ast_helper_type :: proc(p: ^Parser, token: ^Token, type_: ^Node) -> ^Node {
	n := new_node(p.out, .Helper_Type, token.pos)
	n.a = type_
	return n
}

ast_basic_directive :: proc(p: ^Parser, token: Token, name: Token) -> ^Node {
	n := new_node(p.out, .Basic_Directive, token.pos)
	n.text = name.text
	return n
}

ast_compound_lit :: proc(p: ^Parser, type_: ^Node, elems: []^Node, open: Token, close: Token) -> ^Node {
	n := new_node(p.out, .Compound_Lit, open.pos)
	n.a = type_
	n.list = elems
	n.end = close.end
	return n
}

ast_enum_field_value :: proc(p: ^Parser, name: ^Node, value: ^Node) -> ^Node {
	// A field list can reach here after a syntax error left no name
	// (`proc(enum: int)` reads `enum` as a type): keep the node like the
	// reference parser instead of dereferencing nil.
	pos: u32
	if name != nil {
		pos = u32(name.begin)
	} else if value != nil {
		pos = u32(value.begin)
	}
	n := new_node(p.out, .Enum_Field_Value, pos)
	n.a = name
	n.b = value
	return n
}

ast_expr_stmt :: proc(p: ^Parser, expr: ^Node) -> ^Node {
	n := new_node(p.out, .Expr_Stmt, u32(expr.begin))
	n.a = expr
	return n
}

ast_assign_stmt :: proc(p: ^Parser, op: ^Token, lhs: []^Node, rhs: []^Node) -> ^Node {
	n := new_node(p.out, .Assign_Stmt, op.pos)
	n.op = op.kind
	n.list = lhs
	n.list2 = rhs
	return n
}

ast_block_stmt :: proc(p: ^Parser, stmts: []^Node, open: ^Token, close: ^Token) -> ^Node {
	n := new_node(p.out, .Block_Stmt, open.pos)
	n.list = stmts
	n.end = close.end
	return n
}

ast_if_stmt :: proc(p: ^Parser, token: ^Token, init: ^Node, cond: ^Node, body: ^Node, else_stmt: ^Node) -> ^Node {
	n := new_node(p.out, .If_Stmt, token.pos)
	n.a = init
	n.b = cond
	n.c = body
	n.d = else_stmt
	return n
}

ast_when_stmt :: proc(p: ^Parser, token: Token, cond: ^Node, body: ^Node, else_stmt: ^Node) -> ^Node {
	n := new_node(p.out, .When_Stmt, token.pos)
	p.out.has_when_stmt = true
	n.a = cond
	n.b = body
	n.c = else_stmt
	return n
}

ast_return_stmt :: proc(p: ^Parser, token: Token, results: []^Node) -> ^Node {
	n := new_node(p.out, .Return_Stmt, token.pos)
	n.list = results
	return n
}

ast_for_stmt :: proc(p: ^Parser, token: Token, init: ^Node, cond: ^Node, post: ^Node, body: ^Node) -> ^Node {
	n := new_node(p.out, .For_Stmt, token.pos)
	n.a = init
	n.b = cond
	n.c = post
	n.d = body
	return n
}

ast_range_stmt :: proc(p: ^Parser, token: Token, init: ^Node, vals: []^Node, in_token: Token, expr: ^Node, body: ^Node) -> ^Node {
	n := new_node(p.out, .Range_Stmt, token.pos)
	n.a = init
	n.list = vals
	n.b = expr
	n.c = body
	n.op = in_token.kind
	return n
}

ast_switch_stmt :: proc(p: ^Parser, token: Token, init: ^Node, tag: ^Node, body: ^Node) -> ^Node {
	n := new_node(p.out, .Switch_Stmt, token.pos)
	n.a = init
	n.b = tag
	n.c = body
	return n
}

ast_case_clause :: proc(p: ^Parser, token: Token, list: []^Node, stmts: []^Node) -> ^Node {
	n := new_node(p.out, .Case_Clause, token.pos)
	n.list = list
	n.list2 = stmts
	return n
}

ast_defer_stmt :: proc(p: ^Parser, token: Token, stmt: ^Node) -> ^Node {
	n := new_node(p.out, .Defer_Stmt, token.pos)
	n.a = stmt
	return n
}

ast_branch_stmt :: proc(p: ^Parser, token: Token, label: ^Node) -> ^Node {
	n := new_node(p.out, .Branch_Stmt, token.pos)
	n.op = token.kind
	n.a = label
	return n
}

ast_using_stmt :: proc(p: ^Parser, token: Token, list: []^Node) -> ^Node {
	n := new_node(p.out, .Using_Stmt, token.pos)
	n.list = list
	return n
}

ast_empty_stmt :: proc(p: ^Parser, token: ^Token) -> ^Node {
	n := new_node(p.out, .Empty_Stmt, token.pos)
	n.text = token.text
	return n
}

ast_label_decl :: proc(p: ^Parser, token: Token, name: ^Node) -> ^Node {
	n := new_node(p.out, .Label_Decl, token.pos)
	n.a = name
	return n
}

ast_package_decl :: proc(p: ^Parser, token: Token, name: Token) -> ^Node {
	n := new_node(p.out, .Package_Decl, token.pos)
	n.text = name.text
	return n
}

ast_import_decl :: proc(p: ^Parser, token: Token, relpath: Token, import_name: Token) -> ^Node {
	n := new_node(p.out, .Import_Decl, token.pos)
	n.text = relpath.text
	if import_name.kind == .Token_Ident {
		n.a = ast_ident(p, import_name)
	}
	return n
}

ast_foreign_import_decl :: proc(p: ^Parser, token: Token, filepaths: []^Node, library_name: Token) -> ^Node {
	n := new_node(p.out, .Foreign_Import_Decl, token.pos)
	n.list = filepaths
	n.text = library_name.text
	return n
}

ast_foreign_block_decl :: proc(p: ^Parser, token: Token, foreign_library: ^Node, body: ^Node) -> ^Node {
	n := new_node(p.out, .Foreign_Block_Decl, token.pos)
	n.a = foreign_library
	n.b = body
	return n
}

ast_value_decl :: proc(p: ^Parser, names: []^Node, type_: ^Node, values: []^Node, is_mutable: bool) -> ^Node {
	begin: u32 = 0
	if len(names) > 0 {
		begin = names[0].begin
	}
	n := new_node(p.out, .Value_Decl, begin)
	n.list = names
	n.a = type_
	n.list2 = values
	n.is_mutable = is_mutable
	return n
}

ast_attribute :: proc(p: ^Parser, token: Token, open: Token, close: Token, elems: []^Node) -> ^Node {
	n := new_node(p.out, .Attribute, token.pos)
	n.list = elems
	n.end = close.end
	return n
}

// ---------------------------------------------------------------------------
// Expression grammar (port of parser.cpp's parse_expr and friends)

parse_ident :: proc(p: ^Parser, allow_poly_names := false) -> ^Node {
	if p.curr_token.kind == .Token_Ident {
		// Hot path: build the Ident node straight from the current token
		// instead of copying the Token into ast_ident.
		n := new_node(p.out, .Ident, p.curr_token.pos)
		n.text = p.curr_token.text
		n.end = p.curr_token.end
		advance_token(p)
		return n
	}
	token := p.curr_token
	if allow_poly_names && token.kind == .Token_Dollar {
		dollar := p.tokens[advance_token(p)]
		name := parse_ident(p)
		if name != nil && name.kind == .Ident && name.text == "_" {
			syntax_error(p, dollar, "Invalid polymorphic type definition with a blank identifier")
		}
		specialization: ^Node
		if allow_token(p, .Token_Quo) {
			specialization = parse_type(p)
		}
		return ast_poly_type(p, dollar, name, specialization)
	}
	syntax_error(p, token, "Expected an identifier, got '%s'", token_to_string(token))
	advance_token(p)
	return ast_ident(p, token)
}

parse_ident_list :: proc(p: ^Parser, allow_poly_names: bool) -> []^Node {
	first := parse_ident(p, allow_poly_names)
	if p.curr_token.kind != .Token_Comma {
		return single_list(p.out, first)
	}
	tmp := node_list_make(p.out, 8)
	node_list_push(p.out, &tmp, first)
	for {
		advance_token(p)
		name := parse_ident(p, allow_poly_names)
		node_list_push(p.out, &tmp, name)
		if p.curr_token.kind != .Token_Comma {
			break
		}
	}
	return finish_list(p.out, &tmp)
}

parse_value :: proc(p: ^Parser) -> ^Node {
	prev_allow_range := p.allow_range
	p.allow_range = true
	value := parse_expr(p, false)
	p.allow_range = prev_allow_range
	return value
}

parse_element_list :: proc(p: ^Parser) -> []^Node {
	tmp := node_list_make(p.out, 8)
	for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
		elem := parse_value(p)
		if p.curr_token.kind == .Token_Eq {
			eq := expect_token_ptr(p, .Token_Eq)
			value := parse_value(p)
			elem = ast_field_value(p, elem, value, eq)
		}
		node_list_push(p.out, &tmp, elem)
		if !allow_field_separator(p) {
			break
		}
	}
	return finish_list(p.out, &tmp)
}

parse_literal_value :: proc(p: ^Parser, type_: ^Node) -> ^Node {
	open := expect_token(p, .Token_OpenBrace)
	expr_level := p.expr_level
	p.expr_level = 0
	elems: []^Node
	if p.curr_token.kind != .Token_CloseBrace {
		parse_nesting_push(p)
		elems = parse_element_list(p)
		parse_nesting_pop(p)
	}
	p.expr_level = expr_level
	close := expect_closing(p, .Token_CloseBrace, "compound literal")
	return ast_compound_lit(p, type_, elems, open, close)
}

is_literal_type :: proc(node: ^Node) -> bool {
	if node == nil {
		return false
	}
	node := unparen_expr(node)
	if node == nil {
		return false
	}
	#partial switch node.kind {
	case .Bad_Expr, .Ident, .Selector_Expr, .Array_Type, .Struct_Type, .Union_Type,
	     .Enum_Type, .Fixed_Capacity_Dynamic_Array_Type, .Dynamic_Array_Type,
	     .Map_Type, .Bit_Set_Type, .Matrix_Type, .Call_Expr, .Multi_Pointer_Type:
		return true
	}
	return false
}

// is_unambiguous_literal_type reports type forms that cannot be confused with
// a block statement (`[]int{...}`, `map[K]V{...}`, `struct{...}{...}`), unlike a
// bare identifier. Used where expr_level is -1 (for/switch headers) but the
// iterable/value is still an expression.
is_unambiguous_literal_type :: proc(node: ^Node) -> bool {
	if node == nil {
		return false
	}
	#partial switch node.kind {
	case .Array_Type, .Dynamic_Array_Type, .Fixed_Capacity_Dynamic_Array_Type,
	     .Map_Type, .Bit_Set_Type, .Matrix_Type, .Struct_Type, .Union_Type,
	     .Enum_Type, .Proc_Type, .Multi_Pointer_Type:
		return true
	}
	return false
}

unparen_expr :: proc(node: ^Node) -> ^Node {
	n := node
	for n != nil && n.kind == .Paren_Expr {
		n = n.a
	}
	return n
}

parse_expect_operand :: proc(p: ^Parser, expr_in: ^Node, token: Token) -> ^Node {
	expr := expr_in
	if expr == nil {
		syntax_error(p, token, "expected an expression")
		expr = ast_bad_expr(p, token, token)
	}
	return expr
}

parse_check_or_return :: #force_inline proc(p: ^Parser, operand: ^Node, msg: string) {
	if operand == nil {
		return
	}
	#partial switch operand.kind {
	case .Or_Return_Expr:
		syntax_error(p, operand_token(p, operand), "'or_return' use within %s is not wrapped in parentheses (...)", msg)
	case .Or_Branch_Expr:
		syntax_error(p, operand_token(p, operand), "branch expression use within %s is not wrapped in parentheses (...)", msg)
	}
}

operand_token :: proc(p: ^Parser, node: ^Node) -> Token {
	return Token{kind = .Token_Invalid, pos = u32(node.begin), end = u32(node.begin), line = 0}
}

parse_call_expr :: proc(p: ^Parser, operand: ^Node) -> ^Node {
	args_tmp := node_list_make(p.out, 8)

	prev_expr_level := p.expr_level
	prev_allow_newline := p.allow_newline
	p.expr_level = 0
	p.allow_newline = file_allow_newline(p)

	open_paren := expect_token(p, .Token_OpenParen)

	seen_ellipsis := false
	for p.curr_token.kind != .Token_CloseParen && p.curr_token.kind != .Token_EOF {
		if p.curr_token.kind == .Token_Comma {
			syntax_error(p, p.curr_token, "Expected an expression not ,")
		} else if p.curr_token.kind == .Token_Eq {
			syntax_error(p, p.curr_token, "Expected an expression not =")
		}

		prefix_ellipsis := false
		ellipsis: Token
		if p.curr_token.kind == .Token_Ellipsis {
			prefix_ellipsis = true
			ellipsis = expect_token(p, .Token_Ellipsis)
		}

		arg := parse_expr(p, false)
		if prefix_ellipsis && arg != nil {
			arg = ast_ellipsis(p, &ellipsis, arg)
		}
		if p.curr_token.kind == .Token_Eq {
			eq := expect_token_ptr(p, .Token_Eq)
			if prefix_ellipsis {
				syntax_error(p, ellipsis, "'..' must be applied to value rather than the field name")
			}
			value := parse_value(p)
			arg = ast_field_value(p, arg, value, eq)
		} else if seen_ellipsis {
			syntax_error(p, operand_token(p, arg), "Positional arguments are not allowed after '..'")
		}
		if arg != nil {
			node_list_push(p.out, &args_tmp, arg)
		}
		if prefix_ellipsis {
			seen_ellipsis = true
		}
		if !allow_field_separator(p) {
			break
		}
	}
	p.allow_newline = prev_allow_newline
	p.expr_level = prev_expr_level
	close_paren := expect_closing(p, .Token_CloseParen, "argument list")

	args := finish_list(p.out, &args_tmp)
	call := ast_call_expr(p, operand, args, &open_paren, &close_paren)
	o := unparen_expr(operand)
	if o != nil && o.kind == .Selector_Expr && o.op == .Token_ArrowRight {
		tok := operand_token(p, o)
		return ast_selector_call_expr(p, &tok, o, call)
	}
	return call
}

// parse_call_suffix handles the `(` postfix of parse_atom_expr.
parse_call_suffix :: proc(p: ^Parser, operand: ^Node) -> ^Node {
	parse_check_or_return(p, operand, "call expression")
	return parse_call_expr(p, operand)
}

// parse_selector_suffix handles the `.` postfix of parse_atom_expr: field
// selectors, type assertions `.(T)` and `.?(T)`.
parse_selector_suffix :: proc(p: ^Parser, operand: ^Node) -> ^Node {
	// Pointer into the token stream: the token is never copied.
	token := &p.tokens[advance_token(p)]
	#partial switch p.curr_token.kind {
	case .Token_Ident:
		parse_check_or_return(p, operand, "selector expression")
		return ast_selector_expr(p, token, operand, parse_ident(p))
	case .Token_OpenParen:
		parse_check_or_return(p, operand, "type assertion")
		expect_token_only(p, .Token_OpenParen)
		type_ := parse_type(p)
		expect_token_only(p, .Token_CloseParen)
		return ast_type_assertion(p, operand, token, type_)
	case .Token_Question:
		parse_check_or_return(p, operand, ".? based type assertion")
		question := expect_token_ptr(p, .Token_Question)
		type_ := ast_unary_expr(p, question, nil)
		return ast_type_assertion(p, operand, token, type_)
	case:
		syntax_error(p, p.curr_token, "Expected a selector")
		advance_token(p)
		return ast_bad_expr(p, token^, p.curr_token)
	}
}

// parse_or_branch_suffix handles the `or_break`/`or_continue` postfix of
// parse_atom_expr.
parse_or_branch_suffix :: proc(p: ^Parser, operand: ^Node) -> ^Node {
	token := &p.tokens[advance_token(p)]
	label: ^Node
	if p.curr_token.kind == .Token_Ident {
		label = parse_ident(p)
	}
	return ast_or_branch_expr(p, operand, token, label)
}

// parse_arrow_suffix handles the `->` postfix of parse_atom_expr.
parse_arrow_suffix :: proc(p: ^Parser, operand: ^Node) -> ^Node {
	parse_check_or_return(p, operand, "-> based call expression")
	token := &p.tokens[advance_token(p)]
	return ast_selector_expr(p, token, operand, parse_ident(p))
}

// parse_index_or_slice handles the `[` postfix of parse_atom_expr: index,
// slice and matrix-index expressions. It returns the new operand and whether
// the caller should skip the rest of the loop iteration (the empty-bracket
// error path did `continue` when it lived inline).
parse_index_or_slice :: proc(p: ^Parser, operand: ^^Node) -> (skip: bool) {
	prev_allow_range := p.allow_range
	p.allow_range = false

	indices: [2]^Node
	is_interval := false
	interval_kind: Kind

	p.expr_level += 1
	open := expect_token_ptr(p, .Token_OpenBracket)

	if p.curr_token.kind == .Token_CloseBracket {
		syntax_error(p, p.curr_token, "Expected an operand, got ]")
		close := expect_token_ptr(p, .Token_CloseBracket)
		operand^ = ast_index_expr(p, operand^, nil, open, close)
		p.allow_range = prev_allow_range
		return true
	}

	#partial switch p.curr_token.kind {
	case .Token_Ellipsis, .Token_RangeFull, .Token_RangeHalf, .Token_Colon:
		// Do not err yet.
	case:
		indices[0] = parse_expr(p, false)
	}

	#partial switch p.curr_token.kind {
	case .Token_Ellipsis, .Token_RangeFull, .Token_RangeHalf:
		syntax_error(p, p.curr_token, "Expected a colon, not a range")
		interval_kind = p.tokens[advance_token(p)].kind
		is_interval = true
		if p.curr_token.kind != .Token_CloseBracket && p.curr_token.kind != .Token_EOF {
			indices[1] = parse_expr(p, false)
		}
	case .Token_Comma, .Token_Colon:
		interval_kind = p.tokens[advance_token(p)].kind
		is_interval = true
		if p.curr_token.kind != .Token_CloseBracket && p.curr_token.kind != .Token_EOF {
			indices[1] = parse_expr(p, false)
		}
	case:
	}

	p.expr_level -= 1
	close := expect_token_ptr(p, .Token_CloseBracket)

	if is_interval {
		if interval_kind == .Token_Comma {
			if indices[0] == nil || indices[1] == nil {
				syntax_error(p, open^, "Matrix index expressions require both row and column indices")
			}
			parse_check_or_return(p, operand^, "matrix index expression")
			operand^ = ast_matrix_index_expr(p, operand^, open^, close^, indices[0], indices[1])
		} else {
			parse_check_or_return(p, operand^, "slice expression")
			operand^ = ast_slice_expr(p, operand^, open^, close^, interval_kind, indices[0], indices[1])
		}
	} else {
		parse_check_or_return(p, operand^, "index expression")
		operand^ = ast_index_expr(p, operand^, indices[0], open, close)
	}
	p.allow_range = prev_allow_range
	return false
}

parse_atom_expr :: proc(p: ^Parser, operand_in: ^Node, lhs_in: bool) -> ^Node {
	operand := operand_in
	lhs := lhs_in
	if operand == nil {
		if p.allow_type {
			return nil
		}
		begin := p.curr_token
		syntax_error(p, begin, "expected an expression")
		fix_advance_to_next_stmt(p)
		operand = ast_bad_expr(p, begin, p.curr_token)
	}

	chain_peak := p.nesting_peak
	loop := true
	for loop {
		prev_operand := operand
		p.nesting_peak = p.nesting_depth

		#partial switch p.curr_token.kind {
		case .Token_OpenParen:
			operand = parse_call_suffix(p, operand)

		case .Token_Period:
			operand = parse_selector_suffix(p, operand)

		case .Token_ArrowRight:
			operand = parse_arrow_suffix(p, operand)

		case .Token_OpenBracket:
			if parse_index_or_slice(p, &operand) {
				continue
			}

		case .Token_Pointer:
			parse_check_or_return(p, operand, "dereference")
			ptr_tok := expect_token_ptr(p, .Token_Pointer)
			operand = ast_deref_expr(p, operand, ptr_tok)

		case .Token_or_return:
			or_tok := expect_token_ptr(p, .Token_or_return)
			operand = ast_or_return_expr(p, operand, or_tok)

		case .Token_or_break, .Token_or_continue:
			operand = parse_or_branch_suffix(p, operand)

		case .Token_OpenBrace:
			if !lhs && is_literal_type(operand) && (p.expr_level >= 0 || (p.allow_unambiguous_literal && is_unambiguous_literal_type(operand))) {
				operand = parse_literal_value(p, operand)
			} else {
				loop = false
			}

		case .Token_Increment, .Token_Decrement:
			if !lhs {
				token := p.tokens[advance_token(p)]
				syntax_error(p, token, "Postfix '%s' operator is not supported", token.text)
			} else {
				loop = false
			}

		case:
			loop = false
		}

		if operand != prev_operand {
			if chain_peak+1 > p.nesting_peak {
				chain_peak += 1
			} else {
				chain_peak = p.nesting_peak
			}
			if chain_peak > MAX_NESTING_DEPTH {
				parse_check_nesting(p, chain_peak, operand_token(p, operand))
			}
		}

		lhs = false
	}

	p.nesting_peak = chain_peak
	return operand
}

parse_unary_expr :: proc(p: ^Parser, lhs: bool) -> ^Node {
	parse_nesting_push(p)

	#partial switch p.curr_token.kind {
	case .Token_transmute, .Token_cast:
		token := &p.tokens[advance_token(p)]
		expect_token_only(p, .Token_OpenParen)
		type_ := parse_type(p)
		// `transmute(T, x)` / `cast(T, x)` comma form (odinc accepts both;
		// the official parser only has the prefix form).
		if allow_token(p, .Token_Comma) {
			expr := parse_expr(p, false)
			expect_token_only(p, .Token_CloseParen)
			return ast_type_cast(p, token, type_, expr)
		}
		expect_token_only(p, .Token_CloseParen)
		expr := parse_unary_expr(p, lhs)
		parse_nesting_pop(p)
		return ast_type_cast(p, token, type_, expr)

	case .Token_auto_cast:
		token := &p.tokens[advance_token(p)]
		expr := parse_unary_expr(p, lhs)
		parse_nesting_pop(p)
		return ast_auto_cast(p, token, expr)

	case .Token_Add, .Token_Sub, .Token_Xor, .Token_And, .Token_Not, .Token_MulMul, .Token_Mul:
		token := &p.tokens[advance_token(p)]
		if token.kind == .Token_Not {
			skip_possible_newline(p)
		}
		expr := parse_unary_expr(p, lhs)
		parse_nesting_pop(p)
		return ast_unary_expr(p, token, expr)

	case .Token_Increment, .Token_Decrement:
		token := &p.tokens[advance_token(p)]
		syntax_error(p, token^, "Unary '%s' operator is not supported", token.text)
		expr := parse_unary_expr(p, lhs)
		parse_nesting_pop(p)
		return ast_unary_expr(p, token, expr)

	case .Token_Period:
		token := expect_token_ptr(p, .Token_Period)
		ident := parse_ident(p)
		parse_nesting_pop(p)
		return ast_implicit_selector_expr(p, token, ident)
	}

	outer_peak := p.nesting_peak
	p.nesting_peak = p.nesting_depth

	operand := parse_operand(p, lhs)
	expr := parse_atom_expr(p, operand, lhs)

	if outer_peak > p.nesting_peak {
		p.nesting_peak = outer_peak
	}
	parse_nesting_pop(p)
	return expr
}

is_ast_range :: proc(expr: ^Node) -> bool {
	if expr == nil {
		return false
	}
	if expr.kind != .Binary_Expr {
		return false
	}
	return is_token_range(expr.op)
}

token_precedence :: #force_inline proc(p: ^Parser, t: Kind) -> int {
	#partial switch t {
	case .Token_Question, .Token_if, .Token_when, .Token_or_else:
		return 1
	case .Token_Ellipsis, .Token_RangeFull, .Token_RangeHalf:
		if !p.allow_range {
			return 0
		}
		return 2
	case .Token_CmpOr:
		return 3
	case .Token_CmpAnd:
		return 4
	case .Token_CmpEq, .Token_NotEq, .Token_Lt, .Token_Gt, .Token_LtEq, .Token_GtEq:
		return 5
	case .Token_in, .Token_not_in:
		if p.expr_level < 0 && !p.allow_in_expr {
			return 0
		}
		return 6
	case .Token_Add, .Token_Sub, .Token_Or, .Token_Xor:
		return 6
	case .Token_Mul, .Token_Quo, .Token_Mod, .Token_ModMod, .Token_And, .Token_AndNot, .Token_Shl, .Token_Shr:
		return 7
	}
	return 0
}

parse_binary_expr :: proc(p: ^Parser, lhs_in: bool, prec_in: int) -> ^Node {
	lhs := lhs_in
	outer_peak := p.nesting_peak
	p.nesting_peak = p.nesting_depth

	expr := parse_unary_expr(p, lhs)
	chain_peak := p.nesting_peak
	for {
		op_prec := token_precedence(p, p.curr_token.kind)
		if op_prec < prec_in {
			break
		}
		op := p.curr_token
		expect_operator(p)

		p.nesting_depth += 1
		p.nesting_peak = p.nesting_depth

		if op.kind == .Token_Question {
			cond := parse_expect_operand(p, expr, op)
			x := parse_expr(p, lhs)
			x = parse_expect_operand(p, x, p.curr_token)
			expect_token_only(p, .Token_Colon)
			y := parse_expr(p, lhs)
			y = parse_expect_operand(p, y, p.curr_token)
			expr = ast_ternary_if_expr(p, x, cond, y)
		} else if op.kind == .Token_if || op.kind == .Token_when {
			x := parse_expect_operand(p, expr, op)
			cond := parse_expr(p, lhs)
			cond = parse_expect_operand(p, cond, p.curr_token)
			expect_token_only(p, .Token_else)
			y := parse_expr(p, lhs)
			y = parse_expect_operand(p, y, p.curr_token)
			#partial switch op.kind {
			case .Token_if:
				expr = ast_ternary_if_expr(p, x, cond, y)
			case .Token_when:
				expr = ast_ternary_when_expr(p, x, cond, y)
			case:
			}
		} else {
			right := parse_binary_expr(p, false, op_prec + 1)
			if right == nil {
				syntax_error(p, op, "Expected expression on the right-hand side of the binary operator '%s'", op.text)
			}
			if op.kind == .Token_or_else {
				expr = parse_expect_operand(p, expr, op)
				expr = ast_or_else_expr(p, expr, &op, right)
			} else {
				expr = ast_binary_expr(p, &op, expr, right)
			}
		}

		p.nesting_depth -= 1
		if chain_peak+1 > p.nesting_peak {
			chain_peak += 1
		} else {
			chain_peak = p.nesting_peak
		}
		if chain_peak > MAX_NESTING_DEPTH {
			parse_check_nesting(p, chain_peak, op)
		}

		lhs = false
	}
	if outer_peak > chain_peak {
		p.nesting_peak = outer_peak
	} else {
		p.nesting_peak = chain_peak
	}
	return expr
}

parse_expr :: #force_inline proc(p: ^Parser, lhs: bool) -> ^Node {
	return parse_binary_expr(p, lhs, 1)
}

parse_expr_list :: proc(p: ^Parser, lhs: bool) -> []^Node {
	allow_newline := p.allow_newline
	p.allow_newline = file_allow_newline(p)

	first := parse_expr(p, lhs)
	if p.curr_token.kind != .Token_Comma {
		// Overwhelmingly common: a one-element list needs no growable list.
		p.allow_newline = allow_newline
		return single_list(p.out, first)
	}
	tmp := node_list_make(p.out, 8)
	node_list_push(p.out, &tmp, first)
	for {
		advance_token(p)
		e := parse_expr(p, lhs)
		node_list_push(p.out, &tmp, e)
		if p.curr_token.kind != .Token_Comma {
			break
		}
	}
	p.allow_newline = allow_newline
	return finish_list(p.out, &tmp)
}

parse_lhs_expr_list :: #force_inline proc(p: ^Parser) -> []^Node {
	return parse_expr_list(p, true)
}

parse_rhs_expr_list :: #force_inline proc(p: ^Parser) -> []^Node {
	return parse_expr_list(p, false)
}
