package sema

import "../checked"
import "../types"

// Checked-tree inliner.
//
// Scope is deliberately small: a call is replaced by the callee's return
// expression when the callee's whole body is a single `return expr` and every
// argument is a side-effect-free value expression. Substituting pure
// arguments is observationally identical to evaluating them once at the call
// (a pure expression can be duplicated or dropped), so no temporaries or
// statement splicing are needed. Anything outside that shape is left as a
// real call.
//
// #force_inline procedures are always considered; other procedures are only
// inlined when the return expression is tiny (INLINE_AUTO_MAX_NODES), which
// keeps code growth bounded. #force_no_inline always wins.

INLINE_AUTO_MAX_NODES :: 12
INLINE_FORCE_MAX_NODES :: 200
// Hard cap on inlined calls per procedure, so a pathological nesting cannot
// expand a body without bound.
INLINE_MAX_PER_PROC :: 512

// Node count of a checked expression tree (shared DAG nodes counted per use,
// which is what code growth sees).
inline_expr_nodes :: proc(e: ^checked.Expr) -> int {
	if e == nil {
		return 0
	}
	n := 1
	n += inline_expr_nodes(e.left)
	n += inline_expr_nodes(e.right)
	n += inline_expr_nodes(e.low)
	n += inline_expr_nodes(e.high)
	for a in e.args {
		n += inline_expr_nodes(a)
	}
	return n
}

// True when evaluating `e` has no side effects, so duplicating or dropping it
// is unobservable. Bounds-check panics and nil dereferences are allowed: the
// original call would have performed the same access at least once.
inline_arg_is_pure :: proc(e: ^checked.Expr) -> bool {
	if e == nil {
		return false
	}
	#partial switch e.kind {
	case .Int_Literal, .Float_Literal, .Bool_Literal, .Nil_Literal, .Imaginary_Literal,
	     .String_Literal, .Local, .Global, .Proc_Value:
		return true
	case .Field, .Deref, .Address_Of, .Unary, .Len, .Cap, .Conversion:
		return inline_arg_is_pure(e.left)
	case .Binary:
		return inline_arg_is_pure(e.left) && inline_arg_is_pure(e.right)
	case .Index:
		return inline_arg_is_pure(e.left) && inline_arg_is_pure(e.right)
	case .Slice_Expr:
		return inline_arg_is_pure(e.left) && inline_arg_is_pure(e.low) && inline_arg_is_pure(e.high)
	case .Ternary:
		return inline_arg_is_pure(e.left) && inline_arg_is_pure(e.right) && inline_arg_is_pure(e.low)
	}
	return false
}

// True when `e` only references callee parameters (locals below
// param_count) and contains no expression that depends on the callee's
// return/frame context.
inline_expr_self_contained :: proc(e: ^checked.Expr, param_count: int) -> bool {
	if e == nil {
		return true
	}
	#partial switch e.kind {
	case .Local:
		if e.local < 0 || e.local >= param_count {
			return false
		}
	case .Or_Return, .Or_Break, .Or_Continue, .Multi_Result, .Variadic_Pack, .Spread, .Frame_Temp, .Alloca, .Reserve_Soa:
		return false
	}
	if !inline_expr_self_contained(e.left, param_count) {
		return false
	}
	if !inline_expr_self_contained(e.right, param_count) {
		return false
	}
	if !inline_expr_self_contained(e.low, param_count) {
		return false
	}
	if !inline_expr_self_contained(e.high, param_count) {
		return false
	}
	for a in e.args {
		if !inline_expr_self_contained(a, param_count) {
			return false
		}
	}
	return true
}

// Deep-copies `e` into the current procedure's ownership, replacing parameter
// locals with the corresponding checked argument expressions.
inline_subst_expr :: proc(c: ^Checker, e: ^checked.Expr, params: []^checked.Expr, param_count: int) -> ^checked.Expr {
	if e == nil {
		return nil
	}
	if e.kind == .Local && e.local >= 0 && e.local < param_count {
		return params[e.local]
	}
	out := new_expr(c)
	out^ = e^
	// String literal bytes are owned per expression; a copy of the node must
	// own its own buffer or both procedures would free it.
	if out.kind == .String_Literal && out.string_bytes != nil {
		bytes := make([]u8, len(out.string_bytes))
		copy(bytes, out.string_bytes)
		out.string_bytes = bytes
	}
	out.left = inline_subst_expr(c, e.left, params, param_count)
	out.right = inline_subst_expr(c, e.right, params, param_count)
	out.low = inline_subst_expr(c, e.low, params, param_count)
	out.high = inline_subst_expr(c, e.high, params, param_count)
	if e.args != nil {
		args := make([]^checked.Expr, len(e.args))
		for a, i in e.args {
			args[i] = inline_subst_expr(c, a, params, param_count)
		}
		out.args = args
	}
	return out
}

// Attempts to replace `call` with the body of its callee. Returns the
// replacement expression, or nil when the call must stay.
inline_try_call :: proc(c: ^Checker, call: ^checked.Expr, caller: int, budget: ^int) -> ^checked.Expr {
	if budget^ <= 0 || call.single_optional {
		return nil
	}
	pi := call.callee
	if pi < 0 || pi >= len(c.program.procs) || pi == caller {
		return nil
	}
	callee := &c.program.procs[pi]
	if callee.force_no_inline || callee.is_foreign || callee.is_asm || callee.is_stub || callee.is_builtin_wrapper {
		return nil
	}
	// Context itself is not a reason to reject: the implicit context local sits
	// above the parameters, so any use of it fails the self-contained check.
	if callee.is_variadic || callee.optional_ok {
		return nil
	}
	if callee.is_init || callee.is_fini || callee.deferred_kind != .None || len(callee.returns) != 1 {
		return nil
	}
	if len(callee.stmts) != 1 {
		return nil
	}
	ret := callee.stmts[0]
	if ret == nil || ret.kind != .Return || ret.expr == nil || ret.exprs != nil {
		return nil
	}
	if !inline_expr_self_contained(ret.expr, callee.param_count) {
		return nil
	}
	if call.args == nil || len(call.args) < callee.param_count {
		return nil
	}
	for i in 0 ..< callee.param_count {
		arg := call.args[i]
		if arg == nil {
			return nil
		}
		if callee.locals[i].is_ref || callee.locals[i].is_static {
			return nil
		}
		if !inline_arg_is_pure(arg) {
			return nil
		}
		// The checker coerces arguments to the parameter type at the call;
		// only substitute when the checked argument already has that type so
		// the inlined expression is type-identical.
		if arg.type != callee.locals[i].type {
			return nil
		}
	}
	nodes := inline_expr_nodes(ret.expr)
	if nodes > INLINE_FORCE_MAX_NODES {
		return nil
	}
	if !callee.force_inline && nodes > INLINE_AUTO_MAX_NODES {
		return nil
	}
	budget^ -= 1
	return inline_subst_expr(c, ret.expr, call.args[:callee.param_count], callee.param_count)
}

inline_walk_expr :: proc(c: ^Checker, e: ^checked.Expr, caller: int, budget: ^int) -> ^checked.Expr {
	if e == nil {
		return nil
	}
	// Recurse into children first: an argument may itself be an inlinable call.
	e.left = inline_walk_expr(c, e.left, caller, budget)
	e.right = inline_walk_expr(c, e.right, caller, budget)
	e.low = inline_walk_expr(c, e.low, caller, budget)
	e.high = inline_walk_expr(c, e.high, caller, budget)
	for i in 0 ..< len(e.args) {
		e.args[i] = inline_walk_expr(c, e.args[i], caller, budget)
	}
	if e.kind == .Call {
		if repl := inline_try_call(c, e, caller, budget); repl != nil {
			// The replaced call node stays owned (and is freed) by the
			// procedure; the replacement is a new tree. Never walk the
			// replacement, so inlining cannot recurse into itself.
			return repl
		}
	}
	return e
}

inline_walk_stmt :: proc(c: ^Checker, s: ^checked.Stmt, caller: int, budget: ^int) {
	if s == nil {
		return
	}
	s.lhs = inline_walk_expr(c, s.lhs, caller, budget)
	for i in 0 ..< len(s.lhs_list) {
		s.lhs_list[i] = inline_walk_expr(c, s.lhs_list[i], caller, budget)
	}
	s.expr = inline_walk_expr(c, s.expr, caller, budget)
	for i in 0 ..< len(s.exprs) {
		s.exprs[i] = inline_walk_expr(c, s.exprs[i], caller, budget)
	}
	s.cond = inline_walk_expr(c, s.cond, caller, budget)
	s.switch_base = inline_walk_expr(c, s.switch_base, caller, budget)
	inline_walk_stmt(c, s.init, caller, budget)
	inline_walk_stmt(c, s.post, caller, budget)
	for child in s.body {
		inline_walk_stmt(c, child, caller, budget)
	}
	for child in s.else_body {
		inline_walk_stmt(c, child, caller, budget)
	}
	for &cs in s.cases {
		for i in 0 ..< len(cs.values) {
			cs.values[i] = inline_walk_expr(c, cs.values[i], caller, budget)
		}
		for child in cs.body {
			inline_walk_stmt(c, child, caller, budget)
		}
	}
}

// Runs the inliner over every checked procedure. Must run after all bodies
// have been checked: a call can only be inlined once its callee's checked
// body exists.
inline_pass :: proc(c: ^Checker) {
	for pi in 0 ..< len(c.program.procs) {
		p := &c.program.procs[pi]
		if len(p.stmts) == 0 {
			continue
		}
		c.procedure = p
		budget := INLINE_MAX_PER_PROC
		for s in p.stmts {
			inline_walk_stmt(c, s, pi, &budget)
		}
	}
	c.procedure = nil
}
