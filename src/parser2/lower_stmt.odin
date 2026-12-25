// EXPERIMENTAL: statement lowering for the parser2 frontend.
//
// Mirrors the production parser's statement construction, including its
// desugaring of range loops (`for i in a..<b`) into an end-bound temporary plus
// a regular for loop, and `if`/`switch` init statements into a wrapping block.
package parser2

import "../ast"
import "../diag"

lower_stmt :: proc(l: ^Lower, n: ^Node) -> ^ast.Stmt {
	s := lower_stmt_raw(l, n)
	if s == nil || n == nil {
		return s
	}
	// #no_bounds_check is a statement state flag: it must land on the statement
	// that is actually returned. Some statement kinds (e.g. a `:=` value
	// declaration) are lowered into a freshly allocated statement, so applying
	// the flag only inside lower_stmt_raw would silently drop it.
	if n.state_flags & STATE_FLAG_NO_BOUNDS_CHECK != 0 {
		s.no_bounds_check = true
	}
	// Labels are attached to the following loop/switch/block by parser2, the
	// same way the production parser stores them on the statement. The range
	// desugar below moves the label onto its loop itself, so its wrapping
	// block stays unlabeled; a user-written labeled block stays on the block
	// (it is a `break` target only, never a loop target for `continue`).
	if n.label != nil && n.label.kind == .Label_Decl && n.label.a != nil {
		if !(n.kind == .Range_Stmt && s.kind == .Block) {
			s.label = n.label.a.text
			s.label_pos = int(n.label.a.begin)
		}
	}
	return s
}

lower_stmt_raw :: proc(l: ^Lower, n: ^Node) -> ^ast.Stmt {
	if n == nil {
		return nil
	}
	s := new_stmt_node(l)
	s.pos = int(n.begin)

	#partial switch n.kind {
	case .Empty_Stmt, .Label_Decl, .Bad_Stmt, .Bad_Decl, .Case_Clause:
		return nil

	case .Expr_Stmt:
		inner := n.a
		if inner != nil {
			// The production parser only allows statements that start with a
			// statement token; a bare literal is rejected immediately.
			if tok, ok := literal_token(l, leftmost_pos(inner)); ok {
				#partial switch tok.kind {
				case .Int_Lit, .Float_Lit, .Char_Lit, .String_Lit, .Kw_True, .Kw_False, .Kw_Nil:
					diag.add(l.diags, int(n.begin), "expected a statement")
					l.failed = true
					return nil
				}
			}
		}
		if inner != nil && inner.kind == .Call_Expr && inner.a != nil && inner.a.kind == .Basic_Directive {
			switch inner.a.text {
			case "panic":
				s.kind = .Expr
				s.expr = lower_expr(l, inner)
				return s
			}
		}
		s.kind = .Expr
		s.expr = lower_expr(l, inner)
		return s

	case .Assign_Stmt:
		op, op_ok := assign_op_from_kind(n.op)
		if !op_ok {
			op = .Set
		}
		s.kind = .Assign
		s.assign_op = op
		if n.op == .Token_Eq {
			if len(n.list) == 1 {
				s.lhs = lower_expr(l, n.list[0])
				if len(n.list2) == 1 {
					s.expr = lower_expr(l, n.list2[0])
				} else if len(n.list2) > 1 {
					exprs := arena_slice(^ast.Expr, l, len(n.list2))
					for v, i in n.list2 {
						exprs[i] = lower_expr(l, v)
					}
					s.exprs = exprs
				}
			} else {
				lhs := arena_slice(^ast.Expr, l, len(n.list))
				for v, i in n.list {
					lhs[i] = lower_expr(l, v)
				}
				s.lhs_list = lhs
				exprs := arena_slice(^ast.Expr, l, len(n.list2))
				for v, i in n.list2 {
					exprs[i] = lower_expr(l, v)
				}
				s.exprs = exprs
			}
			return s
		}
		if len(n.list) > 0 {
			s.lhs = lower_expr(l, n.list[0])
		}
		if len(n.list2) > 0 {
			s.expr = lower_expr(l, n.list2[0])
		}
		return s

	case .Value_Decl:
		return lower_nested_value_decl(l, n)

	case .Foreign_Block_Decl:
		return lower_nested_foreign_block(l, n)

	case .Return_Stmt:
		s.kind = .Return
		if len(n.list) == 1 {
			s.expr = lower_expr(l, n.list[0])
		} else if len(n.list) > 1 {
			exprs := arena_slice(^ast.Expr, l, len(n.list))
			for v, i in n.list {
				exprs[i] = lower_expr(l, v)
			}
			s.exprs = exprs
		}
		return s

	case .If_Stmt:
		inner := new_stmt_node(l)
		inner.kind = .If
		inner.pos = int(n.begin)
		inner.cond = lower_expr(l, n.b)
		inner.body = lower_block_stmts(l, n.c)
		if n.d != nil {
			if n.d.kind == .If_Stmt || n.d.kind == .When_Stmt {
				else_body := arena_slice(^ast.Stmt, l, 1)
				else_body[0] = lower_stmt(l, n.d)
				inner.else_body = else_body
			} else {
				inner.else_body = lower_block_stmts(l, n.d)
			}
		}
		if n.a != nil {
			init := lower_stmt(l, n.a)
			return wrap_init_block(l, init, inner, int(n.begin))
		}
		return inner

	case .When_Stmt:
		s.kind = .When
		s.cond = lower_expr(l, n.a)
		saved_cond := l.when_cond
		saved_neg := l.when_neg
		// The flattened representation keeps one condition per nested
		// declaration, so the branch condition is the enclosing condition
		// conjoined with this one (never a replacement).
		l.when_cond = when_combine(l, saved_cond, s.cond, false)
		l.when_neg = false
		s.body = lower_block_stmts(l, n.b)
		l.when_cond = saved_cond
		l.when_neg = saved_neg
		if n.c != nil {
			// Everything after this branch is reached only when it is false.
			l.when_cond = when_combine(l, saved_cond, s.cond, true)
			l.when_neg = false
			if n.c.kind == .When_Stmt {
				else_body := arena_slice(^ast.Stmt, l, 1)
				else_body[0] = lower_stmt(l, n.c)
				s.else_body = else_body
			} else {
				s.else_body = lower_block_stmts(l, n.c)
			}
			l.when_cond = saved_cond
			l.when_neg = saved_neg
		}
		return s

	case .For_Stmt:
		s.kind = .For
		if n.a != nil {
			s.init = lower_stmt(l, n.a)
		}
		if n.b != nil {
			s.cond = lower_expr(l, n.b)
		}
		if n.c != nil {
			s.post = lower_stmt(l, n.c)
		}
		s.body = lower_block_stmts(l, n.d)
		if n.list2 != nil {
			// `#unroll(...)` before a non-range for: sema allows only a count
			// of 1 there.
			s.unroll = true
			s.unroll_args = lower_unroll_args(l, n.list2, int(n.begin))
		}
		return s

	case .Range_Stmt:
		return lower_range_stmt(l, n)

	case .Switch_Stmt:
		s.kind = .Switch
		s.is_partial = n.is_partial
		s.expr = lower_expr(l, n.b)
		s.cases = lower_switch_cases(l, n.c, false)
		if n.a != nil {
			init := lower_stmt(l, n.a)
			return wrap_init_block(l, init, s, int(n.begin))
		}
		return s

	case .Type_Switch_Stmt:
		s.kind = .Switch
		s.is_partial = n.is_partial
		if n.a != nil && n.a.kind == .Assign_Stmt {
			if len(n.a.list) > 0 && n.a.list[0] != nil {
				name_node := n.a.list[0]
				if name_node.kind == .Unary_Expr && name_node.op == .Token_And {
					s.iter_ref = true
					if name_node.a != nil {
						name_node = name_node.a
					}
				}
				if name_node.kind == .Ident {
					s.switch_var = name_node.text
					s.switch_var_pos = int(name_node.begin)
				}
			}
			if len(n.a.list2) > 0 {
				s.expr = lower_expr(l, n.a.list2[0])
			}
		}
		s.cases = lower_switch_cases(l, n.c, true)
		return s

	case .Block_Stmt:
		s.kind = .Block
		s.body = lower_block_stmts(l, n)
		return s

	case .Defer_Stmt:
		s.kind = .Defer
		if n.a == nil {
			return s
		}
		if n.a.kind == .Block_Stmt {
			s.body = lower_block_stmts(l, n.a)
		} else {
			inner := lower_stmt(l, n.a)
			if inner != nil {
				body := arena_slice(^ast.Stmt, l, 1)
				body[0] = inner
				s.body = body
			}
		}
		return s

	case .Branch_Stmt:
		#partial switch n.op {
		case .Token_break:
			s.kind = .Break
		case .Token_continue:
			s.kind = .Continue
		case .Token_fallthrough:
			s.kind = .Fallthrough
		case:
			s.kind = .Break
		}
		if n.a != nil && n.a.kind == .Ident {
			s.name = n.a.text
		}
		return s

	case .Using_Stmt:
		s.kind = .Using
		s.using_ok = l.using_ok
		if len(n.list) > 0 {
			s.expr = lower_expr(l, n.list[0])
			if len(n.list) > 1 {
				exprs := arena_slice(^ast.Expr, l, len(n.list))
				exprs[0] = s.expr
				for operand, oi in n.list[1:] {
					exprs[oi + 1] = lower_expr(l, operand)
				}
				s.exprs = exprs
			}
		}
		return s
	}
	return nil
}

// leftmost_pos returns the position of the first token of an expression: for
// binary expressions parser2 records the operator position, so descend the
// left spine.
leftmost_pos :: #force_inline proc(n: ^Node) -> int {
	x := n
	for x != nil {
		#partial switch x.kind {
		case .Binary_Expr:
			x = x.a
			continue
		case .Paren_Expr:
			x = x.a
			continue
		}
		break
	}
	if x == nil {
		return 0
	}
	return int(x.begin)
}

wrap_init_block :: proc(l: ^Lower, init: ^ast.Stmt, inner: ^ast.Stmt, pos: int) -> ^ast.Stmt {
	if init == nil {
		return inner
	}
	block := new_stmt_node(l)
	block.kind = .Block
	block.pos = pos
	body := arena_slice(^ast.Stmt, l, 2)
	body[0] = init
	body[1] = inner
	block.body = body
	return block
}

// lower_switch_cases converts a switch body block to ast.Switch_Case entries.
lower_switch_cases :: proc(l: ^Lower, body: ^Node, is_type_switch: bool) -> []ast.Switch_Case {
	if body == nil || body.kind != .Block_Stmt {
		return nil
	}
	n_cases := 0
	for cc in body.list {
		if cc != nil && cc.kind == .Case_Clause {
			n_cases += 1
		}
	}
	cases := arena_slice(ast.Switch_Case, l, n_cases)
	ci := 0
	for cc in body.list {
		if cc == nil || cc.kind != .Case_Clause {
			continue
		}
		sc := ast.Switch_Case{pos = int(cc.begin), is_default = len(cc.list) == 0}
		values := arena_slice(^ast.Expr, l, len(cc.list))
		vi := 0
		for v in cc.list {
			if v == nil {
				continue
			}
			if is_type_switch {
				if v.kind == .Ident && v.text == "nil" {
					values[vi] = lower_expr(l, v)
					vi += 1
					continue
				}
				if v.kind == .Basic_Lit {
					if tok, ok := literal_token(l, int(v.begin)); ok && tok.kind == .Kw_Nil {
						values[vi] = lower_expr(l, v)
						vi += 1
						continue
					}
				}
				e := new_expr_node(l)
				e.kind = .Int_Literal
				e.pos = int(v.begin)
				e.type_expr = lower_type(l, v)
				values[vi] = e
				vi += 1
			} else {
				values[vi] = lower_expr(l, v)
				vi += 1
			}
		}
		sc.values = values[:vi]
		sc.body = lower_stmt_list(l, cc.list2)
		cases[ci] = sc
		ci += 1
	}
	return cases
}

// lower_unroll_args converts the arguments of `#unroll(...)` to the AST form,
// keeping named arguments (`tail=.None`) intact for sema.
lower_unroll_args :: proc(l: ^Lower, nodes: []^Node, unroll_pos: int) -> []ast.Unroll_Arg {
	if nodes == nil {
		return nil
	}
	args := arena_slice(ast.Unroll_Arg, l, len(nodes))
	for n, i in nodes {
		if n == nil {
			continue
		}
		if n.kind == .Field_Value {
			if n.a != nil {
				args[i].name = n.a.text
				args[i].name_pos = int(n.a.begin)
			}
			args[i].expr = lower_expr(l, n.b)
		} else {
			args[i].expr = lower_expr(l, n)
		}
	}
	if len(args) > 0 {
		// The first argument carries the directive's source location.
		cl := new_call_loc_node(l)
		cl.file = l.src.path
		cl.line, cl.col = lower_line_position(l, u32(unroll_pos))
		args[0].loc = cl
	}
	return args
}

// string_lit_expr makes a string literal expression that owns its bytes.
string_lit_expr :: proc(l: ^Lower, text: string, pos: int) -> ^ast.Expr {
	e := new_expr_node(l)
	e.kind = .String_Literal
	e.pos = pos
	e.string_bytes = make([]u8, len(text))
	copy(e.string_bytes, text)
	return e
}

int_lit_expr :: proc(l: ^Lower, v: int, pos: int) -> ^ast.Expr {
	e := new_expr_node(l)
	e.kind = .Int_Literal
	e.pos = pos
	e.int_value = u64(v)
	return e
}

// unroll_tail_is_none reports whether a `#unroll(...)` argument list asks for
// tail=.None.
unroll_tail_is_none :: proc(args: []^Node) -> bool {
	for a in args {
		if a == nil || a.kind != .Field_Value || a.a == nil || a.a.text != "tail" || a.b == nil {
			continue
		}
		v := a.b
		if v.kind == .Implicit_Selector_Expr && v.b != nil && v.b.text == "None" {
			return true
		}
		if v.kind == .Selector_Expr && v.b != nil && v.b.text == "None" {
			return true
		}
	}
	return false
}

// lower_range_stmt handles both collection loops and range loops, reproducing
// the production parser's desugaring of `for i in a..<b`.
lower_range_stmt :: proc(l: ^Lower, n: ^Node) -> ^ast.Stmt {
	init: ^ast.Stmt = nil
	if n.a != nil {
		init = lower_stmt(l, n.a)
	}
	body := lower_block_stmts(l, n.c)
	rhs := n.b
	if rhs != nil && rhs.kind == .Binary_Expr && is_range_op(rhs.op) {
		if rhs.op == .Token_Ellipsis {
			// The official parser only allows '..<' and '..=' in for ranges.
			op_pos := int(rhs.begin)
			if rhs.a != nil {
				op_pos = int(rhs.a.end)
			}
			diag.add(l.diags, op_pos, "'..' for ranges are not allowed, did you mean '..<' or '..='?")
			l.failed = true
		}
		iter_expr := lower_expr(l, rhs.a)
		end_expr := lower_expr(l, rhs.b)
		inclusive := rhs.op == .Token_RangeFull
		// `#unroll(2) for v, i, lane in a..<b`: the lane is `i % 2`. The range
		// is desugared here, so the lane declaration is too; the count is kept
		// as an expression so a constant name still resolves in sema.
		unroll_count_expr: ^ast.Expr = nil
		count_node: ^Node = nil
		if n.list2 != nil && len(n.list2) > 0 && n.list2[0] != nil {
			count_node = n.list2[0]
			unroll_count_expr = lower_expr(l, count_node)
		}

		l.range_counter += 1
		var_name := ""
		name_pos := n.begin
		if len(n.list) > 0 && n.list[0] != nil {
			name_pos = n.list[0].begin
			first := n.list[0]
			if first.kind == .Unary_Expr && first.op == .Token_And {
				// A range's values are not addressable.
				if first.a != nil && first.a.kind == .Ident {
					diag.add(l.diags, int(first.a.begin), "the element variable '%s' cannot be made addressable", first.a.text)
				} else {
					diag.add(l.diags, int(first.begin), "the element variable cannot be made addressable")
				}
				l.failed = true
				if first.a != nil {
					first = first.a
				}
			}
			// `.Implicit` is the `context` keyword: keep its name so sema can
			// reject it as a declaration (an inactive `when` branch is pruned
			// before that check, like the reference).
			if first.kind == .Ident || first.kind == .Implicit {
				var_name = first.text
			}
		}
		// `for v, i in a..<b` binds the range value and its 0-based index;
		// the index is a second counter advanced by the loop post statement
		// (mirrors the production parser's desugaring).
		idx_name := ""
		idx_pos := int(name_pos)
		if len(n.list) > 1 && n.list[1] != nil {
			second := n.list[1]
			if second.kind == .Unary_Expr && second.op == .Token_And {
				if second.a != nil && second.a.kind == .Ident {
					diag.add(l.diags, int(second.a.begin), "the index variable '%s' cannot be made addressable", second.a.text)
				} else {
					diag.add(l.diags, int(second.begin), "the index variable cannot be made addressable")
				}
				l.failed = true
				if second.a != nil {
					second = second.a
				}
			}
			if second.kind == .Ident || second.kind == .Implicit {
				idx_pos = int(second.begin)
				if second.text != "_" && second.text != var_name {
					idx_name = second.text
				}
			}
		}
		// The third value is the lane, only valid with an unroll count.
		lane_name := ""
		lane_pos := int(name_pos)
		lane_addressed := false
		if len(n.list) > 2 && n.list[2] != nil {
			third := n.list[2]
			if third.kind == .Unary_Expr && third.op == .Token_And {
				lane_addressed = true
				if third.a != nil {
					third = third.a
				}
			}
			if third.kind == .Ident || third.kind == .Implicit {
				lane_name = third.text
				lane_pos = int(third.begin)
			}
			if len(n.list) > 3 {
				diag.add(l.diags, lane_pos, "expected a maximum of 3 identifiers, got %d", len(n.list))
				l.failed = true
				lane_name = ""
			}
		}
		lane_valid := false
		if len(n.list) > 2 {
			switch {
			case n.list2 == nil:
				diag.add(l.diags, lane_pos, "expected a maximum of 2 identifiers, got %d", len(n.list))
				l.failed = true
			case unroll_count_expr == nil:
				diag.add(l.diags, lane_pos, "a third value, the lane, needs an unroll count, e.g. '#unroll(4) for x, i, lane in s'")
				l.failed = true
			case lane_addressed:
				diag.add(l.diags, lane_pos, "the lane variable cannot be made addressable")
				l.failed = true
			case lane_name != "":
				lane_valid = true
			}
		}
		if var_name == "" || var_name == "_" {
			var_name = arena_str_int(l, "__range_var_", u64(l.range_counter))
			if idx_name == var_name {
				idx_name = ""
			}
		}
		tail_none_needed := count_node != nil && unroll_tail_is_none(n.list2)
		tail_check_needed := tail_none_needed && n.state_flags & STATE_FLAG_NO_BOUNDS_CHECK == 0
		// Range values that are not plain identifiers (`for typeid in a..<b`)
		// are a checker error in the reference ("A variable declaration must
		// be an identifier"). The desugar drops them, so carry them in a
		// marker statement: sema reports it only when the statement is
		// reached, i.e. not inside a pruned `when` branch.
		var_check: ^ast.Stmt = nil
		{
			bad_count := 0
			for v in n.list {
				if v == nil || v.kind == .Ident || v.kind == .Implicit {
					continue
				}
				if v.kind == .Unary_Expr && v.op == .Token_And {
					// Already rejected as not addressable.
					continue
				}
				bad_count += 1
			}
			if bad_count > 0 {
				var_check = new_stmt_node(l)
				var_check.kind = .Expr
				var_check.pos = int(name_pos)
				call := new_expr_node(l)
				call.kind = .Call
				call.pos = int(name_pos)
				call.name = "__range_var_check"
				call.args = arena_slice(^ast.Expr, l, bad_count)
				bi := 0
				for v in n.list {
					if v == nil || v.kind == .Ident || v.kind == .Implicit {
						continue
					}
					if v.kind == .Unary_Expr && v.op == .Token_And {
						continue
					}
					call.args[bi] = lower_expr(l, v)
					bi += 1
				}
				var_check.expr = call
			}
		}
		if idx_name == "" {
			// Keep a hidden index even without an index variable, a lane or a
			// tail check: it is the loop counter the post statement advances
			// and the inclusive-range guard compares against.
			idx_name = arena_str_int(l, "__range_idx_", u64(l.range_counter))
			idx_pos = lane_valid ? lane_pos : int(name_pos)
		}
		end_name := arena_str_int(l, "__range_end_", u64(l.range_counter))
		low_name := arena_str_int(l, "__range_low_", u64(l.range_counter))

		idx_decl: ^ast.Stmt = nil
		if idx_name != "" {
			idx_decl = new_stmt_node(l)
			idx_decl.kind = .Var_Decl
			idx_decl.loop_var = true
			idx_decl.pos = idx_pos
			idx_decl.name = idx_name
			idx_decl.name_pos = idx_pos
			zero := new_expr_node(l)
			zero.kind = .Int_Literal
			zero.pos = idx_pos
			idx_decl.expr = zero
		}

		// Inclusive ranges get a hidden "done" flag, set by the post
		// statement when the counter reaches the end bound. This mirrors
		// the oracle's wrapping check after the body (`curr != upper`
		// gates the increment): it terminates narrow-integer ranges whose
		// counter would wrap (`u8(0)..=255`), and - unlike an
		// iteration-count guard `idx < int(end) - int(low) + 1` - it is
		// exact for float bounds (truncating both bounds miscounts
		// ranges like `-1.5..=1.5` or `-0.25..=2.75`).
		done_name := arena_str_int(l, "__range_done_", u64(l.range_counter))
		done_decl: ^ast.Stmt = nil
		if inclusive {
			done_decl = new_stmt_node(l)
			done_decl.kind = .Var_Decl
			done_decl.loop_var = true
			done_decl.pos = int(name_pos)
			done_decl.name = done_name
			done_decl.name_pos = int(name_pos)
			fals := new_expr_node(l)
			fals.kind = .Bool_Literal
			fals.pos = int(name_pos)
			fals.bool_value = false
			done_decl.expr = fals
		}

		// The bounds are lowered into temps in the enclosing block: the low
		// bound once, the end bound once before the loop and again in the
		// loop's post statement. The oracle re-evaluates the end expression on
		// every condition check (the range's upper bound is read each time),
		// while the low bound is only read for the initial value.
		// Both bounds are declared by one statement so the checker sees them
		// together and an implicit selector bound can take its type from the
		// other one (`for e in E.A ..= .C`), like the oracle's interval
		// expression. The initializers stay in source order (low first).
		bounds_decl := new_stmt_node(l)
		bounds_decl.kind = .Var_Decl
		bounds_decl.pos = int(name_pos)
		bounds_decl.names = arena_slice(string, l, 2)
		bounds_decl.names[0] = low_name
		bounds_decl.names[1] = end_name
		bounds_decl.name_positions = arena_slice(int, l, 2)
		bounds_decl.name_positions[0] = int(name_pos)
		bounds_decl.name_positions[1] = int(name_pos)
		bounds_decl.exprs = arena_slice(^ast.Expr, l, 2)
		bounds_decl.exprs[0] = iter_expr
		bounds_decl.exprs[1] = end_expr

		// The checker verifies the interval bounds' types (they must agree
		// after untyped constants adopt the other side); the original
		// expressions are kept in a marker because the temps have lost their
		// untyped form. Dropped after checking, like the tail count check.
		bounds_check := new_stmt_node(l)
		bounds_check.kind = .Expr
		bounds_check.pos = int(name_pos)
		{
			call := new_expr_node(l)
			call.kind = .Call
			call.pos = int(name_pos)
			call.name = "__range_bounds_check"
			call.args = arena_slice(^ast.Expr, l, 2)
			call.args[0] = lower_expr(l, rhs.a)
			call.args[1] = lower_expr(l, rhs.b)
			bounds_check.expr = call
		}

		loop_init := new_stmt_node(l)
		loop_init.kind = .Var_Decl
		loop_init.loop_var = true
		loop_init.pos = int(name_pos)
		loop_init.name = var_name
		loop_init.name_pos = int(name_pos)
		loop_init.expr = ident_expr(l, low_name, int(name_pos))

		cond := new_expr_node(l)
		cond.kind = .Binary
		cond.pos = int(name_pos)
		cond.binary_op = .Le if inclusive else .Lt
		cond.left = ident_expr(l, var_name, int(name_pos))
		cond.right = ident_expr(l, end_name, int(name_pos))
		if inclusive {
			// The value condition alone never ends when the element type
			// wraps (`for v in u8(0)..=255`): the oracle adds a wrapping
			// check after the body. Here the post statement sets the done
			// flag when the counter reaches the end (see done_decl), and
			// the condition stops on it. Const ranges still work when the
			// counter never reaches the end because the end moved: the
			// value condition fails first.
			not_done := new_expr_node(l)
			not_done.kind = .Unary
			not_done.unary_op = .Not
			not_done.pos = int(name_pos)
			not_done.left = ident_expr(l, done_name, int(name_pos))
			and := new_expr_node(l)
			and.kind = .Binary
			and.binary_op = .LAnd
			and.pos = int(name_pos)
			and.left = cond
			and.right = not_done
			cond = and
		}

		post := new_stmt_node(l)
		post.kind = .Assign
		post.internal_assign = true
		post.pos = int(name_pos)
		// The inclusive done assign comes first: it compares the counter
		// with the end temp as read for this iteration's condition. Putting
		// it first keeps that true under both snapshot and
		// store-as-you-go multi-assign evaluation (the later assigns
		// refresh the end and increment the counter).
		post_off := 0
		post_count := 3
		if inclusive { post_count = 4 }
		post.lhs_list = arena_slice(^ast.Expr, l, post_count)
		post.exprs = arena_slice(^ast.Expr, l, post_count)
		if inclusive {
			post_off = 1
			post.lhs_list[0] = ident_expr(l, done_name, int(name_pos))
			reached := new_expr_node(l)
			reached.kind = .Binary
			reached.binary_op = .Eq
			reached.pos = int(name_pos)
			reached.left = ident_expr(l, var_name, int(name_pos))
			reached.right = ident_expr(l, end_name, int(name_pos))
			post.exprs[0] = reached
		}
		post.lhs_list[post_off + 0] = ident_expr(l, end_name, int(name_pos))
		post.lhs_list[post_off + 1] = ident_expr(l, var_name, int(name_pos))
		post.lhs_list[post_off + 2] = ident_expr(l, idx_name, idx_pos)
		// Re-read the upper bound each iteration, like the oracle. For an
		// inclusive range the oracle exits right after the body of the last
		// iteration (its wrapping check) without reading the bound again, so
		// only re-read it while the loop can continue; a side-effecting end
		// expression must not run once more. The exclusive oracle does read
		// the failing check's bound, so that case re-reads unconditionally.
		refresh_end := lower_expr(l, rhs.b)
		if inclusive {
			tern := new_expr_node(l)
			tern.kind = .Ternary
			tern.pos = int(name_pos)
			last_cond := new_expr_node(l)
			last_cond.kind = .Binary
			last_cond.binary_op = .Lt
			last_cond.pos = int(name_pos)
			last_cond.left = ident_expr(l, var_name, int(name_pos))
			last_cond.right = ident_expr(l, end_name, int(name_pos))
			tern.left = last_cond
			tern.right = refresh_end
			tern.low = ident_expr(l, end_name, int(name_pos))
			refresh_end = tern
		}
		post.exprs[post_off + 0] = refresh_end
		inc_v := new_expr_node(l)
		inc_v.kind = .Binary
		inc_v.binary_op = .Add
		inc_v.pos = int(name_pos)
		inc_v.left = ident_expr(l, var_name, int(name_pos))
		one_v := new_expr_node(l)
		one_v.kind = .Int_Literal
		one_v.pos = int(name_pos)
		one_v.int_value = 1
		inc_v.right = one_v
		post.exprs[post_off + 1] = inc_v
		inc_i := new_expr_node(l)
		inc_i.kind = .Binary
		inc_i.binary_op = .Add
		inc_i.pos = idx_pos
		inc_i.left = ident_expr(l, idx_name, idx_pos)
		one_i := new_expr_node(l)
		one_i.kind = .Int_Literal
		one_i.pos = idx_pos
		one_i.int_value = 1
		inc_i.right = one_i
		post.exprs[post_off + 2] = inc_i

		loop := new_stmt_node(l)
		loop.kind = .For
		loop.pos = int(name_pos)
		loop.init = loop_init
		loop.cond = cond
		loop.post = post
		// tail=.None traps when the last group does not fit. The loop is not
		// unrolled, so trap at the tail's first element: remaining < N and
		// remaining > 0, where remaining is end - value (+1 for an inclusive
		// range). The marker is resolved by sema into the runtime tail check.
		tail_if: ^ast.Stmt = nil
		if tail_none_needed {
			mk_rem :: proc(l: ^Lower, end_n, var_n: string, inclusive: bool, p: int) -> ^ast.Expr {
				sub := new_expr_node(l)
				sub.kind = .Binary
				sub.binary_op = .Sub
				sub.pos = p
				sub.left = ident_expr(l, end_n, p)
				sub.right = ident_expr(l, var_n, p)
				if !inclusive {
					return sub
				}
				add := new_expr_node(l)
				add.kind = .Binary
				add.binary_op = .Add
				add.pos = p
				add.left = sub
				one := new_expr_node(l)
				one.kind = .Int_Literal
				one.pos = p
				one.int_value = 1
				add.right = one
				return add
			}
			p0 := int(name_pos)
			lt := new_expr_node(l)
			lt.kind = .Binary
			lt.binary_op = .Lt
			lt.pos = p0
			lt.left = mk_rem(l, end_name, var_name, inclusive, p0)
			lt.right = lower_expr(l, count_node)
			gt := new_expr_node(l)
			gt.kind = .Binary
			gt.binary_op = .Gt
			gt.pos = p0
			gt.left = mk_rem(l, end_name, var_name, inclusive, p0)
			zero := new_expr_node(l)
			zero.kind = .Int_Literal
			zero.pos = p0
			gt.right = zero
			// The tail starts at a multiple of N: without this, a full last
			// group's later elements (remaining < N) would trap too.
			idx_mod := new_expr_node(l)
			idx_mod.kind = .Binary
			idx_mod.binary_op = .Mod
			idx_mod.pos = p0
			idx_mod.left = ident_expr(l, idx_name, idx_pos)
			idx_mod.right = lower_expr(l, count_node)
			at_group := new_expr_node(l)
			at_group.kind = .Binary
			at_group.binary_op = .Eq
			at_group.pos = p0
			at_group.left = idx_mod
			zero_g := new_expr_node(l)
			zero_g.kind = .Int_Literal
			zero_g.pos = p0
			at_group.right = zero_g
			both := new_expr_node(l)
			both.kind = .Binary
			both.binary_op = .LAnd
			both.pos = p0
			both.left = lt
			both.right = gt
			both_all := new_expr_node(l)
			both_all.kind = .Binary
			both_all.binary_op = .LAnd
			both_all.pos = p0
			both_all.left = both
			both_all.right = at_group
			both = both_all
			marker := new_expr_node(l)
			marker.kind = .Call
			marker.pos = p0
			marker.name = "__unroll_tail_error"
			marker.args = arena_slice(^ast.Expr, l, 5)
			marker.args[0] = mk_rem(l, end_name, var_name, inclusive, p0)
			marker.args[1] = lower_expr(l, count_node)
			marker.args[2] = string_lit_expr(l, l.src.path, p0)
			line_um, col_um := lower_line_position(l, n.begin)
			marker.args[3] = int_lit_expr(l, line_um, p0)
			marker.args[4] = int_lit_expr(l, col_um, p0)
			marker_stmt := new_stmt_node(l)
			if tail_check_needed {
				marker_stmt.kind = .Expr
				marker_stmt.expr = marker
			} else {
				// Bounds checks off: the oracle skips the leftover elements.
				marker_stmt.kind = .Break
			}
			tail_if = new_stmt_node(l)
			tail_if.kind = .If
			tail_if.cond = both
			tail_if.body = arena_slice(^ast.Stmt, l, 1)
			tail_if.body[0] = marker_stmt
		}
		extra := 0
		if tail_if != nil { extra += 1 }
		if lane_valid { extra += 1 }
		if extra > 0 {
			body_with := arena_slice(^ast.Stmt, l, len(body) + extra)
			off := 0
			if tail_if != nil {
				body_with[off] = tail_if
				off += 1
			}
			if lane_valid {
				lane_decl := new_stmt_node(l)
				lane_decl.kind = .Var_Decl
				lane_decl.loop_var = true
				lane_decl.pos = lane_pos
				lane_decl.name = lane_name
				lane_decl.name_pos = lane_pos
				mod := new_expr_node(l)
				mod.kind = .Binary
				mod.binary_op = .Mod
				mod.pos = lane_pos
				mod.left = ident_expr(l, idx_name, idx_pos)
				mod.right = unroll_count_expr
				lane_decl.expr = mod
				body_with[off] = lane_decl
				off += 1
			}
			copy(body_with[off:], body)
			body = body_with
		}
		loop.body = body

		block := new_stmt_node(l)
		block.kind = .Block
		block.pos = int(name_pos)
		// A constant-range tail=.None is checked at compile time by sema.
		count_check: ^ast.Stmt = nil
		if count_node != nil && unroll_tail_is_none(n.list2) {
			call := new_expr_node(l)
			call.kind = .Call
			call.pos = int(name_pos)
			call.name = "__unroll_tail_count_check"
			call.args = arena_slice(^ast.Expr, l, 4)
			call.args[0] = lower_expr(l, rhs.a)
			call.args[1] = lower_expr(l, rhs.b)
			call.args[2] = lower_expr(l, count_node)
			call.args[3] = int_lit_expr(l, inclusive ? 1 : 0, int(name_pos))
			count_check = new_stmt_node(l)
			count_check.kind = .Expr
			count_check.pos = int(n.begin)
			count_check.expr = call
		}
		count := 3
		if idx_decl != nil {
			count += 1
		}
		if done_decl != nil {
			count += 1
		}
		if init != nil {
			count += 1
		}
		if count_check != nil {
			count += 1
		}
		if var_check != nil {
			count += 1
		}
		bl := arena_slice(^ast.Stmt, l, count)
		off := 0
		if init != nil {
			bl[0] = init
			off = 1
		}
		if idx_decl != nil {
			bl[off] = idx_decl
			off += 1
		}
		if done_decl != nil {
			bl[off] = done_decl
			off += 1
		}
		if count_check != nil {
			bl[off] = count_check
			off += 1
		}
		bl[off] = bounds_decl
		bl[off + 1] = bounds_check
		off += 2
		if var_check != nil {
			bl[off] = var_check
			off += 1
		}
		bl[off] = loop
		block.body = bl
		// The range loop is desugared into a block wrapping the real loop:
		// the source label belongs to the loop (continue/break label), not
		// to the wrapper block.
		if n.label != nil && n.label.kind == .Label_Decl && n.label.a != nil {
			loop.label = n.label.a.text
			loop.label_pos = int(n.label.a.begin)
		}
		return block
	}

	s := new_stmt_node(l)
	s.kind = .For_Iter
	s.pos = int(n.begin)
	s.init = init
	s.expr = lower_expr(l, rhs)
	s.body = body
	s.reverse = n.is_reverse
	if n.list2 != nil {
		s.unroll = true
		s.unroll_args = lower_unroll_args(l, n.list2, int(n.begin))
	}
	if len(n.list) > 0 {
		names := arena_slice(string, l, len(n.list))
		positions := arena_slice(int, l, len(n.list))
		value_exprs := arena_slice(^ast.Expr, l, len(n.list))
		have_value_exprs := false
		for v, i in n.list {
			if v == nil {
				continue
			}
			node := v
			if node.kind == .Unary_Expr && node.op == .Token_And {
				if i == 0 {
					s.iter_ref = true
				} else if i == 1 {
					s.iter_ref2 = true
				} else if i == 2 {
					s.iter_ref3 = true
				}
				if node.a != nil {
					node = node.a
				}
			}
			// `.Implicit` is the `context` keyword; keep its name so sema can
			// reject it as a declaration.
			if node.kind == .Ident || node.kind == .Implicit {
				names[i] = node.text
				positions[i] = int(node.begin)
			} else {
				// The reference keeps any expression here and rejects it in
				// the checker: carry it for the same diagnostic.
				value_exprs[i] = lower_expr(l, node)
				have_value_exprs = true
			}
		}
		s.names = names
		s.name_positions = positions
		if have_value_exprs {
			s.value_exprs = value_exprs
		}
	}
	return s
}

ident_expr :: #force_inline proc(l: ^Lower, name: string, pos: int) -> ^ast.Expr {
	e := new_expr_node(l)
	e.kind = .Ident
	e.name = name
	e.pos = pos
	return e
}


