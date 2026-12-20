// EXPERIMENTAL: port of the official parser's operand/type grammar
// (parse_operand, parse_type, parse_proc_type, parse_field_list, ...).
package parser2

// Field item used while collecting a field list before it is classified into
// names/types (official `AstAndFlags`).
Field_Item :: struct {
	node:  ^Node,
	flags: Field_Flags,
}

Proc_Calling_Convention :: enum u8 {
	Invalid,
	Odin,
	Contextless,
	CDecl,
	StdCall,
	FastCall,
	None,
	Naked,
	InlineAsm,
	Win64,
	SysV,
	PreserveNone,
	PreserveMost,
	PreserveAll,
	VectorCall,
	COM,
	Foreign_Block_Default,
}

// Ports of the official ProcInlining / ProcTailing enums, stored on procedure
// literals and call expressions by #force_inline / #force_no_inline /
// #must_tail.
Proc_Inlining :: enum u8 {
	None,
	Inline,
	No_Inline,
}

Proc_Tailing :: enum u8 {
	None,
	Must_Tail,
}

string_value_from_token :: proc(tok: Token) -> string {
	if len(tok.text) >= 2 {
		c := tok.text[0]
		if (c == '"' && tok.text[len(tok.text)-1] == '"') ||
		   (c == '`' && tok.text[len(tok.text)-1] == '`') {
			return tok.text[1:len(tok.text)-1]
		}
	}
	return tok.text
}

string_to_calling_convention :: proc(s: string) -> Proc_Calling_Convention {
	switch s {
	case "odin":          return .Odin
	case "contextless":   return .Contextless
	case "cdecl", "c":    return .CDecl
	case "stdcall", "std": return .StdCall
	case "fastcall", "fast": return .FastCall
	case "none":          return .None
	case "naked":         return .Naked
	case "win64":         return .Win64
	case "sysv":          return .SysV
	case "preserve/none": return .PreserveNone
	case "preserve/most": return .PreserveMost
	case "preserve/all":  return .PreserveAll
	case "vectorcall":    return .VectorCall
	case "com":           return .COM
	case "system":        return .CDecl // Linux target
	}
	return .Invalid
}

// parse_tag_expr parses `#name` or `#name(expr)` (official parse_tag_expr).
parse_tag_expr :: proc(p: ^Parser) -> ^Node {
	hash := expect_token(p, .Token_Hash)
	name := expect_token(p, .Token_Ident)
	n := new_node(p.out, .Basic_Directive, hash.pos)
	n.text = name.text
	if p.curr_token.kind == .Token_OpenParen {
		p.expr_level += 1
		expect_token_only(p, .Token_OpenParen)
		if p.curr_token.kind != .Token_CloseParen {
			n.a = parse_expr(p, false)
		}
		expect_token_only(p, .Token_CloseParen)
		p.expr_level -= 1
	}
	return n
}

PROC_TAG_BOUNDS_CHECK    :: u32(1 << 0)
PROC_TAG_NO_BOUNDS_CHECK :: u32(1 << 1)
PROC_TAG_TYPE_ASSERT     :: u32(1 << 2)
PROC_TAG_NO_TYPE_ASSERT  :: u32(1 << 3)
PROC_TAG_REQUIRE_RESULTS :: u32(1 << 4)
PROC_TAG_OPTIONAL_OK     :: u32(1 << 5)
PROC_TAG_OPTIONAL_ALLOCATOR_ERROR :: u32(1 << 6)

// State flags mirror the official StateFlag_* bits stored on statements and
// blocks (parser.hpp). They are produced by #bounds_check style directives.
STATE_FLAG_BOUNDS_CHECK    :: u32(1 << 0)
STATE_FLAG_NO_BOUNDS_CHECK :: u32(1 << 1)
STATE_FLAG_TYPE_ASSERT     :: u32(1 << 2)
STATE_FLAG_NO_TYPE_ASSERT  :: u32(1 << 3)

parse_proc_tags :: proc(p: ^Parser, tags: ^u32) {
	for p.curr_token.kind == .Token_Hash {
		tag_expr := parse_tag_expr(p)
		tag_name := tag_expr.text
		switch tag_name {
		case "optional_ok":             tags^ |= PROC_TAG_OPTIONAL_OK
		case "optional_allocator_error": tags^ |= PROC_TAG_OPTIONAL_ALLOCATOR_ERROR
		case "require_results":         tags^ |= PROC_TAG_REQUIRE_RESULTS
		case "bounds_check":            tags^ |= PROC_TAG_BOUNDS_CHECK
		case "no_bounds_check":         tags^ |= PROC_TAG_NO_BOUNDS_CHECK
		case "type_assert":             tags^ |= PROC_TAG_TYPE_ASSERT
		case "no_type_assert":          tags^ |= PROC_TAG_NO_TYPE_ASSERT
		case:
			syntax_error(p, p.tokens[p.prev_index], "Unknown procedure type tag #%s", tag_name)
		}
	}
	if tags^ & PROC_TAG_BOUNDS_CHECK != 0 && tags^ & PROC_TAG_NO_BOUNDS_CHECK != 0 {
		syntax_error(p, p.curr_token, "You cannot apply both #bounds_check and #no_bounds_check to a procedure")
	}
	if tags^ & PROC_TAG_TYPE_ASSERT != 0 && tags^ & PROC_TAG_NO_TYPE_ASSERT != 0 {
		syntax_error(p, p.curr_token, "You cannot apply both #type_assert and #no_type_assert to a procedure")
	}
}

// parse_inlining_or_tailing_operand ports the #force_inline /
// #force_no_inline / #must_tail operand wrappers.
parse_inlining_or_tailing_operand :: proc(p: ^Parser, token: Token) -> ^Node {
	expr := parse_unary_expr(p, false)
	if expr == nil {
		return parse_expect_operand(p, expr, p.curr_token)
	}
	e := strip_or_return_expr(expr)
	if e == nil {
		return expr
	}
	if e.kind != .Proc_Lit && e.kind != .Call_Expr && e.kind != .Proc_Type {
		syntax_error(p, token_of_node(expr), "%s must be followed by a procedure literal or call", token.text)
		return ast_bad_expr(p, token, p.curr_token)
	}
	if token.kind == .Token_Ident {
		pi := Proc_Inlining.None
		pt := Proc_Tailing.None
		switch token.text {
		case "force_inline":    pi = .Inline
		case "force_no_inline": pi = .No_Inline
		case "must_tail":       pt = .Must_Tail
		}

		if pi != .None {
			if e.kind == .Proc_Lit {
				if e.inlining != .None && e.inlining != pi {
					syntax_error(p, token_of_node(expr), "Cannot apply both '#force_inline' and '#force_no_inline' to a procedure literal")
				}
				e.inlining = pi
			} else if e.kind == .Call_Expr {
				if e.inlining != .None && e.inlining != pi {
					syntax_error(p, token_of_node(expr), "Cannot apply both '#force_inline' and '#force_no_inline' to a procedure call")
				}
				e.inlining = pi
			}
		}

		if pt != .None {
			if e.kind == .Proc_Lit {
				syntax_error(p, token_of_node(expr), "'#must_call' can only be applied to a procedure call, not the procedure literal")
				e.tailing = pt
			} else if e.kind == .Call_Expr {
				e.tailing = pt
			}
		}
	}
	return expr
}

strip_or_return_expr :: proc(expr_in: ^Node) -> ^Node {
	expr := expr_in
	for expr != nil {
		#partial switch expr.kind {
		case .Or_Return_Expr, .Or_Branch_Expr, .Paren_Expr:
			expr = expr.a
		case:
			return expr
		}
	}
	return expr
}

// parse_check_directive_for_statement ports the official helper that attaches
// #bounds_check / #no_bounds_check / #type_assert / #no_type_assert to a
// statement or block.
parse_check_directive_for_statement :: proc(p: ^Parser, s_in: ^Node, tag_token: Token, state_flag: u32) -> ^Node {
	s := s_in
	name := tag_token.text

	if s == nil {
		syntax_error(p, tag_token, "Invalid operand for #%s", name)
		return nil
	}

	if s.kind == .Empty_Stmt {
		if s.text == "\n" {
			syntax_error(p, tag_token, "#%s cannot be followed by a newline", name)
		} else {
			syntax_error(p, tag_token, "#%s cannot be applied to an empty statement ';'", name)
		}
	}

	if s.state_flags & state_flag != 0 {
		syntax_error(p, tag_token, "#%s has been applied multiple times", name)
	}
	s.state_flags |= state_flag

	switch state_flag {
	case STATE_FLAG_BOUNDS_CHECK:
		if s.state_flags & STATE_FLAG_NO_BOUNDS_CHECK != 0 {
			syntax_error(p, tag_token, "#bounds_check and #no_bounds_check cannot be applied together")
		}
	case STATE_FLAG_NO_BOUNDS_CHECK:
		if s.state_flags & STATE_FLAG_BOUNDS_CHECK != 0 {
			syntax_error(p, tag_token, "#bounds_check and #no_bounds_check cannot be applied together")
		}
	case STATE_FLAG_TYPE_ASSERT:
		if s.state_flags & STATE_FLAG_NO_TYPE_ASSERT != 0 {
			syntax_error(p, tag_token, "#type_assert and #no_type_assert cannot be applied together")
		}
	case STATE_FLAG_NO_TYPE_ASSERT:
		if s.state_flags & STATE_FLAG_TYPE_ASSERT != 0 {
			syntax_error(p, tag_token, "#type_assert and #no_type_assert cannot be applied together")
		}
	}

	#partial switch s.kind {
	case .Block_Stmt, .If_Stmt, .When_Stmt, .For_Stmt, .Range_Stmt, .Switch_Stmt,
	     .Type_Switch_Stmt, .Return_Stmt, .Defer_Stmt, .Assign_Stmt:
		// Okay
	case .Value_Decl:
		if !s.is_mutable {
			syntax_error(p, tag_token, "#%s may only be applied to a variable declaration, and not a constant value declaration", name)
		}
	case:
		syntax_error(p, tag_token, "#%s may only be applied to the following statements: '{}', 'if', 'when', 'for', 'switch', 'return', 'defer', assignment, variable declaration", name)
	}

	return s
}

// parse_operand is the "prefix" half of the expression grammar: it handles the
// tokens that can begin an operand, including type forms (official
// parse_operand, parser.cpp ~3098-3885).
parse_operand :: proc(p: ^Parser, lhs: bool) -> ^Node {
	#partial switch p.curr_token.kind {
	case .Token_Ident:
		return parse_ident(p)

	case .Token_Uninit:
		return ast_uninit(p, expect_token(p, .Token_Uninit))

	case .Token_context:
		return ast_implicit(p, expect_token(p, .Token_context))

	case .Token_Integer, .Token_Float, .Token_Imag, .Token_Rune, .Token_String:
		// Hot path: build the Basic_Lit node straight from the token instead
		// of copying the Token into ast_basic_lit.
		tok := &p.tokens[advance_token(p)]
		n := new_node(p.out, .Basic_Lit, tok.pos)
		n.text = tok.text
		n.end = tok.end
		return n

	case .Token_OpenBrace:
		if !lhs {
			return parse_literal_value(p, nil)
		}

	case .Token_OpenParen:
		open := expect_token_ptr(p, .Token_OpenParen)
		if p.tokens[p.prev_index].kind == .Token_CloseParen {
			close := expect_token(p, .Token_CloseParen)
			syntax_error(p, open^, "Invalid parentheses expression with no inside expression")
			return ast_bad_expr(p, open^, close)
		}

		prev_expr_level := p.expr_level
		allow_newline := p.allow_newline
		if p.expr_level < 0 {
			p.allow_newline = false
		}
		p.expr_level = max(p.expr_level, 0) + 1
		operand := parse_expr(p, false)
		p.allow_newline = allow_newline
		p.expr_level = prev_expr_level

		close := expect_token_ptr(p, .Token_CloseParen)
		return ast_paren_expr(p, operand, open, close)

	case .Token_distinct:
		token := expect_token_ptr(p, .Token_distinct)
		return ast_distinct_type(p, token, parse_type(p))

	case .Token_Hash:
		token := expect_token_ptr(p, .Token_Hash)
		name := expect_token(p, .Token_Ident)
		switch name.text {
		case "type":
			return ast_helper_type(p, token, parse_type(p))

		case "simd":
			tag := ast_basic_directive(p, token^, name)
			original_type := parse_type(p)
			type_ := unparen_expr(original_type)
			if type_ == nil || type_.kind != .Array_Type {
				syntax_error(p, type_ == nil ? token^ : token_of_node(type_), "Expected a fixed array type after #%s", name.text)
			} else {
				type_.d = tag
			}
			return original_type

		case "soa":
			tag := ast_basic_directive(p, token^, name)
			original_type := parse_type(p)
			type_ := unparen_expr(original_type)
			ok := false
			if type_ != nil {
				#partial switch type_.kind {
				case .Array_Type, .Dynamic_Array_Type, .Pointer_Type, .Fixed_Capacity_Dynamic_Array_Type:
					ok = true
					type_.d = tag
				}
			}
			if !ok {
				syntax_error(p, type_ == nil ? token^ : token_of_node(type_), "Expected an array or pointer type after #%s", name.text)
			}
			return original_type

		case "row_major", "column_major":
			original_type := parse_type(p)
			type_ := unparen_expr(original_type)
			if type_ != nil && type_.kind == .Matrix_Type {
				type_.text = name.text
			} else {
				syntax_error(p, type_ == nil ? token^ : token_of_node(type_), "Expected a matrix type after #%s", name.text)
			}
			return original_type

		case "partial":
			tag := ast_basic_directive(p, token^, name)
			original_expr := parse_expr(p, lhs)
			expr := unparen_expr(original_expr)
			if expr == nil {
				syntax_error(p, name, "Expected a compound literal after #%s", name.text)
				return ast_bad_expr(p, token^, name)
			}
			if expr.kind == .Compound_Lit {
				expr.d = tag
			} else {
				syntax_error(p, token_of_node(expr), "Expected a compound literal after #%s", name.text)
			}
			return original_expr

		case "sparse":
			tag := ast_basic_directive(p, token^, name)
			original_type := parse_type(p)
			type_ := unparen_expr(original_type)
			if type_ != nil && type_.kind == .Array_Type {
				type_.d = tag
			} else {
				syntax_error(p, type_ == nil ? token^ : token_of_node(type_), "Expected an enumerated array type after #%s", name.text)
			}
			return original_type

		case "bounds_check", "no_bounds_check", "type_assert", "no_type_assert":
			operand := parse_expr(p, lhs)
			state_flag: u32
			switch name.text {
			case "bounds_check":    state_flag = STATE_FLAG_BOUNDS_CHECK
			case "no_bounds_check": state_flag = STATE_FLAG_NO_BOUNDS_CHECK
			case "type_assert":     state_flag = STATE_FLAG_TYPE_ASSERT
			case "no_type_assert":  state_flag = STATE_FLAG_NO_TYPE_ASSERT
			}
			return parse_check_directive_for_statement(p, operand, name, state_flag)

		case "relative":
			tag := ast_basic_directive(p, token^, name)
			if p.curr_token.kind != .Token_OpenParen {
				syntax_error(p, token_of_node(tag), "expected #relative(<integer type>) <type>")
			} else {
				tag = parse_call_expr(p, tag)
			}
			type_ := parse_type(p)
			syntax_error(p, token_of_node(tag), "#relative types have now been removed in favour of \"core:relative\"")
			rel := ast_helper_type(p, token, type_)
			rel.text = "relative"
			rel.a = tag
			rel.b = type_
			return rel

		case "force_inline", "force_no_inline", "must_tail":
			return parse_inlining_or_tailing_operand(p, name)

		case "run":
			// odinc extension (not official Odin): `#run f(...)` marks the
			// following unary expression for compile-time execution, like
			// the production parser. The parenthesized `#run(f(...))` form
			// keeps the call-on-directive shape the lowering already handles.
			tag := ast_basic_directive(p, token^, name)
			if p.curr_token.kind == .Token_OpenParen {
				return tag
			}
			operand := parse_unary_expr(p, lhs)
			tag.a = operand
			if operand != nil {
				tag.end = operand.end
			}
			return tag
		}
		return ast_basic_directive(p, token^, name)

	case .Token_proc:
		token := expect_token(p, .Token_proc)

		if p.curr_token.kind == .Token_OpenBrace {
			open := expect_token(p, .Token_OpenBrace)
			args_tmp := node_list_make(p.out, 8)
			for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
				elem := parse_expr(p, false)
				if p.curr_token.kind == .Token_where {
					where_tok := expect_token_ptr(p, .Token_where)
					cond := parse_expr(p, false)
					elem = ast_binary_expr(p, where_tok, elem, cond)
				}
				node_list_push(p.out, &args_tmp, elem)
				if !allow_field_separator(p) {
					break
				}
			}
			close := expect_token(p, .Token_CloseBrace)
			if args_tmp.len == 0 {
				syntax_error(p, token, "Expected a least 1 argument in a procedure group")
			}
			args := finish_list(p.out, &args_tmp)
			return ast_proc_group(p, token, open, close, args)
		}

		type_ := parse_proc_type(p, token)
		where_token: Token
		where_clauses: []^Node

		skip_possible_newline_for_literal(p)
		if p.curr_token.kind == .Token_where {
			where_token = expect_token(p, .Token_where)
			prev_level := p.expr_level
			p.expr_level = -1
			where_clauses = parse_rhs_expr_list(p)
			p.expr_level = prev_level
		}

		tags: u32
		parse_proc_tags(p, &tags)
		if tags & PROC_TAG_REQUIRE_RESULTS != 0 {
			syntax_error(p, p.curr_token, "#require_results has now been replaced as an attribute @(require_results) on the declaration")
			tags &= ~PROC_TAG_REQUIRE_RESULTS
		}
		type_.tags = tags

		if p.allow_type && p.expr_level < 0 {
			if tags != 0 {
				syntax_error(p, token, "A procedure type cannot have suffix tags")
			}
			if where_token.kind != .Token_Invalid {
				syntax_error(p, where_token, "'where' clauses are not allowed on procedure types")
			}
			return type_
		}

		skip_possible_newline_for_literal(p, where_token.kind == .Token_where)
		if allow_token(p, .Token_Uninit) {
			if where_token.kind != .Token_Invalid {
				syntax_error(p, where_token, "'where' clauses are not allowed on procedure literals without a defined body (replaced with ---)")
			}
			return ast_proc_lit(p, type_, nil, tags, &where_token, where_clauses)
		} else if p.curr_token.kind == .Token_OpenBrace {
			p.out.proc_bodies += 1
			curr_proc := p.curr_proc
			p.curr_proc = type_
			body: ^Node
			// File-scope bodies that the checker may never reach can be kept
			// as a token span (lazy.odin). Generic procedures are instantiated
			// later from their template body, so they always parse eagerly.
			if p.lazy_bodies && curr_proc == nil && !type_.is_generic && !p.in_foreign_block {
				body = parse_body_lazy(p)
			}
			if body == nil {
				body = parse_body(p)
			}
			p.curr_proc = curr_proc

			// Apply the tags directly to the body rather than the type.
			if tags & PROC_TAG_NO_BOUNDS_CHECK != 0 {
				body.state_flags |= STATE_FLAG_NO_BOUNDS_CHECK
			}
			if tags & PROC_TAG_BOUNDS_CHECK != 0 {
				body.state_flags |= STATE_FLAG_BOUNDS_CHECK
			}
			if tags & PROC_TAG_NO_TYPE_ASSERT != 0 {
				body.state_flags |= STATE_FLAG_NO_TYPE_ASSERT
			}
			if tags & PROC_TAG_TYPE_ASSERT != 0 {
				body.state_flags |= STATE_FLAG_TYPE_ASSERT
			}
			return ast_proc_lit(p, type_, body, tags, &where_token, where_clauses)
		} else if allow_token(p, .Token_do) {
			curr_proc := p.curr_proc
			p.curr_proc = type_
			body := convert_stmt_to_body(p, parse_stmt(p))
			p.curr_proc = curr_proc
			syntax_error(p, body == nil ? token : token_of_node(body), "'do' for procedure bodies is not allowed, prefer {}")
			return ast_proc_lit(p, type_, body, tags, &where_token, where_clauses)
		}

		if tags != 0 {
			syntax_error(p, token, "A procedure type cannot have suffix tags")
		}
		if where_token.kind != .Token_Invalid {
			syntax_error(p, where_token, "'where' clauses are not allowed on procedure types")
		}
		return type_

	case .Token_Dollar:
		token := expect_token(p, .Token_Dollar)
		type_ := parse_ident(p)
		if type_ != nil && type_.kind == .Ident && type_.text == "_" {
			syntax_error(p, token_of_node(type_), "Invalid polymorphic type definition with a blank identifier")
		}
		specialization: ^Node
		if allow_token(p, .Token_Quo) {
			specialization = parse_type(p)
		}
		return ast_poly_type(p, token, type_, specialization)

	case .Token_typeid:
		token := expect_token_ptr(p, .Token_typeid)
		return ast_typeid_type(p, token, nil)

	case .Token_Pointer:
		token := expect_token_ptr(p, .Token_Pointer)
		elem := parse_type(p)
		return ast_pointer_type(p, token, elem)

	case .Token_Mul:
		return parse_unary_expr(p, true)

	case .Token_OpenBracket:
		token := expect_token_ptr(p, .Token_OpenBracket)
		count_expr: ^Node
		if p.curr_token.kind == .Token_Pointer {
			expect_token_only(p, .Token_Pointer)
			expect_token_only(p, .Token_CloseBracket)
			return ast_multi_pointer_type(p, token, parse_type(p))
		} else if p.curr_token.kind == .Token_Question {
			question := expect_token_ptr(p, .Token_Question)
			count_expr = ast_unary_expr(p, question, nil)
		} else if allow_token(p, .Token_dynamic) {
			capacity: ^Node
			if p.curr_token.kind == .Token_Semicolon && p.curr_token.text == ";" {
				expect_token_only(p, .Token_Semicolon)
				capacity = parse_expr(p, false)
			} else if allow_token(p, .Token_Comma) || allow_token(p, .Token_Semicolon) {
				pp := token_to_string(p.tokens[p.prev_index])
				syntax_error(p, p.tokens[p.prev_index], "Expected a semicolon, got a %s", pp)
				capacity = parse_expr(p, false)
			}
			expect_token_only(p, .Token_CloseBracket)
			elem := parse_type(p)
			if capacity == nil {
				return ast_dynamic_array_type(p, token, elem)
			}
			return ast_fixed_capacity_dynamic_array_type(p, token, capacity, elem)
		} else if p.curr_token.kind != .Token_CloseBracket {
			p.expr_level += 1
			count_expr = parse_expr(p, false)
			p.expr_level -= 1
		}
		expect_token_only(p, .Token_CloseBracket)
		return ast_array_type(p, token, count_expr, parse_type(p))

	case .Token_map:
		token := expect_token_ptr(p, .Token_map)
		expect_token_after(p, .Token_OpenBracket, "map")
		key := parse_expr(p, true)
		expect_token_only(p, .Token_CloseBracket)
		value := parse_type(p)
		return ast_map_type(p, token, key, value)

	case .Token_matrix:
		token := expect_token_ptr(p, .Token_matrix)
		expect_token_after(p, .Token_OpenBracket, "matrix")
		row_count := parse_expr(p, true)
		expect_token_only(p, .Token_Comma)
		column_count := parse_expr(p, true)
		expect_token_only(p, .Token_CloseBracket)
		elem := parse_type(p)
		return ast_matrix_type(p, token, row_count, column_count, elem)

	case .Token_bit_field:
		token := expect_token(p, .Token_bit_field)
		prev_level := p.expr_level
		p.expr_level = -1

		backing_type := parse_type_or_ident(p)
		if backing_type == nil {
			bt := p.tokens[advance_token(p)]
			syntax_error(p, bt, "Expected a backing type for a 'bit_field'")
			backing_type = ast_bad_expr(p, bt, p.curr_token)
		}

		skip_possible_newline_for_literal(p)
		_ = expect_token_after(p, .Token_OpenBrace, "bit_field")

		fields_tmp := node_list_make(p.out, 8)
		for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
			name := parse_ident(p)
			err_once := false
			for allow_token(p, .Token_Comma) {
				dummy_name := parse_ident(p)
				if !err_once {
					syntax_error(p, token_of_node(dummy_name), "'bit_field' fields do not support multiple names per field")
					err_once = true
				}
			}
			expect_token_only(p, .Token_Colon)
			type_ := parse_type(p)
			expect_token_only(p, .Token_Or)
			bit_size := parse_expr(p, true)

			tag: Token
			if p.curr_token.kind == .Token_String {
				tag = expect_token(p, .Token_String)
			}
			node_list_push(p.out, &fields_tmp, ast_bit_field_field(p, name, type_, bit_size, tag))
			if !allow_field_separator(p) {
				break
			}
		}

		close := expect_closing_brace_of_field_list(p)
		p.expr_level = prev_level
		return ast_bit_field_type(p, token, backing_type, finish_list(p.out, &fields_tmp), close)

	case .Token_struct:
		token := expect_token(p, .Token_struct)
		polymorphic_params: ^Node
		is_packed := false
		is_all_or_none := false
		is_raw_union := false
		is_simple := false
		has_align := false
		align_expr: ^Node
		has_min_field_align := false
		has_max_field_align := false
		min_field_align_expr: ^Node
		max_field_align_expr: ^Node

		if allow_token(p, .Token_OpenParen) {
			param_count: int
			polymorphic_params = parse_field_list(p, &param_count, {}, .Token_CloseParen, true, true)
			if param_count == 0 {
				syntax_error(p, token_of_node(polymorphic_params), "Expected at least 1 polymorphic parameter")
				polymorphic_params = nil
			}
			expect_token_after(p, .Token_CloseParen, "parameter list")
			check_polymorphic_params_for_type(p, polymorphic_params, token)
		}

		prev_level := p.expr_level
		p.expr_level = -1
		for allow_token(p, .Token_Hash) {
			tag := expect_token_after(p, .Token_Ident, "#")
			switch tag.text {
			case "packed":
				if is_packed {
					syntax_error(p, tag, "Duplicate struct tag '#%s'", tag.text)
				}
				is_packed = true
			case "all_or_none":
				if is_all_or_none {
					syntax_error(p, tag, "Duplicate struct tag '#%s'", tag.text)
				}
				is_all_or_none = true
			case "align":
				if has_align {
					syntax_error(p, tag, "Duplicate struct tag '#%s'", tag.text)
				}
				has_align = true
				align_expr = parse_expr(p, true)
			case "field_align":
				if has_min_field_align {
					syntax_error(p, tag, "Duplicate struct tag '#%s'", tag.text)
				}
				has_min_field_align = true
				min_field_align_expr = parse_expr(p, true)
			case "min_field_align":
				if has_min_field_align {
					syntax_error(p, tag, "Duplicate struct tag '#%s'", tag.text)
				}
				has_min_field_align = true
				min_field_align_expr = parse_expr(p, true)
			case "max_field_align":
				if has_max_field_align {
					syntax_error(p, tag, "Duplicate struct tag '#%s'", tag.text)
				}
				has_max_field_align = true
				max_field_align_expr = parse_expr(p, true)
			case "raw_union":
				if is_raw_union {
					syntax_error(p, tag, "Duplicate struct tag '#%s'", tag.text)
				}
				is_raw_union = true
			case "simple":
				if is_simple {
					syntax_error(p, tag, "Duplicate struct tag '#%s'", tag.text)
				}
				is_simple = true
			case:
				syntax_error(p, tag, "Invalid struct tag '#%s'", tag.text)
			}
		}
		p.expr_level = prev_level

		if is_raw_union && is_all_or_none {
			is_all_or_none = false
			syntax_error(p, token, "'#raw_union' cannot also be '#all_or_none'")
		}

		where_token: Token
		where_clauses: []^Node

		skip_possible_newline_for_literal(p)
		if p.curr_token.kind == .Token_where {
			where_token = expect_token(p, .Token_where)
			prev := p.expr_level
			p.expr_level = -1
			where_clauses = parse_rhs_expr_list(p)
			p.expr_level = prev
		}
		skip_possible_newline_for_literal(p)
		expect_token_after(p, .Token_OpenBrace, "struct")
		name_count: int
		fields := parse_struct_field_list(p, &name_count)
		expect_closing_brace_of_field_list(p)
		field_list: []^Node
		if fields != nil && fields.kind == .Field_List {
			field_list = fields.list
		}
		parser_check_polymorphic_record_parameters(p, polymorphic_params)
		n := ast_struct_type(p, &token, field_list, &where_token, where_clauses)
		n.a = polymorphic_params
		// d holds the `#align` expression: the lowering maps it to
		// ast.Struct_Decl.align_expr for `Name :: struct #align(N) {..}`.
		n.d = align_expr
		// b/c hold `#min_field_align`/`#max_field_align` (or the deprecated
		// `#field_align` for the minimum).
		n.b = min_field_align_expr
		n.c = max_field_align_expr
		// Keep the directives the official AST stores on the StructType node:
		// the lowering maps them to ast.Type_Expr.struct_raw_union/struct_packed/
		// struct_simple.
		if is_raw_union { n.tags |= 1 }
		if is_packed { n.tags |= 2 }
		if is_simple { n.tags |= 4 }
		return n

	case .Token_union:
		token := expect_token(p, .Token_union)
		polymorphic_params: ^Node
		has_align := false
		no_nil := false
		shared_nil := false
		maybe := false

		if allow_token(p, .Token_OpenParen) {
			param_count: int
			polymorphic_params = parse_field_list(p, &param_count, {}, .Token_CloseParen, true, true)
			if param_count == 0 {
				syntax_error(p, token_of_node(polymorphic_params), "Expected at least 1 polymorphic parametric")
				polymorphic_params = nil
			}
			expect_token_after(p, .Token_CloseParen, "parameter list")
			check_polymorphic_params_for_type(p, polymorphic_params, token)
		}
		for allow_token(p, .Token_Hash) {
			tag := expect_token_after(p, .Token_Ident, "#")
			switch tag.text {
			case "align":
				if has_align {
					syntax_error(p, tag, "Duplicate union tag '#%s'", tag.text)
				}
				has_align = true
				_ = parse_expr(p, true)
			case "no_nil":
				if no_nil {
					syntax_error(p, tag, "Duplicate union tag '#%s'", tag.text)
				}
				no_nil = true
			case "shared_nil":
				if shared_nil {
					syntax_error(p, tag, "Duplicate union tag '#%s'", tag.text)
				}
				shared_nil = true
			case "maybe":
				if maybe {
					syntax_error(p, tag, "Duplicate union tag '#%s'", tag.text)
				}
				maybe = true
			case:
				syntax_error(p, tag, "Invalid union tag '#%s'", tag.text)
			}
		}

		if no_nil && shared_nil {
			syntax_error(p, p.curr_token, "#shared_nil and #no_nil cannot be applied together")
		}
		if maybe {
			syntax_error(p, p.curr_token, "#maybe functionality has now been merged with standard 'union' functionality")
		}

		skip_possible_newline_for_literal(p)
		where_token: Token
		where_clauses: []^Node
		if p.curr_token.kind == .Token_where {
			where_token = expect_token(p, .Token_where)
			prev := p.expr_level
			p.expr_level = -1
			where_clauses = parse_rhs_expr_list(p)
			p.expr_level = prev
		}
		skip_possible_newline_for_literal(p)
		expect_token_after(p, .Token_OpenBrace, "union")
		variants := parse_union_variant_list(p)
		expect_closing_brace_of_field_list(p)
		parser_check_polymorphic_record_parameters(p, polymorphic_params)
		n := ast_union_type(p, &token, variants, &where_token, where_clauses)
		n.a = polymorphic_params
		// See the struct case above: bits consumed by the lowering.
		if no_nil { n.tags |= 1 }
		if shared_nil { n.tags |= 2 }
		return n

	case .Token_enum:
		token := expect_token_ptr(p, .Token_enum)
		base_type: ^Node
		if p.curr_token.kind != .Token_OpenBrace {
			base_type = parse_type(p)
		}
		skip_possible_newline_for_literal(p)
		expect_token_only(p, .Token_OpenBrace)
		values := parse_enum_field_list(p)
		expect_closing_brace_of_field_list(p)
		return ast_enum_type(p, token, base_type, values)

	case .Token_bit_set:
		token := expect_token_ptr(p, .Token_bit_set)
		expect_token_only(p, .Token_OpenBracket)
		elem: ^Node
		underlying: ^Node
		prev_allow_range := p.allow_range
		p.allow_range = true
		elem = parse_expr(p, true)
		p.allow_range = prev_allow_range
		if elem == nil {
			syntax_error(p, token^, "Expected a type or range, got nothing")
		}
		if p.curr_token.kind == .Token_Semicolon && p.curr_token.text == ";" {
			expect_token_only(p, .Token_Semicolon)
			underlying = parse_type(p)
		} else if allow_token(p, .Token_Comma) || allow_token(p, .Token_Semicolon) {
			pp := token_to_string(p.tokens[p.prev_index])
			syntax_error(p, p.tokens[p.prev_index], "Expected a semicolon, got a %s", pp)
			underlying = parse_type(p)
		}
		expect_token_only(p, .Token_CloseBracket)
		return ast_bit_set_type(p, token, elem, underlying)

	case .Token_asm:
		if peek_token_kind(p) == .Token_OpenBrace {
			token := expect_token(p, .Token_asm)
			open := expect_token(p, .Token_OpenBrace)
			args_tmp := node_list_make(p.out, 8)
			for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
				elem := parse_expr(p, false)
				if p.curr_token.kind == .Token_where {
					where_tok := expect_token_ptr(p, .Token_where)
					cond := parse_expr(p, false)
					elem = ast_binary_expr(p, where_tok, elem, cond)
				}
				node_list_push(p.out, &args_tmp, elem)
				if !allow_field_separator(p) {
					break
				}
			}
			close := expect_token(p, .Token_CloseBrace)
			if args_tmp.len == 0 {
				syntax_error(p, token, "Expected a least 1 argument in an asm group")
			}
			return ast_asm_group(p, token, open, close, finish_list(p.out, &args_tmp))
		}
		return parse_asm_template(p)
	}
	return nil
}

parse_union_variant_list :: proc(p: ^Parser) -> []^Node {
	tmp := node_list_make(p.out, 8)
	for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
		type_ := parse_type(p)
		if type_ != nil && type_.kind != .Bad_Expr {
			node_list_push(p.out, &tmp, type_)
		}
		if !allow_field_separator(p) {
			break
		}
	}
	return finish_list(p.out, &tmp)
}

parse_enum_field_list :: proc(p: ^Parser) -> []^Node {
	tmp := node_list_make(p.out, 8)
	for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
		name := parse_value(p)
		value: ^Node
		if p.curr_token.kind == .Token_Eq {
			expect_token_only(p, .Token_Eq)
			value = parse_value(p)
		}
		node_list_push(p.out, &tmp, ast_enum_field_value(p, name, value))
		if !allow_field_separator(p) {
			break
		}
	}
	return finish_list(p.out, &tmp)
}

// ---------------------------------------------------------------------------
// Type grammar

parse_type :: proc(p: ^Parser) -> ^Node {
	type_ := parse_type_or_ident(p)
	if type_ == nil {
		prev_token := p.curr_token
		token: Token
		if p.curr_token.kind == .Token_OpenBrace {
			token = p.curr_token
		} else {
			token = p.tokens[advance_token(p)]
		}
		if prev_token.text == "\n" {
			syntax_error(p, token, "Expected a type, got newline")
		} else {
			syntax_error(p, token, "Expected a type, got '%s'", prev_token.text)
		}
		return ast_bad_expr(p, token, p.curr_token)
	} else if type_.kind == .Paren_Expr && unparen_expr(type_) == nil {
		syntax_error(p, token_of_node(type_), "Expected a type within the parentheses")
		return ast_bad_expr(p, token_of_node(type_), token_of_node(type_))
	}
	return type_
}

parse_type_or_ident :: proc(p: ^Parser) -> ^Node {
	prev_allow_type := p.allow_type
	prev_expr_level := p.expr_level

	p.allow_type = true
	p.expr_level = -1

	parse_nesting_push(p)

	outer_peak := p.nesting_peak
	p.nesting_peak = p.nesting_depth

	lhs := true
	operand := parse_operand(p, lhs)
	type_ := parse_atom_expr(p, operand, lhs)

	if outer_peak > p.nesting_peak {
		p.nesting_peak = outer_peak
	}

	parse_nesting_pop(p)
	p.allow_type = prev_allow_type
	p.expr_level = prev_expr_level
	return type_
}

parse_var_type :: proc(p: ^Parser, allow_ellipsis: bool, allow_typeid_token: bool) -> ^Node {
	if allow_ellipsis && p.curr_token.kind == .Token_Ellipsis {
		tok := p.tokens[advance_token(p)]
		type_ := parse_type_or_ident(p)
		if type_ == nil {
			syntax_error(p, tok, "variadic field missing type after '..'")
			type_ = ast_bad_expr(p, tok, p.curr_token)
		}
		return ast_ellipsis(p, &tok, type_)
	}
	type_: ^Node
	if allow_typeid_token && p.curr_token.kind == .Token_typeid {
		token := expect_token_ptr(p, .Token_typeid)
		specialization: ^Node
		if allow_token(p, .Token_Quo) {
			specialization = parse_type(p)
		}
		type_ = ast_typeid_type(p, token, specialization)
	} else {
		type_ = parse_type(p)
	}
	return type_
}

parse_proc_type :: proc(p: ^Parser, proc_token: Token) -> ^Node {
	cc := Proc_Calling_Convention.Invalid
	if p.curr_token.kind == .Token_String {
		token := expect_token(p, .Token_String)
		cc = string_to_calling_convention(string_value_from_token(token))
		if cc == .Invalid {
			syntax_error(p, token, "Unknown procedure calling convention: '%s'", token.text)
		}
	}
	if cc == .Invalid {
		cc = p.in_foreign_block ? .Foreign_Block_Default : .Odin
	}

	expect_token_only(p, .Token_OpenParen)
	p.expr_level += 1
	params := parse_field_list(p, nil, FIELD_FLAG_SIGNATURE, .Token_CloseParen, true, true)
	if file_allow_newline(p) {
		skip_possible_newline(p)
	}
	p.expr_level -= 1
	expect_token_after(p, .Token_CloseParen, "parameter list")
	diverging := false
	results := parse_results(p, &diverging)
	ptok := proc_token
	type_ := ast_proc_type(p, &ptok, params, results)
	type_.cc = cc
	type_.is_generic = is_field_list_generic(params, true)
	if !type_.is_generic && results != nil {
		type_.is_generic = is_field_list_generic(results, false)
	}
	type_.diverging = diverging
	return type_
}

parse_results :: proc(p: ^Parser, diverging: ^bool) -> ^Node {
	if !allow_token(p, .Token_ArrowRight) {
		return nil
	}
	if allow_token(p, .Token_Not) {
		if diverging != nil {
			diverging^ = true
		}
		return nil
	}
	prev_level := p.expr_level
	defer {
		p.expr_level = prev_level
	}
	if p.curr_token.kind != .Token_OpenParen {
		begin_token := p.curr_token
		empty_names := node_list_make(p.out, 1) // never filled: official passes an empty array
		list_tmp := node_list_make(p.out, 1)
		type_ := parse_type(p)
		node_list_push(p.out, &list_tmp, ast_field(p, finish_list(p.out, &empty_names), type_, nil, {}, &Token{}))
		return ast_field_list(p, &begin_token, finish_list(p.out, &list_tmp))
	}
	expect_token_only(p, .Token_OpenParen)
	list := parse_field_list(p, nil, {.Results}, .Token_CloseParen, true, false)
	if file_allow_newline(p) {
		skip_possible_newline(p)
	}
	expect_token_after(p, .Token_CloseParen, "parameter list")
	return list
}

// skip_field_attributes consumes `@(...)`/`@name` attributes attached to a
// field entry (e.g. `@(align=8) x: int`).
skip_field_attributes :: proc(p: ^Parser) {
	for p.curr_token.kind == .Token_At {
		advance_token(p)
		if p.curr_token.kind == .Token_Ident {
			advance_token(p)
			continue
		}
		if p.curr_token.kind == .Token_OpenParen {
			depth := 0
			for p.curr_token.kind != .Token_EOF {
				tok := p.tokens[advance_token(p)]
				if tok.kind == .Token_OpenParen { depth += 1 }
				if tok.kind == .Token_CloseParen {
					depth -= 1
					if depth == 0 { break }
				}
			}
		}
	}
}

parse_struct_field_list :: proc(p: ^Parser, name_count: ^int) -> ^Node {
	return parse_field_list(p, name_count, FIELD_FLAG_STRUCT, .Token_CloseBrace, false, false)
}

// Field prefix mapping table (official parse_field_prefix_mappings).
Field_Prefix :: struct {
	name: string,
	flag: Field_Flag,
}

FIELD_PREFIXES :: [?]Field_Prefix{
	{"using",        .Using},
	{"no_alias",     .No_Alias},
	{"no_capture",   .No_Capture},
	{"c_vararg",     .CVararg},
	{"const",        .Const},
	{"any_int",      .Any_Int},
	{"subtype",      .Subtype},
	{"soa_split",    .Soa_Split},
	{"by_ptr",       .By_Ptr},
	{"no_broadcast", .No_Broadcast},
}

field_prefix_index :: proc(flag: Field_Flag) -> int {
	for m, i in FIELD_PREFIXES {
		if m.flag == flag {
			return i
		}
	}
	return -1
}

// parse_field_prefixes handles `using` and `#name` field prefixes (official
// parse_field_prefixes / is_token_field_prefix).
parse_field_prefixes :: proc(p: ^Parser, allowed_flags: Field_Flags) -> Field_Flags {
	counts: [len(FIELD_PREFIXES)]int

	loop: for {
		#partial switch p.curr_token.kind {
		case .Token_EOF:
			break loop
		case .Token_using:
			counts[field_prefix_index(.Using)] += 1
			advance_token(p)
		case .Token_Hash:
			next := peek_token(p)
			if next.kind == .Token_Ident {
				#partial switch next.kind {
				case:
					switch next.text {
					case "simd", "type", "row_major", "column_major", "sparse", "soa":
						break loop
					}
				}
			}
			advance_token(p) // '#'
			flag: Field_Flag
			found := false
			if p.curr_token.kind == .Token_Ident {
				for m in FIELD_PREFIXES {
					if m.name == p.curr_token.text {
						flag = m.flag
						found = true
						break
					}
				}
			}
			if !found {
				syntax_error(p, p.curr_token, "Unknown prefix kind '#%s'", p.curr_token.text)
				advance_token(p)
				continue
			}
			counts[field_prefix_index(flag)] += 1
			advance_token(p)
		case:
			break loop
		}
	}

	// Overwhelmingly common: no prefixes at all, so skip the table walk that
	// would only test zero counts.
	any_prefixes := false
	for count in counts {
		if count > 0 {
			any_prefixes = true
			break
		}
	}
	if !any_prefixes {
		return {}
	}
	field_flags: Field_Flags
	for m, i in FIELD_PREFIXES {
		count := counts[i]
		if count > 0 {
			field_flags += {m.flag}
			if count != 1 {
				prefix := ""
				if m.flag != .Using {
					prefix = "#"
				}
				syntax_error(p, p.curr_token, "Multiple '%s%s' in this field list", prefix, m.name)
			}
		}
	}
	_ = allowed_flags
	return field_flags
}

// check_field_prefixes rejects prefixes that are not allowed in this field
// list (official check_field_prefixes).
check_field_prefixes :: proc(p: ^Parser, name_count: int, allowed_flags: Field_Flags, set_flags: Field_Flags) -> Field_Flags {
	flags := set_flags
	if card(flags) == 0 {
		return flags
	}
	for m in FIELD_PREFIXES {
		if m.flag not_in flags {
			continue
		}
		err := false
		if m.flag == .Using && name_count > 1 {
			err = true
			syntax_error(p, p.curr_token, "Cannot apply 'using' to more than one of the same type")
		}
		if m.flag not_in allowed_flags {
			err = true
			prefix := ""
			if m.flag != .Using {
				prefix = "#"
			}
			syntax_error(p, p.curr_token, "'%s%s' is not allowed within this field list", prefix, m.name)
		}
		if err {
			flags -= {m.flag}
		}
	}
	return flags
}

convert_to_ident_list :: proc(p: ^Parser, list: []Field_Item, ignore_flags: bool, allow_poly_names: bool) -> []^Node {
	tmp := node_list_make(p.out, len(list))
	i := 0
	for item in list {
		if !ignore_flags {
			if i != 0 {
				syntax_error(p, token_of_node(item.node), "Illegal use of prefixes in parameter list")
			}
		}
		ident := item.node
		if ident == nil {
			continue
		}
		#partial switch ident.kind {
		case .Ident, .Bad_Expr:
			// keep
		case .Implicit:
			syntax_error(p, token_of_node(ident), "Expected an identifier, '%s' which is a keyword", ident.text)
			ident = ast_ident(p, Token{kind = .Token_Ident, text = "_", pos = u32(ident.begin), end = u32(ident.end)})
		case .Poly_Type:
			if allow_poly_names {
				if ident.b == nil {
					// keep
				} else {
					syntax_error(p, token_of_node(ident), "Expected a polymorphic identifier without any specialization")
					syntax_error(p, token_of_node(ident), "Expected an identifier")
					ident = ast_ident(p, Token{kind = .Token_Ident, text = "_", pos = u32(ident.begin), end = u32(ident.end)})
				}
			} else {
				syntax_error(p, token_of_node(ident), "Expected a non-polymorphic identifier")
				syntax_error(p, token_of_node(ident), "Expected an identifier")
				ident = ast_ident(p, Token{kind = .Token_Ident, text = "_", pos = u32(ident.begin), end = u32(ident.end)})
			}
		case:
			syntax_error(p, token_of_node(ident), "Expected an identifier")
			ident = ast_ident(p, Token{kind = .Token_Ident, text = "_", pos = u32(ident.begin), end = u32(ident.end)})
		}
		node_list_push(p.out, &tmp, ident)
		i += 1
	}
	return finish_list(p.out, &tmp)
}

check_procedure_name_list :: proc(p: ^Parser, names: []^Node) -> bool {
	if len(names) == 0 {
		return false
	}
	first_is_polymorphic := names[0].kind == .Poly_Type
	any_polymorphic_names := first_is_polymorphic
	for i in 1 ..< len(names) {
		name := names[i]
		if first_is_polymorphic {
			if name.kind == .Poly_Type {
				any_polymorphic_names = true
			} else {
				syntax_error(p, token_of_node(name), "Mixture of polymorphic and non-polymorphic identifiers")
				return any_polymorphic_names
			}
		} else {
			if name.kind == .Poly_Type {
				any_polymorphic_names = true
				syntax_error(p, token_of_node(name), "Mixture of polymorphic and non-polymorphic identifiers")
				return any_polymorphic_names
			}
		}
	}
	return any_polymorphic_names
}

parse_field_list :: proc(p: ^Parser, name_count: ^int, allowed_flags: Field_Flags, follow: Kind, allow_default_parameters: bool, allow_typeid_token: bool) -> ^Node {
	prev_allow_newline := p.allow_newline
	defer {
		p.allow_newline = prev_allow_newline
	}
	p.allow_newline = file_allow_newline(p)

	start_token := p.curr_token
	params_tmp := node_list_make(p.out, 8)
	list := make([dynamic]Field_Item, 0, 8)
	defer delete(list)

	allow_poly_names := allow_typeid_token
	total_name_count := 0
	allow_ellipsis := .Ellipsis in allowed_flags
	seen_ellipsis := false
	is_signature := FIELD_FLAG_SIGNATURE & allowed_flags == FIELD_FLAG_SIGNATURE

	for p.curr_token.kind != follow &&
	    p.curr_token.kind != .Token_Colon &&
	    p.curr_token.kind != .Token_EOF {
		skip_field_attributes(p)
		flags := parse_field_prefixes(p, allowed_flags)
		param := parse_var_type(p, allow_ellipsis, allow_typeid_token)
		if param != nil && param.kind == .Ellipsis {
			if seen_ellipsis {
				syntax_error(p, token_of_node(param), "Extra variadic parameter after ellipsis")
			}
			seen_ellipsis = true
		} else if seen_ellipsis {
			syntax_error(p, token_of_node(param), "Extra parameter after ellipsis")
		}
		append(&list, Field_Item{node = param, flags = flags})
		if !allow_field_separator(p) {
			break
		}
	}

	if p.curr_token.kind != .Token_Colon {
		// proc(Type, Type, Type): every item is an unnamed type.
		for item in list {
			type_ := item.node
			token := Token{kind = .Token_Ident, text = "_", pos = u32(type_.begin), end = u32(type_.begin)}
			if .Results in allowed_flags {
				// Make this nothing and not `_`.
				token.text = ""
			}
			names := single_list(p.out, ast_ident(p, token))
			flags := check_field_prefixes(p, len(list), allowed_flags, item.flags)
			tag: Token
			param := ast_field(p, names, type_, nil, flags, &tag)
			node_list_push(p.out, &params_tmp, param)
		}
		if name_count != nil {
			name_count^ = total_name_count
		}
		return ast_field_list(p, &start_token, finish_list(p.out, &params_tmp))
	}

	// proc(ident, ident, ident: Type)
	if p.tokens[p.prev_index].kind == .Token_Comma {
		syntax_error(p, p.tokens[p.prev_index], "Trailing comma before a colon is not allowed")
	}
	names := convert_to_ident_list(p, list[:], true, allow_poly_names)
	if len(names) == 0 {
		syntax_error(p, p.curr_token, "Empty field declaration")
	}
	any_polymorphic_names := check_procedure_name_list(p, names)
	set_flags: Field_Flags
	if len(list) > 0 {
		set_flags = list[0].flags
	}
	set_flags = check_field_prefixes(p, len(names), allowed_flags, set_flags)
	total_name_count += len(names)

	type_: ^Node
	default_value: ^Node
	tag: Token

	expect_token_after(p, .Token_Colon, "field list")
	if p.curr_token.kind != .Token_Eq {
		type_ = parse_var_type(p, allow_ellipsis, allow_typeid_token)
		tt := unparen_expr(type_)
		if tt == nil {
			syntax_error(p, p.tokens[p.prev_index], "Invalid type expression in field list")
		} else if is_signature && !any_polymorphic_names && tt.kind == .Typeid_Type && tt.a != nil {
			syntax_error(p, token_of_node(type_), "Specialization of typeid is not allowed without polymorphic names")
		}
	}

	if allow_token(p, .Token_Eq) {
		prev_expr_level := p.expr_level
		p.expr_level = 0
		default_value = parse_expr(p, false)
		p.expr_level = prev_expr_level
		if !allow_default_parameters {
			syntax_error(p, p.curr_token, "Default parameters are only allowed for procedures")
			default_value = nil
		}
	}

	if default_value != nil && len(names) > 1 {
		syntax_error(p, p.curr_token, "Default parameters can only be applied to single values")
	}
	if allowed_flags == FIELD_FLAG_STRUCT && default_value != nil {
		syntax_error(p, token_of_node(default_value), "Default parameters are not allowed for structs")
		default_value = nil
	}

	if type_ != nil && type_.kind == .Ellipsis {
		if seen_ellipsis {
			syntax_error(p, token_of_node(type_), "Extra variadic parameter after ellipsis")
		}
		seen_ellipsis = true
		if len(names) != 1 {
			syntax_error(p, token_of_node(type_), "Variadic parameters can only have one field name")
		}
	} else if seen_ellipsis && default_value == nil {
		syntax_error(p, p.curr_token, "Extra parameter after ellipsis without a default value")
	}

	if type_ != nil && default_value == nil && p.curr_token.kind == .Token_String {
		tag = expect_token(p, .Token_String)
		if .Tags not_in allowed_flags {
			syntax_error(p, tag, "Field tags are only allowed within structures")
		}
	}

	more_fields := allow_field_separator(p)
	node_list_push(p.out, &params_tmp, ast_field(p, names, type_, default_value, set_flags, &tag))
	if !more_fields {
		if name_count != nil {
			name_count^ = total_name_count
		}
		return ast_field_list(p, &start_token, finish_list(p.out, &params_tmp))
	}

	for p.curr_token.kind != follow &&
	    p.curr_token.kind != .Token_EOF &&
	    p.curr_token.kind != .Token_Semicolon {
		skip_field_attributes(p)
		set_flags2 := parse_field_prefixes(p, allowed_flags)
		tag2: Token
		names2 := parse_ident_list(p, allow_poly_names)
		if len(names2) == 0 {
			syntax_error(p, p.curr_token, "Empty field declaration")
			break
		}
		any_polymorphic_names2 := check_procedure_name_list(p, names2)
		set_flags2 = check_field_prefixes(p, len(names2), allowed_flags, set_flags2)
		total_name_count += len(names2)

		type2: ^Node
		default2: ^Node
		expect_token_after(p, .Token_Colon, "field list")
		if p.curr_token.kind != .Token_Eq {
			type2 = parse_var_type(p, allow_ellipsis, allow_typeid_token)
			tt := unparen_expr(type2)
			if is_signature && !any_polymorphic_names2 &&
			   tt != nil && tt.kind == .Typeid_Type && tt.a != nil {
				syntax_error(p, token_of_node(type2), "Specialization of typeid is not allowed without polymorphic names")
			}
		}

		if allow_token(p, .Token_Eq) {
			prev_expr_level := p.expr_level
			p.expr_level = 0
			default2 = parse_expr(p, false)
			p.expr_level = prev_expr_level
			if !allow_default_parameters {
				syntax_error(p, p.curr_token, "Default parameters are only allowed for procedures")
				default2 = nil
			}
		}
		if default2 != nil && len(names2) > 1 {
			syntax_error(p, p.curr_token, "Default parameters can only be applied to single values")
		}
		if type2 != nil && type2.kind == .Ellipsis {
			if seen_ellipsis {
				syntax_error(p, token_of_node(type2), "Extra variadic parameter after ellipsis")
			}
			seen_ellipsis = true
			if len(names2) != 1 {
				syntax_error(p, token_of_node(type2), "Variadic parameters can only have one field name")
			}
		} else if seen_ellipsis && default2 == nil {
			syntax_error(p, p.curr_token, "Extra parameter after ellipsis without a default value")
		}
		if type2 != nil && default2 == nil && p.curr_token.kind == .Token_String {
			tag2 = expect_token(p, .Token_String)
			if .Tags not_in allowed_flags {
				syntax_error(p, tag2, "Field tags are only allowed within structures")
			}
		}
		ok := allow_field_separator(p)
		node_list_push(p.out, &params_tmp, ast_field(p, names2, type2, default2, set_flags2, &tag2))
		if !ok {
			break
		}
	}

	if name_count != nil {
		name_count^ = total_name_count
	}
	return ast_field_list(p, &start_token, finish_list(p.out, &params_tmp))
}

// ---------------------------------------------------------------------------
// Inline assembly (port of parser.cpp's parse_asm_* family)

parse_asm_register :: proc(p: ^Parser) -> ^Node {
	token := expect_token(p, .Token_Mod)
	name := expect_token(p, .Token_Ident)
	flag: Token
	if allow_token(p, .Token_Period) {
		flag = expect_token_after(p, .Token_Ident, "register name and period for the flag")
	}
	return ast_asm_register(p, token, name, flag)
}

asm_operand_is_shiftable :: proc(operand: ^Node) -> bool {
	if operand == nil {
		return false
	}
	#partial switch operand.kind {
	case .Asm_Register, .Ident:
		return true
	}
	return false
}

parse_asm_operand :: proc(p: ^Parser, allow_memory_operand: bool) -> ^Node {
	operand: ^Node
	#partial switch p.curr_token.kind {
	case .Token_Period:
		token := expect_token(p, .Token_Period)
		name := parse_ident(p)
		return ast_asm_label_decl(p, token, name)

	case .Token_Ident:
		operand = parse_ident(p)
		if p.curr_token.kind == .Token_Period {
			// NOTE: an entity from another package, e.g. `call libc.strlen`
			token := expect_token_ptr(p, .Token_Period)
			selector := parse_ident(p)
			operand = ast_selector_expr(p, token, operand, selector)
		}

	case .Token_Mod:
		operand = parse_asm_register(p)

	case .Token_Integer, .Token_Float, .Token_Rune:
		tok := p.tokens[advance_token(p)]
		return ast_basic_lit(p, &tok)

	case .Token_Add, .Token_Sub, .Token_Xor:
		token := p.tokens[advance_token(p)]
		op := parse_asm_operand(p, false)
		return ast_unary_expr(p, &token, op)

	case .Token_OpenParen:
		return parse_expr(p, false)

	case .Token_Hash:
		_ = expect_token(p, .Token_Hash)
		name := expect_token(p, .Token_Ident)
		if name.text == "pre" || name.text == "post" {
			operand = parse_asm_operand(p, allow_memory_operand)
			if operand == nil || operand.kind != .Asm_Memory_Operand {
				syntax_error(p, name, "Expected an asm memory operand after #%s", name.text)
			} else {
				operand.text = name.text
			}
		}

	case .Token_OpenBracket:
		if allow_memory_operand {
			open := expect_token(p, .Token_OpenBracket)
			segment_override: ^Node

			base := parse_asm_operand(p, false)

			if allow_token(p, .Token_Colon) {
				// [segment: ...]
				segment_override = base
				if segment_override != nil && segment_override.kind != .Asm_Register {
					syntax_error(p, token_of_node(segment_override), "Expected an asm register as the segment override")
				}
				base = parse_asm_operand(p, false)
			}

			terms_tmp := node_list_make(p.out, 8)
			op := Token{kind = .Token_Add}

			for base != nil ||
			    (p.curr_token.kind != .Token_EOF &&
			     p.curr_token.kind != .Token_Semicolon &&
			     p.curr_token.kind != .Token_CloseBracket) {
				term_operand: ^Node
				scale: ^Node
				scale_op: Token

				if base != nil {
					term_operand = base
					base = nil
				} else {
					term_operand = parse_asm_operand(p, false)
				}
				if allow_token(p, .Token_Mul) ||
				   allow_token(p, .Token_Shl) ||
				   allow_token(p, .Token_Shr) {
					scale_op = p.tokens[p.prev_index]
					scale = parse_asm_operand(p, false)
				}
				node_list_push(p.out, &terms_tmp, ast_asm_memory_term(p, op, term_operand, scale_op, scale))
				if allow_token(p, .Token_Add) || allow_token(p, .Token_Sub) {
					op = p.tokens[p.prev_index]
					continue
				}
				break
			}

			close := expect_token(p, .Token_CloseBracket)
			type_: ^Node

			// [...]:type
			if allow_token(p, .Token_Colon) {
				type_ = parse_type(p)
			}
			return ast_asm_memory_operand(p, open, segment_override, finish_list(p.out, &terms_tmp), close, type_)
		}

	case .Token_OpenBrace:
		if allow_memory_operand {
			open := expect_token(p, .Token_OpenBrace)
			registers_tmp := node_list_make(p.out, 8)
			type_: ^Node

			first_reg := parse_asm_operand(p, false)
			range_token: Token
			#partial switch p.curr_token.kind {
			case .Token_RangeHalf, .Token_RangeFull:
				range_token = p.tokens[advance_token(p)]
				second_reg := parse_asm_operand(p, false)
				node_list_push(p.out, &registers_tmp, first_reg)
				node_list_push(p.out, &registers_tmp, second_reg)
				if allow_token(p, .Token_Comma) {
					// allow for trailing comma
				}
			case:
				if allow_token(p, .Token_Comma) {
					// allow for trailing comma
				}
				for p.curr_token.kind != .Token_CloseBrace &&
				    p.curr_token.kind != .Token_EOF {
					reg := parse_asm_operand(p, false)
					node_list_push(p.out, &registers_tmp, reg)
					if !allow_token(p, .Token_Comma) {
						break
					}
				}
			}
			close := expect_token(p, .Token_CloseBrace)
			if allow_token(p, .Token_Colon) {
				type_ = parse_type(p)
			}
			return ast_asm_register_group(p, open, finish_list(p.out, &registers_tmp), range_token, close, type_)
		}
	}

	if operand == nil {
		syntax_error(p, p.curr_token, "Invalid asm operand, found '%s'", p.curr_token.text)
		advance_token(p)
		return operand
	}

	if p.curr_token.kind == .Token_OpenBracket {
		p.expr_level += 1
		open := expect_token_ptr(p, .Token_OpenBracket)
		index := parse_asm_operand(p, false)
		close := expect_token_ptr(p, .Token_CloseBracket)
		p.expr_level -= 1
		operand = ast_index_expr(p, operand, index, open, close)
	}

	if allow_memory_operand && asm_operand_is_shiftable(operand) {
		#partial switch p.curr_token.kind {
		case .Token_Mul, .Token_Shl, .Token_Shr:
			op := p.tokens[advance_token(p)]
			amount := parse_asm_operand(p, false)
			operand = ast_binary_expr(p, &op, operand, amount)
		}
	}

	return operand
}

parse_asm_operands :: proc(p: ^Parser) -> []^Node {
	operands_tmp := node_list_make(p.out, 8)

	for p.curr_token.kind != .Token_Semicolon &&
	    p.curr_token.kind != .Token_CloseBrace &&
	    p.curr_token.kind != .Token_EOF {
		operand := parse_asm_operand(p, true)
		if operand != nil {
			node_list_push(p.out, &operands_tmp, operand)
		}
		if !allow_token(p, .Token_Comma) {
			break
		}
	}

	allow_token(p, .Token_Semicolon)
	return finish_list(p.out, &operands_tmp)
}

parse_asm_ident :: proc(p: ^Parser, allow_poly_names := false) -> ^Node {
	token := p.curr_token
	if token.kind == .Token_Ident {
		advance_token(p)
	} else if token_is_keyword(token.kind) {
		advance_token(p)
	} else {
		token.text = "_"
		_ = expect_token(p, .Token_Ident)
	}
	_ = allow_poly_names
	return ast_ident(p, token)
}

parse_asm_instruction :: proc(p: ^Parser) -> ^Node {
	if allow_token(p, .Token_Semicolon) {
		return nil
	}

	if p.curr_token.kind == .Token_Ident || token_is_keyword(p.curr_token.kind) {
		// NOTE: not all keywords have a semicolon inserted after ending a line,
		// e.g. a bare `in`. Its operands start on its line, as they would after
		// an identifier.
		is_keyword := p.curr_token.kind != .Token_Ident
		name := parse_asm_ident(p)

		operands: []^Node
		if !is_keyword || p.curr_token.line == p.tokens[p.prev_index].line {
			operands = parse_asm_operands(p)
		}
		return ast_asm_instruction(p, name, operands)
	}

	#partial switch p.curr_token.kind {
	case .Token_Period:
		token := expect_token(p, .Token_Period)
		name := parse_ident(p)
		expect_token_only(p, .Token_Colon)
		return ast_asm_label_decl(p, token, name)
	case .Token_Hash:
		token := expect_token(p, .Token_Hash)
		name := expect_token(p, .Token_Ident)
		operands := parse_asm_operands(p)
		return ast_asm_directive(p, token, name, operands)
	}

	syntax_error(p, p.curr_token, "Expected an asm instruction, got '%s'", p.curr_token.text)
	advance_token(p)
	return nil
}

parse_asm_spec :: proc(p: ^Parser) -> ^Node {
	name := parse_ident(p)
	tied_name: ^Node
	type_: ^Node
	value: ^Node

	if allow_token(p, .Token_ArrowRight) {
		tied_name = parse_ident(p)
	}
	if allow_token(p, .Token_Colon) {
		type_ = parse_type(p)
	}
	if allow_token(p, .Token_Eq) {
		if p.curr_token.kind == .Token_Ident {
			value = parse_ident(p)
		} else if p.curr_token.kind == .Token_Mod {
			value = parse_asm_register(p)
		} else {
			syntax_error(p, p.curr_token, "Expected a register or scratch parameter")
			_ = parse_expr(p, true)
		}
	}

	if tied_name != nil {
		if type_ != nil {
			syntax_error(p, p.curr_token, "An asm specification for tied values cannot declare a type")
		}
	} else if type_ == nil && value == nil {
		syntax_error(p, p.curr_token, "An asm specification must specify at least either a type or a value if the value is not tied")
	}

	directives_tmp := node_list_make(p.out, 2)
	for p.curr_token.kind == .Token_Hash {
		token := expect_token(p, .Token_Hash)
		dir_name := expect_token_after(p, .Token_Ident, "hash for directive")
		if dir_name.kind == .Token_Ident {
			node_list_push(p.out, &directives_tmp, ast_basic_directive(p, token, dir_name))
		}
	}

	return ast_asm_spec(p, name, tied_name, type_, value, finish_list(p.out, &directives_tmp))
}

parse_asm_signature :: proc(p: ^Parser, asm_token: Token) -> ^Node {
	expect_token_only(p, .Token_OpenParen)
	p.expr_level += 1
	params := parse_field_list(p, nil, FIELD_FLAG_SIGNATURE, .Token_CloseParen, false, true)
	if file_allow_newline(p) {
		skip_possible_newline(p)
	}
	p.expr_level -= 1
	expect_token_after(p, .Token_CloseParen, "asm template parameter list")
	diverging := false
	results := parse_results(p, &diverging)

	is_generic := is_field_list_generic(params, true)
	if !is_generic && results != nil {
		is_generic = is_field_list_generic(results, false)
	}

	atok := asm_token
	type_ := ast_proc_type(p, &atok, params, results)
	type_.cc = .InlineAsm
	type_.is_generic = is_generic
	type_.diverging = diverging
	return type_
}

parse_asm_template :: proc(p: ^Parser) -> ^Node {
	token := expect_token(p, .Token_asm)
	signature := parse_asm_signature(p, token)

	specs: []^Node
	clobbers: []^Node

	if file_allow_newline(p) {
		skip_possible_newline(p)
	}

	if p.curr_token.kind == .Token_OpenBracket {
		specs_tmp := node_list_make(p.out, 8)
		clobbers_tmp := node_list_make(p.out, 8)

		_ = expect_token(p, .Token_OpenBracket)
		for p.curr_token.kind != .Token_CloseBracket && p.curr_token.kind != .Token_EOF {
			spec: ^Node
			if p.curr_token.kind == .Token_Ident {
				spec = parse_asm_spec(p)
			} else if p.curr_token.kind == .Token_Hash {
				hash := expect_token(p, .Token_Hash)
				name := expect_token(p, .Token_Ident)
				switch name.text {
				case "volatile", "align_stack", "pure":
					node_list_push(p.out, &clobbers_tmp, ast_asm_clobber(p, hash, name, nil))
				case "clobber", "preserve":
					value := parse_asm_operand(p, false)
					node_list_push(p.out, &clobbers_tmp, ast_asm_clobber(p, hash, name, value))
				case:
					syntax_error(p, name, "Expected #clobber, #preserve, #volatile, #align_stack, or #pure, got '%s'", name.text)
				}
			} else {
				syntax_error(p, p.curr_token, "Expected am asm specification which begins with a identifier, got '%s'", p.curr_token.text)
				advance_token(p)
			}
			if spec != nil {
				node_list_push(p.out, &specs_tmp, spec)
			}
			if !allow_token(p, .Token_Comma) {
				break
			}
		}
		_ = expect_token(p, .Token_CloseBracket)
		if file_allow_newline(p) {
			skip_possible_newline(p)
		}
		specs = finish_list(p.out, &specs_tmp)
		clobbers = finish_list(p.out, &clobbers_tmp)
	}

	instructions: []^Node
	body_open: Token
	body_close: Token
	if p.curr_token.kind != .Token_OpenBrace {
		syntax_error(p, p.curr_token, "Expected a body for an asm template")
		advance_token(p)
	} else {
		body_open = expect_token(p, .Token_OpenBrace)
		instructions_tmp := node_list_make(p.out, 8)
		for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
			instruction := parse_asm_instruction(p)
			if instruction != nil {
				node_list_push(p.out, &instructions_tmp, instruction)
			}
		}
		body_close = expect_token(p, .Token_CloseBrace)
		instructions = finish_list(p.out, &instructions_tmp)
	}

	n := ast_asm_template(p, token, signature, specs, clobbers, instructions)
	// The lowering needs the raw body text (the backend emits it verbatim)
	// and the template's full extent.
	if body_close.pos > body_open.end {
		n.text = p.file.text[int(body_open.end):int(body_close.pos)]
		n.end = body_close.end
	}
	return n
}

// ---------------------------------------------------------------------------
// Polymorphic parameter helpers (port of is_ast_generic / is_field_list_generic
// / check_polymorphic_params_for_type / parser_check_polymorphic_record_parameters)

is_ast_generic :: proc(a: ^Node) -> bool {
	if a == nil {
		return false
	}
	#partial switch a.kind {
	case .Typeid_Type:
		return a.a != nil
	case .Poly_Type:
		return true
	case .Proc_Type:
		return a.is_generic
	case .Pointer_Type, .Multi_Pointer_Type:
		return is_ast_generic(a.a)
	case .Array_Type:
		return is_ast_generic(a.b) || is_ast_generic(a.a)
	case .Dynamic_Array_Type:
		return is_ast_generic(a.a)
	case .Fixed_Capacity_Dynamic_Array_Type:
		return is_ast_generic(a.b) || is_ast_generic(a.a)
	case .Bit_Set_Type:
		return is_ast_generic(a.a)
	case .Map_Type:
		return is_ast_generic(a.a) || is_ast_generic(a.b)
	case .Matrix_Type:
		return is_ast_generic(a.a) || is_ast_generic(a.b) || is_ast_generic(a.c)
	}
	return false
}

is_field_list_generic :: proc(field_list: ^Node, check_names: bool) -> bool {
	if field_list == nil || field_list.kind != .Field_List {
		return false
	}
	for param in field_list.list {
		if param == nil || param.kind != .Field {
			continue
		}
		if is_ast_generic(param.a) {
			return true
		}
		if !check_names || param.a == nil {
			continue
		}
		for name in param.list {
			if name != nil && name.kind == .Poly_Type {
				return true
			}
		}
	}
	return false
}

check_polymorphic_params_for_type :: proc(p: ^Parser, polymorphic_params: ^Node, token: Token) {
	if polymorphic_params == nil {
		return
	}
	if polymorphic_params.kind != .Field_List {
		return
	}
	for field in polymorphic_params.list {
		if field == nil || field.kind != .Field {
			continue
		}
		if len(field.list) == 0 {
			continue
		}
		first_kind := field.list[0].kind
		for name in field.list {
			if name == nil {
				continue
			}
			if name.kind != first_kind {
				syntax_error(p, token_of_node(name), "Mixture of polymorphic names using both $ and not for %s parameters", token.text)
				return
			}
		}
	}
}

parser_check_polymorphic_record_parameters :: proc(p: ^Parser, polymorphic_params: ^Node) {
	if polymorphic_params == nil {
		return
	}
	if polymorphic_params.kind != .Field_List {
		return
	}

	Prefix :: enum { Unknown, Dollar, Bare }
	prefix := Prefix.Unknown

	for field in polymorphic_params.list {
		if field == nil || field.kind != .Field {
			continue
		}
		for name in field.list {
			if name == nil {
				continue
			}
			error := false
			if name.kind == .Ident {
				switch prefix {
				case .Unknown: prefix = .Bare
				case .Dollar:  error = true
				case .Bare:
				}
			} else if name.kind == .Poly_Type {
				switch prefix {
				case .Unknown: prefix = .Dollar
				case .Dollar:
				case .Bare:    error = true
				}
			}
			if error {
				syntax_error(p, token_of_node(name), "Mixture of polymorphic $ names and normal identifiers are not allowed within record parameters")
			}
		}
	}
}
