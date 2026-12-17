// Declaration-level package interface payload (docs/export_data_design.md,
// S5): procedure signatures, globals, value constants and the small
// package-scoped maps that the declaration passes fill in.
//
// The type payload (package_interface.odin) makes a cached package's named
// types exist; this payload makes their declarations exist too, so the
// signature/const/global passes can skip real sema work instead of only
// recreating types.
//
// It is a trailing section of the same blob, so old readers skip it and a
// package whose declarations cannot be represented simply omits them (the
// checker then re-checks those declarations normally).
//
// Same rules as the rest of the format: deterministic order, bound-checked
// reads, no raw table IDs (type references go through Ref: builtin ID or
// canonical key).

package types

// Interface_Local mirrors checked.Local for the signature part of a procedure.
Interface_Local :: struct {
	name:    string,
	type:    ID,
	any_int: bool,
	is_ref:  bool,
}

// Interface_Return mirrors checked.Return_Info (the AST default expression is
// re-linked from the retained AST by the checker).
Interface_Return :: struct {
	type:  ID,
	name:  string,
	local: int,
}

// Interface_Default is one captured default argument value: a constant
// (relocated through the usual type references), a nil literal (typed by the
// parameter at the call site) or #caller_location (filled from the call site).
Interface_Default :: struct {
	has:           bool,
	is_nil:        bool,
	is_caller_loc: bool,
	// A call-site expression over the caller's context ("a.b" chain).
	is_context:    bool,
	context_path:  string,
	value:         Interface_Const_Value,
}

// Interface_Proc is one package procedure's checked signature. Body state is
// not part of it: the interface covers the front end, and the checker never
// re-checks an interface-provided body in check mode.
// Interface_Asm_Map mirrors checked.Asm_Map for asm procedure constraints.
Interface_Asm_Map :: struct {
	name:       string,
	reg:        string,
	pair:       string,
	is_scratch: bool,
}

Interface_Proc :: struct {
	name:               string,
	is_variadic:        bool,
	is_foreign:         bool,
	is_never:           bool,
	optional_ok:        bool,
	is_stub:            bool,
	is_builtin_wrapper: bool,
	is_init:            bool,
	is_fini:            bool,
	is_asm:             bool,
	no_bounds_check:    bool,
	has_context:        bool,
	context_local:      int,
	variadic_index:     int,
	variadic_elem:      ID,
	return_type:        ID,
	param_count:        int,
	body_local_base:    int,
	deferred_kind:      u8,
	deferred_name:      string,
	foreign_link_name:  string,
	asm_body:           string,
	asm_ins:            []Interface_Asm_Map,
	asm_outs:           []Interface_Asm_Map,
	asm_clobbers:       []string,
	locals:             []Interface_Local,
	returns:            []Interface_Return,
	// Evaluated default arguments, parallel to the parameter list. An entry
	// with has=false is a parameter without a default (or one the interface
	// could not carry; such packages are not skippable).
	defaults:           []Interface_Default,
}

// Interface_Const_Value mirrors sema.Const_Value.
Interface_Const_Value :: struct {
	type:         ID,
	int_value:    u64,
	int_hi:       u64,
	int_wide:     bool,
	bool_value:   bool,
	float_value:  f64,
	imag_value:   f64,
	j_value:      f64,
	k_value:      f64,
	string_bytes: []u8,
	bytes:        []u8,
}

// Interface_Const is one resolved top-level constant.
Interface_Const :: struct {
	name:  string,
	value: Interface_Const_Value,
}

// Interface_Global is one package global whose initialization can be replayed
// from the stored values (no runtime init descriptors).
Interface_Global :: struct {
	name:              string,
	type:              ID,
	int_value:         u64,
	float_value:       f64,
	imag_value:        f64,
	bool_value:        bool,
	string_bytes:      []u8,
	aggregate_bytes:   []u8,
	zero_initialized:  bool,
	is_const:          bool,
	is_thread_local:   bool,
	is_foreign:        bool,
	foreign_link_name: string,
	// The constant value of the initializer when the normal pass recorded one
	// (const_env.global_consts), so constant folding of other declarations
	// sees the same value.
	has_const_value: bool,
	const_value:     Interface_Const_Value,
}

// Interface_Group is one procedure group: its name, wrapper flag and the
// flattened names of its members. A group with template members is not
// captured (the template AST is not part of the interface).
Interface_Group_Member :: struct {
	// A template member is stored by name: the importer re-links it when the
	// template exists locally, or attaches the stored specializations.
	is_template: bool,
	name:        string,
}

Interface_Group :: struct {
	name:               string,
	is_builtin_wrapper: bool,
	// The group had template members that were not re-linked; every member
	// must match exactly (a coercion could otherwise pick a different
	// overload than inference would).
	strict:             bool,
	members:            []Interface_Group_Member,
}

// Interface_Shape is one anon_struct_shapes entry: the shape key is
// canonical (field types are canonical keys, not local IDs) and id is the
// struct it interned.
Interface_Shape :: struct {
	key: string,
	id:  ID,
}

Interface_Int_Entry :: struct {
	name:  string,
	value: int,
}

// Interface_Inst is one stored generic specialization: its canonical
// instantiation key (src/types/key.odin), the template it belongs to and the
// checked signature of the specialization. The key is the record's identity;
// the template name lets an importer attach the specialization to the right
// call name when the template AST is absent.
Interface_Inst :: struct {
	key:      string,
	template: string,
	signature: Interface_Proc,
}

// Interface_Decls is the declaration section of one package interface.
// Strings and byte slices alias the input buffer on import; the caller copies
// what must outlive it. Containers are owned and freed by
// interface_decls_destroy.
Interface_Decls :: struct {
	procs:             [dynamic]Interface_Proc,
	globals:           [dynamic]Interface_Global,
	consts:            [dynamic]Interface_Const,
	shapes:            [dynamic]Interface_Shape,
	const_array_lens:  [dynamic]Interface_Int_Entry,
	global_array_lens: [dynamic]Interface_Int_Entry,
	insts:             [dynamic]Interface_Inst,
	groups:            [dynamic]Interface_Group,
}

// IFACE_SECTION_DECLS is the trailing-section id of the declaration payload.
IFACE_SECTION_DECLS :: u16(1)

// interface_decls_destroy frees the containers the reader allocated. Strings
// and byte payloads alias the interface buffer and are not freed.
interface_decls_destroy :: proc(d: ^Interface_Decls) {
	for &p in d.procs {
		delete(p.locals)
		delete(p.returns)
		delete(p.defaults)
	}
	delete(d.procs)
	delete(d.globals)
	delete(d.consts)
	delete(d.shapes)
	delete(d.const_array_lens)
	delete(d.global_array_lens)
	for &inst in d.insts {
		delete(inst.signature.locals)
		delete(inst.signature.returns)
		delete(inst.signature.defaults)
	}
	delete(d.insts)
	for &g in d.groups {
		delete(g.members)
	}
	delete(d.groups)
	d^ = {}
}

// ---------------------------------------------------------------------------
// Writer helpers
// ---------------------------------------------------------------------------

@(private)
ew_bytes :: proc(w: ^[dynamic]u8, b: []u8) {
	ew_u32(w, u32(len(b)))
	for v in b {
		ew_u8(w, v)
	}
}

@(private)
er_bytes :: proc(r: ^Export_Reader) -> []u8 {
	n := er_count(r)
	if r.err != .None {
		return nil
	}
	if n > len(r.data) - r.pos {
		r.err = .Truncated
		return nil
	}
	out := r.data[r.pos:r.pos + n]
	r.pos += n
	return out
}

@(private)
ew_f64 :: proc(w: ^[dynamic]u8, v: f64) {
	ew_u64(w, transmute(u64)v)
}

@(private)
er_f64 :: proc(r: ^Export_Reader) -> f64 {
	return transmute(f64)er_u64(r)
}

@(private)
iw_const_value :: proc(w: ^[dynamic]u8, t: ^Table, v: Interface_Const_Value, memo: ^Key_Memo) {
	ew_ref(w, t, v.type, memo)
	ew_u64(w, v.int_value)
	ew_u64(w, v.int_hi)
	ew_bool(w, v.int_wide)
	ew_bool(w, v.bool_value)
	ew_f64(w, v.float_value)
	ew_f64(w, v.imag_value)
	ew_f64(w, v.j_value)
	ew_f64(w, v.k_value)
	ew_bytes(w, v.string_bytes)
	ew_bytes(w, v.bytes)
}

@(private)
ir_const_value :: proc(ii: ^Interface_Import, r: ^Export_Reader) -> Interface_Const_Value {
	v: Interface_Const_Value
	ref := er_ref(r)
	if r.err != .None {
		return v
	}
	v.type = resolve_ref(ii, ref)
	v.int_value = er_u64(r)
	v.int_hi = er_u64(r)
	v.int_wide = er_bool(r)
	v.bool_value = er_bool(r)
	v.float_value = er_f64(r)
	v.imag_value = er_f64(r)
	v.j_value = er_f64(r)
	v.k_value = er_f64(r)
	v.string_bytes = er_bytes(r)
	v.bytes = er_bytes(r)
	return v
}

// ---------------------------------------------------------------------------
// Section write / read
// ---------------------------------------------------------------------------

@(private)
iw_proc :: proc(w: ^[dynamic]u8, t: ^Table, p: ^Interface_Proc, memo: ^Key_Memo) {
	ew_string(w, p.name)
	ew_bool(w, p.is_variadic)
	ew_bool(w, p.is_foreign)
	ew_bool(w, p.is_never)
	ew_bool(w, p.optional_ok)
	ew_bool(w, p.is_stub)
	ew_bool(w, p.is_builtin_wrapper)
	ew_bool(w, p.is_init)
	ew_bool(w, p.is_fini)
	ew_bool(w, p.is_asm)
	ew_bool(w, p.no_bounds_check)
	ew_bool(w, p.has_context)
	ew_int(w, p.context_local)
	ew_int(w, p.variadic_index)
	ew_ref(w, t, p.variadic_elem, memo)
	ew_ref(w, t, p.return_type, memo)
	ew_int(w, p.param_count)
	ew_int(w, p.body_local_base)
	ew_u8(w, p.deferred_kind)
	ew_string(w, p.deferred_name)
	ew_string(w, p.foreign_link_name)
	ew_string(w, p.asm_body)
	ew_u32(w, u32(len(p.asm_ins)))
	for am in p.asm_ins {
		ew_string(w, am.name)
		ew_string(w, am.reg)
		ew_string(w, am.pair)
		ew_bool(w, am.is_scratch)
	}
	ew_u32(w, u32(len(p.asm_outs)))
	for am in p.asm_outs {
		ew_string(w, am.name)
		ew_string(w, am.reg)
		ew_string(w, am.pair)
		ew_bool(w, am.is_scratch)
	}
	ew_u32(w, u32(len(p.asm_clobbers)))
	for c in p.asm_clobbers {
		ew_string(w, c)
	}
	ew_u32(w, u32(len(p.locals)))
	for l in p.locals {
		ew_string(w, l.name)
		ew_ref(w, t, l.type, memo)
		ew_bool(w, l.any_int)
		ew_bool(w, l.is_ref)
	}
	ew_u32(w, u32(len(p.returns)))
	for ret in p.returns {
		ew_ref(w, t, ret.type, memo)
		ew_string(w, ret.name)
		ew_int(w, ret.local)
	}
	ew_u32(w, u32(len(p.defaults)))
	for d in p.defaults {
		ew_bool(w, d.has)
		ew_bool(w, d.is_nil)
		ew_bool(w, d.is_caller_loc)
		ew_bool(w, d.is_context)
		if d.is_context {
			ew_string(w, d.context_path)
		}
		if d.has && !d.is_nil && !d.is_caller_loc && !d.is_context {
			iw_const_value(w, t, d.value, memo)
		}
	}
}

@(private)
ir_proc :: proc(ii: ^Interface_Import, r: ^Export_Reader) -> (p: Interface_Proc, ok: bool) {
	fail :: proc(ii: ^Interface_Import, r: ^Export_Reader) -> bool {
		return ii.err != .None || r.err != .None
	}
	p.name = er_string(r)
	p.is_variadic = er_bool(r)
	p.is_foreign = er_bool(r)
	p.is_never = er_bool(r)
	p.optional_ok = er_bool(r)
	p.is_stub = er_bool(r)
	p.is_builtin_wrapper = er_bool(r)
	p.is_init = er_bool(r)
	p.is_fini = er_bool(r)
	p.is_asm = er_bool(r)
	p.no_bounds_check = er_bool(r)
	p.has_context = er_bool(r)
	p.context_local = er_int(r)
	p.variadic_index = er_int(r)
	va := er_ref(r)
	rt := er_ref(r)
	p.param_count = er_int(r)
	p.body_local_base = er_int(r)
	p.deferred_kind = er_u8(r)
	p.deferred_name = er_string(r)
	p.foreign_link_name = er_string(r)
	p.asm_body = er_string(r)
	n_asm_ins := er_count(r)
	asm_ins := make([]Interface_Asm_Map, n_asm_ins) if !fail(ii, r) else nil
	for _, i in asm_ins {
		if fail(ii, r) { break }
		asm_ins[i].name = er_string(r)
		asm_ins[i].reg = er_string(r)
		asm_ins[i].pair = er_string(r)
		asm_ins[i].is_scratch = er_bool(r)
	}
	n_asm_outs := er_count(r)
	asm_outs := make([]Interface_Asm_Map, n_asm_outs) if !fail(ii, r) else nil
	for _, i in asm_outs {
		if fail(ii, r) { break }
		asm_outs[i].name = er_string(r)
		asm_outs[i].reg = er_string(r)
		asm_outs[i].pair = er_string(r)
		asm_outs[i].is_scratch = er_bool(r)
	}
	n_asm_clobbers := er_count(r)
	asm_clobbers := make([]string, n_asm_clobbers) if !fail(ii, r) else nil
	for _, i in asm_clobbers {
		if fail(ii, r) { break }
		asm_clobbers[i] = er_string(r)
	}
	n_locals := er_count(r)
	locals := make([]Interface_Local, n_locals) if !fail(ii, r) else nil
	for _, i in locals {
		if fail(ii, r) { break }
		locals[i].name = er_string(r)
		lref := er_ref(r)
		locals[i].type = resolve_ref(ii, lref)
		locals[i].any_int = er_bool(r)
		locals[i].is_ref = er_bool(r)
	}
	n_returns := er_count(r)
	returns := make([]Interface_Return, n_returns) if !fail(ii, r) else nil
	for _, i in returns {
		if fail(ii, r) { break }
		rref := er_ref(r)
		returns[i].type = resolve_ref(ii, rref)
		returns[i].name = er_string(r)
		returns[i].local = er_int(r)
	}
	n_defaults := er_count(r)
	defaults := make([]Interface_Default, n_defaults) if !fail(ii, r) else nil
	for _, i in defaults {
		if fail(ii, r) { break }
		defaults[i].has = er_bool(r)
		defaults[i].is_nil = er_bool(r)
		defaults[i].is_caller_loc = er_bool(r)
		defaults[i].is_context = er_bool(r)
		if defaults[i].is_context {
			defaults[i].context_path = er_string(r)
		}
		if defaults[i].has && !defaults[i].is_nil && !defaults[i].is_caller_loc && !defaults[i].is_context {
			defaults[i].value = ir_const_value(ii, r)
		}
	}
	if fail(ii, r) {
		delete(locals)
		delete(returns)
		delete(defaults)
		delete(asm_ins)
		delete(asm_outs)
		delete(asm_clobbers)
		return p, false
	}
	p.defaults = defaults
	p.variadic_elem = resolve_ref(ii, va)
	p.return_type = resolve_ref(ii, rt)
	if fail(ii, r) {
		delete(locals)
		delete(returns)
		delete(asm_ins)
		delete(asm_outs)
		delete(asm_clobbers)
		return p, false
	}
	p.locals = locals
	p.returns = returns
	p.asm_ins = asm_ins
	p.asm_outs = asm_outs
	p.asm_clobbers = asm_clobbers
	return p, true
}

// interface_decls_write appends the declaration section (header + payload).
@(private)
interface_decls_write :: proc(w: ^[dynamic]u8, t: ^Table, d: ^Interface_Decls, memo: ^Key_Memo) {
	section: [dynamic]u8
	defer delete(section)
	ew_u32(&section, u32(len(d.procs)))
	for &p in d.procs {
		iw_proc(&section, t, &p, memo)
	}
	ew_u32(&section, u32(len(d.globals)))
	for &g in d.globals {
		ew_string(&section, g.name)
		ew_ref(&section, t, g.type, memo)
		ew_u64(&section, g.int_value)
		ew_f64(&section, g.float_value)
		ew_f64(&section, g.imag_value)
		ew_bool(&section, g.bool_value)
		ew_bytes(&section, g.string_bytes)
		ew_bytes(&section, g.aggregate_bytes)
		ew_bool(&section, g.zero_initialized)
		ew_bool(&section, g.is_const)
		ew_bool(&section, g.is_thread_local)
		ew_bool(&section, g.is_foreign)
		ew_string(&section, g.foreign_link_name)
		ew_bool(&section, g.has_const_value)
		if g.has_const_value {
			iw_const_value(&section, t, g.const_value, memo)
		}
	}
	ew_u32(&section, u32(len(d.consts)))
	for &cd in d.consts {
		ew_string(&section, cd.name)
		iw_const_value(&section, t, cd.value, memo)
	}
	ew_u32(&section, u32(len(d.shapes)))
	for s in d.shapes {
		ew_string(&section, s.key)
		ew_ref(&section, t, s.id, memo)
	}
	ew_u32(&section, u32(len(d.const_array_lens)))
	for e in d.const_array_lens {
		ew_string(&section, e.name)
		ew_int(&section, e.value)
	}
	ew_u32(&section, u32(len(d.global_array_lens)))
	for e in d.global_array_lens {
		ew_string(&section, e.name)
		ew_int(&section, e.value)
	}
	// Stored generic specializations last: they are the newest payload and a
	// reader of an older interface simply never reaches them.
	ew_u32(&section, u32(len(d.insts)))
	for &inst in d.insts {
		ew_string(&section, inst.key)
		ew_string(&section, inst.template)
		iw_proc(&section, t, &inst.signature, memo)
	}
	ew_u32(&section, u32(len(d.groups)))
	for &g in d.groups {
		ew_string(&section, g.name)
		ew_bool(&section, g.is_builtin_wrapper)
		ew_bool(&section, g.strict)
		ew_u32(&section, u32(len(g.members)))
		for m in g.members {
			ew_bool(&section, m.is_template)
			ew_string(&section, m.name)
		}
	}

	ew_u16(w, IFACE_SECTION_DECLS)
	ew_u32(w, u32(len(section)))
	for b in section {
		append(w, b)
	}
}

// interface_decls_read parses one declaration section. All type references
// resolve against ii (the interface being imported) so records inside the
// section may reference each other and the target table.
@(private)
interface_decls_read :: proc(ii: ^Interface_Import, r: ^Export_Reader, length: int) -> (d: Interface_Decls, ok: bool) {
	if length < 0 || length > len(r.data) - r.pos {
		r.err = .Truncated
		return d, false
	}
	sub: Export_Reader
	sub.data = r.data[r.pos:r.pos + length]
	r.pos += length
	sr := &sub
	fail :: proc(ii: ^Interface_Import, sr: ^Export_Reader) -> bool {
		return ii.err != .None || sr.err != .None
	}

	n_procs := er_count(sr)
	for _ in 0 ..< n_procs {
		if fail(ii, sr) { break }
		p, p_ok := ir_proc(ii, sr)
		if !p_ok {
			break
		}
		append(&d.procs, p)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_globals := er_count(sr)
	for _ in 0 ..< n_globals {
		if fail(ii, sr) { break }
		g: Interface_Global
		g.name = er_string(sr)
		tref := er_ref(sr)
		g.type = resolve_ref(ii, tref)
		g.int_value = er_u64(sr)
		g.float_value = er_f64(sr)
		g.imag_value = er_f64(sr)
		g.bool_value = er_bool(sr)
		g.string_bytes = er_bytes(sr)
		g.aggregate_bytes = er_bytes(sr)
		g.zero_initialized = er_bool(sr)
		g.is_const = er_bool(sr)
		g.is_thread_local = er_bool(sr)
		g.is_foreign = er_bool(sr)
		g.foreign_link_name = er_string(sr)
		g.has_const_value = er_bool(sr)
		if g.has_const_value {
			g.const_value = ir_const_value(ii, sr)
		}
		if fail(ii, sr) { break }
		append(&d.globals, g)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_consts := er_count(sr)
	for _ in 0 ..< n_consts {
		if fail(ii, sr) { break }
		cd: Interface_Const
		cd.name = er_string(sr)
		cd.value = ir_const_value(ii, sr)
		if fail(ii, sr) { break }
		append(&d.consts, cd)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_shapes := er_count(sr)
	for _ in 0 ..< n_shapes {
		if fail(ii, sr) { break }
		shape: Interface_Shape
		shape.key = er_string(sr)
		sref := er_ref(sr)
		shape.id = resolve_ref(ii, sref)
		if fail(ii, sr) { break }
		append(&d.shapes, shape)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_cal := er_count(sr)
	for _ in 0 ..< n_cal {
		if fail(ii, sr) { break }
		e: Interface_Int_Entry
		e.name = er_string(sr)
		e.value = er_int(sr)
		if fail(ii, sr) { break }
		append(&d.const_array_lens, e)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_gal := er_count(sr)
	for _ in 0 ..< n_gal {
		if fail(ii, sr) { break }
		e: Interface_Int_Entry
		e.name = er_string(sr)
		e.value = er_int(sr)
		if fail(ii, sr) { break }
		append(&d.global_array_lens, e)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_insts := er_count(sr)
	for _ in 0 ..< n_insts {
		if fail(ii, sr) { break }
		inst: Interface_Inst
		inst.key = er_string(sr)
		inst.template = er_string(sr)
		inst.signature, _ = ir_proc(ii, sr)
		if fail(ii, sr) { break }
		append(&d.insts, inst)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_groups := er_count(sr)
	for _ in 0 ..< n_groups {
		if fail(ii, sr) { break }
		g: Interface_Group
		g.name = er_string(sr)
		g.is_builtin_wrapper = er_bool(sr)
		g.strict = er_bool(sr)
		n_members := er_count(sr)
		members := make([]Interface_Group_Member, n_members) if !fail(ii, sr) else nil
		for _, i in members {
			if fail(ii, sr) { break }
			members[i].is_template = er_bool(sr)
			members[i].name = er_string(sr)
		}
		if fail(ii, sr) {
			delete(members)
			break
		}
		g.members = members
		append(&d.groups, g)
	}
	if fail(ii, sr) {
		return d, false
	}
	return d, true
}
