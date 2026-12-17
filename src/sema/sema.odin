package sema

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "../ast"
import "../checked"
import "../diag"
import "../types"

@(private)
test_mode_active: bool

set_test_mode :: proc(active: bool) {
	test_mode_active = active
}

@(private)
Scope_Entry :: struct {
	name: string,
	local: int,
}

@(private)
Scopes :: struct {
	entries: [dynamic]Scope_Entry,
	marks: [dynamic]int,
	usings: [dynamic]^checked.Expr,
	using_marks: [dynamic]int,
}

@(private)
scopes_push :: proc(s: ^Scopes) {
	append(&s.marks, len(s.entries))
	append(&s.using_marks, len(s.usings))
}

@(private)
scopes_pop :: proc(s: ^Scopes) {
	mark := s.marks[len(s.marks) - 1]
	resize(&s.marks, len(s.marks) - 1)
	resize(&s.entries, mark)
	using_mark := s.using_marks[len(s.using_marks) - 1]
	resize(&s.using_marks, len(s.using_marks) - 1)
	resize(&s.usings, using_mark)
}

@(private)
scopes_lookup :: proc(s: ^Scopes, name: string) -> int {
	for i := len(s.entries) - 1; i >= 0; i -= 1 {
		if s.entries[i].name == name {
			return s.entries[i].local
		}
	}
	return -1
}

@(private)
scopes_lookup_current :: proc(s: ^Scopes, name: string) -> bool {
	start := s.marks[len(s.marks) - 1] if len(s.marks) > 0 else 0
	for i := start; i < len(s.entries); i += 1 {
		if s.entries[i].name == name {
			return true
		}
	}
	return false
}

@(private)
scopes_declare :: proc(s: ^Scopes, name: string, local: int) -> bool {
	if scopes_lookup_current(s, name) {
		return false
	}
	append(&s.entries, Scope_Entry{name = name, local = local})
	return true
}

@(private)
Name_Entry :: struct {
	name: string,
	pos: int,
}

@(private)
Const_State :: enum { Unresolved, Evaluating, Resolved, Failed }

@(private)
Const_Value :: struct {
	type: types.ID,
	int_value: u64,
	int_hi: u64,
	// True for a non-negative INT literal whose magnitude exceeds signed i64.
	int_wide: bool,
	bool_value: bool,
	float_value: f64,
	imag_value: f64,
	j_value: f64,
	k_value: f64,
	// Borrowed from AST string literal data.
	string_bytes: []u8,
	// Aggregate (array/struct) constant payload in target layout.
	bytes: []u8,
}

@(private)
wrap_int_value :: proc(tt: ^types.Table, id: types.ID, value: u64) -> u64 {
	size := types.integer_size(tt, id)
	if size >= 8 {
		return value
	}
	bits := uint(size * 8)
	mask := (u64(1) << bits) - 1
	v := value & mask
	if types.is_signed_integer(tt, id) {
		sign := u64(1) << (bits - 1)
		if (v & sign) != 0 {
			v |= ~mask
		}
	}
	return v
}

@(private)
int_literal_fits_type128 :: proc(tt: ^types.Table, raw_lo, raw_hi: u64, target: types.ID) -> bool {
	if !types.is_integer(tt, target) {
		return false
	}
	bits := uint(types.integer_size(tt, target) * 8)
	if types.is_signed_integer(tt, target) {
		if bits >= 128 {
			return (raw_hi & (u64(1) << 63)) == 0
		}
		if raw_hi != 0 {
			return false
		}
		if bits >= 64 {
			return raw_lo <= (u64(1) << 63) - 1
		}
		return raw_lo <= (u64(1) << (bits - 1)) - 1
	}
	if bits >= 128 {
		return true
	}
	if raw_hi != 0 {
		return false
	}
	if bits >= 64 {
		return true
	}
	return raw_lo <= (u64(1) << bits) - 1
}

@(private)
int_literal_fits_type :: proc(tt: ^types.Table, raw: u64, target: types.ID) -> bool {
	return int_literal_fits_type128(tt, raw, 0, target)
}

@(private)
negative_literal_fits_type128 :: proc(tt: ^types.Table, mag_lo, mag_hi: u64, target: types.ID) -> bool {
	if !types.is_signed_integer(tt, target) {
		return false
	}
	bits := uint(types.integer_size(tt, target) * 8)
	if bits >= 128 {
		if mag_hi < (u64(1) << 63) {
			return true
		}
		return mag_hi == (u64(1) << 63) && mag_lo == 0
	}
	if mag_hi != 0 {
		return false
	}
	if bits >= 64 {
		return mag_lo <= (u64(1) << 63)
	}
	return mag_lo <= (u64(1) << (bits - 1))
}

@(private)
negative_literal_fits_type :: proc(tt: ^types.Table, magnitude: u64, target: types.ID) -> bool {
	return negative_literal_fits_type128(tt, magnitude, 0, target)
}

@(private)
Const_Entry :: struct {
	decl: ^ast.Const_Decl,
	state: Const_State,
	value: Const_Value,
	fail_count: int,
	when_checked: bool,
	when_active: bool,
}

@(private)
Enum_Member_Info :: struct {
	name: string,
	value: u64,
}

@(private)
Enum_Info :: struct {
	id: types.ID,
	members: [dynamic]Enum_Member_Info,
}

@(private)
find_enum_info :: proc(enums: ^[dynamic]Enum_Info, id: types.ID) -> ^Enum_Info {
	if enums == nil {
		return nil
	}
	for &e in enums^ {
		if e.id == id {
			return &e
		}
	}
	return nil
}

@(private)
type_layout_complete :: proc(tt: ^types.Table, id: types.ID, depth: int) -> bool {
	if depth > 64 || id == types.INVALID || id == types.VOID {
		return true
	}
	k := types.kind_of(tt, id)
	#partial switch k {
	case .Struct:
		info_tc := types.info_of(tt, id)
		if info_tc.struct_index < 0 || info_tc.struct_index >= len(tt.structs) {
			return true
		}
		return tt.structs[info_tc.struct_index].complete
	case .Union:
		info_tc2 := types.info_of(tt, id)
		if info_tc2.union_index < 0 || info_tc2.union_index >= len(tt.unions) {
			return true
		}
		return tt.unions[info_tc2.union_index].complete
	case .Array, .Simd, .Matrix, .Slice, .Dynamic:
		return type_layout_complete(tt, types.elem_of(tt, id), depth + 1)
	case .Soa:
		info_tc3 := types.info_of(tt, id)
		if info_tc3.struct_index >= 0 && info_tc3.struct_index < len(tt.structs) && !tt.structs[info_tc3.struct_index].complete {
			return false
		}
		return type_layout_complete(tt, types.elem_of(tt, id), depth + 1)
	}
	// Distinct types report their underlying kind via kind_of in this table,
	// so follow the distinct chain when the stripped kind is a struct/union.
	if types.is_distinct(tt, id) {
		under_tc := types.elem_of(tt, id)
		uk_tc := types.kind_of(tt, under_tc)
		if uk_tc == .Struct || uk_tc == .Union || uk_tc == .Array || uk_tc == .Simd || uk_tc == .Matrix || uk_tc == .Soa {
			return type_layout_complete(tt, under_tc, depth + 1)
		}
	}
	return true
}

@(private)
contains_incomplete_anon :: proc(tt: ^types.Table, id: types.ID, depth: int) -> bool {
	if depth > 64 || id == types.INVALID || id == types.VOID {
		return false
	}
	k := types.kind_of(tt, id)
	#partial switch k {
	case .Struct:
		info_ca := types.info_of(tt, id)
		if info_ca.struct_index < 0 || info_ca.struct_index >= len(tt.structs) {
			return false
		}
		return !tt.structs[info_ca.struct_index].complete && strings.has_prefix(types.name_of(tt, id), "anon_struct_")
	case .Union:
		info_ca2 := types.info_of(tt, id)
		if info_ca2.union_index < 0 || info_ca2.union_index >= len(tt.unions) {
			return false
		}
		return !tt.unions[info_ca2.union_index].complete && strings.has_prefix(types.name_of(tt, id), "anon_union_")
	case .Array, .Simd, .Matrix, .Slice, .Dynamic, .Soa:
		return contains_incomplete_anon(tt, types.elem_of(tt, id), depth + 1)
	}
	if types.is_distinct(tt, id) {
		return contains_incomplete_anon(tt, types.elem_of(tt, id), depth + 1)
	}
	return false
}

find_enum_by_name :: proc(tt: ^types.Table, enums: ^[dynamic]Enum_Info, name: string) -> types.ID {
	if enums == nil {
		return types.INVALID
	}
	for &e in enums^ {
		if types.name_of(tt, e.id) == name {
			return e.id
		}
	}
	return types.INVALID
}

@(private)
find_enum_member :: proc(tt: ^types.Table, enums: ^[dynamic]Enum_Info, id: types.ID, name: string) -> (value: u64, ok: bool) {
	info := find_enum_info(enums, id)
	if info != nil {
		for m in info.members {
			if m.name == name {
				return m.value, true
			}
		}
	}
	if tt != nil && tt.anon_enum_members != nil {
		if ams, exists := tt.anon_enum_members[id]; exists {
			for am in ams {
				if am.name == name {
					return am.value, true
				}
			}
		}
	}
	return 0, false
}

@(private)
Nested_Override :: struct {
	name: string,
	decl: ^ast.Const_Decl,
}

@(private)
When_Nested_Group :: struct {
	gname: string,
	cond: ^ast.Expr,
	candidates: [dynamic]^ast.Const_Decl,
}

Const_Env :: struct {
	entries: [dynamic]Const_Entry,
	entry_index: map[string]int,
	// All entry indices per declaration name, in entry order. $nested names
	// repeat, and positional lookup must not rescan every entry.
	entry_indices_by_name: map[string][]int,
	when_nested_groups: [dynamic]When_Nested_Group,
	nested_overrides: [dynamic]Nested_Override,
	// name -> last appended override position; validated on read.
	nested_override_index: map[string]int,
	global_consts: map[string]Const_Value,
	// Allocations produced while folding constant string concatenations.
	owned_strings: [dynamic][]u8,
	diags: ^diag.List,
	tt: ^types.Table,
	program: ^checked.Program,
	enums: ^[dynamic]Enum_Info,
	enum_maps_ready: bool,
	enum_member_types: map[string]types.ID,
	enum_member_values: map[string]u64,
	enum_member_counts: map[string]int,
	expected_type: types.ID,
	ast_file: ^ast.File,
	locals: map[string]Const_Value,
	call_depth: int,
	allow_proc_calls: bool,
}

@(private)
enum_member_minmax :: proc(enums: ^[dynamic]Enum_Info, tt: ^types.Table, id: types.ID) -> (min_v, max_v: u64, have: bool) {
	if enums == nil {
		return 0, 0, false
	}
	ei := find_enum_info(enums, id)
	if ei == nil || len(ei.members) == 0 {
		return 0, 0, false
	}
	signed := types.is_signed_integer(tt, id)
	for m, i in ei.members {
		if i == 0 {
			min_v = m.value
			max_v = m.value
			continue
		}
		if signed {
			if i64(m.value) < i64(min_v) { min_v = m.value }
			if i64(m.value) > i64(max_v) { max_v = m.value }
		} else {
			if m.value < min_v { min_v = m.value }
			if m.value > max_v { max_v = m.value }
		}
	}
	return min_v, max_v, true
}

@(private)
init_enum_member_maps :: proc(env: ^Const_Env) {
	if env == nil || env.enums == nil {
		return
	}
	member_total := 0
	for &en in env.enums^ {
		member_total += len(en.members)
	}
	env.enum_member_types = make(map[string]types.ID, member_total)
	env.enum_member_values = make(map[string]u64, member_total)
	env.enum_member_counts = make(map[string]int, member_total)
	for &en in env.enums^ {
		for m in en.members {
			if existing, exists := env.enum_member_counts[m.name]; exists {
				env.enum_member_counts[m.name] = existing + 1
			} else {
				env.enum_member_types[m.name] = en.id
				env.enum_member_values[m.name] = m.value
				env.enum_member_counts[m.name] = 1
			}
		}
	}
	env.enum_maps_ready = true
}

@(private)
base_name_after_last_dollar :: proc(name: string) -> string {
	for ci := len(name) - 1; ci >= 0; ci -= 1 {
		if name[ci] == '$' {
			return name[ci + 1:]
		}
	}
	return name
}

@(private)
mangled_orig_name :: proc(name: string) -> string {
	for ci in 0 ..< len(name) {
		if name[ci] == '$' {
			rest_mo := name[ci + 1:]
			for cj in 0 ..< len(rest_mo) {
				if rest_mo[cj] == '$' {
					return rest_mo[:cj]
				}
			}
			return rest_mo
		}
	}
	return name
}

// Whether a const entry's when-branch is the active one. Entries without a
// condition are always active; unevaluable conditions default to active.
const_entry_active :: proc(env: ^Const_Env, idx: int) -> bool {
	if idx < 0 || idx >= len(env.entries) {
		return true
	}
	if env.entries[idx].decl.when_cond == nil {
		return true
	}
	if env.entries[idx].when_checked {
		return env.entries[idx].when_active
	}
	if env.call_depth > 16 {
		return true
	}
	when_cond_c := env.entries[idx].decl.when_cond
	when_neg_c := env.entries[idx].decl.when_neg
	env.entries[idx].when_checked = true
	env.entries[idx].when_active = true
	saved_diags_c := env.diags
	scratch_c: diag.List
	env.diags = &scratch_c
	env.call_depth += 1
	cv_c, cv_ok_c := const_eval_expr(env, when_cond_c, false)
	env.call_depth -= 1
	env.diags = saved_diags_c
	diag.destroy(&scratch_c)
	bv_c := false
	bv_ok_c := false
	if cv_ok_c && cv_c.type == types.BOOL {
		bv_c = cv_c.bool_value
		bv_ok_c = true
	} else if bv2_c, bv2_ok_c := eval_bool_expr2(env.tt, when_cond_c, nil); bv2_ok_c {
		bv_c = bv2_c
		bv_ok_c = true
	}
	if bv_ok_c && idx >= 0 && idx < len(env.entries) {
		env.entries[idx].when_active = bv_c ~ when_neg_c
		return env.entries[idx].when_active
	}
	return true
}

// First active entry with this name, or -1.
find_const_active :: proc(env: ^Const_Env, name: string) -> int {
	if env.entry_indices_by_name != nil {
		if idxs, ok := env.entry_indices_by_name[name]; ok {
			for i in idxs {
				if const_entry_active(env, i) {
					return i
				}
			}
			return -1
		}
		return -1
	}
	for i in 0 ..< len(env.entries) {
		if env.entries[i].decl.name == name && const_entry_active(env, i) {
			return i
		}
	}
	return -1
}

find_const :: proc(env: ^Const_Env, name: string) -> int {
	if env.entry_index != nil {
		if idx, ok := env.entry_index[name]; ok {
			if const_entry_active(env, idx) {
				return idx
			}
			if act := find_const_active(env, name); act >= 0 {
				return act
			}
			return idx
		}
		return -1
	}
	for i in 0 ..< len(env.entries) {
		if env.entries[i].decl.name == name {
			return i
		}
	}
	return -1
}

// Position-aware const lookup: sibling blocks may declare distinct
// consts that share one (parser-mangled) name. Pick the nearest
// preceding declaration; fall back to the first entry.
@(private)
find_const_at :: proc(env: ^Const_Env, name: string, pos: int) -> int {
	// Names without the parser's "$nested" disambiguation marker are
	// unique in the env, so the index map hit is definitive.
	if env.entry_index != nil && !strings.contains(name, "$nested") {
		if idx, ok := env.entry_index[name]; ok {
			if const_entry_active(env, idx) {
				return idx
			}
			if act := find_const_active(env, name); act >= 0 {
				return act
			}
			return idx
		}
		return -1
	}
	if env.entry_indices_by_name != nil {
		if idxs, ok := env.entry_indices_by_name[name]; ok {
			best := -1
			best_pos := -1
			for i in idxs {
				dp := env.entries[i].decl.pos
				if dp <= pos && dp > best_pos {
					best = i
					best_pos = dp
				}
			}
			if best >= 0 {
				return best
			}
			return idxs[0]
		}
		return -1
	}
	best := -1
	best_pos := -1
	fallback := -1
	for i in 0 ..< len(env.entries) {
		if env.entries[i].decl.name != name {
			continue
		}
		if fallback < 0 {
			fallback = i
		}
		dp := env.entries[i].decl.pos
		if dp <= pos && dp > best_pos {
			best = i
			best_pos = dp
		}
	}
	if best >= 0 {
		return best
	}
	return fallback
}

@(private)
register_global_index :: proc(program: ^checked.Program, name: string, idx: int) {
	if program.global_index == nil {
		program.global_index = make(map[string]int)
	}
	if _, exists := program.global_index[name]; !exists {
		program.global_index[name] = idx
	}
}

find_global :: proc(program: ^checked.Program, name: string) -> int {
	if program.global_index != nil {
		if idx, ok := program.global_index[name]; ok {
			return idx
		}
		return -1
	}
	for i in 0 ..< len(program.globals) {
		if program.globals[i].name == name {
			return i
		}
	}
	return -1
}

@(private)
conversion_target :: proc(name: string) -> (types.ID, bool) {
	switch name {
	case "int":
		return types.INT, true
	case "i8":
		return types.I8, true
	case "i16":
		return types.I16, true
	case "i32":
		return types.I32, true
	case "i64":
		return types.I64, true
	case "i128":
		return types.I128, true
	case "u128":
		return types.U128, true
	case "intptr":
		return types.INT, true
	case "f16":
		return types.F16, true
	case "u8", "byte":
		return types.U8, true
	case "u16":
		return types.U16, true
	case "u32":
		return types.U32, true
	case "u64", "uint", "uintptr":
		return types.U64, true
	case "rune":
		return types.RUNE, true
	case "f32":
		return types.F32, true
	case "f64":
		return types.F64, true
	case "complex64":
		return types.COMPLEX64, true
	case "complex128":
		return types.COMPLEX128, true
	case "complex32":
		return types.COMPLEX32, true
	case "quaternion64":
		return types.QUAT64, true
	case "quaternion128":
		return types.QUAT128, true
	case "quaternion256":
		return types.QUAT256, true
	case "context", "Context":
		return types.CONTEXT, true
	case "rawptr":
		return types.RAWPTR, true
	case "string":
		return types.STRING, true
	case "bool":
		return types.BOOL, true
	}
	return types.INVALID, false
}

@(private)
builtin_type_id_from_name :: proc(tt: ^types.Table, name: string) -> (types.ID, bool) {
	switch name {
	case "int":
		return types.INT, true
	case "i8":
		return types.I8, true
	case "i16":
		return types.I16, true
	case "i32":
		return types.I32, true
	case "i64":
		return types.I64, true
	case "i128":
		return types.I128, true
	case "u128":
		return types.U128, true
	case "intptr":
		return types.INT, true
	case "c_va_list":
if vid := types.find_named(tt, "c_va_list"); vid != types.INVALID {
	return vid, true
}
if vid2 := types.find_named(tt, "__builtin$c_va_list"); vid2 != types.INVALID {
	return vid2, true
}
return types.RAWPTR, true
	case "short":
return types.I16, true
	case "ushort":
return types.U16, true
	case "long":
return types.I64, true
	case "ulong":
return types.U64, true
	case "longlong":
return types.I64, true
	case "ulonglong":
return types.U64, true
	case "uchar":
return types.U8, true
	case "schar":
return types.I8, true
	case "char":
return types.U8, true
	case "size_t":
return types.U64, true
	case "ssize_t":
return types.INT, true
	case "wchar_t":
return types.U32, true
	case "float":
return types.F32, true
	case "double":
return types.F64, true
	case "ptrdiff_t":
return types.INT, true
	case "intptr_t":
return types.INT, true
	case "uintptr_t":
return types.U64, true
	case "int8_t":
return types.I8, true
	case "uint8_t":
return types.U8, true
	case "int16_t":
return types.I16, true
	case "uint16_t":
return types.U16, true
	case "int32_t":
return types.I32, true
	case "uint32_t":
return types.U32, true
	case "int64_t":
return types.I64, true
	case "uint64_t":
return types.U64, true
	case "f16":
return types.F16, true
	case "string16":
return types.STRING16, true
	case "cstring16":
return types.CSTRING16, true
	case "complex32":
return types.COMPLEX32, true
	case "quaternion64":
return types.QUAT64, true
	case "quaternion128":
return types.QUAT128, true
	case "quaternion256":
return types.QUAT256, true
	case "u8", "byte":
return types.U8, true
	case "u16":
return types.U16, true
	case "u32":
return types.U32, true
	case "u64", "uint", "uintptr":
return types.U64, true
	case "rune":
return types.RUNE, true
	case "f32":
return types.F32, true
	case "f64":
return types.F64, true
	case "complex64":
return types.COMPLEX64, true
	case "complex128":
return types.COMPLEX128, true
	case "typeid":
return types.TYPEID, true
	case "any":
return types.ANY, true
	case "rawptr":
return types.RAWPTR, true
	case "context", "Context":
return types.CONTEXT, true
	case "bool":
return types.BOOL, true
	case "cstring":
return types.CSTRING, true
	case "string":
return types.STRING, true
	case "Source_Code_Location":
return types.CALLER_LOCATION, true
	case "never", "nil":
return types.VOID, true
	}
	return types.INVALID, false
}

type_id_from_name :: proc(tt: ^types.Table, name: string) -> (types.ID, bool) {
	if len(name) > 10 && name[:10] == "__builtin$" {
		return type_id_from_name(tt, name[10:])
	}
	// The builtin-name switch below only has plain, short labels. Most calls
	// pass mangled names (long, with '$'), which can never match: skip the
	// whole comparison chain for those.
	if len(name) <= 24 {
		has_marker := false
		for ci in 0 ..< len(name) {
			if name[ci] == '$' || name[ci] == '.' {
				has_marker = true
				break
			}
		}
		if !has_marker {
			if id, ok := builtin_type_id_from_name(tt, name); ok {
				return id, true
			}
		}
	}
	if sid, sok := types.lookup_subst(tt, name); sok {
		return sid, true
	}
	if named_id := types.find_named(tt, name); named_id != types.INVALID {
		return named_id, true
	}
	// Imported polymorphic type names are mangled (__pkg15$E) while
	// substitutions are registered under the plain poly name (E).
	if idx_dollar_tid := strings.index_byte(name, '$'); idx_dollar_tid >= 0 {
		seg_tid := name[idx_dollar_tid + 1:]
		if idx2_tid := strings.index_byte(seg_tid, '$'); idx2_tid >= 0 {
			seg_tid = seg_tid[:idx2_tid]
		}
		if sid2, sok2 := types.lookup_subst(tt, seg_tid); sok2 {
			return sid2, true
		}
	}
	if len(name) > 2 && name[len(name) - 1] == 'e' {
		c_prev := name[len(name) - 2]
		if c_prev == 'b' || c_prev == 'l' {
			if tid, tid_ok := type_id_from_name(tt, name[:len(name) - 2]); tid_ok {
				return tid, true
			}
		}
	}
	if len(name) > 0 && name[len(name) - 1] >= '0' && name[len(name) - 1] <= '9' {
		// SIMD alias names like u32x4, f64x2, i8x16 (possibly mangled).
		pat_name := name
		for ci := len(pat_name) - 1; ci >= 0; ci -= 1 {
			if pat_name[ci] == '$' {
				pat_name = pat_name[ci + 1:]
				break
			}
		}
		name := pat_name
		xpos := -1
		for ci := 0; ci < len(name); ci += 1 {
			if name[ci] == 'x' {
				xpos = ci
				break
			}
		}
		if xpos > 0 && xpos + 1 < len(name) {
			elem_name := name[:xpos]
			count: int = 0
			count_ok := true
			for ci := xpos + 1; ci < len(name); ci += 1 {
				if name[ci] < '0' || name[ci] > '9' {
					count_ok = false
					break
				}
				count = count * 10 + int(name[ci] - '0')
			}
			if count_ok && count > 0 {
				if eid, eok := type_id_from_name(tt, elem_name); eok && types.is_integer(tt, eid) || eid == types.F32 || eid == types.F64 {
					return types.add_simd(tt, eid, count), true
				}
			}
		}
	}
return types.INVALID, false
}

@(private)
strip_distinct_id :: proc(tt: ^types.Table, id: types.ID) -> types.ID {
	cur := id
	for types.is_distinct(tt, cur) {
		nxt := types.elem_of(tt, cur)
		if nxt == cur || nxt <= 0 { break }
		cur = nxt
	}
	return cur
}

@(private)
allocator_compatible_offset :: proc(tt: ^types.Table, tid, alloc_tid: types.ID, base: int = 0, depth: int = 0) -> (int, bool) {
	if tid == alloc_tid {
		return base, true
	}
	if depth > 8 || tid == types.INVALID {
		return 0, false
	}
	cur := tid
	for types.is_distinct(tt, cur) {
		cur = types.elem_of(tt, cur)
	}
	if types.kind_of(tt, cur) != .Struct {
		return 0, false
	}
	for f in types.struct_data(tt, cur).fields {
		if !f.is_using {
			continue
		}
		if f.type == alloc_tid {
			return base + f.offset, true
		}
		if sub_off, sub_ok := allocator_compatible_offset(tt, f.type, alloc_tid, base + f.offset, depth + 1); sub_ok {
			return sub_off, true
		}
	}
	return 0, false
}

@(private)
is_allocator_compatible_type :: proc(tt: ^types.Table, tid, alloc_tid: types.ID) -> bool {
	_, ok := allocator_compatible_offset(tt, tid, alloc_tid)
	return ok
}

@(private)
is_generic_template_call :: proc(tt: ^types.Table, e: ^ast.Expr) -> bool {
	if e == nil || e.kind != .Call {
		return false
	}
	callee := e.name
	if callee == "" && e.left != nil && e.left.kind == .Ident {
		callee = e.left.name
	}
	if callee == "" {
		return false
	}
	for g in tt.generic_structs {
		if g.name == callee || same_base_name(g.name, callee) {
			return true
		}
	}
	for g in tt.generic_unions {
		if g.name == callee || same_base_name(g.name, callee) {
			return true
		}
	}
	return false
}

@(private)
const_may_be_type_alias :: proc(e: ^ast.Expr) -> bool {
	if e == nil {
		return false
	}
	#partial switch e.kind {
	case .Int_Literal:
		return e.type_expr != nil
	case .Ident:
		return true
	case .Ternary:
		return const_may_be_type_alias(e.right) || const_may_be_type_alias(e.low)
	case .Call:
		// Only calls const_decl_type_id can resolve during decls:
		// type_of(ODIN_*) and the type_* intrinsics.
		if len(e.args) == 1 && e.args[0].kind == .Ident {
			switch e.args[0].name {
			case "ODIN_ARCH", "ODIN_OS", "ODIN_ENDIAN", "ODIN_PLATFORM_SUBTARGET", "ODIN_SANITIZER_FLAGS", "ODIN_OPTIMIZATION_MODE", "ODIN_BUILD_MODE", "ODIN_ERROR_POS_STYLE", "ODIN_DEFAULT_CALLING_CONVENTION":
				return e.name == "type_of" || e.name == "__builtin$type_of"
			}
		}
		cb := call_base_name(e.name)
		if cb == "" && e.left != nil {
			cb = call_base_name(e.left.name)
		}
		switch cb {
		case "type_integer_to_unsigned", "type_unsigned_to_integer", "type_base_type", "type_core_type", "type_bit_set_elem_type", "type_elem_type", "type_merge":
			return true
		}
		return false
	}
	return false
}

@(private)
merged_union_type :: proc(tt: ^types.Table, u_id, v_id: types.ID, diags: ^diag.List, pos: int) -> (types.ID, bool) {
	u_base := u_id
	for types.is_distinct(tt, u_base) {
		u_base = types.elem_of(tt, u_base)
	}
	v_base := v_id
	for types.is_distinct(tt, v_base) {
		v_base = types.elem_of(tt, v_base)
	}
	if types.kind_of(tt, u_base) != .Union {
		diag.add(diags, pos, "Expected a union type for 'type_merge', got %s", type_name(tt, u_id))
		return types.INVALID, false
	}
	if types.kind_of(tt, v_base) != .Union {
		diag.add(diags, pos, "Expected a union type for 'type_merge', got %s", type_name(tt, v_id))
		return types.INVALID, false
	}
	ud1 := types.union_data(tt, u_base)
	ud2 := types.union_data(tt, v_base)
	if ud1.no_nil != ud2.no_nil || ud1.shared_nil != ud2.shared_nil {
		diag.add(diags, pos, "Union kinds must match for 'type_merge'")
		return types.INVALID, false
	}
	if u_base == v_base {
		return u_base, true
	}
	merged_name := fmt.aprintf("type_merge(%s, %s)", types.name_of(tt, u_base), types.name_of(tt, v_base))
	id := types.find_named(tt, merged_name)
	if id == types.INVALID {
		id = types.add_union_placeholder(tt, merged_name)
	}
	data := types.union_data(tt, id)
	max_size := 0
	max_align := 1
	for si_tm in 0 ..< 2 {
		src_data := ud1 if si_tm == 0 else ud2
		for vt in src_data.variants {
			found_vt := false
			for existing_vt in data.variants {
				if existing_vt == vt {
					found_vt = true
					break
				}
			}
			if !found_vt {
				append(&data.variants, vt)
			}
			vsz := types.size_of(tt, vt)
			valign := types.align_of(tt, vt)
			if vsz > max_size {
				max_size = vsz
			}
			if valign > max_align {
				max_align = valign
			}
		}
	}
	types.finalize_union_layout(tt, id, max_size, max_align, ud1.no_nil, ud1.shared_nil)
	return id, true
}

@(private)
// Effective type expression for a simd decl with a deferred when-branch.
simd_effective_type_expr :: proc(sd: ^ast.Simd_Decl, env: ^Const_Env) -> (^ast.Type_Expr, bool) {
	if sd.when_cond == nil {
		return sd.type_expr, true
	}
	if env == nil {
		return nil, false
	}
	scratch: diag.List
	env_c := env^
	env_c.diags = &scratch
	// Nested-simd-decl when conditions reference sibling nested consts by
	// their plain names (not rewritten to mangled form); resolve those by
	// base name against the env entries.
	if sd.when_cond.kind == .Ident {
		for entry_h in env.entries {
			if base_h, ok_h := nested_base_name(entry_h.decl.name); ok_h && base_h == sd.when_cond.name && entry_h.decl.expr != nil {
				cv_h, cv_h_ok := const_eval_expr(&env_c, entry_h.decl.expr, false)
				if cv_h_ok && cv_h.type == types.BOOL {
					diag.destroy(&scratch)
					return sd.type_expr if cv_h.bool_value else sd.when_else, true
				}
				if bv_h, bv_h_ok := eval_bool_expr2(env.tt, entry_h.decl.expr, nil); bv_h_ok {
					diag.destroy(&scratch)
					return sd.type_expr if bv_h else sd.when_else, true
				}
				break
			}
		}
	}
	cv, cv_ok := const_eval_expr(&env_c, sd.when_cond, false)
	diag.destroy(&scratch)
	if !cv_ok || cv.type != types.BOOL {
		// Fall back to the env-less evaluator (builtin consts and
		// has_target_feature resolve there even when the condition
		// references nested consts the env lookup cannot see).
		if bv, bv_ok := eval_bool_expr2(env.tt, sd.when_cond, nil); bv_ok {
			return sd.type_expr if bv else sd.when_else, true
		}
		return nil, false
	}
	return sd.type_expr if cv.bool_value else sd.when_else, true
}

const_decl_type_id :: proc(tt: ^types.Table, cd: ^ast.Const_Decl, diags: ^diag.List, env: ^Const_Env = nil) -> (types.ID, bool) {
	e := cd.expr
	if e == nil {
		return types.INVALID, false
	}
	if e.type_expr != nil && e.kind == .Int_Literal {
		return resolve_type_expr(tt, e.type_expr, diags, "type alias")
	}
	if e.kind == .Ident {
		return type_id_from_name(tt, e.name)
	}
	if e.kind == .Call && (e.name == "type_of" || e.name == "__builtin$type_of") && len(e.args) == 1 && e.args[0].kind == .Ident {
		enum_name: string
		switch e.args[0].name {
		case "ODIN_ARCH": enum_name = "Odin_Arch"
		case "ODIN_OS": enum_name = "Odin_OS"
		case "ODIN_ENDIAN": enum_name = "Odin_Endian"
		case "ODIN_PLATFORM_SUBTARGET": enum_name = "Odin_Platform_Subtarget"
		case "ODIN_SANITIZER_FLAGS": enum_name = "Odin_Sanitizer_Flags"
		case "ODIN_OPTIMIZATION_MODE": enum_name = "Odin_Optimization_Mode"
		case "ODIN_BUILD_MODE": enum_name = "Odin_Build_Mode"
		case "ODIN_ERROR_POS_STYLE": enum_name = "Error_Pos_Style"
		case "ODIN_DEFAULT_CALLING_CONVENTION": enum_name = "Calling_Convention"
		}
		if enum_name != "" {
			prefix := ""
			for ci := 0; ci < len(cd.name); ci += 1 {
				if cd.name[ci] == '$' {
					prefix = cd.name[:ci + 1]
					break
				}
			}
			full_name := make([]u8, len(prefix) + len(enum_name))
			copy(full_name, prefix)
			copy(full_name[len(prefix):], enum_name)
			if tid, tid_ok := type_id_from_name(tt, string(full_name)); tid_ok {
				delete(full_name)
				return tid, true
			}
			delete(full_name)
			if tid, tid_ok := type_id_from_name(tt, enum_name); tid_ok {
				return tid, true
			}
		}
		return types.INVALID, false
	}
	if e.kind == .Call && len(e.args) > 0 {
		callee_name_ct := e.name
		if callee_name_ct == "" && e.left != nil && e.left.kind == .Ident {
			callee_name_ct = e.left.name
		}
		cb_ct := call_base_name(callee_name_ct)
		if cb_ct == "type_merge" && len(e.args) == 2 {
			u_tm, u_tm_ok := resolve_type_arg(tt, e.args[0], diags, "type_merge")
			v_tm, v_tm_ok := resolve_type_arg(tt, e.args[1], diags, "type_merge")
			if !u_tm_ok || !v_tm_ok || u_tm == types.INVALID || v_tm == types.INVALID {
				return types.INVALID, false
			}
			return merged_union_type(tt, u_tm, v_tm, diags, e.pos)
		}
		if cb_ct == "type_integer_to_unsigned" || cb_ct == "type_unsigned_to_integer" || cb_ct == "type_base_type" || cb_ct == "type_core_type" || cb_ct == "type_bit_set_elem_type" || cb_ct == "type_elem_type" {
			if tid_cb, ok_cb := resolve_type_arg(tt, e, diags, "type alias"); ok_cb && tid_cb != types.INVALID {
				return tid_cb, true
			}
			return types.INVALID, false
		}
		is_generic_tmpl_ct := false
		for g_ct in tt.generic_structs {
			if g_ct.name == callee_name_ct || same_base_name(g_ct.name, callee_name_ct) {
				is_generic_tmpl_ct = true
				break
			}
		}
		if !is_generic_tmpl_ct {
			for gu_ct in tt.generic_unions {
				if gu_ct.name == callee_name_ct || same_base_name(gu_ct.name, callee_name_ct) {
					is_generic_tmpl_ct = true
					break
				}
			}
		}
		if callee_name_ct != "" && is_generic_tmpl_ct {
			te_ct := new(ast.Type_Expr)
			te_ct.kind = .Named
			te_ct.pos = e.pos
			te_ct.name = callee_name_ct
			te_ct.type_args = make([]^ast.Type_Expr, len(e.args))
			for arg_ct, ai_ct in e.args {
				if arg_ct.type_expr != nil {
					te_ct.type_args[ai_ct] = arg_ct.type_expr
				} else if arg_ct.kind == .Ident {
					sub_ct := new(ast.Type_Expr)
					sub_ct.kind = .Named
					sub_ct.pos = arg_ct.pos
					sub_ct.name = arg_ct.name
					te_ct.type_args[ai_ct] = sub_ct
				} else if arg_ct.kind == .Implicit_Selector {
					sub_ct2 := new(ast.Type_Expr)
					sub_ct2.kind = .Named
					sub_ct2.pos = arg_ct.pos
					buf_ct := make([dynamic]u8, 0, 1 + len(arg_ct.name))
					append(&buf_ct, '.')
					for ch_ct in 0 ..< len(arg_ct.name) { append(&buf_ct, arg_ct.name[ch_ct]) }
					sub_ct2.name = string(buf_ct[:])
					te_ct.type_args[ai_ct] = sub_ct2
				} else {
					sub_ct3 := new(ast.Type_Expr)
					sub_ct3.kind = .Expr_Arg
					sub_ct3.pos = arg_ct.pos
					sub_ct3.const_expr = arg_ct
					te_ct.type_args[ai_ct] = sub_ct3
				}
			}
			res_id_ct, res_ok_ct := resolve_type_expr(tt, te_ct, diags, "type alias")
			return res_id_ct, res_ok_ct
		}
	}
	if e.kind == .Ternary && e.left != nil {
		if e.left.kind == .Bool_Literal {
			return const_decl_type_id(tt, &ast.Const_Decl{expr = e.right if e.left.bool_value else e.low}, diags, env)
		}
		if env != nil {
			saved_nd := len(env.diags.items)
			cv, cv_ok := const_eval_expr(env, e.left, false)
			resize(&env.diags.items, saved_nd)
			if cv_ok && cv.type == types.BOOL {
				return const_decl_type_id(tt, &ast.Const_Decl{expr = e.right if cv.bool_value else e.low}, diags, env)
			}
		}
	}
	return types.INVALID, false
}

@(private)
target_feature_present :: proc(name: string) -> bool {
	switch name {
	case "sse", "sse2", "cx8", "fxsr", "mmx", "cmov", "x87":
		return true
	}
	return false
}

@(private)
is_comparable_type :: proc(tt: ^types.Table, id: types.ID, depth: int = 0) -> bool {
	if depth > 16 {
		return false
	}
	if id == types.INVALID {
		return false
	}
	tid := id
	if types.is_distinct(tt, tid) {
		tid = types.elem_of(tt, tid)
	}
	k := types.kind_of(tt, tid)
	#partial switch k {
	case .Bool, .Int, .U8, .I8, .U16, .I16, .U32, .I32, .U64, .I64, .U128, .I128, .F32, .F64, .CString, .Pointer, .Multi_Pointer, .Rawptr, .Procedure, .Typeid, .String, .Complex64, .Complex128, .Bit_Set, .Simd, .Quaternion64, .Quaternion128, .Quaternion256:
		return true
	case .Array:
		return is_comparable_type(tt, types.elem_of(tt, tid), depth + 1)
	case .Struct:
		for f in types.struct_data(tt, tid).fields {
			if !is_comparable_type(tt, f.type, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

@(private)
type_is_comparable_rec :: proc(tt: ^types.Table, tid_in: types.ID, depth: int) -> bool {
	if depth > 16 {
		return true
	}
	tid := tid_in
	for types.is_distinct(tt, tid) {
		tid = types.elem_of(tt, tid)
	}
	if types.is_enum(tt, tid) {
		return true
	}
	k := types.kind_of(tt, tid)
	#partial switch k {
	case .Bool, .F16, .F32, .F64, .Complex64, .Complex128, .Quaternion64, .Quaternion128, .Quaternion256, .String, .CString, .Pointer, .Multi_Pointer, .Rawptr, .Procedure, .Typeid, .Bit_Set:
		return true
	case .Array, .Simd, .Matrix:
		return type_is_comparable_rec(tt, types.elem_of(tt, tid), depth + 1)
	case .Struct:
		for fld_c in types.struct_data(tt, tid).fields {
			if !type_is_comparable_rec(tt, fld_c.type, depth + 1) {
				return false
			}
		}
		return true
	case .Union:
		for var_c in types.union_data(tt, tid).variants {
			if !type_is_comparable_rec(tt, var_c, depth + 1) {
				return false
			}
		}
		return true
	case .Slice, .Dynamic, .Map, .Any, .Context, .Invalid, .Void:
		return false
	}
	return types.is_integer(tt, tid)
}

@(private)
type_is_simple_compare_rec :: proc(tt: ^types.Table, tid_in: types.ID, depth: int, allow_float: bool) -> bool {
	if depth > 16 {
		return true
	}
	tid := tid_in
	for types.is_distinct(tt, tid) {
		tid = types.elem_of(tt, tid)
	}
	if types.is_enum(tt, tid) {
		return true
	}
	k := types.kind_of(tt, tid)
	if types.is_integer_kind(k) {
		return true
	}
	#partial switch k {
	case .Bool, .Pointer, .Multi_Pointer, .Rawptr, .Procedure, .Typeid, .Bit_Set:
		return true
	case .F16, .F32, .F64, .Complex64, .Complex128, .Quaternion64, .Quaternion128, .Quaternion256:
		return allow_float
	case .Array, .Simd, .Matrix:
		return type_is_simple_compare_rec(tt, types.elem_of(tt, tid), depth + 1, allow_float)
	case .Struct:
		for fld_s in types.struct_data(tt, tid).fields {
			if !type_is_simple_compare_rec(tt, fld_s.type, depth + 1, allow_float) {
				return false
			}
		}
		return true
	}
	return false
}

@(private)
type_is_predicate :: proc(tt: ^types.Table, name: string, tid_in: types.ID) -> bool {
	tid := tid_in
	for types.is_distinct(tt, tid) {
		tid = types.elem_of(tt, tid)
	}
	k := types.kind_of(tt, tid)
	switch name {
	case "type_is_integer": return types.is_integer_kind(k)
	case "type_is_unsigned": return types.is_unsigned_integer(tt, tid)
	case "type_is_rune": return types.is_rune(tt, tid)
	case "type_is_float": return (k == .F16 || k == .F32 || k == .F64)
	case "type_is_number", "type_is_numeric": return types.is_integer_kind(k) || (k == .F16 || k == .F32 || k == .F64)
	case "type_is_ordered": return types.is_integer_kind(k) || (k == .F16 || k == .F32 || k == .F64) || k == .String
	case "type_is_ordered_numeric": return types.is_integer_kind(k) || (k == .F16 || k == .F32 || k == .F64)
	case "type_is_pointer": return k == .Pointer
	case "type_is_multi_pointer": return k == .Multi_Pointer
	case "type_is_slice": return k == .Slice
	case "type_is_array": return k == .Array
	case "type_is_enumerated_array":
		return k == .Array && types.is_enum(tt, types.elem_of(tt, tid))
	case "type_is_string": return k == .String || k == .CString
	case "type_is_cstring": return k == .CString
	case "type_is_string16", "type_is_cstring16": return false
	case "type_is_struct": return k == .Struct
	case "type_is_union": return k == .Union
	case "type_is_enum": return types.is_enum(tt, tid)
	case "type_enum_is_contiguous":
		{
			if !types.is_enum(tt, tid) || tt.enum_member_values == nil {
				return false
			}
			prefix_ec := fmt.aprintf("%s.", types.name_of(tt, tid))
			vals_ec := make([dynamic]u64, 0, 8)
			defer delete(vals_ec)
			for key_ec, val_ec in tt.enum_member_values {
				if len(key_ec) > len(prefix_ec) && key_ec[:len(prefix_ec)] == prefix_ec {
					append(&vals_ec, val_ec)
				}
			}
			for i_ec in 1 ..< len(vals_ec) {
				j_ec := i_ec
				for j_ec > 0 && vals_ec[j_ec - 1] > vals_ec[j_ec] {
					tmp_ec := vals_ec[j_ec - 1]
					vals_ec[j_ec - 1] = vals_ec[j_ec]
					vals_ec[j_ec] = tmp_ec
					j_ec -= 1
				}
			}
			for i_ec in 1 ..< len(vals_ec) {
				diff_ec := vals_ec[i_ec] - vals_ec[i_ec - 1]
				if diff_ec > 1 {
					return false
				}
			}
			return true
		}
	case "type_is_bit_set": return k == .Bit_Set
	case "type_is_bit_field": return false
	case "type_is_procedure", "type_is_proc": return k == .Procedure
	case "type_is_map": return k == .Map
	case "type_is_dynamic_array": return k == .Dynamic && !types.info_of(tt, tid).is_fixed_cap
	case "type_is_fixed_capacity_dynamic_array": return k == .Dynamic && types.info_of(tt, tid).is_fixed_cap
	case "type_is_boolean": return k == .Bool
	case "type_is_complex": return types.is_complex(tt, tid)
	case "type_is_quaternion": return k == .Quaternion64 || k == .Quaternion128 || k == .Quaternion256
	case "type_is_simd", "type_is_simd_vector": return k == .Simd
	case "type_is_matrix": return k == .Matrix
	case "type_is_matrix_row_major": return k == .Matrix && types.info_of(tt, tid).mat_row_major
	case "type_is_matrix_column_major": return k == .Matrix && !types.info_of(tt, tid).mat_row_major
	case "type_is_rawptr": return k == .Rawptr
	case "type_is_any": return k == .Any
	case "type_is_typeid": return k == .Typeid
	case "type_is_endian_platform", "type_is_endian_little": return true
	case "type_is_endian_big": return false
	case "type_is_indexable": return k == .Array || k == .Slice || k == .String || k == .Dynamic || k == .Pointer || k == .Multi_Pointer
	case "type_is_sliceable": return k == .Array || k == .Slice || k == .String || k == .Dynamic
	case "atomic_type_is_lock_free": return types.size_of(tt, tid) <= 16
	case "type_is_comparable": return type_is_comparable_rec(tt, tid_in, 0)
	case "type_is_simple_compare": return type_is_simple_compare_rec(tt, tid_in, 0, false)
	case "type_is_nearly_simple_compare": return type_is_simple_compare_rec(tt, tid_in, 0, true)
	case "type_is_dereferenceable": return k == .Pointer || k == .Multi_Pointer || k == .Rawptr || k == .CString || k == .Slice || k == .String || k == .Dynamic
	case "type_is_valid_map_key": return k != .Union && k != .Map && k != .Any && k != .Slice && k != .Dynamic && k != .Procedure && k != .Context
	case "type_is_named": return false
	case "type_is_internally_pointer_like": return false
	case "type_is_specialization_of", "type_is_subtype_of": return false
	case "type_is_unspecialized_polymorphic_record", "type_is_specialized_polymorphic_record": return false
	}
	return false
}

// Resolve a generic type used as a call (Chan(int, .Both)) to its
// instantiated type id. Third result reports whether the callee
// named a generic type at all.
resolve_generic_type_call :: proc(tt: ^types.Table, e: ^ast.Expr, diags: ^diag.List) -> (types.ID, bool, bool) {
	callee_gt := e.name
	if callee_gt == "" && e.left != nil {
		callee_gt = e.left.name
	}
	if callee_gt == "" {
		return types.INVALID, false, false
	}
	found_gt := false
	for g_gt in tt.generic_structs {
		if g_gt.name == callee_gt || same_base_name(g_gt.name, callee_gt) { found_gt = true; break }
	}
	if !found_gt {
		for g_gt2 in tt.generic_unions {
			if g_gt2.name == callee_gt || same_base_name(g_gt2.name, callee_gt) { found_gt = true; break }
		}
	}
	if !found_gt {
		return types.INVALID, false, false
	}
	te_gt := new(ast.Type_Expr)
	te_gt.kind = .Named
	te_gt.name = callee_gt
	te_gt.pos = e.pos
	tas_gt := make([]^ast.Type_Expr, len(e.args))
	for arg_gt, ai_gt in e.args {
		if arg_gt.type_expr != nil {
			tas_gt[ai_gt] = arg_gt.type_expr
		} else if arg_gt.kind == .Ident {
			ta_gt := new(ast.Type_Expr)
			ta_gt.kind = .Named
			ta_gt.name = arg_gt.name
			ta_gt.pos = arg_gt.pos
			tas_gt[ai_gt] = ta_gt
		} else if arg_gt.kind == .Implicit_Selector {
			ta_gt2 := new(ast.Type_Expr)
			ta_gt2.kind = .Named
			ta_gt2.name = fmt.aprintf(".%s", arg_gt.name)
			ta_gt2.pos = arg_gt.pos
			tas_gt[ai_gt] = ta_gt2
		} else {
			return types.INVALID, false, true
		}
	}
	te_gt.type_args = tas_gt[:]
	id_gt, ok_gt := resolve_type_expr(tt, te_gt, diags, "generic type")
	return id_gt, ok_gt, true
}

resolve_type_arg :: proc(tt: ^types.Table, e: ^ast.Expr, diags: ^diag.List, intrinsic: string) -> (types.ID, bool) {
	if e != nil && e.kind == .Call {
		if gid_ra, gid_ra_ok, gid_ra_matched := resolve_generic_type_call(tt, e, diags); gid_ra_matched {
			return gid_ra, gid_ra_ok
		}
		cb_ra := call_base_name(e.name)
		if cb_ra == "" && e.left != nil {
			cb_ra = call_base_name(e.left.name)
		}
		if cb_ra == "type_elem_type" && len(e.args) == 1 {
			inner_id, inner_ok := resolve_type_arg(tt, e.args[0], diags, intrinsic)
			if !inner_ok {
				return types.INVALID, false
			}
			return types.elem_of(tt, inner_id), true
		}
		if cb_ra == "type_integer_to_unsigned" || cb_ra == "type_unsigned_to_integer" || cb_ra == "type_base_type" || cb_ra == "type_core_type" || cb_ra == "type_bit_set_elem_type" {
			if len(e.args) != 1 {
				return types.INVALID, false
			}
			inner_id, inner_ok := resolve_type_arg(tt, e.args[0], diags, intrinsic)
			if !inner_ok {
				return types.INVALID, false
			}
			if cb_ra == "type_elem_type" {
				return types.elem_of(tt, inner_id), true
			}
			if cb_ra == "type_base_type" {
				for types.is_distinct(tt, inner_id) {
					inner_id = types.elem_of(tt, inner_id)
				}
				return inner_id, true
			}
			if cb_ra == "type_core_type" {
				for types.is_distinct(tt, inner_id) {
					inner_id = types.elem_of(tt, inner_id)
				}
				return inner_id, true
			}
			if cb_ra == "type_bit_set_elem_type" {
				if types.kind_of(tt, inner_id) == .Bit_Set {
					return types.elem_of(tt, inner_id), true
				}
				return types.INVALID, false
			}
			k_i2u := types.kind_of(tt, inner_id)
			if cb_ra == "type_integer_to_unsigned" {
				#partial switch k_i2u {
				case .I8: return types.U8, true
				case .I16: return types.U16, true
				case .I32: return types.U32, true
				case .I64, .Int: return types.U64, true
				case .I128: return types.U128, true
				case .U8, .U16, .U32, .U64, .U128: return inner_id, true
				}
			} else {
				#partial switch k_i2u {
				case .U8: return types.I8, true
				case .U16: return types.I16, true
				case .U32: return types.U32, true
				case .U64: return types.I64, true
				case .U128: return types.I128, true
				case .I8, .I16, .I32, .I64, .Int, .I128: return inner_id, true
				}
			}
			return types.INVALID, false
		}
	}
	if e != nil && e.type_expr != nil {
		if e.type_expr.kind == .Named && e.type_expr.pkg == "" && len(e.type_expr.type_args) == 0 {
			if _, found := type_id_from_name(tt, e.type_expr.name); !found {
				diag.add(diags, e.type_expr.pos, "unknown type '%s' in %s", e.type_expr.name, intrinsic)
				return types.INVALID, false
			}
		}
		return resolve_type_expr(tt, e.type_expr, diags, intrinsic)
	}
	if e == nil {
		diag.add(diags, 0, "'%s' expects a type name", intrinsic)
		return types.INVALID, false
	}
	if e.kind == .Field && e.left != nil {
		base_id_f: types.ID = types.INVALID
		if e.left.kind == .Struct_Literal && e.left.type_expr != nil {
			bid_f, bid_f_ok := resolve_type_expr(tt, e.left.type_expr, diags, intrinsic)
			if bid_f_ok { base_id_f = bid_f }
		} else if e.left.kind == .Struct_Literal && e.left.name != "" {
			base_id_f = types.find_named(tt, e.left.name)
		} else if e.left.kind == .Ident {
			if tid_f, tid_f_ok := type_id_from_name(tt, e.left.name); tid_f_ok { base_id_f = tid_f }
		} else {
			rid_f, rid_f_ok := resolve_type_arg(tt, e.left, diags, intrinsic)
			if rid_f_ok { base_id_f = rid_f }
		}
		if base_id_f != types.INVALID {
			if types.is_distinct(tt, base_id_f) { base_id_f = types.elem_of(tt, base_id_f) }
			if types.kind_of(tt, base_id_f) == .Struct {
				fdata_f := types.struct_data(tt, base_id_f)
				for fld_f in fdata_f.fields {
					if fld_f.name == e.name {
						return fld_f.type, true
					}
				}
			}
		}
		return types.INVALID, false
	}
	if e.kind != .Ident {
diag.add(diags, e.pos, "'%s' expects a type name", intrinsic)
		return types.INVALID, false
	}
	if sid, sok := types.lookup_subst(tt, e.name); sok {
		return sid, true
	}
	id, found := type_id_from_name(tt, e.name)
	if !found {
		diag.add(diags, e.pos, "unknown type '%s' in %s", e.name, intrinsic)
		return types.INVALID, false
	}
	return id, true
}

@(private)
eval_type_query_intrinsic :: proc(tt: ^types.Table, e: ^ast.Expr, diags: ^diag.List) -> (value: u64, ok: bool) {
	switch e.name {
	case "size_of", "align_of":
		if len(e.args) != 1 {
			diag.add(diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
			return 0, false
		}
		id, id_ok := resolve_type_arg(tt, e.args[0], diags, e.name)
		if !id_ok {
			return 0, false
		}
		if e.name == "size_of" {
			return u64(types.size_of(tt, id)), true
		}
		return u64(types.align_of(tt, id)), true

	case "offset_of":
		if len(e.args) != 2 {
			diag.add(diags, e.pos, "'offset_of' expects exactly 2 arguments, got %d", len(e.args))
			return 0, false
		}
		id, id_ok := resolve_type_arg(tt, e.args[0], diags, e.name)
		if !id_ok {
			return 0, false
		}
		if types.kind_of(tt, id) != .Struct {
			diag.add(diags, e.args[0].pos, "'offset_of' requires a struct type, got %s", type_name(tt, id))
			return 0, false
		}
		field_expr := e.args[1]
		field_name: string
		if field_expr == nil {
			diag.add(diags, e.pos, "'offset_of' expects a field name")
			return 0, false
		}
		#partial switch field_expr.kind {
		case .Ident:
			field_name = field_expr.name
		case .String_Literal:
			field_name = string(field_expr.string_bytes)
		case:
			diag.add(diags, field_expr.pos, "'offset_of' expects a field name")
			return 0, false
		}
		data := types.struct_data(tt, id)
		for field in data.fields {
			if field.name == field_name {
				return u64(field.offset), true
			}
		}
		diag.add(diags, field_expr.pos, "struct '%s' has no field '%s'", type_name(tt, id), field_name)
		return 0, false
	}
	return 0, false
}

@(private)
const_int_op_needs_wide :: proc(op: ast.Binary_Op, left, right: Const_Value) -> bool {
	if left.int_wide || right.int_wide {
		return true
	}
	la := i128(i64(left.int_value))
	rb := i128(i64(right.int_value))
	res: i128
	#partial switch op {
	case .Add: res = la + rb
	case .Sub: res = la - rb
	case .Mul: res = la * rb
	case .Shl:
		if rb < 0 { return false }
		if rb >= 64 { return la != 0 }
		res = la << uint(rb)
	case: return false
	}
	return res > i128(max(i64)) || res < i128(min(i64))
}

const_to_u128 :: proc(v: Const_Value) -> u128 {
	return (u128(v.int_hi) << 64) | u128(v.int_value)
}

@(private)
const_from_u128 :: proc(type_id: types.ID, v: u128, wide: bool = false) -> Const_Value {
	return Const_Value{type = type_id, int_value = u64(v), int_hi = u64(v >> 64), int_wide = wide}
}

@(private)
const_small_value_is_negative :: proc(tt: ^types.Table, v: Const_Value) -> bool {
	if !types.is_signed_integer(tt, v.type) {
		return false
	}
	size := types.integer_size(tt, v.type)
	if size >= 8 {
		return i64(v.int_value) < 0
	}
	sign_bit := u64(1) << uint(size * 8 - 1)
	return (v.int_value & sign_bit) != 0
}

@(private)
const_int_to_type :: proc(tt: ^types.Table, val: Const_Value, target: types.ID) -> (Const_Value, bool) {
	if !types.is_integer(tt, val.type) || !types.is_integer(tt, target) {
		return {}, false
	}
	target_size := types.integer_size(tt, target)
	val_size := types.integer_size(tt, val.type)
	if val.int_wide {
		if !int_literal_fits_type128(tt, val.int_value, val.int_hi, target) {
			return {}, false
		}
		if target_size >= 16 {
			return Const_Value{type = target, int_value = val.int_value, int_hi = val.int_hi}, true
		}
		return Const_Value{type = target, int_value = wrap_int_value(tt, target, val.int_value), int_hi = 0}, true
	}
	if target_size >= 16 {
		if types.is_signed_integer(tt, target) {
			hi: u64 = 0
			if val_size >= 16 {
				hi = val.int_hi
			} else if const_small_value_is_negative(tt, val) {
				hi = ~u64(0)
			}
			return Const_Value{type = target, int_value = wrap_int_value(tt, target, val.int_value), int_hi = hi}, true
		}
		if const_small_value_is_negative(tt, val) {
			return {}, false
		}
		hi: u64 = 0
		if val_size >= 16 {
			hi = val.int_hi
		}
		return Const_Value{type = target, int_value = val.int_value, int_hi = hi}, true
	}
	if types.is_signed_integer(tt, target) {
		v := i64(val.int_value)
		bits := uint(target_size * 8)
		if bits < 64 {
			minv := -(i64(1) << (bits - 1))
			maxv := (i64(1) << (bits - 1)) - 1
			if v < minv || v > maxv {
				return {}, false
			}
		}
		return Const_Value{type = target, int_value = wrap_int_value(tt, target, val.int_value)}, true
	}
	if const_small_value_is_negative(tt, val) {
		return {}, false
	}
	bits := uint(target_size * 8)
	if bits < 64 {
		maxv := (u64(1) << bits) - 1
		if val.int_value > maxv {
			return {}, false
		}
	}
	return Const_Value{type = target, int_value = wrap_int_value(tt, target, val.int_value)}, true
}

@(private)
find_nested_override :: proc(env: ^Const_Env, name: string) -> ^ast.Const_Decl {
	if env == nil {
		return nil
	}
	if env.nested_override_index == nil {
		if len(env.nested_overrides) == 0 {
			return nil
		}
		// Build the full index once: appends keep it current, truncating
		// resizes only leave stale entries that validation rejects.
		env.nested_override_index = make(map[string]int, len(env.nested_overrides))
		for ov, i in env.nested_overrides {
			env.nested_override_index[ov.name] = i
		}
	}
	if p, ok := env.nested_override_index[name]; ok {
		if p >= 0 && p < len(env.nested_overrides) && env.nested_overrides[p].name == name {
			return env.nested_overrides[p].decl
		}
		// Stale after a truncating resize: fall through to the scan.
	} else {
		return nil
	}
	for i := len(env.nested_overrides) - 1; i >= 0; i -= 1 {
		if env.nested_overrides[i].name == name {
			env.nested_override_index[name] = i
			return env.nested_overrides[i].decl
		}
	}
	return nil
}

@(private)
push_nested_override :: proc(env: ^Const_Env, name: string, decl: ^ast.Const_Decl) {
	append(&env.nested_overrides, Nested_Override{name = name, decl = decl})
	if env.nested_override_index == nil {
		env.nested_override_index = make(map[string]int)
	}
	env.nested_override_index[name] = len(env.nested_overrides) - 1
}

@(private)
builtin_string_const :: proc(name: string) -> (string, bool) {
	switch name {
	case "ODIN_ROOT":
		if root, ok := os.lookup_env("ODIN_ROOT", context.allocator); ok && root != "" {
			if len(root) > 0 && root[len(root) - 1] == '/' {
				return root, true
			}
			with_slash := make([]u8, len(root) + 1)
			copy(with_slash, root)
			with_slash[len(root)] = '/'
			return string(with_slash), true
		}
		return "", true
	case "ODIN_OS_STRING":
		return "linux", true
	case "ODIN_ARCH_STRING":
		return "amd64", true
	case "ODIN_ENDIAN_STRING":
		return "little", true
	case "ODIN_VERSION":
		return "dev-2026-12", true
	case "ODIN_VENDOR":
		return "odinc", true
	case "ODIN_MICROARCH_STRING":
		return "x86-64", true
	case "ODIN_BUILD_PROJECT_NAME":
		return "", true
	}
	return "", false
}

@(private)
make_builtin_string_const :: proc(env: ^Const_Env, name: string, pos: int) -> (Const_Value, bool) {
	s, ok := builtin_string_const(name)
	if !ok {
		return {}, false
	}
	bytes := make([]u8, len(s))
	copy(bytes, s)
	if env != nil {
		append(&env.owned_strings, bytes)
	}
	_ = pos
	return Const_Value{type = types.STRING, string_bytes = bytes}, true
}

@(private)
hash_directive_value :: proc(algo: string, data: []u8) -> (u64, bool) {
	switch algo {
	case "adler32":
		a: u32 = 1
		b: u32 = 0
		for x in data {
			a = (a + u32(x)) % 65521
			b = (b + a) % 65521
		}
		return u64((b << 16) | a), true
	case "fnv32":
		h: u32 = 2166136261
		for x in data {
			h = (h * 16777619) ~ u32(x)
		}
		return u64(h), true
	case "fnv32a":
		h: u32 = 2166136261
		for x in data {
			h = (h ~ u32(x)) * 16777619
		}
		return u64(h), true
	case "fnv64":
		h: u64 = 14695981039346656037
		for x in data {
			h = (h * 1099511628211) ~ u64(x)
		}
		return h, true
	case "fnv64a":
		h: u64 = 14695981039346656037
		for x in data {
			h = (h ~ u64(x)) * 1099511628211
		}
		return h, true
	case "crc32":
		h: u32 = 0xFFFFFFFF
		for x in data {
			h = h ~ u32(x)
			for _ in 0..<8 {
				h = (h >> 1) ~ (u32(0xEDB88320) & (u32(0) - (h & 1)))
			}
		}
		return u64(~h), true
	case "murmur32":
		h: u32 = 0x9747b28c
		nblocks := len(data) / 4
		for i in 0..<nblocks {
			k := u32(data[i*4]) | (u32(data[i*4+1]) << 8) | (u32(data[i*4+2]) << 16) | (u32(data[i*4+3]) << 24)
			k *= 0xcc9e2d51
			k = (k << 15) | (k >> 17)
			k *= 0x1b873593
			h = h ~ k
			h = ((h << 13) | (h >> 19))
			h = h * 5 + 0xe6546b64
		}
		tail := data[nblocks*4:]
		k1: u32 = 0
		if len(tail) == 3 {
			k1 = k1 ~ (u32(tail[2]) << 16)
			k1 = k1 ~ (u32(tail[1]) << 8)
			k1 = k1 ~ u32(tail[0])
			k1 *= 0xcc9e2d51
			k1 = (k1 << 15) | (k1 >> 17)
			k1 *= 0x1b873593
			h = h ~ k1
		} else if len(tail) == 2 {
			k1 = k1 ~ (u32(tail[1]) << 8)
			k1 = k1 ~ u32(tail[0])
			k1 *= 0xcc9e2d51
			k1 = (k1 << 15) | (k1 >> 17)
			k1 *= 0x1b873593
			h = h ~ k1
		} else if len(tail) == 1 {
			k1 = k1 ~ u32(tail[0])
			k1 *= 0xcc9e2d51
			k1 = (k1 << 15) | (k1 >> 17)
			k1 *= 0x1b873593
			h = h ~ k1
		}
		h = h ~ u32(len(data))
		h = h ~ (h >> 16)
		h *= 0x85ebca6b
		h = h ~ (h >> 13)
		h *= 0xc2b2ae35
		h = h ~ (h >> 16)
		return u64(h), true
	case "murmur64":
		seed: u64 = 0x9747b28c
		m: u64 = 0xc6a4a7935bd1e995
		r: u64 = 47
		h: u64 = seed ~ (u64(len(data)) * m)
		nblocks := len(data) / 8
		for i in 0..<nblocks {
			k: u64 = u64(data[i*8]) | (u64(data[i*8+1]) << 8) | (u64(data[i*8+2]) << 16) | (u64(data[i*8+3]) << 24) | (u64(data[i*8+4]) << 32) | (u64(data[i*8+5]) << 40) | (u64(data[i*8+6]) << 48) | (u64(data[i*8+7]) << 56)
			k *= m
			k = k ~ (k >> r)
			k *= m
			h = h ~ k
			h *= m
		}
		tail := data[nblocks*8:]
		rem := len(tail)
		if rem > 0 {
			tail_k: u64 = 0
			if rem >= 7 { tail_k = tail_k ~ (u64(tail[6]) << 48) }
			if rem >= 6 { tail_k = tail_k ~ (u64(tail[5]) << 40) }
			if rem >= 5 { tail_k = tail_k ~ (u64(tail[4]) << 32) }
			if rem >= 4 { tail_k = tail_k ~ (u64(tail[3]) << 24) }
			if rem >= 3 { tail_k = tail_k ~ (u64(tail[2]) << 16) }
			if rem >= 2 { tail_k = tail_k ~ (u64(tail[1]) << 8) }
			if rem >= 1 { tail_k = tail_k ~ u64(tail[0]) }
			h = h ~ tail_k
			h *= m
		}
		h = h ~ (h >> r)
		h *= m
		h = h ~ (h >> r)
		return h, true
	}
	return 0, false
}

// Resolve Index/Field chains through const declarations and literal
// aggregates to the underlying leaf expression (for #hash operands
// such as `vectors[0].s` where the aggregate bytes do not retain
// string contents).
@(private)
resolve_const_path :: proc(env: ^Const_Env, e: ^ast.Expr) -> (^ast.Expr, types.ID) {
	if e == nil {
		return nil, types.INVALID
	}
	#partial switch e.kind {
	case .Ident:
		ci := find_const_at(env, e.name, e.pos)
		if ci >= 0 && env.entries[ci].decl.expr != nil {
			return resolve_const_path(env, env.entries[ci].decl.expr)
		}
		return e, types.INVALID
	case .Index:
		if e.right == nil || e.right.kind != .Int_Literal {
			return e, types.INVALID
		}
		base, _ := resolve_const_path(env, e.left)
		if base != nil && (base.kind == .Array_Literal || base.kind == .Set_Literal) {
			idx := int(e.right.int_value)
			if idx >= 0 && idx < len(base.args) && base.args[idx] != nil {
				elem_ctx := types.INVALID
				if base.type_expr != nil {
					scratch_ic: diag.List
					if tid_ic, tid_ok_ic := resolve_type_expr(env.tt, base.type_expr, &scratch_ic, "array type"); tid_ok_ic && tid_ic != types.INVALID {
						elem_ctx = types.elem_of(env.tt, tid_ic)
					}
					diag.destroy(&scratch_ic)
				}
				elem_resolved, elem_ctx_inner := resolve_const_path(env, base.args[idx])
				if elem_ctx_inner == types.INVALID {
					elem_ctx_inner = elem_ctx
				}
				return elem_resolved, elem_ctx_inner
			}
		}
		return e, types.INVALID
	case .Field:
		base, base_ctx := resolve_const_path(env, e.left)
		if base != nil && (base.kind == .Struct_Literal || base.kind == .Set_Literal) {
			for an, ai in base.arg_names {
				if an == e.name && ai < len(base.args) {
					return resolve_const_path(env, base.args[ai])
				}
			}
			ctx_id := base_ctx
			if base.type_expr != nil {
				scratch_rp: diag.List
				if tid_rp, tid_ok_rp := resolve_type_expr(env.tt, base.type_expr, &scratch_rp, "struct type"); tid_ok_rp {
					ctx_id = tid_rp
				}
				diag.destroy(&scratch_rp)
			}
			if ctx_id != types.INVALID {
				base_ctx2 := ctx_id
				for types.is_distinct(env.tt, base_ctx2) {
					base_ctx2 = types.elem_of(env.tt, base_ctx2)
				}
				if types.kind_of(env.tt, base_ctx2) == .Struct {
					sd_ctx := types.struct_data(env.tt, base_ctx2)
					for fld_ctx, fi_ctx in sd_ctx.fields {
						if fld_ctx.name == e.name && fi_ctx < len(base.args) {
							return resolve_const_path(env, base.args[fi_ctx])
						}
					}
				}
			}
		}
		return e, types.INVALID
	}
	return e, types.INVALID
}

@(private)
hash_directive_const_bytes :: proc(env: ^Const_Env, e: ^ast.Expr) -> ([]u8, bool) {
	ee := e
	if leaf, _ := resolve_const_path(env, ee); leaf != nil && leaf != ee {
		ee = leaf
	}
	cv, cv_ok := const_eval_expr(env, ee, false)
	if !cv_ok {
		return nil, false
	}
	if cv.type == types.STRING || cv.type == types.CSTRING {
		return cv.string_bytes, true
	}
	if types.is_integer(env.tt, cv.type) {
		buf := make([]u8, 8)
		for i in 0 ..< 8 {
			buf[i] = u8((cv.int_value >> uint(i * 8)) & 0xFF)
		}
		return buf, true
	}
	if cv.bytes != nil {
		return cv.bytes, true
	}
	return nil, false
}

@(private)
const_exec_stmts :: proc(env: ^Const_Env, stmts: []^ast.Stmt) -> (ret_val: Const_Value, returned: bool, ok: bool) {
	for stmt in stmts {
		if stmt == nil {
			continue
		}
		#partial switch stmt.kind {
		case .Var_Decl:
			if len(stmt.names) > 1 {
				if len(stmt.exprs) != len(stmt.names) {
					return {}, false, false
				}
				for nexpr, ni in stmt.exprs {
					nv, nv_ok := const_eval_expr(env, nexpr, false)
					if !nv_ok {
						return {}, false, false
					}
					env.locals[stmt.names[ni]] = nv
				}
			} else {
				decl_name := stmt.name
				if len(stmt.names) == 1 {
					decl_name = stmt.names[0]
				}
				if decl_name == "" || stmt.expr == nil {
					if decl_name != "" {
						env.locals[decl_name] = Const_Value{type = types.INT}
					}
					continue
				}
				nv2, nv2_ok := const_eval_expr(env, stmt.expr, false)
				if !nv2_ok {
					return {}, false, false
				}
				env.locals[decl_name] = nv2
			}
		case .Assign:
			if stmt.lhs == nil || stmt.lhs.kind != .Ident || stmt.expr == nil {
				return {}, false, false
			}
			nv3, nv3_ok := const_eval_expr(env, stmt.expr, false)
			if !nv3_ok {
				return {}, false, false
			}
			env.locals[stmt.lhs.name] = nv3
		case .If, .When:
			if stmt.init != nil {
				iv_init, iret_init, init_ok := const_exec_stmts(env, []^ast.Stmt{stmt.init})
				if iret_init {
					return iv_init, true, true
				}
				if !init_ok {
					return {}, false, false
				}
			}
			cv_if, cv_if_ok := const_eval_expr(env, stmt.cond, false)
			if !cv_if_ok || cv_if.type != types.BOOL {
				return {}, false, false
			}
			branch_if := stmt.body if cv_if.bool_value else stmt.else_body
			rv_if, rret_if, rok_if := const_exec_stmts(env, branch_if)
			if !rok_if {
				return {}, false, false
			}
			if rret_if {
				return rv_if, true, true
			}
		case .Block:
			rv_b, rret_b, rok_b := const_exec_stmts(env, stmt.body)
			if !rok_b {
				return {}, false, false
			}
			if rret_b {
				return rv_b, true, true
			}
		case .Return:
			if stmt.exprs != nil && len(stmt.exprs) > 0 {
				rv_r, rv_r_ok := const_eval_expr(env, stmt.exprs[0], false)
				if !rv_r_ok {
					return {}, false, false
				}
				return rv_r, true, true
			}
			if stmt.expr != nil {
				rv_r2, rv_r2_ok := const_eval_expr(env, stmt.expr, false)
				if !rv_r2_ok {
					return {}, false, false
				}
				return rv_r2, true, true
			}
			return Const_Value{type = types.INT}, true, true
		case .Expr:
			if stmt.expr != nil {
				_, _ = const_eval_expr(env, stmt.expr, false)
			}
		case .Using:
			continue
		case:
			return {}, false, false
		}
	}
	return {}, false, true
}

@(private)
// Evaluate a call to a plain (non-generic, non-foreign) procedure by
// interpreting its body with constant arguments. This mirrors Odin's
// compile-time procedure call evaluation (used e.g. by math.inf_f64
// in global slice initializers). Failures are silent: probing
// contexts must not leak diagnostics, and enclosing contexts report
// non-constant expressions themselves.
const_eval_proc_call :: proc(env: ^Const_Env, e: ^ast.Expr) -> (Const_Value, bool) {
	if !env.allow_proc_calls || env.ast_file == nil || env.call_depth >= 32 {
		return {}, false
	}
	callee_pc := e.name
	if callee_pc == "" && e.left != nil {
		callee_pc = e.left.name
	}
	if callee_pc == "" {
		return {}, false
	}
	apd_pc: ^ast.Proc = nil
	for &cand_pc in env.ast_file.procs {
		if cand_pc.name == callee_pc {
			apd_pc = &cand_pc
			break
		}
	}
	if apd_pc == nil {
		base_pc := call_base_name(callee_pc)
		for &cand_pc2 in env.ast_file.procs {
			if call_base_name(cand_pc2.name) == base_pc && len(cand_pc2.poly_names) == 0 {
				apd_pc = &cand_pc2
				break
			}
		}
	}
	if apd_pc == nil || apd_pc.is_foreign || !apd_pc.contextless || len(apd_pc.poly_names) > 0 || len(apd_pc.enclosing_poly_names) > 0 {
		return {}, false
	}
	saved_nd_pc := len(env.diags.items)
	defer resize(&env.diags.items, saved_nd_pc)
	if env.locals == nil {
		env.locals = make(map[string]Const_Value)
	}
	saved_locals_pc := make(map[string]Const_Value, len(env.locals))
	for lk_pc, lv_pc in env.locals {
		saved_locals_pc[lk_pc] = lv_pc
	}
	defer {
		clear(&env.locals)
		for lk2_pc, lv2_pc in saved_locals_pc {
			env.locals[lk2_pc] = lv2_pc
		}
		delete(saved_locals_pc)
	}
	// Evaluate arguments in the caller scope before binding params.
	arg_vals_pc := make([]Const_Value, len(e.args))
	defer delete(arg_vals_pc)
	arg_ok_pc := make([]bool, len(e.args))
	defer delete(arg_ok_pc)
	for av_e_pc, av_i_pc in e.args {
		av_v_pc, av_ok_pc := const_eval_expr(env, av_e_pc, false)
		arg_vals_pc[av_i_pc] = av_v_pc
		arg_ok_pc[av_i_pc] = av_ok_pc
	}
	param_arg_pc := make([]int, len(apd_pc.params))
	defer delete(param_arg_pc)
	for pi_pc in 0 ..< len(param_arg_pc) {
		param_arg_pc[pi_pc] = -1
	}
	pos_cursor_pc := 0
	for ai_pc in 0 ..< len(e.args) {
		an_pc := ""
		if ai_pc < len(e.arg_names) {
			an_pc = e.arg_names[ai_pc]
		}
		if an_pc != "" {
			for prm_pc, pi2_pc in apd_pc.params {
				if prm_pc.name == an_pc {
					param_arg_pc[pi2_pc] = ai_pc
					break
				}
			}
		} else {
			for pos_cursor_pc < len(apd_pc.params) && param_arg_pc[pos_cursor_pc] >= 0 {
				pos_cursor_pc += 1
			}
			if pos_cursor_pc < len(apd_pc.params) {
				// Skip $-poly and variadic params positionally.
				for pos_cursor_pc < len(apd_pc.params) && (len(apd_pc.params[pos_cursor_pc].name) > 0 && apd_pc.params[pos_cursor_pc].name[0] == '$') {
					pos_cursor_pc += 1
				}
				if pos_cursor_pc < len(apd_pc.params) {
					param_arg_pc[pos_cursor_pc] = ai_pc
					pos_cursor_pc += 1
				}
			}
		}
	}
	env.call_depth += 1
	defer env.call_depth -= 1
	for prm_pc2, pi3_pc in apd_pc.params {
		if prm_pc2.name == "" || prm_pc2.name == "context" || (len(prm_pc2.name) > 0 && prm_pc2.name[0] == '$') {
			continue
		}
		if prm_pc2.variadic {
			return {}, false
		}
		ai3_pc := param_arg_pc[pi3_pc]
		if ai3_pc >= 0 {
			if !arg_ok_pc[ai3_pc] {
				return {}, false
			}
			env.locals[prm_pc2.name] = arg_vals_pc[ai3_pc]
		} else if prm_pc2.default_expr != nil {
			dv_pc, dv_ok_pc := const_eval_expr(env, prm_pc2.default_expr, false)
			if !dv_ok_pc {
				return {}, false
			}
			env.locals[prm_pc2.name] = dv_pc
		} else {
			return {}, false
		}
	}
	rv_pc, rret_pc, rok_pc := const_exec_stmts(env, apd_pc.body)
	if !rok_pc || !rret_pc {
		return {}, false
	}
	return rv_pc, true
}

@(private)
read_load_file :: proc(env: ^Const_Env, pos: int, path_str: string) -> ([]u8, bool) {
	// Relative literal paths are absolutized against the source file
	// directory by the parser; anything still relative resolves vs CWD.
	full_path := path_str
	data_ld, err_ld := os.read_entire_file(full_path, context.allocator)
	if err_ld != nil {
		diag.add(env.diags, pos, "Failed to `#load` file: %s; file cannot be found", full_path)
		return nil, false
	}
	return data_ld, true
}

string_arg_value :: proc(tt: ^types.Table, e: ^ast.Expr) -> (string, bool) {
	if e == nil {
		return "", false
	}
	if e.kind == .String_Literal {
		return string(e.string_bytes), true
	}
	if e.kind == .Ident {
		if sv, ok := types.lookup_string_subst(tt, e.name); ok {
			return sv, true
		}
		if tt.string_consts != nil {
			if sv2, ok2 := tt.string_consts[e.name]; ok2 {
				return sv2, true
			}
		}
	}
	return "", false
}

const_eval_expr :: proc(env: ^Const_Env, e: ^ast.Expr, allow_i64_min_magnitude: bool) -> (val: Const_Value, ok: bool) {
	if e.kind == .Set_Literal && env.expected_type != types.INVALID {
		ek_sl := types.kind_of(env.tt, env.expected_type)
		if ek_sl == .Struct || ek_sl == .Array || ek_sl == .Bit_Set {
			copy_sl := new(ast.Expr)
			copy_sl^ = e^
			copy_sl.kind = .Struct_Literal if (ek_sl == .Struct || ek_sl == .Bit_Set) else .Array_Literal
			return const_eval_expr(env, copy_sl, allow_i64_min_magnitude)
		}
	}
	#partial switch e.kind {
	case .Int_Literal:
		_ = allow_i64_min_magnitude
		if e.type_expr != nil {
			tid_ie, tid_ie_ok := resolve_type_expr(env.tt, e.type_expr, env.diags, "type")
			if !tid_ie_ok {
				return {}, false
			}
			return Const_Value{type = types.TYPEID, int_value = u64(tid_ie)}, true
		}
		if e.int_overflow {
			if env.expected_type != types.INVALID && types.is_float(env.tt, env.expected_type) {
				return Const_Value{type = env.expected_type, float_value = const128_mag_to_f64(e.int_value, e.int_hi, false)}, true
			}
			diag.add(env.diags, e.pos, "integer literal overflows 128 bits")
			return {}, false
		}
		return Const_Value{type = types.INT, int_value = e.int_value, int_hi = e.int_hi, int_wide = e.int_hi != 0 || e.int_value > (u64(1) << 63) - 1}, true

	case .Load:
		{
			if len(e.args) != 1 {
				diag.add(env.diags, e.pos, "'#load' expects a file path argument")
				return {}, false
			}
			pv_ld, pv_ok_ld := const_eval_expr(env, e.args[0], false)
			if !pv_ok_ld || (pv_ld.type != types.STRING && pv_ld.type != types.CSTRING) {
				diag.add(env.diags, e.pos, "'#load' path must be a compile-time string")
				return {}, false
			}
			bytes_ld, bytes_ok_ld := read_load_file(env, e.pos, string(pv_ld.string_bytes))
			if !bytes_ok_ld {
				return {}, false
			}
			if e.type_expr != nil {
				tt_ld2, tt_ok_ld2 := resolve_type_expr(env.tt, e.type_expr, env.diags, "load type")
				if tt_ok_ld2 && tt_ld2 != types.INVALID {
					tk_ld2 := types.kind_of(env.tt, tt_ld2)
					if tk_ld2 == .Slice {
						return Const_Value{type = tt_ld2, bytes = bytes_ld}, true
					}
					if tk_ld2 == .CString {
						return Const_Value{type = types.CSTRING, string_bytes = bytes_ld}, true
					}
				}
			} else {
				return Const_Value{type = types.add_slice(env.tt, types.U8), bytes = bytes_ld}, true
			}
			return Const_Value{type = types.STRING, string_bytes = bytes_ld}, true
		}

	case .Hash_Directive:
		data_hd, data_ok_hd := hash_directive_const_bytes(env, e.left)
		if !data_ok_hd {
			return {}, false
		}
		hv_hd, hv_ok_hd := hash_directive_value(e.name, data_hd)
		if !hv_ok_hd {
			diag.add(env.diags, e.pos, "unknown hash algorithm '%s'", e.name)
			return {}, false
		}
		return Const_Value{type = types.INT, int_value = hv_hd}, true

	case .Imaginary_Literal:
		if e.imag_component == 1 {
			return Const_Value{type = types.QUAT256, j_value = e.float_value}, true
		}
		if e.imag_component == 2 {
			return Const_Value{type = types.QUAT256, k_value = e.float_value}, true
		}
		return Const_Value{type = types.COMPLEX128, float_value = 0, imag_value = e.float_value}, true

	case .Float_Literal:
		return Const_Value{type = types.F64, float_value = e.float_value}, true

	case .Char_Literal:
		return Const_Value{type = types.RUNE, int_value = e.int_value}, true

	case .Bool_Literal:
		return Const_Value{type = types.BOOL, bool_value = e.bool_value}, true

	case .String_Literal:
		return Const_Value{type = types.STRING, string_bytes = e.string_bytes}, true

	case .Nil_Literal:
		diag.add(env.diags, e.pos, "'nil' is not a compile-time constant without a type")
		return {}, false

	case .Ident:
		if env.locals != nil {
			if lv_loc, lv_loc_ok := env.locals[e.name]; lv_loc_ok {
				return lv_loc, true
			}
		}
		{
			if cval_bstr, ok_bstr := make_builtin_string_const(env, e.name, e.pos); ok_bstr {
				return cval_bstr, true
			}
			builtin_consts := [24]struct {
				name: string,
				type_name: string,
				value: u64,
			}{
				{"ODIN_ARCH", "Odin_Arch", 1},
				{"ODIN_OS", "Odin_OS", 3},
				{"ODIN_ENDIAN", "Odin_Endian", 0},
				{"ODIN_PLATFORM_SUBTARGET", "Odin_Platform_Subtarget", 0},
				{"ODIN_DEFAULT_TO_NIL_ALLOCATOR", "bool", 0},
				{"ODIN_BEDROCK", "bool", 0},
				{"ODIN_NO_CRT", "bool", 0},
				{"ODIN_USE_SEPARATE_MODULES", "bool", 0},
				{"ODIN_NO_ENTRY_POINT", "bool", 0},
				{"__ODIN_LLVM_F16_SUPPORTED", "bool", 0},
				{"ODIN_NO_RTTI", "bool", 0},
				{"ODIN_DISABLE_ASSERT", "bool", 0},
				{"ODIN_ERROR_POS_STYLE", "Error_Pos_Style", 0},
				{"ODIN_OPTIMIZATION_MODE", "Odin_Optimization_Mode", 0},
				{"ODIN_BUILD_MODE", "Odin_Build_Mode", 0},
				{"NO_DEFAULT_TEMP_ALLOCATOR", "bool", 0},
				{"ODIN_SANITIZER_FLAGS", "Odin_Sanitizer_Flags", 0},
				{"ODIN_VALGRIND_SUPPORT", "bool", 0},
				{"ODIN_NO_BOUNDS_CHECK", "bool", 0},
				{"ODIN_NO_TYPE_ASSERT", "bool", 0},
				{"ODIN_DEFAULT_TO_PANIC_ALLOCATOR", "bool", 0},
				{"ODIN_TEST", "bool", 0},
				{"__ODIN_INTERNAL_BY_REFERENCE", "bool", 0},
				{"ODIN_DEBUG", "bool", 0},
			}
			for bc in builtin_consts {
				if e.name == bc.name {
					tid := types.BOOL if bc.type_name == "bool" else types.find_named(env.tt, bc.type_name)
					if tid != types.INVALID {
						bcv := bc.value
						if bc.name == "ODIN_TEST" && test_mode_active {
							bcv = 1
						}
						return Const_Value{type = tid, int_value = bcv}, true
					}
				}
			}
		}
		if iv, iv_ok := types.lookup_int_subst(env.tt, e.name); iv_ok {
			itype_ce := types.INT
			if at3, at3_ok := types.lookup_int_subst_type(env.tt, e.name); at3_ok {
				itype_ce = at3
			}
			if itype_ce == types.BOOL {
				return Const_Value{type = types.BOOL, bool_value = iv != 0, int_value = u64(iv)}, true
			}
			return Const_Value{type = itype_ce, int_value = wrap_int_value(env.tt, itype_ce, u64(iv))}, true
		}
		{
			dbuf := make([]u8, 1 + len(e.name))
			dbuf[0] = '$'
			copy(dbuf[1:], e.name)
			iv2, iv2_ok := types.lookup_int_subst(env.tt, string(dbuf))
			itype_ce2 := types.INT
			if at_ce2, at_ce2_ok := types.lookup_int_subst_type(env.tt, string(dbuf)); at_ce2_ok {
				itype_ce2 = at_ce2
			}
			delete(dbuf)
			if iv2_ok {
				if itype_ce2 == types.BOOL {
					return Const_Value{type = types.BOOL, bool_value = iv2 != 0, int_value = u64(iv2)}, true
				}
				return Const_Value{type = itype_ce2, int_value = wrap_int_value(env.tt, itype_ce2, u64(iv2))}, true
			}
		}
		if sid_ce, sid_ce_ok := types.lookup_subst(env.tt, e.name); sid_ce_ok {
			return Const_Value{type = types.TYPEID, int_value = u64(sid_ce)}, true
		}
		if tid_ce, tid_ce_ok := type_id_from_name(env.tt, e.name); tid_ce_ok {
			return Const_Value{type = types.TYPEID, int_value = u64(tid_ce)}, true
		}
		if ov_decl := find_nested_override(env, e.name); ov_decl != nil && ov_decl.expr != nil && !(ov_decl.expr.kind == .Ident && ov_decl.expr.name == e.name) {
			return const_eval_expr(env, ov_decl.expr, allow_i64_min_magnitude)
		}
		if env.expected_type != types.INVALID && env.enums != nil {
			exp_enum := env.expected_type
			for types.is_distinct(env.tt, exp_enum) {
				exp_enum = types.elem_of(env.tt, exp_enum)
			}
			if types.is_enum(env.tt, exp_enum) {
				if mv_exp, ok_exp := find_enum_member(env.tt, env.enums, exp_enum, e.name); ok_exp {
					return Const_Value{type = env.expected_type, int_value = mv_exp}, true
				}
			}
		}
		index := find_const_at(env, e.name, e.pos)
		if index < 0 {
			// Bare enum members are only in scope inside their own enum
			// declaration (expected_type is that enum while member values
			// are evaluated); elsewhere they are undeclared, as in Odin.
			if env.enums != nil && env.expected_type != types.INVALID {
				if env.enum_maps_ready {
					if tid_em, ok_em := env.enum_member_types[e.name]; ok_em && tid_em == env.expected_type {
						return Const_Value{type = tid_em, int_value = env.enum_member_values[e.name]}, true
					}
				} else {
					for &en2 in env.enums^ {
						if en2.id != env.expected_type {
							continue
						}
						for m2 in en2.members {
							if m2.name == e.name {
								return Const_Value{type = en2.id, int_value = m2.value}, true
							}
						}
					}
				}
			}
			if env.global_consts != nil {
				if gv, gv_ok := env.global_consts[e.name]; gv_ok {
					return gv, true
				}
			}
			if env.program != nil {
				if gi := find_global(env.program, e.name); gi >= 0 {
					g := &env.program.globals[gi]
					gk := types.kind_of(env.tt, g.type)
					if (gk == .Struct || gk == .Array || gk == .Simd || gk == .Bit_Set || gk == .Matrix) && g.aggregate_bytes != nil {
						return Const_Value{type = g.type, bytes = g.aggregate_bytes}, true
					}
					if (gk == .String || gk == .CString) && g.string_bytes != nil {
						return Const_Value{type = g.type, string_bytes = g.string_bytes}, true
					}
					// Reference to a global variable in a constant context: return
					// its already-evaluated scalar value when available (globals
					// are evaluated in order); otherwise a zero placeholder of
					// the right type so type checking can proceed.
					if types.is_float(env.tt, g.type) {
						return Const_Value{type = g.type, float_value = g.float_value}, true
					}
					if gk == .Bool {
						return Const_Value{type = g.type, bool_value = g.bool_value, int_value = g.int_value}, true
					}
					return Const_Value{type = g.type, int_value = g.int_value}, true
				}
			}
			if env.program != nil {
				if pi2 := find_proc(env.program, e.name); pi2 >= 0 {
					return Const_Value{type = proc_type_id_for_checked_proc(env.tt, &env.program.procs[pi2]), int_value = u64(pi2)}, true
				}
			}
			if is_builtin_name(e.name) {
				return Const_Value{type = types.INVALID, int_value = 0}, true
			}
			if tn_ce2, tn_ce2_ok := type_id_from_name(env.tt, e.name); tn_ce2_ok {
				return Const_Value{type = types.TYPEID, int_value = u64(tn_ce2)}, true
			}
			if e.name == "intrinsics" || e.name == "builtin" {
				return {}, false
			}
			diag.add(env.diags, e.pos, "'%s' is not a compile-time constant", e.name)
			return {}, false
		}
		if !resolve_const(env, index) {
			return {}, false
		}
		return env.entries[index].value, true

	case .Unary:
		allow_min := e.unary_op == .Neg && e.left != nil && e.left.kind == .Int_Literal
		left, left_ok := const_eval_expr(env, e.left, allow_i64_min_magnitude || allow_min)
		if !left_ok {
			return {}, false
		}
		switch e.unary_op {
		case .Complement:
			if types.is_integer(env.tt, left.type) {
				if types.integer_size(env.tt, left.type) >= 16 {
					return Const_Value{type = left.type, int_value = ~left.int_value, int_hi = ~left.int_hi}, true
				}
				return Const_Value{type = left.type, int_value = ~left.int_value}, true
			}
			diag.add(env.diags, e.pos, "unary '~' requires an integer operand in a constant expression")
			return {}, false
		case .Neg:
			if types.is_float(env.tt, left.type) {
				return Const_Value{type = left.type, float_value = -left.float_value}, true
			}
			if !types.is_integer(env.tt, left.type) {
				diag.add(env.diags, e.pos, "unary '-' requires an integer or float operand, got %s", type_name(env.tt, left.type))
				return {}, false
			}
			if types.integer_size(env.tt, left.type) >= 16 {
				return const_from_u128(left.type, u128(0) - const_to_u128(left)), true
			}
			if left.int_wide {
				if left.type == types.INT && left.int_value == (u64(1) << 63) && left.int_hi == 0 {
					return Const_Value{type = types.INT, int_value = u64(1) << 63}, true
				}
				wrapped_neg := const_from_u128(left.type, u128(0) - const_to_u128(left))
				wrapped_neg.int_wide = true
				return wrapped_neg, true
			}
			return Const_Value{type = left.type, int_value = wrap_int_value(env.tt, left.type, 0 - left.int_value)}, true
		case .Not:
			if left.type != types.BOOL {
				diag.add(env.diags, e.pos, "unary '!' requires a 'bool' operand, got %s", type_name(env.tt, left.type))
				return {}, false
			}
			return Const_Value{type = types.BOOL, bool_value = !left.bool_value}, true
		}

	case .Ternary:
		cond, cond_ok := const_eval_expr(env, e.left, false)
		if !cond_ok {
			return {}, false
		}
		if cond.type != types.BOOL && !is_b8_type(env.tt, cond.type) {
			diag.add(env.diags, e.pos, "ternary condition must be 'bool' in a constant expression")
			return {}, false
		}
		if cond.bool_value {
			return const_eval_expr(env, e.right, false)
		}
		return const_eval_expr(env, e.low, false)

	case .Binary:
		left, left_ok := const_eval_expr(env, e.left, false)
		if !left_ok {
			return {}, false
		}

		// Short-circuit logical operators.
		if e.binary_op == .LAnd || e.binary_op == .LOr {
			if left.type != types.BOOL {
				diag.add(env.diags, e.pos, "logical operator requires 'bool' operands, got %s", type_name(env.tt, left.type))
				return {}, false
			}
			if e.binary_op == .LAnd && !left.bool_value {
				return Const_Value{type = types.BOOL, bool_value = false}, true
			}
			if e.binary_op == .LOr && left.bool_value {
				return Const_Value{type = types.BOOL, bool_value = true}, true
			}
			right, right_ok := const_eval_expr(env, e.right, false)
			if !right_ok {
				return {}, false
			}
			if right.type != types.BOOL {
				diag.add(env.diags, e.pos, "logical operator requires 'bool' operands, got bool and %s", type_name(env.tt, right.type))
				return {}, false
			}
			return Const_Value{type = types.BOOL, bool_value = right.bool_value}, true
		}

		right: Const_Value
		right_ok := false
		if e.right.kind == .Implicit_Selector {
			exp_id := left.type
			for types.is_distinct(env.tt, exp_id) {
				exp_id = types.elem_of(env.tt, exp_id)
			}
			if types.kind_of(env.tt, exp_id) == .Bit_Set {
				exp_id = types.bitset_elem(env.tt, exp_id)
			}
			if types.is_enum(env.tt, exp_id) && env.enums != nil {
				if mv2, mv_ok2 := find_enum_member(env.tt, env.enums, exp_id, e.right.name); mv_ok2 {
					right = Const_Value{type = exp_id, int_value = mv2}
					right_ok = true
				}
			}
		}
		if !right_ok {
			right, right_ok = const_eval_expr(env, e.right, false)
		}
		if !right_ok {
			return {}, false
		}

		// Coerce untyped-style integer literals in mixed int/float operations.
		if types.is_float(env.tt, left.type) && right.type == types.INT {
			if right.int_wide {
				rfv := right.float_value if right.float_value != 0 else const_wide_to_f64(right, wide_literal_neg(e.right))
				right = Const_Value{type = left.type, float_value = rfv}
			} else {
				right = Const_Value{type = left.type, float_value = f64(i64(right.int_value))}
			}
		} else if types.is_float(env.tt, right.type) && left.type == types.INT {
			if left.int_wide {
				lfv := left.float_value if left.float_value != 0 else const_wide_to_f64(left, wide_literal_neg(e.left))
				left = Const_Value{type = right.type, float_value = lfv}
			} else {
				left = Const_Value{type = right.type, float_value = f64(i64(left.int_value))}
			}
		}

		// Coerce an untyped INT constant/literal to the other integer operand's
		// fixed-width type when the value fits.
		if types.is_integer(env.tt, left.type) && types.is_integer(env.tt, right.type) && left.type != right.type {
			if left.type == types.INT {
				coerced, coerced_ok := const_int_to_type(env.tt, left, right.type)
				if !coerced_ok {
					diag.add(env.diags, e.pos, "cannot convert constant of type int to %s", type_name(env.tt, right.type))
					return {}, false
				}
				left = coerced
			} else if right.type == types.INT {
				coerced, coerced_ok := const_int_to_type(env.tt, right, left.type)
				if !coerced_ok {
								diag.add(env.diags, e.pos, "cannot convert constant of type int to %s", type_name(env.tt, left.type))
					return {}, false
				}
				right = coerced
			}
		}
		if left.type == types.INT && right.type == types.INT && (left.int_wide || right.int_wide || const_int_op_needs_wide(e.binary_op, left, right)) {
			to_i128_w :: proc(v: Const_Value) -> i128 {
				hi_w := v.int_hi
				if !v.int_wide && i64(v.int_value) < 0 { hi_w = ~u64(0) }
				return transmute(i128)((u128(hi_w) << 64) | u128(v.int_value))
			}
			la_w := to_i128_w(left)
			rb_w := to_i128_w(right)
			#partial switch e.binary_op {
			case .Lt, .Le, .Gt, .Ge, .Eq, .Ne:
				res_w := false
				#partial switch e.binary_op {
				case .Lt: res_w = la_w < rb_w
				case .Le: res_w = la_w <= rb_w
				case .Gt: res_w = la_w > rb_w
				case .Ge: res_w = la_w >= rb_w
				case .Eq: res_w = la_w == rb_w
				case .Ne: res_w = la_w != rb_w
				}
				return Const_Value{type = types.BOOL, bool_value = res_w}, true
			case .Add, .Sub, .Mul, .And, .Or, .Xor, .AndNot, .Shl, .Shr, .Quo, .Rem, .Mod:
				res128_w: i128
				#partial switch e.binary_op {
				case .Add: res128_w = la_w + rb_w
				case .Sub: res128_w = la_w - rb_w
				case .Mul: res128_w = la_w * rb_w
				case .And: res128_w = la_w & rb_w
				case .Or: res128_w = la_w | rb_w
				case .Xor: res128_w = la_w ~ rb_w
				case .AndNot: res128_w = la_w & ~rb_w
				case .Shl:
					if rb_w < 0 {
						diag.add(env.diags, e.pos, "shift amount out of range in constant expression")
						return {}, false
					}
					if rb_w >= 128 {
						if la_w != 0 {
							// Beyond the 128-bit constant representation; saturate
							// so float bounds (e.g. `1 << 128`) stay ordered.
							return Const_Value{type = types.INT, int_value = ~u64(0), int_hi = ~u64(0), int_wide = true}, true
						}
						res128_w = 0
					} else {
						res128_w = la_w << uint(rb_w)
					}
				case .Shr:
					if rb_w < 0 {
						diag.add(env.diags, e.pos, "shift amount out of range in constant expression")
						return {}, false
					}
					if rb_w >= 127 {
						res128_w = -1 if la_w < 0 else 0
					} else {
						res128_w = la_w >> uint(rb_w)
					}
				case .Quo, .Rem, .Mod:
					if rb_w == 0 {
						diag.add(env.diags, e.pos, "division by zero in constant expression")
						return {}, false
					}
					if e.binary_op == .Quo {
						res128_w = la_w / rb_w
					} else if e.binary_op == .Rem {
						res128_w = la_w % rb_w
					} else {
						r_w := la_w % rb_w
						if r_w != 0 && ((r_w < 0) != (rb_w < 0)) { r_w += rb_w }
						res128_w = r_w
					}
				}
				res_u128_w := transmute(u128)res128_w
				hi_res_w := u64(res_u128_w >> 64)
				if hi_res_w == 0 || hi_res_w == ~u64(0) {
					lo_res_w := u64(res_u128_w)
					return Const_Value{type = types.INT, int_value = lo_res_w, int_wide = lo_res_w > 0x7fffffffffffffff && hi_res_w == 0}, true
				}
				return Const_Value{type = types.INT, int_value = u64(res_u128_w), int_hi = hi_res_w, int_wide = true}, true
			}
			diag.add(env.diags, e.pos, "integer literal is out of range for 'int'")
			return {}, false
		}
		left_bs_c := strip_distinct_id(env.tt, left.type)
		right_bs_c := strip_distinct_id(env.tt, right.type)
		if types.kind_of(env.tt, left_bs_c) == .Bit_Set && types.kind_of(env.tt, right_bs_c) == .Bit_Set && types.bitset_elem(env.tt, left_bs_c) == types.bitset_elem(env.tt, right_bs_c) && types.info_of(env.tt, left_bs_c).bitset_lower == types.info_of(env.tt, right_bs_c).bitset_lower && (e.binary_op == .Or || e.binary_op == .And || e.binary_op == .Xor || e.binary_op == .Add || e.binary_op == .Sub) {
			nbits := types.info_of(env.tt, left_bs_c).array_len
			mask: u64 = ~u64(0)
			if nbits < 64 {
				mask = (u64(1) << uint(nbits)) - 1
			}
			res: u64
			if e.binary_op == .Or || e.binary_op == .Add {
				res = left.int_value | right.int_value
			} else if e.binary_op == .And {
				res = left.int_value & right.int_value
			} else if e.binary_op == .Sub {
				res = left.int_value & ~right.int_value
			} else {
				res = left.int_value ~ right.int_value
			}
			return Const_Value{type = left.type, int_value = res & mask}, true
		}
		if e.binary_op == .In && types.kind_of(env.tt, right.type) == .Bit_Set {
			lower_in := types.info_of(env.tt, right.type).bitset_lower
			bit_in := i64(left.int_value) - lower_in
			if bit_in < 0 || bit_in >= 64 || types.size_of(env.tt, right.type)*8 <= int(bit_in) {
				return Const_Value{type = types.BOOL, bool_value = false}, true
			}
			return Const_Value{type = types.BOOL, bool_value = ((right.int_value >> uint(bit_in)) & 1) == 1}, true
		}
		if types.is_quaternion(env.tt, left.type) || types.is_quaternion(env.tt, right.type) {
			quat_comps :: proc(tt2: ^types.Table, v: Const_Value) -> ([4]f64, bool) {
				if types.is_quaternion(tt2, v.type) {
					return [4]f64{v.float_value, v.imag_value, v.j_value, v.k_value}, true
				}
				if types.is_complex(tt2, v.type) {
					return [4]f64{v.float_value, v.imag_value, 0, 0}, true
				}
				if types.is_float(tt2, v.type) {
					return [4]f64{v.float_value, 0, 0, 0}, true
				}
				if types.is_integer(tt2, v.type) {
					fv: f64 = f64(v.int_value) if types.is_unsigned_integer(tt2, v.type) else f64(i64(v.int_value))
					return [4]f64{fv, 0, 0, 0}, true
				}
				return {}, false
			}
			lc, lok_q := quat_comps(env.tt, left)
			rc, rok_q := quat_comps(env.tt, right)
			if lok_q && rok_q {
				res_q_t := left.type if types.is_quaternion(env.tt, left.type) else right.type
				#partial switch e.binary_op {
				case .Add:
					return Const_Value{type = res_q_t, float_value = lc[0] + rc[0], imag_value = lc[1] + rc[1], j_value = lc[2] + rc[2], k_value = lc[3] + rc[3]}, true
				case .Sub:
					return Const_Value{type = res_q_t, float_value = lc[0] - rc[0], imag_value = lc[1] - rc[1], j_value = lc[2] - rc[2], k_value = lc[3] - rc[3]}, true
				case .Mul:
					return Const_Value{type = res_q_t,
						float_value = lc[0]*rc[0] - lc[1]*rc[1] - lc[2]*rc[2] - lc[3]*rc[3],
						imag_value = lc[0]*rc[1] + lc[1]*rc[0] + lc[2]*rc[3] - lc[3]*rc[2],
						j_value = lc[0]*rc[2] - lc[1]*rc[3] + lc[2]*rc[0] + lc[3]*rc[1],
						k_value = lc[0]*rc[3] + lc[1]*rc[2] - lc[2]*rc[1] + lc[3]*rc[0]}, true
				case .Quo:
					den_q := rc[0]*rc[0] + rc[1]*rc[1] + rc[2]*rc[2] + rc[3]*rc[3]
					if den_q == 0 {
						diag.add(env.diags, e.pos, "division by zero in constant expression")
						return {}, false
					}
					// p / q = p * conj(q) / |q|^2
					cr := [4]f64{rc[0], -rc[1], -rc[2], -rc[3]}
					return Const_Value{type = res_q_t,
						float_value = (lc[0]*cr[0] - lc[1]*cr[1] - lc[2]*cr[2] - lc[3]*cr[3]) / den_q,
						imag_value = (lc[0]*cr[1] + lc[1]*cr[0] + lc[2]*cr[3] - lc[3]*cr[2]) / den_q,
						j_value = (lc[0]*cr[2] - lc[1]*cr[3] + lc[2]*cr[0] + lc[3]*cr[1]) / den_q,
						k_value = (lc[0]*cr[3] + lc[1]*cr[2] - lc[2]*cr[1] + lc[3]*cr[0]) / den_q}, true
				case .Eq:
					return Const_Value{type = types.BOOL, bool_value = lc == rc}, true
				case .Ne:
					return Const_Value{type = types.BOOL, bool_value = lc != rc}, true
				case:
					diag.add(env.diags, e.pos, "operator requires matching quaternion operands")
					return {}, false
				}
			}
		}
		if types.is_complex(env.tt, right.type) && !types.is_complex(env.tt, left.type) && (types.is_integer(env.tt, left.type) || types.is_float(env.tt, left.type)) {
			sv: f64 = left.float_value if types.is_float(env.tt, left.type) else (f64(left.int_value) if types.is_unsigned_integer(env.tt, left.type) else f64(i64(left.int_value)))
			left = Const_Value{type = right.type, float_value = sv}
		} else if types.is_complex(env.tt, left.type) && !types.is_complex(env.tt, right.type) && (types.is_integer(env.tt, right.type) || types.is_float(env.tt, right.type)) {
			sv2: f64 = right.float_value if types.is_float(env.tt, right.type) else (f64(right.int_value) if types.is_unsigned_integer(env.tt, right.type) else f64(i64(right.int_value)))
			right = Const_Value{type = left.type, float_value = sv2}
		}
		if types.is_complex(env.tt, left.type) && left.type == right.type {
			ar, ai := left.float_value, left.imag_value
			br, bi := right.float_value, right.imag_value
			#partial switch e.binary_op {
			case .Add:
				return Const_Value{type = left.type, float_value = ar + br, imag_value = ai + bi}, true
			case .Sub:
				return Const_Value{type = left.type, float_value = ar - br, imag_value = ai - bi}, true
			case .Mul:
				return Const_Value{type = left.type, float_value = ar * br - ai * bi, imag_value = ar * bi + ai * br}, true
			case .Quo:
				den := br * br + bi * bi
				if den == 0 {
diag.add(env.diags, e.pos, "division by zero in constant expression")
					return {}, false
				}
				return Const_Value{type = left.type, float_value = (ar * br + ai * bi) / den, imag_value = (ai * br - ar * bi) / den}, true
			case .Eq:
				return Const_Value{type = types.BOOL, bool_value = ar == br && ai == bi}, true
			case .Ne:
				return Const_Value{type = types.BOOL, bool_value = ar != br || ai != bi}, true
			case:
				diag.add(env.diags, e.pos, "operator requires matching complex operands")
				return {}, false
			}
		}

		switch e.binary_op {
		case .Add, .Sub, .Mul, .Quo, .Rem, .And, .Or, .Xor, .AndNot, .Shl, .Shr, .Mod:
			if e.binary_op == .Add && left.type == types.STRING && right.type == types.STRING {
				concatenated := make([]u8, len(left.string_bytes) + len(right.string_bytes))
				copy(concatenated, left.string_bytes)
				copy(concatenated[len(left.string_bytes):], right.string_bytes)
				append(&env.owned_strings, concatenated)
				return Const_Value{type = types.STRING, string_bytes = concatenated}, true
			}
			if types.is_integer(env.tt, left.type) && left.type == right.type {
				res_type := left.type
				if types.integer_size(env.tt, res_type) >= 16 {
					ua := const_to_u128(left)
					ub := const_to_u128(right)
					signed := types.is_signed_integer(env.tt, res_type)
					switch e.binary_op {
					case .Add:
						return const_from_u128(res_type, ua + ub), true
					case .Sub:
						return const_from_u128(res_type, ua - ub), true
					case .Mul:
						return const_from_u128(res_type, ua * ub), true
					case .And:
						return const_from_u128(res_type, ua & ub), true
					case .AndNot:
						return const_from_u128(res_type, ua & ~ub), true
					case .Or:
						return const_from_u128(res_type, ua | ub), true
					case .Xor:
						return const_from_u128(res_type, ua ~ ub), true
					case .Shl:
						if types.is_signed_integer(env.tt, right.type) && const_small_value_is_negative(env.tt, right) {
							diag.add(env.diags, e.pos, "shift amount out of range in constant expression")
							return {}, false
						}
						if ub >= 128 {
							return const_from_u128(res_type, 0), true
						}
						return const_from_u128(res_type, ua << uint(ub)), true
					case .Shr:
						if types.is_signed_integer(env.tt, right.type) && const_small_value_is_negative(env.tt, right) {
							diag.add(env.diags, e.pos, "shift amount out of range in constant expression")
							return {}, false
						}
						if signed {
							sa := transmute(i128)ua
							if ub >= 128 {
								return const_from_u128(res_type, transmute(u128)(sa >> 127)), true
							}
							return const_from_u128(res_type, transmute(u128)(sa >> uint(ub))), true
						}
						if ub >= 128 {
							return const_from_u128(res_type, 0), true
						}
						return const_from_u128(res_type, ua >> uint(ub)), true
					case .Quo, .Rem, .Mod:
						if ub == 0 {
							diag.add(env.diags, e.pos, "division by zero in constant expression")
							return {}, false
						}
						if signed {
							sa := transmute(i128)ua
							sb := transmute(i128)ub
							if e.binary_op == .Quo {
								return const_from_u128(res_type, transmute(u128)(sa / sb)), true
							}
							if e.binary_op == .Rem {
								return const_from_u128(res_type, transmute(u128)(sa % sb)), true
							}
							r := sa % sb
							if r != 0 && ((r < 0) != (sb < 0)) { r += sb }
							return const_from_u128(res_type, transmute(u128)r), true
						}
						if e.binary_op == .Quo {
							return const_from_u128(res_type, ua / ub), true
						}
						return const_from_u128(res_type, ua % ub), true
					case .Not_In:
						diag.add(env.diags, e.pos, "'in' requires a bit_set on the right-hand side in a constant expression")
						return {}, false
					case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .LAnd, .LOr, .In:
						unreachable()
					}
				}
				a := left.int_value
				b := right.int_value
				signed := types.is_signed_integer(env.tt, res_type)
				switch e.binary_op {
				case .Add:
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, a + b)}, true
				case .Sub:
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, a - b)}, true
				case .Mul:
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, a * b)}, true
				case .And:
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, a & b)}, true
				case .AndNot:
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, a & ~b)}, true
				case .Shl, .Shr:
					if i64(b) < 0 {
						diag.add(env.diags, e.pos, "shift amount out of range in constant expression")
						return {}, false
					}
					if b >= 64 {
						if res_type == types.INT && e.binary_op == .Shl && i64(a) >= 0 {
							if b >= 128 {
								// Beyond the 128-bit constant representation; saturate
								// so float bounds (e.g. `1 << 128`) stay ordered.
								return Const_Value{type = types.INT, int_value = ~u64(0), int_hi = ~u64(0), int_wide = true}, true
							}
							hi_sw := a << u8(b - 64)
							return Const_Value{type = types.INT, int_value = 0, int_hi = hi_sw, int_wide = true}, true
						}
						if res_type == types.INT && e.binary_op == .Shl && a != 0 && b > 64 {
							wf := f64(i64(a))
							n_wf := b
							if n_wf > 2100 { n_wf = 2100 }
							for _ in u64(0)..<n_wf {
								wf *= 2
							}
							return Const_Value{type = types.INT, int_value = 0, int_wide = true, float_value = wf}, true
						}
						shifted_big: u64 = 0
						if e.binary_op == .Shr && signed && i64(a) < 0 {
							shifted_big = ~u64(0)
						}
						return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, shifted_big)}, true
					}
					shifted: u64
					if e.binary_op == .Shl {
						shifted = a << u8(b)
					} else if signed {
						shifted = u64(i64(a) >> u8(b))
					} else {
						shifted = a >> u8(b)
					}
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, shifted)}, true
				case .Not_In:
					diag.add(env.diags, e.pos, "'in' requires a bit_set on the right-hand side in a constant expression")
					return {}, false
				case .Or:
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, a | b)}, true
				case .Xor:
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, a ~ b)}, true
								case .Mod:
					if b == 0 {
diag.add(env.diags, e.pos, "division by zero in constant expression")
						return {}, false
					}
					raw := a % b
					if signed {
						sraw := i64(a) % i64(b)
						if sraw != 0 && ((sraw < 0) != (i64(b) < 0)) {
							sraw += i64(b)
						}
						raw = u64(sraw)
					}
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, raw)}, true
case .Quo, .Rem:
					raw: u64
					if signed {
						sb := i64(b)
						if sb == 0 {
diag.add(env.diags, e.pos, "division by zero in constant expression")
							return {}, false
						}
						sa := i64(a)
						if types.integer_size(env.tt, res_type) >= 8 && a == (u64(1) << 63) && sb == -1 {
							diag.add(env.diags, e.pos, "division overflow in constant expression")
							return {}, false
						}
						if e.binary_op == .Quo {
							raw = u64(sa / sb)
						} else {
							raw = u64(sa % sb)
						}
					} else {
						if b == 0 {
diag.add(env.diags, e.pos, "division by zero in constant expression")
							return {}, false
						}
						if e.binary_op == .Quo {
							raw = a / b
						} else {
							raw = a % b
						}
					}
					return Const_Value{type = res_type, int_value = wrap_int_value(env.tt, res_type, raw)}, true
				case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .LAnd, .LOr, .In:
					unreachable()
				}
			} else if types.is_float(env.tt, left.type) && left.type == right.type {
				switch e.binary_op {
				case .Add:
					return Const_Value{type = left.type, float_value = left.float_value + right.float_value}, true
				case .Sub:
					return Const_Value{type = left.type, float_value = left.float_value - right.float_value}, true
				case .Mul:
					return Const_Value{type = left.type, float_value = left.float_value * right.float_value}, true
				case .Quo:
					if right.float_value == 0.0 {
diag.add(env.diags, e.pos, "division by zero in constant expression")
						return {}, false
					}
					return Const_Value{type = left.type, float_value = left.float_value / right.float_value}, true
				case .Mod:
					if right.float_value == 0.0 {
diag.add(env.diags, e.pos, "division by zero in constant expression")
						return {}, false
					}
					{
						q := left.float_value / right.float_value
						t: f64
						if q >= 0 {
							t = f64(u64(q))
						} else {
							t = -f64(u64(-q))
						}
						r := left.float_value - t * right.float_value
						if r != 0.0 && ((r < 0) != (right.float_value < 0)) {
							r += right.float_value
						}
						return Const_Value{type = left.type, float_value = r}, true
					}
				case .Rem, .And, .Or, .Xor, .AndNot, .Shl, .Shr, .Not_In:
					diag.add(env.diags, e.pos, "operator requires 'int' operands, got %s and %s", type_name(env.tt, left.type), type_name(env.tt, right.type))
					return {}, false
				case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .LAnd, .LOr, .In:
					unreachable()
				}
			} else {
				diag.add(env.diags, e.pos, "operator requires 'int' operands, got %s and %s", type_name(env.tt, left.type), type_name(env.tt, right.type))
				return {}, false
			}

		case .In, .Not_In:
			diag.add(env.diags, e.pos, "'in' requires a bit_set on the right-hand side in a constant expression")
			return {}, false
		case .Eq, .Ne:
			if (left.type == types.INVALID && types.kind_of(env.tt, right.type) == .Bit_Set) || (right.type == types.INVALID && types.kind_of(env.tt, left.type) == .Bit_Set) {
				other_v := right.int_value if left.type == types.INVALID else left.int_value
				return Const_Value{type = types.BOOL, bool_value = (other_v == 0) == (e.binary_op == .Eq)}, true
			}
			if left.type != right.type || (!types.is_integer(env.tt, left.type) && left.type != types.BOOL && left.type != types.STRING && !types.is_float(env.tt, left.type) && left.type != types.TYPEID) {
				diag.add(env.diags, e.pos, "cannot compare %s and %s for equality in a constant expression", type_name(env.tt, left.type), type_name(env.tt, right.type))
				return {}, false
			}
			equal := false
			if types.is_float(env.tt, left.type) {
				equal = left.float_value == right.float_value
			} else if types.is_integer(env.tt, left.type) || left.type == types.TYPEID {
				equal = left.int_value == right.int_value && left.int_hi == right.int_hi
			} else if left.type == types.BOOL {
				equal = left.bool_value == right.bool_value
			} else {
				equal = len(left.string_bytes) == len(right.string_bytes)
				if equal {
					for i in 0 ..< len(left.string_bytes) {
						if left.string_bytes[i] != right.string_bytes[i] {
							equal = false
							break
						}
					}
				}
			}
			return Const_Value{type = types.BOOL, bool_value = equal if e.binary_op == .Eq else !equal}, true

		case .Lt, .Le, .Gt, .Ge:
			if left.type != right.type || (!types.is_integer(env.tt, left.type) && !types.is_float(env.tt, left.type) && left.type != types.STRING) {
				diag.add(env.diags, e.pos, "ordered comparison requires matching integer operands or matching float operands, got %s and %s", type_name(env.tt, left.type), type_name(env.tt, right.type))
				return {}, false
			}
			result := false
			if left.type == types.STRING {
				cmp := 0
				min_len := len(left.string_bytes) if len(left.string_bytes) < len(right.string_bytes) else len(right.string_bytes)
				for i in 0 ..< min_len {
					if left.string_bytes[i] < right.string_bytes[i] {
						cmp = -1
						break
					}
					if left.string_bytes[i] > right.string_bytes[i] {
						cmp = 1
						break
					}
				}
				if cmp == 0 {
					if len(left.string_bytes) < len(right.string_bytes) {
						cmp = -1
					} else if len(left.string_bytes) > len(right.string_bytes) {
						cmp = 1
					}
				}
				#partial switch e.binary_op {
				case .Lt: result = cmp < 0
				case .Le: result = cmp <= 0
				case .Gt: result = cmp > 0
				case .Ge: result = cmp >= 0
				}
			} else if types.is_float(env.tt, left.type) {
				#partial switch e.binary_op {
				case .Lt: result = left.float_value < right.float_value
				case .Le: result = left.float_value <= right.float_value
				case .Gt: result = left.float_value > right.float_value
				case .Ge: result = left.float_value >= right.float_value
				}
			} else if types.is_signed_integer(env.tt, left.type) {
				cmp128 := 0
				if types.integer_size(env.tt, left.type) >= 16 {
					if i64(left.int_hi) < i64(right.int_hi) { cmp128 = -1 } else if i64(left.int_hi) > i64(right.int_hi) { cmp128 = 1 } else if left.int_value < right.int_value { cmp128 = -1 } else if left.int_value > right.int_value { cmp128 = 1 }
				} else {
					sa := i64(left.int_value)
					sb := i64(right.int_value)
					if sa < sb { cmp128 = -1 } else if sa > sb { cmp128 = 1 }
				}
				#partial switch e.binary_op {
				case .Lt: result = cmp128 < 0
				case .Le: result = cmp128 <= 0
				case .Gt: result = cmp128 > 0
				case .Ge: result = cmp128 >= 0
				}
			} else {
				cmp128u := 0
				if types.integer_size(env.tt, left.type) >= 16 {
					if left.int_hi < right.int_hi { cmp128u = -1 } else if left.int_hi > right.int_hi { cmp128u = 1 } else if left.int_value < right.int_value { cmp128u = -1 } else if left.int_value > right.int_value { cmp128u = 1 }
				} else {
					if left.int_value < right.int_value { cmp128u = -1 } else if left.int_value > right.int_value { cmp128u = 1 }
				}
				#partial switch e.binary_op {
				case .Lt: result = cmp128u < 0
				case .Le: result = cmp128u <= 0
				case .Gt: result = cmp128u > 0
				case .Ge: result = cmp128u >= 0
				}
			}
			return Const_Value{type = types.BOOL, bool_value = result}, true

		case .LAnd, .LOr:
			unreachable()
		}

	case .Set_Literal:
		{
			// Brace literals against aggregate expected types (slice/array/
			// struct fields) are aggregate literals, not bit_sets.
			expected_agg := env.expected_type
			if expected_agg == types.INVALID && e.type_expr != nil {
				scratch_agg: diag.List
				if te_id, te_ok := resolve_type_expr(env.tt, e.type_expr, &scratch_agg, "literal type"); te_ok {
					ek_te := types.kind_of(env.tt, strip_distinct_id(env.tt, te_id))
					if ek_te == .Slice || ek_te == .Array || ek_te == .Struct || ek_te == .Matrix || ek_te == .Soa {
						expected_agg = te_id
					}
				}
				diag.destroy(&scratch_agg)
			}
			if expected_agg != types.INVALID {
				ek_sl2 := types.kind_of(env.tt, strip_distinct_id(env.tt, expected_agg))
				if ek_sl2 == .Slice || ek_sl2 == .Array || ek_sl2 == .Struct || ek_sl2 == .Matrix || ek_sl2 == .Soa {
					target_sl2 := expected_agg
					if ek_sl2 == .Slice {
						target_sl2 = types.add_array(env.tt, types.elem_of(env.tt, strip_distinct_id(env.tt, expected_agg)), len(e.args))
					}
					buf_sl2 := make([]u8, types.size_of(env.tt, target_sl2))
					inits_sl2: [dynamic]checked.Global_Init
					if const_eval_aggregate_into(env, e, target_sl2, buf_sl2, 0, &inits_sl2) {
						for &ni_sl2 in inits_sl2 {
							if ni_sl2.bytes != nil { delete(ni_sl2.bytes) }
						}
						delete(inits_sl2)
						return Const_Value{type = expected_agg, bytes = buf_sl2}, true
					}
					for &ni_sl3 in inits_sl2 {
						if ni_sl3.bytes != nil { delete(ni_sl3.bytes) }
					}
					delete(inits_sl2)
					delete(buf_sl2)
					return {}, false
				}
			}
			elem_type := types.INVALID
			expected_elem := types.INVALID
			expected_bs_id: types.ID = types.INVALID
			if e.type_expr != nil {
				scratch_ds: diag.List
				if bt_id, bt_ok := resolve_type_expr(env.tt, e.type_expr, &scratch_ds, "bit_set type"); bt_ok && types.kind_of(env.tt, bt_id) == .Bit_Set {
					expected_elem = types.bitset_elem(env.tt, bt_id)
					expected_bs_id = bt_id
				}
				diag.destroy(&scratch_ds)
			}
			if expected_elem == types.INVALID && env.expected_type != types.INVALID && types.kind_of(env.tt, env.expected_type) == .Bit_Set {
				expected_elem = types.bitset_elem(env.tt, env.expected_type)
				expected_bs_id = env.expected_type
			}
			bs_lower: i64 = 0
			if expected_bs_id != types.INVALID {
				bs_lower = types.info_of(env.tt, expected_bs_id).bitset_lower
			}
			bits: u64 = 0
			bits_hi: u64 = 0
			for arg in e.args {
				if arg.kind == .Implicit_Selector && expected_elem != types.INVALID && env.enums != nil {
					mv, mv_ok := find_enum_member(env.tt, env.enums, expected_elem, arg.name)
					if mv_ok {
						if elem_type == types.INVALID { elem_type = expected_elem }
						bit_sel := i64(mv) - bs_lower
						if bit_sel >= 0 && bit_sel < 64 { bits |= u64(1) << uint(bit_sel) } else if bit_sel >= 64 && bit_sel < 128 { bits_hi |= u64(1) << uint(bit_sel - 64) }
						continue
					}
				}
				v, v_ok := const_eval_expr(env, arg, false)
				if !v_ok {
					return {}, false
				}
				if !types.is_integer(env.tt, v.type) && !types.is_enum(env.tt, v.type) {
					diag.add(env.diags, arg.pos, "set element must be an integer or enum value")
					return {}, false
				}
				if elem_type == types.INVALID {
					elem_type = v.type
				} else if v.type != elem_type {
					diag.add(env.diags, arg.pos, "set elements must have the same type")
					return {}, false
				}
				bit_v := i64(v.int_value) - bs_lower
				if bit_v < 0 || bit_v >= 128 {
					continue
				}
				if bit_v < 64 { bits |= u64(1) << uint(bit_v) } else { bits_hi |= u64(1) << uint(bit_v - 64) }
			}
			if elem_type == types.INVALID {
				return Const_Value{type = types.INVALID, int_value = 0}, true
			}
			if expected_bs_id != types.INVALID {
				nbits := types.info_of(env.tt, expected_bs_id).array_len
				if nbits < 64 {
					bits &= (u64(1) << uint(nbits)) - 1
					bits_hi = 0
				} else if nbits < 128 {
					bits_hi &= (u64(1) << uint(nbits - 64)) - 1
				}
				return Const_Value{type = expected_bs_id, int_value = bits, int_hi = bits_hi}, true
			}
			nbits := types.size_of(env.tt, elem_type) * 8
			if nbits > 64 {
				nbits = 64
			}
			if nbits < 64 {
				bits &= (u64(1) << uint(nbits)) - 1
			}
			return Const_Value{type = types.add_bit_set(env.tt, elem_type, nbits), int_value = bits}, true
		}

	case .Call:
		if e.name == "" && e.left != nil {
			e.name = e.left.name
		}
		ce_cb := call_base_name(e.name)
		if (ce_cb == "len" || ce_cb == "cap") && len(e.args) == 1 {
			arg_ln := e.args[0]
			callee_ln := ""
			if arg_ln.kind == .Deref && arg_ln.left != nil && arg_ln.left.kind == .Call {
				callee_ln = arg_ln.left.name
				if callee_ln == "" && arg_ln.left.left != nil {
					callee_ln = arg_ln.left.left.name
				}
			}
			if arg_ln.kind == .Deref && arg_ln.left != nil && arg_ln.left.kind == .Call && call_base_name(callee_ln) == "type_soa_field_sizes" && len(arg_ln.left.args) == 1 {
				scratch_ln: diag.List
				tid_ln, tid_ln_ok := resolve_type_arg(env.tt, arg_ln.left.args[0], &scratch_ln, "len")
				diag.destroy(&scratch_ln)
				if tid_ln_ok {
					if fc_ln, fc_ln_ok := soa_elem_field_count(env.tt, tid_ln); fc_ln_ok {
						return Const_Value{type = types.INT, int_value = u64(fc_ln)}, true
					}
				}
			}
			av_ln, av_ok_ln := const_eval_expr(env, arg_ln, false)
			if av_ok_ln {
				at_ln := av_ln.type
				if types.kind_of(env.tt, at_ln) == .Pointer {
					at_ln = types.elem_of(env.tt, at_ln)
				}
				if types.kind_of(env.tt, at_ln) == .Array || types.kind_of(env.tt, at_ln) == .Simd {
					return Const_Value{type = types.INT, int_value = u64(types.info_of(env.tt, at_ln).array_len)}, true
				}
				if av_ln.type == types.TYPEID && types.is_enum(env.tt, types.ID(av_ln.int_value)) && env.enums != nil {
					if einfo_ln := find_enum_info(env.enums, types.ID(av_ln.int_value)); einfo_ln != nil {
						return Const_Value{type = types.INT, int_value = u64(len(einfo_ln.members))}, true
					}
				}
				if av_ln.type == types.STRING {
					return Const_Value{type = types.INT, int_value = u64(len(av_ln.string_bytes))}, true
				}
			}
		}
		if ce_cb == "type_merge" && len(e.args) == 2 {
			u_tm2, u_tm_ok2 := resolve_type_arg(env.tt, e.args[0], env.diags, "type_merge")
			v_tm2, v_tm_ok2 := resolve_type_arg(env.tt, e.args[1], env.diags, "type_merge")
			if !u_tm_ok2 || !v_tm_ok2 || u_tm2 == types.INVALID || v_tm2 == types.INVALID {
				return {}, false
			}
			merged_tm2, merged_ok_tm2 := merged_union_type(env.tt, u_tm2, v_tm2, env.diags, e.pos)
			if !merged_ok_tm2 {
				return {}, false
			}
			return Const_Value{type = types.TYPEID, int_value = u64(merged_tm2)}, true
		}
		if ce_cb == "type_of" && len(e.args) == 1 {
			tid_to, tid_to_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "type_of")
			if !tid_to_ok {
				return {}, false
			}
			return Const_Value{type = types.TYPEID, int_value = u64(tid_to)}, true
		}
		if ce_cb == "offset_of_by_string" && len(e.args) == 2 {
			tid_os, tid_os_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "offset_of_by_string")
			if !tid_os_ok {
				return {}, false
			}
			tid_os = strip_distinct_id(env.tt, tid_os)
			for types.kind_of(env.tt, tid_os) == .Pointer {
				tid_os = types.elem_of(env.tt, tid_os)
				tid_os = strip_distinct_id(env.tt, tid_os)
			}
			if fname_os, fname_os_ok := string_arg_value(env.tt, e.args[1]); fname_os_ok && (types.kind_of(env.tt, tid_os) == .Struct || types.kind_of(env.tt, tid_os) == .Soa) {
				for fld_os in types.struct_data(env.tt, tid_os).fields {
					if fld_os.name == fname_os {
						return Const_Value{type = types.INT, int_value = u64(fld_os.offset)}, true
					}
				}
				if off_pf2, _, pf_ok2 := find_promoted_field(env.tt, tid_os, fname_os, 0, 0); pf_ok2 {
					return Const_Value{type = types.INT, int_value = u64(off_pf2)}, true
				}
			}
			diag.add(env.diags, e.pos, "'offset_of_by_string' field not found")
			return {}, false
		}
		if ce_cb == "type_has_field" && len(e.args) == 2 {
			tid_hf, tid_hf_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "type_has_field")
			if !tid_hf_ok {
				return {}, false
			}
			fname_hf, fname_hf_ok := string_arg_value(env.tt, e.args[1])
			if !fname_hf_ok {
				return {}, false
			}
			return Const_Value{type = types.BOOL, bool_value = type_has_field_named(env.tt, tid_hf, fname_hf)}, true
		}
		if e.name == "auto_cast" {
			if len(e.args) != 1 {
				diag.add(env.diags, e.pos, "'auto_cast' expects exactly 1 argument, got %d", len(e.args))
				return {}, false
			}
			return const_eval_expr(env, e.args[0], false)
		}
		if ce_cb == "cstring" && len(e.args) == 1 {
			inner_tc2, inner_tc2_ok := const_eval_expr(env, e.args[0], false)
			if !inner_tc2_ok {
				return {}, false
			}
			if inner_tc2.type == types.STRING || inner_tc2.type == types.CSTRING {
				inner_tc2.type = types.CSTRING
				return inner_tc2, true
			}
			if types.is_integer(env.tt, inner_tc2.type) || inner_tc2.type == types.RAWPTR || inner_tc2.type == types.TYPEID || types.kind_of(env.tt, inner_tc2.type) == .Pointer || types.kind_of(env.tt, inner_tc2.type) == .Multi_Pointer {
				return Const_Value{type = types.CSTRING, int_value = inner_tc2.int_value}, true
			}
			return {}, false
		}
		conv_target, conv_is := conversion_target(e.name)
		if !conv_is {
			if sid3, sok3 := types.lookup_subst(env.tt, e.name); sok3 {
				conv_target = sid3
				conv_is = true
			}
		}
		if !conv_is {
			if tid, tid_ok := type_id_from_name(env.tt, e.name); tid_ok {
				tk_ce0 := types.kind_of(env.tt, tid)
				if types.is_integer(env.tt, tid) || types.is_float(env.tt, tid) || tk_ce0 == .String || tk_ce0 == .CString || tk_ce0 == .Pointer || tk_ce0 == .Multi_Pointer || tk_ce0 == .Rawptr || tk_ce0 == .Matrix || tk_ce0 == .Quaternion64 || tk_ce0 == .Quaternion128 || tk_ce0 == .Quaternion256 || tk_ce0 == .Complex64 || tk_ce0 == .Complex128 || tk_ce0 == .Bool {
					conv_target = tid
					conv_is = true
				}
			}
		}
		if conv_is {
			target_type := conv_target
			if len(e.args) != 1 {
				diag.add(env.diags, e.pos, "'%s' conversion expects exactly 1 argument, got %d", e.name, len(e.args))
				return {}, false
			}
			if e.args[0].kind == .Implicit_Selector {
				enum_tid := target_type
				for types.is_distinct(env.tt, enum_tid) {
					enum_tid = types.elem_of(env.tt, enum_tid)
				}
				if types.is_enum(env.tt, enum_tid) && env.enums != nil {
					if mv, mv_ok := find_enum_member(env.tt, env.enums, enum_tid, e.args[0].name); mv_ok {
						return Const_Value{type = target_type, int_value = wrap_int_value(env.tt, target_type, mv)}, true
					}
				}
			}
			arg_val, arg_ok := const_eval_expr(env, e.args[0], false)
			if !arg_ok {
				return {}, false
			}
			arg_kind := types.kind_of(env.tt, arg_val.type)
			tgt_kind_ce := types.kind_of(env.tt, target_type)
			if e.args[0].kind == .Nil_Literal {
				return Const_Value{type = target_type, int_value = 0}, true
			}
			if tgt_kind_ce == .String && (arg_kind == .String || arg_kind == .CString) {
				arg_val.type = target_type
				return arg_val, true
			}
			if tgt_kind_ce == .CString && (arg_kind == .String || arg_kind == .CString) {
				arg_val.type = target_type
				return arg_val, true
			}
			if !types.is_integer_kind(arg_kind) && (arg_kind != .F16 && arg_kind != .F32 && arg_kind != .F64) && !types.is_enum(env.tt, arg_val.type) && !(arg_kind == .Bool && types.is_integer_kind(types.kind_of(env.tt, target_type))) && !(types.is_quaternion(env.tt, arg_val.type) && types.is_quaternion(env.tt, target_type)) && !(types.is_complex(env.tt, arg_val.type) && types.is_complex(env.tt, target_type)) && !(types.is_quaternion(env.tt, target_type) && types.is_complex(env.tt, arg_val.type)) && !(types.is_complex(env.tt, target_type) && types.is_quaternion(env.tt, arg_val.type)) {
				diag.add(env.diags, e.pos, "'%s' conversion requires a numeric argument, got %s", e.name, type_name(env.tt, arg_val.type))
				return {}, false
			}
			if arg_kind == .Bool {
				arg_val.int_value = 1 if arg_val.bool_value else 0
				arg_val.type = types.INT
				arg_kind = .Int
			}
			target_kind := types.kind_of(env.tt, target_type)
			if target_kind == .Matrix {
				minfo_mx := types.info_of(env.tt, target_type)
				if minfo_mx.mat_rows == minfo_mx.mat_cols && minfo_mx.mat_rows > 0 {
					buf_mx := make([]u8, types.size_of(env.tt, target_type))
					esize_mx := types.size_of(env.tt, minfo_mx.elem)
					for r_mx in 0 ..< minfo_mx.mat_rows {
						ev_mx := Const_Value{type = minfo_mx.elem}
						if types.is_float(env.tt, minfo_mx.elem) {
							if types.is_integer(env.tt, arg_val.type) {
								ev_mx.float_value = f64(arg_val.int_value) if types.is_unsigned_integer(env.tt, arg_val.type) else f64(i64(arg_val.int_value))
							} else {
								ev_mx.float_value = arg_val.float_value
							}
						} else {
							ev_mx.int_value = arg_val.int_value
						}
						off_mx := r_mx * (minfo_mx.mat_rows + 1) * esize_mx
						if !write_const_value_bytes(env.tt, buf_mx, off_mx, ev_mx, esize_mx) {
							delete(buf_mx)
							return {}, false
						}
					}
					return Const_Value{type = target_type, bytes = buf_mx}, true
				}
			}
			if (target_kind == .Pointer || target_kind == .Multi_Pointer || target_kind == .Rawptr) && types.is_integer(env.tt, arg_val.type) {
				return Const_Value{type = target_type, int_value = arg_val.int_value}, true
			}
			if (types.is_quaternion(env.tt, target_type) || types.is_complex(env.tt, target_type)) && (types.is_quaternion(env.tt, arg_val.type) || types.is_complex(env.tt, arg_val.type) || types.is_integer(env.tt, arg_val.type) || types.is_float(env.tt, arg_val.type)) {
				out_qc := arg_val
				out_qc.type = target_type
				if types.is_integer(env.tt, arg_val.type) {
					out_qc.float_value = f64(arg_val.int_value) if types.is_unsigned_integer(env.tt, arg_val.type) else f64(i64(arg_val.int_value))
					out_qc.imag_value = 0
					out_qc.j_value = 0
					out_qc.k_value = 0
				}
				return out_qc, true
			}
			if types.is_integer_kind(target_kind) {
				converted: u64
				converted_hi: u64 = 0
				if (arg_kind == .F16 || arg_kind == .F32 || arg_kind == .F64) {
					converted = u64(i64(arg_val.float_value))
				} else {
					converted = arg_val.int_value
					if target_type == types.I128 || target_type == types.U128 {
						converted_hi = arg_val.int_hi
						// A wide INT literal is a non-negative magnitude above
						// i64: its low word's sign bit must not sign-extend.
						if types.integer_size(env.tt, arg_val.type) < 16 && !arg_val.int_wide && const_small_value_is_negative(env.tt, arg_val) {
							converted_hi = ~u64(0)
						}
					}
				}
				return Const_Value{type = target_type, int_value = wrap_int_value(env.tt, target_type, converted), int_hi = converted_hi}, true
			}
			value: f64
			if (arg_kind == .F16 || arg_kind == .F32 || arg_kind == .F64) {
				value = arg_val.float_value
			} else if types.is_signed_integer(env.tt, arg_val.type) {
				value = f64(i64(arg_val.int_value))
			} else if arg_val.int_wide || arg_val.type == types.U64 {
				value = f64(arg_val.int_value)
			} else {
				value = f64(i64(arg_val.int_value))
			}
			if target_kind == .F16 {
				value = types.f16_bits_to_f64(types.f64_to_f16_bits(value))
			} else if target_kind == .F32 {
				value = f64(f32(value))
			}
			return Const_Value{type = target_type, float_value = value}, true
		}
		if e.name == "typeid_of" {
			if len(e.args) != 1 {
				diag.add(env.diags, e.pos, "'typeid_of' expects exactly 1 argument, got %d", len(e.args))
				return {}, false
			}
			tid, tid_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "typeid_of")
			if !tid_ok {
				return {}, false
			}
			return Const_Value{type = types.TYPEID, int_value = u64(tid)}, true
		}
		if e.name == "size_of" || e.name == "align_of" || e.name == "offset_of" {
			value, value_ok := eval_type_query_intrinsic(env.tt, e, env.diags)
			if !value_ok {
				return {}, false
			}
			return Const_Value{type = types.INT, int_value = value}, true
		}
		if ce_cb == "log2" || ce_cb == "constant_log2" {
			is_const_log2 := ce_cb == "constant_log2"
			if !is_const_log2 {
				if ci := find_const_at(env, e.name, e.pos); ci >= 0 {
					decl_expr := env.entries[ci].decl.expr
					if decl_expr != nil && decl_expr.kind == .Ident && call_base_name(decl_expr.name) == "constant_log2" {
						is_const_log2 = true
					}
				}
			}
			if is_const_log2 && len(e.args) == 1 {
				av, av_ok := const_eval_expr(env, e.args[0], false)
				if av_ok && types.is_integer(env.tt, av.type) {
					v := av.int_value
					res: u64 = 0
					for v > 1 {
						v >>= 1
						res += 1
					}
					return Const_Value{type = types.INT, int_value = res}, true
				}
			}
			if ce_cb == "log2" && len(e.args) == 1 {
				av, av_ok := const_eval_expr(env, e.args[0], false)
				if av_ok && types.is_integer(env.tt, av.type) {
					v := av.int_value
					res: u64 = 0
					for v > 1 {
						v >>= 1
						res += 1
					}
					return Const_Value{type = types.INT, int_value = res}, true
				}
			}
		}
		if (ce_cb == "type_elem_type" || ce_cb == "type_base_type" || ce_cb == "type_core_type" || ce_cb == "type_bit_set_elem_type" || ce_cb == "type_integer_to_unsigned" || ce_cb == "type_unsigned_to_integer") && len(e.args) == 1 {
			te_id, te_ok := resolve_type_arg(env.tt, e.args[0], env.diags, ce_cb)
			if !te_ok {
				return {}, false
			}
			if ce_cb == "type_elem_type" {
				return Const_Value{type = types.TYPEID, int_value = u64(types.elem_of(env.tt, te_id))}, true
			}
			if ce_cb == "type_base_type" || ce_cb == "type_core_type" {
				bid := te_id
				for types.is_distinct(env.tt, bid) {
					bid = types.elem_of(env.tt, bid)
				}
				return Const_Value{type = types.TYPEID, int_value = u64(bid)}, true
			}
			if ce_cb == "type_bit_set_elem_type" {
				if types.kind_of(env.tt, te_id) == .Bit_Set {
					return Const_Value{type = types.TYPEID, int_value = u64(types.elem_of(env.tt, te_id))}, true
				}
				return {}, false
			}
			if rid, rok := resolve_type_arg(env.tt, e, env.diags, ce_cb); rok {
				return Const_Value{type = types.TYPEID, int_value = u64(rid)}, true
			}
			return {}, false
		}
		if ce_cb == "type_fixed_capacity_dynamic_array_len_offset" && len(e.args) == 1 {
			te_id_lo, te_ok_lo := resolve_type_arg(env.tt, e.args[0], env.diags, ce_cb)
			if !te_ok_lo {
				return {}, false
			}
			kind_lo_c := types.kind_of(env.tt, strip_distinct_id(env.tt, te_id_lo))
			if kind_lo_c == .Soa && types.info_of(env.tt, strip_distinct_id(env.tt, te_id_lo)).soa_kind == 4 {
				return Const_Value{type = types.INT, int_value = u64(types.size_of(env.tt, te_id_lo) - 8)}, true
			}
			if kind_lo_c == .Dynamic && types.info_of(env.tt, strip_distinct_id(env.tt, te_id_lo)).is_fixed_cap {
				return Const_Value{type = types.INT, int_value = u64(types.fixed_cap_len_offset(env.tt, types.elem_of(env.tt, te_id_lo), types.info_of(env.tt, strip_distinct_id(env.tt, te_id_lo)).array_len))}, true
			}
			return {}, false
		}
		if ce_cb == "type_is_superset_of" && len(e.args) == 2 {
			super_id, super_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "type_is_superset_of")
			sub_id, sub_ok := resolve_type_arg(env.tt, e.args[1], env.diags, "type_is_superset_of")
			if !super_ok || !sub_ok {
				return Const_Value{type = types.BOOL, bool_value = false}, true
			}
			res_sup := true
			if types.kind_of(env.tt, super_id) == .Struct && types.kind_of(env.tt, sub_id) == .Struct {
				for sf in types.struct_data(env.tt, sub_id).fields {
					found_sup := false
					for pf in types.struct_data(env.tt, super_id).fields {
						if pf.name == sf.name && pf.type == sf.type { found_sup = true; break }
					}
					if !found_sup { res_sup = false; break }
				}
			} else {
				res_sup = false
			}
			return Const_Value{type = types.BOOL, bool_value = res_sup}, true
		}
		if ce_cb == "type_enum_is_contiguous" && len(e.args) == 1 {
			ti_ec, ti_ec_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "type_enum_is_contiguous")
			if !ti_ec_ok {
				return {}, false
			}
			return Const_Value{type = types.BOOL, bool_value = type_is_predicate(env.tt, ce_cb, ti_ec)}, true
		}
		if ce_cb == "atomic_type_is_lock_free" && len(e.args) == 1 {
			ti_lf, ti_lf_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "atomic_type_is_lock_free")
			if !ti_lf_ok {
				return {}, false
			}
			return Const_Value{type = types.BOOL, bool_value = types.size_of(env.tt, ti_lf) <= 16}, true
		}
		if (len(ce_cb) >= 8 && ce_cb[:8] == "type_is_") && len(e.args) == 1 {
			ti_id, ti_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "type_is")
			if !ti_ok {
				return {}, false
			}
			return Const_Value{type = types.BOOL, bool_value = type_is_predicate(env.tt, ce_cb, ti_id)}, true
		}
		if ce_cb == "has_target_feature" && len(e.args) == 1 {
			arg_htf := e.args[0]
			if arg_htf.kind == .String_Literal {
				return Const_Value{type = types.BOOL, bool_value = target_feature_present(string(arg_htf.string_bytes))}, true
			}
			if arg_htf.kind == .Ident && env.tt.string_consts != nil {
				if feat_s, feat_s_ok := env.tt.string_consts[arg_htf.name]; feat_s_ok {
					return Const_Value{type = types.BOOL, bool_value = target_feature_present(feat_s)}, true
				}
			}
			// Resolve a constant string argument (e.g. a file-private
			// const such as AVX2_FEATURES) through the const env.
			// Diagnostics from a failed probe are retracted: the
			// enclosing const/`when` context reports the failure.
			saved_htf := len(env.diags.items)
			av_htf, av_htf_ok := const_eval_expr(env, arg_htf, false)
			resize(&env.diags.items, saved_htf)
			if av_htf_ok && (av_htf.type == types.STRING || av_htf.type == types.CSTRING) && av_htf.string_bytes != nil {
				return Const_Value{type = types.BOOL, bool_value = target_feature_present(string(av_htf.string_bytes))}, true
			}
			return {}, false
		}
		if ce_cb == "type_bit_set_underlying_type" && len(e.args) == 1 {
			tu_id, tu_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "type_bit_set_underlying_type")
			if !tu_ok {
				return {}, false
			}
			under_tu2: types.ID = types.U64
			switch types.size_of(env.tt, tu_id) {
			case 1: under_tu2 = types.U8
			case 2: under_tu2 = types.U16
			case 4: under_tu2 = types.U32
			}
			return Const_Value{type = types.TYPEID, int_value = u64(under_tu2)}, true
		}
		if (ce_cb == "min" || ce_cb == "max") && len(e.args) >= 1 {
			is_max_ce := ce_cb == "max"
			if len(e.args) == 1 {
				scratch_mm2: diag.List
				tid_mm2, tid_mm2_ok := resolve_type_arg(env.tt, e.args[0], &scratch_mm2, e.name)
				diag.destroy(&scratch_mm2)
				if tid_mm2_ok && tid_mm2 != types.INVALID {
					if types.kind_of(env.tt, tid_mm2) == .Bool {
						return Const_Value{type = tid_mm2, bool_value = is_max_ce}, true
					}
					if types.is_enum(env.tt, tid_mm2) {
						if mn_ev2, mx_ev2, have_ev2 := enum_member_minmax(env.enums, env.tt, tid_mm2); have_ev2 {
							return Const_Value{type = tid_mm2, int_value = mx_ev2 if is_max_ce else mn_ev2}, true
						}
					}
					bits_mm2 := u64(types.size_of(env.tt, tid_mm2) * 8)
					if bits_mm2 >= 128 {
						lo128: u64 = 0
						hi128: u64 = 0
						if is_max_ce {
							if types.is_signed_integer(env.tt, tid_mm2) {
								lo128 = ~u64(0)
								hi128 = 0x7fffffffffffffff
							} else {
								lo128 = ~u64(0)
								hi128 = ~u64(0)
							}
						} else if types.is_signed_integer(env.tt, tid_mm2) {
							lo128 = 0
							hi128 = 0x8000000000000000
						}
						return Const_Value{type = tid_mm2, int_value = lo128, int_hi = hi128}, true
					}
					v_mm2: u64 = 0
					if is_max_ce {
						if types.is_signed_integer(env.tt, tid_mm2) {
							v_mm2 = (u64(1) << uint(bits_mm2 - 1)) - 1 if bits_mm2 < 64 else 0x7fffffffffffffff
						} else if bits_mm2 >= 64 {
							v_mm2 = ~u64(0)
						} else {
							v_mm2 = (u64(1) << uint(bits_mm2)) - 1
						}
					} else if types.is_signed_integer(env.tt, tid_mm2) {
						v_mm2 = u64(0x8000000000000000) if bits_mm2 >= 64 else (~u64(0) << uint(bits_mm2)) | (u64(1) << uint(bits_mm2 - 1))
					}
					return Const_Value{type = tid_mm2, int_value = wrap_int_value(env.tt, tid_mm2, v_mm2), int_wide = !types.is_signed_integer(env.tt, tid_mm2) && v_mm2 > 0x7fffffffffffffff}, true
				}
			}
			best_ce, best_ok_ce := const_eval_expr(env, e.args[0], false)
			if !best_ok_ce {
				return {}, false
			}
			for a_ce in e.args[1:] {
				v_ce, v_ok_ce := const_eval_expr(env, a_ce, false)
				if !v_ok_ce {
					return {}, false
				}
				if v_ce.type == types.INT && types.is_integer(env.tt, best_ce.type) && best_ce.type != types.INT {
					if cc2, cc_ok2 := const_int_to_type(env.tt, v_ce, best_ce.type); cc_ok2 { v_ce = cc2 }
					} else if best_ce.type == types.INT && types.is_integer(env.tt, v_ce.type) && v_ce.type != types.INT {
					if cc3, cc_ok3 := const_int_to_type(env.tt, best_ce, v_ce.type); cc_ok3 { best_ce = cc3 }
					}
				cmpv := i64(v_ce.int_value)
				cmpb := i64(best_ce.int_value)
				if !types.is_signed_integer(env.tt, best_ce.type) {
					cmpv = i64(v_ce.int_value)
					cmpb = i64(best_ce.int_value)
				}
				if (is_max_ce && cmpv > cmpb) || (!is_max_ce && cmpv < cmpb) {
					best_ce = v_ce
				}
			}
			return best_ce, true
		}
		if e.name == "transmute" && len(e.args) == 2 {
			tt_target, tt_ok := resolve_type_arg(env.tt, e.args[0], env.diags, "transmute")
			if tt_ok {
				av, av_ok2 := const_eval_expr(env, e.args[1], false)
				if av_ok2 {
					tsize := types.size_of(env.tt, tt_target)
					asize := types.size_of(env.tt, av.type)
					if tsize == asize {
						bits: u64 = av.int_value
						if av.type == types.F64 {
							bits = transmute(u64)av.float_value
						} else if av.type == types.F32 {
							bits = u64(transmute(u32)f32(av.float_value))
						}
						if tt_target == types.F64 {
							return Const_Value{type = tt_target, float_value = transmute(f64)bits}, true
						}
						if tt_target == types.F32 {
							return Const_Value{type = tt_target, float_value = f64(transmute(f32)u32(bits))}, true
						}
						return Const_Value{type = tt_target, int_value = wrap_int_value(env.tt, tt_target, bits)}, true
					}
					if types.is_integer(env.tt, tt_target) && (types.is_integer(env.tt, av.type) || av.type == types.F32 || av.type == types.F64) {
						return Const_Value{type = tt_target, int_value = wrap_int_value(env.tt, tt_target, av.int_value)}, true
					}
				}
				return {}, false
			}
		}
		if e.left != nil && e.left.kind == .Ident {
			if bt_id2 := types.find_named(env.tt, e.left.name); bt_id2 != types.INVALID && types.kind_of(env.tt, bt_id2) == .Bit_Set {
				elem_t2 := types.elem_of(env.tt, bt_id2)
				bits2: u64 = 0
				all_ok2 := true
				for arg2 in e.args {
					if arg2.kind == .Implicit_Selector && env.enums != nil {
						mv2, mv_ok2 := find_enum_member(env.tt, env.enums, elem_t2, arg2.name)
						if mv_ok2 {
							if mv2 < 64 { bits2 |= u64(1) << uint(mv2) }
							continue
						}
					}
					v2, v_ok2 := const_eval_expr(env, arg2, false)
					if !v_ok2 { all_ok2 = false; break }
					if v2.int_value < 64 { bits2 |= u64(1) << uint(v2.int_value) }
				}
				if all_ok2 {
					return Const_Value{type = bt_id2, int_value = bits2}, true
				}
			}
		}
		if (ce_cb == "constant_log2" || ce_cb == "log2") && len(e.args) == 1 {
			av_cl, av_ok_cl := const_eval_expr(env, e.args[0], false)
			if !av_ok_cl {
				if cv_ch, cv_ok_ch := cheap_const_u64(env, e.args[0], 0); cv_ok_ch {
					av_cl = Const_Value{type = types.INT, int_value = cv_ch}
					av_ok_cl = true
				}
			}
			if av_ok_cl && types.is_integer(env.tt, av_cl.type) {
				hi_cl := av_cl.int_hi
				lo_cl := av_cl.int_value
				neg_cl := types.is_signed_integer(env.tt, av_cl.type) && hi_cl != 0 && (hi_cl & (1 << 63)) != 0
				if neg_cl {
					diag.add(env.diags, e.pos, "'constant_log2' requires a positive argument")
					return {}, false
				}
				res_cl: u64 = 0
				v_cl := hi_cl
				base_cl: u64 = 0
				if v_cl == 0 {
					v_cl = lo_cl
					if v_cl == 0 {
						diag.add(env.diags, e.pos, "'constant_log2' requires a positive argument")
						return {}, false
					}
				} else {
					base_cl = 64
				}
				for v_cl > 1 {
					v_cl >>= 1
					res_cl += 1
				}
				res_cl += base_cl
				return Const_Value{type = types.INT, int_value = res_cl}, true
			}
			// Silent failure: probing contexts (decls/array-length
			// evaluation) must not leak this diagnostic; legitimate
			// uses are diagnosed by the enclosing const context.
			return {}, false
		}
		if (ce_cb == "count_ones" || ce_cb == "count_zeros" || ce_cb == "count_leading_zeros" || ce_cb == "count_trailing_zeros") && len(e.args) == 1 {
			av_cnt, av_cnt_ok := const_eval_expr(env, e.args[0], false)
			if !av_cnt_ok {
				if cv_cnt, cv_cnt_ok := cheap_const_u64(env, e.args[0], 0); cv_cnt_ok {
					av_cnt = Const_Value{type = types.INT, int_value = cv_cnt}
					av_cnt_ok = true
				}
			}
			if av_cnt_ok && types.is_integer(env.tt, av_cnt.type) {
				bw_cnt := types.size_of(env.tt, av_cnt.type) * 8
				if bw_cnt <= 0 { bw_cnt = 64 }
				lo_cnt := av_cnt.int_value
				hi_cnt := av_cnt.int_hi
				if bw_cnt < 64 {
					mask_cnt := (u64(1) << uint(bw_cnt)) - 1
					lo_cnt &= mask_cnt
					hi_cnt = 0
				}
				pop64 :: proc(v: u64) -> u64 {
					r: u64 = 0
					vv := v
					for vv != 0 {
						vv &= vv - 1
						r += 1
					}
					return r
				}
				res_cnt: u64 = 0
				if ce_cb == "count_ones" {
					res_cnt = pop64(lo_cnt) + pop64(hi_cnt)
				} else if ce_cb == "count_zeros" {
					res_cnt = u64(bw_cnt) - (pop64(lo_cnt) + pop64(hi_cnt))
				} else if ce_cb == "count_leading_zeros" {
					if bw_cnt > 64 && hi_cnt != 0 {
						lz_hi: u64 = 0
						vv_hi := hi_cnt
						for vv_hi != 0 && (vv_hi & (u64(1) << 63)) == 0 {
							vv_hi <<= 1
							lz_hi += 1
						}
						res_cnt = lz_hi
					} else if lo_cnt != 0 || hi_cnt != 0 {
						v_lz := lo_cnt
						free_lz := bw_cnt
						if bw_cnt > 64 {
							v_lz = hi_cnt
							free_lz = bw_cnt - 64
						}
						for (v_lz & (u64(1) << uint(free_lz - 1))) == 0 {
							v_lz <<= 1
							res_cnt += 1
						}
					} else {
						res_cnt = u64(bw_cnt)
					}
				} else {
					if hi_cnt != 0 || lo_cnt != 0 {
						if hi_cnt != 0 {
							v_tz := hi_cnt
							for (v_tz & 1) == 0 {
								v_tz >>= 1
								res_cnt += 1
							}
							res_cnt += 64
						} else {
							v_tz2 := lo_cnt
							for (v_tz2 & 1) == 0 {
								v_tz2 >>= 1
								res_cnt += 1
							}
						}
					} else {
						res_cnt = u64(bw_cnt)
					}
				}
				return Const_Value{type = av_cnt.type, int_value = res_cnt, int_wide = res_cnt > 0x7fffffffffffffff}, true
			}
			return {}, false
		}
		if cv_pc, cv_pc_ok := const_eval_proc_call(env, e); cv_pc_ok {
			return cv_pc, true
		}
		// Probing contexts (decls/array-length evaluation) use empty
		// envs and must not leak this diagnostic; genuine const
		// contexts have registered entries.
		// (silent: probing contexts must not leak this diagnostic)
		return {}, false

	case .Implicit_Selector:
		{
			exp_sel := env.expected_type
			for types.is_distinct(env.tt, exp_sel) {
				exp_sel = types.elem_of(env.tt, exp_sel)
			}
			if types.kind_of(env.tt, exp_sel) == .Array {
				exp_sel = types.elem_of(env.tt, exp_sel)
				for types.is_distinct(env.tt, exp_sel) {
					exp_sel = types.elem_of(env.tt, exp_sel)
				}
			}
			if types.kind_of(env.tt, exp_sel) == .Bit_Set {
				exp_sel = types.bitset_elem(env.tt, exp_sel)
			}
			if types.is_enum(env.tt, exp_sel) && env.tt.enum_member_values != nil {
				enum_name_sel := types.name_of(env.tt, exp_sel)
				key_sel := make([dynamic]u8, 0, len(enum_name_sel) + 1 + len(e.name))
				for ch_sel in 0 ..< len(enum_name_sel) { append(&key_sel, enum_name_sel[ch_sel]) }
				append(&key_sel, '.')
				for ch_sel2 in 0 ..< len(e.name) { append(&key_sel, e.name[ch_sel2]) }
				if mv_sel, mv_sel_ok := env.tt.enum_member_values[string(key_sel[:])]; mv_sel_ok {
					delete(key_sel)
					return Const_Value{type = exp_sel, int_value = mv_sel}, true
				}
				delete(key_sel)
			}
		}
		if env.enums != nil {
			matches := 0
			match_type := types.INVALID
			match_value: u64 = 0
			if env.enum_maps_ready {
				matches = env.enum_member_counts[e.name]
				if matches > 0 {
					match_type = env.enum_member_types[e.name]
					match_value = env.enum_member_values[e.name]
				}
			} else {
				for &en in env.enums^ {
					if v, ok := find_enum_member(env.tt, env.enums, en.id, e.name); ok {
						matches += 1
						match_type = en.id
						match_value = v
					}
				}
			}
			if matches == 0 && env.tt.anon_enum_members != nil {
				for aid, amembers in env.tt.anon_enum_members {
					for am in amembers {
						if am.name == e.name {
							matches += 1
							match_type = aid
							match_value = am.value
						}
					}
				}
			}
			if matches == 1 {
				return Const_Value{type = match_type, int_value = match_value}, true
			}
		}
diag.add(env.diags, e.pos, "cannot resolve implicit selector '.%s'", e.name)
		return {}, false

	case .Cast:
	{
		target, target_ok := resolve_type_arg(env.tt, e, env.diags, "cast")
		if !target_ok {
			return {}, false
		}
		operand, operand_ok := const_eval_expr(env, e.left, false)
		if !operand_ok {
			return {}, false
		}
		tk := types.kind_of(env.tt, target)
		ak := types.kind_of(env.tt, operand.type)
		if types.is_integer_kind(tk) {
			if (ak == .F16 || ak == .F32 || ak == .F64) {
				return Const_Value{type = target, int_value = wrap_int_value(env.tt, target, u64(i64(operand.float_value)))}, true
			}
			if types.is_integer_kind(ak) || ak == .Typeid {
				return Const_Value{type = target, int_value = wrap_int_value(env.tt, target, operand.int_value)}, true
			}
		}
		if (tk == .F16 || tk == .F32 || tk == .F64) {
			fv: f64
			if (ak == .F16 || ak == .F32 || ak == .F64) {
				fv = operand.float_value
			} else if types.is_integer_kind(ak) {
				fv = f64(i64(operand.int_value))
			} else {
				diag.add(env.diags, e.pos, "cannot cast constant to %s", type_name(env.tt, target))
				return {}, false
			}
			if tk == .F16 {
				fv = types.f16_bits_to_f64(types.f64_to_f16_bits(fv))
			} else if tk == .F32 {
				fv = f64(f32(fv))
			}
			return Const_Value{type = target, float_value = fv}, true
		}
		diag.add(env.diags, e.pos, "cannot cast constant of type %s to %s", type_name(env.tt, operand.type), type_name(env.tt, target))
		return {}, false
	}

	case .Field:
		// Resolve enum type id for `Ident.Member`, following type aliases
		// (e.g. `Subsampling :: image.JPEG_Subsampling`).
		enum_id_fb2: types.ID = types.INVALID
		if e.left != nil && e.left.kind == .Ident && env.tt != nil {
			enum_id_fb2 = types.find_named(env.tt, e.left.name)
			if enum_id_fb2 == types.INVALID && env.tt.aliases != nil {
				if aid_fb2, aok_fb2 := env.tt.aliases[e.left.name]; aok_fb2 {
					cand_fb2 := types.ID(aid_fb2)
					for types.is_distinct(env.tt, cand_fb2) {
						cand_fb2 = types.elem_of(env.tt, cand_fb2)
					}
					if types.is_enum(env.tt, cand_fb2) {
						enum_id_fb2 = cand_fb2
					}
				}
			}
			if enum_id_fb2 != types.INVALID && !types.is_enum(env.tt, enum_id_fb2) {
				enum_id_fb2 = types.INVALID
			}
		}
		if e.left != nil && e.left.kind == .Ident && env.tt != nil && env.tt.enum_member_values != nil {
			key_name_fb := e.left.name
			if enum_id_fb2 != types.INVALID {
				key_name_fb = types.name_of(env.tt, enum_id_fb2)
			}
			key_fb := make([dynamic]u8, 0, len(key_name_fb) + 1 + len(e.name))
			for ch_fb in 0 ..< len(key_name_fb) { append(&key_fb, key_name_fb[ch_fb]) }
			append(&key_fb, '.')
			for ch_fb2 in 0 ..< len(e.name) { append(&key_fb, e.name[ch_fb2]) }
			if mv_fb, mv_fb_ok := env.tt.enum_member_values[string(key_fb[:])]; mv_fb_ok {
				delete(key_fb)
				if enum_id_fb2 != types.INVALID {
					return Const_Value{type = enum_id_fb2, int_value = mv_fb}, true
				}
				return Const_Value{type = types.INT, int_value = mv_fb}, true
			}
			delete(key_fb)
		}
		if e.left != nil && e.left.kind == .Ident && env.enums != nil {
			enum_id := enum_id_fb2 if enum_id_fb2 != types.INVALID else find_enum_by_name(env.tt, env.enums, e.left.name)
			if enum_id != types.INVALID {
				val, ok := find_enum_member(env.tt, env.enums, enum_id, e.name)
				if !ok {
					diag.add(env.diags, e.pos, "enum '%s' has no member '%s'", e.left.name, e.name)
					return {}, false
				}
				return Const_Value{type = enum_id, int_value = val}, true
			}
		}
		{
			saved_nd_fld := len(env.diags.items)
			lv, lv_ok := const_eval_expr(env, e.left, false)
			if lv_ok {
				resize(&env.diags.items, saved_nd_fld)
				base_l := strip_distinct_id(env.tt, lv.type)
				if types.kind_of(env.tt, base_l) == .Struct && lv.bytes != nil {
					data_l := types.struct_data(env.tt, base_l)
					for fld_l in data_l.fields {
						if fld_l.name == e.name {
							if fv_l, fv_l_ok := read_const_value_at(env.tt, fld_l.type, lv.bytes, fld_l.offset); fv_l_ok {
								return fv_l, true
							}
							diag.add(env.diags, e.pos, "cannot evaluate field '%s' of constant struct", e.name)
							return {}, false
						}
					}
					diag.add(env.diags, e.pos, "struct has no field '%s'", e.name)
					return {}, false
				}
			} else {
				resize(&env.diags.items, saved_nd_fld)
			}
		}
diag.add(env.diags, e.pos, "expression is not a compile-time constant")
		return {}, false

	case .Array_Literal:
		if e.type_expr != nil {
			bid, bid_ok := resolve_type_expr(env.tt, e.type_expr, env.diags, "bit_set type")
			if bid_ok && types.kind_of(env.tt, bid) == .Bit_Set {
				elem := types.bitset_elem(env.tt, bid)
				lower_ar := types.info_of(env.tt, bid).bitset_lower
				bits: u64 = 0
				bits_hi_ar: u64 = 0
				for arg in e.args {
					bit_raw: i64
					if (arg.kind == .Field && arg.left == nil || arg.kind == .Implicit_Selector) && env.enums != nil && types.is_enum(env.tt, elem) {
						mv, mv_ok := find_enum_member(env.tt, env.enums, elem, arg.name)
						if !mv_ok {
							diag.add(env.diags, arg.pos, "enum has no member '%s'", arg.name)
							return {}, false
						}
						bit_raw = i64(mv)
					} else {
						av, av_ok := const_eval_expr(env, arg, false)
						if !av_ok {
							return {}, false
						}
						bit_raw = i64(av.int_value)
					}
					bit_idx := bit_raw - lower_ar
					if bit_idx < 0 || bit_idx >= 128 {
						diag.add(env.diags, arg.pos, "bit_set element is out of range")
						return {}, false
					}
					if bit_idx < 64 { bits |= u64(1) << uint(bit_idx) } else { bits_hi_ar |= u64(1) << uint(bit_idx - 64) }
				}
				return Const_Value{type = bid, int_value = bits, int_hi = bits_hi_ar}, true
			}
		}
		{
			arr_type_ac: types.ID = types.INVALID
			if e.type_expr != nil && e.type_expr.array_len_name == "?" {
				if e.type_expr.elem != nil {
					elem_ac, elem_ac_ok := resolve_type_expr(env.tt, e.type_expr.elem, env.diags, "array element type")
					if elem_ac_ok {
						arr_type_ac = types.add_array(env.tt, elem_ac, len(e.args))
					}
				}
			} else if e.type_expr != nil {
				at_ac, at_ac_ok := resolve_type_expr(env.tt, e.type_expr, env.diags, "array type")
				if at_ac_ok {
					arr_type_ac = at_ac
				}
			}
			if arr_type_ac == types.INVALID && env.expected_type != types.INVALID && types.kind_of(env.tt, env.expected_type) == .Array {
				arr_type_ac = env.expected_type
			}
			if arr_type_ac != types.INVALID && types.kind_of(env.tt, arr_type_ac) == .Struct {
				copy_sa := new(ast.Expr)
				copy_sa^ = e^
				copy_sa.kind = .Struct_Literal
				return const_eval_expr(env, copy_sa, allow_i64_min_magnitude)
			}
			if arr_type_ac != types.INVALID && types.kind_of(env.tt, arr_type_ac) == .Union && len(e.args) == 0 {
				zero_bytes_u := make([]u8, types.size_of(env.tt, arr_type_ac))
				return Const_Value{type = arr_type_ac, bytes = zero_bytes_u}, true
			}
			if arr_type_ac != types.INVALID && (types.kind_of(env.tt, strip_distinct_id(env.tt, arr_type_ac)) == .Array || types.kind_of(env.tt, strip_distinct_id(env.tt, arr_type_ac)) == .Simd || types.kind_of(env.tt, strip_distinct_id(env.tt, arr_type_ac)) == .Matrix) {
				arr_type_ac_base := strip_distinct_id(env.tt, arr_type_ac)
				info_ac := types.info_of(env.tt, arr_type_ac_base)
				buf_ac := make([]u8, types.size_of(env.tt, arr_type_ac))
				defer delete(buf_ac)
				stride_ac := types.size_of(env.tt, info_ac.elem)
				pos_ac := 0
				ok_ac := true
				for arg_ac, i_ac in e.args {
					if arg_ac == nil {
						pos_ac = i_ac + 1
						continue
					}
					idx_ac := pos_ac
					if i_ac < len(e.key_exprs) && e.key_exprs[i_ac] != nil {
						if e.key_exprs[i_ac].kind == .Range_Expr {
							ok_ac = false
							break
						}
						saved_exp_key := env.expected_type
						key_enum_t := types.INVALID
						if e.type_expr != nil && e.type_expr.array_len_name != "" {
							eid_k := types.find_named(env.tt, e.type_expr.array_len_name)
							if eid_k != types.INVALID && types.is_enum(env.tt, eid_k) {
								key_enum_t = eid_k
							}
						}
						if key_enum_t != types.INVALID {
							env.expected_type = key_enum_t
						}
						kv_ac, kv_ac_ok := const_eval_expr(env, e.key_exprs[i_ac], false)
						env.expected_type = saved_exp_key
						if !kv_ac_ok {
							ok_ac = false
							break
						}
						idx_ac = int(kv_ac.int_value)
					}
					if idx_ac < 0 || idx_ac >= info_ac.array_len {
						ok_ac = false
						break
					}
					pos_ac = idx_ac + 1
					saved_exp_ac := env.expected_type
					env.expected_type = info_ac.elem
					av_ac, av_ac_ok := const_eval_expr(env, arg_ac, false)
					env.expected_type = saved_exp_ac
					sidx_ac := idx_ac
					if types.kind_of(env.tt, strip_distinct_id(env.tt, arr_type_ac)) == .Matrix && info_ac.mat_cols > 0 {
						sidx_ac = idx_ac if info_ac.mat_row_major else (idx_ac % info_ac.mat_cols) * info_ac.mat_rows + idx_ac / info_ac.mat_cols
					}
					if av_ac_ok { av_ac = const_value_coerce_scalar(env.tt, av_ac, info_ac.elem) }
					if !av_ac_ok || !write_const_value_bytes(env.tt, buf_ac, sidx_ac*stride_ac, av_ac, stride_ac) {
						ok_ac = false
						break
					}
				}
				if ok_ac {
					out_bytes := make([]u8, len(buf_ac))
					copy(out_bytes, buf_ac)
					return Const_Value{type = arr_type_ac, bytes = out_bytes}, true
				}
			}
		}
diag.add(env.diags, e.pos, "expression is not a compile-time constant")
		return {}, false

	case .Struct_Literal:
		bid := types.INVALID
		if e.type_expr != nil {
			bid2, bid2_ok := resolve_type_expr(env.tt, e.type_expr, env.diags, "bit_set type")
			if bid2_ok {
				bid = bid2
			}
		} else if e.name != "" {
			bid = types.find_named(env.tt, e.name)
		}
		if bid == types.INVALID && env.expected_type != types.INVALID {
			ek_exp := types.kind_of(env.tt, env.expected_type)
			if ek_exp == .Struct || ek_exp == .Simd || ek_exp == .Array || ek_exp == .Slice || ek_exp == .Union || ek_exp == .Bit_Set || ek_exp == .Matrix {
				bid = env.expected_type
			}
		}
		if bid != types.INVALID && types.kind_of(env.tt, bid) == .Bit_Set {
			bits: u64 = 0
			bits_hi_bs: u64 = 0
			binfo_bs := types.info_of(env.tt, bid)
			lower_bs := binfo_bs.bitset_lower
			for arg in e.args {
				if arg.kind == .Implicit_Selector && env.enums != nil {
					elem_id := types.bitset_elem(env.tt, bid)
					if mv, mv_ok := find_enum_member(env.tt, env.enums, elem_id, arg.name); mv_ok {
						bit_mv := i64(mv) - lower_bs
						if bit_mv < 0 || bit_mv >= 128 {
							diag.add(env.diags, arg.pos, "bit_set element is out of range")
							return {}, false
						}
						if bit_mv < 64 { bits |= u64(1) << uint(bit_mv) } else { bits_hi_bs |= u64(1) << uint(bit_mv - 64) }
						continue
					}
					diag.add(env.diags, arg.pos, "enum has no member '%s'", arg.name)
					return {}, false
				}
				av, av_ok := const_eval_expr(env, arg, false)
				if !av_ok {
					return {}, false
				}
				bit_av := i64(av.int_value) - lower_bs
				if bit_av < 0 || bit_av >= 128 {
					diag.add(env.diags, arg.pos, "bit_set element is out of range")
					return {}, false
				}
				if bit_av < 64 { bits |= u64(1) << uint(bit_av) } else { bits_hi_bs |= u64(1) << uint(bit_av - 64) }
			}
			return Const_Value{type = bid, int_value = bits, int_hi = bits_hi_bs}, true
		}
		if bid != types.INVALID && (types.kind_of(env.tt, bid) == .Array || types.kind_of(env.tt, bid) == .Slice || types.kind_of(env.tt, bid) == .Matrix) {
			bid_base := strip_distinct_id(env.tt, bid)
			info_lit := types.info_of(env.tt, bid_base)
			is_mat_lit_ce := types.kind_of(env.tt, bid_base) == .Matrix
			count_lit := info_lit.array_len if types.kind_of(env.tt, bid_base) == .Array || is_mat_lit_ce else len(e.args)
			arr_lit_t := bid if types.kind_of(env.tt, bid_base) == .Array || is_mat_lit_ce else types.add_array(env.tt, info_lit.elem, count_lit)
			buf_lit := make([]u8, types.size_of(env.tt, arr_lit_t))
			defer delete(buf_lit)
			stride_lit := types.size_of(env.tt, info_lit.elem)
			pos_lit := 0
			ok_lit := true
			for arg_lit, i_lit in e.args {
				if arg_lit == nil { pos_lit = i_lit + 1; continue }
				idx_lit := pos_lit
				if i_lit < len(e.key_exprs) && e.key_exprs[i_lit] != nil {
					kv_lit, kv_lit_ok := const_eval_expr(env, e.key_exprs[i_lit], false)
					if !kv_lit_ok { ok_lit = false; break }
					idx_lit = int(i64(kv_lit.int_value))
				}
				if idx_lit < 0 || idx_lit >= count_lit {
					ok_lit = false
					break
				}
				saved_exp_lit := env.expected_type
				env.expected_type = info_lit.elem
				av_lit, av_lit_ok := const_eval_expr(env, arg_lit, false)
				env.expected_type = saved_exp_lit
				slot_lit_ce := idx_lit
				if is_mat_lit_ce && info_lit.mat_cols > 0 {
					slot_lit_ce = idx_lit if info_lit.mat_row_major else (idx_lit % info_lit.mat_cols) * info_lit.mat_rows + idx_lit / info_lit.mat_cols
				}
				if av_lit_ok { av_lit = const_value_coerce_scalar(env.tt, av_lit, info_lit.elem) }
				if !av_lit_ok || !write_const_value_bytes(env.tt, buf_lit, slot_lit_ce * stride_lit, av_lit, stride_lit) {
					ok_lit = false
					break
				}
				pos_lit = idx_lit + 1
			}
			if ok_lit {
				out_lit := make([]u8, len(buf_lit))
				copy(out_lit, buf_lit)
				return Const_Value{type = bid, bytes = out_lit}, true
			}
		}
		if bid != types.INVALID && types.kind_of(env.tt, bid) == .Simd {
			sinfo := types.info_of(env.tt, bid)
			buf_simd := make([]u8, types.size_of(env.tt, bid))
			defer delete(buf_simd)
			stride_simd := types.size_of(env.tt, sinfo.elem)
			ok_simd := true
			for arg_s, i_s in e.args {
				if arg_s == nil { continue }
				saved_exp_s := env.expected_type
				env.expected_type = sinfo.elem
				av_s, av_s_ok := const_eval_expr(env, arg_s, false)
				env.expected_type = saved_exp_s
				if av_s_ok { av_s = const_value_coerce_scalar(env.tt, av_s, sinfo.elem) }
				if !av_s_ok || i_s >= sinfo.array_len || !write_const_value_bytes(env.tt, buf_simd, i_s * stride_simd, av_s, stride_simd) {
					ok_simd = false
					break
				}
			}
			if ok_simd {
				ob := make([]u8, len(buf_simd))
				copy(ob, buf_simd)
				return Const_Value{type = bid, bytes = ob}, true
			}
		}
		if bid != types.INVALID && types.kind_of(env.tt, bid) == .Struct {
			data_ac := types.struct_data(env.tt, bid)
			buf_sc := make([]u8, types.size_of(env.tt, bid))
			defer delete(buf_sc)
			ok_sc := true
			keyed_sc := false
			for kn_sc in e.arg_names {
				if kn_sc != "" { keyed_sc = true; break }
			}
			for arg_sc, i_sc in e.args {
				fi_sc := i_sc
				kn2_sc := e.arg_names[i_sc] if i_sc < len(e.arg_names) else ""
				if kn2_sc == "" && i_sc < len(e.key_exprs) && e.key_exprs[i_sc] != nil && e.key_exprs[i_sc].kind == .Ident {
					kn2_sc = e.key_exprs[i_sc].name
				}
				if kn2_sc != "" {
					fi_sc = -1
					for field_sc, fj_sc in data_ac.fields {
						if field_sc.name == kn2_sc { fi_sc = fj_sc; break }
					}
				}
				if fi_sc < 0 || fi_sc >= len(data_ac.fields) {
					ok_sc = false
					break
				}
				saved_exp_sc := env.expected_type
				env.expected_type = data_ac.fields[fi_sc].type
				av_sc, av_sc_ok := const_eval_expr(env, arg_sc, false)
				env.expected_type = saved_exp_sc
				if !av_sc_ok || !write_const_value_bytes(env.tt, buf_sc, data_ac.fields[fi_sc].offset, av_sc, types.size_of(env.tt, data_ac.fields[fi_sc].type)) {
					ok_sc = false
					break
				}
			}
			if ok_sc {
				out_bytes_sc := make([]u8, len(buf_sc))
				copy(out_bytes_sc, buf_sc)
				return Const_Value{type = bid, bytes = out_bytes_sc}, true
			}
		}
diag.add(env.diags, e.pos, "expression is not a compile-time constant")
		return {}, false

	case .Index:
		if e.left != nil && e.left.kind == .Array_Literal && e.right != nil && (e.left.key_exprs == nil || len(e.left.key_exprs) == 0) {
			idx_v, idx_ok := const_eval_expr(env, e.right, false)
			if idx_ok && types.is_integer(env.tt, idx_v.type) {
				idx_i := int(i64(idx_v.int_value))
				if idx_i >= 0 && idx_i < len(e.left.args) && e.left.args[idx_i] != nil {
					return const_eval_expr(env, e.left.args[idx_i], false)
				}
			}
		}
		if e.left != nil && e.right != nil {
			lv, lv_ok := const_eval_expr(env, e.left, false)
			if lv_ok {
				idx_v, idx_ok := const_eval_expr(env, e.right, false)
				if idx_ok && types.is_integer(env.tt, idx_v.type) {
					idx_i := int(i64(idx_v.int_value))
					if lv.type == types.STRING || lv.type == types.CSTRING {
						if idx_i >= 0 && idx_i < len(lv.string_bytes) {
							return Const_Value{type = types.U8, int_value = u64(lv.string_bytes[idx_i])}, true
						}
					} else {
						base_t := strip_distinct_id(env.tt, lv.type)
						info := types.info_of(env.tt, base_t)
						#partial switch types.kind_of(env.tt, base_t) {
						case .Matrix:
							if lv.bytes != nil && len(e.args) > 0 {
								col_cv, col_ok := const_eval_expr(env, e.args[0], false)
								if col_ok && types.is_integer(env.tt, col_cv.type) {
									col_i := int(i64(col_cv.int_value))
									elem_size_m := types.size_of(env.tt, info.elem)
									sidx_m := idx_i * info.mat_cols + col_i if info.mat_row_major else col_i * info.mat_rows + idx_i
									if idx_i >= 0 && idx_i < info.mat_rows && col_i >= 0 && col_i < info.mat_cols {
										if ev, ev_ok := read_const_value_at(env.tt, info.elem, lv.bytes, sidx_m * elem_size_m); ev_ok {
											return ev, true
										}
									}
								}
							} else if lv.bytes != nil {
								n_vec_m := info.mat_cols if info.mat_row_major else info.mat_rows
								lim_m := info.mat_rows if info.mat_row_major else info.mat_cols
								elem_size_m2 := types.size_of(env.tt, info.elem)
								if idx_i >= 0 && idx_i < lim_m {
									start_m := idx_i * n_vec_m * elem_size_m2
									vec_bytes := make([]u8, n_vec_m * elem_size_m2)
									copy(vec_bytes, lv.bytes[start_m:start_m + n_vec_m * elem_size_m2])
									return Const_Value{type = types.add_array(env.tt, info.elem, n_vec_m), bytes = vec_bytes}, true
								}
							}
						case .Array, .Simd:
							if idx_i >= 0 && idx_i < info.array_len {
								elem_size := types.size_of(env.tt, info.elem)
								if lv.bytes != nil {
									if ev, ev_ok := read_const_value_at(env.tt, info.elem, lv.bytes, idx_i * elem_size); ev_ok {
										return ev, true
									}
								} else {
									// Zero-initialized aggregate constant.
									zero_buf := make([]u8, elem_size)
									defer delete(zero_buf)
									if ev, ev_ok := read_const_value_at(env.tt, info.elem, zero_buf, 0); ev_ok {
										return ev, true
									}
								}
							}
						}
					}
				}
			}
		}
	diag.add(env.diags, e.pos, "expression is not a compile-time constant")
		return {}, false
	case .Address_Of, .Deref:
		// Silent: probing contexts (including the const-proc interpreter)
		// evaluate address-of/deref expressions speculatively; genuine
		// constant contexts diagnose the failure at their own site.
		return {}, false
	}
	return {}, false
}

@(private)
read_le_u64_sized :: proc(bytes: []u8, off, size: int) -> u64 {
	v: u64 = 0
	n := size
	if n > 8 { n = 8 }
	for i in 0 ..< n {
		v |= u64(bytes[off + i]) << (8 * u32(i))
	}
	return v
}

@(private)
read_const_value_at :: proc(tt: ^types.Table, type_id: types.ID, bytes: []u8, off: int) -> (Const_Value, bool) {
	if types.is_distinct(tt, type_id) {
		base_t := strip_distinct_id(tt, type_id)
		v, ok := read_const_value_at(tt, base_t, bytes, off)
		if !ok { return {}, false }
		v.type = type_id
		return v, true
	}
	k := types.kind_of(tt, type_id)
	size := types.size_of(tt, type_id)
	if off < 0 || size < 0 || off + size > len(bytes) {
		return {}, false
	}
	#partial switch k {
	case .Array, .Simd, .Struct, .Union, .Matrix, .Soa:
		b := make([]u8, size)
		copy(b, bytes[off:off + size])
		return Const_Value{type = type_id, bytes = b}, true
	case .Bool:
		if size < 1 { return {}, false }
		return Const_Value{type = type_id, bool_value = bytes[off] != 0}, true
	case .F16:
		if size < 2 { return {}, false }
		bits_raw := read_le_u64_sized(bytes, off, 2)
		if types.info_of(tt, type_id).endian == 2 { bits_raw = rev_sized_u64(bits_raw, 2) }
		bits := u16(bits_raw)
		return Const_Value{type = type_id, float_value = types.f16_bits_to_f64(bits)}, true
	case .F32:
		if size < 4 { return {}, false }
		bits_raw32 := read_le_u64_sized(bytes, off, 4)
		if types.info_of(tt, type_id).endian == 2 { bits_raw32 = rev_sized_u64(bits_raw32, 4) }
		bits := u32(bits_raw32)
		return Const_Value{type = type_id, float_value = f64(transmute(f32)bits)}, true
	case .F64:
		if size < 8 { return {}, false }
		bits := read_le_u64_sized(bytes, off, 8)
		if types.info_of(tt, type_id).endian == 2 { bits = rev_sized_u64(bits, 8) }
		return Const_Value{type = type_id, float_value = transmute(f64)bits}, true
	case .String:
		// String aggregate constants carry only the descriptor (length), not
		// the backing text; element-wise reads are not meaningful here.
		return {}, false
	}
	lo := read_le_u64_sized(bytes, off, size)
	hi: u64 = 0
	if size > 8 {
		hi = read_le_u64_sized(bytes, off + 8, size - 8)
	}
	if types.info_of(tt, type_id).endian == 2 {
		if size > 8 {
			lo, hi = rev_sized_u64(hi, 8), rev_sized_u64(lo, 8)
		} else {
			lo = rev_sized_u64(lo, size)
		}
	}
	return Const_Value{type = type_id, int_value = lo, int_hi = hi}, true
}

@(private)
const_value_coerce_scalar :: proc(tt: ^types.Table, v: Const_Value, target: types.ID) -> Const_Value {
	if target == types.INVALID || v.type == target {
		return v
	}
	out := v
	if types.is_float(tt, target) && types.is_integer(tt, v.type) {
		if types.is_signed_integer(tt, v.type) {
			out.float_value = f64(i64(v.int_value))
		} else {
			out.float_value = f64(v.int_value)
		}
		out.type = target
		return out
	}
	if types.is_integer(tt, target) && types.is_float(tt, v.type) {
		out.int_value = u64(i64(v.float_value))
		out.type = target
		return out
	}
	return v
}

write_const_value_bytes :: proc(tt: ^types.Table, dst: []u8, off: int, v: Const_Value, slot_size: int) -> bool {
	if v.bytes != nil {
		copy_n := len(v.bytes)
		if copy_n > slot_size { copy_n = slot_size }
		if off + copy_n > len(dst) {
			return false
		}
		copy(dst[off:off+copy_n], v.bytes[:copy_n])
		return true
	}
	k := types.kind_of(tt, v.type)
	size := types.size_of(tt, v.type)
	if size > slot_size { size = slot_size }
	if size <= 0 {
		return false
	}
	if off + size > len(dst) {
		return false
	}
	if k == .Bool {
		dst[off] = 1 if v.bool_value else 0
		return true
	}
	{
		v_end := types.info_of(tt, v.type).endian
		if k == .F16 {
			write_int_endian(dst, off, 2, u64(types.f64_to_f16_bits(v.float_value)), v_end)
			return true
		}
		if k == .F32 {
			write_int_endian(dst, off, 4, u64(transmute(u32)f32(v.float_value)), v_end)
			return true
		}
		if k == .F64 {
			if size == 4 {
				write_int_endian(dst, off, 4, u64(transmute(u32)f32(v.float_value)), v_end)
			} else {
				write_int_endian(dst, off, 8, transmute(u64)v.float_value, v_end)
			}
			return true
		}
	}
	if k == .String {
		if size >= 16 {
			write_le_int(dst, off + 8, 8, u64(len(v.string_bytes)))
		}
		return true
	}
	if types.is_integer(tt, v.type) || v.type == types.TYPEID || k == .Pointer || k == .Multi_Pointer || k == .Rawptr || k == .CString || k == .Procedure || k == .Bit_Set {
		v_end2 := types.info_of(tt, v.type).endian
		if size >= 16 && (types.is_integer(tt, v.type) || k == .Bit_Set) {
			if v_end2 == 2 {
				write_int_endian(dst, off, 8, v.int_hi, 2)
				write_int_endian(dst, off + 8, 8, v.int_value, 2)
			} else {
				write_le_int(dst, off, 8, v.int_value)
				write_le_int(dst, off + 8, 8, v.int_hi)
			}
		} else {
			write_int_endian(dst, off, size, v.int_value, v_end2)
		}
		return true
	}
	return false
}

@(private)
try_lower_slice_const :: proc(env: ^Const_Env, entry: ^Const_Entry) -> bool {
	if env == nil || env.program == nil || entry == nil || entry.decl.expr == nil {
		return false
	}
	e := entry.decl.expr
	if e.kind != .Array_Literal && e.kind != .Set_Literal {
		return false
	}
	if e.type_expr == nil {
		return false
	}
	scratch: diag.List
	slice_t, slice_ok := resolve_type_expr(env.tt, e.type_expr, &scratch, "slice constant")
	diag.destroy(&scratch)
	if !slice_ok || types.kind_of(env.tt, slice_t) != .Slice {
		return false
	}
	elem_t := types.elem_of(env.tt, slice_t)
	arr_t := types.add_array(env.tt, elem_t, len(e.args))
	buf := make([]u8, types.size_of(env.tt, arr_t))
	inits := make([dynamic]checked.Global_Init, 0, 4)
	if !const_eval_aggregate_into(env, e, arr_t, buf, 0, &inits) {
		delete(buf)
		delete(inits)
		return false
	}
	gi := len(env.program.globals)
	gname := fmt.aprintf("__const_slice_data_%d", gi)
	append(&env.program.globals, checked.Global{
		name = gname,
		type = arr_t,
		aggregate_bytes = buf,
		inits = inits,
	})
	backing_gi := gi
	slice_inits := make([dynamic]checked.Global_Init, 0, 1)
	append(&slice_inits, checked.Global_Init{
		kind = .Slice,
		offset = 0,
		target = backing_gi,
		target_offset = 0,
		length = len(e.args),
	})
	slice_gi := len(env.program.globals)
	append(&env.program.globals, checked.Global{
		name = fmt.aprintf("__const_slice_%d", slice_gi),
		type = slice_t,
		inits = slice_inits,
	})
	entry.value = Const_Value{type = slice_t, int_value = u64(slice_gi)}
	entry.state = .Resolved
	return true
}

@(private)
decode_const_value_expr :: proc(c: ^Checker, type_id: types.ID, bytes: []u8, off: int) -> ^checked.Expr {
	tt := &c.program.types
	out := new_expr(c)
	out.type = type_id
	if types.is_distinct(tt, type_id) {
		inner := decode_const_value_expr(c, types.elem_of(tt, type_id), bytes, off)
		inner.type = type_id
		return inner
	}
	k := types.kind_of(tt, type_id)
	#partial switch k {
	case .Array, .Simd, .Matrix:
		info := types.info_of(tt, type_id)
		out.kind = .Array_Literal
		out.args = make([]^checked.Expr, info.array_len)
		stride := types.size_of(tt, info.elem)
		for i in 0 ..< info.array_len {
			out.args[i] = decode_const_value_expr(c, info.elem, bytes, off + i*stride)
		}
		return out
	case .Soa:
		{
			soa_info_d := types.info_of(tt, type_id)
			soa_data_d := types.struct_data(tt, type_id)
			out.kind = .Array_Literal
			n_d := soa_info_d.array_len
			out.args = make([]^checked.Expr, n_d)
			elem_base_d := strip_distinct_id(tt, soa_info_d.elem)
			for i_d in 0 ..< n_d {
				elem_out_d := new_expr(c)
				elem_out_d.type = soa_info_d.elem
				if types.kind_of(tt, elem_base_d) == .Struct {
					elem_out_d.kind = .Struct_Literal
					edata_d := types.struct_data(tt, elem_base_d)
					elem_out_d.args = make([]^checked.Expr, len(edata_d.fields))
					for fld_d, fi_d in edata_d.fields {
						col_d := soa_data_d.fields[fi_d]
						elem_out_d.args[fi_d] = decode_const_value_expr(c, fld_d.type, bytes, off + col_d.offset + i_d * types.size_of(tt, fld_d.type))
					}
				} else {
					elem_out_d.kind = .Array_Literal
					einfo_d := types.info_of(tt, elem_base_d)
					elem_out_d.args = make([]^checked.Expr, einfo_d.array_len)
					for lane_d in 0 ..< einfo_d.array_len {
						col_d := soa_data_d.fields[lane_d]
						elem_out_d.args[lane_d] = decode_const_value_expr(c, einfo_d.elem, bytes, off + col_d.offset + i_d * types.size_of(tt, einfo_d.elem))
					}
				}
				out.args[i_d] = elem_out_d
			}
			return out
		}
	case .Struct:
		data := types.struct_data(tt, type_id)
		out.kind = .Struct_Literal
		out.args = make([]^checked.Expr, len(data.fields))
		for field, fi in data.fields {
			out.args[fi] = decode_const_value_expr(c, field.type, bytes, off + field.offset)
		}
		return out
	case .Bool:
		out.kind = .Bool_Literal
		out.bool_value = bytes[off] != 0
		return out
	case .F16:
		if off + 2 <= len(bytes) {
			bits16 := u16(bytes[off]) | (u16(bytes[off+1]) << 8)
			out.float_value = types.f16_bits_to_f64(bits16)
		}
		out.kind = .Float_Literal
		return out
	case .F32:
		bits32: u32 = 0
		for i in 0 ..< 4 {
			bits32 |= u32(bytes[off+i]) << (8*u32(i))
		}
		out.kind = .Float_Literal
		out.float_value = f64(transmute(f32)bits32)
		return out
	case .F64:
		bits64: u64 = 0
		for i in 0 ..< 8 {
			bits64 |= u64(bytes[off+i]) << (8*u32(i))
		}
		out.kind = .Float_Literal
		out.float_value = transmute(f64)bits64
		return out
	case .I128, .U128:
		lo_d: u64 = 0
		hi_d: u64 = 0
		for i in 0 ..< 8 {
			lo_d |= u64(bytes[off+i]) << (8*u32(i))
			hi_d |= u64(bytes[off+8+i]) << (8*u32(i))
		}
		out.kind = .Int_Literal
		out.int_value = lo_d
		out.int_hi = hi_d
		return out
	case .String:
		out.kind = .String_Literal
		len_s: u64 = 0
		for i in 0 ..< 8 {
			len_s |= u64(bytes[off+8+i]) << (8*u32(i))
		}
		out.string_bytes = make([]u8, int(len_s))
		return out
	}
	out.kind = .Int_Literal
	size_d := types.size_of(tt, type_id)
	val_d: u64 = 0
	for i in 0 ..< size_d {
		if off + i < len(bytes) {
			val_d |= u64(bytes[off+i]) << (8*u32(i))
		}
	}
	out.int_value = val_d
	return out
}

resolve_const :: proc(env: ^Const_Env, index: int) -> bool {
	entry := &env.entries[index]
	saved_nd_retry := len(env.diags.items)
	is_retry := false
	switch entry.state {
	case .Resolved:
		return true
	case .Failed:
		if entry.fail_count >= 8 {
			return false
		}
		entry.fail_count += 1
		entry.state = .Unresolved
		is_retry = true
	case .Evaluating:
		diag.add(env.diags, entry.decl.name_pos, "constant '%s' depends on itself", entry.decl.name)
		return false
	case .Unresolved:
	}
	entry.state = .Evaluating
	if entry.decl.expr != nil && entry.decl.expr.kind == .Address_Of && entry.decl.expr.left != nil && entry.decl.expr.left.kind == .Ident && env.program != nil {
		if gi := find_global(env.program, entry.decl.expr.left.name); gi >= 0 {
			entry.value = Const_Value{type = types.add_pointer(env.tt, env.program.globals[gi].type), int_value = u64(gi)}
			entry.state = .Resolved
			return true
		}
	}
	if try_lower_slice_const(env, entry) {
		return true
	}
	declared_tid: types.ID = types.INVALID
	saved_expected := env.expected_type
	if entry.decl.type_expr != nil {
		scratch_et: diag.List
		if tid_exp, tid_exp_ok := resolve_type_expr(env.tt, entry.decl.type_expr, &scratch_et, "type"); tid_exp_ok {
			env.expected_type = tid_exp
			declared_tid = tid_exp
		}
		diag.destroy(&scratch_et)
	}
	val, val_ok := const_eval_expr(env, entry.decl.expr, false)
	env.expected_type = saved_expected
	if !val_ok {
		if is_retry {
			resize(&env.diags.items, saved_nd_retry)
		}
		entry.state = .Failed
		return false
	}
	if declared_tid != types.INVALID && declared_tid != val.type {
		if cv_tc, cv_tc_ok := const_int_to_type(env.tt, val, declared_tid); cv_tc_ok {
			val = cv_tc
		} else if types.kind_of(env.tt, declared_tid) == types.kind_of(env.tt, val.type) {
			val.type = declared_tid
		} else if types.is_float(env.tt, declared_tid) && (types.is_integer(env.tt, val.type) || types.is_float(env.tt, val.type)) {
			val.type = declared_tid
			if types.is_integer(env.tt, declared_tid) == false && val.float_value == 0 && !types.is_float(env.tt, val.type) {
				val.float_value = f64(val.int_value)
			}
		}
	}

	entry.value = val
	entry.state = .Resolved
	if types.is_integer(env.tt, val.type) {
		if env.tt.array_len_consts == nil {
			env.tt.array_len_consts = make(map[string]int)
		}
		env.tt.array_len_consts[entry.decl.name] = int(val.int_value)
	}
	return true
}

@(private)
write_le_int :: proc(dst: []u8, offset, size: int, value: u64) {
	if offset < 0 || size < 0 || offset + size > len(dst) {
		return
	}
	for i in 0 ..< size {
		dst[offset + i] = u8(value >> (8 * u32(i)))
	}
}

@(private)
write_int_endian :: proc(dst: []u8, offset, size: int, value: u64, endian: u8) {
	if offset < 0 || size < 0 || offset + size > len(dst) {
		return
	}
	if endian != 2 {
		write_le_int(dst, offset, size, value)
		return
	}
	for i in 0 ..< size {
		dst[offset + i] = u8(value >> (8 * u32(size - 1 - i)))
	}
}

@(private)
rev_sized_u64 :: proc(v: u64, size: int) -> u64 {
	r: u64 = 0
	for i in 0 ..< size {
		r |= ((v >> (8 * u32(i))) & 0xff) << (8 * u32(size - 1 - i))
	}
	return r
}

// Resolve an AST lvalue rooted at a package-level global to its global index,
// byte offset, and type. Supports constant field and array-index chains.
@(private)
resolve_global_lvalue :: proc(env: ^Const_Env, e: ^ast.Expr) -> (target: int, offset: int, type_id: types.ID, ok: bool) {
	if e == nil || env.program == nil {
		return -1, 0, types.INVALID, false
	}
	#partial switch e.kind {
	case .Ident:
		gi := find_global(env.program, e.name)
		if gi < 0 {
			return -1, 0, types.INVALID, false
		}
		return gi, 0, env.program.globals[gi].type, true

	case .Field:
		base_target, base_offset, base_type, base_ok := resolve_global_lvalue(env, e.left)
		if !base_ok || types.kind_of(env.tt, base_type) != .Struct {
			return -1, 0, types.INVALID, false
		}
		data := types.struct_data(env.tt, base_type)
		for field in data.fields {
			if field.name == e.name {
				return base_target, base_offset + field.offset, field.type, true
			}
		}
		return -1, 0, types.INVALID, false

	case .Index:
		base_target, base_offset, base_type, base_ok := resolve_global_lvalue(env, e.left)
		if !base_ok || types.kind_of(env.tt, base_type) != .Array {
			return -1, 0, types.INVALID, false
		}
		index, index_ok := const_eval_expr(env, e.right, false)
		if !index_ok {
			return -1, 0, types.INVALID, false
		}
		if index.type != types.INT {
			diag.add(env.diags, e.right.pos, "array index must be 'int', got %s", type_name(env.tt, index.type))
			return -1, 0, types.INVALID, false
		}
		info := types.info_of(env.tt, base_type)
		index_value := i64(index.int_value)
		if index_value < 0 || index_value >= i64(info.array_len) {
			diag.add(env.diags, e.pos, "array index is out of bounds in constant expression")
			return -1, 0, types.INVALID, false
		}
		elem_size := types.size_of(env.tt, info.elem)
		return base_target, base_offset + int(index_value) * elem_size, info.elem, true
	}
	return -1, 0, types.INVALID, false
}

@(private)
eval_pointer_address :: proc(env: ^Const_Env, e: ^ast.Expr) -> (target: int, target_offset: int, ptr_type: types.ID, ok: bool) {
	if e != nil && e.kind == .Ident && env.program != nil {
		if gi := find_global(env.program, e.name); gi >= 0 {
			gt := env.program.globals[gi].type
			if types.kind_of(env.tt, gt) == .Pointer || types.kind_of(env.tt, gt) == .Multi_Pointer {
				return gi, 0, gt, true
			}
		}
	}
	if e == nil || e.kind != .Address_Of {
		pos := 0
		if e != nil {
			pos = e.pos
		}
		diag.add(env.diags, pos, "pointer initializer must be the address of a global variable")
		return -1, 0, types.INVALID, false
	}
	target_global, target_off, value_type, value_ok := resolve_global_lvalue(env, e.left)
	if !value_ok || value_type == types.INVALID || value_type == types.VOID {
		diag.add(env.diags, e.pos, "pointer initializer must be the address of a global variable")
		return -1, 0, types.INVALID, false
	}
	return target_global, target_off, types.add_pointer(env.tt, value_type), true
}

@(private)
eval_pointer_literal_address :: proc(env: ^Const_Env, e: ^ast.Expr) -> (target: int, target_offset: int, ptr_type: types.ID, handled: bool, ok: bool) {
	if e == nil || e.kind != .Address_Of || e.left == nil || env.program == nil {
		return -1, 0, types.INVALID, false, false
	}
	lk := e.left.kind
	if lk != .Struct_Literal && lk != .Array_Literal && lk != .Set_Literal {
		return -1, 0, types.INVALID, false, false
	}
	lit_t, lit_ok := infer_global_type(env, e.left)
	if !lit_ok || lit_t == types.INVALID || lit_t == types.VOID {
		return -1, 0, types.INVALID, true, false
	}
	kind_lit := types.kind_of(env.tt, lit_t)
	if kind_lit != .Struct && kind_lit != .Array && kind_lit != .Simd && kind_lit != .Union {
		return -1, 0, types.INVALID, true, false
	}
	buf := make([]u8, types.size_of(env.tt, lit_t))
	lit_inits: [dynamic]checked.Global_Init
	if !const_eval_aggregate_into(env, e.left, lit_t, buf, 0, &lit_inits) {
		delete(buf)
		for &li in lit_inits {
			if li.bytes != nil { delete(li.bytes) }
		}
		delete(lit_inits)
		return -1, 0, types.INVALID, true, false
	}
	gi := len(env.program.globals)
	append(&env.program.globals, checked.Global{
		name = "__ptr_literal",
		type = lit_t,
		aggregate_bytes = buf,
		inits = lit_inits,
		pos = e.left.pos,
	})
	return gi, 0, types.add_pointer(env.tt, lit_t), true, true
}

@(private)
eval_slice_address :: proc(env: ^Const_Env, e: ^ast.Expr) -> (target: int, target_offset: int, length: int, slice_type: types.ID, ok: bool) {
	if e == nil || e.kind != .Slice_Expr {
		pos := 0
		if e != nil {
			pos = e.pos
		}
		diag.add(env.diags, pos, "slice global initializer must be a slice expression over a global array")
		return -1, 0, 0, types.INVALID, false
	}
	base_target, base_offset, base_type, base_ok := resolve_global_lvalue(env, e.left)
	if !base_ok {
		diag.add(env.diags, e.pos, "slice global initializer must be based on a global array")
		return -1, 0, 0, types.INVALID, false
	}
	if types.kind_of(env.tt, base_type) != .Array {
		diag.add(env.diags, e.pos, "slice global initializer requires a global array, got %s", type_name(env.tt, base_type))
		return -1, 0, 0, types.INVALID, false
	}
	info := types.info_of(env.tt, base_type)

	low := i64(0)
	if e.low != nil {
		low_value, low_ok := const_eval_expr(env, e.low, false)
		if !low_ok {
			return -1, 0, 0, types.INVALID, false
		}
		if low_value.type != types.INT {
			diag.add(env.diags, e.low.pos, "slice lower bound must be 'int', got %s", type_name(env.tt, low_value.type))
			return -1, 0, 0, types.INVALID, false
		}
		low = i64(low_value.int_value)
	}

	high := i64(info.array_len)
	if e.high != nil {
		high_value, high_ok := const_eval_expr(env, e.high, false)
		if !high_ok {
			return -1, 0, 0, types.INVALID, false
		}
		if high_value.type != types.INT {
			diag.add(env.diags, e.high.pos, "slice upper bound must be 'int', got %s", type_name(env.tt, high_value.type))
			return -1, 0, 0, types.INVALID, false
		}
		high = i64(high_value.int_value)
	}

	if low < 0 || high < 0 || low > high || high > i64(info.array_len) {
		diag.add(env.diags, e.pos, "slice bounds are out of range for global array")
		return -1, 0, 0, types.INVALID, false
	}

	elem_size := types.size_of(env.tt, info.elem)
	return base_target, base_offset + int(low) * elem_size, int(high - low), types.add_slice(env.tt, info.elem), true
}

@(private)
infer_global_type :: proc(env: ^Const_Env, e: ^ast.Expr) -> (types.ID, bool) {
	#partial switch e.kind {
	case .Struct_Literal:
		if e.type_expr != nil {
			if tid_ig, tid_ok_ig := resolve_type_expr(env.tt, e.type_expr, env.diags, "global type"); tid_ok_ig && tid_ig != types.INVALID {
				return tid_ig, true
			}
			return types.INVALID, false
		}
		sid := types.find_named(env.tt, e.name)
		if sid != types.INVALID {
			return sid, true
		}
		if sid_sub, sub_ok := types.lookup_subst(env.tt, e.name); sub_ok {
			return sid_sub, true
		}
		diag.add(env.diags, e.pos, "unknown struct type '%s'", e.name)
		return types.INVALID, false

	case .Array_Literal:
		aid, aid_ok := resolve_type_expr(env.tt, e.type_expr, env.diags, "array type")
		if !aid_ok {
			return types.INVALID, false
		}
		if types.kind_of(env.tt, aid) == .Slice {
			return aid, true
		}
		if types.kind_of(env.tt, aid) != .Array && types.kind_of(env.tt, aid) != .Soa {
			diag.add(env.diags, e.pos, "array literal requires an array type, got %s", type_name(env.tt, aid))
			return types.INVALID, false
		}
		if e.type_expr != nil && e.type_expr.array_len_name == "?" {
			return types.add_array(env.tt, types.elem_of(env.tt, aid), len(e.args)), true
		}
		return aid, true

	case .Call:
		if e.name == "transmute" && len(e.args) == 2 {
			scratch_d: diag.List
			tid, tid_ok := resolve_type_arg(env.tt, e.args[0], &scratch_d, "transmute")
			diag.destroy(&scratch_d)
			if tid_ok {
				return tid, true
			}
			return types.INVALID, false
		}
		if tid, tid_ok := type_id_from_name(env.tt, e.name); tid_ok {
			return tid, true
		}
		if env.program != nil {
			if pi := find_proc(env.program, e.name); pi >= 0 {
				rets := env.program.procs[pi].returns
				if len(rets) == 1 {
					return rets[0].type, true
				}
			}
		}
		return types.INVALID, false

	case .Address_Of:
		_, _, value_type, value_ok := resolve_global_lvalue(env, e.left)
		if value_ok && value_type != types.INVALID && value_type != types.VOID {
			return types.add_pointer(env.tt, value_type), true
		}
		if e.left != nil && (e.left.kind == .Struct_Literal || e.left.kind == .Array_Literal || e.left.kind == .Set_Literal) {
			scratch_la: diag.List
			la_env := env^
			la_env.diags = &scratch_la
			lit_t, lit_ok := infer_global_type(&la_env, e.left)
			diag.destroy(&scratch_la)
			if lit_ok && lit_t != types.INVALID && lit_t != types.VOID {
				lit_k := types.kind_of(env.tt, lit_t)
				if lit_k == .Struct || lit_k == .Array || lit_k == .Simd || lit_k == .Union {
					return types.add_pointer(env.tt, lit_t), true
				}
			}
		}
		return types.INVALID, false

	case .Slice_Expr:
		_, _, base_type, base_ok := resolve_global_lvalue(env, e.left)
		if base_ok && types.kind_of(env.tt, base_type) == .Array {
			return types.add_slice(env.tt, types.elem_of(env.tt, base_type)), true
		}
		return types.INVALID, false

	case .Nil_Literal:
		return types.INVALID, false

	case .Ident:
		if env.program != nil {
			if pi := find_proc(env.program, e.name); pi >= 0 {
				return proc_type_id_for_checked_proc(env.tt, &env.program.procs[pi]), true
			}
		}
	}

	val, val_ok := const_eval_expr(env, e, false)
	if !val_ok {
		return types.INVALID, false
	}
	return val.type, true
}

// Evaluate a compile-time aggregate initializer into zeroed destination bytes.
@(private)
const_eval_aggregate_into :: proc(env: ^Const_Env, e: ^ast.Expr, expected: types.ID, dst: []u8, base: int, inits: ^[dynamic]checked.Global_Init) -> bool {
	saved_exp_ai := env.expected_type
	env.expected_type = expected
	defer env.expected_type = saved_exp_ai
	kind := types.kind_of(env.tt, expected)
	if e.kind == .Nil_Literal {
		#partial switch kind {
		case .Pointer, .Multi_Pointer, .Slice, .String, .CString, .Procedure, .Rawptr, .Union, .Map:
			// Destination bytes are already zero; no runtime init descriptor is needed.
			return true
		}
	}
	if (kind == .Struct || kind == .Array || kind == .Simd || kind == .Matrix) && e.kind != .Struct_Literal && e.kind != .Array_Literal && e.kind != .Set_Literal {
		if val, val_ok := const_eval_expr(env, e, false); val_ok && val.bytes != nil && val.type == expected {
			n := len(val.bytes)
			if n > len(dst) - base { n = len(dst) - base }
			if n > 0 {
				copy(dst[base:base + n], val.bytes[:n])
			}
			return true
		}
	}
	switch kind {
	case .Soa_Pointer:
		diag.add(env.diags, e.pos, "aggregate global initializer of type %s is not supported yet", type_name(env.tt, expected))
		return false
	case .Soa:
		{
			if e.kind != .Array_Literal && e.kind != .Set_Literal && e.kind != .Struct_Literal {
				diag.add(env.diags, e.pos, "aggregate global initializer must be a %s literal", type_name(env.tt, expected))
				return false
			}
			soa_info_g := types.info_of(env.tt, strip_distinct_id(env.tt, expected))
			soa_data_g := types.struct_data(env.tt, strip_distinct_id(env.tt, expected))
			elem_size_g := types.size_of(env.tt, soa_info_g.elem)
			for arg_g, i_g in e.args {
				if arg_g == nil {
					continue
				}
				tmp_g := make([]u8, elem_size_g)
				defer delete(tmp_g)
				tmp_inits := make([dynamic]checked.Global_Init, 0, 4)
				defer delete(tmp_inits)
				if !const_eval_aggregate_into(env, arg_g, soa_info_g.elem, tmp_g, 0, &tmp_inits) {
					return false
				}
				if types.kind_of(env.tt, strip_distinct_id(env.tt, soa_info_g.elem)) == .Struct {
					elem_data_g := types.struct_data(env.tt, strip_distinct_id(env.tt, soa_info_g.elem))
					for fld_g, fi_g in elem_data_g.fields {
						col_f := soa_data_g.fields[fi_g]
						fsz_g := types.size_of(env.tt, fld_g.type)
						copy(dst[base + col_f.offset + i_g * fsz_g:base + col_f.offset + (i_g + 1) * fsz_g], tmp_g[fld_g.offset:fld_g.offset + fsz_g])
					}
				} else {
					elem_info_g := types.info_of(env.tt, strip_distinct_id(env.tt, soa_info_g.elem))
					for lane_g in 0 ..< elem_info_g.array_len {
						col_f := soa_data_g.fields[lane_g]
						fsz_g := types.size_of(env.tt, elem_info_g.elem)
						copy(dst[base + col_f.offset + i_g * fsz_g:base + col_f.offset + (i_g + 1) * fsz_g], tmp_g[lane_g * fsz_g:(lane_g + 1) * fsz_g])
					}
				}
			}
			return true
		}
	case .Struct:
		if e.kind != .Struct_Literal && e.kind != .Set_Literal {
			diag.add(env.diags, e.pos, "aggregate global initializer must be a %s literal", type_name(env.tt, expected))
			return false
		}
		actual := types.find_named(env.tt, e.name) if e.name != "" else expected
		if actual == types.INVALID {
			diag.add(env.diags, e.pos, "unknown struct type '%s'", e.name)
			return false
		}
		if actual != expected {
			diag.add(env.diags, e.pos, "cannot initialize %s with value of type %s", type_name(env.tt, expected), type_name(env.tt, actual))
			return false
		}
		data := types.struct_data(env.tt, expected)
		keyed := false
		for key in e.arg_names {
			if key != "" {
				keyed = true
				break
			}
		}
		if keyed {
			seen := make([]bool, len(data.fields))
			defer delete(seen)
			for arg, i in e.args {
				key := e.arg_names[i] if i < len(e.arg_names) else ""
				field_index := -1
				for field, fi in data.fields {
					if field.name == key {
						field_index = fi
						break
					}
				}
				if field_index < 0 {
					diag.add(env.diags, e.pos, "struct '%s' has no field '%s'", e.name, key)
					return false
				}
				if seen[field_index] {
					diag.add(env.diags, e.pos, "duplicate field '%s' in struct literal", key)
					return false
				}
				seen[field_index] = true
				field := data.fields[field_index]
				if !const_eval_aggregate_into(env, arg, field.type, dst, base + field.offset, inits) {
					return false
				}
			}
			return true
		}
		if len(e.args) != len(data.fields) && len(e.args) != 0 {
			diag.add(env.diags, e.pos, "struct '%s' expects %d field(s), got %d", e.name, len(data.fields), len(e.args))
			return false
		}
		for arg, i in e.args {
			field := data.fields[i]
			if !const_eval_aggregate_into(env, arg, field.type, dst, base + field.offset, inits) {
				return false
			}
		}
		return true

	case .Array, .Matrix:
		if e.kind != .Array_Literal && e.kind != .Set_Literal && e.kind != .Struct_Literal {
			diag.add(env.diags, e.pos, "aggregate global initializer must be an %s literal", type_name(env.tt, expected))
			return false
		}
		actual: types.ID = types.INVALID
		actual_ok := false
		if e.kind == .Struct_Literal {
			if e.name != "" {
				actual = types.find_named(env.tt, e.name)
				actual_ok = actual != types.INVALID
			} else {
				actual = expected
				actual_ok = true
			}
		} else {
			actual, actual_ok = resolve_type_expr(env.tt, e.type_expr, env.diags, "array type")
		}
		if !actual_ok {
			return false
		}
		if actual != expected && e.type_expr != nil && e.type_expr.array_len_name != "?" {
			allow_slice_lit := types.kind_of(env.tt, actual) == .Slice && types.kind_of(env.tt, expected) == .Array && types.elem_of(env.tt, actual) == types.elem_of(env.tt, expected)
			if !allow_slice_lit {
				diag.add(env.diags, e.pos, "cannot initialize %s with value of type %s", type_name(env.tt, expected), type_name(env.tt, actual))
				return false
			}
		}
		expected_base := strip_distinct_id(env.tt, expected)
		info := types.info_of(env.tt, expected_base)
		has_symbolic := false
		for k in e.key_exprs {
			if k != nil {
				has_symbolic = true
				break
			}
		}
		if len(e.args) > info.array_len && !has_symbolic {
						diag.add(env.diags, e.pos, "array literal for %s expects %d element(s), got %d", info.name, info.array_len, len(e.args))
			return false
		}
		if len(e.args) < info.array_len && e.arg_names == nil && !has_symbolic && len(e.args) > 0 {
			diag.add(env.diags, e.pos, "array literal for %s expects %d element(s), got %d", info.name, info.array_len, len(e.args))
			return false
		}
		elem_size := types.size_of(env.tt, info.elem)
		key_min_off_c: i64 = 0
		if info.key_elem != types.INVALID && types.is_enum(env.tt, info.key_elem) {
			key_min_off_c = types.info_of(env.tt, info.key_elem).enum_min_value
		}
		if has_symbolic {
			sym_pos := 0
			for arg, i in e.args {
				kexpr := e.key_exprs[i] if i < len(e.key_exprs) else nil
				lo := sym_pos
				hi := sym_pos + 1
				if kexpr != nil && kexpr.kind == .Range_Expr {
					lo_cv, lo_ok := const_eval_expr(env, kexpr.left, false)
					hi_cv, hi_ok := const_eval_expr(env, kexpr.right, false)
					if !lo_ok || !hi_ok {
						return false
					}
					lo = int(i64(lo_cv.int_value) - key_min_off_c)
					hi = int(i64(hi_cv.int_value) - key_min_off_c)
					if kexpr.assert_ok {
						hi += 1
					}
				} else if kexpr != nil && kexpr.kind == .Implicit_Selector {
					eid := info.key_elem if info.key_elem != types.INVALID && types.is_enum(env.tt, info.key_elem) else types.INVALID
					if eid == types.INVALID && e.type_expr != nil && e.type_expr.array_len_name != "" {
						eid = types.find_named(env.tt, e.type_expr.array_len_name)
						if eid == types.INVALID {
							suf_buf := make([]u8, 1 + len(e.type_expr.array_len_name))
							suf_buf[0] = '$'
							copy(suf_buf[1:], e.type_expr.array_len_name)
							for ci2 in 0 ..< len(env.tt.infos) {
								cand_name := env.tt.infos[ci2].name
								if len(cand_name) >= len(suf_buf) && cand_name[len(cand_name) - len(suf_buf):] == string(suf_buf) && types.is_enum(env.tt, types.ID(ci2)) {
									eid = types.ID(ci2)
									if _, mv_ok2 := find_enum_member(env.tt, env.enums, eid, kexpr.name); mv_ok2 {
										break
									}
								}
							}
							delete(suf_buf)
						}
					}
					kv_found := false
					kv_val: u64 = 0
					if eid != types.INVALID && env.enums != nil {
						if mv, mv_ok := find_enum_member(env.tt, env.enums, eid, kexpr.name); mv_ok {
							kv_found = true
							kv_val = mv
						}
					}
					if !kv_found {
						if env.enums != nil {
							matches_k := 0
							for &en_k in env.enums^ {
								if mv_k, mv_k_ok := find_enum_member(env.tt, env.enums, en_k.id, kexpr.name); mv_k_ok {
									matches_k += 1
									kv_val = mv_k
								}
							}
							if matches_k == 1 { kv_found = true }
						}
					}
					if !kv_found {
						diag.add(env.diags, kexpr.pos, "cannot resolve implicit selector '.%s'", kexpr.name)
						return false
					}
					lo = int(i64(kv_val) - key_min_off_c)
					hi = lo + 1
				} else if kexpr != nil {
					kv, kv_ok := const_eval_expr(env, kexpr, false)
					if !kv_ok {
						return false
					}
					lo = int(i64(kv.int_value) - key_min_off_c)
					hi = lo + 1
				}
				sym_pos = hi
				if arg == nil {
					continue
				}
				if lo < 0 || hi > info.array_len {
					diag.add(env.diags, e.pos, "array literal index out of bounds")
					return false
				}
				for slot := lo; slot < hi; slot += 1 {
					if !const_eval_aggregate_into(env, arg, info.elem, dst, base + slot * elem_size, inits) {
						return false
					}
				}
			}
			return true
		}
		for arg, i in e.args {
			if arg == nil {
				continue
			}
			slot_g := i
			if kind == .Matrix && info.mat_cols > 0 {
				slot_g = i if info.mat_row_major else (i % info.mat_cols) * info.mat_rows + i / info.mat_cols
			}
			if !const_eval_aggregate_into(env, arg, info.elem, dst, base + slot_g * elem_size, inits) {
				return false
			}
		}
		return true

	case .Int, .U8, .I8, .I16, .I32, .I64, .U16, .U32, .U64, .Bool, .I128, .U128:
		saved_exp_ag := env.expected_type
		env.expected_type = expected
		val, val_ok := const_eval_expr(env, e, false)
		env.expected_type = saved_exp_ag
		if !val_ok {
			return false
		}
		value := val.int_value
		value_hi: u64 = 0
		if types.is_enum(env.tt, expected) {
			if val.type != expected {
				diag.add(env.diags, e.pos, "cannot initialize enum field with value of type %s", type_name(env.tt, val.type))
				return false
			}
		} else if kind == .Bool {
			if val.type != types.BOOL {
				diag.add(env.diags, e.pos, "cannot initialize bool field with value of type %s", type_name(env.tt, val.type))
				return false
			}
			value = 1 if val.bool_value else 0
		} else if types.is_integer(env.tt, expected) {
			if val.type == expected {
				value = val.int_value
				value_hi = val.int_hi
			} else if types.is_integer(env.tt, val.type) {
				coerced, coerced_ok := const_int_to_type(env.tt, val, expected)
				if !coerced_ok {
					diag.add(env.diags, e.pos, "cannot initialize %s field with value of type %s", type_name(env.tt, expected), type_name(env.tt, val.type))
					return false
				}
				value = coerced.int_value
				value_hi = coerced.int_hi
			} else if types.is_distinct(env.tt, expected) && types.is_integer(env.tt, val.type) {
				// Distinct integer underlying values from same-sized constants.
				if types.size_of(env.tt, val.type) != types.size_of(env.tt, expected) {
					diag.add(env.diags, e.pos, "cannot initialize %s field with value of type %s", type_name(env.tt, expected), type_name(env.tt, val.type))
					return false
				}
				value = wrap_int_value(env.tt, expected, val.int_value)
			} else {
				diag.add(env.diags, e.pos, "cannot initialize %s field with value of type %s", type_name(env.tt, expected), type_name(env.tt, val.type))
				return false
			}
		} else {
			diag.add(env.diags, e.pos, "cannot initialize %s field with value of type %s", type_name(env.tt, expected), type_name(env.tt, val.type))
			return false
		}
		expected_size := types.size_of(env.tt, expected)
		if base < 0 || base + expected_size > len(dst) {
			return false
		}
		exp_end := types.info_of(env.tt, expected).endian
		if expected_size >= 16 && (kind == .I128 || kind == .U128) {
			if exp_end == 2 {
				write_int_endian(dst, base, 8, value_hi, 2)
				write_int_endian(dst, base + 8, 8, value, 2)
			} else {
				write_le_int(dst, base, 8, value)
				write_le_int(dst, base + 8, 8, value_hi)
			}
		} else {
			write_int_endian(dst, base, expected_size, value, exp_end)
		}
		return true

	case .F16, .F32, .F64:
		val, val_ok := const_eval_expr(env, e, false)
		if !val_ok {
			return false
		}
		value: f64
		if types.is_float(env.tt, val.type) {
			value = val.float_value
		} else if val.type == types.INT {
			if val.int_wide {
				value = val.float_value if val.float_value != 0 else const_wide_to_f64(val, wide_literal_neg(e))
			} else {
				value = f64(i64(val.int_value))
			}
		} else if types.is_integer(env.tt, val.type) {
			if val.int_hi != 0 || types.integer_size(env.tt, val.type) >= 16 {
				if val.int_hi >> 63 == 1 && !val.int_wide {
					mag_lo := u64(0) - val.int_value
					mag_hi := u64(0) - val.int_hi - (1 if mag_lo == 0 else 0)
					value = -u128_mag_to_f64(mag_lo, mag_hi)
				} else {
					value = const128_mag_to_f64(val.int_value, val.int_hi, false)
				}
			} else {
				value = f64(i64(val.int_value))
			}
		} else {
			diag.add(env.diags, e.pos, "cannot initialize %s field with value of type %s", type_name(env.tt, expected), type_name(env.tt, val.type))
			return false
		}
		if base < 0 || base + types.size_of(env.tt, expected) > len(dst) {
			return false
		}
		exp_end_f := types.info_of(env.tt, expected).endian
		if kind == .F16 {
			bits := types.f64_to_f16_bits(value)
			write_int_endian(dst, base, 2, u64(bits), exp_end_f)
		} else if kind == .F32 {
			bits := transmute(u32)f32(value)
			write_int_endian(dst, base, 4, u64(bits), exp_end_f)
		} else {
			bits := transmute(u64)value
			write_int_endian(dst, base, 8, bits, exp_end_f)
		}
		return true

	case .String, .CString:
		val, val_ok := const_eval_expr(env, e, false)
		if !val_ok {
			return false
		}
		if kind == .String {
			if val.type != types.STRING {
				diag.add(env.diags, e.pos, "cannot initialize string field with value of type %s", type_name(env.tt, val.type))
				return false
			}
		} else if val.type != types.STRING && val.type != types.CSTRING {
			diag.add(env.diags, e.pos, "cannot initialize cstring field with value of type %s", type_name(env.tt, val.type))
			return false
		}
		bytes := make([]u8, len(val.string_bytes))
		copy(bytes, val.string_bytes)
		str_len_ai := len(bytes)
		if types.info_of(env.tt, expected).string_encoding == 1 && types.info_of(env.tt, val.type).string_encoding == 0 {
			bytes = utf8_bytes_to_utf16le_bytes(bytes)
			str_len_ai = len(bytes) / 2
		}
		append(inits, checked.Global_Init{
			kind = .String if kind == .String else .CString,
			offset = base,
			bytes = bytes,
			length = str_len_ai,
		})
		return true

	case .Pointer, .Multi_Pointer:
		target, target_offset, ptr_type, ptr_ok := eval_pointer_address(env, e)
		if !ptr_ok {
			return false
		}
		if ptr_type != expected {
			diag.add(env.diags, e.pos, "cannot initialize pointer field of type %s with value of type %s", type_name(env.tt, expected), type_name(env.tt, ptr_type))
			return false
		}
		append(inits, checked.Global_Init{
			kind = .Pointer,
			offset = base,
			target = target,
			target_offset = target_offset,
		})
		return true

	case .Slice:
		expected_base_sl := strip_distinct_id(env.tt, expected)
		sl_info := types.info_of(env.tt, expected_base_sl)
		if e.kind == .Load {
			load_val, load_ok := const_eval_expr(env, e, false)
			if !load_ok || load_val.bytes == nil {
				return false
			}
			if env.program != nil {
				arr_t_ld := types.add_array(env.tt, sl_info.elem, len(load_val.bytes))
				backing_gi_ld := len(env.program.globals)
				append(&env.program.globals, checked.Global{
					name = fmt.aprintf("__slice_data_%d", backing_gi_ld),
					type = arr_t_ld,
					aggregate_bytes = load_val.bytes,
				})
				append(inits, checked.Global_Init{
					kind = .Slice,
					offset = base,
					target = backing_gi_ld,
					target_offset = 0,
					length = len(load_val.bytes),
				})
				return true
			}
			bytes_out_ld := make([]u8, len(load_val.bytes))
			copy(bytes_out_ld, load_val.bytes)
			append(inits, checked.Global_Init{
				kind = .Slice_Literal,
				offset = base,
				bytes = bytes_out_ld,
				length = len(load_val.bytes),
			})
			return true
		}
		if e.kind == .Array_Literal || e.kind == .Set_Literal {
			count := len(e.args)
			arr_t := types.add_array(env.tt, sl_info.elem, count)
			arr_buf := make([]u8, types.size_of(env.tt, arr_t))
			nested_inits: [dynamic]checked.Global_Init
			ok_sl := const_eval_aggregate_into(env, e, arr_t, arr_buf, 0, &nested_inits)
			if !ok_sl {
				for &ni in nested_inits {
					if ni.bytes != nil { delete(ni.bytes) }
				}
				delete(nested_inits)
				delete(arr_buf)
				return false
			}
			if env.program != nil {
				backing_gi := len(env.program.globals)
				append(&env.program.globals, checked.Global{
					name = fmt.aprintf("__slice_data_%d", backing_gi),
					type = arr_t,
					aggregate_bytes = arr_buf,
					inits = nested_inits,
				})
				append(inits, checked.Global_Init{
					kind = .Slice,
					offset = base,
					target = backing_gi,
					target_offset = 0,
					length = count,
				})
				return true
			}
			if len(nested_inits) > 0 {
				for &ni in nested_inits {
					if ni.bytes != nil { delete(ni.bytes) }
				}
				delete(nested_inits)
				delete(arr_buf)
				diag.add(env.diags, e.pos, "slice literal with runtime-relocated elements is not supported in aggregate globals")
				return false
			}
			delete(nested_inits)
			bytes_out := make([]u8, len(arr_buf))
			copy(bytes_out, arr_buf)
			delete(arr_buf)
			append(inits, checked.Global_Init{
				kind = .Slice_Literal,
				offset = base,
				bytes = bytes_out,
				length = count,
			})
			return true
		}
		target, target_offset, length, slice_type, slice_ok := eval_slice_address(env, e)
		if !slice_ok {
			return false
		}
		if slice_type != expected {
			diag.add(env.diags, e.pos, "cannot initialize slice field of type %s with value of type %s", type_name(env.tt, expected), type_name(env.tt, slice_type))
			return false
		}
		append(inits, checked.Global_Init{
			kind = .Slice,
			offset = base,
			target = target,
			target_offset = target_offset,
			length = length,
		})
		return true

	case .Procedure:
		if e.kind != .Ident || env.program == nil {
			diag.add(env.diags, e.pos, "procedure global initializer must be a procedure name")
			return false
		}
		pi := find_proc(env.program, e.name)
		if pi < 0 {
			diag.add(env.diags, e.pos, "undeclared procedure '%s'", e.name)
			return false
		}
		pt := proc_type_id_for_checked_proc(env.tt, &env.program.procs[pi])
		if !same_proc_signature(env.tt, pt, expected) {
			diag.add(env.diags, e.pos, "cannot initialize procedure field of type %s with value of type %s", type_name(env.tt, expected), type_name(env.tt, pt))
			return false
		}
		append(inits, checked.Global_Init{
			kind = .Proc_Value,
			offset = base,
			target = pi,
		})
		return true

	case .Union:
		{
			udata := types.union_data(env.tt, expected)
			if e.kind == .Nil_Literal {
				if udata.no_nil {
					diag.add(env.diags, e.pos, "cannot initialize union '%s' with nil", type_name(env.tt, expected))
					return false
				}
				return true
			}
			if (e.kind == .Set_Literal || e.kind == .Struct_Literal || e.kind == .Array_Literal) && len(e.args) == 0 {
				// Empty {} zero-initializes the union (tag 0).
				return true
			}
			variant := types.INVALID
			if e.kind == .Address_Of {
				_, _, pt, pt_ok := eval_pointer_address(env, e)
				if pt_ok {
					for v in udata.variants {
						if v == pt { variant = v; break }
					}
				}
			} else if e.kind == .Slice_Expr {
				_, _, _, st, st_ok := eval_slice_address(env, e)
				if st_ok {
					for v in udata.variants {
						if v == st { variant = v; break }
					}
				}
			} else if e.kind == .Array_Literal || e.kind == .Set_Literal || e.kind == .Struct_Literal {
				tu_tid: types.ID = types.INVALID
				if e.type_expr != nil {
					scratch_tu: diag.List
					tu_res, tu_ok := resolve_type_expr(env.tt, e.type_expr, &scratch_tu, "union initializer")
					diag.destroy(&scratch_tu)
					if tu_ok { tu_tid = tu_res }
				} else if e.kind == .Struct_Literal && e.name != "" {
					tu_tid = types.find_named(env.tt, e.name)
				}
				if tu_tid != types.INVALID {
					for v in udata.variants {
						if v == tu_tid { variant = v; break }
					}
				}
				if variant == types.INVALID {
					val, val_ok := const_eval_expr(env, e, false)
					if !val_ok { return false }
					for v in udata.variants {
						if v == val.type { variant = v; break }
					}
				}
			} else {
				val, val_ok := const_eval_expr(env, e, false)
				if !val_ok {
					return false
				}
				for v in udata.variants {
					if v == val.type {
						variant = v
						break
					}
				}
				if variant == types.INVALID {
					if val.type == types.INT {
						for v in udata.variants {
							if types.is_integer(env.tt, v) {
								if _, cok := const_int_to_type(env.tt, val, v); cok {
									variant = v
									break
								}
							} else if types.is_float(env.tt, v) {
								variant = v
								break
							}
						}
					} else if val.type == types.F64 {
						for v in udata.variants {
							if types.is_float(env.tt, v) {
								variant = v
								break
							}
						}
					} else if val.type == types.STRING {
						for v in udata.variants {
							if v == types.STRING || v == types.CSTRING {
								variant = v
								break
							}
						}
					}
				}
			}
			if variant == types.INVALID {
				diag.add(env.diags, e.pos, "cannot initialize union '%s' with this value", type_name(env.tt, expected))
				return false
			}
			if !const_eval_aggregate_into(env, e, variant, dst, base, inits) {
				return false
			}
			if tag_v, tag_ok := types.union_tag_for_variant(env.tt, expected, variant); tag_ok {
				write_le_int(dst, base + udata.tag_offset, udata.tag_size, tag_v)
			}
			return true
		}

	case .Simd:
		{
			if e.kind == .Call && len(e.args) == 1 {
				cv, cv_ok := const_eval_expr(env, e.args[0], false)
				if cv_ok {
					info := types.info_of(env.tt, expected)
					elem_size := types.size_of(env.tt, info.elem)
					for i in 0 ..< info.array_len {
						write_le_int(dst, base + i * elem_size, elem_size, cv.int_value)
					}
					return true
				}
				diag.add(env.diags, e.pos, "aggregate global initializer must be a #simd literal")
				return false
			}
			if e.kind != .Array_Literal && e.kind != .Struct_Literal && e.kind != .Set_Literal {
				diag.add(env.diags, e.pos, "aggregate global initializer must be a #simd literal")
				return false
			}
			info := types.info_of(env.tt, expected)
			if len(e.args) != info.array_len {
				diag.add(env.diags, e.pos, "#simd literal expects %d element(s), got %d", info.array_len, len(e.args))
				return false
			}
			elem_size := types.size_of(env.tt, info.elem)
			for arg, i in e.args {
				if !const_eval_aggregate_into(env, arg, info.elem, dst, base + i * elem_size, inits) {
					return false
				}
			}
			return true
		}

	case .Bit_Set:
		{
			if e.kind == .Set_Literal {
				elem_id := types.bitset_elem(env.tt, expected)
				bits: u64 = 0
				bits_hi_agg: u64 = 0
				lower_agg := types.info_of(env.tt, expected).bitset_lower
				for arg in e.args {
					bit_idx: u64
					if arg.kind == .Implicit_Selector && env.enums != nil {
						mv, mv_ok := find_enum_member(env.tt, env.enums, elem_id, arg.name)
						if !mv_ok {
							diag.add(env.diags, arg.pos, "enum has no member '%s'", arg.name)
							return false
						}
						bit_idx = mv
					} else {
						av, av_ok := const_eval_expr(env, arg, false)
						if !av_ok {
							return false
						}
						bit_idx = av.int_value
					}
					bit_adj := i64(bit_idx) - lower_agg
					if bit_adj < 0 || bit_adj >= 128 {
						continue
					}
					if bit_adj < 64 {
						bits |= u64(1) << uint(bit_adj)
					} else {
						bits_hi_agg |= u64(1) << uint(bit_adj - 64)
					}
				}
				bsz_agg := types.size_of(env.tt, expected)
				write_le_int(dst, base, 8 if bsz_agg > 8 else bsz_agg, bits)
				if bsz_agg > 8 {
					write_le_int(dst, base + 8, bsz_agg - 8, bits_hi_agg)
				}
				return true
			}
			val, val_ok := const_eval_expr(env, e, false)
			if !val_ok {
				return false
			}
			if types.kind_of(env.tt, val.type) == .Bit_Set {
				if types.elem_of(env.tt, val.type) != types.elem_of(env.tt, expected) {
					diag.add(env.diags, e.pos, "cannot initialize bit_set field with value of type %s", type_name(env.tt, val.type))
					return false
				}
				bsz_val := types.size_of(env.tt, expected)
				write_le_int(dst, base, 8 if bsz_val > 8 else bsz_val, val.int_value)
				if bsz_val > 8 {
					write_le_int(dst, base + 8, bsz_val - 8, val.int_hi)
				}
				return true
			}
			if types.is_integer(env.tt, val.type) {
				write_le_int(dst, base, types.size_of(env.tt, expected), val.int_value)
				return true
			}
			diag.add(env.diags, e.pos, "cannot initialize bit_set field with value of type %s", type_name(env.tt, val.type))
			return false
		}

	case .Complex64, .Complex128:
		{
			val, val_ok := const_eval_expr(env, e, false)
			if !val_ok {
				return false
			}
			real_v: f64
			imag_v: f64
			if types.is_complex(env.tt, val.type) {
				if val.type != expected {
					diag.add(env.diags, e.pos, "cannot initialize complex field with value of type %s", type_name(env.tt, val.type))
					return false
				}
				real_v = val.float_value
				imag_v = val.imag_value
			} else if types.is_float(env.tt, val.type) {
				real_v = val.float_value
			} else if val.type == types.INT {
				real_v = f64(i64(val.int_value))
			} else {
				diag.add(env.diags, e.pos, "cannot initialize complex field with value of type %s", type_name(env.tt, val.type))
				return false
			}
			comp_size := types.size_of(env.tt, types.elem_of(env.tt, expected))
			if comp_size == 4 {
				write_le_int(dst, base, 4, u64(transmute(u32)f32(real_v)))
				write_le_int(dst, base + 4, 4, u64(transmute(u32)f32(imag_v)))
			} else {
				write_le_int(dst, base, 8, transmute(u64)real_v)
				write_le_int(dst, base + 8, 8, transmute(u64)imag_v)
			}
			return true
		}

	case .Quaternion64, .Quaternion128, .Quaternion256:
		{
			val, val_ok := const_eval_expr(env, e, false)
			if !val_ok {
				return false
			}
			comps_q: [4]f64
			if types.is_quaternion(env.tt, val.type) {
				comps_q = {val.float_value, val.imag_value, val.j_value, val.k_value}
			} else if types.is_complex(env.tt, val.type) {
				comps_q = {val.float_value, val.imag_value, 0, 0}
			} else if types.is_float(env.tt, val.type) {
				comps_q = {val.float_value, 0, 0, 0}
			} else if val.type == types.INT {
				comps_q = {f64(i64(val.int_value)), 0, 0, 0}
			} else {
				diag.add(env.diags, e.pos, "cannot initialize quaternion field with value of type %s", type_name(env.tt, val.type))
				return false
			}
			comp_size_q := types.size_of(env.tt, types.elem_of(env.tt, expected))
			storage_q := [4]int{1, 2, 3, 0}
			for si_q in 0 ..< 4 {
				cv_q := comps_q[storage_q[si_q]]
				if comp_size_q == 2 {
					write_le_int(dst, base + si_q * 2, 2, u64(types.f64_to_f16_bits(cv_q)))
				} else if comp_size_q == 4 {
					write_le_int(dst, base + si_q * 4, 4, u64(transmute(u32)f32(cv_q)))
				} else {
					write_le_int(dst, base + si_q * 8, 8, transmute(u64)cv_q)
				}
			}
			return true
		}

	case .Typeid:
		if e.kind == .Nil_Literal {
			return true
		}
		val, val_ok := const_eval_expr(env, e, false)
		if !val_ok {
			return false
		}
		if val.type != types.TYPEID {
			diag.add(env.diags, e.pos, "cannot initialize typeid with value of type %s", type_name(env.tt, val.type))
			return false
		}
		write_le_int(dst, base, types.size_of(env.tt, expected), val.int_value)
		return true

	case .Void, .Invalid, .Rawptr, .Any, .Dynamic, .Context, .Map:
		diag.add(env.diags, e.pos, "aggregate global initializers of type %s are not supported yet", type_name(env.tt, expected))
		return false
	}
	return false
}

@(private)
Generic_Template :: struct {
	decl: ^ast.Proc,
	poly_names: [dynamic]string,
}

Template_Alias :: struct {
	tidx: int,
	bounds: []types.ID,
	int_bounds: []Int_Bound,
}

Int_Bound :: struct {
	name: string,
	value: int,
}

String_Bound :: struct {
	name: string,
	value: string,
}

Instantiation :: struct {
	template: int,
	bounds: []types.ID,
	int_bounds: []Int_Bound,
	string_bounds: []String_Bound,
	proc_index: int,
}

Proc_Group_Info :: struct {
	name: string,
	members: [dynamic]int,
	is_builtin_wrapper: bool,
}

Reach_State :: struct {
	needed: []bool,
	queue: [dynamic]int,
	ast_of_proc: []int,
	prog: ^checked.Program,
}

@(private)
reach_mark_proc :: proc(st: ^Reach_State, checked_idx: int) {
	if st == nil || checked_idx < 0 || checked_idx >= len(st.ast_of_proc) {
		return
	}
	ai := st.ast_of_proc[checked_idx]
	if ai >= 0 && ai < len(st.needed) && !st.needed[ai] {
		st.needed[ai] = true
		append(&st.queue, ai)
	}
	if st.prog != nil && checked_idx < len(st.prog.procs) {
		cp_dp := &st.prog.procs[checked_idx]
		if cp_dp.deferred_kind != .None && cp_dp.deferred_proc > 0 && cp_dp.deferred_proc != checked_idx && cp_dp.deferred_proc < len(st.ast_of_proc) {
			reach_mark_proc(st, cp_dp.deferred_proc)
		}
	}
}

@(private)
reach_collect_expr :: proc(e: ^checked.Expr, st: ^Reach_State) {
	if e == nil {
		return
	}
	if e.kind == .Call || e.kind == .Proc_Value {
		reach_mark_proc(st, e.callee)
	}
	reach_collect_expr(e.left, st)
	reach_collect_expr(e.right, st)
	reach_collect_expr(e.low, st)
	reach_collect_expr(e.high, st)
	for a in e.args {
		reach_collect_expr(a, st)
	}
}

@(private)
reach_collect_stmt :: proc(s: ^checked.Stmt, st: ^Reach_State) {
	if s == nil {
		return
	}
	reach_collect_expr(s.lhs, st)
	for le in s.lhs_list {
		reach_collect_expr(le, st)
	}
	reach_collect_expr(s.expr, st)
	for ee in s.exprs {
		reach_collect_expr(ee, st)
	}
	reach_collect_expr(s.cond, st)
	reach_collect_expr(s.switch_base, st)
	reach_collect_stmt(s.init, st)
	reach_collect_stmt(s.post, st)
	for child in s.body {
		reach_collect_stmt(child, st)
	}
	for child in s.else_body {
		reach_collect_stmt(child, st)
	}
	for &c in s.cases {
		for v in c.values {
			reach_collect_expr(v, st)
		}
		for child in c.body {
			reach_collect_stmt(child, st)
		}
	}
}

@(private)
reach_collect_stmts :: proc(stmts: []^checked.Stmt, st: ^Reach_State) {
	for s in stmts {
		reach_collect_stmt(s, st)
	}
}

Checker :: struct {
	reach: ^Reach_State,
	template_index: map[string]int,
	template_index_count: int,
	template_by_base: map[string]int,
	group_by_name: map[string]int,
	group_by_base: map[string]int,
	program: ^checked.Program,
	procedure: ^checked.Procedure,
	procedure_index: int,
	iter_counter: int,
	templates: ^[dynamic]Generic_Template,
	proc_groups: ^[dynamic]Proc_Group_Info,
	instantiations: ^[dynamic]Instantiation,
	const_env: ^Const_Env,
	file_globals: []ast.Global_Decl,
	ast_file: ^ast.File,
	enums: ^[dynamic]Enum_Info,
	diags: ^diag.List,
	scopes: Scopes,
	loop_depth: int,
	loop_labels: [dynamic]string,
	ctx_saves: [dynamic]int,
	// Owning procedure of each ctx_saves entry (parallel to ctx_saves).
	// Body checks nest lazily inside other procs' block checks, so entries
	// pushed by an outer proc must not produce restores in the inner proc.
	ctx_save_owners: [dynamic]^checked.Procedure,
	expected_type: types.ID,
	expected_type_no_literal_coerce: bool,
	break_labels: [dynamic]string,
	break_depth: int,
	no_bounds_depth: int,
	ok: bool,
	alias_templates: map[int]Template_Alias,
	proc_aliases: map[int]int,
	parent_statics_unused: map[string]map[string]int,
	alias_records: [dynamic]Template_Alias,
	pending_alias_tidx: int,
	pending_alias_bounds: []types.ID,
	pending_alias_ints: []Int_Bound,
	runtime_prefix: string,
	runtime_prefix_done: bool,
	// Precomputed indexes for the per-instantiation nested-const pass.
	nested_plain_entries: []int,
	when_group_index: map[string]int,
}

@(private)
is_intrinsic_base_name :: proc(name: string) -> bool {
	switch name {
	case "abs", "sqrt", "min", "max", "clamp", "len", "cap", "append", "pop", "clear", "make", "new", "delete", "free", "copy", "mem_copy", "mem_zero", "mem_move", "mem_compare", "count_leading_zeros", "count_trailing_zeros", "count_ones", "count_zeros":
		return true
	}
	return false
}

same_base_name :: proc(a, b: string) -> bool #no_bounds_check {
	ia := 0
	for i := len(a) - 1; i >= 0; i -= 1 {
		if a[i] == '$' {
			ia = i + 1
			break
		}
	}
	ib := 0
	for i := len(b) - 1; i >= 0; i -= 1 {
		if b[i] == '$' {
			ib = i + 1
			break
		}
	}
	la := len(a) - ia
	if la != len(b) - ib {
		return false
	}
	for k in 0 ..< la {
		if a[ia + k] != b[ib + k] {
			return false
		}
	}
	return true
}

@(private)
same_pkg_base_name :: proc(a, b: string) -> bool #no_bounds_check {
	if a == b {
		return true
	}
	if call_base_name(a) != call_base_name(b) {
		return false
	}
	ia := -1
	for i in 0 ..< len(a) {
		if a[i] == '$' { ia = i; break }
	}
	ib := -1
	for i in 0 ..< len(b) {
		if b[i] == '$' { ib = i; break }
	}
	if ia < 0 || ib < 0 || ia != ib {
		return false
	}
	for i in 0 ..< ia {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private)
named_param_matches :: proc(local_name, aname: string) -> bool {
	if local_name == aname {
		return true
	}
	for i := len(local_name) - 1; i >= 0; i -= 1 {
		if local_name[i] == '$' {
			return local_name[i + 1:] == aname
		}
	}
	return false
}

call_base_name :: proc(name: string) -> string #no_bounds_check {
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '$' {
			return name[i + 1:]
		}
	}
	return name
}

register_proc_index :: proc(program: ^checked.Program, name: string, idx: int) {
	if program.proc_first_by_name == nil {
		program.proc_first_by_name = make(map[string]int)
		program.proc_count_by_name = make(map[string]int)
	}
	if _, exists := program.proc_first_by_name[name]; !exists {
		program.proc_first_by_name[name] = idx
	}
	if c, exists := program.proc_count_by_name[name]; exists {
		program.proc_count_by_name[name] = c + 1
	} else {
		program.proc_count_by_name[name] = 1
	}
	if program.proc_base_index == nil {
		program.proc_base_index = make(map[string]int)
	}
	base := call_base_name(name)
	if _, exists := program.proc_base_index[base]; exists {
		program.proc_base_index[base] = -1
	} else {
		program.proc_base_index[base] = idx
	}
}

find_proc :: proc(program: ^checked.Program, name: string) -> int {
	if program.proc_first_by_name != nil {
		if idx, ok := program.proc_first_by_name[name]; ok {
			return idx
		}
		return -1
	}
	for i in 0 ..< len(program.procs) {
		if program.procs[i].name == name {
			return i
		}
	}
	return -1
}

@(private)
count_procs_named :: proc(program: ^checked.Program, name: string) -> int {
	if program.proc_count_by_name != nil {
		if c, ok := program.proc_count_by_name[name]; ok {
			return c
		}
		return 0
	}
	n := 0
	for &pd in program.procs {
		if pd.name == name {
			n += 1
		}
	}
	return n
}

@(private)
arg_compat_score :: proc(c: ^Checker, arg: ^checked.Expr, want: types.ID) -> int {
	if arg.kind == .Local && arg.local >= 0 && c.procedure != nil && arg.local < len(c.procedure.locals) && c.procedure.locals[arg.local].is_ref && types.kind_of(&c.program.types, arg.type) == .Pointer {
		saved_ty_ac := arg.type
		arg.type = types.elem_of(&c.program.types, arg.type)
		sc_ac := arg_compat_score(c, arg, want)
		arg.type = saved_ty_ac
		return sc_ac
	}

	if arg.type == want {
		return 0
	}
	{
		// Pointer to a union variant converts to pointer to the union.
		wb_ac := strip_distinct_id(&c.program.types, want)
		ab_ac := strip_distinct_id(&c.program.types, arg.type)
		if types.kind_of(&c.program.types, wb_ac) == .Pointer && types.kind_of(&c.program.types, ab_ac) == .Pointer {
			we_ac := strip_distinct_id(&c.program.types, types.elem_of(&c.program.types, wb_ac))
			ae_ac := strip_distinct_id(&c.program.types, types.elem_of(&c.program.types, ab_ac))
			if types.kind_of(&c.program.types, we_ac) == .Union {
				if _, tv_ok := types.union_tag_for_variant(&c.program.types, we_ac, ae_ac); tv_ok {
					return 1
				}
				if _, tv_ok2 := types.union_tag_for_variant(&c.program.types, we_ac, types.add_pointer(&c.program.types, ae_ac)); tv_ok2 {
					return 1
				}
			}
			if types.kind_of(&c.program.types, we_ac) == .Struct && using_chain_to_struct(&c.program.types, ae_ac, we_ac) {
				return 1
			}
		}
	}
	if arg.kind == .Nil_Literal {
		wk := types.kind_of(&c.program.types, want)
		if wk == .String || wk == .CString {
			// nil prefers pointer-family parameters over string ones
			// (e.g. save(nil, img) picks the buffer overload).
			return 2
		}
		if wk == .Pointer || wk == .Multi_Pointer || wk == .Slice || wk == .Procedure || wk == .Rawptr || wk == .Any {
			return 1
		}
		if wk == .Union {
			if types.union_data(&c.program.types, want).no_nil { return -1 }
			return 1
		}
		return -1
	}
	if arg.kind == .Set_Literal && len(arg.args) == 0 {
		wk := types.kind_of(&c.program.types, want)
		if wk == .Slice || wk == .String || wk == .Array || wk == .Simd || wk == .Bit_Set || wk == .Struct || wk == .Map || wk == .Dynamic || wk == .Union {
			return 1
		}
	}
	if types.kind_of(&c.program.types, want) == .Union {
		if arg.type == types.INVALID {
			return 1
		}
		for var_ac in types.union_data(&c.program.types, want).variants {
			if arg.type == var_ac { return 1 }
			if arg.type == types.CONTEXT && var_ac == types.find_runtime_context(&c.program.types) { return 1 }
			if arg.kind == .Int_Literal && arg.type == types.INT && types.is_integer(&c.program.types, var_ac) && int_literal_fits_type(&c.program.types, arg.int_value, var_ac) { return 1 }
			if arg.kind == .String_Literal && (var_ac == types.STRING || var_ac == types.CSTRING) { return 1 }
			if arg.kind == .Float_Literal && types.is_float(&c.program.types, var_ac) { return 1 }
		}
		return -1
	}
	if types.kind_of(&c.program.types, want) == .Any {
		return 2
	}
	if arg.kind == .Int_Literal && arg.type == types.INT {
		if types.is_integer(&c.program.types, want) && int_literal_fits_type128(&c.program.types, arg.int_value, arg.int_hi, want) {
			return 1
		}
		if types.is_float(&c.program.types, want) {
			return 1
		}
		if types.is_enum(&c.program.types, want) {
			return 1
		}
		return -1
	}
	if magnitude, mag_hi, is_neg := negative_int_literal_magnitude(arg); is_neg {
		if types.is_integer(&c.program.types, want) && negative_literal_fits_type128(&c.program.types, magnitude, mag_hi, want) {
			return 1
		}
		if types.is_float(&c.program.types, want) {
			return 1
		}
		return -1
	}
	if arg.kind == .Float_Literal && types.is_float(&c.program.types, want) {
		return 1
	}
	if arg.kind == .String_Literal && (want == types.STRING || want == types.CSTRING) {
		return 1
	}
	if types.kind_of(&c.program.types, arg.type) == .Struct {
		for fld_uc in types.struct_data(&c.program.types, arg.type).fields {
			if fld_uc.is_using && fld_uc.type == want {
				return 1
			}
		}
	}
	if types.kind_of(&c.program.types, want) == .Procedure && types.kind_of(&c.program.types, arg.type) == .Procedure && same_proc_signature(&c.program.types, arg.type, want) {
		return 1
	}
	if types.kind_of(&c.program.types, want) == .Multi_Pointer && arg.kind == .Address_Of && types.kind_of(&c.program.types, arg.type) == .Pointer && types.elem_of(&c.program.types, want) == types.elem_of(&c.program.types, arg.type) {
		return 1
	}
	if (want == types.RAWPTR && (types.kind_of(&c.program.types, arg.type) == .Pointer || types.kind_of(&c.program.types, arg.type) == .Multi_Pointer || types.kind_of(&c.program.types, arg.type) == .CString)) || (arg.type != types.RAWPTR && arg.type == types.RAWPTR) {
		return 1
	}
	if types.kind_of(&c.program.types, arg.type) == .Pointer && types.kind_of(&c.program.types, want) == .Pointer && types.elem_of(&c.program.types, arg.type) == types.elem_of(&c.program.types, want) {
		return 1
	}
	{
		wb_bc := strip_distinct_id(&c.program.types, want)
		wk_bc := types.kind_of(&c.program.types, wb_bc)
		if wk_bc == .Array || wk_bc == .Simd {
			eb_bc := types.elem_of(&c.program.types, wb_bc)
			if arg.type == eb_bc { return 1 }
			if arg.kind == .Int_Literal && types.is_integer(&c.program.types, eb_bc) { return 1 }
			if arg.kind == .Float_Literal && types.is_float(&c.program.types, eb_bc) { return 1 }
		}
	}
	if types.is_enum(&c.program.types, want) && arg.type != want && (types.is_integer(&c.program.types, arg.type) || types.is_float(&c.program.types, arg.type)) {
		// Plain numeric variables do not implicitly convert to enum types
		// (untyped literals are handled above).
		return -1
	}
	if types.is_integer(&c.program.types, arg.type) && types.is_integer(&c.program.types, want) {
		return 2
	}
	if types.is_float(&c.program.types, arg.type) && types.is_float(&c.program.types, want) {
		return 2
	}
	if types.is_integer(&c.program.types, arg.type) && types.is_float(&c.program.types, want) {
		return 3
	}
	if types.is_float(&c.program.types, arg.type) && types.is_integer(&c.program.types, want) {
		return 3
	}
	{
		src_sc := arg.type
		for types.is_distinct(&c.program.types, src_sc) {
			src_sc = types.elem_of(&c.program.types, src_sc)
		}
		if types.kind_of(&c.program.types, src_sc) == .Struct {
			for fld_sc in types.struct_data(&c.program.types, src_sc).fields {
				if fld_sc.is_subtype && fld_sc.type == want {
					return 1
				}
			}
		}
	}
	// Distinct/enum integer literals handled above via fits checks on the
	// underlying kind; exact-type matches returned at the top.
	return -1
}

@(private)
bind_int_bound :: proc(int_bounds: ^[dynamic]Int_Bound, name: string, value: int) -> bool {
	for b in int_bounds^ {
		if b.name == name {
			return b.value == value
		}
	}
	append(int_bounds, Int_Bound{name = name, value = value})
	return true
}

@(private)
find_int_bound :: proc(int_bounds: []Int_Bound, name: string) -> (int, bool) {
	for b in int_bounds {
		if b.name == name {
			return b.value, true
		}
	}
	return 0, false
}

@(private)
collect_poly_names :: proc(te: ^ast.Type_Expr, names: ^[dynamic]string) {
	if te == nil {
		return
	}
	if te.kind == .Polymorphic {
		found_poly := false
		for n in names^ {
			if n == te.name {
				found_poly = true
				break
			}
		}
		if !found_poly {
			append(names, te.name)
		}
	}
	if len(te.array_len_name) > 1 && te.array_len_name[0] == '$' {
		found_len := false
		for n in names^ {
			if n == te.array_len_name[1:] {
				found_len = true
				break
			}
		}
		if !found_len {
			append(names, te.array_len_name[1:])
		}
	}
	for ta in te.type_args {
		collect_poly_names(ta, names)
	}
	collect_poly_names(te.key_elem, names)
	collect_poly_names(te.elem, names)
	for &param in te.proc_params {
		collect_poly_names(param.type_expr, names)
	}
	for &ret in te.proc_returns {
		collect_poly_names(ret.type_expr, names)
	}
}

find_generic_template :: proc(c: ^Checker, name: string) -> int {
	if c.templates == nil {
		return -1
	}
	if c.template_index == nil || c.template_index_count != len(c.templates^) {
		if c.template_index == nil {
			c.template_index = make(map[string]int)
		} else {
			clear(&c.template_index)
		}
		if c.template_by_base == nil {
			c.template_by_base = make(map[string]int)
		} else {
			clear(&c.template_by_base)
		}
		for t, i in c.templates^ {
			if _, exists := c.template_index[t.decl.name]; !exists {
				c.template_index[t.decl.name] = i
			}
			base_t := call_base_name(t.decl.name)
			if _, exists_b := c.template_by_base[base_t]; !exists_b {
				c.template_by_base[base_t] = i
			}
		}
		c.template_index_count = len(c.templates^)
	}
	if idx, ok := c.template_index[name]; ok {
		return idx
	}
	return -1
}

proc_name_is_imported :: proc(name: string) -> bool {
	return len(name) >= 5 && name[0] == '_' && name[1] == '_' && name[2] == 'p' && name[3] == 'k' && name[4] == 'g'
}

@(private)
is_plain_core_intrinsic_name :: proc(name: string) -> bool {
	return name == "append" || name == "pop" || name == "clear" || name == "len" || name == "cap" || name == "make" || name == "make_slice" || name == "new" || name == "delete" || name == "free"
}

@(private)
find_proc_group_index :: proc(c: ^Checker, name: string, has_dollar: bool) -> int {
	if c.proc_groups == nil {
		return -1
	}
	caller_imported_plain := c.procedure != nil && proc_name_is_imported(c.procedure.name) && is_plain_core_intrinsic_name(name)
	user_direct := false
	if !caller_imported_plain {
		if pi_ud := find_proc(c.program, name); pi_ud >= 0 && !c.program.procs[pi_ud].is_builtin_wrapper {
			user_direct = true
		}
		if !user_direct {
			if ti_ud := find_generic_template(c, name); ti_ud >= 0 && !c.templates^[ti_ud].decl.is_builtin_wrapper {
				user_direct = true
			}
		}
	}
	if c.group_by_name != nil {
		if idx, ok := c.group_by_name[name]; ok {
			if c.proc_groups^[idx].is_builtin_wrapper && user_direct {
				return -1
			}
			return idx
		}
		if has_dollar {
			return -1
		}
		// Unqualified names may refer to a runtime builtin wrapper proc group
		// (e.g. append/delete). Do not match unrelated user package groups that
		// happen to share a base name.
		for &g, gi in c.proc_groups^ {
			if g.is_builtin_wrapper && same_base_name(g.name, name) {
				if user_direct { return -1 }
				return gi
			}
		}
		return -1
	}
	for &g, gi in c.proc_groups^ {
		if g.name == name || (!has_dollar && g.is_builtin_wrapper && same_base_name(g.name, name)) {
			if g.is_builtin_wrapper && user_direct { return -1 }
			return gi
		}
	}
	return -1
}

runtime_name_prefix :: proc(c: ^Checker) -> string {
	if c.runtime_prefix_done {
		return c.runtime_prefix
	}
	// Prefer the runtime's own Allocator_Error: other packages may define
	// types with the same suffix (aliases), and find_by_suffix returns
	// whichever was registered first.
	ae_rp := types.find_named(&c.program.types, "__builtin$Allocator_Error")
	if ae_rp == types.INVALID {
		ae_rp = types.find_by_suffix(&c.program.types, "$Allocator_Error")
	}
	if ae_rp == types.INVALID {
		return ""
	}
	c.runtime_prefix_done = true
	nm_rp := types.name_of(&c.program.types, ae_rp)
	for i_rp := len(nm_rp) - 1; i_rp >= 0; i_rp -= 1 {
		if nm_rp[i_rp] == '$' {
			c.runtime_prefix = nm_rp[:i_rp+1]
			break
		}
	}
	return c.runtime_prefix
}

has_runtime_template_base :: proc(c: ^Checker, name: string) -> bool {
	if c.templates == nil || has_dollar_name(name) {
		return false
	}
	rp_ht := runtime_name_prefix(c)
	if rp_ht == "" {
		return false
	}
	// Any same-base builtin wrapper template qualifies (runtime's own
	// procs are __builtin$-prefixed while the type-derived prefix is the
	// runtime package's mangled name, so prefix matching alone misses).
	for &tmpl_ht in c.templates^ {
		if tmpl_ht.decl.is_builtin_wrapper && same_base_name(tmpl_ht.decl.name, name) {
			return true
		}
	}
	if _ = find_generic_template(c, name); c.template_by_base != nil {
		if ti, ok := c.template_by_base[name]; ok {
			tdn := c.templates^[ti].decl.name
			if len(tdn) > len(rp_ht) && tdn[:len(rp_ht)] == rp_ht {
				return true
			}
		}
	}
	return false
}

@(private)
where_expr_trusted :: proc(e: ^ast.Expr) -> bool {
	if e == nil {
		return false
	}
	#partial switch e.kind {
	case .Bool_Literal, .Ident, .Int_Literal:
		return true
	case .Unary:
		return where_expr_trusted(e.left)
	case .Binary:
		return where_expr_trusted(e.left) && where_expr_trusted(e.right)
	case .Call:
		cb := call_base_name(e.name)
		if cb == "" && e.left != nil {
			cb = call_base_name(e.left.name)
		}
		switch cb {
		case "type_is_float", "type_is_integer", "type_is_complex", "type_is_quaternion", "type_is_boolean", "type_is_numeric", "type_is_number", "type_is_unsigned", "type_is_signed":
			return true
		}
		return false
	}
	return false
}

@(private)
type_expr_uses_poly :: proc(te: ^ast.Type_Expr, poly_names: []string) -> bool {
	if te == nil {
		return false
	}
	if te.kind == .Polymorphic {
		for n in poly_names {
			if n == te.name {
				return true
			}
		}
		return false
	}
	if te.kind == .Named {
		for n in poly_names {
			if n == te.name {
				return true
			}
		}
	}
	if len(te.array_len_name) > 1 && te.array_len_name[0] == '$' {
		for n in poly_names {
			if n == te.array_len_name[1:] {
				return true
			}
		}
	}
	if len(te.bitset_underlying) > 1 && te.bitset_underlying[0] == '$' {
		for n in poly_names {
			if n == te.bitset_underlying[1:] {
				return true
			}
		}
	}
	for ta in te.type_args {
		if type_expr_uses_poly(ta, poly_names) { return true }
	}
	if type_expr_uses_poly(te.key_elem, poly_names) || type_expr_uses_poly(te.elem, poly_names) { return true }
	for &pr in te.proc_params {
		if type_expr_uses_poly(pr.type_expr, poly_names) { return true }
	}
	for &pr in te.proc_returns {
		if type_expr_uses_poly(pr.type_expr, poly_names) { return true }
	}
	for &fld in te.anon_fields {
		if type_expr_uses_poly(fld.type_expr, poly_names) { return true }
	}
	for tv in te.anon_variants {
		if type_expr_uses_poly(tv, poly_names) { return true }
	}
	return false
}

soa_elem_field_count :: proc(tt: ^types.Table, tid: types.ID) -> (int, bool) {
	sid := tid
	for sid != types.INVALID && (types.kind_of(tt, sid) == .Soa || types.kind_of(tt, sid) == .Soa_Pointer || types.kind_of(tt, sid) == .Pointer || types.is_distinct(tt, sid)) {
		sid = types.elem_of(tt, sid)
	}
	if sid == types.INVALID {
		return 0, false
	}
	sk := types.kind_of(tt, sid)
	if sk == .Struct {
		return len(types.struct_data(tt, sid).fields), true
	}
	if sk == .Array || sk == .Simd {
		return types.info_of(tt, sid).array_len, true
	}
	return 0, true
}

union_variant_match :: proc(tt: ^types.Table, union_ty: types.ID, at: types.ID) -> bool {
	if types.kind_of(tt, union_ty) != .Union {
		return false
	}
	for v in types.union_data(tt, union_ty).variants {
		if v == at {
			return true
		}
	}
	return false
}

poly_bound_matches :: proc(tt: ^types.Table, bound, at: types.ID) -> bool {
	if bound == at { return true }
	if at == types.INT && types.is_integer(tt, bound) { return true }
	if union_variant_match(tt, bound, at) { return true }
	if union_variant_match(tt, at, bound) { return true }
	if bound == types.RAWPTR && (types.kind_of(tt, at) == .Pointer || types.kind_of(tt, at) == .Multi_Pointer) { return true }
	if at == types.RAWPTR && (types.kind_of(tt, bound) == .Pointer || types.kind_of(tt, bound) == .Multi_Pointer) { return true }
	bk_pm := types.kind_of(tt, bound)
	ak_pm := types.kind_of(tt, at)
	if (bk_pm == .Pointer || bk_pm == .Multi_Pointer) && (ak_pm == .Pointer || ak_pm == .Multi_Pointer) {
		if types.elem_of(tt, bound) == types.elem_of(tt, at) { return true }
	}
	// Array broadcast: a value of the element type matches an array bound
	// (the argument is coerced by broadcasting during arg checking).
	bb := strip_distinct_id(tt, bound)
	if types.kind_of(tt, bb) == .Array && types.elem_of(tt, bb) == at { return true }
	return false
}

infer_poly_from_type :: proc(c: ^Checker, tmpl: ^Generic_Template, te: ^ast.Type_Expr, at_in: types.ID, bounds: []types.ID, int_bounds: ^[dynamic]Int_Bound) -> bool {
	at := at_in
	if at == types.CONTEXT {
		at = types.find_runtime_context(&c.program.types)
	}
	if te == nil || at == types.INVALID || at == types.VOID {
		return true
	}
	if te.kind == .Polymorphic {
		bound_ok := false
		for n, i in tmpl.poly_names {
			if n == te.name {
				if bounds[i] == types.INVALID {
					bounds[i] = at
					bound_ok = true
				} else {
					bound_ok = poly_bound_matches(&c.program.types, bounds[i], at)
					if !bound_ok {
						b0 := strip_distinct_id(&c.program.types, bounds[i])
						a0 := strip_distinct_id(&c.program.types, at)
						if types.kind_of(&c.program.types, b0) == .Multi_Pointer && types.kind_of(&c.program.types, a0) == .Pointer && types.elem_of(&c.program.types, b0) == types.elem_of(&c.program.types, a0) {
							bounds[i] = at
							bound_ok = true
						} else if types.kind_of(&c.program.types, b0) == .Pointer && types.kind_of(&c.program.types, a0) == .Multi_Pointer && types.elem_of(&c.program.types, b0) == types.elem_of(&c.program.types, a0) {
							bound_ok = true
						}
					}
				}
				break
			}
		}
		if !bound_ok {
			return false
		}
		if te.elem != nil {
			return infer_poly_from_type(c, tmpl, te.elem, at, bounds, int_bounds)
		}
		return true
	}
	if te.kind == .Named && len(te.type_args) > 0 {
		for &inst in c.program.types.generic_insts {
			if (inst.name == te.name || same_base_name(inst.name, te.name)) && inst.id == at {
				// The constraint may supply only a prefix of the type's
				// parameters (e.g. Chan($T) for Chan($T, $D = .Both)).
				for b, bi in inst.bounds {
					if bi >= len(te.type_args) { break }
					if b == types.INVALID && bi < len(inst.int_bounds) {
						// Int-bound poly param (e.g. $D): bind from instance.
						ta_ib := te.type_args[bi]
						pname_ib := ""
						if ta_ib.kind == .Polymorphic {
							pname_ib = ta_ib.name
						} else if ta_ib.kind == .Named {
							for pn_ib in tmpl.poly_names {
								if pn_ib == ta_ib.name { pname_ib = pn_ib }
							}
						}
						if pname_ib != "" {
							bind_int_bound(int_bounds, fmt.aprintf("$%s", pname_ib), inst.int_bounds[bi])
						}
						continue
					}
					if !infer_poly_from_type(c, tmpl, te.type_args[bi], b, bounds, int_bounds) {
						return false
					}
				}
				return true
			}
		}
		// Argument may be a variant of an instantiated union type
		// (e.g. a Context value for a Maybe(Context) parameter).
		for &inst in c.program.types.generic_insts {
			if (inst.name == te.name || same_base_name(inst.name, te.name)) && types.kind_of(&c.program.types, inst.id) == .Union {
				if union_variant_match(&c.program.types, inst.id, at) {
					return true
				}
			}
		}
		for &uinst in c.program.types.generic_union_insts {
			if (uinst.name == te.name || same_base_name(uinst.name, te.name)) && types.kind_of(&c.program.types, uinst.id) == .Union {
				if union_variant_match(&c.program.types, uinst.id, at) {
					return true
				}
			}
		}
		return false
	}
	if te.kind == .Named {
		// A bare generic type name used as a constraint (e.g. `$A/Small_Array`)
		// matches any instantiation of that generic type.
		if len(te.type_args) == 0 {
			at_ng := at
			for types.is_distinct(&c.program.types, at_ng) {
				at_ng = types.elem_of(&c.program.types, at_ng)
			}
			for &inst_ng in c.program.types.generic_insts {
				if inst_ng.id == at_ng && (inst_ng.name == te.name || same_base_name(inst_ng.name, te.name)) {
					return true
				}
			}
			for &uinst_ng in c.program.types.generic_union_insts {
				if uinst_ng.id == at_ng && (uinst_ng.name == te.name || same_base_name(uinst_ng.name, te.name)) {
					return true
				}
			}
		}
		// A concrete named type of the same spelling wins (e.g. testing.T in
		// `t: ^T` alongside $T); bare-poly binding is the fallback for names
		// that do not resolve to a concrete type.
		scratch_named: diag.List
		resolved, resolved_ok := resolve_type_expr(&c.program.types, te, &scratch_named, "parameter type")
		diag.destroy(&scratch_named)
		if !resolved_ok || resolved == types.INVALID {
			// Bare polymorphic name declared via a $T elsewhere in the signature.
			for n, i in tmpl.poly_names {
				if n == te.name {
					if bounds[i] == types.INVALID {
						bounds[i] = at
						return true
					}
					return poly_bound_matches(&c.program.types, bounds[i], at)
				}
			}
			return false
		}
		if resolved == at {
			return true
		}
		// A named proc alias and its underlying proc type share the same
		// Proc_Data but have distinct type ids; accept them for inference.
		if types.kind_of(&c.program.types, resolved) == .Procedure && types.kind_of(&c.program.types, at) == .Procedure && types.info_of(&c.program.types, resolved).proc_index == types.info_of(&c.program.types, at).proc_index {
			return true
		}
		// `any` parameters box any argument value.
		if types.kind_of(&c.program.types, resolved) == .Any {
			return true
		}
		// Literal-friendly coercions are accepted here and rechecked by the
		// normal call argument coercion against the concrete signature.
		if at == types.INT && (types.is_integer(&c.program.types, resolved) || types.is_float(&c.program.types, resolved)) {
			return true
		}
		if types.is_integer(&c.program.types, at) && types.is_integer(&c.program.types, resolved) {
			return true
		}
		if at == types.F64 && types.is_float(&c.program.types, resolved) {
			return true
		}
		if at == types.STRING && resolved == types.CSTRING {
			return true
		}
		// Union parameters accept variant-typed arguments.
		if types.kind_of(&c.program.types, resolved) == .Union {
			for var_u in types.union_data(&c.program.types, resolved).variants {
				if var_u == at { return true }
				if at == types.INT && types.is_integer(&c.program.types, var_u) { return true }
				if strip_distinct_id(&c.program.types, var_u) == strip_distinct_id(&c.program.types, at) { return true }
			}
		}
		if types.kind_of(&c.program.types, at) == .Union {
			for var_u2 in types.union_data(&c.program.types, at).variants {
				if var_u2 == resolved { return true }
			}
		}
		// Pointer-family coercions (e.g. ^int argument for a rawptr param).
		if resolved == types.RAWPTR && (types.kind_of(&c.program.types, at) == .Pointer || types.kind_of(&c.program.types, at) == .Multi_Pointer || types.kind_of(&c.program.types, at) == .CString) {
			return true
		}
		if at == types.RAWPTR && (types.kind_of(&c.program.types, resolved) == .Pointer || types.kind_of(&c.program.types, resolved) == .Multi_Pointer || types.kind_of(&c.program.types, resolved) == .CString) {
			return true
		}
		// Using-field upcast (e.g. Stmt argument for a Node parameter).
		if using_chain_to_struct(&c.program.types, at, resolved) {
			return true
		}
		return false
	}
	at_base := at
	for types.is_distinct(&c.program.types, at_base) {
		at_base = types.elem_of(&c.program.types, at_base)
	}
	#partial switch te.kind {
	case .Pointer:
		if at_base == types.RAWPTR {
			return true
		}
		if types.kind_of(&c.program.types, at_base) != .Pointer {
			return false
		}
		return infer_poly_from_type(c, tmpl, te.elem, types.elem_of(&c.program.types, at_base), bounds, int_bounds)
	case .Multi_Pointer:
		if types.kind_of(&c.program.types, at_base) != .Multi_Pointer {
			return false
		}
		return infer_poly_from_type(c, tmpl, te.elem, types.elem_of(&c.program.types, at_base), bounds, int_bounds)
	case .Slice:
		if types.kind_of(&c.program.types, at_base) != .Slice {
			return false
		}
		return infer_poly_from_type(c, tmpl, te.elem, types.elem_of(&c.program.types, at_base), bounds, int_bounds)
	case .Dynamic:
		if types.kind_of(&c.program.types, at_base) != .Dynamic {
			return false
		}
		dinfo_dc := types.info_of(&c.program.types, at_base)
		if dinfo_dc.is_fixed_cap != te.dyn_fixed {
			return false
		}
		if len(te.array_len_name) > 0 && te.array_len_name[0] == '$' {
			if !bind_int_bound(int_bounds, te.array_len_name, dinfo_dc.array_len) {
				return false
			}
		}
		return infer_poly_from_type(c, tmpl, te.elem, types.elem_of(&c.program.types, at_base), bounds, int_bounds)
	case .Soa:
		if types.kind_of(&c.program.types, at_base) != .Soa {
			return false
		}
		sinfo_sc := types.info_of(&c.program.types, at_base)
		if te.soa_kind != 0 && te.soa_kind != sinfo_sc.soa_kind {
			return false
		}
		if len(te.array_len_name) > 0 && te.array_len_name[0] == '$' {
			if !bind_int_bound(int_bounds, te.array_len_name, sinfo_sc.array_len) {
				return false
			}
		} else if te.array_len_name == "" && (sinfo_sc.soa_kind == 1 || sinfo_sc.soa_kind == 4) && te.array_len > 0 && sinfo_sc.array_len != te.array_len {
			return false
		}
		return infer_poly_from_type(c, tmpl, te.elem, sinfo_sc.elem, bounds, int_bounds)
	case .Array:
		if types.kind_of(&c.program.types, at_base) != .Array {
			return false
		}
		ainfo := types.info_of(&c.program.types, at_base)
		if len(te.array_len_name) > 0 && te.array_len_name[0] == '$' {
			if !bind_int_bound(int_bounds, te.array_len_name, ainfo.array_len) {
				return false
			}
		} else if te.array_len_name != "" {
			// Plain-length poly reference (e.g. [N]T after [$N]T bound N).
			bound_len_ib, bound_ok_ib := find_int_bound(int_bounds[:], fmt.aprintf("$%s", te.array_len_name))
			if !bound_ok_ib {
				bound_len_ib, bound_ok_ib = find_int_bound(int_bounds[:], te.array_len_name)
			}
			if bound_ok_ib {
				if ainfo.array_len != bound_len_ib {
					return false
				}
			} else {
				scratch_d: diag.List
				want_len, want_ok := resolve_array_len(&c.program.types, te, &scratch_d)
				diag.destroy(&scratch_d)
				if !want_ok || ainfo.array_len != want_len {
					return false
				}
			}
		} else if ainfo.array_len != te.array_len {
			return false
		}
		return infer_poly_from_type(c, tmpl, te.elem, ainfo.elem, bounds, int_bounds)
	case .Procedure:
		if !types.is_proc_type(&c.program.types, at_base) {
			return false
		}
		pd_uri := types.proc_data(&c.program.types, at_base)
		for prm_uri, pi_uri in te.proc_params {
			if pi_uri >= len(pd_uri.params) { break }
			if prm_uri.type_expr != nil {
				if !infer_poly_from_type(c, tmpl, prm_uri.type_expr, pd_uri.params[pi_uri], bounds, int_bounds) {
					return false
				}
			}
		}
		for ret_uri, ri_uri in te.proc_returns {
			if ri_uri >= len(pd_uri.returns) { break }
			if ret_uri.type_expr != nil {
				if !infer_poly_from_type(c, tmpl, ret_uri.type_expr, pd_uri.returns[ri_uri], bounds, int_bounds) {
					return false
				}
			}
		}
		return true
	case .Map:
		if types.kind_of(&c.program.types, at_base) != .Map {
			return false
		}
		minfo := types.info_of(&c.program.types, at_base)
		return infer_poly_from_type(c, tmpl, te.key_elem, minfo.key_elem, bounds, int_bounds) && infer_poly_from_type(c, tmpl, te.elem, minfo.elem, bounds, int_bounds)
	case .Bit_Set:
		if types.kind_of(&c.program.types, at_base) != .Bit_Set {
			return false
		}
		if len(te.bitset_underlying) > 1 && te.bitset_underlying[0] == '$' {
			uname := te.bitset_underlying[1:]
			for n, i in tmpl.poly_names {
				if n == uname {
					nbits := types.info_of(&c.program.types, at_base).array_len
					ut: types.ID = types.U64
					switch nbits {
					case 8: ut = types.U8
					case 16: ut = types.U16
					case 32: ut = types.U32
					case 64: ut = types.U64
					}
					if bounds[i] == types.INVALID {
						bounds[i] = ut
					} else if bounds[i] != ut {
						return false
					}
				}
			}
		}
		return infer_poly_from_type(c, tmpl, te.elem, types.elem_of(&c.program.types, at_base), bounds, int_bounds)
	case .Simd:
		if types.kind_of(&c.program.types, at_base) != .Simd {
			return false
		}
		if len(te.array_len_name) > 0 && te.array_len_name[0] == '$' {
			if !bind_int_bound(int_bounds, te.array_len_name, types.info_of(&c.program.types, at_base).array_len) {
				return false
			}
		}
		return infer_poly_from_type(c, tmpl, te.elem, types.elem_of(&c.program.types, at_base), bounds, int_bounds)
	}
	resolved, resolved_ok := resolve_type_expr(&c.program.types, te, c.diags, "parameter type")
	return resolved_ok && resolved == at
}

@(private)
context_storage_type :: proc(tt: ^types.Table) -> types.ID {
	cid := types.find_runtime_context(tt)
	if cid != types.INVALID && types.kind_of(tt, cid) == .Struct {
		return cid
	}
	return types.CONTEXT
}

@(private)
ast_expr_uses_context :: proc(e: ^ast.Expr) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Ident && e.name == "context" {
		return true
	}
	if e.kind == .Field && e.left != nil && e.left.kind == .Ident && e.left.name == "context" {
		return true
	}
	if ast_expr_uses_context(e.left) || ast_expr_uses_context(e.right) || ast_expr_uses_context(e.low) || ast_expr_uses_context(e.high) {
		return true
	}
	for a in e.args {
		if ast_expr_uses_context(a) {
			return true
		}
	}
	for a in e.key_exprs {
		if ast_expr_uses_context(a) {
			return true
		}
	}
	return false
}

@(private)
ast_body_uses_context :: proc(body: []^ast.Stmt) -> bool {
	for st in body {
		if st == nil {
			continue
		}
		if ast_expr_uses_context(st.lhs) || ast_expr_uses_context(st.expr) || ast_expr_uses_context(st.cond) {
			return true
		}
		for le in st.lhs_list {
			if ast_expr_uses_context(le) {
				return true
			}
		}
		for ee in st.exprs {
			if ast_expr_uses_context(ee) {
				return true
			}
		}
		if ast_body_uses_context(st.body) || ast_body_uses_context(st.else_body) {
			return true
		}
		if st.init != nil && ast_body_uses_context([]^ast.Stmt{st.init}) {
			return true
		}
		if st.post != nil && ast_body_uses_context([]^ast.Stmt{st.post}) {
			return true
		}
		for c in st.cases {
			for v in c.values {
				if ast_expr_uses_context(v) {
					return true
				}
			}
			if ast_body_uses_context(c.body) {
				return true
			}
		}
	}
	return false
}

@(private)
ast_expr_rooted_at_context :: proc(e: ^ast.Expr) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Ident {
		return e.name == "context"
	}
	if e.kind == .Field || e.kind == .Deref || e.kind == .Index {
		return ast_expr_rooted_at_context(e.left)
	}
	return false
}

@(private)
ast_expr_takes_context_addr :: proc(e: ^ast.Expr) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Address_Of && ast_expr_rooted_at_context(e.left) {
		return true
	}
	if ast_expr_takes_context_addr(e.left) || ast_expr_takes_context_addr(e.right) || ast_expr_takes_context_addr(e.low) || ast_expr_takes_context_addr(e.high) {
		return true
	}
	for a in e.args {
		if ast_expr_takes_context_addr(a) {
			return true
		}
	}
	return false
}

@(private)
ast_body_mutates_context :: proc(body: []^ast.Stmt) -> bool {
	for st in body {
		if st == nil {
			continue
		}
		if st.kind == .Assign {
			if ast_expr_rooted_at_context(st.lhs) {
				return true
			}
			for le in st.lhs_list {
				if ast_expr_rooted_at_context(le) {
					return true
				}
			}
		}
		if ast_expr_takes_context_addr(st.lhs) || ast_expr_takes_context_addr(st.expr) || ast_expr_takes_context_addr(st.cond) {
			return true
		}
		for le in st.lhs_list {
			if ast_expr_takes_context_addr(le) {
				return true
			}
		}
		for ee in st.exprs {
			if ast_expr_takes_context_addr(ee) {
				return true
			}
		}
		if ast_body_mutates_context(st.body) || ast_body_mutates_context(st.else_body) {
			return true
		}
		if st.init != nil && ast_body_mutates_context([]^ast.Stmt{st.init}) {
			return true
		}
		if st.post != nil && ast_body_mutates_context([]^ast.Stmt{st.post}) {
			return true
		}
		for c in st.cases {
			for v in c.values {
				if ast_expr_takes_context_addr(v) {
					return true
				}
			}
			if ast_body_mutates_context(c.body) {
				return true
			}
		}
	}
	return false
}

@(private)
context_local_type_for_proc :: proc(tt: ^types.Table, proc_name: string, has_incoming_context: bool, body: []^ast.Stmt) -> types.ID {
	if proc_name == "main" || !has_incoming_context || ast_body_mutates_context(body) {
		return context_storage_type(tt)
	}
	return types.CONTEXT
}


@(private)
activate_when_nested_overrides :: proc(c: ^Checker) {
	if c.const_env == nil {
		return
	}
	tt := &c.program.types
		for &grp_g in c.const_env.when_nested_groups {
			selected_g: ^ast.Const_Decl = nil
			for cand_g in grp_g.candidates {
				if cand_g.when_cond == nil {
					selected_g = cand_g
					break
				}
				scratch_cg: diag.List
				env_cg := c.const_env^
				env_cg.diags = &scratch_cg
				cv_g, cv_g_ok := const_eval_expr(&env_cg, cand_g.when_cond, false)
				diag.destroy(&scratch_cg)
				if cv_g_ok && cv_g.type == types.BOOL {
					taken_g := cv_g.bool_value != cand_g.when_neg
					if taken_g {
						selected_g = cand_g
						break
					}
				}
			}
			if selected_g != nil {
				push_nested_override(c.const_env, grp_g.gname, selected_g)
				saved_nd_g := len(c.diags.items)
				scratch_g: diag.List
				env_g := c.const_env^
				env_g.diags = &scratch_g
				selected_tid := types.INVALID
				if tid_g, tid_g_ok := const_decl_type_id(tt, selected_g, &scratch_g, &env_g); tid_g_ok && tid_g != types.INVALID {
					selected_tid = tid_g
					if tt.aliases == nil {
						tt.aliases = make(map[string]int)
					}
					tt.aliases[grp_g.gname] = int(tid_g)
				}
				if selected_tid == types.INVALID {
					if cv_ig, cv_ig_ok := const_eval_expr(&env_g, selected_g.expr, false); cv_ig_ok {
						if types.is_integer(tt, cv_ig.type) {
							// int_subst holds one 64-bit word: values wider than
							// that resolve from the decl expression instead.
							if cv_ig.int_hi == 0 && !cv_ig.int_wide {
								if tt.array_len_consts == nil {
									tt.array_len_consts = make(map[string]int)
								}
								tt.array_len_consts[grp_g.gname] = int(cv_ig.int_value)
								types.push_int_subst(tt, grp_g.gname, cv_ig.type, int(cv_ig.int_value))
							}
						} else if cv_ig.type == types.BOOL {
							types.push_int_subst(tt, grp_g.gname, types.BOOL, 1 if cv_ig.bool_value else 0)
						} else if cv_ig.type == types.TYPEID {
							if tt.aliases == nil {
								tt.aliases = make(map[string]int)
							}
							tt.aliases[grp_g.gname] = int(types.ID(cv_ig.int_value))
						}
					}
				}
				diag.destroy(&scratch_g)
				resize(&c.diags.items, saved_nd_g)
			}
		}
}

@(private)
resolve_nested_consts_for_instantiation :: proc(c: ^Checker) {
	tt := &c.program.types
	for ei_nc in c.nested_plain_entries {
		entry_nc := &c.const_env.entries[ei_nc]
		// Consts that belong to a when-group are selected by
		// activate_when_nested_overrides; registering every branch
		// candidate here would let the last branch win.
		if _, is_when_group_member := c.when_group_index[entry_nc.decl.name]; is_when_group_member {
			continue
		}
		push_nested_override(c.const_env, entry_nc.decl.name, entry_nc.decl)
		saved_nd_nc := len(c.diags.items)
		scratch_nc: diag.List
		env_nc := c.const_env^
		env_nc.diags = &scratch_nc
		tid_nc, tid_nc_ok := const_decl_type_id(tt, entry_nc.decl, &scratch_nc, &env_nc)
		if tid_nc_ok && tid_nc != types.INVALID {
			if tt.aliases == nil {
				tt.aliases = make(map[string]int)
			}
			tt.aliases[entry_nc.decl.name] = int(tid_nc)
		} else if entry_nc.decl.expr != nil {
			cv_nc, cv_nc_ok := const_eval_expr(&env_nc, entry_nc.decl.expr, false)
			if cv_nc_ok {
				if types.is_integer(tt, cv_nc.type) {
					// int_subst holds one 64-bit word: values wider than
					// that resolve from the decl expression instead.
					if cv_nc.int_hi == 0 && !cv_nc.int_wide {
						if tt.array_len_consts == nil {
							tt.array_len_consts = make(map[string]int)
						}
						tt.array_len_consts[entry_nc.decl.name] = int(cv_nc.int_value)
						types.push_int_subst(tt, entry_nc.decl.name, cv_nc.type, int(cv_nc.int_value))
					}
				} else if cv_nc.type == types.BOOL {
					types.push_int_subst(tt, entry_nc.decl.name, types.BOOL, 1 if cv_nc.bool_value else 0)
				} else if cv_nc.type == types.TYPEID {
					if tt.aliases == nil {
						tt.aliases = make(map[string]int)
					}
					tt.aliases[entry_nc.decl.name] = int(types.ID(cv_nc.int_value))
				}
			}
		}
		diag.destroy(&scratch_nc)
		resize(&c.diags.items, saved_nd_nc)
	}
}


instantiate_generic :: proc(c: ^Checker, tidx: int, bounds_in: []types.ID, int_bounds_in: []Int_Bound, string_bounds_in: []String_Bound = nil) -> (int, bool) {
	if c.instantiations != nil {
		for ins in c.instantiations^ {
			if ins.template != tidx || len(ins.bounds) != len(bounds_in) {
				continue
			}
			same := true
			for b, i in bounds_in {
				if ins.bounds[i] != b {
					same = false
					break
				}
			}
			if same && len(ins.int_bounds) == len(int_bounds_in) {
				for ib, ibi in int_bounds_in {
					if ins.int_bounds[ibi].name != ib.name || ins.int_bounds[ibi].value != ib.value {
						same = false
						break
					}
				}
			} else if same {
				same = false
			}
			if same && len(ins.string_bounds) == len(string_bounds_in) {
				for sb, sbi in string_bounds_in {
					if ins.string_bounds[sbi].name != sb.name || ins.string_bounds[sbi].value != sb.value {
						same = false
						break
					}
				}
			} else if same {
				same = false
			}
			if same {
				return ins.proc_index, true
			}
		}
	}
	tmpl := &c.templates^[tidx]
	decl := tmpl.decl
	tt := &c.program.types
	// Build mangled name: decl.name + "$" + serial
	serial := len(c.instantiations^) if c.instantiations != nil else 0
	name_buf := make([dynamic]u8, 0, len(decl.name) + 8)
	for i in 0 ..< len(decl.name) {
		append(&name_buf, decl.name[i])
	}
	append(&name_buf, '$')
	{
		digits: [16]u8
		nd := 0
		v := serial
		if v == 0 {
			append(&name_buf, '0')
		} else {
			for v > 0 {
				digits[nd] = u8('0' + v % 10)
				nd += 1
				v /= 10
			}
			for i := nd - 1; i >= 0; i -= 1 {
				append(&name_buf, digits[i])
			}
		}
	}
	mangled_name := string(name_buf[:])
	caller_idx := c.procedure_index
	saved_names_len := len(tt.subst_names)
	saved_ids_len := len(tt.subst_ids)
	saved_int_names_len := len(tt.int_subst_names)
	saved_int_types_len := len(tt.int_subst_types)
	saved_int_values_len := len(tt.int_subst_values)
	saved_over_start := 0
	if c.const_env != nil {
		saved_over_start = len(c.const_env.nested_overrides)
	}
	for n, i in tmpl.poly_names {
		if bounds_in[i] == types.INVALID {
			continue
		}
		append(&tt.subst_names, n)
		append(&tt.subst_ids, bounds_in[i])
	}
	saved_str_names_len := len(tt.string_subst_names)
	saved_str_values_len := len(tt.string_subst_values)
	saved_sc_keys: [dynamic]string = nil
	saved_sc_vals: [dynamic]string = nil
	saved_sc_had: [dynamic]bool = nil
	for sb in string_bounds_in {
		append(&tt.string_subst_names, sb.name)
		append(&tt.string_subst_values, sb.value)
		if tt.string_consts == nil {
			tt.string_consts = make(map[string]string)
		}
		tt.string_consts[sb.name] = sb.value
		plain_sb := sb.name
		if len(plain_sb) > 0 && plain_sb[0] == '$' {
			plain_sb = plain_sb[1:]
		}
		if plain_sb != sb.name {
			old_sc, had_sc := tt.string_consts[plain_sb]
			append(&saved_sc_keys, plain_sb)
			append(&saved_sc_vals, old_sc)
			append(&saved_sc_had, had_sc)
			tt.string_consts[plain_sb] = sb.value
		}
	}
	for ib in int_bounds_in {
		annotated_t: types.ID = types.INVALID
		for &tparam in tmpl.decl.params {
			tp_name := tparam.name
			if len(tp_name) > 0 && tp_name[0] == '$' { tp_name = tp_name[1:] }
			ib_name := ib.name
			if len(ib_name) > 0 && ib_name[0] == '$' { ib_name = ib_name[1:] }
			if tp_name == ib_name && tparam.type_expr != nil && tparam.type_expr.kind == .Named {
				if atid, atid_ok := type_id_from_name(tt, tparam.type_expr.name); atid_ok {
					annotated_t = atid
				}
			}
		}
		if annotated_t == types.INVALID {
			// Enclosing-poly captures (nested literals) are not params of
			// this template; inherit the enclosing registration's type.
			if et, et_ok := types.lookup_int_subst_type(tt, ib.name); et_ok {
				annotated_t = et
			}
		}
		types.push_int_subst(tt, ib.name, annotated_t, ib.value)
	}
	cp: checked.Procedure
	cp.name = mangled_name
	cp.is_builtin_wrapper = decl.is_builtin_wrapper
	cp.no_bounds_check = decl.no_bounds_check
	cp.is_variadic = decl.variadic
	cp.optional_ok = decl.optional_ok
	if !cp.optional_ok {
		bn_mk := call_base_name(decl.name)
		if strings_contains(bn_mk, "make_") || strings_contains(bn_mk, "new_") || bn_mk == "make" || bn_mk == "new" {
			cp.optional_ok = true
		}
	}
	cp.context_local = -1
	cp.variadic_index = -1
	cp.variadic_elem = types.INVALID
	cp.has_context = !decl.contextless
	sig_ok := true
	for &param in decl.params {
		is_dollar_param := len(param.name) > 0 && param.name[0] == '$'
		if is_dollar_param {
			// A bare $T type parameter, or a proc-typed $param whose argument
			// was a runtime value (not a compile-time proc name), stays as a
			// runtime parameter.
			keep_runtime := false
			if param.type_expr == nil {
				keep_runtime = true
			} else if param.type_expr.kind == .Procedure {
				consumed := false
				for sb_k in string_bounds_in {
					if sb_k.name == param.name { consumed = true; break }
				}
				keep_runtime = !consumed
			}
			if !keep_runtime {
				continue
			}
		}
		pt: types.ID = types.INVALID
		pt_ok := true
		if param.type_expr != nil {
			pt, pt_ok = resolve_type_expr(tt, param.type_expr, c.diags, "parameter type")
		} else if param.default_expr != nil {
			pt, pt_ok = infer_default_param_type(tt, param.default_expr, c.diags, param.name_pos, param.name, c.program, c)
		} else if is_dollar_param {
			if b_dp, b_dp_ok := types.lookup_subst(tt, param.name[1:]); b_dp_ok {
				pt = b_dp
			} else {
				pt_ok = false
			}
		}
		append(&cp.defaults, param.default_expr)
		if !pt_ok || pt == types.INVALID || pt == types.VOID {
			sig_ok = false
			pt = types.INVALID
		}
		for i in 0 ..< len(cp.locals) {
			if cp.locals[i].name == param.name && param.name != "" && param.name != "_" {
				diag.add(c.diags, param.name_pos, "duplicate parameter '%s'", param.name)
				sig_ok = false
				break
			}
		}
		if param.variadic {
			cp.variadic_elem = pt
			cp.variadic_index = len(cp.locals)
			pt = types.add_slice(tt, pt)
		}
		local_name := param.name
		if is_dollar_param {
			local_name = param.name[1:]
		}
		append(&cp.locals, checked.Local{name = local_name, type = pt, pos = param.name_pos, any_int = param.any_int})
	}
	cp.param_count = len(cp.locals)
	if len(decl.returns) > 0 {
		for &rp in decl.returns {
			rtype := types.INVALID
			if rp.type_expr != nil {
				rt, rt_ok := resolve_type_expr(tt, rp.type_expr, c.diags, "return type")
				if !rt_ok || rt == types.VOID {
					sig_ok = false
				} else {
					rtype = rt
				}
			} else {
				sig_ok = false
			}
			local_index := -1
			if rp.name != "" {
				for i in 0 ..< len(cp.locals) {
					if cp.locals[i].name == rp.name {
						diag.add(c.diags, rp.name_pos, "duplicate result name '%s'", rp.name)
						sig_ok = false
						break
					}
				}
				local_index = len(cp.locals)
				append(&cp.locals, checked.Local{name = rp.name, type = rtype, pos = rp.name_pos})
			}
			append(&cp.returns, checked.Return_Info{type = rtype, name = rp.name, local = local_index, default_expr = rp.default_expr})
		}
	} else if decl.return_type != nil {
		rt, rt_ok := resolve_type_expr(tt, decl.return_type, c.diags, "return type")
		rtype := rt
		if !rt_ok || rt == types.VOID {
			sig_ok = false
			rtype = types.INVALID
		}
		append(&cp.returns, checked.Return_Info{type = rtype, name = "", local = -1})
	}
	if len(cp.returns) == 0 {
		cp.return_type = types.VOID
	} else if len(cp.returns) == 1 {
		cp.return_type = cp.returns[0].type
	} else {
		cp.return_type = types.VOID
	}
	if !sig_ok {
		resize(&tt.string_subst_names, saved_str_names_len)
	resize(&tt.string_subst_values, saved_str_values_len)
	for sci in 0 ..< len(saved_sc_keys) {
		if saved_sc_had[sci] {
			tt.string_consts[saved_sc_keys[sci]] = saved_sc_vals[sci]
		} else {
			delete_key(&tt.string_consts, saved_sc_keys[sci])
		}
	}
	delete(saved_sc_keys)
	delete(saved_sc_vals)
	delete(saved_sc_had)
	resize(&tt.subst_names, saved_names_len)
		resize(&tt.subst_ids, saved_ids_len)
		resize(&tt.int_subst_names, saved_int_names_len)
	resize(&tt.int_subst_types, saved_int_types_len)
		resize(&tt.int_subst_values, saved_int_values_len)
		checked.destroy_procedure(&cp)
		return -1, false
	}
	if cp.has_context {
		has_user_context := false
		for loc in cp.locals {
			if loc.name == "context" {
				has_user_context = true
				break
			}
		}
		if has_user_context {
			cp.has_context = false
		} else {
			cp.context_local = len(cp.locals)
			append(&cp.locals, checked.Local{name = "context", type = context_local_type_for_proc(&c.program.types, mangled_name, true, decl.body), pos = decl.name_pos})
		}
	} else if !decl.is_foreign && decl.contextless && ast_body_uses_context(decl.body) {
		cp.context_local = len(cp.locals)
		append(&cp.locals, checked.Local{name = "context", type = context_local_type_for_proc(&c.program.types, mangled_name, false, decl.body), pos = decl.name_pos})
	}
	cp.body_local_base = len(cp.locals)
	new_idx := len(c.program.procs)
	append(&c.program.procs, cp)
	register_proc_index(c.program, mangled_name, new_idx)
	bounds_copy := make([]types.ID, len(bounds_in))
	copy(bounds_copy, bounds_in)
	int_bounds_copy := make([]Int_Bound, len(int_bounds_in))
	copy(int_bounds_copy, int_bounds_in)
	string_bounds_copy := make([]String_Bound, len(string_bounds_in))
	copy(string_bounds_copy, string_bounds_in)
	append(c.instantiations, Instantiation{template = tidx, bounds = bounds_copy, int_bounds = int_bounds_copy, string_bounds = string_bounds_copy, proc_index = new_idx})
	saved_scopes := c.scopes
	saved_loop := c.loop_depth
	saved_break := c.break_depth
	saved_ok := c.ok
	c.procedure = &c.program.procs[new_idx]
	saved_alias_templates := c.alias_templates
	c.alias_templates = nil
	saved_proc_aliases := c.proc_aliases
	c.proc_aliases = nil
	c.procedure_index = new_idx
	c.loop_depth = 0
	c.break_depth = 0
	saved_expected_inst := c.expected_type
	c.expected_type = types.INVALID
	c.ok = true
	if c.const_env != nil {
		// Select when-branch nested declarations for this instantiation.
		activate_when_nested_overrides(c)
		// Resolve unconditional nested consts (type aliases, integer/bool constants).
		resolve_nested_consts_for_instantiation(c)
	}
	// Resolve nested type declarations that depend on this instantiation's substitutions.
	if c.ast_file != nil {
		for &sd_ns in c.ast_file.simd_types {
			if !is_nested_decl_name(sd_ns.name) {
				continue
			}
			eff_sd_ns, eff_ok_ns := simd_effective_type_expr(&sd_ns, c.const_env)
			if !eff_ok_ns {
				continue
			}
			scratch_ns: diag.List
			tid_ns, tid_ns_ok := resolve_type_expr(tt, eff_sd_ns, &scratch_ns, "simd type")
			diag.destroy(&scratch_ns)
			if tid_ns_ok && tid_ns != types.INVALID {
				if tt.aliases == nil {
					tt.aliases = make(map[string]int)
				}
				tt.aliases[sd_ns.name] = int(tid_ns)
			}
		}
		for &dd_ns in c.ast_file.distincts {
			if !is_nested_decl_name(dd_ns.name) {
				continue
			}
			scratch_dn: diag.List
			ut_dn, ut_dn_ok := resolve_type_expr(tt, dd_ns.underlying, &scratch_dn, "distinct type")
			diag.destroy(&scratch_dn)
			if ut_dn_ok && ut_dn != types.INVALID && ut_dn != types.VOID {
				// Reuse the existing registration when name and underlying
				// match: this loop runs per instantiation, and minting a
				// fresh distinct id each time breaks type identity for
				// arguments already checked against the previous id.
				reuse_dn := false
				if ex_id := types.find_named_exact(tt, dd_ns.name); ex_id != types.INVALID {
					if types.is_distinct(tt, ex_id) && types.elem_of(tt, ex_id) == ut_dn {
						reuse_dn = true
					}
				}
				if !reuse_dn {
					dn_id := types.add_distinct(tt, dd_ns.name, ut_dn)
					if tt.aliases == nil {
						tt.aliases = make(map[string]int)
					}
					tt.aliases[dd_ns.name] = int(dn_id)
				}
			}
		}
		for &bd_ns in c.ast_file.bit_sets {
			if !is_nested_decl_name(bd_ns.name) {
				continue
			}
			scratch_bn: diag.List
			bt_ns, bt_ns_ok := resolve_type_expr(tt, bd_ns.type_expr, &scratch_bn, "bit_set type")
			diag.destroy(&scratch_bn)
			if bt_ns_ok && bt_ns != types.INVALID && types.kind_of(tt, bt_ns) == .Bit_Set {
				if tt.aliases == nil {
					tt.aliases = make(map[string]int)
				}
				tt.aliases[bd_ns.name] = int(bt_ns)
			}
		}
	}
	c.scopes = Scopes{}
	if c.procedure != nil && c.procedure.static_globals != nil {
		delete(c.procedure.static_globals)
		c.procedure.static_globals = nil
	}
	scopes_push(&c.scopes)
	for pi in 0 ..< c.procedure.param_count {
		scopes_declare(&c.scopes, c.procedure.locals[pi].name, pi)
	}
	for ri in 0 ..< len(c.procedure.returns) {
		ret := c.procedure.returns[ri]
		if ret.local >= 0 {
			scopes_declare(&c.scopes, c.procedure.locals[ret.local].name, ret.local)
		}
	}
	if c.procedure.context_local >= 0 {
		scopes_declare(&c.scopes, "context", c.procedure.context_local)
	}
	if decl.parent_proc_name != "" && parent_statics_registry != nil {
		parent_key := ""
		for kk in parent_statics_registry {
			if kk == decl.parent_proc_name {
				parent_key = kk
				break
			}
			if len(kk) > len(decl.parent_proc_name) && kk[len(kk) - len(decl.parent_proc_name) - 1:] == fmt.aprintf("$%s", decl.parent_proc_name) {
				parent_key = kk
				break
			}
		}
		if parent_key != "" {
			src_ps := select_parent_statics(parent_key, decl.pos)
			for vname_ps, gi_ps in src_ps {
				idx_ps := len(c.procedure.locals)
				append(&c.procedure.locals, checked.Local{name = vname_ps, type = c.program.globals[gi_ps].type, pos = decl.pos, is_static = true})
				scopes_declare(&c.scopes, vname_ps, idx_ps)
				if c.procedure.static_globals == nil {
					c.procedure.static_globals = make(map[int]int)
				}
				c.procedure.static_globals[idx_ps] = gi_ps
			}
		}
	}
	scopes_push(&c.scopes)
	for pi_u in 0 ..< c.procedure.param_count {
		if pi_u < len(decl.params) && decl.params[pi_u].is_using {
			ue_u := new_expr(c)
			ue_u.kind = .Local
			ue_u.pos = decl.params[pi_u].name_pos
			ue_u.local = pi_u
			ue_u.type = c.procedure.locals[pi_u].type
			append(&c.scopes.usings, ue_u)
		}
	}
	if !check_named_return_defaults(c) {
		c.ok = false
	}
	for &ast_stmt in decl.body {
		saved_exp_inst_stmt := c.expected_type
		cs, cs_ok := check_stmt(c, ast_stmt)
		c.expected_type = saved_exp_inst_stmt
		c.procedure = &c.program.procs[new_idx]
		if !cs_ok {
			c.ok = false
			continue
		}
		append(&c.procedure.stmts, cs)
	}
	if c.ok && c.procedure.return_type != types.VOID && len(c.procedure.returns) <= 1 && !sequence_always_returns(c.procedure.stmts[:]) {
		diag.add(c.diags, decl.end_pos, "missing return statement in procedure '%s'", decl.name)
		c.ok = false
	}
	if c.ok && len(c.procedure.returns) > 1 && !sequence_always_returns(c.procedure.stmts[:]) {
		diag.add(c.diags, decl.end_pos, "missing return statement in procedure '%s'", decl.name)
		c.ok = false
	}
	if c.reach != nil && new_idx < len(c.program.procs) {
		reach_collect_stmts(c.program.procs[new_idx].stmts[:], c.reach)
	}
	inner_ok := c.ok
	for len(c.scopes.marks) > 0 {
		scopes_pop(&c.scopes)
	}
	delete(c.scopes.entries)
	delete(c.scopes.marks)
	delete(c.scopes.usings)
	delete(c.scopes.using_marks)
	resize(&tt.subst_names, saved_names_len)
	resize(&tt.subst_ids, saved_ids_len)
	resize(&tt.int_subst_names, saved_int_names_len)
	resize(&tt.int_subst_types, saved_int_types_len)
	resize(&tt.int_subst_values, saved_int_values_len)
	c.scopes = saved_scopes
	c.loop_depth = saved_loop
	c.break_depth = saved_break
	c.ok = saved_ok
	delete(c.alias_templates)
	c.alias_templates = saved_alias_templates
	delete(c.proc_aliases)
	c.proc_aliases = saved_proc_aliases
	if c.const_env != nil {
		resize(&c.const_env.nested_overrides, saved_over_start)
	}
	if caller_idx >= 0 {
		c.procedure = &c.program.procs[caller_idx]
		c.procedure_index = caller_idx
	}
	return new_idx, inner_ok
}

proc_type_id_for_checked_proc :: proc(tt: ^types.Table, cp: ^checked.Procedure) -> types.ID {
	params := make([dynamic]types.ID, 0, cp.param_count)
	defer delete(params)
	for i in 0 ..< cp.param_count {
		append(&params, cp.locals[i].type)
	}
	returns := make([dynamic]types.ID, 0, len(cp.returns))
	defer delete(returns)
	for r in cp.returns {
		append(&returns, r.type)
	}
	pnames := make([]string, cp.param_count)
	for i in 0 ..< cp.param_count {
		pnames[i] = cp.locals[i].name
	}
	return types.add_proc_type(tt, params[:], returns[:], cp.is_variadic, !cp.has_context, cp.variadic_elem, cp.variadic_index, pnames)
}

@(private)
atomic_is_intrinsic_name :: proc(name: string) -> bool {
	switch name {
	case "atomic_add", "atomic_sub", "atomic_and", "atomic_or", "atomic_xor", "atomic_exchange", "atomic_load", "atomic_store", "atomic_thread_fence", "atomic_signal_fence", "atomic_type_is_lock_free":
		return true
	case "atomic_compare_exchange_weak", "atomic_compare_exchange_strong", "atomic_compare_exchange_weak_explicit", "atomic_compare_exchange_strong_explicit", "atomic_load_explicit", "atomic_store_explicit", "atomic_add_explicit", "atomic_sub_explicit", "atomic_and_explicit", "atomic_or_explicit", "atomic_xor_explicit", "atomic_exchange_explicit":
		return true
	}
	return false
}

atomic_op_index :: proc(name: string) -> int {
	base_name_ao := name
	if len(base_name_ao) > 9 && base_name_ao[len(base_name_ao)-9:] == "_explicit" {
		base_name_ao = base_name_ao[:len(base_name_ao)-9]
	}
	switch base_name_ao {
	case "atomic_add": return 0
	case "atomic_sub": return 1
	case "atomic_and": return 2
	case "atomic_or": return 3
	case "atomic_xor": return 4
	case "atomic_exchange": return 5
	case "atomic_compare_exchange_weak", "atomic_compare_exchange_strong": return 6
	case "atomic_load": return 7
	case "atomic_store": return 8
	}
	return 0
}

@(private)
check_simd_intrinsic :: proc(c: ^Checker, e: ^ast.Expr) -> ^checked.Expr {
	name := call_base_name(e.name)
	tt := &c.program.types
	binop_for :: proc(name: string) -> (checked.Binary_Op, bool) {
		switch name {
		case "simd_add": return .Add, true
		case "simd_sub": return .Sub, true
		case "simd_mul": return .Mul, true
		case "simd_div": return .Quo, true
		case "simd_min": return .Min, true
		case "simd_max": return .Max, true
		case "simd_bit_and": return .And, true
		case "simd_bit_or": return .Or, true
		case "simd_bit_xor": return .Xor, true
		case "simd_shl": return .Shl, true
		case "simd_shr": return .Shr, true
		case "simd_lanes_eq": return .Eq, true
		case "simd_lanes_ne": return .Ne, true
		case "simd_lanes_lt": return .Lt, true
		case "simd_lanes_le": return .Le, true
		case "simd_lanes_gt": return .Gt, true
		case "simd_lanes_ge": return .Ge, true
		}
		return .Add, false
	}
	if bop, is_bop := binop_for(name); is_bop {
		if len(e.args) != 2 {
			diag.add(c.diags, e.pos, "'%s' expects exactly 2 arguments, got %d", e.name, len(e.args))
			c.ok = false
			return nil
		}
		left := check_expr(c, e.args[0], false)
		if left == nil {
			c.ok = false
			return nil
		}
		right := check_expr(c, e.args[1], false)
		if right == nil {
			c.ok = false
			return nil
		}
		if types.is_simd(tt, left.type) && !types.is_simd(tt, right.type) {
			if !simd_broadcast_coerce(c, right, left.type) {
				coerce_expr(c, right, left.type)
			}
		} else if types.is_simd(tt, right.type) && !types.is_simd(tt, left.type) {
			if !simd_broadcast_coerce(c, left, right.type) {
				coerce_expr(c, left, right.type)
			}
		}
		out := new_expr(c)
		out.kind = .Binary
		out.binary_op = bop
		out.pos = e.pos
		out.left = left
		out.right = right
		out.type = left.type
		return out
	}
	if name == "simd_clamp" {
		if len(e.args) != 3 {
			diag.add(c.diags, e.pos, "'simd_clamp' expects exactly 3 arguments, got %d", len(e.args))
			c.ok = false
			return nil
		}
		v := check_expr(c, e.args[0], false)
		if v == nil {
			c.ok = false
			return nil
		}
		lo := check_expr(c, e.args[1], false)
		if lo == nil {
			c.ok = false
			return nil
		}
		hi := check_expr(c, e.args[2], false)
		if hi == nil {
			c.ok = false
			return nil
		}
		if !simd_broadcast_coerce(c, lo, v.type) {
			if !coerce_expr(c, lo, v.type) {
				diag.add(c.diags, e.args[1].pos, "'simd_clamp' min argument has type %s, expected %s", type_name(tt, lo.type), type_name(tt, v.type))
				c.ok = false
				return nil
			}
		}
		if !simd_broadcast_coerce(c, hi, v.type) {
			if !coerce_expr(c, hi, v.type) {
				diag.add(c.diags, e.args[2].pos, "'simd_clamp' max argument has type %s, expected %s", type_name(tt, hi.type), type_name(tt, v.type))
				c.ok = false
				return nil
			}
		}
		mx := new_expr(c)
		mx.kind = .Binary
		mx.binary_op = .Max
		mx.pos = e.pos
		mx.left = v
		mx.right = lo
		mx.type = v.type
		out := new_expr(c)
		out.kind = .Binary
		out.binary_op = .Min
		out.pos = e.pos
		out.left = mx
		out.right = hi
		out.type = v.type
		return out
	}
	if name == "simd_lanes_shift_left" || name == "simd_lanes_shift_right" || name == "simd_lanes_rotate_left" || name == "simd_lanes_rotate_right" || name == "simd_lanes_reverse" || name == "simd_odd_even" || name == "simd_interleave" {
		if len(e.args) < 1 {
			diag.add(c.diags, e.pos, "'%s' expects at least 1 argument, got %d", e.name, len(e.args))
			c.ok = false
			return nil
		}
		srcs := make([]^checked.Expr, len(e.args))
		for sa, sai in e.args {
			if name == "simd_lanes_reverse" && sai > 0 { break }
			if name != "simd_interleave" && sai > 1 && name == "simd_odd_even" { break }
			if name != "simd_interleave" && name != "simd_odd_even" && sai > 0 && name != "simd_lanes_shift_left" && name != "simd_lanes_shift_right" && name != "simd_lanes_rotate_left" && name != "simd_lanes_rotate_right" { break }
			srcs[sai] = check_expr(c, sa, false)
			if srcs[sai] == nil {
				c.ok = false
				return nil
			}
		}
		if name == "simd_odd_even" && len(e.args) != 2 {
			diag.add(c.diags, e.pos, "'simd_odd_even' expects exactly 2 arguments")
			c.ok = false
			return nil
		}
		n_sv := types.info_of(tt, srcs[0].type).array_len
		elem_sv := types.elem_of(tt, srcs[0].type)
		if types.kind_of(tt, srcs[0].type) != .Simd {
			diag.add(c.diags, e.args[0].pos, "'%s' expects a SIMD vector argument, got %s", e.name, type_name(tt, srcs[0].type))
			c.ok = false
			return nil
		}
		offset_sv := 0
		if name != "simd_lanes_reverse" && name != "simd_odd_even" && name != "simd_interleave" {
			if len(e.args) < 2 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 2 arguments", e.name)
				c.ok = false
				return nil
			}
			off_ex := check_expr(c, e.args[1], false)
			if off_ex == nil {
				c.ok = false
				return nil
			}
			if off_ex.kind == .Int_Literal {
				offset_sv = int(i64(off_ex.int_value))
			} else if off_ex.kind == .Unary && off_ex.unary_op == .Neg && off_ex.left != nil && off_ex.left.kind == .Int_Literal {
				offset_sv = -int(i64(off_ex.left.int_value))
			} else if ov, ov_ok := checked_const_int_value(off_ex); ov_ok {
				offset_sv = int(i64(ov))
			} else {
				diag.add(c.diags, e.args[1].pos, "'%s' offset must be a compile-time constant", e.name)
				c.ok = false
				return nil
			}
			if offset_sv < 0 {
				diag.add(c.diags, e.args[1].pos, "'%s' offset must not be negative", e.name)
				c.ok = false
				return nil
			}
		}
		out := new_expr(c)
		out.kind = .Simd_Permute
		out.pos = e.pos
		switch name {
		case "simd_lanes_reverse":
			out.type = srcs[0].type
			out.args = srcs[:1]
			out.indices = make([]int, n_sv)
			for i_rv in 0 ..< n_sv { out.indices[i_rv] = n_sv - 1 - i_rv }
		case "simd_lanes_shift_left":
			out.type = srcs[0].type
			out.args = srcs[:1]
			out.indices = make([]int, n_sv)
			for i_sl in 0 ..< n_sv { out.indices[i_sl] = i_sl + offset_sv if i_sl + offset_sv < n_sv else -1 }
		case "simd_lanes_shift_right":
			out.type = srcs[0].type
			out.args = srcs[:1]
			out.indices = make([]int, n_sv)
			for i_sr in 0 ..< n_sv { out.indices[i_sr] = i_sr - offset_sv if i_sr >= offset_sv else -1 }
		case "simd_lanes_rotate_left":
			out.type = srcs[0].type
			out.args = srcs[:1]
			out.indices = make([]int, n_sv)
			for i_rl in 0 ..< n_sv { out.indices[i_rl] = (i_rl + offset_sv) % n_sv }
		case "simd_lanes_rotate_right":
			out.type = srcs[0].type
			out.args = srcs[:1]
			out.indices = make([]int, n_sv)
			for i_rr in 0 ..< n_sv { out.indices[i_rr] = (i_rr - offset_sv % n_sv + n_sv) % n_sv }
		case "simd_odd_even":
			out.type = srcs[0].type
			out.args = srcs[:2]
			out.indices = make([]int, n_sv)
			for i_oe in 0 ..< n_sv { out.indices[i_oe] = n_sv + i_oe if i_oe % 2 == 0 else i_oe }
		case "simd_interleave":
			total_sv := n_sv * len(srcs)
			out.type = types.add_simd(tt, elem_sv, total_sv)
			out.args = srcs
			out.indices = make([]int, total_sv)
			for s_il in 0 ..< n_sv {
				for k_il in 0 ..< len(srcs) {
					out.indices[s_il * len(srcs) + k_il] = k_il * n_sv + s_il
				}
			}
		}
		return out
	}
	switch name {
	case "simd_extract":
		if len(e.args) != 2 {
			diag.add(c.diags, e.pos, "'%s' expects exactly 2 arguments, got %d", e.name, len(e.args))
			c.ok = false
			return nil
		}
		vec := check_expr(c, e.args[0], false)
		if vec == nil {
			c.ok = false
			return nil
		}
		idx := check_expr(c, e.args[1], false)
		if idx == nil {
			c.ok = false
			return nil
		}
		if types.kind_of(tt, vec.type) != .Simd {
			diag.add(c.diags, e.pos, "'%s' expects a SIMD vector argument, got %s", e.name, type_name(tt, vec.type))
			c.ok = false
			return nil
		}
		if !types.is_integer(tt, idx.type) {
			diag.add(c.diags, e.pos, "'%s' index must be an integer, got %s", e.name, type_name(tt, idx.type))
			c.ok = false
			return nil
		}
		out := new_expr(c)
		out.kind = .Simd_Extract
		out.pos = e.pos
		out.left = vec
		out.right = idx
		out.or_index = 2
		out.type = types.elem_of(tt, vec.type)
		return out
	case "simd_extract_msbs", "simd_extract_lsbs":
		if len(e.args) != 1 {
			diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
			c.ok = false
			return nil
		}
		arg := check_expr(c, e.args[0], false)
		if arg == nil {
			c.ok = false
			return nil
		}
		lanes := types.info_of(tt, arg.type).array_len
		out := new_expr(c)
		out.kind = .Simd_Extract
		out.pos = e.pos
		out.left = arg
		out.or_index = 0 if name == "simd_extract_msbs" else 1
		out.type = types.add_bit_set(tt, types.INT, lanes)
		return out
	case "simd_replace":
		if len(e.args) != 3 {
			diag.add(c.diags, e.pos, "'%s' expects exactly 3 arguments, got %d", e.name, len(e.args))
			c.ok = false
			return nil
		}
		vec := check_expr(c, e.args[0], false)
		idx := check_expr(c, e.args[1], false)
		val := check_expr(c, e.args[2], false)
		if vec == nil || idx == nil || val == nil {
			c.ok = false
			return nil
		}
		if types.kind_of(tt, vec.type) != .Simd {
			diag.add(c.diags, e.pos, "'%s' expects a SIMD vector argument, got %s", e.name, type_name(tt, vec.type))
			c.ok = false
			return nil
		}
		if !types.is_integer(tt, idx.type) {
			diag.add(c.diags, e.pos, "'%s' index must be an integer, got %s", e.name, type_name(tt, idx.type))
			c.ok = false
			return nil
		}
		if !coerce_expr(c, val, types.elem_of(tt, vec.type)) {
			diag.add(c.diags, e.pos, "'%s' value type mismatch", e.name)
			c.ok = false
			return nil
		}
		out := new_expr(c)
		out.kind = .Simd_Replace
		out.pos = e.pos
		out.left = vec
		out.right = idx
		out.args = make([]^checked.Expr, 1)
		out.args[0] = val
		out.type = vec.type
		return out
	case "simd_trunc", "simd_floor", "simd_ceil", "simd_nearest":
		if len(e.args) != 1 {
			diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
			c.ok = false
			return nil
		}
		arg_r := check_expr(c, e.args[0], false)
		if arg_r == nil {
			c.ok = false
			return nil
		}
		if types.kind_of(tt, arg_r.type) != .Simd {
			diag.add(c.diags, e.pos, "'%s' expects a SIMD vector argument, got %s", e.name, type_name(tt, arg_r.type))
			c.ok = false
			return nil
		}
		elem_r := types.elem_of(tt, arg_r.type)
		if elem_r != types.F32 && elem_r != types.F64 && elem_r != types.F16 {
			diag.add(c.diags, e.pos, "'%s' expects a floating-point SIMD vector, got %s", e.name, type_name(tt, arg_r.type))
			c.ok = false
			return nil
		}
		out_r := new_expr(c)
		out_r.kind = .Simd_Round
		out_r.pos = e.pos
		out_r.left = arg_r
		out_r.type = arg_r.type
		out_r.or_index = 0 if name == "simd_trunc" else (1 if name == "simd_floor" else (2 if name == "simd_ceil" else 3))
		return out_r
	case "simd_indices":
		if len(e.args) != 1 {
			diag.add(c.diags, e.pos, "'simd_indices' expects exactly 1 argument, got %d", len(e.args))
			c.ok = false
			return nil
		}
		tid, tid_ok := resolve_type_arg(tt, e.args[0], c.diags, "simd_indices")
		if !tid_ok {
			c.ok = false
			return nil
		}
		out := new_expr(c)
		out.kind = .Simd_Indices
		out.pos = e.pos
		out.type = tid
		out.int_value = u64(tid)
		return out
	case "simd_abs":
		if len(e.args) != 1 {
			diag.add(c.diags, e.pos, "'simd_abs' expects exactly 1 argument, got %d", len(e.args))
			c.ok = false
			return nil
		}
		v := check_expr(c, e.args[0], false)
		if v == nil {
			c.ok = false
			return nil
		}
		zero_a := new_expr(c)
		zero_a.kind = .Int_Literal
		zero_a.pos = e.pos
		zero_a.type = types.INT
		zero_a.int_value = 0
		simd_broadcast_coerce(c, zero_a, v.type)
		lt_a := new_expr(c)
		lt_a.kind = .Binary
		lt_a.binary_op = .Lt
		lt_a.pos = e.pos
		lt_a.left = v
		lt_a.right = zero_a
		lt_a.type = v.type
		neg_a := new_expr(c)
		neg_a.kind = .Binary
		neg_a.binary_op = .Sub
		neg_a.pos = e.pos
		neg_a.left = zero_a
		neg_a.right = v
		neg_a.type = v.type
		out := new_expr(c)
		out.kind = .Simd_Select
		out.pos = e.pos
		out.left = lt_a
		out.args = make([]^checked.Expr, 2)
		out.args[0] = neg_a
		out.args[1] = v
		out.type = v.type
		return out
	case "simd_deinterleave":
		if len(e.args) != 2 {
			diag.add(c.diags, e.pos, "'simd_deinterleave' expects exactly 2 arguments, got %d", len(e.args))
			c.ok = false
			return nil
		}
		v := check_expr(c, e.args[0], false)
		if v == nil {
			c.ok = false
			return nil
		}
		n_di := 0
		n_ok_di := false
		if e.args[1].kind == .Int_Literal {
			n_di = int(e.args[1].int_value)
			n_ok_di = true
		} else {
			nv_di := check_expr(c, e.args[1], false)
			if nv_di != nil {
				if cv_di, cv_ok_di := checked_const_int_value(nv_di); cv_ok_di {
					n_di = int(cv_di)
					n_ok_di = true
				}
			}
		}
		lanes_di := types.info_of(tt, v.type).array_len
		if !n_ok_di || n_di < 1 || lanes_di % n_di != 0 {
			diag.add(c.diags, e.pos, "'simd_deinterleave' stride must divide the lane count")
			c.ok = false
			return nil
		}
		out := new_expr(c)
		out.kind = .Simd_Deinterleave
		out.pos = e.pos
		out.left = v
		out.or_index = n_di
		out.callee = -10
		out.type = types.add_simd(tt, types.elem_of(tt, v.type), lanes_di / n_di)
		return out
	case "simd_select":
		if len(e.args) != 3 {
			diag.add(c.diags, e.pos, "'simd_select' expects exactly 3 arguments, got %d", len(e.args))
			c.ok = false
			return nil
		}
		mask := check_expr(c, e.args[0], false)
		a := check_expr(c, e.args[1], false)
		b := check_expr(c, e.args[2], false)
		if mask == nil || a == nil || b == nil {
			c.ok = false
			return nil
		}
		out := new_expr(c)
		out.kind = .Simd_Select
		out.pos = e.pos
		out.left = mask
		out.args = make([]^checked.Expr, 2)
		out.args[0] = a
		out.args[1] = b
		out.type = a.type
		return out
	case "simd_runtime_swizzle":
		if len(e.args) != 2 {
			diag.add(c.diags, e.pos, "'simd_runtime_swizzle' expects exactly 2 arguments, got %d", len(e.args))
			c.ok = false
			return nil
		}
		v := check_expr(c, e.args[0], false)
		idx := check_expr(c, e.args[1], false)
		if v == nil || idx == nil {
			c.ok = false
			return nil
		}
		out := new_expr(c)
		out.kind = .Simd_Swizzle
		out.pos = e.pos
		out.left = v
		out.args = make([]^checked.Expr, 1)
		out.args[0] = idx
		out.type = v.type
		return out
	case "simd_reduce_add", "simd_reduce_add_pairs", "simd_reduce_mul", "simd_reduce_min", "simd_reduce_max", "simd_reduce_and", "simd_reduce_or", "simd_reduce_xor":
		if len(e.args) != 1 {
			diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
			c.ok = false
			return nil
		}
		arg := check_expr(c, e.args[0], false)
		if arg == nil {
			c.ok = false
			return nil
		}
		op_idx := 0
		switch name {
		case "simd_reduce_add", "simd_reduce_add_pairs": op_idx = 0
		case "simd_reduce_mul": op_idx = 1
		case "simd_reduce_min": op_idx = 2
		case "simd_reduce_max": op_idx = 3
		case "simd_reduce_and": op_idx = 4
		case "simd_reduce_or": op_idx = 5
		case "simd_reduce_xor": op_idx = 6
		}
		out := new_expr(c)
		out.kind = .Simd_Reduce
		out.pos = e.pos
		out.left = arg
		out.or_index = op_idx
		out.type = types.elem_of(tt, arg.type)
		return out
	case "simd_splat":
		if len(e.args) != 1 {
			diag.add(c.diags, e.pos, "'simd_splat' expects exactly 1 argument, got %d", len(e.args))
			c.ok = false
			return nil
		}
		// simd_splat is not a real intrinsic name in this tree; fall through.
		return nil
	}
	return nil
}

@(private)
ast_multi_call_count :: proc(c: ^Checker, e: ^ast.Expr) -> int {
	if e == nil || e.kind != .Call {
		return 1
	}
	name := ""
	if e.left != nil && e.left.kind == .Ident {
		name = e.left.name
	}
	if name == "" {
		name = e.name
	}
	if name == "" {
		return 1
	}
	// Nested procedure values (locals) shadow package-level names.
	if c != nil && c.procedure != nil && scopes_lookup(&c.scopes, name) >= 0 {
		li_mc := scopes_lookup(&c.scopes, name)
		if li_mc >= 0 && li_mc < len(c.procedure.locals) && types.kind_of(&c.program.types, c.procedure.locals[li_mc].type) == .Procedure {
			return len(types.proc_data(&c.program.types, c.procedure.locals[li_mc].type).returns)
		}
		return 1
	}
	bn := call_base_name(name)
	if bn == "overflow_add" || bn == "overflow_sub" || bn == "overflow_mul" {
		return 2
	}
	if bn == "make" {
		return 1
	}
	if ti := find_generic_template(c, name); ti >= 0 {
		if c.templates^[ti].decl.optional_ok {
			return 1
		}
		return len(c.templates^[ti].decl.returns)
	}
	if pi := find_proc(c.program, name); pi >= 0 {
		if c.program.procs[pi].optional_ok {
			return 1
		}
		return len(c.program.procs[pi].returns)
	}
	if c.proc_groups != nil {
		for &grp in c.proc_groups^ {
			matched_g := grp.name == name
			if !matched_g && !has_dollar_name(name) {
				matched_g = same_base_name(grp.name, name)
			}
			if matched_g {
				best_g := 0
				mixed_g := false
				for gm in grp.members {
					if gm >= 0 {
						rc_gm := len(c.program.procs[gm].returns)
						if best_g == 0 {
							best_g = rc_gm
						} else if best_g != rc_gm {
							mixed_g = true
						}
					}
				}
				if mixed_g || best_g <= 1 {
					return 1
				}
				return best_g
			}
		}
	}
	return 1
}

@(private)
check_indirect_call :: proc(c: ^Checker, e: ^ast.Expr, callee_expr: ^checked.Expr, allow_multi: bool) -> ^checked.Expr {
	if callee_expr.type == types.TYPEID && callee_expr.kind == .Int_Literal && len(e.args) == 1 {
		target_tid := types.ID(callee_expr.int_value)
		if target_tid != types.INVALID && int(target_tid) < len(c.program.types.infos) {
			saved_exp_ti := c.expected_type
			c.expected_type = target_tid
			arg_ti := check_expr(c, e.args[0], false)
			c.expected_type = saved_exp_ti
			if arg_ti == nil {
				return nil
			}
			if arg_ti.local >= 0 && arg_ti.kind == .Local && arg_ti.local < len(c.procedure.locals) && c.procedure.locals[arg_ti.local].is_ref && types.kind_of(&c.program.types, arg_ti.type) == .Pointer {
				deref_ti := new_expr(c)
				deref_ti.kind = .Deref
				deref_ti.pos = arg_ti.pos
				deref_ti.left = arg_ti
				deref_ti.type = types.elem_of(&c.program.types, arg_ti.type)
				arg_ti = deref_ti
			}
			if arg_ti.type == target_tid {
				return arg_ti
			}
			if coerce_expr(c, arg_ti, target_tid) {
				if arg_ti.type == target_tid {
					return arg_ti
				}
				out_ti := new_expr(c)
				out_ti.kind = .Conversion
				out_ti.type = target_tid
				out_ti.pos = e.pos
				out_ti.left = arg_ti
				return out_ti
			}
			if (types.is_integer(&c.program.types, arg_ti.type) || types.is_float(&c.program.types, arg_ti.type)) && (types.is_integer(&c.program.types, target_tid) || types.is_float(&c.program.types, target_tid)) {
				out_ti2 := new_expr(c)
				out_ti2.kind = .Conversion
				out_ti2.type = target_tid
				out_ti2.pos = e.pos
				out_ti2.left = arg_ti
				return out_ti2
			}
			diag.add(c.diags, e.pos, "conversion cannot convert %s to %s", type_name(&c.program.types, arg_ti.type), type_name(&c.program.types, target_tid))
			return nil
		}
	}
	if types.kind_of(&c.program.types, callee_expr.type) != .Procedure {
diag.add(c.diags, e.pos, "expression of type %s is not callable", type_name(&c.program.types, callee_expr.type))
		return nil
	}
	pd := types.proc_data(&c.program.types, callee_expr.type)
	if pd.variadic_index >= 0 {
		if pd.variadic_index != len(pd.params) - 1 {
			diag.add(c.diags, e.pos, "indirect variadic calls with parameters after the variadic parameter are not supported yet")
			return nil
		}
		fixed_count := pd.variadic_index
		out := new_expr(c)
		out.kind = .Call
		out.pos = e.pos
		out.callee = -1
		out.left = callee_expr
		if len(pd.returns) == 1 {
			out.type = pd.returns[0]
		} else if len(pd.returns) == 0 {
			out.type = types.VOID
		} else {
			out.type = types.INVALID
		}
		out.args = make([]^checked.Expr, len(pd.params))
		pack_extras := make([dynamic]^checked.Expr, 0, 4)
		defer delete(pack_extras)
		filled := make([]bool, fixed_count)
		defer delete(filled)
		next_pos := 0
		spread_ai := -1
		has_variadic_value := false
		slice_type := types.add_slice(&c.program.types, pd.variadic_elem)
		for arg, ai in e.args {
			aname := ""
			if ai < len(e.arg_names) {
				aname = e.arg_names[ai]
			}
			if arg.kind == .Spread {
				if aname != "" || spread_ai >= 0 || has_variadic_value || len(pack_extras) > 0 {
					diag.add(c.diags, arg.pos, "a variadic call can have only one spread argument and no other variadic arguments")
					return nil
				}
				spread_ai = ai
				continue
			}
			target_fixed := -1
			target_variadic := false
			if aname != "" {
				found := -1
				for pi in 0 ..< len(pd.params) {
					if pi < len(pd.param_names) && named_param_matches(pd.param_names[pi], aname) {
						found = pi
						break
					}
				}
				if found < 0 {
					diag.add(c.diags, arg.pos, "unknown named argument '%s'", aname)
					return nil
				}
				if found == pd.variadic_index {
					if has_variadic_value || spread_ai >= 0 || len(pack_extras) > 0 {
						diag.add(c.diags, arg.pos, "a variadic call can have only one spread argument and no other variadic arguments")
						return nil
					}
					target_variadic = true
				} else {
					if filled[found] {
						diag.add(c.diags, arg.pos, "duplicate argument for parameter '%s'", aname)
						return nil
					}
					target_fixed = found
					filled[found] = true
				}
			} else {
				for next_pos < fixed_count && filled[next_pos] {
					next_pos += 1
				}
				if next_pos < fixed_count {
					target_fixed = next_pos
					filled[next_pos] = true
					next_pos += 1
				}
			}
			saved_exp_ic := c.expected_type
			if target_variadic {
				c.expected_type = slice_type
			} else if target_fixed >= 0 {
				c.expected_type = pd.params[target_fixed]
			} else if pd.variadic_elem != types.INVALID {
				c.expected_type = pd.variadic_elem
			}
			checked_arg := check_expr(c, arg, false)
			c.expected_type = saved_exp_ic
			if checked_arg == nil {
				return nil
			}
			if target_variadic {
				if !coerce_expr(c, checked_arg, slice_type) {
					diag.add(c.diags, arg.pos, "variadic argument %d has type %s, expected %s", ai + 1, type_name(&c.program.types, checked_arg.type), type_name(&c.program.types, slice_type))
					return nil
				}
				out.args[pd.variadic_index] = checked_arg
				has_variadic_value = true
				continue
			}
			if target_fixed >= 0 {
				if e.arrow_call && ai == 0 {
					want_arrow := pd.params[target_fixed]
					if checked_arg.type != want_arrow {
						if types.kind_of(&c.program.types, want_arrow) == .Pointer && types.elem_of(&c.program.types, want_arrow) == checked_arg.type && (checked_arg.kind == .Local || checked_arg.kind == .Global || checked_arg.kind == .Field || checked_arg.kind == .Index || checked_arg.kind == .Deref) {
							addr_a := new_expr(c)
							addr_a.kind = .Address_Of
							addr_a.pos = checked_arg.pos
							addr_a.left = checked_arg
							addr_a.type = want_arrow
							checked_arg = addr_a
						} else if types.kind_of(&c.program.types, checked_arg.type) == .Pointer && types.elem_of(&c.program.types, checked_arg.type) == want_arrow {
							deref_a := new_expr(c)
							deref_a.kind = .Deref
							deref_a.pos = checked_arg.pos
							deref_a.left = checked_arg
							deref_a.type = want_arrow
							checked_arg = deref_a
						}
					}
				}
				if !coerce_expr(c, checked_arg, pd.params[target_fixed]) {
					diag.add(c.diags, arg.pos, "argument %d has type %s, expected %s", ai + 1, type_name(&c.program.types, checked_arg.type), type_name(&c.program.types, pd.params[target_fixed]))
					return nil
				}
				out.args[target_fixed] = checked_arg
				continue
			}
			if spread_ai >= 0 || has_variadic_value {
				diag.add(c.diags, arg.pos, "a variadic call can have only one spread argument and no other variadic arguments")
				return nil
			}
			if checked_arg.kind == .Nil_Literal && checked_arg.type == types.INVALID {
				checked_arg.type = pd.variadic_elem if pd.variadic_elem != types.INVALID else types.RAWPTR
			}
			if types.kind_of(&c.program.types, pd.variadic_elem) == .CString && types.kind_of(&c.program.types, checked_arg.type) == .String {
				saved_pv := checked_arg^
				boxed_pv := new_expr(c)
				boxed_pv^ = saved_pv
				checked_arg.kind = .To_CString
				checked_arg.type = pd.variadic_elem
				checked_arg.left = boxed_pv
				checked_arg.right = nil
				checked_arg.args = nil
			}
			if !coerce_expr(c, checked_arg, pd.variadic_elem) {
				diag.add(c.diags, arg.pos, "variadic argument %d has type %s, expected %s", ai + 1, type_name(&c.program.types, checked_arg.type), type_name(&c.program.types, pd.variadic_elem))
				return nil
			}
			append(&pack_extras, checked_arg)
		}
		for pi in 0 ..< fixed_count {
			if !filled[pi] {
				diag.add(c.diags, e.pos, "procedure expects at least %d argument(s), got %d", fixed_count, len(e.args))
				return nil
			}
		}
		if !has_variadic_value {
			if spread_ai >= 0 {
				inner := check_expr(c, e.args[spread_ai].left, false)
				if inner == nil {
					return nil
				}
				inner_kind := types.kind_of(&c.program.types, inner.type)
				if (inner_kind != .Slice && inner_kind != .Dynamic && inner_kind != .Array) || types.elem_of(&c.program.types, inner.type) != pd.variadic_elem {
					diag.add(c.diags, e.args[spread_ai].pos, "spread argument does not match variadic element type %s", type_name(&c.program.types, slice_type))
					return nil
				}
				spread_node := new_expr(c)
				spread_node.kind = .Spread
				spread_node.pos = e.args[spread_ai].pos
				spread_node.type = slice_type
				spread_node.left = inner
				out.args[pd.variadic_index] = spread_node
			} else {
				pack_node := new_expr(c)
				pack_node.kind = .Variadic_Pack
				pack_node.pos = e.pos
				pack_node.type = slice_type
				pack_node.args = make([]^checked.Expr, len(pack_extras))
				copy(pack_node.args, pack_extras[:])
				out.args[pd.variadic_index] = pack_node
			}
		}
		if len(pd.returns) > 1 && !allow_multi {
			diag.add(c.diags, e.pos, "procedure returns %d values; cannot use multiple return values as a single expression", len(pd.returns))
			return nil
		}
		return out
	}
	if pd.is_variadic {
		if len(e.args) < len(pd.params) {
			diag.add(c.diags, e.pos, "procedure expects at least %d argument(s), got %d", len(pd.params), len(e.args))
			return nil
		}
	} else if len(e.args) > len(pd.params) {
diag.add(c.diags, e.pos, "procedure expects %d argument(s), got %d", len(pd.params), len(e.args))
		return nil
	}
	out := new_expr(c)
	out.kind = .Call
	out.pos = e.pos
	out.callee = -1
	out.left = callee_expr
	if len(pd.returns) == 1 {
		out.type = pd.returns[0]
	} else if len(pd.returns) == 0 {
		out.type = types.VOID
	} else {
		out.type = types.INVALID
	}
	out_args_n := len(pd.params)
	if len(e.args) > out_args_n {
		out_args_n = len(e.args)
	}
	if out_args_n > 0 {
		out.args = make([]^checked.Expr, out_args_n)
	}
	filled_ni := make([]bool, len(pd.params))
	defer delete(filled_ni)
	next_pos_ni := 0
	for arg, i in e.args {
		aname := ""
		if i < len(e.arg_names) {
			aname = e.arg_names[i]
		}
		target := -1
		if aname != "" {
			for pi in 0 ..< len(pd.params) {
				if pi < len(pd.param_names) && named_param_matches(pd.param_names[pi], aname) {
					target = pi
					break
				}
			}
			if target < 0 {
				diag.add(c.diags, arg.pos, "unknown named argument '%s'", aname)
				return nil
			}
			if filled_ni[target] {
				diag.add(c.diags, arg.pos, "duplicate argument for parameter '%s'", aname)
				return nil
			}
			filled_ni[target] = true
		} else {
			for next_pos_ni < len(pd.params) && filled_ni[next_pos_ni] {
				next_pos_ni += 1
			}
			if next_pos_ni < len(pd.params) {
				target = next_pos_ni
				filled_ni[target] = true
				next_pos_ni += 1
			} else if pd.is_variadic {
				target = i
			} else {
				diag.add(c.diags, e.pos, "procedure expects %d argument(s), got %d", len(pd.params), len(e.args))
				return nil
			}
		}
		saved_exp_ic2 := c.expected_type
		if target < len(pd.params) {
			convert_brace_literal(c, arg, pd.params[target])
			c.expected_type = pd.params[target]
		} else if pd.variadic_elem != types.INVALID {
			c.expected_type = pd.variadic_elem
		}
		checked_arg := check_expr(c, arg, false)
		c.expected_type = saved_exp_ic2
		if checked_arg == nil {
			return nil
		}
		if target < len(pd.params) {
			if e.arrow_call && i == 0 {
				want_arrow2 := pd.params[target]
				if checked_arg.type != want_arrow2 {
					if types.kind_of(&c.program.types, want_arrow2) == .Pointer && types.elem_of(&c.program.types, want_arrow2) == checked_arg.type && (checked_arg.kind == .Local || checked_arg.kind == .Global || checked_arg.kind == .Field || checked_arg.kind == .Index || checked_arg.kind == .Deref) {
						addr_a2 := new_expr(c)
						addr_a2.kind = .Address_Of
						addr_a2.pos = checked_arg.pos
						addr_a2.left = checked_arg
						addr_a2.type = want_arrow2
						checked_arg = addr_a2
					} else if types.kind_of(&c.program.types, checked_arg.type) == .Pointer && types.elem_of(&c.program.types, checked_arg.type) == want_arrow2 {
						deref_a2 := new_expr(c)
						deref_a2.kind = .Deref
						deref_a2.pos = checked_arg.pos
						deref_a2.left = checked_arg
						deref_a2.type = want_arrow2
						checked_arg = deref_a2
					}
				}
			}
			if !coerce_expr(c, checked_arg, pd.params[target]) {
diag.add(c.diags, arg.pos, "argument %d has type %s, expected %s", i + 1, type_name(&c.program.types, checked_arg.type), type_name(&c.program.types, pd.params[target]))
				return nil
			}
			out.args[target] = checked_arg
			continue
		}
		if checked_arg.type == types.VOID || checked_arg.type == types.INVALID {
			if checked_arg.kind == .Nil_Literal {
				checked_arg.type = pd.variadic_elem if pd.variadic_elem != types.INVALID else types.RAWPTR
			} else {
				diag.add(c.diags, arg.pos, "variadic argument %d has no value", i + 1)
				return nil
			}
		}
		if checked_arg.kind == .String_Literal && checked_arg.type == types.STRING {
			coerce_expr(c, checked_arg, types.CSTRING)
		}
		if types.kind_of(&c.program.types, pd.variadic_elem) == .CString && types.kind_of(&c.program.types, checked_arg.type) == .String {
			saved_iv := checked_arg^
			boxed_iv := new_expr(c)
			boxed_iv^ = saved_iv
			checked_arg.kind = .To_CString
			checked_arg.type = pd.variadic_elem
			checked_arg.left = boxed_iv
			checked_arg.right = nil
			checked_arg.args = nil
		}
		arg_kind := types.kind_of(&c.program.types, checked_arg.type)
		if pd.variadic_elem != types.ANY && !types.is_integer(&c.program.types, checked_arg.type) && arg_kind != .Bool && (arg_kind != .F16 && arg_kind != .F32 && arg_kind != .F64) && arg_kind != .CString && arg_kind != .Pointer && arg_kind != .Rawptr && arg_kind != .Multi_Pointer && arg_kind != .Procedure && arg_kind != .Bit_Set {
			diag.add(c.diags, arg.pos, "variadic argument %d has type %s; variadic arguments must be scalars or pointers", i + 1, type_name(&c.program.types, checked_arg.type))
			return nil
		}
		out.args[target] = checked_arg
	}
	for fi_fill in 0 ..< len(pd.params) {
		if out.args[fi_fill] != nil {
			continue
		}
		fill_t := pd.params[fi_fill]
		fill_expr := new_expr(c)
		fill_expr.pos = e.pos
		fill_expr.type = fill_t
		cl_id_fill := types.find_by_suffix(&c.program.types, "$Source_Code_Location")
		if fill_t == types.CALLER_LOCATION || (cl_id_fill != types.INVALID && fill_t == cl_id_fill) {
			fill_expr.kind = .Caller_Location
			if e.call_loc != nil {
				fill_expr.int_value = u64(e.call_loc.line)
				fill_expr.or_index = e.call_loc.col
				fill_expr.loc_proc = e.call_loc.proc_name
				fill_expr.string_bytes = make([]u8, len(e.call_loc.file))
				copy(fill_expr.string_bytes, e.call_loc.file)
			}
		} else {
			fill_zero_value_expr(c, fill_expr, fill_t)
		}
		out.args[fi_fill] = fill_expr
	}
	if len(pd.returns) > 1 && !allow_multi {
		diag.add(c.diags, e.pos, "procedure returns %d values; cannot use multiple return values as a single expression", len(pd.returns))
		return nil
	}
	return out
}

@(private)
Struct_Layout_State :: enum { Unresolved, InProgress, Done, Failed, Deferred }

@(private)
eval_align_expr :: proc(env: ^Const_Env, e: ^ast.Expr) -> int {
	if e == nil || env == nil {
		return 0
	}
	scratch_al: diag.List
	env_c := env^
	env_c.diags = &scratch_al
	v_al, ok_al := const_eval_expr(&env_c, e, false)
	diag.destroy(&scratch_al)
	if ok_al && types.is_integer(env.tt, v_al.type) {
		return int(v_al.int_value)
	}
	return 0
}

Struct_Layout_Env :: struct {
	const_env: ^Const_Env,
	tt: ^types.Table,
	decls: []ast.Struct_Decl,
	ids: []types.ID,
	state: []Struct_Layout_State,
	union_decls: []ast.Union_Decl,
	union_ids: []types.ID,
	union_state: []Struct_Layout_State,
	diags: ^diag.List,
	final_pass: bool,
}

@(private)
align_up_int :: proc(n, alignment: int) -> int {
	return ((n + alignment - 1) / alignment) * alignment
}

@(private)
type_expr_has_single_upper_unresolved :: proc(tt: ^types.Table, te: ^ast.Type_Expr) -> bool {
	if te == nil {
		return false
	}
	if te.kind == .Named && te.pkg == "" && len(te.name) == 1 && te.name[0] >= 'A' && te.name[0] <= 'Z' {
		if _, ok := type_id_from_name(tt, te.name); !ok {
			if _, sok := types.lookup_subst(tt, te.name); !sok {
				return true
			}
		}
	}
	if type_expr_has_single_upper_unresolved(tt, te.elem) || type_expr_has_single_upper_unresolved(tt, te.key_elem) {
		return true
	}
	for ta in te.type_args {
		if type_expr_has_single_upper_unresolved(tt, ta) {
			return true
		}
	}
	for &pr in te.proc_params {
		if type_expr_has_single_upper_unresolved(tt, pr.type_expr) {
			return true
		}
	}
	for &pr in te.proc_returns {
		if type_expr_has_single_upper_unresolved(tt, pr.type_expr) {
			return true
		}
	}
	for &fld in te.anon_fields {
		if type_expr_has_single_upper_unresolved(tt, fld.type_expr) {
			return true
		}
	}
	for tv in te.anon_variants {
		if type_expr_has_single_upper_unresolved(tt, tv) {
			return true
		}
	}
	return false
}

@(private)
nested_base_name :: proc(name: string) -> (string, bool) #no_bounds_check {
	first_dollar := -1
	for gi := 0; gi < len(name); gi += 1 {
		if name[gi] == '$' { first_dollar = gi; break }
	}
	if first_dollar < 0 {
		return "", false
	}
	nested_at := -1
	for gi := first_dollar; gi + 7 <= len(name); gi += 1 {
		if name[gi] == '$' && name[gi+1] == 'n' && name[gi+2] == 'e' && name[gi+3] == 's' && name[gi+4] == 't' && name[gi+5] == 'e' && name[gi+6] == 'd' { nested_at = gi; break }
	}
	if nested_at < 0 {
		return "", false
	}
	if nested_at == first_dollar {
		return name[:nested_at], true
	}
	return name[first_dollar+1:nested_at], true
}

@(private)
build_nested_indexes :: proc(env: ^Const_Env) -> (nested_plain_entries: [dynamic]int, when_group_index: map[string]int) {
	when_group_index = make(map[string]int, len(env.when_nested_groups))
	for &grp, gi in env.when_nested_groups {
		if _, exists := when_group_index[grp.gname]; !exists {
			when_group_index[grp.gname] = gi
		}
	}
	for &entry, ei in env.entries {
		if entry.decl.when_cond == nil && is_nested_decl_name(entry.decl.name) {
			append(&nested_plain_entries, ei)
		}
	}
	return
}

is_nested_decl_name :: proc(name: string) -> bool #no_bounds_check {
	if strings.contains(name, "__odinc_nested_") {
		return true
	}
	for ci := 0; ci + 7 <= len(name); ci += 1 {
		if name[ci] == '$' && name[ci+1] == 'n' && name[ci+2] == 'e' && name[ci+3] == 's' && name[ci+4] == 't' && name[ci+5] == 'e' && name[ci+6] == 'd' {
			return true
		}
	}
	return false
}

@(private)
layout_struct :: proc(env: ^Struct_Layout_Env, index: int) -> bool {
	if env.ids[index] == types.CALLER_LOCATION {
		env.state[index] = .Done
		return true
	}
	switch env.state[index] {
	case .Done, .Deferred:
		return true
	case .Failed:
		return false
	case .InProgress:
		diag.add(env.diags, env.decls[index].name_pos, "struct '%s' contains itself by value", env.decls[index].name)
		return false
	case .Unresolved:
	}
	env.state[index] = .InProgress

	sd := &env.decls[index]
	id := env.ids[index]
	data := types.struct_data(env.tt, id)
	if len(data.fields) > 0 {
		clear(&data.fields)
	}
	if data.complete {
		data.complete = false
		data.size = 0
		data.align = 0
		info_reset := types.info_of(env.tt, id)
		info_reset.size = 0
		info_reset.align = 0
	}

	new_fields := make([dynamic]types.Field, 0, len(sd.fields))
	defer delete(new_fields)
	offset := 0
	raw_size := 0
	max_align := 1
	for &field in sd.fields {
		for existing in new_fields {
			if existing.name == field.name && field.name != "_" {
				diag.add(env.diags, field.name_pos, "duplicate field '%s' in struct '%s'", field.name, sd.name)
				env.state[index] = .Failed
				return false
			}
		}
		if type_expr_has_single_upper_unresolved(env.tt, field.type_expr) {
			env.state[index] = .Deferred
			return true
		}
		if is_nested_decl_name(sd.name) && type_expr_has_unresolved_named(env.tt, field.type_expr) {
			env.state[index] = .Deferred
			return true
		}
		if !struct_dependencies_ready(env, field.type_expr) {
			env.state[index] = .Unresolved
			return false
		}
		ft, ft_ok := resolve_type_expr(env.tt, field.type_expr, env.diags, "field type")
		data = types.struct_data(env.tt, id)
		if !ft_ok || ft == types.VOID {
			env.state[index] = .Unresolved
			return false
		}
		if !env.final_pass && contains_incomplete_anon(env.tt, ft, 0) {
			env.state[index] = .Deferred
			return true
		}
		info_size := types.size_of(env.tt, ft)
		info_align := types.align_of(env.tt, ft)
		if info_align > max_align {
			max_align = info_align
		}
		field_offset := 0
		if sd.is_raw_union {
			if info_size > raw_size {
				raw_size = info_size
			}
		} else if sd.is_packed {
			field_offset = offset
			offset += info_size
		} else {
			offset = align_up_int(offset, info_align)
			field_offset = offset
			offset += info_size
		}
		append(&new_fields, types.Field{name = field.name, type = ft, offset = field_offset, is_using = field.is_using, is_subtype = field.is_subtype, tag = field.tag})
	}


	if !sd.is_packed {
		if ov_al := eval_align_expr(env.const_env, sd.align_expr); ov_al > max_align {
			max_align = ov_al
		}
	}
	size := align_up_int(raw_size if sd.is_raw_union else offset, max_align)
	if sd.is_packed && !sd.is_raw_union {
		size = offset
		max_align = 1
	}
	data = types.struct_data(env.tt, id)
	data.align_override = eval_align_expr(env.const_env, sd.align_expr) if !sd.is_packed else 0
	clear(&data.fields)
	for nf in new_fields {
		append(&data.fields, nf)
	}
	data.size = size
	data.align = max_align
	data.complete = true
	data.is_raw_union = sd.is_raw_union
	data.is_packed = sd.is_packed
	info := types.info_of(env.tt, id)
	info.size = size
	info.align = max_align
	env.state[index] = .Done
	return true
}

// Ensure struct types used by value (directly or as array elements) are laid out
// before array sizes are computed. Pointers do not require a complete pointee.
@(private)
layout_union :: proc(env: ^Struct_Layout_Env, index: int) -> bool {
	if index < 0 || index >= len(env.union_state) {
		return true
	}
	switch env.union_state[index] {
	case .Done, .Deferred:
		return true
	case .Failed:
		return false
	case .InProgress:
		diag.add(env.diags, env.union_decls[index].name_pos, "union '%s' contains itself by value", env.union_decls[index].name)
		return false
	case .Unresolved:
	}
	env.union_state[index] = .InProgress
	ud := &env.union_decls[index]
	id := env.union_ids[index]
	data := types.union_data(env.tt, id)
	if len(ud.variants) == 0 {
		diag.add(env.diags, ud.name_pos, "union '%s' has no variants", ud.name)
		env.union_state[index] = .Failed
		return false
	}
	max_size := 0
	max_align := 1
	for vte in ud.variants {
		if !struct_dependencies_ready(env, vte) {
			env.union_state[index] = .Failed
			return false
		}
		vt, vt_ok := resolve_type_expr(env.tt, vte, env.diags, "union variant type")
		if !vt_ok || vt == types.INVALID {
			env.union_state[index] = .Failed
			return false
		}
		if ud.shared_nil && !types.type_has_nil(env.tt, vt) {
			diag.add(env.diags, vte.pos, "Each variant of a union with #shared_nil must have a 'nil' value, got %s", types.name_of(env.tt, vt))
			env.union_state[index] = .Failed
			return false
		}
		if vt == id {
			diag.add(env.diags, vte.pos, "union '%s' contains itself by value", ud.name)
			env.union_state[index] = .Failed
			return false
		}
		data = types.union_data(env.tt, id)
		append(&data.variants, vt)
		vinfo_size := types.size_of(env.tt, vt)
		vinfo_align := types.align_of(env.tt, vt)
		if vinfo_size > max_size {
			max_size = vinfo_size
		}
		if vinfo_align > max_align {
			max_align = vinfo_align
		}
	}
	types.finalize_union_layout(env.tt, id, max_size, max_align, ud.no_nil, ud.shared_nil)
	env.union_state[index] = .Done
	return true
}

@(private)
struct_dependencies_ready :: proc(env: ^Struct_Layout_Env, te: ^ast.Type_Expr) -> bool {
	if te == nil {
		return true
	}
	if te.kind == .Pointer {
		return true
	}
	if te.kind == .Array {
		return struct_dependencies_ready(env, te.elem)
	}
	if te.kind == .Anonymous_Struct {
		for &fld in te.anon_fields {
			if !struct_dependencies_ready(env, fld.type_expr) { return false }
		}
		return true
	}
	if te.kind == .Anonymous_Union {
		for vt in te.anon_variants {
			if !struct_dependencies_ready(env, vt) { return false }
		}
		return true
	}
	if te.kind == .Named {
		id := types.find_named(env.tt, te.name)
		for id != types.INVALID && types.is_distinct(env.tt, id) {
			id = types.elem_of(env.tt, id)
		}
		if id != types.INVALID && types.kind_of(env.tt, id) == .Struct && !types.is_enum(env.tt, id) {
			for decl_id, decl_index in env.ids {
				if decl_id == id {
					return layout_struct(env, decl_index)
				}
			}
			return true
		}
		if id != types.INVALID && types.kind_of(env.tt, id) == .Union {
			for decl_id, decl_index in env.union_ids {
				if decl_id == id {
					return layout_union(env, decl_index)
				}
			}
			return true
		}
	}
	return true
}

@(private)
generic_constraint_is_int :: proc(tt: ^types.Table, constraint: string) -> bool {
	if constraint == "" || constraint == "typeid" || constraint == "type" {
		return false
	}
	if tid, ok := type_id_from_name(tt, constraint); ok {
		return types.is_integer(tt, tid)
	}
	return false
}

@(private)
generic_int_type :: proc(tt: ^types.Table, constraint: string) -> types.ID {
	if constraint == "" || constraint == "int" {
		return types.INT
	}
	if tid, ok := type_id_from_name(tt, constraint); ok && types.is_integer(tt, tid) {
		return tid
	}
	return types.INT
}

@(private)
eval_generic_value_arg :: proc(tt: ^types.Table, ta: ^ast.Type_Expr, diags: ^diag.List) -> (val: int, at: types.ID, ok: bool) {
	if ta.kind == .Polymorphic {
		if iv, ok_i := types.lookup_int_subst(tt, ta.name); ok_i {
			return iv, types.INT, true
		}
		dbuf_p := make([]u8, 1 + len(ta.name))
		dbuf_p[0] = '$'
		copy(dbuf_p[1:], ta.name)
		iv2, ok_i2 := types.lookup_int_subst(tt, string(dbuf_p))
		delete(dbuf_p)
		if ok_i2 {
			return iv2, types.INT, true
		}
	}
	if ta.kind == .Named {
		name := ta.name
		if iv, ok_i := types.lookup_int_subst(tt, name); ok_i {
			return iv, types.INT, true
		}
		dbuf := make([]u8, 1 + len(name))
		dbuf[0] = '$'
		copy(dbuf[1:], name)
		iv2, ok_i2 := types.lookup_int_subst(tt, string(dbuf))
		delete(dbuf)
		if ok_i2 {
			return iv2, types.INT, true
		}
		if tt.array_len_consts != nil {
			if iv3, ok_i3 := tt.array_len_consts[name]; ok_i3 {
				return iv3, types.INT, true
			}
		}
	}
	if ta.kind == .Expr_Arg && ta.const_expr != nil {
		if v, vok := eval_array_len_expr2(tt, ta.const_expr, &tt.array_len_consts); vok {
			return v, types.INT, true
		}
		saved := len(diags.items)
		env := Const_Env{tt = tt, diags = diags}
		cv, cv_ok := const_eval_expr(&env, ta.const_expr, false)
		if cv_ok && types.is_integer(tt, cv.type) {
			return int(cv.int_value), cv.type, true
		}
		resize(&diags.items, saved)
	}
	return 0, types.INVALID, false
}

@(private)
generic_field_type_complete :: proc(tt: ^types.Table, ft: types.ID, depth: int) -> bool {
	if depth > 8 || ft == types.INVALID {
		return true
	}
	k := types.kind_of(tt, ft)
	if k == .Struct {
		return types.struct_data(tt, ft).complete
	}
	if k == .Array || k == .Slice || k == .Dynamic || k == .Soa || types.is_distinct(tt, ft) {
		return generic_field_type_complete(tt, types.elem_of(tt, ft), depth + 1)
	}
	return true
}

@(private)
compute_generic_struct_layout :: proc(tt: ^types.Table, tmpl: ^types.Generic_Struct_Info, id: types.ID, diags: ^diag.List) -> (ok: bool, complete: bool) {
	data := types.struct_data(tt, id)
	resize(&data.fields, 0)
	offset := 0
	raw_size := 0
	max_align := 1
	ok = true
	complete = true
	for &field in tmpl.fields {
		ft, ft_ok := resolve_type_expr(tt, field.type_expr, diags, "field type")
		if !ft_ok || ft == types.INVALID || ft == types.VOID {
			ok = false
			break
		}
		if ft == id {
			diag.add(diags, field.type_expr.pos, "struct '%s' contains itself by value", tmpl.name)
			ok = false
			break
		}
		if !generic_field_type_complete(tt, ft, 0) {
			complete = false
		}
		data = types.struct_data(tt, id)
		for existing in data.fields {
			if existing.name == field.name && field.name != "_" {
				diag.add(diags, field.type_expr.pos, "duplicate field '%s' in struct '%s'", field.name, tmpl.name)
				ok = false
				break
			}
		}
		if !ok {
			break
		}
		finfo_size := types.size_of(tt, ft)
		finfo_align := types.align_of(tt, ft)
		if finfo_align > max_align {
			max_align = finfo_align
		}
		field_offset := 0
		if tmpl.is_raw_union {
			if finfo_size > raw_size {
				raw_size = finfo_size
			}
		} else if tmpl.is_packed {
			field_offset = offset
			offset += finfo_size
		} else {
			offset = align_up_int(offset, finfo_align)
			field_offset = offset
			offset += finfo_size
		}
		data = types.struct_data(tt, id)
		append(&data.fields, types.Field{name = field.name, type = ft, offset = field_offset, is_using = field.is_using, is_subtype = field.is_subtype, tag = field.tag})
	}
	if !tmpl.is_packed && tmpl.align_val > max_align {
		max_align = tmpl.align_val
	}
	size := align_up_int(raw_size if tmpl.is_raw_union else offset, max_align)
	if tmpl.is_packed && !tmpl.is_raw_union {
		size = offset
		max_align = 1
	}
	data = types.struct_data(tt, id)
	data.size = size
	data.align = max_align
	data.complete = ok && complete
	data.is_raw_union = tmpl.is_raw_union
	data.is_packed = tmpl.is_packed
	data.align_override = tmpl.align_val if !tmpl.is_packed else 0
	info := types.info_of(tt, id)
	info.size = size
	info.align = max_align
	return ok, complete
}

instantiate_generic_struct :: proc(tt: ^types.Table, te: ^ast.Type_Expr, diags: ^diag.List, infer_from_substs: bool = false) -> (types.ID, bool) {
	if call_base_name(te.name) == "type_elem_type" && len(te.type_args) == 1 {
		inner_id, inner_ok := resolve_type_expr(tt, te.type_args[0], diags, "type_elem_type")
		if !inner_ok {
			return types.INVALID, false
		}
		return types.elem_of(tt, inner_id), true
	}
	{
		base_titu := call_base_name(te.name)
		if len(te.type_args) == 1 && (base_titu == "type_integer_to_unsigned" || base_titu == "type_unsigned_to_integer" || base_titu == "type_base_type" || base_titu == "type_core_type" || base_titu == "type_bit_set_elem_type") {
			inner_id, inner_ok := resolve_type_expr(tt, te.type_args[0], diags, base_titu)
			if !inner_ok {
				return types.INVALID, false
			}
			if base_titu == "type_base_type" || base_titu == "type_core_type" {
				for types.is_distinct(tt, inner_id) {
					inner_id = types.elem_of(tt, inner_id)
				}
				return inner_id, true
			}
			if base_titu == "type_bit_set_elem_type" {
				if types.kind_of(tt, inner_id) == .Bit_Set {
					return types.elem_of(tt, inner_id), true
				}
				return types.INVALID, false
			}
			k_titu := types.kind_of(tt, inner_id)
			if base_titu == "type_integer_to_unsigned" {
				#partial switch k_titu {
				case .I8: return types.U8, true
				case .I16: return types.U16, true
				case .I32: return types.U32, true
				case .I64, .Int: return types.U64, true
				case .I128: return types.U128, true
				case .U8, .U16, .U32, .U64, .U128: return inner_id, true
				}
			} else {
				#partial switch k_titu {
				case .U8: return types.I8, true
				case .U16: return types.I16, true
				case .U32: return types.U32, true
				case .U64: return types.I64, true
				case .U128: return types.I128, true
				case .I8, .I16, .I32, .I64, .Int, .I128: return inner_id, true
				}
			}
			return types.INVALID, false
		}
	}
	tmpl_idx := -1
	for g, i in tt.generic_structs {
		if g.name == te.name {
			tmpl_idx = i
			break
		}
	}
	if tmpl_idx < 0 {
		for g, i in tt.generic_structs {
			if same_base_name(g.name, te.name) {
				tmpl_idx = i
				break
			}
		}
	}
	if tmpl_idx < 0 {
		diag.add(diags, te.pos, "unknown generic type '%s'", te.name)
		return types.INVALID, false
	}
	tmpl := &tt.generic_structs[tmpl_idx]
	nparams := len(tmpl.poly_names)
	if len(te.type_args) > nparams {
		diag.add(diags, te.pos, "generic type '%s' expects %d type argument(s), got %d", te.name, nparams, len(te.type_args))
		return types.INVALID, false
	}
	bounds := make([]types.ID, nparams)
	defer delete(bounds)
	int_bounds := make([]int, nparams)
	defer delete(int_bounds)
	int_types := make([]types.ID, nparams)
	defer delete(int_types)
	has_int := make([]bool, nparams)
	defer delete(has_int)
	for ta, i in te.type_args {
		constraint := ""
		if i < len(tmpl.poly_constraints) {
			constraint = tmpl.poly_constraints[i]
		}
		if ta.kind == .Named && len(ta.name) > 1 && ta.name[0] == '.' {
			constraint_gs := constraint
			if constraint_gs == "" || tt.enum_member_values == nil {
				diag.add(diags, ta.pos, "implicit selector type argument requires a constrained parameter")
				return types.INVALID, false
			}
			key_gs := make([dynamic]u8, 0, len(constraint_gs) + 1 + len(ta.name))
			for ch_gs in 0 ..< len(constraint_gs) { append(&key_gs, constraint_gs[ch_gs]) }
			append(&key_gs, '.')
			for ch_gs2 in 1 ..< len(ta.name) { append(&key_gs, ta.name[ch_gs2]) }
			mv_gs, mv_gs_ok := tt.enum_member_values[string(key_gs[:])]
			delete(key_gs)
			if !mv_gs_ok {
				diag.add(diags, ta.pos, "enum '%s' has no member '%s'", constraint_gs, ta.name[1:])
				return types.INVALID, false
			}
			int_bounds[i] = int(i64(mv_gs))
			if eid_gs := types.find_named(tt, constraint_gs); eid_gs != types.INVALID {
				int_types[i] = eid_gs
			} else {
				int_types[i] = types.INT
			}
			has_int[i] = true
			bounds[i] = types.INVALID
			continue
		}
		if generic_constraint_is_int(tt, constraint) {
			val, vt, vok := eval_generic_value_arg(tt, ta, diags)
			if !vok {
				diag.add(diags, ta.pos, "generic type '%s' argument %d must be a constant integer", te.name, i + 1)
				return types.INVALID, false
			}
			has_int[i] = true
			int_bounds[i] = val
			if types.is_integer(tt, vt) {
				int_types[i] = vt
			} else {
				int_types[i] = generic_int_type(tt, constraint)
			}
			bounds[i] = types.INVALID
			continue
		}
		if ta.kind == .Expr_Arg && ta.const_expr != nil {
			scratch_ta: diag.List
			tid_ta, tid_ta_ok := resolve_type_arg(tt, ta.const_expr, &scratch_ta, "type argument")
			diag.destroy(&scratch_ta)
			if tid_ta_ok && tid_ta != types.INVALID && tid_ta != types.VOID {
				bounds[i] = tid_ta
				continue
			}
			val, vt, vok := eval_generic_value_arg(tt, ta, diags)
			if vok && vt == types.TYPEID {
				bounds[i] = types.ID(val)
				continue
			}
			diag.add(diags, ta.pos, "unknown generic type argument for '%s'", te.name)
			return types.INVALID, false
		}
		bt, bt_ok := resolve_type_expr(tt, ta, diags, "type argument")
		if !bt_ok || bt == types.INVALID || bt == types.VOID {
			return types.INVALID, false
		}
		bounds[i] = bt
	}
	for i in len(te.type_args) ..< nparams {
		def_gs: ^ast.Expr = nil
		if i < len(tmpl.poly_defaults) {
			def_gs = tmpl.poly_defaults[i]
		}
		if infer_from_substs {
			// Inside an active instantiation, a bare generic type name takes
			// its arguments from the substitutions in scope (e.g. a nested
			// struct Tagged($E) referenced as `Tagged` in the enclosing
			// generic proc body).
			pn_i := tmpl.poly_names[i]
			if sid_i, sok_i := types.lookup_subst(tt, pn_i); sok_i {
				bounds[i] = sid_i
				continue
			}
			if iv_i, iok_i := types.lookup_int_subst(tt, pn_i); iok_i {
				has_int[i] = true
				int_bounds[i] = iv_i
				it_i: types.ID = types.INT
				if it_i2, it_ok_i := types.lookup_int_subst_type(tt, pn_i); it_ok_i { it_i = it_i2 }
				int_types[i] = it_i
				bounds[i] = types.INVALID
				continue
			}
		}
		if def_gs == nil {
			diag.add(diags, te.pos, "generic type '%s' expects %d type argument(s), got %d", te.name, nparams, len(te.type_args))
			return types.INVALID, false
		}
		constraint := ""
		if i < len(tmpl.poly_constraints) {
			constraint = tmpl.poly_constraints[i]
		}
		if generic_constraint_is_int(tt, constraint) {
			tmp_te := ast.Type_Expr{kind = .Expr_Arg, pos = def_gs.pos, const_expr = def_gs}
			val, vt, vok := eval_generic_value_arg(tt, &tmp_te, diags)
			if !vok {
				diag.add(diags, te.pos, "generic type '%s' argument %d has no valid default", te.name, i)
				return types.INVALID, false
			}
			has_int[i] = true
			int_bounds[i] = val
			int_types[i] = vt if types.is_integer(tt, vt) else generic_int_type(tt, constraint)
			bounds[i] = types.INVALID
			continue
		}
		scratch_gs2: diag.List
		if tid_gs, tid_gs_ok := resolve_type_arg(tt, def_gs, &scratch_gs2, "default type argument"); tid_gs_ok && tid_gs != types.INVALID && tid_gs != types.VOID {
			bounds[i] = tid_gs
			diag.destroy(&scratch_gs2)
			continue
		}
		diag.destroy(&scratch_gs2)
		scratch_gs3: diag.List
		env_gs3 := Const_Env{tt = tt, diags = &scratch_gs3}
		cv_gs3, cv_gs3_ok := const_eval_expr(&env_gs3, def_gs, false)
		diag.destroy(&scratch_gs3)
		if !cv_gs3_ok {
			diag.add(diags, te.pos, "generic type '%s' argument %d has no valid default", te.name, i)
			return types.INVALID, false
		}
		if types.is_integer(tt, cv_gs3.type) {
			has_int[i] = true
			int_bounds[i] = int(cv_gs3.int_value)
			int_types[i] = cv_gs3.type
			bounds[i] = types.INVALID
		} else if cv_gs3.type == types.TYPEID {
			bounds[i] = types.ID(cv_gs3.int_value)
		} else {
			diag.add(diags, te.pos, "generic type '%s' argument %d has no valid default", te.name, i)
			return types.INVALID, false
		}
	}
	for gi in 0 ..< len(tt.generic_insts) {
		inst := &tt.generic_insts[gi]
		if inst.name != te.name || len(inst.bounds) != nparams || len(inst.int_bounds) != nparams {
			continue
		}
		same := true
		for i in 0 ..< nparams {
			if inst.bounds[i] != bounds[i] || inst.int_bounds[i] != int_bounds[i] {
				same = false
				break
			}
		}
		if same {
			// A recursive reference (normally through a pointer) while the
			// layout is being computed must not re-enter layout computation.
			// By-value self references are rejected by the field-type check
			// in compute_generic_struct_layout.
			return inst.id, true
		}
	}
	name_buf := make([dynamic]u8, 0, len(te.name) + 16)
	defer delete(name_buf)
	for i in 0 ..< len(te.name) {
		append(&name_buf, te.name[i])
	}
	append(&name_buf, '$')
	for i in 0 ..< nparams {
		if i > 0 {
			append(&name_buf, ',')
		}
		if has_int[i] {
			v := int_bounds[i]
			if v < 0 {
				append(&name_buf, '-')
				v = -v
			}
			digits: [16]u8
			nd := 0
			if v == 0 {
				append(&name_buf, '0')
			} else {
				for v > 0 {
					digits[nd] = u8('0' + v % 10)
					nd += 1
					v /= 10
				}
				for di := nd - 1; di >= 0; di -= 1 {
					append(&name_buf, digits[di])
				}
			}
		} else {
			bn := types.name_of(tt, bounds[i])
			for j in 0 ..< len(bn) {
				append(&name_buf, bn[j])
			}
		}
	}
	id := types.add_struct_placeholder(tt, string(name_buf[:]))
	inst_idx := len(tt.generic_insts)
	bounds_copy := make([]types.ID, nparams)
	copy(bounds_copy, bounds)
	int_bounds_copy := make([]int, nparams)
	copy(int_bounds_copy, int_bounds)
	append(&tt.generic_insts, types.Generic_Instantiation{name = te.name, bounds = bounds_copy, int_bounds = int_bounds_copy, id = id, in_progress = true})
	saved_names_len := len(tt.subst_names)
	saved_ids_len := len(tt.subst_ids)
	saved_int_names_gs := len(tt.int_subst_names)
	saved_int_types_gs := len(tt.int_subst_types)
	saved_int_values_gs := len(tt.int_subst_values)
	for n, i in tmpl.poly_names {
		if has_int[i] {
			types.push_int_subst(tt, n, int_types[i], int_bounds[i])
		} else {
			append(&tt.subst_names, n)
			append(&tt.subst_ids, bounds[i])
		}
	}
	{
		ok_c, complete_c := compute_generic_struct_layout(tt, tmpl, id, diags)
		resize(&tt.subst_names, saved_names_len)
		resize(&tt.subst_ids, saved_ids_len)
		resize(&tt.int_subst_names, saved_int_names_gs)
		resize(&tt.int_subst_types, saved_int_types_gs)
		resize(&tt.int_subst_values, saved_int_values_gs)
		tt.generic_insts[inst_idx].in_progress = !complete_c
		if !ok_c {
			tt.generic_insts[inst_idx].name = ""
			tt.generic_insts[inst_idx].bounds = nil
			tt.generic_insts[inst_idx].int_bounds = nil
			return types.INVALID, false
		}
		return id, true
	}
}

@(private)
infer_default_param_type :: proc(tt: ^types.Table, e: ^ast.Expr, diags: ^diag.List, param_pos: int, param_name: string, program: ^checked.Program = nil, ck: ^Checker = nil) -> (types.ID, bool) {
	if e == nil {
		return types.INVALID, false
	}
	#partial switch e.kind {
	case .Int_Literal:
		return types.INT, true
	case .Float_Literal:
		return types.F64, true
	case .Bool_Literal:
		return types.BOOL, true
	case .String_Literal:
		return types.STRING, true
	case .Char_Literal:
		return types.RUNE, true
	case .Caller_Location:
		return types.CALLER_LOCATION, true
	case .Ident:
		if ck != nil && ck.const_env != nil {
			if ci_idp := find_const(ck.const_env, e.name); ci_idp >= 0 {
				if resolve_const(ck.const_env, ci_idp) {
					return ck.const_env.entries[ci_idp].value.type, true
				}
				// Full evaluation may fail (e.g. large struct consts with slice
				// fields); the declared literal type is enough for inference.
				decl_e_idp := ck.const_env.entries[ci_idp].decl.expr
				if decl_e_idp != nil {
					if decl_e_idp.type_expr != nil && (decl_e_idp.kind == .Struct_Literal || decl_e_idp.kind == .Array_Literal) {
						if tid_d_idp, ok_d_idp := resolve_type_expr(tt, decl_e_idp.type_expr, diags, "default parameter type"); ok_d_idp && tid_d_idp != types.INVALID {
							return tid_d_idp, true
						}
					}
					if decl_e_idp.kind == .Struct_Literal && decl_e_idp.name != "" {
						if tid_d2_idp := types.find_named(tt, decl_e_idp.name); tid_d2_idp != types.INVALID {
							return tid_d2_idp, true
						}
					}
				}
			}
		}
		if tt.array_len_consts != nil {
			if _, ok := tt.array_len_consts[e.name]; ok {
				return types.INT, true
			}
		}
		if program != nil {
			if gi := find_global(program, e.name); gi >= 0 {
				return program.globals[gi].type, true
			}
		}
		if ck != nil {
			for &gd_fg in ck.file_globals {
				if gd_fg.name == e.name {
					if gd_fg.type_expr != nil {
						return resolve_type_expr(tt, gd_fg.type_expr, diags, "global type")
					}
					if gd_fg.expr != nil && gd_fg.expr.type_expr != nil {
						return resolve_type_expr(tt, gd_fg.expr.type_expr, diags, "global type")
					}
				}
			}
		}
	case .Address_Of:
		if program != nil && e.left != nil && e.left.kind == .Ident {
			if gi := find_global(program, e.left.name); gi >= 0 {
				return types.add_pointer(tt, program.globals[gi].type), true
			}
		}
	case .Call:
		cb_dc := call_base_name(e.name)
		if cb_dc == "" && e.left != nil {
			cb_dc = call_base_name(e.left.name)
		}
		if tid_dc, tid_dc_ok := type_id_from_name(tt, cb_dc); tid_dc_ok {
			return tid_dc, true
		}
		if tt.array_len_consts != nil {
			amap := tt.array_len_consts
			if _, ok := eval_array_len_expr2(tt, e, &amap); ok {
				return types.INT, true
			}
		}
	case .Binary:
		if ck != nil && ck.const_env != nil {
			saved_bd := len(diags.items)
			if cv_bd, cv_bd_ok := const_eval_expr(ck.const_env, e, false); cv_bd_ok && cv_bd.type != types.INVALID {
				resize(&diags.items, saved_bd)
				return cv_bd.type, true
			}
			resize(&diags.items, saved_bd)
		}
		if tt.array_len_consts != nil {
			amap := tt.array_len_consts
			if _, ok := eval_array_len_expr2(tt, e, &amap); ok {
				return types.INT, true
			}
		}
	case .Field:
		if e.left != nil && e.left.kind == .Ident && e.left.name == "context" && e.name == "random_generator" {
			if aid := types.find_named(tt, "Random_Generator"); aid != types.INVALID {
				return aid, true
			}
			if aid := types.find_by_suffix(tt, "$Random_Generator"); aid != types.INVALID {
				return aid, true
			}
		}
		if e.left != nil && e.left.kind == .Ident && e.left.name == "context" && (e.name == "allocator" || e.name == "temp_allocator") {
			if aid := types.find_named(tt, "Allocator"); aid != types.INVALID {
				return aid, true
			}
			if aid := types.find_by_suffix(tt, "$Allocator"); aid != types.INVALID {
				return aid, true
			}
		}
	case .Unary:
		if e.unary_op == .Neg && e.left != nil && e.left.kind == .Int_Literal {
			return types.INT, true
		}
		if e.unary_op == .Neg && e.left != nil && e.left.kind == .Float_Literal {
			return types.F64, true
		}
		if ck != nil && ck.const_env != nil {
			saved_ud := len(diags.items)
			if cv_ud, cv_ud_ok := const_eval_expr(ck.const_env, e, false); cv_ud_ok && cv_ud.type != types.INVALID {
				resize(&diags.items, saved_ud)
				return cv_ud.type, true
			}
			resize(&diags.items, saved_ud)
		}
		if tt.array_len_consts != nil {
			amap := tt.array_len_consts
			if _, ok := eval_array_len_expr2(tt, e, &amap); ok {
				return types.INT, true
			}
		}
	}
	if e.kind == .Struct_Literal || e.kind == .Set_Literal || e.kind == .Array_Literal {
		if e.type_expr != nil {
			scratch_d: diag.List
			tid, tid_ok := resolve_type_expr(tt, e.type_expr, &scratch_d, "parameter type")
			diag.destroy(&scratch_d)
			if tid_ok && tid != types.INVALID {
				return tid, true
			}
		}
		if e.name != "" {
			if tid := types.find_named(tt, e.name); tid != types.INVALID {
				return tid, true
			}
		}
	}
	if ck != nil {
		saved_diags := len(diags.items)
		ce := check_expr(ck, e, false)
		if ce != nil && ce.type != types.INVALID && ce.type != types.VOID {
			resize(&diags.items, saved_diags)
			return ce.type, true
		}
		resize(&diags.items, saved_diags)
	}
	diag.add(diags, param_pos, "cannot infer type of parameter '%s' from its default value; add an explicit type", param_name)
	return types.INVALID, false
}

@(private)
eval_array_len_expr :: proc(e: ^ast.Expr, consts: ^map[string]int) -> (int, bool) {
	if e == nil {
		return 0, false
	}
	#partial switch e.kind {
	case .Int_Literal:
		return int(e.int_value), true
	case .Char_Literal:
		return int(e.int_value), true
	case .Ident:
		if consts == nil {
			return 0, false
		}
		v, ok := consts^[e.name]
		return v, ok
	case .Unary:
		v, ok := eval_array_len_expr(e.left, consts)
		if !ok {
			return 0, false
		}
		if e.unary_op == .Neg {
			return -v, true
		}
	case .Binary:
		lv, lok := eval_array_len_expr(e.left, consts)
		rv, rok := eval_array_len_expr(e.right, consts)
		if !lok || !rok {
			return 0, false
		}
		#partial switch e.binary_op {
		case .Add: return lv + rv, true
		case .Sub: return lv - rv, true
		case .Mul: return lv * rv, true
		case .Quo:
			if rv == 0 { return 0, false }
			return lv / rv, true
		case .Rem:
			if rv == 0 { return 0, false }
			return lv % rv, true
		case .Shl:
			if rv < 0 || rv >= 63 { return 0, false }
			return lv << uint(rv), true
		case .Shr:
			if rv < 0 || rv >= 63 { return 0, false }
			return lv >> uint(rv), true
		case .And: return lv & rv, true
		case .Or: return lv | rv, true
		case .Xor: return lv ~ rv, true
		case .AndNot: return lv &~ rv, true
		}
	}
	return 0, false
}

@(private)
when_operand_key2 :: proc(tt: ^types.Table, e: ^ast.Expr, consts: ^map[string]int) -> (string, bool) {
	if e == nil {
		return "", false
	}
	#partial switch e.kind {
	case .Ident:
		switch e.name {
		case "ODIN_ARCH": return "amd64", true
		case "ODIN_OS": return "linux", true
		case "ODIN_ENDIAN": return "Little", true
		case "ODIN_NO_RTTI": return "false", true
		case "ODIN_PLATFORM_SUBTARGET": return "Default", true
		}
		if consts != nil {
			if v, ok := consts^[e.name]; ok {
				return fmt_sint(v), true
			}
		}
		return "", false
	case .Implicit_Selector:
		lowered := make([]u8, len(e.name))
		for ch, ci in e.name {
			lowered[ci] = u8(ch) if (ch < 'A' || ch > 'Z') else u8(ch + 32)
		}
		return string(lowered), true
	case .Int_Literal:
		return fmt_sint(int(e.int_value)), true
	case .Bool_Literal:
		return "true" if e.bool_value else "false", true
	case .Call:
		if (e.name == "size_of" || e.name == "align_of") && len(e.args) == 1 {
			if v, vok := eval_array_len_expr2(tt, e, consts); vok {
				return fmt_sint(v), true
			}
		}
		return "", false
	case .Binary:
		if v, vok := eval_array_len_expr2(tt, e, consts); vok {
			return fmt_sint(v), true
		}
		return "", false
	case .Unary:
		if v, vok := eval_array_len_expr2(tt, e, consts); vok {
			return fmt_sint(v), true
		}
		return "", false
	}
	return "", false
}

@(private)
fmt_sint :: proc(v: int) -> string {
	if v == 0 {
		return "0"
	}
	neg := v < 0
	uv := u64(v) if v >= 0 else u64(-v)
	digits: [20]u8
	nd := 0
	for uv > 0 {
		digits[nd] = u8('0' + uv % 10)
		nd += 1
		uv /= 10
	}
	out := make([]u8, nd + (1 if neg else 0))
	oi := 0
	if neg {
		out[oi] = '-'
		oi += 1
	}
	for di := nd - 1; di >= 0; di -= 1 {
		out[oi] = digits[di]
		oi += 1
	}
	return string(out)
}

@(private)
eval_bool_expr2 :: proc(tt: ^types.Table, e: ^ast.Expr, consts: ^map[string]int) -> (bool, bool) {
	if e == nil {
		return false, false
	}
	#partial switch e.kind {
	case .Bool_Literal:
		return e.bool_value, true
	case .Call:
		callee_hf := e.name
		if callee_hf == "" && e.left != nil {
			callee_hf = e.left.name
		}
		if call_base_name(callee_hf) == "has_target_feature" && len(e.args) == 1 {
			if e.args[0].kind == .String_Literal {
				return target_feature_present(string(e.args[0].string_bytes)), true
			}
			if e.args[0].kind == .Ident && tt.string_consts != nil {
				if feat_b, feat_b_ok := tt.string_consts[e.args[0].name]; feat_b_ok {
					return target_feature_present(feat_b), true
				}
			}
		}
		return false, false
	case .Unary:
		if e.unary_op == .Not {
			v, vok := eval_bool_expr2(tt, e.left, consts)
			return !v, vok
		}
	case .Binary:
		#partial switch e.binary_op {
		case .LAnd:
			lv, lok := eval_bool_expr2(tt, e.left, consts)
			rv, rok := eval_bool_expr2(tt, e.right, consts)
			return lv && rv, lok && rok
		case .LOr:
			lv, lok := eval_bool_expr2(tt, e.left, consts)
			rv, rok := eval_bool_expr2(tt, e.right, consts)
			return lv || rv, lok && rok
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			lk, lok := when_operand_key2(tt, e.left, consts)
			rk, rok := when_operand_key2(tt, e.right, consts)
			if lok && rok {
				eq := lk == rk
				#partial switch e.binary_op {
				case .Eq: return eq, true
				case .Ne: return !eq, true
				}
				// Numeric comparison when both keys parse as ints.
				lv, lv_ok := eval_array_len_expr2(tt, e.left, consts)
				rv, rv_ok := eval_array_len_expr2(tt, e.right, consts)
				if lv_ok && rv_ok {
					#partial switch e.binary_op {
					case .Lt: return lv < rv, true
					case .Le: return lv <= rv, true
					case .Gt: return lv > rv, true
					case .Ge: return lv >= rv, true
					}
				}
				return false, false
			}
			lv, lv_ok := eval_array_len_expr2(tt, e.left, consts)
			rv, rv_ok := eval_array_len_expr2(tt, e.right, consts)
			if lv_ok && rv_ok {
				#partial switch e.binary_op {
				case .Eq: return lv == rv, true
				case .Ne: return lv != rv, true
				case .Lt: return lv < rv, true
				case .Le: return lv <= rv, true
				case .Gt: return lv > rv, true
				case .Ge: return lv >= rv, true
				}
			}
			return false, false
		}
	case .Ident:
		if consts != nil {
			if v, ok := consts^[e.name]; ok {
				return v != 0, true
			}
		}
	}
	return false, false
}

@(private)
eval_array_len_expr2 :: proc(tt: ^types.Table, e: ^ast.Expr, consts: ^map[string]int) -> (int, bool) {
	if e == nil {
		return 0, false
	}
	#partial switch e.kind {
	case .Call:
		callee_name_e2 := e.name
		if callee_name_e2 == "" && e.left != nil {
			callee_name_e2 = e.left.name
		}
		if (callee_name_e2 == "len" || callee_name_e2 == "cap") && len(e.args) == 1 {
			arg_al := e.args[0]
			callee_al := ""
			if arg_al.kind == .Deref && arg_al.left != nil && arg_al.left.kind == .Call {
				callee_al = arg_al.left.name
				if callee_al == "" && arg_al.left.left != nil {
					callee_al = arg_al.left.left.name
				}
			}
			if arg_al.kind == .Deref && arg_al.left != nil && arg_al.left.kind == .Call && call_base_name(callee_al) == "type_soa_field_sizes" && len(arg_al.left.args) == 1 {
				scratch_al: diag.List
				tid_al, tid_al_ok := resolve_type_arg(tt, arg_al.left.args[0], &scratch_al, "len")
				diag.destroy(&scratch_al)
				if tid_al_ok {
					if fc_al, fc_al_ok := soa_elem_field_count(tt, tid_al); fc_al_ok {
						return fc_al, true
					}
				}
			}
			if arg_al.kind == .String_Literal {
				return len(arg_al.string_bytes), true
			}
			if arg_al.kind == .Ident && consts != nil {
				if gv_al, gv_al_ok := consts^[arg_al.name]; gv_al_ok {
					return gv_al, true
				}
			}
			if arg_al.kind == .Ident && tt.const_array_lens != nil {
				if lv_al, lv_ok_al := tt.const_array_lens[arg_al.name]; lv_ok_al {
					return lv_al, true
				}
				dbuf2_al := make([]u8, 1 + len(arg_al.name))
				dbuf2_al[0] = '$'
				copy(dbuf2_al[1:], arg_al.name)
				if lv2_al, lv2_ok_al := tt.const_array_lens[string(dbuf2_al)]; lv2_ok_al {
					delete(dbuf2_al)
					return lv2_al, true
				}
				delete(dbuf2_al)
				for ci2_al := len(arg_al.name) - 1; ci2_al >= 0; ci2_al -= 1 {
					if arg_al.name[ci2_al] == '$' {
						if lv3_al, lv3_ok_al := tt.const_array_lens[arg_al.name[ci2_al + 1:]]; lv3_ok_al {
							return lv3_al, true
						}
						break
					}
				}
			}
			if arg_al.kind == .Ident {
				scratch_al2: diag.List
				if tid_al2, tid_al2_ok := resolve_type_arg(tt, arg_al, &scratch_al2, "len"); tid_al2_ok {
					diag.destroy(&scratch_al2)
					at_al := tid_al2
					if types.kind_of(tt, at_al) == .Pointer {
						at_al = types.elem_of(tt, at_al)
					}
					if types.kind_of(tt, at_al) == .Array {
						return types.info_of(tt, at_al).array_len, true
					}
					if types.is_enum(tt, at_al) && tt.enum_member_values != nil {
						prefix_al := fmt.aprintf("%s.", types.name_of(tt, at_al))
						count_al := 0
						for key_al in tt.enum_member_values {
							if len(key_al) > len(prefix_al) && key_al[:len(prefix_al)] == prefix_al {
								count_al += 1
							}
						}
						if count_al > 0 {
							return count_al, true
						}
					}
				} else {
					diag.destroy(&scratch_al2)
				}
			}
		}
		if (callee_name_e2 == "count_ones" || callee_name_e2 == "count_zeros" || callee_name_e2 == "count_leading_zeros" || callee_name_e2 == "count_trailing_zeros") && len(e.args) == 1 {
			av_e2, av_e2_ok := eval_array_len_expr2(tt, e.args[0], consts)
			if !av_e2_ok {
				return 0, false
			}
			pop_e2: int = 0
			for vv_e2 := u64(av_e2); vv_e2 != 0; {
				vv_e2 &= vv_e2 - 1
				pop_e2 += 1
			}
			if callee_name_e2 == "count_ones" { return pop_e2, true }
			if callee_name_e2 == "count_zeros" { return 64 - pop_e2, true }
			if callee_name_e2 == "count_leading_zeros" {
				if av_e2 == 0 { return 64, true }
				lz_e2: int = 0
				vv2_e2 := u64(av_e2)
				for (vv2_e2 & (u64(1) << 63)) == 0 {
					vv2_e2 <<= 1
					lz_e2 += 1
				}
				return lz_e2, true
			}
			if av_e2 == 0 { return 64, true }
			tz_e2: int = 0
			vv3_e2 := u64(av_e2)
			for (vv3_e2 & 1) == 0 {
				vv3_e2 >>= 1
									tz_e2 += 1
			}
			return tz_e2, true
		}
		if (callee_name_e2 == "min" || callee_name_e2 == "max" || callee_name_e2 == "__builtin$min" || callee_name_e2 == "__builtin$max") && len(e.args) >= 1 {
			mm_val, mm_ok := eval_array_len_expr2(tt, e.args[0], consts)
			if !mm_ok {
				return 0, false
			}
			mm_is_max := callee_name_e2 == "max" || callee_name_e2 == "__builtin$max"
			for mm_i in 1 ..< len(e.args) {
				mm_v, mm_v_ok := eval_array_len_expr2(tt, e.args[mm_i], consts)
				if !mm_v_ok {
					return 0, false
				}
				if mm_is_max {
					if mm_v > mm_val { mm_val = mm_v }
				} else if mm_v < mm_val { mm_val = mm_v }
			}
			return mm_val, true
		}
		if (callee_name_e2 == "size_of" || callee_name_e2 == "align_of") && len(e.args) == 1 {
			scratch_d: diag.List
			tid, tid_ok := resolve_type_arg(tt, e.args[0], &scratch_d, e.name)
			diag.destroy(&scratch_d)
			if !tid_ok {
				return 0, false
			}
			bt_sz := strip_distinct_id(tt, tid)
			if types.kind_of(tt, bt_sz) == .Struct && !types.struct_data(tt, bt_sz).complete {
				return 0, false
			}
			if callee_name_e2 == "size_of" {
				return types.size_of(tt, tid), true
			}
			return types.align_of(tt, tid), true
		}
		if len(e.args) == 1 && callee_name_e2 != "" {
			if tid_c, tid_c_ok := type_id_from_name(tt, callee_name_e2); tid_c_ok && types.is_integer(tt, tid_c) {
				if iv_c, iv_c_ok := eval_array_len_expr2(tt, e.args[0], consts); iv_c_ok {
					return iv_c, true
				}
			}
		}
		return 0, false
	case .Ternary:
		if bv, bv_ok := eval_bool_expr2(tt, e.left, consts); bv_ok {
			return eval_array_len_expr2(tt, e.right if bv else e.low, consts)
		}
		if e.left != nil && e.left.kind == .Bool_Literal {
			return eval_array_len_expr2(tt, e.right if e.left.bool_value else e.low, consts)
		}
		return 0, false
	case .Binary:
		lv, lok := eval_array_len_expr2(tt, e.left, consts)
		rv, rok := eval_array_len_expr2(tt, e.right, consts)
		if !lok || !rok {
			return 0, false
		}
		#partial switch e.binary_op {
		case .Add: return lv + rv, true
		case .Sub: return lv - rv, true
		case .Mul: return lv * rv, true
		case .Quo:
			if rv == 0 { return 0, false }
			return lv / rv, true
		case .Rem:
			if rv == 0 { return 0, false }
			return lv % rv, true
		case .Shl:
			if rv < 0 || rv >= 63 { return 0, false }
			return lv << uint(rv), true
		case .Shr:
			if rv < 0 || rv >= 63 { return 0, false }
			return lv >> uint(rv), true
		case .And: return lv & rv, true
		case .Or: return lv | rv, true
		case .Xor: return lv ~ rv, true
		case .AndNot: return lv &~ rv, true
		}
		return 0, false
	}
	if e.kind == .Ident {
		if iv_sub, iv_sub_ok := types.lookup_int_subst(tt, e.name); iv_sub_ok {
			return iv_sub, true
		}
		{
			nb := make([]u8, 1 + len(e.name))
			nb[0] = '$'
			copy(nb[1:], e.name)
			iv_sub2, iv_sub2_ok := types.lookup_int_subst(tt, string(nb))
			delete(nb)
			if iv_sub2_ok {
				return iv_sub2, true
			}
		}
	}
	return eval_array_len_expr(e, consts)
}

@(private)
expr_has_poly_ref :: proc(e: ^ast.Expr) -> bool {
	if e == nil {
		return false
	}
	if e.type_expr != nil && type_expr_has_polymorphic(e.type_expr) {
		return true
	}
	if expr_has_poly_ref(e.left) || expr_has_poly_ref(e.right) || expr_has_poly_ref(e.low) || expr_has_poly_ref(e.high) {
		return true
	}
	for a_ehp in e.args {
		if expr_has_poly_ref(a_ehp) {
			return true
		}
	}
	for k_ehp in e.key_exprs {
		if expr_has_poly_ref(k_ehp) {
			return true
		}
	}
	return false
}

@(private)
find_array_len_enum :: proc(tt: ^types.Table, name: string) -> types.ID {
	if name == "" || name == "?" {
		return types.INVALID
	}
	if eid := types.find_named(tt, name); eid != types.INVALID && types.is_enum(tt, eid) {
		return eid
	}
	for ci := len(name) - 1; ci >= 0; ci -= 1 {
		if name[ci] == '$' {
			if eid := types.find_named(tt, name[ci + 1:]); eid != types.INVALID && types.is_enum(tt, eid) {
				return eid
			}
			break
		}
	}
	{
		suffix_buf := make([]u8, 1 + len(name))
		suffix_buf[0] = '$'
		copy(suffix_buf[1:], name)
		if eid := types.find_by_suffix(tt, string(suffix_buf)); eid != types.INVALID && types.is_enum(tt, eid) {
			delete(suffix_buf)
			return eid
		}
		delete(suffix_buf)
	}
	return types.INVALID
}

resolve_array_len :: proc(tt: ^types.Table, te: ^ast.Type_Expr, diags: ^diag.List) -> (int, bool) {
	if te.array_len_expr != nil {
		if tt.array_len_consts == nil {
			if !expr_has_poly_ref(te.array_len_expr) {
				diag.add(diags, te.pos, "array length must be a compile-time constant")
			}
			return 0, false
		}
		v, ok := eval_array_len_expr2(tt, te.array_len_expr, &tt.array_len_consts)
		if ok {
			return v, true
		}
		{
			saved_diags := len(diags.items)
			env := Const_Env{tt = tt, diags = diags}
			cv, cv_ok := const_eval_expr(&env, te.array_len_expr, false)
			if cv_ok && types.is_integer(tt, cv.type) {
				resize(&diags.items, saved_diags)
				wrapped := wrap_int_value(tt, cv.type, cv.int_value)
				if types.is_signed_integer(tt, cv.type) {
					return int(i64(wrapped)), true
				}
				return int(wrapped), true
			}
			resize(&diags.items, saved_diags)
		}
		if !expr_has_poly_ref(te.array_len_expr) {
			diag.add(diags, te.pos, "array length must be a compile-time constant")
		}
		return 0, false
	}
	if te.array_len_name == "?" {
		return 0, true
	}
	if te.array_len_name != "" {
		if len(te.array_len_name) > 0 && te.array_len_name[0] == '$' {
			if iv, iv_ok := types.lookup_int_subst(tt, te.array_len_name); iv_ok {
				return iv, true
			}
			diag.add(diags, te.pos, "unknown polymorphic array length '%s'", te.array_len_name)
			return 0, false
		}
		if iv, iv_ok := types.lookup_int_subst(tt, te.array_len_name); iv_ok {
			return iv, true
		}
		{
			dbuf := make([]u8, 1 + len(te.array_len_name))
			dbuf[0] = '$'
			copy(dbuf[1:], te.array_len_name)
			iv2, iv2_ok := types.lookup_int_subst(tt, string(dbuf))
			delete(dbuf)
			if iv2_ok {
				return iv2, true
			}
		}
		if tt.array_len_consts == nil {
			tt.array_len_consts = make(map[string]int)
		}
		v, ok := tt.array_len_consts[te.array_len_name]
		if !ok {
			if eid := types.find_named(tt, te.array_len_name); eid != types.INVALID && types.is_enum(tt, eid) {
				return types.info_of(tt, eid).array_len, true
			}
			for ci := len(te.array_len_name) - 1; ci >= 0; ci -= 1 {
				if te.array_len_name[ci] == '$' {
					if eid := types.find_named(tt, te.array_len_name[ci + 1:]); eid != types.INVALID && types.is_enum(tt, eid) {
						return types.info_of(tt, eid).array_len, true
					}
					break
				}
			}
			{
				suffix_buf := make([]u8, 1 + len(te.array_len_name))
				suffix_buf[0] = '$'
				copy(suffix_buf[1:], te.array_len_name)
				if eid := types.find_by_suffix(tt, string(suffix_buf)); eid != types.INVALID && types.is_enum(tt, eid) {
					delete(suffix_buf)
					return types.info_of(tt, eid).array_len, true
				}
				delete(suffix_buf)
			}
			// Qualified enum member length: [Enum.Member]T
			if tt.enum_member_values != nil {
				member_mv := te.array_len_name
				for ci_mv := len(member_mv) - 1; ci_mv >= 0; ci_mv -= 1 {
					if member_mv[ci_mv] == '$' || member_mv[ci_mv] == '.' {
						member_mv = member_mv[ci_mv + 1:]
						break
					}
				}
				suffix_mv := fmt.aprintf(".%s", member_mv)
				defer delete(suffix_mv)
				for key_mv, val_mv in tt.enum_member_values {
					if len(key_mv) > len(suffix_mv) && key_mv[len(key_mv) - len(suffix_mv):] == suffix_mv {
						prefix_mv := key_mv[:len(key_mv) - len(suffix_mv)]
						pkg_match_mv := prefix_mv == te.pkg
						if !pkg_match_mv && len(prefix_mv) > len(te.pkg) + 1 && prefix_mv[len(prefix_mv) - len(te.pkg):] == te.pkg && prefix_mv[len(prefix_mv) - len(te.pkg) - 1] == '$' {
							pkg_match_mv = true
						}
						if te.pkg != "" && !pkg_match_mv {
							continue
						}
						v_mv := int(i64(val_mv))
						if v_mv >= 0 {
							return v_mv, true
						}
						break
					}
				}
			}
			diag.add(diags, te.pos, "unknown array length constant '%s'", te.array_len_name)
			return 0, false
		}
		return v, true
	}
	return te.array_len, true
}

@(private)
eval_array_len_consts :: proc(file: ^ast.File, tt: ^types.Table) -> bool {
	changed := false
	if tt.array_len_consts == nil {
		tt.array_len_consts = make(map[string]int)
	}
	// Register literal string constants so env-less evaluators
	// (eval_bool_expr2) can resolve has_target_feature(Ident) args.
	if tt.string_consts == nil {
		tt.string_consts = make(map[string]string)
	}
	for &cd_sc in file.consts {
		if cd_sc.expr != nil && cd_sc.expr.kind == .String_Literal && cd_sc.when_cond == nil {
			if _, exists_sc := tt.string_consts[cd_sc.name]; !exists_sc {
				tt.string_consts[cd_sc.name] = string(cd_sc.expr.string_bytes)
			}
		}
	}
	for {
		pass_progress := false
		for &cd in file.consts {
			if cd.is_poly_nested {
				continue
			}
			if _, already_al := tt.array_len_consts[cd.name]; already_al {
				continue
			}
			if cd.when_cond != nil {
				scratch_al: diag.List
				env_al := Const_Env{tt = tt, diags = &scratch_al}
				cv_al, cv_al_ok := const_eval_expr(&env_al, cd.when_cond, false)
				diag.destroy(&scratch_al)
				if !cv_al_ok || cv_al.type != types.BOOL || cv_al.bool_value == cd.when_neg {
					continue
				}
			}
			if v, vok := eval_array_len_expr2(tt, cd.expr, &tt.array_len_consts); vok {
				tt.array_len_consts[cd.name] = v
				for ci := len(cd.name) - 1; ci >= 0; ci -= 1 {
					if cd.name[ci] == '$' {
						tt.array_len_consts[cd.name[ci + 1:]] = v
						break
					}
				}
				pass_progress = true
				changed = true
			}
		}
		if !pass_progress {
			break
		}
	}
	if tt.const_array_lens == nil {
		tt.const_array_lens = make(map[string]int)
	}
	for {
		progress_al := false
		for &cd_al in file.consts {
			if cd_al.is_poly_nested {
				continue
			}
			if _, already_al2 := tt.const_array_lens[cd_al.name]; already_al2 {
				continue
			}
			alen_al := 0
			aok_al := false
			if cd_al.expr != nil && cd_al.expr.kind == .Array_Literal {
				alen_al = len(cd_al.expr.args)
				aok_al = true
			} else if cd_al.expr != nil && cd_al.expr.kind == .Ident {
				if v_al, vok_al := tt.const_array_lens[cd_al.expr.name]; vok_al {
					alen_al = v_al
					aok_al = true
				} else {
					dbuf_al := make([]u8, 1 + len(cd_al.expr.name))
					dbuf_al[0] = '$'
					copy(dbuf_al[1:], cd_al.expr.name)
					if v2_al, vok2_al := tt.const_array_lens[string(dbuf_al)]; vok2_al {
						alen_al = v2_al
						aok_al = true
					}
					delete(dbuf_al)
				}
			}
			if aok_al {
				tt.const_array_lens[cd_al.name] = alen_al
				for ci_al := len(cd_al.name) - 1; ci_al >= 0; ci_al -= 1 {
					if cd_al.name[ci_al] == '$' {
						tt.const_array_lens[cd_al.name[ci_al + 1:]] = alen_al
						break
					}
				}
				progress_al = true
				changed = true
			}
		}
		if !progress_al {
			break
		}
	}
	for {
		pass_progress := false
		for &gd_tc in file.globals {
			if !gd_tc.is_const || gd_tc.expr == nil {
				continue
			}
			if _, already_tc := tt.array_len_consts[gd_tc.name]; already_tc {
				continue
			}
			if v, vok := eval_array_len_expr2(tt, gd_tc.expr, &tt.array_len_consts); vok {
				tt.array_len_consts[gd_tc.name] = v
				for ci := len(gd_tc.name) - 1; ci >= 0; ci -= 1 {
					if gd_tc.name[ci] == '$' {
						tt.array_len_consts[gd_tc.name[ci + 1:]] = v
						break
					}
				}
				pass_progress = true
				changed = true
			}
		}
		if !pass_progress {
			break
		}
	}
	return changed
}

@(private)
instantiate_generic_union :: proc(tt: ^types.Table, te: ^ast.Type_Expr, diags: ^diag.List) -> (types.ID, bool) {
	tmpl_idx := -1
	for g, i in tt.generic_unions {
		if g.name == te.name {
			tmpl_idx = i
			break
		}
	}
	if tmpl_idx < 0 {
		for g, i in tt.generic_unions {
			if same_base_name(g.name, te.name) {
				tmpl_idx = i
				break
			}
		}
	}
	if tmpl_idx < 0 {
		diag.add(diags, te.pos, "unknown generic union '%s'", te.name)
		return types.INVALID, false
	}
	tmpl := &tt.generic_unions[tmpl_idx]
	if len(te.type_args) != len(tmpl.poly_names) {
		diag.add(diags, te.pos, "generic union '%s' expects %d type argument(s), got %d", te.name, len(tmpl.poly_names), len(te.type_args))
		return types.INVALID, false
	}
	bounds := make([]types.ID, len(te.type_args))
	defer delete(bounds)
	for ta, i in te.type_args {
		bt, bt_ok := resolve_type_expr(tt, ta, diags, "type argument")
		if !bt_ok || bt == types.INVALID || bt == types.VOID {
			return types.INVALID, false
		}
		bounds[i] = bt
	}
	for gi in 0 ..< len(tt.generic_union_insts) {
		inst := &tt.generic_union_insts[gi]
		if inst.name != te.name || len(inst.bounds) != len(bounds) {
			continue
		}
		same := true
		for b, i in bounds {
			if inst.bounds[i] != b {
				same = false
				break
			}
		}
		if same {
			return inst.id, true
		}
	}
	name_buf := make([dynamic]u8, 0, len(te.name) + 16)
	defer delete(name_buf)
	for i in 0 ..< len(te.name) {
		append(&name_buf, te.name[i])
	}
	append(&name_buf, '$')
	for b, i in bounds {
		if i > 0 {
			append(&name_buf, ',')
		}
		bn := types.name_of(tt, b)
		for j in 0 ..< len(bn) {
			append(&name_buf, bn[j])
		}
	}
	id := types.add_union_placeholder(tt, string(name_buf[:]))
	inst_idx := len(tt.generic_union_insts)
	bounds_copy := make([]types.ID, len(bounds))
	copy(bounds_copy, bounds)
	append(&tt.generic_union_insts, types.Generic_Union_Instantiation{name = te.name, bounds = bounds_copy, id = id, in_progress = true})
	saved_names_len := len(tt.subst_names)
	saved_ids_len := len(tt.subst_ids)
	for n, i in tmpl.poly_names {
		append(&tt.subst_names, n)
		append(&tt.subst_ids, bounds[i])
	}
	data := types.union_data(tt, id)
	max_size := 0
	max_align := 1
	ok := true
	for vte in tmpl.variants {
		vt, vt_ok := resolve_type_expr(tt, vte, diags, "union variant type")
		if !vt_ok || vt == types.INVALID {
			ok = false
			break
		}
		if tmpl.shared_nil && !types.type_has_nil(tt, vt) {
			diag.add(diags, vte.pos, "Each variant of a union with #shared_nil must have a 'nil' value, got %s", types.name_of(tt, vt))
			ok = false
			break
		}
		if vt == id {
			diag.add(diags, vte.pos, "anonymous union contains itself by value")
			ok = false
			break
		}
		data = types.union_data(tt, id)
		append(&data.variants, vt)
		vinfo_size := types.size_of(tt, vt)
		vinfo_align := types.align_of(tt, vt)
		if vinfo_size > max_size {
			max_size = vinfo_size
		}
		if vinfo_align > max_align {
			max_align = vinfo_align
		}
	}
	resize(&tt.subst_names, saved_names_len)
	resize(&tt.subst_ids, saved_ids_len)
	tt.generic_union_insts[inst_idx].in_progress = false
	if !ok {
		tt.generic_union_insts[inst_idx].name = ""
		tt.generic_union_insts[inst_idx].bounds = nil
		return types.INVALID, false
	}
	types.finalize_union_layout(tt, id, max_size, max_align, tmpl.no_nil, tmpl.shared_nil)
	return id, true
}

@(private)
type_expr_has_unresolved_named :: proc(tt: ^types.Table, te: ^ast.Type_Expr) -> bool {
	if te == nil {
		return false
	}
	if te.kind == .Named && te.pkg == "" && len(te.type_args) == 0 {
		if _, ok := type_id_from_name(tt, te.name); !ok {
			if _, sok := types.lookup_subst(tt, te.name); !sok {
				return true
			}
		}
	}
	if te.array_len_name != "" && te.array_len_name != "?" {
		nm := te.array_len_name
		_, is_const := tt.array_len_consts[nm]
		_, has_iv := types.lookup_int_subst(tt, nm)
		has_iv_d := false
		if nm[0] != '$' {
			nb_u := make([]u8, 1 + len(nm))
			nb_u[0] = '$'
			copy(nb_u[1:], nm)
			_, has_iv_d = types.lookup_int_subst(tt, string(nb_u))
			delete(nb_u)
		}
		if !is_const && !has_iv && !has_iv_d && find_array_len_enum(tt, nm) == types.INVALID {
			if te.kind == .Array || te.kind == .Simd || te.kind == .Bit_Set {
				return true
			}
		}
	}
	if type_expr_has_unresolved_named(tt, te.elem) || type_expr_has_unresolved_named(tt, te.key_elem) {
		return true
	}
	for ta in te.type_args {
		if type_expr_has_unresolved_named(tt, ta) {
			return true
		}
	}
	for &pr in te.proc_params {
		if type_expr_has_unresolved_named(tt, pr.type_expr) {
			return true
		}
	}
	for &pr in te.proc_returns {
		if type_expr_has_unresolved_named(tt, pr.type_expr) {
			return true
		}
	}
	for &fld in te.anon_fields {
		if type_expr_has_unresolved_named(tt, fld.type_expr) {
			return true
		}
	}
	for tv in te.anon_variants {
		if type_expr_has_unresolved_named(tt, tv) {
			return true
		}
	}
	return false
}
@(private)
type_expr_has_polymorphic :: proc(te: ^ast.Type_Expr) -> bool {
	if te == nil {
		return false
	}
	if te.kind == .Polymorphic {
		return true
	}
	if type_expr_has_polymorphic(te.elem) || type_expr_has_polymorphic(te.key_elem) {
		return true
	}
	for ta in te.type_args {
		if type_expr_has_polymorphic(ta) {
			return true
		}
	}
	for &pr in te.proc_params {
		if type_expr_has_polymorphic(pr.type_expr) {
			return true
		}
	}
	for &pr in te.proc_returns {
		if type_expr_has_polymorphic(pr.type_expr) {
			return true
		}
	}
	for &fld in te.anon_fields {
		if type_expr_has_polymorphic(fld.type_expr) {
			return true
		}
	}
	for tv in te.anon_variants {
		if type_expr_has_polymorphic(tv) {
			return true
		}
	}
	return false
}

@(private)
eval_array_len_scoped :: proc(c: ^Checker, e: ^ast.Expr) -> (int, bool) {
	if e == nil {
		return 0, false
	}
	#partial switch e.kind {
	case .Int_Literal:
		return int(e.int_value), true
	case .Char_Literal:
		return int(e.int_value), true
	case .Unary:
		v, vok := eval_array_len_scoped(c, e.left)
		if !vok {
			return 0, false
		}
		if e.unary_op == .Neg {
			return -v, true
		}
		return 0, false
	case .Binary:
		lv, lok := eval_array_len_scoped(c, e.left)
		rv, rok := eval_array_len_scoped(c, e.right)
		if !lok || !rok {
			return 0, false
		}
		#partial switch e.binary_op {
		case .Add: return lv + rv, true
		case .Sub: return lv - rv, true
		case .Mul: return lv * rv, true
		case .Quo:
			if rv == 0 { return 0, false }
			return lv / rv, true
		case .Rem:
			if rv == 0 { return 0, false }
			return lv % rv, true
		}
		return 0, false
	case .Call:
		if (e.name == "len" || e.name == "cap") && len(e.args) == 1 {
			arg_l := e.args[0]
			if arg_l.kind == .String_Literal {
				return len(arg_l.string_bytes), true
			}
			if arg_l.kind == .Ident && c.procedure != nil {
				if li_l := scopes_lookup(&c.scopes, arg_l.name); li_l >= 0 && li_l < len(c.procedure.locals) {
					lt_l := c.procedure.locals[li_l].type
					lk_l := types.kind_of(&c.program.types, lt_l)
					if lk_l == .Array || lk_l == .Simd {
						return types.info_of(&c.program.types, lt_l).array_len, true
					}
				}
			}
			if arg_l.kind == .Ident && c.const_env != nil {
				if ci_l := find_const(c.const_env, arg_l.name); ci_l >= 0 {
					if resolve_const(c.const_env, ci_l) {
						cv_l := c.const_env.entries[ci_l].value
						if cv_l.type == types.STRING || cv_l.type == types.CSTRING {
							return len(cv_l.string_bytes), true
						}
					}
				}
			}
			if arg_l.kind == .Ident && c.program.types.string_consts != nil {
				if sv_l, sv_ok_l := c.program.types.string_consts[arg_l.name]; sv_ok_l {
					return len(sv_l), true
				}
				dbuf_l := make([]u8, 1 + len(arg_l.name))
				dbuf_l[0] = '$'
				copy(dbuf_l[1:], arg_l.name)
				if sv2_l, sv2_ok_l := c.program.types.string_consts[string(dbuf_l)]; sv2_ok_l {
					delete(dbuf_l)
					return len(sv2_l), true
				}
				delete(dbuf_l)
			}
			if arg_l.kind == .Ident && c.program.types.const_array_lens != nil {
				if lv_l, lv_ok_l := c.program.types.const_array_lens[arg_l.name]; lv_ok_l {
					return lv_l, true
				}
				dbuf3_l := make([]u8, 1 + len(arg_l.name))
				dbuf3_l[0] = '$'
				copy(dbuf3_l[1:], arg_l.name)
				if lv2_l, lv2_ok_l := c.program.types.const_array_lens[string(dbuf3_l)]; lv2_ok_l {
					delete(dbuf3_l)
					return lv2_l, true
				}
				delete(dbuf3_l)
			}
		}
		if (e.name == "size_of" || e.name == "align_of") && len(e.args) == 1 {
			arg := e.args[0]
			if arg.type_expr != nil {
				scratch_d: diag.List
				tid, tid_ok := resolve_type_arg(&c.program.types, arg, &scratch_d, e.name)
				diag.destroy(&scratch_d)
				if tid_ok {
					return types.size_of(&c.program.types, tid) if e.name == "size_of" else types.align_of(&c.program.types, tid), true
				}
				return 0, false
			}
			saved_diags := len(c.diags.items)
			ce := check_expr(c, arg, false)
			if ce == nil {
				resize(&c.diags.items, saved_diags)
				return 0, false
			}
			resize(&c.diags.items, saved_diags)
			ct := ce.type
			return types.size_of(&c.program.types, ct) if e.name == "size_of" else types.align_of(&c.program.types, ct), true
		}
		return 0, false
	case .Ternary:
		if c.const_env != nil && e.left != nil {
			saved_diags := len(c.diags.items)
			cv, cv_ok := const_eval_expr(c.const_env, e.left, false)
			resize(&c.diags.items, saved_diags)
			if cv_ok && cv.type == types.BOOL {
				return eval_array_len_scoped(c, e.right if cv.bool_value else e.low)
			}
		}
		return 0, false
	case .Ident:
		if c.const_env != nil {
			if ci := find_const(c.const_env, e.name); ci >= 0 {
				if resolve_const(c.const_env, ci) {
					return int(c.const_env.entries[ci].value.int_value), true
				}
			}
		}
		if c.program.types.array_len_consts != nil {
			if v, vok := c.program.types.array_len_consts[e.name]; vok {
				return v, true
			}
		}
		return 0, false
	}
	return 0, false
}

@(private)
try_scoped_array_len :: proc(c: ^Checker, te: ^ast.Type_Expr) {
	if te != nil && te.kind == .Array && te.array_len_expr != nil {
		if v, vok := eval_array_len_scoped(c, te.array_len_expr); vok {
			te.array_len = v
			te.array_len_expr = nil
		}
	}
}

// Cached name -> generic struct index (exact and base-name keys), rebuilt when
// the generic struct list grows.
@(private)
generic_struct_index_by_name :: proc(tt: ^types.Table, name: string) -> int {
	if len(tt.generic_structs) == 0 {
		return -1
	}
	if tt.generic_struct_lookup == nil || tt.generic_struct_lookup_n != len(tt.generic_structs) {
		if tt.generic_struct_lookup != nil {
			delete(tt.generic_struct_lookup)
		}
		tt.generic_struct_lookup = make(map[string]int)
		for &g, i in tt.generic_structs {
			if _, exists := tt.generic_struct_lookup[g.name]; !exists {
				tt.generic_struct_lookup[g.name] = i
			}
		}
		for &g, i in tt.generic_structs {
			bn := call_base_name(g.name)
			if bn != g.name {
				if _, exists := tt.generic_struct_lookup[bn]; !exists {
					tt.generic_struct_lookup[bn] = i
				}
			}
		}
		tt.generic_struct_lookup_n = len(tt.generic_structs)
	}
	if idx, ok := tt.generic_struct_lookup[name]; ok {
		return idx
	}
	return -1
}

resolve_type_expr :: proc(tt: ^types.Table, te: ^ast.Type_Expr, diags: ^diag.List, label: string) -> (types.ID, bool) {
	if te == nil {
		return types.VOID, true
	}
	if te.kind == .Polymorphic {
		if sid, sok := types.lookup_subst(tt, te.name); sok {
			return sid, true
		}
		diag.add(diags, te.pos, "undeclared polymorphic parameter '%s'", te.name)
		return types.INVALID, false
	}
	if te.mat_row_major && te.kind != .Matrix {
		saved_rm := te.mat_row_major
		te.mat_row_major = false
		inner_id, inner_ok := resolve_type_expr(tt, te, diags, label)
		te.mat_row_major = saved_rm
		if inner_ok {
			inner_base := inner_id
			for types.is_distinct(tt, inner_base) {
				inner_base = types.elem_of(tt, inner_base)
			}
			if types.kind_of(tt, inner_base) == .Matrix {
				minfo_rm := types.info_of(tt, inner_base)
				if !minfo_rm.mat_row_major {
					return types.add_matrix(tt, minfo_rm.elem, minfo_rm.mat_rows, minfo_rm.mat_cols, true), true
				}
			}
		}
		return inner_id, inner_ok
	}
	if te.kind == .Matrix {
		elem_m, elem_m_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_m_ok || elem_m == types.INVALID || elem_m == types.VOID {
			return types.INVALID, false
		}
		elem_base_m := elem_m
		for types.is_distinct(tt, elem_base_m) {
			elem_base_m = types.elem_of(tt, elem_base_m)
		}
		rows_m, rows_m_ok := resolve_array_len(tt, te, diags)
		if !rows_m_ok {
			return types.INVALID, false
		}
		cols_te_m := te^
		cols_te_m.array_len = te.mat_cols
		cols_te_m.array_len_name = te.mat_cols_name
		cols_te_m.array_len_expr = te.mat_cols_expr
		cols_m, cols_m_ok := resolve_array_len(tt, &cols_te_m, diags)
		if !cols_m_ok {
			return types.INVALID, false
		}
		if rows_m < 1 || cols_m < 1 {
			diag.add(diags, te.pos, "matrix dimensions must be positive, got %d x %d", rows_m, cols_m)
			return types.INVALID, false
		}
		if !types.is_integer(tt, elem_base_m) && !types.is_float(tt, elem_base_m) && !types.is_complex(tt, elem_base_m) {
			diag.add(diags, te.pos, "Matrix elements types are limited to integers, floats, and complex, got %s", types.name_of(tt, elem_m))
			return types.INVALID, false
		}
		return types.add_matrix(tt, elem_m, rows_m, cols_m, te.mat_row_major), true
	}
	if te.kind == .Bit_Set {
		if te.bitset_lower_expr != nil && te.bitset_upper_expr != nil {
			env_bs := Const_Env{tt = tt, diags = diags}
			saved_d_bs := len(diags.items)
			lower_cv, lower_ok := const_eval_expr(&env_bs, te.bitset_lower_expr, false)
			if !lower_ok {
				resize(&diags.items, saved_d_bs)
			}
			saved_d_bs2 := len(diags.items)
			upper_cv, upper_ok := const_eval_expr(&env_bs, te.bitset_upper_expr, false)
			if !upper_ok {
				resize(&diags.items, saved_d_bs2)
			}
			elem_bs: types.ID = types.INT
			lower_i: i64 = 0
			upper_i: i64 = 0
			if lower_ok {
				if !types.is_integer(tt, lower_cv.type) {
					diag.add(diags, te.pos, "bit_set interval bounds must be integers")
					return types.INVALID, false
				}
				elem_bs = lower_cv.type
				lower_i = i64(lower_cv.int_value)
			} else if lv_bs, lv_ok_bs := eval_array_len_expr2(tt, te.bitset_lower_expr, &tt.array_len_consts); lv_ok_bs {
				lower_i = i64(lv_bs)
			} else {
				diag.add(diags, te.pos, "bit_set range bounds must be compile-time constants")
				return types.INVALID, false
			}
			if upper_ok {
				if !types.is_integer(tt, upper_cv.type) {
					diag.add(diags, te.pos, "bit_set interval bounds must be integers")
					return types.INVALID, false
				}
				upper_i = i64(upper_cv.int_value)
			} else if uv_bs, uv_ok_bs := eval_array_len_expr2(tt, te.bitset_upper_expr, &tt.array_len_consts); uv_ok_bs {
				upper_i = i64(uv_bs)
			} else {
				diag.add(diags, te.pos, "bit_set range bounds must be compile-time constants")
				return types.INVALID, false
			}
			if !te.bitset_inclusive {
				upper_i -= 1
			}
			if upper_i < lower_i {
				diag.add(diags, te.pos, "bit_set lower interval bound is larger than upper bound")
				return types.INVALID, false
			}
			nbits_bs := int(upper_i - lower_i + 1)
			bs_under_bs: types.ID = types.INVALID
			if te.bitset_underlying != "" {
				ut: types.ID = types.INVALID
				ut_ok := false
				if sub_u, sub_ok := types.lookup_subst(tt, te.bitset_underlying); sub_ok {
					ut = sub_u
					ut_ok = true
				} else {
					ut, ut_ok = type_id_from_name(tt, te.bitset_underlying)
				}
				if !ut_ok && len(te.bitset_underlying) > 1 && te.bitset_underlying[0] == '$' {
					ut, ut_ok = types.lookup_subst(tt, te.bitset_underlying[1:])
				}
				if !ut_ok || !types.is_integer(tt, ut) {
					diag.add(diags, te.pos, "bit_set underlying type must be an integer type, got '%s'", te.bitset_underlying)
					return types.INVALID, false
				}
				bs_under_bs = ut
				if lower_i < 0 {
					diag.add(diags, te.pos, "bit_set does not allow a negative lower bound (%d) when an underlying type is set", lower_i)
					return types.INVALID, false
				}
			}
			if nbits_bs > 128 {
				diag.add(diags, te.pos, "bit_set range requires more than 128 bits")
				return types.INVALID, false
			}
			return types.add_bit_set(tt, elem_bs, nbits_bs, lower_i, upper_i, true, bs_under_bs), true
		}
		elem, elem_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_ok || elem == types.INVALID || elem == types.VOID {
			return types.INVALID, false
		}
		if !types.is_enum(tt, elem) && !types.is_integer(tt, elem) {
			diag.add(diags, te.pos, "bit_set element type must be an enum or integer, got %s", type_name(tt, elem))
			return types.INVALID, false
		}
		nbits := te.array_len
		lower_bs: i64 = 0
		upper_bs: i64 = 0
		has_upper_bs := false
		if nbits == 0 && te.array_len_name == "" && types.is_enum(tt, elem) {
			einfo_bs := types.info_of(tt, elem)
			nbits = einfo_bs.array_len
			lower_bs = einfo_bs.enum_min_value
			upper_bs = einfo_bs.enum_max_value
			has_upper_bs = true
		}
		bs_under2: types.ID = types.INVALID
		if te.bitset_underlying != "" {
			ut: types.ID = types.INVALID
			ut_ok := false
			if sub_u, sub_ok := types.lookup_subst(tt, te.bitset_underlying); sub_ok {
				ut = sub_u
				ut_ok = true
			} else {
				ut, ut_ok = type_id_from_name(tt, te.bitset_underlying)
			}
			if !ut_ok && len(te.bitset_underlying) > 1 && te.bitset_underlying[0] == '$' {
				ut, ut_ok = types.lookup_subst(tt, te.bitset_underlying[1:])
			}
			if !ut_ok || !types.is_integer(tt, ut) {
				diag.add(diags, te.pos, "bit_set underlying type must be an integer type, got '%s'", te.bitset_underlying)
				return types.INVALID, false
			}
			bs_under2 = ut
			// With an explicit underlying type, bit positions are
			// absolute enum values (lower bound resets to 0), but the
			// TI lower/upper still report the enum range.
			enum_max_bs := upper_bs
			if !has_upper_bs {
				enum_max_bs = lower_bs + i64(nbits) - 1
			}
			if types.is_enum(tt, elem) && enum_max_bs >= i64(types.size_of(tt, ut) * 8) {
				diag.add(diags, te.pos, "bit_set range is greater than %d bits, %d bits are required (internally the lower bound was changed to 0 as an underlying type was set)", types.size_of(tt, ut) * 8, enum_max_bs + 1)
				return types.INVALID, false
			}
			lower_bs = 0
			upper_bs = enum_max_bs
			has_upper_bs = true
			nbits = types.size_of(tt, ut) * 8
		}
		if te.array_len_name != "" {
			total, total_ok := resolve_array_len(tt, te, diags)
			if !total_ok {
				return types.INVALID, false
			}
			nbits = total + te.array_len
		}
		if !has_upper_bs && nbits > 0 {
			upper_bs = lower_bs + i64(nbits) - 1
		}
		return types.add_bit_set(tt, elem, nbits, lower_bs, upper_bs, has_upper_bs || nbits > 0, bs_under2), true
	}
	if te.kind == .Simd {
		elem, elem_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_ok || elem == types.INVALID || elem == types.VOID {
			return types.INVALID, false
		}
		lanes, lanes_ok := resolve_array_len(tt, te, diags)
		if !lanes_ok {
			return types.INVALID, false
		}
		size := types.size_of(tt, elem) * lanes
		if lanes < 1 {
			diag.add(diags, te.pos, "unsupported #simd size %d bytes", size)
			return types.INVALID, false
		}
		return types.add_simd(tt, elem, lanes), true
	}
	if te.kind == .Map {
		key, key_ok := resolve_type_expr(tt, te.key_elem, diags, label)
		if !key_ok || key == types.INVALID || key == types.VOID {
			return types.INVALID, false
		}
		value, value_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !value_ok || value == types.INVALID || value == types.VOID {
			return types.INVALID, false
		}
		return types.add_map(tt, key, value), true
	}
	if te.kind == .Anonymous_Struct {
		anon_key_st := uintptr(te)
		anon_cacheable_st := !type_expr_has_polymorphic(te)
		if anon_cacheable_st {
			if cid_st, cok_st := tt.anon_struct_ids[anon_key_st]; cok_st {
				return cid_st, true
			}
		}
		gen_buf := make([dynamic]u8, 0, 24)
		defer delete(gen_buf)
		prefix := "anon_struct_"
		for i in 0 ..< len(prefix) { append(&gen_buf, prefix[i]) }
		serial := len(tt.structs)
		if serial == 0 {
			append(&gen_buf, '0')
		} else {
			digits: [16]u8
			nd := 0
			v := serial
			for v > 0 {
				digits[nd] = u8('0' + v % 10)
				nd += 1
				v /= 10
			}
			for i := nd - 1; i >= 0; i -= 1 {
				append(&gen_buf, digits[i])
			}
		}
		id := types.add_struct_placeholder(tt, string(gen_buf[:]))
		data := types.struct_data(tt, id)
		offset := 0
		raw_size := 0
		max_align := 1
		ok := true
		all_complete := true
		for &field in te.anon_fields {
			ft, ft_ok := resolve_type_expr(tt, field.type_expr, diags, label)
			if !ft_ok || ft == types.INVALID || ft == types.VOID {
				ok = false
				break
			}
			if !type_layout_complete(tt, ft, 0) {
				all_complete = false
			}
			if ft == id {
				diag.add(diags, field.type_expr.pos, "struct contains itself by value")
				ok = false
				break
			}
			data = types.struct_data(tt, id)
			for existing in data.fields {
				if existing.name == field.name && field.name != "_" {
					diag.add(diags, field.type_expr.pos, "duplicate field '%s' in anonymous struct", field.name)
					ok = false
					break
				}
			}
			if !ok {
				break
			}
			finfo_size := types.size_of(tt, ft)
			finfo_align := types.align_of(tt, ft)
			if finfo_align > max_align {
				max_align = finfo_align
			}
			field_offset := 0
			if te.struct_raw_union {
				if finfo_size > raw_size {
					raw_size = finfo_size
				}
			} else if te.struct_packed {
				field_offset = offset
				offset += finfo_size
			} else {
				offset = align_up_int(offset, finfo_align)
				field_offset = offset
				offset += finfo_size
			}
			data = types.struct_data(tt, id)
			append(&data.fields, types.Field{name = field.name, type = ft, offset = field_offset, is_using = field.is_using, is_subtype = field.is_subtype, tag = field.tag})
		}
		if !ok {
			return types.INVALID, false
		}
		size := align_up_int(raw_size if te.struct_raw_union else offset, max_align)
		if te.struct_packed && !te.struct_raw_union {
			size = offset
			max_align = 1
		}
		data = types.struct_data(tt, id)
		data.size = size
		data.align = max_align
		data.complete = all_complete
		data.is_raw_union = te.struct_raw_union
		data.is_packed = te.struct_packed
		info := types.info_of(tt, id)
		info.size = size
		info.align = max_align
		if all_complete {
			shape_b := strings.builder_make()
			fmt.sbprintf(&shape_b, "S|%v|%v|", te.struct_raw_union, te.struct_packed)
			for fld_sh in data.fields {
				fmt.sbprintf(&shape_b, "%s:%d:%v:%v:%s;", fld_sh.name, fld_sh.type, fld_sh.is_using, fld_sh.is_subtype, fld_sh.tag)
			}
			shape_key := strings.clone(strings.to_string(shape_b))
			strings.builder_destroy(&shape_b)
			if existing_sh, ok_sh := tt.anon_struct_shapes[shape_key]; ok_sh {
				delete(shape_key)
				if anon_cacheable_st {
					tt.anon_struct_ids[anon_key_st] = existing_sh
				}
				return existing_sh, true
			}
			tt.anon_struct_shapes[shape_key] = id
		}
		if anon_cacheable_st && all_complete {
			tt.anon_struct_ids[anon_key_st] = id
		}
		return id, true
	}
	if te.kind == .Anonymous_Enum {
		anon_key_en := uintptr(te)
		anon_cacheable_en := !type_expr_has_polymorphic(te)
		if anon_cacheable_en {
			if cid_en, cok_en := tt.anon_enum_ids[anon_key_en]; cok_en {
				return cid_en, true
			}
		}
		underlying := types.INT
		if te.elem != nil {
			ut, ut_ok := resolve_type_expr(tt, te.elem, diags, label)
			if !ut_ok || ut == types.INVALID || !types.is_integer(tt, ut) {
				diag.add(diags, te.pos, "enum underlying type must be an integer")
				return types.INVALID, false
			}
			underlying = ut
		}
		gen_buf2 := make([dynamic]u8, 0, 24)
		defer delete(gen_buf2)
		prefix2 := "anon_enum_"
		for i in 0 ..< len(prefix2) { append(&gen_buf2, prefix2[i]) }
		serial2 := len(tt.infos)
		if serial2 == 0 {
			append(&gen_buf2, '0')
		} else {
			digits2: [16]u8
			nd2 := 0
			v2 := serial2
			for v2 > 0 {
				digits2[nd2] = u8('0' + v2 % 10)
				nd2 += 1
				v2 /= 10
			}
			for i := nd2 - 1; i >= 0; i -= 1 {
				append(&gen_buf2, digits2[i])
			}
		}
		id := types.add_enum(tt, string(gen_buf2[:]), underlying)
		env := Const_Env{tt = tt, diags = diags}
		members_dyn := make([dynamic]types.Anon_Enum_Member, 0, len(te.anon_members))
		next_value: u64 = 0
		for &mf in te.anon_members {
			val := next_value
			if mf.value != nil {
				cv, cv_ok := const_eval_expr(&env, mf.value, false)
				if !cv_ok || !types.is_integer(tt, cv.type) {
					diag.add(diags, mf.pos, "enum member value must be a constant integer")
					delete(members_dyn)
					return types.INVALID, false
				}
				val = wrap_int_value(tt, underlying, cv.int_value)
			}
			append(&members_dyn, types.Anon_Enum_Member{name = mf.name, value = val})
			next_value = wrap_int_value(tt, underlying, val + 1)
		}
		if tt.anon_enum_members == nil {
			tt.anon_enum_members = make(map[types.ID][]types.Anon_Enum_Member)
		}
		tt.anon_enum_members[id] = members_dyn[:]
		{
			einfo_ae := types.info_of(tt, id)
			if len(members_dyn) > 0 {
				min_ae := i64(members_dyn[0].value)
				max_ae := i64(members_dyn[0].value)
				for mm_ae in members_dyn[1:] {
					mv_ae := i64(mm_ae.value)
					if mv_ae < min_ae { min_ae = mv_ae }
					if mv_ae > max_ae { max_ae = mv_ae }
				}
				einfo_ae.enum_min_value = min_ae
				einfo_ae.enum_max_value = max_ae
				span_ae := max_ae - min_ae + 1
				if span_ae < 1 { span_ae = 1 }
				einfo_ae.array_len = int(span_ae)
			} else {
				einfo_ae.array_len = 0
			}
		}
		if anon_cacheable_en {
			tt.anon_enum_ids[anon_key_en] = id
		}
		return id, true
	}
	if te.kind == .Anonymous_Union {
		anon_key_un := uintptr(te)
		anon_cacheable_un := !type_expr_has_polymorphic(te)
		if anon_cacheable_un {
			if cid_un, cok_un := tt.anon_union_ids[anon_key_un]; cok_un {
				return cid_un, true
			}
		}
		gen_buf3 := make([dynamic]u8, 0, 24)
		defer delete(gen_buf3)
		prefix3 := "anon_union_"
		for i in 0 ..< len(prefix3) { append(&gen_buf3, prefix3[i]) }
		serial3 := len(tt.unions)
		if serial3 == 0 {
			append(&gen_buf3, '0')
		} else {
			digits3: [16]u8
			nd3 := 0
			v3 := serial3
			for v3 > 0 {
				digits3[nd3] = u8('0' + v3 % 10)
				nd3 += 1
				v3 /= 10
			}
			for i := nd3 - 1; i >= 0; i -= 1 {
				append(&gen_buf3, digits3[i])
			}
		}
		id := types.add_union_placeholder(tt, string(gen_buf3[:]))
		data := types.union_data(tt, id)
		if len(te.anon_variants) == 0 {
			diag.add(diags, te.pos, "anonymous union has no variants")
			return types.INVALID, false
		}
		max_size := 0
		max_align := 1
		for vte in te.anon_variants {
			vt, vt_ok := resolve_type_expr(tt, vte, diags, label)
			if !vt_ok || vt == types.INVALID || vt == types.VOID {
				return types.INVALID, false
			}
			if te.union_shared_nil && !types.type_has_nil(tt, vt) {
				diag.add(diags, vte.pos, "Each variant of a union with #shared_nil must have a 'nil' value, got %s", types.name_of(tt, vt))
				return types.INVALID, false
			}
			if vt == id {
				diag.add(diags, vte.pos, "anonymous union contains itself by value")
				return types.INVALID, false
			}
			data = types.union_data(tt, id)
			append(&data.variants, vt)
			vinfo_size := types.size_of(tt, vt)
			vinfo_align := types.align_of(tt, vt)
			if vinfo_size > max_size {
				max_size = vinfo_size
			}
			if vinfo_align > max_align {
				max_align = vinfo_align
			}
		}
		types.finalize_union_layout(tt, id, max_size, max_align, te.union_no_nil, te.union_shared_nil)
		if anon_cacheable_un {
			tt.anon_union_ids[anon_key_un] = id
		}
		return id, true
	}
	if te.kind == .Type_Of_Expr {
		operand := te.array_len_expr
		if operand != nil && operand.kind == .Ident {
			if id2, found2 := type_id_from_name(tt, operand.name); found2 {
				return id2, true
			}
		}
		diag.add(diags, te.pos, "type_of requires a type name")
		return types.INVALID, false
	}
	if te.kind == .Soa && te.soa_ptr {
		elem_sp, elem_sp_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_sp_ok || elem_sp == types.INVALID || elem_sp == types.VOID {
			return types.INVALID, false
		}
		elem_base_sp := strip_distinct_id(tt, elem_sp)
		if types.kind_of(tt, elem_base_sp) == .Soa {
			return types.add_soa_pointer(tt, elem_sp), true
		}
		if types.kind_of(tt, elem_base_sp) == .Struct {
			return types.add_soa_pointer(tt, types.add_soa(tt, elem_sp, 2, 0)), true
		}
		diag.add(diags, te.pos, "'#soa^' requires a struct or SOA type, got %s", types.name_of(tt, elem_sp))
		return types.INVALID, false
	}
	if te.kind == .Soa {
		elem_s, elem_s_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_s_ok || elem_s == types.INVALID || elem_s == types.VOID {
			return types.INVALID, false
		}
		elem_base_s := elem_s
		for types.is_distinct(tt, elem_base_s) {
			elem_base_s = types.elem_of(tt, elem_base_s)
		}
		ek_s := types.kind_of(tt, elem_base_s)
		if ek_s != .Struct && ek_s != .Array {
			diag.add(diags, te.pos, "SOA element type must be a struct or array type, got %s", types.name_of(tt, elem_s))
			return types.INVALID, false
		}
		n_s := 0
		if te.soa_kind == 1 || te.soa_kind == 4 {
			nv, nv_ok := resolve_array_len(tt, te, diags)
			if !nv_ok {
				return types.INVALID, false
			}
			n_s = nv
		}
		return types.add_soa(tt, elem_s, te.soa_kind, n_s), true
	}
	if te.kind == .Dynamic {
		elem, elem_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_ok || elem == types.INVALID || elem == types.VOID {
			return types.INVALID, false
		}
		if te.dyn_fixed {
			cap_f, cap_ok := resolve_array_len(tt, te, diags)
			if !cap_ok {
				return types.INVALID, false
			}
			if cap_f < 0 {
				diag.add(diags, te.pos, "fixed capacity dynamic array capacity must be non-negative")
				return types.INVALID, false
			}
			return types.add_fixed_dynamic(tt, elem, cap_f), true
		}
		return types.add_dynamic(tt, elem), true
	}
	if te.kind == .Named && len(te.type_args) == 0 {
		// A bare nested generic type name inside an active instantiation: infer
		// the type arguments from the substitutions in scope. Restricted to
		// nested declarations to avoid speculative instantiation of unrelated
		// generic types.
		if strings.contains(te.name, "$nested") {
			gi_gs := generic_struct_index_by_name(tt, te.name)
			if gi_gs >= 0 {
				g := &tt.generic_structs[gi_gs]
				any_bound := false
				for pn in g.poly_names {
					if _, ok := types.lookup_subst(tt, pn); ok { any_bound = true; break }
					if _, ok := types.lookup_int_subst(tt, pn); ok { any_bound = true; break }
				}
				if any_bound {
					te2 := te^
					te2.type_args = nil
					return instantiate_generic_struct(tt, &te2, diags, true)
				}
			}
		}
	}
	if len(te.type_args) > 0 {
		is_union_name := false
		for g in tt.generic_unions {
			if g.name == te.name {
				is_union_name = true
				break
			}
		}
		if !is_union_name {
			for g in tt.generic_unions {
				if same_base_name(g.name, te.name) {
					is_union_name = true
					break
				}
			}
		}
		if is_union_name {
			return instantiate_generic_union(tt, te, diags)
		}
		return instantiate_generic_struct(tt, te, diags)
	}
	if te.kind == .Procedure {
		param_ids := make([dynamic]types.ID, 0, len(te.proc_params))
		defer delete(param_ids)
		variadic_elem: types.ID = types.INVALID
		variadic_index := -1
		for &param in te.proc_params {
			pt: types.ID = types.INVALID
			pt_ok := true
			if param.type_expr != nil {
				pt, pt_ok = resolve_type_expr(tt, param.type_expr, diags, label)
			} else if param.default_expr != nil {
				pt, pt_ok = infer_default_param_type(tt, param.default_expr, diags, param.name_pos, param.name)
			}
			if !pt_ok || pt == types.INVALID || pt == types.VOID {
				return types.INVALID, false
			}
			if param.variadic {
				variadic_elem = pt
				variadic_index = len(param_ids)
				pt = types.add_slice(tt, pt)
			}
			append(&param_ids, pt)
		}
		return_ids := make([dynamic]types.ID, 0, len(te.proc_returns))
		defer delete(return_ids)
		for &ret in te.proc_returns {
			rt, rt_ok := resolve_type_expr(tt, ret.type_expr, diags, label)
			if !rt_ok || rt == types.INVALID {
				return types.INVALID, false
			}
			if rt != types.VOID {
				append(&return_ids, rt)
			}
		}
		param_names := make([]string, len(te.proc_params))
		for pp, ppi in te.proc_params {
			param_names[ppi] = pp.name
		}
		return types.add_proc_type(tt, param_ids[:], return_ids[:], te.proc_variadic, te.proc_contextless, variadic_elem, variadic_index, param_names), true
	}
	if te.kind == .Pointer {
		elem, elem_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_ok || elem == types.INVALID || elem == types.VOID {
			return types.INVALID, false
		}
		return types.add_pointer(tt, elem), true
	}
	if te.kind == .Multi_Pointer {
		elem, elem_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_ok || elem == types.INVALID || elem == types.VOID {
			return types.INVALID, false
		}
		return types.add_multi_pointer(tt, elem), true
	}
	if te.kind == .Array {
		elem, elem_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_ok || elem == types.INVALID || elem == types.VOID {
			return types.INVALID, false
		}
		if te.array_index_type != nil {
			idx_id, idx_ok := resolve_type_expr(tt, te.array_index_type, diags, "array index type")
			if !idx_ok || !types.is_enum(tt, idx_id) {
				diag.add(diags, te.pos, "array index type must be an enum")
				return types.INVALID, false
			}
			return types.add_enumerated_array(tt, elem, idx_id, te.is_sparse), true
		}
		if te.array_len_name != "" {
			if eid := find_array_len_enum(tt, te.array_len_name); eid != types.INVALID {
				return types.add_enumerated_array(tt, elem, eid, te.is_sparse), true
			}
		}
		arr_len, arr_len_ok := resolve_array_len(tt, te, diags)
		if !arr_len_ok || arr_len < 0 {
			if arr_len_ok {
				diag.add(diags, te.pos, "array length must not be negative")
			}
			return types.INVALID, false
		}
		return types.add_array(tt, elem, arr_len), true
	}
	if te.kind == .Slice {
		elem, elem_ok := resolve_type_expr(tt, te.elem, diags, label)
		if !elem_ok || elem == types.INVALID || elem == types.VOID {
			return types.INVALID, false
		}
		return types.add_slice(tt, elem), true
	}
	// Concrete named types win over a same-spelled poly substitution for
	// Named nodes (bare poly references are Polymorphic nodes by now, e.g.
	// `t: ^T` alongside `$T` refers to the named type T).
	if named_id := types.find_named_exact(tt, te.name); named_id != types.INVALID {
		return named_id, true
	}
	if id, found := type_id_from_name(tt, te.name); found {
		if te.name == "__pkg32$__m256i" || te.name == "__m256i" {
			}
		return id, true
	}
	diag.add(diags, te.pos, "unsupported %s '%s'", label, te.name)
	return types.INVALID, false
}

@(private)
type_name :: proc(tt: ^types.Table, id: types.ID) -> string {
	return types.name_of(tt, id)
}

@(private)
new_expr :: proc(c: ^Checker) -> ^checked.Expr {
	e := new(checked.Expr)
	append(&c.procedure.exprs, e)
	return e
}

@(private)
new_stmt :: proc(c: ^Checker, kind: checked.Stmt_Kind, pos: int) -> ^checked.Stmt {
	s := new(checked.Stmt)
	s.kind = kind
	s.pos = pos
	s.no_bounds_check = c.no_bounds_depth > 0 || c.procedure.no_bounds_check
	s.or_err_index = -1
	append(&c.procedure.stmt_nodes, s)
	return s
}

// Named results may declare defaults (e.g. `(res: int = 1)`). Odin
// initializes those locals at procedure entry, before the body runs.
@(private)
check_named_return_defaults :: proc(c: ^Checker) -> bool {
	if c.procedure == nil || c.procedure_index < 0 || c.procedure_index >= len(c.program.procs) {
		return true
	}
	ok := true
	nret := len(c.program.procs[c.procedure_index].returns)
	for ri in 0 ..< nret {
		ret := c.program.procs[c.procedure_index].returns[ri]
		if ret.local < 0 || ret.default_expr == nil {
			continue
		}
		saved_expected := c.expected_type
		c.expected_type = ret.type
		convert_brace_literal(c, ret.default_expr, ret.type)
		expr := check_expr(c, ret.default_expr, false)
		c.expected_type = saved_expected
		c.procedure = &c.program.procs[c.procedure_index]
		if expr == nil {
			ok = false
			continue
		}
		if !coerce_expr(c, expr, ret.type) {
			diag.add(c.diags, ret.default_expr.pos, "cannot initialize result '%s' of type %s with value of type %s", ret.name, type_name(&c.program.types, ret.type), type_name(&c.program.types, expr.type))
			ok = false
			continue
		}
		stmt := new_stmt(c, .Init_Local, ret.default_expr.pos)
		stmt.local = ret.local
		stmt.expr = expr
		append(&c.procedure.stmts, stmt)
	}
	c.procedure = &c.program.procs[c.procedure_index]
	return ok
}

// Create the package-level storage backing an @(static) local. Returns the
// new global's index; zero-initialized unless an initializer is applied.
@(private)
mark_static_init_targets :: proc(c: ^Checker, gi: int) {
	if c.reach == nil || gi < 0 || gi >= len(c.program.globals) {
		return
	}
	for &init_mt in c.program.globals[gi].inits {
		if init_mt.kind == .Proc_Value {
			reach_mark_proc(c.reach, init_mt.target)
		}
	}
}

register_static_local :: proc(c: ^Checker, index: int, local_name: string, type: types.ID, pos: int, is_tls: bool = false) -> int {
	gi := len(c.program.globals)
	gname := fmt.aprintf("__odinc_static_%d_%s", gi, local_name)
	glob_index := len(c.program.globals)
	append(&c.program.globals, checked.Global{name = gname, type = type, pos = pos, zero_initialized = true, is_thread_local = is_tls})
	register_global_index(c.program, gname, glob_index)
	c.procedure.locals[index].is_static = true
	if c.procedure.static_globals == nil {
		c.procedure.static_globals = make(map[int]int)
	}
	c.procedure.static_globals[index] = gi
	if parent_statics_registry == nil {
		parent_statics_registry = make(map[string]map[string]int)
	}
	pk := c.procedure.name
	if parent_statics_registry[pk] == nil {
		parent_statics_registry[pk] = make(map[string]int)
	}
	inner_ps := parent_statics_registry[pk]
	inner_ps[local_name] = gi
	parent_statics_registry[pk] = inner_ps
	append(&parent_statics_list, Static_Entry{parent = pk, name = local_name, gi = gi, pos = pos})
	return gi
}

// Evaluate a compile-time initializer into a static local's global storage.
// Returns false when the expression is not a constant (caller falls back to
// assigning the checked initializer on each entry).
@(private)
static_global_init_from_expr :: proc(c: ^Checker, gi: int, expr: ^ast.Expr, type: types.ID) -> (result: bool) {
	if c.const_env == nil || expr == nil || type == types.INVALID {
		return false
	}
	saved_nd_sg := len(c.const_env.diags.items)
	saved_inits_sg := len(c.program.globals[gi].inits)
	defer if !result {
		resize(&c.const_env.diags.items, saved_nd_sg)
		resize(&c.program.globals[gi].inits, saved_inits_sg)
	}
	tt := &c.program.types
	k := types.kind_of(tt, type)
	if k == .Slice && (expr.kind == .Array_Literal || expr.kind == .Set_Literal) {
		elem_sg := types.elem_of(tt, type)
		arr_sg := types.add_array(tt, elem_sg, len(expr.args))
		buf_sg := make([]u8, types.size_of(tt, arr_sg))
		lit_inits_sg := make([dynamic]checked.Global_Init, 0, 4)
		if const_eval_aggregate_into(c.const_env, expr, arr_sg, buf_sg, 0, &lit_inits_sg) {
			backing_gi_sg := len(c.program.globals)
			append(&c.program.globals, checked.Global{
				name = fmt.aprintf("__odinc_static_slice_%d", backing_gi_sg),
				type = arr_sg,
				aggregate_bytes = buf_sg,
				inits = lit_inits_sg,
			})
			append(&c.program.globals[gi].inits, checked.Global_Init{
				kind = .Slice,
				offset = 0,
				target = backing_gi_sg,
				target_offset = 0,
				length = len(expr.args),
			})
			return true
		}
		delete(buf_sg)
		delete(lit_inits_sg)
		return false
	}
	#partial switch k {
	case .Struct, .Array, .Union, .Simd, .Bit_Set, .Soa:
		size := types.size_of(tt, type)
		buf := make([]u8, size)
		if !const_eval_aggregate_into(c.const_env, expr, type, buf, 0, &c.program.globals[gi].inits) {
			delete(buf)
			return false
		}
		c.program.globals[gi].aggregate_bytes = buf
		return true
	}
	if k == .Map {
		// Map globals are initialized at runtime; const-eval cannot
		// represent them and would only pollute diagnostics.
		return false
	}
	saved_exp := c.const_env.expected_type
	c.const_env.expected_type = type
	val, ok := const_eval_expr(c.const_env, expr, false)
	c.const_env.expected_type = saved_exp
	if !ok {
		return false
	}
	if val.bytes != nil {
		if len(val.bytes) != types.size_of(tt, type) {
			return false
		}
		buf := make([]u8, len(val.bytes))
		copy(buf, val.bytes)
		c.program.globals[gi].aggregate_bytes = buf
		return true
	}
	g := &c.program.globals[gi]
	#partial switch k {
	case .Bool:
		g.bool_value = val.bool_value if val.type == types.BOOL else val.int_value != 0
		return true
	case .F32, .F64:
		if val.type == types.F32 || val.type == types.F64 {
			g.float_value = val.float_value
		} else if types.is_integer(tt, val.type) {
			g.float_value = f64(i64(val.int_value))
		} else {
			return false
		}
		return true
	case .String, .CString:
		if val.type != types.STRING && val.type != types.CSTRING {
			return false
		}
		bytes := make([]u8, len(val.string_bytes))
		copy(bytes, val.string_bytes)
		str_len_g := len(bytes)
		if types.info_of(tt, type).string_encoding == 1 && types.info_of(tt, val.type).string_encoding == 0 {
			bytes = utf8_bytes_to_utf16le_bytes(bytes)
			str_len_g = len(bytes) / 2
		}
		g.string_bytes = bytes
		init_kind: checked.Global_Init_Kind = .String if k == .String else .CString
		append(&g.inits, checked.Global_Init{kind = init_kind, offset = 0, bytes = bytes, length = str_len_g})
		return true
	}
	if types.is_integer(tt, type) || types.is_enum(tt, type) || k == .Bit_Set || type == types.TYPEID {
		if val.type == type {
			g.int_value = val.int_value
			return true
		}
		if coerced, coerced_ok := const_int_to_type(tt, val, type); coerced_ok {
			g.int_value = coerced.int_value
			return true
		}
		if types.is_integer(tt, val.type) {
			g.int_value = wrap_int_value(tt, type, val.int_value)
			return true
		}
		return false
	}
	return false
}

@(private)
is_lvalue :: proc(e: ^checked.Expr) -> bool {
	#partial switch e.kind {
	case .Local, .Global, .Deref, .Field, .Index, .Swizzle:
		return true
	}
	return false
}

@(private)
deref_ref_local :: proc(c: ^Checker, base: ^checked.Expr) -> ^checked.Expr {
	// for-& loop variables (and other reference locals) are stored as
	// pointers with is_ref set; expression uses see the referenced value.
	if base != nil && base.kind == .Local && base.local >= 0 && base.local < len(c.procedure.locals) && c.procedure.locals[base.local].is_ref && types.kind_of(&c.program.types, base.type) == .Pointer {
		d := new_expr(c)
		d.kind = .Deref
		d.pos = base.pos
		d.left = base
		d.type = types.elem_of(&c.program.types, base.type)
		return d
	}
	return base
}

@(private)
negative_int_literal_magnitude :: proc(expr: ^checked.Expr) -> (u64, u64, bool) {
	if expr != nil && expr.kind == .Unary && expr.unary_op == .Neg && expr.left != nil &&
		expr.left.kind == .Int_Literal && expr.left.type == types.INT {
		return expr.left.int_value, expr.left.int_hi, true
	}
	return 0, 0, false
}

// Allow an untyped-style string literal to convert to cstring in typed contexts.
@(private)
same_proc_signature :: proc(tt: ^types.Table, a, b: types.ID) -> bool {
	if types.kind_of(tt, a) != .Procedure || types.kind_of(tt, b) != .Procedure {
		return false
	}
	pa := types.proc_data(tt, a)
	pb := types.proc_data(tt, b)
	ra := pa.returns[:]
	if len(ra) == 1 && ra[0] == types.VOID { ra = ra[:0] }
	rb := pb.returns[:]
	if len(rb) == 1 && rb[0] == types.VOID { rb = rb[:0] }
	if pa.is_variadic != pb.is_variadic || len(pa.params) != len(pb.params) || len(ra) != len(rb) {
		return false
	}
	pa_returns := ra
	pb_returns := rb
	_ = pa_returns
	_ = pb_returns
	for v, i in pa.params {
		if pb.params[i] != v {
			return false
		}
	}
	for v, i in ra {
		if rb[i] != v {
			return false
		}
	}
	return true
}

@(private)
checked_const_int_value :: proc(expr: ^checked.Expr) -> (u64, bool) {
	if expr == nil {
		return 0, false
	}
	#partial switch expr.kind {
	case .Int_Literal:
		return expr.int_value, true
	case .Ternary:
		if expr.left != nil && expr.left.kind == .Bool_Literal {
			branch_t := expr.right if expr.left.bool_value else expr.low
			if branch_t != nil {
				return checked_const_int_value(branch_t)
			}
		}
		return 0, false
	case .Binary:
		lv, lok := checked_const_int_value(expr.left)
		rv, rok := checked_const_int_value(expr.right)
		if !lok || !rok {
			return 0, false
		}
		#partial switch expr.binary_op {
		case .Add: return lv + rv, true
		case .Sub: return lv - rv, true
		case .Mul: return lv * rv, true
		case .Quo:
			if rv == 0 { return 0, false }
			return u64(i64(lv) / i64(rv)), true
		case .Rem, .Mod:
			if rv == 0 { return 0, false }
			return u64(i64(lv) % i64(rv)), true
		case .And: return lv & rv, true
		case .Or: return lv | rv, true
		case .Xor: return lv ~ rv, true
		case .Shl: return lv << uint(rv), true
		case .Shr: return lv >> uint(rv), true
		}
	case .Unary:
		if expr.unary_op == .Neg {
			v2, ok2 := checked_const_int_value(expr.left)
			return 0 - v2, ok2
		}
	}
	return 0, false
}


@(private)
u128_mag_to_f64 :: proc(lo: u64, hi: u64) -> f64 {
	mag := (u128(hi) << 64) | u128(lo)
	if mag == 0 {
		return 0
	}
	bits_total := 0
	tmp_mag := mag
	for tmp_mag != 0 {
		bits_total += 1
		tmp_mag >>= 1
	}
	shift_amt := bits_total - 53
	if shift_amt < 0 {
		mant := mag << uint(53 - bits_total)
		exp_field_l := u64(bits_total - 1 + 1023)
		bits_fl := (exp_field_l << 52) | u64(mant - (u128(1) << 52))
		return transmute(f64)bits_fl
	}
	mant := mag >> uint(shift_amt)
	if shift_amt > 0 {
		guard_bit := (mag >> uint(shift_amt - 1)) & 1
		sticky_mask := (u128(1) << uint(shift_amt - 1)) - 1
		sticky := (mag & sticky_mask) != 0
		if guard_bit != 0 && (sticky || (mant & 1) != 0) {
			mant += 1
		}
		if mant >= u128(1) << 53 {
			mant >>= 1
			bits_total += 1
		}
	}
	exp_field := u64(bits_total - 1 + 1023)
	bits_f := (exp_field << 52) | u64(mant - (u128(1) << 52))
	return transmute(f64)bits_f
}

@(private)
wide_literal_neg :: proc(e: ^ast.Expr) -> bool {
	neg := false
	cur := e
	for cur != nil && cur.kind == .Unary && cur.unary_op == .Neg {
		neg = !neg
		cur = cur.left
	}
	return neg
}

const_wide_to_f64 :: proc(val: Const_Value, neg_ast: bool) -> f64 {
	if !neg_ast {
		return const128_mag_to_f64(val.int_value, val.int_hi, false)
	}
	u_w: u128 = (u128(val.int_hi) << 64) | u128(val.int_value)
	mag_w: u128 = 0 - u_w
	return -const128_mag_to_f64(u64(mag_w), u64(mag_w >> 64), false)
}

const128_mag_to_f64 :: proc(lo: u64, hi: u64, neg: bool) -> f64 {
	fv := u128_mag_to_f64(lo, hi)
	return -fv if neg else fv
}

// Evaluate a constant integer expression as an arbitrary-precision sign plus
// a 128-bit magnitude, so values at or beyond 2^127 keep their true sign.
@(private)
checked_const_int_value128 :: proc(expr: ^checked.Expr) -> (lo: u64, hi: u64, neg: bool, ok: bool) {
	if expr == nil {
		return 0, 0, false, false
	}
	#partial switch expr.kind {
	case .Int_Literal:
		return expr.int_value, expr.int_hi, false, true
	case .Ternary:
		if expr.left != nil && expr.left.kind == .Bool_Literal {
			branch_t := expr.right if expr.left.bool_value else expr.low
			if branch_t != nil {
				return checked_const_int_value128(branch_t)
			}
		}
		return 0, 0, false, false
	case .Conversion:
		return checked_const_int_value128(expr.left)
	case .Unary:
		lv, lh, lneg, lok := checked_const_int_value128(expr.left)
		if !lok {
			return 0, 0, false, false
		}
		mag := (u128(lh) << 64) | u128(lv)
		#partial switch expr.unary_op {
		case .Neg:
			if mag == 0 {
				return 0, 0, false, true
			}
			return lv, lh, !lneg, true
		case .Complement:
			if !lneg {
				mag += 1
				return u64(mag), u64(mag >> 64), true, true
			}
			mag -= 1
			return u64(mag), u64(mag >> 64), false, true
		case:
			return 0, 0, false, false
		}
	case .Binary:
		lv, lh, lneg, lok := checked_const_int_value128(expr.left)
		rv, rh, rneg, rok := checked_const_int_value128(expr.right)
		if !lok || !rok {
			return 0, 0, false, false
		}
		a := (u128(lh) << 64) | u128(lv)
		b := (u128(rh) << 64) | u128(rv)
		res_mag: u128 = 0
		res_neg := false
		#partial switch expr.binary_op {
		case .Add, .Sub:
			bneg := rneg != (expr.binary_op == .Sub)
			if lneg == bneg {
				res_mag = a + b
				if res_mag < a { res_mag = ~u128(0) }
				res_neg = lneg
			} else if a >= b {
				res_mag = a - b
				res_neg = lneg
			} else {
				res_mag = b - a
				res_neg = bneg
			}
			if res_mag == 0 { res_neg = false }
		case .Mul:
			res_mag = a * b
			if b != 0 && res_mag / b != a { res_mag = ~u128(0) }
			res_neg = lneg != rneg
			if res_mag == 0 { res_neg = false }
		case .Quo:
			if b == 0 { return 0, 0, false, false }
			res_mag = a / b
			res_neg = lneg != rneg
			if res_mag == 0 { res_neg = false }
		case .Rem:
			if b == 0 { return 0, 0, false, false }
			res_mag = a % b
			res_neg = lneg
			if res_mag == 0 { res_neg = false }
		case .Mod:
			if b == 0 { return 0, 0, false, false }
			r := a % b
			if r == 0 {
				res_mag = 0
			} else if lneg {
				res_mag = b - r
			} else {
				res_mag = r
			}
			res_neg = false
		case .And, .Or, .Xor, .AndNot:
			abits := -a if lneg else a
			bbits := -b if rneg else b
			res_bits: u128 = 0
			#partial switch expr.binary_op {
			case .And: res_bits = abits & bbits
			case .Or: res_bits = abits | bbits
			case .Xor: res_bits = abits ~ bbits
			case .AndNot: res_bits = abits & ~bbits
			}
			if res_bits >> 127 != 0 {
				res_mag = -res_bits
				res_neg = true
			} else {
				res_mag = res_bits
				res_neg = false
			}
		case .Shl:
			if b >= 128 {
				if a == 0 {
					return 0, 0, false, true
				}
				return 0xffffffffffffffff, 0xffffffffffffffff, lneg, true
			}
			if a >> (128 - uint(b)) != 0 && b != 0 { res_mag = ~u128(0) } else { res_mag = a << uint(b) }
			res_neg = lneg
			if res_mag == 0 { res_neg = false }
		case .Shr:
			if !lneg {
				if b >= 128 {
					return 0, 0, false, true
				}
				res_mag = a >> uint(b)
				return u64(res_mag), u64(res_mag >> 64), false, true
			}
			if a == 0 {
				return 0, 0, false, true
			}
			if b >= 128 {
				return 1, 0, true, true
			}
			res_mag = (a + ((u128(1) << uint(b)) - 1)) >> uint(b)
			return u64(res_mag), u64(res_mag >> 64), true, true
		case:
			return 0, 0, false, false
		}
		return u64(res_mag), u64(res_mag >> 64), res_neg, true
	}
	return 0, 0, false, false
}

@(private)
checked_const_bool_value :: proc(expr: ^checked.Expr) -> (bool, bool) {
	if expr == nil {
		return false, false
	}
	#partial switch expr.kind {
	case .Bool_Literal:
		return expr.bool_value, true
	case .Int_Literal:
		if expr.type == types.BOOL {
			return expr.int_value != 0, true
		}
		return false, false
	case .Unary:
		if expr.unary_op == .Not {
			if v, ok := checked_const_bool_value(expr.left); ok {
				return !v, true
			}
			if v, ok := checked_const_int_value(expr.left); ok {
				return v == 0, true
			}
		}
	case .Binary:
		#partial switch expr.binary_op {
		case .LAnd:
			lv, lok := checked_const_bool_value(expr.left)
			rv, rok := checked_const_bool_value(expr.right)
			if lok && rok { return lv && rv, true }
		case .LOr:
			lv, lok := checked_const_bool_value(expr.left)
			rv, rok := checked_const_bool_value(expr.right)
			if lok && rok { return lv || rv, true }
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			lv, lok := checked_const_int_value(expr.left)
			rv, rok := checked_const_int_value(expr.right)
			if lok && rok {
				#partial switch expr.binary_op {
				case .Eq: return lv == rv, true
				case .Ne: return lv != rv, true
				case .Lt: return lv < rv, true
				case .Le: return lv <= rv, true
				case .Gt: return lv > rv, true
				case .Ge: return lv >= rv, true
				}
			}
		}
	case .Ternary:
		if expr.left != nil && expr.left.kind == .Bool_Literal {
			return checked_const_bool_value(expr.right if expr.left.bool_value else expr.low)
		}
	}
	return false, false
}

@(private)
// Evaluate a compile-time constant float expression over checked nodes
// (literals and arithmetic on them). Runtime values return ok=false.
checked_const_float_value :: proc(c: ^Checker, expr: ^checked.Expr) -> (f64, bool) {
	if expr == nil { return 0, false }
	#partial switch expr.kind {
	case .Float_Literal:
		return expr.float_value, true
	case .Int_Literal:
		if expr.int_hi != 0 { return 0, false }
		return f64(i64(expr.int_value)), true
	case .Unary:
		if expr.unary_op == .Neg && expr.left != nil {
			if v, ok := checked_const_float_value(c, expr.left); ok { return -v, true }
		}
		return 0, false
	case .Conversion:
		if expr.left != nil { return checked_const_float_value(c, expr.left) }
		return 0, false
	case .Binary:
		lv, lok := checked_const_float_value(c, expr.left)
		if !lok { return 0, false }
		rv, rok := checked_const_float_value(c, expr.right)
		if !rok { return 0, false }
		#partial switch expr.binary_op {
		case .Add: return lv + rv, true
		case .Sub: return lv - rv, true
		case .Mul: return lv * rv, true
		case .Quo:
			if rv == 0 { return 0, false }
			return lv / rv, true
		}
		return 0, false
	}
	return 0, false
}

is_const_int_expr :: proc(expr: ^checked.Expr) -> bool {
	if expr.kind == .Int_Literal && (expr.type == types.INT || expr.type == types.I32 || expr.type == types.U8 || expr.type == types.RUNE) {
		return true
	}
	if expr.type != types.INT && expr.type != types.RUNE {
		return false
	}
	#partial switch expr.kind {
	case .Int_Literal:
		return true
	case .Binary:
		return expr.left != nil && expr.right != nil && is_const_int_expr(expr.left) && is_const_int_expr(expr.right)
	case .Unary:
		return expr.left != nil && is_const_int_expr(expr.left)
	case .Ternary:
		return expr.left != nil && expr.left.kind == .Bool_Literal && expr.right != nil && expr.low != nil && is_const_int_expr(expr.right) && is_const_int_expr(expr.low)
	}
	return false
}

@(private)
fill_zero_value_expr :: proc(c: ^Checker, out: ^checked.Expr, tid: types.ID) {
	tt := &c.program.types
	out.type = tid
	base_tid := strip_distinct_id(tt, tid)
	k := types.kind_of(tt, base_tid)
	#partial switch k {
	case .Array, .Simd, .Matrix:
		info := types.info_of(tt, base_tid)
		out.kind = .Array_Literal
		out.args = make([]^checked.Expr, info.array_len)
		for i in 0 ..< info.array_len {
			child := new_expr(c)
			child.pos = out.pos
			out.args[i] = child
			fill_zero_value_expr(c, child, info.elem)
		}
	case .Struct:
		data := types.struct_data(tt, base_tid)
		out.kind = .Struct_Literal
		out.args = make([]^checked.Expr, len(data.fields))
		for fld, i in data.fields {
			child := new_expr(c)
			child.pos = out.pos
			out.args[i] = child
			fill_zero_value_expr(c, child, fld.type)
		}
	case .Bool:
		out.kind = .Bool_Literal
	case .Complex64, .Complex128, .Quaternion64, .Quaternion128, .Quaternion256:
		out.kind = .Complex_Construct
		elem_cx := types.elem_of(tt, base_tid)
		esize_cx := types.size_of(tt, elem_cx)
		ncomp_cx := types.size_of(tt, base_tid) / esize_cx if esize_cx > 0 else 2
		out.args = make([]^checked.Expr, ncomp_cx)
		for ci_cx in 0 ..< ncomp_cx {
			child_cx := new_expr(c)
			child_cx.pos = out.pos
			out.args[ci_cx] = child_cx
			fill_zero_value_expr(c, child_cx, elem_cx)
		}
	case .F16, .F32, .F64:
		out.kind = .Float_Literal
	case .Pointer, .Multi_Pointer, .CString, .Procedure, .Rawptr, .String, .Slice, .Any, .Union, .Dynamic, .Map:
		out.kind = .Nil_Literal
	case:
		out.kind = .Int_Literal
		out.int_value = 0
	}
}

@(private)
utf8_bytes_to_utf16le_bytes :: proc(bytes: []u8) -> []u8 {
	out := make([dynamic]u8, 0, len(bytes) * 2)
	defer delete(out)
	i := 0
	for i < len(bytes) {
		b0 := u32(bytes[i])
		cp: u32 = b0
		w := 1
		if b0 >= 0x80 {
			if b0 < 0xC2 {
				cp = 0xFFFD
			} else if b0 < 0xE0 {
				if i + 1 >= len(bytes) || bytes[i+1] & 0xC0 != 0x80 {
					cp = 0xFFFD
				} else {
					cp = ((b0 & 0x1F) << 6) | u32(bytes[i+1] & 0x3F)
					w = 2
				}
			} else if b0 < 0xF0 {
				if i + 2 >= len(bytes) || bytes[i+1] & 0xC0 != 0x80 || bytes[i+2] & 0xC0 != 0x80 {
					cp = 0xFFFD
				} else {
					cp = ((b0 & 0x0F) << 12) | (u32(bytes[i+1] & 0x3F) << 6) | u32(bytes[i+2] & 0x3F)
					if cp < 0x800 || (cp >= 0xD800 && cp < 0xE000) {
						cp = 0xFFFD
					} else {
						w = 3
					}
				}
			} else if b0 < 0xF5 {
				if i + 3 >= len(bytes) || bytes[i+1] & 0xC0 != 0x80 || bytes[i+2] & 0xC0 != 0x80 || bytes[i+3] & 0xC0 != 0x80 {
					cp = 0xFFFD
				} else {
					cp = ((b0 & 0x07) << 18) | (u32(bytes[i+1] & 0x3F) << 12) | (u32(bytes[i+2] & 0x3F) << 6) | u32(bytes[i+3] & 0x3F)
					if cp < 0x10000 || cp >= 0x110000 {
						cp = 0xFFFD
					} else {
						w = 4
					}
				}
			} else {
				cp = 0xFFFD
			}
		}
		if cp < 0x10000 {
			append(&out, u8(cp & 0xFF), u8((cp >> 8) & 0xFF))
		} else {
			v := cp - 0x10000
			hi := 0xD800 + (v >> 10)
			lo := 0xDC00 + (v & 0x3FF)
			append(&out, u8(hi & 0xFF), u8((hi >> 8) & 0xFF), u8(lo & 0xFF), u8((lo >> 8) & 0xFF))
		}
		i += w
	}
	res := make([]u8, len(out))
	copy(res, out[:])
	return res
}

@(private)
utf16le_bytes_to_utf8_bytes :: proc(bytes: []u8) -> []u8 {
	out := make([dynamic]u8, 0, len(bytes))
	defer delete(out)
	i := 0
	for i + 1 < len(bytes) {
		u0 := u32(bytes[i]) | (u32(bytes[i+1]) << 8)
		cp := u0
		w := 2
		if u0 >= 0xD800 && u0 < 0xDC00 {
			if i + 3 < len(bytes) {
				u1 := u32(bytes[i+2]) | (u32(bytes[i+3]) << 8)
				if u1 >= 0xDC00 && u1 < 0xE000 {
					cp = 0x10000 + ((u0 - 0xD800) << 10) + (u1 - 0xDC00)
					w = 4
				} else {
					cp = 0xFFFD
				}
			} else {
				cp = 0xFFFD
			}
		} else if u0 >= 0xDC00 && u0 < 0xE000 {
			cp = 0xFFFD
		}
		if cp < 0x80 {
			append(&out, u8(cp))
		} else if cp < 0x800 {
			append(&out, u8(0xC0 | (cp >> 6)), u8(0x80 | (cp & 0x3F)))
		} else if cp < 0x10000 {
			append(&out, u8(0xE0 | (cp >> 12)), u8(0x80 | ((cp >> 6) & 0x3F)), u8(0x80 | (cp & 0x3F)))
		} else {
			append(&out, u8(0xF0 | (cp >> 18)), u8(0x80 | ((cp >> 12) & 0x3F)), u8(0x80 | ((cp >> 6) & 0x3F)), u8(0x80 | (cp & 0x3F)))
		}
		i += w
	}
	res := make([]u8, len(out))
	copy(res, out[:])
	return res
}

// Intern an "Enum.Member" key into the table arena (presized before the
// decls phase; falls back to a fresh allocation if it ever fills up).
@(private)
enum_member_key :: proc(tt: ^types.Table, enum_name: string, member_name: string) -> string {
	need := len(enum_name) + 1 + len(member_name)
	if tt.enum_key_arena == nil || tt.enum_key_used + need > len(tt.enum_key_arena) {
		grown := make([]u8, (tt.enum_key_used + need) * 2 + 1024)
		copy(grown, tt.enum_key_arena[:tt.enum_key_used])
		// NOTE: old arena intentionally leaked; returned keys point into it.
		tt.enum_key_arena = grown
	}
	start := tt.enum_key_used
	copy(tt.enum_key_arena[start:start+len(enum_name)], enum_name)
	tt.enum_key_arena[start+len(enum_name)] = '.'
	copy(tt.enum_key_arena[start+len(enum_name)+1:start+need], member_name)
	tt.enum_key_used += need
	return string(tt.enum_key_arena[start:start+need])
}


// Cheap const-integer evaluation for enum member values: handles literals,
// arithmetic on them, integer conversions, and references to other consts
// whose declarations are themselves cheap. Returns false to fall back to
// full const_eval_expr.
@(private)
cheap_const_u64 :: proc(env: ^Const_Env, e: ^ast.Expr, depth: int) -> (u64, bool) {
	if e == nil || depth > 16 {
		return 0, false
	}
	#partial switch e.kind {
	case .Int_Literal:
		if e.int_hi != 0 {
			return 0, false
		}
		return e.int_value, true
	case .Char_Literal:
		return u64(e.int_value), true
	case .Unary:
		v, vok := cheap_const_u64(env, e.left, depth + 1)
		if !vok {
			return 0, false
		}
		#partial switch e.unary_op {
		case .Neg: return 0 - v, true
		case .Complement: return ~v, true
		case:
			return 0, false
		}
	case .Binary:
		lv, lok := cheap_const_u64(env, e.left, depth + 1)
		if !lok {
			return 0, false
		}
		rv, rok := cheap_const_u64(env, e.right, depth + 1)
		if !rok {
			return 0, false
		}
		#partial switch e.binary_op {
		case .Add:
			return lv + rv, true
		case .Sub:
			return lv - rv, true
		case .Mul:
			return lv * rv, true
		case .Quo:
			if rv == 0 { return 0, false }
			return lv / rv, true
		case .Rem:
			if rv == 0 { return 0, false }
			return lv % rv, true
		case .Shl:
			if rv >= 64 { return 0, false }
			return lv << uint(rv), true
		case .Shr:
			if rv >= 64 { return 0, false }
			return lv >> uint(rv), true
		case .And:
			return lv & rv, true
		case .Or:
			return lv | rv, true
		case .Xor:
			xr := lv ~ rv
			return xr, true
		case .AndNot:
			return lv &~ rv, true
		case:
			return 0, false
		}
	case .Ident:
		if env == nil {
			return 0, false
		}
		if iv_ch, iv_ch_ok := types.lookup_int_subst(env.tt, e.name); iv_ch_ok {
			return u64(iv_ch), true
		}
		if find_nested_override(env, e.name) != nil {
			return 0, false
		}
		ci := find_const_at(env, e.name, e.pos)
		if ci < 0 {
			return 0, false
		}
		if env.entries[ci].state == .Resolved {
			cv := env.entries[ci].value
			if cv.int_hi == 0 && (types.is_integer(env.tt, cv.type) || types.is_enum(env.tt, cv.type)) {
				return cv.int_value, true
			}
			return 0, false
		}
		return cheap_const_u64(env, env.entries[ci].decl.expr, depth + 1)
	case .Call:
		if len(e.args) == 1 {
			cb_ch := call_base_name(e.name)
			if cb_ch == "count_ones" || cb_ch == "count_zeros" || cb_ch == "count_leading_zeros" || cb_ch == "count_trailing_zeros" {
				av_ch2, av_ok_ch2 := cheap_const_u64(env, e.args[0], depth + 1)
				if !av_ok_ch2 {
					return 0, false
				}
				pop_ch := u64(0)
				for vv_ch := av_ch2; vv_ch != 0; {
					vv_ch &= vv_ch - 1
					pop_ch += 1
				}
				if cb_ch == "count_ones" { return pop_ch, true }
				if cb_ch == "count_zeros" { return 64 - pop_ch, true }
				if cb_ch == "count_leading_zeros" {
					if av_ch2 == 0 { return 64, true }
					lz_ch: u64 = 0
					vv2_ch := av_ch2
					for (vv2_ch & (u64(1) << 63)) == 0 {
						vv2_ch <<= 1
						lz_ch += 1
					}
					return lz_ch, true
				}
				if av_ch2 == 0 { return 64, true }
				tz_ch: u64 = 0
				vv3_ch := av_ch2
				for (vv3_ch & 1) == 0 {
					vv3_ch >>= 1
					tz_ch += 1
				}
				return tz_ch, true
			}
			if cb_ch == "constant_log2" || cb_ch == "log2" {
				av_ch, av_ok_ch := cheap_const_u64(env, e.args[0], depth + 1)
				if !av_ok_ch || av_ch == 0 {
					return 0, false
				}
				res_ch: u64 = 0
				v_ch := av_ch
				for v_ch > 1 {
					v_ch >>= 1
					res_ch += 1
				}
				return res_ch, true
			}
		}
		if len(e.args) == 1 && e.type_expr == nil {
			if tid, tid_ok := type_id_from_name(env.tt, e.name); tid_ok && types.is_integer(env.tt, tid) {
				return cheap_const_u64(env, e.args[0], depth + 1)
			}
			if ctid, ct_ok := conversion_target(e.name); ct_ok && types.is_integer(env.tt, ctid) {
				return cheap_const_u64(env, e.args[0], depth + 1)
			}
		}
		return 0, false
	case .Cast:
		return cheap_const_u64(env, e.left, depth + 1)
	case .Ternary:
		if e.left != nil && e.left.kind == .Bool_Literal {
			branch := e.right if e.left.bool_value else e.low
			return cheap_const_u64(env, branch, depth + 1)
		}
		return 0, false
	case:
		return 0, false
	}
	return 0, false
}


parent_statics_registry: map[string]map[string]int

Static_Entry :: struct {
	parent: string,
	name: string,
	gi: int,
	pos: int,
}

parent_statics_list: [dynamic]Static_Entry

// Choose the @static/thread_local globals visible to a nested proc declared
// at nested_pos: the latest declaration of each name at or before it
// (sequential scoping), falling back to the earliest for forward references.
select_parent_statics :: proc(parent_key: string, nested_pos: int) -> map[string]int {
	result := make(map[string]int)
	{
		best_pos := make(map[string]int)
		defer delete(best_pos)
		have_entries := false
		for e in parent_statics_list {
			if e.parent != parent_key {
				continue
			}
			have_entries = true
			if e.pos <= nested_pos {
				if cur, exists := best_pos[e.name]; !exists || e.pos > cur {
					best_pos[e.name] = e.pos
					result[e.name] = e.gi
				}
			}
		}
		if have_entries {
			for e in parent_statics_list {
				if e.parent != parent_key {
					continue
				}
				if _, exists := result[e.name]; !exists {
					result[e.name] = e.gi
				}
			}
			return result
		}
	}
	if parent_statics_registry != nil {
		if reg, ok := parent_statics_registry[parent_key]; ok {
			for k, v in reg {
				result[k] = v
			}
		}
	}
	return result
}

@(private)
string_enc_mismatch :: proc(tt: ^types.Table, a: types.ID, b: types.ID) -> bool {
	return types.info_of(tt, a).string_encoding != types.info_of(tt, b).string_encoding
}

@(private)
// int_literal_fits_type for wrapped two's-complement const results:
// a negative i64 result stored in u64 must also be accepted for
// signed wants it fits (e.g. -2*60*60 computed in u64 wrapping).
const_int_value_fits :: proc(tt: ^types.Table, v: u64, want: types.ID) -> bool {
	if int_literal_fits_type(tt, v, want) {
		return true
	}
	if i64(v) < 0 {
		mag := u64(0) - v
		return negative_literal_fits_type128(tt, mag, 0, want)
	}
	return false
}

coerce_expr :: proc(c: ^Checker, expr: ^checked.Expr, want: types.ID) -> bool {
	if expr.kind == .Int_Literal && expr.type == types.INT && want == types.INT {
		fits_cv := false
		if expr.int_wide {
			fits_cv = int_literal_fits_type128(&c.program.types, expr.int_value, expr.int_hi, want)
		} else {
			fits_cv = const_int_value_fits(&c.program.types, expr.int_value, want)
		}
		if !fits_cv {
			diag.add(c.diags, expr.pos, "integer literal is out of range for 'int'")
			return false
		}
	}
	if expr.type == want {
		return true
	}
	if types.kind_of(&c.program.types, want) == .Soa_Pointer && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, expr.type)) == .Struct {
		src_struct_cp := strip_distinct_id(&c.program.types, expr.type)
		// Find a using chain from src struct to a soa-pointer field of type `want`.
		find_cp :: proc(tt2: ^types.Table, sid: types.ID, want2: types.ID, depth2: int) -> (chain: [dynamic]int, types_out: [dynamic]types.ID, found2: bool) {
			if depth2 > 64 { return }
			data2 := types.struct_data(tt2, sid)
			for f2 in data2.fields {
				if !f2.is_using { continue }
				ft_base2 := strip_distinct_id(tt2, f2.type)
				if types.kind_of(tt2, ft_base2) == .Soa_Pointer && ft_base2 == want2 {
					chain = make([dynamic]int, 0, 2)
					types_out = make([dynamic]types.ID, 0, 2)
					append(&chain, f2.offset)
					append(&types_out, f2.type)
					return chain, types_out, true
				}
				if types.kind_of(tt2, ft_base2) == .Struct {
					sub_c, sub_t, sub_ok := find_cp(tt2, ft_base2, want2, depth2 + 1)
					if sub_ok {
						out_c := make([dynamic]int, 0, len(sub_c) + 1)
						out_t := make([dynamic]types.ID, 0, len(sub_t) + 1)
						append(&out_c, f2.offset)
						append(&out_t, f2.type)
						for oc2 in sub_c { append(&out_c, oc2) }
						for ot2 in sub_t { append(&out_t, ot2) }
						delete(sub_c)
						delete(sub_t)
						return out_c, out_t, true
					}
				}
			}
			return
		}
		chain_cp, chain_types_cp, found_cp := find_cp(&c.program.types, src_struct_cp, want, 0)
		if found_cp {
			saved_cp := new_expr(c)
			saved_cp^ = expr^
			cur_cp := saved_cp
			for ci_cp in 0 ..< len(chain_cp) {
				nd_cp := new_expr(c)
				nd_cp.kind = .Field
				nd_cp.pos = expr.pos
				nd_cp.left = cur_cp
				nd_cp.field_offset = chain_cp[ci_cp]
				nd_cp.type = chain_types_cp[ci_cp]
				cur_cp = nd_cp
			}
			delete(chain_cp)
			delete(chain_types_cp)
			expr^ = cur_cp^
			return true
		}
	}
	if expr.kind == .Int_Literal && expr.type == types.INT && expr.int_value == 0 && expr.int_hi == 0 {
		wk0 := types.kind_of(&c.program.types, want)
		if wk0 == .Array || wk0 == .Struct || wk0 == .Simd || wk0 == .Matrix {
			fill_zero_value_expr(c, expr, want)
			return true
		}
	}
	if expr.kind == .Set_Literal && len(expr.args) == 0 {
		wk := types.kind_of(&c.program.types, want)
		if wk == .Slice || wk == .String || wk == .Array || wk == .Simd || wk == .Bit_Set || wk == .Matrix {
			expr.type = want
			expr.kind = .Array_Literal if wk == .Array || wk == .Slice || wk == .Matrix else expr.kind
			return true
		}
		if wk == .Struct || wk == .Map || wk == .Dynamic || wk == .Union {
			expr.type = want
			expr.kind = .Struct_Literal if wk == .Struct else expr.kind
			return true
		}
	}
	if want == types.CONTEXT && expr.type != types.CONTEXT && types.find_runtime_context(&c.program.types) == expr.type {
		expr.type = want
		return true
	}
	if expr.type == types.CONTEXT && types.find_runtime_context(&c.program.types) == want {
		expr.type = want
		return true
	}
	if types.kind_of(&c.program.types, want) == .Matrix && types.info_of(&c.program.types, strip_distinct_id(&c.program.types, want)).mat_rows == types.info_of(&c.program.types, strip_distinct_id(&c.program.types, want)).mat_cols && (expr.kind == .Int_Literal || expr.kind == .Float_Literal || expr.type == types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, want))) {
		wi_m := types.info_of(&c.program.types, strip_distinct_id(&c.program.types, want))
		if wi_m.array_len > 0 {
			lanes_m := make([]^checked.Expr, wi_m.array_len)
			for i_m in 0 ..< wi_m.array_len {
				is_diag := wi_m.mat_rows > 0 && i_m % wi_m.mat_rows == i_m / wi_m.mat_rows
				cp_m := new_expr(c)
				if is_diag {
					cp_m^ = expr^
					coerce_expr(c, cp_m, wi_m.elem)
				} else {
					cp_m.pos = expr.pos
					fill_zero_value_expr(c, cp_m, wi_m.elem)
				}
				lanes_m[i_m] = cp_m
			}
			expr.kind = .Array_Literal
			expr.type = want
			expr.args = lanes_m
			return true
		}
	}
	if types.kind_of(&c.program.types, want) == .Simd && (expr.kind == .Int_Literal || expr.kind == .Float_Literal || expr.kind == .Bool_Literal || expr.type == types.elem_of(&c.program.types, want) || simd_scalar_can_broadcast(c, expr, types.elem_of(&c.program.types, want))) {
		wi := types.info_of(&c.program.types, want)
		if wi.array_len > 0 {
			lanes := make([]^checked.Expr, wi.array_len)
			for i in 0 ..< wi.array_len {
				cp := new_expr(c)
				cp^ = expr^
				if cp.type != wi.elem {
					if !coerce_expr(c, cp, wi.elem) {
						return false
					}
				}
				lanes[i] = cp
			}
			saved := expr^
			_ = saved
			expr.kind = .Array_Literal
			expr.type = want
			expr.args = lanes
			return true
		}
	}
	if types.kind_of(&c.program.types, want) == .Array && expr.kind != .Set_Literal && expr.kind != .Nil_Literal {
		wi_arr := types.info_of(&c.program.types, want)
		ek_arr := types.kind_of(&c.program.types, expr.type)
		can_bcast_arr := expr.type == wi_arr.elem || (types.is_integer(&c.program.types, wi_arr.elem) && expr.kind == .Int_Literal && (expr.type == types.INT || expr.type == types.RUNE || expr.type == wi_arr.elem)) || wi_arr.elem == types.RUNE && expr.type == types.RUNE || wi_arr.elem == types.BOOL && ek_arr == .Bool || (types.is_float(&c.program.types, wi_arr.elem) && (expr.kind == .Float_Literal || types.is_float(&c.program.types, expr.type)))
		if !can_bcast_arr && wi_arr.array_len > 0 {
			probe_arr := new_expr(c)
			probe_arr^ = expr^
			saved_diag_arr := len(c.diags.items)
			if coerce_expr(c, probe_arr, wi_arr.elem) && probe_arr.type == wi_arr.elem {
				can_bcast_arr = true
			} else {
				resize(&c.diags.items, saved_diag_arr)
			}
		}
		if can_bcast_arr {
			if wi_arr.array_len > 0 {
				lanes_arr := make([]^checked.Expr, wi_arr.array_len)
				for li_arr in 0 ..< wi_arr.array_len {
					cp_arr := new_expr(c)
					cp_arr^ = expr^
					cp_arr.pos = expr.pos
					if !coerce_expr(c, cp_arr, wi_arr.elem) {
						return false
					}
					lanes_arr[li_arr] = cp_arr
				}
				expr.kind = .Array_Literal
				expr.type = want
				expr.args = lanes_arr
				return true
			}
		}
	}
	if types.kind_of(&c.program.types, want) == .Struct && expr.kind == .Struct_Literal && len(expr.args) == 0 {
		expr.type = want
		return true
	}
	if types.kind_of(&c.program.types, want) == .Procedure && types.kind_of(&c.program.types, expr.type) == .Procedure && same_proc_signature(&c.program.types, expr.type, want) {
		expr.type = want
		return true
	}
	// Named/anonymous simd types with the same element and lanes are interchangeable.
	if types.kind_of(&c.program.types, want) == .Simd && types.kind_of(&c.program.types, expr.type) == .Simd {
		wi := types.info_of(&c.program.types, want)
		ei := types.info_of(&c.program.types, expr.type)
		if wi.elem == ei.elem && wi.array_len == ei.array_len {
			expr.type = want
			return true
		}
	}
	// Boxing conversion to `any`: wrap the expression in a Conversion node.
	if want == types.ANY && expr.type != types.ANY && expr.type != types.INVALID && expr.type != types.VOID {
		saved := expr^
		boxed := new_expr(c)
		boxed^ = saved
		expr.kind = .Conversion
		expr.type = want
		expr.left = boxed
		expr.right = nil
		expr.args = nil
		return true
	}
	// Reference variables (for &x in ...) auto-dereference to the element type.
	if expr.kind == .Local && c.procedure != nil && expr.local >= 0 && expr.local < len(c.procedure.locals) && c.procedure.locals[expr.local].is_ref && types.kind_of(&c.program.types, expr.type) == .Pointer && types.elem_of(&c.program.types, expr.type) == want {
		saved_ref := expr^
		deref_node := new_expr(c)
		deref_node^ = saved_ref
		expr.kind = .Deref
		expr.type = want
		expr.left = deref_node
		expr.right = nil
		expr.args = nil
		return true
	}
	// #subtype coercion: a struct with a single #subtype field coerces
	// to the field's type by extracting that field.
	{
		src_st := expr.type
		for types.is_distinct(&c.program.types, src_st) {
			src_st = types.elem_of(&c.program.types, src_st)
		}
		if types.kind_of(&c.program.types, src_st) == .Struct {
			for fld_st in types.struct_data(&c.program.types, src_st).fields {
				if fld_st.is_subtype && fld_st.type == want {
					saved_st := expr^
					inner_st := new_expr(c)
					inner_st^ = saved_st
					expr.kind = .Field
					expr.type = want
					expr.left = inner_st
					expr.right = nil
					expr.args = nil
					expr.field_offset = fld_st.offset
					return true
				}
			}
		}
	}
	// #subtype pointer coercion: ^Struct -> ^Field where the struct has a
	// single #subtype field of the destination type.
	{
		src_st_p := expr.type
		for types.is_distinct(&c.program.types, src_st_p) {
			src_st_p = types.elem_of(&c.program.types, src_st_p)
		}
		if types.kind_of(&c.program.types, src_st_p) == .Pointer {
			pointee_p := strip_distinct_id(&c.program.types, types.elem_of(&c.program.types, src_st_p))
			if types.kind_of(&c.program.types, pointee_p) == .Struct {
				for fld_p in types.struct_data(&c.program.types, pointee_p).fields {
					if fld_p.is_subtype && fld_p.type == want {
						saved_p := expr^
						inner_p := new_expr(c)
						inner_p^ = saved_p
						if fld_p.offset == 0 {
							expr.type = want
						} else {
							off_node_p := new_expr(c)
							off_node_p.kind = .Int_Literal
							off_node_p.type = types.INT
							off_node_p.pos = expr.pos
							off_node_p.int_value = u64(i64(fld_p.offset))
							expr.kind = .Binary
							expr.binary_op = .Add
							expr.left = inner_p
							expr.right = off_node_p
							expr.args = nil
							expr.type = want
						}
						return true
					}
				}
			}
		}
	}
	// ^Outer -> ^Inner (or [^] forms) through a promoted `using` field:
	// the pointer is adjusted by the field's offset.
	{
		src_k_up := types.kind_of(&c.program.types, expr.type)
		dst_k_up := types.kind_of(&c.program.types, want)
		if (src_k_up == .Pointer || src_k_up == .Multi_Pointer) && (dst_k_up == .Pointer || dst_k_up == .Multi_Pointer) && !(src_k_up == .Multi_Pointer && dst_k_up == .Pointer) {
			src_elem_up := strip_distinct_id(&c.program.types, types.elem_of(&c.program.types, expr.type))
			dst_elem_up := strip_distinct_id(&c.program.types, types.elem_of(&c.program.types, want))
			if types.kind_of(&c.program.types, src_elem_up) == .Struct && types.kind_of(&c.program.types, dst_elem_up) == .Struct && src_elem_up != dst_elem_up {
				if off_up, found_up := find_using_field_offset(&c.program.types, src_elem_up, dst_elem_up, 0); found_up {
					if off_up != 0 {
						saved_up := expr^
						inner_up := new_expr(c)
						inner_up^ = saved_up
						off_node_up := new_expr(c)
						off_node_up.kind = .Int_Literal
						off_node_up.type = types.INT
						off_node_up.pos = expr.pos
						off_node_up.int_value = u64(i64(off_up))
						expr.kind = .Binary
						expr.binary_op = .Add
						expr.left = inner_up
						expr.right = off_node_up
						expr.args = nil
					}
					expr.type = want
					return true
				}
			}
		}
	}
	// Pointer-family coercions involving rawptr.
	{
		src_k := types.kind_of(&c.program.types, expr.type)
		dst_k := types.kind_of(&c.program.types, want)
		is_ptr_family := proc(k: types.Kind) -> bool {
			return k == .Pointer || k == .Multi_Pointer || k == .CString || k == .Procedure || k == .Rawptr
		}
		if is_ptr_family(src_k) && is_ptr_family(dst_k) && (src_k == .Rawptr || dst_k == .Rawptr) {
			expr.type = want
			return true
		}
	}
	// &lvalue coerces ^T to [^]T when element types match.
	if types.kind_of(&c.program.types, want) == .Multi_Pointer && types.kind_of(&c.program.types, expr.type) == .Pointer {
		if types.elem_of(&c.program.types, want) == types.elem_of(&c.program.types, expr.type) {
			expr.type = want
			return true
		}
	}
	if expr.kind == .Address_Of && types.kind_of(&c.program.types, want) == .Multi_Pointer && types.kind_of(&c.program.types, expr.type) == .Pointer {
		if types.elem_of(&c.program.types, want) == types.elem_of(&c.program.types, expr.type) {
			expr.type = want
			return true
		}
	}
	tt := &c.program.types
	if expr.kind == .Nil_Literal {
		want_kind := types.kind_of(tt, want)
		if want_kind == .Union && expr.type != types.INVALID && expr.type != want {
			// Zero-filled compound literal of a concrete variant type
			// (e.g. `Array{}`): wrap in a Conversion so the union tag and
			// payload are emitted instead of a plain nil.
			saved_zl := expr^
			boxed_zl := new_expr(c)
			boxed_zl^ = saved_zl
			expr.kind = .Conversion
			expr.type = want
			expr.left = boxed_zl
			expr.right = nil
			expr.args = nil
			return true
		}
		if want_kind == .Pointer || want_kind == .Multi_Pointer || want_kind == .Slice || want_kind == .String || want_kind == .CString || want_kind == .Procedure || want_kind == .Rawptr || want_kind == .Any || want_kind == .Union || want_kind == .Bit_Set || want_kind == .Typeid || want_kind == .Map || want_kind == .Dynamic || want_kind == .Soa || types.is_enum(tt, want) {
			expr.type = want
			return true
		}
		return false
	}
	if expr.kind == .Int_Literal && (types.kind_of(tt, want) == .Pointer || types.kind_of(tt, want) == .Multi_Pointer || types.kind_of(tt, want) == .Rawptr) {
		if cv0b, ok0b := checked_const_int_value(expr); ok0b && cv0b == 0 {
			expr.type = want
			return true
		}
	}
	if expr.kind == .Ternary && types.is_integer(tt, want) && expr.right != nil && expr.low != nil {
		if is_const_int_expr(expr.right) && is_const_int_expr(expr.low) {
			rv_t, rv_tok := checked_const_int_value(expr.right)
			lv_t, lv_tok := checked_const_int_value(expr.low)
			if rv_tok && lv_tok && const_int_value_fits(tt, rv_t, want) && const_int_value_fits(tt, lv_t, want) {
				expr.type = want
				return true
			}
		}
		probe_r := new_expr(c)
		probe_r^ = expr.right^
		probe_l := new_expr(c)
		probe_l^ = expr.low^
		saved_td := len(c.diags.items)
		if coerce_expr(c, probe_r, want) && coerce_expr(c, probe_l, want) {
			expr.right = probe_r
			expr.low = probe_l
			expr.type = want
			return true
		}
		resize(&c.diags.items, saved_td)
	}
	if is_const_int_expr(expr) && types.is_integer(tt, want) && !(expr.kind == .Unary && expr.unary_op == .Neg && expr.left != nil && expr.left.kind == .Int_Literal) {
		if expr.kind == .Int_Literal {
			if int_literal_fits_type128(tt, expr.int_value, expr.int_hi, want) {
				expr.type = want
				return true
			}
		} else if cv2, cv_ok2 := checked_const_int_value(expr); cv_ok2 && const_int_value_fits(tt, cv2, want) {
			expr.type = want
			return true
		}
	}
	if expr.kind == .Int_Literal && (expr.type == types.INT || expr.type == types.U8 || expr.type == types.I32 || expr.type == types.RUNE) {
		if types.is_integer(tt, want) {
			fits_li := int_literal_fits_type128(tt, expr.int_value, expr.int_hi, want)
			if !fits_li && !expr.int_wide && i64(expr.int_value) < 0 {
				fits_li = negative_literal_fits_type128(tt, u64(0) - expr.int_value, 0, want)
			}
			if !fits_li {
				if want == types.INT {
					diag.add(c.diags, expr.pos, "integer literal is out of range for 'int'")
				}
				return false
			}
			expr.type = want
			return true
		}
		if types.is_float(tt, want) {
			expr.kind = .Float_Literal
			expr.type = want
			expr.float_value = const128_mag_to_f64(expr.int_value, expr.int_hi, false)
			return true
		}
	}
	if magnitude, mag_hi, is_neg := negative_int_literal_magnitude(expr); is_neg {
		if types.is_float(tt, want) {
			expr.kind = .Float_Literal
			expr.type = want
			expr.float_value = const128_mag_to_f64(magnitude, mag_hi, true)
			expr.left = nil
			expr.right = nil
			expr.args = nil
			return true
		}
		if types.is_integer(tt, want) {
			if !negative_literal_fits_type128(tt, magnitude, mag_hi, want) {
				if want == types.INT {
					diag.add(c.diags, expr.pos, "integer literal is out of range for 'int'")
				}
				return false
			}
			expr.type = want
			if expr.left != nil && expr.left.kind == .Int_Literal {
				expr.left.type = want
			}
			return true
		}
	}
	if expr.kind == .String_Literal && types.kind_of(tt, expr.type) == .String {
		want_k_str := types.kind_of(tt, want)
		if want_k_str == .String || want_k_str == .CString {
			src_enc_sl := types.info_of(tt, expr.type).string_encoding
			dst_enc_sl := types.info_of(tt, want).string_encoding
			if src_enc_sl != dst_enc_sl {
				if dst_enc_sl == 1 {
					expr.string_bytes = utf8_bytes_to_utf16le_bytes(expr.string_bytes)
				} else {
					expr.string_bytes = utf16le_bytes_to_utf8_bytes(expr.string_bytes)
				}
			}
			expr.type = want
			return true
		}
	}
	if expr.kind == .Unary && expr.unary_op == .Neg && expr.left != nil && expr.left.kind == .Float_Literal && types.is_float(tt, want) {
		if coerce_expr(c, expr.left, want) {
			expr.type = want
			return true
		}
		return false
	}
	if expr.kind == .Unary && expr.unary_op == .Neg && expr.left != nil && expr.left.kind == .Float_Literal && types.is_integer(tt, want) {
		// `-25e8` in an integer context: the magnitude is an untyped float
		// constant, so coerce it to the integer type and keep the negation.
		if coerce_expr(c, expr.left, want) {
			expr.type = want
			return true
		}
		return false
	}
	if expr.kind == .Float_Literal && types.is_float(tt, want) {
		expr.type = want
		return true
	}
	if expr.kind == .Float_Literal && types.is_integer(tt, want) {
		fv_ci := expr.float_value
		iv_ci := i64(fv_ci)
		if f64(iv_ci) == fv_ci {
			expr.kind = .Int_Literal
			expr.type = want
			expr.int_value = u64(iv_ci)
			return true
		}
		return false
	}
	if types.is_float(tt, want) && types.is_float(tt, expr.type) {
		// Constant float expressions (e.g. `1./16.`) fold to a literal of
		// the wanted type; runtime values do not implicitly convert.
		if fv_cf, fv_ok_cf := checked_const_float_value(c, expr); fv_ok_cf {
			expr.kind = .Float_Literal
			expr.type = want
			expr.float_value = fv_cf
			expr.left = nil
			expr.right = nil
			expr.args = nil
			return true
		}
	}
	if expr.kind == .Ternary && types.is_float(tt, want) && expr.right != nil && expr.low != nil {
		if coerce_expr(c, expr.right, want) && coerce_expr(c, expr.low, want) {
			expr.type = want
			return true
		}
	}
	if is_const_int_expr(expr) && types.is_float(tt, want) {
		if lo_cf, hi_cf, neg_cf, ok_cf := checked_const_int_value128(expr); ok_cf {
			expr.kind = .Float_Literal
			expr.type = want
			expr.float_value = const128_mag_to_f64(lo_cf, hi_cf, neg_cf)
			expr.left = nil
			expr.right = nil
			expr.args = nil
			return true
		}
	}
	{
		// Pointer upcast through a using-field at offset 0 (^Stmt -> ^Node).
		wb_u := strip_distinct_id(tt, want)
		ab_u := strip_distinct_id(tt, expr.type)
		if types.kind_of(tt, wb_u) == .Pointer && types.kind_of(tt, ab_u) == .Pointer {
			we_u := strip_distinct_id(tt, types.elem_of(tt, wb_u))
			ae_u := strip_distinct_id(tt, types.elem_of(tt, ab_u))
			if types.kind_of(tt, we_u) == .Struct && using_chain_to_struct(tt, ae_u, we_u) {
				expr.type = want
				return true
			}
		}
	}
	if types.is_distinct(tt, expr.type) && types.elem_of(tt, expr.type) == want {
		expr.type = want
		return true
	}
	if types.is_distinct(tt, want) && types.elem_of(tt, want) == expr.type {
		expr.type = want
		return true
	}
	if types.is_distinct(tt, want) {
		if expr.kind == .Int_Literal && expr.type == types.INT && types.is_integer(tt, want) && int_literal_fits_type(tt, expr.int_value, want) {
			expr.type = want
			return true
		}
		if expr.kind == .Float_Literal && types.is_float(tt, want) {
			expr.type = want
			return true
		}
		if expr.type == types.BOOL && types.kind_of(tt, want) == .Bool {
			expr.type = want
			return true
		}
	}
	if types.kind_of(tt, want) == .Bit_Set {
		if expr.kind == .Set_Literal {
			expr.type = want
			return true
		}
		if expr.kind == .Int_Literal && expr.type == types.INT {
			expr.type = want
			return true
		}
	}
	if is_b8_type(tt, want) && expr.type == types.BOOL && want != expr.type {
		saved_b8 := expr^
		boxed_b8 := new_expr(c)
		boxed_b8^ = saved_b8
		expr.kind = .Conversion
		expr.type = want
		expr.left = boxed_b8
		expr.right = nil
		expr.args = nil
		return true
	}
	if want == types.BOOL && is_b8_type(tt, expr.type) && expr.type != want {
		saved_b8b := expr^
		boxed_b8b := new_expr(c)
		boxed_b8b^ = saved_b8b
		expr.kind = .Conversion
		expr.type = want
		expr.left = boxed_b8b
		expr.right = nil
		expr.args = nil
		return true
	}
	if (expr.type == types.INT && want == types.U64) || (expr.type == types.U64 && want == types.INT) {
		saved_iu := expr^
		boxed_iu := new_expr(c)
		boxed_iu^ = saved_iu
		expr.kind = .Conversion
		expr.type = want
		expr.left = boxed_iu
		expr.right = nil
		expr.args = nil
		return true
	}
	if types.is_quaternion(tt, want) && types.is_quaternion(tt, expr.type) && expr.type != want {
		saved_q := expr^
		boxed_q := new_expr(c)
		boxed_q^ = saved_q
		expr.kind = .Conversion
		expr.type = want
		expr.left = boxed_q
		expr.right = nil
		expr.args = nil
		return true
	}
	if expr.kind == .Imaginary_Literal && types.is_quaternion(tt, want) {
		expr.type = want
		return true
	}
	if types.is_complex(tt, want) && types.is_complex(tt, expr.type) && want != expr.type {
		saved_cx := expr^
		boxed_cx := new_expr(c)
		boxed_cx^ = saved_cx
		expr.kind = .Conversion
		expr.type = want
		expr.left = boxed_cx
		expr.right = nil
		expr.args = nil
		return true
	}
	if types.is_complex(tt, want) && (types.is_integer(tt, expr.type) || types.is_float(tt, expr.type)) {
		saved := expr^
		boxed := new_expr(c)
		boxed^ = saved
		expr.kind = .Conversion
		expr.type = want
		expr.left = boxed
		expr.right = nil
		expr.args = nil
		return true
	}
	if (types.kind_of(tt, expr.type) == .Pointer && types.kind_of(tt, want) == .Multi_Pointer) || (types.kind_of(tt, expr.type) == .Multi_Pointer && types.kind_of(tt, want) == .Pointer) {
		if types.elem_of(tt, expr.type) == types.elem_of(tt, want) {
			saved_pm := expr^
			boxed_pm := new_expr(c)
			boxed_pm^ = saved_pm
			expr.kind = .Conversion
			expr.type = want
			expr.left = boxed_pm
			expr.right = nil
			expr.args = nil
			return true
		}
	}
	if types.kind_of(tt, expr.type) == .Struct {
		data_use := types.struct_data(tt, expr.type)
		for field_use in data_use.fields {
			if field_use.is_using && field_use.type == want {
				saved_use := expr^
				boxed_use := new_expr(c)
				boxed_use^ = saved_use
				expr.kind = .Field
				expr.field_offset = field_use.offset
				expr.left = boxed_use
				expr.right = nil
				expr.args = nil
				expr.type = want
				return true
			}
		}
	}
	if want == types.RAWPTR && (types.kind_of(tt, expr.type) == .Pointer || types.kind_of(tt, expr.type) == .Multi_Pointer || types.kind_of(tt, expr.type) == .CString) {
		saved_rp := expr^
		boxed_rp := new_expr(c)
		boxed_rp^ = saved_rp
		expr.kind = .Conversion
		expr.type = want
		expr.left = boxed_rp
		expr.right = nil
		expr.args = nil
		return true
	}
	if types.kind_of(tt, want) == .Union {
		udata := types.union_data(tt, want)
		if expr.kind == .Nil_Literal {
			if udata.no_nil {
				return false
			}
			saved_nil := expr^
			boxed_nil := new_expr(c)
			boxed_nil^ = saved_nil
			boxed_nil.type = types.VOID
			expr.kind = .Conversion
			expr.type = want
			expr.left = boxed_nil
			expr.right = nil
			expr.args = nil
			return true
		}
		// Pass 0 prefers an exact type match; pass 1 falls back to
		// literal-kind conversions (e.g. untyped float literal to the
		// only float variant).
		for pass_u in 0 ..< 2 {
		for variant in udata.variants {
			matched := false
			if expr.type == variant {
				matched = true
			} else if expr.type == types.CONTEXT && variant == types.find_runtime_context(tt) {
				matched = true
			} else if pass_u == 1 && expr.kind == .Int_Literal && expr.type == types.INT && types.is_integer(tt, variant) && int_literal_fits_type(tt, expr.int_value, variant) {
				expr.type = variant
				matched = true
			} else if pass_u == 1 && is_const_int_expr(expr) && types.is_integer(tt, variant) {
				if cv_u, cv_ok_u := checked_const_int_value(expr); cv_ok_u && const_int_value_fits(tt, cv_u, variant) {
					expr.type = variant
					matched = true
				}
			} else if pass_u == 1 && expr.kind == .Float_Literal && types.is_float(tt, variant) {
				expr.type = variant
				matched = true
			} else if pass_u == 1 && types.is_float(tt, variant) && (expr.kind == .Int_Literal || is_const_int_expr(expr)) {
				if coerce_expr(c, expr, variant) {
					matched = true
				}
			} else if pass_u == 1 && expr.kind == .String_Literal && (variant == types.STRING || variant == types.CSTRING) {
				expr.type = variant
				matched = true
			} else if pass_u == 1 && expr.kind == .Nil_Literal {
				vk := types.kind_of(tt, variant)
				if vk == .Pointer || vk == .Multi_Pointer || vk == .Slice || vk == .String || vk == .CString || vk == .Procedure || vk == .Rawptr || vk == .Any {
					expr.type = variant
					matched = true
				}
			} else if pass_u == 0 && ((expr.type == types.CONTEXT && variant == types.find_runtime_context(tt)) || (variant == types.CONTEXT && expr.type == types.find_runtime_context(tt))) {
				expr.type = variant
				matched = true
			} else if pass_u == 0 && types.kind_of(tt, expr.type) == .Procedure && types.kind_of(tt, variant) == .Procedure && same_proc_signature(tt, expr.type, variant) {
				matched = true
			}
			if matched {
				saved := expr^
				boxed := new_expr(c)
				boxed^ = saved
				expr.kind = .Conversion
				expr.type = want
				expr.left = boxed
				expr.right = nil
				expr.args = nil
				return true
			}
		}
		// Negative int literals need their own pass-1 check (magnitude
		// depends on the variant, and expr.type retagging must only
		// happen once a variant is chosen).
		if pass_u == 1 {
			if magnitude, mag_hi, is_neg := negative_int_literal_magnitude(expr); is_neg {
				for variant in udata.variants {
					if types.is_integer(tt, variant) && negative_literal_fits_type128(tt, magnitude, mag_hi, variant) {
						expr.type = variant
						saved := expr^
						boxed := new_expr(c)
						boxed^ = saved
						expr.kind = .Conversion
						expr.type = want
						expr.left = boxed
						expr.right = nil
						expr.args = nil
						return true
					}
				}
			}
		}
		}
	}
	return false
}

// Coerce a scalar operand (elem-typed value or numeric literal) to a
// #simd type by broadcasting, matching Odin simd-scalar binary ops.
simd_scalar_can_broadcast :: proc(c: ^Checker, ex: ^checked.Expr, elem: types.ID) -> bool {
	if ex == nil || elem == types.INVALID {
		return false
	}
	ek := types.kind_of(&c.program.types, ex.type)
	kk := types.kind_of(&c.program.types, elem)
	is_scalar :: proc(k: types.Kind) -> bool {
		return types.is_integer_kind(k) || k == .F16 || k == .F32 || k == .F64 || k == .Bool
	}
	if !is_scalar(ek) || !is_scalar(kk) {
		return false
	}
	probe := new_expr(c)
	probe^ = ex^
	return coerce_expr(c, probe, elem) && probe.type == elem
}

simd_broadcast_coerce :: proc(c: ^Checker, ex: ^checked.Expr, simd_ty: types.ID) -> bool {
	if ex == nil || simd_ty == types.INVALID {
		return false
	}
	if ex.type == simd_ty {
		return true
	}
	elem_bc := types.elem_of(&c.program.types, simd_ty)
	if elem_bc == types.INVALID {
		return false
	}
	if ex.kind == .Int_Literal && types.is_float(&c.program.types, elem_bc) {
		ex.kind = .Float_Literal
		ex.type = elem_bc
		ex.float_value = f64(i64(ex.int_value))
		ex.int_value = 0
		ex.int_hi = 0
		ex.left = nil
		ex.right = nil
		ex.args = nil
	}
	if ex.kind == .Float_Literal && types.is_integer(&c.program.types, elem_bc) {
		fv_bc := ex.float_value
		iv_bc := i64(fv_bc)
		if f64(iv_bc) != fv_bc {
			return false
		}
		ex.kind = .Int_Literal
		ex.type = types.INT
		ex.int_value = u64(iv_bc)
		ex.int_hi = 0
		ex.left = nil
		ex.right = nil
		ex.args = nil
	}
	if ex.kind == .Int_Literal && types.is_integer(&c.program.types, elem_bc) {
		if !int_literal_fits_type(&c.program.types, ex.int_value, elem_bc) {
			return false
		}
	}
	if ex.type == elem_bc || ex.kind == .Int_Literal || ex.kind == .Float_Literal || ex.kind == .Bool_Literal {
		return coerce_expr(c, ex, simd_ty)
	}
	if is_const_int_expr(ex) && types.is_integer(&c.program.types, elem_bc) {
		if cv_bc, cv_bc_ok := checked_const_int_value(ex); cv_bc_ok && int_literal_fits_type(&c.program.types, cv_bc, elem_bc) {
			saved_bc := ex^
			_ = saved_bc
			ex.kind = .Int_Literal
			ex.type = types.INT
			ex.int_value = cv_bc
			ex.int_hi = 0
				ex.left = nil
			ex.right = nil
			ex.args = nil
			return coerce_expr(c, ex, simd_ty)
		}
	}
	return false
}


@(private)
struct_literal_keyed_rec :: proc(c: ^Checker, struct_id: types.ID, args: []^ast.Expr, arg_names: []string, pos: int) -> (^checked.Expr, bool) {
	tt := &c.program.types
	data := types.struct_data(tt, struct_id)
	out := new_expr(c)
	out.kind = .Struct_Literal
	out.type = struct_id
	out.pos = pos
	if len(data.fields) > 0 {
		out.args = make([]^checked.Expr, len(data.fields))
	}
	handled := make([]bool, len(args))
	defer delete(handled)
	for f, fi in data.fields {
		direct_idx := -1
		for a, ai in args {
			if handled[ai] { continue }
			key := arg_names[ai] if ai < len(arg_names) else ""
			if key == f.name {
				direct_idx = ai
				break
			}
			_ = a
		}
		if direct_idx >= 0 {
			handled[direct_idx] = true
			arg := args[direct_idx]
			convert_brace_literal(c, arg, f.type)
			saved_exp := c.expected_type
			c.expected_type = f.type
			ca := check_expr(c, arg, false)
			c.expected_type = saved_exp
			if ca == nil {
				return nil, false
			}
			if !coerce_expr(c, ca, f.type) {
				diag.add(c.diags, arg.pos, "struct '%s' field '%s' has type %s, got %s", types.name_of(tt, struct_id), f.name, type_name(tt, f.type), type_name(tt, ca.type))
				return nil, false
			}
			out.args[fi] = ca
			continue
		}
		if f.is_using && types.kind_of(tt, f.type) == .Struct {
			sub_args := make([dynamic]^ast.Expr, 0, 2)
			sub_names := make([dynamic]string, 0, 2)
			for a, ai in args {
				if handled[ai] { continue }
				key := arg_names[ai] if ai < len(arg_names) else ""
				if key == "" { continue }
				if _, _, pok := find_promoted_field(tt, f.type, key, 0, 0); pok {
					append(&sub_args, a)
					append(&sub_names, key)
					handled[ai] = true
				}
			}
			if len(sub_args) > 0 {
				sub, sub_ok := struct_literal_keyed_rec(c, f.type, sub_args[:], sub_names[:], pos)
				if !sub_ok {
					delete(sub_args)
					delete(sub_names)
					return nil, false
				}
				out.args[fi] = sub
			}
			delete(sub_args)
			delete(sub_names)
		}
	}
	for a, ai in args {
		if !handled[ai] {
			key := arg_names[ai] if ai < len(arg_names) else ""
			is_dup := false
			for fld_dup in data.fields {
				if fld_dup.name == key {
					is_dup = true
					break
				}
			}
			if is_dup {
				diag.add(c.diags, a.pos, "duplicate field '%s' in struct '%s' literal", key, types.name_of(tt, struct_id))
			} else {
				diag.add(c.diags, a.pos, "struct '%s' has no field '%s'", types.name_of(tt, struct_id), key)
			}
			return nil, false
		}
	}
	return out, true
}

@(private)
// Search for `name` reachable through using fields crossing into a #soa^ pointer.
// Returns chain of field offsets from the outermost struct down to the soa-pointer
// field, plus the final field offset within the SOA element struct and its type.
find_soa_ptr_chain :: proc(tt: ^types.Table, struct_id: types.ID, name: string, depth: int) -> (chain: [dynamic]int, chain_types: [dynamic]types.ID, elem_offset: int, field_type: types.ID, soa_type: types.ID, found: bool) {
	if depth > 64 {
		return
	}
	data := types.struct_data(tt, struct_id)
	for f in data.fields {
		if !f.is_using {
			continue
		}
		ft_base := strip_distinct_id(tt, f.type)
		if types.kind_of(tt, ft_base) == .Soa_Pointer {
			sp_info := types.info_of(tt, ft_base)
			elem_struct := strip_distinct_id(tt, types.info_of(tt, sp_info.elem).elem)
			if types.kind_of(tt, elem_struct) == .Struct {
				if off2, ft2, ok2 := find_promoted_field(tt, elem_struct, name, 0, 0); ok2 {
					chain = make([dynamic]int, 0, 2)
					chain_types = make([dynamic]types.ID, 0, 2)
					append(&chain, f.offset)
					append(&chain_types, f.type)
					return chain, chain_types, off2, ft2, sp_info.elem, true
				}
			}
		} else if types.kind_of(tt, ft_base) == .Struct {
			sub_chain, sub_types, sub_off, sub_ft, sub_soa, sub_ok := find_soa_ptr_chain(tt, ft_base, name, depth + 1)
			if sub_ok {
				out_chain := make([dynamic]int, 0, len(sub_chain) + 1)
				out_types := make([dynamic]types.ID, 0, len(sub_types) + 1)
				append(&out_chain, f.offset)
				append(&out_types, f.type)
				for oc in sub_chain { append(&out_chain, oc) }
				for ot in sub_types { append(&out_types, ot) }
				delete(sub_chain)
				delete(sub_types)
				return out_chain, out_types, sub_off, sub_ft, sub_soa, true
			}
		}
	}
	return
}

// Offset of `target` struct type reachable from `struct_id` through a
// chain of `using` fields (for ^Outer -> ^Inner pointer coercions).
@(private)
find_using_field_offset :: proc(tt: ^types.Table, struct_id: types.ID, target: types.ID, depth: int) -> (offset: int, found: bool) {
	if depth > 64 {
		return 0, false
	}
	data := types.struct_data(tt, struct_id)
	for f in data.fields {
		if !f.is_using {
			continue
		}
		ft_base := strip_distinct_id(tt, f.type)
		if ft_base == target {
			return f.offset, true
		}
		if types.kind_of(tt, ft_base) == .Struct {
			if sub_off, sub_ok := find_using_field_offset(tt, ft_base, target, depth + 1); sub_ok {
				return f.offset + sub_off, true
			}
		}
	}
	return 0, false
}

// True when `from_id` reaches `to_id` through using-fields at offset 0
// (pointer upcast shares the address).
using_chain_to_struct :: proc(tt: ^types.Table, from_id_in: types.ID, to_id: types.ID) -> bool {
	cur := from_id_in
	for _ in 0 ..< 32 {
		cur = strip_distinct_id(tt, cur)
		if cur == to_id { return true }
		if types.kind_of(tt, cur) != .Struct { return false }
		next_id := types.INVALID
		for fld_uc in types.struct_data(tt, cur).fields {
			if fld_uc.is_using && fld_uc.offset == 0 {
				ft_uc := strip_distinct_id(tt, fld_uc.type)
				if ft_uc == to_id { return true }
				if types.kind_of(tt, ft_uc) == .Struct {
					next_id = ft_uc
					break
				}
			}
		}
		if next_id == types.INVALID { return false }
		cur = next_id
	}
	return false
}

type_has_field_named :: proc(tt: ^types.Table, tid_in: types.ID, name: string) -> bool {
	tid := tid_in
	for types.kind_of(tt, tid) == .Pointer {
		tid = types.elem_of(tt, tid)
	}
	tid = strip_distinct_id(tt, tid)
	if types.kind_of(tt, tid) != .Struct && types.kind_of(tt, tid) != .Soa {
		return false
	}
	for fld_hf in types.struct_data(tt, tid).fields {
		if fld_hf.name == name {
			return true
		}
	}
	_, _, found_hf := find_promoted_field(tt, tid, name, 0, 0)
	return found_hf
}

find_promoted_field :: proc(tt: ^types.Table, struct_id_in: types.ID, name: string, base_offset: int, depth: int) -> (offset: int, type: types.ID, found: bool) {
	if depth > 64 {
		return 0, types.INVALID, false
	}
	struct_id := struct_id_in
	for types.kind_of(tt, struct_id) == .Pointer {
		struct_id = types.elem_of(tt, struct_id)
	}
	struct_id = strip_distinct_id(tt, struct_id)
	if types.kind_of(tt, struct_id) != .Struct && types.kind_of(tt, struct_id) != .Soa {
		return 0, types.INVALID, false
	}
	data := types.struct_data(tt, struct_id)
	// Direct fields take precedence.
	for f in data.fields {
		if f.name == name {
			return base_offset + f.offset, f.type, true
		}
	}
	// Search promoted fields from `using` value fields.
	for f in data.fields {
		if !f.is_using {
			continue
		}
		if types.kind_of(tt, f.type) != .Struct {
			continue
		}
		off, ft, ok := find_promoted_field(tt, f.type, name, base_offset + f.offset, depth + 1)
		if ok {
			return off, ft, true
		}
	}
	return 0, types.INVALID, false
}

@(private)
decl_has_dollar_param :: proc(decl: ^ast.Proc, name: string) -> bool {
	if decl == nil || name == "" {
		return false
	}
	for &p in decl.params {
		if len(p.name) == len(name) + 1 && p.name[0] == '$' && p.name[1:] == name {
			return true
		}
	}
	return false
}

@(private)
type_contains_const_ptr :: proc(tt: ^types.Table, tid: types.ID, depth: int) -> bool {
	if depth > 16 {
		return false
	}
	base := tid
	for types.is_distinct(tt, base) {
		base = types.elem_of(tt, base)
	}
	k := types.kind_of(tt, base)
	#partial switch k {
	case .String, .CString, .Pointer, .Multi_Pointer, .Slice, .Dynamic:
		return true
	case .Array, .Simd:
		return type_contains_const_ptr(tt, types.info_of(tt, base).elem, depth + 1)
	case .Struct:
		for fld in types.struct_data(tt, base).fields {
			if type_contains_const_ptr(tt, fld.type, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private)
checked_expr_from_const_value :: proc(c: ^Checker, pos: int, name: string, v: Const_Value) -> ^checked.Expr {
	out := new_expr(c)
	out.pos = pos
	out.type = v.type
	if v.bytes != nil && type_contains_const_ptr(&c.program.types, v.type, 0) {
		// String/pointer contents are not retained in the const byte image;
		// signal the caller to re-check the declaration expression instead.
		return nil
	}
	if v.bytes != nil {
		decoded_ac := decode_const_value_expr(c, v.type, v.bytes, 0)
		decoded_ac.pos = pos
		return decoded_ac
	}
	if types.is_enum(&c.program.types, v.type) {
		out.kind = .Int_Literal
		out.int_value = v.int_value
	} else if types.kind_of(&c.program.types, v.type) == .Bit_Set {
		out.kind = .Int_Literal
		out.int_value = v.int_value
	} else if types.is_integer(&c.program.types, v.type) || v.type == types.TYPEID {
		if v.type == types.INT && !v.int_wide && i64(v.int_value) < 0 {
			left := new_expr(c)
			left.kind = .Int_Literal
			left.type = types.INT
			left.pos = pos
			left.int_value = 0 - v.int_value
			out.kind = .Unary
			out.unary_op = .Neg
			out.left = left
		} else {
			out.kind = .Int_Literal
			out.int_value = v.int_value
			out.int_hi = v.int_hi
			out.int_wide = v.int_wide
		}
	} else if types.kind_of(&c.program.types, v.type) == .Slice {
		// A slice const backed by a single synthesized global would be
		// shared (and mutated) across every reference; Odin materializes
		// a fresh copy per reference. Signal re-check of the decl expr.
		return nil
	} else if types.kind_of(&c.program.types, v.type) == .Procedure {
		out.kind = .Proc_Value
		out.callee = int(v.int_value)
	} else if types.is_quaternion(&c.program.types, v.type) || types.is_complex(&c.program.types, v.type) {
		out.kind = .Complex_Construct
		elem_cv := types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, v.type))
		ncomp_cv := 4 if types.is_quaternion(&c.program.types, v.type) else 2
		out.args = make([]^checked.Expr, ncomp_cv)
		for ci_cv in 0 ..< ncomp_cv {
			arg_cv := new_expr(c)
			arg_cv.kind = .Float_Literal
			arg_cv.type = elem_cv
			arg_cv.pos = pos
			switch ci_cv {
			case 0: arg_cv.float_value = v.float_value
			case 1: arg_cv.float_value = v.imag_value
			case 2: arg_cv.float_value = v.j_value
			case 3: arg_cv.float_value = v.k_value
			}
			out.args[ci_cv] = arg_cv
		}
	} else {
		switch v.type {
		case types.F16, types.F32, types.F64:
			out.kind = .Float_Literal
			out.float_value = v.float_value
		case types.BOOL:
			out.kind = .Bool_Literal
			out.bool_value = v.bool_value
		case types.CSTRING, types.STRING:
			bytes := make([]u8, len(v.string_bytes))
			copy(bytes, v.string_bytes)
			out.kind = .String_Literal
			out.string_bytes = bytes
		case:
			diag.add(c.diags, pos, "constant '%s' has no value", name)
			return nil
		}
	}
	return out
}

@(private)
check_expr :: proc(c: ^Checker, e: ^ast.Expr, allow_i64_min_magnitude: bool) -> ^checked.Expr {
	return check_expr_impl(c, e, allow_i64_min_magnitude, false)
}

@(private)
is_b8_type :: proc(tt: ^types.Table, id: types.ID) -> bool {
	if !types.is_distinct(tt, id) {
		return false
	}
	name_b8 := types.name_of(tt, id)
	for ci := len(name_b8) - 1; ci >= 0; ci -= 1 {
		if name_b8[ci] == '$' {
			name_b8 = name_b8[ci+1:]
			break
		}
	}
	return name_b8 == "b8" || name_b8 == "b16" || name_b8 == "b32" || name_b8 == "b64"
}

@(private)
ast_is_untyped_int_const :: proc(c: ^Checker, e: ^ast.Expr) -> bool {
	if e == nil {
		return false
	}
	#partial switch e.kind {
	case .Int_Literal, .Char_Literal:
		return true
	case .Ident:
		if c == nil || scopes_lookup(&c.scopes, e.name) >= 0 {
			return false
		}
		if c.const_env != nil && find_const(c.const_env, e.name) >= 0 {
			return true
		}
		return false
	case .Unary:
		return e.unary_op != .Not && ast_is_untyped_int_const(c, e.left)
	case .Binary:
		return ast_is_untyped_int_const(c, e.left) && ast_is_untyped_int_const(c, e.right)
	}
	return false
}

@(private)
collect_quat_terms :: proc(ex: ^checked.Expr, neg: bool, comp: int, terms: ^[4][dynamic]^checked.Expr, signs: ^[4][dynamic]bool) -> bool {
	if ex == nil {
		return true
	}
	#partial switch ex.kind {
	case .Binary:
		if ex.binary_op == .Add {
			return collect_quat_terms(ex.left, neg, comp, terms, signs) && collect_quat_terms(ex.right, neg, comp, terms, signs)
		}
		if ex.binary_op == .Sub {
			return collect_quat_terms(ex.left, neg, comp, terms, signs) && collect_quat_terms(ex.right, !neg, comp, terms, signs)
		}
		return false
	case .Unary:
		if ex.unary_op == .Neg {
			return collect_quat_terms(ex.left, !neg, comp, terms, signs)
		}
		return false
	case .Conversion:
		return collect_quat_terms(ex.left, neg, comp, terms, signs)
	case .Complex_Construct:
		for ci_c in 0 ..< 4 {
			if ci_c < len(ex.args) && ex.args[ci_c] != nil {
				if !collect_quat_terms(ex.args[ci_c], neg, ci_c, terms, signs) {
					return false
				}
			}
		}
		return true
	case .Int_Literal, .Float_Literal:
		append(&terms[comp], ex)
		append(&signs[comp], neg)
		return true
	case .Imaginary_Literal:
		ci := ex.or_index + 1
		if ci < 1 || ci > 3 {
			return false
		}
		append(&terms[ci], ex)
		append(&signs[ci], neg)
		return true
	}
	return false
}

// True when a callee name is a live polymorphic substitution (type
// parameter or value parameter of the procedure being instantiated).
// Const-alias rewriting in check_call must not hijack such names: a
// package-level const that happens to share the parameter's name (e.g.
// a proc-group alias `T :: get` colliding with a `$T` type parameter's
// conversion call `T(x)`) would otherwise be resolved as the callee.
@(private)
callee_name_is_substed :: proc(c: ^Checker, name: string) -> bool {
	tt := &c.program.types
	if _, ok := types.lookup_subst(tt, name); ok { return true }
	if _, ok := types.lookup_int_subst(tt, name); ok { return true }
	if len(name) > 0 && name[0] != '$' && len(name) < 63 {
		buf: [64]u8
		buf[0] = '$'
		for i in 0 ..< len(name) { buf[1 + i] = name[i] }
		dname := string(buf[:1 + len(name)])
		if _, ok := types.lookup_subst(tt, dname); ok { return true }
		if _, ok := types.lookup_int_subst(tt, dname); ok { return true }
	}
	return false
}

@(private)
check_expr_impl :: proc(c: ^Checker, e: ^ast.Expr, allow_i64_min_magnitude: bool, allow_multi: bool) -> ^checked.Expr {
	#partial switch e.kind {
	case .Int_Literal:
		_ = allow_i64_min_magnitude
		if e.type_expr != nil {
			tid_ce, tid_ce_ok := resolve_type_expr(&c.program.types, e.type_expr, c.diags, "type")
			if !tid_ce_ok {
				return nil
			}
			out_te := new_expr(c)
			out_te.kind = .Int_Literal
			out_te.type = types.TYPEID
			out_te.pos = e.pos
			out_te.int_value = u64(tid_ce)
			return out_te
		}
		if e.int_overflow {
			if c.expected_type != types.INVALID && types.is_float(&c.program.types, c.expected_type) {
				out_fl := new_expr(c)
				out_fl.kind = .Float_Literal
				out_fl.type = c.expected_type
				out_fl.pos = e.pos
				out_fl.float_value = const128_mag_to_f64(e.int_value, e.int_hi, false)
				return out_fl
			}
			diag.add(c.diags, e.pos, "integer literal overflows 128 bits")
			return nil
		}
		out := new_expr(c)
		out.kind = .Int_Literal
		out.type = types.INT
		out.pos = e.pos
		out.int_value = e.int_value
		out.int_hi = e.int_hi
		out.int_wide = e.int_hi != 0 || e.int_value > 0x7fffffffffffffff
		return out

	case .Imaginary_Literal:
		out := new_expr(c)
		out.kind = .Imaginary_Literal
		out.type = types.COMPLEX128 if e.imag_component == 0 else types.QUAT256
		out.or_index = e.imag_component
		out.pos = e.pos
		out.float_value = e.float_value
		return out

	case .Float_Literal:
		out := new_expr(c)
		out.kind = .Float_Literal
		out.type = types.F64
		out.pos = e.pos
		out.float_value = e.float_value
		out.float_bits = e.float_bits
		out.float_ndigits = e.float_ndigits
		return out

	case .Char_Literal:
		out := new_expr(c)
		out.kind = .Int_Literal
		out.type = types.RUNE
		out.pos = e.pos
		out.int_value = e.int_value
		return out

	case .Bool_Literal:
		out := new_expr(c)
		out.kind = .Bool_Literal
		out.type = types.BOOL
		out.pos = e.pos
		out.bool_value = e.bool_value
		return out

	case .Nil_Literal:
		out := new_expr(c)
		out.kind = .Nil_Literal
		out.type = types.INVALID
		out.pos = e.pos
		return out

	case .String_Literal:
		bytes := make([]u8, len(e.string_bytes))
		copy(bytes, e.string_bytes)
		out := new_expr(c)
		out.kind = .String_Literal
		out.type = types.STRING
		out.pos = e.pos
		out.string_bytes = bytes
		return out

	case .Ident:
		if e.name == "_" || (len(e.name) >= 2 && e.name[len(e.name)-2:] == "$_") {
			out := new_expr(c)
			out.kind = .Int_Literal
			out.type = types.INT
			out.pos = e.pos
			out.int_value = 0
			return out
		}
		index := scopes_lookup(&c.scopes, e.name)
		if index >= 0 {
			out := new_expr(c)
			out.pos = e.pos
			out.type = c.procedure.locals[index].type
			if c.procedure.locals[index].is_static {
				gi_st := c.procedure.static_globals[index]
				out.kind = .Global
				out.global = gi_st
			} else {
				out.kind = .Local
				out.local = index
			}
			return out
		}

		// Mangled names embed the original after the first '$' (e.g.
		// "__pkg0$name$file1" for file-private symbols, whose uses are
		// rewritten while local decl names are not). Try both the
		// segment after the first '$' and the legacy suffix. A plain-named
		// local must not shadow a mangled global from ANOTHER package
		// (e.g. local `stdout` vs os.stdout), but within the same package
		// the rewrite ambiguity resolves to the local.
		same_pkg_fb := true
		{
			pkg_prefix_of :: proc(nm: string) -> string {
				if len(nm) > 6 && nm[:6] == "__pkg$" {
					for ci_p in 6 ..< len(nm) {
						if nm[ci_p] == '$' { return nm[:ci_p] }
					}
				}
				if strings.has_prefix(nm, "__pkg") {
					for ci_p in 5 ..< len(nm) {
						if nm[ci_p] == '$' { return nm[:ci_p] }
					}
				}
				return ""
			}
			ep_fb := pkg_prefix_of(e.name)
			pp_fb := pkg_prefix_of(c.procedure.name) if c.procedure != nil else ""
			if pp_fb == "" {
				pp_fb = "__pkg0"
			}
			if ep_fb != "" && ep_fb != pp_fb {
				same_pkg_fb = false
			}
		}
		if same_pkg_fb || find_global(c.program, e.name) < 0 {
			cand_names: [3]string
			cand_count := 0
			{
				base_name := e.name
				for ci_suf := len(base_name) - 1; ci_suf >= 0; ci_suf -= 1 {
					if base_name[ci_suf] == '$' {
						base_name = base_name[ci_suf+1:]
						break
					}
				}
				if base_name != e.name {
					cand_names[cand_count] = base_name
					cand_count += 1
				}
			}
			if idx_dollar := strings.index_byte(e.name, '$'); idx_dollar >= 0 {
				rest_dollar := e.name[idx_dollar+1:]
				// Segment before the first '$' ("name$file0" form).
				cand_pre := e.name[:idx_dollar]
				seen_pre := false
				for ci_pre in 0 ..< cand_count { if cand_names[ci_pre] == cand_pre { seen_pre = true } }
				if cand_pre != "" && cand_pre != e.name && !seen_pre {
					cand_names[cand_count] = cand_pre
					cand_count += 1
				}
				cand_mid := rest_dollar
				if idx2_dollar := strings.index_byte(rest_dollar, '$'); idx2_dollar >= 0 {
					cand_mid = rest_dollar[:idx2_dollar]
				}
				seen_mid := false
				for ci_mid in 0 ..< cand_count { if cand_names[ci_mid] == cand_mid { seen_mid = true } }
				if cand_mid != e.name && !seen_mid {
					cand_names[cand_count] = cand_mid
					cand_count += 1
				}
			}
			for cand_i in 0 ..< cand_count {
				if index2 := scopes_lookup(&c.scopes, cand_names[cand_i]); index2 >= 0 {
					out := new_expr(c)
					out.pos = e.pos
					out.type = c.procedure.locals[index2].type
					if c.procedure.locals[index2].is_static {
						out.kind = .Global
						out.global = c.procedure.static_globals[index2]
					} else {
						out.kind = .Local
						out.local = index2
					}
					return out
				}
			}
		}
		for i := len(c.scopes.usings) - 1; i >= 0; i -= 1 {
			base_expr := c.scopes.usings[i]
			struct_id := base_expr.type
			if types.kind_of(&c.program.types, struct_id) == .Pointer {
				struct_id = types.elem_of(&c.program.types, struct_id)
			}
			if types.kind_of(&c.program.types, struct_id) == .Soa_Pointer {
				struct_id = types.info_of(&c.program.types, strip_distinct_id(&c.program.types, struct_id)).elem
				struct_id = types.info_of(&c.program.types, strip_distinct_id(&c.program.types, struct_id)).elem
			}
			if types.kind_of(&c.program.types, struct_id) != .Struct {
				continue
			}
			if off, ft, ok := find_promoted_field(&c.program.types, struct_id, e.name, 0, 0); ok {
				out := new_expr(c)
				out.kind = .Field
				out.pos = e.pos
				out.left = base_expr
				out.field_offset = off
				out.type = ft
				return out
			}
		}

		if iv, iv_ok := types.lookup_int_subst(&c.program.types, e.name); iv_ok {
			out := new_expr(c)
			out.kind = .Int_Literal
			out.pos = e.pos
			out.type = types.INT
			if at2, at2_ok := types.lookup_int_subst_type(&c.program.types, e.name); at2_ok {
				out.type = at2
			}
			if out.type == types.BOOL {
				out.kind = .Bool_Literal
				out.bool_value = iv != 0
				out.int_value = u64(iv)
				return out
			}
			if out.type == types.INT && iv < 0 {
				left_n := new_expr(c)
				left_n.kind = .Int_Literal
				left_n.type = types.INT
				left_n.pos = e.pos
				left_n.int_value = u64(-(i64(iv)))
				out.kind = .Unary
				out.unary_op = .Neg
				out.left = left_n
				return out
			}
			out.int_value = u64(iv)
			return out
		}
		{
			dbuf := make([]u8, 1 + len(e.name))
			dbuf[0] = '$'
			copy(dbuf[1:], e.name)
			iv2, iv2_ok := types.lookup_int_subst(&c.program.types, string(dbuf))
			at4, at4_ok := types.lookup_int_subst_type(&c.program.types, string(dbuf))
			delete(dbuf)
			if iv2_ok {
				out := new_expr(c)
				out.kind = .Int_Literal
				out.pos = e.pos
				out.type = types.INT
				if at4_ok {
					out.type = at4
				}
				if out.type == types.BOOL {
					out.kind = .Bool_Literal
					out.bool_value = iv2 != 0
					out.int_value = u64(iv2)
					return out
				}
				if out.type == types.INT && iv2 < 0 {
					left_n2 := new_expr(c)
					left_n2.kind = .Int_Literal
					left_n2.type = types.INT
					left_n2.pos = e.pos
					left_n2.int_value = u64(-(i64(iv2)))
					out.kind = .Unary
					out.unary_op = .Neg
					out.left = left_n2
					return out
				}
				out.int_value = u64(iv2)
				return out
			}
		}
		if sv_subst, sv_subst_ok := types.lookup_string_subst(&c.program.types, e.name); sv_subst_ok {
			pi_sub := find_proc(c.program, sv_subst)
			if pi_sub < 0 {
				// Fallback: try to resolve by base/suffixed name.
				for _pi_scan in 0 ..< len(c.program.procs) {
					pn_scan := c.program.procs[_pi_scan].name
					if pn_scan == sv_subst || strings.has_suffix(pn_scan, fmt.aprintf("$%s", sv_subst)) || strings.has_suffix(pn_scan, fmt.aprintf("%%%s", sv_subst)) {
						pi_sub = _pi_scan
						break
					}
				}
			}
			if pi_sub >= 0 {
				out := new_expr(c)
				out.kind = .Proc_Value
				out.pos = e.pos
				out.callee = pi_sub
				out.type = proc_type_id_for_checked_proc(&c.program.types, &c.program.procs[pi_sub])
				return out
			}
			out := new_expr(c)
			out.kind = .String_Literal
			out.pos = e.pos
			out.type = types.STRING
			out.string_bytes = transmute([]u8)sv_subst
			return out
		}
		if e.name != "context" {
		if tid_name, tid_found := type_id_from_name(&c.program.types, e.name); tid_found {
			out := new_expr(c)
			out.kind = .Int_Literal
			out.pos = e.pos
			out.type = types.TYPEID
			out.int_value = u64(tid_name)
			return out
		}
		}
		if c.const_env != nil {
			if ov_decl := find_nested_override(c.const_env, e.name); ov_decl != nil && ov_decl.expr != nil && !(ov_decl.expr.kind == .Ident && ov_decl.expr.name == e.name) {
				saved_exp_ov := c.expected_type
				saved_nd_ov := len(c.diags.items)
				if cv_ov, cv_ov_ok := const_eval_expr(c.const_env, ov_decl.expr, false); cv_ov_ok {
					resize(&c.diags.items, saved_nd_ov)
					if out_ov_const := checked_expr_from_const_value(c, e.pos, e.name, cv_ov); out_ov_const != nil {
						c.expected_type = saved_exp_ov
						return out_ov_const
					}
				} else {
					resize(&c.diags.items, saved_nd_ov)
				}
				out_ov := check_expr(c, ov_decl.expr, false)
				c.expected_type = saved_exp_ov
				if out_ov != nil {
					return out_ov
				}
			}
			ci := find_const_at(c.const_env, e.name, e.pos)
			if ci >= 0 {
				if !resolve_const(c.const_env, ci) && !expr_mentions_proc(c.const_env.entries[ci].decl.expr, c.program) {
					return nil
				}
				if c.const_env.entries[ci].state == .Resolved {
					v := c.const_env.entries[ci].value
					if out_const := checked_expr_from_const_value(c, e.pos, e.name, v); out_const != nil {
						return out_const
					}
					saved_exp_decl := c.expected_type
					out_decl := check_expr(c, c.const_env.entries[ci].decl.expr, false)
					c.expected_type = saved_exp_decl
					if out_decl != nil {
						return out_decl
					}
					return nil
				}
			}
		}

		gi := find_global(c.program, e.name)
		if gi >= 0 {
			out := new_expr(c)
			out.kind = .Global
			out.type = c.program.globals[gi].type
			out.pos = e.pos
			out.global = gi
			return out
		}

		if tmpl_idx_v := find_generic_template(c, e.name); tmpl_idx_v >= 0 {
			if true {
				tmpl_v := &c.templates^[tmpl_idx_v]
				bounds_v := make([]types.ID, len(tmpl_v.poly_names))
				bounds_ok_v := true
				partial_v := false
				int_bounds_v := make([dynamic]Int_Bound, 0, 2)
				defer delete(int_bounds_v)
				for pn_v, pi_v in tmpl_v.poly_names {
					if decl_has_dollar_param(tmpl_v.decl, pn_v) {
						partial_v = true
						continue
					}
					if bv, bv_ok := types.lookup_subst(&c.program.types, pn_v); bv_ok {
						bounds_v[pi_v] = bv
					} else if iv_v, iv_v_ok := types.lookup_int_subst(&c.program.types, pn_v); iv_v_ok {
						append(&int_bounds_v, Int_Bound{name = pn_v, value = iv_v})
					} else {
						dbuf_v := make([]u8, 1 + len(pn_v))
						dbuf_v[0] = '$'
						copy(dbuf_v[1:], pn_v)
						iv_v2, iv_v2_ok := types.lookup_int_subst(&c.program.types, string(dbuf_v))
						bound_name_v := string(dbuf_v)
						if iv_v2_ok {
							append(&int_bounds_v, Int_Bound{name = bound_name_v, value = iv_v2})
						} else {
							partial_v = true
						}
					}
					if false {
						bounds_ok_v = false
					}
				}
				if bounds_ok_v && partial_v {
					bounds_copy := make([]types.ID, len(bounds_v))
					copy(bounds_copy, bounds_v)
					ints_copy := make([]Int_Bound, len(int_bounds_v))
					copy(ints_copy, int_bounds_v[:])
					delete(bounds_v)
					if c.alias_records == nil {
						// dynamic zero value ok
					}
					append(&c.alias_records, Template_Alias{tidx = tmpl_idx_v, bounds = bounds_copy, int_bounds = ints_copy})
					rec_idx_v := len(c.alias_records) - 1
					param_ids_v := make([dynamic]types.ID, 0, 4)
					defer delete(param_ids_v)
					param_names_v := make([dynamic]string, 0, 4)
					defer delete(param_names_v)
					for &pp_v in tmpl_v.decl.params {
						if len(pp_v.name) > 0 && pp_v.name[0] == '$' { continue }
						if pp_v.type_expr != nil {
							scratch_pv: diag.List
							ptid_v, ptid_v_ok := resolve_type_expr(&c.program.types, pp_v.type_expr, &scratch_pv, "parameter type")
							diag.destroy(&scratch_pv)
							if ptid_v_ok { append(&param_ids_v, ptid_v) } else { append(&param_ids_v, types.INT) }
						} else {
							append(&param_ids_v, types.INT)
						}
						append(&param_names_v, pp_v.name)
					}
					ret_ids_v := make([dynamic]types.ID, 0, 2)
					defer delete(ret_ids_v)
					for &rp_v in tmpl_v.decl.returns {
						if rp_v.type_expr != nil {
							scratch_rv: diag.List
							rtid_v, rtid_v_ok := resolve_type_expr(&c.program.types, rp_v.type_expr, &scratch_rv, "return type")
							diag.destroy(&scratch_rv)
							if rtid_v_ok { append(&ret_ids_v, rtid_v) } else { append(&ret_ids_v, types.INT) }
						} else {
							append(&ret_ids_v, types.INT)
						}
					}
					is_variadic_v := false
					variadic_elem_v: types.ID = types.INVALID
					variadic_index_v := -1
					for pp2_v, pp2_i in tmpl_v.decl.params {
						if pp2_v.variadic {
							is_variadic_v = true
							variadic_index_v = pp2_i
							if pp2_v.type_expr != nil {
								scratch_vv: diag.List
								vtid_v, vtid_v_ok := resolve_type_expr(&c.program.types, pp2_v.type_expr, &scratch_vv, "variadic type")
								diag.destroy(&scratch_vv)
								if vtid_v_ok { variadic_elem_v = vtid_v }
							}
						}
					}
					proc_type_v := types.add_proc_type(&c.program.types, param_ids_v[:], ret_ids_v[:], is_variadic_v, true, variadic_elem_v, variadic_index_v, param_names_v[:])
					out := new_expr(c)
					out.kind = .Proc_Value
					out.pos = e.pos
					out.callee = -2
					out.or_index = rec_idx_v
					out.type = proc_type_v
					return out
				}
				if bounds_ok_v {
					empty_ints := int_bounds_v[:]
					inst_v, inst_v_ok := instantiate_generic(c, tmpl_idx_v, bounds_v, empty_ints)
					delete(bounds_v)
					if inst_v_ok {
						out := new_expr(c)
						out.kind = .Proc_Value
						out.pos = e.pos
						out.callee = inst_v
						out.type = c.expected_type if types.kind_of(&c.program.types, c.expected_type) == .Procedure else proc_type_id_for_checked_proc(&c.program.types, &c.program.procs[inst_v])
						return out
					}
				} else {
					delete(bounds_v)
				}
			}
			diag.add(c.diags, e.pos, "polymorphic procedure '%s' cannot be used as a value", e.name)
			return nil
		}
		if c.proc_groups != nil {
			if gi_gv := find_proc_group_index(c, e.name, false); gi_gv >= 0 {
				matches_gv := make([dynamic]int, 0, 4)
				defer delete(matches_gv)
				for mg in c.proc_groups^[gi_gv].members {
					if mg < 0 {
						continue
					}
					mt_gv := proc_type_id_for_checked_proc(&c.program.types, &c.program.procs[mg])
					if c.expected_type == types.INVALID || types.kind_of(&c.program.types, c.expected_type) != .Procedure || same_proc_signature(&c.program.types, mt_gv, c.expected_type) {
						append(&matches_gv, mg)
					}
				}
				if len(matches_gv) == 1 {
					mi_gv := matches_gv[0]
					out := new_expr(c)
					out.kind = .Proc_Value
					out.pos = e.pos
					out.callee = mi_gv
					out.type = proc_type_id_for_checked_proc(&c.program.types, &c.program.procs[mi_gv])
					return out
				}
				if len(matches_gv) > 1 {
					diag.add(c.diags, e.pos, "ambiguous procedure group '%s' used as a value", e.name)
					return nil
				}
			}
		}
		if count_procs_named(c.program, e.name) > 1 {
			diag.add(c.diags, e.pos, "ambiguous procedure group '%s' used as a value", e.name)
			return nil
		}
		if pi := find_proc(c.program, e.name); pi >= 0 {
			out := new_expr(c)
			out.kind = .Proc_Value
			out.pos = e.pos
			out.callee = pi
			out.type = proc_type_id_for_checked_proc(&c.program.types, &c.program.procs[pi])
			return out
		}

		if e.name == "context" {
			out := new_expr(c)
			out.kind = .Int_Literal
			out.type = types.CONTEXT
			out.pos = e.pos
			out.int_value = 0
			return out
		}
		if s_builtin, ok_builtin := builtin_string_const(e.name); ok_builtin {
			out := new_expr(c)
			out.kind = .String_Literal
			out.type = types.STRING
			out.pos = e.pos
			out.string_bytes = make([]u8, len(s_builtin))
			copy(out.string_bytes, s_builtin)
			return out
		}
		if e.name == "ODIN_TEST" {
			out_tm := new_expr(c)
			out_tm.kind = .Bool_Literal
			out_tm.type = types.BOOL
			out_tm.pos = e.pos
			out_tm.bool_value = test_mode_active
			out_tm.int_value = 1 if test_mode_active else 0
			return out_tm
		}
		{
			bc_names := [24]string{"ODIN_ARCH", "ODIN_OS", "ODIN_ENDIAN", "ODIN_PLATFORM_SUBTARGET", "ODIN_DEFAULT_TO_NIL_ALLOCATOR", "ODIN_BEDROCK", "ODIN_NO_CRT", "ODIN_USE_SEPARATE_MODULES", "ODIN_NO_ENTRY_POINT", "__ODIN_LLVM_F16_SUPPORTED", "ODIN_NO_RTTI", "ODIN_DISABLE_ASSERT", "ODIN_ERROR_POS_STYLE", "ODIN_OPTIMIZATION_MODE", "ODIN_BUILD_MODE", "NO_DEFAULT_TEMP_ALLOCATOR", "ODIN_SANITIZER_FLAGS", "ODIN_VALGRIND_SUPPORT", "ODIN_NO_BOUNDS_CHECK", "ODIN_NO_TYPE_ASSERT", "ODIN_DEFAULT_TO_PANIC_ALLOCATOR", "ODIN_TEST", "__ODIN_INTERNAL_BY_REFERENCE", "ODIN_DEBUG"}
			bc_types := [24]string{"Odin_Arch", "Odin_OS", "Odin_Endian", "Odin_Platform_Subtarget", "bool", "bool", "bool", "bool", "bool", "bool", "bool", "bool", "Error_Pos_Style", "Odin_Optimization_Mode", "Odin_Build_Mode", "bool", "Odin_Sanitizer_Flags", "bool", "bool", "bool", "bool", "bool", "bool", "bool"}
			bc_vals := [24]u64{1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
			for bc_i in 0 ..< 17 {
				if e.name == bc_names[bc_i] {
					btid := types.BOOL if bc_types[bc_i] == "bool" else types.find_named(&c.program.types, bc_types[bc_i])
					if btid != types.INVALID {
						out := new_expr(c)
						out.kind = .Bool_Literal if bc_types[bc_i] == "bool" else .Int_Literal
						out.type = btid
						out.pos = e.pos
						out.int_value = bc_vals[bc_i]
						out.bool_value = bc_vals[bc_i] != 0
						return out
					}
				}
			}
		}
diag.add(c.diags, e.pos, "undeclared identifier '%s'", e.name)
		return nil

	case .Unary:
		allow_min := e.unary_op == .Neg && e.left != nil && e.left.kind == .Int_Literal
		left := check_expr(c, e.left, allow_i64_min_magnitude || allow_min)
		if left == nil {
			return nil
		}
		out := new_expr(c)
		out.kind = .Unary
		out.pos = e.pos
		out.unary_op = checked.Unary_Op(e.unary_op)
		out.left = left
		switch e.unary_op {
		case .Complement:
			is_simd_comp := (types.is_simd(&c.program.types, left.type) || types.kind_of(&c.program.types, left.type) == .Array) && (types.is_integer(&c.program.types, types.elem_of(&c.program.types, left.type)) || types.kind_of(&c.program.types, types.elem_of(&c.program.types, left.type)) == .Bool)
			if !types.is_integer(&c.program.types, left.type) && types.kind_of(&c.program.types, left.type) != .Bit_Set && !is_simd_comp {
				diag.add(c.diags, e.pos, "unary '~' requires an integer or bit_set operand, got %s", type_name(&c.program.types, left.type))
				return nil
			}
			out.type = left.type
		case .Neg:
			if !types.is_integer(&c.program.types, left.type) && !types.is_float(&c.program.types, left.type) && !types.is_complex(&c.program.types, left.type) && !types.is_quaternion(&c.program.types, left.type) && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, left.type)) != .Matrix && !((types.is_simd(&c.program.types, left.type) || types.kind_of(&c.program.types, left.type) == .Array) && (types.is_float(&c.program.types, types.elem_of(&c.program.types, left.type)) || types.is_integer(&c.program.types, types.elem_of(&c.program.types, left.type)))) {
				diag.add(c.diags, e.pos, "unary '-' requires an integer or float operand, got %s", type_name(&c.program.types, left.type))
				return nil
			}
			if left.kind == .Int_Literal && left.type == types.INT {
				allow_wide_neg := c.expected_type != types.INVALID && ((types.is_integer(&c.program.types, c.expected_type) && types.integer_size(&c.program.types, c.expected_type) >= 16) || types.is_float(&c.program.types, c.expected_type))
				// -(1 << 127) is the i128 minimum and is representable even
				// though the positive magnitude is not.
				if left.int_value == 0 && left.int_hi == (u64(1) << 63) {
					allow_wide_neg = true
				}
				if !allow_wide_neg && (left.int_hi != 0 || left.int_value > (u64(1) << 63)) {
					diag.add(c.diags, e.pos, "integer literal is out of range for 'int'")
					return nil
				}
			}
			out.type = left.type
		case .Not:
			if left.type != types.BOOL && !is_b8_type(&c.program.types, left.type) {
				diag.add(c.diags, e.pos, "unary '!' requires a 'bool' operand, got %s", type_name(&c.program.types, left.type))
				return nil
			}
			out.type = left.type
		}
		return out

	case .Hash_Directive:
	{
		if c.const_env == nil {
			diag.add(c.diags, e.pos, "#hash requires a compile-time constant")
			return nil
		}
		data_hd, data_ok_hd := hash_directive_const_bytes(c.const_env, e.left)
		if !data_ok_hd {
			diag.add(c.diags, e.pos, "#hash requires a compile-time constant")
			return nil
		}
		hv_hd, hv_ok_hd := hash_directive_value(e.name, data_hd)
		if !hv_ok_hd {
			diag.add(c.diags, e.pos, "unknown hash algorithm '%s'", e.name)
			return nil
		}
		out := new_expr(c)
		out.kind = .Int_Literal
		out.type = types.INT
		out.pos = e.pos
		out.int_value = hv_hd
		if hv_hd > 0x7fffffffffffffff {
			out.int_hi = 0
		}
		return out
	}

	case .Load:
		{
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'#load' expects a file path argument")
				return nil
			}
			env_ld: ^Const_Env = c.const_env
			tmp_env_ld: Const_Env
			if env_ld == nil {
				tmp_env_ld = Const_Env{tt = &c.program.types, diags = c.diags, program = c.program, enums = c.enums, ast_file = c.ast_file}
				env_ld = &tmp_env_ld
			}
			pv_ld, pv_ok_ld := const_eval_expr(env_ld, e.args[0], false)
			if !pv_ok_ld || (pv_ld.type != types.STRING && pv_ld.type != types.CSTRING) {
				diag.add(c.diags, e.pos, "'#load' path must be a compile-time string")
				return nil
			}
			bytes_ld, bytes_ok_ld := read_load_file(env_ld, e.pos, string(pv_ld.string_bytes))
			if !bytes_ok_ld {
				return nil
			}
			target_ld := types.add_slice(&c.program.types, types.U8)
			if e.type_expr != nil {
				t_ld, t_ok_ld := resolve_type_expr(&c.program.types, e.type_expr, c.diags, "load type")
				if !t_ok_ld || t_ld == types.INVALID {
					return nil
				}
				target_ld = t_ld
			}
			tk_ld := types.kind_of(&c.program.types, target_ld)
			if tk_ld == .String || tk_ld == .CString {
				out_ld := new_expr(c)
				out_ld.kind = .String_Literal
				out_ld.pos = e.pos
				out_ld.type = target_ld
				out_ld.string_bytes = bytes_ld
				return out_ld
			}
			if tk_ld == .Slice {
				if types.elem_of(&c.program.types, target_ld) != types.U8 {
					diag.add(c.diags, e.pos, "'#load' slice target must be []byte, got %s", type_name(&c.program.types, target_ld))
					return nil
				}
				out_ld2 := new_expr(c)
				out_ld2.kind = .Load_Data
				out_ld2.pos = e.pos
				out_ld2.type = target_ld
				out_ld2.string_bytes = bytes_ld
				return out_ld2
			}
			if tk_ld == .Array {
				diag.add(c.diags, e.pos, "'#load' invalid type, expected a string, or slice of simple types, got %s", type_name(&c.program.types, target_ld))
				return nil
			}
			diag.add(c.diags, e.pos, "'#load' target type must be string, cstring, []byte, or [N]byte, got %s", type_name(&c.program.types, target_ld))
			return nil
		}

	case .Caller_Location:
		out := new_expr(c)
		out.kind = .Caller_Location
		out.type = types.CALLER_LOCATION
		out.pos = e.pos
		out.loc_proc = e.name
		if e.call_loc != nil {
			out.int_value = u64(e.call_loc.line)
			out.or_index = e.call_loc.col
			out.string_bytes = make([]u8, len(e.call_loc.file))
			copy(out.string_bytes, e.call_loc.file)
		}
		return out

	case .Cast:
	{
		target, target_ok := resolve_type_expr(&c.program.types, e.type_expr, c.diags, "cast type")
		if !target_ok {
			return nil
		}
		saved_exp_cast := c.expected_type
		c.expected_type = types.INVALID
		operand := check_expr(c, e.left, false)
		c.expected_type = saved_exp_cast
		if operand == nil {
			return nil
		}
		tk := types.kind_of(&c.program.types, target)
		ak := types.kind_of(&c.program.types, operand.type)
		if operand.kind == .Nil_Literal && (tk == .Pointer || tk == .Multi_Pointer || tk == .Rawptr || tk == .Slice || tk == .String || tk == .CString || tk == .Procedure || tk == .Any) {
			out := new_expr(c)
			out.kind = .Nil_Literal
			out.type = target
			out.pos = e.pos
			return out
		}
		if tk == .CString && ak == .String {
			if string_enc_mismatch(&c.program.types, operand.type, target) && operand.kind != .String_Literal {
				diag.add(c.diags, e.pos, "Cannot cast '%s' as '%s' from '%s'", type_name(&c.program.types, operand.type), type_name(&c.program.types, target), type_name(&c.program.types, operand.type))
				return nil
			}
			out := new_expr(c)
			out.kind = .To_CString
			out.type = target
			out.pos = e.pos
			out.left = operand
			return out
		}
		if tk == .String && ak == .CString {
			if string_enc_mismatch(&c.program.types, operand.type, target) && operand.kind != .String_Literal {
				diag.add(c.diags, e.pos, "Cannot cast '%s' as '%s' from '%s'", type_name(&c.program.types, operand.type), type_name(&c.program.types, target), type_name(&c.program.types, operand.type))
				return nil
			}
			out := new_expr(c)
			out.kind = .Conversion
			out.type = target
			out.pos = e.pos
			out.left = operand
			return out
		}
		valid_cast_kind := proc(k: types.Kind) -> bool {
			return types.is_integer_kind(k) || k == .Bool || (k == .F16 || k == .F32 || k == .F64) || k == .CString || k == .Pointer || k == .Multi_Pointer || k == .Procedure || k == .Rawptr || k == .Typeid || k == .Array || k == .Simd || k == .Context || k == .String || k == .Slice || k == .String || k == .Slice
		}
		if tk == .Simd && ak != .Simd {
			elem_tk := types.elem_of(&c.program.types, target)
			if elem_tk != types.INVALID && (types.is_integer_kind(ak) || ak == .F16 || ak == .F32 || ak == .F64 || ak == .Bool) {
				if operand.type != elem_tk {
					conv_tk := new_expr(c)
					conv_tk.kind = .Conversion
					conv_tk.pos = e.pos
					conv_tk.left = operand
					conv_tk.type = elem_tk
					operand = conv_tk
				}
				if simd_broadcast_coerce(c, operand, target) {
					operand.pos = e.pos
					return operand
				}
				if coerce_expr(c, operand, target) {
					operand.pos = e.pos
					return operand
				}
			}
		}
		if (ak == .Bool && (types.is_integer_kind(tk) || tk == .Bool)) || (tk == .Bool && types.is_integer_kind(ak)) {
			out := new_expr(c)
			out.kind = .Conversion
			out.type = target
			out.pos = e.pos
			out.left = operand
			return out
		}
		if (types.is_integer_kind(ak) || (ak == .F16 || ak == .F32 || ak == .F64)) && (types.is_integer_kind(tk) || (tk == .F16 || tk == .F32 || tk == .F64)) {
			out := new_expr(c)
			out.kind = .Conversion
			out.type = target
			out.pos = e.pos
			out.left = operand
			return out
		}
		if (types.is_complex(&c.program.types, operand.type) && types.is_complex(&c.program.types, target)) || (types.is_quaternion(&c.program.types, operand.type) && types.is_quaternion(&c.program.types, target)) {
			out := new_expr(c)
			out.kind = .Conversion
			out.type = target
			out.pos = e.pos
			out.left = operand
			return out
		}
		if ak == .Simd && tk == .Simd {
			linfo := types.info_of(&c.program.types, operand.type)
			rinfo := types.info_of(&c.program.types, target)
			if linfo.array_len == rinfo.array_len {
				out := new_expr(c)
				out.kind = .Conversion
				out.type = target
				out.pos = e.pos
				out.left = operand
				return out
			}
		}
		if types.size_of(&c.program.types, operand.type) == types.size_of(&c.program.types, target) && valid_cast_kind(ak) && valid_cast_kind(tk) {
			out := new_expr(c)
			out.kind = .Transmute
			out.type = target
			out.pos = e.pos
			out.left = operand
			return out
		}
		diag.add(c.diags, e.pos, "cannot cast %s to %s", type_name(&c.program.types, operand.type), type_name(&c.program.types, target))
		return nil
	}

	case .Range_Expr:
	{
		lo_e := check_expr(c, e.left, false)
		if lo_e == nil {
			return nil
		}
		hi_e := check_expr(c, e.right, false)
		if hi_e == nil {
			return nil
		}
		if lo_e.type == types.INT && is_const_int_expr(lo_e) && types.is_integer(&c.program.types, hi_e.type) && hi_e.type != types.INT {
			if !coerce_expr(c, lo_e, hi_e.type) { lo_e.type = hi_e.type }
		} else if !coerce_expr(c, hi_e, lo_e.type) {
diag.add(c.diags, e.pos, "range bound has type %s, expected %s", type_name(&c.program.types, hi_e.type), type_name(&c.program.types, lo_e.type))
			return nil
		}
		out := new_expr(c)
		out.kind = .Range_Expr
		out.pos = e.pos
		out.type = lo_e.type
		out.left = lo_e
		out.right = hi_e
		out.or_index = 1 if e.assert_ok else 0
		return out
	}

	case .Uninitialized:
		out := new_expr(c)
		out.pos = e.pos
		t := c.expected_type if c.expected_type != types.INVALID else types.INT
		k := types.kind_of(&c.program.types, t)
		if k == .Array || k == .Struct || k == .Simd || k == .Union || k == .Dynamic || k == .Map || k == .Bit_Set {
			fill_zero_value_expr(c, out, t)
			return out
		}
		out.kind = .Int_Literal
		out.type = t
		out.int_value = 0
		return out

	case .Panic:
		msg := check_expr(c, e.left, false)
		if msg == nil {
			return nil
		}
		if msg.type != types.STRING && msg.kind != .String_Literal {
			diag.add(c.diags, e.pos, "panic message must be a string literal")
			return nil
		}
		out := new_expr(c)
		out.kind = .Panic
		out.type = types.VOID
		out.pos = e.pos
		out.left = msg
		return out

	case .Spread:
	diag.add(c.diags, e.pos, "spread argument is only allowed in a variadic procedure call")
		return nil

	case .Ternary:
		cond := check_expr(c, e.left, false)
		if cond == nil {
			return nil
		}
		if cond.type != types.BOOL && !is_b8_type(&c.program.types, cond.type) {
			diag.add(c.diags, e.pos, "ternary condition must be 'bool', got %s", type_name(&c.program.types, cond.type))
			return nil
		}
		then_e: ^checked.Expr = nil
		else_e: ^checked.Expr = nil
		saved_exp_t := c.expected_type
		if (e.right.kind == .Implicit_Selector || e.right.kind == .Set_Literal) && e.low.kind != .Implicit_Selector && e.low.kind != .Set_Literal {
			else_e = check_expr(c, e.low, false)
			if else_e == nil {
				return nil
			}
			if else_e.type != types.INVALID {
				c.expected_type = else_e.type
			}
			if e.right.kind == .Set_Literal {
				convert_brace_literal(c, e.right, else_e.type)
			}
			then_e = check_expr(c, e.right, false)
			c.expected_type = saved_exp_t
			if then_e == nil {
				return nil
			}
		} else {
			then_e = check_expr(c, e.right, false)
			if then_e == nil {
				return nil
			}
			if e.low.kind == .Implicit_Selector || e.low.kind == .Set_Literal {
				if then_e.type != types.INVALID {
					c.expected_type = then_e.type
				}
				if e.low.kind == .Set_Literal {
					convert_brace_literal(c, e.low, then_e.type)
				}
			}
			else_e = check_expr(c, e.low, false)
			c.expected_type = saved_exp_t
			if else_e == nil {
				return nil
			}
		}
		result_type := then_e.type
		if result_type != else_e.type {
			if then_e.kind == .Nil_Literal && else_e.type != types.INVALID {
				result_type = else_e.type
				if !coerce_expr(c, then_e, result_type) {
					return nil
				}
			} else if else_e.kind == .Nil_Literal {
				if !coerce_expr(c, else_e, result_type) {
					return nil
				}
			} else if types.is_float(&c.program.types, then_e.type) && types.is_integer(&c.program.types, else_e.type) && coerce_expr(c, else_e, then_e.type) {
				result_type = then_e.type
			} else if ((is_const_int_expr(then_e) && types.is_integer(&c.program.types, then_e.type)) || then_e.kind == .Float_Literal) && coerce_expr(c, then_e, else_e.type) {
				result_type = else_e.type
			} else if saved_exp_t != types.INVALID && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, saved_exp_t)) == .Union && coerce_expr(c, then_e, saved_exp_t) && coerce_expr(c, else_e, saved_exp_t) {
				result_type = saved_exp_t
			} else if (types.is_integer(&c.program.types, then_e.type) && (types.is_distinct(&c.program.types, else_e.type) || types.info_of(&c.program.types, else_e.type).endian != 0)) || (types.is_integer(&c.program.types, else_e.type) && (types.is_distinct(&c.program.types, then_e.type) || types.info_of(&c.program.types, then_e.type).endian != 0)) {
				if types.is_distinct(&c.program.types, else_e.type) || types.info_of(&c.program.types, else_e.type).endian != 0 {
					conv_te := new_expr(c)
					conv_te.kind = .Conversion
					conv_te.pos = then_e.pos
					conv_te.left = then_e
					conv_te.type = else_e.type
					then_e = conv_te
					result_type = else_e.type
				} else {
					conv_te2 := new_expr(c)
					conv_te2.kind = .Conversion
					conv_te2.pos = else_e.pos
					conv_te2.left = else_e
					conv_te2.type = then_e.type
					else_e = conv_te2
					result_type = then_e.type
				}
			} else if !coerce_expr(c, else_e, result_type) {
				if !coerce_expr(c, then_e, else_e.type) {
					diag.add(c.diags, e.pos, "ternary branches have mismatched types %s and %s", type_name(&c.program.types, then_e.type), type_name(&c.program.types, else_e.type))
					return nil
				}
				result_type = else_e.type
			}
		}
		out := new_expr(c)
		out.kind = .Ternary
		out.pos = e.pos
		out.type = result_type
		out.left = cond
		out.right = then_e
		out.low = else_e
		return out

	case .Binary:
		left: ^checked.Expr = nil
		right_pre: ^checked.Expr = nil
		if (e.left.kind == .Implicit_Selector || e.left.kind == .Set_Literal) && e.right.kind != .Implicit_Selector && e.right.kind != .Set_Literal {
			saved_exp_bin0 := c.expected_type
			right_pre = check_expr(c, e.right, false)
			if right_pre == nil {
				return nil
			}
			exp_left_in := right_pre.type
			for types.kind_of(&c.program.types, exp_left_in) == .Pointer || types.is_distinct(&c.program.types, exp_left_in) {
				exp_left_in = types.elem_of(&c.program.types, exp_left_in)
			}
			if types.kind_of(&c.program.types, exp_left_in) == .Bit_Set {
				exp_left_in = types.elem_of(&c.program.types, exp_left_in)
			} else if types.kind_of(&c.program.types, exp_left_in) == .Map {
				exp_left_in = types.info_of(&c.program.types, exp_left_in).key_elem
			}
			c.expected_type = exp_left_in
			if e.left.kind == .Set_Literal {
				convert_brace_literal(c, e.left, right_pre.type)
			}
			left = check_expr(c, e.left, false)
			c.expected_type = saved_exp_bin0
		} else {
			if e.left.kind == .Binary && ast_is_untyped_int_const(c, e.left) {
				saved_exp_lbin := c.expected_type
				c.expected_type = types.INVALID
				left = check_expr(c, e.left, false)
				c.expected_type = saved_exp_lbin
			} else {
				left = check_expr(c, e.left, false)
			}
		}
		if left == nil {
			return nil
		}
		saved_exp_bin := c.expected_type
		if e.right.kind == .Implicit_Selector || e.right.kind == .Set_Literal {
			c.expected_type = left.type
			if e.right.kind == .Set_Literal {
				convert_brace_literal(c, e.right, left.type)
			}
		} else if types.is_integer(&c.program.types, left.type) {
			c.expected_type = left.type
		}
		right: ^checked.Expr = nil
		if right_pre != nil {
			right = right_pre
		} else if e.right.kind == .Binary && ast_is_untyped_int_const(c, e.right) {
			saved_exp_rbin := c.expected_type
			c.expected_type = types.INVALID
			right = check_expr(c, e.right, false)
			c.expected_type = saved_exp_rbin
		} else {
			right = check_expr(c, e.right, false)
		}
		c.expected_type = saved_exp_bin
		if right == nil {
			return nil
		}
		unwrap_ref :: proc(c2: ^Checker, ex: ^checked.Expr) -> ^checked.Expr {
			if ex.kind == .Local && ex.local >= 0 && ex.local < len(c2.procedure.locals) && c2.procedure.locals[ex.local].is_ref && types.kind_of(&c2.program.types, ex.type) == .Pointer {
				dv := new_expr(c2)
				dv.kind = .Deref
				dv.pos = ex.pos
				dv.left = ex
				dv.type = types.elem_of(&c2.program.types, ex.type)
				return dv
			}
			return ex
		}
		left = unwrap_ref(c, left)
		right = unwrap_ref(c, right)
		if types.is_float(&c.program.types, left.type) && types.is_integer(&c.program.types, right.type) && is_const_int_expr(right) {
			coerce_expr(c, right, left.type)
		} else if types.is_float(&c.program.types, right.type) && types.is_integer(&c.program.types, left.type) && is_const_int_expr(left) {
			coerce_expr(c, left, right.type)
		}
		{
			lb_m := strip_distinct_id(&c.program.types, left.type)
			rb_m := strip_distinct_id(&c.program.types, right.type)
			lk_m := types.kind_of(&c.program.types, lb_m)
			rk_m := types.kind_of(&c.program.types, rb_m)
			if lk_m == .Matrix || rk_m == .Matrix {
				mat_elem_ok :: proc(c2: ^Checker, ex: ^checked.Expr, eid: types.ID) -> bool {
					if ex.type == eid { return true }
					if ex.kind == .Int_Literal || ex.kind == .Float_Literal { return true }
					return false
				}
				switch e.binary_op {
				case .Add, .Sub:
					if lk_m == .Matrix && rk_m == .Matrix && lb_m == rb_m {
						mout := new_expr(c)
						mout.kind = .Binary
						mout.pos = e.pos
						mout.binary_op = checked.Binary_Op(e.binary_op)
						mout.left = left
						mout.right = right
						mout.type = left.type
						return mout
					}
					mat_side_ok := false
					mat_id_ok: types.ID = types.INVALID
					scalar_ex: ^checked.Expr = nil
					if lk_m == .Matrix && rk_m != .Matrix {
						mat_id_ok = lb_m
						scalar_ex = right
					} else if rk_m == .Matrix && lk_m != .Matrix {
						mat_id_ok = rb_m
						scalar_ex = left
					}
					if mat_id_ok != types.INVALID {
						minfo_ok := types.info_of(&c.program.types, mat_id_ok)
						if minfo_ok.mat_rows == minfo_ok.mat_cols && mat_elem_ok(c, scalar_ex, minfo_ok.elem) {
							mat_side_ok = true
						}
					}
					if mat_side_ok {
						minfo_ok2 := types.info_of(&c.program.types, mat_id_ok)
						if !coerce_expr(c, scalar_ex, minfo_ok2.elem) {
							diag.add(c.diags, e.pos, "matrix scalar operand has type %s, expected %s", type_name(&c.program.types, scalar_ex.type), type_name(&c.program.types, minfo_ok2.elem))
							return nil
						}
						mout := new_expr(c)
						mout.kind = .Binary
						mout.pos = e.pos
						mout.binary_op = checked.Binary_Op(e.binary_op)
						mout.left = left
						mout.right = right
						mout.type = left.type if lk_m == .Matrix else right.type
						return mout
					}
					diag.add(c.diags, e.pos, "Mismatched types in binary matrix expression, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
					return nil
				case .Mul:
					if lk_m == .Matrix && rk_m == .Matrix {
						linfo_mm := types.info_of(&c.program.types, lb_m)
						rinfo_mm := types.info_of(&c.program.types, rb_m)
						lelem_mm := strip_distinct_id(&c.program.types, linfo_mm.elem)
						relem_mm := strip_distinct_id(&c.program.types, rinfo_mm.elem)
						if linfo_mm.mat_row_major == rinfo_mm.mat_row_major && linfo_mm.mat_cols == rinfo_mm.mat_rows && lelem_mm == relem_mm {
							res_mm := types.add_matrix(&c.program.types, linfo_mm.elem, linfo_mm.mat_rows, rinfo_mm.mat_cols, linfo_mm.mat_row_major)
							res_ty_mm := res_mm
							if lb_m == res_mm { res_ty_mm = left.type } else if rb_m == res_mm { res_ty_mm = right.type }
							mout := new_expr(c)
							mout.kind = .Binary
							mout.pos = e.pos
							mout.binary_op = .Mul
							mout.left = left
							mout.right = right
							mout.type = res_ty_mm
							return mout
						}
						diag.add(c.diags, e.pos, "Mismatched types in binary matrix expression, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
						return nil
					}
					if lk_m == .Matrix && rk_m == .Array {
						linfo_mv := types.info_of(&c.program.types, lb_m)
						rinfo_mv := types.info_of(&c.program.types, rb_m)
						if rinfo_mv.array_len == linfo_mv.mat_cols && strip_distinct_id(&c.program.types, rinfo_mv.elem) == strip_distinct_id(&c.program.types, linfo_mv.elem) {
							if !coerce_expr(c, right, linfo_mv.elem) && right.type != linfo_mv.elem {
								// vector of distinct-but-equal elem type: accept as-is
							}
							mout := new_expr(c)
							mout.kind = .Binary
							mout.pos = e.pos
							mout.binary_op = .Mul
							mout.left = left
							mout.right = right
							mout.type = types.add_array(&c.program.types, linfo_mv.elem, linfo_mv.mat_rows) if linfo_mv.mat_rows == linfo_mv.mat_cols else types.add_matrix(&c.program.types, linfo_mv.elem, linfo_mv.mat_rows, 1, linfo_mv.mat_row_major)
							return mout
						}
						diag.add(c.diags, e.pos, "Mismatched types in binary matrix expression, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
						return nil
					}
					if lk_m == .Array && rk_m == .Matrix {
						linfo_vm := types.info_of(&c.program.types, lb_m)
						rinfo_vm := types.info_of(&c.program.types, rb_m)
						if linfo_vm.array_len == rinfo_vm.mat_rows && strip_distinct_id(&c.program.types, linfo_vm.elem) == strip_distinct_id(&c.program.types, rinfo_vm.elem) {
							mout := new_expr(c)
							mout.kind = .Binary
							mout.pos = e.pos
							mout.binary_op = .Mul
							mout.left = left
							mout.right = right
							mout.type = types.add_array(&c.program.types, rinfo_vm.elem, rinfo_vm.mat_cols) if rinfo_vm.mat_rows == rinfo_vm.mat_cols else types.add_matrix(&c.program.types, rinfo_vm.elem, 1, rinfo_vm.mat_cols, rinfo_vm.mat_row_major)
							return mout
						}
						diag.add(c.diags, e.pos, "Mismatched types in binary matrix expression, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
						return nil
					}
					// scalar multiplication (square matrices only)
					mat_id_sm: types.ID = types.INVALID
					scalar_sm: ^checked.Expr = nil
					if lk_m == .Matrix { mat_id_sm = lb_m; scalar_sm = right } else { mat_id_sm = rb_m; scalar_sm = left }
					minfo_sm := types.info_of(&c.program.types, mat_id_sm)
					if minfo_sm.mat_rows == minfo_sm.mat_cols && mat_elem_ok(c, scalar_sm, minfo_sm.elem) {
						if !coerce_expr(c, scalar_sm, minfo_sm.elem) {
							diag.add(c.diags, e.pos, "matrix scalar operand has type %s, expected %s", type_name(&c.program.types, scalar_sm.type), type_name(&c.program.types, minfo_sm.elem))
							return nil
						}
						mout := new_expr(c)
						mout.kind = .Binary
						mout.pos = e.pos
						mout.binary_op = .Mul
						mout.left = left
						mout.right = right
						mout.type = left.type if lk_m == .Matrix else right.type
						return mout
					}
					diag.add(c.diags, e.pos, "Cannot convert scalar to non-square matrix type %s", type_name(&c.program.types, left.type if lk_m == .Matrix else right.type))
					return nil
				case .Eq, .Ne:
					if lk_m == .Matrix && rk_m == .Matrix && lb_m == rb_m {
						mout := new_expr(c)
						mout.kind = .Binary
						mout.pos = e.pos
						mout.binary_op = checked.Binary_Op(e.binary_op)
						mout.left = left
						mout.right = right
						mout.type = types.BOOL
						return mout
					}
					diag.add(c.diags, e.pos, "Cannot compare %s and %s for equality", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
					return nil
				case .Quo, .Rem, .And, .Or, .Xor, .Lt, .Le, .Gt, .Ge, .LAnd, .LOr, .In, .AndNot, .Shl, .Shr, .Not_In, .Mod:
					diag.add(c.diags, e.pos, "Operator is not allowed with matrix types, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
					return nil
				}
			}
		}
		// Untyped integer literals (and negative literal forms) coerce to the other
		// integer operand's fixed-width type when the value fits.
		is_int_literal_like := proc(c: ^Checker, expr: ^checked.Expr) -> bool {
			if expr.kind == .Int_Literal && (expr.type == types.INT || expr.type == types.I32 || expr.type == types.U8 || expr.type == types.RUNE) {
				return true
			}
			if expr.kind == .Int_Literal {
				return false
			}
			if is_const_int_expr(expr) {
				return true
			}
			if expr.kind == .Ternary && expr.right != nil && expr.low != nil && is_const_int_expr(expr.right) && is_const_int_expr(expr.low) {
				return true
			}
			_, _, is_neg := negative_int_literal_magnitude(expr)
			if is_neg { return expr.type == types.INT || expr.type == types.RUNE }
			if types.is_enum(&c.program.types, expr.type) || types.kind_of(&c.program.types, expr.type) == .Bit_Set { return false }
			if expr.type != types.INT && expr.type != types.RUNE { return false }
			_, cv_ok := checked_const_int_value(expr)
			return cv_ok
		}
		left_ctx_int := is_int_literal_like(c, left)
		if !left_ctx_int && left.kind == .Float_Literal {
			fv_cl := left.float_value
			iv_cl := i64(fv_cl)
			left_ctx_int = f64(iv_cl) == fv_cl
		}
		right_ctx_int := is_int_literal_like(c, right)
		if !right_ctx_int && right.kind == .Float_Literal {
			fv_cl2 := right.float_value
			iv_cl2 := i64(fv_cl2)
			right_ctx_int = f64(iv_cl2) == fv_cl2
		}
		if saved_exp_bin != types.INVALID && !c.expected_type_no_literal_coerce && types.is_integer(&c.program.types, saved_exp_bin) && left_ctx_int && right_ctx_int {
			if coerce_expr(c, left, saved_exp_bin) {
				if coerce_expr(c, right, saved_exp_bin) {
					// Both operands now share the contextual integer type.
				}
			}
		}
		if e.binary_op != .Shl && e.binary_op != .Shr {
			if types.is_integer(&c.program.types, left.type) && is_int_literal_like(c, right) {
				if !coerce_expr(c, right, left.type) { right.type = left.type }
			} else if types.is_integer(&c.program.types, right.type) && is_int_literal_like(c, left) {
				if !coerce_expr(c, left, right.type) { left.type = right.type }
			}
			if types.is_float(&c.program.types, left.type) && is_int_literal_like(c, right) {
				coerce_expr(c, right, left.type)
			} else if types.is_float(&c.program.types, right.type) && is_int_literal_like(c, left) {
				coerce_expr(c, left, right.type)
			}
		}
		// Validate plain INT literals used with INT operands.
		if left.type == types.INT && left.kind == .Int_Literal && !left.int_wide {
			if !coerce_expr(c, left, types.INT) {
				return nil
			}
		}
		if right.type == types.INT && right.kind == .Int_Literal && !right.int_wide {
			if !coerce_expr(c, right, types.INT) {
				return nil
			}
		}
		// Quaternion literal chains fold into a Complex_Construct.
		exp_q_all := saved_exp_bin
		if !types.is_quaternion(&c.program.types, exp_q_all) {
			if types.is_quaternion(&c.program.types, left.type) {
				exp_q_all = left.type
			} else if types.is_quaternion(&c.program.types, right.type) {
				exp_q_all = right.type
			}
		}
		if types.is_quaternion(&c.program.types, exp_q_all) && (e.binary_op == .Add || e.binary_op == .Sub) {
			terms_q: [4][dynamic]^checked.Expr
			signs_q: [4][dynamic]bool
			ok_q := collect_quat_terms(left, false, 0, &terms_q, &signs_q) && collect_quat_terms(right, e.binary_op == .Sub, 0, &terms_q, &signs_q)
			if ok_q {
				elem_q := types.elem_of(&c.program.types, exp_q_all)
				out_q := new_expr(c)
				out_q.kind = .Complex_Construct
				out_q.pos = e.pos
				out_q.type = exp_q_all
				out_q.args = make([]^checked.Expr, 4)
				for ci_q in 0 ..< 4 {
					if len(terms_q[ci_q]) == 0 {
						continue
					}
					cur_q: ^checked.Expr = nil
					for term_q, ti_q in terms_q[ci_q] {
						term_node_q: ^checked.Expr = nil
						if term_q.kind == .Imaginary_Literal {
							term_node_q = new_expr(c)
							term_node_q.kind = .Float_Literal
							term_node_q.type = elem_q
							term_node_q.pos = term_q.pos
							term_node_q.float_value = term_q.float_value
						} else {
							term_node_q = term_q
							coerce_expr(c, term_node_q, elem_q)
						}
						if signs_q[ci_q][ti_q] {
							neg_q := new_expr(c)
							neg_q.kind = .Unary
							neg_q.unary_op = .Neg
							neg_q.type = elem_q
							neg_q.pos = term_q.pos
							neg_q.left = term_node_q
							term_node_q = neg_q
						}
						if cur_q == nil {
							cur_q = term_node_q
						} else {
							comb_q := new_expr(c)
							comb_q.kind = .Binary
							comb_q.binary_op = .Add
							comb_q.type = elem_q
							comb_q.pos = e.pos
							comb_q.left = cur_q
							comb_q.right = term_node_q
							cur_q = comb_q
						}
					}
					out_q.args[ci_q] = cur_q
				}
				for ci_d in 0 ..< 4 {
					delete(terms_q[ci_d])
					delete(signs_q[ci_d])
				}
				return out_q
			}
			for ci_d in 0 ..< 4 {
				delete(terms_q[ci_d])
				delete(signs_q[ci_d])
			}
		}
		// Numeric literals coerce to complex when the other operand is complex.
		if types.is_complex(&c.program.types, left.type) && (right.kind == .Int_Literal || right.kind == .Float_Literal || right.kind == .Imaginary_Literal) {
			coerce_expr(c, right, left.type)
		} else if types.is_complex(&c.program.types, right.type) && (left.kind == .Int_Literal || left.kind == .Float_Literal || left.kind == .Imaginary_Literal) {
			coerce_expr(c, left, right.type)
		}
		// Untyped float literals with integral values adapt to an integer operand.
		if types.is_integer(&c.program.types, left.type) && right.kind == .Float_Literal && !is_int_literal_like(c, left) {
			fv_fi := right.float_value
			iv_fi := i64(fv_fi)
			if f64(iv_fi) == fv_fi {
				right.kind = .Int_Literal
				right.type = left.type
				right.int_value = u64(iv_fi)
			}
		} else if types.is_integer(&c.program.types, right.type) && left.kind == .Float_Literal && !is_int_literal_like(c, right) {
			fv_fi2 := left.float_value
			iv_fi2 := i64(fv_fi2)
			if f64(iv_fi2) == fv_fi2 {
				left.kind = .Int_Literal
				left.type = right.type
				left.int_value = u64(iv_fi2)
			}
		}
		if types.is_float(&c.program.types, left.type) && is_const_int_expr(right) {
			if lo_bi, hi_bi, neg_bi, ok_bi := checked_const_int_value128(right); ok_bi {
				right.kind = .Float_Literal
				right.type = left.type
				right.float_value = const128_mag_to_f64(lo_bi, hi_bi, neg_bi)
				right.left = nil
				right.right = nil
				right.args = nil
			}
		} else if types.is_float(&c.program.types, right.type) && is_const_int_expr(left) {
			if lo_bi2, hi_bi2, neg_bi2, ok_bi2 := checked_const_int_value128(left); ok_bi2 {
				left.kind = .Float_Literal
				left.type = right.type
				left.float_value = const128_mag_to_f64(lo_bi2, hi_bi2, neg_bi2)
				left.left = nil
				left.right = nil
				left.args = nil
			}
		}
		// Fold constant integer arithmetic/comparisons through const-eval
		// so wide untyped values (e.g. 1 << 64) keep precise semantics
		// instead of wrapping at the backend's 64-bit emission.
		if c.const_env != nil && (saved_exp_bin == types.INVALID || saved_exp_bin == types.INT) && e.binary_op != .LAnd && e.binary_op != .LOr && e.binary_op != .In && e.binary_op != .Not_In {
			if _, _, _, lok_cf := checked_const_int_value128(left); lok_cf {
				if _, _, _, rok_cf := checked_const_int_value128(right); rok_cf {
					saved_nd_cf := len(c.diags.items)
					if cv_cf, cv_cf_ok := const_eval_expr(c.const_env, e, false); cv_cf_ok {
						resize(&c.diags.items, saved_nd_cf)
						if folded_cf := checked_expr_from_const_value(c, e.pos, "", cv_cf); folded_cf != nil {
							return folded_cf
						}
					} else {
						resize(&c.diags.items, saved_nd_cf)
					}
				}
			}
		}
		// Literals coerce to the float type of the other operand.
		is_neg_float_lit :: proc(ex: ^checked.Expr) -> bool {
			return ex.kind == .Unary && ex.unary_op == .Neg && ex.left != nil && ex.left.kind == .Float_Literal
		}
		if types.is_float(&c.program.types, left.type) && (right.kind == .Int_Literal || right.kind == .Float_Literal || is_neg_float_lit(right)) {
			coerce_expr(c, right, left.type)
		} else if types.is_float(&c.program.types, right.type) && (left.kind == .Int_Literal || left.kind == .Float_Literal || is_neg_float_lit(left)) {
			coerce_expr(c, left, right.type)
		}
		if right.kind == .Set_Literal && types.kind_of(&c.program.types, left.type) == .Bit_Set && (len(right.args) == 0 || types.bitset_elem(&c.program.types, left.type) == types.bitset_elem(&c.program.types, right.type)) {
			right.type = left.type
			right.kind = .Set_Literal
		}
		if left.kind == .Set_Literal && types.kind_of(&c.program.types, right.type) == .Bit_Set && (len(left.args) == 0 || types.bitset_elem(&c.program.types, right.type) == types.bitset_elem(&c.program.types, left.type)) {
			left.type = right.type
			left.kind = .Set_Literal
		}
		if left.kind == .String_Literal && types.kind_of(&c.program.types, right.type) == .String {
			coerce_expr(c, left, right.type)
		} else if right.kind == .String_Literal && types.kind_of(&c.program.types, left.type) == .String {
			coerce_expr(c, right, left.type)
		}
		if left.kind == .String_Literal && types.kind_of(&c.program.types, right.type) == .CString {
			coerce_expr(c, left, right.type)
		} else if right.kind == .String_Literal && types.kind_of(&c.program.types, left.type) == .CString {
			coerce_expr(c, right, left.type)
		}
		// len()/cap() results (INT) adapt to a uint operand, matching
		// official uint op len() mixing (e.g. uint(i) % len(data)).
		if left.type == types.U64 && right.type == types.INT && (right.kind == .Len || right.kind == .Cap) {
			coerce_expr(c, right, left.type)
		} else if right.type == types.U64 && left.type == types.INT && (left.kind == .Len || left.kind == .Cap) {
			coerce_expr(c, left, right.type)
		}
		// #simd op scalar broadcasts the scalar operand (Odin semantics).
		#partial switch e.binary_op {
		case .Add, .Sub, .Mul, .Quo, .Rem, .Mod, .And, .Or, .Xor, .AndNot, .Eq, .Ne:
			if (types.is_simd(&c.program.types, left.type) || types.kind_of(&c.program.types, left.type) == .Array) && left.type != right.type {
				if !simd_broadcast_coerce(c, right, left.type) {
					coerce_expr(c, right, left.type)
				}
			} else if (types.is_simd(&c.program.types, right.type) || types.kind_of(&c.program.types, right.type) == .Array) && left.type != right.type {
				if !simd_broadcast_coerce(c, left, right.type) {
					coerce_expr(c, left, right.type)
				}
			}
		}
		if left.type != right.type && types.is_float(&c.program.types, left.type) && types.is_float(&c.program.types, right.type) {
			if _, rc_f := checked_const_float_value(c, right); rc_f {
				coerce_expr(c, right, left.type)
			} else if _, lc_f := checked_const_float_value(c, left); lc_f {
				coerce_expr(c, left, right.type)
			}
		}
		out := new_expr(c)
		out.kind = .Binary
		out.pos = e.pos
		out.binary_op = checked.Binary_Op(e.binary_op)
		out.left = left
		out.right = right

		if left.type != right.type && types.is_distinct(&c.program.types, left.type) && types.elem_of(&c.program.types, left.type) == right.type {
			coerce_expr(c, right, left.type)
		} else if left.type != right.type && types.is_distinct(&c.program.types, right.type) && types.elem_of(&c.program.types, right.type) == left.type {
			coerce_expr(c, left, right.type)
		}
		if types.kind_of(&c.program.types, left.type) == .Pointer && types.elem_of(&c.program.types, left.type) == right.type {
			coerce_expr(c, left, right.type)
		}
		if types.kind_of(&c.program.types, right.type) == .Pointer && types.elem_of(&c.program.types, right.type) == left.type {
			coerce_expr(c, right, left.type)
		}
		switch e.binary_op {
		case .Add, .Sub, .Mul, .Quo:
			is_string_add := e.binary_op == .Add && types.kind_of(&c.program.types, left.type) == .String && left.type == right.type
			is_bitset_add := (e.binary_op == .Add || e.binary_op == .Sub) && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, left.type)) == .Bit_Set && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, right.type)) == .Bit_Set && types.bitset_elem(&c.program.types, strip_distinct_id(&c.program.types, left.type)) == types.bitset_elem(&c.program.types, strip_distinct_id(&c.program.types, right.type)) && types.info_of(&c.program.types, strip_distinct_id(&c.program.types, left.type)).bitset_lower == types.info_of(&c.program.types, strip_distinct_id(&c.program.types, right.type)).bitset_lower
			is_complex_op := types.is_complex(&c.program.types, left.type) && left.type == right.type
			is_quat_op := types.is_quaternion(&c.program.types, left.type) && left.type == right.type
			is_quat_scalar := (types.is_quaternion(&c.program.types, left.type) && (right.kind == .Int_Literal || right.kind == .Float_Literal || types.is_float(&c.program.types, right.type) || types.is_integer(&c.program.types, right.type))) || (types.is_quaternion(&c.program.types, right.type) && (left.kind == .Int_Literal || left.kind == .Float_Literal || types.is_float(&c.program.types, left.type) || types.is_integer(&c.program.types, left.type)))
			if is_quat_scalar {
				quat_t_st := left.type if types.is_quaternion(&c.program.types, left.type) else right.type
				quat_elem_st := types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, quat_t_st))
				if types.is_quaternion(&c.program.types, left.type) {
					coerce_expr(c, right, quat_elem_st)
				} else {
					coerce_expr(c, left, quat_elem_st)
				}
			}
			simd_elem := types.elem_of(&c.program.types, left.type) if types.is_simd(&c.program.types, left.type) else types.INVALID
			is_simd_op := types.is_simd(&c.program.types, left.type) && left.type == right.type && (types.is_float(&c.program.types, simd_elem) || (e.binary_op != .Quo && types.is_integer(&c.program.types, simd_elem)))
			arr_elem_ao := types.elem_of(&c.program.types, left.type) if types.kind_of(&c.program.types, left.type) == .Array else types.INVALID
			is_array_op := types.kind_of(&c.program.types, left.type) == .Array && left.type == right.type && (types.is_float(&c.program.types, arr_elem_ao) || types.is_integer(&c.program.types, arr_elem_ao))
			is_ptr_diff := e.binary_op == .Sub && (types.kind_of(&c.program.types, left.type) == .Pointer || types.kind_of(&c.program.types, left.type) == .Multi_Pointer) && left.type == right.type
			if is_ptr_diff {
				out.type = types.INT
			} else if !is_quat_scalar && (left.type != right.type || (!types.is_integer(&c.program.types, left.type) && !types.is_float(&c.program.types, left.type) && !is_string_add && !is_complex_op && !is_quat_op && !is_simd_op && !is_array_op && !is_bitset_add)) {
diag.add(c.diags, e.pos, "operator requires 'int' operands or matching float operands, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
				return nil
			}
			out.type = left.type
			if is_quat_scalar && types.is_quaternion(&c.program.types, right.type) {
				out.type = right.type
			}
		case .Shl, .Shr:
			if left.type == types.INT && is_int_literal_like(c, left) && c.expected_type != types.INVALID && types.is_integer(&c.program.types, c.expected_type) && !ast_is_untyped_int_const(c, e) {
				if !coerce_expr(c, left, c.expected_type) { left.type = c.expected_type }
			}
			if !types.is_integer(&c.program.types, left.type) || !types.is_integer(&c.program.types, right.type) {
				diag.add(c.diags, e.pos, "shift requires integer operands, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
				return nil
			}
			out.type = left.type
		case .Mod:
			is_array_mod := types.kind_of(&c.program.types, left.type) == .Array && left.type == right.type && types.is_integer(&c.program.types, types.elem_of(&c.program.types, left.type))
			if left.type != right.type || (!types.is_integer(&c.program.types, left.type) && !types.is_float(&c.program.types, left.type) && !is_array_mod) {
				diag.add(c.diags, e.pos, "operator requires matching numeric operands, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
				return nil
			}
			out.type = left.type
		case .Rem, .And, .Or, .Xor, .AndNot:
			is_bool_bit_op := left.type == types.BOOL && right.type == types.BOOL && e.binary_op != .Rem
			is_bitset_op := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, left.type)) == .Bit_Set && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, right.type)) == .Bit_Set && types.bitset_elem(&c.program.types, strip_distinct_id(&c.program.types, left.type)) == types.bitset_elem(&c.program.types, strip_distinct_id(&c.program.types, right.type)) && types.info_of(&c.program.types, strip_distinct_id(&c.program.types, left.type)).bitset_lower == types.info_of(&c.program.types, strip_distinct_id(&c.program.types, right.type)).bitset_lower && e.binary_op != .Rem
			simd_elem2 := types.elem_of(&c.program.types, left.type) if types.is_simd(&c.program.types, left.type) else types.INVALID
			is_simd_bit_op := types.is_simd(&c.program.types, left.type) && left.type == right.type && e.binary_op != .Rem && (types.is_integer(&c.program.types, simd_elem2) || (types.kind_of(&c.program.types, simd_elem2) == .Bool && (e.binary_op == .And || e.binary_op == .Or)))
			arr_elem_bit := types.elem_of(&c.program.types, left.type) if types.kind_of(&c.program.types, left.type) == .Array else types.INVALID
			is_array_bit_op := types.kind_of(&c.program.types, left.type) == .Array && left.type == right.type && ((e.binary_op == .Rem && types.is_integer(&c.program.types, arr_elem_bit)) || (e.binary_op != .Rem && (types.is_integer(&c.program.types, arr_elem_bit) || (types.kind_of(&c.program.types, arr_elem_bit) == .Bool && (e.binary_op == .And || e.binary_op == .Or)))))
			if !is_bool_bit_op && !is_bitset_op && !is_simd_bit_op && !is_array_bit_op && (left.type != right.type || !types.is_integer(&c.program.types, left.type)) {
diag.add(c.diags, e.pos, "operator requires 'int' operands, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
				return nil
			}
			out.type = left.type
		case .In, .Not_In:
			in_rhs_t := right.type
			for {
				if types.kind_of(&c.program.types, in_rhs_t) == .Pointer {
					in_rhs_t = types.elem_of(&c.program.types, in_rhs_t)
					continue
				}
				if types.is_distinct(&c.program.types, in_rhs_t) {
					in_rhs_t = types.elem_of(&c.program.types, in_rhs_t)
					continue
				}
				break
			}
			// 'in' auto-dereferences pointer right-hand sides (maps and
			// bit_sets alike); materialize the deref for the backend.
			for types.kind_of(&c.program.types, right.type) == .Pointer {
				dw_in := new_expr(c)
				dw_in.kind = .Deref
				dw_in.left = right
				dw_in.type = types.elem_of(&c.program.types, right.type)
				dw_in.pos = right.pos
				right = dw_in
			}
			out.right = right
			if types.kind_of(&c.program.types, in_rhs_t) == .Map {
				key_t_in := types.info_of(&c.program.types, in_rhs_t).key_elem
				if left.type != key_t_in && !coerce_expr(c, left, key_t_in) {
					diag.add(c.diags, e.pos, "'in' map key has type %s, expected %s", type_name(&c.program.types, left.type), type_name(&c.program.types, key_t_in))
					return nil
				}
				out.type = types.BOOL
				return out
			}
			if types.kind_of(&c.program.types, right.type) != .Bit_Set {
				diag.add(c.diags, e.pos, "'in' requires a bit_set on the right-hand side, got %s", type_name(&c.program.types, right.type))
				return nil
			}
			elem_type := types.bitset_elem(&c.program.types, right.type)
			if left.type != elem_type {
				if left.kind == .Int_Literal && types.is_integer(&c.program.types, elem_type) {
					if !coerce_expr(c, left, elem_type) {
						return nil
					}
				} else {
					diag.add(c.diags, e.pos, "bit_set element has type %s, expected %s", type_name(&c.program.types, left.type), type_name(&c.program.types, elem_type))
					return nil
				}
			}
			out.type = types.BOOL
		case .LAnd, .LOr:
			if is_b8_type(&c.program.types, left.type) || is_b8_type(&c.program.types, right.type) {
				if (left.type == types.BOOL || is_b8_type(&c.program.types, left.type)) && (right.type == types.BOOL || is_b8_type(&c.program.types, right.type)) {
					out.type = left.type if is_b8_type(&c.program.types, left.type) else right.type
				} else {
					diag.add(c.diags, e.pos, "logical operator requires 'bool' operands, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
					return nil
				}
			} else if left.type != types.BOOL || right.type != types.BOOL {
diag.add(c.diags, e.pos, "logical operator requires 'bool' operands, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
				return nil
			}
			out.type = types.BOOL
		case .Eq, .Ne:
			if left.kind == .Set_Literal && types.kind_of(&c.program.types, right.type) == .Bit_Set {
				left.type = right.type
			} else if right.kind == .Set_Literal && types.kind_of(&c.program.types, left.type) == .Bit_Set {
				right.type = left.type
			}
			if left.kind == .String_Literal && types.kind_of(&c.program.types, right.type) == .CString {
				coerce_expr(c, left, right.type)
			} else if right.kind == .String_Literal && types.kind_of(&c.program.types, left.type) == .CString {
				coerce_expr(c, right, left.type)
			}
			if left.type == right.type && types.kind_of(&c.program.types, left.type) == .Struct && is_comparable_type(&c.program.types, left.type) {
				out.type = types.BOOL
				return out
			}
			{
				lk_ae := types.kind_of(&c.program.types, left.type)
				rk_ae := types.kind_of(&c.program.types, right.type)
				arr_eq_ok := false
				if lk_ae == .Array && rk_ae == .Array && types.size_of(&c.program.types, left.type) == types.size_of(&c.program.types, right.type) {
					arr_eq_ok = true
				} else if lk_ae == .Array && is_const_int_expr(right) {
					if cv_ae, cv_ae_ok := checked_const_int_value(right); cv_ae_ok && cv_ae == 0 { arr_eq_ok = true }
				} else if rk_ae == .Array && is_const_int_expr(left) {
					if cv_ae2, cv_ae2_ok := checked_const_int_value(left); cv_ae2_ok && cv_ae2 == 0 { arr_eq_ok = true }
				}
				if arr_eq_ok {
					out.type = types.BOOL
					return out
				}
			}
			{
				lk_eq := types.kind_of(&c.program.types, left.type)
				rk_eq := types.kind_of(&c.program.types, right.type)
				ptr_family_eq :: proc(k: types.Kind) -> bool {
					return k == .Pointer || k == .Multi_Pointer || k == .Rawptr || k == .CString
				}
				if left.kind == .Int_Literal && is_const_int_expr(left) && ptr_family_eq(rk_eq) {
					if cv0, ok0 := checked_const_int_value(left); ok0 && cv0 == 0 { left.type = right.type }
				} else if right.kind == .Int_Literal && is_const_int_expr(right) && ptr_family_eq(lk_eq) {
					if cv0, ok0 := checked_const_int_value(right); ok0 && cv0 == 0 { right.type = left.type }
				} else if ptr_family_eq(lk_eq) && ptr_family_eq(rk_eq) && left.type != right.type {
					coerce_expr(c, right, left.type)
				}
			}
			if types.is_distinct(&c.program.types, left.type) && types.elem_of(&c.program.types, left.type) == right.type {
				coerce_expr(c, left, right.type)
			} else if types.is_distinct(&c.program.types, right.type) && types.elem_of(&c.program.types, right.type) == left.type {
				coerce_expr(c, right, left.type)
			}
			if types.kind_of(&c.program.types, left.type) == .Union && left.type != right.type {
				for variant_eq in types.union_data(&c.program.types, left.type).variants {
					if right.type == variant_eq {
						coerce_expr(c, right, left.type)
						break
					}
				}
			} else if types.kind_of(&c.program.types, right.type) == .Union && left.type != right.type {
				for variant_eq2 in types.union_data(&c.program.types, right.type).variants {
					if left.type == variant_eq2 {
						coerce_expr(c, left, right.type)
						break
					}
				}
			}
		if left.kind == .Float_Literal && types.is_integer(&c.program.types, right.type) {
			fv_li := left.float_value
			iv_li := i64(fv_li)
			if f64(iv_li) == fv_li {
				left.kind = .Int_Literal
				left.type = right.type
				left.int_value = u64(iv_li)
				left.float_value = 0
			}
		} else if right.kind == .Float_Literal && types.is_integer(&c.program.types, left.type) {
			fv_ri := right.float_value
			iv_ri := i64(fv_ri)
			if f64(iv_ri) == fv_ri {
				right.kind = .Int_Literal
				right.type = left.type
				right.int_value = u64(iv_ri)
				right.float_value = 0
			}
		}
		if left.kind == .Nil_Literal || right.kind == .Nil_Literal {
			if left.kind == .Nil_Literal && right.kind == .Nil_Literal {
					diag.add(c.diags, e.pos, "cannot compare two untyped 'nil' values for equality")
					return nil
				}
				nil_side := left if left.kind == .Nil_Literal else right
				other_side := right if left.kind == .Nil_Literal else left
				other_kind := types.kind_of(&c.program.types, other_side.type)
				if other_kind != .Pointer && other_kind != .Multi_Pointer && other_kind != .Slice && other_kind != .String && other_kind != .CString && other_kind != .Procedure && other_kind != .Rawptr && other_kind != .Any && other_kind != .Map && other_kind != .Union && other_kind != .Dynamic && other_kind != .Bit_Set && other_kind != .Typeid && !types.is_enum(&c.program.types, other_side.type) {
					diag.add(c.diags, e.pos, "cannot compare 'nil' with %s for equality", type_name(&c.program.types, other_side.type))
					return nil
				}
				if !coerce_expr(c, nil_side, other_side.type) {
diag.add(c.diags, e.pos, "cannot compare %s and %s for equality", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
					return nil
				}
				out.type = types.BOOL
			} else {
				left_kind := types.kind_of(&c.program.types, left.type)
				if left.type != right.type && left_kind == .Procedure && types.kind_of(&c.program.types, right.type) == .Procedure {
					coerce_expr(c, right, left.type)
				}
				if left.type != right.type || (!types.is_integer(&c.program.types, left.type) && left_kind != .Bool && left_kind != .CString && left_kind != .Pointer && left_kind != .Multi_Pointer && left_kind != .String && (left_kind != .F16 && left_kind != .F32 && left_kind != .F64) && left_kind != .Procedure && left_kind != .Typeid && left_kind != .Rawptr && left_kind != .Any && left_kind != .Bit_Set && left_kind != .Context && left_kind != .Complex64 && left_kind != .Complex128 && left_kind != .Simd && left_kind != .Array && left_kind != .Union && left_kind != .Quaternion64 && left_kind != .Quaternion128 && left_kind != .Quaternion256 && !(left_kind == .Struct && type_is_comparable_rec(&c.program.types, left.type, 0))) {
diag.add(c.diags, e.pos, "cannot compare %s and %s for equality", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
					return nil
				}
				out.type = types.BOOL
			}
		case .Lt, .Le, .Gt, .Ge:
			if left.kind == .Nil_Literal || right.kind == .Nil_Literal {
				diag.add(c.diags, e.pos, "'nil' cannot be used in ordered comparisons")
				return nil
			}
			lk_oc := types.kind_of(&c.program.types, left.type)
			rk_oc := types.kind_of(&c.program.types, right.type)
			ptr_family_oc := (lk_oc == .Pointer || lk_oc == .Multi_Pointer || lk_oc == .Rawptr) && (rk_oc == .Pointer || rk_oc == .Multi_Pointer || rk_oc == .Rawptr)
			if !ptr_family_oc && (left.type != right.type || (!types.is_integer(&c.program.types, left.type) && !types.is_float(&c.program.types, left.type) && lk_oc != .String && lk_oc != .CString && lk_oc != .Bit_Set && lk_oc != .Pointer && lk_oc != .Multi_Pointer && lk_oc != .Rawptr)) {
diag.add(c.diags, e.pos, "ordered comparison requires 'int' operands or matching float operands, got %s and %s", type_name(&c.program.types, left.type), type_name(&c.program.types, right.type))
				return nil
			}
			out.type = types.BOOL
		}
		return out

	case .Address_Of:
		// Propagate the expected pointee type so that e.g. `&{}` can be
		// inferred as a zero struct literal of the expected type.
		saved_exp_ao := c.expected_type
		if saved_exp_ao != types.INVALID {
			ek_ao := types.kind_of(&c.program.types, saved_exp_ao)
			if ek_ao == .Pointer || ek_ao == .Multi_Pointer {
				if elem_ao := types.elem_of(&c.program.types, saved_exp_ao); elem_ao != types.INVALID {
					c.expected_type = elem_ao
				}
			}
		}
		operand := check_expr(c, e.left, false)
		c.expected_type = saved_exp_ao
		if operand == nil {
			return nil
		}
		operand_kind_ao := types.kind_of(&c.program.types, operand.type)
		allow_zero_addr := operand.kind == .Nil_Literal && (operand_kind_ao == .Dynamic || operand_kind_ao == .Slice || operand_kind_ao == .String || operand_kind_ao == .Map || operand_kind_ao == .Union || operand_kind_ao == .Any)
		allow_conv_addr := false
		if operand.kind == .Conversion && operand.left != nil {
			#partial switch operand.left.kind {
			case .Array_Literal, .Struct_Literal, .Dynamic_Literal, .Map_Literal, .Set_Literal:
				#partial switch operand_kind_ao {
				case .Slice, .Dynamic, .Array, .String, .Struct, .Union, .Map, .Any:
					allow_conv_addr = true
				}
			}
		}
		if !is_lvalue(operand) && operand.kind != .Array_Literal && operand.kind != .Struct_Literal && operand.kind != .Set_Literal && operand.kind != .Type_Assert && !allow_zero_addr && !allow_conv_addr {
diag.add(c.diags, e.pos, "cannot take the address of this expression")
			return nil
		}

		if operand.kind == .Index && types.kind_of(&c.program.types, operand.left.type) == .String {
			diag.add(c.diags, e.pos, "cannot take the address of a string element")
			return nil
		}
		if operand.kind == .Deref && operand.left != nil && types.kind_of(&c.program.types, operand.left.type) == .Soa_Pointer {
			// &ep^ is just ep (a #soa pointer value).
			return operand.left
		}
		if operand.kind == .Index {
			soa_base_ao := operand.left.type
			if types.kind_of(&c.program.types, soa_base_ao) == .Pointer {
				soa_base_ao = types.elem_of(&c.program.types, soa_base_ao)
			}
			soa_base_ao = strip_distinct_id(&c.program.types, soa_base_ao)
			if types.kind_of(&c.program.types, soa_base_ao) == .Soa {
				out_sp := new_expr(c)
				out_sp.kind = .Soa_Pointer_Make
				out_sp.pos = e.pos
				out_sp.left = operand
				out_sp.type = types.add_soa_pointer(&c.program.types, soa_base_ao)
				return out_sp
			}
		}
		if operand.kind == .Local && operand.local >= 0 && operand.local < len(c.procedure.locals) && c.procedure.locals[operand.local].is_soa_for_ref {
			loc_sf := c.procedure.locals[operand.local]
			idx_node_sf := new_expr(c)
			idx_node_sf.kind = .Local
			idx_node_sf.pos = operand.pos
			idx_node_sf.local = loc_sf.soa_for_idx
			idx_node_sf.type = c.procedure.locals[loc_sf.soa_for_idx].type
			base_node_sf := new_expr(c)
			base_node_sf.kind = .Local
			base_node_sf.pos = operand.pos
			base_node_sf.local = loc_sf.soa_for_base
			base_node_sf.type = c.procedure.locals[loc_sf.soa_for_base].type
			index_node_sf := new_expr(c)
			index_node_sf.kind = .Index
			index_node_sf.pos = e.pos
			index_node_sf.left = base_node_sf
			index_node_sf.right = idx_node_sf
			index_node_sf.type = types.elem_of(&c.program.types, loc_sf.soa_for_type)
			out_sf := new_expr(c)
			out_sf.kind = .Soa_Pointer_Make
			out_sf.pos = e.pos
			out_sf.left = index_node_sf
			out_sf.type = types.add_soa_pointer(&c.program.types, loc_sf.soa_for_type)
			return out_sf
		}
		if operand.kind == .Local && operand.local >= 0 && operand.local < len(c.procedure.locals) && c.procedure.locals[operand.local].is_ref && types.kind_of(&c.program.types, operand.type) == .Pointer {
			deref_ref := new_expr(c)
			deref_ref.kind = .Deref
			deref_ref.pos = operand.pos
			deref_ref.left = operand
			deref_ref.type = types.elem_of(&c.program.types, operand.type)
			out_ref := new_expr(c)
			out_ref.kind = .Address_Of
			out_ref.pos = e.pos
			out_ref.left = deref_ref
			out_ref.type = operand.type
			return out_ref
		}
		out := new_expr(c)
		out.kind = .Address_Of
		out.pos = e.pos
		out.left = operand
		out.type = types.add_pointer(&c.program.types, operand.type)
		return out

	case .Deref:
		operand := check_expr(c, e.left, false)
		if operand == nil {
			return nil
		}
		if types.kind_of(&c.program.types, operand.type) == .Soa_Pointer {
			out_dp := new_expr(c)
			out_dp.kind = .Deref
			out_dp.pos = e.pos
			out_dp.left = operand
			out_dp.type = types.info_of(&c.program.types, strip_distinct_id(&c.program.types, operand.type)).elem
			out_dp.type = types.info_of(&c.program.types, out_dp.type).elem
			return out_dp
		}
		if types.kind_of(&c.program.types, operand.type) != .Pointer {
			diag.add(c.diags, e.pos, "cannot dereference value of type %s", type_name(&c.program.types, operand.type))
			return nil
		}
		out := new_expr(c)
		out.kind = .Deref
		out.pos = e.pos
		out.left = operand
		out.type = types.elem_of(&c.program.types, operand.type)
		return out

	case .Implicit_Selector:
		matches := 0
		match_type := types.INVALID
		match_value: u64 = 0
		if c.expected_type != types.INVALID && types.kind_of(&c.program.types, c.expected_type) == .Union {
			for variant_us in types.union_data(&c.program.types, c.expected_type).variants {
				if types.is_enum(&c.program.types, variant_us) && c.enums != nil {
					if v_us, ok_us := find_enum_member(&c.program.types, c.enums, variant_us, e.name); ok_us {
						out := new_expr(c)
						out.kind = .Int_Literal
						out.type = variant_us
						out.pos = e.pos
						out.int_value = v_us
						return out
					}
				} else if types.kind_of(&c.program.types, variant_us) == .Union {
					for variant_us2 in types.union_data(&c.program.types, variant_us).variants {
						if types.is_enum(&c.program.types, variant_us2) && c.enums != nil {
							if v_us2, ok_us2 := find_enum_member(&c.program.types, c.enums, variant_us2, e.name); ok_us2 {
								out := new_expr(c)
								out.kind = .Int_Literal
								out.type = variant_us2
								out.pos = e.pos
								out.int_value = v_us2
								return out
							}
						}
					}
				}
			}
		}
		if c.expected_type != types.INVALID && c.enums != nil {
			exp_enum := types.INVALID
			ek := types.kind_of(&c.program.types, c.expected_type)
			if types.is_enum(&c.program.types, c.expected_type) {
				exp_enum = c.expected_type
			} else if ek == .Bit_Set {
				exp_enum = types.bitset_elem(&c.program.types, c.expected_type)
			} else if types.is_distinct(&c.program.types, c.expected_type) {
				under := types.elem_of(&c.program.types, c.expected_type)
				if types.is_enum(&c.program.types, under) {
					exp_enum = under
				} else if types.kind_of(&c.program.types, under) == .Bit_Set {
					exp_enum = types.bitset_elem(&c.program.types, under)
				}
			}
			if exp_enum != types.INVALID {
				if v, ok := find_enum_member(&c.program.types, c.enums, exp_enum, e.name); ok {
					out := new_expr(c)
					out.kind = .Int_Literal
					out.type = exp_enum if (ek == .Bit_Set || (types.is_distinct(&c.program.types, c.expected_type) && types.kind_of(&c.program.types, types.elem_of(&c.program.types, c.expected_type)) == .Bit_Set)) else c.expected_type
					out.pos = e.pos
					out.int_value = v
					return out
				}
			}
		}
		if c.enums != nil {
			for &en in c.enums^ {
				if v, ok := find_enum_member(&c.program.types, c.enums, en.id, e.name); ok {
					matches += 1
					match_type = en.id
					match_value = v
				}
			}
		}
		if matches == 0 && c.program.types.anon_enum_members != nil {
			for aid, amembers in c.program.types.anon_enum_members {
				for am in amembers {
					if am.name == e.name {
						matches += 1
						match_type = aid
						match_value = am.value
					}
				}
			}
		}
		if matches != 1 {
			if matches == 0 {
diag.add(c.diags, e.pos, "unknown implicit selector '.%s'", e.name)
			} else {
diag.add(c.diags, e.pos, "ambiguous implicit selector '.%s'", e.name)
			}
			return nil
		}
		out := new_expr(c)
		out.kind = .Int_Literal
		out.type = match_type
		out.pos = e.pos
		out.int_value = match_value
		return out

	case .Field:
		if e.left != nil && e.left.kind == .Ident && scopes_lookup(&c.scopes, e.left.name) < 0 {
			enum_id := find_enum_by_name(&c.program.types, c.enums, e.left.name)
			if enum_id == types.INVALID && c.program.types.aliases != nil {
				if alias_id_f, alias_ok_f := c.program.types.aliases[e.left.name]; alias_ok_f && types.is_enum(&c.program.types, types.ID(alias_id_f)) {
					enum_id = types.ID(alias_id_f)
				}
			}
			if enum_id != types.INVALID {
				val, ok := find_enum_member(&c.program.types, c.enums, enum_id, e.name)
				if !ok {
					diag.add(c.diags, e.pos, "enum '%s' has no member '%s'", e.left.name, e.name)
					return nil
				}
				out := new_expr(c)
				out.kind = .Int_Literal
				out.type = enum_id
				out.pos = e.pos
				out.int_value = val
				return out
			}
		}
		saved_nd_fld := len(c.diags.items)
		base := check_expr(c, e.left, false)
		if base == nil {
			is_missing_member := false
			for mmp2 in c.program.types.missing_member_positions {
				if mmp2 == e.pos { is_missing_member = true }
			}
			if is_missing_member {
				resize(&c.diags.items, saved_nd_fld)
				diag.add(c.diags, e.pos, "package '%s' has no member '%s'", e.left.name, e.name)
			}
			return nil
		}
		// Qualified enum member access: pkg.Enum.Member (including
		// distinct-of-enum types) reaches here with a typeid base.
		if base.type == types.TYPEID && base.kind == .Int_Literal {
			tid_qe := types.ID(base.int_value)
			stripped_qe := strip_distinct_id(&c.program.types, tid_qe)
			if types.is_enum(&c.program.types, stripped_qe) {
				val_qe, ok_qe := find_enum_member(&c.program.types, c.enums, stripped_qe, e.name)
				if !ok_qe {
					diag.add(c.diags, e.pos, "enum '%s' has no member '%s'", e.left.name, e.name)
					return nil
				}
				out_qe := new_expr(c)
				out_qe.kind = .Int_Literal
				out_qe.type = tid_qe
				out_qe.pos = e.pos
				out_qe.int_value = val_qe
				return out_qe
			}
		}
		if base.type == types.CONTEXT {
			ctx_struct := types.find_runtime_context(&c.program.types)
			if ctx_struct != types.INVALID && types.kind_of(&c.program.types, ctx_struct) == .Struct {
				for cf in types.struct_data(&c.program.types, ctx_struct).fields {
					if cf.name == e.name {
						deref := new_expr(c)
						deref.kind = .Deref
						deref.pos = e.pos
						deref.left = base
						deref.type = ctx_struct
						out := new_expr(c)
						out.kind = .Field
						out.pos = e.pos
						out.left = deref
						out.field_offset = cf.offset
						out.type = cf.type
						return out
					}
				}
			}
			diag.add(c.diags, e.pos, "context has no field '%s'", e.name)
			return nil
		}
		if base.type == types.ANY {
			if e.name == "data" {
				out := new_expr(c)
				out.kind = .Field
				out.pos = e.pos
				out.left = base
				out.field_offset = 0
				out.type = types.RAWPTR
				return out
			}
			if e.name == "typeid" || e.name == "id" {
				out := new_expr(c)
				out.kind = .Field
				out.pos = e.pos
				out.left = base
				out.field_offset = 8
				out.type = types.TYPEID
				return out
			}
			out := new_expr(c)
			out.kind = .Field
			out.pos = e.pos
			out.left = base
			out.field_offset = 0
			out.type = types.RAWPTR
			return out
		}
		if types.kind_of(&c.program.types, base.type) == .Pointer && types.elem_of(&c.program.types, base.type) == types.ANY {
			if e.name == "data" || e.name == "id" {
				out := new_expr(c)
				out.kind = .Field
				out.pos = e.pos
				out.left = base
				out.field_offset = 0 if e.name == "data" else 8
				out.type = types.RAWPTR if e.name == "data" else types.TYPEID
				return out
			}
		}
		{
			dyn_type_f := base.type
			if types.kind_of(&c.program.types, dyn_type_f) == .Pointer {
				dyn_type_f = types.elem_of(&c.program.types, dyn_type_f)
			}
			if types.kind_of(&c.program.types, dyn_type_f) == .Dynamic {
				elem_f := types.elem_of(&c.program.types, dyn_type_f)
				if e.name == "data" || e.name == "len" || e.name == "cap" || e.name == "allocator" {
					out := new_expr(c)
					out.kind = .Field
					out.pos = e.pos
					out.left = base
					out.field_offset = 0 if e.name == "data" else (8 if e.name == "len" else (16 if e.name == "cap" else 24))
					if e.name == "data" {
						out.type = types.add_multi_pointer(&c.program.types, elem_f)
					} else if e.name == "allocator" {
						alloc_f := types.find_by_suffix(&c.program.types, "$Allocator")
						out.type = alloc_f if alloc_f != types.INVALID else types.RAWPTR
					} else {
						out.type = types.INT
					}
					return out
				}
			}
		}
		if types.kind_of(&c.program.types, base.type) == .Map && e.name == "allocator" {
			out := new_expr(c)
			out.kind = .Field
			out.pos = e.pos
			out.left = base
			out.field_offset = 16
			alloc_t := types.find_by_suffix(&c.program.types, "$Allocator")
			out.type = alloc_t if alloc_t != types.INVALID else types.RAWPTR
			return out
		}
		// for-& loop variables (and other refs) auto-deref through
		// reference layers for field access (e.g. &t in [dynamic]^Thread).
		for {
			ref_local_idx := -1
			if base.kind == .Local && base.local >= 0 && base.local < len(c.procedure.locals) && c.procedure.locals[base.local].is_ref {
				ref_local_idx = base.local
			} else if base.kind == .Deref && base.left != nil && base.left.kind == .Local && base.left.local >= 0 && base.left.local < len(c.procedure.locals) && c.procedure.locals[base.left.local].is_ref {
				ref_local_idx = base.left.local
			}
			if ref_local_idx < 0 || types.kind_of(&c.program.types, base.type) != .Pointer {
				break
			}
			if types.kind_of(&c.program.types, types.elem_of(&c.program.types, base.type)) != .Pointer {
				break
			}
			deref_ref := new_expr(c)
			deref_ref.kind = .Deref
			deref_ref.pos = base.pos
			deref_ref.left = base
			deref_ref.type = types.elem_of(&c.program.types, base.type)
			base = deref_ref
		}
		{
			bk0 := types.kind_of(&c.program.types, base.type)
			if bk0 == .Pointer {
				elem_bk := types.elem_of(&c.program.types, base.type)
				ek_bk := types.kind_of(&c.program.types, elem_bk)
				if ek_bk == .Array || ek_bk == .Simd || ek_bk == .Quaternion64 || ek_bk == .Quaternion128 || ek_bk == .Quaternion256 {
					deref_bk := new_expr(c)
					deref_bk.kind = .Deref
					deref_bk.pos = e.pos
					deref_bk.left = base
					deref_bk.type = elem_bk
					base = deref_bk
					bk0 = ek_bk
				}
			}
			if bk0 == .Soa_Pointer {
				// Swizzle fields on an SOA pointer to an array/simd element
				// behave as on the dereferenced element (backend addresses
				// the columns directly for single lanes and scatters for
				// multi-lane writes).
				soa_ty_sw := types.elem_of(&c.program.types, base.type)
				elem_ty_sw := types.elem_of(&c.program.types, soa_ty_sw)
				ek_sw := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, elem_ty_sw))
				if ek_sw == .Array || ek_sw == .Simd {
					deref_sw := new_expr(c)
					deref_sw.kind = .Deref
					deref_sw.pos = e.pos
					deref_sw.left = base
					deref_sw.type = elem_ty_sw
					base = deref_sw
					bk0 = ek_sw
				}
			}
			if bk0 == .Array || bk0 == .Simd {
				lanes_sw := types.info_of(&c.program.types, base.type).array_len
				sw_ok := len(e.name) > 0
				sw_indices: [dynamic]int = nil
				if sw_ok {
					sw_indices = make([dynamic]int, 0, len(e.name))
					for ch in e.name {
						sw_idx := -1
						switch ch {
						case 'x', 'r': sw_idx = 0
						case 'y', 'g': sw_idx = 1
						case 'z', 'b': sw_idx = 2
						case 'w', 'a': sw_idx = 3
						}
						if sw_idx < 0 || sw_idx >= lanes_sw {
							sw_ok = false
							break
						}
						append(&sw_indices, sw_idx)
					}
				}
				if sw_ok {
					sw_elem := types.elem_of(&c.program.types, base.type)
					if bk0 == .Simd && len(sw_indices) == 1 {
						out := new_expr(c)
						out.kind = .Field
						out.pos = e.pos
						out.left = base
						out.field_offset = sw_indices[0] * types.size_of(&c.program.types, sw_elem)
						out.type = sw_elem
						delete(sw_indices)
						return out
					}
					if bk0 == .Simd && (len(sw_indices) & (len(sw_indices) - 1)) != 0 {
						delete(sw_indices)
						diag.add(c.diags, e.pos, "swizzle with a #simd vector must have a power of two components")
						return nil
					}
					out := new_expr(c)
					out.kind = .Swizzle
					out.pos = e.pos
					out.args = make([]^checked.Expr, 1)
					out.args[0] = base
					out.indices = sw_indices[:]
					if len(sw_indices) == 1 {
						out.type = sw_elem
					} else if bk0 == .Simd {
						out.type = types.add_simd(&c.program.types, sw_elem, len(sw_indices))
					} else if len(sw_indices) == lanes_sw {
						out.type = base.type
					} else {
						out.type = types.add_array(&c.program.types, sw_elem, len(sw_indices))
					}
					return out
				}
				if sw_indices != nil { delete(sw_indices) }
			}
			if bk0 == .Array || bk0 == .Simd {
				// Fall through to the normal field error below if not a valid swizzle.
			}
			if bk0 == .Quaternion64 || bk0 == .Quaternion128 || bk0 == .Quaternion256 {
				comp_idx := -1
				switch e.name {
				case "w", "r": comp_idx = 0
				case "x", "i": comp_idx = 1
				case "y", "j": comp_idx = 2
				case "z", "k": comp_idx = 3
				}
				if comp_idx >= 0 {
					out := new_expr(c)
					out.kind = .Field
					out.pos = e.pos
					out.left = base
					out.field_offset = comp_idx * types.size_of(&c.program.types, types.elem_of(&c.program.types, base.type))
					out.type = types.elem_of(&c.program.types, base.type)
					return out
				}
				diag.add(c.diags, e.pos, "quaternion has no field '%s'", e.name)
				return nil
			}
		}
		{
			bst_sp := base.type
			if types.kind_of(&c.program.types, bst_sp) == .Pointer {
				bst_sp = types.elem_of(&c.program.types, bst_sp)
			}
			bst_sp = strip_distinct_id(&c.program.types, bst_sp)
			bk_sp := types.kind_of(&c.program.types, bst_sp)
			if bk_sp == .Soa_Pointer {
				sp_info := types.info_of(&c.program.types, bst_sp)
				elem_struct_sp := strip_distinct_id(&c.program.types, types.info_of(&c.program.types, sp_info.elem).elem)
				if types.kind_of(&c.program.types, elem_struct_sp) == .Struct {
					if off_sp, ft_sp, ok_sp := find_promoted_field(&c.program.types, elem_struct_sp, e.name, 0, 0); ok_sp {
						out_sp := new_expr(c)
						out_sp.kind = .Field
						out_sp.pos = e.pos
						out_sp.left = base
						out_sp.field_offset = off_sp
						out_sp.type = ft_sp
						return out_sp
					}
				}
				diag.add(c.diags, e.pos, "SOA pointer has no field '%s'", e.name)
				return nil
			}
			if bk_sp == .Struct {
				data_sp := types.struct_data(&c.program.types, bst_sp)
				has_direct_sp := false
				for f_sp in data_sp.fields {
					if f_sp.name == e.name { has_direct_sp = true; break }
				}
				if !has_direct_sp {
					chain_sp, chain_types_sp, elem_off_sp, ft_sp, _soa_sp, found_sp := find_soa_ptr_chain(&c.program.types, bst_sp, e.name, 0)
					if found_sp {
						cur_sp := base
						for ci_sp in 0 ..< len(chain_sp) {
							nd_sp := new_expr(c)
							nd_sp.kind = .Field
							nd_sp.pos = e.pos
							nd_sp.left = cur_sp
							nd_sp.field_offset = chain_sp[ci_sp]
							nd_sp.type = chain_types_sp[ci_sp]
							cur_sp = nd_sp
						}
						delete(chain_sp)
						delete(chain_types_sp)
						out_sp := new_expr(c)
						out_sp.kind = .Field
						out_sp.pos = e.pos
						out_sp.left = cur_sp
						out_sp.field_offset = elem_off_sp
						out_sp.type = ft_sp
						return out_sp
					}
				}
			}
		}
		{
			// Field access on #soa values/pointers resolves against the
			// synthesized column struct (columns + footer fields).
			soa_base_f := base.type
			if types.kind_of(&c.program.types, soa_base_f) == .Pointer {
				soa_base_f = types.elem_of(&c.program.types, soa_base_f)
			}
			soa_base_f = strip_distinct_id(&c.program.types, soa_base_f)
			if types.kind_of(&c.program.types, soa_base_f) == .Soa {
				soa_data_f := types.struct_data(&c.program.types, soa_base_f)
				for f_soa in soa_data_f.fields {
					if f_soa.name == e.name {
						out_soa_f := new_expr(c)
						out_soa_f.kind = .Field
						out_soa_f.pos = e.pos
						out_soa_f.left = base
						out_soa_f.field_offset = f_soa.offset
						out_soa_f.type = f_soa.type
						return out_soa_f
					}
				}
			}
		}
		struct_id := base.type
		base_kind := types.kind_of(&c.program.types, base.type)
		if base_kind == .Pointer {
			elem := types.elem_of(&c.program.types, base.type)
			if types.kind_of(&c.program.types, elem) != .Struct {
diag.add(c.diags, e.pos, "field access requires a struct or pointer to struct, got %s", type_name(&c.program.types, base.type))
				return nil
			}
			struct_id = elem
		} else if base_kind != .Struct {
diag.add(c.diags, e.pos, "field access requires a struct or pointer to struct, got %s", type_name(&c.program.types, base.type))
			return nil
		}
		data := types.struct_data(&c.program.types, struct_id)
		field_index := -1
		for f, fi in data.fields {
			if f.name == e.name {
				field_index = fi
				break
			}
		}
		if field_index >= 0 {
			f := data.fields[field_index]
			out := new_expr(c)
			out.kind = .Field
			out.pos = e.pos
			out.left = base
			out.field_offset = f.offset
			out.type = f.type
			return out
		}
		if off, ft, ok := find_promoted_field(&c.program.types, struct_id, e.name, 0, 0); ok {
			out := new_expr(c)
			out.kind = .Field
			out.pos = e.pos
			out.left = base
			out.field_offset = off
			out.type = ft
			return out
		}
		diag.add(c.diags, e.pos, "struct '%s' has no field '%s'", types.name_of(&c.program.types, struct_id), e.name)
		return nil

	case .Index:
		base := check_expr(c, e.left, false)
		if base == nil {
			return nil
		}
		base_kind := types.kind_of(&c.program.types, base.type)
		if base_kind == .Pointer && types.kind_of(&c.program.types, types.elem_of(&c.program.types, base.type)) == .Map {
			base_kind = .Map
		}
		if base_kind == .Map {
			index := check_expr(c, e.right, false)
			if index == nil {
				return nil
			}
			map_id := base.type
			if types.kind_of(&c.program.types, map_id) == .Pointer {
				map_id = types.elem_of(&c.program.types, map_id)
			}
			for types.is_distinct(&c.program.types, map_id) {
				map_id = types.elem_of(&c.program.types, map_id)
			}
			key_type := types.info_of(&c.program.types, map_id).key_elem
			if !coerce_expr(c, index, key_type) {
				diag.add(c.diags, e.right.pos, "map key has type %s, expected %s", type_name(&c.program.types, index.type), type_name(&c.program.types, key_type))
				return nil
			}
			out := new_expr(c)
			out.kind = .Index
			out.pos = e.pos
			out.left = base
			out.right = index
			out.type = types.elem_of(&c.program.types, map_id)
			return out
		}
		{
			mat_id_idx := base.type
			if types.kind_of(&c.program.types, mat_id_idx) == .Pointer {
				mat_id_idx = types.elem_of(&c.program.types, mat_id_idx)
			}
			mat_id_idx = strip_distinct_id(&c.program.types, mat_id_idx)
			if types.kind_of(&c.program.types, mat_id_idx) == .Matrix {
				minfo_idx := types.info_of(&c.program.types, mat_id_idx)
				check_mat_index :: proc(c2: ^Checker, ex: ^checked.Expr) -> bool {
					return ex.type == types.INT || types.is_integer(&c2.program.types, ex.type)
				}
				if len(e.args) > 0 {
					row_idx := check_expr(c, e.right, false)
					if row_idx == nil {
						return nil
					}
					if !check_mat_index(c, row_idx) {
						diag.add(c.diags, e.right.pos, "matrix row index must be 'int', got %s", type_name(&c.program.types, row_idx.type))
						return nil
					}
					col_idx := check_expr(c, e.args[0], false)
					if col_idx == nil {
						return nil
					}
					if !check_mat_index(c, col_idx) {
						diag.add(c.diags, e.args[0].pos, "matrix column index must be 'int', got %s", type_name(&c.program.types, col_idx.type))
						return nil
					}
					mout := new_expr(c)
					mout.kind = .Index
					mout.pos = e.pos
					mout.left = base
					mout.right = row_idx
					mout.args = make([]^checked.Expr, 1)
					mout.args[0] = col_idx
					mout.type = minfo_idx.elem
					return mout
				}
				idx_mi := check_expr(c, e.right, false)
				if idx_mi == nil {
					return nil
				}
				if !check_mat_index(c, idx_mi) {
					diag.add(c.diags, e.right.pos, "matrix index must be 'int', got %s", type_name(&c.program.types, idx_mi.type))
					return nil
				}
				mout1 := new_expr(c)
				mout1.kind = .Index
				mout1.pos = e.pos
				mout1.left = base
				mout1.right = idx_mi
				n_vec := minfo_idx.mat_cols if minfo_idx.mat_row_major else minfo_idx.mat_rows
				mout1.type = types.add_array(&c.program.types, minfo_idx.elem, n_vec)
				return mout1
			}
		}
		{
			soa_id_idx := base.type
			if types.kind_of(&c.program.types, soa_id_idx) == .Pointer {
				soa_id_idx = types.elem_of(&c.program.types, soa_id_idx)
			}
			soa_id_idx = strip_distinct_id(&c.program.types, soa_id_idx)
			if types.kind_of(&c.program.types, soa_id_idx) == .Soa {
				soa_info_idx := types.info_of(&c.program.types, soa_id_idx)
				idx_s := check_expr(c, e.right, false)
				if idx_s == nil {
					return nil
				}
				if idx_s.type != types.INT && !types.is_integer(&c.program.types, idx_s.type) {
					diag.add(c.diags, e.right.pos, "SOA index must be 'int', got %s", type_name(&c.program.types, idx_s.type))
					return nil
				}
				sout := new_expr(c)
				sout.kind = .Index
				sout.pos = e.pos
				sout.left = base
				sout.right = idx_s
				sout.type = soa_info_idx.elem
				return sout
			}
			if types.kind_of(&c.program.types, base.type) == .Soa_Pointer {
				soa_ty_ip := types.elem_of(&c.program.types, base.type)
				elem_ty_ip := types.elem_of(&c.program.types, soa_ty_ip)
				ek_ip := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, elem_ty_ip))
				if ek_ip == .Array || ek_ip == .Simd {
					idx_ip := check_expr(c, e.right, false)
					if idx_ip == nil {
						return nil
					}
					if idx_ip.type != types.INT && !types.is_integer(&c.program.types, idx_ip.type) {
						diag.add(c.diags, e.right.pos, "index must be 'int', got %s", type_name(&c.program.types, idx_ip.type))
						return nil
					}
					ipout := new_expr(c)
					ipout.kind = .Index
					ipout.pos = e.pos
					ipout.left = base
					ipout.right = idx_ip
					ipout.type = types.elem_of(&c.program.types, elem_ty_ip)
					return ipout
				}
			}
		}
		if base_kind == .Pointer && types.kind_of(&c.program.types, types.elem_of(&c.program.types, base.type)) == .Array {
			base_kind = .Array
		}
		if base_kind == .Pointer {
			elem_bk := types.elem_of(&c.program.types, base.type)
			ek_bk := types.kind_of(&c.program.types, elem_bk)
			if ek_bk != .Array && ek_bk != .Slice && ek_bk != .String && ek_bk != .Dynamic {
				conv_bk := new_expr(c)
				conv_bk.kind = .Conversion
				conv_bk.pos = base.pos
				conv_bk.left = base
				conv_bk.type = types.add_multi_pointer(&c.program.types, elem_bk)
				base = conv_bk
				base_kind = .Multi_Pointer
			}
		}
		if base_kind == .Pointer {
			elem_ib := types.elem_of(&c.program.types, base.type)
			ek_ib := types.kind_of(&c.program.types, elem_ib)
			if ek_ib == .Dynamic || ek_ib == .String || ek_ib == .Slice || ek_ib == .Array || ek_ib == .Multi_Pointer {
				deref_ib := new_expr(c)
				deref_ib.kind = .Deref
				deref_ib.pos = base.pos
				deref_ib.left = base
				deref_ib.type = elem_ib
				base = deref_ib
				base_kind = ek_ib
			}
		}
		if base_kind != .Array && base_kind != .Slice && base_kind != .String && base_kind != .Multi_Pointer && base_kind != .Dynamic && base_kind != .Simd {
diag.add(c.diags, e.pos, "indexing requires an array, slice, string, or multi-pointer, got %s", type_name(&c.program.types, base.type))
			return nil
		}
		base_ib := strip_distinct_id(&c.program.types, base.type)
		if types.kind_of(&c.program.types, base_ib) == .Pointer {
			base_ib = strip_distinct_id(&c.program.types, types.elem_of(&c.program.types, base_ib))
		}
		saved_exp_idx := c.expected_type
		if types.kind_of(&c.program.types, base_ib) == .Array {
			idx_enum := types.info_of(&c.program.types, base_ib).key_elem
			if idx_enum != types.INVALID && types.is_enum(&c.program.types, idx_enum) {
				c.expected_type = idx_enum
			}
		}
		index := check_expr(c, e.right, false)
		c.expected_type = saved_exp_idx
		if index == nil {
			return nil
		}
		if index.type != types.INT && !types.is_integer(&c.program.types, index.type) {
			if types.is_enum(&c.program.types, index.type) {
				enum_info := types.info_of(&c.program.types, index.type)
				underlying := enum_info.elem if enum_info.elem != types.INVALID else types.INT
				index_ok := false
				if index.kind == .Int_Literal {
					index.type = underlying
					index_ok = true
				} else {
					index_ok = coerce_expr(c, index, underlying)
				}
				if !index_ok {
					diag.add(c.diags, e.right.pos, "array index must be 'int', got %s", type_name(&c.program.types, index.type))
					return nil
				}
			} else {
				diag.add(c.diags, e.right.pos, "array index must be 'int', got %s", type_name(&c.program.types, index.type))
				return nil
			}
		}
		out := new_expr(c)
		out.kind = .Index
		out.pos = e.pos
		out.left = base
		out.right = index
		if types.kind_of(&c.program.types, base.type) == .Pointer {
			idx_ptr_ty := types.elem_of(&c.program.types, base.type)
			for types.is_distinct(&c.program.types, idx_ptr_ty) {
				idx_ptr_ty = types.elem_of(&c.program.types, idx_ptr_ty)
			}
			out.type = types.elem_of(&c.program.types, idx_ptr_ty)
		} else {
			idx_base_ty := base.type
			for types.is_distinct(&c.program.types, idx_base_ty) {
				idx_base_ty = types.elem_of(&c.program.types, idx_base_ty)
			}
			out.type = types.elem_of(&c.program.types, idx_base_ty)
		}
		return out

	case .Slice_Expr:
		base := check_expr(c, e.left, false)
		if base == nil {
			return nil
		}
		base_kind := types.kind_of(&c.program.types, base.type)
		if base_kind == .Pointer {
			elem_sb := types.elem_of(&c.program.types, base.type)
			ek_sb := types.kind_of(&c.program.types, elem_sb)
			if ek_sb == .Dynamic || ek_sb == .String || ek_sb == .Slice || ek_sb == .Array || ek_sb == .Multi_Pointer || ek_sb == .Soa {
				deref_sb := new_expr(c)
				deref_sb.kind = .Deref
				deref_sb.pos = base.pos
				deref_sb.left = base
				deref_sb.type = elem_sb
				base = deref_sb
				base_kind = ek_sb
			}
		}
		result_type := types.INVALID
		#partial switch base_kind {
		case .Rawptr:
			if types.kind_of(&c.program.types, c.expected_type) == .Slice {
				result_type = c.expected_type
			} else if types.kind_of(&c.program.types, c.expected_type) == .Multi_Pointer {
				result_type = c.expected_type
			} else {
diag.add(c.diags, e.pos, "slicing requires an array, string, or slice, got %s", type_name(&c.program.types, base.type))
				return nil
			}
		case .Pointer:
			result_type = types.add_multi_pointer(&c.program.types, types.elem_of(&c.program.types, base.type)) if e.high == nil else types.add_slice(&c.program.types, types.elem_of(&c.program.types, base.type))
		case .Multi_Pointer:
			result_type = base.type if e.high == nil else types.add_slice(&c.program.types, types.elem_of(&c.program.types, base.type))
		case .Soa:
			soa_base_ty := strip_distinct_id(&c.program.types, base.type)
			result_type = types.add_soa(&c.program.types, types.info_of(&c.program.types, soa_base_ty).elem, 2, 0)
		case .Array, .Slice, .Dynamic:
			slice_arr_ty := base.type
			for types.is_distinct(&c.program.types, slice_arr_ty) {
				slice_arr_ty = types.elem_of(&c.program.types, slice_arr_ty)
			}
			result_type = types.add_slice(&c.program.types, types.elem_of(&c.program.types, slice_arr_ty))
		case .String:
			result_type = base.type
		case:
		diag.add(c.diags, e.pos, "slicing requires an array, string, or slice, got %s", type_name(&c.program.types, base.type))
			return nil
		}
		low: ^checked.Expr = nil
		high: ^checked.Expr = nil
		if e.low != nil {
			lo := check_expr(c, e.low, false)
			if lo == nil {
				return nil
			}
			if lo.type != types.INT {
				if types.is_integer(&c.program.types, lo.type) {
					coerce_expr(c, lo, types.INT)
				} else {
					diag.add(c.diags, e.low.pos, "slice lower bound must be 'int', got %s", type_name(&c.program.types, lo.type))
					return nil
				}
			}
			low = lo
		}
		if e.high != nil {
			hi := check_expr(c, e.high, false)
			if hi == nil {
				return nil
			}
			if hi.type != types.INT {
				if types.is_integer(&c.program.types, hi.type) {
					coerce_expr(c, hi, types.INT)
				} else {
					diag.add(c.diags, e.high.pos, "slice upper bound must be 'int', got %s", type_name(&c.program.types, hi.type))
					return nil
				}
			}
			high = hi
		}
		out := new_expr(c)
		out.kind = .Slice_Expr
		out.pos = e.pos
		out.left = base
		out.low = low
		out.high = high
		out.type = result_type
		return out

	case .Set_Literal:
		elem_type := types.INVALID
		out := new_expr(c)
		out.kind = .Set_Literal
		out.pos = e.pos
		if len(e.args) > 0 {
			out.args = make([]^checked.Expr, len(e.args))
		}
		expected_bs_sl := types.INVALID
		if e.type_expr != nil {
			scratch_sl: diag.List
			if bt_sl, bt_sl_ok := resolve_type_expr(&c.program.types, e.type_expr, &scratch_sl, "bit_set type"); bt_sl_ok && types.kind_of(&c.program.types, bt_sl) == .Bit_Set {
				expected_bs_sl = bt_sl
			}
			diag.destroy(&scratch_sl)
		} else if c.expected_type != types.INVALID && types.kind_of(&c.program.types, c.expected_type) == .Bit_Set {
			expected_bs_sl = c.expected_type
		}
		if len(e.args) > 0 && c.expected_type != types.INVALID && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, c.expected_type)) == .Struct {
		}
		// Brace literals in array/slice/matrix contexts are array literals,
		// not bit sets (e.g. [][]u8{...} elements).
		if expected_bs_sl == types.INVALID && len(e.args) > 0 && c.expected_type != types.INVALID {
			ek_sl := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, c.expected_type))
			if ek_sl == .Slice || ek_sl == .Array || ek_sl == .Simd || ek_sl == .Matrix || ek_sl == .Dynamic || ek_sl == .Soa || ek_sl == .Struct {
				copy_sl2 := new(ast.Expr)
				copy_sl2^ = e^
				copy_sl2.kind = .Struct_Literal if ek_sl == .Struct else .Array_Literal
				saved_exp_sl2 := c.expected_type
				out_sl2 := check_expr_impl(c, copy_sl2, allow_i64_min_magnitude, allow_multi)
				c.expected_type = saved_exp_sl2
				return out_sl2
			}
		}
		for arg, i in e.args {
			saved_exp_sl := c.expected_type
			if expected_bs_sl != types.INVALID {
				c.expected_type = types.bitset_elem(&c.program.types, expected_bs_sl)
			}
			ca := check_expr(c, arg, false)
			c.expected_type = saved_exp_sl
			if ca == nil {
				return nil
			}
			if elem_type == types.INVALID {
				elem_type = ca.type
			} else if ca.type != elem_type {
				if !(types.is_integer(&c.program.types, elem_type) && !types.is_enum(&c.program.types, elem_type) && coerce_expr(c, ca, elem_type)) {
diag.add(c.diags, arg.pos, "set elements must have the same type, got %s and %s", type_name(&c.program.types, elem_type), type_name(&c.program.types, ca.type))
					return nil
				}
			}
			out.args[i] = ca
		}
		if elem_type == types.INVALID {
			if c.expected_type != types.INVALID {
				ek_exp := types.kind_of(&c.program.types, c.expected_type)
				if ek_exp == .Struct {
					out.kind = .Struct_Literal
					out.type = c.expected_type
					return out
				}
				if ek_exp == .Array || ek_exp == .Simd {
					out.kind = .Array_Literal
					out.type = c.expected_type
					return out
				}
				if ek_exp == .Map || ek_exp == .Dynamic || ek_exp == .Slice || ek_exp == .String || ek_exp == .CString || ek_exp == .Bool || ek_exp == .Bit_Set || ek_exp == .Union || types.is_integer(&c.program.types, c.expected_type) {
					out.type = c.expected_type
					return out
				}
				// Any other expected type (pointer, proc, float, any, ...):
				// `{}` is its zero value (e.g. `return {}, .Err` for ^T).
				fill_zero_value_expr(c, out, c.expected_type)
				return out
			}
			out.type = types.INVALID
			return out
		}
		if !types.is_enum(&c.program.types, elem_type) && !types.is_integer(&c.program.types, elem_type) {
diag.add(c.diags, e.pos, "set elements must be enum or integer values, got %s", type_name(&c.program.types, elem_type))
			return nil
		}
		if expected_bs_sl != types.INVALID {
			out.type = expected_bs_sl
			return out
		}
		nbits := types.size_of(&c.program.types, elem_type) * 8
		if nbits > 64 {
			nbits = 64
		}
		out.type = types.add_bit_set(&c.program.types, elem_type, nbits)
		return out

	case .Struct_Literal:
		if strings.contains(type_name(&c.program.types, c.expected_type), "Endpoint") {
		}
		if e.type_expr == nil && c.expected_type != types.INVALID {
			ek_sc := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, c.expected_type))
			named_struct_sc := false
			if e.name != "" {
				if nid_sc := types.find_named(&c.program.types, e.name); nid_sc != types.INVALID && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, nid_sc)) == .Struct {
					named_struct_sc = true
				}
			}
			if !named_struct_sc && (ek_sc == .Array || ek_sc == .Simd || ek_sc == .Slice || ek_sc == .Soa) {
				copy_sc := new(ast.Expr)
				copy_sc^ = e^
				copy_sc.kind = .Array_Literal
				saved_exp_sc2 := c.expected_type
				out_sc := check_expr_impl(c, copy_sc, allow_i64_min_magnitude, allow_multi)
				c.expected_type = saved_exp_sc2
				return out_sc
			}
		}
		struct_id := types.INVALID
		if e.type_expr != nil {
			sid, sid_ok := resolve_type_expr(&c.program.types, e.type_expr, c.diags, "struct type")
			if !sid_ok {
				return nil
			}
			struct_id = sid
		} else if e.name == "" && c.expected_type != types.INVALID && (types.kind_of(&c.program.types, c.expected_type) == .Struct || types.kind_of(&c.program.types, c.expected_type) == .Map || types.kind_of(&c.program.types, c.expected_type) == .Matrix || c.expected_type == types.ANY) {
			struct_id = c.expected_type
		} else if e.name == "any" {
			struct_id = types.ANY
		} else {
			// Exact named type first, then an in-scope polymorphic
			// substitution, and only then the suffix-based fallback for
			// mangled references (which could otherwise pick an unrelated
			// type that happens to share the base name).
			struct_id = types.find_named_exact(&c.program.types, e.name)
			if struct_id == types.INVALID {
				if sid_sub, sub_ok := types.lookup_subst(&c.program.types, e.name); sub_ok {
					struct_id = sid_sub
				}
			}
			if struct_id == types.INVALID {
				struct_id = types.find_named(&c.program.types, e.name)
			}
		}
		if strings.contains(e.name, "m256") {
		}
		if struct_id != types.INVALID {
			// `Alias{...}` where Alias names a slice or dynamic array is an
			// array-style literal, not a struct literal.
			sk_conv := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, struct_id))
			if sk_conv == .Slice || sk_conv == .Dynamic {
				copy_conv := new(ast.Expr)
				copy_conv^ = e^
				copy_conv.kind = .Array_Literal
				saved_exp_conv := c.expected_type
				out_conv := check_expr_impl(c, copy_conv, allow_i64_min_magnitude, allow_multi)
				c.expected_type = saved_exp_conv
				return out_conv
			}
		}
		if struct_id != types.INVALID && types.kind_of(&c.program.types, struct_id) == .Map {
			base_map_sl := strip_distinct_id(&c.program.types, struct_id)
			map_info_sl := types.info_of(&c.program.types, base_map_sl)
			key_type_sl := map_info_sl.key_elem
			val_type_sl := map_info_sl.elem
			map_out := new_expr(c)
			map_out.kind = .Map_Literal
			map_out.type = struct_id
			map_out.pos = e.pos
			map_args_out := make([dynamic]^checked.Expr, 0, len(e.args) * 2)
			for arg, i in e.args {
				key_ast_sl: ^ast.Expr = nil
				if e.key_exprs != nil && i < len(e.key_exprs) && e.key_exprs[i] != nil {
					key_ast_sl = e.key_exprs[i]
				} else if i < len(e.arg_names) && e.arg_names[i] != "" {
					synth_key := new(ast.Expr)
					synth_key.kind = .Ident
					synth_key.pos = arg.pos
					synth_key.name = e.arg_names[i]
					key_ast_sl = synth_key
				}
				if key_ast_sl == nil {
					diag.add(c.diags, arg.pos, "Only 'field = value' elements are allowed in a map literal")
					return nil
				}
				if key_type_sl == types.TYPEID {
					// Typeid map keys can be type expressions.
					if ktid, ktid_ok := resolve_type_arg(&c.program.types, key_ast_sl, c.diags, "map literal key"); ktid_ok {
						kc_tid := new_expr(c)
						kc_tid.kind = .Int_Literal
						kc_tid.type = types.TYPEID
						kc_tid.pos = key_ast_sl.pos
						kc_tid.int_value = u64(ktid)
						append(&map_args_out, kc_tid)
					} else {
						return nil
					}
				} else {
					saved_exp_mk2 := c.expected_type
					c.expected_type = key_type_sl
					kc_sl := check_expr(c, key_ast_sl, false)
					c.expected_type = saved_exp_mk2
					if kc_sl == nil {
						return nil
					}
					if !coerce_expr(c, kc_sl, key_type_sl) {
						diag.add(c.diags, key_ast_sl.pos, "map key has type %s, expected %s", type_name(&c.program.types, kc_sl.type), type_name(&c.program.types, key_type_sl))
						return nil
					}
					append(&map_args_out, kc_sl)
				}
				saved_exp_mv := c.expected_type
				convert_brace_literal(c, arg, val_type_sl)
				c.expected_type = val_type_sl
				vc_sl := check_expr(c, arg, false)
				c.expected_type = saved_exp_mv
				if vc_sl == nil {
					return nil
				}
				if !coerce_expr(c, vc_sl, val_type_sl) {
					diag.add(c.diags, arg.pos, "map value has type %s, expected %s", type_name(&c.program.types, vc_sl.type), type_name(&c.program.types, val_type_sl))
					return nil
				}
				append(&map_args_out, vc_sl)
			}
			if len(map_args_out) > 0 {
				map_out.args = map_args_out[:]
			} else {
				delete(map_args_out)
			}
			return map_out
		}
		if struct_id != types.INVALID && len(e.args) == 0 && types.kind_of(&c.program.types, struct_id) != .Struct && types.kind_of(&c.program.types, struct_id) != .Bit_Set {
			zout := new_expr(c)
			zout.pos = e.pos
			fill_zero_value_expr(c, zout, struct_id)
			return zout
		}
		if struct_id != types.INVALID && (types.kind_of(&c.program.types, struct_id) == .Simd || types.kind_of(&c.program.types, struct_id) == .Array || types.kind_of(&c.program.types, struct_id) == .Matrix || types.kind_of(&c.program.types, struct_id) == .Soa) {
			out := new_expr(c)
			out.kind = .Array_Literal
			out.pos = e.pos
			out.type = struct_id
			if len(e.args) > 0 {
				out.args = make([]^checked.Expr, len(e.args))
			}
			base_struct_lit := strip_distinct_id(&c.program.types, struct_id)
			elem_id_lit := types.info_of(&c.program.types, base_struct_lit).elem
			mat_lit_info := types.info_of(&c.program.types, base_struct_lit)
			is_mat_lit := types.kind_of(&c.program.types, base_struct_lit) == .Matrix
			saved_exp2 := c.expected_type
			c.expected_type = elem_id_lit
			for arg, i in e.args {
				if arg == nil { continue }
				convert_brace_literal(c, arg, elem_id_lit)
				ca := check_expr(c, arg, false)
				if ca == nil {
					c.expected_type = saved_exp2
					return nil
				}
				if !coerce_expr(c, ca, elem_id_lit) {
					diag.add(c.diags, arg.pos, "aggregate literal element has type %s, expected %s", type_name(&c.program.types, ca.type), type_name(&c.program.types, elem_id_lit))
					c.expected_type = saved_exp2
					return nil
				}
				slot_lit := i
				if is_mat_lit && mat_lit_info.mat_cols > 0 {
					rr_lit := i / mat_lit_info.mat_cols
					cc_lit := i % mat_lit_info.mat_cols
					slot_lit = i if mat_lit_info.mat_row_major else cc_lit * mat_lit_info.mat_rows + rr_lit
				}
				if slot_lit >= 0 && slot_lit < len(out.args) {
					out.args[slot_lit] = ca
				}
			}
			c.expected_type = saved_exp2
			return out
		}
		if struct_id != types.INVALID && types.kind_of(&c.program.types, struct_id) == .Bit_Set {
			out := new_expr(c)
			out.kind = .Set_Literal
			out.pos = e.pos
			out.type = struct_id
			if len(e.args) > 0 {
				out.args = make([]^checked.Expr, len(e.args))
			}
			saved_exp := c.expected_type
			c.expected_type = types.bitset_elem(&c.program.types, struct_id)
			for arg, i in e.args {
				ca := check_expr(c, arg, false)
				if ca == nil {
					c.expected_type = saved_exp
					return nil
				}
				out.args[i] = ca
			}
			c.expected_type = saved_exp
			return out
		}
		if struct_id != types.INVALID && types.is_distinct(&c.program.types, struct_id) && types.kind_of(&c.program.types, struct_id) == .Array {
			out := new_expr(c)
			out.kind = .Array_Literal
			out.pos = e.pos
			out.type = struct_id
			return out
		}
		if struct_id == types.ANY {
			out := new_expr(c)
			out.kind = .Struct_Literal
			out.pos = e.pos
			out.type = types.ANY
			data_any: ^checked.Expr = nil
			id_any: ^checked.Expr = nil
			for arg, i in e.args {
				field_name_any := ""
				if i < len(e.arg_names) && e.arg_names[i] != "" {
					field_name_any = e.arg_names[i]
				} else if i == 0 {
					field_name_any = "data"
				} else if i == 1 {
					field_name_any = "id"
				}
				want_any: types.ID = types.INVALID
				if field_name_any == "data" {
					want_any = types.RAWPTR
				} else if field_name_any == "id" {
					want_any = types.TYPEID
				} else {
					diag.add(c.diags, arg.pos, "'any' has no field '%s'", field_name_any)
					return nil
				}
				convert_brace_literal(c, arg, want_any)
				saved_exp_any := c.expected_type
				c.expected_type = want_any
				ca_any := check_expr(c, arg, false)
				c.expected_type = saved_exp_any
				if ca_any == nil {
					return nil
				}
				if !coerce_expr(c, ca_any, want_any) {
					diag.add(c.diags, arg.pos, "'any' field '%s' has type %s, expected %s", field_name_any, type_name(&c.program.types, ca_any.type), type_name(&c.program.types, want_any))
					return nil
				}
				if field_name_any == "data" { data_any = ca_any } else { id_any = ca_any }
			}
			if len(e.args) > 0 {
				out.args = make([]^checked.Expr, 2)
				out.args[0] = data_any
				out.args[1] = id_any
			}
			return out
		}
		if struct_id == types.INVALID || types.kind_of(&c.program.types, struct_id) != .Struct || types.is_enum(&c.program.types, struct_id) {
diag.add(c.diags, e.pos, "unknown struct type '%s'", e.name)
			return nil
		}
		data := types.struct_data(&c.program.types, struct_id)
		keyed := false
		for key in e.arg_names {
			if key != "" {
				keyed = true
				break
			}
		}
		out := new_expr(c)
		out.kind = .Struct_Literal
		out.pos = e.pos
		out.type = struct_id
		if len(e.args) == 0 {
			return out
		}
		if keyed {
			keyed_out, keyed_ok := struct_literal_keyed_rec(c, struct_id, e.args, e.arg_names, e.pos)
			if !keyed_ok {
				return nil
			}
			return keyed_out
		}
		if len(e.args) != len(data.fields) && len(e.args) != 0 {
diag.add(c.diags, e.pos, "struct '%s' expects %d field(s), got %d", e.name, len(data.fields), len(e.args))
			return nil
		}
		if len(e.args) > 0 {
			out.args = make([]^checked.Expr, len(e.args))
		}
		for arg, i in e.args {
			want := data.fields[i].type
			convert_brace_literal(c, arg, want)
			saved_exp_sl2 := c.expected_type
			c.expected_type = want
			ca := check_expr(c, arg, false)
			c.expected_type = saved_exp_sl2
			if ca == nil {
				return nil
			}
			if !coerce_expr(c, ca, want) {
				diag.add(c.diags, arg.pos, "field %d of struct '%s' has type %s, got %s", i + 1, e.name, type_name(&c.program.types, want), type_name(&c.program.types, ca.type))
				return nil
			}
			out.args[i] = ca
		}
		return out

	case .Array_Literal:
		// Const declarations (and other speculative parses) tag every
		// `Type{...}` literal as Array_Literal. Named struct/map/bit_set/
		// union types must go through Struct_Literal handling instead;
		// const-eval already does this conversion, check must too.
		{
			convert_kind: types.ID = types.INVALID
			if e.type_expr != nil {
				scratch_al: diag.List
				if tid_al, tid_al_ok := resolve_type_expr(&c.program.types, e.type_expr, &scratch_al, "array type"); tid_al_ok {
					convert_kind = tid_al
				}
				diag.destroy(&scratch_al)
			} else if c.expected_type != types.INVALID {
				// A brace literal whose name already resolves to an array-like
				// type is an array-style literal; the expected type must not
				// turn it into a struct literal.
				named_arr_al := false
				if e.name != "" {
					if nid_al0 := types.find_named(&c.program.types, e.name); nid_al0 != types.INVALID {
						nk0_al := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, nid_al0))
						if nk0_al == .Array || nk0_al == .Slice || nk0_al == .Dynamic || nk0_al == .Simd || nk0_al == .Matrix || nk0_al == .Soa {
							named_arr_al = true
						}
					}
				}
				if !named_arr_al {
					ek_al := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, c.expected_type))
					if ek_al == .Struct || ek_al == .Map || ek_al == .Bit_Set || ek_al == .Union {
						convert_kind = c.expected_type
					}
				}
			}
			if convert_kind != types.INVALID {
				ck_al := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, convert_kind))
				if ck_al == .Struct || ck_al == .Map || ck_al == .Bit_Set || ck_al == .Union {
					copy_al := new(ast.Expr)
					copy_al^ = e^
					copy_al.kind = .Struct_Literal
					if copy_al.arg_names == nil && e.key_exprs != nil {
						names_al := make([]string, len(e.args))
						for kv_al, ki_al in e.key_exprs {
							if ki_al < len(names_al) && kv_al != nil && (kv_al.kind == .Ident || kv_al.kind == .Implicit_Selector) {
								names_al[ki_al] = kv_al.name
							}
						}
						copy_al.arg_names = names_al
					}
					saved_exp_al := c.expected_type
					out_al := check_expr_impl(c, copy_al, allow_i64_min_magnitude, allow_multi)
					c.expected_type = saved_exp_al
					return out_al
				}
			}
		}
		has_symbolic_keys := false
		for k in e.key_exprs {
			if k != nil {
				has_symbolic_keys = true
				break
			}
		}
		if has_symbolic_keys {
			expected_arr_id2: types.ID = types.INVALID
			elem_id2: types.ID = types.INVALID
			if e.type_expr != nil {
				if e.type_expr.kind == .Simd || (e.type_expr.kind == .Array && e.type_expr.array_len_name == "?") {
					elem_res2, elem_ok2 := resolve_type_expr(&c.program.types, e.type_expr.elem, c.diags, "array element type")
					if !elem_ok2 {
						return nil
					}
					elem_id2 = elem_res2
				} else {
					arr_res2, arr_ok2 := resolve_type_expr(&c.program.types, e.type_expr, c.diags, "array type")
					if !arr_ok2 {
						return nil
					}
					exp_base2 := strip_distinct_id(&c.program.types, arr_res2)
					if types.kind_of(&c.program.types, exp_base2) == .Array || types.kind_of(&c.program.types, exp_base2) == .Simd {
						expected_arr_id2 = arr_res2
						elem_id2 = types.elem_of(&c.program.types, exp_base2)
					}
				}
			} else if c.expected_type != types.INVALID {
				exp_base2 := strip_distinct_id(&c.program.types, c.expected_type)
				if types.kind_of(&c.program.types, exp_base2) == .Array || types.kind_of(&c.program.types, exp_base2) == .Simd {
					expected_arr_id2 = c.expected_type
					elem_id2 = types.elem_of(&c.program.types, exp_base2)
				}
			}
			if elem_id2 == types.INVALID {
				diag.add(c.diags, e.pos, "keyed array literal requires a known array type")
				return nil
			}
			los := make([dynamic]int, 0, len(e.args))
			defer delete(los)
			his := make([dynamic]int, 0, len(e.args))
			defer delete(his)
			key_enum_t: types.ID = types.INVALID
			if expected_arr_id2 != types.INVALID {
				exp_base_ke := strip_distinct_id(&c.program.types, expected_arr_id2)
				if types.kind_of(&c.program.types, exp_base_ke) == .Array || types.kind_of(&c.program.types, exp_base_ke) == .Simd {
					ke := types.info_of(&c.program.types, exp_base_ke).key_elem
					if ke != types.INVALID && types.is_enum(&c.program.types, ke) {
						key_enum_t = ke
					}
				}
			}
			if key_enum_t == types.INVALID && e.type_expr != nil && e.type_expr.array_len_name != "" {
				if ke2 := find_array_len_enum(&c.program.types, e.type_expr.array_len_name); ke2 != types.INVALID {
					key_enum_t = ke2
				}
			}
			key_min_off: i64 = 0
			if key_enum_t != types.INVALID {
				key_min_off = types.info_of(&c.program.types, key_enum_t).enum_min_value
			}
			sym_pos := 0
			sym_ok := true
			for kexpr, ki in e.key_exprs {
				_ = ki
				if kexpr == nil {
					append(&los, sym_pos)
					append(&his, sym_pos + 1)
					sym_pos += 1
					continue
				}
				if kexpr.kind == .Range_Expr {
					saved_exp_k := c.const_env.expected_type
					if key_enum_t != types.INVALID { c.const_env.expected_type = key_enum_t }
					lo_cv, lo_cok := const_eval_expr(c.const_env, kexpr.left, false)
					hi_cv, hi_cok := const_eval_expr(c.const_env, kexpr.right, false)
					c.const_env.expected_type = saved_exp_k
					if !lo_cok || !hi_cok {
						sym_ok = false
						break
					}
					lo_v := int(i64(lo_cv.int_value) - key_min_off)
					hi_v := int(i64(hi_cv.int_value) - key_min_off)
					if kexpr.assert_ok {
						hi_v += 1
					}
					append(&los, lo_v)
					append(&his, hi_v)
					sym_pos = hi_v
				} else {
					saved_exp_k2 := c.const_env.expected_type
					if key_enum_t != types.INVALID { c.const_env.expected_type = key_enum_t }
					kv, kv_ok := const_eval_expr(c.const_env, kexpr, false)
					c.const_env.expected_type = saved_exp_k2
					if !kv_ok {
						sym_ok = false
						break
					}
					idx_v := int(i64(kv.int_value) - key_min_off)
					append(&los, idx_v)
					append(&his, idx_v + 1)
					sym_pos = idx_v + 1
				}
			}
			if !sym_ok {
				return nil
			}
			sym_n := sym_pos
			declared_n := -1
			if expected_arr_id2 != types.INVALID {
				dn := types.info_of(&c.program.types, strip_distinct_id(&c.program.types, expected_arr_id2)).array_len
				declared_n = dn
				sym_n = dn
			} else if e.type_expr != nil && e.type_expr.kind == .Array && e.type_expr.array_len_name != "?" {
				dn, dn_ok := resolve_array_len(&c.program.types, e.type_expr, c.diags)
				if !dn_ok {
					return nil
				}
				declared_n = dn
				sym_n = dn
			} else {
				for hi_v in his {
					if hi_v > sym_n {
						sym_n = hi_v
					}
				}
			}
			arr_id2 := expected_arr_id2 if expected_arr_id2 != types.INVALID else types.add_array(&c.program.types, elem_id2, sym_n)
			for li in los {
				if li < 0 {
					diag.add(c.diags, e.pos, "array literal index out of bounds")
					return nil
				}
			}
			for hi_v in his {
				if hi_v > sym_n {
					diag.add(c.diags, e.pos, "array literal index out of bounds")
					return nil
				}
			}
			_ = declared_n
			out2 := new_expr(c)
			out2.kind = .Array_Literal
			out2.pos = e.pos
			out2.type = arr_id2
			if sym_n > 0 {
				out2.args = make([]^checked.Expr, sym_n)
			}
			for arg, i in e.args {
				if arg == nil {
					continue
				}
				convert_brace_literal(c, arg, elem_id2)
				saved_exp_al := c.expected_type
				c.expected_type = elem_id2
				ca := check_expr(c, arg, false)
				c.expected_type = saved_exp_al
				if ca == nil {
					return nil
				}
				if !coerce_expr(c, ca, elem_id2) {
					diag.add(c.diags, arg.pos, "array element %d has type %s, expected %s", i + 1, type_name(&c.program.types, ca.type), type_name(&c.program.types, elem_id2))
					return nil
				}
				for slot := los[i]; slot < his[i]; slot += 1 {
					out2.args[slot] = ca
				}
			}
			return out2
		}
		arr_id: types.ID = types.INVALID
		arr_ok := true
		if e.type_expr == nil && e.name != "" {
			if nid_al := types.find_named(&c.program.types, e.name); nid_al != types.INVALID {
				nk_al := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, nid_al))
				if nk_al == .Array || nk_al == .Simd || nk_al == .Slice || nk_al == .Matrix || nk_al == .Dynamic || nk_al == .Soa {
					arr_id = nid_al
				}
			}
		}
		if arr_id != types.INVALID {
			// Named literal type resolved from the brace name.
		} else if e.type_expr == nil && c.expected_type != types.INVALID && (types.kind_of(&c.program.types, c.expected_type) == .Array || types.kind_of(&c.program.types, c.expected_type) == .Simd || types.kind_of(&c.program.types, c.expected_type) == .Slice || types.kind_of(&c.program.types, c.expected_type) == .Matrix || types.kind_of(&c.program.types, c.expected_type) == .Dynamic || types.kind_of(&c.program.types, c.expected_type) == .Soa) {
			if types.kind_of(&c.program.types, c.expected_type) == .Array && types.info_of(&c.program.types, c.expected_type).array_len == 0 {
				arr_id = types.add_array(&c.program.types, types.elem_of(&c.program.types, c.expected_type), len(e.args))
			} else {
				arr_id = c.expected_type
			}
		} else if e.type_expr != nil && e.type_expr.array_len_name == "?" {
			elem_id, elem_ok := resolve_type_expr(&c.program.types, e.type_expr.elem, c.diags, "array element type")
			if !elem_ok {
				return nil
			}
			arr_id = types.add_array(&c.program.types, elem_id, len(e.args))
		} else {
			arr_id, arr_ok = resolve_type_expr(&c.program.types, e.type_expr, c.diags, "array type")
			if !arr_ok {
				return nil
			}
		}
		arr_id_base := strip_distinct_id(&c.program.types, arr_id)
		if types.kind_of(&c.program.types, arr_id_base) == .Dynamic && types.info_of(&c.program.types, arr_id_base).is_fixed_cap {
			fixed_elem := types.elem_of(&c.program.types, arr_id_base)
			fixed_out := new_expr(c)
			fixed_out.kind = .Array_Literal
			fixed_out.pos = e.pos
			fixed_out.type = arr_id
			if len(e.args) > 0 {
				fixed_out.args = make([]^checked.Expr, len(e.args))
			}
			for farg, fi2 in e.args {
				if farg == nil { continue }
				convert_brace_literal(c, farg, fixed_elem)
				saved_exp_fl := c.expected_type
				c.expected_type = fixed_elem
				fca := check_expr(c, farg, false)
				c.expected_type = saved_exp_fl
				if fca == nil {
					return nil
				}
				if !coerce_expr(c, fca, fixed_elem) {
					diag.add(c.diags, farg.pos, "fixed capacity dynamic literal element %d has type %s, expected %s", fi2 + 1, type_name(&c.program.types, fca.type), type_name(&c.program.types, fixed_elem))
					return nil
				}
				fixed_out.args[fi2] = fca
			}
			if len(e.args) > types.info_of(&c.program.types, arr_id_base).array_len {
				diag.add(c.diags, e.pos, "fixed capacity dynamic array literal exceeds capacity %d", types.info_of(&c.program.types, arr_id_base).array_len)
				return nil
			}
			return fixed_out
		}
		if types.kind_of(&c.program.types, arr_id_base) == .Dynamic {
			if len(e.args) == 0 {
				dyn_zero := new_expr(c)
				dyn_zero.pos = e.pos
				fill_zero_value_expr(c, dyn_zero, arr_id)
				return dyn_zero
			}
			if !e.dyn_literal_ok {
				diag.add(c.diags, e.pos, "Compound literals of dynamic types are disabled by default")
				return nil
			}
			dyn_elem := types.elem_of(&c.program.types, arr_id_base)
			dyn_out := new_expr(c)
			dyn_out.kind = .Dynamic_Literal
			dyn_out.pos = e.pos
			dyn_out.type = arr_id
			dyn_out.args = make([]^checked.Expr, len(e.args))
			for darg, di in e.args {
				if darg == nil { continue }
				convert_brace_literal(c, darg, dyn_elem)
				saved_exp_dl := c.expected_type
				c.expected_type = dyn_elem
				dca := check_expr(c, darg, false)
				c.expected_type = saved_exp_dl
				if dca == nil {
					return nil
				}
				if !coerce_expr(c, dca, dyn_elem) {
					diag.add(c.diags, darg.pos, "dynamic literal element %d has type %s, expected %s", di + 1, type_name(&c.program.types, dca.type), type_name(&c.program.types, dyn_elem))
					return nil
				}
				dyn_out.args[di] = dca
			}
			return dyn_out
		}
		is_slice_lit := types.kind_of(&c.program.types, arr_id_base) == .Slice
		slice_lit_type: types.ID = types.INVALID
		if is_slice_lit {
			slice_lit_type = arr_id if types.kind_of(&c.program.types, arr_id) == .Slice else types.INVALID
			arr_id = types.add_array(&c.program.types, types.elem_of(&c.program.types, arr_id_base), len(e.args))
		}
		if types.kind_of(&c.program.types, arr_id) != .Array && types.kind_of(&c.program.types, arr_id) != .Simd && types.kind_of(&c.program.types, arr_id) != .Matrix && types.kind_of(&c.program.types, arr_id) != .Soa {
			diag.add(c.diags, e.pos, "array literal requires an array type, got %s", type_name(&c.program.types, arr_id))
			return nil
		}
		lit_base := strip_distinct_id(&c.program.types, arr_id)
		info := types.info_of(&c.program.types, lit_base)
		elem_type := info.elem
		n := info.array_len
		if len(e.args) > n || (len(e.args) < n && e.arg_names == nil && len(e.args) > 0 && types.kind_of(&c.program.types, lit_base) != .Soa) {
						diag.add(c.diags, e.pos, "array literal for %s expects %d element(s), got %d", info.name, n, len(e.args))
			return nil
		}
		out := new_expr(c)
		out.kind = .Array_Literal
		out.pos = e.pos
		out.type = arr_id
		if n > 0 {
			out.args = make([]^checked.Expr, n)
		}
		for arg, i in e.args {
			if arg == nil {
				continue
			}
			convert_brace_literal(c, arg, elem_type)
			saved_exp_al2 := c.expected_type
			c.expected_type = elem_type
			ca := check_expr(c, arg, false)
			c.expected_type = saved_exp_al2
			if ca == nil {
				return nil
			}
			if !coerce_expr(c, ca, elem_type) {
				diag.add(c.diags, arg.pos, "array element %d has type %s, expected %s", i + 1, type_name(&c.program.types, ca.type), type_name(&c.program.types, elem_type))
				return nil
			}
			slot_al := i
			if types.kind_of(&c.program.types, lit_base) == .Matrix && info.mat_cols > 0 {
				slot_al = i if info.mat_row_major else (i % info.mat_cols) * info.mat_rows + i / info.mat_cols
			}
			out.args[slot_al] = ca
		}
		if is_slice_lit {
			wrapped := new_expr(c)
			wrapped.kind = .Conversion
			wrapped.type = slice_lit_type if slice_lit_type != types.INVALID else types.add_slice(&c.program.types, elem_type)
			wrapped.pos = e.pos
			wrapped.left = out
			return wrapped
		}
		return out

	case .Or_Return, .Or_Break, .Or_Continue:
		if e.kind != .Or_Return && e.name != "" {
			if e.kind == .Or_Break && !find_label_in(c.break_labels, e.name) {
				diag.add(c.diags, e.pos, "unknown loop label '%s'", e.name)
				return nil
			}
			if e.kind == .Or_Continue && !find_label_in(c.loop_labels, e.name) {
				diag.add(c.diags, e.pos, "unknown loop label '%s'", e.name)
				return nil
			}
		}
		left := check_expr_impl(c, e.left, false, true)
		if left == nil {
			return nil
		}
		is_map_index_or := left.kind == .Index && left.left != nil && types.kind_of(&c.program.types, left.left.type) == .Map
		if is_map_index_or {
			// fall through to multi-return handling below
		} else if left.kind != .Call && left.kind != .Make && left.kind != .New_Alloc && left.kind != .Overflow_Op && left.kind != .Type_Assert && left.kind != .Free && left.kind != .Append && !(left.kind == .Atomic && left.or_index == 6) {
			if left.type == types.BOOL || is_b8_type(&c.program.types, left.type) {
				if e.kind == .Or_Break && c.break_depth == 0 {
					diag.add(c.diags, e.pos, "'or_break' is only allowed inside a loop or switch")
					return nil
				}
				if e.kind == .Or_Continue && c.loop_depth == 0 {
					diag.add(c.diags, e.pos, "'or_continue' is only allowed inside a loop")
					return nil
				}
				err_index_b := -1
				if e.kind == .Or_Return {
					for ret_b, i_b in c.procedure.returns {
						if ret_b.type == types.BOOL || is_b8_type(&c.program.types, ret_b.type) {
							err_index_b = i_b
						}
					}
					if err_index_b < 0 {
						diag.add(c.diags, e.pos, "'or_return' on a bool requires the enclosing procedure to return a bool")
						return nil
					}
				}
				out_b := new_expr(c)
				out_b.kind = .Or_Return if e.kind == .Or_Return else (.Or_Break if e.kind == .Or_Break else .Or_Continue)
				out_b.pos = e.pos
				out_b.left = left
				out_b.label = e.name
				out_b.type = types.VOID
				out_b.or_index = err_index_b
				return out_b
			}
			if e.kind == .Or_Return {
				err_index_v := -1
				for ret_v, i_v in c.procedure.returns {
					if ret_v.type == left.type {
						err_index_v = i_v
					} else if types.kind_of(&c.program.types, ret_v.type) == .Union {
						for variant_v in types.union_data(&c.program.types, ret_v.type).variants {
							if variant_v == left.type { err_index_v = i_v }
						}
					}
				}
				if err_index_v >= 0 {
					out_v := new_expr(c)
					out_v.kind = .Or_Return
					out_v.pos = e.pos
					out_v.left = left
					out_v.type = types.VOID
					out_v.or_index = err_index_v
					return out_v
				}
			}
			diag.add(c.diags, e.pos, "'%s' requires a procedure call", "or_return" if e.kind == .Or_Return else ("or_break" if e.kind == .Or_Break else "or_continue"))
			return nil
		}
		nret := call_return_count(c, left)
		err_type := call_return_type_at(c, left, nret - 1)
		if err_type == types.RAWPTR && (left.kind == .Make || left.kind == .New_Alloc) {
			if ae_or := types.find_by_suffix(&c.program.types, "$Allocator_Error"); ae_or != types.INVALID {
				err_type = ae_or
			}
		}
		value_type := types.VOID
		if nret > 1 {
			value_type = call_return_type_at(c, left, 0)
		}
		if types.is_float(&c.program.types, err_type) {
			diag.add(c.diags, e.pos, "'or_return' does not support float error values yet")
			return nil
		}
		if e.kind == .Or_Break && c.break_depth == 0 {
			diag.add(c.diags, e.pos, "'or_break' is only allowed inside a loop or switch")
			return nil
		}
		if e.kind == .Or_Continue && c.loop_depth == 0 {
			diag.add(c.diags, e.pos, "'or_continue' is only allowed inside a loop")
			return nil
		}
		err_index := -1
		if e.kind == .Or_Return {
			for ret, i in c.procedure.returns {
				if ret.type == err_type {
					err_index = i
				} else if types.kind_of(&c.program.types, ret.type) == .Union {
					for variant_or in types.union_data(&c.program.types, ret.type).variants {
						if variant_or == err_type {
							err_index = i
						}
					}
				}
			}
			if err_index < 0 {
diag.add(c.diags, e.pos, "'or_return' error type %s is not returned by the enclosing procedure", type_name(&c.program.types, err_type))
				return nil
			}
		}
		out := new_expr(c)
		out.kind = .Or_Return if e.kind == .Or_Return else (.Or_Break if e.kind == .Or_Break else .Or_Continue)
		out.pos = e.pos
		out.left = left
		out.label = e.name
		out.type = value_type
		out.or_index = err_index
		return out

	case .Or_Else:
		left := check_expr_impl(c, e.left, false, true)
		if left == nil {
			return nil
		}
		is_map_index_oe := left.kind == .Index && left.left != nil && types.kind_of(&c.program.types, left.left.type) == .Map
		if !is_map_index_oe && left.kind != .Call && left.kind != .Make && left.kind != .New_Alloc && left.kind != .Overflow_Op && left.kind != .Type_Assert && left.kind != .Append && !(left.kind == .Atomic && left.or_index == 6) {
			diag.add(c.diags, e.pos, "'or_else' requires a procedure call")
			return nil
		}
		nret := call_return_count(c, left)
		if nret < 2 {
			diag.add(c.diags, e.pos, "'or_else' requires a call returning a value and an ok/error result")
			return nil
		}
		err_type := call_return_type_at(c, left, nret - 1)
		if types.is_float(&c.program.types, err_type) {
			diag.add(c.diags, e.pos, "'or_else' does not support float ok/error values yet")
			return nil
		}
		value_type := call_return_type_at(c, left, 0)
		saved_exp_oe := c.expected_type
		c.expected_type = value_type
		fallback := check_expr(c, e.right, false)
		c.expected_type = saved_exp_oe
		if fallback == nil {
			return nil
		}
		if len(fallback.args) == 0 && (fallback.kind == .Array_Literal || fallback.kind == .Set_Literal || fallback.kind == .Struct_Literal) && types.is_integer(&c.program.types, value_type) {
			zero_fb := new_expr(c)
			zero_fb.kind = .Int_Literal
			zero_fb.pos = e.pos
			zero_fb.type = value_type
			zero_fb.int_value = 0
			fallback = zero_fb
		}
		if fallback.kind != .Panic && !coerce_expr(c, fallback, value_type) {
diag.add(c.diags, e.pos, "'or_else' fallback has type %s, expected %s", type_name(&c.program.types, fallback.type), type_name(&c.program.types, value_type))
			return nil
		}
		out := new_expr(c)
		out.kind = .Or_Else
		out.pos = e.pos
		out.left = left
		out.right = fallback
		out.type = value_type
		return out

	case .Type_Assert:
		if e.type_switch {
			diag.add(c.diags, e.pos, "'(type)' assertions are only supported as switch tags")
			return nil
		}
		base := check_expr(c, e.left, false)
		if base == nil {
			return nil
		}
		if base.type != types.ANY && types.kind_of(&c.program.types, base.type) != .Union {
			if types.kind_of(&c.program.types, base.type) == .Pointer {
				pointee_ta := types.elem_of(&c.program.types, base.type)
				for types.is_distinct(&c.program.types, pointee_ta) {
					pointee_ta = types.elem_of(&c.program.types, pointee_ta)
				}
				if pointee_ta == types.ANY || types.kind_of(&c.program.types, pointee_ta) == .Union {
					deref_ta := new_expr(c)
					deref_ta.kind = .Deref
					deref_ta.pos = base.pos
					deref_ta.left = base
					deref_ta.type = pointee_ta
					base = deref_ta
				}
			}
		}
		if base.type != types.ANY && types.kind_of(&c.program.types, base.type) != .Union {
			diag.add(c.diags, e.pos, "type assertion requires an 'any' or union value, got %s", type_name(&c.program.types, base.type))
			return nil
		}
		target: types.ID = types.INVALID
		target_ok := false
		if e.type_expr == nil {
			if types.kind_of(&c.program.types, base.type) == .Union && c.expected_type != types.INVALID {
				exp_ta := c.expected_type
				for types.is_distinct(&c.program.types, exp_ta) {
					exp_ta = types.elem_of(&c.program.types, exp_ta)
				}
				for v_opt2 in types.union_data(&c.program.types, base.type).variants {
					v_opt2_base := v_opt2
					for types.is_distinct(&c.program.types, v_opt2_base) {
						v_opt2_base = types.elem_of(&c.program.types, v_opt2_base)
					}
					if v_opt2 == c.expected_type || v_opt2_base == exp_ta {
						target = v_opt2
						target_ok = true
						break
					}
				}
			}
			if types.kind_of(&c.program.types, base.type) == .Union && !target_ok {
				for v_opt in types.union_data(&c.program.types, base.type).variants {
					if v_opt != types.VOID && v_opt != types.INVALID {
						if target == types.INVALID {
							target = v_opt
							target_ok = true
						} else if target != v_opt {
							target = types.INVALID
							target_ok = false
						}
					}
				}
			}
			if !target_ok {
				diag.add(c.diags, e.pos, "optional type assertion '.?' requires a union with a single non-nil variant")
				return nil
			}
		} else {
			target, target_ok = resolve_type_expr(&c.program.types, e.type_expr, c.diags, "type assertion")
		}
		if !target_ok {
			return nil
		}
		if types.kind_of(&c.program.types, base.type) == .Union {
			found_variant := false
			for v in types.union_data(&c.program.types, base.type).variants {
				if v == target {
					found_variant = true
					break
				}
			}
			if !found_variant {
				diag.add(c.diags, e.pos, "cannot type assert %s to %s: not a variant of the union", type_name(&c.program.types, base.type), type_name(&c.program.types, target))
				return nil
			}
		}
		out := new_expr(c)
		out.kind = .Type_Assert
		out.pos = e.pos
		out.left = base
		out.type = target
		out.or_index = 1 if allow_multi else 0
		return out

	case .Call:
		// Work on a copy: the AST is shared across generic instantiations, and
		// callee-name rewriting below mutates e.name/e.left. Mutating the
		// shared node would leak one instantiation's resolution into another.
		e_ast := e
		e_local := e_ast^
		e := &e_local
		c.pending_alias_tidx = -1
		c.pending_alias_bounds = nil
		c.pending_alias_ints = nil
		if e.left == nil && e.name != "" && c.alias_templates != nil {
			li_al := scopes_lookup(&c.scopes, e.name)
			if li_al < 0 {
				li_al = scopes_lookup(&c.scopes, call_base_name(e.name))
			}
			if li_al < 0 {
				bn_al := call_base_name(e.name)
				if len(bn_al) > 15 && bn_al[:15] == "__odinc_nested_" {
					ci_al2 := 15
					for ci_al2 < len(bn_al) && bn_al[ci_al2] >= '0' && bn_al[ci_al2] <= '9' {
						ci_al2 += 1
					}
					if ci_al2 < len(bn_al) && bn_al[ci_al2] == '_' {
						li_al = scopes_lookup(&c.scopes, bn_al[ci_al2+1:])
					}
				}
			}
			if li_al >= 0 {
				if al_rec, al_ok := c.alias_templates[li_al]; al_ok {
					c.pending_alias_tidx = al_rec.tidx
					c.pending_alias_bounds = al_rec.bounds
					c.pending_alias_ints = al_rec.int_bounds
					e.name = c.templates^[al_rec.tidx].decl.name
				}
			}
		}
		if e.left != nil && e.left.kind == .Ident && c.const_env != nil && !callee_name_is_substed(c, e.left.name) {
			decl_al: ^ast.Const_Decl = find_nested_override(c.const_env, e.left.name)
			if decl_al == nil {
				if ci_al := find_const(c.const_env, e.left.name); ci_al >= 0 {
					decl_al = c.const_env.entries[ci_al].decl
				}
			}
			if decl_al != nil && decl_al.expr != nil && decl_al.expr.kind == .Ident && is_builtin_name(decl_al.expr.name) {
				e.name = decl_al.expr.name
				e.left = nil
			}
		}
		bs_name0 := e.left.name if e.left != nil && e.left.kind == .Ident else e.name
		if (e.left != nil && e.left.kind == .Ident || e.name != "") && c.const_env != nil && !callee_name_is_substed(c, bs_name0) {
			ci_bs_name := bs_name0
			decl_bs: ^ast.Const_Decl = find_nested_override(c.const_env, ci_bs_name)
			if decl_bs == nil {
				if ci_bs := find_const(c.const_env, ci_bs_name); ci_bs >= 0 {
					decl_bs = c.const_env.entries[ci_bs].decl
				}
			}
			if decl_bs != nil {
				if decl_bs.expr != nil && decl_bs.expr.kind == .Ident {
					if c.proc_groups != nil {
						for &g_bs in c.proc_groups^ {
							if g_bs.name == decl_bs.expr.name || same_pkg_base_name(g_bs.name, decl_bs.expr.name) {
								e.name = g_bs.name
								e.left = nil
								break
							}
						}
					}
					if e.left != nil || e.name == ci_bs_name {
						cur_bs := decl_bs.expr.name
						for hop_bs in 0 ..< 4 {
							if find_generic_template(c, cur_bs) >= 0 || find_proc(c.program, cur_bs) >= 0 || is_builtin_name(cur_bs) {
								e.name = cur_bs
								e.left = nil
								break
							}
							if c.proc_groups != nil {
								matched_grp_bs := false
								for &g2_bs in c.proc_groups^ {
									if g2_bs.name == cur_bs || same_pkg_base_name(g2_bs.name, cur_bs) {
										e.name = g2_bs.name
										e.left = nil
										matched_grp_bs = true
										break
									}
								}
								if matched_grp_bs { break }
							}
							d2_bs := find_nested_override(c.const_env, cur_bs)
							if d2_bs == nil {
								ci2_bs := find_const(c.const_env, cur_bs)
								if ci2_bs < 0 { break }
								d2_bs = c.const_env.entries[ci2_bs].decl
							}
							if d2_bs.expr == nil || d2_bs.expr.kind != .Ident { break }
							cur_bs = d2_bs.expr.name
						}
					}
				}
			}
		}
		if e.left != nil && e.left.kind == .Ident && find_proc(c.program, e.left.name) >= 0 {
			e.name = e.left.name
			e.left = nil
		} else if e.left != nil && e.left.kind == .Ident && c.proc_groups != nil {
			for &g in c.proc_groups^ {
				if g.name == e.left.name {
					e.name = e.left.name
					e.left = nil
					break
				}
			}
		}
		if e.left == nil && e.name != "" && c.proc_aliases != nil {
			if li_pa := scopes_lookup(&c.scopes, e.name); li_pa >= 0 {
				if pi_pa, pa_ok := c.proc_aliases[li_pa]; pa_ok && pi_pa >= 0 && pi_pa < len(c.program.procs) {
					e_pa := new(ast.Expr)
					e_pa^ = e^
					e_pa.name = c.program.procs[pi_pa].name
					e_pa.left = nil
					e = e_pa
				}
			}
		}
		if e.left != nil && e.left.kind == .Ident {
			is_intrinsic_left := false
			switch call_base_name(e.left.name) {
			case "make", "make_slice", "new", "transmute", "size_of", "align_of", "offset_of", "typeid_of", "syscall", "raw_data", "mem_copy", "mem_zero", "mem_move", "mem_compare", "type_info_of", "type_info_base", "type_base_info", "__type_info_of":
				is_intrinsic_left = true
			}
			if is_builtin_name(e.left.name) {
				is_intrinsic_left = true
			}
			if find_generic_template(c, e.left.name) >= 0 || (is_intrinsic_left && scopes_lookup(&c.scopes, e.left.name) < 0) {
				e.name = e.left.name
				e.left = nil
			}
		}
		if e.left != nil && e.left.kind == .Ident {
			e.name = e.left.name
			e.left = nil
		}
		if e.left != nil {
			callee_expr := check_expr(c, e.left, false)
			if callee_expr == nil {
				return nil
			}
			return check_indirect_call(c, e, callee_expr, allow_multi)
		}
		if scopes_lookup(&c.scopes, e.name) >= 0 {
			li := scopes_lookup(&c.scopes, e.name)
			callee_expr := new_expr(c)
			callee_expr.pos = e.pos
			callee_expr.type = c.procedure.locals[li].type
			if c.procedure.locals[li].is_static {
				callee_expr.kind = .Global
				callee_expr.global = c.procedure.static_globals[li]
			} else {
				callee_expr.kind = .Local
				callee_expr.local = li
			}
			return check_indirect_call(c, e, callee_expr, allow_multi)
		}
		if find_proc(c.program, e.name) < 0 {
			if gi := find_global(c.program, e.name); gi >= 0 {
				callee_expr := new_expr(c)
				callee_expr.kind = .Global
				callee_expr.pos = e.pos
				callee_expr.global = gi
				callee_expr.type = c.program.globals[gi].type
				return check_indirect_call(c, e, callee_expr, allow_multi)
			}
		}
		if is_builtin_name(e.name) {
			bn_br := call_base_name(e.name)
			if bn_br == "resize" || bn_br == "shrink" || bn_br == "reserve" {
				rp_br := runtime_name_prefix(c)
				if rp_br != "" {
					if c.proc_groups != nil {
						for &g_br in c.proc_groups^ {
							if len(g_br.name) > len(rp_br) && g_br.name[:len(rp_br)] == rp_br && same_base_name(g_br.name, bn_br) {
								e.name = g_br.name
								break
							}
						}
					}
					if is_builtin_name(e.name) && c.templates != nil {
						for t_br in c.templates^ {
							tdn_br := t_br.decl.name
							if len(tdn_br) > len(rp_br) && tdn_br[:len(rp_br)] == rp_br && same_base_name(tdn_br, bn_br) {
								e.name = tdn_br
								break
							}
						}
					}
				}
			}
		}
		call_cb := call_base_name(e.name)
		call_has_dollar := has_dollar_name(e.name)
		call_is_builtin := is_builtin_name(e.name)
		user_named_callee := false
		caller_imported_plain := c.procedure != nil && proc_name_is_imported(c.procedure.name) && is_plain_core_intrinsic_name(e.name)
		if e.left == nil && !call_is_builtin && !caller_imported_plain {
			if pi_un := find_proc(c.program, e.name); pi_un >= 0 {
				if !c.program.procs[pi_un].is_builtin_wrapper { user_named_callee = true }
			} else if ti_un := find_generic_template(c, e.name); ti_un >= 0 {
				if !c.templates^[ti_un].decl.is_builtin_wrapper { user_named_callee = true }
			} else {
				gi_un := -1
				if c.group_by_name != nil {
					if idx_un, ok_un := c.group_by_name[e.name]; ok_un { gi_un = idx_un }
				} else if c.proc_groups != nil {
					for &g_un, g_un_i in c.proc_groups^ {
						if g_un.name == e.name { gi_un = g_un_i; break }
					}
				}
				if gi_un >= 0 {
					if !c.proc_groups^[gi_un].is_builtin_wrapper { user_named_callee = true }
				} else if count_procs_named(c.program, e.name) > 0 {
					user_named_callee = true
				}
			}
		}
		handled_intrinsic := e.left == nil && !user_named_callee && (call_cb == "append" || call_cb == "pop" || call_cb == "pop_safe" || call_cb == "clear" || call_cb == "len" || call_cb == "cap" || call_cb == "make" || call_cb == "make_slice" || call_cb == "new" || call_cb == "delete" || call_cb == "free")
		callee_index := -1
		generic_resolved := false
		spread_member_fixed := false
		// A spread call to a proc group selects the unique variadic member
		// (with no fixed parameters) whose element type matches the spread.
		if e.left == nil {
			spread_sel := -1
			for a_ss, ai_ss in e.args {
				if a_ss.kind == .Spread {
					spread_sel = ai_ss
					break
				}
			}
			if spread_sel >= 0 && len(e.args) == 1 {
				if gi_ss := find_proc_group_index(c, e.name, call_has_dollar); gi_ss >= 0 {
					saved_ss := len(c.diags.items)
					inner_ss := check_expr(c, e.args[spread_sel].left, false)
					if inner_ss != nil {
						ik_ss := types.kind_of(&c.program.types, inner_ss.type)
						if ik_ss == .Slice || ik_ss == .Dynamic || ik_ss == .Array {
							elem_ss := types.elem_of(&c.program.types, inner_ss.type)
							match_ss := -1
							count_ss := 0
							for m_ss in c.proc_groups^[gi_ss].members {
								if m_ss < 0 { continue }
								cp_ss := &c.program.procs[m_ss]
								if cp_ss.variadic_index == 0 && cp_ss.variadic_elem == elem_ss {
									match_ss = m_ss
									count_ss += 1
								}
							}
							if count_ss == 1 {
								callee_index = match_ss
								spread_member_fixed = true
							}
						}
					}
					resize(&c.diags.items, saved_ss)
				}
			}
		}
		has_group_templates := false
		if gidx_gt := find_proc_group_index(c, e.name, call_has_dollar); gidx_gt >= 0 {
			for gm in c.proc_groups^[gidx_gt].members {
				if gm < 0 {
					has_group_templates = true
				}
			}
		}
		if e.left == nil && callee_index < 0 && !call_is_builtin && !handled_intrinsic && (find_generic_template(c, e.name) >= 0 || has_group_templates || (find_proc(c.program, e.name) < 0 && has_runtime_template_base(c, e.name))) {
			// Try each same-name template (or proc-group template member); first successful inference wins.
			best_tidx := -1
			best_bounds: []types.ID = nil
			best_int_bounds: []Int_Bound = nil
			best_string_bounds: []String_Bound = nil
			cand_tidxs := make([dynamic]int, 0, 4)
			defer delete(cand_tidxs)
			if call_has_dollar {
				if tidx_ex := find_generic_template(c, e.name); tidx_ex >= 0 {
					append(&cand_tidxs, tidx_ex)
				}
			} else {
				rp_cd := runtime_name_prefix(c)
				for tidx2 in 0 ..< len(c.templates^) {
					tdn := c.templates^[tidx2].decl.name
					if tdn == e.name || (rp_cd != "" && len(tdn) > len(rp_cd) && tdn[:len(rp_cd)] == rp_cd && same_base_name(tdn, e.name)) || (c.templates^[tidx2].decl.is_builtin_wrapper && same_base_name(tdn, e.name)) {
						append(&cand_tidxs, tidx2)
					}
				}
			}
			if gidx_cd := find_proc_group_index(c, e.name, call_has_dollar); gidx_cd >= 0 {
				for gm in c.proc_groups^[gidx_cd].members {
					if gm < 0 {
						append(&cand_tidxs, -gm - 1)
					}
				}
			}
			// Proc-group calls: if a plain (non-template) member matches every
			// argument exactly, prefer it over generic template members
			// (whose where-clauses we do not evaluate). Skip the generic
			// trial; the concrete overload scoring below picks the member.
			if has_group_templates {
				if gidx_ex := find_proc_group_index(c, e.name, call_has_dollar); gidx_ex >= 0 {
					gmembers_ex := c.proc_groups^[gidx_ex].members
					has_plain_ex := false
					for gm_ex in gmembers_ex { if gm_ex >= 0 { has_plain_ex = true } }
					if has_plain_ex {
						saved_nd_ex := len(c.diags.items)
						probe_args_ex := make([]^checked.Expr, len(e.args))
						probe_ok_ex := true
						for pa_ex, pai_ex in e.args {
							ca_ex := check_expr_impl(c, pa_ex, false, true)
							if ca_ex == nil { probe_ok_ex = false; break }
							probe_args_ex[pai_ex] = ca_ex
						}
						resize(&c.diags.items, saved_nd_ex)
						if probe_ok_ex {
							for gm_ex in gmembers_ex {
								if gm_ex < 0 { continue }
								cand_ex := &c.program.procs[gm_ex]
								fixed_ex := cand_ex.param_count
								if cand_ex.is_variadic {
									fixed_ex = cand_ex.variadic_index if cand_ex.variadic_index >= 0 else cand_ex.param_count - 1
								}
								arg_pidx_ex := make([]int, len(e.args))
								used_ex := make([]bool, cand_ex.param_count)
								map_ok_ex := true
								for ai_ex in 0 ..< len(e.args) {
									an_ex := ""
									if ai_ex < len(e.arg_names) { an_ex = e.arg_names[ai_ex] }
									arg_pidx_ex[ai_ex] = -1
									if an_ex != "" {
										found_ex := -1
										for pi_ex in 0 ..< fixed_ex {
											if pi_ex < len(cand_ex.locals) && named_param_matches(cand_ex.locals[pi_ex].name, an_ex) { found_ex = pi_ex; break }
										}
										if found_ex < 0 || used_ex[found_ex] { map_ok_ex = false; break }
										used_ex[found_ex] = true
										arg_pidx_ex[ai_ex] = found_ex
									} else {
										pi_ex := 0
										for pi_ex < fixed_ex && used_ex[pi_ex] { pi_ex += 1 }
										if pi_ex < fixed_ex { used_ex[pi_ex] = true; arg_pidx_ex[ai_ex] = pi_ex }
										else if cand_ex.is_variadic { arg_pidx_ex[ai_ex] = -2 }
										else { map_ok_ex = false; break }
									}
								}
								if map_ok_ex {
									for pi_ex in 0 ..< fixed_ex {
										if !used_ex[pi_ex] && !(pi_ex < len(cand_ex.defaults) && cand_ex.defaults[pi_ex] != nil) { map_ok_ex = false; break }
									}
								}
								exact_ex := map_ok_ex
								if exact_ex {
									for ai_ex in 0 ..< len(e.args) {
										pi_ex := arg_pidx_ex[ai_ex]
										if pi_ex < 0 { exact_ex = false; break }
										if arg_compat_score(c, probe_args_ex[ai_ex], cand_ex.locals[pi_ex].type) != 0 { exact_ex = false; break }
									}
								}
								delete(arg_pidx_ex)
								delete(used_ex)
								if exact_ex {
									resize(&cand_tidxs, 0)
									break
								}
							}
						}
						delete(probe_args_ex)
					}
				}
			}
			consumed_tid_args := make([dynamic]int, 0, 2)
			defer delete(consumed_tid_args)
			for mode_pass in 0 ..< 2 {
			explicit_typeid := mode_pass == 0
			for tidx in cand_tidxs {
				saved_nd_tidx := len(c.diags.items)
				tmpl := &c.templates^[tidx]
				decl_value_params := 0
				required_params := 0
				for dp in tmpl.decl.params {
					is_dollar_p := len(dp.name) > 0 && dp.name[0] == '$'
					counts_p := false
					if !is_dollar_p {
						counts_p = true
					} else if dp.type_expr != nil && dp.type_expr.kind == .Named {
						if tid2, tid2_ok := type_id_from_name(&c.program.types, dp.type_expr.name); tid2_ok && (types.is_integer(&c.program.types, tid2) || tid2 == types.BOOL) {
							counts_p = true
						} else if explicit_typeid && tid2_ok && tid2 == types.TYPEID {
							counts_p = true
						} else if explicit_typeid {
							counts_p = true
						}
					} else if explicit_typeid {
						counts_p = true
					}
					if counts_p {
						decl_value_params += 1
						if dp.default_expr == nil {
							required_params += 1
						}
					}
				}
				// A multi-return call arg spreads into several params
				// (#optional_ok/#optional_allocator_error calls count as one).
				eff_args_gs := len(e.args)
				for sa_gs in e.args {
					if sa_gs.kind == .Call {
						rc_gs := ast_multi_call_count(c, sa_gs)
						if rc_gs > 1 { eff_args_gs += rc_gs - 1 }
					}
				}
				if !tmpl.decl.variadic && (eff_args_gs < required_params || eff_args_gs > decl_value_params) {
					continue
				}
				if tmpl.decl.variadic {
					req_var := 0
					for dpv in tmpl.decl.params {
						if dpv.variadic { break }
						if dpv.default_expr == nil && !(len(dpv.name) > 0 && dpv.name[0] == '$') { req_var += 1 }
					}
					if len(e.args) < req_var {
						continue
					}
				}
				{
					has_spread_c := false
					for sa_c in e.args {
						if sa_c.kind == .Spread { has_spread_c = true }
					}
					if has_spread_c && !tmpl.decl.variadic {
						continue
					}
				}
				bounds := make([]types.ID, len(tmpl.poly_names))
				defer delete(bounds)
				for i in 0 ..< len(bounds) {
					bounds[i] = types.INVALID
				}
				if c.pending_alias_tidx == tidx && c.pending_alias_bounds != nil {
					for pb_i in 0 ..< len(bounds) {
						if pb_i < len(c.pending_alias_bounds) {
							bounds[pb_i] = c.pending_alias_bounds[pb_i]
						}
					}
				}
				checked_args := make([]^checked.Expr, len(e.args))
				// Expected types per argument (for implicit selectors etc.),
				// from concrete parameter types via the same assignment
				// simulation the inference loop uses.
				arg_expected_gt := make([]types.ID, len(e.args))
				defer delete(arg_expected_gt)
				for aei in 0 ..< len(arg_expected_gt) { arg_expected_gt[aei] = types.INVALID }
				{
					poa_gt := make([]int, len(e.args))
					defer delete(poa_gt)
					for pai_gt in 0 ..< len(poa_gt) { poa_gt[pai_gt] = -1 }
					naa_gt := make([]bool, len(tmpl.decl.params))
					defer delete(naa_gt)
					for ai_gt in 0 ..< len(e.args) {
						an_gt := ""
						if ai_gt < len(e.arg_names) { an_gt = e.arg_names[ai_gt] }
						if an_gt != "" {
							for param_gt, pi_gt in tmpl.decl.params {
								if named_param_matches(param_gt.name, an_gt) {
									poa_gt[ai_gt] = pi_gt
									naa_gt[pi_gt] = true
									break
								}
							}
						}
					}
					pos_gt := 0
					for param_gt2, pi_gt2 in tmpl.decl.params {
						if naa_gt[pi_gt2] { continue }
						consumes_gt := false
						if len(param_gt2.name) > 0 && param_gt2.name[0] == '$' {
							if explicit_typeid {
								consumes_gt = true
							} else if param_gt2.type_expr != nil && param_gt2.type_expr.kind == .Named {
								if tid_gt, tid_gt_ok := type_id_from_name(&c.program.types, param_gt2.type_expr.name); tid_gt_ok && (types.is_integer(&c.program.types, tid_gt) || types.is_enum(&c.program.types, tid_gt) || tid_gt == types.BOOL) {
									consumes_gt = true
								}
							}
						} else {
							consumes_gt = true
						}
						if !consumes_gt { continue }
						for pos_gt < len(e.args) && poa_gt[pos_gt] != -1 { pos_gt += 1 }
						if pos_gt < len(e.args) {
							an_pos_gt := ""
							if pos_gt < len(e.arg_names) { an_pos_gt = e.arg_names[pos_gt] }
							if an_pos_gt == "" {
								poa_gt[pos_gt] = pi_gt2
								pos_gt += 1
							}
						}
					}
					for ai_gt2 in 0 ..< len(e.args) {
						pi_e := poa_gt[ai_gt2]
						if pi_e < 0 || pi_e >= len(tmpl.decl.params) { continue }
						param_e := tmpl.decl.params[pi_e]
						if param_e.type_expr == nil && param_e.default_expr == nil { continue }
						is_conc_e := param_e.type_expr == nil || !type_expr_uses_poly(param_e.type_expr, tmpl.poly_names[:])
						if is_conc_e {
							if param_e.type_expr != nil {
								scratch_e: diag.List
								if rid_e, rid_e_ok := resolve_type_expr(&c.program.types, param_e.type_expr, &scratch_e, "parameter type"); rid_e_ok {
									arg_expected_gt[ai_gt2] = rid_e
								} else if strings.contains(e.name, "dial_poly") {
								}
								diag.destroy(&scratch_e)
							} else {
								def_ce_e := check_expr(c, param_e.default_expr, false)
								if def_ce_e != nil && def_ce_e.type != types.INVALID {
									arg_expected_gt[ai_gt2] = def_ce_e.type
								}
							}
						}
					}
				}
				args_ok := true
				for a, i in e.args {
					ca: ^checked.Expr = nil
					if a.kind == .Spread {
						inner_spread := check_expr(c, a.left, false)
						if inner_spread != nil {
							sp_node := new_expr(c)
							sp_node.kind = .Spread
							sp_node.pos = a.pos
							sp_node.left = inner_spread
							sp_node.type = inner_spread.type
							ca = sp_node
						}
					} else {
						if strings.contains(e.name, "bind") {
						}
						saved_exp_gt := c.expected_type
						if i < len(arg_expected_gt) { c.expected_type = arg_expected_gt[i] }
						if eff_args_gs > len(e.args) {
							ca = check_expr_impl(c, a, false, true)
						} else {
							ca = check_expr(c, a, false)
						}
						c.expected_type = saved_exp_gt
					}
					if ca == nil {
						args_ok = false
						break
					}
					checked_args[i] = ca
				}
				if !args_ok {
					resize(&c.diags.items, saved_nd_tidx)
					delete(checked_args)
					continue
				}
				has_spread_trial := eff_args_gs > len(e.args)
				exp_checked_trial: [dynamic]^checked.Expr
				exp_raw_trial: [dynamic]^ast.Expr
				exp_orig_trial: [dynamic]int
				defer delete(exp_checked_trial)
				defer delete(exp_raw_trial)
				defer delete(exp_orig_trial)
				if has_spread_trial {
					for sai2 in 0 ..< len(e.args) {
						ca2 := checked_args[sai2]
						if ca2 != nil && ca2.kind == .Call && call_return_count(c, ca2) > 1 {
							for k2 in 0 ..< call_return_count(c, ca2) {
								cp2 := new_expr(c)
								cp2^ = ca2^
								cp2.type = call_return_type_at(c, ca2, k2)
								append(&exp_checked_trial, cp2)
								append(&exp_raw_trial, e.args[sai2])
								append(&exp_orig_trial, sai2)
							}
						} else {
							append(&exp_checked_trial, ca2)
							append(&exp_raw_trial, e.args[sai2])
							append(&exp_orig_trial, sai2)
						}
					}
				}
				// Reorder args into parameter order when named arguments are
				// present so the positional inference loop below stays valid.
				sorted_raw_args := e.args
				sorted_orig_args := make([]int, len(e.args))
				for soi in 0 ..< len(sorted_orig_args) { sorted_orig_args[soi] = soi }
				defer delete(sorted_orig_args)
				param_sorted_idx := make([]int, len(tmpl.decl.params))
				defer delete(param_sorted_idx)
				for psi in 0 ..< len(param_sorted_idx) { param_sorted_idx[psi] = -1 }
				{
					param_of_arg_na := make([]int, len(e.args))
					defer delete(param_of_arg_na)
					for pai in 0 ..< len(param_of_arg_na) { param_of_arg_na[pai] = -1 }
					named_assigned_na := make([]bool, len(tmpl.decl.params))
					defer delete(named_assigned_na)
					for ai_na in 0 ..< len(e.args) {
						an_na := ""
						if ai_na < len(e.arg_names) { an_na = e.arg_names[ai_na] }
						if an_na != "" {
							for param_na, pi_na in tmpl.decl.params {
								if named_param_matches(param_na.name, an_na) {
									param_of_arg_na[ai_na] = pi_na
									named_assigned_na[pi_na] = true
									break
								}
							}
						}
					}
					pos_ai_na := 0
					for param_na2, pi_na2 in tmpl.decl.params {
						if named_assigned_na[pi_na2] { continue }
						consumes_na := false
						if len(param_na2.name) > 0 && param_na2.name[0] == '$' {
							if explicit_typeid {
								consumes_na = true
							} else if param_na2.type_expr != nil && param_na2.type_expr.kind == .Named {
								if tid_na, tid_na_ok := type_id_from_name(&c.program.types, param_na2.type_expr.name); tid_na_ok && (types.is_integer(&c.program.types, tid_na) || types.is_enum(&c.program.types, tid_na) || tid_na == types.BOOL) {
									consumes_na = true
								}
							}
						} else {
							consumes_na = true
						}
						if !consumes_na { continue }
						if param_na2.variadic {
							// A variadic parameter consumes all remaining
							// positional arguments (named ones were mapped above).
							for pos_ai_na < len(e.args) {
								if param_of_arg_na[pos_ai_na] == -1 {
									an_pos_v := ""
									if pos_ai_na < len(e.arg_names) { an_pos_v = e.arg_names[pos_ai_na] }
									if an_pos_v == "" {
										param_of_arg_na[pos_ai_na] = pi_na2
									}
								}
								pos_ai_na += 1
							}
							continue
						}
						for pos_ai_na < len(e.args) && param_of_arg_na[pos_ai_na] != -1 { pos_ai_na += 1 }
						if pos_ai_na < len(e.args) {
							an_pos := ""
							if pos_ai_na < len(e.arg_names) { an_pos = e.arg_names[pos_ai_na] }
							if an_pos == "" {
								param_of_arg_na[pos_ai_na] = pi_na2
								pos_ai_na += 1
							}
						}
					}
					new_checked_na := make([]^checked.Expr, len(e.args))
					new_raw_na := make([]^ast.Expr, len(e.args))
					new_orig_na := make([]int, len(e.args))
					w_na := 0
					for pi_na3 in 0 ..< len(tmpl.decl.params) {
						for ai_na3 in 0 ..< len(e.args) {
							if param_of_arg_na[ai_na3] == pi_na3 {
								if param_sorted_idx[pi_na3] < 0 {
									param_sorted_idx[pi_na3] = w_na
								}
								new_checked_na[w_na] = checked_args[ai_na3]
								new_raw_na[w_na] = e.args[ai_na3]
								new_orig_na[w_na] = ai_na3
								w_na += 1
							}
						}
					}
					for ai_na4 in 0 ..< len(e.args) {
						if param_of_arg_na[ai_na4] == -1 {
							new_checked_na[w_na] = checked_args[ai_na4]
							new_raw_na[w_na] = e.args[ai_na4]
							new_orig_na[w_na] = ai_na4
							w_na += 1
						}
					}
					checked_args = new_checked_na
					sorted_raw_args = new_raw_na
					copy(sorted_orig_args, new_orig_na)
					delete(new_orig_na)
				}
				if has_spread_trial {
					has_named_trial := false
					for an2 in e.arg_names {
						if an2 != "" {
							has_named_trial = true
							break
						}
					}
					if !has_named_trial {
						new_checked_t := make([]^checked.Expr, len(exp_checked_trial))
						for ei2 in 0 ..< len(exp_checked_trial) {
							new_checked_t[ei2] = exp_checked_trial[ei2]
						}
						checked_args = new_checked_t
						sorted_raw_args = exp_raw_trial[:]
						new_orig_t := make([]int, len(exp_orig_trial))
						for ei3 in 0 ..< len(exp_orig_trial) {
							new_orig_t[ei3] = exp_orig_trial[ei3]
						}
						sorted_orig_args = new_orig_t
						slot2 := 0
						for param2, pi2 in tmpl.decl.params {
							consumes2 := true
							if len(param2.name) > 0 && param2.name[0] == '$' {
								consumes2 = false
								if explicit_typeid {
									consumes2 = true
								} else if param2.type_expr != nil && param2.type_expr.kind == .Named {
									if tid2x, tid2x_ok := type_id_from_name(&c.program.types, param2.type_expr.name); tid2x_ok && (types.is_integer(&c.program.types, tid2x) || types.is_enum(&c.program.types, tid2x) || tid2x == types.BOOL || tid2x == types.STRING) {
										consumes2 = true
									}
								} else if param2.type_expr != nil && param2.type_expr.kind == .Procedure {
									consumes2 = true
								} else if param2.type_expr == nil {
									consumes2 = true
								}
							}
							if consumes2 && slot2 < len(exp_checked_trial) {
								param_sorted_idx[pi2] = slot2
								slot2 += 1
							} else {
								param_sorted_idx[pi2] = -1
							}
						}
					}
				}
				resize(&consumed_tid_args, 0)
				int_bounds := make([dynamic]Int_Bound, 0, 2)
				defer delete(int_bounds)
				string_bounds := make([dynamic]String_Bound, 0, 2)
				defer delete(string_bounds)
				if c.pending_alias_tidx == tidx {
					for &pib in c.pending_alias_ints {
						append(&int_bounds, pib)
					}
				}
				infer_ok := true
				arg_cursor := 0
				for param, param_pi in tmpl.decl.params {
					if param_pi < len(param_sorted_idx) && param_sorted_idx[param_pi] >= 0 {
						arg_cursor = param_sorted_idx[param_pi]
					} else {
						continue
					}
					if len(param.name) > 0 && param.name[0] == '$' {
						if !explicit_typeid && param.type_expr == nil && arg_cursor < len(checked_args) {
							aval_t := checked_args[arg_cursor]
							if aval_t.type != types.INVALID {
								for pn_t, pi_t in tmpl.poly_names {
									if pn_t == param.name[1:] {
										if bounds[pi_t] == types.INVALID {
											bounds[pi_t] = aval_t.type
										}
										break
									}
								}
							}
							arg_cursor += 1
							continue
						}
						if explicit_typeid && arg_cursor < len(e.args) {
							scratch_t2: diag.List
							bound_tid2, bound_ok2 := resolve_type_arg(&c.program.types, sorted_raw_args[arg_cursor], &scratch_t2, "typeid argument")
							diag.destroy(&scratch_t2)
							if !bound_ok2 && arg_cursor < len(checked_args) {
								av_tid0 := checked_args[arg_cursor]
								if av_tid0.type == types.TYPEID && av_tid0.kind == .Int_Literal {
									bound_tid2 = types.ID(av_tid0.int_value)
									bound_ok2 = bound_tid2 != types.INVALID
								} else if av_tid0.type == types.TYPEID && av_tid0.kind == .Type_Of && av_tid0.left != nil && av_tid0.left.type != types.INVALID {
									bound_tid2 = av_tid0.left.type
									bound_ok2 = true
								}
							}
							if bound_ok2 {
								bound_ok_t2 := false
								for pn, pi2 in tmpl.poly_names {
									if pn == param.name[1:] {
										if bounds[pi2] == types.INVALID {
											bounds[pi2] = bound_tid2
											bound_ok_t2 = true
										} else {
											bound_ok_t2 = bounds[pi2] == bound_tid2
										}
										break
									}
								}
								if bound_ok_t2 {
									if param.type_expr != nil && param.type_expr.kind == .Polymorphic && param.type_expr.elem != nil {
										if !infer_poly_from_type(c, tmpl, param.type_expr.elem, bound_tid2, bounds, &int_bounds) {
											bound_ok_t2 = false
										}
									}
									if bound_ok_t2 && param.type_expr != nil {
										infer_poly_from_type(c, tmpl, param.type_expr, bound_tid2, bounds, &int_bounds)
									}
									append(&consumed_tid_args, sorted_orig_args[arg_cursor])
									arg_cursor += 1
									continue
								}
							}
						}
						if explicit_typeid && param.type_expr != nil && param.type_expr.kind == .Named && param.type_expr.name == "typeid" {
							aval := checked_args[arg_cursor]
							bound_tid := types.INVALID
							if aval.kind == .Int_Literal && aval.type == types.TYPEID {
								bound_tid = types.ID(aval.int_value)
							}
							if bound_tid == types.INVALID && arg_cursor < len(e.args) {
								scratch_t: diag.List
								if tid_ast, tid_ast_ok := resolve_type_arg(&c.program.types, sorted_raw_args[arg_cursor], &scratch_t, "typeid argument"); tid_ast_ok {
									bound_tid = tid_ast
								}
								diag.destroy(&scratch_t)
							}
							bound_ok_t := false
							for pn, pi2 in tmpl.poly_names {
								if pn == param.name[1:] {
									if bounds[pi2] == types.INVALID {
										bounds[pi2] = bound_tid
										bound_ok_t = bound_tid != types.INVALID
									} else {
										bound_ok_t = bounds[pi2] == bound_tid
									}
									break
								}
							}
							if !bound_ok_t {
								infer_ok = false
								break
							}
							append(&consumed_tid_args, sorted_orig_args[arg_cursor])
							arg_cursor += 1
							continue
						}
						if param.type_expr != nil && param.type_expr.kind == .Named && param.type_expr.name == "string" {
							sval_sp: string = ""
							sok_sp := false
							raw_sp := sorted_raw_args[arg_cursor]
							if raw_sp.kind == .String_Literal {
								sval_sp = string(raw_sp.string_bytes)
								sok_sp = true
							} else if checked_args[arg_cursor].kind == .String_Literal {
								sval_sp = string(checked_args[arg_cursor].string_bytes)
								sok_sp = true
							} else if raw_sp.kind == .Ident && c.program.types.string_consts != nil {
								if sv_sc, sv_sc_ok := c.program.types.string_consts[raw_sp.name]; sv_sc_ok {
									sval_sp = sv_sc
									sok_sp = true
								}
							}
							if !sok_sp {
								infer_ok = false
								break
							}
							bind_str_ok := true
							for sb_existing in string_bounds {
								if sb_existing.name == param.name && sb_existing.value != sval_sp {
									bind_str_ok = false
								}
							}
							if !bind_str_ok {
								infer_ok = false
								break
							}
							already_sp := false
							for sb_existing2 in string_bounds {
								if sb_existing2.name == param.name {
									already_sp = true
								}
							}
							if !already_sp {
								append(&string_bounds, String_Bound{name = param.name, value = sval_sp})
							}
							append(&consumed_tid_args, sorted_orig_args[arg_cursor])
							arg_cursor += 1
							continue
						}
						if param.type_expr != nil && param.type_expr.kind == .Procedure {
							aval_pc := checked_args[arg_cursor]
							if !infer_poly_from_type(c, tmpl, param.type_expr, aval_pc.type, bounds, &int_bounds) {
								infer_ok = false
								break
							}
							for pn_pc, pi_pc in tmpl.poly_names {
								if pn_pc == param.name[1:] {
									if bounds[pi_pc] == types.INVALID {
										bounds[pi_pc] = aval_pc.type
									}
									break
								}
							}
							if aval_pc.kind == .Proc_Value {
								proc_name_pc := sorted_raw_args[arg_cursor].name
								if aval_pc.callee >= 0 && aval_pc.callee < len(c.program.procs) {
									proc_name_pc = c.program.procs[aval_pc.callee].name
								}
								if proc_name_pc != "" {
									sb_exists_pc := false
									for sb_pc in string_bounds { if sb_pc.name == param.name { sb_exists_pc = true } }
									if !sb_exists_pc {
										append(&string_bounds, String_Bound{name = param.name, value = proc_name_pc})
									}
								}
								append(&consumed_tid_args, sorted_orig_args[arg_cursor])
							}
							arg_cursor += 1
							continue
						}
						is_explicit_int := false
						is_explicit_bool := false
						if param.type_expr != nil && param.type_expr.kind == .Named {
							if tid3, tid3_ok := type_id_from_name(&c.program.types, param.type_expr.name); tid3_ok {
								if types.is_integer(&c.program.types, tid3) || types.is_enum(&c.program.types, tid3) {
									is_explicit_int = true
								} else if tid3 == types.BOOL {
									is_explicit_bool = true
								}
							}
						}
						if is_explicit_int {
							aval := checked_args[arg_cursor]
							iv: int
							iv_ok := false
							if aval.kind == .Int_Literal {
								iv = int(aval.int_value)
								iv_ok = true
							} else if aval.kind == .Unary && aval.unary_op == .Neg && aval.left != nil && aval.left.kind == .Int_Literal {
								iv = -int(aval.left.int_value)
								iv_ok = true
							} else if cv_i, cv_i_ok := checked_const_int_value(aval); cv_i_ok {
								iv = int(i64(cv_i))
								iv_ok = true
							}
							if !iv_ok || !bind_int_bound(&int_bounds, param.name, iv) {
								infer_ok = false
								break
							}
							append(&consumed_tid_args, sorted_orig_args[arg_cursor])
							arg_cursor += 1
						} else if is_explicit_bool {
							aval := checked_args[arg_cursor]
							bv: int
							bv_ok := false
							if bval, bok := checked_const_bool_value(aval); bok {
								bv = 1 if bval else 0
								bv_ok = true
							}
							if !bv_ok || !bind_int_bound(&int_bounds, param.name, bv) {
								infer_ok = false
								break
							}
							append(&consumed_tid_args, sorted_orig_args[arg_cursor])
							arg_cursor += 1
						}
						continue
					}
					if param.type_expr != nil || param.default_expr != nil {
						is_concrete_param := !type_expr_uses_poly(param.type_expr, tmpl.poly_names[:])
						if is_concrete_param {
							scratch_cp: diag.List
							resolved_cp: types.ID = types.INVALID
							resolved_cp_ok := false
							if param.type_expr != nil {
								resolved_cp, resolved_cp_ok = resolve_type_expr(&c.program.types, param.type_expr, &scratch_cp, "parameter type")
							} else if param.default_expr != nil {
								if def_ce := check_expr(c, param.default_expr, false); def_ce != nil {
									resolved_cp = def_ce.type
									resolved_cp_ok = resolved_cp != types.INVALID
								}
							}
							if resolved_cp_ok {
								if arg_compat_score(c, checked_args[arg_cursor], resolved_cp) < 0 {
									infer_ok = false
									break
								}
							}
							diag.destroy(&scratch_cp)
						}
					}
					infer_arg_type := checked_args[arg_cursor].type
					if infer_arg_type == types.INVALID && checked_args[arg_cursor].kind == .Call && call_return_count(c, checked_args[arg_cursor]) > 1 {
						infer_arg_type = call_return_type_at(c, checked_args[arg_cursor], 0)
					}
					if checked_args[arg_cursor].kind == .Spread && (types.kind_of(&c.program.types, infer_arg_type) == .Slice || types.kind_of(&c.program.types, infer_arg_type) == .Dynamic) {
						infer_arg_type = types.elem_of(&c.program.types, infer_arg_type)
					}
					skip_infer_lit := false
					arg_is_lit_ternary := checked_args[arg_cursor].kind == .Ternary && checked_args[arg_cursor].right != nil && checked_args[arg_cursor].low != nil && is_const_int_expr(checked_args[arg_cursor].right) && is_const_int_expr(checked_args[arg_cursor].low)
					if checked_args[arg_cursor].kind == .Int_Literal || checked_args[arg_cursor].kind == .Float_Literal || is_const_int_expr(checked_args[arg_cursor]) || arg_is_lit_ternary {
						// Only skip when this param's poly params are all
						// already bound (another param's bound must not
						// suppress inference for a different poly param).
						used_any_skip := false
						all_bound_skip := true
						for pn_skip, pi_skip in tmpl.poly_names {
							if type_expr_uses_poly(param.type_expr, []string{pn_skip}) {
								used_any_skip = true
								if bounds[pi_skip] == types.INVALID { all_bound_skip = false }
							}
						}
						if used_any_skip && all_bound_skip {
							skip_infer_lit = true
							// A skipped literal must still fit the bound type
							// (e.g. 128 cannot fill a [4]u8 $T).
							for pn_fit, pi_fit in tmpl.poly_names {
								if type_expr_uses_poly(param.type_expr, []string{pn_fit}) {
									bt_fit := bounds[pi_fit]
									if checked_args[arg_cursor].kind == .Int_Literal {
										if types.is_float(&c.program.types, bt_fit) {
											// Untyped integer constants coerce to float bounds.
										} else if !types.is_integer(&c.program.types, bt_fit) || !int_literal_fits_type128(&c.program.types, checked_args[arg_cursor].int_value, checked_args[arg_cursor].int_hi, bt_fit) {
											skip_infer_lit = false
										}
									} else if checked_args[arg_cursor].kind == .Float_Literal {
										fv_fit := checked_args[arg_cursor].float_value
										if types.is_float(&c.program.types, bt_fit) {
											// fits any float bound
										} else if types.is_integer(&c.program.types, bt_fit) {
											// Untyped float constants with integral
											// values (e.g. 1e9) coerce to integers.
											if fv_fit >= -9223372036854775808.0 && fv_fit < 9223372036854775808.0 {
												iv_fit := i64(fv_fit)
												if f64(iv_fit) != fv_fit {
													skip_infer_lit = false
												} else if iv_fit < 0 {
													if !negative_literal_fits_type128(&c.program.types, u64(0) - u64(iv_fit), 0, bt_fit) {
														skip_infer_lit = false
													}
												} else if !int_literal_fits_type128(&c.program.types, u64(iv_fit), 0, bt_fit) {
													skip_infer_lit = false
												}
											} else if types.integer_size(&c.program.types, bt_fit) != 16 {
												skip_infer_lit = false
											}
										} else {
											skip_infer_lit = false
										}
									}
								}
							}
						}
					}
					if !skip_infer_lit && !infer_poly_from_type(c, tmpl, param.type_expr, infer_arg_type, bounds, &int_bounds) {
						// Literal args that conflict with an already-bound
						// poly type can still be valid via coercion (e.g. a
						// string literal boxed into a union $T, or a string
						// passed where []$E was inferred from another arg).
						// Accept if every poly param used by this param type
						// is already bound; arg checking will coerce/verify.
						lit_kind_ok := checked_args[arg_cursor].kind == .String_Literal || checked_args[arg_cursor].kind == .Bool_Literal || checked_args[arg_cursor].kind == .Nil_Literal || checked_args[arg_cursor].kind == .Ternary
						if lit_kind_ok {
							// Only for union-bound poly params (literal boxing
							// into a union variant); other conflicts must reject
							// this candidate so overload resolution can proceed.
							bound_is_union_lit := false
							for pn_u, pi_u in tmpl.poly_names {
								if bounds[pi_u] != types.INVALID && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, bounds[pi_u])) == .Union {
									bound_is_union_lit = true
								}
							}
							if !bound_is_union_lit {
								lit_kind_ok = false
								// A literal that coerces to the bound type
								// (e.g. bool -> b8, string -> cstring) also
								// accepts this candidate.
								used_count_lit := 0
								for pn_lit3 in tmpl.poly_names {
									if type_expr_uses_poly(param.type_expr, []string{pn_lit3}) { used_count_lit += 1 }
								}
								if used_count_lit == 1 {
									saved_nd_lit := len(c.diags.items)
									for pn_lit2, pi_lit2 in tmpl.poly_names {
										if bounds[pi_lit2] != types.INVALID && type_expr_uses_poly(param.type_expr, []string{pn_lit2}) {
											if coerce_expr(c, checked_args[arg_cursor], bounds[pi_lit2]) {
												lit_kind_ok = true
												break
											}
											resize(&c.diags.items, saved_nd_lit)
										}
									}
								}
							}
						}
						all_used_bound := lit_kind_ok
						if lit_kind_ok {
							used_any_lit := false
							for pn_lit, pi_lit in tmpl.poly_names {
								if type_expr_uses_poly(param.type_expr, []string{pn_lit}) {
									used_any_lit = true
									if bounds[pi_lit] == types.INVALID {
										all_used_bound = false
									}
								}
							}
							if !used_any_lit {
								all_used_bound = false
							}
						}
						if !all_used_bound {
							infer_ok = false
							break
						}
					}
					arg_cursor += 1
				}
				delete(checked_args)
				if !infer_ok {
					continue
				}
				for param in tmpl.decl.params {
					if len(param.name) > 1 && param.name[0] == '$' {
						for pn, pi2 in tmpl.poly_names {
							if pn == param.name[1:] && bounds[pi2] != types.INVALID {
								infer_poly_from_type(c, tmpl, param.type_expr, bounds[pi2], bounds, &int_bounds)
							}
						}
					}
				}
				for pn_su, pi_su in tmpl.poly_names {
					if bounds[pi_su] == types.INVALID {
						if bv_su, bv_su_ok := types.lookup_subst(&c.program.types, pn_su); bv_su_ok {
							bounds[pi_su] = bv_su
						} else {
							dbuf_su := make([]u8, 1 + len(pn_su))
							dbuf_su[0] = '$'
							copy(dbuf_su[1:], pn_su)
							if iv_su, iv_su_ok := types.lookup_int_subst(&c.program.types, string(dbuf_su)); iv_su_ok {
								bind_int_bound(&int_bounds, string(dbuf_su), iv_su)
							}
							delete(dbuf_su)
						}
					}
				}
				all_bound := true
				for b, bi in bounds {
					if b == types.INVALID {
						pn := tmpl.poly_names[bi]
						iname_buf := make([]u8, 1 + len(pn))
						iname_buf[0] = '$'
						copy(iname_buf[1:], pn)
						_, ib_ok := find_int_bound(int_bounds[:], string(iname_buf))
						sb_ok := false
						for sb_ab in string_bounds {
							if sb_ab.name == string(iname_buf) || sb_ab.name == pn {
								sb_ok = true
							}
						}
						delete(iname_buf)
						if !ib_ok && !sb_ok {
							all_bound = false
							break
						}
					}
				}
				if !all_bound {
					continue
				}
				if tmpl.decl.where_expr != nil {
					saved_sn_w := len(c.program.types.subst_names)
					saved_si_w := len(c.program.types.subst_ids)
					saved_in_w := len(c.program.types.int_subst_names)
					saved_it_w := len(c.program.types.int_subst_types)
					saved_iv_w := len(c.program.types.int_subst_values)
					for n_w, i_w in tmpl.poly_names {
						if bounds[i_w] != types.INVALID {
							append(&c.program.types.subst_names, n_w)
							append(&c.program.types.subst_ids, bounds[i_w])
						}
					}
					for ib_w in int_bounds {
						types.push_int_subst(&c.program.types, ib_w.name, types.INT, ib_w.value)
					}
					scratch_w: diag.List
					env_w: Const_Env
					if c.const_env != nil {
						env_w = c.const_env^
					}
					env_w.tt = &c.program.types
					env_w.diags = &scratch_w
					cv_w, ok_w := const_eval_expr(&env_w, tmpl.decl.where_expr, false)
					diag.destroy(&scratch_w)
					resize(&c.program.types.subst_names, saved_sn_w)
					resize(&c.program.types.subst_ids, saved_si_w)
					resize(&c.program.types.int_subst_names, saved_in_w)
					resize(&c.program.types.int_subst_types, saved_it_w)
					resize(&c.program.types.int_subst_values, saved_iv_w)
					if ok_w && cv_w.type == types.BOOL && !cv_w.bool_value && where_expr_trusted(tmpl.decl.where_expr) {
						continue
					}
				}
				best_tidx = tidx
				best_bounds = make([]types.ID, len(bounds))
				copy(best_bounds, bounds)
				best_int_bounds = make([]Int_Bound, len(int_bounds))
				copy(best_int_bounds, int_bounds[:])
				best_string_bounds = make([]String_Bound, len(string_bounds))
				copy(best_string_bounds, string_bounds[:])
				_ = best_bounds
				break
			}
			if best_tidx >= 0 {
				break
			}
			}
			if best_tidx < 0 {
				group_has_plain := false
				if gidx_gp := find_proc_group_index(c, e.name, call_has_dollar); gidx_gp >= 0 {
					for gm2 in c.proc_groups^[gidx_gp].members {
						if gm2 >= 0 {
							group_has_plain = true
						}
					}
				}
				if !group_has_plain {
					if call_cb == "reserve" && len(e.args) >= 2 {
						tgt_rs := check_expr(c, e.args[0], false)
						if tgt_rs != nil && types.kind_of(&c.program.types, tgt_rs.type) == .Pointer {
							elem_rs := strip_distinct_id(&c.program.types, types.elem_of(&c.program.types, tgt_rs.type))
							if types.kind_of(&c.program.types, elem_rs) == .Soa && types.info_of(&c.program.types, elem_rs).soa_kind == 3 {
								header_rs: ^checked.Expr = tgt_rs
								if tgt_rs.kind == .Address_Of && tgt_rs.left != nil {
									header_rs = tgt_rs.left
								} else {
									dr_rs := new_expr(c)
									dr_rs.kind = .Deref
									dr_rs.pos = tgt_rs.pos
									dr_rs.left = tgt_rs
									dr_rs.type = elem_rs
									header_rs = dr_rs
								}
								cap_rs := check_expr(c, e.args[1], false)
								if cap_rs != nil {
									coerce_expr(c, cap_rs, types.INT)
									out_rs := new_expr(c)
									out_rs.kind = .Reserve_Soa
									out_rs.pos = e.pos
									out_rs.left = header_rs
									out_rs.right = cap_rs
									err_tid_rs := types.find_by_suffix(&c.program.types, "$Allocator_Error")
									out_rs.type = err_tid_rs if err_tid_rs != types.INVALID else types.INT
									return out_rs
								}
							}
						}
					}
diag.add(c.diags, e.pos, "cannot infer polymorphic type arguments for '%s'", e.name)
					return nil
				}
			} else {
	inst_idx, inst_ok := instantiate_generic(c, best_tidx, best_bounds, best_int_bounds, best_string_bounds)
			delete(best_bounds)
			if !inst_ok {
				return nil
			}
			callee_index = inst_idx
			generic_resolved = true
			if len(consumed_tid_args) > 0 {
				filtered_args := make([dynamic]^ast.Expr, 0, len(e.args))
				filtered_names := make([dynamic]string, 0, len(e.args))
				for a2, ai2 in e.args {
					skip_a := false
					for ci2 in consumed_tid_args {
						if ci2 == ai2 {
							skip_a = true
							break
						}
					}
					if !skip_a {
						append(&filtered_args, a2)
						if ai2 < len(e.arg_names) {
							append(&filtered_names, e.arg_names[ai2])
						} else {
							append(&filtered_names, "")
						}
					}
				}
				e_copy := new(ast.Expr)
				e_copy^ = e^
				e_copy.args = filtered_args[:]
				if len(e.arg_names) > 0 {
					e_copy.arg_names = filtered_names[:]
				}
				e = e_copy
			}
			// Restore caller procedure pointer after possible procs realloc.
			c.procedure = &c.program.procs[c.procedure_index]
			}
		}
		group_members: [dynamic]int = nil
		if !handled_intrinsic {
			if gidx_gm := find_proc_group_index(c, e.name, call_has_dollar); gidx_gm >= 0 {
				group_members = c.proc_groups^[gidx_gm].members
			}
		}
		if !generic_resolved && group_members == nil {
			callee_index = find_proc(c.program, e.name)
			if callee_index >= 0 && handled_intrinsic && caller_imported_plain {
				callee_index = -1
			}
			if callee_index >= 0 && handled_intrinsic && e.left == nil && (call_cb == "delete" || call_cb == "free") && len(e.args) >= 1 {
				saved_nd_del := len(c.diags.items)
				probe_del := check_expr(c, e.args[0], false)
				resize(&c.diags.items, saved_nd_del)
				if probe_del != nil {
					pk_del := types.kind_of(&c.program.types, probe_del.type)
					builtin_del_ok := false
					if call_cb == "delete" {
						builtin_del_ok = pk_del == .Slice || pk_del == .Dynamic || pk_del == .String || pk_del == .Map
					} else {
						builtin_del_ok = pk_del == .Pointer || pk_del == .Multi_Pointer
					}
					if builtin_del_ok {
						callee_index = -1
					}
				}
			}
			if callee_index < 0 {
				if call_has_dollar && !call_is_builtin && !is_intrinsic_base_name(call_cb) {
					if c.program.proc_base_index != nil {
						if bidx, bok := c.program.proc_base_index[call_cb]; bok && bidx >= 0 {
							callee_index = bidx
						}
					} else {
						match_count := 0
						match_idx := -1
						for pi2 in 0 ..< len(c.program.procs) {
							if same_base_name(c.program.procs[pi2].name, e.name) {
								match_count += 1
								match_idx = pi2
							}
						}
						if match_count == 1 {
							callee_index = match_idx
						}
					}
				}
			}
		}
		if callee_index >= 0 && c.program.procs[callee_index].is_stub {
			callee_index = -1
		}
		if group_members != nil && len(group_members) > 0 && callee_index < 0 && group_members[0] >= 0 {
			callee_index = group_members[0]
		}
		if !spread_member_fixed && !generic_resolved && (group_members != nil || (callee_index >= 0 && count_procs_named(c.program, e.name) > 1)) {
			// Overload resolution: score candidates against checked arguments.
			checked_args := make([]^checked.Expr, len(e.args))
			defer delete(checked_args)
			saved_nd_score := len(c.diags.items)
			args_ok := true
			for a, i in e.args {
				saved_nd_arg := len(c.diags.items)
				ca := check_expr_impl(c, a, false, true)
				if ca == nil && (a.kind == .Set_Literal || a.kind == .Struct_Literal || a.kind == .Array_Literal || a.kind == .Implicit_Selector) && group_members != nil {
					// Brace literals and implicit selectors need a
					// candidate's parameter type as expected type; retry
					// against each group member.
					resize(&c.diags.items, saved_nd_arg)
					saved_kind_arg := a.kind
					for mi_arg in group_members {
						if mi_arg < 0 { continue }
						cand_arg := &c.program.procs[mi_arg]
						if i >= cand_arg.param_count { continue }
						want_arg := cand_arg.locals[i].type
						saved_nd_try := len(c.diags.items)
						saved_exp_try := c.expected_type
						convert_brace_literal(c, a, want_arg)
						c.expected_type = want_arg
						ca_try := check_expr(c, a, false)
						c.expected_type = saved_exp_try
						a.kind = saved_kind_arg
						if ca_try != nil {
							ca = ca_try
							break
						}
						resize(&c.diags.items, saved_nd_try)
					}
				}
				if ca == nil {
					args_ok = false
					break
				}
				checked_args[i] = ca
			}
			skip_scoring := false
			if !args_ok && group_members != nil {
				best_fb_score := -1
				for mi_fb in group_members {
					if mi_fb < 0 { continue }
					cand_fb := &c.program.procs[mi_fb]
					req_fb := 0
					for pi_fb in 0 ..< cand_fb.param_count {
						has_def_fb := pi_fb < len(cand_fb.defaults) && cand_fb.defaults[pi_fb] != nil
						if !has_def_fb { req_fb = pi_fb + 1 }
					}
					if cand_fb.is_variadic || (len(e.args) >= req_fb && len(e.args) <= cand_fb.param_count) {
						score_fb := 0
						fixed_fb := cand_fb.param_count
						if cand_fb.is_variadic {
							fixed_fb = cand_fb.variadic_index if cand_fb.variadic_index >= 0 else cand_fb.param_count - 1
						}
						for ai_fb in 0 ..< len(e.args) {
							if ai_fb < len(checked_args) && checked_args[ai_fb] != nil {
								want_fb: types.ID = types.INVALID
								if ai_fb < fixed_fb {
									want_fb = cand_fb.locals[ai_fb].type
								} else if cand_fb.is_variadic {
									want_fb = cand_fb.variadic_elem
								}
								if want_fb != types.INVALID {
									sc_fb := arg_compat_score(c, checked_args[ai_fb], want_fb)
									if sc_fb == 0 { score_fb += 1 }
								}
							}
						}
						if score_fb > best_fb_score {
							best_fb_score = score_fb
							callee_index = mi_fb
							skip_scoring = true
						}
					}
				}
			}
			if args_ok || skip_scoring || callee_index >= 0 {
				resize(&c.diags.items, saved_nd_score)
			}
			if !args_ok && callee_index < 0 {
				return nil
			}
			score_args := make([dynamic]^checked.Expr, 0, len(e.args))
			defer delete(score_args)
			score_arg_ast := make([dynamic]int, 0, len(e.args))
			defer delete(score_arg_ast)
			score_is_spread := make([dynamic]bool, 0, len(e.args))
			defer delete(score_is_spread)
			for sai in 0 ..< len(e.args) {
				ca_s := checked_args[sai]
				if ca_s != nil && ca_s.kind == .Call && call_return_count(c, ca_s) > 1 {
					rc_s := call_return_count(c, ca_s)
					for k_s in 0 ..< rc_s {
						cp_s := new_expr(c)
						cp_s^ = ca_s^
						cp_s.type = call_return_type_at(c, ca_s, k_s)
						append(&score_args, cp_s)
						append(&score_arg_ast, sai)
						append(&score_is_spread, true)
					}
				} else {
					append(&score_args, ca_s)
					append(&score_arg_ast, sai)
					append(&score_is_spread, false)
				}
			}
			best := -1
			best_score := 1 << 30
			tied := false
			if !skip_scoring {
			for ci in 0 ..< len(c.program.procs) {
				cand := &c.program.procs[ci]
				if group_members != nil {
					in_group := false
					for mi in group_members {
						if mi == ci {
							in_group = true
							break
						}
					}
					if !in_group {
						continue
					}
				} else if cand.name != e.name {
					continue
				}
				fixed_count := cand.param_count
				if cand.is_variadic {
					fixed_count = cand.variadic_index if cand.variadic_index >= 0 else cand.param_count - 1
				}
				required_count := 0
				for pi2 in 0 ..< fixed_count {
					has_def := pi2 < len(cand.defaults) && cand.defaults[pi2] != nil
					if !has_def {
						required_count = pi2 + 1
					}
				}
				if !cand.is_variadic && len(score_args) > cand.param_count {
					continue
				}
				arg_pidx := make([]int, len(score_args))
				defer delete(arg_pidx)
				used_p := make([]bool, cand.param_count)
				defer delete(used_p)
				map_ok := true
				for ai_m in 0 ..< len(score_args) {
					an_m := ""
					if !score_is_spread[ai_m] && score_arg_ast[ai_m] < len(e.arg_names) { an_m = e.arg_names[score_arg_ast[ai_m]] }
					arg_pidx[ai_m] = -1
					if an_m != "" {
						found_m := -1
						for pi_m in 0 ..< fixed_count {
							if pi_m < len(cand.locals) && named_param_matches(cand.locals[pi_m].name, an_m) {
								found_m = pi_m
								break
							}
						}
						if found_m < 0 || used_p[found_m] {
							map_ok = false
							break
						}
						used_p[found_m] = true
						arg_pidx[ai_m] = found_m
					} else {
						pi_m := 0
						for pi_m < fixed_count && used_p[pi_m] {
							pi_m += 1
						}
						if pi_m < fixed_count {
							used_p[pi_m] = true
							arg_pidx[ai_m] = pi_m
						} else if cand.is_variadic {
							arg_pidx[ai_m] = -2
						} else {
							map_ok = false
							break
						}
					}
				}
				if map_ok {
					for pi_m in 0 ..< fixed_count {
						if !used_p[pi_m] && !(pi_m < len(cand.defaults) && cand.defaults[pi_m] != nil) {
							map_ok = false
							break
						}
					}
				}
				if !map_ok {
					continue
				}
				score := 0
				ok_cand := true
				for si_s in 0 ..< len(score_args) {
					i := score_arg_ast[si_s]
					pi_arg := arg_pidx[si_s]
					want_arg: types.ID
					if pi_arg >= 0 {
						if pi_arg >= fixed_count {
							if cand.is_variadic && cand.variadic_elem != types.INVALID {
								want_arg = cand.variadic_elem
							} else {
								ok_cand = false
								break
							}
						} else {
							want_arg = cand.locals[pi_arg].type
						}
					} else if pi_arg == -2 && cand.is_variadic && cand.variadic_elem != types.INVALID {
						want_arg = cand.variadic_elem
					} else {
						continue
					}
					sc := arg_compat_score(c, score_args[si_s], want_arg)
					if sc < 0 && i < len(e.args) && (e.args[i].kind == .Set_Literal || e.args[i].kind == .Struct_Literal || e.args[i].kind == .Array_Literal) {
						// Brace literals were checked against a positional expected
						// type; re-check against this candidate's parameter type
						// (matters for named arguments in proc groups).
						saved_nd_rc := len(c.diags.items)
						saved_exp_rc := c.expected_type
						saved_kind_rc := e.args[i].kind
						convert_brace_literal(c, e.args[i], want_arg)
						c.expected_type = want_arg
						rechecked_rc := check_expr(c, e.args[i], false)
						c.expected_type = saved_exp_rc
						e.args[i].kind = saved_kind_rc
						if rechecked_rc != nil {
							sc_rc := arg_compat_score(c, rechecked_rc, want_arg)
							resize(&c.diags.items, saved_nd_rc)
							if sc_rc >= 0 {
								sc = sc_rc
								checked_args[i] = rechecked_rc
							}
						} else {
							resize(&c.diags.items, saved_nd_rc)
						}
					}
					if sc == 1 && i < len(e.args) && e.args[i].kind == .Float_Literal && types.is_float(&c.program.types, want_arg) {
						// Untyped float literal syntax adapts to any float param.
						sc = 0
					}
					if sc < 0 {
						ok_cand = false
						break
					}
					score += sc
				}
				if !ok_cand {
					continue
				}
				if cand.is_variadic && len(score_args) > fixed_count {
					score += 1
				}
				if score < best_score {
					best_score = score
					best = ci
					tied = false
				} else if score == best_score {
					same_sig_tie := false
					if best >= 0 {
						bcand_tie := &c.program.procs[best]
						if bcand_tie.param_count == cand.param_count {
							same_sig_tie = true
							for pi_tie in 0 ..< cand.param_count {
								if bcand_tie.locals[pi_tie].type != cand.locals[pi_tie].type {
									same_sig_tie = false
									break
								}
							}
						}
					}
					if !same_sig_tie {
						tied = true
					}
				}
			}
			}
			if best < 0 && !skip_scoring {
				cb := call_cb
				if cb != "len" && cb != "cap" && cb != "syscall" && cb != "raw_data" && cb != "mem_copy" && cb != "mem_zero" && cb != "mem_move" && cb != "mem_compare" && cb != "type_info_of" {
diag.add(c.diags, e.pos, "no overload of '%s' accepts %d argument(s) of the given types", e.name, len(e.args))
					return nil
				}
			}
			if tied {
diag.add(c.diags, e.pos, "ambiguous call to overloaded procedure '%s'", e.name)
				return nil
			}
			if best >= 0 {
				callee_index = best
			} else if !skip_scoring {
				callee_index = -1
			}
		}
		if callee_index < 0 && e.name == "typeid_of" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'typeid_of' expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			scratch_tid: diag.List
			tid, tid_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_tid, "typeid_of")
			diag.destroy(&scratch_tid)
			if !tid_ok {
				// typeid_of(type_of(expr)): check the operand as a value.
				inner_tid := e.args[0]
				operand_tid: ^ast.Expr = nil
				if inner_tid.type_expr != nil && inner_tid.type_expr.kind == .Type_Of_Expr {
					operand_tid = inner_tid.type_expr.array_len_expr
				} else if inner_tid.kind == .Call && (call_base_name(inner_tid.name) == "type_of" || (inner_tid.left != nil && call_base_name(inner_tid.left.name) == "type_of")) && len(inner_tid.args) == 1 {
					operand_tid = inner_tid.args[0]
				}
				if operand_tid != nil {
					if ce3_tid := check_expr(c, operand_tid, false); ce3_tid != nil {
						tid = ce3_tid.type
						tid_ok = true
						if ce3_tid.kind == .Field && ce3_tid.left != nil {
							lt_tid := strip_distinct_id(&c.program.types, ce3_tid.left.type)
							if types.kind_of(&c.program.types, lt_tid) == .Soa && types.info_of(&c.program.types, lt_tid).soa_kind != 1 {
								ct_tid := strip_distinct_id(&c.program.types, ce3_tid.type)
								if types.kind_of(&c.program.types, ct_tid) == .Slice || types.kind_of(&c.program.types, ct_tid) == .Array || types.kind_of(&c.program.types, ct_tid) == .Multi_Pointer {
									tid = types.add_slice(&c.program.types, types.elem_of(&c.program.types, ct_tid))
								}
							}
						}
					}
				}
			}
			if !tid_ok {
				return nil
			}
			out := new_expr(c)
			out.kind = .Int_Literal
			out.type = types.TYPEID
			out.pos = e.pos
			out.int_value = u64(tid)
			return out
		}
		if callee_index < 0 && call_cb == "type_of" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'type_of' expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			tid: types.ID = types.INVALID
			ce2_tof: ^checked.Expr = nil
			if e.args[0].type_expr != nil {
				scratch_tof: diag.List
				t2, t2_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_tof, "type_of")
				diag.destroy(&scratch_tof)
				if t2_ok {
					tid = t2
				} else {
					// type_of(expr): the argument parsed as a type but is a
					// value expression (e.g. type_of(a.x)); check it as a value.
					val_arg_tof := e.args[0]
					if e.args[0].type_expr.pkg != "" {
						pkg_id_tof := new(ast.Expr)
						pkg_id_tof.kind = .Ident
						pkg_id_tof.pos = e.args[0].pos
						pkg_id_tof.name = e.args[0].type_expr.pkg
						fld_tof := new(ast.Expr)
						fld_tof.kind = .Field
						fld_tof.pos = e.args[0].pos
						fld_tof.name = e.args[0].type_expr.name
						fld_tof.left = pkg_id_tof
						val_arg_tof = fld_tof
					} else if e.args[0].kind == .Int_Literal {
						id_tof := new(ast.Expr)
						id_tof.kind = .Ident
						id_tof.pos = e.args[0].pos
						id_tof.name = e.args[0].type_expr.name
						val_arg_tof = id_tof
					}
					ce2_tof = check_expr(c, val_arg_tof, false)
					if ce2_tof == nil {
						return nil
					}
					tid = ce2_tof.type
				}
			} else {
				ce2_tof = check_expr(c, e.args[0], false)
				if ce2_tof == nil {
					return nil
				}
				tid = ce2_tof.type
			}
			// SOA column fields have slice type for slice/dynamic/fixed-cap
			// kinds (fixed arrays keep their array type).
			if ce2_tof != nil && ce2_tof.kind == .Field && ce2_tof.left != nil {
				lt_tof := strip_distinct_id(&c.program.types, ce2_tof.left.type)
				if types.kind_of(&c.program.types, lt_tof) == .Soa && types.info_of(&c.program.types, lt_tof).soa_kind != 1 {
					ct_tof := strip_distinct_id(&c.program.types, ce2_tof.type)
					if types.kind_of(&c.program.types, ct_tof) == .Slice || types.kind_of(&c.program.types, ct_tof) == .Array || types.kind_of(&c.program.types, ct_tof) == .Multi_Pointer {
						tid = types.add_slice(&c.program.types, types.elem_of(&c.program.types, ct_tof))
					}
				}
			}
			out := new_expr(c)
			out.kind = .Int_Literal
			out.type = types.TYPEID
			out.pos = e.pos
			out.int_value = u64(tid)
			return out
		}
		if callee_index < 0 && (call_cb == "size_of" || call_cb == "align_of") && len(e.args) == 1 {
			arg_local_name := e.args[0].name
			if arg_local_name == "" && e.args[0].type_expr != nil && e.args[0].type_expr.kind == .Named {
				arg_local_name = e.args[0].type_expr.name
			}
			if e.args[0].type_expr != nil && e.args[0].type_expr.pkg != "" && e.args[0].type_expr.name != "" {
				pkg_id_sz := new(ast.Expr)
				pkg_id_sz.kind = .Ident
				pkg_id_sz.pos = e.args[0].pos
				pkg_id_sz.name = e.args[0].type_expr.pkg
				field_sz := new(ast.Expr)
				field_sz.kind = .Field
				field_sz.pos = e.args[0].pos
				field_sz.name = e.args[0].type_expr.name
				field_sz.left = pkg_id_sz
				saved_nd_sz2 := len(c.diags.items)
				ce_sz := check_expr(c, field_sz, false)
				if ce_sz != nil {
					out_sz2 := new_expr(c)
					out_sz2.kind = .Int_Literal
					out_sz2.type = types.INT
					out_sz2.pos = e.pos
					if call_cb == "size_of" {
						out_sz2.int_value = u64(types.size_of(&c.program.types, ce_sz.type))
					} else {
						out_sz2.int_value = u64(types.align_of(&c.program.types, ce_sz.type))
					}
					return out_sz2
				}
				resize(&c.diags.items, saved_nd_sz2)
			}
			if arg_local_name != "" {
				if li_sz := scopes_lookup(&c.scopes, arg_local_name); li_sz >= 0 {
					lt_sz := c.procedure.locals[li_sz].type
					out_sz := new_expr(c)
					out_sz.kind = .Int_Literal
					out_sz.type = types.INT
					out_sz.pos = e.pos
					if call_cb == "size_of" {
						out_sz.int_value = u64(types.size_of(&c.program.types, lt_sz))
					} else {
						out_sz.int_value = u64(types.align_of(&c.program.types, lt_sz))
					}
					return out_sz
				}
			}
		}
		if callee_index < 0 && (call_cb == "size_of" || call_cb == "align_of") && len(e.args) == 1 && e.args[0].type_expr == nil {
			ce := check_expr(c, e.args[0], false)
			if ce == nil {
				return nil
			}
			out := new_expr(c)
			out.kind = .Int_Literal
			out.type = types.INT
			out.pos = e.pos
			if call_cb == "size_of" {
				out.int_value = u64(types.size_of(&c.program.types, ce.type))
			} else {
				out.int_value = u64(types.align_of(&c.program.types, ce.type))
			}
			return out
		}
		if callee_index < 0 && (call_cb == "size_of" || call_cb == "align_of") && len(e.args) == 1 && e.args[0].type_expr != nil && e.args[0].kind == .Int_Literal && e.args[0].type_expr.kind == .Named && e.args[0].type_expr.pkg == "" && len(e.args[0].type_expr.type_args) == 0 {
			tn_sz := e.args[0].type_expr.name
			if _, is_t := type_id_from_name(&c.program.types, tn_sz); !is_t {
				ve_sz := new(ast.Expr)
				ve_sz.kind = .Ident
				ve_sz.pos = e.args[0].pos
				ve_sz.name = tn_sz
				saved_nd_sz3 := len(c.diags.items)
				ce_sz3 := check_expr(c, ve_sz, false)
				if ce_sz3 != nil && ce_sz3.type != types.INVALID {
					resize(&c.diags.items, saved_nd_sz3)
					out_sz3 := new_expr(c)
					out_sz3.kind = .Int_Literal
					out_sz3.type = types.INT
					out_sz3.pos = e.pos
					out_sz3.int_value = u64(types.size_of(&c.program.types, ce_sz3.type) if call_cb == "size_of" else types.align_of(&c.program.types, ce_sz3.type))
					return out_sz3
				}
				resize(&c.diags.items, saved_nd_sz3)
			}
		}
		if callee_index < 0 && (call_cb == "size_of" || call_cb == "align_of" || call_cb == "offset_of") {
			value, value_ok := eval_type_query_intrinsic(&c.program.types, e, c.diags)
			if !value_ok {
				return nil
			}
			out := new_expr(c)
			out.kind = .Int_Literal
			out.type = types.INT
			out.pos = e.pos
			out.int_value = value
			return out
		}
		if callee_index < 0 && call_cb == "transmute" {
			if len(e.args) != 2 {
				diag.add(c.diags, e.pos, "'transmute' expects exactly 2 arguments, got %d", len(e.args))
				return nil
			}
			target: types.ID = types.INVALID
			target_ok := false
			if e.args[0].type_expr != nil && e.args[0].type_expr.kind == .Type_Of_Expr && e.args[0].type_expr.array_len_expr != nil {
				tof_val := check_expr(c, e.args[0].type_expr.array_len_expr, false)
				if tof_val == nil {
					return nil
				}
				target = tof_val.type
				target_ok = true
			} else {
				target, target_ok = resolve_type_arg(&c.program.types, e.args[0], c.diags, "transmute")
			}
			if !target_ok {
				return nil
			}
			arg := check_expr(c, e.args[1], false)
			if arg == nil {
				return nil
			}
			// Ref loop variables (&p in for &p in slice) auto-deref to values.
			if arg.kind == .Local && arg.local >= 0 && arg.local < len(c.procedure.locals) && c.procedure.locals[arg.local].is_ref && types.kind_of(&c.program.types, arg.type) == .Pointer {
				deref_tr := new_expr(c)
				deref_tr.kind = .Deref
				deref_tr.pos = arg.pos
				deref_tr.left = arg
				deref_tr.type = types.elem_of(&c.program.types, arg.type)
				arg = deref_tr
			}
			ak := types.kind_of(&c.program.types, arg.type)
			tk := types.kind_of(&c.program.types, target)
			valid_k := proc(k: types.Kind) -> bool {
				return types.is_integer_kind(k) || k == .Bool || (k == .F16 || k == .F32 || k == .F64) || k == .CString || k == .Pointer || k == .Multi_Pointer || k == .Procedure || k == .Rawptr || k == .Typeid || k == .Array || k == .Simd || k == .Context || k == .String || k == .Slice || k == .Struct || k == .Union || k == .Dynamic || k == .Any || k == .Map || k == .Bit_Set || k == .Complex64 || k == .Complex128 || k == .Quaternion64 || k == .Quaternion128 || k == .Quaternion256 || k == .Matrix || k == .Soa
			}
			if !valid_k(ak) || !valid_k(tk) {
				diag.add(c.diags, e.pos, "'transmute' requires scalar source and destination types, got %s and %s", type_name(&c.program.types, arg.type), type_name(&c.program.types, target))
				return nil
			}
			if types.size_of(&c.program.types, arg.type) != types.size_of(&c.program.types, target) && ak != .Map && tk != .Map {
				an := type_name(&c.program.types, arg.type)
				tn := type_name(&c.program.types, target)
				is_f16_patt := (types.size_of(&c.program.types, arg.type) == 2 || types.size_of(&c.program.types, target) == 2) && ((ak == .F16 || ak == .F32 || ak == .F64) || (tk == .F16 || tk == .F32 || tk == .F64))
				if !is_f16_patt && !strings_contains(an, "float16") && !strings_contains(tn, "float16") && !strings_contains(an, "f16") && !strings_contains(tn, "f16") && !types.is_distinct(&c.program.types, arg.type) && !types.is_distinct(&c.program.types, target) {
diag.add(c.diags, e.pos, "'transmute' requires source and destination types of the same size, got %s and %s", type_name(&c.program.types, arg.type), type_name(&c.program.types, target))
					return nil
				}
			}
			out := new_expr(c)
			out.kind = .Transmute
			out.type = target
			out.pos = e.pos
			out.left = arg
			return out
		}
		if callee_index < 0 && e.name == "assert" {
			if len(e.args) < 1 || len(e.args) > 3 {
				diag.add(c.diags, e.pos, "'assert' expects 1 to 3 arguments, got %d", len(e.args))
				return nil
			}
			if len(e.args) > 2 {
				for extra_a in e.args[2:] {
					_ = check_expr(c, extra_a, false)
				}
			}
			cond := check_expr(c, e.args[0], false)
			if cond == nil {
				return nil
			}
			if cond.type != types.BOOL && !is_b8_type(&c.program.types, cond.type) {
				diag.add(c.diags, e.args[0].pos, "assert condition must be 'bool', got %s", type_name(&c.program.types, cond.type))
				return nil
			}
			msg: ^checked.Expr = nil
			if len(e.args) >= 2 {
				for ai_assert in 1 ..< len(e.args) {
					an_assert := ""
					if e.arg_names != nil && ai_assert < len(e.arg_names) {
						an_assert = e.arg_names[ai_assert]
					}
					if an_assert == "loc" {
						_ = check_expr(c, e.args[ai_assert], false)
						continue
					}
					if msg != nil {
						_ = check_expr(c, e.args[ai_assert], false)
						continue
					}
					msg = check_expr(c, e.args[ai_assert], false)
					if msg == nil {
						return nil
					}
					if msg.type != types.STRING && msg.kind != .String_Literal {
						diag.add(c.diags, e.args[ai_assert].pos, "assert message must be a string, got %s", type_name(&c.program.types, msg.type))
						return nil
					}
				}
			}
			out := new_expr(c)
			out.kind = .Assert
			out.type = types.VOID
			out.pos = e.pos
			out.left = cond
			out.right = msg
			return out
		}
		if callee_index < 0 && e.name == "panic" {
			if len(e.args) < 1 || len(e.args) > 2 {
				diag.add(c.diags, e.pos, "'panic' expects 1 or 2 arguments, got %d", len(e.args))
				return nil
			}
			if len(e.args) > 1 {
				for extra_a in e.args[1:] {
					_ = check_expr(c, extra_a, false)
				}
			}
			msg := check_expr(c, e.args[0], false)
			if msg == nil {
				return nil
			}
			if msg.type != types.STRING && msg.kind != .String_Literal {
diag.add(c.diags, e.args[0].pos, "panic message must be a string, got %s", type_name(&c.program.types, msg.type))
				return nil
			}
			out := new_expr(c)
			out.kind = .Panic
			out.type = types.VOID
			out.pos = e.pos
			out.left = msg
			return out
		}
		if callee_index < 0 && call_cb == "panic_contextless" {
			msg_text_pc := "panic"
			msg_expr_pc: ^checked.Expr = nil
			if len(e.args) > 0 {
				msg_expr_pc = check_expr(c, e.args[0], false)
				if msg_expr_pc != nil && msg_expr_pc.kind == .String_Literal {
					out_pc := new_expr(c)
					out_pc.kind = .Panic
					out_pc.type = types.VOID
					out_pc.pos = e.pos
					out_pc.left = msg_expr_pc
					for extra_pc in e.args[1:] {
						_ = check_expr(c, extra_pc, false)
					}
					return out_pc
				}
			}
			out_pc2 := new_expr(c)
			out_pc2.kind = .Panic
			out_pc2.type = types.VOID
			out_pc2.pos = e.pos
			lit_pc := new_expr(c)
			lit_pc.kind = .String_Literal
			lit_pc.type = types.STRING
			lit_pc.pos = e.pos
			lit_pc.string_bytes = make([]u8, len(msg_text_pc))
			copy(lit_pc.string_bytes, msg_text_pc)
			out_pc2.left = lit_pc
			return out_pc2
		}
		if callee_index < 0 && (call_cb == "unreachable" || call_cb == "unimplemented" || call_cb == "unimplemented_contextless") {
			msg_text := "unreachable" if call_cb == "unreachable" else "not yet implemented"
			for extra_a in e.args {
				_ = check_expr(c, extra_a, false)
			}
			out := new_expr(c)
			out.kind = .Panic
			out.type = types.VOID
			out.pos = e.pos
			lit := new_expr(c)
			lit.kind = .String_Literal
			lit.type = types.STRING
			lit.pos = e.pos
			lit.string_bytes = make([]u8, len(msg_text))
			copy(lit.string_bytes, msg_text)
			out.left = lit
			return out
		}
		if callee_index < 0 && (call_cb == "assert_contextless" || call_cb == "ensure" || call_cb == "ensure_contextless") {
			if len(e.args) < 1 {
				diag.add(c.diags, e.pos, "'%s' expects at least 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			cond := check_expr(c, e.args[0], false)
			if cond == nil {
				return nil
			}
			if cond.type != types.BOOL && !is_b8_type(&c.program.types, cond.type) {
				diag.add(c.diags, e.args[0].pos, "assert condition must be 'bool', got %s", type_name(&c.program.types, cond.type))
				return nil
			}
			if len(e.args) > 2 {
				for extra_a in e.args[2:] {
					_ = check_expr(c, extra_a, false)
				}
			}
			msg: ^checked.Expr = nil
			if len(e.args) >= 2 {
				msg = check_expr(c, e.args[1], false)
				if msg == nil {
					return nil
				}
			}
			out := new_expr(c)
			out.kind = .Assert
			out.type = types.VOID
			out.pos = e.pos
			out.left = cond
			out.right = msg
			return out
		}
		if callee_index < 0 && (call_cb == "real" || call_cb == "imag" || call_cb == "jmag" || call_cb == "kmag") {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			if arg.kind == .Local && arg.local >= 0 && arg.local < len(c.procedure.locals) && c.procedure.locals[arg.local].is_ref && types.kind_of(&c.program.types, arg.type) == .Pointer {
				deref_arg := new_expr(c)
				deref_arg.kind = .Deref
				deref_arg.pos = arg.pos
				deref_arg.left = arg
				deref_arg.type = types.elem_of(&c.program.types, arg.type)
				arg = deref_arg
			}
			arg_kind := types.kind_of(&c.program.types, arg.type)
			if !types.is_complex(&c.program.types, arg.type) && arg_kind != .Quaternion64 && arg_kind != .Quaternion128 && arg_kind != .Quaternion256 {
				diag.add(c.diags, e.pos, "'%s' requires a complex argument, got %s", e.name, type_name(&c.program.types, arg.type))
				return nil
			}
			out := new_expr(c)
			out.kind = .Component
			out.pos = e.pos
			out.left = arg
			out.or_index = 0 if call_cb == "real" else 1 if call_cb == "imag" else 2 if call_cb == "jmag" else 3
			out.type = types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, arg.type))
			return out
		}
		if callee_index < 0 && call_cb == "conj" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'conj' expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			if arg.kind == .Local && arg.local >= 0 && arg.local < len(c.procedure.locals) && c.procedure.locals[arg.local].is_ref && types.kind_of(&c.program.types, arg.type) == .Pointer {
				deref_arg := new_expr(c)
				deref_arg.kind = .Deref
				deref_arg.pos = arg.pos
				deref_arg.left = arg
				deref_arg.type = types.elem_of(&c.program.types, arg.type)
				arg = deref_arg
			}
			ncomp_cj := 0
			if types.is_complex(&c.program.types, arg.type) {
				ncomp_cj = 2
			} else if types.is_quaternion(&c.program.types, arg.type) {
				ncomp_cj = 4
			} else {
				diag.add(c.diags, e.pos, "'conj' requires a complex or quaternion argument, got %s", type_name(&c.program.types, arg.type))
				return nil
			}
			elem_cj := types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, arg.type))
			out := new_expr(c)
			out.kind = .Complex_Construct
			out.pos = e.pos
			out.type = arg.type
			out.args = make([]^checked.Expr, ncomp_cj)
			for ci_cj in 0 ..< ncomp_cj {
				comp_cj := new_expr(c)
				comp_cj.kind = .Component
				comp_cj.pos = e.pos
				comp_cj.left = arg
				comp_cj.or_index = ci_cj
				comp_cj.type = elem_cj
				if ci_cj == 0 {
					out.args[ci_cj] = comp_cj
				} else {
					neg_cj := new_expr(c)
					neg_cj.kind = .Unary
					neg_cj.unary_op = .Neg
					neg_cj.pos = e.pos
					neg_cj.type = elem_cj
					neg_cj.left = comp_cj
					out.args[ci_cj] = neg_cj
				}
			}
			return out
		}
		if callee_index < 0 && call_cb == "make" {
			if len(e.args) < 1 || len(e.args) > 5 {
				diag.add(c.diags, e.pos, "'make' expects a type and optional length/capacity/allocator arguments, got %d", len(e.args))
				return nil
			}
			target, target_ok := resolve_type_arg(&c.program.types, e.args[0], c.diags, "make")
			if !target_ok {
				return nil
			}
			tk := types.kind_of(&c.program.types, target)
			if tk != .Slice && tk != .Dynamic && tk != .Map && tk != .Multi_Pointer && !(tk == .Soa && (types.info_of(&c.program.types, target).soa_kind == 2 || types.info_of(&c.program.types, target).soa_kind == 3)) {
				diag.add(c.diags, e.pos, "'make' expects a slice, dynamic array, or map type, got %s", type_name(&c.program.types, target))
				return nil
			}
			if (tk == .Slice || tk == .Multi_Pointer || (tk == .Soa && types.info_of(&c.program.types, target).soa_kind == 2)) && len(e.args) < 2 {
				diag.add(c.diags, e.pos, "'make' for a slice expects a length argument")
				return nil
			}
			out := new_expr(c)
			out.kind = .Make
			out.type = target
			out.pos = e.pos
			out.or_index = 1
			alloc_tid := types.find_by_suffix(&c.program.types, "$Allocator")
			cl_tid := types.find_by_suffix(&c.program.types, "$Source_Code_Location")
			alloc_checked_mk: ^checked.Expr = nil
			slot := 0
			for ai_mk in 1 ..< len(e.args) {
				aname_mk := ""
				if ai_mk < len(e.arg_names) {
					aname_mk = e.arg_names[ai_mk]
				}
				if aname_mk == "allocator" {
					saved_exp_mk := c.expected_type
					if alloc_tid != types.INVALID {
						c.expected_type = alloc_tid
					}
					val_alloc_mk := check_expr(c, e.args[ai_mk], false)
					c.expected_type = saved_exp_mk
					if val_alloc_mk == nil {
						return nil
					}
					if val_alloc_mk.kind == .Nil_Literal && alloc_tid != types.INVALID {
						val_alloc_mk.type = alloc_tid
					}
					alloc_checked_mk = val_alloc_mk
					continue
				}
				val_mk := check_expr(c, e.args[ai_mk], false)
				if val_mk == nil {
					return nil
				}
				is_alloc_mk := (alloc_tid != types.INVALID && (val_mk.type == alloc_tid || is_allocator_compatible_type(&c.program.types, val_mk.type, alloc_tid))) || (aname_mk == "allocator" && (alloc_tid == types.INVALID || val_mk.kind == .Nil_Literal))
				is_loc_mk := aname_mk == "loc" || val_mk.type == types.CALLER_LOCATION || (cl_tid != types.INVALID && val_mk.type == cl_tid)
				if is_alloc_mk {
					alloc_checked_mk = val_mk
					continue
				}
				if is_loc_mk {
					continue
				}
				if aname_mk == "cap" || aname_mk == "capacity" {
					if val_mk.type != types.INT {
						if types.is_integer(&c.program.types, val_mk.type) {
							saved_mk := val_mk^
							boxed_mk := new_expr(c)
							boxed_mk^ = saved_mk
							val_mk.kind = .Conversion
							val_mk.type = types.INT
							val_mk.left = boxed_mk
							val_mk.right = nil
							val_mk.args = nil
						} else {
							diag.add(c.diags, e.args[ai_mk].pos, "'make' capacity must be 'int', got %s", type_name(&c.program.types, val_mk.type))
							return nil
						}
					}
					out.right = val_mk
					slot = 2
				} else {
					if val_mk.type != types.INT {
						if types.is_integer(&c.program.types, val_mk.type) {
							saved_mk := val_mk^
							boxed_mk := new_expr(c)
							boxed_mk^ = saved_mk
							val_mk.kind = .Conversion
							val_mk.type = types.INT
							val_mk.left = boxed_mk
							val_mk.right = nil
							val_mk.args = nil
						} else {
							diag.add(c.diags, e.args[ai_mk].pos, "'make' length/capacity must be 'int', got %s", type_name(&c.program.types, val_mk.type))
							return nil
						}
					}
					if slot == 0 || aname_mk == "len" {
						out.left = val_mk
						slot = 1
					} else {
						out.right = val_mk
						slot = 2
					}
				}
			}
			if alloc_checked_mk != nil {
				out.args = make([]^checked.Expr, 1)
				out.args[0] = alloc_checked_mk
			}
			if tk == .Slice && out.left == nil {
				diag.add(c.diags, e.pos, "'make' for a slice expects a length argument")
				return nil
			}
			return out
		}
		if callee_index < 0 && call_cb == "auto_cast" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'auto_cast' expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			inner_ac := check_expr(c, e.args[0], false)
			if inner_ac != nil && c.expected_type != types.INVALID && inner_ac.type != c.expected_type {
				if !coerce_expr(c, inner_ac, c.expected_type) {
					conv_ac := new_expr(c)
					conv_ac.kind = .Conversion
					conv_ac.type = c.expected_type
					conv_ac.pos = e.pos
					conv_ac.left = inner_ac
					return conv_ac
				}
			}
			return inner_ac
		}
		if callee_index < 0 && call_cb == "make_slice" {
			if len(e.args) < 2 {
				diag.add(c.diags, e.pos, "'make_slice' expects a type and a length argument")
				return nil
			}
			target_ms, target_ms_ok := resolve_type_arg(&c.program.types, e.args[0], c.diags, "make_slice")
			if !target_ms_ok {
				return nil
			}
			if types.kind_of(&c.program.types, target_ms) != .Slice {
				diag.add(c.diags, e.pos, "'make_slice' expects a slice type, got %s", type_name(&c.program.types, target_ms))
				return nil
			}
			len_checked: ^checked.Expr = nil
			cap_checked: ^checked.Expr = nil
			alloc_checked_ms: ^checked.Expr = nil
			alloc_tid_ms := types.find_by_suffix(&c.program.types, "$Allocator")
			cl_tid_ms := types.find_by_suffix(&c.program.types, "$Source_Code_Location")
			pos_index := 0
			for a, ai in e.args[1:] {
				aname_ms: string = ""
				if ai + 1 < len(e.arg_names) {
					aname_ms = e.arg_names[ai + 1]
				}
				if aname_ms == "allocator" {
					saved_exp_ms := c.expected_type
					if alloc_tid_ms != types.INVALID {
						c.expected_type = alloc_tid_ms
					}
					av_ms := check_expr(c, a, false)
					c.expected_type = saved_exp_ms
					if av_ms == nil {
						return nil
					}
					if av_ms.kind == .Nil_Literal && alloc_tid_ms != types.INVALID {
						av_ms.type = alloc_tid_ms
					}
					alloc_checked_ms = av_ms
					continue
				}
				val_ms := check_expr(c, a, false)
				if val_ms == nil {
					return nil
				}
				is_alloc_ms := (alloc_tid_ms != types.INVALID && (val_ms.type == alloc_tid_ms || is_allocator_compatible_type(&c.program.types, val_ms.type, alloc_tid_ms))) || (aname_ms == "allocator" && (alloc_tid_ms == types.INVALID || val_ms.kind == .Nil_Literal))
				is_loc_ms := aname_ms == "loc" || val_ms.type == types.CALLER_LOCATION || (cl_tid_ms != types.INVALID && val_ms.type == cl_tid_ms)
				if is_alloc_ms {
					alloc_checked_ms = val_ms
					continue
				}
				if is_loc_ms {
					continue
				}
				target_slot := 0
				if aname_ms == "len" {
					target_slot = 1
				} else if aname_ms == "cap" {
					target_slot = 2
				} else {
					if pos_index == 0 {
						target_slot = 1
						pos_index = 1
					} else if pos_index == 1 {
						target_slot = 2
						pos_index = 2
					} else {
						diag.add(c.diags, a.pos, "too many arguments to 'make_slice'")
						return nil
					}
				}
				if aname_ms == "cap" {
					pos_index = 2
				}
				if val_ms.type != types.INT {
					if types.is_integer(&c.program.types, val_ms.type) {
						saved_ms := val_ms^
						boxed_ms := new_expr(c)
						boxed_ms^ = saved_ms
						val_ms.kind = .Conversion
						val_ms.type = types.INT
						val_ms.left = boxed_ms
						val_ms.right = nil
						val_ms.args = nil
					} else if target_slot == 1 {
						diag.add(c.diags, a.pos, "'make_slice' length must be 'int', got %s", type_name(&c.program.types, val_ms.type))
						return nil
					} else {
						diag.add(c.diags, a.pos, "'make_slice' capacity must be 'int', got %s", type_name(&c.program.types, val_ms.type))
						return nil
					}
				}
				if target_slot == 1 {
					len_checked = val_ms
				} else {
					cap_checked = val_ms
				}
			}
			if len_checked == nil {
				diag.add(c.diags, e.pos, "'make_slice' expects a length argument")
				return nil
			}
			out := new_expr(c)
			out.kind = .Make
			out.type = target_ms
			out.pos = e.pos
			out.or_index = 1
			out.left = len_checked
			out.right = cap_checked
			if alloc_checked_ms != nil {
				out.args = make([]^checked.Expr, 1)
				out.args[0] = alloc_checked_ms
			}
			return out
		}
		if callee_index < 0 && call_cb == "new" {
			if len(e.args) < 1 || len(e.args) > 3 {
				diag.add(c.diags, e.pos, "'new' expects a type argument and optional allocator/location arguments, got %d", len(e.args))
				return nil
			}
			target, target_ok := resolve_type_arg(&c.program.types, e.args[0], c.diags, "new")
			if !target_ok {
				return nil
			}
			alloc_tid_new := types.find_by_suffix(&c.program.types, "$Allocator")
			cl_tid_new := types.find_by_suffix(&c.program.types, "$Source_Code_Location")
			alloc_checked_new: ^checked.Expr = nil
			for extra_new, nei in e.args[1:] {
				aname_new := ""
				if nei + 1 < len(e.arg_names) {
					aname_new = e.arg_names[nei + 1]
				}
				if aname_new == "allocator" {
					saved_exp_new := c.expected_type
					if alloc_tid_new != types.INVALID {
						c.expected_type = alloc_tid_new
					}
					av_new := check_expr(c, extra_new, false)
					c.expected_type = saved_exp_new
					if av_new == nil {
						return nil
					}
					if av_new.kind == .Nil_Literal && alloc_tid_new != types.INVALID {
						av_new.type = alloc_tid_new
					}
					alloc_checked_new = av_new
					continue
				}
				val_new := check_expr(c, extra_new, false)
				if val_new == nil {
					return nil
				}
				is_alloc_new := (alloc_tid_new != types.INVALID && (val_new.type == alloc_tid_new || is_allocator_compatible_type(&c.program.types, val_new.type, alloc_tid_new))) || (aname_new == "allocator" && (alloc_tid_new == types.INVALID || val_new.kind == .Nil_Literal))
				is_loc_new := aname_new == "loc" || val_new.type == types.CALLER_LOCATION || (cl_tid_new != types.INVALID && val_new.type == cl_tid_new)
				if is_alloc_new {
					alloc_checked_new = val_new
				} else if !is_loc_new {
					diag.add(c.diags, extra_new.pos, "unexpected argument to 'new'")
					return nil
				}
			}
			out := new_expr(c)
			out.kind = .New_Alloc
			out.type = types.add_pointer(&c.program.types, target)
			out.pos = e.pos
			if alloc_checked_new != nil {
				out.args = make([]^checked.Expr, 1)
				out.args[0] = alloc_checked_new
			}
			return out
		}
		if callee_index < 0 && (call_cb == "delete" || call_cb == "free") {
			if len(e.args) < 1 || len(e.args) > 3 {
				diag.add(c.diags, e.pos, "'%s' expects a pointer and optional allocator/location arguments, got %d", e.name, len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			ak := types.kind_of(&c.program.types, arg.type)
			ok_arg := false
			if call_cb == "delete" {
				if ak == .Pointer && arg.kind == .Local && arg.local >= 0 && arg.local < len(c.procedure.locals) && c.procedure.locals[arg.local].is_ref {
					pte := types.elem_of(&c.program.types, arg.type)
					pk := types.kind_of(&c.program.types, pte)
					if pk == .Slice || pk == .Dynamic || pk == .String || pk == .CString || pk == .Map || (pk == .Soa && (types.info_of(&c.program.types, strip_distinct_id(&c.program.types, pte)).soa_kind == 3 || types.info_of(&c.program.types, strip_distinct_id(&c.program.types, pte)).soa_kind == 2)) {
						arg_deref := new_expr(c)
						arg_deref.kind = .Deref
						arg_deref.pos = arg.pos
						arg_deref.left = arg
						arg_deref.type = pte
						arg = arg_deref
						ak = pk
					}
				}
				ok_arg = ak == .Slice || ak == .Dynamic || ak == .String || ak == .CString || ak == .Map || (ak == .Soa && (types.info_of(&c.program.types, strip_distinct_id(&c.program.types, arg.type)).soa_kind == 3 || types.info_of(&c.program.types, strip_distinct_id(&c.program.types, arg.type)).soa_kind == 2))
			} else {
				ok_arg = ak == .Pointer || ak == .Multi_Pointer || ak == .Rawptr
			}
			if !ok_arg {
				diag.add(c.diags, e.args[0].pos, "'%s' cannot be used with %s", e.name, type_name(&c.program.types, arg.type))
				return nil
			}
			alloc_tid_fr := types.find_by_suffix(&c.program.types, "$Allocator")
			cl_tid_fr := types.find_by_suffix(&c.program.types, "$Source_Code_Location")
			alloc_checked_fr: ^checked.Expr = nil
			for extra_f, fei in e.args[1:] {
				aname_fr := ""
				if fei + 1 < len(e.arg_names) {
					aname_fr = e.arg_names[fei + 1]
				}
				if aname_fr == "allocator" {
					saved_exp_fr := c.expected_type
					if alloc_tid_fr != types.INVALID {
						c.expected_type = alloc_tid_fr
					}
					av_fr := check_expr(c, extra_f, false)
					c.expected_type = saved_exp_fr
					if av_fr == nil {
						return nil
					}
					if av_fr.kind == .Nil_Literal && alloc_tid_fr != types.INVALID {
						av_fr.type = alloc_tid_fr
					}
					alloc_checked_fr = av_fr
					continue
				}
				val_fr := check_expr(c, extra_f, false)
				if val_fr == nil {
					return nil
				}
				is_alloc_fr := (alloc_tid_fr != types.INVALID && (val_fr.type == alloc_tid_fr || is_allocator_compatible_type(&c.program.types, val_fr.type, alloc_tid_fr))) || (aname_fr == "allocator" && (alloc_tid_fr == types.INVALID || val_fr.kind == .Nil_Literal))
				is_loc_fr := aname_fr == "loc" || val_fr.type == types.CALLER_LOCATION || (cl_tid_fr != types.INVALID && val_fr.type == cl_tid_fr)
				if is_alloc_fr {
					alloc_checked_fr = val_fr
				} else if !is_loc_fr {
					diag.add(c.diags, extra_f.pos, "unexpected argument to '%s'", call_cb)
					return nil
				}
			}
			out := new_expr(c)
			out.kind = .Free
			out.type = types.RAWPTR
			if ae_fr := types.find_by_suffix(&c.program.types, "$Allocator_Error"); ae_fr != types.INVALID {
				out.type = ae_fr
			}
			out.pos = e.pos
			out.left = arg
			if alloc_checked_fr != nil {
				out.args = make([]^checked.Expr, 1)
				out.args[0] = alloc_checked_fr
			}
			return out
		}
		if callee_index < 0 && call_cb == "delete_key" {
			if len(e.args) != 2 {
				diag.add(c.diags, e.pos, "'delete_key' expects exactly 2 arguments, got %d", len(e.args))
				return nil
			}
			target := check_expr(c, e.args[0], false)
			if target == nil {
				return nil
			}
			if target.kind != .Address_Of || types.kind_of(&c.program.types, types.elem_of(&c.program.types, target.type)) != .Map {
				diag.add(c.diags, e.args[0].pos, "'delete_key' expects a pointer to a map")
				return nil
			}
			key := check_expr(c, e.args[1], false)
			if key == nil {
				return nil
			}
			map_type := types.elem_of(&c.program.types, target.type)
			key_type := types.info_of(&c.program.types, map_type).key_elem
			if !coerce_expr(c, key, key_type) {
				diag.add(c.diags, e.args[1].pos, "map key has type %s, expected %s", type_name(&c.program.types, key.type), type_name(&c.program.types, key_type))
				return nil
			}
			out := new_expr(c)
			out.kind = .Clear
			out.or_index = 1
			out.type = types.VOID
			out.pos = e.pos
			out.left = target.left
			out.args = make([]^checked.Expr, 1)
			out.args[0] = key
			return out
		}
		if callee_index < 0 && (call_cb == "swizzle" || call_cb == "shuffle" || call_cb == "simd_swizzle" || call_cb == "simd_shuffle") {
			is_swizzle := call_cb == "swizzle" || call_cb == "simd_swizzle"
			min_args := 3
			if len(e.args) < min_args {
				diag.add(c.diags, e.pos, "'%s' expects at least %d arguments, got %d", e.name, min_args, len(e.args))
				return nil
			}
			first := check_expr(c, e.args[0], false)
			if first == nil {
				return nil
			}
			first_kind := types.kind_of(&c.program.types, first.type)
			if is_swizzle {
				if first_kind != .Simd && first_kind != .Array {
					diag.add(c.diags, e.args[0].pos, "'%s' operand must be a #simd or array type, got %s", e.name, type_name(&c.program.types, first.type))
					return nil
				}
			} else if first_kind != .Simd {
				diag.add(c.diags, e.args[0].pos, "'%s' operand must be a #simd type, got %s", e.name, type_name(&c.program.types, first.type))
				return nil
			}
			second: ^checked.Expr = nil
			total_lanes := types.info_of(&c.program.types, first.type).array_len
			idx_start := 1
			if !is_swizzle {
				second = check_expr(c, e.args[1], false)
				if second == nil {
					return nil
				}
				if !types.is_simd(&c.program.types, second.type) || types.elem_of(&c.program.types, second.type) != types.elem_of(&c.program.types, first.type) {
					diag.add(c.diags, e.args[1].pos, "'shuffle' operands must be #simd types with matching element types")
					return nil
				}
				total_lanes += types.info_of(&c.program.types, second.type).array_len
				idx_start = 2
			}
			indices := make([dynamic]int, 0, len(e.args) - idx_start)
			defer delete(indices)
			for ai in idx_start ..< len(e.args) {
				idx_expr := check_expr(c, e.args[ai], false)
				if idx_expr == nil {
					return nil
				}
				iv := 0
				iv_ok := false
				if idx_expr.kind == .Int_Literal && types.is_integer(&c.program.types, idx_expr.type) {
					iv = int(i64(idx_expr.int_value))
					iv_ok = true
				} else if c.const_env != nil {
					if cv_idx, cv_idx_ok := const_eval_expr(c.const_env, e.args[ai], false); cv_idx_ok && types.is_integer(&c.program.types, cv_idx.type) {
						iv = int(i64(cv_idx.int_value))
						iv_ok = true
					}
				}
				if !iv_ok {
					diag.add(c.diags, e.args[ai].pos, "'%s' indices must be integer literals", e.name)
					return nil
				}
				if iv < 0 || iv >= total_lanes {
					diag.add(c.diags, e.args[ai].pos, "'%s' index %d out of range 0..< %d", e.name, iv, total_lanes)
					return nil
				}
				append(&indices, iv)
			}
			out := new_expr(c)
			out.pos = e.pos
			out.indices = make([]int, len(indices))
			copy(out.indices, indices[:])
			if is_swizzle {
				elem := types.elem_of(&c.program.types, first.type)
				if len(indices) < 2 {
					diag.add(c.diags, e.pos, "'swizzle' expects at least 2 indices, got %d", len(indices))
					return nil
				}
				if first_kind == .Simd {
					if len(indices) & (len(indices) - 1) != 0 {
						diag.add(c.diags, e.pos, "'swizzle' with a #simd vector must have a power of two indices, got %d", len(indices))
						return nil
					}
					if len(indices) > 64 {
						diag.add(c.diags, e.pos, "'swizzle' constructs a #simd vector beyond the maximum element count of 64, got %d", len(indices))
						return nil
					}
					out.kind = .Swizzle
					out.type = types.add_simd(&c.program.types, elem, len(indices))
					out.args = make([]^checked.Expr, 1)
					out.args[0] = first
				} else {
					out.kind = .Swizzle
					if len(indices) == total_lanes {
						out.type = first.type
					} else {
						out.type = types.add_array(&c.program.types, elem, len(indices))
					}
					out.args = make([]^checked.Expr, 1)
					out.args[0] = first
				}
			} else {
				elem := types.elem_of(&c.program.types, first.type)
				if len(indices) < 1 || len(indices) & (len(indices) - 1) != 0 {
					diag.add(c.diags, e.pos, "'%s' must have a power of two index arguments, got %d", e.name, len(indices))
					return nil
				}
				if len(indices) > 64 {
					diag.add(c.diags, e.pos, "'%s' constructs a #simd vector beyond the maximum element count of 64, got %d", e.name, len(indices))
					return nil
				}
				out.kind = .Shuffle
				out.type = types.add_simd(&c.program.types, elem, len(indices))
				out.args = make([]^checked.Expr, 2)
				out.args[0] = first
				out.args[1] = second
			}
			return out
		}
		if callee_index < 0 && call_cb == "TEMP_ALLOCATOR_GUARD" {
			aid := types.find_by_suffix(&c.program.types, "$Allocator")
			if aid == types.INVALID {
				aid = types.find_named(&c.program.types, "Allocator")
			}
			if aid == types.INVALID {
diag.add(c.diags, e.pos, "undeclared procedure '%s'", e.name)
				return nil
			}
			for a in e.args {
				saved_gd := len(c.diags.items)
				_ = check_expr(c, a, false)
				resize(&c.diags.items, saved_gd)
			}
			out := new_expr(c)
			out.kind = .Struct_Literal
			out.pos = e.pos
			out.type = aid
			return out
		}
		if callee_index < 0 && call_cb == "type_soa_field_sizes" && len(e.args) == 1 {
			scratch_sf: diag.List
			tid_sf, tid_sf_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_sf, "type_soa_field_sizes")
			diag.destroy(&scratch_sf)
			if tid_sf_ok {
				fc_sf := 0
				if fc_h, fc_h_ok := soa_elem_field_count(&c.program.types, tid_sf); fc_h_ok { fc_sf = fc_h }
				arr_t := types.add_array(&c.program.types, types.INT, fc_sf)
				lit_sf := new_expr(c)
				lit_sf.kind = .Array_Literal
				lit_sf.type = arr_t
				lit_sf.pos = e.pos
				// Populate the actual field sizes (struct fields, or the
				// element size repeated per lane for array elements).
				{
					sid_sf := tid_sf
					for sid_sf != types.INVALID && (types.kind_of(&c.program.types, sid_sf) == .Soa || types.kind_of(&c.program.types, sid_sf) == .Soa_Pointer || types.kind_of(&c.program.types, sid_sf) == .Pointer || types.is_distinct(&c.program.types, sid_sf)) {
						sid_sf = types.elem_of(&c.program.types, sid_sf)
					}
					if sid_sf != types.INVALID && fc_sf > 0 {
						lit_sf.args = make([]^checked.Expr, fc_sf)
						sk_sf := types.kind_of(&c.program.types, sid_sf)
						if sk_sf == .Struct {
							fdata_sf := types.struct_data(&c.program.types, sid_sf)
							for fi_sf in 0 ..< fc_sf {
								sz_node_sf := new_expr(c)
								sz_node_sf.kind = .Int_Literal
								sz_node_sf.pos = e.pos
								sz_node_sf.type = types.INT
								sz_node_sf.int_value = u64(types.size_of(&c.program.types, fdata_sf.fields[fi_sf].type))
								lit_sf.args[fi_sf] = sz_node_sf
							}
						} else {
							esz_sf := types.size_of(&c.program.types, types.elem_of(&c.program.types, sid_sf))
							for fi_sf in 0 ..< fc_sf {
								sz_node_sf := new_expr(c)
								sz_node_sf.kind = .Int_Literal
								sz_node_sf.pos = e.pos
								sz_node_sf.type = types.INT
								sz_node_sf.int_value = u64(esz_sf)
								lit_sf.args[fi_sf] = sz_node_sf
							}
						}
					}
				}
				out_sf := new_expr(c)
				out_sf.kind = .Address_Of
				out_sf.pos = e.pos
				out_sf.left = lit_sf
				out_sf.type = types.add_pointer(&c.program.types, arr_t)
				return out_sf
			}
		}
		if callee_index < 0 && call_cb == "type_fixed_capacity_dynamic_array_len_offset" && len(e.args) == 1 {
			scratch_lo: diag.List
			tid_lo, tid_lo_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_lo, "type_fixed_capacity_dynamic_array_len_offset")
			diag.destroy(&scratch_lo)
			if tid_lo_ok {
				off_lo := -1
				kind_lo := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, tid_lo))
				if kind_lo == .Soa && types.info_of(&c.program.types, strip_distinct_id(&c.program.types, tid_lo)).soa_kind == 4 {
					off_lo = types.size_of(&c.program.types, tid_lo) - 8
				} else if kind_lo == .Dynamic && types.info_of(&c.program.types, strip_distinct_id(&c.program.types, tid_lo)).is_fixed_cap {
					off_lo = types.fixed_cap_len_offset(&c.program.types, types.elem_of(&c.program.types, tid_lo), types.info_of(&c.program.types, strip_distinct_id(&c.program.types, tid_lo)).array_len)
				}
				if off_lo >= 0 {
					out_lo := new_expr(c)
					out_lo.kind = .Int_Literal
					out_lo.type = types.INT
					out_lo.pos = e.pos
					out_lo.int_value = u64(off_lo)
					return out_lo
				}
			}
		}
		if callee_index < 0 && call_cb == "type_bit_set_underlying_type" && len(e.args) == 1 {
			scratch_tu: diag.List
			tid_tu, tid_tu_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_tu, "type_bit_set_underlying_type")
			diag.destroy(&scratch_tu)
			if tid_tu_ok {
				under_tu: types.ID = types.U64
				sz_tu := types.size_of(&c.program.types, tid_tu)
				switch sz_tu {
				case 1: under_tu = types.U8
				case 2: under_tu = types.U16
				case 4: under_tu = types.U32
				}
				out := new_expr(c)
				out.kind = .Int_Literal
				out.type = types.TYPEID
				out.pos = e.pos
				out.int_value = u64(under_tu)
				return out
			}
		}
		if callee_index < 0 && (call_cb == "type_elem_type" || call_cb == "type_integer_to_unsigned" || call_cb == "type_unsigned_to_integer" || call_cb == "type_base_type" || call_cb == "type_core_type" || call_cb == "type_bit_set_elem_type" || call_cb == "type_field_type" || call_cb == "type_field_index_of" || call_cb == "type_proc_parameter_count") {
			scratch_tx: diag.List
			var_tx: u64 = 0
			tx_ok := false
			if call_cb == "type_field_type" || call_cb == "type_field_index_of" {
				if len(e.args) == 2 {
					tid_ftx, tid_ftx_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_tx, call_cb)
					fname_tx, fname_tx_ok := string_arg_value(&c.program.types, e.args[1])
					if tid_ftx_ok && fname_tx_ok && types.kind_of(&c.program.types, tid_ftx) == .Struct {
						for fld_tx, fidx_tx in types.struct_data(&c.program.types, tid_ftx).fields {
							if fld_tx.name == fname_tx {
								if call_cb == "type_field_type" {
									var_tx = u64(fld_tx.type)
								} else {
									var_tx = u64(fidx_tx)
								}
								tx_ok = true
								break
							}
						}
					}
				}
			} else if call_cb == "type_proc_parameter_count" {
				if len(e.args) == 1 {
					tid_ptx, tid_ptx_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_tx, call_cb)
					if tid_ptx_ok && types.kind_of(&c.program.types, tid_ptx) == .Procedure {
						var_tx = u64(len(types.proc_data(&c.program.types, tid_ptx).params))
						tx_ok = true
					}
				}
			} else if call_cb == "type_elem_type" || call_cb == "type_integer_to_unsigned" || call_cb == "type_unsigned_to_integer" || call_cb == "type_base_type" || call_cb == "type_core_type" || call_cb == "type_bit_set_elem_type" {
				if len(e.args) == 1 {
					tid_tx, tid_tx_ok := resolve_type_arg(&c.program.types, e, &scratch_tx, call_cb)
					if tid_tx_ok {
						var_tx = u64(tid_tx)
						tx_ok = true
					}
				}
			}
			diag.destroy(&scratch_tx)
			if tx_ok {
				out := new_expr(c)
				out.kind = .Int_Literal
				out.type = types.INT if call_cb == "type_field_index_of" || call_cb == "type_proc_parameter_count" else types.TYPEID
				out.pos = e.pos
				out.int_value = var_tx
				return out
			}
		}
		if callee_index < 0 && call_cb == "type_has_field" && len(e.args) == 2 {
			scratch_hf: diag.List
			tid_hf, tid_hf_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_hf, "type_has_field")
			diag.destroy(&scratch_hf)
			if tid_hf_ok {
				fname_hf, fname_hf_ok := string_arg_value(&c.program.types, e.args[1])
				if fname_hf_ok {
					out := new_expr(c)
					out.kind = .Bool_Literal
					out.type = types.BOOL
					out.pos = e.pos
					out.bool_value = type_has_field_named(&c.program.types, tid_hf, fname_hf)
					return out
				}
			}
			diag.add(c.diags, e.pos, "cannot resolve 'type_has_field' arguments")
			return nil
		}
		if callee_index < 0 && call_cb == "atomic_type_is_lock_free" && len(e.args) == 1 {
			scratch_lf: diag.List
			tid_lf, tid_lf_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_lf, "atomic_type_is_lock_free")
			diag.destroy(&scratch_lf)
			if tid_lf_ok {
				out := new_expr(c)
				out.kind = .Bool_Literal
				out.type = types.BOOL
				out.pos = e.pos
				out.bool_value = types.size_of(&c.program.types, tid_lf) <= 16
				return out
			}
		}
		if callee_index < 0 && (((len(call_cb) >= 8 && call_cb[:8] == "type_is_")) || call_cb == "type_enum_is_contiguous") && len(e.args) == 1 {
			scratch_ti: diag.List
			tid_ti, tid_ti_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_ti, "type_is")
			diag.destroy(&scratch_ti)
			if tid_ti_ok {
				res_ti := type_is_predicate(&c.program.types, call_cb, tid_ti)
				out := new_expr(c)
				out.kind = .Bool_Literal
				out.type = types.BOOL
				out.pos = e.pos
				out.bool_value = res_ti
				return out
			}
		}
		if callee_index < 0 && call_cb == "type_hasher_proc" && len(e.args) == 1 {
			scratch_thp: diag.List
			tid_thp, tid_thp_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_thp, "type_hasher_proc")
			diag.destroy(&scratch_thp)
			if tid_thp_ok {
				out := new_expr(c)
				out.kind = .Proc_Value
				out.callee = -3
				out.or_index = int(tid_thp)
				out.pos = e.pos
				thp_params := [2]types.ID{types.RAWPTR, types.U64}
				thp_rets := [1]types.ID{types.U64}
				out.type = types.add_proc_type(&c.program.types, thp_params[:], thp_rets[:], false, true, types.INVALID, -1, nil)
				return out
			}
			diag.add(c.diags, e.pos, "cannot infer type argument for 'type_hasher_proc'")
			return nil
		}
		if callee_index < 0 && call_cb == "has_target_feature" && len(e.args) == 1 {
			feat_ce: string
			feat_ce_ok := false
			if e.args[0].kind == .String_Literal {
				feat_ce = string(e.args[0].string_bytes)
				feat_ce_ok = true
			} else if e.args[0].kind == .Ident && c.program.types.string_consts != nil {
				if fs_ce, fs_ce_ok := c.program.types.string_consts[e.args[0].name]; fs_ce_ok {
					feat_ce = fs_ce
					feat_ce_ok = true
				}
			} else if c.const_env != nil {
				saved_ce := len(c.diags.items)
				av_ce, av_ce_ok := const_eval_expr(c.const_env, e.args[0], false)
				resize(&c.diags.items, saved_ce)
				if av_ce_ok && (av_ce.type == types.STRING || av_ce.type == types.CSTRING) && av_ce.string_bytes != nil {
					feat_ce = string(av_ce.string_bytes)
					feat_ce_ok = true
				}
			}
			if feat_ce_ok {
				out := new_expr(c)
				out.kind = .Bool_Literal
				out.type = types.BOOL
				out.pos = e.pos
				out.bool_value = target_feature_present(feat_ce)
				return out
			}
		}
		if callee_index < 0 && (call_cb == "constant_log2" || call_cb == "log2") && len(e.args) == 1 {
			if c.const_env != nil {
				saved_cl2 := len(c.diags.items)
				cv_cl2, cv_cl2_ok := const_eval_expr(c.const_env, e, false)
				resize(&c.diags.items, saved_cl2)
				if cv_cl2_ok && types.is_integer(&c.program.types, cv_cl2.type) {
					out := new_expr(c)
					out.kind = .Int_Literal
					out.type = cv_cl2.type
					out.pos = e.pos
					out.int_value = cv_cl2.int_value
					out.int_hi = cv_cl2.int_hi
					return out
				}
			}
			diag.add(c.diags, e.pos, "'%s' requires a compile-time constant argument", call_cb)
			return nil
		}
		if callee_index < 0 && (call_cb == "c_va_start" || call_cb == "c_va_end" || call_cb == "c_va_copy" || call_cb == "c_va_arg") {
			stub_name_va := "__builtin$c_va_start"
			if call_cb == "c_va_end" { stub_name_va = "__builtin$c_va_end" }
			if call_cb == "c_va_copy" { stub_name_va = "__builtin$c_va_copy" }
			if call_cb == "c_va_arg" { stub_name_va = "__builtin$c_va_arg" }
			stub_idx_va := ensure_stub_proc(c, stub_name_va)
			if stub_idx_va < 0 {
				diag.add(c.diags, e.pos, "'%s' expects a C variadic procedure context", call_cb)
				return nil
			}
			out_va := new_expr(c)
			out_va.kind = .Call
			out_va.pos = e.pos
			out_va.callee = stub_idx_va
			if call_cb == "c_va_arg" {
				if len(e.args) != 2 {
					diag.add(c.diags, e.pos, "'c_va_arg' expects exactly 2 arguments, got %d", len(e.args))
					return nil
				}
				a0_va := check_expr(c, e.args[0], false)
				if a0_va == nil { return nil }
				scratch_va: diag.List
				tid_va, tid_va_ok := resolve_type_arg(&c.program.types, e.args[1], &scratch_va, "c_va_arg type")
				diag.destroy(&scratch_va)
				if !tid_va_ok {
					diag.add(c.diags, e.pos, "cannot resolve 'c_va_arg' type argument")
					return nil
				}
				out_va.args = make([]^checked.Expr, 1)
				out_va.args[0] = a0_va
				out_va.type = tid_va
				return out_va
			}
			want_args_va := 2
			if call_cb == "c_va_end" { want_args_va = 1 }
			if len(e.args) != want_args_va {
				diag.add(c.diags, e.pos, "'%s' expects exactly %d argument(s), got %d", call_cb, want_args_va, len(e.args))
				return nil
			}
			out_va.args = make([]^checked.Expr, len(e.args))
			for a_va, ai_va in e.args {
				ca_va := check_expr(c, a_va, false)
				if ca_va == nil { return nil }
				out_va.args[ai_va] = ca_va
			}
			out_va.type = types.VOID
			if call_cb == "c_va_start" {
				gp_va, fp_va := va_fixed_reg_counts(c)
				out_va.or_index = gp_va | (fp_va << 16)
			}
			return out_va
		}
		if callee_index < 0 && (call_cb == "overflow_add" || call_cb == "overflow_sub" || call_cb == "overflow_mul") {
			if len(e.args) != 2 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 2 arguments, got %d", e.name, len(e.args))
				return nil
			}
			oa := check_expr(c, e.args[0], false)
			ob := check_expr(c, e.args[1], false)
			if oa == nil || ob == nil {
				return nil
			}
			if ob.type != oa.type {
				if !coerce_expr(c, ob, oa.type) {
					if ob.type == types.INT && is_const_int_expr(ob) { ob.type = oa.type } else {
						diag.add(c.diags, e.args[1].pos, "'%s' arguments must have the same type, got %s and %s", e.name, type_name(&c.program.types, oa.type), type_name(&c.program.types, ob.type))
						return nil
					}
				}
			}
			out := new_expr(c)
			out.kind = .Overflow_Op
			out.pos = e.pos
			out.type = oa.type
			out.or_index = 0 if call_cb == "overflow_add" else (1 if call_cb == "overflow_sub" else 2)
			out.args = make([]^checked.Expr, 2)
			out.args[0] = oa
			out.args[1] = ob
			return out
		}
		if callee_index < 0 && call_cb == "offset_of_by_string" && len(e.args) == 2 {
			scratch_os2: diag.List
			tid_os2, tid_os2_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_os2, "offset_of_by_string")
			diag.destroy(&scratch_os2)
			if !tid_os2_ok {
				diag.add(c.diags, e.pos, "'offset_of_by_string' expects a struct type")
				return nil
			}
			fname_os2, fname_os2_ok := string_arg_value(&c.program.types, e.args[1])
			if !fname_os2_ok {
				diag.add(c.diags, e.args[1].pos, "'offset_of_by_string' field name must be a string literal")
				return nil
			}
			for fld_os2 in types.struct_data(&c.program.types, tid_os2).fields {
				if fld_os2.name == fname_os2 {
					out := new_expr(c)
					out.kind = .Int_Literal
					out.type = types.INT
					out.pos = e.pos
					out.int_value = u64(fld_os2.offset)
					return out
				}
			}
			if off_pf, _, pf_ok := find_promoted_field(&c.program.types, tid_os2, fname_os2, 0, 0); pf_ok {
				out_pf := new_expr(c)
				out_pf.kind = .Int_Literal
				out_pf.type = types.INT
				out_pf.pos = e.pos
				out_pf.int_value = u64(off_pf)
				return out_pf
			}
			diag.add(c.diags, e.pos, "struct has no field '%s'", fname_os2)
			return nil
		}
		if callee_index < 0 && call_cb == "expect" && len(e.args) == 2 {
			expect_val := check_expr(c, e.args[0], false)
			if expect_val == nil {
				return nil
			}
			_ = check_expr(c, e.args[1], false)
			return expect_val
		}
		if callee_index < 0 && (call_cb == "unlikely" || call_cb == "likely") && len(e.args) == 1 {
			return check_expr(c, e.args[0], false)
		}
		if callee_index < 0 && call_cb == "alloca" && (len(e.args) == 1 || len(e.args) == 2) {
			sz_al := check_expr(c, e.args[0], false)
			if sz_al == nil {
				return nil
			}
			if len(e.args) == 2 {
				_ = check_expr(c, e.args[1], false)
			}
			out := new_expr(c)
			out.kind = .Alloca
			out.type = types.RAWPTR
			out.pos = e.pos
			out.args = make([]^checked.Expr, 1)
			out.args[0] = sz_al
			return out
		}
		if callee_index < 0 && call_cb == "byte_swap" && len(e.args) == 1 {
			arg_bs := check_expr(c, e.args[0], false)
			if arg_bs == nil {
				return nil
			}
			out := new_expr(c)
			out.kind = .Unary
			out.unary_op = .Byte_Swap
			out.pos = e.pos
			out.left = arg_bs
			out.type = arg_bs.type
			return out
		}
		if callee_index < 0 && call_cb == "trap" {
			out := new_expr(c)
			out.kind = .Panic
			out.type = types.VOID
			out.pos = e.pos
			lit := new_expr(c)
			lit.kind = .String_Literal
			lit.type = types.STRING
			lit.pos = e.pos
			lit.string_bytes = make([]u8, 4)
			copy(lit.string_bytes, "trap")
			out.left = lit
			return out
		}
		if callee_index < 0 && (call_cb == "type_map_info" || call_cb == "map_info") {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			map_tid, map_ok := resolve_type_arg(&c.program.types, e.args[0], c.diags, call_cb)
			if !map_ok {
				return nil
			}
			if types.kind_of(&c.program.types, map_tid) != .Map {
				diag.add(c.diags, e.args[0].pos, "'%s' expects a map type, got %s", e.name, type_name(&c.program.types, map_tid))
				return nil
			}
			info_type_mi := types.find_by_suffix(&c.program.types, "$Map_Info")
			if info_type_mi != types.INVALID {
				out := new_expr(c)
				out.kind = .Map_Info
				out.type = types.add_pointer(&c.program.types, info_type_mi)
				out.pos = e.pos
				out.int_value = u64(map_tid)
				return out
			}
		}
		if callee_index < 0 && (call_cb == "type_map_cell_info" || call_cb == "map_cell_info") {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			cell_tid, cell_ok := resolve_type_arg(&c.program.types, e.args[0], c.diags, call_cb)
			if !cell_ok {
				return nil
			}
			info_type := types.find_by_suffix(&c.program.types, "$Map_Cell_Info")
			if info_type != types.INVALID {
				out := new_expr(c)
				out.kind = .Map_Cell_Info
				out.type = types.add_pointer(&c.program.types, info_type)
				out.pos = e.pos
				out.int_value = u64(cell_tid)
				return out
			}
		}
		if callee_index < 0 && (call_cb == "abs" || call_cb == "sqrt" || call_cb == "count_leading_zeros" || call_cb == "count_trailing_zeros" || call_cb == "count_ones" || call_cb == "count_zeros") {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			out := new_expr(c)
			out.kind = .Unary
			out.pos = e.pos
			out.left = arg
			switch call_cb {
			case "abs":
				out.unary_op = .Abs
				if types.is_complex(&c.program.types, arg.type) || types.is_quaternion(&c.program.types, arg.type) {
					out.type = types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, arg.type))
				} else {
					out.type = arg.type
				}
			case "sqrt":
				out.unary_op = .Sqrt
				out.type = arg.type if types.is_float(&c.program.types, arg.type) else types.F64
			case "count_leading_zeros":
				out.unary_op = .Count_Leading_Zeros
				out.type = arg.type
			case "count_trailing_zeros":
				out.unary_op = .Count_Trailing_Zeros
				out.type = arg.type
			case "count_ones":
				out.unary_op = .Count_Ones
				out.type = arg.type
			case "count_zeros":
				out.unary_op = .Count_Zeros
				out.type = arg.type
			}
			return out
		}
		if callee_index < 0 && call_cb == "complex" {
			if len(e.args) != 2 {
				diag.add(c.diags, e.pos, "'complex' expects exactly 2 arguments, got %d", len(e.args))
				return nil
			}
			rs := check_expr(c, e.args[0], false)
			is_ := check_expr(c, e.args[1], false)
			if rs == nil || is_ == nil {
				return nil
			}
			elem_t := types.F64 if (types.kind_of(&c.program.types, rs.type) == .F64 || types.kind_of(&c.program.types, is_.type) == .F64) else types.F32
			if types.kind_of(&c.program.types, rs.type) == .F32 && types.kind_of(&c.program.types, is_.type) == .F32 {
				elem_t = types.F32
			}
			if types.kind_of(&c.program.types, rs.type) == .F16 && types.kind_of(&c.program.types, is_.type) == .F16 {
				elem_t = types.F16
			}
			if c.expected_type != types.INVALID && strip_distinct_id(&c.program.types, c.expected_type) == types.COMPLEX32 {
				elem_t = types.F16
			}
			out := new_expr(c)
			out.kind = .Complex_Construct
			out.pos = e.pos
			// Both-constant arguments make an untyped complex: the expected
			// complex type wins, otherwise it defaults to complex128.
			_, rs_const_c := checked_const_float_value(c, rs)
			_, is_const_c := checked_const_float_value(c, is_)
			if rs_const_c && is_const_c {
				exp_base_c := strip_distinct_id(&c.program.types, c.expected_type) if c.expected_type != types.INVALID else types.INVALID
				if exp_base_c == types.COMPLEX32 {
					elem_t = types.F16
				} else if exp_base_c == types.COMPLEX64 {
					elem_t = types.F32
				} else {
					elem_t = types.F64
				}
			}
			out.type = types.COMPLEX32 if elem_t == types.F16 else (types.COMPLEX128 if elem_t == types.F64 else types.COMPLEX64)
			coerce_expr(c, rs, elem_t)
			coerce_expr(c, is_, elem_t)
			out.args = make([]^checked.Expr, 2)
			out.args[0] = rs
			out.args[1] = is_
			return out
		}
		if callee_index < 0 && call_cb == "quaternion" {
			comp_names := [8]string{"w", "x", "y", "z", "real", "imag", "jmag", "kmag"}
			comp_args := make([]^checked.Expr, 4)
			for an, ai in e.args {
				idx_q := ai
				if ai < len(e.arg_names) && e.arg_names[ai] != "" {
					idx_q = -1
					for cn, ci2 in comp_names {
						if cn == e.arg_names[ai] { idx_q = ci2; break }
					}
				}
				if idx_q >= 4 { idx_q -= 4 }
				if idx_q < 0 || idx_q >= 4 {
					diag.add(c.diags, an.pos, "unknown quaternion component '%s'", e.arg_names[ai] if ai < len(e.arg_names) else "?")
					return nil
				}
				ca_q := check_expr(c, an, false)
				if ca_q == nil {
					return nil
				}
				comp_args[idx_q] = ca_q
			}
			out := new_expr(c)
			out.kind = .Complex_Construct
			out.pos = e.pos
			// Quaternion compound literals default to the widest type; an
			// expected quaternion type (or later coercion) narrows them.
			out.type = types.QUAT256
			out.type = c.expected_type if (types.kind_of(&c.program.types, c.expected_type) == .Quaternion64 || types.kind_of(&c.program.types, c.expected_type) == .Quaternion128 || types.kind_of(&c.program.types, c.expected_type) == .Quaternion256) else out.type
			{
				elem_q := types.elem_of(&c.program.types, out.type)
				for ca_q in comp_args {
					if ca_q != nil { coerce_expr(c, ca_q, elem_q) }
				}
			}
			{
				expk := types.kind_of(&c.program.types, c.expected_type)
				if expk == .Quaternion64 || expk == .Quaternion128 || expk == .Quaternion256 {
					out.type = c.expected_type
				}
			}
			out.args = comp_args
			return out
		}
		if (callee_index < 0 || call_cb == "__type_info_of") && (call_cb == "type_info_of" || call_cb == "type_info_base" || call_cb == "__type_info_of") {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			tid_arg: types.ID = types.INVALID
			dyn_arg_ti: ^checked.Expr = nil
			if e.args[0].type_expr != nil {
				scratch_t: diag.List
				tid2, tid2_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_t, e.name)
				diag.destroy(&scratch_t)
				if tid2_ok {
					tid_arg = tid2
				}
			}
			if tid_arg == types.INVALID {
				ce := check_expr(c, e.args[0], false)
				if ce == nil {
					return nil
				}
				if ce.kind == .Int_Literal && ce.type == types.TYPEID {
					// Type name or typeid constant: compile-time type.
					tid_arg = types.ID(ce.int_value)
				} else if ce.type == types.TYPEID {
					// Runtime typeid value: dynamic table lookup.
					dyn_arg_ti = ce
				} else {
					// Regular value: use its static type.
					tid_arg = ce.type
				}
			}
			is_base_ti := call_cb == "type_info_base"
			if dyn_arg_ti == nil && is_base_ti {
				for types.is_distinct(&c.program.types, tid_arg) {
					tid_arg = types.elem_of(&c.program.types, tid_arg)
				}
			}
			ti_struct := types.find_by_suffix(&c.program.types, "$Type_Info")
			ptr_type := types.RAWPTR
			if ti_struct != types.INVALID {
				ptr_type = types.add_pointer(&c.program.types, ti_struct)
			}
			out := new_expr(c)
			out.kind = .Type_Info_Of
			out.pos = e.pos
			out.type = ptr_type
			if dyn_arg_ti != nil {
				out.dyn_ti = true
				out.left = dyn_arg_ti
				out.or_index = 1 if is_base_ti else 0
			} else {
				out.int_value = u64(tid_arg)
			}
			return out
		}
		if callee_index < 0 && call_cb == "fused_mul_add" {
			if len(e.args) != 3 {
				diag.add(c.diags, e.pos, "'fused_mul_add' expects exactly 3 arguments, got %d", len(e.args))
				c.ok = false
				return nil
			}
			fa0 := check_expr(c, e.args[0], false)
			if fa0 == nil {
				c.ok = false
				return nil
			}
			fa1 := check_expr(c, e.args[1], false)
			fa2 := check_expr(c, e.args[2], false)
			if fa1 == nil || fa2 == nil {
				c.ok = false
				return nil
			}
			fk0 := types.kind_of(&c.program.types, fa0.type)
			fe0 := types.elem_of(&c.program.types, fa0.type) if fk0 == .Simd else fa0.type
			if (fk0 != .Simd && fe0 != types.F32 && fe0 != types.F64 && fe0 != types.F16) || (fk0 == .Simd && fe0 != types.F32 && fe0 != types.F64 && fe0 != types.F16) {
				diag.add(c.diags, e.pos, "'fused_mul_add' expects floating-point arguments, got %s", type_name(&c.program.types, fa0.type))
				c.ok = false
				return nil
			}
			if !coerce_expr(c, fa1, fa0.type) || !coerce_expr(c, fa2, fa0.type) {
				diag.add(c.diags, e.pos, "'fused_mul_add' argument types do not match")
				c.ok = false
				return nil
			}
			out_fma := new_expr(c)
			out_fma.kind = .Fused_Mul_Add
			out_fma.pos = e.pos
			out_fma.args = make([]^checked.Expr, 3)
			out_fma.args[0] = fa0
			out_fma.args[1] = fa1
			out_fma.args[2] = fa2
			out_fma.type = fa0.type
			return out_fma
		}
		if callee_index < 0 && (call_cb == "prefetch_read_data" || call_cb == "prefetch_write_data" || call_cb == "prefetch_read_instruction" || call_cb == "prefetch_write_instruction") {
			for pa_pf in e.args {
				_ = check_expr(c, pa_pf, false)
			}
			out_pf := new_expr(c)
			out_pf.kind = .Int_Literal
			out_pf.type = types.VOID
			out_pf.pos = e.pos
			out_pf.int_value = 0
			return out_pf
		}
		if callee_index < 0 && strings_contains(call_cb, "simd_") {
			simds := check_simd_intrinsic(c, e)
			if simds != nil {
				return simds
			}
			if c.ok == false {
				return nil
			}
		}
		if callee_index < 0 && (call_cb == "unaligned_load" || call_cb == "volatile_load") {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			if types.kind_of(&c.program.types, arg.type) != .Pointer && types.kind_of(&c.program.types, arg.type) != .Multi_Pointer && types.kind_of(&c.program.types, arg.type) != .Rawptr {
				diag.add(c.diags, e.pos, "'unaligned_load' expects a pointer argument, got %s", type_name(&c.program.types, arg.type))
				return nil
			}
			out := new_expr(c)
			out.kind = .Deref
			out.pos = e.pos
			out.left = arg
			out.type = types.elem_of(&c.program.types, arg.type)
			return out
		}
		if callee_index < 0 && (call_cb == "unaligned_store" || call_cb == "volatile_store") {
			if len(e.args) != 2 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 2 arguments, got %d", e.name, len(e.args))
				return nil
			}
			dst := check_expr(c, e.args[0], false)
			if dst == nil {
				return nil
			}
			src := check_expr(c, e.args[1], false)
			if src == nil {
				return nil
			}
			out := new_expr(c)
			out.kind = .Unaligned_Store
			out.pos = e.pos
			out.left = dst
			out.args = make([]^checked.Expr, 1)
			out.args[0] = src
			out.type = types.VOID
			return out
		}
		if callee_index < 0 && call_cb == "ptr_sub" {
			if len(e.args) != 2 {
				diag.add(c.diags, e.pos, "'ptr_sub' expects exactly 2 arguments, got %d", len(e.args))
				return nil
			}
			pa := check_expr(c, e.args[0], false)
			if pa == nil {
				return nil
			}
			pb := check_expr(c, e.args[1], false)
			if pb == nil {
				return nil
			}
			out := new_expr(c)
			out.kind = .Binary
			out.binary_op = .Sub
			out.pos = e.pos
			out.left = pa
			out.right = pb
			out.type = types.INT
			return out
		}
		if callee_index < 0 && call_cb == "ptr_offset" {
			if len(e.args) != 2 {
				diag.add(c.diags, e.pos, "'ptr_offset' expects exactly 2 arguments, got %d", len(e.args))
				return nil
			}
			pp := check_expr(c, e.args[0], false)
			if pp == nil {
				return nil
			}
			po := check_expr(c, e.args[1], false)
			if po == nil {
				return nil
			}
			pk := types.kind_of(&c.program.types, pp.type)
			if pk != .Pointer && pk != .Multi_Pointer && pk != .Rawptr {
				diag.add(c.diags, e.pos, "'ptr_offset' expects a pointer argument, got %s", type_name(&c.program.types, pp.type))
				return nil
			}
			elem_sz_po := 1
			if pk != .Rawptr {
				elem_sz_po = types.size_of(&c.program.types, types.elem_of(&c.program.types, pp.type))
			}
			rhs_po := po
			if elem_sz_po != 1 {
				mul_po := new_expr(c)
				mul_po.kind = .Binary
				mul_po.binary_op = .Mul
				mul_po.pos = e.pos
				mul_po.left = po
				sz_po := new_expr(c)
				sz_po.kind = .Int_Literal
				sz_po.pos = e.pos
				sz_po.type = types.INT
				sz_po.int_value = u64(elem_sz_po)
				mul_po.right = sz_po
				mul_po.type = types.INT
				rhs_po = mul_po
			}
			out := new_expr(c)
			out.kind = .Binary
			out.binary_op = .Add
			out.pos = e.pos
			out.left = pp
			out.right = rhs_po
			out.type = pp.type
			return out
		}
		if callee_index < 0 && call_cb == "cpu_relax" {
			for ca_r in e.args {
				_ = check_expr(c, ca_r, false)
			}
			out := new_expr(c)
			out.kind = .Int_Literal
			out.type = types.VOID
			out.pos = e.pos
			return out
		}
		if callee_index < 0 && (call_cb == "mem_copy_volatile" || call_cb == "mem_set_volatile") {
			for va_v in e.args {
				_ = check_expr(c, va_v, false)
			}
			out_v := new_expr(c)
			out_v.kind = .Int_Literal
			out_v.type = types.VOID
			out_v.pos = e.pos
			return out_v
		}
		if (callee_index < 0 || atomic_op_index(call_cb) != 0 || call_cb == "atomic_add") && strings_contains(call_cb, "atomic_") && atomic_is_intrinsic_name(call_cb) {
			if len(e.args) < 1 {
				diag.add(c.diags, e.pos, "'%s' expects at least 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			out := new_expr(c)
			out.kind = .Atomic
			out.callee = -1
			out.pos = e.pos
			out.or_index = atomic_op_index(call_cb)
			ord_id_atom := types.find_named(&c.program.types, "Atomic_Memory_Order")
			saved_exp_atom := c.expected_type
			if (call_cb == "atomic_thread_fence" || call_cb == "atomic_signal_fence") && e.args[0].kind == .Implicit_Selector && ord_id_atom != types.INVALID {
				c.expected_type = ord_id_atom
			}
			out.left = check_expr(c, e.args[0], false)
			c.expected_type = saved_exp_atom
			if out.left == nil {
				return nil
			}
			out.type = types.elem_of(&c.program.types, out.left.type)
			out.args = make([]^checked.Expr, len(e.args) - 1)
			// Only the trailing memory-order arguments (.Explicit forms)
			// take Atomic_Memory_Order as expected type; value arguments
			// can themselves be implicit selectors (enum values).
			n_order_atom := 0
			if strings.has_suffix(call_cb, "_explicit") {
				n_order_atom = 2 if strings.contains(call_cb, "compare_exchange") else 1
			}
			for a, ai in e.args[1:] {
				if ai >= len(e.args) - 1 - n_order_atom && a.kind == .Implicit_Selector && ord_id_atom != types.INVALID {
					c.expected_type = ord_id_atom
				} else if out.type != types.INVALID {
					convert_brace_literal(c, a, out.type)
					c.expected_type = out.type
				}
				ca := check_expr(c, a, false)
				c.expected_type = saved_exp_atom
				if ca == nil {
					return nil
				}
				out.args[ai] = ca
			}
			return out
		}
		if callee_index < 0 && call_cb == "raw_data" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'raw_data' expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			// By-reference variables (`for &x in coll`) are stored as pointers:
			// raw_data sees through the reference to the underlying value.
			if arg.kind == .Local && arg.local >= 0 && arg.local < len(c.procedure.locals) && c.procedure.locals[arg.local].is_ref && types.kind_of(&c.program.types, arg.type) == .Pointer {
				elem_rd := types.elem_of(&c.program.types, arg.type)
				ek_rd := types.kind_of(&c.program.types, elem_rd)
				if ek_rd == .Slice || ek_rd == .String || ek_rd == .Dynamic || ek_rd == .Map || ek_rd == .CString || ek_rd == .Multi_Pointer {
					deref_rd := new_expr(c)
					deref_rd.kind = .Deref
					deref_rd.pos = arg.pos
					deref_rd.left = arg
					deref_rd.type = elem_rd
					arg = deref_rd
				}
			}
			ak := types.kind_of(&c.program.types, arg.type)
			res_type: types.ID = types.RAWPTR
			#partial switch ak {
			case .Slice, .String, .Dynamic, .Multi_Pointer:
				res_type = types.add_multi_pointer(&c.program.types, types.elem_of(&c.program.types, arg.type))
			case .Pointer:
				// Pointer to array/vector: raw_data yields [^]element.
				pointee_rd := types.elem_of(&c.program.types, arg.type)
				pk_rd := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, pointee_rd))
				if pk_rd == .Array || pk_rd == .Simd || pk_rd == .Matrix {
					res_type = types.add_multi_pointer(&c.program.types, types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, pointee_rd)))
				}
			case .Map:
				res_type = types.RAWPTR
			}
			out := new_expr(c)
			out.kind = .Raw_Data
			out.pos = e.pos
			out.left = arg
			out.type = res_type
			return out
		}
		if callee_index < 0 && call_cb == "syscall" {
			if len(e.args) < 1 {
				diag.add(c.diags, e.pos, "'syscall' expects at least 1 argument, got %d", len(e.args))
				return nil
			}
			id_expr := check_expr(c, e.args[0], false)
			if id_expr == nil {
				return nil
			}
			out := new_expr(c)
			out.kind = .Syscall
			out.pos = e.pos
			out.left = id_expr
			out.type = types.U64
			out.args = make([]^checked.Expr, len(e.args) - 1)
			for a, ai in e.args[1:] {
				ca := check_expr(c, a, false)
				if ca == nil {
					return nil
				}
				out.args[ai] = ca
			}
			return out
		}
		if callee_index < 0 && (call_cb == "mem_copy" || call_cb == "mem_copy_non_overlapping" || call_cb == "mem_move_non_overlapping" || call_cb == "mem_zero" || call_cb == "mem_zero_volatile" || call_cb == "mem_move" || call_cb == "mem_compare" || call_cb == "mem_set") {
			mem_op_name := call_cb
			if mem_op_name == "mem_zero_volatile" { mem_op_name = "mem_zero" }
			want_args := 2 if mem_op_name == "mem_zero" else 3
			non_overlapping_copy := mem_op_name == "mem_copy_non_overlapping"
			if mem_op_name == "mem_copy_non_overlapping" { mem_op_name = "mem_copy" }
			if mem_op_name == "mem_move_non_overlapping" { mem_op_name = "mem_move" }
			if mem_op_name == "mem_set" { mem_op_name = "mem_zero" }
			if len(e.args) != want_args {
				diag.add(c.diags, e.pos, "'%s' expects %d arguments, got %d", e.name, want_args, len(e.args))
				return nil
			}
			ptr_ok := proc(tt: ^types.Table, id: types.ID) -> bool {
				k := types.kind_of(tt, id)
				return k == .Pointer || k == .Multi_Pointer || k == .Rawptr || k == .CString
			}
			dst := check_expr(c, e.args[0], false)
			if dst == nil {
				return nil
			}
			if !ptr_ok(&c.program.types, dst.type) {
				diag.add(c.diags, e.args[0].pos, "'%s' destination must be a pointer, got %s", e.name, type_name(&c.program.types, dst.type))
				return nil
			}
			out := new_expr(c)
			out.pos = e.pos
			out.left = dst
			switch mem_op_name {
			case "mem_copy":
				src := check_expr(c, e.args[1], false)
				if src == nil { return nil }
				if !ptr_ok(&c.program.types, src.type) {
					diag.add(c.diags, e.args[1].pos, "'mem_copy' source must be a pointer, got %s", type_name(&c.program.types, src.type))
					return nil
				}
				sz := check_expr(c, e.args[2], false)
				if sz == nil { return nil }
				if !types.is_integer(&c.program.types, sz.type) {
					diag.add(c.diags, e.args[2].pos, "'mem_copy' size must be an integer, got %s", type_name(&c.program.types, sz.type))
					return nil
				}
				// Odin's mem_copy allows overlapping ranges (memmove semantics);
				// only mem_copy_non_overlapping may copy strictly forward.
				out.kind = .Mem_Copy if non_overlapping_copy else .Mem_Move
				out.type = dst.type
				out.right = src
				out.args = make([]^checked.Expr, 1)
				out.args[0] = sz
			case "mem_move":
				src := check_expr(c, e.args[1], false)
				if src == nil { return nil }
				if !ptr_ok(&c.program.types, src.type) {
					diag.add(c.diags, e.args[1].pos, "'mem_move' source must be a pointer, got %s", type_name(&c.program.types, src.type))
					return nil
				}
				sz := check_expr(c, e.args[2], false)
				if sz == nil { return nil }
				if !types.is_integer(&c.program.types, sz.type) {
					diag.add(c.diags, e.args[2].pos, "'mem_move' size must be an integer, got %s", type_name(&c.program.types, sz.type))
					return nil
				}
				out.kind = .Mem_Move
				out.type = dst.type
				out.right = src
				out.args = make([]^checked.Expr, 1)
				out.args[0] = sz
			case "mem_zero":
				sz := check_expr(c, e.args[2] if call_cb == "mem_set" else e.args[1], false)
				if sz == nil { return nil }
				if !types.is_integer(&c.program.types, sz.type) {
					diag.add(c.diags, e.args[1].pos, "'mem_zero' size must be an integer, got %s", type_name(&c.program.types, sz.type))
					return nil
				}
				out.kind = .Mem_Zero
				out.type = dst.type
				out.args = make([]^checked.Expr, 1)
				out.args[0] = sz
			case "mem_compare":
				src := check_expr(c, e.args[1], false)
				if src == nil { return nil }
				if !ptr_ok(&c.program.types, src.type) {
					diag.add(c.diags, e.args[1].pos, "'mem_compare' source must be a pointer, got %s", type_name(&c.program.types, src.type))
					return nil
				}
				sz := check_expr(c, e.args[2], false)
				if sz == nil { return nil }
				if !types.is_integer(&c.program.types, sz.type) {
					diag.add(c.diags, e.args[2].pos, "'mem_compare' size must be an integer, got %s", type_name(&c.program.types, sz.type))
					return nil
				}
				out.kind = .Mem_Compare
				out.type = types.INT
				out.right = src
				out.args = make([]^checked.Expr, 1)
				out.args[0] = sz
			}
			return out
		}
		if callee_index < 0 && call_cb == "clamp" {
			if len(e.args) != 3 {
				diag.add(c.diags, e.pos, "'clamp' expects exactly 3 arguments, got %d", len(e.args))
				return nil
			}
			cv := check_expr(c, e.args[0], false)
			lo := check_expr(c, e.args[1], false)
			hi := check_expr(c, e.args[2], false)
			if cv == nil || lo == nil || hi == nil {
				return nil
			}
			if !coerce_expr(c, lo, cv.type) || !coerce_expr(c, hi, cv.type) {
				diag.add(c.diags, e.pos, "'clamp' arguments must have matching types")
				return nil
			}
			inner_mm := new_expr(c)
			inner_mm.kind = .Min_Max
			inner_mm.type = cv.type
			inner_mm.pos = e.pos
			inner_mm.or_index = 1
			inner_mm.args = make([]^checked.Expr, 2)
			inner_mm.args[0] = cv
			inner_mm.args[1] = lo
			out_mm := new_expr(c)
			out_mm.kind = .Min_Max
			out_mm.type = cv.type
			out_mm.pos = e.pos
			out_mm.or_index = 0
			out_mm.args = make([]^checked.Expr, 2)
			out_mm.args[0] = inner_mm
			out_mm.args[1] = hi
			return out_mm
		}
		if callee_index < 0 && (call_cb == "min" || call_cb == "max") {
			if len(e.args) < 1 {
				diag.add(c.diags, e.pos, "'%s' expects at least 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			if len(e.args) == 1 {
				scratch_mm: diag.List
				tt_id, tt_ok := resolve_type_arg(&c.program.types, e.args[0], &scratch_mm, e.name)
				diag.destroy(&scratch_mm)
				if tt_ok && tt_id != types.INVALID {
					is_max_mm := call_cb == "max"
					out_mm := new_expr(c)
					out_mm.pos = e.pos
					out_mm.type = tt_id
					tk_mm := types.kind_of(&c.program.types, tt_id)
					if tk_mm == .Bool {
						out_mm.kind = .Bool_Literal
						out_mm.bool_value = is_max_mm
						return out_mm
					}
					if (tk_mm == .F16 || tk_mm == .F32 || tk_mm == .F64) {
						out_mm.kind = .Float_Literal
						fv: f64
						if tk_mm == .F16 {
							fv = 65504.0
						} else if tk_mm == .F32 {
							fv = 3.4028235e38
						} else {
							fv = 1.7976931348623157e308
						}
						out_mm.float_value = fv if is_max_mm else -fv
						return out_mm
					}
					if types.is_enum(&c.program.types, tt_id) {
						if mn_ev, mx_ev, have_ev := enum_member_minmax(c.enums, &c.program.types, tt_id); have_ev {
							out_mm.kind = .Int_Literal
							out_mm.int_value = mx_ev if is_max_mm else mn_ev
							return out_mm
						}
					}
					bits_mm := u64(types.size_of(&c.program.types, tt_id) * 8)
					is_sg := types.is_signed_integer(&c.program.types, tt_id)
					if bits_mm >= 128 {
						out_mm.kind = .Int_Literal
						if is_max_mm {
							out_mm.int_value = ~u64(0)
							out_mm.int_hi = 0x7fffffffffffffff if is_sg else ~u64(0)
						} else if is_sg {
							out_mm.int_value = 0
							out_mm.int_hi = 0x8000000000000000
						} else {
							out_mm.int_value = 0
							out_mm.int_hi = 0
						}
						return out_mm
					}
					v_mm: u64 = 0
					if is_max_mm {
						if is_sg {
							v_mm = (u64(1) << uint(bits_mm - 1)) - 1 if bits_mm < 64 else 0x7fffffffffffffff
						} else if bits_mm >= 64 {
							v_mm = ~u64(0)
						} else {
							v_mm = (u64(1) << uint(bits_mm)) - 1
						}
					} else {
						v_mm = u64(0x8000000000000000) if (is_sg && bits_mm >= 64) else (u64(1) << uint(bits_mm - 1)) if is_sg else 0
						if is_sg && bits_mm < 64 {
							v_mm = (~u64(0) << uint(bits_mm)) | (u64(1) << uint(bits_mm - 1))
						}
					}
					if !is_max_mm && is_sg {
						mag_mm := u64(1) << uint(bits_mm - 1) if bits_mm < 64 else u64(0x8000000000000000)
						lit_mm := new_expr(c)
						lit_mm.kind = .Int_Literal
						lit_mm.type = types.INT
						lit_mm.pos = e.pos
						lit_mm.int_value = mag_mm
						out_mm.kind = .Unary
						out_mm.unary_op = .Neg
						out_mm.left = lit_mm
						return out_mm
					}
					out_mm.kind = .Int_Literal
					out_mm.int_value = v_mm
					return out_mm
				}
			}
			first := check_expr(c, e.args[0], false)
			if first == nil {
				return nil
			}
			if first.type == types.INT && is_const_int_expr(first) && len(e.args) > 1 {
				second_mm := check_expr(c, e.args[1], false)
				if second_mm != nil && types.is_integer(&c.program.types, second_mm.type) && second_mm.type != types.INT {
					if !coerce_expr(c, first, second_mm.type) { first.type = second_mm.type }
					out_mm2 := new_expr(c)
					out_mm2.kind = .Min_Max
					out_mm2.type = second_mm.type
					out_mm2.pos = e.pos
					out_mm2.or_index = 1 if call_cb == "max" else 0
					out_mm2.args = make([]^checked.Expr, len(e.args))
					out_mm2.args[0] = first
					out_mm2.args[1] = second_mm
					for a2, i2 in e.args[2:] {
						ca2 := check_expr(c, a2, false)
						if ca2 == nil {
							return nil
						}
						if !coerce_expr(c, ca2, second_mm.type) {
							diag.add(c.diags, a2.pos, "'%s' argument %d has type %s, expected %s", e.name, i2 + 3, type_name(&c.program.types, ca2.type), type_name(&c.program.types, second_mm.type))
							return nil
						}
						out_mm2.args[i2 + 2] = ca2
					}
					return out_mm2
				} else if second_mm != nil {
					// fall through with first/second already checked: rebuild via normal path by treating second as first-class arg0 replacement is complex; instead handled below by re-checking is avoided via Min_Max with first type when second also INT.
					if second_mm.type == types.INT {
						out_mm3 := new_expr(c)
						out_mm3.kind = .Min_Max
						out_mm3.type = types.INT
						out_mm3.pos = e.pos
						out_mm3.or_index = 1 if call_cb == "max" else 0
						out_mm3.args = make([]^checked.Expr, len(e.args))
						out_mm3.args[0] = first
						out_mm3.args[1] = second_mm
						for a3, i3 in e.args[2:] {
							ca3 := check_expr(c, a3, false)
							if ca3 == nil { return nil }
							if !coerce_expr(c, ca3, types.INT) {
								diag.add(c.diags, a3.pos, "'%s' argument %d has type %s, expected int", e.name, i3 + 3, type_name(&c.program.types, ca3.type))
								return nil
							}
							out_mm3.args[i3 + 2] = ca3
						}
						return out_mm3
					}
				}
			}
			fk := types.kind_of(&c.program.types, first.type)
			if !types.is_integer_kind(fk) && (fk != .F16 && fk != .F32 && fk != .F64) {
				diag.add(c.diags, e.args[0].pos, "'%s' requires numeric arguments, got %s", e.name, type_name(&c.program.types, first.type))
				return nil
			}
			out := new_expr(c)
			out.kind = .Min_Max
			out.type = first.type
			out.pos = e.pos
			out.or_index = 1 if call_cb == "max" else 0
			out.args = make([]^checked.Expr, len(e.args))
			out.args[0] = first
			for a, i in e.args[1:] {
				ca := check_expr(c, a, false)
				if ca == nil {
					return nil
				}
				if !coerce_expr(c, ca, first.type) {
					diag.add(c.diags, a.pos, "'%s' argument %d has type %s, expected %s", e.name, i + 2, type_name(&c.program.types, ca.type), type_name(&c.program.types, first.type))
					return nil
				}
				out.args[i + 1] = ca
			}
			return out
		}
		if callee_index < 0 && call_cb == "clear_map" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'clear_map' expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			arg_cm := check_expr(c, e.args[0], false)
			if arg_cm == nil {
				return nil
			}
			if types.kind_of(&c.program.types, arg_cm.type) == .Pointer && types.kind_of(&c.program.types, types.elem_of(&c.program.types, arg_cm.type)) == .Map {
				deref_cm := new_expr(c)
				deref_cm.kind = .Deref
				deref_cm.pos = e.pos
				deref_cm.left = arg_cm
				deref_cm.type = types.elem_of(&c.program.types, arg_cm.type)
				arg_cm = deref_cm
			}
			if types.kind_of(&c.program.types, arg_cm.type) != .Map {
				diag.add(c.diags, e.pos, "'clear_map' expects a map argument, got %s", type_name(&c.program.types, arg_cm.type))
				return nil
			}
			out_cm := new_expr(c)
			out_cm.kind = .Clear
			out_cm.type = types.VOID
			out_cm.pos = e.pos
			out_cm.left = arg_cm
			return out_cm
		}
		if callee_index < 0 && (call_cb == "append" || call_cb == "pop" || call_cb == "pop_safe" || call_cb == "clear") {
			// Named arguments (e.g. loc=) are accepted and ignored for append.
			{
				filtered := make([dynamic]^ast.Expr, 0, len(e.args))
				defer delete(filtered)
				kept_any := false
				for a, ai in e.args {
					aname2: string = ""
					if ai < len(e.arg_names) {
						aname2 = e.arg_names[ai]
					}
					if aname2 != "" {
						continue
					}
					kept_any = true
					append(&filtered, a)
				}
				if kept_any && len(filtered) != len(e.args) {
					new_args := make([]^ast.Expr, len(filtered))
					copy(new_args, filtered[:])
					e.args = new_args
					e.arg_names = nil
				}
			}
			if call_cb == "append" && len(e.args) < 2 {
				diag.add(c.diags, e.pos, "'append' expects at least 2 arguments, got %d", len(e.args))
				return nil
			}
			if call_cb != "append" && len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'%s' expects exactly 1 argument, got %d", e.name, len(e.args))
				return nil
			}
			target := check_expr(c, e.args[0], false)
			if target == nil {
				return nil
			}
			tt := &c.program.types
			target_kind := types.kind_of(tt, target.type)
			target_ptr_elem: types.ID = types.INVALID
			if target_kind == .Pointer {
				target_ptr_elem = types.elem_of(tt, target.type)
			}
			ptr_elem_kind := types.kind_of(tt, target_ptr_elem)
			is_dyn := ptr_elem_kind == .Dynamic || (ptr_elem_kind == .Soa && (types.info_of(tt, strip_distinct_id(tt, target_ptr_elem)).soa_kind == 3 || types.info_of(tt, strip_distinct_id(tt, target_ptr_elem)).soa_kind == 4))
			is_clear_map := call_cb == "clear" && ptr_elem_kind == .Map
			if target_kind != .Pointer || (!is_dyn && !is_clear_map) {
				diag.add(c.diags, e.args[0].pos, "'%s' expects a pointer to a dynamic array", e.name)
				return nil
			}
			header: ^checked.Expr
			if target.kind == .Address_Of && target.left != nil {
				header = target.left
			} else {
				dr := new_expr(c)
				dr.kind = .Deref
				dr.pos = target.pos
				dr.left = target
				dr.type = target_ptr_elem
				header = dr
			}
			elem_type: types.ID = types.INVALID
			if ptr_elem_kind == .Dynamic || ptr_elem_kind == .Soa {
				dyn_base := target_ptr_elem
				for types.is_distinct(tt, dyn_base) {
					dyn_base = types.elem_of(tt, dyn_base)
				}
				elem_type = types.elem_of(tt, dyn_base)
			}
			out := new_expr(c)
			out.pos = e.pos
			out.left = header
			if call_cb == "pop" || call_cb == "pop_safe" {
				out.kind = .Pop
				out.type = elem_type
				if call_cb == "pop_safe" {
					out.or_index = 1
				}
				return out
			}
			if call_cb == "clear" {
				out.kind = .Clear
				out.type = types.VOID
				return out
			}
			out.kind = .Append
			out.type = types.INT
			elem_end := len(e.args)
			last_prechecked: ^checked.Expr = nil
			if elem_end >= 3 {
				cand := check_expr(c, e.args[elem_end - 1], false)
				if cand == nil {
					return nil
				}
				cl_t := types.find_by_suffix(tt, "$Source_Code_Location")
				if cand.type == types.CALLER_LOCATION || (cl_t != types.INVALID && cand.type == cl_t) {
					elem_end -= 1
				} else {
					last_prechecked = cand
				}
			}
			n_elems := elem_end - 1
			if n_elems == 1 {
				second_ast := e.args[1]
				is_spread_ast := second_ast.kind == .Spread
				if is_spread_ast {
					second_ast = second_ast.left
				}
				second: ^checked.Expr
				if elem_end == len(e.args) && last_prechecked != nil {
					second = last_prechecked
				} else {
					second = check_expr(c, second_ast, false)
				}
				if second == nil {
					return nil
				}
				second_kind := types.kind_of(tt, second.type)
				second_is_soa_slice := second_kind == .Soa && types.info_of(tt, strip_distinct_id(tt, second.type)).soa_kind == 2
				if is_spread_ast && second_kind != .Slice && second_kind != .Dynamic && !second_is_soa_slice {
					diag.add(c.diags, e.args[1].pos, "spread argument must be a slice or dynamic array, got %s", type_name(tt, second.type))
					return nil
				}
				second_base := second.type
				for types.is_distinct(tt, second_base) {
					second_base = types.elem_of(tt, second_base)
				}
				second_elem := types.elem_of(tt, second_base) if (second_kind == .Slice || second_kind == .Dynamic || second_is_soa_slice) else types.INVALID
				string_append := second_kind == .String && elem_type == types.U8
				if (((second_kind == .Slice || second_kind == .Dynamic || second_is_soa_slice) && second_elem == elem_type && (is_spread_ast || second_kind == .Slice || second_is_soa_slice)) || string_append) {
					out.or_index = 1
					spread_args := make([]^checked.Expr, 1)
					spread_args[0] = second
					out.args = spread_args
					return out
				}
				if !coerce_expr(c, second, elem_type) {
					diag.add(c.diags, e.args[1].pos, "append element has type %s, expected %s", type_name(tt, second.type), type_name(tt, elem_type))
					return nil
				}
				single_args := make([]^checked.Expr, 1)
				single_args[0] = second
				out.args = single_args
				return out
			}
			out.args = make([]^checked.Expr, n_elems)
			for i in 0 ..< n_elems {
				idx := i + 1
				var_ca: ^checked.Expr
				if idx == len(e.args) - 1 && last_prechecked != nil {
					var_ca = last_prechecked
				} else {
					var_ca = check_expr(c, e.args[idx], false)
				}
				if var_ca == nil {
					return nil
				}
				if !coerce_expr(c, var_ca, elem_type) {
					diag.add(c.diags, e.args[idx].pos, "append element %d has type %s, expected %s", i + 1, type_name(tt, var_ca.type), type_name(tt, elem_type))
					return nil
				}
				out.args[i] = var_ca
			}
			return out
		}
		if callee_index < 0 && call_cb == "cap" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'cap' expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			if types.kind_of(&c.program.types, arg.type) == .Pointer {
				elem_cp := types.elem_of(&c.program.types, arg.type)
				ek_cp := types.kind_of(&c.program.types, elem_cp)
				if ek_cp == .Slice || ek_cp == .Dynamic || ek_cp == .Soa || ek_cp == .Map {
					deref_cp := new_expr(c)
					deref_cp.kind = .Deref
					deref_cp.pos = arg.pos
					deref_cp.left = arg
					deref_cp.type = elem_cp
					arg = deref_cp
				}
			}
			arg_kind := types.kind_of(&c.program.types, arg.type)
			if arg.type == types.TYPEID {
				tid_ct := strip_distinct_id(&c.program.types, types.ID(arg.int_value))
				tk_ct := types.kind_of(&c.program.types, tid_ct)
				if tk_ct == .Array || tk_ct == .Simd || (tk_ct == .Soa && (types.info_of(&c.program.types, tid_ct).soa_kind == 1 || types.info_of(&c.program.types, tid_ct).soa_kind == 4)) || (tk_ct == .Dynamic && types.info_of(&c.program.types, tid_ct).is_fixed_cap) {
					out := new_expr(c)
					out.kind = .Int_Literal
					out.type = types.INT
					out.pos = e.pos
					out.int_value = u64(types.info_of(&c.program.types, tid_ct).array_len)
					return out
				}
				diag.add(c.diags, e.pos, "'cap' is not supported for '%s'", type_name(&c.program.types, types.ID(arg.int_value)))
				return nil
			}
			if arg_kind == .Pointer && types.kind_of(&c.program.types, types.elem_of(&c.program.types, arg.type)) == .Array {
				out := new_expr(c)
				out.kind = .Int_Literal
				out.type = types.INT
				out.pos = e.pos
				out.int_value = u64(types.info_of(&c.program.types, types.elem_of(&c.program.types, arg.type)).array_len)
				return out
			}
			if arg.kind == .Field && arg.left != nil {
				// cap() on a slice-typed SOA column (kinds 2/3/4) is rejected.
				base_cp := arg.left.type
				if types.kind_of(&c.program.types, base_cp) == .Pointer {
					base_cp = types.elem_of(&c.program.types, base_cp)
				}
				base_cp = strip_distinct_id(&c.program.types, base_cp)
				if types.kind_of(&c.program.types, base_cp) == .Soa && types.info_of(&c.program.types, base_cp).soa_kind != 1 {
					col_elem_cp := types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, arg.type))
					diag.add(c.diags, e.pos, "'cap' is not supported for '%s'", type_name(&c.program.types, types.add_slice(&c.program.types, col_elem_cp)))
					return nil
				}
			}
			if arg_kind == .Array || arg_kind == .Simd {
				out := new_expr(c)
				out.kind = .Int_Literal
				out.type = types.INT
				out.pos = e.pos
				out.int_value = u64(types.info_of(&c.program.types, arg.type).array_len)
				return out
			}
			if arg_kind == .Slice {
				out := new_expr(c)
				out.kind = .Len
				out.type = types.INT
				out.pos = e.pos
				out.left = arg
				return out
			}
			if arg_kind == .Soa {
				sk_cp := types.info_of(&c.program.types, arg.type).soa_kind
				if sk_cp == 1 || sk_cp == 4 {
					out := new_expr(c)
					out.kind = .Int_Literal
					out.type = types.INT
					out.pos = e.pos
					out.int_value = u64(types.info_of(&c.program.types, arg.type).array_len)
					return out
				}
				out := new_expr(c)
				out.kind = .Cap if sk_cp == 3 else .Len
				out.type = types.INT
				out.pos = e.pos
				out.left = arg
				return out
			}
			if arg_kind == .Dynamic || arg_kind == .Map {
				out := new_expr(c)
				out.kind = .Cap
				out.type = types.INT
				out.pos = e.pos
				out.left = arg
				return out
			}
			diag.add(c.diags, e.pos, "'cap' is only supported for arrays, slices, dynamic arrays, and maps")
			return nil
		}
		if callee_index < 0 && (call_cb == "soa_zip" || e.name == "__builtin$soa_zip") {
			exp_sz := c.expected_type
			exp_is_soa := exp_sz != types.INVALID && types.kind_of(&c.program.types, exp_sz) == .Soa && types.info_of(&c.program.types, exp_sz).soa_kind == 2
			elem_sz: types.ID = types.INVALID
			struct_sz: types.ID = types.INVALID
			if exp_is_soa {
				elem_sz = types.elem_of(&c.program.types, exp_sz)
				struct_sz = elem_sz
				for types.is_distinct(&c.program.types, struct_sz) {
					struct_sz = types.elem_of(&c.program.types, struct_sz)
				}
				if types.kind_of(&c.program.types, struct_sz) != .Struct {
					diag.add(c.diags, e.pos, "'soa_zip' result element must be a struct type")
					return nil
				}
			}
			out_sz := new_expr(c)
			out_sz.kind = .Soa_Zip
			out_sz.pos = e.pos
			out_sz.args = make([]^checked.Expr, len(e.args))
			out_sz.indices = make([]int, len(e.args))
			infer_names: [dynamic]string
			defer delete(infer_names)
			infer_types: [dynamic]types.ID
			defer delete(infer_types)
			for arg_sz, ai_sz in e.args {
				an_sz := ""
				if ai_sz < len(e.arg_names) { an_sz = e.arg_names[ai_sz] }
				if an_sz == "" {
					diag.add(c.diags, arg_sz.pos, "'soa_zip' arguments must be named after fields")
					return nil
				}
				if exp_is_soa {
					data_sz := types.struct_data(&c.program.types, struct_sz)
					field_sz: types.Field
					found_sz := false
					for fld_sz in data_sz.fields {
						if fld_sz.name == an_sz {
							field_sz = fld_sz
							found_sz = true
							break
						}
					}
					if !found_sz {
						diag.add(c.diags, arg_sz.pos, "'soa_zip' argument '%s' is not a field of the result struct", an_sz)
						return nil
					}
					is_split_sz := false
					for si_sz in 0 ..< len(field_sz.tag) - 8 {
						if field_sz.tag[si_sz:si_sz+9] == "soa_split" { is_split_sz = true; break }
					}
					if is_split_sz {
						diag.add(c.diags, arg_sz.pos, "'soa_zip' cannot zip a '#soa_split' field")
						return nil
					}
					leaves_sz := types.soa_flatten_fields(&c.program.types, struct_sz)
					col_sz := -1
					for leaf_sz, li_sz in leaves_sz {
						if leaf_sz.name == an_sz { col_sz = li_sz; break }
					}
					delete(leaves_sz)
					if col_sz < 0 {
						diag.add(c.diags, arg_sz.pos, "'soa_zip' argument '%s' is not a field of the result struct", an_sz)
						return nil
					}
					want_slice_sz := types.add_slice(&c.program.types, field_sz.type)
					saved_exp_sz := c.expected_type
					c.expected_type = want_slice_sz
					ca_sz := check_expr(c, arg_sz, false)
					c.expected_type = saved_exp_sz
					if ca_sz == nil {
						return nil
					}
					if ca_sz.type != want_slice_sz {
						if types.kind_of(&c.program.types, ca_sz.type) == .Slice && types.size_of(&c.program.types, types.elem_of(&c.program.types, ca_sz.type)) == types.size_of(&c.program.types, field_sz.type) {
							saved_sz := ca_sz^
							boxed_sz := new_expr(c)
							boxed_sz^ = saved_sz
							ca_sz.kind = .Conversion
							ca_sz.type = want_slice_sz
							ca_sz.left = boxed_sz
							ca_sz.right = nil
							ca_sz.args = nil
						} else if !coerce_expr(c, ca_sz, want_slice_sz) {
							diag.add(c.diags, arg_sz.pos, "'soa_zip' field '%s' argument has type %s, expected %s", an_sz, type_name(&c.program.types, ca_sz.type), type_name(&c.program.types, want_slice_sz))
							return nil
						}
					}
					out_sz.args[ai_sz] = ca_sz
					out_sz.indices[ai_sz] = col_sz
				} else {
					ca_sz := check_expr(c, arg_sz, false)
					if ca_sz == nil {
						return nil
					}
					ca_base_sz := strip_distinct_id(&c.program.types, ca_sz.type)
					if types.kind_of(&c.program.types, ca_base_sz) != .Slice {
						diag.add(c.diags, arg_sz.pos, "'soa_zip' argument '%s' must be a slice, got %s", an_sz, type_name(&c.program.types, ca_sz.type))
						return nil
					}
					append(&infer_names, an_sz)
					append(&infer_types, types.elem_of(&c.program.types, ca_base_sz))
					out_sz.args[ai_sz] = ca_sz
					out_sz.indices[ai_sz] = ai_sz
				}
			}
			if exp_is_soa {
				out_sz.type = exp_sz
			} else {
				elem_sz = types.add_struct_placeholder(&c.program.types, fmt.aprintf("anon_struct_%d", len(c.program.types.structs)))
				data_inf := types.struct_data(&c.program.types, elem_sz)
				off_inf := 0
				maxal_inf := 1
				for fname_i, fi_i in infer_names {
					ft_i := infer_types[fi_i]
					fal_i := types.align_of(&c.program.types, ft_i)
					if fal_i > maxal_inf { maxal_inf = fal_i }
					off_inf = align_up_int(off_inf, fal_i)
					append(&data_inf.fields, types.Field{name = fname_i, type = ft_i, offset = off_inf})
					off_inf += types.size_of(&c.program.types, ft_i)
				}
				size_inf := align_up_int(off_inf, maxal_inf)
				data_inf = types.struct_data(&c.program.types, elem_sz)
				data_inf.size = size_inf
				data_inf.align = maxal_inf
				data_inf.complete = true
				info_inf := types.info_of(&c.program.types, elem_sz)
				info_inf.size = size_inf
				info_inf.align = maxal_inf
				out_sz.type = types.add_soa(&c.program.types, elem_sz, 2, 0)
			}
			return out_sz
		}
		if callee_index < 0 && call_cb == "len" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'len' expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			if types.kind_of(&c.program.types, arg.type) == .Pointer {
				elem_ld := types.elem_of(&c.program.types, arg.type)
				ek_ld := types.kind_of(&c.program.types, elem_ld)
				if ek_ld == .Array || ek_ld == .Slice || ek_ld == .String || ek_ld == .Dynamic || ek_ld == .Map || ek_ld == .Simd || ek_ld == .Soa {
					deref_ld := new_expr(c)
					deref_ld.kind = .Deref
					deref_ld.pos = arg.pos
					deref_ld.left = arg
					deref_ld.type = elem_ld
					arg = deref_ld
				}
			}
			arg_kind := types.kind_of(&c.program.types, arg.type)
			if arg.type == types.TYPEID {
				tid_lt := strip_distinct_id(&c.program.types, types.ID(arg.int_value))
				tk_lt := types.kind_of(&c.program.types, tid_lt)
				if tk_lt == .Array || tk_lt == .Simd || (tk_lt == .Soa && types.info_of(&c.program.types, tid_lt).soa_kind == 1) {
					out := new_expr(c)
					out.kind = .Int_Literal
					out.type = types.INT
					out.pos = e.pos
					out.int_value = u64(types.info_of(&c.program.types, tid_lt).array_len)
					return out
				}
				if types.is_enum(&c.program.types, tid_lt) && c.enums != nil {
					if einfo_lt := find_enum_info(c.enums, tid_lt); einfo_lt != nil {
						out_lt := new_expr(c)
						out_lt.kind = .Int_Literal
						out_lt.type = types.INT
						out_lt.pos = e.pos
						out_lt.int_value = u64(len(einfo_lt.members))
						return out_lt
					}
				}
				diag.add(c.diags, e.pos, "'len' is not supported for '%s'", type_name(&c.program.types, types.ID(arg.int_value)))
				return nil
			}
			if arg_kind == .Bit_Set {
				out := new_expr(c)
				out.kind = .Int_Literal
				out.type = types.INT
				out.pos = e.pos
				out.int_value = u64(types.info_of(&c.program.types, arg.type).array_len)
				return out
			}
			if arg.kind == .Field && arg.left != nil {
				// len() of a dynamic SOA column is the SOA length, not the
				// fixed column capacity (kind 1 columns are plain arrays).
				base_lc := arg.left.type
				if types.kind_of(&c.program.types, base_lc) == .Pointer {
					base_lc = types.elem_of(&c.program.types, base_lc)
				}
				base_lc = strip_distinct_id(&c.program.types, base_lc)
				if types.kind_of(&c.program.types, base_lc) == .Soa && types.info_of(&c.program.types, base_lc).soa_kind != 1 {
					len_base_lc := arg.left
					if types.kind_of(&c.program.types, arg.left.type) == .Pointer {
						deref_lc := new_expr(c)
						deref_lc.kind = .Deref
						deref_lc.pos = arg.left.pos
						deref_lc.left = arg.left
						deref_lc.type = base_lc
						len_base_lc = deref_lc
					}
					out := new_expr(c)
					out.kind = .Len
					out.type = types.INT
					out.pos = e.pos
					out.left = len_base_lc
					return out
				}
			}
			if arg_kind == .Array || arg_kind == .Simd {
				out := new_expr(c)
				out.kind = .Int_Literal
				out.type = types.INT
				out.pos = e.pos
				out.int_value = u64(types.info_of(&c.program.types, arg.type).array_len)
				return out
			}
			if arg_kind == .Map {
				out := new_expr(c)
				out.kind = .Len
				out.type = types.INT
				out.pos = e.pos
				out.left = arg
				return out
			}
			if arg_kind == .Soa && types.info_of(&c.program.types, arg.type).soa_kind == 1 {
				out := new_expr(c)
				out.kind = .Int_Literal
				out.type = types.INT
				out.pos = e.pos
				out.int_value = u64(types.info_of(&c.program.types, arg.type).array_len)
				return out
			}
			if arg_kind == .Soa_Pointer {
				soa_ty_lp := types.elem_of(&c.program.types, arg.type)
				elem_ty_lp := types.elem_of(&c.program.types, soa_ty_lp)
				ek_lp := types.kind_of(&c.program.types, elem_ty_lp)
				if ek_lp == .Array || ek_lp == .Simd {
					out := new_expr(c)
					out.kind = .Int_Literal
					out.type = types.INT
					out.pos = e.pos
					out.int_value = u64(types.info_of(&c.program.types, elem_ty_lp).array_len)
					return out
				}
				diag.add(c.diags, e.pos, "'len' is not supported for '%s'", type_name(&c.program.types, arg.type))
				return nil
			}
			if arg_kind == .String || arg_kind == .Slice || arg_kind == .CString || arg_kind == .Dynamic || arg_kind == .Soa {
				out := new_expr(c)
				out.kind = .Len
				out.type = types.INT
				out.pos = e.pos
				out.left = arg
				return out
			}
diag.add(c.diags, e.pos, "'len' is only supported for arrays, strings, slices, and cstrings")
			return nil
		}
		if callee_index < 0 && e.name == "cstring" {
			if len(e.args) != 1 {
				diag.add(c.diags, e.pos, "'cstring' conversion expects exactly 1 argument, got %d", len(e.args))
				return nil
			}
			arg := check_expr(c, e.args[0], false)
			if arg == nil {
				return nil
			}
			arg_kind := types.kind_of(&c.program.types, arg.type)
			if arg_kind != .String && arg_kind != .CString && arg_kind != .Rawptr && !((arg_kind == .Pointer || arg_kind == .Multi_Pointer) && types.elem_of(&c.program.types, arg.type) == types.U8) {
				diag.add(c.diags, e.pos, "'cstring' conversion requires a 'string' or 'cstring' argument, got %s", type_name(&c.program.types, arg.type))
				return nil
			}
			out := new_expr(c)
			out.kind = .To_CString
			out.type = types.CSTRING
			out.pos = e.pos
			out.left = arg
			return out
		}
		if callee_index < 0 {
			conv_base := call_cb
			target_type, is_conversion := conversion_target(e.name)
			if !is_conversion {
				if tid, tid_ok := type_id_from_name(&c.program.types, e.name); tid_ok && (types.is_integer(&c.program.types, tid) || types.is_float(&c.program.types, tid) || types.kind_of(&c.program.types, tid) == .Bool || types.kind_of(&c.program.types, tid) == .Pointer || types.kind_of(&c.program.types, tid) == .Rawptr || types.kind_of(&c.program.types, tid) == .Simd || types.kind_of(&c.program.types, tid) == .Struct || types.kind_of(&c.program.types, tid) == .String || types.kind_of(&c.program.types, tid) == .CString || types.kind_of(&c.program.types, tid) == .Slice || types.kind_of(&c.program.types, tid) == .Array || types.kind_of(&c.program.types, tid) == .Bit_Set || types.kind_of(&c.program.types, tid) == .Dynamic || types.kind_of(&c.program.types, tid) == .Map || types.kind_of(&c.program.types, tid) == .Quaternion64 || types.kind_of(&c.program.types, tid) == .Quaternion128 || types.kind_of(&c.program.types, tid) == .Quaternion256 || types.kind_of(&c.program.types, tid) == .Complex64 || types.kind_of(&c.program.types, tid) == .Complex128 || types.kind_of(&c.program.types, tid) == .Matrix) {
					target_type = tid
					is_conversion = true
				}
			}
			if !is_conversion {
				target_type, is_conversion = conversion_target(conv_base)
			}
			if !is_conversion {
				if tid2, tid2_ok := type_id_from_name(&c.program.types, conv_base); tid2_ok && (types.is_integer(&c.program.types, tid2) || types.is_float(&c.program.types, tid2) || types.kind_of(&c.program.types, tid2) == .Pointer || types.kind_of(&c.program.types, tid2) == .Rawptr || types.kind_of(&c.program.types, tid2) == .Simd || tid2 == types.BOOL || types.kind_of(&c.program.types, tid2) == .Array) {
					target_type = tid2
					is_conversion = true
				}
			}
			if !is_conversion {
				if sid2, sok2 := types.lookup_subst(&c.program.types, e.name); sok2 {
					target_type = sid2
					is_conversion = true
				}
			}
			if !is_conversion {
				enum_id := find_enum_by_name(&c.program.types, c.enums, e.name)
				if enum_id != types.INVALID {
					target_type = enum_id
					is_conversion = true
				} else {
					named_id := types.find_named(&c.program.types, e.name)
					if named_id != types.INVALID && (types.is_distinct(&c.program.types, named_id) || types.kind_of(&c.program.types, named_id) == .Union) {
						target_type = named_id
						is_conversion = true
					}
				}
			}
			if !is_conversion {
				suf_buf_cs := make([]u8, 1 + len(conv_base))
				suf_buf_cs[0] = '$'
				copy(suf_buf_cs[1:], conv_base)
				sid_cs := types.find_by_suffix(&c.program.types, string(suf_buf_cs))
				delete(suf_buf_cs)
				if sid_cs != types.INVALID && (types.is_distinct(&c.program.types, sid_cs) || types.kind_of(&c.program.types, sid_cs) == .Union || types.kind_of(&c.program.types, sid_cs) == .Slice || types.kind_of(&c.program.types, sid_cs) == .Pointer || types.kind_of(&c.program.types, sid_cs) == .Struct) {
					target_type = sid_cs
					is_conversion = true
				}
			}
			if is_conversion {
				if len(e.args) != 1 {
					diag.add(c.diags, e.pos, "'%s' conversion expects exactly 1 argument, got %d", e.name, len(e.args))
					return nil
				}
				saved_exp_conv := c.expected_type
				saved_no_lit_conv := c.expected_type_no_literal_coerce
				c.expected_type = target_type
				c.expected_type_no_literal_coerce = true
				arg := check_expr(c, e.args[0], false)
				c.expected_type = saved_exp_conv
				c.expected_type_no_literal_coerce = saved_no_lit_conv
				if arg == nil {
					return nil
				}
				if arg.kind == .Local && arg.local >= 0 && arg.local < len(c.procedure.locals) && c.procedure.locals[arg.local].is_ref && types.kind_of(&c.program.types, arg.type) == .Pointer {
					deref_arg2 := new_expr(c)
					deref_arg2.kind = .Deref
					deref_arg2.pos = arg.pos
					deref_arg2.left = arg
					deref_arg2.type = types.elem_of(&c.program.types, arg.type)
					arg = deref_arg2
				}
				if arg.type == target_type {
					return arg
				}
				if types.is_float(&c.program.types, target_type) && is_const_int_expr(arg) {
					if lo_cv, hi_cv, neg_cv, ok_cv := checked_const_int_value128(arg); ok_cv {
						arg.kind = .Float_Literal
						arg.type = target_type
						arg.float_value = const128_mag_to_f64(lo_cv, hi_cv, neg_cv)
						arg.left = nil
						arg.right = nil
						arg.args = nil
						return arg
					}
				}
				arg_kind := types.kind_of(&c.program.types, arg.type)
				if types.kind_of(&c.program.types, target_type) == .Union {
					if coerce_expr(c, arg, target_type) {
						return arg
					}
					diag.add(c.diags, e.pos, "'%s' conversion cannot convert %s to %s", e.name, type_name(&c.program.types, arg.type), type_name(&c.program.types, target_type))
					return nil
				}
				target_kind_str := types.kind_of(&c.program.types, target_type)
				if target_kind_str == .String && arg_kind == .CString {
					if string_enc_mismatch(&c.program.types, arg.type, target_type) && arg.kind != .String_Literal {
						diag.add(c.diags, e.pos, "Cannot cast '%s' as '%s' from '%s'", type_name(&c.program.types, arg.type), type_name(&c.program.types, target_type), type_name(&c.program.types, arg.type))
						return nil
					}
					out := new_expr(c)
					out.kind = .Conversion
					out.type = target_type
					out.pos = e.pos
					out.left = arg
					return out
				}
				if target_kind_str == .String && arg_kind == .String {
					if string_enc_mismatch(&c.program.types, arg.type, target_type) && arg.kind != .String_Literal {
						diag.add(c.diags, e.pos, "Cannot cast '%s' as '%s' from '%s'", type_name(&c.program.types, arg.type), type_name(&c.program.types, target_type), type_name(&c.program.types, arg.type))
						return nil
					}
					out := new_expr(c)
					out.kind = .Conversion
					out.type = target_type
					out.pos = e.pos
					out.left = arg
					return out
				}
				if target_kind_str == .String && arg_kind == .Slice && types.elem_of(&c.program.types, arg.type) == types.U8 {
					out := new_expr(c)
					out.kind = .Transmute
					out.type = target_type
					out.pos = e.pos
					out.left = arg
					return out
				}
				if target_kind_str == .String && (arg_kind == .Slice || arg_kind == .Multi_Pointer || arg_kind == .Array) {
					out := new_expr(c)
					out.kind = .Transmute
					out.type = target_type
					out.pos = e.pos
					out.left = arg
					return out
				}
				if arg.kind == .Nil_Literal {
					wt_k := types.kind_of(&c.program.types, target_type)
					if wt_k == .Pointer || wt_k == .Multi_Pointer || wt_k == .Rawptr || wt_k == .Slice || wt_k == .String || wt_k == .CString || wt_k == .Procedure || wt_k == .Any || wt_k == .Union || wt_k == .Soa || types.is_enum(&c.program.types, target_type) {
						out := new_expr(c)
						out.kind = .Nil_Literal
						out.type = target_type
						out.pos = e.pos
						return out
					}
				}
				if target_kind_str == .CString && (arg_kind == .String || arg_kind == .CString || ((arg_kind == .Pointer || arg_kind == .Multi_Pointer) && types.elem_of(&c.program.types, arg.type) == types.U8)) {
					if ((arg_kind == .String || arg_kind == .CString) && string_enc_mismatch(&c.program.types, arg.type, target_type) && arg.kind != .String_Literal) {
						diag.add(c.diags, e.pos, "Cannot cast '%s' as '%s' from '%s'", type_name(&c.program.types, arg.type), type_name(&c.program.types, target_type), type_name(&c.program.types, arg.type))
						return nil
					}
					out := new_expr(c)
					out.kind = .To_CString
					out.type = target_type
					out.pos = e.pos
					out.left = arg
					return out
				}
				if target_kind_str == .CString && arg_kind == .Rawptr {
					out := new_expr(c)
					out.kind = .Conversion
					out.type = target_type
					out.pos = e.pos
					out.left = arg
					return out
				}
				if (target_type == types.RAWPTR || target_kind_str == .CString) && (arg_kind == .Pointer || arg_kind == .Multi_Pointer || arg_kind == .Rawptr || arg_kind == .CString || arg_kind == .String || arg_kind == .Slice || arg_kind == .Dynamic) {
					out := new_expr(c)
					out.kind = .Conversion
					out.type = target_type
					out.pos = e.pos
					out.left = arg
					return out
				}
				if !types.is_integer_kind(arg_kind) && (arg_kind != .F16 && arg_kind != .F32 && arg_kind != .F64) && arg_kind != .Typeid && arg_kind != .Context && !types.is_enum(&c.program.types, arg.type) && !types.is_distinct(&c.program.types, arg.type) && arg_kind != .Bit_Set && !(arg_kind == .Simd && types.kind_of(&c.program.types, target_type) == .Simd) && !(arg_kind == .Bool && types.is_integer_kind(types.kind_of(&c.program.types, target_type))) && !(types.is_integer_kind(types.kind_of(&c.program.types, target_type)) && (arg_kind == .Pointer || arg_kind == .Multi_Pointer || arg_kind == .Rawptr || arg_kind == .CString)) && !(types.is_complex(&c.program.types, arg.type) && types.is_complex(&c.program.types, target_type)) && !(types.is_quaternion(&c.program.types, arg.type) && types.is_quaternion(&c.program.types, target_type)) && !((types.is_complex(&c.program.types, arg.type) && types.is_quaternion(&c.program.types, target_type)) || (types.is_quaternion(&c.program.types, arg.type) && types.is_complex(&c.program.types, target_type))) && !(target_type == types.RAWPTR && arg_kind == .Procedure) && !(types.kind_of(&c.program.types, target_type) == .Bool && arg_kind == .Bool) && !(types.is_distinct(&c.program.types, target_type) && types.elem_of(&c.program.types, target_type) == arg.type) && !(arg_kind == .Array && target_kind_str == .Array) && arg.type != target_type {
diag.add(c.diags, e.pos, "'%s' conversion requires a numeric argument, got %s", e.name, type_name(&c.program.types, arg.type))
					return nil
				}
				if types.is_integer(&c.program.types, target_type) && types.integer_size(&c.program.types, target_type) >= 16 && (arg.type == types.INT || arg.type == types.RUNE) {
					if arg.kind == .Int_Literal {
						if !int_literal_fits_type128(&c.program.types, arg.int_value, arg.int_hi, target_type) {
							diag.add(c.diags, e.pos, "integer literal cannot be represented by type %s", type_name(&c.program.types, target_type))
							return nil
						}
						arg.type = target_type
					} else if arg.kind == .Unary && arg.unary_op == .Neg && arg.left != nil && arg.left.kind == .Int_Literal {
						if _, _, is_neg_conv := negative_int_literal_magnitude(arg); is_neg_conv {
							if !coerce_expr(c, arg, target_type) {
								diag.add(c.diags, e.pos, "integer literal cannot be represented by type %s", type_name(&c.program.types, target_type))
								return nil
							}
						}
					}
				}
				if target_kind_str == .Simd && arg_kind != .Simd {
					if coerce_expr(c, arg, target_type) {
						return arg
					}
					if simd_broadcast_coerce(c, arg, target_type) {
						return arg
					}
				}
				if target_kind_str == .Matrix && arg_kind != .Matrix {
					if coerce_expr(c, arg, target_type) {
						return arg
					}
				}
				out := new_expr(c)
				out.kind = .Conversion
				out.type = target_type
				out.pos = e.pos
				out.left = arg
				return out
			}
		}
		if callee_index < 0 && call_cb == "__entry_point" {
			if mi_ep := find_proc(c.program, "main"); mi_ep >= 0 {
				callee_index = mi_ep
			}
		}
		if callee_index < 0 {
			// Generic type used as a value: Chan(int, .Both) is a typeid.
			is_generic_type_gt := false
			for g_gt in c.program.types.generic_structs {
				if g_gt.name == e.name || same_base_name(g_gt.name, e.name) { is_generic_type_gt = true; break }
			}
			if !is_generic_type_gt {
				for g_gt2 in c.program.types.generic_unions {
					if g_gt2.name == e.name || same_base_name(g_gt2.name, e.name) { is_generic_type_gt = true; break }
				}
			}
			if is_generic_type_gt {
				te_gt := new(ast.Type_Expr)
				te_gt.kind = .Named
				te_gt.name = e.name
				te_gt.pos = e.pos
				tas_gt := make([]^ast.Type_Expr, len(e.args))
				ok_ta_gt := true
				for arg_gt, ai_gt in e.args {
					if arg_gt.type_expr != nil {
						tas_gt[ai_gt] = arg_gt.type_expr
					} else if arg_gt.kind == .Ident {
						ta_gt := new(ast.Type_Expr)
						ta_gt.kind = .Named
						ta_gt.name = arg_gt.name
						ta_gt.pos = arg_gt.pos
						tas_gt[ai_gt] = ta_gt
					} else if arg_gt.kind == .Implicit_Selector {
						ta_gt2 := new(ast.Type_Expr)
						ta_gt2.kind = .Named
						ta_gt2.name = fmt.aprintf(".%s", arg_gt.name)
						ta_gt2.pos = arg_gt.pos
						tas_gt[ai_gt] = ta_gt2
					} else {
						ok_ta_gt = false
						break
					}
					_ = ai_gt
				}
				if ok_ta_gt {
					te_gt.type_args = tas_gt[:]
					if tid_gt, tid_gt_ok := resolve_type_expr(&c.program.types, te_gt, c.diags, "generic type"); tid_gt_ok && tid_gt != types.INVALID {
						out := new_expr(c)
						out.kind = .Int_Literal
						out.type = types.TYPEID
						out.pos = e.pos
						out.int_value = u64(tid_gt)
						return out
					}
					return nil
				}
			}
		}
		if callee_index < 0 && c.const_env != nil {
			if ci_cp := find_const(c.const_env, e.name); ci_cp >= 0 && resolve_const(c.const_env, ci_cp) {
				cv_cp := c.const_env.entries[ci_cp].value
				if types.kind_of(&c.program.types, cv_cp.type) == .Procedure && cv_cp.int_value < u64(len(c.program.procs)) {
					callee_index = int(cv_cp.int_value)
				}
			}
		}
		if callee_index < 0 {
			// Runtime builtin procs are mangled __pkgN$<name> with a low
			// package index; prefer the lowest-index base-name match.
			best_pkg_bi := 1 << 30
			for proc_bi, pi_bi in c.program.procs {
				if call_base_name(proc_bi.name) != call_base_name(e.name) {
					continue
				}
				pkg_num_bi := 1 << 30
				if len(proc_bi.name) > 6 && proc_bi.name[:5] == "__pkg" {
					pkg_num_bi = 0
					for ci_bi := 6; ci_bi < len(proc_bi.name) && proc_bi.name[ci_bi] >= '0' && proc_bi.name[ci_bi] <= '9'; ci_bi += 1 {
						pkg_num_bi = pkg_num_bi * 10 + int(proc_bi.name[ci_bi] - '0')
					}
				}
				if pkg_num_bi < best_pkg_bi {
					best_pkg_bi = pkg_num_bi
					callee_index = pi_bi
				}
			}
		}
		if callee_index < 0 && (e.name == "__builtin$x86_cpuid" || e.name == "__builtin$x86_xgetbv" || e.name == "__builtin$read_cycle_counter" || e.name == "__builtin$valgrind_client_request") {
			callee_index = ensure_stub_proc(c, e.name)
		}
		if callee_index < 0 {
			if scopes_lookup(&c.scopes, e.name) >= 0 {
				diag.add(c.diags, e.pos, "identifier '%s' is not a procedure", e.name)
			} else {
diag.add(c.diags, e.pos, "undeclared procedure '%s'", e.name)
			}
			return nil
		}
		callee := &c.program.procs[callee_index]
		param_count := callee.param_count
		targets := make([]int, len(e.args))
		spread_counts := make([]int, len(e.args))
		defer delete(spread_counts)
		defer delete(targets)
		filled := make([]bool, param_count)
		defer delete(filled)
		next_pos := 0
		extra_count := 0
		internal_variadic := callee.variadic_index >= 0
		spread_ai := -1
		extra_args := make([dynamic]int, 0, 2)
		defer delete(extra_args)
		for ai in 0 ..< len(e.args) {
			if e.args[ai].kind == .Spread {
				if !internal_variadic {
diag.add(c.diags, e.args[ai].pos, "spread arguments are only supported for internal variadic procedures")
					return nil
				}
				if spread_ai >= 0 || len(extra_args) > 0 {
					diag.add(c.diags, e.args[ai].pos, "a variadic call can have only one spread argument and no other variadic arguments")
					return nil
				}
				spread_ai = ai
				targets[ai] = -1
				continue
			}
			aname: string = ""
			if ai < len(e.arg_names) {
				aname = e.arg_names[ai]
			}
			if aname != "" {
				found := -1
				for pi in 0 ..< param_count {
					if named_param_matches(callee.locals[pi].name, aname) {
						found = pi
						break
					}
				}
				if found < 0 {
					diag.add(c.diags, e.args[ai].pos, "unknown named argument '%s' for procedure '%s'", aname, e.name)
					return nil
				}
				if internal_variadic && found == callee.variadic_index {
					if spread_ai >= 0 || len(extra_args) > 0 {
						diag.add(c.diags, e.args[ai].pos, "a variadic call can have only one spread argument and no other variadic arguments")
						return nil
					}
					spread_ai = ai
					targets[ai] = -1
					continue
				}
				if filled[found] {
					diag.add(c.diags, e.args[ai].pos, "duplicate argument for parameter '%s'", aname)
					return nil
				}
				targets[ai] = found
				filled[found] = true
				if found >= next_pos {
					next_pos = found + 1
				}
			} else {
				for next_pos < param_count && (filled[next_pos] || next_pos == callee.variadic_index) {
					next_pos += 1
				}
				spread_cnt := ast_multi_call_count(c, e.args[ai])
				if spread_cnt > 1 && !internal_variadic && next_pos + spread_cnt <= param_count {
					targets[ai] = next_pos
					spread_counts[ai] = spread_cnt
					for sj in 0 ..< spread_cnt {
						filled[next_pos + sj] = true
					}
					next_pos += spread_cnt
				} else if next_pos < param_count && !(internal_variadic && next_pos >= callee.variadic_index) {
					targets[ai] = next_pos
					filled[next_pos] = true
					next_pos += 1
				} else if internal_variadic {
					if spread_ai >= 0 {
						diag.add(c.diags, e.args[ai].pos, "a variadic call can have only one spread argument and no other variadic arguments")
						return nil
					}
					targets[ai] = -1
					append(&extra_args, ai)
				} else if callee.is_variadic {
					targets[ai] = param_count + extra_count
					extra_count += 1
				} else {
				diag.add(c.diags, e.pos, "procedure '%s' expects %d argument(s), got %d", e.name, param_count, len(e.args))
					return nil
				}
			}
		}
		for pi in 0 ..< param_count {
			if !filled[pi] && pi != callee.variadic_index {
				if pi >= len(callee.defaults) || callee.defaults[pi] == nil {
					diag.add(c.diags, e.pos, "procedure '%s' expects %d argument(s), got %d (missing '%s')", e.name, param_count, len(e.args), callee.locals[pi].name)
					return nil
				}
			}
		}

		out := new_expr(c)
		out.kind = .Call
		out.pos = e.pos
		out.callee = callee_index
		out.type = callee.return_type
		total_out := param_count + (0 if internal_variadic else extra_count)
		if total_out > 0 {
			out.args = make([]^checked.Expr, total_out)
		}
		pack_extras := make([dynamic]^checked.Expr, 0, 4)
		defer delete(pack_extras)
		for arg, ai in e.args {
			ti := targets[ai]
			if internal_variadic && ti == -1 && ai != spread_ai {
				saved_exp_arg := c.expected_type
				c.expected_type = callee.variadic_elem
				multi_cnt_v := ast_multi_call_count(c, arg)
				checked_extra: ^checked.Expr = nil
				if multi_cnt_v > 1 {
					checked_extra = check_expr_impl(c, arg, false, true)
				} else {
					checked_extra = check_expr(c, arg, false)
				}
				c.expected_type = saved_exp_arg
				if checked_extra == nil {
					return nil
				}
				if multi_cnt_v > 1 {
					cnt_v := call_return_count(c, checked_extra)
					if cnt_v <= 1 {
						diag.add(c.diags, arg.pos, "procedure call does not return multiple values for variadic expansion")
						return nil
					}
					for sj in 0 ..< cnt_v {
						rt_v := call_return_type_at(c, checked_extra, sj)
						mr_v := new_expr(c)
						mr_v.kind = .Multi_Result
						mr_v.pos = arg.pos
						mr_v.left = checked_extra
						mr_v.or_index = sj
						mr_v.type = rt_v
						if !coerce_expr(c, mr_v, callee.variadic_elem) {
							diag.add(c.diags, arg.pos, "variadic argument %d to '%s' has type %s, expected %s", ai + 1, e.name, type_name(&c.program.types, rt_v), type_name(&c.program.types, callee.variadic_elem))
							return nil
						}
						append(&pack_extras, mr_v)
					}
					continue
				}
				if !coerce_expr(c, checked_extra, callee.variadic_elem) {
					diag.add(c.diags, arg.pos, "variadic argument %d has type %s, expected %s", ai + 1, type_name(&c.program.types, checked_extra.type), type_name(&c.program.types, callee.variadic_elem))
					return nil
				}
				append(&pack_extras, checked_extra)
				continue
			}
			if ai == spread_ai {
				continue
			}
			if ti >= 0 && ti < param_count {
				convert_brace_literal(c, arg, callee.locals[ti].type)
			}
			saved_exp_arg2 := c.expected_type
			if ti >= 0 && ti < param_count {
				c.expected_type = callee.locals[ti].type
			}
			checked_arg: ^checked.Expr = nil
			if spread_counts[ai] > 1 {
				checked_arg = check_expr_impl(c, arg, false, true)
			} else {
				checked_arg = check_expr(c, arg, false)
			}
			c.expected_type = saved_exp_arg2
			if checked_arg == nil {
				return nil
			}
			if spread_counts[ai] > 1 && ti >= 0 && ti < param_count {
				cnt_sp := call_return_count(c, checked_arg)
				if cnt_sp != spread_counts[ai] {
					diag.add(c.diags, arg.pos, "procedure call returns %d value(s), but %d argument(s) remain", cnt_sp, spread_counts[ai])
					return nil
				}
				for sj in 0 ..< cnt_sp {
					pt_sp := callee.locals[ti + sj].type
					rt_sp := call_return_type_at(c, checked_arg, sj)
					mr_node := new_expr(c)
					mr_node.kind = .Multi_Result
					mr_node.pos = arg.pos
					mr_node.left = checked_arg
					mr_node.or_index = sj
					mr_node.type = rt_sp
					if !coerce_expr(c, mr_node, pt_sp) {
						diag.add(c.diags, arg.pos, "argument %d to '%s' has type %s, expected %s", ai + 1 + sj, e.name, type_name(&c.program.types, rt_sp), type_name(&c.program.types, pt_sp))
						return nil
					}
					mr_node.type = pt_sp
					out.args[ti + sj] = mr_node
				}
				continue
			}
			if ti < param_count {
				param_type := callee.locals[ti].type
				if !coerce_expr(c, checked_arg, param_type) {
					if (callee.locals[ti].any_int && types.is_integer(&c.program.types, checked_arg.type) && types.is_integer(&c.program.types, param_type)) || (callee.is_foreign && ((types.is_integer(&c.program.types, checked_arg.type) && types.is_integer(&c.program.types, param_type)) || (types.is_float(&c.program.types, checked_arg.type) && types.is_float(&c.program.types, param_type)) || (types.is_integer(&c.program.types, checked_arg.type) && types.is_float(&c.program.types, param_type)) || (types.is_float(&c.program.types, checked_arg.type) && types.is_integer(&c.program.types, param_type)))) {
						saved_ai := checked_arg^
						boxed_ai := new_expr(c)
						boxed_ai^ = saved_ai
						checked_arg.kind = .Conversion
						checked_arg.type = param_type
						checked_arg.left = boxed_ai
						checked_arg.right = nil
						checked_arg.args = nil
					} else if callee.is_foreign && types.kind_of(&c.program.types, param_type) == .CString && types.kind_of(&c.program.types, checked_arg.type) == .String {
						saved_cs := checked_arg^
						boxed_cs := new_expr(c)
						boxed_cs^ = saved_cs
						checked_arg.kind = .To_CString
						checked_arg.type = param_type
						checked_arg.left = boxed_cs
						checked_arg.right = nil
						checked_arg.args = nil
					} else {
diag.add(c.diags, arg.pos, "argument %d to '%s' has type %s, expected %s", ai + 1, e.name, type_name(&c.program.types, checked_arg.type), type_name(&c.program.types, param_type))
						return nil
					}
				}
				out.args[ti] = checked_arg
				continue
			}
			if checked_arg.type == types.VOID || checked_arg.type == types.INVALID {
				if checked_arg.kind == .Nil_Literal && callee.is_foreign {
					checked_arg.type = callee.variadic_elem if callee.variadic_elem != types.INVALID else types.RAWPTR
				} else {
					diag.add(c.diags, arg.pos, "variadic argument %d to '%s' has no value", ai + 1, e.name)
					return nil
				}
			}
			if checked_arg.kind == .String_Literal && checked_arg.type == types.STRING {
				coerce_expr(c, checked_arg, types.CSTRING)
			}
			if callee.is_foreign && types.kind_of(&c.program.types, callee.variadic_elem) == .CString && types.kind_of(&c.program.types, checked_arg.type) == .String {
				saved_cv := checked_arg^
				boxed_cv := new_expr(c)
				boxed_cv^ = saved_cv
				checked_arg.kind = .To_CString
				checked_arg.type = callee.variadic_elem
				checked_arg.left = boxed_cv
				checked_arg.right = nil
				checked_arg.args = nil
			}
			arg_kind := types.kind_of(&c.program.types, checked_arg.type)
			if callee.variadic_elem != types.ANY && !types.is_integer(&c.program.types, checked_arg.type) && arg_kind != .Bool && (arg_kind != .F16 && arg_kind != .F32 && arg_kind != .F64) && arg_kind != .CString && arg_kind != .Pointer && arg_kind != .Rawptr && !(callee.is_foreign && (arg_kind == .Bit_Set || arg_kind == .Procedure)) {
				diag.add(c.diags, arg.pos, "variadic argument %d to '%s' has type %s; variadic arguments must be scalars or pointers", ai + 1, e.name, type_name(&c.program.types, checked_arg.type))
				return nil
			}
			out.args[ti] = checked_arg
		}
		if internal_variadic {
			slice_type := types.add_slice(&c.program.types, callee.variadic_elem)
			if spread_ai >= 0 {
				spread_src := e.args[spread_ai]
				if spread_src.kind == .Spread { spread_src = spread_src.left }
				inner := check_expr(c, spread_src, false)
				if inner == nil {
					return nil
				}
				inner_kind := types.kind_of(&c.program.types, inner.type)
				if inner_kind != .Slice && inner_kind != .Dynamic && inner_kind != .Array {
					diag.add(c.diags, e.args[spread_ai].pos, "spread argument must be a slice, dynamic array, or array, got %s", type_name(&c.program.types, inner.type))
					return nil
				}
				if types.elem_of(&c.program.types, inner.type) != callee.variadic_elem {
					diag.add(c.diags, e.args[spread_ai].pos, "spread argument element type %s does not match variadic element type %s", type_name(&c.program.types, types.elem_of(&c.program.types, inner.type)), type_name(&c.program.types, callee.variadic_elem))
					return nil
				}
				spread_node := new_expr(c)
				spread_node.kind = .Spread
				spread_node.pos = e.args[spread_ai].pos
				spread_node.type = slice_type
				spread_node.left = inner
				out.args[callee.variadic_index] = spread_node
			} else {
				pack_node := new_expr(c)
				pack_node.kind = .Variadic_Pack
				pack_node.pos = e.pos
				pack_node.type = slice_type
				pack_node.args = make([]^checked.Expr, len(pack_extras))
				copy(pack_node.args, pack_extras[:])
				out.args[callee.variadic_index] = pack_node
			}
		}
		for pi in 0 ..< param_count {
			if out.args[pi] == nil {
				saved_exp_def := c.expected_type
				c.expected_type = callee.locals[pi].type
				convert_brace_literal(c, callee.defaults[pi], callee.locals[pi].type)
				default_checked := check_expr(c, callee.defaults[pi], false)
				c.expected_type = saved_exp_def
				if default_checked == nil {
					return nil
				}
				if default_checked.kind == .Caller_Location && e.call_loc != nil && e.call_loc.file != "" {
					default_checked.string_bytes = make([]u8, len(e.call_loc.file))
					copy(default_checked.string_bytes, e.call_loc.file)
					default_checked.int_value = u64(e.call_loc.line)
					default_checked.or_index = e.call_loc.col
					default_checked.loc_proc = e.call_loc.proc_name
				}
				param_type := callee.locals[pi].type
				if !coerce_expr(c, default_checked, param_type) {
					diag.add(c.diags, callee.defaults[pi].pos, "default argument %d has type %s, expected %s", pi + 1, type_name(&c.program.types, default_checked.type), type_name(&c.program.types, param_type))
					return nil
				}
				out.args[pi] = default_checked
			}
		}
		if len(callee.returns) > 1 {
			if callee.optional_ok {
				out.type = callee.returns[0].type
				if !allow_multi {
					out.single_optional = true
				}
			} else if !allow_multi {
diag.add(c.diags, e.pos, "procedure '%s' returns %d values; cannot use multiple return values as a single expression", e.name, len(callee.returns))
				return nil
			}
			if !callee.optional_ok {
				out.type = types.INVALID
			}
		}
		return out
	}
	return nil
}

@(private)
ctx_assign_stmt :: proc(c: ^Checker, dst_local: int, src_local: int, ty: types.ID, pos: int) -> ^checked.Stmt {
	s := new_stmt(c, .Assign, pos)
	s.assign_op = .Set
	lhs := new_expr(c)
	lhs.kind = .Local
	lhs.local = dst_local
	lhs.type = ty
	lhs.pos = pos
	rhs := new_expr(c)
	rhs.kind = .Local
	rhs.local = src_local
	rhs.type = ty
	rhs.pos = pos
	s.lhs = lhs
	s.expr = rhs
	return s
}

stmt_is_ctx_assign :: proc(stmt: ^ast.Stmt) -> bool {
	if stmt.kind != .Assign {
		return false
	}
	check_lhs :: proc(e: ^ast.Expr) -> bool {
		cur := e
		for cur != nil && cur.kind == .Field {
			cur = cur.left
		}
		return cur != nil && cur.kind == .Ident && cur.name == "context"
	}
	if stmt.lhs != nil && check_lhs(stmt.lhs) {
		return true
	}
	for l in stmt.lhs_list {
		if check_lhs(l) {
			return true
		}
	}
	return false
}

block_assigns_context :: proc(stmts: []^ast.Stmt, shadowed: bool) -> bool {
	// Only direct statements matter: nested blocks save/restore themselves
	// when their own check_block runs.
	shadow := shadowed
	for s in stmts {
		if s == nil {
			continue
		}
		if s.kind == .Var_Decl {
			if s.name == "context" {
				shadow = true
			}
			for n in s.names {
				if n == "context" {
					shadow = true
				}
			}
			continue
		}
		if !shadow && stmt_is_ctx_assign(s) {
			return true
		}
	}
	return false
}

// True when the ctx_saves stack holds an entry owned by the procedure
// currently being checked. Entries pushed by an outer proc (whose block
// check triggered this proc's lazy body check) must be ignored here.
ctx_has_own_save :: proc(c: ^Checker) -> bool {
	for o in c.ctx_save_owners {
		if o == c.procedure { return true }
	}
	return false
}

check_block :: proc(c: ^Checker, ast_stmts: []^ast.Stmt) -> ([]^checked.Stmt, bool) {
	scopes_push(&c.scopes)
	// Odin scopes `context` assignments to their block: save the implicit
	// context on entry and restore it on every exit path we handle here.
	ctx_save_local := -1
	ctx_ty: types.ID = types.INVALID
	if c.procedure != nil && c.procedure.context_local >= 0 && scopes_lookup(&c.scopes, "context") == c.procedure.context_local && block_assigns_context(ast_stmts, false) {
		ctx_ty = c.procedure.locals[c.procedure.context_local].type
		ctx_save_local = len(c.procedure.locals)
		append(&c.procedure.locals, checked.Local{name = "__ctx_save", type = ctx_ty, pos = 0})
		scopes_declare(&c.scopes, "__ctx_save", ctx_save_local)
		append(&c.ctx_saves, ctx_save_local)
		append(&c.ctx_save_owners, c.procedure)
	}
	// Fast path: no save needed here and no outer saves to restore at
	// direct exits — keep the original fixed-size output array.
	needs_dyn_cb := ctx_save_local >= 0
	if !needs_dyn_cb && ctx_has_own_save(c) {
		for s in ast_stmts {
			if s.kind == .Return || s.kind == .Break || s.kind == .Continue {
				needs_dyn_cb = true
				break
			}
		}
	}
	if !needs_dyn_cb {
		out := make([]^checked.Stmt, len(ast_stmts))
		ok := true
		for s, i in ast_stmts {
			nd_silent := len(c.diags.items)
			saved_exp_stmt := c.expected_type
			cs, cs_ok := check_stmt(c, s)
			c.expected_type = saved_exp_stmt
			if !cs_ok {
				ok = false
				break
			}
			out[i] = cs
		}
		scopes_pop(&c.scopes)
		if !ok {
			delete(out)
			return nil, false
		}
		return out, true
	}
	capacity_cb := len(ast_stmts) + 2 + 4 * len(c.ctx_saves)
	out := make([dynamic]^checked.Stmt, 0, capacity_cb)
	ok := true
	if ctx_save_local >= 0 {
		append(&out, ctx_assign_stmt(c, ctx_save_local, c.procedure.context_local, ctx_ty, 0))
	}
	if ctx_ty == types.INVALID && c.procedure != nil && c.procedure.context_local >= 0 {
		ctx_ty = c.procedure.locals[c.procedure.context_local].type
	}
	for s in ast_stmts {
		nd_silent := len(c.diags.items)
		// Restore context before direct return/break/continue exits.
		if ctx_save_local >= 0 && (s.kind == .Return || s.kind == .Break || s.kind == .Continue) {
			append(&out, ctx_assign_stmt(c, c.procedure.context_local, ctx_save_local, ctx_ty, s.pos))
		} else if ctx_save_local < 0 && (s.kind == .Return || s.kind == .Break || s.kind == .Continue) && ctx_has_own_save(c) {
			for si := len(c.ctx_saves) - 1; si >= 0; si -= 1 {
				if c.ctx_save_owners[si] != c.procedure { continue }
				append(&out, ctx_assign_stmt(c, c.procedure.context_local, c.ctx_saves[si], ctx_ty, s.pos))
			}
		}
		saved_exp_stmt2 := c.expected_type
		cs, cs_ok := check_stmt(c, s)
		c.expected_type = saved_exp_stmt2
		if !cs_ok {
			ok = false
			break
		}
		append(&out, cs)
	}
	if ctx_save_local >= 0 {
		resize(&c.ctx_saves, len(c.ctx_saves) - 1)
		resize(&c.ctx_save_owners, len(c.ctx_save_owners) - 1)
	}
	scopes_pop(&c.scopes)
	if !ok {
		delete(out)
		return nil, false
	}
	if ctx_save_local >= 0 {
		append(&out, ctx_assign_stmt(c, c.procedure.context_local, ctx_save_local, ctx_ty, 0))
	}
	return out[:], true
}

@(private)
call_return_count :: proc(c: ^Checker, e: ^checked.Expr) -> int {
	if e == nil {
		return 1
	}
	if e.kind == .Address_Of && e.or_index == 1 {
		return 2
	}
	if e.kind == .Type_Assert {
		return 1 + e.or_index
	}
	if e.kind == .Make && e.or_index == 1 {
		return 2
	}
	if e.kind == .New_Alloc {
		return 2
	}
	if e.kind == .Overflow_Op {
		return 2
	}
	if e.kind == .Simd_Deinterleave {
		return e.or_index
	}
	if e.kind == .Atomic && e.or_index == 6 {
		return 2
	}
	if e.kind == .Append {
		return 2
	}
	if e.kind == .Pop && e.or_index == 1 {
		return 2
	}
	if e.kind == .Index && e.left != nil && types.kind_of(&c.program.types, e.left.type) == .Map {
		return 2
	}
	if e.kind != .Call {
		return 1
	}
	if e.callee >= 0 {
		return len(c.program.procs[e.callee].returns)
	}
	return len(types.proc_data(&c.program.types, e.left.type).returns)
}

@(private)
call_return_type_at :: proc(c: ^Checker, e: ^checked.Expr, index: int) -> types.ID {
	if e.kind == .Address_Of && e.or_index == 1 {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Index && e.left != nil && types.kind_of(&c.program.types, e.left.type) == .Map {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Append {
		if index == 0 { return types.INT }
		if ae_ap := types.find_by_suffix(&c.program.types, "$Allocator_Error"); ae_ap != types.INVALID { return ae_ap }
		return types.RAWPTR
	}
	if e.kind == .Pop && e.or_index == 1 {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Make && e.or_index == 1 {
		if index == 0 { return e.type }
		if ae_mo := types.find_by_suffix(&c.program.types, "$Allocator_Error"); ae_mo != types.INVALID { return ae_mo }
		return types.RAWPTR
	}
	if e.kind == .New_Alloc {
		if index == 0 { return e.type }
		if ae_no := types.find_by_suffix(&c.program.types, "$Allocator_Error"); ae_no != types.INVALID { return ae_no }
		return types.RAWPTR
	}
	if e.kind == .Overflow_Op {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Simd_Deinterleave {
		return types.add_simd(&c.program.types, types.elem_of(&c.program.types, e.left.type), types.info_of(&c.program.types, e.left.type).array_len / e.or_index)
	}
	if e.kind == .Type_Assert {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Atomic && e.or_index == 6 {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Free {
		return e.type
	}
	if e.kind == .Conversion || e.kind == .Transmute {
		return e.type
	}
	if e.kind != .Call {
		return e.type if index == 0 else types.INVALID
	}
	if e.callee >= 0 {
		rets_cr := c.program.procs[e.callee].returns
		if index < 0 || index >= len(rets_cr) {
			return types.VOID
		}
		return rets_cr[index].type
	}
	return types.proc_data(&c.program.types, e.left.type).returns[index]
}

@(private)
Multi_RHS :: struct {
	exprs: []^checked.Expr,
	is_call_spread: bool,
	callee: int,
	return_types: []types.ID,
	assert_target: types.ID,
	is_or_return: bool,
	or_err_index: int,
	err_type: types.ID,
	or_action: u8,
	or_label: string,
}

@(private)
multi_rhs_value_type :: proc(c: ^Checker, rhs: Multi_RHS, index: int) -> types.ID {
	if rhs.is_call_spread {
		if rhs.callee == -2 {
			return rhs.assert_target if index == 0 else types.BOOL
		}
		if rhs.return_types != nil && index < len(rhs.return_types) {
			return rhs.return_types[index]
		}
		if rhs.callee < 0 && len(rhs.exprs) > 0 {
			return call_return_type_at(c, rhs.exprs[0], index)
		}
		if rhs.callee >= 0 && index < len(c.program.procs[rhs.callee].returns) {
			return c.program.procs[rhs.callee].returns[index].type
		}
		return types.INVALID
	}
	if index < len(rhs.exprs) {
		return rhs.exprs[index].type
	}
	return types.INVALID
}

// Check the right-hand side of a multi-value declaration/assignment. A single
// call returning multiple values may supply all values; otherwise the
// comma-separated expression list must have exactly `count` single values.
@(private)
check_multi_rhs :: proc(c: ^Checker, ast_exprs: []^ast.Expr, single: ^ast.Expr, count: int, label: string, pos: int, expected: []types.ID = nil) -> (rhs: Multi_RHS, ok: bool) {
	ast_list: []^ast.Expr
	temp_list: []^ast.Expr = nil
	if ast_exprs != nil {
		ast_list = ast_exprs
	} else if single != nil {
		temp_list = make([]^ast.Expr, 1)
		temp_list[0] = single
		ast_list = temp_list
	}
	defer if temp_list != nil {
		delete(temp_list)
	}
	if len(ast_list) == 0 {
		diag.add(c.diags, pos, "%s mismatch: expected %d value(s), got none", label, count)
		return {}, false
	}
	if len(ast_list) == 1 && ast_list[0].kind == .Address_Of && ast_list[0].left != nil {
		addr_ast := ast_list[0]
		inner_ast := addr_ast.left
		if inner_ast.kind == .Type_Assert {
			if count != 2 {
				diag.add(c.diags, pos, "%s mismatch: address of type assertion provides 2 values, got %d target(s)", label, count)
				return {}, false
			}
			inner_checked := check_expr_impl(c, inner_ast, false, true)
			if inner_checked == nil {
				return {}, false
			}
			addr_checked := new_expr(c)
			addr_checked.kind = .Address_Of
			addr_checked.pos = addr_ast.pos
			addr_checked.left = inner_checked
			addr_checked.type = types.add_pointer(&c.program.types, inner_checked.type)
			addr_checked.or_index = 1
			exprs := make([]^checked.Expr, 1)
			exprs[0] = addr_checked
			rt_types := make([]types.ID, 2)
			rt_types[0] = addr_checked.type
			rt_types[1] = types.BOOL
			return Multi_RHS{exprs = exprs, is_call_spread = true, callee = -8, return_types = rt_types}, true
		}
		if inner_ast.kind == .Index {
			probe_addr := check_expr(c, inner_ast, false)
			if probe_addr == nil {
				return {}, false
			}
			probe_addr_map := probe_addr.left.type
			if types.kind_of(&c.program.types, probe_addr_map) == .Pointer {
				probe_addr_map = types.elem_of(&c.program.types, probe_addr_map)
			}
			if types.kind_of(&c.program.types, probe_addr_map) == .Map {
				if count != 2 {
					diag.add(c.diags, pos, "%s mismatch: address of map index provides 2 values, got %d target(s)", label, count)
					return {}, false
				}
				addr_checked := new_expr(c)
				addr_checked.kind = .Address_Of
				addr_checked.pos = addr_ast.pos
				addr_checked.left = probe_addr
				addr_checked.type = types.add_pointer(&c.program.types, probe_addr.type)
				addr_checked.or_index = 1
				exprs := make([]^checked.Expr, 1)
				exprs[0] = addr_checked
				rt_types := make([]types.ID, 2)
				rt_types[0] = addr_checked.type
				rt_types[1] = types.BOOL
				return Multi_RHS{exprs = exprs, is_call_spread = true, callee = -8, return_types = rt_types}, true
			}
			if count == 1 {
				exprs := make([]^checked.Expr, 1)
				exprs[0] = probe_addr
				return Multi_RHS{exprs = exprs}, true
			}
		}
	}
	if len(ast_list) == 1 && ast_list[0].kind == .Index {
		probe := check_expr(c, ast_list[0], false)
		if probe == nil {
			return {}, false
		}
		probe_map_type := probe.left.type
		if types.kind_of(&c.program.types, probe_map_type) == .Pointer {
			probe_map_type = types.elem_of(&c.program.types, probe_map_type)
		}
		if types.kind_of(&c.program.types, probe_map_type) == .Map {
			if count != 2 {
				diag.add(c.diags, pos, "%s mismatch: map index provides 2 values, got %d target(s)", label, count)
				return {}, false
			}
			ok_probe := new_expr(c)
			ok_probe.kind = .Index
			ok_probe.pos = probe.pos
			ok_probe.left = probe.left
			ok_probe.right = probe.right
			ok_probe.type = types.BOOL
			ok_probe.or_index = 1
			exprs := make([]^checked.Expr, 2)
			exprs[0] = probe
			exprs[1] = ok_probe
			return Multi_RHS{exprs = exprs}, true
		}
		if count == 1 {
			exprs := make([]^checked.Expr, 1)
			exprs[0] = probe
			return Multi_RHS{exprs = exprs}, true
		}
		diag.add(c.diags, pos, "%s mismatch: expected %d value(s), got 1", label, count)
		return {}, false
	}
	if len(ast_list) == 1 && (ast_list[0].kind == .Or_Return || ast_list[0].kind == .Or_Break || ast_list[0].kind == .Or_Continue) {
		checked_or := check_expr(c, ast_list[0], false)
		if checked_or == nil || checked_or.left == nil {
			return {}, false
		}
		call_expr_mo := checked_or.left
		callee_count_mo := call_return_count(c, call_expr_mo)
		if callee_count_mo != count + 1 {
			diag.add(c.diags, pos, "%s mismatch: expected %d value(s), got 1", label, count)
			return {}, false
		}
		exprs_mo := make([]^checked.Expr, 1)
		exprs_mo[0] = call_expr_mo
		rt_types_mo: []types.ID = nil
		assert_target_mo := types.INVALID
		callee_field_mo := call_expr_mo.callee
		if call_expr_mo.kind == .Append {
			callee_field_mo = -5
			rt_types_mo = make([]types.ID, 2)
			rt_types_mo[0] = types.INT
			rt_types_mo[1] = types.RAWPTR if types.find_by_suffix(&c.program.types, "$Allocator_Error") == types.INVALID else types.find_by_suffix(&c.program.types, "$Allocator_Error")
		} else if call_expr_mo.kind == .Make && call_expr_mo.or_index == 1 {
			callee_field_mo = -3
			rt_types_mo = make([]types.ID, 2)
			rt_types_mo[0] = call_expr_mo.type
			rt_types_mo[1] = types.RAWPTR if types.find_by_suffix(&c.program.types, "$Allocator_Error") == types.INVALID else types.find_by_suffix(&c.program.types, "$Allocator_Error")
		} else if call_expr_mo.kind == .Overflow_Op {
			callee_field_mo = -4
			rt_types_mo = make([]types.ID, 2)
			rt_types_mo[0] = call_expr_mo.type
			rt_types_mo[1] = types.BOOL
		} else if call_expr_mo.kind == .Type_Assert {
			callee_field_mo = -2
			assert_target_mo = call_expr_mo.type
		} else if call_expr_mo.kind == .Simd_Deinterleave {
			callee_field_mo = -10
		} else if call_expr_mo.callee < 0 {
			rt_types_mo = types.proc_data(&c.program.types, call_expr_mo.left.type).returns[:]
		}
		or_action_mo: u8 = 1
		if ast_list[0].kind == .Or_Break { or_action_mo = 2 }
		if ast_list[0].kind == .Or_Continue { or_action_mo = 3 }
		return Multi_RHS{exprs = exprs_mo, is_call_spread = true, callee = callee_field_mo, return_types = rt_types_mo, assert_target = assert_target_mo, is_or_return = ast_list[0].kind == .Or_Return, or_err_index = checked_or.or_index, err_type = call_return_type_at(c, call_expr_mo, callee_count_mo - 1), or_action = or_action_mo, or_label = checked_or.label}, true
	}
	if len(ast_list) == 1 && (ast_list[0].kind == .Call || ast_list[0].kind == .Type_Assert) {
		checked_call := check_expr_impl(c, ast_list[0], false, true)
		if checked_call == nil {
			return {}, false
		}
		callee_count := call_return_count(c, checked_call)
		if callee_count > 1 {
			if callee_count != count {
				diag.add(c.diags, pos, "%s mismatch: %d target(s) but procedure returns %d value(s)", label, count, callee_count)
				return {}, false
			}
			exprs := make([]^checked.Expr, 1)
			exprs[0] = checked_call
			rt_types: []types.ID = nil
			assert_target := types.INVALID
			callee_field := checked_call.callee
			if checked_call.kind == .Append {
				callee_field = -5
				rt_types = make([]types.ID, 2)
				rt_types[0] = types.INT
				rt_types[1] = types.RAWPTR if types.find_by_suffix(&c.program.types, "$Allocator_Error") == types.INVALID else types.find_by_suffix(&c.program.types, "$Allocator_Error")
			} else if checked_call.kind == .Make && checked_call.or_index == 1 {
				callee_field = -3
				rt_types = make([]types.ID, 2)
				rt_types[0] = checked_call.type
				rt_types[1] = types.RAWPTR if types.find_by_suffix(&c.program.types, "$Allocator_Error") == types.INVALID else types.find_by_suffix(&c.program.types, "$Allocator_Error")
			} else if checked_call.kind == .Overflow_Op {
				callee_field = -4
				rt_types = make([]types.ID, 2)
				rt_types[0] = checked_call.type
				rt_types[1] = types.BOOL
			} else if checked_call.kind == .New_Alloc {
				callee_field = -7
				rt_types = make([]types.ID, 2)
				rt_types[0] = checked_call.type
				rt_types[1] = types.RAWPTR if types.find_by_suffix(&c.program.types, "$Allocator_Error") == types.INVALID else types.find_by_suffix(&c.program.types, "$Allocator_Error")
			} else if checked_call.kind == .Pop && checked_call.or_index == 1 {
				callee_field = -9
				rt_types = make([]types.ID, 2)
				rt_types[0] = checked_call.type
				rt_types[1] = types.BOOL
			} else if checked_call.kind == .Atomic && checked_call.or_index == 6 {
				callee_field = -6
				rt_types = make([]types.ID, 2)
				rt_types[0] = checked_call.type
				rt_types[1] = types.BOOL
			} else if checked_call.kind == .Type_Assert {
				callee_field = -2
				assert_target = checked_call.type
			} else if checked_call.kind == .Simd_Deinterleave {
				callee_field = -10
			} else if checked_call.callee < 0 {
				rt_types = types.proc_data(&c.program.types, checked_call.left.type).returns[:]
			}
			return Multi_RHS{exprs = exprs, is_call_spread = true, callee = callee_field, return_types = rt_types, assert_target = assert_target}, true
		}
		if count != 1 {
diag.add(c.diags, pos, "%s mismatch: %d target(s) but expression provides 1 value", label, count)
			return {}, false
		}
		exprs := make([]^checked.Expr, 1)
		exprs[0] = checked_call
		return Multi_RHS{exprs = exprs}, true
	}
	if len(ast_list) != count {
	diag.add(c.diags, pos, "%s mismatch: expected %d value(s), got %d", label, count, len(ast_list))
		return {}, false
	}
	exprs := make([]^checked.Expr, count)
	for a, i in ast_list {
		saved_exp_mrhs := c.expected_type
		if expected != nil && i < len(expected) && expected[i] != types.INVALID {
			c.expected_type = expected[i]
		}
		ce := check_expr(c, a, false)
		c.expected_type = saved_exp_mrhs
		if ce == nil {
			delete(exprs)
			return {}, false
		}
		if ce.type == types.VOID || (ce.type == types.INVALID && ce.kind != .Nil_Literal) {
			diag.add(c.diags, a.pos, "expression has no value")
			delete(exprs)
			return {}, false
		}
		exprs[i] = ce
	}
	return Multi_RHS{exprs = exprs}, true
}

@(private)
synth_ident :: proc(name: string, pos: int) -> ^ast.Expr {
	e := new(ast.Expr)
	e.kind = .Ident
	e.pos = pos
	e.name = name
	return e
}

synth_int :: proc(v: u64, pos: int) -> ^ast.Expr {
	e := new(ast.Expr)
	e.kind = .Int_Literal
	e.pos = pos
	e.int_value = v
	return e
}

synth_stmt :: proc(kind: ast.Stmt_Kind, pos: int) -> ^ast.Stmt {
	st := new(ast.Stmt)
	st.kind = kind
	st.pos = pos
	return st
}

synth_name :: proc(prefix: string, n: int) -> string {
	buf := make([dynamic]u8, 0, len(prefix) + 8)
	for i in 0 ..< len(prefix) {
		append(&buf, prefix[i])
	}
	if n == 0 {
		append(&buf, '0')
	} else {
		digits: [16]u8
		nd := 0
		v := n
		for v > 0 {
			digits[nd] = u8('0' + v % 10)
			nd += 1
			v /= 10
		}
		for i := nd - 1; i >= 0; i -= 1 {
			append(&buf, digits[i])
		}
	}
	return string(buf[:])
}

@(private)
push_loop_labels :: proc(c: ^Checker, label: string) {
	if label != "" {
		append(&c.loop_labels, label)
		append(&c.break_labels, label)
	}
}

@(private)
pop_loop_labels :: proc(c: ^Checker, label: string) {
	if label != "" {
		resize(&c.loop_labels, len(c.loop_labels) - 1)
		resize(&c.break_labels, len(c.break_labels) - 1)
	}
}

@(private)
push_switch_label :: proc(c: ^Checker, label: string) {
	if label != "" {
		append(&c.break_labels, label)
	}
}

@(private)
pop_switch_label :: proc(c: ^Checker, label: string) {
	if label != "" {
		resize(&c.break_labels, len(c.break_labels) - 1)
	}
}

@(private)
find_label_in :: proc(stack: [dynamic]string, name: string) -> bool {
	for l in stack {
		if l == name { return true }
	}
	return false
}

@(private)
convert_brace_literal :: proc(c: ^Checker, e: ^ast.Expr, target: types.ID) {
	if c.procedure != nil && c.procedure.name == "udp_zero_byte_send_recv" && e != nil && e.kind == .Set_Literal {
	}
	if c.procedure != nil && c.procedure.name == "__pkg37$udp_zero_byte_send_recv" {
	}
	if strings.contains(type_name(&c.program.types, target), "Endpoint") {
	}
	if e == nil || target == types.INVALID {
		return
	}
	tk := types.kind_of(&c.program.types, target)
	if e.kind == .Set_Literal && (tk == .Array || tk == .Slice || tk == .Matrix || tk == .Dynamic || tk == .Soa) {
		e.kind = .Array_Literal
		c.expected_type = target
	}
	if e.kind == .Set_Literal && tk == .Struct {
		e.kind = .Struct_Literal
		c.expected_type = target
	}
	if e.kind == .Set_Literal && target == types.ANY {
		e.kind = .Struct_Literal
		c.expected_type = target
	}
	if e.kind == .Struct_Literal && tk == .Struct {
		c.expected_type = target
	}
}

@(private)
subst_sizeof_locals :: proc(c: ^Checker, e: ^ast.Expr) {
	if e == nil {
		return
	}
	if e.kind == .Call && (e.name == "size_of" || e.name == "align_of") && len(e.args) == 1 && (e.args[0].kind == .Ident || (e.args[0].type_expr != nil && e.args[0].type_expr.kind == .Named)) {
		arg_name := e.args[0].name
		if arg_name == "" && e.args[0].type_expr != nil {
			arg_name = e.args[0].type_expr.name
		}
		if li := scopes_lookup(&c.scopes, arg_name); li >= 0 {
			lt := c.procedure.locals[li].type
			v := types.size_of(&c.program.types, lt) if e.name == "size_of" else types.align_of(&c.program.types, lt)
			e.kind = .Int_Literal
			e.int_value = u64(v)
			e.args = nil
			e.type_expr = nil
			return
		}
	}
	subst_sizeof_locals(c, e.left)
	subst_sizeof_locals(c, e.right)
	subst_sizeof_locals(c, e.low)
	subst_sizeof_locals(c, e.high)
	for a in e.args {
		subst_sizeof_locals(c, a)
	}
}

@(private)
subst_sizeof_type_locals :: proc(c: ^Checker, te: ^ast.Type_Expr) {
	if te == nil {
		return
	}
	subst_sizeof_locals(c, te.array_len_expr)
	subst_sizeof_type_locals(c, te.elem)
	subst_sizeof_type_locals(c, te.key_elem)
}

check_stmt :: proc(c: ^Checker, stmt: ^ast.Stmt) -> (^checked.Stmt, bool) {
	// NOTE: defer inside the if-block would run at if-scope exit, not here.
	nbc_added := stmt.no_bounds_check
	if nbc_added {
		c.no_bounds_depth += 1
	}
	defer if nbc_added { c.no_bounds_depth -= 1 }
	#partial switch stmt.kind {
	case .Var_Decl:
		if stmt.names != nil {
			declared_type := types.INVALID
			if stmt.type_expr != nil {
				subst_sizeof_type_locals(c, stmt.type_expr)
			try_scoped_array_len(c, stmt.type_expr)
				t, t_ok := resolve_type_expr(&c.program.types, stmt.type_expr, c.diags, "local type")
				if !t_ok {
					return nil, false
				}
				declared_type = t
			}
			uninitialized := stmt.expr == nil && stmt.exprs == nil
			if !uninitialized && declared_type != types.INVALID {
				if stmt.expr != nil && stmt.expr.kind == .Uninitialized {
					uninitialized = true
				} else if stmt.exprs != nil && len(stmt.exprs) > 0 {
					uninitialized = true
					for ue in stmt.exprs {
						if ue.kind != .Uninitialized {
							uninitialized = false
							break
						}
					}
				}
			}
			if uninitialized && (stmt.type_expr == nil || declared_type == types.INVALID || declared_type == types.VOID) {
				diag.add(c.diags, stmt.pos, "variable declaration without initializer requires a type")
				return nil, false
			}
			n := len(stmt.names)
			for name, i in stmt.names {
				if name == "_" {
					continue
				}
				if scopes_lookup_current(&c.scopes, name) {
					diag.add(c.diags, stmt.name_positions[i], "redeclaration of '%s' in this scope", name)
					return nil, false
				}
				for j in 0 ..< i {
					if stmt.names[j] == name && name != "_" {
						diag.add(c.diags, stmt.name_positions[i], "redeclaration of '%s' in this scope", name)
						return nil, false
					}
				}
			}
			if uninitialized {
				local_indices := make([]int, n)
				for i in 0 ..< n {
					index := len(c.procedure.locals)
					append(&c.procedure.locals, checked.Local{name = stmt.names[i], type = declared_type, pos = stmt.name_positions[i]})
					if stmt.names[i] != "_" {
						scopes_declare(&c.scopes, stmt.names[i], index)
						if stmt.is_static || stmt.is_thread_local {
							register_static_local(c, index, stmt.names[i], declared_type, stmt.name_positions[i], stmt.is_thread_local)
						}
					}
					local_indices[i] = index
				}
				s := new_stmt(c, .Init_Locals, stmt.pos)
				s.locals = local_indices
				return s, true
			}
			saved_expected := c.expected_type
			c.expected_type = declared_type if (declared_type != types.INVALID && !(stmt.type_expr != nil && stmt.type_expr.array_len_name == "?")) else types.INVALID
			if stmt.expr != nil && declared_type != types.INVALID {
				convert_brace_literal(c, stmt.expr, declared_type)
			}
			rhs, rhs_ok := check_multi_rhs(c, stmt.exprs, stmt.expr, n, "declaration", stmt.pos)
			c.expected_type = saved_expected
			if !rhs_ok {
				return nil, false
			}
			local_types := make([]types.ID, n)
			defer delete(local_types)
			for i in 0 ..< n {
				value_type := multi_rhs_value_type(c, rhs, i)
				if declared_type != types.INVALID && stmt.type_expr != nil && stmt.type_expr.array_len_name == "?" && !rhs.is_call_spread {
					declared_type = value_type
				}
				if declared_type != types.INVALID {
					if rhs.is_call_spread {
						if value_type != declared_type {
							diag.add(c.diags, stmt.pos, "cannot initialize '%s' of type %s with value of type %s", stmt.names[i], type_name(&c.program.types, declared_type), type_name(&c.program.types, value_type))
							return nil, false
						}
					} else if !coerce_expr(c, rhs.exprs[i], declared_type) {
						diag.add(c.diags, stmt.pos, "cannot initialize '%s' of type %s with value of type %s", stmt.names[i], type_name(&c.program.types, declared_type), type_name(&c.program.types, value_type))
						return nil, false
					}
					local_types[i] = declared_type
				} else {
					if value_type == types.VOID || value_type == types.INVALID {
						if !rhs.is_call_spread && rhs.exprs[i].kind == .Nil_Literal {
							diag.add(c.diags, stmt.pos, "cannot infer type for '%s' from 'nil'", stmt.names[i])
						} else {
							diag.add(c.diags, stmt.pos, "expression has no value")
						}
						return nil, false
					}
					local_types[i] = value_type
				}
			}
			local_indices := make([]int, n)
			static_gis := make([]int, n)
			defer delete(static_gis)
			static_any_blank := false
			if stmt.is_static || stmt.is_thread_local {
				for nm_static in stmt.names {
					if nm_static == "_" {
						static_any_blank = true
					}
				}
			}
			for i in 0 ..< n {
				index := len(c.procedure.locals)
				has_ci := false
				ci_val: i64 = 0
				if len(stmt.names[i]) >= 11 && stmt.names[i][:11] == "__range_end" && i < len(rhs.exprs) && rhs.exprs[i] != nil && rhs.exprs[i].type == types.INT {
					if rhs.exprs[i].kind == .Int_Literal && rhs.exprs[i].int_hi == 0 {
						has_ci = true
						ci_val = i64(rhs.exprs[i].int_value)
					} else if cv_ci, cv_ci_ok := checked_const_int_value(rhs.exprs[i]); cv_ci_ok {
						has_ci = true
						ci_val = i64(cv_ci)
					}
				}
				append(&c.procedure.locals, checked.Local{name = stmt.names[i], type = local_types[i], pos = stmt.name_positions[i], has_const_int = has_ci, const_int_value = ci_val})
				static_gis[i] = -1
				if stmt.names[i] != "_" {
					scopes_declare(&c.scopes, stmt.names[i], index)
					if (stmt.is_static || stmt.is_thread_local) && !static_any_blank {
						static_gis[i] = register_static_local(c, index, stmt.names[i], local_types[i], stmt.name_positions[i], stmt.is_thread_local)
					}
				}
				local_indices[i] = index
			}
			if (stmt.is_static || stmt.is_thread_local) && !static_any_blank {
				all_const_static := !rhs.is_call_spread
				if all_const_static {
					for i in 0 ..< n {
						ast_expr_static: ^ast.Expr = nil
						if stmt.exprs != nil && i < len(stmt.exprs) {
							ast_expr_static = stmt.exprs[i]
						} else if stmt.expr != nil && n == 1 {
							ast_expr_static = stmt.expr
						}
						if ast_expr_static == nil || !static_global_init_from_expr(c, static_gis[i], ast_expr_static, local_types[i]) {
							all_const_static = false
							break
						}
					}
				}
				if all_const_static {
					for gi_mt in static_gis {
						mark_static_init_targets(c, gi_mt)
					}
					return new_stmt(c, .Block, stmt.pos), true
				}
				lhs_list_static := make([]^checked.Expr, n)
				defer delete(lhs_list_static)
				for i in 0 ..< n {
					lhs_static := new_expr(c)
					lhs_static.kind = .Global
					lhs_static.global = static_gis[i]
					lhs_static.type = local_types[i]
					lhs_static.pos = stmt.pos
					lhs_list_static[i] = lhs_static
				}
				s_static := new_stmt(c, .Multi_Assign, stmt.pos)
				s_static.lhs_list = lhs_list_static
				s_static.exprs = rhs.exprs
				if rhs.is_or_return { s_static.or_err_index = rhs.or_err_index }
			if rhs.or_action != 0 { s_static.or_action = rhs.or_action; s_static.or_label = rhs.or_label }
				return s_static, true
			}
			s := new_stmt(c, .Init_Locals, stmt.pos)
			s.locals = local_indices
			s.exprs = rhs.exprs
			if rhs.is_or_return { s.or_err_index = rhs.or_err_index }
			if rhs.or_action != 0 { s.or_action = rhs.or_action; s.or_label = rhs.or_label }
			return s, true
		}

		declared_type := types.INVALID
		if stmt.type_expr != nil {
			subst_sizeof_type_locals(c, stmt.type_expr)
			try_scoped_array_len(c, stmt.type_expr)
			t, t_ok := resolve_type_expr(&c.program.types, stmt.type_expr, c.diags, "local type")
			if !t_ok {
				return nil, false
			}
			declared_type = t
		}
		if stmt.name != "_" && scopes_lookup_current(&c.scopes, stmt.name) {
diag.add(c.diags, stmt.name_pos, "redeclaration of '%s' in this scope", stmt.name)
			return nil, false
		}
		if stmt.expr == nil || (stmt.expr.kind == .Uninitialized && declared_type != types.INVALID) {
			if stmt.type_expr == nil || declared_type == types.INVALID || declared_type == types.VOID {
				diag.add(c.diags, stmt.pos, "variable declaration without initializer requires a type")
				return nil, false
			}
			index := len(c.procedure.locals)
			append(&c.procedure.locals, checked.Local{name = stmt.name, type = declared_type, pos = stmt.name_pos})
			if stmt.name != "_" {
				scopes_declare(&c.scopes, stmt.name, index)
				if stmt.is_static || stmt.is_thread_local {
					register_static_local(c, index, stmt.name, declared_type, stmt.name_pos, stmt.is_thread_local)
				}
			}
			s := new_stmt(c, .Init_Local, stmt.pos)
			s.local = index
			return s, true
		}
		saved_expected2 := c.expected_type
		c.expected_type = declared_type if (declared_type != types.INVALID && !(stmt.type_expr != nil && stmt.type_expr.array_len_name == "?")) else types.INVALID
		if declared_type != types.INVALID {
			convert_brace_literal(c, stmt.expr, declared_type)
		}
		expr := check_expr(c, stmt.expr, false)
		c.expected_type = saved_expected2
		if expr == nil {
			return nil, false
		}
		if expr.kind == .Local && expr.local >= 0 && expr.local < len(c.procedure.locals) && c.procedure.locals[expr.local].is_ref && types.kind_of(&c.program.types, expr.type) == .Pointer && declared_type == types.INVALID {
			dv_ref := new_expr(c)
			dv_ref.kind = .Deref
			dv_ref.pos = expr.pos
			dv_ref.left = expr
			dv_ref.type = types.elem_of(&c.program.types, expr.type)
			expr = dv_ref
		}
		local_type := expr.type
		if declared_type != types.INVALID && stmt.type_expr != nil && stmt.type_expr.array_len_name == "?" {
			declared_type = expr.type
		}
		if declared_type != types.INVALID {
			if !coerce_expr(c, expr, declared_type) {
				diag.add(c.diags, stmt.pos, "cannot initialize '%s' of type %s with value of type %s", stmt.name, type_name(&c.program.types, declared_type), type_name(&c.program.types, expr.type))
				return nil, false
			}
			local_type = declared_type
		} else if expr.type == types.VOID || expr.type == types.INVALID {
			if expr.kind == .Nil_Literal {
				diag.add(c.diags, stmt.pos, "cannot infer type for '%s' from 'nil'", stmt.name)
			} else {
				diag.add(c.diags, stmt.pos, "expression has no value")
			}
			return nil, false
		} else if expr.type == types.INT && expr.kind == .Int_Literal {
			if !coerce_expr(c, expr, types.INT) {
				return nil, false
			}
		}
		index := len(c.procedure.locals)
		has_ci_one := false
		ci_val_one: i64 = 0
		if len(stmt.name) >= 11 && stmt.name[:11] == "__range_end" && expr.type == types.INT {
			if expr.kind == .Int_Literal && expr.int_hi == 0 {
				has_ci_one = true
				ci_val_one = i64(expr.int_value)
			} else if cv_ci, cv_ci_ok := checked_const_int_value(expr); cv_ci_ok {
				has_ci_one = true
				ci_val_one = i64(cv_ci)
			}
		}
		append(&c.procedure.locals, checked.Local{name = stmt.name, type = local_type, pos = stmt.name_pos, is_ref = stmt.iter_ref, has_const_int = has_ci_one, const_int_value = ci_val_one})
		if stmt.soa_for_base_name != "" && len(c.procedure.locals) > 0 {
			li_sf := len(c.procedure.locals) - 1
			base_sf := -1
			idx_sf := -1
			for li2_sf := len(c.procedure.locals) - 2; li2_sf >= 0; li2_sf -= 1 {
				if c.procedure.locals[li2_sf].name == stmt.soa_for_base_name && base_sf < 0 { base_sf = li2_sf }
				if c.procedure.locals[li2_sf].name == stmt.soa_for_idx_name && idx_sf < 0 { idx_sf = li2_sf }
			}
			if base_sf >= 0 && idx_sf >= 0 {
				bt_sf := c.procedure.locals[base_sf].type
				if types.kind_of(&c.program.types, bt_sf) == .Pointer { bt_sf = types.elem_of(&c.program.types, bt_sf) }
				bt_sf = strip_distinct_id(&c.program.types, bt_sf)
				if types.kind_of(&c.program.types, bt_sf) == .Soa {
					c.procedure.locals[li_sf].is_soa_for_ref = true
					c.procedure.locals[li_sf].soa_for_base = base_sf
					c.procedure.locals[li_sf].soa_for_idx = idx_sf
					c.procedure.locals[li_sf].soa_for_type = bt_sf
				}
			}
		}
		if stmt.name != "_" {
			scopes_declare(&c.scopes, stmt.name, index)
			if expr.kind == .Proc_Value && expr.callee >= 0 {
				if c.proc_aliases == nil { c.proc_aliases = make(map[int]int) }
				c.proc_aliases[index] = expr.callee
			}
		}
		if (stmt.is_static || stmt.is_thread_local) && stmt.name != "_" {
			gi_static := register_static_local(c, index, stmt.name, local_type, stmt.name_pos, stmt.is_thread_local)
			if static_global_init_from_expr(c, gi_static, stmt.expr, local_type) {
				mark_static_init_targets(c, gi_static)
				return new_stmt(c, .Block, stmt.pos), true
			}
			lhs_static := new_expr(c)
			lhs_static.kind = .Global
			lhs_static.global = gi_static
			lhs_static.type = local_type
			lhs_static.pos = stmt.pos
			s_static := new_stmt(c, .Assign, stmt.pos)
			s_static.lhs = lhs_static
			s_static.expr = expr
			s_static.assign_op = .Set
			return s_static, true
		}
		if expr.kind == .Proc_Value && expr.callee == -2 && expr.or_index >= 0 && expr.or_index < len(c.alias_records) {
			if c.alias_templates == nil {
				c.alias_templates = make(map[int]Template_Alias)
			}
			c.alias_templates[index] = c.alias_records[expr.or_index]
		}
		s := new_stmt(c, .Init_Local, stmt.pos)
		s.local = index
		s.expr = expr
		return s, true

	case .Assign:
		if stmt.soa_scatter_merge {
			lhs_sm := check_expr(c, stmt.lhs, false)
			rhs_sm := check_expr(c, stmt.expr, false)
			if lhs_sm == nil || rhs_sm == nil {
				return nil, false
			}
			ms := new_stmt(c, .Soa_Merge, stmt.pos)
			ms.lhs = lhs_sm
			ms.expr = rhs_sm
			ms.local = scopes_lookup(&c.scopes, stmt.soa_snap_name)
			return ms, true
		}
		if stmt.lhs_list == nil && stmt.lhs != nil && stmt.lhs.kind == .Field && stmt.lhs.left != nil && stmt.lhs.left.kind == .Ident && stmt.lhs.left.name == "context" && scopes_lookup(&c.scopes, "context") < 0 {
			if stmt.expr != nil {
				_ = check_expr(c, stmt.expr, false)
			}
			return new_stmt(c, .Block, stmt.pos), true
		}
		if stmt.lhs_list == nil && stmt.lhs != nil && stmt.lhs.kind == .Ident && stmt.lhs.name == "context" && stmt.assign_op == .Set && scopes_lookup(&c.scopes, "context") < 0 {
			if stmt.expr != nil {
				_ = check_expr(c, stmt.expr, false)
			}
			return new_stmt(c, .Block, stmt.pos), true
		}
		if stmt.lhs_list == nil && stmt.lhs != nil && stmt.lhs.kind == .Ident && stmt.lhs.name == "_" {
			if stmt.assign_op != .Set {
				diag.add(c.diags, stmt.pos, "cannot compound-assign to '_'")
				return nil, false
			}
			rhs := check_expr(c, stmt.expr, false)
			if rhs == nil {
				return nil, false
			}
			s := new_stmt(c, .Expr, stmt.pos)
			s.expr = rhs
			return s, true
		}
		if stmt.lhs_list != nil {
			n := len(stmt.lhs_list)
			lhs_checked := make([]^checked.Expr, n)
			for a, i in stmt.lhs_list {
				if a.kind == .Ident && a.name == "_" {
					lhs_checked[i] = nil
					continue
				}
				lhs := check_expr(c, a, false)
				if lhs == nil {
					return nil, false
				}
				if !is_lvalue(lhs) {
					diag.add(c.diags, a.pos, "expression is not assignable")
					return nil, false
				}
				if lhs.kind == .Index && types.kind_of(&c.program.types, lhs.left.type) == .String {
					diag.add(c.diags, a.pos, "cannot assign to a string element")
					return nil, false
				}
				if lhs.kind == .Global && lhs.global >= 0 && lhs.global < len(c.program.globals) && c.program.globals[lhs.global].is_const {
					diag.add(c.diags, a.pos, "Cannot assign to '%s'", c.program.globals[lhs.global].name)
					return nil, false
				}
				if lhs.kind == .Local && lhs.local >= 0 && lhs.local < len(c.procedure.locals) && c.procedure.locals[lhs.local].is_ref && types.kind_of(&c.program.types, lhs.type) == .Pointer {
					saved_lhs_m := lhs^
					deref_lhs_m := new_expr(c)
					deref_lhs_m^ = saved_lhs_m
					lhs.kind = .Deref
					lhs.type = types.elem_of(&c.program.types, lhs.type)
					lhs.left = deref_lhs_m
					lhs.right = nil
					lhs.args = nil
				}
				lhs_checked[i] = lhs
			}
			if stmt.assign_op != .Set {
				diag.add(c.diags, stmt.pos, "multiple assignment only supports '='")
				return nil, false
			}
			expected_lhs := make([]types.ID, n)
			defer delete(expected_lhs)
			for i in 0 ..< n {
				expected_lhs[i] = lhs_checked[i].type if lhs_checked[i] != nil else types.INVALID
			}
			rhs, rhs_ok := check_multi_rhs(c, stmt.exprs, nil, n, "assignment", stmt.pos, expected_lhs)
			if !rhs_ok {
				return nil, false
			}
			for i in 0 ..< n {
				value_type := multi_rhs_value_type(c, rhs, i)
				if lhs_checked[i] == nil {
					hidden := len(c.procedure.locals)
					append(&c.procedure.locals, checked.Local{name = "_", type = value_type, pos = stmt.lhs_list[i].pos})
					le := new_expr(c)
					le.kind = .Local
					le.pos = stmt.lhs_list[i].pos
					le.local = hidden
					le.type = value_type
					lhs_checked[i] = le
					continue
				}
				lhs_type := lhs_checked[i].type
				if rhs.is_call_spread {
					if value_type != lhs_type {
						mr_as := new_expr(c)
						mr_as.kind = .Multi_Result
						mr_as.pos = stmt.pos
						if len(rhs.exprs) > 0 { mr_as.left = rhs.exprs[0] }
						mr_as.or_index = i
						mr_as.type = value_type
						if !coerce_expr(c, mr_as, lhs_type) {
diag.add(c.diags, stmt.pos, "cannot assign value of type %s to target of type %s", type_name(&c.program.types, value_type), type_name(&c.program.types, lhs_type))
							return nil, false
						}
					}
				} else if !coerce_expr(c, rhs.exprs[i], lhs_type) {
					diag.add(c.diags, stmt.pos, "cannot assign value of type %s to target of type %s", type_name(&c.program.types, value_type), type_name(&c.program.types, lhs_type))
					return nil, false
				}
			}
			s := new_stmt(c, .Multi_Assign, stmt.pos)
			s.lhs_list = lhs_checked
			s.exprs = rhs.exprs
			s.assign_op = .Set
			if rhs.is_or_return { s.or_err_index = rhs.or_err_index }
			if rhs.or_action != 0 { s.or_action = rhs.or_action; s.or_label = rhs.or_label }
			return s, true
		}
		lhs := check_expr(c, stmt.lhs, false)
		if lhs == nil {
			return nil, false
		}
		if !is_lvalue(lhs) {
if stmt.lhs.kind == .Field && stmt.lhs.left != nil && stmt.lhs.left.kind == .Ident && stmt.lhs.left.name == "context" {
				if stmt.expr != nil {
					_ = check_expr(c, stmt.expr, false)
				}
				return new_stmt(c, .Block, stmt.pos), true
			}
			diag.add(c.diags, stmt.lhs.pos, "expression is not assignable")
			return nil, false
		}
		if lhs.kind == .Index && types.kind_of(&c.program.types, lhs.left.type) == .String {
			diag.add(c.diags, stmt.lhs.pos, "cannot assign to a string element")
			return nil, false
		}
		if lhs.kind == .Global && lhs.global >= 0 && lhs.global < len(c.program.globals) && c.program.globals[lhs.global].is_const {
			diag.add(c.diags, stmt.lhs.pos, "Cannot assign to '%s'", c.program.globals[lhs.global].name)
			return nil, false
		}
		if lhs.kind == .Local && lhs.local >= 0 && lhs.local < len(c.procedure.locals) && c.procedure.locals[lhs.local].is_ref && types.kind_of(&c.program.types, lhs.type) == .Pointer {
			saved_lhs_ref := lhs^
			deref_lhs_ref := new_expr(c)
			deref_lhs_ref^ = saved_lhs_ref
			lhs.kind = .Deref
			lhs.type = types.elem_of(&c.program.types, lhs.type)
			lhs.left = deref_lhs_ref
			lhs.right = nil
			lhs.args = nil
		}
		if lhs.kind == .Index && types.kind_of(&c.program.types, lhs.left.type) == .Map {
			value_type := lhs.type
			saved_exp_map_rhs := c.expected_type
			c.expected_type = value_type
			convert_brace_literal(c, stmt.expr, value_type)
			rhs := check_expr(c, stmt.expr, false)
			c.expected_type = saved_exp_map_rhs
			if rhs == nil {
				return nil, false
			}
			final_rhs := rhs
			if stmt.assign_op != .Set {
				bin := new_expr(c)
				bin.kind = .Binary
				bin.pos = stmt.pos
				#partial switch stmt.assign_op {
				case .Add: bin.binary_op = .Add
				case .Sub: bin.binary_op = .Sub
				case .Mul: bin.binary_op = .Mul
				case .Quo: bin.binary_op = .Quo
				case .Rem: bin.binary_op = .Rem
				case .And: bin.binary_op = .And
				case .Or: bin.binary_op = .Or
				case .Xor: bin.binary_op = .Xor
				case .AndNot: bin.binary_op = .AndNot
				case .Shl: bin.binary_op = .Shl
				case .Shr: bin.binary_op = .Shr
				case .LAnd: bin.binary_op = .LAnd
				case .LOr: bin.binary_op = .LOr
				case .Mod: bin.binary_op = .Mod
				case: bin.binary_op = .Add
				}
				bin.left = lhs
				bin.right = rhs
				bin.type = value_type
				final_rhs = bin
			}
			if !coerce_expr(c, final_rhs, value_type) {
				diag.add(c.diags, stmt.pos, "cannot assign value of type %s to map element of type %s", type_name(&c.program.types, final_rhs.type), type_name(&c.program.types, value_type))
				return nil, false
			}
			s := new_stmt(c, .Assign, stmt.pos)
			s.lhs = lhs
			s.assign_op = .Set
			s.expr = final_rhs
			return s, true
		}
		saved_expected3 := c.expected_type
		lk_exp3 := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type))
		rhs_needs_ctx := stmt.assign_op == .Set || lk_exp3 == .Bit_Set || lk_exp3 == .Array || lk_exp3 == .Simd || lk_exp3 == .Matrix || lk_exp3 == .Struct || lk_exp3 == .Dynamic || lk_exp3 == .Soa
		if !rhs_needs_ctx && (types.is_integer(&c.program.types, lhs.type) || types.is_float(&c.program.types, lhs.type) || types.is_quaternion(&c.program.types, lhs.type)) {
			// Propagate expected type for non-literal RHS (e.g. shifts whose
			// left operand is an untyped constant) but keep plain literal
			// increments/coercions on the existing specialized path.
			if stmt.expr.kind != .Int_Literal && stmt.expr.kind != .Float_Literal {
				rhs_needs_ctx = true
			}
		}
		c.expected_type = lhs.type if rhs_needs_ctx else types.INVALID
		convert_brace_literal(c, stmt.expr, lhs.type)
		rhs := check_expr(c, stmt.expr, false)
		c.expected_type = saved_expected3
		if rhs == nil {
			return nil, false
		}
		if rhs.kind == .Local && rhs.local >= 0 && rhs.local < len(c.procedure.locals) && c.procedure.locals[rhs.local].is_ref && types.kind_of(&c.program.types, rhs.type) == .Pointer {
			rhs_elem := types.elem_of(&c.program.types, rhs.type)
			if stmt.assign_op != .Set || lhs.type == rhs_elem {
				saved_rhs_ref := rhs^
				deref_rhs_ref := new_expr(c)
				deref_rhs_ref^ = saved_rhs_ref
				rhs.kind = .Deref
				rhs.type = rhs_elem
				rhs.left = deref_rhs_ref
				rhs.right = nil
				rhs.args = nil
			}
		}
		// Compound assignment to a multi-lane swizzle of an SOA pointer is
		// desugared to a plain assignment of the binary result (the scatter
		// path writes the columns; a read-modify-write through a contiguous
		// block address would be wrong).
		sw_desugared := false
		is_soa_sw_base := false
		if len(lhs.args) > 0 {
			if lhs.args[0].kind == .Deref && lhs.args[0].left != nil && types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.args[0].left.type)) == .Soa_Pointer {
				is_soa_sw_base = true
			} else if lhs.args[0].kind == .Index && lhs.args[0].left != nil {
				lt_sw := strip_distinct_id(&c.program.types, lhs.args[0].left.type)
				if types.kind_of(&c.program.types, lt_sw) == .Pointer { lt_sw = types.elem_of(&c.program.types, lt_sw) }
				if types.kind_of(&c.program.types, lt_sw) == .Soa { is_soa_sw_base = true }
			}
		}
		if stmt.assign_op != .Set && lhs.kind == .Swizzle && len(lhs.indices) > 1 && len(lhs.args) > 0 && is_soa_sw_base {
			bin_sw := new_expr(c)
			bin_sw.kind = .Binary
			bin_sw.pos = stmt.pos
			#partial switch stmt.assign_op {
			case .Add: bin_sw.binary_op = .Add
			case .Sub: bin_sw.binary_op = .Sub
			case .Mul: bin_sw.binary_op = .Mul
			case .Quo: bin_sw.binary_op = .Quo
			case .Rem: bin_sw.binary_op = .Rem
			case .And: bin_sw.binary_op = .And
			case .Or: bin_sw.binary_op = .Or
			case .Xor: bin_sw.binary_op = .Xor
			case .AndNot: bin_sw.binary_op = .AndNot
			case .Shl: bin_sw.binary_op = .Shl
			case .Shr: bin_sw.binary_op = .Shr
			case .LAnd: bin_sw.binary_op = .LAnd
			case .LOr: bin_sw.binary_op = .LOr
			case .Mod: bin_sw.binary_op = .Mod
			case: bin_sw.binary_op = .Add
			}
			bin_sw.left = check_expr(c, stmt.lhs, false)
			if bin_sw.left == nil {
				return nil, false
			}
			bin_sw.right = rhs
			bin_sw.type = lhs.type
			rhs = bin_sw
			sw_desugared = true
		}
		s := new_stmt(c, .Assign, stmt.pos)
		s.lhs = lhs
		s.assign_op = checked.Assign_Op(stmt.assign_op) if !sw_desugared else .Set
		s.expr = rhs
		if lhs.kind == .Local && lhs.local >= 0 && lhs.local < len(c.procedure.locals) && c.procedure.locals[lhs.local].is_ref && types.kind_of(&c.program.types, lhs.type) == .Pointer && rhs.type != types.elem_of(&c.program.types, lhs.type) {
			curl_elem_ra := types.elem_of(&c.program.types, lhs.type)
			if types.is_integer(&c.program.types, curl_elem_ra) {
				if cv_ra, cv_ra_ok := checked_const_int_value(rhs); cv_ra_ok && int_literal_fits_type(&c.program.types, cv_ra, curl_elem_ra) {
					coerce_expr(c, rhs, curl_elem_ra)
				}
			}
		}
		if lhs.kind == .Local && lhs.local >= 0 && lhs.local < len(c.procedure.locals) && c.procedure.locals[lhs.local].is_ref && types.kind_of(&c.program.types, lhs.type) == .Pointer && rhs.type == types.elem_of(&c.program.types, lhs.type) {
			saved_lhs2 := lhs^
			deref_lhs2 := new_expr(c)
			deref_lhs2^ = saved_lhs2
			lhs.kind = .Deref
			lhs.type = rhs.type
			lhs.left = deref_lhs2
			lhs.right = nil
			lhs.args = nil
			s.lhs = lhs
		}
		if stmt.assign_op == .Set && lhs.kind == .Deref && types.kind_of(&c.program.types, lhs.type) == .Array && types.elem_of(&c.program.types, lhs.type) != rhs.type && types.is_integer(&c.program.types, types.elem_of(&c.program.types, lhs.type)) && is_const_int_expr(rhs) {
			coerce_expr(c, rhs, types.elem_of(&c.program.types, lhs.type))
		}
		if stmt.assign_op == .Set && lhs.kind == .Deref && types.kind_of(&c.program.types, lhs.type) == .Array && types.elem_of(&c.program.types, lhs.type) == rhs.type && rhs.type != lhs.type {
			arr_n := types.info_of(&c.program.types, lhs.type).array_len
			lit := new_expr(c)
			lit.kind = .Array_Literal
			lit.pos = stmt.pos
			lit.type = lhs.type
			lit.args = make([]^checked.Expr, arr_n)
			for bi in 0 ..< arr_n {
				lit.args[bi] = rhs
			}
			rhs = lit
			s.expr = rhs
		}
		if stmt.assign_op == .Set || sw_desugared {
			if !coerce_expr(c, rhs, lhs.type) {
diag.add(c.diags, stmt.pos, "cannot assign value of type %s to target of type %s", type_name(&c.program.types, rhs.type), type_name(&c.program.types, lhs.type))
				return nil, false
			}
		} else {
			if types.is_integer(&c.program.types, lhs.type) && rhs.type == types.INT {
				_, _, is_neg_lit := negative_int_literal_magnitude(rhs)
				if rhs.kind == .Int_Literal || is_neg_lit {
					if types.is_integer(&c.program.types, lhs.type) && lhs.type != types.INT {
						coerce_expr(c, rhs, lhs.type)
					}
				}
			}
			if lhs.type == types.INT && rhs.type == types.INT && rhs.kind == .Int_Literal {
				if !coerce_expr(c, rhs, types.INT) {
					return nil, false
				}
			}
			if types.is_float(&c.program.types, lhs.type) && (rhs.kind == .Int_Literal || rhs.kind == .Float_Literal) {
				coerce_expr(c, rhs, lhs.type)
			}
			if types.kind_of(&c.program.types, lhs.type) == .Bit_Set {
				coerce_expr(c, rhs, lhs.type)
			}
			if lhs.kind == .Local && lhs.local >= 0 && lhs.local < len(c.procedure.locals) && c.procedure.locals[lhs.local].is_ref && types.kind_of(&c.program.types, lhs.type) == .Pointer && rhs.type == types.elem_of(&c.program.types, lhs.type) {
				saved_lhs := lhs^
				deref_lhs := new_expr(c)
				deref_lhs^ = saved_lhs
				lhs.kind = .Deref
				lhs.type = rhs.type
				lhs.left = deref_lhs
				lhs.right = nil
				lhs.args = nil
			}
			if types.is_integer(&c.program.types, lhs.type) && rhs.type == types.INT && is_const_int_expr(rhs) {
				if !coerce_expr(c, rhs, lhs.type) { rhs.type = lhs.type }
			}
			if types.is_integer(&c.program.types, lhs.type) && rhs.type == types.INT && lhs.type != types.INT && rhs.kind != .Int_Literal {
				saved_rhsc := rhs^
				boxed_rhsc := new_expr(c)
				boxed_rhsc^ = saved_rhsc
				rhs.kind = .Conversion
				rhs.type = lhs.type
				rhs.left = boxed_rhsc
				rhs.right = nil
				rhs.args = nil
				s.expr = rhs
			}
			if (types.is_simd(&c.program.types, lhs.type) || types.kind_of(&c.program.types, lhs.type) == .Array) && lhs.type != rhs.type {
				simd_broadcast_coerce(c, rhs, lhs.type)
			}
			if types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type)) == .Matrix {
				minfo_cp := types.info_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type))
				if minfo_cp.mat_rows == minfo_cp.mat_cols && (rhs.kind == .Int_Literal || rhs.kind == .Float_Literal || rhs.type == minfo_cp.elem) {
					coerce_expr(c, rhs, minfo_cp.elem)
				}
			}
			is_arithmetic_op := stmt.assign_op == .Add || stmt.assign_op == .Sub || stmt.assign_op == .Mul || stmt.assign_op == .Quo
			simd_elem3 := types.elem_of(&c.program.types, lhs.type) if types.is_simd(&c.program.types, lhs.type) else types.INVALID
			is_simd_compound := types.is_simd(&c.program.types, lhs.type) && lhs.type == rhs.type && ((stmt.assign_op == .Add || stmt.assign_op == .Sub || stmt.assign_op == .Mul) && (types.is_float(&c.program.types, simd_elem3) || types.is_integer(&c.program.types, simd_elem3)) || (stmt.assign_op == .Quo && types.is_float(&c.program.types, simd_elem3)) || ((stmt.assign_op == .And || stmt.assign_op == .Or || stmt.assign_op == .Xor || stmt.assign_op == .AndNot) && types.is_integer(&c.program.types, simd_elem3)) || ((stmt.assign_op == .And || stmt.assign_op == .Or) && types.kind_of(&c.program.types, simd_elem3) == .Bool))
			arr_elem_cp := types.elem_of(&c.program.types, lhs.type) if types.kind_of(&c.program.types, lhs.type) == .Array else types.INVALID
			is_array_compound := types.kind_of(&c.program.types, lhs.type) == .Array && lhs.type == rhs.type && (((stmt.assign_op == .Add || stmt.assign_op == .Sub || stmt.assign_op == .Mul || stmt.assign_op == .Quo) && (types.is_float(&c.program.types, arr_elem_cp) || types.is_integer(&c.program.types, arr_elem_cp))) || ((stmt.assign_op == .Rem || stmt.assign_op == .Mod) && types.is_integer(&c.program.types, arr_elem_cp)) || ((stmt.assign_op == .And || stmt.assign_op == .Or || stmt.assign_op == .Xor || stmt.assign_op == .AndNot) && types.is_integer(&c.program.types, arr_elem_cp)) || ((stmt.assign_op == .And || stmt.assign_op == .Or) && types.kind_of(&c.program.types, arr_elem_cp) == .Bool))
			if types.is_integer(&c.program.types, lhs.type) && rhs.kind == .Float_Literal {
				fv_ca := rhs.float_value
				iv_ca := i64(fv_ca)
				if f64(iv_ca) == fv_ca {
					rhs.kind = .Int_Literal
					rhs.type = lhs.type
					rhs.int_value = u64(iv_ca)
				}
			}
			if types.is_integer(&c.program.types, lhs.type) && rhs.type != lhs.type {
				if cv_ca, cv_ok_ca := checked_const_int_value(rhs); cv_ok_ca && int_literal_fits_type(&c.program.types, cv_ca, lhs.type) {
					rhs.kind = .Int_Literal
					rhs.type = lhs.type
					rhs.int_value = cv_ca
					rhs.left = nil
					rhs.right = nil
					rhs.args = nil
				}
			}
			if types.is_quaternion(&c.program.types, lhs.type) && (rhs.kind == .Int_Literal || rhs.kind == .Float_Literal) {
				coerce_expr(c, rhs, types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type)))
			}
			is_quat_compound := types.is_quaternion(&c.program.types, lhs.type) && ((lhs.type == rhs.type && (stmt.assign_op == .Add || stmt.assign_op == .Sub || stmt.assign_op == .Mul || stmt.assign_op == .Quo)) || (rhs.type == types.elem_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type)) && (stmt.assign_op == .Add || stmt.assign_op == .Sub || stmt.assign_op == .Mul || stmt.assign_op == .Quo)))
			is_matrix_compound := types.kind_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type)) == .Matrix && ((stmt.assign_op == .Add || stmt.assign_op == .Sub || stmt.assign_op == .Mul) && strip_distinct_id(&c.program.types, rhs.type) == strip_distinct_id(&c.program.types, lhs.type) || (stmt.assign_op == .Add || stmt.assign_op == .Sub || stmt.assign_op == .Mul) && types.info_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type)).mat_rows == types.info_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type)).mat_cols && rhs.type == types.info_of(&c.program.types, strip_distinct_id(&c.program.types, lhs.type)).elem)
			valid_operand := is_quat_compound || is_matrix_compound || (lhs.type == rhs.type && ((lhs.type == types.BOOL && rhs.type == types.BOOL && (stmt.assign_op == .LAnd || stmt.assign_op == .LOr || stmt.assign_op == .And || stmt.assign_op == .Or)) || types.is_integer(&c.program.types, lhs.type) || (is_arithmetic_op && types.is_float(&c.program.types, lhs.type)) || (types.kind_of(&c.program.types, lhs.type) == .Bit_Set && (stmt.assign_op == .Add || stmt.assign_op == .Sub || stmt.assign_op == .And || stmt.assign_op == .Or || stmt.assign_op == .Xor || stmt.assign_op == .AndNot)) || is_simd_compound || is_array_compound)) || ((stmt.assign_op == .Shl || stmt.assign_op == .Shr) && types.is_integer(&c.program.types, lhs.type) && types.is_integer(&c.program.types, rhs.type))
			if !valid_operand {
diag.add(c.diags, stmt.pos, "compound assignment requires 'int' operands, got %s and %s", type_name(&c.program.types, lhs.type), type_name(&c.program.types, rhs.type))
				return nil, false
			}
		}
		return s, true

	case .Return:
		returns := c.procedure.returns[:]
		nret := len(returns)
		expr_count := 0
		if stmt.exprs != nil {
			expr_count = len(stmt.exprs)
		} else if stmt.expr != nil {
			expr_count = 1
		}
		if nret == 0 {
			if expr_count != 0 {
				diag.add(c.diags, stmt.pos, "cannot return a value from a procedure with no return type")
				return nil, false
			}
			return new_stmt(c, .Return, stmt.pos), true
		}
		if nret == 1 {
			ret := returns[0]
			if expr_count == 0 {
				if ret.name == "" || ret.local < 0 {
					diag.add(c.diags, stmt.pos, "missing return value; procedure returns %s", type_name(&c.program.types, ret.type))
					return nil, false
				}
				e := new_expr(c)
				e.kind = .Local
				e.type = ret.type
				e.pos = stmt.pos
				e.local = ret.local
				s := new_stmt(c, .Return, stmt.pos)
				s.expr = e
				return s, true
			}
			if expr_count != 1 {
				diag.add(c.diags, stmt.pos, "return count mismatch: procedure returns 1 value, got %d", expr_count)
				return nil, false
			}
			ast_expr := stmt.expr
			if ast_expr == nil {
				ast_expr = stmt.exprs[0]
			}
			expr: ^checked.Expr
			convert_brace_literal(c, ast_expr, ret.type)
			if ast_expr.kind == .Call {
				saved_exp_retc := c.expected_type
				c.expected_type = ret.type
				expr = check_expr_impl(c, ast_expr, false, true)
				c.expected_type = saved_exp_retc
				if expr != nil && (expr.kind == .Call || expr.kind == .Append) {
					callee_count := call_return_count(c, expr)
					if callee_count > 1 {
						callee_opt_ok := expr.kind == .Append || (expr.callee >= 0 && expr.callee < len(c.program.procs) && c.program.procs[expr.callee].optional_ok)
						if !callee_opt_ok {
							diag.add(c.diags, stmt.pos, "return count mismatch: procedure returns 1 value, call returns %d value(s)", callee_count)
							return nil, false
						}
					}
				}
			} else {
				saved_exp_ret := c.expected_type
				c.expected_type = ret.type
				expr = check_expr(c, ast_expr, false)
				c.expected_type = saved_exp_ret
			}
			if expr == nil {
				return nil, false
			}
			if !coerce_expr(c, expr, ret.type) {
diag.add(c.diags, stmt.pos, "cannot return value of type %s from procedure returning %s", type_name(&c.program.types, expr.type), type_name(&c.program.types, ret.type))
				return nil, false
			}
			s := new_stmt(c, .Return, stmt.pos)
			s.expr = expr
			return s, true
		}
		// Multiple return values.
		if expr_count == 0 {
			for ret in returns {
				if ret.name == "" || ret.local < 0 {
					diag.add(c.diags, stmt.pos, "missing return values; procedure returns %d values", nret)
					return nil, false
				}
			}
			exprs := make([]^checked.Expr, nret)
			for ret, i in returns {
				e := new_expr(c)
				e.kind = .Local
				e.type = ret.type
				e.pos = stmt.pos
				e.local = ret.local
				exprs[i] = e
			}
			s := new_stmt(c, .Return, stmt.pos)
			s.exprs = exprs
			return s, true
		}
		if expr_count == 1 {
			single_ast := stmt.expr
			if single_ast == nil {
				single_ast = stmt.exprs[0]
			}
			if c.procedure.optional_ok && single_ast.kind != .Call && single_ast.kind != .Type_Assert {
				convert_brace_literal(c, single_ast, returns[0].type)
				saved_exp_opt := c.expected_type
				c.expected_type = returns[0].type
				ce_opt := check_expr(c, single_ast, false)
				c.expected_type = saved_exp_opt
				if ce_opt != nil && coerce_expr(c, ce_opt, returns[0].type) {
					exprs_opt := make([]^checked.Expr, nret)
					exprs_opt[0] = ce_opt
					for ret_o, i_o in returns {
						if i_o == 0 {
							continue
						}
						if ret_o.local >= 0 {
							e_o := new_expr(c)
							e_o.kind = .Local
							e_o.type = ret_o.type
							e_o.pos = stmt.pos
							e_o.local = ret_o.local
							exprs_opt[i_o] = e_o
						} else {
							e_o2 := new_expr(c)
							e_o2.kind = .Int_Literal
							e_o2.type = ret_o.type
							e_o2.pos = stmt.pos
							exprs_opt[i_o] = e_o2
						}
					}
					s_opt := new_stmt(c, .Return, stmt.pos)
					s_opt.exprs = exprs_opt
					return s_opt, true
				}
			}
			if single_ast.kind == .Call || single_ast.kind == .Type_Assert {
				saved_exp_ta := c.expected_type
				if single_ast.kind == .Type_Assert {
					c.expected_type = returns[0].type
				}
				ce := check_expr_impl(c, single_ast, false, true)
				c.expected_type = saved_exp_ta
				if ce == nil {
					return nil, false
				}
				if ce.kind == .Call || ce.kind == .Type_Assert || ce.kind == .Append || ce.kind == .New_Alloc || ce.kind == .Make || ce.kind == .Overflow_Op || ce.kind == .Atomic || (ce.kind == .Pop && ce.or_index == 1) {
					callee_count := call_return_count(c, ce)
					if callee_count > 1 {
						if callee_count != nret {
							diag.add(c.diags, stmt.pos, "return count mismatch: procedure returns %d value(s), call returns %d value(s)", nret, callee_count)
							return nil, false
						}
						for ret, i in returns {
							rt := call_return_type_at(c, ce, i)
							if rt != ret.type && types.kind_of(&c.program.types, ret.type) == .Union {
								for variant_tr in types.union_data(&c.program.types, ret.type).variants {
									if rt == variant_tr { rt = ret.type }
								}
							}
							if rt != ret.type {
								diag.add(c.diags, stmt.pos, "cannot return value of type %s from procedure returning %s", type_name(&c.program.types, rt), type_name(&c.program.types, ret.type))
								return nil, false
							}
						}
						exprs := make([]^checked.Expr, 1)
						exprs[0] = ce
						s := new_stmt(c, .Return, stmt.pos)
						s.exprs = exprs
						return s, true
					}
					if callee_count == 1 && c.procedure.optional_ok {
						if coerce_expr(c, ce, returns[0].type) {
							exprs_oc := make([]^checked.Expr, nret)
							exprs_oc[0] = ce
							for ret_oc, i_oc in returns {
								if i_oc == 0 {
									continue
								}
								if ret_oc.local >= 0 {
									e_oc := new_expr(c)
									e_oc.kind = .Local
									e_oc.type = ret_oc.type
									e_oc.pos = stmt.pos
									e_oc.local = ret_oc.local
									exprs_oc[i_oc] = e_oc
								} else {
									e_oc2 := new_expr(c)
									e_oc2.kind = .Int_Literal
									e_oc2.type = ret_oc.type
									e_oc2.pos = stmt.pos
									exprs_oc[i_oc] = e_oc2
								}
							}
							s_oc := new_stmt(c, .Return, stmt.pos)
							s_oc.exprs = exprs_oc
							return s_oc, true
						}
					}
					diag.add(c.diags, stmt.pos, "return count mismatch: procedure returns %d value(s), got %d", nret, callee_count)
					return nil, false
				}
			}
			diag.add(c.diags, stmt.pos, "return count mismatch: procedure returns %d value(s), got 1", nret)
			return nil, false
		}
		if expr_count != nret {
			diag.add(c.diags, stmt.pos, "return count mismatch: procedure returns %d value(s), got %d", nret, expr_count)
			return nil, false
		}
		exprs := make([]^checked.Expr, nret)
		for a, i in stmt.exprs {
			ret := returns[i]
			convert_brace_literal(c, a, ret.type)
			saved_exp_mr := c.expected_type
			c.expected_type = ret.type
			ce := check_expr(c, a, false)
			c.expected_type = saved_exp_mr
			if ce == nil {
				delete(exprs)
				return nil, false
			}
			if !coerce_expr(c, ce, ret.type) {
				diag.add(c.diags, a.pos, "cannot return value of type %s from procedure returning %s", type_name(&c.program.types, ce.type), type_name(&c.program.types, ret.type))
				delete(exprs)
				return nil, false
			}
			exprs[i] = ce
		}
		s := new_stmt(c, .Return, stmt.pos)
		s.exprs = exprs
		return s, true

	case .Expr:
		expr := check_expr_impl(c, stmt.expr, false, true)
		if expr == nil {
			return nil, false
		}
		if expr.kind != .Call && expr.kind != .Assert && expr.kind != .Panic && expr.kind != .Or_Return && expr.kind != .Or_Break && expr.kind != .Or_Continue && expr.kind != .Append && expr.kind != .Pop && expr.kind != .Clear && expr.kind != .Free && expr.kind != .Mem_Copy && expr.kind != .Mem_Zero && expr.kind != .Mem_Move && expr.kind != .Unaligned_Store && expr.kind != .Atomic && expr.kind != .Overflow_Op && expr.kind != .Syscall && expr.kind != .Reserve_Soa && !(expr.kind == .Int_Literal && expr.type == types.VOID) {
diag.add(c.diags, stmt.pos, "expression is not used")
			return nil, false
		}
		s := new_stmt(c, .Expr, stmt.pos)
		s.expr = expr
		return s, true

	case .When:
		if c.const_env == nil {
			diag.add(c.diags, stmt.pos, "'when' condition must be a compile-time constant")
			return nil, false
		}
		nd_when := len(c.diags.items)
		val, val_ok := const_eval_expr(c.const_env, stmt.cond, false)
		if !val_ok {
			if len(c.diags.items) == nd_when {
				diag.add(c.diags, stmt.cond.pos, "'when' condition must be a compile-time constant")
			}
			return nil, false
		}
		if val.type != types.BOOL {
			diag.add(c.diags, stmt.cond.pos, "'when' condition must be a compile-time 'bool' constant, got %s", type_name(&c.program.types, val.type))
			return nil, false
		}
		branch := stmt.body if val.bool_value else stmt.else_body
		body := make([]^checked.Stmt, len(branch))
		body_ok := true
		for bs, bi in branch {
			cs, cs_ok := check_stmt(c, bs)
			if !cs_ok {
				body_ok = false
				break
			}
			body[bi] = cs
		}
		if !body_ok {
			delete(body)
			return nil, false
		}
		s := new_stmt(c, .Block, stmt.pos)
		s.body = body
		return s, true

	case .If:
		cond := check_expr(c, stmt.cond, false)
		if cond == nil {
			return nil, false
		}
		if cond.type != types.BOOL && !is_b8_type(&c.program.types, cond.type) {
			diag.add(c.diags, stmt.cond.pos, "if condition must be 'bool', got %s", type_name(&c.program.types, cond.type))
			return nil, false
		}
		s := new_stmt(c, .If, stmt.pos)
		s.cond = cond
		s.label = stmt.label
		push_switch_label(c, stmt.label)
		c.break_depth += 1
		body, body_ok := check_block(c, stmt.body)
		c.break_depth -= 1
		pop_switch_label(c, stmt.label)
		if !body_ok {
			return nil, false
		}
		s.body = body
		if len(stmt.else_body) > 0 {
			else_body, else_ok := check_block(c, stmt.else_body)
			if !else_ok {
				return nil, false
			}
			s.else_body = else_body
		}
		return s, true

	case .For_Iter:
		if stmt.init != nil {
			outer_blk_fi := new_stmt(c, .Block, stmt.pos)
			inner_fi := stmt^
			inner_fi.init = nil
			outer_blk_fi.body = make([]^checked.Stmt, 2)
			init_checked_fi, init_fi_ok := check_stmt(c, stmt.init)
			if !init_fi_ok {
				return nil, false
			}
			outer_blk_fi.body[0] = init_checked_fi
			inner_checked_fi, inner_fi_ok := check_stmt(c, &inner_fi)
			if !inner_fi_ok {
				return nil, false
			}
			outer_blk_fi.body[1] = inner_checked_fi
			return outer_blk_fi, true
		}
		pos := stmt.pos
		c.iter_counter += 1
		counter := c.iter_counter
		call_checked: ^checked.Expr = nil
		iter_is_string := false
		iter_is_soa := false
		iter_soa_col := false
		iter_soa_ptr := false
		iter_soa_ptr_direct := false
		probe_ty_outer: types.ID = types.INVALID
		enum_probe_id: types.ID = types.INVALID
		nret := 0
		if stmt.expr.kind == .Call {
			call_checked = check_expr_impl(c, stmt.expr, false, true)
			if call_checked == nil {
				return nil, false
			}
			nret = call_return_count(c, call_checked)
			if nret == 1 {
				cr_ty_is := call_return_type_at(c, call_checked, 0)
				if cr_ty_is == types.STRING || cr_ty_is == types.CSTRING || types.kind_of(&c.program.types, cr_ty_is) == .String || types.kind_of(&c.program.types, cr_ty_is) == .CString {
					iter_is_string = true
				}
				cr_base_is := cr_ty_is
				if types.kind_of(&c.program.types, cr_base_is) == .Pointer {
					cr_base_is = types.elem_of(&c.program.types, cr_base_is)
				}
				cr_base_is = strip_distinct_id(&c.program.types, cr_base_is)
				if types.kind_of(&c.program.types, cr_base_is) == .Soa {
					iter_is_soa = true
				}
			}
		} else {
			probe := check_expr(c, stmt.expr, false)
			if probe != nil { probe_ty_outer = probe.type }
			if probe != nil && probe.kind == .Int_Literal && probe.type == types.TYPEID {
				enum_probe_id = types.ID(probe.int_value)
			}
			if probe != nil {
				probe_ty_is := probe.type
				if types.kind_of(&c.program.types, probe_ty_is) == .Pointer {
					probe_ty_is = types.elem_of(&c.program.types, probe_ty_is)
				}
				if probe_ty_is == types.STRING || probe_ty_is == types.CSTRING || types.kind_of(&c.program.types, probe_ty_is) == .String || types.kind_of(&c.program.types, probe_ty_is) == .CString {
					iter_is_string = true
				}
				probe_base_is := probe_ty_is
				for types.is_distinct(&c.program.types, probe_base_is) {
					probe_base_is = types.elem_of(&c.program.types, probe_base_is)
				}
				if types.kind_of(&c.program.types, probe_base_is) == .Soa {
					iter_is_soa = true
				}
				if probe.kind == .Index && probe.left != nil {
					bt_sp := probe.left.type
					if types.kind_of(&c.program.types, bt_sp) == .Pointer {
						bt_sp = types.elem_of(&c.program.types, bt_sp)
					}
					bt_sp = strip_distinct_id(&c.program.types, bt_sp)
					if types.kind_of(&c.program.types, bt_sp) == .Soa {
						iter_soa_ptr = true
					}
				} else if probe.kind == .Deref && probe.left != nil && types.kind_of(&c.program.types, probe.left.type) == .Soa_Pointer {
					iter_soa_ptr = true
				} else if types.kind_of(&c.program.types, probe.type) == .Soa_Pointer {
					iter_soa_ptr = true
					iter_soa_ptr_direct = true
				}
				if probe.kind == .Field && probe.left != nil && stmt.expr.left != nil && (stmt.expr.left.kind == .Ident || stmt.expr.left.kind == .Field || stmt.expr.left.kind == .Index || stmt.expr.left.kind == .Deref) {
					bt_sc := probe.left.type
					if types.kind_of(&c.program.types, bt_sc) == .Pointer {
						bt_sc = types.elem_of(&c.program.types, bt_sc)
					}
					bt_sc = strip_distinct_id(&c.program.types, bt_sc)
					if types.kind_of(&c.program.types, bt_sc) == .Soa && types.info_of(&c.program.types, bt_sc).soa_kind != 1 {
						iter_soa_col = true
					}
				}
			}
			if probe == nil {
				return nil, false
			}
			map_iter_ty := probe.type
			for types.is_distinct(&c.program.types, map_iter_ty) {
				map_iter_ty = types.elem_of(&c.program.types, map_iter_ty)
			}
			if types.kind_of(&c.program.types, map_iter_ty) == .Pointer {
				map_iter_ty = types.elem_of(&c.program.types, map_iter_ty)
				for types.is_distinct(&c.program.types, map_iter_ty) {
					map_iter_ty = types.elem_of(&c.program.types, map_iter_ty)
				}
			}
			if types.kind_of(&c.program.types, map_iter_ty) == .Map {
				minfo := types.info_of(&c.program.types, map_iter_ty)
				fs := new_stmt(c, .For_Map, pos)
				fs.expr = probe
				fs.key_local = -1
				fs.value_local = -1
				scopes_push(&c.scopes)
				declare_map_var := proc(cc: ^Checker, name: string, npos: int, ty: types.ID, is_ref: bool = false) -> int {
					if name == "_" {
						return -1
					}
					idx := len(cc.procedure.locals)
					append(&cc.procedure.locals, checked.Local{name = name, type = ty, pos = npos, is_ref = is_ref})
					scopes_declare(&cc.scopes, name, idx)
					return idx
				}
				key_ty0 := minfo.key_elem
				if stmt.iter_ref {
					key_ty0 = types.add_pointer(&c.program.types, key_ty0)
				}
				fs.key_local = declare_map_var(c, stmt.names[0], stmt.name_positions[0], key_ty0, stmt.iter_ref)
				if len(stmt.names) == 2 {
					value_ty := types.elem_of(&c.program.types, map_iter_ty)
					if stmt.iter_ref2 {
						value_ty = types.add_pointer(&c.program.types, value_ty)
					}
					fs.value_local = declare_map_var(c, stmt.names[1], stmt.name_positions[1], value_ty, stmt.iter_ref2)
				}
				fs.label = stmt.label
				fs.iter_ref = stmt.iter_ref2
				fs.key_ref = stmt.iter_ref
				push_loop_labels(c, stmt.label)
				c.loop_depth += 1
				c.break_depth += 1
				body, body_ok := check_block(c, stmt.body)
				c.break_depth -= 1
				c.loop_depth -= 1
				pop_loop_labels(c, stmt.label)
				scopes_pop(&c.scopes)
				if !body_ok {
					return nil, false
				}
				fs.body = body
				return fs, true
			}
			nret = 1
		}
		// Enum type iteration: for v in Some_Enum iterates over the enum members.
		if enum_probe_id != types.INVALID && types.is_enum(&c.program.types, enum_probe_id) {
			enum_iter_id := enum_probe_id
			ei_ptr := find_enum_info(c.enums, enum_iter_id)
			if ei_ptr != nil {
				arr_te_named := new(ast.Type_Expr)
				arr_te_named.kind = .Named
				arr_te_named.pos = pos
				arr_te_named.name = type_name(&c.program.types, enum_iter_id)
				arr_te := new(ast.Type_Expr)
				arr_te.kind = .Array
				arr_te.pos = pos
				arr_te.elem = arr_te_named
				arr_te.array_len = len(ei_ptr.members)
				lit := new(ast.Expr)
				lit.kind = .Array_Literal
				lit.pos = pos
				lit.type_expr = arr_te
				lit.args = make([]^ast.Expr, len(ei_ptr.members))
				for em, em_i in ei_ptr.members {
					conv := new(ast.Expr)
					conv.kind = .Call
					conv.pos = pos
					conv.name = arr_te_named.name
					conv.args = make([]^ast.Expr, 1)
					conv.args[0] = synth_int(em.value, pos)
					lit.args[em_i] = conv
				}
				arr_name_e := synth_name("__enums_", counter)
				arr_decl_e := synth_stmt(.Var_Decl, pos)
				arr_decl_e.name = arr_name_e
				arr_decl_e.name_pos = pos
				arr_decl_e.expr = lit
				idx_init_e := synth_stmt(.Var_Decl, pos)
				idx_init_e.name = synth_name("__enidx_", counter)
				idx_init_e.name_pos = pos
				idx_init_e.expr = synth_int(0, pos)
				idx_name_e := idx_init_e.name
				cond_e := new(ast.Expr)
				cond_e.kind = .Binary
				cond_e.pos = pos
				cond_e.binary_op = .Lt
				cond_e.left = synth_ident(idx_name_e, pos)
				len_e := new(ast.Expr)
				len_e.kind = .Call
				len_e.pos = pos
				len_e.name = "len"
				len_e.args = make([]^ast.Expr, 1)
				len_e.args[0] = synth_ident(arr_name_e, pos)
				cond_e.right = len_e
				post_e := synth_stmt(.Assign, pos)
				post_e.assign_op = .Add
				post_e.lhs = synth_ident(idx_name_e, pos)
				post_e.expr = synth_int(1, pos)
				prepend_e := 1
				if len(stmt.names) == 2 { prepend_e = 2 }
				loop_body_e := make([]^ast.Stmt, prepend_e + 1)
				lbi_e := 0
				if len(stmt.names) == 2 {
					index_decl_e := synth_stmt(.Var_Decl, stmt.name_positions[0])
					index_decl_e.name = stmt.names[0]
					index_decl_e.name_pos = stmt.name_positions[0]
					index_decl_e.expr = synth_ident(idx_name_e, pos)
					loop_body_e[lbi_e] = index_decl_e
					lbi_e += 1
				}
				value_decl_e := synth_stmt(.Var_Decl, pos)
				value_decl_e.name = stmt.names[len(stmt.names) - 1]
				value_decl_e.name_pos = stmt.name_positions[len(stmt.names) - 1]
				idx_expr_e := new(ast.Expr)
				idx_expr_e.kind = .Index
				idx_expr_e.pos = pos
				idx_expr_e.left = synth_ident(arr_name_e, pos)
				idx_expr_e.right = synth_ident(idx_name_e, pos)
				value_decl_e.expr = idx_expr_e
				loop_body_e[lbi_e] = value_decl_e
				lbi_e += 1
				inner_e := synth_stmt(.Block, pos)
				inner_e.body = stmt.body
				loop_body_e[lbi_e] = inner_e
				loop_e := synth_stmt(.For, pos)
				loop_e.label = stmt.label
				loop_e.init = idx_init_e
				loop_e.cond = cond_e
				loop_e.post = post_e
				loop_e.body = loop_body_e
				blk_e := synth_stmt(.Block, pos)
				blk_e.body = make([]^ast.Stmt, 2)
				blk_e.body[0] = arr_decl_e
				blk_e.body[1] = loop_e
				return check_stmt(c, blk_e)
			}
		}
		// Bit-set iteration desugar: for idx in 0..<nbits { if elem(idx) not_in set { continue } ... }
		{
			bs_type_1: types.ID = types.INVALID
			if stmt.expr.kind == .Call {
				if nret == 1 && call_checked != nil {
					crt_1 := call_return_type_at(c, call_checked, 0)
					bt_1 := crt_1
					for types.is_distinct(&c.program.types, bt_1) {
						bt_1 = types.elem_of(&c.program.types, bt_1)
					}
					if types.kind_of(&c.program.types, bt_1) == .Bit_Set {
						bs_type_1 = bt_1
					}
				}
			} else {
				bt_2 := probe_ty_outer
				for types.is_distinct(&c.program.types, bt_2) {
					bt_2 = types.elem_of(&c.program.types, bt_2)
				}
				if types.kind_of(&c.program.types, bt_2) == .Bit_Set {
					bs_type_1 = bt_2
				}
			}
			if bs_type_1 != types.INVALID {
				elem_bs := types.bitset_elem(&c.program.types, bs_type_1)
				nbits_bs := types.info_of(&c.program.types, bs_type_1).array_len
				iter_name_bs := synth_name("__bsiter_", counter)
				idx_name_bs := synth_name("__bsidx_", counter)
				iter_decl_bs := synth_stmt(.Var_Decl, pos)
				iter_decl_bs.name = iter_name_bs
				iter_decl_bs.name_pos = pos
				iter_decl_bs.expr = stmt.expr
				idx_init_bs := synth_stmt(.Var_Decl, pos)
				idx_init_bs.name = idx_name_bs
				idx_init_bs.name_pos = pos
				idx_init_bs.expr = synth_int(0, pos)
				cond_bs := new(ast.Expr)
				cond_bs.kind = .Binary
				cond_bs.pos = pos
				cond_bs.binary_op = .Lt
				cond_bs.left = synth_ident(idx_name_bs, pos)
				cond_bs.right = synth_int(u64(nbits_bs), pos)
				post_bs := synth_stmt(.Assign, pos)
				post_bs.assign_op = .Add
				post_bs.lhs = synth_ident(idx_name_bs, pos)
				post_bs.expr = synth_int(1, pos)
				make_cast_bs :: proc(elem_name_bs: string, idx_name_bs2: string, pos_bs2: int) -> ^ast.Expr {
					cast_bs := new(ast.Expr)
					cast_bs.kind = .Call
					cast_bs.pos = pos_bs2
					cast_bs.name = elem_name_bs
					cast_bs.args = make([]^ast.Expr, 1)
					cast_bs.args[0] = synth_ident(idx_name_bs2, pos_bs2)
					return cast_bs
				}
				elem_name_bs := type_name(&c.program.types, elem_bs)
				mem_bs := new(ast.Expr)
				mem_bs.kind = .Binary
				mem_bs.pos = pos
				mem_bs.binary_op = .Not_In
				mem_bs.left = make_cast_bs(elem_name_bs, idx_name_bs, pos)
				mem_bs.right = synth_ident(iter_name_bs, pos)
				skip_bs := synth_stmt(.If, pos)
				skip_bs.cond = mem_bs
				skip_body_bs := make([]^ast.Stmt, 1)
				skip_body_bs[0] = synth_stmt(.Continue, pos)
				skip_bs.body = skip_body_bs
				prepend_bs := 2
				if len(stmt.names) == 2 { prepend_bs = 3 }
				loop_body_bs := make([]^ast.Stmt, prepend_bs + 1)
				lbi_bs := 0
				if len(stmt.names) == 2 {
					index_decl_bs := synth_stmt(.Var_Decl, stmt.name_positions[1])
					index_decl_bs.name = stmt.names[1]
					index_decl_bs.name_pos = stmt.name_positions[1]
					index_decl_bs.expr = synth_ident(idx_name_bs, pos)
					loop_body_bs[lbi_bs] = index_decl_bs
					lbi_bs += 1
				}
				value_decl_bs := synth_stmt(.Var_Decl, stmt.name_positions[0])
				value_decl_bs.name = stmt.names[0]
				value_decl_bs.name_pos = stmt.name_positions[0]
				value_decl_bs.expr = make_cast_bs(elem_name_bs, idx_name_bs, pos)
				loop_body_bs[lbi_bs] = value_decl_bs
				lbi_bs += 1
				loop_body_bs[lbi_bs] = skip_bs
				lbi_bs += 1
				inner_blk_bs := synth_stmt(.Block, pos)
				inner_blk_bs.body = stmt.body
				loop_body_bs[lbi_bs] = inner_blk_bs
				loop_bs := synth_stmt(.For, pos)
				loop_bs.label = stmt.label
				loop_bs.init = idx_init_bs
				loop_bs.cond = cond_bs
				loop_bs.post = post_bs
				loop_bs.body = loop_body_bs
				block_bs := synth_stmt(.Block, pos)
				block_bs.body = make([]^ast.Stmt, 2)
				block_bs.body[0] = iter_decl_bs
				block_bs.body[1] = loop_bs
				return check_stmt(c, block_bs)
			}
		}
		if nret >= 2 {
			last_type := call_return_type_at(c, call_checked, nret - 1)
			if last_type == types.BOOL {
				if len(stmt.names) > nret - 1 {
					diag.add(c.diags, stmt.pos, "iterator returning %d value(s) supports at most %d loop variable(s)", nret, nret - 1)
					return nil, false
				}
				ok_name := synth_name("__it_ok_", counter)
				bind := synth_stmt(.Var_Decl, pos)
				bind.names = make([]string, nret)
				bind.name_positions = make([]int, nret)
				for n in 0 ..< nret - 1 {
					if n < len(stmt.names) {
						bind.names[n] = stmt.names[n]
						bind.name_positions[n] = stmt.name_positions[n]
					} else {
						bind.names[n] = synth_name("__it_val_", counter * 64 + n)
						bind.name_positions[n] = pos
					}
				}
				bind.names[nret - 1] = ok_name
				bind.name_positions[nret - 1] = pos
				bind.expr = stmt.expr
				cond_expr := new(ast.Expr)
				cond_expr.kind = .Unary
				cond_expr.pos = pos
				cond_expr.unary_op = .Not
				cond_expr.left = synth_ident(ok_name, pos)
				brk := synth_stmt(.Break, pos)
				if_stmt := synth_stmt(.If, pos)
				if_stmt.cond = cond_expr
				if_body := make([]^ast.Stmt, 1)
				if_body[0] = brk
				if_stmt.body = if_body
				loop_body := make([]^ast.Stmt, 3)
				loop_body[0] = bind
				loop_body[1] = if_stmt
				inner_blk_it := synth_stmt(.Block, pos)
				inner_blk_it.body = stmt.body
				loop_body[2] = inner_blk_it
				loop := synth_stmt(.For, pos)
				loop.label = stmt.label
				loop.body = loop_body
				block := synth_stmt(.Block, pos)
				block.body = make([]^ast.Stmt, 1)
				block.body[0] = loop
				return check_stmt(c, block)
			}
		}
		if iter_is_string && (stmt.expr.kind != .Call || nret == 1) && !stmt.reverse && !stmt.iter_ref {
			base_checked_fs := check_expr(c, stmt.expr, false)
			if base_checked_fs == nil {
				return nil, false
			}
			fs := new_stmt(c, .For_String, pos)
			fs.expr = base_checked_fs
			fs.key_local = -1
			fs.value_local = -1
			scopes_push(&c.scopes)
			declare_str_var :: proc(cc: ^Checker, name: string, npos: int, ty: types.ID) -> int {
				if name == "_" {
					return -1
				}
				idx := len(cc.procedure.locals)
				append(&cc.procedure.locals, checked.Local{name = name, type = ty, pos = npos})
				scopes_declare(&cc.scopes, name, idx)
				return idx
			}
			if len(stmt.names) > 0 {
				fs.value_local = declare_str_var(c, stmt.names[0], stmt.name_positions[0], types.RUNE)
			}
			if len(stmt.names) == 2 {
				fs.key_local = declare_str_var(c, stmt.names[1], stmt.name_positions[1], types.INT)
			}
			fs.label = stmt.label
			push_loop_labels(c, stmt.label)
			c.loop_depth += 1
			c.break_depth += 1
			body_fs, body_fs_ok := check_block(c, stmt.body)
			c.break_depth -= 1
			c.loop_depth -= 1
			pop_loop_labels(c, stmt.label)
			scopes_pop(&c.scopes)
			if !body_fs_ok {
				return nil, false
			}
			fs.body = body_fs
			return fs, true
		}
		if nret > 1 && stmt.expr.kind == .Call {
			first_ret_type := call_return_type_at(c, call_checked, 0)
			fk_mr := types.kind_of(&c.program.types, first_ret_type)
			if fk_mr == .Slice || fk_mr == .Array || fk_mr == .Dynamic || fk_mr == .String || fk_mr == .Map || fk_mr == .Soa {
				coll_name_mr := synth_name("__coll_", counter)
				bind_mr := synth_stmt(.Var_Decl, pos)
				bind_mr.names = make([]string, nret)
				bind_mr.name_positions = make([]int, nret)
				bind_mr.names[0] = coll_name_mr
				bind_mr.name_positions[0] = pos
				for dn_mr in 1 ..< nret {
					bind_mr.names[dn_mr] = synth_name("__mr_disc_", counter * 64 + dn_mr)
					bind_mr.name_positions[dn_mr] = pos
				}
				bind_mr.expr = stmt.expr
				inner_mr := synth_stmt(.For_Iter, pos)
				inner_mr.label = stmt.label
				inner_mr.names = stmt.names
				inner_mr.name_positions = stmt.name_positions
				inner_mr.iter_ref = stmt.iter_ref
				inner_mr.reverse = stmt.reverse
				inner_mr.expr = synth_ident(coll_name_mr, pos)
				inner_mr.body = stmt.body
				block_mr := synth_stmt(.Block, pos)
				block_mr.body = make([]^ast.Stmt, 2)
				block_mr.body[0] = bind_mr
				block_mr.body[1] = inner_mr
				return check_stmt(c, block_mr)
			}
		}
		if nret == 1 {
			iter_name := synth_name("__iter_", counter)
			idx_name := synth_name("__idx_", counter)
			soa_col_base_name := ""
			if iter_soa_col {
				soa_col_base_name = synth_name("__soabase_", counter)
			}
			iter_decl := synth_stmt(.Var_Decl, pos)
			iter_decl.name = iter_name
			iter_decl.name_pos = pos
			coll_temp_name := ""
			if stmt.iter_ref || (iter_soa_ptr && !iter_soa_ptr_direct) {
				addr_decl := new(ast.Expr)
				addr_decl.kind = .Address_Of
				addr_decl.pos = pos
				addr_decl.left = stmt.expr
				if stmt.expr.kind != .Ident && stmt.expr.kind != .Field && stmt.expr.kind != .Index && stmt.expr.kind != .Deref {
					coll_temp_name = synth_name("__coll_", counter)
					hidden_ident := new(ast.Expr)
					hidden_ident.kind = .Ident
					hidden_ident.pos = pos
					hidden_ident.name = coll_temp_name
					addr_decl.left = hidden_ident
				}
				iter_decl.expr = addr_decl
			} else {
				iter_decl.expr = stmt.expr
			}
			idx_init := synth_stmt(.Var_Decl, pos)
			idx_init.name = idx_name
			idx_init.name_pos = pos
			if stmt.reverse {
				len_call_i := new(ast.Expr)
				len_call_i.kind = .Call
				len_call_i.pos = pos
				len_call_i.name = "len"
				len_args_i := make([]^ast.Expr, 1)
				if iter_soa_col {
					len_args_i[0] = synth_ident(soa_col_base_name, pos)
				} else if stmt.iter_ref || iter_soa_ptr {
					dl := new(ast.Expr)
					dl.kind = .Deref
					dl.pos = pos
					dl.left = synth_ident(iter_name, pos)
					len_args_i[0] = dl
				} else {
					len_args_i[0] = synth_ident(iter_name, pos)
				}
				len_call_i.args = len_args_i
				sub_node := new(ast.Expr)
				sub_node.kind = .Binary
				sub_node.pos = pos
				sub_node.binary_op = .Sub
				sub_node.left = len_call_i
				sub_node.right = synth_int(1, pos)
				idx_init.expr = sub_node
			} else {
				idx_init.expr = synth_int(0, pos)
			}
			cond_expr := new(ast.Expr)
			cond_expr.kind = .Binary
			cond_expr.pos = pos
			cond_expr.binary_op = .Ge if stmt.reverse else .Lt
			cond_expr.left = synth_ident(idx_name, pos)
			len_call := new(ast.Expr)
			len_call.kind = .Call
			len_call.pos = pos
			len_call.name = "len"
			len_args := make([]^ast.Expr, 1)
			if iter_soa_col {
				len_args[0] = synth_ident(soa_col_base_name, pos)
			} else if stmt.iter_ref || iter_soa_ptr {
				deref_len := new(ast.Expr)
				deref_len.kind = .Deref
				deref_len.pos = pos
				deref_len.left = synth_ident(iter_name, pos)
				len_args[0] = deref_len
			} else {
				len_args[0] = synth_ident(iter_name, pos)
			}
			len_call.args = len_args
			cond_expr.right = len_call
			if stmt.reverse {
				cond_expr.right = synth_int(0, pos)
			}
			post := synth_stmt(.Assign, pos)
			post.assign_op = .Sub if stmt.reverse else .Add
			post.lhs = synth_ident(idx_name, pos)
			post.expr = synth_int(1, pos)
			prepend_count := 2 if len(stmt.names) == 2 else 1
			soa_ref_iter := stmt.iter_ref && iter_is_soa
			loop_body := make([]^ast.Stmt, prepend_count + 1 + (2 if soa_ref_iter else 0))
			lbi := 0
			if len(stmt.names) == 2 {
				index_decl := synth_stmt(.Var_Decl, stmt.name_positions[1])
				index_decl.name = stmt.names[1]
				index_decl.name_pos = stmt.name_positions[1]
				index_decl.expr = synth_ident(idx_name, pos)
				// Enum-indexed arrays: the index variable has the key enum
				// type, converted from the integer counter.
				kb_ty := probe_ty_outer
				if types.kind_of(&c.program.types, kb_ty) == .Pointer {
					kb_ty = types.elem_of(&c.program.types, kb_ty)
				}
				kb_ty = strip_distinct_id(&c.program.types, kb_ty)
				if types.kind_of(&c.program.types, kb_ty) == .Array {
					ke_ty := types.info_of(&c.program.types, kb_ty).key_elem
					if ke_ty != types.INVALID && types.is_enum(&c.program.types, ke_ty) {
						conv_ke := new(ast.Expr)
						conv_ke.kind = .Call
						conv_ke.pos = pos
						conv_ke.name = type_name(&c.program.types, ke_ty)
						conv_ke.args = make([]^ast.Expr, 1)
						conv_ke.args[0] = synth_ident(idx_name, pos)
						index_decl.expr = conv_ke
					}
				}
				loop_body[lbi] = index_decl
				lbi += 1
			}
			value_decl := synth_stmt(.Var_Decl, stmt.name_positions[0])
			value_decl.iter_ref = stmt.iter_ref && !soa_ref_iter
			if soa_ref_iter {
				value_decl.soa_for_base_name = iter_name
				value_decl.soa_for_idx_name = idx_name
			}
			value_decl.name = stmt.names[0]
			value_decl.name_pos = stmt.name_positions[0]
			index_expr := new(ast.Expr)
			index_expr.kind = .Index
			index_expr.pos = pos
			if stmt.iter_ref || iter_soa_ptr {
				deref_base := new(ast.Expr)
				deref_base.kind = .Deref
				deref_base.pos = pos
				deref_base.left = synth_ident(iter_name, pos)
				index_expr.left = deref_base
			} else {
				index_expr.left = synth_ident(iter_name, pos)
			}
			index_expr.right = synth_ident(idx_name, pos)
			if stmt.iter_ref && !soa_ref_iter {
				addr_expr := new(ast.Expr)
				addr_expr.kind = .Address_Of
				addr_expr.pos = pos
				addr_expr.left = index_expr
				value_decl.expr = addr_expr
			} else if iter_is_string {
				conv_rune := new(ast.Expr)
				conv_rune.kind = .Call
				conv_rune.pos = pos
				conv_rune.name = "rune"
				conv_rune.args = make([]^ast.Expr, 1)
				conv_rune.args[0] = index_expr
				value_decl.expr = conv_rune
			} else {
				value_decl.expr = index_expr
			}
			loop_body[lbi] = value_decl
			lbi += 1
			soa_snap_name := ""
			if soa_ref_iter {
				soa_snap_name = synth_name("__soasnap_", counter)
				snap_decl := synth_stmt(.Var_Decl, pos)
				snap_decl.name = soa_snap_name
				snap_decl.name_pos = pos
				snap_decl.expr = synth_ident(stmt.names[0], pos)
				loop_body[lbi] = snap_decl
				lbi += 1
			}
			inner_blk_coll := synth_stmt(.Block, pos)
			inner_blk_coll.body = stmt.body
			loop_body[lbi] = inner_blk_coll
			lbi += 1
			if soa_ref_iter {
				scatter_lhs := new(ast.Expr)
				scatter_lhs.kind = .Index
				scatter_lhs.pos = pos
				scatter_lhs.left = synth_ident(iter_name, pos)
				scatter_lhs.right = synth_ident(idx_name, pos)
				if stmt.expr.kind != .Ident && stmt.expr.kind != .Field && stmt.expr.kind != .Index && stmt.expr.kind != .Deref {
					scatter_lhs.left = synth_ident(coll_temp_name, pos)
				}
				scatter_stmt := synth_stmt(.Assign, pos)
				scatter_stmt.soa_scatter_merge = true
				scatter_stmt.soa_snap_name = soa_snap_name
				scatter_stmt.lhs = scatter_lhs
				scatter_stmt.expr = synth_ident(stmt.names[0], pos)
				loop_body[lbi] = scatter_stmt
				lbi += 1
			}
			loop := synth_stmt(.For, pos)
			loop.label = stmt.label
			loop.init = idx_init
			loop.cond = cond_expr
			loop.post = post
			loop.body = loop_body
			block := synth_stmt(.Block, pos)
			base_decl_sc: ^ast.Stmt = nil
			if iter_soa_col {
				base_decl_sc = synth_stmt(.Var_Decl, pos)
				base_decl_sc.name = soa_col_base_name
				base_decl_sc.name_pos = pos
				base_decl_sc.expr = stmt.expr.left
			}
			if coll_temp_name != "" {
				coll_decl := synth_stmt(.Var_Decl, pos)
				coll_decl.name = coll_temp_name
				coll_decl.name_pos = pos
				coll_decl.expr = stmt.expr
				if base_decl_sc != nil {
					block.body = make([]^ast.Stmt, 4)
					block.body[0] = base_decl_sc
					block.body[1] = coll_decl
					block.body[2] = iter_decl
					block.body[3] = loop
				} else {
					block.body = make([]^ast.Stmt, 3)
					block.body[0] = coll_decl
					block.body[1] = iter_decl
					block.body[2] = loop
				}
			} else if base_decl_sc != nil {
				block.body = make([]^ast.Stmt, 3)
				block.body[0] = base_decl_sc
				block.body[1] = iter_decl
				block.body[2] = loop
			} else {
				block.body = make([]^ast.Stmt, 2)
				block.body[0] = iter_decl
				block.body[1] = loop
			}
			return check_stmt(c, block)
		}
		diag.add(c.diags, stmt.pos, "cannot iterate over call returning %d values", nret)
		return nil, false

	case .For:
		s := new_stmt(c, .For, stmt.pos)
		scopes_push(&c.scopes)

		if stmt.init != nil {
			init_stmt, init_ok := check_stmt(c, stmt.init)
			if !init_ok {
				scopes_pop(&c.scopes)
				return nil, false
			}
			if init_stmt.kind != .Init_Local && init_stmt.kind != .Init_Locals && init_stmt.kind != .Assign && init_stmt.kind != .Multi_Assign && init_stmt.kind != .Expr {
				diag.add(c.diags, stmt.init.pos, "for initializer must be a variable declaration or assignment")
				scopes_pop(&c.scopes)
				return nil, false
			}
			// Synthesized range loops: unify loop variable type with the end-bound temp type.
			if stmt.init.kind == .Var_Decl && stmt.cond != nil && stmt.cond.kind == .Binary && (stmt.cond.binary_op == .Lt || stmt.cond.binary_op == .Le) && stmt.cond.left != nil && stmt.cond.left.kind == .Ident && stmt.cond.left.name == stmt.init.name && stmt.cond.right != nil && stmt.cond.right.kind == .Ident && len(stmt.cond.right.name) >= 11 && stmt.cond.right.name[:11] == "__range_end" {
				if end_idx_r := scopes_lookup(&c.scopes, stmt.cond.right.name); end_idx_r >= 0 {
					end_type_r := c.procedure.locals[end_idx_r].type
					if var_idx_r := scopes_lookup(&c.scopes, stmt.init.name); var_idx_r >= 0 && types.is_integer(&c.program.types, end_type_r) {
						var_type_r := c.procedure.locals[var_idx_r].type
						if end_type_r == types.INT && var_type_r != types.INT && types.is_integer(&c.program.types, var_type_r) && c.procedure.locals[end_idx_r].has_const_int {
							uval := u64(c.procedure.locals[end_idx_r].const_int_value)
							if int_literal_fits_type(&c.program.types, uval, var_type_r) {
								c.procedure.locals[end_idx_r].type = var_type_r
							}
						} else if init_stmt.expr != nil && is_const_int_expr(init_stmt.expr) {
							c.procedure.locals[var_idx_r].type = end_type_r
							init_stmt.expr.type = end_type_r
						}
					}
				}
			}
			s.init = init_stmt
		}

		if stmt.cond != nil {
			cond := check_expr(c, stmt.cond, false)
			if cond == nil {
				scopes_pop(&c.scopes)
				return nil, false
			}
			if cond.type != types.BOOL && !is_b8_type(&c.program.types, cond.type) {
				diag.add(c.diags, stmt.cond.pos, "for condition must be 'bool', got %s", type_name(&c.program.types, cond.type))
				scopes_pop(&c.scopes)
				return nil, false
			}
			s.cond = cond
		}

		if stmt.post != nil {
			post_stmt, post_ok := check_stmt(c, stmt.post)
			if !post_ok {
				scopes_pop(&c.scopes)
				return nil, false
			}
			if post_stmt.kind != .Assign && post_stmt.kind != .Multi_Assign {
				diag.add(c.diags, stmt.post.pos, "for post statement must be an assignment")
				scopes_pop(&c.scopes)
				return nil, false
			}
			s.post = post_stmt
		}

		s.label = stmt.label
		push_loop_labels(c, stmt.label)
		c.loop_depth += 1
		c.break_depth += 1
		body, body_ok := check_block(c, stmt.body)
		c.break_depth -= 1
		c.loop_depth -= 1
		pop_loop_labels(c, stmt.label)
		scopes_pop(&c.scopes)
		if !body_ok {
			return nil, false
		}
		s.body = body
		return s, true

	case .Switch:
		s := new_stmt(c, .Switch, stmt.pos)
		tag: ^checked.Expr = nil
		tag_type := types.INVALID
		is_type_switch := false
		if stmt.expr != nil && stmt.expr.kind == .Type_Assert && stmt.expr.type_switch {
			is_type_switch = true
			base := check_expr(c, stmt.expr.left, false)
			if base == nil {
				return nil, false
			}
			base = deref_ref_local(c, base)
			if base.type != types.ANY && types.kind_of(&c.program.types, base.type) != .Union {
				diag.add(c.diags, stmt.expr.pos, "type switch requires an 'any' or union value, got %s", type_name(&c.program.types, base.type))
				return nil, false
			}
			tag = new_expr(c)
			tag.kind = .Type_Of
			tag.pos = stmt.expr.pos
			tag.left = base
			tag.type = types.TYPEID
			tag_type = types.TYPEID
			s.expr = tag
			s.is_type_switch = true
		} else if stmt.switch_var != "" {
			is_type_switch = true
			base := check_expr(c, stmt.expr, false)
			if base == nil {
				return nil, false
			}
			base = deref_ref_local(c, base)
			if base.type != types.ANY && types.kind_of(&c.program.types, base.type) != .Union {
				diag.add(c.diags, stmt.expr.pos, "type switch requires an 'any' or union value, got %s", type_name(&c.program.types, base.type))
				return nil, false
			}
			tag = new_expr(c)
			tag.kind = .Type_Of
			tag.pos = stmt.expr.pos
			tag.left = base
			tag.type = types.TYPEID
			tag_type = types.TYPEID
			s.expr = tag
			s.switch_base = base
			s.is_type_switch = true
		} else if stmt.expr != nil {
			tag = check_expr(c, stmt.expr, false)
			if tag == nil {
				return nil, false
			}
			tag_type = tag.type
			tag_kind := types.kind_of(&c.program.types, tag_type)
			if !types.is_integer_kind(tag_kind) && tag_kind != .Bool && (tag_kind != .F16 && tag_kind != .F32 && tag_kind != .F64) && tag_kind != .String && tag_kind != .CString && tag_kind != .Typeid && tag_kind != .Bit_Set && tag_kind != .Union && tag_kind != .Procedure && tag_kind != .Pointer && tag_kind != .Multi_Pointer && tag_kind != .Rawptr {
diag.add(c.diags, stmt.expr.pos, "switch tag must be an integer, bool, float, or string, got %s", type_name(&c.program.types, tag_type))
				return nil, false
			}
			s.expr = tag
		}

		s.label = stmt.label
		push_switch_label(c, stmt.label)
		c.break_depth += 1
		cases := make([dynamic]checked.Switch_Case, 0, len(stmt.cases))
		has_default := false
		cases_ok := true
		for ac in stmt.cases {
			cc: checked.Switch_Case
			cc.pos = ac.pos
			cc.is_default = ac.is_default
			cc.bound_local = -1
			bound_type := types.INVALID
			if ac.is_default {
				if has_default {
					diag.add(c.diags, ac.pos, "multiple default cases in switch")
					cases_ok = false
					break
				}
				has_default = true
			} else {
				values := make([]^checked.Expr, len(ac.values))
				values_ok := true
				for av, vi in ac.values {
					if is_type_switch {
						if av.kind == .Nil_Literal {
							ce_nil := new_expr(c)
							ce_nil.kind = .Int_Literal
							ce_nil.type = types.TYPEID
							ce_nil.pos = av.pos
							ce_nil.int_value = 0
							values[vi] = ce_nil
							bound_type = types.VOID
							continue
						}
						tid, tid_ok := resolve_type_arg(&c.program.types, av, c.diags, "type switch")
						if !tid_ok {
							values_ok = false
							break
						}
						if types.kind_of(&c.program.types, tag.left.type) == .Union {
							is_variant := false
							for v in types.union_data(&c.program.types, tag.left.type).variants {
								if v == tid { is_variant = true; break }
							}
							if !is_variant {
								diag.add(c.diags, av.pos, "type %s is not a variant of union %s", type_name(&c.program.types, tid), type_name(&c.program.types, tag.left.type))
								values_ok = false
								break
							}
						}
						ce := new_expr(c)
						ce.kind = .Int_Literal
						ce.type = types.TYPEID
						ce.pos = av.pos
						if types.kind_of(&c.program.types, tag.left.type) == .Union {
							if tv, tv_ok := types.union_tag_for_variant(&c.program.types, tag.left.type, tid); tv_ok {
								ce.int_value = tv
							} else {
								ce.int_value = u64(tid)
							}
						} else {
							ce.int_value = u64(tid)
						}
						values[vi] = ce
						bound_type = tid
						continue
					}
					saved_exp_sw := c.expected_type
					if tag_type != types.INVALID {
						c.expected_type = tag_type
					}
					ce := check_expr(c, av, false)
					c.expected_type = saved_exp_sw
					if ce == nil {
						values_ok = false
						break
					}
					if stmt.expr != nil {
						if ce.kind == .Range_Expr {
							if !coerce_expr(c, ce.left, tag_type) || !coerce_expr(c, ce.right, tag_type) {
								diag.add(c.diags, av.pos, "case value has type %s, expected %s", type_name(&c.program.types, ce.type), type_name(&c.program.types, tag_type))
								values_ok = false
								break
							}
							ce.type = tag_type
						} else if !coerce_expr(c, ce, tag_type) {
							if !(ce.type == types.INT && types.is_integer(&c.program.types, tag_type) && is_const_int_expr(ce)) {
								diag.add(c.diags, av.pos, "case value has type %s, expected %s", type_name(&c.program.types, ce.type), type_name(&c.program.types, tag_type))
								values_ok = false
								break
							}
							ce.type = tag_type
						}
					} else {
						if ce.type != types.BOOL {
							diag.add(c.diags, av.pos, "switch case condition must be 'bool', got %s", type_name(&c.program.types, ce.type))
							values_ok = false
							break
						}
					}
					values[vi] = ce
				}
				if !values_ok {
					delete(values)
					cases_ok = false
					break
				}
				cc.values = values
				if stmt.switch_var != "" && len(values) != 1 {
					bound_type = tag.left.type
				}
			}
			if stmt.switch_var != "" && ac.is_default {
				bound_type = tag.left.type
			}
			bound_pushed := false
			if stmt.switch_var != "" {
				bound_idx := len(c.procedure.locals)
				local_bound_type := bound_type
				if stmt.iter_ref && bound_type != types.INVALID {
					local_bound_type = types.add_pointer(&c.program.types, bound_type)
				}
				append(&c.procedure.locals, checked.Local{name = stmt.switch_var, type = local_bound_type, pos = stmt.switch_var_pos, is_ref = stmt.iter_ref})
				cc.bound_local = bound_idx
				cc.bound_type = local_bound_type
				cc.bound_ref = stmt.iter_ref
				scopes_push(&c.scopes)
				scopes_declare(&c.scopes, stmt.switch_var, bound_idx)
				bound_pushed = true
			}
			body, body_ok := check_block(c, ac.body)
			if bound_pushed {
				scopes_pop(&c.scopes)
			}
			if !body_ok {
				delete(cc.values)
				cases_ok = false
				break
			}
			cc.body = body
			for bs_ft in body {
				if bs_ft.kind == .Fallthrough { cc.has_fallthrough = true }
			}
			append(&cases, cc)
		}
		c.break_depth -= 1
		pop_switch_label(c, stmt.label)
		if !cases_ok {
			for cc in cases {
				delete(cc.values)
				delete(cc.body)
			}
			delete(cases)
			return nil, false
		}
		s.cases = cases[:]
		return s, true

	case .Block:
		s := new_stmt(c, .Block, stmt.pos)
		s.label = stmt.label
		push_switch_label(c, stmt.label)
		c.break_depth += 1
		body, body_ok := check_block(c, stmt.body)
		c.break_depth -= 1
		pop_switch_label(c, stmt.label)
		if !body_ok {
			return nil, false
		}
		s.body = body
		return s, true

	case .Break:
		if c.break_depth == 0 {
			diag.add(c.diags, stmt.pos, "'break' is only allowed inside a loop or switch")
			return nil, false
		}
		if stmt.name != "" && !find_label_in(c.break_labels, stmt.name) {
			diag.add(c.diags, stmt.pos, "unknown loop label '%s'", stmt.name)
			return nil, false
		}
		bs := new_stmt(c, .Break, stmt.pos)
		bs.label = stmt.name
		return bs, true

	case .Fallthrough:
		if c.break_depth == 0 {
			diag.add(c.diags, stmt.pos, "'fallthrough' is only allowed inside a switch")
			return nil, false
		}
		return new_stmt(c, .Fallthrough, stmt.pos), true

	case .Continue:
		if c.loop_depth == 0 {
			diag.add(c.diags, stmt.pos, "'continue' is only allowed inside a loop")
			return nil, false
		}
		if stmt.name != "" && !find_label_in(c.loop_labels, stmt.name) {
			diag.add(c.diags, stmt.pos, "unknown loop label '%s'", stmt.name)
			return nil, false
		}
		cs := new_stmt(c, .Continue, stmt.pos)
		cs.label = stmt.name
		return cs, true

	case .Using:
		base := check_expr(c, stmt.expr, false)
		if base == nil {
			return nil, false
		}
		struct_id := base.type
		if types.kind_of(&c.program.types, struct_id) == .Pointer {
			struct_id = types.elem_of(&c.program.types, struct_id)
		}
		if types.kind_of(&c.program.types, struct_id) == .Soa_Pointer {
			struct_id = types.info_of(&c.program.types, strip_distinct_id(&c.program.types, struct_id)).elem
			struct_id = types.info_of(&c.program.types, strip_distinct_id(&c.program.types, struct_id)).elem
		}
		if types.kind_of(&c.program.types, struct_id) != .Struct {
			diag.add(c.diags, stmt.expr.pos, "'using' requires a struct or pointer to struct value, got %s", type_name(&c.program.types, base.type))
			return nil, false
		}
		append(&c.scopes.usings, base)
		return new_stmt(c, .Block, stmt.pos), true

	case .Defer:
		s := new_stmt(c, .Defer, stmt.pos)
		if stmt.expr != nil {
			expr := check_expr(c, stmt.expr, false)
			if expr == nil {
				return nil, false
			}
			if expr.kind != .Call {
				diag.add(c.diags, stmt.pos, "defer requires a procedure call")
				return nil, false
			}
			s.expr = expr
			return s, true
		}
		body, body_ok := check_block(c, stmt.body)
		if !body_ok {
			return nil, false
		}
		s.body = body
		return s, true
	}
	return nil, false
}

@(private)
stmt_contains_own_break :: proc(stmts: []^checked.Stmt, label: string) -> bool {
	for bs in stmts {
		if bs == nil {
			continue
		}
		#partial switch bs.kind {
		case .Break:
			if label == "" || bs.label == label {
				return true
			}
		case .For, .For_Map, .Switch:
			// breaks inside nested loops/switches target those, not this loop (unless labeled for this loop)
			if label != "" && stmt_contains_own_break(bs.body, label) {
				return true
			}
		case .Block, .If:
			if stmt_contains_own_break(bs.body, label) { return true }
			if stmt_contains_own_break(bs.else_body, label) { return true }
		}
		if bs.cases != nil {
			for cs in bs.cases {
				if label != "" && stmt_contains_own_break(cs.body, label) { return true }
			}
		}
		if bs.init != nil && stmt_contains_own_break([]^checked.Stmt{bs.init}, label) { return true }
	}
	return false
}

@(private)
sequence_always_returns :: proc(stmts: []^checked.Stmt) -> bool {
	for s in stmts {
		if s == nil {
			continue
		}
		if stmt_always_returns(s) {
			return true
		}
	}
	return false
}

@(private)
stmt_always_returns :: proc(s: ^checked.Stmt) -> bool {
	#partial switch s.kind {
	case .Return:
		return true
	case .Expr:
		return s.expr != nil && s.expr.kind == .Panic
	case .For:
		return s.cond == nil && !stmt_contains_own_break(s.body, s.label)
	case .Block:
		return sequence_always_returns(s.body)
	case .If:
		return len(s.else_body) > 0 && sequence_always_returns(s.body) && sequence_always_returns(s.else_body)
	case .Switch:
		has_default := false
		if len(s.cases) == 0 {
			return false
		}
		next_returns := false
		for ci := len(s.cases) - 1; ci >= 0; ci -= 1 {
			c := s.cases[ci]
			if c.is_default {
				has_default = true
			}
			case_returns := sequence_always_returns(c.body) || (c.has_fallthrough && next_returns)
			if !case_returns {
				return false
			}
			next_returns = true
		}
		return has_default || s.is_type_switch
	}
	return false
}

@(private)
has_dollar_name :: proc(s: string) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == '$' {
			return true
		}
	}
	return false
}

is_builtin_name :: proc(s: string) -> bool #no_bounds_check {
	return len(s) >= 10 && s[0] == '_' && s[1] == '_' && s[2] == 'b' && s[3] == 'u' && s[4] == 'i' && s[5] == 'l' && s[6] == 't' && s[7] == 'i' && s[8] == 'n' && s[9] == '$'
}

strings_contains :: proc(haystack, needle: string) -> bool #no_bounds_check {
	nlen := len(needle)
	if nlen == 0 {
		return true
	}
	hlen := len(haystack)
	if nlen > hlen {
		return false
	}
	first := needle[0]
	limit := hlen - nlen
	for i in 0 ..= limit {
		if haystack[i] == first {
			ok := true
			for j in 1 ..< nlen {
				if haystack[i + j] != needle[j] {
					ok = false
					break
				}
			}
			if ok {
				return true
			}
		}
	}
	return false
}

@(private)
register_top_name :: proc(names: ^map[string]bool, name: string, pos: int, diags: ^diag.List) -> bool {
	if name == "_" || (len(name) >= 2 && name[len(name) - 2] == '$' && name[len(name) - 1] == '_') {
		return true
	}
	if _, exists := names^[name]; exists {
		if is_nested_decl_name(name) {
			return true
		}
		diag.add(diags, pos, "duplicate top-level name '%s'", name)
		return false
	}
	names^[name] = true
	return true
}

// check validates the parsed file and produces checked procedures and globals.
// On failure it destroys partial allocations and returns a zero Program.
@(private)
expr_mentions_proc :: proc(e: ^ast.Expr, program: ^checked.Program) -> bool {
	if e == nil {
		return false
	}
	if e.name != "" && (is_builtin_name(e.name) || find_proc(program, e.name) >= 0) {
		return true
	}
	if expr_mentions_proc(e.left, program) { return true }
	if expr_mentions_proc(e.right, program) { return true }
	if expr_mentions_proc(e.low, program) { return true }
	if expr_mentions_proc(e.high, program) { return true }
	for a in e.args {
		if expr_mentions_proc(a, program) { return true }
	}
	for a in e.key_exprs {
		if expr_mentions_proc(a, program) { return true }
	}
	return false
}

// True if the expression contains a call to a user procedure (constant-
// foldable builtin calls such as len/min/size_of are handled by
// const_eval and resolve successfully, so they never reach the diag).
expr_has_proc_call :: proc(e: ^ast.Expr, program: ^checked.Program) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Call {
		callee_name_pc := e.name
		if callee_name_pc == "" && e.left != nil {
			callee_name_pc = e.left.name
		}
		base_pc := call_base_name(callee_name_pc)
		if base_pc != "len" && base_pc != "cap" && base_pc != "size_of" && base_pc != "align_of" && base_pc != "offset_of" && base_pc != "min" && base_pc != "max" && base_pc != "clamp" && base_pc != "transmute" && base_pc != "typeid_of" && base_pc != "constant_log2" && base_pc != "log2" && base_pc != "has_target_feature" {
			if callee_name_pc != "" && (is_builtin_name(callee_name_pc) || find_proc(program, callee_name_pc) >= 0) {
				return true
			}
			// Selector/mangled callee (e.g. pkg.f() rewritten): base match.
			if find_proc(program, callee_name_pc) >= 0 {
				return true
			}
		}
	}
	if expr_has_proc_call(e.left, program) { return true }
	if expr_has_proc_call(e.right, program) { return true }
	if expr_has_proc_call(e.low, program) { return true }
	if expr_has_proc_call(e.high, program) { return true }
	for a in e.args {
		if expr_has_proc_call(a, program) { return true }
	}
	for a in e.key_exprs {
		if expr_has_proc_call(a, program) { return true }
	}
	return false
}

make_stub_proc :: proc(program2: ^checked.Program, tt2: ^types.Table, name: string, param_types: []types.ID, return_types: []types.ID, variadic_index: int, variadic_elem: types.ID) {
	cp := checked.Procedure{name = name, has_context = false, context_local = -1, variadic_index = variadic_index, variadic_elem = variadic_elem, is_variadic = variadic_index >= 0}
	param_names := [4]string{"a", "b", "c", "d"}
	for pt, pi3 in param_types {
		if pi3 == variadic_index {
			append(&cp.locals, checked.Local{name = param_names[pi3], type = types.add_slice(tt2, pt), pos = 0})
		} else {
			append(&cp.locals, checked.Local{name = param_names[pi3], type = pt, pos = 0})
		}
	}
	cp.param_count = len(cp.locals)
	for rt in return_types {
		append(&cp.returns, checked.Return_Info{type = rt, name = "", local = -1})
	}
	if len(return_types) == 1 {
		cp.return_type = return_types[0]
	} else {
		cp.return_type = types.VOID
	}
	ret_stmt := new(checked.Stmt)
	ret_stmt.kind = .Return
	ret_stmt.or_err_index = -1
	if len(return_types) == 1 {
		lit0 := new(checked.Expr)
		lit0.kind = .Int_Literal
		lit0.type = return_types[0]
		lit0.int_value = 0
		ret_stmt.expr = lit0
	} else {
		ret_stmt.exprs = make([]^checked.Expr, len(return_types))
		for ri4 in 0 ..< len(return_types) {
			lit4 := new(checked.Expr)
			lit4.kind = .Int_Literal
			lit4.type = return_types[ri4]
			lit4.int_value = 0
			ret_stmt.exprs[ri4] = lit4
		}
	}
	append(&cp.stmts, ret_stmt)
	stub_idx := len(program2.procs)
	append(&program2.procs, cp)
	register_proc_index(program2, cp.name, stub_idx)
}
// Approximate SysV eightbyte register usage of one fixed C parameter type.
va_param_reg_counts :: proc(c: ^Checker, tid_in: types.ID) -> (gp: int, fp: int) {
	tt := &c.program.types
	tid := tid_in
	for types.is_distinct(tt, tid) {
		tid = types.elem_of(tt, tid)
	}
	jk := types.kind_of(tt, tid)
	if jk == .F16 || jk == .F32 || jk == .F64 {
		return 0, 1
	}
	if jk == .String || jk == .Slice || jk == .Any || jk == .Dynamic || jk == .Map || jk == .Soa_Pointer {
		return 2, 0
	}
	if jk == .I128 || jk == .U128 {
		return 2, 0
	}
	sz := types.size_of(tt, tid)
	if sz <= 0 || sz > 16 {
		return 0, 0
	}
	if jk == .Struct || jk == .Array || jk == .Union || jk == .Simd || jk == .Matrix || jk == .Complex64 || jk == .Complex128 || jk == .Quaternion64 || jk == .Quaternion128 || jk == .Quaternion256 || jk == .Soa {
		all_float :: proc(tt2: ^types.Table, t2: types.ID, depth2: int) -> bool {
			if depth2 > 16 { return false }
			b2 := t2
			for types.is_distinct(tt2, b2) { b2 = types.elem_of(tt2, b2) }
			k2 := types.kind_of(tt2, b2)
			if k2 == .F16 || k2 == .F32 || k2 == .F64 { return true }
			if k2 == .Complex64 || k2 == .Complex128 || k2 == .Quaternion64 || k2 == .Quaternion128 || k2 == .Quaternion256 { return true }
			if k2 == .Struct {
				for f2 in types.struct_data(tt2, b2).fields {
					if !all_float(tt2, f2.type, depth2 + 1) { return false }
				}
				return true
			}
			if k2 == .Array || k2 == .Simd {
				return all_float(tt2, types.elem_of(tt2, b2), depth2 + 1)
			}
			return false
		}
		nw := (sz + 7) / 8
		if all_float(tt, tid, 0) {
			return 0, nw
		}
		return nw, 0
	}
	return 1, 0
}

va_fixed_reg_counts :: proc(c: ^Checker) -> (gp: int, fp: int) {
	if c.procedure == nil { return 0, 0 }
	fixed_end := c.procedure.param_count
	if c.procedure.variadic_index >= 0 {
		fixed_end = c.procedure.variadic_index
	}
	if fixed_end > len(c.procedure.locals) { fixed_end = len(c.procedure.locals) }
	for i in 0 ..< fixed_end {
		g2, f2 := va_param_reg_counts(c, c.procedure.locals[i].type)
		gp += g2
		fp += f2
	}
	return gp, fp
}

@(private)
ensure_stub_proc :: proc(c: ^Checker, name: string) -> int {
	if existing := find_proc(c.program, name); existing >= 0 {
		return existing
	}
	tt_s := &c.program.types
	switch name {
	case "__builtin$x86_cpuid":
		make_stub_proc(c.program, tt_s, name, []types.ID{types.U32, types.U32}, []types.ID{types.U32, types.U32, types.U32, types.U32}, -1, types.INVALID)
	case "__builtin$x86_xgetbv":
		make_stub_proc(c.program, tt_s, name, []types.ID{types.U32}, []types.ID{types.U32, types.U32}, -1, types.INVALID)
	case "__builtin$read_cycle_counter":
		make_stub_proc(c.program, tt_s, name, []types.ID{}, []types.ID{types.I64}, -1, types.INVALID)
	case "__builtin$valgrind_client_request":
		make_stub_proc(c.program, tt_s, name, []types.ID{types.U64, types.U64}, []types.ID{types.U64}, 1, types.U64)
	case "__builtin$c_va_start":
		make_stub_proc(c.program, tt_s, name, []types.ID{types.RAWPTR, types.add_slice(tt_s, types.ANY)}, []types.ID{}, -1, types.INVALID)
	case "__builtin$c_va_end":
		make_stub_proc(c.program, tt_s, name, []types.ID{types.RAWPTR}, []types.ID{}, -1, types.INVALID)
	case "__builtin$c_va_copy":
		make_stub_proc(c.program, tt_s, name, []types.ID{types.RAWPTR, types.RAWPTR}, []types.ID{}, -1, types.INVALID)
	case "__builtin$c_va_arg":
		make_stub_proc(c.program, tt_s, name, []types.ID{types.RAWPTR}, []types.ID{types.INT}, -1, types.INVALID)
	case:
		return -1
	}
	idx_s := len(c.program.procs) - 1
	if c.procedure_index >= 0 && c.procedure_index < len(c.program.procs) {
		c.procedure = &c.program.procs[c.procedure_index]
	}
	return idx_s
}

@(private)
Ast_Reach_Entry :: struct {
	// Linked-list heads into proc_next / template_next / group_next /
	// group_base_next; -1 when the name has no entry of that kind. One map
	// lookup covers all four kinds instead of four separate hashes.
	proc_head:       int,
	template_head:   int,
	group_head:      int,
	group_base_head: int,
	has_dollar:      bool,
}

@(private)
Ast_Reach :: struct {
	file:          ^ast.File,
	is_template:   []bool,
	needed:        []bool,
	heads:         map[string]Ast_Reach_Entry,
	proc_next:     []int,
	template_next: []int,
	group_next:    []int,
	group_base_next: []int,
	plain_bloom:   [1024]u64,
	// Suffix -> full name for every name that exists under runtime_prefix.
	// The runtime-prefix retry path is by far the most common mark, and almost
	// every retry misses; this map both rejects misses cheaply (short key) and
	// hands back the full name on a hit without rebuilding it.
	prefix_names:  map[string]string,
	runtime_prefix: string,
	work:          [dynamic]int,
}

@(private)
ast_reach_bloom_slot :: proc(name: string) -> u32 #no_bounds_check {
	n := len(name)
	h := u32(n) * 7 + u32(name[0]) * 31
	if n > 1 {
		h += u32(name[n - 1]) * 13
	}
	return h
}

@(private)
ast_reach_add_plain_bloom :: proc(r: ^Ast_Reach, name: string) {
	if len(name) == 0 || (len(name) > 5 && name[0] == '_' && name[1] == '_' && name[2] == 'p') {
		return
	}
	slot := ast_reach_bloom_slot(name) & 65535
	r.plain_bloom[slot >> 6] |= u64(1) << uint(slot & 63)
}

@(private)
ast_reach_plain_maybe :: proc(r: ^Ast_Reach, name: string) -> bool #no_bounds_check {
	if len(name) == 0 {
		return false
	}
	slot := ast_reach_bloom_slot(name) & 65535
	return (r.plain_bloom[slot >> 6] & (u64(1) << uint(slot & 63))) != 0
}

@(private)
ast_reach_add_prefix_name :: proc(r: ^Ast_Reach, full: string) {
	suffix := full[len(r.runtime_prefix):]
	if _, exists := r.prefix_names[suffix]; !exists {
		r.prefix_names[suffix] = full
	}
}

// Marks runtime_prefix+suffix if such a name exists.
@(private)
ast_reach_mark_prefixed :: proc(r: ^Ast_Reach, suffix: string) {
	if full, ok := r.prefix_names[suffix]; ok {
		ast_reach_mark_name(r, full)
	}
}

@(private)
ast_reach_mark_name :: proc(r: ^Ast_Reach, name: string) {
	if len(name) < 1 {
		return
	}
	if len(name) <= 5 || name[0] != '_' || name[1] != '_' {
		if !ast_reach_plain_maybe(r, name) {
			return
		}
	}
	if is_builtin_name(name) && r.runtime_prefix != "" {
		ast_reach_mark_prefixed(r, call_base_name(name))
	}
	e, found := r.heads[name]
	hd := false
	if found {
		hd = e.has_dollar
	} else if r.runtime_prefix != "" {
		hd = has_dollar_name(name)
	}
	if found {
		if e.group_head >= 0 {
			for idx := e.group_head; idx >= 0; idx = r.group_next[idx] {
				for member in r.file.proc_groups[idx].members {
					ast_reach_mark_name(r, member)
				}
			}
		}
		if !hd && e.group_base_head >= 0 {
			for idx := e.group_base_head; idx >= 0; idx = r.group_base_next[idx] {
				for member in r.file.proc_groups[idx].members {
					ast_reach_mark_name(r, member)
				}
			}
		}
		if e.proc_head >= 0 {
			for idx := e.proc_head; idx >= 0; idx = r.proc_next[idx] {
				if !r.needed[idx] {
					r.needed[idx] = true
					append(&r.work, idx)
				}
			}
		}
		if e.template_head >= 0 {
			for idx := e.template_head; idx >= 0; idx = r.template_next[idx] {
				if !r.needed[idx] {
					r.needed[idx] = true
					append(&r.work, idx)
				}
			}
		}
	}
	if !hd && r.runtime_prefix != "" {
		if !found || (e.proc_head < 0 && e.template_head < 0 && e.group_head < 0) {
			ast_reach_mark_prefixed(r, name)
		}
	}
}

@(private)
ast_reach_expr :: proc(r: ^Ast_Reach, e: ^ast.Expr) {
	if e == nil {
		return
	}
	#partial switch e.kind {
	case .Ident:
		name := e.name
		if len(name) >= 1 {
			if is_builtin_name(name) || (len(name) > 5 && name[0] == '_' && name[1] == '_' && name[2] == 'p') || ast_reach_plain_maybe(r, name) {
				ast_reach_mark_name(r, name)
			}
		}
		return
	case .Int_Literal, .Float_Literal, .Char_Literal, .Bool_Literal, .Nil_Literal, .String_Literal, .Caller_Location:
		return
	case .Call:
		name := e.name
		if len(name) >= 1 {
			if is_builtin_name(name) || (len(name) > 5 && name[0] == '_' && name[1] == '_' && name[2] == 'p') || ast_reach_plain_maybe(r, name) {
				ast_reach_mark_name(r, name)
			}
		}
	case:
	}
	// Guard the common nil children here: most nodes have only one or two
	// non-nil operands, so this avoids 3-4 calls per visited node.
	if e.left != nil { ast_reach_expr(r, e.left) }
	if e.right != nil { ast_reach_expr(r, e.right) }
	if e.low != nil { ast_reach_expr(r, e.low) }
	if e.high != nil { ast_reach_expr(r, e.high) }
	for a in e.args {
		ast_reach_expr(r, a)
	}
	for ke in e.key_exprs {
		ast_reach_expr(r, ke)
	}
	if e.type_expr != nil && e.type_expr.array_len_expr != nil {
		ast_reach_expr(r, e.type_expr.array_len_expr)
	}
}

@(private)
ast_reach_stmt :: proc(r: ^Ast_Reach, st: ^ast.Stmt) {
	if st == nil {
		return
	}
	if st.lhs != nil { ast_reach_expr(r, st.lhs) }
	for le in st.lhs_list {
		ast_reach_expr(r, le)
	}
	if st.expr != nil { ast_reach_expr(r, st.expr) }
	for ee in st.exprs {
		ast_reach_expr(r, ee)
	}
	if st.cond != nil { ast_reach_expr(r, st.cond) }
	if st.init != nil { ast_reach_stmt(r, st.init) }
	if st.post != nil { ast_reach_stmt(r, st.post) }
	for ch in st.body {
		ast_reach_stmt(r, ch)
	}
	for ch in st.else_body {
		ast_reach_stmt(r, ch)
	}
	for &c in st.cases {
		for v in c.values {
			ast_reach_expr(r, v)
		}
		for ch in c.body {
			ast_reach_stmt(r, ch)
		}
	}
}

@(private)
compute_ast_reachable :: proc(file: ^ast.File, is_template: []bool, prune_validated: map[string]bool = nil) -> []bool {
	n := len(file.procs)
	r := Ast_Reach{
		file = file,
		is_template = is_template,
		needed = make([]bool, n),
		heads = make(map[string]Ast_Reach_Entry, n + len(file.proc_groups)),
		proc_next = make([]int, n),
		template_next = make([]int, n),
		group_next = make([]int, len(file.proc_groups)),
		group_base_next = make([]int, len(file.proc_groups)),
	}
	defer delete(r.work)
	defer delete(r.heads)
	defer delete(r.prefix_names)
	defer delete(r.proc_next)
	defer delete(r.template_next)
	defer delete(r.group_next)
	defer delete(r.group_base_next)
	for i in 0 ..< n {
		r.proc_next[i] = -1
		r.template_next[i] = -1
		apd := &file.procs[i]
		e, exists := r.heads[apd.name]
		if !exists {
			e = Ast_Reach_Entry{proc_head = -1, template_head = -1, group_head = -1, group_base_head = -1}
		}
		e.has_dollar = has_dollar_name(apd.name)
		if is_template[i] {
			r.template_next[i] = e.template_head
			e.template_head = i
		} else {
			r.proc_next[i] = e.proc_head
			e.proc_head = i
		}
		r.heads[apd.name] = e
		ast_reach_add_plain_bloom(&r, apd.name)
		if has_dollar_name(apd.name) {
			ast_reach_add_plain_bloom(&r, call_base_name(apd.name))
		}
	}
	for &p_rp in file.procs {
		if call_base_name(p_rp.name) == "mem_free_all" {
			for ci_rp := len(p_rp.name) - 1; ci_rp >= 0; ci_rp -= 1 {
				if p_rp.name[ci_rp] == '$' {
					r.runtime_prefix = p_rp.name[:ci_rp + 1]
					break
				}
			}
			if r.runtime_prefix != "" {
				break
			}
		}
	}
	for i in 0 ..< len(file.proc_groups) {
		r.group_next[i] = -1
		r.group_base_next[i] = -1
		name := file.proc_groups[i].name
		e, exists := r.heads[name]
		if !exists {
			e = Ast_Reach_Entry{proc_head = -1, template_head = -1, group_head = -1, group_base_head = -1}
		}
		r.group_next[i] = e.group_head
		e.group_head = i
		r.heads[name] = e
		ast_reach_add_plain_bloom(&r, name)
		base_g := call_base_name(name)
		ast_reach_add_plain_bloom(&r, base_g)
		eb, exists_b := r.heads[base_g]
		if !exists_b {
			eb = Ast_Reach_Entry{proc_head = -1, template_head = -1, group_head = -1, group_base_head = -1}
		}
		r.group_base_next[i] = eb.group_base_head
		eb.group_base_head = i
		r.heads[base_g] = eb
	}
	if r.runtime_prefix != "" {
		// The prefix retry only succeeds for suffix names that actually exist
		// under runtime_prefix; bloom those so misses cost one cheap hash.
		rp := r.runtime_prefix
		for &p_pb in file.procs {
			if len(p_pb.name) > len(rp) && p_pb.name[:len(rp)] == rp {
				ast_reach_add_prefix_name(&r, p_pb.name)
			}
		}
		for &g_pb in file.proc_groups {
			if len(g_pb.name) > len(rp) && g_pb.name[:len(rp)] == rp {
				ast_reach_add_prefix_name(&r, g_pb.name)
			}
		}
		map_roots := [?]string{
			"__dynamic_map_get",
			"__dynamic_map_set_without_hash",
			"map_lookup_dynamic",
			"map_erase_dynamic",
			"map_clear_dynamic",
			"map_reserve_dynamic",
		}
		for mr in map_roots {
			ast_reach_mark_prefixed(&r, mr)
		}
	}
	for i in 0 ..< n {
		apd := &file.procs[i]
		seed_ctx := false
		if !is_template[i] {
			if len(apd.name) >= 16 && apd.name[len(apd.name) - 16:] == "$default_context" {
				seed_ctx = true
			} else if apd.name == "default_context" {
				seed_ctx = true
			}
		}
		if !is_template[i] && (apd.name == "main" || apd.is_init || apd.is_fini || seed_ctx) {
			if !r.needed[i] {
				r.needed[i] = true
				append(&r.work, i)
			}
		}
	}
	for &cd in file.consts {
		ast_reach_expr(&r, cd.expr)
		ast_reach_expr(&r, cd.when_cond)
	}
	for &gd in file.globals {
		ast_reach_expr(&r, gd.expr)
	}
	for &ed in file.enums {
		for &ef in ed.fields {
			ast_reach_expr(&r, ef.value)
		}
	}
	for &sd in file.structs {
		for pd in sd.poly_defaults {
			ast_reach_expr(&r, pd)
		}
	}
	for len(r.work) > 0 {
		ai := r.work[len(r.work) - 1]
		resize(&r.work, len(r.work) - 1)
		apd := &file.procs[ai]
		if apd.is_foreign {
			continue
		}
		if apd.deferred_kind != .None && apd.deferred_name != "" {
			ast_reach_mark_name(&r, apd.deferred_name)
		}
		for &param in apd.params {
			ast_reach_expr(&r, param.default_expr)
		}
		if prune_validated != nil && apd.is_stdlib && apd.deferred_kind == .None && prune_validated[apd.name] {
			continue
		}
		for st in apd.body {
			ast_reach_stmt(&r, st)
		}
	}
	return r.needed
}

Session :: struct {
	program: checked.Program,
	file: ^ast.File,
	const_env: Const_Env,
	enum_infos: [dynamic]Enum_Info,
	templates: [dynamic]Generic_Template,
	instantiations: [dynamic]Instantiation,
	proc_groups: [dynamic]Proc_Group_Info,
	proc_index_of_apd: []int,
	reachable_only: bool,
}

check :: proc(file: ^ast.File, diags: ^diag.List, reachable_only: bool = false, show_timings: bool = false, skip_imported_bodies: bool = false, validated_stdlib: map[string]bool = nil, checked_stdlib_out: ^[dynamic]string = nil) -> (program: checked.Program, ok: bool) {
	return check_impl(file, diags, reachable_only, show_timings, nil, skip_imported_bodies, validated_stdlib, checked_stdlib_out)
}

check_with_session :: proc(file: ^ast.File, diags: ^diag.List, reachable_only: bool, show_timings: bool, session: ^Session) -> (program: checked.Program, ok: bool) {
	return check_impl(file, diags, reachable_only, show_timings, session, false, nil, nil)
}

@(private)

check_impl :: proc(file: ^ast.File, diags: ^diag.List, reachable_only: bool = false, show_timings: bool = false, session_out: ^Session = nil, skip_imported_bodies: bool = false, validated_stdlib: map[string]bool = nil, checked_stdlib_out: ^[dynamic]string = nil) -> (program: checked.Program, ok: bool) {
	if file.package_name != "main" {
		diag.add(diags, file.package_pos, "only 'package main' is supported for now")
		return {}, false
	}

	types.table_init(&program.types)
	t_sem0 := time.tick_now()
	t_sp := time.tick_now()
	sp :: proc(label: string, prev: ^time.Tick, enabled: bool) {
		now := time.tick_now()
		if enabled {
			fmt.eprintfln("timings:   sema %s %.1f ms", label, time.duration_milliseconds(time.tick_diff(prev^, now)))
		}
		prev^ = now
	}
	when_env: Const_Env
	when_env.diags = diags
	when_env.tt = &program.types
	when_env.entries = make([dynamic]Const_Entry, 0, len(file.consts))
	defer delete(when_env.entries)
	for &cd2 in file.consts {
		append(&when_env.entries, Const_Entry{decl = &cd2, state = .Unresolved})
	}
	for &fl in file.foreign_libs {
		bytes := make([]u8, len(fl.spec))
		copy(bytes, fl.spec)
		append(&program.foreign_lib_specs, string(bytes))
	}
	valid := true

	// Top-level names are unique across procedures, constants, and globals.
	// Presize: the map holds one entry per top-level declaration, and growth
	// rehashes every long mangled name.
	names := make(map[string]bool, len(file.procs) + len(file.consts) + len(file.globals) + len(file.structs) + len(file.enums) + len(file.distincts) + len(file.proc_types) + len(file.bit_sets) + len(file.simd_types) + len(file.unions))
	defer delete(names)
	main_count := 0
	for &apd in file.procs {
		if apd.name == "main" {
			main_count += 1
			if main_count > 1 {
				diag.add(diags, apd.name_pos, "duplicate top-level name 'main'")
				valid = false
			}
		}
		if _, seen_proc_name := names[apd.name]; !seen_proc_name {
			names[apd.name] = true
		}
	}
	for &cd in file.consts {
		if cd.when_cond != nil {
			// When-guarded consts may share a name across branches; the
			// active one is selected at const resolution.
			names[cd.name] = true
			continue
		}
		if !register_top_name(&names, cd.name, cd.name_pos, diags) {
			valid = false
		}
	}
	for &gd in file.globals {
		if !register_top_name(&names, gd.name, gd.name_pos, diags) {
			valid = false
		}
	}
	for &sd in file.structs {
		if !register_top_name(&names, sd.name, sd.name_pos, diags) {
			valid = false
		}
	}
	for &ed in file.enums {
		if !register_top_name(&names, ed.name, ed.name_pos, diags) {
			valid = false
		}
	}
	for &dd in file.distincts {
		if !register_top_name(&names, dd.name, dd.name_pos, diags) {
			valid = false
		}
	}
	for &ptd in file.proc_types {
		if !register_top_name(&names, ptd.name, ptd.name_pos, diags) {
			valid = false
		}
	}
	for &bd in file.bit_sets {
		if !register_top_name(&names, bd.name, bd.name_pos, diags) {
			valid = false
		}
	}
	for &sd in file.simd_types {
		if !register_top_name(&names, sd.name, sd.name_pos, diags) {
			valid = false
		}
	}
	for &ud in file.unions {
		if !register_top_name(&names, ud.name, ud.name_pos, diags) {
			valid = false
		}
	}
	if !valid {
		checked.destroy_program(&program)
		return {}, false
	}

		if file.missing_member_nodes != nil {
		for mmp in file.missing_member_nodes { append(&program.types.missing_member_positions, mmp) }
	}
	sp("names", &t_sp, show_timings)
	program.types.array_len_consts = make(map[string]int)
	eval_array_len_consts(file, &program.types)

	sp("array_lengths", &t_sp, show_timings)
	struct_ids := make([]types.ID, len(file.structs))
	defer delete(struct_ids)
	struct_states := make([]Struct_Layout_State, len(file.structs))
	defer delete(struct_states)
	for &sd, i in file.structs {
		{
			scl_suffix := "$Source_Code_Location"
			is_scl := sd.name == "Source_Code_Location"
			if !is_scl && len(sd.name) > len(scl_suffix) && sd.name[len(sd.name) - len(scl_suffix):] == scl_suffix {
				is_scl = true
			}
			if is_scl {
				struct_ids[i] = types.CALLER_LOCATION
				continue
			}
		}
		if len(sd.poly_names) > 0 {
			struct_ids[i] = types.INVALID
			gfields := make([]types.Generic_Field, len(sd.fields))
			for f, fi in sd.fields {
				gfields[fi] = types.Generic_Field{name = f.name, type_expr = f.type_expr, is_using = f.is_using, is_subtype = f.is_subtype, tag = f.tag}
			}
			append(&program.types.generic_structs, types.Generic_Struct_Info{name = sd.name, is_raw_union = sd.is_raw_union, is_packed = sd.is_packed, align_val = eval_align_expr(&when_env, sd.align_expr), poly_names = sd.poly_names, poly_defaults = sd.poly_defaults, poly_constraints = sd.poly_constraints, fields = gfields})
			continue
		}
		struct_ids[i] = types.add_struct_placeholder(&program.types, sd.name)
	}
	union_ids := make([]types.ID, len(file.unions))
	defer delete(union_ids)
	union_states := make([]Struct_Layout_State, len(file.unions))
	defer delete(union_states)
	for &ud, i in file.unions {
		if len(ud.poly_names) > 0 {
			union_ids[i] = types.INVALID
			append(&program.types.generic_unions, types.Generic_Union_Info{name = ud.name, poly_names = ud.poly_names, no_nil = ud.no_nil, shared_nil = ud.shared_nil, variants = ud.variants})
			continue
		}
		union_ids[i] = types.add_union_placeholder(&program.types, ud.name)
	}
	sp("placeholders", &t_sp, show_timings)
	alias_candidates := make([dynamic]int, 0, 64)
	for &cd_ac, ci_ac in file.consts {
		// Nested declarations inside generic procedures are resolved per
		// instantiation (with the enclosing polymorphic substitutions), not
		// during top-level declaration collection.
		if cd_ac.is_poly_nested {
			continue
		}
		if const_may_be_type_alias(cd_ac.expr) || is_generic_template_call(&program.types, cd_ac.expr) {
			append(&alias_candidates, ci_ac)
		}
	}
	defer delete(alias_candidates)
	alias_tried_at := make([]int, len(alias_candidates))
	defer delete(alias_tried_at)
	for at_i in 0 ..< len(alias_tried_at) {
		alias_tried_at[at_i] = -1
	}
	enum_ids := make([]types.ID, len(file.enums))
	defer delete(enum_ids)
	{
		enum_done := make([]bool, len(file.enums))
		defer delete(enum_done)
		distinct_done := make([]bool, len(file.distincts))
		defer delete(distinct_done)
		bs_done := make([]bool, len(file.bit_sets))
		defer delete(bs_done)
		simd_done := make([]bool, len(file.simd_types))
		defer delete(simd_done)
		pt_done := make([]bool, len(file.proc_types))
		defer delete(pt_done)
		total_pending := len(file.enums) + len(file.distincts) + len(file.bit_sets) + len(file.simd_types) + len(file.proc_types)
	for pass in 0 ..< total_pending + 1 {
			progress := false
			{
				alias_pending := true
				for apass in 0 ..< len(file.consts) + 1 {
					if !alias_pending {
						break
					}
					alias_pending = false
					for ci_ac2, cand_pos in alias_candidates {
						cd := &file.consts[ci_ac2]
						if _, already := types.lookup_alias(&program.types, cd.name); already {
							continue
						}
						cur_infos := len(program.types.infos)
						if alias_tried_at[cand_pos] == cur_infos {
							continue
						}
						alias_tried_at[cand_pos] = cur_infos
						scratch: diag.List
						tid, tid_ok := const_decl_type_id(&program.types, cd, &scratch, &when_env)
						diag.destroy(&scratch)
						if tid_ok && tid != types.INVALID && tid != types.VOID {
types.add_alias(&program.types, cd.name, tid)
							alias_pending = true
							progress = true
							for ti_ri in 0 ..< len(alias_tried_at) {
								alias_tried_at[ti_ri] = -1
							}
						}
					}
				}
			}
			if program.types.enum_key_arena == nil {
				arena_total := 1024
				for &ed_pre in file.enums {
					for &ef_pre in ed_pre.fields {
						arena_total += len(ed_pre.name) + 1 + len(ef_pre.name)
					}
				}
				program.types.enum_key_arena = make([]u8, arena_total * 2 + 4096)
			}
			for &ed, i in file.enums {
				if enum_done[i] {
					continue
				}
				underlying := types.ID(types.INT)
				ok_all := true
				if ed.underlying != nil {
					scratch: diag.List
					ut, ut_ok := resolve_type_expr(&program.types, ed.underlying, &scratch, "enum underlying type")
					diag.destroy(&scratch)
					if !ut_ok || !types.is_integer(&program.types, ut) {
						ok_all = false
					} else {
						underlying = ut
					}
				}
				if ok_all {
					enum_ids[i] = types.add_enum(&program.types, ed.name, underlying)
					types.info_of(&program.types, enum_ids[i]).array_len = len(ed.fields)
					enum_done[i] = true
					progress = true
					if program.types.enum_member_values == nil {
						program.types.enum_member_values = make(map[string]u64)
					}
					{
						next_val_reg: i64 = 0
						prev_names_reg := make([dynamic]string, 0, len(ed.fields))
						prev_vals_reg := make([dynamic]i64, 0, len(ed.fields))
						defer delete(prev_names_reg)
						defer delete(prev_vals_reg)
						min_ev: i64 = 0
						max_ev: i64 = 0
						have_ev := false
						for &ef_reg in ed.fields {
							val_reg: i64 = next_val_reg
							if ef_reg.value != nil {
								if ef_reg.value.kind == .Ident || ef_reg.value.kind == .Implicit_Selector {
									for pn_reg, pi_reg in prev_names_reg {
										if pn_reg == ef_reg.value.name {
											val_reg = prev_vals_reg[pi_reg]
											break
										}
									}
								} else if ef_reg.value.kind == .Int_Literal {
								val_reg = i64(ef_reg.value.int_value)
							} else if ef_reg.value.kind == .Char_Literal {
								val_reg = i64(ef_reg.value.int_value)
							} else if ef_reg.value.kind == .Unary && ef_reg.value.unary_op == .Neg && ef_reg.value.left != nil && ef_reg.value.left.kind == .Int_Literal {
								val_reg = -i64(ef_reg.value.left.int_value)
							} else {
									scratch_reg: diag.List
									env_reg := Const_Env{tt = &program.types, diags = &scratch_reg}
									cv_reg, cv_reg_ok := const_eval_expr(&env_reg, ef_reg.value, false)
									diag.destroy(&scratch_reg)
									if cv_reg_ok {
										val_reg = i64(cv_reg.int_value)
									}
								}
							}
							if !have_ev || val_reg < min_ev { min_ev = val_reg }
							if !have_ev || val_reg > max_ev { max_ev = val_reg }
							have_ev = true
							append(&prev_names_reg, ef_reg.name)
							append(&prev_vals_reg, val_reg)
							program.types.enum_member_values[enum_member_key(&program.types, ed.name, ef_reg.name)] = u64(val_reg)
							next_val_reg = val_reg + 1
						}
						if have_ev {
							info_ev := types.info_of(&program.types, enum_ids[i])
							info_ev.enum_min_value = min_ev
							info_ev.enum_max_value = max_ev
							span_ev := max_ev - min_ev + 1
							if span_ev < 1 { span_ev = 1 }
							info_ev.array_len = int(span_ev)
						}
					}
				}
			}
			for &dd, i in file.distincts {
				if distinct_done[i] {
					continue
				}
				scratch: diag.List
				ut, ut_ok := resolve_type_expr(&program.types, dd.underlying, &scratch, "distinct underlying type")
				diag.destroy(&scratch)
				if ut_ok && ut != types.VOID && ut != types.INVALID {
					types.add_distinct(&program.types, dd.name, ut)
					distinct_done[i] = true
					progress = true
				} else if !is_nested_decl_name(dd.name) && type_expr_has_polymorphic(dd.underlying) {
					types.add_distinct(&program.types, dd.name, types.INT)
					distinct_done[i] = true
					progress = true
				}
			}
			for &ptd, i in file.proc_types {
				if pt_done[i] {
					continue
				}
				scratch: diag.List
				pt, pt_ok := resolve_type_expr(&program.types, ptd.type_expr, &scratch, "procedure type")
				diag.destroy(&scratch)
				if pt_ok && pt != types.INVALID && types.kind_of(&program.types, pt) == .Procedure {
					types.add_named_proc_type(&program.types, ptd.name, pt)
					pt_done[i] = true
					progress = true
				}
			}
			for &bd, i in file.bit_sets {
				if bs_done[i] {
					continue
				}
				scratch: diag.List
				bt, bt_ok := resolve_type_expr(&program.types, bd.type_expr, &scratch, "bit_set type")
				diag.destroy(&scratch)
				if bt_ok && bt != types.INVALID && types.kind_of(&program.types, bt) == .Bit_Set {
					binfo := types.info_of(&program.types, bt)
					types.add_named_bit_set(&program.types, bd.name, binfo.elem, binfo.array_len, binfo.bitset_lower, binfo.bitset_upper, true, binfo.key_elem)
					bs_done[i] = true
					progress = true
				}
			}
			for &sd, i in file.simd_types {
				if simd_done[i] {
					continue
				}
				eff_sd, eff_ok := simd_effective_type_expr(&sd, &when_env)
				if !eff_ok {
					continue
				}
				scratch: diag.List
				st, st_ok := resolve_type_expr(&program.types, eff_sd, &scratch, "simd type")
				diag.destroy(&scratch)
				if st_ok && st != types.INVALID && types.kind_of(&program.types, st) == .Simd {
					sinfo := types.info_of(&program.types, st)
					types.add_named_simd(&program.types, sd.name, sinfo.elem, sinfo.array_len)
					simd_done[i] = true
					progress = true
				}
			}
			if !progress {
				break
			}
		}
		for &ed, i in file.enums {
			if !enum_done[i] {
				underlying := types.ID(types.INT)
				if ed.underlying != nil {
					ut, ut_ok := resolve_type_expr(&program.types, ed.underlying, diags, "enum underlying type")
					if !ut_ok {
						valid = false
						ut = types.INT
					}
					if !types.is_integer(&program.types, ut) {
						diag.add(diags, ed.underlying.pos, "enum underlying type must be an integer, got %s", type_name(&program.types, ut))
						valid = false
						ut = types.INT
					}
					underlying = ut
				}
				enum_ids[i] = types.add_enum(&program.types, ed.name, underlying)
				types.info_of(&program.types, enum_ids[i]).array_len = len(ed.fields)
			}
		}
		for &dd, i in file.distincts {
			if !distinct_done[i] && type_expr_has_polymorphic(dd.underlying) {
				if is_nested_decl_name(dd.name) {
					continue
				}
				types.add_distinct(&program.types, dd.name, types.INT)
				continue
			}
			if !distinct_done[i] {
				if is_nested_decl_name(dd.name) && type_expr_has_unresolved_named(&program.types, dd.underlying) {
					continue
				}
				ut, ut_ok := resolve_type_expr(&program.types, dd.underlying, diags, "distinct underlying type")
				if !ut_ok || ut == types.VOID || ut == types.INVALID {
					valid = false
					continue
				}
				types.add_distinct(&program.types, dd.name, ut)
			}
		}
		for &ptd, i in file.proc_types {
			if !pt_done[i] && (type_expr_has_polymorphic(ptd.type_expr) || type_expr_has_unresolved_named(&program.types, ptd.type_expr)) {
				continue
			}
			if !pt_done[i] {
				pt, pt_ok := resolve_type_expr(&program.types, ptd.type_expr, diags, "procedure type")
				if !pt_ok || pt == types.INVALID || types.kind_of(&program.types, pt) != .Procedure {
					valid = false
					continue
				}
				types.add_named_proc_type(&program.types, ptd.name, pt)
			}
		}
		for &bd, i in file.bit_sets {
			if !bs_done[i] && (type_expr_has_polymorphic(bd.type_expr) || type_expr_has_unresolved_named(&program.types, bd.type_expr)) {
				continue
			}
			if !bs_done[i] {
				// Nested bit_set declarations inside generic procedures may
				// name a polymorphic underlying type that is only bound per
				// instantiation; they are resolved in instantiate_template.
				if is_nested_decl_name(bd.name) && bd.type_expr != nil && bd.type_expr.bitset_underlying != "" {
					under_unresolved := true
					if _, ok := types.lookup_subst(&program.types, bd.type_expr.bitset_underlying); ok {
						under_unresolved = false
					} else if _, ok2 := type_id_from_name(&program.types, bd.type_expr.bitset_underlying); ok2 {
						under_unresolved = false
					}
					if under_unresolved {
						continue
					}
				}
				bt, bt_ok := resolve_type_expr(&program.types, bd.type_expr, diags, "bit_set type")
				if !bt_ok || bt == types.INVALID || types.kind_of(&program.types, bt) != .Bit_Set {
					valid = false
					continue
				}
				binfo := types.info_of(&program.types, bt)
				types.add_named_bit_set(&program.types, bd.name, binfo.elem, binfo.array_len, binfo.bitset_lower, binfo.bitset_upper, true, binfo.key_elem)
			}
		}
		for &sd, i in file.simd_types {
			if !simd_done[i] && (type_expr_has_polymorphic(sd.type_expr) || type_expr_has_unresolved_named(&program.types, sd.type_expr)) {
				continue
			}
			if !simd_done[i] {
				eff_sd, eff_ok := simd_effective_type_expr(&sd, &when_env)
				if !eff_ok {
					valid = false
					continue
				}
				st, st_ok := resolve_type_expr(&program.types, eff_sd, diags, "simd type")
				if !st_ok || st == types.INVALID || types.kind_of(&program.types, st) != .Simd {
					valid = false
					continue
				}
				sinfo := types.info_of(&program.types, st)
				types.add_named_simd(&program.types, sd.name, sinfo.elem, sinfo.array_len)
			}
		}
	}
	{
	sp("decls", &t_sp, show_timings)
		len_progress := true
		for len_pass in 0 ..< len(file.consts) + 1 {
			if !len_progress {
				break
			}
			len_progress = false
			for &cd in file.consts {
				if _, exists := program.types.array_len_consts[cd.name]; !exists {
					if v, vok := eval_array_len_expr2(&program.types, cd.expr, &program.types.array_len_consts); vok {
						program.types.array_len_consts[cd.name] = v
						for ci := len(cd.name) - 1; ci >= 0; ci -= 1 {
							if cd.name[ci] == '$' {
								program.types.array_len_consts[cd.name[ci + 1:]] = v
								break
							}
						}
						len_progress = true
					}
				}
			}
		}
	}
	{
		pending := true
		for pass in 0 ..< len(file.consts) + 1 {
			if !pending {
				break
			}
			pending = false
			for &cd2 in file.consts {
				if cd2.is_poly_nested {
					continue
				}
				if _, exists2 := program.types.array_len_consts[cd2.name]; !exists2 {
					if v2, vok2 := eval_array_len_expr2(&program.types, cd2.expr, &program.types.array_len_consts); vok2 {
						program.types.array_len_consts[cd2.name] = v2
						for ci2 := len(cd2.name) - 1; ci2 >= 0; ci2 -= 1 {
							if cd2.name[ci2] == '$' {
								program.types.array_len_consts[cd2.name[ci2 + 1:]] = v2
								break
							}
						}
						pending = true
					}
				}
			}
			for ci_ac2 in alias_candidates {
				cd := &file.consts[ci_ac2]
				if _, already := types.lookup_alias(&program.types, cd.name); already {
					continue
				}
				scratch: diag.List
				tid, tid_ok := const_decl_type_id(&program.types, cd, &scratch, &when_env)
				diag.destroy(&scratch)
				if tid_ok && tid != types.INVALID && tid != types.VOID {
					types.add_alias(&program.types, cd.name, tid)
					pending = true
				}
			}
		}
	}
	sp("array_lens", &t_sp, show_timings)
	layout_env := Struct_Layout_Env{
		const_env = &when_env,
		tt = &program.types,
		decls = file.structs,
		ids = struct_ids,
		state = struct_states,
		union_decls = file.unions,
		union_ids = union_ids,
		union_state = union_states,
		diags = diags,
	}
	eval_ran := false
	consts_len_after_eval := -1
	for {
		done_before := 0
		for i in 0 ..< len(file.structs) {
			if struct_states[i] == .Done { done_before += 1 }
		}
		for i in 0 ..< len(file.structs) {
			if struct_ids[i] == types.INVALID || struct_states[i] == .Done || struct_states[i] == .Deferred {
				continue
			}
			scratch_ls: diag.List
			trial_env := layout_env
			trial_env.diags = &scratch_ls
			ok_l := layout_struct(&trial_env, i)
			diag.destroy(&scratch_ls)
			if !ok_l || struct_states[i] != .Done {
				struct_states[i] = .Unresolved
			}
		}
		for i in 0 ..< len(file.unions) {
			if union_ids[i] == types.INVALID || union_states[i] == .Done {
				continue
			}
			scratch_lu: diag.List
			trial_env_u := layout_env
			trial_env_u.diags = &scratch_lu
			ok_lu := layout_union(&trial_env_u, i)
			diag.destroy(&scratch_lu)
			if !ok_lu || union_states[i] != .Done {
				union_states[i] = .Unresolved
			}
		}
		done_after := 0
		for i in 0 ..< len(file.structs) {
			if struct_states[i] == .Done { done_after += 1 }
		}
		if eval_ran && done_after == done_before && len(program.types.array_len_consts) == consts_len_after_eval {
			// Nothing the deterministic const evaluator could observe changed
			// since its last run, so re-running it cannot resolve anything new.
			break
		}
		consts_changed := eval_array_len_consts(file, &program.types)
		eval_ran = true
		consts_len_after_eval = len(program.types.array_len_consts)
		if !consts_changed && done_after == done_before {
			break
		}
	}
	layout_env.final_pass = true
	for i in 0 ..< len(file.structs) {
		if struct_ids[i] == types.INVALID || struct_states[i] == .Done {
			continue
		}
		struct_states[i] = .Unresolved
		if !layout_struct(&layout_env, i) {
			valid = false
		}
	}
	for i in 0 ..< len(file.unions) {
		if union_ids[i] == types.INVALID || union_states[i] == .Done {
			continue
		}
		union_states[i] = .Unresolved
		if !layout_union(&layout_env, i) {
			valid = false
		}
	}
	// Rebuild any SOA types synthesized while their element struct was incomplete.
	for soa_id_rb in 0 ..< len(program.types.infos) {
		if program.types.infos[soa_id_rb].kind == .Soa {
			soa_struct_rb := program.types.infos[soa_id_rb].struct_index
			if soa_struct_rb >= 0 && soa_struct_rb < len(program.types.structs) && !program.types.structs[soa_struct_rb].complete {
				types.soa_rebuild_fields(&program.types, types.ID(soa_id_rb))
			}
		}
	}
	// Second-chance array-length consts and aliases now that layouts exist
	// (size_of(Field) array lengths need populated struct layouts).
	{
		for &cd3 in file.consts {
			if _, exists3 := program.types.array_len_consts[cd3.name]; !exists3 {
				if v3, vok3 := eval_array_len_expr2(&program.types, cd3.expr, &program.types.array_len_consts); vok3 {
					program.types.array_len_consts[cd3.name] = v3
					for ci3 := len(cd3.name) - 1; ci3 >= 0; ci3 -= 1 {
						if cd3.name[ci3] == '$' {
							program.types.array_len_consts[cd3.name[ci3 + 1:]] = v3
							break
						}
					}
				}
			}
		}
		pending2 := true
		for pass2 in 0 ..< len(file.consts) + 1 {
			if !pending2 {
				break
			}
			pending2 = false
			for ci_ac2 in alias_candidates {
				cd := &file.consts[ci_ac2]
				if _, already2 := types.lookup_alias(&program.types, cd.name); already2 {
					continue
				}
				scratch2: diag.List
				tid2, tid2_ok := const_decl_type_id(&program.types, cd, &scratch2, &when_env)
				diag.destroy(&scratch2)
				if tid2_ok && tid2 != types.INVALID && tid2 != types.VOID {
					types.add_alias(&program.types, cd.name, tid2)
					pending2 = true
				}
			}
		}
	}
	if !valid {
		checked.destroy_program(&program)
		return {}, false
	}

	sp("layout", &t_sp, show_timings)
	generic_changed_sw := false
	// Generic structs instantiated while a field type was still
	// incomplete may have frozen provisional layouts; recompute them now
	// that all named structs are laid out.
	for gi_sw in 0 ..< len(program.types.generic_insts) {
		if !program.types.generic_insts[gi_sw].in_progress {
			continue
		}
		tmpl_sw: ^types.Generic_Struct_Info = nil
		for &g_sw in program.types.generic_structs {
			if g_sw.name == program.types.generic_insts[gi_sw].name || same_base_name(g_sw.name, program.types.generic_insts[gi_sw].name) {
				tmpl_sw = &g_sw
				break
			}
		}
		if tmpl_sw == nil {
			continue
		}
		saved_sn_sw := len(program.types.subst_names)
		saved_si_sw := len(program.types.subst_ids)
		saved_isn_sw := len(program.types.int_subst_names)
		saved_ist_sw := len(program.types.int_subst_types)
		saved_isv_sw := len(program.types.int_subst_values)
		inst_sw := &program.types.generic_insts[gi_sw]
		for n_sw, i_sw in tmpl_sw.poly_names {
			if i_sw < len(inst_sw.bounds) && inst_sw.bounds[i_sw] != types.INVALID {
				append(&program.types.subst_names, n_sw)
				append(&program.types.subst_ids, inst_sw.bounds[i_sw])
			} else if i_sw < len(inst_sw.int_bounds) {
				types.push_int_subst(&program.types, fmt.aprintf("$%s", n_sw), types.INT, inst_sw.int_bounds[i_sw])
			}
		}
		scratch_sw: diag.List
		old_sz_sw := types.size_of(&program.types, inst_sw.id)
		old_al_sw := types.align_of(&program.types, inst_sw.id)
		_, comp_sw := compute_generic_struct_layout(&program.types, tmpl_sw, inst_sw.id, &scratch_sw)
		if types.size_of(&program.types, inst_sw.id) != old_sz_sw || types.align_of(&program.types, inst_sw.id) != old_al_sw {
			generic_changed_sw = true
		}
		diag.destroy(&scratch_sw)
		resize(&program.types.subst_names, saved_sn_sw)
		resize(&program.types.subst_ids, saved_si_sw)
		resize(&program.types.int_subst_names, saved_isn_sw)
		resize(&program.types.int_subst_types, saved_ist_sw)
		resize(&program.types.int_subst_values, saved_isv_sw)
		program.types.generic_insts[gi_sw].in_progress = !comp_sw
	}
	// Generic unions may have been instantiated while a variant struct
	// was still incomplete (size 0); recompute their layout now that
	// all named structs are laid out.
	union_changed_lu := false
	for uid_lu in types.FIRST_DYNAMIC ..< len(program.types.infos) {
		if types.kind_of(&program.types, types.ID(uid_lu)) == .Union {
			ud_lu := types.union_data(&program.types, types.ID(uid_lu))
			max_sz_lu := 0
			max_al_lu := 1
			for var_lu in ud_lu.variants {
				if sz_lu := types.size_of(&program.types, var_lu); sz_lu > max_sz_lu { max_sz_lu = sz_lu }
				if al_lu := types.align_of(&program.types, var_lu); al_lu > max_al_lu { max_al_lu = al_lu }
			}
			if types.size_of(&program.types, types.ID(uid_lu)) == 1 && max_sz_lu > 0 {
				union_changed_lu = true
			}
			types.finalize_union_layout(&program.types, types.ID(uid_lu), max_sz_lu, max_al_lu, ud_lu.no_nil, ud_lu.shared_nil)
		}
	}
	if union_changed_lu || generic_changed_sw {
		// Structs containing such unions were laid out with the stale
		// size; recompute struct/union sizes from the types table
		// (field types are all resolved by now), iterating to a fixpoint.
		for pass_lu in 0 ..< 4 {
			for uid_lu3 in types.FIRST_DYNAMIC ..< len(program.types.infos) {
				kind_lu3 := types.kind_of(&program.types, types.ID(uid_lu3))
				if kind_lu3 == .Union {
					ud_lu3 := types.union_data(&program.types, types.ID(uid_lu3))
					max_sz3 := 0
					max_al3 := 1
					for var_lu3 in ud_lu3.variants {
						if sz3 := types.size_of(&program.types, var_lu3); sz3 > max_sz3 { max_sz3 = sz3 }
						if al3 := types.align_of(&program.types, var_lu3); al3 > max_al3 { max_al3 = al3 }
					}
					types.finalize_union_layout(&program.types, types.ID(uid_lu3), max_sz3, max_al3, ud_lu3.no_nil, ud_lu3.shared_nil)
				} else if kind_lu3 == .Struct {
					sd_lu3 := types.struct_data(&program.types, types.ID(uid_lu3))
					if !sd_lu3.complete { continue }
					off_lu3 := 0
					raw_lu3 := 0
					max_al_lu3 := 1
					for &fld_lu3 in sd_lu3.fields {
						fsz_lu3 := types.size_of(&program.types, fld_lu3.type)
						fal_lu3 := types.align_of(&program.types, fld_lu3.type)
						if fal_lu3 > max_al_lu3 { max_al_lu3 = fal_lu3 }
						if sd_lu3.is_raw_union {
							if fsz_lu3 > raw_lu3 { raw_lu3 = fsz_lu3 }
							fld_lu3.offset = 0
						} else if sd_lu3.is_packed {
							fld_lu3.offset = off_lu3
							off_lu3 += fsz_lu3
						} else {
							off_lu3 = align_up_int(off_lu3, fal_lu3)
							fld_lu3.offset = off_lu3
							off_lu3 += fsz_lu3
						}
					}
					sz_new_lu3 := raw_lu3 if sd_lu3.is_raw_union else off_lu3
					al_new_lu3 := max_al_lu3
					if sd_lu3.is_packed && !sd_lu3.is_raw_union {
						al_new_lu3 = 1
					} else {
						if sd_lu3.align_override > al_new_lu3 { al_new_lu3 = sd_lu3.align_override }
						sz_new_lu3 = align_up_int(sz_new_lu3, al_new_lu3)
					}
					sd_lu3.size = sz_new_lu3
					sd_lu3.align = al_new_lu3
					info_lu3 := types.info_of(&program.types, types.ID(uid_lu3))
					info_lu3.size = sz_new_lu3
					info_lu3.align = al_new_lu3
				}
			}
		}
	}
	// Procedure signatures and parameter slots.
	const_env: Const_Env
	const_env.diags = diags
	const_env.tt = &program.types
	const_env.ast_file = file
	defer delete(const_env.entries)
	defer if const_env.entry_index != nil { delete(const_env.entry_index) }
	defer {
		for &grp_ng2 in const_env.when_nested_groups {
			delete(grp_ng2.candidates)
		}
		delete(const_env.when_nested_groups)
	}
	defer {
		for _, idxs_en in const_env.entry_indices_by_name {
			delete(idxs_en)
		}
		delete(const_env.entry_indices_by_name)
	}
	defer {
		for bytes in const_env.owned_strings {
			delete(bytes)
		}
		delete(const_env.owned_strings)
	}
	const_env.entry_index = make(map[string]int, len(file.consts))
	const_env.entries = make([dynamic]Const_Entry, 0, len(file.consts))
	{
		by_name := make(map[string][dynamic]int, len(file.consts))
		defer delete(by_name)
		for &cd in file.consts {
			entry_idx := len(const_env.entries)
			if _, exists_ce := const_env.entry_index[cd.name]; !exists_ce {
				const_env.entry_index[cd.name] = entry_idx
			}
			list_bn := by_name[cd.name]
			append(&list_bn, entry_idx)
			by_name[cd.name] = list_bn
			if aid, a_ok := types.lookup_alias(&program.types, cd.name); a_ok {
				append(&const_env.entries, Const_Entry{decl = &cd, state = .Resolved, value = Const_Value{type = types.TYPEID, int_value = u64(aid)}})
			} else {
				append(&const_env.entries, Const_Entry{decl = &cd, state = .Unresolved})
			}
		}
		const_env.entry_indices_by_name = make(map[string][]int, len(by_name))
		for k_bn, v_bn in by_name {
			const_env.entry_indices_by_name[k_bn] = v_bn[:]
		}
	}
	{
		for &entry_ng in const_env.entries {
			if entry_ng.decl.when_cond == nil {
				continue
			}
			base_ng, base_ok_ng := nested_base_name(entry_ng.decl.name)
			if !base_ok_ng {
				continue
			}
			found_grp := -1
			for &grp_ng, gi_ng in const_env.when_nested_groups {
				if grp_ng.gname == entry_ng.decl.name && len(grp_ng.candidates) > 0 {
					found_grp = gi_ng
					break
				}
			}
			if found_grp < 0 {
				append(&const_env.when_nested_groups, When_Nested_Group{gname = entry_ng.decl.name, cond = entry_ng.decl.when_cond})
				found_grp = len(const_env.when_nested_groups) - 1
			}
			append(&const_env.when_nested_groups[found_grp].candidates, entry_ng.decl)
		}
	}
	nested_plain_entries, when_group_index := build_nested_indexes(&const_env)
	defer delete(nested_plain_entries)
	defer delete(when_group_index)

	{
		const_env.allow_proc_calls = true
		defer const_env.allow_proc_calls = false
		const_env.global_consts = make(map[string]Const_Value)
		for pass_g in 0 ..< 2 {
			for &gd in file.globals {
				if gd.expr == nil {
					continue
				}
				if _, exists_g := const_env.global_consts[gd.name]; exists_g {
					continue
				}
				saved_gd := len(const_env.diags.items)
				if gv, gv_ok := const_eval_expr(&const_env, gd.expr, false); gv_ok {
					resize(&const_env.diags.items, saved_gd)
					const_env.global_consts[gd.name] = gv
				} else {
					resize(&const_env.diags.items, saved_gd)
				}
			}
		}
	}
	sp("const_eval", &t_sp, show_timings)
	enum_infos := make([dynamic]Enum_Info, 0, len(file.enums))
	const_env.enums = &enum_infos
	defer {
		for &ei in enum_infos {
			delete(ei.members)
		}
		delete(enum_infos)
	}
	for &ed, i in file.enums {
		ei := Enum_Info{id = enum_ids[i]}
		next_value: i64 = 0
		for &ef in ed.fields {
			val: u64
			if ef.value != nil && ef.value.kind == .Ternary && ef.value.left != nil {
				cv0, cv0_ok := const_eval_expr(&const_env, ef.value.left, false)
				if cv0_ok && cv0.type == types.BOOL {
					branch := ef.value.right if cv0.bool_value else ef.value.low
					if branch != nil && (branch.kind == .Ident || branch.kind == .Implicit_Selector) {
						found_prev2 := false
						for pm in ei.members {
							if pm.name == branch.name {
								val = pm.value
								next_value = i64(val) + 1
								found_prev2 = true
								break
							}
						}
						if found_prev2 {
							append(&ei.members, Enum_Member_Info{name = ef.name, value = val})
							continue
						}
					}
				}
			}
			if ef.value != nil && ef.value.kind == .Implicit_Selector {
				found_prev3 := false
				for pm in ei.members {
					if pm.name == ef.value.name {
						val = pm.value
						next_value = i64(val) + 1
						found_prev3 = true
						break
					}
				}
				if found_prev3 {
					append(&ei.members, Enum_Member_Info{name = ef.name, value = val})
					continue
				}
			}
			if ef.value != nil && ef.value.kind == .Ident {
				found_prev := false
				for pm in ei.members {
					if pm.name == ef.value.name {
						val = pm.value
						next_value = i64(val) + 1
						found_prev = true
						break
					}
				}
				if found_prev {
					append(&ei.members, Enum_Member_Info{name = ef.name, value = val})
					continue
				}
			}
			lit_fast_enum := false
			lit_val_enum: u64 = 0
			if ef.value != nil {
				if cv_fast_e, fast_ok_e := cheap_const_u64(&const_env, ef.value, 0); fast_ok_e {
					lit_val_enum = cv_fast_e
					lit_fast_enum = true
				}
			}
			if ef.value != nil && ef.value.kind == .Int_Literal {
				lit_val_enum = ef.value.int_value
				lit_fast_enum = true
			} else if ef.value != nil && ef.value.kind == .Char_Literal {
				lit_val_enum = u64(ef.value.int_value)
				lit_fast_enum = true
			} else if ef.value != nil && ef.value.kind == .Unary && ef.value.unary_op == .Neg && ef.value.left != nil && ef.value.left.kind == .Int_Literal {
				lit_val_enum = 0 - ef.value.left.int_value
				lit_fast_enum = true
			}
			if lit_fast_enum {
				val = lit_val_enum
				next_value = i64(val)
			} else if ef.value != nil {
				append(&enum_infos, ei)
				saved_exp_enum := const_env.expected_type
				const_env.expected_type = enum_ids[i]
				cv, cv_ok := const_eval_expr(&const_env, ef.value, false)
				const_env.expected_type = saved_exp_enum
				resize(&enum_infos, len(enum_infos) - 1)
				if !cv_ok {
					valid = false
					continue
				}
				if !types.is_integer(&program.types, cv.type) {
					diag.add(diags, ef.pos, "enum member value must be an integer")
					valid = false
					continue
				}
				val = cv.int_value
				next_value = i64(val)
			} else {
				val = u64(next_value)
			}
			append(&ei.members, Enum_Member_Info{name = ef.name, value = val})
			next_value += 1
		}
		{
			info_ei := types.info_of(&program.types, enum_ids[i])
			if len(ei.members) > 0 {
				min_v := i64(ei.members[0].value)
				max_v := i64(ei.members[0].value)
				for m in ei.members[1:] {
					mv := i64(m.value)
					if mv < min_v { min_v = mv }
					if mv > max_v { max_v = mv }
				}
				info_ei.enum_min_value = min_v
				info_ei.enum_max_value = max_v
				span_v := max_v - min_v + 1
				if span_v < 1 { span_v = 1 }
				info_ei.array_len = int(span_v)
			} else {
				info_ei.enum_min_value = 0
				info_ei.enum_max_value = 0
				info_ei.array_len = 0
			}
		}
		append(&enum_infos, ei)
		if program.types.enum_member_values == nil {
			program.types.enum_member_values = make(map[string]u64)
		}
		for m_reg in ei.members {
			program.types.enum_member_values[enum_member_key(&program.types, ed.name, m_reg.name)] = m_reg.value
		}
		if program.enum_names == nil {
			program.enum_names = make(map[int][]string)
			program.enum_values = make(map[int][]u64)
		}
		{
			en_names := make([]string, len(ei.members))
			en_values := make([]u64, len(ei.members))
			for m2, mi2 in ei.members {
				en_names[mi2] = m2.name
				en_values[mi2] = m2.value
			}
			program.enum_names[int(enum_ids[i])] = en_names
			program.enum_values[int(enum_ids[i])] = en_values
		}
	}
	{
		append_builtin_enum :: proc(enum_infos: ^[dynamic]Enum_Info, tt: ^types.Table, type_name: string, members: []string) {
			id := types.find_named(tt, type_name)
			if id == types.INVALID {
				return
			}
			for ei in enum_infos^ {
				if ei.id == id {
					return
				}
			}
			ei := Enum_Info{id = id}
			for m, mi in members {
				append(&ei.members, Enum_Member_Info{name = m, value = u64(mi)})
			}
			append(enum_infos, ei)
		}
		append_builtin_enum(&enum_infos, &program.types, "Odin_Arch", []string{"Unknown", "amd64", "i386", "arm32", "arm64", "wasm32", "wasm64p32", "riscv64"})
		append_builtin_enum(&enum_infos, &program.types, "Odin_OS", []string{"Unknown", "Windows", "Darwin", "Linux", "FreeBSD", "OpenBSD", "NetBSD", "WASI", "JS", "Orca", "UEFI", "Freestanding"})
		append_builtin_enum(&enum_infos, &program.types, "Odin_Platform_Subtarget", []string{"Default", "iPhone", "iPhoneSimulator", "Android", "Playdate"})
		append_builtin_enum(&enum_infos, &program.types, "Odin_Endian", []string{"Little", "Big"})
		append_builtin_enum(&enum_infos, &program.types, "Error_Pos_Style", []string{"Default", "Unix", "Windows"})
		append_builtin_enum(&enum_infos, &program.types, "Odin_Optimization_Mode", []string{"None", "Minimal", "Speed", "Size"})
		append_builtin_enum(&enum_infos, &program.types, "Odin_Build_Mode", []string{"Executable", "Dynamic", "Static", "Object", "Assembly", "LLVM_IR"})
		append_builtin_enum(&enum_infos, &program.types, "Odin_Sanitizer_Flag", []string{"Address", "Memory", "Thread"})
		append_builtin_enum(&enum_infos, &program.types, "Calling_Convention", []string{"None", "C", "Std", "Fast", "This_Call", "Vectorcall"})
		append_builtin_enum(&enum_infos, &program.types, "Atomic_Memory_Order", []string{"Relaxed", "Consume", "Acquire", "Release", "Acq_Rel", "Seq_Cst"})
		append_builtin_enum(&enum_infos, &program.types, "Futex_Operation", []string{"Wait", "Wake"})
	}
	sp("enums", &t_sp, show_timings)
	const_env.enums = &enum_infos
	init_enum_member_maps(&const_env)
	templates := make([dynamic]Generic_Template, 0, 4)
	defer {
		for &t in templates {
			delete(t.poly_names)
		}
		delete(templates)
	}
	instantiations := make([dynamic]Instantiation, 0, 8)
	defer {
		for &ins in instantiations {
			delete(ins.bounds)
		}
		delete(instantiations)
	}
	proc_index_of_apd := make([]int, len(file.procs))
	defer delete(proc_index_of_apd)
	for i in 0 ..< len(proc_index_of_apd) {
		proc_index_of_apd[i] = -1
	}
	has_main := false
	tmp_c := Checker{program = &program, const_env = &const_env, enums = &enum_infos, templates = &templates, diags = diags, ok = true, file_globals = file.globals, ast_file = file, nested_plain_entries = nested_plain_entries[:], when_group_index = when_group_index}
	is_template := make([]bool, len(file.procs))
	defer delete(is_template)
	for &apd, apd_index in file.procs {
		if apd.name == "main" {
			has_main = true
		}
		if len(apd.poly_names) == 0 && len(apd.enclosing_poly_names) == 0 {
			continue
		}
		poly_names := make([dynamic]string, 0, len(apd.poly_names) + len(apd.enclosing_poly_names))
		for en in apd.enclosing_poly_names {
			shadowed := false
			for pn in apd.poly_names {
				if pn == en {
					shadowed = true
					break
				}
			}
			if !shadowed {
				append(&poly_names, en)
			}
		}
		for pn in apd.poly_names {
			append(&poly_names, pn)
		}
		if len(poly_names) > 0 {
			if apd.is_foreign {
				diag.add(diags, apd.name_pos, "foreign procedures cannot be polymorphic yet")
				valid = false
			}
			if apd.name == "main" {
				diag.add(diags, apd.name_pos, "entry point 'main' cannot be polymorphic")
				valid = false
			}
			append(&templates, Generic_Template{decl = &apd, poly_names = poly_names})
			is_template[apd_index] = true
		} else {
			delete(poly_names)
		}
	}
	sp("templates", &t_sp, show_timings)
	ast_needed: []bool
	if reachable_only {
		ast_needed = compute_ast_reachable(file, is_template, validated_stdlib if skip_imported_bodies else nil)
		defer delete(ast_needed)
	}
	sp("ast_reach", &t_sp, show_timings)
	// Presize the by-name proc indexes now that the total is known: they are
	// filled one entry at a time below and would otherwise rehash repeatedly.
	if program.proc_first_by_name == nil {
		program.proc_first_by_name = make(map[string]int, len(file.procs))
		program.proc_count_by_name = make(map[string]int, len(file.procs))
		program.proc_base_index = make(map[string]int, len(file.procs))
	}
	for &apd, apd_index in file.procs {
		if is_template[apd_index] {
			continue
		}
		if reachable_only && !ast_needed[apd_index] {
			continue
		}

		cp: checked.Procedure
		tmp_c.procedure = &cp
		tmp_c.expected_type = types.INVALID
		cp.name = apd.name
		cp.deferred_kind = checked.Deferred_Proc_Kind(apd.deferred_kind)
		cp.deferred_name = apd.deferred_name
		cp.is_foreign = apd.is_foreign
		cp.is_stub = apd.is_stub
		cp.is_builtin_wrapper = apd.is_builtin_wrapper
		cp.is_init = apd.is_init
		cp.is_fini = apd.is_fini
		cp.is_asm = apd.is_asm
		cp.no_bounds_check = apd.no_bounds_check
		cp.asm_body = apd.asm_body
		for am in apd.asm_ins {
			append(&cp.asm_ins, checked.Asm_Map{name = am.name, reg = am.reg})
		}
		for am in apd.asm_outs {
			append(&cp.asm_outs, checked.Asm_Map{name = am.name, reg = am.reg})
		}
		cp.is_variadic = apd.variadic
		cp.context_local = -1
		cp.variadic_index = -1
		cp.variadic_elem = types.INVALID
		cp.has_context = !apd.is_foreign && !apd.contextless
		cp.foreign_link_name = apd.foreign_link_name
		cp.optional_ok = apd.optional_ok



		for &param in apd.params {
			ptype: types.ID = types.INVALID
			ptype_ok := true
			if param.type_expr != nil {
				ptype, ptype_ok = resolve_type_expr(&program.types, param.type_expr, diags, "parameter type")
			} else if param.default_expr != nil {
				ptype, ptype_ok = infer_default_param_type(&program.types, param.default_expr, diags, param.name_pos, param.name, &program, &tmp_c)
				if !ptype_ok {
					valid = false
				}
			}
			append(&cp.defaults, param.default_expr)
			if !ptype_ok {
				valid = false
				ptype = types.INVALID
			}
			for i in 0 ..< len(cp.locals) {
				if cp.locals[i].name == param.name && param.name != "" && param.name != "_" {
					diag.add(diags, param.name_pos, "duplicate parameter '%s'", param.name)
					valid = false
					break
				}
			}
			if param.variadic {
				cp.variadic_elem = ptype
				if cp.is_foreign {
					cp.is_variadic = true
					continue
				}
				cp.variadic_index = len(cp.locals)
				ptype = types.add_slice(&program.types, ptype)
			}
			append(&cp.locals, checked.Local{name = param.name, type = ptype, pos = param.name_pos, any_int = param.any_int})
		}
		cp.param_count = len(cp.locals)

		if len(apd.returns) > 0 {
			for &rp in apd.returns {
				rtype := types.INVALID
				if rp.type_expr != nil {
					rt, rt_ok := resolve_type_expr(&program.types, rp.type_expr, diags, "return type")
					if !rt_ok || rt == types.VOID {
						valid = false
					} else {
						rtype = rt
					}
				} else {
					valid = false
				}
				local_index := -1
				if rp.name != "" {
					for i in 0 ..< len(cp.locals) {
						if cp.locals[i].name == rp.name {
							diag.add(diags, rp.name_pos, "duplicate result name '%s'", rp.name)
							valid = false
							break
						}
					}
					local_index = len(cp.locals)
					append(&cp.locals, checked.Local{name = rp.name, type = rtype, pos = rp.name_pos})
				}
				append(&cp.returns, checked.Return_Info{type = rtype, name = rp.name, local = local_index, default_expr = rp.default_expr})
			}
		} else if apd.return_type != nil {
			if apd.return_type.name == "never" {
				cp.is_never = true
			}
			rtype, rtype_ok := resolve_type_expr(&program.types, apd.return_type, diags, "return type")
			if !rtype_ok || (rtype == types.VOID && apd.return_type.name != "never") {
				valid = false
				rtype = types.INVALID
			}
			append(&cp.returns, checked.Return_Info{type = rtype, name = "", local = -1})
		}

		if len(cp.returns) == 0 {
			cp.return_type = types.VOID
		} else if len(cp.returns) == 1 {
			cp.return_type = cp.returns[0].type
		} else {
			cp.return_type = types.VOID
		}

		if apd.is_foreign && len(cp.returns) > 1 {
			pos := apd.pos
			if len(apd.returns) > 0 {
				pos = apd.returns[0].name_pos
			}
			diag.add(diags, pos, "foreign procedures with multiple return values are not supported yet")
			valid = false
		}
		if apd.is_foreign && len(cp.returns) == 1 && cp.returns[0].type == types.BOOL {
			pos := apd.pos
			if apd.return_type != nil {
				pos = apd.return_type.pos
			} else if len(apd.returns) > 0 {
				pos = apd.returns[0].name_pos
			}
			diag.add(diags, pos, "foreign procedures returning 'bool' are not supported yet")
			valid = false
		}

		if apd.name == "main" {
			if apd.is_foreign {
				diag.add(diags, apd.name_pos, "entry point 'main' cannot be foreign")
				valid = false
			}
			if len(apd.params) != 0 {
				diag.add(diags, apd.name_pos, "entry point 'main' cannot have parameters yet")
				valid = false
			}
			main_return_pos := apd.pos
			if apd.return_type != nil {
				main_return_pos = apd.return_type.pos
			} else if len(apd.returns) > 0 {
				main_return_pos = apd.returns[0].name_pos
			}
			if len(cp.returns) > 1 || (len(cp.returns) == 1 && cp.return_type != types.INT) {
				diag.add(diags, main_return_pos, "entry point 'main' must return nothing (or 'int' as a temporary extension)")
				valid = false
			}
		}

		if cp.has_context {
			has_user_context := false
			for loc in cp.locals {
				if loc.name == "context" {
					has_user_context = true
					break
				}
			}
			if has_user_context {
				cp.has_context = false
			} else {
				cp.context_local = len(cp.locals)
				append(&cp.locals, checked.Local{name = "context", type = context_local_type_for_proc(&program.types, apd.name, true, apd.body), pos = apd.name_pos})
			}
		} else if !apd.is_foreign && apd.contextless && ast_body_uses_context(apd.body) {
			cp.context_local = len(cp.locals)
			append(&cp.locals, checked.Local{name = "context", type = context_local_type_for_proc(&program.types, apd.name, false, apd.body), pos = apd.name_pos})
		}
		cp.body_local_base = len(cp.locals)
		sig_idx := len(program.procs)
		proc_index_of_apd[apd_index] = sig_idx
		append(&program.procs, cp)
		register_proc_index(&program, apd.name, sig_idx)
	}

	for &cp_def in program.procs {
		if cp_def.deferred_kind != .None && cp_def.deferred_name != "" {
			if di_def := find_proc(&program, cp_def.deferred_name); di_def >= 0 {
				cp_def.deferred_proc = di_def
			} else {
				diag.add(diags, file.package_pos, "deferred procedure '%s' for '%s' not found", cp_def.deferred_name, cp_def.name)
				valid = false
			}
		}
	}
	if !has_main {
		diag.add(diags, file.package_pos, "no 'main' procedure found")
		valid = false
	}
	if !valid {
		checked.destroy_program(&program)
		return {}, false
	}

	// Constant declaration table (evaluated lazily, supports forward references).
	// Resolve default bit_set sizes now that enum member values are known:
	// the storage is the smallest of 1/2/4/8 bytes holding the largest member.
	for &info in program.types.infos {
		if info.kind != .Bit_Set || info.array_len != 0 {
			continue
		}
		nbits := types.size_of(&program.types, info.elem) * 8
		if types.is_enum(&program.types, info.elem) {
			max_val: u64 = 0
			if ei := find_enum_info(&enum_infos, info.elem); ei != nil {
				for m in ei.members {
					if m.value > max_val {
						max_val = m.value
					}
				}
			}
			if max_val < 256 {
				nbits = 8
			} else if max_val < 65536 {
				nbits = 16
			} else if max_val < 4294967296 {
				nbits = 32
			} else {
				nbits = 64
			}
		}
		if nbits > 64 {
			nbits = 64
		}
		info.array_len = nbits
		info.bitset_upper = info.bitset_lower + i64(nbits) - 1
		info.size = (nbits + 7) / 8
		if info.size < 1 {
			info.size = 1
		}
		info.align = info.size
	}

	sp("signatures", &t_sp, show_timings)
	// Package-level variables. Collect all declared names/types first so pointer
	// and slice initializers can refer to globals declared later in the file.
	const_env.program = &program
	const_env.allow_proc_calls = true
	defer const_env.allow_proc_calls = false
	global_valid := true
	program.global_index = make(map[string]int)
	for &gd in file.globals {
		t := types.INVALID
		if gd.type_expr != nil {
			rt, rt_ok := resolve_type_expr(&program.types, gd.type_expr, diags, "global type")
			if !rt_ok || rt == types.VOID {
				global_valid = false
			} else {
				t = rt
			}
		} else if gd.expr == nil {
			diag.add(diags, gd.pos, "global declaration without initializer requires a type")
			global_valid = false
		}
		if gd.type_expr == nil && gd.expr != nil && gd.expr.kind == .Array_Literal && gd.expr.type_expr != nil && gd.expr.type_expr.kind == .Array && gd.expr.type_expr.array_len_name == "?" {
			if elem_gd, elem_gd_ok := resolve_type_expr(&program.types, gd.expr.type_expr.elem, diags, "global element type"); elem_gd_ok && elem_gd != types.INVALID {
				t = types.add_array(&program.types, elem_gd, len(gd.expr.args))
			}
		}
		if gd.type_expr != nil && gd.type_expr.kind == .Array && gd.type_expr.array_len_name == "?" && t != types.INVALID && gd.expr != nil {
			#partial switch gd.expr.kind {
			case .Array_Literal, .Set_Literal, .Struct_Literal:
				t = types.add_array(&program.types, types.elem_of(&program.types, t), len(gd.expr.args))
			}
		}
		glob_idx_top := len(program.globals)
		eff_foreign := gd.is_foreign
		if eff_foreign && gd.foreign_lib_alias != "" {
			eff_foreign = false
			for fl_gd in file.foreign_libs {
				if fl_gd.alias == gd.foreign_lib_alias {
					eff_foreign = true
					break
				}
			}
		}
		append(&program.globals, checked.Global{
			name = gd.name,
			type = t,
			zero_initialized = gd.expr == nil,
			is_const = gd.is_const,
			is_thread_local = gd.is_thread_local,
			is_foreign = eff_foreign,
			foreign_link_name = gd.foreign_link_name,
			pos = gd.pos,
		})
		register_global_index(&program, gd.name, glob_idx_top)
		if types.kind_of(&program.types, t) == .Array {
			if program.types.array_len_consts == nil {
				program.types.array_len_consts = make(map[string]int)
			}
			program.types.array_len_consts[gd.name] = types.info_of(&program.types, t).array_len
		}
	}

	// Infer types for `name := expr` globals, retrying pointer/slice globals
	// whose global base may appear later in the file.
	inferred := make([]bool, len(file.globals))
	defer delete(inferred)
	for {
		changed := false
		for &gd, i in file.globals {
			if inferred[i] || gd.type_expr != nil {
				continue
			}
			if gd.expr == nil {
				inferred[i] = true
				continue
			}
			t, t_ok := infer_global_type(&const_env, gd.expr)
			#partial switch gd.expr.kind {
			case .Address_Of, .Slice_Expr:
				// Retry until the referenced global type is known.
			case:
				inferred[i] = true
			}
			if t_ok {
				program.globals[i].type = t
				inferred[i] = true
				changed = true
			}
		}
		if !changed {
			break
		}
	}
	for &g_rec in program.globals {
		if types.kind_of(&program.types, g_rec.type) == .Array {
			if program.types.array_len_consts == nil {
				program.types.array_len_consts = make(map[string]int)
			}
			program.types.array_len_consts[g_rec.name] = types.info_of(&program.types, g_rec.type).array_len
		}
	}
	for &gd, i in file.globals {
		if program.globals[i].type == types.INVALID && gd.type_expr == nil {
			if gd.expr != nil {
				#partial switch gd.expr.kind {
				case .Address_Of:
					diag.add(diags, gd.expr.pos, "pointer global initializer must be the address of a global variable")
				case .Slice_Expr:
					diag.add(diags, gd.expr.pos, "slice global initializer must be based on a global array")
				case .Nil_Literal:
					diag.add(diags, gd.expr.pos, "cannot infer type for global '%s' from 'nil'", gd.name)
				}
			}
			global_valid = false
		}
	}

	// Evaluate initializers now that every global name/type is available.
	dyn_global_indices: [dynamic]int
	defer delete(dyn_global_indices)
	dyn_global_exprs: [dynamic]^ast.Expr
	defer delete(dyn_global_exprs)
	for &gd, i in file.globals {
		g := &program.globals[i]
		if g.type == types.INVALID {
			global_valid = false
			continue
		}
		// Typed globals without an initializer retain their zero-value defaults
		// (zeroed .data bytes, no runtime init descriptors).
		if gd.expr == nil {
			continue
		}
		kind := types.kind_of(&program.types, g.type)
		if gd.expr.kind == .Nil_Literal {
			#partial switch kind {
			case .Pointer, .Multi_Pointer, .Slice, .String, .CString, .Procedure, .Rawptr:
				// Nil initialization leaves .data zeroed with no runtime descriptors.
				g.zero_initialized = true
				continue
			case:
				diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with 'nil'", gd.name, type_name(&program.types, g.type))
				global_valid = false
				continue
			}
		}
		if gd.expr.kind == .Call && gd.expr.name == "transmute" && len(gd.expr.args) == 2 {
			tt_target, tt_ok := resolve_type_arg(&program.types, gd.expr.args[0], diags, "transmute")
			src_type, src_ok := infer_global_type(&const_env, gd.expr.args[1])
			if tt_ok && src_ok && types.size_of(&program.types, tt_target) == types.size_of(&program.types, src_type) && tt_target == g.type {
				buf := make([]u8, types.size_of(&program.types, g.type))
				if const_eval_aggregate_into(&const_env, gd.expr.args[1], src_type, buf, 0, &g.inits) {
					g.aggregate_bytes = buf
					continue
				}
				delete(buf)
			}
		}
		if gd.expr.kind == .Call && gd.expr.name != "transmute" {
			if pi_dyn := find_proc(&program, gd.expr.name); pi_dyn >= 0 && !program.procs[pi_dyn].has_context {
				// Dynamic global initializer (e.g. `args := get_args()`): run a
				// synthetic initialization procedure at startup before main.
				append(&dyn_global_indices, i)
				append(&dyn_global_exprs, gd.expr)
				g.zero_initialized = true
				continue
			}
		}
		#partial switch kind {
		case .Struct, .Array, .Simd, .Bit_Set, .Matrix, .Quaternion64, .Quaternion128, .Quaternion256, .Soa:
			size := types.size_of(&program.types, g.type)
			buf := make([]u8, size)
			nd_agg := len(diags.items)
			if !const_eval_aggregate_into(&const_env, gd.expr, g.type, buf, 0, &g.inits) {
				if len(diags.items) == nd_agg {
					if expr_has_proc_call(gd.expr, &program) {
						diag.add(diags, gd.pos, "procedure calls are not allowed in constant expressions")
					} else {
						diag.add(diags, gd.pos, "global '%s' initialization is not a compile-time constant", gd.name)
					}
				}
				delete(buf)
				global_valid = false
				continue
			}
			g.aggregate_bytes = buf
			continue

		case .Procedure:
			if gd.expr.kind != .Ident {
				diag.add(diags, gd.pos, "procedure global initializer must be a procedure name")
				global_valid = false
				continue
			}
			pi := find_proc(&program, gd.expr.name)
			if pi < 0 {
				diag.add(diags, gd.expr.pos, "undeclared procedure '%s'", gd.expr.name)
				global_valid = false
				continue
			}
			pt := proc_type_id_for_checked_proc(&program.types, &program.procs[pi])
			if !same_proc_signature(&program.types, pt, g.type) {
				diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, g.type), type_name(&program.types, pt))
				global_valid = false
				continue
			}
			append(&g.inits, checked.Global_Init{
				kind = .Proc_Value,
				offset = 0,
				target = pi,
			})
			continue

		case .Map:
			// Map globals are constructed at runtime by the synthetic
			// global-init procedure.
			append(&dyn_global_indices, i)
			append(&dyn_global_exprs, gd.expr)
			g.zero_initialized = true
			continue

		case .Union:
			size := types.size_of(&program.types, g.type)
			buf := make([]u8, size)
			nd_agg := len(diags.items)
			if !const_eval_aggregate_into(&const_env, gd.expr, g.type, buf, 0, &g.inits) {
				if len(diags.items) == nd_agg {
					if expr_has_proc_call(gd.expr, &program) {
						diag.add(diags, gd.pos, "procedure calls are not allowed in constant expressions")
					} else {
						diag.add(diags, gd.pos, "global '%s' initialization is not a compile-time constant", gd.name)
					}
				}
				delete(buf)
				global_valid = false
				continue
			}
			g.aggregate_bytes = buf
			continue

		case .Pointer:
			target: int
			target_off: int
			ptr_type: types.ID
			ptr_ok: bool
			phandled: bool
			if pt, pto, pty, h, h_ok := eval_pointer_literal_address(&const_env, gd.expr); h {
				phandled = true
				target, target_off, ptr_type, ptr_ok = pt, pto, pty, h_ok
			} else {
				_ = phandled
				target, target_off, ptr_type, ptr_ok = eval_pointer_address(&const_env, gd.expr)
			}
			if !ptr_ok {
				global_valid = false
				continue
			}
			g = &program.globals[i]
			if ptr_type != g.type {
				diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, g.type), type_name(&program.types, ptr_type))
				global_valid = false
				continue
			}
			append(&g.inits, checked.Global_Init{
				kind = .Pointer,
				offset = 0,
				target = target,
				target_offset = target_off,
			})
			continue

		case .Slice:
			if gd.expr.kind == .Load {
				cv_ld_g, cv_ld_g_ok := const_eval_expr(&const_env, gd.expr, false)
				if cv_ld_g_ok {
					data_ld_g := cv_ld_g.bytes
					if data_ld_g == nil {
						data_ld_g = cv_ld_g.string_bytes
					}
					elem_ld_g := types.elem_of(&program.types, g.type)
					arr_ld_g := types.add_array(&program.types, elem_ld_g, len(data_ld_g))
					buf_ld_g := make([]u8, types.size_of(&program.types, arr_ld_g))
					if len(data_ld_g) > 0 {
						copy(buf_ld_g, data_ld_g)
					}
					backing_ld_g := len(program.globals)
					append(&program.globals, checked.Global{
						name = fmt.aprintf("__slice_data_%d", backing_ld_g),
						type = arr_ld_g,
						aggregate_bytes = buf_ld_g,
					})
					g = &program.globals[i]
					append(&g.inits, checked.Global_Init{
						kind = .Slice,
						offset = 0,
						target = backing_ld_g,
						target_offset = 0,
						length = len(data_ld_g),
					})
					continue
				}
			}
			if gd.expr.kind == .Array_Literal || gd.expr.kind == .Set_Literal {
				elem_sl := types.elem_of(&program.types, g.type)
				arr_sl_t := types.add_array(&program.types, elem_sl, len(gd.expr.args))
				buf_sl := make([]u8, types.size_of(&program.types, arr_sl_t))
				lit_inits := make([dynamic]checked.Global_Init, 0, 4)
				nd_slice_g := len(diags.items)
				if !const_eval_aggregate_into(&const_env, gd.expr, arr_sl_t, buf_sl, 0, &lit_inits) {
					if len(diags.items) == nd_slice_g {
						if expr_has_proc_call(gd.expr, &program) {
							diag.add(diags, gd.pos, "procedure calls are not allowed in constant expressions")
						} else {
							diag.add(diags, gd.pos, "global '%s' initialization is not a compile-time constant", gd.name)
						}
					}
					delete(buf_sl)
					delete(lit_inits)
					global_valid = false
					continue
				}
				backing_gi_sl := len(program.globals)
				append(&program.globals, checked.Global{
					name = fmt.aprintf("__slice_data_%d", backing_gi_sl),
					type = arr_sl_t,
					aggregate_bytes = buf_sl,
					inits = lit_inits,
				})
				g = &program.globals[i]
				append(&g.inits, checked.Global_Init{
					kind = .Slice,
					offset = 0,
					target = backing_gi_sl,
					target_offset = 0,
					length = len(gd.expr.args),
				})
				continue
			}
			target, target_off, length, slice_type, slice_ok := eval_slice_address(&const_env, gd.expr)
			if !slice_ok {
				global_valid = false
				continue
			}
			if slice_type != g.type {
				diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, g.type), type_name(&program.types, slice_type))
				global_valid = false
				continue
			}
			append(&g.inits, checked.Global_Init{
				kind = .Slice,
				offset = 0,
				target = target,
				target_offset = target_off,
				length = length,
			})
			continue
		}

		nd_gd := len(diags.items)
		val, val_ok := const_eval_expr(&const_env, gd.expr, false)
		if !val_ok {
			if len(diags.items) == nd_gd {
				if expr_mentions_proc(gd.expr, &program) {
					diag.add(diags, gd.pos, "procedure calls are not allowed in constant expressions")
				} else {
					diag.add(diags, gd.pos, "global '%s' initialization is not a compile-time constant", gd.name)
				}
			}
			global_valid = false
			continue
		}
		declared := g.type
		global_type := val.type
		final_int_value := val.int_value
		if declared == types.CSTRING && val.type == types.STRING {
			global_type = types.CSTRING
		} else if types.is_enum(&program.types, declared) {
			if val.type != declared {
				diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, declared), type_name(&program.types, val.type))
				global_valid = false
				continue
			}
			global_type = declared
			final_int_value = val.int_value
		} else if types.kind_of(&program.types, declared) == .Bit_Set {
			if types.kind_of(&program.types, val.type) != .Bit_Set || types.elem_of(&program.types, val.type) != types.elem_of(&program.types, declared) {
				diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, declared), type_name(&program.types, val.type))
				global_valid = false
				continue
			}
			global_type = declared
			final_int_value = val.int_value
		} else if types.is_complex(&program.types, declared) {
			if types.is_complex(&program.types, val.type) {
				if val.type != declared {
					diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, declared), type_name(&program.types, val.type))
					global_valid = false
					continue
				}
				global_type = declared
			} else if types.is_float(&program.types, val.type) || val.type == types.INT {
				global_type = declared
			} else {
				diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, declared), type_name(&program.types, val.type))
				global_valid = false
				continue
			}
		} else if types.is_integer(&program.types, declared) {
			if val.type == declared {
				if declared == types.INT && val.int_wide {
					diag.add(diags, gd.pos, "integer literal is out of range for 'int'")
					diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, declared), type_name(&program.types, val.type))
					global_valid = false
					continue
				}
				global_type = declared
				final_int_value = val.int_value
			} else if types.is_integer(&program.types, val.type) {
				coerced, coerced_ok := const_int_to_type(&program.types, val, declared)
				if !coerced_ok {
					if declared == types.INT && val.int_wide {
						diag.add(diags, gd.pos, "integer literal is out of range for 'int'")
					}
					diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, declared), type_name(&program.types, val.type))
					global_valid = false
					continue
				}
				global_type = declared
				final_int_value = coerced.int_value
			} else if types.is_distinct(&program.types, declared) && types.is_integer(&program.types, val.type) && types.size_of(&program.types, declared) == types.size_of(&program.types, val.type) {
				global_type = declared
				final_int_value = wrap_int_value(&program.types, declared, val.int_value)
			} else {
				diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, declared), type_name(&program.types, val.type))
				global_valid = false
				continue
			}
		} else if (declared == types.F16 || declared == types.F32 || declared == types.F64) && (val.type == types.INT || val.type == types.F16 || val.type == types.F32 || val.type == types.F64) {
			if val.type == types.INT && val.int_wide {
				diag.add(diags, gd.pos, "integer literal is out of range for 'int'")
				global_valid = false
				continue
			}
			global_type = declared
		} else if declared != val.type {
			diag.add(diags, gd.pos, "cannot initialize global '%s' of type %s with value of type %s", gd.name, type_name(&program.types, declared), type_name(&program.types, val.type))
			global_valid = false
			continue
		} else {
			global_type = declared
		}

		if types.is_enum(&program.types, global_type) || types.is_distinct(&program.types, global_type) || types.kind_of(&program.types, global_type) == .Bit_Set {
			g.int_value = final_int_value
		} else if types.is_integer(&program.types, global_type) || global_type == types.TYPEID || global_type == types.RAWPTR || types.kind_of(&program.types, global_type) == .Pointer || types.kind_of(&program.types, global_type) == .Multi_Pointer {
			g.int_value = final_int_value
		} else if types.is_float(&program.types, global_type) {
			if val.type == types.INT {
				g.float_value = f64(i64(val.int_value))
			} else {
				g.float_value = val.float_value
			}
		} else if types.is_complex(&program.types, global_type) {
			if types.is_complex(&program.types, val.type) {
				g.float_value = val.float_value
				g.imag_value = val.imag_value
			} else if val.type == types.INT {
				g.float_value = f64(i64(val.int_value))
			} else {
				g.float_value = val.float_value
			}
		} else if global_type == types.BOOL {
			g.bool_value = val.bool_value
		} else if global_type == types.CSTRING && val.string_bytes == nil {
			g.int_value = val.int_value
		} else if global_type == types.CSTRING || global_type == types.STRING {
			bytes := make([]u8, len(val.string_bytes))
			copy(bytes, val.string_bytes)
			g.string_bytes = bytes
		} else {
			global_valid = false
			continue
		}
	}
	if !global_valid {
		checked.destroy_program(&program)
		return {}, false
	}

	sp("globals", &t_sp, show_timings)
	// Check procedure bodies.
	reserve(&program.procs, len(program.procs) + 4096)
	proc_groups := make([dynamic]Proc_Group_Info, 0, len(file.proc_groups))
	defer {
		for &g in proc_groups {
			delete(g.members)
		}
		delete(proc_groups)
	}
	for &gd in file.proc_groups {
		ginfo := Proc_Group_Info{name = gd.name, is_builtin_wrapper = gd.is_builtin_wrapper}
		for member_name in gd.members {
			mi := find_proc(&program, member_name)
			if mi < 0 {
				ti := find_generic_template(&tmp_c, member_name)
				if ti >= 0 {
					append(&ginfo.members, -(ti + 1))
				} else if reachable_only {
					// This member's body was pruned; keep the remaining
					// overloads instead of dropping the whole group.
					continue
				} else {
					diag.add(diags, gd.pos, "procedure group '%s' references unknown procedure '%s'", gd.name, member_name)
					valid = false
				}
			} else {
				append(&ginfo.members, mi)
			}
		}
		if len(ginfo.members) > 0 {
			// Overload groups may be declared in multiple files with the
			// same name; merge their members (deduplicated).
			merged_grp := false
			for &eg in proc_groups {
				if eg.name == ginfo.name {
					for mnew in ginfo.members {
						dup_m := false
						for mold in eg.members {
							if mold == mnew { dup_m = true; break }
						}
						if !dup_m { append(&eg.members, mnew) }
					}
					delete(ginfo.members)
					merged_grp = true
					break
				}
			}
			if !merged_grp {
				append(&proc_groups, ginfo)
			}
		} else {
			delete(ginfo.members)
		}
	}
	reach: Reach_State
	reach.prog = &program
	reach.needed = make([]bool, len(file.procs))
	reach.ast_of_proc = make([]int, len(program.procs))
	for i_aop in 0 ..< len(reach.ast_of_proc) {
		reach.ast_of_proc[i_aop] = -1
	}
	for i_apd in 0 ..< len(file.procs) {
		pi_apd := proc_index_of_apd[i_apd]
		if pi_apd >= 0 && pi_apd < len(reach.ast_of_proc) {
			reach.ast_of_proc[pi_apd] = i_apd
		}
	}
	map_reach_roots := [6]string{
		"__dynamic_map_get",
		"__dynamic_map_set_without_hash",
		"map_lookup_dynamic",
		"map_erase_dynamic",
		"map_clear_dynamic",
		"map_reserve_dynamic",
	}
	for i_root in 0 ..< len(file.procs) {
		apd_r := &file.procs[i_root]
		seed_ctx_root := false
		if len(apd_r.name) >= 16 && apd_r.name[len(apd_r.name) - 16:] == "$default_context" {
			seed_ctx_root = true
		} else if apd_r.name == "default_context" {
			seed_ctx_root = true
		}
		seed_map_root := false
		if proc_index_of_apd[i_root] >= 0 {
			base_name_root := call_base_name(apd_r.name)
			for mr_root in map_reach_roots {
				if base_name_root == mr_root {
					seed_map_root = true
					break
				}
			}
		}
		if !reachable_only || apd_r.name == "main" || apd_r.is_init || apd_r.is_fini || seed_ctx_root || seed_map_root {
			if !reach.needed[i_root] {
				reach.needed[i_root] = true
				append(&reach.queue, i_root)
			}
		}
	}
	for &g_root in program.globals {
		for &init_root in g_root.inits {
			if init_root.kind == .Proc_Value {
				reach_mark_proc(&reach, init_root.target)
			}
		}
	}
	c := Checker{program = &program, const_env = &const_env, enums = &enum_infos, templates = &templates, instantiations = &instantiations, proc_groups = &proc_groups, diags = diags, ok = true, file_globals = file.globals, ast_file = file, reach = &reach, nested_plain_entries = nested_plain_entries[:], when_group_index = when_group_index}
	c.group_by_name = make(map[string]int)
	c.group_by_base = make(map[string]int)
	for &g_ix, gi_ix in proc_groups {
		c.group_by_name[g_ix.name] = gi_ix
		base_g_ix := call_base_name(g_ix.name)
		if _, exists_g_ix := c.group_by_base[base_g_ix]; exists_g_ix {
			c.group_by_base[base_g_ix] = -1
		} else {
			c.group_by_base[base_g_ix] = gi_ix
		}
	}
	if len(dyn_global_indices) > 0 {
		dyn_cp: checked.Procedure
		dyn_cp.name = "__odinc_global_init"
		dyn_cp.return_type = types.VOID
		dyn_cp.context_local = 0
		dyn_cp.variadic_index = -1
		dyn_cp.variadic_elem = types.INVALID
		append(&dyn_cp.locals, checked.Local{name = "context", type = context_storage_type(&program.types), pos = 0})
		dyn_idx := len(program.procs)
		append(&program.procs, dyn_cp)
		c.procedure = &program.procs[dyn_idx]
		c.procedure_index = dyn_idx
		c.scopes = Scopes{}
		scopes_push(&c.scopes)
		scopes_declare(&c.scopes, "context", 0)
		for dyn_i in 0 ..< len(dyn_global_indices) {
			gi_dyn := dyn_global_indices[dyn_i]
			expr_dyn := dyn_global_exprs[dyn_i]
			gtype_dyn := program.globals[gi_dyn].type
			saved_exp_dyn := c.expected_type
			c.expected_type = gtype_dyn
			val_dyn := check_expr(&c, expr_dyn, false)
			c.expected_type = saved_exp_dyn
			c.procedure = &program.procs[dyn_idx]
			if val_dyn == nil {
				valid = false
				continue
			}
			if !coerce_expr(&c, val_dyn, gtype_dyn) {
				diag.add(diags, expr_dyn.pos, "cannot initialize global '%s' of type %s with value of type %s", program.globals[gi_dyn].name, type_name(&program.types, gtype_dyn), type_name(&program.types, val_dyn.type))
				valid = false
				continue
			}
			lhs_dyn := new_expr(&c)
			lhs_dyn.kind = .Global
			lhs_dyn.global = gi_dyn
			lhs_dyn.type = gtype_dyn
			lhs_dyn.pos = expr_dyn.pos
			st_dyn := new_stmt(&c, .Assign, expr_dyn.pos)
			st_dyn.lhs = lhs_dyn
			st_dyn.expr = val_dyn
			st_dyn.assign_op = .Set
			append(&program.procs[dyn_idx].stmts, st_dyn)
		}
		c.procedure = &program.procs[dyn_idx]
		if len(program.procs[dyn_idx].stmts) > 0 {
			append(&program.global_init_procs, dyn_idx)
			reach_collect_stmts(program.procs[dyn_idx].stmts[:], &reach)
		} else {
			_ = checked.destroy_procedure
		}
		for len(c.scopes.marks) > 0 {
			scopes_pop(&c.scopes)
		}
		delete(c.scopes.entries)
		delete(c.scopes.marks)
		delete(c.scopes.usings)
		delete(c.scopes.using_marks)
		c.scopes = Scopes{}
		c.procedure = nil
		c.procedure_index = 0
	}
	sp("proc_prep", &t_sp, show_timings)
	for len(reach.queue) > 0 {
		i := reach.queue[len(reach.queue) - 1]
		resize(&reach.queue, len(reach.queue) - 1)
		apd := &file.procs[i]
		if apd.is_foreign {
			continue
		}
		if proc_index_of_apd[i] < 0 {
			continue
		}
		if skip_imported_bodies && apd.is_stdlib && apd.deferred_kind == .None {
			if validated_stdlib == nil || validated_stdlib[apd.name] {
				continue
			}
		}
		c.procedure = &program.procs[proc_index_of_apd[i]]
		delete(c.alias_templates)
		c.alias_templates = nil
		delete(c.proc_aliases)
		c.proc_aliases = nil
		c.procedure_index = proc_index_of_apd[i]
		c.loop_depth = 0
		c.break_depth = 0
		c.ok = true
		saved_over_proc := 0
		saved_isn_len := len(program.types.int_subst_names)
		saved_ist_len := len(program.types.int_subst_types)
		saved_isv_len := len(program.types.int_subst_values)
		if c.const_env != nil {
			saved_over_proc = len(c.const_env.nested_overrides)
			activate_when_nested_overrides(&c)
		}

		scopes_push(&c.scopes)
		for pi in 0 ..< c.procedure.param_count {
			scopes_declare(&c.scopes, c.procedure.locals[pi].name, pi)
		}
		for ri in 0 ..< len(c.procedure.returns) {
			ret := c.procedure.returns[ri]
			if ret.local >= 0 {
				scopes_declare(&c.scopes, c.procedure.locals[ret.local].name, ret.local)
			}
		}
		if c.procedure.context_local >= 0 {
			scopes_declare(&c.scopes, "context", c.procedure.context_local)
		}
		if apd.parent_proc_name != "" && parent_statics_registry != nil {
			parent_key := ""
			// Build the "$name" needle once instead of once per registry entry.
			parent_needle := fmt.aprintf("$%s", apd.parent_proc_name)
			defer delete(parent_needle)
			for kk in parent_statics_registry {
				if kk == apd.parent_proc_name {
					parent_key = kk
					break
				}
				if len(kk) > len(apd.parent_proc_name) && kk[len(kk) - len(apd.parent_proc_name) - 1:] == parent_needle {
					parent_key = kk
					break
				}
			}
		if parent_key != "" {
				src_ps2 := select_parent_statics(parent_key, apd.pos)
				for vname_ps, gi_ps in src_ps2 {
					idx_ps := len(c.procedure.locals)
					append(&c.procedure.locals, checked.Local{name = vname_ps, type = c.program.globals[gi_ps].type, pos = apd.pos, is_static = true})
					scopes_declare(&c.scopes, vname_ps, idx_ps)
					if c.procedure.static_globals == nil {
						c.procedure.static_globals = make(map[int]int)
					}
					c.procedure.static_globals[idx_ps] = gi_ps
				}
			}
		}
		scopes_push(&c.scopes)
		for pi_u2 in 0 ..< c.procedure.param_count {
			if pi_u2 < len(apd.params) && apd.params[pi_u2].is_using {
				ue_u2 := new_expr(&c)
				ue_u2.kind = .Local
				ue_u2.pos = apd.params[pi_u2].name_pos
				ue_u2.local = pi_u2
				ue_u2.type = c.procedure.locals[pi_u2].type
				append(&c.scopes.usings, ue_u2)
			}
		}
		if !check_named_return_defaults(&c) {
			c.ok = false
		}
		c.expected_type = types.INVALID
		for &ast_stmt in apd.body {
			saved_exp_body := c.expected_type
			cs, cs_ok := check_stmt(&c, ast_stmt)
			c.expected_type = saved_exp_body
			c.procedure = &program.procs[proc_index_of_apd[i]]
			if !cs_ok {
				c.ok = false
				continue
			}
			append(&c.procedure.stmts, cs)
		}

		if c.const_env != nil {
			resize(&c.const_env.nested_overrides, saved_over_proc)
		}
		resize(&program.types.int_subst_names, saved_isn_len)
		resize(&program.types.int_subst_types, saved_ist_len)
		resize(&program.types.int_subst_values, saved_isv_len)
		if apd.is_asm {
			all_named := len(c.procedure.returns) > 0
			for r in c.procedure.returns {
				if r.name == "" {
					all_named = false
				}
			}
			if all_named {
				ast_rs := new(ast.Stmt)
				ast_rs.kind = .Return
				ast_rs.pos = apd.pos
				if cs, cs_ok := check_stmt(&c, ast_rs); cs_ok {
					append(&c.procedure.stmts, cs)
				} else {
					c.ok = false
				}
			} else {
				rs := new_stmt(&c, .Return, apd.pos)
				append(&c.procedure.stmts, rs)
			}
		}
		if c.ok && len(c.procedure.returns) > 0 && !c.procedure.is_never && !sequence_always_returns(c.procedure.stmts[:]) {
			diag.add(diags, apd.end_pos, "missing return statement in procedure '%s'", apd.name)
			c.ok = false
		}

		for len(c.scopes.marks) > 0 {
			scopes_pop(&c.scopes)
		}
		if !c.ok {
			valid = false
		}
		if checked_stdlib_out != nil && apd.is_stdlib {
			append(checked_stdlib_out, apd.name)
		}
		if proc_index_of_apd[i] >= 0 && proc_index_of_apd[i] < len(program.procs) {
			reach_collect_stmts(program.procs[proc_index_of_apd[i]].stmts[:], &reach)
		}
	}
	delete(reach.queue)
	delete(reach.needed)
	delete(reach.ast_of_proc)
	delete(c.scopes.entries)
	delete(c.scopes.marks)
	delete(c.scopes.usings)
	delete(c.scopes.using_marks)
	delete(c.alias_templates)
	delete(c.proc_aliases)

	sp("bodies", &t_sp, show_timings)
	// Sets used by the unused-const validation below, so the per-entry checks
	// are map lookups instead of linear scans over all generic types/groups.
	generic_type_bases := make(map[string]bool, len(program.types.generic_structs) + len(program.types.generic_unions))
	defer delete(generic_type_bases)
	for &gu_ub in program.types.generic_unions {
		generic_type_bases[base_name_after_last_dollar(gu_ub.name)] = true
	}
	for &gs_ub in program.types.generic_structs {
		generic_type_bases[base_name_after_last_dollar(gs_ub.name)] = true
	}
	proc_group_bases := make(map[string]bool, len(proc_groups))
	defer delete(proc_group_bases)
	for &grp_ub in proc_groups {
		proc_group_bases[base_name_after_last_dollar(grp_ub.name)] = true
	}
	// Ensure unused constant declarations are still validated.
	for i in 0 ..< len(const_env.entries) {
		if const_env.entries[i].decl.is_poly_nested {
			continue
		}
		// Already resolved (and thus validated) earlier: nothing left to do.
		if const_env.entries[i].state == .Resolved {
			continue
		}
		// Checked last: evaluating a when-condition is only needed for
		// entries that still need validation.
		if !const_entry_active(&const_env, i) {
			continue
		}
		saved_nd := len(diags.items)
		if const_env.entries[i].decl.name == "_" || (len(const_env.entries[i].decl.name) >= 2 && const_env.entries[i].decl.name[len(const_env.entries[i].decl.name)-2:] == "$_") || mangled_orig_name(const_env.entries[i].decl.name) == "_" {
			continue
		}
		if const_env.entries[i].decl.expr != nil && const_env.entries[i].decl.expr.kind == .Address_Of {
			continue
		}
		if const_env.entries[i].decl.expr != nil && const_env.entries[i].decl.expr.kind == .Ident && (is_builtin_name(const_env.entries[i].decl.expr.name) || find_proc(&program, const_env.entries[i].decl.expr.name) >= 0) {
			continue
		}
		if const_env.entries[i].decl.expr != nil && expr_mentions_proc(const_env.entries[i].decl.expr, &program) && !expr_has_proc_call(const_env.entries[i].decl.expr, &program) {
			resize(&diags.items, saved_nd)
			continue
		}
		if const_env.entries[i].decl.expr != nil && const_env.entries[i].decl.expr.kind == .Ident {
			is_group_alias := false
			cur_alias := const_env.entries[i].decl.expr.name
			for hop_alias in 0 ..< 8 {
				if is_builtin_name(cur_alias) || find_proc(&program, cur_alias) >= 0 || find_generic_template(&tmp_c, cur_alias) >= 0 {
					is_group_alias = true
					break
				}
				if proc_group_bases[base_name_after_last_dollar(cur_alias)] {
					is_group_alias = true
				}
				if is_group_alias { break }
				ci_alias := find_const(&const_env, cur_alias)
				if ci_alias < 0 { break }
				decl_alias := const_env.entries[ci_alias].decl
				if decl_alias == nil || decl_alias.expr == nil || decl_alias.expr.kind != .Ident { break }
				cur_alias = decl_alias.expr.name
			}
			if is_group_alias {
				continue
			}
		}
		// Generic type alias shims (e.g. re-exported Maybe($T)) are not
		// value constants; do not validate them as such.
		{
			is_generic_type_alias := generic_type_bases[base_name_after_last_dollar(const_env.entries[i].decl.name)]
			if !is_generic_type_alias && const_env.entries[i].decl.expr != nil && const_env.entries[i].decl.expr.name != "" {
				is_generic_type_alias = generic_type_bases[base_name_after_last_dollar(const_env.entries[i].decl.expr.name)]
			}
			if is_generic_type_alias { continue }
		}
		if !resolve_const(&const_env, i) {
			if is_nested_decl_name(const_env.entries[i].decl.name) {
				resize(&diags.items, saved_nd)
			} else {
				if len(diags.items) == saved_nd {
					if const_env.entries[i].decl.expr != nil && expr_has_proc_call(const_env.entries[i].decl.expr, &program) {
						diag.add(diags, const_env.entries[i].decl.name_pos, "procedure calls are not allowed in constant expressions")
					} else {
						diag.add(diags, const_env.entries[i].decl.name_pos, "constant '%s' is not a compile-time constant", const_env.entries[i].decl.name)
					}
				}
				valid = false
			}
		}
	}

	if c.template_index != nil { delete(c.template_index) }
	if c.template_by_base != nil { delete(c.template_by_base) }
	if c.group_by_name != nil { delete(c.group_by_name) }
	if c.group_by_base != nil { delete(c.group_by_base) }
	if tmp_c.template_index != nil { delete(tmp_c.template_index) }
	if tmp_c.template_by_base != nil { delete(tmp_c.template_by_base) }
	if !valid {
		checked.destroy_program(&program)
		return {}, false
	}
	if session_out != nil {
		session_out.program = program
		session_out.file = file
		session_out.const_env = const_env
		session_out.enum_infos = enum_infos
		session_out.templates = templates
		session_out.instantiations = instantiations
		session_out.proc_groups = proc_groups
		session_out.proc_index_of_apd = proc_index_of_apd
		session_out.reachable_only = reachable_only
		session_out.const_env.tt = &session_out.program.types
		session_out.const_env.program = &session_out.program
		session_out.const_env.enums = &session_out.enum_infos
		session_out.const_env.diags = nil
		const_env = {}
		enum_infos = {}
		templates = {}
		instantiations = {}
		proc_groups = {}
		proc_index_of_apd = nil
	}
	return program, true
}

@(private)
reset_checked_procedure_body :: proc(p: ^checked.Procedure) {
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
	p.stmt_nodes = nil
	for e in p.exprs {
		if e.kind == .String_Literal {
			delete(e.string_bytes)
		}
		delete(e.args)
		free(e)
	}
	delete(p.exprs)
	p.exprs = nil
	delete(p.stmts)
	p.stmts = nil
	resize(&p.locals, p.body_local_base)
	if p.static_globals != nil {
		delete(p.static_globals)
		p.static_globals = nil
	}
}

// Re-checks the bodies of the listed main-file procedures against an existing
// session. The AST proc nodes must already have their replacement bodies.
// Returns false if the change needs a full semantic pass (caller falls back).
recheck_session_procs :: proc(s: ^Session, ast_indices: []int, diags: ^diag.List) -> bool {
	if s == nil || s.file == nil {
		return false
	}
	s.const_env.diags = diags
	s.const_env.tt = &s.program.types
	s.const_env.program = &s.program
	s.const_env.enums = &s.enum_infos
	c: Checker
	nested_plain_entries, when_group_index := build_nested_indexes(&s.const_env)
	defer delete(nested_plain_entries)
	defer delete(when_group_index)
	c = Checker{
		program = &s.program,
		const_env = &s.const_env,
		enums = &s.enum_infos,
		templates = &s.templates,
		instantiations = &s.instantiations,
		proc_groups = &s.proc_groups,
		diags = diags,
		ok = true,
		file_globals = s.file.globals,
		ast_file = s.file,
		nested_plain_entries = nested_plain_entries[:],
		when_group_index = when_group_index,
	}
	defer {
		if c.template_index != nil { delete(c.template_index) }
		if c.template_by_base != nil { delete(c.template_by_base) }
		if c.group_by_name != nil { delete(c.group_by_name) }
		if c.group_by_base != nil { delete(c.group_by_base) }
		delete(c.alias_templates)
	}
	c.group_by_name = make(map[string]int)
	c.group_by_base = make(map[string]int)
	for &g_ix, gi_ix in s.proc_groups {
		c.group_by_name[g_ix.name] = gi_ix
		base_g_ix := call_base_name(g_ix.name)
		if _, exists_g_ix := c.group_by_base[base_g_ix]; exists_g_ix {
			c.group_by_base[base_g_ix] = -1
		} else {
			c.group_by_base[base_g_ix] = gi_ix
		}
	}
	all_ok := true
	for apd_index in ast_indices {
		if apd_index < 0 || apd_index >= len(s.file.procs) || apd_index >= len(s.proc_index_of_apd) {
			return false
		}
		apd := &s.file.procs[apd_index]
		if len(apd.poly_names) > 0 || len(apd.enclosing_poly_names) > 0 {
			// Generic templates have concrete instantiations cached elsewhere.
			return false
		}
		if apd.is_foreign {
			continue
		}
		pi := s.proc_index_of_apd[apd_index]
		if pi < 0 || pi >= len(s.program.procs) {
			// Unreachable in the baseline; if it becomes reachable the body
			// checker will fail to resolve it and trigger a full rebuild.
			continue
		}
		{
			existing := &s.program.procs[pi]
			if existing.has_context {
				has_user_ctx := false
				for loc in existing.locals {
					if loc.name == "context" {
						has_user_ctx = true
						break
					}
				}
				_ = has_user_ctx
				if existing.context_local >= 0 && existing.context_local < len(existing.locals) {
					expected_t := context_local_type_for_proc(&s.program.types, apd.name, true, apd.body)
					if existing.locals[existing.context_local].type != expected_t {
						return false
					}
				}
			} else if apd.contextless {
				uses_ctx := ast_body_uses_context(apd.body)
				if uses_ctx != (existing.context_local >= 0) {
					return false
				}
				if existing.context_local >= 0 && existing.context_local < len(existing.locals) {
					expected_t := context_local_type_for_proc(&s.program.types, apd.name, false, apd.body)
					if existing.locals[existing.context_local].type != expected_t {
						return false
					}
				}
			}
		}
		reset_checked_procedure_body(&s.program.procs[pi])
		c.procedure = &s.program.procs[pi]
		c.procedure_index = pi
		c.loop_depth = 0
		c.break_depth = 0
		c.ok = true
		c.expected_type = types.INVALID
		if c.const_env != nil {
			c.const_env.expected_type = types.INVALID
		}
		delete(c.scopes.entries)
		delete(c.scopes.marks)
		delete(c.scopes.usings)
		delete(c.scopes.using_marks)
		c.scopes = Scopes{}
		scopes_push(&c.scopes)
		for p_i in 0 ..< c.procedure.param_count {
			scopes_declare(&c.scopes, c.procedure.locals[p_i].name, p_i)
		}
		for ri in 0 ..< len(c.procedure.returns) {
			ret := c.procedure.returns[ri]
			if ret.local >= 0 {
				scopes_declare(&c.scopes, c.procedure.locals[ret.local].name, ret.local)
			}
		}
		if c.procedure.context_local >= 0 {
			scopes_declare(&c.scopes, "context", c.procedure.context_local)
		}
	if apd.parent_proc_name != "" && parent_statics_registry != nil {
		parent_key := ""
		for kk in parent_statics_registry {
			if kk == apd.parent_proc_name {
				parent_key = kk
				break
			}
			if len(kk) > len(apd.parent_proc_name) && kk[len(kk) - len(apd.parent_proc_name) - 1:] == fmt.aprintf("$%s", apd.parent_proc_name) {
				parent_key = kk
				break
			}
		}
		if parent_key != "" {
			src_ps := select_parent_statics(parent_key, apd.pos)
			for vname_ps, gi_ps in src_ps {
				idx_ps := len(c.procedure.locals)
				append(&c.procedure.locals, checked.Local{name = vname_ps, type = c.program.globals[gi_ps].type, pos = apd.pos, is_static = true})
				scopes_declare(&c.scopes, vname_ps, idx_ps)
				if c.procedure.static_globals == nil {
					c.procedure.static_globals = make(map[int]int)
				}
				c.procedure.static_globals[idx_ps] = gi_ps
			}
		}
	}
		scopes_push(&c.scopes)
		for pi_u2 in 0 ..< c.procedure.param_count {
			if pi_u2 < len(apd.params) && apd.params[pi_u2].is_using {
				ue_u2 := new_expr(&c)
				ue_u2.kind = .Local
				ue_u2.pos = apd.params[pi_u2].name_pos
				ue_u2.local = pi_u2
				ue_u2.type = c.procedure.locals[pi_u2].type
				append(&c.scopes.usings, ue_u2)
			}
		}
		if !check_named_return_defaults(&c) {
			c.ok = false
		}
		for &ast_stmt in apd.body {
			cs, cs_ok := check_stmt(&c, ast_stmt)
			c.procedure = &s.program.procs[pi]
			if !cs_ok {
				c.ok = false
				continue
			}
			append(&c.procedure.stmts, cs)
		}
		if c.ok && len(c.procedure.returns) > 0 && !c.procedure.is_never && !sequence_always_returns(c.procedure.stmts[:]) {
			diag.add(diags, apd.end_pos, "missing return statement in procedure '%s'", apd.name)
			c.ok = false
		}
		for len(c.scopes.marks) > 0 {
			scopes_pop(&c.scopes)
		}
		if !c.ok {
			all_ok = false
		}
	}
	delete(c.scopes.entries)
	delete(c.scopes.marks)
	delete(c.scopes.usings)
	delete(c.scopes.using_marks)
	s.const_env.diags = nil
	return all_ok
}

@(private)
invalidate_const_name_entries_int :: proc(m: ^map[string]int, names: map[string]bool) {
	if m == nil || len(m^) == 0 {
		return
	}
	doomed := make([dynamic]string, 0, 8)
	defer delete(doomed)
	for k in m^ {
		if names[base_name_after_last_dollar(k)] {
			append(&doomed, k)
		}
	}
	for k in doomed {
		delete_key(m, k)
	}
}

@(private)
invalidate_const_name_entries_string :: proc(m: ^map[string]string, names: map[string]bool) {
	if m == nil || len(m^) == 0 {
		return
	}
	doomed := make([dynamic]string, 0, 8)
	defer delete(doomed)
	for k in m^ {
		if names[base_name_after_last_dollar(k)] {
			append(&doomed, k)
		}
	}
	for k in doomed {
		delete_key(m, k)
	}
}

// Applies edited constant declarations to a live session and drops every cache
// derived from their values. `new_consts` is the session's leading main-file
// constant list after the edit; `affected` indexes declarations whose cached
// resolution (or a dependent's) must be recomputed. Returns false when the edit
// would leave a stale type alias behind, in which case the caller must fall
// back to a full rebuild.
apply_session_const_edits :: proc(s: ^Session, new_consts: []ast.Const_Decl, affected: []int) -> bool {
	if s == nil || s.file == nil || len(affected) == 0 || len(new_consts) > len(s.file.consts) {
		return false
	}
	names := make(map[string]bool, len(affected) * 2)
	defer delete(names)
	for idx in affected {
		if idx < 0 || idx >= len(new_consts) {
			return false
		}
		names[new_consts[idx].name] = true
	}
	// A constant registered as a type alias caches its type ID in the type
	// table; there is no safe way to replace that entry in place.
	for name in names {
		if _, is_alias := types.lookup_alias(&s.program.types, name); is_alias {
			return false
		}
	}
	// Update declarations in place: Const_Env entries point at these slots.
	copy(s.file.consts[:len(new_consts)], new_consts)
	for idx in affected {
		entry := &s.const_env.entries[idx]
		entry.state = .Unresolved
		entry.value = {}
		entry.fail_count = 0
		entry.when_checked = false
		entry.when_active = false
	}
	invalidate_const_name_entries_int(&s.program.types.array_len_consts, names)
	invalidate_const_name_entries_int(&s.program.types.const_array_lens, names)
	invalidate_const_name_entries_string(&s.program.types.string_consts, names)
	s.const_env.expected_type = types.INVALID
	eval_array_len_consts(s.file, &s.program.types)
	return true
}
