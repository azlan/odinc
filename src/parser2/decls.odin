// EXPERIMENTAL: port of the official parser's statement/declaration grammar
// and the file entry point (parse_stmt, parse_simple_stmt, parse_value_decl,
// parse_if_stmt, parse_for_stmt, parse_switch_stmt, parse_file, ...).
package parser2

import "../diag"
import "../lexer"
import "../lexer2"
import "../source"
import "core:strings"

Stmt_Flag :: enum u8 {
	In,
	Label,
}
Stmt_Flags :: bit_set[Stmt_Flag]

// convert_stmt_to_expr is used where the grammar allows either an expression
// or a simple statement (if/for/switch headers).
convert_stmt_to_expr :: proc(p: ^Parser, statement: ^Node, kind: string) -> ^Node {
	if statement == nil {
		return nil
	}
	#partial switch statement.kind {
	case .Expr_Stmt:
		return statement.a
	case .Assign_Stmt:
		return statement
	case:
		syntax_error(p, p.curr_token, "Expected '%s', found a statement.", kind)
		return ast_bad_expr(p, p.curr_token, p.curr_token)
	}
}

convert_stmt_to_body :: proc(p: ^Parser, stmt: ^Node) -> ^Node {
	if stmt == nil {
		return nil
	}
	if stmt.kind == .Block_Stmt {
		syntax_error(p, token_of_node(stmt), "expected a normal statement rather than a block statement")
		return stmt
	}
	if stmt.kind == .Empty_Stmt {
		syntax_error(p, token_of_node(stmt), "expected a non-empty statement")
	}
	// The wrapper block spans exactly the wrapped statement: using the
	// parser's surrounding tokens here would make a multi-line body look
	// like it starts on its last line (and break the same-line 'do' check).
	open := token_of_node(stmt)
	close := token_of_node(stmt)
	return ast_block_stmt(p, single_list(p.out, stmt), &open, &close)
}

parse_body :: proc(p: ^Parser) -> ^Node {
	prev_expr_level := p.expr_level
	prev_allow_newline := p.allow_newline

	p.expr_level = 0
	open := expect_token_ptr(p, .Token_OpenBrace)
	parse_nesting_push(p)
	stmts := parse_stmt_list(p)
	parse_nesting_pop(p)
	close := expect_token_ptr(p, .Token_CloseBrace)

	p.expr_level = prev_expr_level
	p.allow_newline = prev_allow_newline
	return ast_block_stmt(p, stmts, open, close)
}

ast_on_same_line :: proc(p: ^Parser, x: Token, y: ^Node) -> bool {
	if y == nil {
		return false
	}
	y_line, _ := source.location(p.file, int(y.begin))
	return int(x.line) == y_line
}

parse_do_body :: proc(p: ^Parser, token: Token, msg: string) -> ^Node {
	prev_expr_level := p.expr_level
	prev_allow_newline := p.allow_newline
	p.expr_level = 0
	p.allow_newline = false
	prev_in_do := p.in_do_body
	p.in_do_body = true
	stmt := parse_stmt(p)
	p.in_do_body = prev_in_do
	body := convert_stmt_to_body(p, stmt)
	if token.kind != .Token_Invalid && !ast_on_same_line(p, token, body) {
		syntax_error(p, body == nil ? token : token_of_node(body), "the body of a 'do' must be on the same line as %s", msg)
	}
	p.expr_level = prev_expr_level
	p.allow_newline = prev_allow_newline
	return body
}

parse_control_statement_semicolon_separator :: proc(p: ^Parser) -> bool {
	tok := peek_token(p)
	if tok.kind != .Token_OpenBrace {
		if p.curr_token.kind == .Token_Semicolon && p.curr_token.text != ";" {
			syntax_error(p, token_pos_end(p.tokens[p.prev_index]), "Expected ';', got newline")
		}
		return allow_token(p, .Token_Semicolon)
	}
	if p.curr_token.text == ";" {
		return allow_token(p, .Token_Semicolon)
	}
	return false
}

parse_block_stmt :: proc(p: ^Parser, is_when: bool) -> ^Node {
	skip_possible_newline_for_literal(p)
	if !is_when && p.curr_proc == nil {
		syntax_error(p, p.curr_token, "You cannot use a block statement in the file scope")
		return ast_bad_stmt(p, p.curr_token, p.curr_token)
	}
	return parse_body(p)
}

parse_stmt_list :: proc(p: ^Parser) -> []^Node {
	tmp := node_list_make(p.out, 16)
	for p.curr_token.kind != .Token_case &&
	    p.curr_token.kind != .Token_CloseBrace &&
	    p.curr_token.kind != .Token_EOF {
		stmt := parse_stmt(p)
		if stmt != nil && stmt.kind != .Empty_Stmt {
			node_list_push(p.out, &tmp, stmt)
			if stmt.kind == .Expr_Stmt && stmt.a != nil && stmt.a.kind == .Proc_Lit {
				syntax_error(p, p.curr_token, "Procedure literal evaluated but not used")
			}
		}
	}
	return finish_list(p.out, &tmp)
}

parse_if_stmt :: proc(p: ^Parser) -> ^Node {
	if p.curr_proc == nil {
		syntax_error(p, p.curr_token, "You cannot use an if statement in the file scope")
		return ast_bad_stmt(p, p.curr_token, p.curr_token)
	}

	token := expect_token(p, .Token_if)
	init: ^Node
	cond: ^Node
	body: ^Node
	else_stmt: ^Node

	prev_level := p.expr_level
	p.expr_level = -1
	prev_allow_in_expr := p.allow_in_expr
	p.allow_in_expr = true

	if allow_token(p, .Token_Semicolon) {
		cond = parse_expr(p, false)
	} else {
		init = parse_simple_stmt(p, {})
		if parse_control_statement_semicolon_separator(p) {
			cond = parse_expr(p, false)
		} else {
			cond = convert_stmt_to_expr(p, init, "boolean expression")
			init = nil
		}
	}

	p.expr_level = prev_level
	p.allow_in_expr = prev_allow_in_expr

	if cond == nil {
		syntax_error(p, p.curr_token, "Expected condition for if statement")
	}

	if allow_token(p, .Token_do) {
		body = parse_do_body(p, token, "the if statement")
	} else {
		body = parse_block_stmt(p, false)
	}

	skip_possible_newline_for_literal(p)

	if p.curr_token.kind == .Token_else {
		else_token := expect_token(p, .Token_else)
		#partial switch p.curr_token.kind {
		case .Token_if:
			parse_nesting_push(p)
			else_stmt = parse_if_stmt(p)
			parse_nesting_pop(p)
		case .Token_when:
			// odinc extension: `else when` chains like `else if` (the
			// production parser accepts it; the official parser does not).
			parse_nesting_push(p)
			else_stmt = parse_when_stmt(p)
			parse_nesting_pop(p)
		case .Token_OpenBrace:
			else_stmt = parse_block_stmt(p, false)
		case .Token_do:
			expect_token_only(p, .Token_do)
			else_stmt = parse_do_body(p, else_token, "'else'")
		case:
			syntax_error(p, p.curr_token, "Expected if statement block statement")
			else_stmt = ast_bad_stmt(p, p.curr_token, peek_raw_token(p))
		}
	}

	return ast_if_stmt(p, &token, init, cond, body, else_stmt)
}

parse_when_stmt :: proc(p: ^Parser) -> ^Node {
	token := expect_token(p, .Token_when)
	cond: ^Node
	body: ^Node
	else_stmt: ^Node

	prev_level := p.expr_level
	p.expr_level = -1
	prev_allow_in_expr := p.allow_in_expr
	p.allow_in_expr = true

	cond = parse_expr(p, false)

	p.allow_in_expr = prev_allow_in_expr
	p.expr_level = prev_level

	if cond == nil {
		syntax_error(p, p.curr_token, "Expected condition for when statement")
	}

	was_in_when_statement := p.in_when_statement
	p.in_when_statement = true
	if allow_token(p, .Token_do) {
		body = parse_do_body(p, token, "then when statement")
	} else {
		body = parse_block_stmt(p, true)
	}

	skip_possible_newline_for_literal(p)
	if p.curr_token.kind == .Token_else {
		else_token := expect_token(p, .Token_else)
		#partial switch p.curr_token.kind {
		case .Token_when:
			parse_nesting_push(p)
			else_stmt = parse_when_stmt(p)
			parse_nesting_pop(p)
		case .Token_OpenBrace:
			else_stmt = parse_block_stmt(p, true)
		case .Token_do:
			expect_token_only(p, .Token_do)
			else_stmt = parse_do_body(p, else_token, "'else'")
		case:
			syntax_error(p, p.curr_token, "Expected when statement block statement")
			else_stmt = ast_bad_stmt(p, p.curr_token, peek_raw_token(p))
		}
	}
	p.in_when_statement = was_in_when_statement

	return ast_when_stmt(p, token, cond, body, else_stmt)
}

parse_return_stmt :: proc(p: ^Parser) -> ^Node {
	token := expect_token(p, .Token_return)

	if p.curr_proc == nil {
		syntax_error(p, p.curr_token, "You cannot use a return statement in the file scope")
		return ast_bad_stmt(p, token, p.curr_token)
	}
	if p.expr_level > 0 {
		syntax_error(p, p.curr_token, "You cannot use a return statement within an expression")
		return ast_bad_stmt(p, token, p.curr_token)
	}

	tmp := node_list_make(p.out, 8)
	for p.curr_token.kind != .Token_Semicolon && p.curr_token.kind != .Token_CloseBrace {
		arg := parse_expr(p, false)
		node_list_push(p.out, &tmp, arg)
		if p.curr_token.kind != .Token_Comma || p.curr_token.kind == .Token_EOF {
			break
		}
		advance_token(p)
	}
	results := finish_list(p.out, &tmp)
	expect_semicolon(p)
	return ast_return_stmt(p, token, results)
}

parse_for_stmt :: proc(p: ^Parser) -> ^Node {
	if p.curr_proc == nil {
		syntax_error(p, p.curr_token, "You cannot use a for statement in the file scope")
		return ast_bad_stmt(p, p.curr_token, p.curr_token)
	}

	token := expect_token(p, .Token_for)

	init: ^Node
	cond: ^Node
	post: ^Node
	body: ^Node
	is_range := false

	if p.curr_token.kind != .Token_OpenBrace && p.curr_token.kind != .Token_do {
		prev_level := p.expr_level
		p.expr_level = -1
		// NOTE: the C++ original restores expr_level with a defer; this block
		// is structured so the restore happens on every path instead of
		// relying on Odin's if-scope defer semantics.
		range_skip := false

		if p.curr_token.kind == .Token_in {
			in_token := expect_token(p, .Token_in)
			syntax_error(p, in_token, "Prefer 'for _ in' over 'for in'")
			prev_allow_range := p.allow_range
			prev_ual := p.allow_unambiguous_literal
			p.allow_range = true
			p.allow_unambiguous_literal = true
			rhs := parse_expr(p, false)
			p.allow_unambiguous_literal = prev_ual
			p.allow_range = prev_allow_range
			if allow_token(p, .Token_do) {
				body = parse_do_body(p, token, "the for statement")
			} else {
				body = parse_block_stmt(p, false)
			}
			p.expr_level = prev_level
			empty: []^Node
			return ast_range_stmt(p, token, init, empty, in_token, rhs, body)
		}

		if p.curr_token.kind != .Token_Semicolon {
			cond = parse_simple_stmt(p, {.In})
			if cond != nil && cond.kind == .Assign_Stmt && cond.op == .Token_in {
				is_range = true
			}
		}

		if !is_range && parse_control_statement_semicolon_separator(p) {
			init = cond
			cond = nil

			if p.curr_token.kind == .Token_OpenBrace || p.curr_token.kind == .Token_do {
				syntax_error(p, p.curr_token, "Expected ';', followed by a condition expression and post statement, or 'x in y' style loop, got %s", token_to_string(p.curr_token))
			} else {
				if p.curr_token.kind != .Token_Semicolon {
					if p.curr_token.kind == .Token_Ident {
						next_token := peek_token(p)
						if next_token.kind == .Token_in || next_token.kind == .Token_Comma {
							cond = parse_simple_stmt(p, {.In})
							if cond != nil && cond.kind == .Assign_Stmt && cond.op == .Token_in {
								is_range = true
							}
							range_skip = true
						}
					}
					if !range_skip {
						cond = parse_simple_stmt(p, {})
					}
				}

				if !range_skip {
					if p.curr_token.text != ";" {
						syntax_error(p, p.curr_token, "Expected ';', got %s", token_to_string(p.curr_token))
					} else {
						expect_token_only(p, .Token_Semicolon)
					}

					if p.curr_token.kind != .Token_OpenBrace && p.curr_token.kind != .Token_do {
						post = parse_simple_stmt(p, {})
					}
				}
			}
		}
		p.expr_level = prev_level
	}

	if allow_token(p, .Token_do) {
		body = parse_do_body(p, token, "the for statement")
	} else {
		body = parse_block_stmt(p, false)
	}

	if is_range && cond != nil && cond.kind == .Assign_Stmt {
		in_token := Token{kind = cond.op, pos = u32(cond.begin), line = 0}
		vals := cond.list
		rhs: ^Node
		if len(cond.list2) > 0 {
			rhs = cond.list2[0]
		}
		return ast_range_stmt(p, token, init, vals, in_token, rhs, body)
	}

	cond = convert_stmt_to_expr(p, cond, "boolean expression")
	if init != nil && cond == nil && post == nil {
		syntax_error(p, p.curr_token, "'for init; ; {' without an explicit condition nor post statement is not allowed, please prefer something like 'for init; true; /**/{'")
	}

	return ast_for_stmt(p, token, init, cond, post, body)
}

parse_case_clause :: proc(p: ^Parser, is_type: bool) -> ^Node {
	parse_nesting_push(p)
	defer parse_nesting_pop(p)

	token := p.curr_token
	expect_token_only(p, .Token_case)
	prev_allow_range := p.allow_range
	prev_allow_in_expr := p.allow_in_expr
	p.allow_range = !is_type
	p.allow_in_expr = !is_type
	list: []^Node
	if p.curr_token.kind != .Token_Colon {
		list = parse_rhs_expr_list(p)
	}
	p.allow_range = prev_allow_range
	p.allow_in_expr = prev_allow_in_expr
	expect_token_only(p, .Token_Colon)
	stmts := parse_stmt_list(p)
	return ast_case_clause(p, token, list, stmts)
}

parse_switch_stmt :: proc(p: ^Parser) -> ^Node {
	if p.curr_proc == nil {
		syntax_error(p, p.curr_token, "You cannot use a switch statement in the file scope")
		return ast_bad_stmt(p, p.curr_token, p.curr_token)
	}

	token := expect_token_ptr(p, .Token_switch)
	init: ^Node
	tag: ^Node
	is_type_switch := false
	list_tmp := node_list_make(p.out, 8)

	if p.curr_token.kind != .Token_OpenBrace {
		prev_level := p.expr_level
		p.expr_level = -1

		if p.curr_token.kind == .Token_in {
			in_token := expect_token(p, .Token_in)
			syntax_error(p, in_token, "Prefer 'switch _ in' over 'switch in'")
			lhs_tmp := node_list_make(p.out, 1)
			rhs_tmp := node_list_make(p.out, 1)
			blank_token := token
			blank_token.kind = .Token_Ident
			blank_token.text = "_"
			node_list_push(p.out, &lhs_tmp, ast_ident(p, blank_token^))
			node_list_push(p.out, &rhs_tmp, parse_expr(p, true))
			tag = ast_assign_stmt(p, token, finish_list(p.out, &lhs_tmp), finish_list(p.out, &rhs_tmp))
			is_type_switch = true
		} else {
			tag = parse_simple_stmt(p, {.In})
			if tag != nil && tag.kind == .Assign_Stmt && tag.op == .Token_in {
				is_type_switch = true
			} else if parse_control_statement_semicolon_separator(p) {
				init = tag
				tag = nil
				if p.curr_token.kind != .Token_OpenBrace {
					tag = parse_simple_stmt(p, {})
				}
			}
		}
		p.expr_level = prev_level
	}
	skip_possible_newline(p)
	open := expect_token_ptr(p, .Token_OpenBrace)

	parse_nesting_push(p)
	for p.curr_token.kind == .Token_case {
		node_list_push(p.out, &list_tmp, parse_case_clause(p, is_type_switch))
	}
	parse_nesting_pop(p)

	close := expect_token_ptr(p, .Token_CloseBrace)
	body := ast_block_stmt(p, finish_list(p.out, &list_tmp), open, close)

	if is_type_switch {
		n := new_node(p.out, .Type_Switch_Stmt, token.pos)
		n.a = tag
		n.c = body
		return n
	}
	tag = convert_stmt_to_expr(p, tag, "switch expression")
	return ast_switch_stmt(p, token^, init, tag, body)
}

parse_defer_stmt :: proc(p: ^Parser) -> ^Node {
	if p.curr_proc == nil {
		syntax_error(p, p.curr_token, "You cannot use a defer statement in the file scope")
		return ast_bad_stmt(p, p.curr_token, p.curr_token)
	}

	token := expect_token(p, .Token_defer)
	stmt := parse_stmt(p)
	if stmt != nil {
		#partial switch stmt.kind {
		case .Empty_Stmt:
			syntax_error(p, token, "Empty statement after defer (e.g. ';')")
		case .Defer_Stmt:
			syntax_error(p, token, "You cannot defer a defer statement")
			stmt = stmt.a
		case .Return_Stmt:
			syntax_error(p, token, "You cannot defer a return statement")
		case:
		}
	}
	return ast_defer_stmt(p, token, stmt)
}

parse_import_decl :: proc(p: ^Parser, kind: int) -> ^Node {
	token := expect_token(p, .Token_import)
	import_name: Token

	#partial switch p.curr_token.kind {
	case .Token_Ident:
		import_name = p.tokens[advance_token(p)]
	case:
		import_name.pos = p.curr_token.pos
	}

	file_path := expect_token_after(p, .Token_String, "import")

	s: ^Node
	if p.curr_proc != nil {
		syntax_error(p, import_name, "Cannot use 'import' within a procedure. This must be done at the file scope")
		s = ast_bad_decl(p, import_name, file_path)
	} else {
		s = ast_import_decl(p, token, file_path, import_name)
	}

	if p.in_when_statement {
		syntax_error(p, import_name, "Cannot use 'import' within a 'when' statement. Prefer using the file suffixes (e.g. foo_windows.odin) or '#+build' tags")
	}
	if kind != 0 {
		syntax_error(p, import_name, "'using import' is not allowed, please use the import name explicitly")
	}

	expect_semicolon(p)
	return s
}

parse_foreign_block :: proc(p: ^Parser, token: Token) -> ^Node {
	foreign_library: ^Node
	if p.curr_token.kind == .Token_OpenBrace {
		foreign_library = ast_ident(p, Token{kind = .Token_Ident, text = "_"})
	} else {
		foreign_library = parse_ident(p)
	}

	prev_in_foreign_block := p.in_foreign_block
	p.in_foreign_block = true
	// Restore at procedure exit (proc-scope defer, not if-scope).
	defer {
		p.in_foreign_block = prev_in_foreign_block
	}

	skip_possible_newline_for_literal(p)
	open := expect_token_ptr(p, .Token_OpenBrace)

	decls_tmp := node_list_make(p.out, 8)
	for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
		decl := parse_stmt(p)
		if decl == nil {
			continue
		}
		// Foreign entries may be comma separated.
		allow_token(p, .Token_Comma)
		#partial switch decl.kind {
		case .Empty_Stmt, .Bad_Stmt, .Bad_Decl:
			// already reported
		case .Value_Decl, .When_Stmt:
			node_list_push(p.out, &decls_tmp, decl)
		case:
			syntax_error(p, p.curr_token, "Foreign blocks only allow procedure and variable declarations")
		}
	}

	close := expect_token_ptr(p, .Token_CloseBrace)
	body := ast_block_stmt(p, finish_list(p.out, &decls_tmp), open, close)
	decl := ast_foreign_block_decl(p, token, foreign_library, body)
	expect_semicolon(p)
	return decl
}

parse_foreign_decl :: proc(p: ^Parser) -> ^Node {
	token := expect_token(p, .Token_foreign)

	#partial switch p.curr_token.kind {
	case .Token_Ident, .Token_OpenBrace:
		return parse_foreign_block(p, token)
	case .Token_import:
		expect_token_only(p, .Token_import)
		lib_name: Token
		#partial switch p.curr_token.kind {
		case .Token_Ident:
			lib_name = p.tokens[advance_token(p)]
		case:
			lib_name.pos = token.pos
		}
		if lib_name.kind == .Token_Ident && lib_name.text == "_" {
			syntax_error(p, lib_name, "Illegal foreign import name: '_'")
		}

		paths_tmp := node_list_make(p.out, 1)
		if allow_token(p, .Token_OpenBrace) {
			for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
				path := parse_expr(p, false)
				node_list_push(p.out, &paths_tmp, path)
				if !allow_field_separator(p) {
					break
				}
			}
			expect_closing_brace_of_field_list(p)
		} else {
			path := expect_token_ptr(p, .Token_String)
			node_list_push(p.out, &paths_tmp, ast_basic_lit(p, path))
		}

		s: ^Node
		if paths_tmp.len == 0 {
			syntax_error(p, lib_name, "foreign import without any paths")
			s = ast_bad_decl(p, lib_name, p.curr_token)
		} else if p.curr_proc != nil {
			syntax_error(p, lib_name, "You cannot use foreign import within a procedure. This must be done at the file scope")
			s = ast_bad_decl(p, lib_name, p.curr_token)
		} else {
			s = ast_foreign_import_decl(p, token, finish_list(p.out, &paths_tmp), lib_name)
		}
		expect_semicolon(p)
		return s
	}

	syntax_error(p, token, "Invalid foreign declaration")
	return ast_bad_decl(p, token, p.curr_token)
}

parse_attribute :: proc(p: ^Parser, token: Token, open_kind: Kind, close_kind: Kind) -> ^Node {
	elems_tmp := node_list_make(p.out, 8)
	open: Token
	close: Token

	if p.curr_token.kind == .Token_Ident {
		node_list_push(p.out, &elems_tmp, parse_ident(p))
	} else {
		open = expect_token(p, open_kind)
		p.expr_level += 1
		if p.curr_token.kind != close_kind {
			for p.curr_token.kind != close_kind && p.curr_token.kind != .Token_EOF {
				elem := parse_ident(p)
				if p.curr_token.kind == .Token_Eq {
					eq := expect_token_ptr(p, .Token_Eq)
					value := parse_value(p)
					elem = ast_field_value(p, elem, value, eq)
				}
				node_list_push(p.out, &elems_tmp, elem)
				if !allow_field_separator(p) {
					break
				}
			}
		}
		p.expr_level -= 1
		close = expect_closing(p, close_kind, "attribute")
	}
	attribute := ast_attribute(p, token, open, close, finish_list(p.out, &elems_tmp))

	skip_possible_newline(p)
	decl := parse_stmt(p)
	if decl != nil {
		#partial switch decl.kind {
		case .Value_Decl, .Foreign_Block_Decl, .Foreign_Import_Decl, .Import_Decl:
			if decl.attributes == 0 {
				set := make([]^Node, 1)
				set[0] = attribute
				append(&p.out.attr_sets, set)
				decl.attributes = u32(len(p.out.attr_sets))
			} else {
				old := p.out.attr_sets[decl.attributes - 1]
				attrs := make([]^Node, len(old) + 1)
				copy(attrs, old)
				attrs[len(old)] = attribute
				delete(old)
				p.out.attr_sets[decl.attributes - 1] = attrs
			}
		case:
			syntax_error(p, token_of_node(decl), "Expected a value or foreign declaration after an attribute")
			return ast_bad_stmt(p, token, p.curr_token)
		}
	}
	return decl
}

parse_branch_stmt :: proc(p: ^Parser) -> ^Node {
	token := p.tokens[advance_token(p)]
	label: ^Node
	if token.kind != .Token_fallthrough && p.curr_token.kind == .Token_Ident {
		label = parse_ident(p)
	}
	s := ast_branch_stmt(p, token, label)
	expect_semicolon(p)
	return s
}

// parse_unrolled_for_loop ports the official `#unroll[(args)] for` handling.
parse_unrolled_for_loop :: proc(p: ^Parser, unroll_token: Token) -> ^Node {
	args_tmp := node_list_make(p.out, 8)
	if allow_token(p, .Token_OpenParen) {
		p.expr_level += 1
		if p.curr_token.kind == .Token_CloseParen {
			syntax_error(p, p.curr_token, "#unroll expected at least 1 argument, got 0")
		} else {
			for p.curr_token.kind != .Token_CloseParen && p.curr_token.kind != .Token_EOF {
				arg := parse_value(p)
				if p.curr_token.kind == .Token_Eq {
					eq := expect_token_ptr(p, .Token_Eq)
					if arg != nil && arg.kind != .Ident {
						syntax_error(p, token_of_node(arg), "Expected an identifier for 'key=value'")
					}
					value := parse_value(p)
					arg = ast_field_value(p, arg, value, eq)
				}
				node_list_push(p.out, &args_tmp, arg)
				if !allow_field_separator(p) {
					break
				}
			}
		}
		p.expr_level -= 1
		_ = expect_closing(p, .Token_CloseParen, "#unroll")
	}

	if p.curr_token.kind != .Token_for {
		expect_token_only(p, .Token_for)
		return ast_bad_stmt(p, unroll_token, p.curr_token)
	}

	loop := parse_for_stmt(p)
	if loop != nil {
		// Like the oracle, the loop's position is the `#unroll` token.
		loop.begin = unroll_token.pos
		#partial switch loop.kind {
		case .Range_Stmt:
			// The arguments ride on the node (list2) for lowering; an empty
			// non-nil list marks a bare `#unroll for`.
			loop.list2 = finish_list(p.out, &args_tmp)
		case .For_Stmt:
			if args_tmp.len == 0 {
				syntax_error(p, unroll_token, "#unroll without a count can only be applied to a 'for in' statement")
				return ast_bad_stmt(p, unroll_token, p.tokens[p.prev_index])
			}
			loop.list2 = finish_list(p.out, &args_tmp)
		}
	}
	return loop
}

parse_using_stmt :: proc(p: ^Parser) -> ^Node {
	token := expect_token(p, .Token_using)
	if p.curr_token.kind == .Token_import {
		return parse_import_decl(p, 1)
	}
	list := parse_lhs_expr_list(p)
	if len(list) == 0 {
		syntax_error(p, token, "Illegal use of 'using' statement")
		expect_semicolon(p)
		return ast_bad_stmt(p, token, p.curr_token)
	}
	if p.curr_token.kind != .Token_Colon {
		expect_semicolon(p)
		return ast_using_stmt(p, token, list)
	}
	expect_token_after(p, .Token_Colon, "identifier list")
	decl := parse_value_decl(p, list)
	if decl != nil && decl.kind == .Value_Decl {
		decl.flags += {.Using}
		return decl
	}
	syntax_error(p, token, "Illegal use of 'using' statement")
	return ast_bad_stmt(p, token, p.curr_token)
}

// parse_stmt wraps parse_stmt_inner so the nesting bookkeeping needs no defer
// (which costs a deferred-call record per statement in this hot path).
parse_stmt :: proc(p: ^Parser) -> ^Node {
	parse_nesting_push(p)
	s := parse_stmt_inner(p)
	parse_nesting_pop(p)
	return s
}

parse_stmt_inner :: proc(p: ^Parser) -> ^Node {
	#partial switch p.curr_token.kind {
	case .Token_context, .Token_proc, .Token_Ident,
	     .Token_Integer, .Token_Float, .Token_Imag, .Token_Rune, .Token_String,
	     .Token_OpenParen, .Token_Pointer, .Token_asm,
	     .Token_Add, .Token_Sub, .Token_Xor, .Token_Not, .Token_And,
	     .Token_Mul, .Token_Increment, .Token_Decrement:
		s := parse_simple_stmt(p, {.Label})
		expect_semicolon(p)
		return s

	case .Token_foreign:
		return parse_foreign_decl(p)

	case .Token_import:
		return parse_import_decl(p, 0)

	case .Token_if:
		return parse_if_stmt(p)
	case .Token_when:
		return parse_when_stmt(p)
	case .Token_for:
		return parse_for_stmt(p)
	case .Token_switch:
		return parse_switch_stmt(p)
	case .Token_defer:
		return parse_defer_stmt(p)
	case .Token_return:
		return parse_return_stmt(p)

	case .Token_break, .Token_continue, .Token_fallthrough:
		return parse_branch_stmt(p)

	case .Token_using:
		return parse_using_stmt(p)

	case .Token_At:
		at := expect_token(p, .Token_At)
		return parse_attribute(p, at, .Token_OpenParen, .Token_CloseParen)

	case .Token_Hash:
		hash_token := expect_token(p, .Token_Hash)
		name := expect_token(p, .Token_Ident)
		tag := name.text
		s: ^Node
		switch tag {
		case "bounds_check":
			s = parse_stmt(p)
			return parse_check_directive_for_statement(p, s, name, STATE_FLAG_BOUNDS_CHECK)
		case "no_bounds_check":
			s = parse_stmt(p)
			return parse_check_directive_for_statement(p, s, name, STATE_FLAG_NO_BOUNDS_CHECK)
		case "type_assert":
			s = parse_stmt(p)
			return parse_check_directive_for_statement(p, s, name, STATE_FLAG_TYPE_ASSERT)
		case "no_type_assert":
			s = parse_stmt(p)
			return parse_check_directive_for_statement(p, s, name, STATE_FLAG_NO_TYPE_ASSERT)
		case "partial":
			s = parse_stmt(p)
			if s != nil {
				#partial switch s.kind {
				case .Switch_Stmt, .Type_Switch_Stmt:
					if s.is_partial {
						syntax_error(p, hash_token, "#partial already applied to a switch statement")
					}
					s.is_partial = true
				case .Empty_Stmt:
					return parse_check_directive_for_statement(p, s, name, 0)
				case:
					syntax_error(p, hash_token, "#partial can only be applied to a switch statement")
				}
			}
			return s
		case "assert", "panic":
			t := ast_basic_directive(p, hash_token, name)
			stmt := ast_expr_stmt(p, parse_call_expr(p, t))
			expect_semicolon(p)
			return stmt
		case "force_inline", "force_no_inline", "must_tail":
			if token_is_newline(p.curr_token) {
				// Standalone directive line: it applies to the next declaration
				// and is dropped, like the production parser's skip_directives.
				return ast_empty_stmt(p, &hash_token)
			}
			expr := parse_inlining_or_tailing_operand(p, name)
			stmt := ast_expr_stmt(p, expr)
			expect_semicolon(p)
			return stmt
		case "unroll":
			return parse_unrolled_for_loop(p, name)
		case "reverse":
			for_stmt := parse_stmt(p)
			if for_stmt != nil && for_stmt.kind == .Range_Stmt && for_stmt.list2 == nil {
				if for_stmt.is_reverse {
					syntax_error(p, hash_token, "#reverse already applied to a 'for in' statement")
				}
				for_stmt.is_reverse = true
			} else {
				// An unrolled loop (list2 set) cannot be reversed either.
				syntax_error(p, hash_token, "#reverse can only be applied to a 'for in' statement")
			}
			return for_stmt
		case "include":
			syntax_error(p, hash_token, "#include is not a valid import declaration kind. Did you mean 'import'?")
			s = ast_bad_stmt(p, hash_token, p.curr_token)
		case "define":
			s = ast_bad_stmt(p, hash_token, p.curr_token)
			if name.line == p.curr_token.line {
				call_like := false
				macro_expr: ^Node
				ident := p.curr_token
				if allow_token(p, .Token_Ident) && name.line == p.curr_token.line {
					if p.curr_token.kind == .Token_OpenParen && p.curr_token.pos == ident.pos + u32(len(ident.text)) {
						call_like = true
						_ = parse_call_expr(p, nil)
					}
					if name.line == p.curr_token.line && p.curr_token.kind != .Token_Semicolon {
						macro_expr = parse_expr(p, false)
					}
				}
				syntax_error(p, ident, "#define is not a valid declaration, Odin does not have a C-like preprocessor.")
				if macro_expr == nil || call_like {
					// Note: Odin does not support macros
				} else {
					// Suggestion: Did you mean '<ident> :: <expr>'?
				}
			} else {
				syntax_error(p, hash_token, "#define is not a valid declaration, Odin does not have a C-like preprocessor.")
			}
		case:
			syntax_error(p, hash_token, "Unknown tag directive used: '%s'", tag)
			s = ast_bad_stmt(p, hash_token, p.curr_token)
		}
		fix_advance_to_next_stmt(p)
		return s

	case .Token_OpenBrace:
		p.nesting_depth -= 1
		block := parse_block_stmt(p, false)
		p.nesting_depth += 1
		return block

	case .Token_Semicolon:
		s := ast_empty_stmt(p, &p.curr_token)
		expect_semicolon(p)
		return s

	case .Token_FileTag:
		syntax_error(p, p.curr_token, "Lines starting with #+ (file tags) are only allowed before the package line.")
		return ast_bad_stmt(p, p.curr_token, p.curr_token)

	case .Token_else:
		else_token := p.curr_token
		expect_token_only(p, .Token_else)
		syntax_error(p, else_token, "'else' unattached to an 'if' statement")
		#partial switch p.curr_token.kind {
		case .Token_if:
			return parse_if_stmt(p)
		case .Token_when:
			return parse_when_stmt(p)
		case .Token_OpenBrace:
			return parse_block_stmt(p, true)
		case .Token_do:
			expect_token_only(p, .Token_do)
			return parse_do_body(p, Token{}, "the for statement")
		case:
			fix_advance_to_next_stmt(p)
			return ast_bad_stmt(p, else_token, p.curr_token)
		}
	}

	syntax_error(p, p.curr_token, "Expected a statement, got '%s'", token_to_string(p.curr_token))
	fix_advance_to_next_stmt(p)
	return ast_bad_stmt(p, p.curr_token, p.curr_token)
}

parse_value_decl :: proc(p: ^Parser, names: []^Node) -> ^Node {
	is_mutable := true
	values: []^Node

	type_ := parse_type_or_ident(p)

	if p.curr_token.kind == .Token_Eq || p.curr_token.kind == .Token_Colon {
		sep: Token
		if !is_mutable {
			sep = expect_token_after(p, .Token_Colon, "type")
		} else {
			sep = p.tokens[advance_token(p)]
			is_mutable = sep.kind != .Token_Colon
		}
		values = parse_rhs_expr_list(p)
		if len(values) > len(names) {
			syntax_error(p, p.curr_token, "Too many values on the right hand side of the declaration")
		} else if len(values) < len(names) && !is_mutable {
			syntax_error(p, p.curr_token, "All constant declarations must be defined")
		} else if len(values) == 0 {
			syntax_error(p, p.curr_token, "Expected an expression for this declaration")
		}
	}

	if is_mutable {
		if type_ == nil && len(values) == 0 {
			syntax_error(p, p.curr_token, "Missing variable type or initialization")
			return ast_bad_decl(p, p.curr_token, p.curr_token)
		}
	} else {
		if type_ == nil && len(values) == 0 && len(names) > 0 {
			syntax_error(p, p.curr_token, "Missing constant value")
			return ast_bad_decl(p, p.curr_token, p.curr_token)
		}
	}

	if p.expr_level >= 0 {
		if p.curr_token.kind == .Token_CloseBrace && p.curr_token.line == p.tokens[p.prev_index].line {
			// No semicolon needed before a closing brace on the same line.
		} else if p.in_foreign_block && p.curr_token.kind == .Token_Comma {
			// Foreign variable declarations may be comma separated.
			advance_token(p)
		} else {
			expect_semicolon(p)
		}
	}

	if p.curr_proc == nil {
		if len(values) > 0 && len(names) != len(values) {
			syntax_error(p, token_of_node(values[0]), "Expected %d expressions on the right hand side, got %d\n\tNote: Global declarations do not allow for multi-valued expressions", len(names), len(values))
		}
	}

	return ast_value_decl(p, names, type_, values, is_mutable)
}

parse_simple_stmt :: proc(p: ^Parser, flags: Stmt_Flags) -> ^Node {
	lhs := parse_lhs_expr_list(p)
	token := p.curr_token
	#partial switch token.kind {
	case .Token_Eq, .Token_AddEq, .Token_SubEq, .Token_MulEq, .Token_QuoEq,
	     .Token_ModEq, .Token_ModModEq, .Token_AndEq, .Token_OrEq, .Token_XorEq,
	     .Token_ShlEq, .Token_ShrEq, .Token_AndNotEq, .Token_CmpAndEq, .Token_CmpOrEq:
		if p.curr_proc == nil {
			syntax_error(p, p.curr_token, "You cannot use a simple statement in the file scope")
			return ast_bad_stmt(p, p.curr_token, p.curr_token)
		}
		advance_token(p)
		rhs := parse_rhs_expr_list(p)
		if len(rhs) == 0 {
			syntax_error(p, token, "No right-hand side in assignment statement.")
			return ast_bad_stmt(p, token, p.curr_token)
		}
		return ast_assign_stmt(p, &token, lhs, rhs)

	case .Token_in:
		if .In in flags {
			allow_token(p, .Token_in)
			prev_allow_range := p.allow_range
			prev_ual := p.allow_unambiguous_literal
			p.allow_range = true
			p.allow_unambiguous_literal = true
			expr := parse_expr(p, false)
			p.allow_unambiguous_literal = prev_ual
			p.allow_range = prev_allow_range

			return ast_assign_stmt(p, &token, lhs, single_list(p.out, expr))
		}

	case .Token_Colon:
		expect_token_after(p, .Token_Colon, "identifier list")
		if .Label in flags && len(lhs) == 1 {
			is_partial := false
			is_reverse := false
			is_unroll := false
			partial_token: Token
			if p.curr_token.kind == .Token_Hash {
				// NOTE: purely for error messages
				name := peek_token_n(p, 0)
				if name.kind == .Token_Ident && name.text == "partial" && peek_token_n(p, 1).kind == .Token_switch {
					partial_token = expect_token(p, .Token_Hash)
					expect_token_only(p, .Token_Ident)
					is_partial = true
				} else if name.kind == .Token_Ident && name.text == "reverse" && peek_token_n(p, 1).kind == .Token_for {
					partial_token = expect_token(p, .Token_Hash)
					expect_token_only(p, .Token_Ident)
					is_reverse = true
				} else if name.kind == .Token_Ident && name.text == "unroll" {
					is_unroll = true
				}
			}
			// `parse_stmt` takes `#unroll(...) for` whole, with its arguments.
			stmt_kind := is_unroll ? Kind.Token_for : p.curr_token.kind
			#partial switch stmt_kind {
			case .Token_OpenBrace, .Token_if, .Token_for, .Token_switch:
				name_node := lhs[0]
				label := ast_label_decl(p, token_of_node(name_node), name_node)
				stmt := parse_stmt(p)
				if stmt != nil {
					#partial switch stmt.kind {
					case .Block_Stmt, .If_Stmt, .For_Stmt, .Range_Stmt, .Switch_Stmt, .Type_Switch_Stmt:
						stmt.label = label
					case .Bad_Stmt:
						// its error has been reported
					case:
						syntax_error(p, token, "Labels can only be applied to a loop or switch statement")
					}
					if is_partial {
						#partial switch stmt.kind {
						case .Switch_Stmt, .Type_Switch_Stmt:
							if stmt.is_partial {
								syntax_error(p, partial_token, "#partial already applied to a switch statement")
							}
							stmt.is_partial = true
						case:
							syntax_error(p, partial_token, "Incorrect use of directive, use '%s: #partial switch'", name_node.text)
						}
					} else if is_reverse {
						#partial switch stmt.kind {
						case .Range_Stmt:
							if stmt.is_reverse {
								syntax_error(p, token, "#reverse already applied to a 'for in' statement")
							}
							stmt.is_reverse = true
						case:
							syntax_error(p, token, "#reverse can only be applied to a 'for in' statement")
						}
					}
				}
				return stmt
			}
		}
		return parse_value_decl(p, lhs)
	}

	if len(lhs) > 1 {
		syntax_error(p, token, "Expected 1 expression")
		return ast_bad_stmt(p, token, p.curr_token)
	}
	if len(lhs) == 0 {
		return ast_bad_stmt(p, token, p.curr_token)
	}

	#partial switch token.kind {
	case .Token_Increment, .Token_Decrement:
		advance_token(p)
		syntax_error(p, token, "Postfix '%s' statement is not supported", token.text)
	}

	return ast_expr_stmt(p, lhs[0])
}

// ---------------------------------------------------------------------------
// File entry point

parse_file :: proc(p: ^Parser) -> bool {
	if p.curr_token.kind == .Token_EOF {
		return true
	}

	// Skip comments/file tags before the package declaration.
	first_invalid_token: Token
	first_invalid_token_set := false
	tags := make([dynamic]Token, 0, 8)
	defer delete(tags)
	for p.curr_token.kind != .Token_package && p.curr_token.kind != .Token_EOF {
		if p.curr_token.kind == .Token_Comment {
			advance_token(p)
		} else if p.curr_token.kind == .Token_FileTag {
			append(&tags, p.curr_token)
			advance_token(p)
		} else {
			if !first_invalid_token_set {
				first_invalid_token_set = true
				first_invalid_token = p.curr_token
			}
			advance_token(p)
		}
	}

	if p.curr_token.kind != .Token_package {
		t := p.curr_token
		if first_invalid_token_set {
			t = first_invalid_token
		}
		syntax_error(p, t, "Expected a package declaration at the beginning of the file")
		return false
	}
	if first_invalid_token_set {
		syntax_error(p, first_invalid_token, "Expected only comments or lines starting with '#+' before the package declaration")
		return false
	}

	package_token := expect_token(p, .Token_package)
	if package_token.kind != .Token_package {
		return false
	}
	package_name := expect_token_after(p, .Token_Ident, "package")
	if package_name.kind == .Token_Ident {
		if package_name.text == "_" {
			syntax_error(p, package_name, "Invalid package name '_'")
		} else if !p.package_is_runtime && package_name.text == "runtime" {
			syntax_error(p, package_name, "Use of reserved package name '%s'", package_name.text)
		} else if package_name.text == "builtin" || package_name.text == "intrinsics" {
			syntax_error(p, package_name, "Use of reserved package name '%s'", package_name.text)
		}
	}
	p.out.package_name = package_name.text
	p.out.package_pos = int(package_token.pos)

	// File tags are processed after the package declaration, like the official
	// parser (they were collected from the token stream above; with the
	// production lexer they arrive through the adapter as FileTag tokens too).
	for tag_token in tags {
		text := tag_token.text
		if len(text) >= 2 && text[0] == '#' && text[1] == '+' {
			text = text[2:]
		}
		lc := tag_trim(text)
		if !parse_file_tag(p, lc, tag_token) {
			p.out.is_ignored = true
			return p.error_count == 0
		}
	}

	expect_semicolon(p)

	decls_tmp := node_list_make(p.out, 32)
	if p.error_count == 0 {
		for p.curr_token.kind != .Token_EOF {
			// The production lexer consumes `#+` lines anywhere and records
			// their features, so a tag after the package line (e.g.
			// `#+feature using-stmt`) is processed here instead of erroring
			// as the official parser would.
			if p.curr_token.kind == .Token_FileTag {
				tag_token := p.curr_token
				advance_token(p)
				text := tag_token.text
				if len(text) >= 2 && text[0] == '#' && text[1] == '+' {
					text = text[2:]
				}
				if !parse_file_tag(p, tag_trim(text), tag_token) {
					p.out.is_ignored = true
					p.out.decls = finish_list(p.out, &decls_tmp)
					return p.error_count == 0
				}
				continue
			}
			before := p.curr_index
			stmt := parse_stmt(p)
			if stmt != nil && stmt.kind != .Empty_Stmt {
				node_list_push(p.out, &decls_tmp, stmt)
				if stmt.kind == .Expr_Stmt && stmt.a != nil && stmt.a.kind == .Proc_Lit {
					syntax_error(p, p.curr_token, "Procedure literal evaluated but not used")
				}
			}
			if p.curr_index == before && p.curr_token.kind != .Token_EOF {
				// Safety net: the official parser always makes progress through
				// error recovery; never let the loop spin if a ported path does not.
				advance_token(p)
			}
		}
	}
	p.out.decls = finish_list(p.out, &decls_tmp)

	return p.error_count == 0
}

// parse_official is the parser2 entry point. It mirrors the official
// compiler's parse_file phase (parser.cpp) but is independent from our
// production parser. It is the default frontend (see cmd/odinc); the
// production parser stays available with -parser:production.
//
// `tokens` is the official-shaped stream produced by lexer2 (comments, file
// tags and newline semicolons included). When `lazy` is set, procedure bodies
// the checker may never reach are kept as token spans (see lazy.odin).
parse_official :: proc(file: ^source.File, tokens: []lexer2.Token, diags: ^diag.List, lazy := false) -> (result: File, ok: bool) {
	return parse_official_token_stream(file, tokens, diags, lazy)
}

// parse_official_adapted is the legacy path: adapt the production lexer's
// token stream to the official shape first. Kept as a reference/fallback
// while parser2 is experimental (see -parser2-lexer:legacy).
parse_official_adapted :: proc(file: ^source.File, tokens: []lexer.Token, diags: ^diag.List) -> (result: File, ok: bool) {
	adapted := adapt_tokens(file, tokens)
	defer delete(adapted)
	return parse_official_token_stream(file, adapted, diags, false)
}

@(private)
parse_official_token_stream :: proc(file: ^source.File, tokens: []Token, diags: ^diag.List, lazy: bool) -> (result: File, ok: bool) {
	result = File{}

	if len(tokens) == 0 {
		return result, false
	}

	build_ctx := default_build_context()
	build_ctx.running_tests = test_mode_active
	p := Parser{
		file = file,
		out = &result,
		diags = diags,
		tokens = tokens,
		curr_token = tokens[0],
		allow_newline = true,
		build_ctx = build_ctx,
		// The official parser knows the runtime package by its Package kind;
		// our packages are identified by path.
		package_is_runtime = strings.contains(file.path, "/base/runtime/"),
		lazy_bodies = lazy,
	}
	ok = parse_file(&p)
	result.error_count = p.error_count
	return result, ok
}
