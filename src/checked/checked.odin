package checked

import "../ast"
import "../strtab"
import "../types"
import "core:slice"

// Procedure-local checked tree. This is the last representation before machine
// code; it exists only for one procedure at a time and is discarded after emission.

// Int_Div_Zero_Mode is Odin's -integer-division-by-zero build setting: the
// defined result of an integer division or modulo whose divisor is zero.
//   trap:     no result; the code faults with ud2 (SIGILL), like the reference
//   zero:     x/0 == 0, x%0 == x, x%%0 == x
//   self:     x/0 == x, x%0 == 0, x%%0 == 0
//   all-bits: x/0 == ~T(0), x%0 == x, x%%0 == x
Int_Div_Zero_Mode :: enum u8 { Trap, Zero, Self, AllBits }

// int_div_zero_mode is process-wide build configuration: the driver sets it
// from the command line before anything is checked or emitted, and the checker
// and both backends read it. It is part of the compiler fingerprint, so cache
// entries, daemon sockets and persisted sessions never mix modes. A per-file
// `#+feature integer-division-by-zero:` override is parsed but not applied:
// odinc merges a package's files and keeps no file identity on expressions.
int_div_zero_mode: Int_Div_Zero_Mode

// no_bounds_check_all is process-wide build configuration set from
// -no-bounds-check: every procedure is checked as if it carried
// #no_bounds_check. Part of the compiler fingerprint (see driver/cache).
no_bounds_check_all: bool

Unary_Op :: enum { Neg, Not, Complement, Abs, Sqrt, Count_Leading_Zeros, Count_Trailing_Zeros, Byte_Swap, Count_Ones, Count_Zeros, Conj }
Binary_Op :: enum { Add, Sub, Mul, Quo, Rem, And, Or, Xor, Eq, Ne, Lt, Le, Gt, Ge, LAnd, LOr, In, AndNot, Shl, Shr, Not_In, Mod, Min, Max }
Assign_Op :: enum { Set, Add, Sub, Mul, Quo, Rem, And, Or, Xor, AndNot, Shl, Shr, LAnd, LOr, Mod }

Expr_Kind :: enum { Int_Literal, Float_Literal, Bool_Literal, Nil_Literal, String_Literal, Local, Global, Unary, Binary, Call, Address_Of, Deref, Field, Index, Slice_Expr, Len, To_CString, Struct_Literal, Array_Literal, Conversion, Assert, Panic, Trap, Transmute, Proc_Value, Or_Return, Or_Break, Or_Continue, Or_Else, Type_Assert, Type_Of, Set_Literal, Imaginary_Literal, Component, Append, Pop, Clear, Cap, Make, New_Alloc, Free, Swizzle, Shuffle, Mem_Copy, Mem_Zero, Mem_Move, Mem_Compare, Ternary, Variadic_Pack, Spread, Caller_Location, Min_Max, Range_Expr, Syscall, Raw_Data, Type_Info_Of, Simd_Extract, Simd_Replace, Simd_Indices, Simd_Select, Simd_Swizzle, Simd_Reduce, Unaligned_Store, Atomic, Complex_Construct, Overflow_Op, Multi_Result, Alloca, Soa_Zip, Map_Info, Map_Cell_Info, Frame_Temp, Map_Literal, Dynamic_Literal, Simd_Permute, Reserve_Soa, Soa_Pointer_Make, Simd_Round, Fused_Mul_Add, Load_Data, Simd_Deinterleave, Matrix_Transpose, Matrix_Hadamard, Matrix_Outer, Fixed_Point, Simd_Approx_Recip, Simd_Approx_Recip_Sqrt, Simd_Pairwise, Soa_Unzip }

Expr :: struct {
	kind: Expr_Kind,
	type: types.ID,
	pos: int,
	callee: int,
	int_value: u64,
	int_hi: u64,
	int_wide: bool,
	float_value: f64,
	float_bits: u64,
	float_ndigits: u8,
	bool_value: bool,
	// A boolean-typed value that is still untyped in the reference sense: the
	// result of a comparison, 'in' or unary '!'. It converts implicitly to any
	// boolean type (bool, b8..b64 and distinct types over them); an explicit
	// boolean type clears it, exactly like the reference's t_untyped_bool.
	untyped_bool: bool,
	string_bytes: []u8,
	loc_proc: string,
	label: string,
	local: int,
	global: int,
	field_offset: int,
	// Bit-field member access: bit position and width inside the storage at
	// field_offset. width == 0 for an ordinary field.
	bit_offset: u16,
	bit_width: u16,
	// A direct call to an `@(disabled=true)` procedure: the backend drops it.
	// An indirect call through the procedure's value is not disabled.
	disabled_call: bool,
	or_index: int,
	// A column of an #soa slice/dynamic/fixed-capacity array: the backend builds
	// a slice header from the column storage and the #soa length, instead of
	// loading the raw column field.
	is_soa_column: bool,
	// An #optional_ok call used in a single-value context: backend must invoke
	// the multi-return ABI and extract the first result.
	single_optional: bool,
	// A Deref that is the result of a load intrinsic (unaligned_load,
	// volatile_load, non_temporal_load): it is a value, not a place, so it
	// cannot be assigned to or addressed, and boxing it into `any` copies it.
	is_load_result: bool,
	// Type_Info_Of with a runtime typeid argument: look up the generated
	// type table by id (or_index == 1 requests type_info_base unwrapping).
	dyn_ti: bool,
	// `#branch_location`: the value is the Source_Code_Location of the branch
	// statement that ran the enclosing defer, resolved at emission from
	// Procedure.branch_line_starts and the emitter's branch position.
	is_branch_location: bool,
	// An Int_Literal with type `typeid` that holds a union variant tag, not a
	// type id: a type-switch case over a union compares tags. Backends must
	// not canonicalize it as a type id, and it is not a type-info need.
	is_union_tag: bool,
	unary_op: Unary_Op,
	binary_op: Binary_Op,
	left: ^Expr,
	right: ^Expr,
	low: ^Expr,
	high: ^Expr,
	args: []^Expr,
	indices: []int,
	// Source evaluation order of `args` when named arguments reordered them:
	// arg_order[source_index] is the slot in `args` the argument filled. The
	// arguments are evaluated in source order, like the reference.
	arg_order: []int,
}

Stmt_Kind :: enum { Init_Local, Init_Locals, Assign, Multi_Assign, Return, Expr, If, For, For_Map, Switch, Block, Break, Continue, Defer, Fallthrough, For_String, Soa_Merge }

Switch_Case :: struct {
	values: []^Expr,
	body: []^Stmt,
	pos: int,
	is_default: bool,
	bound_local: int,
	bound_type: types.ID,
	bound_ref: bool,
	has_fallthrough: bool,
}

Stmt :: struct {
	kind: Stmt_Kind,
	pos: int,
	no_bounds_check: bool,
	// A `when` branch lowered to a Block: `when` is compile-time only and is
	// not a lexical scope, so a defer inside it belongs to the enclosing
	// scope and must not be emitted when the block falls through.
	no_defer_scope: bool,
	local: int,
	// Multiple newly declared locals for Init_Locals.
	locals: []int,
	lhs: ^Expr,
	// Multiple assignment targets for Multi_Assign.
	lhs_list: []^Expr,
	assign_op: Assign_Op,
	expr: ^Expr,
	// Multiple expressions (multi return or multi RHS).
	exprs: []^Expr,
	cond: ^Expr,
	body: []^Stmt,
	else_body: []^Stmt,
	init: ^Stmt,
	post: ^Stmt,
	switch_base: ^Expr,
	label: string,
	iter_ref: bool,
	key_ref: bool,
	// For_String: iterate from the end with utf8/utf16 decode-last semantics.
	reverse: bool,
	// For_Map loop variable locals (-1 when absent or '_').
	key_local: int,
	value_local: int,
	is_type_switch: bool,
	// Enclosing-return index for multi-assign or_return (-1 = none).
	or_err_index: int,
	// Multi-assign or-action: 0 none, 1 return, 2 break, 3 continue.
	or_action: u8,
	or_label: string,
	// Switch case bodies and case expressions (`expr` is the tag, if any).
	cases: []Switch_Case,
}

Local :: struct {
	is_ref: bool,
	// A for-in loop variable (value/index/lane/key/value): assignments,
	// field assignments and address-of are rejected unless it is a &ref.
	immutable: bool,
	// `#by_ptr` parameter: the ABI type is a pointer to the declared type.
	by_ptr: bool,
	is_static: bool,
	// SOA for-ref loop variable (copy-in with scatter-back): address-of
	// builds an SOA pointer from the base container and index locals.
	is_soa_for_ref: bool,
	soa_for_base: int,
	soa_for_idx: int,
	soa_for_type: types.ID,
	any_int: bool,
	has_const_int: bool,
	const_int_value: i64,
	// `@(align=N)` on the declaration: 0 = the type's natural alignment.
	align: int,
	name: string,
	type: types.ID,
	pos: int,
}

Return_Info :: struct {
	type: types.ID,
	name: string,
	// Local slot index for a named result, or -1 for an unnamed result.
	local: int,
	// AST default expression for a named result such as `res: int = 1`.
	default_expr: ^ast.Expr,
}
Asm_Map :: struct {
	name: string,
	reg: string,
	pair: string,
	is_scratch: bool,
	// Resolved declared type of a scratch or register view, or INVALID.
	view_type: types.ID,
}

// A compile-time constant usable as an operand in an asm body. The emitter
// resolves a body name to this value only after registers and bindings.
Asm_Const :: struct {
	name: string,
	value: i64,
}

// A procedure named as an asm call target (`call my_proc`), resolved by the
// checker so the emitter can encode a direct call.
Asm_Call_Target :: struct {
	name: string,
	proc_index: int,
}

Deferred_Proc_Kind :: enum u8 { None, In, Out, In_Out, In_By_Ptr, Out_By_Ptr, In_Out_By_Ptr }

// Atomic-analysis attributes of a procedure (`@(futex=...)`,
// `@(synchronizes=...)`). The values mirror the members of the intrinsic
// enums `intrinsics.Futex_Operation` and `intrinsics.Atomic_Memory_Order`.
// They do not affect code generation.
Futex_Operation :: enum u8 { None, Wait, Wake }
Atomic_Memory_Order :: enum u8 { Relaxed, Consume, Acquire, Release, Acq_Rel, Seq_Cst }

Procedure :: struct {
	name: string,
	// Materialized from a package interface (signature and flags only, no
	// checked body). Such a procedure must never be emitted unless its code
	// comes from an emission cache.
	from_interface: bool,
	deferred_kind: Deferred_Proc_Kind,
	deferred_name: string,
	deferred_proc: int,
	// Atomic-analysis attributes (see `@(futex=...)` and `@(synchronizes=...)`).
	futex: Futex_Operation,
	// Index of the futex word parameter (into the declared parameters), or -1.
	futex_parameter: int,
	synchronizes: Atomic_Memory_Order,
	synchronizes_shared: bool,
	return_type: types.ID,
	// All declared results in order. A single legacy return is represented as
	// one entry and mirrored in return_type; multiple returns use this list.
	returns: [dynamic]Return_Info,
	param_count: int,
	is_foreign: bool,
	is_variadic: bool,
	is_never: bool,
	optional_ok: bool,
	is_stub: bool,
	is_builtin_wrapper: bool,
	is_init: bool,
	is_fini: bool,
	// The synthetic `__odinc_global_init` procedure: its frame runs once at
	// startup, so aggregate literals whose address escapes the expression
	// must live in static data, not on this frame.
	is_global_init: bool,
	// `@(export)`: linker root, emitted with the external symbol export_name.
	is_export: bool,
	// External symbol of an exported procedure (or of a `@(link_name)` one).
	export_name: string,
	has_context: bool,
	// Internal variadic parameter local index (slice-typed), or -1. Foreign
	// variadic procedures have no slice local; see variadic_elem.
	variadic_index: int,
	variadic_elem: types.ID,
	// AST default expressions parallel to the leading parameter locals (nil = none).
	defaults: [dynamic]^ast.Expr,
	// Type substitutions of a generic instantiation (poly parameter name to
	// bound type): pushed again while a default argument expression is
	// checked, since the instantiation's substitutions are popped there.
	poly_names:  []string,
	poly_bounds: []types.ID,
	// Integer substitutions of the same instantiation ($N: int).
	int_poly_names:  []string,
	int_poly_values: []int,
	// Evaluated default arguments from a package interface, parallel to the
	// parameter locals. Consulted when the AST default is absent.
	default_values: []Default_Value,
	context_local: int,
	foreign_link_name: string,
	is_asm: bool,
	// `proc "naked"`: the body owns the frame and the return.
	is_naked: bool,
	// `@(disabled=true)`: direct calls are dropped (the value may still be taken).
	is_disabled: bool,
	no_bounds_check: bool,
	// #force_inline / #force_no_inline tags from the declaration.
	force_inline: bool,
	force_no_inline: bool,
	asm_body: string,
	asm_ins: [dynamic]Asm_Map,
	asm_outs: [dynamic]Asm_Map,
	// Register names from `#clobber` constraints.
	asm_clobbers: [dynamic]string,
	// `#align_stack`: the body may use the stack, so the emitter aligns it.
	asm_align_stack: bool,
	// Target features enabled by `@(enable_target_feature)` on this procedure.
	target_features: [dynamic]string,
	// Constants named by the asm body, resolved to immediates by the emitter.
	asm_consts: [dynamic]Asm_Const,
	// Procedures named by `call` instructions in the asm body.
	asm_call_targets: [dynamic]Asm_Call_Target,
	// `#branch_location` used in this procedure: the file path and its line
	// table (owned copies), so the emitter can resolve the branch statement's
	// line and column. Empty when the procedure does not use it.
	branch_file:         []u8,
	branch_line_starts:  []int,
	locals: [dynamic]Local,
	// Local index -> global index for @static locals in this procedure.
	static_globals: map[int]int,
	// Count of signature locals (parameters, named results, context) at the
	// point body checking began. Used when re-checking a procedure incrementally.
	body_local_base: int,
	stmts: [dynamic]^Stmt,
	// Ownership lists for all nodes allocated in this procedure.
	stmt_nodes: [dynamic]^Stmt,
	exprs: [dynamic]^Expr,
}

Global_Init_Kind :: enum { String, CString, Pointer, Slice, Proc_Value, Slice_Literal, Soa_Slice }

// Runtime initialization work for a global that cannot be represented purely by
// bytes in .data (string/cstring leaves, pointers to globals, and slices over
// global arrays). The entry wrapper applies these before calling main.
Global_Init :: struct {
	kind: Global_Init_Kind,
	// Byte offset of the initialized field within the global object.
	offset: int,
	// Owned NUL-free string bytes for String/CString descriptors.
	bytes: []u8,
	// Target global and byte offset within it for Pointer/Slice descriptors.
	target: int,
	target_offset: int,
	// Byte length for String descriptors; element count for Slice descriptors.
	length: int,
}

Global :: struct {
	name: string,
	type: types.ID,
	int_value: u64,
	float_value: f64,
	bool_value: bool,
	// Owned copy of the string data for cstring/string globals.
	string_bytes: []u8,
	imag_value: f64,
	// Owned initialized bytes for struct/array globals.
	aggregate_bytes: []u8,
	// Owned runtime initialization descriptors (nested strings, pointers, slices).
	inits: [dynamic]Global_Init,
	// True when the declaration omitted an initializer and must remain all zeros.
	// Used to distinguish uninitialized strings/cstrings from explicit "" globals.
	zero_initialized: bool,
	is_const: bool,
	is_thread_local: bool,
	// `@(rodata)`: the variable lives in read-only storage. No write through
	// it is allowed (the checker rejects atomic stores, for one).
	is_rodata: bool,
	is_foreign: bool,
	foreign_link_name: string,
	// `@(export)`: the global is a linker root and its data symbol is
	// published as export_name.
	is_export: bool,
	export_name: string,
	// `@(align=N)` on the declaration: 0 = the type's natural alignment.
	align: int,
	pos: int,
}

// Program_Group aliases the interface group record; Program has a field named
// `types`, which shadows the package inside its own declaration.
Program_Group :: types.Interface_Group
Program_Generic_Template :: types.Interface_Generic_Template
Program_Generic_Inst :: types.Interface_Generic_Inst
Program_Proc_Template :: types.Interface_Proc_Template

// Default_Value is one interface-provided default argument: a relocated
// constant value, or a nil literal typed by the parameter.
Default_Value :: struct {
	has:           bool,
	is_nil:        bool,
	is_caller_loc: bool,
	// A call-site expression over the caller's context ("a.b" chain).
	is_context:    bool,
	context_path:  string,
	is_zero:       bool,
	value:         types.Interface_Const_Value,
}

// Aliases the exported constant value; Program has a field named `types`, which
// shadows the package inside its own declaration.
Program_Const_Value :: types.Interface_Const_Value

// Foreign library spec (as written in `foreign import`) plus the directory of
// the file that declared it, so relative archive paths resolve correctly.
Foreign_Lib_Spec :: struct {
	spec: string,
	dir:  string,
}

Program :: struct {
	types: types.Table,
	enum_names: map[int][]string,
	enum_values: map[int][]u64,
	procs: [dynamic]Procedure,
	proc_first_by_name: strtab.Str_Table(int),
	proc_count_by_name: strtab.Str_Table(int),
	proc_base_index: strtab.Str_Table(int),
	// Declared base name (see sema.declared_base_name) -> unique proc index,
	// or -1 when several procs share the base. Built lazily by sema with a
	// watermark over procs (proc_declared_indexed entries reflected); not
	// serialized — a restored program rebuilds it on first use.
	proc_declared_index: strtab.Str_Table(int),
	proc_declared_indexed: int,
	globals: [dynamic]Global,
	global_index: map[string]int,
	// Same declared-base index over globals (unique index or -1 ambiguous),
	// lazily built by sema with a watermark (globals_declared_indexed).
	globals_declared_index: strtab.Str_Table(int),
	globals_declared_indexed: int,
	global_init_procs: [dynamic]int,
	// @(init) procedures in source (declaration) order and @(fini)
	// procedures in reverse source order: the entry stub calls them in
	// list order. Empty on programs restored from an older-format
	// record, where the backends fall back to scanning the proc list.
	init_procs: [dynamic]int,
	fini_procs: [dynamic]int,
	foreign_lib_specs: [dynamic]Foreign_Lib_Spec,
	// Resolved constant values (and constant-evaluated globals) by declaration
	// name, captured at the end of a check for the package interface cache.
	// Filled only when the interface cache is enabled; nil otherwise.
	const_values: map[string]Program_Const_Value,
	// Owned byte payloads referenced by const_values (the sema const
	// environment that produced them is freed when the check returns).
	const_value_bytes: [dynamic][]u8,
	// Packages whose interface is complete enough to replace their AST in a
	// later process (indexed by flattened package index). Filled only when the
	// interface cache is enabled; nil otherwise.
	iface_skippable: map[int]bool,
	// Generic instantiation identity, filled only when the interface cache is
	// enabled: checked-proc index -> canonical instantiation key and the
	// template name the specialization belongs to.
	inst_keys:      map[int]string,
	inst_templates: map[int]string,
	// Checked-proc indices that were materialized from an imported interface
	// instantiation record (their bodies were checked in another process).
	inst_procs:     map[int]bool,
	// Package index -> every specialization of that package's generic
	// templates was captured (false when one had to be skipped).
	inst_covered:   map[int]bool,
	// Evaluated default arguments by checked-proc index (interface replay),
	// and package index -> every default of the package could be captured.
	default_values:    map[int][]Default_Value,
	defaults_covered:  map[int]bool,
	// Procedure groups captured for package interfaces, and package index ->
	// every group of the package was captured.
	iface_groups:    [dynamic]Program_Group,
	groups_covered:  map[int]bool,
	// Globals whose initializer runs as dynamic code in the global-init
	// wrapper (maps, calls): their runtime work is not representable in an
	// interface, so their packages are not skippable.
	dyn_globals:     map[int]bool,
	// Package index -> every runtime-init descriptor of the package's globals
	// has a portable form.
	globals_covered: map[int]bool,
	// Generic struct/union template identities and keyed specializations for
	// the package interface (the template AST stays behind).
	iface_generic_templates: [dynamic]Program_Generic_Template,
	iface_generic_insts:     [dynamic]Program_Generic_Inst,
	generic_types_covered:  map[int]bool,
	// Generic procedure template parameter patterns for the package
	// interface, so a pruned importer can infer a call's bounds.
	iface_proc_templates: [dynamic]Program_Proc_Template,
	// Constants that name a procedure/template (no value of their own):
	// constant name -> target flattened name, carried by the interface so a
	// pruned importer can re-link the alias without the AST.
	const_aliases: map[string]string,
}

// line_col_from_starts resolves a byte offset to 1-based line/column against a
// file's line-start table (source.location without the File).
line_col_from_starts :: proc(starts: []int, offset: int) -> (line, col: int) {
	if len(starts) == 0 {
		return 1, offset + 1
	}
	lo, hi := 0, len(starts)
	for lo + 1 < hi {
		mid := (lo + hi) / 2
		if starts[mid] <= offset {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo + 1, offset - starts[lo] + 1
}

destroy_procedure :: proc(p: ^Procedure) {
	for s in p.stmt_nodes {
		delete(s.locals)
		delete(s.lhs_list)
		delete(s.exprs)
		delete(s.body)
		delete(s.else_body)
		for c in s.cases {
			delete(c.values)
			delete(c.body)
}
		delete(s.cases)
		free(s)
	}
	delete(p.stmt_nodes)
	for e in p.exprs {
		if e.kind == .String_Literal {
			delete(e.string_bytes)
		}
		delete(e.args)
		free(e)
	}
	delete(p.exprs)
	delete(p.returns)
	delete(p.locals)
	delete(p.branch_file)
	delete(p.branch_line_starts)
	delete(p.defaults)
	for d in p.default_values {
		if d.is_context {
			delete(d.context_path)
		}
	}
	delete(p.default_values)
	for ac in p.asm_consts {
		delete(ac.name)
	}
	delete(p.asm_consts)
	for at in p.asm_call_targets {
		delete(at.name)
	}
	delete(p.asm_call_targets)
	for tf in p.target_features {
		delete(tf)
	}
	delete(p.target_features)
	delete(p.stmts)
	p^ = Procedure{}
}

destroy_program :: proc(program: ^Program) {
	for &p in program.procs {
		destroy_procedure(&p)
	}
	delete(program.procs)
	strtab.destroy(&program.proc_first_by_name)
	strtab.destroy(&program.proc_count_by_name)
	strtab.destroy(&program.proc_base_index)
	strtab.destroy(&program.proc_declared_index)
	if program.global_index != nil { delete(program.global_index) }
	strtab.destroy(&program.globals_declared_index)
	for &g in program.globals {
		if g.string_bytes != nil {
			delete(g.string_bytes)
		}
		if g.aggregate_bytes != nil {
			delete(g.aggregate_bytes)
		}
		for &init in g.inits {
			if init.bytes != nil {
				delete(init.bytes)
			}
		}
		delete(g.inits)
	}
	delete(program.globals)
	delete(program.global_init_procs)
	delete(program.init_procs)
	delete(program.fini_procs)
	for spec in program.foreign_lib_specs {
		delete(spec.spec)
		delete(spec.dir)
	}
	delete(program.foreign_lib_specs)
	if program.const_values != nil {
		delete(program.const_values)
	}
	for b in program.const_value_bytes {
		delete(b)
	}
	delete(program.const_value_bytes)
	if program.iface_skippable != nil {
		delete(program.iface_skippable)
	}
	if program.inst_keys != nil {
		for _, k in program.inst_keys {
			delete(k)
		}
		delete(program.inst_keys)
	}
	if program.inst_templates != nil {
		for _, k in program.inst_templates {
			delete(k)
		}
		delete(program.inst_templates)
	}
	if program.inst_procs != nil {
		delete(program.inst_procs)
	}
	if program.inst_covered != nil {
		delete(program.inst_covered)
	}
	if program.default_values != nil {
		for _, v in program.default_values {
			for d in v {
				if d.is_context {
					delete(d.context_path)
				}
			}
			delete(v)
		}
		delete(program.default_values)
	}
	if program.defaults_covered != nil {
		delete(program.defaults_covered)
	}
	for &g in program.iface_groups {
		delete(g.members)
	}
	delete(program.iface_groups)
	if program.groups_covered != nil {
		delete(program.groups_covered)
	}
	if program.dyn_globals != nil {
		delete(program.dyn_globals)
	}
	if program.globals_covered != nil {
		delete(program.globals_covered)
	}
	for &gt in program.iface_generic_templates {
		delete(gt.poly_names)
	}
	delete(program.iface_generic_templates)
	delete(program.iface_generic_insts)
	for &pt in program.iface_proc_templates {
		delete(pt.poly_names)
		delete(pt.params)
	}
	delete(program.iface_proc_templates)
	if program.const_aliases != nil {
		for name, target in program.const_aliases {
			delete(name)
			delete(target)
		}
		delete(program.const_aliases)
	}
	if program.generic_types_covered != nil {
		delete(program.generic_types_covered)
	}
	types.table_destroy(&program.types)
	program^ = Program{}
}

// Proc_Order_Entry is one procedure's sort key for the canonical program
// order: its portable instantiation key (when it has one), its name as the
// tie-break, and the program index it currently occupies.
Proc_Order_Entry :: struct {
	key:   string,
	name:  string,
	index: int,
}

@(private)
proc_order_less :: proc(a, b: Proc_Order_Entry) -> bool {
	if a.key != b.key {
		return a.key < b.key
	}
	if a.name != b.name {
		return a.name < b.name
	}
	return a.index < b.index
}

// program_reorder_procs puts the procedure list into canonical identity order
// (the portable instantiation key when the procedure is a specialization, its
// name otherwise) and remaps every procedure index the program stores: call
// targets in checked expressions, deferred procedures, asm call targets, the
// global-init procedure list (sorted after the remap) and the per-procedure
// maps. A pruned check materializes its procedure list from interface payloads
// in package order while a full check creates it in declaration order; the
// emitter's layout follows the program order, so the two must agree.
//
// Returns the permutation old index -> new index. The caller remaps state it
// keeps outside the program (name indexes, session arrays) with it.
program_reorder_procs :: proc(program: ^Program) -> []int {
	n := len(program.procs)
	perm := make([]int, n) // old -> new
	if n == 0 {
		return perm
	}
	entries := make([]Proc_Order_Entry, n)
	defer delete(entries)
	for &p, i in program.procs {
		key := ""
		if k, ok := program.inst_keys[i]; ok {
			key = k
		}
		entries[i] = Proc_Order_Entry{key = key, name = p.name, index = i}
	}
	slice.sort_by(entries, proc_order_less)
	for e, new_index in entries {
		perm[e.index] = new_index
	}
	// Reorder the procedure array itself (in place: the dynamic array keeps
	// its storage).
	tmp := make([]Procedure, n)
	defer delete(tmp)
	for old in 0 ..< n {
		tmp[perm[old]] = program.procs[old]
	}
	for i in 0 ..< n {
		program.procs[i] = tmp[i]
	}
	// Remap the references.
	for &p in program.procs {
		if p.deferred_proc >= 0 && p.deferred_proc < n {
			p.deferred_proc = perm[p.deferred_proc]
		}
		for &at in p.asm_call_targets {
			if at.proc_index >= 0 && at.proc_index < n {
				at.proc_index = perm[at.proc_index]
			}
		}
		// The ownership list holds every expression of the procedure.
		for ex in p.exprs {
			if ex.callee >= 0 && ex.callee < n {
				ex.callee = perm[ex.callee]
			}
		}
	}
	// Global runtime-init descriptors: the target is a procedure index for
	// Procedure values and a global index for pointers/slices (globals are
	// not reordered).
	for &g in program.globals {
		for &init in g.inits {
			if init.kind == .Proc_Value && init.target >= 0 && init.target < n {
				init.target = perm[init.target]
			}
		}
	}
	for i in 0 ..< len(program.global_init_procs) {
		gip := program.global_init_procs[i]
		if gip >= 0 && gip < n {
			program.global_init_procs[i] = perm[gip]
		}
	}
	// Init/fini lists keep their execution order across the remap.
	for i in 0 ..< len(program.init_procs) {
		ip_remap := program.init_procs[i]
		if ip_remap >= 0 && ip_remap < n {
			program.init_procs[i] = perm[ip_remap]
		}
	}
	for i in 0 ..< len(program.fini_procs) {
		fp_remap := program.fini_procs[i]
		if fp_remap >= 0 && fp_remap < n {
			program.fini_procs[i] = perm[fp_remap]
		}
	}
	// The entry stub calls them in list order: canonical afterwards.
	for a in 1 ..< len(program.global_init_procs) {
		v := program.global_init_procs[a]
		b := a
		for b > 0 && program.global_init_procs[b - 1] > v {
			program.global_init_procs[b] = program.global_init_procs[b - 1]
			b -= 1
		}
		program.global_init_procs[b] = v
	}
	// Per-procedure maps: rebuild with remapped keys (values are kept, and
	// with them their ownership).
	if program.inst_keys != nil {
		nm := make(map[int]string, len(program.inst_keys))
		for k, v in program.inst_keys {
			nm[perm[k] if k >= 0 && k < n else k] = v
		}
		delete(program.inst_keys)
		program.inst_keys = nm
	}
	if program.inst_templates != nil {
		nm := make(map[int]string, len(program.inst_templates))
		for k, v in program.inst_templates {
			nm[perm[k] if k >= 0 && k < n else k] = v
		}
		delete(program.inst_templates)
		program.inst_templates = nm
	}
	if program.inst_procs != nil {
		nm := make(map[int]bool, len(program.inst_procs))
		for k, v in program.inst_procs {
			nm[perm[k] if k >= 0 && k < n else k] = v
		}
		delete(program.inst_procs)
		program.inst_procs = nm
	}
	if program.default_values != nil {
		nm := make(map[int][]Default_Value, len(program.default_values))
		for k, v in program.default_values {
			nm[perm[k] if k >= 0 && k < n else k] = v
		}
		delete(program.default_values)
		program.default_values = nm
	}
	return perm
}
