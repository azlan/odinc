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
		expect_token(p, .Token_OpenParen)
		if p.curr_token.kind != .Token_CloseParen {
			n.a = parse_expr(p, false)
		}
		expect_token(p, .Token_CloseParen)
		p.expr_level -= 1
	}
	return n
}

PROC_TAG_BOUNDS_CHECK    :: 1 << 0
PROC_TAG_NO_BOUNDS_CHECK :: u64(1 << 1)
PROC_TAG_TYPE_ASSERT     :: 1 << 2
PROC_TAG_NO_TYPE_ASSERT  :: 1 << 3
PROC_TAG_REQUIRE_RESULTS :: u64(1 << 4)
PROC_TAG_OPTIONAL_OK     :: 1 << 5
PROC_TAG_OPTIONAL_ALLOCATOR_ERROR :: u64(1 << 6)

parse_proc_tags :: proc(p: ^Parser, tags: ^u64) {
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
			syntax_error(p, p.prev_token, "Unknown procedure type tag #%s", tag_name)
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
	if expr.kind != .Proc_Lit && expr.kind != .Call_Expr {
		syntax_error(p, token_of_node(expr), "%s must be followed by a procedure literal or call", token.text)
		return ast_bad_expr(p, token, p.curr_token)
	}
	return expr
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
		return ast_basic_lit(p, advance_token(p))

	case .Token_OpenBrace:
		if !lhs {
			return parse_literal_value(p, nil)
		}

	case .Token_OpenParen:
		open := expect_token(p, .Token_OpenParen)
		if p.prev_token.kind == .Token_CloseParen {
			close := expect_token(p, .Token_CloseParen)
			syntax_error(p, open, "Invalid parentheses expression with no inside expression")
			return ast_bad_expr(p, open, close)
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

		close := expect_token(p, .Token_CloseParen)
		return ast_paren_expr(p, operand, open, close)

	case .Token_distinct:
		token := expect_token(p, .Token_distinct)
		return ast_distinct_type(p, token, parse_type(p))

	case .Token_Hash:
		token := expect_token(p, .Token_Hash)
		name := expect_token(p, .Token_Ident)
		switch name.text {
		case "type":
			return ast_helper_type(p, token, parse_type(p))
		case "simd":
			tag := ast_basic_directive(p, token, name)
			original_type := parse_type(p)
			type_ := unparen_expr(original_type)
			if type_ != nil && type_.kind == .Array_Type {
				_ = tag
			} else if type_ != nil {
				syntax_error(p, token, "Expected a fixed array type after #%s", name.text)
			}
			return original_type
		case "soa", "sparse":
			tag := ast_basic_directive(p, token, name)
			original_type := parse_type(p)
			type_ := unparen_expr(original_type)
			if type_ == nil {
				syntax_error(p, token, "Expected a type after #%s", name.text)
			}
			_ = tag
			return original_type
		case "row_major", "column_major":
			original_type := parse_type(p)
			return original_type
		case "force_inline", "force_no_inline", "must_tail":
			return parse_inlining_or_tailing_operand(p, name)
		case "partial":
			tag := ast_basic_directive(p, token, name)
			original_expr := parse_expr(p, lhs)
			expr := unparen_expr(original_expr)
			if expr == nil {
				syntax_error(p, name, "Expected a compound literal after #%s", name.text)
				return ast_bad_expr(p, token, name)
			}
			if expr.kind == .Compound_Lit {
				_ = tag
			} else {
				syntax_error(p, name, "Expected a compound literal after #%s", name.text)
			}
			return original_expr
		}
		return ast_basic_directive(p, token, name)

	case .Token_proc:
		token := expect_token(p, .Token_proc)

		if p.curr_token.kind == .Token_OpenBrace {
			open := expect_token(p, .Token_OpenBrace)
			args_tmp := make([dynamic]^Node, 0, 8)
			for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
				elem := parse_expr(p, false)
				if p.curr_token.kind == .Token_where {
					where_tok := expect_token(p, .Token_where)
					cond := parse_expr(p, false)
					elem = ast_binary_expr(p, where_tok, elem, cond)
				}
				append(&args_tmp, elem)
				if !allow_field_separator(p) {
					break
				}
			}
			close := expect_token(p, .Token_CloseBrace)
			if len(args_tmp) == 0 {
				syntax_error(p, token, "Expected a least 1 argument in a procedure group")
			}
			args := finish_list(p.out, &args_tmp)
			return ast_proc_group(p, token, open, close, args)
		}

		type_ := parse_proc_type(p, token)
		where_token: Token

		skip_possible_newline_for_literal(p)
		if p.curr_token.kind == .Token_where {
			where_token = expect_token(p, .Token_where)
			prev_level := p.expr_level
			p.expr_level = -1
			_ = parse_rhs_expr_list(p)
			p.expr_level = prev_level
		}

		tags: u64
		parse_proc_tags(p, &tags)
		if tags & PROC_TAG_REQUIRE_RESULTS != 0 {
			tags &= ~PROC_TAG_REQUIRE_RESULTS
		}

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
			return ast_proc_lit(p, type_, nil)
		} else if p.curr_token.kind == .Token_OpenBrace {
			curr_proc := p.curr_proc
			p.curr_proc = type_
			body := parse_body(p)
			p.curr_proc = curr_proc
			return ast_proc_lit(p, type_, body)
		} else if allow_token(p, .Token_do) {
			curr_proc := p.curr_proc
			p.curr_proc = type_
			body := parse_stmt(p)
			p.curr_proc = curr_proc
			syntax_error(p, token, "'do' for procedure bodies is not allowed, prefer {}")
			_ = body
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
		token := expect_token(p, .Token_typeid)
		return ast_typeid_type(p, token, nil)

	case .Token_Pointer:
		token := expect_token(p, .Token_Pointer)
		elem := parse_type(p)
		return ast_pointer_type(p, token, elem)

	case .Token_Mul:
		return parse_unary_expr(p, true)

	case .Token_OpenBracket:
		token := expect_token(p, .Token_OpenBracket)
		count_expr: ^Node
		if p.curr_token.kind == .Token_Pointer {
			expect_token(p, .Token_Pointer)
			expect_token(p, .Token_CloseBracket)
			return ast_multi_pointer_type(p, token, parse_type(p))
		} else if p.curr_token.kind == .Token_Question {
			count_expr = ast_unary_expr(p, expect_token(p, .Token_Question), nil)
		} else if allow_token(p, .Token_dynamic) {
			capacity: ^Node
			if p.curr_token.kind == .Token_Semicolon && p.curr_token.text == ";" {
				expect_token(p, .Token_Semicolon)
				capacity = parse_expr(p, false)
			} else if allow_token(p, .Token_Comma) || allow_token(p, .Token_Semicolon) {
				pp := token_to_string(p.prev_token)
				syntax_error(p, p.prev_token, "Expected a semicolon, got a %s", pp)
				capacity = parse_expr(p, false)
			}
			expect_token(p, .Token_CloseBracket)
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
		expect_token(p, .Token_CloseBracket)
		return ast_array_type(p, token, count_expr, parse_type(p))

	case .Token_map:
		token := expect_token(p, .Token_map)
		expect_token_after(p, .Token_OpenBracket, "map")
		key := parse_expr(p, true)
		expect_token(p, .Token_CloseBracket)
		value := parse_type(p)
		return ast_map_type(p, token, key, value)

	case .Token_struct:
		token := expect_token(p, .Token_struct)
		if allow_token(p, .Token_OpenParen) {
			param_count: int
			polymorphic_params := parse_field_list(p, &param_count, {}, .Token_CloseParen, true, true)
			if param_count == 0 {
				syntax_error(p, token, "Expected at least 1 polymorphic parameter")
				_ = polymorphic_params
			}
			expect_token_after(p, .Token_CloseParen, "parameter list")
		}

		prev_level := p.expr_level
		p.expr_level = -1
		for allow_token(p, .Token_Hash) {
			tag := expect_token_after(p, .Token_Ident, "#")
			switch tag.text {
			case "packed", "raw_union", "simple", "all_or_none":
				// Layout flags are recorded by later slices; accepted here.
			case "align", "min_field_align", "max_field_align":
				_ = parse_expr(p, true)
			case:
				syntax_error(p, tag, "Invalid struct tag '#%s'", tag.text)
			}
		}
		p.expr_level = prev_level

		skip_possible_newline_for_literal(p)
		if p.curr_token.kind == .Token_where {
			expect_token(p, .Token_where)
			prev := p.expr_level
			p.expr_level = -1
			_ = parse_rhs_expr_list(p)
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
		return ast_struct_type(p, token, field_list)

	case .Token_union:
		token := expect_token(p, .Token_union)
		if allow_token(p, .Token_OpenParen) {
			param_count: int
			_ = parse_field_list(p, &param_count, {}, .Token_CloseParen, true, true)
			expect_token_after(p, .Token_CloseParen, "parameter list")
		}
		for allow_token(p, .Token_Hash) {
			tag := expect_token_after(p, .Token_Ident, "#")
			switch tag.text {
			case "no_nil", "shared_nil", "maybe":
			case "align":
				_ = parse_expr(p, true)
			case:
				syntax_error(p, tag, "Invalid union tag '#%s'", tag.text)
			}
		}
		skip_possible_newline_for_literal(p)
		if p.curr_token.kind == .Token_where {
			expect_token(p, .Token_where)
			prev := p.expr_level
			p.expr_level = -1
			_ = parse_rhs_expr_list(p)
			p.expr_level = prev
		}
		skip_possible_newline_for_literal(p)
		expect_token_after(p, .Token_OpenBrace, "union")
		variants := parse_union_variant_list(p)
		expect_closing_brace_of_field_list(p)
		return ast_union_type(p, token, variants)

	case .Token_enum:
		token := expect_token(p, .Token_enum)
		base_type: ^Node
		if p.curr_token.kind != .Token_OpenBrace {
			base_type = parse_type(p)
		}
		skip_possible_newline_for_literal(p)
		expect_token(p, .Token_OpenBrace)
		values := parse_enum_field_list(p)
		expect_closing_brace_of_field_list(p)
		return ast_enum_type(p, token, base_type, values)

	case .Token_bit_set:
		token := expect_token(p, .Token_bit_set)
		expect_token(p, .Token_OpenBracket)
		elem: ^Node
		underlying: ^Node
		prev_allow_range := p.allow_range
		p.allow_range = true
		elem = parse_expr(p, true)
		p.allow_range = prev_allow_range
		if elem == nil {
			syntax_error(p, token, "Expected a type or range, got nothing")
		}
		if p.curr_token.kind == .Token_Semicolon && p.curr_token.text == ";" {
			expect_token(p, .Token_Semicolon)
			underlying = parse_type(p)
		} else if allow_token(p, .Token_Comma) || allow_token(p, .Token_Semicolon) {
			pp := token_to_string(p.prev_token)
			syntax_error(p, p.prev_token, "Expected a semicolon, got a %s", pp)
			underlying = parse_type(p)
		}
		expect_token(p, .Token_CloseBracket)
		return ast_bit_set_type(p, token, elem, underlying)
	}
	return nil
}

parse_union_variant_list :: proc(p: ^Parser) -> []^Node {
	tmp := make([dynamic]^Node, 0, 8)
	for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
		type_ := parse_type(p)
		if type_ != nil && type_.kind != .Bad_Expr {
			append(&tmp, type_)
		}
		if !allow_field_separator(p) {
			break
		}
	}
	return finish_list(p.out, &tmp)
}

parse_enum_field_list :: proc(p: ^Parser) -> []^Node {
	tmp := make([dynamic]^Node, 0, 8)
	for p.curr_token.kind != .Token_CloseBrace && p.curr_token.kind != .Token_EOF {
		name := parse_value(p)
		value: ^Node
		if p.curr_token.kind == .Token_Eq {
			expect_token(p, .Token_Eq)
			value = parse_value(p)
		}
		append(&tmp, ast_enum_field_value(p, name, value))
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
			token = advance_token(p)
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
	defer {
		p.allow_type = prev_allow_type
		p.expr_level = prev_expr_level
	}

	p.allow_type = true
	p.expr_level = -1

	parse_nesting_push(p)
	defer parse_nesting_pop(p)

	outer_peak := p.nesting_peak
	p.nesting_peak = p.nesting_depth

	lhs := true
	operand := parse_operand(p, lhs)
	type_ := parse_atom_expr(p, operand, lhs)

	if outer_peak > p.nesting_peak {
		p.nesting_peak = outer_peak
	}
	return type_
}

parse_var_type :: proc(p: ^Parser, allow_ellipsis: bool, allow_typeid_token: bool) -> ^Node {
	if allow_ellipsis && p.curr_token.kind == .Token_Ellipsis {
		tok := advance_token(p)
		type_ := parse_type_or_ident(p)
		if type_ == nil {
			syntax_error(p, tok, "variadic field missing type after '..'")
			type_ = ast_bad_expr(p, tok, p.curr_token)
		}
		return ast_ellipsis(p, tok, type_)
	}
	type_: ^Node
	if allow_typeid_token && p.curr_token.kind == .Token_typeid {
		token := expect_token(p, .Token_typeid)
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

	expect_token(p, .Token_OpenParen)
	p.expr_level += 1
	params := parse_field_list(p, nil, FIELD_FLAG_SIGNATURE, .Token_CloseParen, true, true)
	if file_allow_newline(p) {
		skip_possible_newline(p)
	}
	p.expr_level -= 1
	expect_token_after(p, .Token_CloseParen, "parameter list")
	results := parse_results(p)
	return ast_proc_type(p, proc_token, params, results)
}

parse_results :: proc(p: ^Parser) -> ^Node {
	if !allow_token(p, .Token_ArrowRight) {
		return nil
	}
	if allow_token(p, .Token_Not) {
		return nil
	}
	prev_level := p.expr_level
	defer {
		p.expr_level = prev_level
	}
	if p.curr_token.kind != .Token_OpenParen {
		begin_token := p.curr_token
		empty_names := make([dynamic]^Node, 0, 1) // never filled: official passes an empty array
		list_tmp := make([dynamic]^Node, 0, 1)
		type_ := parse_type(p)
		append(&list_tmp, ast_field(p, finish_list(p.out, &empty_names), type_, nil, {}, Token{}))
		return ast_field_list(p, begin_token, finish_list(p.out, &list_tmp))
	}
	expect_token(p, .Token_OpenParen)
	list := parse_field_list(p, nil, {.Results}, .Token_CloseParen, true, false)
	if file_allow_newline(p) {
		skip_possible_newline(p)
	}
	expect_token_after(p, .Token_CloseParen, "parameter list")
	return list
}

parse_struct_field_list :: proc(p: ^Parser, name_count: ^int) -> ^Node {
	return parse_field_list(p, name_count, FIELD_FLAG_STRUCT, .Token_CloseBrace, false, false)
}

// parse_field_prefixes handles `using` and `#name` field prefixes (official
// parse_field_prefixes / is_token_field_prefix).
parse_field_prefixes :: proc(p: ^Parser, allowed_flags: Field_Flags) -> Field_Flags {
	flags: Field_Flags
	loop: for {
		#partial switch p.curr_token.kind {
		case .Token_using:
			advance_token(p)
			flags += {.Using}
		case .Token_Hash:
			next := peek_token(p)
			if next.kind == .Token_Ident {
				switch next.text {
				case "simd", "type", "row_major", "column_major", "sparse", "soa":
					break loop
				}
			}
			advance_token(p) // '#'
			if p.curr_token.kind == .Token_Ident {
				switch p.curr_token.text {
				case "no_alias":     flags += {.No_Alias}
				case "no_capture":   flags += {.No_Capture}
				case "c_vararg":     flags += {.CVararg}
				case "const":        flags += {.Const}
				case "any_int":      flags += {.Any_Int}
				case "subtype":      flags += {.Subtype}
				case "soa_split":    flags += {.Soa_Split}
				case "by_ptr":       flags += {.By_Ptr}
				case "no_broadcast": flags += {.No_Broadcast}
				case:
					syntax_error(p, p.curr_token, "Unknown field prefix '#%s'", p.curr_token.text)
				}
				advance_token(p)
			} else {
				break loop
			}
		case:
			break loop
		}
	}
	_ = allowed_flags
	return flags
}

convert_to_ident_list :: proc(p: ^Parser, list: []Field_Item, allow_poly_names: bool) -> []^Node {
	tmp := make([dynamic]^Node, 0, len(list))
	for item in list {
		node := unparen_expr(item.node)
		if node == nil {
			continue
		}
		#partial switch node.kind {
		case .Ident:
			append(&tmp, node)
		case .Poly_Type:
			if !allow_poly_names {
				syntax_error(p, p.curr_token, "Expected a non-polymorphic identifier")
			}
			append(&tmp, node)
		case:
			syntax_error(p, p.curr_token, "Expected an identifier, got a non-identifier expression")
		}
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
				syntax_error(p, p.curr_token, "Mixture of polymorphic and non-polymorphic identifiers")
				return any_polymorphic_names
			}
		} else {
			if name.kind == .Poly_Type {
				any_polymorphic_names = true
				syntax_error(p, p.curr_token, "Mixture of polymorphic and non-polymorphic identifiers")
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
	params_tmp := make([dynamic]^Node, 0, 8)
	list := make([dynamic]Field_Item, 0, 8)
	defer delete(list)

	allow_poly_names := allow_typeid_token
	total_name_count := 0
	allow_ellipsis := .Ellipsis in allowed_flags
	seen_ellipsis := false
	is_signature := allowed_flags & FIELD_FLAG_SIGNATURE == FIELD_FLAG_SIGNATURE

	for p.curr_token.kind != follow &&
	    p.curr_token.kind != .Token_Colon &&
	    p.curr_token.kind != .Token_EOF {
		flags := parse_field_prefixes(p, allowed_flags)
		param := parse_var_type(p, allow_ellipsis, allow_typeid_token)
		if param != nil && param.kind == .Ellipsis {
			if seen_ellipsis {
				syntax_error(p, token_of_node(param), "Extra variadic parameter after ellipsis")
			}
			seen_ellipsis = true
		} else if seen_ellipsis {
			syntax_error(p, p.curr_token, "Extra parameter after ellipsis")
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
			token := Token{kind = .Token_Ident, text = "_", pos = item.node.begin, end = item.node.begin}
			if .Results in allowed_flags {
				token.text = ""
			}
			names_tmp := make([dynamic]^Node, 0, 1)
			append(&names_tmp, ast_ident(p, token))
			names := finish_list(p.out, &names_tmp)
			tag: Token
			param := ast_field(p, names, item.node, nil, item.flags, tag)
			append(&params_tmp, param)
		}
		if name_count != nil {
			name_count^ = total_name_count
		}
		return ast_field_list(p, start_token, finish_list(p.out, &params_tmp))
	}

	// proc(ident, ident, ident: Type)
	if p.prev_token.kind == .Token_Comma {
		syntax_error(p, p.prev_token, "Trailing comma before a colon is not allowed")
	}
	names := convert_to_ident_list(p, list[:], allow_poly_names)
	if len(names) == 0 {
		syntax_error(p, p.curr_token, "Empty field declaration")
	}
	_ = check_procedure_name_list(p, names)
	set_flags: Field_Flags
	if len(list) > 0 {
		set_flags = list[0].flags
	}
	total_name_count += len(names)

	type_: ^Node
	default_value: ^Node
	tag: Token

	expect_token_after(p, .Token_Colon, "field list")
	if p.curr_token.kind != .Token_Eq {
		type_ = parse_var_type(p, allow_ellipsis, allow_typeid_token)
		tt := unparen_expr(type_)
		if tt == nil {
			syntax_error(p, p.prev_token, "Invalid type expression in field list")
		} else if is_signature && tt.kind == .Typeid_Type && tt.a != nil {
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
		syntax_error(p, p.curr_token, "Default parameters are not allowed for structs")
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
	append(&params_tmp, ast_field(p, names, type_, default_value, set_flags, tag))
	if !more_fields {
		if name_count != nil {
			name_count^ = total_name_count
		}
		return ast_field_list(p, start_token, finish_list(p.out, &params_tmp))
	}

	for p.curr_token.kind != follow &&
	    p.curr_token.kind != .Token_EOF &&
	    p.curr_token.kind != .Token_Semicolon {
		set_flags2 := parse_field_prefixes(p, allowed_flags)
		tag2: Token
		names2 := parse_ident_list(p, allow_poly_names)
		if len(names2) == 0 {
			syntax_error(p, p.curr_token, "Empty field declaration")
			break
		}
		_ = check_procedure_name_list(p, names2)
		total_name_count += len(names2)

		type2: ^Node
		default2: ^Node
		expect_token_after(p, .Token_Colon, "field list")
		if p.curr_token.kind != .Token_Eq {
			type2 = parse_var_type(p, allow_ellipsis, allow_typeid_token)
			tt := unparen_expr(type2)
			if is_signature && tt != nil && tt.kind == .Typeid_Type && tt.a != nil {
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
		append(&params_tmp, ast_field(p, names2, type2, default2, set_flags2, tag2))
		if !ok {
			break
		}
	}

	if name_count != nil {
		name_count^ = total_name_count
	}
	return ast_field_list(p, start_token, finish_list(p.out, &params_tmp))
}
