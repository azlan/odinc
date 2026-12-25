// Serialization of checked procedure bodies and checked program tables.
//
// The format is a private on-disk representation of one compiler build (the
// reader never trusts a count: every length is bounds-checked by persist), used
// by the persistent daemon session. Procedure nodes are stored as pools
// (checked.Procedure.stmt_nodes / exprs) with references by pool index, so a
// restored tree owns exactly the same nodes as a checked one.
package checked

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"
import "base:runtime"
import "../ast"
import "../parallel"
import "../persist"
import "../strtab"
import "../types"

// proc_export writes one checked procedure. ast_proc resolves the AST
// default-argument expressions a checked tree borrows; it must be the
// declaration the procedure was checked from. Returns false when the
// procedure cannot be represented faithfully (the caller then falls back).
proc_export :: proc(w: ^persist.Writer, p: ^Procedure, ast_proc: ^ast.Proc, file: ^ast.File = nil, ix: ^Ast_Proc_Index = nil) -> bool {
	persist.put_str(w, p.name)
	persist.put_bool(w, p.from_interface)
	persist.put_u8(w, u8(p.deferred_kind))
	persist.put_str(w, p.deferred_name)
	persist.put_int(w, p.deferred_proc)
	persist.put_u8(w, u8(p.futex))
	persist.put_int(w, p.futex_parameter)
	persist.put_u8(w, u8(p.synchronizes))
	persist.put_bool(w, p.synchronizes_shared)
	persist.put_int(w, p.return_type)

	persist.put_u32(w, u32(len(p.returns)))
	for &r in p.returns {
		persist.put_int(w, r.type)
		persist.put_str(w, r.name)
		persist.put_int(w, r.local)
		persist.put_bool(w, r.default_expr != nil)
		if r.default_expr != nil {
			pos := r.default_expr.pos
			ok := false
			cands := [3]^ast.Proc{ast_proc, find_ast_proc_by_name(file, ix, p.name), find_template_ast_proc(file, ix, p.name)}
			for apd in cands {
				if apd == nil {
					continue
				}
				for rp in apd.returns {
					if rp.default_expr == r.default_expr {
						ok = true
					}
				}
			}
			if !ok {
				return false
			}
			persist.put_str(w, r.name)
			persist.put_int(w, pos)
		}
	}
	persist.put_int(w, p.param_count)
	persist.put_bool(w, p.is_foreign)
	persist.put_bool(w, p.is_variadic)
	persist.put_bool(w, p.is_never)
	persist.put_bool(w, p.optional_ok)
	persist.put_bool(w, p.is_stub)
	persist.put_bool(w, p.is_builtin_wrapper)
	persist.put_bool(w, p.is_init)
	persist.put_bool(w, p.is_fini)
	persist.put_bool(w, p.is_global_init)
	persist.put_bool(w, p.is_disabled)
	persist.put_bool(w, p.is_export)
	persist.put_str(w, p.export_name)
	persist.put_bool(w, p.has_context)
	persist.put_int(w, p.variadic_index)
	persist.put_int(w, p.variadic_elem)

	// Defaults are parallel to the leading parameter locals; each non-nil one
	// is stored as the index of its owning AST parameter (matched by
	// expression identity, not just by name).
	persist.put_u32(w, u32(len(p.defaults)))
	for i in 0 ..< len(p.defaults) {
		if p.defaults[i] == nil {
			persist.put_bool(w, false)
			continue
		}
		_, ai := resolve_default_ast(ast_proc, file, ix, p.name, p.locals[i].name, p.defaults[i])
		if ai < 0 {
			return false
		}
		persist.put_bool(w, true)
		persist.put_str(w, p.locals[i].name)
		persist.put_int(w, ai)
		persist.put_int(w, p.defaults[i].pos)
	}
	persist.put_u32(w, u32(len(p.default_values)))
	for &d in p.default_values {
		persist.put_bool(w, d.has)
		persist.put_bool(w, d.is_nil)
		persist.put_bool(w, d.is_caller_loc)
		persist.put_bool(w, d.is_context)
		persist.put_str(w, d.context_path)
		persist.put_bool(w, d.is_zero)
		put_iconst(w, d.value)
	}
	persist.put_int(w, p.context_local)
	persist.put_str(w, p.foreign_link_name)
	persist.put_bool(w, p.is_asm)
	persist.put_bool(w, p.is_naked)
	persist.put_bool(w, p.no_bounds_check)
	persist.put_bool(w, p.force_inline)
	persist.put_bool(w, p.force_no_inline)
	persist.put_str(w, p.asm_body)
	persist.put_u32(w, u32(len(p.asm_ins)))
	for &m in p.asm_ins {
		put_asm_map(w, m)
	}
	persist.put_u32(w, u32(len(p.asm_outs)))
	for &m in p.asm_outs {
		put_asm_map(w, m)
	}
	persist.put_u32(w, u32(len(p.asm_clobbers)))
	for s in p.asm_clobbers {
		persist.put_str(w, s)
	}
	persist.put_bool(w, p.asm_align_stack)
	persist.put_u32(w, u32(len(p.target_features)))
	for s in p.target_features {
		persist.put_str(w, s)
	}
	persist.put_u32(w, u32(len(p.asm_consts)))
	for &ac in p.asm_consts {
		persist.put_str(w, ac.name)
		persist.put_i64(w, ac.value)
	}
	persist.put_u32(w, u32(len(p.asm_call_targets)))
	for &at in p.asm_call_targets {
		persist.put_str(w, at.name)
		persist.put_int(w, at.proc_index)
	}

	persist.put_u32(w, u32(len(p.locals)))
	for &l in p.locals {
		put_local(w, l)
	}
	persist.put_u32(w, u32(len(p.static_globals)))
	{
		sg_keys := sorted_keys(p.static_globals)
		defer delete(sg_keys)
		for k in sg_keys {
			persist.put_int(w, k)
			persist.put_int(w, p.static_globals[k])
		}
	}
	persist.put_int(w, p.body_local_base)

	// Reference pools. Every statement and expression of a procedure is owned
	// by one of the two pools, so references are stored as pool indices.
	// Synthesized procedures (builtin wrappers) can carry root statements
	// that were never registered in the pools: close over everything
	// reachable from the roots so such nodes still get a pool slot
	// (appended after the pooled nodes, whose indices are unchanged). A nil
	// root cannot be restored faithfully, so refuse the procedure.
	expr_index := make(map[^Expr]int, len(p.exprs))
	defer delete(expr_index)
	for e, i in p.exprs {
		expr_index[e] = i
	}
	stmt_index := make(map[^Stmt]int, len(p.stmt_nodes))
	defer delete(stmt_index)
	for s, i in p.stmt_nodes {
		stmt_index[s] = i
	}
	extra_exprs: [dynamic]^Expr
	defer delete(extra_exprs)
	extra_stmts: [dynamic]^Stmt
	defer delete(extra_stmts)
	n_pooled_exprs := len(p.exprs)
	n_pooled_stmts := len(p.stmt_nodes)
	for s in p.stmts {
		if s == nil {
			return false
		}
		pool_add_stmt(s, &stmt_index, n_pooled_stmts, &extra_stmts)
	}
	progress := true
	for progress {
		n0 := len(extra_stmts)
		e0 := len(extra_exprs)
		for s in p.stmts {
			pool_close_stmt(s, &expr_index, n_pooled_exprs, &extra_exprs, &stmt_index, n_pooled_stmts, &extra_stmts)
		}
		for s in p.stmt_nodes {
			pool_close_stmt(s, &expr_index, n_pooled_exprs, &extra_exprs, &stmt_index, n_pooled_stmts, &extra_stmts)
		}
		for i in 0 ..< len(extra_stmts) {
			pool_close_stmt(extra_stmts[i], &expr_index, n_pooled_exprs, &extra_exprs, &stmt_index, n_pooled_stmts, &extra_stmts)
		}
		for e in p.exprs {
			pool_close_expr(e, &expr_index, n_pooled_exprs, &extra_exprs)
		}
		for i in 0 ..< len(extra_exprs) {
			pool_close_expr(extra_exprs[i], &expr_index, n_pooled_exprs, &extra_exprs)
		}
		progress = len(extra_stmts) != n0 || len(extra_exprs) != e0
	}
	persist.put_u32(w, u32(len(p.stmts)))
	for s in p.stmts {
		put_stmt_ref(w, s, stmt_index)
	}
	persist.put_u32(w, u32(len(p.exprs) + len(extra_exprs)))
	for e in p.exprs {
		put_expr(w, e, expr_index, stmt_index)
	}
	for e in extra_exprs {
		put_expr(w, e, expr_index, stmt_index)
	}
	persist.put_u32(w, u32(len(p.stmt_nodes) + len(extra_stmts)))
	for s in p.stmt_nodes {
		put_stmt(w, s, expr_index, stmt_index)
	}
	for s in extra_stmts {
		put_stmt(w, s, expr_index, stmt_index)
	}
	// Checker data the emitter and later call-site checks read back:
	// instantiation substitutions (a default argument expression is checked
	// with them pushed) and #branch_location's file line table.
	persist.put_u32(w, u32(len(p.poly_names)))
	for s in p.poly_names {
		persist.put_str(w, s)
	}
	persist.put_u32(w, u32(len(p.poly_bounds)))
	for t in p.poly_bounds {
		persist.put_int(w, t)
	}
	persist.put_u32(w, u32(len(p.int_poly_names)))
	for s in p.int_poly_names {
		persist.put_str(w, s)
	}
	persist.put_u32(w, u32(len(p.int_poly_values)))
	for v in p.int_poly_values {
		persist.put_int(w, v)
	}
	persist.put_bytes(w, p.branch_file)
	persist.put_u32(w, u32(len(p.branch_line_starts)))
	for s in p.branch_line_starts {
		persist.put_int(w, s)
	}
	return true
}

@(private)
pool_add_expr :: proc(e: ^Expr, index: ^map[^Expr]int, n_pooled: int, extra: ^[dynamic]^Expr) {
	if e == nil || e in index^ {
		return
	}
	index^[e] = n_pooled + len(extra^)
	append(extra, e)
}

@(private)
pool_add_stmt :: proc(s: ^Stmt, index: ^map[^Stmt]int, n_pooled: int, extra: ^[dynamic]^Stmt) {
	if s == nil || s in index^ {
		return
	}
	index^[s] = n_pooled + len(extra^)
	append(extra, s)
}

@(private)
pool_close_expr :: proc(e: ^Expr, expr_index: ^map[^Expr]int, n_pooled_exprs: int, extra_exprs: ^[dynamic]^Expr) {
	if e == nil {
		return
	}
	pool_add_expr(e.left, expr_index, n_pooled_exprs, extra_exprs)
	pool_add_expr(e.right, expr_index, n_pooled_exprs, extra_exprs)
	pool_add_expr(e.low, expr_index, n_pooled_exprs, extra_exprs)
	pool_add_expr(e.high, expr_index, n_pooled_exprs, extra_exprs)
	for a in e.args {
		pool_add_expr(a, expr_index, n_pooled_exprs, extra_exprs)
	}
}

@(private)
pool_close_stmt :: proc(s: ^Stmt, expr_index: ^map[^Expr]int, n_pooled_exprs: int, extra_exprs: ^[dynamic]^Expr, stmt_index: ^map[^Stmt]int, n_pooled_stmts: int, extra_stmts: ^[dynamic]^Stmt) {
	if s == nil {
		return
	}
	pool_add_expr(s.lhs, expr_index, n_pooled_exprs, extra_exprs)
	for e in s.lhs_list {
		pool_add_expr(e, expr_index, n_pooled_exprs, extra_exprs)
	}
	pool_add_expr(s.expr, expr_index, n_pooled_exprs, extra_exprs)
	for e in s.exprs {
		pool_add_expr(e, expr_index, n_pooled_exprs, extra_exprs)
	}
	pool_add_expr(s.cond, expr_index, n_pooled_exprs, extra_exprs)
	pool_add_expr(s.switch_base, expr_index, n_pooled_exprs, extra_exprs)
	for c in s.cases {
		for e in c.values {
			pool_add_expr(e, expr_index, n_pooled_exprs, extra_exprs)
		}
		for b in c.body {
			pool_add_stmt(b, stmt_index, n_pooled_stmts, extra_stmts)
		}
	}
	for b in s.body {
		pool_add_stmt(b, stmt_index, n_pooled_stmts, extra_stmts)
	}
	for b in s.else_body {
		pool_add_stmt(b, stmt_index, n_pooled_stmts, extra_stmts)
	}
	pool_add_stmt(s.init, stmt_index, n_pooled_stmts, extra_stmts)
	pool_add_stmt(s.post, stmt_index, n_pooled_stmts, extra_stmts)
}

// proc_import restores one procedure written by proc_export. ast_proc must be
// the same declaration; borrowed AST pointers are re-attached from it.
proc_import :: proc(r: ^persist.Reader, p: ^Procedure, ast_proc: ^ast.Proc, file: ^ast.File = nil, ix: ^Ast_Proc_Index = nil) -> bool {
	stage := ""
	stage = "name"
	p.name = persist.get_str(r)
	p.from_interface = persist.get_bool(r)
	p.deferred_kind = Deferred_Proc_Kind(persist.get_u8(r))
	p.deferred_name = persist.get_str(r)
	p.deferred_proc = persist.get_int(r)
	p.futex = Futex_Operation(persist.get_u8(r))
	p.futex_parameter = persist.get_int(r)
	p.synchronizes = Atomic_Memory_Order(persist.get_u8(r))
	p.synchronizes_shared = persist.get_bool(r)
	p.return_type = types.ID(persist.get_int(r))
	n_returns := int(persist.get_u32(r))
	if !r.ok {
		return pfail(stage)
	}
	stage = "returns"
	p.returns = make([dynamic]Return_Info, n_returns)
	for i in 0 ..< n_returns {
		p.returns[i].type = types.ID(persist.get_int(r))
		p.returns[i].name = persist.get_str(r)
		p.returns[i].local = persist.get_int(r)
		has_default := persist.get_bool(r)
		if has_default {
			ret_name := persist.get_str(r)
			ret_pos := persist.get_int(r)
			// Same resolution order as parameter defaults: apd mapping,
			// exact procedure name, generic template, with the name and the
			// expression position both required to agree.
			resolved: ^ast.Expr
			cands := [3]^ast.Proc{ast_proc, find_ast_proc_by_name(file, ix, p.name), find_template_ast_proc(file, ix, p.name)}
			for apd in cands {
				if apd == nil {
					continue
				}
				for rp in apd.returns {
					if rp.name != ret_name || rp.default_expr == nil || rp.default_expr.pos != ret_pos {
						continue
					}
					if resolved != nil && resolved != rp.default_expr {
						if serialize_debug {
							fmt.eprintfln("checked import: %q return %d %q pos %d conflict", p.name, i, ret_name, ret_pos)
						}
						return pfail(stage)
					}
					resolved = rp.default_expr
				}
			}
			if resolved == nil {
				if serialize_debug {
					fmt.eprintfln("checked import: %q return %d name %q pos %d unresolved", p.name, i, ret_name, ret_pos)
				}
				return pfail(stage)
			}
			p.returns[i].default_expr = resolved
		}
	}
	p.param_count = persist.get_int(r)
	p.is_foreign = persist.get_bool(r)
	p.is_variadic = persist.get_bool(r)
	p.is_never = persist.get_bool(r)
	p.optional_ok = persist.get_bool(r)
	p.is_stub = persist.get_bool(r)
	p.is_builtin_wrapper = persist.get_bool(r)
	p.is_init = persist.get_bool(r)
	p.is_fini = persist.get_bool(r)
	p.is_global_init = persist.get_bool(r)
	p.is_disabled = persist.get_bool(r)
	p.is_export = persist.get_bool(r)
	p.export_name = persist.get_str(r)
	p.has_context = persist.get_bool(r)
	p.variadic_index = persist.get_int(r)
	p.variadic_elem = types.ID(persist.get_int(r))
	n_defaults := int(persist.get_u32(r))
	if !r.ok || n_defaults < 0 || n_defaults > 1 << 24 {
		return pfail(stage)
	}
	stage = "defaults"
	p.defaults = make([dynamic]^ast.Expr, n_defaults)
	for i in 0 ..< n_defaults {
		has := persist.get_bool(r)
		if !has {
			continue
		}
		local_name := persist.get_str(r)
		ai := persist.get_int(r)
		expr_pos := persist.get_int(r)
		// Resolve the default against the declaration: the apd mapping first,
		// then the exact procedure name (procedures created on demand, or a
		// mapping that points at a compiler-generated nested declaration), then
		// the generic template (specializations). The stored parameter index
		// and expression position must both agree, so a same-named parameter of
		// the wrong declaration cannot be attached.
		resolved: ^ast.Expr
		cands := [3]^ast.Proc{ast_proc, find_ast_proc_by_name(file, ix, p.name), find_template_ast_proc(file, ix, p.name)}
		for apd in cands {
			if apd == nil {
				continue
			}
			found := find_ast_param_for_local(apd, local_name)
			if found != ai || found < 0 || ai >= len(apd.params) {
				continue
			}
			de := apd.params[found].default_expr
			if de == nil || de.pos != expr_pos {
				continue
			}
			if resolved != nil && resolved != de {
				return pfail(stage)
			}
			resolved = de
		}
		if resolved == nil {
			if serialize_debug {
				fmt.eprintfln("checked import: %q default %d local %q: unresolved (ai %d pos %d)", p.name, i, local_name, ai, expr_pos)
			}
			return pfail(stage)
		}
		p.defaults[i] = resolved
	}
	n_dv := int(persist.get_u32(r))
	if !r.ok || n_dv < 0 || n_dv > 1 << 24 {
		return pfail(stage)
	}
	stage = "default_values"
	p.default_values = make([]Default_Value, n_dv)
	for i in 0 ..< n_dv {
		d := &p.default_values[i]
		d.has = persist.get_bool(r)
		d.is_nil = persist.get_bool(r)
		d.is_caller_loc = persist.get_bool(r)
		d.is_context = persist.get_bool(r)
		d.context_path = persist.get_str(r)
		d.is_zero = persist.get_bool(r)
		d.value = get_iconst(r)
	}
	p.context_local = persist.get_int(r)
	p.foreign_link_name = persist.get_str(r)
	p.is_asm = persist.get_bool(r)
	p.is_naked = persist.get_bool(r)
	p.no_bounds_check = persist.get_bool(r)
	p.force_inline = persist.get_bool(r)
	p.force_no_inline = persist.get_bool(r)
	p.asm_body = persist.get_str(r)
	n_ins := int(persist.get_u32(r))
	if !r.ok || n_ins < 0 || n_ins > 1 << 24 {
		return pfail(stage)
	}
	stage = "asm_ins"
	p.asm_ins = make([dynamic]Asm_Map, n_ins)
	for i in 0 ..< n_ins {
		p.asm_ins[i] = get_asm_map(r)
	}
	n_outs := int(persist.get_u32(r))
	if !r.ok || n_outs < 0 || n_outs > 1 << 24 {
		return pfail(stage)
	}
	stage = "asm_outs"
	p.asm_outs = make([dynamic]Asm_Map, n_outs)
	for i in 0 ..< n_outs {
		p.asm_outs[i] = get_asm_map(r)
	}
	n_cl := int(persist.get_u32(r))
	if !r.ok || n_cl < 0 || n_cl > 1 << 24 {
		return pfail(stage)
	}
	stage = "asm_clobbers"
	p.asm_clobbers = make([dynamic]string, n_cl)
	for i in 0 ..< n_cl {
		p.asm_clobbers[i] = persist.get_str(r)
	}
	p.asm_align_stack = persist.get_bool(r)
	n_tf := int(persist.get_u32(r))
	if !r.ok || n_tf < 0 || n_tf > 1 << 24 {
		return pfail(stage)
	}
	stage = "target_features"
	p.target_features = make([dynamic]string, n_tf)
	for i in 0 ..< n_tf {
		p.target_features[i] = persist.get_str(r)
	}
	n_ac := int(persist.get_u32(r))
	if !r.ok || n_ac < 0 || n_ac > 1 << 24 {
		return pfail(stage)
	}
	stage = "asm_consts"
	p.asm_consts = make([dynamic]Asm_Const, n_ac)
	for i in 0 ..< n_ac {
		p.asm_consts[i].name = persist.get_str(r)
		p.asm_consts[i].value = persist.get_i64(r)
	}
	n_at := int(persist.get_u32(r))
	if !r.ok || n_at < 0 || n_at > 1 << 24 {
		return pfail(stage)
	}
	stage = "asm_call_targets"
	p.asm_call_targets = make([dynamic]Asm_Call_Target, n_at)
	for i in 0 ..< n_at {
		p.asm_call_targets[i].name = persist.get_str(r)
		p.asm_call_targets[i].proc_index = persist.get_int(r)
	}

	n_locals := int(persist.get_u32(r))
	if !r.ok || n_locals < 0 || n_locals > 1 << 24 {
		return pfail(stage)
	}
	stage = "locals"
	p.locals = make([dynamic]Local, n_locals)
	for i in 0 ..< n_locals {
		p.locals[i] = get_local(r)
	}
	n_sg := int(persist.get_u32(r))
	if !r.ok || n_sg < 0 || n_sg > 1 << 24 {
		return pfail(stage)
	}
	if n_sg > 0 {
	stage = "static_globals"
		p.static_globals = make(map[int]int, n_sg)
		for _ in 0 ..< n_sg {
			k := persist.get_int(r)
			v := persist.get_int(r)
			p.static_globals[k] = v
		}
	}
	p.body_local_base = persist.get_int(r)

	// Read the pools into existence first, then fill them: references may
	// point forward.
	n_stmts := int(persist.get_u32(r))
	if !r.ok || n_stmts < 0 || n_stmts > 1 << 24 {
		return pfail(stage)
	}
	stage = "stmts"
	p.stmts = make([dynamic]^Stmt, n_stmts)
	stmt_roots := make([]int, n_stmts)
	defer delete(stmt_roots)
	for i in 0 ..< n_stmts {
		stmt_roots[i] = persist.get_int(r)
	}
	n_exprs := int(persist.get_u32(r))
	if !r.ok || n_exprs < 0 || n_exprs > 1 << 24 {
		return pfail(stage)
	}
	stage = "exprs"
	p.exprs = make([dynamic]^Expr, n_exprs)
	for i in 0 ..< n_exprs {
		e := new(Expr)
		p.exprs[i] = e
	}
	for i in 0 ..< n_exprs {
		get_expr(r, p.exprs[i], p.exprs[:])
		if !r.ok {
			return pfail(stage)
		}
	}
	n_nodes := int(persist.get_u32(r))
	if !r.ok || n_nodes < 0 || n_nodes > 1 << 24 {
		return pfail(stage)
	}
	stage = "stmt_nodes"
	p.stmt_nodes = make([dynamic]^Stmt, n_nodes)
	for i in 0 ..< n_nodes {
		s := new(Stmt)
		p.stmt_nodes[i] = s
	}
	for i in 0 ..< n_nodes {
		get_stmt(r, p.stmt_nodes[i], p.exprs[:], p.stmt_nodes[:])
		if !r.ok {
			if serialize_debug {
				fmt.eprintfln("checked import: stmt %d of %d failed (off %d len %d kind %v)", i, n_nodes, r.off, len(r.data), p.stmt_nodes[i].kind)
			}
			return pfail(stage)
		}
	}
	for i in 0 ..< n_stmts {
		idx := stmt_roots[i]
		if idx < 0 || idx >= n_nodes {
			return pfail(stage)
		}
		p.stmts[i] = p.stmt_nodes[idx]
	}
	n_pn := int(persist.get_u32(r))
	if !r.ok || n_pn < 0 || n_pn > 1 << 24 {
		return pfail(stage)
	}
	stage = "poly_names"
	p.poly_names = make([]string, n_pn)
	for i in 0 ..< n_pn {
		p.poly_names[i] = persist.get_str(r)
	}
	n_pb := int(persist.get_u32(r))
	if !r.ok || n_pb < 0 || n_pb > 1 << 24 {
		return pfail(stage)
	}
	stage = "poly_bounds"
	p.poly_bounds = make([]types.ID, n_pb)
	for i in 0 ..< n_pb {
		p.poly_bounds[i] = types.ID(persist.get_int(r))
	}
	n_ipn := int(persist.get_u32(r))
	if !r.ok || n_ipn < 0 || n_ipn > 1 << 24 {
		return pfail(stage)
	}
	stage = "int_poly_names"
	p.int_poly_names = make([]string, n_ipn)
	for i in 0 ..< n_ipn {
		p.int_poly_names[i] = persist.get_str(r)
	}
	n_ipv := int(persist.get_u32(r))
	if !r.ok || n_ipv < 0 || n_ipv > 1 << 24 {
		return pfail(stage)
	}
	stage = "int_poly_values"
	p.int_poly_values = make([]int, n_ipv)
	for i in 0 ..< n_ipv {
		p.int_poly_values[i] = persist.get_int(r)
	}
	stage = "branch_file"
	p.branch_file = persist.get_bytes(r)
	n_bls := int(persist.get_u32(r))
	if !r.ok || n_bls < 0 || n_bls > 1 << 24 {
		return pfail(stage)
	}
	stage = "branch_line_starts"
	p.branch_line_starts = make([]int, n_bls)
	for i in 0 ..< n_bls {
		p.branch_line_starts[i] = persist.get_int(r)
	}
	if !r.ok {
		if serialize_debug {
			fmt.eprintfln("checked import: reader failed at stage %s (off %d len %d; stmts %d exprs %d nodes %d)", stage, r.off, len(r.data), n_stmts, n_exprs, n_nodes)
		}
		return false
	}
	return true
}

// serialize_debug makes a refused procedure import explain itself. The driver
// sets it from ODINC_DEBUG_SESSION; it never affects behavior.
serialize_debug: bool

@(private)
pcheck :: proc(r: ^persist.Reader, label: string) -> bool {
	if !r.ok {
		if serialize_debug { fmt.eprintfln("checked import: program failed at %s (off %d len %d)", label, r.off, len(r.data)) }
		return false
	}
	return true
}

@(private)
pfail :: proc(stage: string) -> bool {
	if serialize_debug {
		fmt.eprintfln("checked import: procedure failed at %s", stage)
	}
	return false
}

// resolve_default_ast finds the AST parameter a checked default belongs to:
// the stored apd mapping first, then the exact procedure name, then the
// generic template. The mapping can point at a compiler-generated nested
// declaration, so the name-based candidates are not optional.
@(private)
resolve_default_ast :: proc(ast_proc: ^ast.Proc, file: ^ast.File, ix: ^Ast_Proc_Index, proc_name: string, local_name: string, expr: ^ast.Expr) -> (apd: ^ast.Proc, ai: int) {
	cands := [3]^ast.Proc{ast_proc, find_ast_proc_by_name(file, ix, proc_name), find_template_ast_proc(file, ix, proc_name)}
	for a in cands {
		if a == nil {
			continue
		}
		i := find_ast_param_for_local(a, local_name)
		// The index must name the parameter that OWNS the borrowed
		// expression: an unrelated candidate may have a same-named
		// parameter at a different index, and the importer requires the
		// index and the position to agree on one candidate.
		if i >= 0 && i < len(a.params) && a.params[i].default_expr == expr {
			return a, i
		}
	}
	return nil, -1
}

@(private)
find_ast_param_for_local :: proc(ap: ^ast.Proc, local_name: string) -> int {
	for p, i in ap.params {
		if p.name == local_name {
			return i
		}
		if len(p.name) > 1 && p.name[0] == '$' && p.name[1:] == local_name {
			return i
		}
	}
	return -1
}

@(private)
put_asm_map :: proc(w: ^persist.Writer, m: Asm_Map) {
	persist.put_str(w, m.name)
	persist.put_str(w, m.reg)
	persist.put_str(w, m.pair)
	persist.put_bool(w, m.is_scratch)
	persist.put_int(w, m.view_type)
}

@(private)
get_asm_map :: proc(r: ^persist.Reader) -> Asm_Map {
	m: Asm_Map
	m.name = persist.get_str(r)
	m.reg = persist.get_str(r)
	m.pair = persist.get_str(r)
	m.is_scratch = persist.get_bool(r)
	m.view_type = types.ID(persist.get_int(r))
	return m
}

@(private)
put_local :: proc(w: ^persist.Writer, l: Local) {
	persist.put_bool(w, l.is_ref)
	persist.put_bool(w, l.immutable)
	persist.put_bool(w, l.by_ptr)
	persist.put_bool(w, l.is_static)
	persist.put_bool(w, l.is_soa_for_ref)
	persist.put_int(w, l.soa_for_base)
	persist.put_int(w, l.soa_for_idx)
	persist.put_int(w, l.soa_for_type)
	persist.put_bool(w, l.any_int)
	persist.put_bool(w, l.has_const_int)
	persist.put_i64(w, l.const_int_value)
	persist.put_str(w, l.name)
	persist.put_int(w, l.type)
	persist.put_int(w, l.pos)
}

// Fixed-width prefix of a Local record (see get_expr for the block trick).
@(private)
Local_Head :: struct #packed {
	is_ref:          bool,
	immutable:       bool,
	by_ptr:          bool,
	is_static:       bool,
	is_soa_for_ref:  bool,
	soa_for_base:    i64,
	soa_for_idx:     i64,
	soa_for_type:    i64,
	any_int:         bool,
	has_const_int:   bool,
	const_int_value: i64,
}

#assert(size_of(Local_Head) == 1 + 1 + 1 + 1 + 1 + 8 + 8 + 8 + 1 + 1 + 8)

get_local :: proc(r: ^persist.Reader) -> Local {
	l: Local
	head_bytes := persist.get_block(r, size_of(Local_Head))
	if head_bytes == nil {
		return l
	}
	head := (^Local_Head)(raw_data(head_bytes))
	l.is_ref = head.is_ref
	l.immutable = head.immutable
	l.by_ptr = head.by_ptr
	l.is_static = head.is_static
	l.is_soa_for_ref = head.is_soa_for_ref
	l.soa_for_base = int(head.soa_for_base)
	l.soa_for_idx = int(head.soa_for_idx)
	l.soa_for_type = types.ID(head.soa_for_type)
	l.any_int = head.any_int
	l.has_const_int = head.has_const_int
	l.const_int_value = head.const_int_value
	l.name = persist.get_str(r)
	l.type = types.ID(persist.get_int(r))
	l.pos = persist.get_int(r)
	return l
}

@(private)
put_iconst :: proc(w: ^persist.Writer, v: types.Interface_Const_Value) {
	persist.put_int(w, v.type)
	persist.put_u64(w, v.int_value)
	persist.put_u64(w, v.int_hi)
	persist.put_bool(w, v.int_wide)
	persist.put_bool(w, v.bool_value)
	persist.put_f64(w, v.float_value)
	persist.put_f64(w, v.imag_value)
	persist.put_f64(w, v.j_value)
	persist.put_f64(w, v.k_value)
	persist.put_bytes(w, v.string_bytes)
	persist.put_bytes(w, v.bytes)
}

@(private)
get_iconst :: proc(r: ^persist.Reader) -> types.Interface_Const_Value {
	v: types.Interface_Const_Value
	v.type = types.ID(persist.get_int(r))
	v.int_value = persist.get_u64(r)
	v.int_hi = persist.get_u64(r)
	v.int_wide = persist.get_bool(r)
	v.bool_value = persist.get_bool(r)
	v.float_value = persist.get_f64(r)
	v.imag_value = persist.get_f64(r)
	v.j_value = persist.get_f64(r)
	v.k_value = persist.get_f64(r)
	v.string_bytes = persist.get_bytes(r)
	v.bytes = persist.get_bytes(r)
	return v
}

@(private)
put_expr_ref :: proc(w: ^persist.Writer, e: ^Expr, index: map[^Expr]int) {
	if e == nil {
		persist.put_int(w, -1)
		return
	}
	persist.put_int(w, index[e])
}

@(private)
put_stmt_ref :: proc(w: ^persist.Writer, s: ^Stmt, index: map[^Stmt]int) {
	if s == nil {
		persist.put_int(w, -1)
		return
	}
	persist.put_int(w, index[s])
}

@(private)
put_expr_list :: proc(w: ^persist.Writer, list: []^Expr, index: map[^Expr]int) {
	persist.put_u32(w, u32(len(list)))
	for e in list {
		put_expr_ref(w, e, index)
	}
}

@(private)
put_stmt_list :: proc(w: ^persist.Writer, list: []^Stmt, index: map[^Stmt]int) {
	persist.put_u32(w, u32(len(list)))
	for s in list {
		put_stmt_ref(w, s, index)
	}
}

@(private)
get_expr_ref :: proc(r: ^persist.Reader, pool: []^Expr) -> ^Expr {
	i := persist.get_int(r)
	if i < 0 {
		return nil
	}
	if i >= len(pool) {
		r.ok = false
		return nil
	}
	return pool[i]
}

@(private)
get_stmt_ref :: proc(r: ^persist.Reader, pool: []^Stmt) -> ^Stmt {
	i := persist.get_int(r)
	if i < 0 {
		return nil
	}
	if i >= len(pool) {
		r.ok = false
		return nil
	}
	return pool[i]
}

@(private)
put_expr :: proc(w: ^persist.Writer, e: ^Expr, expr_index: map[^Expr]int, stmt_index: map[^Stmt]int) {
	persist.put_u32(w, u32(e.kind))
	persist.put_int(w, e.type)
	persist.put_int(w, e.pos)
	persist.put_int(w, e.callee)
	persist.put_u64(w, e.int_value)
	persist.put_u64(w, e.int_hi)
	persist.put_bool(w, e.int_wide)
	persist.put_f64(w, e.float_value)
	persist.put_u64(w, e.float_bits)
	persist.put_u8(w, e.float_ndigits)
	persist.put_bool(w, e.bool_value)
	persist.put_bytes(w, e.string_bytes)
	persist.put_str(w, e.loc_proc)
	persist.put_str(w, e.label)
	persist.put_int(w, e.local)
	persist.put_int(w, e.global)
	persist.put_int(w, e.field_offset)
	persist.put_u16(w, e.bit_offset)
	persist.put_u16(w, e.bit_width)
	persist.put_int(w, e.or_index)
	persist.put_bool(w, e.is_soa_column)
	persist.put_bool(w, e.single_optional)
	persist.put_bool(w, e.is_load_result)
	persist.put_bool(w, e.dyn_ti)
	persist.put_bool(w, e.untyped_bool)
	persist.put_bool(w, e.is_branch_location)
	persist.put_bool(w, e.is_union_tag)
	persist.put_bool(w, e.disabled_call)
	persist.put_u32(w, u32(e.unary_op))
	persist.put_u32(w, u32(e.binary_op))
	put_expr_ref(w, e.left, expr_index)
	put_expr_ref(w, e.right, expr_index)
	put_expr_ref(w, e.low, expr_index)
	put_expr_ref(w, e.high, expr_index)
	put_expr_list(w, e.args, expr_index)
	persist.put_pod_slice(w, e.indices)
	persist.put_pod_slice(w, e.arg_order)
}

// The fixed-width scalar runs of an Expr record are read as one block and
// decoded through a #packed mirror of the wire layout: the direct backend does
// not inline the persist getters, so a field-by-field read costs a call per
// field and dominates a session import. The mirror must match put_expr's field
// order and widths exactly (asserted at compile time); put_expr is unchanged,
// so the format is identical.
@(private)
Expr_Head :: struct #packed {
	kind:          u32,
	type:          i64,
	pos:           i64,
	callee:        i64,
	int_value:     u64,
	int_hi:        u64,
	int_wide:      bool,
	float_value:   f64,
	float_bits:    u64,
	float_ndigits: u8,
	bool_value:    bool,
}

@(private)
Expr_Tail :: struct #packed {
	local:               i64,
	global:              i64,
	field_offset:        i64,
	bit_offset:          u16,
	bit_width:           u16,
	or_index:            i64,
	is_soa_column:       bool,
	single_optional:     bool,
	is_load_result:      bool,
	dyn_ti:              bool,
	untyped_bool:        bool,
	is_branch_location:  bool,
	is_union_tag:        bool,
	disabled_call:       bool,
	unary_op:            u32,
	binary_op:           u32,
}

#assert(size_of(Expr_Head) == 4 + 8 + 8 + 8 + 8 + 8 + 1 + 8 + 8 + 1 + 1)
#assert(size_of(Expr_Tail) == 8 + 8 + 8 + 2 + 2 + 8 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 4 + 4)

@(private)
get_expr :: proc(r: ^persist.Reader, e: ^Expr, expr_pool: []^Expr) {
	head_bytes := persist.get_block(r, size_of(Expr_Head))
	if head_bytes == nil {
		return
	}
	head := (^Expr_Head)(raw_data(head_bytes))
	e.kind = Expr_Kind(head.kind)
	e.type = types.ID(head.type)
	e.pos = int(head.pos)
	e.callee = int(head.callee)
	e.int_value = head.int_value
	e.int_hi = head.int_hi
	e.int_wide = head.int_wide
	e.float_value = head.float_value
	e.float_bits = head.float_bits
	e.float_ndigits = head.float_ndigits
	e.bool_value = head.bool_value
	e.string_bytes = persist.get_bytes(r)
	e.loc_proc = persist.get_str(r)
	e.label = persist.get_str(r)
	tail_bytes := persist.get_block(r, size_of(Expr_Tail))
	if tail_bytes == nil {
		return
	}
	tail := (^Expr_Tail)(raw_data(tail_bytes))
	e.local = int(tail.local)
	e.global = int(tail.global)
	e.field_offset = int(tail.field_offset)
	e.bit_offset = tail.bit_offset
	e.bit_width = tail.bit_width
	e.or_index = int(tail.or_index)
	e.is_soa_column = tail.is_soa_column
	e.single_optional = tail.single_optional
	e.is_load_result = tail.is_load_result
	e.dyn_ti = tail.dyn_ti
	e.untyped_bool = tail.untyped_bool
	e.is_branch_location = tail.is_branch_location
	e.is_union_tag = tail.is_union_tag
	e.disabled_call = tail.disabled_call
	e.unary_op = Unary_Op(tail.unary_op)
	e.binary_op = Binary_Op(tail.binary_op)
	e.left = get_expr_ref(r, expr_pool)
	e.right = get_expr_ref(r, expr_pool)
	e.low = get_expr_ref(r, expr_pool)
	e.high = get_expr_ref(r, expr_pool)
	n_args := int(persist.get_u32(r))
	if !r.ok || n_args < 0 || n_args > 1 << 24 {
		r.ok = false
		return
	}
	if n_args > 0 {
		e.args = make([]^Expr, n_args)
		for i in 0 ..< n_args {
			e.args[i] = get_expr_ref(r, expr_pool)
		}
	}
	persist_slice := persist.get_pod_slice(r, int)
	if !r.ok {
		return
	}
	e.indices = persist_slice
	e.arg_order = persist.get_pod_slice(r, int)
}

@(private)
put_stmt :: proc(w: ^persist.Writer, s: ^Stmt, expr_index: map[^Expr]int, stmt_index: map[^Stmt]int) {
	persist.put_u32(w, u32(s.kind))
	persist.put_int(w, s.pos)
	persist.put_bool(w, s.no_bounds_check)
	persist.put_bool(w, s.no_defer_scope)
	persist.put_int(w, s.local)
	persist.put_pod_slice(w, s.locals)
	put_expr_ref(w, s.lhs, expr_index)
	put_expr_list(w, s.lhs_list, expr_index)
	persist.put_u32(w, u32(s.assign_op))
	put_expr_ref(w, s.expr, expr_index)
	put_expr_list(w, s.exprs, expr_index)
	put_expr_ref(w, s.cond, expr_index)
	put_stmt_list(w, s.body, stmt_index)
	put_stmt_list(w, s.else_body, stmt_index)
	put_stmt_ref(w, s.init, stmt_index)
	put_stmt_ref(w, s.post, stmt_index)
	put_expr_ref(w, s.switch_base, expr_index)
	persist.put_str(w, s.label)
	persist.put_bool(w, s.iter_ref)
	persist.put_bool(w, s.key_ref)
	persist.put_bool(w, s.reverse)
	persist.put_int(w, s.key_local)
	persist.put_int(w, s.value_local)
	persist.put_bool(w, s.is_type_switch)
	persist.put_int(w, s.or_err_index)
	persist.put_u8(w, s.or_action)
	persist.put_str(w, s.or_label)
	persist.put_u32(w, u32(len(s.cases)))
	for &c in s.cases {
		put_expr_list(w, c.values, expr_index)
		put_stmt_list(w, c.body, stmt_index)
		persist.put_int(w, c.pos)
		persist.put_bool(w, c.is_default)
		persist.put_int(w, c.bound_local)
		persist.put_int(w, c.bound_type)
		persist.put_bool(w, c.bound_ref)
		persist.put_bool(w, c.has_fallthrough)
	}
}

// The fixed-width scalar runs of a Stmt record, read as one block (see
// Expr_Head: the mirror must match put_stmt's order and widths exactly).
@(private)
Stmt_Head :: struct #packed {
	kind:            u32,
	pos:             i64,
	no_bounds_check: bool,
	no_defer_scope:  bool,
	local:           i64,
}

@(private)
Stmt_Tail :: struct #packed {
	iter_ref:       bool,
	key_ref:        bool,
	reverse:        bool,
	key_local:      i64,
	value_local:    i64,
	is_type_switch: bool,
	or_err_index:   i64,
	or_action:      u8,
}

#assert(size_of(Stmt_Head) == 4 + 8 + 1 + 1 + 8)
#assert(size_of(Stmt_Tail) == 1 + 1 + 1 + 8 + 8 + 1 + 8 + 1)

@(private)
get_stmt :: proc(r: ^persist.Reader, s: ^Stmt, expr_pool: []^Expr, stmt_pool: []^Stmt) {
	head_bytes := persist.get_block(r, size_of(Stmt_Head))
	if head_bytes == nil {
		return
	}
	head := (^Stmt_Head)(raw_data(head_bytes))
	s.kind = Stmt_Kind(head.kind)
	s.pos = int(head.pos)
	s.no_bounds_check = head.no_bounds_check
	s.no_defer_scope = head.no_defer_scope
	s.local = int(head.local)
	s.locals = persist.get_pod_slice(r, int)
	s.lhs = get_expr_ref(r, expr_pool)
	n_lhs := int(persist.get_u32(r))
	if !r.ok || n_lhs < 0 || n_lhs > 1 << 24 {
		r.ok = false
		return
	}
	if n_lhs > 0 {
		s.lhs_list = make([]^Expr, n_lhs)
		for i in 0 ..< n_lhs {
			s.lhs_list[i] = get_expr_ref(r, expr_pool)
		}
	}
	s.assign_op = Assign_Op(persist.get_u32(r))
	s.expr = get_expr_ref(r, expr_pool)
	n_exprs := int(persist.get_u32(r))
	if !r.ok || n_exprs < 0 || n_exprs > 1 << 24 {
		r.ok = false
		return
	}
	if n_exprs > 0 {
		s.exprs = make([]^Expr, n_exprs)
		for i in 0 ..< n_exprs {
			s.exprs[i] = get_expr_ref(r, expr_pool)
		}
	}
	s.cond = get_expr_ref(r, expr_pool)
	s.body = get_stmt_slice(r, stmt_pool)
	s.else_body = get_stmt_slice(r, stmt_pool)
	s.init = get_stmt_ref(r, stmt_pool)
	s.post = get_stmt_ref(r, stmt_pool)
	s.switch_base = get_expr_ref(r, expr_pool)
	s.label = persist.get_str(r)
	tail_bytes := persist.get_block(r, size_of(Stmt_Tail))
	if tail_bytes == nil {
		return
	}
	tail := (^Stmt_Tail)(raw_data(tail_bytes))
	s.iter_ref = tail.iter_ref
	s.key_ref = tail.key_ref
	s.reverse = tail.reverse
	s.key_local = int(tail.key_local)
	s.value_local = int(tail.value_local)
	s.is_type_switch = tail.is_type_switch
	s.or_err_index = int(tail.or_err_index)
	s.or_action = tail.or_action
	s.or_label = persist.get_str(r)
	n_cases := int(persist.get_u32(r))
	if !r.ok || n_cases < 0 || n_cases > 1 << 24 {
		r.ok = false
		return
	}
	if n_cases > 0 {
		s.cases = make([]Switch_Case, n_cases)
		for i in 0 ..< n_cases {
			c := &s.cases[i]
			nv := int(persist.get_u32(r))
			if !r.ok || nv < 0 || nv > 1 << 24 {
				r.ok = false
				return
			}
			if nv > 0 {
				c.values = make([]^Expr, nv)
				for j in 0 ..< nv {
					c.values[j] = get_expr_ref(r, expr_pool)
				}
			}
			c.body = get_stmt_slice(r, stmt_pool)
			c.pos = persist.get_int(r)
			c.is_default = persist.get_bool(r)
			c.bound_local = persist.get_int(r)
			c.bound_type = types.ID(persist.get_int(r))
			c.bound_ref = persist.get_bool(r)
			c.has_fallthrough = persist.get_bool(r)
		}
	}
}

@(private)
get_stmt_slice :: proc(r: ^persist.Reader, pool: []^Stmt) -> []^Stmt {
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return nil
	}
	if n == 0 {
		return nil
	}
	out := make([]^Stmt, n)
	for i in 0 ..< n {
		out[i] = get_stmt_ref(r, pool)
	}
	return out
}

// resolve_ast_procs maps every checked procedure to its AST declaration: the
// stored apd mapping first, then - for generic specializations, which have no
// apd of their own - the template declaration their name is derived from. A
// borrowed default-expression pointer can only be re-attached when this
// mapping exists, and proc_export refuses otherwise.
@(private)
resolve_ast_procs :: proc(p: ^Program, file: ^ast.File, proc_index_of_apd: []int, ix: ^Ast_Proc_Index = nil) -> []^ast.Proc {
	return resolve_ast_procs_count(p, len(p.procs), file, proc_index_of_apd, ix)
}

@(private)
resolve_ast_procs_count :: proc(p: ^Program, n_procs: int, file: ^ast.File, proc_index_of_apd: []int, ix: ^Ast_Proc_Index = nil) -> []^ast.Proc {
	ast_procs := make([]^ast.Proc, n_procs)
	if file != nil {
		for pi, apd_idx in proc_index_of_apd {
			if pi >= 0 && pi < n_procs && apd_idx >= 0 && apd_idx < len(file.procs) {
				ast_procs[pi] = &file.procs[apd_idx]
			}
		}
	}
	for i in 0 ..< n_procs {
		if ast_procs[i] != nil {
			continue
		}
		name := p.procs[i].name if i < len(p.procs) else ""
		ast_procs[i] = find_template_ast_proc(file, ix, name)
	}
	return ast_procs
}

// Ast_Proc_Index answers the by-name AST declaration lookups procedure records
// perform. A linear scan per procedure makes a whole-program import quadratic
// in the declaration count (OLS: 5977 procedures against ~2000 declarations);
// the index is built once per program import/export instead.
@(private)
Ast_Proc_Index :: struct {
	// First declaration with a name (the scan returns the first match).
	first: map[string]int,
	// The only declaration with a name when exactly one exists: the
	// template lookup rejects a name with no or several declarations.
	sole: map[string]int,
}

@(private)
ast_proc_index_make :: proc(file: ^ast.File) -> Ast_Proc_Index {
	ix: Ast_Proc_Index
	if file == nil {
		return ix
	}
	ix.first = make(map[string]int, len(file.procs))
	ix.sole = make(map[string]int, len(file.procs))
	for &p, i in file.procs {
		if _, ok := ix.first[p.name]; ok {
			ix.sole[p.name] = -1
		} else {
			ix.first[p.name] = i
			ix.sole[p.name] = i
		}
	}
	return ix
}

@(private)
ast_proc_index_destroy :: proc(ix: ^Ast_Proc_Index) {
	delete(ix.first)
	delete(ix.sole)
	ix^ = {}
}

@(private)
find_ast_proc_by_name :: proc(file: ^ast.File, ix: ^Ast_Proc_Index, name: string) -> ^ast.Proc {
	if file == nil || name == "" {
		return nil
	}
	if ix != nil {
		if i, ok := ix.first[name]; ok && i < len(file.procs) {
			return &file.procs[i]
		}
		return nil
	}
	for &p in file.procs {
		if p.name == name {
			return &p
		}
	}
	return nil
}

// find_template_ast_proc resolves the generic template of a specialization
// named "<template>$<serial>". Only a generic declaration is accepted as the
// template, so a file-scoped "$fileN" procedure is never mistaken for one.
@(private)
find_template_ast_proc :: proc(file: ^ast.File, ix: ^Ast_Proc_Index, name: string) -> ^ast.Proc {
	if file == nil || name == "" {
		return nil
	}
	digits := 0
	for i := len(name) - 1; i >= 0 && name[i] >= '0' && name[i] <= '9'; i -= 1 {
		digits += 1
	}
	if digits == 0 || digits >= len(name) || name[len(name) - digits - 1] != '$' {
		return nil
	}
	base := name[:len(name) - digits - 1]
	if ix == nil {
		found: ^ast.Proc
		for &pr in file.procs {
			if pr.name != base {
				continue
			}
			if len(pr.poly_names) == 0 || found != nil {
				return nil
			}
			found = &pr
		}
		return found
	}
	i, ok := ix.sole[base]
	if !ok || i < 0 || i >= len(file.procs) {
		return nil
	}
	if len(file.procs[i].poly_names) == 0 {
		return nil
	}
	return &file.procs[i]
}

// program_export writes every checked.Program table except the type table
// (types.export_table owns that one). ast_procs resolves procedures by checked
// index for the borrowed default expressions; it returns nil for foreign
// procedures without an AST declaration.
// Proc_Export_Job is the shared state of the parallel procedure-record
// export: every worker reads the program, the AST and the proc index, and
// writes only records[lo..<hi] of its own contiguous range.
@(private)
Proc_Export_Job :: struct {
	p:           ^Program,
	file:        ^ast.File,
	ix:          ^Ast_Proc_Index,
	ast_procs:   []^ast.Proc,
	prev_procs:  []u8,
	prev_ranges: [][2]int,
	changed:     []bool,
	records:     [][]u8,
	// Records must outlive the workers, so they are allocated from the
	// thread-safe heap instead of the worker arena.
	alloc:       runtime.Allocator,
}

@(private)
proc_export_range :: proc(user: rawptr, worker: int, lo: int, hi: int) {
	job := cast(^Proc_Export_Job)user
	prev_alloc := context.allocator
	context.allocator = job.alloc
	defer context.allocator = prev_alloc
	scratch := persist.writer_make()
	defer persist.writer_destroy(&scratch)
	for i in lo ..< hi {
		if job.prev_ranges != nil && i < len(job.prev_ranges) && i < len(job.changed) && !job.changed[i] {
			r0, r1 := job.prev_ranges[i][0], job.prev_ranges[i][1]
			if r0 >= 0 && r1 >= r0 && r1 <= len(job.prev_procs) {
				rec := make([]u8, r1 - r0)
				copy(rec, job.prev_procs[r0:r1])
				job.records[i] = rec
				continue
			}
		}
		apd: ^ast.Proc
		if i < len(job.ast_procs) {
			apd = job.ast_procs[i]
		}
		resize(&scratch.buf, 0)
		if !proc_export(&scratch, &job.p.procs[i], apd, job.file, job.ix) {
			// records[i] stays nil: the caller refuses the export.
			return
		}
		rec := make([]u8, 4 + len(scratch.buf))
		n := u32(len(scratch.buf))
		rec[0] = u8(n)
		rec[1] = u8(n >> 8)
		rec[2] = u8(n >> 16)
		rec[3] = u8(n >> 24)
		copy(rec[4:], scratch.buf[:])
		job.records[i] = rec
	}
}

// program_export writes the whole checked program. Procedure records are
// length-prefixed (u32 byte length + record). When prev_procs/prev_ranges/
// changed_procs are supplied (dirty-only delta save), records for procs
// whose changed flag is false are copied byte-for-byte from the previous
// payload at prev_ranges[i] instead of being re-serialized; the caller
// guarantees those hashes match the previous entry exactly.
//
// The procedure records are independent of each other (a record reads only
// the checked procedure, its AST declaration and shared read-only tables), so
// they are exported on parallel workers into per-procedure buffers and then
// appended in procedure order: the payload is byte-identical to the serial
// one whatever the worker count.
program_export :: proc(w: ^persist.Writer, p: ^Program, file: ^ast.File, proc_index_of_apd: []int, prev_procs: []u8 = nil, prev_ranges: [][2]int = nil, changed_procs: []bool = nil) -> bool {
	ix := ast_proc_index_make(file)
	defer ast_proc_index_destroy(&ix)
	ast_procs := resolve_ast_procs(p, file, proc_index_of_apd, &ix)
	defer delete(ast_procs)
	// enum name/value tables.
	put_int_string_lists(w, p.enum_names)
	put_int_u64_lists(w, p.enum_values)
	persist.put_u32(w, u32(len(p.procs)))
	workers := parallel.worker_count()
	if workers > 1 && len(p.procs) > 1 {
		records := make([][]u8, len(p.procs), runtime.heap_allocator())
		defer {
			for rec in records {
				delete(rec, runtime.heap_allocator())
			}
			delete(records, runtime.heap_allocator())
		}
		job := Proc_Export_Job{
			p           = p,
			file        = file,
			ix          = &ix,
			ast_procs   = ast_procs,
			prev_procs  = prev_procs,
			prev_ranges = prev_ranges,
			changed     = changed_procs,
			records     = records,
			alloc       = runtime.heap_allocator(),
		}
		parallel.for_range(len(p.procs), workers, proc_export_range, &job)
		for rec, i in records {
			if rec == nil {
				if serialize_debug { fmt.eprintfln("checked export: proc %d refused", i) }
				return false
			}
			persist.put_raw(w, rec)
		}
	} else {
		scratch := persist.writer_make()
		defer persist.writer_destroy(&scratch)
		for &pr, i in p.procs {
			if prev_ranges != nil && i < len(prev_ranges) && i < len(changed_procs) && !changed_procs[i] {
				r0, r1 := prev_ranges[i][0], prev_ranges[i][1]
				if r0 >= 0 && r1 >= r0 && r1 <= len(prev_procs) {
					persist.put_raw(w, prev_procs[r0:r1])
					continue
				}
			}
			apd: ^ast.Proc
			if i < len(ast_procs) {
				apd = ast_procs[i]
			}
			resize(&scratch.buf, 0)
			if !proc_export(&scratch, &pr, apd, file, &ix) {
				if serialize_debug { fmt.eprintfln("checked export: proc %d (%q) refused (ast %v, defaults %d)", i, pr.name, apd != nil, len(pr.defaults)) }
				return false
			}
			persist.put_u32(w, u32(len(scratch.buf)))
			persist.put_raw(w, scratch.buf[:])
		}
	}
	put_str_int_table(w, &p.proc_first_by_name)
	put_str_int_table(w, &p.proc_count_by_name)
	put_str_int_table(w, &p.proc_base_index)
	persist.put_u32(w, u32(len(p.globals)))
	for &g in p.globals {
		put_global(w, g)
	}
	put_str_int_map(w, p.global_index)
	persist.put_u32(w, u32(len(p.global_init_procs)))
	for v in p.global_init_procs {
		persist.put_int(w, v)
	}
	persist.put_u32(w, u32(len(p.foreign_lib_specs)))
	for &f in p.foreign_lib_specs {
		persist.put_str(w, f.spec)
		persist.put_str(w, f.dir)
	}
	put_str_iconst_map(w, p.const_values)
	persist.put_u32(w, u32(len(p.const_value_bytes)))
	for b in p.const_value_bytes {
		persist.put_bytes(w, b)
	}
	put_int_bool_map(w, p.iface_skippable)
	put_int_str_map(w, p.inst_keys)
	put_int_str_map(w, p.inst_templates)
	put_int_bool_map(w, p.inst_procs)
	put_int_bool_map(w, p.inst_covered)
	persist.put_u32(w, u32(len(p.default_values)))
	dv_keys := sorted_keys(p.default_values)
	defer delete(dv_keys)
	for k in dv_keys {
		v := p.default_values[k]
		persist.put_int(w, k)
		persist.put_u32(w, u32(len(v)))
		for &d in v {
			persist.put_bool(w, d.has)
			persist.put_bool(w, d.is_nil)
			persist.put_bool(w, d.is_caller_loc)
			persist.put_bool(w, d.is_context)
			persist.put_str(w, d.context_path)
			persist.put_bool(w, d.is_zero)
			put_iconst(w, d.value)
		}
	}
	put_int_bool_map(w, p.defaults_covered)
	persist.put_u32(w, u32(len(p.iface_groups)))
	for &g in p.iface_groups {
		put_group(w, g)
	}
	put_int_bool_map(w, p.groups_covered)
	put_int_bool_map(w, p.dyn_globals)
	put_int_bool_map(w, p.globals_covered)
	persist.put_u32(w, u32(len(p.iface_generic_templates)))
	for &t in p.iface_generic_templates {
		put_generic_template(w, t)
	}
	persist.put_u32(w, u32(len(p.iface_generic_insts)))
	for &g in p.iface_generic_insts {
		put_generic_inst(w, g)
	}
	put_int_bool_map(w, p.generic_types_covered)
	persist.put_u32(w, u32(len(p.init_procs)))
	for v in p.init_procs {
		persist.put_int(w, v)
	}
	persist.put_u32(w, u32(len(p.fini_procs)))
	for v in p.fini_procs {
		persist.put_int(w, v)
	}
	return true
}

// program_import restores program_export into p (whose type table has already
// been restored). ast_procs must be the freshly parsed declarations.
program_import :: proc(r: ^persist.Reader, p: ^Program, file: ^ast.File, proc_index_of_apd: []int) -> bool {
	stage := "enums"
	defer {
		if serialize_debug {
			fmt.eprintfln("checked import: program ended at stage %s (ok %v off %d len %d)", stage, r.ok, r.off, len(r.data))
		}
	}
	p.enum_names = get_int_string_lists(r)
	p.enum_values = get_int_u64_lists(r)
	n_procs := int(persist.get_u32(r))
	if !r.ok || n_procs < 0 || n_procs > 1 << 24 {
		return false
	}
	// The AST mapping needs the stored procedure count (it is built per
	// checked procedure), so resolve it once the count is known. A procedure
	// without an apd (a generic specialization) falls back to its template
	// inside proc_import, by name.
	apd_of_proc := make([]int, n_procs)
	defer delete(apd_of_proc)
	for i in 0 ..< n_procs {
		apd_of_proc[i] = -1
	}
	for pi, apd_idx in proc_index_of_apd {
		if pi >= 0 && pi < n_procs {
			apd_of_proc[pi] = apd_idx
		}
	}
	stage = "procs"
	t_procs := time.tick_now()
	proc_bytes := 0
	ix := ast_proc_index_make(file)
	defer ast_proc_index_destroy(&ix)
	p.procs = make([dynamic]Procedure, n_procs)
	for i in 0 ..< n_procs {
		apd: ^ast.Proc
		if ai := apd_of_proc[i]; ai >= 0 && file != nil && ai < len(file.procs) {
			apd = &file.procs[ai]
		}
		// Each record is length-prefixed; import it from its own slice and
		// require exact consumption so a corrupt length cannot desync the
		// tables that follow.
		rec_len := int(persist.get_u32(r))
		if !r.ok || rec_len < 0 || rec_len > len(r.data) - r.off {
			if serialize_debug { fmt.eprintfln("checked import: proc %d bad record length %d", i, rec_len) }
			return false
		}
		sub := persist.reader_make(r.data[r.off:r.off + rec_len])
		if !proc_import(&sub, &p.procs[i], apd, file, &ix) || !sub.ok || sub.off != rec_len {
			if serialize_debug { fmt.eprintfln("checked import: proc %d (%q) failed", i, p.procs[i].name) }
			return false
		}
		persist.skip(r, rec_len)
		proc_bytes += rec_len
	}
	t_procs_end := time.tick_now()
	get_str_int_table(r, &p.proc_first_by_name)
	if !pcheck(r, "proc_first_by_name") { return false }
	get_str_int_table(r, &p.proc_count_by_name)
	if !pcheck(r, "proc_count_by_name") { return false }
	get_str_int_table(r, &p.proc_base_index)
	if !pcheck(r, "proc_base_index") { return false }
	n_globals := int(persist.get_u32(r))
	if !r.ok || n_globals < 0 || n_globals > 1 << 24 {
		return false
	}
	stage = "globals"
	p.globals = make([dynamic]Global, n_globals)
	for i in 0 ..< n_globals {
		if !get_global(r, &p.globals[i]) {
			return false
		}
	}
	p.global_index = get_str_int_map(r)
	if !pcheck(r, "global_index") { return false }
	n_gip := int(persist.get_u32(r))
	if !r.ok || n_gip < 0 || n_gip > 1 << 24 {
		return false
	}
	p.global_init_procs = make([dynamic]int, n_gip)
	for i in 0 ..< n_gip {
		p.global_init_procs[i] = persist.get_int(r)
	}
	n_fl := int(persist.get_u32(r))
	if !r.ok || n_fl < 0 || n_fl > 1 << 24 {
		return false
	}
	p.foreign_lib_specs = make([dynamic]Foreign_Lib_Spec, n_fl)
	for i in 0 ..< n_fl {
		p.foreign_lib_specs[i].spec = persist.get_str(r)
		p.foreign_lib_specs[i].dir = persist.get_str(r)
	}
	stage = "const_values"
	p.const_values = get_str_iconst_map(r)
	if !pcheck(r, "const_values") { return false }
	n_cvb := int(persist.get_u32(r))
	if !r.ok || n_cvb < 0 || n_cvb > 1 << 24 {
		return false
	}
	p.const_value_bytes = make([dynamic][]u8, n_cvb)
	for i in 0 ..< n_cvb {
		p.const_value_bytes[i] = persist.get_bytes(r)
	}
	p.iface_skippable = get_int_bool_map(r)
	if !pcheck(r, "iface_skippable") { return false }
	p.inst_keys = get_int_str_map(r)
	if !pcheck(r, "inst_keys") { return false }
	p.inst_templates = get_int_str_map(r)
	p.inst_procs = get_int_bool_map(r)
	p.inst_covered = get_int_bool_map(r)
	n_dv := int(persist.get_u32(r))
	if !r.ok || n_dv < 0 || n_dv > 1 << 24 {
		return false
	}
	if n_dv > 0 {
		stage = "default_values"
	p.default_values = make(map[int][]Default_Value, n_dv)
		for _ in 0 ..< n_dv {
			k := persist.get_int(r)
			n := int(persist.get_u32(r))
			if !r.ok || n < 0 || n > 1 << 24 {
				return false
			}
			list := make([]Default_Value, n)
			for i in 0 ..< n {
				d := &list[i]
				d.has = persist.get_bool(r)
				d.is_nil = persist.get_bool(r)
				d.is_caller_loc = persist.get_bool(r)
				d.is_context = persist.get_bool(r)
				d.context_path = persist.get_str(r)
				d.is_zero = persist.get_bool(r)
				d.value = get_iconst(r)
			}
			p.default_values[k] = list
		}
	}
	p.defaults_covered = get_int_bool_map(r)
	if !pcheck(r, "defaults_covered") { return false }
	n_groups := int(persist.get_u32(r))
	if !r.ok || n_groups < 0 || n_groups > 1 << 24 {
		return false
	}
	stage = "groups"
	p.iface_groups = make([dynamic]Program_Group, n_groups)
	for i in 0 ..< n_groups {
		if !get_group(r, &p.iface_groups[i]) {
			return false
		}
	}
	p.groups_covered = get_int_bool_map(r)
	if !pcheck(r, "groups_covered") { return false }
	p.dyn_globals = get_int_bool_map(r)
	if !pcheck(r, "dyn_globals") { return false }
	p.globals_covered = get_int_bool_map(r)
	if !pcheck(r, "globals_covered") { return false }
	n_gt := int(persist.get_u32(r))
	if !r.ok || n_gt < 0 || n_gt > 1 << 24 {
		return false
	}
	stage = "generic_templates"
	p.iface_generic_templates = make([dynamic]Program_Generic_Template, n_gt)
	for i in 0 ..< n_gt {
		p.iface_generic_templates[i] = get_generic_template(r)
	}
	n_gi := int(persist.get_u32(r))
	if !r.ok || n_gi < 0 || n_gi > 1 << 24 {
		return false
	}
	stage = "generic_insts"
	p.iface_generic_insts = make([dynamic]Program_Generic_Inst, n_gi)
	for i in 0 ..< n_gi {
		p.iface_generic_insts[i] = get_generic_inst(r)
	}
	p.generic_types_covered = get_int_bool_map(r)
	if !pcheck(r, "generic_types_covered") { return false }
	// The program record is written inline in larger streams (session
	// IO), so these trailing lists are read unconditionally; records
	// are keyed by compiler fingerprint, so a stale-format record
	// never reaches this reader.
	n_ip := int(persist.get_u32(r))
	if !r.ok || n_ip < 0 || n_ip > 1 << 24 {
		return false
	}
	p.init_procs = make([dynamic]int, n_ip)
	for i in 0 ..< n_ip {
		p.init_procs[i] = persist.get_int(r)
	}
	n_fp := int(persist.get_u32(r))
	if !r.ok || n_fp < 0 || n_fp > 1 << 24 {
		return false
	}
	p.fini_procs = make([dynamic]int, n_fp)
	for i in 0 ..< n_fp {
		p.fini_procs[i] = persist.get_int(r)
	}
	if !r.ok {
		if serialize_debug { fmt.eprintfln("checked import: program reader failed (off %d len %d)", r.off, len(r.data)) }
		return false
	}
	if serialize_debug {
		now := time.tick_now()
		fmt.eprintfln("checked import: %d procs %.1f ms (%d bytes), tables %.1f ms",
			n_procs,
			time.duration_milliseconds(time.tick_diff(t_procs, t_procs_end)),
			proc_bytes,
			time.duration_milliseconds(time.tick_diff(t_procs_end, now)))
	}
	return true
}

@(private)
put_global :: proc(w: ^persist.Writer, g: Global) {
	persist.put_str(w, g.name)
	persist.put_int(w, g.type)
	persist.put_u64(w, g.int_value)
	persist.put_f64(w, g.float_value)
	persist.put_bool(w, g.bool_value)
	persist.put_bytes(w, g.string_bytes)
	persist.put_f64(w, g.imag_value)
	persist.put_bytes(w, g.aggregate_bytes)
	persist.put_u32(w, u32(len(g.inits)))
	for &it in g.inits {
		persist.put_u32(w, u32(it.kind))
		persist.put_int(w, it.offset)
		persist.put_bytes(w, it.bytes)
		persist.put_int(w, it.target)
		persist.put_int(w, it.target_offset)
		persist.put_int(w, it.length)
	}
	persist.put_bool(w, g.zero_initialized)
	persist.put_bool(w, g.is_const)
	persist.put_bool(w, g.is_thread_local)
	persist.put_bool(w, g.is_rodata)
	persist.put_bool(w, g.is_foreign)
	persist.put_str(w, g.foreign_link_name)
	persist.put_bool(w, g.is_export)
	persist.put_str(w, g.export_name)
	persist.put_int(w, g.align)
	persist.put_int(w, g.pos)
}

@(private)
get_global :: proc(r: ^persist.Reader, g: ^Global) -> bool {
	g.name = persist.get_str(r)
	g.type = types.ID(persist.get_int(r))
	g.int_value = persist.get_u64(r)
	g.float_value = persist.get_f64(r)
	g.bool_value = persist.get_bool(r)
	g.string_bytes = persist.get_bytes(r)
	g.imag_value = persist.get_f64(r)
	g.aggregate_bytes = persist.get_bytes(r)
	n_inits := int(persist.get_u32(r))
	if !r.ok || n_inits < 0 || n_inits > 1 << 24 {
		return false
	}
	g.inits = make([dynamic]Global_Init, n_inits)
	for i in 0 ..< n_inits {
		g.inits[i].kind = Global_Init_Kind(persist.get_u32(r))
		g.inits[i].offset = persist.get_int(r)
		g.inits[i].bytes = persist.get_bytes(r)
		g.inits[i].target = persist.get_int(r)
		g.inits[i].target_offset = persist.get_int(r)
		g.inits[i].length = persist.get_int(r)
	}
	g.zero_initialized = persist.get_bool(r)
	g.is_const = persist.get_bool(r)
	g.is_thread_local = persist.get_bool(r)
	g.is_rodata = persist.get_bool(r)
	g.is_foreign = persist.get_bool(r)
	g.foreign_link_name = persist.get_str(r)
	g.is_export = persist.get_bool(r)
	g.export_name = persist.get_str(r)
	g.align = persist.get_int(r)
	g.pos = persist.get_int(r)
	return r.ok
}

@(private)
put_group :: proc(w: ^persist.Writer, g: Program_Group) {
	persist.put_str(w, g.name)
	persist.put_bool(w, g.is_builtin_wrapper)
	persist.put_bool(w, g.strict)
	persist.put_u32(w, u32(len(g.members)))
	for &m in g.members {
		persist.put_bool(w, m.is_template)
		persist.put_str(w, m.name)
	}
}

@(private)
get_group :: proc(r: ^persist.Reader, g: ^Program_Group) -> bool {
	g.name = persist.get_str(r)
	g.is_builtin_wrapper = persist.get_bool(r)
	g.strict = persist.get_bool(r)
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		return false
	}
	if n > 0 {
		g.members = make([]types.Interface_Group_Member, n)
		for i in 0 ..< n {
			g.members[i].is_template = persist.get_bool(r)
			g.members[i].name = persist.get_str(r)
		}
	}
	return r.ok
}

@(private)
put_generic_template :: proc(w: ^persist.Writer, t: Program_Generic_Template) {
	persist.put_str(w, t.name)
	persist.put_u32(w, u32(len(t.poly_names)))
	for s in t.poly_names {
		persist.put_str(w, s)
	}
}

@(private)
get_generic_template :: proc(r: ^persist.Reader) -> Program_Generic_Template {
	t: Program_Generic_Template
	t.name = persist.get_str(r)
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return t
	}
	if n > 0 {
		t.poly_names = make([]string, n)
		for i in 0 ..< n {
			t.poly_names[i] = persist.get_str(r)
		}
	}
	return t
}

@(private)
put_generic_inst :: proc(w: ^persist.Writer, g: Program_Generic_Inst) {
	persist.put_str(w, g.key)
	persist.put_int(w, g.id)
}

@(private)
get_generic_inst :: proc(r: ^persist.Reader) -> Program_Generic_Inst {
	g: Program_Generic_Inst
	g.key = persist.get_str(r)
	g.id = types.ID(persist.get_int(r))
	return g
}

@(private)
put_str_int_table :: proc(w: ^persist.Writer, t: ^strtab.Str_Table(int)) {
	persist.put_u32(w, u32(t.count))
	keys := make([dynamic]string, 0, t.count)
	defer delete(keys)
	for h, i in t.hashes {
		if h == strtab.EMPTY {
			continue
		}
		append(&keys, t.keys[i])
	}
	slice.sort(keys[:])
	for k in keys[:] {
		v, _ := strtab.get(t, k)
		persist.put_str(w, k)
		persist.put_int(w, v)
	}
}

@(private)
get_str_int_table :: proc(r: ^persist.Reader, t: ^strtab.Str_Table(int)) {
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return
	}
	if n == 0 {
		return
	}
	strtab.init(t, n)
	for _ in 0 ..< n {
		k := persist.get_str(r)
		v := persist.get_int(r)
		_, _ = strtab.set(t, k, v)
	}
}

// Program table helpers.
// sorted_keys returns a map's keys in ascending order, so serialized bytes do
// not depend on the map's internal layout.
@(private)
sorted_keys :: proc(m: map[$K]$V) -> []K {
	keys := make([]K, len(m))
	i := 0
	for k in m {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)
	return keys
}

@(private)
put_str_int_map :: proc(w: ^persist.Writer, m: map[string]int) {
	persist.put_u32(w, u32(len(m)))
	keys := sorted_keys(m)
	defer delete(keys)
	for k in keys {
		persist.put_str(w, k)
		persist.put_int(w, m[k])
	}
}

get_str_int_map :: proc(r: ^persist.Reader) -> map[string]int {
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return nil
	}
	if n == 0 {
		return nil
	}
	m := make(map[string]int, n)
	for _ in 0 ..< n {
		k := persist.get_str(r)
		v := persist.get_int(r)
		m[k] = v
	}
	return m
}

put_int_bool_map :: proc(w: ^persist.Writer, m: map[int]bool) {
	persist.put_u32(w, u32(len(m)))
	keys := sorted_keys(m)
	defer delete(keys)
	for k in keys {
		persist.put_int(w, k)
		persist.put_bool(w, m[k])
	}
}

get_int_bool_map :: proc(r: ^persist.Reader) -> map[int]bool {
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return nil
	}
	if n == 0 {
		return nil
	}
	m := make(map[int]bool, n)
	for _ in 0 ..< n {
		k := persist.get_int(r)
		v := persist.get_bool(r)
		m[k] = v
	}
	return m
}

put_int_str_map :: proc(w: ^persist.Writer, m: map[int]string) {
	persist.put_u32(w, u32(len(m)))
	keys := sorted_keys(m)
	defer delete(keys)
	for k in keys {
		persist.put_int(w, k)
		persist.put_str(w, m[k])
	}
}

get_int_str_map :: proc(r: ^persist.Reader) -> map[int]string {
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return nil
	}
	if n == 0 {
		return nil
	}
	m := make(map[int]string, n)
	for _ in 0 ..< n {
		k := persist.get_int(r)
		v := persist.get_str(r)
		m[k] = v
	}
	return m
}

put_str_iconst_map :: proc(w: ^persist.Writer, m: map[string]Program_Const_Value) {
	persist.put_u32(w, u32(len(m)))
	keys := sorted_keys(m)
	defer delete(keys)
	for k in keys {
		persist.put_str(w, k)
		put_iconst(w, m[k])
	}
}

get_str_iconst_map :: proc(r: ^persist.Reader) -> map[string]Program_Const_Value {
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return nil
	}
	if n == 0 {
		return nil
	}
	m := make(map[string]Program_Const_Value, n)
	for _ in 0 ..< n {
		k := persist.get_str(r)
		v := get_iconst(r)
		m[k] = v
	}
	return m
}

put_int_string_lists :: proc(w: ^persist.Writer, m: map[int][]string) {
	persist.put_u32(w, u32(len(m)))
	keys := sorted_keys(m)
	defer delete(keys)
	for k in keys {
		persist.put_int(w, k)
		persist.put_u32(w, u32(len(m[k])))
		for s in m[k] {
			persist.put_str(w, s)
		}
	}
}

get_int_string_lists :: proc(r: ^persist.Reader) -> map[int][]string {
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return nil
	}
	if n == 0 {
		return nil
	}
	m := make(map[int][]string, n)
	for _ in 0 ..< n {
		k := persist.get_int(r)
		c := int(persist.get_u32(r))
		if !r.ok || c < 0 || c > 1 << 24 {
			r.ok = false
			return nil
		}
		list := make([]string, c)
		for i in 0 ..< c {
			list[i] = persist.get_str(r)
		}
		m[k] = list
	}
	return m
}

put_int_u64_lists :: proc(w: ^persist.Writer, m: map[int][]u64) {
	persist.put_u32(w, u32(len(m)))
	keys := sorted_keys(m)
	defer delete(keys)
	for k in keys {
		persist.put_int(w, k)
		persist.put_pod_slice(w, m[k])
	}
}

get_int_u64_lists :: proc(r: ^persist.Reader) -> map[int][]u64 {
	n := int(persist.get_u32(r))
	if !r.ok || n < 0 || n > 1 << 24 {
		r.ok = false
		return nil
	}
	if n == 0 {
		return nil
	}
	m := make(map[int][]u64, n)
	for _ in 0 ..< n {
		k := persist.get_int(r)
		m[k] = persist.get_pod_slice(r, u64)
	}
	return m
}
