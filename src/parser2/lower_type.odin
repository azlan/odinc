// Type-expression lowering for the parser2 frontend.
//
// Maps parser2's official-shaped type nodes onto ast.Type_Expr, the compact
// representation sema consumes. The conventions (array_len vs array_len_name
// vs array_len_expr, anonymous aggregates, procedure signatures) follow the
// frontend's type-expression lowering.
package parser2

import "../ast"

// lower_type converts a parser2 type node into ast.Type_Expr.
lower_type :: proc(l: ^Lower, n: ^Node) -> ^ast.Type_Expr {
	if n == nil {
		return nil
	}
	te := new_type_node(l)
	te.pos = int(n.begin)

	#partial switch n.kind {
	case .Bad_Expr:
		return nil

	case .Ident:
		te.kind = .Named
		te.name = n.text
		// Bare polymorphic names inside a generic scope are types, not
		// identifiers (production parse_type_expr consults poly_scope).
		if len(te.type_args) == 0 {
			for pn in l.helper.poly_scope {
				if pn == n.text {
					te.kind = .Polymorphic
					break
				}
			}
		}

	case .Poly_Type:
		te.kind = .Polymorphic
		if n.a != nil {
			te.name = n.a.text
			te.poly_ident_pos = int(n.a.begin)
		}
		if n.b != nil {
			te.elem = lower_type(l, n.b)
		}

	case .Selector_Expr:
		te.kind = .Named
		if n.a != nil {
			te.pkg = n.a.text
		}
		if n.b != nil {
			te.name = n.b.text
		}

	case .Implicit_Selector_Expr:
		te.kind = .Named
		if n.b != nil {
			te.name = arena_str2(l, ".", n.b.text)
		}

	case .Paren_Expr:
		if n.a != nil && n.a.kind == .Ternary_When_Expr {
			cond := lower_expr(l, n.a.a)
			if !when_cond_parse_time_safe(&l.helper, cond) {
				// The parser cannot evaluate the condition (e.g. a constant
				// declared in another file): keep both branches for sema
				// instead of defaulting to the first one.
				then_te := lower_type(l, n.a.b)
				else_te := lower_type(l, n.a.c)
				if then_te != nil {
					then_te.when_cond = cond
					then_te.when_else = else_te
				}
				return then_te
			}
			if eval_when_cond(&l.helper, cond) {
				return lower_type(l, n.a.b)
			}
			return lower_type(l, n.a.c)
		}
		inner := lower_type(l, n.a)
		if inner != nil {
			return inner
		}
		te.kind = .Named
		te.name = "any"

	case .Ternary_When_Expr:
		// `T when cond else U` in a type position: the production parser
		// selects the branch with the parse-time evaluator.
		cond := lower_expr(l, n.a)
		if !when_cond_parse_time_safe(&l.helper, cond) {
			then_te := lower_type(l, n.b)
			else_te := lower_type(l, n.c)
			if then_te != nil {
				then_te.when_cond = cond
				then_te.when_else = else_te
			}
			return then_te
		}
		if eval_when_cond(&l.helper, cond) {
			return lower_type(l, n.b)
		}
		return lower_type(l, n.c)

	case .Pointer_Type:
		te.kind = .Pointer
		te.elem = lower_type(l, n.a)
		if n.d != nil && n.d.kind == .Basic_Directive && n.d.text == "soa" {
			te.kind = .Soa
			te.soa_ptr = true
		}

	case .Multi_Pointer_Type:
		te.kind = .Multi_Pointer
		te.elem = lower_type(l, n.a)

	case .Array_Type:
		te.kind = .Array
		if n.a == nil {
			// `[]T` is a slice.
			te.kind = .Slice
		}
		te.elem = lower_type(l, n.b)
		if n.d != nil && n.d.kind == .Basic_Directive {
			switch n.d.text {
			case "sparse":
				te.is_sparse = true
			case "simd":
				te.kind = .Simd
				lower_array_count(l, n.a, te, false)
			case "soa":
				te.kind = .Soa
				// 1 = fixed [N], 2 = slice [] (mirrors parse_type_expr).
				te.soa_kind = n.a == nil ? 2 : 1
				lower_array_count(l, n.a, te, false)
			}
		}
		if te.kind == .Array || te.kind == .Slice {
			lower_array_count(l, n.a, te, false)
		}

	case .Dynamic_Array_Type:
		te.kind = .Dynamic
		te.elem = lower_type(l, n.a)
		if n.d != nil && n.d.kind == .Basic_Directive && n.d.text == "soa" {
			te.kind = .Soa
			te.soa_kind = 3
		}

	case .Fixed_Capacity_Dynamic_Array_Type:
		te.kind = .Dynamic
		te.dyn_fixed = true
		te.elem = lower_type(l, n.b)
		lower_array_count(l, n.a, te, false)
		if n.d != nil && n.d.kind == .Basic_Directive && n.d.text == "soa" {
			te.kind = .Soa
			te.soa_kind = 4
		}

	case .Map_Type:
		te.kind = .Map
		te.key_elem = lower_type(l, n.a)
		te.elem = lower_type(l, n.b)

	case .Matrix_Type:
		te.kind = .Matrix
		te.elem = lower_type(l, n.c)
		te.mat_row_major = n.text == "row_major"
		lower_array_count(l, n.a, te, false)
		lower_array_count(l, n.b, te, true)

	case .Struct_Type:
		te.kind = .Anonymous_Struct
		te.anon_fields = lower_field_params(l, n.list)
		te.struct_raw_union = n.tags & 1 != 0
		te.struct_packed = n.tags & 2 != 0
		te.struct_simple = n.tags & 4 != 0
		declared_as := poly_param_names(l, n.a, true)
		// A field may introduce its own poly parameter (`struct{x: $T, y: T}`)
		// which the following fields can name: accumulate left to right.
		intro_as := make([dynamic]string, 0, len(declared_as) + 4)
		defer delete(intro_as)
		for x in declared_as { append(&intro_as, x) }
		for &fld in te.anon_fields {
			fixup_bare_poly_te(fld.type_expr, intro_as[:])
			collect_type_poly_names(fld.type_expr, &intro_as)
		}

	case .Union_Type:
		te.kind = .Anonymous_Union
		te.union_no_nil = n.tags & 1 != 0
		te.union_shared_nil = n.tags & 2 != 0
		variants := arena_slice(^ast.Type_Expr, l, len(n.list))
		vi := 0
		for v in n.list {
			append_variant(l, variants, &vi, v)
		}
		te.anon_variants = variants[:vi]
		declared_au := make([dynamic]string, 0, 4)
		defer delete(declared_au)
		for tv in te.anon_variants {
			fixup_bare_poly_te(tv, declared_au[:])
			collect_type_poly_names(tv, &declared_au)
		}

	case .Enum_Type:
		te.kind = .Anonymous_Enum
		te.elem = lower_type(l, n.a)
		members := arena_slice(ast.Enum_Field, l, len(n.list))
		mi := 0
		for m in n.list {
			if m == nil || m.kind != .Enum_Field_Value {
				continue
			}
			ef := ast.Enum_Field{pos = int(m.begin)}
			if m.a != nil {
				ef.name = m.a.text
				ef.name_pos = int(m.a.begin)
			}
			if m.b != nil {
				ef.value = lower_expr(l, m.b)
			}
			members[mi] = ef
			mi += 1
		}
		te.anon_members = members[:mi]

	case .Bit_Set_Type:
		te.kind = .Bit_Set
		elem := n.a
		if elem != nil && elem.kind == .Binary_Expr && is_range_op(elem.op) {
			te.bitset_lower_expr = lower_expr(l, elem.a)
			te.bitset_upper_expr = lower_expr(l, elem.b)
			te.bitset_inclusive = elem.op == .Token_RangeFull
		} else {
			te.elem = lower_type(l, elem)
		}
		if n.b != nil {
			#partial switch n.b.kind {
			case .Ident:
				te.bitset_underlying = n.b.text
			case .Poly_Type:
				if n.b.a != nil {
					te.bitset_underlying = arena_str2(l, "$", n.b.a.text)
					te.poly_ident_pos = int(n.b.a.begin)
				}
			case .Basic_Lit:
				if tok, ok := literal_token(l, int(n.b.begin)); ok {
					te.array_len = int(tok.num.int.value)
				}
			case .Selector_Expr:
				if n.b.b != nil {
					te.bitset_underlying = n.b.b.text
				}
			case .Paren_Expr:
				if inner := unparen(n.b); inner != nil && inner.kind == .Ident {
					te.bitset_underlying = inner.text
				}
			case:
				// Anything else (e.g. `[6]u64`) is a full type expression.
				if te_under := lower_type(l, n.b); te_under != nil {
					te.bitset_underlying_te = te_under
				}
			}
		}

	case .Bit_Field_Type:
		te.kind = .Anonymous_Struct
		te.anon_fields = lower_bit_field_params(l, n.list)
		te.anon_bit_backing = lower_type(l, n.a)
		te.anon_bit_sizes = lower_bit_sizes(l, n.list)

	case .Proc_Type:
		te.kind = .Procedure
		params := lower_field_list_node(l, n.a, true)
		te.proc_params = params
		for pr in params {
			if pr.variadic {
				te.proc_variadic = true
			}
		}
		if n.b != nil {
			returns := lower_field_list_node(l, n.b, true)
			te.proc_returns = returns
		}
		if n.diverging {
			te.proc_returns = arena_slice(ast.Param, l, 1)
			never := new_type_node(l)
			never.kind = .Named
			never.name = "never"
			never.pos = int(n.begin)
			te.proc_returns[0] = ast.Param{type_expr = never}
		}
		// Every explicit convention but "odin" is C-like: no implicit context
		// parameter. The parser recorded the convention enum on the node.
		contextless, _, _ := proc_convention_flags(n.cc)
		te.proc_contextless = contextless
		// No skip when poly_scope is empty: the parameter list itself can
		// introduce names (`proc($T: type, x: T)`), which the fixup resolves
		// for later parameters.
		fixup_bare_poly_params(te.proc_params, te.proc_returns, nil, l.helper.poly_scope[:])

	case .Typeid_Type:
		// `$T: typeid/Constraint` in a field list: the production parser
		// keeps only the constraint after the slash.
		if n.a != nil {
			inner := lower_type(l, n.a)
			if inner != nil {
				return inner
			}
		}
		te.kind = .Named
		te.name = "typeid"

	case .Helper_Type:
		// #type(T) is transparent in the production parser.
		if n.text == "relative" {
			inner := lower_type(l, n.b)
			if inner != nil {
				return inner
			}
		} else {
			inner := lower_type(l, n.a)
			if inner != nil {
				return inner
			}
		}
		te.kind = .Named
		te.name = "any"

	case .Ellipsis:
		te.kind = .Named
		te.name = "any"

	case .Unary_Expr:
		// `!` means never; `?` only appears as an array length.
		if n.op == .Token_Not {
			te.kind = .Named
			te.name = "never"
		} else {
			te.kind = .Named
			te.name = "any"
		}

	case .Call_Expr:
		// `type_of(expr)` and generic instantiations `Name(T1, T2)`.
		if n.a != nil && n.a.kind == .Ident && n.a.text == "type_of" {
			te.kind = .Type_Of_Expr
			te.name = "type_of"
			if len(n.list) > 0 {
				te.array_len_expr = lower_expr(l, n.list[0])
			}
			return te
		}
		te.kind = .Named
		if n.a != nil {
			if n.a.kind == .Ident {
				te.name = n.a.text
			} else if n.a.kind == .Selector_Expr {
				if n.a.a != nil { te.pkg = n.a.a.text }
				if n.a.b != nil { te.name = n.a.b.text }
			}
		}
		if len(n.list) > 0 {
			args := arena_slice(^ast.Type_Expr, l, len(n.list))
			argc := 0
			for a in n.list {
				if is_type_shaped(a) {
					arg := lower_type(l, a)
					if arg != nil {
						args[argc] = arg
						argc += 1
					}
				} else {
					// Value argument (e.g. `Fixed(i8, 8)`): Expr_Arg.
					arg := new_type_node(l)
					arg.kind = .Expr_Arg
					arg.pos = int(a.begin)
					arg.const_expr = lower_expr(l, a)
					args[argc] = arg
					argc += 1
				}
			}
			te.type_args = args[:argc]
		}

	case .Distinct_Type:
		// The production parser has no anonymous distinct type expression;
		// keep the underlying type so sema sees something meaningful.
		inner := lower_type(l, n.a)
		if inner != nil {
			return inner
		}

	case .Basic_Directive:
		te.kind = .Named
		te.name = n.text

	case:
		te.kind = .Named
		te.name = text_at(l, n)
	}
	return te
}

unparen :: #force_inline proc(n: ^Node) -> ^Node {
	x := n
	for x != nil && x.kind == .Paren_Expr {
		x = x.a
	}
	return x
}

is_range_op :: #force_inline proc(k: Kind) -> bool {
	return k == .Token_Ellipsis || k == .Token_RangeFull || k == .Token_RangeHalf
}

// lower_array_count classifies an array/matrix dimension the way
// parse_matrix_dim does: literal value, bare name, polymorphic name, package
// qualified name, `?`, or a deferred constant expression.
lower_array_count :: proc(l: ^Lower, n: ^Node, te: ^ast.Type_Expr, is_cols: bool) {
	if n == nil {
		return
	}
	x := unparen(n)
	if x == nil {
		return
	}
	#partial switch x.kind {
	case .Basic_Lit:
		if tok, ok := literal_token(l, int(x.begin)); ok && tok.kind == .Int_Lit {
			if is_cols {
				te.mat_cols = int(tok.num.int.value)
			} else {
				te.array_len = int(tok.num.int.value)
			}
			return
		}
	case .Ident:
		if is_cols {
			te.mat_cols_name = x.text
		} else {
			te.array_len_name = x.text
		}
		return
	case .Poly_Type:
		name := "$"
		if x.a != nil {
			name = arena_str2(l, "$", x.a.text)
			if te.poly_ident_pos == 0 {
				te.poly_ident_pos = int(x.a.begin)
			}
		}
		if is_cols {
			te.mat_cols_name = name
		} else {
			te.array_len_name = name
		}
		return
	case .Selector_Expr:
		if x.a != nil && x.a.kind == .Ident && x.b != nil {
			if is_cols {
				te.mat_cols_name = x.b.text
			} else {
				te.array_len_name = x.b.text
				te.pkg = x.a.text
			}
			return
		}
	case .Unary_Expr:
		if x.op == .Token_Question && x.a == nil {
			if is_cols {
				te.mat_cols_name = "?"
			} else {
				te.array_len_name = "?"
			}
			return
		}
	case .Enum_Type:
		// `[enum{A, B}]T`: the index is the whole anonymous enum, not just
		// its (often absent) underlying type, or sema sees `[0]T`.
		te.array_index_type = lower_type(l, x)
		return
	}
	expr := lower_expr(l, x)
	if expr == nil {
		return
	}
	if expr.kind == .Ternary && expr.left != nil && when_cond_parse_time_safe(&l.helper, expr.left) {
		if eval_when_cond(&l.helper, expr.left) {
			expr = expr.right
		} else {
			expr = expr.low
		}
	}
	if !expr_has_ident(expr) {
		if v, ok := parser_const_int(l, expr); ok {
			if is_cols {
				te.mat_cols = v
			} else {
				te.array_len = v
			}
			return
		}
	}
	if is_cols {
		te.mat_cols_expr = expr
	} else {
		te.array_len_expr = expr
	}
}

// lower_field_list_node lowers a parser2 Field_List node.
lower_field_list_node :: proc(l: ^Lower, n: ^Node, signature := false) -> []ast.Param {
	if n == nil {
		return nil
	}
	if n.kind == .Field_List {
		return lower_field_params(l, n.list, signature)
	}
	if n.kind == .Field {
		return lower_field_params(l, []^Node{n}, signature)
	}
	return nil
}

// lower_field_params converts parser2 Field nodes (struct fields, procedure
// parameters and results) into ast.Param slices.
lower_field_params :: proc(l: ^Lower, fields: []^Node, signature := false) -> []ast.Param {
	params := make([dynamic]ast.Param, 0, len(fields) + 2)
	for f in fields {
		if f == nil {
			continue
		}
		if f.kind == .Field_Value {
			// Defensive: a stray field value in a field list.
			if f.b != nil {
				append(&params, ast.Param{type_expr = lower_type(l, f.b)})
			}
			continue
		}
		if f.kind != .Field {
			te := lower_type(l, f)
			if te != nil {
				append(&params, ast.Param{type_expr = te})
			}
			continue
		}
		te := lower_type(l, f.a)
		def: ^ast.Expr
		if f.b != nil {
			def = lower_expr(l, f.b)
		}
		tag := ""
		if f.text != "" {
			if bytes, ok := decode_raw_string(l, f.text); ok {
				tag = string(bytes)
				append(&l.owned_bytes, bytes)
			}
		}
		if .Soa_Split in f.flags {
			// The field attribute is a layout tag: soa_flatten_fields and the
			// SOA column machinery look for it in the field tag text.
			if tag == "" {
				tag = "soa_split"
			} else {
				buf := make([]u8, len(tag) + 10)
				copy(buf, tag)
				copy(buf[len(tag):], " soa_split")
				tag = string(buf)
				append(&l.owned_bytes, buf)
			}
		}
		variadic := .Ellipsis in f.flags
		if f.a != nil && f.a.kind == .Ellipsis {
			variadic = true
			te = lower_type(l, f.a.a)
		}
		if len(f.list) == 0 {
			param := ast.Param{
				name = "",
				name_pos = int(f.begin),
				type_expr = te,
				default_expr = def,
				tag = tag,
				is_using = .Using in f.flags,
				using_ok = l.using_ok,
				is_subtype = .Subtype in f.flags,
				variadic = variadic,
				any_int = .Any_Int in f.flags,
				by_ptr = .By_Ptr in f.flags,
			}
			append(&params, param)
			continue
		}
		for name_node in f.list {
			if name_node == nil {
				continue
			}
			param_name := name_node.text
			if signature && param_name == "_" {
				// Official synthesizes `_` for bare types in a signature; an
				// explicitly written `_` is a real (blank) parameter name.
				explicit := int(name_node.begin) < len(l.src.text) && l.src.text[int(name_node.begin)] == '_' && (f.a == nil || name_node.begin != f.a.begin)
				if !explicit {
					param_name = ""
				}
			}
			// `#any_int a` in a signature: parser2 leaves it as an unnamed
			// field of type `a`; the production AST is `a: int` with any_int.
			if .Any_Int in f.flags && name_node.text == "_" && def == nil && f.a != nil && f.a.kind == .Ident {
				int_te := new_type_node(l)
				int_te.kind = .Named
				int_te.name = "int"
				int_te.pos = int(f.a.begin)
				append(&params, ast.Param{name = f.a.text, name_pos = int(f.a.begin), type_expr = int_te, any_int = true})
				continue
			}
			param := ast.Param{
				name = param_name,
				name_pos = int(name_node.begin),
				type_expr = te,
				default_expr = def,
				tag = tag,
				is_using = .Using in f.flags,
				using_ok = l.using_ok,
				is_subtype = .Subtype in f.flags,
				variadic = variadic,
				any_int = .Any_Int in f.flags,
				by_ptr = .By_Ptr in f.flags,
			}
			if name_node.kind == .Poly_Type {
				inner := name_node.a
				if inner != nil {
					param.name = arena_str2(l, "$", inner.text)
				} else {
					param.name = "$"
				}
			}
			append(&params, param)
		}
	}
	return params[:]
}

// lower_bit_field_params converts bit_field fields to struct parameters.
lower_bit_field_params :: proc(l: ^Lower, fields: []^Node) -> []ast.Param {
	params := make([dynamic]ast.Param, 0, len(fields))
	for f in fields {
		if f == nil || f.kind != .Bit_Field_Field {
			continue
		}
		param: ast.Param
		if f.a != nil {
			param.name = f.a.text
			param.name_pos = int(f.a.begin)
		}
		param.type_expr = lower_type(l, f.b)
		if f.text != "" {
			if bytes, ok := decode_raw_string(l, f.text); ok {
				param.tag = string(bytes)
				append(&l.owned_bytes, bytes)
			}
		}
		append(&params, param)
	}
	return params[:]
}

// lower_bit_sizes converts the `| N` widths of a bit_field's fields to AST
// expressions, in declaration order (parallel to lower_bit_field_params).
lower_bit_sizes :: proc(l: ^Lower, fields: []^Node) -> []^ast.Expr {
	sizes := make([dynamic]^ast.Expr, 0, len(fields))
	for f in fields {
		if f == nil || f.kind != .Bit_Field_Field {
			continue
		}
		append(&sizes, lower_expr_heaproot(l, f.c))
	}
	return sizes[:]
}

// parser_const_int folds a lowered constant expression with the production
// parser's evaluator.
parser_const_int :: #force_inline proc(l: ^Lower, e: ^ast.Expr) -> (int, bool) {
	return eval_parser_const_int(&l.helper, e)
}
