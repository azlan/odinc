package linker

import "core:os"
import "base:runtime"
import "core:strings"
import "core:time"

// In-memory reuse of a previous dynamic link (docs/incremental_link.md).
//
// A dynamic link is a pure function of its inputs: the program object's
// sections, symbols and relocations, the archives/objects merged into it, the
// shared libraries, the interpreter and the TLS/alignment layout. Re-linking
// after an incremental rebuild therefore repeats work whose result cannot have
// changed for everything an edit did not touch.
//
// The cache keeps the last output image and a fingerprint of every
// layout-affecting input (the "skeleton": section *lengths*, the symbol table,
// the relocation targets, the libraries and archives, the TLS layout). When
// the skeleton matches, the file layout is unchanged and the image is patched
// instead of rebuilt: the new section bytes are copied over it and every
// relocation field is rewritten from its recorded addend-free value plus the
// new addend. When the skeleton differs (a procedure changed size, a symbol or
// library moved) the full link runs and refreshes the cache.
//
// The cache is a performance device only: any doubt falls back to a full link,
// and a patched image is byte-identical to a full link of the same inputs
// (checked by ODINC_DEBUG_LINK_CACHE=verify and the e2e test).

// Field_Record is one relocation field written into the output: where, how
// wide, and the field value without the relocation's addend.
Field_Record :: struct {
	off:   u32,
	// Field width in bytes (4 or 8), | FIELD_NO_ADDEND when the value does not
	// depend on the addend (R_X86_64_DTPMOD64). 0 = no field written.
	width: u8,
	base:  u64,
}

FIELD_NO_ADDEND :: u8(0x80)

// Field_Value is a final field value of an archive-member relocation. Those
// fields lie in the archive contributions appended after the program
// object's, which a patch never overwrites, so their resolved value is fixed
// by the skeleton and stored verbatim.
Field_Value :: struct {
	off:   u32,
	width: u8,
	value: u64,
}

// Lib_Identity is a library or interpreter file identity: the stat key lets an
// unchanged file keep its content hash, so the skeleton stays cheap without
// trusting the path alone.
Lib_Identity :: struct {
	path:  string,
	size:  i64,
	mtime: i64,
	hash:  u64,
}

Link_Cache :: struct {
	valid:    bool,
	skeleton: u64,
	output:   []u8,
	// Section offsets inside `output`.
	text_off:   int,
	rodata_off: int,
	data_off:   int,
	// One record per relocation of the program object, in order.
	fields: []Field_Record,
	// Archive-member fields after the program object's.
	suffix: []Field_Value,
	libs:   []Lib_Identity,
	alloc:  runtime.Allocator,
	// Bumped on every store, so an owner can tell a refresh from a hit.
	generation: u64,
	// Successful patches (diagnostics and tests).
	patches: u64,
	// ODINC_DEBUG_LINK_CACHE=verify: patched images compared against the full
	// link, and how many of them did not match.
	verify_mismatches: u64,
	// Duration of the last cached link (diagnostics).
	last_ms: f64,
}

link_cache_init :: proc(c: ^Link_Cache, alloc: runtime.Allocator) {
	c^ = Link_Cache{alloc = alloc}
}

link_cache_destroy :: proc(c: ^Link_Cache) {
	delete(c.output, c.alloc)
	delete(c.fields, c.alloc)
	delete(c.suffix, c.alloc)
	for l in c.libs {
		delete(l.path, c.alloc)
	}
	delete(c.libs, c.alloc)
	c^ = Link_Cache{alloc = c.alloc}
}

@(private)
link_cache_drop_entry :: proc(c: ^Link_Cache) {
	delete(c.output, c.alloc)
	delete(c.fields, c.alloc)
	delete(c.suffix, c.alloc)
	for l in c.libs {
		delete(l.path, c.alloc)
	}
	delete(c.libs, c.alloc)
	c.output = nil
	c.fields = nil
	c.suffix = nil
	c.libs = nil
	c.valid = false
}

// ---- Fingerprinting -------------------------------------------------------

@(private)
Link_Hash :: struct {
	h: u64,
}

@(private)
lh_init :: proc() -> Link_Hash {
	return Link_Hash{h = 0xcbf29ce484222325}
}

@(private)
lh_u64 :: proc(h: ^Link_Hash, v: u64) {
	x := h.h ~ v
	x = x * 0x100000001b3
	h.h = x ~ (x >> 32)
}

@(private)
lh_int :: proc(h: ^Link_Hash, v: int) {
	lh_u64(h, u64(v))
}

@(private)
lh_bool :: proc(h: ^Link_Hash, v: bool) {
	lh_u64(h, 1 if v else 0)
}

// lh_bytes hashes a byte string as length + little-endian words (a byte-wise
// hash would be too slow for archive payloads).
@(private)
lh_bytes :: proc(h: ^Link_Hash, b: []u8) {
	lh_u64(h, u64(len(b)))
	i := 0
	for ; i + 8 <= len(b); i += 8 {
		w := u64(b[i + 0]) |
		     u64(b[i + 1]) << 8 |
		     u64(b[i + 2]) << 16 |
		     u64(b[i + 3]) << 24 |
		     u64(b[i + 4]) << 32 |
		     u64(b[i + 5]) << 40 |
		     u64(b[i + 6]) << 48 |
		     u64(b[i + 7]) << 56
		lh_u64(h, w)
	}
	tail := u64(0)
	for j := 0; i + j < len(b); j += 1 {
		tail |= u64(b[i + j]) << (8 * u32(j))
	}
	if i < len(b) {
		lh_u64(h, tail)
	}
}

@(private)
lh_str :: proc(h: ^Link_Hash, s: string) {
	lh_bytes(h, transmute([]u8)s)
}

// lh_lib folds one library/interpreter file into the hash. `known` holds the
// identities of the cached link: a file whose stat key matches keeps its
// content hash without being read again. Resolved identities are appended to
// `resolved` (paths are borrowed from `path`) for the cache to adopt.
@(private)
lh_lib :: proc(h: ^Link_Hash, path: string, known: []Lib_Identity, resolved: ^[dynamic]Lib_Identity) {
	if path == "" {
		lh_u64(h, 0)
		return
	}
	fi, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil {
		// Missing file: the path is the whole identity (the link reports it).
		lh_str(h, path)
		lh_u64(h, 0)
		return
	}
	defer os.file_info_delete(fi, context.temp_allocator)
	size := i64(fi.size)
	mtime := time.time_to_unix_nano(fi.modification_time)
	for k in known {
		if k.path == path && k.size == size && k.mtime == mtime {
			lh_u64(h, k.hash)
			if resolved != nil {
				append(resolved, k)
			}
			return
		}
	}
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		lh_str(h, path)
		lh_u64(h, 0)
		return
	}
	hh := lh_init()
	lh_bytes(&hh, data)
	id := Lib_Identity{path = path, size = size, mtime = mtime, hash = hh.h}
	lh_u64(h, id.hash)
	if resolved != nil {
		append(resolved, id)
	}
}

// link_skeleton fingerprints every link input that decides the image layout,
// except the section byte contents and the relocation addends (both are
// patched into a reused image).
@(private)
link_skeleton :: proc(image: Dynamic_Image, known: []Lib_Identity, resolved: ^[dynamic]Lib_Identity) -> u64 {
	h := lh_init()
	lh_str(&h, "odinc-link-skeleton-v1")
	lh_bool(&h, image.shared)
	lh_int(&h, image.entry_offset)
	lh_int(&h, image.init_offset)
	lh_str(&h, image.rpath)
	lh_str(&h, image.interpreter)
	lh_lib(&h, image.interpreter, known, resolved)
	lh_int(&h, len(image.text))
	lh_int(&h, len(image.rodata))
	lh_int(&h, len(image.data))
	lh_int(&h, image.rodata_align)
	lh_int(&h, image.data_align)
	lh_int(&h, image.tls_template_off)
	lh_int(&h, image.tls_template_size)
	lh_int(&h, image.tls_align)
	// The TLS template is copied out of .data into the TLS block, which a
	// patch does not rewrite: an edit there must invalidate the entry.
	if image.tls_template_size > 0 &&
	   image.tls_template_off >= 0 &&
	   image.tls_template_off + image.tls_template_size <= len(image.data) {
		lh_bytes(&h, image.data[image.tls_template_off:][:image.tls_template_size])
	}
	for sym in image.symbols {
		lh_str(&h, sym.name)
		lh_u64(&h, u64(sym.section))
		lh_u64(&h, sym.value)
		lh_u64(&h, sym.size)
		lh_u64(&h, u64(sym.binding))
		lh_u64(&h, u64(sym.sym_type))
	}
	// The relocation shape (not the addends): the same fields are written, in
	// the same order, so a patch can rewrite each of them.
	for rel in image.relocations {
		lh_u64(&h, rel.offset)
		lh_u64(&h, u64(rel.kind))
		lh_u64(&h, u64(rel.target))
		lh_str(&h, rel.symbol)
		lh_u64(&h, u64(rel.reloc_section))
	}
	for a in image.archives {
		lh_str(&h, a.path)
		lh_bytes(&h, a.data)
	}
	for o in image.objects {
		lh_str(&h, o.path)
		lh_bytes(&h, o.data)
	}
	for l in image.libraries {
		lh_str(&h, l.name)
		lh_str(&h, l.path)
		lh_lib(&h, l.path, known, resolved)
	}
	return h.h
}

// ---- Lookup and patch -----------------------------------------------------

@(private)
link_get_field :: proc(buf: []u8, off: int, width: int) -> u64 {
	if width == 4 {
		return u64(u32(buf[off + 0]) | u32(buf[off + 1]) << 8 | u32(buf[off + 2]) << 16 | u32(buf[off + 3]) << 24)
	}
	v := u64(0)
	for i in 0 ..< 8 {
		v |= u64(buf[off + i]) << (8 * u32(i))
	}
	return v
}

// link_cache_patch rewrites a cached image for the same skeleton: the new
// section bytes are copied in and every relocation field is re-derived.
// Returns false (leaving the cache untouched) when the entry cannot cover the
// inputs; the caller then does a full link.
@(private)
link_cache_patch :: proc(image: Dynamic_Image, cache: ^Link_Cache) -> (out: []u8, ok: bool) {
	if len(cache.fields) != len(image.relocations) {
		return nil, false
	}
	if cache.text_off + len(image.text) > len(cache.output) ||
	   cache.rodata_off + len(image.rodata) > len(cache.output) ||
	   cache.data_off + len(image.data) > len(cache.output) {
		return nil, false
	}
	copy(cache.output[cache.text_off:], image.text)
	copy(cache.output[cache.rodata_off:], image.rodata)
	copy(cache.output[cache.data_off:], image.data)
	for i in 0 ..< len(image.relocations) {
		f := cache.fields[i]
		width := int(f.width &~ FIELD_NO_ADDEND)
		if width == 0 {
			continue
		}
		v := f.base
		if f.width & FIELD_NO_ADDEND == 0 {
			v = f.base + u64(image.relocations[i].addend)
			if width == 4 {
				v &= 0xFFFF_FFFF
			}
		}
		if width == 4 {
			link_put_u32(cache.output, int(f.off), u32(v))
		} else {
			link_put_u64(cache.output, int(f.off), v)
		}
	}
	for s in cache.suffix {
		if s.width == 4 {
			link_put_u32(cache.output, int(s.off), u32(s.value))
		} else {
			link_put_u64(cache.output, int(s.off), s.value)
		}
	}
	cache.patches += 1
	return cache.output, true
}

@(private)
link_bytes_equal :: proc(a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// ---- Store ----------------------------------------------------------------

@(private)
link_record_field :: proc(buf: []u8, off: int, width: int, addend: i64, uses_addend: bool, rec: ^Field_Record) {
	rec.off = u32(off)
	if width == 0 {
		rec.width = 0
		return
	}
	v := link_get_field(buf, off, width)
	if uses_addend {
		rec.width = u8(width)
		rec.base = v - u64(addend)
		if width == 4 {
			rec.base &= 0xFFFF_FFFF
		}
	} else {
		rec.width = u8(width) | FIELD_NO_ADDEND
		rec.base = v
	}
}

// link_cache_store adopts a finished full link. `fields` holds one record per
// merged relocation; the first `program_relocs` belong to the program object.
// `alloc` owns the new entry; the previous one is dropped with its own
// allocator first.
@(private)
link_cache_store :: proc(cache: ^Link_Cache, skeleton: u64, output: []u8, fields: []Field_Record, program_relocs: int, text_off, rodata_off, data_off: int, libs: []Lib_Identity, alloc: runtime.Allocator) {
	link_cache_drop_entry(cache)
	cache.alloc = alloc
	cache.output = make([]u8, len(output), alloc)
	copy(cache.output, output)
	cache.fields = make([]Field_Record, program_relocs, alloc)
	copy(cache.fields, fields[:program_relocs])
	sfx := make([]Field_Value, len(fields) - program_relocs, alloc)
	sfx_n := 0
	for i in program_relocs ..< len(fields) {
		f := fields[i]
		width := int(f.width &~ FIELD_NO_ADDEND)
		if width == 0 {
			continue
		}
		sfx[sfx_n] = Field_Value{
			off = f.off,
			width = u8(width),
			value = link_get_field(output, int(f.off), width),
		}
		sfx_n += 1
	}
	cache.suffix = sfx[:sfx_n]
	cache.libs = make([]Lib_Identity, len(libs), alloc)
	for l, i in libs {
		cache.libs[i] = l
		cache.libs[i].path = strings.clone(l.path, alloc)
	}
	cache.text_off = text_off
	cache.rodata_off = rodata_off
	cache.data_off = data_off
	cache.skeleton = skeleton
	cache.valid = true
	cache.generation += 1
}
