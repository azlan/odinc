// Serialization of the in-memory emission replay state (Emit_Cache).
//
// The incremental daemon keeps an Emit_Cache in memory: the previous module's
// text/data/rodata, per-procedure ranges and every fixup list, so a later
// request can replay unchanged procedures. This file persists that state so a
// fresh process (no daemon) can resume from it: src/driver/emit_persist.odin
// keys the blob, validates the program shape, and decides which procedures
// changed from the stored per-procedure content hashes.
//
// The format is versioned and every count is bounds-checked against the
// remaining input before an allocation, so a corrupt or truncated blob is
// rejected (import returns false) instead of trusted. Nothing in the payload
// is trusted on its own: the caller re-validates it against the checked
// program (cache_compatible) and the per-procedure hashes before replaying.
//
// Scalars are little-endian fixed width. Arrays of plain data are stored as
// their native bytes (the blob is local to one compiler/machine, and the
// compiler fingerprint is part of the key); anything owning a string is
// written field by field. Layouts are versioned, so a compiler change is a
// format change like any other.

package x64

import checked "../../checked"
import types "../../types"
import elf "../../object/elf"

@(private)
EMIT_CACHE_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'E', 'C', '0', '1'}

@(private)
EMIT_CACHE_VERSION :: u16(7)

@(private)
EIO_Writer :: struct {
	buf: [dynamic]u8,
}

@(private)
eio_u8 :: proc(w: ^EIO_Writer, v: u8) {
	append(&w.buf, v)
}

@(private)
eio_u16 :: proc(w: ^EIO_Writer, v: u16) {
	n := len(w.buf)
	resize(&w.buf, n + 2)
	b := w.buf[n:]
	b[0] = u8(v)
	b[1] = u8(v >> 8)
}

@(private)
eio_u32 :: proc(w: ^EIO_Writer, v: u32) {
	n := len(w.buf)
	resize(&w.buf, n + 4)
	b := w.buf[n:]
	for i in 0 ..< 4 {
		b[i] = u8(v >> uint(i * 8))
	}
}

@(private)
eio_u64 :: proc(w: ^EIO_Writer, v: u64) {
	n := len(w.buf)
	resize(&w.buf, n + 8)
	b := w.buf[n:]
	for i in 0 ..< 8 {
		b[i] = u8(v >> uint(i * 8))
	}
}

@(private)
eio_int :: proc(w: ^EIO_Writer, v: int) {
	eio_u64(w, u64(v))
}

@(private)
eio_bool :: proc(w: ^EIO_Writer, v: bool) {
	eio_u8(w, 1 if v else 0)
}

@(private)
eio_raw :: proc(w: ^EIO_Writer, p: rawptr, n: int) {
	if n <= 0 {
		return
	}
	off := len(w.buf)
	resize(&w.buf, off + n)
	src := (cast([^]u8)p)[:n]
	copy(w.buf[off:], src)
}

@(private)
eio_bytes :: proc(w: ^EIO_Writer, s: []u8) {
	eio_u32(w, u32(len(s)))
	eio_raw(w, raw_data(s), len(s))
}

@(private)
eio_str :: proc(w: ^EIO_Writer, s: string) {
	eio_u32(w, u32(len(s)))
	if len(s) > 0 {
		eio_raw(w, raw_data(s), len(s))
	}
}

// eio_pod_write stores a slice of plain data as one length plus its bytes.
@(private)
eio_pod_write :: proc(w: ^EIO_Writer, s: []$T) {
	eio_u32(w, u32(len(s)))
	if len(s) > 0 {
		eio_raw(w, raw_data(s), len(s) * size_of(T))
	}
}

@(private)
EIO_Reader :: struct {
	buf: []u8,
	pos: int,
	ok:  bool,
}

@(private)
eio_need :: proc(r: ^EIO_Reader, n: int) -> bool {
	if !r.ok || n < 0 || r.pos + n > len(r.buf) {
		r.ok = false
		return false
	}
	return true
}

@(private)
eio_ru8 :: proc(r: ^EIO_Reader) -> u8 {
	if !eio_need(r, 1) {
		return 0
	}
	v := r.buf[r.pos]
	r.pos += 1
	return v
}

@(private)
eio_ru16 :: proc(r: ^EIO_Reader) -> u16 {
	if !eio_need(r, 2) {
		return 0
	}
	v := u16(r.buf[r.pos]) | u16(r.buf[r.pos + 1]) << 8
	r.pos += 2
	return v
}

@(private)
eio_ru32 :: proc(r: ^EIO_Reader) -> u32 {
	if !eio_need(r, 4) {
		return 0
	}
	b := r.buf[r.pos:]
	r.pos += 4
	return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24
}

@(private)
eio_ru64 :: proc(r: ^EIO_Reader) -> u64 {
	if !eio_need(r, 8) {
		return 0
	}
	b := r.buf[r.pos:]
	r.pos += 8
	v := u64(0)
	for i in 0 ..< 8 {
		v |= u64(b[i]) << uint(i * 8)
	}
	return v
}

@(private)
eio_rint :: proc(r: ^EIO_Reader) -> int {
	return int(eio_ru64(r))
}

@(private)
eio_rbool :: proc(r: ^EIO_Reader) -> bool {
	return eio_ru8(r) != 0
}

@(private)
eio_rraw :: proc(r: ^EIO_Reader, p: rawptr, n: int) -> bool {
	if n <= 0 {
		return true
	}
	if !eio_need(r, n) {
		return false
	}
	dst := (cast([^]u8)p)[:n]
	copy(dst, r.buf[r.pos:])
	r.pos += n
	return true
}

@(private)
eio_rbytes :: proc(r: ^EIO_Reader) -> []u8 {
	n := int(eio_ru32(r))
	if !eio_need(r, n) {
		return nil
	}
	s := r.buf[r.pos:r.pos + n]
	r.pos += n
	return s
}

@(private)
eio_rstring :: proc(r: ^EIO_Reader) -> string {
	n := int(eio_ru32(r))
	if !eio_need(r, n) {
		return ""
	}
	s := string(r.buf[r.pos:r.pos + n])
	r.pos += n
	return s
}

// eio_count reads a length prefix and rejects counts larger than the remaining
// input could possibly describe: a corrupt file must not drive an allocation.
@(private)
eio_count :: proc(r: ^EIO_Reader, min_entry: int) -> int {
	n := int(eio_ru32(r))
	if !r.ok || n < 0 || (min_entry > 0 && n > (len(r.buf) - r.pos) / min_entry) {
		r.ok = false
		return 0
	}
	return n
}

@(private)
eio_pod_read :: proc(r: ^EIO_Reader, $T: typeid) -> []T {
	n := eio_count(r, size_of(T))
	if n == 0 {
		return nil
	}
	out := make([]T, n)
	if !eio_rraw(r, raw_data(out), n * size_of(T)) {
		delete(out)
		return nil
	}
	return out
}

@(private)
eio_span_write :: proc(w: ^EIO_Writer, s: Span) {
	eio_int(w, s.lo)
	eio_int(w, s.hi)
}

@(private)
eio_span_read :: proc(r: ^EIO_Reader) -> Span {
	lo := eio_rint(r)
	hi := eio_rint(r)
	return Span{lo = lo, hi = hi}
}

@(private)
eio_range_write :: proc(w: ^EIO_Writer, rr: Proc_Emit_Range) {
	eio_bool(w, rr.valid)
	eio_int(w, rr.alias)
	eio_int(w, rr.start)
	eio_int(w, rr.end)
	eio_span_write(w, rr.call_fixups)
	eio_span_write(w, rr.proc_value_fixups)
	eio_span_write(w, rr.helper_call_fixups)
	eio_span_write(w, rr.hasher_value_fixups)
	eio_span_write(w, rr.memcmp_fixups)
	eio_span_write(w, rr.bounds_fixups)
	eio_span_write(w, rr.relocations)
	eio_span_write(w, rr.ti_fixups)
	eio_span_write(w, rr.ti_table_relocs)
	eio_span_write(w, rr.map_info_fixups)
	eio_span_write(w, rr.map_cell_fixups)
	eio_span_write(w, rr.static_temp_fixups)
	eio_span_write(w, rr.deep_eq_fixups)
	eio_span_write(w, rr.rodata_proc_fixups)
	eio_span_write(w, rr.rodata)
	eio_span_write(w, rr.data)
}

@(private)
eio_range_read :: proc(r: ^EIO_Reader) -> Proc_Emit_Range {
	rr: Proc_Emit_Range
	rr.valid = eio_rbool(r)
	rr.alias = eio_rint(r)
	rr.start = eio_rint(r)
	rr.end = eio_rint(r)
	rr.call_fixups = eio_span_read(r)
	rr.proc_value_fixups = eio_span_read(r)
	rr.helper_call_fixups = eio_span_read(r)
	rr.hasher_value_fixups = eio_span_read(r)
	rr.memcmp_fixups = eio_span_read(r)
	rr.bounds_fixups = eio_span_read(r)
	rr.relocations = eio_span_read(r)
	rr.ti_fixups = eio_span_read(r)
	rr.ti_table_relocs = eio_span_read(r)
	rr.map_info_fixups = eio_span_read(r)
	rr.map_cell_fixups = eio_span_read(r)
	rr.static_temp_fixups = eio_span_read(r)
	rr.deep_eq_fixups = eio_span_read(r)
	rr.rodata_proc_fixups = eio_span_read(r)
	rr.rodata = eio_span_read(r)
	rr.data = eio_span_read(r)
	return rr
}

// EIO_Reloc is the string-free part of an elf.Relocation: the symbol name is
// written separately so a pointer is never persisted.
@(private)
EIO_Reloc :: struct {
	offset:   u64,
	kind:     u32,
	target:   u8,
	section:  u8,
	_pad:     u16,
	addend:   i64,
}

// emit_cache_export serializes the replay state plus the per-procedure
// identity it was produced with: the procedure names (index-aligned with the
// program) and their checked-content hashes.
emit_cache_export :: proc(cache: ^Emit_Cache, hashes: []Proc_Hash, names: []string) -> []u8 {
	w := EIO_Writer{}
	defer delete(w.buf)
	// One upper-bound reservation: the payload is hundreds of KB to a few MB
	// and repeated growth copies dominate the export otherwise.
	est := 4096 + len(cache.text) + len(cache.rodata) + len(cache.data)
	est += len(cache.relocations) * 32
	for rel in cache.relocations {
		est += len(rel.symbol)
	}
	// Proc_Emit_Range is 19 spans plus a bool and two ints (~296 bytes): the
	// bound must stay above it, or the export buffer regrows once over 13 MB.
	est += len(cache.proc_ranges) * 320 + len(cache.offsets) * 8
	est += (len(cache.call_fixups) + len(cache.proc_value_fixups) + len(cache.helper_call_fixups)) * 16
	est += (len(cache.hasher_value_fixups) + len(cache.memcmp_fixups) + len(cache.ti_fixups) + len(cache.map_info_fixups) + len(cache.map_cell_fixups)) * 16
	est += (len(cache.bounds_fixups) + len(cache.ti_table_relocs) + len(cache.global_offsets) + len(cache.tls_offsets)) * 8
	est += (len(cache.hasher_entries) + len(cache.equal_entries) + len(cache.map_info_entries) + len(cache.map_cell_entries)) * 16
	est += len(cache.reach) + len(cache.reach_globals) + len(cache.needed_ti_keys) * 8 + len(cache.ti_addends) * 8
	est += len(cache.proc_ti_needs) * (size_of(Ti_Need) + 4) + len(cache.other_ti_needs) * 8
	for e in cache.rodata_strings {
		est += len(e.key) + 24
	}
	est += len(hashes) * 16
	for i in 0 ..< len(hashes) {
		if i < len(names) {
			est += len(names[i]) + 4
		}
	}
	reserve(&w.buf, est)

	for b in EMIT_CACHE_MAGIC {
		eio_u8(&w, b)
	}
	eio_u16(&w, EMIT_CACHE_VERSION)
	eio_u16(&w, 0)
	eio_u32(&w, u32(len(hashes)))
	for i in 0 ..< len(hashes) {
		eio_u64(&w, hashes[i].a)
		eio_u64(&w, hashes[i].b)
		eio_str(&w, names[i] if i < len(names) else "")
	}

	eio_bool(&w, cache.valid)
	eio_bool(&w, cache.freestanding)
	eio_u32(&w, u32(cache.backend))
	eio_int(&w, cache.proc_count)
	eio_int(&w, cache.global_count)
	eio_int(&w, cache.type_count)
	eio_u64(&w, cache.types_fp)
	eio_bool(&w, cache.helpers_empty)

	eio_pod_write(&w, cache.reach)
	eio_pod_write(&w, cache.reach_globals)
	// The type-info needs are stored split (per procedure and the rest), never
	// as the merged set: a replay must be able to replace a changed
	// procedure's needs instead of only adding to the old ones. needed_ti_keys
	// is derived from these on import.
	eio_pod_write(&w, cache.proc_ti_needs)
	eio_pod_write(&w, cache.other_ti_needs)
	eio_bytes(&w, cache.text)
	eio_bytes(&w, cache.rodata)
	eio_bytes(&w, cache.data)
	eio_u32(&w, u32(len(cache.relocations)))
	for rel in cache.relocations {
		pr := EIO_Reloc{
			offset  = rel.offset,
			kind    = u32(rel.kind),
			target  = u8(rel.target),
			section = u8(rel.reloc_section),
			addend  = rel.addend,
		}
		eio_raw(&w, rawptr(&pr), size_of(EIO_Reloc))
		eio_str(&w, rel.symbol)
	}
	eio_pod_write(&w, cache.offsets)
	eio_range_write(&w, cache.entry)
	eio_pod_write(&w, cache.proc_ranges)

	eio_pod_write(&w, cache.call_fixups)
	eio_pod_write(&w, cache.proc_value_fixups)
	eio_pod_write(&w, cache.helper_call_fixups)
	eio_pod_write(&w, cache.hasher_value_fixups)
	eio_pod_write(&w, cache.memcmp_fixups)
	eio_pod_write(&w, cache.bounds_fixups)
	eio_pod_write(&w, cache.ti_fixups)
	eio_pod_write(&w, cache.ti_table_relocs)
	eio_pod_write(&w, cache.map_info_fixups)
	eio_pod_write(&w, cache.map_cell_fixups)
	eio_pod_write(&w, cache.static_temp_fixups)
	eio_pod_write(&w, cache.deep_eq_fixups)
	eio_pod_write(&w, cache.rodata_proc_fixups)

	eio_int(&w, cache.ti_data_start)
	eio_pod_write(&w, cache.ti_addends)
	eio_u64(&w, u64(cache.ti_table_addend))
	eio_range_write(&w, cache.ti_region)
	eio_pod_write(&w, cache.hasher_entries)
	eio_pod_write(&w, cache.equal_entries)
	eio_pod_write(&w, cache.map_info_entries)
	eio_pod_write(&w, cache.map_cell_entries)
	eio_u32(&w, u32(len(cache.rodata_strings)))
	for e in cache.rodata_strings {
		eio_int(&w, e.owner)
		eio_int(&w, e.off)
		eio_str(&w, e.key)
	}
	eio_int(&w, cache.hash_bytes_off)
	eio_int(&w, cache.eq_bytes_off)
	eio_int(&w, cache.hash_cstr_off)
	eio_int(&w, cache.eq_cstr_off)

	eio_pod_write(&w, cache.global_offsets)
	eio_pod_write(&w, cache.tls_offsets)
	eio_int(&w, cache.tls_template_off)
	eio_int(&w, cache.tls_template_size)
	eio_int(&w, cache.tls_block_size)
	eio_int(&w, cache.tls_align)
	eio_int(&w, cache.tls_registry_off)
	eio_int(&w, cache.tls_lock_off)
	eio_int(&w, cache.tls_addr_off)

	out := make([]u8, len(w.buf))
	copy(out, w.buf[:])
	return out
}

// emit_cache_import parses a blob produced by emit_cache_export. It returns
// false on any malformed input; on false the outputs are unspecified and the
// caller must discard them.
emit_cache_import :: proc(data: []u8, cache: ^Emit_Cache, hashes: ^[]Proc_Hash, names: ^[]string) -> bool {
	r := EIO_Reader{buf = data, ok = true}
	for b in EMIT_CACHE_MAGIC {
		if eio_ru8(&r) != b {
			return false
		}
	}
	if eio_ru16(&r) != EMIT_CACHE_VERSION {
		return false
	}
	_ = eio_ru16(&r) // flags
	n_hashes := eio_count(&r, 16 + 4)
	if !r.ok {
		return false
	}
	if n_hashes > 0 {
		hs := make([]Proc_Hash, n_hashes)
		ns := make([]string, n_hashes)
		for i in 0 ..< n_hashes {
			hs[i].a = eio_ru64(&r)
			hs[i].b = eio_ru64(&r)
			ns[i] = eio_rstring(&r)
		}
		if !r.ok {
			delete(hs)
			delete(ns)
			return false
		}
		hashes^ = hs
		names^ = ns
	}

	cache.valid = eio_rbool(&r)
	cache.freestanding = eio_rbool(&r)
	cache.backend = Backend(eio_ru32(&r))
	cache.proc_count = eio_rint(&r)
	cache.global_count = eio_rint(&r)
	cache.type_count = eio_rint(&r)
	cache.types_fp = eio_ru64(&r)
	cache.helpers_empty = eio_rbool(&r)

	cache.reach = eio_pod_read(&r, bool)
	cache.reach_globals = eio_pod_read(&r, bool)
	cache.proc_ti_needs = eio_pod_read(&r, Ti_Need)
	cache.other_ti_needs = eio_pod_read(&r, types.ID)
	if r.ok {
		emit_cache_derive_needed_ti(cache)
	}
	if b := eio_rbytes(&r); b != nil {
		cache.text = make([]u8, len(b))
		copy(cache.text, b)
	}
	if b := eio_rbytes(&r); b != nil {
		cache.rodata = make([]u8, len(b))
		copy(cache.rodata, b)
	}
	if b := eio_rbytes(&r); b != nil {
		cache.data = make([]u8, len(b))
		copy(cache.data, b)
	}
	n := eio_count(&r, size_of(EIO_Reloc) + 4)
	if n > 0 {
		cache.relocations = make([]elf.Relocation, n)
		for i in 0 ..< n {
			pr: EIO_Reloc
			if !eio_rraw(&r, rawptr(&pr), size_of(EIO_Reloc)) {
				break
			}
			rel := &cache.relocations[i]
			rel.offset = pr.offset
			rel.kind = elf.Reloc_Kind(pr.kind)
			rel.target = elf.Reloc_Target(pr.target)
			rel.reloc_section = elf.Section_Kind(pr.section)
			rel.addend = pr.addend
			s := eio_rstring(&r)
			// The symbol string aliases the reader's buffer; copy it so the
			// cache does not depend on the blob staying alive.
			if len(s) > 0 {
				cp := make([]u8, len(s))
				copy(cp, s)
				rel.symbol = string(cp)
			}
		}
	}
	cache.offsets = eio_pod_read(&r, int)
	cache.entry = eio_range_read(&r)
	cache.proc_ranges = eio_pod_read(&r, Proc_Emit_Range)

	cache.call_fixups = eio_pod_read(&r, Call_Fixup)
	cache.proc_value_fixups = eio_pod_read(&r, Call_Fixup)
	cache.helper_call_fixups = eio_pod_read(&r, Call_Fixup)
	cache.hasher_value_fixups = eio_pod_read(&r, Hasher_Fixup)
	cache.memcmp_fixups = eio_pod_read(&r, Memcmp_Fixup)
	cache.bounds_fixups = eio_pod_read(&r, Bounds_Fixup)
	cache.ti_fixups = eio_pod_read(&r, Ti_Fixup)
	cache.ti_table_relocs = eio_pod_read(&r, int)
	cache.map_info_fixups = eio_pod_read(&r, Data_Reloc_Fixup)
	cache.map_cell_fixups = eio_pod_read(&r, Data_Reloc_Fixup)
	cache.static_temp_fixups = eio_pod_read(&r, Static_Temp_Fixup)
	cache.deep_eq_fixups = eio_pod_read(&r, Deep_Eq_Pending)
	cache.rodata_proc_fixups = eio_pod_read(&r, Rodata_Proc_Fixup)

	cache.ti_data_start = eio_rint(&r)
	cache.ti_addends = eio_pod_read(&r, i64)
	cache.ti_table_addend = i64(eio_ru64(&r))
	cache.ti_region = eio_range_read(&r)
	cache.hasher_entries = eio_pod_read(&r, Map_Entry)
	cache.equal_entries = eio_pod_read(&r, Map_Entry)
	cache.map_info_entries = eio_pod_read(&r, Map_Entry)
	cache.map_cell_entries = eio_pod_read(&r, Map_Entry)
	if n_rs := eio_count(&r, 8 + 8 + 4); n_rs > 0 {
		cache.rodata_strings = make([]Rodata_String_Entry, n_rs)
		for i in 0 ..< n_rs {
			cache.rodata_strings[i].owner = eio_rint(&r)
			cache.rodata_strings[i].off = eio_rint(&r)
			if s := eio_rstring(&r); len(s) > 0 {
				// Copy: the cache must not depend on the blob staying alive.
				cp := make([]u8, len(s))
				copy(cp, s)
				cache.rodata_strings[i].key = string(cp)
			}
		}
	}
	cache.hash_bytes_off = eio_rint(&r)
	cache.eq_bytes_off = eio_rint(&r)
	cache.hash_cstr_off = eio_rint(&r)
	cache.eq_cstr_off = eio_rint(&r)

	cache.global_offsets = eio_pod_read(&r, int)
	cache.tls_offsets = eio_pod_read(&r, int)
	cache.tls_template_off = eio_rint(&r)
	cache.tls_template_size = eio_rint(&r)
	cache.tls_block_size = eio_rint(&r)
	cache.tls_align = eio_rint(&r)
	cache.tls_registry_off = eio_rint(&r)
	cache.tls_lock_off = eio_rint(&r)
	cache.tls_addr_off = eio_rint(&r)

	return r.ok && r.pos == len(r.buf)
}

// emit_cache_compatible reports whether a loaded cache matches the program
// being emitted: same shape, type table and reach sets. allow_helpers admits a
// previous emission that used shared helper code; it is only sound for a pure
// replay (the caller passes true when no procedure changed), where every byte
// comes from the entry and no new helper can be emitted. The replay itself
// re-verifies reachability of the changed procedures (emit_module_replay).
emit_cache_compatible :: proc(cache: ^Emit_Cache, program: ^checked.Program, freestanding: bool, backend: Backend, allow_helpers := false) -> bool {
	return cache_compatible(cache, program, freestanding, backend, allow_helpers)
}

// emit_program_freestanding reports whether the program links with no foreign
// dependency, i.e. whether emission uses the freestanding (static) layout.
emit_program_freestanding :: proc(program: ^checked.Program) -> bool {
	for &pd in program.procs {
		if pd.is_foreign {
			return false
		}
	}
	for &gl in program.globals {
		if gl.is_foreign {
			return false
		}
	}
	return true
}
