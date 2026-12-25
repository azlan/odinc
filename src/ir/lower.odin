package ir

import "../arena"
import "../checked"
import "../types"
import "core:fmt"
import "core:os"

// Lowering from the checked tree to the IR (M8.1 subset).
//
// Covered: straight-line scalar code (integer/float/bool literals, scalar
// locals via alloca/load/store, arithmetic/bitwise/comparison/unary ops,
// assignments and compound assignments, simple multi-assignments), if/else,
// direct calls with scalar arguments and at most one scalar result, scalar
// returns including named results, and short-circuit && / ||.
//
// Anything else - aggregates, strings/slices/pairs, defer, or-return, loops,
// switches, foreign calls, multi-returns - fails cleanly with a reason. The
// caller (a future SSA backend driver) would fall back to the direct emitter.
//
// Lowered procedures are indexed by checked procedure index; each is lowered
// lazily on first use, exactly like the compiler is demand-driven elsewhere.

Lower_State :: enum u8 { Not_Lowered, Lowered, Failed, Released }

Lower_Module :: struct {
	tt:         ^types.Table, // borrowed from program
	program:    ^checked.Program,
	functions:  []Function,
	states:     []Lower_State,
	reasons:    []string,
	main_index: int,
}

lower_module_init :: proc(m: ^Lower_Module, program: ^checked.Program) {
	m.tt = &program.types
	m.program = program
	m.functions = make([]Function, len(program.procs))
	m.states = make([]Lower_State, len(program.procs))
	m.reasons = make([]string, len(program.procs))
	m.main_index = -1
	for &p, i in program.procs {
		if p.name == "main" {
			m.main_index = i
			break
		}
	}
}

lower_module_destroy :: proc(m: ^Lower_Module) {
	for &fn, i in m.functions {
		if m.states[i] == .Lowered || m.states[i] == .Failed {
			function_destroy(&fn)
		}
	}
	for reason in m.reasons {
		if reason != "" {
			delete(reason)
		}
	}
	delete(m.functions)
	delete(m.states)
	delete(m.reasons)
	m^ = Lower_Module{}
}

// lower_module_proc_release frees procedure `index`'s IR after it has been
// emitted or when the SSA planner decides it never will be: a compiler-sized
// program keeps thousands of lowered functions alive otherwise and the
// whole-module SSA build runs out of memory. The procedure is never emitted
// twice, so nothing re-reads it.
lower_module_proc_release :: proc(m: ^Lower_Module, index: int) {
	if index < 0 || index >= len(m.functions) {
		return
	}
	if m.states[index] != .Lowered {
		return
	}
	function_destroy(&m.functions[index])
	m.states[index] = .Released
}

// lower_module_proc lowers procedure `index` on demand and returns its IR.
// The returned pointer is stable for the lifetime of the module.
lower_module_proc :: proc(m: ^Lower_Module, index: int) -> (fn: ^Function, ok: bool, reason: string) {
	if index < 0 || index >= len(m.functions) {
		return nil, false, "no such procedure"
	}
	switch m.states[index] {
	case .Lowered:
		return &m.functions[index], true, ""
	case .Failed:
		return nil, false, m.reasons[index]
	case .Released:
		// The IR was freed after the procedure was emitted or declined (it
		// is never emitted twice).
		return nil, false, "IR already released"
	case .Not_Lowered:
	}
	ok2, reason2 := lower_procedure(m.tt, m.program, &m.program.procs[index], &m.functions[index])
	if ok2 {
		m.states[index] = .Lowered
		return &m.functions[index], true, ""
	}
	if reason2 == "" {
		reason2 = fmt.aprintf("lowering failed")
	}
	m.states[index] = .Failed
	m.reasons[index] = reason2
	return nil, false, reason2
}

@(private)
Loop_Target :: struct {
	break_bb:    Block_ID,
	continue_bb: Block_ID,
	label:       string,
	// A break-only target (switch, labeled block/if): an unlabeled `continue`
	// skips it (it has no continue target of its own).
	is_break_only: bool,
	// True for loops and switches, the constructs an unlabeled `break` leaves.
	// A labeled if/block is only reachable with `break label`.
	unlabeled_break: bool,
	// Number of active defers when this target was entered: break/continue
	// run every defer above it before jumping (the direct emitter's rule).
	defer_mark: int,
}

@(private)
Lowerer :: struct {
	tt:         ^types.Table,
	program:    ^checked.Program,
	pd:         ^checked.Procedure,
	b:          Builder,
	fn:         ^Function,
	entry:      Block_ID,
	local_addr: []Value_ID, // alloca per checked local (INVALID = none/unsupported)
	// Hidden result-buffer pointer of a multi-return procedure (INVALID for
	// the ordinary single-result ABI).
	multi_out: Value_ID,
	loops:      [dynamic]Loop_Target,
	// Active defer statements (compile-time stack, mirroring Proc_Builder's).
	defers:     [dynamic]^checked.Stmt,
	// defer_ctx[i] is the address of the context copy captured when
	// defers[i] was registered (INVALID_VALUE = none): Odin defers run
	// with the context as of the defer statement.
	defer_ctx:  [dynamic]Value_ID,
	// `#branch_location`: position of the branch statement whose defers are
	// being lowered, read by the branch-location expression.
	branch_pos:       int,
	branch_pos_valid: bool,
	// Deferred entries registered by an @(deferred_in) call (e.g. the
	// mutex_unlock of sync.mutex_guard), keyed by their synthetic defer stmt:
	// the call's argument values are captured at the call site and replayed
	// on every exit path.
	deferred_calls: map[^checked.Stmt]Deferred_Call,
	// Process-independent image id per type (types.type_image_id), memoized
	// for this procedure: type ids baked into the emitted code (any headers,
	// typeid literals, type-assert targets) must not depend on the local
	// table layout.
	image_ids: map[types.ID]u64,
	// Result buffers of multi-result calls already materialized, keyed by
	// the underlying call expression: sema expands a spread call
	// (`use2(pair())`, a struct/array literal field, a variadic pack entry)
	// into one Multi_Result extract per result, all sharing the call node,
	// and the call must run exactly once (the direct emitter's
	// get_multi_call_buffer cache). The extracts may live in several
	// statements (a spread into call arguments desugars to one Init_Local per
	// bound slot), so the map spans the procedure like the direct emitter's;
	// a replayed defer gets a fresh map so its calls re-evaluate in its own
	// block.
	multi_buffers: map[^checked.Expr]Value_ID,
	// Fallthrough target of the case body currently being lowered
	// (INVALID_BLOCK outside a switch case).
	fallthrough_bb: Block_ID,
	// Defer mark of that case body: `fallthrough` runs the case's defers
	// before jumping to the next case, like the direct emitter's textual
	// emission just before the next case's body.
	fallthrough_defer_mark: int,
	// The procedure (or an enclosing statement) carries #no_bounds_check:
	// indexing and slicing must not emit trap blocks, matching the direct
	// emitter.
	no_bounds_check: bool,
	failed:     bool,
	// ODINC_DEBUG_IR_COLLECT debug mode: unsupported expression kinds seen so far,
	// reported once each and lowered as Undef instead of failing.
	unsupported_seen: [dynamic]checked.Expr_Kind,
	reason:     string, // owned (fmt.aprintf) when set
	terminated: bool,   // current block already has its terminator
	// Entry parameter carrying the incoming context pointer (^Context) when
	// the procedure ABI passes one; INVALID otherwise.
	ctx_param: Value_ID,
	// Types (distinct-resolved) on the current inline deep-equality
	// expansion path: lower_eq_addr_check pushes each type it expands and
	// pops it on the way out. A repeat is a cyclic type graph (union ->
	// struct -> []elem -> elem struct -> the same union) whose inline
	// expansion has no compile-time base case, so it cuts over to the
	// per-type equality helper instead of recursing forever. Exceeding
	// the array depth cuts over the same way, which is always safe.
	eq_stack: [64]types.ID,
	eq_depth: int,
}

@(private)
lower_fail :: proc(l: ^Lowerer, reason: string) {
	if !l.failed {
		l.failed = true
		l.reason = fmt.aprintf("%s", reason)
	}
}

@(private)
lower_failf :: proc(l: ^Lowerer, format: string, args: ..any) {
	if !l.failed {
		l.failed = true
		l.reason = fmt.aprintf(format, ..args)
	}
}

// --- Defers ---
//
// Defers are kept on a compile-time stack exactly like the direct emitter's
// Proc_Builder.defers. Each scope records the stack length on entry; normal
// fallthrough emits and pops the defers above the mark, while return/break/
// continue emit them above the target mark without popping (other paths still
// need the compile-time list). The IR CFG is linear per path, so a scope that
// already terminated merely truncates its deferred entries.

// Deferred_Call is the captured call of an @(deferred_*) procedure: the
// callee and its already-evaluated argument values.
@(private)
Deferred_Call :: struct {
	callee: int,
	args:   []Value_ID,
}

// capture_context copies the current context slot into a fresh alloca and
// returns its address (INVALID_VALUE when the procedure has no context
// local). Deferred statements capture the context at their defer
// statement, mirroring the reference backend's context stack.
@(private)
capture_context :: proc(l: ^Lowerer) -> Value_ID {
	ca := context_addr(l)
	if ca == INVALID_VALUE || l.pd.context_local < 0 {
		return INVALID_VALUE
	}
	ty := l.pd.locals[l.pd.context_local].type
	size := types.size_of(l.tt, ty)
	if size <= 0 {
		return INVALID_VALUE
	}
	captured := alloca_object(l, ty)
	blit(&l.b, captured, ca, i64(size))
	return captured
}

// register_defer queues a deferred statement together with the context
// captured at this point.
@(private)
register_defer :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	append(&l.defers, stmt)
	append(&l.defer_ctx, capture_context(l))
}

// register_deferred_call queues a call to `target` with the given argument
// values at the end of the current scope (an @(deferred_*) call's pairing).
@(private)
register_deferred_call :: proc(l: ^Lowerer, target: int, args: []Value_ID) {
	if target < 0 || target >= len(l.program.procs) {
		return
	}
	saved := make([]Value_ID, len(args))
	copy(saved, args)
	key := new(checked.Stmt)
	key.kind = .Defer
	l.deferred_calls[key] = Deferred_Call{callee = target, args = saved}
	register_defer(l, key)
}

// deferred_call_unsupported reports (and fails the procedure on) a deferred
// call kind the lowering cannot replay; every kind the direct emitter queues
// (@(deferred_in), @(deferred_out), @(deferred_in_out) and their by-pointer
// forms) is supported.
@(private)
deferred_call_unsupported :: proc(l: ^Lowerer, callee: ^checked.Procedure) -> bool {
	if callee.deferred_kind == .None {
		return false
	}
	#partial switch callee.deferred_kind {
	case .In, .Out, .In_Out, .In_By_Ptr, .Out_By_Ptr, .In_Out_By_Ptr:
		if callee.deferred_proc >= 0 && callee.deferred_proc < len(l.program.procs) {
			return false
		}
	}
	lower_failf(l, "unsupported deferred call kind (%s)", callee.name)
	return true
}

// capture_deferred_args stages the first `n` argument values of a call for
// replay by a deferred call. Memory-class arguments are copied: the deferred
// call runs at scope exit, after the source object may have changed (the
// direct emitter stages copies for the same reason). Value-class arguments are
// SSA values and immutable, so they are captured as they are. The checked
// argument type, not the IR value type, decides the copy: an aggregate value
// is represented by a ^T-typed address, but its logical type is T.
@(private)
capture_deferred_args :: proc(l: ^Lowerer, args: []Value_ID, exprs: []^checked.Expr, n: int) -> []Value_ID {
	saved := make([]Value_ID, n)
	for i in 0 ..< n {
		v := args[i]
		ty := exprs[i].type
		if value_class(l.tt, ty) == .Mem {
			tmp := alloca_object(l, ty)
			blit(&l.b, tmp, v, i64(types.size_of(l.tt, ty)))
			v = tmp
		}
		saved[i] = v
	}
	return saved
}

// capture_deferred_ptr_args is capture_deferred_args for the by-pointer
// deferred kinds: each captured input is passed as an address of its own
// call-site copy (the paired procedure's parameter is ^T, not T). The checked
// argument type, not the IR value type, decides the copy: an aggregate value
// is represented by a ^T-typed address, but its logical type is T.
@(private)
capture_deferred_ptr_args :: proc(l: ^Lowerer, args: []Value_ID, exprs: []^checked.Expr, n: int) -> []Value_ID {
	saved := make([]Value_ID, n)
	for i in 0 ..< n {
		saved[i] = deferred_ptr_arg(l, args[i], exprs[i].type)
	}
	return saved
}

// deferred_ptr_arg stages `v` (of type `ty`) in a fresh frame object and
// returns its address, for by-pointer deferred procedures. The copy pins the
// value as it was when the call returned: the deferred procedure runs at scope
// exit, after the source object may have changed (the direct emitter stages
// frame temps for the same reason).
@(private)
deferred_ptr_arg :: proc(l: ^Lowerer, v: Value_ID, ty: types.ID) -> Value_ID {
	tmp := alloca_object(l, ty)
	if value_class(l.tt, ty) == .Mem {
		blit(&l.b, tmp, v, i64(types.size_of(l.tt, ty)))
	} else {
		store(&l.b, tmp, v)
	}
	return tmp
}

// deferred_result_arg prepares one captured result value of type `st` for the
// deferred call's parameter `pt`, mirroring the direct emitter's frame-temp
// staging: the staged bytes are consumed as the parameter type. A memory-class
// parameter takes a copy of the result as its address; a value-class parameter
// takes the value itself when the ABI class and size agree. Anything else fails
// the lowering cleanly instead of emitting a call the direct emitter would not
// make (or would make with reinterpreted bytes).
@(private)
deferred_result_arg :: proc(l: ^Lowerer, v: Value_ID, st, pt: types.ID) -> (Value_ID, bool) {
	vc := value_class(l.tt, st)
	pc := value_class(l.tt, pt)
	if vc == .Mem || pc == .Mem {
		if vc == .Mem && pc == .Mem && st == pt {
			tmp := alloca_object(l, st)
			blit(&l.b, tmp, v, i64(types.size_of(l.tt, st)))
			return tmp, true
		}
		lower_failf(l, "deferred call parameter %s does not match result %s", types.name_of(l.tt, pt), types.name_of(l.tt, st))
		return INVALID_VALUE, false
	}
	if vc != pc || types.size_of(l.tt, st) != types.size_of(l.tt, pt) {
		lower_failf(l, "deferred call parameter %s does not match result %s", types.name_of(l.tt, pt), types.name_of(l.tt, st))
		return INVALID_VALUE, false
	}
	return v, true
}

// deferred_result_supported reports whether a single-result call of `rt` can
// feed its result to a deferred call at all: the direct emitter only queues a
// single-result deferred call for integer-like scalars returned in registers
// (no sret, no float, string or aggregate result). The other shapes keep the
// procedure on the direct emitter instead of silently dropping the call.
@(private)
deferred_result_supported :: proc(l: ^Lowerer, rt: types.ID) -> bool {
	if rt == types.INVALID {
		return false
	}
	if types.size_of(l.tt, rt) == 0 {
		return false
	}
	k := types.kind_of(l.tt, rt)
	return types.is_integer_kind(k) || k == .Bool || k == .F16
}

// deferred_ptr_result_supported reports whether a single-result call of `rt`
// can feed a by-pointer deferred call: the direct emitter stages integer-like
// scalars and aggregate/header results (including the sret buffer) and passes
// their address, but silently drops a float scalar, so the lowering fails that
// shape instead of queuing a call the direct emitter would not make.
@(private)
deferred_ptr_result_supported :: proc(l: ^Lowerer, rt: types.ID) -> bool {
	if rt == types.INVALID {
		return false
	}
	k := types.kind_of(l.tt, rt)
	if types.is_integer_kind(k) || k == .Bool || k == .F16 {
		return true
	}
	#partial switch k {
	case .String, .Slice, .Any, .Soa_Pointer, .Struct, .Array, .Union, .Complex64, .Complex128, .Simd, .Dynamic, .Map, .Quaternion64, .Quaternion128, .Quaternion256, .Soa, .Matrix:
		return true
	}
	return false
}

// capture_deferred_results stages each result slot of a multi-return call's
// buffer for the deferred call, starting at parameter `first_param`. With
// `by_ptr`, each result is passed as the address of its call-site copy.
@(private)
capture_deferred_results :: proc(l: ^Lowerer, target: int, buf: Value_ID, ret_types: []types.ID, first_param: int, by_ptr: bool = false) -> []Value_ID {
	t := &l.program.procs[target]
	n := len(ret_types)
	if first_param + n > t.param_count {
		n = max(t.param_count - first_param, 0)
	}
	out := make([]Value_ID, n)
	cursor := 0
	for i in 0 ..< n {
		rt := ret_types[i]
		off := multi_return_slot_offset(l.tt, rt, &cursor)
		v := slot_value(l, buf, off, rt)
		if by_ptr {
			out[i] = deferred_ptr_arg(l, v, rt)
			continue
		}
		arg, ok := deferred_result_arg(l, v, rt, t.locals[first_param + i].type)
		if !ok {
			delete(out)
			return nil
		}
		out[i] = arg
	}
	return out
}

// register_deferred_out_call queues the paired procedure of an
// @(deferred_out)/@(deferred_in_out) call after the call: the captured input
// values (in_out only) followed by the results, capped at the target's
// parameter count.
@(private)
register_deferred_out_call :: proc(l: ^Lowerer, target: int, in_args, ret_args: []Value_ID) {
	t := &l.program.procs[target]
	args := make([dynamic]Value_ID, 0, t.param_count)
	defer delete(args)
	for v in in_args {
		if len(args) >= t.param_count {
			break
		}
		append(&args, v)
	}
	for v in ret_args {
		if len(args) >= t.param_count {
			break
		}
		append(&args, v)
	}
	register_deferred_call(l, target, args[:])
}

// lower_deferred_call replays a captured deferred call on one exit path.
@(private)
lower_deferred_call :: proc(l: ^Lowerer, dc: Deferred_Call) {
	target := &l.program.procs[dc.callee]
	has_context := target.has_context
	args := make([]Value_ID, len(dc.args) + (1 if has_context else 0))
	defer delete(args)
	copy(args, dc.args)
	if has_context {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_fail(l, "deferred call needs a context this procedure has none for")
			return
		}
		args[len(dc.args)] = ctx
	}
	callee_v := proc_addr(&l.b, types.RAWPTR, dc.callee)
	ret_types := make([]types.ID, len(target.returns))
	defer delete(ret_types)
	for r, i in target.returns {
		ret_types[i] = r.type
	}
	if len(ret_types) == 1 && proc_type_uses_sret(l.tt, ret_types[0]) {
		buf := alloca_object(l, ret_types[0])
		call_multi(&l.b, callee_v, args, buf)
		return
	}
	if len(ret_types) > 1 {
		buf := alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
		call_multi(&l.b, callee_v, args, buf)
		return
	}
	ret_type: types.ID = types.INVALID
	if len(target.returns) == 1 {
		ret_type = target.returns[0].type
	}
	if types.kind_of(l.tt, ret_type) == .Void {
		ret_type = types.INVALID
	}
	_ = call(&l.b, callee_v, args, ret_type)
}

@(private)
lower_defer_stmt :: proc(l: ^Lowerer, d: ^checked.Stmt, ctx: Value_ID = INVALID_VALUE) {
	// Run the deferred statement with the context captured at its defer
	// statement, then restore the context in effect at this exit point.
	ca := context_addr(l)
	saved: Value_ID = INVALID_VALUE
	size: i64 = 0
	if ctx != INVALID_VALUE && ca != INVALID_VALUE && !l.failed && !l.terminated {
		ty := l.pd.locals[l.pd.context_local].type
		size = i64(types.size_of(l.tt, ty))
		if size > 0 {
			saved = alloca_object(l, ty)
			blit(&l.b, saved, ca, size)
			blit(&l.b, ca, ctx, size)
		}
	}
	// A deferred statement is replayed on every exit path: give the replay a
	// fresh multi-result call buffer map so its calls re-evaluate in this
	// block instead of reading a buffer materialized by another path, then
	// restore the enclosing one (see Lowerer.multi_buffers).
	saved_multi := l.multi_buffers
	l.multi_buffers = nil
	defer {
		delete(l.multi_buffers)
		l.multi_buffers = saved_multi
	}
	if dc, is_deferred_call := l.deferred_calls[d]; is_deferred_call {
		lower_deferred_call(l, dc)
	} else if d.expr != nil {
		_ = lower_expr(l, d.expr)
	} else {
		mark := len(l.defers)
		for s in d.body {
			if l.failed || l.terminated {
				break
			}
			lower_stmt(l, s)
		}
		if !l.failed {
			emit_and_pop_defers(l, mark)
		}
	}
	if saved != INVALID_VALUE && !l.failed && !l.terminated {
		blit(&l.b, ca, saved, size)
	}
}

@(private)
emit_defers_above :: proc(l: ^Lowerer, mark: int, branch_pos: int = -1) {
	prev_pos := l.branch_pos
	prev_valid := l.branch_pos_valid
	if branch_pos >= 0 {
		l.branch_pos = branch_pos
		l.branch_pos_valid = true
	}
	defer {
		l.branch_pos = prev_pos
		l.branch_pos_valid = prev_valid
	}
	count := len(l.defers)
	for i := count - 1; i >= mark; i -= 1 {
		if l.failed {
			return
		}
		lower_defer_stmt(l, l.defers[i], l.defer_ctx[i])
	}
}

@(private)
emit_and_pop_defers :: proc(l: ^Lowerer, mark: int) {
	for len(l.defers) > mark {
		if l.failed {
			return
		}
		idx := len(l.defers) - 1
		d := l.defers[idx]
		ctx := l.defer_ctx[idx]
		resize(&l.defers, idx)
		resize(&l.defer_ctx, idx)
		lower_defer_stmt(l, d, ctx)
	}
}

@(private)
truncate_defers :: proc(l: ^Lowerer, mark: int) {
	m := max(mark, 0)
	if len(l.defers) > m {
		resize(&l.defers, m)
		resize(&l.defer_ctx, m)
	}
}

// is_boolean_type reports whether a type is a boolean: `bool` or one of the
// distinct b8/b16/b32/b64 forms (distinct over an integer kind).
@(private)
is_boolean_type :: proc(tt: ^types.Table, id: types.ID) -> bool {
	if types.kind_of(tt, id) == .Bool {
		return true
	}
	if !types.is_distinct(tt, id) {
		return false
	}
	name := types.name_of(tt, id)
	return name == "b8" || name == "b16" || name == "b32" || name == "b64"
}

// simd_lane_signed reports whether a SIMD type's lanes are signed integers
// (through distincts).
@(private)
simd_lane_signed :: proc(tt: ^types.Table, id: types.ID) -> bool {
	t := id
	for types.is_distinct(tt, t) {
		t = types.elem_of(tt, t)
	}
	return types.is_signed_integer(tt, types.elem_of(tt, t))
}

// proc_type_uses_sret reports whether a single-result procedure returns its
// result through a hidden pointer. It must be exactly the classifier the
// emitter uses (classify_arguments -> types.return_uses_memory): a result that
// is MEMORY by the SysV rules (larger than 16 bytes, or an aggregate with an
// unaligned field) goes through the hidden pointer, while bare vectors up to
// 64 bytes stay in XMM registers.
@(private)
proc_type_uses_sret :: proc(tt: ^types.Table, ret_type: types.ID) -> bool {
	if ret_type == types.INVALID {
		return false
	}
	if types.return_uses_memory(tt, ret_type) {
		return true
	}
	// The SSA value model carries at most one 16-byte XMM word for a vector
	// value: a 32- or 64-byte vector returned in xmm0:xmm1 (or
	// xmm0..xmm3) cannot be represented, so the IR keeps the hidden result
	// buffer for it. The direct emitter uses the register return; a
	// procedure mixing the two conventions must not be emitted natively.
	if types.kind_of(tt, ret_type) == .Simd && types.size_of(tt, ret_type) > 16 {
		return true
	}
	return false
}

// runtime_type_info_helper reports whether a base:runtime procedure is one of
// the type reflection helpers whose ordinary Odin bodies the SSA backend can
// lower. Every runtime procedure is flagged a builtin wrapper; these four have
// no compiler-lowered shape (the direct emitter emits their bodies as
// written), so lowering them is safe as long as their bodies stay in the
// subset.
@(private)
runtime_type_info_helper :: proc(name: string) -> bool {
	for base in ([4]string{"type_info_base", "type_info_core", "typeid_base", "typeid_core"}) {
		if len(name) > len(base) + 1 && name[len(name) - len(base) - 1] == '$' && name[len(name) - len(base):] == base {
			return true
		}
	}
	return false
}

// builtin_stub_lowerable reports whether a compiler-builtin stub's checked
// body can be lowered. Every direct call site of these is expanded inline by
// the backend, so the stub is dead code, but lowering its trivial body keeps
// whole-program SSA coverage complete (the differential tests require zero
// per-procedure fallbacks).
@(private)
builtin_stub_lowerable :: proc(name: string) -> bool {
	if cva_stub_name(name) {
		return true
	}
	switch name {
	case "__builtin$stack_pointer", "__builtin$frame_address", "__builtin$return_address", "__builtin$address_of_return_address",
	     "__builtin$read_cycle_counter", "__builtin$x86_cpuid", "__builtin$x86_xgetbv",
	     "__builtin$debug_trap", "__builtin$valgrind_client_request":
		return true
	}
	return false
}

// lower_procedure lowers one checked procedure into `fn` (initialized here).
// Returns false with a reason when the procedure uses an unsupported construct.
// The reason string is allocated and owned by the caller.
lower_procedure :: proc(tt: ^types.Table, program: ^checked.Program, pd: ^checked.Procedure, fn: ^Function) -> (ok: bool, reason: string) {
	function_init(fn, pd.name)

	l: Lowerer
	l.tt = tt
	l.program = program
	l.pd = pd
	l.fn = fn
	builder_init(&l.b, tt, fn)
	l.local_addr = make([]Value_ID, len(pd.locals))
	defer delete(l.local_addr)
	defer delete(l.loops)
	defer delete(l.defers)
	defer delete(l.defer_ctx)
	defer delete(l.unsupported_seen)
	l.deferred_calls = make(map[^checked.Stmt]Deferred_Call)
	defer {
		for k, v in l.deferred_calls {
			delete(v.args)
			free(k)
		}
		delete(l.deferred_calls)
	}
	l.multi_buffers = make(map[^checked.Expr]Value_ID)
	defer delete(l.multi_buffers)
	l.image_ids = make(map[types.ID]u64)
	defer delete(l.image_ids)
	for &a in l.local_addr {
		a = INVALID_VALUE
	}
	l.multi_out = INVALID_VALUE
	l.no_bounds_check = pd.no_bounds_check
	if pd.is_foreign || pd.is_asm || pd.is_stub {
		return false, fmt.aprintf("unsupported procedure kind (%s)", pd.name)
	}
	if pd.is_global_init {
		// The global-init frame runs once at startup; aggregate literals in it
		// whose address escapes (a map value's slice backing array) must live
		// in static data, which the direct emitter allocates for this
		// procedure (is_global_init in module_emit). Lowering would put them
		// on the frame, so keep this one on the direct path.
		return false, fmt.aprintf("global initializer (%s)", pd.name)
	}
	if pd.is_builtin_wrapper && !runtime_type_info_helper(pd.name) {
		// Every base:runtime procedure carries the builtin-wrapper flag; the
		// type reflection helpers have ordinary Odin bodies, the rest are
		// left to the direct emitter.
		return false, fmt.aprintf("unsupported procedure kind (%s)", pd.name)
	}
	if len(pd.name) >= 10 && pd.name[:10] == "__builtin$" && !builtin_stub_lowerable(pd.name) {
		// Compiler builtin stubs (cpuid, xgetbv, ...): the direct emitter
		// implements them by name; the checked stub body returns zeros. The
		// stubs whose call sites are fully modeled here (the C-varargs family
		// through lower_c_va, the machine-state builtins through the
		// Stack_Addr/Cpuid/Xgetbv/... instructions) lower like any other body.
		return false, fmt.aprintf("builtin stub procedure (%s)", pd.name)
	}
	multi := len(pd.returns) > 1 || (len(pd.returns) == 1 && proc_type_uses_sret(tt, pd.returns[0].type))
	if multi {
		// Multi-return procedures take their result buffer as a hidden first
		// argument and return void. A single-result sret procedure reuses the
		// same hidden buffer (see proc_type_uses_sret).
		if len(pd.returns) > 1 {
			for r in pd.returns {
				cls := value_class(tt, r.type)
				#partial switch cls {
				case .Int, .Float, .Pair_Int, .Pair_Float, .Mem, .Vec128:
				case:
					return false, fmt.aprintf("multi-return of unsupported type")
				}
			}
		}
		l.multi_out = add_param(&l.b, types.RAWPTR)
		fn.multi_out = l.multi_out
		append(&fn.param_dsts, INVALID_VALUE)
	} else {
		for r in pd.returns {
			append(&fn.return_types, r.type)
		}
	}

	entry := create_block(&l.b)
	l.entry = entry
	switch_block(&l.b, entry)

	// One alloca per scalar local, all in the entry block so they dominate
	// every use (mem2reg will promote them later). The implicit context local
	// is materialized too: context-using callees receive its address.
	for &local, i in pd.locals {
		cls := value_class(tt, local.type)
		// Pair locals (string/slice/any/complex128) are 16-byte memory objects;
		// the selector legalizes their loads/stores word by word. Aggregate
		// locals (.Mem) are memory objects too: their value is the alloca
		// address and they are copied with Blit/Mem_Zero.
		if cls == .Int || cls == .Float || cls == .Pair_Int || cls == .Pair_Float {
			l.local_addr[i] = alloca_aligned(&l.b, local.type, local.align)
		} else if cls == .Mem || cls == .Vec128 {
			// Pad the object to a whole machine word: ABI and blit copies move
			// full words, and a 12-byte struct would otherwise be overrun.
			size := i64(types.size_of(tt, local.type))
			align := i64(types.align_of(tt, local.type))
			l.local_addr[i] = append_inst(&l.b, Inst{
				kind = .Alloca,
				type = types.add_pointer(tt, local.type),
				size = (size + 7) &~ i64(7),
				align = max(max(align, 8), i64(local.align)),
			})
		}
	}

	// Parameters become entry-block IR parameters, stored into their slots.
	for pi in 0 ..< pd.param_count {
		if l.local_addr[pi] == INVALID_VALUE {
			lower_failf(&l, "parameter '%s' has unsupported type", pd.locals[pi].name)
			break
		}
		if value_class(tt, pd.locals[pi].type) == .Mem {
			// Aggregate parameter: a synthetic entry parameter (unused by the
			// body) whose backend-prologue destination is the local's alloca;
			// the prologue copies the ABI words there.
			_ = add_param(&l.b, types.add_pointer(tt, pd.locals[pi].type))
			append(&fn.param_dsts, l.local_addr[pi])
			continue
		}
		p := add_param(&l.b, pd.locals[pi].type)
		append(&fn.param_dsts, INVALID_VALUE)
		store(&l.b, l.local_addr[pi], p)
	}

	// The implicit context: the ABI passes a pointer to the caller's context
	// (copied in, as Odin's context is a value), or the procedure initializes
	// its own (main/global init, contextless procedures).
	if pd.context_local >= 0 {
		ctx_ty := pd.locals[pd.context_local].type
		ctx_size := types.size_of(tt, ctx_ty)
		ctx_addr := l.local_addr[pd.context_local]
		// A struct context is passed by pointer and copied by the callee; a
		// pointer context (the runtime's `^Context`) is passed as its value.
		ctx_is_struct := types.kind_of(tt, ctx_ty) == .Struct
		receives := pd.has_context && pd.name != "main" && pd.name != "__odinc_global_init"
		if receives {
			pt := ctx_is_struct ? types.add_pointer(tt, ctx_ty) : types.RAWPTR
			l.ctx_param = add_param(&l.b, pt)
			append(&fn.param_dsts, INVALID_VALUE)
			fn.context_param = l.ctx_param
		}
		if ctx_addr == INVALID_VALUE {
			lower_fail(&l, "context local of unsupported type")
		} else if ctx_is_struct {
			if receives {
				blit(&l.b, ctx_addr, l.ctx_param, i64(ctx_size))
			} else if init_idx := find_context_init(&l, ctx_ty); init_idx >= 0 {
				// The address word needs no synthesized procedure type:
				// callers read the Proc_Addr instruction, not its type.
				callee_v := proc_addr(&l.b, types.RAWPTR, init_idx)
				call_multi(&l.b, callee_v, nil, ctx_addr)
			} else {
				mem_zero(&l.b, ctx_addr, i64(ctx_size))
			}
		} else {
			// A pointer-sized context: the direct emitter stores one word (the
			// incoming ABI register, or zero at the entry points).
			word := field_ptr(&l.b, ctx_addr, 0, types.add_pointer(tt, types.RAWPTR))
			if receives {
				store(&l.b, word, l.ctx_param)
			} else {
				store(&l.b, word, const_int(&l.b, types.RAWPTR, 0))
			}
		}
	}

	// Named results are ordinary locals zero-initialized on entry, matching
	// the direct emitter.
	for ri in pd.returns {
		if l.failed {
			break
		}
		if ri.local < 0 {
			continue
		}
		if l.local_addr[ri.local] == INVALID_VALUE {
			lower_failf(&l, "named result has unsupported type")
			break
		}
		if value_class(tt, ri.type) == .Mem {
			mem_zero(&l.b, l.local_addr[ri.local], i64(types.size_of(l.tt, ri.type)))
			continue
		}
		zero := zero_value(&l, ri.type)
		if !l.failed {
			store(&l.b, l.local_addr[ri.local], zero)
		}
	}

	for stmt in pd.stmts {
		if l.failed || l.terminated {
			break
		}
		lower_stmt(&l, stmt)
	}

	if l.failed {
		return false, l.reason
	}
	if !l.terminated {
		// Falling off the end of the body is an implicit return: pending
		// defers still run (the explicit .Return path does the same).
		emit_defers_above(&l, 0)
		if l.failed {
			return false, l.reason
		}
	}
	if !l.terminated {
		if len(pd.stmts) == 0 {
			// A body can be empty when the frontend pruned it (stdlib procedures
			// already validated in an earlier run): the procedure is still
			// emitted but never called, so a zero result keeps it deterministic
			// instead of forcing the whole call graph back to the direct
			// emitter. Multi-result procedures zero their hidden result buffer.
			if l.multi_out != INVALID_VALUE {
				ret_types := make([]types.ID, len(pd.returns))
				defer delete(ret_types)
				for r, i in pd.returns {
					ret_types[i] = r.type
				}
				mem_zero(&l.b, l.multi_out, i64(multi_return_buffer_size(tt, ret_types)))
				ret_void(&l.b)
				l.terminated = true
			} else if len(pd.returns) == 0 {
				ret_void(&l.b)
				l.terminated = true
			} else {
				rt := pd.returns[0].type
				cls := value_class(tt, rt)
				#partial switch cls {
				case .Int, .Float, .Pair_Int, .Pair_Float:
					ret(&l.b, zero_value(&l, rt))
					l.terminated = true
				case .Mem:
					// A small aggregate return (no hidden buffer): zeroed temp.
					ret(&l.b, zero_mem_value(&l, rt))
					l.terminated = true
				case:
					// A never-returning (`-> !`) procedure: falling off the
					// end is unreachable and unobservable.
					unreachable(&l.b)
					l.terminated = true
				}
			}
		} else if len(pd.returns) == 0 {
			ret_void(&l.b)
			l.terminated = true
		} else {
			return false, fmt.aprintf("procedure falls off the end")
		}
	}
	return true, ""
}

// lower_image_id is types.type_image_id memoized for this procedure: the id a
// type has in the emitted image, independent of the local table layout.
@(private)
lower_image_id :: proc(l: ^Lowerer, tid: types.ID) -> u64 {
	if tid <= 0 {
		return 0
	}
	if v, ok := l.image_ids[tid]; ok {
		return v
	}
	v := types.type_image_id(l.tt, tid)
	l.image_ids[tid] = v
	return v
}

// slot_value reads one result slot of a multi-return buffer. Aggregate slots
// are returned by address (the backend's memory-object convention), scalar
// slots are loaded.
@(private)
slot_value :: proc(l: ^Lowerer, buf: Value_ID, off: int, ty: types.ID) -> Value_ID {
	ptr := field_ptr(&l.b, buf, off, types.add_pointer(l.tt, ty))
	if value_class(l.tt, ty) == .Mem {
		return ptr
	}
	return load(&l.b, ptr, ty)
}

@(private)
zero_value :: proc(l: ^Lowerer, type_id: types.ID) -> Value_ID {
	cls := value_class(l.tt, type_id)
	if cls == .Float {
		return const_float(&l.b, type_id, 0)
	}
	if cls == .Pair_Int || cls == .Pair_Float {
		// A pair zero is two zero words (a Const_Int is one word only).
		lo := cls == .Pair_Float ? const_float(&l.b, types.F64, 0) : const_int(&l.b, types.U64, 0)
		return make_pair(&l.b, type_id, lo, lo)
	}
	return const_int(&l.b, type_id, 0)
}

// local_slot returns the address of a checked local, checking that the local
// is representable (scalar, not the implicit context).
@(private)
local_slot :: proc(l: ^Lowerer, index: int) -> Value_ID {
	if index < 0 || index >= len(l.local_addr) {
		lower_failf(l, "local index %d out of range", index)
		return INVALID_VALUE
	}
	if l.local_addr[index] == INVALID_VALUE {
		lower_failf(l, "local '%s' has unsupported type", l.pd.locals[index].name)
		return INVALID_VALUE
	}
	return l.local_addr[index]
}

// context_addr returns the address of this procedure's context local, or
// INVALID when it has none.
@(private)
context_addr :: proc(l: ^Lowerer) -> Value_ID {
	if l.pd.context_local < 0 || l.pd.context_local >= len(l.local_addr) {
		return INVALID_VALUE
	}
	return l.local_addr[l.pd.context_local]
}

// context_value returns the context argument to pass to a callee: the address
// of a struct context (copied by the callee) or the value of a pointer context.
@(private)
context_value :: proc(l: ^Lowerer) -> Value_ID {
	a := context_addr(l)
	if a == INVALID_VALUE {
		return INVALID_VALUE
	}
	ty := l.pd.locals[l.pd.context_local].type
	if types.kind_of(l.tt, ty) == .Struct {
		return a
	}
	// A pointer-sized context: read its first word.
	word := field_ptr(&l.b, a, 0, types.add_pointer(l.tt, types.U64))
	return load(&l.b, word, types.U64)
}

// bit_field_storage_type returns the unsigned integer type matching a bit
// field's backing storage size (the bit_field struct's size).
@(private)
bit_field_storage_type :: proc(l: ^Lowerer, bf_type: types.ID) -> types.ID {
	t := bf_type
	for types.is_distinct(l.tt, t) {
		t = types.elem_of(l.tt, t)
	}
	switch types.size_of(l.tt, t) {
	case 1: return types.U8
	case 2: return types.U16
	case 4: return types.U32
	}
	return types.U64
}

// lower_bit_field_storage returns the address of a bit field member's backing
// storage, typed as a pointer to the storage integer, plus that storage type.
@(private)
lower_bit_field_storage :: proc(l: ^Lowerer, e: ^checked.Expr) -> (addr: Value_ID, storage: types.ID) {
	base := e.left
	bk := types.kind_of(l.tt, base.type)
	base_addr: Value_ID
	if bk == .Pointer || bk == .Multi_Pointer || bk == .Rawptr {
		base_addr = lower_expr(l, base)
	} else {
		base_addr = lower_addr(l, base)
	}
	if l.failed {
		return INVALID_VALUE, types.INVALID
	}
	bf_ty := base.type
	if bk == .Pointer || bk == .Multi_Pointer || bk == .Rawptr {
		bf_ty = types.elem_of(l.tt, bf_ty)
	}
	storage = bit_field_storage_type(l, bf_ty)
	addr = field_ptr(&l.b, base_addr, e.field_offset, types.add_pointer(l.tt, storage))
	return
}

// lower_bit_field_mask returns the masked width and bit offset of a member.
@(private)
bit_field_mask :: proc(e: ^checked.Expr) -> (mask: u64, width: int, off: int) {
	width = int(e.bit_width)
	off = int(e.bit_offset)
	mask = ~u64(0)
	if width < 64 {
		mask = (u64(1) << uint(width)) - 1
	}
	return
}

// lower_bit_field_read_at extracts a bit field member from its storage.
@(private)
lower_bit_field_read_at :: proc(l: ^Lowerer, e: ^checked.Expr, addr: Value_ID, storage: types.ID) -> Value_ID {
	mask, width, off := bit_field_mask(e)
	raw := load(&l.b, addr, storage)
	shifted := raw
	if off > 0 {
		shifted = binary(&l.b, .Shr, storage, raw, const_int(&l.b, storage, u64(off)))
	}
	masked := shifted
	if width < 64 {
		masked = binary(&l.b, .And, storage, shifted, const_int(&l.b, storage, mask))
	}
	if types.kind_of(l.tt, e.type) == .Bool {
		// A bool member: the masked bits are 0/1 and a Trunc to bool is not a
		// valid IR conversion (bool is not an integer kind) - the nonzero test
		// is what the direct emitter's setne computes.
		return icmp(&l.b, .Ne, types.BOOL, masked, const_int(&l.b, storage, 0))
	}
	if types.is_signed_integer(l.tt, e.type) && width < 64 {
		// A signed field is sign-extended from its width, not its type's.
		// The shl/sar pair runs on i64 so the shifted-out bits survive until
		// the arithmetic shift (a u32 shl would truncate them).
		wide := convert(&l.b, .Ext, types.I64, masked)
		up := binary(&l.b, .Shl, types.I64, wide, const_int(&l.b, types.I64, u64(64 - width)))
		down := binary(&l.b, .Sar, types.I64, up, const_int(&l.b, types.I64, u64(64 - width)))
		return convert(&l.b, .Trunc, e.type, down)
	}
	return convert(&l.b, .Trunc, e.type, masked)
}

// bit_field_insert merges `val` into the `width` bits at `off` of the storage
// at `addr`, preserving the neighbouring fields.
@(private)
bit_field_insert :: proc(l: ^Lowerer, addr: Value_ID, storage: types.ID, off, width: int, val: Value_ID) {
	mask: u64 = ~u64(0)
	if width < 64 {
		mask = (u64(1) << uint(width)) - 1
	}
	v := convert_value(l, val, l.fn.values[int(val)].type, storage)
	if l.failed {
		return
	}
	vmasked := binary(&l.b, .And, storage, v, const_int(&l.b, storage, mask))
	shifted := vmasked
	if off > 0 {
		shifted = binary(&l.b, .Shl, storage, vmasked, const_int(&l.b, storage, u64(off)))
	}
	cur := load(&l.b, addr, storage)
	cleared := binary(&l.b, .And, storage, cur, const_int(&l.b, storage, ~(mask << uint(off))))
	merged := binary(&l.b, .Or, storage, cleared, shifted)
	store(&l.b, addr, merged)
}

@(private)
lower_bit_field_insert_at :: proc(l: ^Lowerer, e: ^checked.Expr, addr: Value_ID, storage: types.ID, val: Value_ID) {
	_, width, off := bit_field_mask(e)
	bit_field_insert(l, addr, storage, off, width, val)
}

// lower_bit_field_read lowers a read of a bit field member.
@(private)
lower_bit_field_read :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	addr, storage := lower_bit_field_storage(l, e)
	if l.failed {
		return INVALID_VALUE
	}
	return lower_bit_field_read_at(l, e, addr, storage)
}

// coerce_value_type returns `v` retyped to `type_id` when the IR value type
// differs but the machine representation is the same (e.g. a cstring slot
// receiving the same word from a rawptr conversion): a Bitcast instruction,
// which the selector turns into a plain word move. A width change is a real
// conversion (Trunc/Ext), and memory objects are left alone (their value is an
// address the verifier matches structurally).
@(private)
coerce_value_type :: proc(l: ^Lowerer, v: Value_ID, type_id: types.ID) -> Value_ID {
	if type_id == types.INVALID || l.fn.values[int(v)].type == type_id {
		return v
	}
	from := l.fn.values[int(v)].type
	cl := value_class(l.tt, type_id)
	from_cl := value_class(l.tt, from)
	if cl != from_cl || cl == .Mem {
		return v
	}
	if types.size_of(l.tt, from) != types.size_of(l.tt, type_id) {
		return convert_value(l, v, from, type_id)
	}
	return convert(&l.b, .Bitcast, type_id, v)
}

// store_local_value writes `v` into local `index` (a blit for memory objects).
@(private)
store_local_value :: proc(l: ^Lowerer, index: int, v: Value_ID, ty: types.ID) {
	addr := local_slot(l, index)
	if l.failed {
		return
	}
	if value_class(l.tt, ty) == .Mem {
		blit(&l.b, addr, v, i64(types.size_of(l.tt, ty)))
	} else {
		store(&l.b, addr, coerce_value_type(l, v, ty))
	}
}

// swizzle_lanes resolves a (possibly chained) swizzle to its base expression
// and the composed lane indices (`c.zyx.xy` -> base c, lanes {2, 1}), like the
// direct emitter's swizzle_flatten. Returns the lane count.
@(private)
swizzle_lanes :: proc(e: ^checked.Expr, lanes: ^[16]int) -> (base: ^checked.Expr, count: int) {
	cur := e
	if cur == nil || cur.kind != .Swizzle || len(cur.args) == 0 {
		return e, 0
	}
	count = len(cur.indices)
	for idx, i in cur.indices {
		if i < 16 {
			lanes[i] = idx
		}
	}
	cur = cur.args[0]
	for cur != nil && cur.kind == .Swizzle && len(cur.args) > 0 {
		next: [16]int
		for i in 0 ..< count {
			li := lanes[i]
			next[i] = cur.indices[li] if li >= 0 && li < len(cur.indices) else li
		}
		lanes^ = next
		cur = cur.args[0]
	}
	return cur, count
}

// swizzle_soa_rooted reports whether a swizzle path is rooted at an #soa
// element or #soa pointer: those lanes live in separate columns and keep the
// dedicated #soa addressing in lower_swizzle_addr.
@(private)
swizzle_soa_rooted :: proc(l: ^Lowerer, e: ^checked.Expr) -> bool {
	root, _ := soa_root_index(l, e)
	if root == nil {
		return false
	}
	if root.kind == .Index && is_soa_index_expr(l, root) {
		return true
	}
	if types.kind_of(l.tt, resolve_distinct_type(l.tt, root.type)) == .Soa_Pointer {
		return true
	}
	if root.kind == .Deref && root.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root.left.type)) == .Soa_Pointer {
		return true
	}
	return false
}

// swizzle_base_addr addresses the storage a swizzle selects lanes from: a
// pointer operand already is an address, anything else is an lvalue.
@(private)
swizzle_base_addr :: proc(l: ^Lowerer, operand: ^checked.Expr) -> Value_ID {
	if types.kind_of(l.tt, operand.type) == .Pointer || !is_lvalue_kind(operand.kind) {
		return lower_expr(l, operand)
	}
	return lower_addr(l, operand)
}

// lower_swizzle_store scatters `v` into a multi-lane swizzle target: `base` is
// the storage address and `lanes` the selected slot of each source lane. The
// value is first staged in a temporary of `target_type` so every lane is a
// plain byte copy from an unaliased snapshot: scattering straight out of the
// source would let an overlapping target (`swizzle(a, ...) = a`) read lanes it
// already overwrote (the direct emitter stages the same temporary).
@(private)
lower_swizzle_store :: proc(l: ^Lowerer, base: Value_ID, lanes: []int, v: Value_ID, target_type: types.ID) {
	if l.failed {
		return
	}
	elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, target_type))
	esize := types.size_of(l.tt, elem)
	if esize <= 0 {
		return
	}
	src := alloca_object(l, target_type)
	if value_class(l.tt, target_type) == .Mem {
		blit(&l.b, src, v, i64(types.size_of(l.tt, target_type)))
	} else {
		store(&l.b, src, v)
	}
	for lane, i in lanes {
		dst := field_ptr(&l.b, base, lane * esize, types.add_pointer(l.tt, elem))
		s := field_ptr(&l.b, src, i * esize, types.add_pointer(l.tt, elem))
		blit(&l.b, dst, s, i64(esize))
	}
}

// lower_swizzle_target reports whether `e` is a multi-lane swizzle lvalue that
// needs the lane scatter (a single lane has a real address), and returns its
// storage address and selected lanes.
@(private)
lower_swizzle_target :: proc(l: ^Lowerer, e: ^checked.Expr, lanes: ^[16]int) -> (base: Value_ID, count: int, ok: bool) {
	if e == nil || e.kind != .Swizzle || len(e.indices) < 2 || len(e.args) == 0 {
		return INVALID_VALUE, 0, false
	}
	if swizzle_soa_rooted(l, e) {
		return INVALID_VALUE, 0, false
	}
	flat_base, flat_count := swizzle_lanes(e, lanes)
	if flat_count < 2 || flat_base == nil {
		return INVALID_VALUE, 0, false
	}
	return swizzle_base_addr(l, flat_base), flat_count, true
}

@(private)
lower_stmt :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	if l.failed || l.terminated {
		return
	}
	nbc := stmt.no_bounds_check && !l.no_bounds_check
	if nbc {
		l.no_bounds_check = true
	}
	defer if nbc { l.no_bounds_check = false }
	#partial switch stmt.kind {
	case .Init_Local:
		local_type := l.pd.locals[stmt.local].type
		addr := local_slot(l, stmt.local)
		if l.failed {
			return
		}
		if value_class(l.tt, local_type) == .Mem {
			if stmt.expr == nil {
				mem_zero(&l.b, addr, i64(types.size_of(l.tt, local_type)))
				return
			}
			if (stmt.expr.kind == .Struct_Literal || stmt.expr.kind == .Array_Literal) && stmt.expr.type == local_type {
				// A fresh local is not in scope in its own initializer, so
				// nothing the literal evaluates can alias it: build it in place
				// instead of in a temporary that is then blitted over.
				if lower_literal_into(l, stmt.expr, addr) {
					return
				}
				if l.failed {
					return
				}
			}
			v := lower_expr(l, stmt.expr)
			if l.failed {
				return
			}
			if value_class(l.tt, stmt.expr.type) != .Mem {
				lower_fail(l, "aggregate initialization from a non-address value")
				return
			}
			blit(&l.b, addr, v, i64(types.size_of(l.tt, local_type)))
			return
		}
		if stmt.expr == nil {
			v := zero_value(l, local_type)
			store(&l.b, addr, v)
		} else {
			v := lower_expr(l, stmt.expr)
			if l.failed {
				return
			}
			store(&l.b, addr, coerce_value_type(l, v, local_type))
		}

	case .Init_Locals:
		if len(stmt.exprs) == 0 {
			for index in stmt.locals {
				local_type := l.pd.locals[index].type
				addr := local_slot(l, index)
				if l.failed {
					return
				}
				if value_class(l.tt, local_type) == .Mem {
					mem_zero(&l.b, addr, i64(types.size_of(l.tt, local_type)))
				} else {
					store(&l.b, addr, zero_value(l, local_type))
				}
			}
		} else if len(stmt.exprs) == 1 && is_multi_call_expr(l, stmt.exprs[0]) {
			buf := lower_multi_call(l, stmt.exprs[0])
			if l.failed {
				return
			}
			returns, returns_owned := multi_call_result_types(l, stmt.exprs[0])
			defer if returns_owned {
				delete(returns)
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				if len(returns) == 0 {
					lower_fail(l, "multi-return or_check without results")
					return
				}
				cursor_err := 0
				err_type := returns[len(returns) - 1]
				err_off := 0
				for rt, ri in returns {
					off := multi_return_slot_offset(l.tt, rt, &cursor_err)
					if ri == len(returns) - 1 {
						err_off = off
						err_type = rt
					}
				}
				err_val := slot_value(l, buf, err_off, err_type)
				lower_or_check(l, err_type, err_val, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			if len(stmt.locals) != multi_return_target_count(stmt, len(returns)) && !(stmt.exprs[0].single_optional && len(stmt.locals) == 1) && !drops_optional_result(l, stmt.exprs[0], len(stmt.locals)) {
				lower_failf(l, "multi-return initialization count mismatch (%d local(s), %d result(s))", len(stmt.locals), len(returns))
				return
			}
			cursor := 0
			for index, i in stmt.locals {
				ret_type := returns[i]
				off := multi_return_slot_offset(l.tt, ret_type, &cursor)
				local_type := l.pd.locals[index].type
				if local_type != ret_type && !multi_slot_types_compatible(l.tt, ret_type, local_type) &&
				   types.kind_of(l.tt, resolve_distinct_type(l.tt, local_type)) != .Union {
					lower_fail(l, "multi-return initialization type mismatch")
					return
				}
				addr := local_slot(l, index)
				if l.failed {
					return
				}
				src := field_ptr(&l.b, buf, off, types.add_pointer(l.tt, ret_type))
				if local_type != ret_type && types.kind_of(l.tt, resolve_distinct_type(l.tt, local_type)) == .Union {
					v := src
					if value_class(l.tt, ret_type) != .Mem {
						v = load(&l.b, src, ret_type)
					}
					boxed := lower_union_construct(l, local_type, ret_type, v)
					if l.failed {
						return
					}
					blit(&l.b, addr, boxed, i64(types.size_of(l.tt, local_type)))
					continue
				}
				if value_class(l.tt, ret_type) == .Mem {
					sz := types.size_of(l.tt, ret_type)
					if sz > 0 {
						blit(&l.b, addr, src, i64(sz))
					}
					continue
				}
				v := load(&l.b, src, ret_type)
				if local_type != ret_type {
					v = as_type(l, v, local_type)
				}
				store(&l.b, addr, v)
			}
		} else if len(stmt.exprs) == 1 && is_alloc_multi_expr(stmt.exprs[0]) && len(stmt.locals) == multi_return_target_count(stmt, 2) {
			// p, err := make(...) / n, err := append(...) / p, err := new(...).
			pair := lower_alloc_pair(l, stmt.exprs[0], true)
			if l.failed {
				return
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_or_check(l, pair.err_type, pair.err, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			for index, i in stmt.locals {
				local_type := l.pd.locals[index].type
				addr := local_slot(l, index)
				if l.failed {
					return
				}
				src := i == 0 ? pair.value : pair.err
				src_type := i == 0 ? pair.value_type : pair.err_type
				lower_store_multi_slot(l, src, src_type, local_type, addr)
				if l.failed {
					return
				}
			}
		} else if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Atomic && stmt.exprs[0].or_index == 6 && len(stmt.locals) == multi_return_target_count(stmt, 2) {
			// v, ok := atomic_compare_exchange(...).
			old, ok := lower_atomic_pair(l, stmt.exprs[0])
			if l.failed {
				return
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_or_check(l, types.BOOL, ok, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			for index, i in stmt.locals {
				local_type := l.pd.locals[index].type
				addr := local_slot(l, index)
				if l.failed {
					return
				}
				src := i == 0 ? old : ok
				src_type := i == 0 ? stmt.exprs[0].type : types.BOOL
				lower_store_multi_slot(l, src, src_type, local_type, addr)
				if l.failed {
					return
				}
			}
		} else if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Address_Of && stmt.exprs[0].or_index == 1 && len(stmt.locals) == multi_return_target_count(stmt, 2) {
			// p, ok := &m[k] / &v.(T), or p := (&m[k]) or_continue.
			ptr_v, ok_v, pair_ok := lower_addr_ok_pair(l, stmt.exprs[0])
			if !pair_ok {
				return
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_or_check(l, types.BOOL, ok_v, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			for index, i in stmt.locals {
				local_type := l.pd.locals[index].type
				addr := local_slot(l, index)
				if l.failed {
					return
				}
				src := i == 0 ? ptr_v : ok_v
				src_type := i == 0 ? stmt.exprs[0].type : types.BOOL
				lower_store_multi_slot(l, src, src_type, local_type, addr)
				if l.failed {
					return
				}
			}
		} else if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Overflow_Op {
			// v, ok := overflow_add(a, b), or v := overflow_add(a, b) or_return.
			pair, ok := lower_overflow_pair(l, stmt.exprs[0])
			if !ok {
				return
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_or_check(l, types.BOOL, pair.flag, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			for index, i in stmt.locals {
				local_type := l.pd.locals[index].type
				addr := local_slot(l, index)
				if l.failed {
					return
				}
				src := i == 0 ? pair.value : pair.flag
				src_type := i == 0 ? stmt.exprs[0].type : types.BOOL
				lower_store_multi_slot(l, src, src_type, local_type, addr)
				if l.failed {
					return
				}
			}
		} else if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Type_Assert {
			// v, ok := u.(T): one multi-valued assertion fills every local.
			// With an or_* check the single local takes the payload and the
			// ok flag drives the branch, evaluating the base once.
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				if len(stmt.locals) != 1 {
					lower_fail(l, "type assertion or_check with multiple targets")
					return
				}
				r, asserted := lower_type_assert(l, stmt.exprs[0])
				if !asserted {
					return
				}
				lower_or_check(l, types.BOOL, r.ok, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
				index := stmt.locals[0]
				local_type := l.pd.locals[index].type
				v: Value_ID
				if value_class(l.tt, local_type) == .Mem {
					v = payload_ptr(l, r.payload, local_type)
				} else {
					v = load(&l.b, payload_ptr(l, r.payload, local_type), local_type)
				}
				store_local_value(l, index, v, local_type)
				if l.failed {
					return
				}
			} else {
				for index, i in stmt.locals {
					local_type := l.pd.locals[index].type
					v := lower_multi_result_slot(l, stmt.exprs[0], i, local_type)
					if l.failed {
						return
					}
					store_local_value(l, index, v, local_type)
					if l.failed {
						return
					}
				}
			}
		} else if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Soa_Unzip {
			// a, b := soa_unzip(x): the operand header is resolved once and
			// every local takes its result slot.
			unzip := stmt.exprs[0]
			base, ok := soa_base_of(l, unzip.left)
			if !ok {
				if !l.failed {
					lower_fail(l, "soa_unzip of an unsupported #soa expression")
				}
				return
			}
			for index, i in stmt.locals {
				local_type := l.pd.locals[index].type
				v := soa_unzip_slot_from(l, base, i, local_type)
				if l.failed {
					return
				}
				store_local_value(l, index, v, local_type)
				if l.failed {
					return
				}
			}
		} else if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Simd_Deinterleave {
			// a, b := simd_deinterleave(x, n): the operand is evaluated once
			// and every local takes its result slot (fewer locals than
			// results reads the leading slots, like the direct emitter).
			deint := stmt.exprs[0]
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_fail(l, "simd_deinterleave or_* initialization")
				return
			}
			if len(stmt.locals) > deint.or_index {
				lower_failf(l, "simd_deinterleave initialization count mismatch (%d local(s), %d result(s))", len(stmt.locals), deint.or_index)
				return
			}
			for index, i in stmt.locals {
				local_type := l.pd.locals[index].type
				v := lower_deinterleave_slot(l, deint, i, local_type)
				if l.failed {
					return
				}
				store_local_value(l, index, v, local_type)
				if l.failed {
					return
				}
			}
		} else if len(stmt.exprs) == len(stmt.locals) {
			for index, i in stmt.locals {
				local_type := l.pd.locals[index].type
				v := lower_expr(l, stmt.exprs[i])
				if l.failed {
					return
				}
				addr := local_slot(l, index)
				if l.failed {
					return
				}
				if value_class(l.tt, local_type) == .Mem {
					if value_class(l.tt, stmt.exprs[i].type) != .Mem {
						lower_fail(l, "aggregate initialization from a non-address value")
						return
					}
					blit(&l.b, addr, v, i64(types.size_of(l.tt, local_type)))
				} else {
					store(&l.b, addr, coerce_value_type(l, v, local_type))
				}
			}
		} else {
			first_kind := checked.Expr_Kind.Local
			if len(stmt.exprs) > 0 {
				first_kind = stmt.exprs[0].kind
			}
			lower_failf(l, "multi-value initialization (%d expr(s), first %v, %d local(s))", len(stmt.exprs), first_kind, len(stmt.locals))
		}

	case .Assign:
		if stmt.lhs != nil && is_soa_index_expr(l, stmt.lhs) {
			lower_soa_index_store(l, stmt)
			return
		}
		if stmt.lhs != nil && stmt.lhs.kind == .Field {
			if handled := lower_soa_multileaf_field_store(l, stmt); handled {
				return
			}
			if l.failed {
				return
			}
		}
		if stmt.lhs != nil && stmt.lhs.kind == .Field && stmt.lhs.bit_width > 0 {
			// A bit field member: read-modify-write of the backing storage.
			addr, storage := lower_bit_field_storage(l, stmt.lhs)
			if l.failed {
				return
			}
			if stmt.assign_op == .Set {
				v := lower_expr(l, stmt.expr)
				if l.failed {
					return
				}
				lower_bit_field_insert_at(l, stmt.lhs, addr, storage, v)
			} else {
				rhs := lower_expr(l, stmt.expr)
				if l.failed {
					return
				}
				old := lower_bit_field_read_at(l, stmt.lhs, addr, storage)
				if l.failed {
					return
				}
				res := lower_compound(l, stmt.assign_op, stmt.lhs.type, old, rhs)
				if l.failed {
					return
				}
				lower_bit_field_insert_at(l, stmt.lhs, addr, storage, res)
			}
			return
		}
		if stmt.lhs != nil && stmt.lhs.kind == .Index && is_map_type(l, stmt.lhs.left.type) {
			if stmt.assign_op != .Set {
				lower_fail(l, "compound assignment to a map element")
				return
			}
			_ = lower_map_insert(l, stmt.lhs, stmt.expr)
			return
		}
		if stmt.assign_op == .Set {
			// A multi-lane swizzle target has no single address: address the
			// storage once, then scatter the lanes of the value. An #soa-rooted
			// swizzle scatters into its real leaf columns.
			if handled := lower_soa_swizzle_store(l, stmt); handled {
				return
			}
			if l.failed {
				return
			}
			sw_lanes: [16]int
			if sw_base, sw_count, sw_ok := lower_swizzle_target(l, stmt.lhs, &sw_lanes); sw_ok {
				v := lower_expr(l, stmt.expr)
				if l.failed {
					return
				}
				lower_swizzle_store(l, sw_base, sw_lanes[:sw_count], v, stmt.lhs.type)
				return
			} else if l.failed {
				return
			}
		}
		addr := lower_addr(l, stmt.lhs)
		if l.failed {
			return
		}
		if value_class(l.tt, stmt.lhs.type) == .Mem {
			if stmt.assign_op != .Set {
				if types.kind_of(l.tt, resolve_distinct_type(l.tt, stmt.lhs.type)) == .Matrix {
					// Matrix compound assignment: compute the binary result and
					// copy it back over the target, like the direct emitter.
					op := checked.Binary_Op.Add
					#partial switch stmt.assign_op {
					case .Add: op = .Add
					case .Sub: op = .Sub
					case .Mul: op = .Mul
					case:
						lower_failf(l, "unsupported matrix compound assignment: %s", stmt.assign_op)
						return
					}
					rhs := lower_expr(l, stmt.expr)
					if l.failed {
						return
					}
					res := lower_matrix_binary(l, op, stmt.lhs.type, stmt.expr.type, stmt.lhs.type, addr, rhs, op == .Mul ? stmt.expr : nil)
					if l.failed {
						return
					}
					blit(&l.b, addr, res, i64(types.size_of(l.tt, stmt.lhs.type)))
					return
				}
				if types.kind_of(l.tt, resolve_distinct_type(l.tt, stmt.lhs.type)) == .Bit_Set {
					// Compound assignment on a wide set: the lhs address is the
					// old value, so the operation is the binary word loop and
					// the result is copied back over the target.
					rhs := lower_expr(l, stmt.expr)
					if l.failed {
						return
					}
					op: Bitset_Op
					#partial switch stmt.assign_op {
					case .Add, .Or:
						op = .Union
					case .And:
						op = .Intersect
					case .Xor:
						op = .Sym_Diff
					case .Sub, .AndNot:
						op = .Difference
					case:
						lower_failf(l, "unsupported bit set compound assignment: %s", stmt.assign_op)
						return
					}
					res := lower_bitset_mem_binary(l, stmt.lhs.type, addr, rhs, op)
					if l.failed {
						return
					}
					blit(&l.b, addr, res, i64(types.size_of(l.tt, stmt.lhs.type)))
					return
				}
				if types.kind_of(l.tt, resolve_distinct_type(l.tt, stmt.lhs.type)) == .Simd {
					// Compound assignment on a wide SIMD value: compute the
					// lane-wise result and copy it back over the target.
					op: checked.Binary_Op
					#partial switch stmt.assign_op {
					case .Add:
						op = .Add
					case .Sub:
						op = .Sub
					case .Mul:
						op = .Mul
					case .Quo:
						op = .Quo
					case .Rem:
						op = .Rem
					case .And:
						op = .And
					case .Or:
						op = .Or
					case .Xor:
						op = .Xor
					case .AndNot:
						op = .AndNot
					case:
						lower_failf(l, "unsupported SIMD compound assignment: %s", stmt.assign_op)
						return
					}
					rhs := lower_expr(l, stmt.expr)
					if l.failed {
						return
					}
					res := lower_simd_mem_binary(l, op, stmt.lhs.type, stmt.lhs.type, addr, rhs)
					if l.failed {
						return
					}
					blit(&l.b, addr, res, i64(types.size_of(l.tt, stmt.lhs.type)))
					return
				}
				lower_fail(l, "compound assignment on an aggregate")
				return
			}
			v := lower_expr(l, stmt.expr)
			if l.failed {
				return
			}
			if value_class(l.tt, stmt.expr.type) != .Mem {
				lower_fail(l, "aggregate assignment from a non-address value")
				return
			}
			blit(&l.b, addr, v, i64(types.size_of(l.tt, stmt.lhs.type)))
		} else if stmt.assign_op == .Set {
			v := lower_expr(l, stmt.expr)
			if l.failed {
				return
			}
			store(&l.b, addr, coerce_value_type(l, v, stmt.lhs.type))
		} else if (stmt.assign_op == .LAnd || stmt.assign_op == .LOr) && types.kind_of(l.tt, stmt.lhs.type) == .Bool {
			// Short-circuit compound assignment: evaluate the right side only
			// when the old value does not already decide the result (the
			// direct emitter's test + conditional store).
			old := load(&l.b, addr, stmt.lhs.type)
			eval_bb := create_block(&l.b)
			done_bb := create_block(&l.b)
			if stmt.assign_op == .LAnd {
				cond_br(&l.b, old, eval_bb, done_bb)
			} else {
				cond_br(&l.b, old, done_bb, eval_bb)
			}
			switch_block(&l.b, eval_bb)
			l.terminated = false
			v := lower_expr(l, stmt.expr)
			if l.failed {
				return
			}
			store(&l.b, addr, v)
			br(&l.b, done_bb)
			switch_block(&l.b, done_bb)
			l.terminated = false
		} else {
			// The right side is evaluated before the old value is read:
			// the reference does the same, so a call that aliases the
			// target is visible to the read (docs/stmt_diff.md).
			rhs := lower_expr(l, stmt.expr)
			if l.failed {
				return
			}
			old := load(&l.b, addr, stmt.lhs.type)
			res := lower_compound(l, stmt.assign_op, stmt.lhs.type, old, rhs)
			if l.failed {
				return
			}
			store(&l.b, addr, res)
		}

	case .Multi_Assign:
		// Evaluate target addresses once (left to right), then all right-hand
		// values, then store - parallel-assignment semantics.
		addrs := make([]Value_ID, len(stmt.lhs_list))
		defer delete(addrs)
		// Bit field targets carry their storage type (INVALID otherwise); the
		// stored address is already typed as a pointer to it.
		bf_storage := make([]types.ID, len(stmt.lhs_list))
		defer delete(bf_storage)
		// Multi-lane swizzle targets scatter after all values are evaluated
		// (their lanes have no single address): the address kept in addrs is
		// the storage base and these are the selected lanes.
		sw_lanes := make([][16]int, len(stmt.lhs_list))
		defer delete(sw_lanes)
		sw_counts := make([]int, len(stmt.lhs_list))
		defer delete(sw_counts)
		for lhs, i in stmt.lhs_list {
			if lhs.kind == .Field && lhs.bit_width > 0 {
				addrs[i], bf_storage[i] = lower_bit_field_storage(l, lhs)
			} else if base, count, ok := lower_swizzle_target(l, lhs, &sw_lanes[i]); ok {
				addrs[i] = base
				sw_counts[i] = count
				bf_storage[i] = types.INVALID
			} else if lhs.kind == .Index && lhs.left != nil && is_map_type(l, lhs.left.type) {
				// A map target has no address until its key exists: insert a
				// zero entry for a missing key (the direct emitter's rule).
				addrs[i] = lower_map_index_addr_insert(l, lhs)
				bf_storage[i] = types.INVALID
			} else {
				addrs[i] = lower_addr(l, lhs)
				bf_storage[i] = types.INVALID
			}
			if l.failed {
				return
			}
		}
		if len(stmt.exprs) == 1 && is_multi_call_expr(l, stmt.exprs[0]) {
			buf := lower_multi_call(l, stmt.exprs[0])
			if l.failed {
				return
			}
			returns, returns_owned := multi_call_result_types(l, stmt.exprs[0])
			defer if returns_owned {
				delete(returns)
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				if len(returns) == 0 {
					lower_fail(l, "multi-return or_check without results")
					return
				}
				cursor_err := 0
				err_type := returns[len(returns) - 1]
				err_off := 0
				for rt, ri in returns {
					off := multi_return_slot_offset(l.tt, rt, &cursor_err)
					if ri == len(returns) - 1 {
						err_off = off
						err_type = rt
					}
				}
				err_val := slot_value(l, buf, err_off, err_type)
				lower_or_check(l, err_type, err_val, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			if len(addrs) != multi_return_target_count(stmt, len(returns)) && !(stmt.exprs[0].single_optional && len(addrs) == 1) && !drops_optional_result(l, stmt.exprs[0], len(addrs)) {
				lower_failf(l, "multi-return assignment count mismatch (%d target(s), %d result(s))", len(addrs), len(returns))
				return
			}
			cursor := 0
			for addr, i in addrs {
				ret_type := returns[i]
				off := multi_return_slot_offset(l.tt, ret_type, &cursor)
				if stmt.lhs_list[i].type != ret_type && !multi_slot_types_compatible(l.tt, ret_type, stmt.lhs_list[i].type) &&
				   types.kind_of(l.tt, resolve_distinct_type(l.tt, stmt.lhs_list[i].type)) != .Union {
					lower_fail(l, "multi-return assignment type mismatch")
					return
				}
				src := field_ptr(&l.b, buf, off, types.add_pointer(l.tt, ret_type))
				if bf_storage[i] != types.INVALID {
					v := load(&l.b, src, ret_type)
					lower_bit_field_insert_at(l, stmt.lhs_list[i], addr, bf_storage[i], v)
					continue
				}
				if sw_counts[i] > 0 {
					lower_swizzle_store(l, addr, sw_lanes[i][:sw_counts[i]], src, ret_type)
					continue
				}
				if stmt.lhs_list[i].type != ret_type && types.kind_of(l.tt, resolve_distinct_type(l.tt, stmt.lhs_list[i].type)) == .Union {
					// A union target boxes the variant result (base64
					// decode's `decoded, err = decode_impl(...)` into an
					// Error union named result), like lower_store_multi_slot.
					v := src
					if value_class(l.tt, ret_type) != .Mem {
						v = load(&l.b, src, ret_type)
					}
					boxed := lower_union_construct(l, stmt.lhs_list[i].type, ret_type, v)
					if l.failed {
						return
					}
					blit(&l.b, addr, boxed, i64(types.size_of(l.tt, stmt.lhs_list[i].type)))
					continue
				}
				if value_class(l.tt, ret_type) == .Mem {
					sz := types.size_of(l.tt, ret_type)
					if sz > 0 {
						blit(&l.b, addr, src, i64(sz))
					}
					continue
				}
				v := load(&l.b, src, ret_type)
				if stmt.lhs_list[i].type != ret_type {
					v = as_type(l, v, stmt.lhs_list[i].type)
				}
				store(&l.b, addr, v)
			}
			return
		}
		if len(stmt.exprs) == 1 && is_alloc_multi_expr(stmt.exprs[0]) && len(addrs) == multi_return_target_count(stmt, 2) {
			// p, err = make(...) / n, err = append(...) / p, err = new(...).
			pair := lower_alloc_pair(l, stmt.exprs[0], true)
			if l.failed {
				return
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_or_check(l, pair.err_type, pair.err, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			for addr, i in addrs {
				if bf_storage[i] != types.INVALID {
					lower_fail(l, "allocation assignment to a bit field")
					return
				}
				if sw_counts[i] > 0 {
					lower_fail(l, "allocation assignment to a multi-lane swizzle")
					return
				}
				dst_type := stmt.lhs_list[i].type
				src := i == 0 ? pair.value : pair.err
				src_type := i == 0 ? pair.value_type : pair.err_type
				lower_store_multi_slot(l, src, src_type, dst_type, addr)
				if l.failed {
					return
				}
			}
			return
		}
		if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Atomic && stmt.exprs[0].or_index == 6 && len(addrs) == multi_return_target_count(stmt, 2) {
			// v, ok = atomic_compare_exchange(...).
			old, ok := lower_atomic_pair(l, stmt.exprs[0])
			if l.failed {
				return
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_or_check(l, types.BOOL, ok, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			for addr, i in addrs {
				if bf_storage[i] != types.INVALID {
					lower_fail(l, "atomic assignment to a bit field")
					return
				}
				if sw_counts[i] > 0 {
					lower_fail(l, "atomic assignment to a multi-lane swizzle")
					return
				}
				src := i == 0 ? old : ok
				src_type := i == 0 ? stmt.exprs[0].type : types.BOOL
				lower_store_multi_slot(l, src, src_type, stmt.lhs_list[i].type, addr)
				if l.failed {
					return
				}
			}
			return
		}
		if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Overflow_Op {
			// v, ok = overflow_add(a, b), or v = overflow_add(a, b) or_return.
			pair, ok := lower_overflow_pair(l, stmt.exprs[0])
			if !ok {
				return
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_or_check(l, types.BOOL, pair.flag, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			for addr, i in addrs {
				if bf_storage[i] != types.INVALID {
					lower_fail(l, "overflow assignment to a bit field")
					return
				}
				if sw_counts[i] > 0 {
					lower_fail(l, "overflow assignment to a multi-lane swizzle")
					return
				}
				dst_type := stmt.lhs_list[i].type
				src := i == 0 ? pair.value : pair.flag
				src_type := i == 0 ? stmt.exprs[0].type : types.BOOL
				lower_store_multi_slot(l, src, src_type, dst_type, addr)
				if l.failed {
					return
				}
			}
			return
		}
		if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Address_Of && stmt.exprs[0].or_index == 1 && len(addrs) == multi_return_target_count(stmt, 2) {
			// p, ok = &m[k] / &v.(T), or p = (&m[k]) or_break.
			ptr_v, ok_v, pair_ok := lower_addr_ok_pair(l, stmt.exprs[0])
			if !pair_ok {
				return
			}
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_or_check(l, types.BOOL, ok_v, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
			}
			for addr, i in addrs {
				if bf_storage[i] != types.INVALID {
					lower_fail(l, "address-of assignment to a bit field")
					return
				}
				if sw_counts[i] > 0 {
					lower_fail(l, "address-of assignment to a multi-lane swizzle")
					return
				}
				src := i == 0 ? ptr_v : ok_v
				src_type := i == 0 ? stmt.exprs[0].type : types.BOOL
				lower_store_multi_slot(l, src, src_type, stmt.lhs_list[i].type, addr)
				if l.failed {
					return
				}
			}
			return
		}
		if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Type_Assert {
			// v, ok = u.(T): one multi-valued assertion fills every target.
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				if len(addrs) != 1 {
					lower_fail(l, "type assertion or_check with multiple targets")
					return
				}
				r, asserted := lower_type_assert(l, stmt.exprs[0])
				if !asserted {
					return
				}
				lower_or_check(l, types.BOOL, r.ok, stmt.or_err_index, stmt.or_action, stmt.or_label)
				if l.failed {
					return
				}
				target_type := stmt.lhs_list[0].type
				v: Value_ID
				if value_class(l.tt, target_type) == .Mem {
					v = payload_ptr(l, r.payload, target_type)
					blit(&l.b, addrs[0], v, i64(types.size_of(l.tt, target_type)))
				} else {
					v = load(&l.b, payload_ptr(l, r.payload, target_type), target_type)
					store(&l.b, addrs[0], v)
				}
				return
			}
			for addr, i in addrs {
				target_type := stmt.lhs_list[i].type
				v := lower_multi_result_slot(l, stmt.exprs[0], i, target_type)
				if l.failed {
					return
				}
				if sw_counts[i] > 0 {
					lower_swizzle_store(l, addr, sw_lanes[i][:sw_counts[i]], v, target_type)
					continue
				}
				if value_class(l.tt, target_type) == .Mem {
					blit(&l.b, addr, v, i64(types.size_of(l.tt, target_type)))
				} else {
					store(&l.b, addr, v)
				}
			}
			return
		}
		if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Soa_Unzip {
			// a, b = soa_unzip(x): the operand header is resolved once and
			// every target takes its result slot.
			unzip := stmt.exprs[0]
			base, ok := soa_base_of(l, unzip.left)
			if !ok {
				if !l.failed {
					lower_fail(l, "soa_unzip of an unsupported #soa expression")
				}
				return
			}
			for addr, i in addrs {
				target_type := stmt.lhs_list[i].type
				if bf_storage[i] != types.INVALID {
					lower_fail(l, "soa_unzip assignment to a bit field")
					return
				}
				v := soa_unzip_slot_from(l, base, i, target_type)
				if l.failed {
					return
				}
				if value_class(l.tt, target_type) == .Mem {
					blit(&l.b, addr, v, i64(types.size_of(l.tt, target_type)))
				} else {
					store(&l.b, addr, v)
				}
			}
			return
		}
		if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Simd_Deinterleave {
			// a, b = simd_deinterleave(x, n): the operand is evaluated once
			// and every target takes its result slot.
			deint := stmt.exprs[0]
			if stmt.or_err_index >= 0 || stmt.or_action != 0 {
				lower_fail(l, "simd_deinterleave or_* assignment")
				return
			}
			if len(addrs) > deint.or_index {
				lower_failf(l, "simd_deinterleave assignment count mismatch (%d target(s), %d result(s))", len(addrs), deint.or_index)
				return
			}
			for addr, i in addrs {
				target_type := stmt.lhs_list[i].type
				if bf_storage[i] != types.INVALID {
					lower_fail(l, "simd_deinterleave assignment to a bit field")
					return
				}
				if sw_counts[i] > 0 {
					lower_fail(l, "simd_deinterleave assignment to a multi-lane swizzle")
					return
				}
				v := lower_deinterleave_slot(l, deint, i, target_type)
				if l.failed {
					return
				}
				if value_class(l.tt, target_type) == .Mem {
					blit(&l.b, addr, v, i64(types.size_of(l.tt, target_type)))
				} else {
					store(&l.b, addr, v)
				}
			}
			return
		}
		if len(stmt.exprs) != len(stmt.lhs_list) {
			first_kind := checked.Expr_Kind.Local
			if len(stmt.exprs) > 0 {
				first_kind = stmt.exprs[0].kind
			}
			lower_failf(l, "multi-return assignment (%d expr(s), first %v, %d lhs)", len(stmt.exprs), first_kind, len(stmt.lhs_list))
			return
		}
		vals := make([]Value_ID, len(stmt.exprs))
		defer delete(vals)
		for expr, i in stmt.exprs {
			if expr.kind == .Conversion && expr.left != nil && expr.left.type != expr.type && types.kind_of(l.tt, expr.type) == .Any {
				// An `any` target boxes a copy here: a later store may
				// overwrite the source before this value is consumed.
				vals[i] = lower_any_construct(l, expr, true)
			} else {
				vals[i] = lower_expr(l, expr)
			}
			if l.failed {
				return
			}
			// A memory-object right-hand side is an address, not a copy:
			// snapshot it now, exactly like the direct emitter's result
			// buffer. A later right-hand side may mutate the source
			// (`m[0], _ = b, bump(&b)` must keep b's value from before the
			// call), and a store to an earlier target must not change what a
			// later target's source reads (`a^, b^ = b^, a^`).
			// The value is an address (pointer-typed), so the aggregate
			// nature comes from the target type.
			if value_class(l.tt, stmt.lhs_list[i].type) == .Mem {
				sz := types.size_of(l.tt, stmt.lhs_list[i].type)
				if sz > 0 {
					tmp := alloca_raw(&l.b, sz, max(types.align_of(l.tt, stmt.lhs_list[i].type), 8))
					blit(&l.b, tmp, vals[i], i64(sz))
					vals[i] = tmp
				}
			}
		}
		for addr, i in addrs {
			if bf_storage[i] != types.INVALID {
				lower_bit_field_insert_at(l, stmt.lhs_list[i], addr, bf_storage[i], vals[i])
				continue
			}
			if sw_counts[i] > 0 {
				lower_swizzle_store(l, addr, sw_lanes[i][:sw_counts[i]], vals[i], stmt.lhs_list[i].type)
				continue
			}
			if value_class(l.tt, stmt.lhs_list[i].type) == .Mem {
				if value_class(l.tt, stmt.exprs[i].type) != .Mem {
					lower_fail(l, "aggregate assignment from a non-address value")
					return
				}
				blit(&l.b, addr, vals[i], i64(types.size_of(l.tt, stmt.lhs_list[i].type)))
			} else {
				store(&l.b, addr, coerce_value_type(l, vals[i], stmt.lhs_list[i].type))
			}
		}

	case .Return:
		if l.multi_out != INVALID_VALUE && len(l.pd.returns) == 1 && value_class(l.tt, l.pd.returns[0].type) == .Mem {
			// Sret return: copy the aggregate into the caller's buffer.
			ri := &l.pd.returns[0]
			src: Value_ID
			if stmt.expr != nil {
				src = lower_expr(l, stmt.expr)
			} else {
				if ri.local < 0 {
					lower_fail(l, "missing return value")
					return
				}
				src = local_slot(l, ri.local)
			}
			if l.failed {
				return
			}
			src_ty := ri.type
			if stmt.expr != nil {
				src_ty = stmt.expr.type
			}
			if value_class(l.tt, src_ty) != .Mem {
				lower_fail(l, "sret return of a non-address value")
				return
			}
			blit(&l.b, l.multi_out, src, i64(types.size_of(l.tt, ri.type)))
			if ri.local >= 0 {
				// Defers may inspect the named result.
				addr := local_slot(l, ri.local)
				if l.failed {
					return
				}
				blit(&l.b, addr, l.multi_out, i64(types.size_of(l.tt, ri.type)))
			}
			emit_defers_above(l, 0, stmt.pos)
			if l.failed || l.terminated {
				return
			}
			ret_void(&l.b)
		} else if l.multi_out != INVALID_VALUE {
			lower_multi_return(l, stmt)
			if !l.failed {
				lower_sync_named_results(l)
			}
			if !l.failed {
				emit_defers_above(l, 0, stmt.pos)
			}
			if !l.failed && !l.terminated {
				ret_void(&l.b)
				l.terminated = true
			}
		} else if len(l.pd.returns) == 0 {
			emit_defers_above(l, 0, stmt.pos)
			if !l.failed && !l.terminated {
				ret_void(&l.b)
				l.terminated = true
			}
		} else {
			ri := &l.pd.returns[0]
			is_mem := value_class(l.tt, ri.type) == .Mem
			if stmt.expr != nil {
				v := lower_expr(l, stmt.expr)
				if l.failed {
					return
				}
				if ri.local >= 0 {
					addr := local_slot(l, ri.local)
					if l.failed {
						return
					}
					if is_mem {
						blit(&l.b, addr, v, i64(types.size_of(l.tt, ri.type)))
						// The named result is fixed at the return statement:
						// defers may inspect and mutate the local, but the
						// value that is returned is the one from here (the
						// direct emitter and the reference snapshots it the
						// same way, even for a bare `return`).
						ret_addr := addr
						if len(l.defers) > 0 {
							ret_addr = alloca_object(l, ri.type)
							if l.failed {
								return
							}
							blit(&l.b, ret_addr, addr, i64(types.size_of(l.tt, ri.type)))
						}
						emit_defers_above(l, 0, stmt.pos)
						if l.failed || l.terminated {
							return
						}
						ret(&l.b, ret_addr)
					} else {
						store(&l.b, addr, v)
						v = load(&l.b, addr, ri.type)
						emit_defers_above(l, 0, stmt.pos)
						if l.failed || l.terminated {
							return
						}
						ret(&l.b, v)
					}
				} else {
					// No named result: the expression's value is what the
					// return statement produced, even if a defer mutates the
					// object it was read from -- snapshot memory-class values
					// before the defers run.
					ret_addr := v
					if is_mem && len(l.defers) > 0 {
						ret_addr = alloca_object(l, ri.type)
						if l.failed {
							return
						}
						blit(&l.b, ret_addr, v, i64(types.size_of(l.tt, ri.type)))
					}
					emit_defers_above(l, 0, stmt.pos)
					if l.failed || l.terminated {
						return
					}
					ret(&l.b, ret_addr)
				}
			} else {
				if ri.local < 0 {
					lower_fail(l, "missing return value")
					return
				}
				addr := local_slot(l, ri.local)
				if l.failed {
					return
				}
				if is_mem {
					ret_addr := addr
					if len(l.defers) > 0 {
						// Same rule as above: defers run after the returned
						// value is fixed.
						ret_addr = alloca_object(l, ri.type)
						if l.failed {
							return
						}
						blit(&l.b, ret_addr, addr, i64(types.size_of(l.tt, ri.type)))
					}
					emit_defers_above(l, 0, stmt.pos)
					if l.failed || l.terminated {
						return
					}
					ret(&l.b, ret_addr)
				} else {
					v := load(&l.b, addr, ri.type)
					emit_defers_above(l, 0, stmt.pos)
					if l.failed || l.terminated {
						return
					}
					ret(&l.b, v)
				}
			}
		}
		l.terminated = true

	case .Expr:
		if is_multi_call_expr(l, stmt.expr) {
			// A call statement whose results are all discarded still has to
			// invoke the multi-return ABI (the hidden result buffer).
			_ = lower_multi_call(l, stmt.expr)
		} else {
			_ = lower_expr(l, stmt.expr)
		}

	case .If:
		lower_if(l, stmt)

	case .Block:
		if stmt.label != "" {
			lower_labeled_block(l, stmt)
			return
		}
		mark := len(l.defers)
		for s in stmt.body {
			if l.failed || l.terminated {
				break
			}
			lower_stmt(l, s)
		}
		if l.failed {
			return
		}
		if l.terminated {
			truncate_defers(l, mark)
		} else if !stmt.no_defer_scope {
			// A `when` block opens no scope: its defers stay registered for
			// the enclosing scope.
			emit_and_pop_defers(l, mark)
		}

	case .For:
		lower_for(l, stmt)

	case .For_Map:
		lower_for_map(l, stmt)

	case .For_String:
		lower_for_string(l, stmt)

	case .Switch:
		lower_switch(l, stmt)

	case .Fallthrough:
		if l.fallthrough_bb == INVALID_BLOCK {
			lower_fail(l, "fallthrough outside a switch case")
			return
		}
		// The case scope ends here: run its defers before entering the next
		// case body (the direct emitter emits them textually in the same
		// place). The case loop truncates the compile-time stack afterwards.
		emit_defers_above(l, l.fallthrough_defer_mark)
		if l.failed || l.terminated {
			return
		}
		br(&l.b, l.fallthrough_bb)
		l.terminated = true

	case .Defer:
		register_defer(l, stmt)

	case .Break, .Continue:
		if len(l.loops) == 0 {
			lower_fail(l, "break/continue outside a loop")
			return
		}
		// Mirrors the direct emitter: a labeled target is searched innermost
		// first, an unlabeled `break` takes the innermost loop or switch, and
		// an unlabeled `continue` skips break-only targets (switch, labeled
		// block/if).
		idx := len(l.loops) - 1
		if stmt.label != "" {
			idx = -1
			for i := len(l.loops) - 1; i >= 0; i -= 1 {
				if stmt.kind == .Continue && l.loops[i].is_break_only {
					continue
				}
				if l.loops[i].label == stmt.label {
					idx = i
					break
				}
			}
		} else if stmt.kind == .Continue {
			for idx >= 0 && l.loops[idx].is_break_only {
				idx -= 1
			}
		} else {
			for idx >= 0 && !l.loops[idx].unlabeled_break {
				idx -= 1
			}
		}
		if idx < 0 {
			lower_fail(l, "break/continue without a target")
			return
		}
		target := l.loops[idx]
		dest := target.break_bb if stmt.kind == .Break else target.continue_bb
		if dest == INVALID_BLOCK {
			lower_fail(l, "break/continue without a target")
			return
		}
		emit_defers_above(l, target.defer_mark, stmt.pos)
		if l.failed || l.terminated {
			return
		}
		br(&l.b, dest)
		l.terminated = true

	case .Soa_Merge:
		lower_soa_merge(l, stmt)

	case:
		lower_failf(l, "unsupported statement: %s", stmt.kind)
	}
}

@(private)
lower_if :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	if stmt.init != nil {
		lower_stmt(l, stmt.init)
		if l.failed || l.terminated {
			return
		}
	}
	// A labeled if is a break target for `break label` (the inliner emits
	// labeled blocks, but user code can label an if too).
	if_mark := len(l.defers)
	exit_bb := INVALID_BLOCK
	if stmt.label != "" {
		exit_bb = create_block(&l.b)
		outer_continue := INVALID_BLOCK
		if len(l.loops) > 0 {
			outer_continue = l.loops[len(l.loops) - 1].continue_bb
		}
		append(&l.loops, Loop_Target{break_bb = exit_bb, continue_bb = outer_continue, label = stmt.label, is_break_only = true, defer_mark = if_mark})
	}
	cond := lower_expr(l, stmt.cond)
	if l.failed {
		if exit_bb != INVALID_BLOCK {
			pop(&l.loops)
		}
		return
	}
	then_bb := create_block(&l.b)
	else_bb := create_block(&l.b)
	join_bb := create_block(&l.b)
	cond_br(&l.b, cond, then_bb, else_bb)

	switch_block(&l.b, then_bb)
	l.terminated = false
	for s in stmt.body {
		if l.failed || l.terminated {
			break
		}
		lower_stmt(l, s)
	}
	if !l.failed {
		if l.terminated {
			truncate_defers(l, if_mark)
		} else {
			emit_and_pop_defers(l, if_mark)
			truncate_defers(l, if_mark)
		}
	}
	then_falls := !l.failed && !l.terminated
	if then_falls {
		br(&l.b, join_bb)
	}

	switch_block(&l.b, else_bb)
	l.terminated = false
	truncate_defers(l, if_mark)
	for s in stmt.else_body {
		if l.failed || l.terminated {
			break
		}
		lower_stmt(l, s)
	}
	if !l.failed {
		if l.terminated {
			truncate_defers(l, if_mark)
		} else {
			emit_and_pop_defers(l, if_mark)
			truncate_defers(l, if_mark)
		}
	}
	else_falls := !l.failed && !l.terminated
	if else_falls {
		br(&l.b, join_bb)
	}

	if l.failed {
		if exit_bb != INVALID_BLOCK {
			pop(&l.loops)
		}
		return
	}
	switch_block(&l.b, join_bb)
	// Breaks out of the if target exit_bb, so the join is dead only when no
	// arm falls through and no break landed there.
	if len(l.fn.blocks[int(join_bb)].preds) == 0 {
		unreachable(&l.b)
		l.terminated = true
	} else {
		l.terminated = false
	}
	if exit_bb != INVALID_BLOCK {
		pop(&l.loops)
		if !l.terminated {
			br(&l.b, exit_bb)
		}
		switch_block(&l.b, exit_bb)
		if len(l.fn.blocks[int(exit_bb)].preds) == 0 {
			unreachable(&l.b)
			l.terminated = true
		} else {
			l.terminated = false
		}
	}
}

// lower_labeled_block lowers `label: { ... }`: the block is a break target
// (the inliner wraps a spliced callee body this way, turning its returns into
// `break __odinc_inline$`).
@(private)
lower_labeled_block :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	mark := len(l.defers)
	exit_bb := create_block(&l.b)
	outer_continue := INVALID_BLOCK
	if len(l.loops) > 0 {
		outer_continue = l.loops[len(l.loops) - 1].continue_bb
	}
	append(&l.loops, Loop_Target{break_bb = exit_bb, continue_bb = outer_continue, label = stmt.label, is_break_only = true, defer_mark = mark})
	for s in stmt.body {
		if l.failed || l.terminated {
			break
		}
		lower_stmt(l, s)
	}
	pop(&l.loops)
	if l.failed {
		return
	}
	if l.terminated {
		truncate_defers(l, mark)
	} else {
		emit_and_pop_defers(l, mark)
		truncate_defers(l, mark)
		if !l.failed && !l.terminated {
			br(&l.b, exit_bb)
		}
	}
	switch_block(&l.b, exit_bb)
	if len(l.fn.blocks[int(exit_bb)].preds) == 0 {
		unreachable(&l.b)
		l.terminated = true
	} else {
		l.terminated = false
	}
}

// lower_for lowers C-style, while and infinite loops (range loops are
// desugared to C-style loops by the frontend). break/continue jump to the
// exit/post blocks; there are no defers to unwind in the M8.1 subset.
@(private)
lower_for :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	if stmt.init != nil {
		lower_stmt(l, stmt.init)
		if l.failed || l.terminated {
			return
		}
	}
	header := create_block(&l.b)
	body := create_block(&l.b)
	post := create_block(&l.b)
	exit := create_block(&l.b)
	br(&l.b, header)
	loop_defer_mark := len(l.defers)
	append(&l.loops, Loop_Target{break_bb = exit, continue_bb = post, label = stmt.label, unlabeled_break = true, defer_mark = loop_defer_mark})

	switch_block(&l.b, header)
	l.terminated = false
	if stmt.cond != nil {
		cond := lower_expr(l, stmt.cond)
		if l.failed {
			pop(&l.loops)
			return
		}
		cond_br(&l.b, cond, body, exit)
	} else {
		br(&l.b, body)
	}

	switch_block(&l.b, body)
	l.terminated = false
	truncate_defers(l, loop_defer_mark)
	for s in stmt.body {
		if l.failed || l.terminated {
			break
		}
		lower_stmt(l, s)
	}
	if !l.failed {
		if l.terminated {
			truncate_defers(l, loop_defer_mark)
		} else {
			emit_and_pop_defers(l, loop_defer_mark)
			truncate_defers(l, loop_defer_mark)
			if !l.failed && !l.terminated {
				br(&l.b, post)
			}
		}
	}

	switch_block(&l.b, post)
	l.terminated = false
	if stmt.post != nil {
		lower_stmt(l, stmt.post)
	}
	if !l.failed && !l.terminated {
		br(&l.b, header)
	}

	pop(&l.loops)
	switch_block(&l.b, exit)
	if len(l.fn.blocks[int(exit)].preds) == 0 {
		// No edge reaches the loop exit (an infinite loop, or every path
		// breaks/returns elsewhere): the block is dead.
		unreachable(&l.b)
		l.terminated = true
	} else {
		l.terminated = false
	}
}

// --- for over maps and strings ---
//
// The frontend desugars slice/array ranges into C-style loops, but map and
// string iteration stay dedicated statements (the map walks the runtime
// table; the string decodes runes). Both are lowered here as a faithful port
// of the direct emitter's algorithms (src/backend/x64/module_emit.odin), with
// frame temps where the direct emitter keeps rbp slots: the loop state is
// memory, so the decode CFGs need no hand-built phis.

// open_block switches to `bb` with a fresh (unterminated) statement position.
@(private)
open_block :: proc(l: ^Lowerer, bb: Block_ID) {
	switch_block(&l.b, bb)
	l.terminated = false
}

// as_type bitcasts `v` to `to` when its type differs (same-size
// reinterpretation; used where a store or load requires an exact type).
@(private)
as_type :: proc(l: ^Lowerer, v: Value_ID, to: types.ID) -> Value_ID {
	if l.fn.values[int(v)].type == to {
		return v
	}
	return convert(&l.b, .Bitcast, to, v)
}

// load_scalar_at loads a value of type `ty` from the address `base + off`
// (both unsigned words; the address is bitcast to ^ty first).
@(private)
load_scalar_at :: proc(l: ^Lowerer, base, off: Value_ID, ty: types.ID) -> Value_ID {
	addr := binary(&l.b, .Add, types.U64, base, off)
	return load(&l.b, as_type(l, addr, types.add_pointer(l.tt, ty)), ty)
}

// lower_for_map lowers `for k, v in m` over the runtime table exactly like
// the direct emitter: walk hash slots 0..<cap, skip empty and tombstoned
// ones (MSB of the hash), and copy or address the key/value cell of the
// packed region. Iteration order is the table order (unspecified in Odin but
// identical to the direct backend's), and a deleted entry is skipped.
@(private)
lower_for_map :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	tt := l.tt
	base_map := map_base_type(l, stmt.expr.type)
	if types.kind_of(tt, base_map) != .Map {
		lower_fail(l, "for over a non-map type")
		return
	}
	minfo := types.info_of(tt, base_map)
	key_type := minfo.key_elem
	value_type := minfo.elem
	key_size := types.size_of(tt, key_type)
	if key_size < 1 {
		key_size = 1
	}
	value_size := types.size_of(tt, value_type)
	if value_size < 1 {
		value_size = 1
	}
	key_elem, key_epc, key_stride := map_cell_params(l, key_type)
	val_elem, val_epc, val_stride := map_cell_params(l, value_type)

	i_temp := alloca(&l.b, types.U64)

	handle := lower_expr(l, stmt.expr)
	if l.failed {
		return
	}
	data := load(&l.b, field_ptr(&l.b, handle, 0, types.add_pointer(tt, types.U64)), types.U64)

	setup_bb := create_block(&l.b)
	cond_bb := create_block(&l.b)
	body_bb := create_block(&l.b)
	work_bb := create_block(&l.b)
	inc_bb := create_block(&l.b)
	exit_bb := create_block(&l.b)

	nonnull := icmp(&l.b, .Ne, types.BOOL, data, const_int(&l.b, types.U64, 0))
	cond_br(&l.b, nonnull, setup_bb, exit_bb)

	// log2 cap -> cap; the data word doubles as the 64-byte aligned base.
	open_block(l, setup_bb)
	low := binary(&l.b, .And, types.U64, data, const_int(&l.b, types.U64, 63))
	cap := binary(&l.b, .Shl, types.U64, const_int(&l.b, types.U64, 1), low)
	data_base := binary(&l.b, .And, types.U64, data, const_int(&l.b, types.U64, ~u64(63)))
	key_off := lower_map_elem_offset(l, cap, key_elem, key_epc, key_stride)
	val_base := binary(&l.b, .Add, types.U64, data_base, key_off)
	val_off := lower_map_elem_offset(l, cap, val_elem, val_epc, val_stride)
	hash_base := binary(&l.b, .Add, types.U64, val_base, val_off)
	store(&l.b, i_temp, const_int(&l.b, types.U64, 0))
	br(&l.b, cond_bb)

	open_block(l, cond_bb)
	i := load(&l.b, i_temp, types.U64)
	in_range := icmp(&l.b, .Ult, types.BOOL, i, cap)
	cond_br(&l.b, in_range, body_bb, exit_bb)

	open_block(l, body_bb)
	eight := binary(&l.b, .Mul, types.U64, i, const_int(&l.b, types.U64, 8))
	hash_addr := binary(&l.b, .Add, types.U64, hash_base, eight)
	hash := load(&l.b, as_type(l, hash_addr, types.add_pointer(tt, types.U64)), types.U64)
	tomb := binary(&l.b, .Shr, types.U64, hash, const_int(&l.b, types.U64, 63))
	is_empty := icmp(&l.b, .Eq, types.BOOL, hash, const_int(&l.b, types.U64, 0))
	is_tomb := icmp(&l.b, .Ne, types.BOOL, tomb, const_int(&l.b, types.U64, 0))
	skip := binary(&l.b, .Or, types.BOOL, is_empty, is_tomb)
	cond_br(&l.b, skip, inc_bb, work_bb)

	open_block(l, work_bb)
	koff := lower_map_elem_offset(l, i, key_elem, key_epc, key_stride)
	key_addr := binary(&l.b, .Add, types.U64, data_base, koff)
	voff := lower_map_elem_offset(l, i, val_elem, val_epc, val_stride)
	val_addr := binary(&l.b, .Add, types.U64, val_base, voff)
	if stmt.key_local >= 0 {
		slot := local_slot(l, stmt.key_local)
		if l.failed {
			return
		}
		if stmt.key_ref {
			kv := as_type(l, key_addr, l.pd.locals[stmt.key_local].type)
			store(&l.b, slot, kv)
		} else {
			blit(&l.b, slot, key_addr, i64(key_size))
		}
	}
	if stmt.value_local >= 0 {
		slot := local_slot(l, stmt.value_local)
		if l.failed {
			return
		}
		if stmt.iter_ref {
			vv := as_type(l, val_addr, l.pd.locals[stmt.value_local].type)
			store(&l.b, slot, vv)
		} else {
			blit(&l.b, slot, val_addr, i64(value_size))
		}
	}

	mark := len(l.defers)
	append(&l.loops, Loop_Target{break_bb = exit_bb, continue_bb = inc_bb, label = stmt.label, unlabeled_break = true, defer_mark = mark})
	truncate_defers(l, mark)
	for s in stmt.body {
		if l.failed || l.terminated {
			break
		}
		lower_stmt(l, s)
	}
	if l.failed {
		pop(&l.loops)
		return
	}
	if l.terminated {
		truncate_defers(l, mark)
	} else {
		emit_and_pop_defers(l, mark)
		truncate_defers(l, mark)
		if !l.failed && !l.terminated {
			br(&l.b, inc_bb)
		}
	}
	pop(&l.loops)

	open_block(l, inc_bb)
	next_i := binary(&l.b, .Add, types.U64, i, const_int(&l.b, types.U64, 1))
	store(&l.b, i_temp, next_i)
	br(&l.b, cond_bb)

	open_block(l, exit_bb)
	if len(l.fn.blocks[int(exit_bb)].preds) == 0 {
		unreachable(&l.b)
		l.terminated = true
	}
}

// lower_decode_utf8 decodes one UTF-8 code point at `addr` into cp_temp and
// width_temp, byte for byte the direct emitter's decoder: continuation bytes
// are validated, overlong forms and surrogates are rejected, and anything
// malformed yields U+FFFD with width 1 so iteration always advances. `rem` is
// the number of bytes left (len - idx).
@(private)
lower_decode_utf8 :: proc(l: ^Lowerer, addr, rem, cp_temp, width_temp: Value_ID) {
	b0 := load_scalar_at(l, addr, const_int(&l.b, types.U64, 0), types.U8)
	b0w := convert_value(l, b0, types.U8, types.U64)
	store(&l.b, cp_temp, b0w)
	store(&l.b, width_temp, const_int(&l.b, types.U64, 1))

	inv := create_block(&l.b)
	done := create_block(&l.b)
	two := create_block(&l.b)
	three := create_block(&l.b)
	four := create_block(&l.b)
	n1 := create_block(&l.b)
	n2 := create_block(&l.b)
	n3 := create_block(&l.b)
	n4 := create_block(&l.b)
	two_rem_ok := create_block(&l.b)
	two_b1_ok := create_block(&l.b)
	three_rem_ok := create_block(&l.b)
	three_b1_ok := create_block(&l.b)
	three_b2_ok := create_block(&l.b)
	three_range := create_block(&l.b)
	three_sur := create_block(&l.b)
	three_hi := create_block(&l.b)
	four_rem_ok := create_block(&l.b)
	four_b1_ok := create_block(&l.b)
	four_b2_ok := create_block(&l.b)
	four_b3_ok := create_block(&l.b)
	four_range := create_block(&l.b)

	// Decode the first byte's lead class.
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, b0w, const_int(&l.b, types.U64, 0x80)), done, n1)
	open_block(l, n1)
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, b0w, const_int(&l.b, types.U64, 0xC2)), inv, n2)
	open_block(l, n2)
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, b0w, const_int(&l.b, types.U64, 0xE0)), two, n3)
	open_block(l, n3)
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, b0w, const_int(&l.b, types.U64, 0xF0)), three, n4)
	open_block(l, n4)
	cond_br(&l.b, icmp(&l.b, .Ge, types.BOOL, b0w, const_int(&l.b, types.U64, 0xF5)), inv, four)

	// Two-byte sequence: exactly one continuation byte.
	open_block(l, two)
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, rem, const_int(&l.b, types.U64, 2)), inv, two_rem_ok)
	open_block(l, two_rem_ok)
	b1 := load_scalar_at(l, addr, const_int(&l.b, types.U64, 1), types.U8)
	b1w := convert_value(l, b1, types.U8, types.U64)
	bad1 := binary(&l.b, .Or, types.BOOL,
		icmp(&l.b, .Lt, types.BOOL, b1w, const_int(&l.b, types.U64, 0x80)),
		icmp(&l.b, .Ge, types.BOOL, b1w, const_int(&l.b, types.U64, 0xC0)))
	cond_br(&l.b, bad1, inv, two_b1_ok)
	open_block(l, two_b1_ok)
	// cp = (cp & 0x1F) << 6 | (b1 & 0x3F)
	cp2 := binary(&l.b, .Or, types.U64,
		binary(&l.b, .Shl, types.U64,
			binary(&l.b, .And, types.U64, load(&l.b, cp_temp, types.U64), const_int(&l.b, types.U64, 0x1F)),
			const_int(&l.b, types.U64, 6)),
		binary(&l.b, .And, types.U64, b1w, const_int(&l.b, types.U64, 0x3F)))
	store(&l.b, cp_temp, cp2)
	store(&l.b, width_temp, const_int(&l.b, types.U64, 2))
	br(&l.b, done)

	// Three-byte sequence: two continuation bytes, then the range checks.
	open_block(l, three)
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, rem, const_int(&l.b, types.U64, 3)), inv, three_rem_ok)
	open_block(l, three_rem_ok)
	b1 = load_scalar_at(l, addr, const_int(&l.b, types.U64, 1), types.U8)
	b1w = convert_value(l, b1, types.U8, types.U64)
	bad1 = binary(&l.b, .Or, types.BOOL,
		icmp(&l.b, .Lt, types.BOOL, b1w, const_int(&l.b, types.U64, 0x80)),
		icmp(&l.b, .Ge, types.BOOL, b1w, const_int(&l.b, types.U64, 0xC0)))
	cond_br(&l.b, bad1, inv, three_b1_ok)
	open_block(l, three_b1_ok)
	b2 := load_scalar_at(l, addr, const_int(&l.b, types.U64, 2), types.U8)
	b2w := convert_value(l, b2, types.U8, types.U64)
	bad2 := binary(&l.b, .Or, types.BOOL,
		icmp(&l.b, .Lt, types.BOOL, b2w, const_int(&l.b, types.U64, 0x80)),
		icmp(&l.b, .Ge, types.BOOL, b2w, const_int(&l.b, types.U64, 0xC0)))
	cond_br(&l.b, bad2, inv, three_b2_ok)
	open_block(l, three_b2_ok)
	cp3 := binary(&l.b, .Or, types.U64,
		binary(&l.b, .Or, types.U64,
			binary(&l.b, .Shl, types.U64,
				binary(&l.b, .And, types.U64, load(&l.b, cp_temp, types.U64), const_int(&l.b, types.U64, 0xF)),
				const_int(&l.b, types.U64, 12)),
			binary(&l.b, .Shl, types.U64,
				binary(&l.b, .And, types.U64, b1w, const_int(&l.b, types.U64, 0x3F)),
				const_int(&l.b, types.U64, 6))),
		binary(&l.b, .And, types.U64, b2w, const_int(&l.b, types.U64, 0x3F)))
	store(&l.b, cp_temp, cp3)
	store(&l.b, width_temp, const_int(&l.b, types.U64, 3))
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, cp3, const_int(&l.b, types.U64, 0x800)), inv, three_range)
	open_block(l, three_range)
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, cp3, const_int(&l.b, types.U64, 0xD800)), done, three_sur)
	open_block(l, three_sur)
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, cp3, const_int(&l.b, types.U64, 0xE000)), inv, three_hi)
	open_block(l, three_hi)
	br(&l.b, done)

	// Four-byte sequence: three continuation bytes and the final range.
	open_block(l, four)
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, rem, const_int(&l.b, types.U64, 4)), inv, four_rem_ok)
	open_block(l, four_rem_ok)
	b1 = load_scalar_at(l, addr, const_int(&l.b, types.U64, 1), types.U8)
	b1w = convert_value(l, b1, types.U8, types.U64)
	bad1 = binary(&l.b, .Or, types.BOOL,
		icmp(&l.b, .Lt, types.BOOL, b1w, const_int(&l.b, types.U64, 0x80)),
		icmp(&l.b, .Ge, types.BOOL, b1w, const_int(&l.b, types.U64, 0xC0)))
	cond_br(&l.b, bad1, inv, four_b1_ok)
	open_block(l, four_b1_ok)
	b2 = load_scalar_at(l, addr, const_int(&l.b, types.U64, 2), types.U8)
	b2w = convert_value(l, b2, types.U8, types.U64)
	bad2 = binary(&l.b, .Or, types.BOOL,
		icmp(&l.b, .Lt, types.BOOL, b2w, const_int(&l.b, types.U64, 0x80)),
		icmp(&l.b, .Ge, types.BOOL, b2w, const_int(&l.b, types.U64, 0xC0)))
	cond_br(&l.b, bad2, inv, four_b2_ok)
	open_block(l, four_b2_ok)
	b3 := load_scalar_at(l, addr, const_int(&l.b, types.U64, 3), types.U8)
	b3w := convert_value(l, b3, types.U8, types.U64)
	bad3 := binary(&l.b, .Or, types.BOOL,
		icmp(&l.b, .Lt, types.BOOL, b3w, const_int(&l.b, types.U64, 0x80)),
		icmp(&l.b, .Ge, types.BOOL, b3w, const_int(&l.b, types.U64, 0xC0)))
	cond_br(&l.b, bad3, inv, four_b3_ok)
	open_block(l, four_b3_ok)
	cp4 := binary(&l.b, .Or, types.U64,
		binary(&l.b, .Or, types.U64,
			binary(&l.b, .Or, types.U64,
				binary(&l.b, .Shl, types.U64,
					binary(&l.b, .And, types.U64, load(&l.b, cp_temp, types.U64), const_int(&l.b, types.U64, 7)),
					const_int(&l.b, types.U64, 18)),
				binary(&l.b, .Shl, types.U64,
					binary(&l.b, .And, types.U64, b1w, const_int(&l.b, types.U64, 0x3F)),
					const_int(&l.b, types.U64, 12))),
			binary(&l.b, .Shl, types.U64,
				binary(&l.b, .And, types.U64, b2w, const_int(&l.b, types.U64, 0x3F)),
				const_int(&l.b, types.U64, 6))),
		binary(&l.b, .And, types.U64, b3w, const_int(&l.b, types.U64, 0x3F)))
	store(&l.b, cp_temp, cp4)
	store(&l.b, width_temp, const_int(&l.b, types.U64, 4))
	cond_br(&l.b, icmp(&l.b, .Lt, types.BOOL, cp4, const_int(&l.b, types.U64, 0x10000)), inv, four_range)
	open_block(l, four_range)
	cond_br(&l.b, icmp(&l.b, .Ge, types.BOOL, cp4, const_int(&l.b, types.U64, 0x110000)), inv, done)

	open_block(l, inv)
	store(&l.b, cp_temp, const_int(&l.b, types.U64, 0xFFFD))
	store(&l.b, width_temp, const_int(&l.b, types.U64, 1))
	br(&l.b, done)

	open_block(l, done)
}

// lower_decode_utf16 decodes one UTF-16 code unit at `addr` (`rem` units are
// left): a surrogate pair combines into one code point with width 2, an
// unpaired surrogate becomes U+FFFD with width 1 - the direct emitter's rules.
@(private)
lower_decode_utf16 :: proc(l: ^Lowerer, addr, rem, cp_temp, width_temp: Value_ID) {
	u16p := types.add_pointer(l.tt, types.U16)
	unit := load(&l.b, as_type(l, addr, u16p), types.U16)
	store(&l.b, cp_temp, convert_value(l, unit, types.U16, types.U64))
	store(&l.b, width_temp, const_int(&l.b, types.U64, 1))

	high := create_block(&l.b)
	low := create_block(&l.b)
	enough := create_block(&l.b)
	combine := create_block(&l.b)
	fffd := create_block(&l.b)
	done := create_block(&l.b)

	// unit < 0xD800: an ordinary BMP unit (already stored).
	cond_br(&l.b, icmp(&l.b, .Ult, types.BOOL, unit, const_int(&l.b, types.U16, 0xD800)), done, high)
	open_block(l, high)
	// unit < 0xDC00: a high surrogate; 0xDC00..0xDFFF is an unpaired low one.
	cond_br(&l.b, icmp(&l.b, .Ult, types.BOOL, unit, const_int(&l.b, types.U16, 0xDC00)), enough, low)
	open_block(l, low)
	cond_br(&l.b, icmp(&l.b, .Ult, types.BOOL, unit, const_int(&l.b, types.U16, 0xE000)), fffd, done)
	open_block(l, enough)
	has_next := icmp(&l.b, .Ugt, types.BOOL, rem, const_int(&l.b, types.U64, 1))
	cond_br(&l.b, has_next, combine, fffd)
	open_block(l, combine)
	next := load(&l.b, as_type(l, binary(&l.b, .Add, types.U64, addr, const_int(&l.b, types.U64, 2)), u16p), types.U16)
	in_low := binary(&l.b, .And, types.BOOL,
		icmp(&l.b, .Uge, types.BOOL, next, const_int(&l.b, types.U16, 0xDC00)),
		icmp(&l.b, .Ult, types.BOOL, next, const_int(&l.b, types.U16, 0xE000)))
	pair_bb := create_block(&l.b)
	cond_br(&l.b, in_low, pair_bb, fffd)
	open_block(l, pair_bb)
	hi_bits := binary(&l.b, .Shl, types.U16, binary(&l.b, .Sub, types.U16, unit, const_int(&l.b, types.U16, 0xD800)), const_int(&l.b, types.U16, 10))
	lo_bits := binary(&l.b, .Sub, types.U16, next, const_int(&l.b, types.U16, 0xDC00))
	cp := binary(&l.b, .Add, types.U64,
		const_int(&l.b, types.U64, 0x10000),
		convert_value(l, binary(&l.b, .Or, types.U16, hi_bits, lo_bits), types.U16, types.U64))
	store(&l.b, cp_temp, cp)
	store(&l.b, width_temp, const_int(&l.b, types.U64, 2))
	br(&l.b, done)
	open_block(l, fffd)
	store(&l.b, cp_temp, const_int(&l.b, types.U64, 0xFFFD))
	store(&l.b, width_temp, const_int(&l.b, types.U64, 1))
	br(&l.b, done)
	open_block(l, done)
}

// lower_cstring_len counts the units of a NUL-terminated string (bytes for
// cstring, 16-bit units for cstring16) with the direct emitter's strlen walk.
@(private)
lower_cstring_len :: proc(l: ^Lowerer, ptr: Value_ID, elem_type, result_type: types.ID) -> Value_ID {
	ptr_temp := alloca(&l.b, types.U64)
	len_temp := alloca(&l.b, types.U64)
	store(&l.b, ptr_temp, as_type(l, ptr, types.U64))
	store(&l.b, len_temp, const_int(&l.b, types.U64, 0))
	loop_bb := create_block(&l.b)
	more_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	base0 := load(&l.b, ptr_temp, types.U64)
	cond_br(&l.b, icmp(&l.b, .Ne, types.BOOL, base0, const_int(&l.b, types.U64, 0)), loop_bb, done_bb)
	esize := max(types.size_of(l.tt, elem_type), 1)
	open_block(l, loop_bb)
	base := load(&l.b, ptr_temp, types.U64)
	n := load(&l.b, len_temp, types.U64)
	off := binary(&l.b, .Mul, types.U64, n, const_int(&l.b, types.U64, u64(esize)))
	c := load_scalar_at(l, base, off, elem_type)
	cond_br(&l.b, icmp(&l.b, .Ne, types.BOOL, convert_value(l, c, elem_type, types.U64), const_int(&l.b, types.U64, 0)), more_bb, done_bb)
	open_block(l, more_bb)
	store(&l.b, len_temp, binary(&l.b, .Add, types.U64, n, const_int(&l.b, types.U64, 1)))
	br(&l.b, loop_bb)
	open_block(l, done_bb)
	return convert_value(l, load(&l.b, len_temp, types.U64), types.U64, result_type)
}

// lower_for_string lowers `for c, i in s` over string/cstring (and pointers to
// them), matching the direct emitter: the value is the decoded rune and the
// key the byte index, advancing by the rune's width.
@(private)
lower_for_string :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	tt := l.tt
	str_type := stmt.expr.type
	is_cstr := types.kind_of(tt, str_type) == .CString
	is_u16 := types.info_of(tt, str_type).string_encoding == 1
	ptr_elem_kind := types.Kind.Invalid
	if types.kind_of(tt, str_type) == .Pointer {
		ptr_elem := types.elem_of(tt, str_type)
		ptr_elem_kind = types.kind_of(tt, ptr_elem)
		is_u16 = types.info_of(tt, ptr_elem).string_encoding == 1
		if ptr_elem_kind == .CString {
			is_cstr = true
		}
	}
	// UTF-16 strings count 16-bit code units; the index and the decoder work
	// in units too (the direct emitter's loop).
	elem_type: types.ID = is_u16 ? types.U16 : types.U8
	elem_size: u64 = is_u16 ? 2 : 1

	ptr_temp := alloca(&l.b, types.U64)
	len_temp := alloca(&l.b, types.U64)
	idx_temp := alloca(&l.b, types.U64)
	width_temp := alloca(&l.b, types.U64)
	cp_temp := alloca(&l.b, types.U64)
	end_temp := alloca(&l.b, types.U64)
	start_temp := alloca(&l.b, types.U64)

	v := lower_expr(l, stmt.expr)
	if l.failed {
		return
	}
	if ptr_elem_kind == .String {
		// v is ^string: the header fields are the data and length words.
		data := load(&l.b, field_ptr(&l.b, v, 0, types.add_pointer(tt, types.U64)), types.U64)
		store(&l.b, ptr_temp, data)
		ln := load(&l.b, field_ptr(&l.b, v, 8, types.add_pointer(tt, types.U64)), types.U64)
		store(&l.b, len_temp, ln)
	} else if is_cstr {
		if ptr_elem_kind == .CString {
			v = load(&l.b, as_type(l, v, types.add_pointer(tt, types.RAWPTR)), types.RAWPTR)
		}
		pv := as_type(l, v, types.U64)
		store(&l.b, ptr_temp, pv)
		// strlen: walk to the first zero unit.
		store(&l.b, len_temp, lower_cstring_len(l, pv, elem_type, types.U64))
	} else {
		if value_class(tt, str_type) != .Pair_Int {
			lower_fail(l, "for over a non-string value")
			return
		}
		store(&l.b, ptr_temp, pair_lo(&l.b, types.U64, v))
		store(&l.b, len_temp, pair_hi(&l.b, types.U64, v))
	}

	if stmt.reverse {
		// #reverse walks `end` down from len(s), decoding the last rune of
		// s[:end] each step (the official lowering).
		store(&l.b, end_temp, load(&l.b, len_temp, types.U64))
	} else {
		store(&l.b, idx_temp, const_int(&l.b, types.U64, 0))
	}
	cond_bb := create_block(&l.b)
	decode_bb := create_block(&l.b)
	post_bb := create_block(&l.b)
	exit_bb := create_block(&l.b)
	br(&l.b, cond_bb)

	open_block(l, cond_bb)
	idx := INVALID_VALUE
	ln := INVALID_VALUE
	if stmt.reverse {
		cond_br(&l.b, icmp(&l.b, .Ugt, types.BOOL, load(&l.b, end_temp, types.U64), const_int(&l.b, types.U64, 0)), decode_bb, exit_bb)
	} else {
		idx = load(&l.b, idx_temp, types.U64)
		ln = load(&l.b, len_temp, types.U64)
		cond_br(&l.b, icmp(&l.b, .Ult, types.BOOL, idx, ln), decode_bb, exit_bb)
	}

	open_block(l, decode_bb)
	ptr := load(&l.b, ptr_temp, types.U64)
	if stmt.reverse {
		end_v := load(&l.b, end_temp, types.U64)
		start0 := binary(&l.b, .Sub, types.U64, end_v, const_int(&l.b, types.U64, 1))
		store(&l.b, start_temp, start0)
		if is_u16 {
			// runtime.string16_decode_last_rune: the last unit's rune, a low
			// surrogate pairs with the preceding high one (width 2 whenever a
			// previous unit exists), unpaired surrogates are Rune_Error.
			c_v := load_scalar_at(l, ptr, binary(&l.b, .Mul, types.U64, start0, const_int(&l.b, types.U64, 2)), types.U16)
			cw := convert_value(l, c_v, types.U16, types.U64)
			is_low := binary(&l.b, .And, types.BOOL,
				icmp(&l.b, .Uge, types.BOOL, cw, const_int(&l.b, types.U64, 0xDC00)),
				icmp(&l.b, .Ult, types.BOOL, cw, const_int(&l.b, types.U64, 0xE000)))
			is_high := binary(&l.b, .And, types.BOOL,
				icmp(&l.b, .Uge, types.BOOL, cw, const_int(&l.b, types.U64, 0xD800)),
				icmp(&l.b, .Ult, types.BOOL, cw, const_int(&l.b, types.U64, 0xDC00)))
			n_ge1 := icmp(&l.b, .Uge, types.BOOL, end_v, const_int(&l.b, types.U64, 2))
			prev_pos := select_value(&l.b, types.U64, n_ge1,
				binary(&l.b, .Sub, types.U64, start0, const_int(&l.b, types.U64, 1)),
				const_int(&l.b, types.U64, 0))
			prev_off := binary(&l.b, .Mul, types.U64, prev_pos, const_int(&l.b, types.U64, 2))
			prev := convert_value(l, load_scalar_at(l, ptr, prev_off, types.U16), types.U16, types.U64)
			prev_high := binary(&l.b, .And, types.BOOL,
				icmp(&l.b, .Uge, types.BOOL, prev, const_int(&l.b, types.U64, 0xD800)),
				icmp(&l.b, .Ult, types.BOOL, prev, const_int(&l.b, types.U64, 0xDC00)))
			pair := binary(&l.b, .And, types.BOOL,
				binary(&l.b, .And, types.BOOL, is_low, n_ge1), prev_high)
			combined := binary(&l.b, .Add, types.U64,
				binary(&l.b, .Or, types.U64,
					binary(&l.b, .Shl, types.U64,
						binary(&l.b, .Sub, types.U64, prev, const_int(&l.b, types.U64, 0xD800)),
						const_int(&l.b, types.U64, 10)),
					binary(&l.b, .Sub, types.U64, cw, const_int(&l.b, types.U64, 0xDC00))),
				const_int(&l.b, types.U64, 0x10000))
			bad := binary(&l.b, .Or, types.BOOL, is_low, is_high)
			cp_v := select_value(&l.b, types.U64, pair, combined,
				select_value(&l.b, types.U64, bad, const_int(&l.b, types.U64, 0xFFFD), cw))
			store(&l.b, cp_temp, cp_v)
			w_v := select_value(&l.b, types.U64,
				binary(&l.b, .And, types.BOOL, is_low, n_ge1),
				const_int(&l.b, types.U64, 2), const_int(&l.b, types.U64, 1))
			store(&l.b, width_temp, w_v)
		} else {
			// runtime.string_decode_last_rune: an ASCII last byte is its own
			// rune, otherwise scan back to the lead byte (at most 4 bytes) and
			// decode s[start:end].
			scan_bb := create_block(&l.b)
			check_bb := create_block(&l.b)
			scan_done_bb := create_block(&l.b)
			first := load_scalar_at(l, ptr, start0, types.U8)
			firstw := convert_value(l, first, types.U8, types.U64)
			limit_v := select_value(&l.b, types.U64,
				icmp(&l.b, .Ugt, types.BOOL, end_v, const_int(&l.b, types.U64, 4)),
				binary(&l.b, .Sub, types.U64, end_v, const_int(&l.b, types.U64, 4)),
				const_int(&l.b, types.U64, 0))
			cond_br(&l.b, icmp(&l.b, .Ult, types.BOOL, firstw, const_int(&l.b, types.U64, 0x80)), scan_done_bb, scan_bb)
			open_block(l, scan_bb)
			st := binary(&l.b, .Sub, types.U64, load(&l.b, start_temp, types.U64), const_int(&l.b, types.U64, 1))
			store(&l.b, start_temp, st)
			cond_br(&l.b, icmp(&l.b, .Ge, types.BOOL, st, limit_v), check_bb, scan_done_bb)
			open_block(l, check_bb)
			cb := load_scalar_at(l, ptr, st, types.U8)
			cbw := convert_value(l, cb, types.U8, types.U64)
			is_cont := icmp(&l.b, .Eq, types.BOOL,
				binary(&l.b, .And, types.U64, cbw, const_int(&l.b, types.U64, 0xC0)),
				const_int(&l.b, types.U64, 0x80))
			cond_br(&l.b, is_cont, scan_bb, scan_done_bb)
			open_block(l, scan_done_bb)
			st2 := load(&l.b, start_temp, types.U64)
			clamped := select_value(&l.b, types.U64,
				icmp(&l.b, .Lt, types.BOOL, st2, const_int(&l.b, types.U64, 0)),
				const_int(&l.b, types.U64, 0), st2)
			store(&l.b, start_temp, clamped)
			st3 := load(&l.b, start_temp, types.U64)
			addr_r := binary(&l.b, .Add, types.U64, ptr, st3)
			rem_r := binary(&l.b, .Sub, types.U64, end_v, st3)
			lower_decode_utf8(l, addr_r, rem_r, cp_temp, width_temp)
			// Bytes from `start` not forming one rune ending at `end` are
			// Rune_Error of width 1.
			sum := binary(&l.b, .Add, types.U64, st3, load(&l.b, width_temp, types.U64))
			mismatch := icmp(&l.b, .Ne, types.BOOL, sum, end_v)
			store(&l.b, cp_temp, select_value(&l.b, types.U64, mismatch,
				const_int(&l.b, types.U64, 0xFFFD), load(&l.b, cp_temp, types.U64)))
			store(&l.b, width_temp, select_value(&l.b, types.U64, mismatch,
				const_int(&l.b, types.U64, 1), load(&l.b, width_temp, types.U64)))
		}
		e2 := binary(&l.b, .Sub, types.U64, end_v, load(&l.b, width_temp, types.U64))
		store(&l.b, end_temp, e2)
	} else {
		byte_off := binary(&l.b, .Mul, types.U64, idx, const_int(&l.b, types.U64, elem_size))
		addr := binary(&l.b, .Add, types.U64, ptr, byte_off)
		rem := binary(&l.b, .Sub, types.U64, ln, idx)
		if is_u16 {
			lower_decode_utf16(l, addr, rem, cp_temp, width_temp)
		} else {
			lower_decode_utf8(l, addr, rem, cp_temp, width_temp)
		}
	}
	if l.failed {
		return
	}
	if stmt.value_local >= 0 {
		slot := local_slot(l, stmt.value_local)
		if l.failed {
			return
		}
		cp := load(&l.b, cp_temp, types.U64)
		store(&l.b, slot, convert(&l.b, .Trunc, l.pd.locals[stmt.value_local].type, cp))
	}
	if stmt.key_local >= 0 {
		slot := local_slot(l, stmt.key_local)
		if l.failed {
			return
		}
		key_v := idx
		if stmt.reverse {
			// The index variable is the rune start, bound after the width
			// is subtracted (the official lowering).
			key_v = load(&l.b, end_temp, types.U64)
		}
		store(&l.b, slot, as_type(l, key_v, l.pd.locals[stmt.key_local].type))
	}

	mark := len(l.defers)
	append(&l.loops, Loop_Target{break_bb = exit_bb, continue_bb = post_bb, label = stmt.label, unlabeled_break = true, defer_mark = mark})
	truncate_defers(l, mark)
	for s in stmt.body {
		if l.failed || l.terminated {
			break
		}
		lower_stmt(l, s)
	}
	if l.failed {
		pop(&l.loops)
		return
	}
	if l.terminated {
		truncate_defers(l, mark)
	} else {
		emit_and_pop_defers(l, mark)
		truncate_defers(l, mark)
		if !l.failed && !l.terminated {
			br(&l.b, post_bb)
		}
	}
	pop(&l.loops)

	open_block(l, post_bb)
	if !stmt.reverse {
		next_idx := binary(&l.b, .Add, types.U64, load(&l.b, idx_temp, types.U64), load(&l.b, width_temp, types.U64))
		store(&l.b, idx_temp, next_idx)
	}
	br(&l.b, cond_bb)

	open_block(l, exit_bb)
	if len(l.fn.blocks[int(exit_bb)].preds) == 0 {
		unreachable(&l.b)
		l.terminated = true
	}
}

// lower_switch lowers a switch as a chain of compare-and-branch blocks to the
// case bodies (in source order), falling through to the default body or the
// exit block. Range cases lower to two compares. The switch is pushed as a
// break target whose continue target is the enclosing loop's, so break and
// continue keep their Odin meanings inside cases. A type switch compares the
// union tag / any type id (the case values are already tag literals) and binds
// each case's payload to its local.
@(private)
lower_switch :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	if stmt.init != nil {
		lower_stmt(l, stmt.init)
		if l.failed || l.terminated {
			return
		}
	}
	is_type_switch := stmt.is_type_switch
	if !is_type_switch {
		for c in stmt.cases {
			// The inliner leaves bound_local at its zero value for cases
			// without a binding (it should be -1); an invalid bound type is
			// no binding at all.
			if c.bound_local >= 0 && c.bound_type != types.INVALID && c.bound_ref {
				lower_fail(l, "switch with reference binding")
				return
			}
		}
	}
	has_tag := stmt.expr != nil
	tag := INVALID_VALUE
	tag_type := types.INVALID
	tt_tag: Type_Tag
	if is_type_switch {
		base := stmt.switch_base
		if base == nil && stmt.expr != nil {
			base = stmt.expr.left
		}
		tagged: bool
		tt_tag, tagged = lower_type_tag(l, base)
		if !tagged {
			return
		}
		tag = tt_tag.tag
		tag_type = types.U64
	} else if has_tag {
		tag = lower_expr(l, stmt.expr)
		if l.failed {
			return
		}
		tag_type = stmt.expr.type
		if types.kind_of(l.tt, tag_type) == .Bool {
			// A bool byte is truthy (transmute can make it 2): match the
			// direct emitter's canonicalized switch tag.
			tag = icmp(&l.b, .Ne, types.BOOL, tag, const_int(&l.b, types.BOOL, 0))
			tag_type = types.BOOL
		}
	}
	exit_bb := create_block(&l.b)
	body_bbs := make([]Block_ID, len(stmt.cases))
	defer delete(body_bbs)
	default_idx := -1
	for _, ci in stmt.cases {
		body_bbs[ci] = create_block(&l.b)
		if stmt.cases[ci].is_default {
			default_idx = ci
		}
	}
	signed_tag := has_tag && types.is_signed_integer(l.tt, tag_type)
	for ci in 0 ..< len(stmt.cases) {
		c := &stmt.cases[ci]
		if c.is_default {
			continue
		}
		for v in c.values {
			next_bb := create_block(&l.b)
			if has_tag && v.kind == .Range_Expr {
				// Both bounds evaluate in the entry block, before either
				// compare, like the reference: a failing lower bound does not
				// skip the upper-bound expression.
				hi_bb := create_block(&l.b)
				lo_raw := lower_expr(l, v.left)
				if l.failed {
					return
				}
				lo := convert_value(l, lo_raw, v.left.type, tag_type)
				if l.failed {
					return
				}
				hi_raw := lower_expr(l, v.right)
				if l.failed {
					return
				}
				hi := convert_value(l, hi_raw, v.right.type, tag_type)
				if l.failed {
					return
				}
				tag_kind_sw := types.kind_of(l.tt, tag_type)
				is_cstring_tag := tag_kind_sw == .CString
				is_float_tag_sw := tag_kind_sw == .F16 || tag_kind_sw == .F32 || tag_kind_sw == .F64
				is_string_tag_sw := tag_kind_sw == .String
				ge: Value_ID
				if is_cstring_tag {
					ge = lower_cstring_cmp(l, tag_type, tag, lo, .Ge)
				} else if is_float_tag_sw || is_string_tag_sw {
					ge = lower_binary(l, .Ge, tag_type, types.BOOL, tag, lo)
				} else {
					ge = icmp(&l.b, signed_tag ? .Ge : .Uge, types.BOOL, tag, lo)
				}
				if l.failed {
					return
				}
				cond_br(&l.b, ge, hi_bb, next_bb)
				switch_block(&l.b, hi_bb)
				l.terminated = false
				hi_pred: Cmp_Pred = v.or_index == 1 ? (signed_tag ? .Le : .Ule) : (signed_tag ? .Lt : .Ult)
				le: Value_ID
				if is_cstring_tag {
					le = lower_cstring_cmp(l, tag_type, tag, hi, v.or_index == 1 ? .Le : .Lt)
				} else if is_float_tag_sw || is_string_tag_sw {
					le = lower_binary(l, v.or_index == 1 ? .Le : .Lt, tag_type, types.BOOL, tag, hi)
				} else {
					le = icmp(&l.b, hi_pred, types.BOOL, tag, hi)
				}
				if l.failed {
					return
				}
				cond_br(&l.b, le, body_bbs[ci], next_bb)
			} else if has_tag {
				val: Value_ID
				if is_type_switch {
					// Type-switch case values are tag literals (union variant
					// tag or type id), already in the tag's number space. An
					// `any` switch compares type ids, which must be the
					// process-independent image ids; a union switch compares
					// variant tags, which are layout-local by definition.
					if v.kind != .Int_Literal {
						lower_fail(l, "type switch case is not a type")
						return
					}
					tag_v := v.int_value
					if !tt_tag.is_union {
						tag_v = lower_image_id(l, types.ID(tag_v))
					}
					val = const_int(&l.b, types.U64, tag_v)
				} else {
					val_raw := lower_expr(l, v)
					if l.failed {
						return
					}
					val = convert_value(l, val_raw, v.type, tag_type)
					if l.failed {
						return
					}
				}
				cond := lower_binary(l, .Eq, tag_type, types.BOOL, tag, val)
				if l.failed {
					return
				}
				cond_br(&l.b, cond, body_bbs[ci], next_bb)
			} else {
				cond := lower_expr(l, v)
				if l.failed {
					return
				}
				cond_br(&l.b, cond, body_bbs[ci], next_bb)
			}
			switch_block(&l.b, next_bb)
			l.terminated = false
		}
	}
	if default_idx >= 0 {
		br(&l.b, body_bbs[default_idx])
	} else {
		br(&l.b, exit_bb)
	}

	outer_continue := INVALID_BLOCK
	if len(l.loops) > 0 {
		outer_continue = l.loops[len(l.loops) - 1].continue_bb
	}
	switch_mark := len(l.defers)
	append(&l.loops, Loop_Target{break_bb = exit_bb, continue_bb = outer_continue, label = stmt.label, is_break_only = true, unlabeled_break = true, defer_mark = switch_mark})
	saved_fallthrough := l.fallthrough_bb
	saved_ft_mark := l.fallthrough_defer_mark
	for ci in 0 ..< len(stmt.cases) {
		c := &stmt.cases[ci]
		switch_block(&l.b, body_bbs[ci])
		l.terminated = false
		truncate_defers(l, switch_mark)
		case_mark := len(l.defers)
		l.fallthrough_bb = ci + 1 < len(stmt.cases) ? body_bbs[ci + 1] : exit_bb
		l.fallthrough_defer_mark = case_mark
		if c.bound_local >= 0 && (c.bound_type != types.INVALID || is_type_switch) {
			if is_type_switch {
				lower_type_switch_bind(l, c, tt_tag)
				if l.failed {
					break
				}
			} else {
				if !has_tag || c.bound_type != tag_type {
					lower_fail(l, "switch binding of unsupported type")
					break
				}
				if value_class(l.tt, c.bound_type) == .Mem {
					lower_fail(l, "switch binding of aggregate type")
					break
				}
				addr := local_slot(l, c.bound_local)
				if l.failed {
					break
				}
				store(&l.b, addr, tag)
			}
		}
		for s in c.body {
			if l.failed || l.terminated {
				break
			}
			lower_stmt(l, s)
		}
		if l.failed {
			break
		}
		if l.terminated {
			truncate_defers(l, case_mark)
		} else {
			emit_and_pop_defers(l, case_mark)
			truncate_defers(l, case_mark)
			if !l.failed && !l.terminated {
				if c.has_fallthrough {
					br(&l.b, l.fallthrough_bb)
				} else {
					br(&l.b, exit_bb)
				}
			}
		}
	}
	truncate_defers(l, switch_mark)
	pop(&l.loops)
	l.fallthrough_bb = saved_fallthrough
	l.fallthrough_defer_mark = saved_ft_mark
	if l.failed {
		return
	}
	switch_block(&l.b, exit_bb)
	if len(l.fn.blocks[int(exit_bb)].preds) == 0 {
		// No edge reaches the exit (every case returns and there is a
		// default): the block is dead, like an if/else whose arms both
		// return.
		unreachable(&l.b)
		l.terminated = true
	} else {
		l.terminated = false
	}
}

// --- or-return / or-break / or-continue ---

// lower_error_ok_cond builds the "call succeeded" condition for an or_*
// check: a bool error is ok when true; an integer/enum/pointer error when
// zero; a union error when its tag is 0 (nil); a string/slice/any error when
// both header words are zero.
@(private)
lower_error_ok_cond :: proc(l: ^Lowerer, err_type: types.ID, err_val: Value_ID) -> Value_ID {
	tt := l.tt
	base := resolve_distinct_type(tt, err_type)
	kind := types.kind_of(tt, base)
	cls := value_class(tt, base)
	if kind == .Bool {
		zero := const_int(&l.b, err_type, 0)
		return icmp(&l.b, .Ne, types.BOOL, err_val, zero)
	}
	if cls == .Pair_Int {
		lo := pair_lo(&l.b, types.U64, err_val)
		hi := pair_hi(&l.b, types.U64, err_val)
		both := binary(&l.b, .Or, types.U64, lo, hi)
		zero := const_int(&l.b, types.U64, 0)
		return icmp(&l.b, .Eq, types.BOOL, both, zero)
	}
	if cls == .Mem && kind == .Union {
		udata := types.union_data(tt, base)
		if udata.tag_size == 0 {
			// Tagless union: the value is the single pointer-like variant, so
			// it is nil exactly when the pointer word is zero.
			ptr_ty := types.add_pointer(tt, types.U64)
			word := load(&l.b, field_ptr(&l.b, err_val, 0, ptr_ty), types.U64)
			return icmp(&l.b, .Eq, types.BOOL, word, const_int(&l.b, types.U64, 0))
		}
		tag_ty := union_tag_type(udata.tag_size)
		tag_ptr := field_ptr(&l.b, err_val, udata.tag_offset, types.add_pointer(tt, tag_ty))
		tag_v := load(&l.b, tag_ptr, tag_ty)
		zero := const_int(&l.b, tag_ty, 0)
		return icmp(&l.b, .Eq, types.BOOL, tag_v, zero)
	}
	if cls == .Mem {
		// Any other aggregate error (a dynamic array, map, struct, ...) is
		// nil when its header words are zero, the direct emitter's OR test
		// bounded by the object's size.
		word := load(&l.b, field_ptr(&l.b, err_val, 0, types.add_pointer(tt, types.U64)), types.U64)
		if types.size_of(tt, base) >= 16 {
			hi := load(&l.b, field_ptr(&l.b, err_val, 8, types.add_pointer(tt, types.U64)), types.U64)
			word = binary(&l.b, .Or, types.U64, word, hi)
		}
		return icmp(&l.b, .Eq, types.BOOL, word, const_int(&l.b, types.U64, 0))
	}
	if cls == .Int {
		actual_ty := l.fn.values[int(err_val)].type
		zero := const_int(&l.b, actual_ty, 0)
		return icmp(&l.b, .Eq, types.BOOL, err_val, zero)
	}
	lower_failf(l, "or_* error type %s is not supported", types.name_of(tt, err_type))
	return INVALID_VALUE
}

// lower_error_return_value converts the error value to the declared return
// type of one result slot (boxing into a union variant when needed).
@(private)
lower_error_return_value :: proc(l: ^Lowerer, ret_type, err_type: types.ID, err_val: Value_ID, err_index: int) -> Value_ID {
	if ret_type == err_type {
		return err_val
	}
	if types.kind_of(l.tt, resolve_distinct_type(l.tt, ret_type)) == .Union {
		return lower_union_construct(l, ret_type, err_type, err_val)
	}
	lower_failf(l, "or_return error type does not match result type (%s vs %s, slot %d of %d)", types.name_of(l.tt, err_type), types.name_of(l.tt, ret_type), err_index, len(l.pd.returns))
	return INVALID_VALUE
}

// lower_or_error_action emits the error edge of an or_* check: store the
// error into the matching result and return (running defers in LIFO order),
// or break/continue to the labeled/innermost target after its defers.
@(private)
lower_or_error_action :: proc(l: ^Lowerer, or_action: u8, err_type: types.ID, err_val: Value_ID, or_err_index: int, or_label: string) {
	tt := l.tt
	action := or_action == 0 ? 1 : or_action
	if action == 2 || action == 3 {
		if len(l.loops) == 0 {
			lower_fail(l, "or_break/or_continue outside a loop")
			return
		}
		idx := len(l.loops) - 1
		if or_label != "" {
			idx = -1
			for i := len(l.loops) - 1; i >= 0; i -= 1 {
				if action == 3 && l.loops[i].is_break_only {
					continue
				}
				if l.loops[i].label == or_label {
					idx = i
					break
				}
			}
		} else if action == 3 {
			for idx >= 0 && l.loops[idx].is_break_only {
				idx -= 1
			}
		} else {
			// Like `break`: skip labeled if/block targets.
			for idx >= 0 && !l.loops[idx].unlabeled_break {
				idx -= 1
			}
		}
		if idx < 0 {
			lower_fail(l, "or_break/or_continue without a target")
			return
		}
		target := l.loops[idx]
		dest := target.break_bb if action == 2 else target.continue_bb
		if dest == INVALID_BLOCK {
			lower_fail(l, "or_break/or_continue without a target")
			return
		}
		emit_defers_above(l, target.defer_mark)
		if l.failed || l.terminated {
			return
		}
		br(&l.b, dest)
		l.terminated = true
		return
	}
	// Or_Return: write the error into the matching result slot (and named
	// result local, which defers may inspect), then run defers and return.
	if l.multi_out != INVALID_VALUE {
		cursor := 0
		for r, i in l.pd.returns {
			off := multi_return_slot_offset(tt, r.type, &cursor)
			dst := field_ptr(&l.b, l.multi_out, off, types.add_pointer(tt, r.type))
			if i == or_err_index {
				val := lower_error_return_value(l, r.type, err_type, err_val, i)
				if l.failed {
					return
				}
				if value_class(tt, r.type) == .Mem {
					blit(&l.b, dst, val, i64(types.size_of(tt, r.type)))
				} else {
					store(&l.b, dst, val)
				}
				if r.local >= 0 {
					addr := local_slot(l, r.local)
					if l.failed {
						return
					}
					if value_class(tt, r.type) == .Mem {
						blit(&l.b, addr, val, i64(types.size_of(tt, r.type)))
					} else {
						store(&l.b, addr, val)
					}
				}
			} else if r.local >= 0 {
				addr := local_slot(l, r.local)
				if l.failed {
					return
				}
				if value_class(tt, r.type) == .Mem {
					blit(&l.b, dst, addr, i64(types.size_of(tt, r.type)))
				} else {
					v := load(&l.b, addr, r.type)
					store(&l.b, dst, v)
				}
			} else if value_class(tt, r.type) == .Mem {
				mem_zero(&l.b, dst, i64(types.size_of(tt, r.type)))
			} else {
				store(&l.b, dst, zero_value(l, r.type))
			}
			if l.failed {
				return
			}
		}
		emit_defers_above(l, 0)
		if l.failed || l.terminated {
			return
		}
		ret_void(&l.b)
		l.terminated = true
		return
	}
	if len(l.pd.returns) == 0 {
		emit_defers_above(l, 0)
		if l.failed || l.terminated {
			return
		}
		ret_void(&l.b)
		l.terminated = true
		return
	}
	ri := &l.pd.returns[0]
	val := lower_error_return_value(l, ri.type, err_type, err_val, 0)
	if l.failed {
		return
	}
	if ri.local >= 0 {
		addr := local_slot(l, ri.local)
		if l.failed {
			return
		}
		if value_class(tt, ri.type) == .Mem {
			blit(&l.b, addr, val, i64(types.size_of(tt, ri.type)))
		} else {
			store(&l.b, addr, val)
		}
	}
	emit_defers_above(l, 0)
	if l.failed || l.terminated {
		return
	}
	ret(&l.b, val)
	l.terminated = true
}

// lower_or_check branches on the error value and continues in the ok block;
// the error edge lowers the requested action and terminates.
@(private)
lower_or_check :: proc(l: ^Lowerer, err_type: types.ID, err_val: Value_ID, or_err_index: int, or_action: u8, or_label: string) {
	ok_cond := lower_error_ok_cond(l, err_type, err_val)
	if l.failed {
		return
	}
	ok_bb := create_block(&l.b)
	err_bb := create_block(&l.b)
	cond_br(&l.b, ok_cond, ok_bb, err_bb)
	switch_block(&l.b, err_bb)
	l.terminated = false
	lower_or_error_action(l, or_action, err_type, err_val, or_err_index, or_label)
	switch_block(&l.b, ok_bb)
	l.terminated = false
}

// lower_or_expr lowers an Or_Return/Or_Break/Or_Continue expression used for
// its value (or as an expression statement): evaluate the call once, check
// the trailing error result, and return the first result of a multi-return
// call after the check.
@(private)
lower_or_expr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	tt := l.tt
	left := e.left
	if left == nil {
		lower_fail(l, "or_* without an operand")
		return INVALID_VALUE
	}
	action: u8 = 1
	if e.kind == .Or_Break {
		action = 2
	} else if e.kind == .Or_Continue {
		action = 3
	}
	// Result types of a call, direct or through a procedure value.
	call_rets: []types.ID
	call_rets_owned := false
	if left.kind == .Call {
		if left.callee >= 0 && left.callee < len(l.program.procs) {
			callee_rets := l.program.procs[left.callee].returns
			call_rets = make([]types.ID, len(callee_rets))
			for r, i in callee_rets {
				call_rets[i] = r.type
			}
			call_rets_owned = true
		} else {
			pd := types.proc_data(tt, left.left.type)
			if pd.is_variadic && pd.variadic_index < 0 {
				// The flat C variadic tail is lowered by lower_call, not by
				// the multi-return path the or-check needs.
				lower_fail(l, "or_* on an indirect foreign variadic call")
				return INVALID_VALUE
			}
			call_rets = pd.returns[:]
		}
	}
	if call_rets != nil {
		defer if call_rets_owned {
			delete(call_rets)
		}
		nret := len(call_rets)
		if nret == 0 {
			lower_fail(l, "or_* on a call with no results")
			return INVALID_VALUE
		}
		if nret > 1 {
			if !allows_or_multi_return(l, call_rets) {
				lower_fail(l, "or_* on an unsupported multi-return call")
				return INVALID_VALUE
			}
			buf := lower_multi_call(l, left)
			if l.failed {
				return INVALID_VALUE
			}
			cursor := 0
			first_off := 0
			last_off := 0
			err_type := call_rets[nret - 1]
			for rt, i in call_rets {
				off := multi_return_slot_offset(tt, rt, &cursor)
				if i == 0 {
					first_off = off
				}
				if i == nret - 1 {
					last_off = off
					err_type = rt
				}
			}
			err_val := slot_value(l, buf, last_off, err_type)
			result_val := INVALID_VALUE
			if e.type != types.INVALID && types.kind_of(tt, e.type) != .Void {
				result_val = slot_value(l, buf, first_off, call_rets[0])
			}
			lower_or_check(l, err_type, err_val, e.or_index, action, e.label)
			return result_val
		}
		// Single-result call: the result itself is the error value (or a bool).
		// Used for its value, the expression yields that result.
		err_val := lower_expr(l, left)
		if l.failed {
			return INVALID_VALUE
		}
		lower_or_check(l, call_rets[0], err_val, e.or_index, action, e.label)
		if e.type == types.INVALID || types.kind_of(tt, e.type) == .Void {
			return INVALID_VALUE
		}
		return err_val
	}
	if left.kind == .Atomic && left.or_index == 6 {
		// The compare-exchange's second result is the ok flag; the or-check
		// consumes it and the old memory value is the expression's value.
		old, ok := lower_atomic_pair(l, left)
		if l.failed {
			return INVALID_VALUE
		}
		lower_or_check(l, types.BOOL, ok, e.or_index, action, e.label)
		if l.failed {
			return INVALID_VALUE
		}
		return old
	}
	if left.kind == .Overflow_Op {
		// The overflow flag is the or-check's error result; the wrapped value
		// is the expression's value. A bool "error" is ok when true, exactly
		// like the direct emitter's inverted bool check.
		pair, ok := lower_overflow_pair(l, left)
		if !ok {
			return INVALID_VALUE
		}
		lower_or_check(l, types.BOOL, pair.flag, e.or_index, action, e.label)
		if l.failed {
			return INVALID_VALUE
		}
		return pair.value
	}
	if is_alloc_multi_expr(left) {
		// make/append/new carry their own allocator error as the second
		// result; the or-check consumes it and the first result is the value.
		pair := lower_alloc_pair(l, left, true)
		if l.failed {
			return INVALID_VALUE
		}
		lower_or_check(l, pair.err_type, pair.err, e.or_index, action, e.label)
		if l.failed {
			return INVALID_VALUE
		}
		return pair.value
	}
	if left.kind == .Type_Assert {
		// The tag-match flag is the or-check's error result; the payload is
		// the expression's value (evaluated once, like lower_or_else).
		r, asserted := lower_type_assert(l, left)
		if !asserted {
			return INVALID_VALUE
		}
		lower_or_check(l, types.BOOL, r.ok, e.or_index, action, e.label)
		if l.failed {
			return INVALID_VALUE
		}
		if e.type == types.INVALID || types.kind_of(tt, e.type) == .Void {
			return INVALID_VALUE
		}
		if value_class(tt, e.type) == .Mem {
			return payload_ptr(l, r.payload, e.type)
		}
		return load(&l.b, payload_ptr(l, r.payload, e.type), e.type)
	}
	if left.kind == .Address_Of && left.or_index == 1 {
		ptr_v, ok_v, pair_ok := lower_addr_ok_pair(l, left)
		if !pair_ok {
			return INVALID_VALUE
		}
		lower_or_check(l, types.BOOL, ok_v, e.or_index, action, e.label)
		if l.failed {
			return INVALID_VALUE
		}
		return ptr_v
	}
	if left.kind == .Index && left.left != nil && is_map_type(l, left.left.type) {
		// `m[k] or_*`: the found flag is the error result and the entry is
		// the value (evaluated once, like lower_or_else's map case). The
		// generic tail below would check the value itself as an aggregate
		// error and hand back no value at all.
		r, found := lower_map_lookup(l, left.left, left.right)
		if !found {
			return INVALID_VALUE
		}
		lower_or_check(l, types.BOOL, r.found, e.or_index, action, e.label)
		if l.failed {
			return INVALID_VALUE
		}
		if e.type == types.INVALID || types.kind_of(tt, e.type) == .Void {
			return INVALID_VALUE
		}
		if value_class(l.tt, e.type) == .Mem {
			return payload_ptr(l, r.value, e.type)
		}
		return load(&l.b, payload_ptr(l, r.value, e.type), e.type)
	}
	// Non-call expression (e.g. a bool or error-typed expression used with
	// or_return): evaluate it directly as the error value. Used for its
	// value, the expression yields that evaluated operand.
	err_val := lower_expr(l, left)
	if l.failed {
		return INVALID_VALUE
	}
	lower_or_check(l, left.type, err_val, e.or_index, action, e.label)
	if e.type == types.INVALID || types.kind_of(tt, e.type) == .Void {
		return INVALID_VALUE
	}
	return err_val
}

// lower_or_else lowers `x or_else fallback`: evaluate `x` once, take its first
// result when the trailing ok/error result says success, else the fallback.
// `x` is a type assertion, a multi-result call, the allocation family
// (make/append/new, whose second result is the allocator error), a map index
// (value + found flag) or an atomic compare-exchange (old value + ok flag).
@(private)
lower_or_else :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	left := e.left
	if left == nil {
		lower_fail(l, "or_else without an operand")
		return INVALID_VALUE
	}
	value_type := e.type
	val_bb := create_block(&l.b)
	else_bb := create_block(&l.b)
	join_bb := create_block(&l.b)
	hot: Value_ID
	if left.kind == .Type_Assert {
		r, asserted := lower_type_assert(l, left)
		if !asserted {
			return INVALID_VALUE
		}
		cond_br(&l.b, r.ok, val_bb, else_bb)
		open_block(l, val_bb)
		if value_class(l.tt, value_type) == .Mem {
			// The payload address is ^union (its pointee is the union, not
			// the value type): retype it to ^value like the map arm below,
			// so the join phi's arms agree (M8.160, the `Maybe.? or_else`
			// shape in core:odin/parser parse_file).
			hot = payload_ptr(l, r.payload, value_type)
		} else {
			hot = load(&l.b, payload_ptr(l, r.payload, value_type), value_type)
		}
	} else if is_alloc_multi_expr(left) {
		pair := lower_alloc_pair(l, left, true)
		if l.failed {
			return INVALID_VALUE
		}
		ok := lower_error_ok_cond(l, pair.err_type, pair.err)
		if l.failed {
			return INVALID_VALUE
		}
		cond_br(&l.b, ok, val_bb, else_bb)
		open_block(l, val_bb)
		hot = pair.value
	} else if left.kind == .Index && left.left != nil && is_map_type(l, left.left.type) {
		r, found := lower_map_lookup(l, left.left, left.right)
		if !found {
			return INVALID_VALUE
		}
		cond_br(&l.b, r.found, val_bb, else_bb)
		open_block(l, val_bb)
		if value_class(l.tt, value_type) == .Mem {
			hot = payload_ptr(l, r.value, value_type)
		} else {
			hot = load(&l.b, payload_ptr(l, r.value, value_type), value_type)
		}
	} else if left.kind == .Atomic && left.or_index == 6 {
		old, ok := lower_atomic_pair(l, left)
		if l.failed {
			return INVALID_VALUE
		}
		cond_br(&l.b, ok, val_bb, else_bb)
		open_block(l, val_bb)
		hot = old
	} else if is_multi_call_expr(l, left) {
		buf := lower_multi_call(l, left)
		if l.failed {
			return INVALID_VALUE
		}
		returns, owned := multi_call_result_types(l, left)
		defer if owned {
			delete(returns)
		}
		if len(returns) < 2 {
			lower_fail(l, "or_else of a call with fewer than two results")
			return INVALID_VALUE
		}
		cursor := 0
		val_off := 0
		err_off := 0
		err_type := returns[len(returns) - 1]
		for rt, i in returns {
			off := multi_return_slot_offset(l.tt, rt, &cursor)
			if i == 0 {
				val_off = off
			}
			if i == len(returns) - 1 {
				err_off = off
				err_type = rt
			}
		}
		err_val := slot_value(l, buf, err_off, err_type)
		ok := lower_error_ok_cond(l, err_type, err_val)
		if l.failed {
			return INVALID_VALUE
		}
		cond_br(&l.b, ok, val_bb, else_bb)
		open_block(l, val_bb)
		hot = slot_value(l, buf, val_off, value_type)
	} else if left.kind == .Overflow_Op {
		pair, ok := lower_overflow_pair(l, left)
		if !ok {
			return INVALID_VALUE
		}
		ok_cond := lower_error_ok_cond(l, types.BOOL, pair.flag)
		if l.failed {
			return INVALID_VALUE
		}
		cond_br(&l.b, ok_cond, val_bb, else_bb)
		open_block(l, val_bb)
		hot = pair.value
	} else if left.kind == .Address_Of && left.or_index == 1 {
		// `(&m[k]) or_else fallback` / `(&v.(T)) or_else fallback`: the
		// ok flag selects between the pointer and the fallback.
		ptr_v, ok_v, pair_ok := lower_addr_ok_pair(l, left)
		if !pair_ok {
			return INVALID_VALUE
		}
		cond_br(&l.b, ok_v, val_bb, else_bb)
		open_block(l, val_bb)
		hot = ptr_v
	} else {
		lower_failf(l, "or_else of an unsupported expression: %v", left.kind)
		return INVALID_VALUE
	}
	if l.failed {
		return INVALID_VALUE
	}
	hot_end := l.b.current
	br(&l.b, join_bb)
	open_block(l, else_bb)
	cold := lower_expr(l, e.right)
	if l.failed {
		return INVALID_VALUE
	}
	else_terminated := l.terminated
	if !else_terminated {
		cold_end := l.b.current
		br(&l.b, join_bb)
		open_block(l, join_bb)
		return phi(&l.b, value_type, []Value_ID{hot, cold}, []Block_ID{hot_end, cold_end})
	}
	// The fallback never completes (a panic): the join is reached only from
	// the value arm.
	open_block(l, join_bb)
	return hot
}

// allows_or_multi_return mirrors lower_procedure's multi-return result check
// for the or_* form: the trailing result is the error, consumed by the check
// itself, so it may be any type lower_error_ok_cond understands (a union
// included - it is read through a pointer to the result buffer). Every other
// result becomes a value, so it keeps the strict check - widened to the
// memory-object class, which slot_value hands out as the address of its
// buffer slot (a wide bit set or any other aggregate result).
@(private)
allows_or_multi_return :: proc(l: ^Lowerer, rets: []types.ID) -> bool {
	if len(rets) == 0 {
		return false
	}
	last := len(rets) - 1
	for rt, i in rets {
		if i == last {
			continue
		}
		#partial switch value_class(l.tt, rt) {
		case .Int, .Float, .Pair_Int, .Pair_Float, .Mem:
		case:
			return false
		}
	}
	return true
}

// --- Allocation ---------------------------------------------------------

// Allocator_Info is the context allocator's ABI, derived from the checked
// program's Context/Allocator types (the SSA counterpart of the direct
// emitter's get_allocator_backend_info).
@(private)
Allocator_Info :: struct {
	available:       bool,
	alloc_type:      types.ID,
	alloc_field_off: int,
	proc_off:        int,
	data_off:        int,
	proc_type:       types.ID,
	contextless:     bool,
	loc_type:        types.ID,
	param_types:     []types.ID,
	ret_data_type:   types.ID,
	ret_data_off:    int,
	ret_err_type:    types.ID,
	ret_err_off:     int,
}

@(private)
allocator_info :: proc(l: ^Lowerer) -> Allocator_Info {
	info := Allocator_Info{
		alloc_type = types.INVALID, proc_type = types.INVALID,
		loc_type = types.INVALID, ret_err_type = types.INVALID,
	}
	if l.pd.context_local < 0 {
		return info
	}
	ctx_id := types.find_runtime_context(l.tt)
	if ctx_id == types.INVALID {
		return info
	}
	ctx_ltk := types.kind_of(l.tt, l.pd.locals[l.pd.context_local].type)
	if ctx_ltk != .Struct && ctx_ltk != .Context {
		return info
	}
	alloc_type: types.ID = types.INVALID
	alloc_field_off := 0
	for f in types.struct_data(l.tt, ctx_id).fields {
		if f.name == "allocator" {
			alloc_field_off = f.offset
			alloc_type = f.type
			break
		}
	}
	if alloc_type == types.INVALID {
		alloc_type = types.find_by_suffix(l.tt, "$Allocator")
	}
	info = allocator_info_from_type(l, alloc_type)
	info.alloc_field_off = alloc_field_off
	return info
}

// allocator_info_from_type derives the Allocator ABI from the allocator's
// struct type. The ABI lives in the type, not the context, so a contextless
// procedure with an explicit allocator argument can resolve it too.
@(private)
allocator_info_from_type :: proc(l: ^Lowerer, alloc_type_in: types.ID) -> Allocator_Info {
	info := Allocator_Info{
		alloc_type = types.INVALID, proc_type = types.INVALID,
		loc_type = types.INVALID, ret_err_type = types.INVALID,
	}
	alloc_type := alloc_type_in
	if alloc_type == types.INVALID || types.kind_of(l.tt, alloc_type) != .Struct {
		return info
	}
	info.alloc_type = alloc_type
	for f in types.struct_data(l.tt, alloc_type).fields {
		if f.name == "procedure" {
			info.proc_off = f.offset
			info.proc_type = f.type
		} else if f.name == "data" {
			info.data_off = f.offset
		}
	}
	if info.proc_type == types.INVALID || types.kind_of(l.tt, info.proc_type) != .Procedure {
		return info
	}
	pd := types.proc_data(l.tt, info.proc_type)
	if len(pd.params) < 6 || len(pd.returns) < 2 {
		return info
	}
	info.available = true
	info.contextless = pd.is_contextless
	info.param_types = pd.params[:]
	if len(pd.params) >= 7 {
		info.loc_type = pd.params[6]
	}
	cursor := 0
	info.ret_data_type = pd.returns[0]
	info.ret_data_off = multi_return_slot_offset(l.tt, pd.returns[0], &cursor)
	info.ret_err_type = pd.returns[1]
	info.ret_err_off = multi_return_slot_offset(l.tt, pd.returns[1], &cursor)
	return info
}

// allocator_type_of finds the Allocator struct inside `t`: the struct itself
// when it carries the procedure/data fields, else the first field containing
// one (a wrapper with `using allocator: Allocator`).
@(private)
allocator_type_of :: proc(tt: ^types.Table, t_in: types.ID, depth := 0) -> types.ID {
	t := t_in
	if t == types.INVALID || depth > 4 {
		return types.INVALID
	}
	for types.is_distinct(tt, t) {
		t = types.elem_of(tt, t)
	}
	if types.kind_of(tt, t) != .Struct {
		return types.INVALID
	}
	has_proc, has_data := false, false
	for f in types.struct_data(tt, t).fields {
		if f.name == "procedure" && types.kind_of(tt, f.type) == .Procedure {
			has_proc = true
		} else if f.name == "data" {
			has_data = true
		}
	}
	if has_proc && has_data {
		return t
	}
	for f in types.struct_data(tt, t).fields {
		if r := allocator_type_of(tt, f.type, depth + 1); r != types.INVALID {
			return r
		}
	}
	return types.INVALID
}

// allocator_error_type is the checked-tree error type of make/append/new
// (the runtime's Allocator_Error, or a raw pointer fallback).
@(private)
allocator_error_type :: proc(tt: ^types.Table) -> types.ID {
	if ae := types.find_by_suffix(tt, "$Allocator_Error"); ae != types.INVALID {
		return ae
	}
	return types.RAWPTR
}

// Alloc_Pair is the (value, error) result of an allocation-family expression
// (make/append/new) when both results are requested.
@(private)
Alloc_Pair :: struct {
	value:      Value_ID,
	value_type: types.ID,
	err:        Value_ID, // INVALID_VALUE when the error was not requested
	err_type:   types.ID, // INVALID when the error was not requested
}

// is_alloc_multi_expr mirrors the direct emitter's allocation-family entries
// in stmt_multi_call: these expressions supply two results from one node.
@(private)
is_alloc_multi_expr :: proc(e: ^checked.Expr) -> bool {
	if e == nil {
		return false
	}
	return e.kind == .Append || (e.kind == .Make && e.or_index == 1) || e.kind == .New_Alloc
}

// lower_alloc_pair lowers an allocation-family expression once, yielding both
// its value and (when want_err) its allocator error.
@(private)
lower_alloc_pair :: proc(l: ^Lowerer, e: ^checked.Expr, want_err: bool) -> Alloc_Pair {
	p := Alloc_Pair{value = INVALID_VALUE, err = INVALID_VALUE, value_type = e.type}
	if want_err {
		p.err_type = allocator_error_type(l.tt)
	}
	#partial switch e.kind {
	case .Append:
		p.value_type = types.INT
		p.value, p.err = lower_append_impl(l, e, want_err)
	case .Make:
		p.value, p.err = lower_make_impl(l, e, want_err)
	case .New_Alloc:
		p.value, p.err = lower_new_impl(l, e, want_err)
	case:
		lower_failf(l, "unsupported allocation expression: %v", e.kind)
	}
	if !want_err {
		p.err_type = types.INVALID
	}
	return p
}

// multi_slot_types_compatible reports whether a multi-return slot value of
// type `from` can be stored into a slot or local of type `to` by
// representation alone: equal sizes, and either both memory objects (the
// store is a sized blit) or the same value class (the store is a bitcast
// retype). Sema has already approved the assignment; a lowered producer may
// simply carry a compatible type (rawptr for a static type_info_of, a
// distinct type through its base) (M8.156).
@(private)
multi_slot_types_compatible :: proc(tt: ^types.Table, from, to: types.ID) -> bool {
	if types.size_of(tt, from) != types.size_of(tt, to) {
		return false
	}
	fc := value_class(tt, from)
	return fc == value_class(tt, to) || (fc == .Mem && value_class(tt, to) == .Mem)
}

// lower_store_multi_slot stores one logical result into `dst`, boxing a scalar
// source into a union target (the direct emitter's emit_box_union_value).
@(private)
lower_store_multi_slot :: proc(l: ^Lowerer, src: Value_ID, src_type, dst_type: types.ID, dst: Value_ID) {
	if src_type == dst_type {
		if value_class(l.tt, dst_type) == .Mem {
			if sz := types.size_of(l.tt, dst_type); sz > 0 {
				blit(&l.b, dst, src, i64(sz))
			}
		} else {
			store(&l.b, dst, src)
		}
		return
	}
	if types.kind_of(l.tt, dst_type) == .Union {
		boxed := lower_union_construct(l, dst_type, src_type, src)
		if l.failed {
			return
		}
		if sz := types.size_of(l.tt, dst_type); sz > 0 {
			blit(&l.b, dst, boxed, i64(sz))
		}
		return
	}
	if multi_slot_types_compatible(l.tt, src_type, dst_type) && value_class(l.tt, dst_type) != .Mem {
		// Representation-compatible retype (rawptr/distinct producers), as
		// in the generic multi-return paths (M8.156).
		store(&l.b, dst, as_type(l, src, dst_type))
		return
	}
	lower_failf(l, "multi-return slot of unsupported type (%s -> %s)", types.name_of(l.tt, src_type), types.name_of(l.tt, dst_type))
}

// allocator_call invokes the context allocator and returns the result buffer
// holding ([]byte, Allocator_Error) at the multi-return slots. `mode` is the
// Allocator_Mode value (0 alloc, 1 free, 2 resize).
@(private)
allocator_call :: proc(l: ^Lowerer, info: Allocator_Info, mode: u64, size, align, old_ptr, old_size: Value_ID) -> Value_ID {
	ctx := context_value(l)
	if ctx == INVALID_VALUE {
		lower_fail(l, "allocator call needs a context this procedure has none for")
		return INVALID_VALUE
	}
	alloc_ptr := field_ptr(&l.b, ctx, info.alloc_field_off, types.add_pointer(l.tt, info.alloc_type))
	proc_slot := field_ptr(&l.b, alloc_ptr, info.proc_off, types.add_pointer(l.tt, info.proc_type))
	callee_v := load(&l.b, proc_slot, info.proc_type)
	data_slot := field_ptr(&l.b, alloc_ptr, info.data_off, types.add_pointer(l.tt, types.RAWPTR))
	data_v := load(&l.b, data_slot, types.RAWPTR)
	return allocator_call_from(l, info, callee_v, data_v, mode, size, align, old_ptr, old_size)
}

// allocator_words resolves an explicit allocator argument to its
// {procedure, data} words, following `using` fields to the Allocator.
@(private)
allocator_words :: proc(l: ^Lowerer, e: ^checked.Expr, info: Allocator_Info) -> (proc_v, data_v: Value_ID, ok: bool) {
	if e == nil || e.kind == .Nil_Literal {
		return INVALID_VALUE, INVALID_VALUE, false
	}
	av := lower_expr(l, e)
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE, false
	}
	if value_class(l.tt, e.type) != .Mem {
		lower_fail(l, "allocator argument is not an aggregate value")
		return INVALID_VALUE, INVALID_VALUE, false
	}
	base := av
	if off, found := types.find_using_allocator_offset(l.tt, e.type, info.alloc_type); found && off != 0 {
		base = field_ptr(&l.b, av, off, types.add_pointer(l.tt, info.alloc_type))
	}
	proc_v = load(&l.b, field_ptr(&l.b, base, info.proc_off, types.add_pointer(l.tt, info.proc_type)), info.proc_type)
	data_v = load(&l.b, field_ptr(&l.b, base, info.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	return proc_v, data_v, true
}

// allocator_call_from is allocator_call with an explicit allocator (the one a
// dynamic-array header carries, or the context's).
@(private)
allocator_call_from :: proc(l: ^Lowerer, info: Allocator_Info, callee_v, data_v: Value_ID, mode: u64, size, align, old_ptr, old_size: Value_ID) -> Value_ID {
	callee := callee_v
	data := data_v
	argc := 6
	if info.loc_type != types.INVALID {
		argc = 7
	}
	n := argc
	if !info.contextless {
		n += 1
	}
	args := make([]Value_ID, n)
	defer delete(args)
	args[0] = data
	args[1] = const_int(&l.b, info.param_types[1], mode)
	args[2] = size
	args[3] = align
	args[4] = old_ptr
	args[5] = old_size

	if argc == 7 {
		// Caller location: the checked program keeps no source table for an
		// arbitrary expression position, so it is zeroed; the allocator uses
		// it for diagnostics only.
		loc_sz := (types.size_of(l.tt, info.loc_type) + 7) &~ 7
		loc := alloca_raw(&l.b, loc_sz, max(types.align_of(l.tt, info.loc_type), 8))
		mem_zero(&l.b, loc, i64(loc_sz))
		args[6] = loc
	}
	if !info.contextless {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			// A contextless caller passes a null context (the direct emitter
			// zeroes the context register); the allocator proc may ignore it.
			ctx = const_int(&l.b, types.RAWPTR, 0)
		}
		args[argc] = ctx
	}
	ret_types := []types.ID{info.ret_data_type, info.ret_err_type}
	buf := alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
	call_multi(&l.b, callee, args, buf)
	return buf
}

// lower_new lowers `new(T[, allocator])`: allocate one object, zero it, and
// return its address.
@(private)
lower_new :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	v, _ := lower_new_impl(l, e, false)
	return v
}

// lower_new_impl lowers a `new`; when want_err it also yields the allocator
// error. The zeroing of the object happens only on success.
@(private)
lower_new_impl :: proc(l: ^Lowerer, e: ^checked.Expr, want_err: bool) -> (value: Value_ID, err: Value_ID) {
	err = INVALID_VALUE
	info := allocator_info(l)
	if !info.available {
		lower_fail(l, "new without an available context allocator")
		return INVALID_VALUE, INVALID_VALUE
	}
	elem_type := types.elem_of(l.tt, e.type)
	real_size := types.size_of(l.tt, elem_type)
	size := real_size
	if size < 1 {
		size = 1
	}
	size_v := const_int(&l.b, types.INT, u64(size))
	align_v := const_int(&l.b, types.INT, u64(max(types.align_of(l.tt, elem_type), 1)))
	alloc_proc: Value_ID
	alloc_data: Value_ID
	if len(e.args) > 0 && e.args[0] != nil {
		alloc_proc, alloc_data, _ = allocator_words(l, e.args[0], info)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	} else {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_fail(l, "new needs a context this procedure has none for")
			return INVALID_VALUE, INVALID_VALUE
		}
		alloc_ptr := field_ptr(&l.b, ctx, info.alloc_field_off, types.add_pointer(l.tt, info.alloc_type))
		alloc_proc = load(&l.b, field_ptr(&l.b, alloc_ptr, info.proc_off, types.add_pointer(l.tt, info.proc_type)), info.proc_type)
		alloc_data = load(&l.b, field_ptr(&l.b, alloc_ptr, info.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	}
	// mem_alloc_bytes answers a zero-byte (zero-sized type) or
	// nil-procedure request with (nil, nil) without calling the
	// allocator; `new` then returns a nil pointer.
	buf: Value_ID
	ret_types := []types.ID{info.ret_data_type, info.ret_err_type}
	if real_size == 0 {
		buf = alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
		mem_zero(&l.b, buf, i64(multi_return_buffer_size(l.tt, ret_types)))
	} else {
		is_nil := icmp(&l.b, .Eq, types.BOOL, alloc_proc, const_int(&l.b, info.proc_type, 0))
		zero_bb := create_block(&l.b)
		call_bb := create_block(&l.b)
		after_bb := create_block(&l.b)
		cond_br(&l.b, is_nil, zero_bb, call_bb)
		switch_block(&l.b, zero_bb)
		l.terminated = false
		zero_buf := alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
		mem_zero(&l.b, zero_buf, i64(multi_return_buffer_size(l.tt, ret_types)))
		zero_end := l.b.current
		br(&l.b, after_bb)
		switch_block(&l.b, call_bb)
		l.terminated = false
		call_buf := allocator_call_from(l, info, alloc_proc, alloc_data, 0, size_v, align_v, const_int(&l.b, types.RAWPTR, 0), const_int(&l.b, types.INT, 0))
		call_end := l.b.current
		br(&l.b, after_bb)
		switch_block(&l.b, after_bb)
		l.terminated = false
		buf = phi(&l.b, types.add_pointer(l.tt, types.U8), []Value_ID{zero_buf, call_buf}, []Block_ID{zero_end, call_end})
	}
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	data := load(&l.b, field_ptr(&l.b, buf, info.ret_data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	if want_err {
		err = coerce_operand(l, slot_value(l, buf, info.ret_err_off, info.ret_err_type), allocator_error_type(l.tt))
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	}
	// Zero the object on success (a failed allocation returns nil).
	zero_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	cond := icmp(&l.b, .Ne, types.BOOL, data, const_int(&l.b, types.RAWPTR, 0))
	cond_br(&l.b, cond, zero_bb, done_bb)
	switch_block(&l.b, zero_bb)
	l.terminated = false
	mem_zero(&l.b, data, i64(size))
	br(&l.b, done_bb)
	switch_block(&l.b, done_bb)
	l.terminated = false
	return coerce_operand(l, data, e.type), err
}

// lower_free lowers `free(x[, allocator])` and `delete(x[, allocator])` for
// pointer-like arguments, slices, strings, dynamic arrays and maps: the
// allocator is invoked in free mode when the payload pointer is not nil, and a
// container header's own allocator takes precedence over the explicit or
// context one (the direct emitter's rule). The result is the allocator's error
// value (the checked expression's type), zero when nothing was freed.
@(private)
lower_free :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	info := allocator_info(l)
	if !info.available {
		lower_fail(l, "free without an available context allocator")
		return INVALID_VALUE
	}
	arg_kind := types.kind_of(l.tt, e.left.type)
	base := resolve_distinct_type(l.tt, e.left.type)
	is_map := types.kind_of(l.tt, base) == .Map
	if arg_kind != .Pointer && arg_kind != .Multi_Pointer && arg_kind != .Rawptr && arg_kind != .CString &&
	   arg_kind != .Slice && arg_kind != .Dynamic && arg_kind != .String && arg_kind != .Soa && !is_map {
		if e.left.kind == .Call && e.left.callee >= 0 && e.left.callee < len(l.program.procs) {
			lower_failf(l, "free of unsupported type: %s (call %s, type %s)", arg_kind, l.program.procs[e.left.callee].name, types.name_of(l.tt, e.left.type))
		} else {
			lower_failf(l, "free of unsupported type: %s (expr %v, type %s)", arg_kind, e.left.kind, types.name_of(l.tt, e.left.type))
		}
		return INVALID_VALUE
	}
	hdr := INVALID_VALUE
	hdr_alloc_off := 0
	zero_hdr_after := 0
	ptr_raw: Value_ID
	old_size: Value_ID
	if is_map {
		// The handle points at Raw_Map {data, len, allocator}; the payload
		// starts at the 64-byte aligned data word and its allocator lives in
		// the header.
		handle := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		data_word := load(&l.b, field_ptr(&l.b, handle, 0, types.add_pointer(l.tt, types.U64)), types.U64)
		ptr_raw = binary(&l.b, .And, types.U64, data_word, const_int(&l.b, types.U64, ~u64(63)))
		old_size = const_int(&l.b, types.INT, 0)
		hdr = handle
		hdr_alloc_off = 16
	} else if arg_kind == .Soa {
		// #soa header: the block pointer is the first column's storage and
		// the size comes from the column layout for the capacity. The header
		// is zeroed after the free (the direct emitter's rule).
		hdr = lower_addr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		soa_id_f := resolve_distinct_type(l.tt, e.left.type)
		parts := soa_free_parts(l, hdr, soa_id_f)
		ptr_raw = parts.ptr
		old_size = parts.old_size
		hdr_alloc_off = parts.hdr_alloc_off
		zero_hdr_after = parts.hdr_size
	} else if arg_kind == .Slice || arg_kind == .Dynamic || arg_kind == .String {
		// Header {data, len[, cap]}: free the payload with its size.
		hdr = lower_addr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		// A map index address is null when the key is missing; the direct
		// emitter loads a zeroed header there (emit_map_index_value), so the
		// payload is nothing to free. Never load through the null address.
		if e.left.kind == .Index && e.left.left != nil && is_map_type(l, e.left.left.type) {
			hdr = lower_nonnull_addr(l, hdr, e.left.type)
		}
		data := load(&l.b, field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
		ptr_raw = data
		elem_size := types.size_of(l.tt, types.elem_of(l.tt, e.left.type))
		if elem_size < 1 {
			elem_size = 1
		}
		if arg_kind == .Dynamic && types.info_of(l.tt, base).is_fixed_cap {
			// Inline data: nothing was heap-allocated.
			ptr_raw = const_int(&l.b, types.RAWPTR, 0)
			old_size = const_int(&l.b, types.INT, 0)
		} else if arg_kind == .Dynamic {
			cap := load(&l.b, field_ptr(&l.b, hdr, 16, types.add_pointer(l.tt, types.INT)), types.INT)
			old_size = binary(&l.b, .Mul, types.INT, cap, const_int(&l.b, types.INT, u64(elem_size)))
			hdr_alloc_off = 24
		} else if arg_kind == .String {
			ln := load(&l.b, field_ptr(&l.b, hdr, 8, types.add_pointer(l.tt, types.INT)), types.INT)
			old_size = ln
		} else {
			ln := load(&l.b, field_ptr(&l.b, hdr, 8, types.add_pointer(l.tt, types.INT)), types.INT)
			old_size = binary(&l.b, .Mul, types.INT, ln, const_int(&l.b, types.INT, u64(elem_size)))
		}
	} else {
		ptr := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		ptr_raw = coerce_operand(l, ptr, types.RAWPTR)
		old_size = const_int(&l.b, types.INT, 0)
	}
	// The result is the allocator's error (the checked expression's type),
	// zero when the pointer is nil: a phi joins the skipped and invoked paths.
	want_err := types.kind_of(l.tt, e.type) != .Rawptr && e.type != types.INVALID && types.kind_of(l.tt, e.type) != .Void
	zero_err := INVALID_VALUE
	if want_err {
		zero_err = zero_value(l, e.type)
	}
	entry_end := l.b.current
	call_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	cond := icmp(&l.b, .Ne, types.BOOL, ptr_raw, const_int(&l.b, fn_operand_type(l, ptr_raw), 0))
	cond_br(&l.b, cond, call_bb, done_bb)
	switch_block(&l.b, call_bb)
	l.terminated = false
	// The allocator: the header's when it carries one, else the explicit
	// argument's, else the context's.
	ctx_proc: Value_ID
	ctx_data: Value_ID
	if len(e.args) > 0 && e.args[0] != nil {
		ctx_proc, ctx_data, _ = allocator_words(l, e.args[0], info)
		if l.failed {
			return INVALID_VALUE
		}
	} else {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_fail(l, "free needs a context this procedure has none for")
			return INVALID_VALUE
		}
		ctx_alloc := field_ptr(&l.b, ctx, info.alloc_field_off, types.add_pointer(l.tt, info.alloc_type))
		ctx_proc = load(&l.b, field_ptr(&l.b, ctx_alloc, info.proc_off, types.add_pointer(l.tt, info.proc_type)), info.proc_type)
		ctx_data = load(&l.b, field_ptr(&l.b, ctx_alloc, info.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	}
	use_proc := ctx_proc
	use_data := ctx_data
	if hdr_alloc_off != 0 {
		hdr_proc := load(&l.b, field_ptr(&l.b, hdr, hdr_alloc_off + info.proc_off, types.add_pointer(l.tt, info.proc_type)), info.proc_type)
		hdr_data := load(&l.b, field_ptr(&l.b, hdr, hdr_alloc_off + info.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
		has_proc := icmp(&l.b, .Ne, types.BOOL, hdr_proc, const_int(&l.b, info.proc_type, 0))
		use_proc = select_value(&l.b, info.proc_type, has_proc, hdr_proc, ctx_proc)
		use_data = select_value(&l.b, types.RAWPTR, has_proc, hdr_data, ctx_data)
	}
	buf := allocator_call_from(l, info, use_proc, use_data, 1, const_int(&l.b, types.INT, 0), const_int(&l.b, types.INT, 0), ptr_raw, old_size)
	if l.failed {
		return INVALID_VALUE
	}
	err_v := INVALID_VALUE
	if want_err {
		err_v = coerce_operand(l, slot_value(l, buf, info.ret_err_off, info.ret_err_type), e.type)
		if l.failed {
			return INVALID_VALUE
		}
	}
	call_end := l.b.current
	br(&l.b, done_bb)
	switch_block(&l.b, done_bb)
	l.terminated = false
	// The header is left as is: the official runtime's delete_* procedures
	// take the header by value and never clear the caller's copy, so a len
	// read after `delete` still sees the old value. #soa is the exception:
	// its header is zeroed after the free (the direct emitter's rule).
	if zero_hdr_after > 0 {
		mem_zero(&l.b, hdr, i64(zero_hdr_after))
	}
	if want_err {
		return phi(&l.b, e.type, []Value_ID{zero_err, err_v}, []Block_ID{entry_end, call_end})
	}
	return INVALID_VALUE
}

// lower_make lowers `make(T, len[, cap][, allocator])` for slices and dynamic
// arrays: allocate the payload, then fill the {data, len[, cap]} header. An
// overflowing size reports Out_Of_Memory and leaves the zeroed header; a
// failed allocation keeps it zeroed too (the error is returned when the
// caller asks for both results).
@(private)
lower_make :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	v, _ := lower_make_impl(l, e, false)
	return v
}

// lower_make_impl lowers a make; when want_err it also yields the allocator
// error (Out_Of_Memory for an overflowing size, the allocator's error when the
// allocation failed, zero otherwise). On failure the header stays zeroed.
@(private)
lower_make_impl :: proc(l: ^Lowerer, e: ^checked.Expr, want_err: bool) -> (value: Value_ID, err: Value_ID) {
	err = INVALID_VALUE
	err_t := allocator_error_type(l.tt)
	info := allocator_info(l)
	make_base := e.type
	for types.is_distinct(l.tt, make_base) {
		make_base = types.elem_of(l.tt, make_base)
	}
	k := types.kind_of(l.tt, make_base)
	if k == .Soa {
		return lower_soa_make_impl(l, e, want_err)
	}
	if k == .Map {
		cap_expr := e.left
		if cap_expr == nil {
			cap_expr = e.right
		}
		merr: Value_ID
		value, merr = lower_make_map(l, cap_expr, len(e.args) > 0 ? e.args[0] : nil, info, make_base)
		if want_err {
			if merr != INVALID_VALUE {
				return value, merr
			}
			return value, zero_value(l, err_t)
		}
		return value, INVALID_VALUE
	}
	if !info.available {
		lower_fail(l, "make without an available context allocator")
		return INVALID_VALUE, INVALID_VALUE
	}
	if k != .Slice && k != .Dynamic {
		lower_failf(l, "make of unsupported type: %s", k)
		return INVALID_VALUE, INVALID_VALUE
	}
	if k == .Dynamic && types.info_of(l.tt, e.type).is_fixed_cap {
		lower_fail(l, "make of a fixed-capacity dynamic array")
		return INVALID_VALUE, INVALID_VALUE
	}
	elem_type := types.elem_of(l.tt, make_base)
	elem_size := types.size_of(l.tt, elem_type)
	// The payload size uses the real element size: a zero-sized element makes
	// a zero-byte request that mem_alloc_bytes answers with a nil pointer
	// without calling the allocator.  The forced minimum is only a stride.
	alloc_elem_size := elem_size
	if elem_size < 1 {
		elem_size = 1
	}
	len_v: Value_ID
	if e.left != nil {
		len_v = lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
		len_v = convert_value(l, len_v, e.left.type, types.INT)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	} else {
		len_v = const_int(&l.b, types.INT, 0)
	}
	cap_v := len_v
	if e.right != nil {
		cap_v = lower_expr(l, e.right)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
		cap_v = convert_value(l, cap_v, e.right.type, types.INT)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	}
	if !l.no_bounds_check {
		// A negative length (or, for dynamic arrays, a capacity below
		// the length) traps like the reference runtime's make error
		// procedures, matching the direct emitter - not a zero header.
		zero := const_int(&l.b, types.INT, 0)
		bad := icmp(&l.b, .Lt, types.BOOL, len_v, zero)
		if k == .Dynamic {
			bad = binary(&l.b, .Or, types.BOOL, bad, icmp(&l.b, .Lt, types.BOOL, cap_v, len_v))
		}
		ok_bb := create_block(&l.b)
		trap_bb := create_block(&l.b)
		cond_br(&l.b, bad, trap_bb, ok_bb)
		switch_block(&l.b, trap_bb)
		trap(&l.b, .Bounds)
		switch_block(&l.b, ok_bb)
		l.terminated = false
	}
	hdr_ty := k == .Dynamic ? e.type : e.type
	hdr_sz := k == .Dynamic ? types.size_of(l.tt, e.type) : 16
	if hdr_sz < 16 {
		hdr_sz = 16
	}
	hdr := alloca_raw(&l.b, (hdr_sz + 7) &~ 7, max(types.align_of(l.tt, e.type), 8))
	mem_zero(&l.b, hdr, i64((hdr_sz + 7) &~ 7))

	// The payload is capacity-sized (the direct emitter's layout), with its
	// overflow check.
	size := binary(&l.b, .Mul, types.INT, cap_v, const_int(&l.b, types.INT, u64(alloc_elem_size)))
	ovf := const_int(&l.b, types.BOOL, 0)
	if alloc_elem_size > 1 {
		back := binary(&l.b, .UDiv, types.INT, size, const_int(&l.b, types.INT, u64(alloc_elem_size)))
		ovf = icmp(&l.b, .Ne, types.BOOL, back, cap_v)
	}
	alloc_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	oom := const_int(&l.b, err_t, 1) // Allocator_Error.Out_Of_Memory
	entry_end := l.b.current
	cond_br(&l.b, ovf, done_bb, alloc_bb)
	switch_block(&l.b, alloc_bb)
	l.terminated = false
	// The allocator: the explicit argument's, else the context's. A dynamic
	// header keeps it ({data, len, cap, allocator}) for later append/free.
	alloc_proc: Value_ID
	alloc_data: Value_ID
	if len(e.args) > 0 && e.args[0] != nil {
		alloc_proc, alloc_data, _ = allocator_words(l, e.args[0], info)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	} else {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_fail(l, "make needs a context this procedure has none for")
			return INVALID_VALUE, INVALID_VALUE
		}
		alloc_ptr := field_ptr(&l.b, ctx, info.alloc_field_off, types.add_pointer(l.tt, info.alloc_type))
		alloc_proc = load(&l.b, field_ptr(&l.b, alloc_ptr, info.proc_off, types.add_pointer(l.tt, info.proc_type)), info.proc_type)
		alloc_data = load(&l.b, field_ptr(&l.b, alloc_ptr, info.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	}
	if k == .Dynamic {
		store(&l.b, field_ptr(&l.b, hdr, 24 + info.proc_off, types.add_pointer(l.tt, info.proc_type)), alloc_proc)
		store(&l.b, field_ptr(&l.b, hdr, 24 + info.data_off, types.add_pointer(l.tt, types.RAWPTR)), alloc_data)
	}
	align_v := const_int(&l.b, types.INT, u64(max(types.align_of(l.tt, elem_type), 1)))
	var_buf: Value_ID
	len_store := len_v
	cap_store := cap_v
	ret_types := []types.ID{info.ret_data_type, info.ret_err_type}
	if alloc_elem_size == 0 {
		// A zero-byte request never reaches the allocator: the result is a
		// nil data pointer with no error.
		var_buf = alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
		mem_zero(&l.b, var_buf, i64(multi_return_buffer_size(l.tt, ret_types)))
	} else {
		// mem_alloc_bytes answers a zero-byte (or nil-procedure) request
		// with (nil, nil) without calling the allocator at all.
		is_zero := icmp(&l.b, .Eq, types.BOOL, size, const_int(&l.b, types.INT, 0))
		is_nil := icmp(&l.b, .Eq, types.BOOL, alloc_proc, const_int(&l.b, info.proc_type, 0))
		skip := binary(&l.b, .Or, types.BOOL, is_zero, is_nil)
		// A nil procedure with a nonzero byte count yields a nil data
		// pointer the runtime treats like a failed allocation: the
		// header keeps len/cap zero (the error stays nil).
		nonzero := icmp(&l.b, .Ne, types.BOOL, size, const_int(&l.b, types.INT, 0))
		clamp := binary(&l.b, .And, types.BOOL, is_nil, nonzero)
		len_store = select_value(&l.b, types.INT, clamp, const_int(&l.b, types.INT, 0), len_v)
		cap_store = select_value(&l.b, types.INT, clamp, const_int(&l.b, types.INT, 0), cap_v)
		zero_bb := create_block(&l.b)
		call_bb := create_block(&l.b)
		after_bb := create_block(&l.b)
		cond_br(&l.b, skip, zero_bb, call_bb)
		switch_block(&l.b, zero_bb)
		l.terminated = false
		zero_buf := alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
		mem_zero(&l.b, zero_buf, i64(multi_return_buffer_size(l.tt, ret_types)))
		zero_end := l.b.current
		br(&l.b, after_bb)
		switch_block(&l.b, call_bb)
		l.terminated = false
		call_buf := allocator_call_from(l, info, alloc_proc, alloc_data, 0, size, align_v, const_int(&l.b, types.RAWPTR, 0), const_int(&l.b, types.INT, 0))
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
		call_end := l.b.current
		br(&l.b, after_bb)
		switch_block(&l.b, after_bb)
		l.terminated = false
		var_buf = phi(&l.b, types.add_pointer(l.tt, types.U8), []Value_ID{zero_buf, call_buf}, []Block_ID{zero_end, call_end})
	}
	buf := var_buf
	data := load(&l.b, field_ptr(&l.b, buf, info.ret_data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	alloc_err: Value_ID
	alloc_end := l.b.current
	data_slot := field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, types.RAWPTR))
	len_slot := field_ptr(&l.b, hdr, 8, types.add_pointer(l.tt, types.INT))
	if want_err {
		// The direct emitter jumps over the header stores on error: keep the
		// zeroed header by storing zeros when the allocation failed.
		alloc_err = coerce_operand(l, slot_value(l, buf, info.ret_err_off, info.ret_err_type), err_t)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
		ok := icmp(&l.b, .Eq, types.BOOL, alloc_err, const_int(&l.b, err_t, 0))
		store(&l.b, data_slot, select_value(&l.b, types.RAWPTR, ok, data, const_int(&l.b, types.RAWPTR, 0)))
		store(&l.b, len_slot, select_value(&l.b, types.INT, ok, len_store, const_int(&l.b, types.INT, 0)))
		if k == .Dynamic {
			cap_slot := field_ptr(&l.b, hdr, 16, types.add_pointer(l.tt, types.INT))
			store(&l.b, cap_slot, select_value(&l.b, types.INT, ok, cap_store, const_int(&l.b, types.INT, 0)))
		}
	} else {
		store(&l.b, data_slot, data)
		store(&l.b, len_slot, len_store)
		if k == .Dynamic {
			cap_slot := field_ptr(&l.b, hdr, 16, types.add_pointer(l.tt, types.INT))
			store(&l.b, cap_slot, cap_store)
		}
	}
	br(&l.b, done_bb)
	switch_block(&l.b, done_bb)
	l.terminated = false
	if want_err {
		err = phi(&l.b, err_t, []Value_ID{oom, alloc_err}, []Block_ID{entry_end, alloc_end})
	}
	if k == .Dynamic {
		return hdr, err
	}
	lo := load(&l.b, field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	hi := load(&l.b, field_ptr(&l.b, hdr, 8, types.add_pointer(l.tt, types.INT)), types.INT)
	return make_pair(&l.b, e.type, lo, hi), err
}

// lower_make_map lowers `make(map[K]V[, allocator])` (and a map literal's
// header) exactly like the direct emitter: a zeroed 32-byte Raw_Map header
// ({data, len, allocator}) whose allocator fields come from the explicit
// allocator argument or the context allocator, returned by address. Without
// an available allocator the header stays zeroed (the direct emitter's
// behavior too). A capacity argument reserves the bucket block through
// map_reserve_dynamic, mirroring the reference make_map_cap: the map is
// then non-nil, which nil checks after the make observe. The second
// result is the reserve error (INVALID_VALUE when there is none).
@(private)
lower_make_map :: proc(l: ^Lowerer, cap_expr, alloc_expr: ^checked.Expr, info: Allocator_Info, base_map: types.ID) -> (Value_ID, Value_ID) {
	tt := l.tt
	err_v := INVALID_VALUE
	hdr := alloca_raw(&l.b, 32, 8)
	mem_zero(&l.b, hdr, 32)
	cap_v: Value_ID = INVALID_VALUE
	if cap_expr != nil {
		cap_v = lower_expr(l, cap_expr)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
		cap_v = convert_value(l, cap_v, cap_expr.type, types.INT)
	}
	if !info.available {
		return hdr, err_v
	}
	proc_v: Value_ID
	data_v: Value_ID
	have_ctx := alloc_expr != nil
	if alloc_expr != nil {
		av := lower_expr(l, alloc_expr)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
		if value_class(tt, alloc_expr.type) != .Mem {
			lower_fail(l, "make of a map with a non-address allocator")
			return INVALID_VALUE, INVALID_VALUE
		}
		proc_v = load(&l.b, field_ptr(&l.b, av, info.proc_off, types.add_pointer(tt, info.proc_type)), info.proc_type)
		data_v = load(&l.b, field_ptr(&l.b, av, info.data_off, types.add_pointer(tt, types.RAWPTR)), types.RAWPTR)
	} else {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			return hdr, err_v
		}
		have_ctx = true
		alloc := field_ptr(&l.b, ctx, info.alloc_field_off, types.add_pointer(tt, info.alloc_type))
		proc_v = load(&l.b, field_ptr(&l.b, alloc, info.proc_off, types.add_pointer(tt, info.proc_type)), info.proc_type)
		data_v = load(&l.b, field_ptr(&l.b, alloc, info.data_off, types.add_pointer(tt, types.RAWPTR)), types.RAWPTR)
	}
	store(&l.b, field_ptr(&l.b, hdr, 16 + info.proc_off, types.add_pointer(tt, info.proc_type)), proc_v)
	store(&l.b, field_ptr(&l.b, hdr, 16 + info.data_off, types.add_pointer(tt, types.RAWPTR)), data_v)
	if cap_v != INVALID_VALUE && have_ctx {
		if !l.no_bounds_check {
			// A negative capacity traps like the reference
			// make_map_expr_error_loc.
			zero := const_int(&l.b, types.INT, 0)
			neg := icmp(&l.b, .Lt, types.BOOL, cap_v, zero)
			ok_bb := create_block(&l.b)
			trap_bb := create_block(&l.b)
			cond_br(&l.b, neg, trap_bb, ok_bb)
			switch_block(&l.b, trap_bb)
			trap(&l.b, .Bounds)
			switch_block(&l.b, ok_bb)
			l.terminated = false
		}
		if reserve_idx := find_proc_by_base(l, "map_reserve_dynamic"); reserve_idx >= 0 {
			zero := const_int(&l.b, types.INT, 0)
			nonneg := icmp(&l.b, .Ge, types.BOOL, cap_v, zero)
			// Invalid_Argument (3) on the negative path (only reachable
			// with bounds checks off); materialized in the entry block so
			// it dominates its phi edge, like the reserve result.
			neg_err := const_int(&l.b, allocator_error_type(tt), 3)
			entry_bb := l.b.current
			call_bb := create_block(&l.b)
			done_bb := create_block(&l.b)
			cond_br(&l.b, nonneg, call_bb, done_bb)
			switch_block(&l.b, call_bb)
			l.terminated = false
			loc := typed_temp(l, types.CALLER_LOCATION)
			mem_zero(&l.b, loc, i64((types.size_of(tt, types.CALLER_LOCATION) + 7) &~ 7))
			cap_u := convert_value(l, cap_v, types.INT, types.UINT)
			info_v := map_info(&l.b, types.RAWPTR, base_map)
			_, ret := call_helper(l, reserve_idx, []Value_ID{hdr, info_v, cap_u, loc})
			br(&l.b, done_bb)
			switch_block(&l.b, done_bb)
			l.terminated = false
			// Incoming order follows done_bb's predecessor order
			// (entry_bb's cond_br predates the call edge), as the
			// verifier requires.
			if ret != INVALID_VALUE {
				err_v = phi(&l.b, allocator_error_type(tt), []Value_ID{neg_err, ret}, []Block_ID{entry_bb, call_bb})
			} else {
				err_v = neg_err
			}
		}
	}
	return hdr, err_v
}

// lower_copy_bytes copies `size` bytes from `src` to `dst` (both rawptr):
// one dynamic copy instruction, which the selector emits as a single
// `rep movsb` (the direct emitter's runtime copy uses rep movsb at 128
// bytes and up; the IR byte loop this replaced ran 7-90x slower in the SSA
// backend, and the selector has no word loop to branch to). Forward copy
// semantics, so overlapping regions behave like the byte loop.
@(private)
lower_copy_bytes :: proc(l: ^Lowerer, dst, src, size: Value_ID) {
	mem_copy_dyn(&l.b, dst, src, size)
}

// lower_copy_bytes_backward copies `size` bytes from `src` to `dst` (both
// pointers) with a byte loop walking down: the overlapping case of a memmove
// whose destination lies above the source.
@(private)
lower_copy_bytes_backward :: proc(l: ^Lowerer, dst, src, size: Value_ID) {
	zero := const_int(&l.b, types.INT, 0)
	one := const_int(&l.b, types.INT, 1)
	head := l.b.current
	loop_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	cond := icmp(&l.b, .Gt, types.BOOL, size, zero)
	cond_br(&l.b, cond, loop_bb, done_bb)
	switch_block(&l.b, loop_bb)
	l.terminated = false
	i := phi(&l.b, types.INT, []Value_ID{size, zero}, []Block_ID{head, loop_bb})
	next_v := sub(&l.b, types.INT, i, one)
	byte_ty := types.add_pointer(l.tt, types.U8)
	src_p := elem_ptr(&l.b, src, next_v, 1, 0, byte_ty)
	dst_p := elem_ptr(&l.b, dst, next_v, 1, 0, byte_ty)
	byte := load(&l.b, src_p, types.U8)
	store(&l.b, dst_p, byte)
	still := icmp(&l.b, .Gt, types.BOOL, next_v, zero)
	cond_br(&l.b, still, loop_bb, done_bb)
	// The phi's back-edge incoming is only known after the body: patch it.
	i_inst := &l.fn.insts[int(l.fn.values[int(i)].inst)]
	l.fn.operands[int(i_inst.args_start) + 1] = next_v
	l.fn.phi_preds[int(i_inst.preds_start) + 1] = loop_bb
	switch_block(&l.b, done_bb)
	l.terminated = false
}

// lower_zero_bytes writes `size` zero bytes at `dst`: one dynamic zero
// instruction (`rep stosb` in the selector). The direct emitter's variable
// mem_zero is a byte loop; rep stosb measured far ahead of both at every
// size from 64 bytes up (M8.130 evidence).
@(private)
lower_zero_bytes :: proc(l: ^Lowerer, dst, size: Value_ID) {
	mem_zero_dyn(&l.b, dst, size)
}

// lower_mem_op lowers the mem_copy/mem_move/mem_zero builtins: a forward byte
// copy, an overlap-aware move (backward when the destination is above the
// source, like the direct emitter) or a zero fill. The result is the
// destination pointer.
@(private)
lower_mem_op :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	dst := lower_expr(l, e.left)
	src := e.right != nil ? lower_expr(l, e.right) : INVALID_VALUE
	size := convert_value(l, lower_expr(l, e.args[0]), e.args[0].type, types.INT)
	if l.failed {
		return INVALID_VALUE
	}
	dst_raw := coerce_operand(l, dst, types.RAWPTR)
	src_raw := coerce_operand(l, src, types.RAWPTR)
	if l.failed {
		return INVALID_VALUE
	}
	#partial switch e.kind {
	case .Mem_Copy:
		lower_copy_bytes(l, dst_raw, src_raw, size)
	case .Mem_Zero:
		lower_zero_bytes(l, dst_raw, size)
	case .Mem_Move:
		fwd_bb := create_block(&l.b)
		back_bb := create_block(&l.b)
		done_bb := create_block(&l.b)
		// Overlap only matters when the destination lies above the source.
		cond := icmp(&l.b, .Ugt, types.BOOL, dst_raw, src_raw)
		cond_br(&l.b, cond, back_bb, fwd_bb)
		switch_block(&l.b, fwd_bb)
		l.terminated = false
		lower_copy_bytes(l, dst_raw, src_raw, size)
		br(&l.b, done_bb)
		switch_block(&l.b, back_bb)
		l.terminated = false
		lower_copy_bytes_backward(l, dst_raw, src_raw, size)
		br(&l.b, done_bb)
		switch_block(&l.b, done_bb)
		l.terminated = false
	case:
		lower_fail(l, "unsupported memory operation")
		return INVALID_VALUE
	}
	return dst
}

// lower_unaligned_store lowers intrinsics.unaligned_store (and the
// volatile/non_temporal aliases sema folds into the same checked kind):
// a copy of the source value's bytes to the destination pointer, which
// may be arbitrarily misaligned. The direct emitter stages the value in
// a temp object and copies it with unaligned-tolerant moves (movups
// 16-byte chunks, plain word moves, a byte tail). The SSA encoder's
// Store/Blit forms are exactly those moves (movups for Vec128, plain
// mov/movss/movsd for scalars - no aligned form is ever emitted to
// memory), so a plain store/blit carries the semantics and no alignment
// is assumed. Memory-class values stage through a temp object first,
// mirroring the direct emitter, so a destination aliasing the source
// object still snapshots the value (M8.158).
@(private)
lower_unaligned_store :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if e.left == nil || len(e.args) < 1 || e.args[0] == nil {
		lower_fail(l, "unaligned store without operands")
		return INVALID_VALUE
	}
	src_ty := e.args[0].type
	src_size := types.size_of(l.tt, src_ty)
	if src_size <= 0 || value_class(l.tt, src_ty) == .Invalid {
		lower_failf(l, "unaligned store of unsupported type (%s)", types.name_of(l.tt, src_ty))
		return INVALID_VALUE
	}
	// Evaluation order matches the direct emitter (and sema): the
	// destination pointer first, then the stored value.
	dst := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	src := lower_expr(l, e.args[0])
	if l.failed {
		return INVALID_VALUE
	}
	// The verifier requires the stored type to be the pointee; the
	// intrinsic accepts any pointer-ish destination whose element type
	// may differ from the value's (the direct emitter copies
	// size_of(value) bytes regardless).
	dst = as_type(l, dst, types.add_pointer(l.tt, src_ty))
	if value_class(l.tt, src_ty) == .Mem {
		tmp := alloca_object(l, src_ty)
		blit(&l.b, tmp, src, i64(src_size))
		blit(&l.b, dst, tmp, i64(src_size))
	} else {
		store(&l.b, dst, coerce_value_type(l, src, src_ty))
	}
	return INVALID_VALUE
}

// lower_append_fixed appends to an inline fixed-capacity dynamic array. The
// elements start at offset zero and the length follows them at len_off. Only
// the available elements are written; the result is that number, not the new
// length. No allocator or context is involved.
@(private)
lower_append_fixed :: proc(l: ^Lowerer, hdr: Value_ID, data: Value_ID, len0: Value_ID, count_v: Value_ID, stages: []Value_ID, is_spread: bool, spread_data: Value_ID, elem_type: types.ID, cap_fx: int, len_off: int) -> Value_ID {
	int_ty := types.add_pointer(l.tt, types.INT)
	layout_size := types.size_of(l.tt, elem_type)
	avail := binary(&l.b, .Sub, types.INT, const_int(&l.b, types.INT, u64(cap_fx)), len0)
	want := is_spread ? count_v : const_int(&l.b, types.INT, u64(len(stages)))
	no_room := icmp(&l.b, .Uge, types.BOOL, want, avail)
	write_count := select_value(&l.b, types.INT, no_room, avail, want)
	if layout_size == 0 {
		store(&l.b, field_ptr(&l.b, hdr, len_off, int_ty), add(&l.b, types.INT, len0, write_count))
		return write_count
	}
	if is_spread {
		dst := elem_ptr(&l.b, data, len0, layout_size, 0, types.add_pointer(l.tt, elem_type))
		bytes := binary(&l.b, .Mul, types.INT, write_count, const_int(&l.b, types.INT, u64(layout_size)))
		lower_copy_bytes(l, dst, spread_data, bytes)
	} else {
		for stage, i in stages {
			idx := add(&l.b, types.INT, len0, const_int(&l.b, types.INT, u64(i)))
			dst := elem_ptr(&l.b, data, idx, layout_size, 0, types.add_pointer(l.tt, elem_type))
			room := icmp(&l.b, .Ugt, types.BOOL, write_count, const_int(&l.b, types.INT, u64(i)))
			copy_i := create_block(&l.b)
			skip_i := create_block(&l.b)
			cond_br(&l.b, room, copy_i, skip_i)
			switch_block(&l.b, copy_i)
			l.terminated = false
			blit(&l.b, dst, stage, i64(layout_size))
			br(&l.b, skip_i)
			switch_block(&l.b, skip_i)
			l.terminated = false
		}
	}
	store(&l.b, field_ptr(&l.b, hdr, len_off, int_ty), add(&l.b, types.INT, len0, write_count))
	return write_count
}

// lower_append lowers `append(&d, x, ...)` for a dynamic array: stage the
// values, grow the buffer through the header's allocator (or the context's)
// when the capacity is short, copy, and bump the length. Fixed-capacity arrays
// write inline without allocating. The result is the number of elements
// appended, not the updated length.
@(private)
lower_append :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	v, _ := lower_append_impl(l, e, false)
	return v
}

// lower_append_impl lowers an append; when want_err it also yields the
// allocator error (zero when nothing was allocated or the allocation worked).
@(private)
lower_append_impl :: proc(l: ^Lowerer, e: ^checked.Expr, want_err: bool) -> (value: Value_ID, err: Value_ID) {
	err = INVALID_VALUE
	base := e.left.type
	for types.is_distinct(l.tt, base) {
		base = types.elem_of(l.tt, base)
	}
	k := types.kind_of(l.tt, base)
	if k == .Soa {
		return lower_soa_append_impl(l, e, want_err)
	}
	if k != .Dynamic {
		lower_failf(l, "append of unsupported type: %s", k)
		return INVALID_VALUE, INVALID_VALUE
	}
	fixed_cap := types.info_of(l.tt, base).is_fixed_cap
	info: Allocator_Info
	if !fixed_cap {
		info = allocator_info(l)
		if !info.available {
			lower_fail(l, "append without an available context allocator")
			return INVALID_VALUE, INVALID_VALUE
		}
	}
	is_spread := e.or_index == 1
	elem_type := types.elem_of(l.tt, base)
	elem_size := max(types.size_of(l.tt, elem_type), 1)
	elem_align := max(types.align_of(l.tt, elem_type), 1)
	// The spread source {data, len} is read before the grow: growth may move
	// (and free) the destination buffer, so the header must be captured first.
	spread_data: Value_ID
	spread_len: Value_ID
	if is_spread && len(e.args) != 1 {
		lower_fail(l, "append spread without exactly one argument")
		return INVALID_VALUE, INVALID_VALUE
	}
	hdr := lower_addr(l, e.left)
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	// Stage the values: growing may move the buffer, and an argument may read
	// the array itself.
	count := len(e.args)
	stages := make([]Value_ID, count)
	defer delete(stages)
	count_v: Value_ID
	if is_spread {
		arg := e.args[0]
		src := lower_expr(l, arg)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
		src_base := resolve_distinct_type(l.tt, arg.type)
		if types.kind_of(l.tt, src_base) == .Dynamic {
			if types.info_of(l.tt, src_base).is_fixed_cap {
				len_off := types.fixed_cap_len_offset(l.tt, elem_type, types.info_of(l.tt, src_base).array_len)
				spread_data = as_type(l, field_ptr(&l.b, src, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
				spread_len = load(&l.b, field_ptr(&l.b, src, len_off, types.add_pointer(l.tt, types.INT)), types.INT)
			} else {
				// The source is a header address: {data, len, cap}.
				spread_data = load(&l.b, field_ptr(&l.b, src, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
				spread_len = load(&l.b, field_ptr(&l.b, src, 8, types.add_pointer(l.tt, types.INT)), types.INT)
			}
		} else if value_class(l.tt, arg.type) == .Pair_Int {
			spread_data = pair_lo(&l.b, types.RAWPTR, src)
			spread_len = pair_hi(&l.b, types.INT, src)
		} else {
			lower_fail(l, "append spread of an unsupported source")
			return INVALID_VALUE, INVALID_VALUE
		}
		count_v = spread_len
	} else {
		for arg, i in e.args {
			v := lower_expr(l, arg)
			if l.failed {
				return INVALID_VALUE, INVALID_VALUE
			}
			v = convert_value(l, v, arg.type, elem_type)
			if l.failed {
				return INVALID_VALUE, INVALID_VALUE
			}
			// A typed staging slot, not a raw ^u8 byte slot: the verifier
			// checks that a stored value's type is the slot's pointee. A
			// zero-sized element keeps the raw one-byte slot (only blitted).
			tmp: Value_ID
			if types.size_of(l.tt, elem_type) > 0 {
				tmp = alloca(&l.b, elem_type)
			} else {
				tmp = alloca_raw(&l.b, elem_size, elem_align)
			}
			// An aggregate element's value is its address: copy the object,
			// not the address word (like lower_variadic_pack).
			if value_class(l.tt, elem_type) == .Mem {
				blit(&l.b, tmp, v, i64(elem_size))
			} else {
				store(&l.b, tmp, v)
			}
			stages[i] = tmp
		}
		count_v = const_int(&l.b, types.INT, u64(count))
	}
	len_off := 8
	cap_fx := 0
	if fixed_cap {
		cap_fx = types.info_of(l.tt, base).array_len
		len_off = types.fixed_cap_len_offset(l.tt, elem_type, cap_fx)
	}
	data_ty := types.add_pointer(l.tt, types.RAWPTR)
	int_ty := types.add_pointer(l.tt, types.INT)
	// A nil header (a missing map key's &m[k], or a nil ^[dynamic]T) appends
	// nothing: the runtime append_elem/_elems nil-checks its array pointer
	// and reports (0, nil), and &m[k] for a missing key is nil without
	// inserting. Fixed-capacity append has no such runtime check and stays
	// unguarded. The element/spread arguments above are already evaluated,
	// as in a call to the runtime procedure.
	append_done_bb := Block_ID(0)
	append_nil_end := Block_ID(0)
	append_nil_zero := INVALID_VALUE
	append_nil_err := INVALID_VALUE
	if !fixed_cap {
		nil_bb := create_block(&l.b)
		body_bb := create_block(&l.b)
		append_done_bb = create_block(&l.b)
		hdr_nil := icmp(&l.b, .Eq, types.BOOL, as_type(l, hdr, types.RAWPTR), const_int(&l.b, types.RAWPTR, 0))
		cond_br(&l.b, hdr_nil, nil_bb, body_bb)
		open_block(l, nil_bb)
		append_nil_zero = const_int(&l.b, types.INT, 0)
		if want_err {
			append_nil_err = zero_value(l, allocator_error_type(l.tt))
		}
		br(&l.b, append_done_bb)
		append_nil_end = l.b.current
		open_block(l, body_bb)
	}
	if !fixed_cap && types.size_of(l.tt, elem_type) == 0 {
		// Zero-sized elements: the runtime only bumps the length (cap never
		// changes) and reports the whole count; nothing is allocated.
		len0 := load(&l.b, field_ptr(&l.b, hdr, 8, int_ty), types.INT)
		store(&l.b, field_ptr(&l.b, hdr, 8, int_ty), add(&l.b, types.INT, len0, count_v))
		body_end := l.b.current
		br(&l.b, append_done_bb)
		open_block(l, append_done_bb)
		value = phi(&l.b, types.INT, []Value_ID{append_nil_zero, count_v}, []Block_ID{append_nil_end, body_end})
		if want_err {
			err_ty := allocator_error_type(l.tt)
			err = phi(&l.b, err_ty, []Value_ID{append_nil_err, zero_value(l, err_ty)}, []Block_ID{append_nil_end, body_end})
		}
		return value, err
	}
	data0: Value_ID
	if fixed_cap {
		data0 = as_type(l, field_ptr(&l.b, hdr, 0, data_ty), types.RAWPTR)
	} else {
		data0 = load(&l.b, field_ptr(&l.b, hdr, 0, data_ty), types.RAWPTR)
	}
	len0 := load(&l.b, field_ptr(&l.b, hdr, len_off, int_ty), types.INT)
	if fixed_cap {
		v := lower_append_fixed(l, hdr, data0, len0, count_v, stages, is_spread, spread_data, elem_type, cap_fx, len_off)
		return v, want_err ? zero_value(l, allocator_error_type(l.tt)) : INVALID_VALUE
	}
	cap0 := load(&l.b, field_ptr(&l.b, hdr, 16, int_ty), types.INT)
	needed := add(&l.b, types.INT, len0, count_v)
	grow_bb := create_block(&l.b)
	join_bb := create_block(&l.b)
	need_grow := icmp(&l.b, .Gt, types.BOOL, needed, cap0)
	err_t := allocator_error_type(l.tt)
	zero_err := want_err ? zero_value(l, err_t) : INVALID_VALUE
	entry_end := l.b.current
	cond_br(&l.b, need_grow, grow_bb, join_bb)

	alloc_bb := create_block(&l.b)
	switch_block(&l.b, grow_bb)
	l.terminated = false
	// The official runtime's capacity policy (cap is observable): a single
	// append grows to max(2*cap, 8), several arguments or a spread to
	// 2*cap + max(8, count).  One step always fits.
	cap2 := binary(&l.b, .Mul, types.INT, cap0, const_int(&l.b, types.INT, 2))
	count_is_one := !is_spread && count == 1
	newcap: Value_ID
	if count_is_one {
		low := icmp(&l.b, .Lt, types.BOOL, cap2, const_int(&l.b, types.INT, 8))
		newcap = select_value(&l.b, types.INT, low, const_int(&l.b, types.INT, 8), cap2)
	} else {
		cnt_low := icmp(&l.b, .Lt, types.BOOL, count_v, const_int(&l.b, types.INT, 8))
		cnt8 := select_value(&l.b, types.INT, cnt_low, const_int(&l.b, types.INT, 8), count_v)
		newcap = binary(&l.b, .Add, types.INT, cap2, cnt8)
	}
	br(&l.b, alloc_bb)
	switch_block(&l.b, alloc_bb)
	l.terminated = false
	size := binary(&l.b, .Mul, types.INT, newcap, const_int(&l.b, types.INT, u64(elem_size)))
	old_size := binary(&l.b, .Mul, types.INT, cap0, const_int(&l.b, types.INT, u64(elem_size)))
	// The header's allocator, or the context's (stored back for next time).
	proc_ty := types.add_pointer(l.tt, info.proc_type)
	hdr_proc := load(&l.b, field_ptr(&l.b, hdr, 24 + info.proc_off, proc_ty), info.proc_type)
	hdr_data := load(&l.b, field_ptr(&l.b, hdr, 24 + info.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	has_proc := icmp(&l.b, .Ne, types.BOOL, hdr_proc, const_int(&l.b, info.proc_type, 0))
	ctx := context_value(l)
	if ctx == INVALID_VALUE {
		lower_fail(l, "append needs a context this procedure has none for")
		return INVALID_VALUE, INVALID_VALUE
	}
	ctx_alloc := field_ptr(&l.b, ctx, info.alloc_field_off, types.add_pointer(l.tt, info.alloc_type))
	ctx_proc := load(&l.b, field_ptr(&l.b, ctx_alloc, info.proc_off, proc_ty), info.proc_type)
	ctx_data := load(&l.b, field_ptr(&l.b, ctx_alloc, info.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	use_proc := select_value(&l.b, info.proc_type, has_proc, hdr_proc, ctx_proc)
	use_data := select_value(&l.b, types.RAWPTR, has_proc, hdr_data, ctx_data)
	store(&l.b, field_ptr(&l.b, hdr, 24 + info.proc_off, proc_ty), use_proc)
	store(&l.b, field_ptr(&l.b, hdr, 24 + info.data_off, types.add_pointer(l.tt, types.RAWPTR)), use_data)
	align_v := const_int(&l.b, types.INT, u64(elem_align))
	buf := allocator_call_from(l, info, use_proc, use_data, 0, size, align_v, const_int(&l.b, types.RAWPTR, 0), const_int(&l.b, types.INT, 0))
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	newdata := load(&l.b, field_ptr(&l.b, buf, info.ret_data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	alloc_ok: Value_ID
	err_grow: Value_ID
	if want_err {
		// The grow failed when the allocator reported an error, or when it
		// returned no data for a non-zero request without one (the direct
		// emitter forces Out_Of_Memory for the latter).
		alloc_err := coerce_operand(l, slot_value(l, buf, info.ret_err_off, info.ret_err_type), err_t)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
		size_nz := icmp(&l.b, .Ne, types.BOOL, size, const_int(&l.b, types.INT, 0))
		data_nil := icmp(&l.b, .Eq, types.BOOL, newdata, const_int(&l.b, types.RAWPTR, 0))
		bad_data := binary(&l.b, .And, types.BOOL, size_nz, data_nil)
		err_grow = select_value(&l.b, err_t, bad_data, const_int(&l.b, err_t, 1), alloc_err)
		alloc_ok = icmp(&l.b, .Eq, types.BOOL, err_grow, zero_err)
	} else {
		alloc_ok = icmp(&l.b, .Ne, types.BOOL, newdata, const_int(&l.b, types.RAWPTR, 0))
	}
	copy_bb := create_block(&l.b)
	fail_bb := create_block(&l.b)
	cond_br(&l.b, alloc_ok, copy_bb, fail_bb)
	switch_block(&l.b, copy_bb)
	l.terminated = false
	lower_copy_bytes(l, newdata, data0, old_size)
	// Free the old buffer only when there is one: a first grow from a
	// nil buffer must not reach the allocator (mem_resize allocs).
	free_bb := create_block(&l.b)
	after_free_bb := create_block(&l.b)
	has_old := icmp(&l.b, .Ne, types.BOOL, data0, const_int(&l.b, types.RAWPTR, 0))
	cond_br(&l.b, has_old, free_bb, after_free_bb)
	switch_block(&l.b, free_bb)
	l.terminated = false
	_ = allocator_call_from(l, info, use_proc, use_data, 1, const_int(&l.b, types.INT, 0), const_int(&l.b, types.INT, 0), data0, old_size)
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	br(&l.b, after_free_bb)
	switch_block(&l.b, after_free_bb)
	l.terminated = false
	store(&l.b, field_ptr(&l.b, hdr, 0, data_ty), newdata)
	store(&l.b, field_ptr(&l.b, hdr, 16, int_ty), newcap)
	// A spread source may point into the buffer we just moved and freed
	// (append(&d, ..d[:])): after a successful grow, remap an in-range source
	// into the new buffer, which holds a copy of the old bytes at offset 0.
	spread_src: Value_ID = spread_data
	if is_spread {
		sp := as_type(l, spread_data, types.INT)
		d0 := as_type(l, data0, types.INT)
		nd := as_type(l, newdata, types.INT)
		end := binary(&l.b, .Add, types.INT, d0, old_size)
		in_lo := icmp(&l.b, .Uge, types.BOOL, sp, d0)
		in_hi := icmp(&l.b, .Ult, types.BOOL, sp, end)
		in_old := binary(&l.b, .And, types.BOOL, in_lo, in_hi)
		remapped := binary(&l.b, .Add, types.INT, nd, binary(&l.b, .Sub, types.INT, sp, d0))
		spread_src = as_type(l, select_value(&l.b, types.INT, in_old, remapped, sp), types.RAWPTR)
	}
	copy_end := l.b.current
	br(&l.b, join_bb)
	switch_block(&l.b, fail_bb)
	l.terminated = false
	br(&l.b, join_bb)
	switch_block(&l.b, join_bb)
	l.terminated = false
	if want_err {
		err = phi(&l.b, err_t, []Value_ID{zero_err, err_grow, err_grow}, []Block_ID{entry_end, copy_end, fail_bb})
	}
	if is_spread {
		spread_data = phi(&l.b, types.RAWPTR, []Value_ID{spread_data, spread_src, spread_data}, []Block_ID{entry_end, copy_end, fail_bb})
	}
	// Fill the staged values (or the spread source) after the current length.
	// Both paths meet here with the header holding the buffer they write to,
	// so one rule covers both: write min(want, cap - len) elements and bump
	// the length by that many. After a successful grow the capacity always
	// fits every element; after a failed allocation only the remaining
	// capacity is filled and reported, the direct emitter's partial-success
	// rule.
	data1 := load(&l.b, field_ptr(&l.b, hdr, 0, data_ty), types.RAWPTR)
	len1 := load(&l.b, field_ptr(&l.b, hdr, 8, int_ty), types.INT)
	cap1 := load(&l.b, field_ptr(&l.b, hdr, 16, int_ty), types.INT)
	avail := binary(&l.b, .Sub, types.INT, cap1, len1)
	want := is_spread ? count_v : const_int(&l.b, types.INT, u64(count))
	no_room := icmp(&l.b, .Uge, types.BOOL, want, avail)
	write_count := select_value(&l.b, types.INT, no_room, avail, want)
	if is_spread {
		off := binary(&l.b, .Mul, types.INT, len1, const_int(&l.b, types.INT, u64(elem_size)))
		dst := as_type(l, add(&l.b, types.INT, as_type(l, data1, types.INT), off), types.RAWPTR)
		bytes := binary(&l.b, .Mul, types.INT, write_count, const_int(&l.b, types.INT, u64(elem_size)))
		lower_copy_bytes(l, dst, spread_data, bytes)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	} else {
		for stage, i in stages {
			idx := add(&l.b, types.INT, len1, const_int(&l.b, types.INT, u64(i)))
			// Element addressing through Elem_Ptr (base + index*stride)
			// instead of rawptr + int: the verifier only accepts an Add whose
			// operands share the result type.
			dst := elem_ptr(&l.b, data1, idx, elem_size, 0, types.add_pointer(l.tt, elem_type))
			room := icmp(&l.b, .Ugt, types.BOOL, write_count, const_int(&l.b, types.INT, u64(i)))
			copy_i := create_block(&l.b)
			skip_i := create_block(&l.b)
			cond_br(&l.b, room, copy_i, skip_i)
			switch_block(&l.b, copy_i)
			l.terminated = false
			blit(&l.b, dst, stage, i64(elem_size))
			br(&l.b, skip_i)
			switch_block(&l.b, skip_i)
			l.terminated = false
		}
	}
	store(&l.b, field_ptr(&l.b, hdr, 8, int_ty), add(&l.b, types.INT, len1, write_count))
	// The append expression's value is the number of elements appended
	// (the direct emitter's RAX), not the allocator error.
	if !fixed_cap {
		body_end := l.b.current
		br(&l.b, append_done_bb)
		open_block(l, append_done_bb)
		// Predecessors are in edge-emission order: the nil block branched to
		// the join before the body was lowered.
		value = phi(&l.b, types.INT, []Value_ID{append_nil_zero, write_count}, []Block_ID{append_nil_end, body_end})
		if want_err {
			err = phi(&l.b, err_t, []Value_ID{append_nil_err, err}, []Block_ID{append_nil_end, body_end})
		}
		return value, err
	}
	return write_count, err
}

// lower_append_one appends one already-lowered element to the dynamic header
// at hdr without growing: the caller guarantees the capacity (a dynamic
// literal's header is made with room for every element). The element is
// stored after the current length, which is then bumped.
@(private)
lower_append_one :: proc(l: ^Lowerer, hdr: Value_ID, v: Value_ID, elem_type: types.ID) {
	int_ty := types.add_pointer(l.tt, types.INT)
	data := load(&l.b, field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	length := load(&l.b, field_ptr(&l.b, hdr, 8, int_ty), types.INT)
	elem_size := max(types.size_of(l.tt, elem_type), 1)
	dst := elem_ptr(&l.b, data, length, elem_size, 0, types.add_pointer(l.tt, elem_type))
	if value_class(l.tt, elem_type) == .Mem {
		blit(&l.b, dst, v, i64(elem_size))
	} else {
		store(&l.b, dst, v)
	}
	store(&l.b, field_ptr(&l.b, hdr, 8, int_ty), add(&l.b, types.INT, length, const_int(&l.b, types.INT, 1)))
}

// lower_dynamic_literal lowers `[dynamic]T{a, b, ...}`: a dynamic header made
// empty with capacity len(args) (so no append grows), then one element append
// per argument - the append-form equivalent of the direct emitter's
// make(n, n) plus array copy. The value is the header address.
@(private)
lower_dynamic_literal :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base := resolve_distinct_type(l.tt, e.type)
	if types.kind_of(l.tt, base) != .Dynamic || types.info_of(l.tt, base).is_fixed_cap {
		lower_fail(l, "dynamic literal of an unsupported type")
		return INVALID_VALUE
	}
	// make(T, 0, len(args)): the header starts empty with room for every
	// element.
	len_lit := checked.Expr{kind = .Int_Literal, type = types.INT, int_value = 0}
	cap_lit := checked.Expr{kind = .Int_Literal, type = types.INT, int_value = u64(len(e.args))}
	make_expr := checked.Expr{kind = .Make, type = e.type, pos = e.pos, left = &len_lit, right = &cap_lit}
	hdr := lower_make(l, &make_expr)
	if l.failed {
		return INVALID_VALUE
	}
	elem_type := types.elem_of(l.tt, base)
	for arg in e.args {
		v := lower_expr(l, arg)
		if l.failed {
			return INVALID_VALUE
		}
		v = convert_value(l, v, arg.type, elem_type)
		if l.failed {
			return INVALID_VALUE
		}
		lower_append_one(l, hdr, v, elem_type)
	}
	return hdr
}

// lower_atomic lowers one atomic intrinsic. or_index selects the operation
// (0 add, 1 sub, 2 and, 3 or, 4 xor, 5 exchange, 6 compare-exchange, 7 load,
// 8 store); a fence is the add form with no value argument. The memory order
// arguments are ignored on x86-64 (locked RMWs are seq_cst, word loads and
// stores are acquire/release), exactly like the direct emitter.
@(private)
lower_atomic :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if e.or_index == 0 && len(e.args) == 0 {
		atomic_fence(&l.b)
		return INVALID_VALUE
	}
	if value_class(l.tt, e.type) != .Int {
		lower_failf(l, "atomic of unsupported type %s", types.name_of(l.tt, e.type))
		return INVALID_VALUE
	}
	ptr := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	ptr = as_type(l, ptr, types.add_pointer(l.tt, e.type))
	switch e.or_index {
	case 7: // load
		return atomic_load(&l.b, e.type, ptr)
	case 8: // store
		if len(e.args) < 1 {
			lower_fail(l, "atomic store without a value")
			return INVALID_VALUE
		}
		v := lower_expr(l, e.args[0])
		if l.failed {
			return INVALID_VALUE
		}
		atomic_store(&l.b, ptr, coerce_value_type(l, v, e.type))
		return INVALID_VALUE
	case 0, 1, 2, 3, 4, 5, 9: // read-modify-write (9 = nand)
		if len(e.args) < 1 {
			lower_fail(l, "atomic read-modify-write without a value")
			return INVALID_VALUE
		}
		v := lower_expr(l, e.args[0])
		if l.failed {
			return INVALID_VALUE
		}
		rmw_op := Atomic_RMW_Op.Nand if e.or_index == 9 else Atomic_RMW_Op(e.or_index)
		return atomic_rmw(&l.b, e.type, rmw_op, ptr, coerce_value_type(l, v, e.type))
	case 6: // compare-exchange
		if len(e.args) < 2 {
			lower_fail(l, "atomic compare-exchange without operands")
			return INVALID_VALUE
		}
		expected := lower_expr(l, e.args[0])
		new := lower_expr(l, e.args[1])
		if l.failed {
			return INVALID_VALUE
		}
		expected = coerce_value_type(l, expected, e.type)
		new = coerce_value_type(l, new, e.type)
		return atomic_cas(&l.b, e.type, ptr, expected, new)
	}
	lower_failf(l, "unsupported atomic operation %d", e.or_index)
	return INVALID_VALUE
}

// lower_atomic_pair lowers the two-result compare-exchange: the old memory
// value and the ok flag (the old value equals the expected one).
@(private)
lower_atomic_pair :: proc(l: ^Lowerer, e: ^checked.Expr) -> (old, ok: Value_ID) {
	if e.kind != .Atomic || e.or_index != 6 {
		lower_fail(l, "unsupported multi-result atomic")
		return INVALID_VALUE, INVALID_VALUE
	}
	if value_class(l.tt, e.type) != .Int {
		lower_failf(l, "atomic of unsupported type %s", types.name_of(l.tt, e.type))
		return INVALID_VALUE, INVALID_VALUE
	}
	ptr := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	ptr = as_type(l, ptr, types.add_pointer(l.tt, e.type))
	if len(e.args) < 2 {
		lower_fail(l, "atomic compare-exchange without operands")
		return INVALID_VALUE, INVALID_VALUE
	}
	expected := lower_expr(l, e.args[0])
	new := lower_expr(l, e.args[1])
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	expected = coerce_value_type(l, expected, e.type)
	new = coerce_value_type(l, new, e.type)
	old = atomic_cas(&l.b, e.type, ptr, expected, new)
	// The ok flag is bit equality of the old and expected values. For a
	// bit set that is the word-wise comparison user equality uses, and
	// for f16 a bitcast to the u16 bit pattern: a bare icmp on either
	// operand type is rejected by selection (M8.142).
	#partial switch types.kind_of(l.tt, resolve_distinct_type(l.tt, e.type)) {
	case .Bit_Set:
		ok = bit_set_eq(l, old, expected, e.type)
	case .F16:
		ob := old
		if fn_operand_type(l, ob) != types.U16 {
			ob = convert(&l.b, .Bitcast, types.U16, ob)
		}
		eb := expected
		if fn_operand_type(l, eb) != types.U16 {
			eb = convert(&l.b, .Bitcast, types.U16, eb)
		}
		ok = icmp(&l.b, .Eq, types.BOOL, ob, eb)
	case:
		ok = icmp(&l.b, .Eq, types.BOOL, old, expected)
	}
	return old, ok
}

// lower_addr_ok_pair lowers a comma-ok address-of (`&m[k]` / `&v.(T)` with
// or_index 1): the pointer value and the ok flag.
@(private)
lower_addr_ok_pair :: proc(l: ^Lowerer, e: ^checked.Expr) -> (ptr, ok: Value_ID, success: bool) {
	if e == nil || e.kind != .Address_Of || e.or_index != 1 || e.left == nil {
		lower_fail(l, "unsupported multi-result address-of")
		return INVALID_VALUE, INVALID_VALUE, false
	}
	inner := e.left
	if inner.kind == .Type_Assert {
		r, asserted := lower_type_assert(l, inner)
		if !asserted {
			return INVALID_VALUE, INVALID_VALUE, false
		}
		return payload_ptr(l, r.payload, inner.type), r.ok, true
	}
	if inner.kind == .Index && inner.left != nil && is_map_type(l, inner.left.type) {
		r, found := lower_map_lookup(l, inner.left, inner.right)
		if !found {
			return INVALID_VALUE, INVALID_VALUE, false
		}
		return payload_ptr(l, r.value, inner.type), r.found, true
	}
	lower_fail(l, "unsupported multi-result address-of operand")
	return INVALID_VALUE, INVALID_VALUE, false
}

// Overflow_Pair is the two-result value of an overflow intrinsic
// (overflow_add/sub/mul): the wrapped result and the "did overflow" flag.
@(private)
Overflow_Pair :: struct {
	value: Value_ID,
	flag:  Value_ID,
}

// lower_overflow_pair lowers an overflow intrinsic. The wrapped result is a
// plain Add/Sub/Mul and the flag is derived with comparisons only (no MIR
// changes): the operands are first extended to 64 bits so the flag identities
// see the exact value, not a sub-64-bit modulo. Below 64 bits the exact
// 64-bit result fits the operand type iff it survives a round trip through
// it; at 64 bits the classic sign/carry identities are used, with the
// 128-bit product's high word for multiply. 128-bit operands (2-word values)
// fall back to the direct emitter.
@(private)
lower_overflow_pair :: proc(l: ^Lowerer, e: ^checked.Expr) -> (pair: Overflow_Pair, ok: bool) {
	pair = Overflow_Pair{value = INVALID_VALUE, flag = INVALID_VALUE}
	if e == nil || e.kind != .Overflow_Op || len(e.args) != 2 {
		lower_fail(l, "malformed overflow operation")
		return pair, false
	}
	tt := l.tt
	T := e.type
	k := types.kind_of(tt, T)
	#partial switch k {
	case .Int, .I8, .I16, .I32, .I64, .U8, .U16, .U32, .U64:
	case:
		lower_failf(l, "overflow operation of unsupported type %s", types.name_of(tt, T))
		return pair, false
	}
	if e.or_index < 0 || e.or_index > 2 {
		lower_fail(l, "unknown overflow operation")
		return pair, false
	}
	width := types.size_of(tt, T) * 8
	signed := types.is_signed_integer(tt, T)
	wt: types.ID = signed ? types.I64 : types.U64
	a := lower_expr(l, e.args[0])
	b := lower_expr(l, e.args[1])
	if l.failed {
		return pair, false
	}
	a = coerce_operand(l, a, T)
	b = coerce_operand(l, b, T)
	if l.failed {
		return pair, false
	}
	a = convert_value(l, a, fn_operand_type(l, a), wt)
	b = convert_value(l, b, fn_operand_type(l, b), wt)
	if l.failed {
		return pair, false
	}
	zero := const_int(&l.b, wt, 0)
	op := e.or_index == 0 ? Inst_Kind.Add : (e.or_index == 1 ? Inst_Kind.Sub : Inst_Kind.Mul)
	r := binary(&l.b, op, wt, a, b)
	flag: Value_ID
	if width < 64 {
		// The operands fit `width` bits, so the 64-bit result is exact: it
		// fits the operand type iff truncating and re-extending is identity.
		rt := convert(&l.b, .Trunc, T, r)
		re := convert_value(l, rt, T, wt)
		if l.failed {
			return pair, false
		}
		flag = icmp(&l.b, .Ne, types.BOOL, re, r)
		pair.value = rt
	} else {
		switch e.or_index {
		case 0:
			if signed {
				t := binary(&l.b, .And, wt, binary(&l.b, .Xor, wt, a, r), binary(&l.b, .Xor, wt, b, r))
				flag = icmp(&l.b, .Lt, types.BOOL, t, zero)
			} else {
				flag = icmp(&l.b, .Ult, types.BOOL, r, a)
			}
		case 1:
			if signed {
				t := binary(&l.b, .And, wt, binary(&l.b, .Xor, wt, a, b), binary(&l.b, .Xor, wt, a, r))
				flag = icmp(&l.b, .Lt, types.BOOL, t, zero)
			} else {
				flag = icmp(&l.b, .Ult, types.BOOL, a, b)
			}
		case 2:
			if signed {
				// hi(signed product) = hi(a*b) - sign(a)*b - sign(b)*a on
				// the bit patterns; overflow iff it is not the sign
				// extension of the low word.
				au := convert(&l.b, .Bitcast, types.U64, a)
				bu := convert(&l.b, .Bitcast, types.U64, b)
				hi := umul_hi(l, au, bu)
				sa := binary(&l.b, .Sar, wt, a, const_int(&l.b, wt, 63))
				sb := binary(&l.b, .Sar, wt, b, const_int(&l.b, wt, 63))
				sau := convert(&l.b, .Bitcast, types.U64, sa)
				sbu := convert(&l.b, .Bitcast, types.U64, sb)
				hi = binary(&l.b, .Sub, types.U64, hi, binary(&l.b, .And, types.U64, sau, bu))
				hi = binary(&l.b, .Sub, types.U64, hi, binary(&l.b, .And, types.U64, sbu, au))
				lo_sign := binary(&l.b, .Sar, wt, r, const_int(&l.b, wt, 63))
				lo_sign_u := convert(&l.b, .Bitcast, types.U64, lo_sign)
				flag = icmp(&l.b, .Ne, types.BOOL, hi, lo_sign_u)
			} else {
				hi := umul_hi(l, a, b)
				flag = icmp(&l.b, .Ne, types.BOOL, hi, zero)
			}
		}
		pair.value = T == wt ? r : convert(&l.b, .Bitcast, T, r)
	}
	if l.failed {
		return pair, false
	}
	pair.flag = flag
	return pair, true
}

// is_complex32_type reports whether `ty` is complex32 or a distinct type
// over it: two f16 halves packed in one 4-byte word (the Complex64 kind at
// half width). The SSA backend carries it as one opaque XMM word, exactly
// like complex64 at half the width; only shapes that need the f16
// components themselves are declined (see the lower_expr entry gate).
@(private)
is_complex32_type :: proc(tt: ^types.Table, ty: types.ID) -> bool {
	if ty == types.INVALID {
		return false
	}
	base := resolve_distinct_type(tt, ty)
	return types.kind_of(tt, base) == .Complex64 && types.size_of(tt, base) == 4
}

@(private)
lower_expr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if l.failed {
		return INVALID_VALUE
	}
	if e == nil {
		lower_fail(l, "missing expression")
		return INVALID_VALUE
	}
	if e.type != types.INVALID && is_complex32_type(l.tt, e.type) {
		// complex32 movement gate (M8.140): the 4-byte value rides through
		// the ordinary Float-class word paths as an opaque word - locals,
		// globals, derefs, fields, indices, calls, multi-results, phis
		// (ternary), pops and or_* results are pure movement and lower
		// unchanged. Construction and complex<->complex conversions keep
		// their existing component-wise helpers (complex_pack /
		// complex_component handle the f16 halves). Arithmetic and
		// negation (M8.164) now lower component-wise on the widened f32
		// halves; literals, min/max, atomics and the remaining unary ops
		// decline here with a precise reason instead of falling through
		// to a path that assumes f32/f64 components.
		#partial switch e.kind {
		case .Local, .Global, .Deref, .Index, .Field, .Call, .Multi_Result,
		     .Ternary, .Pop, .Or_Return, .Or_Break, .Or_Continue, .Or_Else,
		     .Complex_Construct, .Transmute:
			// Movement (or the modelled construction/reinterpret): fall through.
		case .Conversion:
			// complex<->complex is modelled component-wise in
			// lower_conversion, and an integer/float source converts to
			// the real part (the checker converts matrix scalar operands
			// that way, M8.173); any other source is not.
			if e.left == nil || (!types.is_complex(l.tt, e.left.type) &&
			   !types.is_integer(l.tt, e.left.type) && !types.is_float(l.tt, e.left.type)) {
				lower_failf(l, "conversion to complex32 from %s", e.left != nil ? types.name_of(l.tt, e.left.type) : "<none>")
				return INVALID_VALUE
			}
		case .Binary:
			// Arithmetic (M8.164) is modelled in lower_complex32_binary on
			// the widened f32 components, mirroring the direct emitter's
			// emit_complex_binary f16 path; comparisons keep their precise
			// decline in lower_binary.
		case .Overflow_Op, .Fused_Mul_Add:
			lower_fail(l, "complex32 arithmetic")
			return INVALID_VALUE
		case .Unary:
			// Negation (M8.164) flips both f16 sign bits in lower_unary;
			// every other complex32 unary operation stays declined.
			if e.unary_op != .Neg {
				lower_fail(l, "complex32 unary operation")
				return INVALID_VALUE
			}
		case .Int_Literal, .Float_Literal, .Imaginary_Literal:
			lower_fail(l, "complex32 literal")
			return INVALID_VALUE
		case .Min_Max:
			lower_fail(l, "complex32 min/max")
			return INVALID_VALUE
		case .Atomic:
			lower_fail(l, "complex32 atomic operation")
			return INVALID_VALUE
		case:
			lower_failf(l, "complex32 expression: %s", e.kind)
			return INVALID_VALUE
		}
	}
	#partial switch e.kind {
	case .Int_Literal:
		if e.type == types.VOID {
			// No-op marker (a satisfied compile-time #assert).
			return INVALID_VALUE
		}
		if value_class(l.tt, e.type) == .Pair_Int {
			// 2-word literal: low word plus the high word sema computed.
			lo := const_int(&l.b, types.U64, e.int_value)
			hi := const_int(&l.b, types.U64, e.int_hi)
			return make_pair(&l.b, e.type, lo, hi)
		}
		if value_class(l.tt, e.type) != .Int {
			lower_failf(l, "integer literal of unsupported type")
			return INVALID_VALUE
		}
		// One-word types keep the low 64 bits even when the folded constant is
		// wide (a value above i64 max, or a negative folded through 128-bit
		// arithmetic): the direct emitter's immediate is a u64 too, and
		// normalize_int_bits handles the narrow kinds.
		lit_kind := types.kind_of(l.tt, e.type)
		lit_v := e.int_value
		if lit_kind == .Typeid && !e.is_union_tag {
			lit_v = lower_image_id(l, types.ID(lit_v))
		}
		return const_int(&l.b, e.type, normalize_int_bits(lit_kind, lit_v))

	case .Float_Literal:
		if types.kind_of(l.tt, e.type) == .F16 {
			// f16 is carried as its raw 16-bit pattern in an integer word.
			// Keep a literal's exact bits (a signaling NaN must not be
			// quieted by a round trip through f64), as the direct emitter does.
			bits: u16
			if e.float_ndigits > 0 && e.float_ndigits <= 4 {
				bits = u16(e.float_bits)
			} else {
				bits = types.f64_to_f16_bits(e.float_value)
			}
			return const_int(&l.b, e.type, u64(bits))
		}
		if value_class(l.tt, e.type) != .Float {
			lower_fail(l, "float literal of unsupported type")
			return INVALID_VALUE
		}
		v := e.float_value
		if types.kind_of(l.tt, e.type) == .F32 {
			v = f64(f32(v))
		}
		return const_float(&l.b, e.type, v)

	case .Bool_Literal:
		return const_int(&l.b, e.type, e.bool_value ? 1 : 0)

	case .String_Literal:
		k := types.kind_of(l.tt, e.type)
		if k != .String && k != .CString {
			lower_fail(l, "string literal of unsupported type")
			return INVALID_VALUE
		}
		return const_str(&l.b, e.type, e.string_bytes)

	case .Nil_Literal:
		cls := value_class(l.tt, e.type)
		#partial switch cls {
		case .Int:
			return const_int(&l.b, e.type, 0)
		case .Pair_Int:
			// nil for a 2-word value (any, string, slice) is both words zero.
			lo := const_int(&l.b, types.U64, 0)
			hi := const_int(&l.b, types.U64, 0)
			return make_pair(&l.b, e.type, lo, hi)
		case .Mem:
			// nil aggregate (e.g. a union compared with nil): a zeroed temp
			// object, whose address is the value.
			return zero_mem_value(l, e.type)
		}
		lower_fail(l, "nil of unsupported type")
		return INVALID_VALUE

	case .Local:
		addr := local_slot(l, e.local)
		if l.failed {
			return INVALID_VALUE
		}
		if value_class(l.tt, e.type) == .Mem {
			// Aggregate: the value is its address.
			return addr
		}
		// Sema may retype an expression in place (e.g. ^T used as rawptr): load
		// the local's declared type and reinterpret, so the IR load's type is
		// the alloca's pointee.
		local_ty := l.pd.locals[e.local].type
		v := load(&l.b, addr, local_ty)
		if e.type != local_ty {
			v = coerce_operand(l, v, e.type)
		}
		return v

	case .Global:
		if e.global < 0 || e.global >= len(l.program.globals) {
			lower_fail(l, "global index out of range")
			return INVALID_VALUE
		}
		g := &l.program.globals[e.global]
		// A foreign global is an imported data symbol: its address comes from
		// a GOT slot (the selector emits the direct emitter's GOTPCREL load),
		// so it is addressed like any other global here.
		// A thread-local global is addressed like any other here: the
		// selector emits the fs-relative TLS address instead of a .data one.
		ptr := global_addr(&l.b, types.add_pointer(l.tt, g.type), e.global)
		if value_class(l.tt, g.type) == .Mem {
			// Aggregate: the value is its address (like a local).
			return ptr
		}
		return load(&l.b, ptr, g.type)

	case .Unary:
		x := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		return lower_unary(l, e, x)

	case .Binary:
		if e.binary_op == .LAnd || e.binary_op == .LOr {
			return lower_short_circuit(l, e)
		}
		if (e.binary_op == .Eq || e.binary_op == .Ne) && (e.left.kind == .Nil_Literal || e.right.kind == .Nil_Literal) {
			// A map or dynamic array is nil when its data word is zero (the
			// header itself is never null).
			non_nil := e.left.kind == .Nil_Literal ? e.right : e.left
			nk := types.kind_of(l.tt, resolve_distinct_type(l.tt, non_nil.type))
			if nk == .Map || nk == .Dynamic {
				v := lower_expr(l, non_nil)
				if l.failed {
					return INVALID_VALUE
				}
				ptr := field_ptr(&l.b, v, 0, types.add_pointer(l.tt, types.U64))
				data := load(&l.b, ptr, types.U64)
				cmp := icmp(&l.b, .Eq, types.BOOL, data, const_int(&l.b, types.U64, 0))
				return invert_bool_if(l, cmp, e.binary_op == .Ne)
			}
			if nk == .Slice || nk == .String {
				// A slice is nil exactly when its data pointer is nil, like the
				// official compiler (the length does not participate: a
				// zero-sized element can have len > 0 with a nil data pointer).
				v := lower_expr(l, non_nil)
				if l.failed {
					return INVALID_VALUE
				}
				lo := pair_lo(&l.b, types.U64, v)
				cmp := icmp(&l.b, .Eq, types.BOOL, lo, const_int(&l.b, types.U64, 0))
				return invert_bool_if(l, cmp, e.binary_op == .Ne)
			}
		}
		if e.binary_op == .In || e.binary_op == .Not_In {
			if is_map_type(l, e.right.type) {
				v := lower_map_in(l, e)
				if l.failed {
					return INVALID_VALUE
				}
				return invert_bool_if(l, v, e.binary_op == .Not_In)
			}
			if types.kind_of(l.tt, resolve_distinct_type(l.tt, e.right.type)) == .Bit_Set {
				v := lower_bit_set_in(l, e)
				if l.failed {
					return INVALID_VALUE
				}
				return invert_bool_if(l, v, e.binary_op == .Not_In)
			}
			lower_failf(l, "membership test of unsupported type")
			return INVALID_VALUE
		}
		x := lower_expr(l, e.left)
		y := lower_expr(l, e.right)
		if l.failed {
			return INVALID_VALUE
		}
		// Matrix arithmetic: memory-class aggregates whose element-wise and
		// product forms are unrolled by lower_matrix_binary. Equality stays on
		// the generic content-equality path below.
		if e.binary_op != .Eq && e.binary_op != .Ne &&
		   (types.kind_of(l.tt, resolve_distinct_type(l.tt, e.left.type)) == .Matrix ||
		    types.kind_of(l.tt, resolve_distinct_type(l.tt, e.right.type)) == .Matrix) {
			// The scalar operand's checked expression distinguishes the
			// reference's diagonal-matrix interpretation of an untyped
			// numeric literal (`M * 2`) from an elementwise typed scalar
			// (M8.173).
			scalar_expr: ^checked.Expr = nil
			if e.binary_op == .Mul {
				lk_m := types.kind_of(l.tt, resolve_distinct_type(l.tt, e.left.type))
				rk_m := types.kind_of(l.tt, resolve_distinct_type(l.tt, e.right.type))
				if lk_m == .Matrix && rk_m != .Matrix && rk_m != .Array {
					scalar_expr = e.right
				} else if rk_m == .Matrix && lk_m != .Matrix && lk_m != .Array {
					scalar_expr = e.left
				}
			}
			return lower_matrix_binary(l, e.binary_op, e.left.type, e.right.type, e.type, x, y, scalar_expr)
		}
		// Aggregate operands: only the content-equality path of lower_binary
		// understands them. Everything else (element-wise array arithmetic,
		// matrix/simd ops, hashing) has no IR form and must fall back to the
		// direct emitter instead of being lowered as scalar operations on
		// addresses. Wide bit sets are memory objects too, but their
		// operators lower to word loops over the storage.
		if value_class(l.tt, e.left.type) == .Mem || value_class(l.tt, e.right.type) == .Mem {
			is_eq := e.binary_op == .Eq || e.binary_op == .Ne
			ek := types.kind_of(l.tt, resolve_distinct_type(l.tt, e.left.type))
			rk := types.kind_of(l.tt, resolve_distinct_type(l.tt, e.right.type))
			if ek == .Bit_Set {
				#partial switch e.binary_op {
				case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .Add, .Sub, .And, .Or, .Xor, .AndNot:
				case:
					lower_failf(l, "bit set binary operation (%s)", e.binary_op)
					return INVALID_VALUE
				}
			} else if !is_eq && (ek == .Simd || rk == .Simd) {
				// Wide SIMD arithmetic (a memory object): lower_binary lowers
				// the supported lane-wise operators and fails the rest with a
				// precise reason.
			} else if !is_eq || (ek != .Struct && ek != .Array && ek != .Union &&
			                     ek != .Matrix && ek != .Simd &&
			                     ek != .Quaternion64 && ek != .Quaternion128 && ek != .Quaternion256) {
				lower_failf(l, "aggregate binary operation (%s)", types.name_of(l.tt, e.left.type))
				return INVALID_VALUE
			}
		}
		// Signedness/kind come from the operands: comparison results are bool.
		return lower_binary(l, e.binary_op, e.left.type, e.type, x, y)

	case .Simd_Extract:
		// Dynamic lane read v[i] (or_index 2): materialize the vector into a
		// temp object and load the lane. The bit-gather forms (or_index 0/1,
		// one bit per lane) fold every lane into one bit set.
		if e.or_index != 2 {
			if e.or_index != 0 && e.or_index != 1 {
				lower_fail(l, "simd bit-gather extract")
				return INVALID_VALUE
			}
			return lower_simd_bit_gather(l, e)
		}
		if value_class(l.tt, e.left.type) == .Mem {
			// A wide vector is a memory object: its value is the address the
			// lane is loaded from, no temp needed.
			x := lower_expr(l, e.left)
			idx := lower_expr(l, e.right)
			if l.failed {
				return INVALID_VALUE
			}
			idx_int := convert_value(l, idx, e.right.type, types.INT)
			if l.failed {
				return INVALID_VALUE
			}
			esize := types.size_of(l.tt, e.type)
			ptr := elem_ptr(&l.b, x, idx_int, esize, 0, types.add_pointer(l.tt, e.type))
			return load(&l.b, ptr, e.type)
		}
		if value_class(l.tt, e.left.type) != .Vec128 {
			lower_fail(l, "simd extract of unsupported type")
			return INVALID_VALUE
		}
		x := lower_expr(l, e.left)
		idx := lower_expr(l, e.right)
		if l.failed {
			return INVALID_VALUE
		}
		idx_int := convert_value(l, idx, e.right.type, types.INT)
		if l.failed {
			return INVALID_VALUE
		}
		buf := alloca(&l.b, e.left.type)
		store(&l.b, buf, x)
		esize := types.size_of(l.tt, e.type)
		ptr := elem_ptr(&l.b, buf, idx_int, esize, 0, types.add_pointer(l.tt, e.type))
		return load(&l.b, ptr, e.type)

	case .Simd_Replace:
		// Lane write v[i] = x: same temp-object route, then the whole vector
		// is reloaded. The lane index is a plain operand (or_index carries no
		// form selector here).
		if len(e.args) < 1 {
			lower_fail(l, "simd replace of unsupported form")
			return INVALID_VALUE
		}
		if value_class(l.tt, e.left.type) == .Mem {
			// A wide vector is a memory object: copy it (replace is a value
			// operation, the source must not change), write the lane, and the
			// copy's address is the result.
			x := lower_expr(l, e.left)
			idx := lower_expr(l, e.right)
			val := lower_expr(l, e.args[0])
			if l.failed {
				return INVALID_VALUE
			}
			idx_int := convert_value(l, idx, e.right.type, types.INT)
			if l.failed {
				return INVALID_VALUE
			}
			buf := alloca(&l.b, e.type)
			blit(&l.b, buf, x, i64(types.size_of(l.tt, e.type)))
			esize := types.size_of(l.tt, types.elem_of(l.tt, resolve_distinct_type(l.tt, e.left.type)))
			ptr := elem_ptr(&l.b, buf, idx_int, esize, 0, types.add_pointer(l.tt, e.args[0].type))
			store(&l.b, ptr, val)
			return buf
		}
		if value_class(l.tt, e.left.type) != .Vec128 {
			lower_fail(l, "simd replace of unsupported type")
			return INVALID_VALUE
		}
		x := lower_expr(l, e.left)
		idx := lower_expr(l, e.right)
		val := lower_expr(l, e.args[0])
		if l.failed {
			return INVALID_VALUE
		}
		idx_int := convert_value(l, idx, e.right.type, types.INT)
		if l.failed {
			return INVALID_VALUE
		}
		buf := alloca(&l.b, e.left.type)
		store(&l.b, buf, x)
		esize := types.size_of(l.tt, types.elem_of(l.tt, resolve_distinct_type(l.tt, e.left.type)))
		ptr := elem_ptr(&l.b, buf, idx_int, esize, 0, types.add_pointer(l.tt, e.args[0].type))
		store(&l.b, ptr, val)
		return load(&l.b, buf, e.type)

	case .Simd_Select:
		// Lane-wise select: mask ? a : b. The mask is a comparison's vector
		// (all-ones or all-zeros per lane).
		if len(e.args) != 2 {
			lower_fail(l, "simd select of unsupported type")
			return INVALID_VALUE
		}
		// The packed bitwise select needs both operands in one XMM word and
		// mask and data lanes of the same width. Otherwise (a memory-class
		// operand, or a narrower mask lane that covers part of a data lane)
		// go through the lane loop: the direct emitter selects whole data
		// lanes on a non-zero mask lane.
		lane_select := value_class(l.tt, e.type) == .Mem || value_class(l.tt, e.left.type) == .Mem
		if !lane_select {
			if value_class(l.tt, e.type) != .Vec128 || value_class(l.tt, e.left.type) != .Vec128 {
				lower_fail(l, "simd select of unsupported type")
				return INVALID_VALUE
			}
			mask_elem, _ := simd_elem(l, e.left.type)
			data_elem, _ := simd_elem(l, e.type)
			mask_esize := mask_elem == types.INVALID ? 0 : types.size_of(l.tt, mask_elem)
			data_esize := data_elem == types.INVALID ? 0 : types.size_of(l.tt, data_elem)
			lane_select = mask_esize != data_esize
			if !lane_select && mask_elem != types.INVALID {
				// Half mask lanes compare as widened f32, which the packed
				// integer compare below cannot express: keep them on the
				// lane loop, which selects on a non-zero mask lane.
				if types.kind_of(l.tt, resolve_distinct_type(l.tt, mask_elem)) == .F16 {
					lane_select = true
				}
			}
		}
		if lane_select {
			return lower_simd_mem_select(l, e)
		}
		mask := lower_expr(l, e.left)
		x := lower_expr(l, e.args[0])
		y := lower_expr(l, e.args[1])
		if l.failed {
			return INVALID_VALUE
		}
		// The packed select is a bitwise blend, so every mask lane must be
		// all ones or all zeros. A comparison produces exactly that, but a
		// mask value is an ordinary boolean/integer vector: a b32 lane of
		// `true` is 1, not 0xFFFF_FFFF, and an integer mask may be any
		// non-zero value. The direct emitter selects a whole lane on any
		// non-zero mask lane, so canonicalize first: lane != 0 -> all ones.
		zero := const_int(&l.b, e.left.type, 0)
		canon := vec_cmp(&l.b, e.left.type, .Ne, mask, zero)
		return vec_select(&l.b, e.type, canon, x, y)

	case .Simd_Reduce:
		// Horizontal reduction to one lane. The op index matches the direct
		// emitter (add, mul, min, max, and, or, xor). Half lanes always fold
		// lane by lane - there is no packed half reduction - so a 16-byte
		// half vector takes the memory path too.
		if value_class(l.tt, e.left.type) == .Mem || is_f16_simd(l, e.left.type) {
			return lower_simd_mem_reduce(l, e)
		}
		if value_class(l.tt, e.left.type) != .Vec128 || e.or_index < 0 || e.or_index > 6 {
			lower_fail(l, "simd reduce of unsupported type")
			return INVALID_VALUE
		}
		x := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		return vec_reduce(&l.b, e.type, Vec_Reduce_Op(e.or_index), x)

	case .Ternary:
		return lower_ternary(l, e)

	case .Min_Max:
		return lower_min_max(l, e)

	case .Call:
		return lower_call(l, e)

	case .Or_Return, .Or_Break, .Or_Continue:
		return lower_or_expr(l, e)

	case .Or_Else:
		return lower_or_else(l, e)

	case .Conversion:
		if e.left != nil && e.left.type != e.type && types.kind_of(l.tt, e.type) == .Any {
			return lower_any_construct(l, e)
		}
		return lower_conversion(l, e)

	case .Type_Assert:
		return lower_type_assert_abort(l, e)

	case .Multi_Result:
		return lower_multi_result(l, e)

	case .Complex_Construct:
		return lower_complex_construct(l, e)

	case .Imaginary_Literal:
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, e.type)) == .Complex128 {
			return make_pair(&l.b, e.type, const_float(&l.b, types.F64, 0), const_float(&l.b, types.F64, e.float_value))
		}
		lower_fail(l, "imaginary literal of unsupported type")
		return INVALID_VALUE

	case .Component:
		// real/imag of a complex value (or_index 0/1): the pair words of a
		// complex128, the packed halves of a complex64. A quaternion is a
		// memory object stored [i, j, k, real], so its components are loaded
		// by offset. Matrices and vectors fall back.
		x := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		base := resolve_distinct_type(l.tt, e.left.type)
		ck := types.kind_of(l.tt, base)
		if ck == .Complex128 {
			if e.or_index == 0 {
				return pair_lo(&l.b, e.type, x)
			}
			return pair_hi(&l.b, e.type, x)
		}
		if ck == .Complex64 {
			// complex64 is two packed f32 halves; complex32 is two packed
			// f16 halves (M8.164): the same unpack, at half width.
			elem := types.elem_of(l.tt, base)
			esize := types.size_of(l.tt, elem)
			wty: types.ID = types.size_of(l.tt, base) == 4 ? types.U32 : types.U64
			bits := convert(&l.b, .Bitcast, wty, x)
			w := bits
			if shift := e.or_index * esize * 8; shift > 0 {
				w = binary(&l.b, .Shr, wty, bits, const_int(&l.b, wty, u64(shift)))
			}
			half_ty: types.ID = esize == 2 ? types.U16 : types.U32
			half := convert(&l.b, .Trunc, half_ty, w)
			return convert(&l.b, .Bitcast, e.type, half)
		}
		if ck == .Quaternion64 || ck == .Quaternion128 || ck == .Quaternion256 {
			// Quaternions are stored [i, j, k, real] (the direct emitter's
			// layout): real is the last slot, imag/jmag/kmag the first three.
			comp_size := types.size_of(l.tt, e.type)
			idx := e.or_index == 0 ? 3 : e.or_index - 1
			ptr := field_ptr(&l.b, x, idx * comp_size, types.add_pointer(l.tt, e.type))
			return load(&l.b, ptr, e.type)
		}
		lower_failf(l, "component of unsupported type %s", types.name_of(l.tt, e.left.type))
		return INVALID_VALUE

	case .Type_Of:
		t, tagged := lower_type_tag(l, e.left)
		if !tagged {
			return INVALID_VALUE
		}
		return t.tag

	case .Address_Of:
		return lower_addr(l, e.left)

	case .Deref:
		if e.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, e.left.type)) == .Soa_Pointer {
			return lower_soa_pointer_deref(l, e)
		}
		p := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		if value_class(l.tt, e.type) == .Mem {
			return p
		}
		if int(p) < len(l.fn.values) {
			// Sema may retype a Deref in place (a for-& reference local's
			// element converting through a `using` chain to the wanted
			// pointer type): the operand still points at the original
			// pointee, so load that and retag, mirroring the .Local case
			// (M8.160, OLS visit_function's `for &arg in v.args`).
			p_ty := l.fn.values[int(p)].type
			pk := types.kind_of(l.tt, p_ty)
			if (pk == .Pointer || pk == .Multi_Pointer) && types.elem_of(l.tt, p_ty) != e.type &&
			   types.size_of(l.tt, p_ty) == types.size_of(l.tt, e.type) {
				v := load(&l.b, p, types.elem_of(l.tt, p_ty))
				return coerce_operand(l, v, e.type)
			}
		}
		return load(&l.b, p, e.type)

	case .Soa_Pointer_Make:
		return lower_soa_pointer_make(l, e)

	case .Reserve_Soa:
		return lower_soa_reserve(l, e)

	case .Soa_Zip:
		return lower_soa_zip(l, e)

	case .Soa_Unzip:
		// A single-value use of a multi-result unzip takes the first result
		// (the direct emitter reads slot 0 of its result buffer).
		return lower_soa_unzip_slot(l, e, 0, e.type)

	case .Simd_Deinterleave:
		// A single-value use of a deinterleave (stride 1, or the leading
		// slot the direct emitter reads from its result buffer) takes
		// slot 0.
		return lower_deinterleave_slot(l, e, 0, e.type)

	case .Index:
		if is_soa_index_expr(l, e) {
			return lower_soa_index_value(l, e)
		}
		if is_map_type(l, e.left.type) {
			if e.or_index == 1 {
				// The second result of `v, ok := m[k]` is the found flag.
				r, ok := lower_map_lookup(l, e.left, e.right)
				if !ok {
					return INVALID_VALUE
				}
				return r.found
			}
			return lower_map_index_value(l, e)
		}
		addr := lower_addr(l, e)
		if l.failed {
			return INVALID_VALUE
		}
		if value_class(l.tt, e.type) == .Mem {
			return addr
		}
		return load(&l.b, addr, e.type)

	case .Slice_Expr:
		return lower_slice_expr(l, e)

	case .Shuffle, .Swizzle:
		if e.kind == .Swizzle && len(e.args) > 0 && types.kind_of(l.tt, resolve_distinct_type(l.tt, e.args[0].type)) != .Simd {
			// A swizzle of an array/struct lane selection: address the lane.
			addr := lower_swizzle_addr(l, e)
			if l.failed {
				return INVALID_VALUE
			}
			if value_class(l.tt, e.type) == .Mem {
				return addr
			}
			return load(&l.b, addr, e.type)
		}
		return lower_shuffle(l, e)

	case .Field:
		if e.bit_width > 0 {
			return lower_bit_field_read(l, e)
		}
		addr := lower_addr(l, e)
		if l.failed {
			return INVALID_VALUE
		}
		if value_class(l.tt, e.type) == .Mem {
			return addr
		}
		return load(&l.b, addr, e.type)

	case .Proc_Value:
		if e.callee == -3 {
			// type_hasher_proc(T) sentinel: address of the backend-generated
			// per-type hasher helper (emitted with the module's other helpers
			// and patched after procedure emission).
			return hasher_addr(&l.b, e.type, types.ID(e.or_index))
		}
		if value_class(l.tt, e.type) != .Int {
			lower_fail(l, "unsupported procedure value")
			return INVALID_VALUE
		}
		if e.callee < 0 {
			// A template alias (or another sentinel) with no instantiated
			// procedure: the direct emitter materializes a nil proc value.
			return zero_value(l, e.type)
		}
		return proc_addr(&l.b, e.type, e.callee)

	case .Len:
		// Fixed arrays (and pointers to them) know their length statically.
		left_kind := types.kind_of(l.tt, e.left.type)
		if soa_id_len, _ := soa_type_of(l.tt, e.left.type); soa_id_len != types.INVALID {
			return lower_soa_len(l, e, e.type)
		}
		if left_kind == .Array {
			return const_int(&l.b, e.type, u64(types.info_of(l.tt, e.left.type).array_len))
		}
		if left_kind == .Pointer && types.kind_of(l.tt, types.elem_of(l.tt, e.left.type)) == .Array {
			return const_int(&l.b, e.type, u64(types.info_of(l.tt, types.elem_of(l.tt, e.left.type)).array_len))
		}
		if left_kind == .Map {
			// The map handle points at the runtime header: len is field 1.
			h := lower_expr(l, e.left)
			if l.failed {
				return INVALID_VALUE
			}
			len_ptr := field_ptr(&l.b, h, 8, types.add_pointer(l.tt, types.INT))
			return load(&l.b, len_ptr, e.type)
		}
		if left_kind == .Simd {
			// A vector's length is its lane count, known statically.
			lanes := types.info_of(l.tt, resolve_distinct_type(l.tt, e.left.type)).array_len
			return const_int(&l.b, e.type, u64(lanes))
		}
		if left_kind == .Dynamic {
			base := resolve_distinct_type(l.tt, e.left.type)
			hdr := lower_expr(l, e.left)
			if l.failed {
				return INVALID_VALUE
			}
			len_off := 8
			if types.info_of(l.tt, base).is_fixed_cap {
				len_off = types.fixed_cap_len_offset(l.tt, types.elem_of(l.tt, base), types.info_of(l.tt, base).array_len)
			}
			len_ptr := field_ptr(&l.b, hdr, len_off, types.add_pointer(l.tt, types.INT))
			return load(&l.b, len_ptr, e.type)
		}
		x := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		if left_kind == .CString {
			// NUL-terminated: count units until the terminator at run time
			// (UTF-16 cstrings count 16-bit units).
			elem := types.U8
			if types.info_of(l.tt, e.left.type).string_encoding == 1 {
				elem = types.U16
			}
			return lower_cstring_len(l, x, elem, e.type)
		}
		if value_class(l.tt, e.left.type) == .Pair_Int {
			// string/slice/any: the length is the second machine word.
			return pair_hi(&l.b, e.type, x)
		}
		lower_fail(l, "len of unsupported type")
		return INVALID_VALUE

	case .Cap:
		left_kind := types.kind_of(l.tt, e.left.type)
		if soa_id_cap, _ := soa_type_of(l.tt, e.left.type); soa_id_cap != types.INVALID {
			return lower_soa_cap(l, e, e.type)
		}
		if left_kind == .Array {
			return const_int(&l.b, e.type, u64(types.info_of(l.tt, e.left.type).array_len))
		}
		if left_kind == .Map {
			// The map handle points at the runtime Raw_Map: the data word's
			// low six bits hold log2(capacity), and a nil map has capacity 0.
			hdr := lower_expr(l, e.left)
			if l.failed {
				return INVALID_VALUE
			}
			data_ptr := field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, types.U64))
			data := load(&l.b, data_ptr, types.U64)
			low := binary(&l.b, .And, types.U64, data, const_int(&l.b, types.U64, 63))
			one := binary(&l.b, .Shl, types.U64, const_int(&l.b, types.U64, 1), low)
			nonzero := icmp(&l.b, .Ne, types.BOOL, data, const_int(&l.b, types.U64, 0))
			capacity := select_value(&l.b, types.U64, nonzero, one, const_int(&l.b, types.U64, 0))
			return convert_value(l, capacity, types.U64, e.type)
		}
		if left_kind == .Dynamic {
			if types.info_of(l.tt, e.left.type).is_fixed_cap {
				return const_int(&l.b, e.type, u64(types.info_of(l.tt, e.left.type).array_len))
			}
			// Dynamic array header {data, len, cap}: cap is the third field.
			hdr := lower_expr(l, e.left)
			if l.failed {
				return INVALID_VALUE
			}
			cap_ptr := field_ptr(&l.b, hdr, 16, types.add_pointer(l.tt, types.INT))
			return load(&l.b, cap_ptr, e.type)
		}
		lower_failf(l, "cap of unsupported type: %s", left_kind)
		return INVALID_VALUE

	case .To_CString:
		if types.info_of(l.tt, e.left.type).string_encoding != types.info_of(l.tt, e.type).string_encoding {
			lower_fail(l, "to_cstring transcoding")
			return INVALID_VALUE
		}
		x := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		if types.kind_of(l.tt, e.left.type) == .String {
			// Same encoding: the cstring is the string's data word.
			if value_class(l.tt, e.left.type) == .Pair_Int {
				return pair_lo(&l.b, e.type, x)
			}
			lower_fail(l, "to_cstring of unsupported string value")
			return INVALID_VALUE
		}
		// The conversion is a no-op at machine level, but the IR value is
		// typed: keep it as the cstring the expression was checked as.
		return as_type(l, x, e.type)

	case .Pop:
		left_ty := e.left.type
		left_kind := types.kind_of(l.tt, left_ty)
		if left_kind != .Slice && left_kind != .Dynamic {
			lower_failf(l, "pop of unsupported type: %s", left_kind)
			return INVALID_VALUE
		}
		if e.or_index == 1 {
			return lower_pop_safe(l, e)
		}
		elem_type := types.elem_of(l.tt, left_ty)
		elem_size := max(types.size_of(l.tt, elem_type), 1)
		addr, len_off, fixed := lower_pop_addr(l, e)
		if l.failed {
			return INVALID_VALUE
		}
		len_ptr := field_ptr(&l.b, addr, len_off, types.add_pointer(l.tt, types.INT))
		ln := load(&l.b, len_ptr, types.INT)
		idx := sub(&l.b, types.INT, ln, const_int(&l.b, types.INT, 1))
		if !l.no_bounds_check {
			// Pop on an empty array traps in the reference (its runtime
			// pop asserts len > 0, then indexes len-1): check idx < len
			// unsigned like an index bounds check, so len == 0 reports
			// index -1 instead of loading below the data pointer.
			cond := icmp(&l.b, .Ult, types.BOOL, idx, ln)
			ok_block := create_block(&l.b)
			trap_block := create_block(&l.b)
			cond_br(&l.b, cond, ok_block, trap_block)
			switch_block(&l.b, trap_block)
			bounds_fail(l, idx, ln)
			switch_block(&l.b, ok_block)
			l.terminated = false
		}
		store(&l.b, len_ptr, idx)
		ptr_ty := types.add_pointer(l.tt, elem_type)
		data: Value_ID
		if fixed {
			data = as_type(l, addr, ptr_ty)
		} else {
			data_ptr := field_ptr(&l.b, addr, 0, types.add_pointer(l.tt, ptr_ty))
			data = load(&l.b, data_ptr, ptr_ty)
		}
		ep := elem_ptr(&l.b, data, idx, elem_size, 0, ptr_ty)
		if value_class(l.tt, elem_type) == .Mem {
			return ep
		}
		return load(&l.b, ep, elem_type)

	case .Make:
		return lower_make(l, e)

	case .Append:
		return lower_append(l, e)

	case .New_Alloc:
		return lower_new(l, e)

	case .Free:
		return lower_free(l, e)

	case .Mem_Copy, .Mem_Move, .Mem_Zero:
		return lower_mem_op(l, e)

	case .Unaligned_Store:
		return lower_unaligned_store(l, e)

	case .Struct_Literal, .Array_Literal:
		return lower_literal(l, e)

	case .Set_Literal:
		return lower_set_literal(l, e)

	case .Map_Literal:
		return lower_map_literal(l, e)

	case .Dynamic_Literal:
		return lower_dynamic_literal(l, e)

	case .Clear:
		if e.or_index == 1 {
			_ = lower_map_delete(l, e)
			return INVALID_VALUE
		}
		if is_map_type(l, e.left.type) {
			_ = lower_map_clear(l, e.left)
			return INVALID_VALUE
		}
		// clear on a container zeroes its length field, exactly like the
		// direct emitter: the header word at offset 8, except for SOA
		// (its own length field) and fixed-capacity dynamic arrays (the
		// length follows the inline data).
		addr := lower_addr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		base := resolve_distinct_type(l.tt, e.left.type)
		k := types.kind_of(l.tt, base)
		off := 8
		if k == .Soa {
			off = types.soa_len_offset(l.tt, base)
			if types.info_of(l.tt, base).soa_kind == 4 {
				off = types.size_of(l.tt, base) - 8
			}
		} else if k == .Dynamic && types.info_of(l.tt, base).is_fixed_cap {
			off = types.fixed_cap_len_offset(l.tt, types.elem_of(l.tt, base), types.info_of(l.tt, base).array_len)
		}
		len_ptr := field_ptr(&l.b, addr, off, types.add_pointer(l.tt, types.INT))
		// The runtime clear_* procedures nil-check their array pointer (a
		// missing map key's &m[k] is nil): clearing nil is a no-op.
		clear_store_bb := create_block(&l.b)
		clear_done_bb := create_block(&l.b)
		addr_nil := icmp(&l.b, .Eq, types.BOOL, as_type(l, addr, types.RAWPTR), const_int(&l.b, types.RAWPTR, 0))
		cond_br(&l.b, addr_nil, clear_done_bb, clear_store_bb)
		open_block(l, clear_store_bb)
		store(&l.b, len_ptr, const_int(&l.b, types.INT, 0))
		br(&l.b, clear_done_bb)
		open_block(l, clear_done_bb)
		return INVALID_VALUE

	case .Syscall:
		return lower_syscall(l, e)

	case .Atomic:
		return lower_atomic(l, e)

	case .Overflow_Op:
		pair, ok := lower_overflow_pair(l, e)
		if !ok {
			return INVALID_VALUE
		}
		return pair.value

	case .Caller_Location:
		return lower_caller_location(l, e)

	case .Type_Info_Of:
		// The static type info address is patched like a procedure address;
		// a runtime type id indexes the generated type table.
		if e.dyn_ti {
			idx := lower_expr(l, e.left)
			if l.failed {
				return INVALID_VALUE
			}
			ti := type_info_dynamic(&l.b, e.type, idx)
			if e.or_index == 1 {
				// type_info_base: strip the Named wrappers at runtime.
				return lower_type_info_base(l, ti, e.type)
			}
			return ti
		}
		// The value carries the expression's own type (^Type_Info, or a
		// sema-retyped rawptr), like the dynamic form above: a rawptr here
		// made every typed consumer (a ^Type_Info return, phi or store)
		// verifier-invalid (M8.160, core:encoding/cbor float_of_size).
		ti_type := e.type
		if ti_type == types.INVALID {
			ti_type = types.RAWPTR
		}
		return type_info(&l.b, ti_type, types.ID(e.int_value))

	case .Raw_Data:
		// raw_data(x): the data word of a slice/string/dynamic array, or the
		// address of an array (and the pointer itself for pointer operands),
		// mirroring the direct emitter.
		lk := types.kind_of(l.tt, e.left.type)
		if lk == .Slice || lk == .String {
			base := lower_expr(l, e.left)
			if l.failed {
				return INVALID_VALUE
			}
			return pair_lo(&l.b, e.type, base)
		}
		if lk == .Dynamic {
			base := lower_expr(l, e.left)
			if l.failed {
				return INVALID_VALUE
			}
			// The data word is read as the result type itself ([^]T): a
			// pointer to the element type would make the load's type differ
			// from its pointee.
			ptr := field_ptr(&l.b, base, 0, types.add_pointer(l.tt, e.type))
			return load(&l.b, ptr, e.type)
		}
		return lower_expr(l, e.left)

	case .Transmute:
		x := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		src_size := types.size_of(l.tt, e.left.type)
		if src_size != types.size_of(l.tt, e.type) {
			lower_fail(l, "transmute of different sizes")
			return INVALID_VALUE
		}
		sc := value_class(l.tt, e.left.type)
		dc := value_class(l.tt, e.type)
		// Big-endian scalars (and bit sets with a BE backing) are byte-swapped
		// between registers and memory, so their register value is not the raw
		// memory image: a register-level bitcast would skip the swap. Route
		// those transmutes through the typed temp object below, whose store and
		// load apply the endian conversion.
		if dc != .Mem && sc != .Mem && !lower_endian_storage(l, e.left.type) && !lower_endian_storage(l, e.type) {
			if dc == .Int || dc == .Float {
				if sc == .Int || sc == .Float {
					return convert(&l.b, .Bitcast, e.type, x)
				}
			}
			if dc == sc {
				if dc == .Pair_Int {
					// Same words, retyped (returns check the IR value type).
					return convert(&l.b, .Bitcast, e.type, x)
				}
				if dc == .Pair_Float {
					// Same register representation: the bits are already right.
					return x
				}
				if dc == .Vec128 {
					// One XMM word either way, but retype it: the IR is typed
					// SSA, and consumers (shifts, returns) read the value's
					// declared type. The selector turns this Bitcast into a
					// whole-XMM move.
					return convert(&l.b, .Bitcast, e.type, x)
				}
			}
			if sc == .Pair_Float && dc == .Pair_Int {
				// complex128 <-> u128/i128: the two words cross banks one by
				// one (a whole pair bitcast has no encoding).
				lo := convert(&l.b, .Bitcast, types.U64, pair_lo(&l.b, types.F64, x))
				hi := convert(&l.b, .Bitcast, types.U64, pair_hi(&l.b, types.F64, x))
				return make_pair(&l.b, e.type, lo, hi)
			}
			if sc == .Pair_Int && dc == .Pair_Float {
				lo := convert(&l.b, .Bitcast, types.F64, pair_lo(&l.b, types.U64, x))
				hi := convert(&l.b, .Bitcast, types.F64, pair_hi(&l.b, types.U64, x))
				return make_pair(&l.b, e.type, lo, hi)
			}
			lower_fail(l, "transmute of unsupported type")
			return INVALID_VALUE
		}
		// At least one side is an aggregate: go through a typed temp object.
		size := max(src_size, 1)
		sz := (size + 7) &~ 7
		buf := alloca_raw(&l.b, sz, max(types.align_of(l.tt, e.type), 8))
		if sc == .Mem {
			blit(&l.b, buf, x, i64(src_size))
		} else {
			ptr := field_ptr(&l.b, buf, 0, types.add_pointer(l.tt, e.left.type))
			store(&l.b, ptr, x)
		}
		if dc == .Mem {
			return buf
		}
		ptr := field_ptr(&l.b, buf, 0, types.add_pointer(l.tt, e.type))
		return load(&l.b, ptr, e.type)

	case .Matrix_Transpose:
		return lower_matrix_transpose(l, e)

	case .Matrix_Hadamard:
		return lower_matrix_hadamard(l, e)

	case .Matrix_Outer:
		return lower_matrix_outer(l, e)

	case .Assert:
		cond := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		ok_bb := create_block(&l.b)
		fail_bb := create_block(&l.b)
		cond_br(&l.b, cond, ok_bb, fail_bb)
		switch_block(&l.b, fail_bb)
		l.terminated = false
		loc: ^checked.Expr = e.args[0] if len(e.args) > 0 else nil
		lower_assert_fail(l, e.right, loc)
		switch_block(&l.b, ok_bb)
		l.terminated = false
		return INVALID_VALUE

	case .Panic:
		if !l.terminated {
			lower_abort(l, e.left, .Panic)
			l.terminated = true
		}
		return INVALID_VALUE

	case .Trap:
		// trap(): no diagnostic, just an illegal instruction, like the oracle.
		if !l.terminated {
			unreachable(&l.b)
			l.terminated = true
		}
		return INVALID_VALUE

	case .Alloca:
		return lower_alloca(l, e)

	case:
		if os.get_env("ODINC_DEBUG_IR_COLLECT", context.temp_allocator) != "" {
			seen := false
			for k in l.unsupported_seen {
				if k == e.kind { seen = true; break }
			}
			if !seen {
				append(&l.unsupported_seen, e.kind)
				fmt.eprintfln("ir unsupported: %s in %s", e.kind, l.pd.name)
			}
			return append_inst(&l.b, Inst{kind = .Undef, type = e.type})
		}
		lower_failf(l, "unsupported expression: %s", e.kind)
		return INVALID_VALUE
	}
}

// lower_alloca lowers the user's intrinsics.alloca(size[, align]): a stack
// object whose lifetime runs to procedure exit (M8.149). A constant size up
// to 1 MiB becomes a static frame slot at the requested alignment (the
// direct emitter aligns to 16; when the source asks for more, the SSA frame
// honors it); a runtime size (or an oversized constant) becomes the dynamic
// alloca form, which lowers rsp at the allocation point. The checked node
// carries the size in args[0] and, when written, the alignment expression
// in args[1] (sema keeps it; the direct emitter ignores it).
//
// Alignment shapes (M8.169): the oracle requires a constant power-of-two
// alignment of at most 1<<29 (0 is allowed and means the default), and this
// sema folds every constant form (named constants, 1<<5, align_of(...),
// casts of literals) to an Int_Literal. A constant 0 takes the default 16
// (the direct emitter ignores the operand entirely); a constant power of
// two within the oracle's cap takes the immediate form. Everything else
// odinc's sema accepts - a runtime alignment value, a non-power-of-two
// constant, a negative constant - takes the dynamic form with a runtime
// alignment operand, which the encoder clamps to at least 16 and rounds up
// to a power of two: a stronger alignment than requested is sound, and the
// direct emitter's ignore-the-operand behavior stays a legal refinement.
// A constant power-of-two alignment above the oracle's 1<<29 cap declines
// precisely (the immediate masks are imm32; the static frame would too).
@(private)
lower_alloca :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if len(e.args) < 1 || e.args[0] == nil {
		lower_fail(l, "alloca without a size operand")
		return INVALID_VALUE
	}
	align: i64 = 16
	align_rt := false
	if len(e.args) > 1 && e.args[1] != nil {
		ae := e.args[1]
		if ae.kind == .Int_Literal {
			av := ae.int_value
			if av == 0 {
				// Default alignment.
			} else if av & (av - 1) == 0 {
				if av > (1 << 29) {
					lower_fail(l, "alloca alignment exceeds 1<<29")
					return INVALID_VALUE
				}
				if i64(av) > align {
					align = i64(av)
				}
			} else {
				align_rt = true
			}
		} else {
			align_rt = true
		}
	}
	size_expr := e.args[0]
	if !align_rt && size_expr.kind == .Int_Literal && size_expr.int_value <= (1 << 20) {
		sz := i64(size_expr.int_value)
		if sz < 1 {
			sz = 1
		}
		return append_inst(&l.b, Inst{
			kind = .Alloca,
			type = e.type,
			size = sz,
			align = align,
		})
	}
	sz_val := lower_expr(l, size_expr)
	if l.failed {
		return INVALID_VALUE
	}
	if !types.is_integer(l.tt, size_expr.type) {
		lower_fail(l, "alloca size is not an integer")
		return INVALID_VALUE
	}
	if align_rt {
		ae := e.args[1]
		if !types.is_integer(l.tt, ae.type) {
			lower_fail(l, "alloca alignment is not an integer")
			return INVALID_VALUE
		}
		al_val := lower_expr(l, ae)
		if l.failed {
			return INVALID_VALUE
		}
		return alloca_dyn_rt_align(&l.b, e.type, sz_val, al_val)
	}
	return alloca_dyn(&l.b, e.type, sz_val, align)
}

// lower_abort terminates the current block with a diagnostic write and
// exit(1): the message of a literal operand, or the direct emitter's generic
// message. The bytes are a Const_Str so the encoder places them in .rodata.
@(private)
lower_abort :: proc(l: ^Lowerer, msg: ^checked.Expr, reason: Trap_Reason) {
	bytes: []u8
	if msg != nil && msg.kind == .String_Literal {
		bytes = msg.string_bytes
	} else {
		#partial switch reason {
		case .Panic:
			bytes = transmute([]u8)string("odinc: panic\n")
		case .Type_Assertion:
			bytes = transmute([]u8)string("odinc: type assertion failed\n")
		case:
			bytes = transmute([]u8)string("odinc: assertion failed\n")
		}
	}
	s := const_str(&l.b, types.CSTRING, bytes)
	start := u32(len(l.fn.operands))
	append(&l.fn.operands, s)
	_ = append_inst(&l.b, Inst{
		kind = .Trap,
		op = u8(reason),
		args_start = start,
		args_len = 1,
		size = i64(len(bytes)),
	})
}

// lower_assert_fail lowers a failed assertion like the direct emitter: a call
// to the runtime's `assert` (or the contextless variant) with a false
// condition, the message and the source location, so that
// context.assertion_failure_proc reports it - the test runner installs its own
// failure proc there, and a plain abort would exit the worker thread instead
// of handing the failure to the runner. Falls back to the abort trap when the
// runtime procedure is not part of the program.
@(private)
lower_assert_fail :: proc(l: ^Lowerer, msg, loc: ^checked.Expr) {
	pi := -1
	has_ctx_local := context_addr(l) != INVALID_VALUE
	if has_ctx_local {
		pi = find_proc_by_base(l, "assert")
	}
	if pi < 0 {
		pi = find_proc_by_base(l, "assert_contextless")
	}
	if pi < 0 {
		lower_abort(l, msg, .Assertion)
		return
	}
	callee := &l.program.procs[pi]
	args := make([dynamic]Value_ID, 0, 4)
	defer delete(args)
	cond_ty := types.BOOL
	msg_ty := types.STRING
	loc_ty := types.ID(types.INVALID)
	if callee.param_count > 0 { cond_ty = callee.locals[0].type }
	if callee.param_count > 1 { msg_ty = callee.locals[1].type }
	if callee.param_count > 2 { loc_ty = callee.locals[2].type }
	append(&args, const_int(&l.b, cond_ty, 0))
	if msg == nil {
		append(&args, const_str(&l.b, msg_ty, transmute([]u8)string("assertion failed")))
	} else if msg.kind == .String_Literal {
		append(&args, const_str(&l.b, msg_ty, msg.string_bytes))
	} else {
		m := lower_expr(l, msg)
		if l.failed {
			return
		}
		append(&args, m)
	}
	if loc != nil {
		loc_v := lower_caller_location(l, loc)
		if l.failed {
			return
		}
		append(&args, loc_v)
	} else if loc_ty != types.INVALID {
		size := i64(max(types.size_of(l.tt, loc_ty), 1))
		buf := append_inst(&l.b, Inst{
			kind = .Alloca,
			type = types.add_pointer(l.tt, loc_ty),
			size = (size + 7) &~ 7,
			align = i64(max(types.align_of(l.tt, loc_ty), 8)),
		})
		mem_zero(&l.b, buf, size)
		append(&args, buf)
	} else {
		lower_abort(l, nil, .Assertion)
		return
	}
	if has_ctx_local && callee.has_context {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_abort(l, nil, .Assertion)
			return
		}
		append(&args, ctx)
	}
	callee_v := proc_addr(&l.b, types.RAWPTR, pi)
	_ = call(&l.b, callee_v, args[:], types.INVALID)
	unreachable(&l.b)
}

// lower_caller_location builds the #caller_location value: a zeroed struct
// with the file (string), line (u32), column (u32) and procedure (string)
// fields filled from the checked expression.
@(private)
lower_caller_location :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	ty := e.type
	sz := (max(types.size_of(l.tt, ty), 1) + 7) &~ 7
	buf := append_inst(&l.b, Inst{
		kind = .Alloca,
		type = types.add_pointer(l.tt, ty),
		size = i64(sz),
		align = i64(max(types.align_of(l.tt, ty), 8)),
	})
	mem_zero(&l.b, buf, i64(sz))
	if types.kind_of(l.tt, ty) != .Struct {
		return buf
	}
	for field in types.struct_data(l.tt, ty).fields {
		ptr := field_ptr(&l.b, buf, field.offset, types.add_pointer(l.tt, field.type))
		if field.name == "file" || field.name == "file_path" {
			store(&l.b, ptr, const_str(&l.b, field.type, e.string_bytes))
		} else if field.name == "line" {
			v := e.int_value
			if e.is_branch_location {
				pos := e.pos
				if l.branch_pos_valid {
					pos = l.branch_pos
				}
				line, _ := checked.line_col_from_starts(l.pd.branch_line_starts, pos)
				v = u64(line)
			}
			store(&l.b, ptr, const_int(&l.b, field.type, v))
		} else if field.name == "column" {
			v := e.or_index
			if e.is_branch_location {
				pos := e.pos
				if l.branch_pos_valid {
					pos = l.branch_pos
				}
				_, col := checked.line_col_from_starts(l.pd.branch_line_starts, pos)
				v = col
			}
			store(&l.b, ptr, const_int(&l.b, field.type, u64(v)))
		} else if field.name == "procedure" {
			store(&l.b, ptr, const_str(&l.b, field.type, transmute([]u8)e.loc_proc))
		}
	}
	return buf
}

// lower_syscall lowers `syscall(number, args...)`: the number goes in rax and
// the arguments in the SysV syscall registers. Selection moves them through a
// parallel group and encodes one syscall; the result is the return word.
@(private)
lower_syscall :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if len(e.args) > 6 {
		lower_fail(l, "syscall with more than 6 arguments")
		return INVALID_VALUE
	}
	ret_type := e.type
	#partial switch value_class(l.tt, ret_type) {
	case .Int, .Float:
	case .Invalid:
		ret_type = types.INVALID
	case:
		lower_fail(l, "syscall result of unsupported type")
		return INVALID_VALUE
	}
	num := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	vals := make([]Value_ID, len(e.args) + 1)
	defer delete(vals)
	vals[0] = num
	for a, i in e.args {
		v := lower_expr(l, a)
		if l.failed {
			return INVALID_VALUE
		}
		if value_class(l.tt, a.type) == .Float || value_class(l.tt, a.type) == .Pair_Int || value_class(l.tt, a.type) == .Pair_Float {
			lower_fail(l, "syscall argument of unsupported type")
			return INVALID_VALUE
		}
		vals[i + 1] = v
	}
	start := u32(len(l.fn.operands))
	append(&l.fn.operands, ..vals)
	return append_inst(&l.b, Inst{kind = .Syscall, type = ret_type, args_start = start, args_len = u16(len(vals))})
}

// lower_lane_shuffle lowers a swizzle/shuffle lane by lane: every source is
// an address (memory objects already are; register vectors are materialized
// into a temp), every output lane is one lane-sized load from the selected
// source lane and a store into a fresh result object. Used when the 16-byte
// packed forms do not apply (wide vectors, single-lane swizzles).
@(private)
lower_lane_shuffle :: proc(l: ^Lowerer, e: ^checked.Expr, ty: types.ID, elem: types.ID, esize: int) -> Value_ID {
	if esize <= 0 || len(e.args) == 0 || len(e.indices) == 0 {
		lower_fail(l, "unsupported shuffle")
		return INVALID_VALUE
	}
	res_k := types.kind_of(l.tt, ty)
	if res_k != .Simd {
		// Single-lane swizzle (v.x picks one lane): a scalar lane load.
		if len(e.indices) != 1 {
			lower_fail(l, "unsupported shuffle")
			return INVALID_VALUE
		}
		selem, lanes := simd_elem(l, e.args[0].type)
		idx := e.indices[0]
		if selem == types.INVALID || idx < 0 || idx >= lanes || types.size_of(l.tt, selem) != esize {
			lower_fail(l, "unsupported shuffle")
			return INVALID_VALUE
		}
		x := shuffle_source_addr(l, e.args[0])
		if l.failed {
			return INVALID_VALUE
		}
		v := load(&l.b, field_ptr(&l.b, x, idx * esize, types.add_pointer(l.tt, selem)), selem)
		return coerce_value_type(l, v, e.type)
	}
	out_lanes := types.info_of(l.tt, ty).array_len
	if len(e.indices) != out_lanes {
		lower_fail(l, "unsupported shuffle")
		return INVALID_VALUE
	}
	sources := make([]Value_ID, len(e.args))
	defer delete(sources)
	src_lanes := 0
	for a, i in e.args {
		selem, lanes := simd_elem(l, a.type)
		if selem == types.INVALID || types.size_of(l.tt, selem) != esize || (i > 0 && lanes != src_lanes) {
			lower_fail(l, "shuffle of a non-vector operand")
			return INVALID_VALUE
		}
		src_lanes = lanes
		sources[i] = shuffle_source_addr(l, a)
		if l.failed {
			return INVALID_VALUE
		}
	}
	buf := alloca(&l.b, e.type)
	out_ptr := types.add_pointer(l.tt, elem)
	for idx, lane in e.indices {
		if idx < 0 || idx >= src_lanes * len(sources) {
			lower_fail(l, "shuffle lane out of range")
			return INVALID_VALUE
		}
		oi := idx / src_lanes
		sl := idx % src_lanes
		selem := types.elem_of(l.tt, resolve_distinct_type(l.tt, e.args[oi].type))
		v := load(&l.b, field_ptr(&l.b, sources[oi], sl * esize, types.add_pointer(l.tt, selem)), selem)
		v = coerce_value_type(l, v, elem)
		if l.failed {
			return INVALID_VALUE
		}
		store(&l.b, field_ptr(&l.b, buf, lane * esize, out_ptr), v)
	}
	if value_class(l.tt, e.type) == .Mem {
		return buf
	}
	// A register-class result (16-byte or narrower vector): load it back.
	return load(&l.b, buf, e.type)
}

// shuffle_source_addr returns the address of one shuffle source: a memory
// object is already an address, a register value is stored into a temp.
@(private)
shuffle_source_addr :: proc(l: ^Lowerer, a: ^checked.Expr) -> Value_ID {
	v := lower_expr(l, a)
	if l.failed {
		return INVALID_VALUE
	}
	return simd_value_addr(l, v, a.type)
}

// simd_value_addr returns an address holding `v`: a memory-class value already
// is one, a register-class value (16-byte vector, pair, scalar) is stored into
// a fresh temp object.
@(private)
simd_value_addr :: proc(l: ^Lowerer, v: Value_ID, type_id: types.ID) -> Value_ID {
	if value_class(l.tt, type_id) == .Mem {
		return v
	}
	tmp := alloca(&l.b, type_id)
	store(&l.b, tmp, v)
	return tmp
}

// lower_deinterleave_slot lowers result `slot` of `simd_deinterleave(x, n)`
// (e.or_index == n): output `slot` lane `j` is input lane `slot + j * n`, the
// direct emitter's emit_deinterleave_multi lane assignment. The operand is
// evaluated once per statement, snapshotted when it is a memory object, and
// its address cached (the multi_buffers discipline for spread calls), so a
// call operand runs exactly once however many slots the statement binds and
// no slot's store can clobber a later slot's source. Results are built lane
// by lane in a fresh
// object, like lower_lane_shuffle: a memory-class result returns the object
// address, a Vec128 result is loaded back.
@(private)
lower_deinterleave_slot :: proc(l: ^Lowerer, e: ^checked.Expr, slot: int, slot_type: types.ID) -> Value_ID {
	n := e.or_index
	elem, lanes := simd_elem(l, e.left.type)
	out_elem, out_lanes := simd_elem(l, slot_type)
	if elem == types.INVALID || out_elem == types.INVALID {
		lower_fail(l, "simd_deinterleave of unsupported type")
		return INVALID_VALUE
	}
	if n < 1 || lanes % n != 0 || out_lanes != lanes / n {
		lower_failf(l, "simd_deinterleave stride %d does not divide %d lanes", n, lanes)
		return INVALID_VALUE
	}
	if slot < 0 || slot >= n {
		lower_failf(l, "unsupported simd_deinterleave slot %d", slot)
		return INVALID_VALUE
	}
	esz_in := types.size_of(l.tt, elem)
	esz_out := types.size_of(l.tt, out_elem)
	if esz_in <= 0 || esz_out <= 0 {
		lower_fail(l, "simd_deinterleave of unsupported type")
		return INVALID_VALUE
	}
	src, cached := l.multi_buffers[e]
	if !cached {
		v := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		src = simd_value_addr(l, v, e.left.type)
		if value_class(l.tt, e.left.type) == .Mem {
			// Snapshot a wide operand: a later slot's store may overwrite
			// the operand's own storage through an alias, and the direct
			// emitter's result buffer holds every output before any
			// store lands.
			cpy := alloca(&l.b, e.left.type)
			blit(&l.b, cpy, src, i64(types.size_of(l.tt, e.left.type)))
			src = cpy
		}
		l.multi_buffers[e] = src
	}
	buf := alloca(&l.b, slot_type)
	in_ptr := types.add_pointer(l.tt, elem)
	out_ptr := types.add_pointer(l.tt, out_elem)
	for j in 0 ..< out_lanes {
		lv := load(&l.b, field_ptr(&l.b, src, (slot + j * n) * esz_in, in_ptr), elem)
		if elem != out_elem {
			lv = coerce_value_type(l, lv, out_elem)
			if l.failed {
				return INVALID_VALUE
			}
		}
		store(&l.b, field_ptr(&l.b, buf, j * esz_out, out_ptr), lv)
	}
	if value_class(l.tt, slot_type) == .Mem {
		return buf
	}
	return load(&l.b, buf, slot_type)
}

// lower_shuffle lowers a whole-vector shuffle (Swizzle or 2-source Shuffle).
// A 4-lane dword shuffle whose lanes all come from one operand becomes the
// pshufd form (Vec_Shuffle with an imm8); any other lane-granular shuffle
// becomes the general form (Vec_Shuffle with per-lane source indices), which
// the SSA backend expands through a pair of memory temps.
@(private)
lower_shuffle :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	ty := e.type
	for types.is_distinct(l.tt, ty) {
		ty = types.elem_of(l.tt, ty)
	}
	res_k := types.kind_of(l.tt, ty)
	elem := res_k == .Simd ? types.elem_of(l.tt, ty) : ty
	esize := types.size_of(l.tt, elem)
	// The packed forms are 16-byte Vec128 only: everything else (a wide
	// memory object, a register vector of another width, a single-lane
	// swizzle) lowers as a lane copy loop.
	lane_path := res_k != .Simd || value_class(l.tt, e.type) != .Vec128
	if !lane_path {
		for a in e.args {
			if value_class(l.tt, a.type) != .Vec128 {
				lane_path = true
				break
			}
		}
	}
	if lane_path && len(e.args) > 0 {
		return lower_lane_shuffle(l, e, ty, elem, esize)
	}
	if types.size_of(l.tt, e.type) != 16 || esize <= 0 || esize > 8 || 16 % esize != 0 ||
	   len(e.indices) != 16 / esize || len(e.args) == 0 {
		lower_fail(l, "unsupported shuffle")
		return INVALID_VALUE
	}
	for a in e.args {
		if value_class(l.tt, a.type) != .Vec128 {
			lower_fail(l, "shuffle of a non-vector operand")
			return INVALID_VALUE
		}
		aty := a.type
		for types.is_distinct(l.tt, aty) {
			aty = types.elem_of(l.tt, aty)
		}
		if types.size_of(l.tt, types.elem_of(l.tt, aty)) != esize {
			lower_fail(l, "shuffle between different lane sizes")
			return INVALID_VALUE
		}
	}
	lanes_a := 16 / esize
	// pshufd form: 4 dword lanes, all from one operand.
	if esize == 4 {
		src_op := -1
		imm := u8(0)
		uniform := true
		for idx, lane in e.indices {
			oi := 0
			src_lane := idx
			if e.kind == .Shuffle && idx >= lanes_a {
				oi = 1
				src_lane = idx - lanes_a
			}
			if src_op < 0 {
				src_op = oi
			} else if oi != src_op {
				uniform = false
				break
			}
			if src_lane < 0 || src_lane >= 4 {
				uniform = false
				break
			}
			imm |= u8(src_lane) << (2 * u8(lane))
		}
		if uniform && src_op >= 0 && src_op < len(e.args) {
			x := lower_expr(l, e.args[src_op])
			if l.failed {
				return INVALID_VALUE
			}
			// The operand may carry a distinct vector type; the pshufd form
			// is a lane permutation of one 16-byte value, so retype it to the
			// result's type first (a no-op move at machine level).
			x = coerce_operand(l, x, e.type)
			if l.failed {
				return INVALID_VALUE
			}
			return vec_shuffle(&l.b, e.type, x, imm)
		}
	}
	// General form: one source index per output lane over the concatenated
	// sources.
	max_lane := (16 / esize) * len(e.args)
	lane_src := make([]u8, len(e.indices), arena.allocator(&l.fn.arena))
	for idx, lane in e.indices {
		if idx < 0 || idx >= max_lane {
			lower_fail(l, "shuffle lane out of range")
			return INVALID_VALUE
		}
		lane_src[lane] = u8(idx)
	}
	sources := make([]Value_ID, len(e.args))
	defer delete(sources)
	for a, i in e.args {
		sources[i] = lower_expr(l, a)
		if l.failed {
			return INVALID_VALUE
		}
	}
	return vec_shuffle_general(&l.b, e.type, sources, lane_src, esize)
}

// lower_literal lowers a struct/array literal: a zeroed padded alloca with
// each given field/element stored (or blitted, for aggregate fields) at its
// offset; omitted entries stay zero. The result value is the alloca address.
@(private)
lower_literal :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	lit_ty := e.type
	if types.kind_of(l.tt, lit_ty) == .Pointer {
		lit_ty = types.elem_of(l.tt, lit_ty)
	}
	for types.is_distinct(l.tt, lit_ty) {
		lit_ty = types.elem_of(l.tt, lit_ty)
	}
	kind := types.kind_of(l.tt, lit_ty)
	if kind == .Any {
		// The builtin `any` is the 2-word header {data, id}: a positional
		// literal fills the words, a one-value literal boxes, an empty one is
		// the zero header.
		if len(e.args) == 0 {
			return zero_value(l, e.type)
		}
		if len(e.args) == 1 {
			return lower_box_any(l, e.type, e.args[0])
		}
		if len(e.args) == 2 {
			data := coerce_operand(l, lower_expr(l, e.args[0]), types.RAWPTR)
			if l.failed {
				return INVALID_VALUE
			}
			id := convert_value(l, lower_expr(l, e.args[1]), e.args[1].type, types.U64)
			if l.failed {
				return INVALID_VALUE
			}
			return make_pair(&l.b, e.type, data, id)
		}
		lower_fail(l, "any literal with more than two fields")
		return INVALID_VALUE
	}
	if kind == .Soa {
		return lower_soa_literal(l, e)
	}
	is_vec := value_class(l.tt, lit_ty) == .Vec128
	// A wide SIMD literal is a memory object like a matrix: its lanes are
	// stored into the alloca and the address is the value.
	if kind != .Struct && kind != .Array && kind != .Matrix && kind != .Simd {
		lower_failf(l, "literal of unsupported aggregate kind (%s, kind %v)", types.name_of(l.tt, e.type), kind)
		return INVALID_VALUE
	}
	size := types.size_of(l.tt, lit_ty)
	align := types.align_of(l.tt, lit_ty)
	buf := append_inst(&l.b, Inst{
		kind = .Alloca,
		type = types.add_pointer(l.tt, lit_ty),
		size = i64((size + 7) &~ 7),
		align = max(i64(align), 8),
	})
	if !lower_literal_into(l, e, buf) {
		mem_zero(&l.b, buf, i64((size + 7) &~ 7))
	}
	if l.failed {
		return INVALID_VALUE
	}
	if is_vec {
		// The lanes were stored into the object; the vector value is the
		// whole 16-byte load of it.
		return load(&l.b, buf, e.type)
	}
	return buf
}

// lower_literal_into fills the object `dst` - storage of the literal's own
// type - with the literal's fields or elements, zeroing it first. It handles
// plain struct/array/matrix/SIMD literals and recurses into nested aggregate
// literals so they initialize their field or element in place. `any` and #soa
// literals have their own value shapes: they return false untouched and the
// caller keeps the temporary path.
@(private)
lower_literal_into :: proc(l: ^Lowerer, e: ^checked.Expr, dst: Value_ID) -> bool {
	if l.failed {
		return false
	}
	lit_ty := e.type
	if types.kind_of(l.tt, lit_ty) == .Pointer {
		lit_ty = types.elem_of(l.tt, lit_ty)
	}
	for types.is_distinct(l.tt, lit_ty) {
		lit_ty = types.elem_of(l.tt, lit_ty)
	}
	kind := types.kind_of(l.tt, lit_ty)
	if kind != .Struct && kind != .Array && kind != .Matrix && kind != .Simd {
		return false
	}
	size := types.size_of(l.tt, lit_ty)
	// Zero exactly the object: `dst` may be an element or field of a larger
	// aggregate (an in-place nested literal), so a padded size would write
	// past this object into its neighbour.
	mem_zero(&l.b, dst, i64(size))
	if kind == .Struct {
		data := types.struct_data(l.tt, lit_ty)
		// Keyed literals evaluate in source order (arg_order), not field order.
		for oi_sl := 0; oi_sl < len(e.args); oi_sl += 1 {
			i := oi_sl
			if e.arg_order != nil {
				if oi_sl >= len(e.arg_order) {
					break
				}
				i = e.arg_order[oi_sl]
				if i < 0 || i >= len(e.args) {
					continue
				}
			}
			arg := e.args[i]
			if arg == nil {
				continue
			}
			if i >= len(data.fields) {
				lower_fail(l, "struct literal field out of range")
				return true
			}
			field := &data.fields[i]
			if field.bit_width > 0 {
				// A bit field member: merge into the backing storage instead of
				// overwriting the neighbouring fields. The storage width is the
				// bit_field container's, not the member's declared type.
				v := lower_expr(l, arg)
				if l.failed {
					return true
				}
				storage := bit_field_storage_type(l, lit_ty)
				bf_addr := field_ptr(&l.b, dst, field.offset, types.add_pointer(l.tt, storage))
				bit_field_insert(l, bf_addr, storage, int(field.bit_offset), int(field.bit_width), v)
				continue
			}
			field_dst := field_ptr(&l.b, dst, field.offset, types.add_pointer(l.tt, field.type))
			if value_class(l.tt, field.type) == .Mem {
				if (arg.kind == .Struct_Literal || arg.kind == .Array_Literal) && arg.type == field.type {
					if lower_literal_into(l, arg, field_dst) {
						continue
					}
					if l.failed {
						return true
					}
				}
				v := lower_expr(l, arg)
				if l.failed {
					return true
				}
				if value_class(l.tt, arg.type) != .Mem {
					lower_fail(l, "aggregate field from a non-address value")
					return true
				}
				blit(&l.b, field_dst, v, i64(types.size_of(l.tt, field.type)))
			} else {
				v := lower_expr(l, arg)
				if l.failed {
					return true
				}
				store(&l.b, field_dst, coerce_operand(l, v, field.type))
				if l.failed {
					return true
				}
			}
		}
	} else {
		elem := types.elem_of(l.tt, lit_ty)
		esize := types.size_of(l.tt, elem)
		// Sparse/keyed literals evaluate in source order (arg_order).
		for oi_al := 0; oi_al < len(e.args); oi_al += 1 {
			i := oi_al
			if e.arg_order != nil {
				if oi_al >= len(e.arg_order) {
					break
				}
				i = e.arg_order[oi_al]
				if i < 0 || i >= len(e.args) {
					continue
				}
			}
			arg := e.args[i]
			if arg == nil {
				continue
			}
			idx := const_int(&l.b, types.INT, u64(i))
			elem_dst := elem_ptr(&l.b, dst, idx, esize, 0, types.add_pointer(l.tt, elem))
			if value_class(l.tt, elem) == .Mem {
				if (arg.kind == .Struct_Literal || arg.kind == .Array_Literal) && arg.type == elem {
					if lower_literal_into(l, arg, elem_dst) {
						continue
					}
					if l.failed {
						return true
					}
				}
				v := lower_expr(l, arg)
				if l.failed {
					return true
				}
				if value_class(l.tt, arg.type) != .Mem {
					lower_fail(l, "aggregate element from a non-address value")
					return true
				}
				blit(&l.b, elem_dst, v, i64(esize))
			} else {
				v := lower_expr(l, arg)
				if l.failed {
					return true
				}
				store(&l.b, elem_dst, coerce_operand(l, v, elem))
				if l.failed {
					return true
				}
			}
		}
	}
	return true
}

// --- Matrices -------------------------------------------------------------
//
// A matrix is a memory-class aggregate: rows*cols scalar elements, stored
// column-major unless the type is #row_major. Checked-tree literals arrive in
// storage order, and every operation below is unrolled over the statically
// known dimensions.

@(private)
matrix_storage_index :: proc(info: ^types.Info, r, c: int) -> int {
	if info.mat_row_major {
		return r * info.mat_cols + c
	}
	return c * info.mat_rows + r
}

@(private)
matrix_elem_ptr :: proc(l: ^Lowerer, base: Value_ID, off: int, elem: types.ID) -> Value_ID {
	return field_ptr(&l.b, base, off, types.add_pointer(l.tt, elem))
}

@(private)
matrix_load :: proc(l: ^Lowerer, base: Value_ID, off: int, elem: types.ID) -> Value_ID {
	return load(&l.b, matrix_elem_ptr(l, base, off, elem), elem)
}

@(private)
matrix_store :: proc(l: ^Lowerer, base: Value_ID, off: int, elem: types.ID, v: Value_ID) {
	store(&l.b, matrix_elem_ptr(l, base, off, elem), v)
}

// matrix_bounds_check traps unless 0 <= idx < limit, like the direct
// emitter's matrix index checks.
@(private)
matrix_bounds_check :: proc(l: ^Lowerer, idx: Value_ID, limit: int) {
	if l.no_bounds_check {
		return
	}
	length := const_int(&l.b, types.INT, u64(limit))
	cond := icmp(&l.b, .Ult, types.BOOL, idx, length)
	ok_block := create_block(&l.b)
	trap_block := create_block(&l.b)
	cond_br(&l.b, cond, ok_block, trap_block)
	switch_block(&l.b, trap_block)
	trap(&l.b, .Bounds)
	switch_block(&l.b, ok_block)
	l.terminated = false
}

// lower_matrix_index_addr addresses m[i] (a column or row, depending on
// majorness) or m[i, j] (one scalar). The checked tree carries the second
// index in args.
@(private)
lower_matrix_index_addr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base := e.left
	base_ty := resolve_distinct_type(l.tt, base.type)
	is_ptr := types.kind_of(l.tt, base_ty) == .Pointer || types.kind_of(l.tt, base_ty) == .Multi_Pointer
	if is_ptr {
		base_ty = resolve_distinct_type(l.tt, types.elem_of(l.tt, base_ty))
	}
	info := types.info_of(l.tt, base_ty)
	base_addr: Value_ID
	if is_ptr {
		base_addr = lower_expr(l, base)
	} else if is_lvalue_kind(base.kind) {
		base_addr = lower_addr(l, base)
	} else {
		base_addr = lower_expr(l, base)
	}
	if l.failed {
		return INVALID_VALUE
	}
	elem := resolve_distinct_type(l.tt, info.elem)
	esize := types.size_of(l.tt, elem)
	first := lower_expr(l, e.right)
	if l.failed {
		return INVALID_VALUE
	}
	first_i := convert_value(l, first, e.right.type, types.INT)
	if l.failed {
		return INVALID_VALUE
	}
	if len(e.args) > 0 {
		matrix_bounds_check(l, first_i, info.mat_rows)
		if l.failed {
			return INVALID_VALUE
		}
		second := lower_expr(l, e.args[0])
		if l.failed {
			return INVALID_VALUE
		}
		second_i := convert_value(l, second, e.args[0].type, types.INT)
		if l.failed {
			return INVALID_VALUE
		}
		matrix_bounds_check(l, second_i, info.mat_cols)
		if l.failed {
			return INVALID_VALUE
		}
		idx: Value_ID
		if info.mat_row_major {
			idx = binary(&l.b, .Mul, types.INT, first_i, const_int(&l.b, types.INT, u64(info.mat_cols)))
			idx = binary(&l.b, .Add, types.INT, idx, second_i)
		} else {
			idx = binary(&l.b, .Mul, types.INT, second_i, const_int(&l.b, types.INT, u64(info.mat_rows)))
			idx = binary(&l.b, .Add, types.INT, idx, first_i)
		}
		return elem_ptr(&l.b, base_addr, idx, esize, 0, types.add_pointer(l.tt, e.type))
	}
	limit := info.mat_rows if info.mat_row_major else info.mat_cols
	matrix_bounds_check(l, first_i, limit)
	if l.failed {
		return INVALID_VALUE
	}
	stride := (info.mat_cols if info.mat_row_major else info.mat_rows) * esize
	return elem_ptr(&l.b, base_addr, first_i, stride, 0, types.add_pointer(l.tt, e.type))
}

// matrix_complex64_op applies one scalar operator to two 8-byte complex lanes
// (complex64 f32 halves, complex128 f64 pairs), mirroring the direct
// emitter's elementwise sequences: add/sub are component-wise, mul is the
// full complex product in its operand order (im = a_re*b_im + a_im*b_re).
@(private)
matrix_complex64_op :: proc(l: ^Lowerer, op: checked.Binary_Op, elem: types.ID, a, b: Value_ID) -> Value_ID {
	celem := types.elem_of(l.tt, resolve_distinct_type(l.tt, elem))
	are := complex_component(l, a, elem, 0)
	aim := complex_component(l, a, elem, 1)
	bre := complex_component(l, b, elem, 0)
	bim := complex_component(l, b, elem, 1)
	#partial switch op {
	case .Add, .Sub:
		word := op == .Add ? Inst_Kind.FAdd : Inst_Kind.FSub
		re := complex_component_op(l, word, celem, are, bre)
		im := complex_component_op(l, word, celem, aim, bim)
		return complex_pack(l, elem, re, im)
	case .Mul:
		p1 := complex_component_op(l, .FMul, celem, are, bre)
		p2 := complex_component_op(l, .FMul, celem, aim, bim)
		re := complex_component_op(l, .FSub, celem, p1, p2)
		p3 := complex_component_op(l, .FMul, celem, are, bim)
		p4 := complex_component_op(l, .FMul, celem, aim, bre)
		im := complex_component_op(l, .FAdd, celem, p3, p4)
		return complex_pack(l, elem, re, im)
	case:
		lower_failf(l, "unsupported matrix complex operator: %s", op)
		return INVALID_VALUE
	}
}

// matrix_complex64_matmul_step accumulates one product into a complex lane
// exactly like the direct emitter's matmul: acc = acc + prod per component
// (the accumulator is the first addend), and the imaginary product is
// (a_im*b_re) + (a_re*b_im) - the operand order there differs from the
// elementwise product above.
@(private)
matrix_complex64_matmul_step :: proc(l: ^Lowerer, elem: types.ID, a, b: Value_ID, acc_re, acc_im: Value_ID) -> (re, im: Value_ID) {
	celem := types.elem_of(l.tt, resolve_distinct_type(l.tt, elem))
	are := complex_component(l, a, elem, 0)
	aim := complex_component(l, a, elem, 1)
	bre := complex_component(l, b, elem, 0)
	bim := complex_component(l, b, elem, 1)
	p1 := complex_component_op(l, .FMul, celem, are, bre)
	p2 := complex_component_op(l, .FMul, celem, aim, bim)
	re_prod := complex_component_op(l, .FSub, celem, p1, p2)
	p3 := complex_component_op(l, .FMul, celem, are, bim)
	p4 := complex_component_op(l, .FMul, celem, aim, bre)
	im_prod := complex_component_op(l, .FAdd, celem, p4, p3)
	return complex_component_op(l, .FAdd, celem, acc_re, re_prod),
	       complex_component_op(l, .FAdd, celem, acc_im, im_prod)
}

// matrix_element_op applies one scalar operator to two matrix elements.
@(private)
matrix_element_op :: proc(l: ^Lowerer, op: checked.Binary_Op, elem: types.ID, a, b: Value_ID) -> Value_ID {
	if is_complex32_type(l.tt, elem) {
		// complex32 lanes are packed f16 halves: add/sub/mul run the same
		// per-part widen/op/narrow sequence as scalar complex32 (M8.164),
		// which is what the direct emitter's matrix helpers do (M8.173).
		#partial switch op {
		case .Add, .Sub, .Mul:
			return lower_complex32_binary(l, op, elem, elem, a, b)
		case:
			lower_failf(l, "unsupported matrix complex32 operator: %s", op)
			return INVALID_VALUE
		}
	}
	ek := types.kind_of(l.tt, elem)
	if ek == .Complex64 || ek == .Complex128 {
		// 8-byte complex lanes (M8.176): elementwise add/sub/mul mirror the
		// direct emitter's per-component sequences (complex32 is above).
		return matrix_complex64_op(l, op, elem, a, b)
	}
	if is_float_scalar(ek) {
		kind: Inst_Kind
		#partial switch op {
		case .Add: kind = .FAdd
		case .Sub: kind = .FSub
		case .Mul: kind = .FMul
		case:
			lower_failf(l, "unsupported matrix float operator: %s", op)
			return INVALID_VALUE
		}
		return binary(&l.b, kind, elem, a, b)
	}
	if is_int_rep(l.tt, elem) && types.size_of(l.tt, elem) <= 8 {
		if ek == .F16 {
			// A half is a raw 16-bit pattern: integer arithmetic on it would
			// compute on the bit pattern, so leave halves to the direct
			// emitter.
			lower_failf(l, "matrix operation on f16 elements")
			return INVALID_VALUE
		}
		kind: Inst_Kind
		#partial switch op {
		case .Add: kind = .Add
		case .Sub: kind = .Sub
		case .Mul: kind = .Mul
		case:
			lower_failf(l, "unsupported matrix integer operator: %s", op)
			return INVALID_VALUE
		}
		return binary(&l.b, kind, elem, a, b)
	}
	lower_failf(l, "matrix operation on unsupported element type %s", types.name_of(l.tt, elem))
	return INVALID_VALUE
}

// matrix_scalar_literal reports whether a matrix scalar operand is an untyped
// numeric literal (possibly wrapped in conversions), which the reference
// checker turns into a diagonal matrix: `M * 2` is a diagonal-matrix product,
// not an elementwise scalar multiply.
@(private)
matrix_scalar_literal :: proc(e: ^checked.Expr) -> bool {
	sc := e
	for sc != nil && sc.kind == .Conversion && sc.left != nil {
		sc = sc.left
	}
	if sc == nil {
		return false
	}
	return sc.kind == .Int_Literal || sc.kind == .Float_Literal
}

// lower_matrix_binary lowers matrix arithmetic: matrix (op) matrix,
// matrix (op) vector, and matrix (op) scalar. lty/rty/oty are the operand and
// result types; x/y are the lowered operands (addresses for aggregates).
// scalar_expr is the scalar operand's checked expression for a matrix (op)
// scalar product (nil when unknown): an untyped literal there means a
// diagonal-matrix product.
@(private)
lower_matrix_binary :: proc(l: ^Lowerer, op: checked.Binary_Op, lty, rty, oty: types.ID, x, y: Value_ID, scalar_expr: ^checked.Expr = nil) -> Value_ID {
	lt := resolve_distinct_type(l.tt, lty)
	rt := resolve_distinct_type(l.tt, rty)
	ot := resolve_distinct_type(l.tt, oty)
	lk := types.kind_of(l.tt, lt)
	rk := types.kind_of(l.tt, rt)
	linfo := types.info_of(l.tt, lt)
	rinfo := types.info_of(l.tt, rt)
	oinfo := types.info_of(l.tt, ot)
	elem: types.ID = linfo.elem if lk == .Matrix else rinfo.elem
	elem = resolve_distinct_type(l.tt, elem)
	ek := types.kind_of(l.tt, elem)
	is_c32 := is_complex32_type(l.tt, elem)
	// 8-byte complex lanes (complex64/128): the direct emitter routes them
	// through its per-component float sequences (M8.176).
	is_cplx64 := !is_c32 && (ek == .Complex64 || ek == .Complex128)
	if !is_float_scalar(ek) && !(is_int_rep(l.tt, elem) && types.size_of(l.tt, elem) <= 8) && !is_c32 && !is_cplx64 {
		lower_failf(l, "matrix operation on unsupported element type %s", types.name_of(l.tt, elem))
		return INVALID_VALUE
	}
	esize := types.size_of(l.tt, elem)
	scalar_right := lk == .Matrix && rk != .Matrix && rk != .Array
	scalar_left := rk == .Matrix && lk != .Matrix && lk != .Array
	if scalar_right || scalar_left {
		if op != .Add && op != .Sub && op != .Mul {
			lower_failf(l, "unsupported matrix scalar operator: %s", op)
			return INVALID_VALUE
		}
		sv: Value_ID
		if scalar_left {
			sv = convert_value(l, x, lty, elem)
		} else {
			sv = convert_value(l, y, rty, elem)
		}
		if l.failed {
			return INVALID_VALUE
		}
		mb := y if scalar_left else x
		if is_c32 && op == .Mul && matrix_scalar_literal(scalar_expr) {
			// An untyped literal scalar initializes a diagonal matrix in the
			// reference checker, so this is a diagonal-matrix product: each
			// result element accumulates over k with the off-diagonal terms
			// zero, exactly like the direct emitter (M8.173).
			return lower_matrix_c32_diagonal_mul(l, mb, sv, oty, elem, linfo, rinfo, oinfo, esize, scalar_left)
		}
		osize := types.size_of(l.tt, oty)
		buf := alloca(&l.b, oty)
		for off := 0; off < osize; off += esize {
			mv := matrix_load(l, mb, off, elem)
			a, b := mv, sv
			if scalar_left {
				a, b = sv, mv
			}
			if is_cplx64 && op == .Mul {
				// The direct emitter's 8-byte complex scalar product always
				// reads the matrix lane as the first operand, whichever side
				// the scalar is written on (unlike Add/Sub).
				a, b = mv, sv
			}
			v := matrix_element_op(l, op, elem, a, b)
			if l.failed {
				return INVALID_VALUE
			}
			matrix_store(l, buf, off, elem, v)
		}
		return buf
	}
	if op == .Mul {
		// Matrix product: matrix*matrix, matrix*vector, vector*matrix.
		rows, cols, inner: int
		left_mat := lk == .Matrix
		right_mat := rk == .Matrix
		if left_mat && right_mat {
			rows = linfo.mat_rows
			cols = rinfo.mat_cols
			inner = linfo.mat_cols
		} else if left_mat {
			rows = linfo.mat_rows
			cols = 1
			inner = linfo.mat_cols
		} else if right_mat {
			rows = 1
			cols = rinfo.mat_cols
			inner = rinfo.mat_rows
		} else {
			lower_failf(l, "matrix product of unsupported types (%s, %s)", types.name_of(l.tt, lty), types.name_of(l.tt, rty))
			return INVALID_VALUE
		}
		buf := alloca(&l.b, oty)
		// The reference's SIMD matrix product reduces each dot product
		// pairwise instead of left to right; match it for the float element
		// kinds it applies to (f16 and complex are never SIMD-able on amd64).
		use_pairwise := false
		if !is_cplx64 && !is_c32 && types.is_float(l.tt, elem) {
			simd_operand: types.ID = lty
			if !left_mat { simd_operand = rty }
			use_pairwise = types.matrix_is_simdable(l.tt, simd_operand, left_mat && right_mat)
		}
		prods := make([]Value_ID, inner)
		defer delete(prods)
		for r in 0 ..< rows {
			for c in 0 ..< cols {
				ooff := 0
				if left_mat && right_mat {
					ooff = matrix_storage_index(oinfo, r, c) * esize
				} else if left_mat {
					ooff = r * esize
				} else {
					ooff = c * esize
				}
				acc := zero_value(l, elem)
				acc_re, acc_im: Value_ID
				if is_cplx64 {
					// 8-byte complex lanes accumulate component-wise like the
					// direct emitter (acc = acc + prod, imag product order
					// (a_im*b_re) + (a_re*b_im)); the packed round trip it
					// does through the result buffer is exact bit movement.
					celem := types.elem_of(l.tt, resolve_distinct_type(l.tt, elem))
					acc_re = const_float(&l.b, celem, 0)
					acc_im = const_float(&l.b, celem, 0)
				}
				for k in 0 ..< inner {
					aoff := left_mat ? matrix_storage_index(linfo, r, k) * esize : k * esize
					boff := right_mat ? matrix_storage_index(rinfo, k, c) * esize : k * esize
					a := matrix_load(l, x, aoff, elem)
					b := matrix_load(l, y, boff, elem)
					if is_cplx64 {
						acc_re, acc_im = matrix_complex64_matmul_step(l, elem, a, b, acc_re, acc_im)
						if l.failed {
							return INVALID_VALUE
						}
						continue
					}
					prod := matrix_element_op(l, .Mul, elem, a, b)
					if l.failed {
						return INVALID_VALUE
					}
					if use_pairwise {
						prods[k] = prod
						continue
					}
					if is_c32 {
						// complex32 accumulation is prod + acc: the product is
						// the first addend, which decides the NaN payload
						// when both are NaN (the direct emitter's order).
						acc = matrix_element_op(l, .Add, elem, prod, acc)
					} else {
						acc = matrix_element_op(l, .Add, elem, acc, prod)
					}
					if l.failed {
						return INVALID_VALUE
					}
				}
				if use_pairwise {
					// Pairwise tree, mirroring
					// llvm_vector_mul_pairwise_reduce_add: t[j] = t[2j] +
					// t[2j+1], an odd tail moves down, until one value is
					// left.
					kk := inner
					for kk > 1 {
						half := kk / 2
						for jj in 0 ..< half {
							prods[jj] = matrix_element_op(l, .Add, elem, prods[2 * jj], prods[2 * jj + 1])
							if l.failed {
								return INVALID_VALUE
							}
						}
						if kk % 2 == 1 {
							prods[half] = prods[kk - 1]
						}
						kk = (kk + 1) / 2
					}
					acc = prods[0] if inner > 0 else acc
				}
				if is_cplx64 {
					acc = complex_pack(l, elem, acc_re, acc_im)
				}
				matrix_store(l, buf, ooff, elem, acc)
			}
		}
		return buf
	}
	if op == .Add || op == .Sub {
		if lt != rt || types.kind_of(l.tt, ot) != .Matrix {
			lower_failf(l, "matrix elementwise operation on differing types (%s, %s)", types.name_of(l.tt, lty), types.name_of(l.tt, rty))
			return INVALID_VALUE
		}
		osize := types.size_of(l.tt, oty)
		buf := alloca(&l.b, oty)
		for off := 0; off < osize; off += esize {
			a := matrix_load(l, x, off, elem)
			b := matrix_load(l, y, off, elem)
			v := matrix_element_op(l, op, elem, a, b)
			if l.failed {
				return INVALID_VALUE
			}
			matrix_store(l, buf, off, elem, v)
		}
		return buf
	}
	lower_failf(l, "unsupported matrix binary operator: %s", op)
	return INVALID_VALUE
}

// lower_matrix_c32_diagonal_mul mirrors the direct emitter's diagonal-matrix
// product: an untyped literal scalar initializes a diagonal matrix, so every
// result element accumulates M[r,k] * (k == c ? s : 0) (right scalar) or
// (k == r ? s : 0) * M[k,c] (left scalar) over k, each complex32 product and
// sum rounded to f16 like the scalar operations (M8.173). The reference walks
// a square matrix; sema admits scalar products on square matrices only.
@(private)
lower_matrix_c32_diagonal_mul :: proc(l: ^Lowerer, mb, sv: Value_ID, oty, elem: types.ID, linfo, rinfo, oinfo: ^types.Info, esize: int, scalar_left: bool) -> Value_ID {
	zero := zero_value(l, elem)
	buf := alloca(&l.b, oty)
	nn := rinfo.mat_rows if scalar_left else linfo.mat_rows
	for r in 0 ..< nn {
		for c in 0 ..< nn {
			ooff := matrix_storage_index(oinfo, r, c) * esize
			acc := zero
			for k in 0 ..< nn {
				a, b: Value_ID
				if scalar_left {
					a = k == r ? sv : zero
					b = matrix_load(l, mb, matrix_storage_index(rinfo, k, c) * esize, elem)
				} else {
					a = matrix_load(l, mb, matrix_storage_index(linfo, r, k) * esize, elem)
					b = k == c ? sv : zero
				}
				prod := matrix_element_op(l, .Mul, elem, a, b)
				if l.failed {
					return INVALID_VALUE
				}
				acc = matrix_element_op(l, .Add, elem, prod, acc)
				if l.failed {
					return INVALID_VALUE
				}
			}
			matrix_store(l, buf, ooff, elem, acc)
		}
	}
	return buf
}

// flip_component_sign flips the sign bit of one f32/f64 component (the
// aggregate conjugate's operation on an imaginary part).
@(private)
flip_component_sign :: proc(l: ^Lowerer, elem: types.ID, v: Value_ID) -> Value_ID {
	sz := types.size_of(l.tt, elem)
	wty: types.ID = sz == 8 ? types.U64 : types.U32
	mask := sz == 8 ? u64(0x8000_0000_0000_0000) : u64(0x8000_0000)
	bits := convert(&l.b, .Bitcast, wty, v)
	flipped := binary(&l.b, .Xor, wty, bits, const_int(&l.b, wty, mask))
	return convert(&l.b, .Bitcast, elem, flipped)
}

// lower_matrix_conj conjugates every complex lane of a matrix: the
// imaginary part's sign bit is flipped, exactly like the reference's
// aggregate conjugate (NaN payloads and signed zeros ride along
// unchanged). Quaternion lanes keep their existing decline.
@(private)
lower_matrix_conj :: proc(l: ^Lowerer, ty: types.ID, x: Value_ID) -> Value_ID {
	bt := resolve_distinct_type(l.tt, ty)
	info := types.info_of(l.tt, bt)
	elem := resolve_distinct_type(l.tt, info.elem)
	esize := types.size_of(l.tt, elem)
	osize := types.size_of(l.tt, ty)
	buf := alloca(&l.b, ty)
	if is_complex32_type(l.tt, elem) {
		half := types.elem_of(l.tt, resolve_distinct_type(l.tt, elem))
		for off := 0; off < osize; off += esize {
			v := matrix_load(l, x, off, elem)
			re := complex_component(l, v, elem, 0)
			im := f16_flip_sign(l, half, complex_component(l, v, elem, 1))
			matrix_store(l, buf, off, elem, complex_pack(l, elem, re, im))
		}
		return buf
	}
	ek := types.kind_of(l.tt, elem)
	if ek == .Complex64 || ek == .Complex128 {
		// 8-byte complex lanes (M8.176): the same imaginary sign flip at the
		// f32/f64 component width.
		celem := types.elem_of(l.tt, elem)
		for off := 0; off < osize; off += esize {
			v := matrix_load(l, x, off, elem)
			re := complex_component(l, v, elem, 0)
			im := flip_component_sign(l, celem, complex_component(l, v, elem, 1))
			matrix_store(l, buf, off, elem, complex_pack(l, elem, re, im))
		}
		return buf
	}
	lower_failf(l, "conjugate of matrix with unsupported element type %s", types.name_of(l.tt, elem))
	return INVALID_VALUE
}

// lower_complex_neg negates a complex64/128 value as 0 - a per component: the
// reference's aggregate (matrix lane) negation. Unlike a sign flip this turns
// -0 into +0 and quiets signaling NaNs, exactly like the two SSE subtractions
// the reference emits.
@(private)
lower_complex_neg :: proc(l: ^Lowerer, ty: types.ID, v: Value_ID) -> Value_ID {
	elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, ty))
	zero := const_float(&l.b, elem, 0)
	re := complex_component_op(l, .FSub, elem, zero, complex_component(l, v, ty, 0))
	im := complex_component_op(l, .FSub, elem, zero, complex_component(l, v, ty, 1))
	if l.failed {
		return INVALID_VALUE
	}
	return complex_pack(l, ty, re, im)
}

// lower_matrix_neg negates every element of a matrix.
@(private)
lower_matrix_neg :: proc(l: ^Lowerer, ty: types.ID, x: Value_ID) -> Value_ID {
	bt := resolve_distinct_type(l.tt, ty)
	info := types.info_of(l.tt, bt)
	elem := resolve_distinct_type(l.tt, info.elem)
	ek := types.kind_of(l.tt, elem)
	esize := types.size_of(l.tt, elem)
	osize := types.size_of(l.tt, ty)
	buf := alloca(&l.b, ty)
	if is_complex32_type(l.tt, elem) {
		// The reference negates complex32 matrix lanes as 0 - a per f16 part
		// (not a sign flip): signed zeros become +0 and signaling NaNs quiet,
		// one f32 op and one narrowing each (M8.173).
		zero := zero_value(l, elem)
		for off := 0; off < osize; off += esize {
			v := matrix_load(l, x, off, elem)
			nv := lower_complex32_binary(l, .Sub, elem, elem, zero, v)
			if l.failed {
				return INVALID_VALUE
			}
			matrix_store(l, buf, off, elem, nv)
		}
		return buf
	}
	if ek == .Complex64 || ek == .Complex128 {
		// 8-byte complex lanes (M8.184): the reference negates matrix lanes as
		// 0 - a per component (signed zeros become +0, signaling NaNs quiet),
		// not by sign flips like a scalar or an array element; the direct
		// emitter was fixed to the same sequence.
		for off := 0; off < osize; off += esize {
			v := matrix_load(l, x, off, elem)
			nv := lower_complex_neg(l, elem, v)
			if l.failed {
				return INVALID_VALUE
			}
			matrix_store(l, buf, off, elem, nv)
		}
		return buf
	}
	for off := 0; off < osize; off += esize {
		v := matrix_load(l, x, off, elem)
		nv: Value_ID
		if ek == .F16 {
			// Halves negate as 0 - a like the other float lanes: the
			// reference turns matrix negation into element-wise subtraction
			// from zero, so +0 stays +0 and a signaling NaN quiets (M8.184
			// follow-up). An array or #simd half instead flips its sign bit.
			nv = lower_f16_binary(l, .Sub, elem, elem, zero_value(l, elem), v)
		} else if is_float_scalar(ek) {
			// f32/f64 matrix lanes are also 0 - a, not FNeg: FNeg would keep
			// +0 as -0 and leave a signaling NaN signaling.
			nv = binary(&l.b, .FSub, elem, zero_value(l, elem), v)
		} else if is_int_rep(l.tt, elem) && esize <= 8 && ek != .F16 {
			nv = binary(&l.b, .Sub, elem, zero_value(l, elem), v)
		} else {
			lower_failf(l, "negation of matrix with unsupported element type %s", types.name_of(l.tt, elem))
			return INVALID_VALUE
		}
		matrix_store(l, buf, off, elem, nv)
	}
	return buf
}

// lower_matrix_transpose lowers the `transpose` intrinsic on a matrix.
@(private)
lower_matrix_transpose :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	src := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	st := resolve_distinct_type(l.tt, e.left.type)
	if types.kind_of(l.tt, st) != .Matrix {
		lower_failf(l, "transpose of unsupported type %s", types.name_of(l.tt, e.left.type))
		return INVALID_VALUE
	}
	sinfo := types.info_of(l.tt, st)
	ot := resolve_distinct_type(l.tt, e.type)
	oinfo := types.info_of(l.tt, ot)
	elem := resolve_distinct_type(l.tt, sinfo.elem)
	esize := types.size_of(l.tt, elem)
	buf := alloca(&l.b, e.type)
	for r in 0 ..< sinfo.mat_rows {
		for c in 0 ..< sinfo.mat_cols {
			v := matrix_load(l, src, matrix_storage_index(sinfo, r, c) * esize, elem)
			matrix_store(l, buf, matrix_storage_index(oinfo, c, r) * esize, elem, v)
		}
	}
	return buf
}

// lower_matrix_hadamard lowers the `hadamard_product` intrinsic: element-wise
// multiplication of two same-typed matrices.
@(private)
lower_matrix_hadamard :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	x := lower_expr(l, e.left)
	y := lower_expr(l, e.right)
	if l.failed {
		return INVALID_VALUE
	}
	ty := resolve_distinct_type(l.tt, e.type)
	if types.kind_of(l.tt, ty) != .Matrix {
		lower_failf(l, "hadamard product of unsupported type %s", types.name_of(l.tt, e.type))
		return INVALID_VALUE
	}
	if types.size_of(l.tt, e.left.type) != types.size_of(l.tt, e.right.type) {
		lower_fail(l, "hadamard product of differing matrix sizes")
		return INVALID_VALUE
	}
	info := types.info_of(l.tt, ty)
	elem := resolve_distinct_type(l.tt, info.elem)
	esize := types.size_of(l.tt, elem)
	osize := types.size_of(l.tt, e.type)
	buf := alloca(&l.b, e.type)
	for off := 0; off < osize; off += esize {
		a := matrix_load(l, x, off, elem)
		b := matrix_load(l, y, off, elem)
		v := matrix_element_op(l, .Mul, elem, a, b)
		if l.failed {
			return INVALID_VALUE
		}
		matrix_store(l, buf, off, elem, v)
	}
	return buf
}

// lower_matrix_outer lowers the `outer_product` intrinsic: [N]T x [M]T to a
// matrix[N, M]T with out[r, c] = a[r] * b[c].
@(private)
lower_matrix_outer :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if len(e.args) != 2 {
		lower_fail(l, "outer product with wrong argument count")
		return INVALID_VALUE
	}
	x := lower_expr(l, e.args[0])
	y := lower_expr(l, e.args[1])
	if l.failed {
		return INVALID_VALUE
	}
	ot := resolve_distinct_type(l.tt, e.type)
	if types.kind_of(l.tt, ot) != .Matrix {
		lower_failf(l, "outer product of unsupported type %s", types.name_of(l.tt, e.type))
		return INVALID_VALUE
	}
	oinfo := types.info_of(l.tt, ot)
	elem := resolve_distinct_type(l.tt, oinfo.elem)
	esize := types.size_of(l.tt, elem)
	buf := alloca(&l.b, e.type)
	for r in 0 ..< oinfo.mat_rows {
		av := matrix_load(l, x, r * esize, elem)
		for c in 0 ..< oinfo.mat_cols {
			bv := matrix_load(l, y, c * esize, elem)
			v := matrix_element_op(l, .Mul, elem, av, bv)
			if l.failed {
				return INVALID_VALUE
			}
			matrix_store(l, buf, matrix_storage_index(oinfo, r, c) * esize, elem, v)
		}
	}
	return buf
}

// lower_slice_expr lowers `s[lo:hi]` for string, slice and array values: bounds
// check lo <= hi <= len (unsigned, so negative bounds trap), then
// {data + lo*stride, hi - lo}. An array's data is its address and its length is
// the fixed array length.
@(private)
lower_slice_expr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base_ty := e.left.type
	for types.is_distinct(l.tt, base_ty) {
		base_ty = types.elem_of(l.tt, base_ty)
	}
	if soa_id_sl, _ := soa_type_of(l.tt, e.left.type); soa_id_sl != types.INVALID {
		return lower_soa_slice_expr(l, e, soa_id_sl)
	}
	base_kind := types.kind_of(l.tt, base_ty)
	is_array := base_kind == .Array || (base_kind == .Pointer && types.kind_of(l.tt, types.elem_of(l.tt, base_ty)) == .Array)
	is_mp := base_kind == .Multi_Pointer
	// A rawptr base is the shape odinc's sema produces for slicing an
	// `intrinsics.alloca(...)` result (the intrinsic is typed rawptr): the
	// direct emitter treats it as a pointer with an unknown length and takes
	// the stride from the result slice's element type.
	is_rawptr := base_kind == .Rawptr
	if base_kind != .String && base_kind != .Slice && base_kind != .Dynamic && !is_array && !is_mp && !is_rawptr {
		lower_failf(l, "slice of unsupported type")
		return INVALID_VALUE
	}
	if is_mp && e.high == nil && types.kind_of(l.tt, e.type) != .Slice && types.kind_of(l.tt, e.type) != .Dynamic {
		// p[lo:] of a multi-pointer stays a pointer (no length is known).
		base := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		low := const_int(&l.b, types.INT, 0)
		if e.low != nil {
			low = lower_expr(l, e.low)
			if l.failed {
				return INVALID_VALUE
			}
			low = convert_value(l, low, e.low.type, types.INT)
			if l.failed {
				return INVALID_VALUE
			}
		}
		stride := types.size_of(l.tt, types.elem_of(l.tt, base_ty))
		ptr_ty := types.add_pointer(l.tt, types.elem_of(l.tt, base_ty))
		v := elem_ptr(&l.b, base, low, stride, 0, ptr_ty)
		if e.type != ptr_ty {
			// The result type is a multi-pointer/rawptr: same word.
			return convert(&l.b, .Bitcast, e.type, v)
		}
		return v
	}
	data: Value_ID
	length: Value_ID
	if is_mp {
		// No length is known: the high-bound check uses the pointer's maximum
		// representable length, like the direct emitter.
		data = lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		length = const_int(&l.b, types.INT, 0x7fff_ffff_ffff_ffff)
	} else if base_kind == .Dynamic {
		hdr := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		elem := types.elem_of(l.tt, base_ty)
		ep := types.add_pointer(l.tt, elem)
		if types.info_of(l.tt, base_ty).is_fixed_cap {
			data = as_type(l, field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, ep)), ep)
			len_off := types.fixed_cap_len_offset(l.tt, elem, types.info_of(l.tt, base_ty).array_len)
			len_ptr := field_ptr(&l.b, hdr, len_off, types.add_pointer(l.tt, types.INT))
			length = load(&l.b, len_ptr, types.INT)
		} else {
			// A heap dynamic array header is {data, len, cap}.
			data_ptr := field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, ep))
			data = load(&l.b, data_ptr, ep)
			len_ptr := field_ptr(&l.b, hdr, 8, types.add_pointer(l.tt, types.INT))
			length = load(&l.b, len_ptr, types.INT)
		}
	} else if is_rawptr {
		// No length is known: like the direct emitter's rawptr arm, the
		// high-bound check uses the maximum representable length.
		data = lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		length = const_int(&l.b, types.INT, 0x7fff_ffff_ffff_ffff)
	} else if is_array {
		array_ty := base_kind == .Array ? base_ty : types.elem_of(l.tt, base_ty)
		base_addr := base_kind == .Array ? lower_addr(l, e.left) : lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		data = base_addr
		length = const_int(&l.b, types.INT, u64(types.info_of(l.tt, array_ty).array_len))
	} else {
		base := lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
		length = pair_hi(&l.b, types.INT, base)
		elem := types.elem_of(l.tt, base_ty)
		data = pair_lo(&l.b, types.add_pointer(l.tt, elem), base)
	}
	low := const_int(&l.b, types.INT, 0)
	if e.low != nil {
		low = lower_expr(l, e.low)
		if l.failed {
			return INVALID_VALUE
		}
		low = convert_value(l, low, e.low.type, types.INT)
		if l.failed {
			return INVALID_VALUE
		}
	}
	high := length
	if e.high != nil {
		high = lower_expr(l, e.high)
		if l.failed {
			return INVALID_VALUE
		}
		high = convert_value(l, high, e.high.type, types.INT)
		if l.failed {
			return INVALID_VALUE
		}
	}
	if !l.no_bounds_check {
		low_ok := icmp(&l.b, .Ule, types.BOOL, low, high)
		high_ok := icmp(&l.b, .Ule, types.BOOL, high, length)
		ok := binary(&l.b, .And, types.BOOL, low_ok, high_ok)
		ok_block := create_block(&l.b)
		trap_block := create_block(&l.b)
		cond_br(&l.b, ok, ok_block, trap_block)
		switch_block(&l.b, trap_block)
		trap(&l.b, .Bounds)
		switch_block(&l.b, ok_block)
		l.terminated = false
	}
	elem := types.elem_of(l.tt, base_ty)
	if is_rawptr {
		// rawptr carries no element type: the stride comes from the result
		// slice's element, like the direct emitter's rawptr arm.
		elem = types.elem_of(l.tt, e.type)
		if elem == types.INVALID {
			lower_failf(l, "slice of rawptr without a slice result type")
			return INVALID_VALUE
		}
	}
	ptr_type := types.add_pointer(l.tt, elem)
	stride := types.size_of(l.tt, elem)
	new_data := elem_ptr(&l.b, data, low, stride, 0, ptr_type)
	new_len := binary(&l.b, .Sub, types.INT, high, low)
	return make_pair(&l.b, e.type, new_data, new_len)
}

// lower_bit_set_index converts an element expression to the bit index inside
// `set_ty`'s bit space (element value minus the set's lower bound), mirroring
// the direct emitter's `in` lowering.
@(private)
lower_bit_set_index :: proc(l: ^Lowerer, elem_expr: ^checked.Expr, set_ty: types.ID) -> Value_ID {
	idx := lower_expr(l, elem_expr)
	if l.failed {
		return INVALID_VALUE
	}
	// The index stays an unsigned 64-bit word: shifts require operands that
	// match the result type, and a negative element wraps just like the
	// direct emitter's subtraction in a 64-bit register.
	idx = convert_value(l, idx, elem_expr.type, types.U64)
	if l.failed {
		return INVALID_VALUE
	}
	bound := types.info_of(l.tt, set_ty).bitset_lower
	if bound > 0 {
		idx = binary(&l.b, .Sub, types.U64, idx, const_int(&l.b, types.U64, u64(bound)))
	} else if bound < 0 {
		idx = binary(&l.b, .Add, types.U64, idx, const_int(&l.b, types.U64, u64(-bound)))
	}
	return idx
}

// bit_set_word reads a one-word bit set as an unsigned 64-bit integer: a
// bitcast to its storage width (selection emits a move plus a normalize)
// followed by a zero-extension.
@(private)
bit_set_word :: proc(l: ^Lowerer, v: Value_ID, size: int) -> Value_ID {
	storage := bit_set_storage_type(size)
	w := v
	if fn_operand_type(l, v) != storage {
		w = convert(&l.b, .Bitcast, storage, v)
	}
	if storage != types.U64 {
		w = convert_value(l, w, storage, types.U64)
	}
	return w
}

// bit_set_words splits a bit set into u64 words (the high word is INVALID for
// one-word sets).
@(private)
bit_set_words :: proc(l: ^Lowerer, v: Value_ID, ty: types.ID) -> (lo, hi: Value_ID, pair: bool) {
	if value_class(l.tt, ty) == .Pair_Int {
		return pair_lo(&l.b, types.U64, v), pair_hi(&l.b, types.U64, v), true
	}
	size := types.size_of(l.tt, resolve_distinct_type(l.tt, ty))
	return bit_set_word(l, v, size), INVALID_VALUE, false
}

// bit_set_eq compares two bit sets word by word (bit equality, not the
// numeric comparison of the backing words).
@(private)
bit_set_eq :: proc(l: ^Lowerer, x, y: Value_ID, ty: types.ID) -> Value_ID {
	xl, xh, pair := bit_set_words(l, x, ty)
	yl, yh, _ := bit_set_words(l, y, ty)
	eq := icmp(&l.b, .Eq, types.BOOL, xl, yl)
	if pair {
		eqh := icmp(&l.b, .Eq, types.BOOL, xh, yh)
		eq = binary(&l.b, .And, types.BOOL, eq, eqh)
	}
	return eq
}

// bit_set_subset computes `x subset of y` ((x & ~y) == 0) word by word.
@(private)
bit_set_subset :: proc(l: ^Lowerer, x, y: Value_ID, ty: types.ID) -> Value_ID {
	xl, xh, pair := bit_set_words(l, x, ty)
	yl, yh, _ := bit_set_words(l, y, ty)
	d := binary(&l.b, .And, types.U64, xl, unary(&l.b, .Not, types.U64, yl))
	if pair {
		dh := binary(&l.b, .And, types.U64, xh, unary(&l.b, .Not, types.U64, yh))
		d = binary(&l.b, .Or, types.U64, d, dh)
	}
	return icmp(&l.b, .Eq, types.BOOL, d, const_int(&l.b, types.U64, 0))
}

// lower_bit_set_cmp lowers the comparison operators of bit sets: equality is
// bit equality and the orderings are subset/superset (Odin's semantics), never
// the numeric order of the backing words.
@(private)
lower_bit_set_cmp :: proc(l: ^Lowerer, op: checked.Binary_Op, ty: types.ID, x, y: Value_ID) -> Value_ID {
	if op == .Eq || op == .Ne {
		return invert_bool_if(l, bit_set_eq(l, x, y, ty), op == .Ne)
	}
	sub := bit_set_subset(l, x, y, ty)
	#partial switch op {
	case .Le:
		return sub
	case .Ge:
		return bit_set_subset(l, y, x, ty)
	case .Lt:
		neq := invert_bool_if(l, bit_set_eq(l, x, y, ty), true)
		return binary(&l.b, .And, types.BOOL, sub, neq)
	case .Gt:
		sup := bit_set_subset(l, y, x, ty)
		neq := invert_bool_if(l, bit_set_eq(l, x, y, ty), true)
		return binary(&l.b, .And, types.BOOL, sup, neq)
	}
	return sub
}

// --- wide bit sets ---------------------------------------------------------
//
// A bit set wider than 16 bytes is a .Mem value: its value is the address of
// its backing storage. Its operations are unrolled loops over that storage -
// whole u64 words, then single bytes for a non-multiple-of-8 tail - matching
// the direct emitter's emit_bitset_wide_binary (module_emit.odin).

// bitset_mem_size is the storage size of a bit set type in bytes.
@(private)
bitset_mem_size :: proc(l: ^Lowerer, ty: types.ID) -> int {
	return types.size_of(l.tt, resolve_distinct_type(l.tt, ty))
}

// bitset_be_elem_size is the big-endian element size of a bit set's backing
// layout in bytes (mirrors the direct emitter's bitset_be_elem_size in
// module_emit.odin): the size of a scalar BE backing (u16be..u128be), or of
// the element type of a BE array backing ([4]u64be). Zero for little-endian
// sets and non-bit-sets.
@(private)
bitset_be_elem_size :: proc(tt: ^types.Table, ty: types.ID) -> int {
	base := resolve_distinct_type(tt, ty)
	info := types.info_of(tt, base)
	if info.kind != .Bit_Set || info.key_elem == types.INVALID {
		return 0
	}
	kid := resolve_distinct_type(tt, info.key_elem)
	kinfo := types.info_of(tt, kid)
	if kinfo.endian == 2 {
		return types.size_of(tt, kid)
	}
	if kinfo.kind == .Array {
		eid := resolve_distinct_type(tt, kinfo.elem)
		if types.info_of(tt, eid).endian == 2 {
			return types.size_of(tt, eid)
		}
	}
	return 0
}

// lower_endian_storage reports whether a value of `t` in registers is not the
// raw memory image: big-endian scalars and bit sets with a big-endian backing
// are byte-swapped when stored and loaded (mirrors the direct emitter's
// effective_endian), so a transmute to or from them must go through memory
// instead of a register bitcast.
@(private)
lower_endian_storage :: proc(l: ^Lowerer, t: types.ID) -> bool {
	info := types.info_of(l.tt, t)
	if info.kind == .Bit_Set {
		return bitset_be_elem_size(l.tt, t) > 0
	}
	return info.endian == 2
}

// bitset_be_byte_pos is the memory-image byte position of logical backing
// byte `byte_idx` in a BE bit set of `total` bytes with element size `es`
// (host-side computation; an involution). Scalar BE backings reverse the
// whole value; array BE backings reverse within each element.
@(private)
bitset_be_byte_pos :: proc(byte_idx, es, total: int) -> int {
	if es <= 1 {
		return byte_idx
	}
	if es >= total {
		return total - 1 - byte_idx
	}
	within := byte_idx % es
	return byte_idx - within + (es - 1 - within)
}

// bitset_alloca reserves an object of a wide bit set type.
@(private)
bitset_alloca :: proc(l: ^Lowerer, ty: types.ID) -> Value_ID {
	return alloca(&l.b, ty)
}

@(private)
bitset_word :: proc(l: ^Lowerer, base: Value_ID, wi: int) -> Value_ID {
	return load(&l.b, field_ptr(&l.b, base, wi * 8, types.add_pointer(l.tt, types.U64)), types.U64)
}

@(private)
bitset_word_store :: proc(l: ^Lowerer, base: Value_ID, wi: int, v: Value_ID) {
	store(&l.b, field_ptr(&l.b, base, wi * 8, types.add_pointer(l.tt, types.U64)), v)
}

@(private)
bitset_byte :: proc(l: ^Lowerer, base: Value_ID, bi: int) -> Value_ID {
	return load(&l.b, field_ptr(&l.b, base, bi, types.add_pointer(l.tt, types.U8)), types.U8)
}

@(private)
bitset_byte_store :: proc(l: ^Lowerer, base: Value_ID, bi: int, v: Value_ID) {
	store(&l.b, field_ptr(&l.b, base, bi, types.add_pointer(l.tt, types.U8)), v)
}

// bitset_be_mirror_offset maps a logical backing byte offset (a U64 value)
// to its position in the BE memory image of a wide bit set. Identity for
// little-endian sets. Element sizes are powers of two, so the within-element
// mirror is a masked complement; a scalar BE backing spanning the whole
// object mirrors against the total size.
@(private)
bitset_be_mirror_offset :: proc(l: ^Lowerer, ty: types.ID, off: Value_ID) -> Value_ID {
	es := bitset_be_elem_size(l.tt, ty)
	if es <= 1 {
		return off
	}
	size := bitset_mem_size(l, ty)
	if es >= size {
		return binary(&l.b, .Sub, types.U64, const_int(&l.b, types.U64, u64(size - 1)), off)
	}
	within := binary(&l.b, .And, types.U64, off, const_int(&l.b, types.U64, u64(es - 1)))
	mirrored := binary(&l.b, .Sub, types.U64, const_int(&l.b, types.U64, u64(es - 1)), within)
	return binary(&l.b, .Or, types.U64, binary(&l.b, .And, types.U64, off, const_int(&l.b, types.U64, u64(-es))), mirrored)
}

// Bitset_Op is the bitwise operation of a wide set binary expression, named
// after its set meaning.
@(private)
Bitset_Op :: enum u8 {
	Union,      // Or
	Intersect,  // And
	Sym_Diff,   // Xor
	Difference, // AndNot
}

// lower_bitset_mem_binary applies a bitwise set operation to two wide bit sets
// word by word. Returns the address of the result.
@(private)
lower_bitset_mem_binary :: proc(l: ^Lowerer, ty: types.ID, x, y: Value_ID, op: Bitset_Op) -> Value_ID {
	size := bitset_mem_size(l, ty)
	res := bitset_alloca(l, ty)
	for wi in 0 ..< size / 8 {
		xw := bitset_word(l, x, wi)
		yw := bitset_word(l, y, wi)
		bitset_word_store(l, res, wi, bitset_bin_op(l, op, types.U64, xw, yw))
	}
	for bi in 0 ..< size % 8 {
		off := size / 8 * 8 + bi
		xb := bitset_byte(l, x, off)
		yb := bitset_byte(l, y, off)
		bitset_byte_store(l, res, off, bitset_bin_op(l, op, types.U8, xb, yb))
	}
	return res
}

@(private)
bitset_bin_op :: proc(l: ^Lowerer, op: Bitset_Op, ty: types.ID, x, y: Value_ID) -> Value_ID {
	#partial switch op {
	case .Union:
		return binary(&l.b, .Or, ty, x, y)
	case .Intersect:
		return binary(&l.b, .And, ty, x, y)
	case .Sym_Diff:
		return binary(&l.b, .Xor, ty, x, y)
	case .Difference:
		return binary(&l.b, .And, ty, x, unary(&l.b, .Not, ty, y))
	}
	return x
}

// bitset_named_mask_lane is the mask of storage bits in 64-bit lane `lane`
// that name an element of the bit set (enum members, or the contiguous range
// for integer element types), mirroring the direct emitter's
// bitset_named_mask_lane: a complement keeps only named bits.
@(private)
bitset_named_mask_lane :: proc(l: ^Lowerer, ty: types.ID, lane: int) -> u64 {
	info := types.info_of(l.tt, resolve_distinct_type(l.tt, ty))
	elem := info.elem
	mask: u64
	if types.is_enum(l.tt, elem) {
		if l.tt.enum_member_values != nil {
			en_name := types.name_of(l.tt, elem)
			for key_nm, val_nm in l.tt.enum_member_values {
				if len(key_nm) > len(en_name) && key_nm[:len(en_name)] == en_name && key_nm[len(en_name)] == '.' {
					bit := i64(val_nm) - info.bitset_lower
					lb := i64(lane * 64)
					if bit >= lb && bit < lb + 64 {
						mask |= u64(1) << uint(bit - lb)
					}
				}
			}
		}
		return mask
	}
	for b in 0 ..< 64 {
		v := info.bitset_lower + i64(lane*64+b)
		if v >= info.bitset_lower && v <= info.bitset_upper {
			mask |= u64(1) << uint(b)
		}
	}
	return mask
}

// bitset_be_named_mask_lane is the named-bits mask of the 8-byte chunk at
// byte offset `chunk_off` of a wide BE bit set's memory image, as loaded
// into a register: the logical lane masks permuted by the BE byte layout
// (mirrors the direct emitter's bitset_be_chunk_mask).
@(private)
bitset_be_named_mask_lane :: proc(l: ^Lowerer, ty: types.ID, chunk_off: int) -> u64 {
	es := bitset_be_elem_size(l.tt, ty)
	size := bitset_mem_size(l, ty)
	mask: u64 = 0
	lanes := (size + 7) / 8
	for lane in 0 ..< lanes {
		lm := bitset_named_mask_lane(l, ty, lane)
		for b in 0 ..< 64 {
			if lm & (u64(1) << uint(b)) != 0 {
				lbit := lane * 64 + b
				bp := bitset_be_byte_pos(lbit / 8, es, size)
				if bp >= chunk_off && bp < chunk_off + 8 {
					mask |= u64(1) << uint((bp - chunk_off) * 8 + (lbit % 8))
				}
			}
		}
	}
	return mask
}

// lower_bitset_mem_not complements a wide bit set, keeping only the bits that
// name an element (like the direct emitter's wide complement). The object
// holds the BE memory image for BE backings, so the named mask is permuted
// to match (the bitwise complement itself is position-invariant).
@(private)
lower_bitset_mem_not :: proc(l: ^Lowerer, ty: types.ID, x: Value_ID) -> Value_ID {
	size := bitset_mem_size(l, ty)
	res := bitset_alloca(l, ty)
	words := size / 8
	es := bitset_be_elem_size(l.tt, ty)
	for wi in 0 ..< words {
		w := unary(&l.b, .Not, types.U64, bitset_word(l, x, wi))
		mask := bitset_named_mask_lane(l, ty, wi)
		if es > 1 {
			mask = bitset_be_named_mask_lane(l, ty, wi * 8)
		}
		if mask != ~u64(0) {
			w = binary(&l.b, .And, types.U64, w, const_int(&l.b, types.U64, mask))
		}
		bitset_word_store(l, res, wi, w)
	}
	for bi in 0 ..< size % 8 {
		off := words * 8 + bi
		b := unary(&l.b, .Not, types.U8, bitset_byte(l, x, off))
		mask := u8(bitset_named_mask_lane(l, ty, words) >> uint(bi * 8))
		if es > 1 {
			logical := bitset_be_byte_pos(off, es, size)
			mask = u8(bitset_named_mask_lane(l, ty, logical / 8) >> uint((logical % 8) * 8))
		}
		if mask != 0xff {
			b = binary(&l.b, .And, types.U8, b, const_int(&l.b, types.U8, u64(mask)))
		}
		bitset_byte_store(l, res, off, b)
	}
	return res
}

// lower_bitset_narrow_not complements a one- or two-word bit set, keeping only
// the bits that name an element (like the direct emitter's complement): a
// plain bitwise complement of the backing word would leave bits set that no
// element of the set can ever address - visible with sparse enum values or an
// integer element range, where `~{}` is the named mask, not all ones.
@(private)
lower_bitset_narrow_not :: proc(l: ^Lowerer, ty: types.ID, x: Value_ID) -> Value_ID {
	if value_class(l.tt, ty) == .Pair_Int {
		lo := unary(&l.b, .Not, types.U64, pair_lo(&l.b, types.U64, x))
		hi := unary(&l.b, .Not, types.U64, pair_hi(&l.b, types.U64, x))
		mask_lo := bitset_named_mask_lane(l, ty, 0)
		mask_hi := bitset_named_mask_lane(l, ty, 1)
		if mask_lo != ~u64(0) {
			lo = binary(&l.b, .And, types.U64, lo, const_int(&l.b, types.U64, mask_lo))
		}
		if mask_hi != ~u64(0) {
			hi = binary(&l.b, .And, types.U64, hi, const_int(&l.b, types.U64, mask_hi))
		}
		return make_pair(&l.b, ty, lo, hi)
	}
	size := types.size_of(l.tt, resolve_distinct_type(l.tt, ty))
	w := unary(&l.b, .Not, types.U64, bit_set_word(l, x, size))
	mask := bitset_named_mask_lane(l, ty, 0)
	if mask != ~u64(0) {
		w = binary(&l.b, .And, types.U64, w, const_int(&l.b, types.U64, mask))
	}
	storage := bit_set_storage_type(size)
	sw := w
	if storage != types.U64 {
		sw = convert(&l.b, .Trunc, storage, w)
	}
	return convert(&l.b, .Bitcast, ty, sw)
}

// bitset_pair_range_mask builds a two-word bit-set value from its integer
// words, clearing bits outside the set's element range. It mirrors the direct
// emitter's emit_mask_bits: with more than one storage word only the high word
// is masked (zeroed when every element fits the low word), so the pair's high
// word is the exact tail zero-extended.
@(private)
bitset_pair_range_mask :: proc(l: ^Lowerer, ty: types.ID, lo, hi_in: Value_ID) -> Value_ID {
	hi := hi_in
	nbits := types.info_of(l.tt, resolve_distinct_type(l.tt, ty)).array_len
	if nbits <= 64 {
		hi = const_int(&l.b, types.U64, 0)
	} else if nbits < 128 {
		mask := (u64(1) << uint(nbits - 64)) - 1
		hi = binary(&l.b, .And, types.U64, hi, const_int(&l.b, types.U64, mask))
	}
	return make_pair(&l.b, ty, lo, hi)
}

// lower_bitset_pair_binary applies a bitwise set operation to two two-word bit
// sets (9..16-byte storage travels as the RAX:RDX pair), word by word, and
// keeps only in-range bits like the direct emitter's emit_bitset128_binary.
@(private)
lower_bitset_pair_binary :: proc(l: ^Lowerer, ty: types.ID, x, y: Value_ID, op: Bitset_Op) -> Value_ID {
	xlo := pair_lo(&l.b, types.U64, x)
	xhi := pair_hi(&l.b, types.U64, x)
	ylo := pair_lo(&l.b, types.U64, y)
	yhi := pair_hi(&l.b, types.U64, y)
	lo := bitset_bin_op(l, op, types.U64, xlo, ylo)
	hi := bitset_bin_op(l, op, types.U64, xhi, yhi)
	return bitset_pair_range_mask(l, ty, lo, hi)
}

// lower_bitset_mem_eq compares two wide bit sets by content: bit equality is
// word equality (a bit set never carries bits outside its storage).
@(private)
lower_bitset_mem_eq :: proc(l: ^Lowerer, ty: types.ID, x, y: Value_ID) -> Value_ID {
	size := bitset_mem_size(l, ty)
	eq := const_int(&l.b, types.BOOL, 1)
	for wi in 0 ..< size / 8 {
		w := icmp(&l.b, .Eq, types.BOOL, bitset_word(l, x, wi), bitset_word(l, y, wi))
		eq = binary(&l.b, .And, types.BOOL, eq, w)
	}
	for bi in 0 ..< size % 8 {
		off := size / 8 * 8 + bi
		b := icmp(&l.b, .Eq, types.BOOL, bitset_byte(l, x, off), bitset_byte(l, y, off))
		eq = binary(&l.b, .And, types.BOOL, eq, b)
	}
	return eq
}

// lower_bitset_mem_subset computes `x subset of y` ((x &~ y) == 0) word by
// word, like the direct emitter's wide subset loop.
@(private)
lower_bitset_mem_subset :: proc(l: ^Lowerer, ty: types.ID, x, y: Value_ID) -> Value_ID {
	size := bitset_mem_size(l, ty)
	acc := const_int(&l.b, types.U64, 0)
	for wi in 0 ..< size / 8 {
		d := binary(&l.b, .And, types.U64, bitset_word(l, x, wi), unary(&l.b, .Not, types.U64, bitset_word(l, y, wi)))
		acc = binary(&l.b, .Or, types.U64, acc, d)
	}
	for bi in 0 ..< size % 8 {
		off := size / 8 * 8 + bi
		d := binary(&l.b, .And, types.U8, bitset_byte(l, x, off), unary(&l.b, .Not, types.U8, bitset_byte(l, y, off)))
		acc = binary(&l.b, .Or, types.U64, acc, convert(&l.b, .Ext, types.U64, d))
	}
	return icmp(&l.b, .Eq, types.BOOL, acc, const_int(&l.b, types.U64, 0))
}

// lower_bitset_mem_cmp lowers the comparison operators of a wide bit set:
// content equality, and subset/superset for the orderings (strict forms also
// require inequality), never the numeric order of the backing words.
@(private)
lower_bitset_mem_cmp :: proc(l: ^Lowerer, op: checked.Binary_Op, ty: types.ID, x, y: Value_ID) -> Value_ID {
	if op == .Eq || op == .Ne {
		return invert_bool_if(l, lower_bitset_mem_eq(l, ty, x, y), op == .Ne)
	}
	sub := lower_bitset_mem_subset(l, ty, x, y)
	#partial switch op {
	case .Le:
		return sub
	case .Ge:
		return lower_bitset_mem_subset(l, ty, y, x)
	case .Lt:
		neq := invert_bool_if(l, lower_bitset_mem_eq(l, ty, x, y), true)
		return binary(&l.b, .And, types.BOOL, sub, neq)
	case .Gt:
		sup := lower_bitset_mem_subset(l, ty, y, x)
		neq := invert_bool_if(l, lower_bitset_mem_eq(l, ty, x, y), true)
		return binary(&l.b, .And, types.BOOL, sup, neq)
	}
	return sub
}

// lower_bitset_mem_literal lowers a wide bit-set literal: a zeroed object with
// each listed element's bit OR-ed in, byte-addressed so any backing element
// type works. An element outside the storage range is ignored (a clamped
// address with a zero mask, so the store stays in bounds), like the direct
// emitter's shift masking.
@(private)
lower_bitset_mem_literal :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	size := bitset_mem_size(l, e.type)
	obj := bitset_alloca(l, e.type)
	mem_zero(&l.b, obj, i64(size))
	for arg in e.args {
		idx := lower_bit_set_index(l, arg, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		in_range := icmp(&l.b, .Ult, types.BOOL, idx, const_int(&l.b, types.U64, u64(size * 8)))
		off := binary(&l.b, .Shr, types.U64, idx, const_int(&l.b, types.U64, 3))
		safe_off := select_value(&l.b, types.U64, in_range, off, const_int(&l.b, types.U64, 0))
		// The object holds the memory image: for BE backings the bit's byte
		// mirrors within its backing element (the direct emitter's wide
		// set literals).
		safe_off = bitset_be_mirror_offset(l, e.type, safe_off)
		addr := elem_ptr(&l.b, obj, safe_off, 1, 0, types.add_pointer(l.tt, types.U8))
		bit := binary(&l.b, .And, types.U64, idx, const_int(&l.b, types.U64, 7))
		mask64 := binary(&l.b, .Shl, types.U64, const_int(&l.b, types.U64, 1), bit)
		gated := select_value(&l.b, types.U64, in_range, mask64, const_int(&l.b, types.U64, 0))
		mask := convert(&l.b, .Trunc, types.U8, gated)
		old := load(&l.b, addr, types.U8)
		store(&l.b, addr, binary(&l.b, .Or, types.U8, old, mask))
	}
	return obj
}

// lower_bit_set_in lowers `elem in set` for bit sets. The 128-bit form picks
// the high word when the index is >= 64 (the direct emitter's branch) and both
// forms mask the shift count to 63 like the x86 shift does. A wide set is
// addressed by bytes: bit `idx` lives in byte `idx / 8` (little endian), with
// the index bounds-checked against the whole storage like the direct emitter.
@(private)
lower_bit_set_in :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base := resolve_distinct_type(l.tt, e.right.type)
	size := types.size_of(l.tt, base)
	idx := lower_bit_set_index(l, e.left, e.right.type)
	if l.failed {
		return INVALID_VALUE
	}
	set := lower_expr(l, e.right)
	if l.failed {
		return INVALID_VALUE
	}
	if value_class(l.tt, e.right.type) == .Mem {
		in_range := icmp(&l.b, .Ult, types.BOOL, idx, const_int(&l.b, types.U64, u64(size * 8)))
		off := binary(&l.b, .Shr, types.U64, idx, const_int(&l.b, types.U64, 3))
		// Clamp the address so the load is always in bounds; the range flag
		// gates the result instead.
		safe_off := select_value(&l.b, types.U64, in_range, off, const_int(&l.b, types.U64, 0))
		// The object holds the memory image: mirror the byte index within
		// its backing element for BE backings (the direct emitter's wide
		// membership; LE sets are unaffected).
		safe_off = bitset_be_mirror_offset(l, e.right.type, safe_off)
		addr := elem_ptr(&l.b, set, safe_off, 1, 0, types.add_pointer(l.tt, types.U8))
		byte := convert(&l.b, .Ext, types.U64, load(&l.b, addr, types.U8))
		shift := binary(&l.b, .And, types.U64, idx, const_int(&l.b, types.U64, 7))
		bit := binary(&l.b, .And, types.U64, binary(&l.b, .Shr, types.U64, byte, shift), const_int(&l.b, types.U64, 1))
		present := icmp(&l.b, .Ne, types.BOOL, bit, const_int(&l.b, types.U64, 0))
		return binary(&l.b, .And, types.BOOL, in_range, present)
	}
	if value_class(l.tt, e.right.type) == .Pair_Int {
		// 9..16-byte set: two words. Pick the word holding the bit (the
		// direct emitter's branch) and mask the shift count to 63 like the
		// x86 shift. The index is bounded by the storage size in bits, as the
		// direct emitter bounds its byte index; the high word carries only
		// the exact tail bytes, so an index past them reads zero.
		lo := pair_lo(&l.b, types.U64, set)
		hi := pair_hi(&l.b, types.U64, set)
		is_hi := icmp(&l.b, .Uge, types.BOOL, idx, const_int(&l.b, types.U64, 64))
		word := select_value(&l.b, types.U64, is_hi, hi, lo)
		shift := binary(&l.b, .And, types.U64, idx, const_int(&l.b, types.U64, 63))
		mask := binary(&l.b, .Shl, types.U64, const_int(&l.b, types.U64, 1), shift)
		bit := binary(&l.b, .And, types.U64, word, mask)
		present := icmp(&l.b, .Ne, types.BOOL, bit, const_int(&l.b, types.U64, 0))
		in_range := icmp(&l.b, .Ult, types.BOOL, idx, const_int(&l.b, types.U64, u64(size * 8)))
		return binary(&l.b, .And, types.BOOL, in_range, present)
	}
	if size > 8 {
		lower_failf(l, "membership test of %d-byte bit set", size)
		return INVALID_VALUE
	}
	word := bit_set_word(l, set, size)
	one := const_int(&l.b, types.U64, 1)
	mask := binary(&l.b, .Shl, types.U64, one, idx)
	bit := binary(&l.b, .And, types.U64, word, mask)
	return icmp(&l.b, .Ne, types.BOOL, bit, const_int(&l.b, types.U64, 0))
}

// lower_set_literal lowers a bit-set literal `T{a, b, ...}`: the bits of the
// listed elements are OR-ed into an accumulator (a word for <= 64-bit sets,
// an alloca-backed two-word value for 128-bit sets, promoted by mem2reg; a
// set wider than 16 bytes is a zeroed memory object written byte by byte).
@(private)
lower_set_literal :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base := resolve_distinct_type(l.tt, e.type)
	if types.kind_of(l.tt, base) != .Bit_Set {
		// `{}` with an expected composite type: the direct emitter
		// materializes a zeroed object (or zero words) and ignores the
		// elements.
		cls := value_class(l.tt, e.type)
		#partial switch cls {
		case .Mem:
			return zero_mem_value(l, e.type)
		case .Int, .Float, .Pair_Int, .Pair_Float:
			return zero_value(l, e.type)
		}
		lower_failf(l, "set literal of unsupported kind (%s, kind %v)", types.name_of(l.tt, e.type), types.kind_of(l.tt, base))
		return INVALID_VALUE
	}
	size := types.size_of(l.tt, base)
	if value_class(l.tt, e.type) == .Mem {
		// Wider than 16 bytes: an address-typed memory object.
		return lower_bitset_mem_literal(l, e)
	}
	if size <= 8 {
		acc := const_int(&l.b, types.U64, 0)
		for arg in e.args {
			idx := lower_bit_set_index(l, arg, e.type)
			if l.failed {
				return INVALID_VALUE
			}
			mask := binary(&l.b, .Shl, types.U64, const_int(&l.b, types.U64, 1), idx)
			acc = binary(&l.b, .Or, types.U64, acc, mask)
		}
		// Narrow to the set's storage width, then carry the value as the set
		// type itself: a store then writes exactly the set's bytes and `in`
		// reinterprets it back.
		storage := bit_set_storage_type(size)
		word := acc
		if storage != types.U64 {
			word = convert(&l.b, .Trunc, storage, acc)
		}
		return convert(&l.b, .Bitcast, e.type, word)
	}
	if value_class(l.tt, e.type) != .Pair_Int {
		lower_failf(l, "unsupported set literal (%d-byte bit set)", size)
		return INVALID_VALUE
	}
	buf := alloca_raw(&l.b, 16, 8)
	mem_zero(&l.b, buf, 16)
	lo_ptr := field_ptr(&l.b, buf, 0, types.add_pointer(l.tt, types.U64))
	hi_ptr := field_ptr(&l.b, buf, 8, types.add_pointer(l.tt, types.U64))
	for arg in e.args {
		idx := lower_bit_set_index(l, arg, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		is_hi := icmp(&l.b, .Uge, types.BOOL, idx, const_int(&l.b, types.U64, 64))
		hi_bb := create_block(&l.b)
		lo_bb := create_block(&l.b)
		join_bb := create_block(&l.b)
		cond_br(&l.b, is_hi, hi_bb, lo_bb)
		switch_block(&l.b, hi_bb)
		l.terminated = false
		{
			shift := binary(&l.b, .And, types.U64, idx, const_int(&l.b, types.U64, 63))
			mask := binary(&l.b, .Shl, types.U64, const_int(&l.b, types.U64, 1), shift)
			w := load(&l.b, hi_ptr, types.U64)
			store(&l.b, hi_ptr, binary(&l.b, .Or, types.U64, w, mask))
		}
		br(&l.b, join_bb)
		switch_block(&l.b, lo_bb)
		l.terminated = false
		{
			mask := binary(&l.b, .Shl, types.U64, const_int(&l.b, types.U64, 1), idx)
			w := load(&l.b, lo_ptr, types.U64)
			store(&l.b, lo_ptr, binary(&l.b, .Or, types.U64, w, mask))
		}
		br(&l.b, join_bb)
		switch_block(&l.b, join_bb)
		l.terminated = false
	}
	lo := load(&l.b, lo_ptr, types.U64)
	hi := load(&l.b, hi_ptr, types.U64)
	return bitset_pair_range_mask(l, e.type, lo, hi)
}

// lower_pair_index_addr indexes a 2-word value (string/slice): an unsigned
// bounds check against the length word, a trap block on failure, then the
// element address from the data word.
@(private)
lower_pair_index_addr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base := lower_expr(l, e.left)
	idx := lower_expr(l, e.right)
	if l.failed {
		return INVALID_VALUE
	}
	idx_int := convert_value(l, idx, e.right.type, types.INT)
	ptr_type := types.add_pointer(l.tt, e.type)
	data := pair_lo(&l.b, ptr_type, base)
	stride := types.size_of(l.tt, e.type)
	if l.no_bounds_check {
		return elem_ptr(&l.b, data, idx_int, stride, 0, ptr_type)
	}
	length := pair_hi(&l.b, types.INT, base)
	cond := icmp(&l.b, .Ult, types.BOOL, idx_int, length)
	ok_block := create_block(&l.b)
	trap_block := create_block(&l.b)
	cond_br(&l.b, cond, ok_block, trap_block)
	switch_block(&l.b, trap_block)
	bounds_fail(l, idx_int, length)
	switch_block(&l.b, ok_block)
	l.terminated = false
	return elem_ptr(&l.b, data, idx_int, stride, 0, ptr_type)
}

// is_lvalue_kind reports whether an expression has an address of its own that
// lower_addr can produce (as opposed to a computed value: a call result or a
// literal, which are addressed through their materialized value instead).
@(private)
is_lvalue_kind :: proc(k: checked.Expr_Kind) -> bool {
	#partial switch k {
	case .Local, .Global, .Deref, .Field, .Index, .Slice_Expr:
		return true
	}
	return false
}

@(private)
lower_addr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if l.failed {
		return INVALID_VALUE
	}
	if e == nil {
		lower_fail(l, "missing lvalue")
		return INVALID_VALUE
	}
	#partial switch e.kind {
	case .Local:
		return local_slot(l, e.local)

	case .Global:
		if e.global < 0 || e.global >= len(l.program.globals) {
			lower_fail(l, "global index out of range")
			return INVALID_VALUE
		}
		g := &l.program.globals[e.global]
		// Foreign globals are imported data symbols, addressed through their
		// GOT slot by the selector (the direct emitter's GOTPCREL load).
		return global_addr(&l.b, types.add_pointer(l.tt, g.type), e.global)

	case .Deref:
		return lower_expr(l, e.left)

	case .Type_Assert:
		// &u.(T): the payload address after the tag check, like the direct
		// emitter's emit_type_assert_addr. The single-value form aborts on a
		// tag mismatch (the same trap as lower_type_assert_abort).
		if e.or_index != 0 {
			lower_fail(l, "address of a multi-result type assertion")
			return INVALID_VALUE
		}
		r, asserted := lower_type_assert(l, e)
		if !asserted {
			return INVALID_VALUE
		}
		ok_bb := create_block(&l.b)
		fail_bb := create_block(&l.b)
		cond_br(&l.b, r.ok, ok_bb, fail_bb)
		switch_block(&l.b, fail_bb)
		l.terminated = false
		lower_abort(l, nil, .Type_Assertion)
		switch_block(&l.b, ok_bb)
		l.terminated = false
		return payload_ptr(l, r.payload, e.type)

	case .Struct_Literal, .Array_Literal:
		// A literal has no lvalue of its own: materialize it and use the
		// temporary's address.
		return lower_expr(l, e)

	case .Field:
		if e.or_index == 1 {
			if soa_id_fl, _ := soa_type_of(l.tt, e.type); soa_id_fl != types.INVALID {
				return lower_soa_split_view(l, e)
			}
		}
		if e.is_soa_column {
			return lower_soa_column_view(l, e)
		}
		{
			root_f, total_off_f := soa_root_index(l, e)
			if root_f != nil && root_f.kind == .Index && is_soa_index_expr(l, root_f) {
				return lower_soa_field_addr(l, e, root_f, total_off_f)
			}
			ptr_f: ^checked.Expr = nil
			if root_f != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root_f.type)) == .Soa_Pointer {
				ptr_f = root_f
			} else if root_f != nil && root_f.kind == .Deref && root_f.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root_f.left.type)) == .Soa_Pointer {
				ptr_f = root_f.left
			}
			if ptr_f != nil {
				return lower_soa_ptr_field_addr(l, e, ptr_f, total_off_f)
			}
		}
		base := e.left
		bk := types.kind_of(l.tt, base.type)
		base_addr: Value_ID
		if bk == .Pointer || bk == .Multi_Pointer || bk == .Rawptr || !is_lvalue_kind(base.kind) {
			// A pointer base, or a value with no address of its own (a call
			// result, a literal): the expression already yields an address
			// for memory-class values.
			base_addr = lower_expr(l, base)
		} else {
			base_addr = lower_chained_base_addr(l, base)
		}
		if l.failed {
			return INVALID_VALUE
		}
		ptr_type := types.add_pointer(l.tt, e.type)
		return field_ptr(&l.b, base_addr, e.field_offset, ptr_type)

	case .Index:
		base := e.left
		bk := types.kind_of(l.tt, base.type)
		if is_soa_index_expr(l, e) {
			// Store through a whole #soa element: handled by the assignment
			// lowering (lower_soa_index_store); a bare address has no single
			// location to write.
			lower_fail(l, "element store through an #soa index")
			return INVALID_VALUE
		}
		{
			// A runtime lane index into a multi-leaf #soa field
			// (s[i].pos[j], p.pos[j]): the lane is its own column.
			if a, done := lower_soa_multileaf_lane_addr(l, e); done {
				return a
			}
			if l.failed {
				return INVALID_VALUE
			}
		}
		{
			// Chained access into an #soa element (x[i][j].f, p[i][j]...):
			// the constant lane offset folds into the element offset.
			root_c, off_c := soa_root_index(l, e)
			if root_c != nil && root_c.kind == .Index && is_soa_index_expr(l, root_c) {
				return lower_soa_field_addr(l, e, root_c, off_c)
			}
			ptr_c: ^checked.Expr = nil
			if root_c != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root_c.type)) == .Soa_Pointer {
				ptr_c = root_c
			} else if root_c != nil && root_c.kind == .Deref && root_c.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root_c.left.type)) == .Soa_Pointer {
				ptr_c = root_c.left
			}
			// When the root is the expression itself (an array element whose
			// type is a #soa pointer), there is no element access to resolve:
			// the expression is the pointer value, lowered by the plain index
			// path below. Passing it as its own pointer root would recurse
			// forever (lower_soa_ptr_field_addr lowers the pointer expression,
			// which lowers this address again).
			if ptr_c != nil && ptr_c != e {
				return lower_soa_ptr_field_addr(l, e, ptr_c, off_c)
			}
		}
		{
			// A runtime lane index after the #soa element index (x[i][j],
			// p[i], p[i][j]): the lane selects the column dynamically.
			if a, done := lower_soa_chain_addr(l, e); done {
				return a
			}
			if l.failed {
				return INVALID_VALUE
			}
		}
		if is_map_type(l, base.type) {
			return lower_map_index_addr(l, e)
		}
		if value_class(l.tt, base.type) == .Pair_Int {
			return lower_pair_index_addr(l, e)
		}
		if bk == .Matrix {
			return lower_matrix_index_addr(l, e)
		}
		if bk == .Pointer || bk == .Multi_Pointer {
			if types.kind_of(l.tt, resolve_distinct_type(l.tt, types.elem_of(l.tt, base.type))) == .Matrix {
				return lower_matrix_index_addr(l, e)
			}
		}
		if bk == .Array || bk == .Simd || (bk == .Pointer && types.kind_of(l.tt, types.elem_of(l.tt, base.type)) == .Array) {
			// Addressable array or SIMD vector (or pointer to array): bounds
			// check against the fixed length unless #no_bounds_check, then
			// element address. A vector's lanes are indexed like array elements.
			base_is_object := bk == .Array || bk == .Simd
			base_addr: Value_ID
			if base_is_object && is_lvalue_kind(base.kind) {
				base_addr = lower_chained_base_addr(l, base)
			} else if bk == .Simd && value_class(l.tt, base.type) != .Mem {
				// A 16-byte (or narrower) SIMD value lives in registers and
				// has no address of its own (e.g. indexing a call result):
				// materialize it into a temp first.
				v := lower_expr(l, base)
				if l.failed {
					return INVALID_VALUE
				}
				tmp := alloca(&l.b, base.type)
				store(&l.b, tmp, v)
				base_addr = tmp
			} else {
				base_addr = lower_expr(l, base)
			}
			if l.failed {
				return INVALID_VALUE
			}
			idx := lower_expr(l, e.right)
			if l.failed {
				return INVALID_VALUE
			}
			idx_int := convert_value(l, idx, e.right.type, types.INT)
			if l.failed {
				return INVALID_VALUE
			}
			array_ty := base.type
			if bk == .Pointer {
				array_ty = types.elem_of(l.tt, base.type)
			} else if bk == .Simd {
				array_ty = resolve_distinct_type(l.tt, base.type)
			}
			// Enumerated array: the checked index is the enum value, but the
			// array is dense from the enum's minimum member. The direct
			// emitter subtracts enum_min_value before its bounds check, so
			// the same mapping must happen here (a Level array indexed by
			// Level.Best = 12 has length 12).
			if types.kind_of(l.tt, array_ty) != .Soa {
				ai := types.info_of(l.tt, array_ty)
				if ai.key_elem != types.INVALID && types.is_enum(l.tt, ai.key_elem) {
					min_idx := types.info_of(l.tt, ai.key_elem).enum_min_value
					if min_idx != 0 {
						delta := const_int(&l.b, types.INT, u64(min_idx))
						idx_int = binary(&l.b, .Sub, types.INT, idx_int, delta)
					}
				}
			}
			length := const_int(&l.b, types.INT, u64(types.info_of(l.tt, array_ty).array_len))
			if !l.no_bounds_check {
				cond := icmp(&l.b, .Ult, types.BOOL, idx_int, length)
				ok_block := create_block(&l.b)
				trap_block := create_block(&l.b)
				cond_br(&l.b, cond, ok_block, trap_block)
				switch_block(&l.b, trap_block)
				bounds_fail(l, idx_int, length)
				switch_block(&l.b, ok_block)
				l.terminated = false
			}
			stride := types.size_of(l.tt, e.type)
			ptr_type := types.add_pointer(l.tt, e.type)
			return elem_ptr(&l.b, base_addr, idx_int, stride, 0, ptr_type)
		}
		if bk == .Dynamic {
			base_type := resolve_distinct_type(l.tt, base.type)
			fixed := types.info_of(l.tt, base_type).is_fixed_cap
			// Heap dynamic arrays keep a data pointer at offset zero. Fixed
			// capacity arrays store their elements inline there instead.
			hdr := lower_expr(l, base)
			if l.failed {
				return INVALID_VALUE
			}
			elem := types.elem_of(l.tt, base_type)
			ptr_ty := types.add_pointer(l.tt, elem)
			len_off := 8
			data: Value_ID
			if fixed {
				len_off = types.fixed_cap_len_offset(l.tt, elem, types.info_of(l.tt, base_type).array_len)
				data = as_type(l, field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, ptr_ty)), ptr_ty)
			} else {
				data_ptr := field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, ptr_ty))
				data = load(&l.b, data_ptr, ptr_ty)
			}
			len_ptr := field_ptr(&l.b, hdr, len_off, types.add_pointer(l.tt, types.INT))
			length := load(&l.b, len_ptr, types.INT)
			idx := lower_expr(l, e.right)
			if l.failed {
				return INVALID_VALUE
			}
			idx_int := convert_value(l, idx, e.right.type, types.INT)
			if l.failed {
				return INVALID_VALUE
			}
			if !l.no_bounds_check {
				cond := icmp(&l.b, .Ult, types.BOOL, idx_int, length)
				ok_block := create_block(&l.b)
				trap_block := create_block(&l.b)
				cond_br(&l.b, cond, ok_block, trap_block)
				switch_block(&l.b, trap_block)
				bounds_fail(l, idx_int, length)
				switch_block(&l.b, ok_block)
				l.terminated = false
			}
			stride := types.size_of(l.tt, e.type)
			return elem_ptr(&l.b, data, idx_int, stride, 0, types.add_pointer(l.tt, e.type))
		}
		if bk != .Multi_Pointer && bk != .Pointer {
			lower_fail(l, "bounds-checked indexing")
			return INVALID_VALUE
		}
		// A multi-pointer and a plain pointer both carry no length: the index
		// is unchecked pointer arithmetic (the direct emitter's rule).
		base_addr := lower_expr(l, base)
		idx := lower_expr(l, e.right)
		if l.failed {
			return INVALID_VALUE
		}
		idx_int := convert_value(l, idx, e.right.type, types.INT)
		if l.failed {
			return INVALID_VALUE
		}
		stride := types.size_of(l.tt, e.type)
		ptr_type := types.add_pointer(l.tt, e.type)
		return elem_ptr(&l.b, base_addr, idx_int, stride, 0, ptr_type)

	case .Swizzle:
		return lower_swizzle_addr(l, e)

	case:
		lower_failf(l, "unsupported lvalue: %s", e.kind)
		return INVALID_VALUE
	}
}

// normalize_int_bits applies the storage-width normalization of the direct
// emitter (sign- or zero-extension of sub-64-bit integer kinds).
normalize_int_bits :: proc(k: types.Kind, v: u64) -> u64 {
	#partial switch k {
	case .I8:
		return u64(i64(i8(v)))
	case .I16:
		return u64(i64(i16(v)))
	case .I32:
		return u64(i64(i32(v)))
	case .U8, .Bool:
		return u64(u8(v))
	case .U16, .F16:
		return u64(u16(v))
	case .U32:
		return u64(u32(v))
	case:
		return v
	}
}

@(private)
is_float_scalar :: proc(k: types.Kind) -> bool {
	return k == .F32 || k == .F64
}

// is_int_rep is true for types represented by one integer word.
@(private)
is_int_rep :: proc(tt: ^types.Table, id: types.ID) -> bool {
	k := types.kind_of(tt, id)
	#partial switch k {
	case .Invalid, .Void, .F32, .F64, .Complex64, .Complex128, .Struct, .Array, .Union, .String, .Slice, .Any, .Dynamic, .Map, .Simd, .Matrix, .Quaternion64, .Quaternion128, .Quaternion256, .Soa, .Soa_Pointer, .Context:
		return false
	case:
		return true
	}
}

@(private)
is_pointer_rep :: proc(k: types.Kind) -> bool {
	#partial switch k {
	case .Pointer, .Multi_Pointer, .Rawptr, .CString:
		return true
	}
	return false
}

@(private)
fn_operand_type :: proc(l: ^Lowerer, v: Value_ID) -> types.ID {
	return l.fn.values[int(v)].type
}

// is_address_value reports whether `v` is address-like: a memory object (its
// value is an address) or a pointer-typed word (a local's slot value is typed
// ^T even though the object it addresses is a memory aggregate).
@(private)
is_address_value :: proc(l: ^Lowerer, v: Value_ID) -> bool {
	if v == INVALID_VALUE || int(v) >= len(l.fn.values) {
		return false
	}
	t := l.fn.values[int(v)].type
	if value_class(l.tt, t) == .Mem {
		return true
	}
	k := types.kind_of(l.tt, t)
	return k == .Pointer || k == .Multi_Pointer || k == .Rawptr
}

// extend_scalar_to_pair widens a one-word scalar to the 128-bit pair
// representation: the low word is the value extended to 64 bits, the high word
// its sign fill (or zero). The source may be narrower than 64 bits (an i128
// conversion of a u16, say), so both words are derived from the extended
// 64-bit value - using the narrow value as the low word directly leaves stale
// bits above its width in the register.
@(private)
extend_scalar_to_pair :: proc(l: ^Lowerer, v: Value_ID, from, to: types.ID) -> Value_ID {
	w := convert_value(l, v, from, types.U64)
	if l.failed {
		return INVALID_VALUE
	}
	hi: Value_ID
	if types.is_signed_integer(l.tt, from) {
		hi = binary(&l.b, .Sar, types.U64, w, const_int(&l.b, types.U64, 63))
	} else {
		hi = const_int(&l.b, types.U64, 0)
	}
	return make_pair(&l.b, to, w, hi)
}

// coerce_operand retypes `v` to `to` for an instruction whose operand slots
// require one representation: a bitcast when the size and value class already
// agree (pointer <-> rawptr, int <-> uint of the same width, i128 <-> u128),
// the ordinary numeric conversion otherwise (a narrow result truncates, a
// wider one extends). The frontend leaves such operands unconverted in a few
// places (untyped constants, nil, contextually typed expressions); the direct
// emitter never notices because it works on machine words. Memory objects are
// left alone (their value is an address the verifier matches structurally).
@(private)
coerce_operand :: proc(l: ^Lowerer, v: Value_ID, to: types.ID) -> Value_ID {
	if v == INVALID_VALUE || int(v) >= len(l.fn.values) {
		return v
	}
	from := fn_operand_type(l, v)
	if from == to || to == types.INVALID {
		return v
	}
	to_cls := value_class(l.tt, to)
	from_cls := value_class(l.tt, from)
	if to_cls == .Mem || from_cls == .Mem {
		return v
	}
	if to_cls == from_cls && types.size_of(l.tt, from) == types.size_of(l.tt, to) {
		return convert(&l.b, .Bitcast, to, v)
	}
	if to_cls == .Pair_Int && from_cls == .Int {
		// Scalar -> pair (an untyped constant arm of a distinct-u128
		// ternary): extend the high word exactly like the user cast in
		// lower_conversion (M8.160, core:math/big bitfield extract).
		return extend_scalar_to_pair(l, v, from, to)
	}
	if to_cls == .Int && from_cls == .Pair_Int {
		// Pair -> scalar: the low word, mirroring lower_conversion.
		return pair_lo(&l.b, to, v)
	}
	if (to_cls != .Int && to_cls != .Float) || (from_cls != .Int && from_cls != .Float) {
		return v
	}
	return convert_value(l, v, from, to)
}

// convert_value coerces a scalar value from one representation to another
// (used for operands the frontend leaves with a different but compatible type,
// such as shift counts).
@(private)
convert_value :: proc(l: ^Lowerer, v: Value_ID, from, to: types.ID) -> Value_ID {
	if from == to {
		return v
	}
	fk := types.kind_of(l.tt, from)
	tk := types.kind_of(l.tt, to)
	if is_pointer_rep(fk) && is_pointer_rep(tk) && types.size_of(l.tt, from) == types.size_of(l.tt, to) {
		// Pointer-to-pointer conversions (rawptr -> ^T, ^A -> ^B) are
		// representation-preserving: never an integer extension.
		return v
	}
	if value_class(l.tt, from) == .Vec128 && value_class(l.tt, to) == .Vec128 {
		// Same XMM representation (e.g. a shift count's vector type).
		return v
	}
	if is_float_scalar(fk) && is_float_scalar(tk) {
		fsz := types.size_of(l.tt, from)
		tsz := types.size_of(l.tt, to)
		if tsz > fsz {
			return convert(&l.b, .FPExt, to, v)
		}
		if tsz < fsz {
			return convert(&l.b, .FPTrunc, to, v)
		}
		return v
	}
	if is_int_rep(l.tt, from) && is_int_rep(l.tt, to) {
		if types.size_of(l.tt, to) < types.size_of(l.tt, from) {
			return convert(&l.b, .Trunc, to, v)
		}
		op: u8 = types.is_signed_integer(l.tt, from) ? 1 : 0
		return convert(&l.b, .Ext, to, v, op)
	}
	if is_float_scalar(fk) && types.is_integer(l.tt, to) {
		// Float to integer, like lower_conversion: the target's signedness
		// picks the truncating conversion. 128-bit targets expand to the
		// exact word sequence (lower_i128conv.odin).
		if conv128_is_i128(l, to) {
			return conv128_from_float(l, v, from, to)
		}
		return convert(&l.b, types.is_signed_integer(l.tt, to) ? .FPToSI : .FPToUI, to, v)
	}
	if is_float_scalar(tk) && types.is_integer(l.tt, from) {
		// Integer to float: signed sources sign-extend, unsigned zero-extend.
		if conv128_is_i128(l, from) {
			return conv128_to_float(l, v, from, to)
		}
		return convert(&l.b, types.is_signed_integer(l.tt, from) ? .SIToFP : .UIToFP, to, v)
	}
	lower_failf(l, "incompatible operand types (%s -> %s)", types.name_of(l.tt, from), types.name_of(l.tt, to))
	return INVALID_VALUE
}

@(private)
lower_unary :: proc(l: ^Lowerer, e: ^checked.Expr, x_in: Value_ID) -> Value_ID {
	x := x_in
	#partial switch e.unary_op {
	case .Neg:
		if is_complex32_type(l.tt, e.type) {
			// Negating a complex32 flips both f16 sign bits (M8.164),
			// exactly like the oracle and the scalar f16 negation above:
			// NaN payloads and signed zeros ride along unchanged. (The
			// direct emitter's complex negation path flips only the
			// packed word's top bit for complex32 - see the M8.164 note
			// in docs/ssa_backend_status.md.)
			elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, e.type))
			re := f16_flip_sign(l, elem, complex_component(l, x_in, e.type, 0))
			im := f16_flip_sign(l, elem, complex_component(l, x_in, e.type, 1))
			return complex_pack(l, e.type, re, im)
		}
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, e.type)) == .Matrix {
			return lower_matrix_neg(l, e.type, x_in)
		}
		if value_class(l.tt, e.type) == .Mem {
			if types.kind_of(l.tt, resolve_distinct_type(l.tt, e.type)) == .Simd {
				return lower_simd_mem_neg(l, e.type, x_in)
			}
			lower_failf(l, "negation of unsupported aggregate %s", types.name_of(l.tt, e.type))
			return INVALID_VALUE
		}
		if value_class(l.tt, e.type) == .Vec128 && is_f16_simd(l, e.type) {
			// A 16-byte half vector negates lane by lane on the sign bits:
			// spill it and reuse the wide-vector lane loop.
			slot := alloca(&l.b, e.type)
			store(&l.b, slot, x_in)
			neg := lower_simd_mem_neg(l, e.type, slot)
			if l.failed {
				return INVALID_VALUE
			}
			return load(&l.b, neg, e.type)
		}
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		if types.kind_of(l.tt, e.type) == .F16 {
			// A half is a raw 16-bit pattern: negation flips the sign bit,
			// which also keeps NaN payloads (the direct emitter does the same).
			bits := convert(&l.b, .Bitcast, types.U16, x)
			flipped := binary(&l.b, .Xor, types.U16, bits, const_int(&l.b, types.U16, 0x8000))
			return convert(&l.b, .Bitcast, e.type, flipped)
		}
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, e.type)) == .Complex64 {
			// A scalar complex64 (not complex32, handled above) negates by
			// flipping both packed f32 sign bits - the oracle and the direct
			// emitter agree, and a flip keeps signed zeros and NaN payloads.
			// The integer Neg below would be selected on an XMM operand and
			// panic the encoder (M8.184); a matrix lane instead negates as
			// 0 - a per component (lower_matrix_neg).
			bits := convert(&l.b, .Bitcast, types.U64, x)
			flipped := binary(&l.b, .Xor, types.U64, bits, const_int(&l.b, types.U64, 0x8000_0000_8000_0000))
			return convert(&l.b, .Bitcast, e.type, flipped)
		}
		if is_float_scalar(types.kind_of(l.tt, e.type)) {
			return unary(&l.b, .FNeg, e.type, x)
		}
		if value_class(l.tt, e.type) == .Pair_Int {
			// 128-bit two's complement is a pair subtraction from zero, which
			// the backend already lowers word by word with a borrow.
			return binary(&l.b, .Sub, e.type, zero_value(l, e.type), x)
		}
		return unary(&l.b, .Neg, e.type, x)
	case .Not:
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, e.type)) == .Bit_Set && value_class(l.tt, e.type) == .Mem {
			// `!set` on a bit set is its complement; a wide set is a memory
			// object complemented word by word.
			return lower_bitset_mem_not(l, e.type, x_in)
		}
		if value_class(l.tt, e.type) == .Mem {
			lower_failf(l, "not of unsupported aggregate %s", types.name_of(l.tt, e.type))
			return INVALID_VALUE
		}
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		if types.kind_of(l.tt, e.type) == .Bool {
			one := const_int(&l.b, e.type, 1)
			return binary(&l.b, .Xor, e.type, x, one)
		}
		if is_boolean_type(l.tt, e.type) {
			// Integer-backed booleans (b8/b16/b32/b64): `!x` is x == 0, widened
			// back to the type - a bitwise complement would leave 0xFFFFFFFE.
			eq := icmp(&l.b, .Eq, types.BOOL, x, const_int(&l.b, e.type, 0))
			return convert(&l.b, .Ext, e.type, eq)
		}
		if value_class(l.tt, e.type) == .Pair_Int {
			return lower_not_pair(l, x, e.type)
		}
		return unary(&l.b, .Not, e.type, x)
	case .Complement:
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, e.type)) == .Bit_Set {
			if value_class(l.tt, e.type) == .Mem {
				return lower_bitset_mem_not(l, e.type, x_in)
			}
			return lower_bitset_narrow_not(l, e.type, x_in)
		}
		if value_class(l.tt, e.type) == .Mem {
			lower_failf(l, "complement of unsupported aggregate %s", types.name_of(l.tt, e.type))
			return INVALID_VALUE
		}
		if value_class(l.tt, e.type) == .Pair_Int {
			return lower_not_pair(l, x, e.type)
		}
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		return unary(&l.b, .Not, e.type, x)
	case .Count_Leading_Zeros:
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		return unary(&l.b, .Clz, e.type, x)
	case .Count_Trailing_Zeros:
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		return unary(&l.b, .Ctz, e.type, x)
	case .Count_Ones:
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		return unary(&l.b, .Popcount, e.type, x)
	case .Byte_Swap:
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		return unary(&l.b, .Byte_Swap, e.type, x)
	case .Abs:
		if is_complex32_type(l.tt, e.left.type) {
			// The complex magnitude is the direct emitter's scaled-hypot
			// sequence (M8.164): not modelled yet, and declined precisely
			// instead of falling into the scalar abs path.
			lower_fail(l, "complex32 abs")
			return INVALID_VALUE
		}
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		k := types.kind_of(l.tt, e.type)
		if k == .F16 || k == .F32 || k == .F64 {
			// Clear the sign bit: abs(-0.0) is +0.0 and NaN stays NaN.
			bits_ty: types.ID = k == .F16 ? types.U16 : (k == .F32 ? types.U32 : types.U64)
			mask: u64 = k == .F16 ? 0x7fff : (k == .F32 ? 0x7fff_ffff : 0x7fff_ffff_ffff_ffff)
			bits := convert(&l.b, .Bitcast, bits_ty, x)
			clear := binary(&l.b, .And, bits_ty, bits, const_int(&l.b, bits_ty, mask))
			return convert(&l.b, .Bitcast, e.type, clear)
		}
		if is_int_rep(l.tt, e.type) {
			if !types.is_signed_integer(l.tt, e.type) {
				return x
			}
			neg := unary(&l.b, .Neg, e.type, x)
			// zero_value, not const_int: a 2-word type's zero is a pair.
			neg_cond := icmp(&l.b, .Lt, types.BOOL, x, zero_value(l, e.type))
			return select_value(&l.b, e.type, neg_cond, neg, x)
		}
		lower_failf(l, "unsupported abs of %s", types.name_of(l.tt, e.type))
		return INVALID_VALUE
	case .Sqrt:
		k := types.kind_of(l.tt, e.type)
		if k != .F32 && k != .F64 {
			// Per-lane aggregate sqrt and the f16 conversion round trip stay
			// with the direct emitter; scalar f32/f64 lowers to Sqrt.
			lower_failf(l, "sqrt of unsupported type %s", types.name_of(l.tt, e.type))
			return INVALID_VALUE
		}
		x = coerce_operand(l, x, e.type)
		if l.failed {
			return INVALID_VALUE
		}
		return unary(&l.b, .Sqrt, e.type, x)
	case .Conj:
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, e.type)) == .Matrix {
			return lower_matrix_conj(l, e.type, x_in)
		}
		lower_failf(l, "unsupported unary operator: %s", e.unary_op)
		return INVALID_VALUE
	case:
		lower_failf(l, "unsupported unary operator: %s", e.unary_op)
		return INVALID_VALUE
	}
}

// lower_string_concat lowers `s + t` like the direct emitter: the bytes live
// in a fresh anonymous mapping (never freed; the OS reclaims it at process
// exit), so no context allocator is involved. Copy both operands, terminate
// with NUL (so a cstring conversion of the result stays valid), and yield the
// {data, len} pair.
@(private)
lower_string_concat :: proc(l: ^Lowerer, operand_type, type_id: types.ID, x_in, y_in: Value_ID) -> Value_ID {
	x := coerce_operand(l, x_in, operand_type)
	y := coerce_operand(l, y_in, operand_type)
	if l.failed {
		return INVALID_VALUE
	}
	xd := as_type(l, pair_lo(&l.b, types.U64, x), types.RAWPTR)
	xl := pair_hi(&l.b, types.INT, x)
	yd := as_type(l, pair_lo(&l.b, types.U64, y), types.RAWPTR)
	yl := pair_hi(&l.b, types.INT, y)
	total := binary(&l.b, .Add, types.INT, xl, yl)
	size := binary(&l.b, .Add, types.INT, total, const_int(&l.b, types.INT, 1))
	// mmap(NULL, size, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0)
	mmap_args := [7]Value_ID{
		const_int(&l.b, types.INT, 9),
		const_int(&l.b, types.INT, 0),
		size,
		const_int(&l.b, types.INT, 3),
		const_int(&l.b, types.INT, 0x22),
		const_int(&l.b, types.INT, ~u64(0)),
		const_int(&l.b, types.INT, 0),
	}
	start := u32(len(l.fn.operands))
	append(&l.fn.operands, ..mmap_args[:])
	base := append_inst(&l.b, Inst{kind = .Syscall, type = types.INT, args_start = start, args_len = u16(len(mmap_args))})
	data := as_type(l, base, types.RAWPTR)
	lower_copy_bytes(l, data, xd, xl)
	if l.failed {
		return INVALID_VALUE
	}
	byte_ty := types.add_pointer(l.tt, types.U8)
	right_dst := elem_ptr(&l.b, data, xl, 1, 0, byte_ty)
	lower_copy_bytes(l, right_dst, yd, yl)
	if l.failed {
		return INVALID_VALUE
	}
	tail := elem_ptr(&l.b, data, total, 1, 0, byte_ty)
	store(&l.b, tail, const_int(&l.b, types.U8, 0))
	return make_pair(&l.b, type_id, data, total)
}

// lower_f16_binary computes a half operation by widening both operands to f32
// (exact), operating there, and narrowing back (round to nearest even) - the
// direct emitter's emit_f16_binary. Comparisons stay in f32, and min/max keep
// the direct emitter's minss/maxss choice: the second operand wins a NaN or an
// equal pair.
@(private)
lower_f16_binary :: proc(l: ^Lowerer, op: checked.Binary_Op, operand_type, type_id: types.ID, x_in, y_in: Value_ID) -> Value_ID {
	x := coerce_operand(l, x_in, operand_type)
	y := coerce_operand(l, y_in, operand_type)
	if l.failed {
		return INVALID_VALUE
	}
	xf := convert(&l.b, .FPExt, types.F32, x)
	yf := convert(&l.b, .FPExt, types.F32, y)
	#partial switch op {
	case .Add: return convert(&l.b, .FPTrunc, type_id, binary(&l.b, .FAdd, types.F32, xf, yf))
	case .Sub: return convert(&l.b, .FPTrunc, type_id, binary(&l.b, .FSub, types.F32, xf, yf))
	case .Mul: return convert(&l.b, .FPTrunc, type_id, binary(&l.b, .FMul, types.F32, xf, yf))
	case .Quo: return convert(&l.b, .FPTrunc, type_id, binary(&l.b, .FDiv, types.F32, xf, yf))
	case .Min:
		return convert(&l.b, .FPTrunc, type_id, select_value(&l.b, types.F32, fcmp(&l.b, .Lt, xf, yf), xf, yf))
	case .Max:
		return convert(&l.b, .FPTrunc, type_id, select_value(&l.b, types.F32, fcmp(&l.b, .Gt, xf, yf), xf, yf))
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
		return fcmp(&l.b, cmp_pred(op, true), xf, yf)
	}
	lower_failf(l, "unsupported f16 binary operator: %s", op)
	return INVALID_VALUE
}

// lower_f16_simd_mask_cmp builds the lane mask of a comparison between two
// 16-byte f16 vectors. Each lane widens to f32 (the selector turns the pair
// into the direct emitter's own bit-exact conversion) and compares there with
// IEEE semantics - NaN never matches, -0.0 equals 0.0 - then the all-ones or
// zero 16-bit mask lane is written back, matching emit_simd_binary's mask path.
@(private)
lower_f16_simd_mask_cmp :: proc(l: ^Lowerer, op: checked.Binary_Op, ty: types.ID, x, y: Value_ID) -> Value_ID {
	base := resolve_distinct_type(l.tt, ty)
	info := types.info_of(l.tt, base)
	elem := info.elem
	esize := types.size_of(l.tt, elem)
	if esize != 2 || types.kind_of(l.tt, elem) != .F16 {
		lower_failf(l, "f16 mask comparison of unsupported type %s", types.name_of(l.tt, ty))
		return INVALID_VALUE
	}
	x_addr := alloca(&l.b, ty)
	y_addr := alloca(&l.b, ty)
	r_addr := alloca(&l.b, ty)
	store(&l.b, x_addr, x)
	store(&l.b, y_addr, y)
	ptr_f16 := types.add_pointer(l.tt, elem)
	ptr_u16 := types.add_pointer(l.tt, types.U16)
	ones := const_int(&l.b, types.U16, 0xffff)
	zeros := const_int(&l.b, types.U16, 0)
	for i in 0 ..< info.array_len {
		xv := load(&l.b, field_ptr(&l.b, x_addr, i * esize, ptr_f16), elem)
		yv := load(&l.b, field_ptr(&l.b, y_addr, i * esize, ptr_f16), elem)
		xf := convert(&l.b, .FPExt, types.F32, xv)
		yf := convert(&l.b, .FPExt, types.F32, yv)
		held := fcmp(&l.b, cmp_pred(op, true), xf, yf)
		mask := select_value(&l.b, types.U16, held, ones, zeros)
		store(&l.b, field_ptr(&l.b, r_addr, i * esize, ptr_u16), mask)
	}
	return load(&l.b, r_addr, ty)
}

// lower_simd_mem_neg negates a wide SIMD value lane by lane: floats flip with
// FNeg, halves flip their sign bit (keeping NaN payloads, like the scalar
// path), integer lanes subtract from zero.
@(private)
lower_simd_mem_neg :: proc(l: ^Lowerer, type_id: types.ID, x: Value_ID) -> Value_ID {
	elem, lanes := simd_elem(l, type_id)
	esize := elem == types.INVALID ? 0 : types.size_of(l.tt, elem)
	if esize <= 0 || lanes <= 0 {
		lower_failf(l, "negation of unsupported aggregate %s", types.name_of(l.tt, type_id))
		return INVALID_VALUE
	}
	ptr_ty := types.add_pointer(l.tt, elem)
	buf := alloca(&l.b, type_id)
	k := types.kind_of(l.tt, resolve_distinct_type(l.tt, elem))
	zero := zero_value(l, elem)
	for i in 0 ..< lanes {
		xv := load(&l.b, field_ptr(&l.b, x, i * esize, ptr_ty), elem)
		rv: Value_ID
		if k == .F16 {
			bits := convert(&l.b, .Bitcast, types.U16, xv)
			flipped := binary(&l.b, .Xor, types.U16, bits, const_int(&l.b, types.U16, 0x8000))
			rv = convert(&l.b, .Bitcast, elem, flipped)
		} else if is_float_scalar(k) {
			rv = unary(&l.b, .FNeg, elem, xv)
		} else if types.is_integer(l.tt, elem) {
			rv = binary(&l.b, .Sub, elem, zero, xv)
		} else {
			lower_failf(l, "negation of unsupported lane type %s", types.name_of(l.tt, elem))
			return INVALID_VALUE
		}
		store(&l.b, field_ptr(&l.b, buf, i * esize, ptr_ty), rv)
	}
	return buf
}

// simd_lane_bits_type is the unsigned integer type with the same size as a
// SIMD lane: mask lanes and bit-gathered lanes are read and written as raw
// bits of that width.
@(private)
simd_lane_bits_type :: proc(esize: int) -> types.ID {
	switch esize {
	case 1:
		return types.U8
	case 2:
		return types.U16
	case 4:
		return types.U32
	}
	return types.U64
}

// simd_operand_addr returns an address for a SIMD operand: a memory-class
// value already is one, and a 16-byte vector (an XMM value in this IR) is
// materialized into a temp first.
@(private)
simd_operand_addr :: proc(l: ^Lowerer, v: Value_ID, ty: types.ID) -> Value_ID {
	if is_address_value(l, v) {
		return v
	}
	if value_class(l.tt, ty) == .Vec128 {
		buf := alloca(&l.b, ty)
		store(&l.b, buf, v)
		return buf
	}
	lower_failf(l, "SIMD operand of unsupported type %s", types.name_of(l.tt, ty))
	return INVALID_VALUE
}

// lower_simd_mem_mask_cmp builds the lane mask of a comparison between two
// wide SIMD values (memory objects): every lane compares as the equivalent
// scalar comparison and an all-ones or zero mask lane of the lane's bit width
// is stored into a fresh result object, exactly like emit_simd_binary's mask
// path. Float lanes use IEEE comparisons (NaN never matches for eq/lt/le/gt/ge
// and always matches ne, -0.0 equals 0.0), half lanes widen to f32, integer
// lanes compare at their own width with their own signedness, and bool lanes
// compare as unsigned bytes (the direct emitter loads them zero-extended and
// never treats them as signed).
@(private)
lower_simd_mem_mask_cmp :: proc(l: ^Lowerer, op: checked.Binary_Op, operand_type, type_id: types.ID, x, y: Value_ID) -> Value_ID {
	elem, lanes := simd_elem(l, operand_type)
	esize := elem == types.INVALID ? 0 : types.size_of(l.tt, elem)
	if esize <= 0 || esize > 8 || lanes <= 0 || !is_address_value(l, x) || !is_address_value(l, y) {
		lower_failf(l, "mask comparison of unsupported type %s", types.name_of(l.tt, operand_type))
		return INVALID_VALUE
	}
	ek := types.kind_of(l.tt, resolve_distinct_type(l.tt, elem))
	is_float := ek == .F32 || ek == .F64
	is_half := ek == .F16
	is_bool := ek == .Bool
	signed := types.is_signed_integer(l.tt, elem)
	if !is_float && !is_half && !is_bool && !types.is_integer(l.tt, elem) {
		lower_failf(l, "mask comparison of unsupported type %s", types.name_of(l.tt, operand_type))
		return INVALID_VALUE
	}
	buf := alloca(&l.b, type_id)
	ptr_elem := types.add_pointer(l.tt, elem)
	bits := simd_lane_bits_type(esize)
	ptr_bits := types.add_pointer(l.tt, bits)
	ones := const_int(&l.b, bits, ~u64(0))
	zero := const_int(&l.b, bits, 0)
	for i in 0 ..< lanes {
		off := i * esize
		cond: Value_ID
		if is_float || is_half {
			xv := load(&l.b, field_ptr(&l.b, x, off, ptr_elem), elem)
			yv := load(&l.b, field_ptr(&l.b, y, off, ptr_elem), elem)
			if is_half {
				xv = convert(&l.b, .FPExt, types.F32, xv)
				yv = convert(&l.b, .FPExt, types.F32, yv)
			}
			cond = fcmp(&l.b, cmp_pred(op, true), xv, yv)
		} else if is_bool {
			// A bool lane is one byte with no integer kind: load the raw byte
			// and compare unsigned, like the direct emitter's byte compare.
			xv := load(&l.b, field_ptr(&l.b, x, off, ptr_bits), bits)
			yv := load(&l.b, field_ptr(&l.b, y, off, ptr_bits), bits)
			cond = icmp(&l.b, cmp_pred(op, false), types.BOOL, xv, yv)
		} else {
			xv := load(&l.b, field_ptr(&l.b, x, off, ptr_elem), elem)
			yv := load(&l.b, field_ptr(&l.b, y, off, ptr_elem), elem)
			cond = icmp(&l.b, cmp_pred(op, signed), types.BOOL, xv, yv)
		}
		mask := select_value(&l.b, bits, cond, ones, zero)
		store(&l.b, field_ptr(&l.b, buf, off, ptr_bits), mask)
	}
	return buf
}

// shift_count_value converts a shift count to u64. Integer counts convert
// numerically (extend, or truncate). A float count keeps its raw bit pattern:
// the direct emitter shifts by the low bits of the float's representation,
// exactly as it does for a float vector count lane.
@(private)
shift_count_value :: proc(l: ^Lowerer, y: Value_ID, right_ty: types.ID) -> Value_ID {
	k := types.kind_of(l.tt, resolve_distinct_type(l.tt, right_ty))
	if is_float_scalar(k) {
		bits := simd_lane_bits_type(types.size_of(l.tt, right_ty))
		return convert_value(l, as_type(l, y, bits), bits, types.U64)
	}
	return convert_value(l, y, right_ty, types.U64)
}

// lower_simd_mem_shift lowers a shift of a wide SIMD value (a memory object)
// by a vector count (one count lane per operand lane) or by a scalar count
// broadcast to every lane. Each lane follows the direct emitter's lane loop:
// the lane loads zero-extended as its own bit pattern, a signed right shift
// sign-extends first, the shift runs at 64 bits (so x86 masks the count to 63),
// and the result truncates back to the lane width.
@(private)
lower_simd_mem_shift :: proc(l: ^Lowerer, op: checked.Binary_Op, operand_type, type_id: types.ID, x, y: Value_ID, signed: bool) -> Value_ID {
	elem, lanes := simd_elem(l, operand_type)
	esize := elem == types.INVALID ? 0 : types.size_of(l.tt, elem)
	if esize <= 0 || esize > 8 || lanes <= 0 || !is_address_value(l, x) {
		lower_failf(l, "shift of unsupported SIMD type %s", types.name_of(l.tt, operand_type))
		return INVALID_VALUE
	}
	ek := types.kind_of(l.tt, resolve_distinct_type(l.tt, elem))
	if ek != .F16 && !is_float_scalar(ek) && !types.is_integer(l.tt, elem) {
		lower_failf(l, "shift of unsupported SIMD lane type %s", types.name_of(l.tt, elem))
		return INVALID_VALUE
	}
	lane_bits := simd_lane_bits_type(esize)
	ptr_lane := types.add_pointer(l.tt, lane_bits)
	// The count operand: a SIMD value addresses one count lane per operand
	// lane; anything else is a scalar count. A count lane loads zero-extended,
	// like the direct emitter.
	right_ty := fn_operand_type(l, y)
	right_base := resolve_distinct_type(l.tt, right_ty)
	if types.kind_of(l.tt, right_base) == .Pointer {
		right_base = resolve_distinct_type(l.tt, types.elem_of(l.tt, right_base))
	}
	right_is_simd := types.kind_of(l.tt, right_base) == .Simd
	right_bits: types.ID
	right_esize: int
	count_addr := y
	if right_is_simd {
		right_elem, _ := simd_elem(l, right_base)
		right_esize = right_elem == types.INVALID ? 0 : types.size_of(l.tt, right_elem)
		if right_esize <= 0 || right_esize > 8 {
			lower_failf(l, "shift count of unsupported type %s", types.name_of(l.tt, right_ty))
			return INVALID_VALUE
		}
		right_bits = simd_lane_bits_type(right_esize)
		count_addr = simd_operand_addr(l, y, right_base)
		if l.failed {
			return INVALID_VALUE
		}
	}
	buf := alloca(&l.b, type_id)
	for i in 0 ..< lanes {
		off := i * esize
		// A signed right shift loads the lane as its signed type so the
		// extension (and the interpreter's normalization) sign-extends;
		// every other shift is a bit-pattern operation and loads unsigned.
		lane_load_ty := signed && op == .Shr ? elem : lane_bits
		xv := load(&l.b, field_ptr(&l.b, x, off, types.add_pointer(l.tt, lane_load_ty)), lane_load_ty)
		if esize < 8 {
			xv = convert(&l.b, .Ext, types.U64, xv, signed && op == .Shr ? 1 : 0)
		} else {
			xv = as_type(l, xv, types.U64)
		}
		cv: Value_ID
		if right_is_simd {
			cv = load(&l.b, field_ptr(&l.b, count_addr, i * right_esize, types.add_pointer(l.tt, right_bits)), right_bits)
			if right_esize < 8 {
				cv = convert(&l.b, .Ext, types.U64, cv, 0)
			} else {
				cv = as_type(l, cv, types.U64)
			}
		} else {
			cv = shift_count_value(l, y, right_ty)
		}
		if l.failed {
			return INVALID_VALUE
		}
		// x86 masks a 64-bit shift count to 63; the IR's checked shift
		// semantics would zero a count >= 64 instead, so mask explicitly to
		// reproduce the direct emitter exactly.
		cv = binary(&l.b, .And, types.U64, cv, const_int(&l.b, types.U64, 63))
		kind := Inst_Kind.Shl
		if op == .Shr {
			kind = signed ? .Sar : .Shr
		}
		shifted := binary(&l.b, kind, types.U64, xv, cv)
		rv := shifted
		if esize < 8 {
			rv = convert(&l.b, .Trunc, lane_bits, shifted)
		}
		store(&l.b, field_ptr(&l.b, buf, off, ptr_lane), rv)
	}
	return buf
}

// lower_simd_mem_select lowers simd.select lane by lane exactly like the
// direct emitter: start from the false operand and overwrite whole data lanes
// whose mask lane is non-zero (a b32 mask lane has only its low byte set, so a
// per-byte selection would mix two operands). Mask and data lane sizes may
// differ; lane i of the mask selects lane i of the data. The operands may be
// memory objects or register-class vectors (materialized into temps).
@(private)
lower_simd_mem_select :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	size := types.size_of(l.tt, e.type)
	if size <= 0 || len(e.args) != 2 {
		lower_fail(l, "simd select of unsupported type")
		return INVALID_VALUE
	}
	mask_elem, mask_lanes := simd_elem(l, e.left.type)
	data_elem, data_lanes := simd_elem(l, e.type)
	mask_esize := mask_elem == types.INVALID ? 0 : types.size_of(l.tt, mask_elem)
	data_esize := data_elem == types.INVALID ? 0 : types.size_of(l.tt, data_elem)
	if mask_esize <= 0 || mask_esize > 8 || data_esize <= 0 || data_esize > 8 || mask_lanes != data_lanes {
		lower_fail(l, "simd select of unsupported type")
		return INVALID_VALUE
	}
	mask_v := lower_expr(l, e.left)
	x_v := lower_expr(l, e.args[0])
	y_v := lower_expr(l, e.args[1])
	if l.failed {
		return INVALID_VALUE
	}
	mask := simd_value_addr(l, mask_v, e.left.type)
	x := simd_value_addr(l, x_v, e.args[0].type)
	y := simd_value_addr(l, y_v, e.args[1].type)
	buf := alloca(&l.b, e.type)
	blit(&l.b, buf, y, i64(size))
	lane_bits := simd_lane_bits_type(mask_esize)
	ptr_mask := types.add_pointer(l.tt, lane_bits)
	ptr_u8 := types.add_pointer(l.tt, types.U8)
	zero := const_int(&l.b, lane_bits, 0)
	for li in 0 ..< data_lanes {
		mb := load(&l.b, field_ptr(&l.b, mask, li * mask_esize, ptr_mask), lane_bits)
		cond := icmp(&l.b, .Ne, types.BOOL, mb, zero)
		for k in 0 ..< data_esize {
			xb := load(&l.b, field_ptr(&l.b, x, li * data_esize + k, ptr_u8), types.U8)
			yb := load(&l.b, field_ptr(&l.b, y, li * data_esize + k, ptr_u8), types.U8)
			store(&l.b, field_ptr(&l.b, buf, li * data_esize + k, ptr_u8), select_value(&l.b, types.U8, cond, xb, yb))
		}
	}
	if value_class(l.tt, e.type) == .Mem {
		return buf
	}
	// A register-class result (16-byte vector): load it back.
	return load(&l.b, buf, e.type)
}

// lower_simd_mem_reduce lowers a horizontal reduction of a wide SIMD value
// (a memory object) to one lane scalar, mirroring the direct emitter: float
// lanes fold with their scalar operations (min/max keep the second operand on
// NaN or equality, like minss/maxss), integer lanes (and f16, which the direct
// emitter folds as 16-bit bit patterns) fold at 64 bits and truncate back to
// the lane width at the end.
@(private)
lower_simd_mem_reduce :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	elem, lanes := simd_elem(l, e.left.type)
	esize := elem == types.INVALID ? 0 : types.size_of(l.tt, elem)
	if esize <= 0 || esize > 8 || lanes <= 0 || e.or_index < 0 || e.or_index > 6 {
		lower_fail(l, "simd reduce of unsupported type")
		return INVALID_VALUE
	}
	ek := types.kind_of(l.tt, resolve_distinct_type(l.tt, elem))
	op := Vec_Reduce_Op(e.or_index)
	ptr_elem := types.add_pointer(l.tt, elem)
	x := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	if value_class(l.tt, e.left.type) == .Vec128 {
		// A 16-byte vector is one XMM word: spill it so its lanes are
		// addressable like a memory object's.
		slot := alloca(&l.b, e.left.type)
		store(&l.b, slot, x)
		x = slot
	}
	if !is_address_value(l, x) {
		lower_fail(l, "simd reduce of unsupported type")
		return INVALID_VALUE
	}
	if ek == .F16 && (op == .Add || op == .Mul || op == .Min || op == .Max) {
		return lower_f16_reduce(l, e, x, elem, esize, lanes)
	}
	if ek == .F32 || ek == .F64 {
		acc := load(&l.b, field_ptr(&l.b, x, 0, ptr_elem), elem)
		for i in 1 ..< lanes {
			v := load(&l.b, field_ptr(&l.b, x, i * esize, ptr_elem), elem)
			#partial switch op {
			case .Add:
				acc = binary(&l.b, .FAdd, elem, acc, v)
			case .Mul:
				acc = binary(&l.b, .FMul, elem, acc, v)
			case .Min:
				acc = select_value(&l.b, elem, fcmp(&l.b, .Lt, acc, v), acc, v)
			case .Max:
				acc = select_value(&l.b, elem, fcmp(&l.b, .Gt, acc, v), acc, v)
			case:
				lower_fail(l, "simd reduce of unsupported type")
				return INVALID_VALUE
			}
		}
		return acc
	}
	is_int := types.is_integer(l.tt, elem)
	is_half := ek == .F16
	if !is_int && !is_half {
		lower_fail(l, "simd reduce of unsupported type")
		return INVALID_VALUE
	}
	// The direct emitter loads every lane 64-bit-extended (sign for signed
	// integers, zero otherwise) and folds there, normalizing to the lane
	// width only once at the end. Half lanes left here are bitwise
	// (and/or/xor): they load as u16 and fold unsigned on their bit patterns,
	// like the direct emitter's integer path.
	signed := is_int && types.is_signed_integer(l.tt, elem)
	lane_ty := is_half ? types.U16 : elem
	ptr_lane := types.add_pointer(l.tt, lane_ty)
	acc := load(&l.b, field_ptr(&l.b, x, 0, ptr_lane), lane_ty)
	if esize < 8 {
		acc = convert(&l.b, .Ext, types.I64, acc, signed ? 1 : 0)
	} else {
		acc = as_type(l, acc, types.I64)
	}
	for i in 1 ..< lanes {
		v := load(&l.b, field_ptr(&l.b, x, i * esize, ptr_lane), lane_ty)
		if esize < 8 {
			v = convert(&l.b, .Ext, types.I64, v, signed ? 1 : 0)
		} else {
			v = as_type(l, v, types.I64)
		}
		#partial switch op {
		case .Add:
			acc = binary(&l.b, .Add, types.I64, acc, v)
		case .Mul:
			acc = binary(&l.b, .Mul, types.I64, acc, v)
		case .Min:
			acc = select_value(&l.b, types.I64, icmp(&l.b, signed ? .Le : .Ule, types.BOOL, acc, v), acc, v)
		case .Max:
			acc = select_value(&l.b, types.I64, icmp(&l.b, signed ? .Ge : .Uge, types.BOOL, acc, v), acc, v)
		case .And:
			acc = binary(&l.b, .And, types.I64, acc, v)
		case .Or:
			acc = binary(&l.b, .Or, types.I64, acc, v)
		case .Xor:
			acc = binary(&l.b, .Xor, types.I64, acc, v)
		}
	}
	if esize < 8 {
		res := convert(&l.b, .Trunc, lane_ty, acc)
		return as_type(l, res, e.type)
	}
	return as_type(l, acc, e.type)
}

// lower_f16_reduce folds the half lanes at address `x` as floating point by
// widening each lane to f32, matching the reference compiler's half reduction:
// add/mul start from their identity and round back to a half after every step
// (each operation is rounded in half precision), while min/max ignore a NaN
// lane, replace an accumulator NaN and keep the accumulator on an equal pair.
@(private)
lower_f16_reduce :: proc(l: ^Lowerer, e: ^checked.Expr, x: Value_ID, elem: types.ID, esize, lanes: int) -> Value_ID {
	op := Vec_Reduce_Op(e.or_index)
	ptr_elem := types.add_pointer(l.tt, elem)
	acc: Value_ID
	first := 0
	#partial switch op {
	case .Add:
		acc = const_float(&l.b, types.F32, 0)
	case .Mul:
		acc = const_float(&l.b, types.F32, 1)
	case .Min, .Max:
		acc = convert(&l.b, .FPExt, types.F32, load(&l.b, field_ptr(&l.b, x, 0, ptr_elem), elem))
		first = 1
	}
	for i in first ..< lanes {
		vf := convert(&l.b, .FPExt, types.F32, load(&l.b, field_ptr(&l.b, x, i * esize, ptr_elem), elem))
		#partial switch op {
		case .Add:
			acc = binary(&l.b, .FAdd, types.F32, acc, vf)
		case .Mul:
			acc = binary(&l.b, .FMul, types.F32, acc, vf)
		case .Min, .Max:
			// fmin/fmax: a NaN lane is ignored, an accumulator NaN is
			// replaced, and an equal pair keeps the accumulator.
			r := select_value(&l.b, types.F32, fcmp(&l.b, op == .Min ? .Le : .Ge, acc, vf), acc, vf)
			r = select_value(&l.b, types.F32, fcmp(&l.b, .Ne, vf, vf), acc, r)
			acc = select_value(&l.b, types.F32, fcmp(&l.b, .Ne, acc, acc), vf, r)
		}
		if op == .Add || op == .Mul {
			acc = convert(&l.b, .FPExt, types.F32, convert(&l.b, .FPTrunc, elem, acc))
		}
	}
	return convert(&l.b, .FPTrunc, e.type, acc)
}

// lower_simd_bit_gather lowers simd_extract_msbs/lsbs (or_index 0/1): lane 0
// becomes the lowest bit of the result and each later lane the next one up,
// reading the top or low bit of every lane - the direct emitter's fold. The
// result accumulates one u64 word at a time, so a two-word bit set keeps every
// lane bit.
@(private)
lower_simd_bit_gather :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	x := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	addr := simd_operand_addr(l, x, e.left.type)
	if l.failed {
		return INVALID_VALUE
	}
	info := types.info_of(l.tt, resolve_distinct_type(l.tt, e.left.type))
	elem := info.elem
	esize := types.size_of(l.tt, elem)
	lanes := info.array_len
	res_size := types.size_of(l.tt, e.type)
	words := (res_size + 7) / 8
	if esize <= 0 || esize > 8 || lanes <= 0 || words < 1 || words > 2 {
		lower_fail(l, "simd bit-gather extract")
		return INVALID_VALUE
	}
	// The bit set representation holds at most two words; lane bits past the
	// storage are not representable and drop out (the direct emitter's
	// accumulator has the same width).
	count := min(lanes, words * 64)
	lane_ty := simd_lane_bits_type(esize)
	ptr_lane := types.add_pointer(l.tt, lane_ty)
	acc := make([]Value_ID, words)
	defer delete(acc)
	for w in 0 ..< words {
		acc[w] = const_int(&l.b, types.U64, 0)
	}
	for li in 0 ..< count {
		lane := load(&l.b, field_ptr(&l.b, addr, li * esize, ptr_lane), lane_ty)
		bit := lane
		if e.or_index == 0 {
			bit = binary(&l.b, .Shr, lane_ty, bit, const_int(&l.b, lane_ty, u64(esize * 8 - 1)))
		}
		bit = binary(&l.b, .And, lane_ty, bit, const_int(&l.b, lane_ty, 1))
		b64 := convert_value(l, bit, lane_ty, types.U64)
		if l.failed {
			return INVALID_VALUE
		}
		if bi := li % 64; bi > 0 {
			b64 = binary(&l.b, .Shl, types.U64, b64, const_int(&l.b, types.U64, u64(bi)))
		}
		acc[li / 64] = binary(&l.b, .Or, types.U64, acc[li / 64], b64)
	}
	if words > 1 {
		return make_pair(&l.b, e.type, acc[0], acc[1])
	}
	low := acc[0]
	if res_size < 8 {
		low = convert(&l.b, .Trunc, simd_lane_bits_type(res_size), low)
	}
	return as_type(l, low, e.type)
}

// simd_elem returns the lane type and lane count of a SIMD type (through
// distincts), or INVALID/0 when it is not a SIMD type.
@(private)
simd_elem :: proc(l: ^Lowerer, id: types.ID) -> (elem: types.ID, lanes: int) {
	base := resolve_distinct_type(l.tt, id)
	if types.kind_of(l.tt, base) != .Simd {
		return types.INVALID, 0
	}
	info := types.info_of(l.tt, base)
	return info.elem, info.array_len
}

// lower_simd_mem_lane_op lowers one lane of an element-wise wide SIMD
// operation as the equivalent scalar operation on the lane type. The set
// mirrors what the direct emitter's lane loop supports; anything else fails
// with a precise reason instead of emitting an address-space operation.
@(private)
lower_simd_mem_lane_op :: proc(l: ^Lowerer, op: checked.Binary_Op, elem: types.ID, x, y: Value_ID) -> Value_ID {
	k := types.kind_of(l.tt, resolve_distinct_type(l.tt, elem))
	if k == .F16 {
		return lower_f16_binary(l, op, elem, elem, x, y)
	}
	if is_float_scalar(k) {
		#partial switch op {
		case .Add:
			return binary(&l.b, .FAdd, elem, x, y)
		case .Sub:
			return binary(&l.b, .FSub, elem, x, y)
		case .Mul:
			return binary(&l.b, .FMul, elem, x, y)
		case .Quo:
			return binary(&l.b, .FDiv, elem, x, y)
		case .Min:
			// minss/maxss return the second operand when the first is NaN or
			// the two are equal: exactly `x < y ? x : y` (and `x > y` for max).
			return select_value(&l.b, elem, fcmp(&l.b, .Lt, x, y), x, y)
		case .Max:
			return select_value(&l.b, elem, fcmp(&l.b, .Gt, x, y), x, y)
		}
	} else {
		signed := types.is_signed_integer(l.tt, elem)
		#partial switch op {
		case .Add:
			return binary(&l.b, .Add, elem, x, y)
		case .Sub:
			return binary(&l.b, .Sub, elem, x, y)
		case .Mul:
			return binary(&l.b, .Mul, elem, x, y)
		case .Quo:
			return binary(&l.b, signed ? .SDiv : .UDiv, elem, x, y)
		case .Rem:
			return binary(&l.b, signed ? .SRem : .URem, elem, x, y)
		case .And:
			return binary(&l.b, .And, elem, x, y)
		case .Or:
			return binary(&l.b, .Or, elem, x, y)
		case .Xor:
			return binary(&l.b, .Xor, elem, x, y)
		case .AndNot:
			ny := unary(&l.b, .Not, elem, y)
			return binary(&l.b, .And, elem, x, ny)
		case .Min:
			// The direct emitter keeps the left lane on equality (jcc .LE).
			return select_value(&l.b, elem, icmp(&l.b, signed ? .Le : .Ule, types.BOOL, x, y), x, y)
		case .Max:
			return select_value(&l.b, elem, icmp(&l.b, signed ? .Ge : .Uge, types.BOOL, x, y), x, y)
		}
	}
	lower_failf(l, "unsupported SIMD lane operator: %s", op)
	return INVALID_VALUE
}

// is_f16_simd reports whether a SIMD type's lanes are halves.
@(private)
is_f16_simd :: proc(l: ^Lowerer, type_id: types.ID) -> bool {
	elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, type_id))
	return types.kind_of(l.tt, resolve_distinct_type(l.tt, elem)) == .F16
}

// is_f16_lane_arith_op reports whether `op` is a half arithmetic operation on
// a SIMD type: the lane loop widens each half to f32 and handles these, while
// bitwise and shift operators stay on the integer bit-pattern paths.
@(private)
is_f16_lane_arith_op :: proc(l: ^Lowerer, type_id: types.ID, op: checked.Binary_Op) -> bool {
	if !is_f16_simd(l, type_id) {
		return false
	}
	#partial switch op {
	case .Add, .Sub, .Mul, .Quo, .Min, .Max:
		return true
	}
	return false
}

// lower_simd_mem_binary lowers an element-wise operation on a wide SIMD value
// (a memory object): every lane is loaded as a scalar, combined, and stored
// into a fresh result object whose address is the value. The 16-byte Vec128
// path keeps its packed SSE instruction forms.
@(private)
lower_simd_mem_binary :: proc(l: ^Lowerer, op: checked.Binary_Op, operand_type, type_id: types.ID, x, y: Value_ID) -> Value_ID {
	elem, lanes := simd_elem(l, operand_type)
	esize := elem == types.INVALID ? 0 : types.size_of(l.tt, elem)
	if esize <= 0 || lanes <= 0 {
		lower_failf(l, "SIMD operation of unsupported type %s", types.name_of(l.tt, operand_type))
		return INVALID_VALUE
	}
	buf := alloca(&l.b, type_id)
	ptr_ty := types.add_pointer(l.tt, elem)
	for i in 0 ..< lanes {
		xv := load(&l.b, field_ptr(&l.b, x, i * esize, ptr_ty), elem)
		yv := load(&l.b, field_ptr(&l.b, y, i * esize, ptr_ty), elem)
		rv := lower_simd_mem_lane_op(l, op, elem, xv, yv)
		if l.failed {
			return INVALID_VALUE
		}
		store(&l.b, field_ptr(&l.b, buf, i * esize, ptr_ty), rv)
	}
	return buf
}

@(private)
cmp_pred :: proc(op: checked.Binary_Op, signed: bool) -> Cmp_Pred {
	#partial switch op {
	case .Eq: return .Eq
	case .Ne: return .Ne
	case .Lt: return signed ? .Lt : .Ult
	case .Le: return signed ? .Le : .Ule
	case .Gt: return signed ? .Gt : .Ugt
	case .Ge: return signed ? .Ge : .Uge
	}
	return .Eq
}

@(private)
lower_binary :: proc(l: ^Lowerer, op: checked.Binary_Op, operand_type, type_id: types.ID, x_in, y_in: Value_ID) -> Value_ID {
	x := x_in
	y := y_in
	k := types.kind_of(l.tt, operand_type)
	if k == .F16 {
		return lower_f16_binary(l, op, operand_type, type_id, x_in, y_in)
	}
	if is_complex32_type(l.tt, operand_type) {
		// Complex32 arithmetic (M8.164) widens the f16 halves to f32 and
		// runs the direct emitter's f32 formulas there (div uses the
		// oracle's scaled arms, M8.167; compound assignments arrive
		// here too, through lower_compound).
		// Comparisons fall through to the precise Complex64 comparison
		// decline below.
		#partial switch op {
		case .Add, .Sub, .Mul, .Quo:
			return lower_complex32_binary(l, op, operand_type, type_id, x_in, y_in)
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
		case:
			lower_fail(l, "complex32 arithmetic")
			return INVALID_VALUE
		}
	}
	signed := types.is_signed_integer(l.tt, operand_type)
	is_cmp := op == .Eq || op == .Ne || op == .Lt || op == .Le || op == .Gt || op == .Ge
	if op == .Sub && (k == .Pointer || k == .Multi_Pointer) {
		// Pointer difference (an odinc extension the oracle rejects;
		// sema types it as int): the direct emitter returns the element
		// distance, dividing the byte difference by the element size
		// when it exceeds one byte.
		d := binary(&l.b, .Sub, types.INT, x, y)
		stride := types.size_of(l.tt, types.elem_of(l.tt, resolve_distinct_type(l.tt, operand_type)))
		if stride > 1 {
			d = binary(&l.b, .SDiv, types.INT, d, const_int(&l.b, types.INT, u64(stride)))
		}
		return d
	}
	if !is_cmp {
		// The result type is the operand type for arithmetic: an untyped
		// constant or a contextually retyped subexpression may arrive with a
		// different (but convertible) one. A shift count is exempt: it is
		// deliberately wider than the operand and is converted to u64 below.
		x = coerce_operand(l, x, type_id)
		if op != .Shl && op != .Shr {
			y = coerce_operand(l, y, type_id)
		}
		if l.failed {
			return INVALID_VALUE
		}
	}
	if k == .Simd {
		// A vector's lanes carry the signedness: simd.shr on signed lanes is an
		// arithmetic shift (the direct emitter dispatches on the lane kind).
		signed = simd_lane_signed(l.tt, operand_type)
	}
	if value_class(l.tt, operand_type) == .Vec128 {
		#partial switch op {
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			if types.kind_of(l.tt, type_id) == .Simd {
				// Lane-wise compare producing a mask vector. Half lanes
				// widen to f32 lane by lane; every other lane type has a
				// packed Vec_Cmp form.
				lane := types.elem_of(l.tt, resolve_distinct_type(l.tt, operand_type))
				if types.kind_of(l.tt, lane) == .F16 {
					return lower_f16_simd_mask_cmp(l, op, operand_type, x, y)
				}
				return vec_cmp(&l.b, operand_type, cmp_pred(op, signed), x, y)
			}
			if op == .Eq || op == .Ne {
				// A plain vector comparison is a bool: the direct emitter
				// compares lane by lane (IEEE for float lanes, so NaN never
				// matches) and reports whether every lane matched.
				eq := lower_deep_eq(l, operand_type, x, y)
				return invert_bool_if(l, eq, op == .Ne)
			}
			lower_failf(l, "ordered comparison of %s values", types.name_of(l.tt, operand_type))
			return INVALID_VALUE
		}
	}
	if k == .Simd && !is_cmp && value_class(l.tt, operand_type) == .Vec128 && is_f16_lane_arith_op(l, operand_type, op) {
		// 16-byte half vectors have no packed arithmetic (SSE has no half
		// forms), so the lane loop runs over memory temps exactly like the
		// wide path - the direct emitter widens and narrows every lane too.
		xs := alloca(&l.b, operand_type)
		ys := alloca(&l.b, operand_type)
		store(&l.b, xs, x)
		store(&l.b, ys, y)
		buf := lower_simd_mem_binary(l, op, operand_type, type_id, xs, ys)
		if l.failed {
			return INVALID_VALUE
		}
		return load(&l.b, buf, type_id)
	}
	if k == .Simd && !is_cmp && value_class(l.tt, operand_type) == .Mem {
		if op == .Shl || op == .Shr {
			// A shift count may be a vector (an address) or a scalar word.
			return lower_simd_mem_shift(l, op, operand_type, type_id, x, y, signed)
		}
		// Wide SIMD arithmetic: the vector is a memory object, so each lane is
		// a scalar load/op/store into a fresh result object.
		if !is_address_value(l, x) || !is_address_value(l, y) {
			lower_failf(l, "SIMD operation with a non-vector operand (%s)", types.name_of(l.tt, operand_type))
			return INVALID_VALUE
		}
		return lower_simd_mem_binary(l, op, operand_type, type_id, x, y)
	}
	if k == .Simd && types.kind_of(l.tt, type_id) == .Simd {
		// A mask-valued comparison of a vector that is not one 16-byte XMM
		// word (8-byte SIMD lives in a GP word, wider vectors are memory
		// objects): the packed mask forms are all Vec128, so a memory-class
		// vector compares lane by lane.
		#partial switch op {
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			if value_class(l.tt, operand_type) == .Mem {
				return lower_simd_mem_mask_cmp(l, op, operand_type, type_id, x, y)
			}
			lower_failf(l, "mask comparison of %s values", types.name_of(l.tt, operand_type))
			return INVALID_VALUE
		}
	}
	if k == .String && op == .Add {
		// String '+' is concatenation, not pair arithmetic on {data, len}.
		return lower_string_concat(l, operand_type, type_id, x, y)
	}
	if k == .Bit_Set {
		if value_class(l.tt, operand_type) == .Mem {
			// Wide set: a memory object, so every operator is a word loop.
			#partial switch op {
			case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
				return lower_bitset_mem_cmp(l, op, operand_type, x, y)
			case .Add, .Or:
				return lower_bitset_mem_binary(l, operand_type, x, y, .Union)
			case .And:
				return lower_bitset_mem_binary(l, operand_type, x, y, .Intersect)
			case .Xor:
				return lower_bitset_mem_binary(l, operand_type, x, y, .Sym_Diff)
			case .Sub, .AndNot:
				return lower_bitset_mem_binary(l, operand_type, x, y, .Difference)
			}
			lower_failf(l, "unsupported bit set binary operator: %s", op)
			return INVALID_VALUE
		}
		if value_class(l.tt, operand_type) == .Pair_Int {
			// Two-word set: the words carry the set, so `+`/`-` are union and
			// difference (not pair integer add/subtract with carry), and the
			// bitwise operators combine word by word.
			#partial switch op {
			case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
				return lower_bit_set_cmp(l, op, operand_type, x, y)
			case .Add, .Or:
				return lower_bitset_pair_binary(l, operand_type, x, y, .Union)
			case .And:
				return lower_bitset_pair_binary(l, operand_type, x, y, .Intersect)
			case .Xor:
				return lower_bitset_pair_binary(l, operand_type, x, y, .Sym_Diff)
			case .Sub, .AndNot:
				return lower_bitset_pair_binary(l, operand_type, x, y, .Difference)
			}
			lower_failf(l, "unsupported bit set binary operator: %s", op)
			return INVALID_VALUE
		}
		#partial switch op {
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			return lower_bit_set_cmp(l, op, operand_type, x, y)
		case .Add:
			// One-word set algebra: '+' is union, never integer addition
			// (which carries between bits).
			return binary(&l.b, .Or, type_id, x, y)
		case .Sub:
			// '-' is difference (x &~ y), never integer subtraction (which
			// borrows between bits). Computed on the storage word: a unary
			// Not on the bit-set type itself has no selected form, and the
			// operands never carry bits outside the named range, so the
			// plain word complement is exact here.
			size := types.size_of(l.tt, resolve_distinct_type(l.tt, operand_type))
			xw := bit_set_word(l, x, size)
			yw := bit_set_word(l, y, size)
			rw := binary(&l.b, .And, types.U64, xw, unary(&l.b, .Not, types.U64, yw))
			storage := bit_set_storage_type(size)
			sw := rw
			if storage != types.U64 {
				sw = convert(&l.b, .Trunc, storage, rw)
			}
			return convert(&l.b, .Bitcast, operand_type, sw)
		}
	}
	if k == .Complex128 && (op == .Add || op == .Sub) {
		// A complex128 is a pair of f64 words (real, imag): add and subtract
		// component-wise instead of treating it as one integer.
		word := op == .Add ? Inst_Kind.FAdd : Inst_Kind.FSub
		xr := pair_lo(&l.b, types.F64, x)
		xi := pair_hi(&l.b, types.F64, x)
		yr := pair_lo(&l.b, types.F64, y)
		yi := pair_hi(&l.b, types.F64, y)
		re := binary(&l.b, word, types.F64, xr, yr)
		im := binary(&l.b, word, types.F64, xi, yi)
		return make_pair(&l.b, operand_type, re, im)
	}
	if k == .Complex64 && (op == .Add || op == .Sub) {
		// A complex64 is two packed f32 halves (real low): add them as
		// floats, not as the integer word they are stored in. (complex32
		// arithmetic is handled at the top of this procedure.)
		elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, operand_type))
		word := op == .Add ? Inst_Kind.FAdd : Inst_Kind.FSub
		re := complex_component_op(l, word, elem, complex_component(l, x, operand_type, 0), complex_component(l, y, operand_type, 0))
		im := complex_component_op(l, word, elem, complex_component(l, x, operand_type, 1), complex_component(l, y, operand_type, 1))
		return complex_pack(l, type_id, re, im)
	}
	if (k == .Complex64 || k == .Complex128) && (op == .Mul || op == .Quo) {
		// Scalar complex multiply/divide (M8.180): component formulas, never
		// the packed word's integer ops (which the selector cannot encode).
		return lower_complex_binary(l, op, operand_type, type_id, x, y)
	}
	if k == .I128 || k == .U128 {
		#partial switch op {
		case .Shl, .Shr:
			return lower_shift_pair(l, x, y, op == .Shl, signed, type_id)
		case .Mul:
			return lower_mul_pair(l, x, y, type_id)
		case .Quo:
			return lower_divmod_pair(l, x, y, false, false, signed, type_id)
		case .Rem:
			// `%` is the truncated remainder.
			return lower_divmod_pair(l, x, y, true, false, signed, type_id)
		case .Mod:
			// `%%` is the floor modulo: the remainder is adjusted to the
			// divisor's sign.
			return lower_divmod_pair(l, x, y, true, true, signed, type_id)
		}
	}
	if is_float_scalar(k) {
		#partial switch op {
		case .Add: return binary(&l.b, .FAdd, type_id, x, y)
		case .Sub: return binary(&l.b, .FSub, type_id, x, y)
		case .Mul: return binary(&l.b, .FMul, type_id, x, y)
		case .Quo: return binary(&l.b, .FDiv, type_id, x, y)
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			return fcmp(&l.b, cmp_pred(op, true), coerce_operand(l, x, operand_type), coerce_operand(l, y, operand_type))
		case:
			lower_failf(l, "unsupported float binary operator: %s", op)
			return INVALID_VALUE
		}
	}
	#partial switch op {
	case .Add: return binary(&l.b, .Add, type_id, x, y)
	case .Sub: return binary(&l.b, .Sub, type_id, x, y)
	case .Mul: return binary(&l.b, .Mul, type_id, x, y)
	case .Quo: return binary(&l.b, signed ? .SDiv : .UDiv, type_id, x, y)
	case .Rem: return binary(&l.b, signed ? .SRem : .URem, type_id, x, y)
	case .Mod:
		// `%%` is the floor modulo: the truncated remainder adjusted to the
		// divisor's sign, exactly like the direct emitter's post-idiv fixup
		// (unsigned operands need no adjustment).
		r := binary(&l.b, signed ? .SRem : .URem, type_id, x, y)
		if !signed {
			return r
		}
		zero := const_int(&l.b, type_id, 0)
		r_neg := icmp(&l.b, .Lt, types.BOOL, r, zero)
		y_neg := icmp(&l.b, .Lt, types.BOOL, y, zero)
		r_zero := icmp(&l.b, .Eq, types.BOOL, r, zero)
		sign_diff := binary(&l.b, .Xor, types.BOOL, r_neg, y_neg)
		adjust := binary(&l.b, .And, types.BOOL, sign_diff, invert_bool_if(l, r_zero, true))
		return select_value(&l.b, type_id, adjust, binary(&l.b, .Add, type_id, r, y), r)
	case .And: return binary(&l.b, .And, type_id, x, y)
	case .Or: return binary(&l.b, .Or, type_id, x, y)
	case .Xor: return binary(&l.b, .Xor, type_id, x, y)
	case .AndNot:
		not_y := unary(&l.b, .Not, type_id, y)
		return binary(&l.b, .And, type_id, x, not_y)
	case .Shl, .Shr:
		y2 := y
		if value_class(l.tt, fn_operand_type(l, y)) == .Vec128 {
			y2 = convert_value(l, y, fn_operand_type(l, y), type_id)
		} else {
			// The count is not truncated to the operand width: the direct
			// emitter compares the full count against the operand bit width
			// (a count at or above it gives zero or the sign fill).
			y2 = shift_count_value(l, y, fn_operand_type(l, y))
		}
		if l.failed {
			return INVALID_VALUE
		}
		return binary(&l.b, op == .Shl ? .Shl : (signed ? .Sar : .Shr), type_id, x, y2)
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
		// Strings and slices compare by contents (and complex values by
		// numeric value), which a 2-word ICmp cannot express: it compares the
		// data pointer and length. String and cstring compares lower to one
		// Mem_Cmp helper call (M8.127); slice equality goes through the deep
		// equality below, whose raw-element path uses the same helper.
		#partial switch k {
		case .String:
			if op == .Eq || op == .Ne {
				return lower_string_eq(l, operand_type, x, y, op == .Eq)
			}
			#partial switch op {
			case .Lt, .Le, .Gt, .Ge:
				return lower_string_cmp(l, operand_type, x, y, op)
			}
			lower_failf(l, "comparison of %s values", types.name_of(l.tt, operand_type))
			return INVALID_VALUE
		case .Slice:
			if op == .Eq || op == .Ne {
				eq := lower_deep_eq(l, operand_type, x, y)
				return invert_bool_if(l, eq, op == .Ne)
			}
			lower_failf(l, "comparison of %s values", types.name_of(l.tt, operand_type))
			return INVALID_VALUE
		case .Struct, .Array, .Union, .Complex128, .Matrix, .Simd, .Quaternion64, .Quaternion128, .Quaternion256, .Dynamic:
			if op == .Eq || op == .Ne {
				eq := lower_deep_eq(l, operand_type, x, y)
				return invert_bool_if(l, eq, op == .Ne)
			}
			lower_failf(l, "comparison of %s values", types.name_of(l.tt, operand_type))
			return INVALID_VALUE
		case .Complex64:
			if op == .Eq || op == .Ne {
				eq := lower_complex_eq_value(l, operand_type, x, y)
				if l.failed {
					return INVALID_VALUE
				}
				return invert_bool_if(l, eq, op == .Ne)
			}
			lower_failf(l, "comparison of %s values", types.name_of(l.tt, operand_type))
			return INVALID_VALUE
		case .CString:
			// A cstring/cstring16 compares by content (nil first, then
			// units until NUL: bytes, or 16-bit units for cstring16).
			return lower_cstring_cmp(l, operand_type, x, y, op)
		}
		xa := coerce_operand(l, x, operand_type)
		ya := coerce_operand(l, y, operand_type)
		if is_boolean_type(l.tt, operand_type) {
			// A bool byte is truthy, not just 0/1 (transmute can make it 2):
			// canonicalize both sides before comparing, like the direct
			// emitter's test + setne.
			zero := zero_value(l, operand_type)
			xa = icmp(&l.b, .Ne, types.BOOL, xa, zero)
			ya = icmp(&l.b, .Ne, types.BOOL, ya, zero)
		}
		return icmp(&l.b, cmp_pred(op, signed), type_id, xa, ya)
	case:
		lower_failf(l, "unsupported binary operator: %s", op)
		return INVALID_VALUE
	}
}

// pair_word_ptr addresses word `w` of a 16-byte pair temp.
@(private)
pair_word_ptr :: proc(l: ^Lowerer, slot: Value_ID, w: int) -> Value_ID {
	return field_ptr(&l.b, slot, w * 8, types.add_pointer(l.tt, types.U64))
}

// pair_temp allocates and zeroes a 16-byte pair temp.
@(private)
pair_temp :: proc(l: ^Lowerer) -> Value_ID {
	slot := alloca_raw(&l.b, 16, 8)
	mem_zero(&l.b, slot, 16)
	return slot
}

// negate_pair_temp stores -slot back into slot (two's complement).
@(private)
negate_pair_temp :: proc(l: ^Lowerer, slot: Value_ID) {
	lo := load(&l.b, pair_word_ptr(l, slot, 0), types.U64)
	hi := load(&l.b, pair_word_ptr(l, slot, 1), types.U64)
	zero := const_int(&l.b, types.U64, 0)
	store(&l.b, pair_word_ptr(l, slot, 0), binary(&l.b, .Sub, types.U64, zero, lo))
	carry := icmp(&l.b, .Ne, types.BOOL, lo, zero)
	store(&l.b, pair_word_ptr(l, slot, 1), binary(&l.b, .Sub, types.U64, binary(&l.b, .Sub, types.U64, zero, hi), convert(&l.b, .Ext, types.U64, carry)))
}

// lower_divmod_pair divides two 128-bit integers with a restoring long
// division (the direct emitter's shift-subtract loop): signed operands are
// made positive first and the quotient/remainder signs are restored after,
// with Odin's remainder adjustment for `%`. A zero divisor faults like the
// hardware divide error the direct emitter forces.
@(private)
lower_divmod_pair :: proc(l: ^Lowerer, x, y: Value_ID, want_rem, floor_mod, signed: bool, type_id: types.ID) -> Value_ID {
	t1 := pair_temp(l)
	t2 := pair_temp(l)
	store(&l.b, pair_word_ptr(l, t1, 0), pair_lo(&l.b, types.U64, x))
	store(&l.b, pair_word_ptr(l, t1, 1), pair_hi(&l.b, types.U64, x))
	store(&l.b, pair_word_ptr(l, t2, 0), pair_lo(&l.b, types.U64, y))
	store(&l.b, pair_word_ptr(l, t2, 1), pair_hi(&l.b, types.U64, y))
	zero := const_int(&l.b, types.U64, 0)
	neg_a: Value_ID = const_int(&l.b, types.BOOL, 0)
	neg_b: Value_ID = const_int(&l.b, types.BOOL, 0)
	if signed {
		hi_a := load(&l.b, pair_word_ptr(l, t1, 1), types.U64)
		neg_a = icmp(&l.b, .Lt, types.BOOL, as_type(l, hi_a, types.I64), const_int(&l.b, types.I64, 0))
		neg_bb := create_block(&l.b)
		pos_bb := create_block(&l.b)
		cond_br(&l.b, neg_a, neg_bb, pos_bb)
		open_block(l, neg_bb)
		negate_pair_temp(l, t1)
		br(&l.b, pos_bb)
		open_block(l, pos_bb)
		hi_b := load(&l.b, pair_word_ptr(l, t2, 1), types.U64)
		neg_b = icmp(&l.b, .Lt, types.BOOL, as_type(l, hi_b, types.I64), const_int(&l.b, types.I64, 0))
		neg2_bb := create_block(&l.b)
		pos2_bb := create_block(&l.b)
		cond_br(&l.b, neg_b, neg2_bb, pos2_bb)
		open_block(l, neg2_bb)
		negate_pair_temp(l, t2)
		br(&l.b, pos2_bb)
		open_block(l, pos2_bb)
	}
	// Divisor == 0 follows -integer-division-by-zero: ud2 under the default
	// trap, or the mode's defined quotient/remainder written to the result
	// slots before the shared sign fixup. t1/t2 hold the magnitudes.
	r := pair_temp(l)
	q := pair_temp(l)
	fix_bb := create_block(&l.b)
	fix_after_sign := create_block(&l.b)
	divisor := binary(&l.b, .Or, types.U64, load(&l.b, pair_word_ptr(l, t2, 0), types.U64), load(&l.b, pair_word_ptr(l, t2, 1), types.U64))
	fault_bb := create_block(&l.b)
	ok_bb := create_block(&l.b)
	cond_br(&l.b, icmp(&l.b, .Eq, types.BOOL, divisor, zero), fault_bb, ok_bb)
	open_block(l, fault_bb)
	switch checked.int_div_zero_mode {
	case .Trap:
		unreachable(&l.b)
		l.terminated = true
	case .Zero, .Self, .AllBits:
		if want_rem {
			switch checked.int_div_zero_mode {
			case .Self:
				store(&l.b, pair_word_ptr(l, r, 0), zero)
				store(&l.b, pair_word_ptr(l, r, 1), zero)
			case .Zero, .AllBits:
				store(&l.b, pair_word_ptr(l, r, 0), load(&l.b, pair_word_ptr(l, t1, 0), types.U64))
				store(&l.b, pair_word_ptr(l, r, 1), load(&l.b, pair_word_ptr(l, t1, 1), types.U64))
			case .Trap:
				unreachable(&l.b)
			}
		} else {
			switch checked.int_div_zero_mode {
			case .Zero:
				store(&l.b, pair_word_ptr(l, q, 0), zero)
				store(&l.b, pair_word_ptr(l, q, 1), zero)
			case .Self:
				store(&l.b, pair_word_ptr(l, q, 0), load(&l.b, pair_word_ptr(l, t1, 0), types.U64))
				store(&l.b, pair_word_ptr(l, q, 1), load(&l.b, pair_word_ptr(l, t1, 1), types.U64))
			case .AllBits:
				ones := const_int(&l.b, types.U64, ~u64(0))
				store(&l.b, pair_word_ptr(l, q, 0), ones)
				store(&l.b, pair_word_ptr(l, q, 1), ones)
			case .Trap:
				unreachable(&l.b)
			}
		}
		// The all-bits quotient is the edge value itself: no sign fixup.
		if checked.int_div_zero_mode == .AllBits && !want_rem {
			br(&l.b, fix_after_sign)
		} else {
			br(&l.b, fix_bb)
		}
	}
	open_block(l, ok_bb)
	// Restoring division: 128 iterations of shift, compare, conditional
	// subtract.
	n := pair_temp(l)
	blit(&l.b, n, t1, 16)
	iter := alloca(&l.b, types.U64)
	store(&l.b, iter, const_int(&l.b, types.U64, 128))
	loop_bb := create_block(&l.b)
	sub_bb := create_block(&l.b)
	less_bb := create_block(&l.b)
	next_bb := create_block(&l.b)
	br(&l.b, loop_bb)
	open_block(l, loop_bb)
	{
		n_lo := load(&l.b, pair_word_ptr(l, n, 0), types.U64)
		n_hi := load(&l.b, pair_word_ptr(l, n, 1), types.U64)
		top := binary(&l.b, .Shr, types.U64, n_hi, const_int(&l.b, types.U64, 63))
		r_lo := load(&l.b, pair_word_ptr(l, r, 0), types.U64)
		r_hi := load(&l.b, pair_word_ptr(l, r, 1), types.U64)
		store(&l.b, pair_word_ptr(l, r, 0), binary(&l.b, .Or, types.U64, binary(&l.b, .Shl, types.U64, r_lo, const_int(&l.b, types.U64, 1)), top))
		store(&l.b, pair_word_ptr(l, r, 1), binary(&l.b, .Or, types.U64, binary(&l.b, .Shl, types.U64, r_hi, const_int(&l.b, types.U64, 1)), binary(&l.b, .Shr, types.U64, r_lo, const_int(&l.b, types.U64, 63))))
		store(&l.b, pair_word_ptr(l, n, 0), binary(&l.b, .Shl, types.U64, n_lo, const_int(&l.b, types.U64, 1)))
		store(&l.b, pair_word_ptr(l, n, 1), binary(&l.b, .Or, types.U64, binary(&l.b, .Shl, types.U64, n_hi, const_int(&l.b, types.U64, 1)), binary(&l.b, .Shr, types.U64, n_lo, const_int(&l.b, types.U64, 63))))
		t2_lo := load(&l.b, pair_word_ptr(l, t2, 0), types.U64)
		t2_hi := load(&l.b, pair_word_ptr(l, t2, 1), types.U64)
		r_lo = load(&l.b, pair_word_ptr(l, r, 0), types.U64)
		r_hi = load(&l.b, pair_word_ptr(l, r, 1), types.U64)
		gt := icmp(&l.b, .Ugt, types.BOOL, r_hi, t2_hi)
		eq_hi := icmp(&l.b, .Eq, types.BOOL, r_hi, t2_hi)
		ge_lo := icmp(&l.b, .Uge, types.BOOL, r_lo, t2_lo)
		ge := binary(&l.b, .Or, types.BOOL, gt, binary(&l.b, .And, types.BOOL, eq_hi, ge_lo))
		cond_br(&l.b, ge, sub_bb, less_bb)
	}
	open_block(l, sub_bb)
	{
		r_lo := load(&l.b, pair_word_ptr(l, r, 0), types.U64)
		r_hi := load(&l.b, pair_word_ptr(l, r, 1), types.U64)
		t2_lo := load(&l.b, pair_word_ptr(l, t2, 0), types.U64)
		t2_hi := load(&l.b, pair_word_ptr(l, t2, 1), types.U64)
		store(&l.b, pair_word_ptr(l, r, 0), binary(&l.b, .Sub, types.U64, r_lo, t2_lo))
		borrow := icmp(&l.b, .Ult, types.BOOL, r_lo, t2_lo)
		store(&l.b, pair_word_ptr(l, r, 1), binary(&l.b, .Sub, types.U64, binary(&l.b, .Sub, types.U64, r_hi, t2_hi), convert(&l.b, .Ext, types.U64, borrow)))
		q_lo := load(&l.b, pair_word_ptr(l, q, 0), types.U64)
		q_hi := load(&l.b, pair_word_ptr(l, q, 1), types.U64)
		store(&l.b, pair_word_ptr(l, q, 0), binary(&l.b, .Or, types.U64, binary(&l.b, .Shl, types.U64, q_lo, const_int(&l.b, types.U64, 1)), const_int(&l.b, types.U64, 1)))
		store(&l.b, pair_word_ptr(l, q, 1), binary(&l.b, .Or, types.U64, binary(&l.b, .Shl, types.U64, q_hi, const_int(&l.b, types.U64, 1)), binary(&l.b, .Shr, types.U64, q_lo, const_int(&l.b, types.U64, 63))))
		br(&l.b, next_bb)
	}
	open_block(l, less_bb)
	{
		q_lo := load(&l.b, pair_word_ptr(l, q, 0), types.U64)
		q_hi := load(&l.b, pair_word_ptr(l, q, 1), types.U64)
		store(&l.b, pair_word_ptr(l, q, 0), binary(&l.b, .Shl, types.U64, q_lo, const_int(&l.b, types.U64, 1)))
		store(&l.b, pair_word_ptr(l, q, 1), binary(&l.b, .Or, types.U64, binary(&l.b, .Shl, types.U64, q_hi, const_int(&l.b, types.U64, 1)), binary(&l.b, .Shr, types.U64, q_lo, const_int(&l.b, types.U64, 63))))
		br(&l.b, next_bb)
	}
	sub_done := create_block(&l.b)
	open_block(l, next_bb)
	{
		left := binary(&l.b, .Sub, types.U64, load(&l.b, iter, types.U64), const_int(&l.b, types.U64, 1))
		store(&l.b, iter, left)
		cond_br(&l.b, icmp(&l.b, .Ne, types.BOOL, left, zero), loop_bb, sub_done)
	}
	open_block(l, sub_done)
	br(&l.b, fix_bb)
	open_block(l, fix_bb)
	if signed {
		// The quotient is negative when exactly one operand was; the
		// remainder takes the dividend's sign, and `%` re-adds the divisor
		// magnitude when the signs differed (Odin's floor-modulo rule).
		q_neg := binary(&l.b, .Xor, types.BOOL, neg_a, neg_b)
		q_fix := create_block(&l.b)
		q_done := create_block(&l.b)
		cond_br(&l.b, q_neg, q_fix, q_done)
		open_block(l, q_fix)
		negate_pair_temp(l, q)
		br(&l.b, q_done)
		open_block(l, q_done)
		r_fix := create_block(&l.b)
		r_done := create_block(&l.b)
		cond_br(&l.b, neg_a, r_fix, r_done)
		open_block(l, r_fix)
		negate_pair_temp(l, r)
		br(&l.b, r_done)
		open_block(l, r_done)
		if floor_mod {
			nonzero_r := binary(&l.b, .Or, types.U64, load(&l.b, pair_word_ptr(l, r, 0), types.U64), load(&l.b, pair_word_ptr(l, r, 1), types.U64))
			adjust := binary(&l.b, .And, types.BOOL, q_neg, icmp(&l.b, .Ne, types.BOOL, nonzero_r, zero))
			adj_bb := create_block(&l.b)
			adj_done := create_block(&l.b)
			cond_br(&l.b, adjust, adj_bb, adj_done)
			open_block(l, adj_bb)
			{
				lo := load(&l.b, pair_word_ptr(l, r, 0), types.U64)
				hi := load(&l.b, pair_word_ptr(l, r, 1), types.U64)
				t2_lo := load(&l.b, pair_word_ptr(l, t2, 0), types.U64)
				t2_hi := load(&l.b, pair_word_ptr(l, t2, 1), types.U64)
				// divisor was negative: r -= |b|, else r += |b|
				sum_lo := binary(&l.b, .Add, types.U64, lo, t2_lo)
				carry := icmp(&l.b, .Ult, types.BOOL, sum_lo, lo)
				sum_hi := binary(&l.b, .Add, types.U64, binary(&l.b, .Add, types.U64, hi, t2_hi), convert(&l.b, .Ext, types.U64, carry))
				dif_lo := binary(&l.b, .Sub, types.U64, lo, t2_lo)
				borrow := icmp(&l.b, .Ult, types.BOOL, lo, t2_lo)
				dif_hi := binary(&l.b, .Sub, types.U64, binary(&l.b, .Sub, types.U64, hi, t2_hi), convert(&l.b, .Ext, types.U64, borrow))
				store(&l.b, pair_word_ptr(l, r, 0), select_value(&l.b, types.U64, neg_b, dif_lo, sum_lo))
				store(&l.b, pair_word_ptr(l, r, 1), select_value(&l.b, types.U64, neg_b, dif_hi, sum_hi))
			}
			br(&l.b, adj_done)
			open_block(l, adj_done)
		}
	}
	br(&l.b, fix_after_sign)
	open_block(l, fix_after_sign)
	slot := want_rem ? r : q
	return make_pair(&l.b, type_id, load(&l.b, pair_word_ptr(l, slot, 0), types.U64), load(&l.b, pair_word_ptr(l, slot, 1), types.U64))
}

// lower_not_pair complements both words of a 128-bit value.
@(private)
lower_not_pair :: proc(l: ^Lowerer, x: Value_ID, type_id: types.ID) -> Value_ID {
	ones := const_int(&l.b, types.U64, ~u64(0))
	lo := binary(&l.b, .Xor, types.U64, pair_lo(&l.b, types.U64, x), ones)
	hi := binary(&l.b, .Xor, types.U64, pair_hi(&l.b, types.U64, x), ones)
	return make_pair(&l.b, type_id, lo, hi)
}

// umul_hi returns the high 64 bits of a 64x64 unsigned product, decomposed
// into 32-bit halves (the MIR has no mul-high instruction).
@(private)
umul_hi :: proc(l: ^Lowerer, a, b: Value_ID) -> Value_ID {
	mask := const_int(&l.b, types.U64, 0xffffffff)
	a0 := binary(&l.b, .And, types.U64, a, mask)
	a1 := binary(&l.b, .Shr, types.U64, a, const_int(&l.b, types.U64, 32))
	b0 := binary(&l.b, .And, types.U64, b, mask)
	b1 := binary(&l.b, .Shr, types.U64, b, const_int(&l.b, types.U64, 32))
	w0 := binary(&l.b, .Mul, types.U64, a0, b0)
	t := binary(&l.b, .Add, types.U64, binary(&l.b, .Mul, types.U64, a1, b0), binary(&l.b, .Shr, types.U64, w0, const_int(&l.b, types.U64, 32)))
	w1 := binary(&l.b, .And, types.U64, t, mask)
	w2 := binary(&l.b, .Shr, types.U64, t, const_int(&l.b, types.U64, 32))
	w1 = binary(&l.b, .Add, types.U64, binary(&l.b, .Mul, types.U64, a0, b1), w1)
	return binary(&l.b, .Add, types.U64,
		binary(&l.b, .Add, types.U64, binary(&l.b, .Mul, types.U64, a1, b1), w2),
		binary(&l.b, .Shr, types.U64, w1, const_int(&l.b, types.U64, 32)))
}

// lower_mul_pair multiplies two 128-bit integers keeping the low 128 bits,
// the same schoolbook sequence as the direct emitter's Mul (low product plus
// the cross terms and the high half of the low product).
@(private)
lower_mul_pair :: proc(l: ^Lowerer, x, y: Value_ID, type_id: types.ID) -> Value_ID {
	x_lo := pair_lo(&l.b, types.U64, x)
	x_hi := pair_hi(&l.b, types.U64, x)
	y_lo := pair_lo(&l.b, types.U64, y)
	y_hi := pair_hi(&l.b, types.U64, y)
	lo := binary(&l.b, .Mul, types.U64, x_lo, y_lo)
	hi := umul_hi(l, x_lo, y_lo)
	hi = binary(&l.b, .Add, types.U64, hi, binary(&l.b, .Mul, types.U64, x_lo, y_hi))
	hi = binary(&l.b, .Add, types.U64, hi, binary(&l.b, .Mul, types.U64, x_hi, y_lo))
	return make_pair(&l.b, type_id, lo, hi)
}

// lower_shift_pair shifts a 128-bit integer pair, word by word exactly like
// the direct emitter's emit_int128_binary: a constant count picks the same
// word sequence at compile time, a dynamic count branches on the count (0,
// >= 128, >= 64, else) and joins the two result words with phis. Counts at or
// above 128 saturate (zero, or the sign fill for a signed right shift). A
// 2-word count is read as one unsigned 128-bit number: a nonzero high word
// saturates exactly like a low word >= 128 (the direct emitter's compound
// and literal paths, and the oracle).
@(private)
lower_shift_pair :: proc(l: ^Lowerer, x, count: Value_ID, is_left, signed: bool, type_id: types.ID) -> Value_ID {
	count_ty := fn_operand_type(l, count)
	pair_count := value_class(l.tt, count_ty) == .Pair_Int
	if pair_count {
		ck := types.kind_of(l.tt, resolve_distinct_type(l.tt, count_ty))
		if ck != .I128 && ck != .U128 {
			lower_failf(l, "128-bit shift by a 2-word count of type %s", types.name_of(l.tt, count_ty))
			return INVALID_VALUE
		}
	}
	lo := pair_lo(&l.b, types.U64, x)
	hi := pair_hi(&l.b, types.U64, x)
	zero := const_int(&l.b, types.U64, 0)
	cv := l.fn.values[int(count)]
	is_const := !pair_count && cv.inst != max(u32) && l.fn.insts[int(cv.inst)].kind == .Const_Int
	if is_const {
		cnt := l.fn.insts[int(cv.inst)].int_value
		if cnt == 0 {
			return x
		}
		if cnt >= 128 {
			if !is_left && signed {
				fill := binary(&l.b, .Sar, types.U64, hi, const_int(&l.b, types.U64, 63))
				return make_pair(&l.b, type_id, fill, fill)
			}
			return make_pair(&l.b, type_id, zero, zero)
		}
		lo2, hi2: Value_ID
		if !is_left {
			if cnt >= 64 {
				lo2 = hi
				if cnt > 64 {
					lo2 = binary(&l.b, signed ? .Sar : .Shr, types.U64, hi, const_int(&l.b, types.U64, cnt - 64))
				}
				hi2 = signed ? binary(&l.b, .Sar, types.U64, hi, const_int(&l.b, types.U64, 63)) : zero
			} else {
				hi2 = binary(&l.b, signed ? .Sar : .Shr, types.U64, hi, const_int(&l.b, types.U64, cnt))
				carry := binary(&l.b, .Shl, types.U64, hi, const_int(&l.b, types.U64, 64 - cnt))
				lo2 = binary(&l.b, .Or, types.U64, binary(&l.b, .Shr, types.U64, lo, const_int(&l.b, types.U64, cnt)), carry)
			}
		} else if cnt >= 64 {
			hi2 = lo
			if cnt > 64 {
				hi2 = binary(&l.b, .Shl, types.U64, lo, const_int(&l.b, types.U64, cnt - 64))
			}
			lo2 = zero
		} else {
			lo2 = binary(&l.b, .Shl, types.U64, lo, const_int(&l.b, types.U64, cnt))
			carry := binary(&l.b, .Shr, types.U64, lo, const_int(&l.b, types.U64, 64 - cnt))
			hi2 = binary(&l.b, .Or, types.U64, binary(&l.b, .Shl, types.U64, hi, const_int(&l.b, types.U64, cnt)), carry)
		}
		return make_pair(&l.b, type_id, lo2, hi2)
	}

	// Dynamic count: the direct emitter's branch sequence, joined by phis.
	// A 2-word count contributes its low word as `n` and its high word to the
	// zero/saturate tests: the count is zero only when both words are, and a
	// nonzero high word saturates even when the low word is small.
	n: Value_ID
	cnt_hi := INVALID_VALUE
	if pair_count {
		n = pair_lo(&l.b, types.U64, count)
		cnt_hi = pair_hi(&l.b, types.U64, count)
	} else {
		n = convert_value(l, count, count_ty, types.U64)
		if l.failed {
			return INVALID_VALUE
		}
	}
	head := l.b.current
	done := create_block(&l.b)
	nz := create_block(&l.b)
	sat := create_block(&l.b)
	lt128 := create_block(&l.b)
	ge64 := create_block(&l.b)
	lt64 := create_block(&l.b)
	is_zero := icmp(&l.b, .Eq, types.BOOL, n, zero)
	if pair_count {
		is_zero = binary(&l.b, .And, types.BOOL, is_zero, icmp(&l.b, .Eq, types.BOOL, cnt_hi, zero))
	}
	cond_br(&l.b, is_zero, done, nz)
	open_block(l, nz)
	sat_cond := icmp(&l.b, .Ge, types.BOOL, n, const_int(&l.b, types.U64, 128))
	if pair_count {
		sat_cond = binary(&l.b, .Or, types.BOOL, icmp(&l.b, .Ne, types.BOOL, cnt_hi, zero), sat_cond)
	}
	cond_br(&l.b, sat_cond, sat, lt128)
	open_block(l, sat)
	sat_lo: Value_ID
	sat_hi: Value_ID
	if !is_left && signed {
		sat_hi = binary(&l.b, .Sar, types.U64, hi, const_int(&l.b, types.U64, 63))
		sat_lo = sat_hi
	} else {
		sat_lo = zero
		sat_hi = zero
	}
	br(&l.b, done)
	open_block(l, lt128)
	cond_br(&l.b, icmp(&l.b, .Ge, types.BOOL, n, const_int(&l.b, types.U64, 64)), ge64, lt64)
	open_block(l, ge64)
	m := binary(&l.b, .Sub, types.U64, n, const_int(&l.b, types.U64, 64))
	g64_lo: Value_ID
	g64_hi: Value_ID
	if is_left {
		g64_lo = zero
		g64_hi = binary(&l.b, .Shl, types.U64, lo, m)
	} else if signed {
		g64_lo = binary(&l.b, .Sar, types.U64, hi, m)
		g64_hi = binary(&l.b, .Sar, types.U64, hi, const_int(&l.b, types.U64, 63))
	} else {
		g64_lo = binary(&l.b, .Shr, types.U64, hi, m)
		g64_hi = zero
	}
	br(&l.b, done)
	open_block(l, lt64)
	reverse := binary(&l.b, .Sub, types.U64, const_int(&l.b, types.U64, 64), n)
	l64_lo: Value_ID
	l64_hi: Value_ID
	if is_left {
		l64_lo = binary(&l.b, .Shl, types.U64, lo, n)
		l64_hi = binary(&l.b, .Or, types.U64, binary(&l.b, .Shl, types.U64, hi, n), binary(&l.b, .Shr, types.U64, lo, reverse))
	} else {
		l64_lo = binary(&l.b, .Or, types.U64, binary(&l.b, .Shr, types.U64, lo, n), binary(&l.b, .Shl, types.U64, hi, reverse))
		l64_hi = binary(&l.b, signed ? .Sar : .Shr, types.U64, hi, n)
	}
	br(&l.b, done)
	open_block(l, done)
	out_lo := phi(&l.b, types.U64, []Value_ID{lo, sat_lo, g64_lo, l64_lo}, []Block_ID{head, sat, ge64, lt64})
	out_hi := phi(&l.b, types.U64, []Value_ID{hi, sat_hi, g64_hi, l64_hi}, []Block_ID{head, sat, ge64, lt64})
	return make_pair(&l.b, type_id, out_lo, out_hi)
}

@(private)
lower_compound :: proc(l: ^Lowerer, op: checked.Assign_Op, type_id: types.ID, x, y: Value_ID) -> Value_ID {
	// Map the assignment operator onto its binary form and share the binary
	// lowering: it owns the pair-class handling (128-bit division, shifts,
	// multiply, complex add/sub), which a raw IR binary would bypass.
	bop: checked.Binary_Op
	#partial switch op {
	case .Add: bop = .Add
	case .Sub: bop = .Sub
	case .Mul: bop = .Mul
	case .Quo: bop = .Quo
	case .Rem: bop = .Rem
	case .Mod: bop = .Mod
	case .And: bop = .And
	case .Or: bop = .Or
	case .Xor: bop = .Xor
	case .AndNot: bop = .AndNot
	case .Shl: bop = .Shl
	case .Shr: bop = .Shr
	case:
		lower_failf(l, "unsupported compound assignment: %s", op)
		return INVALID_VALUE
	}
	return lower_binary(l, bop, type_id, type_id, x, y)
}

// lower_short_circuit lowers `a && b` / `a || b` into branches and a phi.
@(private)
lower_short_circuit :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	left := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	join := create_block(&l.b)
	result := INVALID_VALUE
	if e.binary_op == .LAnd {
		rhs_bb := create_block(&l.b)
		false_bb := create_block(&l.b)
		cond_br(&l.b, left, rhs_bb, false_bb)

		switch_block(&l.b, rhs_bb)
		l.terminated = false
		right := lower_expr(l, e.right)
		if l.failed {
			return INVALID_VALUE
		}
		rhs_end := l.b.current
		br(&l.b, join)

		switch_block(&l.b, false_bb)
		l.terminated = false
		false_v := const_int(&l.b, e.type, 0)
		br(&l.b, join)

		switch_block(&l.b, join)
		l.terminated = false
		result = phi(&l.b, e.type, []Value_ID{right, false_v}, []Block_ID{rhs_end, false_bb})
	} else {
		true_bb := create_block(&l.b)
		rhs_bb := create_block(&l.b)
		cond_br(&l.b, left, true_bb, rhs_bb)

		switch_block(&l.b, true_bb)
		l.terminated = false
		true_v := const_int(&l.b, e.type, 1)
		br(&l.b, join)

		switch_block(&l.b, rhs_bb)
		l.terminated = false
		right := lower_expr(l, e.right)
		if l.failed {
			return INVALID_VALUE
		}
		rhs_end := l.b.current
		br(&l.b, join)

		switch_block(&l.b, join)
		l.terminated = false
		result = phi(&l.b, e.type, []Value_ID{true_v, right}, []Block_ID{true_bb, rhs_end})
	}
	return result
}

// bit_set_storage_type is the integer type that exactly covers a bit set of
// `size` bytes (a bit set is stored as the smallest unsigned integer that
// fits).
@(private)
bit_set_storage_type :: proc(size: int) -> types.ID {
	if size <= 1 {
		return types.U8
	}
	if size <= 2 {
		return types.U16
	}
	if size <= 4 {
		return types.U32
	}
	return types.U64
}

// find_context_init finds the runtime procedure that builds a default
// context value (the direct emitter's find_context_init_proc).
@(private)
find_context_init :: proc(l: ^Lowerer, ctx_ty: types.ID) -> int {
	for &p, i in l.program.procs {
		if p.is_foreign || p.has_context || p.param_count != 0 || len(p.returns) != 1 {
			continue
		}
		if p.returns[0].type != ctx_ty {
			continue
		}
		if len(p.name) >= 15 && p.name[len(p.name) - 15:] == "default_context" {
			return i
		}
	}
	return -1
}

@(private)
resolve_distinct_type :: proc(tt: ^types.Table, ty: types.ID) -> types.ID {
	t := ty
	for types.is_distinct(tt, t) {
		next := types.elem_of(tt, t)
		if next == t {
			break
		}
		t = next
	}
	return t
}

@(private)
invert_bool_if :: proc(l: ^Lowerer, v: Value_ID, invert: bool) -> Value_ID {
	if !invert {
		return v
	}
	one := const_int(&l.b, types.BOOL, 1)
	return binary(&l.b, .Xor, types.BOOL, v, one)
}

// branch_if_mismatch branches to fail_bb when `mismatch` is true and continues
// in a fresh block otherwise (the standard early-exit shape of deep equality).
@(private)
eq_branch_if_mismatch :: proc(l: ^Lowerer, mismatch: Value_ID, fail_bb: Block_ID) {
	cont := create_block(&l.b)
	cond_br(&l.b, mismatch, fail_bb, cont)
	switch_block(&l.b, cont)
	l.terminated = false
}

// lower_complex_eq_value compares two complex values by numeric value: each
// component with IEEE float equality (NaN never equal, +0 equals -0), matching
// the reference's `==` and the direct emitter. complex64 halves are packed f32
// components, complex128 is a pair of f64 words.
@(private)
lower_complex_eq_value :: proc(l: ^Lowerer, ty: types.ID, x, y: Value_ID) -> Value_ID {
	elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, ty))
	if types.kind_of(l.tt, elem) == .F16 {
		// complex32 equality keeps its precise decline (M8.164): its
		// comparisons are not part of the 8-byte complex work here.
		lower_failf(l, "comparison of %s values", types.name_of(l.tt, ty))
		return INVALID_VALUE
	}
	xr := complex_component(l, x, ty, 0)
	yr := complex_component(l, y, ty, 0)
	xi := complex_component(l, x, ty, 1)
	yi := complex_component(l, y, ty, 1)
	re_eq := fcmp(&l.b, .Eq, xr, yr)
	im_eq := fcmp(&l.b, .Eq, xi, yi)
	return binary(&l.b, .And, types.BOOL, re_eq, im_eq)
}

// lower_deep_eq emits a content comparison of two values of any aggregate /
// content-compared type and returns a bool. On mismatch the emitted code
// branches to a shared fail block, mirroring the direct emitter's
// emit_deep_eq early-exit structure.
@(private)
lower_deep_eq :: proc(l: ^Lowerer, ty: types.ID, x, y: Value_ID) -> Value_ID {
	one_b := const_int(&l.b, types.BOOL, 1)
	zero_b := const_int(&l.b, types.BOOL, 0)
	fail_bb := create_block(&l.b)
	lower_eq_value_check(l, ty, x, y, fail_bb)
	if l.failed {
		return INVALID_VALUE
	}
	success_end := l.b.current
	join_bb := create_block(&l.b)
	br(&l.b, join_bb)
	switch_block(&l.b, fail_bb)
	l.terminated = false
	br(&l.b, join_bb)
	switch_block(&l.b, join_bb)
	l.terminated = false
	return phi(&l.b, types.BOOL, []Value_ID{one_b, zero_b}, []Block_ID{success_end, fail_bb})
}

// lower_eq_helper_check compares two objects at addresses by one call to
// the per-type equality helper (the Deep_Eq IR op, selected to the direct
// emitter's ensure_type_equal helper) and branches to fail_bb on a zero
// result. This is the cut-over for cyclic type graphs, where the inline
// expansion below would recurse at compile time forever.
@(private)
lower_eq_helper_check :: proc(l: ^Lowerer, ty: types.ID, x_addr, y_addr: Value_ID, fail_bb: Block_ID) {
	eq := deep_eq(&l.b, ty, x_addr, y_addr)
	ne := icmp(&l.b, .Eq, types.BOOL, eq, const_int(&l.b, types.INT, 0))
	eq_branch_if_mismatch(l, ne, fail_bb)
}

// lower_eq_addr_check compares two objects at addresses x_addr / y_addr of
// type `ty`: aggregate kinds recurse at the addresses, value kinds load both
// operands and compare the values. The type is tracked on the expansion
// path (eq_stack): a repeat (or the depth cap) cuts over to the per-type
// equality helper instead of recursing forever on a cyclic type graph.
@(private)
lower_eq_addr_check :: proc(l: ^Lowerer, ty: types.ID, x_addr, y_addr: Value_ID, fail_bb: Block_ID) {
	if l.failed {
		return
	}
	base := resolve_distinct_type(l.tt, ty)
	cycle := l.eq_depth >= len(l.eq_stack)
	if !cycle {
		for i in 0 ..< l.eq_depth {
			if l.eq_stack[i] == base {
				cycle = true
				break
			}
		}
	}
	if cycle {
		lower_eq_helper_check(l, base, x_addr, y_addr, fail_bb)
		return
	}
	l.eq_stack[l.eq_depth] = base
	l.eq_depth += 1
	lower_eq_addr_check_inner(l, ty, x_addr, y_addr, fail_bb)
	l.eq_depth -= 1
}

@(private)
lower_eq_addr_check_inner :: proc(l: ^Lowerer, ty: types.ID, x_addr, y_addr: Value_ID, fail_bb: Block_ID) {
	if l.failed {
		return
	}
	base := resolve_distinct_type(l.tt, ty)
	kind := types.kind_of(l.tt, base)
	cls := value_class(l.tt, base)
	if cls == .Mem {
		lower_eq_mem_check(l, base, x_addr, y_addr, fail_bb)
		return
	}
	if kind == .Simd {
		// 16-byte SIMD at an address: compare the lanes in place.
		lower_eq_simd_check(l, base, x_addr, y_addr, fail_bb)
		return
	}
	if cls == .Pair_Float {
		// Complex128: two f64 components at offsets 0 and 8.
		f64_ptr := types.add_pointer(l.tt, types.F64)
		for off in ([2]int{0, 8}) {
			xp := field_ptr(&l.b, x_addr, off, f64_ptr)
			yp := field_ptr(&l.b, y_addr, off, f64_ptr)
			xv := load(&l.b, xp, types.F64)
			yv := load(&l.b, yp, types.F64)
			ne := fcmp(&l.b, .Ne, xv, yv)
			eq_branch_if_mismatch(l, ne, fail_bb)
		}
		return
	}
	xv := load(&l.b, x_addr, ty)
	yv := load(&l.b, y_addr, ty)
	if l.failed {
		return
	}
	lower_eq_value_check(l, ty, xv, yv, fail_bb)
}

// lower_eq_value_check compares two values x and y of type `ty` (aggregates
// are represented by their addresses) on the content semantics of the direct
// emitter's emit_deep_eq: on mismatch it branches to fail_bb; on success the
// current block continues.
@(private)
lower_eq_value_check :: proc(l: ^Lowerer, ty: types.ID, x, y: Value_ID, fail_bb: Block_ID) {
	if l.failed {
		return
	}
	base := resolve_distinct_type(l.tt, ty)
	kind := types.kind_of(l.tt, base)
	cls := value_class(l.tt, base)
	if cls == .Mem {
		lower_eq_mem_check(l, base, x, y, fail_bb)
		return
	}
	if kind == .Complex64 {
		eq := lower_complex_eq_value(l, ty, x, y)
		if l.failed {
			return
		}
		ne := icmp(&l.b, .Eq, types.BOOL, eq, const_int(&l.b, types.BOOL, 0))
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	if kind == .F16 {
		// Half fields widen to f32 (exact) and compare IEEE-style, like the
		// direct emitter's .F16 deep-equality case and the lane check in
		// lower_eq_scalar_check below: NaN never equals, -0.0 equals 0.0.
		xf := convert(&l.b, .FPExt, types.F32, x)
		yf := convert(&l.b, .FPExt, types.F32, y)
		ne := fcmp(&l.b, .Ne, xf, yf)
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	if kind == .Bit_Set && cls == .Int {
		// A one-word set compares as its masked storage word (bit_set_eq),
		// not as a raw ICmp on the set type: selection rightly declines
		// ICmp on a Bit_Set operand type (M8.156).
		ne := invert_bool_if(l, bit_set_eq(l, x, y, ty), true)
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	if kind == .CString {
		// C strings compare by content (nil only equals nil), matching the
		// direct emitter's deep equality and the reference's `==`.
		eq := lower_cstring_cmp(l, base, x, y, .Eq)
		ne := icmp(&l.b, .Eq, types.BOOL, eq, const_int(&l.b, types.BOOL, 0))
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	#partial switch cls {
	case .Float:
		ne := fcmp(&l.b, .Ne, x, y)
		eq_branch_if_mismatch(l, ne, fail_bb)
	case .Pair_Float:
		lo_x := pair_lo(&l.b, types.F64, x)
		lo_y := pair_lo(&l.b, types.F64, y)
		ne_lo := fcmp(&l.b, .Ne, lo_x, lo_y)
		eq_branch_if_mismatch(l, ne_lo, fail_bb)
		hi_x := pair_hi(&l.b, types.F64, x)
		hi_y := pair_hi(&l.b, types.F64, y)
		ne_hi := fcmp(&l.b, .Ne, hi_x, hi_y)
		eq_branch_if_mismatch(l, ne_hi, fail_bb)
	case .Pair_Int:
		#partial switch kind {
		case .String:
			// Reuse the string equality byte loop; mismatch is !eq.
			eq := lower_string_eq(l, ty, x, y, true)
			zero_b := const_int(&l.b, types.BOOL, 0)
			ne := icmp(&l.b, .Eq, types.BOOL, eq, zero_b)
			eq_branch_if_mismatch(l, ne, fail_bb)
		case .Slice:
			lower_eq_slice_check(l, base, x, y, fail_bb)
		case:
			ne := icmp(&l.b, .Ne, types.BOOL, x, y)
			eq_branch_if_mismatch(l, ne, fail_bb)
		}
	case .Int:
		ne := icmp(&l.b, .Ne, types.BOOL, x, y)
		eq_branch_if_mismatch(l, ne, fail_bb)
	case .Vec128:
		// 16-byte SIMD: materialize both vectors and compare lane by lane.
		// Each alloca takes its value's own type: the operands may be
		// distinct variants of the same SIMD shape.
		x_addr := alloca(&l.b, fn_operand_type(l, x))
		y_addr := alloca(&l.b, fn_operand_type(l, y))
		store(&l.b, x_addr, x)
		store(&l.b, y_addr, y)
		lower_eq_simd_check(l, base, x_addr, y_addr, fail_bb)
	case .Invalid:
		lower_failf(l, "comparison of unsupported type %s", types.name_of(l.tt, ty))
	}
}

// lower_eq_simd_check compares two SIMD vectors at addresses lane by lane,
// mirroring emit_deep_eq's element walk: float lanes use IEEE comparisons
// (NaN never equals, -0.0 equals 0.0), integer/bool lanes compare their bits.
@(private)
lower_eq_simd_check :: proc(l: ^Lowerer, base_ty: types.ID, x_addr, y_addr: Value_ID, fail_bb: Block_ID) {
	info := types.info_of(l.tt, base_ty)
	elem := info.elem
	esize := types.size_of(l.tt, elem)
	if esize <= 0 {
		return
	}
	ptr_ty := types.add_pointer(l.tt, elem)
	for i in 0 ..< info.array_len {
		xp := field_ptr(&l.b, x_addr, i * esize, ptr_ty)
		yp := field_ptr(&l.b, y_addr, i * esize, ptr_ty)
		lower_eq_scalar_check(l, elem, xp, yp, fail_bb)
		if l.failed {
			return
		}
	}
}

// lower_eq_quaternion_check compares the four components of a quaternion at
// addresses, like emit_deep_eq's quaternion case (four element comparisons).
@(private)
lower_eq_quaternion_check :: proc(l: ^Lowerer, base_ty: types.ID, x_addr, y_addr: Value_ID, fail_bb: Block_ID) {
	elem := types.elem_of(l.tt, base_ty)
	esize := types.size_of(l.tt, elem)
	if esize <= 0 {
		return
	}
	ptr_ty := types.add_pointer(l.tt, elem)
	for i in 0 ..< 4 {
		xp := field_ptr(&l.b, x_addr, i * esize, ptr_ty)
		yp := field_ptr(&l.b, y_addr, i * esize, ptr_ty)
		lower_eq_scalar_check(l, elem, xp, yp, fail_bb)
		if l.failed {
			return
		}
	}
}

// lower_eq_scalar_check loads two scalar values of type `elem` from addresses
// and branches to fail_bb when they differ under deep-equality semantics.
@(private)
lower_eq_scalar_check :: proc(l: ^Lowerer, elem: types.ID, x_ptr, y_ptr: Value_ID, fail_bb: Block_ID) {
	kind := types.kind_of(l.tt, resolve_distinct_type(l.tt, elem))
	xv := load(&l.b, x_ptr, elem)
	yv := load(&l.b, y_ptr, elem)
	if kind == .Complex64 || kind == .Complex128 {
		eq := lower_complex_eq_value(l, elem, xv, yv)
		if l.failed {
			return
		}
		ne := icmp(&l.b, .Eq, types.BOOL, eq, const_int(&l.b, types.BOOL, 0))
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	if kind == .F16 {
		// A half is an integer-class bit pattern here: widen both lanes to
		// f32 (the selector turns the pair into the direct emitter's own
		// bit-exact conversion) and compare there, so NaN never equals and
		// -0.0 equals 0.0.
		xf := convert(&l.b, .FPExt, types.F32, xv)
		yf := convert(&l.b, .FPExt, types.F32, yv)
		ne := fcmp(&l.b, .Ne, xf, yf)
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	if kind == .F32 || kind == .F64 {
		ne := fcmp(&l.b, .Ne, xv, yv)
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	if kind == .Bit_Set {
		// Compare the masked storage word(s), never a raw ICmp on the set
		// type (selection declines that operand type).
		ne := invert_bool_if(l, bit_set_eq(l, xv, yv, elem), true)
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	ne := icmp(&l.b, .Ne, types.BOOL, xv, yv)
	eq_branch_if_mismatch(l, ne, fail_bb)
}

// lower_raw_compare_safe reports whether an element's bytes are its identity
// for equality (the direct emitter's type_raw_key_safe rule): plain integer,
// pointer and bit-set words, arrays/SIMD of raw elements, and `#simple`
// structs. Floats and complex values (+0/-0, NaN), strings and slices
// (nested headers), unions and non-simple structs (padding, field-wise
// semantics) are excluded and keep the deep element loop.
@(private)
lower_raw_compare_safe :: proc(tt: ^types.Table, tid: types.ID, depth: int = 0) -> bool {
	if depth > 16 {
		return false
	}
	base := resolve_distinct_type(tt, tid)
	#partial switch types.kind_of(tt, base) {
	case .Bool, .U8, .I8, .U16, .I16, .U32, .I32, .U64, .I64, .Int, .I128, .U128, .Typeid, .Pointer, .Multi_Pointer, .Rawptr, .Bit_Set:
		return true
	case .Array, .Simd:
		return lower_raw_compare_safe(tt, types.elem_of(tt, base), depth + 1)
	case .Struct:
		return types.struct_data(tt, base).is_simple
	}
	return false
}

@(private)
lower_eq_slice_check :: proc(l: ^Lowerer, base_ty: types.ID, x, y: Value_ID, fail_bb: Block_ID) {
	tt := l.tt
	elem := types.elem_of(tt, base_ty)
	if types.is_distinct(tt, elem) {
		// elem_of of a distinct slice is its underlying type; resolve it.
		elem = resolve_distinct_type(tt, elem)
	}
	esize := types.size_of(tt, elem)
	if esize <= 0 {
		return
	}
	ptr_ty := types.add_pointer(tt, elem)
	len_x := pair_hi(&l.b, types.INT, x)
	len_y := pair_hi(&l.b, types.INT, y)
	len_ne := icmp(&l.b, .Ne, types.BOOL, len_x, len_y)
	eq_branch_if_mismatch(l, len_ne, fail_bb)
	data_x := pair_lo(&l.b, ptr_ty, x)
	data_y := pair_lo(&l.b, ptr_ty, y)
	if lower_raw_compare_safe(tt, elem) {
		// Raw elements compare by their bytes: one Mem_Cmp helper call over
		// the byte ranges (M8.127) instead of the per-element loop below.
		// The lengths are already known equal (the mismatch branch above).
		byte_len_x := len_x
		byte_len_y := len_y
		if esize != 1 {
			esize_v := const_int(&l.b, types.INT, u64(esize))
			byte_len_x = binary(&l.b, .Mul, types.INT, len_x, esize_v)
			byte_len_y = binary(&l.b, .Mul, types.INT, len_y, esize_v)
		}
		u8_ptr := types.add_pointer(tt, types.U8)
		dx := convert(&l.b, .Bitcast, u8_ptr, data_x)
		dy := convert(&l.b, .Bitcast, u8_ptr, data_y)
		order := mem_cmp(&l.b, .Lex, 1, dx, dy, byte_len_x, byte_len_y)
		ne := icmp(&l.b, .Ne, types.BOOL, order, const_int(&l.b, types.INT, 0))
		eq_branch_if_mismatch(l, ne, fail_bb)
		return
	}
	lower_eq_loop_check(l, elem, esize, data_x, data_y, len_x, fail_bb)
}

@(private)
lower_eq_array_check :: proc(l: ^Lowerer, base_ty: types.ID, x_addr, y_addr: Value_ID, fail_bb: Block_ID) {
	tt := l.tt
	info := types.info_of(tt, base_ty)
	count := info.array_len
	if count <= 0 {
		return
	}
	elem := info.elem
	esize := types.size_of(tt, elem)
	if esize <= 0 {
		return
	}
	ptr_ty := types.add_pointer(tt, elem)
	// Array elements are addressed directly from the array base.
	x_ptr := field_ptr(&l.b, x_addr, 0, ptr_ty)
	y_ptr := field_ptr(&l.b, y_addr, 0, ptr_ty)
	count_v := const_int(&l.b, types.INT, u64(count))
	lower_eq_loop_check(l, elem, esize, x_ptr, y_ptr, count_v, fail_bb)
}

// lower_eq_loop_check emits a counted loop comparing elements: x_base/y_base
// point at the first element, count is the element count, and each element is
// compared by lower_eq_addr_check. On success the current block is the loop
// exit.
@(private)
lower_eq_loop_check :: proc(l: ^Lowerer, elem: types.ID, esize: int, x_base, y_base, count: Value_ID, fail_bb: Block_ID) {
	ptr_ty := types.add_pointer(l.tt, elem)
	zero := const_int(&l.b, types.INT, 0)
	one := const_int(&l.b, types.INT, 1)
	header := create_block(&l.b)
	body := create_block(&l.b)
	done := create_block(&l.b)
	pre := l.b.current
	br(&l.b, header)

	switch_block(&l.b, header)
	l.terminated = false
	i := phi(&l.b, types.INT, []Value_ID{zero, zero}, []Block_ID{pre, body})
	at_end := icmp(&l.b, .Uge, types.BOOL, i, count)
	cond_br(&l.b, at_end, done, body)

	switch_block(&l.b, body)
	l.terminated = false
	addr_x := elem_ptr(&l.b, x_base, i, esize, 0, ptr_ty)
	addr_y := elem_ptr(&l.b, y_base, i, esize, 0, ptr_ty)
	lower_eq_addr_check(l, elem, addr_x, addr_y, fail_bb)
	if l.failed {
		return
	}
	i_next := binary(&l.b, .Add, types.INT, i, one)
	back_bb := l.b.current
	br(&l.b, header)
	// The loop phi's back-edge incoming and predecessor are only known after
	// the body (and any nested comparison CFG it contains): patch both now.
	i_inst := &l.fn.insts[int(l.fn.values[int(i)].inst)]
	l.fn.operands[int(i_inst.args_start) + 1] = i_next
	l.fn.phi_preds[int(i_inst.preds_start) + 1] = back_bb

	switch_block(&l.b, done)
	l.terminated = false
}

@(private)
union_tag_type :: proc(tag_size: int) -> types.ID {
	switch tag_size {
	case 1: return types.U8
	case 2: return types.U16
	case 4: return types.U32
	case: return types.U64
	}
}

@(private)
lower_eq_mem_check :: proc(l: ^Lowerer, base_ty: types.ID, x_addr, y_addr: Value_ID, fail_bb: Block_ID) {
	tt := l.tt
	kind := types.kind_of(tt, base_ty)
	#partial switch kind {
	case .Struct:
		data := types.struct_data(tt, base_ty)
		if data.is_simple {
			// `#simple`: the raw bytes are the value's identity, padding
			// included - compare them byte by byte like the direct emitter.
			size := types.size_of(tt, base_ty)
			if size > 0 {
				count_v := const_int(&l.b, types.INT, u64(size))
				lower_eq_loop_check(l, types.U8, 1, x_addr, y_addr, count_v, fail_bb)
			}
			return
		}
		for f in data.fields {
			if types.size_of(tt, f.type) == 0 {
				continue
			}
			ptr_ty := types.add_pointer(tt, f.type)
			xp := field_ptr(&l.b, x_addr, f.offset, ptr_ty)
			yp := field_ptr(&l.b, y_addr, f.offset, ptr_ty)
			lower_eq_addr_check(l, f.type, xp, yp, fail_bb)
			if l.failed {
				return
			}
		}
	case .Array:
		lower_eq_array_check(l, base_ty, x_addr, y_addr, fail_bb)
	case .Matrix, .Simd:
		// Dense element vectors: the direct emitter walks elem x array_len.
		lower_eq_array_check(l, base_ty, x_addr, y_addr, fail_bb)
	case .Quaternion64, .Quaternion128, .Quaternion256:
		lower_eq_quaternion_check(l, base_ty, x_addr, y_addr, fail_bb)
	case .Bit_Set:
		// Nested in an aggregate: content equality is word equality.
		eq := lower_bitset_mem_eq(l, base_ty, x_addr, y_addr)
		eq_branch_if_mismatch(l, invert_bool_if(l, eq, true), fail_bb)
	case .Union:
		lower_eq_union_check(l, base_ty, x_addr, y_addr, fail_bb)
	case .Dynamic:
		// A dynamic array's header words (data pointer, capacity,
		// allocator) are not its value: compare by contents through the
		// per-type equality helper, which lengths-checks and walks the
		// elements (the direct emitter's slice/dynamic helper case).
		lower_eq_helper_check(l, base_ty, x_addr, y_addr, fail_bb)
	case .Map:
		// A map compares by identity of its data pointer, the first header
		// word: the direct emitter's deep equality loads that word from each
		// operand and compares it. (The reference rejects comparing two maps
		// directly; this shape is reached through union/aggregate equality.)
		data_ptr_ty := types.add_pointer(tt, types.U64)
		xp := field_ptr(&l.b, x_addr, 0, data_ptr_ty)
		yp := field_ptr(&l.b, y_addr, 0, data_ptr_ty)
		xv := load(&l.b, xp, types.U64)
		yv := load(&l.b, yp, types.U64)
		ne := icmp(&l.b, .Ne, types.BOOL, xv, yv)
		eq_branch_if_mismatch(l, ne, fail_bb)
	case:
		lower_failf(l, "comparison of %s values", types.name_of(tt, base_ty))
	}
}

@(private)
lower_eq_union_check :: proc(l: ^Lowerer, base_ty: types.ID, x_addr, y_addr: Value_ID, fail_bb: Block_ID) {
	tt := l.tt
	udata := types.union_data(tt, base_ty)
	if udata.tag_size == 0 {
		// Tagless union: the value is the single pointer-like variant.
		v := udata.variants[0]
		ptr_ty := types.add_pointer(tt, v)
		vx := field_ptr(&l.b, x_addr, 0, ptr_ty)
		vy := field_ptr(&l.b, y_addr, 0, ptr_ty)
		lower_eq_addr_check(l, v, vx, vy, fail_bb)
		return
	}
	tag_ty := union_tag_type(udata.tag_size)
	tag_ptr := types.add_pointer(tt, tag_ty)
	x_tag_addr := field_ptr(&l.b, x_addr, udata.tag_offset, tag_ptr)
	y_tag_addr := field_ptr(&l.b, y_addr, udata.tag_offset, tag_ptr)
	tag_x := load(&l.b, x_tag_addr, tag_ty)
	tag_y := load(&l.b, y_tag_addr, tag_ty)
	tag_ne := icmp(&l.b, .Ne, types.BOOL, tag_x, tag_y)
	eq_branch_if_mismatch(l, tag_ne, fail_bb)

	cont_bb := create_block(&l.b)
	if !udata.no_nil {
		zero_tag := const_int(&l.b, tag_ty, 0)
		is_nil := icmp(&l.b, .Eq, types.BOOL, tag_x, zero_tag)
		non_nil := create_block(&l.b)
		cond_br(&l.b, is_nil, cont_bb, non_nil)
		switch_block(&l.b, non_nil)
		l.terminated = false
	} else {
		// No nil variant: every tag value selects a variant below.
	}
	// Dispatch on the (shared) tag; the active variant's payload is compared
	// at offset 0, matching emit_deep_eq.
	for variant, vi in udata.variants {
		want := u64(vi) if udata.no_nil else u64(vi + 1)
		want_v := const_int(&l.b, tag_ty, want)
		is_variant := icmp(&l.b, .Eq, types.BOOL, tag_x, want_v)
		body := create_block(&l.b)
		next := create_block(&l.b)
		cond_br(&l.b, is_variant, body, next)
		switch_block(&l.b, body)
		l.terminated = false
		ptr_ty := types.add_pointer(tt, variant)
		vx := field_ptr(&l.b, x_addr, 0, ptr_ty)
		vy := field_ptr(&l.b, y_addr, 0, ptr_ty)
		lower_eq_addr_check(l, variant, vx, vy, fail_bb)
		if l.failed {
			return
		}
		br(&l.b, cont_bb)
		switch_block(&l.b, next)
		l.terminated = false
	}
	// Unknown tag (or all variants checked): equal.
	br(&l.b, cont_bb)
	switch_block(&l.b, cont_bb)
	l.terminated = false
}

// lower_cstring_cmp compares two cstring/cstring16 values by content to one
// Mem_Cmp helper call (M8.127, extended to cstring16 in M8.136), mirroring
// the direct emitter's runtime.cstring_cmp/cstring16_cmp semantics: equal
// pointers are equal, nil sorts first, then units compare unsigned until a
// zero unit (bytes for cstring, 16-bit units for cstring16).
@(private)
lower_cstring_cmp :: proc(l: ^Lowerer, type_id: types.ID, x, y: Value_ID, op: checked.Binary_Op) -> Value_ID {
	base_ty := resolve_distinct_type(l.tt, type_id)
	is_u16 := types.info_of(l.tt, base_ty).string_encoding == 1
	unit := 2 if is_u16 else 1
	ptr_ty := types.add_pointer(l.tt, is_u16 ? types.U16 : types.U8)
	// Retype both operands to a plain unit pointer: a cstring-typed local may
	// have been forwarded from a rawptr/slice-data conversion by mem2reg, so
	// the IR value type is not a reliable pointer type. Same word either way.
	coerce :: proc(l: ^Lowerer, v: Value_ID, ptr_ty: types.ID) -> Value_ID {
		if l.fn.values[int(v)].type == ptr_ty {
			return v
		}
		return convert(&l.b, .Bitcast, ptr_ty, v)
	}
	x2 := coerce(l, x, ptr_ty)
	y2 := coerce(l, y, ptr_ty)
	if l.failed {
		return INVALID_VALUE
	}
	pred: Cmp_Pred
	#partial switch op {
	case .Eq: pred = .Eq
	case .Ne: pred = .Ne
	case .Lt: pred = .Lt
	case .Le: pred = .Le
	case .Gt: pred = .Gt
	case .Ge: pred = .Ge
	case: lower_failf(l, "comparison of cstring values"); return INVALID_VALUE
	}
	zero_len := const_int(&l.b, types.INT, 0)
	order := mem_cmp(&l.b, .C_Str, unit, x2, y2, zero_len, zero_len)
	return icmp(&l.b, pred, types.BOOL, order, const_int(&l.b, types.INT, 0))
}

// lower_string_cmp lowers string ordering (< <= > >=) to one Mem_Cmp
// helper call (M8.127), mirroring the direct emitter's
// emit_string_comparison: unsigned elements, shorter prefix first, the
// -1/0/1 order tested with the requested predicate.
@(private)
lower_string_cmp :: proc(l: ^Lowerer, type_id: types.ID, x, y: Value_ID, op: checked.Binary_Op) -> Value_ID {
	str_ty := resolve_distinct_type(l.tt, type_id)
	elem := types.elem_of(l.tt, str_ty)
	stride := types.size_of(l.tt, elem)
	if stride != 1 && stride != 2 {
		lower_failf(l, "comparison of %s values", types.name_of(l.tt, type_id))
		return INVALID_VALUE
	}
	pred: Cmp_Pred
	#partial switch op {
	case .Lt: pred = .Lt
	case .Le: pred = .Le
	case .Gt: pred = .Gt
	case .Ge: pred = .Ge
	case: lower_failf(l, "comparison of %s values", types.name_of(l.tt, type_id)); return INVALID_VALUE
	}
	ptr_ty := types.add_pointer(l.tt, elem)
	order := mem_cmp(&l.b, .Lex, stride,
		pair_lo(&l.b, ptr_ty, x), pair_lo(&l.b, ptr_ty, y),
		pair_hi(&l.b, types.INT, x), pair_hi(&l.b, types.INT, y))
	return icmp(&l.b, pred, types.BOOL, order, const_int(&l.b, types.INT, 0))
}

// lower_string_eq lowers `a == b` / `a != b` on string values (2-word
// {data, len}) to one Mem_Cmp helper call (M8.127): the unit is the element
// size (1 for string, 2 for string16), lengths count elements, and the
// -1/0/1 order is tested against zero. Equal empty strings need no
// dereference, and the helper yields 0 without touching either pointer.
@(private)
lower_string_eq :: proc(l: ^Lowerer, type_id: types.ID, x, y: Value_ID, want_eq: bool) -> Value_ID {
	str_ty := resolve_distinct_type(l.tt, type_id)
	elem := types.elem_of(l.tt, str_ty)
	stride := types.size_of(l.tt, elem)
	if stride != 1 && stride != 2 {
		lower_failf(l, "comparison of %s values", types.name_of(l.tt, type_id))
		return INVALID_VALUE
	}
	ptr_ty := types.add_pointer(l.tt, elem)
	order := mem_cmp(&l.b, .Lex, stride,
		pair_lo(&l.b, ptr_ty, x), pair_lo(&l.b, ptr_ty, y),
		pair_hi(&l.b, types.INT, x), pair_hi(&l.b, types.INT, y))
	eq := icmp(&l.b, .Eq, types.BOOL, order, const_int(&l.b, types.INT, 0))
	return invert_bool_if(l, eq, !want_eq)
}

// lower_ternary lowers `cond ? a : b` into two blocks joined by a phi, so only
// the taken arm is evaluated (either arm may have side effects).
@(private)
lower_ternary :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	cond := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	then_bb := create_block(&l.b)
	else_bb := create_block(&l.b)
	join_bb := create_block(&l.b)
	cond_br(&l.b, cond, then_bb, else_bb)

	switch_block(&l.b, then_bb)
	l.terminated = false
	then_v := lower_expr(l, e.right)
	if l.failed {
		return INVALID_VALUE
	}
	// The arms keep their own expression types (an untyped rune constant
	// merged into a byte-typed result, an int constant into a u64 one): the
	// phi's type is the ternary's, so each arm is coerced in its own block.
	then_v = coerce_operand(l, then_v, e.type)
	if l.failed {
		return INVALID_VALUE
	}
	then_end := l.b.current
	br(&l.b, join_bb)

	switch_block(&l.b, else_bb)
	l.terminated = false
	else_v := lower_expr(l, e.low)
	if l.failed {
		return INVALID_VALUE
	}
	else_v = coerce_operand(l, else_v, e.type)
	if l.failed {
		return INVALID_VALUE
	}
	else_end := l.b.current
	br(&l.b, join_bb)

	switch_block(&l.b, join_bb)
	l.terminated = false
	return phi(&l.b, e.type, []Value_ID{then_v, else_v}, []Block_ID{then_end, else_end})
}

// lower_min_max lowers the `min(a, b, ...)` / `max(a, b, ...)` builtin
// (or_index 1 selects max). Arguments are evaluated left to right; each
// comparison keeps the running best on a NaN (unordered) result, matching the
// direct emitter's ucomis + jp sequence.
@(private)
lower_min_max :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if len(e.args) == 0 {
		lower_fail(l, "min/max without arguments")
		return INVALID_VALUE
	}
	is_max := e.or_index == 1
	best := lower_expr(l, e.args[0])
	if l.failed {
		return INVALID_VALUE
	}
	for i in 1 ..< len(e.args) {
		v := lower_expr(l, e.args[i])
		if l.failed {
			return INVALID_VALUE
		}
		best = lower_min_max_step(l, e, best, v, is_max)
		if l.failed {
			return INVALID_VALUE
		}
	}
	return best
}

@(private)
lower_min_max_step :: proc(l: ^Lowerer, e: ^checked.Expr, best, v: Value_ID, is_max: bool) -> Value_ID {
	cls := value_class(l.tt, e.type)
	if cls == .Mem {
		// Aggregate operands are addresses: a scalar compare would compare
		// addresses, and the vector min/max sequence is not lowered yet.
		lower_failf(l, "min/max of unsupported aggregate %s", types.name_of(l.tt, e.type))
		return INVALID_VALUE
	}
	if types.kind_of(l.tt, e.type) == .F16 {
		// Compare the widened halves: false on unordered keeps the best, as
		// for the other floats.
		pred := is_max ? Cmp_Pred.Gt : Cmp_Pred.Lt
		vf := convert(&l.b, .FPExt, types.F32, v)
		bf := convert(&l.b, .FPExt, types.F32, best)
		cond := fcmp(&l.b, pred, vf, bf)
		return select_value(&l.b, e.type, cond, v, best)
	}
	if cls == .Float {
		pred := is_max ? Cmp_Pred.Gt : Cmp_Pred.Lt
		// v <pred> best: false on unordered, so a NaN keeps the running best.
		cond := fcmp(&l.b, pred, v, best)
		return select_value(&l.b, e.type, cond, v, best)
	}
	signed := types.is_signed_integer(l.tt, e.type)
	pred: Cmp_Pred
	if is_max {
		pred = signed ? .Gt : .Ugt
	} else {
		pred = signed ? .Lt : .Ult
	}
	if cls == .Pair_Int {
		// Select only handles one-word values: join the arms with a phi.
		cond := icmp(&l.b, pred, types.BOOL, v, best)
		then_bb := create_block(&l.b)
		else_bb := create_block(&l.b)
		join_bb := create_block(&l.b)
		cond_br(&l.b, cond, then_bb, else_bb)
		switch_block(&l.b, then_bb)
		l.terminated = false
		br(&l.b, join_bb)
		switch_block(&l.b, else_bb)
		l.terminated = false
		br(&l.b, join_bb)
		switch_block(&l.b, join_bb)
		l.terminated = false
		return phi(&l.b, e.type, []Value_ID{v, best}, []Block_ID{then_bb, else_bb})
	}
	cond := icmp(&l.b, pred, types.BOOL, v, best)
	return select_value(&l.b, e.type, cond, v, best)
}

// promote_variadic_arg applies the C default argument promotions to one
// argument of a foreign variadic call: a float is passed as a double.
// Narrow integers need no instruction: an SSA value is kept in its canonical
// 64-bit form (sign- or zero-extended to its type), which already is the
// promoted `int` value in the low 32 bits.
@(private)
promote_variadic_arg :: proc(l: ^Lowerer, v: Value_ID, t: types.ID) -> Value_ID {
	if types.kind_of(l.tt, t) == .F32 {
		return convert_value(l, v, t, types.F64)
	}
	return v
}

// retag_aggregate gives an aggregate argument value its by-value type back:
// aggregate values are addresses, and the C variadic tail has no declared
// parameter type to recover the aggregate from. A genuine pointer argument
// keeps its pointer type (the checked expression is a pointer, not the
// aggregate), so only a real by-value aggregate is retagged.
@(private)
retag_aggregate :: proc(l: ^Lowerer, v: Value_ID, ty: types.ID) -> Value_ID {
	if l.fn.values[int(v)].type == ty {
		return v
	}
	return unary(&l.b, .Copy, ty, v)
}

@(private)
lower_call :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	// A call through a procedure value has no checked callee: its signature
	// is the procedure type of the callee expression.
	indirect := e.callee < 0 || e.callee >= len(l.program.procs)
	if e.disabled_call {
		// Calls to a disabled procedure are dropped; its value may still be
		// taken (an indirect call through it is not disabled).
		if e.type == types.VOID || e.type == types.INVALID {
			return INVALID_VALUE
		}
		return zero_value(l, e.type)
	}
	ret_types: []types.ID
	ret_types_owned := false
	has_context := false
	// First argument index of a foreign variadic call's variadic part: the
	// C callee takes them flat, after its fixed parameters (a foreign
	// `..any` parameter is not packed into a slice, unlike an Odin one).
	variadic_from := -1
	// Deferred-call pairing of this call: the paired procedure index (when the
	// pairing is @(deferred_out)/@(deferred_in_out), queued after the call)
	// and the input values captured for @(deferred_in_out) before it runs.
	deferred_target := -1
	deferred_by_ptr := false
	deferred_in_args: []Value_ID
	defer if deferred_in_args != nil {
		delete(deferred_in_args)
	}
	if indirect {
		pd := types.proc_data(l.tt, e.left.type)
		if pd.is_variadic && pd.variadic_index < 0 {
			// A foreign procedure value: its variadic tail is flat after
			// the fixed parameters, exactly like a direct C variadic call
			// (the checker keeps it flat for a foreign declaration), with
			// the C default argument promotions.
			if !pd.is_contextless {
				lower_fail(l, "indirect variadic call to a procedure with a context")
				return INVALID_VALUE
			}
			if len(e.args) < len(pd.params) {
				lower_fail(l, "indirect variadic call with missing fixed arguments")
				return INVALID_VALUE
			}
			variadic_from = len(pd.params)
		}
		// Otherwise a variadic procedure type has its tail packed into one
		// slice argument at variadic_index (an Odin `..T` parameter): it is
		// an ordinary argument (lower_variadic_pack builds the slice).
		has_context = !pd.is_contextless
		ret_types = pd.returns[:]
	} else {
		callee := &l.program.procs[e.callee]
		if callee.is_foreign {
			// A C call: no context, the platform ABI. The selector rejects
			// the shapes it cannot encode (aggregates, f16). A variadic C
			// callee takes its extra arguments flat, after the fixed ones,
			// with the C default argument promotions.
			if callee.is_variadic {
				variadic_from = callee.param_count
			}
		} else if len(callee.name) >= 10 && callee.name[:10] == "__builtin$" {
			// Compiler builtins are expanded inline at the call site by the
			// direct emitter; their stub bodies are zeros. The C-varargs
			// family is lowered by lower_c_va.odin, the rest falls back.
			switch callee.name {
			case "__builtin$c_va_start":
				return lower_c_va_start(l, e)
			case "__builtin$c_va_arg":
				return lower_c_va_arg(l, e)
			case "__builtin$c_va_copy":
				return lower_c_va_copy(l, e)
			case "__builtin$c_va_end":
				if len(e.args) > 0 {
					_ = lower_expr(l, e.args[0])
				}
				return INVALID_VALUE
			case "__builtin$stack_pointer", "__builtin$frame_address", "__builtin$return_address", "__builtin$address_of_return_address":
				// The checked call already carries the selected source
				// (or_index) and the constant frame level (int_value).
				return stack_addr(&l.b, e.type, Stack_Source(e.or_index), e.int_value)
			case "__builtin$read_cycle_counter":
				return read_cycle_counter(&l.b, e.type)
			case "__builtin$debug_trap":
				debug_trap(&l.b)
				return INVALID_VALUE
			case "__builtin$valgrind_client_request":
				// The direct emitter has no inline form for it: the call runs the
				// zero-returning stub. Lowering it to zero keeps both backends
				// identical (the real valgrind request sequence is unimplemented).
				return const_int(&l.b, e.type, 0)
			}
		}
		if len(callee.returns) > 1 {
			// A multi-result call used as a single value (an optional
			// trailing result dropped, or `return f()` from a one-result
			// procedure): lower it through the hidden result buffer and
			// keep the first result. The direct emitter does the same by
			// reading the buffer's first slot.
			buf := lower_multi_call(l, e)
			if l.failed {
				return INVALID_VALUE
			}
			first := callee.returns[0]
			cursor := 0
			off := multi_return_slot_offset(l.tt, first.type, &cursor)
			return slot_value(l, buf, off, first.type)
		}
		has_context = callee.has_context
		ret_types = make([]types.ID, len(callee.returns))
		ret_types_owned = true
		for r, i in callee.returns {
			ret_types[i] = r.type
		}
	}
	defer if ret_types_owned {
		delete(ret_types)
	}
	n_args := len(e.args)
	if has_context {
		n_args += 1
	}
	args := make([]Value_ID, n_args)
	defer delete(args)
	eval_slots := arg_eval_order(e)
	defer delete(eval_slots)
	for i in eval_slots {
		a := e.args[i]
		v := lower_arg(l, a)
		if l.failed {
			return INVALID_VALUE
		}
		if variadic_from >= 0 && i >= variadic_from {
			v = promote_variadic_arg(l, v, a.type)
			if l.failed {
				return INVALID_VALUE
			}
			// A by-value aggregate in the C variadic tail: its value is an
			// address, so retag it as the aggregate the classifier must see.
			if value_class(l.tt, a.type) == .Mem {
				v = retag_aggregate(l, v, a.type)
			}
		}
		args[i] = v
	}
	if has_context {
		// The context is passed as the address of the caller's context local
		// (the callee copies it); the selector places it in the ABI register.
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_fail(l, "call needs a context this procedure has none for")
			return INVALID_VALUE
		}
		args[len(e.args)] = ctx
	}
	if !indirect {
		callee := &l.program.procs[e.callee]
		if callee.deferred_kind != .None {
			// An @(deferred_*) call pairs with another procedure that runs at
			// scope exit. @(deferred_in) / @(deferred_in_by_ptr) are queued
			// before the call with the argument values captured here;
			// @(deferred_out) / @(deferred_in_out) and their by-pointer forms
			// are queued after it, when the result exists.
			if deferred_call_unsupported(l, callee) {
				return INVALID_VALUE
			}
			by_ptr := callee.deferred_kind == .In_By_Ptr || callee.deferred_kind == .Out_By_Ptr || callee.deferred_kind == .In_Out_By_Ptr
			if callee.deferred_kind == .In || callee.deferred_kind == .In_By_Ptr {
				target := &l.program.procs[callee.deferred_proc]
				n := min(len(e.args), target.param_count)
				saved: []Value_ID
				if by_ptr {
					saved = capture_deferred_ptr_args(l, args[:len(e.args)], e.args, n)
				} else {
					saved = capture_deferred_args(l, args[:len(e.args)], e.args, n)
				}
				register_deferred_call(l, callee.deferred_proc, saved)
				delete(saved)
			} else {
				deferred_target = callee.deferred_proc
				deferred_by_ptr = by_ptr
				if callee.deferred_kind == .In_Out || callee.deferred_kind == .In_Out_By_Ptr {
					target := &l.program.procs[callee.deferred_proc]
					n := min(len(e.args), target.param_count)
					if by_ptr {
						deferred_in_args = capture_deferred_ptr_args(l, args[:len(e.args)], e.args, n)
					} else {
						deferred_in_args = capture_deferred_args(l, args[:len(e.args)], e.args, n)
					}
				}
			}
		}
	}
	callee_v: Value_ID
	if indirect {
		callee_v = lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
	} else {
		callee_v = proc_addr(&l.b, types.RAWPTR, e.callee)
	}
	if len(ret_types) == 1 && proc_type_uses_sret(l.tt, ret_types[0]) {
		// Sret call: the result arrives in a caller buffer passed as the
		// hidden first argument; the buffer address is the result value.
		// The buffer is a typed object (^ret_ty), not a raw byte block: the
		// value is consumed as the aggregate itself (phi arms, returns,
		// argument slots match it against ret_ty structurally).
		ret_ty := ret_types[0]
		buf := alloca_object(l, ret_ty)
		call_multi(&l.b, callee_v, args, buf)
		if deferred_target >= 0 {
			// The direct emitter queues the sret buffer for both the
			// by-pointer kind (as ^T) and the by-value kind (as the
			// aggregate value, whose representation is that address).
			target := &l.program.procs[deferred_target]
			if len(deferred_in_args) >= target.param_count {
				register_deferred_out_call(l, deferred_target, deferred_in_args, nil)
			} else if deferred_by_ptr {
				register_deferred_out_call(l, deferred_target, deferred_in_args, []Value_ID{buf})
			} else {
				arg, ok := deferred_result_arg(l, buf, ret_ty, target.locals[len(deferred_in_args)].type)
				if !ok {
					return INVALID_VALUE
				}
				register_deferred_out_call(l, deferred_target, deferred_in_args, []Value_ID{arg})
			}
		}
		return buf
	}
	if len(ret_types) > 1 {
		// Multiple results: hidden result buffer, the caller reads the slots
		// at multi_return_slot_offset.
		buf := alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
		call_multi(&l.b, callee_v, args, buf)
		if deferred_target >= 0 {
			res := capture_deferred_results(l, deferred_target, buf, ret_types, len(deferred_in_args), deferred_by_ptr)
			if !l.failed {
				register_deferred_out_call(l, deferred_target, deferred_in_args, res)
			}
			delete(res)
		}
		if e.single_optional {
			// Used as one value: the first result is the expression value and
			// the optional allocator error is dropped (the direct emitter's
			// single_optional rule).
			cursor := 0
			off := multi_return_slot_offset(l.tt, ret_types[0], &cursor)
			if value_class(l.tt, ret_types[0]) == .Mem {
				return field_ptr(&l.b, buf, off, types.add_pointer(l.tt, ret_types[0]))
			}
			return load(&l.b, field_ptr(&l.b, buf, off, types.add_pointer(l.tt, ret_types[0])), ret_types[0])
		}
		return buf
	}
	ret_type := e.type
	if types.kind_of(l.tt, ret_type) == .Void {
		ret_type = types.INVALID
	}
	res := call(&l.b, callee_v, args, ret_type)
	if deferred_target >= 0 && deferred_by_ptr {
		if !deferred_ptr_result_supported(l, ret_type) {
			// The direct emitter drops a by-pointer deferred call on a float
			// scalar (and other shapes it never stages); fall back instead of
			// queuing a call it would not make.
			lower_fail(l, "by-pointer deferred call on an unsupported single result")
			return INVALID_VALUE
		}
		target := &l.program.procs[deferred_target]
		if len(deferred_in_args) >= target.param_count {
			register_deferred_out_call(l, deferred_target, deferred_in_args, nil)
		} else {
			arg := deferred_ptr_arg(l, res, ret_type)
			register_deferred_out_call(l, deferred_target, deferred_in_args, []Value_ID{arg})
		}
	} else if deferred_target >= 0 {
		if !deferred_result_supported(l, ret_type) {
			// The direct emitter drops a deferred call on any single result
			// that is not an integer-like scalar returned in registers.
			lower_fail(l, "deferred call on an unsupported single result")
			return INVALID_VALUE
		}
		target := &l.program.procs[deferred_target]
		if len(deferred_in_args) >= target.param_count {
			// No parameter left for the result: the direct emitter still
			// queues the call with the captured inputs.
			register_deferred_out_call(l, deferred_target, deferred_in_args, nil)
		} else {
			arg, ok := deferred_result_arg(l, res, ret_type, target.locals[len(deferred_in_args)].type)
			if !ok {
				return INVALID_VALUE
			}
			register_deferred_out_call(l, deferred_target, deferred_in_args, []Value_ID{arg})
		}
	}
	return res
}

// alloca_object reserves a padded frame object of `type_id` and returns its
// address typed ^type_id (rather than a raw ^u8 buffer): aggregate values are
// addresses, and consumers match them against the aggregate type structurally.
@(private)
alloca_object :: proc(l: ^Lowerer, type_id: types.ID) -> Value_ID {
	size := types.size_of(l.tt, type_id)
	return append_inst(&l.b, Inst{
		kind = .Alloca,
		type = types.add_pointer(l.tt, type_id),
		size = i64((size + 7) &~ 7),
		align = max(i64(types.align_of(l.tt, type_id)), 8),
	})
}

// lower_arg lowers one call argument, materializing the variadic list.
@(private)
lower_arg :: proc(l: ^Lowerer, a: ^checked.Expr) -> Value_ID {
	#partial switch a.kind {
	case .Variadic_Pack:
		return lower_variadic_pack(l, a)
	case .Spread:
		// Spreading an existing slice passes it as the variadic parameter
		// unchanged; fixed arrays would need a {data, len} pair from memory.
		ik := types.kind_of(l.tt, a.left.type)
		if ik != .Slice && ik != .Dynamic {
			lower_fail(l, "spread of unsupported type")
			return INVALID_VALUE
		}
		return lower_expr(l, a.left)
	}
	return lower_expr(l, a)
}

// arg_eval_order returns the call's argument slots in source evaluation order:
// named arguments reorder the slots (arg_order[source] is the slot the
// argument filled) and defaulted slots follow last, exactly like the direct
// emitter. The caller owns the returned slice.
@(private)
arg_eval_order :: proc(e: ^checked.Expr) -> []int {
	n := len(e.args)
	order := make([]int, n)
	oi := 0
	if e.arg_order == nil {
		for i in 0 ..< n {
			order[oi] = i
			oi += 1
		}
		return order
	}
	covered := make([]bool, n)
	defer delete(covered)
	for slot in e.arg_order {
		if slot >= 0 && slot < n && !covered[slot] {
			order[oi] = slot
			oi += 1
			covered[slot] = true
		}
	}
	for i in 0 ..< n {
		if !covered[i] {
			order[oi] = i
			oi += 1
		}
	}
	return order
}

// lower_variadic_pack builds the slice for `f(a, b, c)` on a variadic
// parameter: an alloca-backed array of the extra arguments plus its length.
@(private)
lower_variadic_pack :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	pack_ty := e.type
	for types.is_distinct(l.tt, pack_ty) {
		pack_ty = types.elem_of(l.tt, pack_ty)
	}
	elem := types.elem_of(l.tt, pack_ty)
	esize := types.size_of(l.tt, elem)
	ealign := types.align_of(l.tt, elem)
	buf := alloca_raw(&l.b, len(e.args) * esize, ealign)
	ptr_type := types.add_pointer(l.tt, elem)
	for extra, i in e.args {
		v := lower_expr(l, extra)
		if l.failed {
			return INVALID_VALUE
		}
		idx := const_int(&l.b, types.INT, u64(i))
		addr := elem_ptr(&l.b, buf, idx, esize, 0, ptr_type)
		if value_class(l.tt, elem) == .Mem {
			if value_class(l.tt, extra.type) != .Mem {
				lower_fail(l, "variadic aggregate argument from a non-address value")
				return INVALID_VALUE
			}
			blit(&l.b, addr, v, i64(esize))
		} else {
			store(&l.b, addr, v)
		}
	}
	length := const_int(&l.b, types.INT, u64(len(e.args)))
	return make_pair(&l.b, e.type, buf, length)
}

// is_multi_call_expr reports whether `e` is a call to a procedure with more
// than one result (direct, or through a procedure value whose type has them).
@(private)
is_multi_call_expr :: proc(l: ^Lowerer, e: ^checked.Expr) -> bool {
	if e.kind == .Pop && e.or_index == 1 {
		return true
	}
	if e.kind != .Call {
		return false
	}
	if e.callee >= 0 && e.callee < len(l.program.procs) {
		return len(l.program.procs[e.callee].returns) > 1
	}
	return len(types.proc_data(l.tt, e.left.type).returns) > 1
}

// multi_call_result_types returns the result types of a multi-result call
// expression: a direct callee's returns, or the procedure type for an indirect
// call. The slice is caller-owned only when `owned` is set.
@(private)
multi_call_result_types :: proc(l: ^Lowerer, e: ^checked.Expr) -> (res: []types.ID, owned: bool) {
	if e.kind == .Pop && e.or_index == 1 {
		res = make([]types.ID, 2)
		res[0] = e.type
		res[1] = types.BOOL
		return res, true
	}
	if e.callee >= 0 && e.callee < len(l.program.procs) {
		returns := l.program.procs[e.callee].returns
		res = make([]types.ID, len(returns))
		for r, i in returns {
			res[i] = r.type
		}
		return res, true
	}
	return types.proc_data(l.tt, e.left.type).returns[:], false
}

// multi_return_target_count is the number of results a multi-return statement
// binds: an or-check (`or_return`/`or_break`/`or_continue`) consumes the
// trailing error result instead of binding it.
@(private)
multi_return_target_count :: proc(stmt: ^checked.Stmt, results: int) -> int {
	if (stmt.or_err_index >= 0 || stmt.or_action != 0) && results > 0 {
		return results - 1
	}
	return results
}

// drops_optional_result reports whether a multi-result call `e` is used with
// one fewer target than it returns results: legal only for an #optional_ok
// callee, whose trailing optional error is discarded.
@(private)
drops_optional_result :: proc(l: ^Lowerer, e: ^checked.Expr, targets: int) -> bool {
	if e.callee < 0 || e.callee >= len(l.program.procs) {
		return false
	}
	callee := &l.program.procs[e.callee]
	return callee.optional_ok && targets + 1 == len(callee.returns)
}

// lower_multi_builtin lowers a multi-result machine-state builtin (x86_cpuid,
// x86_xgetbv): the arguments are ordinary values and the results are written
// into a result buffer with the standard multi-return slot layout, which the
// caller then reads like any multi-return call buffer.
@(private)
lower_multi_builtin :: proc(l: ^Lowerer, e: ^checked.Expr, callee: ^checked.Procedure) -> Value_ID {
	vals := make([]Value_ID, len(e.args))
	defer delete(vals)
	for a, i in e.args {
		vals[i] = lower_expr(l, a)
		if l.failed {
			return INVALID_VALUE
		}
	}
	ret_types := make([]types.ID, len(callee.returns))
	defer delete(ret_types)
	offsets := make([]int, len(callee.returns))
	defer delete(offsets)
	cursor := 0
	for r, i in callee.returns {
		ret_types[i] = r.type
		offsets[i] = multi_return_slot_offset(l.tt, r.type, &cursor)
	}
	packed := pack_slot_offsets(offsets)
	buf := alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
	switch callee.name {
	case "__builtin$x86_cpuid":
		if len(vals) != 2 {
			lower_fail(l, "x86_cpuid with the wrong argument count")
			return INVALID_VALUE
		}
		cpuid(&l.b, vals[0], vals[1], buf, packed)
	case "__builtin$x86_xgetbv":
		if len(vals) != 1 {
			lower_fail(l, "x86_xgetbv with the wrong argument count")
			return INVALID_VALUE
		}
		xgetbv(&l.b, vals[0], buf, packed)
	case:
		lower_failf(l, "call to builtin '%s'", callee.name)
		return INVALID_VALUE
	}
	return buf
}

// lower_multi_call lowers a call with multiple results and returns the address
// of its result buffer. The buffer slots follow multi_return_slot_offset, the
// layout the direct emitter uses too.
@(private)
lower_multi_call :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if l.failed {
		return INVALID_VALUE
	}
	if e.kind == .Pop && e.or_index == 1 {
		return lower_pop_safe(l, e)
	}
	indirect := e.callee < 0 || e.callee >= len(l.program.procs)
	foreign_multi := false
	has_context := false
	callee_v: Value_ID
	ret_types: []types.ID
	ret_types_owned := false
	if indirect {
		pd := types.proc_data(l.tt, e.left.type)
		if pd.is_variadic && pd.variadic_index < 0 {
			// A foreign procedure value's flat C variadic tail is only
			// modeled by lower_call; foreign procedures have one result.
			lower_fail(l, "indirect foreign variadic multi-return call")
			return INVALID_VALUE
		}
		// A packed variadic tail (an Odin `..T` parameter) is an ordinary
		// slice argument, so multi-return calls through such a type work.
		has_context = !pd.is_contextless
		ret_types = pd.returns[:]
	} else {
		callee := &l.program.procs[e.callee]
		if callee.is_foreign {
			// Foreign multi-result calls return the C ABI tuple layout
			// (registers, or a hidden pointer for memory-class tuples);
			// selection scatters it into the internal result buffer.
			foreign_multi = true
		} else if len(callee.name) >= 10 && callee.name[:10] == "__builtin$" {
			// Compiler builtins are expanded inline at the call site by the direct
			// emitter (e.g. __builtin$c_va_start); their stub bodies are zeros.
			switch callee.name {
			case "__builtin$x86_cpuid", "__builtin$x86_xgetbv":
				return lower_multi_builtin(l, e, callee)
			}
			lower_failf(l, "call to builtin '%s'", callee.name)
			return INVALID_VALUE
		}
		has_context = callee.has_context
		ret_types = make([]types.ID, len(callee.returns))
		ret_types_owned = true
		for r, i in callee.returns {
			ret_types[i] = r.type
		}
	}
	defer if ret_types_owned {
		delete(ret_types)
	}
	if len(ret_types) < 2 {
		lower_fail(l, "multi-return call with fewer than two results")
		return INVALID_VALUE
	}
	for rt in ret_types {
		#partial switch value_class(l.tt, rt) {
		case .Int, .Float, .Pair_Int, .Pair_Float, .Mem, .Vec128:
		case:
			lower_fail(l, "multi-return call with unsupported result type")
			return INVALID_VALUE
		}
	}
	n_args := len(e.args)
	if has_context {
		n_args += 1
	}
	args := make([]Value_ID, n_args)
	defer delete(args)
	eval_slots := arg_eval_order(e)
	defer delete(eval_slots)
	for i in eval_slots {
		args[i] = lower_arg(l, e.args[i])
		if l.failed {
			return INVALID_VALUE
		}
	}
	if has_context {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_fail(l, "multi-return call needs a context this procedure has none for")
			return INVALID_VALUE
		}
		args[len(e.args)] = ctx
	}
	// Deferred-call pairing of this call: the paired procedure index (when the
	// pairing is @(deferred_out)/@(deferred_in_out), queued after the call)
	// and the input values captured for @(deferred_in_out) before it runs.
	deferred_target := -1
	deferred_by_ptr := false
	deferred_in_args: []Value_ID
	defer if deferred_in_args != nil {
		delete(deferred_in_args)
	}
	if !indirect {
		callee := &l.program.procs[e.callee]
		if callee.deferred_kind != .None {
			if deferred_call_unsupported(l, callee) {
				return INVALID_VALUE
			}
			by_ptr := callee.deferred_kind == .In_By_Ptr || callee.deferred_kind == .Out_By_Ptr || callee.deferred_kind == .In_Out_By_Ptr
			if callee.deferred_kind == .In || callee.deferred_kind == .In_By_Ptr {
				target := &l.program.procs[callee.deferred_proc]
				n := min(len(e.args), target.param_count)
				saved: []Value_ID
				if by_ptr {
					saved = capture_deferred_ptr_args(l, args[:len(e.args)], e.args, n)
				} else {
					saved = capture_deferred_args(l, args[:len(e.args)], e.args, n)
				}
				register_deferred_call(l, callee.deferred_proc, saved)
				delete(saved)
			} else if !foreign_multi {
				// The direct emitter returns from a foreign multi call
				// before queuing its @(deferred_out) / @(deferred_in_out)
				// call, so the SSA lowering does not register one either.
				deferred_target = callee.deferred_proc
				deferred_by_ptr = by_ptr
				if callee.deferred_kind == .In_Out || callee.deferred_kind == .In_Out_By_Ptr {
					target := &l.program.procs[callee.deferred_proc]
					n := min(len(e.args), target.param_count)
					if by_ptr {
						deferred_in_args = capture_deferred_ptr_args(l, args[:len(e.args)], e.args, n)
					} else {
						deferred_in_args = capture_deferred_args(l, args[:len(e.args)], e.args, n)
					}
				}
			}
		}
	}
	if indirect {
		callee_v = lower_expr(l, e.left)
		if l.failed {
			return INVALID_VALUE
		}
	} else {
		callee_v = proc_addr(&l.b, types.RAWPTR, e.callee)
	}
	buf := alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
	if foreign_multi {
		call_foreign_multi(&l.b, callee_v, args, buf)
	} else {
		call_multi(&l.b, callee_v, args, buf)
	}
	if deferred_target >= 0 {
		res := capture_deferred_results(l, deferred_target, buf, ret_types, len(deferred_in_args), deferred_by_ptr)
		if !l.failed {
			register_deferred_out_call(l, deferred_target, deferred_in_args, res)
		}
		delete(res)
	}
	return buf
}

// lower_multi_return stores every result of `stmt` into the procedure's hidden
// result buffer.
// lower_sync_named_results copies the hidden result buffer back into the
// named result locals. A return statement in a multi-result procedure writes
// the buffer; defers run afterwards and may inspect the named results (e.g.
// `defer pw.err = err`), so the locals must hold the returned values before
// the defers execute.
@(private)
lower_sync_named_results :: proc(l: ^Lowerer) {
	cursor := 0
	for r in l.pd.returns {
		off := multi_return_slot_offset(l.tt, r.type, &cursor)
		if r.local < 0 {
			continue
		}
		addr := local_slot(l, r.local)
		if l.failed {
			return
		}
		src := field_ptr(&l.b, l.multi_out, off, types.add_pointer(l.tt, r.type))
		if value_class(l.tt, r.type) == .Mem {
			sz := types.size_of(l.tt, r.type)
			if sz > 0 {
				blit(&l.b, addr, src, i64(sz))
			}
			continue
		}
		v := load(&l.b, src, r.type)
		store(&l.b, addr, v)
	}
}

@(private)
lower_multi_return :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	returns := l.pd.returns
	if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Type_Assert && stmt.exprs[0].or_index == 1 {
		// return u.(T) in a multi-result procedure: one assertion fills every
		// result slot.
		cursor := 0
		for r, i in returns {
			off := multi_return_slot_offset(l.tt, r.type, &cursor)
			v := lower_multi_result_slot(l, stmt.exprs[0], i, r.type)
			if l.failed {
				return
			}
			dst := field_ptr(&l.b, l.multi_out, off, types.add_pointer(l.tt, r.type))
			if value_class(l.tt, r.type) == .Mem {
				sz := types.size_of(l.tt, r.type)
				if sz > 0 {
					blit(&l.b, dst, v, i64(sz))
				}
			} else {
				store(&l.b, dst, v)
			}
		}
		return
	}
	if len(stmt.exprs) == 1 && is_multi_call_expr(l, stmt.exprs[0]) {
		buf := lower_multi_call(l, stmt.exprs[0])
		if l.failed {
			return
		}
		src_types, src_owned := multi_call_result_types(l, stmt.exprs[0])
		defer if src_owned {
			delete(src_types)
		}
		// The result buffer is laid out by the callee's result types, which
		// need not match the declared returns (an `Allocator_Error` result
		// returned as an `os.Error` union): walk the source slots with the
		// source cursor and convert each one into its destination slot.
		if len(src_types) < len(returns) {
			lower_failf(l, "multi-return call result count mismatch (%d result slot(s), %d result(s))", len(returns), len(src_types))
			return
		}
		src_cursor := 0
		dst_cursor := 0
		for r, i in returns {
			src_off := multi_return_slot_offset(l.tt, src_types[i], &src_cursor)
			dst_off := multi_return_slot_offset(l.tt, r.type, &dst_cursor)
			src := slot_value(l, buf, src_off, src_types[i])
			if l.failed {
				return
			}
			dst := field_ptr(&l.b, l.multi_out, dst_off, types.add_pointer(l.tt, r.type))
			lower_store_multi_slot(l, src, src_types[i], r.type, dst)
			if l.failed {
				return
			}
		}
		return
	}
	if len(stmt.exprs) == 1 && len(returns) == 2 && is_alloc_multi_expr(stmt.exprs[0]) {
		// One allocation expression supplies both results (value, error).
		pair := lower_alloc_pair(l, stmt.exprs[0], true)
		if l.failed {
			return
		}
		cursor := 0
		off0 := multi_return_slot_offset(l.tt, returns[0].type, &cursor)
		dst0 := field_ptr(&l.b, l.multi_out, off0, types.add_pointer(l.tt, returns[0].type))
		lower_store_multi_slot(l, pair.value, pair.value_type, returns[0].type, dst0)
		if l.failed {
			return
		}
		off1 := multi_return_slot_offset(l.tt, returns[1].type, &cursor)
		dst1 := field_ptr(&l.b, l.multi_out, off1, types.add_pointer(l.tt, returns[1].type))
		lower_store_multi_slot(l, pair.err, pair.err_type, returns[1].type, dst1)
		return
	}
	if len(stmt.exprs) == 1 && len(returns) == 2 && stmt.exprs[0].kind == .Atomic && stmt.exprs[0].or_index == 6 {
		// return atomic_compare_exchange(...): the old value and the flag.
		old, ok := lower_atomic_pair(l, stmt.exprs[0])
		if l.failed {
			return
		}
		cursor := 0
		off0 := multi_return_slot_offset(l.tt, returns[0].type, &cursor)
		dst0 := field_ptr(&l.b, l.multi_out, off0, types.add_pointer(l.tt, returns[0].type))
		lower_store_multi_slot(l, old, stmt.exprs[0].type, returns[0].type, dst0)
		if l.failed {
			return
		}
		off1 := multi_return_slot_offset(l.tt, returns[1].type, &cursor)
		dst1 := field_ptr(&l.b, l.multi_out, off1, types.add_pointer(l.tt, returns[1].type))
		lower_store_multi_slot(l, ok, types.BOOL, returns[1].type, dst1)
		return
	}
	if len(stmt.exprs) == 1 && stmt.exprs[0].kind == .Soa_Unzip {
		// return soa_unzip(x): every result slot comes from the operand
		// header, resolved once.
		unzip := stmt.exprs[0]
		base, ok := soa_base_of(l, unzip.left)
		if !ok {
			if !l.failed {
				lower_fail(l, "soa_unzip of an unsupported #soa expression")
			}
			return
		}
		cursor := 0
		for r, i in returns {
			v := soa_unzip_slot_from(l, base, i, r.type)
			if l.failed {
				return
			}
			off := multi_return_slot_offset(l.tt, r.type, &cursor)
			dst := field_ptr(&l.b, l.multi_out, off, types.add_pointer(l.tt, r.type))
			if value_class(l.tt, r.type) == .Mem {
				sz := types.size_of(l.tt, r.type)
				if sz > 0 {
					blit(&l.b, dst, v, i64(sz))
				}
			} else {
				store(&l.b, dst, v)
			}
		}
		return
	}
	if len(stmt.exprs) == 1 && len(returns) == 2 && stmt.exprs[0].kind == .Overflow_Op {
		// return overflow_add(a, b): the wrapped value and the flag.
		pair, ok := lower_overflow_pair(l, stmt.exprs[0])
		if !ok {
			return
		}
		cursor := 0
		off0 := multi_return_slot_offset(l.tt, returns[0].type, &cursor)
		dst0 := field_ptr(&l.b, l.multi_out, off0, types.add_pointer(l.tt, returns[0].type))
		lower_store_multi_slot(l, pair.value, stmt.exprs[0].type, returns[0].type, dst0)
		if l.failed {
			return
		}
		off1 := multi_return_slot_offset(l.tt, returns[1].type, &cursor)
		dst1 := field_ptr(&l.b, l.multi_out, off1, types.add_pointer(l.tt, returns[1].type))
		lower_store_multi_slot(l, pair.flag, types.BOOL, returns[1].type, dst1)
		return
	}
	if len(stmt.exprs) == 0 {
		cursor := 0
		for r in returns {
			off := multi_return_slot_offset(l.tt, r.type, &cursor)
			if r.local < 0 {
				lower_fail(l, "missing return value")
				return
			}
			addr := local_slot(l, r.local)
			if l.failed {
				return
			}
			dst := field_ptr(&l.b, l.multi_out, off, types.add_pointer(l.tt, r.type))
			if value_class(l.tt, r.type) == .Mem {
				sz := types.size_of(l.tt, r.type)
				if sz > 0 {
					blit(&l.b, dst, addr, i64(sz))
				}
				continue
			}
			v := load(&l.b, addr, r.type)
			store(&l.b, dst, v)
		}
		return
	}
	if len(stmt.exprs) != len(returns) {
		lower_fail(l, "multi-return expression count mismatch")
		return
	}
	vals := make([]Value_ID, len(returns))
	defer delete(vals)
	// Slot offsets depend only on the return types: resolve them before
	// evaluating, so a memory-class result can be copied into its slot at the
	// moment it is evaluated - a later operand may mutate the source object
	// (`return g_big, mutate()`), and the value must be read where evaluated.
	offs := make([]int, len(returns))
	defer delete(offs)
	{
		cursor := 0
		for r, i in returns {
			offs[i] = multi_return_slot_offset(l.tt, r.type, &cursor)
		}
	}
	for e, i in stmt.exprs {
		vals[i] = lower_expr(l, e)
		if l.failed {
			return
		}
		if value_class(l.tt, returns[i].type) == .Mem {
			// The value is the address of the object (its IR type may be a
			// raw pointer for literals): the checked expression's size is the
			// guarantee that it is the right object.
			if types.size_of(l.tt, e.type) != types.size_of(l.tt, returns[i].type) {
				lower_fail(l, "multi-return value size mismatch")
				return
			}
			dst := field_ptr(&l.b, l.multi_out, offs[i], types.add_pointer(l.tt, returns[i].type))
			sz := types.size_of(l.tt, returns[i].type)
			if sz > 0 {
				blit(&l.b, dst, vals[i], i64(sz))
			}
			vals[i] = INVALID_VALUE
		}
	}
	for r, i in returns {
		off := offs[i]
		if value_class(l.tt, r.type) == .Mem {
			continue
		}
		v := vals[i]
		if vt := l.fn.values[int(v)].type; vt != r.type {
			// The lowered value may carry a representation-compatible type
			// the slot does not (a static type_info_of is typed rawptr, a
			// distinct result resolves through its base, ...): sema has
			// already approved the assignment, so a same-class, same-size
			// bitcast retype is the whole conversion. Anything else keeps
			// the precise decline (M8.156).
			if value_class(l.tt, vt) != value_class(l.tt, r.type) || types.size_of(l.tt, vt) != types.size_of(l.tt, r.type) {
				lower_failf(l, "multi-return value type mismatch (%s vs %s, expr %s)", types.name_of(l.tt, vt), types.name_of(l.tt, r.type), stmt.exprs[i].kind)
				return
			}
			v = as_type(l, v, r.type)
		}
		dst := field_ptr(&l.b, l.multi_out, off, types.add_pointer(l.tt, r.type))
		store(&l.b, dst, v)
	}
}

// lower_pop_addr returns the header address and length offset for a pop target.
@(private)
lower_pop_addr :: proc(l: ^Lowerer, e: ^checked.Expr) -> (addr: Value_ID, len_off: int, fixed: bool) {
	base := e.left
	if base.kind == .Address_Of && base.left != nil {
		base = base.left
	}
	addr = lower_addr(l, base)
	if l.failed {
		return INVALID_VALUE, 0, false
	}
	base_type := resolve_distinct_type(l.tt, e.left.type)
	fixed = types.kind_of(l.tt, base_type) == .Dynamic && types.info_of(l.tt, base_type).is_fixed_cap
	len_off = 8
	if fixed {
		len_off = types.fixed_cap_len_offset(l.tt, types.elem_of(l.tt, base_type), types.info_of(l.tt, base_type).array_len)
	}
	return addr, len_off, fixed
}

// lower_pop_safe builds the (value, ok) result buffer for pop_safe. Empty
// input leaves the zeroed value and false ok; otherwise it decrements the
// inline length and reads the last element.
@(private)
lower_pop_safe :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	addr, len_off, fixed := lower_pop_addr(l, e)
	if l.failed {
		return INVALID_VALUE
	}
	ret_types := [2]types.ID{e.type, types.BOOL}
	buf := alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types[:]), 8)
	mem_zero(&l.b, buf, i64(multi_return_buffer_size(l.tt, ret_types[:])))
	len_ptr := field_ptr(&l.b, addr, len_off, types.add_pointer(l.tt, types.INT))
	ln := load(&l.b, len_ptr, types.INT)
	has := icmp(&l.b, .Ne, types.BOOL, ln, const_int(&l.b, types.INT, 0))
	pop_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	cond_br(&l.b, has, pop_bb, done_bb)

	switch_block(&l.b, pop_bb)
	l.terminated = false
	idx := sub(&l.b, types.INT, ln, const_int(&l.b, types.INT, 1))
	store(&l.b, len_ptr, idx)
	elem_type := e.type
	elem_size := max(types.size_of(l.tt, elem_type), 1)
	ptr_ty := types.add_pointer(l.tt, elem_type)
	data: Value_ID
	if fixed {
		data = as_type(l, addr, ptr_ty)
	} else {
		data_ptr := field_ptr(&l.b, addr, 0, types.add_pointer(l.tt, ptr_ty))
		data = load(&l.b, data_ptr, ptr_ty)
	}
	ep := elem_ptr(&l.b, data, idx, elem_size, 0, ptr_ty)
	value_cursor := 0
	value_off := multi_return_slot_offset(l.tt, e.type, &value_cursor)
	value_dst := field_ptr(&l.b, buf, value_off, types.add_pointer(l.tt, e.type))
	if value_class(l.tt, e.type) == .Mem {
		blit(&l.b, value_dst, ep, i64(types.size_of(l.tt, e.type)))
	} else {
		store(&l.b, value_dst, load(&l.b, ep, e.type))
	}
	ok_off := multi_return_slot_offset(l.tt, types.BOOL, &value_cursor)
	ok_dst := field_ptr(&l.b, buf, ok_off, types.add_pointer(l.tt, types.BOOL))
	store(&l.b, ok_dst, const_int(&l.b, types.BOOL, 1))
	br(&l.b, done_bb)

	switch_block(&l.b, done_bb)
	l.terminated = false
	return buf
}

// --- Maps ---
//
// A map value is a handle to a runtime Raw_Map header. Operations copy the
// header, call the runtime helper and compute the packed-cell address exactly
// like the direct emitter, so both backends lay out the same map.

@(private)
map_base_type :: proc(l: ^Lowerer, ty: types.ID) -> types.ID {
	t := ty
	if types.kind_of(l.tt, t) == .Pointer {
		t = types.elem_of(l.tt, t)
	}
	for types.is_distinct(l.tt, t) {
		t = types.elem_of(l.tt, t)
	}
	return t
}

@(private)
is_map_type :: proc(l: ^Lowerer, ty: types.ID) -> bool {
	return types.kind_of(l.tt, map_base_type(l, ty)) == .Map
}

// find_proc_by_base finds a procedure by its base name (the part after the
// last '$'), the same key the direct emitter uses.
@(private)
find_proc_by_base :: proc(l: ^Lowerer, base: string) -> int {
	for &p, i in l.program.procs {
		nm := p.name
		for ci := len(nm) - 1; ci >= 0; ci -= 1 {
			if nm[ci] == '$' {
				nm = nm[ci + 1:]
				break
			}
		}
		if nm == base {
			return i
		}
	}
	return -1
}

// to_int_value converts a one-word integer value to INT; INVALID when the
// value is not a one-word integer.
@(private)
to_int_value :: proc(l: ^Lowerer, v: Value_ID) -> Value_ID {
	if v == INVALID_VALUE {
		return INVALID_VALUE
	}
	vt := l.fn.values[int(v)].type
	if vt == types.INT {
		return v
	}
	if value_class(l.tt, vt) != .Int {
		return INVALID_VALUE
	}
	return convert_value(l, v, vt, types.INT)
}

// bounds_fail lowers a failed index bounds check exactly like the direct
// emitter: when the runtime's bounds error procedure is part of the program,
// call it with a zero source location and the checked index/count (it reports
// through context.assertion_failure_proc and prints the index and range);
// otherwise terminate with the plain bounds trap. The direct emitter's
// preference order is mirrored: with_context when this procedure has a
// context, else the contextless variant.
@(private)
bounds_fail :: proc(l: ^Lowerer, index, count: Value_ID) {
	if l.no_bounds_check {
		return
	}
	idx := to_int_value(l, index)
	cnt := to_int_value(l, count)
	if l.failed || idx == INVALID_VALUE || cnt == INVALID_VALUE {
		trap(&l.b, .Bounds)
		return
	}
	pi := -1
	has_ctx_local := context_addr(l) != INVALID_VALUE
	if has_ctx_local {
		pi = find_proc_by_base(l, "bounds_check_error_with_context")
	}
	if pi < 0 {
		pi = find_proc_by_base(l, "bounds_check_error_contextless")
	}
	if pi < 0 {
		trap(&l.b, .Bounds)
		return
	}
	callee := &l.program.procs[pi]
	args := make([dynamic]Value_ID, 0, 6)
	defer delete(args)
	append(&args, zero_value(l, types.STRING))
	append(&args, const_int(&l.b, types.I32, 0))
	append(&args, const_int(&l.b, types.I32, 0))
	append(&args, idx)
	append(&args, cnt)
	if has_ctx_local && callee.has_context {
		// The implicit context is the last argument (lower_call's order).
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			trap(&l.b, .Bounds)
			return
		}
		append(&args, ctx)
	}
	callee_v := proc_addr(&l.b, types.RAWPTR, pi)
	_ = call(&l.b, callee_v, args[:], types.INVALID)
	unreachable(&l.b)
}

// call_helper emits a call to procedure `callee_idx` with explicit argument
// values. Multi-result helpers return the address of their result buffer;
// single-result ones return the result (INVALID for void).
@(private)
call_helper :: proc(l: ^Lowerer, callee_idx: int, args: []Value_ID) -> (buf: Value_ID, ret: Value_ID) {
	callee := &l.program.procs[callee_idx]
	param_types := make([]types.ID, callee.param_count)
	defer delete(param_types)
	for i in 0 ..< callee.param_count {
		param_types[i] = callee.locals[i].type
	}
	ret_types := make([]types.ID, len(callee.returns))
	defer delete(ret_types)
	for r, i in callee.returns {
		ret_types[i] = r.type
	}
	callee_v := proc_addr(&l.b, types.RAWPTR, callee_idx)
	call_args := args
	with_ctx: [24]Value_ID
	if callee.has_context {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_failf(l, "call to '%s' needs a context this procedure has none for", callee.name)
			return INVALID_VALUE, INVALID_VALUE
		}
		copy(with_ctx[:], args)
		with_ctx[len(args)] = ctx
		call_args = with_ctx[:len(args) + 1]
	}
	if len(callee.returns) > 1 {
		buf = alloca_raw(&l.b, multi_return_buffer_size(l.tt, ret_types), 8)
		call_multi(&l.b, callee_v, call_args, buf)
		return buf, INVALID_VALUE
	}
	ret_type := types.INVALID
	if len(callee.returns) == 1 {
		ret_type = callee.returns[0].type
	}
	return INVALID_VALUE, call(&l.b, callee_v, call_args, ret_type)
}

// store_arg writes a value into a typed temp local the way the checked type
// requires (blit for memory objects).
@(private)
store_typed :: proc(l: ^Lowerer, addr: Value_ID, v: Value_ID, ty: types.ID) {
	if value_class(l.tt, ty) == .Mem {
		blit(&l.b, addr, v, i64(types.size_of(l.tt, ty)))
	} else {
		store(&l.b, addr, v)
	}
}

// typed_temp allocates a padded, typed frame object for a value of `ty`.
@(private)
typed_temp :: proc(l: ^Lowerer, ty: types.ID) -> Value_ID {
	size := max(types.size_of(l.tt, ty), 1)
	sz := (size + 7) &~ 7
	return append_inst(&l.b, Inst{
		kind = .Alloca,
		type = types.add_pointer(l.tt, ty),
		size = i64(sz),
		align = i64(max(types.align_of(l.tt, ty), 8)),
	})
}

// lower_map_elem_offset mirrors the direct emitter's packed-cell offset:
// idx*elem_size + (idx/epc)*padding.
@(private)
lower_map_elem_offset :: proc(l: ^Lowerer, idx_in: Value_ID, elem_size, epc, cell_size: int) -> Value_ID {
	// The offset arithmetic is address math in u64; the index arrives with
	// whatever type the map helper returns (uintptr is its own type).
	idx := idx_in
	if t := l.b.fn.values[int(idx)].type; t != types.U64 {
		idx = convert_value(l, idx, t, types.U64)
	}
	if epc <= 1 {
		return binary(&l.b, .Mul, types.U64, idx, const_int(&l.b, types.U64, u64(cell_size)))
	}
	padding := cell_size - epc * elem_size
	if padding == 0 {
		return binary(&l.b, .Mul, types.U64, idx, const_int(&l.b, types.U64, u64(elem_size)))
	}
	q := binary(&l.b, .UDiv, types.U64, idx, const_int(&l.b, types.U64, u64(epc)))
	q = binary(&l.b, .Mul, types.U64, q, const_int(&l.b, types.U64, u64(padding)))
	p := binary(&l.b, .Mul, types.U64, idx, const_int(&l.b, types.U64, u64(elem_size)))
	return binary(&l.b, .Add, types.U64, q, p)
}

// map_cell_params mirrors the direct emitter: elements per 64-byte cell and
// the cell size for an element type.
@(private)
map_cell_params :: proc(l: ^Lowerer, tid: types.ID) -> (elem_size, epc, cell_size: int) {
	elem_size = types.size_of(l.tt, tid)
	epc = 1
	if elem_size > 0 && elem_size < 64 {
		epc = 64 / elem_size
	}
	cell_size = (epc * elem_size + 63) / 64 * 64
	if cell_size < 64 {
		cell_size = 64
	}
	return
}

// Map_Lookup is the result of a map key lookup: the copied header, the key
// temp, the match condition and (when the key matched) the address of the
// value.
@(private)
Map_Lookup :: struct {
	raw_map: Value_ID,
	key:     Value_ID,
	found:   Value_ID,
	value:   Value_ID,
}

// Map_Lookup_Prep is the one-time part of a map lookup: the key temp, the map
// handle and the helper. A retrying lookup (an assignment target that inserts
// a missing key) re-runs only the helper and address math, so the key and map
// expressions are evaluated exactly once, like the direct emitter's retry loop.
@(private)
Map_Lookup_Prep :: struct {
	base_map: types.ID,
	key:      Value_ID,
	handle:   Value_ID,
	raw_map:  Value_ID,
	raw_size: int,
	lookup:   int,
}

@(private)
lower_map_lookup_prepare :: proc(l: ^Lowerer, map_expr, key_expr: ^checked.Expr) -> (p: Map_Lookup_Prep, ok: bool) {
	tt := l.tt
	p.base_map = map_base_type(l, map_expr.type)
	if types.kind_of(tt, p.base_map) != .Map {
		lower_fail(l, "map operation on a non-map type")
		return {}, false
	}
	minfo := types.info_of(tt, p.base_map)
	key_type := minfo.key_elem
	p.lookup = find_proc_by_base(l, "map_lookup_dynamic")
	if p.lookup < 0 {
		lower_fail(l, "unsupported map operation (lookup helper not found)")
		return {}, false
	}
	callee := &l.program.procs[p.lookup]
	if callee.param_count < 3 || len(callee.returns) < 2 {
		lower_fail(l, "map lookup helper signature")
		return {}, false
	}
	raw_ty := callee.locals[0].type
	p.raw_size = types.size_of(tt, raw_ty)
	if p.raw_size < 1 {
		p.raw_size = 32
	}
	if p.raw_size > 256 {
		lower_fail(l, "map header too large")
		return {}, false
	}
	// Key temp, evaluated first (the direct emitter's order is key, map).
	p.key = typed_temp(l, key_type)
	kv := lower_expr(l, key_expr)
	if l.failed {
		return {}, false
	}
	store_typed(l, p.key, kv, key_type)
	// The raw header copy the helper takes by value.
	p.handle = lower_expr(l, map_expr)
	if l.failed {
		return {}, false
	}
	p.raw_map = typed_temp(l, raw_ty)
	return p, true
}

@(private)
lower_map_lookup_run :: proc(l: ^Lowerer, p: Map_Lookup_Prep) -> (r: Map_Lookup, ok: bool) {
	tt := l.tt
	minfo := types.info_of(tt, p.base_map)
	key_type := minfo.key_elem
	value_type := minfo.elem
	callee := &l.program.procs[p.lookup]
	// The header may have changed since the previous run (an insert can grow
	// or rehash the map), so copy it fresh from the handle every time.
	blit(&l.b, p.raw_map, p.handle, i64(p.raw_size))
	info := map_info(&l.b, types.RAWPTR, p.base_map)
	buf, _ := call_helper(l, p.lookup, []Value_ID{p.raw_map, info, p.key})
	if l.failed {
		return {}, false
	}
	r.key = p.key
	r.raw_map = p.raw_map
	cursor := 0
	idx_off := multi_return_slot_offset(tt, callee.returns[0].type, &cursor)
	ok_off := multi_return_slot_offset(tt, callee.returns[1].type, &cursor)
	idx := slot_value(l, buf, idx_off, callee.returns[0].type)
	r.found = slot_value(l, buf, ok_off, callee.returns[1].type)

	// Value address: base = data + (hash & ~63) + (1 << (hash & 63)), then the
	// key and value offsets inside the packed cell.
	hash_ptr := field_ptr(&l.b, r.raw_map, 0, types.add_pointer(tt, types.U64))
	hash := load(&l.b, hash_ptr, types.U64)
	keep := binary(&l.b, .And, types.U64, hash, const_int(&l.b, types.U64, ~u64(63)))
	low := binary(&l.b, .And, types.U64, hash, const_int(&l.b, types.U64, 63))
	bit := binary(&l.b, .Shl, types.U64, const_int(&l.b, types.U64, 1), low)
	key_size, key_epc, key_cell := map_cell_params(l, key_type)
	key_off := lower_map_elem_offset(l, bit, key_size, key_epc, key_cell)
	base := binary(&l.b, .Add, types.U64, keep, key_off)
	val_size, val_epc, val_cell := map_cell_params(l, value_type)
	val_off := lower_map_elem_offset(l, idx, val_size, val_epc, val_cell)
	addr := binary(&l.b, .Add, types.U64, base, val_off)
	r.value = addr
	return r, true
}

@(private)
lower_map_lookup :: proc(l: ^Lowerer, map_expr, key_expr: ^checked.Expr) -> (r: Map_Lookup, ok: bool) {
	p, prepared := lower_map_lookup_prepare(l, map_expr, key_expr)
	if !prepared {
		return {}, false
	}
	return lower_map_lookup_run(l, p)
}

// lower_guarded_load loads a value from `addr` when `cond` holds and yields the
// zero value otherwise (the payload is never read on the false edge).
@(private)
lower_guarded_load :: proc(l: ^Lowerer, cond: Value_ID, addr: Value_ID, ty: types.ID) -> Value_ID {
	val_bb := create_block(&l.b)
	zero_bb := create_block(&l.b)
	join_bb := create_block(&l.b)
	cond_br(&l.b, cond, val_bb, zero_bb)
	switch_block(&l.b, val_bb)
	l.terminated = false
	hot: Value_ID
	if value_class(l.tt, ty) == .Mem {
		hot = payload_ptr(l, addr, ty)
	} else {
		hot = load(&l.b, payload_ptr(l, addr, ty), ty)
	}
	hot_end := l.b.current
	br(&l.b, join_bb)
	switch_block(&l.b, zero_bb)
	l.terminated = false
	cold: Value_ID
	if value_class(l.tt, ty) == .Mem {
		cold = zero_mem_value(l, ty)
	} else {
		cold = zero_value(l, ty)
	}
	cold_end := l.b.current
	br(&l.b, join_bb)
	switch_block(&l.b, join_bb)
	l.terminated = false
	return phi(&l.b, ty, []Value_ID{hot, cold}, []Block_ID{hot_end, cold_end})
}

// lower_nonnull_addr returns `addr` when it is non-null and the address of a
// zeroed temp of `ty` otherwise: the direct emitter's rule for a header load
// through a map index address (a missing key yields a null address, and the
// header it would read is all zero). The phi incoming order follows the join
// block's predecessor order, as the verifier requires.
@(private)
lower_nonnull_addr :: proc(l: ^Lowerer, addr: Value_ID, ty: types.ID) -> Value_ID {
	addr_ty := fn_operand_type(l, addr)
	cond := icmp(&l.b, .Ne, types.BOOL, addr, const_int(&l.b, addr_ty, 0))
	val_bb := create_block(&l.b)
	miss_bb := create_block(&l.b)
	join_bb := create_block(&l.b)
	cond_br(&l.b, cond, val_bb, miss_bb)
	switch_block(&l.b, val_bb)
	l.terminated = false
	br(&l.b, join_bb)
	val_end := l.b.current
	switch_block(&l.b, miss_bb)
	l.terminated = false
	missing := zero_mem_value(l, ty)
	br(&l.b, join_bb)
	miss_end := l.b.current
	switch_block(&l.b, join_bb)
	l.terminated = false
	return phi(&l.b, addr_ty, []Value_ID{addr, missing}, []Block_ID{val_end, miss_end})
}

// lower_map_index_value lowers the value form `m[k]`: the value when the key is
// present, the zero value otherwise.
@(private)
lower_map_index_value :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	r, ok := lower_map_lookup(l, e.left, e.right)
	if !ok {
		return INVALID_VALUE
	}
	return lower_guarded_load(l, r.found, r.value, e.type)
}

// lower_map_index_found lowers `k in m` / `k not_in m`.
@(private)
lower_map_in :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	r, ok := lower_map_lookup(l, e.right, e.left)
	if !ok {
		return INVALID_VALUE
	}
	return r.found
}

// lower_map_index_addr lowers `&m[k]`: the value address when present, zero
// (null) otherwise - a missing key's address-of is nil, matching the reference
// compiler. Chained reads through the address must use
// lower_chained_base_addr instead.
@(private)
lower_map_index_addr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	r, ok := lower_map_lookup(l, e.left, e.right)
	if !ok {
		return INVALID_VALUE
	}
	// The cell address is computed as a u64 word (lower_map_lookup_run); the
	// join carries the address type of the index expression, so the hit arm
	// is retagged with a bitcast in its own block (a phi operand must match
	// the phi type, and a bitcast in the join block would not dominate the
	// incoming edge). Typed ^elem (not rawptr) so typed consumers - a ^elem
	// return, a store through the address - verify as well as rawptr ones.
	addr_ty := types.add_pointer(l.tt, e.type)
	missing := const_int(&l.b, addr_ty, 0)
	val_bb := create_block(&l.b)
	miss_bb := create_block(&l.b)
	join_bb := create_block(&l.b)
	cond_br(&l.b, r.found, val_bb, miss_bb)
	switch_block(&l.b, val_bb)
	l.terminated = false
	hit := coerce_operand(l, r.value, addr_ty)
	br(&l.b, join_bb)
	val_end := l.b.current
	switch_block(&l.b, miss_bb)
	l.terminated = false
	br(&l.b, join_bb)
	miss_end := l.b.current
	switch_block(&l.b, join_bb)
	l.terminated = false
	return phi(&l.b, addr_ty, []Value_ID{hit, missing}, []Block_ID{val_end, miss_end})
}

// lower_chained_base_addr lowers the base of a chained lvalue access (a field
// or element read through another lvalue). A map index is special: its plain
// address form is null for a missing key (the `&m[k]` rule), but a chained
// read through it must see the zero value instead, so the address is guarded
// with the address of a zeroed temp.
@(private)
lower_chained_base_addr :: proc(l: ^Lowerer, base: ^checked.Expr) -> Value_ID {
	if base.kind == .Index && base.left != nil && is_map_type(l, base.left.type) {
		addr := lower_map_index_addr(l, base)
		if l.failed {
			return INVALID_VALUE
		}
		return lower_nonnull_addr(l, addr, base.type)
	}
	bk := types.kind_of(l.tt, base.type)
	if bk == .Pointer || bk == .Multi_Pointer || bk == .Rawptr || !is_lvalue_kind(base.kind) {
		return lower_expr(l, base)
	}
	return lower_addr(l, base)
}

// lower_map_set_core inserts one already-lowered key/value pair into the map
// header at map_v through the set helper: the common part of `m[k] = v` and a
// map literal entry.
@(private)
lower_map_set_core :: proc(l: ^Lowerer, base_map: types.ID, map_v, key_v, val_v: Value_ID) -> bool {
	tt := l.tt
	minfo := types.info_of(tt, base_map)
	setter := find_proc_by_base(l, "__dynamic_map_set_without_hash")
	if setter < 0 {
		lower_fail(l, "map set helper not found")
		return false
	}
	key_addr := typed_temp(l, minfo.key_elem)
	store_typed(l, key_addr, key_v, minfo.key_elem)
	val_addr := typed_temp(l, minfo.elem)
	store_typed(l, val_addr, val_v, minfo.elem)
	info := map_info(&l.b, types.RAWPTR, base_map)
	loc := typed_temp(l, types.CALLER_LOCATION)
	mem_zero(&l.b, loc, i64((types.size_of(tt, types.CALLER_LOCATION) + 7) &~ 7))
	_, _ = call_helper(l, setter, []Value_ID{map_v, info, key_addr, val_addr, loc})
	return !l.failed
}

// lower_map_index_addr_insert lowers a map index used as a multi-assignment
// target: a missing key is inserted with a zero value and looked up again (the
// direct emitter's emit_map_index_addr(insert_missing=true)), so the returned
// address is always writable. The retry is bounded to one insert, like the
// direct emitter.
@(private)
lower_map_index_addr_insert :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	tt := l.tt
	p, prepared := lower_map_lookup_prepare(l, e.left, e.right)
	if !prepared {
		return INVALID_VALUE
	}
	minfo := types.info_of(tt, p.base_map)
	setter := find_proc_by_base(l, "__dynamic_map_set_without_hash")
	if setter < 0 {
		lower_fail(l, "map set helper not found")
		return INVALID_VALUE
	}
	retry := alloca(&l.b, types.BOOL)
	store(&l.b, retry, const_int(&l.b, types.BOOL, 0))
	lookup_bb := create_block(&l.b)
	insert_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	br(&l.b, lookup_bb)
	open_block(l, lookup_bb)
	r, ran := lower_map_lookup_run(l, p)
	if !ran {
		return INVALID_VALUE
	}
	retried := load(&l.b, retry, types.BOOL)
	stop := binary(&l.b, .Or, types.BOOL, r.found, retried)
	cond_br(&l.b, stop, done_bb, insert_bb)
	open_block(l, insert_bb)
	store(&l.b, retry, const_int(&l.b, types.BOOL, 1))
	zero := zero_mem_value(l, minfo.elem)
	info := map_info(&l.b, types.RAWPTR, p.base_map)
	loc := typed_temp(l, types.CALLER_LOCATION)
	mem_zero(&l.b, loc, i64((types.size_of(tt, types.CALLER_LOCATION) + 7) &~ 7))
	_, _ = call_helper(l, setter, []Value_ID{p.handle, info, p.key, zero, loc})
	if l.failed {
		return INVALID_VALUE
	}
	br(&l.b, lookup_bb)
	open_block(l, done_bb)
	// Same retag as lower_map_index_addr: the cell address word is u64, the
	// result is ^elem (the multi-assign store through it needs a pointer).
	addr_ty := types.add_pointer(tt, e.type)
	return select_value(&l.b, addr_ty, r.found, coerce_operand(l, r.value, addr_ty), const_int(&l.b, addr_ty, 0))
}

// lower_map_insert lowers `m[k] = v` through the set helper.
@(private)
lower_map_insert :: proc(l: ^Lowerer, lhs: ^checked.Expr, rhs: ^checked.Expr) -> bool {
	base_map := map_base_type(l, lhs.left.type)
	if types.kind_of(l.tt, base_map) != .Map {
		return false
	}
	// Evaluation order mirrors the direct emitter: map, key, value.
	map_v := lower_expr(l, lhs.left)
	if l.failed {
		return false
	}
	kv := lower_expr(l, lhs.right)
	if l.failed {
		return false
	}
	vv := lower_expr(l, rhs)
	if l.failed {
		return false
	}
	return lower_map_set_core(l, base_map, map_v, kv, vv)
}

// lower_map_literal lowers `map[K]V{k = v, ...}`: the make header (zeroed,
// carrying the context allocator) and one set-helper call per entry, exactly
// like the direct emitter's emit_map_literal. The value is the header address.
@(private)
lower_map_literal :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base_map := map_base_type(l, e.type)
	if types.kind_of(l.tt, base_map) != .Map {
		lower_fail(l, "map literal of a non-map type")
		return INVALID_VALUE
	}
	hdr, _ := lower_make_map(l, nil, nil, allocator_info(l), base_map)
	if l.failed {
		return INVALID_VALUE
	}
	for i := 0; i + 1 < len(e.args); i += 2 {
		key_v := lower_expr(l, e.args[i])
		if l.failed {
			return INVALID_VALUE
		}
		val_v := lower_expr(l, e.args[i + 1])
		if l.failed {
			return INVALID_VALUE
		}
		if !lower_map_set_core(l, base_map, hdr, key_v, val_v) {
			return INVALID_VALUE
		}
	}
	return hdr
}

// lower_map_delete lowers `delete(m, k)` (a Clear with or_index 1).
@(private)
lower_map_delete :: proc(l: ^Lowerer, e: ^checked.Expr) -> bool {
	if len(e.args) < 1 {
		lower_fail(l, "delete without a key")
		return false
	}
	base_map := map_base_type(l, e.left.type)
	if types.kind_of(l.tt, base_map) != .Map {
		return false
	}
	minfo := types.info_of(l.tt, base_map)
	eraser := find_proc_by_base(l, "map_erase_dynamic")
	if eraser < 0 {
		lower_fail(l, "map erase helper not found")
		return false
	}
	key_addr := typed_temp(l, minfo.key_elem)
	kv := lower_expr(l, e.args[0])
	if l.failed {
		return false
	}
	store_typed(l, key_addr, kv, minfo.key_elem)
	map_v := lower_expr(l, e.left)
	if l.failed {
		return false
	}
	info := map_info(&l.b, types.RAWPTR, base_map)
	_, _ = call_helper(l, eraser, []Value_ID{map_v, info, key_addr})
	return !l.failed
}

// lower_map_clear lowers `clear(m)`.
@(private)
lower_map_clear :: proc(l: ^Lowerer, map_expr: ^checked.Expr) -> bool {
	base_map := map_base_type(l, map_expr.type)
	if types.kind_of(l.tt, base_map) != .Map {
		return false
	}
	clearer := find_proc_by_base(l, "map_clear_dynamic")
	if clearer < 0 {
		lower_fail(l, "map clear helper not found")
		return false
	}
	map_v := lower_expr(l, map_expr)
	if l.failed {
		return false
	}
	info := map_info(&l.b, types.RAWPTR, base_map)
	_, _ = call_helper(l, clearer, []Value_ID{map_v, info})
	return !l.failed
}

// --- any boxing, type tags and type assertions ---

// zero_mem_value returns the address of a zeroed temp object of `ty` (the
// memory-object form of a zero value).
@(private)
zero_mem_value :: proc(l: ^Lowerer, ty: types.ID) -> Value_ID {
	size := max(types.size_of(l.tt, ty), 1)
	sz := (size + 7) &~ 7
	buf := append_inst(&l.b, Inst{
		kind = .Alloca,
		type = types.add_pointer(l.tt, ty),
		size = i64(sz),
		align = i64(max(types.align_of(l.tt, ty), 8)),
	})
	mem_zero(&l.b, buf, i64(sz))
	return buf
}

// lower_any_construct boxes a value into `any` ({data, type id}). An
// addressable source aliases its address, the direct emitter's rule (reflection
// depends on it); anything else is parked in a temp.
@(private)
lower_any_construct :: proc(l: ^Lowerer, e: ^checked.Expr, force_copy := false) -> Value_ID {
	src := e.left
	src_ty := src.type
	if types.kind_of(l.tt, src_ty) == .Any {
		// Already an `any` (or a nil literal typed as one): nothing to box.
		return lower_expr(l, src)
	}
	return lower_box_any(l, e.type, src, force_copy)
}

// lower_box_any boxes the value of `src` into result type `any_ty`
// ({data, type id}). force_copy boxes a copy even of an addressable source:
// multi-assignment evaluates every right-hand side before any store, and a
// target may overwrite the boxed source, so the direct emitter disables its
// lvalue aliasing there (in_multi_assign).
@(private)
lower_box_any :: proc(l: ^Lowerer, any_ty: types.ID, src: ^checked.Expr, force_copy := false) -> Value_ID {
	src_ty := src.type
	addr: Value_ID
	is_lvalue := false
	#partial switch src.kind {
	case .Local, .Global, .Field:
		is_lvalue = true
	case .Deref:
		// A load intrinsic's result is a value: box a copy of it.
		is_lvalue = !src.is_load_result
	case .Index:
		is_lvalue = types.kind_of(l.tt, src.left.type) != .Map
	}
	if is_lvalue {
		addr = lower_addr(l, src)
		if l.failed {
			return INVALID_VALUE
		}
		if force_copy {
			sz := types.size_of(l.tt, src_ty)
			if sz > 0 {
				tmp := alloca(&l.b, src_ty)
				blit(&l.b, tmp, addr, i64(sz))
				addr = tmp
			}
		}
	} else {
		v := lower_expr(l, src)
		if l.failed {
			return INVALID_VALUE
		}
		if value_class(l.tt, src_ty) == .Mem {
			if src.is_load_result {
				// A load result is a value: copy the loaded bytes so the
				// `any` does not alias the memory the load read from.
				tmp := alloca(&l.b, src_ty)
				blit(&l.b, tmp, v, i64(types.size_of(l.tt, src_ty)))
				addr = tmp
			} else {
				// Aggregates already evaluate to their address.
				addr = v
			}
		} else {
			tmp := alloca(&l.b, src_ty)
			store(&l.b, tmp, v)
			addr = tmp
		}
	}
	tid := const_int(&l.b, types.U64, lower_image_id(l, src_ty))
	return make_pair(&l.b, any_ty, addr, tid)
}

// Type_Tag is the runtime type identity of a union or any value: the tag as an
// unsigned 64-bit word, the address of the payload object and, for `any`, the
// header pair.
@(private)
Type_Tag :: struct {
	tag:      Value_ID,
	payload:  Value_ID, // address of the payload object
	header:   Value_ID, // the `any` header pair (INVALID for unions)
	is_union: bool,
	base:     types.ID,
}

@(private)
lower_type_tag :: proc(l: ^Lowerer, base: ^checked.Expr) -> (t: Type_Tag, ok: bool) {
	if base == nil {
		lower_fail(l, "type operation without a base value")
		return {}, false
	}
	base_ty := resolve_distinct_type(l.tt, base.type)
	t.base = base_ty
	t.header = INVALID_VALUE
	k := types.kind_of(l.tt, base_ty)
	if k == .Union {
		addr := lower_expr(l, base)
		if l.failed {
			return {}, false
		}
		udata := types.union_data(l.tt, base_ty)
		if udata.tag_size == 0 {
			// Tagless union: derive the effective tag from the pointer value
			// (nil -> 0, non-nil -> the single variant's logical tag).
			ptr_ty := types.add_pointer(l.tt, types.U64)
			word := load(&l.b, field_ptr(&l.b, addr, 0, ptr_ty), types.U64)
			is_non_nil := icmp(&l.b, .Ne, types.BOOL, word, const_int(&l.b, types.U64, 0))
			one := const_int(&l.b, types.U64, 1)
			zero := const_int(&l.b, types.U64, 0)
			t.tag = select_value(&l.b, types.U64, is_non_nil, one, zero)
			t.payload = addr
			t.is_union = true
			return t, true
		}
		tag_ty := union_tag_type(udata.tag_size)
		tag_ptr := field_ptr(&l.b, addr, udata.tag_offset, types.add_pointer(l.tt, tag_ty))
		raw := load(&l.b, tag_ptr, tag_ty)
		t.tag = convert_value(l, raw, tag_ty, types.U64)
		t.payload = addr
		t.is_union = true
		return t, true
	}
	if k == .Any {
		v := lower_expr(l, base)
		if l.failed {
			return {}, false
		}
		t.header = v
		t.tag = pair_hi(&l.b, types.U64, v)
		t.payload = pair_lo(&l.b, types.RAWPTR, v)
		return t, true
	}
	lower_failf(l, "type operation on unsupported type %s", types.name_of(l.tt, base.type))
	return {}, false
}

// lower_type_info_base implements type_info_base for a runtime `^Type_Info`:
// while the value's variant tag is Type_Info_Named, follow the Named's base
// pointer. This is the direct emitter's or_index == 1 loop of Type_Info_Of,
// expressed with a loop-carried slot. When the program carries no RTTI
// structures (or the variant/base fields cannot be resolved) the value is
// returned unchanged, exactly like the direct emitter.
@(private)
lower_type_info_base :: proc(l: ^Lowerer, ti: Value_ID, result_ty: types.ID) -> Value_ID {
	tt := l.tt
	ti_struct := types.find_by_suffix(tt, "$Type_Info")
	named := types.find_by_suffix(tt, "$Type_Info_Named")
	if ti_struct == types.INVALID || named == types.INVALID {
		return ti
	}
	variant_off := -1
	union_id := types.INVALID
	for f in types.struct_data(tt, ti_struct).fields {
		if f.name == "variant" {
			variant_off = f.offset
			union_id = f.type
			break
		}
	}
	if variant_off < 0 || types.kind_of(tt, union_id) != .Union {
		return ti
	}
	base_off := -1
	base_ty := types.INVALID
	for f in types.struct_data(tt, named).fields {
		if f.name == "base" {
			base_off = f.offset
			base_ty = f.type
			break
		}
	}
	if base_off < 0 {
		return ti
	}
	udata := types.union_data(tt, union_id)
	named_tag: u64
	for v in udata.variants {
		cand := v
		if types.kind_of(tt, cand) == .Pointer {
			cand = types.elem_of(tt, cand)
		}
		if cand == named {
			named_tag, _ = types.union_tag_for_variant(tt, union_id, v)
			break
		}
	}
	tag_ty: types.ID
	switch udata.tag_size {
	case 1: tag_ty = types.U8
	case 2: tag_ty = types.U16
	case 4: tag_ty = types.U32
	case 8: tag_ty = types.U64
	case:
		lower_failf(l, "type_info_base: %d-byte union tag", udata.tag_size)
		return INVALID_VALUE
	}
	tag_ptr_ty := types.add_pointer(tt, tag_ty)
	base_ptr_ty := types.add_pointer(tt, base_ty)

	// The loop-carried pointer lives in a slot: the back edge stores the
	// unwrapped base, the header reloads it. (A phi would need its second
	// incoming before that value exists; mem2reg promotes the slot later
	// when it can.)
	slot := alloca(&l.b, result_ty)
	store(&l.b, slot, ti)
	loop_bb := create_block(&l.b)
	unwrap_bb := create_block(&l.b)
	exit_bb := create_block(&l.b)
	br(&l.b, loop_bb)
	switch_block(&l.b, loop_bb)
	l.terminated = false
	cur := load(&l.b, slot, result_ty)
	tag_ptr := field_ptr(&l.b, cur, variant_off + udata.tag_offset, tag_ptr_ty)
	tag := load(&l.b, tag_ptr, tag_ty)
	tag64 := convert_value(l, tag, tag_ty, types.U64)
	if l.failed {
		return INVALID_VALUE
	}
	is_named := icmp(&l.b, .Eq, types.BOOL, tag64, const_int(&l.b, types.U64, named_tag))
	cond_br(&l.b, is_named, unwrap_bb, exit_bb)
	switch_block(&l.b, unwrap_bb)
	l.terminated = false
	base_ptr := field_ptr(&l.b, cur, base_off, base_ptr_ty)
	base := load(&l.b, base_ptr, base_ty)
	if base_ty != result_ty {
		base = convert_value(l, base, base_ty, result_ty)
		if l.failed {
			return INVALID_VALUE
		}
	}
	store(&l.b, slot, base)
	br(&l.b, loop_bb)
	switch_block(&l.b, exit_bb)
	l.terminated = false
	return load(&l.b, slot, result_ty)
}

// payload_ptr re-types a payload address as a pointer to `ty` at offset 0, so
// loads and stores through it satisfy the IR verifier's pointee rule.
@(private)
payload_ptr :: proc(l: ^Lowerer, payload: Value_ID, ty: types.ID) -> Value_ID {
	return field_ptr(&l.b, payload, 0, types.add_pointer(l.tt, ty))
}

// shim_variant_of: the deprecated Type_Info.variant shim. When `target` is not
// a variant itself but `^target` is (the union holds pointers), returns the
// pointer variant; otherwise INVALID.
@(private)
shim_variant_of :: proc(l: ^Lowerer, union_id, target: types.ID) -> types.ID {
	if types.kind_of(l.tt, union_id) != .Union {
		return types.INVALID
	}
	variants := types.union_data(l.tt, union_id).variants
	for vt in variants {
		if vt == target {
			return types.INVALID
		}
	}
	for vt in variants {
		elem := resolve_distinct_type(l.tt, vt)
		if types.kind_of(l.tt, elem) == .Pointer && types.elem_of(l.tt, elem) == target {
			return vt
		}
	}
	return types.INVALID
}

// lower_type_switch_bind copies a matched type-switch case's payload into its
// bound local (or aliases it for a ref binding). The default case binds the
// whole base value.
@(private)
lower_type_switch_bind :: proc(l: ^Lowerer, c: ^checked.Switch_Case, t: Type_Tag) {
	bt := c.bound_type
	if bt == types.INVALID || bt == types.VOID {
		return
	}
	addr := local_slot(l, c.bound_local)
	if l.failed {
		return
	}
	// Deprecated Type_Info.variant shim: the payload holds `^T` while the case
	// binds `T` (value) or `^T` (reference); dereference the stored pointer.
	shim_ptr := INVALID_VALUE
	if t.is_union {
		target := bt
		if c.bound_ref && types.kind_of(l.tt, target) == .Pointer {
			target = types.elem_of(l.tt, target)
		}
		if shim_variant_of(l, t.base, target) != types.INVALID {
			ptr_ty := types.add_pointer(l.tt, target)
			shim_ptr = load(&l.b, payload_ptr(l, t.payload, ptr_ty), ptr_ty)
		}
	}
	if c.bound_ref {
		// The bound local is a reference: its type is already a pointer to
		// the payload type (sema declares it ^bound_type), so the stored
		// value is the payload address retyped to the local's type - not a
		// pointer to it.
		if shim_ptr != INVALID_VALUE {
			store(&l.b, addr, shim_ptr)
			return
		}
		ref_ty := bt
		if types.kind_of(l.tt, bt) == .Pointer {
			ref_ty = types.elem_of(l.tt, bt)
		}
		store(&l.b, addr, payload_ptr(l, t.payload, ref_ty))
		return
	}
	// The default case (and `case nil`, bound to the base type) binds the
	// whole base value: for an `any` that is its {data, typeid} header.
	if (c.is_default || bt == t.base) && !t.is_union {
		store(&l.b, addr, t.header)
		return
	}
	if shim_ptr != INVALID_VALUE {
		if value_class(l.tt, bt) == .Mem {
			blit(&l.b, addr, shim_ptr, i64(types.size_of(l.tt, bt)))
		} else {
			v := load(&l.b, payload_ptr(l, shim_ptr, bt), bt)
			store(&l.b, addr, v)
		}
		return
	}
	if value_class(l.tt, bt) == .Mem {
		blit(&l.b, addr, t.payload, i64(types.size_of(l.tt, bt)))
		return
	}
	v := load(&l.b, payload_ptr(l, t.payload, bt), bt)
	store(&l.b, addr, v)
}

// Type_Assert_Result is the payload address and the tag-match condition of a
// type assertion.
@(private)
Type_Assert_Result :: struct {
	payload: Value_ID,
	ok:      Value_ID,
}

// lower_type_assert computes a type assertion's tag comparison and payload
// address without branching: the single-value form aborts on mismatch, the
// `v, ok :=` form uses `ok`.
@(private)
lower_type_assert :: proc(l: ^Lowerer, e: ^checked.Expr) -> (r: Type_Assert_Result, ok: bool) {
	t, tagged := lower_type_tag(l, e.left)
	if !tagged {
		return {}, false
	}
	want := lower_image_id(l, e.type)
	r.payload = t.payload
	if types.kind_of(l.tt, t.base) == .Union {
		tv, found := types.union_tag_for_variant(l.tt, t.base, e.type)
		if !found {
			// Deprecated Type_Info.variant shim (`.(T)` while the union holds
			// `^T`): compare against the pointer variant's tag and yield the
			// stored pointer as the payload address.
			vt := shim_variant_of(l, t.base, e.type)
			if vt == types.INVALID {
				lower_failf(l, "type assertion to non-variant type %s", types.name_of(l.tt, e.type))
				return {}, false
			}
			tv, found = types.union_tag_for_variant(l.tt, t.base, vt)
			if !found {
				lower_failf(l, "type assertion to non-variant type %s", types.name_of(l.tt, e.type))
				return {}, false
			}
			ptr_ty := types.add_pointer(l.tt, e.type)
			r.payload = load(&l.b, payload_ptr(l, t.payload, ptr_ty), ptr_ty)
		}
		want = tv
	}
	r.ok = icmp(&l.b, .Eq, types.BOOL, t.tag, const_int(&l.b, types.U64, want))
	return r, true
}

@(private)
lower_type_assert_abort :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	r, asserted := lower_type_assert(l, e)
	if !asserted {
		return INVALID_VALUE
	}
	ok_bb := create_block(&l.b)
	fail_bb := create_block(&l.b)
	cond_br(&l.b, r.ok, ok_bb, fail_bb)
	switch_block(&l.b, fail_bb)
	l.terminated = false
	lower_abort(l, nil, .Type_Assertion)
	switch_block(&l.b, ok_bb)
	l.terminated = false
	if value_class(l.tt, e.type) == .Mem {
		// Same retype as the or_else arm: the payload address is ^union,
		// the result is ^e.type (M8.160).
		return payload_ptr(l, r.payload, e.type)
	}
	return load(&l.b, payload_ptr(l, r.payload, e.type), e.type)
}

// lower_multi_result lowers one slot of a multi-result expression: a result
// extract of a spread multi-return call, or the value/ok slots of a type
// assertion.
@(private)
lower_multi_result :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if e.left == nil {
		lower_failf(l, "unsupported multi-result expression")
		return INVALID_VALUE
	}
	return lower_multi_result_slot(l, e.left, e.or_index, e.type)
}

// lower_multi_result_slot lowers result `or_index` (of type `slot_type`) of a
// multi-valued expression `left`.
@(private)
lower_multi_result_slot :: proc(l: ^Lowerer, left: ^checked.Expr, or_index: int, slot_type: types.ID) -> Value_ID {
	if left.kind == .Overflow_Op {
		pair, ok := lower_overflow_pair(l, left)
		if !ok {
			return INVALID_VALUE
		}
		if or_index != 0 && or_index != 1 {
			lower_failf(l, "unsupported multi-result slot %d", or_index)
			return INVALID_VALUE
		}
		src := or_index == 0 ? pair.value : pair.flag
		src_type := or_index == 0 ? left.type : types.BOOL
		if src_type == slot_type {
			return src
		}
		if types.kind_of(l.tt, slot_type) == .Union {
			return lower_union_construct(l, slot_type, src_type, src)
		}
		return coerce_value_type(l, src, slot_type)
	}
	if left.kind == .Soa_Unzip {
		return lower_soa_unzip_slot(l, left, or_index, slot_type)
	}
	if left.kind == .Simd_Deinterleave {
		return lower_deinterleave_slot(l, left, or_index, slot_type)
	}
	if is_multi_call_expr(l, left) {
		// A spread multi-return call used as a subexpression (call arguments,
		// a struct/array literal expansion, a variadic pack, return
		// forwarding through another call): sema emits one Multi_Result
		// extract per result, all sharing this call node. Materialize the
		// call once into its result buffer (cached per statement, like the
		// direct emitter's get_multi_call_buffer) and read the slot, so the
		// callee runs exactly once.
		rets, rets_owned := multi_call_result_types(l, left)
		defer if rets_owned {
			delete(rets)
		}
		if or_index < 0 || or_index >= len(rets) {
			lower_failf(l, "unsupported multi-result slot %d", or_index)
			return INVALID_VALUE
		}
		buf, cached := l.multi_buffers[left]
		if !cached {
			buf = lower_multi_call(l, left)
			if l.failed {
				return INVALID_VALUE
			}
			l.multi_buffers[left] = buf
		}
		cursor := 0
		off := 0
		for rt, i in rets {
			o := multi_return_slot_offset(l.tt, rt, &cursor)
			if i == or_index {
				off = o
			}
		}
		src_type := rets[or_index]
		src := slot_value(l, buf, off, src_type)
		if src_type == slot_type {
			return src
		}
		if types.kind_of(l.tt, slot_type) == .Union {
			return lower_union_construct(l, slot_type, src_type, src)
		}
		return coerce_value_type(l, src, slot_type)
	}
	if left.kind != .Type_Assert {
		lower_failf(l, "unsupported multi-result expression: %v", left.kind)
		return INVALID_VALUE
	}
	r, asserted := lower_type_assert(l, left)
	if !asserted {
		return INVALID_VALUE
	}
	if or_index == 1 {
		return r.ok
	}
	if or_index != 0 {
		lower_failf(l, "unsupported multi-result slot %d", or_index)
		return INVALID_VALUE
	}
	// Value slot: the payload when the tag matches, the zero value otherwise.
	val_bb := create_block(&l.b)
	zero_bb := create_block(&l.b)
	join_bb := create_block(&l.b)
	cond_br(&l.b, r.ok, val_bb, zero_bb)
	switch_block(&l.b, val_bb)
	l.terminated = false
	hot: Value_ID
	if value_class(l.tt, slot_type) == .Mem {
		hot = payload_ptr(l, r.payload, slot_type)
	} else {
		hot = load(&l.b, payload_ptr(l, r.payload, slot_type), slot_type)
	}
	hot_end := l.b.current
	br(&l.b, join_bb)
	switch_block(&l.b, zero_bb)
	l.terminated = false
	cold: Value_ID
	if value_class(l.tt, slot_type) == .Mem {
		cold = zero_mem_value(l, slot_type)
	} else {
		cold = zero_value(l, slot_type)
	}
	cold_end := l.b.current
	br(&l.b, join_bb)
	switch_block(&l.b, join_bb)
	l.terminated = false
	return phi(&l.b, slot_type, []Value_ID{hot, cold}, []Block_ID{hot_end, cold_end})
}

// lower_union_source_nil_cond builds the "source value is nil" condition for
// a #shared_nil union constructor (mirroring emit_source_nil_branch in the
// direct emitter). Returns (cond, true) when the source kind has a nil value.
@(private)
lower_union_source_nil_cond :: proc(l: ^Lowerer, src_ty: types.ID, x: Value_ID) -> (cond: Value_ID, has: bool) {
	tt := l.tt
	src_base := resolve_distinct_type(tt, src_ty)
	kind := types.kind_of(tt, src_base)
	cls := value_class(tt, src_base)
	if cls == .Int {
		#partial switch kind {
		case .Int, .U8, .I8, .U16, .I16, .U32, .I32, .I64, .U64, .Bool,
		     .Pointer, .Multi_Pointer, .Rawptr, .CString, .Procedure, .Typeid,
		     .Map, .Bit_Set:
			zero := const_int(&l.b, l.fn.values[int(x)].type, 0)
			cond = icmp(&l.b, .Eq, types.BOOL, x, zero)
			return cond, true
		}
		return INVALID_VALUE, false
	}
	if cls == .Pair_Int {
		if kind == .String || kind == .Slice {
			zero := const_int(&l.b, types.RAWPTR, 0)
			data := pair_lo(&l.b, types.RAWPTR, x)
			cond = icmp(&l.b, .Eq, types.BOOL, data, zero)
			return cond, true
		}
		if kind == .Any {
			lo := pair_lo(&l.b, types.U64, x)
			hi := pair_hi(&l.b, types.U64, x)
			both := binary(&l.b, .Or, types.U64, lo, hi)
			zero := const_int(&l.b, types.U64, 0)
			cond = icmp(&l.b, .Eq, types.BOOL, both, zero)
			return cond, true
		}
		return INVALID_VALUE, false
	}
	if cls == .Mem && kind == .Union {
		udata := types.union_data(tt, src_base)
		if udata.tag_size == 0 {
			ptr_ty := types.add_pointer(tt, types.U64)
			word := load(&l.b, field_ptr(&l.b, x, 0, ptr_ty), types.U64)
			cond = icmp(&l.b, .Eq, types.BOOL, word, const_int(&l.b, types.U64, 0))
			return cond, true
		}
		tag_ty := union_tag_type(udata.tag_size)
		tag_ptr := field_ptr(&l.b, x, udata.tag_offset, types.add_pointer(tt, tag_ty))
		tag_v := load(&l.b, tag_ptr, tag_ty)
		zero := const_int(&l.b, tag_ty, 0)
		cond = icmp(&l.b, .Eq, types.BOOL, tag_v, zero)
		return cond, true
	}
	return INVALID_VALUE, false
}

@(private)
lower_union_construct :: proc(l: ^Lowerer, union_ty, src_ty: types.ID, x: Value_ID) -> Value_ID {
	base := resolve_distinct_type(l.tt, union_ty)
	udata := types.union_data(l.tt, base)
	size := udata.size
	if size <= 0 {
		size = 1
	}
	sz := (size + 7) &~ 7
	al := max(udata.align, 8)
	buf := append_inst(&l.b, Inst{
		kind = .Alloca,
		type = types.add_pointer(l.tt, union_ty),
		size = i64(sz),
		align = i64(al),
	})
	mem_zero(&l.b, buf, i64(sz))
	src_base := resolve_distinct_type(l.tt, src_ty)
	nil_cond := INVALID_VALUE
	has_nil := false
	if udata.shared_nil {
		nil_cond, has_nil = lower_union_source_nil_cond(l, src_ty, x)
		if l.failed {
			return INVALID_VALUE
		}
	}
	tag, found := types.union_tag_for_variant(l.tt, base, src_ty)
	if !found {
		lower_failf(l, "union variant %s not found", types.name_of(l.tt, src_ty))
		return INVALID_VALUE
	}
	tag_ty := union_tag_type(udata.tag_size)
	store_payload :: proc(l2: ^Lowerer, ud: ^types.Union_Data, buf_v: Value_ID, x_v: Value_ID, src_b: types.ID, src_t: types.ID, tag_t: types.ID, tag_v: u64) {
		if value_class(l2.tt, src_b) == .Mem {
			blit(&l2.b, buf_v, x_v, i64(types.size_of(l2.tt, src_b)))
		} else {
			ptr := field_ptr(&l2.b, buf_v, 0, types.add_pointer(l2.tt, src_t))
			store(&l2.b, ptr, x_v)
		}
		if ud.tag_size == 0 {
			// Tagless union: the payload is the whole value.
			return
		}
		tag_ptr := field_ptr(&l2.b, buf_v, ud.tag_offset, types.add_pointer(l2.tt, tag_t))
		store(&l2.b, tag_ptr, const_int(&l2.b, tag_t, tag_v))
	}
	if has_nil {
		store_bb := create_block(&l.b)
		skip_bb := create_block(&l.b)
		join_bb := create_block(&l.b)
		cond_br(&l.b, nil_cond, skip_bb, store_bb)
		switch_block(&l.b, store_bb)
		l.terminated = false
		store_payload(l, udata, buf, x, src_base, src_ty, tag_ty, tag)
		br(&l.b, join_bb)
		switch_block(&l.b, skip_bb)
		l.terminated = false
		br(&l.b, join_bb)
		switch_block(&l.b, join_bb)
		l.terminated = false
		return buf
	}
	store_payload(l, udata, buf, x, src_base, src_ty, tag_ty, tag)
	return buf
}

// lower_cstring_to_string builds a string header from a cstring without
// copying its bytes. The length is the number of elements before the first
// NUL; nil has length zero.
@(private)
lower_cstring_to_string :: proc(l: ^Lowerer, e: ^checked.Expr, x: Value_ID) -> Value_ID {
	src := e.left.type
	dst := e.type
	is_u16 := types.info_of(l.tt, src).string_encoding == 1
	elem := types.U8
	stride := 1
	if is_u16 {
		elem = types.U16
		stride = 2
	}
	ptr_ty := types.add_pointer(l.tt, elem)
	data := as_type(l, x, ptr_ty)
	zero := const_int(&l.b, types.INT, 0)
	one := const_int(&l.b, types.INT, 1)
	nil_bb := create_block(&l.b)
	loop_bb := create_block(&l.b)
	body_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	pre := l.b.current
	is_nil := icmp(&l.b, .Eq, types.BOOL, data, const_int(&l.b, ptr_ty, 0))
	cond_br(&l.b, is_nil, nil_bb, loop_bb)

	switch_block(&l.b, nil_bb)
	l.terminated = false
	br(&l.b, done_bb)

	switch_block(&l.b, loop_bb)
	l.terminated = false
	len_phi := phi(&l.b, types.INT, []Value_ID{zero, zero}, []Block_ID{pre, body_bb})
	addr := elem_ptr(&l.b, data, len_phi, stride, 0, ptr_ty)
	ch := load(&l.b, addr, elem)
	is_nul := icmp(&l.b, .Eq, types.BOOL, ch, const_int(&l.b, elem, 0))
	cond_br(&l.b, is_nul, done_bb, body_bb)

	switch_block(&l.b, body_bb)
	l.terminated = false
	next_len := add(&l.b, types.INT, len_phi, one)
	br(&l.b, loop_bb)
	len_inst := &l.fn.insts[int(l.fn.values[int(len_phi)].inst)]
	l.fn.operands[int(len_inst.args_start) + 1] = next_len
	l.fn.phi_preds[int(len_inst.preds_start) + 1] = body_bb

	switch_block(&l.b, done_bb)
	l.terminated = false
	len_result := phi(&l.b, types.INT, []Value_ID{zero, len_phi}, []Block_ID{nil_bb, loop_bb})
	return make_pair(&l.b, dst, data, len_result)
}

// lower_bool_conversion reinterprets a bool as a one-byte integer (and back):
// the IR has no Ext between a bool and an integer, but a bool is a byte.
@(private)
lower_bool_conversion :: proc(l: ^Lowerer, src, dst: types.ID, x: Value_ID) -> Value_ID {
	sk := types.kind_of(l.tt, src)
	dk := types.kind_of(l.tt, dst)
	if sk == .Bool && dk == .Bool {
		return x
	}
	if dk == .Bool {
		// Nonzero test (the direct emitter's test + setne); float sources
		// test their bit pattern, as it does.
		v := x
		if is_float_scalar(sk) {
			v = convert(&l.b, .Bitcast, sk == .F32 ? types.U32 : types.U64, x)
		}
		vt := fn_operand_type(l, v)
		return icmp(&l.b, .Ne, types.BOOL, v, const_int(&l.b, vt, 0))
	}
	// bool -> T: the 0/1 byte is already the integer value.
	w := convert(&l.b, .Bitcast, types.U8, x)
	if types.size_of(l.tt, dst) == 1 {
		return convert(&l.b, .Bitcast, dst, w)
	}
	return convert(&l.b, .Ext, dst, w, 0)
}

// complex_component extracts component `idx` (0 real, 1 imag) of a complex
// value: a pair word for complex128, or the packed half of a complex64 (f32
// halves) or complex32 (f16 halves).
@(private)
complex_component :: proc(l: ^Lowerer, x: Value_ID, ty: types.ID, idx: int) -> Value_ID {
	base := resolve_distinct_type(l.tt, ty)
	elem := types.elem_of(l.tt, base)
	esize := types.size_of(l.tt, elem)
	if value_class(l.tt, base) == .Pair_Float {
		return idx == 0 ? pair_lo(&l.b, elem, x) : pair_hi(&l.b, elem, x)
	}
	size := types.size_of(l.tt, base)
	wty: types.ID = size == 4 ? types.U32 : types.U64
	bits := convert(&l.b, .Bitcast, wty, x)
	w := bits
	if shift := idx * esize * 8; shift > 0 {
		w = binary(&l.b, .Shr, wty, bits, const_int(&l.b, wty, u64(shift)))
	}
	half_ty: types.ID = esize == 2 ? types.U16 : (esize == 4 ? types.U32 : types.U64)
	half := convert(&l.b, .Trunc, half_ty, w)
	return convert(&l.b, .Bitcast, elem, half)
}

// complex_pack builds a complex value from its components (real low).
@(private)
complex_pack :: proc(l: ^Lowerer, ty: types.ID, re, im: Value_ID) -> Value_ID {
	base := resolve_distinct_type(l.tt, ty)
	elem := types.elem_of(l.tt, base)
	esize := types.size_of(l.tt, elem)
	if value_class(l.tt, base) == .Pair_Float {
		return make_pair(&l.b, ty, re, im)
	}
	size := types.size_of(l.tt, base)
	wty: types.ID = size == 4 ? types.U32 : types.U64
	half_ty: types.ID = esize == 2 ? types.U16 : (esize == 4 ? types.U32 : types.U64)
	lo := convert(&l.b, .Bitcast, half_ty, re)
	hi := convert(&l.b, .Bitcast, half_ty, im)
	wide := binary(&l.b, .Or, wty,
		convert(&l.b, .Ext, wty, lo, 0),
		binary(&l.b, .Shl, wty, convert(&l.b, .Ext, wty, hi, 0), const_int(&l.b, wty, u64(esize * 8))))
	return convert(&l.b, .Bitcast, ty, wide)
}

// complex_component_op applies a float operation to two components: f32/f64
// halves run directly, f16 halves widen and narrow back.
@(private)
complex_component_op :: proc(l: ^Lowerer, word: Inst_Kind, elem: types.ID, a, b: Value_ID) -> Value_ID {
	if types.kind_of(l.tt, elem) == .F16 {
		af := convert(&l.b, .FPExt, types.F32, a)
		bf := convert(&l.b, .FPExt, types.F32, b)
		r := binary(&l.b, word, types.F32, af, bf)
		return convert(&l.b, .FPTrunc, elem, r)
	}
	return binary(&l.b, word, elem, a, b)
}

// f16_flip_sign flips one half's sign bit, keeping NaN payloads.
@(private)
f16_flip_sign :: proc(l: ^Lowerer, elem: types.ID, v: Value_ID) -> Value_ID {
	bits := convert(&l.b, .Bitcast, types.U16, v)
	flipped := binary(&l.b, .Xor, types.U16, bits, const_int(&l.b, types.U16, 0x8000))
	return convert(&l.b, .Bitcast, elem, flipped)
}

// lower_complex_div_scaled is the oracle's complex division
// (base:runtime quo_complex32/64/128, M8.167 for complex32, M8.180 for
// complex64/128): Smith's scaled formula at the component type `elem`,
// not the naive ((ar*br + ai*bi)/d, (ai*br - ar*bi)/d), d = br*br + bi*bi,
// which overflows to a NaN for operands whose squares overflow and rounds
// differently in the last place. Both arms are evaluated and selected on
// abs(br) >= abs(bi) (an unordered comparison selects the second arm, as
// the ordered >= in the runtime proc does), which is bit-identical to
// branching: the discarded arm's results are pure values.
@(private)
lower_complex_div_scaled :: proc(l: ^Lowerer, elem: types.ID, ar, ai, br, bi: Value_ID) -> (re, im: Value_ID) {
	bits_ty: types.ID = types.kind_of(l.tt, elem) == .F32 ? types.U32 : types.U64
	sign_mask := const_int(&l.b, bits_ty, bits_ty == types.U32 ? 0x7fff_ffff : 0x7fff_ffff_ffff_ffff)
	br_abs := convert(&l.b, .Bitcast, elem,
		binary(&l.b, .And, bits_ty, convert(&l.b, .Bitcast, bits_ty, br), sign_mask))
	bi_abs := convert(&l.b, .Bitcast, elem,
		binary(&l.b, .And, bits_ty, convert(&l.b, .Bitcast, bits_ty, bi), sign_mask))
	real_dominant := fcmp(&l.b, .Ge, br_abs, bi_abs)

	ratio_a := binary(&l.b, .FDiv, elem, bi, br)
	denom_a := binary(&l.b, .FAdd, elem, br,
		binary(&l.b, .FMul, elem, ratio_a, bi))
	re_a := binary(&l.b, .FDiv, elem,
		binary(&l.b, .FAdd, elem, ar, binary(&l.b, .FMul, elem, ai, ratio_a)),
		denom_a)
	im_a := binary(&l.b, .FDiv, elem,
		binary(&l.b, .FSub, elem, ai, binary(&l.b, .FMul, elem, ar, ratio_a)),
		denom_a)

	ratio_b := binary(&l.b, .FDiv, elem, br, bi)
	denom_b := binary(&l.b, .FAdd, elem, bi,
		binary(&l.b, .FMul, elem, ratio_b, br))
	re_b := binary(&l.b, .FDiv, elem,
		binary(&l.b, .FAdd, elem, binary(&l.b, .FMul, elem, ar, ratio_b), ai),
		denom_b)
	im_b := binary(&l.b, .FDiv, elem,
		binary(&l.b, .FSub, elem, binary(&l.b, .FMul, elem, ai, ratio_b), ar),
		denom_b)

	re = select_value(&l.b, elem, real_dominant, re_a, re_b)
	im = select_value(&l.b, elem, real_dominant, im_a, im_b)
	return
}

// lower_complex_binary computes scalar complex64/128 multiply and divide on
// the f32/f64 components (M8.180):
//   mul: (ar*br - ai*bi, ai*br + ar*bi) - the oracle's lb_emit_arith product
//     order, which is also the direct emitter's after the same fix.
//   div: the oracle's scaled arms (lower_complex_div_scaled).
// Components of a complex64 are packed f32 halves, of a complex128 pair
// words; complex_pack restores the representation.
@(private)
lower_complex_binary :: proc(l: ^Lowerer, op: checked.Binary_Op, operand_type, type_id: types.ID, x, y: Value_ID) -> Value_ID {
	elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, operand_type))
	ar := complex_component(l, x, operand_type, 0)
	ai := complex_component(l, x, operand_type, 1)
	br := complex_component(l, y, operand_type, 0)
	bi := complex_component(l, y, operand_type, 1)
	if l.failed {
		return INVALID_VALUE
	}
	re, im: Value_ID
	if op == .Mul {
		re = binary(&l.b, .FSub, elem,
			binary(&l.b, .FMul, elem, ar, br),
			binary(&l.b, .FMul, elem, ai, bi))
		im = binary(&l.b, .FAdd, elem,
			binary(&l.b, .FMul, elem, ai, br),
			binary(&l.b, .FMul, elem, ar, bi))
	} else {
		re, im = lower_complex_div_scaled(l, elem, ar, ai, br, bi)
	}
	if l.failed {
		return INVALID_VALUE
	}
	return complex_pack(l, type_id, re, im)
}

// lower_complex32_binary computes a complex32 operation on the f16 halves
// (M8.164), following the oracle's per-operation rounding:
//   add/sub: widen to f32 (exact), one f32 op, narrow back - a single
//     operation either way, identical in both compilers.
//   mul:     (ar*br - ai*bi, ai*br + ar*bi) with every product, sum and
//     difference narrowed to f16 (the oracle's scalar f16 ops, in its
//     source order - the sum's first operand is ai*br, which decides the
//     NaN payload when both products are NaN).
//   div:     the scaled quo_complex32 formula (M8.167, see
//     lower_complex_div_scaled) at f32 precision with one final
//     narrowing - the direct emitter's f16 division path runs the same
//     scaled arms.
// The widening/narrowing IR ops select to the direct emitter's own
// f16<->f32 bit helpers, so signed zeros, subnormals, overflow-to-infinity
// and competing-NaN payloads match bit for bit in both backends.
@(private)
lower_complex32_binary :: proc(l: ^Lowerer, op: checked.Binary_Op, operand_type, type_id: types.ID, x_in, y_in: Value_ID) -> Value_ID {
	x := coerce_operand(l, x_in, operand_type)
	y := coerce_operand(l, y_in, operand_type)
	if l.failed {
		return INVALID_VALUE
	}
	elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, operand_type))
	ar16 := complex_component(l, x, operand_type, 0)
	ai16 := complex_component(l, x, operand_type, 1)
	br16 := complex_component(l, y, operand_type, 0)
	bi16 := complex_component(l, y, operand_type, 1)
	if op == .Mul {
		re_t := complex_component_op(l, .FMul, elem, ar16, br16)
		im_t := complex_component_op(l, .FMul, elem, ai16, bi16)
		re := complex_component_op(l, .FSub, elem, re_t, im_t)
		im_t2 := complex_component_op(l, .FMul, elem, ai16, br16)
		re_t2 := complex_component_op(l, .FMul, elem, ar16, bi16)
		// The oracle's source order is z + w with z = ai*br first; the
		// destination operand's NaN payload wins when both are NaN.
		im := complex_component_op(l, .FAdd, elem, im_t2, re_t2)
		return complex_pack(l, type_id, re, im)
	}
	ar := convert(&l.b, .FPExt, types.F32, ar16)
	ai := convert(&l.b, .FPExt, types.F32, ai16)
	br := convert(&l.b, .FPExt, types.F32, br16)
	bi := convert(&l.b, .FPExt, types.F32, bi16)
	re32, im32: Value_ID
	#partial switch op {
	case .Add:
		re32 = binary(&l.b, .FAdd, types.F32, ar, br)
		im32 = binary(&l.b, .FAdd, types.F32, ai, bi)
	case .Sub:
		re32 = binary(&l.b, .FSub, types.F32, ar, br)
		im32 = binary(&l.b, .FSub, types.F32, ai, bi)
	case .Quo:
		re32, im32 = lower_complex_div_scaled(l, types.F32, ar, ai, br, bi)
	case:
		lower_fail(l, "complex32 arithmetic")
		return INVALID_VALUE
	}
	re := convert(&l.b, .FPTrunc, elem, re32)
	im := convert(&l.b, .FPTrunc, elem, im32)
	return complex_pack(l, type_id, re, im)
}

// lower_complex_construct builds `complex(re, im)` (and the component form of
// a complex constant): complex128 is a {real, imag} pair of f64 words,
// complex64 is the two f32 halves packed into one 8-byte word (real low).
@(private)
lower_complex_construct :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base := resolve_distinct_type(l.tt, e.type)
	k := types.kind_of(l.tt, base)
	if k == .Quaternion64 || k == .Quaternion128 || k == .Quaternion256 {
		// Quaternions are stored [i, j, k, real] (the direct emitter's
		// layout): the constructor's first argument is the real part.
		elem := types.elem_of(l.tt, base)
		esize := types.size_of(l.tt, elem)
		buf := alloca(&l.b, e.type)
		mem_zero(&l.b, buf, i64(types.size_of(l.tt, e.type)))
		for i in 0 ..< 4 {
			if i >= len(e.args) || e.args[i] == nil {
				continue
			}
			v := lower_expr(l, e.args[i])
			if l.failed {
				return INVALID_VALUE
			}
			v = convert_component(l, v, e.args[i].type, elem)
			if l.failed {
				return INVALID_VALUE
			}
			slot := i == 0 ? 3 : i - 1
			store(&l.b, field_ptr(&l.b, buf, slot * esize, types.add_pointer(l.tt, elem)), v)
		}
		return buf
	}
	if k != .Complex64 && k != .Complex128 {
		lower_failf(l, "complex construction of unsupported type %s", types.name_of(l.tt, e.type))
		return INVALID_VALUE
	}
	elem := types.elem_of(l.tt, base)
	parts: [2]Value_ID
	for i in 0 ..< 2 {
		if i < len(e.args) && e.args[i] != nil {
			v := lower_expr(l, e.args[i])
			if l.failed {
				return INVALID_VALUE
			}
			parts[i] = convert_value(l, v, e.args[i].type, elem)
		} else {
			parts[i] = const_float(&l.b, elem, 0)
		}
		if l.failed {
			return INVALID_VALUE
		}
	}
	return complex_pack(l, e.type, parts[0], parts[1])
}

// convert_component coerces one complex component between element types.
@(private)
convert_component :: proc(l: ^Lowerer, v: Value_ID, from, to: types.ID) -> Value_ID {
	if from == to {
		return v
	}
	if types.kind_of(l.tt, from) == .F16 || types.kind_of(l.tt, to) == .F16 {
		return lower_f16_conversion(l, from, to, v)
	}
	return convert_value(l, v, from, to)
}

// lower_f16_conversion converts to or from f16. A half is an integer-class
// raw bit pattern in this IR, so every arithmetic conversion goes through f32
// (the selector turns the f16 <-> f32 pair into the direct emitter's own bit
// helpers).
@(private)
lower_f16_conversion :: proc(l: ^Lowerer, src, dst: types.ID, x: Value_ID) -> Value_ID {
	sk := types.kind_of(l.tt, src)
	dk := types.kind_of(l.tt, dst)
	if sk == .F16 && dk == .F16 {
		return convert(&l.b, .Bitcast, dst, x)
	}
	if sk == .F16 {
		x32 := convert(&l.b, .FPExt, types.F32, x)
		if dk == .F32 {
			return x32
		}
		if types.is_float(l.tt, dst) {
			return convert(&l.b, .FPExt, dst, x32)
		}
		if types.is_integer(l.tt, dst) {
			if conv128_is_i128(l, dst) {
				return conv128_from_float(l, x32, types.F32, dst)
			}
			return convert(&l.b, types.is_signed_integer(l.tt, dst) ? .FPToSI : .FPToUI, dst, x32)
		}
		lower_failf(l, "unsupported f16 conversion (%s -> %s)", types.name_of(l.tt, src), types.name_of(l.tt, dst))
		return INVALID_VALUE
	}
	x32 := x
	if sk == .F64 {
		x32 = convert(&l.b, .FPTrunc, types.F32, x)
	} else if conv128_is_i128(l, src) {
		// The direct emitter goes i128 -> f64 -> f32 -> f16 bits.
		x32 = conv128_to_float(l, x, src, types.F32)
	} else if types.is_integer(l.tt, src) {
		x32 = convert(&l.b, types.is_signed_integer(l.tt, src) ? .SIToFP : .UIToFP, types.F32, x)
	}
	if !types.is_float(l.tt, src) && !types.is_integer(l.tt, src) {
		lower_failf(l, "unsupported f16 conversion (%s -> %s)", types.name_of(l.tt, src), types.name_of(l.tt, dst))
		return INVALID_VALUE
	}
	return convert(&l.b, .FPTrunc, dst, x32)
}

@(private)
lower_conversion :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if types.kind_of(l.tt, e.type) == .Union && e.left != nil && e.left.kind == .Nil_Literal &&
	   (e.left.type == types.INVALID || e.left.type == e.type) {
		// nil to union: zeroed union object (nil tag 0).
		base := resolve_distinct_type(l.tt, e.type)
		udata := types.union_data(l.tt, base)
		size := max(udata.size, 1)
		sz := (size + 7) &~ 7
		buf := append_inst(&l.b, Inst{
			kind = .Alloca,
			type = types.add_pointer(l.tt, e.type),
			size = i64(sz),
			align = i64(max(udata.align, 8)),
		})
		mem_zero(&l.b, buf, i64(sz))
		return buf
	}
	x := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	src := e.left.type
	dst := e.type
	if src == dst {
		return x
	}
	if types.kind_of(l.tt, dst) == .Union {
		return lower_union_construct(l, dst, src, x)
	}
	// Array-to-slice conversion (`[]T{a, b}` and `arr[:]` in conversion form):
	// the array's address plus its static length.
	if types.kind_of(l.tt, src) == .Array && types.kind_of(l.tt, dst) == .Slice &&
	   types.elem_of(l.tt, src) == types.elem_of(l.tt, dst) {
		if value_class(l.tt, src) != .Mem {
			lower_fail(l, "array-to-slice conversion from a non-address value")
			return INVALID_VALUE
		}
		n := types.info_of(l.tt, src).array_len
		// A zero-length array literal (`[]T{}`) converts to a nil slice:
		// the reference header has a nil data pointer, not the address of
		// the empty temporary (the direct emitter does the same).
		data_v := x if n > 0 else const_int(&l.b, types.RAWPTR, 0)
		return make_pair(&l.b, dst, data_v, const_int(&l.b, types.INT, u64(n)))
	}
	if types.is_quaternion(l.tt, src) && types.is_quaternion(l.tt, dst) {
		// Quaternions are memory objects stored [i, j, k, real]: convert each
		// storage slot and rebuild the object.
		sbase := resolve_distinct_type(l.tt, src)
		dbase := resolve_distinct_type(l.tt, dst)
		selem := types.elem_of(l.tt, sbase)
		delem := types.elem_of(l.tt, dbase)
		ssize := types.size_of(l.tt, selem)
		dsize := types.size_of(l.tt, delem)
		dsz := types.size_of(l.tt, dbase)
		buf := alloca_raw(&l.b, (dsz + 7) &~ 7, max(types.align_of(l.tt, dbase), 8))
		mem_zero(&l.b, buf, i64((dsz + 7) &~ 7))
		for idx in 0 ..< 4 {
			sv := load(&l.b, field_ptr(&l.b, x, idx * ssize, types.add_pointer(l.tt, selem)), selem)
			dv := convert_component(l, sv, selem, delem)
			store(&l.b, field_ptr(&l.b, buf, idx * dsize, types.add_pointer(l.tt, delem)), dv)
		}
		return as_type(l, buf, types.add_pointer(l.tt, dst))
	}
	if types.is_quaternion(l.tt, dst) && !types.is_quaternion(l.tt, src) && !types.is_complex(l.tt, src) {
		// Scalar -> quaternion (M8.181): the converted source is the real
		// component (stored last), the other three slots zero, as in the
		// direct emitter (lower_2wordconv.odin).
		return conv2w_scalar_to_quaternion(l, x, src, dst)
	}
	if is_complex32_type(l.tt, dst) && !types.is_complex(l.tt, src) {
		// Scalar to complex32 (M8.173): the real part is the ordinary half
		// conversion and the imaginary part is +0. The checker converts
		// matrix scalar operands this way (`M * 2`).
		if types.is_integer(l.tt, src) || types.is_float(l.tt, src) {
			elem := types.elem_of(l.tt, resolve_distinct_type(l.tt, dst))
			re := lower_f16_conversion(l, src, elem, x)
			if l.failed {
				return INVALID_VALUE
			}
			return complex_pack(l, dst, re, zero_value(l, elem))
		}
	}
	if (is_complex32_type(l.tt, src) || is_complex32_type(l.tt, dst)) &&
	   !(types.is_complex(l.tt, src) && types.is_complex(l.tt, dst)) {
		// Scalar <-> complex32 conversions are not modelled (the entry
		// gate declines conversions TO complex32 from a non-complex
		// source; this covers the FROM direction, e.g. through
		// convert_value-shaped paths).
		lower_failf(l, "conversion involving complex32 (%s -> %s)", types.name_of(l.tt, src), types.name_of(l.tt, dst))
		return INVALID_VALUE
	}
	if types.is_quaternion(l.tt, dst) && types.is_complex(l.tt, src) {
		// complex64/128 -> quaternion (complex32 was declined above):
		// [imag, 0, 0, real], the direct emitter's layout
		// (lower_2wordconv.odin).
		return conv2w_complex_to_quaternion(l, x, src, dst)
	}
	if types.is_complex(l.tt, src) && types.is_complex(l.tt, dst) {
		// complex32/64/128 differ only in their component types (f16, f32, f64)
		// and packing: convert component-wise and repack.
		selem := types.elem_of(l.tt, resolve_distinct_type(l.tt, src))
		delem := types.elem_of(l.tt, resolve_distinct_type(l.tt, dst))
		re := convert_component(l, complex_component(l, x, src, 0), selem, delem)
		im := convert_component(l, complex_component(l, x, src, 1), selem, delem)
		return complex_pack(l, dst, re, im)
	}
	if types.is_complex(l.tt, dst) {
		// Numeric -> complex (complex32 is declined by the gate above): the
		// real component is the converted source and the imaginary one +0.
		// An f16 source widens through f32 first (lower_2wordconv.odin).
		// 2-word integer sources are unreachable (the checker rejects
		// i128/u128 -> complex in every form), so they keep their guard.
		sk_c := types.kind_of(l.tt, src)
		if sk_c == .F16 {
			return conv2w_f16_to_complex(l, x, dst)
		}
		if !conv128_is_i128(l, src) {
			delem := types.elem_of(l.tt, resolve_distinct_type(l.tt, dst))
			re: Value_ID = INVALID_VALUE
			if is_float_scalar(sk_c) {
				re = convert_value(l, x, src, delem)
			} else if types.is_integer(l.tt, src) {
				re = convert(&l.b, types.is_signed_integer(l.tt, src) ? .SIToFP : .UIToFP, delem, x)
			}
			if l.failed {
				return INVALID_VALUE
			}
			if re != INVALID_VALUE {
				return complex_pack(l, dst, re, const_float(&l.b, delem, 0))
			}
		}
	}
	if types.kind_of(l.tt, src) == .F16 || types.kind_of(l.tt, dst) == .F16 {
		return lower_f16_conversion(l, src, dst, x)
	}
	sc := value_class(l.tt, src)
	dc := value_class(l.tt, dst)
	if types.kind_of(l.tt, resolve_distinct_type(l.tt, src)) == .Simd &&
	   types.kind_of(l.tt, resolve_distinct_type(l.tt, dst)) == .Simd {
		// A vector-to-vector conversion changes the lane type, which a
		// same-size reinterpret would silently get wrong: convert lane by
		// lane when the lane counts line up, and refuse otherwise. The
		// source and target may sit in different value classes (a 16-byte
		// Vec128 against a wide memory vector, as in core:hash adler32's
		// #simd[16]u8 -> #simd[16]u32 cast): a Vec128 source is staged into
		// a memory temp for the lane loads, and a Vec128 target is reloaded
		// from its temp (M8.156).
		selem, slanes := simd_elem(l, src)
		delem, dlanes := simd_elem(l, dst)
		if slanes == dlanes && slanes > 0 {
			if selem == delem {
				if sc == .Mem {
					if dc == .Mem {
						return x
					}
					return load(&l.b, x, dst)
				}
				if dc == .Mem {
					buf := alloca(&l.b, dst)
					store(&l.b, buf, x)
					return buf
				}
				return as_type(l, x, dst)
			}
			src_addr := x
			if sc != .Mem {
				src_addr = alloca(&l.b, src)
				store(&l.b, src_addr, x)
			}
			buf := alloca(&l.b, dst)
			sptr := types.add_pointer(l.tt, selem)
			dptr := types.add_pointer(l.tt, delem)
			ssz := types.size_of(l.tt, selem)
			dsz := types.size_of(l.tt, delem)
			for i in 0 ..< slanes {
				sv := load(&l.b, field_ptr(&l.b, src_addr, i * ssz, sptr), selem)
				dv := convert_component(l, sv, selem, delem)
				if l.failed {
					return INVALID_VALUE
				}
				store(&l.b, field_ptr(&l.b, buf, i * dsz, dptr), dv)
			}
			if dc == .Mem {
				return buf
			}
			return load(&l.b, buf, dst)
		}
		lower_failf(l, "SIMD conversion of unsupported shapes (%s -> %s)", types.name_of(l.tt, src), types.name_of(l.tt, dst))
		return INVALID_VALUE
	}
	if sc == .Mem && dc == .Mem {
		// Matrix layout conversion (#row_major <-> column major): the storage
		// order changes even though the size does not, so every element moves
		// to its logical position in the destination layout (the direct
		// emitter's layout-changing arm).
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, src)) == .Matrix &&
		   types.kind_of(l.tt, resolve_distinct_type(l.tt, dst)) == .Matrix {
			sinfo := types.info_of(l.tt, resolve_distinct_type(l.tt, src))
			dinfo := types.info_of(l.tt, resolve_distinct_type(l.tt, dst))
			if sinfo.mat_rows == dinfo.mat_rows && sinfo.mat_cols == dinfo.mat_cols {
				if sinfo.elem == dinfo.elem {
					if sinfo.mat_row_major == dinfo.mat_row_major {
						return x
					}
					esize := types.size_of(l.tt, sinfo.elem)
					ptr_elem := types.add_pointer(l.tt, sinfo.elem)
					buf := alloca_object(l, dst)
					for r in 0 ..< sinfo.mat_rows {
						for c in 0 ..< sinfo.mat_cols {
							soff := matrix_storage_index(sinfo, r, c) * esize
							doff := matrix_storage_index(dinfo, r, c) * esize
							v := load(&l.b, field_ptr(&l.b, x, soff, ptr_elem), sinfo.elem)
							store(&l.b, field_ptr(&l.b, buf, doff, ptr_elem), v)
						}
					}
					return buf
				}
				// Element-type conversion of a same-shape matrix: convert
				// every logical element into its destination slot.
				sesize := types.size_of(l.tt, sinfo.elem)
				desize := types.size_of(l.tt, dinfo.elem)
				sptr := types.add_pointer(l.tt, sinfo.elem)
				dptr := types.add_pointer(l.tt, dinfo.elem)
				buf := alloca_object(l, dst)
				for r in 0 ..< sinfo.mat_rows {
					for c in 0 ..< sinfo.mat_cols {
						soff := matrix_storage_index(sinfo, r, c) * sesize
						doff := matrix_storage_index(dinfo, r, c) * desize
						v := load(&l.b, field_ptr(&l.b, x, soff, sptr), sinfo.elem)
						dv := convert_component(l, v, sinfo.elem, dinfo.elem)
						if l.failed {
							return INVALID_VALUE
						}
						store(&l.b, field_ptr(&l.b, buf, doff, dptr), dv)
					}
				}
				return buf
			}
		}
		// Aggregate-to-aggregate conversion: the value is an address and the
		// storage is the same size, so it stands for the target type as is
		// (a distinct retag or a same-size reinterpret; consumers match
		// memory values structurally).
		if types.size_of(l.tt, src) == types.size_of(l.tt, dst) {
			return x
		}
		lower_failf(l, "aggregate conversion of different sizes (%s -> %s)", types.name_of(l.tt, src), types.name_of(l.tt, dst))
		return INVALID_VALUE
	}
	if types.kind_of(l.tt, src) == .CString && types.kind_of(l.tt, dst) == .String {
		return lower_cstring_to_string(l, e, x)
	}
	if sc == .Pair_Int && dc == .Int {
		// 128 -> 64 bits: the low word.
		return pair_lo(&l.b, dst, x)
	}
	if sc == .Int && dc == .Pair_Int {
		// 64 -> 128 bits: sign- or zero-extend the high word (the low word is
		// the value itself widened to 64 bits first).
		return extend_scalar_to_pair(l, x, src, dst)
	}
	if sc == .Pair_Int && dc == .Pair_Int {
		// Same machine representation ({data, len}): retype the words so the
		// IR value carries the target type (returns check it). A string
		// encoding change (string <-> string16) is a transcode, not a
		// reinterpret: the bits must not be passed through.
		if types.kind_of(l.tt, src) == .String && types.kind_of(l.tt, dst) == .String &&
		   types.info_of(l.tt, src).string_encoding != types.info_of(l.tt, dst).string_encoding {
			lower_fail(l, "string encoding conversion")
			return INVALID_VALUE
		}
		return convert(&l.b, .Bitcast, dst, x)
	}
	sk := types.kind_of(l.tt, src)
	dk := types.kind_of(l.tt, dst)
	ssz := types.size_of(l.tt, src)
	dsz := types.size_of(l.tt, dst)
	if sk == .Bool || dk == .Bool {
		return lower_bool_conversion(l, src, dst, x)
	}
	if is_float_scalar(sk) {
		if is_float_scalar(dk) {
			if dsz > ssz {
				return convert(&l.b, .FPExt, dst, x)
			} else if dsz < ssz {
				return convert(&l.b, .FPTrunc, dst, x)
			}
			return convert(&l.b, .Bitcast, dst, x)
		}
		if is_int_rep(l.tt, dst) {
			if conv128_is_i128(l, dst) {
				return conv128_from_float(l, x, src, dst)
			}
			if types.is_signed_integer(l.tt, dst) {
				return convert(&l.b, .FPToSI, dst, x)
			}
			return convert(&l.b, .FPToUI, dst, x)
		}
		lower_fail(l, "unsupported float conversion")
		return INVALID_VALUE
	}
	if is_float_scalar(dk) {
		if conv128_is_i128(l, src) {
			return conv128_to_float(l, x, src, dst)
		}
		if types.is_signed_integer(l.tt, src) {
			return convert(&l.b, .SIToFP, dst, x)
		}
		return convert(&l.b, .UIToFP, dst, x)
	}
	if is_int_rep(l.tt, src) && is_int_rep(l.tt, dst) {
		if types.is_integer(l.tt, src) && types.is_integer(l.tt, dst) {
			if dsz < ssz {
				return convert(&l.b, .Trunc, dst, x)
			}
			op: u8 = types.is_signed_integer(l.tt, src) ? 1 : 0
			return convert(&l.b, .Ext, dst, x, op)
		}
		if dsz == ssz {
			// Pointer/enum/typeid reinterprets are plain word moves.
			return convert(&l.b, .Bitcast, dst, x)
		}
	}
	lower_failf(l, "unsupported conversion (%s -> %s)", types.name_of(l.tt, src), types.name_of(l.tt, dst))
	return INVALID_VALUE
}
