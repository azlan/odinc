// Package interface capture (docs/export_data_design.md, S2).
//
// A package interface is a set of self-contained type records plus the
// package's name/constant tables. Every type reference is either
//   - a builtin ID (the table_init prefix is process-stable), or
//   - a canonical key (src/types/key.odin), resolved against the records of
//     this interface first and then against the importing table.
//
// Records are written as "recipes": the properties of one type together with
// its kind-specific payload (struct fields, union variants, procedure
// signature), never a raw table ID or a side-table index. Import replays the
// same constructors the checker uses, so the importing table's interning
// decides identity: a type that already exists is reused, a missing one is
// created.
//
// This is a delta format: interface_export(t, keep) writes only the selected
// nodes, and out-of-delta references become keys. It is versioned and
// flag-gated like the full-table export.

package types

import "core:fmt"
import "core:slice"
import "core:strings"

INTERFACE_FORMAT_VERSION :: u16(2)
INTERFACE_FLAG_DELTA :: u16(1)

@(private)
Ref_Kind :: enum u8 {
	ID,  // builtin prefix ID
	Key, // canonical type key
}

@(private)
Ref :: struct {
	kind: Ref_Kind,
	id:   ID,
	key:  string,
}

@(private)
Record :: struct {
	key:      string,
	kind:     Kind,
	info:     Info, // scalar properties; elem/key_elem are in the refs below
	elem:     Ref,
	key_elem: Ref,
	payload:  Payload,
}

@(private)
Payload :: struct {
	kind:        u8, // 0 none, 1 struct, 2 union, 3 proc
	fields:      [dynamic]Field_Record,
	variants:    [dynamic]Ref,
	params:      [dynamic]Ref,
	returns:     [dynamic]Ref,
	param_names: []string,
	// struct / union properties
	size:           int,
	align:          int,
	complete:       bool,
	is_raw_union:   bool,
	is_packed:      bool,
	align_override: int,
	data_size:      int,
	tag_offset:     int,
	tag_size:       int,
	no_nil:         bool,
	shared_nil:     bool,
	// procedure properties
	is_variadic:    bool,
	is_contextless: bool,
	variadic_elem:  Ref,
	variadic_index: int,
}

@(private)
Field_Record :: struct {
	name:       string,
	type:       Ref,
	offset:     int,
	is_using:   bool,
	is_subtype: bool,
	tag:        string,
}

// Interface_Enum is one enum's member list, carried because skipping an enum
// declaration also removes the sema-level enum info used for member lookup and
// bit_set sizing. Owned by the receiver (names are cloned).
Interface_Enum :: struct {
	id:      ID,
	members: []Anon_Enum_Member,
}

interface_enum_destroy :: proc(e: ^Interface_Enum) {
	for &m in e.members {
		delete(m.name)
	}
	delete(e.members)
	e^ = {}
}

// ---------------------------------------------------------------------------
// Reference writing / reading
// ---------------------------------------------------------------------------

@(private)
ew_ref :: proc(w: ^[dynamic]u8, t: ^Table, id: ID) {
	if id == INVALID {
		ew_u8(w, u8(Ref_Kind.ID))
		ew_u32(w, 0)
		return
	}
	if int(id) < builtin_prefix().infos {
		ew_u8(w, u8(Ref_Kind.ID))
		ew_u32(w, u32(id))
		return
	}
	key := type_key(t, id)
	defer delete(key)
	ew_u8(w, u8(Ref_Kind.Key))
	ew_string(w, key)
}

@(private)
er_ref :: proc(r: ^Export_Reader) -> Ref {
	ref: Ref
	kind := er_u8(r)
	if r.err != .None {
		return ref
	}
	if kind > u8(Ref_Kind.Key) {
		r.err = .Corrupt
		return ref
	}
	ref.kind = Ref_Kind(kind)
	if ref.kind == .ID {
		ref.id = er_id(r)
	} else {
		ref.key = er_string(r)
	}
	return ref
}

@(private)
ref_is_set :: proc(ref: Ref) -> bool {
	if ref.kind == .ID {
		return ref.id != INVALID
	}
	return true
}

// ---------------------------------------------------------------------------
// Export
// ---------------------------------------------------------------------------

@(private)
ew_info_scalars :: proc(w: ^[dynamic]u8, info: Info) {
	ew_int(w, info.size)
	ew_int(w, info.align)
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
	ew_bool(w, info.is_enum)
	ew_bool(w, info.is_distinct)
	ew_bool(w, info.is_rune)
	ew_u8(w, info.endian)
}

@(private)
er_info_scalars :: proc(r: ^Export_Reader) -> Info {
	info: Info
	info.size = er_int(r)
	info.align = er_int(r)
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
	info.is_enum = er_bool(r)
	info.is_distinct = er_bool(r)
	info.is_rune = er_bool(r)
	info.endian = er_u8(r)
	return info
}

@(private)
ew_record :: proc(w: ^[dynamic]u8, t: ^Table, id: ID) {
	info := info_of(t, id)
	key := type_key(t, id)
	defer delete(key)
	ew_string(w, key)
	ew_u8(w, u8(info.kind))
	ew_info_scalars(w, info^)
	ew_ref(w, t, info.elem)
	ew_ref(w, t, info.key_elem)
	payload_kind: u8 = 0
	#partial switch info.kind {
	case .Struct:
		payload_kind = 1
	case .Union:
		payload_kind = 2
	case .Procedure:
		payload_kind = 3
	}
	ew_u8(w, payload_kind)
	switch payload_kind {
	case 1:
		sd := &t.structs[info.struct_index]
		ew_u32(w, u32(len(sd.fields)))
		for f in sd.fields {
			ew_string(w, f.name)
			ew_ref(w, t, f.type)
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
	case 2:
		ud := &t.unions[info.union_index]
		ew_u32(w, u32(len(ud.variants)))
		for v in ud.variants {
			ew_ref(w, t, v)
		}
		ew_int(w, ud.size)
		ew_int(w, ud.align)
		ew_int(w, ud.data_size)
		ew_int(w, ud.tag_offset)
		ew_int(w, ud.tag_size)
		ew_bool(w, ud.no_nil)
		ew_bool(w, ud.shared_nil)
		ew_bool(w, ud.complete)
	case 3:
		pd := &t.proc_types[info.proc_index]
		ew_u32(w, u32(len(pd.params)))
		for v in pd.params {
			ew_ref(w, t, v)
		}
		ew_u32(w, u32(len(pd.returns)))
		for v in pd.returns {
			ew_ref(w, t, v)
		}
		ew_u32(w, u32(len(pd.param_names)))
		for s in pd.param_names {
			ew_string(w, s)
		}
		ew_bool(w, pd.is_variadic)
		ew_bool(w, pd.is_contextless)
		ew_ref(w, t, pd.variadic_elem)
		ew_int(w, pd.variadic_index)
	}
}

// ew_name_map writes the entries whose type belongs to the interface (or to
// the builtin prefix), so one package's interface does not carry another's
// names.
@(private)
ew_name_map :: proc(w: ^[dynamic]u8, t: ^Table, m: map[string]ID, keep: []bool) {
	keys := make([dynamic]string, 0, len(m))
	defer delete(keys)
	builtin := builtin_prefix().infos
	for k, v in m {
		if int(v) < builtin {
			append(&keys, k)
		} else if int(v) < len(keep) && keep[v] {
			append(&keys, k)
		}
	}
	slice.sort(keys[:])
	ew_u32(w, u32(len(keys)))
	for k in keys {
		ew_string(w, k)
		ew_ref(w, t, m[k])
	}
}

@(private)
ew_int_map :: proc(w: ^[dynamic]u8, m: map[string]int) {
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
ew_string_map :: proc(w: ^[dynamic]u8, m: map[string]string) {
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
ew_u64_map :: proc(w: ^[dynamic]u8, m: map[string]u64) {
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

// interface_export writes the type records selected by keep (indexed by type
// ID) plus the package's name and constant tables. Builtin types are not
// written; references to them are stable IDs. Generic struct/union templates
// are AST-backed and not part of the type-table interface (instantiations are
// ordinary records); they are documented as an S3 item.
interface_export :: proc(t: ^Table, keep: []bool, enums: []Interface_Enum = nil) -> (data: []u8, err: Export_Error) {
	w: [dynamic]u8
	for b in EXPORT_MAGIC {
		append(&w, b)
	}
	ew_u16(&w, INTERFACE_FORMAT_VERSION)
	ew_u16(&w, INTERFACE_FLAG_DELTA)

	count := 0
	for i in 0 ..< len(t.infos) {
		if i < len(keep) && keep[i] {
			count += 1
		}
	}
	ew_u32(&w, u32(count))
	for i in 0 ..< len(t.infos) {
		if i < len(keep) && keep[i] {
			ew_record(&w, t, ID(i))
		}
	}

	ew_name_map(&w, t, t.aliases, keep)
	ew_name_map(&w, t, t.named_ids, keep)

	kept_enums := 0
	for e in enums {
		if e.id > 0 && int(e.id) < len(keep) && keep[e.id] {
			kept_enums += 1
		}
	}
	ew_u32(&w, u32(kept_enums))
	for e in enums {
		if !(e.id > 0 && int(e.id) < len(keep) && keep[e.id]) {
			continue
		}
		ew_ref(&w, t, e.id)
		ew_u32(&w, u32(len(e.members)))
		for m in e.members {
			ew_string(&w, m.name)
			ew_u64(&w, m.value)
		}
	}

	ew_int_map(&w, t.array_len_consts)
	ew_string_map(&w, t.string_consts)
	ew_u64_map(&w, t.enum_member_values)
	return w[:], .None
}

// ---------------------------------------------------------------------------
// Import
// ---------------------------------------------------------------------------

@(private)
Interface_Import :: struct {
	t:            ^Table,
	staged:       map[string]Record,
	materialized: map[string]ID,
	visiting:     map[string]bool,
	index:        map[string]ID,
	err:          Export_Error,
}

@(private)
er_record :: proc(r: ^Export_Reader) -> Record {
	rec: Record
	rec.key = er_string(r)
	k := er_u8(r)
	if r.err != .None {
		return rec
	}
	if k > u8(Kind.Soa_Pointer) {
		r.err = .Corrupt
		return rec
	}
	rec.kind = Kind(k)
	rec.info = er_info_scalars(r)
	rec.info.kind = Kind(k)
	rec.elem = er_ref(r)
	rec.key_elem = er_ref(r)
	payload_kind := er_u8(r)
	if r.err != .None {
		return rec
	}
	rec.payload.kind = payload_kind
	switch payload_kind {
	case 1:
		n := er_count(r)
		fields := make([dynamic]Field_Record, 0, n)
		for _ in 0 ..< n {
			f: Field_Record
			f.name = er_string(r)
			f.type = er_ref(r)
			f.offset = er_int(r)
			f.is_using = er_bool(r)
			f.is_subtype = er_bool(r)
			f.tag = er_string(r)
			if r.err != .None {
				break
			}
			append(&fields, f)
		}
		rec.payload.fields = fields
		rec.payload.size = er_int(r)
		rec.payload.align = er_int(r)
		rec.payload.complete = er_bool(r)
		rec.payload.is_raw_union = er_bool(r)
		rec.payload.is_packed = er_bool(r)
		rec.payload.align_override = er_int(r)
	case 2:
		n := er_count(r)
		variants := make([dynamic]Ref, 0, n)
		for _ in 0 ..< n {
			v := er_ref(r)
			if r.err != .None {
				break
			}
			append(&variants, v)
		}
		rec.payload.variants = variants
		rec.payload.size = er_int(r)
		rec.payload.align = er_int(r)
		rec.payload.data_size = er_int(r)
		rec.payload.tag_offset = er_int(r)
		rec.payload.tag_size = er_int(r)
		rec.payload.no_nil = er_bool(r)
		rec.payload.shared_nil = er_bool(r)
		rec.payload.complete = er_bool(r)
	case 0:
		// no payload
	case 3:
		n_params := er_count(r)
		params := make([dynamic]Ref, 0, n_params)
		for _ in 0 ..< n_params {
			v := er_ref(r)
			if r.err != .None {
				break
			}
			append(&params, v)
		}
		rec.payload.params = params
		n_returns := er_count(r)
		returns := make([dynamic]Ref, 0, n_returns)
		for _ in 0 ..< n_returns {
			v := er_ref(r)
			if r.err != .None {
				break
			}
			append(&returns, v)
		}
		rec.payload.returns = returns
		n_names := er_count(r)
		names := make([]string, n_names)
		for i in 0 ..< n_names {
			names[i] = er_string(r)
			if r.err != .None {
				break
			}
		}
		rec.payload.param_names = names
		rec.payload.is_variadic = er_bool(r)
		rec.payload.is_contextless = er_bool(r)
		rec.payload.variadic_elem = er_ref(r)
		rec.payload.variadic_index = er_int(r)
	case:
		r.err = .Corrupt
	}
	return rec
}

@(private)
record_destroy :: proc(rec: ^Record) {
	// Strings alias the input buffer, which the caller owns: only the
	// containers are freed here.
	delete(rec.payload.fields)
	delete(rec.payload.variants)
	delete(rec.payload.params)
	delete(rec.payload.returns)
	delete(rec.payload.param_names)
}

@(private)
named_from_key :: proc(key: string) -> (name: string, named: bool) {
	if strings.has_prefix(key, "n:") {
		return key[2:], true
	}
	return "", false
}

@(private)
resolve_ref :: proc(ii: ^Interface_Import, ref: Ref) -> ID {
	if ii.err != .None {
		return INVALID
	}
	switch ref.kind {
	case .ID:
		if ref.id == INVALID {
			return INVALID
		}
		if int(ref.id) >= builtin_prefix().infos {
			ii.err = .Corrupt
			return INVALID
		}
		return ref.id
	case .Key:
		return resolve_key(ii, ref.key)
	}
	return INVALID
}

@(private)
resolve_key :: proc(ii: ^Interface_Import, key: string) -> ID {
	if ii.err != .None {
		return INVALID
	}
	if id, ok := ii.materialized[key]; ok {
		return id
	}
	if id, ok := ii.index[key]; ok {
		ii.materialized[key] = id
		return id
	}
	if rec, ok := ii.staged[key]; ok {
		return materialize_record(ii, &rec)
	}
	ii.err = .Missing_Key
	return INVALID
}

@(private)
materialize_record :: proc(ii: ^Interface_Import, rec: ^Record) -> ID {
	if id, ok := ii.materialized[rec.key]; ok {
		return id
	}
	if ii.visiting[rec.key] {
		// A cycle with no aggregate placeholder (e.g. a self-referential
		// procedure type): not supported.
		ii.err = .Corrupt
		return INVALID
	}
	ii.visiting[rec.key] = true
	defer ii.visiting[rec.key] = false

	t := ii.t
	info := rec.info
	name, named := named_from_key(rec.key)
	id := INVALID

	if info.is_enum || info.is_distinct {
		under := resolve_ref(ii, rec.elem)
		if ii.err != .None {
			return INVALID
		}
		gen_name := name
		if !named {
			if info.is_enum {
				gen_name = fmt.aprintf("anon_enum_imported_%d", len(t.infos))
			} else {
				gen_name = fmt.aprintf("anon_distinct_imported_%d", len(t.infos))
			}
		}
		if info.is_enum {
			id = add_enum(t, gen_name, under)
		} else {
			id = add_distinct(t, gen_name, under)
		}
	} else {
		#partial switch info.kind {
		case .Pointer, .Multi_Pointer, .Slice, .Dynamic, .Array, .Map, .Simd, .Matrix, .Soa, .Soa_Pointer:
			e := resolve_ref(ii, rec.elem)
			ke := resolve_ref(ii, rec.key_elem)
			if ii.err != .None {
				return INVALID
			}
			#partial switch info.kind {
			case .Pointer:
				id = add_pointer(t, e)
			case .Multi_Pointer:
				id = add_multi_pointer(t, e)
			case .Slice:
				id = add_slice(t, e)
			case .Dynamic:
				id = add_fixed_dynamic(t, e, info.array_len) if info.is_fixed_cap else add_dynamic(t, e)
			case .Array:
				id = add_enumerated_array(t, e, ke, info.is_sparse) if ke != INVALID else add_array(t, e, info.array_len)
			case .Map:
				id = add_map(t, ke, e)
			case .Simd:
				id = add_named_simd(t, name, e, info.array_len) if named else add_simd(t, e, info.array_len)
			case .Matrix:
				id = add_matrix(t, e, info.mat_rows, info.mat_cols, info.mat_row_major)
			case .Soa:
				id = add_soa(t, e, info.soa_kind, info.array_len)
			case .Soa_Pointer:
				id = add_soa_pointer(t, e)
			}
		case .Bit_Set:
			e := resolve_ref(ii, rec.elem)
			ke := INVALID
			if ref_is_set(rec.key_elem) {
				ke = resolve_ref(ii, rec.key_elem)
			}
			if ii.err != .None {
				return INVALID
			}
			if named {
				id = add_named_bit_set(t, name, e, info.array_len, info.bitset_lower, info.bitset_upper, true, ke)
			} else {
				id = add_bit_set(t, e, info.array_len, info.bitset_lower, info.bitset_upper, true, ke)
			}
		case .Procedure:
			params := make([dynamic]ID, len(rec.payload.params))
			defer delete(params)
			for ref, i in rec.payload.params {
				params[i] = resolve_ref(ii, ref)
			}
			returns := make([dynamic]ID, len(rec.payload.returns))
			defer delete(returns)
			for ref, i in rec.payload.returns {
				returns[i] = resolve_ref(ii, ref)
			}
			va := INVALID
			if ref_is_set(rec.payload.variadic_elem) {
				va = resolve_ref(ii, rec.payload.variadic_elem)
			}
			if ii.err != .None {
				return INVALID
			}
			names: []string
			if len(rec.payload.param_names) > 0 {
				names = make([]string, len(rec.payload.param_names))
				for s, i in rec.payload.param_names {
					names[i] = strings.clone(s)
				}
			}
			proc_id := add_proc_type(t, params[:], returns[:], rec.payload.is_variadic, rec.payload.is_contextless, va, rec.payload.variadic_index, names)
			id = add_named_proc_type(t, name, proc_id) if named else proc_id
		case .Struct:
			placeholder := name
			if !named {
				placeholder = fmt.aprintf("anon_struct_imported_%d", len(t.structs))
			}
			id = add_struct_placeholder(t, placeholder)
			ii.materialized[rec.key] = id
			sd := struct_data(t, id)
			for f in rec.payload.fields {
				ft := resolve_ref(ii, f.type)
				if ii.err != .None {
					return id
				}
				append(&sd.fields, Field{
					name       = strings.clone(f.name),
					type       = ft,
					offset     = f.offset,
					is_using   = f.is_using,
					is_subtype = f.is_subtype,
					tag        = strings.clone(f.tag),
				})
			}
			sd.size = rec.payload.size
			sd.align = rec.payload.align
			sd.complete = rec.payload.complete
			sd.is_raw_union = rec.payload.is_raw_union
			sd.is_packed = rec.payload.is_packed
			sd.align_override = rec.payload.align_override
		case .Union:
			placeholder := name
			if !named {
				placeholder = fmt.aprintf("anon_union_imported_%d", len(t.unions))
			}
			id = add_union_placeholder(t, placeholder)
			ii.materialized[rec.key] = id
			ud := union_data(t, id)
			for v in rec.payload.variants {
				vt := resolve_ref(ii, v)
				if ii.err != .None {
					return id
				}
				append(&ud.variants, vt)
			}
			ud.size = rec.payload.size
			ud.align = rec.payload.align
			ud.data_size = rec.payload.data_size
			ud.tag_offset = rec.payload.tag_offset
			ud.tag_size = rec.payload.tag_size
			ud.no_nil = rec.payload.no_nil
			ud.shared_nil = rec.payload.shared_nil
			ud.complete = rec.payload.complete
		}
	}
	if id == INVALID || ii.err != .None {
		if ii.err == .None {
			ii.err = .Unsupported_State
		}
		return INVALID
	}
	// Keep the recorded properties (layout, enum range, flags).
	di := &t.infos[id]
	di.size = info.size
	di.align = info.align
	di.array_len = info.array_len
	di.is_sparse = info.is_sparse
	di.enum_min_value = info.enum_min_value
	di.enum_max_value = info.enum_max_value
	di.bitset_lower = info.bitset_lower
	di.bitset_upper = info.bitset_upper
	di.string_encoding = info.string_encoding
	di.mat_rows = info.mat_rows
	di.mat_cols = info.mat_cols
	di.mat_row_major = info.mat_row_major
	di.is_fixed_cap = info.is_fixed_cap
	di.soa_kind = info.soa_kind
	di.is_enum = info.is_enum
	di.is_distinct = info.is_distinct
	di.is_rune = info.is_rune
	di.endian = info.endian
	ii.materialized[rec.key] = id
	return id
}

@(private)
merge_interface_name_map :: proc(ii: ^Interface_Import, dst: ^map[string]ID, r: ^Export_Reader) -> bool {
	n := er_count(r)
	if r.err != .None {
		return false
	}
	for _ in 0 ..< n {
		k := er_string(r)
		ref := er_ref(r)
		if r.err != .None {
			return false
		}
		v := resolve_ref(ii, ref)
		if ii.err != .None {
			return false
		}
		if is_generated_type_name(k) {
			// Generated names are table-layout artifacts; identity comes
			// from canonical keys instead.
			continue
		}
		if existing, ok := dst[k]; ok {
			if existing != v {
				return false
			}
		} else {
			owned := strings.clone(k)
			dst[owned] = v
			register_suffix_name(ii.t, owned, v)
		}
	}
	return true
}

// interface_import merges an interface into t. Existing types are reused by
// canonical key; missing ones are created through the normal constructors.
// On failure the table may be partially modified and should be discarded.
interface_import :: proc(t: ^Table, data: []u8, enums_out: ^[dynamic]Interface_Enum = nil) -> Export_Error {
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
	if version != INTERFACE_FORMAT_VERSION {
		return .Unsupported_Version
	}
	if flags &~ INTERFACE_FLAG_DELTA != 0 {
		return .Unsupported_Flags
	}

	ii: Interface_Import
	ii.t = t
	ii.staged = make(map[string]Record)
	ii.materialized = make(map[string]ID)
	ii.visiting = make(map[string]bool)
	defer {
		for _, &rec in ii.staged {
			record_destroy(&rec)
		}
		delete(ii.staged)
		delete(ii.materialized)
		delete(ii.visiting)
	}
	n := er_count(&r)
	if er_failed(&r) {
		return r.err
	}
	for _ in 0 ..< n {
		rec := er_record(&r)
		if er_failed(&r) {
			record_destroy(&rec)
			return r.err
		}
		if _, exists := ii.staged[rec.key]; exists {
			record_destroy(&rec)
			continue
		}
		ii.staged[rec.key] = rec
	}

	ii.index = build_key_index(t)
	defer {
		for k in ii.index {
			delete(k)
		}
		delete(ii.index)
	}

	for key in ii.staged {
		_ = resolve_key(&ii, key)
		if ii.err != .None {
			return ii.err
		}
	}

	// Name and constant tables.
	if !merge_interface_name_map(&ii, &t.aliases, &r) {
		return ii.err if ii.err != .None else .Prefix_Mismatch
	}
	if !merge_interface_name_map(&ii, &t.named_ids, &r) {
		return ii.err if ii.err != .None else .Prefix_Mismatch
	}

	n_enums := er_count(&r)
	if r.err != .None {
		return r.err
	}
	for _ in 0 ..< n_enums {
		enum_ref := er_ref(&r)
		n_members := er_count(&r)
		members := make([dynamic]Anon_Enum_Member, 0, n_members)
		for _ in 0 ..< n_members {
			m: Anon_Enum_Member
			m.name = er_string(&r)
			m.value = er_u64(&r)
			if r.err != .None {
				break
			}
			append(&members, m)
		}
		if r.err != .None {
			delete(members)
			return r.err
		}
		enum_id := resolve_ref(&ii, enum_ref)
		if ii.err != .None {
			delete(members)
			return ii.err
		}
		for &m in members {
			m.name = strings.clone(m.name)
		}
		if enums_out != nil {
			append(enums_out, Interface_Enum{id = enum_id, members = members[:]})
		} else {
			for &m in members { delete(m.name) }
			delete(members)
		}
	}

	n_array_lens := er_count(&r)
	if r.err != .None {
		return r.err
	}
	for _ in 0 ..< n_array_lens {
		k := er_string(&r)
		v := er_int(&r)
		if er_failed(&r) {
			return r.err
		}
		if existing, ok := t.array_len_consts[k]; ok {
			if existing != v {
				return .Prefix_Mismatch
			}
		} else {
			t.array_len_consts[strings.clone(k)] = v
		}
	}
	n_strings := er_count(&r)
	if r.err != .None {
		return r.err
	}
	for _ in 0 ..< n_strings {
		k := er_string(&r)
		v := er_string(&r)
		if er_failed(&r) {
			return r.err
		}
		if existing, ok := t.string_consts[k]; ok {
			if existing != v {
				return .Prefix_Mismatch
			}
		} else {
			t.string_consts[strings.clone(k)] = strings.clone(v)
		}
	}
	n_enum_values := er_count(&r)
	if r.err != .None {
		return r.err
	}
	for _ in 0 ..< n_enum_values {
		k := er_string(&r)
		v := er_u64(&r)
		if er_failed(&r) {
			return r.err
		}
		if existing, ok := t.enum_member_values[k]; ok {
			if existing != v {
				return .Prefix_Mismatch
			}
		} else {
			key := import_enum_key(t, k)
			t.enum_member_values[key] = v
		}
	}
	if r.err != .None {
		return r.err
	}
	// Trailing sections are skipped for forward compatibility.
	for r.pos < len(data) {
		if len(data) - r.pos < EXPORT_SECTION_HEADER_SIZE {
			return .Truncated
		}
		_ = er_u16(&r)
		length := int(er_u32(&r))
		if r.err != .None {
			return r.err
		}
		if length < 0 || length > len(data) - r.pos {
			return .Truncated
		}
		r.pos += length
	}
	return .None
}

// package_interface_nodes selects the type IDs belonging to one flattened
// package. With include_dependencies the selection is closed over type
// references (so the interface is importable into a table that has only the
// builtin prefix); otherwise out-of-delta references become keys.
package_interface_nodes :: proc(t: ^Table, pkg: int, include_dependencies: bool) -> []bool {
	keep := make([]bool, len(t.infos))
	origins := origin_map(t)
	defer delete(origins)
	for i in 0 ..< len(t.infos) {
		if origins[i] == pkg {
			keep[i] = true
		}
	}
	if !include_dependencies {
		return keep
	}
	// Close over references. Builtins are always resolvable and need no node.
	work := make([dynamic]ID, 0)
	defer delete(work)
	for i in 0 ..< len(t.infos) {
		if keep[i] {
			append(&work, ID(i))
		}
	}
	builtin := builtin_prefix().infos
	for len(work) > 0 {
		id := work[len(work) - 1]
		resize(&work, len(work) - 1)
		info := info_of(t, id)
		add :: proc(keep: []bool, work: ^[dynamic]ID, child: ID, builtin: int) {
			if child == INVALID || int(child) < builtin || int(child) >= len(keep) {
				return
			}
			if !keep[child] {
				keep[child] = true
				append(work, child)
			}
		}
		add(keep, &work, info.elem, builtin)
		add(keep, &work, info.key_elem, builtin)
		add(keep, &work, info.map_entry, builtin)
		#partial switch info.kind {
		case .Struct:
			if info.struct_index >= 0 && info.struct_index < len(t.structs) {
				for f in t.structs[info.struct_index].fields {
					add(keep, &work, f.type, builtin)
				}
			}
		case .Union:
			if info.union_index >= 0 && info.union_index < len(t.unions) {
				for v in t.unions[info.union_index].variants {
					add(keep, &work, v, builtin)
				}
			}
		case .Procedure:
			if info.proc_index >= 0 && info.proc_index < len(t.proc_types) {
				pd := &t.proc_types[info.proc_index]
				for v in pd.params { add(keep, &work, v, builtin) }
				for v in pd.returns { add(keep, &work, v, builtin) }
				add(keep, &work, pd.variadic_elem, builtin)
			}
		}
	}
	return keep
}
