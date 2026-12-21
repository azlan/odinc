// Comment-insensitive identity of the imported package graph for the
// persistent checker session.
//
// The session entry used to be keyed by the imported graph's *content*
// fingerprint, so any text edit - a comment included - made a candidate entry
// unreachable and forced a full re-check. The code identity here is the token
// stream of every imported file (code_identity.odin): two texts with the same
// identity differ at most in comments and whitespace, which never change the
// parsed AST, so a session saved for one is valid for the other. Any real edit
// changes it and the entry is rejected (conservatively: the session machinery
// does not re-check edited imported procedures).
//
// One record per loaded package, in load order. A record is matched by exact
// content first (no file is read); only a package whose content changed has
// its files read and tokenized again.

package driver

import "core:os"
import "core:slice"
import "core:strings"
import "../packages"

// Session_Pkg_Record is one package's stored identity. path aliases the
// session entry buffer (Session_Persist) and only lives as long as it does.
Session_Pkg_Record :: struct {
	path:    string,
	content: packages.Fingerprint,
	code:    packages.Fingerprint,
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

// session_pkg_code_fp is the code identity of one package: every .odin file,
// sorted, path included. `exclude` is a full path skipped from the package
// (the entry file, whose content is covered by the skeleton hash).
// ok=false on an unreadable file or a lexer error: the caller stores a
// never-matching value rather than trusting a partial hash.
@(private)
session_pkg_code_fp :: proc(pkg_path, exclude: string) -> (fp: packages.Fingerprint, ok: bool) {
	files, listed := session_pkg_files(pkg_path)
	defer {
		for f in files {
			delete(f)
		}
		delete(files)
	}
	if !listed {
		return {}, false
	}
	fp = packages.fingerprint_new()
	for f in files {
		if exclude != "" && f == exclude {
			continue
		}
		file_fp, file_ok := code_identity_file(f)
		if !file_ok {
			return {}, false
		}
		packages.fingerprint_add_string(&fp, f)
		packages.fingerprint_add_u64(&fp, file_fp.a)
		packages.fingerprint_add_u64(&fp, file_fp.b)
	}
	return fp, true
}

// session_graph_records_match reports whether every stored package record
// still describes the loaded graph: same packages in the same order, and for
// each either identical content or identical code identity.
@(private)
session_graph_records_match :: proc(records: []Session_Pkg_Record, loaded: ^packages.Loaded, exclude: string) -> (matched: bool, checked: int) {
	if loaded == nil || len(records) != len(loaded.packages) {
		return false, checked
	}
	for rec, i in records {
		lp := &loaded.packages[i]
		if lp.path != rec.path {
			return false, checked
		}
		if lp.fp == rec.content {
			continue
		}
		// Content changed: it may still be comment/whitespace only. This is
		// the only case that reads and tokenizes files.
		code, ok := session_pkg_code_fp(lp.path, exclude)
		checked += 1
		if !ok || code != rec.code {
			return false, checked
		}
	}
	return true, checked
}
