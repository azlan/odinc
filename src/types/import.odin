// Merge-capable importer for export data (docs/export_data_design.md, S1).
//
// The exported table is read into staging arrays; every interface node is then
// resolved into the target table:
//
//   - the builtin prefix is process-stable and maps to identity,
//   - named types are reused when the name already exists in the target,
//   - composite types are looked up in the target's own interning maps using
//     already-resolved child IDs (the in-process form of a canonical key),
//   - aggregates (struct/union/SOA) get a placeholder immediately and are
//     patched after all nodes exist, which breaks reference cycles.
//
// Nodes are resolved through a memoized recursive worklist, so interface
// references are relocated from source IDs to target IDs: importing package A
// and then a table that also contains B leaves A's types at their existing IDs
// (single shared identity) and appends only what is new.

package types

import "core:fmt"
import "core:strings"

// Everything read from one interface blob before merging. Strings alias the
// input buffer; they are copied when inserted into a table.
@(private)
Import_Data :: struct {
	infos:      [dynamic]Info,
	structs:    [dynamic]Struct_Data,
	procs:      [dynamic]Proc_Data,
	unions:     [dynamic]Union_Data,
	proc_infos: [dynamic]ID,
	positions:  [dynamic]int,
	// Staged maps: only the maps that are not rebuilt by the merge itself
	// (names, aliases, constants, enum members and shape strings).
	maps: Table,
}

@(private)
Import_State :: struct {
	t:   ^Table,
	data: ^Import_Data,

	remap: []ID, // interface info index -> target type ID
	state: []u8, // 0 = unvisited, 1 = visiting, 2 = done

	struct_remap: []int,
	union_remap:  []int,
	proc_remap:   []int,
	proc_visiting: []bool,

	struct_owner: []int, // interface struct index -> info index
	union_owner:  []int,
	proc_owner:   []int,

	pending_structs: [dynamic]int,
	pending_unions:  [dynamic]int,
	new_nodes:       [dynamic]int,

	base_infos: int,
	err:        Export_Error,
}

@(private)
Builtin_Prefix :: struct {
	infos:   int,
	structs: int,
	procs:   int,
	unions:  int,
	ready:   bool,
}

@(private)
builtin_prefix_cache: Builtin_Prefix

// The builtin prefix is whatever table_init creates: deterministic for a
// given compiler, hence process-stable IDs.
@(private)
builtin_prefix :: proc() -> Builtin_Prefix {
	if !builtin_prefix_cache.ready {
		tmp: Table
		table_init(&tmp)
		builtin_prefix_cache = Builtin_Prefix{
			infos   = len(tmp.infos),
			structs = len(tmp.structs),
			procs   = len(tmp.proc_types),
			unions  = len(tmp.unions),
			ready   = true,
		}
		table_destroy(&tmp)
	}
	return builtin_prefix_cache
}

// builtin_type_count is the number of process-stable builtin type IDs (the
// table_init prefix).
builtin_type_count :: proc() -> int {
	return builtin_prefix().infos
}

// ---------------------------------------------------------------------------
// Staged reads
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
		f.bit_offset = er_u16(r)
		f.bit_width = er_u16(r)
		if r.err != .None {
			break
		}
		append_fast(&fields, f)
	}
	sd.fields = fields
	sd.size = er_int(r)
	sd.align = er_int(r)
	sd.complete = er_bool(r)
	sd.is_raw_union = er_bool(r)
	sd.is_packed = er_bool(r)
	sd.is_simple = er_bool(r)
	sd.align_override = er_int(r)
	sd.is_bit_field = er_bool(r)
	sd.bit_backing = er_id(r)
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
		append_fast(&params, v)
	}
	pd.params = params
	n_returns := er_count(r)
	returns := make([dynamic]ID, 0, n_returns)
	for _ in 0 ..< n_returns {
		v := er_id(r)
		if r.err != .None {
			break
		}
		append_fast(&returns, v)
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
	pd.is_never = er_bool(r)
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
		append_fast(&variants, v)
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
er_map_string_id :: proc(r: ^Export_Reader, dst: ^map[string]ID) {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_string(r)
		v := er_id(r)
		if r.err != .None {
			return
		}
		if _, ok := dst[k]; !ok {
			dst[k] = v
		}
	}
}

@(private)
er_map_id_id :: proc(r: ^Export_Reader, dst: ^map[ID]ID) {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_id(r)
		v := er_id(r)
		if r.err != .None {
			return
		}
		if _, ok := dst[k]; !ok {
			dst[k] = v
		}
	}
}

@(private)
er_map_int_id :: proc(r: ^Export_Reader, dst: ^map[int]ID) {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_int(r)
		v := er_id(r)
		if r.err != .None {
			return
		}
		if _, ok := dst[k]; !ok {
			dst[k] = v
		}
	}
}

@(private)
er_map_string_int :: proc(r: ^Export_Reader, dst: ^map[string]int) {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_string(r)
		v := er_int(r)
		if r.err != .None {
			return
		}
		if _, ok := dst[k]; !ok {
			dst[k] = v
		}
	}
}

@(private)
er_map_string_string :: proc(r: ^Export_Reader, dst: ^map[string]string) {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_string(r)
		v := er_string(r)
		if r.err != .None {
			return
		}
		if _, ok := dst[k]; !ok {
			dst[k] = v
		}
	}
}

@(private)
er_map_string_u64 :: proc(r: ^Export_Reader, dst: ^map[string]u64) {
	n := er_count(r)
	for _ in 0 ..< n {
		k := er_string(r)
		v := er_u64(r)
		if r.err != .None {
			return
		}
		if _, ok := dst[k]; !ok {
			dst[k] = v
		}
	}
}

@(private)
er_map_id_members :: proc(r: ^Export_Reader, dst: ^map[ID][]Anon_Enum_Member) {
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
			return
		}
		if _, ok := dst[k]; !ok {
			dst[k] = members
		} else {
			delete(members)
		}
	}
}

// ---------------------------------------------------------------------------
// Merge
// ---------------------------------------------------------------------------

@(private)
import_nominal_name :: proc(st: ^Import_State, i: int) -> string {
	src := st.data.infos[i]
	if src.name == "" {
		return ""
	}
	if id, ok := st.data.maps.named_ids[src.name]; ok && id == ID(i) {
		return src.name
	}
	if id, ok := st.data.maps.aliases[src.name]; ok && id == ID(i) {
		return src.name
	}
	return ""
}

// A name hit is only reused when the existing type is compatible: never let a
// generated name (e.g. a second "map_entry") alias an unrelated type.
@(private)
import_reuse_compatible :: proc(st: ^Import_State, i: int, existing: ID) -> bool {
	if existing <= 0 || existing >= ID(len(st.t.infos)) {
		return false
	}
	src := st.data.infos[i]
	dst := st.t.infos[existing]
	if dst.kind != src.kind || dst.is_enum != src.is_enum || dst.is_distinct != src.is_distinct {
		return false
	}
	#partial switch src.kind {
	case .Struct:
		if src.struct_index < 0 || src.struct_index >= len(st.data.structs) ||
		   dst.struct_index < 0 || dst.struct_index >= len(st.t.structs) {
			return false
		}
		ss := st.data.structs[src.struct_index]
		dd := st.t.structs[dst.struct_index]
		return len(ss.fields) == len(dd.fields) && ss.size == dd.size && ss.align == dd.align
	case .Union:
		if src.union_index < 0 || src.union_index >= len(st.data.unions) ||
		   dst.union_index < 0 || dst.union_index >= len(st.t.unions) {
			return false
		}
		su := st.data.unions[src.union_index]
		du := st.t.unions[dst.union_index]
		return len(su.variants) == len(du.variants) && su.size == du.size
	}
	return true
}

@(private)
import_append_info :: proc(st: ^Import_State, i: int) -> ID {
	src := st.data.infos[i]
	info := src
	info.name = strings.clone(src.name)
	info.owns_name = true
	append_fast(&st.t.infos, info)
	append_fast(&st.new_nodes, i)
	return ID(len(st.t.infos) - 1)
}

@(private)
import_struct_side :: proc(st: ^Import_State, src_index: int) -> int {
	if src_index < 0 || src_index >= len(st.data.structs) {
		st.err = .Corrupt
		return -1
	}
	if st.struct_remap[src_index] >= 0 {
		return st.struct_remap[src_index]
	}
	ss := st.data.structs[src_index]
	sd := ss
	sd.fields = make([dynamic]Field, len(ss.fields))
	for f, i in ss.fields {
		sd.fields[i] = Field{
			name       = strings.clone(f.name),
			type       = f.type,
			offset     = f.offset,
			bit_offset = f.bit_offset,
			bit_width  = f.bit_width,
			is_using   = f.is_using,
			is_subtype = f.is_subtype,
			tag        = strings.clone(f.tag),
		}
	}
	append_fast(&st.t.structs, sd)
	dst := len(st.t.structs) - 1
	st.struct_remap[src_index] = dst
	append_fast(&st.pending_structs, src_index)
	return dst
}

@(private)
import_union_side :: proc(st: ^Import_State, src_index: int) -> int {
	if src_index < 0 || src_index >= len(st.data.unions) {
		st.err = .Corrupt
		return -1
	}
	if st.union_remap[src_index] >= 0 {
		return st.union_remap[src_index]
	}
	su := st.data.unions[src_index]
	ud := su
	ud.variants = make([dynamic]ID, len(su.variants))
	for v, i in su.variants {
		ud.variants[i] = v
	}
	append_fast(&st.t.unions, ud)
	dst := len(st.t.unions) - 1
	st.union_remap[src_index] = dst
	append_fast(&st.pending_unions, src_index)
	return dst
}

@(private)
proc_signature_equal :: proc(epd: ^Proc_Data, params, returns: []ID, src: Proc_Data, variadic_elem: ID) -> bool {
	if epd.is_never != src.is_never || epd.is_variadic != src.is_variadic || epd.is_contextless != src.is_contextless ||
	   epd.variadic_elem != variadic_elem || epd.variadic_index != src.variadic_index ||
	   len(epd.params) != len(params) || len(epd.returns) != len(returns) {
		return false
	}
	for v, i in params {
		if epd.params[i] != v {
			return false
		}
	}
	for v, i in returns {
		if epd.returns[i] != v {
			return false
		}
	}
	return true
}

@(private)
import_materialize_proc :: proc(st: ^Import_State, i: int) -> ID {
	src := st.data.infos[i]
	pd_idx := src.proc_index
	if pd_idx < 0 || pd_idx >= len(st.data.procs) {
		st.err = .Corrupt
		return INVALID
	}
	if st.proc_remap[pd_idx] < 0 {
		if st.proc_visiting[pd_idx] {
			// Self-referential procedure types are not supported yet.
			st.err = .Corrupt
			return INVALID
		}
		st.proc_visiting[pd_idx] = true
		pd := st.data.procs[pd_idx]
		params := make([dynamic]ID, len(pd.params))
		for v, j in pd.params {
			params[j] = import_resolve(st, int(v))
		}
		returns := make([dynamic]ID, len(pd.returns))
		for v, j in pd.returns {
			returns[j] = import_resolve(st, int(v))
		}
		variadic_elem := INVALID
		if pd.variadic_elem != INVALID {
			variadic_elem = import_resolve(st, int(pd.variadic_elem))
		}
		matched := -1
		for pid in st.t.proc_infos {
			if pid <= 0 || pid >= ID(len(st.t.infos)) {
				continue
			}
			inf := st.t.infos[pid]
			if inf.kind != .Procedure || inf.proc_index < 0 || inf.proc_index >= len(st.t.proc_types) {
				continue
			}
			epd := st.t.proc_types[inf.proc_index]
			if proc_signature_equal(&epd, params[:], returns[:], pd, variadic_elem) {
				matched = inf.proc_index
				if len(epd.param_names) == 0 && len(pd.param_names) > 0 {
					names := make([]string, len(pd.param_names))
					for s, j in pd.param_names {
						names[j] = strings.clone(s)
					}
					st.t.proc_types[inf.proc_index].param_names = names
				}
				break
			}
		}
		if matched < 0 {
			npd: Proc_Data
			npd.params = params
			npd.returns = returns
			npd.is_never = pd.is_never
			npd.is_variadic = pd.is_variadic
			npd.is_contextless = pd.is_contextless
			npd.variadic_elem = variadic_elem
			npd.variadic_index = pd.variadic_index
			if len(pd.param_names) > 0 {
				names := make([]string, len(pd.param_names))
				for s, j in pd.param_names {
					names[j] = strings.clone(s)
				}
				npd.param_names = names
			}
			append_fast(&st.t.proc_types, npd)
			matched = len(st.t.proc_types) - 1
			append_fast(&st.t.infos, Info{kind = .Procedure, size = 8, align = 8, name = "proc", proc_index = matched})
			append_fast(&st.t.proc_infos, ID(len(st.t.infos) - 1))
		} else {
			delete(params)
			delete(returns)
		}
		st.proc_remap[pd_idx] = matched
		st.proc_visiting[pd_idx] = false
	}
	pi := st.proc_remap[pd_idx]
	if pi < 0 {
		st.err = .Corrupt
		return INVALID
	}
	if import_nominal_name(st, i) != "" {
		id := import_append_info(st, i)
		st.t.infos[id].proc_index = pi
		append_fast(&st.t.proc_infos, id)
		return id
	}
	for pid in st.t.proc_infos {
		if st.t.infos[pid].proc_index == pi && st.t.infos[pid].name == "proc" {
			return pid
		}
	}
	st.err = .Corrupt
	return INVALID
}

@(private)
import_materialize :: proc(st: ^Import_State, i: int) -> ID {
	src := st.data.infos[i]
	#partial switch src.kind {
	case .Pointer:
		e := import_resolve(st, int(src.elem))
		if existing, ok := st.t.pointer_ids[e]; ok {
			return existing
		}
		id := import_append_info(st, i)
		st.t.pointer_ids[e] = id
		return id
	case .Multi_Pointer:
		e := import_resolve(st, int(src.elem))
		if existing, ok := st.t.multi_pointer_ids[e]; ok {
			return existing
		}
		id := import_append_info(st, i)
		st.t.multi_pointer_ids[e] = id
		return id
	case .Slice:
		e := import_resolve(st, int(src.elem))
		if existing, ok := st.t.slice_ids[e]; ok {
			return existing
		}
		id := import_append_info(st, i)
		st.t.slice_ids[e] = id
		return id
	case .Dynamic:
		e := import_resolve(st, int(src.elem))
		if src.is_fixed_cap {
			for j in 0 ..< len(st.t.infos) {
				inf := st.t.infos[j]
				if inf.kind == .Dynamic && inf.is_fixed_cap && inf.elem == e && inf.array_len == src.array_len {
					return ID(j)
				}
			}
			return import_append_info(st, i)
		}
		if existing, ok := st.t.dynamic_ids[e]; ok {
			return existing
		}
		id := import_append_info(st, i)
		st.t.dynamic_ids[e] = id
		return id
	case .Array:
		e := import_resolve(st, int(src.elem))
		if src.key_elem != INVALID {
			idx := import_resolve(st, int(src.key_elem))
			akey := (i64(e) << 32) | (i64(idx) & 0xffffffff)
			if src.is_sparse {
				akey |= i64(1) << 62
			}
			if existing, ok := st.t.enum_array_ids[int(akey)]; ok {
				return existing
			}
			id := import_append_info(st, i)
			st.t.enum_array_ids[int(akey)] = id
			return id
		}
		akey := int((i64(e) << 32) | (i64(src.array_len) & 0xffffffff))
		if existing, ok := st.t.array_ids[akey]; ok {
			return existing
		}
		id := import_append_info(st, i)
		st.t.array_ids[akey] = id
		return id
	case .Map:
		k := import_resolve(st, int(src.key_elem))
		v := import_resolve(st, int(src.elem))
		mkey := int((i64(k) << 32) | (i64(v) & 0xffffffff))
		if existing, ok := st.t.map_ids[mkey]; ok {
			return existing
		}
		id := import_append_info(st, i)
		st.t.map_ids[mkey] = id
		return id
	case .Bit_Set:
		e := import_resolve(st, int(src.elem))
		under := INVALID
		if src.key_elem != INVALID {
			under = import_resolve(st, int(src.key_elem))
		}
		key := fmt.aprintf("%d/%d/%d/%d/%d", e, src.array_len, src.bitset_lower, src.bitset_upper, under)
		// Only nodes the source interned take part in structural identity:
		// a named bit set with the same shape as an anonymous one is a
		// distinct type.
		interned := false
		if v, ok := st.data.maps.bit_set_ids[key]; ok && v == ID(i) {
			interned = true
		}
		if interned {
			if existing, ok := st.t.bit_set_ids[key]; ok {
				delete(key)
				return existing
			}
		}
		id := import_append_info(st, i)
		if interned {
			st.t.bit_set_ids[key] = id
		} else {
			delete(key)
		}
		return id
	case .Simd:
		e := import_resolve(st, int(src.elem))
		skey := int((i64(e) << 32) | (i64(src.array_len) & 0xffffffff))
		interned := false
		if v, ok := st.data.maps.simd_ids[skey]; ok && v == ID(i) {
			interned = true
		}
		if interned {
			if existing, ok := st.t.simd_ids[skey]; ok {
				return existing
			}
		}
		id := import_append_info(st, i)
		if interned {
			st.t.simd_ids[skey] = id
		}
		return id
	case .Matrix:
		e := import_resolve(st, int(src.elem))
		key := fmt.aprintf("%d/%d/%d/%v", int(e), src.mat_rows, src.mat_cols, src.mat_row_major)
		if existing, ok := st.t.matrix_ids[key]; ok {
			delete(key)
			return existing
		}
		id := import_append_info(st, i)
		st.t.matrix_ids[key] = id
		return id
	case .Procedure:
		return import_materialize_proc(st, i)
	case .Struct:
		id := import_append_info(st, i)
		register_named_type(st.t, st.t.infos[id].name, id)
		dst := import_struct_side(st, src.struct_index)
		if dst < 0 {
			return INVALID
		}
		st.t.infos[id].struct_index = dst
		return id
	case .Union:
		id := import_append_info(st, i)
		register_named_type(st.t, st.t.infos[id].name, id)
		dst := import_union_side(st, src.union_index)
		if dst < 0 {
			return INVALID
		}
		st.t.infos[id].union_index = dst
		return id
	case .Soa_Pointer:
		e := import_resolve(st, int(src.elem))
		for j in 0 ..< len(st.t.infos) {
			inf := st.t.infos[j]
			if inf.kind == .Soa_Pointer && inf.elem == e {
				return ID(j)
			}
		}
		return import_append_info(st, i)
	case .Soa:
		e := import_resolve(st, int(src.elem))
		for j in 0 ..< len(st.t.infos) {
			inf := st.t.infos[j]
			if inf.kind == .Soa && inf.elem == e && inf.soa_kind == src.soa_kind && inf.array_len == src.array_len {
				return ID(j)
			}
		}
		id := import_append_info(st, i)
		dst := import_struct_side(st, src.struct_index)
		if dst < 0 {
			return INVALID
		}
		st.t.infos[id].struct_index = dst
		return id
	}
	return import_append_info(st, i)
}

@(private)
import_resolve :: proc(st: ^Import_State, i: int) -> ID {
	if st.err != .None {
		return INVALID
	}
	if i < 0 || i >= len(st.data.infos) {
		st.err = .Corrupt
		return INVALID
	}
	if st.state[i] == 2 {
		return st.remap[i]
	}
	if st.state[i] == 1 {
		// A cycle that never reached an aggregate placeholder or a named
		// anchor: the interface is malformed (or a self-referential proc type,
		// which is not supported yet).
		st.err = .Corrupt
		return INVALID
	}
	st.state[i] = 1
	id := INVALID
	if name := import_nominal_name(st, i); name != "" {
		if existing := find_named_exact(st.t, name); existing != INVALID && existing > 0 {
			if import_reuse_compatible(st, i, existing) {
				id = existing
			}
		}
	}
	if id == INVALID {
		id = import_materialize(st, i)
	}
	if id == INVALID {
		if st.err == .None {
			st.err = .Corrupt
		}
		return INVALID
	}
	st.remap[i] = id
	st.state[i] = 2
	return id
}

@(private)
import_patch :: proc(st: ^Import_State) {
	pi := 0
	for pi < len(st.pending_structs) {
		si := st.pending_structs[pi]
		pi += 1
		dsti := st.struct_remap[si]
		for fj in 0 ..< len(st.t.structs[dsti].fields) {
			st.t.structs[dsti].fields[fj].type = import_resolve(st, int(st.data.structs[si].fields[fj].type))
			if st.err != .None {
				return
			}
		}
	}
	pi = 0
	for pi < len(st.pending_unions) {
		ui := st.pending_unions[pi]
		pi += 1
		dsti := st.union_remap[ui]
		for vj in 0 ..< len(st.t.unions[dsti].variants) {
			st.t.unions[dsti].variants[vj] = import_resolve(st, int(st.data.unions[ui].variants[vj]))
			if st.err != .None {
				return
			}
		}
	}
	ni := 0
	for ni < len(st.new_nodes) {
		i := st.new_nodes[ni]
		ni += 1
		info := &st.t.infos[st.remap[i]]
		src := st.data.infos[i]
		if src.elem != INVALID {
			info.elem = import_resolve(st, int(src.elem))
		}
		if src.key_elem != INVALID {
			info.key_elem = import_resolve(st, int(src.key_elem))
		}
		if src.map_entry != INVALID {
			info.map_entry = import_resolve(st, int(src.map_entry))
		}
		if src.struct_index >= 0 && src.struct_index < len(st.struct_remap) {
			if st.struct_remap[src.struct_index] < 0 && st.struct_owner[src.struct_index] >= 0 {
				_ = import_resolve(st, st.struct_owner[src.struct_index])
			}
			if st.struct_remap[src.struct_index] >= 0 {
				info.struct_index = st.struct_remap[src.struct_index]
			}
		}
		if src.union_index >= 0 && src.union_index < len(st.union_remap) {
			if st.union_remap[src.union_index] < 0 && st.union_owner[src.union_index] >= 0 {
				_ = import_resolve(st, st.union_owner[src.union_index])
			}
			if st.union_remap[src.union_index] >= 0 {
				info.union_index = st.union_remap[src.union_index]
			}
		}
		if src.kind != .Procedure && src.proc_index > 0 && src.proc_index < len(st.proc_remap) {
			if st.proc_remap[src.proc_index] < 0 && st.proc_owner[src.proc_index] >= 0 {
				_ = import_resolve(st, st.proc_owner[src.proc_index])
			}
			if st.proc_remap[src.proc_index] >= 0 {
				info.proc_index = st.proc_remap[src.proc_index]
			}
		}
		if st.err != .None {
			return
		}
	}
}

// ---------------------------------------------------------------------------
// Map merge
// ---------------------------------------------------------------------------

@(private)
remap_id :: proc(v: ID, remap: []ID) -> ID {
	if v < 0 {
		// Suffix-name ambiguity sentinel.
		return v
	}
	if int(v) < len(remap) && remap[v] != INVALID {
		return remap[v]
	}
	return INVALID
}

// restore_map_string_id replaces dst with src (IDs relocated), unlike the
// merge importer which must keep the target's existing entries.
@(private)
restore_map_string_id :: proc(dst: ^map[string]ID, src: map[string]ID, remap: []ID) {
	delete(dst^)
	dst^ = make(map[string]ID, len(src))
	for k, v in src {
		dst^[strings.clone(k)] = remap_id(v, remap)
	}
}

@(private)
merge_map_string_id :: proc(dst: ^map[string]ID, src: map[string]ID, remap: []ID) -> bool {
	for k, v in src {
		mapped := remap_id(v, remap)
		if existing, ok := dst[k]; ok {
			if existing != mapped {
				return false
			}
		} else {
			dst[strings.clone(k)] = mapped
		}
	}
	return true
}

@(private)
merge_map_string_int :: proc(dst: ^map[string]int, src: map[string]int) -> bool {
	for k, v in src {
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
merge_map_string_string :: proc(dst: ^map[string]string, src: map[string]string) -> bool {
	for k, v in src {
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
merge_enum_member_values :: proc(t: ^Table, src: map[string]u64) -> bool {
	for k, v in src {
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
merge_anon_enum_members :: proc(dst: ^map[ID][]Anon_Enum_Member, src: map[ID][]Anon_Enum_Member, remap: []ID) -> bool {
	for k, members in src {
		mapped := remap_id(k, remap)
		if mapped == INVALID {
			return false
		}
		if existing, ok := dst[mapped]; ok {
			if len(existing) != len(members) {
				return false
			}
			for i in 0 ..< len(members) {
				if existing[i].name != members[i].name || existing[i].value != members[i].value {
					return false
				}
			}
		} else {
			copied := make([]Anon_Enum_Member, len(members))
			for m, i in members {
				copied[i] = Anon_Enum_Member{name = strings.clone(m.name), value = m.value}
			}
			dst[mapped] = copied
		}
	}
	return true
}

@(private)
import_merge_maps :: proc(st: ^Import_State, exact: bool = false) -> bool {
	t := st.t
	m := &st.data.maps
	if exact {
		// Exact restore: the payload is the complete map state of the source
		// table, including sentinel values (-1 for ambiguous names) that a
		// merge would refuse to reconcile with the builtin prefix.
		restore_map_string_id(&t.aliases, m.aliases, st.remap)
		restore_map_string_id(&t.named_ids, m.named_ids, st.remap)
		invalidate_nominal_names(t)
		restore_map_string_id(&t.suffix_ids, m.suffix_ids, st.remap)
		name_index_invalidate(t)
		restore_map_string_id(&t.anon_struct_shapes, m.anon_struct_shapes, st.remap)
	} else {
		if !merge_map_string_id(&t.aliases, m.aliases, st.remap) { return false }
		if !merge_map_string_id(&t.named_ids, m.named_ids, st.remap) { return false }
		invalidate_nominal_names(t)
		if !merge_map_string_id(&t.suffix_ids, m.suffix_ids, st.remap) { return false }
		name_index_invalidate(t)
		if !merge_map_string_id(&t.anon_struct_shapes, m.anon_struct_shapes, st.remap) { return false }
	}
	if !merge_map_string_int(&t.array_len_consts, m.array_len_consts) { return false }
	if !merge_map_string_int(&t.const_array_lens, m.const_array_lens) { return false }
	if !merge_map_string_string(&t.string_consts, m.string_consts) { return false }
	if !merge_enum_member_values(t, m.enum_member_values) { return false }
	if !merge_anon_enum_members(&t.anon_enum_members, m.anon_enum_members, st.remap) { return false }
	for pos, i in st.data.positions {
		if i < len(t.missing_member_positions) {
			if t.missing_member_positions[i] != pos {
				return false
			}
		} else {
			append_fast(&t.missing_member_positions, pos)
		}
	}
	return true
}

// import_identity restores a complete exported table verbatim into a
// pristine (builtin-prefix-only) table: every source info keeps its ID, no
// composite collapsing/shifting happens, and the intern maps are restored
// wholesale. Session restore requires this: checked trees store type IDs
// from the source table, so any ID shift would silently repoint them.
@(private)
import_identity :: proc(t: ^Table, dm: ^Import_Data, bp: ^Builtin_Prefix) -> Export_Error {
	st: Import_State
	st.t = t
	st.data = dm
	st.base_infos = bp.infos
	st.remap = make([]ID, len(dm.infos))
	defer delete(st.remap)
	for i in 0 ..< len(dm.infos) {
		st.remap[i] = ID(i)
	}
	for i in bp.infos ..< len(dm.infos) {
		src := dm.infos[i]
		info := src
		info.name = strings.clone(src.name)
		info.owns_name = true
		append_fast(&t.infos, info)
	}
	for si in bp.structs ..< len(dm.structs) {
		ss := dm.structs[si]
		sd := ss
		sd.fields = make([dynamic]Field, len(ss.fields))
		for f, j in ss.fields {
			sd.fields[j] = Field{
				name       = strings.clone(f.name),
				type       = f.type,
				offset     = f.offset,
				bit_offset = f.bit_offset,
				bit_width  = f.bit_width,
				is_using   = f.is_using,
				is_subtype = f.is_subtype,
				tag        = strings.clone(f.tag),
			}
		}
		append_fast(&t.structs, sd)
	}
	for ui in bp.unions ..< len(dm.unions) {
		su := dm.unions[ui]
		ud := su
		ud.variants = make([dynamic]ID, len(su.variants))
		for v, j in su.variants {
			ud.variants[j] = v
		}
		append_fast(&t.unions, ud)
	}
	for pi in bp.procs ..< len(dm.procs) {
		pd := dm.procs[pi]
		nd := pd
		nd.params = make([dynamic]ID, len(pd.params))
		for v, j in pd.params {
			nd.params[j] = v
		}
		nd.returns = make([dynamic]ID, len(pd.returns))
		for v, j in pd.returns {
			nd.returns[j] = v
		}
		if len(pd.param_names) > 0 {
			nd.param_names = make([]string, len(pd.param_names))
			for sname, j in pd.param_names {
				nd.param_names[j] = strings.clone(sname)
			}
		}
		nd.defaults = nil
		append_fast(&t.proc_types, nd)
	}
	n_pi0 := len(t.proc_infos)
	for pid in dm.proc_infos[n_pi0:] {
		append_fast(&t.proc_infos, pid)
	}
	// Intern maps are restored wholesale, dropping entries whose value is
	// not a valid info index: a heavily mutated source table can contain
	// dangling entries (values past the end of infos) that are unreachable
	// by lookup in the source but would become findable here and poison
	// later interning. Dropped entries are simply re-interned on demand.
	restore_map_id_id(&t.pointer_ids, dm.maps.pointer_ids, len(dm.infos))
	restore_map_id_id(&t.multi_pointer_ids, dm.maps.multi_pointer_ids, len(dm.infos))
	restore_map_id_id(&t.slice_ids, dm.maps.slice_ids, len(dm.infos))
	restore_map_id_id(&t.dynamic_ids, dm.maps.dynamic_ids, len(dm.infos))
	restore_map_int_id(&t.array_ids, dm.maps.array_ids, len(dm.infos))
	restore_map_int_id(&t.enum_array_ids, dm.maps.enum_array_ids, len(dm.infos))
	restore_map_string_id(&t.bit_set_ids, dm.maps.bit_set_ids, st.remap)
	restore_map_int_id(&t.simd_ids, dm.maps.simd_ids, len(dm.infos))
	restore_map_string_id(&t.matrix_ids, dm.maps.matrix_ids, st.remap)
	restore_map_int_id(&t.map_ids, dm.maps.map_ids, len(dm.infos))
	if !import_merge_maps(&st, true) {
		return .Prefix_Mismatch
	}
	return .None
}

@(private)
restore_map_id_id :: proc(dst: ^map[ID]ID, src: map[ID]ID, n_infos: int) {
	delete(dst^)
	dst^ = make(map[ID]ID, len(src))
	for k, v in src {
		if v >= 0 && int(v) < n_infos {
			dst^[k] = v
		}
	}
}

@(private)
restore_map_int_id :: proc(dst: ^map[int]ID, src: map[int]ID, n_infos: int) {
	delete(dst^)
	dst^ = make(map[int]ID, len(src))
	for k, v in src {
		if v >= 0 && int(v) < n_infos {
			dst^[k] = v
		}
	}
}

// import_table merges export data into t. t must contain the builtin prefix
// (any table_init table does); everything beyond it is merged by identity:
// named types are reused by name, composites by interning, aggregates are
// patched after materialization. Importing the same data twice is idempotent.
// All imported strings are copied, so the input buffer may be freed.
import_table :: proc(t: ^Table, data: []u8, exact_maps: bool = false, identity: bool = false) -> Export_Error {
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

	dm: Import_Data
	defer import_data_destroy(&dm)

	n_infos := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	for _ in 0 ..< n_infos {
		append_fast(&dm.infos, er_info(&r))
		if er_failed(&r) {
			return r.err
		}
	}
	n_structs := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	for _ in 0 ..< n_structs {
		append_fast(&dm.structs, er_struct_data(&r))
		if er_failed(&r) {
			return r.err
		}
	}
	n_procs := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	for _ in 0 ..< n_procs {
		append_fast(&dm.procs, er_proc_data(&r))
		if er_failed(&r) {
			return r.err
		}
	}
	n_unions := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	for _ in 0 ..< n_unions {
		append_fast(&dm.unions, er_union_data(&r))
		if er_failed(&r) {
			return r.err
		}
	}
	n_proc_infos := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	for _ in 0 ..< n_proc_infos {
		append_fast(&dm.proc_infos, er_id(&r))
		if er_failed(&r) {
			return r.err
		}
	}

	dm.maps.aliases = make(map[string]ID)
	dm.maps.named_ids = make(map[string]ID)
	dm.maps.suffix_ids = make(map[string]ID)
	dm.maps.anon_struct_shapes = make(map[string]ID)
	dm.maps.array_len_consts = make(map[string]int)
	dm.maps.const_array_lens = make(map[string]int)
	dm.maps.string_consts = make(map[string]string)
	dm.maps.enum_member_values = make(map[string]u64)
	dm.maps.anon_enum_members = make(map[ID][]Anon_Enum_Member)
	er_map_string_id(&r, &dm.maps.aliases)
	er_map_string_id(&r, &dm.maps.named_ids)
	er_map_string_id(&r, &dm.maps.suffix_ids)
	er_map_id_id(&r, &dm.maps.pointer_ids)
	er_map_id_id(&r, &dm.maps.multi_pointer_ids)
	er_map_id_id(&r, &dm.maps.slice_ids)
	er_map_id_id(&r, &dm.maps.dynamic_ids)
	er_map_int_id(&r, &dm.maps.array_ids)
	er_map_int_id(&r, &dm.maps.enum_array_ids)
	er_map_string_id(&r, &dm.maps.bit_set_ids)
	er_map_int_id(&r, &dm.maps.simd_ids)
	er_map_string_id(&r, &dm.maps.matrix_ids)
	er_map_int_id(&r, &dm.maps.map_ids)
	er_map_string_id(&r, &dm.maps.anon_struct_shapes)
	er_map_string_int(&r, &dm.maps.array_len_consts)
	er_map_string_int(&r, &dm.maps.const_array_lens)
	er_map_string_string(&r, &dm.maps.string_consts)
	er_map_string_u64(&r, &dm.maps.enum_member_values)
	er_map_id_members(&r, &dm.maps.anon_enum_members)
	if er_failed(&r) {
		return r.err
	}
	n_positions := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	for _ in 0 ..< n_positions {
		append_fast(&dm.positions, er_int(&r))
		if er_failed(&r) {
			return r.err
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
	return import_merge(t, &dm, exact_maps, identity)
}

@(private)
import_merge :: proc(t: ^Table, dm: ^Import_Data, exact_maps: bool = false, identity: bool = false) -> Export_Error {
	bp := builtin_prefix()
	if len(t.infos) < bp.infos || len(dm.infos) < bp.infos {
		return .Prefix_Mismatch
	}
	for i in 0 ..< bp.infos {
		if !info_semantically_equal(dm.infos[i], t.infos[i]) {
			return .Prefix_Mismatch
		}
	}
	if len(dm.structs) < bp.structs || len(t.structs) < bp.structs ||
	   len(dm.procs) < bp.procs || len(t.proc_types) < bp.procs ||
	   len(dm.unions) < bp.unions || len(t.unions) < bp.unions {
		return .Prefix_Mismatch
	}
	for i in 0 ..< bp.structs {
		if !struct_data_equal(dm.structs[i], t.structs[i]) {
			return .Prefix_Mismatch
		}
	}
	for i in 0 ..< bp.procs {
		if !proc_data_equal(dm.procs[i], t.proc_types[i]) {
			return .Prefix_Mismatch
		}
	}
	for i in 0 ..< bp.unions {
		if !union_data_equal(dm.unions[i], t.unions[i]) {
			return .Prefix_Mismatch
		}
	}

	if identity && len(t.infos) == bp.infos && len(t.structs) == bp.structs &&
	   len(t.proc_types) == bp.procs && len(t.unions) == bp.unions {
		return import_identity(t, dm, &bp)
	}

	st: Import_State
	st.t = t
	st.data = dm
	st.base_infos = bp.infos
	st.remap = make([]ID, len(dm.infos))
	st.state = make([]u8, len(dm.infos))
	defer {
		delete(st.remap)
		delete(st.state)
		delete(st.struct_remap)
		delete(st.union_remap)
		delete(st.proc_remap)
		delete(st.proc_visiting)
		delete(st.struct_owner)
		delete(st.union_owner)
		delete(st.proc_owner)
		delete(st.pending_structs)
		delete(st.pending_unions)
		delete(st.new_nodes)
	}
	st.struct_remap = make([]int, len(dm.structs))
	st.union_remap = make([]int, len(dm.unions))
	st.proc_remap = make([]int, len(dm.procs))
	st.proc_visiting = make([]bool, len(dm.procs))
	for i in 0 ..< len(st.struct_remap) { st.struct_remap[i] = -1 }
	for i in 0 ..< len(st.union_remap) { st.union_remap[i] = -1 }
	for i in 0 ..< len(st.proc_remap) { st.proc_remap[i] = -1 }

	st.struct_owner = make([]int, len(dm.structs))
	st.union_owner = make([]int, len(dm.unions))
	st.proc_owner = make([]int, len(dm.procs))
	for i in 0 ..< len(st.struct_owner) { st.struct_owner[i] = -1 }
	for i in 0 ..< len(st.union_owner) { st.union_owner[i] = -1 }
	for i in 0 ..< len(st.proc_owner) { st.proc_owner[i] = -1 }
	for info, i in dm.infos {
		if info.struct_index >= 0 && info.struct_index < len(st.struct_owner) && st.struct_owner[info.struct_index] < 0 {
			st.struct_owner[info.struct_index] = i
		}
		if info.union_index >= 0 && info.union_index < len(st.union_owner) && st.union_owner[info.union_index] < 0 {
			st.union_owner[info.union_index] = i
		}
		if info.proc_index >= 0 && info.proc_index < len(st.proc_owner) && st.proc_owner[info.proc_index] < 0 {
			st.proc_owner[info.proc_index] = i
		}
	}

	for i in 0 ..< bp.infos {
		st.remap[i] = ID(i)
		st.state[i] = 2
	}
	for i in 0 ..< bp.structs { st.struct_remap[i] = i }
	for i in 0 ..< bp.unions { st.union_remap[i] = i }
	for i in 0 ..< bp.procs { st.proc_remap[i] = i }

	for i in bp.infos ..< len(dm.infos) {
		_ = import_resolve(&st, i)
		if st.err != .None {
			return st.err
		}
	}
	import_patch(&st)
	if st.err != .None {
		return st.err
	}
	if !import_merge_maps(&st, exact_maps) {
		return .Prefix_Mismatch
	}
	return .None
}

@(private)
import_data_destroy :: proc(dm: ^Import_Data) {
	for &sd in dm.structs {
		// Field names/tags alias the input buffer, which the caller owns.
		delete(sd.fields)
	}
	delete(dm.structs)
	for &pd in dm.procs {
		delete(pd.params)
		delete(pd.returns)
		delete(pd.param_names)
	}
	delete(dm.procs)
	for &ud in dm.unions {
		delete(ud.variants)
	}
	delete(dm.unions)
	delete(dm.infos)
	delete(dm.proc_infos)
	delete(dm.positions)
	m := &dm.maps
	if m.aliases != nil { delete(m.aliases) }
	if m.named_ids != nil { delete(m.named_ids) }
	if m.suffix_ids != nil { delete(m.suffix_ids) }
	if m.anon_struct_shapes != nil { delete(m.anon_struct_shapes) }
	if m.array_len_consts != nil { delete(m.array_len_consts) }
	if m.const_array_lens != nil { delete(m.const_array_lens) }
	if m.string_consts != nil { delete(m.string_consts) }
	if m.enum_member_values != nil { delete(m.enum_member_values) }
	if m.anon_enum_members != nil {
		for _, members in m.anon_enum_members {
			delete(members)
		}
		delete(m.anon_enum_members)
	}
}
