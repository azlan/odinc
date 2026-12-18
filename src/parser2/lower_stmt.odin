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
	// same way the production parser stores them on the statement.
	if n.label != nil && n.label.kind == .Label_Decl && n.label.a != nil {
		s.label = n.label.a.text
		if s.kind == .Block && len(s.body) > 0 {
			last := s.body[len(s.body) - 1]
			if last.kind == .For || last.kind == .For_Iter {
				last.label = s.label
			}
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
			case "assert":
				return empty_marker(l, int(n.begin))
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
		l.when_cond = s.cond
		l.when_neg = false
		s.body = lower_block_stmts(l, n.b)
		l.when_cond = saved_cond
		l.when_neg = saved_neg
		if n.c != nil {
			l.when_cond = s.cond
			l.when_neg = true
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
			s.unroll_args = lower_unroll_args(l, n.list2)
		}
		return s

	case .Range_Stmt:
		return lower_range_stmt(l, n)

	case .Switch_Stmt:
		s.kind = .Switch
		s.expr = lower_expr(l, n.b)
		s.cases = lower_switch_cases(l, n.c, false)
		if n.a != nil {
			init := lower_stmt(l, n.a)
			return wrap_init_block(l, init, s, int(n.begin))
		}
		return s

	case .Type_Switch_Stmt:
		s.kind = .Switch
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
		if len(n.list) > 0 {
			s.expr = lower_expr(l, n.list[0])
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
lower_unroll_args :: proc(l: ^Lower, nodes: []^Node) -> []ast.Unroll_Arg {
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
	return args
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
		iter_expr := lower_expr(l, rhs.a)
		end_expr := lower_expr(l, rhs.b)
		inclusive := rhs.op == .Token_RangeFull
		// `#unroll(2) for v, i, lane in a..<b`: the lane is `i % 2`. The range
		// is desugared here, so the lane declaration is too; the count is kept
		// as an expression so a constant name still resolves in sema.
		unroll_count_expr: ^ast.Expr = nil
		if n.list2 != nil && len(n.list2) > 0 && n.list2[0] != nil {
			unroll_count_expr = lower_expr(l, n.list2[0])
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
			if first.kind == .Ident {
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
			if second.kind == .Ident {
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
			if third.kind == .Ident {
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
		if lane_valid && idx_name == "" {
			// The lane needs the index counter even when no index variable
			// was asked for.
			idx_name = arena_str_int(l, "__range_idx_", u64(l.range_counter))
			idx_pos = lane_pos
		}
		end_name := arena_str_int(l, "__range_end_", u64(l.range_counter))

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

		end_decl := new_stmt_node(l)
		end_decl.kind = .Var_Decl
		end_decl.pos = int(name_pos)
		end_decl.name = end_name
		end_decl.name_pos = int(name_pos)
		end_decl.expr = end_expr

		loop_init := new_stmt_node(l)
		loop_init.kind = .Var_Decl
		loop_init.loop_var = true
		loop_init.pos = int(name_pos)
		loop_init.name = var_name
		loop_init.name_pos = int(name_pos)
		loop_init.expr = iter_expr

		cond := new_expr_node(l)
		cond.kind = .Binary
		cond.pos = int(name_pos)
		cond.binary_op = .Le if inclusive else .Lt
		cond.left = ident_expr(l, var_name, int(name_pos))
		cond.right = ident_expr(l, end_name, int(name_pos))

		post := new_stmt_node(l)
		post.kind = .Assign
		post.internal_assign = true
		post.pos = int(name_pos)
		if idx_name != "" {
			post.lhs_list = arena_slice(^ast.Expr, l, 2)
			post.lhs_list[0] = ident_expr(l, var_name, int(name_pos))
			post.lhs_list[1] = ident_expr(l, idx_name, idx_pos)
			post.exprs = arena_slice(^ast.Expr, l, 2)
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
			post.exprs[0] = inc_v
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
			post.exprs[1] = inc_i
		} else {
			post.assign_op = .Add
			post.lhs = ident_expr(l, var_name, int(name_pos))
			one := new_expr_node(l)
			one.kind = .Int_Literal
			one.pos = int(name_pos)
			one.int_value = 1
			post.expr = one
		}

		loop := new_stmt_node(l)
		loop.kind = .For
		loop.pos = int(name_pos)
		loop.init = loop_init
		loop.cond = cond
		loop.post = post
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
			body_with_lane := arena_slice(^ast.Stmt, l, len(body) + 1)
			body_with_lane[0] = lane_decl
			copy(body_with_lane[1:], body)
			body = body_with_lane
		}
		loop.body = body

		block := new_stmt_node(l)
		block.kind = .Block
		block.pos = int(name_pos)
		count := 2
		if idx_decl != nil {
			count += 1
		}
		if init != nil {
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
		bl[off] = end_decl
		bl[off + 1] = loop
		block.body = bl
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
		s.unroll_args = lower_unroll_args(l, n.list2)
	}
	if len(n.list) > 0 {
		names := arena_slice(string, l, len(n.list))
		positions := arena_slice(int, l, len(n.list))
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
			if node.kind == .Ident {
				names[i] = node.text
				positions[i] = int(node.begin)
			}
		}
		s.names = names
		s.name_positions = positions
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

