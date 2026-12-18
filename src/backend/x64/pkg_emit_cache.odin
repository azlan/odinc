// Package-level emission cache.
//
// The per-package interface cache (docs/export_data_design.md) lets `check`
// skip re-checking an imported package, but `build` still needs checked bodies
// to emit machine code. This cache stores the *emitted* result of a package's
// procedures - text bytes, fixup lists, relocations, and the .rodata/.data
// contributions they append - keyed by the same per-package interface key, so
// a later build can splice the bytes back into the module instead of running
// the emitter for those procedures.
//
// Key: H(interface_key(package), "odinc-pkgobj-v1", backend flags) combined
// with a program-shape fingerprint (procedure names in order, global
// names/types in order, type table fingerprint, freestanding/backend). The
// shape fingerprint is the soundness gate of this first slice: a cached
// procedure embeds program-wide indices (callee procedure indices, type IDs,
// global data offsets), so it may only be replayed into a program with the
// same shape. Cross-program reuse needs those references to be relocated
// symbolically (by proc name, type key, global name); that is documented as
// remaining work.
//
// Per procedure the record is self-contained and is only stored when the
// emitter's output for it depends on nothing but the checked body and that
// shape:
//   - no shared hash/equality/map helper code was emitted inside it,
//   - no .text-relative relocation target,
//   - every .rodata reference points into the procedure's own rodata span,
//   - every .data reference points at a global or the procedure's own span.
// Replay re-bases all text-relative offsets by the text delta, so the package
// may move when the main package's code changes. .rodata/.data spans are only
// replayed when the section length at that point is unchanged, which keeps
// every stored addend valid.
//
// The cache is off by default (ODINC_PKG_EMIT_CACHE=1), direct backend only,
// dynamic (non-freestanding) output only. Any miss, mismatch or read error
// falls back to the normal emitter.

package x64

import checked "../../checked"
import types "../../types"
import elf "../../object/elf"
import "core:fmt"
import "core:os"

// Pkg_Key is a per-package content key. The driver derives it from the same
// interface key the check cache uses.
Pkg_Key :: struct {
	a: u64,
	b: u64,
}

@(private)
PKG_EMIT_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'X', 'P', 'K', '1'}

@(private)
PKG_EMIT_VERSION :: u16(1)

// Pkg_Proc_Record is one procedure's whole contribution to the module.
Pkg_Proc_Record :: struct {
	name:              string,
	text_start:        int,
	rodata_start:      int,
	data_start:        int,
	text:              []u8,
	call_fixups:       []Call_Fixup,
	proc_value_fixups: []Call_Fixup,
	bounds_fixups:     []Bounds_Fixup,
	relocations:       []elf.Relocation,
	ti_fixups:         []Ti_Fixup,
	// Relocation indices of the two lists above, relative to the record's
	// first relocation.
	ti_table_relocs: []int,
	rodata:          []u8,
	data:            []u8,
}

// Pkg_Emit_Entry is one loaded package blob. Strings (record names, relocation
// symbols) point into `buffer`, which is owned by the entry.
Pkg_Emit_Entry :: struct {
	key:            Pkg_Key,
	buffer:         []u8,
	global_offsets: []int,
	records:        []Pkg_Proc_Record,
	by_name:        map[string]int,
	// Lazily validated against the module being emitted.
	offsets_ok: bool,
}

Pkg_Emit_Cache :: struct {
	// Cache directory and one key per loaded package (index 0 = main).
	dir:          string,
	keys:         []Pkg_Key,
	entries:      []^Pkg_Emit_Entry,
	loaded:       []bool,
	shape_fp:     u64,
	shape_ready:  bool,
	freestanding: bool,
	backend:      Backend,
	// Per program procedure: replayed this run.
	replayed:     []bool,
	// Per package: at least one procedure was replayed (its stored entry is
	// kept instead of being rewritten).
	pkg_replayed: []bool,
}

pkg_emit_cache_init :: proc(c: ^Pkg_Emit_Cache, dir: string, keys: []Pkg_Key) {
	c.dir = dir
	c.keys = keys
	c.entries = make([]^Pkg_Emit_Entry, len(keys))
	c.loaded = make([]bool, len(keys))
}

pkg_emit_cache_destroy :: proc(c: ^Pkg_Emit_Cache) {
	for e in c.entries {
		if e != nil {
			pkg_entry_destroy(e)
		}
	}
	delete(c.entries)
	delete(c.loaded)
	delete(c.replayed)
	delete(c.pkg_replayed)
	c^ = {}
}

// pkg_emit_cache_prepare computes the shape fingerprint once the module's
// emission parameters are known.
pkg_emit_cache_prepare :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, freestanding: bool, backend: Backend) {
	if c.shape_ready {
		return
	}
	c.freestanding = freestanding
	c.backend = backend
	c.shape_fp = pkg_shape_fp(program, freestanding, backend)
	c.replayed = make([]bool, len(program.procs))
	c.pkg_replayed = make([]bool, len(c.keys))
	c.shape_ready = true
}

@(private)
pkg_shape_hash :: proc(h: ^u64, v: u64) {
	h^ = (h^ ~ v) * 0x100000001b3
}

@(private)
pkg_shape_hash_string :: proc(h: ^u64, s: string) {
	pkg_shape_hash(h, u64(len(s)))
	for i in 0 ..< len(s) {
		pkg_shape_hash(h, u64(s[i]))
	}
}

// pkg_shape_fp hashes everything a cached procedure's bytes embed by index or
// offset: procedure order/names, global order/names/types, and the type table.
@(private)
pkg_shape_fp :: proc(program: ^checked.Program, freestanding: bool, backend: Backend) -> u64 {
	h: u64 = 0xcbf29ce484222325
	pkg_shape_hash(&h, 0x9e3779b97f4a7c15)
	pkg_shape_hash(&h, u64(backend))
	pkg_shape_hash(&h, 1 if freestanding else 0)
	pkg_shape_hash(&h, u64(len(program.procs)))
	for &pd in program.procs {
		pkg_shape_hash_string(&h, pd.name)
		pkg_shape_hash(&h, 1 if pd.is_foreign else 0)
	}
	pkg_shape_hash(&h, u64(len(program.globals)))
	for &g in program.globals {
		pkg_shape_hash_string(&h, g.name)
		pkg_shape_hash(&h, u64(g.type))
		pkg_shape_hash(&h, 1 if g.is_foreign else 0)
		pkg_shape_hash(&h, 1 if g.is_thread_local else 0)
	}
	pkg_shape_hash(&h, u64(len(program.types.infos)))
	pkg_shape_hash(&h, types_fingerprint(program))
	return h
}

// pkg_index_of_proc returns the flattened package index encoded in a mangled
// name ("__pkgN$..."), or -1 for main/synthesized procedures.
@(private)
pkg_index_of_proc :: proc(name: string) -> int {
	if len(name) < 7 || name[0] != '_' || name[1] != '_' || name[2] != 'p' || name[3] != 'k' || name[4] != 'g' {
		return -1
	}
	i := 5
	idx := 0
	digits := 0
	for i < len(name) && name[i] >= '0' && name[i] <= '9' {
		idx = idx * 10 + int(name[i] - '0')
		i += 1
		digits += 1
	}
	if digits == 0 || i >= len(name) || name[i] != '$' {
		return -1
	}
	return idx
}

// pkg_proc_is_specialization reports whether the name carries a generic
// specialization suffix ("Template$serial", i.e. a second '$'). A
// specialization's code depends on bounds from the instantiating package, so
// it is never cached by this slice.
@(private)
pkg_proc_is_specialization :: proc(name: string) -> bool {
	dollars := 0
	for i in 0 ..< len(name) {
		if name[i] == '$' {
			dollars += 1
			if dollars > 1 {
				return true
			}
		}
	}
	return false
}

@(private)
pkg_emit_path :: proc(dir: string, key: Pkg_Key, shape: u64) -> string {
	sub := fmt.aprintf("%s/pkgobj", dir)
	defer delete(sub)
	return fmt.aprintf("%s/%016x%016x-%016x.bin", sub, key.a, key.b, shape)
}

// ---------------------------------------------------------------------------
// Blob format
// ---------------------------------------------------------------------------

@(private)
Pkg_Reader :: struct {
	buf: []u8,
	pos: int,
	ok:  bool,
}

@(private)
pk_need :: proc(r: ^Pkg_Reader, n: int) -> bool {
	if !r.ok || n < 0 || r.pos + n > len(r.buf) {
		r.ok = false
		return false
	}
	return true
}

@(private)
pk_u8 :: proc(r: ^Pkg_Reader) -> u8 {
	if !pk_need(r, 1) {
		return 0
	}
	v := r.buf[r.pos]
	r.pos += 1
	return v
}

@(private)
pk_u16 :: proc(r: ^Pkg_Reader) -> u16 {
	if !pk_need(r, 2) {
		return 0
	}
	v := u16(r.buf[r.pos]) | u16(r.buf[r.pos + 1]) << 8
	r.pos += 2
	return v
}

@(private)
pk_u32 :: proc(r: ^Pkg_Reader) -> u32 {
	if !pk_need(r, 4) {
		return 0
	}
	b := r.buf[r.pos:]
	r.pos += 4
	return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24
}

@(private)
pk_u64 :: proc(r: ^Pkg_Reader) -> u64 {
	if !pk_need(r, 8) {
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
pk_i64 :: proc(r: ^Pkg_Reader) -> i64 {
	return i64(pk_u64(r))
}

@(private)
pk_bytes :: proc(r: ^Pkg_Reader, n: int) -> []u8 {
	if !pk_need(r, n) {
		return nil
	}
	s := r.buf[r.pos:r.pos + n]
	r.pos += n
	return s
}

@(private)
pk_string :: proc(r: ^Pkg_Reader) -> string {
	n := int(pk_u32(r))
	if !pk_need(r, n) {
		return ""
	}
	s := string(r.buf[r.pos:r.pos + n])
	r.pos += n
	return s
}

@(private)
Pkg_Writer :: struct {
	buf: [dynamic]u8,
}

@(private)
pw_u8 :: proc(w: ^Pkg_Writer, v: u8) {
	append(&w.buf, v)
}

@(private)
pw_u16 :: proc(w: ^Pkg_Writer, v: u16) {
	append(&w.buf, u8(v), u8(v >> 8))
}

@(private)
pw_u32 :: proc(w: ^Pkg_Writer, v: u32) {
	for i in 0 ..< 4 {
		append(&w.buf, u8(v >> uint(i * 8)))
	}
}

@(private)
pw_u64 :: proc(w: ^Pkg_Writer, v: u64) {
	for i in 0 ..< 8 {
		append(&w.buf, u8(v >> uint(i * 8)))
	}
}

@(private)
pw_i64 :: proc(w: ^Pkg_Writer, v: i64) {
	pw_u64(w, u64(v))
}

@(private)
pw_string :: proc(w: ^Pkg_Writer, s: string) {
	pw_u32(w, u32(len(s)))
	for b in transmute([]u8)s {
		append(&w.buf, b)
	}
}

@(private)
pw_bytes :: proc(w: ^Pkg_Writer, s: []u8) {
	pw_u32(w, u32(len(s)))
	append(&w.buf, ..s)
}

// ---------------------------------------------------------------------------
// Load / save
// ---------------------------------------------------------------------------

@(private)
pkg_entry_destroy :: proc(e: ^Pkg_Emit_Entry) {
	for &rec in e.records {
		delete(rec.text)
		delete(rec.call_fixups)
		delete(rec.proc_value_fixups)
		delete(rec.bounds_fixups)
		delete(rec.relocations)
		delete(rec.ti_fixups)
		delete(rec.ti_table_relocs)
		delete(rec.rodata)
		delete(rec.data)
	}
	delete(e.buffer)
	delete(e.global_offsets)
	delete(e.records)
	delete(e.by_name)
	free(e)
}

@(private)
pkg_entry_parse :: proc(e: ^Pkg_Emit_Entry, shape: u64) -> bool {
	r := Pkg_Reader{buf = e.buffer, ok = true}
	magic := PKG_EMIT_MAGIC
	for i in 0 ..< 8 {
		if pk_u8(&r) != magic[i] {
			return false
		}
	}
	if pk_u16(&r) != PKG_EMIT_VERSION {
		return false
	}
	_ = pk_u16(&r) // flags
	if pk_u64(&r) != e.key.a || pk_u64(&r) != e.key.b || pk_u64(&r) != shape {
		return false
	}
	ng := int(pk_u32(&r))
	if !r.ok || ng < 0 || ng > len(e.buffer) {
		return false
	}
	e.global_offsets = make([]int, ng)
	for k in 0 ..< ng {
		e.global_offsets[k] = int(pk_i64(&r))
	}
	nr := int(pk_u32(&r))
	if !r.ok || nr < 0 || nr > len(e.buffer) {
		return false
	}
	e.records = make([]Pkg_Proc_Record, nr)
	e.by_name = make(map[string]int, nr)
	for k in 0 ..< nr {
		rec := &e.records[k]
		rec.name = pk_string(&r)
		if !r.ok || rec.name == "" {
			return false
		}
		rec.text_start = int(pk_i64(&r))
		rec.rodata_start = int(pk_i64(&r))
		rec.data_start = int(pk_i64(&r))
		rec.text = pk_bytes(&r, int(pk_u32(&r)))
		n := int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.call_fixups = make([]Call_Fixup, n)
		for j in 0 ..< n {
			rec.call_fixups[j] = Call_Fixup{disp_offset = int(pk_i64(&r)), callee = int(pk_i64(&r))}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.proc_value_fixups = make([]Call_Fixup, n)
		for j in 0 ..< n {
			rec.proc_value_fixups[j] = Call_Fixup{disp_offset = int(pk_i64(&r)), callee = int(pk_i64(&r))}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.bounds_fixups = make([]Bounds_Fixup, n)
		for j in 0 ..< n {
			rec.bounds_fixups[j] = Bounds_Fixup{disp_offset = int(pk_i64(&r))}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.relocations = make([]elf.Relocation, n)
		for j in 0 ..< n {
			rel := &rec.relocations[j]
			rel.offset = pk_u64(&r)
			rel.kind = elf.Reloc_Kind(pk_u32(&r))
			rel.target = elf.Reloc_Target(pk_u8(&r))
			rel.reloc_section = elf.Section_Kind(pk_u8(&r))
			rel.symbol = pk_string(&r)
			rel.addend = pk_i64(&r)
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.ti_fixups = make([]Ti_Fixup, n)
		for j in 0 ..< n {
			rec.ti_fixups[j] = Ti_Fixup{reloc_index = int(pk_i64(&r)), tid = types.ID(pk_u64(&r))}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.ti_table_relocs = make([]int, n)
		for j in 0 ..< n {
			rec.ti_table_relocs[j] = int(pk_i64(&r))
		}
		rec.rodata = pk_bytes(&r, int(pk_u32(&r)))
		rec.data = pk_bytes(&r, int(pk_u32(&r)))
		if !r.ok {
			return false
		}
		if _, dup := e.by_name[rec.name]; !dup {
			e.by_name[rec.name] = k
		}
	}
	return r.ok && r.pos == len(e.buffer)
}

@(private)
pkg_entry_load :: proc(c: ^Pkg_Emit_Cache, index: int) -> ^Pkg_Emit_Entry {
	if index < 0 || index >= len(c.keys) {
		return nil
	}
	if c.loaded[index] {
		return c.entries[index]
	}
	c.loaded[index] = true
	path := pkg_emit_path(c.dir, c.keys[index], c.shape_fp)
	defer delete(path)
	buf, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return nil
	}
	e := new(Pkg_Emit_Entry)
	e.buffer = buf
	e.key = c.keys[index]
	if !pkg_entry_parse(e, c.shape_fp) {
		pkg_entry_destroy(e)
		return nil
	}
	c.entries[index] = e
	return e
}

// pkg_reloc_is_patched_later reports whether a relocation's addend is filled in
// after procedure emission (type-info blobs and the dense type table).
@(private)
pkg_reloc_is_patched_later :: proc(m: ^Module_Builder, rr: Proc_Emit_Range, rel_index: int) -> bool {
	for fix in m.ti_fixups[rr.ti_fixups.lo:rr.ti_fixups.hi] {
		if fix.reloc_index == rel_index {
			return true
		}
	}
	for idx in m.ti_table_relocs[rr.ti_table_relocs.lo:rr.ti_table_relocs.hi] {
		if idx == rel_index {
			return true
		}
	}
	return false
}

// pkg_proc_cacheable decides whether one emitted procedure may be stored.
@(private)
pkg_proc_cacheable :: proc(m: ^Module_Builder, i: int, rr: Proc_Emit_Range) -> bool {
	if !rr.valid || rr.end <= rr.start {
		return false
	}
	if m.backend != .Direct || m.freestanding {
		return false
	}
	pd := &m.program.procs[i]
	if pd.is_foreign {
		return false
	}
	if pkg_index_of_proc(pd.name) <= 0 {
		return false
	}
	if pkg_proc_is_specialization(pd.name) {
		return false
	}
	if rr.helper_call_fixups.hi > rr.helper_call_fixups.lo {
		return false
	}
	if rr.hasher_value_fixups.hi > rr.hasher_value_fixups.lo {
		return false
	}
	if rr.map_info_fixups.hi > rr.map_info_fixups.lo {
		return false
	}
	if rr.map_cell_fixups.hi > rr.map_cell_fixups.lo {
		return false
	}
	for rel, k in m.relocations[rr.relocations.lo:rr.relocations.hi] {
		switch rel.target {
		case .Symbol:
		// Position independent: the linker resolves the symbol.
		case .Rodata:
			add := int(rel.addend) + 4
			if add < rr.rodata.lo || add >= rr.rodata.hi {
				return false
			}
		case .Data:
			add := int(rel.addend) + 4
			in_span := add >= rr.data.lo && add < rr.data.hi
			is_global := false
			for go in m.global_offsets {
				if go >= 0 && go == add {
					is_global = true
					break
				}
			}
			if !in_span && !is_global && !pkg_reloc_is_patched_later(m, rr, rr.relocations.lo + k) {
				return false
			}
		case .Text, .Bss:
			return false
		}
		if rel.reloc_section != .Text && rel.reloc_section != .Undefined {
			return false
		}
	}
	return true
}

// pkg_emit_try_replay splices a cached procedure at the current text position.
// It returns false (having changed nothing) when the procedure is not cached or
// any layout assumption no longer holds.
pkg_emit_try_replay :: proc(m: ^Module_Builder, offsets: []int, i: int, capture: ^Emit_Capture, c: ^Pkg_Emit_Cache) -> bool {
	if c == nil || !c.shape_ready || !replayed_valid(c) {
		return false
	}
	if m.backend != .Direct || m.freestanding {
		return false
	}
	pd := &m.program.procs[i]
	p := pkg_index_of_proc(pd.name)
	if p <= 0 {
		return false
	}
	e := pkg_entry_load(c, p)
	if e == nil {
		return false
	}
	if !e.offsets_ok {
		if len(e.global_offsets) != len(m.global_offsets) {
			return false
		}
		for off, k in e.global_offsets {
			if m.global_offsets[k] != off {
				return false
			}
		}
		e.offsets_ok = true
	}
	ri, found := e.by_name[pd.name]
	if !found {
		return false
	}
	rec := &e.records[ri]
	if len(m.rodata) != rec.rodata_start || len(m.data) != rec.data_start {
		return false
	}

	start := len(m.e.code)
	delta := start - rec.text_start
	append(&m.e.code, ..rec.text)

	live := Proc_Emit_Range{valid = true, start = start}

	lo := len(m.call_fixups)
	for fix in rec.call_fixups {
		append(&m.call_fixups, Call_Fixup{disp_offset = fix.disp_offset + delta, callee = fix.callee})
	}
	live.call_fixups = Span{lo = lo, hi = len(m.call_fixups)}

	lo = len(m.proc_value_fixups)
	for fix in rec.proc_value_fixups {
		append(&m.proc_value_fixups, Call_Fixup{disp_offset = fix.disp_offset + delta, callee = fix.callee})
	}
	live.proc_value_fixups = Span{lo = lo, hi = len(m.proc_value_fixups)}

	lo = len(m.bounds_fixups)
	for fix in rec.bounds_fixups {
		append(&m.bounds_fixups, Bounds_Fixup{disp_offset = fix.disp_offset + delta})
	}
	live.bounds_fixups = Span{lo = lo, hi = len(m.bounds_fixups)}

	reloc_base := len(m.relocations)
	for rel in rec.relocations {
		r2 := rel
		r2.offset = u64(int(rel.offset) + delta)
		append(&m.relocations, r2)
	}
	live.relocations = Span{lo = reloc_base, hi = len(m.relocations)}

	lo = len(m.ti_fixups)
	for fix in rec.ti_fixups {
		append(&m.ti_fixups, Ti_Fixup{reloc_index = reloc_base + fix.reloc_index, tid = fix.tid})
	}
	live.ti_fixups = Span{lo = lo, hi = len(m.ti_fixups)}

	lo = len(m.ti_table_relocs)
	for rel in rec.ti_table_relocs {
		append(&m.ti_table_relocs, reloc_base + rel)
	}
	live.ti_table_relocs = Span{lo = lo, hi = len(m.ti_table_relocs)}

	lo = len(m.rodata)
	append(&m.rodata, ..rec.rodata)
	live.rodata = Span{lo = lo, hi = len(m.rodata)}

	lo = len(m.data)
	append(&m.data, ..rec.data)
	live.data = Span{lo = lo, hi = len(m.data)}

	live.end = len(m.e.code)
	offsets[i] = start
	if capture != nil {
		capture.proc_ranges[i] = live
	}
	c.replayed[i] = true
	c.pkg_replayed[p] = true
	return true
}

// replayed_valid checks the per-run arrays exist (prepare ran).
@(private)
replayed_valid :: proc(c: ^Pkg_Emit_Cache) -> bool {
	return c.replayed != nil && c.pkg_replayed != nil
}

// ---------------------------------------------------------------------------
// Saving
// ---------------------------------------------------------------------------

@(private)
pkg_write_entry :: proc(c: ^Pkg_Emit_Cache, index: int, m: ^Module_Builder, capture: ^Emit_Capture) -> bool {
	w := Pkg_Writer{}
	defer delete(w.buf)
	for b in PKG_EMIT_MAGIC {
		pw_u8(&w, b)
	}
	pw_u16(&w, PKG_EMIT_VERSION)
	pw_u16(&w, 0)
	pw_u64(&w, c.keys[index].a)
	pw_u64(&w, c.keys[index].b)
	pw_u64(&w, c.shape_fp)
	pw_u32(&w, u32(len(m.global_offsets)))
	for go in m.global_offsets {
		pw_i64(&w, i64(go))
	}

	// Count cacheable procedures of this package first.
	count := 0
	for i in 0 ..< len(m.program.procs) {
		if pkg_index_of_proc(m.program.procs[i].name) != index {
			continue
		}
		if pkg_proc_cacheable(m, i, capture.proc_ranges[i]) {
			count += 1
		}
	}
	pw_u32(&w, u32(count))
	for i in 0 ..< len(m.program.procs) {
		if pkg_index_of_proc(m.program.procs[i].name) != index {
			continue
		}
		rr := capture.proc_ranges[i]
		if !pkg_proc_cacheable(m, i, rr) {
			continue
		}
		pw_string(&w, m.program.procs[i].name)
		pw_i64(&w, i64(rr.start))
		pw_i64(&w, i64(rr.rodata.lo))
		pw_i64(&w, i64(rr.data.lo))
		pw_bytes(&w, m.e.code[rr.start:rr.end])

		pw_u32(&w, u32(rr.call_fixups.hi - rr.call_fixups.lo))
		for fix in m.call_fixups[rr.call_fixups.lo:rr.call_fixups.hi] {
			pw_i64(&w, i64(fix.disp_offset))
			pw_i64(&w, i64(fix.callee))
		}
		pw_u32(&w, u32(rr.proc_value_fixups.hi - rr.proc_value_fixups.lo))
		for fix in m.proc_value_fixups[rr.proc_value_fixups.lo:rr.proc_value_fixups.hi] {
			pw_i64(&w, i64(fix.disp_offset))
			pw_i64(&w, i64(fix.callee))
		}
		pw_u32(&w, u32(rr.bounds_fixups.hi - rr.bounds_fixups.lo))
		for fix in m.bounds_fixups[rr.bounds_fixups.lo:rr.bounds_fixups.hi] {
			pw_i64(&w, i64(fix.disp_offset))
		}
		pw_u32(&w, u32(rr.relocations.hi - rr.relocations.lo))
		for rel in m.relocations[rr.relocations.lo:rr.relocations.hi] {
			pw_u64(&w, rel.offset)
			pw_u32(&w, u32(rel.kind))
			pw_u8(&w, u8(rel.target))
			pw_u8(&w, u8(rel.reloc_section))
			pw_string(&w, rel.symbol)
			pw_i64(&w, rel.addend)
		}
		pw_u32(&w, u32(rr.ti_fixups.hi - rr.ti_fixups.lo))
		for fix in m.ti_fixups[rr.ti_fixups.lo:rr.ti_fixups.hi] {
			pw_i64(&w, i64(fix.reloc_index - rr.relocations.lo))
			pw_u64(&w, u64(fix.tid))
		}
		pw_u32(&w, u32(rr.ti_table_relocs.hi - rr.ti_table_relocs.lo))
		for idx in m.ti_table_relocs[rr.ti_table_relocs.lo:rr.ti_table_relocs.hi] {
			pw_i64(&w, i64(idx - rr.relocations.lo))
		}
		pw_bytes(&w, m.rodata[rr.rodata.lo:rr.rodata.hi])
		pw_bytes(&w, m.data[rr.data.lo:rr.data.hi])
	}

	sub := fmt.aprintf("%s/pkgobj", c.dir)
	defer delete(sub)
	os.make_directory_all(sub)
	path := pkg_emit_path(c.dir, c.keys[index], c.shape_fp)
	defer delete(path)
	if os.exists(path) {
		return false
	}
	tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	defer delete(tmp)
	if err := os.write_entire_file(tmp, w.buf[:], os.Permissions_Read_All + {.Write_User}); err != nil {
		return false
	}
	if err := os.rename(tmp, path); err != nil {
		os.remove(tmp)
		return false
	}
	return true
}

// pkg_emit_cache_save stores one entry per package whose procedures were all
// emitted normally this run. Packages that had replayed procedures keep their
// existing blob.
pkg_emit_cache_save :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, capture: ^Emit_Capture) -> int {
	if c == nil || !c.shape_ready || capture == nil || !replayed_valid(c) {
		return 0
	}
	if m.backend != .Direct || m.freestanding {
		return 0
	}
	saved := 0
	for p in 1 ..< len(c.keys) {
		if c.pkg_replayed[p] {
			continue
		}
		has := false
		for i in 0 ..< len(m.program.procs) {
			if pkg_index_of_proc(m.program.procs[i].name) != p {
				continue
			}
			has = true
			break
		}
		if !has {
			continue
		}
		if pkg_write_entry(c, p, m, capture) {
			saved += 1
		}
	}
	return saved
}
