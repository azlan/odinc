// Declaration payload of the package interface (docs/export_data_design.md,
// S5).
//
// The type payload makes a cached package's types exist. This file captures
// and applies the rest of its checked surface - procedure signatures, globals
// and resolved value constants - so the signature, const and global passes can
// skip that package's declarations instead of redoing the work.
//
// Everything here is a cache: a declaration without a record, a record that
// does not match the AST, or a failed section import simply leaves the normal
// check path in charge for that declaration.

package sema

import "core:slice"
import "core:strings"
import "../ast"
import "../checked"
import "../types"

// ---------------------------------------------------------------------------
// Capture
// ---------------------------------------------------------------------------

@(private)
const_value_to_interface :: proc(v: Const_Value) -> types.Interface_Const_Value {	return types.Interface_Const_Value{
		type = v.type,
		int_value = v.int_value,
		int_hi = v.int_hi,
		int_wide = v.int_wide,
		bool_value = v.bool_value,
		float_value = v.float_value,
		imag_value = v.imag_value,
		j_value = v.j_value,
		k_value = v.k_value,
		string_bytes = v.string_bytes,
		bytes = v.bytes,
	}
}

// decl_name_in_pkg is the filtering rule shared with the type payload: names
// that clearly belong to another flattened package are left out; names with no
// package prefix (bare suffixes, builtin names) are kept.
@(private)
decl_name_in_pkg :: proc(name: string, pkg: int) -> bool {
	origin := types.package_index_of_name(name)
	return origin < 0 || origin == pkg
}

// interface_decls_capture builds one package's declaration payload from a
// checked program. keep is the type selection of the same interface, used to
// decide which anon-struct shapes are worth carrying.
interface_decls_capture :: proc(program: ^checked.Program, pkg: int, keep: []bool) -> types.Interface_Decls {
	d: types.Interface_Decls
	for &cp in program.procs {
		if types.package_index_of_name(cp.name) != pkg {
			continue
		}
		if cp.is_asm && (len(cp.asm_ins) > 0 || len(cp.asm_outs) > 0) {
			// Register maps are body state; leave asm procs to the AST path.
			continue
		}
		p: types.Interface_Proc
		p.name = cp.name
		p.is_variadic = cp.is_variadic
		p.is_foreign = cp.is_foreign
		p.is_never = cp.is_never
		p.optional_ok = cp.optional_ok
		p.is_stub = cp.is_stub
		p.is_builtin_wrapper = cp.is_builtin_wrapper
		p.is_init = cp.is_init
		p.is_fini = cp.is_fini
		p.is_asm = cp.is_asm
		p.no_bounds_check = cp.no_bounds_check
		p.has_context = cp.has_context
		p.context_local = cp.context_local
		p.variadic_index = cp.variadic_index
		p.variadic_elem = cp.variadic_elem
		p.return_type = cp.return_type
		p.param_count = cp.param_count
		p.body_local_base = cp.body_local_base
		p.deferred_kind = u8(cp.deferred_kind)
		p.deferred_name = cp.deferred_name
		p.foreign_link_name = cp.foreign_link_name
		locals := make([]types.Interface_Local, len(cp.locals))
		for l, i in cp.locals {
			locals[i] = types.Interface_Local{name = l.name, type = l.type, any_int = l.any_int, is_ref = l.is_ref}
		}
		p.locals = locals
		returns := make([]types.Interface_Return, len(cp.returns))
		for r, i in cp.returns {
			returns[i] = types.Interface_Return{type = r.type, name = r.name, local = r.local}
		}
		p.returns = returns
		append(&d.procs, p)
	}

	for &g in program.globals {
		if types.package_index_of_name(g.name) != pkg {
			continue
		}
		if len(g.inits) > 0 {
			// Runtime init descriptors reference other globals by index and
			// sometimes create backing globals; re-check those.
			continue
		}
		gi: types.Interface_Global
		gi.name = g.name
		gi.type = g.type
		gi.int_value = g.int_value
		gi.float_value = g.float_value
		gi.imag_value = g.imag_value
		gi.bool_value = g.bool_value
		gi.string_bytes = g.string_bytes
		gi.aggregate_bytes = g.aggregate_bytes
		gi.zero_initialized = g.zero_initialized
		gi.is_const = g.is_const
		gi.is_thread_local = g.is_thread_local
		gi.is_foreign = g.is_foreign
		gi.foreign_link_name = g.foreign_link_name
		if v, ok := program.const_values[g.name]; ok {
			gi.has_const_value = true
			gi.const_value = v
		}
		append(&d.globals, gi)
	}

	const_names := make([dynamic]string, 0, len(program.const_values))
	defer delete(const_names)
	for name in program.const_values {
		if decl_name_in_pkg(name, pkg) {
			append(&const_names, name)
		}
	}
	slice.sort(const_names[:])
	for name in const_names {
		append(&d.consts, types.Interface_Const{name = name, value = program.const_values[name]})
	}

	shape_keys := make([dynamic]string, 0, len(program.types.anon_struct_shapes))
	defer delete(shape_keys)
	for key, id in program.types.anon_struct_shapes {
		if int(id) < len(keep) && keep[id] {
			append(&shape_keys, key)
		}
	}
	slice.sort(shape_keys[:])
	for key in shape_keys {
		append(&d.shapes, types.Interface_Shape{key = key, id = program.types.anon_struct_shapes[key]})
	}

	for name, v in program.types.const_array_lens {
		if decl_name_in_pkg(name, pkg) {
			append(&d.const_array_lens, types.Interface_Int_Entry{name = name, value = v})
		}
	}
	for name, v in program.types.global_array_lens {
		if decl_name_in_pkg(name, pkg) {
			append(&d.global_array_lens, types.Interface_Int_Entry{name = name, value = v})
		}
	}
	return d
}

// interface_decls_type_roots lists every type the declaration payload
// references, so the type selection of the same interface can be closed over
// them (a proc parameter type may not be reachable from any kept named type).
// The caller owns the returned list.
interface_decls_type_roots :: proc(d: ^types.Interface_Decls) -> [dynamic]types.ID {
	roots: [dynamic]types.ID
	append_root :: proc(roots: ^[dynamic]types.ID, id: types.ID) {
		if id == types.INVALID {
			return
		}
		append(roots, id)
	}
	for &p in d.procs {
		for l in p.locals {
			append_root(&roots, l.type)
		}
		for r in p.returns {
			append_root(&roots, r.type)
		}
		append_root(&roots, p.variadic_elem)
		append_root(&roots, p.return_type)
	}
	for &g in d.globals {
		append_root(&roots, g.type)
		if g.has_const_value {
			append_root(&roots, g.const_value.type)
		}
	}
	for &cd in d.consts {
		append_root(&roots, cd.value.type)
	}
	for s in d.shapes {
		append_root(&roots, s.id)
	}
	return roots
}

// ---------------------------------------------------------------------------
// Import
// ---------------------------------------------------------------------------

@(private)
const_value_from_interface :: proc(env: ^Const_Env, v: types.Interface_Const_Value) -> Const_Value {	out := Const_Value{
		type = v.type,
		int_value = v.int_value,
		int_hi = v.int_hi,
		int_wide = v.int_wide,
		bool_value = v.bool_value,
		float_value = v.float_value,
		imag_value = v.imag_value,
		j_value = v.j_value,
		k_value = v.k_value,
	}
	if v.string_bytes != nil {
		b := make([]u8, len(v.string_bytes))
		copy(b, v.string_bytes)
		append(&env.owned_strings, b)
		out.string_bytes = b
	}
	if v.bytes != nil {
		b := make([]u8, len(v.bytes))
		copy(b, v.bytes)
		append(&env.owned_strings, b)
		out.bytes = b
	}
	return out
}

// proc_from_interface rebuilds a checked procedure signature. Names are cloned
// because the interface buffer's lifetime is the caller's; default parameter
// expressions are re-linked from the retained AST by position.
@(private)
proc_from_interface :: proc(rec: types.Interface_Proc, apd: ^ast.Proc) -> checked.Procedure {
	cp: checked.Procedure
	cp.name = apd.name
	cp.is_variadic = rec.is_variadic
	cp.is_foreign = rec.is_foreign
	cp.is_never = rec.is_never
	cp.optional_ok = rec.optional_ok
	cp.is_stub = rec.is_stub
	cp.is_builtin_wrapper = rec.is_builtin_wrapper
	cp.is_init = rec.is_init
	cp.is_fini = rec.is_fini
	cp.is_asm = rec.is_asm
	cp.no_bounds_check = rec.no_bounds_check
	cp.has_context = rec.has_context
	cp.context_local = rec.context_local
	cp.variadic_index = rec.variadic_index
	cp.variadic_elem = rec.variadic_elem
	cp.return_type = rec.return_type
	cp.param_count = rec.param_count
	cp.body_local_base = rec.body_local_base
	cp.deferred_kind = checked.Deferred_Proc_Kind(rec.deferred_kind)
	cp.deferred_name = strings.clone(rec.deferred_name)
	cp.foreign_link_name = strings.clone(rec.foreign_link_name)
	for l in rec.locals {
		append(&cp.locals, checked.Local{name = strings.clone(l.name), type = l.type, any_int = l.any_int, is_ref = l.is_ref})
	}
	for r in rec.returns {
		append(&cp.returns, checked.Return_Info{type = r.type, name = strings.clone(r.name), local = r.local})
	}
	for &param in apd.params {
		append(&cp.defaults, param.default_expr)
	}
	return cp
}

// apply_interface_decls merges one package's declaration payload into the
// check state. It validates every table map first so an inconsistent payload
// is rejected as a whole instead of half-applied.
@(private)
apply_interface_decls :: proc(
	t: ^types.Table,
	d: ^types.Interface_Decls,
	procs: ^map[string]types.Interface_Proc,
	globals: ^map[string]types.Interface_Global,
	consts: ^map[string]types.Interface_Const_Value,
) -> bool {
	for e in d.const_array_lens {
		if existing, ok := t.const_array_lens[e.name]; ok && existing != e.value {
			return false
		}
	}
	for e in d.global_array_lens {
		if existing, ok := t.global_array_lens[e.name]; ok && existing != e.value {
			return false
		}
	}
	if t.const_array_lens == nil {
		t.const_array_lens = make(map[string]int)
	}
	if t.global_array_lens == nil {
		t.global_array_lens = make(map[string]int)
	}
	if t.anon_struct_shapes == nil {
		t.anon_struct_shapes = make(map[string]types.ID)
	}
	for s in d.shapes {
		if _, exists := t.anon_struct_shapes[s.key]; !exists {
			t.anon_struct_shapes[strings.clone(s.key)] = s.id
		}
	}
	for e in d.const_array_lens {
		if _, exists := t.const_array_lens[e.name]; !exists {
			t.const_array_lens[strings.clone(e.name)] = e.value
		}
	}
	for e in d.global_array_lens {
		if _, exists := t.global_array_lens[e.name]; !exists {
			t.global_array_lens[strings.clone(e.name)] = e.value
		}
	}
	if procs^ == nil {
		procs^ = make(map[string]types.Interface_Proc, len(d.procs))
	}
	for p in d.procs {
		procs^[p.name] = p
	}
	if globals^ == nil {
		globals^ = make(map[string]types.Interface_Global, len(d.globals))
	}
	for g in d.globals {
		globals^[g.name] = g
	}
	if consts^ == nil {
		consts^ = make(map[string]types.Interface_Const_Value, len(d.consts))
	}
	for cd in d.consts {
		consts^[cd.name] = cd.value
	}
	return true
}

// own_const_value copies a captured constant value's byte payloads into the
// checked program, because the const environment that produced them is freed
// when check_impl returns.
@(private)
own_const_value :: proc(program: ^checked.Program, v: Const_Value) -> types.Interface_Const_Value {
	out := const_value_to_interface(v)
	if out.string_bytes != nil {
		b := make([]u8, len(out.string_bytes))
		copy(b, out.string_bytes)
		append(&program.const_value_bytes, b)
		out.string_bytes = b
	}
	if out.bytes != nil {
		b := make([]u8, len(out.bytes))
		copy(b, out.bytes)
		append(&program.const_value_bytes, b)
		out.bytes = b
	}
	return out
}

// interface_capture_const_values records the resolved constant values of a
// finished check on the program, so the driver can build package interfaces
// after sema returns. Called only when the interface cache is enabled.
interface_capture_const_values :: proc(program: ^checked.Program, env: ^Const_Env) {
	program.const_values = make(map[string]types.Interface_Const_Value)
	for &e in env.entries {
		if e.state != .Resolved || e.decl == nil || e.decl.when_cond != nil || e.decl.is_poly_nested {
			continue
		}
		if e.value.type == types.TYPEID {
			// Type aliases travel in the alias map, and the payload value is a
			// raw type ID that would need relocation.
			continue
		}
		program.const_values[e.decl.name] = own_const_value(program, e.value)
	}
	for name, v in env.global_consts {
		program.const_values[name] = own_const_value(program, v)
	}
}
