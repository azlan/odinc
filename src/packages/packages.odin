package packages

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "../ast"
import "../diag"
import "../lexer2"
import "../parser2"
import arena "../arena"
import "../sandbox"
import "../source"

foreign import libc "system:c"
foreign libc {
	pthread_create :: proc(thread: ^u64, attr: rawptr, start_routine: proc "c" (rawptr) -> rawptr, arg: rawptr) -> i32 ---
	pthread_join   :: proc(thread: u64, retval: rawptr) -> i32 ---
	memchr         :: proc(ptr: rawptr, value: i32, count: int) -> rawptr ---
	opendir        :: proc(name: cstring) -> rawptr ---
	readdir        :: proc(dir: rawptr) -> rawptr ---
	closedir       :: proc(dir: rawptr) -> i32 ---
	@(link_name="open64")
	lc_open        :: proc(name: cstring, flags: i32, mode: i32) -> i32 ---
	@(link_name="__read")
	lc_read        :: proc(fd: i32, buf: rawptr, count: u64) -> i64 ---
	@(link_name="__close")
	lc_close       :: proc(fd: i32) -> i32 ---
	@(link_name="lseek64")
	lc_lseek       :: proc(fd: i32, offset: i64, whence: i32) -> i64 ---
	pthread_mutex_init    :: proc(m: rawptr, attr: rawptr) -> i32 ---
	pthread_mutex_destroy :: proc(m: rawptr) -> i32 ---
	pthread_mutex_lock    :: proc(m: rawptr) -> i32 ---
	pthread_mutex_unlock  :: proc(m: rawptr) -> i32 ---
	pthread_cond_init      :: proc(c: rawptr, attr: rawptr) -> i32 ---
	pthread_cond_destroy   :: proc(c: rawptr) -> i32 ---
	pthread_cond_wait      :: proc(c: rawptr, m: rawptr) -> i32 ---
	pthread_cond_broadcast :: proc(c: rawptr) -> i32 ---
}

// append_fast is append() without the runtime call on the common path (see
// parser.append_fast).
@(private)
append_fast :: #force_inline proc(arr: ^[dynamic]$T, v: T) #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(arr)
	if raw.len < raw.cap {
		data := transmute([^]T)raw.data
		data[raw.len] = v
		raw.len += 1
	} else {
		append(arr, v)
	}
}

Dirent :: struct {
	d_ino:    u64,
	d_off:    i64,
	d_reclen: u16,
	d_type:   u8,
	d_name:   [256]u8,
}

Scanned_Import :: struct {
	path:  string,
	alias: string,
	pos:   int,
}

Pending_File :: struct {
	loc:        ^File_Loc,
	included:   bool,
	imports:    [dynamic]Scanned_Import,
	scan_names:       [dynamic]string,
	scan_type_names:  [dynamic]string,
	scan_value_names: [dynamic]string,
	// line_starts is the table the prep-phase scan collected from the text;
	// parse_pending_file moves it into its source.File so lowering does not
	// rebuild it.
	line_starts:      [dynamic]int,
	task_index: int,
	parsed:     ^ast.File,
	lex_ok:     bool,
	parse_ok:   bool,
	diags:      diag.List,
	// code_id is the comment-insensitive identity of this file's token
	// stream, mixed while the file is lexed for parsing (the persistent
	// caches' manifest needs exactly this hash; re-lexing every file to
	// produce it was a full second pass over the program). code_id_ok is
	// false when the file was never lexed (excluded by a build tag, or a
	// lexer error), and the manifest falls back to tokenizing it itself.
	code_id:    Fingerprint,
	code_id_ok: bool,
}

Pending_Task :: struct {
	pkg_index:  int,
	file_index: int,
}

Parse_Pool :: struct {
	mutex_storage: [5]u64,
	cond_storage:  [6]u64,
	jobs:          [dynamic]Pending_Task,
	packages:      []Package,
	next_job:      int,
	done:          bool,
	abort:         bool,
	// Read+scan barrier queue for prepare_package_files: workers drain
	// prep_jobs ahead of parse jobs while the discovering thread waits
	// for prep_done to reach len(prep_jobs), then clears the queue.
	prep_jobs:     [dynamic]Prep_Task,
	prep_next:     int,
	prep_done:     int,
	// want_code_id asks the parse workers to compute each file's
	// comment-insensitive token identity. Only the persistent caches consume
	// it (through Manifest_Paths), so it stays off when no manifest is
	// requested - the hashing is per-token work over the whole program.
	want_code_id:  bool,
}

@(private)
Prep_Task :: struct {
	file_path: string,
	res:       ^Prep_Result,
}

Fingerprint :: struct {
	a: u64,
	b: u64,
}

fingerprint_new :: proc() -> Fingerprint {
	return Fingerprint{a = 0x243f6a8885a308d3, b = 0x13198a2e03707344}
}

@(private)
mix64 :: #force_inline proc(x: u64) -> u64 {
	y := x
	y ~= y >> 30
	y *= 0xbf58476d1ce4e5b9
	y ~= y >> 27
	y *= 0x94d049bb133111eb
	y ~= y >> 31
	return y
}

fingerprint_add_bytes :: proc(fp: ^Fingerprint, data: []u8) {
	n := len(data)
	fp.a = mix64(fp.a ~ u64(n))
	fp.b = mix64(fp.b + u64(n) * 0x9e3779b97f4a7c15)
	h1 := fp.a
	h2 := fp.b
	i := 0
	ptr := uintptr(raw_data(data))
	for i + 8 <= n {
		w := (cast(^u64)(rawptr(ptr + uintptr(i))))^
		// Two independent multiply+xor chains: no rotation keeps the
		// per-word instruction count at five, and mix64 below restores the
		// avalanche the rotations used to provide.
		h1 = (h1 ~ w) * 0x9E3779B185EBCA87
		h2 = (h2 + w) * 0xC2B2AE3D27D4EB4F
		i += 8
	}
	if i < n {
		tail := u64(0)
		shift := uint(0)
		for i < n {
			tail |= u64(data[i]) << shift
			shift += 8
			i += 1
		}
		h1 = (h1 ~ tail) * 0x9E3779B185EBCA87
		h2 = (h2 + tail) * 0xC2B2AE3D27D4EB4F
	}
	fp.a = mix64(h1 ~ u64(n))
	fp.b = mix64(h2 + u64(n) * 0x85ebca6b)
}

fingerprint_add_string :: proc(fp: ^Fingerprint, s: string) {
	fingerprint_add_bytes(fp, transmute([]u8)s)
}

// code_identity_tokens mixes a token stream into fp: kind and text of every
// token except comments and the EOF marker. It is the comment-insensitive
// source identity the persistent caches key on (two texts with the same
// identity parse to the same AST), computed here while a file is lexed
// anyway instead of in a second tokenization pass.
code_identity_tokens :: proc(fp: ^Fingerprint, tokens: []lexer2.Token) {
	for t in tokens {
		if t.kind == .Token_Comment || t.kind == .Token_EOF {
			continue
		}
		kind: [1]u8
		kind[0] = u8(t.kind)
		fingerprint_add_bytes(fp, kind[:])
		fingerprint_add_string(fp, t.text)
	}
}

// fingerprint_add_bytes_both updates two fingerprints with the same byte
// sequence in a single pass over the data. The result is identical to
// calling fingerprint_add_bytes on each in turn (same per-call mix points);
// the two chains share one load of every word instead of two passes over
// the file bytes. The two fingerprints must not alias.
fingerprint_add_bytes_both :: proc(fpx: ^Fingerprint, fpy: ^Fingerprint, data: []u8) #no_bounds_check {
	n := len(data)
	ax := mix64(fpx.a ~ u64(n))
	bx := mix64(fpx.b + u64(n) * 0x9e3779b97f4a7c15)
	ay := mix64(fpy.a ~ u64(n))
	by := mix64(fpy.b + u64(n) * 0x9e3779b97f4a7c15)
	h1x, h2x := ax, bx
	h1y, h2y := ay, by
	i := 0
	ptr := uintptr(raw_data(data))
	for i + 8 <= n {
		w := (cast(^u64)(rawptr(ptr + uintptr(i))))^
		h1x = (h1x ~ w) * 0x9E3779B185EBCA87
		h2x = (h2x + w) * 0xC2B2AE3D27D4EB4F
		h1y = (h1y ~ w) * 0x9E3779B185EBCA87
		h2y = (h2y + w) * 0xC2B2AE3D27D4EB4F
		i += 8
	}
	if i < n {
		tail := u64(0)
		shift := uint(0)
		for i < n {
			tail |= u64(data[i]) << shift
			shift += 8
			i += 1
		}
		h1x = (h1x ~ tail) * 0x9E3779B185EBCA87
		h2x = (h2x + tail) * 0xC2B2AE3D27D4EB4F
		h1y = (h1y ~ tail) * 0x9E3779B185EBCA87
		h2y = (h2y + tail) * 0xC2B2AE3D27D4EB4F
	}
	fpx.a = mix64(h1x ~ u64(n))
	fpx.b = mix64(h2x + u64(n) * 0x85ebca6b)
	fpy.a = mix64(h1y ~ u64(n))
	fpy.b = mix64(h2y + u64(n) * 0x85ebca6b)
}

fingerprint_add_u64 :: proc(fp: ^Fingerprint, v: u64) {
	buf: [8]u8
	for i in 0 ..< 8 {
		buf[i] = u8(v >> uint(i * 8))
	}
	fingerprint_add_bytes(fp, buf[:])
}

combine_fingerprints :: proc(seed, imports: Fingerprint) -> Fingerprint {
	fp := seed
	fingerprint_add_u64(&fp, imports.a)
	fingerprint_add_u64(&fp, imports.b)
	return fp
}

Precheck_Proc :: #type proc(user_data: rawptr, fp: Fingerprint) -> bool

Fingerprint_Precheck :: struct {
	callback:  Precheck_Proc,
	user_data: rawptr,
}

Manifest_Paths :: struct {
	files:  [dynamic]string,
	dirs:   [dynamic]string,
	// Paths whose bytes are baked into the image but are not source (#load
	// targets): the image cache validates them by stat only.
	strict: [dynamic]string,
	// Comment-insensitive code identity per source file, filled by the
	// loader from the token streams it already produced. A file missing here
	// (the entry package's files, or one the loader never lexed) is tokenized
	// by the manifest writer itself.
	code_ids: map[string]Fingerprint,
}

// Prune_Dep is one direct import of a pruned package: the alias as written in
// its source and the resolved package path/dir it points at.
Prune_Dep :: struct {
	alias: string,
	path:  string,
	dir:   string,
}

// Prune_Symbol is one entry of a package's symbol table (original top-level
// name, or a scoped "name\x01file" key, to its flattened name).
Prune_Symbol :: struct {
	key:     string,
	mangled: string,
}

@(private)
Prune_Dep_Pair :: struct {
	target: int,
	alias:  string,
}

// Prune_Package is the metadata a validated interface manifest supplies in
// place of reading and parsing a package's files.
Prune_Package :: struct {
	name:          string,
	fp:            Fingerprint,
	needs_runtime: bool,
	deps:          []Prune_Dep,
	symbols:       []Prune_Symbol,
}

// Package_Pruner lets the driver skip read/scan/parse for a package whose
// interface is valid. try_prune is called during discovery with the resolved
// package path and its candidate .odin files; returning false keeps the normal
// path. Returned strings are owned by user_data and must stay valid until
// load_program returns.
Package_Pruner :: struct {
	user_data: rawptr,
	try_prune: proc(user_data: rawptr, index: int, path: string, files: []string) -> (Prune_Package, bool),
}

Loaded :: struct {
	// Owned source byte buffers for imported files (the main text is borrowed).
	texts: [dynamic][]u8,
	// Fingerprint of the imported file graph only (excluding seed/main text).
	imports_fp: Fingerprint,
	// Like imports_fp but over the graph's *layout* only: every imported file's
	// path and included flag, never its contents. Editing a file keeps it;
	// adding, removing or renaming one (or changing a build tag) changes it.
	// Persistent caches that re-validate what they replay use it as a bucket
	// key so a text edit does not lose the entry.
	structure_fp: Fingerprint,
	// Per-package identity for the package interface store: resolved path,
	// content fingerprint and direct imports (indices into this list), in
	// discovery order (index 0 is the main package).
	packages: [dynamic]Loaded_Package,
}

Loaded_Package :: struct {
	// Owned copy of the resolved package path.
	path: string,
	fp:   Fingerprint,
	deps: [dynamic]int,
	// True when this package's AST was not parsed (its interface covers it).
	skipped: bool,
	// Everything the interface manifest needs to re-establish this package in
	// a later process without reading its files: package name, candidate file
	// list, symbol table and direct imports with their aliases.
	name:          string,
	files:         [dynamic]string,
	// Parallel to files: whether the file passed the build-tag/include scan
	// (the flag the imports fingerprint folds).
	file_included: [dynamic]bool,
	symbols:       [dynamic]Prune_Symbol,
	dep_info:      [dynamic]Prune_Dep,
	needs_runtime: bool,
}

destroy_loaded_packages :: proc(l: ^Loaded) {
	for &p in l.packages {
		delete(p.path)
		delete(p.deps)
		delete(p.name)
		for f in p.files { delete(f) }
		delete(p.files)
		delete(p.file_included)
		for s in p.symbols { delete(s.key); delete(s.mangled) }
		delete(p.symbols)
		for d in p.dep_info { delete(d.alias); delete(d.path); delete(d.dir) }
		delete(p.dep_info)
	}
	delete(l.packages)
	l.packages = nil
}

Rewrite_Package :: struct {
	symbols:         map[string]string,
	// Package-private declarations: visible inside the package, never
	// through an import.
	private_symbols: map[string]string,
	scoped_names:    map[string]bool,
	is_empty:        bool,
	// Retained from the load so the daemon can re-parse and re-rewrite a
	// single file of this package after a dependency edit: the resolved
	// package path (nested-declaration seed), the package-wide import
	// aliases and the per-file alias tables, and the name sets the package's
	// files were lowered with. Owned by the context (moved from the load).
	path:            string,
	aliases:         map[string]int,
	file_aliases:    []map[string]int,
	defined_names:   map[string]bool,
	type_names:      map[string]bool,
	value_names:     map[string]bool,
}

Rewriting_Context :: struct {
	aliases:  map[string]int,
	packages: []Rewrite_Package,
}


Package_State :: enum {
	InProgress,
	Done,
	Failed,
}

@(private)
Package :: struct {
	// Dedupe/cycle-detection key: resolved directory for directory packages,
	// resolved file path for single-file imports.
	path:    string,
	// Directory used as the base for resolving relative imports.
	dir:     string,
	files:   [dynamic]^ast.File,
	state:   Package_State,
	prefix:  string,
	aliases: map[string]int,
	file_aliases: []map[string]int,
	// Original top-level name -> name in the flattened program.
	symbols: map[string]string,
	// Package-private declarations (`#+private`, `#+private package`,
	// `@(private)`): reachable from the package's own files but not through
	// an import. Kept out of `symbols` so cross-package lookups cannot see
	// them; file-private names instead live in `symbols` under a per-file key.
	private_symbols: map[string]string,
	scoped_names: map[string]bool,
	// Deferred parsing data for imported packages.
	pending:           [dynamic]Pending_File,
	defined_names:     map[string]bool,
	type_names:        map[string]bool,
	value_names:       map[string]bool,
	import_parent_loc: ^File_Loc,
	import_parent_pos: int,
	// Content fingerprint of this package's files (path + included flag +
	// bytes), accumulated while they are read.
	fp: Fingerprint,
	is_stdlib: bool,
	// The AST of this package is not parsed (its interface covers it).
	skip_parse: bool,
	// Candidate .odin files of a pruned package (owned; see prune_files).
	prune_files: [dynamic]string,
	// Package name of a pruned package (owned).
	name: string,
	// This package's source mentions "map[", so the runtime is needed.
	needs_runtime: bool,
}

@(private)
Resolved_Target :: struct {
	key:   string,
	dir:   string,
	files: [dynamic]string,
}

// Retained location information for an imported source file. path and
// line_starts are owned; text is borrowed from Loaded.texts for the duration
// of load_program.
@(private)
File_Loc :: struct {
	path:        string,
	text:        string,
	line_starts: [dynamic]int,
}

@(private)
Type_Seen :: struct {
	slots: []^ast.Type_Expr,
	count: int,
}

@(private)
type_seen_insert_no_grow :: proc(s: ^Type_Seen, p: ^ast.Type_Expr) #no_bounds_check {
	mask := len(s.slots) - 1
	i := int((u64(uintptr(p) >> 4) * 0x9E3779B97F4A7C15) >> 32) & mask
	for {
		q := s.slots[i]
		if q == p {
			return
		}
		if q == nil {
			s.slots[i] = p
			s.count += 1
			return
		}
		i = (i + 1) & mask
	}
}

@(private)
type_seen_grow :: proc(s: ^Type_Seen, min_cap: int) {
	cap := 16
	for cap < min_cap * 2 {
		cap *= 2
	}
	old := s.slots
	s.slots = make([]^ast.Type_Expr, cap)
	s.count = 0
	for p in old {
		if p != nil {
			type_seen_insert_no_grow(s, p)
		}
	}
	if old != nil {
		delete(old)
	}
}

@(private)
type_seen_contains :: proc(s: ^Type_Seen, p: ^ast.Type_Expr) -> bool #no_bounds_check {
	if len(s.slots) == 0 {
		return false
	}
	mask := len(s.slots) - 1
	i := int((u64(uintptr(p) >> 4) * 0x9E3779B97F4A7C15) >> 32) & mask
	for {
		q := s.slots[i]
		if q == p {
			return true
		}
		if q == nil {
			return false
		}
		i = (i + 1) & mask
	}
}

@(private)
type_seen_add :: proc(s: ^Type_Seen, p: ^ast.Type_Expr) {
	if (s.count + 1) * 4 > len(s.slots) * 3 {
		type_seen_grow(s, s.count + 1)
	}
	type_seen_insert_no_grow(s, p)
}

@(private)
type_seen_destroy :: proc(s: ^Type_Seen) {
	if s.slots != nil {
		delete(s.slots)
	}
	s^ = {}
}

@(private)
Load_Context :: struct {
	root_checked: bool,
	root_found: bool,
	root: string,
	packages:   [dynamic]Package,
	by_path:    map[string]int,
	spec_cache: map[string]string,
	// abs_cache memoizes make_abs_path (symlink-resolving realpath) results
	// for the duration of one load: package identity is already fixed by
	// by_path dedup within a load, so resolving the same spelling twice
	// cannot yield a second identity. Process-local only; a later process
	// re-resolves from the filesystem.
	abs_cache:  map[string]string,
	loaded:     ^Loaded,
	diags:      ^diag.List,
	main_file:  ^ast.File,
	types_seen: Type_Seen,
	rewrite_file_idx: int,
	// incremental_rc is the retained rewriting context of the incremental
	// daemon (nil in a normal check).
	incremental_rc: ^Rewriting_Context,
	// lazy_retained keeps the context alive after load_program returns: a
	// deferred procedure body lowered during checking still needs the package
	// tables to replay the name rewrite.
	lazy_retained: bool,
	file_locs:  map[^ast.File]^File_Loc,
	locs:       [dynamic]^File_Loc,
	missing_member_positions: [dynamic]int,
	owned_mangle_bytes: [dynamic][]u8,
	// Current mangle chunk and how much of it is handed out. Chunks are
	// allocated in bulk and never grow, so the strings stored in symbol
	// tables stay valid; they are owned through owned_mangle_bytes.
	mangle_chunk: []u8,
	mangle_used:  int,
	parse_pool: ^Parse_Pool,
	manifest: ^Manifest_Paths,
	pruner:   Package_Pruner,
	fingerprint: Fingerprint,
	structure_fp: Fingerprint,
	do_fingerprint: bool,
	// sym_cache memoizes symbol_lookup during the rewrite walk: names repeat
	// heavily per file and the map probe is far more expensive than a
	// direct-mapped compare. Entries are keyed by (package, file) so a stale
	// entry can never be returned across files. Heap-allocated: Load_Context
	// values are built per rewritten body, and the table must not be zeroed
	// with them.
	sym_cache: ^[1024]Sym_Cache,
	needs_runtime: bool,
	ok:         bool,
}

destroy_loaded :: proc(l: ^Loaded) {
	if l == nil {
		return
	}
	for bytes in l.texts {
		delete(bytes)
	}
	delete(l.texts)
	destroy_loaded_packages(l)
}

// Main_Alias keeps references to a renamed entry-package declaration
// resolving: the driver renames a test package's `main` procedure before
// checking (the testing runner then provides the entry point) and the rewriter
// maps the old name to the new one. Both strings are borrowed.
Main_Alias :: struct {
	from, to: string,
}

// Mutates main_file in place: recursively loads imports, flattens all imported
// declarations into main_file with mangled top-level names, rewrites qualified
// and unqualified references, and moves ownership lists into main_file.
//
// main_path is the entry given on the command line: a .odin file, or a package
// directory. extra_main_files are the entry package's remaining files (a
// directory entry): they join package 0 and are merged into main_file exactly
// like imported files, each keeping its own file index for import aliases and
// file-private names.
load_program :: proc(main_path: string, main_file: ^ast.File, diags: ^diag.List, show_timings: bool = false, precheck := Fingerprint_Precheck{}, seed_fp := Fingerprint{}, fingerprint_out: ^Fingerprint = nil, manifest_paths: ^Manifest_Paths = nil, rewrite_out: ^Rewriting_Context = nil, pruner := Package_Pruner{}, main_text: string = "", extra_main_files: []^ast.File = nil, main_alias := Main_Alias{}) -> (loaded: Loaded, ok: bool) {
	if main_file == nil {
		diag.add(diags, 0, "cannot load packages for a missing main file")
		return loaded, false
	}

	do_fp := precheck.callback != nil || fingerprint_out != nil
	ctx := Load_Context{
		loaded    = &loaded,
		diags     = diags,
		main_file = main_file,
		manifest  = manifest_paths,
		pruner    = pruner,
		fingerprint = fingerprint_new(),
		structure_fp = fingerprint_new(),
		do_fingerprint = do_fp,
		ok        = true,
	}
	// A deferred body keeps the package tables alive for its late rewrite.
	defer if !ctx.lazy_retained { destroy_context(&ctx) }

	// The main package path is the entry itself when it is a directory, and
	// the spelled directory of the entry file otherwise, canonicalized through
	// symlinks of the DIRECTORY only. A file reached through a symlink keeps
	// its spelled name: its imports resolve relative to the directory it was
	// named from (the official driver builds the package directory, not the
	// file's real location).
	main_is_dir := os.is_directory(main_path)
	main_dir_path := main_path if main_is_dir else os.dir(main_path)
	if main_dir_path == "" {
		main_dir_path = "."
	}
	main_dir_abs, dir_ok := make_abs_path(main_dir_path)
	if !dir_ok {
		main_dir_abs = strings.clone(main_dir_path, context.allocator)
	}
	main_abs: string
	if main_is_dir {
		// The package identity of a directory entry is the directory itself,
		// exactly like an imported package.
		main_abs = strings.clone(main_dir_abs, context.allocator)
	} else {
		join_err: os.Error
		main_abs, join_err = os.join_path({main_dir_abs, os.base(main_path)}, context.allocator)
		if join_err != nil {
			main_abs = strings.clone(main_path, context.allocator)
		}
	}
	main_dir := main_dir_abs
	main_uses_map := false
	// The driver already read and parsed the entry text; reuse it for the
	// runtime-need scan instead of reading the file a second time. Callers
	// without the text keep the re-read fallback.
	main_text_scan: []u8
	main_text_owned := false
	if main_text != "" {
		main_text_scan = transmute([]u8)main_text
	} else if scanned, scanned_ok := fast_read_file(main_path); scanned_ok {
		main_text_scan = scanned
		main_text_owned = true
	}
	if len(main_text_scan) > 0 {
		if contains_map_bracket(main_text_scan) {
			ctx.needs_runtime = true
			main_uses_map = true
		}
		// A `context.<field>` access needs the runtime Context type even when
		// no imported package references it (the official compiler always has
		// the runtime preloaded).
		if contains_context_selector(main_text_scan) {
			ctx.needs_runtime = true
		}
	}
	if main_text_owned {
		delete(main_text_scan)
	}
	// A foreign object/archive/shared library linked into the program may
	// reference the runtime's exported "__" ABI helpers (__extendhfsf2 and
	// friends, the compiler-rt/libgcc entry points): the official compiler
	// always has them, so load the runtime when one is imported. System
	// libraries never call back into the Odin runtime.
	for &fl in main_file.foreign_libs {
		if fl.spec_expr != nil || (fl.spec != "" && !strings.has_prefix(fl.spec, "system:")) {
			ctx.needs_runtime = true
			break
		}
	}

	ctx.sym_cache = new([1024]Sym_Cache)
	// Deferred bodies keep the rewrite state (and this cache) alive past
	// load_program, exactly like the package tables.
	defer if !ctx.lazy_retained { free(ctx.sym_cache) }
	reserve(&ctx.packages, 512)
	main_files: [dynamic]^ast.File
	append_fast(&main_files, main_file)
	for f in extra_main_files {
		append_fast(&main_files, f)
	}
	append_fast(&ctx.packages, Package{
		path  = main_abs,
		dir   = main_dir,
		files = main_files,
		state = .InProgress,
	})
	ctx.by_path[main_abs] = 0

	pool: Parse_Pool
	pool.want_code_id = ctx.manifest != nil
	pthread_mutex_init(rawptr(&pool.mutex_storage), nil)
	pthread_cond_init(rawptr(&pool.cond_storage), nil)
	ctx.parse_pool = &pool
	// Worker count: 7 by default; ODINC_PARSE_WORKERS narrows it (0 runs the
	// pool on the calling thread only), which makes crashes in the workers
	// reproducible for debugging.
	parse_workers := 7
	if v := os.get_env("ODINC_PARSE_WORKERS", context.temp_allocator); v != "" {
		n := 0
		valid := true
		for ch in v {
			if ch < '0' || ch > '9' {
				valid = false
				break
			}
			n = n * 10 + int(ch - '0')
		}
		if valid && n >= 0 && n <= 7 {
			parse_workers = n
		}
	}
	parse_threads := make([]u64, parse_workers)
	defer delete(parse_threads)
	parse_created := make([]bool, parse_workers)
	defer delete(parse_created)
	for wi in 0 ..< parse_workers {
		rc := pthread_create(&parse_threads[wi], nil, parse_pool_worker_entry, &pool)
		if rc == 0 {
			parse_created[wi] = true
		}
	}

	t_load_start := time.tick_now()
	if !discover_package(&ctx, 0) {
		ctx.ok = false
	}
	if ctx.ok && ctx.needs_runtime {
		rt_ok := false
		if _, rt_root_ok := collection_root(&ctx); rt_root_ok {
			_, rt_ok = discover_import(&ctx, 0, "base:runtime", 0, nil)
		}
		if !rt_ok {
			// The program needs the runtime (map operations, context
			// selectors) but it cannot be located. Continuing would compile
			// those constructs without their runtime helpers - a silent
			// miscompile - so this is an error, not a best effort.
			diag.add(ctx.diags, main_file.package_pos, "could not locate 'base:runtime' (set ODIN_ROOT to the Odin distribution)")
			ctx.ok = false
		}
	}
	main_file.uses_map = main_uses_map
	t_discover_end := time.tick_now()
	if do_fp {
		loaded.imports_fp = ctx.fingerprint
		loaded.structure_fp = ctx.structure_fp
		ctx.fingerprint = combine_fingerprints(seed_fp, ctx.fingerprint)
	}
	if ctx.ok && precheck.callback != nil {
		if fingerprint_out != nil {
			fingerprint_out^ = ctx.fingerprint
		}
		if precheck.callback(precheck.user_data, ctx.fingerprint) {
			// Cache hit: stop workers and skip parsing/merging.
			pthread_mutex_lock(rawptr(&pool.mutex_storage))
			pool.abort = true
			pool.done = true
			pthread_cond_broadcast(rawptr(&pool.cond_storage))
			pthread_mutex_unlock(rawptr(&pool.mutex_storage))
			for wi in 0 ..< parse_workers {
				if parse_created[wi] {
					pthread_join(parse_threads[wi], nil)
				}
			}
			pthread_mutex_destroy(rawptr(&pool.mutex_storage))
			pthread_cond_destroy(rawptr(&pool.cond_storage))
			delete(pool.jobs)
			delete(pool.prep_jobs)
			ctx.parse_pool = nil
			cleanup_pending_after(&ctx, 1, 0)
			destroy_imported_files(&ctx)
			if show_timings {
			fmt.eprintfln("timings:   packages discover %.1f ms", time.duration_milliseconds(time.tick_diff(t_load_start, t_discover_end)))
			}
			return loaded, true
		}
	} else if fingerprint_out != nil {
		if fingerprint_out != nil {
			fingerprint_out^ = ctx.fingerprint
		}
	}
	// Discovery complete: main joins the parse pool work until the queue is empty,
	// then signals workers to finish.
	for {
		pthread_mutex_lock(rawptr(&pool.mutex_storage))
		if pool.next_job < len(pool.jobs) {
			task := pool.jobs[pool.next_job]
			pool.next_job += 1
			pkgs := pool.packages
			want_code_id := pool.want_code_id
			pthread_mutex_unlock(rawptr(&pool.mutex_storage))
			parse_pending_file(&pkgs[task.pkg_index], task.file_index, want_code_id)
			continue
		}
		pool.done = true
		pthread_cond_broadcast(rawptr(&pool.cond_storage))
		pthread_mutex_unlock(rawptr(&pool.mutex_storage))
		break
	}
	for wi in 0 ..< parse_workers {
		if parse_created[wi] {
			pthread_join(parse_threads[wi], nil)
		}
	}
	pthread_mutex_destroy(rawptr(&pool.mutex_storage))
	pthread_cond_destroy(rawptr(&pool.cond_storage))
	delete(pool.jobs)
	delete(pool.prep_jobs)
	ctx.parse_pool = nil
	if ctx.manifest != nil {
		// The parse workers computed each file's code identity while lexing;
		// hand it to the manifest so writing it does not re-tokenize the
		// whole program. Excluded files were never lexed and stay absent
		// (the manifest writer tokenizes those itself).
		for &pkg in ctx.packages {
			for &pf in pkg.pending {
				if pf.loc != nil && pf.code_id_ok {
					ctx.manifest.code_ids[pf.loc.path] = pf.code_id
				}
			}
		}
	}
	if ctx.ok && !merge_pending_packages(&ctx) {
		ctx.ok = false
	}
	t_parse_end := time.tick_now()
	if show_timings {
		fmt.eprintfln("timings:   packages discover %.1f ms", time.duration_milliseconds(time.tick_diff(t_load_start, t_discover_end)))
		fmt.eprintfln("timings:   packages parse %.1f ms", time.duration_milliseconds(time.tick_diff(t_discover_end, t_parse_end)))
	}

	if !ctx.ok {
		// Nothing has been flattened yet. Destroy imported AST files, but keep
		// the main file (and loaded texts for destroy_loaded) safe to destroy.
		destroy_imported_files(&ctx)
		return loaded, false
	}

	t_sym_start := time.tick_now()
	build_symbols(&ctx)
	flush_mangle_bytes(&ctx)
	// A renamed entry declaration stays resolvable under its old name (see
	// Main_Alias): references are rewritten through the symbol table below.
	if main_alias.from != "" && main_alias.to != "" && len(ctx.packages) > 0 {
		ctx.packages[0].symbols[main_alias.from] = main_alias.to
	}
	if show_timings {
		fmt.eprintfln("timings:   packages symbols %.1f ms", time.duration_milliseconds(time.tick_diff(t_sym_start, time.tick_now())))
	}
	mangle_declarations(&ctx)
	t_rw_start := time.tick_now()
	rewrite_all_files(&ctx)
	if show_timings {
		fmt.eprintfln("timings:   packages rewrite %.1f ms", time.duration_milliseconds(time.tick_diff(t_rw_start, time.tick_now())))
	}

	if !ctx.ok {
		// Rewriting failed. Mangled strings live in main_file.owned_bytes, so
		// main_file remains safe to destroy; drop the imported AST files.
		destroy_imported_files(&ctx)
		return loaded, false
	}

	t_mg_start := time.tick_now()
	merge_into_main(&ctx)
	if show_timings {
		fmt.eprintfln("timings:   packages merge %.1f ms", time.duration_milliseconds(time.tick_diff(t_mg_start, time.tick_now())))
	}
	// Loaded packages are captured before the rewriting context takes the
	// path/tables over: capture_rewriting_context moves them out of the load
	// context (and clears its fields), while the loaded record keeps its own
	// clones. The session's package identity records name packages by path,
	// so they must not read the emptied load context (an eager load - session
	// candidate or daemon - previously captured "" for every package).
	capture_loaded_packages(&ctx)
	if rewrite_out != nil {
		capture_rewriting_context(&ctx, rewrite_out)
	}
	return loaded, true
}

// capture_loaded_packages records the per-package identity used by the
// package interface store: resolved path, content fingerprint and direct
// imports. Only needed when fingerprinting was requested.
@(private)
capture_loaded_packages :: proc(ctx: ^Load_Context) {
	if ctx.loaded == nil || !ctx.do_fingerprint {
		return
	}
	out := make([dynamic]Loaded_Package, len(ctx.packages))
	for i in 0 ..< len(ctx.packages) {
		pkg := &ctx.packages[i]
		lp := &out[i]
		lp.path = strings.clone(pkg.path, context.allocator)
		lp.fp = pkg.fp
		lp.skipped = pkg.skip_parse
		lp.needs_runtime = pkg.needs_runtime
		if pkg.skip_parse {
			lp.name = strings.clone(pkg.name, context.allocator)
			for f in pkg.prune_files {
				append_fast(&lp.files, strings.clone(f, context.allocator))
			}
		} else {
			for &pf in pkg.pending {
				if pf.loc != nil {
					append_fast(&lp.files, strings.clone(pf.loc.path, context.allocator))
					append_fast(&lp.file_included, pf.included)
				}
			}
			if len(pkg.files) > 0 && pkg.files[0] != nil {
				lp.name = strings.clone(pkg.files[0].package_name, context.allocator)
			}
		}
		for k, v in pkg.symbols {
			append_fast(&lp.symbols, Prune_Symbol{key = strings.clone(k, context.allocator), mangled = strings.clone(v, context.allocator)})
		}
		// Direct imports in discovery order: replaying them in this order
		// reproduces the same package indices later (each dependency's
		// subtree is contiguous in a depth-first discovery).
		dep_pairs := make([dynamic]Prune_Dep_Pair, 0, len(pkg.aliases))
		defer delete(dep_pairs)
		for alias, target in pkg.aliases {
			if target < 0 || target >= len(ctx.packages) {
				continue
			}
			append_fast(&dep_pairs, Prune_Dep_Pair{target = target, alias = alias})
		}
		slice.sort_by(dep_pairs[:], proc(a, b: Prune_Dep_Pair) -> bool {
			if a.target != b.target {
				return a.target < b.target
			}
			return a.alias < b.alias
		})
		for d in dep_pairs {
			append_fast(&lp.dep_info, Prune_Dep{
				alias = strings.clone(d.alias, context.allocator),
				path  = strings.clone(ctx.packages[d.target].path, context.allocator),
				dir   = strings.clone(ctx.packages[d.target].dir, context.allocator),
			})
		}
		deps := make([dynamic]int, 0, 8)
		seen := make(map[int]bool)
		for _, target in pkg.aliases {
			if target > 0 && target < len(ctx.packages) && !seen[target] {
				seen[target] = true
				append_fast(&deps, target)
			}
		}
		for fa in pkg.file_aliases {
			for _, target in fa {
				if target > 0 && target < len(ctx.packages) && !seen[target] {
					seen[target] = true
					append_fast(&deps, target)
				}
			}
		}
		delete(seen)
		slice.sort(deps[:])
		lp.deps = deps
	}
	ctx.loaded.packages = out
}

@(private)
capture_rewriting_context :: proc(ctx: ^Load_Context, out: ^Rewriting_Context) {
	if len(ctx.packages) == 0 {
		return
	}
	out.aliases = aliases_for_file(ctx, 0, 0)
	out.packages = make([]Rewrite_Package, len(ctx.packages))
	// Move every package's rewrite tables into the context instead of
	// cloning a subset: the incremental daemon re-rewrites arbitrary
	// imported files after a dependency edit, which needs any package's
	// symbols, aliases and lowering name sets. When deferred bodies kept the
	// load context alive (lazy_retained) it still owns the tables and the
	// context only borrows them; otherwise the load context is about to be
	// destroyed and ownership moves here. The tables' strings stay owned by
	// the flattened program (mangled names) or by the tables themselves.
	for i in 0 ..< len(ctx.packages) {
		pkg := &ctx.packages[i]
		out.packages[i] = Rewrite_Package{
			symbols         = pkg.symbols,
			private_symbols = pkg.private_symbols,
			scoped_names    = pkg.scoped_names,
			is_empty        = target_is_empty(pkg),
			path            = pkg.path,
			aliases         = pkg.aliases,
			file_aliases    = pkg.file_aliases,
			defined_names   = pkg.defined_names,
			type_names      = pkg.type_names,
			value_names     = pkg.value_names,
		}
		if ctx.lazy_retained {
			continue
		}
		pkg.symbols = nil
		pkg.private_symbols = nil
		pkg.scoped_names = nil
		pkg.path = ""
		pkg.aliases = nil
		pkg.file_aliases = nil
		pkg.defined_names = nil
		pkg.type_names = nil
		pkg.value_names = nil
	}
}

@(private)
destroy_imported_files :: proc(ctx: ^Load_Context) {
	for i in 1 ..< len(ctx.packages) {
		files := ctx.packages[i].files
		for fi in 0 ..< len(files) {
			f := files[fi]
			if f != nil {
				ast.destroy_file(f)
				files[fi] = nil
			}
		}
	}
}

@(private)
destroy_file_loc :: proc(loc: ^File_Loc) {
	if loc == nil {
		return
	}
	if loc.path != "" {
		delete(loc.path)
		loc.path = ""
	}
	delete(loc.line_starts)
	loc.line_starts = nil
}

@(private)
file_loc_of :: proc(ctx: ^Load_Context, file: ^ast.File) -> ^File_Loc {
	if loc, ok := ctx.file_locs[file]; ok {
		return loc
	}
	return nil
}

@(private)
loc_position :: proc(loc: ^File_Loc, pos: int) -> (line, col: int) {
	if len(loc.line_starts) == 0 {
		append_fast(&loc.line_starts, 0)
		for i in 0 ..< len(loc.text) {
			if loc.text[i] == '\n' {
				append_fast(&loc.line_starts, i + 1)
			}
		}
	}
	view := source.File{
		path        = loc.path,
		text        = loc.text,
		line_starts = loc.line_starts,
	}
	return source.location(&view, pos)
}

@(private)
add_at_loc :: proc(ctx: ^Load_Context, loc: ^File_Loc, pos: int, format: string, args: ..any) {
	if loc == nil {
		diag.add(ctx.diags, pos, format, ..args)
		return
	}
	line, col := loc_position(loc, pos)
	diag.add_at(ctx.diags, loc.path, line, col, format, ..args)
}

@(private)
destroy_context :: proc(ctx: ^Load_Context) {
	for loc in ctx.locs {
		if loc != nil {
			destroy_file_loc(loc)
			free(loc)
		}
	}
	delete(ctx.locs)
	if ctx.missing_member_positions != nil {
		delete(ctx.missing_member_positions)
	}
	delete(ctx.owned_mangle_bytes)
	delete(ctx.file_locs)
	for i in 0 ..< len(ctx.packages) {
		pkg := &ctx.packages[i]
		if pkg.prefix != "" {
			delete(pkg.prefix)
		}
		if pkg.path != "" {
			delete(pkg.path)
		}
		if pkg.dir != "" {
			delete(pkg.dir)
		}
		if pkg.name != "" {
			delete(pkg.name)
		}
		for f in pkg.prune_files {
			delete(f)
		}
		delete(pkg.prune_files)
		delete(pkg.files)
		delete(pkg.aliases)
		delete(pkg.symbols)
		if pkg.private_symbols != nil { delete(pkg.private_symbols) }
		if pkg.scoped_names != nil { delete(pkg.scoped_names) }
		for &pf in pkg.pending {
			delete(pf.imports)
		}
		delete(pkg.pending)
		if pkg.defined_names != nil { delete(pkg.defined_names) }
		if pkg.type_names != nil { delete(pkg.type_names) }
		if pkg.value_names != nil { delete(pkg.value_names) }
	}
	delete(ctx.packages)
	delete(ctx.by_path)
	if ctx.abs_cache != nil {
		for k, v in ctx.abs_cache {
			delete(k)
			delete(v)
		}
		delete(ctx.abs_cache)
	}
	if ctx.spec_cache != nil {
		for k, v in ctx.spec_cache {
			delete(k)
			delete(v)
		}
		delete(ctx.spec_cache)
	}
	type_seen_destroy(&ctx.types_seen)
}

@(private)
make_abs_path :: proc(path: string) -> (string, bool) {
	abs, err := os.get_absolute_path(path, context.allocator)
	if err == nil && len(abs) > 0 {
		return abs, true
	}

	if os.is_absolute_path(path) {
		cleaned, cerr := os.clean_path(path, context.allocator)
		if cerr != nil {
			return "", false
		}
		return cleaned, true
	}

	cwd, werr := os.get_working_directory(context.allocator)
	if werr != nil {
		return "", false
	}
	defer delete(cwd)

	joined, jerr := os.join_path({cwd, path}, context.allocator)
	if jerr != nil {
		return "", false
	}
	return joined, true
}

// make_abs_path_cached is make_abs_path memoized per load (see abs_cache).
@(private)
make_abs_path_cached :: proc(ctx: ^Load_Context, path: string) -> (string, bool) {
	if ctx.abs_cache != nil {
		if v, ok := ctx.abs_cache[path]; ok {
			return strings.clone(v, context.allocator), true
		}
	}
	abs, ok := make_abs_path(path)
	if !ok {
		return abs, false
	}
	if ctx.abs_cache == nil {
		ctx.abs_cache = make(map[string]string)
	}
	ctx.abs_cache[strings.clone(path, context.allocator)] = strings.clone(abs, context.allocator)
	return abs, true
}

@(private)
destroy_resolved_target :: proc(t: ^Resolved_Target) {
	if t.key != "" {
		delete(t.key)
		t.key = ""
	}
	if t.dir != "" {
		delete(t.dir)
		t.dir = ""
	}
	for p in t.files {
		delete(p)
	}
	delete(t.files)
	t.files = nil
}

@(private)
make_single_file_target :: proc(file_path: string) -> (Resolved_Target, bool) {
	key := strings.clone(file_path, context.allocator)
	dir := strings.clone(os.dir(file_path), context.allocator)
	files: [dynamic]string
	append_fast(&files, strings.clone(file_path, context.allocator))
	return Resolved_Target{key = key, dir = dir, files = files}, true
}

@(private)
collection_root :: proc(ctx: ^Load_Context) -> (string, bool) {
	if ctx.root_checked {
		return ctx.root, ctx.root_found
	}
	ctx.root_checked = true
	if env_root, found := os.lookup_env("ODIN_ROOT", context.allocator); found && env_root != "" {
		abs_root, abs_ok := make_abs_path(env_root)
		if abs_ok {
			delete(env_root)
			ctx.root = abs_root
		} else {
			ctx.root = env_root
		}
		ctx.root_found = true
		return ctx.root, true
	}
	if exe_path, err := os.get_executable_path(context.allocator); err == nil && exe_path != "" {
		defer delete(exe_path)
		dir := exe_path
		for _ in 0..<2 {
			idx := len(dir) - 1
			for idx >= 0 && dir[idx] != '/' {
				idx -= 1
			}
			if idx <= 0 {
				break
			}
			dir = dir[:idx]
			candidate, jerr := os.join_path({dir, "core"}, context.allocator)
			if jerr == nil {
				defer delete(candidate)
				if os.is_dir(candidate) {
					ctx.root = strings.clone(dir, context.allocator)
					ctx.root_found = true
					return ctx.root, true
				}
			}
		}
	}
	return "", false
}

// The runtime, intrinsics and builtin packages moved from the 'core' to the
// 'base' collection. The official compiler keeps accepting the old 'core:'
// spelling and warns; its match is a prefix match on the path after the
// collection, so 'core:runtime/foo' is rewritten too.
@(private)
deprecated_core_collection_alias :: proc(collection_name, file_str: string) -> (alias: string, deprecated: bool) {
	if collection_name != "core" {
		return "", false
	}
	if strings.has_prefix(file_str, "runtime") || strings.has_prefix(file_str, "intrinsics") || strings.has_prefix(file_str, "builtin") {
		return "base", true
	}
	return "", false
}

// vet_deprecated mirrors the official `-vet` flag for the one vet check the
// package loader owns: the deprecated core: spelling becomes an error instead
// of a warning. odinc does not model the other vet diagnostics.
@(private)
vet_deprecated := false

set_vet_deprecated :: proc(active: bool) {
	vet_deprecated = active
}

// vet_deprecated_active reports the -vet loader state: the driver folds it
// into the build identity so a vet build is never served by a cache entry or
// daemon checked without it (the deprecation error would be skipped).
vet_deprecated_active :: proc() -> bool {
	return vet_deprecated
}

@(private)
add_warning_at_loc :: proc(ctx: ^Load_Context, loc: ^File_Loc, pos: int, format: string, args: ..any) {
	if loc == nil {
		diag.add_warning(ctx.diags, pos, format, ..args)
		return
	}
	line, col := loc_position(loc, pos)
	diag.add_warning_at(ctx.diags, loc.path, line, col, format, ..args)
}

@(private)
resolve_import_target :: proc(ctx: ^Load_Context, parent_loc: ^File_Loc, parent_dir, import_path: string, pos: int) -> (Resolved_Target, bool) {
	if import_path == "" {
		add_at_loc(ctx, parent_loc, pos, "package import path is empty")
		return {}, false
	}

	resolved: string
	if i := strings.index_byte(import_path, ':'); i > 0 {
		name := import_path[:i]
		rest := import_path[i + 1:]
		if alias, deprecated := deprecated_core_collection_alias(name, rest); deprecated {
			if vet_deprecated {
				add_at_loc(ctx, parent_loc, pos, "import \"core:%s\" has been deprecated in favour of \"base:%s\"", rest, rest)
				// Keep resolving (the package is loaded under its new name),
				// but the program fails like the official compiler does.
				ctx.ok = false
			} else {
				add_warning_at_loc(ctx, parent_loc, pos, "import \"core:%s\" has been deprecated in favour of \"base:%s\"", rest, rest)
			}
			name = alias
		}
		if dir, ok := sandbox.collection_path(name); ok {
			joined, jerr := os.join_path({dir, rest}, context.allocator)
			if jerr != nil {
				add_at_loc(ctx, parent_loc, pos, "could not resolve package import '%s'", import_path)
				return {}, false
			}
			resolved = joined
		} else if name == "core" || name == "base" || name == "vendor" {
			add_at_loc(ctx, parent_loc, pos, "could not find imported package '%s' (set ODIN_ROOT)", import_path)
			return {}, false
		}
	}
	if resolved == "" && os.is_absolute_path(import_path) {
		cleaned, cerr := os.clean_path(import_path, context.allocator)
		if cerr != nil {
			add_at_loc(ctx, parent_loc, pos, "could not resolve package import '%s'", import_path)
			return {}, false
		}
		resolved = cleaned
	} else if resolved == "" {
		joined, jerr := os.join_path({parent_dir, import_path}, context.allocator)
		if jerr != nil {
			add_at_loc(ctx, parent_loc, pos, "could not resolve package import '%s'", import_path)
			return {}, false
		}
		cleaned, cerr := os.clean_path(joined, context.allocator)
		delete(joined)
		if cerr != nil {
			add_at_loc(ctx, parent_loc, pos, "could not resolve package import '%s'", import_path)
			return {}, false
		}
		resolved = cleaned
	}
	// Canonicalize through symlinks: two import spellings of the same
	// directory ("../pkg" and "../alias" where alias links to pkg) are one
	// package, not two. The lexical path stays when the target does not exist
	// (the error below reports it).
	if canonical, canon_ok := make_abs_path_cached(ctx, resolved); canon_ok {
		delete(resolved)
		resolved = canonical
	}
	defer delete(resolved)

	{
		// Fast directory scan via libc readdir: avoids stat/readlink per entry.
		odin_files, scanned := scan_odin_files(resolved, true)
		if scanned {
			if len(odin_files) == 0 {
				for p in odin_files {
					delete(p)
				}
				delete(odin_files)
				add_at_loc(ctx, parent_loc, pos, "package import '%s' contains no .odin files", import_path)
				return {}, false
			}

			if ctx.manifest != nil {
				append_fast(&ctx.manifest.dirs, strings.clone(resolved, context.allocator))
			}
			return Resolved_Target{
				key   = strings.clone(resolved, context.allocator),
				dir   = strings.clone(resolved, context.allocator),
				files = odin_files,
			}, true
		}
	}

	if file_readable(resolved) {
		if !strings.has_suffix(resolved, ".odin") {
			add_at_loc(ctx, parent_loc, pos, "package import '%s' is not a .odin file or directory", import_path)
			return {}, false
		}
		return make_single_file_target(resolved)
	}

	// Also allow importing "name" when only "name.odin" exists.
	if !strings.has_suffix(resolved, ".odin") {
		candidate := fmt.aprintf("%s.odin", resolved)
		defer delete(candidate)
		if file_readable(candidate) {
			abs, ok := make_abs_path_cached(ctx, candidate)
			if !ok {
				return make_single_file_target(candidate)
			}
			return make_single_file_target(abs)
		}
	}

	add_at_loc(ctx, parent_loc, pos, "could not find imported package '%s'", import_path)
	return {}, false
}

@(private)
filename_excludes :: proc(name: string) -> bool {
	other_os := [?]string{"windows", "darwin", "freebsd", "openbsd", "netbsd", "dragonfly", "solaris", "illumos", "haiku", "android", "ios", "js", "wasm", "uefi", "ps4", "ps5", "aix", "bedrock", "hurd", "orca", "emscripten", "wasi", "bsd", "freestanding"}
	other_arch := [?]string{"arm64", "arm", "arm32", "i386", "wasm32", "wasm64", "riscv64", "riscv32", "ppc64le", "ppc64", "mips", "mips64", "s390x", "loong64"}
	stem := name[:len(name) - len(".odin")]
	// Collect the last two underscore-separated segments.
	seg_ends := [2]int{-1, -1}
	seg_starts := [2]int{-1, -1}
	end := len(stem)
	for si in 0 ..< 2 {
		start := end
		for start > 0 && stem[start - 1] != '_' {
			start -= 1
		}
		seg_starts[si] = start
		seg_ends[si] = end
		if start == 0 {
			break
		}
		end = start - 1
	}
	for si in 0 ..< 2 {
		if seg_starts[si] < 0 {
			continue
		}
		seg := stem[seg_starts[si]:seg_ends[si]]
		for t in other_os {
			if seg == t { return true }
		}
		for t in other_arch {
			if seg == t { return true }
		}
	}
	return false
}

// scan_odin_files lists the .odin files of dir_path as sorted full paths,
// using the official filename filters: hidden files and files tagged for
// another target are skipped. Imports also skip *_test.odin (test-only files
// belong to `odin test`); the entry package keeps them.
@(private)
scan_odin_files :: proc(dir_path: string, skip_test_files: bool) -> (odin_files: [dynamic]string, scanned: bool) {
	cpath := make([]u8, len(dir_path) + 1)
	copy(cpath, dir_path)
	d := opendir(cstring(raw_data(cpath)))
	if d == nil {
		return nil, false
	}
	for {
		raw_ent := readdir(d)
		if raw_ent == nil {
			break
		}
		ent := cast(^Dirent)raw_ent
		name_len := 0
		for name_len < 256 && ent.d_name[name_len] != 0 {
			name_len += 1
		}
		name := string(ent.d_name[:name_len])
		if name == "." || name == ".." {
			continue
		}
		// DT_REG=8; DT_UNKNOWN=0 falls back to attempting the open.
		if ent.d_type != 8 && ent.d_type != 0 {
			continue
		}
		if !strings.has_suffix(name, ".odin") {
			continue
		}
		// Hidden files are ignored (the official is_excluded_target_filename).
		if name[0] == '.' {
			continue
		}
		if skip_test_files && strings.has_suffix(name[:len(name) - 5], "_test") {
			continue
		}
		if filename_excludes(name) {
			continue
		}
		sep := 1
		if len(dir_path) > 0 && dir_path[len(dir_path) - 1] == '/' {
			sep = 0
		}
		full := make([]u8, len(dir_path) + sep + len(name))
		copy(full[:len(dir_path)], dir_path)
		if sep == 1 {
			full[len(dir_path)] = '/'
		}
		copy(full[len(dir_path) + sep:], ent.d_name[:name_len])
		append_fast(&odin_files, string(full))
	}
	closedir(d)
	slice.sort(odin_files[:])
	return odin_files, true
}

// collect_entry_files lists the .odin files of an entry package directory.
// Unlike an import, the entry package is compiled for both plain builds and
// tests here, so *_test.odin files are kept (the official driver keeps them
// too) and the caller decides what the package means. The returned strings are
// owned by the caller.
collect_entry_files :: proc(dir_path: string) -> (files: []string, ok: bool) {
	odin_files, scanned := scan_odin_files(dir_path, false)
	if !scanned {
		return nil, false
	}
	if len(odin_files) == 0 {
		delete(odin_files)
		return nil, true
	}
	return odin_files[:], true
}

// free_entry_files releases a collect_entry_files result.
free_entry_files :: proc(files: []string) {
	for f in files {
		delete(f)
	}
	delete(files)
}

// Odin excludes package files by filename suffix (the segment after the
// last '_' before '.odin') for non-target OS/arch combos. On linux/amd64
// the excluded suffixes are exactly those the oracle recognizes; unknown
// suffixes (unix, posix, others, macos, ...) are ordinary files.
@(private)
filename_suffix_excludes :: proc(path: string) -> bool #no_bounds_check {
	base := path
	for i := len(base) - 1; i >= 0; i -= 1 {
		if base[i] == '/' || base[i] == '\\' {
			base = base[i + 1:]
			break
		}
	}
	if !strings.has_suffix(base, ".odin") {
		return false
	}
	stem := base[:len(base) - len(".odin")]
	last_us := -1
	for i in 0 ..< len(stem) {
		if stem[i] == '_' {
			last_us = i
		}
	}
	if last_us < 0 || last_us + 1 >= len(stem) {
		return false
	}
	suf := stem[last_us + 1:]
	switch suf {
	case "windows", "darwin", "js", "freebsd", "freestanding", "netbsd", "openbsd", "orca", "uefi", "wasi",
		"arm64", "arm32", "i386", "riscv64", "wasm32":
		return true
	}
	return false
}

@(private)
build_directive_excludes :: proc(text: string) -> bool #no_bounds_check {
	other_os := [?]string{"windows", "darwin", "freebsd", "openbsd", "netbsd", "dragonfly", "solaris", "illumos", "haiku", "android", "ios", "js", "wasm", "uefi", "ps4", "ps5", "aix", "wasi", "emscripten", "bedrock", "hurd", "orca", "bsd", "freestanding"}
	other_arch := [?]string{"arm64", "arm", "arm32", "i386", "wasm32", "wasm64", "riscv64", "riscv32", "ppc64le", "ppc64", "mips", "mips64", "s390x", "loong64"}
	pos := 0
	for pos < len(text) {
		line_end := pos
		for line_end < len(text) && text[line_end] != '\n' {
			line_end += 1
		}
		line := text[pos:line_end]
		if strings.has_prefix(line, "#+exclude") {
			return true
		}
		if strings.has_prefix(line, "#+build") {
			has_positive := false
			saw_platform := false
			rest := line[len("#+build"):]
			tok_start := 0
			for tok_start <= len(rest) {
				tok_end := tok_start
				for tok_end < len(rest) && rest[tok_end] != ' ' && rest[tok_end] != ',' && rest[tok_end] != '\t' && rest[tok_end] != '\r' {
					tok_end += 1
				}
				if tok_end > tok_start {
					tok := rest[tok_start:tok_end]
					if tok == "ignore" {
						return true
					}
					if len(tok) > 1 && tok[0] == '!' {
						neg := tok[1:]
						if neg == "linux" || neg == "amd64" {
							return true
						}
						saw_platform = true
						has_positive = true
					}
					if tok == "linux" || tok == "amd64" {
						has_positive = true
					}
					for t in other_os {
						if tok == t { saw_platform = true }
					}
					for t in other_arch {
						if tok == t { saw_platform = true }
					}
					if tok == "linux" || tok == "amd64" {
						saw_platform = true
					}
				}
				if tok_end >= len(rest) {
					break
				}
				tok_start = tok_end + 1
			}
			if saw_platform && !has_positive {
				return true
			}
		}
		if strings.has_prefix(line, "package ") || strings.has_prefix(line, "package\t") {
			break
		}
		pos = line_end + 1
	}
	return false
}

@(private)
is_ident_start_char :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c >= 0x80
}

@(private)
is_ident_continue_char :: #force_inline proc(c: u8) -> bool {
	return is_ident_start_char(c) || (c >= '0' && c <= '9')
}

@(private)
skip_import_space :: proc(text: string, p_in: int) -> int #no_bounds_check {
	p := p_in
	n := len(text)
	for p < n {
		c := text[p]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			p += 1
			continue
		}
		if c == '/' && p + 1 < n && text[p + 1] == '/' {
			p += 2
			for p < n && text[p] != '\n' {
				p += 1
			}
			continue
		}
		if c == '/' && p + 1 < n && text[p + 1] == '*' {
			depth := 1
			p += 2
			for p < n && depth > 0 {
				if p + 1 < n && text[p] == '/' && text[p + 1] == '*' {
					depth += 1
					p += 2
				} else if p + 1 < n && text[p] == '*' && text[p + 1] == '/' {
					depth -= 1
					p += 2
				} else {
					p += 1
				}
			}
			continue
		}
		break
	}
	return p
}

// Scans top-level package import declarations without a full parse.
scan_source_meta :: proc(text: string, names: ^[dynamic]string, type_names: ^[dynamic]string, value_names: ^[dynamic]string, imports: ^[dynamic]Scanned_Import) #no_bounds_check {
	scan_source_meta_impl(text, names, type_names, value_names, imports, nil)
}

// scan_source_meta_impl is scan_source_meta plus, when line_starts is non-nil,
// the file's line-start table (exactly what source.ensure_line_starts builds:
// 0 for non-empty text, then every newline offset + 1). The scan already walks
// the text line by line, so collecting the table here removes the second full
// pass lowering would otherwise run over the same bytes.
scan_source_meta_impl :: proc(text: string, names: ^[dynamic]string, type_names: ^[dynamic]string, value_names: ^[dynamic]string, imports: ^[dynamic]Scanned_Import, line_starts: ^[dynamic]int) #no_bounds_check {
	n := len(text)
	if line_starts != nil {
		// Source lines average ~25-40 bytes; one reserve keeps the append
		// fast path valid for the whole file instead of regrowing.
		if cap(line_starts^) < n / 24 + 8 {
			reserve(line_starts, n / 24 + 8)
		}
		if n > 0 {
			append_fast(line_starts, 0)
		}
	}
	base := uintptr(raw_data(text))
	pos := 0
	in_block := 0
	in_raw := false
	// Incremental positions of the next '/' and '`' at or after the current
	// line. Maintained across lines so the per-line search is skipped for
	// lines without them (amortized one memchr per occurrence, not per line).
	next_slash := n
	next_tick := n
	if f := memchr(rawptr(base), '/', n); f != nil { next_slash = int(uintptr(f) - base) }
	if f := memchr(rawptr(base), '`', n); f != nil { next_tick = int(uintptr(f) - base) }
	for pos < n {
		line_start := pos
		nl := memchr(rawptr(base + uintptr(pos)), 10, n - pos)
		line_end := n
		if nl != nil {
			line_end = int(uintptr(nl) - base)
		}
		// The final line without a trailing newline has no start after it.
		if line_starts != nil && nl != nil {
			append_fast(line_starts, line_end + 1)
		}
		pos = line_end
		if pos < n {
			pos += 1
		}
		llen := line_end - line_start
		if llen == 0 {
			continue
		}
		line := text[line_start:line_end]
		if in_raw {
			for j in 0 ..< llen {
				if line[j] == '`' {
					in_raw = false
					break
				}
			}
			continue
		}
		if in_block > 0 {
			j := 0
			for j < llen {
				f := memchr(rawptr(base + uintptr(line_start + j)), '*', llen - j)
				if f == nil {
					break
				}
				si := int(uintptr(f) - base) - line_start
				if si > j && line[si - 1] == '/' {
					in_block += 1
					j = si + 1
					continue
				}
				if si + 1 < llen && line[si + 1] == '/' {
					in_block -= 1
					j = si + 2
					continue
				}
				j = si + 1
			}
			continue
		}
		c0 := line[0]
		if (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_' {
			i := 1
			for i < llen && is_ident_continue_char(line[i]) {
				i += 1
			}
			j := i
			for j < llen && (line[j] == ' ' || line[j] == '\t') {
				j += 1
			}
			if j + 1 < llen && line[j] == ':' && line[j + 1] == ':' {
				append_fast(names, line[:i])
				// Only uppercase names are consulted for cast disambiguation.
				if c0 >= 'A' && c0 <= 'Z' {
					// Classify the declaration for cast disambiguation: type names
					// vs clear value names (consts/procs with literal RHS).
					k := j + 2
					for k < llen && (line[k] == ' ' || line[k] == '\t') { k += 1 }
					simd_dir := false
					for k < llen && line[k] == '#' {
						k += 1
						ds := k
						for k < llen && is_ident_continue_char(line[k]) { k += 1 }
						if line[ds:k] == "simd" { simd_dir = true }
						for k < llen && (line[k] == ' ' || line[k] == '\t') { k += 1 }
						if k < llen && line[k] == '(' {
							dp2 := 1
							k += 1
							for k < llen && dp2 > 0 {
								if line[k] == '(' { dp2 += 1 } else if line[k] == ')' { dp2 -= 1 }
								k += 1
							}
						}
						for k < llen && (line[k] == ' ' || line[k] == '\t') { k += 1 }
					}
					if simd_dir {
						append_fast(type_names, line[:i])
					} else if k < llen {
						c1 := line[k]
						if (c1 >= '0' && c1 <= '9') || c1 == '"' || c1 == '`' || c1 == '\'' || c1 == '(' || c1 == '-' || c1 == '!' || c1 == '~' {
							append_fast(value_names, line[:i])
						} else if is_ident_start_char(c1) {
							ws := k
							for k < llen && is_ident_continue_char(line[k]) { k += 1 }
							word := line[ws:k]
							if word == "struct" || word == "enum" || word == "union" || word == "distinct" || word == "bit_set" || word == "bit_field" {
								append_fast(type_names, line[:i])
							} else if word == "proc" {
								has_brace := false
								if k < llen {
									has_brace = memchr(rawptr(uintptr(raw_data(line)) + uintptr(k)), '{', llen - k) != nil
								}
								if has_brace {
									append_fast(value_names, line[:i])
								} else {
									append_fast(type_names, line[:i])
								}
							} else if word == "true" || word == "false" || word == "nil" {
								append_fast(value_names, line[:i])
							}
						}
					}
				}
			}
		}
		if c0 == ' ' || c0 == '\t' || c0 == '\r' || c0 == '@' || c0 == 'i' {
			p := 0
			for p < llen && (line[p] == ' ' || line[p] == '\t' || line[p] == '\r') {
				p += 1
			}
			for p < llen && line[p] == '@' {
				p += 1
				if p < llen && line[p] == '(' {
					dp := 1
					p += 1
					for p < llen && dp > 0 {
						if line[p] == '(' {
							dp += 1
						} else if line[p] == ')' {
							dp -= 1
						}
						p += 1
					}
				} else {
					p += 1
					for p < llen && is_ident_continue_char(line[p]) {
						p += 1
					}
				}
				for p < llen && (line[p] == ' ' || line[p] == '\t') {
					p += 1
				}
			}
			if p + 6 <= llen && line[p] == 'i' && line[p+1] == 'm' && line[p+2] == 'p' && line[p+3] == 'o' && line[p+4] == 'r' && line[p+5] == 't' && (p + 6 == llen || !is_ident_continue_char(line[p+6])) {
				q := p + 6
				for q < llen && (line[q] == ' ' || line[q] == '\t') {
					q += 1
				}
				alias := ""
				if q < llen && is_ident_start_char(line[q]) {
					as := q
					q += 1
					for q < llen && is_ident_continue_char(line[q]) {
						q += 1
					}
					alias = line[as:q]
					for q < llen && (line[q] == ' ' || line[q] == '\t') {
						q += 1
					}
				}
				if q < llen && (line[q] == '"' || line[q] == '`') {
					quote := line[q]
					q += 1
					ps := q
					for q < llen && line[q] != quote {
						if quote == '"' && line[q] == '\\' {
							q += 2
							continue
						}
						q += 1
					}
					if q < llen {
						append(imports, Scanned_Import{path = line[ps:q], alias = alias, pos = line_start + p})
					}
				}
			}
		}
		for next_slash < line_start {
			f := memchr(rawptr(base + uintptr(next_slash + 1)), '/', n - next_slash - 1)
			next_slash = n
			if f != nil { next_slash = int(uintptr(f) - base) }
		}
		for next_tick < line_start {
			f := memchr(rawptr(base + uintptr(next_tick + 1)), '`', n - next_tick - 1)
			next_tick = n
			if f != nil { next_tick = int(uintptr(f) - base) }
		}
		// Start the state scan at the first special char; prefix bytes are
		// ordinary code (no quotes/comments can start earlier than the
		// first quote/slash/backtick, handled by seeding state below).
		j := llen
		if next_slash < line_end {
			j = next_slash - line_start
		}
		if next_tick < line_end {
			tk_off := next_tick - line_start
			if tk_off < j {
				j = tk_off
			}
		}
		if j == llen {
			continue
		}
		in_dq := false
		in_sq := false
		{
			// Seed quote state from the prefix before j (it contains no
			// '/' or '`'). Start at the first quote via memchr; lines
			// without quotes in the prefix skip the scan entirely.
			k := j
			if fq := memchr(rawptr(base + uintptr(line_start)), '"', j); fq != nil {
				k = int(uintptr(fq) - base) - line_start
			}
			if fq2 := memchr(rawptr(base + uintptr(line_start)), 39, j); fq2 != nil {
				q_off2 := int(uintptr(fq2) - base) - line_start
				if q_off2 < k {
					k = q_off2
				}
			}
			for k < j {
				c := line[k]
				if in_dq {
					if c == 92 { k += 1 } else if c == '"' { in_dq = false }
				} else if in_sq {
					if c == 92 { k += 1 } else if c == 39 { in_sq = false }
				} else if c == '"' {
					in_dq = true
				} else if c == 39 {
					in_sq = true
				}
				k += 1
			}
		}
		for j < llen {
			c := line[j]
			if in_dq {
				if c == '\\' {
					j += 2
					continue
				}
				if c == '"' {
					in_dq = false
				}
				j += 1
				continue
			}
			if in_sq {
				if c == '\\' {
					j += 2
					continue
				}
				if c == 39 {
					in_sq = false
				}
				j += 1
				continue
			}
			if c == '/' && j + 1 < llen {
				if line[j+1] == '/' {
					break
				}
				if line[j+1] == '*' {
					in_block = 1
					j += 2
					continue
				}
			}
			if c == '"' {
				in_dq = true
				j += 1
				continue
			}
			if c == 39 {
				in_sq = true
				j += 1
				continue
			}
			if c == '`' {
				j += 1
				for j < llen && line[j] != '`' {
					j += 1
				}
				if j < llen {
					j += 1
					continue
				}
				in_raw = true
				break
			}
			j += 1
		}
	}
}

// contains_map_bracket reports whether `data` contains "map[". This replaces
// strings.contains on whole file texts: the Rabin-Karp scan costs ~15
// instructions per byte over every byte of every loaded file (measured 9% of
// a bst check), while memchr jumps between 'm' bytes with SIMD.
@(private)
contains_map_bracket :: proc(data: []u8) -> bool #no_bounds_check {
	n := len(data)
	if n < 4 {
		return false
	}
	base := uintptr(raw_data(data))
	pos := 0
	limit := n - 3
	for pos < limit {
		f := memchr(rawptr(base + uintptr(pos)), 'm', limit - pos)
		if f == nil {
			return false
		}
		i := int(uintptr(f) - base)
		b := transmute([^]u8)(rawptr(base + uintptr(i)))
		if b[1] == 'a' && b[2] == 'p' && b[3] == '[' {
			return true
		}
		pos = i + 1
	}
	return false
}

// contains_context_selector reports whether `data` contains "context." (a
// context field access such as `context.allocator`). Same memchr scan style as
// contains_map_bracket.
@(private)
contains_context_selector :: proc(data: []u8) -> bool #no_bounds_check {
	needle_len := 8 // "context."
	n := len(data)
	if n < needle_len {
		return false
	}
	base := uintptr(raw_data(data))
	pos := 0
	limit := n - (needle_len - 1)
	for pos < limit {
		f := memchr(rawptr(base + uintptr(pos)), 'c', limit - pos)
		if f == nil {
			return false
		}
		i := int(uintptr(f) - base)
		b := transmute([^]u8)(rawptr(base + uintptr(i)))
		if b[1] == 'o' && b[2] == 'n' && b[3] == 't' && b[4] == 'e' && b[5] == 'x' && b[6] == 't' && b[7] == '.' {
			return true
		}
		pos = i + 1
	}
	return false
}

@(private)
fast_read_file :: proc(path: string) -> ([]u8, bool) {
	cpath := make([]u8, len(path) + 1)
	copy(cpath, path)
	fd := lc_open(cstring(raw_data(cpath)), 0x80000, 0)
	if fd < 0 {
		return nil, false
	}
	size := lc_lseek(fd, 0, 2)
	if size < 0 || lc_lseek(fd, 0, 0) < 0 {
		lc_close(fd)
		return nil, false
	}
	buf := make([]u8, int(size))
	total := 0
	for total < int(size) {
		n := lc_read(fd, rawptr(&buf[total]), u64(int(size) - total))
		if n <= 0 {
			break
		}
		total += int(n)
	}
	lc_close(fd)
	if total != int(size) {
		return nil, false
	}
	return buf[:total], true
}

@(private)
file_readable :: proc(path: string) -> bool {
	cpath := make([]u8, len(path) + 1)
	copy(cpath, path)
	fd := lc_open(cstring(raw_data(cpath)), 0x80000, 0)
	if fd < 0 {
		return false
	}
	lc_close(fd)
	return true
}

// Prep_Result is the per-file output of the read+scan phase of
// prepare_package_files: the file bytes, inclusion flag and the scanned
// name/import lists (slices into the bytes, owned by Pending_File after
// the serial phase adopts them).
@(private)
Prep_Result :: struct {
	data:           []u8,
	read_ok:        bool,
	included:       bool,
	scan_names:     [dynamic]string,
	scan_type_names: [dynamic]string,
	scan_value_names: [dynamic]string,
	imports:        [dynamic]Scanned_Import,
	line_starts:    [dynamic]int,
}

@(private)
prep_one_file :: proc(file_path: string, res: ^Prep_Result) {
	data, read_ok := fast_read_file(file_path)
	res.data = data
	res.read_ok = read_ok
	if !read_ok {
		return
	}
	text := string(data)
	if !build_directive_excludes(text) && !filename_suffix_excludes(file_path) {
		res.included = true
		scan_source_meta_impl(text, &res.scan_names, &res.scan_type_names, &res.scan_value_names, &res.imports, &res.line_starts)
	}
}

@(private)
prepare_package_files :: proc(ctx: ^Load_Context, idx: int, paths: [dynamic]string, parent_loc: ^File_Loc, pos: int, import_path: string) -> bool {
	ctx.packages[idx].defined_names = make(map[string]bool)
	ctx.packages[idx].type_names = make(map[string]bool)
	ctx.packages[idx].value_names = make(map[string]bool)
	ctx.packages[idx].import_parent_loc = parent_loc
	ctx.packages[idx].import_parent_pos = pos
	// Phase 1: read and scan every file. The per-file work is independent
	// (pure functions of the path and bytes, disjoint result slots), so
	// larger packages fan it out over the existing parse pool (no new
	// threads per package; workers prioritize prep jobs while this thread
	// waits at the barrier, and this thread helps drain the queue so a
	// zero-worker pool still works). Buffers a worker allocates live in
	// its arena, exactly like parsed files. The serial phase below adopts
	// the results in the original file order, so all observable state
	// (texts, locs, fingerprints, pending order) is identical to the
	// serial loop. Small packages stay on this thread: queueing them
	// would cost more than the reads it parallelizes.
	results := make([]Prep_Result, len(paths))
	defer delete(results)
	pool := ctx.parse_pool
	if len(paths) >= 8 && pool != nil {
		pthread_mutex_lock(rawptr(&pool.mutex_storage))
		for fi in 0 ..< len(paths) {
			append_fast(&pool.prep_jobs, Prep_Task{file_path = paths[fi], res = &results[fi]})
		}
		pthread_cond_broadcast(rawptr(&pool.cond_storage))
		for {
			if pool.prep_done >= len(pool.prep_jobs) {
				break
			}
			if pool.prep_next < len(pool.prep_jobs) {
				task := pool.prep_jobs[pool.prep_next]
				pool.prep_next += 1
				pthread_mutex_unlock(rawptr(&pool.mutex_storage))
				prep_one_file(task.file_path, task.res)
				pthread_mutex_lock(rawptr(&pool.mutex_storage))
				pool.prep_done += 1
				pthread_cond_broadcast(rawptr(&pool.cond_storage))
				continue
			}
			pthread_cond_wait(rawptr(&pool.cond_storage), rawptr(&pool.mutex_storage))
		}
		clear(&pool.prep_jobs)
		pool.prep_next = 0
		pool.prep_done = 0
		pthread_mutex_unlock(rawptr(&pool.mutex_storage))
	} else {
		for fi in 0 ..< len(paths) {
			prep_one_file(paths[fi], &results[fi])
		}
	}
	// Phase 2 (serial, original order): adopt results, build locs and
	// pending files, and accumulate the fingerprints.
	for fi in 0 ..< len(paths) {
		file_path := paths[fi]
		res := &results[fi]
		if !res.read_ok {
			add_at_loc(ctx, parent_loc, pos, "could not read imported file '%s'", import_path)
			delete(file_path)
			for rj in fi + 1 ..< len(paths) {
				delete(paths[rj])
			}
			return false
		}
		data := res.data
		if contains_map_bracket(data) {
			ctx.packages[idx].needs_runtime = true
			if !strings.contains(file_path, "/core/") && !strings.contains(file_path, "/base/") && !strings.contains(file_path, "/vendor/") {
				ctx.needs_runtime = true
			}
		}
		append_fast(&ctx.loaded.texts, data)
		loc := new(File_Loc)
		loc.path = file_path
		loc.text = string(data)
		if ctx.manifest != nil {
			append_fast(&ctx.manifest.files, strings.clone(file_path, context.allocator))
		}
		append_fast(&ctx.locs, loc)
		pf: Pending_File
		pf.loc = loc
		pf.task_index = -1
		pf.included = res.included
		pf.scan_names = res.scan_names
		pf.scan_type_names = res.scan_type_names
		pf.scan_value_names = res.scan_value_names
		pf.imports = res.imports
		pf.line_starts = res.line_starts
		res.scan_names = nil
		res.scan_type_names = nil
		res.scan_value_names = nil
		res.imports = nil
		res.line_starts = nil
		if ctx.do_fingerprint {
			flag: [1]u8
			flag[0] = 1 if pf.included else 0
			pkg_fp := &ctx.packages[idx].fp
			fingerprint_add_bytes_both(&ctx.fingerprint, pkg_fp, transmute([]u8)loc.path)
			fingerprint_add_bytes_both(&ctx.fingerprint, pkg_fp, flag[:])
			fingerprint_add_bytes_both(&ctx.fingerprint, pkg_fp, data)
			// Layout-only identity: same path and inclusion flag, no contents.
			fingerprint_add_string(&ctx.structure_fp, loc.path)
			fingerprint_add_bytes(&ctx.structure_fp, flag[:])
		}
		append_fast(&ctx.packages[idx].pending, pf)
	}
	// Merge scanned names into the package-wide sets (deduplicated).
	n_scan, n_type, n_value := 0, 0, 0
	for &pfm in ctx.packages[idx].pending {
		n_scan += len(pfm.scan_names)
		n_type += len(pfm.scan_type_names)
		n_value += len(pfm.scan_value_names)
	}
	reserve(&ctx.packages[idx].defined_names, n_scan)
	reserve(&ctx.packages[idx].type_names, n_type)
	reserve(&ctx.packages[idx].value_names, n_value)
	for &pfm in ctx.packages[idx].pending {
		for nm in pfm.scan_names {
			ctx.packages[idx].defined_names[nm] = true
		}
		for nm in pfm.scan_type_names {
			ctx.packages[idx].type_names[nm] = true
		}
		for nm in pfm.scan_value_names {
			ctx.packages[idx].value_names[nm] = true
		}
	}
	return true
}

@(private)
discover_package :: proc(ctx: ^Load_Context, pkg_index: int) -> bool {
	ctx.packages[pkg_index].state = .InProgress
	ok := true
	if pkg_index == 0 {
		// The entry package may have several files (a directory entry): each
		// keeps its own import alias table, like the official driver, so the
		// same alias may name different packages in different files.
		files := ctx.packages[pkg_index].files
		if len(ctx.packages[pkg_index].file_aliases) < len(files) {
			grown := make([]map[string]int, len(files))
			copy(grown, ctx.packages[pkg_index].file_aliases)
			ctx.packages[pkg_index].file_aliases = grown
		}
		for fi in 0 ..< len(files) {
			f := files[fi]
			if f == nil {
				continue
			}
			file_count := len(f.imports)
			for ii in 0 ..< file_count {
				imp := f.imports[ii]
				target_idx, imp_ok := discover_import(ctx, 0, imp.path, imp.pos, nil)
				if !imp_ok {
					ok = false
					continue
				}
				alias := imp.alias
				if alias == "" {
					base_start := len(imp.path)
					for base_start > 0 && imp.path[base_start - 1] != '/' && imp.path[base_start - 1] != ':' {
						base_start -= 1
					}
					alias = strings.clone(imp.path[base_start:], context.allocator)
				}
				if alias == "" {
					add_at_loc(ctx, nil, imp.pos, "imported package '%s' has no package name", imp.path)
					ok = false
					continue
				}
				pkg_d := &ctx.packages[pkg_index]
				if pkg_d.aliases == nil {
					pkg_d.aliases = make(map[string]int)
				}
				if pkg_d.file_aliases[fi] == nil {
					pkg_d.file_aliases[fi] = make(map[string]int)
				}
				fam := pkg_d.file_aliases[fi]
				if existing, exists := fam[alias]; exists {
					// Blank imports bind no name and may repeat in one file
					// (the oracle accepts it): every one still loads its package
					// through discover_import above, and none can be referenced,
					// so only the first registration is recorded.
					if existing == target_idx || alias == "_" {
						continue
					}
					add_at_loc(ctx, nil, imp.pos, "duplicate import alias '%s'", alias)
					ok = false
					continue
				}
				fam[alias] = target_idx
				pkg_d.file_aliases[fi] = fam
				if _, exists := pkg_d.aliases[alias]; !exists {
					pkg_d.aliases[alias] = target_idx
				}
			}
		}
	} else {
		file_count := len(ctx.packages[pkg_index].pending)
		if len(ctx.packages[pkg_index].file_aliases) < file_count {
			ctx.packages[pkg_index].file_aliases = make([]map[string]int, file_count)
		}
		included_fi := 0
		for fi in 0 ..< file_count {
			if !ctx.packages[pkg_index].pending[fi].included {
				continue
			}
			compact_fi := included_fi
			included_fi += 1
			loc := ctx.packages[pkg_index].pending[fi].loc
			imp_count := len(ctx.packages[pkg_index].pending[fi].imports)
			for ii in 0 ..< imp_count {
				imp := ctx.packages[pkg_index].pending[fi].imports[ii]
				target_idx, imp_ok := discover_import(ctx, pkg_index, imp.path, imp.pos, loc)
				if !imp_ok {
					ok = false
					continue
				}
				alias := imp.alias
				if alias == "" {
					base_start := len(imp.path)
					for base_start > 0 && imp.path[base_start - 1] != '/' && imp.path[base_start - 1] != ':' {
						base_start -= 1
					}
					alias = strings.clone(imp.path[base_start:], context.allocator)
				}
				if alias == "" {
					add_at_loc(ctx, loc, imp.pos, "imported package '%s' has no package name", imp.path)
					ok = false
					continue
				}
				pkg_d := &ctx.packages[pkg_index]
				if pkg_d.aliases == nil {
					pkg_d.aliases = make(map[string]int)
				}
				if len(pkg_d.file_aliases) < file_count {
					grown := make([]map[string]int, file_count)
					copy(grown, pkg_d.file_aliases)
					pkg_d.file_aliases = grown
				}
				if pkg_d.file_aliases[compact_fi] == nil {
					pkg_d.file_aliases[compact_fi] = make(map[string]int)
				}
				fam := pkg_d.file_aliases[compact_fi]
				if existing, exists := fam[alias]; exists {
					// Blank imports bind no name and may repeat in one file
					// (the oracle accepts it): every one still loads its package
					// through discover_import above, and none can be referenced,
					// so only the first registration is recorded.
					if existing == target_idx || alias == "_" {
						continue
					}
					add_at_loc(ctx, loc, imp.pos, "duplicate import alias '%s'", alias)
					ok = false
					continue
				}
				fam[alias] = target_idx
				pkg_d.file_aliases[compact_fi] = fam
				if _, exists := pkg_d.aliases[alias]; !exists {
					pkg_d.aliases[alias] = target_idx
				}
			}
		}
	}
	if ok {
		ctx.packages[pkg_index].state = .Done
	} else {
		ctx.packages[pkg_index].state = .Failed
	}
	return ok
}

@(private)
discover_import :: proc(ctx: ^Load_Context, parent_idx: int, import_path: string, pos: int, parent_loc: ^File_Loc) -> (int, bool) {
	parent_dir := ctx.packages[parent_idx].dir
	cacheable := strings.has_prefix(import_path, "core:") || strings.has_prefix(import_path, "base:")
	if cacheable && ctx.spec_cache != nil {
		if cached_key, cached_ok := ctx.spec_cache[import_path]; cached_ok {
			if existing_idx, exists := ctx.by_path[cached_key]; exists {
				state := ctx.packages[existing_idx].state
				if state == .InProgress {
					add_at_loc(ctx, parent_loc, pos, "import cycle detected involving '%s'", cached_key)
					return existing_idx, false
				}
				if state == .Failed {
					return existing_idx, false
				}
				return existing_idx, true
			}
		}
	}
	target, resolve_ok := resolve_import_target(ctx, parent_loc, parent_dir, import_path, pos)
	if !resolve_ok {
		return 0, false
	}
	defer destroy_resolved_target(&target)
	if cacheable {
		if ctx.spec_cache == nil {
			ctx.spec_cache = make(map[string]string)
		}
		if _, exists_sc := ctx.spec_cache[import_path]; !exists_sc {
			ctx.spec_cache[strings.clone(import_path, context.allocator)] = strings.clone(target.key, context.allocator)
		}
	}
	return discover_resolved_target(ctx, &target, parent_loc, pos, import_path, cacheable)
}

// discover_absolute continues discovery of an already resolved dependency of a
// pruned package: its import spec is gone, but the resolved path is exact.
@(private)
discover_absolute :: proc(ctx: ^Load_Context, path, dir: string, parent_loc: ^File_Loc, pos: int) -> (int, bool) {
	if existing_idx, exists := ctx.by_path[path]; exists {
		state := ctx.packages[existing_idx].state
		if state == .InProgress {
			add_at_loc(ctx, parent_loc, pos, "import cycle detected involving '%s'", path)
			return existing_idx, false
		}
		if state == .Failed {
			return existing_idx, false
		}
		return existing_idx, true
	}
	target, resolve_ok := resolve_import_target(ctx, parent_loc, dir, path, pos)
	if !resolve_ok {
		return 0, false
	}
	defer destroy_resolved_target(&target)
	is_stdlib := false
	if root, root_ok := collection_root(ctx); root_ok {
		if strings.has_prefix(path, root) {
			rest := path[len(root):]
			is_stdlib = strings.has_prefix(rest, "/core") || strings.has_prefix(rest, "/base")
		}
	}
	return discover_resolved_target(ctx, &target, parent_loc, pos, path, is_stdlib)
}

// discover_resolved_target registers one resolved package and either prepares
// its files for parsing or, when the interface pruner accepts it, records the
// metadata a validated interface manifest supplies. Consumes target.
@(private)
discover_resolved_target :: proc(ctx: ^Load_Context, target: ^Resolved_Target, parent_loc: ^File_Loc, pos: int, import_path: string, is_stdlib: bool) -> (int, bool) {
	target_path := target.key
	if existing_idx, exists := ctx.by_path[target_path]; exists {
		state := ctx.packages[existing_idx].state
		if state == .InProgress {
			add_at_loc(ctx, parent_loc, pos, "import cycle detected involving '%s'", target_path)
			return existing_idx, false
		}
		if state == .Failed {
			return existing_idx, false
		}
		return existing_idx, true
	}

	idx := len(ctx.packages)
	key_copy := target.key
	dir_copy := target.dir
	files_copy := target.files
	target.key = ""
	target.dir = ""
	target.files = nil

	append_fast(&ctx.packages, Package{
		path  = key_copy,
		dir   = dir_copy,
		is_stdlib = is_stdlib,
		files = nil,
		state = .InProgress,
	})
	ctx.by_path[key_copy] = idx

	if strings.has_suffix(target_path, "/base/builtin") {
		ctx.packages[idx].state = .Done
		return idx, true
	}

	if ctx.pruner.try_prune != nil {
		if pr, pr_ok := ctx.pruner.try_prune(ctx.pruner.user_data, idx, target_path, files_copy[:]); pr_ok {
			// Fill only metadata that cannot reallocate ctx.packages, then
			// recurse (the package pointer would be invalidated by growth).
			{
				pkg := &ctx.packages[idx]
				pkg.skip_parse = true
				pkg.fp = pr.fp
				pkg.prune_files = files_copy
				pkg.name = strings.clone(pr.name, context.allocator)
				pkg.needs_runtime = pr.needs_runtime
				if pr.needs_runtime {
					ctx.needs_runtime = true
				}
				if pkg.symbols == nil {
					pkg.symbols = make(map[string]string, len(pr.symbols))
				}
				for s in pr.symbols {
					k := strings.clone(s.key, context.allocator)
					v := strings.clone(s.mangled, context.allocator)
					pkg.symbols[k] = v
				}
				if pkg.aliases == nil {
					pkg.aliases = make(map[string]int)
				}
			}
			dep_aliases := make([dynamic][2]string, 0, len(pr.deps))
			defer delete(dep_aliases)
			dep_indices := make([dynamic]int, 0, len(pr.deps))
			defer delete(dep_indices)
			for d in pr.deps {
				dep_idx, dep_ok := discover_absolute(ctx, d.path, d.dir, parent_loc, pos)
				if !dep_ok {
					ctx.packages[idx].state = .Failed
					return idx, false
				}
				append_fast(&dep_aliases, [2]string{d.alias, d.path})
				append_fast(&dep_indices, dep_idx)
			}
			pkg := &ctx.packages[idx]
			for a, ai in dep_aliases {
				alias := strings.clone(a[0], context.allocator)
				pkg.aliases[alias] = dep_indices[ai]
			}
			pkg.state = .Done
			return idx, true
		}
	}

	if !prepare_package_files(ctx, idx, files_copy, parent_loc, pos, import_path) {
		delete(files_copy)
		ctx.packages[idx].state = .Failed
		return idx, false
	}
	delete(files_copy)
	publish_pending_package(ctx, idx)
	if !discover_package(ctx, idx) {
		return idx, false
	}
	return idx, true
}

@(private)
publish_pending_package :: proc(ctx: ^Load_Context, pkg_index: int) {
	pool := ctx.parse_pool
	if pool == nil {
		return
	}
	pthread_mutex_lock(rawptr(&pool.mutex_storage))
	pool.packages = ctx.packages[:]
	for fi in 0 ..< len(ctx.packages[pkg_index].pending) {
		if ctx.packages[pkg_index].pending[fi].included {
			append_fast(&pool.jobs, Pending_Task{pkg_index = pkg_index, file_index = fi})
		}
	}
	pthread_cond_broadcast(rawptr(&pool.cond_storage))
	pthread_mutex_unlock(rawptr(&pool.mutex_storage))
}

@(private)
nested_seed_for_path :: proc(path: string, file_index: int) -> int {
	h: u64 = 1469598103934665603
	for i in 0 ..< len(path) {
		h = h ~ u64(path[i])
		h *= 1099511628211
	}
	return int(h & 0x3fffffff) * 100000 + file_index * 1000
}

// lazy_bodies_enabled defers procedure bodies the checker may never reach to
// on-demand parsing (see src/parser2/lazy.odin).
lazy_bodies_enabled: bool

parse_pending_file :: proc(pkg: ^Package, fi: int, want_code_id: bool = true) {
	pf := &pkg.pending[fi]
	loc := pf.loc
	src: source.File
	source.file_init(&src, loc.path, loc.text)
	// The prep-phase scan already built the line table while walking the
	// text; hand it to src so location()/line_index_make reuse it. It is
	// moved back to loc at the end of this proc (loc owns it).
	src.line_starts = pf.line_starts
	pf.line_starts = nil
	p2file := new(parser2.File)
	p2ok: bool
	lf: ^parser2.Lazy_File
	l2tokens := lexer2.lex_all(&src, &pf.diags)
	pf.lex_ok = len(pf.diags.items) == 0
	if pf.lex_ok {
		if want_code_id {
			code_fp := fingerprint_new()
			code_identity_tokens(&code_fp, l2tokens)
			pf.code_id = code_fp
			pf.code_id_ok = true
		}
		p2file^, p2ok = parser2.parse_official(&src, l2tokens, &pf.diags, lazy_bodies_enabled)
	}
	if p2ok && lazy_bodies_enabled && len(p2file.lazy_bodies) > 0 {
		// The retained token stream now belongs to the lazy state:
		// deferred bodies are parsed from it after the pool is done.
		lf = parser2.lazy_file_init(p2file, l2tokens, src)
		// The Lazy_File holds its own source.File copy and its line table is
		// never freed separately, so give it an owned copy of the table the
		// scan already built instead of re-scanning the text on first use.
		if len(src.line_starts) > 0 {
			lf.src.line_starts = make([dynamic]int, len(src.line_starts), len(src.line_starts))
			copy(lf.src.line_starts[:], src.line_starts[:])
		}
	} else {
		delete(l2tokens)
	}
	if p2ok {
		pf.parsed, pf.parse_ok = parser2.lower_file(p2file, &src, &pf.diags, pkg.defined_names, nested_seed_for_path(pkg.path, fi), pkg.type_names, pkg.value_names, lf)
	}
	if lf == nil {
		parser2.destroy_file(p2file)
		free(p2file)
	}
	if !pf.parse_ok && len(pf.diags.items) == 0 {
		diag.add(&pf.diags, 0, "failed to parse imported file")
	}
	for &item in pf.diags.items {
		line, col := source.location(&src, item.pos)
		item.file = strings.clone(loc.path, context.allocator)
		item.line = line
		item.col = col
	}
	loc.line_starts = src.line_starts
	src.line_starts = nil
}

@(private)
parse_pool_worker_entry :: proc "c" (arg: rawptr) -> rawptr {
	context = runtime.default_context()
	ar := new(arena.Arena)
	context.allocator = arena.allocator(ar)
	pool := cast(^Parse_Pool)arg
	for {
		pthread_mutex_lock(rawptr(&pool.mutex_storage))
		for !pool.done && pool.prep_next >= len(pool.prep_jobs) && pool.next_job >= len(pool.jobs) {
			pthread_cond_wait(rawptr(&pool.cond_storage), rawptr(&pool.mutex_storage))
		}
		if pool.prep_next < len(pool.prep_jobs) {
			// Prep jobs come first: the discovering thread is blocked at
			// the barrier waiting for them, while parse jobs keep.
			ptask := pool.prep_jobs[pool.prep_next]
			pool.prep_next += 1
			pthread_mutex_unlock(rawptr(&pool.mutex_storage))
			prep_one_file(ptask.file_path, ptask.res)
			pthread_mutex_lock(rawptr(&pool.mutex_storage))
			pool.prep_done += 1
			pthread_cond_broadcast(rawptr(&pool.cond_storage))
			pthread_mutex_unlock(rawptr(&pool.mutex_storage))
			continue
		}
		if pool.abort || (pool.next_job >= len(pool.jobs) && pool.done) {
			pthread_mutex_unlock(rawptr(&pool.mutex_storage))
			break
		}
		task := pool.jobs[pool.next_job]
		pool.next_job += 1
		pkgs := pool.packages
		want_code_id := pool.want_code_id
		pthread_mutex_unlock(rawptr(&pool.mutex_storage))
		parse_pending_file(&pkgs[task.pkg_index], task.file_index, want_code_id)
	}
	return nil
}

@(private)
cleanup_pending_after :: proc(ctx: ^Load_Context, start_pi: int, start_fi: int) {
	for pi in start_pi ..< len(ctx.packages) {
		fi_start := start_fi if pi == start_pi else 0
		for fi in fi_start ..< len(ctx.packages[pi].pending) {
			pf := &ctx.packages[pi].pending[fi]
			diag.destroy(&pf.diags)
			delete(pf.scan_names)
			delete(pf.scan_type_names)
			delete(pf.scan_value_names)
			delete(pf.line_starts)
			if pf.parsed != nil {
				ast.destroy_file(pf.parsed)
				pf.parsed = nil
			}
		}
	}
}

@(private)
merge_pending_packages :: proc(ctx: ^Load_Context) -> bool {
	for pi in 1 ..< len(ctx.packages) {
		expected_name := ""
		have_expected_name := false
		for fi in 0 ..< len(ctx.packages[pi].pending) {
			if !ctx.packages[pi].pending[fi].included {
				continue
			}
			pf := &ctx.packages[pi].pending[fi]
			for item in pf.diags.items {
				append_fast(&ctx.diags.items, item)
			}
			delete(pf.diags.items)
			pf.diags.items = nil
			if !pf.lex_ok || !pf.parse_ok {
				if pf.parsed != nil {
					ast.destroy_file(pf.parsed)
					pf.parsed = nil
				}
				cleanup_pending_after(ctx, pi, fi + 1)
				ctx.packages[pi].state = .Failed
				return false
			}
			parsed := pf.parsed
			pf.parsed = nil
			if !have_expected_name {
				expected_name = parsed.package_name
				have_expected_name = true
			} else if parsed.package_name != expected_name {
				add_at_loc(ctx, ctx.packages[pi].import_parent_loc, ctx.packages[pi].import_parent_pos, "package name mismatch in '%s': expected '%s', got '%s'", ctx.packages[pi].path, expected_name, parsed.package_name)
				ast.destroy_file(parsed)
				cleanup_pending_after(ctx, pi, fi + 1)
				ctx.packages[pi].state = .Failed
				return false
			}
			if ctx.packages[pi].is_stdlib {
				for &parsed_proc in parsed.procs {
					parsed_proc.is_stdlib = true
				}
			}
			if strings.has_suffix(ctx.packages[pi].path, "/base/runtime") {
				for &parsed_proc in parsed.procs {
					parsed_proc.is_builtin_wrapper = true
				}
				for &parsed_group in parsed.proc_groups {
					parsed_group.is_builtin_wrapper = true
				}
			}
			append_fast(&ctx.packages[pi].files, parsed)
			ctx.file_locs[parsed] = pf.loc
		}
	}
	return true
}

@(private)
append_file_owned_bytes :: proc(f: ^ast.File, buf: []u8) {
	n := len(f.owned_bytes)
	next := make([][]u8, n + 1)
	copy(next, f.owned_bytes)
	next[n] = buf
	if f.owned_bytes != nil {
		delete(f.owned_bytes)
	}
	f.owned_bytes = next
}

@(private)
scoped_symbol_key :: proc(name: string, file_idx: int) -> string {
	// name + 0x01 + decimal file index, without the fmt machinery.
	fi := file_idx
	digits := 1
	if fi < 0 {
		fi = -fi
	}
	for d := fi; d >= 10; d /= 10 {
		digits += 1
	}
	sign := 0
	if file_idx < 0 {
		sign = 1
	}
	buf := make([]u8, len(name) + 1 + sign + digits)
	copy(buf, name)
	buf[len(name)] = 0x01
	i := len(buf)
	d := fi
	for d >= 10 {
		i -= 1
		buf[i] = u8('0' + d % 10)
		d /= 10
	}
	i -= 1
	buf[i] = u8('0' + d)
	if sign == 1 {
		i -= 1
		buf[i] = '-'
	}
	return string(buf)
}

// The symbol lock serializes table registration/lookup during the
// parallel rewrite pass: workers rewrite different files concurrently, and
// lazy registration (register_symbol & friends) plus lookups for other
// packages' symbols would otherwise race on the shared per-package maps
// (torn buckets, lost/duplicated entries). The remaining rewrite-shared
// state (mangle chunks, types_seen, spec_cache) is privatized per worker
// in rewrite_worker_run instead.
//
// The lock is sharded by package index: a symbol operation only ever touches
// one package's maps, so two workers busy with different packages must not
// serialize on each other (on bst the single mutex was the compiler's second
// hottest symbol after the lexer, nearly all of it contention spin).
@(private)
SYM_MU_SHARDS :: 16

@(private)
sym_mu_shards: [SYM_MU_SHARDS]sync.Mutex

@(private)
sym_mu :: #force_inline proc(pkg_index: int) -> ^sync.Mutex {
	return &sym_mu_shards[pkg_index & (SYM_MU_SHARDS - 1)]
}

@(private)
pkg_symbol_read :: proc(ctx: ^Load_Context, pkg_index: int, key: string) -> (string, bool) {
	mu := sym_mu(pkg_index)
	sync.lock(mu)
	defer sync.unlock(mu)
	return ctx.packages[pkg_index].symbols[key]
}

@(private)
register_symbol_scoped :: proc(ctx: ^Load_Context, pkg_index: int, orig: string, file_idx: int) {
	mu := sym_mu(pkg_index)
	sync.lock(mu)
	defer sync.unlock(mu)
	if orig == "" {
		return
	}
	pkg := &ctx.packages[pkg_index]
	if pkg.scoped_names == nil {
		pkg.scoped_names = make(map[string]bool)
	}
	pkg.scoped_names[orig] = true
	key := scoped_symbol_key(orig, file_idx)
	if _, exists := pkg.symbols[key]; exists {
		return
	}
	pkg.symbols[key] = fmt.aprintf("%s%s$file%d", pkg.prefix, orig, file_idx)
}

@(private)
symbol_lookup :: #force_inline proc(ctx: ^Load_Context, pkg_index: int, name: string) -> (string, bool) #no_bounds_check {
	if name == "_" {
		return "", false
	}
	mu := sym_mu(pkg_index)
	sync.lock(mu)
	defer sync.unlock(mu)
	pkg := &ctx.packages[pkg_index]
	if ctx.rewrite_file_idx >= 0 && pkg.scoped_names != nil && pkg.scoped_names[name] {
		if mangled, ok := pkg.symbols[scoped_symbol_key(name, ctx.rewrite_file_idx)]; ok {
			return mangled, true
		}
	}
	if v, ok := pkg.symbols[name]; ok {
		return v, ok
	}
	if v, ok := pkg.private_symbols[name]; ok {
		return v, ok
	}
	return "", false
}

// package_symbol_lookup resolves a name referenced from inside the package
// itself: public first, then package-private. File-private names never reach
// here without going through symbol_lookup's per-file key first.
@(private)
package_symbol_lookup :: #force_inline proc(ctx: ^Load_Context, pkg_index: int, name: string) -> (string, bool) {
	mu := sym_mu(pkg_index)
	sync.lock(mu)
	defer sync.unlock(mu)
	pkg := &ctx.packages[pkg_index]
	if v, ok := pkg.symbols[name]; ok {
		return v, ok
	}
	if pkg.private_symbols == nil {
		return "", false
	}
	return pkg.private_symbols[name]
}

@(private)
Sym_Cache :: struct {
	name:    string,
	mangled: string,
	pkg:     i32,
	file:    i32,
	ok:      bool,
	valid:   bool,
}

@(private)
sym_cache_index :: #force_inline proc(name: string) -> int #no_bounds_check {
	n := len(name)
	h := u32(n) * 2654435761
	if n == 0 {
		return int(h & 1023)
	}
	h ~= u32(name[0]) * 2246822519
	h ~= u32(name[n-1]) * 3266489917
	h = h ~ (h >> 15)
	return int(h & 1023)
}

// symbol_lookup_cached is symbol_lookup with a direct-mapped memo. The
// symbol tables are stable while rewriting, so a hit for the same
// (package, file, name) is exact; a miss falls back to the real lookup.
@(private)
symbol_lookup_cached :: #force_inline proc(ctx: ^Load_Context, pkg_index: int, name: string) -> (string, bool) #no_bounds_check {
	if name == "_" || ctx.sym_cache == nil {
		return symbol_lookup(ctx, pkg_index, name)
	}
	e := &ctx.sym_cache[sym_cache_index(name)]
	if e.valid && e.pkg == i32(pkg_index) && e.file == i32(ctx.rewrite_file_idx) && e.name == name {
		return e.mangled, e.ok
	}
	v, ok := symbol_lookup(ctx, pkg_index, name)
	e^ = Sym_Cache{name = name, mangled = v, pkg = i32(pkg_index), file = i32(ctx.rewrite_file_idx), ok = ok, valid = true}
	return v, ok
}

// universe_type_name reports whether `name` is a type name of the Universe
// scope (the builtin types the checker resolves by bare name, see sema's
// builtin_type_id_from_name). A package-level declaration may shadow one, but
// only inside its own package: references from other packages keep resolving
// the builtin.
@(private)
universe_type_name :: proc(name: string) -> bool {
	switch name {
	case "bool", "int", "uint", "uintptr", "intptr", "i8", "i16", "i32", "i64", "i128",
	     "u8", "u16", "u32", "u64", "u128", "f16", "f32", "f64", "byte", "rune",
	     "string", "cstring", "string16", "cstring16", "rawptr", "any", "typeid",
	     "context", "Context", "complex32", "complex64", "complex128", "quaternion64",
	     "quaternion128", "quaternion256", "never", "c_va_list", "Source_Code_Location",
	     "char", "short", "ushort", "long", "ulong", "longlong", "ulonglong", "float",
	     "uchar", "schar", "wchar_t", "size_t", "ssize_t", "ptrdiff_t", "intptr_t",
	     "uintptr_t", "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t",
	     "uint32_t", "uint64_t":
		return true
	}
	return false
}

// register_symbol records a public file-scope declaration. The main package's
// names are prefix-less, so a declaration that shadows a Universe type name
// would otherwise shadow the builtin for every package checked afterwards (the
// checker's alias/named-type tables are program-wide). Give it a scoped name
// instead: references inside the main package are rewritten to it like any
// other package's, so the shadowing stays local to the main package.
@(private)
register_symbol :: proc(ctx: ^Load_Context, pkg_index: int, orig: string) #no_bounds_check {
	if orig == "" {
		return
	}
	mu := sym_mu(pkg_index)
	sync.lock(mu)
	defer sync.unlock(mu)
	pkg := &ctx.packages[pkg_index]
	if _, exists := pkg.symbols[orig]; exists {
		return
	}
	if pkg_index == 0 {
		if universe_type_name(orig) {
			// A '$'-bearing suffix keeps the builtin's own name out of the
			// global suffix table ("main0", not "uint").
			pkg.symbols[orig] = mangle_name(ctx, "", orig, "$main0")
		} else {
			pkg.symbols[orig] = orig
		}
		return
	}

	pkg.symbols[orig] = mangle_name(ctx, pkg.prefix, orig)
}

// mangle_name builds `prefix + orig` in the bulk chunk: one allocation per
// symbol is a measurable share of the package load.
@(private)
mangle_name :: proc(ctx: ^Load_Context, prefix, orig: string, suffix := "") -> string {
	need := len(prefix) + len(orig) + len(suffix)
	if ctx.mangle_chunk == nil || ctx.mangle_used + need > len(ctx.mangle_chunk) {
		size := 64 * 1024
		if need > size {
			size = need
		}
		ctx.mangle_chunk = make([]u8, size)
		ctx.mangle_used = 0
		append_fast(&ctx.owned_mangle_bytes, ctx.mangle_chunk)
	}
	buf := ctx.mangle_chunk[ctx.mangle_used:ctx.mangle_used + need]
	ctx.mangle_used += need
	copy(buf[:len(prefix)], transmute([]u8)prefix)
	copy(buf[len(prefix):], transmute([]u8)orig)
	copy(buf[len(prefix) + len(orig):], transmute([]u8)suffix)
	return string(buf)
}

// register_private_symbol records a package-private declaration. It stays out
// of the package's public symbol table, so an importing package's `p.name`
// lookup cannot find it, while same-package lookups fall back to it through
// symbol_lookup.
@(private)
register_private_symbol :: proc(ctx: ^Load_Context, pkg_index: int, orig: string) {
	// The blank identifier declares no entity (and repeats freely).
	if orig == "" || orig == "_" {
		return
	}
	mu := sym_mu(pkg_index)
	sync.lock(mu)
	defer sync.unlock(mu)
	pkg := &ctx.packages[pkg_index]
	if pkg.private_symbols == nil {
		pkg.private_symbols = make(map[string]string)
	}
	if _, exists := pkg.private_symbols[orig]; exists {
		return
	}
	if pkg_index == 0 {
		// Same Universe-name rule as register_symbol: a private declaration
		// that shadows a builtin type stays scoped to the main package.
		if universe_type_name(orig) {
			pkg.private_symbols[orig] = mangle_name(ctx, "", orig, "$main0")
		} else {
			pkg.private_symbols[orig] = orig
		}
		return
	}
	// Same mangling as a public symbol: `call_base_name` (and other users of
	// the flat names) split on '$', so a marker suffix would hide the real
	// name. A package that declares one name both public and private is
	// ambiguous in this flat namespace anyway.
	pkg.private_symbols[orig] = mangle_name(ctx, pkg.prefix, orig)
}

// register_decl_symbol records one file-scope declaration according to its
// privacy: file-private gets a per-file key, package-private a separate table,
// public the package's shared table.
@(private)
register_decl_symbol :: proc(ctx: ^Load_Context, pkg_index: int, name: string, privacy: ast.Privacy, file_idx: int) {
	switch privacy {
	case .File:
		register_symbol_scoped(ctx, pkg_index, name, file_idx)
	case .Package:
		register_private_symbol(ctx, pkg_index, name)
	case .Public:
		register_symbol(ctx, pkg_index, name)
	}
}

@(private)
build_symbols :: proc(ctx: ^Load_Context) {
	for i in 1 ..< len(ctx.packages) {
		ctx.packages[i].prefix = fmt.aprintf("__pkg%d$", i)
	}

	// Size each package's symbol table up front: it receives one entry per
	// declaration, and growing from nil rehashes the whole table repeatedly.
	for i := 0; i < len(ctx.packages); i += 1 {
		pkg := &ctx.packages[i]
		if pkg.symbols != nil {
			continue
		}
		total := 0
		for f in pkg.files {
			if f == nil {
				continue
			}
			total += len(f.procs) + len(f.proc_groups) + len(f.consts) + len(f.globals) +
				len(f.structs) + len(f.enums) + len(f.distincts) + len(f.proc_types) +
				len(f.unions) + len(f.bit_sets) + len(f.simd_types)
		}
		pkg.symbols = make(map[string]string, total + total / 4)
	}

	for i := 0; i < len(ctx.packages); i += 1 {
		for f, fi in ctx.packages[i].files {
			if f == nil {
				continue
			}
			for pd in f.procs {
				register_decl_symbol(ctx, i, pd.name, pd.privacy, fi)
			}
			for pgd in f.proc_groups {
				register_decl_symbol(ctx, i, pgd.name, pgd.privacy, fi)
			}
			for cd in f.consts {
				register_decl_symbol(ctx, i, cd.name, cd.privacy, fi)
			}
			for gd in f.globals {
				register_decl_symbol(ctx, i, gd.name, gd.privacy, fi)
			}
			for sd in f.structs {
				register_decl_symbol(ctx, i, sd.name, sd.privacy, fi)
			}
			for ed in f.enums {
				register_decl_symbol(ctx, i, ed.name, ed.privacy, fi)
			}
			for dd in f.distincts {
				register_decl_symbol(ctx, i, dd.name, dd.privacy, fi)
			}
			for ptd in f.proc_types {
				register_decl_symbol(ctx, i, ptd.name, ptd.privacy, fi)
			}
			for ud in f.unions {
				register_decl_symbol(ctx, i, ud.name, ud.privacy, fi)
			}
			for bd in f.bit_sets {
				register_decl_symbol(ctx, i, bd.name, bd.privacy, fi)
			}
			for sd in f.simd_types {
				register_decl_symbol(ctx, i, sd.name, sd.privacy, fi)
			}
		}
	}
}

@(private)
flush_mangle_bytes :: proc(ctx: ^Load_Context) {
	if len(ctx.owned_mangle_bytes) == 0 {
		return
	}
	old := ctx.main_file.owned_bytes
	extra := len(ctx.owned_mangle_bytes)
	next := make([][]u8, len(old) + extra)
	copy(next, old)
	for b, i in ctx.owned_mangle_bytes {
		next[len(old) + i] = b
	}
	if old != nil {
		delete(old)
	}
	ctx.main_file.owned_bytes = next
	clear(&ctx.owned_mangle_bytes)
}

@(private)
mangle_declarations :: proc(ctx: ^Load_Context) {
	for i in 0 ..< len(ctx.packages) {
		pkg := &ctx.packages[i]
		for f, fi in pkg.files {
			if f == nil {
				continue
			}
			lookup_decl :: proc(pkg2: ^Package, name: string, privacy: ast.Privacy, fi2: int) -> (string, bool) {
				switch privacy {
				case .File:
					return pkg2.symbols[scoped_symbol_key(name, fi2)]
				case .Package:
					return pkg2.private_symbols[name]
				case .Public:
				}
				return pkg2.symbols[name]
			}
			for &pd in f.procs {
				if pd.is_foreign && pd.foreign_link_name == "" {
					pd.foreign_link_name = pd.name
				}
				if mangled, ok := lookup_decl(pkg, pd.name, pd.privacy, fi); ok {
					pd.name = mangled
				}
				if pd.deferred_name != "" {
					dn := pd.deferred_name
					if dot_dn := strings.index_byte(dn, '.'); dot_dn > 0 {
						alias_dn := dn[:dot_dn]
						member_dn := dn[dot_dn+1:]
						if tidx_dn, alias_ok_dn := aliases_for_file(ctx, i, fi)[alias_dn]; alias_ok_dn {
							if mag_dn, ok_dn := ctx.packages[tidx_dn].symbols[member_dn]; ok_dn {
								pd.deferred_name = mag_dn
							}
						}
					} else {
						if pkg.scoped_names != nil && pkg.scoped_names[dn] {
							if mag_dn, ok_dn := pkg.symbols[scoped_symbol_key(dn, fi)]; ok_dn {
								pd.deferred_name = mag_dn
							} else if mag_dn2, ok_dn2 := package_symbol_lookup(ctx, i, dn); ok_dn2 {
								pd.deferred_name = mag_dn2
							}
						} else if mag_dn, ok_dn := package_symbol_lookup(ctx, i, dn); ok_dn {
							pd.deferred_name = mag_dn
						}
					}
				}
			}
			for &pgd in f.proc_groups {
				if mangled, ok := lookup_decl(pkg, pgd.name, pgd.privacy, fi); ok {
					pgd.name = mangled
				}
				for &member in pgd.members {
					if dot_i_pg := strings.index_byte(member, '.'); dot_i_pg > 0 {
						alias_pg := member[:dot_i_pg]
						mname_pg := member[dot_i_pg+1:]
						if tidx_pg, alias_ok_pg := aliases_for_file(ctx, i, fi)[alias_pg]; alias_ok_pg {
							if mangled_pg, ok_pg := ctx.packages[tidx_pg].symbols[mname_pg]; ok_pg {
								member = mangled_pg
							}
						}
					} else {
						found_member := false
						if pkg.scoped_names != nil && pkg.scoped_names[member] {
							if mangled, ok := pkg.symbols[scoped_symbol_key(member, fi)]; ok {
								member = mangled
								found_member = true
							}
						}
						if !found_member {
							if mangled, ok := package_symbol_lookup(ctx, i, member); ok {
								member = mangled
							}
						}
					}
				}
			}
			for &cd in f.consts {
				if mangled, ok := lookup_decl(pkg, cd.name, cd.privacy, fi); ok {
					cd.name = mangled
				}
			}
			for &gd in f.globals {
				if mangled, ok := lookup_decl(pkg, gd.name, gd.privacy, fi); ok {
					gd.name = mangled
				}
			}
			for &sd in f.structs {
				if mangled, ok := lookup_decl(pkg, sd.name, sd.privacy, fi); ok {
					sd.name = mangled
				}
			}
			for &ed in f.enums {
				if mangled, ok := lookup_decl(pkg, ed.name, ed.privacy, fi); ok {
					ed.name = mangled
				}
			}
			for &dd in f.distincts {
				if mangled, ok := lookup_decl(pkg, dd.name, dd.privacy, fi); ok {
					dd.name = mangled
				}
			}
			for &ptd in f.proc_types {
				if mangled, ok := lookup_decl(pkg, ptd.name, ptd.privacy, fi); ok {
					ptd.name = mangled
				}
			}
			for &ud in f.unions {
				if mangled, ok := lookup_decl(pkg, ud.name, ud.privacy, fi); ok {
					ud.name = mangled
				}
			}
			for &bd in f.bit_sets {
				if mangled, ok := lookup_decl(pkg, bd.name, bd.privacy, fi); ok {
					bd.name = mangled
				}
			}
			for &sd in f.simd_types {
				if mangled, ok := lookup_decl(pkg, sd.name, sd.privacy, fi); ok {
					sd.name = mangled
				}
			}
		}
	}
}

@(private)
aliases_for_file :: proc(ctx: ^Load_Context, pkg_index: int, fi: int = -2) -> map[string]int #no_bounds_check {
	p := &ctx.packages[pkg_index]
	use_fi := fi if fi != -2 else ctx.rewrite_file_idx
	if use_fi >= 0 && use_fi < len(p.file_aliases) {
		if fa := p.file_aliases[use_fi]; fa != nil {
			return fa
		}
	}
	return p.aliases
}

// Lazy body rewriting (experimental parser2 frontend): the flattening name
// rewrite runs before the checker, but deferred bodies are lowered during
// checking. The state below keeps what the late rewrite needs: the package
// table (alive for the rest of the check), the file's position in it and the
// source location for diagnostics.
@(private)
Lazy_Rewrite_State :: struct {
	packages:       [dynamic]Package,
	pkg_index:      int,
	file_index:     int,
	path:           string,
	text:           string,
	incremental_rc: ^Rewriting_Context,
	// One dedupe set per file, like the eager rewrite pass (a fresh set per
	// body turns the insert into a quadratic rehash).
	types_seen:     Type_Seen,
	sym_cache:      ^[1024]Sym_Cache,
}

@(private)
lazy_rewrite_body :: proc(ctx_raw: rawptr, file: ^ast.File, proc_index: int, stmts: []^ast.Stmt, diags: ^diag.List) -> bool {
	_, _ = file, proc_index
	st := cast(^Lazy_Rewrite_State)ctx_raw
	wc: Load_Context
	wc.packages = st.packages
	wc.rewrite_file_idx = st.file_index
	wc.diags = diags
	wc.ok = true
	wc.incremental_rc = st.incremental_rc
	wc.types_seen = st.types_seen
	wc.sym_cache = st.sym_cache
	loc := File_Loc{path = st.path, text = st.text}
	defer delete(loc.line_starts)
	for s in stmts {
		rewrite_stmt(&wc, st.pkg_index, s, &loc)
	}
	st.types_seen = wc.types_seen
	// The checker consumes the merged file's missing-member list after the
	// reachability pass; keep the late entries there.
	if len(wc.missing_member_positions) > 0 {
		old := file.missing_member_nodes
		next := make([]int, len(old) + len(wc.missing_member_positions))
		copy(next, old)
		copy(next[len(old):], wc.missing_member_positions[:])
		file.missing_member_nodes = next
	}
	delete(wc.missing_member_positions)
	return wc.ok
}

// install_lazy_rewrite hooks the late rewrite into a file whose procedure
// bodies were deferred by parser2.
@(private)
install_lazy_rewrite :: proc(ctx: ^Load_Context, pkg_index: int, f: ^ast.File, loc: ^File_Loc) {
	st := new(Lazy_Rewrite_State)
	st.packages = ctx.packages
	st.pkg_index = pkg_index
	st.file_index = ctx.rewrite_file_idx
	if loc != nil {
		st.path = strings.clone(loc.path, context.allocator)
		st.text = loc.text
	}
	st.incremental_rc = ctx.incremental_rc
	st.sym_cache = ctx.sym_cache
	lf: ^parser2.Lazy_File
	for pd in f.procs {
		if pd.lazy.ctx != nil {
			lf = cast(^parser2.Lazy_File)pd.lazy.ctx
			break
		}
	}
	if lf == nil || lf.rewrite != nil {
		free(st)
		return
	}
	lf.rewrite_ctx = rawptr(st)
	lf.rewrite = lazy_rewrite_body
	ctx.lazy_retained = true
}

@(private)
rewrite_file :: proc(ctx: ^Load_Context, pkg_index: int, f: ^ast.File, loc: ^File_Loc) {
	if f == nil {
		return
	}
	ctx.rewrite_file_idx = -1
	for rf, rfi in ctx.packages[pkg_index].files {
		if rf == f {
			ctx.rewrite_file_idx = rfi
			break
		}
	}
	if lazy_bodies_enabled {
		install_lazy_rewrite(ctx, pkg_index, f, loc)
	}

	for &pd in f.procs {
		for &param in pd.params {
			if param.name != "" && param.name != "_" {
				if mangled, ok := package_symbol_lookup(ctx, pkg_index, param.name); ok {
					param.name = mangled
				}
			}
			rewrite_type(ctx, pkg_index, param.type_expr, loc)
			rewrite_expr(ctx, pkg_index, param.default_expr, loc)
		}
		rewrite_type(ctx, pkg_index, pd.return_type, loc)
		for &ret in pd.returns {
			// Named results are locals too: mangle them like parameters
			// so their uses (rewritten by rewrite_expr) stay consistent
			// when the name collides with a package-level symbol.
			if ret.name != "" && ret.name != "_" {
				if mangled, ok := package_symbol_lookup(ctx, pkg_index, ret.name); ok {
					ret.name = mangled
				}
			}
			rewrite_type(ctx, pkg_index, ret.type_expr, loc)
		}
		rewrite_expr(ctx, pkg_index, pd.where_expr, loc)
		// Attribute values are constant expressions resolved against the
		// package constant environment: their references need the same
		// file-private mangling as any other file-scope expression.
		rewrite_expr(ctx, pkg_index, pd.export_expr, loc)
		rewrite_expr(ctx, pkg_index, pd.link_name_expr, loc)
		rewrite_expr(ctx, pkg_index, pd.disabled_expr, loc)
		for stmt in pd.body {
			rewrite_stmt(ctx, pkg_index, stmt, loc)
		}
	}

	{
		// Shared when conditions (one per branch) must be rewritten once.
		seen_when_conds := make([dynamic]^ast.Expr, 0, 4)
		defer delete(seen_when_conds)
		for &cd in f.consts {
			rewrite_type(ctx, pkg_index, cd.type_expr, loc)
			rewrite_expr(ctx, pkg_index, cd.expr, loc)
			if cd.when_cond != nil {
				seen := false
				for sc in seen_when_conds {
					if sc == cd.when_cond { seen = true; break }
				}
				if !seen {
					append_fast(&seen_when_conds, cd.when_cond)
					rewrite_expr(ctx, pkg_index, cd.when_cond, loc)
				}
			}
		}
		// Deferred `when` tags carry their own accumulated condition
		// expressions (shared across a branch's declarations): rewrite each
		// once so `when some_pkg.CONST` resolves after flattening even when
		// the branch declares no constants.
		for &gd in f.globals { rewrite_when_tag(ctx, pkg_index, &gd.when_tag, loc, &seen_when_conds) }
		for &pd in f.procs { rewrite_when_tag(ctx, pkg_index, &pd.when_tag, loc, &seen_when_conds) }
		for &sd in f.structs { rewrite_when_tag(ctx, pkg_index, &sd.when_tag, loc, &seen_when_conds) }
		for &ed in f.enums { rewrite_when_tag(ctx, pkg_index, &ed.when_tag, loc, &seen_when_conds) }
		for &ud in f.unions { rewrite_when_tag(ctx, pkg_index, &ud.when_tag, loc, &seen_when_conds) }
		for &dd in f.distincts { rewrite_when_tag(ctx, pkg_index, &dd.when_tag, loc, &seen_when_conds) }
		for &bd in f.bit_sets { rewrite_when_tag(ctx, pkg_index, &bd.when_tag, loc, &seen_when_conds) }
		for &sd in f.simd_types { rewrite_when_tag(ctx, pkg_index, &sd.when_tag, loc, &seen_when_conds) }
		for &ptd in f.proc_types { rewrite_when_tag(ctx, pkg_index, &ptd.when_tag, loc, &seen_when_conds) }
		for &pg in f.proc_groups { rewrite_when_tag(ctx, pkg_index, &pg.when_tag, loc, &seen_when_conds) }
		for &fl in f.foreign_libs { rewrite_when_tag(ctx, pkg_index, &fl.when_tag, loc, &seen_when_conds) }
	}

	for &gd in f.globals {
		rewrite_type(ctx, pkg_index, gd.type_expr, loc)
		rewrite_expr(ctx, pkg_index, gd.expr, loc)
		rewrite_expr(ctx, pkg_index, gd.link_name_expr, loc)
	}

	for &sd in f.structs {
		for &field in sd.fields {
			rewrite_type(ctx, pkg_index, field.type_expr, loc)
		}
		if sd.align_expr != nil {
			rewrite_expr(ctx, pkg_index, sd.align_expr, loc)
		}
		for &cstr_sd in sd.poly_constraints {
			if cstr_sd != "" {
				if mangled_sd, ok_sd := symbol_lookup_cached(ctx, pkg_index, cstr_sd); ok_sd {
					cstr_sd = mangled_sd
				}
			}
		}
		for def_sd in sd.poly_defaults {
			if def_sd != nil {
				rewrite_expr(ctx, pkg_index, def_sd, loc)
			}
		}
	}

	for &ed in f.enums {
		rewrite_type(ctx, pkg_index, ed.underlying, loc)
		for &ef in ed.fields {
			rewrite_expr(ctx, pkg_index, ef.value, loc)
		}
	}
	for &dd in f.distincts {
		rewrite_type(ctx, pkg_index, dd.underlying, loc)
	}
	for &ptd in f.proc_types {
		rewrite_type(ctx, pkg_index, ptd.type_expr, loc)
	}
	for &ud in f.unions {
		for v in ud.variants {
			rewrite_type(ctx, pkg_index, v, loc)
		}
	}
	for &bd in f.bit_sets {
		rewrite_type(ctx, pkg_index, bd.type_expr, loc)
	}
	for &sd in f.simd_types {
		rewrite_type(ctx, pkg_index, sd.type_expr, loc)
		if sd.when_cond != nil {
			rewrite_expr(ctx, pkg_index, sd.when_cond, loc)
		}
		if sd.when_else != nil {
			rewrite_type(ctx, pkg_index, sd.when_else, loc)
		}
	}
	// Foreign library paths may be constant expressions
	// (`foreign import lib { LIB_PATH }`): they are resolved later against
	// the constant environment, so their references need the same mangling
	// as every other file-scope expression.
	for &fl in f.foreign_libs {
		if fl.spec_expr != nil {
			rewrite_expr(ctx, pkg_index, fl.spec_expr, loc)
		}
	}
}

@(private)
rewrite_when_tag :: proc(ctx: ^Load_Context, pkg_index: int, tag: ^ast.When_Tag, loc: ^File_Loc, seen: ^[dynamic]^ast.Expr) {
	if tag.cond == nil {
		return
	}
	for sc in seen^ {
		if sc == tag.cond {
			return
		}
	}
	append(seen, tag.cond)
	rewrite_expr(ctx, pkg_index, tag.cond, loc)
}

@(private)
rewrite_stmt :: proc(ctx: ^Load_Context, pkg_index: int, s: ^ast.Stmt, loc: ^File_Loc) {
	if s == nil {
		return
	}

	if s.kind == .Using {
		// `using <import alias>`: mark operands naming an import of this
		// file with the target package's mangled prefix and record the
		// package's exported member names on the statement, so the
		// checker can bring the members into scope (the generic rewrite
		// below only handles qualified selectors, not bare aliases).
		operands: [dynamic]^ast.Expr
		defer delete(operands)
		if s.expr != nil {
			append_fast(&operands, s.expr)
		}
		for op in s.exprs {
			if op != s.expr {
				append_fast(&operands, op)
			}
		}
		aliases := aliases_for_file(ctx, pkg_index)
		members: [dynamic]string
		for op in operands {
			if op == nil || op.kind != .Ident || op.pkg != "" || op.name == "" || op.name == "_" {
				continue
			}
			target_idx, alias_ok := aliases[op.name]
			if !alias_ok {
				continue
			}
			target := &ctx.packages[target_idx]
			if target_is_empty(target) {
				continue
			}
			for _, mangled in target.symbols {
				prefix := ""
				for ci in 0 ..< len(mangled) {
					if mangled[ci] == '$' {
						prefix = mangled[:ci + 1]
						break
					}
				}
				if prefix == "" {
					continue
				}
				op.pkg = prefix
				for _, m2 in target.symbols {
					append_fast(&members, m2)
				}
				break
			}
		}
		if len(members) > 0 {
			s.using_members = members[:]
		}
	}
	if s.kind == .Var_Decl && s.name != "" {
		if mangled, ok := package_symbol_lookup(ctx, pkg_index, s.name); ok {
			s.name = mangled
		}
	}
	// Multi-name declarations (`a, b := ...`) and loop variables carry
	// their names in `names`, not `name`: mangle those too, or the
	// shadow declaration stays unmangled while its uses are rewritten
	// to the package symbol's mangled name and resolve to an outer
	// (parameter) binding instead.
	for &nm in s.names {
		if nm != "" && nm != "_" {
			if mangled, ok := package_symbol_lookup(ctx, pkg_index, nm); ok {
				nm = mangled
			}
		}
	}
	if s.switch_var != "" {
		if mangled, ok := package_symbol_lookup(ctx, pkg_index, s.switch_var); ok {
			s.switch_var = mangled
		}
	}

	if s.type_expr != nil { rewrite_type(ctx, pkg_index, s.type_expr, loc) }
	if s.lhs != nil { rewrite_expr(ctx, pkg_index, s.lhs, loc) }
	for le in s.lhs_list {
		rewrite_expr(ctx, pkg_index, le, loc)
	}
	if s.expr != nil { rewrite_expr(ctx, pkg_index, s.expr, loc) }
	for ee in s.exprs {
		rewrite_expr(ctx, pkg_index, ee, loc)
	}
	if s.cond != nil { rewrite_expr(ctx, pkg_index, s.cond, loc) }
	for &cs in s.cases {
		for v in cs.values {
			rewrite_expr(ctx, pkg_index, v, loc)
		}
		for bs in cs.body {
			rewrite_stmt(ctx, pkg_index, bs, loc)
		}
	}

	for child in s.body {
		rewrite_stmt(ctx, pkg_index, child, loc)
	}
	for child in s.else_body {
		rewrite_stmt(ctx, pkg_index, child, loc)
	}
	if s.init != nil {
		rewrite_stmt(ctx, pkg_index, s.init, loc)
	}
	if s.post != nil {
		rewrite_stmt(ctx, pkg_index, s.post, loc)
	}
}

@(private)
builtin_member_name :: proc(member: string) -> string {
	prefix :: "__builtin$"
	buf := make([]u8, len(prefix) + len(member))
	copy(buf, prefix)
	copy(buf[len(prefix):], member)
	return string(buf)
}

@(private)
target_is_empty :: proc(target: ^Package) -> bool {
	// A package served from its interface has no files but is not empty: its
	// symbol table comes from the stored manifest.
	if target.skip_parse {
		return false
	}
	if len(target.files) == 0 {
		return true
	}
	return strings.has_suffix(target.path, "/base/builtin") || strings.has_suffix(target.path, "/base/intrinsics")
}

@(private)
rewrite_expr :: proc(ctx: ^Load_Context, pkg_index: int, e: ^ast.Expr, loc: ^File_Loc) #no_bounds_check {
	if e == nil {
		return
	}

	#partial switch e.kind {
	case .Ident:
		if mangled, ok := symbol_lookup_cached(ctx, pkg_index, e.name); ok {
			e.name = mangled
		}
		if e.type_expr != nil { rewrite_type(ctx, pkg_index, e.type_expr, loc) }
		return

	case .Int_Literal, .Float_Literal, .Char_Literal, .Bool_Literal, .Nil_Literal,
	     .String_Literal, .Imaginary_Literal, .Implicit_Selector,
	     .Caller_Location, .Uninitialized:
		if e.type_expr != nil { rewrite_type(ctx, pkg_index, e.type_expr, loc) }
		return

	case .Unary, .Address_Of, .Deref, .Or_Return, .Or_Break, .Or_Continue, .Spread, .Cast, .Type_Assert:
		if e.left != nil { rewrite_expr(ctx, pkg_index, e.left, loc) }
		if e.type_expr != nil { rewrite_type(ctx, pkg_index, e.type_expr, loc) }
		return

	case .Binary, .Or_Else, .Range_Expr:
		if e.left != nil { rewrite_expr(ctx, pkg_index, e.left, loc) }
		if e.right != nil { rewrite_expr(ctx, pkg_index, e.right, loc) }
		if e.type_expr != nil { rewrite_type(ctx, pkg_index, e.type_expr, loc) }
		return

	case .Ternary:
		if e.left != nil { rewrite_expr(ctx, pkg_index, e.left, loc) }
		if e.right != nil { rewrite_expr(ctx, pkg_index, e.right, loc) }
		if e.low != nil { rewrite_expr(ctx, pkg_index, e.low, loc) }
		if e.type_expr != nil { rewrite_type(ctx, pkg_index, e.type_expr, loc) }
		return

	case .Slice_Expr:
		if e.left != nil { rewrite_expr(ctx, pkg_index, e.left, loc) }
		if e.low != nil { rewrite_expr(ctx, pkg_index, e.low, loc) }
		if e.high != nil { rewrite_expr(ctx, pkg_index, e.high, loc) }
		if e.type_expr != nil { rewrite_type(ctx, pkg_index, e.type_expr, loc) }
		return

	case .Field:
		if e.left != nil && e.left.kind == .Ident {
			if target_idx, alias_ok := aliases_for_file(ctx, pkg_index)[e.left.name]; alias_ok {
				target := &ctx.packages[target_idx]
				if target_is_empty(target) {
					old_left := e.left
					e.kind = .Ident
					e.name = builtin_member_name(e.name)
					e.pkg = ""
					e.left = nil
					ast.destroy_expr(old_left)
					return
				}
				if mangled, member_ok := pkg_symbol_read(ctx, target_idx, e.name); member_ok {
					old_left := e.left
					e.kind = .Ident
					e.name = mangled
					e.pkg = ""
					e.left = nil
					ast.destroy_expr(old_left)
					return
				}
				if target_is_empty(target) {
					old_left := e.left
					e.kind = .Ident
					e.name = builtin_member_name(e.name)
					e.pkg = ""
					e.left = nil
					ast.destroy_expr(old_left)
					return
				}
				append_fast(&ctx.missing_member_positions, e.pos)
			}
		}
		if e.left != nil { rewrite_expr(ctx, pkg_index, e.left, loc) }
		if e.type_expr != nil { rewrite_type(ctx, pkg_index, e.type_expr, loc) }
		return

	case .Call, .Struct_Literal:
		if e.pkg != "" {
			if target_idx, alias_ok := aliases_for_file(ctx, pkg_index)[e.pkg]; alias_ok {
				target := &ctx.packages[target_idx]
				if target_is_empty(target) {
					e.name = builtin_member_name(e.name)
					e.pkg = ""
				} else if mangled, member_ok := pkg_symbol_read(ctx, target_idx, e.name); member_ok {
					e.name = mangled
					e.pkg = ""
				} else if target_is_empty(target) {
					e.name = builtin_member_name(e.name)
					e.pkg = ""
				} else {
					add_at_loc(ctx, loc, e.pos, "package '%s' has no member '%s'", e.pkg, e.name)
					ctx.ok = false
				}
			} else {
				add_at_loc(ctx, loc, e.pos, "unknown package '%s'", e.pkg)
				ctx.ok = false
			}
		} else {
			if mangled, ok := symbol_lookup_cached(ctx, pkg_index, e.name); ok {
				e.name = mangled
			}
		}
	}

	for arg in e.args {
		rewrite_expr(ctx, pkg_index, arg, loc)
	}
	// Key designators of brace literals (`[E]int{ pkg.Member = 1 }`,
	// `map[K]V{ pkg.Key = v }`) are expressions like any other: without this,
	// a package-qualified key keeps its alias and const-eval cannot resolve
	// it. Struct field names are not key exprs (the parser stores them in
	// arg_names), so this cannot mangle a field name.
	for key in e.key_exprs {
		rewrite_expr(ctx, pkg_index, key, loc)
	}
	if e.left != nil { rewrite_expr(ctx, pkg_index, e.left, loc) }
	if e.right != nil { rewrite_expr(ctx, pkg_index, e.right, loc) }
	if e.low != nil { rewrite_expr(ctx, pkg_index, e.low, loc) }
	if e.high != nil { rewrite_expr(ctx, pkg_index, e.high, loc) }
	if e.type_expr != nil { rewrite_type(ctx, pkg_index, e.type_expr, loc) }
}

@(private)
rewrite_type :: proc(ctx: ^Load_Context, pkg_index: int, te: ^ast.Type_Expr, loc: ^File_Loc) {
	if te == nil {
		return
	}
	if type_seen_contains(&ctx.types_seen, te) {
		return
	}
	type_seen_add(&ctx.types_seen, te)

	if te.pkg != "" && te.array_len_name != "" {
		if target_idx, alias_ok := aliases_for_file(ctx, pkg_index)[te.pkg]; alias_ok {
			target := &ctx.packages[target_idx]
			if mangled, member_ok := pkg_symbol_read(ctx, target_idx, te.array_len_name); member_ok {
				te.array_len_name = mangled
			}
			// A package qualifier is fully resolved here (the member name is
			// now the package-local symbol), so the checker no longer needs
			// it. Any other qualifier is a type or value name of this package
			// (`[A.X]int` with a local enum `A`): keep it, or the checker sees
			// a bare member name and cannot tell which type it belongs to.
			te.pkg = ""
		}
	}
	// A member of a kept qualifier (`[A.X]int`, A a local type) is not a
	// top-level symbol: only mangle the length name when no qualifier remains.
	if te.pkg == "" && te.array_len_name != "" && te.array_len_name != "?" && !strings.has_prefix(te.array_len_name, "$") {
		if mangled, ok := symbol_lookup_cached(ctx, pkg_index, te.array_len_name); ok {
			te.array_len_name = mangled
		}
	}
	if te.bitset_underlying_te != nil {
		rewrite_type(ctx, pkg_index, te.bitset_underlying_te, loc)
	}
	if te.bitset_underlying != "" && !strings.has_prefix(te.bitset_underlying, "__builtin$") && !strings.has_prefix(te.bitset_underlying, "$") {
		if mangled, ok := symbol_lookup_cached(ctx, pkg_index, te.bitset_underlying); ok {
			te.bitset_underlying = mangled
		}
	}
	if te.anon_bit_backing != nil {
		rewrite_type(ctx, pkg_index, te.anon_bit_backing, loc)
	}
	for w_expr in te.anon_bit_sizes {
		if w_expr != nil { rewrite_expr(ctx, pkg_index, w_expr, loc) }
	}
	if te.kind == .Named {
		if te.pkg != "" {
			if target_idx, alias_ok := aliases_for_file(ctx, pkg_index)[te.pkg]; alias_ok {
				target := &ctx.packages[target_idx]
				if target_is_empty(target) {
					te.name = builtin_member_name(te.name)
					te.pkg = ""
				} else if mangled, member_ok := pkg_symbol_read(ctx, target_idx, te.name); member_ok {
					te.name = mangled
					te.pkg = ""
				} else if target_is_empty(target) {
					te.name = builtin_member_name(te.name)
					te.pkg = ""
				} else {
					add_at_loc(ctx, loc, te.pos, "package '%s' has no member '%s'", te.pkg, te.name)
					ctx.ok = false
				}
			} else {
				// Unknown qualifier: may be a value expression (e.g. size_of(field))
				// misparsed as a type; leave for the checker to resolve.
			}
		} else {
			if mangled, ok := symbol_lookup_cached(ctx, pkg_index, te.name); ok {
				te.name = mangled
			}
		}
		for ta in te.type_args {
			rewrite_type(ctx, pkg_index, ta, loc)
		}
		return
	}
	if te.kind == .Pointer || te.kind == .Slice || te.kind == .Multi_Pointer {
		if te.elem != nil { rewrite_type(ctx, pkg_index, te.elem, loc) }
		return
	}

	if te.elem != nil {
		rewrite_type(ctx, pkg_index, te.elem, loc)
	}
	if te.key_elem != nil {
		key_te_rw := te.key_elem
		for key_depth_rw in 0 ..< 6 {
			if key_te_rw == nil { break }
			if key_te_rw.kind == .Named && key_te_rw.pkg == "" {
				if mangled_rw, ok_rw := symbol_lookup_cached(ctx, pkg_index, key_te_rw.name); ok_rw {
					key_te_rw.name = mangled_rw
				}
				break
			}
			if key_te_rw.kind == .Named && key_te_rw.pkg != "" {
				if tidx_rw, alias_ok_rw := aliases_for_file(ctx, pkg_index)[key_te_rw.pkg]; alias_ok_rw {
					if mangled_rw2, ok_rw2 := pkg_symbol_read(ctx, tidx_rw, key_te_rw.name); ok_rw2 {
						key_te_rw.name = mangled_rw2
						key_te_rw.pkg = ""
					}
				}
				break
			}
			if key_te_rw.kind == .Map && key_te_rw.key_elem != nil {
				key_te_rw = key_te_rw.key_elem
				continue
			}
			key_te_rw = key_te_rw.elem
		}
	}
	for ta in te.type_args {
		rewrite_type(ctx, pkg_index, ta, loc)
	}
	for &param in te.proc_params {
		if param.type_expr != nil { rewrite_type(ctx, pkg_index, param.type_expr, loc) }
		if param.default_expr != nil { rewrite_expr(ctx, pkg_index, param.default_expr, loc) }
	}
	for &ret in te.proc_returns {
		rewrite_type(ctx, pkg_index, ret.type_expr, loc)
	}
	for &fld in te.anon_fields {
		rewrite_type(ctx, pkg_index, fld.type_expr, loc)
	}
	for tv in te.anon_variants {
		rewrite_type(ctx, pkg_index, tv, loc)
	}
	if te.array_index_type != nil { rewrite_type(ctx, pkg_index, te.array_index_type, loc) }
	if te.bitset_lower_expr != nil { rewrite_expr(ctx, pkg_index, te.bitset_lower_expr, loc) }
	if te.bitset_upper_expr != nil { rewrite_expr(ctx, pkg_index, te.bitset_upper_expr, loc) }
	if te.array_len_expr != nil { rewrite_expr(ctx, pkg_index, te.array_len_expr, loc) }
	if te.mat_cols_expr != nil { rewrite_expr(ctx, pkg_index, te.mat_cols_expr, loc) }
	if te.const_expr != nil { rewrite_expr(ctx, pkg_index, te.const_expr, loc) }
}

@(private)
incremental_symbol_lookup :: proc(rc: ^Rewriting_Context, name: string) -> (string, bool) {
	if name == "_" {
		return "", false
	}
	mu := sym_mu(0)
	sync.lock(mu)
	defer sync.unlock(mu)
	p0 := &rc.packages[0]
	if p0.scoped_names != nil && p0.scoped_names[name] {
		key := fmt.aprintf("%s\x01%d", name, 0)
		defer delete(key)
		if mangled, ok := p0.symbols[key]; ok {
			return mangled, true
		}
	}
	if v, ok := p0.symbols[name]; ok {
		return v, ok
	}
	if v, ok := p0.private_symbols[name]; ok {
		return v, ok
	}
	return "", false
}

@(private)
incremental_rewrite_expr :: proc(ctx: ^Load_Context, e: ^ast.Expr, loc: ^File_Loc) {
	if e == nil {
		return
	}
	#partial switch e.kind {
	case .Ident:
		if mangled, ok := incremental_symbol_lookup(&ctx.incremental_rc^, e.name); ok {
			e.name = mangled
		}
	case .Field:
		if e.left != nil && e.left.kind == .Ident {
			if target_idx, alias_ok := ctx.packages[0].aliases[e.left.name]; alias_ok {
				target := &ctx.packages[target_idx]
				if target_is_empty(target) {
					old_left := e.left
					e.kind = .Ident
					e.name = builtin_member_name(e.name)
					e.pkg = ""
					e.left = nil
					ast.destroy_expr(old_left)
					return
				}
				if mangled, member_ok := pkg_symbol_read(ctx, target_idx, e.name); member_ok {
					old_left := e.left
					e.kind = .Ident
					e.name = mangled
					e.pkg = ""
					e.left = nil
					ast.destroy_expr(old_left)
					return
				}
				append_fast(&ctx.missing_member_positions, e.pos)
			}
		}
	case .Call, .Struct_Literal:
		if e.pkg != "" {
			if target_idx, alias_ok := ctx.packages[0].aliases[e.pkg]; alias_ok {
				target := &ctx.packages[target_idx]
				if target_is_empty(target) {
					e.name = builtin_member_name(e.name)
					e.pkg = ""
				} else if mangled, member_ok := pkg_symbol_read(ctx, target_idx, e.name); member_ok {
					e.name = mangled
					e.pkg = ""
				} else {
					add_at_loc(ctx, loc, e.pos, "package '%s' has no member '%s'", e.pkg, e.name)
					ctx.ok = false
				}
			} else {
				add_at_loc(ctx, loc, e.pos, "unknown package '%s'", e.pkg)
				ctx.ok = false
			}
		} else {
			if mangled, ok := incremental_symbol_lookup(&ctx.incremental_rc^, e.name); ok {
				e.name = mangled
			}
		}
	}
	for arg in e.args {
		incremental_rewrite_expr(ctx, arg, loc)
	}
	incremental_rewrite_expr(ctx, e.left, loc)
	incremental_rewrite_expr(ctx, e.right, loc)
	incremental_rewrite_expr(ctx, e.low, loc)
	incremental_rewrite_expr(ctx, e.high, loc)
	if e.type_expr != nil {
		// Reuse the normal type rewriter by constructing a temporary package view.
		rewrite_type(ctx, 0, e.type_expr, loc)
	}
}

@(private)
incremental_mangle_file :: proc(ctx: ^Load_Context, f: ^ast.File, pkg_index: int, file_index: int) {
	pkg := &ctx.packages[pkg_index]
	lookup_decl :: proc(pkg2: ^Package, name: string, privacy: ast.Privacy, fi2: int) -> (string, bool) {
		switch privacy {
		case .File:
			return pkg2.symbols[scoped_symbol_key(name, fi2)]
		case .Package:
			return pkg2.private_symbols[name]
		case .Public:
		}
		return pkg2.symbols[name]
	}
	for &pd in f.procs {
		if mangled, ok := lookup_decl(pkg, pd.name, pd.privacy, file_index); ok { pd.name = mangled }
	}
	for &pgd in f.proc_groups {
		if mangled, ok := lookup_decl(pkg, pgd.name, pgd.privacy, file_index); ok { pgd.name = mangled }
		for &member in pgd.members {
			if mangled, ok := package_symbol_lookup(ctx, pkg_index, member); ok { member = mangled }
		}
	}
	for &cd in f.consts {
		if mangled, ok := lookup_decl(pkg, cd.name, cd.privacy, file_index); ok { cd.name = mangled }
	}
	for &gd in f.globals {
		if mangled, ok := lookup_decl(pkg, gd.name, gd.privacy, file_index); ok { gd.name = mangled }
	}
	for &sd in f.structs {
		if mangled, ok := lookup_decl(pkg, sd.name, sd.privacy, file_index); ok { sd.name = mangled }
	}
	for &ed in f.enums {
		if mangled, ok := lookup_decl(pkg, ed.name, ed.privacy, file_index); ok { ed.name = mangled }
	}
	for &dd in f.distincts {
		if mangled, ok := lookup_decl(pkg, dd.name, dd.privacy, file_index); ok { dd.name = mangled }
	}
	for &ptd in f.proc_types {
		if mangled, ok := lookup_decl(pkg, ptd.name, ptd.privacy, file_index); ok { ptd.name = mangled }
	}
	for &ud in f.unions {
		if mangled, ok := lookup_decl(pkg, ud.name, ud.privacy, file_index); ok { ud.name = mangled }
	}
	for &bd in f.bit_sets {
		if mangled, ok := lookup_decl(pkg, bd.name, bd.privacy, file_index); ok { bd.name = mangled }
	}
	for &sd in f.simd_types {
		if mangled, ok := lookup_decl(pkg, sd.name, sd.privacy, file_index); ok { sd.name = mangled }
	}
}

// Rewrites a freshly parsed main source file using the symbol tables captured
// from the original package load. Used by the incremental compilation daemon.
rewrite_incremental_file :: proc(rc: ^Rewriting_Context, f: ^ast.File, file_path: string, text: string, diags: ^diag.List) -> bool {
	if rc == nil || f == nil || len(rc.packages) == 0 {
		return true
	}
	tmp_ctx: Load_Context
	tmp_ctx.diags = diags
	tmp_ctx.ok = true
	tmp_ctx.incremental_rc = rc
	defer type_seen_destroy(&tmp_ctx.types_seen)
	tmp_ctx.packages = make([dynamic]Package, len(rc.packages))
	defer delete(tmp_ctx.packages)
	for rp, i in rc.packages {
		pkg := &tmp_ctx.packages[i]
		pkg.symbols = rp.symbols
		pkg.private_symbols = rp.private_symbols
		pkg.scoped_names = rp.scoped_names
		pkg.path = "/base/builtin" if rp.is_empty else "/pkg"
		pkg.aliases = rp.aliases
		pkg.file_aliases = rp.file_aliases
		if !rp.is_empty {
			pkg.files = make([dynamic]^ast.File, 1)
		}
	}
	// The file occupies its real index so per-file alias tables resolve.
	tmp_ctx.packages[0].files[0] = f
	tmp_ctx.rewrite_file_idx = 0
	loc := new(File_Loc)
	loc.path = file_path
	loc.text = text
	defer {
		delete(loc.path)
		delete(loc.line_starts)
		free(loc)
	}
	for &pd in f.procs {
		for &param in pd.params {
			if param.name != "" && param.name != "_" {
				if mangled, ok := incremental_symbol_lookup(rc, param.name); ok {
					param.name = mangled
				}
			}
			if param.type_expr != nil { rewrite_type(&tmp_ctx, 0, param.type_expr, loc) }
			if param.default_expr != nil { incremental_rewrite_expr(&tmp_ctx, param.default_expr, loc) }
		}
		if pd.return_type != nil { rewrite_type(&tmp_ctx, 0, pd.return_type, loc) }
		for &ret in pd.returns {
			if ret.type_expr != nil { rewrite_type(&tmp_ctx, 0, ret.type_expr, loc) }
		}
		if pd.where_expr != nil { incremental_rewrite_expr(&tmp_ctx, pd.where_expr, loc) }
		if pd.link_name_expr != nil { incremental_rewrite_expr(&tmp_ctx, pd.link_name_expr, loc) }
		for stmt in pd.body {
			// Reuse rewrite_stmt by temporarily routing through it; it uses ctx.packages[0]
			// and symbol_lookup, which reads the copied main package symbols.
			rewrite_stmt(&tmp_ctx, 0, stmt, loc)
		}
	}
	{
		seen_when_conds := make([dynamic]^ast.Expr, 0, 4)
		defer delete(seen_when_conds)
		for &cd in f.consts {
			if cd.type_expr != nil { rewrite_type(&tmp_ctx, 0, cd.type_expr, loc) }
			if cd.expr != nil { incremental_rewrite_expr(&tmp_ctx, cd.expr, loc) }
			if cd.when_cond != nil {
				seen := false
				for sc in seen_when_conds {
					if sc == cd.when_cond { seen = true; break }
				}
				if !seen {
					append_fast(&seen_when_conds, cd.when_cond)
					incremental_rewrite_expr(&tmp_ctx, cd.when_cond, loc)
				}
			}
		}
	}
	for &gd in f.globals {
		if gd.type_expr != nil { rewrite_type(&tmp_ctx, 0, gd.type_expr, loc) }
		if gd.expr != nil { incremental_rewrite_expr(&tmp_ctx, gd.expr, loc) }
		if gd.link_name_expr != nil { incremental_rewrite_expr(&tmp_ctx, gd.link_name_expr, loc) }
	}
	for &sd in f.structs {
		for &field in sd.fields {
			if field.type_expr != nil { rewrite_type(&tmp_ctx, 0, field.type_expr, loc) }
		}
		if sd.align_expr != nil { incremental_rewrite_expr(&tmp_ctx, sd.align_expr, loc) }
		for def_sd in sd.poly_defaults {
			if def_sd != nil { incremental_rewrite_expr(&tmp_ctx, def_sd, loc) }
		}
	}
	for &ed in f.enums {
		if ed.underlying != nil { rewrite_type(&tmp_ctx, 0, ed.underlying, loc) }
		for &ef in ed.fields {
			if ef.value != nil { incremental_rewrite_expr(&tmp_ctx, ef.value, loc) }
		}
	}
	for &dd in f.distincts {
		rewrite_type(&tmp_ctx, 0, dd.underlying, loc)
	}
	for &ptd in f.proc_types {
		rewrite_type(&tmp_ctx, 0, ptd.type_expr, loc)
	}
	for &ud in f.unions {
		for v in ud.variants {
			rewrite_type(&tmp_ctx, 0, v, loc)
		}
	}
	for &bd in f.bit_sets {
		rewrite_type(&tmp_ctx, 0, bd.type_expr, loc)
	}
	for &sd in f.simd_types {
		rewrite_type(&tmp_ctx, 0, sd.type_expr, loc)
	}
	incremental_mangle_file(&tmp_ctx, f, 0, 0)
	return tmp_ctx.ok
}

// Rewrites a re-parsed imported source file after a dependency edit, using the
// package tables retained in the daemon's rewriting context. The file must be
// the one the original load had at (pkg_index, file_index): per-file import
// aliases and file-private scoped names are resolved by that index, and the
// declaration names are mangled exactly like the load did.
rewrite_incremental_dep_file :: proc(rc: ^Rewriting_Context, f: ^ast.File, pkg_index, file_index: int, file_path, text: string, diags: ^diag.List) -> bool {
	if rc == nil || f == nil || len(rc.packages) == 0 || pkg_index < 0 || pkg_index >= len(rc.packages) {
		return false
	}
	tmp_ctx: Load_Context
	tmp_ctx.diags = diags
	tmp_ctx.ok = true
	tmp_ctx.incremental_rc = rc
	defer type_seen_destroy(&tmp_ctx.types_seen)
	tmp_ctx.packages = make([dynamic]Package, len(rc.packages))
	defer {
		for &p in tmp_ctx.packages {
			delete(p.files)
		}
		delete(tmp_ctx.packages)
	}
	for rp, i in rc.packages {
		pkg := &tmp_ctx.packages[i]
		pkg.symbols = rp.symbols
		pkg.private_symbols = rp.private_symbols
		pkg.scoped_names = rp.scoped_names
		pkg.path = "/base/builtin" if rp.is_empty else rp.path
		pkg.aliases = rp.aliases
		pkg.file_aliases = rp.file_aliases
		if !rp.is_empty {
			pkg.files = make([dynamic]^ast.File, 1)
		}
	}
	tmp_pkg := &tmp_ctx.packages[pkg_index]
	delete(tmp_pkg.files)
	tmp_pkg.files = make([dynamic]^ast.File, file_index + 1)
	tmp_pkg.files[file_index] = f
	tmp_ctx.rewrite_file_idx = file_index
	loc := new(File_Loc)
	loc.path = strings.clone(file_path, context.allocator)
	loc.text = text
	defer {
		delete(loc.path)
		delete(loc.line_starts)
		free(loc)
	}
	rewrite_file(&tmp_ctx, pkg_index, f, loc)
	if len(tmp_ctx.missing_member_positions) > 0 {
		// A qualified member that did not resolve: the flattened program's
		// missing-member list cannot be updated for an imported file, so the
		// caller must fall back.
		delete(tmp_ctx.missing_member_positions)
		return false
	}
	incremental_mangle_file(&tmp_ctx, f, pkg_index, file_index)
	return tmp_ctx.ok
}

// reparse_incremental_file parses one source file on its own exactly like the
// package loader does (same lexer/parser and lowering seed), for the daemon's
// dependency-edit path. The caller owns the returned AST; its string data
// points into `text`, which must outlive it.
reparse_incremental_file :: proc(path, text: string, defined_names, type_names, value_names: map[string]bool, nested_seed: int, diags: ^diag.List) -> (f: ^ast.File, ok: bool) {
	src: source.File
	source.file_init(&src, path, text)
	tokens := lexer2.lex_all(&src, diags)
	if len(diags.items) > 0 {
		delete(tokens)
		return nil, false
	}
	p2file := new(parser2.File)
	p2ok: bool
	p2file^, p2ok = parser2.parse_official(&src, tokens, diags, false)
	delete(tokens)
	if !p2ok {
		parser2.destroy_file(p2file)
		free(p2file)
		return nil, false
	}
	f, ok = parser2.lower_file(p2file, &src, diags, defined_names, nested_seed, type_names, value_names, nil)
	parser2.destroy_file(p2file)
	free(p2file)
	delete(src.line_starts)
	src.line_starts = nil
	return f, ok && f != nil && len(diags.items) == 0
}

// file_nested_seed is the lowering seed of one package file: declarations of
// different files must never share nested-declaration identities.
file_nested_seed :: proc(pkg_path: string, file_index: int) -> int {
	return nested_seed_for_path(pkg_path, file_index)
}

Rewrite_Task :: struct {
	pkg_index: int,
	f:         ^ast.File,
	loc:       ^File_Loc,
}

Rewrite_Worker_State :: struct {
	ok:      bool,
	diags:   diag.List,
	missing: [dynamic]int,
	// Mangle chunks allocated by this worker (headers only; the bytes live
	// in the worker arena and are never freed individually).
	owned_mangle: [dynamic][]u8,
	// A deferred body needs the package tables after load_program returns.
	lazy_retained: bool,
}

Rewrite_Worker_Job :: struct {
	base_ctx:      ^Load_Context,
	tasks:         []Rewrite_Task,
	worker_id:     int,
	worker_count:  int,
	state:         ^Rewrite_Worker_State,
}

@(private)
rewrite_worker_run :: proc(job: ^Rewrite_Worker_Job) {
	wc := job.base_ctx^
	wc.rewrite_file_idx = -1
	// Private memo per worker: the context copy shares the base cache
	// pointer, and concurrent unsynchronized writes to it would race.
	wc.sym_cache = new([1024]Sym_Cache)
	defer free(wc.sym_cache)

	wc.missing_member_positions = nil
	wc.ok = true
	// Privatize state the context copy would otherwise share with the other
	// workers: the mangle chunk bump region and its owned list (concurrent
	// bump allocation / list appends corrupt the heap), the types_seen
	// dedupe set (concurrent inserts into shared slots), and spec_cache
	// (concurrent map writes). Symbol tables are shared but mutex-guarded.
	wc.mangle_chunk = nil
	wc.mangle_used = 0
	wc.owned_mangle_bytes = {}
	wc.types_seen = {}
	if wc.spec_cache != nil {
		cloned := make(map[string]string, len(wc.spec_cache))
		for k_sc, v_sc in wc.spec_cache {
			cloned[k_sc] = v_sc
		}
		wc.spec_cache = cloned
	}
	local_diags: diag.List
	wc.diags = &local_diags
	for ti := job.worker_id; ti < len(job.tasks); ti += job.worker_count {
		task := job.tasks[ti]
		rewrite_file(&wc, task.pkg_index, task.f, task.loc)
	}
	st := job.state
	st.ok = wc.ok
	st.diags = local_diags
	st.missing = wc.missing_member_positions
	st.lazy_retained = wc.lazy_retained
	st.owned_mangle = wc.owned_mangle_bytes
	wc.owned_mangle_bytes = {}
	type_seen_destroy(&wc.types_seen)
}

@(private)
rewrite_worker_entry :: proc "c" (arg: rawptr) -> rawptr {
	context = runtime.default_context()
	ar := new(arena.Arena)
	context.allocator = arena.allocator(ar)
	rewrite_worker_run(cast(^Rewrite_Worker_Job)arg)
	return nil
}

@(private)
rewrite_all_files :: proc(ctx: ^Load_Context) {
	tasks := make([dynamic]Rewrite_Task, 0, 256)
	defer delete(tasks)
	for i in 0 ..< len(ctx.packages) {
		for f in ctx.packages[i].files {
			if f == nil {
				continue
			}
			append_fast(&tasks, Rewrite_Task{pkg_index = i, f = f, loc = file_loc_of(ctx, f)})
		}
	}
	n_tasks := len(tasks)
	if n_tasks == 0 {
		return
	}
	n_workers := 1
	if n_tasks > 1 {
		n_workers = 8
		if n_workers > n_tasks {
			n_workers = n_tasks
		}
	}
	threads := make([]u64, n_workers - 1 if n_workers > 1 else 0)
	defer delete(threads)
	created := make([]bool, n_workers - 1 if n_workers > 1 else 0)
	defer delete(created)
	states := make([]Rewrite_Worker_State, n_workers)
	defer delete(states)
	jobs := make([]Rewrite_Worker_Job, n_workers)
	defer delete(jobs)
	n_threads := n_workers - 1
	for wi in 0 ..< n_threads {
		worker_id := wi + 1
		jobs[worker_id] = Rewrite_Worker_Job{
			base_ctx = ctx,
			tasks = tasks[:],
			worker_id = worker_id,
			worker_count = n_workers,
			state = &states[worker_id],
		}
		rc := pthread_create(&threads[wi], nil, rewrite_worker_entry, &jobs[worker_id])
		if rc == 0 {
			created[wi] = true
		} else {
			rewrite_worker_entry(&jobs[worker_id])
		}
	}
	jobs[0] = Rewrite_Worker_Job{
		base_ctx = ctx,
		tasks = tasks[:],
		worker_id = 0,
		worker_count = n_workers,
		state = &states[0],
	}
	rewrite_worker_run(&jobs[0])
	for wi in 0 ..< n_threads {
		if created[wi] {
			pthread_join(threads[wi], nil)
		}
	}
	for wi in 0 ..< n_workers {
		st := &states[wi]
		if !st.ok {
			ctx.ok = false
		}
		for item in st.diags.items {
			append_fast(&ctx.diags.items, item)
		}
		delete(st.diags.items)
		for mp in st.missing {
			append_fast(&ctx.missing_member_positions, mp)
		}
		delete(st.missing)
		if st.lazy_retained {
			ctx.lazy_retained = true
		}
		for chunk in st.owned_mangle {
			append_fast(&ctx.owned_mangle_bytes, chunk)
		}
		delete(st.owned_mangle)
	}
}

@(private)
merge_into_main :: proc(ctx: ^Load_Context) #no_bounds_check {
	if len(ctx.missing_member_positions) > 0 {
		ctx.main_file.missing_member_nodes = ctx.missing_member_positions[:]
		ctx.missing_member_positions = nil
	}
	main := ctx.main_file
	n := len(ctx.packages)

	total_procs := len(main.procs)
	total_groups := len(main.proc_groups)
	total_consts := len(main.consts)
	total_globals := len(main.globals)
	total_structs := len(main.structs)
	total_enums := len(main.enums)
	total_distincts := len(main.distincts)
	total_proc_types := len(main.proc_types)
	total_unions := len(main.unions)
	total_bit_sets := len(main.bit_sets)
	total_simd_types := len(main.simd_types)
	total_foreign := len(main.foreign_libs)
	total_imports := len(main.imports)
	total_stmts := len(main.stmts_owned)
	total_types := len(main.types_owned)
	total_bytes := len(main.owned_bytes)

	for i in 0 ..< n {
		files_i := ctx.packages[i].files
		start := 1 if i == 0 else 0
		for fi in start ..< len(files_i) {
			f := files_i[fi]
			if f == nil {
				continue
			}
			total_procs += len(f.procs)
			total_groups += len(f.proc_groups)
			total_consts += len(f.consts)
			total_globals += len(f.globals)
			total_structs += len(f.structs)
			total_enums += len(f.enums)
			total_distincts += len(f.distincts)
			total_proc_types += len(f.proc_types)
			total_unions += len(f.unions)
			total_bit_sets += len(f.bit_sets)
			total_simd_types += len(f.simd_types)
			total_foreign += len(f.foreign_libs)
			total_imports += len(f.imports)
			total_stmts += len(f.stmts_owned)
			total_types += len(f.types_owned)
			total_bytes += len(f.owned_bytes)
		}
	}

	new_procs := make([]ast.Proc, total_procs)
	new_groups := make([]ast.Proc_Group_Decl, total_groups)
	new_consts := make([]ast.Const_Decl, total_consts)
	new_globals := make([]ast.Global_Decl, total_globals)
	new_structs := make([]ast.Struct_Decl, total_structs)
	new_enums := make([]ast.Enum_Decl, total_enums)
	new_distincts := make([]ast.Distinct_Decl, total_distincts)
	new_proc_types := make([]ast.Proc_Type_Decl, total_proc_types)
	new_unions := make([]ast.Union_Decl, total_unions)
	new_bit_sets := make([]ast.Bit_Set_Decl, total_bit_sets)
	new_simd_types := make([]ast.Simd_Decl, total_simd_types)
	new_foreign := make([]ast.Foreign_Lib, total_foreign)
	new_imports := make([]ast.Import_Decl, total_imports)
	new_stmts := make([]^ast.Stmt, total_stmts)
	new_types := make([]^ast.Type_Expr, total_types)
	new_bytes := make([][]u8, total_bytes)

	pi := 0
	gi2 := 0
	ci := 0
	gi := 0
	si := 0
	ei := 0
	di := 0
	pti := 0
	ui := 0
	bsi := 0
	sdi := 0
	fi := 0
	ii := 0
	stmi := 0
	ti := 0
	bi := 0

	for pd in main.procs {
		cp := pd
		cp.source_id = 1
		new_procs[pi] = cp
		pi += 1
	}
	for pgd in main.proc_groups {
		new_groups[gi2] = pgd
		gi2 += 1
	}
	for cd in main.consts {
		cc := cd
		cc.source_id = 1
		new_consts[ci] = cc
		ci += 1
	}
	for gd in main.globals {
		new_globals[gi] = gd
		gi += 1
	}
	for sd in main.structs {
		cs := sd
		cs.source_id = 1
		new_structs[si] = cs
		si += 1
	}
	for ed in main.enums {
		new_enums[ei] = ed
		ei += 1
	}
	for dd in main.distincts {
		new_distincts[di] = dd
		di += 1
	}
	for ptd in main.proc_types {
		new_proc_types[pti] = ptd
		pti += 1
	}
	for ud in main.unions {
		new_unions[ui] = ud
		ui += 1
	}
	for bd in main.bit_sets {
		new_bit_sets[bsi] = bd
		bsi += 1
	}
	for sd in main.simd_types {
		new_simd_types[sdi] = sd
		sdi += 1
	}
	for fl in main.foreign_libs {
		new_foreign[fi] = fl
		fi += 1
	}
	for im in main.imports {
		new_imports[ii] = im
		ii += 1
	}
	for s in main.stmts_owned {
		new_stmts[stmi] = s
		stmi += 1
	}
	for t in main.types_owned {
		new_types[ti] = t
		ti += 1
	}
	for b in main.owned_bytes {
		new_bytes[bi] = b
		bi += 1
	}

	// One source id per parsed File: positions are file-relative, and the
	// checker compares declaration ranges (nested-declaration ownership)
	// only within the same source file. Merged declarations keep theirs.
	// Package 0's files beyond the main file (a directory entry) are merged
	// like imported files; the main file keeps source id 1.
	//
	// The same numbering fills the source map the diagnostics are rendered
	// against: a diagnostic carries only a file-relative byte offset, so the
	// source id stamped next to it is what turns that offset into an exact
	// file:line:col. Entry files are not read by the loader (the driver
	// parses them), so their entries in the map are filled by the driver.
	next_src_id: u32 = 2
	src_table: [dynamic]diag.Source_File
	for i in 0 ..< n {
		files_i := ctx.packages[i].files
		start := 1 if i == 0 else 0
		for fi_m in start ..< len(files_i) {
			f := files_i[fi_m]
			if f == nil {
				continue
			}
			src_id := next_src_id
			next_src_id += 1
			if int(src_id) >= len(src_table) {
				resize(&src_table, int(src_id) + 1)
			}
			if loc := file_loc_of(ctx, f); loc != nil {
				src_table[src_id] = diag.Source_File{path = strings.clone(loc.path, context.allocator), text = loc.text}
			}
			for pd in f.procs {
				cp := pd
				cp.source_id = src_id
				new_procs[pi] = cp
				pi += 1
			}
			for pgd in f.proc_groups {
				new_groups[gi2] = pgd
				gi2 += 1
			}
			for cd in f.consts {
				cc := cd
				cc.source_id = src_id
				new_consts[ci] = cc
				ci += 1
			}
			for gd in f.globals {
				new_globals[gi] = gd
				gi += 1
			}
			for sd in f.structs {
				cs := sd
				cs.source_id = src_id
				new_structs[si] = cs
				si += 1
			}
			for ed in f.enums {
				new_enums[ei] = ed
				ei += 1
			}
			for dd in f.distincts {
				new_distincts[di] = dd
				di += 1
			}
			for ptd in f.proc_types {
				new_proc_types[pti] = ptd
				pti += 1
			}
			for ud in f.unions {
				new_unions[ui] = ud
				ui += 1
			}
			for bd in f.bit_sets {
				new_bit_sets[bsi] = bd
				bsi += 1
			}
			for sd in f.simd_types {
				new_simd_types[sdi] = sd
				sdi += 1
			}
			for fl in f.foreign_libs {
				new_foreign[fi] = fl
				fi += 1
			}
			for im in f.imports {
				new_imports[ii] = im
				ii += 1
			}
			for s in f.stmts_owned {
				new_stmts[stmi] = s
				stmi += 1
			}
			for t in f.types_owned {
				new_types[ti] = t
				ti += 1
			}
			for b in f.owned_bytes {
				new_bytes[bi] = b
				bi += 1
			}
		}
	}

	if main.procs != nil {
		delete(main.procs)
	}
	if main.consts != nil {
		delete(main.consts)
	}
	if main.globals != nil {
		delete(main.globals)
	}
	if main.structs != nil {
		delete(main.structs)
	}
	if main.enums != nil {
		delete(main.enums)
	}
	if main.distincts != nil {
		delete(main.distincts)
	}
	if main.proc_types != nil {
		delete(main.proc_types)
	}
	if main.unions != nil {
		delete(main.unions)
	}
	if main.bit_sets != nil {
		delete(main.bit_sets)
	}
	if main.simd_types != nil {
		delete(main.simd_types)
	}
	if main.proc_groups != nil {
		delete(main.proc_groups)
	}
	if main.foreign_libs != nil {
		delete(main.foreign_libs)
	}
	if main.imports != nil {
		delete(main.imports)
	}
	if main.stmts_owned != nil {
		delete(main.stmts_owned)
	}
	if main.types_owned != nil {
		delete(main.types_owned)
	}
	if main.owned_bytes != nil {
		delete(main.owned_bytes)
	}

	main.procs = new_procs
	main.proc_groups = new_groups
	main.consts = new_consts
	main.globals = new_globals
	main.structs = new_structs
	main.enums = new_enums
	main.distincts = new_distincts
	main.proc_types = new_proc_types
	main.unions = new_unions
	main.bit_sets = new_bit_sets
	main.simd_types = new_simd_types
	main.foreign_libs = new_foreign
	main.imports = new_imports
	main.stmts_owned = new_stmts
	main.types_owned = new_types
	main.owned_bytes = new_bytes

	for i := 0; i < n; i += 1 {
		files_i := ctx.packages[i].files
		start := 1 if i == 0 else 0
		for fi_m := start; fi_m < len(files_i); fi_m += 1 {
			f := files_i[fi_m]
			if f == nil {
				continue
			}
			// Nested data has been moved into main; drop only the old slice
			// backing arrays so destroy_file will not free moved data twice.
			if f.procs != nil {
				delete(f.procs)
				f.procs = nil
			}
			if f.proc_groups != nil {
				delete(f.proc_groups)
				f.proc_groups = nil
			}
			if f.consts != nil {
				delete(f.consts)
				f.consts = nil
			}
			if f.globals != nil {
				delete(f.globals)
				f.globals = nil
			}
			if f.structs != nil {
				delete(f.structs)
				f.structs = nil
			}
			if f.enums != nil {
				delete(f.enums)
				f.enums = nil
			}
			if f.distincts != nil {
				delete(f.distincts)
				f.distincts = nil
			}
			if f.proc_types != nil {
				delete(f.proc_types)
				f.proc_types = nil
			}
			if f.unions != nil {
				delete(f.unions)
				f.unions = nil
			}
			if f.bit_sets != nil {
				delete(f.bit_sets)
				f.bit_sets = nil
			}
			if f.simd_types != nil {
				delete(f.simd_types)
				f.simd_types = nil
			}
			if f.foreign_libs != nil {
				delete(f.foreign_libs)
				f.foreign_libs = nil
			}
			if f.imports != nil {
				delete(f.imports)
				f.imports = nil
			}
			if f.stmts_owned != nil {
				delete(f.stmts_owned)
				f.stmts_owned = nil
			}
			if f.types_owned != nil {
				delete(f.types_owned)
				f.types_owned = nil
			}
			if f.owned_bytes != nil {
				delete(f.owned_bytes)
				f.owned_bytes = nil
			}
			ast.destroy_file(f)
			f = nil
		}
	}
	// Hand the source map to the diagnostic list it describes. Entry files
	// (ids 1..len(entry.files)) stay empty here: the driver fills them.
	if ctx.diags != nil {
		diag.source_map_destroy(&ctx.diags.sources)
		ctx.diags.sources.files = src_table[:]
	}
}
