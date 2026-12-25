package ast

import "../diag"

Unary_Op :: enum u8 { Neg, Not, Complement }
Binary_Op :: enum u8 { Add, Sub, Mul, Quo, Rem, And, Or, Xor, Eq, Ne, Lt, Le, Gt, Ge, LAnd, LOr, In, AndNot, Shl, Shr, Not_In, Mod }
Assign_Op :: enum u8 { Set, Add, Sub, Mul, Quo, Rem, And, Or, Xor, AndNot, Shl, Shr, LAnd, LOr, Mod }
Expr_Kind :: enum u8 { Int_Literal, Float_Literal, Char_Literal, Bool_Literal, Nil_Literal, String_Literal, Ident, Unary, Binary, Call, Address_Of, Deref, Field, Index, Slice_Expr, Struct_Literal, Array_Literal, Or_Return, Or_Break, Or_Continue, Or_Else, Type_Assert, Set_Literal, Imaginary_Literal, Ternary, Implicit_Selector, Spread, Caller_Location, Cast, Range_Expr, Panic, Uninitialized, Hash_Directive, Load, Expand }

Type_Expr_Kind :: enum u8 { Named, Pointer, Array, Slice, Multi_Pointer, Procedure, Bit_Set, Simd, Dynamic, Polymorphic, Map, Anonymous_Struct, Anonymous_Enum, Anonymous_Union, Type_Of_Expr, Expr_Arg, Matrix, Soa }
Type_Expr :: struct {
	kind: Type_Expr_Kind,
	proc_variadic: bool,
	proc_contextless: bool,
	union_no_nil: bool,
	union_shared_nil: bool,
	struct_raw_union: bool,
	struct_packed: bool,
	struct_simple: bool,
	pos: int,
	// For a written `$Name` polymorphic reference (a Polymorphic node, or an
	// array/matrix length name or bit_set underlying name written with `$`):
	// the position of the name after the `$`; 0 otherwise. Sema uses it to
	// tell a written `$T` apart from a bare poly name `T`, which lower to the
	// same node kind / name shape.
	poly_ident_pos: int,
	elem: ^Type_Expr,
	key_elem: ^Type_Expr,
	array_len: int,
	is_sparse: bool,
	array_index_type: ^Type_Expr,
	array_len_expr: ^Expr,
	const_expr: ^Expr,
	pkg: string,
	name: string,
	array_len_name: string,
	bitset_underlying: string,
	// Non-identifier backing type (e.g. bit_set[E; [6]u64]); preferred over
	// the name when set.
	bitset_underlying_te: ^Type_Expr,
	bitset_lower_expr: ^Expr,
	bitset_upper_expr: ^Expr,
	bitset_inclusive: bool,
	mat_cols_expr: ^Expr,
	mat_cols_name: string,
	mat_cols: int,
	mat_row_major: bool,
	dyn_fixed: bool,
	soa_kind: u8,
	soa_ptr: bool,
	anon_fields: []Param,
	// Anonymous `bit_field Backing { ... }` in a type expression: the widths
	// in declaration order and the backing type.
	anon_bit_backing: ^Type_Expr,
	anon_bit_sizes: []^Expr,
	anon_members: []Enum_Field,
	anon_variants: []^Type_Expr,
	proc_params: []Param,
	proc_returns: []Param,
	type_args: []^Type_Expr,
	// Deferred `T when cond else U` selection (a condition the parser cannot
	// evaluate). `elem` holds the then-branch, `when_else` the else-branch;
	// sema picks one against the constant environment.
	when_cond: ^Expr,
	when_else: ^Type_Expr,
}

Call_Loc :: struct {
	file:      string,
	proc_name: string,
	line:      int,
	col:       int,
	// `#branch_location`: the source line table of `file` (borrowed from the
	// source set), so the line of the branch site can be resolved at emission.
	line_starts: []int,
	is_branch:   bool,
}

Expr :: struct {
	kind: Expr_Kind,
	bool_value: bool,
	assert_ok: bool,
	dyn_literal_ok: bool,
	type_switch: bool,
	unary_op: Unary_Op,
	binary_op: Binary_Op,
	pos: int,
	// Range operator position for Range_Expr (`..<`/`..=`); 0 when unknown.
	// The reference reports interval errors at the operator token.
	op_pos: int,
	int_value: u64,
	int_hi: u64,
	int_overflow: bool,
	float_value: f64,
	float_bits: u64,
	float_ndigits: u8,
	// Exact decimal value of a float literal: value = float_mant * 10^float_exp10
	// (non-negative; an enclosing unary minus negates it). float_exact is false
	// when the literal's significant digits do not fit the u128 mantissa.
	float_mant_lo: u64,
	float_mant_hi: u64,
	float_exp10: i32,
	float_exact: bool,
	imag_component: int,
	left: ^Expr,
	right: ^Expr,
	low: ^Expr,
	high: ^Expr,
	type_expr: ^Type_Expr,
	string_bytes: []u8,
	pkg: string,
	name: string,
	args: []^Expr,
	key_exprs: []^Expr,
	arg_names: []string,
	arrow_call: bool,
	// `#run f(...)`: the marked expression is executed at compile time and
	// replaced by its constant result.
	is_run: bool,
	// `#load_directory(path)`: the Load expression names a directory whose
	// entries become a []File_Info value.
	load_dir: bool,
	// `#exists(path)`: the Load expression tests the path instead of reading.
	load_exists: bool,
	// Directory of the source file the Load directive appears in. Relative
	// paths resolve against it (and sandbox diagnostics use it as the base).
	load_base: string,
	// `#partial` was applied to this expression (compound literals). Only
	// enumerated array literals consult it: it suppresses the missing-case
	// diagnostics.
	literal_partial: bool,
	call_loc: ^Call_Loc,
}

Stmt_Kind :: enum u8 { Return, Var_Decl, Assign, Expr, If, When, For, For_Iter, Switch, Block, Break, Continue, Defer, Using, Fallthrough }

// One argument of a `#unroll(...)` directive, in source order. The first
// argument is the unroll count; later arguments must be named (`tail=.None`),
// so `name` is set for them and `expr` is the value after the `=`.
Unroll_Arg :: struct {
	name: string,
	name_pos: int,
	expr: ^Expr,
	// Source location of the `#unroll` directive (set on the first
	// argument), used by the runtime tail check's diagnostic.
	loc: ^Call_Loc,
}

// Unroll_Tail is the `tail=` option of `#unroll(N, tail=...)`, mirroring
// intrinsics.Unroll_Tail: what happens to a final group shorter than N.
Unroll_Tail :: enum u8 { Loop, Unrolled, None }

Switch_Case :: struct {
	values: []^Expr,
	body: []^Stmt,
	pos: int,
	is_default: bool,
}

Stmt :: struct {
	kind: Stmt_Kind,
	assign_op: Assign_Op,
	is_static: bool,
	is_thread_local: bool,
	// `@(rodata)`: only meaningful on a `@(static)` declaration, which lives in
	// a backing global; the checker rejects writes through it.
	is_rodata: bool,
	// `using x := expr`: declare x and bring its fields into scope for the
	// remainder of the enclosing block (a declaration modifier, not a
	// standalone using statement).
	is_using: bool,
	// A `using` statement (`using expr, ...`): the file carrying it has
	// `#+feature using-stmt` (the reference rejects the statement without
	// it). `using_members` holds the mangled member names of an imported
	// package named by a `using <alias>` operand, filled by the loader's
	// name rewrite.
	using_ok:       bool,
	using_members:  []string,
	nested_kind: u8,
	nested_idx: int,
	nested_count: int,
	// Synthesized wrapper around a `for x in coll` body: the wrapped block is
	// still the range statement's direct body for the unused-declaration
	// diagnostic (see sema.check_unused_single_decl).
	range_body: bool,
	// A for-in loop variable declaration: the local is immutable.
	loop_var: bool,
	// An assignment synthesized by a desugar (the range loop's counter
	// update): it may write a loop variable.
	internal_assign: bool,
	iter_ref: bool,
	iter_ref2: bool,
	iter_ref3: bool,
	// Synthesized SOA for-ref value declaration: names of the hidden
	// container-address and index locals backing the loop variable, so
	// that &amp;v can build an SOA pointer.
	soa_for_base_name: string,
	soa_for_idx_name: string,
	// Synthesized SOA scatter-back merge: compare loop-var copy against the
	// iteration-start snapshot (soa_snap_name) and store only changed leaves.
	soa_scatter_merge: bool,
	soa_snap_name: string,
	reverse: bool,
	no_bounds_check: bool,
	// `#unroll` was applied to this loop, with its arguments (empty for a
	// bare `#unroll for`). On a For_Iter the arguments decide whether a
	// third `lane` loop variable is allowed.
	unroll: bool,
	unroll_args: []Unroll_Arg,
	pos: int,
	name: string,
	name_pos: int,
	label: string,
	// Position of the label token (0 when the statement is unlabeled). The
	// statement's own position is the first token of the labeled construct,
	// which is not necessarily the label.
	label_pos: int,
	type_expr: ^Type_Expr,
	// `@(align=N)` on a variable declaration, evaluated by the checker.
	align_expr: ^Expr,
	lhs: ^Expr,
	expr: ^Expr,
	cond: ^Expr,
	init: ^Stmt,
	post: ^Stmt,
	switch_var: string,
	switch_var_pos: int,
	// `#partial` was applied to this switch statement (enum switches and
	// union type switches only; sema rejects it elsewhere).
	is_partial: bool,
	// Multi-name local declaration (`a, b := ...` / `a, b: T = ...`).
	// Single-name declarations continue to use name/name_pos.
	names: []string,
	name_positions: []int,
	// For_Iter value list entries that are not plain identifiers, already
	// lowered. The reference parser keeps every value expression and its
	// checker rejects the non-identifier ones ("A variable declaration must
	// be an identifier, got '...'"); the desugaring here keeps them only to
	// reproduce that diagnostic after `when` pruning. Indexed like `names`.
	value_exprs: []^Expr,
	// Multi-assignment targets (`a, b = ...`). Single assignment uses lhs.
	lhs_list: []^Expr,
	// Multiple expressions (return values or multi RHS values).
	exprs: []^Expr,
	body: []^Stmt,
	else_body: []^Stmt,
	// Switch cases (`expr` holds the tag, nil for a tagless/condition switch).
	cases: []Switch_Case,
}

Param :: struct {
	name: string,
	name_pos: int,
	tag: string,
	type_expr: ^Type_Expr,
	default_expr: ^Expr,
	is_using: bool,
	// The declaring file has `#+feature using-stmt` (required for a
	// `using` parameter, like for a `using` statement).
	using_ok: bool,
	is_subtype: bool,
	variadic: bool,
	any_int: bool,
	// `#by_ptr`: the type is T but the ABI passes a pointer to it.
	by_ptr: bool,
}

// Privacy of a file-scope declaration, from a `#+private...` file tag or an
// `@(private...)` attribute. `Package` keeps the declaration in the package's
// own namespace; `File` makes it visible only inside the declaring file.
Privacy :: enum u8 {
	Public,
	Package,
	File,
}

Const_Decl :: struct {
	name: string,
	privacy: Privacy,
	name_pos: int,
	expr: ^Expr,
	type_expr: ^Type_Expr,
	pos: int,
	when_cond: ^Expr,
	when_neg: bool,
	// Nested declaration inside a procedure with polymorphic parameters;
	// its type can only be resolved per instantiation.
	is_poly_nested: bool,
	// Identity of the source file this declaration was parsed from (0 when
	// unknown). Positions are file-relative, so a source-range comparison is
	// only meaningful between declarations of the same source file.
	source_id: u32,
}

// When_Tag marks a declaration produced by a deferred file-scope `when`
// branch. `cond` is the accumulated condition of every enclosing branch (the
// declaration is active when it is true); `is_else` records that some
// enclosing branch is an else branch, whose declarations are dropped (constants
// excepted) when the condition cannot be evaluated yet.
When_Tag :: struct {
	cond:    ^Expr,
	is_else: bool,
}

Global_Decl :: struct {
	name: string,
	privacy: Privacy,
	is_const: bool,
	is_thread_local: bool,
	// `@(rodata)`: the variable lives in read-only storage. The checker
	// rejects writes through it (e.g. atomic stores); placement is unchanged
	// for now.
	is_rodata: bool,
	is_foreign: bool,
	foreign_link_name: string,
	foreign_lib_alias: string,
	// `@(export)`: the variable is a linker root and its symbol is published
	// unmangled (export_name).
	is_export: bool,
	// External symbol of an exported (or `@(link_name)`-renamed) variable.
	export_name: string,
	// `@(export=EXPR)`: the attribute value when it is not a literal boolean.
	// Resolved by the checker against the constant environment.
	export_expr: ^Expr,
	// `@(link_name=EXPR)`: the attribute value when it is not a literal
	// string. Resolved by the checker against the constant environment.
	link_name_expr: ^Expr,
	// `@(align=N)` on a global variable declaration, evaluated by the checker.
	align_expr: ^Expr,
	name_pos: int,
	type_expr: ^Type_Expr,
	expr: ^Expr,
	pos: int,
	when_tag: When_Tag,
}

Struct_Decl :: struct {
	name: string,
	privacy: Privacy,
	is_raw_union: bool,
	is_packed: bool,
	is_simple: bool,
	align_expr: ^Expr,
	// `#min_field_align(N)` / `#max_field_align(N)`: clamp on every field's
	// alignment (`#field_align` is the deprecated spelling of the minimum).
	min_field_align_expr: ^Expr,
	max_field_align_expr: ^Expr,
	// `bit_field Backing { name: Type | Width, ... }`: the fields are packed
	// into one integer of the backing type, `bit_sizes` holds each width
	// expression in declaration order.
	is_bit_field: bool,
	bit_field_backing: ^Type_Expr,
	bit_sizes: []^Expr,
	name_pos: int,
	poly_names: []string,
	poly_defaults: []^Expr,
	poly_constraints: []string,
	fields: []Param,
	pos: int,
	end_pos: int,
	when_tag: When_Tag,
	// `struct(...) where cond`: evaluated per instantiation.
	where_expr: ^Expr,
	// Identity of the source file this declaration was parsed from (0 when
	// unknown). Positions are file-relative, so a diagnostic pointing into
	// this declaration is only attributable with the file identity.
	source_id: u32,
}

Enum_Field :: struct {
	name: string,
	name_pos: int,
	value: ^Expr,
	pos: int,
}

Enum_Decl :: struct {
	name: string,
	privacy: Privacy,
	name_pos: int,
	underlying: ^Type_Expr,
	fields: []Enum_Field,
	pos: int,
	end_pos: int,
	when_tag: When_Tag,
}

Proc_Group_Decl :: struct {
	name: string,
	privacy: Privacy,
	is_builtin_wrapper: bool,
	name_pos: int,
	pos: int,
	members: []string,
	// `where` condition of each member (parallel to members; nil = none).
	// A member whose condition is a constant false is not part of the group.
	member_wheres: []^Expr,
	when_tag: When_Tag,
}

Proc_Type_Decl :: struct {
	name: string,
	privacy: Privacy,
	name_pos: int,
	type_expr: ^Type_Expr,
	pos: int,
	when_tag: When_Tag,
}

Union_Decl :: struct {
	poly_names: []string,
	// Constraint text and default expression per polymorphic parameter,
	// parallel to poly_names.
	poly_constraints: []string,
	poly_defaults: []^Expr,
	name: string,
	privacy: Privacy,
	name_pos: int,
	no_nil: bool,
	shared_nil: bool,
	variants: []^Type_Expr,
	pos: int,
	end_pos: int,
	when_tag: When_Tag,
	// `union(...) where cond`: evaluated per instantiation.
	where_expr: ^Expr,
}

Simd_Decl :: struct {
	name: string,
	privacy: Privacy,
	name_pos: int,
	type_expr: ^Type_Expr,
	// Deferred `when cond else` branch selection (non-parse-time-safe
	// conditions are evaluated during semantic registration).
	when_cond: ^Expr,
	when_else: ^Type_Expr,
	pos: int,
	when_tag: When_Tag,
}

Bit_Set_Decl :: struct {
	name: string,
	privacy: Privacy,
	name_pos: int,
	type_expr: ^Type_Expr,
	pos: int,
	when_tag: When_Tag,
}

Distinct_Decl :: struct {
	name: string,
	privacy: Privacy,
	name_pos: int,
	underlying: ^Type_Expr,
	pos: int,
	when_tag: When_Tag,
}

Deferred_Proc_Kind :: enum u8 { None, In, Out, In_Out, In_By_Ptr, Out_By_Ptr, In_Out_By_Ptr }

// One atomic-analysis attribute on a procedure (`@(futex=...)`,
// `@(futex_parameter=...)`, `@(synchronizes=...)`,
// `@(synchronizes_shared=...)`). The value is kept unevaluated: it is a
// constant expression the checker folds against the intrinsic enum types.
// None of these attributes affect code generation.
Atomic_Attr :: struct {
	// Attribute value, or nil for a bare `@(name)` (which the checker rejects
	// for every one of these attributes).
	expr: ^Expr,
	// Position of the attribute element (`name=value`), where the official
	// checker reports a bad value.
	pos: int,
}

// Lazy_Body_Hook defers a procedure body until the checker reaches it.
//
// It is produced only by the experimental parser2 frontend: the body of a
// procedure that the initial reachability roots do not need is kept as a
// token span, and the checker asks for it through `fetch` before it scans the
// body. `ctx` is the frontend's per-file state and `id` selects the body
// inside it; both are opaque to the checker. `fetch` lowers the body into
// file.procs[proc_index] and returns false when the deferred body failed to
// parse or lower (diagnostics are appended to `diags`).
Lazy_Body_Fetch :: proc(ctx: rawptr, file: ^File, proc_index: int, id: int, diags: ^diag.List) -> bool

Lazy_Body_Hook :: struct {
	ctx:   rawptr,
	id:    int,
	fetch: Lazy_Body_Fetch,
}

Proc :: struct {
	name: string,
	name_pos: int,
	params: []Param,
	return_type: ^Type_Expr,
	// Parenthesized return list: `-> (a, b: int)`, `-> (int, string)`, etc.
	// Legacy single `-> T` continues to populate return_type.
	returns: []Param,
	where_expr: ^Expr,
	variadic: bool,
	body: []^Stmt,
	pos: int,
	end_pos: int,
	when_tag: When_Tag,
	is_foreign: bool,
	is_stub: bool,
	is_test: bool,
	// Position of the `test` identifier in `@(test)` (for the file-scope check).
	test_pos: int,
	is_init: bool,
	is_fini: bool,
	// `@(export)`: the procedure is a linker root and its symbol is published
	// unmangled (export_name) instead of being internal.
	is_export: bool,
	// External symbol of an exported (or `@(link_name)`-renamed) procedure:
	// the link name when one was given, else the unmangled declaration name.
	// Filled before the package prefix is added to `name`.
	export_name: string,
	// `@(export=EXPR)`: the attribute value when it is not a literal boolean.
	// Resolved by the checker against the constant environment.
	export_expr: ^Expr,
	// `@(link_name=EXPR)`: the attribute value when it is not a literal
	// string. Resolved by the checker against the constant environment.
	link_name_expr: ^Expr,
	// `@(disabled)`: the body is not checked or emitted (the signature is).
	is_disabled: bool,
	// `@(disabled = COND)`: condition evaluated by the checker.
	disabled_expr: ^Expr,
	optional_ok: bool,
	contextless: bool,
	c_conv: bool,
	// `proc "naked"`: no compiler-generated prologue or epilogue.
	naked: bool,
	foreign_link_name: string,
	is_asm: bool,
	no_bounds_check: bool,
	// #force_inline / #force_no_inline tags. The inliner is best-effort:
	// force_inline requests inlining, force_no_inline forbids even automatic.
	force_inline: bool,
	force_no_inline: bool,
	enclosing_poly_names: []string,
	parent_proc_name: string,
	privacy: Privacy,
	is_stdlib: bool,
	is_builtin_wrapper: bool,
	asm_body: string,
	// Byte offset of asm_body within the flattened source, so a checker can map
	// an offset inside the body text to a source position.
	asm_body_pos: int,
	asm_ins: []Asm_Map,
	asm_outs: []Asm_Map,
	// Register names listed by `#clobber` in the asm constraint list.
	asm_clobbers: []string,
	// `#align_stack` in the asm constraint list: the template may use the
	// stack (push/call/write the stack pointer).
	asm_align_stack: bool,
	// Target features this procedure enables (`@(enable_target_feature="...")`).
	// An inline asm template carrying features is only inlined where they are
	// enabled, so calls to it are checked against the caller's set.
	target_features: []string,
	// Identity of the source file this procedure was parsed from (0 when
	// unknown). Positions are file-relative, so a source-range comparison is
	// only meaningful between declarations of the same source file.
	source_id: u32,
	poly_names: []string,
	deferred_kind: Deferred_Proc_Kind,
	deferred_name: string,
	// Atomic-analysis attributes, validated by the checker (see Atomic_Attr).
	futex: Atomic_Attr,
	futex_parameter: Atomic_Attr,
	synchronizes: Atomic_Attr,
	synchronizes_shared: Atomic_Attr,
	// Deferred body (experimental parser2 frontend): zero when the body was
	// parsed eagerly. See Lazy_Body_Hook.
	lazy: Lazy_Body_Hook,
}

Asm_Map :: struct {
	name: string,
	// Explicit register name (`%rax`) from `name = %reg`, or "" when the
	// register is chosen by the backend.
	reg: string,
	// For an in-out constraint (`a -> r`) the name on the other side.
	pair: string,
	// Scratch operand declared as `name: Type`: assigned a register but
	// neither loaded from a parameter nor stored to a result.
	is_scratch: bool,
	// Declared type of a scratch or register view (`[sd: u32 = s]`).
	view_type: ^Type_Expr,
}

Foreign_Lib :: struct {
	alias: string,
	spec: string,
	// Directory of the declaring source file, for relative library paths.
	// Owned via File.owned_bytes (like `spec`).
	dir: string,
	// Set when the path is an expression (e.g. `"a.so" when FLAG else "a.a"`)
	// that the parser cannot fold: sema evaluates it against the constant
	// environment. Not owned; lives in the file's expression chunks.
	spec_expr: ^Expr,
	pos: int,
	when_tag: When_Tag,
}

Import_Decl :: struct {
	alias: string,
	path: string,
	pos: int,
}

File :: struct {
	package_name: string,
	package_pos: int,
	procs: []Proc,
	consts: []Const_Decl,
	globals: []Global_Decl,
	structs: []Struct_Decl,
	enums: []Enum_Decl,
	distincts: []Distinct_Decl,
	proc_types: []Proc_Type_Decl,
	proc_groups: []Proc_Group_Decl,
	unions: []Union_Decl,
	bit_sets: []Bit_Set_Decl,
	simd_types: []Simd_Decl,
	foreign_libs: []Foreign_Lib,
	imports: []Import_Decl,
	// Ownership lists for nodes allocated by the parser.
	stmts_owned: []^Stmt,
	types_owned: []^Type_Expr,
	expr_chunks: [][]Expr,
	stmt_chunks: [][]Stmt,
	type_chunks: [][]Type_Expr,
	call_loc_chunks: [][]Call_Loc,
	owned_bytes: [][]u8,
	missing_member_nodes: []int,
	uses_map: bool,
	// Opaque frontend state for deferred procedure bodies (see
	// parser/lazy.odin). Not owned by the file: it outlives the merge that
	// destroys imported files, and the frontend releases it itself.
	lazy_state: rawptr,
}

destroy_expr :: proc(e: ^Expr) {
	if e == nil {
		return
	}
	if e.kind == .String_Literal {
		delete(e.string_bytes)
	}
	for arg in e.args {
		destroy_expr(arg)
	}
	delete(e.args)
	delete(e.arg_names)
	if e.left != nil { destroy_expr(e.left) }
	if e.right != nil { destroy_expr(e.right) }
	if e.low != nil { destroy_expr(e.low) }
	if e.high != nil { destroy_expr(e.high) }
}

destroy_stmts :: proc(stmts: []^Stmt) {
	for s in stmts {
		if s == nil {
			continue
		}
		destroy_expr(s.lhs)
		if s.lhs_list != nil {
			for e in s.lhs_list {
				destroy_expr(e)
			}
			delete(s.lhs_list)
		}
		destroy_expr(s.expr)
		if s.exprs != nil {
			for e in s.exprs {
				destroy_expr(e)
			}
			delete(s.exprs)
		}
		delete(s.names)
		delete(s.name_positions)
		destroy_expr(s.cond)
		delete(s.body)
		delete(s.else_body)
		for c in s.cases {
			for v in c.values {
				destroy_expr(v)
			}
			delete(c.values)
			delete(c.body)
		}
		delete(s.cases)
	}
}

destroy_file :: proc(f: ^File) {
	if f == nil {
		return
	}
	// Declarations whose expression nodes live in the parser's expression
	// chunks must be destroyed before those chunks: destroy_expr reads the
	// node (and its child pointers), so touching it after the chunk is freed
	// is a use-after-free that later surfaces as heap corruption.
	for &cd in f.consts {
		destroy_expr(cd.expr)
	}
	for &gd in f.globals {
		destroy_expr(gd.expr)
		destroy_expr(gd.export_expr)
		destroy_expr(gd.link_name_expr)
	}
	for &ed in f.enums {
		for &ef in ed.fields {
			destroy_expr(ef.value)
		}
	}
	destroy_stmts(f.stmts_owned)
	delete(f.stmts_owned)
	for te in f.types_owned {
		if te.kind == .Procedure {
			delete(te.proc_params)
			delete(te.proc_returns)
		}
		if te.kind == .Anonymous_Struct {
			delete(te.anon_fields)
		}
		if te.kind == .Anonymous_Enum {
			delete(te.anon_members)
		}
		if te.kind == .Anonymous_Union {
			delete(te.anon_variants)
		}
		delete(te.type_args)
	}
	delete(f.types_owned)
	for &pd in f.procs {
		delete(pd.params)
		delete(pd.returns)
		delete(pd.body)
		delete(pd.poly_names)
		destroy_expr(pd.export_expr)
		destroy_expr(pd.link_name_expr)
		destroy_expr(pd.futex.expr)
		destroy_expr(pd.futex_parameter.expr)
		destroy_expr(pd.synchronizes.expr)
		destroy_expr(pd.synchronizes_shared.expr)
	}
	delete(f.procs)
	delete(f.consts)
	delete(f.globals)
	for &sd in f.structs {
		delete(sd.fields)
		delete(sd.poly_names)
		delete(sd.bit_sizes)
	}
	delete(f.structs)
	for &ed in f.enums {
		delete(ed.fields)
	}
	delete(f.enums)
	delete(f.distincts)
	delete(f.proc_types)
	for &pg in f.proc_groups {
		delete(pg.members)
		delete(pg.member_wheres)
	}
	delete(f.proc_groups)
	delete(f.foreign_libs)
	delete(f.imports)
	for bytes in f.owned_bytes {
		delete(bytes)
	}
	delete(f.owned_bytes)
	// Node chunks are freed last: the destroy_expr/destroy_stmts walks above
	// read nodes allocated from them (consts, globals, enum values, ...).
	for chunk in f.expr_chunks {
		delete(chunk)
	}
	delete(f.expr_chunks)
	for chunk in f.stmt_chunks {
		delete(chunk)
	}
	delete(f.stmt_chunks)
	for chunk in f.type_chunks {
		delete(chunk)
	}
	delete(f.type_chunks)
	for chunk in f.call_loc_chunks {
		delete(chunk)
	}
	delete(f.call_loc_chunks)
	free(f)
}
