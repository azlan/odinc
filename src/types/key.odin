// Canonical, process-independent type keys (docs/export_data_design.md, S2).
//
// A types.ID is a per-program table index and cannot cross a process boundary.
// A canonical key is a string that identifies a type by content:
//
//   b:<id>                  a member of the builtin prefix (table_init is
//                           deterministic, so these IDs are process-stable)
//   n:<name>                a nominal type: a registered name or alias that is
//                           not compiler-generated
//   p:<k>  mp:<k>  sl:<k>  dy:<k>  dyf:<cap>:<k>
//   ar:<len>:<k>  ae:<idx>:<k>:<sparse>  m:<key-k>:<value-k>
//   bs:<elem-k>:<lo>:<hi>:<under-k>:<len>  si:<lanes>:<k>  mx:<r>x<c>:<major>:<k>
//   pr:<p0,p1,...>-><r0,...>:<variadic>:<contextless>:<va-elem-k>:<va-index>:<never>
//   st:<name>:<k>@<off>:<using>:<subtype>;<tag>;...;<size>/<align>/<flags>
//   un:<k0,k1,...>:<no-nil>:<shared-nil>  di:<k>  soa:<kind>:<n>:<k>  sp:<k>
//   en:<under-k>:<len>:<min>:<max>
//
// Recursion is anchored at nominal types; a cycle without a nominal anchor is
// reported as a "#cycle" marker (Odin source cannot express one, so this only
// happens for a malformed table).
//
// Keys are used by delta interfaces for references to nodes outside the delta
// and to replace generated names ("anon_struct_7", "map_entry") that are only
// stable within one table layout.

package types

import "core:fmt"
import "core:slice"
import "core:strings"

// Key_Memo caches canonical keys and nominal names for one Table snapshot.
// Callers that need many keys for the same table (interface export, struct
// shape interning) share one memo instead of paying a fresh memo_nominal
// scan of every named/alias entry per type_key call. The table must not be
// mutated while a memo is in use; cached strings are owned by the memo.
Key_Memo :: struct {
	keys:          map[ID]string,
	visiting:      map[ID]bool,
	// Nominal name per ID, built once per table (lexicographically smallest
	// alias wins so keys do not depend on registration order).
	nominal:       []string,
	nominal_ready: bool,
	// Set when a key could not be built portably: a cycle without a nominal
	// anchor, or a kind the canonical format does not cover.
	failed:        bool,
}

@(private)
is_generated_type_name :: proc(name: string) -> bool {
	// Called once per named type per key memo, so reject the common case
	// with a few character tests before paying for a prefix compare.
	if len(name) < 12 || name[0] != 'a' || name[1] != 'n' || name[2] != 'o' || name[3] != 'n' || name[4] != '_' {
		return name == "map_entry"
	}
	return strings.has_prefix(name, "anon_struct_") ||
	       strings.has_prefix(name, "anon_enum_")
}

// is_alias_name reports a registered name for a type whose identity is fully
// structural (a SIMD/proc/bit_set/array/... alias, not a distinct, enum, struct
// or union). Odin type declarations without 'distinct' are aliases: two
// spellings of the same type are the same type, so the name is not a nominal
// anchor. Keying it nominally would make identity depend on which alias the
// table registered first (or on whether it was registered at all).
@(private)
is_alias_name :: proc(t: ^Table, id: ID, name: string) -> bool {
	info := info_of(t, id)
	if info.is_enum || info.is_distinct {
		return false
	}
	#partial switch info.kind {
	case .Struct, .Union, .Procedure:
		// Named structs, unions and procedure types are nominal in the
		// reference compiler (typeid_of(P) is not typeid_of(proc(...))); the
		// remaining kinds are aliases (typeid_of(MyInt) == typeid_of(i32)).
		return false
	}
	return true
}

@(private)
memo_nominal :: #force_inline proc(t: ^Table, memo: ^Key_Memo) -> []string {
	if !memo.nominal_ready {
		if t.nominal_valid {
			memo.nominal = t.nominal_cache
			memo.nominal_ready = true
			return memo.nominal
		}
		names := make([]string, len(t.infos))
		// Declared names first: they are what the AST refers to (`find_named_exact`),
		// so a named type's anchor must be its declaring name, not an alias
		// another package happens to expose. Aliases are only a fallback for
		// types registered without a name.
		if t.named_ids != nil {
			for name, id in t.named_ids {
				if id < 0 || int(id) >= len(names) || is_generated_type_name(name) || is_alias_name(t, id, name) {
					continue
				}
				if names[id] == "" || name < names[id] {
					names[id] = name
				}
			}
		}
		if t.aliases != nil {
			// Aliases are a fallback only: a type that has a declared name
			// keeps it as its anchor, or an importer materializes the type
			// under the alias while the AST declares it under the real name
			// (two types for one declaration). Among aliases the smallest
			// wins, applied after the scan so the result does not depend on
			// map iteration order.
			alias_min := make(map[ID]string, len(t.aliases))
			defer delete(alias_min)
			for name, id in t.aliases {
				if id < 0 || int(id) >= len(names) || is_generated_type_name(name) || is_alias_name(t, id, name) {
					continue
				}
				if cur, has := alias_min[id]; !has || name < cur {
					alias_min[id] = name
				}
			}
			for id, name in alias_min {
				if names[id] == "" {
					names[id] = name
				}
			}
		}
		t.nominal_cache = names
		t.nominal_valid = true
		memo.nominal = names
		memo.nominal_ready = true
	}
	return memo.nominal
}

key_memo_init :: proc(t: ^Table) -> Key_Memo {
	memo: Key_Memo
	memo.keys = make(map[ID]string)
	memo.visiting = make(map[ID]bool)
	return memo
}

// prepare_interface_export materializes the table's one-time export state: the
// builtin prefix counts and the nominal-name cache. interface_export fills
// both lazily on first use, which is a write; a caller that exports several
// packages concurrently must call this once first so workers only read the
// table.
prepare_interface_export :: proc(t: ^Table) {
	_ = builtin_prefix()
	memo := Key_Memo{}
	_ = memo_nominal(t, &memo)
}

key_memo_destroy :: proc(memo: ^Key_Memo) {
	for _, k in memo.keys {
		delete(k)
	}
	delete(memo.keys)
	delete(memo.visiting)
}

key_of_memo :: proc(t: ^Table, id: ID, memo: ^Key_Memo) -> string {
	if k, ok := memo.keys[id]; ok {
		return k
	}
	if memo.visiting[id] {
		memo.failed = true
		return "#cycle"
	}
	memo.visiting[id] = true
	defer memo.visiting[id] = false

	info := info_of(t, id)
	b := strings.builder_make()
	reserve(&b.buf, 64)
	write_key(&b, t, id, info^, memo)
	key := strings.clone(strings.to_string(b))
	strings.builder_destroy(&b)
	memo.keys[id] = key
	return key
}

@(private)
key_write_int :: proc(b: ^strings.Builder, v: i64) #no_bounds_check {
	if v == 0 {
		strings.write_byte(b, '0')
		return
	}
	uv := u64(v)
	if v < 0 {
		uv = u64(-(v + 1)) + 1
	}
	dbuf: [20]u8
	i := len(dbuf)
	for uv > 0 {
		i -= 1
		dbuf[i] = u8('0' + uv % 10)
		uv /= 10
	}
	if v < 0 {
		strings.write_byte(b, '-')
	}
	strings.write_string(b, string(dbuf[i:]))
}

@(private)
key_write_bool :: proc(b: ^strings.Builder, v: bool) {
	strings.write_string(b, "true" if v else "false")
}

// write_key appends the canonical key for id. Output is byte-identical to
// the previous fmt.sbprintf implementation (keys cross process boundaries
// via the interface cache), but written directly: sbprintf's format parse
// and varargs boxing dominated this proc.
@(private)
write_key :: proc(b: ^strings.Builder, t: ^Table, id: ID, info: Info, memo: ^Key_Memo) {
	builtin := builtin_prefix().infos
	if int(id) < builtin {
		strings.write_string(b, "b:")
		key_write_int(b, i64(int(id)))
		return
	}
	names := memo_nominal(t, memo)
	if int(id) < len(names) && names[id] != "" {
		strings.write_string(b, "n:")
		strings.write_string(b, names[id])
		return
	}
	#partial switch info.kind {
	case .Pointer:
		strings.write_string(b, "p:")
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case .Multi_Pointer:
		strings.write_string(b, "mp:")
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case .Slice:
		strings.write_string(b, "sl:")
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case .Dynamic:
		if info.is_fixed_cap {
			strings.write_string(b, "dyf:")
			key_write_int(b, i64(info.array_len))
			strings.write_byte(b, ':')
		} else {
			strings.write_string(b, "dy:")
		}
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case .Array:
		if info.key_elem != INVALID {
			strings.write_string(b, "ae:")
			strings.write_string(b, key_of_memo(t, info.key_elem, memo))
			strings.write_byte(b, ':')
			strings.write_string(b, key_of_memo(t, info.elem, memo))
			strings.write_byte(b, ':')
			key_write_bool(b, info.is_sparse)
		} else {
			strings.write_string(b, "ar:")
			key_write_int(b, i64(info.array_len))
			strings.write_byte(b, ':')
			strings.write_string(b, key_of_memo(t, info.elem, memo))
		}
	case .Map:
		strings.write_string(b, "m:")
		strings.write_string(b, key_of_memo(t, info.key_elem, memo))
		strings.write_byte(b, ':')
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case .Bit_Set:
		under := "0"
		if info.key_elem != INVALID {
			under = key_of_memo(t, info.key_elem, memo)
		}
		strings.write_string(b, "bs:")
		strings.write_string(b, key_of_memo(t, info.elem, memo))
		strings.write_byte(b, ':')
		key_write_int(b, i64(info.bitset_lower))
		strings.write_byte(b, ':')
		key_write_int(b, i64(info.bitset_upper))
		strings.write_byte(b, ':')
		strings.write_string(b, under)
		strings.write_byte(b, ':')
		key_write_int(b, i64(info.array_len))
	case .Simd:
		strings.write_string(b, "si:")
		key_write_int(b, i64(info.array_len))
		strings.write_byte(b, ':')
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case .Matrix:
		strings.write_string(b, "mx:")
		key_write_int(b, i64(info.mat_rows))
		strings.write_byte(b, 'x')
		key_write_int(b, i64(info.mat_cols))
		strings.write_byte(b, ':')
		key_write_bool(b, info.mat_row_major)
		strings.write_byte(b, ':')
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case .Procedure:
		pd := &t.proc_types[info.proc_index]
		strings.write_string(b, "pr:")
		for p, i in pd.params {
			if i > 0 { strings.write_byte(b, ',') }
			strings.write_string(b, key_of_memo(t, p, memo))
		}
		strings.write_string(b, "->")
		for ret, i in pd.returns {
			if i > 0 { strings.write_byte(b, ',') }
			strings.write_string(b, key_of_memo(t, ret, memo))
		}
		va := "0"
		if pd.variadic_elem != INVALID {
			va = key_of_memo(t, pd.variadic_elem, memo)
		}
		strings.write_byte(b, ':')
		key_write_bool(b, pd.is_variadic)
		strings.write_byte(b, ':')
		key_write_bool(b, pd.is_contextless)
		strings.write_byte(b, ':')
		strings.write_string(b, va)
		strings.write_byte(b, ':')
		key_write_int(b, i64(pd.variadic_index))
		strings.write_byte(b, ':')
		key_write_bool(b, pd.is_never)
	case .Struct:
		sd := &t.structs[info.struct_index]
		strings.write_string(b, "st:")
		for f in sd.fields {
			strings.write_string(b, f.name)
			strings.write_byte(b, ':')
			strings.write_string(b, key_of_memo(t, f.type, memo))
			strings.write_byte(b, '@')
			key_write_int(b, i64(f.offset))
			strings.write_byte(b, ':')
			key_write_bool(b, f.is_using)
			strings.write_byte(b, ':')
			key_write_bool(b, f.is_subtype)
			if f.bit_width > 0 {
				// Bit-field members share one storage offset: the packing
				// is part of the type's identity.
				strings.write_byte(b, ':')
				key_write_int(b, i64(f.bit_offset))
				strings.write_byte(b, ':')
				key_write_int(b, i64(f.bit_width))
			}
			strings.write_byte(b, ';')
			if f.tag != "" {
				strings.write_string(b, f.tag)
				strings.write_byte(b, ';')
			}
		}
		key_write_int(b, i64(sd.size))
		strings.write_byte(b, '/')
		key_write_int(b, i64(sd.align))
		strings.write_byte(b, '/')
		key_write_bool(b, sd.is_raw_union)
		strings.write_byte(b, '/')
		key_write_bool(b, sd.is_packed)
		strings.write_byte(b, '/')
		key_write_bool(b, sd.is_simple)
	case .Union:
		ud := &t.unions[info.union_index]
		strings.write_string(b, "un:")
		for v, i in ud.variants {
			if i > 0 { strings.write_byte(b, ',') }
			strings.write_string(b, key_of_memo(t, v, memo))
		}
		strings.write_byte(b, ':')
		key_write_bool(b, ud.no_nil)
		strings.write_byte(b, ':')
		key_write_bool(b, ud.shared_nil)
	case .Soa:
		strings.write_string(b, "soa:")
		key_write_int(b, i64(info.soa_kind))
		strings.write_byte(b, ':')
		key_write_int(b, i64(info.array_len))
		strings.write_byte(b, ':')
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case .Soa_Pointer:
		strings.write_string(b, "sp:")
		strings.write_string(b, key_of_memo(t, info.elem, memo))
	case:
		if info.is_enum {
			strings.write_string(b, "en:")
			strings.write_string(b, key_of_memo(t, info.elem, memo))
			strings.write_byte(b, ':')
			key_write_int(b, i64(info.array_len))
			strings.write_byte(b, ':')
			key_write_int(b, i64(info.enum_min_value))
			strings.write_byte(b, ':')
			key_write_int(b, i64(info.enum_max_value))
		} else if info.is_distinct {
			strings.write_string(b, "di:")
			strings.write_string(b, key_of_memo(t, info.elem, memo))
		} else {
			// Should not happen: every other kind is either builtin or nominal.
			memo.failed = true
			fmt.sbprintf(b, "o:%v:%s:%d:%d", info.kind, info.name, info.size, info.align)
		}
	}
}

// type_key returns the canonical key of id. The caller owns the result.
type_key :: proc(t: ^Table, id: ID) -> string {
	memo := key_memo_init(t)
	defer key_memo_destroy(&memo)
	key := key_of_memo(t, id, &memo)
	return strings.clone(key)
}

// type_image_id returns the process-independent id a type has in an emitted
// image: the FNV-1a hash of its canonical key (see type_key). The runtime only
// ever compares type ids for equality and probes its type-info table by id
// (base/runtime/core.odin __type_info_of), so a content hash is a valid
// identity while a table index is not: two checks of the same program may
// register different sets of types and shift every index after a difference
// (docs/export_data_design.md, M8.199).
//
// The result stays below 2^63 - the probe computes ((u128(id) << 1) * n) >> 64
// and indexes the table without a bounds check, which is in range only for
// id < 2^63 - and is never 0 (the invalid type id).
type_image_id :: proc(t: ^Table, id: ID) -> u64 {
	if id <= 0 || uint(id) >= uint(len(t.infos)) {
		return 0
	}
	key := type_key(t, id)
	defer delete(key)
	h: u64 = 0xcbf2_9ce4_8422_2325
	for i in 0 ..< len(key) {
		h ~= u64(key[i])
		h *= 0x0000_0100_0000_01b3
	}
	h &= 0x7fff_ffff_ffff_ffff
	if h == 0 {
		h = 0x1e37_79b9_7f4a_7c15
	}
	return h
}

// type_key_ok is type_key plus a portability verdict: false when the key
// embeds a non-portable marker (a cycle without a nominal anchor, or an
// unknown kind). The caller owns the result even when ok is false.
type_key_ok :: proc(t: ^Table, id: ID) -> (key: string, ok: bool) {
	memo := key_memo_init(t)
	defer key_memo_destroy(&memo)
	key = strings.clone(key_of_memo(t, id, &memo))
	return key, !memo.failed
}

// build_key_index maps every type's canonical key to its ID. First occurrence
// wins, which is the identity the table itself would have interned.
build_key_index :: proc(t: ^Table) -> map[string]ID {
	index := make(map[string]ID, len(t.infos))
	memo := key_memo_init(t)
	defer key_memo_destroy(&memo)
	for i in 0 ..< len(t.infos) {
		key := key_of_memo(t, ID(i), &memo)
		if _, exists := index[key]; !exists {
			index[strings.clone(key)] = ID(i)
		}
	}
	return index
}

// ---------------------------------------------------------------------------
// Package origin
// ---------------------------------------------------------------------------

// origin_of infers which flattened package a type came from, from the
// `__pkgN$` prefix in names and, for generated names, from referenced types.
// Returns -1 for the builtin prefix / shared types. This is a post-hoc tag:
// the checker does not record creation-time ownership yet (S3).
origin_of :: proc(t: ^Table, id: ID) -> int {
	memo := make(map[ID]int)
	defer delete(memo)
	seen := make(map[ID]bool)
	defer delete(seen)
	return origin_of_memo(t, id, &memo, &seen)
}

// origin_map infers the package origin of every type in one shared pass.
origin_map :: proc(t: ^Table) -> []int {
	memo := make(map[ID]int)
	defer delete(memo)
	seen := make(map[ID]bool)
	defer delete(seen)
	out := make([]int, len(t.infos))
	for i in 0 ..< len(t.infos) {
		out[i] = origin_of_memo(t, ID(i), &memo, &seen)
	}
	return out
}

// package_index_of_name extracts the flattened package index from a mangled
// name ("__pkg3$Foo" -> 3), or -1.
package_index_of_name :: proc(name: string) -> int #no_bounds_check {
	marker := "__pkg"
	for i in 0 ..< len(name) {
		if i + len(marker) > len(name) || name[i:i + len(marker)] != marker {
			continue
		}
		j := i + len(marker)
		v := 0
		digits := 0
		for j < len(name) && name[j] >= '0' && name[j] <= '9' {
			v = v * 10 + int(name[j] - '0')
			j += 1
			digits += 1
		}
		if digits > 0 && j < len(name) && name[j] == '$' {
			return v
		}
	}
	return -1
}

@(private)
origin_of_memo :: proc(t: ^Table, id: ID, memo: ^map[ID]int, seen: ^map[ID]bool) -> int {
	if v, ok := memo[id]; ok {
		return v
	}
	if seen[id] {
		return -1
	}
	seen[id] = true
	defer seen[id] = false
	info := info_of(t, id)
	if pkg := package_index_of_name(info.name); pkg >= 0 {
		memo[id] = pkg
		return pkg
	}
	best := -1
	consider :: proc(v: int, best: ^int) {
		if v >= 0 && (best^ < 0 || v < best^) {
			best^ = v
		}
	}
	consider(origin_of_memo(t, info.elem, memo, seen), &best)
	consider(origin_of_memo(t, info.key_elem, memo, seen), &best)
	consider(origin_of_memo(t, info.map_entry, memo, seen), &best)
	#partial switch info.kind {
	case .Struct:
		if info.struct_index >= 0 && info.struct_index < len(t.structs) {
			for f in t.structs[info.struct_index].fields {
				consider(origin_of_memo(t, f.type, memo, seen), &best)
			}
		}
	case .Union:
		if info.union_index >= 0 && info.union_index < len(t.unions) {
			for v in t.unions[info.union_index].variants {
				consider(origin_of_memo(t, v, memo, seen), &best)
			}
		}
	case .Procedure:
		if info.proc_index >= 0 && info.proc_index < len(t.proc_types) {
			pd := &t.proc_types[info.proc_index]
			for v in pd.params { consider(origin_of_memo(t, v, memo, seen), &best) }
			for v in pd.returns { consider(origin_of_memo(t, v, memo, seen), &best) }
			consider(origin_of_memo(t, pd.variadic_elem, memo, seen), &best)
		}
	}
	memo[id] = best
	return best
}

// ---------------------------------------------------------------------------
// Differential comparison
// ---------------------------------------------------------------------------

@(private)
Type_Pair :: struct {
	a, b: ID,
}

// type_equal_by_key compares two types living in different tables up to ID
// relocation: scalar properties, layouts, member lists and every referenced
// type must match recursively. Names are ignored (generated names are table
// artifacts). Used to validate an imported interface against the table it was
// captured from.
type_equal_by_key :: proc(ta: ^Table, a_id: ID, tb: ^Table, b_id: ID) -> bool {
	if a_id == INVALID || b_id == INVALID {
		return a_id == b_id
	}
	builtin := builtin_prefix().infos
	if int(a_id) < builtin || int(b_id) < builtin {
		return int(a_id) < builtin && int(b_id) < builtin && a_id == b_id
	}
	memo := make(map[Type_Pair]bool)
	defer delete(memo)
	visiting := make(map[Type_Pair]bool)
	defer delete(visiting)
	return type_equal_memo(ta, a_id, tb, b_id, &memo, &visiting)
}

@(private)
type_equal_memo :: proc(ta: ^Table, a_id: ID, tb: ^Table, b_id: ID, memo: ^map[Type_Pair]bool, visiting: ^map[Type_Pair]bool) -> bool {
	pair := Type_Pair{a_id, b_id}
	if v, ok := memo[pair]; ok {
		return v
	}
	if visiting[pair] {
		// Optimistic for cycles; the outer comparison still validates every
		// non-cyclic edge.
		return true
	}
	visiting[pair] = true
	defer visiting[pair] = false

	ai := ta.infos[a_id]
	bi := tb.infos[b_id]
	ok := ai.kind == bi.kind && ai.is_enum == bi.is_enum && ai.is_distinct == bi.is_distinct &&
	      ai.is_rune == bi.is_rune && ai.endian == bi.endian &&
	      ai.size == bi.size && ai.align == bi.align && ai.array_len == bi.array_len &&
	      ai.is_sparse == bi.is_sparse && ai.enum_min_value == bi.enum_min_value &&
	      ai.enum_max_value == bi.enum_max_value && ai.bitset_lower == bi.bitset_lower &&
	      ai.bitset_upper == bi.bitset_upper && ai.string_encoding == bi.string_encoding &&
	      ai.mat_rows == bi.mat_rows && ai.mat_cols == bi.mat_cols &&
	      ai.mat_row_major == bi.mat_row_major && ai.is_fixed_cap == bi.is_fixed_cap &&
	      ai.soa_kind == bi.soa_kind
	if ok {
		ok = type_equal_memo(ta, ai.elem, tb, bi.elem, memo, visiting) &&
		     type_equal_memo(ta, ai.key_elem, tb, bi.key_elem, memo, visiting) &&
		     type_equal_memo(ta, ai.map_entry, tb, bi.map_entry, memo, visiting)
	}
	if ok {
		#partial switch ai.kind {
		case .Struct:
			ok = ai.struct_index >= 0 && ai.struct_index < len(ta.structs) &&
			     bi.struct_index >= 0 && bi.struct_index < len(tb.structs)
			if ok {
				as := ta.structs[ai.struct_index]
				bs := tb.structs[bi.struct_index]
				ok = len(as.fields) == len(bs.fields) && as.size == bs.size && as.align == bs.align &&
				     as.complete == bs.complete && as.is_raw_union == bs.is_raw_union &&
				     as.is_packed == bs.is_packed && as.is_simple == bs.is_simple &&
				     as.align_override == bs.align_override
				if ok {
					for af, i in as.fields {
						bf := bs.fields[i]
						if af.name != bf.name || af.offset != bf.offset || af.is_using != bf.is_using ||
						   af.is_subtype != bf.is_subtype || af.tag != bf.tag ||
						   !type_equal_memo(ta, af.type, tb, bf.type, memo, visiting) {
							ok = false
							break
						}
					}
				}
			}
		case .Union:
			ok = ai.union_index >= 0 && ai.union_index < len(ta.unions) &&
			     bi.union_index >= 0 && bi.union_index < len(tb.unions)
			if ok {
				au := ta.unions[ai.union_index]
				bu := tb.unions[bi.union_index]
				ok = len(au.variants) == len(bu.variants) && au.size == bu.size && au.align == bu.align &&
				     au.data_size == bu.data_size && au.tag_offset == bu.tag_offset &&
				     au.tag_size == bu.tag_size && au.no_nil == bu.no_nil &&
				     au.shared_nil == bu.shared_nil && au.complete == bu.complete
				if ok {
					for av, i in au.variants {
						if !type_equal_memo(ta, av, tb, bu.variants[i], memo, visiting) {
							ok = false
							break
						}
					}
				}
			}
		case .Procedure:
			ok = ai.proc_index >= 0 && ai.proc_index < len(ta.proc_types) &&
			     bi.proc_index >= 0 && bi.proc_index < len(tb.proc_types)
			if ok {
				ap := ta.proc_types[ai.proc_index]
				bp := tb.proc_types[bi.proc_index]
				ok = ap.is_never == bp.is_never && ap.is_variadic == bp.is_variadic && ap.is_contextless == bp.is_contextless &&
				     ap.variadic_index == bp.variadic_index && len(ap.params) == len(bp.params) &&
				     len(ap.returns) == len(bp.returns) && len(ap.param_names) == len(bp.param_names)
				if ok {
					for v, i in ap.params {
						if !type_equal_memo(ta, v, tb, bp.params[i], memo, visiting) {
							ok = false
							break
						}
					}
				}
				if ok {
					for v, i in ap.returns {
						if !type_equal_memo(ta, v, tb, bp.returns[i], memo, visiting) {
							ok = false
							break
						}
					}
				}
				if ok {
					ok = type_equal_memo(ta, ap.variadic_elem, tb, bp.variadic_elem, memo, visiting)
				}
			}
		}
	}
	memo[pair] = ok
	return ok
}

// ---------------------------------------------------------------------------
// Generic instantiation identity
// ---------------------------------------------------------------------------

// Instantiation_Int_Bound / Instantiation_String_Bound are the portable form
// of a `$N: int` / `$S: string` generic bound value. They are part of a
// specialization's identity exactly like type bounds.
Instantiation_Int_Bound :: struct {
	name:  string,
	value: i64,
}

Instantiation_String_Bound :: struct {
	name:  string,
	value: string,
}

// INSTANTIATION_KEY_FORMAT is the leading marker of instantiation keys. Bump
// it whenever the encoding below changes: stored specializations are then
// simply not matched instead of being misread.
INSTANTIATION_KEY_FORMAT :: "i1"

// instantiation_key is the portable identity of one generic specialization:
//
//   i1|s<len>:<template name>|o<ordinal>
//     |b<count>|  {x|  or t<len>:<canonical type key>}
//     |n<count>|  {<len>:<name>=<i64>}
//     |z<count>|  {<len>:<name>=<len>:<value>}
//
// template_name is the flattened declaration name and decl_ordinal the index
// of the declaration among same-named templates (overloads). Type bounds are
// canonical type keys, so the identity survives a process boundary; `x` marks
// a parameter bound by an int/string value instead of a type. Int and string
// bounds are sorted by name so the key does not depend on inference order.
//
// ok is false when a bound type has no portable key (a cycle without a
// nominal anchor or an unknown kind): the caller must not store that
// specialization. The returned key is owned by the caller.
instantiation_key :: proc(
	t: ^Table,
	template_name: string,
	decl_ordinal: int,
	bounds: []ID,
	int_bounds: []Instantiation_Int_Bound,
	string_bounds: []Instantiation_String_Bound,
) -> (key: string, ok: bool) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, "%s|s%d:%s|o%d|b%d|", INSTANTIATION_KEY_FORMAT, len(template_name), template_name, decl_ordinal, len(bounds))
	any_failed := false
	for id in bounds {
		if id == INVALID {
			fmt.sbprintf(&b, "x|")
			continue
		}
		if int(id) < 0 || int(id) >= len(t.infos) {
			return "", false
		}
		k, k_ok := type_key_ok(t, id)
		defer delete(k)
		if !k_ok {
			any_failed = true
		}
		fmt.sbprintf(&b, "t%d:%s|", len(k), k)
	}
	ibs := make([]Instantiation_Int_Bound, len(int_bounds))
	defer delete(ibs)
	copy(ibs, int_bounds)
	slice.sort_by(ibs, proc(a, b: Instantiation_Int_Bound) -> bool {
		if a.name != b.name {
			return a.name < b.name
		}
		return a.value < b.value
	})
	fmt.sbprintf(&b, "n%d|", len(ibs))
	for ib in ibs {
		fmt.sbprintf(&b, "%d:%s=%d|", len(ib.name), ib.name, ib.value)
	}
	sbs := make([]Instantiation_String_Bound, len(string_bounds))
	defer delete(sbs)
	copy(sbs, string_bounds)
	slice.sort_by(sbs, proc(a, b: Instantiation_String_Bound) -> bool {
		if a.name != b.name {
			return a.name < b.name
		}
		return a.value < b.value
	})
	fmt.sbprintf(&b, "z%d|", len(sbs))
	for sb in sbs {
		fmt.sbprintf(&b, "%d:%s=%d:%s|", len(sb.name), sb.name, len(sb.value), sb.value)
	}
	if any_failed {
		return strings.clone(strings.to_string(b)), false
	}
	return strings.clone(strings.to_string(b)), true
}
