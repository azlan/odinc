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
// the import graph fingerprint and the skeleton hash must match, the type
// table is compared through a fingerprint, and every procedure's checked
// content hash is compared with the stored one. Procedure bodies that changed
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
import "../ast"
import "../checked"
import "../diag"
import "../packages"
import "../persist"
import "../sema"
import "../types"
import x64 "../backend/x64"

@(private)
SESSION_PERSIST_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'S', 'E', 'S', '1'}

@(private)
SESSION_PERSIST_VERSION :: u16(4)

// magic(8) + version(2) + flags(2) + slot(16) + payload length(8) +
// imports(16) + skeleton(16) + type-table fingerprint(8) + main proc count(4)
// + proc count(4) + global count(4) + type count(4) + raw type-table hash(8)
// + preload skeleton(16) = 116. v2: procedure records in the payload are
// length-prefixed so a later save can copy unchanged records byte-for-byte
// (dirty-only delta). v3: the session payload gains the full_entry_package
// flag. The version bump rejects every entry saved under the old
// reachable-only entry semantics (dead entry procedures were never checked
// in them), so a resumed build re-checks from source instead of trusting a
// stale session that skipped those bodies. v4: the header gains the
// pre-load skeleton fingerprint (see preload_skeleton_fp): appended at the
// end so every earlier field keeps its offset and the payload (identity
// block + session export) is byte-identical to v3. The version bump also
// makes the candidate check reject v3 headers by itself: a v3 entry can
// never be resumed by this compiler, so it must not disable pruning.
@(private)
SESSION_PERSIST_HEADER :: 116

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

// session_slot_key identifies the (compiler, main file, test mode) entry a
// build may resume from.
session_slot_key :: proc(compiler_fp: packages.Fingerprint, abs_src: string, test_mode: bool) -> packages.Fingerprint {
	fp := compiler_fp
	packages.fingerprint_add_string(&fp, "odinc-session-slot-v1")
	packages.fingerprint_add_string(&fp, abs_src)
	flag: [1]u8
	flag[0] = 1 if test_mode else 0
	packages.fingerprint_add_bytes(&fp, flag[:])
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

// Session_Persist owns one loaded entry.
Session_Persist :: struct {
	buffer:          []u8,
	reader:          persist.Reader,
	body_hashes:     []packages.Fingerprint,
	proc_hashes:     []x64.Proc_Hash,
	types_fp:        u64,
	raw_tt_fp:       u64,
	main_proc_count: int,
	proc_count:      int,
	global_count:    int,
	type_count:      int,
	valid:           bool,
	debug:           bool,
}

session_persist_destroy :: proc(s: ^Session_Persist) {
	delete(s.body_hashes)
	delete(s.proc_hashes)
	delete(s.buffer)
	s^ = {}
}

// session_persist_load reads and header-validates the entry for this program
// identity. The session payload itself is only read by session_persist_import.
session_persist_load :: proc(abs_src: string, compiler_fp: packages.Fingerprint, test_mode: bool, imports_fp: packages.Fingerprint, skel_hash: packages.Fingerprint, main_proc_count: int) -> Session_Persist {
	e: Session_Persist
	e.debug = session_persist_debug()
	slot := session_slot_key(compiler_fp, abs_src, test_mode)
	path := session_persist_path(slot)
	defer delete(path)
	buf, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		if e.debug { fmt.eprintfln("session persist: no entry at %s", path) }
		return e
	}
	if len(buf) < SESSION_PERSIST_HEADER {
		if e.debug { fmt.eprintln("session persist: header truncated") }
		delete(buf)
		return e
	}
	magic := SESSION_PERSIST_MAGIC
	for i in 0 ..< 8 {
		if buf[i] != magic[i] {
			if e.debug { fmt.eprintln("session persist: bad magic") }
			delete(buf)
			return e
		}
	}
	if u16(buf[8]) | u16(buf[9]) << 8 != SESSION_PERSIST_VERSION {
		if e.debug { fmt.eprintln("session persist: bad version") }
		delete(buf)
		return e
	}
	if read_u64_le(buf, 12) != slot.a || read_u64_le(buf, 20) != slot.b {
		if e.debug { fmt.eprintln("session persist: slot mismatch") }
		delete(buf)
		return e
	}
	payload_len := read_u64_le(buf, 28)
	if payload_len != u64(len(buf) - SESSION_PERSIST_HEADER) {
		if e.debug { fmt.eprintfln("session persist: payload length %d != %d", payload_len, len(buf) - SESSION_PERSIST_HEADER) }
		delete(buf)
		return e
	}
	if read_u64_le(buf, 36) != imports_fp.a || read_u64_le(buf, 44) != imports_fp.b {
		if e.debug { fmt.eprintln("session persist: import graph fingerprint mismatch") }
		delete(buf)
		return e
	}
	if read_u64_le(buf, 52) != skel_hash.a || read_u64_le(buf, 60) != skel_hash.b {
		if e.debug { fmt.eprintln("session persist: skeleton hash mismatch") }
		delete(buf)
		return e
	}
	e.types_fp = read_u64_le(buf, 68)
	e.main_proc_count = int(read_u32_le(buf, 76))
	e.proc_count = int(read_u32_le(buf, 80))
	e.global_count = int(read_u32_le(buf, 84))
	e.type_count = int(read_u32_le(buf, 88))
	e.raw_tt_fp = read_u64_le(buf, 92)
	if e.main_proc_count != main_proc_count {
		if e.debug { fmt.eprintfln("session persist: main proc count %d != %d", e.main_proc_count, main_proc_count) }
		delete(buf)
		return e
	}
	// Identity section: body hashes (parallel to the main procedures) then
	// one checked-content hash per program procedure.
	r := persist.reader_make(buf[SESSION_PERSIST_HEADER:])
	n_body := int(persist.get_u32(&r))
	n_procs := int(persist.get_u32(&r))
	if !r.ok || n_body != e.main_proc_count || n_procs != e.proc_count {
		delete(buf)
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
	if !r.ok {
		delete(buf)
		return e
	}
	e.reader = r
	e.buffer = buf
	e.valid = true
	return e
}

// session_persist_import restores the session from a loaded entry and validates
// it against the freshly loaded program: table fingerprint, table sizes and
// every procedure's checked-content hash. `memo` caches the hashes for the
// emission replay that follows.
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
	if !sema.session_import(session, &e.reader, sema.Session_Import_Env{file = file, diags = diags}) {
		if e.debug { fmt.eprintln("session persist: session import failed") }
		return false
	}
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
	// The type table must be exactly the stored one. Its export is
	// deterministic, so its fingerprint identifies it.
	tt_data, tt_err := types.export_table(&session.program.types, true)
	if tt_err != .None {
		if e.debug { fmt.eprintln("session persist: restored type table cannot be exported") }
		return false
	}
	tt_fp: u64 = 0xcbf29ce484222325
	for b in tt_data {
		tt_fp = (tt_fp ~ u64(b)) * 0x100000001b3
	}
	delete(tt_data)
	if tt_fp != e.types_fp {
		if e.debug { fmt.eprintln("session persist: type table fingerprint mismatch") }
		return false
	}
	// Every procedure's checked content must be exactly the stored one. The
	// memo keeps the hashes for the emission replay that follows (the stored
	// hashes are reused there, so nothing is hashed twice).
	memo^ = proc_hash_memo_init(&session.program)
	for &p, i in session.program.procs {
		h := proc_hash_memo_get(memo, &session.program, i)
		if h != e.proc_hashes[i] {
			if e.debug { fmt.eprintfln("session persist: procedure %d (%q) content hash mismatch", i, p.name) }
			proc_hash_memo_destroy(memo)
			return false
		}
	}
	return true
}

// normalized_table_fp fingerprints a table export through one fresh
// identity import into a scratch table: identity restore must reproduce the
// exported bytes exactly, which is what the resume-side re-export is
// compared against.
@(private)
normalized_table_fp :: proc(data: []u8) -> u64 {
	scratch: types.Table
	types.table_init(&scratch)
	defer types.table_destroy(&scratch)
	if err := types.import_table(&scratch, data, true, true); err != .None {
		return 0
	}
	norm, nerr := types.export_table(&scratch, true)
	if nerr != .None {
		return 0
	}
	defer delete(norm)
	fp: u64 = 0xcbf29ce484222325
	for b in norm {
		fp = (fp ~ u64(b)) * 0x100000001b3
	}
	return fp
}

// session_persist_read_prev reads the previous entry for a slot for
// dirty-only delta saves: its payload bytes, per-procedure hashes and
// type-table fingerprints. Any inconsistency returns ok=false and the
// caller writes a full entry instead.
@(private)
session_persist_read_prev :: proc(slot: packages.Fingerprint) -> (buf: []u8, payload: []u8, hashes: []x64.Proc_Hash, types_fp: u64, raw_tt_fp: u64, ok: bool) {
	path := session_persist_path(slot)
	defer delete(path)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil || len(data) < SESSION_PERSIST_HEADER {
		return nil, nil, nil, 0, 0, false
	}
	magic := SESSION_PERSIST_MAGIC
	for i in 0 ..< 8 {
		if data[i] != magic[i] {
			delete(data)
			return nil, nil, nil, 0, 0, false
		}
	}
	if u16(data[8]) | u16(data[9]) << 8 != SESSION_PERSIST_VERSION {
		delete(data)
		return nil, nil, nil, 0, 0, false
	}
	if read_u64_le(data, 12) != slot.a || read_u64_le(data, 20) != slot.b {
		delete(data)
		return nil, nil, nil, 0, 0, false
	}
	payload_len := int(read_u64_le(data, 28))
	if payload_len < 0 || SESSION_PERSIST_HEADER + payload_len != len(data) {
		delete(data)
		return nil, nil, nil, 0, 0, false
	}
	main_count := int(read_u32_le(data, 76))
	proc_count := int(read_u32_le(data, 80))
	if main_count < 0 || main_count > 1 << 24 || proc_count < 0 || proc_count > 1 << 24 {
		delete(data)
		return nil, nil, nil, 0, 0, false
	}
	ident_len := 8 + (main_count + proc_count) * 16
	if SESSION_PERSIST_HEADER + ident_len > len(data) {
		delete(data)
		return nil, nil, nil, 0, 0, false
	}
	r := persist.reader_make(data[SESSION_PERSIST_HEADER:])
	n_body := int(persist.get_u32(&r))
	n_procs := int(persist.get_u32(&r))
	if !r.ok || n_body != main_count || n_procs != proc_count {
		delete(data)
		return nil, nil, nil, 0, 0, false
	}
	for _ in 0 ..< n_body {
		persist.get_u64(&r)
		persist.get_u64(&r)
	}
	hashes = make([]x64.Proc_Hash, n_procs)
	for i in 0 ..< n_procs {
		hashes[i].a = persist.get_u64(&r)
		hashes[i].b = persist.get_u64(&r)
	}
	if !r.ok || r.off != ident_len {
		delete(hashes)
		delete(data)
		return nil, nil, nil, 0, 0, false
	}
	return data, data[SESSION_PERSIST_HEADER + ident_len:], hashes, read_u64_le(data, 68), read_u64_le(data, 92), true
}

// session_persist_save stores the current session for this program identity.
// The write is atomic (temp file + rename); a failure leaves the previous
// entry untouched.
session_persist_save :: proc(session: ^sema.Session, file: ^ast.File, counts: Main_Counts, body_hashes: []packages.Fingerprint, imports_fp: packages.Fingerprint, compiler_fp: packages.Fingerprint, skel_hash: packages.Fingerprint, test_mode: bool, abs_src: string, memo: ^Proc_Hash_Memo, preload_fp: packages.Fingerprint, preload_ok: bool) -> bool {
	if !session_persist_enabled() || session == nil || file == nil {
		return false
	}
	debug := session_persist_debug()
	// Without the pre-load fingerprint the entry could not be gated before
	// loading; refusing the save keeps the exists-implies-candidate
	// fallback for the next build from ever trusting a fingerprint-less
	// header (and never writes a v4 header with a zero preload field).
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
	slot := session_slot_key(compiler_fp, abs_src, test_mode)
	// Dirty-only delta: when a previous entry exists for this slot, copy
	// unchanged procedure records byte-for-byte from its payload. Change
	// detection is the same per-procedure content hash the entry itself is
	// validated with, so a copied record is exactly the record a full
	// export would write. Any doubt falls back to a full export.
	prev_buf, prev_payload, prev_hashes, prev_types_fp, prev_raw_tt, have_prev := session_persist_read_prev(slot)
	defer {
		delete(prev_hashes)
		delete(prev_buf)
	}
	changed: []bool
	prev_ranges: [][2]int
	if have_prev {
		changed = make([]bool, len(session.program.procs))
		for i in 0 ..< len(session.program.procs) {
			h := proc_hash_memo_get(memo, &session.program, i)
			if i >= len(prev_hashes) || h != prev_hashes[i] {
				changed[i] = true
			}
		}
	}
	defer delete(changed)
	use_delta := false
	if have_prev {
		ranges: [][2]int
		ranges_ok: bool
		ranges, ranges_ok = sema.session_prev_proc_ranges(prev_payload)
		if ranges_ok && len(ranges) == len(prev_hashes) {
			use_delta = true
			prev_ranges = ranges
		} else {
			delete(ranges)
		}
		if debug {
			fmt.eprintfln("session persist save: prev proc hashes %d, ranges ok %v (%d), delta %v", len(prev_hashes), ranges_ok, len(prev_ranges), use_delta)
		}
	}
	defer delete(prev_ranges)
	payload := persist.writer_make()
	defer persist.writer_destroy(&payload)
	tt_data: []u8
	export_ok := false
	if use_delta {
		export_ok = sema.session_export_delta(session, &payload, &tt_data, prev_payload, prev_ranges, changed)
	}
	if !export_ok {
		export_ok = sema.session_export(session, &payload, &tt_data)
	}
	if !export_ok {
		if debug { fmt.eprintln("session persist: export refused") }
		return false
	}
	defer delete(tt_data)
	// The table is validated through a normalized fingerprint: importing the
	// export identity-style into a fresh table is the same operation the
	// resume performs, so both sides see identical bytes. When the raw
	// table bytes are unchanged from the previous entry, its normalized
	// fingerprint is reused as-is.
	raw_tt_fp: u64 = 0xcbf29ce484222325
	for b in tt_data {
		raw_tt_fp = (raw_tt_fp ~ u64(b)) * 0x100000001b3
	}
	// The normalized fingerprint is a pure function of the raw table bytes:
	// when they are unchanged from the previous entry, its stored value is
	// reused and the (import + re-export) normalization is skipped.
	table_fp: u64
	if have_prev && raw_tt_fp == prev_raw_tt {
		table_fp = prev_types_fp
	} else {
		table_fp = normalized_table_fp(tt_data)
	}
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
