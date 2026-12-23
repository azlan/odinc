package driver

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "base:runtime"
import src "../source"
import arena "../arena"
import "../diag"
import "../lexer2"
import "../parser2"
import "../ast"
import "../sema"
import "../packages"
import "../checked"
import "../sandbox"
import "../types"
import ir "../ir"
import x64 "../backend/x64"
import llvm "../backend/llvm"
import linker "../linker"

// Llvm_Mode selects the optional LLVM backend path. Off is the default and
// keeps the normal pipeline untouched; Dump only writes the .ll text (no
// external tool needed); Compile also invokes clang to produce the binary.
Llvm_Mode :: enum u8 {
	Off,
	Dump,
	Compile,
}

// no_entry_point is -no-entry-point: the checker does not require a "main"
// procedure (checking a library package). Kept here too because it is part of
// the build identity (compiler_fingerprint).
no_entry_point: bool

set_no_entry_point :: proc(active: bool) {
	no_entry_point = active
	sema.set_no_entry_point(active)
}

// Build_Mode is the requested output kind (-build-mode:). Dynamic_Library is
// the official "dll"/"shared"/"dynamic" mode: an ET_DYN shared object with
// exported @(export) symbols and no entry point.
Build_Mode :: enum {
	Executable,
	Dynamic_Library,
}

build_mode: Build_Mode

// no_rpath is -no-rpath: do not add the default $ORIGIN DT_RUNPATH.
no_rpath: bool

set_no_rpath :: proc(active: bool) {
	no_rpath = active
}

set_build_mode :: proc(mode: Build_Mode) {
	build_mode = mode
	sema.set_dynamic_library(mode == .Dynamic_Library)
}

// lazy_bodies defers procedure bodies to on-demand parsing under parser2
// (see src/parser2/lazy.odin).
lazy_bodies: bool

// lazy_bodies_requested is the -lazy-bodies setting the client asked for,
// kept apart from lazy_bodies because internal paths (a session resume, the
// incremental daemon) force eager parsing without changing the request. It is
// part of the build identity: the same source can check with or without the
// parse errors of bodies the checker never reaches.
lazy_bodies_requested: bool

set_lazy_bodies :: proc(enabled: bool) {
	lazy_bodies = enabled
	lazy_bodies_requested = enabled
	packages.lazy_bodies_enabled = enabled
}

// add_define records a `-define:NAME=VALUE` command-line entry. The frontend
// folds it into `#config(NAME, default)` while lowering (see
// src/parser2/defines.odin), and the cache key includes the table.
add_define :: proc(name, value: string) {
	parser2.add_define(name, value)
}

// set_int_div_zero_mode applies one -integer-division-by-zero:<mode> value.
// The setting is process-wide: the checker (constant folding) and both
// backends read it, and compiler_fingerprint keys all caches on it.
set_int_div_zero_mode :: proc(name: string) -> bool {
	switch name {
	case "trap":     checked.int_div_zero_mode = .Trap
	case "zero":     checked.int_div_zero_mode = .Zero
	case "self":     checked.int_div_zero_mode = .Self
	case "all-bits": checked.int_div_zero_mode = .AllBits
	case:            return false
	}
	return true
}

// set_no_bounds_check applies -no-bounds-check: the checker marks every
// procedure #no_bounds_check. Process-wide like int_div_zero_mode and part
// of the compiler fingerprint.
set_no_bounds_check :: proc(active: bool) {
	checked.no_bounds_check_all = active
}

@(private)
parse_main_file :: proc(file: ^src.File, diags: ^diag.List, nested_seed: int = 0) -> (^ast.File, bool) {
	// parser2 consumes the official-shaped lexer2 stream directly (comments
	// and newline semicolons included). Lowering re-scans the individual
	// literals it decodes.
	l2tokens := lexer2.lex_all(file, diags)
	retain_tokens := false
	defer if !retain_tokens { delete(l2tokens) }
	p2file := new(parser2.File)
	p2ok: bool
	p2file^, p2ok = parser2.parse_official(file, l2tokens, diags, lazy_bodies)
	if !p2ok {
		parser2.destroy_file(p2file)
		free(p2file)
		return nil, false
	}
	lf: ^parser2.Lazy_File
	if lazy_bodies && len(p2file.lazy_bodies) > 0 {
		// Deferred bodies keep the token stream: they are parsed on demand.
		lf = parser2.lazy_file_init(p2file, l2tokens, file^)
		retain_tokens = true
	}
	return lower_main_file(file, diags, p2file, lf, nested_seed)
}

// parse_main_baseline_file parses the main file alone and applies the
// incremental rewrite: the same AST shape a daemon request hashes against.
// Baseline body/skeleton hashes must come from this parse, never the
// flattened program AST: package loading const-folds array lengths (and
// similar) in the flattened AST, so flattened-based hashes disagree with
// every later main-only comparison and spuriously re-check procedures
// (duplicating their @static backing globals on every resume).
@(private)
parse_main_baseline_file :: proc(state: ^Incremental_State, src_path, text, abs_src: string, diags: ^diag.List) -> ^ast.File {
	saved_lazy := lazy_bodies
	lazy_bodies = false
	defer lazy_bodies = saved_lazy
	file_src: src.File
	src.file_init(&file_src, src_path, text)
	f, parsed := parse_main_file(&file_src, diags)
	if !parsed || f == nil || len(diags.items) != 0 {
		return nil
	}
	if !packages.rewrite_incremental_file(&state.rewriting, f, abs_src, text, diags) {
		return nil
	}
	return f
}

// preload_skeleton_fp parses the main file alone (bodies materialized, no
// package rewriting: the rewriting context only exists after load_program)
// and hashes its declaration skeleton. This is the pre-load gate
// fingerprint stored in the session header at save time and recomputed at
// candidate-check time; both sides parse the same text the same way (the
// absolute source path, so #file/#directory lowers agree), so equality is
// exact for an unchanged skeleton and body-only edits keep it. Any parse
// failure or diagnostic makes it unavailable, and callers fall back to
// treating a stored entry as a candidate.
@(private)
preload_skeleton_fp :: proc(text, abs_src: string) -> (fp: packages.Fingerprint, ok: bool) {
	saved_lazy := lazy_bodies
	lazy_bodies = false
	defer lazy_bodies = saved_lazy
	file_src: src.File
	src.file_init(&file_src, abs_src, text)
	p_diags: diag.List
	defer diag.destroy(&p_diags)
	f, parsed := parse_main_file(&file_src, &p_diags)
	if !parsed || f == nil || len(p_diags.items) != 0 {
		return {}, false
	}
	return preload_skeleton_fp_of(f), true
}


@(private)
lower_main_file :: proc(file: ^src.File, diags: ^diag.List, p2file: ^parser2.File, lazy: ^parser2.Lazy_File = nil, nested_seed: int = 0) -> (^ast.File, bool) {
	// The production parser registers this file's top-level names for
	// #defined() while parsing the main file; parser2's lowering needs the
	// same environment.
	defined_names := make(map[string]bool)
	type_names := make(map[string]bool)
	value_names := make(map[string]bool)
	names := make([dynamic]string)
	tnames := make([dynamic]string)
	vnames := make([dynamic]string)
	imports := make([dynamic]packages.Scanned_Import)
	packages.scan_source_meta(file.text, &names, &tnames, &vnames, &imports)
	for n in names { defined_names[n] = true }
	for n in tnames { type_names[n] = true }
	for n in vnames { value_names[n] = true }
	delete(names)
	delete(tnames)
	delete(vnames)
	delete(imports)
	result, ok := parser2.lower_file(p2file, file, diags, defined_names, nested_seed, type_names, value_names, lazy)
	if lazy == nil {
		parser2.destroy_file(p2file)
		free(p2file)
	}
	return result, ok
}

// test_param_is_testing_t recognises the official test signature
// \`t: ^testing.T\`.
@(private)
test_param_is_testing_t :: proc(param: ast.Param) -> bool {
	te := param.type_expr
	if te == nil || te.kind != .Pointer || te.elem == nil {
		return false
	}
	inner := te.elem
	if inner.kind != .Named {
		return false
	}
	if inner.pkg == "testing" && inner.name == "T" {
		return true
	}
	// The package rewriter replaces `testing.T` with its mangled name.
	return inner.pkg == "" && (inner.name == "T" || strings.has_suffix(inner.name, "$T"))
}

@(private)
synth_int_literal :: proc(v: u64) -> ^ast.Expr {
	e := new(ast.Expr)
	e.kind = .Int_Literal
	e.int_value = v
	return e
}

@(private)
synth_ident :: proc(name: string) -> ^ast.Expr {
	e := new(ast.Expr)
	e.kind = .Ident
	e.name = name
	return e
}

@(private)
synth_string_literal :: proc(text: string) -> ^ast.Expr {
	e := new(ast.Expr)
	e.kind = .String_Literal
	e.string_bytes = transmute([]u8)text
	return e
}

// synth_testing_runner_call builds
// \`testing.runner([]testing.Internal_Test{{pkg = p, name = n, p = proc}, ...})\`.
@(private)
synth_testing_runner_call :: proc(file: ^ast.File, pkg_name: string, tests: []string) -> ^ast.Expr {
	// The synthesis runs after the package rewriter (the procs' bodies are
	// already flattened and mangled), so resolve the testing package's
	// private `runner` entry point and `Internal_Test` type by their final
	// names. The official compiler's generated runner accesses the same
	// private entity.
	runner_name := ""
	for &pd in file.procs {
		if pd.name == "runner" || strings.has_suffix(pd.name, "$runner") {
			runner_name = pd.name
			break
		}
	}
	internal_test_name := ""
	for &sd in file.structs {
		if sd.name == "Internal_Test" || strings.has_suffix(sd.name, "$Internal_Test") {
			internal_test_name = sd.name
			break
		}
	}
	callee := synth_ident(runner_name)

	elem_te := new(ast.Type_Expr)
	elem_te.kind = .Named
	elem_te.name = internal_test_name
	slice_te := new(ast.Type_Expr)
	slice_te.kind = .Slice
	slice_te.elem = elem_te

	arr := new(ast.Expr)
	arr.kind = .Array_Literal
	arr.type_expr = slice_te
	arr.args = make([]^ast.Expr, len(tests))
	for name, i in tests {
		sl := new(ast.Expr)
		sl.kind = .Struct_Literal
		sl.args = make([]^ast.Expr, 3)
		sl.args[0] = synth_string_literal(pkg_name)
		sl.args[1] = synth_string_literal(name)
		sl.args[2] = synth_ident(name)
		sl.arg_names = make([]string, 3)
		sl.arg_names[0] = "pkg"
		sl.arg_names[1] = "name"
		sl.arg_names[2] = "p"
		arr.args[i] = sl
	}

	call := new(ast.Expr)
	call.kind = .Call
	call.left = callee
	call.args = make([]^ast.Expr, 1)
	call.args[0] = arr
	return call
}

// position_of resolves one diagnostic position to a file and line:column.
// An explicit file on the item wins (handled by the caller), then the source
// map entry named by source_id, and only then the main file - the historical
// fallback for positions that carry no file identity. Positions are per-file
// byte offsets, so resolving one against the wrong file is what produced
// main-file line numbers for imported-package errors.
@(private)
position_of :: proc(file: ^src.File, sources: ^diag.Source_Map, pos: int, source_id: u32) -> (path: string, line, col: int) {
	if sources != nil && source_id != 0 && int(source_id) < len(sources.files) {
		sf := sources.files[source_id]
		if sf.text != "" {
			view := src.File{path = sf.path, text = sf.text}
			line, col = src.location(&view, pos)
			delete(view.line_starts)
			return sf.path, line, col
		}
	}
	line, col = src.location(file, pos)
	return file.path, line, col
}

@(private)
report_diagnostic :: proc(file: ^src.File, item: diag.Item, sources: ^diag.Source_Map = nil) {
	label := "error"
	if item.severity == .Warning {
		label = "warning"
	}
	if item.file != "" {
		fmt.eprintfln("%s:%d:%d: %s: %s", item.file, item.line, item.col, label, item.message)
		return
	}
	path, line, col := position_of(file, sources, item.pos, item.source_id)
	if item.note_pos > 0 {
		npath, nline, ncol := position_of(file, sources, item.note_pos, item.note_source_id)
		fmt.eprintfln("%s:%d:%d: %s: %s\n\tat %s(%d:%d)", path, line, col, label, item.message, npath, nline, ncol)
	} else {
		fmt.eprintfln("%s:%d:%d: %s: %s", path, line, col, label, item.message)
	}
}

@(private)
report_diagnostics :: proc(file: ^src.File, diags: ^diag.List) {
	for item in diags.items {
		// Warnings are reported once, right after package loading (see
		// report_warnings); a later failure must not print them again.
		if item.severity == .Warning {
			continue
		}
		report_diagnostic(file, item, &diags.sources)
	}
}

// report_warnings prints the warning diagnostics of a load and leaves the
// errors in place for the normal failure reporting.
@(private)
report_warnings :: proc(file: ^src.File, diags: ^diag.List) {
	for item in diags.items {
		if item.severity == .Warning {
			report_diagnostic(file, item, &diags.sources)
		}
	}
}

@(private)
find_interpreter :: proc() -> string {
	candidates := [3]string{
		"/lib64/ld-linux-x86-64.so.2",
		"/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2",
		"/lib/ld-linux-x86-64.so.2",
	}
	for candidate in candidates {
		if os.exists(candidate) {
			return candidate
		}
	}
	return ""
}


// dump_program writes a canonical text summary of a checked program (types by
// canonical key, procedures, globals) for differential runs. Debug aid only:
// enabled by ODINC_DEBUG_DUMP_PROGRAM=<path>. The raw detail (every type ID in
// creation order with its origin package, every procedure entry in program
// order with from_interface and the content hash) is written only when
// ODINC_DEBUG_DUMP_PROGRAM_RAW is also set: it is what classifies a pruned-vs-
// full delta, but it makes the dump non-canonical and far larger.
@(private)
dump_program :: proc(path: string, program: ^checked.Program) {
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)

	keys := make([dynamic]string, 0, len(program.types.infos))
	defer delete(keys)
	for id in 0 ..< len(program.types.infos) {
		append(&keys, types.type_key(&program.types, types.ID(id)))
	}
	slice.sort(keys[:])
	for k in keys {
		fmt.sbprintf(&b, "type %s\n", k)
	}
	raw, raw_ok := os.lookup_env("ODINC_DEBUG_DUMP_PROGRAM_RAW", context.allocator)
	raw_on := raw_ok && raw != "" && raw != "0"
	if raw_on {
		// Every type ID with its origin package, in creation order (IDs are
		// assigned in materialization order).
		origins := types.origin_map(&program.types)
		defer delete(origins)
		for id in 0 ..< len(program.types.infos) {
			fmt.sbprintf(&b, "tid %d org %d %s\n", id, origins[id], types.type_key(&program.types, types.ID(id)))
		}
		// Raw procedure entries in program order, duplicates included, with
		// the content hash (the emit-replay identity; it covers raw type IDs,
		// so it only compares within one program).
		for &p, i in program.procs {
			label := p.name
			if key, has_key := program.inst_keys[i]; has_key {
				label = key
			}
			h := x64.proc_content_hash(&p)
			fmt.sbprintf(&b, "praw %d %s iface=%v foreign=%v stub=%v wrapper=%v init=%v ctx=%v ret=%s h=%016x%016x\n",
				i, label, p.from_interface, p.is_foreign, p.is_stub, p.is_builtin_wrapper, p.is_init, p.has_context,
				types.type_key(&program.types, p.return_type), h.a, h.b)
		}
	}

	proc_names := make([dynamic]string, 0, len(program.procs))
	defer delete(proc_names)
	for &p, i in program.procs {
		// A generic specialization is identified by its canonical
		// instantiation key: the serial suffix in its name (and therefore the
		// name itself) depends on the global instantiation order, which a run
		// that imports specializations from an interface does not reproduce.
		if key, has_key := program.inst_keys[i]; has_key {
			append(&proc_names, key)
		} else {
			append(&proc_names, p.name)
		}
	}
	slice.sort(proc_names[:])
	printed := make(map[string]bool, len(proc_names))
	defer delete(printed)
	for name in proc_names {
		if printed[name] {
			continue
		}
		printed[name] = true
		for &p, i in program.procs {
			label := p.name
			if key, has_key := program.inst_keys[i]; has_key {
				label = key
			}
			if label != name { continue }
			fmt.sbprintf(&b, "proc %s foreign=%v ctx=%v ret=%s", name, p.is_foreign, p.has_context, types.type_key(&program.types, p.return_type))
			// Signature locals only: body locals are per-check state (they
			// depend on which bodies a run checked) and would make the dump
			// non-deterministic between equivalent runs.
			local_count := len(p.locals)
			if p.body_local_base < local_count {
				local_count = p.body_local_base
			}
			for l in p.locals[:local_count] {
				fmt.sbprintf(&b, " local %s:%s", l.name, types.type_key(&program.types, l.type))
			}
			for r in p.returns {
				fmt.sbprintf(&b, " ret %s:%s", r.name, types.type_key(&program.types, r.type))
			}
			fmt.sbprintf(&b, "\n")
			break
		}
	}

	global_names := make([dynamic]string, 0, len(program.globals))
	defer delete(global_names)
	for &g in program.globals {
		append(&global_names, g.name)
	}
	slice.sort(global_names[:])
	for name in global_names {
		for &g in program.globals {
			if g.name != name { continue }
			fmt.sbprintf(&b, "global %s type=%s int=%d bool=%v zero=%v const=%v foreign=%v\n", name, types.type_key(&program.types, g.type), g.int_value, g.bool_value, g.zero_initialized, g.is_const, g.is_foreign)
			break
		}
	}
	_ = os.write_entire_file(path, transmute([]u8)strings.to_string(b))
}

// Check_Attempt is the outcome of one check attempt: succeed, give up, or
// retry with all packages parsed (the interface-only path was not sufficient).
@(private)
Check_Attempt :: enum {
	Ok,
	Retry,
	Failed,
}

// sandbox_main_allowed enforces -sandbox-root on the entry package: the main
// package directory must lie inside a sandbox root (the same rule and message
// as the official driver).
@(private)
sandbox_main_allowed :: proc(src_path: string) -> bool {
	if !sandbox.active {
		return true
	}
	dir := src_path if os.is_directory(src_path) else os.dir(src_path)
	if dir == "" {
		dir = "."
	}
	if sandbox.check_main_package(dir) {
		return true
	}
	shown := dir
	owned := false
	if abs, err := os.get_absolute_path(dir, context.allocator); err == nil && len(abs) > 0 {
		shown = abs
		owned = true
	}
	fmt.eprintfln("Error: The main package %s is outside every -sandbox-root", shown)
	if owned {
		delete(shown)
	}
	return false
}

// Entry_File is one source file of the entry package.
@(private)
Entry_File :: struct {
	// File path: owned for a directory entry, the command-line path otherwise.
	path: string,
	// Source text: a slice into Entry.texts.
	text: string,
	// Source for diagnostics (path/text borrowed from the fields above).
	file: src.File,
	ast:  ^ast.File,
}

// Entry is the entry package named on the command line: a single .odin file,
// or every .odin file of a package directory (the official driver treats the
// two the same way, minus the `-file` requirement odinc does not impose).
@(private)
Entry :: struct {
	// Spelled command-line path (borrowed from the caller).
	path:   string,
	is_dir: bool,
	files:  [dynamic]Entry_File,
	// files[i].ast in file order; [1:] are the extra main package files.
	asts: []^ast.File,
	// Combined text of every file, each preceded by its name. Used only for
	// cache identity and the runtime-need scan: parsing always reads the
	// per-file slices, so positions stay file-relative.
	text: string,
	// Backing store of the per-file texts and of text (owned).
	texts: []u8,
}

@(private)
entry_destroy :: proc(entry: ^Entry) {
	for &ef in entry.files {
		src.file_destroy(&ef.file)
		if entry.is_dir {
			delete(ef.path)
		}
	}
	delete(entry.files)
	delete(entry.asts)
	delete(entry.texts)
	entry^ = {}
}

// entry_read reads the entry package's source files (entry_parse parses
// them). A directory is a package of all its .odin files (official filename
// filters; *_test.odin stays: the entry package is compiled for tests too).
@(private)
entry_read :: proc(path: string) -> (entry: Entry, ok: bool) {
	entry.path = path
	entry.is_dir = os.is_directory(path)
	if entry.is_dir {
		names, scanned := packages.collect_entry_files(path)
		if !scanned {
			fmt.eprintfln("odinc: could not read directory '%s'", path)
			return entry, false
		}
		if len(names) == 0 {
			packages.free_entry_files(names)
			fmt.eprintfln("odinc: directory '%s' contains no .odin files", path)
			return entry, false
		}
		defer packages.free_entry_files(names)
		contents := make([][]u8, len(names))
		total := 0
		for name, i in names {
			data, read_err := os.read_entire_file(name, context.allocator)
			if read_err != nil {
				fmt.eprintfln("odinc: could not read '%s': %v", name, read_err)
				for c in contents[:i] {
					delete(c)
				}
				delete(contents)
				return entry, false
			}
			contents[i] = data
			total += len(name) + 1 + len(data) + 1
		}
		buf := make([]u8, total)
		off := 0
		for name, i in names {
			data := contents[i]
			copy(buf[off:], name)
			off += len(name)
			buf[off] = '\n'
			off += 1
			copy(buf[off:], data)
			file_text := string(buf[off:off + len(data)])
			off += len(data)
			buf[off] = '\n'
			off += 1
			append(&entry.files, Entry_File{path = strings.clone(name, context.allocator), text = file_text})
			delete(data)
		}
		delete(contents)
		entry.texts = buf
		entry.text = string(buf)
	} else {
		data, read_err := os.read_entire_file(path, context.allocator)
		if read_err != nil {
			fmt.eprintfln("odinc: could not read '%s': %v", path, read_err)
			return entry, false
		}
		entry.texts = data
		entry.text = string(data)
		append(&entry.files, Entry_File{path = path, text = entry.text})
	}
	return entry, true
}

// entry_file_nested_seed is the lowering seed of one entry-package file. The
// entry package's files are all lowered as "main files" (no package loader
// seeds), but their declarations merge into one AST, so hoisted nested names
// must still be unique per file: the file's index in the entry provides the
// per-file part of the seed (the same 1000-step convention the package loader
// uses). Index 0 keeps seed 0, so single-file entries are unchanged.
@(private)
entry_file_nested_seed :: proc(file_index: int) -> int {
	return file_index * 1000
}

// entry_parse parses every entry file (after entry_read). Directory entries
// parse eagerly: every file would otherwise carry its own deferred-body state,
// and the files are merged into one AST anyway.
@(private)
entry_parse :: proc(entry: ^Entry) -> bool {
	saved_lazy := lazy_bodies
	if entry.is_dir {
		lazy_bodies = false
	}
	defer lazy_bodies = saved_lazy
	entry.asts = make([]^ast.File, len(entry.files))
	for &ef, i in entry.files {
		src.file_init(&ef.file, ef.path, ef.text)
		file_diags: diag.List
		ast_file, parsed := parse_main_file(&ef.file, &file_diags, entry_file_nested_seed(i))
		if !parsed {
			report_diagnostics(&ef.file, &file_diags)
			diag.destroy(&file_diags)
			return false
		}
		diag.destroy(&file_diags)
		ef.ast = ast_file
		entry.asts[i] = ast_file
	}
	// One package: every file must declare the same package name (the
	// official driver reports the same mismatch).
	for &ef in entry.files[1:] {
		if ef.ast.package_name != entry.files[0].ast.package_name {
			fmt.eprintfln("odinc: different package name in '%s': expected '%s', got '%s'", ef.path, entry.files[0].ast.package_name, ef.ast.package_name)
			return false
		}
	}
	return true
}

// fill_entry_sources registers the entry package's files in a diagnostic
// source map. The package loader numbers every parsed file (the first entry
// file is source id 1, the rest follow, then imported files), but it never
// reads the entry files - the driver parses them - so their map entries are
// supplied here from the entry itself.
@(private)
fill_entry_sources :: proc(diags: ^diag.List, entry: ^Entry) {
	if diags == nil || len(diags.sources.files) == 0 {
		return
	}
	for &ef, i in entry.files {
		id := i + 1
		if id >= len(diags.sources.files) {
			break
		}
		if diags.sources.files[id].text != "" {
			continue
		}
		diags.sources.files[id] = diag.Source_File{
			path = strings.clone(ef.file.path, context.allocator),
			text = ef.file.text,
		}
	}
}

// entry_has_main reports whether the entry package itself declares a top-level
// "main" procedure (imported packages do not count).
@(private)
entry_has_main :: proc(entry: ^Entry) -> bool {
	for file in entry.asts {
		if file == nil {
			continue
		}
		for &p in file.procs {
			if p.name == "main" && !p.is_foreign {
				return true
			}
		}
	}
	return false
}

// rename_entry_main moves the entry package's "main" procedure out of the way
// in test mode. The official driver keeps it as an ordinary procedure while the
// testing runner provides the entry point, but the checker's context setup is
// keyed on the name "main" (a main starts its own context, every other
// procedure receives one), so the runner must carry the name while checking.
// The returned alias keeps references to the old name resolving to the renamed
// procedure through the package rewriter.
@(private)
rename_entry_main :: proc(entry: ^Entry) -> (renamed: string) {
	taken := make(map[string]bool)
	defer delete(taken)
	for file in entry.asts {
		if file == nil {
			continue
		}
		for &p in file.procs { taken[p.name] = true }
		for &d in file.consts { taken[d.name] = true }
		for &d in file.globals { taken[d.name] = true }
		for &d in file.structs { taken[d.name] = true }
		for &d in file.enums { taken[d.name] = true }
		for &d in file.distincts { taken[d.name] = true }
		for &d in file.proc_types { taken[d.name] = true }
		for &d in file.unions { taken[d.name] = true }
		for &d in file.bit_sets { taken[d.name] = true }
		for &d in file.simd_types { taken[d.name] = true }
		for &d in file.proc_groups { taken[d.name] = true }
	}
	next := 0
	for file in entry.asts {
		if file == nil {
			continue
		}
		for &p in file.procs {
			if p.name != "main" || p.is_foreign {
				continue
			}
			name := "__odinc_user_main"
			for taken[name] {
				next += 1
				name = fmt.aprintf("__odinc_user_main$%d", next)
			}
			taken[name] = true
			p.name = name
			if renamed == "" {
				renamed = name
			}
		}
	}
	return renamed
}

// prune_incomplete_retry_bypassed is the ODINC_DEBUG_PRUNE_NO_RETRY debug
// knob: an incomplete interface normally forces a retry from source, because
// the pruned checked program may diverge from a full check in ways emission
// depends on (docs/export_data_design.md M8.199). For investigation only, this
// lets the pruned attempt complete so tools/pruned_diff.sh can dump and diff
// the program it produced. Never set it for a build you intend to ship.
@(private)
prune_incomplete_retry_bypassed :: proc() -> bool {
	v, ok := os.lookup_env("ODINC_DEBUG_PRUNE_NO_RETRY", context.allocator)
	return ok && v != "" && v != "0"
}

// check_file runs lexing, parsing, package loading, and semantic checking
// without generating code or linking. When the interface cache prunes package
// sources, a failed or incomplete interface falls back to one full re-check.
// The entry may be a .odin file or a package directory.
check_file :: proc(src_path: string, show_timings: bool = false) -> bool {
	if !sandbox_main_allowed(src_path) {
		return false
	}
	sema.set_test_mode(false)
	entry: Entry
	if !entry_reload(src_path, &entry, context.allocator) {
		return false
	}
	defer entry_destroy(&entry)
	t_all := time.tick_now()
	defer if show_timings {
		fmt.eprintfln("timings: total %.1f ms", time.duration_milliseconds(time.tick_diff(t_all, time.tick_now())))
	}
	ar := arena.make()
	old_alloc := context.allocator
	context.allocator = arena.allocator(&ar)
	defer {
		context.allocator = old_alloc
	}
	file := &entry.files[0].file

	force_full := false
	for _ in 0 ..< 2 {
		diags: diag.List
		ast_file := entry.files[0].ast
		if ast_file != nil && ast_file.lazy_state != nil {
			// Deferred bodies parse from this file's text and token stream;
			// both outlive sema (the tokens are freed when this attempt ends).
			lf := cast(^parser2.Lazy_File)ast_file.lazy_state
			lf.src = file^
			lf.src.line_starts = nil
			lf.src.file_tags = nil
		}
		res := check_file_attempt(src_path, &entry, ast_file, file, &diags, show_timings, force_full)
		switch res {
		case .Ok:
			diag.destroy(&diags)
			return true
		case .Retry:
			diag.destroy(&diags)
			force_full = true
			// A check attempt mutates the flattened AST (interface shells are
			// appended to it and imported packages are merged into it), so the
			// retry must start from a fresh parse - the build path's recursive
			// retry gets that for free. Reusing the mutated AST would duplicate
			// every declaration the interface had synthesized.
			if !entry_reload(src_path, &entry, old_alloc) {
				return false
			}
			file = &entry.files[0].file
		case .Failed:
			report_diagnostics(file, &diags)
			if len(diags.items) == 0 {
				fmt.eprintln("odinc: semantic check failed without a diagnostic")
			}
			diag.destroy(&diags)
			return false
		}
	}
	return false
}

// entry_reload replaces an entry with a fresh read and parse of the same path,
// allocating from `alloc`. An interface-assisted attempt mutates the AST it was
// given, so a retry cannot reuse it.
@(private)
entry_reload :: proc(src_path: string, entry: ^Entry, alloc: runtime.Allocator) -> bool {
	old_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = old_alloc
	entry_destroy(entry)
	e, ok := entry_read(src_path)
	if !ok {
		entry^ = {}
		return false
	}
	entry^ = e
	return entry_parse(entry)
}

@(private)
check_file_attempt :: proc(src_path: string, entry: ^Entry, ast_file: ^ast.File, file: ^src.File, diags: ^diag.List, show_timings: bool, force_full: bool) -> Check_Attempt {
	cache_on := !cache_disabled()
	// The check path never builds a Cache_Context, so it hooks the collector
	// (once per process) here; the build path does it in
	// cache_prepare_context. A check writes interface and validation entries
	// just like a build.
	if cache_on {
		cache_gc_maybe(compiler_fingerprint())
	}
	// force_full is the retry after a failed interface-assisted check: it must
	// be a plain source check, so interfaces are not imported then either.
	interfaces_on := cache_on && interface_cache_enabled() && !force_full

	// Package pruning: a package whose manifest validates is served from its
	// interface and its files are never read. force_full disables it for the
	// retry after an insufficient interface.
	pruner_state: Interface_Pruner
	pruner: packages.Package_Pruner
	if interfaces_on {
		pruner_state.dir = cache_dir()
		pruner_state.compiler_fp = compiler_fingerprint()
		pruner = packages.Package_Pruner{user_data = &pruner_state, try_prune = interface_prune_try}
	}
	defer interface_pruner_destroy(&pruner_state)

	imports_fp := packages.Fingerprint{}
	fp_ptr: ^packages.Fingerprint = nil
	if cache_on {
		fp_ptr = &imports_fp
	}
	loaded, loaded_ok := packages.load_program(src_path, ast_file, diags, show_timings, packages.Fingerprint_Precheck{}, packages.Fingerprint{}, fp_ptr, nil, nil, pruner, file.text, entry.asts[1:])
	fill_entry_sources(diags, entry)
	report_warnings(file, diags)
	if !loaded_ok {
		return .Failed
	}

	// Package interfaces. Interfaces are pure cache: a miss or any
	// inconsistency leaves the normal path in charge.
	iface_load: Interface_Load
	defer interface_load_destroy(&iface_load)
	iface_ptr: ^sema.Package_Interfaces
	has_skips := false
	if interfaces_on {
		t_il0 := time.tick_now()
		iface_keys := interface_keys(&loaded, compiler_fingerprint())
		iface_load = interface_load(iface_keys)
		iface_load.interfaces.skipped = make(map[int]bool)
		for p, i in loaded.packages {
			if p.skipped {
				iface_load.interfaces.skipped[i] = true
				has_skips = true
			}
		}
		if has_skips {
			interface_collect_pruned_names(&iface_load.interfaces, &loaded)
		}
		if has_skips {
			// Every pruned package must have its interface; a missing blob
			// (cache trimmed, dependency changed) means the retry.
			for i in 0 ..< len(iface_load.keys) {
				if !iface_load.interfaces.skipped[i] {
					continue
				}
				if _, hit := iface_load.interfaces.by_package[i]; !hit {
					return .Retry
				}
			}
		}
		iface_ptr = &iface_load.interfaces
		if show_timings {
			fmt.eprintfln("timings: interface load %.1f ms (%d hit)", time.duration_milliseconds(time.tick_diff(t_il0, time.tick_now())), iface_load.hits)
		}
	}

	validated_stdlib := make(map[string]bool)
	defer delete(validated_stdlib)
	checked_stdlib := make([dynamic]string)
	defer delete(checked_stdlib)
	validation_loaded := false
	validation_path := ""
	if cache_on {
		compiler_fp := compiler_fingerprint()
		// Key the validation stamp on the per-package identity, not the raw
		// import fingerprint: a package served from its interface contributes
		// its stored content fingerprint, so pruned and parsed runs share the
		// same stamp.
		imports_identity := packages.fingerprint_new()
		for p, i in loaded.packages {
			if i == 0 {
				continue
			}
			packages.fingerprint_add_u64(&imports_identity, u64(i))
			packages.fingerprint_add_u64(&imports_identity, p.fp.a)
			packages.fingerprint_add_u64(&imports_identity, p.fp.b)
		}
		validation_key := packages.combine_fingerprints(compiler_fp, imports_identity)
		validation_path = keyed_path(cache_dir(), validation_key, ".val")
		if data, read_err := os.read_entire_file(validation_path, context.allocator); read_err == nil {
			prefix := "odinc-check-v1\n"
			if len(data) >= len(prefix) && string(data[:len(prefix)]) == prefix {
				validation_loaded = true
				body := data[len(prefix):]
				start := 0
				for i in 0 ..= len(body) {
					if i == len(body) || body[i] == '\n' {
						if i > start {
							validated_stdlib[string(body[start:i])] = true
						}
						start = i + 1
					}
				}
			}
			delete(data)
		}
	}

	// In no-cache mode we keep check fast by skipping already-validated stdlib
	// bodies, while still checking user/local imported package bodies. With the
	// cache enabled, the first check validates all reachable stdlib bodies and
	// records them in a validation stamp; subsequent checks skip only those
	// validated procedures and check any newly reachable ones.
	skip_stdlib_bodies := true
	if cache_on && !validation_loaded {
		skip_stdlib_bodies = false
	}

	// Debug/verification knob: check every procedure instead of pruning to the
	// reachable set (used to prove that deferred bodies lower identically).
	reachable_only := true
	if v, ok := os.lookup_env("ODINC_DEBUG_FULL_CHECK", context.allocator); ok && v != "" && v != "0" {
		reachable_only = false
	}
	// The entry package is always checked whole (like the reference):
	// imported packages stay reachable-only, but a dead procedure of the
	// package being checked must not hide its diagnostics. With
	// ODINC_DEBUG_FULL_CHECK the reachable_only=false path above already
	// checks everything, entry included.
	full_entry_package := true

	program, checked_ok := sema.check(ast_file, diags, reachable_only, show_timings, skip_stdlib_bodies, validated_stdlib, &checked_stdlib, iface_ptr, false, nil, full_entry_package)
	if !checked_ok {
		// A failure with interfaces in play may be missing interface data
		// (abandoned import, uncovered declaration) or a conflict between
		// imported state and parsed source: retry once from source only.
		if has_skips || iface_load.hits > 0 {
			if dbg, dbg_ok := os.lookup_env("ODINC_DEBUG_SKIPPABLE", context.allocator); dbg_ok && dbg != "" {
				fmt.eprintln("iface retry: check failed with pruned packages")
				for di in diags.items {
					fmt.eprintfln("  attempt diag: %s (pos %d file %q)", di.message, di.pos, di.file)
				}
			}
			return .Retry
		}
		return .Failed
	}
	if has_skips && (iface_load.interfaces.abandoned || (iface_load.interfaces.incomplete && !prune_incomplete_retry_bypassed())) {
		if dbg, dbg_ok := os.lookup_env("ODINC_DEBUG_SKIPPABLE", context.allocator); dbg_ok && dbg != "" {
			fmt.eprintfln("iface retry: abandoned=%v incomplete=%v", iface_load.interfaces.abandoned, iface_load.interfaces.incomplete)
		}
		return .Retry
	}
	if interfaces_on {
		t_ifsv0 := time.tick_now()
		saved := interface_save(iface_load.keys, &program)
		if show_timings {
			fmt.eprintfln("timings: interface cache %d hit, %d saved (%.1f ms)", iface_load.hits, saved, time.duration_milliseconds(time.tick_diff(t_ifsv0, time.tick_now())))
		}
		// Manifests make the blobs usable at discovery time. Only packages
		// whose interface is complete enough to replace their AST get one.
		if program.iface_skippable != nil {
			for i in 1 ..< len(loaded.packages) {
				if !program.iface_skippable[i] {
					continue
				}
				ipath := iface_path(cache_dir(), iface_load.keys[i])
				exists := os.exists(ipath)
				delete(ipath)
				if !exists {
					continue
				}
				interface_manifest_write(cache_dir(), compiler_fingerprint(), i, &loaded.packages[i])
			}
		}
	}
	if cache_on {
		changed := !validation_loaded
		for name in checked_stdlib {
			if !validated_stdlib[name] {
				validated_stdlib[name] = true
				changed = true
			}
		}
		if changed {
			os.make_directory_all(cache_dir())
			prefix := "odinc-check-v1\n"
			count := len(prefix)
			for name in validated_stdlib {
				count += len(name) + 1
			}
			buf := make([]u8, count)
			copy(buf, prefix)
			pos := len(prefix)
			for name in validated_stdlib {
				copy(buf[pos:], name)
				pos += len(name)
				buf[pos] = '\n'
				pos += 1
			}
			_ = os.write_entire_file(validation_path, buf[:], os.Permissions_Read_All + {.Write_User})
			delete(buf)
		}
	}
	if dump_path, dump_ok := os.lookup_env("ODINC_DEBUG_DUMP_PROGRAM", context.allocator); dump_ok && dump_path != "" {
		dump_program(dump_path, &program)
	}
	return .Ok
}

// global_section_aligns returns the maximum storage alignment of the globals
// placed in .data (thread-local included) and in .rodata: a type's natural
// alignment raised by an `@(align=N)` attribute. The linker aligns the section
// bases with these so every global's address honors its declaration.
@(private)
global_section_aligns :: proc(program: ^checked.Program) -> (data_align, rodata_align: int) {
	data_align = 1
	rodata_align = 1
	for &g in program.globals {
		if g.is_foreign {
			continue
		}
		a := types.align_of(&program.types, g.type)
		if g.align > a {
			a = g.align
		}
		if a < 1 {
			continue
		}
		if g.is_rodata && !g.is_thread_local {
			if a > rodata_align {
				rodata_align = a
			}
		} else if a > data_align {
			data_align = a
		}
	}
	return
}

@(private)
emit_and_link :: proc(program: ^checked.Program, show_timings: bool, backend: x64.Backend = .Direct, regalloc: x64.Regalloc_Mode = .Linear, passes: ir.Pass_Mode = .Basic, pkg_cache: ^x64.Pkg_Emit_Cache = nil, emit_cache: ^x64.Emit_Cache = nil, changed: []int = nil, stats: ^x64.Emit_Stats = nil) -> (image: []u8, ok: bool) {
	return emit_and_link_impl(program, show_timings, emit_cache, changed, context.allocator, stats, backend, regalloc, passes, pkg_cache)
}

// write_image_file writes a linked image to out_path, overwriting an existing
// file in place. O_TRUNC makes the filesystem drop and reallocate every block
// of the multi-MB image on each build (measured ~8 ms vs <1 ms for the same
// 6 MB image), and a build rewrites the same output over and over. A write
// past the old end extends the file, so no size check is needed; the tail is
// truncated away when the image shrank, making the final file byte-identical
// to os.write_entire_file's.
@(private)
write_image_file :: proc(path: string, image: []u8) -> bool {
	perms := os.Permissions_Read_All + os.Permissions_Write_All + os.Permissions_Execute_All
	if f, open_err := os.open(path, os.O_WRONLY); open_err == nil {
		n, write_err := os.write(f, image)
		trunc_err := os.truncate(f, i64(len(image)))
		os.close(f)
		if write_err == nil && n == len(image) && trunc_err == nil {
			return true
		}
	}
	return os.write_entire_file(path, image, perms) == nil
}

// emit_and_link_cached is the daemon variant: it may replay cached procedure
// bytes for everything except `changed` (checked procedure indices) and
// refreshes `cache` using `cache_alloc` for its storage. `link_cache` (with
// `link_alloc` for its retained data) reuses the previous dynamic link across
// requests; the returned image may alias it.
emit_and_link_cached :: proc(program: ^checked.Program, cache: ^x64.Emit_Cache, changed: []int, cache_alloc: runtime.Allocator, stats: ^x64.Emit_Stats, link_cache: ^linker.Link_Cache = nil, link_alloc: runtime.Allocator = context.allocator) -> (image: []u8, ok: bool) {
	return emit_and_link_impl(program, false, cache, changed, cache_alloc, stats, .Direct, .Linear, .Basic, nil, link_cache, link_alloc)
}

@(private)
emit_and_link_impl :: proc(program: ^checked.Program, show_timings: bool, cache: ^x64.Emit_Cache, changed: []int, cache_alloc: runtime.Allocator, stats: ^x64.Emit_Stats, backend: x64.Backend, regalloc: x64.Regalloc_Mode, passes: ir.Pass_Mode, pkg_cache: ^x64.Pkg_Emit_Cache = nil, link_cache: ^linker.Link_Cache = nil, link_alloc: runtime.Allocator = context.allocator) -> (image: []u8, ok: bool) {
	has_foreign := false
	for &pd in program.procs {
		if pd.is_foreign {
			has_foreign = true
			break
		}
	}
	if !has_foreign {
		for &gl in program.globals {
			if gl.is_foreign {
				has_foreign = true
				break
			}
		}
	}

	shared := build_mode == .Dynamic_Library
	module: x64.Emitted_Module
	data_align, rodata_align := global_section_aligns(program)
	if !has_foreign && !shared {
		module = x64.emit_module_cached(program, true, cache, changed, cache_alloc, stats, backend, regalloc, passes, pkg_cache)
		if module.failed {
			return nil, false
		}
		if show_timings && backend == .SSA {
			fmt.eprintfln("timings: ssa backend: %d proc(s) emitted, %d fell back to direct, %d vreg(s), %d spilled, %d in register(s), %d folded reload(s), %d coalesced move(s), %d split(s), %d remat use(s), %d 2-word value(s), %d peep(s)", module.ssa_procs, module.ssa_fallbacks, module.ssa_vregs, module.ssa_spilled, module.ssa_in_regs, module.ssa_folds, module.ssa_coalesced, module.ssa_splits, module.ssa_remat, module.ssa_pair_regs, module.ssa_peeps)
			fmt.eprintfln("timings: ssa passes: %d alloca(s) promoted, %d const fold(s), %d copy/phi unified, %d CSE(s), %d load(s) forwarded, %d inst(s) eliminated, %d block(s) removed", module.ssa_promoted, module.ssa_folded, module.ssa_unified, module.ssa_cse, module.ssa_forwarded, module.ssa_eliminated, module.ssa_blocks)
		}
		defer delete(module.text)
		defer delete(module.rodata)
		defer delete(module.data)
		defer delete(module.symbols)
		defer delete(module.relocations)

		static_image, static_err := linker.link_static(linker.Static_Image{
			text = module.text,
			rodata = module.rodata,
			data = module.data,
			entry_offset = module.entry_offset,
			relocations = module.relocations,
			rodata_align = rodata_align,
			data_align = data_align,
		})
		if static_err != .None {
			fmt.eprintfln("odinc: static link failed: %v", static_err)
			return nil, false
		}
		image = static_image
	} else {
		// A shared library is loaded by another program's loader: it carries no
		// PT_INTERP of its own. Executables need the system interpreter.
		interp := ""
		if !shared {
			interp = find_interpreter()
			if interp == "" {
				fmt.eprintln("odinc: could not locate the x86-64 ELF dynamic interpreter")
				return nil, false
			}
		}
		t_emit0 := time.tick_now()
		module = x64.emit_module_cached(program, false, cache, changed, cache_alloc, stats, backend, regalloc, passes, pkg_cache, shared)
		if module.failed {
			return nil, false
		}
		if show_timings {
			fmt.eprintfln("timings: emit %.1f ms", time.duration_milliseconds(time.tick_diff(t_emit0, time.tick_now())))
			if backend == .SSA {
				fmt.eprintfln("timings: ssa backend: %d proc(s) emitted, %d fell back to direct, %d vreg(s), %d spilled, %d in register(s), %d folded reload(s), %d coalesced move(s), %d split(s), %d remat use(s), %d 2-word value(s), %d peep(s)", module.ssa_procs, module.ssa_fallbacks, module.ssa_vregs, module.ssa_spilled, module.ssa_in_regs, module.ssa_folds, module.ssa_coalesced, module.ssa_splits, module.ssa_remat, module.ssa_pair_regs, module.ssa_peeps)
				fmt.eprintfln("timings: ssa passes: %d alloca(s) promoted, %d const fold(s), %d copy/phi unified, %d CSE(s), %d load(s) forwarded, %d inst(s) eliminated, %d block(s) removed", module.ssa_promoted, module.ssa_folded, module.ssa_unified, module.ssa_cse, module.ssa_forwarded, module.ssa_eliminated, module.ssa_blocks)
			}
		}
		defer delete(module.text)
		defer delete(module.rodata)
		defer delete(module.data)
		defer delete(module.symbols)
		defer delete(module.relocations)

		archives: [dynamic]linker.Archive_Input
		objects: [dynamic]linker.Archive_Input
		libraries: [dynamic]linker.Library_Input
		defer {
			for a in archives {
				delete(a.path)
				delete(a.data)
			}
			delete(archives)
			for o in objects {
				delete(o.path)
				delete(o.data)
			}
			delete(objects)
			for l in libraries {
				delete(l.name)
				delete(l.path)
			}
			delete(libraries)
		}
		missing_libs: [dynamic]string
		defer delete(missing_libs)
		for spec in program.foreign_lib_specs {
			res, lib_err := linker.resolve_foreign_lib_spec(spec.spec, spec.dir)
			if lib_err != .None {
				// Like the reference compiler, a foreign library that no
				// emitted symbol needs does not fail the build: keep it for
				// the link error message and let the link decide.
				linker.resolve_destroy(&res)
				append(&missing_libs, spec.spec)
				continue
			}
			switch res.kind {
			case .Ignore:
			case .Archive:
				append(&archives, linker.Archive_Input{path = res.path, data = res.data})
				res.path = ""
				res.data = nil
			case .Object:
				append(&objects, linker.Archive_Input{path = res.path, data = res.data})
				res.path = ""
				res.data = nil
			case .Shared:
				duplicate := false
				for l in libraries {
					if l.name == res.shared_name {
						duplicate = true
						break
					}
				}
				if !duplicate {
					append(&libraries, linker.Library_Input{name = res.shared_name, path = res.shared_path})
					res.shared_name = ""
					res.shared_path = ""
				}
			}
			linker.resolve_destroy(&res)
		}
		{
			has_libm := false
			for l in libraries {
				if l.name == "libm.so.6" { has_libm = true }
			}
			if !has_libm {
				res, _ := linker.resolve_foreign_lib_spec("system:m", "")
				if res.kind == .Shared {
					append(&libraries, linker.Library_Input{name = res.shared_name, path = res.shared_path})
					res.shared_name = ""
					res.shared_path = ""
				}
				linker.resolve_destroy(&res)
			}
		}
		{
			// libc is always a DT_NEEDED entry, so symbols introduced by
			// archive members (malloc, qsort, __assert_fail, ...) must be
			// resolvable against it even when the program never imports it.
			has_libc := false
			for l in libraries {
				if l.name == "libc.so.6" { has_libc = true }
			}
			if !has_libc {
				res, _ := linker.resolve_foreign_lib_spec("system:c", "")
				if res.kind == .Shared && res.shared_path != "" {
					append(&libraries, linker.Library_Input{name = res.shared_name, path = res.shared_path})
					res.shared_name = ""
					res.shared_path = ""
				}
				linker.resolve_destroy(&res)
			}
			// On glibc, libc.so is a linker script that also pulls
			// libc_nonshared.a (atexit, at_quick_exit, __stack_chk_fail_local).
			// The built-in linker reads libc.so.6 directly, so add the archive
			// explicitly; its members are only pulled for undefined symbols.
			if p_ns := linker.find_shared_file("libc_nonshared.a"); p_ns != "" {
				if data_ns, err_ns := os.read_entire_file(p_ns, context.allocator); err_ns == nil {
					append(&archives, linker.Archive_Input{path = p_ns, data = data_ns})
				} else {
					delete(p_ns)
				}
			}
		}

		t_link0 := time.tick_now()
		if module.tls_align > data_align {
			data_align = module.tls_align
		}
		dynamic_image, link_diags, dynamic_err := linker.link_dynamic_cached(linker.Dynamic_Image{
			text = module.text,
			rodata = module.rodata,
			data = module.data,
			entry_offset = module.entry_offset,
			relocations = module.relocations,
			symbols = module.symbols,
			archives = archives[:],
			objects = objects[:],
			interpreter = interp,
			libraries = libraries[:],
			tls_template_off = module.tls_template_off,
			tls_template_size = module.tls_template_size,
			tls_align = module.tls_align,
			rodata_align = rodata_align,
			data_align = data_align,
			shared = shared,
			init_offset = module.entry_offset,
			rpath = "" if no_rpath else "$ORIGIN",
		}, link_cache, link_alloc)
		if dynamic_err != .None {
			for msg in link_diags {
				fmt.eprintfln("odinc: link error: %s", msg)
				delete(msg)
			}
			delete(link_diags)
			for ml in missing_libs {
				fmt.eprintfln("odinc: cannot find library '%s'", ml)
			}
			fmt.eprintfln("odinc: dynamic link failed: %v", dynamic_err)
			return nil, false
		}
		if show_timings {
			fmt.eprintfln("timings: link %.1f ms", time.duration_milliseconds(time.tick_diff(t_link0, time.tick_now())))
		}
		image = dynamic_image
	}
	return image, true
}

// compile_and_link runs the frontend and then:
//   - self-contained programs: freestanding entry + built-in static linker;
//   - programs declaring foreign procedures: C-ABI main + built-in dynamic linker
//     using the system ELF interpreter and libc (no system ld subprocess).
//
// src_path is a .odin file or a package directory; a directory's files form
// one package (see Entry). test_mode compiles the package with ODIN_TEST and
// the testing runner as entry (`odin test`, `-build-mode:test`).
compile_and_link :: proc(src_path, out_path: string, test_mode: bool = false, show_timings: bool = false, enable_cache: bool = true, backend: x64.Backend = .Direct, regalloc: x64.Regalloc_Mode = .Linear, passes: ir.Pass_Mode = .Basic, llvm_mode: Llvm_Mode = .Off, prune: bool = true, use_pkg_cache: bool = true) -> bool {
	if !sandbox_main_allowed(src_path) {
		return false
	}
	sema.set_test_mode(test_mode)
	parser2.set_test_mode(test_mode)
	t_total0 := time.tick_now()
	ar := arena.make()
	old_alloc := context.allocator
	context.allocator = arena.allocator(&ar)
	defer {
		context.allocator = old_alloc
	}
	entry, entry_ok := entry_read(src_path)
	if !entry_ok {
		return false
	}
	defer entry_destroy(&entry)
	text := entry.text
	cc: Cache_Context
	cc.out_path = out_path
	cc.show_timings = show_timings
	// Package-level emission cache (on by default, ODINC_CACHE=all,-pkg_emit opts out): per-package emitted code
	// keyed by an index-free package identity (package_emit_keys). Entries are loaded lazily during emission.
	pkg_cache: x64.Pkg_Emit_Cache
	pkg_cache_ptr: ^x64.Pkg_Emit_Cache = nil
	pkg_emit_keys: []x64.Pkg_Key
	defer if pkg_emit_keys != nil {
		delete(pkg_emit_keys)
	}
	defer if pkg_cache_ptr != nil {
		x64.pkg_emit_cache_destroy(&pkg_cache)
	}
	// The LLVM path shells out to an external toolchain, so neither the image
	// cache nor the incremental daemon is used for it (see
	// docs/llvm_backend_design.md).
	// The image cache and the incremental daemon are keyed by the program, not
	// by the output kind, so a shared-library build never uses them (a cached
	// executable image must not be served for -build-mode:dll).
	cache_on := enable_cache && !cache_disabled() && llvm_mode == .Off && build_mode == .Executable
	// A pruned build's import fingerprint equals a full build's (pruned
	// packages contribute their real content fingerprints), so its image must
	// live in its own key space: a full build must never be served a pruned
	// image. The marker is added whenever this run may prune, before any
	// cache lookup, so the whole key space stays consistent.
	prune_on := prune && cache_on && backend == .Direct && package_emit_cache_enabled() && interface_cache_enabled() && build_iface_enabled()
	abs_src := src_path
	if a, a_err := os.get_absolute_path(src_path, context.allocator); a_err == nil && len(a) > 0 {
		abs_src = a
	}
	// A session resume needs every package's AST and materialized bodies, so
	// the candidate check comes before the entry is parsed (the lazy setting
	// applies while parsing). Directory entries never resume. The check is
	// a gate only: it probes the stored header first (no parse), and only a
	// current-version header spends a main-only parse on the pre-load
	// fingerprint comparison. A mismatch retires the candidate before the
	// load, so a stale entry no longer disables interface pruning for the
	// whole build; every doubt keeps the old candidate behaviour. #load
	// programs stay excluded from candidacy exactly as before (their entry
	// is still saved, with a fingerprint, by the guarded save below).
	session_candidate := false
	preload_fp: packages.Fingerprint
	preload_ok := false
	preload_computed := false
	session_gate := cache_on && !entry.is_dir && backend == .Direct && session_persist_enabled()
	if session_gate && !strings.contains(text, "#load") {
		slot := session_slot_key(compiler_fingerprint(), abs_src, test_mode, src_path)
		probe_path := session_persist_path(slot)
		probe_kind, stored_preload := session_persist_probe(probe_path, slot)
		delete(probe_path)
		if probe_kind == .Valid {
			preload_fp, preload_ok = preload_skeleton_fp(text, abs_src)
			preload_computed = true
		}
		session_candidate = session_persist_candidate(probe_kind, stored_preload, preload_fp, preload_ok)
		if session_candidate {
			lazy_bodies = false
			packages.lazy_bodies_enabled = false
		}
	}
	if cache_on {
		cache_prepare_context(&cc, src_path, text, test_mode)
		// When a session candidate exists, interface pruning is off for this
		// build (a stale entry then only costs the unpruned load, never
		// correctness).
		if session_candidate {
			prune_on = false
		}
		if prune_on {
			marker := [1]u8{7}
			packages.fingerprint_add_bytes(&cc.context_key, marker[:])
		}
		if backend == .SSA {
			// The backend choice is part of the cache identity: cached images
			// and incremental state are never shared between backends.
			ssa_flag := [1]u8{2}
			packages.fingerprint_add_bytes(&cc.context_key, ssa_flag[:])
			packages.fingerprint_add_bytes(&cc.seed_fp, ssa_flag[:])
			// Register-allocator mode is part of the identity too: spill and
			// linear produce different machine code for the same program.
			ra_flag := [1]u8{u8(regalloc) + 1}
			packages.fingerprint_add_bytes(&cc.context_key, ra_flag[:])
			packages.fingerprint_add_bytes(&cc.seed_fp, ra_flag[:])
			// The IR pass mode changes emitted code too.
			pass_flag := [1]u8{u8(passes) + 1}
			packages.fingerprint_add_bytes(&cc.context_key, pass_flag[:])
			packages.fingerprint_add_bytes(&cc.seed_fp, pass_flag[:])
		}
		if cache_fast_hit(&cc) {
			if show_timings {
				if cc.hit_code_identity {
					fmt.eprintfln("timings: cache hit (code identity)")
				} else {
					fmt.eprintfln("timings: cache hit")
				}
				fmt.eprintfln("timings: total %.1f ms", time.duration_milliseconds(time.tick_diff(t_total0, time.tick_now())))
			}
			return true
		}
		if backend == .Direct {
			t_ic0 := time.tick_now()
			inc_res, inc_msg := incremental_try_client(out_path, src_path, abs_src, test_mode, show_timings, cc.compiler_fp)
			if show_timings {
				fmt.eprintfln("timings: incremental client %.1f ms (%v)", time.duration_milliseconds(time.tick_diff(t_ic0, time.tick_now())), inc_res)
			}
			if inc_res == .Ok {
				if len(inc_msg) > 0 {
					fmt.eprint(inc_msg)
				}
				if show_timings {
					fmt.eprintfln("timings: total %.1f ms", time.duration_milliseconds(time.tick_diff(t_total0, time.tick_now())))
				}
				return true
			}
		}
	}
	// A build with no (usable) candidate still needs the fingerprint so the
	// session it saves can be gated by the next process. Computed here, after
	// the cache/daemon fast paths above have had their chance to return, and
	// before the entry parse (whose lazy setting the candidate may have
	// forced); the helper restores that setting itself.
	if session_gate && !preload_computed {
		preload_fp, preload_ok = preload_skeleton_fp(text, abs_src)
		preload_computed = true
	}
	if !entry_parse(&entry) {
		return false
	}
	// A test package may keep its own main procedure: the official driver
	// leaves it an ordinary procedure. The checker's context setup is keyed on
	// the name "main", so the entry one is renamed and the testing runner
	// carries the name; the alias keeps references resolving.
	main_alias: packages.Main_Alias
	user_main_in_test := false
	if test_mode {
		user_main_in_test = entry_has_main(&entry)
		if user_main_in_test {
			main_alias = packages.Main_Alias{from = "main", to = rename_entry_main(&entry)}
		}
	}
	// A test package with its own main is served by neither the incremental
	// daemon nor the persistent session.
	can_incremental := !user_main_in_test
	inc_state: ^Incremental_State = nil
	if cache_on && backend == .Direct && can_incremental {
		inc_state = new(Incremental_State)
		// The daemon forked from this state saves sessions itself; it needs
		// the fingerprint of the text this build started from (its own
		// requests refresh it for const edits).
		inc_state.preload_fp = preload_fp
		inc_state.preload_ok = preload_ok
	}
	file := &entry.files[0].file

	diags: diag.List
	defer diag.destroy(&diags)

	ast_file := entry.files[0].ast
	if ast_file != nil && ast_file.lazy_state != nil {
		// Deferred bodies parse from this file's text and token stream;
		// both outlive sema (the tokens are freed when this attempt ends).
		lf := cast(^parser2.Lazy_File)ast_file.lazy_state
		lf.src = file^
		lf.src.line_starts = nil
		lf.src.file_tags = nil
	}


	main_counts_before := Main_Counts{}
	if cache_on {
		main_counts_before = capture_main_counts(ast_file)
	}
	precheck: packages.Fingerprint_Precheck
	if cache_on {
		precheck.callback = cache_precheck
		precheck.user_data = rawptr(&cc)
	}
	manifest_paths: packages.Manifest_Paths
	manifest_ptr: ^packages.Manifest_Paths = nil
	if cache_on {
		manifest_ptr = &manifest_paths
	}
	fp_ptr: ^packages.Fingerprint = nil
	if cache_on {
		fp_ptr = &cc.key
	}
	rewrite_out: ^packages.Rewriting_Context = nil
	if cache_on && inc_state != nil {
		rewrite_out = &inc_state.rewriting
	}
	// Interface pruning for builds: a package with a validated interface
	// manifest is served from its interface and its files are never read.
	pruner_state: Interface_Pruner
	pruner: packages.Package_Pruner
	if prune_on {
		pruner_state.dir = cache_dir()
		pruner_state.compiler_fp = compiler_fingerprint()
		pruner = packages.Package_Pruner{user_data = &pruner_state, try_prune = interface_prune_try}
	}
	defer interface_pruner_destroy(&pruner_state)
	t_load0 := time.tick_now()
	loaded, loaded_ok := packages.load_program(src_path, ast_file, &diags, show_timings, precheck, cc.seed_fp, fp_ptr, manifest_ptr, rewrite_out, pruner, text, entry.asts[1:], main_alias)
	fill_entry_sources(&diags, &entry)
	report_warnings(file, &diags)
	if manifest_ptr != nil && loaded_ok {
		// #load targets are baked into the image but are not source files:
		// register them in the manifest so cache validation and the daemon
		// dependency check stat them like sources (a data-only edit must
		// not hit a stale whole-program cache entry).
		load_files, load_dirs := collect_load_targets(ast_file)
		for lf in load_files {
			found := false
			for ef in manifest_paths.strict { if ef == lf { found = true; break } }
			if !found { append(&manifest_paths.strict, strings.clone(lf, context.allocator)) }
		}
		for ld in load_dirs {
			found := false
			for ed in manifest_paths.dirs { if ed == ld { found = true; break } }
			if !found { append(&manifest_paths.dirs, strings.clone(ld, context.allocator)) }
		}
		delete(load_files)
		delete(load_dirs)
	}
	if cc.hit {
		// An exact hit already matches the manifest; an identity hit has stale
		// stats behind it, so refresh them.
		if cache_on && cc.hit_code_identity {
			cache_write_manifest(&cc, manifest_ptr)
		}
		if show_timings {
			if cc.hit_code_identity {
				fmt.eprintfln("timings: cache hit (code identity)")
			} else {
				fmt.eprintfln("timings: cache hit")
			}
			fmt.eprintfln("timings: total %.1f ms", time.duration_milliseconds(time.tick_diff(t_total0, time.tick_now())))
		}
		return true
	}
	if show_timings {
		fmt.eprintfln("timings: load packages %.1f ms", time.duration_milliseconds(time.tick_diff(t_load0, time.tick_now())))
	}
	if !loaded_ok {
		report_diagnostics(file, &diags)
		if len(diags.items) == 0 {
			fmt.eprintln("odinc: package loading failed without a diagnostic")
		}
		return false
	}

	// Source-layout identity for the persistent emission replay: imported
	// package/file paths and build-tag inclusion plus the entry files, never
	// file contents (see emit_persist_identity). An edit of any file keeps the
	// entry; adding, removing or renaming one changes it.
	emit_identity_fp: packages.Fingerprint
	if cache_on {
		entry_paths := make([]string, len(entry.files))
		for ef, i in entry.files {
			entry_paths[i] = ef.path
		}
		emit_identity_fp = emit_persist_identity(&loaded, abs_src, entry_paths)
		delete(entry_paths)
	}

	// Per-package emission cache. Keys are the index-free package identity
	// (package_emit_keys) with the backend flags folded in; the backend adds a
	// program-shape gate of its own before replaying anything. Its identity for
	// generic specializations is the portable instantiation key, captured below.
	pkg_emit_on := use_pkg_cache && cache_on && backend == .Direct && package_emit_cache_enabled()
	if pkg_emit_on {
		// Index-free per-package identity: an emission record names packages
		// by resolved path, so its entry is shared by every program that has
		// the same package content, wherever discovery put it.
		pkg_emit_keys = package_emit_keys(&loaded, compiler_fingerprint(), backend)
		x64.pkg_emit_cache_init(&pkg_cache, cache_dir(), pkg_emit_keys)
		// Stored records name packages by resolved path, not by the
		// program-local flattened index, so an entry stays valid when a
		// package gets a different index in another program.
		if len(loaded.packages) > 0 {
			paths := make([]string, len(loaded.packages))
			for lp, i in loaded.packages {
				paths[i] = lp.path
			}
			pkg_cache.package_paths = paths
		}
		pkg_cache_ptr = &pkg_cache
	}

	// Package interfaces for the pruned packages. Pure cache: any
	// inconsistency retries from source (the recursive call below).
	iface_load: Interface_Load
	defer interface_load_destroy(&iface_load)
	iface_ptr: ^sema.Package_Interfaces
	has_skips := false
	if prune_on {
		iface_keys := interface_keys(&loaded, compiler_fingerprint())
		iface_load = interface_load(iface_keys)
		iface_load.interfaces.skipped = make(map[int]bool)
		for p, i in loaded.packages {
			if p.skipped {
				iface_load.interfaces.skipped[i] = true
				has_skips = true
			}
		}
		if has_skips {
			interface_collect_pruned_names(&iface_load.interfaces, &loaded)
			if v, dbg := os.lookup_env("ODINC_DEBUG_SKIPPABLE", context.allocator); dbg && v != "" {
				for p, i in loaded.packages {
					if p.skipped {
						fmt.eprintfln("build iface skip pkg %d: %s", i, p.path)
					}
				}
			}
		}
		if has_skips {
			for i in 0 ..< len(iface_load.keys) {
				if !iface_load.interfaces.skipped[i] {
					continue
				}
				if _, hit := iface_load.interfaces.by_package[i]; !hit {
					return compile_and_link(src_path, out_path, test_mode, show_timings, enable_cache, backend, regalloc, passes, llvm_mode, false)
				}
			}
		}
		// A build only consumes an interface for a package whose AST is
		// absent: a parsed package must be checked from source because
		// emission needs its checked bodies.
		for i in 0 ..< len(iface_load.keys) {
			if i == 0 || iface_load.interfaces.skipped[i] {
				continue
			}
			if _, hit := iface_load.interfaces.by_package[i]; hit {
				delete_key(&iface_load.interfaces.by_package, i)
			}
		}
		iface_ptr = &iface_load.interfaces
		if show_timings {
			fmt.eprintfln("timings: interface load %.1f ms (%d hit)", time.duration_milliseconds(time.tick_diff(t_load0, time.tick_now())), iface_load.hits)
		}
	}


	// Reachability seeds from the stored emission records: a pruned body graph
	// cannot be walked, but its records name what it reaches. The seeding is
	// flat (not caller-scoped): a record whose caller is reachable only through
	// the emission-time expansion still names procedures the check must
	// materialize, or the replay of that caller cannot resolve its calls.
	extra_reach: []string
	if has_skips && pkg_cache_ptr != nil {
		extra_reach = x64.pkg_emit_collect_reach(&pkg_cache)
		defer delete(extra_reach)
	}

	if test_mode {
		zero_tests := make([dynamic]string)
		defer delete(zero_tests)
		runner_tests := make([dynamic]string)
		defer delete(runner_tests)
		// Only the entry package's procedures run as tests (the official
		// default; -test-all-packages is not supported). After flattening,
		// imported declarations are merged in too, and they keep their own
		// source ids: entry files are 1..len(entry.files).
		entry_file_count := u32(len(entry.files))
		for &tp in ast_file.procs {
			if tp.source_id != 0 && tp.source_id > entry_file_count {
				continue
			}
			if !tp.is_test || tp.is_foreign {
				continue
			}
			if len(tp.params) == 0 {
				append(&zero_tests, tp.name)
			} else if len(tp.params) == 1 && test_param_is_testing_t(tp.params[0]) {
				append(&runner_tests, tp.name)
			} else {
				fmt.eprintfln("odinc: test procedure '%s' must take no arguments or one '^testing.T'", tp.name)
				return false
			}
		}
		if len(zero_tests) + len(runner_tests) == 0 {
			fmt.eprintln("odinc: no @(test) procedures found")
			return false
		}
		synth_main: ast.Proc
		// The backend takes the procedure named "main" as the entry point. A
		// test package's own main was renamed before checking (see
		// rename_entry_main), so the runner always carries the name.
		synth_main.name = "main"
		body := make([dynamic]^ast.Stmt, 0, len(zero_tests) + 2)
		defer delete(body)
		for tn in zero_tests {
			call_expr := new(ast.Expr)
			call_expr.kind = .Call
			call_expr.name = tn
			call_expr.pos = 0
			st := new(ast.Stmt)
			st.kind = .Expr
			st.expr = call_expr
			append(&body, st)
		}
		if len(runner_tests) > 0 {
			// Same shape the official backend generates: hand
			// []testing.Internal_Test{{pkg, name, proc}, ...} to the runner
			// and return its status.
			runner_call := synth_testing_runner_call(ast_file, ast_file.package_name, runner_tests[:])
			not_ok := new(ast.Expr)
			not_ok.kind = .Unary
			not_ok.unary_op = .Not
			not_ok.left = runner_call
			ret_fail := new(ast.Stmt)
			ret_fail.kind = .Return
			ret_fail.expr = synth_int_literal(1)
			if_stmt := new(ast.Stmt)
			if_stmt.kind = .If
			if_stmt.cond = not_ok
			if_stmt.body = []^ast.Stmt{ret_fail}
			append(&body, if_stmt)
			ret_ok := new(ast.Stmt)
			ret_ok.kind = .Return
			ret_ok.expr = synth_int_literal(0)
			append(&body, ret_ok)
			int_te := new(ast.Type_Expr)
			int_te.kind = .Named
			int_te.name = "int"
			synth_main.return_type = int_te
		}
		synth_main.body = body[:]
		new_procs := make([]ast.Proc, len(ast_file.procs) + 1)
		copy(new_procs, ast_file.procs)
		new_procs[len(ast_file.procs)] = synth_main
		ast_file.procs = new_procs
	}

	t_sema0 := time.tick_now()
	program: checked.Program
	checked_ok: bool
	// Persistent session resume: a previous daemon (or build) left its checker
	// session on disk for this exact program identity. The entry is
	// re-validated during the import (type table fingerprint, program shape,
	// every procedure's checked-content hash); the procedures edited since it
	// was saved are then re-checked exactly like a daemon request would.
	session_warm := false
	session_entry: Session_Persist
	memo: Proc_Hash_Memo
	memo_ready := false
	defer session_persist_destroy(&session_entry)
	if cache_on && inc_state != nil && backend == .Direct && !has_skips && !entry.is_dir && session_persist_enabled() && !load_gate_blocked(ast_file, main_counts_before) {
		// The skeleton and all later body-hash comparisons use a main-only
		// parse (see parse_main_baseline_file), for both the entry check
		// here and the daemon baseline below.
		new_ast := parse_main_baseline_file(inc_state, src_path, text, abs_src, &diags)
		if new_ast != nil {
			skel_now := fp_with_flattened_loads(hash_file_skeleton(new_ast, main_counts_before), ast_file)
			t_sl0 := time.tick_now()
			session_entry = session_persist_load(abs_src, cc.compiler_fp, test_mode, loaded.imports_fp, skel_now, main_counts_before.procs, &loaded, ast_file, src_path)
			if show_timings {
				fmt.eprintfln("timings: session entry load %.1f ms", time.duration_milliseconds(time.tick_diff(t_sl0, time.tick_now())))
			}
		}
		if session_entry.valid {
			t_sw0 := time.tick_now()
			if session_persist_import(&session_entry, &inc_state.session, ast_file, &diags, &memo) {
				memo_ready = true
				// The session matches the stored source, not necessarily the
				// current text: start the edit bookkeeping from the stored body
				// hashes so exactly the edited procedures are re-checked.
				// Baselines come from the main-only parse above, exactly like
				// a daemon request (the session's own AST is the flattened
				// program, which package loading const-folded differently).
				incremental_finalize_baseline(inc_state, new_ast, main_counts_before, loaded.imports_fp, emit_identity_fp, cc.compiler_fp, manifest_paths, test_mode, cache_dir(), abs_src, &loaded, text, nil, src_path)
				inc_state.skel_hash = fp_with_flattened_loads(inc_state.skel_hash, ast_file)
				inc_state.skel_base_hash = fp_with_flattened_loads(inc_state.skel_base_hash, ast_file)
				copy(inc_state.body_hashes, session_entry.body_hashes)
				// A restored session cannot prove its stored line data matches
				// the current text, so every position-bearing main-file
				// procedure is re-checked (see incremental_apply_body_edits).
				changed_warm, edit_ok := incremental_apply_body_edits(inc_state, new_ast, &diags, text, true)
				rechecked_apd: [dynamic]int
				defer delete(rechecked_apd)
				if edit_ok {
					for ai in changed_warm {
						append(&rechecked_apd, ai)
					}
					if len(session_entry.dirty_files) > 0 {
						// The entry's package records differ only inside procedure
						// bodies: re-check the edited imported procedures from
						// their new text through the same edit path a daemon
						// request uses. Any doubt discards the restored session.
						dep_apd, dep_ok := incremental_resume_dep_edits(inc_state, session_entry.dirty_files, &diags)
						if dep_ok {
							for ai in dep_apd {
								append(&rechecked_apd, ai)
							}
							delete(dep_apd)
							// The entry no longer describes this session's package
							// identities: no session save from here on (the
							// daemon spawned below inherits the flag).
							inc_state.session_save_disabled = true
						} else {
							if session_persist_debug() {
								fmt.eprintfln("session persist: dependency body edits failed (%d diagnostics)", len(diags.items))
								for d in diags.items {
									fmt.eprintfln("  diag: %s", d.message)
								}
							}
							edit_ok = false
						}
					}
				}
				if edit_ok {
					// The memo was seeded with the stored hashes: the procedures
					// just re-checked no longer match it.
					if memo_ready {
						for ai in rechecked_apd {
							if ai < 0 || ai >= len(inc_state.session.proc_index_of_apd) {
								continue
							}
							pi := inc_state.session.proc_index_of_apd[ai]
							if pi >= 0 && pi < len(memo.done) {
								memo.done[pi] = false
							}
						}
					}
					session_warm = true
					program = inc_state.session.program
					checked_ok = true
					// An edit replay may have changed the main file's
					// declaration counts (a served procedure addition);
					// the save below pairs these counts with the session's
					// body hashes, which the edit path already updated.
					main_counts_before = inc_state.main_counts
				} else if session_persist_debug() {
					fmt.eprintfln("session persist: edit replay failed (%d diagnostics)", len(diags.items))
					for d in diags.items {
						fmt.eprintfln("  diag: %s", d.message)
					}
				}
				if !edit_ok && inc_state.session.reach_shrank {
					// The persisted emission entry starts replays from its
					// stored reach set, which now over-approximates the
					// program: drop it so this build emits fully and stores a
					// consistent entry.
					emit_persist_remove(emit_persist_key(cc.compiler_fp, backend, regalloc, passes, test_mode, emit_identity_fp))
				}
			}
			if show_timings {
				fmt.eprintfln("timings: session resume %.1f ms%s", time.duration_milliseconds(time.tick_diff(t_sw0, time.tick_now())), "" if session_warm else " (rejected)")
			}
			if !session_warm {
				// The imported state is discarded; the full check below builds
				// its own program and session.
				session_entry.valid = false
				// The memo was seeded with the restored session's hashes and
				// only the procedures re-checked during the attempt were
				// invalidated. The fallback check builds a different program:
				// keeping it would let the emission replay serve the old bytes
				// for a procedure whose checked content changed, and the next
				// session entry would record hashes that do not describe its
				// stored procedure records.
				proc_hash_memo_destroy(&memo)
				memo_ready = false
			}
		}
	}
	if !session_warm {
		// The resume attempt's diagnostics are discarded: a rejected session
		// (or a failed baseline parse) leaves its errors in this list, and the
		// full check below re-reports what is actually wrong - keeping them
		// printed every error twice. Clear rather than destroy: the source
		// map built by the load still describes every file of the program.
		diag.clear(&diags)
		// Builds check the entry package whole, exactly like `check` above:
		// reachable-only pruning applies to imported packages only. (The
		// build path has never honored ODINC_DEBUG_FULL_CHECK; that knob
		// keeps its check-only meaning.)
		full_entry_package := true
		// capture_insts is always on: the canonical procedure order sorts by
		// a specialization's portable instantiation key, and a build that did
		// not capture it (plain, cache off) would order the same program
		// differently than a cached build (docs/export_data_design.md M8.199).
		if cache_on && inc_state != nil {
			program, checked_ok = sema.check_with_session(ast_file, &diags, true, show_timings, &inc_state.session, true, iface_ptr, extra_reach, full_entry_package)
		} else {
			program, checked_ok = sema.check(ast_file, &diags, true, show_timings, false, nil, nil, iface_ptr, true, extra_reach, full_entry_package)
		}
	}
	if show_timings && !session_warm {
		fmt.eprintfln("timings: sema %.1f ms", time.duration_milliseconds(time.tick_diff(t_sema0, time.tick_now())))
	}
	if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" && has_skips {
		empty := 0
		iface := 0
		for &p in program.procs {
			if p.is_foreign { continue }
			if len(p.stmts) == 0 { empty += 1 }
			if p.from_interface { iface += 1 }
		}
		fmt.eprintfln("build interface: checked=%d empty_bodies=%d from_iface=%d ok=%v", len(program.procs), empty, iface, checked_ok)
	}
	if !checked_ok {
		// A pruned attempt that failed may simply lack interface data:
		// retry once from source (never in a loop, the retry cannot prune).
		// The retry is a plain build and keeps the package emission store: its
		// full check instantiates what the pruned attempt only materialized
		// from an interface, so the missing records are captured there (a
		// pruned attempt is read-only for the store) and a later pruned
		// attempt can replay them.
		if has_skips {
			if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" {
				fmt.eprintfln("build interface: check failed with %d pruned package(s), retrying", len(iface_load.interfaces.skipped))
				for di in diags.items {
					fmt.eprintfln("  attempt diag: %s (pos %d file %q)", di.message, di.pos, di.file)
				}
			}
			return compile_and_link(src_path, out_path, test_mode, show_timings, enable_cache, backend, regalloc, passes, llvm_mode, false)
		}
		report_diagnostics(file, &diags)
		if len(diags.items) == 0 {
			fmt.eprintln("odinc: semantic check failed without a diagnostic")
		}
		return false
	}
	if no_entry_point && build_mode != .Dynamic_Library {
		// -no-entry-point on an executable target is compile-only: with no
		// entry point there is nothing to link, and the reference produces no
		// output file either.
		return true
	}
	if dump_path, dump_ok := os.lookup_env("ODINC_DEBUG_DUMP_PROGRAM", context.allocator); dump_ok && dump_path != "" {
		dump_program(dump_path, &program)
	}
	if has_skips && (iface_load.interfaces.abandoned || (iface_load.interfaces.incomplete && !prune_incomplete_retry_bypassed())) {
		if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" {
			fmt.eprintfln("build interface: abandoned=%v incomplete=%v, retrying", iface_load.interfaces.abandoned, iface_load.interfaces.incomplete)
		}
		// The retry keeps the package emission store (see the check-failed
		// retry above).
		return compile_and_link(src_path, out_path, test_mode, show_timings, enable_cache, backend, regalloc, passes, llvm_mode, false)
	}
	if prune_on {
		// Populate the store from builds too, exactly like `check` does.
		t_ifsv0 := time.tick_now()
		saved := interface_save(iface_load.keys, &program)
		if show_timings {
			fmt.eprintfln("timings: interface cache %d hit, %d saved (%.1f ms)", iface_load.hits, saved, time.duration_milliseconds(time.tick_diff(t_ifsv0, time.tick_now())))
		}
		if program.iface_skippable != nil {
			for i in 1 ..< len(loaded.packages) {
				if !program.iface_skippable[i] {
					continue
				}
				ipath := iface_path(cache_dir(), iface_load.keys[i])
				exists := os.exists(ipath)
				delete(ipath)
				if !exists {
					continue
				}
				interface_manifest_write(cache_dir(), compiler_fingerprint(), i, &loaded.packages[i])
			}
		}
	}
	// The daemon keeps the checked session in memory; a pruned session has
	// interface-backed procedures for the pruned packages, so it is not used
	// as a baseline.
	if cache_on && inc_state != nil && !has_skips && !session_warm {
		// Baseline from a main-only parse (see parse_main_baseline_file);
		// the flattened AST would disagree with every later daemon/resume
		// comparison. Fall back to the flattened file if that parse fails.
		// A directory entry's main-edit path handles entry file 0 only; the
		// baseline is that file's own parse (its text, not the package's
		// combined text).
		main_path := abs_src
		main_file_text := text
		if entry.is_dir && len(entry.files) > 0 {
			main_path = entry.files[0].path
			main_file_text = entry.files[0].text
		}
		if bf := parse_main_baseline_file(inc_state, main_path, main_file_text, main_path, &diags); bf != nil {
			incremental_finalize_baseline(inc_state, bf, main_counts_before, loaded.imports_fp, emit_identity_fp, cc.compiler_fp, manifest_paths, test_mode, cache_dir(), abs_src, &loaded, main_file_text, &entry, src_path)
			inc_state.skel_hash = fp_with_flattened_loads(inc_state.skel_hash, ast_file)
			inc_state.skel_base_hash = fp_with_flattened_loads(inc_state.skel_base_hash, ast_file)
		} else {
			incremental_finalize_baseline(inc_state, ast_file, main_counts_before, loaded.imports_fp, emit_identity_fp, cc.compiler_fp, manifest_paths, test_mode, cache_dir(), abs_src, &loaded, main_file_text, &entry, src_path)
			if entry.is_dir {
				// The main-edit baseline could not be built from entry file 0
				// alone; the daemon must not serve this program.
				inc_state.serve_disabled = true
			}
		}
	}

	t_emit0 := time.tick_now()
	if llvm_mode != .Off {
		t_ll0 := time.tick_now()
		if !llvm_emit(&program, out_path, llvm_mode) {
			return false
		}
		if show_timings {
			fmt.eprintfln("timings: llvm %.1f ms", time.duration_milliseconds(time.tick_diff(t_ll0, time.tick_now())))
			fmt.eprintfln("timings: total %.1f ms", time.duration_milliseconds(time.tick_diff(t_total0, time.tick_now())))
		}
		return true
	}
	// Persistent emission replay (ODINC_CACHE=all): load the previous
	// module's replay state for this exact program identity so unchanged
	// procedures are replayed instead of re-emitted. The entry is re-validated
	// against the checked program; any mismatch is a full emission.
	persist_on := cache_on && backend == .Direct && emit_persist_enabled() && !has_skips
	persist: Emit_Persist
	persist_key: packages.Fingerprint
	replay_cache: x64.Emit_Cache
	emit_cache_ptr: ^x64.Emit_Cache = nil
	changed_procs: []int
	emit_stats: x64.Emit_Stats
	defer emit_persist_destroy(&persist)
	defer proc_hash_memo_destroy(&memo)
	if persist_on {
		persist_key = emit_persist_key(cc.compiler_fp, backend, regalloc, passes, test_mode, emit_identity_fp)
		if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" {
			fmt.eprintfln("emit replay key: %016x %016x (compiler %016x %016x identity %016x %016x)",
				persist_key.a, persist_key.b, cc.compiler_fp.a, cc.compiler_fp.b, emit_identity_fp.a, emit_identity_fp.b)
		}
		if memo_ready && len(memo.hashes) != len(program.procs) {
			// Re-checks can append procedures: the restored memo no longer
			// covers the program.
			proc_hash_memo_destroy(&memo)
			memo_ready = false
		}
		if !memo_ready {
			memo = proc_hash_memo_init(&program)
			memo_ready = true
		}
		t_pl0 := time.tick_now()
		persist = emit_persist_load(persist_key)
		emit_cache_ptr = &replay_cache
		if changed, usable := emit_persist_usable(&persist, &program, backend, &memo); usable {
			replay_cache = persist.cache
			changed_procs = changed
		}
		if show_timings {
			fmt.eprintfln("timings: emit replay load %.1f ms (%d changed)", time.duration_milliseconds(time.tick_diff(t_pl0, time.tick_now())), len(changed_procs))
		}
	}
	// Strict replay: every reachable procedure of a pruned package must come
	// from the package emission store, or emission aborts and the build
	// retries from source.
	if has_skips && pkg_cache_ptr != nil {
		pkg_cache.read_only = true
		pkg_cache.pruned = make([]bool, len(loaded.packages))
		for p, i in loaded.packages {
			pkg_cache.pruned[i] = p.skipped
		}
		pkg_cache.require_replay = make([]bool, len(program.procs))
		for &p, i in program.procs {
			// Only foreign stubs are exempt. The backend lowers them from the
			// name and signature, which the interface carries, so a missing
			// record cannot lose a body. Builtin wrappers are NOT exempt:
			// every base:runtime procedure is marked one by the package
			// loader (packages.odin), and plenty of them have real bodies -
			// a refused replay would emit an empty stub for them instead.
			// A stub declaration has no body by definition, so the empty
			// body the emitter produces is what a full build produces too.
			if p.is_foreign || p.is_stub {
				continue
			}
			pi := types.package_index_of_name(p.name)
			if pi > 0 && pi < len(pkg_cache.pruned) && pkg_cache.pruned[pi] {
				pkg_cache.require_replay[i] = true
			}
		}
	}
	// A daemon forked from this build inherits its link cache: populate it here
	// so the first served request patches the seed's link (~2 ms) instead of
	// rebuilding it (~20 ms). The retained data lives in an arena the daemon
	// keeps alongside the cache; a build that will not spawn a daemon passes
	// nil and allocates nothing.
	link_ar := arena.make()
	link_kept := false
	defer if !link_kept {
		arena.destroy(&link_ar)
	}
	link_cache_ptr: ^linker.Link_Cache = nil
	link_generation: u64 = 0
	if inc_state != nil && !has_skips && !inc_state.serve_disabled && !incremental_disabled() && cache_feature_enabled(.Link_Cache) {
		link_cache_ptr = &inc_state.link_cache
		link_generation = inc_state.link_cache.generation
	}
	image, emit_ok := emit_and_link_impl(&program, show_timings, emit_cache_ptr, changed_procs, context.allocator, &emit_stats, backend, regalloc, passes, pkg_cache_ptr, link_cache_ptr, arena.allocator(&link_ar))
	if link_cache_ptr != nil && inc_state.link_cache.generation != link_generation {
		arena.destroy(&inc_state.link_cache_arena)
		inc_state.link_cache_arena = link_ar
		link_kept = true
	}
	if !emit_ok {
		// A pruned attempt aborts on the first procedure it cannot replay.
		// The retry keeps the package emission store (see the check-failed
		// retry above): the full run captures the records the pruned attempt
		// could only miss, so the next pruned attempt replays instead of
		// missing forever.
		if has_skips {
			if v, dbg := os.lookup_env("ODINC_DEBUG_PKG_EMIT", context.allocator); dbg && v != "" && v != "0" {
				fmt.eprintfln("build interface: emission replay miss at %q, retrying from source", pkg_cache.abort_name)
			}
			return compile_and_link(src_path, out_path, test_mode, show_timings, enable_cache, backend, regalloc, passes, llvm_mode, false)
		}
		return false
	}
	if persist_on {
		// A pure replay produced no new bytes: the entry on disk already holds
		// this module, so rewriting it would only cost the export and write.
		if !(emit_stats.replayed && emit_stats.procs_emitted == 0) {
			t_ps0 := time.tick_now()
			emit_persist_save(persist_key, emit_cache_ptr, &program, &memo)
			if show_timings {
				fmt.eprintfln("timings: emit replay save %.1f ms", time.duration_milliseconds(time.tick_diff(t_ps0, time.tick_now())))
			}
		}
	}
	if cache_on && inc_state != nil && !has_skips && !entry.is_dir && session_persist_enabled() && !inc_state.session_save_disabled && !load_gate_blocked(ast_file, main_counts_before) {
		t_ss0 := time.tick_now()
		// Reuse the memo the emission replay just filled when it still covers
		// the program: hashing every procedure again for the session identity
		// block is the save's largest pure overhead.
		memo_s := memo
		fresh_memo := false
		if !memo_ready || len(memo.hashes) != len(inc_state.session.program.procs) {
			memo_s = proc_hash_memo_init(&inc_state.session.program)
			fresh_memo = true
		}
		if session_persist_save(&inc_state.session, ast_file, main_counts_before, inc_state.body_hashes, loaded.imports_fp, cc.compiler_fp, inc_state.skel_hash, test_mode, abs_src, &memo_s, preload_fp, preload_ok, &loaded, src_path) {
			session_persist_trim()
		}
		if fresh_memo {
			proc_hash_memo_destroy(&memo_s)
		}
		if show_timings {
			fmt.eprintfln("timings: session persist save %.1f ms", time.duration_milliseconds(time.tick_diff(t_ss0, time.tick_now())))
		}
	}
	if show_timings && emit_stats.replayed {
		fmt.eprintfln("timings: emit replay (%d replayed, %d emitted)", emit_stats.procs_replayed, emit_stats.procs_emitted)
	}
	if show_timings && emit_split_debug() {
		fmt.eprintfln("timings: emit split: setup %.1f ms, loop %.1f ms, finish %.1f ms (fold %.1f), store %.1f ms",
			emit_stats.split_setup_ms, emit_stats.split_loop_ms, emit_stats.split_finish_ms, emit_stats.split_fold_ms, emit_stats.split_store_ms)
	}
	defer delete(image)
	t_wr0 := time.tick_now()
	if !write_image_file(out_path, image) {
		fmt.eprintfln("odinc: could not write '%s'", out_path)
		return false
	}
	if show_timings {
		fmt.eprintfln("timings: write %.1f ms", time.duration_milliseconds(time.tick_diff(t_wr0, time.tick_now())))
	}
	if cache_on {
		// Keep a pruned image out of the full build's content space (see the
		// marker on context_key above).
		if has_skips {
			marker := [1]u8{7}
			packages.fingerprint_add_bytes(&cc.key, marker[:])
		}
		t_cs0 := time.tick_now()
		if cache_store(cc.key, image) {
			cache_write_manifest(&cc, manifest_ptr)
		}
		if show_timings {
			fmt.eprintfln("timings: image store %.1f ms", time.duration_milliseconds(time.tick_diff(t_cs0, time.tick_now())))
		}
		if inc_state != nil && !has_skips && !inc_state.serve_disabled {
			// Hand the just-built emission to the daemon: the fork inherits
			// this module's replay state, so its first request replays the
			// unchanged procedures instead of emitting all of them again.
			// The daemon re-validates any cache against the program before
			// using it (the same validation a persisted entry goes through),
			// so a stale handoff can only cost a full emission, never bytes.
			if emit_cache_ptr != nil {
				inc_state.emit_cache = replay_cache
			}
			// Warm the load gate and the flattened #load fingerprint before
			// the fork: both walk the whole flattened program (~25 ms each on
			// OLS) and the session's AST is final here, so the daemon's first
			// served request would otherwise pay for them. file_load_entries
			// already ran for the session-save gate above, so this is usually
			// a stat validation of its cache.
			if !inc_state.load_gate_known {
				inc_state.load_gate_verdict = load_gate_blocked(inc_state.session.file, inc_state.main_counts)
				inc_state.load_gate_known = true
			}
			if !inc_state.flattened_load_known {
				inc_state.flattened_load_fp, inc_state.flattened_load_has = file_load_fp(inc_state.session.file)
				inc_state.flattened_load_known = true
			}
			t_sp0 := time.tick_now()
			incremental_spawn_server(inc_state)
			if show_timings {
				fmt.eprintfln("timings: daemon spawn %.1f ms", time.duration_milliseconds(time.tick_diff(t_sp0, time.tick_now())))
			}
		}
	}
	if show_timings {
		fmt.eprintfln("timings: total %.1f ms", time.duration_milliseconds(time.tick_diff(t_total0, time.tick_now())))
	}
	return true
}

// llvm_emit renders the program as LLVM IR text and, in Compile mode, asks the
// external toolchain to build the output binary. Dump mode only writes the
// text, so it works without any LLVM tool installed; clang is never invoked
// outside the explicitly requested path.
@(private)
llvm_emit :: proc(program: ^checked.Program, out_path: string, mode: Llvm_Mode) -> bool {
	m: ir.Lower_Module
	ir.lower_module_init(&m, program)
	defer ir.lower_module_destroy(&m)

	text, ok, reason := llvm.emit_program(&m)
	if !ok {
		fmt.eprintfln("odinc: llvm backend: %s", reason)
		delete(reason)
		return false
	}
	defer delete(text)

	ll_path := fmt.aprintf("%s.ll", out_path)
	defer delete(ll_path)
	if write_err := os.write_entire_file(ll_path, transmute([]u8)text); write_err != nil {
		fmt.eprintfln("odinc: could not write '%s': %v", ll_path, write_err)
		return false
	}
	if mode == .Dump {
		fmt.eprintfln("odinc: wrote LLVM IR to %s", ll_path)
		return true
	}

	cc := "clang"
	cc_path := llvm.find_in_path(cc, context.allocator)
	defer delete(cc_path)
	if len(cc_path) == 0 {
		fmt.eprintfln("odinc: -backend:llvm requires '%s' on PATH", cc)
		return false
	}

	cmd := []string{cc_path, "-Wno-override-module", "-x", "ir", ll_path, "-O2", "-o", out_path}
	state, out, err_out, exec_err := os.process_exec(os.Process_Desc{command = cmd}, context.allocator)
	defer {
		delete(out)
		delete(err_out)
	}
	if exec_err != nil {
		fmt.eprintfln("odinc: could not run '%s': %v", cc_path, exec_err)
		return false
	}
	if state.exit_code != 0 {
		if len(err_out) > 0 {
			fmt.eprint(string(err_out))
		}
		fmt.eprintfln("odinc: '%s' failed with exit code %d", cc_path, state.exit_code)
		return false
	}
	return true
}
