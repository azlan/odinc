// Content hash of one checked procedure.
//
// The persistent emission replay (src/driver/emit_persist.odin) reuses a
// previously emitted procedure only when its checked content is identical:
// this hash is the per-procedure identity it compares. It covers every field
// of the checked tree that emission can read, so a change anywhere - an
// expression, a local, an asm register map, an inlined callee body - changes
// the hash.
//
// It is deliberately conservative: raw type IDs, procedure indices and local
// indices are hashed as they are. The caller only consults the replay cache
// when the program-wide shape guards hold (same type table fingerprint and
// counts, same procedure names per index, same reachability), under which
// those indices are stable.
//
// AST-backed fields that emission never reads (default parameter
// expressions, named-result default expressions) are not hashed.

package x64

import checked "../../checked"

Proc_Hash :: struct {
	a: u64,
	b: u64,
}

@(private)
Hasher :: struct {
	a: u64,
	b: u64,
}

@(private)
hs_init :: proc() -> Hasher {
	return Hasher{a = 0xcbf29ce484222325, b = 0x9e3779b97f4a7c15}
}

@(private)
hs_u64 :: proc(h: ^Hasher, v: u64) {
	h.a = (h.a ~ v) * 0x100000001b3
	x := (h.b + v + 0x9e3779b97f4a7c15)
	x = x ~ (x >> 30)
	x = x * 0xbf58476d1ce4e5b9
	x = x ~ (x >> 27)
	h.b = x * 0x94d049bb133111eb
}

@(private)
hs_int :: proc(h: ^Hasher, v: int) {
	hs_u64(h, u64(v))
}

@(private)
hs_bool :: proc(h: ^Hasher, v: bool) {
	hs_u64(h, 1 if v else 0)
}

@(private)
hs_str :: proc(h: ^Hasher, s: string) {
	hs_u64(h, u64(len(s)))
	for i in 0 ..< len(s) {
		hs_u64(h, u64(s[i]))
	}
}

@(private)
hs_bytes :: proc(h: ^Hasher, s: []u8) {
	hs_u64(h, u64(len(s)))
	for i in 0 ..< len(s) {
		hs_u64(h, u64(s[i]))
	}
}

@(private)
hs_expr :: proc(h: ^Hasher, e: ^checked.Expr) {
	if e == nil {
		hs_u64(h, 0xffffffffffffffff)
		return
	}
	hs_u64(h, 1)
	hs_u64(h, u64(e.kind))
	hs_u64(h, u64(e.type))
	hs_int(h, e.pos)
	hs_int(h, e.callee)
	hs_u64(h, e.int_value)
	hs_u64(h, e.int_hi)
	hs_bool(h, e.int_wide)
	hs_u64(h, transmute(u64)e.float_value)
	hs_u64(h, e.float_bits)
	hs_u64(h, u64(e.float_ndigits))
	hs_bool(h, e.bool_value)
	hs_bytes(h, e.string_bytes)
	hs_str(h, e.loc_proc)
	hs_str(h, e.label)
	hs_int(h, e.local)
	hs_int(h, e.global)
	hs_int(h, e.field_offset)
	hs_int(h, e.or_index)
	hs_bool(h, e.is_soa_column)
	hs_bool(h, e.single_optional)
	hs_bool(h, e.dyn_ti)
	hs_u64(h, u64(e.unary_op))
	hs_u64(h, u64(e.binary_op))
	hs_expr(h, e.left)
	hs_expr(h, e.right)
	hs_expr(h, e.low)
	hs_expr(h, e.high)
	hs_u64(h, u64(len(e.args)))
	for a in e.args {
		hs_expr(h, a)
	}
	hs_u64(h, u64(len(e.indices)))
	for v in e.indices {
		hs_int(h, v)
	}
}

@(private)
hs_stmt :: proc(h: ^Hasher, s: ^checked.Stmt) {
	if s == nil {
		hs_u64(h, 0xffffffffffffffff)
		return
	}
	hs_u64(h, 1)
	hs_u64(h, u64(s.kind))
	hs_int(h, s.pos)
	hs_bool(h, s.no_bounds_check)
	hs_bool(h, s.no_defer_scope)
	hs_int(h, s.local)
	hs_u64(h, u64(len(s.locals)))
	for v in s.locals {
		hs_int(h, v)
	}
	hs_expr(h, s.lhs)
	hs_u64(h, u64(len(s.lhs_list)))
	for e in s.lhs_list {
		hs_expr(h, e)
	}
	hs_u64(h, u64(s.assign_op))
	hs_expr(h, s.expr)
	hs_u64(h, u64(len(s.exprs)))
	for e in s.exprs {
		hs_expr(h, e)
	}
	hs_expr(h, s.cond)
	hs_u64(h, u64(len(s.body)))
	for b in s.body {
		hs_stmt(h, b)
	}
	hs_u64(h, u64(len(s.else_body)))
	for b in s.else_body {
		hs_stmt(h, b)
	}
	hs_stmt(h, s.init)
	hs_stmt(h, s.post)
	hs_expr(h, s.switch_base)
	hs_str(h, s.label)
	hs_bool(h, s.iter_ref)
	hs_bool(h, s.key_ref)
	hs_bool(h, s.reverse)
	hs_int(h, s.key_local)
	hs_int(h, s.value_local)
	hs_bool(h, s.is_type_switch)
	hs_int(h, s.or_err_index)
	hs_u64(h, u64(s.or_action))
	hs_str(h, s.or_label)
	hs_u64(h, u64(len(s.cases)))
	for c in s.cases {
		hs_u64(h, u64(len(c.values)))
		for v in c.values {
			hs_expr(h, v)
		}
		hs_u64(h, u64(len(c.body)))
		for b in c.body {
			hs_stmt(h, b)
		}
		hs_int(h, c.pos)
		hs_bool(h, c.is_default)
		hs_int(h, c.bound_local)
		hs_u64(h, u64(c.bound_type))
		hs_bool(h, c.bound_ref)
		hs_bool(h, c.has_fallthrough)
	}
}

@(private)
hs_asm_maps :: proc(h: ^Hasher, maps: []checked.Asm_Map) {
	hs_u64(h, u64(len(maps)))
	for m in maps {
		hs_str(h, m.name)
		hs_str(h, m.reg)
		hs_str(h, m.pair)
		hs_bool(h, m.is_scratch)
		hs_u64(h, u64(m.view_type))
	}
}

// proc_content_hash returns the identity of one checked procedure's content.
// include_name=false omits the procedure's own name, so two procedures that
// would emit the same code (the identical-code fold criterion) hash equally.
proc_content_hash :: proc(p: ^checked.Procedure, include_name := true) -> Proc_Hash {
	h := hs_init()
	if include_name {
		hs_str(&h, p.name)
	}
	hs_u64(&h, u64(p.deferred_kind))
	hs_str(&h, p.deferred_name)
	hs_int(&h, p.deferred_proc)
	hs_u64(&h, u64(p.return_type))
	hs_u64(&h, u64(len(p.returns)))
	for r in p.returns {
		hs_u64(&h, u64(r.type))
		hs_str(&h, r.name)
		hs_int(&h, r.local)
	}
	hs_int(&h, p.param_count)
	hs_bool(&h, p.is_foreign)
	hs_bool(&h, p.is_variadic)
	hs_bool(&h, p.is_never)
	hs_bool(&h, p.optional_ok)
	hs_bool(&h, p.is_stub)
	hs_bool(&h, p.is_builtin_wrapper)
	hs_bool(&h, p.is_init)
	hs_bool(&h, p.is_fini)
	hs_bool(&h, p.is_export)
	hs_str(&h, p.export_name)
	hs_bool(&h, p.has_context)
	hs_int(&h, p.variadic_index)
	hs_u64(&h, u64(p.variadic_elem))
	hs_int(&h, p.context_local)
	hs_str(&h, p.foreign_link_name)
	hs_bool(&h, p.is_asm)
	hs_bool(&h, p.no_bounds_check)
	hs_bool(&h, p.force_inline)
	hs_bool(&h, p.force_no_inline)
	hs_str(&h, p.asm_body)
	hs_asm_maps(&h, p.asm_ins[:])
	hs_asm_maps(&h, p.asm_outs[:])
	hs_u64(&h, u64(len(p.asm_clobbers)))
	for c in p.asm_clobbers {
		hs_str(&h, c)
	}
	hs_bool(&h, p.asm_align_stack)
	hs_u64(&h, u64(len(p.target_features)))
	for tf in p.target_features {
		hs_str(&h, tf)
	}
	hs_u64(&h, u64(len(p.branch_line_starts)))
	for s in p.branch_line_starts {
		hs_int(&h, s)
	}
	hs_bytes(&h, p.branch_file)
	hs_u64(&h, u64(len(p.asm_consts)))
	for ac in p.asm_consts {
		hs_str(&h, ac.name)
		hs_u64(&h, u64(ac.value))
	}
	hs_u64(&h, u64(len(p.asm_call_targets)))
	for at in p.asm_call_targets {
		hs_str(&h, at.name)
		hs_int(&h, at.proc_index)
	}
	hs_u64(&h, u64(len(p.locals)))
	for l in p.locals {
		hs_bool(&h, l.is_ref)
		hs_bool(&h, l.by_ptr)
		hs_bool(&h, l.is_static)
		hs_bool(&h, l.is_soa_for_ref)
		hs_int(&h, l.soa_for_base)
		hs_int(&h, l.soa_for_idx)
		hs_u64(&h, u64(l.soa_for_type))
		hs_bool(&h, l.any_int)
		hs_bool(&h, l.has_const_int)
		hs_u64(&h, u64(l.const_int_value))
		hs_int(&h, l.align)
		hs_str(&h, l.name)
		hs_u64(&h, u64(l.type))
		hs_int(&h, l.pos)
	}
	// static_globals is a map: hash it in key order so iteration order cannot
	// leak into the hash.
	hs_u64(&h, u64(len(p.static_globals)))
	for k in 0 ..< len(p.locals) {
		if v, ok := p.static_globals[k]; ok {
			hs_int(&h, k)
			hs_int(&h, v)
		}
	}
	hs_int(&h, p.body_local_base)
	hs_u64(&h, u64(len(p.stmts)))
	for s in p.stmts {
		hs_stmt(&h, s)
	}
	return Proc_Hash{a = h.a, b = h.b}
}
