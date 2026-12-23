// Persistent daemon session for builds.
//
// The incremental daemon keeps a whole checker session in memory: the checked
// program, the type table and the const/template/group tables a re-check needs.
// Its edits are served in ~15 ms, but the state dies with the process, so the
// next build after a restart re-checks everything. This file persists the
// session so a fresh process can resume from it:
//
//     slot  = H(compiler fingerprint, main file path, test mode)
//     entry = H(compiler fingerprint, imported package graph fingerprint,
//               main skeleton hash) + the exported session
//
// The slot is what lets a build find a candidate entry before it has loaded
// the packages (and before it knows the import graph). The entry itself is
// re-validated against the freshly loaded program before anything is used:
// the import graph fingerprint and the skeleton hash must match, the payload
// checksum covers every stored byte (the checked trees and the per-procedure
// content hashes are validated in bulk through it), and the type table is
// checked against its stored raw fingerprint. Procedure bodies that changed
// are re-checked exactly like a daemon request would; any other mismatch
// discards the entry and runs a full check.
//
// On by default (ODINC_CACHE without "session_persist" opts out): the 53-suite corpus
// differential proves a resumed build byte-identical to a full build of
// the same source (docs/session_persist.md section 6).

package driver

import "core:fmt"
import "core:os"
import "core:slice"
import "core:time"
import "base:intrinsics"
import "base:runtime"
import "../ast"
import "../checked"
import "../diag"
import "../packages"
import "../parallel"
import "../persist"
import "../sema"
import x64 "../backend/x64"

@(private)
SESSION_PERSIST_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'S', 'E', 'S', '1'}

@(private)
SESSION_PERSIST_VERSION :: u16(11)

// magic(8) + version(2) + flags(2) + slot(16) + payload length(8) +
// imports(16) + skeleton(16) + type-table identity(8, the raw table hash) + main proc count(4)
// + proc count(4) + global count(4) + type count(4) + raw type-table hash(8)
// + preload skeleton(16) + payload checksum(8) = 124. v2: procedure records in the payload are
// length-prefixed so a later save can copy unchanged records byte-for-byte
// (dirty-only delta). v3: the session payload gains the full_entry_package
// flag. The version bump rejects every entry saved under the old
// reachable-only entry semantics (dead entry procedures were never checked
// in them), so a resumed build re-checks from source instead of trusting a
// stale session that skipped those bodies.
// v4: the header gains the pre-load skeleton fingerprint (see
// preload_skeleton_fp): appended at the end so every earlier field keeps its
// offset and the payload (identity block + session export) is byte-identical
// to v3. The version bump also makes the candidate check reject v3 headers by
// itself: a v3 entry can never be resumed by this compiler, so it must not
// disable pruning.
// v5: the identity section ends with one record per loaded package (path,
// content fingerprint, code fingerprint - the comment/whitespace-insensitive
// token identity of session_identity.odin). An entry whose imported graph
// changed only in comments or whitespace is now accepted instead of forcing a
// full re-check; the header's import fingerprint stays as a fast path and may
// be stale after such a resume (records decide validity, never the header).
// v5 exists because v4 was claimed by two different layouts (preload-only and
// package-records-only); the preload field keeps its v4 offset.
// v6: each package record carries one record per source file (path, content,
// code and declaration identity) instead of a single package code identity. A
// file edited only inside procedure bodies keeps its declaration identity, so
// the entry is accepted and its edited procedures are re-checked from the new
// text through the session's edit path (docs/session_persist.md, M8.223).
// v7: the entry ends its header with a checksum of the payload (identity block
// + session export). The per-procedure content hashes are validated in bulk by
// that checksum instead of re-hashing every restored procedure: the import is
// deterministic, so a payload whose bytes match what a save wrote can only
// produce the trees the save hashed. Any checksum mismatch falls back to a full
// check exactly like a failed per-procedure comparison did.
// v8: procedure records carry is_global_init and is_disabled. The former is
// set only when the checker synthesizes __odinc_global_init, and the emitter
// materializes aggregate literals of that procedure as static .data instead
// of stack temps; the latter drops the calls of an @(disabled=true)
// procedure. A restored session without them emitted different code.
// v9: procedure records also carry the instantiation substitutions
// (poly_names/poly_bounds, int_poly_names/int_poly_values - a default
// argument expression is checked with them pushed) and #branch_location's
// file line table (branch_file/branch_line_starts - the emitter resolves the
// branch statement's line/column against it). A restored session without
// them rejected or mis-emitted the next edit: a call with a poly-typed
// default argument failed to re-check, and branch locations pointed at stale
// lines.
// v10: expression records also carry is_union_tag, is_branch_location,
// disabled_call, untyped_bool and arg_order. The emitter reads all but
// untyped_bool (a union tag literal must not be canonicalized as a type id nor
// counted as a type-info need, a #branch_location resolves its source
// location, a disabled call is dropped, and named arguments are evaluated in
// source order), so a restored session emitted different code: a resumed
// build of a program with type switches over unions needed type info a full
// check does not, and its binary differed (found by tools/incr_edit_fuzz.py,
// docs/incr_fuzz.md).
@(private)
SESSION_PERSIST_HEADER :: 124

// session_payload_checksum fingerprints an entry payload (everything after the
// header). Four independent multiply-xor chains over 32-byte blocks keep it
// memory-bound: the direct backend does not unroll, so the block loop is
// written out explicitly, and the whole 58 MB OLS payload costs a few ms.
@(private)
session_payload_checksum :: proc(data: []u8) -> u64 {
	h0: u64 = 0x243f6a8885a308d3
	h1: u64 = 0x13198a2e03707344
	h2: u64 = 0xa4093822299f31d0
	h3: u64 = 0x082efa98ec4e6c89
	n := len(data)
	p := raw_data(data)
	i := 0
	for ; i + 32 <= n; i += 32 {
		h0 = (h0 ~ intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i)))) * 0x9E3779B185EBCA87
		h1 = (h1 ~ intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i) + 8))) * 0xC2B2AE3D27D4EB4F
		h2 = (h2 ~ intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i) + 16))) * 0x165667B19E3779F9
		h3 = (h3 ~ intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i) + 24))) * 0x85EBCA77C2B2AE63
	}
	h := h0 ~ h1 ~ h2 ~ h3
	for ; i + 8 <= n; i += 8 {
		h = (h ~ intrinsics.unaligned_load((^u64)(uintptr(p) + uintptr(i)))) * 0x9E3779B185EBCA87
	}
	tail: u64
	shift: uint
	for ; i < n; i += 1 {
		tail |= u64(data[i]) << shift
		shift += 8
	}
	h = (h ~ tail) * 0x9E3779B185EBCA87
	h ~= h >> 33
	h *= 0xff51afd7ed558ccd
	h ~= h >> 33
	return h
}

// session_persist_enabled is on by default when the disk cache is enabled;
// ODINC_CACHE without "session_persist" opts out.
session_persist_enabled :: proc() -> bool {
	return cache_feature_enabled(.Session_Persist)
}

@(private)
session_persist_debug :: proc() -> bool {
	v, ok := os.lookup_env("ODINC_DEBUG_SESSION", context.allocator)
	return ok && v != "" && v != "0"
}

// session_slot_key identifies the (compiler, main file, test mode, entry
// spelling) entry a build may resume from. The spelling is part of the
// identity: the entry path as given ends up in diagnostics and in emitted
// Source_Code_Location data, so a session saved under one spelling must not
// be resumed by a build spelling the same file differently (its retained
// procedures would keep the old spelling).
session_slot_key :: proc(compiler_fp: packages.Fingerprint, abs_src: string, test_mode: bool, display: string = "") -> packages.Fingerprint {
	fp := compiler_fp
	packages.fingerprint_add_string(&fp, "odinc-session-slot-v2")
	packages.fingerprint_add_string(&fp, abs_src)
	flag: [1]u8
	flag[0] = 1 if test_mode else 0
	packages.fingerprint_add_bytes(&fp, flag[:])
	packages.fingerprint_add_string(&fp, display)
	return fp
}

@(private)
session_persist_dir :: proc() -> string {
	return fmt.aprintf("%s/session", cache_dir())
}

@(private)
session_persist_path :: proc(slot: packages.Fingerprint) -> string {
	dir := session_persist_dir()
	defer delete(dir)
	return keyed_path(dir, slot, ".bin")
}

// Session_Probe_Kind classifies the entry header a candidate check finds,
// before any package is loaded.
Session_Probe_Kind :: enum {
	// No entry file for this slot: nothing can resume.
	None,
	// An entry file exists but this compiler would certainly reject it at
	// load (truncated header, bad magic, version or slot mismatch), so it
	// can never resume and must not disable pruning either.
	Stale_Header,
	// The header could not be read: doubt, treated as a candidate exactly
	// like the old exists-implies-candidate check.
	Unreadable,
	// A current-version header whose slot matches: the stored pre-load
	// fingerprint decides (see session_persist_candidate).
	Valid,
}

// session_persist_probe reads only the entry header (the first
// SESSION_PERSIST_HEADER bytes; the payload is never touched here). It
// mirrors the checks session_persist_load performs before the payload, so
// Stale_Header means the post-load validation is guaranteed to reject the
// entry too.
@(private)
session_persist_probe :: proc(path: string, slot: packages.Fingerprint) -> (kind: Session_Probe_Kind, preload_fp: packages.Fingerprint) {
	f, err := os.open(path)
	if err != nil {
		if !os.exists(path) {
			return .None, {}
		}
		return .Unreadable, {}
	}
	defer os.close(f)
	buf: [SESSION_PERSIST_HEADER]u8
	n := 0
	for n < len(buf) {
		rn, rerr := os.read(f, buf[n:])
		n += rn
		if rerr == .EOF {
			break
		}
		if rerr != nil {
			return .Unreadable, {}
		}
		if rn == 0 {
			break
		}
	}
	if n < SESSION_PERSIST_HEADER {
		return .Stale_Header, {}
	}
	magic := SESSION_PERSIST_MAGIC
	for i in 0 ..< 8 {
		if buf[i] != magic[i] {
			return .Stale_Header, {}
		}
	}
	if u16(buf[8]) | u16(buf[9]) << 8 != SESSION_PERSIST_VERSION {
		return .Stale_Header, {}
	}
	if read_u64_le(buf[:], 12) != slot.a || read_u64_le(buf[:], 20) != slot.b {
		return .Stale_Header, {}
	}
	preload_fp = {read_u64_le(buf[:], 100), read_u64_le(buf[:], 108)}
	return .Valid, preload_fp
}

// session_persist_candidate decides whether an existing entry may still
// resume from its header probe and the pre-load fingerprint computed for
// the current main text. It is a gate only: returning false merely allows
// interface pruning (and skips the forced materialized-bodies parse); the
// post-load validation in session_persist_load/session_persist_import is
// unchanged and remains the only path that can approve a resume. Every
// doubt (unreadable header, unavailable fingerprint) returns true, the
// pre-gate exists-implies-candidate behaviour.
@(private)
session_persist_candidate :: proc(kind: Session_Probe_Kind, stored_preload, preload_fp: packages.Fingerprint, preload_ok: bool) -> bool {
	debug := session_persist_debug()
	switch kind {
	case .None:
		return false
	case .Stale_Header:
		if debug { fmt.eprintln("session persist: entry header is stale or corrupt, not a resume candidate") }
		return false
	case .Unreadable:
		if debug { fmt.eprintln("session persist: entry header unreadable, treating entry as a resume candidate") }
		return true
	case .Valid:
		if !preload_ok {
			if debug { fmt.eprintln("session persist: preload fingerprint unavailable, treating entry as a resume candidate") }
			return true
		}
		if fingerprints_equal(preload_fp, stored_preload) {
			if debug { fmt.eprintln("session persist: preload fingerprint matches stored entry") }
			return true
		}
		if debug { fmt.eprintln("session persist: preload fingerprint mismatch, entry is stale (not a resume candidate)") }
		return false
	}
	return true
}

// Minimum on-disk sizes of the v6 identity records: a package record is a
// path length prefix, its two fingerprint words and a file count; a file
// record adds its path length prefix and six fingerprint words. Used to bound
// a corrupt count before allocating.
@(private)
SESSION_PKG_RECORD_MIN :: 4 + 2 * 8 + 4

@(private)
SESSION_FILE_RECORD_MIN :: 4 + 6 * 8 + 4

// session_pkg_record_read decodes one package identity record. The file count
// is bounded by the remaining entry bytes, so a corrupt count can never make
// the caller allocate more than the entry could hold.
@(private)
session_pkg_record_read :: proc(r: ^persist.Reader) -> (rec: Session_Pkg_Record, ok: bool) {
	rec.path = persist.get_str_view(r)
	rec.content.a = persist.get_u64(r)
	rec.content.b = persist.get_u64(r)
	nf := persist.get_u32(r)
	// The writer stores the sentinel for an identity that could not be
	// computed: the record must never match.
	if !r.ok || nf == 0xFFFF_FFFF {
		return rec, false
	}
	if int(nf) > (len(r.data) - r.off) / SESSION_FILE_RECORD_MIN {
		return rec, false
	}
	if nf > 0 {
		rec.files = make([]Session_File_Record, int(nf))
	}
	for i in 0 ..< int(nf) {
		f := &rec.files[i]
		f.path = persist.get_str_view(r)
		f.content.a = persist.get_u64(r)
		f.content.b = persist.get_u64(r)
		f.code.a = persist.get_u64(r)
		f.code.b = persist.get_u64(r)
		f.decl.a = persist.get_u64(r)
		f.decl.b = persist.get_u64(r)
		nb := persist.get_u32(r)
		if !r.ok || int(nb) > (len(r.data) - r.off) / 16 {
			return rec, false
		}
		if nb > 0 {
			f.body = make([]packages.Fingerprint, int(nb))
		}
		for k in 0 ..< int(nb) {
			f.body[k].a = persist.get_u64(r)
			f.body[k].b = persist.get_u64(r)
		}
	}
	return rec, r.ok
}

@(private)
session_pkg_record_write :: proc(w: ^persist.Writer, rec: ^Session_Pkg_Record) {
	persist.put_str(w, rec.path)
	persist.put_u64(w, rec.content.a)
	persist.put_u64(w, rec.content.b)
	persist.put_u32(w, u32(len(rec.files)))
	for &f in rec.files {
		persist.put_str(w, f.path)
		persist.put_u64(w, f.content.a)
		persist.put_u64(w, f.content.b)
		persist.put_u64(w, f.code.a)
		persist.put_u64(w, f.code.b)
		persist.put_u64(w, f.decl.a)
		persist.put_u64(w, f.decl.b)
		persist.put_u32(w, u32(len(f.body)))
		for h in f.body {
			persist.put_u64(w, h.a)
			persist.put_u64(w, h.b)
		}
	}
}

// Session_Persist owns one loaded entry.
Session_Persist :: struct {
	buffer:          []u8,
	buffer_mapped:   bool,
	reader:          persist.Reader,
	body_hashes:     []packages.Fingerprint,
	proc_hashes:     []x64.Proc_Hash,
	raw_tt_fp:       u64,
	main_proc_count: int,
	proc_count:      int,
	global_count:    int,
	type_count:      int,
	pkg_records:     []Session_Pkg_Record,
	// Files whose edit was body-only (declaration identity unchanged): the
	// entry is resumable if the changed procedures are re-checked from their
	// new text.
	dirty_files:     []Session_Dirty_File,
	valid:           bool,
	debug:           bool,
}

session_persist_destroy :: proc(s: ^Session_Persist) {
	delete(s.body_hashes)
	delete(s.proc_hashes)
	for &rec in s.pkg_records {
		for &f in rec.files {
			delete(f.body)
		}
		delete(rec.files)
	}
	delete(s.pkg_records)
	for &df in s.dirty_files {
		delete(df.changed)
	}
	delete(s.dirty_files)
	if s.buffer_mapped {
		m := Mapped_File{data = s.buffer}
		mapped_file_close(&m)
	} else {
		delete(s.buffer)
	}
	s^ = {}
}

// session_persist_load reads and header-validates the entry for this program
// identity. The session payload itself is only read by session_persist_import.
// `loaded` is the freshly loaded package graph: when the header's content
// fingerprint changed, the per-file identities decide whether the edit was
// comments/whitespace only (accepted as before) or inside procedure bodies
// only (accepted, with the edited files recorded in dirty_files). `exclude` is
// the entry file path (covered by the skeleton hash, not by the package
// records) and `file` the flattened AST the source-id body ranges come from.
session_persist_load :: proc(abs_src: string, compiler_fp: packages.Fingerprint, test_mode: bool, imports_fp: packages.Fingerprint, skel_hash: packages.Fingerprint, main_proc_count: int, loaded: ^packages.Loaded = nil, file: ^ast.File = nil, display: string = "") -> Session_Persist {
	e: Session_Persist
	e.debug = session_persist_debug()
	slot := session_slot_key(compiler_fp, abs_src, test_mode, display)
	path := session_persist_path(slot)
	defer delete(path)
	// The entry is only ever read: map it and let the payload reader point
	// into the mapping instead of copying 58 MB into the heap first.
	buf: []u8
	if mf, mapped := mapped_file_open(path); mapped {
		buf = mf.data
		e.buffer_mapped = true
	} else if data, err := os.read_entire_file(path, context.allocator); err == nil {
		buf = data
	} else {
		if e.debug { fmt.eprintfln("session persist: no entry at %s", path) }
		return e
	}
	e.buffer = buf
	if len(buf) < SESSION_PERSIST_HEADER {
		if e.debug { fmt.eprintln("session persist: header truncated") }
		session_persist_destroy(&e)
		return e
	}
	magic := SESSION_PERSIST_MAGIC
	for i in 0 ..< 8 {
		if buf[i] != magic[i] {
			if e.debug { fmt.eprintln("session persist: bad magic") }
			session_persist_destroy(&e)
			return e
		}
	}
	if u16(buf[8]) | u16(buf[9]) << 8 != SESSION_PERSIST_VERSION {
		if e.debug { fmt.eprintln("session persist: bad version") }
		session_persist_destroy(&e)
		return e
	}
	if read_u64_le(buf, 12) != slot.a || read_u64_le(buf, 20) != slot.b {
		if e.debug { fmt.eprintln("session persist: slot mismatch") }
		session_persist_destroy(&e)
		return e
	}
	payload_len := read_u64_le(buf, 28)
	if payload_len != u64(len(buf) - SESSION_PERSIST_HEADER) {
		if e.debug { fmt.eprintfln("session persist: payload length %d != %d", payload_len, len(buf) - SESSION_PERSIST_HEADER) }
		session_persist_destroy(&e)
		return e
	}
	imports_match := read_u64_le(buf, 36) == imports_fp.a && read_u64_le(buf, 44) == imports_fp.b
	if read_u64_le(buf, 52) != skel_hash.a || read_u64_le(buf, 60) != skel_hash.b {
		if e.debug { fmt.eprintln("session persist: skeleton hash mismatch") }
		session_persist_destroy(&e)
		return e
	}
	e.main_proc_count = int(read_u32_le(buf, 76))
	e.proc_count = int(read_u32_le(buf, 80))
	e.global_count = int(read_u32_le(buf, 84))
	e.type_count = int(read_u32_le(buf, 88))
	e.raw_tt_fp = read_u64_le(buf, 92)
	if e.main_proc_count != main_proc_count {
		if e.debug { fmt.eprintfln("session persist: main proc count %d != %d", e.main_proc_count, main_proc_count) }
		session_persist_destroy(&e)
		return e
	}
	// Bulk integrity: the payload checksum stands in for re-hashing every
	// restored procedure (the import is deterministic, so matching bytes can
	// only yield the trees the save hashed). A mismatch is corruption and
	// falls back to a full check.
	if session_payload_checksum(buf[SESSION_PERSIST_HEADER:]) != read_u64_le(buf, 116) {
		if e.debug { fmt.eprintln("session persist: payload checksum mismatch") }
		session_persist_destroy(&e)
		return e
	}
	// Identity section: body hashes (parallel to the main procedures), one
	// checked-content hash per program procedure, then one record per loaded
	// package (v6).
	r := persist.reader_make(buf[SESSION_PERSIST_HEADER:])
	n_body := int(persist.get_u32(&r))
	n_procs := int(persist.get_u32(&r))
	if !r.ok || n_body != e.main_proc_count || n_procs != e.proc_count {
		session_persist_destroy(&e)
		return e
	}
	e.body_hashes = make([]packages.Fingerprint, n_body)
	for i in 0 ..< n_body {
		e.body_hashes[i].a = persist.get_u64(&r)
		e.body_hashes[i].b = persist.get_u64(&r)
	}
	e.proc_hashes = make([]x64.Proc_Hash, n_procs)
	for i in 0 ..< n_procs {
		e.proc_hashes[i].a = persist.get_u64(&r)
		e.proc_hashes[i].b = persist.get_u64(&r)
	}
	n_pkg := int(persist.get_u32(&r))
	if !r.ok || n_pkg < 0 || n_pkg > len(buf) / SESSION_PKG_RECORD_MIN {
		session_persist_destroy(&e)
		return e
	}
	e.pkg_records = make([]Session_Pkg_Record, n_pkg)
	for i in 0 ..< n_pkg {
		rec, rec_ok := session_pkg_record_read(&r)
		if !rec_ok {
			delete(rec.files)
			session_persist_destroy(&e)
			return e
		}
		e.pkg_records[i] = rec
	}
	if !r.ok {
		session_persist_destroy(&e)
		return e
	}
	if !imports_match {
		// The imported graph's content fingerprint changed. The entry is
		// still valid when every package's code identity (token stream,
		// comments and whitespace ignored) is unchanged - a comment-only
		// edit re-checks nothing - or, per file, when the declaration
		// identity is unchanged too: the edit only touched procedure bodies,
		// and the edited files are re-checked from their new text after the
		// import.
		matched, checked, dirty := session_graph_records_match(e.pkg_records, loaded, abs_src, file)
		if e.debug {
			fmt.eprintfln("session persist: import graph fingerprint mismatch (records match %v, %d package(s) re-tokenized, %d body-edited file(s))", matched, checked, len(dirty))
		}
		if !matched {
			delete(dirty)
			session_persist_destroy(&e)
			return e
		}
		e.dirty_files = dirty
	}
	e.reader = r
	e.valid = true
	return e
}

// session_persist_import restores the session from a loaded entry and validates
// it against the freshly loaded program: program shape, type-table raw
// fingerprint (checked inside the import), and the payload checksum validated
// at load. `memo` is seeded with the stored procedure hashes for the emission
// replay that follows.
session_persist_import :: proc(e: ^Session_Persist, session: ^sema.Session, file: ^ast.File, diags: ^diag.List, memo: ^Proc_Hash_Memo) -> bool {
	if !e.valid {
		return false
	}
	sema.session_io_debug = e.debug
	checked.serialize_debug = e.debug
	defer {
		sema.session_io_debug = false
		checked.serialize_debug = false
	}
	t_imp := time.tick_now()
	if !sema.session_import(session, &e.reader, sema.Session_Import_Env{file = file, diags = diags, check_type_table_raw = true, type_table_raw_fp = e.raw_tt_fp}) {
		if e.debug { fmt.eprintln("session persist: session import failed") }
		return false
	}
	// The type table's main-package name is set by a full check from the
	// entry file (sema.check); it is not part of the session payload, so an
	// imported table would render its own types unqualified. The canonical
	// name is not merely cosmetic: it is written into the emitted type info
	// (and is what runtime type_info_of reports), so without this a resumed
	// build's binary differs from a fresh one.
	session.program.types.package_name = file.package_name
	t_imp_end := time.tick_now()
	// The producing check must have covered the whole entry package (the
	// driver's builds always ask for that): a session that is neither a
	// full check nor a full-entry check never checked dead entry
	// procedures, and resuming it would silently keep their diagnostics
	// hidden.
	if session.reachable_only && !session.full_entry_package {
		if e.debug { fmt.eprintln("session persist: session was not checked with the full entry package") }
		return false
	}
	if len(session.program.procs) != e.proc_count || len(session.program.globals) != e.global_count || len(session.program.types.infos) != e.type_count {
		if e.debug { fmt.eprintln("session persist: restored program shape differs") }
		return false
	}
	t_tt := time.tick_now()
	// Every procedure's checked content was validated in bulk by the entry's
	// payload checksum (session_persist_load): the import is deterministic, so
	// a payload whose bytes match a save can only yield the trees that save
	// hashed. The stored hashes are seeded into the memo the emission replay
	// reuses; a procedure is re-hashed only when the edit path re-checks it
	// (the driver clears its done flag).
	memo^ = proc_hash_memo_init(&session.program)
	for h, i in e.proc_hashes {
		if i >= len(memo.hashes) {
			break
		}
		memo.hashes[i] = h
		memo.done[i] = true
	}
	if e.debug {
		t_end := time.tick_now()
		fmt.eprintfln("session persist import: payload %.1f ms, type table %.1f ms, %d proc hash(es) seeded %.1f ms",
			time.duration_milliseconds(time.tick_diff(t_imp, t_imp_end)),
			time.duration_milliseconds(time.tick_diff(t_imp_end, t_tt)),
			len(session.program.procs),
			time.duration_milliseconds(time.tick_diff(t_tt, t_end)))
	}
	return true
}

// Session_Prev is the previous entry for a slot, read for dirty-only delta
// saves and for the unchanged-entry save skip.
Session_Prev :: struct {
	buf:             []u8,
	buf_mapped:      bool,
	payload:         []u8,
	checksum:        u64,
	checksum_checked: bool,
	checksum_ok:     bool,
	hashes:          []x64.Proc_Hash,
	body_hashes:     []packages.Fingerprint,
	// The type-table bytes the payload stores (a view into buf), for the
	// save-side reuse of an unchanged table.
	table:           []u8,
	pkg_records:     []Session_Pkg_Record,
	imports_fp:      packages.Fingerprint,
	raw_tt_fp:       u64,
	skel_hash:       packages.Fingerprint,
	main_proc_count: int,
	proc_count:      int,
	global_count:    int,
	type_count:      int,
	ok:              bool,
}

@(private)
session_prev_destroy :: proc(p: ^Session_Prev) {
	delete(p.hashes)
	delete(p.body_hashes)
	for &rec in p.pkg_records {
		for &f in rec.files {
			delete(f.body)
		}
		delete(rec.files)
	}
	delete(p.pkg_records)
	if p.buf_mapped {
		m := Mapped_File{data = p.buf}
		mapped_file_close(&m)
	} else {
		delete(p.buf)
	}
	p^ = {}
}

// session_prev_payload_valid validates the previous entry's payload checksum,
// once, before any of its bytes are reused: a record copied out of a corrupt
// payload would otherwise be re-blessed by the new entry's own checksum.
@(private)
session_prev_payload_valid :: proc(p: ^Session_Prev) -> bool {
	if !p.checksum_checked {
		p.checksum_ok = session_payload_checksum(p.buf[SESSION_PERSIST_HEADER:]) == p.checksum
		p.checksum_checked = true
	}
	return p.checksum_ok
}

// session_persist_read_prev reads the previous entry for a slot for
// dirty-only delta saves: its payload bytes, per-procedure hashes and
// type-table fingerprints. Any inconsistency returns ok=false and the
// caller writes a full entry instead.
@(private)
session_persist_read_prev :: proc(slot: packages.Fingerprint) -> (prev: Session_Prev) {
	path := session_persist_path(slot)
	defer delete(path)
	data: []u8
	if mf, mapped := mapped_file_open(path); mapped {
		data = mf.data
		prev.buf_mapped = true
	} else if d, err := os.read_entire_file(path, context.allocator); err == nil {
		data = d
	}
	if data == nil {
		return
	}
	if len(data) < SESSION_PERSIST_HEADER {
		if prev.buf_mapped { m := Mapped_File{data = data}; mapped_file_close(&m) } else { delete(data) }
		return
	}
	fail :: proc(prev: ^Session_Prev) {
		delete(prev.hashes)
		delete(prev.body_hashes)
		for &rec in prev.pkg_records {
			for &f in rec.files {
				delete(f.body)
			}
			delete(rec.files)
		}
		delete(prev.pkg_records)
		if prev.buf_mapped {
			m := Mapped_File{data = prev.buf}
			mapped_file_close(&m)
		} else {
			delete(prev.buf)
		}
		prev^ = {}
	}
	magic := SESSION_PERSIST_MAGIC
	for i in 0 ..< 8 {
		if data[i] != magic[i] {
			if prev.buf_mapped { m := Mapped_File{data = data}; mapped_file_close(&m) } else { delete(data) }
			return
		}
	}
	if u16(data[8]) | u16(data[9]) << 8 != SESSION_PERSIST_VERSION {
		if prev.buf_mapped { m := Mapped_File{data = data}; mapped_file_close(&m) } else { delete(data) }
		return
	}
	if read_u64_le(data, 12) != slot.a || read_u64_le(data, 20) != slot.b {
		if prev.buf_mapped { m := Mapped_File{data = data}; mapped_file_close(&m) } else { delete(data) }
		return
	}
	payload_len := int(read_u64_le(data, 28))
	if payload_len < 0 || SESSION_PERSIST_HEADER + payload_len != len(data) {
		if prev.buf_mapped { m := Mapped_File{data = data}; mapped_file_close(&m) } else { delete(data) }
		return
	}
	prev.buf = data
	prev.checksum = read_u64_le(data, 116)
	prev.imports_fp.a = read_u64_le(data, 36)
	prev.imports_fp.b = read_u64_le(data, 44)
	prev.skel_hash.a = read_u64_le(data, 52)
	prev.skel_hash.b = read_u64_le(data, 60)
	prev.main_proc_count = int(read_u32_le(data, 76))
	prev.proc_count = int(read_u32_le(data, 80))
	prev.global_count = int(read_u32_le(data, 84))
	prev.type_count = int(read_u32_le(data, 88))
	prev.raw_tt_fp = read_u64_le(data, 92)
	if prev.main_proc_count < 0 || prev.main_proc_count > 1 << 24 ||
	   prev.proc_count < 0 || prev.proc_count > 1 << 24 {
		fail(&prev)
		return
	}
	r := persist.reader_make(data[SESSION_PERSIST_HEADER:])
	n_body := int(persist.get_u32(&r))
	n_procs := int(persist.get_u32(&r))
	if !r.ok || n_body != prev.main_proc_count || n_procs != prev.proc_count {
		fail(&prev)
		return
	}
	prev.body_hashes = make([]packages.Fingerprint, n_body)
	for i in 0 ..< n_body {
		prev.body_hashes[i].a = persist.get_u64(&r)
		prev.body_hashes[i].b = persist.get_u64(&r)
	}
	prev.hashes = make([]x64.Proc_Hash, n_procs)
	for i in 0 ..< n_procs {
		prev.hashes[i].a = persist.get_u64(&r)
		prev.hashes[i].b = persist.get_u64(&r)
	}
	n_pkg := int(persist.get_u32(&r))
	if !r.ok || n_pkg < 0 || n_pkg > len(data) / SESSION_PKG_RECORD_MIN {
		fail(&prev)
		return
	}
	prev.pkg_records = make([]Session_Pkg_Record, n_pkg)
	for i in 0 ..< n_pkg {
		rec, rec_ok := session_pkg_record_read(&r)
		if !rec_ok {
			delete(rec.files)
			fail(&prev)
			return
		}
		prev.pkg_records[i] = rec
	}
	if !r.ok {
		fail(&prev)
		return
	}
	prev.payload = data[SESSION_PERSIST_HEADER + r.off:]
	// Locate the type-table bytes (the second payload field: the apd list,
	// then the length-prefixed table). A corrupt length refuses the reuse,
	// never the entry: the caller only reads `table` for the reuse decision.
	pr := persist.reader_make(prev.payload)
	n_apd := int(persist.get_u32(&pr))
	tt_len := -1
	if pr.ok && n_apd >= 0 && n_apd <= 1 << 24 {
		persist.skip(&pr, n_apd * 8)
		tt_len = int(persist.get_u32(&pr))
	}
	if pr.ok && tt_len > 0 && tt_len <= len(prev.payload) - pr.off {
		prev.table = prev.payload[pr.off:pr.off + tt_len]
	}
	prev.ok = true
	return
}

// Pkg_Identity_Job is the shared state of the parallel package-identity
// pass: each worker computes records[lo..<hi] for the packages its range
// covers (skipping the ones a previous entry already describes) and writes
// nothing another worker reads.
@(private)
Pkg_Identity_Job :: struct {
	packages: []packages.Loaded_Package,
	exclude:  string,
	ranges:   ^Session_Body_Ranges,
	skip:     []bool,
	recs:     []Session_Pkg_Record,
	oks:      []bool,
}

@(private)
pkg_identity_range :: proc(user: rawptr, worker: int, lo: int, hi: int) {
	job := cast(^Pkg_Identity_Job)user
	// Records outlive the workers, so their storage comes from the
	// thread-safe heap, not the worker arena.
	prev_alloc := context.allocator
	context.allocator = runtime.heap_allocator()
	defer context.allocator = prev_alloc
	for i in lo ..< hi {
		if job.skip[i] {
			continue
		}
		rec, ok := session_pkg_identity(&job.packages[i], job.exclude, job.ranges)
		job.recs[i] = rec
		job.oks[i] = ok
	}
}

// session_persist_save stores the current session for this program identity.
// The write is atomic (temp file + rename); a failure leaves the previous
// entry untouched. When the previous entry already stores exactly what this
// save would write, nothing is written (the entry stays valid for its own
// source identity, so a later load re-validates it like any other).
// `loaded` is the package graph of a driver build: it supplies the per-package
// identity records. The daemon passes nil and keeps the previous records when
// they describe the same imported graph.
session_persist_save :: proc(session: ^sema.Session, file: ^ast.File, counts: Main_Counts, body_hashes: []packages.Fingerprint, imports_fp: packages.Fingerprint, compiler_fp: packages.Fingerprint, skel_hash: packages.Fingerprint, test_mode: bool, abs_src: string, memo: ^Proc_Hash_Memo, preload_fp: packages.Fingerprint, preload_ok: bool, loaded: ^packages.Loaded = nil, display: string = "") -> bool {
	if !session_persist_enabled() || session == nil || file == nil {
		return false
	}
	debug := session_persist_debug()
	// Without the pre-load fingerprint the entry could not be gated before
	// loading; refusing the save keeps the exists-implies-candidate
	// fallback for the next build from ever trusting a fingerprint-less
	// header (and never writes a v5 header with a zero preload field).
	if !preload_ok {
		if debug { fmt.eprintln("session persist: no preload fingerprint, not saving") }
		return false
	}
	sema.session_io_debug = debug
	checked.serialize_debug = debug
	defer {
		sema.session_io_debug = false
		checked.serialize_debug = false
	}
	t0 := time.tick_now()
	slot := session_slot_key(compiler_fp, abs_src, test_mode, display)
	// Dirty-only delta: when a previous entry exists for this slot, copy
	// unchanged procedure records byte-for-byte from its payload. Change
	// detection is the same per-procedure content hash the entry itself is
	// validated with, so a copied record is exactly the record a full
	// export would write. Any doubt falls back to a full export.
	prev := session_persist_read_prev(slot)
	defer session_prev_destroy(&prev)
	have_prev := prev.ok
	changed: []bool
	prev_ranges: [][2]int
	if have_prev {
		changed = make([]bool, len(session.program.procs))
		any_changed := false
		for i in 0 ..< len(session.program.procs) {
			h := proc_hash_memo_get(memo, &session.program, i)
			if i >= len(prev.hashes) || h != prev.hashes[i] {
				changed[i] = true
				any_changed = true
			}
		}
		same_body := len(prev.body_hashes) == len(body_hashes) && len(prev.body_hashes) == counts.procs
		if same_body {
			for i in 0 ..< counts.procs {
				if !fingerprints_equal(prev.body_hashes[i], body_hashes[i]) {
					same_body = false
					break
				}
			}
		}
		if !any_changed && same_body &&
		   counts.procs == prev.main_proc_count &&
		   len(session.program.procs) == prev.proc_count &&
		   len(session.program.globals) == prev.global_count &&
		   len(session.program.types.infos) == prev.type_count &&
		   fingerprints_equal(skel_hash, prev.skel_hash) {
			// Every stored identity is unchanged: the entry on disk is the
			// exact bytes this save would write. Skip the export and the
			// write (the payload export is the save's dominant cost).
			if debug {
				fmt.eprintfln("session persist save: unchanged entry, skipped (%.1f ms)", time.duration_milliseconds(time.tick_diff(t0, time.tick_now())))
			}
			return true
		}
	}
	defer delete(changed)
	use_delta := false
	if have_prev && session_prev_payload_valid(&prev) {
		ranges: [][2]int
		ranges_ok: bool
		ranges, ranges_ok = sema.session_prev_proc_ranges(prev.payload)
		if ranges_ok && len(ranges) == len(prev.hashes) {
			use_delta = true
			prev_ranges = ranges
		} else {
			delete(ranges)
		}
		if debug {
			fmt.eprintfln("session persist save: prev proc hashes %d, ranges ok %v (%d), delta %v", len(prev.hashes), ranges_ok, len(prev_ranges), use_delta)
		}
	} else if have_prev && debug {
		fmt.eprintln("session persist save: previous entry payload checksum mismatch, full export")
	}
	defer delete(prev_ranges)
	payload := persist.writer_make()
	defer persist.writer_destroy(&payload)
	// The type-table export is the largest fixed cost of a save, and the
	// table rarely changes. When the previous entry's table bytes are
	// verified to reconstruct this table on import
	// (sema.session_table_export_matches replays the export format against
	// the table and applies the importer's map normalization), the delta
	// writes those bytes verbatim and the export is skipped: the entry
	// restores exactly what the current session holds, so every load-side
	// validation is unchanged.
	tt_data: []u8
	tt_reused := false
	if use_delta && len(prev.table) > 0 && sema.session_table_export_matches(&session.program.types, prev.table) {
		tt_reused = true
		if debug { fmt.eprintfln("session persist save: type table reused (%d bytes)", len(prev.table)) }
	}
	export_ok := false
	if use_delta {
		export_ok = sema.session_export_delta(session, &payload, &tt_data, prev.payload, prev_ranges, changed, tt_reused ? prev.table : nil)
	}
	if !export_ok {
		// A refused delta may already have written part of the payload:
		// start the full export from empty instead of appending to it, and
		// drop any table bytes the partial export produced.
		resize(&payload.buf, 0)
		if tt_data != nil {
			delete(tt_data)
			tt_data = nil
		}
		tt_reused = false
		export_ok = sema.session_export(session, &payload, &tt_data)
	}
	if !export_ok {
		if debug { fmt.eprintln("session persist: export refused") }
		return false
	}
	defer if !tt_reused { delete(tt_data) }
	// The table identity stored in the header is the raw hash of the table
	// bytes the payload carries - the one the resume re-computes and checks
	// (session_import, check_type_table_raw). A reused table's bytes are the
	// previous entry's, so its stored hash is reused with them.
	raw_tt_fp: u64
	if tt_reused {
		raw_tt_fp = prev.raw_tt_fp
	} else {
		raw_tt_fp = 0xcbf29ce484222325
		for b in tt_data {
			raw_tt_fp = (raw_tt_fp ~ u64(b)) * 0x100000001b3
		}
	}
	table_fp := raw_tt_fp
	ident := persist.writer_make()
	defer persist.writer_destroy(&ident)
	persist.put_u32(&ident, u32(counts.procs))
	persist.put_u32(&ident, u32(len(session.program.procs)))
	for i in 0 ..< counts.procs {
		h := body_hashes[i] if i < len(body_hashes) else packages.Fingerprint{}
		persist.put_u64(&ident, h.a)
		persist.put_u64(&ident, h.b)
	}
	for &p, i in session.program.procs {
		h := proc_hash_memo_get(memo, &session.program, i)
		persist.put_u64(&ident, h.a)
		persist.put_u64(&ident, h.b)
	}
	// Per-package identity records (v6). Reuse a previous record when the
	// package content is unchanged: its file identities cannot have moved.
	n_pkg := 0
	keep_prev_records := false
	if loaded != nil {
		n_pkg = len(loaded.packages)
	} else if have_prev && fingerprints_equal(imports_fp, prev.imports_fp) {
		// The daemon has no package graph at hand: keep the previous records
		// only when they describe the same imported graph.
		n_pkg = len(prev.pkg_records)
		keep_prev_records = true
	}
	persist.put_u32(&ident, u32(n_pkg))
	if loaded != nil {
		ranges: Session_Body_Ranges
		ranges_ready := false
		if r, ranges_ok := session_body_ranges(file, loaded); ranges_ok {
			ranges = r
			ranges_ready = true
		}
		defer if ranges_ready { session_body_ranges_destroy(&ranges) }
		// The identity of one package is independent of every other one
		// (each reads its own files and hashes them), so the packages that
		// need a fresh record are computed on parallel workers and written
		// in package order afterwards: the record bytes do not depend on
		// the worker count.
		n_pkg_loaded := len(loaded.packages)
		recs := make([]Session_Pkg_Record, n_pkg_loaded, runtime.heap_allocator())
		oks := make([]bool, n_pkg_loaded, runtime.heap_allocator())
		skip := make([]bool, n_pkg_loaded, runtime.heap_allocator())
		defer {
			for &rec in recs {
				session_pkg_record_owned_destroy(&rec, runtime.heap_allocator())
			}
			delete(recs, runtime.heap_allocator())
			delete(oks, runtime.heap_allocator())
			delete(skip, runtime.heap_allocator())
		}
		code_checked := 0
		for i in 0 ..< n_pkg_loaded {
			lp := &loaded.packages[i]
			if have_prev && i < len(prev.pkg_records) && prev.pkg_records[i].path == lp.path && prev.pkg_records[i].content == lp.fp {
				skip[i] = true
			} else {
				code_checked += 1
			}
		}
		pkg_job := Pkg_Identity_Job{
			packages = loaded.packages[:],
			exclude  = abs_src,
			ranges   = ranges_ready ? &ranges : nil,
			skip     = skip,
			recs     = recs,
			oks      = oks,
		}
		parallel.for_range(n_pkg_loaded, parallel.worker_count(), pkg_identity_range, &pkg_job)
		for i in 0 ..< n_pkg_loaded {
			lp := &loaded.packages[i]
			if skip[i] {
				session_pkg_record_write(&ident, &prev.pkg_records[i])
				continue
			}
			if oks[i] {
				session_pkg_record_write(&ident, &recs[i])
			} else {
				// An unreadable package stores a record that can never
				// match: the next load rejects and re-checks from source.
				persist.put_str(&ident, lp.path)
				persist.put_u64(&ident, lp.fp.a)
				persist.put_u64(&ident, lp.fp.b)
				persist.put_u32(&ident, 0xFFFF_FFFF)
			}
		}
		if debug {
			fmt.eprintfln("session persist save: %d package record(s), %d re-tokenized", n_pkg, code_checked)
		}
	} else if keep_prev_records {
		for &rec in prev.pkg_records {
			session_pkg_record_write(&ident, &rec)
		}
	}
	id_bytes := persist.writer_bytes(&ident)
	ses_bytes := persist.writer_bytes(&payload)
	payload_len := len(id_bytes) + len(ses_bytes)
	full := make([]u8, SESSION_PERSIST_HEADER + payload_len)
	defer delete(full)
	magic := SESSION_PERSIST_MAGIC
	for i in 0 ..< 8 {
		full[i] = magic[i]
	}
	full[8] = u8(SESSION_PERSIST_VERSION)
	full[9] = u8(SESSION_PERSIST_VERSION >> 8)
	write_u64_le(full, 12, slot.a)
	write_u64_le(full, 20, slot.b)
	write_u64_le(full, 28, u64(payload_len))
	write_u64_le(full, 36, imports_fp.a)
	write_u64_le(full, 44, imports_fp.b)
	write_u64_le(full, 52, skel_hash.a)
	write_u64_le(full, 60, skel_hash.b)
	write_u64_le(full, 68, table_fp)
	write_u32_le(full, 76, u32(counts.procs))
	write_u32_le(full, 80, u32(len(session.program.procs)))
	write_u32_le(full, 84, u32(len(session.program.globals)))
	write_u32_le(full, 88, u32(len(session.program.types.infos)))
	write_u64_le(full, 92, raw_tt_fp)
	write_u64_le(full, 100, preload_fp.a)
	write_u64_le(full, 108, preload_fp.b)
	copy(full[SESSION_PERSIST_HEADER:], id_bytes)
	copy(full[SESSION_PERSIST_HEADER + len(id_bytes):], ses_bytes)
	write_u64_le(full, 116, session_payload_checksum(full[SESSION_PERSIST_HEADER:]))
	dir := session_persist_dir()
	defer delete(dir)
	os.make_directory_all(dir)
	path := session_persist_path(slot)
	defer delete(path)
	tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	defer delete(tmp)
	if err := os.write_entire_file(tmp, full, os.Permissions_Read_All + {.Write_User}); err != nil {
		os.remove(tmp)
		return false
	}
	if err := os.rename(tmp, path); err != nil {
		os.remove(tmp)
		return false
	}
	if debug {
		fmt.eprintfln("session persist save: %d bytes, %.1f ms", len(full), time.duration_milliseconds(time.tick_diff(t0, time.tick_now())))
	}
	return true
}

// Limits on the store, mirroring the emission store: one entry per main file
// (a later save for the same slot replaces it), stale slots are evicted.
@(private)
SESSION_PERSIST_MAX_ENTRIES :: 32

@(private)
SESSION_PERSIST_MAX_AGE :: 14 * 24 * time.Hour

@(private)
Session_Entry :: struct {
	path:  string,
	mtime: time.Time,
}

session_persist_trim :: proc() {
	dir := session_persist_dir()
	defer delete(dir)
	fis, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(fis, context.allocator)
	entries := make([dynamic]Session_Entry, 0, len(fis))
	defer delete(entries)
	for fi in fis {
		if fi.type != .Regular || len(fi.name) < 4 || fi.name[len(fi.name) - 4:] != ".bin" {
			continue
		}
		append(&entries, Session_Entry{path = fi.fullpath, mtime = fi.modification_time})
	}
	kept := make([dynamic]Session_Entry, 0, len(entries))
	defer delete(kept)
	now := time.now()
	for e in entries {
		if time.since(e.mtime) > SESSION_PERSIST_MAX_AGE {
			os.remove(e.path)
		} else {
			append(&kept, e)
		}
	}
	if len(kept) <= SESSION_PERSIST_MAX_ENTRIES {
		return
	}
	slice.sort_by(kept[:], proc(a, b: Session_Entry) -> bool {
		return time.diff(b.mtime, a.mtime) < 0
	})
	for i in 0 ..< len(kept) - SESSION_PERSIST_MAX_ENTRIES {
		os.remove(kept[i].path)
	}
	_ = now
}
