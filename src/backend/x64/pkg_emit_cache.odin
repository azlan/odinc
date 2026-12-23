// Package-level emission cache.
//
// The per-package interface cache (docs/export_data_design.md) lets `check`
// skip re-checking an imported package, but `build` still needs checked bodies
// to emit machine code. This cache stores the *emitted* result of a package's
// procedures - text bytes, fixup lists, relocations, and the .rodata/.data
// contributions they append - keyed by a stable per-package identity (content
// fingerprint and dependency keys, no flattened index; see the driver's
// package_emit_keys), so a later build can splice the bytes back into the
// module instead of running the emitter for those procedures.
//
// Cross-shape reuse (format v2): a record carries no program-wide raw index or
// offset. Every reference that embeds one is stored symbolically and resolved
// against the program being emitted:
//
//   call / proc-value fixups   callee procedure *name*
//   type-info fixups           canonical type key (types.type_key)
//   .data relocations          global name, or offset inside the procedure's
//                              own .data contribution, or verbatim addend
//                              (symbol references and addends patched after
//                              emission)
//   .rodata relocations        offset inside the procedure's own contribution,
//                              a @(rodata) global by name, an interned string
//                              by content (owned by an earlier procedure), or
//                              verbatim addend (patched after emission)
//   text offsets               re-based by the text delta
//
// so an entry can be reused by any program that has the same package content
// and dependency identities - the key already binds both, and the records
// resolve every program-local index symbolically.
//
// A procedure is only stored when its output depends on nothing but its
// checked body and that package identity:
//   - no shared hash/equality/map helper code was emitted inside it (those
//     helpers are lazily emitted into the text and shared between procedures),
//   - no .text/.bss relocation target,
//   - no call to a generic specialization: a specialization's serial suffix is
//     assigned in global instantiation order, so the same name can mean
//     different bounds in another program; specializations are not cached
//     either (their code depends on bounds chosen by the instantiating
//     package, which are not part of the package key).
// Any miss, unresolved symbol or read error falls back to the normal emitter.
//
// The cache is on by default (ODINC_CACHE=all,-pkg_emit opts out), direct
// backend only, dynamic (non-freestanding) output only.

package x64

import checked "../../checked"
import types "../../types"
import elf "../../object/elf"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"

// Pkg_Key is a per-package content key. The driver derives it from the
// package's resolved path, content fingerprint and dependency keys (index-free:
// records name packages by path, so discovery order is not part of the
// identity). A zero key means "no stable identity": that package neither reads
// nor writes the store.
Pkg_Key :: struct {
	a: u64,
	b: u64,
}

@(private)
PKG_EMIT_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'X', 'P', 'K', '1'}

@(private)
PKG_EMIT_VERSION :: u16(10)

// magic(8) + version(2) + flags(2) + key(16) + tls_fp(8) + record count(4)
@(private)
PKG_EMIT_HEADER_SIZE :: 40

// Relocation reference classes (see the file comment).
@(private)
PKG_REL_RAW :: u8(0)
@(private)
PKG_REL_OWN_DATA :: u8(1)
@(private)
PKG_REL_GLOBAL :: u8(2)
@(private)
PKG_REL_OWN_RODATA :: u8(3)
// A .rodata reference to an interned string blob that was emitted by another
// procedure (rodata_string deduplicates equal literals module-wide, so the
// first procedure that used a literal owns it). The string content is the
// identity: at replay it is looked up in the module's interning table, or
// re-interned when the owning procedure was not part of this program.
@(private)
PKG_REL_RODATA_STRING :: u8(4)

// Pkg_Call is a call/proc-value fixup whose target is stored symbolically:
// a plain procedure by mangled name, a generic specialization by its portable
// instantiation key (its serial suffix is assigned in global instantiation
// order and is not portable), or - for a call into the middle of a procedure's
// text - that procedure plus the offset inside it.
Pkg_Call :: struct {
	disp_offset: int,
	callee:      string,
	inst:        bool,
	relative:    bool,
	intra:       i64,
}

// Pkg_Reloc is one relocation plus how to recompute its addend.
Pkg_Reloc :: struct {
	rel:    elf.Relocation,
	class:  u8,
	off:    i64, // own-section contribution offset (OWN_*)
	global: string, // global name (GLOBAL)
	addend: i64, // verbatim addend (RAW)
	str:    string, // interned rodata string content (RODATA_STRING)
}

// Pkg_Str is one interned rodata string the procedure's rodata contribution
// owns, as an offset inside that contribution plus the content. At replay the
// strings are registered in the module's interning table at their replayed
// offsets, so later records that reference them resolve to the same bytes.
Pkg_Str :: struct {
	off: i64,
	str: string,
}

// Pkg_Ti is a type-info fixup whose type is stored by canonical key.
Pkg_Ti :: struct {
	reloc_index: int,
	key:         string,
}

// Pkg_Helper is a map-info/map-cell data fixup: the relocation index relative
// to the record's first relocation, and the canonical key of the type whose
// helper it references. The helper is re-ensured at replay.
Pkg_Helper :: struct {
	rel_off: i64,
	key:     string,
}

// Pkg_Hasher is a hasher dispatch fixup: the text displacement and the
// canonical key of the type whose hasher it calls.
Pkg_Hasher :: struct {
	disp_offset: i64,
	key:         string,
}

// Pkg_Memcmp is a shared memcmp-helper call fixup: the text displacement
// and the helper class key (a memcmp_key; no type key is involved).
Pkg_Memcmp :: struct {
	disp_offset: i64,
	key:         i64,
}

// Pkg_Tls is one thread-local global the procedure addressed: its name and the
// offset the baked displacement was computed from.
Pkg_Tls :: struct {
	name:   string,
	offset: i64,
}

// Pkg_Alias_Pending is one folded procedure replayed as an alias of `target`
// (a program procedure index) whose placement is validated after emission.
Pkg_Alias_Pending :: struct {
	proc_index: int,
	target:     int,
}

// Pkg_Proc_Record is one procedure's whole contribution to the module.
// inst_key is the portable instantiation key for a generic specialization
// ("" for a plain procedure); it is the record's identity, the name is not
// portable for specializations.
//
// A folded procedure (identical-code folding gave its bytes to a
// representative) has no text of its own: its record is an *alias* whose
// alias_of names the representative (alias_inst selects whether that identity
// is the representative's instantiation key or its plain name) and whose
// content sections are empty. It is only honored by a pruned attempt, which
// maps the folded procedure onto the representative's placement - exactly the
// outcome a full build's fold produces - after validating that the
// representative is reachable and placed and that the folded procedure's
// address is not observable (see pkg_resolve_pending_aliases).
Pkg_Proc_Record :: struct {
	name:              string,
	inst_key:          string,
	alias_of:          string,
	alias_inst:        bool,
	text_start:        int,
	uses_tls:          bool,
	text:              []u8,
	call_fixups:       []Pkg_Call,
	proc_value_fixups: []Pkg_Call,
	bounds_fixups:     []Bounds_Fixup,
	relocations:       []Pkg_Reloc,
	ti_fixups:         []Pkg_Ti,
	// Relocation indices of the dense type table, relative to the record's
	// first relocation.
	ti_table_relocs: []int,
	// Type-info needs of the procedure that no emitted fixup names (interface
	// conversions, typeid literals), as canonical type keys. A full build
	// learns them from the AST reach walk; a pruned body has no AST, so the
	// record is the only source.
	ti_needs: []string,
	// Shared helper references, keyed by canonical type key: map info and map
	// cell data fixups, hasher dispatch fixups. Re-ensured at replay.
	map_info: []Pkg_Helper,
	map_cell: []Pkg_Helper,
	hasher:   []Pkg_Hasher,
	memcmp:   []Pkg_Memcmp,
	// Thread-local globals addressed by the procedure and the template the
	// displacements were computed against.
	tls_globals:       []Pkg_Tls,
	tls_template_size: i64,
	tls_align:         i64,
	rodata:   []u8,
	data:     []u8,
	// Interned rodata strings owned by this procedure's rodata contribution,
	// by offset inside it. Registered at replay so later records resolve
	// their references to the same bytes.
	strings: []Pkg_Str,
}

// Pkg_Emit_Entry is one loaded package blob. Strings (record names, callee
// names, type keys, symbols, global names) point into `buffer`, which is owned
// by the entry.
Pkg_Emit_Entry :: struct {
	key:     Pkg_Key,
	buffer:  []u8,
	records: []Pkg_Proc_Record,
	by_name: map[string]int,
	by_inst: map[string]int,
	tls_fp:  u64,
	// Lazily validated against the module being emitted.
	tls_ok: bool,
}

Pkg_Emit_Cache :: struct {
	// Cache directory and one key per loaded package (index 0 = main).
	dir:          string,
	keys:         []Pkg_Key,
	// Resolved package path per flattened package index. Stored identities
	// name packages by path instead of the program-local "__pkgN$", so an
	// entry stays valid when the same package gets a different index.
	package_paths: []string,
	entries:      []^Pkg_Emit_Entry,
	loaded:       []bool,
	ready:        bool,
	freestanding: bool,
	backend:      Backend,
	// Per program procedure: replayed this run.
	replayed:     []bool,
	// Per package: at least one procedure was replayed (its stored entry is
	// kept instead of being rewritten).
	pkg_replayed: []bool,
	// Procedures replayed that are generic specializations (identified by
	// their instantiation key). Reported by ODINC_DEBUG_PKG_EMIT.
	spec_replayed: int,
	// ODINC_DEBUG_PKG_EMIT: print why a replay was refused.
	debug: bool,
	// Text offsets of the module being saved (borrowed for the save call):
	// lets the writer describe a call target by the procedure it points at.
	save_offsets: []int,
	// Never write entries this run: a pruned program has interface-backed
	// procedures (no checked bodies) that must not be persisted as code.
	read_only: bool,
	// Per package: served from an interface, so its AST (and therefore its
	// procedure bodies) is not in the program.
	pruned: []bool,
	// Per program procedure: a pruned package's procedure that must come from
	// the store. The first miss aborts the emission (aborted) instead of
	// emitting an empty body.
	require_replay: []bool,
	aborted: bool,
	// Procedure that aborted emission (diagnostics only).
	abort_name: string,
	// Folded-procedure aliases replayed this run whose target placement is
	// resolved after every procedure has been emitted (the representative may
	// come later in program order, and address-observability is only known
	// then). See pkg_resolve_pending_aliases.
	pending_aliases: [dynamic]Pkg_Alias_Pending,
	// Lazily built relocation indexes for the program being emitted.
	proc_names:       map[string]int,
	proc_names_ready: bool,
	inst_procs:       map[string]int,
	inst_procs_ready: bool,
	globals_by_name:  map[string]int,
	globals_ready:    bool,
	type_keys:        map[string]types.ID,
	type_keys_ready:  bool,
	// Reverse of the module's rodata interning table (offset -> content),
	// built once when a record relocation leaves its own rodata contribution.
	rodata_by_off:       map[int]string,
	rodata_by_off_ready: bool,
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
	delete(c.pruned)
	delete(c.require_replay)
	delete(c.pending_aliases)
	delete(c.proc_names)
	delete(c.inst_procs)
	delete(c.globals_by_name)
	delete(c.type_keys)
	delete(c.rodata_by_off)
	c^ = {}
}

// pkg_emit_cache_prepare sets the per-run emission parameters.
pkg_emit_cache_prepare :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, freestanding: bool, backend: Backend) {
	if c.ready {
		return
	}
	c.freestanding = freestanding
	c.backend = backend
	if v, ok := os.lookup_env("ODINC_DEBUG_PKG_EMIT", context.allocator); ok && v != "" && v != "0" {
		c.debug = true
		pkg_debug_enabled = true
	}
	c.replayed = make([]bool, len(program.procs))
	c.pkg_replayed = make([]bool, len(c.keys))
	c.ready = true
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
// specialization suffix ("Template$serial"). A second '$' alone is not enough:
// file-scoped declarations end in "$fileN" and compiler-generated nested names
// in "$nestedN", and both are stable for a given package content.
@(private)
pkg_proc_is_specialization :: proc(name: string) -> bool {
	dollars := 0
	last := -1
	for i in 0 ..< len(name) {
		if name[i] == '$' {
			dollars += 1
			last = i
		}
	}
	if dollars < 2 || last < 0 || last + 1 >= len(name) {
		return false
	}
	suffix := name[last + 1:]
	if len(suffix) > 4 && suffix[:4] == "file" {
		return false
	}
	if len(suffix) > 6 && suffix[:6] == "nested" {
		return false
	}
	return true
}

@(private)
pkg_emit_path :: proc(dir: string, key: Pkg_Key) -> string {
	sub := fmt.aprintf("%s/pkgobj", dir)
	defer delete(sub)
	return fmt.aprintf("%s/%016x%016x.bin", sub, key.a, key.b)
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
// Program-independent identity
// ---------------------------------------------------------------------------

// A package reference inside a stored identity is written as
// PKG_ID_OPEN <resolved package path> PKG_ID_CLOSE instead of the
// program-local "__pkgN$" prefix, and turned back into the current program's
// prefix only where a real program name is needed (symbols, reachability
// seeds). The separators are control characters, which neither an Odin
// identifier nor a package path contains.
@(private)
PKG_ID_OPEN :: u8(1)
@(private)
PKG_ID_CLOSE :: u8(2)

// pkg_canon_name rewrites every "__pkg<N>$" token of s to a path token. A
// token whose index has no known path is rewritten to an unresolved sentinel
// token instead: it can never match a real package path, so a record that
// contains one is a miss in every program (keys are index-free, so keeping the
// index verbatim would let it match a different program's unrelated package at
// that index).
@(private)
pkg_canon_name :: proc(c: ^Pkg_Emit_Cache, s: string) -> string {
	if !strings.contains(s, "__pkg") {
		return strings.clone(s)
	}
	b := strings.builder_make()
	i := 0
	for i < len(s) {
		if s[i] == '_' && i + 5 <= len(s) && s[i:i + 5] == "__pkg" {
			j := i + 5
			n := 0
			for j < len(s) && s[j] >= '0' && s[j] <= '9' {
				n = n * 10 + int(s[j] - '0')
				j += 1
			}
			if j > i + 5 && j < len(s) && s[j] == '$' {
				strings.write_byte(&b, PKG_ID_OPEN)
				if n < len(c.package_paths) && c.package_paths[n] != "" {
					strings.write_string(&b, c.package_paths[n])
				} else {
					strings.write_string(&b, "?unresolved")
				}
				strings.write_byte(&b, PKG_ID_CLOSE)
				i = j + 1
				continue
			}
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

// pkg_materialize_name turns a stored identity back into the current
// program's names. ok is false when it names a package this program does not
// load: the caller must then treat the record as a miss, never emit it.
@(private)
pkg_materialize_name :: proc(c: ^Pkg_Emit_Cache, s: string) -> (string, bool) {
	has := false
	for i in 0 ..< len(s) {
		if s[i] == PKG_ID_OPEN {
			has = true
			break
		}
	}
	if !has {
		return strings.clone(s), true
	}
	b := strings.builder_make()
	i := 0
	for i < len(s) {
		if s[i] == PKG_ID_OPEN {
			k := i + 1
			for k < len(s) && s[k] != PKG_ID_CLOSE {
				k += 1
			}
			if k >= len(s) {
				return "", false
			}
			path := s[i + 1:k]
			idx := -1
			for p, n in c.package_paths {
				if p == path {
					idx = n
					break
				}
			}
			if idx < 0 {
				return "", false
			}
			fmt.sbprintf(&b, "__pkg%d$", idx)
			i = k + 1
			continue
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b), true
}

// pkg_scan_len_field reads "<digits>:<payload>" at pos and returns the payload
// range; the byte after it is not consumed.
@(private)
pkg_scan_len_field :: proc(s: string, pos: int) -> (start, n, next: int, ok: bool) {
	j := pos
	v := 0
	for j < len(s) && s[j] >= '0' && s[j] <= '9' {
		v = v * 10 + int(s[j] - '0')
		j += 1
	}
	if j == pos || j >= len(s) || s[j] != ':' {
		return 0, 0, 0, false
	}
	start = j + 1
	if start + v > len(s) {
		return 0, 0, 0, false
	}
	return start, v, start + v, true
}

// pkg_inst_template extracts the template name field of a canonical
// instantiation key ("i1|s<len>:<template>|..."). ok is false for anything
// else.
@(private)
pkg_inst_template :: proc(key: string) -> (string, bool) {
	if len(key) < 5 || key[0] != 'i' || key[1] != '1' || key[2] != '|' || key[3] != 's' {
		return "", false
	}
	st, n, nx, lok := pkg_scan_len_field(key, 4)
	if !lok || nx >= len(key) || key[nx] != '|' {
		return "", false
	}
	return key[st:st + n], true
}

// pkg_canon_count_field copies a "<marker><count>|" field verbatim and returns
// its count; ok is false when the field is not there.
@(private)
pkg_canon_count_field :: proc(b: ^strings.Builder, key: string, pos: int, marker: u8) -> (count, next: int, ok: bool) {
	if pos >= len(key) || key[pos] != marker {
		return 0, pos, false
	}
	j := pos + 1
	for j < len(key) && key[j] >= '0' && key[j] <= '9' {
		count = count * 10 + int(key[j] - '0')
		j += 1
	}
	if j >= len(key) || key[j] != '|' || count > len(key) {
		return 0, pos, false
	}
	strings.write_string(b, key[pos:j + 1])
	return count, j + 1, true
}

// pkg_canon_inst_key re-encodes an instantiation key with path-based package
// tokens. Its fields are length-prefixed, so every prefix is recomputed from
// the canonical payload; a key that does not parse is returned unchanged
// (it then simply never matches another program).
@(private)
pkg_canon_inst_key :: proc(c: ^Pkg_Emit_Cache, key: string) -> string {
	if !strings.has_prefix(key, "i1|") || !strings.contains(key, "__pkg") {
		return strings.clone(key)
	}
	b := strings.builder_make()
	pos := 3
	ok := true
	strings.write_string(&b, "i1|")
	// s<len>:<template>|
	if pos < len(key) && key[pos] == 's' {
		st, n, nx, lok := pkg_scan_len_field(key, pos + 1)
		if lok && nx < len(key) && key[nx] == '|' {
			cv := pkg_canon_name(c, key[st:st + n])
			fmt.sbprintf(&b, "s%d:%s|", len(cv), cv)
			pos = nx + 1
		} else {
			ok = false
		}
	} else {
		ok = false
	}
	// o<ordinal>|
	if ok {
		j := pos
		if j < len(key) && key[j] == 'o' {
			j += 1
			for j < len(key) && key[j] != '|' {
				j += 1
			}
		}
		if j < len(key) && key[j] == '|' {
			strings.write_string(&b, key[pos:j + 1])
			pos = j + 1
		} else {
			ok = false
		}
	}
	// b<count>| then count bounds: "x|" or "t<len>:<type key>|".
	count := 0
	if ok {
		count, pos, ok = pkg_canon_count_field(&b, key, pos, 'b')
	}
	for _ in 0 ..< count {
		if !ok {
			break
		}
		if pos + 1 < len(key) && key[pos] == 'x' && key[pos + 1] == '|' {
			strings.write_string(&b, "x|")
			pos += 2
		} else if pos < len(key) && key[pos] == 't' {
			st, n, nx, lok := pkg_scan_len_field(key, pos + 1)
			if lok && nx < len(key) && key[nx] == '|' {
				cv := pkg_canon_name(c, key[st:st + n])
				fmt.sbprintf(&b, "t%d:%s|", len(cv), cv)
				pos = nx + 1
			} else {
				ok = false
			}
		} else {
			ok = false
		}
	}
	// n<count>| then "<len>:<name>=<i64>|" entries, copied verbatim.
	count = 0
	if ok {
		count, pos, ok = pkg_canon_count_field(&b, key, pos, 'n')
	}
	for _ in 0 ..< count {
		if !ok {
			break
		}
		_, _, nx, lok := pkg_scan_len_field(key, pos)
		j := nx
		if !lok || j >= len(key) || key[j] != '=' {
			ok = false
			break
		}
		j += 1
		if j < len(key) && key[j] == '-' {
			j += 1
		}
		for j < len(key) && key[j] >= '0' && key[j] <= '9' {
			j += 1
		}
		if j >= len(key) || key[j] != '|' {
			ok = false
			break
		}
		strings.write_string(&b, key[pos:j + 1])
		pos = j + 1
	}
	// z<count>| then "<len>:<name>=<len>:<value>|" entries, copied verbatim.
	count = 0
	if ok {
		count, pos, ok = pkg_canon_count_field(&b, key, pos, 'z')
	}
	for _ in 0 ..< count {
		if !ok {
			break
		}
		_, _, nx, lok := pkg_scan_len_field(key, pos)
		if !lok || nx >= len(key) || key[nx] != '=' {
			ok = false
			break
		}
		_, _, vnx, vok := pkg_scan_len_field(key, nx + 1)
		if !vok || vnx >= len(key) || key[vnx] != '|' {
			ok = false
			break
		}
		strings.write_string(&b, key[pos:vnx + 1])
		pos = vnx + 1
	}
	if !ok || pos != len(key) {
		return strings.clone(key)
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Load / save
// ---------------------------------------------------------------------------

@(private)
pkg_entry_destroy :: proc(e: ^Pkg_Emit_Entry) {
	for &rec in e.records {
		// text/rodata/data alias e.buffer; only the arrays allocated by the
		// parser are owned by the record.
		delete(rec.call_fixups)
		delete(rec.proc_value_fixups)
		delete(rec.bounds_fixups)
		delete(rec.relocations)
		delete(rec.ti_fixups)
		delete(rec.ti_table_relocs)
		delete(rec.ti_needs)
		delete(rec.map_info)
		delete(rec.map_cell)
		delete(rec.hasher)
		delete(rec.memcmp)
		delete(rec.tls_globals)
		delete(rec.strings)
	}
	delete(e.buffer)
	delete(e.records)
	delete(e.by_name)
	delete(e.by_inst)
	free(e)
}

@(private)
pkg_entry_parse :: proc(e: ^Pkg_Emit_Entry) -> bool {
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
	if pk_u64(&r) != e.key.a || pk_u64(&r) != e.key.b {
		return false
	}
	e.tls_fp = pk_u64(&r)
	nr := int(pk_u32(&r))
	if !r.ok || nr < 0 || nr > len(e.buffer) {
		return false
	}
	e.records = make([]Pkg_Proc_Record, nr)
	e.by_name = make(map[string]int, nr)
	e.by_inst = make(map[string]int, nr)
	for k in 0 ..< nr {
		rec := &e.records[k]
		rec.name = pk_string(&r)
		rec.inst_key = pk_string(&r)
		rec.alias_of = pk_string(&r)
		rec.alias_inst = pk_u8(&r) != 0
		if !r.ok || rec.name == "" {
			return false
		}
		rec.text_start = int(pk_i64(&r))
		rec.uses_tls = pk_u8(&r) != 0
		rec.text = pk_bytes(&r, int(pk_u32(&r)))
		n := int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.call_fixups = make([]Pkg_Call, n)
		for j in 0 ..< n {
			disp := int(pk_i64(&r))
			kind := pk_u8(&r)
			rec.call_fixups[j] = Pkg_Call{disp_offset = disp, callee = pk_string(&r), inst = kind & 1 != 0, relative = kind & 2 != 0}
			if kind & 2 != 0 {
				rec.call_fixups[j].intra = pk_i64(&r)
			}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.proc_value_fixups = make([]Pkg_Call, n)
		for j in 0 ..< n {
			disp := int(pk_i64(&r))
			inst := pk_u8(&r) != 0
			rec.proc_value_fixups[j] = Pkg_Call{disp_offset = disp, callee = pk_string(&r), inst = inst}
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
		rec.relocations = make([]Pkg_Reloc, n)
		for j in 0 ..< n {
			pr := &rec.relocations[j]
			pr.rel.offset = pk_u64(&r)
			pr.rel.kind = elf.Reloc_Kind(pk_u32(&r))
			pr.rel.target = elf.Reloc_Target(pk_u8(&r))
			pr.rel.reloc_section = elf.Section_Kind(pk_u8(&r))
			pr.class = pk_u8(&r)
			pr.addend = pk_i64(&r)
			pr.off = pk_i64(&r)
			pr.rel.symbol = pk_string(&r)
			pr.global = pk_string(&r)
			pr.str = pk_string(&r)
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.ti_fixups = make([]Pkg_Ti, n)
		for j in 0 ..< n {
			rec.ti_fixups[j] = Pkg_Ti{reloc_index = int(pk_i64(&r)), key = pk_string(&r)}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.ti_table_relocs = make([]int, n)
		for j in 0 ..< n {
			rec.ti_table_relocs[j] = int(pk_i64(&r))
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.ti_needs = make([]string, n)
		for j in 0 ..< n {
			rec.ti_needs[j] = pk_string(&r)
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.map_info = make([]Pkg_Helper, n)
		for j in 0 ..< n {
			rec.map_info[j] = Pkg_Helper{rel_off = pk_i64(&r), key = pk_string(&r)}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.map_cell = make([]Pkg_Helper, n)
		for j in 0 ..< n {
			rec.map_cell[j] = Pkg_Helper{rel_off = pk_i64(&r), key = pk_string(&r)}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.hasher = make([]Pkg_Hasher, n)
		for j in 0 ..< n {
			rec.hasher[j] = Pkg_Hasher{disp_offset = pk_i64(&r), key = pk_string(&r)}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.memcmp = make([]Pkg_Memcmp, n)
		for j in 0 ..< n {
			rec.memcmp[j] = Pkg_Memcmp{disp_offset = pk_i64(&r), key = pk_i64(&r)}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.strings = make([]Pkg_Str, n)
		for j in 0 ..< n {
			rec.strings[j] = Pkg_Str{off = pk_i64(&r), str = pk_string(&r)}
		}
		n = int(pk_u32(&r))
		if !r.ok || n < 0 || n > len(e.buffer) {
			return false
		}
		rec.tls_globals = make([]Pkg_Tls, n)
		for j in 0 ..< n {
			rec.tls_globals[j] = Pkg_Tls{name = pk_string(&r), offset = pk_i64(&r)}
		}
		rec.tls_template_size = pk_i64(&r)
		rec.tls_align = pk_i64(&r)
		rec.rodata = pk_bytes(&r, int(pk_u32(&r)))
		rec.data = pk_bytes(&r, int(pk_u32(&r)))
		if !r.ok {
			return false
		}
		if rec.inst_key != "" {
			if _, dup := e.by_inst[rec.inst_key]; !dup {
				e.by_inst[rec.inst_key] = k
			}
		} else if _, dup := e.by_name[rec.name]; !dup {
			e.by_name[rec.name] = k
		}
	}
	return r.ok && r.pos == len(e.buffer)
}

@(private)
pkg_entry_read :: proc(dir: string, key: Pkg_Key) -> ^Pkg_Emit_Entry {
	path := pkg_emit_path(dir, key)
	defer delete(path)
	buf, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return nil
	}
	e := new(Pkg_Emit_Entry)
	e.buffer = buf
	e.key = key
	if !pkg_entry_parse(e) {
		pkg_entry_destroy(e)
		return nil
	}
	return e
}

@(private)
pkg_entry_load :: proc(c: ^Pkg_Emit_Cache, index: int) -> ^Pkg_Emit_Entry {
	if index < 0 || index >= len(c.keys) || c.keys[index] == {} {
		// A zero key is a package without a stable identity (import cycle):
		// never read another run's entry through it.
		return nil
	}
	if c.loaded[index] {
		return c.entries[index]
	}
	c.loaded[index] = true
	e := pkg_entry_read(c.dir, c.keys[index])
	if e == nil {
		return nil
	}
	c.entries[index] = e
	return e
}

// pkg_entry_lock takes an exclusive advisory lock on the entry's side lock
// file, serializing the read-merge-write of one entry between compiler
// processes sharing a cache directory (entries are replaced by rename, so the
// lock cannot live on the entry itself). Returns nil when the lock cannot be
// taken: the write then proceeds unlocked, as before.
@(private)
pkg_entry_lock :: proc(dir: string, key: Pkg_Key) -> ^os.File {
	path := pkg_emit_path(dir, key)
	defer delete(path)
	lock_path := fmt.aprintf("%s.lock", path)
	defer delete(lock_path)
	f, err := os.open(lock_path, {.Read, .Write, .Create}, os.Permissions_Read_All + {.Write_User})
	if err != nil {
		return nil
	}
	fl := linux.FLock{type = .WRLCK, whence = .SET}
	if errno := linux.fcntl_setlkw(linux.Fd(os.fd(f)), linux.F_SETLKW, &fl); errno != .NONE {
		os.close(f)
		return nil
	}
	return f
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
	for fix in m.map_info_fixups[rr.map_info_fixups.lo:rr.map_info_fixups.hi] {
		if fix.reloc_index == rel_index {
			return true
		}
	}
	for fix in m.map_cell_fixups[rr.map_cell_fixups.lo:rr.map_cell_fixups.hi] {
		if fix.reloc_index == rel_index {
			return true
		}
	}
	return false
}

// pkg_reloc_class decides how one relocation's addend is represented.
@(private)
pkg_reloc_class :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, rr: Proc_Emit_Range, rel_index: int) -> (class: u8, off: i64, global: string, str: string, ok: bool) {
	rel := m.relocations[rel_index]
	switch rel.target {
	case .Symbol, .Tls:
		// Raw addend: symbols are resolved at link time, and a local TLS
		// reference carries its template offset in the addend.
		return PKG_REL_RAW, 0, "", "", true
	case .Rodata:
		add := int(rel.addend) + 4
		if add >= rr.rodata.lo && add < rr.rodata.hi {
			return PKG_REL_OWN_RODATA, i64(add - rr.rodata.lo), "", "", true
		}
		for &g, gi in m.program.globals {
			if gi < len(m.global_offsets) && m.global_offsets[gi] >= 0 && m.global_offsets[gi] == add && global_section(m, gi) == .Rodata {
				return PKG_REL_GLOBAL, 0, g.name, "", true
			}
		}
		if pkg_reloc_is_patched_later(m, rr, rel_index) {
			return PKG_REL_RAW, 0, "", "", true
		}
		// An interned string owned by another procedure: identical literals
		// share one blob module-wide, so a later procedure's reference points
		// into an earlier procedure's rodata contribution. The content is the
		// portable identity; a mid-string offset matches no interned start and
		// stays unclassifiable.
		if s, found := pkg_rodata_string_at(c, m, add); found {
			return PKG_REL_RODATA_STRING, 0, "", s, true
		}
		return 0, 0, "", "", false
	case .Data:
		add := int(rel.addend) + 4
		if add >= rr.data.lo && add < rr.data.hi {
			return PKG_REL_OWN_DATA, i64(add - rr.data.lo), "", "", true
		}
		for &g, gi in m.program.globals {
			if gi < len(m.global_offsets) && m.global_offsets[gi] >= 0 && m.global_offsets[gi] == add {
				return PKG_REL_GLOBAL, 0, g.name, "", true
			}
		}
		if pkg_reloc_is_patched_later(m, rr, rel_index) {
			return PKG_REL_RAW, 0, "", "", true
		}
		return 0, 0, "", "", false
	case .Text, .Bss:
		return 0, 0, "", "", false
	}
	return 0, 0, "", "", false
}

// pkg_rodata_string_at returns the interned rodata string that starts at
// module rodata offset `off`. The reverse index is built once per run: the
// module's interning table is final when records are written (emission is
// over), and a linear scan per relocation would be quadratic on large
// programs.
@(private)
pkg_rodata_string_at :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, off: int) -> (string, bool) {
	if !c.rodata_by_off_ready {
		c.rodata_by_off = make(map[int]string, len(m.rodata_strings))
		for s, v in m.rodata_strings {
			if _, dup := c.rodata_by_off[v.off]; !dup {
				c.rodata_by_off[v.off] = s
			}
		}
		c.rodata_by_off_ready = true
	}
	s, ok := c.rodata_by_off[off]
	return s, ok
}

// pkg_needed_type_key_equal returns a type id already marked as needing type
// info in this program whose canonical key equals `key`. Duplicate ids with
// one key exist after an interface import, and a record stores only the key.
@(private)
pkg_needed_type_key_equal :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, key: string) -> (types.ID, bool) {
	for tid in m.needed_ti_table {
		k, ok := types.type_key_ok(&m.program.types, tid)
		if !ok {
			delete(k)
			continue
		}
		ck := pkg_canon_name(c, k)
		match := ck == key
		delete(ck)
		delete(k)
		if match {
			return tid, true
		}
	}
	return 0, false
}

// pkg_tls_fp fingerprints the thread-local layout. Dynamic TLS accesses bake
// "tls offset - aligned template size" into the instruction bytes with no
// relocation, so a replayed procedure is only valid when this matches.
@(private)
pkg_tls_fp :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder) -> u64 {
	h: u64 = 0xcbf29ce484222325
	mix :: proc(h: ^u64, v: u64) {
		h^ = (h^ ~ v) * 0x100000001b3
	}
	acc: u64 = 0
	for off, i in m.tls_offsets {
		if off < 0 {
			continue
		}
		e: u64 = 0xcbf29ce484222325
		name := pkg_canon_name(c, m.program.globals[i].name)
		for j in 0 ..< len(name) {
			e = (e ~ u64(name[j])) * 0x100000001b3
		}
		e = (e ~ u64(off)) * 0x100000001b3
		acc = acc ~ e
	}
	mix(&h, acc)
	mix(&h, u64(m.tls_template_size))
	mix(&h, u64(m.tls_align))
	return h
}

// pkg_proc_emitted_helpers reports whether any shared helper was emitted
// inside this procedure's contribution: hash/equality routines, map info or
// map cells. Code helpers live in the text range, map info and cells in the
// procedure's data contribution.
@(private)
pkg_proc_emitted_helpers :: proc(m: ^Module_Builder, rr: Proc_Emit_Range) -> bool {
	in_text :: proc(off: int, rr: Proc_Emit_Range) -> bool {
		return off >= rr.start && off < rr.end
	}
	in_data :: proc(off: int, rr: Proc_Emit_Range) -> bool {
		return off >= rr.data.lo && off < rr.data.hi
	}
	for _, off in m.hasher_offsets {
		if in_text(off, rr) { return true }
	}
	for _, off in m.equal_offsets {
		if in_text(off, rr) { return true }
	}
	for _, off in m.map_info_offsets {
		if in_data(off, rr) { return true }
	}
	for _, off in m.map_cell_offsets {
		if in_data(off, rr) { return true }
	}
	for off in ([]int{m.hash_bytes_off, m.eq_bytes_off, m.hash_cstr_off, m.eq_cstr_off}) {
		if off >= 0 && in_text(off, rr) { return true }
	}
	return false
}

@(private)
pkg_debug_enabled: bool

@(private)
c_debug_enabled :: proc() -> bool {
	return pkg_debug_enabled
}

// pkg_range_has_deep_eq reports whether a procedure's emitted text range
// contains a deferred deep-equality cut-over call. The call is patched in
// finish_module, outside the captured per-procedure spans, so only a record
// for a procedure without one can be replayed faithfully.
@(private)
pkg_range_has_deep_eq :: proc(m: ^Module_Builder, rr: Proc_Emit_Range) -> bool {
	for fix in m.deep_eq_pending {
		if fix.disp_offset >= rr.start && fix.disp_offset < rr.end {
			return true
		}
	}
	return false
}

@(private)
pkg_reject :: proc(name, why: string) -> bool {
	if pkg_debug_enabled {
		fmt.eprintfln("pkg emit: reject %q: %s", name, why)
	}
	return false
}

// pkg_proc_cacheable decides whether one emitted procedure may be stored.
@(private)
pkg_proc_cacheable :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, i: int, rr: Proc_Emit_Range) -> bool {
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
	if !rr.valid || rr.end <= rr.start {
		return pkg_reject(pd.name, "no emitted text range")
	}
	if pkg_proc_is_specialization(pd.name) {
		// A specialization is identified by its portable instantiation key;
		// without one (non-portable bounds) it stays on the emitter path.
		if key, ok := m.program.inst_keys[i]; !ok || key == "" {
			return pkg_reject(pd.name, "specialization without a portable key")
		}
	}
	if rr.helper_call_fixups.hi > rr.helper_call_fixups.lo {
		return pkg_reject(pd.name, "helper call fixups")
	}
	if pkg_range_has_deep_eq(m, rr) {
		// A deep-equality cycle cut-over call is converted to a helper_call
		// fixup in finish_module, outside every captured per-procedure span,
		// so no record can describe the procedure that contains one.
		return pkg_reject(pd.name, "deep-equality helper fixups")
	}
	if rr.memcmp_fixups.hi > rr.memcmp_fixups.lo {
		return pkg_reject(pd.name, "memcmp helper fixups")
	}
	// Shared helper code emitted *inside* this procedure's range is not a
	// fixup: it is patched immediately and only recorded in the builder's
	// offset maps. Replaying the procedure would drop it.
	if pkg_proc_emitted_helpers(m, rr) {
		return pkg_reject(pd.name, "emitted a shared helper inside its range")
	}
	// Helper references are stored by canonical type key and re-ensured at
	// replay; only a type without a portable key blocks the record.
	for fix in m.hasher_value_fixups[rr.hasher_value_fixups.lo:rr.hasher_value_fixups.hi] {
		key, key_ok := types.type_key_ok(&m.program.types, fix.tid)
		delete(key)
		if !key_ok {
			return pkg_reject(pd.name, "hasher type without a portable key")
		}
	}
	// Type-info needs with no fixup must be storable by canonical key too:
	// a record that cannot name one is a miss at replay, never a silent drop.
	ti_keys, ti_ok := pkg_ti_need_keys(c, m, i)
	for s in ti_keys { delete(s) }
	delete(ti_keys)
	if !ti_ok {
		return pkg_reject(pd.name, "type-info need without a portable key")
	}
	for fix in m.map_info_fixups[rr.map_info_fixups.lo:rr.map_info_fixups.hi] {
		key, key_ok := types.type_key_ok(&m.program.types, fix.tid)
		delete(key)
		if !key_ok {
			return pkg_reject(pd.name, "map info type without a portable key")
		}
	}
	for fix in m.map_cell_fixups[rr.map_cell_fixups.lo:rr.map_cell_fixups.hi] {
		key, key_ok := types.type_key_ok(&m.program.types, fix.tid)
		delete(key)
		if !key_ok {
			return pkg_reject(pd.name, "map cell type without a portable key")
		}
	}
	for fix in m.call_fixups[rr.call_fixups.lo:rr.call_fixups.hi] {
		if fix.callee < 0 || fix.callee >= len(m.program.procs) {
			return pkg_reject(pd.name, "call to an out-of-range procedure")
		}
		if pkg_proc_is_specialization(m.program.procs[fix.callee].name) {
			if key, ok := m.program.inst_keys[fix.callee]; !ok || key == "" {
				return pkg_reject(pd.name, "call to a specialization without a portable key")
			}
		}
	}
	for fix in m.proc_value_fixups[rr.proc_value_fixups.lo:rr.proc_value_fixups.hi] {
		if fix.callee < 0 || fix.callee >= len(m.program.procs) {
			return false
		}
		if pkg_proc_is_specialization(m.program.procs[fix.callee].name) {
			if key, ok := m.program.inst_keys[fix.callee]; !ok || key == "" {
				return false
			}
		}
	}
	for fix in m.ti_fixups[rr.ti_fixups.lo:rr.ti_fixups.hi] {
		key, key_ok := types.type_key_ok(&m.program.types, fix.tid)
		delete(key)
		if !key_ok {
			return false
		}
	}
	for k in rr.relocations.lo ..< rr.relocations.hi {
		_, _, _, _, ok := pkg_reloc_class(c, m, rr, k)
		if !ok {
			return pkg_reject(pd.name, "unclassifiable relocation")
		}
		if rel := m.relocations[k]; rel.reloc_section != .Text && rel.reloc_section != .Undefined {
			return pkg_reject(pd.name, "relocation in a non-text section")
		}
	}
	return true
}

// pkg_emit_collect_reach returns every plain (non-specialization) procedure
// name referenced by the stored records. The checker uses it as extra
// reachability seeds before body materialization: a pruned body graph cannot
// be walked, but its records name what it reaches. Strings alias the entry
// buffers, which the cache owns.
pkg_emit_collect_reach :: proc(c: ^Pkg_Emit_Cache) -> []string {
	if c == nil || len(c.keys) == 0 {
		return nil
	}
	seen := make(map[string]bool, 64)
	defer delete(seen)
	out := make([dynamic]string, 0, 64)
	for p in 1 ..< len(c.keys) {
		e := pkg_entry_load(c, p)
		if e == nil {
			continue
		}
		for &rec in e.records {
			if rec.alias_of != "" {
				// A folded procedure's body is the representative's: seed the
				// target too, so its body is materialized when it belongs to a
				// parsed package.
				identity := rec.alias_of
				if rec.alias_inst {
					tmpl, is_tmpl := pkg_inst_template(identity)
					if !is_tmpl {
						continue
					}
					identity = tmpl
				}
				name, ok := pkg_materialize_name(c, identity)
				if ok && name != "" && !seen[name] {
					seen[name] = true
					append(&out, name)
				}
				continue
			}
			fix_lists := [2][]Pkg_Call{rec.call_fixups, rec.proc_value_fixups}
			for fixes in fix_lists {
				for fix in fixes {
					// A specialization is reached through its template: the
					// key names it, and the interface carries it, so the
					// checker can materialize the specialization from the
					// stored record.
					identity := fix.callee
					if fix.inst {
						tmpl, is_tmpl := pkg_inst_template(identity)
						if !is_tmpl {
							continue
						}
						identity = tmpl
					}
					name, ok := pkg_materialize_name(c, identity)
					if !ok || name == "" || seen[name] {
						continue
					}
					seen[name] = true
					append(&out, name)
				}
			}
		}
	}
	return out[:]
}

// pkg_emit_collect_reach_edges returns the stored call graph of the pruned
// packages as caller name -> callee names (materialized to this program's
// naming). Unlike the flat seed list, a caller's callees are only reachable
// when the caller is: seeding every callee as a root over-approximates
// reachability and drags in procedures the full build never emits (and so
// never stores). The caller owns the map and every string in it.
pkg_emit_collect_reach_edges :: proc(c: ^Pkg_Emit_Cache) -> map[string][dynamic]string {
	edges := make(map[string][dynamic]string, 64)
	if c == nil || len(c.keys) == 0 {
		return edges
	}
	seen := make(map[string]bool, 256)
	defer delete(seen)
	add :: proc(edges: ^map[string][dynamic]string, seen: ^map[string]bool, caller, callee: string) {
		if caller == "" || callee == "" || caller == callee {
			return
		}
		edge := fmt.aprintf("%s\x00%s", caller, callee)
		dup := seen^[edge]
		if !dup {
			seen^[edge] = true
			list := edges^[caller]
			append(&list, callee)
			edges^[caller] = list
		}
		delete(edge)
	}
	for p in 1 ..< len(c.keys) {
		e := pkg_entry_load(c, p)
		if e == nil {
			continue
		}
		for &rec in e.records {
			caller, caller_ok := pkg_materialize_name(c, rec.name)
			if !caller_ok || caller == "" {
				continue
			}
			if rec.alias_of != "" {
				identity := rec.alias_of
				if rec.alias_inst {
					tmpl, is_tmpl := pkg_inst_template(identity)
					if !is_tmpl {
						continue
					}
					identity = tmpl
				}
				if name, ok := pkg_materialize_name(c, identity); ok && name != "" {
					add(&edges, &seen, caller, name)
				}
				continue
			}
			fix_lists := [2][]Pkg_Call{rec.call_fixups, rec.proc_value_fixups}
			for fixes in fix_lists {
				for fix in fixes {
					identity := fix.callee
					if fix.inst {
						tmpl, is_tmpl := pkg_inst_template(identity)
						if !is_tmpl {
							continue
						}
						identity = tmpl
					}
					if name, ok := pkg_materialize_name(c, identity); ok && name != "" {
						add(&edges, &seen, caller, name)
					}
				}
			}
		}
	}
	return edges
}

// pkg_lookup_proc finds a procedure by name (first occurrence wins), without
// requiring it to be reachable; pkg_resolve_proc adds the reachability check.
@(private)
pkg_lookup_proc :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, name: string) -> (int, bool) {
	if !c.proc_names_ready {
		c.proc_names = make(map[string]int, len(program.procs))
		for &pd, i in program.procs {
			cn := pkg_canon_name(c, pd.name)
			if _, dup := c.proc_names[cn]; !dup {
				c.proc_names[cn] = i
			}
		}
		c.proc_names_ready = true
	}
	idx, ok := c.proc_names[name]
	if !ok || idx < 0 || idx >= len(program.procs) {
		return 0, false
	}
	return idx, true
}

@(private)
pkg_resolve_proc :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, name: string) -> (int, bool) {
	idx, ok := pkg_lookup_proc(c, m.program, name)
	if !ok || idx >= len(m.reachable) || !m.reachable[idx] {
		return 0, false
	}
	return idx, true
}

// pkg_lookup_inst finds a generic specialization by its portable
// instantiation key (first occurrence wins), without requiring reachability;
// pkg_resolve_inst adds the reachability check.
@(private)
pkg_lookup_inst :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, key: string) -> (int, bool) {
	if !c.inst_procs_ready {
		c.inst_procs = make(map[string]int, len(program.inst_keys))
		for pi, k in program.inst_keys {
			ck := pkg_canon_inst_key(c, k)
			if _, dup := c.inst_procs[ck]; !dup {
				c.inst_procs[ck] = pi
			}
		}
		c.inst_procs_ready = true
	}
	idx, ok := c.inst_procs[key]
	if !ok || idx < 0 || idx >= len(program.procs) {
		return 0, false
	}
	return idx, true
}

@(private)
pkg_resolve_inst :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, key: string) -> (int, bool) {
	idx, ok := pkg_lookup_inst(c, m.program, key)
	if !ok || idx >= len(m.reachable) || !m.reachable[idx] {
		return 0, false
	}
	return idx, true
}

// pkg_lookup_global finds a global by name (first occurrence wins).
@(private)
pkg_lookup_global :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, name: string) -> (int, bool) {
	if !c.globals_ready {
		c.globals_by_name = make(map[string]int, len(program.globals))
		for &g, i in program.globals {
			cn := pkg_canon_name(c, g.name)
			if _, dup := c.globals_by_name[cn]; !dup {
				c.globals_by_name[cn] = i
			}
		}
		c.globals_ready = true
	}
	idx, ok := c.globals_by_name[name]
	if !ok || idx < 0 || idx >= len(program.globals) {
		return 0, false
	}
	return idx, true
}

// pkg_record_of finds the stored record for procedure i, if any.
@(private)
pkg_record_of :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, i: int) -> (^Pkg_Emit_Entry, ^Pkg_Proc_Record) {
	pd := &program.procs[i]
	p := pkg_index_of_proc(pd.name)
	if p <= 0 {
		return nil, nil
	}
	e := pkg_entry_load(c, p)
	if e == nil {
		return nil, nil
	}
	ri: int
	found: bool
	if key, is_inst := program.inst_keys[i]; is_inst && pkg_proc_is_specialization(pd.name) {
		ri, found = e.by_inst[pkg_canon_inst_key(c, key)]
	} else {
		ri, found = e.by_name[pkg_canon_name(c, pd.name)]
	}
	if !found {
		return nil, nil
	}
	return e, &e.records[ri]
}

@(private)
pkg_resolve_global :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, name: string) -> (int, bool) {
	idx, ok := pkg_lookup_global(c, m.program, name)
	if !ok || idx >= len(m.global_offsets) || m.global_offsets[idx] < 0 {
		return 0, false
	}
	return idx, true
}

@(private)
pkg_lookup_type :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, key: string) -> (types.ID, bool) {
	if !c.type_keys_ready {
		raw := types.build_key_index(&program.types)
		c.type_keys = make(map[string]types.ID, len(raw))
		for k, id in raw {
			c.type_keys[pkg_canon_name(c, k)] = id
		}
		delete(raw)
		c.type_keys_ready = true
	}
	id, ok := c.type_keys[key]
	return id, ok
}

@(private)
pkg_resolve_type :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, key: string) -> (types.ID, bool) {
	return pkg_lookup_type(c, m.program, key)
}

// pkg_emit_try_replay splices a cached procedure at the current text position.
// It returns false (having changed nothing) when the procedure is not cached or
// a symbolic reference cannot be resolved in this program.
pkg_emit_try_replay :: proc(m: ^Module_Builder, offsets: []int, i: int, capture: ^Emit_Capture, c: ^Pkg_Emit_Cache) -> bool {
	if c == nil || !c.ready || !replayed_valid(c) {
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
	ri: int
	found: bool
	if key, is_inst := m.program.inst_keys[i]; is_inst && pkg_proc_is_specialization(pd.name) {
		ri, found = e.by_inst[pkg_canon_inst_key(c, key)]
	} else {
		ri, found = e.by_name[pkg_canon_name(c, pd.name)]
	}
	if !found {
		if c.debug {
			ik := ""
			has_inst := false
			if key, is_inst := m.program.inst_keys[i]; is_inst {
				has_inst = true
				ik = pkg_canon_inst_key(c, key)
			}
			fmt.eprintfln("pkg emit: no record for %q (entry %v, by_name %d, by_inst %d, inst %v key %q len %d)", pd.name, e != nil, len(e.by_name), len(e.by_inst), has_inst, ik, len(ik))
		}
		return false
	}
	rec := &e.records[ri]

	// A folded procedure's bytes belong to its representative: the record is
	// an alias, not content. Only a pruned attempt takes this road - it maps
	// the procedure onto the representative's placement, which is exactly what
	// a full build's fold produces, and it is allowed to abort and retry if
	// the mapping cannot be proven. A build that promises byte identity emits
	// the procedure normally instead (its own fold decides).
	if rec.alias_of != "" {
		if c.pruned == nil || capture == nil {
			if c.debug { fmt.eprintfln("pkg emit: folded alias %q ignored outside a pruned attempt", pd.name) }
			return false
		}
		target: int
		ok: bool
		if rec.alias_inst {
			target, ok = pkg_lookup_inst(c, m.program, rec.alias_of)
		} else {
			target, ok = pkg_lookup_proc(c, m.program, rec.alias_of)
		}
		if !ok || target == i || target < 0 || target >= len(m.reachable) || !m.reachable[target] {
			if c.debug {
				fmt.eprintfln("pkg emit: folded alias %q target %q resolves=%v", pd.name, rec.alias_of, ok)
			}
			return false
		}
		// The fold's representative is the lowest procedure index of its
		// class: a record that points forward cannot describe this program's
		// fold (it was written by a program with another procedure order).
		if target > i {
			if c.debug {
				fmt.eprintfln("pkg emit: folded alias %q target %q is later in the canonical order", pd.name, m.program.procs[target].name)
			}
			return false
		}
		append(&c.pending_aliases, Pkg_Alias_Pending{proc_index = i, target = target})
		capture.proc_ranges[i] = Proc_Emit_Range{valid = true, alias = target + 1}
		c.replayed[i] = true
		c.pkg_replayed[p] = true
		if c.debug {
			fmt.eprintfln("pkg emit: replayed %q as an alias of %q", pd.name, m.program.procs[target].name)
		}
		return true
	}

	// A procedure that computed thread-local addresses embeds the TLS layout
	// in its instructions without a relocation: every addressed global must
	// still sit at the stored offset with the same template.
	if rec.uses_tls {
		if len(rec.tls_globals) > 0 {
			if m.tls_template_size != int(rec.tls_template_size) || m.tls_align != int(rec.tls_align) {
				if c.debug { fmt.eprintfln("pkg emit: TLS template differs for %q", pd.name) }
				return false
			}
			for tg in rec.tls_globals {
				gi, ok := pkg_lookup_global(c, m.program, tg.name)
				if !ok || gi >= len(m.tls_offsets) || m.tls_offsets[gi] != int(tg.offset) {
					if c.debug { fmt.eprintfln("pkg emit: TLS offset differs for %q in %q", tg.name, pd.name) }
					return false
				}
			}
		} else if !e.tls_ok {
			if pkg_tls_fp(c, m) != e.tls_fp {
				if c.debug { fmt.eprintfln("pkg emit: TLS layout differs for %q (now %x, stored %x)", pd.name, pkg_tls_fp(c, m), e.tls_fp) }
				return false
			}
			e.tls_ok = true
		}
	}

	// Resolve everything that can fail before mutating the module. Past the
	// first append below nothing may return false: a half-applied record would
	// leave text no captured procedure owns (the coverage check in
	// emit_module_full reports it) and fixups pointing into it.
	for fix in rec.call_fixups {
		target: int
		if fix.inst {
			ok: bool
			target, ok = pkg_resolve_inst(c, m, fix.callee)
			if !ok {
				if c.debug { fmt.eprintfln("pkg emit: unresolved call target (inst) %q in %q", fix.callee, pd.name) }
				return false
			}
		} else {
			ok: bool
			target, ok = pkg_resolve_proc(c, m, fix.callee)
			if !ok {
				if c.debug {
					_, exists := pkg_lookup_proc(c, m.program, fix.callee)
					fmt.eprintfln("pkg emit: unresolved call target %q in %q (exists=%v)", fix.callee, pd.name, exists)
				}
				return false
			}
		}
		if fix.relative {
			// Call into the middle of another procedure: only valid when that
			// procedure was replayed unchanged (its text keeps the offset).
			// The owner may not have been replayed yet (procedures are emitted
			// in program order, and the owner can come later), so for an
			// interface-backed owner replay-ness is validated when the fixup
			// is patched - by then every replay has happened. An owner with a
			// checked body can be emitted normally, with different
			// instruction offsets, so the stored intra offset is useless:
			// give up this record and let the owner emit normally.
			if target < 0 || target >= len(m.program.procs) || (!c.replayed[target] && !m.program.procs[target].from_interface) {
				if c.debug { fmt.eprintfln("pkg emit: relative-call owner %q not replayed yet for %q", fix.callee, pd.name) }
				return false
			}
		}
	}
	for fix in rec.proc_value_fixups {
		if fix.inst {
			if _, ok := pkg_resolve_inst(c, m, fix.callee); !ok {
				if c.debug { fmt.eprintfln("pkg emit: unresolved proc value (inst) %q in %q", fix.callee, pd.name) }
				return false
			}
		} else if _, ok := pkg_resolve_proc(c, m, fix.callee); !ok {
			if c.debug {
				_, exists := pkg_lookup_proc(c, m.program, fix.callee)
				fmt.eprintfln("pkg emit: unresolved proc value %q in %q (exists=%v)", fix.callee, pd.name, exists)
			}
			return false
		}
	}
	// The relocation symbols are materialized in the append loop; do it here
	// instead, into a scratch slice, so a failure cannot leave the record half
	// applied. The strings themselves are owned by the module once appended.
	rel_symbols := make([]string, len(rec.relocations))
	defer delete(rel_symbols)
	// Resolved rodata offsets for interned-string references (-1 elsewhere).
	str_offs := make([]int, len(rec.relocations))
	for &o in str_offs {
		o = -1
	}
	defer delete(str_offs)
	check_helper := c.pruned == nil
	for rel, k in rec.relocations {
		if rel.class == PKG_REL_GLOBAL {
			if _, ok := pkg_resolve_global(c, m, rel.global); !ok {
				if c.debug { fmt.eprintfln("pkg emit: unresolved global %q in %q", rel.global, pd.name) }
				return false
			}
		}
		if rel.class == PKG_REL_RODATA_STRING && check_helper {
			// A build that promises byte identity may only reference a string
			// an earlier procedure already interned: re-interning here would
			// append a second copy and move every later rodata offset. A
			// pruned attempt compares behavior, not bytes, so it may append
			// the missing copy below.
			if _, exists := m.rodata_strings[rel.str]; !exists {
				if c.debug { fmt.eprintfln("pkg emit: rodata string %q not interned yet for %q", rel.str, pd.name) }
				return false
			}
		}
		sym, sym_ok := pkg_materialize_name(c, rel.rel.symbol)
		if !sym_ok {
			if c.debug { fmt.eprintfln("pkg emit: unresolved relocation symbol %q in %q", rel.rel.symbol, pd.name) }
			return false
		}
		rel_symbols[k] = sym
	}
	ti_tids := make([]types.ID, len(rec.ti_fixups))
	defer delete(ti_tids)
	for fix, k in rec.ti_fixups {
		tid, ok := pkg_resolve_type(c, m, fix.key)
		if !ok {
			if c.debug { fmt.eprintfln("pkg emit: unresolved type %q in %q", fix.key, pd.name) }
			return false
		}
		// A canonical key can name several type ids (duplicates from an
		// interface import). The record cannot tell them apart; the one this
		// module already needs is the only choice that reproduces a normal
		// build's type-info table. A build that promises byte identity must
		// not add a need a normal build would not have had.
		if !m.needed_ti_table[tid] {
			if alt, found := pkg_needed_type_key_equal(c, m, fix.key); found {
				tid = alt
			} else if check_helper {
				if c.debug { fmt.eprintfln("pkg emit: type %q not needed by this program for %q", fix.key, pd.name) }
				return false
			}
		}
		ti_tids[k] = tid
	}
	// Helper references are only checked here, never materialized: a normal
	// build creates the shared helpers in finish_module (hasher dispatch
	// fixups, then the type-info blobs, then emit_finalize_map_fixups) or
	// inside the procedure that first uses them, and replay must keep their
	// text and data at the same offsets to stay byte-identical. Replaying a
	// record whose helper does not exist yet is correct for the program (the
	// finalize passes create it) but can move the helper out of the procedure
	// that would have created it in a normal build, so it is refused when the
	// build promises byte identity (no interface pruning). A pruned attempt
	// keeps the replay: its layout is compared by behavior, not bytes, and
	// anything the strict invariant cannot prove aborts and retries.
	for fix in rec.map_info {
		tid, ok := pkg_resolve_type(c, m, fix.key)
		if !ok {
			if c.debug { fmt.eprintfln("pkg emit: unresolved map info type %q in %q", fix.key, pd.name) }
			return false
		}
		if check_helper {
			if _, exists := m.map_info_offsets[map_base_type_id(&m.program.types, tid)]; !exists {
				if c.debug { fmt.eprintfln("pkg emit: map info %q not materialized yet for %q", fix.key, pd.name) }
				return false
			}
		}
	}
	for fix in rec.map_cell {
		tid, ok := pkg_resolve_type(c, m, fix.key)
		if !ok {
			if c.debug { fmt.eprintfln("pkg emit: unresolved map cell type %q in %q", fix.key, pd.name) }
			return false
		}
		if check_helper {
			if _, exists := m.map_cell_offsets[tid]; !exists {
				if c.debug { fmt.eprintfln("pkg emit: map cell %q not materialized yet for %q", fix.key, pd.name) }
				return false
			}
		}
	}
	for fix in rec.hasher {
		tid, ok := pkg_resolve_type(c, m, fix.key)
		if !ok {
			if c.debug { fmt.eprintfln("pkg emit: unresolved hasher type %q in %q", fix.key, pd.name) }
			return false
		}
		if check_helper {
			if _, exists := m.hasher_offsets[tid]; !exists {
				if c.debug { fmt.eprintfln("pkg emit: hasher %q not materialized yet for %q", fix.key, pd.name) }
				return false
			}
		}
	}

	// Past every fallible check: intern the referenced strings now (a pruned
	// attempt may have to append a copy), before rodata_base is captured, so
	// the record's own rodata contribution still lands contiguously.
	for rel, k in rec.relocations {
		if rel.class == PKG_REL_RODATA_STRING {
			str_offs[k] = rodata_string(m, transmute([]u8)rel.str)
		}
	}

	start := len(m.e.code)
	delta := start - rec.text_start
	append(&m.e.code, ..rec.text)
	data_base := len(m.data)
	rodata_base := len(m.rodata)

	live := Proc_Emit_Range{valid = true, start = start}

	lo := len(m.call_fixups)
	for fix in rec.call_fixups {
		if fix.relative {
			// Owner and replay-ness were validated above.
			owner: int
			if fix.inst {
				owner, _ = pkg_resolve_inst(c, m, fix.callee)
			} else {
				owner, _ = pkg_resolve_proc(c, m, fix.callee)
			}
			append(&m.relative_calls, Relative_Call{disp_offset = fix.disp_offset + delta, owner = owner, intra = int(fix.intra)})
			continue
		}
		callee: int
		if fix.inst {
			callee, _ = pkg_resolve_inst(c, m, fix.callee)
		} else {
			callee, _ = pkg_resolve_proc(c, m, fix.callee)
		}
		append(&m.call_fixups, Call_Fixup{disp_offset = fix.disp_offset + delta, callee = callee})
	}
	live.call_fixups = Span{lo = lo, hi = len(m.call_fixups)}

	lo = len(m.proc_value_fixups)
	for fix in rec.proc_value_fixups {
		callee: int
		if fix.inst {
			callee, _ = pkg_resolve_inst(c, m, fix.callee)
		} else {
			callee, _ = pkg_resolve_proc(c, m, fix.callee)
		}
		append(&m.proc_value_fixups, Call_Fixup{disp_offset = fix.disp_offset + delta, callee = callee})
	}
	live.proc_value_fixups = Span{lo = lo, hi = len(m.proc_value_fixups)}

	lo = len(m.bounds_fixups)
	for fix in rec.bounds_fixups {
		append(&m.bounds_fixups, Bounds_Fixup{disp_offset = fix.disp_offset + delta})
	}
	live.bounds_fixups = Span{lo = lo, hi = len(m.bounds_fixups)}

	reloc_base := len(m.relocations)
	st_lo := len(m.static_temp_fixups)
	for pr, k in rec.relocations {
		r2 := pr.rel
		r2.symbol = rel_symbols[k]
		r2.offset = u64(int(pr.rel.offset) + delta)
		switch pr.class {
		case PKG_REL_RAW:
			r2.addend = pr.addend
		case PKG_REL_OWN_DATA:
			r2.addend = i64(data_base) + pr.off - 4
			// The slot lives in this procedure's replayed data span, so a
			// later emit replay must rebase the reference with the span.
			append(&m.static_temp_fixups, Static_Temp_Fixup{reloc_index = reloc_base + k, slot_off = data_base + int(pr.off)})
		case PKG_REL_GLOBAL:
			gi, _ := pkg_resolve_global(c, m, pr.global)
			r2.addend = i64(m.global_offsets[gi]) - 4
		case PKG_REL_OWN_RODATA:
			r2.addend = i64(rodata_base) + pr.off - 4
		case PKG_REL_RODATA_STRING:
			r2.addend = i64(str_offs[k]) - 4
		}
		append(&m.relocations, r2)
	}
	live.relocations = Span{lo = reloc_base, hi = len(m.relocations)}
	live.static_temp_fixups = Span{lo = st_lo, hi = len(m.static_temp_fixups)}

	lo = len(m.ti_fixups)
	for fix, k in rec.ti_fixups {
		append(&m.ti_fixups, Ti_Fixup{reloc_index = reloc_base + fix.reloc_index, tid = ti_tids[k]})
	}
	live.ti_fixups = Span{lo = lo, hi = len(m.ti_fixups)}

	lo = len(m.ti_table_relocs)
	for rel in rec.ti_table_relocs {
		append(&m.ti_table_relocs, reloc_base + rel)
	}
	live.ti_table_relocs = Span{lo = lo, hi = len(m.ti_table_relocs)}

	lo = len(m.map_info_fixups)
	for fix in rec.map_info {
		tid, _ := pkg_resolve_type(c, m, fix.key)
		append(&m.map_info_fixups, Data_Reloc_Fixup{reloc_index = reloc_base + int(fix.rel_off), tid = tid})
	}
	live.map_info_fixups = Span{lo = lo, hi = len(m.map_info_fixups)}

	lo = len(m.map_cell_fixups)
	for fix in rec.map_cell {
		tid, _ := pkg_resolve_type(c, m, fix.key)
		append(&m.map_cell_fixups, Data_Reloc_Fixup{reloc_index = reloc_base + int(fix.rel_off), tid = tid})
	}
	live.map_cell_fixups = Span{lo = lo, hi = len(m.map_cell_fixups)}

	lo = len(m.hasher_value_fixups)
	for fix in rec.hasher {
		tid, _ := pkg_resolve_type(c, m, fix.key)
		append(&m.hasher_value_fixups, Hasher_Fixup{disp_offset = int(fix.disp_offset) + delta, tid = tid})
	}
	live.hasher_value_fixups = Span{lo = lo, hi = len(m.hasher_value_fixups)}

	lo = len(m.memcmp_fixups)
	for fix in rec.memcmp {
		append(&m.memcmp_fixups, Memcmp_Fixup{disp_offset = int(fix.disp_offset) + delta, key = int(fix.key)})
	}
	live.memcmp_fixups = Span{lo = lo, hi = len(m.memcmp_fixups)}

	lo = len(m.rodata)
	append(&m.rodata, ..rec.rodata)
	live.rodata = Span{lo = lo, hi = len(m.rodata)}
	// Register the strings this contribution owns so a later record's
	// reference resolves to these bytes instead of interning a second copy.
	// First writer wins: a copy appended earlier (only possible in a pruned
	// attempt) stays the canonical one for its content.
	for s in rec.strings {
		str := s.str
		if _, dup := m.rodata_strings[str]; dup {
			continue
		}
		if m.rodata_strings == nil {
			m.rodata_strings = make(map[string]Rodata_String)
		}
		m.rodata_strings[strings.clone(str)] = Rodata_String{off = lo + int(s.off), owner = m.cur_proc}
	}

	lo = len(m.data)
	append(&m.data, ..rec.data)
	live.data = Span{lo = lo, hi = len(m.data)}

	live.end = len(m.e.code)
	offsets[i] = start
	if capture != nil {
		capture.proc_ranges[i] = live
		capture.proc_tls[i] = rec.uses_tls
	}
	c.replayed[i] = true
	c.pkg_replayed[p] = true
	if c.debug {
		fmt.eprintfln("pkg emit: replayed %q (%d bytes, %d call fixups, %d relocations)", pd.name, len(rec.text), len(rec.call_fixups), len(rec.relocations))
	}
	if rec.inst_key != "" {
		c.spec_replayed += 1
	}
	return true
}

// replayed_valid checks the per-run arrays exist (prepare ran).
@(private)
replayed_valid :: proc(c: ^Pkg_Emit_Cache) -> bool {
	return c.replayed != nil && c.pkg_replayed != nil
}

// pkg_resolve_pending_aliases applies the folded-procedure aliases replayed by
// pkg_emit_try_replay, after every procedure has been emitted (all fixup lists
// are final and every offset is assigned):
//
//   - the folded procedure must not be address-observable in this program
//     (exported, a procedure value, a @(rodata) procedure address, or the
//     owner of a relative call). The fold never merges such a procedure, and
//     an alias would give it the representative's address - a program that
//     compares addresses could then observe a difference from a full build.
//     This is the fold-decision check that can be made without the bodies;
//     anything else is a miss and the attempt retries from source.
//   - the representative (following alias chains) must have been placed
//     (offsets > 0): it was emitted, or replayed from its own record. An
//     unplaced representative cannot give the folded procedure any text.
//
// On success offsets[i] is the representative's placement and the capture
// range is an alias of it, exactly like a fold result, so the fold keeps the
// two consistent (and re-resolves the chain if the representative is folded
// again). Every failure aborts the attempt: the strict replay invariant must
// never accept a procedure no record placed.
@(private)
pkg_resolve_pending_aliases :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, offsets: []int, capture: ^Emit_Capture) -> bool {
	for pa in c.pending_aliases {
		i := pa.proc_index
		if i < 0 || i >= len(offsets) || capture == nil || i >= len(capture.proc_ranges) {
			c.aborted = true
			c.abort_name = "folded alias out of range"
			return false
		}
		observable := m.program.procs[i].is_export
		if !observable {
			for fix in m.proc_value_fixups {
				if fix.callee == i { observable = true; break }
			}
		}
		if !observable {
			for fix in m.rodata_proc_fixups {
				if fix.callee == i { observable = true; break }
			}
		}
		if !observable {
			for rc in m.relative_calls {
				if rc.owner == i { observable = true; break }
			}
		}
		if observable {
			c.aborted = true
			c.abort_name = m.program.procs[i].name
			if c.debug { fmt.eprintfln("pkg emit: folded alias %q is address-observable", m.program.procs[i].name) }
			return false
		}
		t := pa.target
		guard := 0
		for t >= 0 && t < len(capture.proc_ranges) && capture.proc_ranges[t].alias != 0 && guard < len(capture.proc_ranges) {
			t = capture.proc_ranges[t].alias - 1
			guard += 1
		}
		if t < 0 || t >= len(offsets) || offsets[t] <= 0 {
			c.aborted = true
			c.abort_name = m.program.procs[i].name
			if c.debug { fmt.eprintfln("pkg emit: folded alias %q has no placed representative", m.program.procs[i].name) }
			return false
		}
		offsets[i] = offsets[t]
		capture.proc_ranges[i].alias = t + 1
	}
	resize(&c.pending_aliases, 0)
	return true
}

// ---------------------------------------------------------------------------
// Saving
// ---------------------------------------------------------------------------

// pkg_ti_need_keys returns the procedure's type-info needs that no emitted
// fixup names (interface conversions, typeid literals), as canonical type keys
// sorted for deterministic record bytes. ok is false when a needed type has no
// portable key: the record could not describe the need, so it must not be
// stored (a later replay would silently drop the type-info blob).
@(private)
pkg_ti_need_keys :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, i: int) -> (keys: []string, ok: bool) {
	needed := make(map[types.ID]bool, 8)
	defer delete(needed)
	for st in m.program.procs[i].stmts {
		collect_ti_need_stmt(st, len(m.program.types.infos), &needed)
	}
	if len(needed) == 0 {
		return nil, true
	}
	out := make([dynamic]string, 0, len(needed))
	for tid in needed {
		key, key_ok := types.type_key_ok(&m.program.types, tid)
		if !key_ok {
			for s in out { delete(s) }
			delete(out)
			return nil, false
		}
		append(&out, pkg_canon_name(c, key))
		delete(key)
	}
	// Insertion sort: map iteration order is not deterministic and records are
	// content addressed, so the stored bytes should be.
	for a in 1 ..< len(out) {
		v := out[a]
		b := a
		for b > 0 && out[b - 1] > v {
			out[b] = out[b - 1]
			b -= 1
		}
		out[b] = v
	}
	return out[:], true
}

// pkg_portable_identity returns the canonical record identity of procedure i:
// its instantiation key for a generic specialization (ok is false when it has
// none - the serial suffix in the name is not portable), its plain name
// otherwise.
@(private)
pkg_portable_identity :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, i: int) -> (identity: string, is_inst: bool, ok: bool) {
	pd := &program.procs[i]
	if pkg_proc_is_specialization(pd.name) {
		key, has := program.inst_keys[i]
		if !has || key == "" {
			return "", false, false
		}
		return pkg_canon_inst_key(c, key), true, true
	}
	return pkg_canon_name(c, pd.name), false, true
}

@(private)
pkg_record_identity :: proc(c: ^Pkg_Emit_Cache, m: ^Module_Builder, i: int) -> (identity: string, is_inst: bool) {
	identity, is_inst, _ = pkg_portable_identity(c, m.program, i)
	return
}

// pkg_write_record serializes one procedure's contribution.
@(private)
pkg_write_record :: proc(w: ^Pkg_Writer, c: ^Pkg_Emit_Cache, m: ^Module_Builder, capture: ^Emit_Capture, i: int, rr: Proc_Emit_Range) {
	pw_string(w, pkg_canon_name(c, m.program.procs[i].name))
	inst := ""
	if pkg_proc_is_specialization(m.program.procs[i].name) {
		inst = pkg_canon_inst_key(c, m.program.inst_keys[i])
	}
	pw_string(w, inst)
	pw_string(w, "") // alias_of: a content record is not a folded-procedure alias
	pw_u8(w, 0) // alias_inst
	if c.debug {
		fmt.eprintfln("pkg emit: storing %q (%d bytes, inst %v)", m.program.procs[i].name, rr.end - rr.start, inst != "")
	}
	pw_i64(w, i64(rr.start))
	pw_u8(w, 1 if capture.proc_tls != nil && capture.proc_tls[i] else 0)
	pw_bytes(w, m.e.code[rr.start:rr.end])

	pw_u32(w, u32(rr.call_fixups.hi - rr.call_fixups.lo))
	for fix in m.call_fixups[rr.call_fixups.lo:rr.call_fixups.hi] {
		pw_i64(w, i64(fix.disp_offset))
		callee_inst := pkg_proc_is_specialization(m.program.procs[fix.callee].name)
		pw_u8(w, 1 if callee_inst else 0)
		if callee_inst {
			pw_string(w, pkg_canon_inst_key(c, m.program.inst_keys[fix.callee]))
		} else {
			pw_string(w, pkg_canon_name(c, m.program.procs[fix.callee].name))
		}
	}
	pw_u32(w, u32(rr.proc_value_fixups.hi - rr.proc_value_fixups.lo))
	for fix in m.proc_value_fixups[rr.proc_value_fixups.lo:rr.proc_value_fixups.hi] {
		pw_i64(w, i64(fix.disp_offset))
		callee_inst := pkg_proc_is_specialization(m.program.procs[fix.callee].name)
		pw_u8(w, 1 if callee_inst else 0)
		if callee_inst {
			pw_string(w, pkg_canon_inst_key(c, m.program.inst_keys[fix.callee]))
		} else {
			pw_string(w, pkg_canon_name(c, m.program.procs[fix.callee].name))
		}
	}
	pw_u32(w, u32(rr.bounds_fixups.hi - rr.bounds_fixups.lo))
	for fix in m.bounds_fixups[rr.bounds_fixups.lo:rr.bounds_fixups.hi] {
		pw_i64(w, i64(fix.disp_offset))
	}
	pw_u32(w, u32(rr.relocations.hi - rr.relocations.lo))
	for k in rr.relocations.lo ..< rr.relocations.hi {
		rel := m.relocations[k]
		class, off, global, str, _ := pkg_reloc_class(c, m, rr, k)
		pw_u64(w, rel.offset)
		pw_u32(w, u32(rel.kind))
		pw_u8(w, u8(rel.target))
		pw_u8(w, u8(rel.reloc_section))
		pw_u8(w, class)
		pw_i64(w, rel.addend)
		pw_i64(w, off)
		pw_string(w, pkg_canon_name(c, rel.symbol))
		pw_string(w, pkg_canon_name(c, global))
		// String content is data, not a name: never package-canonicalized.
		pw_string(w, str)
	}
	pw_u32(w, u32(rr.ti_fixups.hi - rr.ti_fixups.lo))
	for fix in m.ti_fixups[rr.ti_fixups.lo:rr.ti_fixups.hi] {
		key, _ := types.type_key_ok(&m.program.types, fix.tid)
		pw_i64(w, i64(fix.reloc_index - rr.relocations.lo))
		pw_string(w, pkg_canon_name(c, key))
		delete(key)
	}
	pw_u32(w, u32(rr.ti_table_relocs.hi - rr.ti_table_relocs.lo))
	for idx in m.ti_table_relocs[rr.ti_table_relocs.lo:rr.ti_table_relocs.hi] {
		pw_i64(w, i64(idx - rr.relocations.lo))
	}
	ti_keys, _ := pkg_ti_need_keys(c, m, i)
	defer {
		for s in ti_keys { delete(s) }
		delete(ti_keys)
	}
	pw_u32(w, u32(len(ti_keys)))
	for k in ti_keys {
		pw_string(w, k)
	}
	pw_u32(w, u32(rr.map_info_fixups.hi - rr.map_info_fixups.lo))
	for fix in m.map_info_fixups[rr.map_info_fixups.lo:rr.map_info_fixups.hi] {
		key, _ := types.type_key_ok(&m.program.types, fix.tid)
		pw_i64(w, i64(fix.reloc_index - rr.relocations.lo))
		pw_string(w, pkg_canon_name(c, key))
		delete(key)
	}
	pw_u32(w, u32(rr.map_cell_fixups.hi - rr.map_cell_fixups.lo))
	for fix in m.map_cell_fixups[rr.map_cell_fixups.lo:rr.map_cell_fixups.hi] {
		key, _ := types.type_key_ok(&m.program.types, fix.tid)
		pw_i64(w, i64(fix.reloc_index - rr.relocations.lo))
		pw_string(w, pkg_canon_name(c, key))
		delete(key)
	}
	pw_u32(w, u32(rr.hasher_value_fixups.hi - rr.hasher_value_fixups.lo))
	for fix in m.hasher_value_fixups[rr.hasher_value_fixups.lo:rr.hasher_value_fixups.hi] {
		key, _ := types.type_key_ok(&m.program.types, fix.tid)
		pw_i64(w, i64(fix.disp_offset))
		pw_string(w, pkg_canon_name(c, key))
		delete(key)
	}
	pw_u32(w, u32(rr.memcmp_fixups.hi - rr.memcmp_fixups.lo))
	for fix in m.memcmp_fixups[rr.memcmp_fixups.lo:rr.memcmp_fixups.hi] {
		pw_i64(w, i64(fix.disp_offset))
		pw_i64(w, i64(fix.key))
	}
	// Interned strings owned by this procedure's rodata contribution, sorted
	// by offset (map iteration order is not deterministic and the stored bytes
	// should be).
	strs := make([dynamic]Pkg_Str, 0, 8)
	defer delete(strs)
	for s, v in m.rodata_strings {
		if v.off >= rr.rodata.lo && v.off < rr.rodata.hi {
			append(&strs, Pkg_Str{off = i64(v.off - rr.rodata.lo), str = s})
		}
	}
	for a in 1 ..< len(strs) {
		v := strs[a]
		b := a
		for b > 0 && strs[b - 1].off > v.off {
			strs[b] = strs[b - 1]
			b -= 1
		}
		strs[b] = v
	}
	pw_u32(w, u32(len(strs)))
	for s in strs {
		pw_i64(w, s.off)
		pw_string(w, s.str)
	}
	tls_span := Span{}
	if capture.proc_tls_globals != nil {
		tls_span = capture.proc_tls_globals[i]
	}
	pw_u32(w, u32(tls_span.hi - tls_span.lo))
	for ti in tls_span.lo ..< tls_span.hi {
		gi := m.tls_used[ti]
		pw_string(w, pkg_canon_name(c, m.program.globals[gi].name))
		pw_i64(w, i64(m.tls_offsets[gi]))
	}
	pw_i64(w, i64(m.tls_template_size))
	pw_i64(w, i64(m.tls_align))
	pw_bytes(w, m.rodata[rr.rodata.lo:rr.rodata.hi])
	pw_bytes(w, m.data[rr.data.lo:rr.data.hi])
}

// pkg_write_alias_record serializes an alias record: procedure i's identity
// plus the portable identity of the representative that owns its bytes. All
// content sections are empty (the representative's record carries them).
@(private)
pkg_write_alias_record :: proc(w: ^Pkg_Writer, c: ^Pkg_Emit_Cache, m: ^Module_Builder, i: int, target: string, target_inst: bool) {
	pw_string(w, pkg_canon_name(c, m.program.procs[i].name))
	inst := ""
	if pkg_proc_is_specialization(m.program.procs[i].name) {
		inst = pkg_canon_inst_key(c, m.program.inst_keys[i])
	}
	pw_string(w, inst)
	pw_string(w, target)
	pw_u8(w, 1 if target_inst else 0)
	// Empty content, exactly like a record of a procedure that emitted
	// nothing: no text, data or rodata, no fixups, no TLS.
	pw_i64(w, 0) // text_start
	pw_u8(w, 0) // uses_tls
	pw_bytes(w, nil) // text
	pw_u32(w, 0) // call fixups
	pw_u32(w, 0) // proc value fixups
	pw_u32(w, 0) // bounds fixups
	pw_u32(w, 0) // relocations
	pw_u32(w, 0) // ti fixups
	pw_u32(w, 0) // ti table relocs
	pw_u32(w, 0) // ti needs
	pw_u32(w, 0) // map info
	pw_u32(w, 0) // map cell
	pw_u32(w, 0) // hasher
	pw_u32(w, 0) // memcmp
	pw_u32(w, 0) // strings
	pw_u32(w, 0) // tls globals
	pw_i64(w, 0) // tls template size
	pw_i64(w, 0) // tls align
	pw_bytes(w, nil) // rodata
	pw_bytes(w, nil) // data
}

// pkg_write_entry stores the procedures of one package that this run can
// describe. Entries are shared by every program that imports the package at
// this key and are append-only in effect: a later build merges its new records
// into the existing blob (by procedure identity) instead of being refused, so
// coverage grows across programs instead of being fixed by the first one.
@(private)
pkg_write_entry :: proc(c: ^Pkg_Emit_Cache, index: int, m: ^Module_Builder, capture: ^Emit_Capture) -> bool {
	if index <= 0 || index >= len(c.keys) || c.keys[index] == {} {
		return false
	}
	// Serialize the read-merge-write against other compiler processes sharing
	// this cache directory. Without it two concurrent builds can both read the
	// same entry and the later rename silently drops the earlier one's records
	// (a replay miss later, never wrong code - but avoidable).
	lock := pkg_entry_lock(c.dir, c.keys[index])
	defer if lock != nil { os.close(lock) }
	old := pkg_entry_load(c, index)
	fresh: ^Pkg_Emit_Entry = nil
	if lock != nil {
		// The cached entry was read lazily during emission, possibly before
		// another process merged records into it: merge into the file as it is
		// now, under the lock.
		fresh = pkg_entry_read(c.dir, c.keys[index])
		old = fresh
	}
	defer if fresh != nil { pkg_entry_destroy(fresh) }
	body := Pkg_Writer{}
	defer delete(body.buf)
	added := 0
	for i in 0 ..< len(m.program.procs) {
		if pkg_index_of_proc(m.program.procs[i].name) != index {
			continue
		}
		// Identity first: a record already stored for this procedure cannot
		// change, so skip it before the (not cheap) cacheability walk, which
		// builds canonical type keys and walks the helper offset maps.
		identity, is_inst := pkg_record_identity(c, m, i)
		if old != nil {
			if is_inst {
				if _, dup := old.by_inst[identity]; dup {
					continue
				}
			} else {
				if _, dup := old.by_name[identity]; dup {
					continue
				}
			}
		}
		rr := capture.proc_ranges[i]
		if rr.alias != 0 {
			// Folded procedure: its bytes belong to the representative, whose
			// own record already carries them. Store an alias so a later
			// pruned attempt can map this procedure onto the representative's
			// placement instead of aborting on a missing record. A chain
			// (a representative that was itself replayed as an alias) is
			// resolved to the final representative: the alias must name a
			// procedure with its own text.
			rep := rr.alias - 1
			guard := 0
			for rep >= 0 && rep < len(capture.proc_ranges) && capture.proc_ranges[rep].alias != 0 && guard < len(capture.proc_ranges) {
				rep = capture.proc_ranges[rep].alias - 1
				guard += 1
			}
			if rep < 0 || rep >= len(capture.proc_ranges) || capture.proc_ranges[rep].alias != 0 || rep == i {
				continue
			}
			_, _, identity_ok := pkg_portable_identity(c, m.program, i)
			target, target_inst, target_ok := pkg_portable_identity(c, m.program, rep)
			if !identity_ok || !target_ok {
				if c.debug {
					fmt.eprintfln("pkg emit: folded %q onto %q has no portable identity", m.program.procs[i].name, m.program.procs[rep].name)
				}
				continue
			}
			if c.debug {
				fmt.eprintfln("pkg emit: folded %q onto %q (alias stored)", m.program.procs[i].name, m.program.procs[rep].name)
			}
			pkg_write_alias_record(&body, c, m, i, target, target_inst)
			added += 1
			continue
		}
		if !pkg_proc_cacheable(c, m, i, rr) {
			if c.debug {
				fmt.eprintfln("pkg emit: not storing %q (text %d..%d)", m.program.procs[i].name, rr.start, rr.end)
			}
			continue
		}
		if c.debug {
			fmt.eprintfln("pkg emit: storing %q (%d bytes, inst %v)", m.program.procs[i].name, rr.end - rr.start, is_inst)
		}
		pkg_write_record(&body, c, m, capture, i, rr)
		added += 1
	}
	if old != nil && added == 0 {
		return false
	}

	w := Pkg_Writer{}
	defer delete(w.buf)
	for b in PKG_EMIT_MAGIC {
		pw_u8(&w, b)
	}
	pw_u16(&w, PKG_EMIT_VERSION)
	pw_u16(&w, 0)
	pw_u64(&w, c.keys[index].a)
	pw_u64(&w, c.keys[index].b)
	pw_u64(&w, pkg_tls_fp(c, m))
	old_count := old != nil ? len(old.records) : 0
	pw_u32(&w, u32(old_count + added))
	if old != nil {
		// The record section of a parsed entry runs to the end of its blob.
		append(&w.buf, ..old.buffer[PKG_EMIT_HEADER_SIZE:])
	}
	append(&w.buf, ..body.buf[:])

	sub := fmt.aprintf("%s/pkgobj", c.dir)
	defer delete(sub)
	os.make_directory_all(sub)
	path := pkg_emit_path(c.dir, c.keys[index])
	defer delete(path)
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
	if c == nil || !c.ready || capture == nil || !replayed_valid(c) {
		return 0
	}
	// An interface-backed procedure has no checked body: storing its stub would
	// poison the store (entries are immutable and shared by content key) and a
	// later replay would emit an empty body. Fail loudly instead.
	if !c.read_only {
		for &p, i in m.program.procs {
			if !p.from_interface || m.reachable == nil || i >= len(m.reachable) || !m.reachable[i] {
				continue
			}
			fmt.eprintfln("pkg emit: refusing to store interface-backed procedure %q (no checked body)", p.name)
			return 0
		}
	}
	if m.backend != .Direct || m.freestanding {
		return 0
	}
	// A pruned attempt is read-only for the store (docs/emit_replay.md 8.1):
	// its checked program is not the full program, so a record emitted here
	// could bake in decisions made against interface-materialized state and
	// poison the content-addressed entry for every later program. Only a
	// full build grows coverage.
	if c.read_only {
		return 0
	}
	saved := 0
	for p in 1 ..< len(c.keys) {
		// Even when some procedures replayed, the new ones are merged into
		// the entry (duplicates are skipped by identity).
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
