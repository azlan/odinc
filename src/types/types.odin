package types

import "base:runtime"
import "core:fmt"
import "../ast"
import "../strtab"

// append_fast is append() without the runtime call on the common path (see
// parser.append_fast).
@(private)
append_fast :: #force_inline proc(arr: ^[dynamic]$T, v: T) #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(arr)
	if raw.len < raw.cap {
		data := transmute([^]T)raw.data
		data[raw.len] = v
		raw.len += 1
	} else {
		append(arr, v)
	}
}

// Type IDs index a per-program type table. Equality of IDs means equal types.
ID :: int

INVALID :: ID(0)
VOID    :: ID(1)
INT     :: ID(2)
BOOL    :: ID(3)
CSTRING :: ID(4)
STRING  :: ID(5)
U8      :: ID(6)
F32     :: ID(7)
F64     :: ID(8)
I8      :: ID(9)
I16     :: ID(10)
I32     :: ID(11)
I64     :: ID(12)
U16     :: ID(13)
U32     :: ID(14)
U64     :: ID(15)
TYPEID  :: ID(16)
RAWPTR  :: ID(17)
ANY     :: ID(18)
COMPLEX64 :: ID(19)
COMPLEX128 :: ID(20)
DYNAMIC :: ID(21)
CONTEXT :: ID(22)
CALLER_LOCATION :: ID(23)
I128 :: ID(24)
U128 :: ID(25)
QUAT64 :: ID(35)
QUAT128 :: ID(36)
QUAT256 :: ID(37)
RUNE :: ID(38)
F16 :: ID(39)
STRING16 :: ID(40)
CSTRING16 :: ID(41)
COMPLEX32 :: ID(42)
// `uint` is the platform-sized unsigned integer: same size and kind as u64,
// but a distinct type (the type table appends it right after c_va_list).
UINT :: ID(44)
FIRST_DYNAMIC :: ID(24)

Kind :: enum { Invalid, Void, Int, Bool, CString, Pointer, Array, Struct, String, Slice, U8, F32, F64, I8, I16, I32, I64, U16, U32, U64, Multi_Pointer, Procedure, Typeid, Rawptr, Any, Union, Bit_Set, Complex64, Complex128, Simd, Dynamic, Context, Map, I128, U128, Quaternion64, Quaternion128, Quaternion256, F16, Matrix, Soa, Soa_Pointer }

Anon_Enum_Member :: struct {
	name: string,
	value: u64,
}

Info :: struct {
	kind: Kind,
	size: int,
	align: int,
	elem: ID,       // Pointer and Array element type (Map: value type)
	key_elem: ID,   // Map key type
	map_entry: ID,  // Map entry struct type
	array_len: int, // Array length
	is_sparse: bool,
	enum_min_value: i64,
	enum_max_value: i64,
	bitset_lower: i64,
	bitset_upper: i64,
	string_encoding: u8,
	mat_rows: int,
	mat_cols: int,
	mat_row_major: bool,
	is_fixed_cap: bool,
	soa_kind: u8,
	struct_index: int,
	proc_index: int,
	union_index: int,
	name: string,
	owns_name: bool,
	is_enum: bool,
	is_distinct: bool,
	is_rune: bool,
	endian: u8,
}

Field :: struct {
	name: string,
	type: ID,
	offset: int,
	// Bit-field member: the bit position inside the backing integer and its
	// width. width == 0 for an ordinary field.
	bit_offset: u16,
	bit_width: u16,
	is_using: bool,
	is_subtype: bool,
	tag: string,
}

Proc_Data :: struct {
	params: [dynamic]ID,
	returns: [dynamic]ID,
	// is_never marks a diverging procedure type (`proc() -> !`): a call does
	// not transfer control back. The reference keeps this as Proc.diverging
	// with no results, so `-> !` contributes no entry to returns; the flag is
	// what distinguishes it from `proc()`.
	is_never: bool,
	param_names: []string,
	// AST default-argument expressions, parallel to params (nil entry = no
	// default). Source-level only: defaults are not part of type identity
	// and are not serialized to export data, so a proc type imported from an
	// interface has none and indirect calls fall back to zero values.
	defaults: []^ast.Expr,
	is_variadic: bool,
	is_contextless: bool,
	variadic_elem: ID,
	variadic_index: int,
}

Union_Data :: struct {
	variants: [dynamic]ID,
	size: int,
	align: int,
	data_size: int,
	tag_offset: int,
	tag_size: int,
	no_nil: bool,
	shared_nil: bool,
	complete: bool,
}

Struct_Data :: struct {
	fields: [dynamic]Field,
	size: int,
	align: int,
	complete: bool,
	is_raw_union: bool,
	is_packed: bool,
	is_simple: bool,
	align_override: int,
	// `bit_field Backing { ... }`: the storage is one integer of this type
	// and the fields' bit_offset/bit_width describe the packing.
	is_bit_field: bool,
	bit_backing: ID,
}

Generic_Field :: struct {
	name: string,
	name_pos: int,
	type_expr: ^ast.Type_Expr,
	is_using: bool,
	is_subtype: bool,
	tag: string,
}

Generic_Struct_Info :: struct {
	name: string,
	is_raw_union: bool,
	is_packed: bool,
	is_simple: bool,
	align_val: int,
	min_field_align_val: int,
	max_field_align_val: int,
	poly_names: []string,
	poly_defaults: []^ast.Expr,
	poly_constraints: []string,
	fields: []Generic_Field,
	// `struct(...) where cond`, evaluated per instantiation.
	where_expr: ^ast.Expr,
}

Generic_Union_Info :: struct {
	name: string,
	poly_names: []string,
	no_nil: bool,
	shared_nil: bool,
	variants: []^ast.Type_Expr,
	// `union(...) where cond`, evaluated per instantiation.
	where_expr: ^ast.Expr,
}

Generic_Union_Instantiation :: struct {
	name: string,
	bounds: []ID,
	int_bounds: []int,
	id: ID,
	in_progress: bool,
}

// Generic_Str_Bound is one string-valued polymorphic constant of a generic
// struct instantiation (e.g. `$name: string`), by parameter index.
Generic_Str_Bound :: struct {
	index: int,
	value: string,
}

Generic_Instantiation :: struct {
	name: string,
	bounds: []ID,
	int_bounds: []int,
	str_bounds: []Generic_Str_Bound,
	id: ID,
	in_progress: bool,
}

// Suffix_Memo caches find_by_suffix results for one type table. It is stored
// behind a pointer because a Table is copied by value together with the
// checked program that owns it (the driver and the checker each keep a copy):
// every copy must share one map header, or a grow through one copy leaves the
// others pointing at freed buckets.
Suffix_Memo :: struct {
	ids: map[string]Suffix_Memo_Entry,
}

// Suffix_Memo_Entry: a hit is permanent, because ids are append-only and the
// scan returns the first match, which an appended type cannot change. A miss
// records `next`, the number of infos already scanned without a match, so a
// later lookup resumes at the first type it has not seen instead of rescanning
// the whole table after every added type.
Suffix_Memo_Entry :: struct {
	id:   ID,
	next: int,
}

// Name_Index mirrors the three string-keyed name maps (aliases, named_ids,
// suffix_ids) so one name lookup hashes the name once instead of once per map
// probe. It is derived state: the mutation helpers keep it in sync while it is
// valid, and writers that bypass them invalidate it, so the next lookup
// rebuilds it from the maps. Like Suffix_Memo it lives behind a pointer:
// every by-value copy of the table must share the same table header.
Name_Index :: struct {
	tab:   strtab.Str_Table(Name_Index_Entry),
	valid: bool,
}

// `exact` is what find_named_exact would return (an alias wins over a named
// id); `suffix` mirrors suffix_ids, where a second registration of the same
// suffix means ambiguous (suffix_ids stores -1 for it).
Suffix_State :: enum u8 { None, Unique, Ambiguous }

Name_Index_Entry :: struct {
	exact:        ID,
	suffix:       ID,
	suffix_state: Suffix_State,
}

Table :: struct {
	generic_structs: [dynamic]Generic_Struct_Info,
	generic_struct_lookup: map[string]int,
	generic_struct_lookup_n: int,
	generic_unions: [dynamic]Generic_Union_Info,
	generic_union_insts: [dynamic]Generic_Union_Instantiation,
	generic_insts: [dynamic]Generic_Instantiation,
	// Generic struct/union identities and specializations imported from
	// package interfaces: the template AST stays in the producing process, so
	// only names, parameter names and keyed results are available here.
	iface_generic_templates: map[string]Generic_Template_Sig,
	iface_generic_insts:     map[string]ID,
	// Generic procedure template patterns from imported package interfaces,
	// by template name. A name with a nil `params` list was recorded by two
	// different overloads: matching bails out for it.
	iface_proc_templates:    map[string]Interface_Proc_Template,
	// Constants that name a procedure/template, by constant name -> target
	// flattened name, from imported package interfaces. resolve_const follows
	// the chain when it has no AST to evaluate.
	iface_const_aliases:     map[string]string,
	subst_names: [dynamic]string,
	subst_ids: [dynamic]ID,
	int_subst_names: [dynamic]string,
	int_subst_types: [dynamic]ID,
	int_subst_values: [dynamic]int,
	string_subst_names: [dynamic]string,
	string_subst_values: [dynamic]string,
	infos: [dynamic]Info,
	// Info ids of kind .Procedure, in creation order: interning scans only
	// these instead of the whole type table.
	proc_infos: [dynamic]ID,
	structs: [dynamic]Struct_Data,
	proc_types: [dynamic]Proc_Data,
	unions: [dynamic]Union_Data,
	array_len_consts: map[string]int,
	const_array_lens: map[string]int,
	// Array lengths of global variables, consulted only by len() folding:
	// `len(global)` is constant but `[global]` is not a valid array length.
	global_array_lens: map[string]int,
	string_consts: map[string]string,
	anon_enum_members: map[ID][]Anon_Enum_Member,
	enum_member_values: map[string]u64,
	enum_key_arena: []u8,
	enum_key_used: int,
	missing_member_positions: [dynamic]int,
	aliases: map[string]ID,
	// `Alias :: Box` where Box is a generic struct/union template: the alias
	// name maps to the canonical template name so instantiations through the
	// alias share the template's type identity (`Alias(int) == Box(int)`).
	generic_template_aliases: map[string]string,
	named_ids: map[string]ID,
	suffix_ids: map[string]ID,
	// find_by_suffix memo (see Suffix_Memo): suffix -> first matching id
	// (INVALID for a miss), valid while the table has memo.count infos; any
	// added type clears it, since ids are append-only and only additions can
	// change a result.
	suffix_memo:     ^Suffix_Memo,
	// Positive memo for find_runtime_context: the Context struct id never
	// changes once found (fields are only ever appended), so a hit is
	// permanent. Misses are not cached - the struct may be incomplete yet.
	runtime_context: ID,
	// One-probe lookup over aliases/named_ids/suffix_ids (see Name_Index).
	name_index:      ^Name_Index,
	// Cached nominal-name-per-ID snapshot shared by Key_Memo instances;
	// invalidated whenever aliases or named_ids are modified.
	nominal_cache: []string,
	nominal_valid: bool,
	pointer_ids: map[ID]ID,
	multi_pointer_ids: map[ID]ID,
	slice_ids: map[ID]ID,
	dynamic_ids: map[ID]ID,
	array_ids: map[int]ID,
	enum_array_ids: map[int]ID,
	bit_set_ids: map[string]ID,
	simd_ids: map[int]ID,
	matrix_ids: map[string]ID,
	map_ids: map[int]ID,
	anon_struct_ids: map[uintptr]ID,
	anon_struct_shapes: map[string]ID,
	anon_union_ids: map[uintptr]ID,
	// Structural identities of anonymous unions (ordered variant ids + flags),
	// so the same written shape resolves to one type.
	anon_union_shapes: map[string]ID,
	anon_enum_ids: map[uintptr]ID,
	// name -> last appended position; validated on read, so stale entries
	// after a resize are harmless.
	// Substitution name -> last stack position. Behind a pointer to a
	// strtab: a Table copy shares the header (like a map header), and the
	// strtab hashes the key once with a cheaper hash than the runtime map.
	int_subst_index: ^strtab.Str_Table(int),
	subst_index:     ^strtab.Str_Table(int),
	// Longest key ever pushed into the substitution stacks (conservative:
	// never shrinks). Names longer than this cannot be in the stack, so the
	// map probe - and hashing the whole name - is skipped.
	int_subst_max_len: int,
	subst_max_len:     int,
	// Value-scope-dependent results for expressions in type position
	// (`type_of(v)`, `[len(v)]T`, `[size_of(v)]T`): sema evaluates them
	// against the live scope and the scope-free type resolver reads them
	// back. Keyed by AST expr address; sema removes the entries it added
	// when the scoped resolution ends.
	scoped_expr_values: map[uintptr]Scoped_Expr_Value,
	// Name of the main package, printed as the qualifier of its types in
	// canonical type names. Display only: not part of any type identity.
	package_name: string,
	// Set on a table copy that must not write shared state (an emission
	// shard, see backend/x64/parallel_emit.odin): type interning then skips
	// its map writes, so the shared maps stay untouched. Such a copy also
	// owns a private infos array.
	frozen: bool,
}

// One evaluated expression in type position. `has_int` distinguishes a
// resolved array length from a type-only entry (the zero int value is a
// valid length).
Scoped_Expr_Value :: struct {
	type:      ID,
	int_value: int,
	has_int:   bool,
}

table_init :: proc(t: ^Table) {
	// Not every caller starts from a zeroed Table (the driver retries a check
	// on the same memory after table_destroy), so per-check memos reset here.
	t.runtime_context = INVALID
	t.aliases = make(map[string]ID, 1024)
	t.enum_member_values = make(map[string]u64)
	t.named_ids = make(map[string]ID, 1024)
	t.suffix_ids = make(map[string]ID, 1024)
	t.pointer_ids = make(map[ID]ID)
	t.multi_pointer_ids = make(map[ID]ID)
	t.slice_ids = make(map[ID]ID)
	t.dynamic_ids = make(map[ID]ID)
	t.array_ids = make(map[int]ID)
	t.enum_array_ids = make(map[int]ID)
	t.bit_set_ids = make(map[string]ID)
	t.simd_ids = make(map[int]ID)
	t.map_ids = make(map[int]ID)
	t.anon_struct_ids = make(map[uintptr]ID)
	t.anon_struct_shapes = make(map[string]ID)
	t.anon_union_ids = make(map[uintptr]ID)
	t.anon_union_shapes = make(map[string]ID)
	t.anon_enum_ids = make(map[uintptr]ID)
	t.scoped_expr_values = make(map[uintptr]Scoped_Expr_Value)
	append_fast(&t.infos, Info{kind = .Invalid, name = "<invalid>"})
	append_fast(&t.infos, Info{kind = .Void, name = "void"})
	append_fast(&t.infos, Info{kind = .Int, size = 8, align = 8, name = "int"})
	append_fast(&t.infos, Info{kind = .Bool, size = 1, align = 1, name = "bool"})
	append_fast(&t.infos, Info{kind = .CString, size = 8, align = 8, name = "cstring"})
	append_fast(&t.infos, Info{kind = .String, size = 16, align = 8, elem = U8, name = "string"})
	append_fast(&t.infos, Info{kind = .U8, size = 1, align = 1, name = "u8"})
	append_fast(&t.infos, Info{kind = .F32, size = 4, align = 4, name = "f32"})
	append_fast(&t.infos, Info{kind = .F64, size = 8, align = 8, name = "f64"})
	append_fast(&t.infos, Info{kind = .I8, size = 1, align = 1, name = "i8"})
	append_fast(&t.infos, Info{kind = .I16, size = 2, align = 2, name = "i16"})
	append_fast(&t.infos, Info{kind = .I32, size = 4, align = 4, name = "i32"})
	append_fast(&t.infos, Info{kind = .I64, size = 8, align = 8, name = "i64"})
	append_fast(&t.infos, Info{kind = .U16, size = 2, align = 2, name = "u16"})
	append_fast(&t.infos, Info{kind = .U32, size = 4, align = 4, name = "u32"})
	append_fast(&t.infos, Info{kind = .U64, size = 8, align = 8, name = "u64"})
	append_fast(&t.infos, Info{kind = .Typeid, size = 8, align = 8, name = "typeid"})
	append_fast(&t.infos, Info{kind = .Rawptr, size = 8, align = 8, name = "rawptr"})
	append_fast(&t.infos, Info{kind = .Any, size = 16, align = 8, name = "any"})
	append_fast(&t.infos, Info{kind = .Complex64, size = 8, align = 4, elem = F32, name = "complex64"})
	append_fast(&t.infos, Info{kind = .Complex128, size = 16, align = 8, elem = F64, name = "complex128"})
	append_fast(&t.infos, Info{kind = .Dynamic, size = 40, align = 8, name = "[dynamic]"})
	append_fast(&t.infos, Info{kind = .Context, size = 8, align = 8, name = "context"})
	{
		scl := add_struct_placeholder(t, "Source_Code_Location")
		sdata := struct_data(t, scl)
		sdata.fields = make([dynamic]Field, 0, 4)
		append_fast(&sdata.fields, Field{name = "file_path", type = STRING, offset = 0})
		append_fast(&sdata.fields, Field{name = "line", type = I32, offset = 16})
		append_fast(&sdata.fields, Field{name = "column", type = I32, offset = 20})
		append_fast(&sdata.fields, Field{name = "procedure", type = STRING, offset = 24})
		sdata.size = 40
		sdata.align = 8
		sdata.complete = true
		sinfo := info_of(t, scl)
		sinfo.size = 40
		sinfo.align = 8
	}
	append_fast(&t.infos, Info{kind = .I128, size = 16, align = 16, name = "i128"})
	append_fast(&t.infos, Info{kind = .U128, size = 16, align = 16, name = "u128"})
	{
		fmf := add_enum(t, "Fast_Math_Flag", INT)
		fmfs := add_named_bit_set(t, "Fast_Math_Flags", fmf, 8)
		_ = fmfs
		if t.aliases == nil {
			t.aliases = make(map[string]ID)
		}
		key1 := make([]u8, len("__builtin$Fast_Math_Flag"))
		copy(key1, "__builtin$Fast_Math_Flag")
		t.aliases[string(key1)] = fmf
		register_suffix_name(t, string(key1), fmf)
		key2 := make([]u8, len("__builtin$Fast_Math_Flags"))
		copy(key2, "__builtin$Fast_Math_Flags")
		t.aliases[string(key2)] = fmfs
		register_suffix_name(t, string(key2), fmfs)
	}
	add_enum_sized(t, "Calling_Convention", U8, 6)
	add_enum_sized(t, "Odin_Arch", INT, 8)
	add_enum_sized(t, "Odin_OS", INT, 12)
	add_enum_sized(t, "Odin_Platform_Subtarget", INT, 5)
	add_enum_sized(t, "Odin_Endian", INT, 2)
	{
		sf := add_enum_sized(t, "Odin_Sanitizer_Flag", U32, 3)
		add_named_bit_set(t, "Odin_Sanitizer_Flags", sf, 32)
	}
	append_fast(&t.infos, Info{kind = .Quaternion64, size = 8, align = 2, elem = F16, name = "quaternion64"})
	append_fast(&t.infos, Info{kind = .Quaternion128, size = 16, align = 4, elem = F32, name = "quaternion128"})
	append_fast(&t.infos, Info{kind = .Quaternion256, size = 32, align = 8, elem = F64, name = "quaternion256"})
	append_fast(&t.infos, Info{kind = .I32, size = 4, align = 4, elem = I32, name = "rune", is_rune = true})
	register_named_type(t, "rune", RUNE)
	append_fast(&t.infos, Info{kind = .F16, size = 2, align = 2, name = "f16"})
	register_named_type(t, "f16", F16)
	append_fast(&t.infos, Info{kind = .String, size = 16, align = 8, elem = U16, name = "string16", string_encoding = 1})
	register_named_type(t, "string16", STRING16)
	append_fast(&t.infos, Info{kind = .CString, size = 8, align = 8, elem = U16, name = "cstring16", string_encoding = 1})
	register_named_type(t, "cstring16", CSTRING16)
	append_fast(&t.infos, Info{kind = .Complex64, size = 4, align = 2, elem = F16, name = "complex32"})
	register_named_type(t, "complex32", COMPLEX32)
	{
		// SysV __va_list_tag used by intrinsics.c_va_list. (After all fixed
		// builtin IDs above so their numbering is preserved.)
		vl := add_struct_placeholder(t, "c_va_list")
		vdata := struct_data(t, vl)
		vdata.fields = make([dynamic]Field, 0, 4)
		append_fast(&vdata.fields, Field{name = "gp_offset", type = U32, offset = 0})
		append_fast(&vdata.fields, Field{name = "fp_offset", type = U32, offset = 4})
		append_fast(&vdata.fields, Field{name = "overflow_arg_area", type = RAWPTR, offset = 8})
		append_fast(&vdata.fields, Field{name = "reg_save_area", type = RAWPTR, offset = 16})
		vdata.size = 24
		vdata.align = 8
		vdata.complete = true
		vinfo := info_of(t, vl)
		vinfo.size = 24
		vinfo.align = 8
		if t.aliases == nil {
			t.aliases = make(map[string]ID)
		}
		key_vl := make([]u8, len("__builtin$c_va_list"))
		copy(key_vl, "__builtin$c_va_list")
		t.aliases[string(key_vl)] = vl
		register_suffix_name(t, string(key_vl), vl)
	}
	// `uint`: the platform-sized unsigned integer, a distinct type from u64
	// that shares its kind and size (like `int` over the signed kinds). It
	// must stay the type appended immediately after c_va_list (ID 44).
	append_fast(&t.infos, Info{kind = .U64, size = 8, align = 8, name = "uint"})
	register_named_type(t, "uint", UINT)
	// `uintptr`: the pointer-sized unsigned integer, another distinct type
	// over the u64 kind (the reference gives it its own typeid too).
	append_fast(&t.infos, Info{kind = .U64, size = 8, align = 8, name = "uintptr"})
	register_named_type(t, "uintptr", ID(len(t.infos) - 1))
	add_endian_type :: proc(t2: ^Table, name: string, underlying: ID, endian: u8) {
		uinfo := info_of(t2, underlying)
		name_copy := make([]u8, len(name))
		copy(name_copy, name)
		owned_name := string(name_copy)
		append_fast(&t2.infos, Info{
			kind = uinfo.kind,
			size = uinfo.size,
			align = uinfo.align,
			elem = underlying,
			name = owned_name,
			owns_name = true,
			endian = endian,
		})
		register_named_type(t2, owned_name, ID(len(t2.infos) - 1))
	}
	add_endian_type(t, "i16le", I16, 1)
	add_endian_type(t, "u16le", U16, 1)
	add_endian_type(t, "i32le", I32, 1)
	add_endian_type(t, "u32le", U32, 1)
	add_endian_type(t, "i64le", I64, 1)
	add_endian_type(t, "u64le", U64, 1)
	add_endian_type(t, "i128le", I128, 1)
	add_endian_type(t, "u128le", U128, 1)
	add_endian_type(t, "i16be", I16, 2)
	add_endian_type(t, "u16be", U16, 2)
	add_endian_type(t, "i32be", I32, 2)
	add_endian_type(t, "u32be", U32, 2)
	add_endian_type(t, "i64be", I64, 2)
	add_endian_type(t, "u64be", U64, 2)
	add_endian_type(t, "i128be", I128, 2)
	add_endian_type(t, "u128be", U128, 2)
	add_endian_type(t, "f16le", F16, 1)
	add_endian_type(t, "f32le", F32, 1)
	add_endian_type(t, "f64le", F64, 1)
	add_endian_type(t, "f16be", F16, 2)
	add_endian_type(t, "f32be", F32, 2)
	add_endian_type(t, "f64be", F64, 2)
	add_enum_sized(t, "Error_Pos_Style", INT, 3)
	add_enum_sized(t, "Odin_Optimization_Mode", INT, 4)
	add_enum_sized(t, "Odin_Build_Mode", INT, 6)
	add_distinct(t, "b8", U8)
	add_distinct(t, "b16", U16)
	add_distinct(t, "b32", U32)
	add_distinct(t, "b64", U64)
	add_enum_sized(t, "Atomic_Memory_Order", INT, 6)
	add_enum_sized(t, "Unroll_Tail", INT, 3)
	add_enum_sized(t, "Futex_Operation", INT, 2)
}

table_destroy :: proc(t: ^Table) {
	t.runtime_context = INVALID
	name_index_destroy(t)
	for &info in t.infos {
		if info.owns_name {
			delete(info.name)
		}
	}
	for _, members in t.anon_enum_members {
		delete(members)
	}
	if t.anon_enum_members != nil {
		delete(t.anon_enum_members)
	}
	if t.enum_member_values != nil {
		delete(t.enum_member_values)
	}
	if t.enum_key_arena != nil {
		delete(t.enum_key_arena)
	}
	if t.array_len_consts != nil {
		delete(t.array_len_consts)
	}
	if t.const_array_lens != nil {
		delete(t.const_array_lens)
	}
	if t.global_array_lens != nil {
		delete(t.global_array_lens)
	}
	if t.string_consts != nil {
		delete(t.string_consts)
	}
	if t.aliases != nil {
		for alias_name in t.aliases {
			delete(alias_name)
		}
		delete(t.aliases)
	}
	if t.generic_template_aliases != nil {
		for name in t.generic_template_aliases {
			delete(name)
		}
		delete(t.generic_template_aliases)
	}
	invalidate_nominal_names(t)
	if t.named_ids != nil { delete(t.named_ids) }
	if t.suffix_ids != nil { delete(t.suffix_ids) }
	if t.suffix_memo != nil {
		if t.suffix_memo.ids != nil { delete(t.suffix_memo.ids) }
		free(t.suffix_memo, runtime.default_allocator())
		t.suffix_memo = nil
	}
	if t.pointer_ids != nil { delete(t.pointer_ids) }
	if t.multi_pointer_ids != nil { delete(t.multi_pointer_ids) }
	if t.slice_ids != nil { delete(t.slice_ids) }
	if t.dynamic_ids != nil { delete(t.dynamic_ids) }
	if t.array_ids != nil { delete(t.array_ids) }
	if t.bit_set_ids != nil { delete(t.bit_set_ids) }
	if t.simd_ids != nil { delete(t.simd_ids) }
	if t.matrix_ids != nil { delete(t.matrix_ids) }
	if t.map_ids != nil { delete(t.map_ids) }
	if t.anon_struct_ids != nil { delete(t.anon_struct_ids) }
	if t.anon_struct_shapes != nil {
		for key in t.anon_struct_shapes {
			delete(key)
		}
		delete(t.anon_struct_shapes)
	}
	if t.anon_union_ids != nil { delete(t.anon_union_ids) }
	if t.anon_union_shapes != nil {
		for shape in t.anon_union_shapes {
			delete(shape)
		}
		delete(t.anon_union_shapes)
	}
	if t.anon_enum_ids != nil { delete(t.anon_enum_ids) }
	if t.iface_generic_templates != nil {
		for _, sig in t.iface_generic_templates {
			for pn in sig.poly_names {
				delete(pn)
			}
			delete(sig.poly_names)
			delete(sig.name)
		}
		for key in t.iface_generic_templates {
			delete(key)
		}
		delete(t.iface_generic_templates)
	}
	if t.iface_generic_insts != nil {
		for key in t.iface_generic_insts {
			delete(key)
		}
		delete(t.iface_generic_insts)
	}
	if t.iface_proc_templates != nil {
		for name, pt in t.iface_proc_templates {
			delete(name)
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
		}
		delete(t.iface_proc_templates)
	}
	if t.iface_const_aliases != nil {
		for name, target in t.iface_const_aliases {
			delete(name)
			delete(target)
		}
		delete(t.iface_const_aliases)
	}
	if t.int_subst_index != nil {
		strtab.destroy(t.int_subst_index)
		free(t.int_subst_index, runtime.default_allocator())
	}
	if t.subst_index != nil {
		strtab.destroy(t.subst_index)
		free(t.subst_index, runtime.default_allocator())
	}
	delete(t.int_subst_names)
	delete(t.int_subst_types)
	delete(t.int_subst_values)
	delete(t.infos)
	for &s in t.structs {
		delete(s.fields)
	}
	delete(t.structs)
	for &pd in t.proc_types {
		delete(pd.params)
		delete(pd.returns)
	}
	delete(t.proc_types)
	for &u in t.unions {
		delete(u.variants)
	}
	delete(t.unions)
	t^ = Table{}
}

@(private)
info_of_out_of_range :: #force_no_inline proc(id: ID, count: int) -> ! {
	panic("type id out of range")
}

info_of :: #force_inline proc(t: ^Table, id: ID) -> ^Info #no_bounds_check {
	// Same check as an assert, but the failure path is out of line: the hot
	// path is one unsigned compare instead of a call to runtime.assert.
	if uint(id) >= uint(len(t.infos)) {
		info_of_out_of_range(id, len(t.infos))
	}
	return &t.infos[id]
}

kind_of :: #force_inline proc(t: ^Table, id: ID) -> Kind {
	return info_of(t, id).kind
}

name_of :: proc(t: ^Table, id: ID) -> string {
	return info_of(t, id).name
}

size_of :: proc(t: ^Table, id: ID) -> int #no_bounds_check {
	if uint(id) == 0 || uint(id) >= uint(len(t.infos)) {
		return 0
	}
	cur := id
	info := &t.infos[cur]
	for info.is_distinct {
		next := info.elem
		if next == cur || next <= 0 { break }
		if uint(next) >= uint(len(t.infos)) { return 0 }
		cur = next
		info = &t.infos[cur]
	}
	if info.kind == .Array {
		return size_of(t, info.elem) * info.array_len
	}
	return info.size
}

align_of :: proc(t: ^Table, id: ID) -> int {
	if uint(id) == 0 || uint(id) >= uint(len(t.infos)) {
		return 1
	}
	cur := id
	info := &t.infos[cur]
	for info.is_distinct {
		next := info.elem
		if next == cur || next <= 0 { break }
		if uint(next) >= uint(len(t.infos)) { return 1 }
		cur = next
		info = &t.infos[cur]
	}
	if info.kind == .Array {
		return align_of(t, info.elem)
	}
	return info.align
}

elem_of :: proc(t: ^Table, id: ID) -> ID {
	return info_of(t, id).elem
}

// find_using_allocator_offset locates the `runtime.Allocator` inside `tid`,
// following `using` struct fields: an explicit allocator argument may be a
// wrapper aggregate whose allocator sits at an offset. Returns the byte offset
// from the start of the value and whether one was found.
find_using_allocator_offset :: proc(t: ^Table, tid, alloc_tid: ID, base: int = 0, depth: int = 0) -> (int, bool) {
	if tid == alloc_tid {
		return base, true
	}
	if depth > 8 || tid == INVALID {
		return 0, false
	}
	cur := tid
	for t != nil && is_distinct(t, cur) {
		cur = elem_of(t, cur)
	}
	if kind_of(t, cur) != .Struct {
		return 0, false
	}
	for f in struct_data(t, cur).fields {
		if !f.is_using {
			continue
		}
		if f.type == alloc_tid {
			return base + f.offset, true
		}
		if sub_off, sub_ok := find_using_allocator_offset(t, f.type, alloc_tid, base + f.offset, depth + 1); sub_ok {
			return sub_off, true
		}
	}
	return 0, false
}

is_aggregate :: proc(t: ^Table, id: ID) -> bool {
	k := kind_of(t, id)
	return k == .Struct || k == .Array || k == .String || k == .Slice || k == .Any || k == .Union || k == .Complex64 || k == .Complex128 || k == .Simd || k == .Dynamic || k == .Map || k == .Quaternion64 || k == .Quaternion128 || k == .Quaternion256 || k == .Matrix || k == .Soa || k == .Soa_Pointer
}

is_two_word_abi :: proc(t: ^Table, id: ID) -> bool {
	k := kind_of(t, id)
	return k == .String || k == .Slice
}

// Number of integer argument/return registers occupied by a value. Strings and
// slices are always two words; structs/arrays use one eightbyte per 8 bytes
// (currently limited to at most two by the semantic checker).
abi_word_count :: proc(t: ^Table, id: ID) -> int {
	k := kind_of(t, id)
	if k == .String || k == .Slice || k == .Any {
		return 2
	}
	if k == .Bit_Set && size_of(t, id) == 16 {
		return 2
	}
	if k == .Struct || k == .Array {
		size := size_of(t, id)
		words := (size + 7) / 8
		if words < 1 {
			words = 1
		}
		return words
	}
	return 1
}

is_integer_kind :: proc(k: Kind) -> bool {
	#partial switch k {
	case .Int, .U8, .I8, .I16, .I32, .I64, .U16, .U32, .U64, .I128, .U128:
		return true
	}
	return false
}

is_integer :: proc(t: ^Table, id: ID) -> bool {
	return is_integer_kind(kind_of(t, id))
}

is_signed_integer :: proc(t: ^Table, id: ID) -> bool {
	k := kind_of(t, id)
	return k == .Int || k == .I8 || k == .I16 || k == .I32 || k == .I64 || k == .I128
}

is_unsigned_integer :: proc(t: ^Table, id: ID) -> bool {
	k := kind_of(t, id)
	return k == .U8 || k == .U16 || k == .U32 || k == .U64 || k == .U128
}

integer_size :: proc(t: ^Table, id: ID) -> int {
	return size_of(t, id)
}

is_quaternion :: proc(t: ^Table, id: ID) -> bool {
	k := kind_of(t, id)
	return k == .Quaternion64 || k == .Quaternion128 || k == .Quaternion256
}

is_complex :: proc(t: ^Table, id: ID) -> bool {
	k := kind_of(t, id)
	return k == .Complex64 || k == .Complex128
}

is_float :: proc(t: ^Table, id: ID) -> bool {
	k := kind_of(t, id)
	return k == .F16 || k == .F32 || k == .F64
}
f16_bits_to_f32_bits :: proc(h: u16) -> u32 {
	sign := u32(h & 0x8000) << 16
	exp := u32((h >> 10) & 0x1F)
	mant := u32(h & 0x3FF)
	if exp == 0 {
		if mant == 0 {
			return sign
		}
		e := i32(-14)
		for (mant & 0x400) == 0 {
			mant <<= 1
			e -= 1
		}
		mant &= 0x3FF
		return sign | (u32(e + 127) << 23) | (mant << 13)
	}
	if exp == 31 {
		return sign | 0x7F800000 | (mant << 13)
	}
	return sign | ((exp + 112) << 23) | (mant << 13)
}

f32_bits_to_f16_bits :: proc(bits: u32) -> u16 {
	sign := u16((bits >> 16) & 0x8000)
	exp := i32((bits >> 23) & 0xFF)
	mant := bits & 0x7FFFFF
	if exp == 255 {
		hm_nan := u16(mant >> 13)
		if mant != 0 && hm_nan == 0 {
			hm_nan = 1
		}
		return sign | 0x7C00 | hm_nan
	}
	if exp == 0 {
		return sign
	}
	ne := exp - 112
	if ne >= 31 {
		return sign | 0x7C00
	}
	if ne <= 0 {
		shift := i32(14) - ne
		if shift > 24 {
			return sign
		}
		full := mant | 0x800000
		mask := (u32(1) << uint(shift)) - 1
		half_way := u32(1) << uint(shift - 1)
		rem := full & mask
		out := full >> uint(shift)
		if rem > half_way || (rem == half_way && (out & 1) != 0) {
			out += 1
		}
		return sign | u16(out)
	}
	hm := (mant + 0xFFF + ((mant >> 13) & 1)) >> 13
	if hm >= 0x400 {
		hm = 0
		ne += 1
		if ne >= 31 {
			return sign | 0x7C00
		}
	}
	return sign | u16(ne << 10) | u16(hm)
}

f64_to_f16_bits :: proc(v: f64) -> u16 {
	return f32_bits_to_f16_bits(transmute(u32)f32(v))
}

f16_bits_to_f64 :: proc(h: u16) -> f64 {
	return f64(transmute(f32)f16_bits_to_f32_bits(h))
}


find_runtime_context :: proc(t: ^Table) -> ID {
	// A found Context is permanent: the id is fixed and fields are only
	// appended, so a cached hit can never become wrong.
	if t.runtime_context != INVALID {
		return t.runtime_context
	}
	for i in FIRST_DYNAMIC ..< len(t.infos) {
		// By reference: Type_Info is large and copying it per entry showed
		// up as memcpy time on OLS-sized programs.
		info := &t.infos[i]
		if info.kind != .Struct || len(info.name) < 8 || info.name[len(info.name)-8:] != "$Context" {
			continue
		}
		data := struct_data(t, ID(i))
		has_assert := false
		has_alloc := false
		for f in data.fields {
			if f.name == "assertion_failure_proc" { has_assert = true }
			if f.name == "allocator" || f.name == "temp_allocator" { has_alloc = true }
		}
		if has_assert && has_alloc {
			t.runtime_context = ID(i)
			return ID(i)
		}
	}
	return INVALID
}

find_by_suffix :: proc(t: ^Table, suffix: string) -> ID #no_bounds_check {
	// The scan is O(types) and most queries miss entirely (the caller is
	// probing for a type that may not exist, e.g. "$Allocator" when the
	// allocator type is an unnamed proc type), so memoize both hits and
	// misses. Ids are append-only: any added type clears the memo. The memo
	// is allocated from the heap and reached through a pointer: the table
	// outlives the request arenas a caller may be running under, and every
	// by-value copy of the table must share the same map header.
	n_infos := len(t.infos)
	start := FIRST_DYNAMIC
	memo := t.suffix_memo
	if memo != nil {
		if e, ok := memo.ids[suffix]; ok {
			if e.id != INVALID {
				return e.id
			}
			if e.next <= n_infos {
				start = e.next
			}
		}
	}
	result := INVALID
	for i in start ..< n_infos {
		name := t.infos[i].name
		if len(name) >= len(suffix) && name[len(name) - len(suffix):] == suffix {
			result = ID(i)
			break
		}
	}
	if memo == nil {
		memo = new(Suffix_Memo, runtime.default_allocator())
		t.suffix_memo = memo
	}
	if memo.ids == nil {
		memo.ids = make(map[string]Suffix_Memo_Entry, runtime.default_allocator())
	}
	memo.ids[suffix] = Suffix_Memo_Entry{id = result, next = -1 if result != INVALID else n_infos}
	return result
}

// --- Name_Index maintenance -------------------------------------------------

@(private)
name_index_set_alias_in :: proc(ix: ^Name_Index, name: string, id: ID) {
	e, _ := strtab.get(&ix.tab, name)
	e.exact = id
	_, _ = strtab.set(&ix.tab, name, e)
}

@(private)
name_index_set_named_in :: proc(ix: ^Name_Index, name: string, id: ID) {
	e, _ := strtab.get(&ix.tab, name)
	// First registration wins (register_named_type never overwrites), and an
	// alias keeps precedence.
	if e.exact == INVALID {
		e.exact = id
	}
	_, _ = strtab.set(&ix.tab, name, e)
}

@(private)
name_index_add_suffix_in :: proc(ix: ^Name_Index, suffix: string, id: ID) {
	e, _ := strtab.get(&ix.tab, suffix)
	if e.suffix_state == .None {
		e.suffix = id
		e.suffix_state = .Unique
	} else {
		e.suffix = INVALID
		e.suffix_state = .Ambiguous
	}
	_, _ = strtab.set(&ix.tab, suffix, e)
}

@(private)
name_index_rebuild :: proc(t: ^Table, ix: ^Name_Index) {
	// The index outlives the request arenas a check may run under (it lives
	// as long as the type table), so its storage is not context-allocated.
	strtab.destroy(&ix.tab)
	strtab.init(&ix.tab, len(t.aliases) + len(t.named_ids) + len(t.suffix_ids) + 16, runtime.default_allocator())
	for name, id in t.aliases {
		name_index_set_alias_in(ix, name, id)
	}
	for name, id in t.named_ids {
		name_index_set_named_in(ix, name, id)
	}
	for name, id in t.suffix_ids {
		e, _ := strtab.get(&ix.tab, name)
		if id < 0 {
			e.suffix = INVALID
			e.suffix_state = .Ambiguous
		} else {
			e.suffix = id
			e.suffix_state = .Unique
		}
		_, _ = strtab.set(&ix.tab, name, e)
	}
	ix.valid = true
}

// name_index returns the up-to-date index, building it from the maps when
// needed. Only lookups call it: the mutation helpers below are no-ops while no
// index exists (the maps are then the only source and a later build sees them).
@(private)
name_index :: proc(t: ^Table) -> ^Name_Index {
	ix := t.name_index
	if ix == nil {
		ix = new(Name_Index, runtime.default_allocator())
		t.name_index = ix
	}
	if !ix.valid {
		name_index_rebuild(t, ix)
	}
	return ix
}

// name_index_invalidate must be called by any writer that changes the name
// maps without going through register_named_type/add_alias/register_suffix_name
// (interface import and merge).
name_index_invalidate :: proc(t: ^Table) {
	if t.name_index != nil {
		t.name_index.valid = false
	}
}

// name_index_set_alias mirrors a direct `t.aliases[name] = id` write (sema
// resolves global and nested type aliases that way).
name_index_set_alias :: proc(t: ^Table, name: string, id: ID) {
	ix := t.name_index
	if ix == nil || !ix.valid {
		return
	}
	name_index_set_alias_in(ix, name, id)
}

@(private)
name_index_destroy :: proc(t: ^Table) {
	if t.name_index != nil {
		strtab.destroy(&t.name_index.tab)
		free(t.name_index, runtime.default_allocator())
		t.name_index = nil
	}
}

register_suffix_name :: proc(t: ^Table, name: string, id: ID) {
	if t.suffix_ids == nil {
		t.suffix_ids = make(map[string]ID)
	}
	ix := t.name_index
	use_ix := ix != nil && ix.valid
	for pos in 0 ..< len(name) {
		if name[pos] == '$' && pos + 1 < len(name) {
			suffix := name[pos + 1:]
			if _, exists := t.suffix_ids[suffix]; exists {
				t.suffix_ids[suffix] = ID(-1)
			} else {
				t.suffix_ids[suffix] = id
			}
			if use_ix {
				name_index_add_suffix_in(ix, suffix, id)
			}
		}
	}
}

invalidate_nominal_names :: #force_inline proc(t: ^Table) {
	if t.nominal_valid {
		delete(t.nominal_cache)
		t.nominal_cache = nil
		t.nominal_valid = false
	}
}

register_named_type :: proc(t: ^Table, name: string, id: ID) {
	if t.named_ids == nil {
		t.named_ids = make(map[string]ID)
	}
	if _, exists := t.named_ids[name]; !exists {
		t.named_ids[name] = id
		invalidate_nominal_names(t)
		if ix := t.name_index; ix != nil && ix.valid {
			name_index_set_named_in(ix, name, id)
		}
	}
	register_suffix_name(t, name, id)
}

find_named_exact :: proc(t: ^Table, name: string) -> ID {
	if name == "Source_Code_Location" {
		return CALLER_LOCATION
	}
	if len(name) > 21 && name[len(name) - 21:] == "$Source_Code_Location" {
		return CALLER_LOCATION
	}
	ix := name_index(t)
	if e, ok := strtab.get(&ix.tab, name); ok {
		return e.exact
	}
	return INVALID
}

find_named :: proc(t: ^Table, name: string) -> ID {
	if name == "Source_Code_Location" {
		return CALLER_LOCATION
	}
	if len(name) > 21 && name[len(name) - 21:] == "$Source_Code_Location" {
		return CALLER_LOCATION
	}
	// No named map: keep the original fallback semantics (the index cannot
	// tell that suffix_ids must not be consulted in that case).
	if t.named_ids == nil {
		if t.aliases != nil {
			if aid, a_ok := t.aliases[name]; a_ok {
				return aid
			}
		}
		return INVALID
	}
	ix := name_index(t)
	if e, ok := strtab.get(&ix.tab, name); ok {
		if e.exact != INVALID {
			return e.exact
		}
		if e.suffix_state == .Unique {
			return e.suffix
		}
	}
	return INVALID
}

add_alias :: proc(t: ^Table, name: string, id: ID) {
	if t.aliases == nil {
		t.aliases = make(map[string]ID)
	}
	if _, exists := t.aliases[name]; exists {
		return
	}
	name_copy := make([]u8, len(name))
	copy(name_copy, name)
	t.aliases[string(name_copy)] = id
	invalidate_nominal_names(t)
	if ix := t.name_index; ix != nil && ix.valid {
		name_index_set_alias_in(ix, string(name_copy), id)
	}
	register_suffix_name(t, string(name_copy), id)
}

lookup_alias :: proc(t: ^Table, name: string) -> (ID, bool) {
	if t.aliases == nil {
		return INVALID, false
	}
	id, ok := t.aliases[name]
	return id, ok
}

is_enum :: proc(t: ^Table, id: ID) -> bool #no_bounds_check {
	return id > 0 && id < ID(len(t.infos)) && t.infos[id].is_enum
}

bitset_elem :: proc(t: ^Table, id: ID) -> ID {
	cur := id
	for is_distinct(t, cur) {
		cur = elem_of(t, cur)
	}
	return elem_of(t, cur)
}

is_distinct :: proc(t: ^Table, id: ID) -> bool #no_bounds_check {
	return id > 0 && id < ID(len(t.infos)) && t.infos[id].is_distinct
}

is_rune :: proc(t: ^Table, id: ID) -> bool #no_bounds_check {
	return id > 0 && id < ID(len(t.infos)) && t.infos[id].is_rune
}

add_distinct :: proc(t: ^Table, name: string, underlying: ID) -> ID {
	name_copy := make([]u8, len(name))
	copy(name_copy, name)
	owned_name := string(name_copy)
	uinfo := info_of(t, underlying)
	append_fast(&t.infos, Info{
		kind = uinfo.kind,
		size = uinfo.size,
		align = uinfo.align,
		elem = underlying,
		name = owned_name,
		owns_name = true,
		is_distinct = true,
		proc_index = uinfo.proc_index,
		key_elem = uinfo.key_elem,
		map_entry = uinfo.map_entry,
		array_len = uinfo.array_len,
		is_sparse = uinfo.is_sparse,
		enum_min_value = uinfo.enum_min_value,
		enum_max_value = uinfo.enum_max_value,
		bitset_lower = uinfo.bitset_lower,
		bitset_upper = uinfo.bitset_upper,
		string_encoding = uinfo.string_encoding,
		mat_rows = uinfo.mat_rows,
		mat_cols = uinfo.mat_cols,
		mat_row_major = uinfo.mat_row_major,
		is_fixed_cap = uinfo.is_fixed_cap,
		soa_kind = uinfo.soa_kind,
		struct_index = uinfo.struct_index,
		union_index = uinfo.union_index,
		endian = uinfo.endian,
	})
	_id := ID(len(t.infos) - 1)
	register_named_type(t, owned_name, _id)
	return _id
}

add_enum :: proc(t: ^Table, name: string, underlying: ID) -> ID {
	name_copy := make([]u8, len(name))
	copy(name_copy, name)
	owned_name := string(name_copy)
	uinfo := info_of(t, underlying)
	append_fast(&t.infos, Info{
		kind = uinfo.kind,
		size = uinfo.size,
		align = uinfo.align,
		elem = underlying,
		name = owned_name,
		owns_name = true,
		is_enum = true,
		endian = uinfo.endian,
	})
	_id := ID(len(t.infos) - 1)
	register_named_type(t, owned_name, _id)
	return _id
}

// add_enum_sized is add_enum for compiler-known builtin enums whose
// members are the sequential values 0..<member_count: it records the
// span in the info (as source-enum registration does) so enumerated
// arrays and the export builtin prefix agree in every fresh table.
// Counts must match the member lists in sema's append_builtin_enum.
add_enum_sized :: proc(t: ^Table, name: string, underlying: ID, member_count: int) -> ID {
	id := add_enum(t, name, underlying)
	info := info_of(t, id)
	info.enum_min_value = 0
	info.enum_max_value = i64(member_count - 1)
	info.array_len = member_count
	return id
}

add_pointer :: proc(t: ^Table, elem: ID) -> ID {
	if t.pointer_ids == nil {
		t.pointer_ids = make(map[ID]ID)
	}
	if id, ok := t.pointer_ids[elem]; ok {
		return id
	}
	ptr_name := fmt.aprintf("^%s", info_of(t, elem).name)
	append_fast(&t.infos, Info{kind = .Pointer, size = 8, align = 8, elem = elem, name = ptr_name, owns_name = true})
	id := ID(len(t.infos) - 1)
	t.pointer_ids[elem] = id
	return id
}

add_array :: proc(t: ^Table, elem: ID, length: int) -> ID {
	if t.array_ids == nil {
		t.array_ids = make(map[int]ID)
	}
	akey := int((i64(elem) << 32) | (i64(length) & 0xffffffff))
	if id, ok := t.array_ids[akey]; ok {
		return id
	}
	einfo := info_of(t, elem)
	arr_name := fmt.aprintf("[%d]%s", length, einfo.name)
	append_fast(&t.infos, Info{
		kind = .Array,
		size = einfo.size * length,
		align = einfo.align,
		elem = elem,
		array_len = length,
		name = arr_name,
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	if !t.frozen {
		t.array_ids[akey] = id
	}
	return id
}

add_enumerated_array :: proc(t: ^Table, elem: ID, index_enum: ID, is_sparse := false) -> ID {
	if t.enum_array_ids == nil {
		t.enum_array_ids = make(map[int]ID)
	}
	length := info_of(t, index_enum).array_len
	akey := (i64(elem) << 32) | (i64(index_enum) & 0xffffffff)
	if is_sparse {
		akey |= i64(1) << 62
	}
	if id, ok := t.enum_array_ids[int(akey)]; ok {
		return id
	}
	einfo := info_of(t, elem)
	arr_name := fmt.aprintf("%s[%s]%s", "#sparse" if is_sparse else "", info_of(t, index_enum).name, einfo.name)
	append_fast(&t.infos, Info{
		kind = .Array,
		size = einfo.size * length,
		align = einfo.align,
		elem = elem,
		key_elem = index_enum,
		array_len = length,
		is_sparse = is_sparse,
		name = arr_name,
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	t.enum_array_ids[int(akey)] = id
	return id
}

add_multi_pointer :: proc(t: ^Table, elem: ID) -> ID {
	if t.multi_pointer_ids == nil {
		t.multi_pointer_ids = make(map[ID]ID)
	}
	if id, ok := t.multi_pointer_ids[elem]; ok {
		return id
	}
	einfo := info_of(t, elem)
	mp_name := fmt.aprintf("[^]%s", einfo.name)
	append_fast(&t.infos, Info{
		kind = .Multi_Pointer,
		size = 8,
		align = 8,
		elem = elem,
		name = mp_name,
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	t.multi_pointer_ids[elem] = id
	return id
}

add_slice :: proc(t: ^Table, elem: ID) -> ID {
	if t.slice_ids == nil {
		t.slice_ids = make(map[ID]ID)
	}
	if id, ok := t.slice_ids[elem]; ok {
		return id
	}
	einfo := info_of(t, elem)
	slice_name := fmt.aprintf("[]%s", einfo.name)
	append_fast(&t.infos, Info{
		kind = .Slice,
		size = 16,
		align = 8,
		elem = elem,
		name = slice_name,
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	t.slice_ids[elem] = id
	return id
}

add_struct_placeholder :: proc(t: ^Table, name: string) -> ID {
	name_copy := make([]u8, len(name))
	copy(name_copy, name)
	owned_name := string(name_copy)
	append_fast(&t.structs, Struct_Data{align = 1})
	append_fast(&t.infos, Info{
		kind = .Struct,
		name = owned_name,
		owns_name = true,
		align = 1,
		struct_index = len(t.structs) - 1,
	})
	_id := ID(len(t.infos) - 1)
	register_named_type(t, owned_name, _id)
	return _id
}

add_named_proc_type :: proc(t: ^Table, name: string, proc_id: ID) -> ID {
	name_copy := make([]u8, len(name))
	copy(name_copy, name)
	owned_name := string(name_copy)
	pinfo := info_of(t, proc_id)
	append_fast(&t.infos, Info{
		kind = .Procedure,
		size = 8,
		align = 8,
		name = owned_name,
		owns_name = true,
		proc_index = pinfo.proc_index,
	})
	_id := ID(len(t.infos) - 1)
	append_fast(&t.proc_infos, _id)
	if owned_name != "proc" {
		register_named_type(t, owned_name, _id)
	}
	return _id
}

proc_data :: proc(t: ^Table, id_in: ID) -> ^Proc_Data {
	id := id_in
	for is_distinct(t, id) {
		id = elem_of(t, id)
	}
	info := info_of(t, id)
	assert(info.kind == .Procedure)
	return &t.proc_types[info.proc_index]
}

is_proc_type :: proc(t: ^Table, id: ID) -> bool #no_bounds_check {
	return id > 0 && id < ID(len(t.infos)) && t.infos[id].kind == .Procedure
}

add_proc_type :: proc(t: ^Table, params: []ID, returns: []ID, is_variadic: bool, is_contextless: bool = false, variadic_elem: ID = INVALID, variadic_index: int = -1, param_names: []string = nil, defaults: []^ast.Expr = nil, is_never: bool = false) -> ID {
	for i in t.proc_infos {
		// A named procedure type (P :: proc(...)) is its own nominal type in
		// the reference compiler: interning the anonymous signature must not
		// resolve to it, or type identity would depend on declaration order.
		if t.infos[i].owns_name {
			continue
		}
		pd := &t.proc_types[t.infos[i].proc_index]
		if pd.is_never != is_never || pd.is_variadic != is_variadic || pd.is_contextless != is_contextless || pd.variadic_elem != variadic_elem || pd.variadic_index != variadic_index || len(pd.params) != len(params) || len(pd.returns) != len(returns) {
			continue
		}
		same := true
		for v, j in params {
			if pd.params[j] != v { same = false; break }
		}
		if !same { continue }
		for v, j in returns {
			if pd.returns[j] != v { same = false; break }
		}
		if same {
			if len(pd.param_names) == 0 && len(param_names) > 0 {
				names_copy := make([]string, len(param_names))
				copy(names_copy, param_names)
				pd.param_names = names_copy
			}
			if pd.defaults == nil && len(defaults) > 0 {
				defaults_copy := make([]^ast.Expr, len(defaults))
				copy(defaults_copy, defaults)
				pd.defaults = defaults_copy
			}
			return ID(i)
		}
	}
	pd_copy: Proc_Data
	pd_copy.is_never = is_never
	pd_copy.is_variadic = is_variadic
	pd_copy.variadic_elem = variadic_elem
	pd_copy.variadic_index = variadic_index
	pd_copy.is_contextless = is_contextless
	if len(param_names) > 0 {
		names_copy := make([]string, len(param_names))
		copy(names_copy, param_names)
		pd_copy.param_names = names_copy
	}
	if len(defaults) > 0 {
		defaults_copy := make([]^ast.Expr, len(defaults))
		copy(defaults_copy, defaults)
		pd_copy.defaults = defaults_copy
	}
	for v in params { append_fast(&pd_copy.params, v) }
	for v in returns { append_fast(&pd_copy.returns, v) }
	append_fast(&t.proc_types, pd_copy)
	append_fast(&t.infos, Info{
		kind = .Procedure,
		size = 8,
		align = 8,
		name = "proc",
		owns_name = false,
		proc_index = len(t.proc_types) - 1,
	})
	_id := ID(len(t.infos) - 1)
	append_fast(&t.proc_infos, _id)
	return _id
}

is_union :: proc(t: ^Table, id: ID) -> bool #no_bounds_check {
	return id > 0 && id < ID(len(t.infos)) && t.infos[id].kind == .Union
}

add_union_placeholder :: proc(t: ^Table, name: string) -> ID {
	name_copy := make([]u8, len(name))
	copy(name_copy, name)
	owned_name := string(name_copy)
	append_fast(&t.unions, Union_Data{align = 1})
	append_fast(&t.infos, Info{
		kind = .Union,
		name = owned_name,
		owns_name = true,
		align = 1,
		union_index = len(t.unions) - 1,
	})
	_id := ID(len(t.infos) - 1)
	register_named_type(t, owned_name, _id)
	return _id
}

union_data :: proc(t: ^Table, id: ID) -> ^Union_Data {
	info := info_of(t, id)
	assert(info.kind == .Union)
	return &t.unions[info.union_index]
}

@(private)
union_align_up :: proc(v, a: int) -> int {
	if a <= 1 {
		return v
	}
	return ((v + a - 1) / a) * a
}

// is_internally_pointer_like mirrors the reference compiler's
// is_type_internally_pointer_like: the type is stored as a single
// pointer-sized word whose zero value means nil. Distinct types count as
// their base type, like the reference's base_type.
is_internally_pointer_like :: proc(t: ^Table, id: ID) -> bool {
	cur := id
	for is_distinct(t, cur) {
		next := elem_of(t, cur)
		if next == cur || next <= 0 {
			return false
		}
		cur = next
	}
	#partial switch info_of(t, cur).kind {
	case .Pointer, .Multi_Pointer, .CString, .Procedure, .Rawptr:
		return true
	}
	return false
}

// union_is_tagless mirrors the reference's is_type_union_maybe_pointer: a
// union with exactly one variant that is internally pointer-like stores no
// tag, just the variant value (nil is the nil pointer).
union_is_tagless :: proc(t: ^Table, id: ID) -> bool {
	if id <= 0 || id >= ID(len(t.infos)) || t.infos[id].kind != .Union {
		return false
	}
	data := union_data(t, id)
	return len(data.variants) == 1 && is_internally_pointer_like(t, data.variants[0])
}

finalize_union_layout :: proc(t: ^Table, id: ID, max_size, max_align: int, no_nil, shared_nil: bool) {
	data := union_data(t, id)
	align := max_align
	if align < 1 {
		align = 1
	}
	if len(data.variants) == 1 && is_internally_pointer_like(t, data.variants[0]) {
		// The reference elides the tag for a single pointer-like variant: the
		// union is the variant value itself and nil is the nil pointer. It
		// still reports the variant block size as the Type_Info tag offset.
		size := union_align_up(max_size, align)
		data.data_size = max_size
		data.tag_offset = max_size
		data.tag_size = 0
		data.no_nil = no_nil
		data.shared_nil = shared_nil
		data.size = size
		data.align = align
		data.complete = true
		info := info_of(t, id)
		info.size = size
		info.align = align
		return
	}
	count := len(data.variants)
	tag_align := 1
	if count >= 256 {
		if count < 65536 {
			tag_align = 2
		} else {
			tag_align = 4
		}
	}
	if max_align > tag_align {
		tag_align = max_align
	}
	tag_size := tag_align
	if tag_size > 8 {
		tag_size = 8
	}
	if tag_size < 1 {
		tag_size = 1
	}
	tag_offset := union_align_up(max_size, tag_size)
	size := tag_offset + tag_size
	size = union_align_up(size, align)
	data.data_size = max_size
	data.tag_offset = tag_offset
	data.tag_size = tag_size
	data.no_nil = no_nil
	data.shared_nil = shared_nil
	data.size = size
	data.align = align
	data.complete = true
	info := info_of(t, id)
	info.size = size
	info.align = align
}

union_tag_for_variant :: proc(t: ^Table, union_id: ID, variant_id: ID) -> (u64, bool) {
	data := union_data(t, union_id)
	tagless := len(data.variants) == 1 && is_internally_pointer_like(t, data.variants[0])
	for v, i in data.variants {
		if v == variant_id {
			if tagless {
				// The tag is not stored; backends derive it from the pointer
				// (nil -> 0, any non-nil value -> 1). Keep the same logical
				// numbering for comparisons, including #no_nil unions.
				return u64(i + 1), true
			}
			if data.no_nil {
				return u64(i), true
			}
			return u64(i + 1), true
		}
	}
	// Fallback: a procedure type that differs only in contextless-ness
	// (e.g. a proc literal's inferred type vs a named proc-type variant)
	// still denotes the same variant.
	if info_of(t, variant_id).kind == .Procedure {
		vpd := &t.proc_types[info_of(t, variant_id).proc_index]
		for v, i in data.variants {
			if info_of(t, v).kind != .Procedure {
				continue
			}
			vpd2 := &t.proc_types[info_of(t, v).proc_index]
			if vpd.is_variadic != vpd2.is_variadic || len(vpd.params) != len(vpd2.params) || len(vpd.returns) != len(vpd2.returns) {
				continue
			}
			same_sig := true
			for pv, j in vpd.params {
				if vpd2.params[j] != pv { same_sig = false; break }
			}
			if same_sig {
				for rv, j in vpd.returns {
					if vpd2.returns[j] != rv { same_sig = false; break }
				}
			}
			if same_sig {
				if tagless {
					return u64(i + 1), true
				}
				if data.no_nil {
					return u64(i), true
				}
				return u64(i + 1), true
			}
		}
	}
	return 0, false
}

// Mirrors the reference compiler's type_has_nil: whether a value of this
// type can be nil. Used to validate #shared_nil union variants.
type_has_nil :: proc(t: ^Table, id_in: ID) -> bool {
	id := id_in
	for is_distinct(t, id) {
		id = elem_of(t, id)
	}
	if is_enum(t, id) {
		return true
	}
	info := info_of(t, id)
	#partial switch info.kind {
	case .Rawptr, .Any, .CString, .Typeid, .Bit_Set, .Slice, .Procedure, .Pointer, .Soa_Pointer, .Multi_Pointer, .Map:
		return true
	case .Dynamic:
		return !info.is_fixed_cap
	case .Union:
		return !union_data(t, id).no_nil
	case .Soa:
		return info.soa_kind == 2 || info.soa_kind == 3
	}
	return false
}

is_bit_set :: proc(t: ^Table, id: ID) -> bool #no_bounds_check {
	return id > 0 && id < ID(len(t.infos)) && t.infos[id].kind == .Bit_Set
}

// Decimal i64 into buf at off, returning the new offset. Used for type-table
// keys, where fmt's runtime format parsing dominates the cost.
@(private)
key_write_i64 :: proc(buf: []u8, off_in: int, v: i64) -> int {
	off := off_in
	uv := u64(v)
	if v < 0 {
		buf[off] = '-'
		off += 1
		uv = u64(-(v + 1)) + 1
	}
	digits := 1
	n := uv
	for n >= 10 {
		n /= 10
		digits += 1
	}
	i := off + digits
	for _ in 0 ..< digits {
		i -= 1
		buf[i] = u8('0' + uv % 10)
		uv /= 10
	}
	return off + digits
}

add_bit_set :: proc(t: ^Table, elem: ID, nbits: int, lower: i64 = 0, upper_in: i64 = 0, has_upper := false, underlying: ID = INVALID) -> ID {
	if t.bit_set_ids == nil {
		t.bit_set_ids = make(map[string]ID)
	}
	upper := upper_in if has_upper else lower + i64(nbits) - 1
	kbuf: [128]u8
	bkey := bit_set_key(kbuf[:], elem, nbits, lower, upper, underlying)
	if id, ok := t.bit_set_ids[bkey]; ok {
		return id
	}
	size := (nbits + 7) / 8
	if size < 1 {
		size = size_of(t, elem)
	}
	align := size
	if underlying != INVALID {
		// An explicit backing type fixes both the size and the alignment
		// (e.g. [6]u64): do not round it to a machine word.
		size = size_of(t, underlying)
		align = align_of(t, underlying)
	} else if size <= 1 {
		size = 1
	} else if size <= 2 {
		size = 2
	} else if size <= 4 {
		size = 4
	} else if size <= 8 {
		size = 8
	} else {
		size = 16
	}
	if underlying == INVALID {
		// The alignment is the rounded size, not the raw byte count: a 21-bit
		// set occupies a u32 and is 4-aligned, not 3-aligned.
		align = size
	}
	append_fast(&t.infos, Info{
		kind = .Bit_Set,
		size = size,
		align = align,
		elem = elem,
		key_elem = underlying,
		array_len = nbits,
		bitset_lower = lower,
		bitset_upper = upper,
		name = "bit_set",
	})
	id := ID(len(t.infos) - 1)
	// The key must outlive the table: it is stored by header, not cloned by
	// the map, and the stack buffer above dies with the call.
	kclone := make([]u8, len(bkey))
	copy(kclone, bkey)
	t.bit_set_ids[string(kclone)] = id
	return id
}

// bit_set_key is the structural identity of a bit set (element type, bit
// count, member range and optional backing type); shared by the anonymous and
// the named constructors so both intern to the same type.
@(private)
bit_set_key :: proc(kbuf: []u8, elem: ID, nbits: int, lower: i64, upper: i64, underlying: ID) -> string {
	koff := 0
	koff = key_write_i64(kbuf, koff, i64(elem))
	kbuf[koff] = '/'; koff += 1
	koff = key_write_i64(kbuf, koff, i64(nbits))
	kbuf[koff] = '/'; koff += 1
	koff = key_write_i64(kbuf, koff, lower)
	kbuf[koff] = '/'; koff += 1
	koff = key_write_i64(kbuf, koff, upper)
	kbuf[koff] = '/'; koff += 1
	koff = key_write_i64(kbuf, koff, i64(underlying))
	return string(kbuf[:koff])
}

add_named_bit_set :: proc(t: ^Table, name: string, elem: ID, nbits: int, lower: i64 = 0, upper_in: i64 = 0, has_upper := false, underlying: ID = INVALID) -> ID {
	name_copy := make([]u8, len(name))
	copy(name_copy, name)
	owned_name := string(name_copy)
	upper := upper_in if has_upper else lower + i64(nbits) - 1
	// A named bit set is an alias of its structural type, exactly like the
	// anonymous form: reuse an interned one instead of creating a second type
	// for the same declaration (`X :: bit_set[E]` and a field `bit_set[E]`
	// must share one ID).
	if t.bit_set_ids == nil {
		t.bit_set_ids = make(map[string]ID)
	}
	kbuf_nb: [128]u8
	bkey_nb := bit_set_key(kbuf_nb[:], elem, nbits, lower, upper, underlying)
	if id_nb, ok_nb := t.bit_set_ids[bkey_nb]; ok_nb {
		register_named_type(t, owned_name, id_nb)
		return id_nb
	}
	size := (nbits + 7) / 8
	if size < 1 {
		size = info_of(t, elem).size
	}
	align := size
	if underlying != INVALID {
		// An explicit backing type fixes both the size and the alignment
		// (e.g. [6]u64): do not round it to a machine word.
		size = size_of(t, underlying)
		align = align_of(t, underlying)
	} else if size <= 1 {
		size = 1
	} else if size <= 2 {
		size = 2
	} else if size <= 4 {
		size = 4
	} else if size <= 8 {
		size = 8
	} else {
		size = 16
	}
	if underlying == INVALID {
		// See add_bit_set: the alignment is the rounded size.
		align = size
	}
	append_fast(&t.infos, Info{
		kind = .Bit_Set,
		size = size,
		align = align,
		elem = elem,
		key_elem = underlying,
		array_len = nbits,
		bitset_lower = lower,
		bitset_upper = upper,
		name = owned_name,
		owns_name = true,
	})
	_id := ID(len(t.infos) - 1)
	register_named_type(t, owned_name, _id)
	kclone_nb := make([]u8, len(bkey_nb))
	copy(kclone_nb, bkey_nb)
	t.bit_set_ids[string(kclone_nb)] = _id
	return _id
}

is_simd :: proc(t: ^Table, id: ID) -> bool #no_bounds_check {
	return id > 0 && id < ID(len(t.infos)) && t.infos[id].kind == .Simd
}

add_simd :: proc(t: ^Table, elem: ID, lanes: int) -> ID {
	if t.simd_ids == nil {
		t.simd_ids = make(map[int]ID)
	}
	skey := int((i64(elem) << 32) | (i64(lanes) & 0xffffffff))
	if id, ok := t.simd_ids[skey]; ok {
		return id
	}
	size := size_of(t, elem) * lanes
	append_fast(&t.infos, Info{
		kind = .Simd,
		size = size,
		align = size,
		elem = elem,
		array_len = lanes,
		name = fmt.aprintf("#simd[%d]%s", lanes, name_of(t, elem)),
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	if !t.frozen {
		t.simd_ids[skey] = id
	}
	return id
}

matrix_align_of :: proc(t: ^Table, elem: ID, rows: int, cols: int, row_major: bool) -> int {
	run_elems := rows if !row_major else cols
	run_bytes := run_elems * size_of(t, elem)
	al := size_of(t, elem)
	a := al
	for a < 16 && run_bytes > 0 && run_bytes % (a * 2) == 0 {
		a *= 2
	}
	if a > 16 { a = 16 }
	if a < al { a = al }
	return a
}

// matrix_is_simdable mirrors the reference's lb_is_matrix_simdable for the
// amd64 target: the element type decides (never complex, never f16 on amd64,
// never a non-native endian type), the matrix must be 16-byte aligned and not
// odd-by-odd, and a row-major matrix is excluded unless ignore_layout is set.
// It picks the reference's SIMD matrix product, whose dot products reduce
// pairwise instead of sequentially.
matrix_is_simdable :: proc(t: ^Table, id: ID, ignore_layout: bool) -> bool {
	base := strip_distinct(t, id)
	info := info_of(t, base)
	if is_complex(t, info.elem) {
		return false
	}
	if info_of(t, info.elem).endian == 2 {
		// Non-native (big) endianness on the little-endian target.
		return false
	}
	if kind_of(t, info.elem) == .F16 {
		return false
	}
	if align_of(t, id) < 16 {
		return false
	}
	if (info.mat_rows & 1) == 1 && (info.mat_cols & 1) == 1 {
		return false
	}
	if info.mat_row_major && !ignore_layout {
		return false
	}
	return true
}

add_matrix :: proc(t: ^Table, elem: ID, rows: int, cols: int, row_major: bool) -> ID {
	if t.matrix_ids == nil {
		t.matrix_ids = make(map[string]ID)
	}
	key := fmt.aprintf("%d/%d/%d/%v", int(elem), rows, cols, row_major)
	defer delete(key)
	if id, ok := t.matrix_ids[key]; ok {
		return id
	}
	size := size_of(t, elem) * rows * cols
	al := matrix_align_of(t, elem, rows, cols, row_major)
	append_fast(&t.infos, Info{
		kind = .Matrix,
		size = size,
		align = al,
		elem = elem,
		array_len = rows * cols,
		mat_rows = rows,
		mat_cols = cols,
		mat_row_major = row_major,
		name = fmt.aprintf("matrix[%d, %d]%s", rows, cols, name_of(t, elem)),
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	key_copy := make([]u8, len(key))
	copy(key_copy, key)
	t.matrix_ids[string(key_copy)] = id
	return id
}

add_named_simd :: proc(t: ^Table, name: string, elem: ID, lanes: int) -> ID {
	name_copy := make([]u8, len(name))
	copy(name_copy, name)
	owned_name := string(name_copy)
	size := size_of(t, elem) * lanes
	append_fast(&t.infos, Info{
		kind = .Simd,
		size = size,
		align = size,
		elem = elem,
		array_len = lanes,
		name = owned_name,
		owns_name = true,
	})
	_id := ID(len(t.infos) - 1)
	register_named_type(t, owned_name, _id)
	return _id
}

fixed_cap_len_offset :: proc(t: ^Table, elem: ID, cap: int) -> int {
	elem_size := size_of(t, elem)
	raw := cap * elem_size
	return (raw + 7) &~ 7
}

// fixed_cap_layout returns the size and alignment of a fixed-capacity
// dynamic array: the element storage, the length field, padded to the array's
// own alignment (a 16-aligned element rounds the tail up).
fixed_cap_layout :: proc(t: ^Table, elem: ID, cap: int) -> (size, align: int) {
	len_off := fixed_cap_len_offset(t, elem, cap)
	align = align_of(t, elem)
	if align < 8 { align = 8 }
	raw := len_off + 8
	size = (raw + align - 1) &~ (align - 1)
	return
}

add_fixed_dynamic :: proc(t: ^Table, elem: ID, cap: int) -> ID {
	for id in 0 ..< len(t.infos) {
		info_f := &t.infos[id]
		if info_f.kind == .Dynamic && info_f.is_fixed_cap && info_f.elem == elem && info_f.array_len == cap {
			return ID(id)
		}
	}
	einfo := info_of(t, elem)
	al := align_of(t, elem)
	if al < 8 { al = 8 }
	dyn_name := fmt.aprintf("[dynamic; %d]%s", cap, einfo.name)
	size, _ := fixed_cap_layout(t, elem, cap)
	append_fast(&t.infos, Info{
		kind = .Dynamic,
		size = size,
		align = al,
		elem = elem,
		array_len = cap,
		is_fixed_cap = true,
		name = dyn_name,
		owns_name = true,
	})
	return ID(len(t.infos) - 1)
}


Soa_Leaf :: struct {
	name: string,
	type: ID,
	elem_offset: int,
}

soa_flatten_fields :: proc(t: ^Table, elem: ID) -> []Soa_Leaf {
	out := make([dynamic]Soa_Leaf, 0, 4)
	base := elem
	for is_distinct(t, base) {
		base = elem_of(t, base)
	}
	if kind_of(t, base) == .Struct {
		sdata := struct_data(t, base)
		for f in sdata.fields {
			ft_base := f.type
			for is_distinct(t, ft_base) {
				ft_base = elem_of(t, ft_base)
			}
			is_split := false
			for i in 0 ..< len(f.tag) - 8 {
				if f.tag[i:i+9] == "soa_split" { is_split = true; break }
			}
			if is_split && kind_of(t, ft_base) == .Struct {
				subs := soa_flatten_fields(t, ft_base)
				for sub in subs {
					append_fast(&out, Soa_Leaf{name = fmt.aprintf("%s.%s", f.name, sub.name), type = sub.type, elem_offset = f.offset + sub.elem_offset})
				}
				delete(subs)
			} else if is_split && kind_of(t, ft_base) == .Array {
				ainfo := info_of(t, ft_base)
				fsz := size_of(t, ainfo.elem)
				for lane in 0 ..< ainfo.array_len {
					lane_name: string
					if lane == 0 { lane_name = "x" } else if lane == 1 { lane_name = "y" } else if lane == 2 { lane_name = "z" } else if lane == 3 { lane_name = "w" } else { lane_name = fmt.aprintf("%d", lane) }
					append_fast(&out, Soa_Leaf{name = fmt.aprintf("%s.%s", f.name, lane_name), type = ainfo.elem, elem_offset = f.offset + lane * fsz})
				}
			} else {
				append_fast(&out, Soa_Leaf{name = f.name, type = f.type, elem_offset = f.offset})
			}
		}
	} else if kind_of(t, base) == .Array {
		ainfo := info_of(t, base)
		fsz := size_of(t, ainfo.elem)
		for lane in 0 ..< ainfo.array_len {
			lane_name: string
			if lane == 0 { lane_name = "x" } else if lane == 1 { lane_name = "y" } else if lane == 2 { lane_name = "z" } else if lane == 3 { lane_name = "w" } else { lane_name = fmt.aprintf("%d", lane) }
			append_fast(&out, Soa_Leaf{name = lane_name, type = ainfo.elem, elem_offset = lane * fsz})
		}
	}
	return out[:]
}

// soa_unzip_result_types returns the result types of `soa_unzip` on an #soa
// slice: one slice per element field, or the #soa slice view of a #soa_split
// field's columns. The returned slice is owned by the caller.
soa_unzip_result_types :: proc(t: ^Table, soa_slice: ID) -> []ID {
	info := info_of(t, soa_slice)
	elem := info.elem
	elem_base := elem
	for is_distinct(t, elem_base) {
		elem_base = elem_of(t, elem_base)
	}
	out := make([dynamic]ID, 0, 4)
	if kind_of(t, elem_base) == .Struct {
		for f in struct_data(t, elem_base).fields {
			is_split := false
			for i in 0 ..< len(f.tag) - 8 {
				if f.tag[i:i+9] == "soa_split" {
					is_split = true
					break
				}
			}
			if is_split {
				append_fast(&out, add_soa(t, f.type, 2, 0))
			} else {
				append_fast(&out, add_slice(t, f.type))
			}
		}
	} else {
		append_fast(&out, add_slice(t, elem))
	}
	return out[:]
}

// SOA subkinds: 1=Fixed, 2=Slice, 3=Dynamic, 4=Fixed_Capacity_Dynamic

// The inline columns of `#soa[N]T` and `#soa[dynamic; N]T` are staggered by the
// rule of `_soa_layout` for `#soa[dynamic]T`: a column starting within 128
// bytes of an earlier one, modulo 4 KiB, moves forward to a 128-byte boundary
// that does not. A column moves at most its own size, and only the first 32
// move. Mirrors the reference's soa_stagger_column.
@(private)
soa_stagger_column :: proc(offsets: []int, index: int, offset_in: int, align: int, size: int) -> int {
	PERIOD :: 4096
	SLOT :: 128
	if index >= PERIOD / SLOT {
		return offset_in
	}
	step := max(align, SLOT)
	limit := min(size, PERIOD)
	start := offset_in
	offset := offset_in
	i := 0
	for i < index {
		apart := offset - offsets[i]
		residue := apart % PERIOD
		if apart >= PERIOD - SLOT && (residue < SLOT || residue > PERIOD - SLOT) {
			offset = (offset + 1 + step - 1) &~ (step - 1)
			if offset - start > limit {
				return start
			}
			i = -1 // the moved column could now collide with an earlier one
		}
		i += 1
	}
	return offset
}

soa_rebuild_fields :: proc(t: ^Table, id: ID) {
	info := info_of(t, id)
	elem_base := id
	_ = elem_base
	elem := info.elem
	elem_base2 := elem
	for is_distinct(t, elem_base2) {
		elem_base2 = elem_of(t, elem_base2)
	}
	leaves := soa_flatten_fields(t, elem_base2)
	defer delete(leaves)
	data := &t.structs[info.struct_index]
	clear(&data.fields)
	ncols := len(leaves)
	size := 0
	align := 8
	if info.soa_kind == 1 || info.soa_kind == 4 {
		offset := 0
		max_align := 1
		stagger_offsets := make([]int, ncols)
		defer delete(stagger_offsets)
		for leaf, li in leaves {
			ct := add_array(t, leaf.type, info.array_len)
			calign := align_of(t, ct)
			if calign > max_align { max_align = calign }
			offset = (offset + calign - 1) &~ (calign - 1)
			offset = soa_stagger_column(stagger_offsets, li, offset, calign, size_of(t, ct))
			stagger_offsets[li] = offset
			append_fast(&data.fields, Field{name = leaf.name, type = ct, offset = offset})
			offset += size_of(t, ct)
		}
		if info.soa_kind == 1 {
			size = (offset + max_align - 1) &~ (max_align - 1)
			align = max_align
		} else {
			len_off := (offset + 7) &~ 7
			size = len_off + 8
			align = max_align if max_align > 8 else 8
		}
	} else if info.soa_kind == 2 {
		for leaf, ci in leaves {
			ct := add_multi_pointer(t, leaf.type)
			append_fast(&data.fields, Field{name = leaf.name, type = ct, offset = ci * 8})
		}
		size = ncols * 8 + 8
		align = 8
	} else {
		for leaf, ci in leaves {
			ct := add_multi_pointer(t, leaf.type)
			append_fast(&data.fields, Field{name = leaf.name, type = ct, offset = ci * 8})
		}
		size = ncols * 8 + 32
		align = 8
	}
	if info.soa_kind == 2 {
		append_fast(&data.fields, Field{name = "__$len", type = INT, offset = ncols * 8})
	} else if info.soa_kind == 3 {
		append_fast(&data.fields, Field{name = "__$len", type = INT, offset = ncols * 8})
		append_fast(&data.fields, Field{name = "__$cap", type = INT, offset = ncols * 8 + 8})
		alloc_tid_f := find_by_suffix(t, "$Allocator")
		if alloc_tid_f == INVALID { alloc_tid_f = INT }
		append_fast(&data.fields, Field{name = "allocator", type = alloc_tid_f, offset = ncols * 8 + 16})
	} else if info.soa_kind == 4 {
		append_fast(&data.fields, Field{name = "__$len", type = INT, offset = size - 8})
	}
	data.size = size
	data.align = align
	info.size = size
	info.align = align
	if kind_of(t, elem_base2) == .Struct {
		data.complete = struct_data(t, elem_base2).complete
	} else {
		data.complete = true
	}
}

// soa_data_current returns a SOA type's struct data, rebuilding its columns
// first when the element type was completed after the SOA type was created
// (the layout is built lazily, like unions).
soa_data_current :: proc(t: ^Table, id: ID) -> ^Struct_Data {
	info := info_of(t, id)
	if !t.structs[info.struct_index].complete {
		soa_rebuild_fields(t, id)
	}
	return &t.structs[info.struct_index]
}

add_soa :: proc(t: ^Table, elem: ID, soa_kind: u8, n: int) -> ID {
	for id in 0 ..< len(t.infos) {
		inf := &t.infos[id]
		if inf.kind == .Soa && inf.elem == elem && inf.soa_kind == soa_kind && inf.array_len == n {
			if !t.structs[inf.struct_index].complete {
				soa_rebuild_fields(t, ID(id))
			}
			return ID(id)
		}
	}
	kind_name := "fixed" if soa_kind == 1 else "slice" if soa_kind == 2 else "dynamic" if soa_kind == 3 else "fixed_capacity_dynamic"
	dyn_name := fmt.aprintf("#soa[%s]%s", kind_name, info_of(t, elem).name)
	if soa_kind == 1 {
		dyn_name = fmt.aprintf("#soa[%d]%s", n, info_of(t, elem).name)
	} else if soa_kind == 4 {
		dyn_name = fmt.aprintf("#soa[dynamic; %d]%s", n, info_of(t, elem).name)
	}
	append_fast(&t.structs, Struct_Data{complete = false})
	struct_idx := len(t.structs) - 1
	append_fast(&t.infos, Info{
		kind = .Soa,
		size = 0,
		align = 8,
		elem = elem,
		array_len = n,
		soa_kind = soa_kind,
		struct_index = struct_idx,
		name = dyn_name,
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	soa_rebuild_fields(t, id)
	return id
}

add_soa_pointer :: proc(t: ^Table, soa_type: ID) -> ID {
	for id in 0 ..< len(t.infos) {
		inf := &t.infos[id]
		if inf.kind == .Soa_Pointer && inf.elem == soa_type {
			return ID(id)
		}
	}
	dyn_name := fmt.aprintf("#soa^%s", info_of(t, soa_type).name)
	append_fast(&t.infos, Info{
		kind = .Soa_Pointer,
		size = 16,
		align = 8,
		elem = soa_type,
		name = dyn_name,
		owns_name = true,
	})
	return ID(len(t.infos) - 1)
}

soa_col_count :: proc(t: ^Table, id: ID) -> int {
	info := info_of(t, id)
	total := len(t.structs[info.struct_index].fields)
	if info.soa_kind == 2 || info.soa_kind == 4 {
		return total - 1
	}
	if info.soa_kind == 3 {
		return total - 3
	}
	return total
}

soa_len_offset :: proc(t: ^Table, id: ID) -> int {
	info := info_of(t, id)
	for f in t.structs[info.struct_index].fields {
		if f.name == "__$len" {
			return f.offset
		}
	}
	return soa_col_count(t, id) * 8
}

soa_cap_offset :: proc(t: ^Table, id: ID) -> int {
	info := info_of(t, id)
	for f in t.structs[info.struct_index].fields {
		if f.name == "__$cap" {
			return f.offset
		}
	}
	return soa_len_offset(t, id) + 8
}

add_dynamic :: proc(t: ^Table, elem: ID) -> ID {
	if t.dynamic_ids == nil {
		t.dynamic_ids = make(map[ID]ID)
	}
	if id, ok := t.dynamic_ids[elem]; ok {
		return id
	}
	einfo := info_of(t, elem)
	dyn_name := fmt.aprintf("[dynamic]%s", einfo.name)
	append_fast(&t.infos, Info{
		kind = .Dynamic,
		size = 40,
		align = 8,
		elem = elem,
		name = dyn_name,
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	t.dynamic_ids[elem] = id
	return id
}

add_map :: proc(t: ^Table, key: ID, value: ID) -> ID {
	if t.map_ids == nil {
		t.map_ids = make(map[int]ID)
	}
	mkey := int((i64(key) << 32) | (i64(value) & 0xffffffff))
	if id, ok := t.map_ids[mkey]; ok {
		return id
	}
	kinfo := info_of(t, key)
	vinfo := info_of(t, value)
	ksize := size_of(t, key)
	kalign := align_of(t, key)
	vsize := size_of(t, value)
	valign := align_of(t, value)
	value_off := (ksize + valign - 1) / valign * valign if valign > 0 else ksize
	used_off := value_off + vsize
	max_align := kalign
	if valign > max_align {
		max_align = valign
	}
	if max_align < 1 {
		max_align = 1
	}
	entry_size := (used_off + 1 + max_align - 1) / max_align * max_align
	entry := add_struct_placeholder(t, "map_entry")
	edata := struct_data(t, entry)
	edata.fields = make([dynamic]Field, 0, 3)
	append_fast(&edata.fields, Field{name = "key", type = key, offset = 0})
	append_fast(&edata.fields, Field{name = "value", type = value, offset = value_off})
	append_fast(&edata.fields, Field{name = "used", type = BOOL, offset = used_off})
	edata.size = entry_size
	edata.align = max_align
	edata.complete = true
	einfo2 := info_of(t, entry)
	einfo2.size = entry_size
	einfo2.align = max_align
	map_name := fmt.aprintf("map[%s]%s", kinfo.name, vinfo.name)
	append_fast(&t.infos, Info{
		kind = .Map,
		size = 32,
		align = 8,
		elem = value,
		key_elem = key,
		map_entry = entry,
		name = map_name,
		owns_name = true,
	})
	id := ID(len(t.infos) - 1)
	t.map_ids[mkey] = id
	return id
}

lookup_string_subst :: proc(t: ^Table, name: string) -> (string, bool) {
	for i := len(t.string_subst_names) - 1; i >= 0; i -= 1 {
		if t.string_subst_names[i] == name {
			return t.string_subst_values[i], true
		}
	}
	// Fall back to $-prefixed and segment forms (mangled references).
	for i := len(t.string_subst_names) - 1; i >= 0; i -= 1 {
		sn := t.string_subst_names[i]
		base_sn := sn
		if len(base_sn) > 0 && base_sn[0] == '$' {
			base_sn = base_sn[1:]
		}
		if base_sn == name {
			return t.string_subst_values[i], true
		}
	}
	return "", false
}

lookup_subst :: proc(t: ^Table, name: string) -> (ID, bool) {
	if p := subst_pos(t, name); p >= 0 {
		return t.subst_ids[p], true
	}
	return INVALID, false
}

@(private)
subst_pos :: proc(t: ^Table, name: string) -> int {
	if len(name) > t.subst_max_len {
		return -1
	}
	// The stack is LIFO: the newest entries are the likely hits, and a few
	// string compares are much cheaper than hashing a mangled name.
	short := len(t.subst_names)
	if short > 4 { short = 4 }
	for k in 1 ..= short {
		i := len(t.subst_names) - k
		if t.subst_names[i] == name {
			return i
		}
	}
	if t.subst_index == nil {
		if len(t.subst_names) == 0 {
			return -1
		}
		t.subst_index = new(strtab.Str_Table(int), runtime.default_allocator())
		strtab.init(t.subst_index, len(t.subst_names), runtime.default_allocator())
		for n, i in t.subst_names {
			_, _ = strtab.set(t.subst_index, n, i)
		}
	}
	if p, ok := strtab.get(t.subst_index, name); ok {
		if p >= 0 && p < len(t.subst_names) && t.subst_names[p] == name {
			return p
		}
	} else {
		return -1
	}
	for i := len(t.subst_names) - 1; i >= 0; i -= 1 {
		if t.subst_names[i] == name {
			_, _ = strtab.set(t.subst_index, name, i)
			return i
		}
	}
	return -1
}

push_subst :: proc(t: ^Table, name: string, id: ID) {
	append_fast(&t.subst_names, name)
	append_fast(&t.subst_ids, id)
	if len(name) > t.subst_max_len {
		t.subst_max_len = len(name)
	}
	if t.subst_index == nil {
		t.subst_index = new(strtab.Str_Table(int), runtime.default_allocator())
		strtab.init(t.subst_index, 16, runtime.default_allocator())
	}
	_, _ = strtab.set(t.subst_index, name, len(t.subst_names) - 1)
}

lookup_int_subst :: #force_inline proc(t: ^Table, name: string) -> (int, bool) #no_bounds_check {
	if p := int_subst_pos(t, name); p >= 0 {
		return t.int_subst_values[p], true
	}
	// Mangled references (__pkgN$NAME) match substitutions registered
	// under the plain ($NAME) or bare (NAME) poly parameter name.
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '$' {
			seg := name[i + 1:]
			if p := int_subst_pos(t, seg); p >= 0 {
				return t.int_subst_values[p], true
			}
			// The '$'-prefixed probe can only hit when some pushed name is
			// at least this long; skipping it otherwise also skips the
			// buffer allocation.
			if 1 + len(seg) <= t.int_subst_max_len {
				sbuf: [64]u8
				if 1 + len(seg) <= len(sbuf) {
					sbuf[0] = '$'
					copy(sbuf[1:], seg)
					if p := int_subst_pos(t, string(sbuf[:1 + len(seg)])); p >= 0 {
						return t.int_subst_values[p], true
					}
				} else {
					dseg := make([]u8, 1 + len(seg))
					dseg[0] = '$'
					copy(dseg[1:], seg)
					p := int_subst_pos(t, string(dseg))
					delete(dseg)
					if p >= 0 {
						return t.int_subst_values[p], true
					}
				}
			}
			break
		}
	}
	return 0, false
}

// Probes the '$'-prefixed form of a substitution name using the caller's
// scratch buffer, falling back to the heap only for names that do not fit.
lookup_dollar_int :: proc(t: ^Table, name: string, scratch: []u8) -> (int, bool) {
	if 1 + len(name) <= len(scratch) {
		scratch[0] = '$'
		copy(scratch[1:], name)
		return lookup_int_subst(t, string(scratch[:1 + len(name)]))
	}
	buf := make([]u8, 1 + len(name))
	buf[0] = '$'
	copy(buf[1:], name)
	v, ok := lookup_int_subst(t, string(buf))
	delete(buf)
	return v, ok
}

// Position of the last entry named `name`, or -1. The index map is only a
// hint: positions are immutable once appended and resizes only truncate, so
// a validated hit is always the last occurrence and a stale entry just
// falls back to the scan.
@(private)
int_subst_pos :: proc(t: ^Table, name: string) -> int #no_bounds_check {
	if len(name) > t.int_subst_max_len {
		return -1
	}
	// The stack is LIFO: the newest entries are the likely hits, and a few
	// string compares are much cheaper than hashing a mangled name.
	short := len(t.int_subst_names)
	if short > 4 { short = 4 }
	for k in 1 ..= short {
		i := len(t.int_subst_names) - k
		if t.int_subst_names[i] == name {
			return i
		}
	}
	if t.int_subst_index == nil {
		if len(t.int_subst_names) == 0 {
			return -1
		}
		// Build the full index once: every later append updates it, and
		// truncating resizes only leave stale (validated-away) entries.
		t.int_subst_index = new(strtab.Str_Table(int), runtime.default_allocator())
		strtab.init(t.int_subst_index, len(t.int_subst_names), runtime.default_allocator())
		for n, i in t.int_subst_names {
			_, _ = strtab.set(t.int_subst_index, n, i)
		}
	}
	if p, ok := strtab.get(t.int_subst_index, name); ok {
		if p >= 0 && p < len(t.int_subst_names) && t.int_subst_names[p] == name {
			return p
		}
		// Stale after a truncating resize: fall through to the scan.
	} else {
		// Every appended name is in the map, so a miss means absent.
		return -1
	}
	for i := len(t.int_subst_names) - 1; i >= 0; i -= 1 {
		if t.int_subst_names[i] == name {
			_, _ = strtab.set(t.int_subst_index, name, i)
			return i
		}
	}
	return -1
}

@(private)
int_subst_type_pos :: proc(t: ^Table, name: string) -> int {
	p := int_subst_pos(t, name)
	if p < 0 {
		return -1
	}
	if p < len(t.int_subst_types) {
		return p
	}
	// Lengths should stay parallel; keep the original skip semantics if not.
	for i := len(t.int_subst_names) - 1; i >= 0; i -= 1 {
		if t.int_subst_names[i] == name && i < len(t.int_subst_types) {
			return i
		}
	}
	return -1
}

push_int_subst :: proc(t: ^Table, name: string, type_id: ID, value: int) {
	// Redundant shadowing entry: lookups already see this value and type,
	// so pushing it again is unobservable and only makes the stack longer.
	if p := int_subst_pos(t, name); p >= 0 && t.int_subst_values[p] == value && p < len(t.int_subst_types) && t.int_subst_types[p] == type_id {
		return
	}
	append_fast(&t.int_subst_names, name)
	append_fast(&t.int_subst_types, type_id)
	append_fast(&t.int_subst_values, value)
	if len(name) > t.int_subst_max_len {
		t.int_subst_max_len = len(name)
	}
	if t.int_subst_index == nil {
		t.int_subst_index = new(strtab.Str_Table(int), runtime.default_allocator())
		strtab.init(t.int_subst_index, 16, runtime.default_allocator())
	}
	_, _ = strtab.set(t.int_subst_index, name, len(t.int_subst_names) - 1)
}

lookup_int_subst_type :: proc(t: ^Table, name: string) -> (ID, bool) {
	if p := int_subst_type_pos(t, name); p >= 0 {
		return t.int_subst_types[p], t.int_subst_types[p] != INVALID
	}
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '$' {
			seg := name[i + 1:]
			if p := int_subst_type_pos(t, seg); p >= 0 {
				return t.int_subst_types[p], t.int_subst_types[p] != INVALID
			}
			if 1 + len(seg) <= t.int_subst_max_len {
				sbuf: [64]u8
				if 1 + len(seg) <= len(sbuf) {
					sbuf[0] = '$'
					copy(sbuf[1:], seg)
					if p := int_subst_type_pos(t, string(sbuf[:1 + len(seg)])); p >= 0 {
						return t.int_subst_types[p], t.int_subst_types[p] != INVALID
					}
				} else {
					dseg := make([]u8, 1 + len(seg))
					dseg[0] = '$'
					copy(dseg[1:], seg)
					p := int_subst_type_pos(t, string(dseg))
					delete(dseg)
					if p >= 0 {
						return t.int_subst_types[p], t.int_subst_types[p] != INVALID
					}
				}
			}
			break
		}
	}
	return INVALID, false
}

// One probe for callers that need both the value and its annotated type.
lookup_int_subst_value_type :: proc(t: ^Table, name: string) -> (value: int, type_id: ID, ok: bool) {
	p := int_subst_pos(t, name)
	if p < 0 {
		return 0, INVALID, false
	}
	value = t.int_subst_values[p]
	if p < len(t.int_subst_types) {
		type_id = t.int_subst_types[p]
	} else if p2 := int_subst_type_pos(t, name); p2 >= 0 {
		type_id = t.int_subst_types[p2]
	}
	return value, type_id, true
}

struct_data :: proc(t: ^Table, id: ID) -> ^Struct_Data {
	info := info_of(t, id)
	assert(info.kind == .Struct || info.kind == .Soa)
	return &t.structs[info.struct_index]
}
