// Procedure lowering and nested-declaration hoisting for the parser2
// frontend.
//
// Declarations found inside procedure bodies are hoisted to file scope while
// mangling their names, then references are rewritten. parser2 keeps them as
// ordinary statements; this file reproduces the hoisting with the
// nested-declaration mangling pass (mangle_nested_decls, see mangle.odin).
package parser2

import "../ast"

// take_atomic_attr lowers and consumes one pending atomic attribute. A
// pending entry is set when it has a value node or a non-zero element
// position (an attribute element always starts after the `@(`).
take_atomic_attr :: proc(l: ^Lower, pending: ^Pending_Attr) -> ast.Atomic_Attr {
	if pending.node == nil && pending.pos == 0 {
		return {}
	}
	attr := ast.Atomic_Attr{pos = pending.pos}
	if pending.node != nil {
		attr.expr = lower_expr_heaproot(l, pending.node)
	}
	pending^ = {}
	return attr
}

// lower_proc_lit converts a parser2 Proc_Lit node into ast.Proc.
lower_proc_lit :: proc(l: ^Lower, n: ^Node, name: string, name_pos: int, is_decl := true, self_name := "", keep_enclosing_name := false) -> ast.Proc {
	// A hoisted procedure is its own root: its body's slices are interior
	// (never freed by destroy_expr), even when the literal textually sits
	// inside a const/global initializer being lowered as a heap root.
	saved_heap_depth := l.heap_expr_depth
	l.heap_expr_depth = 0
	defer l.heap_expr_depth = saved_heap_depth
	pd := ast.Proc{
		name = name,
		name_pos = name_pos,
		pos = name_pos,
	}
	// Procedure literals inside this signature (e.g. in a default value) are
	// lowered before the signature's polymorphic names enter poly_scope, but
	// they are nested in this procedure: give them its poly names as
	// enclosing ones so their bodies are checked per instantiation.
	nested_mark := len(l.helper.nested_procs)
	saved_proc_name := l.cur_proc_name
	if !keep_enclosing_name {
		l.cur_proc_name = self_name if self_name != "" else name
	}
	if is_decl {
		pd.privacy = take_private(l)
		prefix_pd := l.pending_link_prefix if l.pending_link_prefix != "" else l.foreign_link_prefix
		// Keep the name empty when nothing was declared: the backend falls back
		// to the procedure name, and the incremental skeleton hash compares
		// this field against the production parser's AST.
		decl_link_name := l.pending_link_name
		pd.foreign_link_name = l.pending_link_name
		if l.pending_link_name_node != nil {
			pd.link_name_expr = lower_expr_heaproot(l, l.pending_link_name_node)
			l.pending_link_name_node = nil
		}
		if pd.foreign_link_name == "" && prefix_pd != "" {
			pd.foreign_link_name = foreign_link_name_with_prefix(l, "", prefix_pd, name)
		}
		l.pending_link_name = ""
		pd.is_test = l.pending_is_test
		pd.test_pos = l.pending_is_test_pos
		pd.is_init = l.pending_is_init
		pd.is_fini = l.pending_is_fini
		pd.is_export = l.pending_is_export
		if l.pending_export_node != nil {
			pd.export_expr = lower_expr_heaproot(l, l.pending_export_node)
			pd.is_export = true
		}
		pd.is_disabled = l.pending_is_disabled
		if l.pending_disabled_node != nil {
			pd.disabled_expr = lower_expr_heaproot(l, l.pending_disabled_node)
		}
		if pd.is_export {
			pd.export_name = decl_link_name if decl_link_name != "" else name
		} else if decl_link_name != "" {
			// `@(link_name)` without `@(export)`: the external symbol is named
			// but stays internal. Kept for the link-name rules (reserved
			// names, duplicates); it is not a linker root.
			pd.export_name = decl_link_name
		}
		pd.deferred_kind = l.pending_deferred_kind
		pd.deferred_name = l.pending_deferred_name
		pd.target_features = take_target_features(l)
		pd.futex = take_atomic_attr(l, &l.pending_futex)
		pd.futex_parameter = take_atomic_attr(l, &l.pending_futex_parameter)
		pd.synchronizes = take_atomic_attr(l, &l.pending_synchronizes)
		pd.synchronizes_shared = take_atomic_attr(l, &l.pending_synchronizes_shared)
		l.pending_is_test = false
		l.pending_is_test_pos = 0
		l.pending_is_init = false
		l.pending_is_fini = false
		l.pending_is_export = false
		l.pending_export_node = nil
		l.pending_deferred_kind = .None
		l.pending_deferred_name = ""
	}

	type_node := n.a
	if type_node != nil && type_node.kind == .Proc_Type {
		params := lower_field_list_node(l, type_node.a, true)
		pd.params = params
		if type_node.b != nil {
			results := lower_field_list_node(l, type_node.b, true)
			if len(results) == 1 && results[0].name == "" && results[0].default_expr == nil && !results_parenthesized(l, type_node.b, results[0]) {
				pd.return_type = results[0].type_expr
			} else {
				pd.returns = results
			}
		}
		if type_node.diverging {
			// `-> !` is `-> never` in the production AST (parse_results only
			// records the diverging flag in parser2).
			te := new_type_node(l)
			te.kind = .Named
			te.name = "never"
			te.pos = int(type_node.begin)
			pd.return_type = te
		}
		for pr in params {
			if pr.variadic {
				pd.variadic = true
			}
		}
		// Only the explicit "contextless"/"c" convention strings are
		// represented in the production AST; other conventions (system,
		// stdcall, ...) leave both fields unset there.
		conv := proc_convention_text(l, int(type_node.begin))
		if conv != "" && conv != "odin" {
			// Every explicit convention but "odin" is C-like: no implicit
			// context parameter ("com" on Linux is the Itanium C++ method
			// ABI, "system" is the platform C convention).
			pd.contextless = true
		}
		if conv == "c" || conv == "com" || conv == "system" {
			pd.c_conv = true
		}
		if conv == "naked" {
			pd.naked = true
		}
		if type_node.tags & (PROC_TAG_OPTIONAL_OK | PROC_TAG_OPTIONAL_ALLOCATOR_ERROR) != 0 {
			pd.optional_ok = true
		}
		if type_node.tags & PROC_TAG_NO_BOUNDS_CHECK != 0 {
			pd.no_bounds_check = true
		}
		if n.tags & (PROC_TAG_OPTIONAL_OK | PROC_TAG_OPTIONAL_ALLOCATOR_ERROR) != 0 {
			pd.optional_ok = true
		}
		if n.tags & PROC_TAG_NO_BOUNDS_CHECK != 0 {
			pd.no_bounds_check = true
		}
		if n.inlining == .Inline {
			pd.force_inline = true
		}
		if n.inlining == .No_Inline {
			pd.force_no_inline = true
		}
	}

	poly := proc_poly_names_of(pd.params, pd.returns, pd.return_type)
	pd.poly_names = poly[:]
	// The fixup only rewrites bare references to names it was introduced to;
	// with no polymorphic names anywhere it is a no-op walk of every type.
	if len(pd.poly_names) > 0 || len(l.helper.poly_scope) > 0 {
		fixup_bare_poly_params(pd.params, pd.returns, pd.return_type, l.helper.poly_scope[:])
	}

	pd.enclosing_poly_names = arena_slice(string, l, len(l.helper.poly_scope))
	copy(pd.enclosing_poly_names, l.helper.poly_scope[:])

	pd.where_expr = lower_where_clauses(l, n.list2)
	if pd.where_expr != nil && (len(pd.poly_names) > 0 || len(l.helper.poly_scope) > 0) {
		// The where clause is part of the signature: mark bare polymorphic
		// names in it like the parameter and return types above, so a
		// same-named type from another package cannot capture `size_of(T)`.
		fixup_bare_poly_where(pd.where_expr, l.helper.poly_scope[:], pd.poly_names)
	}

	if n.b == nil {
		// `proc(...) ---`: an uninitialized procedure declaration.
		pd.is_foreign = true
		pd.is_stub = true
		l.cur_proc_name = saved_proc_name
		return pd
	}

	saved_scope := len(l.helper.poly_scope)
	for pn in pd.poly_names {
		found := false
		for existing in l.helper.poly_scope {
			if existing == pn {
				found = true
				break
			}
		}
		if !found {
			append(&l.helper.poly_scope, pn)
		}
	}
	for i_np in nested_mark ..< len(l.helper.nested_procs) {
		np := &l.helper.nested_procs[i_np]
		for pn in pd.poly_names {
			found_np := false
			for ex_np in np.enclosing_poly_names {
				if ex_np == pn {
					found_np = true
					break
				}
			}
			if found_np {
				continue
			}
			nn_np := arena_slice(string, l, len(np.enclosing_poly_names) + 1)
			copy(nn_np, np.enclosing_poly_names)
			nn_np[len(np.enclosing_poly_names)] = pn
			np.enclosing_poly_names = nn_np
		}
	}

	// Deferred body (lazy.odin): record the lowering environment and let the
	// checker parse and lower the body when it reaches the procedure. The
	// token scan that deferred it guarantees the body has no nested
	// declarations, `when` branches or counter-consuming constructs, so
	// nothing below this point would have run anyway.
	if n.b != nil && n.b.is_deferred {
		if l.lazy == nil {
			panic("parser2: deferred body without lazy lowering state")
		}
		id := l.p2.deferred[n.b]
		lb := l.p2.lazy_bodies[id]
		lb.lower = Lazy_Lower{
			when_cond       = l.when_cond,
			when_neg        = l.when_neg,
			cur_proc_name   = l.cur_proc_name,
			in_where        = l.in_where,
			force_array_lit = l.force_array_lit,
			poly_scope      = make([]string, len(l.helper.poly_scope)),
			const_ints      = l.helper.const_ints,
			nested_counter  = l.helper.nested_counter,
			range_counter   = l.range_counter,
		}
		copy(lb.lower.poly_scope, l.helper.poly_scope[:])
		pd.lazy = ast.Lazy_Body_Hook{ctx = l.lazy, id = id, fetch = lazy_fetch}
		pd.body = nil
		pd.end_pos = int(n.b.end)
		resize(&l.helper.poly_scope, saved_scope)
		l.cur_proc_name = saved_proc_name
		return pd
	}

	snap_consts := len(l.helper.nested_consts)
	snap_structs := len(l.helper.nested_structs)
	snap_enums := len(l.helper.nested_enums)
	snap_unions := len(l.helper.nested_unions)
	snap_distincts := len(l.helper.nested_distincts)
	snap_bit_sets := len(l.helper.nested_bit_sets)
	snap_simds := len(l.helper.nested_simd_types)
	snap_procs := len(l.helper.nested_procs)
	snap_groups := len(l.helper.nested_groups)

	body := lower_block_stmts(l, n.b, false)

	if len(l.helper.poly_scope) > 0 {
		for &nc in l.helper.nested_consts[snap_consts:] {
			nc.is_poly_nested = true
		}
	}
	// The mangling pass only has work when the body actually declared nested
	// declarations: with no new entries every marker list is empty and the
	// alias hoist finds nothing. Most procedure bodies are in that case, and
	// the pass walks every statement, so skip it entirely.
	if len(l.helper.nested_consts) != snap_consts ||
	   len(l.helper.nested_structs) != snap_structs ||
	   len(l.helper.nested_enums) != snap_enums ||
	   len(l.helper.nested_unions) != snap_unions ||
	   len(l.helper.nested_distincts) != snap_distincts ||
	   len(l.helper.nested_bit_sets) != snap_bit_sets ||
	   len(l.helper.nested_simd_types) != snap_simds ||
	   len(l.helper.nested_procs) != snap_procs ||
	   len(l.helper.nested_groups) != snap_groups {
		mangle_nested_decls(&l.helper, body, snap_consts, snap_structs, snap_enums, snap_unions, snap_distincts, snap_bit_sets, snap_simds, snap_procs, snap_groups)
	}

	resize(&l.helper.poly_scope, saved_scope)
	l.cur_proc_name = saved_proc_name
	pd.body = body
	if n.b != nil {
		pd.end_pos = int(n.b.end)
	}
	return pd
}

// proc_convention_text reads the calling-convention string after `proc`.
proc_convention_text :: proc(l: ^Lower, proc_pos: int) -> string {
	i := proc_pos + len("proc")
	for i < len(l.src.text) && (l.src.text[i] == ' ' || l.src.text[i] == '\t' || l.src.text[i] == '\n' || l.src.text[i] == '\r') {
		i += 1
	}
	if i >= len(l.src.text) || l.src.text[i] != '"' {
		return ""
	}
	j := i + 1
	for j < len(l.src.text) && l.src.text[j] != '"' {
		if l.src.text[j] == '\\' {
			j += 1
		}
		j += 1
	}
	return l.src.text[i + 1:j]
}

// results_parenthesized recovers whether a result list came from `-> ( ... )`.
// parser2 does not keep the parentheses, but the first result starts right
// after the opening one, so scanning backwards over whitespace is exact.
results_parenthesized :: #force_inline proc(l: ^Lower, results_node: ^Node, first: ast.Param) -> bool {
	if first.name != "" || first.default_expr != nil {
		return true
	}
	pos := results_node.begin
	if len(results_node.list) > 0 && results_node.list[0] != nil {
		pos = u32(leftmost_node_pos(results_node.list[0]))
	}
	i := pos - 1
	for i >= 0 && (l.src.text[i] == ' ' || l.src.text[i] == '\t' || l.src.text[i] == '\n' || l.src.text[i] == '\r') {
		i -= 1
	}
	return i >= 0 && l.src.text[i] == '('
}

// leftmost_node_pos is the position of the first token of a node. Composite
// nodes record the operator token, so descend the left spine.
leftmost_node_pos :: #force_inline proc(n: ^Node) -> int {
	x := n
	for x != nil {
		#partial switch x.kind {
		case .Field, .Selector_Expr, .Index_Expr, .Call_Expr, .Binary_Expr, .Paren_Expr, .Matrix_Index_Expr, .Slice_Expr, .Deref_Expr:
			if x.a != nil {
				x = x.a
				continue
			}
		}
		break
	}
	if x == nil {
		return 0
	}
	return int(x.begin)
}

// lower_asm_decl converts a file-scope `name :: asm(...) [...] { ... }`
// declaration, mirroring parse_asm_decl.
lower_asm_decl :: proc(l: ^Lower, name_node: ^Node, v: ^Node, is_decl := true) -> ast.Proc {
	pd := ast.Proc{
		name = name_node.text,
		name_pos = int(name_node.begin),
		pos = int(name_node.begin),
		is_asm = true,
		contextless = true,
		privacy = take_private(l) if is_decl else .Public,
	}
	sig := v.a
	if sig != nil && sig.kind == .Proc_Type {
		if sig.a != nil {
			pd.params = lower_field_list_node(l, sig.a, true)
			// The production asm parser types a bare name uintptr, but a
			// grouped `a, b: T` shares the declared type like a normal
			// signature (only a genuinely untyped parameter defaults).
			for &prm in pd.params {
				if len(prm.name) > 0 && prm.name[0] == '$' {
					// The production asm parser skips the `$` of a polymorphic
					// parameter (`asm($K: i64)`); the register spec names the
					// parameter without it.
					prm.name = prm.name[1:]
					prm.name_pos += 1
				}
				if prm.type_expr == nil {
					te := new_type_node(l)
					te.kind = .Named
					te.name = "uintptr"
					te.pos = prm.name_pos
					prm.type_expr = te
				}
			}
		}
		if sig.b != nil {
			results := lower_field_list_node(l, sig.b, true)
			if len(results) == 1 && results[0].name == "" {
				pd.return_type = results[0].type_expr
			} else {
				pd.returns = results
			}
		}
		if sig.diverging {
			// `-> !`: the template never falls through to its caller.
			te := new_type_node(l)
			te.kind = .Named
			te.name = "never"
			te.pos = int(sig.begin)
			pd.return_type = te
		}
	}
	ins := arena_slice(ast.Asm_Map, l, len(v.list))
	outs := arena_slice(ast.Asm_Map, l, len(v.list))
	clobbers := arena_slice(string, l, len(v.list2))
	ni, no, nc := 0, 0, 0
	for spec in v.list {
		if spec == nil || spec.kind != .Asm_Spec || spec.a == nil {
			continue
		}
		sname := spec.a.text
		tied := ""
		if spec.b != nil {
			tied = spec.b.text
		}
		reg := ""
		if spec.d != nil {
			if spec.d.kind == .Asm_Register {
				reg = arena_str2(l, "%", spec.d.text)
			} else if spec.d.kind == .Ident {
				reg = spec.d.text
			}
		}
		if tied != "" {
			ins[ni] = ast.Asm_Map{name = sname, reg = reg, pair = tied}
			ni += 1
			outs[no] = ast.Asm_Map{name = tied, reg = reg, pair = sname}
			no += 1
		} else if spec.c != nil {
			// Scratch declaration or register view: `[s: u64]`, `[sd: u32 = s]`.
			ins[ni] = ast.Asm_Map{name = sname, reg = reg, is_scratch = true, view_type = lower_type(l, spec.c)}
			ni += 1
		} else if reg != "" {
			is_result := false
			for r in pd.returns {
				if r.name == sname {
					is_result = true
					break
				}
			}
			if is_result {
				outs[no] = ast.Asm_Map{name = sname, reg = reg}
				no += 1
			} else {
				ins[ni] = ast.Asm_Map{name = sname, reg = reg}
				ni += 1
			}
		}
	}
	for spec in v.list2 {
		if spec == nil || spec.kind != .Asm_Clobber {
			continue
		}
		if spec.text == "align_stack" {
			pd.asm_align_stack = true
			continue
		}
		if spec.text != "clobber" {
			continue
		}
		if spec.a == nil {
			continue
		}
		if spec.a.kind == .Asm_Register {
			clobbers[nc] = arena_str2(l, "%", spec.a.text)
		} else {
			clobbers[nc] = spec.a.text
		}
		nc += 1
	}
	pd.asm_ins = ins[:ni]
	pd.asm_outs = outs[:no]
	pd.asm_clobbers = clobbers[:nc]
	pd.asm_body = v.text
	if v.text != "" {
		// The body text is a slice of the source; recover where it starts so
		// body-relative offsets can be turned into source positions.
		if off := substr_index(l.src.text[int(v.begin):int(v.end)], v.text); off >= 0 {
			pd.asm_body_pos = int(v.begin) + off
		}
	}
	if is_decl {
		pd.target_features = take_target_features(l)
	}
	pd.end_pos = int(v.end)
	return pd
}

// substr_index finds the first occurrence of needle in haystack, or -1.
@(private)
substr_index :: proc(haystack, needle: string) -> int {
	if len(needle) == 0 {
		return 0
	}
	if len(needle) > len(haystack) {
		return -1
	}
	for i in 0 ..= len(haystack) - len(needle) {
		if haystack[i:i+len(needle)] == needle {
			return i
		}
	}
	return -1
}

// lower_where_clauses joins `where` clause expressions with `&&`, matching the
// production parser's skip_where_clauses.
lower_where_clauses :: proc(l: ^Lower, clauses: []^Node) -> ^ast.Expr {
	saved_where := l.in_where
	l.in_where = true
	defer l.in_where = saved_where
	result: ^ast.Expr = nil
	for c in clauses {
		cond := lower_expr(l, c)
		if cond == nil {
			continue
		}
		if result == nil {
			result = cond
		} else {
			joined := new_expr_node(l)
			joined.kind = .Binary
			joined.binary_op = .LAnd
			joined.pos = cond.pos
			joined.left = result
			joined.right = cond
			result = joined
		}
	}
	return result
}

// lower_block_stmts lowers a parser2 Block_Stmt node to a statement list.
// use_arena=false keeps the heap/dynamic list for a procedure's top-level
// body: ast.destroy_file frees Proc.body individually, so that one list
// must not come from the slice arena (see lower_arena.odin).
lower_block_stmts :: proc(l: ^Lower, n: ^Node, use_arena := true) -> []^ast.Stmt {
	if n == nil {
		return nil
	}
	list: []^Node
	if n.kind == .Block_Stmt {
		list = n.list
	} else {
		return nil
	}
	return lower_stmt_list(l, list, use_arena)
}

lower_stmt_list :: proc(l: ^Lower, list: []^Node, use_arena := true) -> []^ast.Stmt {
	if use_arena {
		out := arena_slice(^ast.Stmt, l, len(list))
		n := 0
		for node in list {
			s := lower_stmt(l, node)
			if s != nil {
				out[n] = s
				n += 1
			}
		}
		return out[:n]
	}
	stmts := make([dynamic]^ast.Stmt, 0, len(list))
	for n in list {
		s := lower_stmt(l, n)
		if s != nil {
			append(&stmts, s)
		}
	}
	return stmts[:]
}

// lower_local_decl converts a local variable declaration Value_Decl.
lower_local_decl :: proc(l: ^Lower, n: ^Node) -> ^ast.Stmt {
	s := new_stmt_node(l)
	s.kind = .Var_Decl
	if len(n.list) > 0 {
		s.pos = int(n.list[0].begin)
	}
	s.is_static = l.pending_is_static
	s.is_thread_local = l.pending_is_thread_local
	s.is_rodata = l.pending_is_rodata
	s.align_expr = l.pending_align_expr
	// `using x := expr` is a value declaration with the Using field flag; the
	// production parser turns it into a statement modifier, so keep it.
	s.is_using = .Using in n.flags
	l.pending_is_static = false
	l.pending_is_thread_local = false
	l.pending_is_rodata = false
	l.pending_align_expr = nil
	if len(n.list) == 1 {
		s.name = n.list[0].text
		s.name_pos = int(n.list[0].begin)
	} else if len(n.list) > 1 {
		names := arena_slice(string, l, len(n.list))
		positions := arena_slice(int, l, len(n.list))
		for name_node, i in n.list {
			names[i] = name_node.text
			positions[i] = int(name_node.begin)
		}
		s.names = names
		s.name_positions = positions
	}
	if n.a != nil {
		s.type_expr = lower_type(l, n.a)
	}
	if len(n.list2) == 1 {
		s.expr = lower_expr(l, n.list2[0])
	} else if len(n.list2) > 1 {
		exprs := arena_slice(^ast.Expr, l, len(n.list2))
		for v, i in n.list2 {
			exprs[i] = lower_expr(l, v)
		}
		s.exprs = exprs
	}
	return s
}

// lower_nested_value_decl hoists a declaration found in a procedure body,
// returning the marker statement the production parser leaves behind.
lower_nested_value_decl :: proc(l: ^Lower, n: ^Node) -> ^ast.Stmt {
	if attrs := node_attributes(l.p2, n); len(attrs) > 0 {
		process_attributes(l, attrs)
	}
	// A declaration that does not consume the pending target features (a
	// plain constant, say) must not leak them to the next nested declaration.
	// The atomic attributes are only consumed by a procedure declaration, so
	// they are dropped the same way.
	defer {
		clear(&l.pending_target_features)
		l.pending_futex = {}
		l.pending_futex_parameter = {}
		l.pending_synchronizes = {}
		l.pending_synchronizes_shared = {}
	}
	if n.is_mutable {
		return lower_local_decl(l, n)
	}
	names := n.list
	if len(names) == 0 {
		return nil
	}
	name_node := names[0]

	// `name: Type: value` typed constant.
	if n.a != nil && len(n.list2) > 0 {
		return nested_const_marker(l, n, 1)
	}
	if n.a != nil && len(n.list2) == 0 {
		// A local declaration with a type but no initializer is mutable in
		// practice; keep it local.
		return lower_local_decl(l, n)
	}
	if len(names) > 1 {
		return nested_const_marker(l, n, len(names))
	}
	if len(n.list2) == 0 {
		return nested_const_marker(l, n, 1)
	}
	v := unparen(n.list2[0])
	if v == nil {
		return nested_const_marker(l, n, 1)
	}
	if v.kind == .Array_Type || v.kind == .Ternary_When_Expr {
		if sd, is_simd := lower_simd_decl_value(l, name_node, n.list2[0]); is_simd {
			sd.privacy = take_private(l)
			idx := len(l.helper.nested_simd_types)
			append(&l.helper.nested_simd_types, sd)
			return marker(l, int(name_node.begin), 7, idx, 1)
		}
	}

	#partial switch v.kind {
	case .Proc_Lit:
		l.helper.nested_counter += 1
		mangled := arena_nested_name(l, u64(l.helper.nested_counter), name_node.text)
		pd := lower_proc_lit(l, v, mangled, int(name_node.begin), true, name_node.text)
		pd.parent_proc_name = l.cur_proc_name
		param_shadow := false
		for prm in pd.params {
			if prm.name == name_node.text {
				param_shadow = true
				break
			}
		}
		rewrite_stmts_self_refs(pd.body, name_node.text, mangled, param_shadow)
		append(&l.helper.nested_procs, pd)
		if l.helper.nested_proc_names == nil {
			l.helper.nested_proc_names = make(map[string]string)
		}
		l.helper.nested_proc_names[name_node.text] = mangled

		s := new_stmt_node(l)
		s.kind = .Var_Decl
		s.pos = int(name_node.begin)
		s.name = name_node.text
		s.name_pos = int(name_node.begin)
		alias := new_expr_node(l)
		alias.kind = .Ident
		alias.name = mangled
		alias.pos = int(name_node.begin)
		s.expr = alias
		return s

	case .Asm_Template:
		// Local asm procedure: hoist like a nested proc literal, leaving
		// a Var_Decl alias behind (mirrors the production parser).
		l.helper.nested_counter += 1
		mangled := arena_nested_name(l, u64(l.helper.nested_counter), name_node.text)
		pd := lower_asm_decl(l, name_node, v)
		pd.name = mangled
		pd.parent_proc_name = l.cur_proc_name
		append(&l.helper.nested_procs, pd)
		if l.helper.nested_proc_names == nil {
			l.helper.nested_proc_names = make(map[string]string)
		}
		l.helper.nested_proc_names[name_node.text] = mangled

		s := new_stmt_node(l)
		s.kind = .Var_Decl
		s.pos = int(name_node.begin)
		s.name = name_node.text
		s.name_pos = int(name_node.begin)
		alias := new_expr_node(l)
		alias.kind = .Ident
		alias.name = mangled
		alias.pos = int(name_node.begin)
		s.expr = alias
		return s

	case .Proc_Group, .Asm_Group_Expr:
		gd := ast.Proc_Group_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			privacy = take_private(l),
			is_builtin_wrapper = l.pending_is_builtin,
		}
		members := make([dynamic]string, 0, len(v.list))
		member_wheres := make([dynamic]^ast.Expr, 0, len(v.list))
		for m in v.list {
			if m == nil {
				continue
			}
			mn := dotted_name(l, m)
			if mn != "" {
				// A member declared in this body was hoisted under a
				// mangled name; the group must name the hoisted procedure.
				if hoisted, ok := l.helper.nested_proc_names[mn]; ok {
					mn = hoisted
				}
				append(&members, mn)
				mw: ^ast.Expr = nil
				if m.kind == .Binary_Expr && m.op == .Token_where && m.b != nil {
					mw = lower_expr(l, m.b)
				}
				append(&member_wheres, mw)
			}
		}
		gd.members = members[:]
		gd.member_wheres = member_wheres[:]
		idx := len(l.helper.nested_groups)
		append(&l.helper.nested_groups, gd)
		return marker(l, int(name_node.begin), 8, idx, 1)

	case .Struct_Type:
		sd := ast.Struct_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			privacy = take_private(l),
		}
		sd.is_raw_union = v.tags & 1 != 0
		sd.is_packed = v.tags & 2 != 0
		sd.is_simple = v.tags & 4 != 0
		sd.align_expr = lower_expr(l, v.d)
		declared_s := poly_param_names(l, v.a, true)
		saved_ps := len(l.helper.poly_scope)
		for pn in declared_s {
			append(&l.helper.poly_scope, pn)
		}
		sd.fields = lower_field_params(l, v.list)
		resize(&l.helper.poly_scope, saved_ps)
		for &fld in sd.fields {
			fixup_bare_poly_te(fld.type_expr, declared_s[:])
		}
		if len(declared_s) > 0 {
			sd.poly_names = declared_s[:]
			constraints_s := arena_slice(string, l, len(declared_s))
			defaults_s := arena_slice(^ast.Expr, l, len(declared_s))
			poly_param_constraints(l, v.a, constraints_s, defaults_s)
			sd.poly_constraints = constraints_s
			sd.poly_defaults = defaults_s
		}
		collect_struct_poly_names(l, &sd)
		if len(sd.poly_names) > 0 {
			inject_nested_struct_poly_params(&sd)
		}
		sd.where_expr = lower_where_clauses(l, v.list2)
		if sd.where_expr != nil {
			fixup_bare_poly_where(sd.where_expr, l.helper.poly_scope[:], sd.poly_names)
		}
		idx := len(l.helper.nested_structs)
		append(&l.helper.nested_structs, sd)
		return marker(l, int(name_node.begin), 2, idx, 1)

	case .Enum_Type:
		ed := ast.Enum_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			privacy = take_private(l),
			underlying = lower_type(l, v.a),
		}
		fields := make([]ast.Enum_Field, len(v.list))
		fi := 0
		for m in v.list {
			if m == nil || m.kind != .Enum_Field_Value {
				continue
			}
			ef := ast.Enum_Field{pos = int(m.begin)}
			if m.a != nil {
				ef.name = m.a.text
				ef.name_pos = int(m.a.begin)
			}
			if m.b != nil {
				ef.value = lower_expr_heaproot(l, m.b)
			}
			fields[fi] = ef
			fi += 1
		}
		ed.fields = fields[:fi]
		idx := len(l.helper.nested_enums)
		append(&l.helper.nested_enums, ed)
		return marker(l, int(name_node.begin), 3, idx, 1)

	case .Union_Type:
		ud := ast.Union_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			privacy = take_private(l),
			no_nil = v.tags & 1 != 0,
			shared_nil = v.tags & 2 != 0,
		}
		declared_u := poly_param_names(l, v.a)
		saved_pu := len(l.helper.poly_scope)
		for pn in declared_u {
			append(&l.helper.poly_scope, pn)
		}
		variants := arena_slice(^ast.Type_Expr, l, len(v.list))
		vi := 0
		for tv in v.list {
			append_variant(l, variants, &vi, tv)
		}
		resize(&l.helper.poly_scope, saved_pu)
		ud.variants = variants[:vi]
		for tv in ud.variants {
			fixup_bare_poly_te(tv, declared_u[:])
		}
		if len(declared_u) > 0 {
			ud.poly_names = declared_u[:]
		}
		collect_union_poly_names(l, &ud)
		inject_nested_union_poly_params(&ud)
		ud.where_expr = lower_where_clauses(l, v.list2)
		if ud.where_expr != nil {
			fixup_bare_poly_where(ud.where_expr, l.helper.poly_scope[:], ud.poly_names)
		}
		idx := len(l.helper.nested_unions)
		append(&l.helper.nested_unions, ud)
		return marker(l, int(name_node.begin), 4, idx, 1)

	case .Distinct_Type:
		dd := ast.Distinct_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			privacy = take_private(l),
			underlying = lower_type(l, v.a),
		}
		idx := len(l.helper.nested_distincts)
		append(&l.helper.nested_distincts, dd)
		return marker(l, int(name_node.begin), 5, idx, 1)

	case .Bit_Set_Type:
		bd := ast.Bit_Set_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			privacy = take_private(l),
			type_expr = lower_type(l, v),
		}
		idx := len(l.helper.nested_bit_sets)
		append(&l.helper.nested_bit_sets, bd)
		return marker(l, int(name_node.begin), 6, idx, 1)

	case .Bit_Field_Type:
		sd := ast.Struct_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			privacy = take_private(l),
			fields = lower_bit_field_params(l, v.list),
			is_bit_field = true,
			bit_field_backing = lower_type(l, v.a),
			bit_sizes = lower_bit_sizes(l, v.list),
		}
		idx := len(l.helper.nested_structs)
		append(&l.helper.nested_structs, sd)
		return marker(l, int(name_node.begin), 2, idx, 1)

	case .Array_Type:
		if sd, is_simd := lower_simd_decl_value(l, name_node, n.list2[0]); is_simd {
			sd.privacy = take_private(l)
			idx := len(l.helper.nested_simd_types)
			append(&l.helper.nested_simd_types, sd)
			return marker(l, int(name_node.begin), 7, idx, 1)
		}
	}

	return nested_const_marker(l, n, 1)
}

// nested_const_marker hoists constants (and proc-type aliases) into the
// production parser's nested constant list.
nested_const_marker :: proc(l: ^Lower, n: ^Node, count: int) -> ^ast.Stmt {
	idx := len(l.helper.nested_consts)
	for i in 0 ..< count {
		name_node: ^Node = nil
		if i < len(n.list) {
			name_node = n.list[i]
		}
		if name_node == nil {
			break
		}
		cd := ast.Const_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			privacy = take_private(l),
			when_cond = l.when_cond,
			when_neg = l.when_neg,
		}
		if n.a != nil {
			cd.type_expr = lower_type(l, n.a)
		}
		if i < len(n.list2) {
			saved_force := l.force_array_lit
			l.force_array_lit = const_prefix_is_compound(l, n.list2[i])
			cd.expr = lower_expr_heaproot(l, n.list2[i])
			l.force_array_lit = saved_force
			// The constant is hoisted to file scope, so references to nested
			// procedures declared earlier in this body must name the hoisted
			// procedures (the local aliases are not in scope there).
			if cd.expr != nil && l.helper.nested_proc_names != nil {
				for from_n, to_n in l.helper.nested_proc_names {
					rewrite_expr_self_refs(cd.expr, from_n, to_n)
				}
			}
			if cd.expr != nil && cd.expr.kind == .Ternary && cd.expr.left != nil {
				if when_cond_parse_time_safe(&l.helper, cd.expr.left) {
					if eval_when_cond(&l.helper, cd.expr.left) {
						cd.expr = cd.expr.right
					} else {
						cd.expr = cd.expr.low
					}
				}
			}
		}
		if cd.expr != nil && !expr_refs_poly_scope(&l.helper, cd.expr) {
			if cv, ok := eval_parser_const_int(&l.helper, cd.expr); ok {
				if l.helper.const_ints == nil {
					l.helper.const_ints = make(map[string]int)
				}
				l.helper.const_ints[cd.name] = cv
			}
		}
		append(&l.helper.nested_consts, cd)
	}
	m := marker(l, int(n.list[0].begin), 1, idx, count)
	// Keep the declared names on the marker: the statement list only holds
	// the marker, so sema's unused-declaration diagnostic needs them here
	// (mirrors the production parser's nested-const markers).
	if count == 1 {
		m.name = n.list[0].text
		m.name_pos = int(n.list[0].begin)
	} else if count > 1 {
		names := arena_slice(string, l, count)
		positions := arena_slice(int, l, count)
		for i in 0 ..< count {
			if i < len(n.list) && n.list[i] != nil {
				names[i] = n.list[i].text
				positions[i] = int(n.list[i].begin)
			}
		}
		m.names = names
		m.name_positions = positions
	}
	return m
}

marker :: proc(l: ^Lower, pos: int, kind: u8, idx: int, count: int) -> ^ast.Stmt {
	s := new_stmt_node(l)
	s.kind = .Block
	s.pos = pos
	s.nested_kind = kind
	s.nested_idx = idx
	s.nested_count = count
	return s
}

empty_marker :: proc(l: ^Lower, pos: int) -> ^ast.Stmt {
	s := new_stmt_node(l)
	s.kind = .Block
	s.pos = pos
	return s
}

// lower_nested_foreign_block processes a foreign block inside a procedure body,
// hoisting its entries into the nested procedure/global lists.
lower_nested_foreign_block :: proc(l: ^Lower, n: ^Node) -> ^ast.Stmt {
	alias := ""
	if n.a != nil && n.a.kind == .Ident && n.a.text != "_" {
		alias = n.a.text
	}
	saved := l.foreign_alias
	l.foreign_alias = alias
	if n.b != nil && n.b.kind == .Block_Stmt {
		for entry in n.b.list {
			if entry == nil {
				continue
			}
			if entry.kind == .Value_Decl {
				lower_foreign_value(l, entry, &l.helper.nested_procs, &l.helper.nested_globals)
			} else if entry.kind == .When_Stmt {
				walk_foreign_when(l, entry, File_When{included = true, consts_included = true}, &l.helper.nested_procs, &l.helper.nested_globals)
			}
		}
	}
	l.foreign_alias = saved
	return empty_marker(l, int(n.begin))
}
