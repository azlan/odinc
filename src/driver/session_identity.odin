// Comment-insensitive identity of the imported package graph for the
// persistent checker session.
//
// A session entry used to be keyed by the imported graph's *content*
// fingerprint, so any text edit - a comment included - made a candidate entry
// unreachable and forced a full re-check. The code identity here is the token
// stream of every imported file (code_identity.odin): two texts with the same
// identity differ at most in comments and whitespace, which never change the
// parsed AST, so a session saved for one is valid for the other.
//
// A body edit is the next step: the declaration identity is the token stream
// outside procedure bodies, and the body identity is the token stream inside
// each body, one hash per procedure. A file whose code identity changed but
// whose declaration identity did not was edited only inside procedure bodies
// (nested declarations included: they live inside the enclosing body, and the
// procedure-level guards of the re-check catch them). Its entry is accepted,
// the procedures whose body identity changed are re-checked from the new text
// through the session's own edit path (recheck_session_procs). Any other
// change - a declaration, a constant, an import, a signature, an added or
// removed file - changes the declaration identity and still rejects the entry.
//
// One record per loaded package, one file record per source file, in load
// order. A package is matched by exact content first (no file is read); only a
// package whose content changed has its files read and tokenized again.

package driver

import "core:fmt"
import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "../ast"
import "../diag"
import "../lexer2"
import "../packages"
import src "../source"

// Session_File_Record is one source file's stored identity:
//   content - hash of the file bytes (any edit changes it),
//   code    - its token stream with comments and whitespace dropped,
//   decl    - its token stream outside the procedure bodies,
//   body    - the token stream inside each procedure body, one entry per
//             procedure of the file in flattened-AST order.
// path aliases the session entry buffer (Session_Persist) and only lives as
// long as it does.
Session_File_Record :: struct {
	path:    string,
	content: packages.Fingerprint,
	code:    packages.Fingerprint,
	decl:    packages.Fingerprint,
	body:    []packages.Fingerprint,
}

// Session_Pkg_Record is one package's stored identity. path and the file
// records' paths alias the session entry buffer.
Session_Pkg_Record :: struct {
	path:    string,
	content: packages.Fingerprint,
	files:   []Session_File_Record,
}

// session_pkg_files lists a package's .odin files as sorted full paths.
// pkg_path is a directory, or a single .odin file. Save and load run the same
// function, so the identity is self-consistent; a directory that cannot be
// read yields ok=false and the entry is conservatively rejected.
@(private)
session_pkg_files :: proc(pkg_path: string) -> (files: [dynamic]string, ok: bool) {
	if strings.has_suffix(pkg_path, ".odin") {
		append(&files, strings.clone(pkg_path, context.allocator))
		return files, true
	}
	fis, err := os.read_all_directory_by_path(pkg_path, context.allocator)
	if err != nil {
		return files, false
	}
	defer os.file_info_slice_delete(fis, context.allocator)
	for fi in fis {
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".odin") {
			continue
		}
		append(&files, strings.clone(fi.fullpath, context.allocator))
	}
	slice.sort(files[:])
	return files, true
}

// Session_File_Ranges is one source file's procedure body ranges in the
// flattened AST.
Session_File_Ranges :: struct {
	// One range per procedure of the file, in flattened-AST order; an empty
	// range for a procedure without a body keeps the list aligned with the
	// file's procedure group.
	procs: [][2]int,
	// True when a procedure body contains another (a nested procedure): the
	// token walk then attributes the nested tokens to the enclosing body, so
	// a nested edit could not be told from its parent's. The session resume
	// refuses such a file rather than re-check the wrong procedure.
	has_nested: bool,
}

// Session_Body_Ranges maps a source file path to its procedure body ranges.
// Owned by the caller (session_body_ranges_destroy).
Session_Body_Ranges :: struct {
	by_path: map[string]Session_File_Ranges,
}

session_body_ranges_destroy :: proc(r: ^Session_Body_Ranges) {
	for _, v in r.by_path {
		delete(v.procs)
	}
	delete(r.by_path)
	r^ = {}
}

// session_body_ranges collects, for every imported source file, the byte
// ranges of its procedure bodies in the flattened AST `file`. Flattened
// procedures are grouped by source id (main file 1, imported files 2.. in
// merge order), exactly like incremental_capture_dep_files assumes. false
// means the AST cannot be attributed to files; the caller must then treat the
// identities as unknown (a masked identity degenerates to the code identity,
// which can only reject, never wrongly accept).
session_body_ranges :: proc(file: ^ast.File, loaded: ^packages.Loaded) -> (r: Session_Body_Ranges, ok: bool) {
	if file == nil || loaded == nil {
		return r, false
	}
	included := make([dynamic]string, 0, 64)
	defer delete(included)
	for i in 0 ..< len(loaded.packages) {
		lp := &loaded.packages[i]
		for j in 0 ..< len(lp.files) {
			if j >= len(lp.file_included) {
				return r, false
			}
			if lp.file_included[j] {
				append(&included, lp.files[j])
			}
		}
	}
	counts := make([]int, len(included))
	defer delete(counts)
	prev_sid := u32(0)
	for &p in file.procs {
		sid := p.source_id
		if sid == 0 {
			// Synthetic or unknown: not part of a file.
			continue
		}
		if sid < prev_sid || (sid > 1 && int(sid) - 2 >= len(included)) {
			return r, false
		}
		prev_sid = sid
		if sid == 1 {
			continue
		}
		counts[int(sid) - 2] += 1
	}
	r.by_path = make(map[string]Session_File_Ranges, len(included))
	next := make([]int, len(included))
	defer delete(next)
	for k in 0 ..< len(included) {
		if counts[k] > 0 {
			r.by_path[included[k]] = Session_File_Ranges{procs = make([][2]int, counts[k])}
		}
	}
	for &p in file.procs {
		sid := p.source_id
		if sid == 0 || sid == 1 {
			continue
		}
		k := int(sid) - 2
		if len(p.body) > 0 {
			bpos := p.body[0].pos
			if bpos <= p.pos || bpos >= p.end_pos {
				return r, false
			}
			r.by_path[included[k]].procs[next[k]] = [2]int{bpos, p.end_pos}
		}
		next[k] += 1
	}
	// Procedures are in source order, so a range that starts before the
	// previous one ended is nested inside it (a procedure declared in a body).
	for k in 0 ..< len(included) {
		if counts[k] == 0 {
			continue
		}
		fr := r.by_path[included[k]]
		max_end := 0
		for rg in fr.procs {
			if rg[0] == rg[1] {
				continue
			}
			if rg[0] < max_end {
				fr.has_nested = true
			}
			if rg[1] > max_end {
				max_end = rg[1]
			}
		}
		r.by_path[included[k]] = fr
	}
	return r, true
}

// session_file_identity reads one source text and computes its content, code,
// declaration and per-procedure body identity in one tokenization.
@(private)
session_file_identity :: proc(path, text: string, fr: Session_File_Ranges) -> (rec: Session_File_Record, ok: bool) {
	// The path is listed by the caller and freed when its listing goes
	// away; the record outlives it (a parallel save writes the record
	// after the worker returns), so it owns a copy.
	rec.path = strings.clone(path, context.allocator)
	cfp := packages.fingerprint_new()
	packages.fingerprint_add_bytes(&cfp, transmute([]u8)text)
	rec.content = cfp
	file_src: src.File
	src.file_init(&file_src, path, text)
	defer src.file_destroy(&file_src)
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lexer2.lex_all(&file_src, &diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return rec, false
	}
	codep := packages.fingerprint_new()
	packages.code_identity_tokens(&codep, tokens)
	rec.code = codep
	// Declaration identity (the tokens outside every body) and per-procedure
	// body identity in one pass: the body ranges are disjoint and in source
	// order, so a token belongs to at most one of them.
	for rg in fr.procs {
		if rg[1] > len(text) || rg[0] < 0 || rg[0] > rg[1] {
			return rec, false
		}
	}
	rec.body = make([]packages.Fingerprint, len(fr.procs))
	for i in 0 ..< len(fr.procs) {
		rec.body[i] = packages.fingerprint_new()
	}
	declp := packages.fingerprint_new()
	cur := 0
	for t in tokens {
		for cur < len(fr.procs) {
			r := fr.procs[cur]
			if r[0] == r[1] || r[1] <= int(t.pos) {
				cur += 1
				continue
			}
			break
		}
		if cur < len(fr.procs) && int(t.pos) < fr.procs[cur][1] && int(t.end) > fr.procs[cur][0] {
			decl_fold(&rec.body[cur], t)
		} else {
			decl_fold(&declp, t)
		}
	}
	rec.decl = declp
	return rec, true
}

// decl_fold mixes one token into fp: kind and text, comments and the EOF
// marker dropped (a comment can never change the parsed AST).
@(private)
decl_fold :: proc(fp: ^packages.Fingerprint, t: lexer2.Token) {
	if t.kind == .Token_Comment || t.kind == .Token_EOF {
		return
	}
	kind: [1]u8
	kind[0] = u8(t.kind)
	packages.fingerprint_add_bytes(fp, kind[:])
	packages.fingerprint_add_string(fp, t.text)
}

// session_pkg_identity builds one package's current identity record: the
// loader's content fingerprint plus one file record per .odin file (sorted,
// `exclude` skipped). ok=false on an unreadable file, a lexer error or an AST
// mismatch; the caller stores a never-matching record instead of trusting a
// partial identity.
@(private)
session_pkg_identity :: proc(lp: ^packages.Loaded_Package, exclude: string, ranges: ^Session_Body_Ranges) -> (rec: Session_Pkg_Record, ok: bool) {
	rec.path = lp.path
	rec.content = lp.fp
	files, listed := session_pkg_files(lp.path)
	defer {
		for f in files {
			delete(f)
		}
		delete(files)
	}
	if !listed {
		return rec, false
	}
	dyn := make([dynamic]Session_File_Record, 0, len(files))
	for f in files {
		if exclude != "" && f == exclude {
			continue
		}
		data, err := os.read_entire_file(f, context.allocator)
		if err != nil {
			session_file_records_destroy(dyn[:])
			delete(dyn)
			return rec, false
		}
		fr: Session_File_Ranges
		if ranges != nil {
			fr = ranges.by_path[f]
		}
		file_rec, file_ok := session_file_identity(f, string(data), fr)
		delete(data)
		if !file_ok {
			delete(file_rec.path, context.allocator)
			session_file_records_destroy(dyn[:])
			delete(dyn)
			return rec, false
		}
		append(&dyn, file_rec)
	}
	rec.files = dyn[:]
	return rec, true
}

// Pkg_Match_Status classifies one stored package record against the current
// graph.
Pkg_Match_Status :: enum {
	// Nothing changed (content equal) or only comments/whitespace (code
	// equal): the stored session is valid as-is.
	Match,
	// Some file changed only inside procedure bodies: the entry may be
	// resumed if those procedures are re-checked from the new text. One
	// Session_Dirty_File per edited file is appended to the dirty list.
	Dirty,
	// A declaration or the file set changed: the entry is discarded.
	Reject,
}

// session_file_changed_procs compares one file's stored per-procedure body
// hashes with the current ones. false means the procedure lists do not align
// (a procedure was added or removed inside a body) and the entry must be
// rejected rather than trusted.
@(private)
session_file_changed_procs :: proc(stored, current: []packages.Fingerprint) -> (changed: []bool, ok: bool) {
	if len(stored) != len(current) {
		return nil, false
	}
	changed = make([]bool, len(current))
	for cur, i in current {
		if cur != stored[i] {
			changed[i] = true
		}
	}
	return changed, true
}

// Session_Dirty_File is one file accepted for a body-only edit: the file path
// and, per procedure of its group, whether the procedure's body changed.
Session_Dirty_File :: struct {
	path:    string,
	changed: []bool,
}

@(private)
session_pkg_record_match :: proc(rec: ^Session_Pkg_Record, cur: ^Session_Pkg_Record, ranges: ^Session_Body_Ranges, dirty: ^[dynamic]Session_Dirty_File) -> Pkg_Match_Status {
	if len(cur.files) != len(rec.files) {
		return .Reject
	}
	status := Pkg_Match_Status.Match
	for cf, k in cur.files {
		sf := rec.files[k]
		if cf.path != sf.path {
			return .Reject
		}
		if cf.content == sf.content {
			continue
		}
		if cf.code == sf.code {
			// Comment/whitespace edit: the parsed AST cannot differ.
			continue
		}
		if cf.decl != sf.decl {
			// A declaration, a signature, a constant, an import or the
			// file set changed.
			return .Reject
		}
		if ranges != nil && ranges.by_path[cf.path].has_nested {
			// A nested procedure's tokens are attributed to its enclosing
			// body, so a nested edit could not be told from its parent's:
			// re-checking the wrong procedure is not allowed, the full
			// check is always correct.
			if session_persist_debug() {
				fmt.eprintfln("session persist: %q declares nested procedures, body edit not attributable", cf.path)
			}
			return .Reject
		}
		changed, align_ok := session_file_changed_procs(sf.body, cf.body)
		if !align_ok {
			if session_persist_debug() {
				fmt.eprintfln("session persist: %q procedure list changed (%d stored, %d current)", cf.path, len(sf.body), len(cf.body))
			}
			return .Reject
		}
		append(dirty, Session_Dirty_File{path = strings.clone(cf.path, context.allocator), changed = changed})
		status = .Dirty
	}
	return status
}

@(private)
session_file_records_destroy :: proc(recs: []Session_File_Record) {
	for &fr in recs {
		delete(fr.path, context.allocator)
	}
}

// session_pkg_record_owned_destroy frees a record built by
// session_pkg_identity (as opposed to one read from an entry buffer, whose
// strings alias the mapping). `alloc` must be the allocator the record was
// built with.
session_pkg_record_owned_destroy :: proc(rec: ^Session_Pkg_Record, alloc: runtime.Allocator = context.allocator) {
	for &fr in rec.files {
		delete(fr.path, alloc)
	}
	delete(rec.files, alloc)
	rec.files = nil
}

// session_graph_records_match reports whether every stored package record
// still describes the loaded graph: same packages in the same order, and for
// each either identical content, identical code identity (comment edit) or
// identical declaration identity of every changed file (body edit), whose
// per-procedure changed flags are appended to the returned dirty list
// (allocated with context.allocator, owned by the caller).
@(private)
session_graph_records_match :: proc(records: []Session_Pkg_Record, loaded: ^packages.Loaded, exclude: string, file: ^ast.File) -> (matched: bool, checked: int, dirty: []Session_Dirty_File) {
	if loaded == nil || len(records) != len(loaded.packages) {
		if session_persist_debug() {
			fmt.eprintfln("session persist: %d package record(s) for %d loaded package(s)", len(records), loaded == nil ? -1 : len(loaded.packages))
		}
		return false, checked, nil
	}
	ranges: Session_Body_Ranges
	ranges_ready := false
	defer if ranges_ready { session_body_ranges_destroy(&ranges) }
	dirty_dyn: [dynamic]Session_Dirty_File
	for &rec, i in records {
		lp := &loaded.packages[i]
		if lp.path != rec.path {
			if session_persist_debug() {
				fmt.eprintfln("session persist: package %d is %q, recorded %q", i, lp.path, rec.path)
			}
			return false, checked, nil
		}
		if lp.fp == rec.content {
			continue
		}
		if !ranges_ready {
			ranges, _ = session_body_ranges(file, loaded)
			ranges_ready = true
		}
		cur, cur_ok := session_pkg_identity(lp, exclude, &ranges)
		checked += 1
		if !cur_ok {
			return false, checked, nil
		}
		status := session_pkg_record_match(&rec, &cur, ranges_ready ? &ranges : nil, &dirty_dyn)
		session_pkg_record_owned_destroy(&cur)
		if status == .Reject {
			return false, checked, nil
		}
	}
	return true, checked, dirty_dyn[:]
}
