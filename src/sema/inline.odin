package sema

import "core:strings"

import "../checked"
import "../types"

// Checked-tree inliner.
//
// Two shapes are handled, both at the checked-tree level after all bodies
// have been checked:
//
//  1. Expression inlining: a call is replaced by the callee's return
//     expression when the callee's whole body is a single `return expr` - or a
//     straight-line chain of `if cond { return a }` statements ending in a
//     return, which folds into one ternary - and every argument is a
//     side-effect-free value expression. Substituting pure arguments is
//     observationally identical to evaluating them once at the call (a pure
//     expression can be duplicated or dropped).
//  2. Statement splicing (for explicit #force_inline, and for tiny non-void
//     helpers): when the call is the whole RHS of an expression/assignment
//     statement, the callee body is copied into the caller with renumbered
//     locals, parameters initialized from the arguments (once, in order), and
//     returns rewritten to a result assignment plus a labeled break.
//
// #force_inline procedures are always considered. Other procedures are
// inlined for shape 1 when the expression is tiny (INLINE_AUTO_MAX_NODES,
// INLINE_AUTO_CHAIN_MAX_NODES), and for shape 2 when the body is tiny and has
// a result (INLINE_AUTO_STMT_MAX_NODES). #force_no_inline always wins.
// Anything outside these shapes is left as a real call.

INLINE_AUTO_MAX_NODES :: 24
INLINE_FORCE_MAX_NODES :: 200
// A folded if-return chain is allowed to be slightly larger than a plain
// return expression: it replaces a call with a branch, and the call it
// replaces (argument shuffle, frame, result copy) is itself worth several
// nodes of work.
INLINE_AUTO_CHAIN_MAX_NODES :: 24

// Hard cap on inlined calls per procedure, so a pathological nesting cannot
// expand a body without bound.
INLINE_MAX_PER_PROC :: 512
// Automatic statement splicing is limited to bodies this small (checked-tree
// nodes); #force_inline bodies are bounded by INLINE_FORCE_MAX_NODES instead.
INLINE_AUTO_STMT_MAX_NODES :: 64

// Compiler-intrinsic stub procedures (`__builtin$...`) have placeholder bodies
// that only the backend knows how to emit; inlining them would silently drop
// the intrinsic. C varargs intrinsics additionally depend on the frame that
// owns the #c_vararg parameter.
inline_callee_is_intrinsic :: proc(name: string) -> bool {
	if strings.has_prefix(name, "__builtin$") {
		return true
	}
	return strings.has_prefix(call_base_name(name), "c_va_")
}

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

// True when `e` references local `l` anywhere.
inline_expr_mentions_local :: proc(e: ^checked.Expr, l: int) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Local && e.local == l {
		return true
	}
	if inline_expr_mentions_local(e.left, l) || inline_expr_mentions_local(e.right, l) || inline_expr_mentions_local(e.low, l) || inline_expr_mentions_local(e.high, l) {
		return true
	}
	for a in e.args {
		if inline_expr_mentions_local(a, l) {
			return true
		}
	}
	return false
}

// True when the address of local `l` can be observed from `e`: address-of,
// slicing an array, or passing it to a #by_ptr parameter.
inline_expr_exposes_addr :: proc(prog: ^checked.Program, e: ^checked.Expr, l: int) -> bool {
	if e == nil {
		return false
	}
	if (e.kind == .Address_Of || e.kind == .Slice_Expr) && inline_expr_mentions_local(e.left, l) {
		return true
	}
	if e.kind == .Call && e.callee >= 0 && e.callee < len(prog.procs) {
		callee := &prog.procs[e.callee]
		for a, i in e.args {
			if i < callee.param_count && callee.locals[i].by_ptr && inline_expr_mentions_local(a, l) {
				return true
			}
		}
	}
	if inline_expr_exposes_addr(prog, e.left, l) || inline_expr_exposes_addr(prog, e.right, l) || inline_expr_exposes_addr(prog, e.low, l) || inline_expr_exposes_addr(prog, e.high, l) {
		return true
	}
	for a in e.args {
		if inline_expr_exposes_addr(prog, a, l) {
			return true
		}
	}
	return false
}

// A by-value parameter may be aliased to the caller's value instead of copied
// when the callee can neither write it nor observe its address: it is never an
// assignment target, never addressed or sliced, never a reference loop
// variable, and no expression in the body exposes its address.
inline_param_alias_safe :: proc(prog: ^checked.Program, stmts: []^checked.Stmt, l: int) -> bool {
	for s in stmts {
		if s == nil {
			continue
		}
		if inline_expr_mentions_local(s.lhs, l) {
			return false
		}
		for e in s.lhs_list {
			if inline_expr_mentions_local(e, l) {
				return false
			}
		}
		if s.local == l || s.key_local == l || s.value_local == l {
			return false
		}
		for x in s.locals {
			if x == l {
				return false
			}
		}
		if s.kind == .For && s.iter_ref && inline_expr_mentions_local(s.expr, l) {
			return false
		}
		if inline_expr_exposes_addr(prog, s.expr, l) || inline_expr_exposes_addr(prog, s.cond, l) || inline_expr_exposes_addr(prog, s.switch_base, l) {
			return false
		}
		for e in s.exprs {
			if inline_expr_exposes_addr(prog, e, l) {
				return false
			}
		}
		if s.init != nil && !inline_param_alias_safe(prog, {s.init}, l) {
			return false
		}
		if s.post != nil && !inline_param_alias_safe(prog, {s.post}, l) {
			return false
		}
		if !inline_param_alias_safe(prog, s.body, l) || !inline_param_alias_safe(prog, s.else_body, l) {
			return false
		}
		for cs in s.cases {
			if cs.bound_local == l {
				return false
			}
			for v in cs.values {
				if inline_expr_exposes_addr(prog, v, l) {
					return false
				}
			}
			if !inline_param_alias_safe(prog, cs.body, l) {
				return false
			}
		}
	}
	return true
}

// Caller local that parameter `pi` may alias, or -1. Requires an aggregate
// argument that is a plain local of the exact parameter type, that no other
// argument mentions, and a callee that only reads the parameter.
inline_param_alias_arg :: proc(st: ^Inline_State, call: ^checked.Expr, callee: ^checked.Procedure, pi: int) -> int {
	if call.args == nil || pi >= len(call.args) {
		return -1
	}
	arg := call.args[pi]
	if arg == nil || arg.kind != .Local || arg.type != callee.locals[pi].type {
		return -1
	}
	if !types.is_aggregate(&st.c.program.types, arg.type) {
		return -1
	}
	for a, j in call.args {
		if j == pi || a == nil {
			continue
		}
		if inline_expr_mentions_local(a, arg.local) {
			return -1
		}
	}
	if !inline_param_alias_safe(st.c.program, callee.stmts[:], pi) {
		return -1
	}
	return arg.local
}

// Node count of a checked statement tree, for the automatic splicing budget.
inline_stmt_nodes :: proc(stmts: []^checked.Stmt) -> int {
	n := 0
	for s in stmts {
		if s == nil {
			continue
		}
		n += 1
		n += inline_expr_nodes(s.lhs) + inline_expr_nodes(s.expr) + inline_expr_nodes(s.cond) + inline_expr_nodes(s.switch_base)
		for e in s.lhs_list {
			n += inline_expr_nodes(e)
		}
		for e in s.exprs {
			n += inline_expr_nodes(e)
		}
		if s.init != nil {
			n += inline_stmt_nodes({s.init})
		}
		if s.post != nil {
			n += inline_stmt_nodes({s.post})
		}
		n += inline_stmt_nodes(s.body) + inline_stmt_nodes(s.else_body)
		for cs in s.cases {
			n += inline_stmt_nodes(cs.body)
		}
	}
	return n
}

// Automatic splicing stays straight-line: loop and defer bodies are left to
// the explicit #force_inline path.
inline_body_is_simple :: proc(stmts: []^checked.Stmt) -> bool {
	for s in stmts {
		if s == nil {
			continue
		}
		#partial switch s.kind {
		case .For, .For_Map, .For_String, .Defer, .Soa_Merge:
			return false
		}
		if s.init != nil || s.post != nil {
			return false
		}
		if !inline_body_is_simple(s.body) || !inline_body_is_simple(s.else_body) {
			return false
		}
		for cs in s.cases {
			if !inline_body_is_simple(cs.body) {
				return false
			}
		}
	}
	return true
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

// --- If-return chains -------------------------------------------------------
//
// A callee whose body is a straight-line chain
//
//     if cond1 { return a1 }
//     if cond2 { return a2 }
//     ...
//     return b            (or a final if/else where both arms return)
//
// always returns one of the listed expressions, so the whole body is
// equivalent to the ternary `cond1 ? a1 : (cond2 ? a2 : b)`. Folding it into an
// expression lets the accessor shape (`if tok.pos == tok.end { return "\n" };
// return src[tok.pos:tok.end]`) inline at every expression position instead of
// paying a call. Conditions are evaluated exactly once each, in the same order
// as the original ifs, and only the selected arm is evaluated - the same
// short-circuit behavior as the statements.

// Node count of one return statement's expression when it is a leaf the chain
// can fold: a plain return of an expression that is self-contained in the
// callee's parameters and valid to move into a caller. -1 when it is not.
inline_chain_leaf_nodes :: proc(c: ^Checker, callee: ^checked.Procedure, s: ^checked.Stmt) -> int {
	if s == nil || s.kind != .Return || s.expr == nil || s.exprs != nil || s.or_action != 0 || s.label != "" {
		return -1
	}
	if s.expr.type != callee.returns[0].type {
		return -1
	}
	if !inline_expr_self_contained(s.expr, callee.param_count) {
		return -1
	}
	if !inline_expr_valid(c.program, callee, s.expr) {
		return -1
	}
	return inline_expr_nodes(s.expr)
}

// Node count of the ternary the chain folds into, or -1 when the body is not
// a foldable chain. Does not allocate: the caller builds the expression only
// after the budget checks pass.
inline_chain_nodes :: proc(c: ^Checker, callee: ^checked.Procedure) -> int {
	stmts := callee.stmts[:]
	if len(stmts) == 0 {
		return -1
	}
	total := 0
	for s, i in stmts {
		is_last := i == len(stmts) - 1
		// The last statement may be a plain return: the default arm of the chain.
		if is_last && s != nil && s.kind == .Return {
			n := inline_chain_leaf_nodes(c, callee, s)
			if n < 0 {
				return -1
			}
			total += n
			continue
		}
		if s == nil || s.kind != .If || s.cond == nil || s.init != nil || s.post != nil || s.label != "" || s.or_action != 0 {
			return -1
		}
		if !inline_expr_self_contained(s.cond, callee.param_count) {
			return -1
		}
		if !inline_expr_valid(c.program, callee, s.cond) {
			return -1
		}
		total += inline_expr_nodes(s.cond) + 1 // the ternary node
		if !is_last {
			// Every if but the last must return on its own, or the rest of
			// the chain is unreachable and the fold would be wrong.
			if len(s.body) != 1 || len(s.else_body) != 0 {
				return -1
			}
			n := inline_chain_leaf_nodes(c, callee, s.body[0])
			if n < 0 {
				return -1
			}
			total += n
		} else {
			// The last statement must always return: either a plain return
			// or an if/else with a return in both arms.
			if len(s.body) != 1 || len(s.else_body) != 1 {
				return -1
			}
			n1 := inline_chain_leaf_nodes(c, callee, s.body[0])
			n2 := inline_chain_leaf_nodes(c, callee, s.else_body[0])
			if n1 < 0 || n2 < 0 {
				return -1
			}
			total += n1 + n2
		}
	}
	return total
}

inline_chain_ternary :: proc(c: ^Checker, cond, a, b: ^checked.Expr, ret_type: types.ID, pos: int) -> ^checked.Expr {
	t := new_expr(c)
	t.kind = .Ternary
	t.type = ret_type
	t.pos = pos
	t.left = cond
	t.right = a
	t.low = b
	return t
}

// Builds the folded ternary for a chain accepted by inline_chain_nodes,
// substituting parameters with the call arguments exactly like the
// single-return shape.
inline_chain_build :: proc(c: ^Checker, callee: ^checked.Procedure, params: []^checked.Expr) -> ^checked.Expr {
	stmts := callee.stmts[:]
	ret_type := callee.returns[0].type
	last := stmts[len(stmts) - 1]
	expr: ^checked.Expr
	if last.kind == .Return {
		expr = inline_subst_expr(c, last.expr, params, callee.param_count)
	} else {
		cond := inline_subst_expr(c, last.cond, params, callee.param_count)
		a := inline_subst_expr(c, last.body[0].expr, params, callee.param_count)
		b := inline_subst_expr(c, last.else_body[0].expr, params, callee.param_count)
		expr = inline_chain_ternary(c, cond, a, b, ret_type, last.pos)
	}
	for i := len(stmts) - 2; i >= 0; i -= 1 {
		s := stmts[i]
		cond := inline_subst_expr(c, s.cond, params, callee.param_count)
		a := inline_subst_expr(c, s.body[0].expr, params, callee.param_count)
		expr = inline_chain_ternary(c, cond, a, expr, ret_type, s.pos)
	}
	return expr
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
	if callee.force_no_inline || callee.is_foreign || callee.is_asm || callee.is_stub || callee.is_builtin_wrapper || inline_callee_is_intrinsic(callee.name) {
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
	// Shape 1a: a single `return expr`; shape 1b: an if-return chain (which
	// includes a body that is just one if/else with a return in both arms).
	ret: ^checked.Stmt
	if len(callee.stmts) == 1 {
		s := callee.stmts[0]
		if s != nil && s.kind == .Return && s.expr != nil && s.exprs == nil {
			ret = s
		}
	}
	is_chain := ret == nil
	if is_chain {
		// The folded ternary takes the callee's return type; require the call
		// itself to have exactly that type so nothing downstream (which saw
		// the call's type) changes.
		if call.type != callee.returns[0].type {
			return nil
		}
		chain_nodes := inline_chain_nodes(c, callee)
		if chain_nodes < 0 {
			return nil
		}
		if chain_nodes > INLINE_FORCE_MAX_NODES {
			return nil
		}
		if !callee.force_inline && chain_nodes > INLINE_AUTO_CHAIN_MAX_NODES {
			return nil
		}
	} else {
		if !inline_expr_self_contained(ret.expr, callee.param_count) {
			return nil
		}
		if !inline_expr_valid(c.program, callee, ret.expr) {
			return nil
		}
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
	if is_chain {
		budget^ -= 1
		return inline_chain_build(c, callee, call.args[:callee.param_count])
	}
	nodes := inline_expr_nodes(callee.stmts[0].expr)
	if nodes > INLINE_FORCE_MAX_NODES {
		return nil
	}
	if !callee.force_inline && nodes > INLINE_AUTO_MAX_NODES {
		return nil
	}
	budget^ -= 1
	return inline_subst_expr(c, callee.stmts[0].expr, call.args[:callee.param_count], callee.param_count)
}

inline_walk_expr :: proc(c: ^Checker, e: ^checked.Expr, caller: int, budget: ^int) -> ^checked.Expr #no_bounds_check {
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

inline_walk_stmt :: proc(c: ^Checker, s: ^checked.Stmt, caller: int, budget: ^int) #no_bounds_check {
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

// --- Statement inlining ----------------------------------------------------
//
// When a call is the whole RHS of an expression/assignment statement, the
// callee body can be spliced into the caller: parameters become fresh caller
// locals initialized from the arguments (evaluated once, in order), every
// callee local is renumbered, and `return` becomes an assignment to a result
// temporary followed by a labeled break out of a wrapping block. The wrapper
// label contains '$', which cannot appear in a user identifier, so it can
// never collide with source labels.

// Fixed wrapper label: nested wrappers with the same label are harmless
// because a labeled break resolves to the innermost matching target.
INLINE_WRAPPER_LABEL :: "__odinc_inline$"

INLINE_MAX_NODES :: 20000
// How many times a freshly spliced body is re-walked for further splicing
// (a #force_inline callee commonly calls other #force_inline helpers, and the
// outer walk never revisits a replacement). The per-proc call budget bounds
// the total expansion; this bounds the nesting depth.
INLINE_SPLICE_MAX_DEPTH :: 4

Inline_State :: struct {
	c:          ^Checker,
	caller:     int,
	calls_left: int,
	nodes_left: int,
	// A #force_inline caller's body is a template pasted into other
	// procedures: keep its own out-of-line copy compact instead of
	// recursively splicing every force-inline callee into it. The callees
	// are still spliced at the real (non-force_inline) call sites that the
	// template expands into.
	no_stmt_splice: bool,
	// Nesting depth of the re-walk of spliced bodies (see
	// INLINE_SPLICE_MAX_DEPTH).
	splice_depth: int,
}

// Validates that a callee body can be copied into another procedure. The copy
// itself is then infallible.
inline_body_valid :: proc(prog: ^checked.Program, callee: ^checked.Procedure, stmts: []^checked.Stmt, depth: int) -> bool {
	if depth > 64 {
		return false
	}
	for s in stmts {
		if s == nil {
			continue
		}
		#partial switch s.kind {
		case .Defer, .Soa_Merge:
			return false
		}
		if s.or_action != 0 || s.label != "" {
			return false
		}
		if s.kind == .Return {
			if s.exprs != nil && len(s.exprs) != len(callee.returns) {
				// A forwarded multi-value call (`return f()` with several
				// results) is not spliced.
				return false
			}
		}
		if (s.kind == .Break || s.kind == .Continue) && s.label != "" {
			return false
		}
		if !inline_expr_valid(prog, callee, s.lhs) || !inline_expr_valid(prog, callee, s.expr) || !inline_expr_valid(prog, callee, s.cond) || !inline_expr_valid(prog, callee, s.switch_base) {
			return false
		}
		for e in s.lhs_list {
			if !inline_expr_valid(prog, callee, e) {
				return false
			}
		}
		for e in s.exprs {
			if !inline_expr_valid(prog, callee, e) {
				return false
			}
		}
		if s.init != nil && !inline_body_valid(prog, callee, {s.init}, depth + 1) {
			return false
		}
		if s.post != nil && !inline_body_valid(prog, callee, {s.post}, depth + 1) {
			return false
		}
		if !inline_body_valid(prog, callee, s.body, depth + 1) || !inline_body_valid(prog, callee, s.else_body, depth + 1) {
			return false
		}
		for cs in s.cases {
			for v in cs.values {
				if !inline_expr_valid(prog, callee, v) {
					return false
				}
			}
			if !inline_body_valid(prog, callee, cs.body, depth + 1) {
				return false
			}
		}
	}
	return true
}

inline_expr_valid :: proc(prog: ^checked.Program, callee: ^checked.Procedure, e: ^checked.Expr) -> bool {
	if e == nil {
		return true
	}
	#partial switch e.kind {
	case .Local:
		if e.local == callee.context_local {
			return false
		}
		if e.local < 0 || e.local >= len(callee.locals) {
			return false
		}
	case .Call:
		// C varargs intrinsics are tied to the frame of the procedure that
		// owns the #c_vararg parameter; moving them into another frame
		// corrupts the argument save area.
		if e.callee >= 0 && e.callee < len(prog.procs) {
			bn := call_base_name(prog.procs[e.callee].name)
			if strings.has_prefix(bn, "c_va_") {
				return false
			}
		}
	case .Or_Return, .Or_Break, .Or_Continue, .Multi_Result, .Variadic_Pack, .Spread, .Frame_Temp, .Alloca, .Reserve_Soa:
		return false
	}
	if !inline_expr_valid(prog, callee, e.left) || !inline_expr_valid(prog, callee, e.right) || !inline_expr_valid(prog, callee, e.low) || !inline_expr_valid(prog, callee, e.high) {
		return false
	}
	for a in e.args {
		if !inline_expr_valid(prog, callee, a) {
			return false
		}
	}
	return true
}

inline_stmt_has_return :: proc(stmts: []^checked.Stmt) -> bool {
	for s in stmts {
		if s == nil {
			continue
		}
		if s.kind == .Return {
			return true
		}
		if inline_stmt_has_return({s.init} if s.init != nil else nil) || inline_stmt_has_return({s.post} if s.post != nil else nil) {
			return true
		}
		if inline_stmt_has_return(s.body) || inline_stmt_has_return(s.else_body) {
			return true
		}
		for cs in s.cases {
			if inline_stmt_has_return(cs.body) {
				return true
			}
		}
	}
	return false
}

// inline_returns_explicit reports whether every return in the body spells out
// all of its results. A return that does not (`return` with named results)
// relies on the callee's result local staying live; the checker normally
// desugars those into explicit local returns, but a shape it leaves alone
// must not be spliced. Explicit returns are fully handled by the result temps.
inline_returns_explicit :: proc(stmts: []^checked.Stmt, n_returns: int) -> bool {
	for s in stmts {
		if s == nil {
			continue
		}
		if s.kind == .Return {
			if n_returns == 1 {
				if s.expr == nil && (s.exprs == nil || len(s.exprs) != 1) {
					return false
				}
			} else if s.exprs == nil || len(s.exprs) != n_returns {
				return false
			}
		}
		if !inline_returns_explicit({s.init} if s.init != nil else nil, n_returns) || !inline_returns_explicit({s.post} if s.post != nil else nil, n_returns) {
			return false
		}
		if !inline_returns_explicit(s.body, n_returns) || !inline_returns_explicit(s.else_body, n_returns) {
			return false
		}
		for cs in s.cases {
			if !inline_returns_explicit(cs.body, n_returns) {
				return false
			}
		}
	}
	return true
}

// Deep-copies an expression into the caller, renumbering locals through
// `remap`. Assumes inline_body_valid has accepted the source.
inline_copy_expr :: proc(st: ^Inline_State, e: ^checked.Expr, remap: []int) -> ^checked.Expr {
	if e == nil {
		return nil
	}
	st.nodes_left -= 1
	if e.kind == .Local {
		out := new_expr(st.c)
		out^ = e^
		out.local = remap[e.local]
		return out
	}
	out := new_expr(st.c)
	out^ = e^
	if out.kind == .String_Literal && out.string_bytes != nil {
		bytes := make([]u8, len(out.string_bytes))
		copy(bytes, out.string_bytes)
		out.string_bytes = bytes
	}
	out.left = inline_copy_expr(st, e.left, remap)
	out.right = inline_copy_expr(st, e.right, remap)
	out.low = inline_copy_expr(st, e.low, remap)
	out.high = inline_copy_expr(st, e.high, remap)
	if e.args != nil {
		args := make([]^checked.Expr, len(e.args))
		for a, i in e.args {
			args[i] = inline_copy_expr(st, a, remap)
		}
		out.args = args
	}
	return out
}

inline_copy_stmt :: proc(st: ^Inline_State, s: ^checked.Stmt, remap: []int, ret_temps: []int) -> ^checked.Stmt {
	st.nodes_left -= 1
	ns := new_stmt(st.c, s.kind, s.pos)
	ns.no_bounds_check = s.no_bounds_check
	ns.no_defer_scope = s.no_defer_scope
	ns.assign_op = s.assign_op
	ns.iter_ref = s.iter_ref
	ns.key_ref = s.key_ref
	ns.is_type_switch = s.is_type_switch
	ns.or_err_index = s.or_err_index
	ns.or_label = s.or_label
	// Absent locals are -1, not 0: leaving the zero value would make the
	// backend treat local 0 as a real loop/key/value binding.
	// A statement kind that does not use these fields leaves them at their
	// zero value, which may be outside the callee's local range; only a local
	// the callee actually has can be remapped.
	ns.local = s.local >= 0 && s.local < len(remap) ? remap[s.local] : -1
	ns.key_local = s.key_local >= 0 && s.key_local < len(remap) ? remap[s.key_local] : -1
	ns.value_local = s.value_local >= 0 && s.value_local < len(remap) ? remap[s.value_local] : -1
	ns.lhs = inline_copy_expr(st, s.lhs, remap)
	ns.expr = inline_copy_expr(st, s.expr, remap)
	ns.cond = inline_copy_expr(st, s.cond, remap)
	ns.switch_base = inline_copy_expr(st, s.switch_base, remap)
	if s.lhs_list != nil {
		ns.lhs_list = make([]^checked.Expr, len(s.lhs_list))
		for e, i in s.lhs_list {
			ns.lhs_list[i] = inline_copy_expr(st, e, remap)
		}
	}
	if s.exprs != nil {
		ns.exprs = make([]^checked.Expr, len(s.exprs))
		for e, i in s.exprs {
			ns.exprs[i] = inline_copy_expr(st, e, remap)
		}
	}
	if s.locals != nil {
		ns.locals = make([]int, len(s.locals))
		for l, i in s.locals {
			ns.locals[i] = remap[l]
		}
	}
	if s.init != nil {
		ns.init = inline_copy_stmt(st, s.init, remap, ret_temps)
	}
	if s.post != nil {
		ns.post = inline_copy_stmt(st, s.post, remap, ret_temps)
	}
	if s.body != nil {
		ns.body = inline_copy_stmt_list(st, s.body, remap, ret_temps)
	}
	if s.else_body != nil {
		ns.else_body = inline_copy_stmt_list(st, s.else_body, remap, ret_temps)
	}
	if s.cases != nil {
		ns.cases = make([]checked.Switch_Case, len(s.cases))
		for cs, i in s.cases {
			ns.cases[i].pos = cs.pos
			ns.cases[i].is_default = cs.is_default
			ns.cases[i].bound_type = cs.bound_type
			ns.cases[i].bound_ref = cs.bound_ref
			ns.cases[i].has_fallthrough = cs.has_fallthrough
			// -1 means "this case binds nothing"; leaving the zero value would
			// claim a binding to local 0.
			ns.cases[i].bound_local = cs.bound_local >= 0 ? remap[cs.bound_local] : -1
			if cs.values != nil {
				ns.cases[i].values = make([]^checked.Expr, len(cs.values))
				for v, vi in cs.values {
					ns.cases[i].values[vi] = inline_copy_expr(st, v, remap)
				}
			}
			if cs.body != nil {
				ns.cases[i].body = inline_copy_stmt_list(st, cs.body, remap, ret_temps)
			}
		}
	}
	return ns
}

inline_copy_stmt_list :: proc(st: ^Inline_State, stmts: []^checked.Stmt, remap: []int, ret_temps: []int) -> []^checked.Stmt {
	if stmts == nil {
		return nil
	}
	out := make([dynamic]^checked.Stmt, 0, len(stmts))
	for s in stmts {
		if s.kind == .Return {
			st.nodes_left -= 1
			// One assignment per result, in declaration order. A bare return
			// of named results is already desugared by the checker into a
			// return of those locals.
			for rt, i in ret_temps {
				src: ^checked.Expr = nil
				if s.exprs != nil && i < len(s.exprs) {
					src = s.exprs[i]
				} else if s.expr != nil && i == 0 {
					src = s.expr
				}
				if src == nil {
					continue
				}
				ns := new_stmt(st.c, .Assign, s.pos)
				ns.assign_op = .Set
				ns.lhs = new_expr(st.c)
				ns.lhs.kind = .Local
				ns.lhs.type = st.c.procedure.locals[rt].type
				ns.lhs.local = rt
				ns.expr = inline_copy_expr(st, src, remap)
				append(&out, ns)
			}
			br := new_stmt(st.c, .Break, s.pos)
			br.label = INLINE_WRAPPER_LABEL
			append(&out, br)
			continue
		}
		append(&out, inline_copy_stmt(st, s, remap, ret_temps))
	}
	return out[:]
}

// Attempts to splice the callee body of `s.expr` in place of the statement.
// Returns the replacement statement list when successful.
inline_try_stmt :: proc(st: ^Inline_State, s: ^checked.Stmt) -> (repl: []^checked.Stmt, ok: bool) {
	if st.calls_left <= 0 || st.nodes_left <= 0 {
		return nil, false
	}
	call := s.expr
	is_multi := false
	#partial switch s.kind {
	case .Expr:
	case .Init_Local:
		if s.local < 0 {
			return nil, false
		}
	case .Assign:
		if s.assign_op != .Set || s.lhs == nil || (s.lhs.kind != .Local && s.lhs.kind != .Global) {
			return nil, false
		}
	case .Multi_Assign:
		if s.assign_op != .Set || len(s.exprs) != 1 || len(s.lhs_list) == 0 {
			return nil, false
		}
		// The targets' addresses must not depend on the call: after splicing
		// they are evaluated after the body instead of before the call.
		for lhs in s.lhs_list {
			if lhs.kind != .Local && lhs.kind != .Global {
				return nil, false
			}
		}
		call = s.exprs[0]
		is_multi = true
	case .Init_Locals:
		// 'a, b := f()' with inferred types declares the locals first and
		// then initializes them from the call.
		if len(s.exprs) != 1 || len(s.locals) == 0 {
			return nil, false
		}
		call = s.exprs[0]
		is_multi = true
	case:
		return nil, false
	}
	if call == nil || call.kind != .Call || call.left != nil || call.single_optional {
		return nil, false
	}
	// or_return/or_break/or_continue at the call site: the error edge must
	// stay on the call, so the statement is left alone.
	if s.or_action != 0 || s.or_err_index >= 0 {
		return nil, false
	}
	pi := call.callee
	if pi < 0 || pi >= len(st.c.program.procs) || pi == st.caller {
		return nil, false
	}
	callee := &st.c.program.procs[pi]
	if callee.force_no_inline || callee.is_foreign || callee.is_asm || callee.is_stub || callee.is_builtin_wrapper || inline_callee_is_intrinsic(callee.name) {
		return nil, false
	}
	if callee.is_variadic || callee.optional_ok || callee.is_init || callee.is_fini || callee.is_never || callee.deferred_kind != .None {
		return nil, false
	}
	if is_multi {
		n_targets := s.kind == .Init_Locals ? len(s.locals) : len(s.lhs_list)
		if len(callee.returns) != n_targets {
			return nil, false
		}
	} else {
		if len(callee.returns) > 1 {
			return nil, false
		}
	}
	if len(callee.static_globals) > 0 {
		return nil, false
	}
	if call.args == nil && callee.param_count > 0 {
		return nil, false
	}
	for i in 0 ..< callee.param_count {
		if call.args[i] == nil {
			return nil, false
		}
	}
	// Reference/static/SOA-view locals carry checker-level meaning that a
	// plain caller local would not reproduce.
	for loc in callee.locals {
		if loc.is_ref || loc.is_static || loc.is_soa_for_ref || loc.by_ptr {
			return nil, false
		}
	}
	// A named result is an ordinary callee local in the spliced body. Only
	// splice when every return spells out its results, so the result temps get
	// exactly the values a real call would return.
	for ret in callee.returns {
		if ret.local >= 0 && !inline_returns_explicit(callee.stmts[:], len(callee.returns)) {
			return nil, false
		}
	}
	// Automatic splicing is limited to tiny helpers (the math/bits add/mul
	// shape): their call frame, argument shuffle and result copies cost more
	// than their body, but duplicating larger bodies would only bloat code.
	// Explicit #force_inline callees are spliced regardless of size, except
	// inside another #force_inline body (see Inline_State.no_stmt_splice).
	if st.no_stmt_splice && callee.force_inline {
		return nil, false
	}
	// A void callee is spliced only when explicitly requested: its call is
	// often just a marker for a side effect, and splicing it can expose
	// address-taken locals to later passes in shapes they do not expect.
	if !callee.force_inline && (len(callee.returns) == 0 || inline_stmt_nodes(callee.stmts[:]) > INLINE_AUTO_STMT_MAX_NODES) {
		return nil, false
	}
	if !inline_body_valid(st.c.program, callee, callee.stmts[:], 0) {
		return nil, false
	}
	st.calls_left -= 1

	// Allocate caller locals for every callee local, initializing parameters
	// from the arguments in declaration order (arguments evaluate once).
	// Non-parameter locals are zero-initialized exactly like the callee's own
	// prologue would: a spliced path that reads a local before assigning it
	// (e.g. a named result on a branch that returns early) must see zero, not
	// whatever the caller's stack slot held.
	remap := make([]int, len(callee.locals))
	defer delete(remap)
	prefix := make([dynamic]^checked.Stmt, 0, len(callee.locals) + len(callee.returns))
	defer delete(prefix)
	for i in 0 ..< len(callee.locals) {
		loc := callee.locals[i]
		if i == callee.context_local {
			remap[i] = -1
			continue
		}
		if i < callee.param_count {
			// A parameter the callee only reads needs no copy: point it at
			// the caller's value.
			if ai := inline_param_alias_arg(st, call, callee, i); ai >= 0 {
				remap[i] = ai
				continue
			}
		}
		ni := len(st.c.procedure.locals)
		append(&st.c.procedure.locals, loc)
		remap[i] = ni
		if i < callee.param_count {
			pst := new_stmt(st.c, .Init_Local, s.pos)
			pst.local = ni
			pst.expr = call.args[i]
			append(&prefix, pst)
		} else {
			zst := new_stmt(st.c, .Init_Local, s.pos)
			zst.local = ni
			append(&prefix, zst)
		}
	}
	// One caller temp per result; returns assign them in declaration order.
	ret_temps := make([]int, len(callee.returns))
	defer delete(ret_temps)
	for ret, i in callee.returns {
		rt := len(st.c.procedure.locals)
		append(&st.c.procedure.locals, checked.Local{name = "", type = ret.type, pos = s.pos})
		ret_temps[i] = rt
		// A return path that assigns nothing (the callee's named result was
		// never set) yields the result's zero value, as in a real call.
		zst := new_stmt(st.c, .Init_Local, s.pos)
		zst.local = rt
		append(&prefix, zst)
	}
	has_return := inline_stmt_has_return(callee.stmts[:])
	body := inline_copy_stmt_list(st, callee.stmts[:], remap, ret_temps)

	out := make([dynamic]^checked.Stmt, 0, len(prefix) + len(body) + 2)
	for ps in prefix {
		append(&out, ps)
	}
	if has_return || len(ret_temps) > 0 {
		wrapper := new_stmt(st.c, .Block, s.pos)
		wrapper.label = INLINE_WRAPPER_LABEL
		wrapper.body = body
		append(&out, wrapper)
	} else {
		for bs in body {
			append(&out, bs)
		}
		delete(body)
	}
	if len(ret_temps) > 0 {
		#partial switch s.kind {
		case .Expr:
			// Result is unused; nothing to assign.
		case .Init_Local:
			tmp := new_expr(st.c)
			tmp.kind = .Local
			tmp.type = st.c.procedure.locals[ret_temps[0]].type
			tmp.local = ret_temps[0]
			fs := new_stmt(st.c, .Init_Local, s.pos)
			fs.local = s.local
			fs.expr = tmp
			fs.no_bounds_check = s.no_bounds_check
			append(&out, fs)
		case .Assign:
			tmp := new_expr(st.c)
			tmp.kind = .Local
			tmp.type = st.c.procedure.locals[ret_temps[0]].type
			tmp.local = ret_temps[0]
			fs := new_stmt(st.c, .Assign, s.pos)
			fs.assign_op = .Set
			fs.lhs = s.lhs
			fs.expr = tmp
			fs.no_bounds_check = s.no_bounds_check
			append(&out, fs)
		case .Multi_Assign, .Init_Locals:
			fs := new_stmt(st.c, s.kind, s.pos)
			if s.kind == .Multi_Assign {
				fs.assign_op = .Set
				fs.lhs_list = s.lhs_list
			} else {
				fs.locals = s.locals
			}
			fs.exprs = make([]^checked.Expr, len(ret_temps))
			for rt, i in ret_temps {
				tmp := new_expr(st.c)
				tmp.kind = .Local
				tmp.type = st.c.procedure.locals[rt].type
				tmp.local = rt
				fs.exprs[i] = tmp
			}
			fs.no_bounds_check = s.no_bounds_check
			append(&out, fs)
		}
	}
	// The spliced body may call further #force_inline helpers (re_bit calls
	// re_bit_local): the outer walk never revisits a replacement, so re-walk
	// it here. The call budget bounds the total expansion and splice_depth
	// the nesting.
	if st.splice_depth < INLINE_SPLICE_MAX_DEPTH {
		st.splice_depth += 1
		rw := inline_stmt_list(st, out[:])
		st.splice_depth -= 1
		if raw_data(rw) != raw_data(out[:]) {
			delete(out)
			return rw, true
		}
	}
	return out[:], true
}

// Rewrites a statement list, splicing inlined callee bodies where possible.
// The returned slice may be the input slice, or a newly allocated one (the
// caller owns and frees the old one in that case).
inline_stmt_list :: proc(st: ^Inline_State, stmts: []^checked.Stmt) -> []^checked.Stmt #no_bounds_check {
	if stmts == nil {
		return nil
	}
	out: [dynamic]^checked.Stmt
	using_out := false
	for s, i in stmts {
		if s == nil {
			if using_out {
				append(&out, s)
			}
			continue
		}
		// Deferred bodies run later at scope exit; splicing statements there
		// buys nothing and makes defer bookkeeping harder to reason about.
		if s.kind == .Defer {
			if using_out {
				append(&out, s)
			}
			continue
		}
		// Recurse into nested statement lists first.
		if s.body != nil {
			nb := inline_stmt_list(st, s.body)
			if raw_data(nb) != raw_data(s.body) {
				delete(s.body)
				s.body = nb
			}
		}
		if s.else_body != nil {
			nb := inline_stmt_list(st, s.else_body)
			if raw_data(nb) != raw_data(s.else_body) {
				delete(s.else_body)
				s.else_body = nb
			}
		}
		for ci in 0 ..< len(s.cases) {
			nb := inline_stmt_list(st, s.cases[ci].body)
			if raw_data(nb) != raw_data(s.cases[ci].body) {
				delete(s.cases[ci].body)
				s.cases[ci].body = nb
			}
		}
		if repl, ok := inline_try_stmt(st, s); ok {
			if !using_out {
				out = make([dynamic]^checked.Stmt, 0, len(stmts) + 4)
				for prev in stmts[:i] {
					append(&out, prev)
				}
				using_out = true
			}
			for r in repl {
				append(&out, r)
			}
			delete(repl)
			continue
		}
		if using_out {
			append(&out, s)
		}
	}
	if !using_out {
		return stmts
	}
	return out[:]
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
		st: Inline_State
		st.c = c
		st.caller = pi
		st.calls_left = INLINE_MAX_PER_PROC
		st.nodes_left = INLINE_MAX_NODES
		st.no_stmt_splice = p.force_inline
		rewritten := inline_stmt_list(&st, p.stmts[:])
		if raw_data(rewritten) != raw_data(p.stmts[:]) {
			new_stmts := make([dynamic]^checked.Stmt, 0, len(rewritten))
			for s in rewritten {
				append(&new_stmts, s)
			}
			delete(rewritten)
			delete(p.stmts)
			p.stmts = new_stmts
		}
	}
	c.procedure = nil
}
