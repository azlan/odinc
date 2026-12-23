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

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "../ast"
import "../checked"
import "../diag"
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

// interface_proc_from_checked converts one checked procedure signature to
// its interface record. The name and local names are borrowed from the checked
// program; the caller owns the local/return slices.
interface_proc_from_checked :: proc(cp: ^checked.Procedure) -> types.Interface_Proc {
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
	p.is_export = cp.is_export
	p.export_name = cp.export_name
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
	p.asm_body = cp.asm_body
	if len(cp.asm_ins) > 0 {
		ins := make([]types.Interface_Asm_Map, len(cp.asm_ins))
		for m, i in cp.asm_ins {
			ins[i] = types.Interface_Asm_Map{name = m.name, reg = m.reg, pair = m.pair, is_scratch = m.is_scratch}
		}
		p.asm_ins = ins
	}
	if len(cp.asm_outs) > 0 {
		outs := make([]types.Interface_Asm_Map, len(cp.asm_outs))
		for m, i in cp.asm_outs {
			outs[i] = types.Interface_Asm_Map{name = m.name, reg = m.reg, pair = m.pair, is_scratch = m.is_scratch}
		}
		p.asm_outs = outs
	}
	if len(cp.asm_clobbers) > 0 {
		clobbers := make([]string, len(cp.asm_clobbers))
		copy(clobbers, cp.asm_clobbers[:])
		p.asm_clobbers = clobbers
	}
	// Only the signature locals belong in the interface: body locals are
	// per-check state that a later process recreates if it ever checks this
	// procedure's body (body_local_base is where they start). body_local_base
	// is 0 for a procedure whose body was never checked, so keep everything
	// then.
	local_count := len(cp.locals)
	if cp.body_local_base > 0 && cp.body_local_base < local_count {
		local_count = cp.body_local_base
	}
	locals := make([]types.Interface_Local, local_count)
	for l, i in cp.locals[:local_count] {
		locals[i] = types.Interface_Local{name = l.name, type = l.type, any_int = l.any_int, is_ref = l.is_ref}
	}
	p.locals = locals
	returns := make([]types.Interface_Return, len(cp.returns))
	for r, i in cp.returns {
		returns[i] = types.Interface_Return{type = r.type, name = r.name, local = r.local}
	}
	p.returns = returns
	return p
}

@(private)
Keyed_Proc :: struct {
	key:   string,
	index: int,
}

// interface_proc_record converts one checked procedure to its interface
// record, including the evaluated defaults this run captured for it.
@(private)
interface_proc_record :: proc(program: ^checked.Program, proc_index: int) -> types.Interface_Proc {
	p := interface_proc_from_checked(&program.procs[proc_index])
	if dv, has := program.default_values[proc_index]; has {
		defs := make([]types.Interface_Default, len(dv))
		for d, i in dv {
			defs[i] = types.Interface_Default{
				has           = d.has,
				is_nil        = d.is_nil,
				is_caller_loc = d.is_caller_loc,
				is_context    = d.is_context,
				context_path  = d.context_path,
				is_zero       = d.is_zero,
				value         = d.value,
			}
		}
		p.defaults = defs
	}
	return p
}

// interface_decls_capture builds one package's declaration payload from a
// checked program. keep is the type selection of the same interface, used to
// decide which anon-struct shapes are worth carrying.
interface_decls_capture :: proc(program: ^checked.Program, pkg: int, keep: []bool) -> types.Interface_Decls {
	d: types.Interface_Decls
	// Extra type roots referenced only by name-keyed payload fields (see
	// global_init_to_interface).
	d_roots: [dynamic]types.ID
	defer delete(d_roots)
	for &cp, pi in program.procs {
		if types.package_index_of_name(cp.name) != pkg {
			continue
		}
		append(&d.procs, interface_proc_record(program, pi))
	}

	// Generic specializations: the interface carries the checked signature of
	// every instantiation whose template belongs to this package, keyed by the
	// portable instantiation key. The template AST itself is not carried.
	keyed := make([dynamic]Keyed_Proc, 0, len(program.inst_keys))
	defer delete(keyed)
	for proc_index, key in program.inst_keys {
		if proc_index < 0 || proc_index >= len(program.procs) {
			continue
		}
		if types.package_index_of_name(program.procs[proc_index].name) != pkg {
			continue
		}
		append(&keyed, Keyed_Proc{key = key, index = proc_index})
	}
	slice.sort_by(keyed[:], proc(a, b: Keyed_Proc) -> bool {
		if a.key != b.key {
			return a.key < b.key
		}
		return a.index < b.index
	})
	for kp in keyed {
		tmpl := program.inst_templates[kp.index]
		if tmpl == "" {
			// A specialization imported from another interface (materialized
			// in this run, not created by it): its template identity is not
			// owned here, and the stored interface already has the record.
			continue
		}
		append(&d.insts, types.Interface_Inst{
			key      = kp.key,
			template = tmpl,
			signature = interface_proc_record(program, kp.index),
		})
	}

	for &g, gidx in program.globals {
		if types.package_index_of_name(g.name) != pkg {
			continue
		}
		if program.dyn_globals[gidx] {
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
		gi.is_rodata = g.is_rodata
		gi.is_foreign = g.is_foreign
		gi.foreign_link_name = g.foreign_link_name
		gi.is_export = g.is_export
		gi.export_name = g.export_name
		gi.align = g.align
		if v, ok := program.const_values[g.name]; ok {
			gi.has_const_value = true
			gi.const_value = v
		}
		if len(g.inits) > 0 {
			if !program.globals_covered[types.package_index_of_name(g.name)] {
				continue
			}
			ok_inits := true
			gi.inits = make([]types.Interface_Global_Init, len(g.inits))
			for init, i in g.inits {
				n, n_ok := global_init_to_interface(program, init, &d_roots)
				if !n_ok {
					for &done in gi.inits[:i] {
						types.interface_global_init_destroy(&done)
					}
					delete(gi.inits)
					gi.inits = nil
					ok_inits = false
					break
				}
				gi.inits[i] = n
			}
			if !ok_inits {
				continue
			}
		}
		append(&d.globals, gi)
	}

	const_names := make([dynamic]string, 0, len(program.const_values))
	defer delete(const_names)
	for name in program.const_values {
		// Only the package's own constants: a name with no package prefix
		// belongs to the entry package (or is a bare suffix), and carrying it
		// into every imported package's interface made a later pruned build
		// override the entry package's own constant with the stored value.
		if types.package_index_of_name(name) == pkg {
			append(&const_names, name)
		}
	}
	slice.sort(const_names[:])
	for name in const_names {
		append(&d.consts, types.Interface_Const{name = name, value = program.const_values[name]})
	}
	alias_names := make([dynamic]string, 0, len(program.const_aliases))
	defer delete(alias_names)
	for name in program.const_aliases {
		if types.package_index_of_name(name) == pkg {
			append(&alias_names, name)
		}
	}
	slice.sort(alias_names[:])
	for name in alias_names {
		append(&d.const_aliases, types.Interface_Const_Alias{name = name, target = program.const_aliases[name]})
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

	for &g in program.iface_groups {
		if types.package_index_of_name(g.name) != pkg {
			continue
		}
		members := make([]types.Interface_Group_Member, len(g.members))
		copy(members, g.members)
		append(&d.groups, types.Interface_Group{name = g.name, is_builtin_wrapper = g.is_builtin_wrapper, members = members})
	}
	for &gt in program.iface_generic_templates {
		if types.package_index_of_name(gt.name) != pkg {
			continue
		}
		poly := make([]string, len(gt.poly_names))
		copy(poly, gt.poly_names)
		append(&d.generic_templates, types.Interface_Generic_Template{name = gt.name, is_union = gt.is_union, poly_names = poly})
	}
	for &ginst in program.iface_generic_insts {
		if types.package_index_of_name(ginst.template) != pkg {
			continue
		}
		append(&d.generic_insts, ginst)
	}
	for &pt in program.iface_proc_templates {
		if types.package_index_of_name(pt.name) != pkg {
			continue
		}
		poly := make([]string, len(pt.poly_names))
		copy(poly, pt.poly_names)
		params := make([]types.Interface_Pat_Param, len(pt.params))
		copy(params, pt.params)
		rets := make([]u32, len(pt.returns))
		copy(rets, pt.returns)
		defs := make([]types.Interface_Default, len(pt.defaults))
		copy(defs, pt.defaults)
		nodes := make([]types.Pat_Node, len(pt.nodes))
		copy(nodes, pt.nodes)
		append(&d.proc_templates, types.Interface_Proc_Template{
			name = pt.name,
			ordinal = pt.ordinal,
			poly_names = poly,
			params = params,
			returns = rets,
			defaults = defs,
			nodes = nodes,
			is_variadic = pt.is_variadic,
			variadic_index = pt.variadic_index,
			is_builtin_wrapper = pt.is_builtin_wrapper,
			contextless = pt.contextless,
			optional_ok = pt.optional_ok,
		})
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
	d.type_roots = d_roots
	d_roots = nil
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
	for &inst in d.insts {
		for l in inst.signature.locals {
			append_root(&roots, l.type)
		}
		for r in inst.signature.returns {
			append_root(&roots, r.type)
		}
		append_root(&roots, inst.signature.variadic_elem)
		append_root(&roots, inst.signature.return_type)
	}
	for id in d.type_roots {
		append_root(&roots, id)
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
	cp.is_export = rec.is_export
	cp.export_name = rec.export_name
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
	cp.asm_body = strings.clone(rec.asm_body)
	for m in rec.asm_ins {
		append(&cp.asm_ins, checked.Asm_Map{
			name = strings.clone(m.name),
			reg = strings.clone(m.reg),
			pair = strings.clone(m.pair),
			is_scratch = m.is_scratch,
		})
	}
	for m in rec.asm_outs {
		append(&cp.asm_outs, checked.Asm_Map{
			name = strings.clone(m.name),
			reg = strings.clone(m.reg),
			pair = strings.clone(m.pair),
			is_scratch = m.is_scratch,
		})
	}
	for c in rec.asm_clobbers {
		append(&cp.asm_clobbers, strings.clone(c))
	}
	for l in rec.locals {
		append(&cp.locals, checked.Local{name = strings.clone(l.name), type = l.type, any_int = l.any_int, is_ref = l.is_ref})
	}
	for r in rec.returns {
		append(&cp.returns, checked.Return_Info{type = r.type, name = strings.clone(r.name), local = r.local})
	}
	for &param in apd.params {
		append(&cp.defaults, param.default_expr)
	}
	// Evaluated defaults from the interface: the AST default is absent for a
	// package that was not parsed, but the call path can replay these.
	if len(rec.defaults) > 0 {
		cp.default_values = make([]checked.Default_Value, len(rec.defaults))
		for d, i in rec.defaults {
			context_path := d.context_path
			if d.is_context {
				// Owned by the checked procedure (the interface buffer may be
				// freed before the program).
				context_path = strings.clone(d.context_path)
			}
			cp.default_values[i] = checked.Default_Value{has = d.has, is_nil = d.is_nil, is_caller_loc = d.is_caller_loc, is_context = d.is_context, context_path = context_path, is_zero = d.is_zero, value = d.value}
		}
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
	if len(d.const_aliases) > 0 {
		if t.iface_const_aliases == nil {
			t.iface_const_aliases = make(map[string]string, len(d.const_aliases))
		}
		for ca in d.const_aliases {
			if _, exists := t.iface_const_aliases[ca.name]; !exists {
				t.iface_const_aliases[strings.clone(ca.name)] = strings.clone(ca.target)
			}
		}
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
// When-guarded constants are captured from their active branch: a package
// served from its interface has no AST, so the branch cannot be re-evaluated
// there (the interface key includes the platform and defines the branch
// depends on).
interface_capture_const_values :: proc(program: ^checked.Program, env: ^Const_Env) {
	program.const_values = make(map[string]types.Interface_Const_Value)
	for &e, ei in env.entries {
		if e.decl != nil {
			is_proc_value := e.state == .Resolved && types.kind_of(&program.types, e.value.type) == .Procedure
			if (e.state != .Resolved || is_proc_value) && e.decl.expr != nil && e.decl.expr.kind == .Ident && types.package_index_of_name(e.decl.name) >= 0 {
				// A constant that names a procedure/template has no value of
				// its own: the AST path re-checks its expression. Record the
				// target so a pruned importer can re-link the alias.
				if program.const_aliases == nil {
					program.const_aliases = make(map[string]string)
				}
				if _, exists := program.const_aliases[e.decl.name]; !exists {
					program.const_aliases[e.decl.name] = strings.clone(e.decl.expr.name)
				}
			}
			if is_proc_value {
				// The stored int_value would be a program-local proc index.
				continue
			}
		}
		if e.state != .Resolved || e.decl == nil || e.decl.is_poly_nested {
			continue
		}
		is_when := e.decl.when_cond != nil
		if is_when {
			if !const_entry_active(env, ei) {
				continue
			}
			if _, exists := program.const_values[e.decl.name]; exists {
				// First active branch wins, like find_const.
				continue
			}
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

// interface_capture_instantiations records the portable identity of every
// generic specialization on the program. Filled only when the interface cache
// is enabled, next to the constant values. A specialization whose bounds have
// no portable key marks its package as not covered, so the skippability gate
// keeps that package on the AST path.
interface_capture_instantiations :: proc(program: ^checked.Program, templates: []Generic_Template, insts: []Instantiation) {
	if program.inst_keys == nil {
		program.inst_keys = make(map[int]string)
	}
	if program.inst_templates == nil {
		program.inst_templates = make(map[int]string)
	}
	if program.inst_covered == nil {
		program.inst_covered = make(map[int]bool)
	}
	for &tmpl in templates {
		if p := types.package_index_of_name(tmpl.decl.name); p >= 0 {
			program.inst_covered[p] = true
		}
	}
	seen_keys := make(map[string]bool, len(insts))
	defer delete(seen_keys)
	for &ins in insts {
		if ins.template < 0 || ins.template >= len(templates) {
			continue
		}
		tmpl_name := templates[ins.template].decl.name
		p := types.package_index_of_name(tmpl_name)
		if p >= 0 {
			if _, exists := program.inst_covered[p]; !exists {
				program.inst_covered[p] = true
			}
		}
		// Declaration identity: the ordinal among same-named templates. The
		// template array order is file order (deterministic per package), and
		// mangled names already carry the package, so this survives a process.
		ordinal := 0
		for &t2, i2 in templates {
			if i2 >= ins.template {
				break
			}
			if t2.decl.name == tmpl_name {
				ordinal += 1
			}
		}
		ints := make([]types.Instantiation_Int_Bound, len(ins.int_bounds))
		for ib, i in ins.int_bounds {
			ints[i] = types.Instantiation_Int_Bound{name = ib.name, value = i64(ib.value)}
		}
		strs := make([]types.Instantiation_String_Bound, len(ins.string_bounds))
		for sb, i in ins.string_bounds {
			strs[i] = types.Instantiation_String_Bound{name = sb.name, value = sb.value}
		}
		key, ok := types.instantiation_key(&program.types, tmpl_name, ordinal, ins.bounds, ints, strs)
		delete(ints)
		delete(strs)
		if !ok || ins.proc_index < 0 || ins.proc_index >= len(program.procs) || seen_keys[key] {
			delete(key)
			if !ok && p >= 0 {
				program.inst_covered[p] = false
			}
			continue
		}
		seen_keys[key] = true
		program.inst_keys[ins.proc_index] = key
		program.inst_templates[ins.proc_index] = tmpl_name
	}
}

// interface_capture_defaults records the evaluated default arguments of every
// checked procedure, so a package interface can replay them without the AST.
// A default that is not a portable constant (aggregate payload, procedure
// value, typeid, caller location, reference to another parameter) marks its
// package not covered: the package then keeps its source.
interface_capture_defaults :: proc(program: ^checked.Program, env: ^Const_Env) {
	program.default_values = make(map[int][]checked.Default_Value)
	program.defaults_covered = make(map[int]bool)
	for &cp in program.procs {
		if p := types.package_index_of_name(cp.name); p >= 0 {
			program.defaults_covered[p] = true
		}
	}
	for &cp, pi in program.procs {
		if len(cp.defaults) == 0 {
			continue
		}
		vals := make([]checked.Default_Value, len(cp.defaults))
		ok := true
		for d, di in cp.defaults {
			if d == nil {
				continue
			}
			if d.kind == .Nil_Literal {
				vals[di] = checked.Default_Value{has = true, is_nil = true}
				continue
			}
			if d.kind == .Caller_Location {
				// Filled from the call site, exactly like the AST path.
				vals[di] = checked.Default_Value{has = true, is_caller_loc = true}
				continue
			}
			if path, is_ctx := context_field_path(d); is_ctx {
				// Replayed against the caller's context, exactly like the AST.
				vals[di] = checked.Default_Value{has = true, is_context = true, context_path = path}
				continue
			}
			if d.kind == .Set_Literal && len(d.args) == 0 && di < len(cp.locals) {
				// `{}` default: a zero literal if the parameter is a scalar
				// set-like type (integer, enum or bit set).
				pt := cp.locals[di].type
				pk := types.kind_of(&program.types, pt)
				is_scalar := pk == .Bit_Set || types.is_integer(&program.types, pt) || types.is_enum(&program.types, pt)
				if is_scalar {
					vals[di] = checked.Default_Value{has = true, is_zero = true}
					continue
				}
			}
			if d.kind == .Set_Literal && di < len(cp.locals) && types.kind_of(&program.types, cp.locals[di].type) == .Bit_Set {
				// Bit set literal: const eval does not fold set literals, but
				// the members are integer constants. OR them into the
				// parameter's bit set type.
				acc: u64 = 0
				set_ok := true
				for a in d.args {
					scratch_s: diag.List
					env_s := env^
					env_s.diags = &scratch_s
					env_s.expected_type = types.elem_of(&program.types, cp.locals[di].type)
					cv_s, cv_s_ok := const_eval_expr(&env_s, a, false)
					diag.destroy(&scratch_s)
					if !cv_s_ok || !types.is_integer(&program.types, cv_s.type) {
						set_ok = false
						break
					}
					acc |= cv_s.int_value
				}
				if set_ok {
					vals[di] = checked.Default_Value{has = true, value = types.Interface_Const_Value{type = cp.locals[di].type, int_value = acc}}
					continue
				}
			}
			scratch: diag.List
			env_c := env^
			env_c.diags = &scratch
			cv, cv_ok := const_eval_expr(&env_c, d, false)
			diag.destroy(&scratch)
			// Only forms checked_expr_from_const_value can rebuild: exact
			// bool/string/float builtins, integers (distinct included) and enums.
			representable := cv_ok && cv.type != types.INVALID && cv.type != types.TYPEID && cv.bytes == nil
			if representable {
				k := types.kind_of(&program.types, cv.type)
				#partial switch k {
				case .Bool:
					representable = cv.type == types.BOOL
				case .String:
					representable = cv.type == types.STRING || cv.type == types.CSTRING
				case .F16, .F32, .F64:
					representable = cv.type == types.F16 || cv.type == types.F32 || cv.type == types.F64
				case .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128, .Bit_Set:
				case:
					representable = types.is_enum(&program.types, cv.type)
				}
			}
			if !representable {
				ok = false
				break
			}
			vals[di] = checked.Default_Value{has = true, value = own_const_value(program, cv)}
		}
		if !ok {
			if p := types.package_index_of_name(cp.name); p >= 0 {
				program.defaults_covered[p] = false
			}
			delete(vals)
			continue
		}
		program.default_values[pi] = vals
	}
}

// interface_capture_groups records the procedure groups of every package so
// the interface can rebuild them without the AST. A group with a template
// member (or a member that is not a materialized procedure) marks its package
// not covered; the package then keeps its source.
interface_capture_groups :: proc(program: ^checked.Program, groups: []Proc_Group_Info, templates: []Generic_Template) {
	program.groups_covered = make(map[int]bool)
	for &g in groups {
		if p := types.package_index_of_name(g.name); p >= 0 {
			program.groups_covered[p] = true
		}
	}
	for &g in groups {
		p := types.package_index_of_name(g.name)
		if p < 0 {
			continue
		}
		members := make([]types.Interface_Group_Member, len(g.members))
		for m, i in g.members {
			if m >= 0 && m < len(program.procs) {
				members[i] = types.Interface_Group_Member{name = program.procs[m].name}
				continue
			}
			// Template member: stored by name. The importer re-links it when
			// the template is local, or attaches its stored specializations.
			ti := -m - 1
			if ti < 0 || ti >= len(templates) {
				delete(members)
				program.groups_covered[p] = false
				break
			}
			members[i] = types.Interface_Group_Member{is_template = true, name = templates[ti].decl.name}
		}
		if !program.groups_covered[p] {
			continue
		}
		append(&program.iface_groups, types.Interface_Group{name = g.name, is_builtin_wrapper = g.is_builtin_wrapper, members = members})
	}
}

// is_backing_global_name recognizes the compiler-created arrays behind slice
// literals and global slice initializers (they have no source declaration).
@(private)
is_backing_global_name :: proc(name: string) -> bool {
	return strings.has_prefix(name, "__slice_data_")
}

// global_init_to_interface converts one checked runtime-init descriptor to
// its portable form. Backing arrays are inlined (data and nested descriptors),
// real targets are stored by name. ok=false when the descriptor cannot be
// represented; the package then keeps its source.
@(private)
global_init_to_interface :: proc(program: ^checked.Program, it: checked.Global_Init, d_roots: ^[dynamic]types.ID = nil) -> (out: types.Interface_Global_Init, ok: bool) {
	out.kind = u8(it.kind)
	out.offset = it.offset
	out.length = it.length
	out.target_offset = it.target_offset
	out.bytes = it.bytes
	switch it.kind {
	case .String, .CString, .Slice_Literal:
		return out, true
	case .Proc_Value:
		if it.target < 0 || it.target >= len(program.procs) {
			return out, false
		}
		out.target_name = program.procs[it.target].name
		return out, true
	case .Pointer:
		if it.target < 0 || it.target >= len(program.globals) {
			return out, false
		}
		tg := &program.globals[it.target]
		name := tg.name
		if is_backing_global_name(name) {
			// A pointer into a backing array: its array type cannot be
			// derived from the descriptor alone.
			return out, false
		}
		if strings.has_prefix(name, "__ptr_literal") {
			// A synthetic literal global (the address of an aggregate literal
			// in a pointer initializer) has no declaration of its own: carry
			// its type, data and nested descriptors inline so a pruned check
			// can recreate it.
			out.has_backing = true
			out.target_name = name
			out.backing_type_key = types.type_key(&program.types, tg.type)
			// The payload must carry the type the key names.
			if d_roots != nil {
				append(d_roots, tg.type)
			}
			out.backing_bytes = tg.aggregate_bytes
			out.backing_inits = make([]types.Interface_Global_Init, len(tg.inits))
			for init, i in tg.inits {
				n, n_ok := global_init_to_interface(program, init, d_roots)
				if !n_ok {
					for &done in out.backing_inits[:i] {
						types.interface_global_init_destroy(&done)
					}
					delete(out.backing_inits)
					out.backing_inits = nil
					return out, false
				}
				out.backing_inits[i] = n
			}
			return out, true
		}
		out.target_name = name
		return out, true
	case .Slice:
		if it.target < 0 || it.target >= len(program.globals) {
			return out, false
		}
		bg := &program.globals[it.target]
		if !is_backing_global_name(bg.name) {
			out.target_name = bg.name
			return out, true
		}
		out.has_backing = true
		out.backing_bytes = bg.aggregate_bytes
		backing := make([]types.Interface_Global_Init, len(bg.inits))
		for init, i in bg.inits {
			n, n_ok := global_init_to_interface(program, init)
			if !n_ok {
				for &done in backing[:i] {
					types.interface_global_init_destroy(&done)
				}
				delete(backing)
				return out, false
			}
			backing[i] = n
		}
		out.backing_inits = backing
		return out, true
	case .Soa_Slice:
		// The backing is a fixed SOA array whose column pointers are
		// recomputed at link/emit time; keep the package on source.
		return out, false
	}
	return out, false
}

// interface_capture_globals marks, per package, whether every runtime-init
// descriptor of its globals has a portable form. interface_decls_capture then
// stores exactly those.
interface_capture_globals :: proc(program: ^checked.Program) {
	program.globals_covered = make(map[int]bool)
	for &g in program.globals {
		if p := types.package_index_of_name(g.name); p >= 0 {
			program.globals_covered[p] = true
		}
	}
	for &g, gi in program.globals {
		p := types.package_index_of_name(g.name)
		if p < 0 {
			continue
		}
		if program.dyn_globals[gi] {
			// The initializer is dynamic code replayed by the global-init
			// wrapper; the interface cannot carry it.
			program.globals_covered[p] = false
			continue
		}
		if len(g.inits) == 0 {
			continue
		}
		for init in g.inits {
			n, ok := global_init_to_interface(program, init)
			types.interface_global_init_destroy(&n)
			if !ok {
				program.globals_covered[p] = false
				break
			}
		}
	}
}

// generic_template_poly_names returns a generic struct/union template's
// polymorphic parameter names, or nil when it is not known locally.
@(private)
generic_template_poly_names :: proc(tt: ^types.Table, name: string, is_union: bool) -> []string {
	if is_union {
		for &g in tt.generic_unions {
			if g.name == name {
				return g.poly_names
			}
		}
	} else {
		for &g in tt.generic_structs {
			if g.name == name {
				return g.poly_names
			}
		}
	}
	return nil
}

// interface_capture_generic_types records generic struct/union template
// identities (names and poly parameter names) and their keyed
// specializations. A specialization whose bounds have no portable key marks
// its package not covered.
interface_capture_generic_types :: proc(program: ^checked.Program) {
	tt := &program.types
	program.generic_types_covered = make(map[int]bool)
	for &g in tt.generic_structs {
		p := types.package_index_of_name(g.name)
		if p < 0 {
			continue
		}
		program.generic_types_covered[p] = true
		poly := make([]string, len(g.poly_names))
		copy(poly, g.poly_names)
		append(&program.iface_generic_templates, types.Interface_Generic_Template{name = g.name, poly_names = poly})
	}
	for &g in tt.generic_unions {
		p := types.package_index_of_name(g.name)
		if p < 0 {
			continue
		}
		program.generic_types_covered[p] = true
		poly := make([]string, len(g.poly_names))
		copy(poly, g.poly_names)
		append(&program.iface_generic_templates, types.Interface_Generic_Template{name = g.name, is_union = true, poly_names = poly})
	}
	capture_one :: proc(program: ^checked.Program, name: string, bounds: []types.ID, int_bounds: []int, str_bounds: []types.Generic_Str_Bound, id: types.ID, in_progress: bool, is_union: bool) {
		if in_progress {
			return
		}
		p := types.package_index_of_name(name)
		if p < 0 {
			return
		}
		poly := generic_template_poly_names(&program.types, name, is_union)
		str_idx := make(map[int]bool, len(str_bounds))
		defer delete(str_idx)
		for sb in str_bounds {
			str_idx[sb.index] = true
		}
		ints := make([dynamic]types.Instantiation_Int_Bound, 0, len(int_bounds))
		defer delete(ints)
		for v, i in int_bounds {
			if i < len(bounds) && bounds[i] != types.INVALID {
				continue
			}
			if str_idx[i] {
				continue
			}
			bn := ""
			if i < len(poly) {
				bn = poly[i]
			}
			append(&ints, types.Instantiation_Int_Bound{name = bn, value = i64(v)})
		}
		strs := make([dynamic]types.Instantiation_String_Bound, 0, len(str_bounds))
		defer delete(strs)
		for sb in str_bounds {
			bn := ""
			if sb.index < len(poly) {
				bn = poly[sb.index]
			}
			append(&strs, types.Instantiation_String_Bound{name = bn, value = sb.value})
		}
		key, ok := types.instantiation_key(&program.types, name, 0, bounds, ints[:], strs[:])
		if !ok || id == types.INVALID {
			delete(key)
			program.generic_types_covered[p] = false
			return
		}
		append(&program.iface_generic_insts, types.Interface_Generic_Inst{key = key, template = name, id = id})
	}
	for &inst in tt.generic_insts {
		capture_one(program, inst.name, inst.bounds, inst.int_bounds, inst.str_bounds, inst.id, inst.in_progress, false)
	}
	for &inst in tt.generic_union_insts {
		capture_one(program, inst.name, inst.bounds, inst.int_bounds, nil, inst.id, inst.in_progress, true)
	}
}

// Pattern_Builder accumulates the type-pattern nodes of one signature
// template. Children are appended after their parent; their indices are
// written into the parent once they are known.
@(private)
Pattern_Builder :: struct {
	tt:         ^types.Table,
	poly_names: []string,
	nodes:      [dynamic]types.Pat_Node,
	ok:         bool,
}

@(private)
pattern_push :: proc(b: ^Pattern_Builder, node: types.Pat_Node) -> u32 {
	append(&b.nodes, node)
	return u32(len(b.nodes))
}

// pattern_build lowers one type expression to a pattern node, returning its
// index plus one. Anything not modelled (array lengths that are not fixed,
// explicit bit-set backing types, procedure types, ...) clears ok.
@(private)
pattern_build :: proc(b: ^Pattern_Builder, te: ^ast.Type_Expr) -> u32 {
	if te == nil || !b.ok {
		b.ok = false
		return 0
	}
	#partial switch te.kind {
	case .Polymorphic:
		idx := -1
		for pn, i in b.poly_names {
			if poly_name_eq(pn, te.name) {
				idx = i
				break
			}
		}
		if idx < 0 {
			b.ok = false
			return 0
		}
		ni := pattern_push(b, types.Pat_Node{kind = .Poly, poly = u16(idx)})
		if te.elem != nil {
			ch := pattern_build(b, te.elem)
			if !b.ok {
				return 0
			}
			b.nodes[ni - 1].child = ch
		}
		return ni
	case .Pointer, .Multi_Pointer, .Slice, .Dynamic:
		kind := types.Pat_Kind.Pointer
		#partial switch te.kind {
		case .Multi_Pointer: kind = .Multi_Pointer
		case .Slice:         kind = .Slice
		case .Dynamic:       kind = .Dynamic
		case:                kind = .Pointer
		}
		ni := pattern_push(b, types.Pat_Node{kind = kind})
		ch := pattern_build(b, te.elem)
		if !b.ok {
			return 0
		}
		b.nodes[ni - 1].child = ch
		return ni
	case .Array:
		if te.array_len_expr != nil || te.array_len_name != "" || te.array_len < 0 || te.is_sparse || te.array_index_type != nil {
			b.ok = false
			return 0
		}
		ni := pattern_push(b, types.Pat_Node{kind = .Array, len = i32(te.array_len)})
		ch := pattern_build(b, te.elem)
		if !b.ok {
			return 0
		}
		b.nodes[ni - 1].child = ch
		return ni
	case .Map:
		ni := pattern_push(b, types.Pat_Node{kind = .Map})
		kc := pattern_build(b, te.key_elem)
		vc := pattern_build(b, te.elem)
		if !b.ok {
			return 0
		}
		b.nodes[ni - 1].child = kc
		b.nodes[ni - 1].child2 = vc
		return ni
	case .Bit_Set:
		if te.bitset_underlying_te != nil || te.bitset_underlying != "" || te.bitset_lower_expr != nil || te.bitset_upper_expr != nil || te.is_sparse {
			b.ok = false
			return 0
		}
		ni := pattern_push(b, types.Pat_Node{kind = .Bit_Set})
		ch := pattern_build(b, te.elem)
		if !b.ok {
			return 0
		}
		b.nodes[ni - 1].child = ch
		return ni
	case .Simd:
		if te.array_len_expr != nil || te.array_len_name != "" {
			b.ok = false
			return 0
		}
		ni := pattern_push(b, types.Pat_Node{kind = .Simd, len = i32(te.array_len)})
		ch := pattern_build(b, te.elem)
		if !b.ok {
			return 0
		}
		b.nodes[ni - 1].child = ch
		return ni
	case .Named:
		// A poly name the parser did not fold into a Polymorphic node.
		for pn, i in b.poly_names {
			if poly_name_eq(pn, te.name) {
				return pattern_push(b, types.Pat_Node{kind = .Poly, poly = u16(i)})
			}
		}
		scratch: diag.List
		id, ok := resolve_type_expr(b.tt, te, &scratch, "pattern type")
		diag.destroy(&scratch)
		if !ok || id == types.INVALID || id == types.VOID {
			b.ok = false
			return 0
		}
		return pattern_push(b, types.Pat_Node{kind = .Ref, ref = id})
	case:
		b.ok = false
		return 0
	}
}

// ast_context_field_path classifies a default `context.a.b` expression and
// returns its field path, like context_field_path does for checked exprs.
@(private)
ast_context_field_path :: proc(e: ^ast.Expr) -> (path: string, ok: bool) {
	if e == nil || e.kind != .Field {
		return "", false
	}
	root := e
	depth := 0
	for root != nil && root.kind == .Field {
		root = root.left
		depth += 1
	}
	if root == nil || root.kind != .Ident || root.name != "context" || depth == 0 {
		return "", false
	}
	names := make([dynamic]string, 0, depth)
	defer delete(names)
	cur := e
	for cur != nil && cur.kind == .Field {
		append(&names, cur.name)
		cur = cur.left
	}
	buf := make([dynamic]u8, 0, depth * 8)
	for i := len(names) - 1; i >= 0; i -= 1 {
		if i != len(names) - 1 {
			append(&buf, '.')
		}
		for j in 0 ..< len(names[i]) {
			append(&buf, names[i][j])
		}
	}
	return string(buf[:]), true
}

// interface_capture_proc_templates records the signature template of every
// generic procedure: poly names, a type pattern per parameter and return, and
// the replayable default of every parameter. A pruned importer matches call
// arguments against it to infer the poly bounds, and for a builtin wrapper it
// can synthesize the missing specialization from it (the backend lowers those
// from name and signature, never from a body).
interface_capture_proc_templates :: proc(program: ^checked.Program, templates: []Generic_Template) {
	for &tmpl, ti in templates {
		decl := tmpl.decl
		if decl == nil {
			continue
		}
		if types.package_index_of_name(decl.name) < 0 {
			continue
		}
		b := Pattern_Builder{tt = &program.types, poly_names = tmpl.poly_names[:], ok = true}
		// Every container below is handed to program.iface_proc_templates on
		// success, so none of them is deferred-freed: a bailed-out template
		// frees them explicitly.
		params := make([dynamic]types.Interface_Pat_Param, 0, len(decl.params))
		variadic_index := i32(-1)
		for &param, pi in decl.params {
			pp: types.Interface_Pat_Param
			pp.name = param.name
			pp.has_default = param.default_expr != nil
			if len(param.name) > 1 && param.name[0] == '$' {
				// `$T: typeid` binds a type from a type argument.
				te := param.type_expr
				if te == nil || te.kind != .Named || te.name != "typeid" || te.elem != nil {
					b.ok = false
					break
				}
				idx := -1
				for pn, i in tmpl.poly_names {
					if poly_name_eq(pn, param.name) {
						idx = i
						break
					}
				}
				if idx < 0 {
					b.ok = false
					break
				}
				pp.kind = .Type
				pp.poly = u16(idx)
			} else {
				pp.kind = .Runtime
				if param.by_ptr {
					b.ok = false
					break
				}
				if param.type_expr != nil {
					pp.root = pattern_build(&b, param.type_expr)
				} else if param.default_expr != nil {
					// Untyped default (`loc := #caller_location`,
					// `allocator := context.allocator`): the parameter's type
					// is the default's.
					de := param.default_expr
					#partial switch de.kind {
					case .Caller_Location:
						pp.root = pattern_push(&b, types.Pat_Node{kind = .Ref, ref = types.CALLER_LOCATION})
					case .Field:
						if path, ok_p := ast_context_field_path(de); ok_p && !strings.contains(path, ".") {
							if ct, ct_ok := context_field_type(&program.types, path); ct_ok {
								pp.root = pattern_push(&b, types.Pat_Node{kind = .Ref, ref = ct})
							} else {
								b.ok = false
							}
						} else {
							b.ok = false
						}
					case:
						b.ok = false
					}
				} else {
					b.ok = false
				}
				if !b.ok {
					break
				}
				if param.variadic {
					variadic_index = i32(pi)
				}
			}
			append(&params, pp)
			if !b.ok {
				break
			}
		}
		if !b.ok {
			delete(params)
			delete(b.nodes)
			continue
		}
		returns := make([dynamic]u32, 0, len(decl.returns) + 1)
		if decl.return_type != nil {
			// A single unnamed `-> T` is stored on the declaration itself.
			r := pattern_build(&b, decl.return_type)
			if b.ok {
				append(&returns, r)
			}
		}
		for &ret in decl.returns {
			r := pattern_build(&b, ret.type_expr)
			if !b.ok {
				break
			}
			append(&returns, r)
		}
		if !b.ok {
			delete(params)
			delete(returns)
			delete(b.nodes)
			continue
		}
		defaults := make([dynamic]types.Interface_Default, 0, len(decl.params))
		for &param in decl.params {
			df: types.Interface_Default
			if param.default_expr != nil {
				de := param.default_expr
				df.has = true
				#partial switch de.kind {
				case .Nil_Literal:
					df.is_nil = true
				case .Caller_Location:
					df.is_caller_loc = true
				case .Set_Literal:
					if len(de.args) != 0 {
						b.ok = false
					} else {
						df.is_zero = true
					}
				case .Field:
					if path, ok := ast_context_field_path(de); ok {
						df.is_context = true
						df.context_path = path
					} else {
						b.ok = false
					}
				case:
					b.ok = false
				}
			}
			append(&defaults, df)
			if !b.ok {
				break
			}
		}
		if !b.ok {
			delete(params)
			delete(returns)
			delete(defaults)
			delete(b.nodes)
			continue
		}
		// Same declaration identity as the specialization records: the
		// ordinal among same-named templates in file order.
		ordinal := u32(0)
		for &t2, i2 in templates {
			if i2 >= ti {
				break
			}
			if t2.decl != nil && t2.decl.name == decl.name {
				ordinal += 1
			}
		}
		poly := make([]string, len(tmpl.poly_names))
		copy(poly, tmpl.poly_names[:])
		append(&program.iface_proc_templates, types.Interface_Proc_Template{
			name = decl.name,
			ordinal = ordinal,
			poly_names = poly,
			params = params[:],
			returns = returns[:],
			defaults = defaults[:],
			nodes = b.nodes[:],
			is_variadic = decl.variadic,
			variadic_index = variadic_index,
			is_builtin_wrapper = decl.is_builtin_wrapper,
			contextless = decl.contextless,
			optional_ok = decl.optional_ok,
		})
	}
}

// sorted_map_names returns a map's string keys in sorted order. Map iteration
// order is seeded from the map's allocation address (ASLR), so any order that
// reaches the output must be canonical.
sorted_map_names :: proc(m: map[string]$V) -> []string {
	names := make([]string, len(m))
	i := 0
	for k, _ in m {
		names[i] = k
		i += 1
	}
	slice.sort(names)
	return names
}

// synthesize_interface_ast appends declaration shells for packages whose AST
// was not parsed. The shells carry only what the checker's interface skip
// paths consume (names, parameter counts, flags); their types, signatures and
// values come from the imported interface payload exactly as they do for a
// parsed declaration. Names are already flattened/mangled, so the shells are
// appended after package mangling and never rewritten.
synthesize_interface_ast :: proc(
	file: ^ast.File,
	t: ^types.Table,
	procs: map[string]types.Interface_Proc,
	globals: map[string]types.Interface_Global,
	consts: map[string]types.Interface_Const_Value,
	skipped: map[int]bool,
) {
	if len(skipped) == 0 {
		return
	}
	have_proc := make(map[string]bool, len(file.procs))
	defer delete(have_proc)
	for apd in file.procs {
		have_proc[apd.name] = true
	}
	have_global := make(map[string]bool, len(file.globals))
	defer delete(have_global)
	for gd in file.globals {
		have_global[gd.name] = true
	}
	have_const := make(map[string]bool, len(file.consts))
	defer delete(have_const)
	for cd in file.consts {
		have_const[cd.name] = true
	}

	new_procs := make([dynamic]ast.Proc, 0, len(file.procs) + 16)
	append(&new_procs, ..file.procs)
	new_globals := make([dynamic]ast.Global_Decl, 0, len(file.globals) + 16)
	append(&new_globals, ..file.globals)
	new_consts := make([dynamic]ast.Const_Decl, 0, len(file.consts) + 16)
	append(&new_consts, ..file.consts)
	defer delete(new_procs)
	defer delete(new_globals)
	defer delete(new_consts)

	// Declarations are walked once and filtered by package, not per package:
	// the payload holds thousands of names and the skipped set is large.
	// Every map is iterated in sorted name order: Odin's maps hash with a seed
	// derived from their allocation address, so raw iteration order changes
	// with the process layout - and the shell order becomes the program's
	// declaration order, i.e. the emitted module's layout. A pruned build
	// must be a pure function of its inputs.
	proc_names := sorted_map_names(procs)
	defer delete(proc_names)
	for name in proc_names {
		rec := procs[name]
		pkg := types.package_index_of_name(name)
		if pkg < 0 || !skipped[pkg] || have_proc[name] {
			continue
		}
		apd: ast.Proc
		apd.name = name
		// The interface path compares the parameter count and reads
		// default expressions positionally; this slice must match.
		apd.params = make([]ast.Param, rec.param_count)
		apd.is_init = rec.is_init
		apd.is_fini = rec.is_fini
		apd.is_export = rec.is_export
		apd.export_name = rec.export_name
		apd.is_foreign = rec.is_foreign
		apd.is_stub = rec.is_stub
		apd.is_asm = rec.is_asm
		apd.no_bounds_check = rec.no_bounds_check
		apd.contextless = !rec.has_context
		append(&new_procs, apd)
		have_proc[name] = true
	}
	global_names := sorted_map_names(globals)
	defer delete(global_names)
	for name in global_names {
		pkg := types.package_index_of_name(name)
		if pkg < 0 || !skipped[pkg] || have_global[name] {
			continue
		}
		append(&new_globals, ast.Global_Decl{name = name})
		have_global[name] = true
	}
	const_names := sorted_map_names(consts)
	defer delete(const_names)
	for name in const_names {
		pkg := types.package_index_of_name(name)
		if pkg < 0 || !skipped[pkg] || have_const[name] {
			continue
		}
		// Global constant values are recorded under the global's name too;
		// a constant shell must not duplicate another top-level name.
		if have_global[name] || have_proc[name] {
			continue
		}
		append(&new_consts, ast.Const_Decl{name = name})
		have_const[name] = true
	}
	// Type aliases travel in the alias map, not the constant payload: a
	// shell with the alias name lets the const pass resolve it from there.
	alias_names := sorted_map_names(t.aliases)
	defer delete(alias_names)
	for name in alias_names {
		pkg := types.package_index_of_name(name)
		if pkg < 0 || !skipped[pkg] || have_const[name] {
			continue
		}
		if have_global[name] || have_proc[name] {
			continue
		}
		append(&new_consts, ast.Const_Decl{name = name})
		have_const[name] = true
	}
	// Constants that name a procedure/template have no value in the payload;
	// their shell lets resolve_const re-link the alias from the target name.
	iface_alias_names := sorted_map_names(t.iface_const_aliases)
	defer delete(iface_alias_names)
	for name in iface_alias_names {
		pkg := types.package_index_of_name(name)
		if pkg < 0 || !skipped[pkg] || have_const[name] {
			continue
		}
		if have_global[name] || have_proc[name] {
			continue
		}
		append(&new_consts, ast.Const_Decl{name = name})
		have_const[name] = true
	}
	file.procs = new_procs[:]
	ast_proc_index_invalidate(file)
	file.globals = new_globals[:]
	file.consts = new_consts[:]
}

// interface_skippable_packages decides which packages can be replaced by
// their interface alone in a later process: every declaration the checker
// would have built from their AST must be reconstructible from the interface
// payload (or from an alias it carries), and nothing may require AST-backed
// state (proc groups, default parameter expressions). Generic procedures are
// allowed when their instantiated specializations were all captured: the
// interface carries the checked specialization per canonical instantiation
// key, and a call that cannot be matched falls back to the AST retry.
// Packages that fail simply keep being parsed; the interface still helps them
// through the per-declaration skip path.
interface_skippable_packages :: proc(
	file: ^ast.File,
	program: ^checked.Program,
	procs: map[string]types.Interface_Proc,
	globals: map[string]types.Interface_Global,
	consts: map[string]types.Interface_Const_Value,
	templates: []Generic_Template,
	proc_groups: []Proc_Group_Info,
	inst_covered: map[int]bool,
	// Names whose active constant entry the producing check left unresolved
	// (procedure aliases, addresses, generic shims). They have no value to
	// carry and no AST expression in an interface-only process.
	const_unresolved: map[string]bool,
) -> map[int]bool {
	out := make(map[int]bool)
	for &apd in file.procs {
		if p := types.package_index_of_name(apd.name); p > 0 {
			out[p] = true
		}
	}
	for &gd in file.globals {
		if p := types.package_index_of_name(gd.name); p > 0 {
			out[p] = true
		}
	}
	for &cd in file.consts {
		if p := types.package_index_of_name(cd.name); p > 0 {
			out[p] = true
		}
	}

	reject :: proc(out: ^map[int]bool, p: int) {
		if p > 0 {
			out^[p] = false
		}
	}

	for &t in templates {
		p := types.package_index_of_name(t.decl.name)
		// A template is representable when every specialization it produced
		// was captured into the interface's instantiation payload.
		if !inst_covered[p] {
			reject(&out, p)
		}
	}
	for &g in proc_groups {
		p := types.package_index_of_name(g.name)
		if p > 0 && !program.groups_covered[p] {
			// A group with template members cannot be rebuilt from the
			// interface: calls into it need the template for inference.
			reject(&out, p)
		}
	}
	for &apd in file.procs {
		p := types.package_index_of_name(apd.name)
		if p <= 0 {
			continue
		}
		if len(apd.poly_names) > 0 || len(apd.enclosing_poly_names) > 0 {
			if !inst_covered[p] {
				reject(&out, p)
			}
		}
		for param in apd.params {
			if param.default_expr != nil {
				// A template's defaults travel with its stored
				// specializations; a call that misses retries. A plain
				// procedure's default must have been captured.
				is_template := len(apd.poly_names) > 0 || len(apd.enclosing_poly_names) > 0
				// Only a materialized procedure can be called; an
				// unreachable one (not in the program) has no default to
				// replay, and a call would make it reachable (and retry).
				if !is_template && find_proc(program, apd.name) >= 0 && !program.defaults_covered[p] {
					reject(&out, p)
				}
				break
			}
		}
	}
	for &gd in file.globals {
		p := types.package_index_of_name(gd.name)
		if p <= 0 {
			continue
		}
		if _, ok := globals[gd.name]; ok {
			continue
		}
		// Not imported yet: the record this run will store covers it when
		// every runtime-init descriptor of the package is portable.
		if !program.globals_covered[p] {
			reject(&out, p)
		}
	}
	for &cd in file.consts {
		p := types.package_index_of_name(cd.name)
		if p <= 0 {
			continue
		}
		if _, ok := consts[cd.name]; ok {
			continue
		}
		if _, ok := program.const_values[cd.name]; ok {
			continue
		}
		if program.const_aliases != nil {
			if _, ok_al := program.const_aliases[cd.name]; ok_al {
				continue
			}
		}
		if _, alias := types.lookup_alias(&program.types, cd.name); alias {
			continue
		}
		if cd.is_poly_nested {
			// Nested in a generic body: only that body's AST can reference it,
			// and the body is checked from its template or not at all.
			continue
		}
		// A constant the producing check left unresolved (procedure/builtin
		// aliases, addresses, generic shims) has no value to carry. The
		// interface-only path has no AST expression for it, and the
		// validation skips such shells; a real use fails and retries.
		if const_unresolved[cd.name] {
			continue
		}
		reject(&out, p)
	}
	for &sd in file.structs {
		if len(sd.poly_names) > 0 {
			// Generic struct/union templates are represented by their keyed
			// specializations; all bounds must have portable keys.
			p := types.package_index_of_name(sd.name)
			if !program.generic_types_covered[p] {
				reject(&out, p)
			}
		}
	}
	for &ud in file.unions {
		if len(ud.poly_names) > 0 {
			p := types.package_index_of_name(ud.name)
			if !program.generic_types_covered[p] {
				reject(&out, p)
			}
		}
	}
	for &sd in file.simd_types {
		if sd.when_cond != nil {
			// The active branch's type is in the interface payload; the
			// importing process has no AST to re-select a branch, and the
			// interface key pins the platform the selection depended on.
			p := types.package_index_of_name(sd.name)
			if _, covered := program.types.aliases[sd.name]; !covered {
				if id_sd := types.find_named_exact(&program.types, sd.name); id_sd == types.INVALID {
					reject(&out, p)
				}
			}
		}
	}

	kept := make(map[int]bool)
	for p, ok in out {
		if ok {
			kept[p] = true
		}
	}
	if dbg, dbg_ok := os.lookup_env("ODINC_DEBUG_SKIPPABLE", context.allocator); dbg_ok && dbg != "" {
		// One line per rejected package: which payload gaps still keep it on
		// the AST path (g group, d default, c constant, G global, s generic
		// struct/union). Skippable packages are silent.
		for p in out {
			if p <= 0 || out[p] {
				continue
			}
			has := make(map[u8]bool)
			if !program.groups_covered[p] {
				for &g in proc_groups {
					if types.package_index_of_name(g.name) == p {
						has['g'] = true
						break
					}
				}
			}
			if !program.defaults_covered[p] {
				for &apd in file.procs {
					if types.package_index_of_name(apd.name) != p {
						continue
					}
					for param in apd.params {
						if param.default_expr != nil {
							has['d'] = true
							break
						}
					}
					if has['d'] {
						break
					}
				}
			}
			for &cd in file.consts {
				if types.package_index_of_name(cd.name) != p {
					continue
				}
				if _, ok := consts[cd.name]; ok { continue }
				if _, ok := program.const_values[cd.name]; ok { continue }
				if program.const_aliases != nil {
					if _, ok_al := program.const_aliases[cd.name]; ok_al { continue }
				}
				if _, alias := types.lookup_alias(&program.types, cd.name); alias { continue }
				if cd.is_poly_nested { continue }
				if const_unresolved[cd.name] { continue }
				has['c'] = true
			}
			for &gd in file.globals {
				if types.package_index_of_name(gd.name) != p {
					continue
				}
				if _, ok := globals[gd.name]; ok {
					continue
				}
				if !program.globals_covered[p] {
					has['G'] = true
				}
			}
			for &sd in file.structs {
				if types.package_index_of_name(sd.name) == p && len(sd.poly_names) > 0 && !program.generic_types_covered[p] {
					has['s'] = true
				}
			}
			for &ud in file.unions {
				if types.package_index_of_name(ud.name) == p && len(ud.poly_names) > 0 && !program.generic_types_covered[p] {
					has['s'] = true
				}
			}
			reasons := make([dynamic]u8, 0, 5)
			for k in ([]u8{'g', 'd', 'c', 'G', 's'}) {
				if has[k] {
					append(&reasons, k)
				}
			}
			fmt.eprintfln("iface skip pkg %d: %s", p, string(reasons[:]))
			delete(reasons)
		}
	}

	delete(out)
	return kept
}
