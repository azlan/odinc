// Export data: a versioned, flag-gated serialization of the persistent state
// of a types.Table (the "checked interface" of a package).
//
// This is the first slice of the per-package checked interface cache described
// in docs/export_data_design.md. It serializes the whole table, not a package
// delta: the importer requires its table to be a prefix of the exported state
// (a freshly initialized table is the builtin prefix), verifies that prefix,
// and appends the rest. That keeps type IDs identical without any relocation
// and proves the format can round-trip real checked tables.
//
// Format (little-endian):
//
//	header: magic[8] "ODINXD01", u16 version, u16 flags
//	core payload:
//	  infos (u32 count, then each Info)
//	  structs, proc_types, unions, proc_infos
//	  interning and constant maps (sorted by key: deterministic output)
//	  missing_member_positions
//	sections: repeated (u16 id, u32 length, bytes) until end of input
//
// The section list after the core payload lets a newer writer append data an
// older reader can skip. Flags gate fields inside the core payload, so an
// unknown flag bit is rejected rather than misread (the pkgbits approach: bump
// the version for incompatible layout changes, use flags/sections for additive
// ones).
//
// Not serialized (documented in the design doc):
//   - per-AST-pointer caches (anon_struct_ids, anon_union_ids, anon_enum_ids),
//   - per-session state (substitution stacks and their indexes, generic
//     instantiation caches, generic_struct_lookup),
//   - generic struct/union templates, which point into the AST; a package
//     interface must carry the AST (or a serialized template form) alongside
//     the type table. export_table rejects a table that has them.

package types

import "core:strings"
import "core:slice"

Export_Error :: enum {
	None,
	Bad_Magic,
	Unsupported_Version,
	Unsupported_Flags,
	Truncated,
	Corrupt,
	// The target table is not a prefix of the exported state (it holds
	// unrelated types, or builtin state that does not match this compiler).
	Prefix_Mismatch,
	// The table holds state this format version cannot represent (generic
	// struct/union templates, which are AST-backed).
	Unsupported_State,
}

EXPORT_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'X', 'D', '0', '1'}
EXPORT_FORMAT_VERSION :: u16(1)
EXPORT_HEADER_SIZE :: 12
EXPORT_SECTION_HEADER_SIZE :: 6
EXPORT_FLAGS_SUPPORTED :: u16(0)

// ---------------------------------------------------------------------------
// Writer primitives
// ---------------------------------------------------------------------------

@(private)
ew_u8 :: proc(w: ^[dynamic]u8, v: u8) {
	append(w, v)
}

@(private)
ew_u16 :: proc(w: ^[dynamic]u8, v: u16) {
	for i in 0 ..< 2 {
		append(w, u8(v >> uint(i * 8)))
	}
}

@(private)
ew_u32 :: proc(w: ^[dynamic]u8, v: u32) {
	for i in 0 ..< 4 {
		append(w, u8(v >> uint(i * 8)))
	}
}

@(private)
ew_u64 :: proc(w: ^[dynamic]u8, v: u64) {
	for i in 0 ..< 8 {
		append(w, u8(v >> uint(i * 8)))
	}
}

@(private)
ew_i64 :: proc(w: ^[dynamic]u8, v: i64) {
	ew_u64(w, u64(v))
}

@(private)
ew_int :: proc(w: ^[dynamic]u8, v: int) {
	ew_i64(w, i64(v))
}

@(private)
ew_bool :: proc(w: ^[dynamic]u8, v: bool) {
	ew_u8(w, 1 if v else 0)
}

@(private)
ew_id :: proc(w: ^[dynamic]u8, v: ID) {
	ew_u32(w, u32(v))
}

@(private)
ew_string :: proc(w: ^[dynamic]u8, s: string) {
	ew_u32(w, u32(len(s)))
	append(w, ..transmute([]u8)s)
}

// ---------------------------------------------------------------------------
// Reader primitives
// ---------------------------------------------------------------------------

@(private)
Export_Reader :: struct {
	data: []u8,
	pos:  int,
	err:  Export_Error,
}

@(private)
er_failed :: proc(r: ^Export_Reader) -> bool {
	return r.err != .None
}

@(private)
er_u8 :: proc(r: ^Export_Reader) -> u8 {
	if r.err != .None {
		return 0
	}
	if r.pos < 0 || r.pos + 1 > len(r.data) {
		r.err = .Truncated
		return 0
	}
	v := r.data[r.pos]
	r.pos += 1
	return v
}

@(private)
er_u16 :: proc(r: ^Export_Reader) -> u16 {
	v := u16(0)
	for i in 0 ..< 2 {
		v |= u16(er_u8(r)) << uint(i * 8)
	}
	return v
}

@(private)
er_u32 :: proc(r: ^Export_Reader) -> u32 {
	v := u32(0)
	for i in 0 ..< 4 {
		v |= u32(er_u8(r)) << uint(i * 8)
	}
	return v
}

@(private)
er_u64 :: proc(r: ^Export_Reader) -> u64 {
	v := u64(0)
	for i in 0 ..< 8 {
		v |= u64(er_u8(r)) << uint(i * 8)
	}
	return v
}

@(private)
er_i64 :: proc(r: ^Export_Reader) -> i64 {
	return i64(er_u64(r))
}

@(private)
er_int :: proc(r: ^Export_Reader) -> int {
	return int(er_i64(r))
}

@(private)
er_bool :: proc(r: ^Export_Reader) -> bool {
	return er_u8(r) != 0
}

@(private)
er_id :: proc(r: ^Export_Reader) -> ID {
	return ID(er_u32(r))
}

@(private)
er_string :: proc(r: ^Export_Reader) -> string {
	n := int(er_u32(r))
	if r.err != .None {
		return ""
	}
	if n < 0 || n > len(r.data) - r.pos {
		r.err = .Truncated
		return ""
	}
	s := string(r.data[r.pos:r.pos + n])
	r.pos += n
	return s
}

// Counts are bounded by the remaining input (every entry is at least one
// byte), so corrupt data cannot trigger an absurd allocation.
@(private)
er_count :: proc(r: ^Export_Reader) -> int {
	n := int(er_u32(r))
	if r.err != .None {
		return 0
	}
	if n < 0 || n > len(r.data) - r.pos {
		r.err = .Corrupt
		return 0
	}
	return n
}

// ---------------------------------------------------------------------------
// Export
// ---------------------------------------------------------------------------

@(private)
ew_info :: proc(w: ^[dynamic]u8, info: Info) {
	ew_u8(w, u8(info.kind))
	ew_int(w, info.size)
	ew_int(w, info.align)
	ew_id(w, info.elem)
	ew_id(w, info.key_elem)
	ew_id(w, info.map_entry)
	ew_int(w, info.array_len)
	ew_bool(w, info.is_sparse)
	ew_i64(w, info.enum_min_value)
	ew_i64(w, info.enum_max_value)
	ew_i64(w, info.bitset_lower)
	ew_i64(w, info.bitset_upper)
	ew_u8(w, info.string_encoding)
	ew_int(w, info.mat_rows)
	ew_int(w, info.mat_cols)
	ew_bool(w, info.mat_row_major)
	ew_bool(w, info.is_fixed_cap)
	ew_u8(w, info.soa_kind)
	ew_int(w, info.struct_index)
	ew_int(w, info.proc_index)
	ew_int(w, info.union_index)
	ew_string(w, info.name)
	ew_bool(w, info.is_enum)
	ew_bool(w, info.is_distinct)
	ew_bool(w, info.is_rune)
	ew_u8(w, info.endian)
}

@(private)
ew_struct_data :: proc(w: ^[dynamic]u8, sd: Struct_Data) {
	ew_u32(w, u32(len(sd.fields)))
	for f in sd.fields {
		ew_string(w, f.name)
		ew_id(w, f.type)
		ew_int(w, f.offset)
		ew_bool(w, f.is_using)
		ew_bool(w, f.is_subtype)
		ew_string(w, f.tag)
	}
	ew_int(w, sd.size)
	ew_int(w, sd.align)
	ew_bool(w, sd.complete)
	ew_bool(w, sd.is_raw_union)
	ew_bool(w, sd.is_packed)
	ew_int(w, sd.align_override)
}

@(private)
ew_proc_data :: proc(w: ^[dynamic]u8, pd: Proc_Data) {
	ew_u32(w, u32(len(pd.params)))
	for v in pd.params {
		ew_id(w, v)
	}
	ew_u32(w, u32(len(pd.returns)))
	for v in pd.returns {
		ew_id(w, v)
	}
	ew_u32(w, u32(len(pd.param_names)))
	for s in pd.param_names {
		ew_string(w, s)
	}
	ew_bool(w, pd.is_variadic)
	ew_bool(w, pd.is_contextless)
	ew_id(w, pd.variadic_elem)
	ew_int(w, pd.variadic_index)
}

@(private)
ew_union_data :: proc(w: ^[dynamic]u8, ud: Union_Data) {
	ew_u32(w, u32(len(ud.variants)))
	for v in ud.variants {
		ew_id(w, v)
	}
	ew_int(w, ud.size)
	ew_int(w, ud.align)
	ew_int(w, ud.data_size)
	ew_int(w, ud.tag_offset)
	ew_int(w, ud.tag_size)
	ew_bool(w, ud.no_nil)
	ew_bool(w, ud.shared_nil)
	ew_bool(w, ud.complete)
}

@(private)
ew_map_string_id :: proc(w: ^[dynamic]u8, m: map[string]ID) {
	ew_u32(w, u32(len(m)))
	if len(m) == 0 {
		return
	}
	keys := make([]string, len(m))
	defer delete(keys)
	i := 0
	for k in m {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)
	for k in keys {
		ew_string(w, k)
		ew_id(w, m[k])
	}
}

@(private)
ew_map_id_id :: proc(w: ^[dynamic]u8, m: map[ID]ID) {
	ew_u32(w, u32(len(m)))
	if len(m) == 0 {
		return
	}
	keys := make([]ID, len(m))
	defer delete(keys)
	i := 0
	for k in m {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)
	for k in keys {
		ew_id(w, k)
		ew_id(w, m[k])
	}
}

@(private)
ew_map_int_id :: proc(w: ^[dynamic]u8, m: map[int]ID) {
	ew_u32(w, u32(len(m)))
	if len(m) == 0 {
		return
	}
	keys := make([]int, len(m))
	defer delete(keys)
	i := 0
	for k in m {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)
	for k in keys {
		ew_int(w, k)
		ew_id(w, m[k])
	}
}

@(private)
ew_map_string_int :: proc(w: ^[dynamic]u8, m: map[string]int) {
	ew_u32(w, u32(len(m)))
	if len(m) == 0 {
		return
	}
	keys := make([]string, len(m))
	defer delete(keys)
	i := 0
	for k in m {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)
	for k in keys {
		ew_string(w, k)
		ew_int(w, m[k])
	}
}

@(private)
ew_map_string_string :: proc(w: ^[dynamic]u8, m: map[string]string) {
	ew_u32(w, u32(len(m)))
	if len(m) == 0 {
		return
	}
	keys := make([]string, len(m))
	defer delete(keys)
	i := 0
	for k in m {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)
	for k in keys {
		ew_string(w, k)
		ew_string(w, m[k])
	}
}

@(private)
ew_map_string_u64 :: proc(w: ^[dynamic]u8, m: map[string]u64) {
	ew_u32(w, u32(len(m)))
	if len(m) == 0 {
		return
	}
	keys := make([]string, len(m))
	defer delete(keys)
	i := 0
	for k in m {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)
	for k in keys {
		ew_string(w, k)
		ew_u64(w, m[k])
	}
}

@(private)
ew_map_id_members :: proc(w: ^[dynamic]u8, m: map[ID][]Anon_Enum_Member) {
	ew_u32(w, u32(len(m)))
	if len(m) == 0 {
		return
	}
	keys := make([]ID, len(m))
	defer delete(keys)
	i := 0
	for k in m {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)
	for k in keys {
		ew_id(w, k)
		members := m[k]
		ew_u32(w, u32(len(members)))
		for member in members {
			ew_string(w, member.name)
			ew_u64(w, member.value)
		}
	}
}

// export_table serializes the persistent state of t. The returned bytes are
// owned by the caller (free with delete). It fails with .Unsupported_State
// when the table holds AST-backed generic templates, which belong to the
// package AST interface rather than the type table.
export_table :: proc(t: ^Table) -> (data: []u8, err: Export_Error) {
	if len(t.generic_structs) > 0 || len(t.generic_unions) > 0 {
		return nil, .Unsupported_State
	}
	w: [dynamic]u8
	for b in EXPORT_MAGIC {
		append(&w, b)
	}
	ew_u16(&w, EXPORT_FORMAT_VERSION)
	ew_u16(&w, 0)

	ew_u32(&w, u32(len(t.infos)))
	for info in t.infos {
		ew_info(&w, info)
	}

	ew_u32(&w, u32(len(t.structs)))
	for sd in t.structs {
		ew_struct_data(&w, sd)
	}
	ew_u32(&w, u32(len(t.proc_types)))
	for pd in t.proc_types {
		ew_proc_data(&w, pd)
	}
	ew_u32(&w, u32(len(t.unions)))
	for ud in t.unions {
		ew_union_data(&w, ud)
	}

	ew_u32(&w, u32(len(t.proc_infos)))
	for id in t.proc_infos {
		ew_id(&w, id)
	}

	ew_map_string_id(&w, t.aliases)
	ew_map_string_id(&w, t.named_ids)
	ew_map_string_id(&w, t.suffix_ids)
	ew_map_id_id(&w, t.pointer_ids)
	ew_map_id_id(&w, t.multi_pointer_ids)
	ew_map_id_id(&w, t.slice_ids)
	ew_map_id_id(&w, t.dynamic_ids)
	ew_map_int_id(&w, t.array_ids)
	ew_map_int_id(&w, t.enum_array_ids)
	ew_map_string_id(&w, t.bit_set_ids)
	ew_map_int_id(&w, t.simd_ids)
	ew_map_string_id(&w, t.matrix_ids)
	ew_map_int_id(&w, t.map_ids)
	ew_map_string_id(&w, t.anon_struct_shapes)
	ew_map_string_int(&w, t.array_len_consts)
	ew_map_string_int(&w, t.const_array_lens)
	ew_map_string_string(&w, t.string_consts)
	ew_map_string_u64(&w, t.enum_member_values)
	ew_map_id_members(&w, t.anon_enum_members)

	ew_u32(&w, u32(len(t.missing_member_positions)))
	for pos in t.missing_member_positions {
		ew_int(&w, pos)
	}

	// v0 writes no trailing sections.
	return w[:], .None
}

// ---------------------------------------------------------------------------
// Import
// ---------------------------------------------------------------------------

@(private)
er_info :: proc(r: ^Export_Reader) -> Info {
	info: Info
	k := er_u8(r)
	if r.err != .None {
		return info
	}
	if k > u8(Kind.Soa_Pointer) {
		r.err = .Corrupt
		return info
	}
	info.kind = Kind(k)
	info.size = er_int(r)
	info.align = er_int(r)
	info.elem = er_id(r)
	info.key_elem = er_id(r)
	info.map_entry = er_id(r)
	info.array_len = er_int(r)
	info.is_sparse = er_bool(r)
	info.enum_min_value = er_i64(r)
	info.enum_max_value = er_i64(r)
	info.bitset_lower = er_i64(r)
	info.bitset_upper = er_i64(r)
	info.string_encoding = er_u8(r)
	info.mat_rows = er_int(r)
	info.mat_cols = er_int(r)
	info.mat_row_major = er_bool(r)
	info.is_fixed_cap = er_bool(r)
	info.soa_kind = er_u8(r)
	info.struct_index = er_int(r)
	info.proc_index = er_int(r)
	info.union_index = er_int(r)
	info.name = er_string(r)
	info.is_enum = er_bool(r)
	info.is_distinct = er_bool(r)
	info.is_rune = er_bool(r)
	info.endian = er_u8(r)
	return info
}

@(private)
er_struct_data :: proc(r: ^Export_Reader) -> Struct_Data {
	sd: Struct_Data
	n := er_count(r)
	fields := make([dynamic]Field, 0, n)
	for _ in 0 ..< n {
		f: Field
		f.name = er_string(r)
		f.type = er_id(r)
		f.offset = er_int(r)
		f.is_using = er_bool(r)
		f.is_subtype = er_bool(r)
		f.tag = er_string(r)
		if r.err != .None {
			break
		}
		append(&fields, f)
	}
	sd.fields = fields
	sd.size = er_int(r)
	sd.align = er_int(r)
	sd.complete = er_bool(r)
	sd.is_raw_union = er_bool(r)
	sd.is_packed = er_bool(r)
	sd.align_override = er_int(r)
	return sd
}

@(private)
er_proc_data :: proc(r: ^Export_Reader) -> Proc_Data {
	pd: Proc_Data
	n_params := er_count(r)
	params := make([dynamic]ID, 0, n_params)
	for _ in 0 ..< n_params {
		v := er_id(r)
		if r.err != .None {
			break
		}
		append(&params, v)
	}
	pd.params = params
	n_returns := er_count(r)
	returns := make([dynamic]ID, 0, n_returns)
	for _ in 0 ..< n_returns {
		v := er_id(r)
		if r.err != .None {
			break
		}
		append(&returns, v)
	}
	pd.returns = returns
	n_names := er_count(r)
	names := make([]string, n_names)
	kept := 0
	for i in 0 ..< n_names {
		s := er_string(r)
		if r.err != .None {
			break
		}
		names[i] = s
		kept += 1
	}
	pd.param_names = names[:kept]
	pd.is_variadic = er_bool(r)
	pd.is_contextless = er_bool(r)
	pd.variadic_elem = er_id(r)
	pd.variadic_index = er_int(r)
	return pd
}

@(private)
er_union_data :: proc(r: ^Export_Reader) -> Union_Data {
	ud: Union_Data
	n := er_count(r)
	variants := make([dynamic]ID, 0, n)
	for _ in 0 ..< n {
		v := er_id(r)
		if r.err != .None {
			break
		}
		append(&variants, v)
	}
	ud.variants = variants
	ud.size = er_int(r)
	ud.align = er_int(r)
	ud.data_size = er_int(r)
	ud.tag_offset = er_int(r)
	ud.tag_size = er_int(r)
	ud.no_nil = er_bool(r)
	ud.shared_nil = er_bool(r)
	ud.complete = er_bool(r)
	return ud
}

@(private)
info_semantically_equal :: proc(a, b: Info) -> bool {
	x := a
	y := b
	// Ownership of names is reconstituted on import, not part of the type.
	x.owns_name = false
	y.owns_name = false
	return x == y
}

@(private)
field_equal :: proc(a, b: Field) -> bool {
	return a.name == b.name && a.type == b.type && a.offset == b.offset &&
	       a.is_using == b.is_using && a.is_subtype == b.is_subtype && a.tag == b.tag
}

@(private)
struct_data_equal :: proc(a, b: Struct_Data) -> bool {
	if len(a.fields) != len(b.fields) || a.size != b.size || a.align != b.align ||
	   a.complete != b.complete || a.is_raw_union != b.is_raw_union ||
	   a.is_packed != b.is_packed || a.align_override != b.align_override {
		return false
	}
	for i in 0 ..< len(a.fields) {
		if !field_equal(a.fields[i], b.fields[i]) {
			return false
		}
	}
	return true
}

@(private)
proc_data_equal :: proc(a, b: Proc_Data) -> bool {
	if len(a.params) != len(b.params) || len(a.returns) != len(b.returns) ||
	   len(a.param_names) != len(b.param_names) || a.is_variadic != b.is_variadic ||
	   a.is_contextless != b.is_contextless || a.variadic_elem != b.variadic_elem ||
	   a.variadic_index != b.variadic_index {
		return false
	}
	for i in 0 ..< len(a.params) {
		if a.params[i] != b.params[i] {
			return false
		}
	}
	for i in 0 ..< len(a.returns) {
		if a.returns[i] != b.returns[i] {
			return false
		}
	}
	for i in 0 ..< len(a.param_names) {
		if a.param_names[i] != b.param_names[i] {
			return false
		}
	}
	return true
}

@(private)
union_data_equal :: proc(a, b: Union_Data) -> bool {
	if len(a.variants) != len(b.variants) || a.size != b.size || a.align != b.align ||
	   a.data_size != b.data_size || a.tag_offset != b.tag_offset ||
	   a.tag_size != b.tag_size || a.no_nil != b.no_nil ||
	   a.shared_nil != b.shared_nil || a.complete != b.complete {
		return false
	}
	for i in 0 ..< len(a.variants) {
		if a.variants[i] != b.variants[i] {
			return false
		}
	}
	return true
}

@(private)
clone_struct_data :: proc(sd: ^Struct_Data) {
	fields := make([dynamic]Field, len(sd.fields))
	for f, i in sd.fields {
		fields[i] = Field{
			name       = strings.clone(f.name),
			type       = f.type,
			offset     = f.offset,
			is_using   = f.is_using,
			is_subtype = f.is_subtype,
			tag        = strings.clone(f.tag),
		}
	}
	sd.fields = fields
}

@(private)
clone_proc_data :: proc(pd: ^Proc_Data) {
	params := make([dynamic]ID, len(pd.params))
	for v, i in pd.params {
		params[i] = v
	}
	pd.params = params
	returns := make([dynamic]ID, len(pd.returns))
	for v, i in pd.returns {
		returns[i] = v
	}
	pd.returns = returns
	names := make([]string, len(pd.param_names))
	for s, i in pd.param_names {
		names[i] = strings.clone(s)
	}
	pd.param_names = names
}

@(private)
clone_union_data :: proc(ud: ^Union_Data) {
	variants := make([dynamic]ID, len(ud.variants))
	for v, i in ud.variants {
		variants[i] = v
	}
	ud.variants = variants
}

@(private)
import_enum_key :: proc(t: ^Table, key: string) -> string {
	need := len(key)
	if t.enum_key_arena == nil || t.enum_key_used + need > len(t.enum_key_arena) {
		grown := make([]u8, (t.enum_key_used + need) * 2 + 1024)
		if t.enum_key_used > 0 {
			copy(grown, t.enum_key_arena[:t.enum_key_used])
		}
		// The old arena is intentionally leaked: earlier keys point into it
		// (same policy as sema.enum_member_key).
		t.enum_key_arena = grown
	}
	start := t.enum_key_used
	copy(t.enum_key_arena[start:start + need], key)
	t.enum_key_used += need
	return string(t.enum_key_arena[start:start + need])
}

@(private)
er_map_string_id :: proc(r: ^Export_Reader, dst: ^map[string]ID) -> bool {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_string(r)
		v := er_id(r)
		if r.err != .None {
			return false
		}
		if existing, ok := dst[k]; ok {
			if existing != v {
				return false
			}
		} else {
			dst[strings.clone(k)] = v
		}
	}
	return true
}

@(private)
er_map_id_id :: proc(r: ^Export_Reader, dst: ^map[ID]ID) -> bool {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_id(r)
		v := er_id(r)
		if r.err != .None {
			return false
		}
		if existing, ok := dst[k]; ok {
			if existing != v {
				return false
			}
		} else {
			dst[k] = v
		}
	}
	return true
}

@(private)
er_map_int_id :: proc(r: ^Export_Reader, dst: ^map[int]ID) -> bool {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_int(r)
		v := er_id(r)
		if r.err != .None {
			return false
		}
		if existing, ok := dst[k]; ok {
			if existing != v {
				return false
			}
		} else {
			dst[k] = v
		}
	}
	return true
}

@(private)
er_map_string_int :: proc(r: ^Export_Reader, dst: ^map[string]int) -> bool {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_string(r)
		v := er_int(r)
		if r.err != .None {
			return false
		}
		if existing, ok := dst[k]; ok {
			if existing != v {
				return false
			}
		} else {
			dst[strings.clone(k)] = v
		}
	}
	return true
}

@(private)
er_map_string_string :: proc(r: ^Export_Reader, dst: ^map[string]string) -> bool {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_string(r)
		v := er_string(r)
		if r.err != .None {
			return false
		}
		if existing, ok := dst[k]; ok {
			if existing != v {
				return false
			}
		} else {
			dst[strings.clone(k)] = strings.clone(v)
		}
	}
	return true
}

@(private)
er_map_string_u64 :: proc(r: ^Export_Reader, t: ^Table) -> bool {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_string(r)
		v := er_u64(r)
		if r.err != .None {
			return false
		}
		if existing, ok := t.enum_member_values[k]; ok {
			if existing != v {
				return false
			}
		} else {
			key := import_enum_key(t, k)
			t.enum_member_values[key] = v
		}
	}
	return true
}

@(private)
er_map_id_members :: proc(r: ^Export_Reader, dst: ^map[ID][]Anon_Enum_Member) -> bool {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_id(r)
		m := er_count(r)
		members := make([]Anon_Enum_Member, m)
		for i in 0 ..< m {
			members[i].name = er_string(r)
			members[i].value = er_u64(r)
			if r.err != .None {
				break
			}
		}
		if r.err != .None {
			delete(members)
			return false
		}
		if existing, ok := dst[k]; ok {
			if len(existing) != len(members) {
				delete(members)
				return false
			}
			same := true
			for i in 0 ..< len(members) {
				if existing[i].name != members[i].name || existing[i].value != members[i].value {
					same = false
					break
				}
			}
			delete(members)
			if !same {
				return false
			}
		} else {
			for &member in members {
				member.name = strings.clone(member.name)
			}
			dst[k] = members[:]
		}
	}
	return true
}

// import_table merges an export into t. t must be a prefix of the exported
// state: a freshly initialized table (the builtin prefix) satisfies this, and
// importing the same data twice is idempotent. All imported strings are copied,
// so the input buffer may be freed afterwards.
import_table :: proc(t: ^Table, data: []u8) -> Export_Error {
	if len(data) < EXPORT_HEADER_SIZE {
		return .Truncated
	}
	magic := EXPORT_MAGIC
	for i in 0 ..< 8 {
		if data[i] != magic[i] {
			return .Bad_Magic
		}
	}
	r: Export_Reader
	r.data = data
	r.pos = 8
	version := er_u16(&r)
	flags := er_u16(&r)
	if version != EXPORT_FORMAT_VERSION {
		return .Unsupported_Version
	}
	if flags &~ EXPORT_FLAGS_SUPPORTED != 0 {
		return .Unsupported_Flags
	}

	n_infos := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	if n_infos < len(t.infos) {
		return .Prefix_Mismatch
	}
	for i in 0 ..< n_infos {
		info := er_info(&r)
		if er_failed(&r) {
			return r.err
		}
		if i < len(t.infos) {
			if !info_semantically_equal(info, t.infos[i]) {
				return .Prefix_Mismatch
			}
		} else {
			info.name = strings.clone(info.name)
			info.owns_name = true
			append(&t.infos, info)
		}
	}

	n_structs := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	if n_structs < len(t.structs) {
		return .Prefix_Mismatch
	}
	for i in 0 ..< n_structs {
		sd := er_struct_data(&r)
		if er_failed(&r) {
			return r.err
		}
		if i < len(t.structs) {
			if !struct_data_equal(sd, t.structs[i]) {
				return .Prefix_Mismatch
			}
			delete(sd.fields)
		} else {
			clone_struct_data(&sd)
			append(&t.structs, sd)
		}
	}

	n_proc_types := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	if n_proc_types < len(t.proc_types) {
		return .Prefix_Mismatch
	}
	for i in 0 ..< n_proc_types {
		pd := er_proc_data(&r)
		if er_failed(&r) {
			return r.err
		}
		if i < len(t.proc_types) {
			if !proc_data_equal(pd, t.proc_types[i]) {
				return .Prefix_Mismatch
			}
			delete(pd.params)
			delete(pd.returns)
			delete(pd.param_names)
		} else {
			clone_proc_data(&pd)
			append(&t.proc_types, pd)
		}
	}

	n_unions := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	if n_unions < len(t.unions) {
		return .Prefix_Mismatch
	}
	for i in 0 ..< n_unions {
		ud := er_union_data(&r)
		if er_failed(&r) {
			return r.err
		}
		if i < len(t.unions) {
			if !union_data_equal(ud, t.unions[i]) {
				return .Prefix_Mismatch
			}
			delete(ud.variants)
		} else {
			clone_union_data(&ud)
			append(&t.unions, ud)
		}
	}

	n_proc_infos := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	if n_proc_infos < len(t.proc_infos) {
		return .Prefix_Mismatch
	}
	for i in 0 ..< n_proc_infos {
		id := er_id(&r)
		if er_failed(&r) {
			return r.err
		}
		if i < len(t.proc_infos) {
			if t.proc_infos[i] != id {
				return .Prefix_Mismatch
			}
		} else {
			append(&t.proc_infos, id)
		}
	}

	if !er_map_string_id(&r, &t.aliases) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_id(&r, &t.named_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_id(&r, &t.suffix_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_id_id(&r, &t.pointer_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_id_id(&r, &t.multi_pointer_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_id_id(&r, &t.slice_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_id_id(&r, &t.dynamic_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_int_id(&r, &t.array_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_int_id(&r, &t.enum_array_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_id(&r, &t.bit_set_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_int_id(&r, &t.simd_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_id(&r, &t.matrix_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_int_id(&r, &t.map_ids) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_id(&r, &t.anon_struct_shapes) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_int(&r, &t.array_len_consts) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_int(&r, &t.const_array_lens) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_string(&r, &t.string_consts) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_string_u64(&r, t) { return .Prefix_Mismatch if r.err == .None else r.err }
	if !er_map_id_members(&r, &t.anon_enum_members) { return .Prefix_Mismatch if r.err == .None else r.err }

	n_positions := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	if n_positions < len(t.missing_member_positions) {
		return .Prefix_Mismatch
	}
	for i in 0 ..< n_positions {
		pos := er_int(&r)
		if er_failed(&r) {
			return r.err
		}
		if i < len(t.missing_member_positions) {
			if t.missing_member_positions[i] != pos {
				return .Prefix_Mismatch
			}
		} else {
			append(&t.missing_member_positions, pos)
		}
	}

	// Trailing sections: skip unknown ones, so newer writers stay readable.
	for r.pos < len(data) {
		if len(data) - r.pos < EXPORT_SECTION_HEADER_SIZE {
			return .Truncated
		}
		_ = er_u16(&r)
		length := int(er_u32(&r))
		if er_failed(&r) {
			return r.err
		}
		if length < 0 || length > len(data) - r.pos {
			return .Truncated
		}
		r.pos += length
	}
	return .None
}

// ---------------------------------------------------------------------------
// Verification helper
// ---------------------------------------------------------------------------

// table_semantically_equal compares everything export data carries. It is
// meant for tests and for importer verification, not for the hot path.
table_semantically_equal :: proc(a, b: ^Table) -> bool {
	if len(a.infos) != len(b.infos) {
		return false
	}
	for i in 0 ..< len(a.infos) {
		if !info_semantically_equal(a.infos[i], b.infos[i]) {
			return false
		}
	}
	if len(a.structs) != len(b.structs) || len(a.proc_types) != len(b.proc_types) ||
	   len(a.unions) != len(b.unions) || len(a.proc_infos) != len(b.proc_infos) ||
	   len(a.missing_member_positions) != len(b.missing_member_positions) {
		return false
	}
	for i in 0 ..< len(a.structs) {
		if !struct_data_equal(a.structs[i], b.structs[i]) {
			return false
		}
	}
	for i in 0 ..< len(a.proc_types) {
		if !proc_data_equal(a.proc_types[i], b.proc_types[i]) {
			return false
		}
	}
	for i in 0 ..< len(a.unions) {
		if !union_data_equal(a.unions[i], b.unions[i]) {
			return false
		}
	}
	for i in 0 ..< len(a.proc_infos) {
		if a.proc_infos[i] != b.proc_infos[i] {
			return false
		}
	}
	for i in 0 ..< len(a.missing_member_positions) {
		if a.missing_member_positions[i] != b.missing_member_positions[i] {
			return false
		}
	}
	if !map_string_id_equal(a.aliases, b.aliases) ||
	   !map_string_id_equal(a.named_ids, b.named_ids) ||
	   !map_string_id_equal(a.suffix_ids, b.suffix_ids) ||
	   !map_id_id_equal(a.pointer_ids, b.pointer_ids) ||
	   !map_id_id_equal(a.multi_pointer_ids, b.multi_pointer_ids) ||
	   !map_id_id_equal(a.slice_ids, b.slice_ids) ||
	   !map_id_id_equal(a.dynamic_ids, b.dynamic_ids) ||
	   !map_int_id_equal(a.array_ids, b.array_ids) ||
	   !map_int_id_equal(a.enum_array_ids, b.enum_array_ids) ||
	   !map_string_id_equal(a.bit_set_ids, b.bit_set_ids) ||
	   !map_int_id_equal(a.simd_ids, b.simd_ids) ||
	   !map_string_id_equal(a.matrix_ids, b.matrix_ids) ||
	   !map_int_id_equal(a.map_ids, b.map_ids) ||
	   !map_string_id_equal(a.anon_struct_shapes, b.anon_struct_shapes) ||
	   !map_string_int_equal(a.array_len_consts, b.array_len_consts) ||
	   !map_string_int_equal(a.const_array_lens, b.const_array_lens) ||
	   !map_string_string_equal(a.string_consts, b.string_consts) ||
	   !map_string_u64_equal(a.enum_member_values, b.enum_member_values) {
		return false
	}
	if len(a.anon_enum_members) != len(b.anon_enum_members) {
		return false
	}
	for k, members in a.anon_enum_members {
		other, ok := b.anon_enum_members[k]
		if !ok || len(other) != len(members) {
			return false
		}
		for i in 0 ..< len(members) {
			if other[i].name != members[i].name || other[i].value != members[i].value {
				return false
			}
		}
	}
	return true
}

@(private)
map_string_id_equal :: proc(a, b: map[string]ID) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k, v in a {
		ov, ok := b[k]
		if !ok || ov != v {
			return false
		}
	}
	return true
}

@(private)
map_id_id_equal :: proc(a, b: map[ID]ID) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k, v in a {
		ov, ok := b[k]
		if !ok || ov != v {
			return false
		}
	}
	return true
}

@(private)
map_int_id_equal :: proc(a, b: map[int]ID) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k, v in a {
		ov, ok := b[k]
		if !ok || ov != v {
			return false
		}
	}
	return true
}

@(private)
map_string_int_equal :: proc(a, b: map[string]int) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k, v in a {
		ov, ok := b[k]
		if !ok || ov != v {
			return false
		}
	}
	return true
}

@(private)
map_string_string_equal :: proc(a, b: map[string]string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k, v in a {
		ov, ok := b[k]
		if !ok || ov != v {
			return false
		}
	}
	return true
}

@(private)
map_string_u64_equal :: proc(a, b: map[string]u64) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k, v in a {
		ov, ok := b[k]
		if !ok || ov != v {
			return false
		}
	}
	return true
}
