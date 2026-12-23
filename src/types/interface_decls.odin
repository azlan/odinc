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

import "core:strings"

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
	// An empty set literal default (`{}`): replayed as a zero literal of the
	// parameter type when that type is an integer, enum or bit set.
	is_zero:       bool,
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
	is_export:          bool,
	export_name:        string,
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

// Interface_Const_Alias is a top-level constant that names a procedure (or
// template) and therefore has no value of its own: the AST path re-checks its
// expression, which an importer without the AST cannot do. The target is the
// flattened name the declaration's expression names.
Interface_Const_Alias :: struct {
	name:   string,
	target: string,
}

// Interface_Global_Init mirrors checked.Global_Init with portable targets:
// globals and procedures are named, never indexed. A slice whose target is a
// compiler-created backing array carries that array inline (its data and
// nested descriptors) instead of naming it.
Interface_Global_Init :: struct {
	kind:          u8,
	offset:        int,
	bytes:         []u8,
	target_name:   string,
	target_offset: int,
	length:        int,
	has_backing:   bool,
	// For a synthetic target this is the canonical key of its type (the
	// importer recreates the global from the inline data); empty for a slice
	// backing array, whose type follows the initialized global.
	backing_type_key: string,
	backing_bytes:    []u8,
	backing_inits:    []Interface_Global_Init,
}

// Interface_Global is one package global whose initialization can be replayed
// from the stored values (data bytes plus runtime init descriptors).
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
	// @(rodata): the global's storage is in the read-only image and its
	// initialization is emitted statically (docs/emit_replay.md). The AST
	// shell of a skipped package carries no attributes, so this must travel
	// with the payload or the pruned program places the global in .data and
	// initializes it at runtime instead.
	is_rodata:         bool,
	is_foreign:        bool,
	foreign_link_name: string,
	is_export:         bool,
	export_name:       string,
	// `@(align=N)` on the declaration: 0 = the type's natural alignment.
	align:             int,
	// The constant value of the initializer when the normal pass recorded one
	// (const_env.global_consts), so constant folding of other declarations
	// sees the same value.
	has_const_value: bool,
	const_value:     Interface_Const_Value,
	// Runtime initialization work (nested strings, pointers, slices).
	inits:           []Interface_Global_Init,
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

// Interface_Generic_Template is one generic struct/union template's identity:
// the template AST is not carried, only the ordered polymorphic parameter
// names needed to map explicit type arguments to bounds.
Interface_Generic_Template :: struct {
	name:       string,
	is_union:   bool,
	poly_names: []string,
}

// Interface_Generic_Inst is one generic struct/union specialization, keyed by
// its canonical instantiation key. id references the already recorded type.
Interface_Generic_Inst :: struct {
	key:      string,
	// The template the specialization belongs to (for per-package filtering).
	template: string,
	id:       ID,
}

// Interface_Pat_Kind is what one declared parameter of a generic procedure
// template binds when a call is matched against its stored specializations.
Interface_Pat_Kind :: enum u8 {
	// An ordinary parameter: the argument type is matched against the
	// parameter's type pattern.
	Runtime,
	// `$T: typeid`: the argument is a type, bound to the poly parameter and
	// consumed at the call site.
	Type,
}

// Pat_Kind is one node of a parameter/return type pattern.
Pat_Kind :: enum u8 {
	Poly,         // a poly parameter; `child` is its constraint pattern
	Ref,          // a concrete type (`ref`)
	Pointer,
	Multi_Pointer,
	Slice,
	Dynamic,
	Array,        // fixed length `len`
	Map,
	Bit_Set,
	Simd,         // `len` lanes
}

// Pat_Node is one node of a type pattern. Children are encoded as an index
// into the owning node list plus one (0 = none).
Pat_Node :: struct {
	kind:   Pat_Kind,
	poly:   u16,
	child:  u32,
	child2: u32,
	len:    i32,
	// Ref: the concrete type, resolved to a local ID on import.
	ref:    ID,
}

// Interface_Pat_Param is one parameter of a generic procedure template.
Interface_Pat_Param :: struct {
	kind: Interface_Pat_Kind,
	// Type: index into the template's poly_names of the bound parameter.
	poly: u16,
	name: string,
	// Runtime: root of the parameter's type pattern (0 = no pattern).
	root:        u32,
	has_default: bool,
}

// Interface_Proc_Template is a generic procedure template's signature
// template: poly names, one type pattern per parameter and return, and the
// replayed default of every parameter. A pruned importer matches a call's
// argument types against it to infer the poly bounds, and for a builtin
// wrapper it can synthesize the missing specialization from it (the backend
// lowers those from name and signature, never from a body).
Interface_Proc_Template :: struct {
	name:               string,
	ordinal:            u32,
	poly_names:         []string,
	params:             []Interface_Pat_Param,
	returns:            []u32,
	defaults:           []Interface_Default,
	nodes:              []Pat_Node,
	is_variadic:        bool,
	variadic_index:     i32,
	is_builtin_wrapper: bool,
	contextless:        bool,
	optional_ok:        bool,
}

// Interface_Decls is the declaration section of one package interface.
// Strings and byte slices alias the input buffer on import; the caller copies
// what must outlive it. Containers are owned and freed by
// interface_decls_destroy.
Interface_Decls :: struct {
	procs:             [dynamic]Interface_Proc,
	globals:           [dynamic]Interface_Global,
	consts:            [dynamic]Interface_Const,
	const_aliases:     [dynamic]Interface_Const_Alias,
	shapes:            [dynamic]Interface_Shape,
	const_array_lens:  [dynamic]Interface_Int_Entry,
	global_array_lens: [dynamic]Interface_Int_Entry,
	insts:             [dynamic]Interface_Inst,
	groups:            [dynamic]Interface_Group,
	generic_templates: [dynamic]Interface_Generic_Template,
	generic_insts:     [dynamic]Interface_Generic_Inst,
	proc_templates:    [dynamic]Interface_Proc_Template,
	// Type roots the payload references that no serialized field names by id
	// (e.g. the inline type key of a synthetic global-init target). Filled by
	// the capture, consumed by interface_decls_type_roots, never serialized.
	type_roots:        [dynamic]ID,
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
	for &g in d.globals {
		for &it in g.inits {
			interface_global_init_destroy(&it)
		}
		delete(g.inits)
	}
	delete(d.globals)
	delete(d.consts)
	delete(d.const_aliases)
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
	for &gt in d.generic_templates {
		delete(gt.poly_names)
	}
	delete(d.generic_templates)
	delete(d.generic_insts)
	for &pt in d.proc_templates {
		delete(pt.poly_names)
		for &pp in pt.params {
			delete(pp.name)
		}
		delete(pt.params)
		delete(pt.returns)
		delete(pt.defaults)
		delete(pt.nodes)
	}
	delete(d.proc_templates)
	delete(d.type_roots)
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
iw_global_init :: proc(w: ^[dynamic]u8, it: Interface_Global_Init) {
	ew_u8(w, it.kind)
	ew_int(w, it.offset)
	ew_bytes(w, it.bytes)
	ew_string(w, it.target_name)
	ew_int(w, it.target_offset)
	ew_int(w, it.length)
	ew_bool(w, it.has_backing)
	if it.has_backing {
		ew_string(w, it.backing_type_key)
		ew_bytes(w, it.backing_bytes)
		ew_u32(w, u32(len(it.backing_inits)))
		for &n in it.backing_inits {
			iw_global_init(w, n)
		}
	}
}

@(private)
ir_global_init :: proc(r: ^Export_Reader) -> Interface_Global_Init {
	it: Interface_Global_Init
	it.kind = er_u8(r)
	it.offset = er_int(r)
	it.bytes = er_bytes(r)
	it.target_name = er_string(r)
	it.target_offset = er_int(r)
	it.length = er_int(r)
	it.has_backing = er_bool(r)
	if it.has_backing && r.err == .None {
		it.backing_type_key = er_string(r)
		it.backing_bytes = er_bytes(r)
		n := er_count(r)
		if r.err == .None {
			it.backing_inits = make([]Interface_Global_Init, n)
			for _, i in it.backing_inits {
				if r.err != .None {
					break
				}
				it.backing_inits[i] = ir_global_init(r)
			}
		}
	}
	return it
}

// interface_global_init_destroy frees the containers of one descriptor tree
// (byte payloads alias the interface buffer and are not freed).
interface_global_init_destroy :: proc(it: ^Interface_Global_Init) {
	for &n in it.backing_inits {
		interface_global_init_destroy(&n)
	}
	delete(it.backing_inits)
	if it.backing_type_key != "" {
		delete(it.backing_type_key)
	}
	it^ = {}
}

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
	ew_bool(w, p.is_export)
	ew_string(w, p.export_name)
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
		iw_default(w, t, d, memo)
	}
}

// iw_default writes one replayed default argument; ir_default reads it.
@(private)
ir_default :: proc(ii: ^Interface_Import, r: ^Export_Reader) -> Interface_Default {
	d: Interface_Default
	d.has = er_bool(r)
	d.is_nil = er_bool(r)
	d.is_caller_loc = er_bool(r)
	d.is_context = er_bool(r)
	if d.is_context {
		d.context_path = er_string(r)
	}
	d.is_zero = er_bool(r)
	if d.has && !d.is_nil && !d.is_caller_loc && !d.is_context && !d.is_zero {
		d.value = ir_const_value(ii, r)
	}
	return d
}

@(private)
iw_default :: proc(w: ^[dynamic]u8, t: ^Table, d: Interface_Default, memo: ^Key_Memo) {
	ew_bool(w, d.has)
	ew_bool(w, d.is_nil)
	ew_bool(w, d.is_caller_loc)
	ew_bool(w, d.is_context)
	if d.is_context {
		ew_string(w, d.context_path)
	}
	ew_bool(w, d.is_zero)
	if d.has && !d.is_nil && !d.is_caller_loc && !d.is_context && !d.is_zero {
		iw_const_value(w, t, d.value, memo)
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
	p.is_export = er_bool(r)
	p.export_name = er_string(r)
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
		defaults[i] = ir_default(ii, r)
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
		ew_bool(&section, g.is_rodata)
		ew_bool(&section, g.is_foreign)
		ew_string(&section, g.foreign_link_name)
		ew_bool(&section, g.is_export)
		ew_string(&section, g.export_name)
		ew_int(&section, g.align)
		ew_bool(&section, g.has_const_value)
		if g.has_const_value {
			iw_const_value(&section, t, g.const_value, memo)
		}
		ew_u32(&section, u32(len(g.inits)))
		for &it in g.inits {
			iw_global_init(&section, it)
		}
	}
	ew_u32(&section, u32(len(d.consts)))
	for &cd in d.consts {
		ew_string(&section, cd.name)
		iw_const_value(&section, t, cd.value, memo)
	}
	ew_u32(&section, u32(len(d.const_aliases)))
	for &ca in d.const_aliases {
		ew_string(&section, ca.name)
		ew_string(&section, ca.target)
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
	ew_u32(&section, u32(len(d.generic_templates)))
	for &gt in d.generic_templates {
		ew_string(&section, gt.name)
		ew_bool(&section, gt.is_union)
		ew_u32(&section, u32(len(gt.poly_names)))
		for pn in gt.poly_names {
			ew_string(&section, pn)
		}
	}
	ew_u32(&section, u32(len(d.generic_insts)))
	for &ginst in d.generic_insts {
		ew_string(&section, ginst.key)
		ew_string(&section, ginst.template)
		ew_ref(&section, t, ginst.id, memo)
	}
	ew_u32(&section, u32(len(d.proc_templates)))
	for &pt in d.proc_templates {
		ew_string(&section, pt.name)
		ew_u32(&section, pt.ordinal)
		ew_bool(&section, pt.is_variadic)
		ew_int(&section, int(pt.variadic_index))
		ew_bool(&section, pt.is_builtin_wrapper)
		ew_bool(&section, pt.contextless)
		ew_bool(&section, pt.optional_ok)
		ew_u32(&section, u32(len(pt.poly_names)))
		for pn in pt.poly_names {
			ew_string(&section, pn)
		}
		ew_u32(&section, u32(len(pt.params)))
		for pp in pt.params {
			ew_u8(&section, u8(pp.kind))
			ew_u16(&section, pp.poly)
			ew_string(&section, pp.name)
			ew_u32(&section, pp.root)
			ew_bool(&section, pp.has_default)
		}
		ew_u32(&section, u32(len(pt.returns)))
		for r in pt.returns {
			ew_u32(&section, r)
		}
		ew_u32(&section, u32(len(pt.defaults)))
		for df in pt.defaults {
			iw_default(&section, t, df, memo)
		}
		ew_u32(&section, u32(len(pt.nodes)))
		for nd in pt.nodes {
			ew_u8(&section, u8(nd.kind))
			ew_u16(&section, nd.poly)
			ew_u32(&section, nd.child)
			ew_u32(&section, nd.child2)
			ew_int(&section, int(nd.len))
			ew_ref(&section, t, nd.ref, memo)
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
	reserve(&d.procs, n_procs)
	for _ in 0 ..< n_procs {
		if fail(ii, sr) { break }
		p, p_ok := ir_proc(ii, sr)
		if !p_ok {
			break
		}
		append_fast(&d.procs, p)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_globals := er_count(sr)
	reserve(&d.globals, n_globals)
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
		g.is_rodata = er_bool(sr)
		g.is_foreign = er_bool(sr)
		g.foreign_link_name = er_string(sr)
		g.is_export = er_bool(sr)
		g.export_name = er_string(sr)
		g.align = er_int(sr)
		g.has_const_value = er_bool(sr)
		if g.has_const_value {
			g.const_value = ir_const_value(ii, sr)
		}
		n_inits := er_count(sr)
		if !fail(ii, sr) {
			g.inits = make([]Interface_Global_Init, n_inits)
			for _, i in g.inits {
				if fail(ii, sr) { break }
				g.inits[i] = ir_global_init(sr)
			}
		}
		if fail(ii, sr) {
			for &it in g.inits {
				interface_global_init_destroy(&it)
			}
			delete(g.inits)
			break
		}
		append_fast(&d.globals, g)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_consts := er_count(sr)
	reserve(&d.consts, n_consts)
	for _ in 0 ..< n_consts {
		if fail(ii, sr) { break }
		cd: Interface_Const
		cd.name = er_string(sr)
		cd.value = ir_const_value(ii, sr)
		if fail(ii, sr) { break }
		append_fast(&d.consts, cd)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_aliases := er_count(sr)
	reserve(&d.const_aliases, n_aliases)
	for _ in 0 ..< n_aliases {
		if fail(ii, sr) { break }
		ca: Interface_Const_Alias
		ca.name = er_string(sr)
		ca.target = er_string(sr)
		if fail(ii, sr) { break }
		append_fast(&d.const_aliases, ca)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_shapes := er_count(sr)
	reserve(&d.shapes, n_shapes)
	for _ in 0 ..< n_shapes {
		if fail(ii, sr) { break }
		shape: Interface_Shape
		shape.key = er_string(sr)
		sref := er_ref(sr)
		shape.id = resolve_ref(ii, sref)
		if fail(ii, sr) { break }
		append_fast(&d.shapes, shape)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_cal := er_count(sr)
	reserve(&d.const_array_lens, n_cal)
	for _ in 0 ..< n_cal {
		if fail(ii, sr) { break }
		e: Interface_Int_Entry
		e.name = er_string(sr)
		e.value = er_int(sr)
		if fail(ii, sr) { break }
		append_fast(&d.const_array_lens, e)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_gal := er_count(sr)
	reserve(&d.global_array_lens, n_gal)
	for _ in 0 ..< n_gal {
		if fail(ii, sr) { break }
		e: Interface_Int_Entry
		e.name = er_string(sr)
		e.value = er_int(sr)
		if fail(ii, sr) { break }
		append_fast(&d.global_array_lens, e)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_insts := er_count(sr)
	reserve(&d.insts, n_insts)
	for _ in 0 ..< n_insts {
		if fail(ii, sr) { break }
		inst: Interface_Inst
		inst.key = er_string(sr)
		inst.template = er_string(sr)
		inst.signature, _ = ir_proc(ii, sr)
		if fail(ii, sr) { break }
		append_fast(&d.insts, inst)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_groups := er_count(sr)
	reserve(&d.groups, n_groups)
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
		append_fast(&d.groups, g)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_gtemplates := er_count(sr)
	reserve(&d.generic_templates, n_gtemplates)
	for _ in 0 ..< n_gtemplates {
		if fail(ii, sr) { break }
		gt: Interface_Generic_Template
		gt.name = er_string(sr)
		gt.is_union = er_bool(sr)
		n_poly := er_count(sr)
		poly := make([]string, n_poly) if !fail(ii, sr) else nil
		for _, i in poly {
			if fail(ii, sr) { break }
			poly[i] = er_string(sr)
		}
		if fail(ii, sr) {
			delete(poly)
			break
		}
		gt.poly_names = poly
		append_fast(&d.generic_templates, gt)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_ginsts := er_count(sr)
	reserve(&d.generic_insts, n_ginsts)
	for _ in 0 ..< n_ginsts {
		if fail(ii, sr) { break }
		ginst: Interface_Generic_Inst
		ginst.key = er_string(sr)
		ginst.template = er_string(sr)
		idref := er_ref(sr)
		ginst.id = resolve_ref(ii, idref)
		if fail(ii, sr) { break }
		append_fast(&d.generic_insts, ginst)
	}
	if fail(ii, sr) {
		return d, false
	}
	n_ptemplates := er_count(sr)
	reserve(&d.proc_templates, n_ptemplates)
	for _ in 0 ..< n_ptemplates {
		if fail(ii, sr) { break }
		pt: Interface_Proc_Template
		pt.name = er_string(sr)
		pt.ordinal = er_u32(sr)
		pt.is_variadic = er_bool(sr)
		pt.variadic_index = i32(er_int(sr))
		pt.is_builtin_wrapper = er_bool(sr)
		pt.contextless = er_bool(sr)
		pt.optional_ok = er_bool(sr)
		n_poly := er_count(sr)
		poly := make([]string, n_poly) if !fail(ii, sr) else nil
		for _, i in poly {
			if fail(ii, sr) { break }
			poly[i] = er_string(sr)
		}
		if fail(ii, sr) {
			delete(poly)
			break
		}
		pt.poly_names = poly
		n_params := er_count(sr)
		params := make([]Interface_Pat_Param, n_params) if !fail(ii, sr) else nil
		for _, i in params {
			if fail(ii, sr) { break }
			params[i].kind = Interface_Pat_Kind(er_u8(sr))
			params[i].poly = er_u16(sr)
			params[i].name = er_string(sr)
			params[i].root = er_u32(sr)
			params[i].has_default = er_bool(sr)
		}
		if fail(ii, sr) {
			delete(poly)
			delete(params)
			break
		}
		pt.params = params
		n_returns := er_count(sr)
		rets := make([]u32, n_returns) if !fail(ii, sr) else nil
		for _, i in rets {
			if fail(ii, sr) { break }
			rets[i] = er_u32(sr)
		}
		if fail(ii, sr) {
			delete(poly)
			delete(params)
			delete(rets)
			break
		}
		pt.returns = rets
		n_defs := er_count(sr)
		defs := make([]Interface_Default, n_defs) if !fail(ii, sr) else nil
		for _, i in defs {
			if fail(ii, sr) { break }
			defs[i] = ir_default(ii, sr)
		}
		if fail(ii, sr) {
			delete(poly)
			delete(params)
			delete(rets)
			delete(defs)
			break
		}
		pt.defaults = defs
		n_nodes := er_count(sr)
		nodes := make([]Pat_Node, n_nodes) if !fail(ii, sr) else nil
		for _, i in nodes {
			if fail(ii, sr) { break }
			nodes[i].kind = Pat_Kind(er_u8(sr))
			nodes[i].poly = er_u16(sr)
			nodes[i].child = er_u32(sr)
			nodes[i].child2 = er_u32(sr)
			nodes[i].len = i32(er_int(sr))
			nref := er_ref(sr)
			nodes[i].ref = resolve_ref(ii, nref)
		}
		if fail(ii, sr) {
			delete(poly)
			delete(params)
			delete(rets)
			delete(defs)
			delete(nodes)
			break
		}
		pt.nodes = nodes
		append_fast(&d.proc_templates, pt)
	}
	if fail(ii, sr) {
		return d, false
	}
	return d, true
}


// ---------------------------------------------------------------------------
// Generic struct/union lookup state imported from interfaces
// ---------------------------------------------------------------------------

// Generic_Template_Sig is one generic struct/union template known by name and
// parameter list only (its AST lives in the producing process).
Generic_Template_Sig :: struct {
	name:       string,
	is_union:   bool,
	poly_names: []string,
}

// interface_apply_generic_types merges one interface's generic template
// identities and specializations into t. Existing entries win: several
// interfaces may describe the same template.
interface_apply_generic_types :: proc(t: ^Table, d: ^Interface_Decls) {
	if t.iface_generic_templates == nil {
		t.iface_generic_templates = make(map[string]Generic_Template_Sig, len(d.generic_templates))
	}
	for &gt in d.generic_templates {
		if _, exists := t.iface_generic_templates[gt.name]; exists {
			continue
		}
		poly := make([]string, len(gt.poly_names))
		for pn, i in gt.poly_names {
			poly[i] = strings.clone(pn)
		}
		t.iface_generic_templates[strings.clone(gt.name)] = Generic_Template_Sig{
			name       = strings.clone(gt.name),
			is_union   = gt.is_union,
			poly_names = poly,
		}
	}
	if t.iface_generic_insts == nil {
		t.iface_generic_insts = make(map[string]ID, len(d.generic_insts))
	}
	for &ginst in d.generic_insts {
		if _, exists := t.iface_generic_insts[ginst.key]; !exists {
			t.iface_generic_insts[strings.clone(ginst.key)] = ginst.id
		}
	}
}

// interface_apply_proc_templates merges one interface's generic procedure
// template patterns into t. A template name recorded twice with a different
// pattern is marked ambiguous (nil params): matching a call against it would
// have to pick one overload, so it retries from source instead.
interface_apply_proc_templates :: proc(t: ^Table, d: ^Interface_Decls) {
	if len(d.proc_templates) == 0 {
		return
	}
	if t.iface_proc_templates == nil {
		t.iface_proc_templates = make(map[string]Interface_Proc_Template, len(d.proc_templates))
	}
	clone_template :: proc(pt: Interface_Proc_Template) -> Interface_Proc_Template {
		out := pt
		out.name = strings.clone(pt.name)
		out.poly_names = make([]string, len(pt.poly_names))
		for pn, i in pt.poly_names {
			out.poly_names[i] = strings.clone(pn)
		}
		out.params = make([]Interface_Pat_Param, len(pt.params))
		copy(out.params, pt.params)
		for &pp in out.params {
			pp.name = strings.clone(pp.name)
		}
		out.returns = make([]u32, len(pt.returns))
		copy(out.returns, pt.returns)
		out.defaults = make([]Interface_Default, len(pt.defaults))
		copy(out.defaults, pt.defaults)
		out.nodes = make([]Pat_Node, len(pt.nodes))
		copy(out.nodes, pt.nodes)
		return out
	}
	destroy_template :: proc(pt: ^Interface_Proc_Template) {
		delete(pt.name)
		for pn in pt.poly_names {
			delete(pn)
		}
		delete(pt.poly_names)
		for &pp in pt.params {
			delete(pp.name)
		}
		delete(pt.params)
		delete(pt.returns)
		delete(pt.defaults)
		delete(pt.nodes)
		pt^ = {}
	}
	for &pt in d.proc_templates {
		if existing, exists := t.iface_proc_templates[pt.name]; exists {
			if existing.params == nil || existing.ordinal != pt.ordinal || len(existing.params) != len(pt.params) {
				if existing.params != nil || existing.nodes != nil {
					destroy_template(&existing)
					existing = Interface_Proc_Template{name = strings.clone(pt.name)}
				}
				existing.params = nil
				existing.nodes = nil
				t.iface_proc_templates[pt.name] = existing
			}
			continue
		}
		t.iface_proc_templates[strings.clone(pt.name)] = clone_template(pt)
	}
}
