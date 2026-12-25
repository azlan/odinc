// EXPERIMENTAL: expression lowering for the parser2 frontend.
//
// Maps parser2's generic expression nodes onto ast.Expr, following the shapes
// the production parser (src/parser) produces for sema: parentheses are
// dropped, procedure literals are hoisted into nested procedures, intrinsic
// directives become their dedicated expression kinds.
package parser2

import "core:os"

import "../ast"
import "../diag"
import "../source"

lower_expr :: proc(l: ^Lower, n: ^Node) -> ^ast.Expr {
	if n == nil {
		return nil
	}
	if l.in_where && is_type_only_node(n) {
		// `where T == ^u64`: the production parser marks type operands with
		// the synthetic `__type_expr` identifier.
		e := new_expr_node(l)
		e.pos = int(n.begin)
		e.kind = .Ident
		e.name = "__type_expr"
		e.type_expr = lower_type(l, n)
		return e
	}
	// Kinds lowered by a dedicated routine return their own node: dispatch
	// them before allocating the generic one so no expression node is wasted.
	#partial switch n.kind {
	case .Bad_Expr:
		return nil
	case .Unary_Expr:
		return lower_unary(l, n)
	case .Binary_Expr:
		return lower_binary(l, n)
	case .Call_Expr:
		return lower_call(l, n, false)
	case .Selector_Call_Expr:
		return lower_arrow_call(l, n)
	case .Compound_Lit:
		return lower_compound_lit(l, n)
	case .Proc_Lit:
		return lower_proc_literal_expr(l, n)
	case .Asm_Template:
		if !l.asm_callee {
			diag.add(l.diags, int(n.begin), "'asm' templates must either be defined as a declaration or within a procedure call directly")
			l.failed = true
		}
		return lower_asm_literal_expr(l, n)
	case .Basic_Directive:
		// Unparenthesized `#run expr`: the operand rides on the directive
		// node and carries the compile-time-execution marker, exactly like
		// the production parser's `is_run` on the expression itself.
		if n.text == "run" && n.a != nil {
			inner := lower_expr(l, n.a)
			if inner != nil {
				inner.is_run = true
			}
			return inner
		}
		return lower_basic_directive(l, n, nil)
	}
	e := new_expr_node(l)
	e.pos = int(n.begin)

	#partial switch n.kind {

	case .Ident:
		// parser2 has no true/false/nil keywords: the official tokenizer keeps
		// them as identifiers. The production AST has dedicated literals.
		// Length-first dispatch so non-keyword identifiers (the common
		// case) cost one integer compare instead of up to three
		// string_eq calls.
		is_ident := true
		switch len(n.text) {
		case 3:
			if n.text == "nil" {
				e.kind = .Nil_Literal
				is_ident = false
			}
		case 4:
			if n.text == "true" {
				e.kind = .Bool_Literal
				e.bool_value = true
				is_ident = false
			}
		case 5:
			if n.text == "false" {
				e.kind = .Bool_Literal
				is_ident = false
			}
		}
		if is_ident {
			e.kind = .Ident
			e.name = n.text
		}

	case .Implicit:
		e.kind = .Ident
		e.name = "context"

	case .Uninit:
		e.kind = .Uninitialized

	case .Basic_Lit:
		lower_basic_lit(l, n, e)

	case .Poly_Type:
		// A polymorphic type used as a value: same convention as the
		// production parser, an Int_Literal carrying a Type_Expr.
		e.kind = .Int_Literal
		e.type_expr = lower_type(l, n)

	case .Paren_Expr:
		inner := lower_expr(l, n.a)
		if inner != nil {
			return inner
		}
		e.kind = .Ident
		e.name = "_"

	case .Ternary_If_Expr:
		e.kind = .Ternary
		e.left = lower_expr(l, n.a)
		e.right = lower_expr(l, n.b)
		e.low = lower_expr(l, n.c)

	case .Ternary_When_Expr:
		e.kind = .Ternary
		e.left = lower_expr(l, n.a)
		e.right = lower_expr(l, n.b)
		e.low = lower_expr(l, n.c)

	case .Selector_Expr:
		e.kind = .Field
		e.left = lower_expr(l, n.a)
		if n.b != nil {
			e.name = n.b.text
		}

	case .Implicit_Selector_Expr:
		e.kind = .Implicit_Selector
		if n.b != nil {
			e.pos = int(n.b.begin)
			e.name = n.b.text
		}

	case .Index_Expr:
		e.kind = .Index
		e.left = lower_expr(l, n.a)
		e.right = lower_expr(l, n.b)

	case .Matrix_Index_Expr:
		e.kind = .Index
		e.left = lower_expr(l, n.a)
		e.right = lower_expr(l, n.b)
		col := lower_expr(l, n.c)
		if col != nil {
			e.args = root_slice(^ast.Expr, l, 1)
			e.args[0] = col
		}

	case .Slice_Expr:
		e.kind = .Slice_Expr
		e.left = lower_expr(l, n.a)
		e.low = lower_expr(l, n.b)
		e.high = lower_expr(l, n.c)

	case .Deref_Expr:
		e.kind = .Deref
		e.left = lower_expr(l, n.a)

	case .Type_Assertion:
		e.kind = .Type_Assert
		e.left = lower_expr(l, n.a)
		if n.b != nil {
			if n.b.kind == .Unary_Expr && n.b.op == .Token_Question {
				// `x.?`: no type expression.
			} else if n.b.kind == .Ident && n.b.text == "type" {
				e.type_switch = true
			} else {
				e.type_expr = lower_type(l, n.b)
			}
		}

	case .Or_Else_Expr:
		e.kind = .Or_Else
		e.left = lower_expr(l, n.a)
		e.right = lower_expr(l, n.b)

	case .Or_Return_Expr:
		e.kind = .Or_Return
		e.left = lower_expr(l, n.a)

	case .Or_Branch_Expr:
		if n.op == .Token_or_break {
			e.kind = .Or_Break
		} else {
			e.kind = .Or_Continue
		}
		e.left = lower_expr(l, n.a)
		if n.b != nil {
			e.name = n.b.text
		}

	case .Type_Cast:
		// parser2 does not record which keyword introduced the cast; the
		// source does. The production AST represents `transmute(T)x` as the
		// intrinsic call `transmute(T, x)` and `cast(T)x` as a Cast node.
		if has_keyword_at(l, int(n.begin), "transmute") {
			e.kind = .Call
			e.name = "transmute"
			te := lower_type(l, n.a)
			type_node := new_expr_node(l)
			type_node.kind = .Int_Literal
			type_node.pos = int(n.a.begin if n.a != nil else n.begin)
			type_node.type_expr = te
			expr := lower_expr(l, n.b)
			e.args = root_slice(^ast.Expr, l, 2)
			e.args[0] = type_node
			e.args[1] = expr
		} else {
			e.kind = .Cast
			e.type_expr = lower_type(l, n.a)
			e.left = lower_expr(l, n.b)
		}

	case .Auto_Cast:
		e.kind = .Call
		e.name = "auto_cast"
		operand := lower_expr(l, n.a)
		if operand != nil {
			e.args = root_slice(^ast.Expr, l, 1)
			e.args[0] = operand
		}

	case .Ellipsis:
		e.kind = .Spread
		e.left = lower_expr(l, n.a)

	case .Proc_Group:
		e.kind = .Ident
		e.name = "_"

	case:
		// Types and other type-shaped nodes used as values.
		te := lower_type(l, n)
		if te != nil {
			e.kind = .Int_Literal
			e.type_expr = te
		} else {
			e.kind = .Ident
			e.name = "_"
		}
	}
	return e
}

// plain_int_literal decodes a bare decimal integer that cannot overflow
// u64/i64. It exists to skip a full production-lexer re-scan (with its u128
// arithmetic) for the overwhelmingly common literal; anything with a prefix,
// separator, suffix, fraction or exponent returns false and goes through the
// lexer exactly as before.
plain_int_literal :: #force_inline proc(text: string) -> (u64, bool) #no_bounds_check {
	n := len(text)
	if n == 0 || n > 18 {
		return 0, false
	}
	if text[0] == '0' && n > 1 {
		return 0, false
	}
	v := u64(0)
	for i in 0 ..< n {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + u64(c - '0')
	}
	return v, true
}

// prefixed_int_literal decodes a 0x/0o/0b integer with no suffix that cannot
// overflow u64, skipping the production-lexer re-scan for the second most
// common literal shape (hex masks and bit patterns especially). Underscores
// are transparent exactly as in the scanner; the digit caps are the widest
// run whose value always fits u64 (16 hex, 20 octal, 62 binary), so a longer
// run falls back to the scanner instead of needing overflow handling.
prefixed_int_literal :: #force_inline proc(text: string) -> (u64, bool) #no_bounds_check {
	n := len(text)
	if n < 3 || text[0] != '0' {
		return 0, false
	}
	base := u64(0)
	max_digits := 0
	switch text[1] {
	case 'x', 'X': base, max_digits = 16, 16
	case 'o', 'O': base, max_digits = 8, 20
	case 'b', 'B': base, max_digits = 2, 62
	case: return 0, false
	}
	v := u64(0)
	nd := 0
	for i in 2 ..< n {
		c := text[i]
		if c == '_' {
			continue
		}
		d := u64(0)
		switch {
		case c >= '0' && c <= '9': d = u64(c - '0')
		case c >= 'a' && c <= 'f': d = u64(c - 'a') + 10
		case c >= 'A' && c <= 'F': d = u64(c - 'A') + 10
		case: return 0, false
		}
		if d >= base {
			return 0, false
		}
		nd += 1
		if nd > max_digits {
			return 0, false
		}
		v = v * base + d
	}
	if nd == 0 {
		return 0, false
	}
	return v, true
}

// lower_basic_lit classifies a literal node using the original lexer token
// (parser2 nodes keep only the source text).
lower_basic_lit :: proc(l: ^Lower, n: ^Node, e: ^ast.Expr) {
	e.pos = int(n.begin)
	if text := text_at(l, n); text != "" {
		if v, is_plain := plain_int_literal(text); is_plain {
			e.kind = .Int_Literal
			e.int_value = v
			return
		}
		if v, is_prefixed := prefixed_int_literal(text); is_prefixed {
			e.kind = .Int_Literal
			e.int_value = v
			return
		}
		// Verbatim string/char fast paths: these copy exactly what
		// decode_string_literal would produce for a raw string, a
		// triple-quoted string without newlines/escapes, a quoted string
		// without escapes, or a single-byte char, skipping both the
		// production-lexer re-scan (literal_token) and the decoder scan.
		// Anything else (escapes, deindenting triples, multi-byte runes,
		// malformed text) falls through to the full path below, which
		// also owns diagnostics for malformed literals. The allocated
		// copy has the same ownership as a decoded buffer: the
		// expression owns it and destroy_expr frees it for root exprs.
		if len(text) >= 2 {
			q := text[0]
			if q == '`' || q == '"' {
				is_triple := len(text) >= 6 && text[1] == q && text[2] == q
				if is_triple {
					if text[len(text) - 1] == q && text[len(text) - 2] == q && text[len(text) - 3] == q {
						body := text[3:len(text) - 3]
						verbatim := true
						#no_bounds_check for i in 0 ..< len(body) {
							c := body[i]
							if c == '\n' || (q == '"' && c == '\\') {
								verbatim = false
								break
							}
						}
						if verbatim {
							e.kind = .String_Literal
							bytes := make([]u8, len(body))
							copy(bytes, body)
							e.string_bytes = bytes
							return
						}
					}
				} else if text[len(text) - 1] == q {
					body := text[1:len(text) - 1]
					verbatim := true
					if q == '"' {
						#no_bounds_check for i in 0 ..< len(body) {
							c := body[i]
							if c == '\\' || c == '\n' || c == '"' {
								verbatim = false
								break
							}
						}
					}
					if verbatim {
						e.kind = .String_Literal
						bytes := make([]u8, len(body))
						copy(bytes, body)
						e.string_bytes = bytes
						return
					}
				}
			} else if q == '\'' && len(text) == 3 && text[2] == '\'' && text[1] != '\\' && text[1] != '\'' && text[1] < 0x80 {
				e.kind = .Char_Literal
				e.int_value = u64(text[1])
				return
			}
			// Well-formed quoted string: decode straight from the node span.
			// The lexer already validated the token (an unterminated string
			// fails the file before lowering), and decode_string_literal owns
			// the escape diagnostics, so the literal re-scan would only
			// re-walk the same bytes to find the same end.
			if (q == '`' || q == '"') && text[len(text) - 1] == q {
				e.kind = .String_Literal
				if bytes, bytes_ok := decode_string_literal(&l.helper, l.src, Shared_Token{pos = n.begin, end = n.end}); bytes_ok {
					e.string_bytes = bytes
				}
				return
			}
		}
	}
	tok, ok := literal_token(l, int(n.begin))
	if !ok {
		e.kind = .Ident
		e.name = n.text
		return
	}
	#partial switch tok.kind {
	case .Int_Lit:
		if .Imaginary in tok.flags {
			e.kind = .Imaginary_Literal
			e.float_value = f64(tok.num.int.value)
			e.imag_component = int(tok.imag_component)
		} else {
			e.kind = .Int_Literal
			e.int_value = tok.num.int.value
			e.int_hi = tok.num.int.hi
			e.int_overflow = .Int_Overflow in tok.flags
			e.float_value = tok.float_mag
		}
	case .Float_Lit:
		lit_text := text_at(l, n)
		if lit_text != "" {
			e.float_mant_lo, e.float_mant_hi, e.float_exp10, e.float_exact = exact_decimal_parts(lit_text)
		}
		if .Imaginary in tok.flags {
			e.kind = .Imaginary_Literal
			e.float_value = tok.num.float.value
			e.imag_component = int(tok.imag_component)
		} else {
			e.kind = .Float_Literal
			e.float_value = tok.num.float.value
			e.float_bits = tok.num.float.bits
			e.float_ndigits = tok.float_ndigits
		}
	case .Char_Lit:
		e.kind = .Char_Literal
		e.int_value = tok.num.int.value
	case .String_Lit:
		e.kind = .String_Literal
		if bytes, bytes_ok := decode_string_literal(&l.helper, l.src, Shared_Token{pos = tok.pos, end = tok.end}); bytes_ok {
			// ast.destroy_expr frees string_bytes; do not register the same
			// buffer in owned_bytes or ast.destroy_file frees it twice.
			e.string_bytes = bytes
		}
	case .Kw_True:
		e.kind = .Bool_Literal
		e.bool_value = true
	case .Kw_False:
		e.kind = .Bool_Literal
		e.bool_value = false
	case .Kw_Nil:
		e.kind = .Nil_Literal
	case:
		e.kind = .Ident
		e.name = n.text
	}
}

lower_unary :: proc(l: ^Lower, n: ^Node) -> ^ast.Expr {
	operand := lower_expr(l, n.a)
	if operand == nil {
		return nil
	}
	#partial switch n.op {
	case .Token_Add:
		return operand
	case .Token_Sub, .Token_Not, .Token_Xor:
		e := new_expr_node(l)
		e.pos = int(n.begin)
		e.kind = .Unary
		#partial switch n.op {
		case .Token_Sub: e.unary_op = .Neg
		case .Token_Not: e.unary_op = .Not
		case .Token_Xor: e.unary_op = .Complement
		}
		e.left = operand
		return e
	case .Token_And:
		e := new_expr_node(l)
		e.pos = int(n.begin)
		e.kind = .Address_Of
		e.left = operand
		return e
	case .Token_Mul:
		e := new_expr_node(l)
		e.pos = int(n.begin)
		e.kind = .Deref
		e.left = operand
		return e
	case .Token_MulMul:
		// `**` is the expand_values operator: the operand (a struct or
		// array value) expands to its fields/elements in multi-value
		// contexts. Sema desugars it at those sites.
		e := new_expr_node(l)
		e.pos = int(n.begin)
		e.kind = .Expand
		e.left = operand
		return e
	}
	return operand
}

lower_binary :: proc(l: ^Lower, n: ^Node) -> ^ast.Expr {
	left := lower_expr(l, n.a)
	right := lower_expr(l, n.b)
	e := new_expr_node(l)
	e.pos = int(n.begin)
	if is_range_op(n.op) {
		if n.op == .Token_Ellipsis {
			// The official parser only allows '..<' and '..=' as range
			// operators (for-range lowering diagnoses the same thing).
			diag.add(l.diags, int(n.begin), "'..' for ranges are not allowed, did you mean '..<' or '..='?")
			l.failed = true
		}
		e.kind = .Range_Expr
		e.left = left
		e.right = right
		e.assert_ok = n.op == .Token_RangeFull
		return e
	}
	e.kind = .Binary
	e.left = left
	e.right = right
	if op, ok := binary_op_from_kind(n.op); ok {
		e.binary_op = op
	} else {
		e.binary_op = .Add
	}
	return e
}

binary_op_from_kind :: #force_inline proc(k: Kind) -> (ast.Binary_Op, bool) {
	#partial switch k {
	case .Token_Add:    return .Add, true
	case .Token_Sub:    return .Sub, true
	case .Token_Mul:    return .Mul, true
	case .Token_Quo:    return .Quo, true
	case .Token_Mod:    return .Rem, true
	case .Token_ModMod: return .Mod, true
	case .Token_And:    return .And, true
	case .Token_Or:     return .Or, true
	case .Token_Xor:    return .Xor, true
	case .Token_AndNot: return .AndNot, true
	case .Token_Shl:    return .Shl, true
	case .Token_Shr:    return .Shr, true
	case .Token_CmpEq:  return .Eq, true
	case .Token_NotEq:  return .Ne, true
	case .Token_Lt:     return .Lt, true
	case .Token_LtEq:   return .Le, true
	case .Token_Gt:     return .Gt, true
	case .Token_GtEq:   return .Ge, true
	case .Token_CmpAnd: return .LAnd, true
	case .Token_CmpOr:  return .LOr, true
	case .Token_in:     return .In, true
	case .Token_not_in: return .Not_In, true
	}
	return .Add, false
}

assign_op_from_kind :: #force_inline proc(k: Kind) -> (ast.Assign_Op, bool) {
	#partial switch k {
	case .Token_Eq:       return .Set, true
	case .Token_AddEq:    return .Add, true
	case .Token_SubEq:    return .Sub, true
	case .Token_MulEq:    return .Mul, true
	case .Token_QuoEq:    return .Quo, true
	case .Token_ModEq:    return .Rem, true
	case .Token_ModModEq: return .Mod, true
	case .Token_AndEq:    return .And, true
	case .Token_OrEq:     return .Or, true
	case .Token_XorEq:    return .Xor, true
	case .Token_AndNotEq: return .AndNot, true
	case .Token_ShlEq:    return .Shl, true
	case .Token_ShrEq:    return .Shr, true
	case .Token_CmpAndEq: return .LAnd, true
	case .Token_CmpOrEq:  return .LOr, true
	}
	return .Set, false
}

// lower_arrow_call lowers `recv->field(args)`. The production AST turns it
// into a call whose callee is the field selector and whose first argument is
// the receiver (cloned, since the receiver also appears in the selector).
lower_arrow_call :: proc(l: ^Lower, n: ^Node) -> ^ast.Expr {
	call_node := n.b
	if call_node == nil || call_node.kind != .Call_Expr {
		return lower_call(l, call_node, true)
	}
	selector := call_node.a
	if selector == nil || selector.kind != .Selector_Expr {
		return lower_call(l, call_node, true)
	}
	e := new_expr_node(l)
	e.pos = int(n.begin)
	e.kind = .Call
	e.arrow_call = true
	e.left = lower_expr(l, selector)
	args := root_slice(^ast.Expr, l, len(call_node.list) + 1)
	argc := 0
	args[argc] = clone_expr(l, lower_expr(l, selector.a))
	argc += 1
	for a in call_node.list {
		if a == nil {
			continue
		}
		if a.kind == .Field_Value {
			args[argc] = lower_expr(l, a.b)
		} else {
			args[argc] = lower_expr(l, a)
		}
		argc += 1
	}
	e.args = args[:argc]
	if cl := new_call_loc_node(l); cl != nil {
		line, col := lower_line_position(l, n.begin)
		cl.file = l.src.path
		cl.line = line
		cl.col = col
		cl.proc_name = l.cur_proc_name
		e.call_loc = cl
	}
	return e
}

// clone_expr deep-copies a lowered expression, like the production parser's
// clone_expr_deep.
clone_expr :: proc(l: ^Lower, e: ^ast.Expr) -> ^ast.Expr {
	if e == nil {
		return nil
	}
	out := new_expr_node(l)
	out^ = e^
	if e.args != nil {
		out.args = root_slice(^ast.Expr, l, len(e.args))
		for a, i in e.args {
			out.args[i] = clone_expr(l, a)
		}
	}
	if e.arg_names != nil {
		out.arg_names = root_slice(string, l, len(e.arg_names))
		copy(out.arg_names, e.arg_names)
	}
	if e.key_exprs != nil {
		out.key_exprs = arena_slice(^ast.Expr, l, len(e.key_exprs))
		for k, i in e.key_exprs {
			out.key_exprs[i] = clone_expr(l, k)
		}
	}
	out.left = clone_expr(l, e.left)
	out.right = clone_expr(l, e.right)
	out.low = clone_expr(l, e.low)
	out.high = clone_expr(l, e.high)
	return out
}

// lower_call lowers a call node. `arrow` marks `base->field(args)` calls,
// which the production AST records on the resulting Call expression.
lower_call :: proc(l: ^Lower, n: ^Node, arrow: bool) -> ^ast.Expr {
	if n == nil {
		return nil
	}
	if n.kind == .Selector_Call_Expr {
		return lower_call(l, n.b, true)
	}
	callee := n.a
	if callee != nil && callee.kind == .Basic_Directive {
		if special := lower_basic_directive_call(l, callee, n.list); special != nil {
			return special
		}
	}
	if callee != nil && callee.kind == .Paren_Expr && callee.a != nil && is_obvious_cast_type(l, callee.a) && len(n.list) == 1 {
		// `(^T)(x)` / `([N]T)(x)`: the production parser reads a parenthesized
		// obvious type followed by an expression as a cast.
		ce := new_expr_node(l)
		ce.pos = int(n.begin)
		ce.kind = .Cast
		ce.type_expr = lower_type(l, callee.a)
		ce.left = lower_expr(l, n.list[0])
		return ce
	}
	e := new_expr_node(l)
	e.pos = int(n.begin)
	e.kind = .Call
	loc_pos := n.begin
	if callee != nil && callee.kind == .Ident {
		// Direct identifier calls carry the callee in `name` (production
		// parse_primary); postfix calls keep it in `left`. The production
		// call location for these points at the callee identifier.
		e.name = callee.text
		e.pos = int(callee.begin)
		loc_pos = callee.begin
	} else {
		saved_asm_callee := l.asm_callee
		l.asm_callee = callee != nil && callee.kind == .Asm_Template
		e.left = lower_expr(l, callee)
		l.asm_callee = saved_asm_callee
	}
	e.arrow_call = arrow
	if cl := new_call_loc_node(l); cl != nil {
		line, col := lower_line_position(l, loc_pos)
		cl.file = l.src.path
		cl.line = line
		cl.col = col
		cl.proc_name = l.cur_proc_name
		e.call_loc = cl
	}

	is_intrinsic := false
	if callee != nil && callee.kind == .Ident {
		// Length-first dispatch: most identifier calls are not intrinsics,
		// and a string switch would still cost a string_eq call per
		// length-matching candidate; here at most two compares run.
		name := callee.text
		is_intrinsic_name := false
		switch len(name) {
		case 3: is_intrinsic_name = name == "new"
		case 4: is_intrinsic_name = name == "make"
		case 7: is_intrinsic_name = name == "size_of"
		case 8: is_intrinsic_name = name == "align_of" || name == "offset_of"
		case 9: is_intrinsic_name = name == "transmute" || name == "typeid_of"
		case 10: is_intrinsic_name = name == "make_slice"
		}
		if is_intrinsic_name {
			is_intrinsic = !l.helper.defined_names[name]
		}
	}
	// arg_names is only materialized once a named argument (or an
	// intrinsic type argument) appears; sema treats a missing entry as
	// "", so an all-unnamed call keeps it nil. Pre-scan for that trigger
	// so both slices can be allocated exact-size up front.
	want_names := false
	for a, ai in n.list {
		if a == nil {
			continue
		}
		if a.kind == .Field_Value || (is_intrinsic && ai == 0 && is_type_shaped(a)) {
			want_names = true
			break
		}
	}
	args := root_slice(^ast.Expr, l, len(n.list))
	names: []string
	if want_names {
		names = root_slice(string, l, len(n.list))
	}
	argc := 0
	for a, ai in n.list {
		if a == nil {
			continue
		}
		if a.kind == .Field_Value {
			args[argc] = lower_expr(l, a.b)
			if want_names && a.a != nil {
				names[argc] = a.a.text
			}
			argc += 1
			continue
		}
		// Intrinsics take their first argument as a type when it looks like
		// one (production parse_intrinsic_call_args).
		if is_intrinsic && ai == 0 && is_type_shaped(a) {
			te := lower_type(l, a)
			type_node := new_expr_node(l)
			type_node.kind = .Int_Literal
			type_node.pos = int(a.begin)
			type_node.type_expr = te
			args[argc] = type_node
			argc += 1
			continue
		}
		args[argc] = lower_expr(l, a)
		argc += 1
	}
	e.args = args[:argc]
	if want_names {
		e.arg_names = names[:argc]
	}
	return e
}

// assert_cond_source_text returns the source text of `#assert`'s first
// argument: from after the opening parenthesis to the first top-level comma
// or the closing parenthesis. The argument AST cannot reproduce it (a binary
// node starts at its operator).
@(private)
assert_cond_source_text :: proc(l: ^Lower, callee: ^Node) -> string {
	text := l.src.text
	i := int(callee.end)
	if i < 0 || i >= len(text) {
		return ""
	}
	for i < len(text) && text[i] != '(' {
		i += 1
	}
	if i >= len(text) {
		return ""
	}
	i += 1
	start := i
	depth := 0
	for i < len(text) {
		switch text[i] {
		case '(', '[', '{':
			depth += 1
		case ')', ']', '}':
			if text[i] == ')' && depth == 0 {
				return trim_space_text(text[start:i])
			}
			if depth > 0 {
				depth -= 1
			}
		case ',':
			if depth == 0 {
				return trim_space_text(text[start:i])
			}
		}
		i += 1
	}
	return trim_space_text(text[start:])
}

@(private)
trim_space_text :: proc(s: string) -> string {
	i, j := 0, len(s)
	for i < j && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') {
		i += 1
	}
	for j > i && (s[j - 1] == ' ' || s[j - 1] == '\t' || s[j - 1] == '\n' || s[j - 1] == '\r') {
		j -= 1
	}
	return s[i:j]
}

// lower_basic_directive_call handles intrinsic directives in call position.
lower_basic_directive_call :: proc(l: ^Lower, callee: ^Node, args: []^Node) -> ^ast.Expr {
	name := callee.text

	switch name {
	case "assert":
		// Kept as a synthetic call: sema evaluates it at compile time
		// (a dropped assertion would hide false ones).
		e := new_expr_node(l)
		e.pos = int(callee.begin)
		e.kind = .Call
		e.name = "#assert"
		e.args = root_slice(^ast.Expr, l, len(args))
		for a, i in args {
			e.args[i] = lower_expr(l, a)
		}
		// Source text of the condition for the diagnostic (the checker has no
		// source text of its own). Arena storage: never freed individually.
		if txt := assert_cond_source_text(l, callee); txt != "" {
			e.string_bytes = arena_bytes(l, len(txt))
			copy(e.string_bytes, txt)
		}
		return e
	case "panic":
		e := new_expr_node(l)
		e.pos = int(callee.begin)
		e.kind = .Panic
		if len(args) > 0 {
			e.left = lower_expr(l, args[0])
		}
		return e
	case "defined":
		e := new_expr_node(l)
		e.pos = int(callee.begin)
		e.kind = .Bool_Literal
		e.bool_value = false
		if len(args) > 0 && args[0] != nil {
			bare := ""
			if args[0].kind == .Ident {
				bare = args[0].text
			} else if args[0].kind == .Selector_Expr && args[0].b != nil {
				bare = args[0].b.text
			}
			e.bool_value = l.helper.defined_names[bare]
		}
		return e
	case "config":
		if len(args) > 1 {
			def := lower_expr(l, args[len(args) - 1])
			// `#config(NAME, default)`: a -define:NAME=VALUE on the command
			// line wins over the default. The define's text is interpreted
			// against the default's lowered shape, like the official
			// checker's check_config_define_value.
			if len(args) == 2 && args[0] != nil && args[0].kind == .Ident {
				if text, found := define_lookup(args[0].text); found {
					if v := define_value_expr(l, def, text, int(callee.begin)); v != nil {
						return v
					}
				}
			}
			return def
		}
		return nil
	case "load":
		return lower_load_directive(l, args)
	case "load_directory":
		return lower_load_directive(l, args, true)
	case "exists":
		return lower_load_directive(l, args, false, true)
	case "run":
		if len(args) == 1 {
			inner := lower_expr(l, args[0])
			if inner != nil {
				inner.is_run = true
			}
			return inner
		}
		return nil
	case "hash":
		e := new_expr_node(l)
		e.pos = int(callee.begin)
		e.kind = .Hash_Directive
		if len(args) > 0 {
			e.left = lower_expr(l, args[0])
		}
		if len(args) > 1 && args[1] != nil && args[1].kind == .Basic_Lit {
			if bytes, ok := decode_raw_string(l, args[1].text); ok {
				e.name = string(bytes)
				append(&l.owned_bytes, bytes)
			}
		}
		return e
	case "type":
		e := new_expr_node(l)
		e.pos = int(callee.begin)
		e.kind = .Int_Literal
		if len(args) > 0 {
			e.type_expr = lower_type(l, args[0])
		}
		return e
	case "file", "line", "column", "procedure", "caller_location", "location", "caller_expression", "branch_location":
		return lower_basic_directive(l, callee, args)
	}
	return nil
}

// has_collection_prefix reports a `name:rest` library-collection path.
has_collection_prefix :: proc(path: string) -> bool {
	for i in 0 ..< len(path) {
		if path[i] == '/' {
			return false
		}
		if path[i] == ':' {
			return i > 0
		}
	}
	return false
}

// source_dir_abs returns the absolute directory of the source file being
// lowered (l.src.path may be relative to the process working directory).
source_dir_abs :: proc(l: ^Lower) -> (dir: string, ok: bool) {
	last_slash := -1
	for i in 0 ..< len(l.src.path) {
		if l.src.path[i] == '/' {
			last_slash = i
		}
	}
	spelled := "."
	if last_slash > 0 {
		spelled = l.src.path[:last_slash]
	}
	if os.is_absolute_path(spelled) {
		return spelled, true
	}
	cwd, err := os.get_working_directory(context.allocator)
	if err != nil {
		return "", false
	}
	defer delete(cwd)
	joined, jerr := os.join_path({cwd, spelled}, context.allocator)
	if jerr != nil {
		return "", false
	}
	cleaned, cerr := os.clean_path(joined, context.allocator)
	delete(joined)
	if cerr != nil {
		return "", false
	}
	return cleaned, true
}

lower_load_directive :: proc(l: ^Lower, args: []^Node, directory: bool = false, exists: bool = false) -> ^ast.Expr {
	e := new_expr_node(l)
	e.pos = 0
	if len(args) > 0 {
		e.pos = int(args[0].begin)
	}
	e.kind = .Load
	e.load_dir = directory
	e.load_exists = exists
	// Absolute directory of this source file: relative paths resolve
	// against it, at parse time (literals) and check time (constants).
	src_dir, src_dir_ok := source_dir_abs(l)
	if src_dir_ok {
		dir_bytes := make([]u8, len(src_dir))
		copy(dir_bytes, src_dir)
		append(&l.owned_bytes, dir_bytes)
		e.load_base = string(dir_bytes)
	}
	if len(args) == 0 {
		return e
	}
	path := lower_expr(l, args[0])
	if path != nil && path.kind == .String_Literal && len(path.string_bytes) > 0 {
		path_str := string(path.string_bytes)
		if path_str == l.src.path {
			// `#load(#file)`: the file itself, made absolute like the
			// other literal paths.
			if src_dir_ok {
				base := os.base(path_str)
				joined, jerr := os.join_path({src_dir, base}, context.allocator)
				if jerr == nil {
					cleaned, cerr := os.clean_path(joined, context.allocator)
					delete(joined)
					if cerr == nil {
						path.string_bytes = transmute([]u8)cleaned
					}
				}
			}
		} else if path_str[0] != '/' && !has_collection_prefix(path_str) && src_dir_ok {
			joined := make([dynamic]u8, 0, len(src_dir) + 1 + len(path_str))
			for i in 0 ..< len(src_dir) {
				append(&joined, src_dir[i])
			}
			append(&joined, '/')
			for i in 0 ..< len(path_str) {
				append(&joined, path_str[i])
			}
			bytes := joined[:]
			path.string_bytes = bytes
			// Owned by the expression (destroy_expr), not the file.
		}
	}
	e.args = root_slice(^ast.Expr, l, 1)
	e.args[0] = path
	if len(args) > 1 {
		e.type_expr = lower_type(l, args[1])
	}
	return e
}

// has_keyword_at checks whether the source at `pos` starts with `keyword`.
has_keyword_at :: #force_inline proc(l: ^Lower, pos: int, keyword: string) -> bool {
	if pos < 0 || pos + len(keyword) > len(l.src.text) {
		return false
	}
	return l.src.text[pos:pos + len(keyword)] == keyword
}

// is_type_only_node lists node kinds that can only be types (never ordinary
// expression operands) for the `where`-clause marker conversion.
is_type_only_node :: #force_inline proc(n: ^Node) -> bool {
	if n == nil {
		return false
	}
	#partial switch n.kind {
	case .Pointer_Type, .Multi_Pointer_Type, .Array_Type, .Dynamic_Array_Type,
	     .Fixed_Capacity_Dynamic_Array_Type, .Map_Type, .Matrix_Type,
	     .Struct_Type, .Union_Type, .Enum_Type, .Bit_Set_Type, .Bit_Field_Type,
	     .Proc_Type, .Typeid_Type, .Helper_Type, .Poly_Type:
		return true
	}
	return false
}

// is_obvious_cast_type mirrors the production parser's cast disambiguation for
// `(Type)(expr)`.
is_obvious_cast_type :: #force_inline proc(l: ^Lower, n: ^Node) -> bool {
	if n == nil {
		return false
	}
	if n.kind == .Ident {
		name := n.text
		switch name {
		case "int", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "uint", "uintptr", "byte", "rune", "bool", "string", "cstring", "f32", "f64", "complex64", "complex128", "typeid", "any", "rawptr", "context", "Context", "Source_Code_Location", "never", "map", "bit_set":
			return true
		}
		if len(name) > 0 && name[0] >= 'A' && name[0] <= 'Z' {
			if l.helper.type_names != nil && l.helper.type_names[name] {
				return true
			}
			if l.helper.value_names == nil || !l.helper.value_names[name] {
				return true
			}
		}
		return false
	}
	return is_type_shaped(n)
}

// is_type_shaped reports whether a parser2 node can be read as a type
// expression, matching the production parser's first-argument probe for
// intrinsics.
is_type_shaped :: proc(n: ^Node) -> bool {
	if n == nil {
		return false
	}
	#partial switch n.kind {
	case .Ident, .Poly_Type, .Implicit_Selector_Expr, .Pointer_Type, .Multi_Pointer_Type,
	     .Array_Type, .Dynamic_Array_Type, .Fixed_Capacity_Dynamic_Array_Type,
	     .Map_Type, .Matrix_Type, .Struct_Type, .Union_Type, .Enum_Type,
	     .Bit_Set_Type, .Bit_Field_Type, .Proc_Type, .Typeid_Type, .Helper_Type:
		return true
	case .Selector_Expr:
		// `pkg.Type` is a type; `a.b.c` is not, because the production type
		// probe stops after the first dot and then backtracks to an expression.
		return n.a != nil && n.a.kind == .Ident && n.b != nil && n.b.kind == .Ident
	case .Call_Expr:
		// The production intrinsic probe parses `Name(args)` as a type
		// whenever it starts with an identifier; argument shapes only decide
		// between type arguments and expression arguments inside it. A
		// zero-argument call is the exception: `g()` is an expression, not a
		// type or generic instantiation (`size_of(g)` vs `size_of(g())`).
		if n.a != nil && n.a.kind == .Ident && n.a.text == "type_of" {
			return true
		}
		if len(n.list) == 0 {
			return false
		}
		return n.a != nil && (n.a.kind == .Ident || n.a.kind == .Selector_Expr)
	case .Paren_Expr:
		return is_type_shaped(n.a)
	}
	return false
}

// lower_basic_directive handles standalone `#name` expressions.
lower_basic_directive :: proc(l: ^Lower, n: ^Node, args: []^Node) -> ^ast.Expr {
	e := new_expr_node(l)
	e.pos = int(n.begin)
	switch n.text {
	case "file":
		e.kind = .String_Literal
		e.string_bytes = root_bytes(l, l.src.path)
	case "directory":
		e.kind = .String_Literal
		last_slash := -1
		for i in 0 ..< len(l.src.path) {
			if l.src.path[i] == '/' {
				last_slash = i
			}
		}
		dir_str := "."
		if last_slash > 0 {
			dir_str = l.src.path[:last_slash]
		}
		e.string_bytes = root_bytes(l, dir_str)
	case "procedure":
		e.kind = .String_Literal
		e.string_bytes = root_bytes(l, l.cur_proc_name)
	case "line", "column":
		e.kind = .Int_Literal
		line, col := lower_line_position(l, n.begin)
		e.int_value = u64(line if n.text == "line" else col)
	case "caller_location", "location", "branch_location":
		e.kind = .Caller_Location
		line, col := lower_line_position(l, n.begin)
		cl := new_call_loc_node(l)
		cl.file = l.src.path
		cl.line = line
		cl.col = col
		arg_name := ""
		if len(args) > 0 && args[0] != nil {
			arg_name = dotted_name(l, args[0])
		}
		cl.proc_name = arg_name if arg_name != "" else l.cur_proc_name
		e.name = cl.proc_name
		e.pkg = arg_name
		if arg_name != "" {
			// Only a named target needs the fixup walk at the end of the file
			// (fixup_location_expr matches it against the procedure list).
			l.helper.has_caller_loc_arg = true
		}
		if n.text == "branch_location" {
			// The branch that runs the defer is only known at emission; keep
			// the file's line table so the emitter can resolve its line.
			cl.is_branch = true
			cl.line_starts = source.file_line_starts(l.src)
		}
		e.call_loc = cl
	case "caller_expression":
		e.kind = .String_Literal
		text := ""
		if len(args) > 0 && args[0] != nil {
			start := args[0].begin
			end := args[0].end
			if end > start && end <= u32(len(l.src.text)) {
				text = l.src.text[int(start):int(end)]
			} else if start < u32(len(l.src.text)) {
				text = l.src.text[int(start):int(start)]
			}
		}
		e.string_bytes = root_bytes(l, text)
	case:
		e.kind = .Ident
		e.name = arena_str2(l, "#", n.text)
	}
	return e
}

// lower_compound_lit converts parser2 Compound_Lit nodes into the production
// AST's literal forms (Array_Literal / Struct_Literal / Set_Literal).
lower_compound_lit :: proc(l: ^Lower, n: ^Node) -> ^ast.Expr {
	e := new_expr_node(l)
	e.pos = int(n.begin)
	// The reference positions a compound literal at its type expression, not
	// at the opening brace.
	if tn := unparen(n.a); tn != nil {
		e.pos = int(tn.begin)
	}
	if n.d != nil && n.d.kind == .Basic_Directive && n.d.text == "partial" {
		e.literal_partial = true
	}
	force_array := l.force_array_lit
	l.force_array_lit = false

	type_node := unparen(n.a)
	if type_node == nil {
		// `{.A = x, ...}` is array-literal style (production's special path).
		if len(n.list) > 0 && n.list[0] != nil && n.list[0].kind == .Field_Value && n.list[0].a != nil && n.list[0].a.kind == .Implicit_Selector_Expr {
			e.kind = .Array_Literal
			args := root_slice(^ast.Expr, l, len(n.list))
			keys := arena_slice(^ast.Expr, l, len(n.list))
			argc := 0
			for elem in n.list {
				if elem == nil {
					continue
				}
				if elem.kind == .Field_Value {
					args[argc] = lower_expr(l, elem.b)
					keys[argc] = lower_expr(l, elem.a)
				} else {
					args[argc] = lower_expr(l, elem)
					keys[argc] = nil
				}
				argc += 1
			}
			e.args = args[:argc]
			e.key_exprs = keys[:argc]
			return e
		}
		// Untyped { ... }: struct literal when keyed by name, otherwise a set
		// literal (production parse_primary).
		has_name := false
		has_key := false
		for elem in n.list {
			if elem == nil || elem.kind != .Field_Value {
				continue
			}
			if elem.a != nil && (elem.a.kind == .Ident || elem.a.kind == .Implicit) {
				has_name = true
			} else {
				has_key = true
			}
		}
		args := root_slice(^ast.Expr, l, len(n.list))
		names: []string
		keys: []^ast.Expr
		if has_name {
			names = root_slice(string, l, len(n.list))
		}
		if has_key {
			keys = arena_slice(^ast.Expr, l, len(n.list))
		}
		argc := 0
		for elem in n.list {
			if elem == nil {
				continue
			}
			if elem.kind == .Field_Value {
				if elem.a != nil && (elem.a.kind == .Ident || elem.a.kind == .Implicit) {
					args[argc] = lower_expr(l, elem.b)
					if has_name { names[argc] = elem.a.text }
					if has_key { keys[argc] = nil }
				} else {
					args[argc] = lower_expr(l, elem.b)
					if has_name { names[argc] = "" }
					if has_key { keys[argc] = lower_expr(l, elem.a) }
				}
			} else {
				args[argc] = lower_expr(l, elem)
				if has_name { names[argc] = "" }
				if has_key { keys[argc] = nil }
			}
			argc += 1
		}
		if bad := struct_literal_mix_error(n.list); bad != nil {
			diag.add(l.diags, int(bad.begin), "cannot mix keyed and positional fields in struct literal")
			l.failed = true
		}
		if has_name || has_key {
			e.kind = .Struct_Literal
			e.args = args[:argc]
			if has_name { e.arg_names = names[:argc] }
			if has_key { e.key_exprs = keys[:argc] }
		} else {
			e.kind = .Set_Literal
			e.args = args[:argc]
		}
		return e
	}

	type_kind := type_node.kind
	is_array_like := false
	is_struct_like := false
	#partial switch type_kind {
	case .Array_Type, .Dynamic_Array_Type, .Fixed_Capacity_Dynamic_Array_Type, .Matrix_Type, .Bit_Set_Type:
		is_array_like = true
	case .Map_Type:
		is_struct_like = true
	case .Struct_Type, .Union_Type, .Enum_Type:
		is_struct_like = true
	case .Ident, .Selector_Expr, .Poly_Type, .Call_Expr, .Index_Expr:
		is_struct_like = true
	case:
		is_array_like = true
	}

	// `{.A = x, .B = y}` on a named type is an array-style literal with keys.
	if is_struct_like {
		all_implicit_keys := len(n.list) > 0
		for elem in n.list {
			if elem == nil || elem.kind != .Field_Value || elem.a == nil || elem.a.kind != .Implicit_Selector_Expr {
				all_implicit_keys = false
				break
			}
		}
		if all_implicit_keys {
			is_array_like = true
			is_struct_like = false
		}
	}

	if force_array && !is_array_like && type_kind != .Struct_Type && type_kind != .Union_Type && type_kind != .Enum_Type && type_kind != .Map_Type {
		// parse_const speculatively parses a type before `{...}` and builds an
		// Array_Literal with that type, even for named types.
		is_array_like = true
	}

	if is_array_like {
		e.kind = .Array_Literal
		e.type_expr = lower_type(l, type_node)
		args, keys, has_keys := lower_array_literal_elems(l, n.list, parser2_keep_keys(type_node))
		e.args = args
		e.key_exprs = keys
		if has_keys && !force_array {
			e.arg_names = root_slice(string, l, 1)
			e.arg_names[0] = "keyed"
		}
		return e
	}

	// Struct literal.
	e.kind = .Struct_Literal
	if type_kind == .Ident {
		e.name = type_node.text
	} else if type_kind == .Selector_Expr {
		if type_node.a != nil {
			e.pkg = type_node.a.text
		}
		if type_node.b != nil {
			e.name = type_node.b.text
		}
	} else {
		e.type_expr = lower_type(l, type_node)
	}
	// Only allocate the name/key arrays the element list actually uses: a
	// struct literal with named fields would otherwise allocate all three and
	// drop two (a no-op free in the compiler arena).
	has_name := false
	has_key := false
	for elem in n.list {
		if elem == nil || elem.kind != .Field_Value {
			continue
		}
		if elem.a != nil && (elem.a.kind == .Ident || elem.a.kind == .Implicit) {
			has_name = true
		} else {
			has_key = true
		}
	}
	args := root_slice(^ast.Expr, l, len(n.list))
	names: []string
	keys: []^ast.Expr
	if has_name {
		names = root_slice(string, l, len(n.list))
	}
	if has_key {
		keys = arena_slice(^ast.Expr, l, len(n.list))
	}
	argc := 0
	for elem in n.list {
		if elem == nil {
			continue
		}
		if elem.kind == .Field_Value {
			if elem.a != nil && (elem.a.kind == .Ident || elem.a.kind == .Implicit) {
				args[argc] = lower_expr(l, elem.b)
				if has_name { names[argc] = elem.a.text }
				if has_key { keys[argc] = nil }
			} else {
				args[argc] = lower_expr(l, elem.b)
				if has_name { names[argc] = "" }
				if has_key { keys[argc] = lower_expr(l, elem.a) }
			}
		} else {
			args[argc] = lower_expr(l, elem)
			if has_name { names[argc] = "" }
			if has_key { keys[argc] = nil }
		}
		argc += 1
	}
	if bad := struct_literal_mix_error(n.list); bad != nil {
		diag.add(l.diags, int(bad.begin), "cannot mix keyed and positional fields in struct literal")
		l.failed = true
	}
	e.args = args[:argc]
	if has_name { e.arg_names = names[:argc] }
	if has_key { e.key_exprs = keys[:argc] }
	return e
}

// struct_literal_mix_error mirrors the production parser's field-order
// rules (parse_struct_literal_fields): named fields may follow positional
// ones (`T{1, b = 2}`), expression keys may not, and positional elements
// may never follow a keyed field. Returns the offending element, if any.
struct_literal_mix_error :: proc(elems: []^Node) -> ^Node {
	seen_positional := false
	seen_keyed := false
	for elem in elems {
		if elem == nil {
			continue
		}
		if elem.kind == .Field_Value {
			if elem.a != nil && (elem.a.kind == .Ident || elem.a.kind == .Implicit) {
				seen_keyed = true
			} else {
				if seen_positional {
					return elem
				}
				seen_keyed = true
			}
		} else {
			if seen_keyed {
				return elem
			}
			seen_positional = true
		}
	}
	return nil
}

// Mirrors the production parser's array_lit_keep_keys: fixed arrays keep
// designators symbolic for the checker's key diagnostics; slice, dynamic,
// matrix and #soa literals are placed by the positional path.
@(private)
parser2_keep_keys :: proc(n: ^Node) -> bool {
	if n == nil {
		return true
	}
	#partial switch n.kind {
	case .Dynamic_Array_Type, .Fixed_Capacity_Dynamic_Array_Type, .Matrix_Type:
		return false
	case .Array_Type:
		if n.a == nil {
			return false // []T slice
		}
		if n.d != nil && n.d.kind == .Basic_Directive && n.d.text == "soa" {
			return false
		}
		return true
	case .Ident:
		// The named type is only resolved later.
		return false
	}
	return true
}

// lower_array_literal_elems lowers array literal elements, compacting constant
// index keys when keep_keys is false and keeping ranges keyed exactly like
// parse_array_literal_args.
lower_array_literal_elems :: proc(l: ^Lower, elems: []^Node, keep_keys := true) -> ([]^ast.Expr, []^ast.Expr, bool) {
	args := make([dynamic]^ast.Expr, 0, len(elems))
	// keys is index-aligned with args and only survives when a keyed element
	// needs it (has_symbolic); allocate it on the first keyed element so an
	// ordinary unkeyed literal pays nothing for it.
	keys: [dynamic]^ast.Expr
	keys_active := false
	has_symbolic := false
	has_keys := false
	for elem in elems {
		if elem == nil {
			continue
		}
		if elem.kind != .Field_Value {
			append(&args, lower_expr(l, elem))
			if keys_active {
				append(&keys, nil)
			}
			continue
		}
		if !keys_active {
			keys_active = true
			resize(&keys, len(args))
		}
		has_keys = true
		key_node := elem.a
		is_range := key_node != nil && key_node.kind == .Binary_Expr && is_range_op(key_node.op)
		if is_range {
			// Ranges stay keyed so the checker diagnoses overlaps against
			// other designators exactly like the reference.
			has_symbolic = true
			lo_expr := lower_expr(l, key_node.a)
			hi_expr := lower_expr(l, key_node.b)
			key := new_expr_node(l)
			key.kind = .Range_Expr
			key.pos = int(key_node.begin)
			key.left = lo_expr
			key.right = hi_expr
			key.assert_ok = key_node.op == .Token_RangeFull
			append(&args, lower_expr(l, elem.b))
			append(&keys, key)
			continue
		}
		lo_expr := lower_expr(l, key_node)
		lo, lo_ok := 0, false
		if !expr_refs_poly_scope(&l.helper, lo_expr) {
			lo, lo_ok = parser_const_int(l, lo_expr)
		}
		if !keep_keys && lo_ok && lo >= 0 && !has_symbolic {
			slot := lo
			occupied := slot < len(args) && args[slot] != nil
			if !occupied {
				for len(args) < slot {
					append(&args, nil)
					append(&keys, nil)
				}
				vv := lower_expr(l, elem.b)
				if len(args) == slot {
					append(&args, vv)
					append(&keys, nil)
				} else {
					args[slot] = vv
				}
				continue
			}
		}
		if elem.a != nil {
			has_symbolic = true
		}
		append(&args, lower_expr(l, elem.b))
		append(&keys, lo_expr)
	}
	if !has_symbolic {
		delete(keys)
		return args[:], nil, has_keys
	}
	return args[:], keys[:], has_keys
}

// lower_asm_literal_expr hoists an anonymous asm template into the nested
// procedure list and yields an identifier, mirroring lower_proc_literal_expr.
lower_asm_literal_expr :: proc(l: ^Lower, n: ^Node) -> ^ast.Expr {
	l.helper.nested_counter += 1
	path_hash := u64(5381)
	for i in 0 ..< len(l.src.path) {
		path_hash = path_hash * 33 + u64(l.src.path[i])
	}
	mangled := arena_literal_name(l, path_hash, u64(l.helper.nested_counter))
	pd := lower_asm_decl(l, n, n, false)
	pd.name = mangled
	pd.name_pos = int(n.begin)
	pd.pos = int(n.begin)
	pd.parent_proc_name = l.cur_proc_name
	append(&l.helper.nested_procs, pd)

	e := new_expr_node(l)
	e.kind = .Ident
	e.name = mangled
	e.pos = int(n.begin)
	return e
}

// lower_proc_literal_expr hoists a procedure literal into the nested procedure
// list and yields an identifier, mirroring parse_primary.
lower_proc_literal_expr :: proc(l: ^Lower, n: ^Node) -> ^ast.Expr {
	l.helper.nested_counter += 1
	path_hash := u64(5381)
	for i in 0 ..< len(l.src.path) {
		path_hash = path_hash * 33 + u64(l.src.path[i])
	}
	mangled := arena_literal_name(l, path_hash, u64(l.helper.nested_counter))
	pd := lower_proc_lit(l, n, mangled, int(n.begin), false, "", true)
	pd.parent_proc_name = l.cur_proc_name
	append(&l.helper.nested_procs, pd)

	e := new_expr_node(l)
	e.kind = .Ident
	e.name = mangled
	e.pos = int(n.begin)
	return e
}
