package packages

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "../ast"
import "../diag"
import "../lexer"
import "../parser"
import arena "../arena"
import "../source"

foreign import libc "system:c"
foreign libc {
	pthread_create :: proc(thread: ^u64, attr: rawptr, start_routine: proc "c" (rawptr) -> rawptr, arg: rawptr) -> i32 ---
	pthread_join   :: proc(thread: u64, retval: rawptr) -> i32 ---
}

Parse_File_Result :: struct {
	parsed: ^ast.File,
	loc:    ^File_Loc,
	lex_ok: bool,
	parse_ok: bool,
	diags:  diag.List,
}

Parse_Worker_Job :: struct {
	paths:         []string,
	datas:         [][]u8,
	included:      []bool,
	defined_names: map[string]bool,
	results:       []Parse_File_Result,
	worker_id:     int,
	worker_count:  int,
}


Loaded :: struct {
	// Owned source byte buffers for imported files (the main text is borrowed).
	texts: [dynamic][]u8,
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
	// Original top-level name -> name in the flattened program.
	symbols: map[string]string,
	scoped_names: map[string]bool,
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
Load_Context :: struct {
	root_checked: bool,
	root_found: bool,
	root: string,
	packages:   [dynamic]Package,
	by_path:    map[string]int,
	spec_cache: map[string]string,
	loaded:     ^Loaded,
	diags:      ^diag.List,
	main_file:  ^ast.File,
	types_seen: map[^ast.Type_Expr]bool,
	rewrite_file_idx: int,
	file_locs:  map[^ast.File]^File_Loc,
	locs:       [dynamic]^File_Loc,
	missing_member_positions: [dynamic]int,
	owned_mangle_bytes: [dynamic][]u8,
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
}

// Mutates main_file in place: recursively loads imports, flattens all imported
// declarations into main_file with mangled top-level names, rewrites qualified
// and unqualified references, and moves ownership lists into main_file.
load_program :: proc(main_path: string, main_file: ^ast.File, diags: ^diag.List) -> (loaded: Loaded, ok: bool) {
	if main_file == nil {
		diag.add(diags, 0, "cannot load packages for a missing main file")
		return loaded, false
	}

	ctx := Load_Context{
		loaded    = &loaded,
		diags     = diags,
		main_file = main_file,
		ok        = true,
	}
	defer destroy_context(&ctx)

	main_abs, abs_ok := make_abs_path(main_path)
	if !abs_ok {
		main_abs = strings.clone(main_path, context.allocator)
	}
	main_dir := strings.clone(os.dir(main_abs), context.allocator)

	main_files: [dynamic]^ast.File
	append(&main_files, main_file)
	append(&ctx.packages, Package{
		path  = main_abs,
		dir   = main_dir,
		files = main_files,
		state = .InProgress,
	})
	ctx.by_path[main_abs] = 0

	if !load_package_imports(&ctx, 0) {
		ctx.ok = false
	}

	if !ctx.ok {
		// Nothing has been flattened yet. Destroy imported AST files, but keep
		// the main file (and loaded texts for destroy_loaded) safe to destroy.
		destroy_imported_files(&ctx)
		return loaded, false
	}

	build_symbols(&ctx)
	flush_mangle_bytes(&ctx)
	mangle_declarations(&ctx)
	rewrite_all_files(&ctx)

	if !ctx.ok {
		// Rewriting failed. Mangled strings live in main_file.owned_bytes, so
		// main_file remains safe to destroy; drop the imported AST files.
		destroy_imported_files(&ctx)
		return loaded, false
	}

	merge_into_main(&ctx)
	return loaded, true
}

@(private)
destroy_imported_files :: proc(ctx: ^Load_Context) {
	for i in 1 ..< len(ctx.packages) {
		for &f in ctx.packages[i].files {
			if f != nil {
				ast.destroy_file(f)
				f = nil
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
		delete(pkg.files)
		delete(pkg.aliases)
		delete(pkg.symbols)
		if pkg.scoped_names != nil { delete(pkg.scoped_names) }
	}
	delete(ctx.packages)
	delete(ctx.by_path)
	if ctx.spec_cache != nil {
		for k, v in ctx.spec_cache {
			delete(k)
			delete(v)
		}
		delete(ctx.spec_cache)
	}
	delete(ctx.types_seen)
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
	append(&files, strings.clone(file_path, context.allocator))
	return Resolved_Target{key = key, dir = dir, files = files}, true
}

@(private)
collection_root :: proc(ctx: ^Load_Context) -> (string, bool) {
	if ctx.root_checked {
		return ctx.root, ctx.root_found
	}
	ctx.root_checked = true
	if env_root, found := os.lookup_env("ODIN_ROOT", context.allocator); found && env_root != "" {
		ctx.root = env_root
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

@(private)
resolve_import_target :: proc(ctx: ^Load_Context, parent_loc: ^File_Loc, parent_dir, import_path: string, pos: int) -> (Resolved_Target, bool) {
	if import_path == "" {
		add_at_loc(ctx, parent_loc, pos, "package import path is empty")
		return {}, false
	}

	resolved: string
	coll_dirs := [3]string{"core", "base", "vendor"}
	for coll_dir in coll_dirs {
		prefix_len := len(coll_dir) + 1
		if len(import_path) > prefix_len && strings.has_prefix(import_path, coll_dir) && import_path[len(coll_dir)] == ':' {
			rest := import_path[prefix_len:]
			root, root_ok := collection_root(ctx)
			if !root_ok {
				add_at_loc(ctx, parent_loc, pos, "could not find imported package '%s' (set ODIN_ROOT)", import_path)
				return {}, false
			}
			joined, jerr := os.join_path({root, coll_dir, rest}, context.allocator)
			if jerr != nil {
				add_at_loc(ctx, parent_loc, pos, "could not resolve package import '%s'", import_path)
				return {}, false
			}
			defer delete(joined)
			abs, ok := make_abs_path(joined)
			if !ok {
				add_at_loc(ctx, parent_loc, pos, "could not find imported package '%s'", import_path)
				return {}, false
			}
			resolved = abs
			break
		}
	}
	if resolved == "" && os.is_absolute_path(import_path) {
		abs, ok := make_abs_path(import_path)
		if !ok {
			add_at_loc(ctx, parent_loc, pos, "could not resolve package import '%s'", import_path)
			return {}, false
		}
		resolved = abs
	} else if resolved == "" {
		joined, jerr := os.join_path({parent_dir, import_path}, context.allocator)
		if jerr != nil {
			add_at_loc(ctx, parent_loc, pos, "could not resolve package import '%s'", import_path)
			return {}, false
		}
		abs, ok := make_abs_path(joined)
		delete(joined)
		if !ok {
			add_at_loc(ctx, parent_loc, pos, "could not resolve package import '%s'", import_path)
			return {}, false
		}
		resolved = abs
	}
	defer delete(resolved)

	if os.is_dir(resolved) {
		entries, derr := os.read_all_directory_by_path(resolved, context.allocator)
		if derr != nil {
			add_at_loc(ctx, parent_loc, pos, "could not read package directory '%s': %s", import_path, os.error_string(derr))
			return {}, false
		}
		defer os.file_info_slice_delete(entries, context.allocator)

		odin_files := make([dynamic]string)
		for fi in entries {
			// Test-only files belong to `odin test`, not to normal imports of a package.
			if fi.type == .Regular && strings.has_suffix(fi.name, ".odin") && !strings.has_suffix(fi.name, "_test.odin") && !filename_excludes(fi.name) {
				abs, ok := make_abs_path(fi.fullpath)
				if ok {
					append(&odin_files, abs)
				} else {
					append(&odin_files, strings.clone(fi.fullpath, context.allocator))
				}
			}
		}
		slice.sort(odin_files[:])

		if len(odin_files) == 0 {
			for p in odin_files {
				delete(p)
			}
			delete(odin_files)
			add_at_loc(ctx, parent_loc, pos, "package import '%s' contains no .odin files", import_path)
			return {}, false
		}

		return Resolved_Target{
			key   = strings.clone(resolved, context.allocator),
			dir   = strings.clone(resolved, context.allocator),
			files = odin_files,
		}, true
	}

	if os.is_file(resolved) {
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
		if os.is_file(candidate) {
			abs, ok := make_abs_path(candidate)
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

@(private)
build_directive_excludes :: proc(text: string) -> bool {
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
load_package_imports :: proc(ctx: ^Load_Context, pkg_index: int) -> bool {
	ctx.packages[pkg_index].state = .InProgress
	if len(ctx.packages[pkg_index].files) == 0 {
		// Package whose files are all excluded by build directives (e.g.
		// the documentation-only base:intrinsics): load as an empty package.
		ctx.packages[pkg_index].state = .Done
		return true
	}

	ok := true
	file_count := len(ctx.packages[pkg_index].files)
	for file_idx in 0 ..< file_count {
		file := ctx.packages[pkg_index].files[file_idx]
		if file == nil {
			continue
		}
		parent_loc := file_loc_of(ctx, file)
		for imp in file.imports {
			target_idx, import_ok := load_import(ctx, pkg_index, imp, parent_loc)
			if !import_ok {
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
				add_at_loc(ctx, parent_loc, imp.pos, "imported package '%s' has no package name", imp.path)
				ok = false
				continue
			}

			pkg := &ctx.packages[pkg_index]
			if existing, exists := pkg.aliases[alias]; exists {
				if existing == target_idx {
					continue
				}
				add_at_loc(ctx, parent_loc, imp.pos, "duplicate import alias '%s'", alias)
				ok = false
				continue
			}
			pkg.aliases[alias] = target_idx
		}
	}

	if ok {
		ctx.packages[pkg_index].state = .Done
	} else {
		ctx.packages[pkg_index].state = .Failed
	}
	return ok
}

scan_defined_names :: proc(text: string, names: ^map[string]bool) #no_bounds_check {
	tlen := len(text)
	p := 0
	for p < tlen {
		line_start := p
		for p < tlen && text[p] != '\n' {
			p += 1
		}
		line := text[line_start:p]
		p += 1
		llen := len(line)
		if llen == 0 {
			continue
		}
		c0 := line[0]
		is_alpha := (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_'
		if !is_alpha {
			continue
		}
		i := 1
		for i < llen {
			ch := line[i]
			if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' {
				i += 1
			} else {
				break
			}
		}
		j := i
		for j < llen && (line[j] == ' ' || line[j] == '\t') {
			j += 1
		}
		if j + 1 < llen && line[j] == ':' && line[j + 1] == ':' {
			names^[line[:i]] = true
		}
	}
}

@(private)
parse_one_import_file :: proc(job: ^Parse_Worker_Job, fi: int) {
	file_path := job.paths[fi]
	data := job.datas[fi]
	res := &job.results[fi]
	src: source.File
	source.file_init(&src, file_path, string(data))
	tokens := lexer.lex_all(&src, &res.diags)
	res.lex_ok = len(res.diags.items) == 0
	if res.lex_ok {
		parsed, parse_ok := parser.parse_with_defined(&src, tokens, &res.diags, job.defined_names)
		res.parsed = parsed
		res.parse_ok = parse_ok
		if !parse_ok && len(res.diags.items) == 0 {
			diag.add(&res.diags, 0, "failed to parse imported file")
		}
	}
	for &item in res.diags.items {
		line, col := source.location(&src, item.pos)
		item.file = strings.clone(file_path, context.allocator)
		item.line = line
		item.col = col
	}
	delete(tokens)
	loc := new(File_Loc)
	loc.path = strings.clone(file_path, context.allocator)
	loc.text = string(data)
	loc.line_starts = src.line_starts
	src.line_starts = nil
	source.file_destroy(&src)
	res.loc = loc
}

@(private)
parse_worker_entry :: proc "c" (arg: rawptr) -> rawptr {
	context = runtime.default_context()
	ar := new(arena.Arena)
	context.allocator = arena.allocator(ar)
	job := cast(^Parse_Worker_Job)arg
	for fi := job.worker_id; fi < len(job.paths); fi += job.worker_count {
		if job.included[fi] {
			parse_one_import_file(job, fi)
		}
	}
	return nil
}

@(private)
cleanup_parse_results :: proc(results: []Parse_File_Result, start: int) {
	for i in start ..< len(results) {
		r := &results[i]
		diag.destroy(&r.diags)
		if r.parsed != nil {
			ast.destroy_file(r.parsed)
			r.parsed = nil
		}
		if r.loc != nil {
			destroy_file_loc(r.loc)
			free(r.loc)
			r.loc = nil
		}
	}
}

load_import :: proc(ctx: ^Load_Context, parent_idx: int, imp: ast.Import_Decl, parent_loc: ^File_Loc) -> (int, bool) {
	parent_dir := ctx.packages[parent_idx].dir
	cacheable := strings.has_prefix(imp.path, "core:") || strings.has_prefix(imp.path, "base:")
	if cacheable && ctx.spec_cache != nil {
		if cached_key, cached_ok := ctx.spec_cache[imp.path]; cached_ok {
			if existing_idx, exists := ctx.by_path[cached_key]; exists {
				state := ctx.packages[existing_idx].state
				if state == .InProgress {
					add_at_loc(ctx, parent_loc, imp.pos, "import cycle detected involving '%s'", cached_key)
					return existing_idx, false
				}
				if state == .Failed {
					return existing_idx, false
				}
				return existing_idx, true
			}
		}
	}
	target, resolve_ok := resolve_import_target(ctx, parent_loc, parent_dir, imp.path, imp.pos)
	if !resolve_ok {
		return 0, false
	}
	defer destroy_resolved_target(&target)
	if cacheable {
		if ctx.spec_cache == nil {
			ctx.spec_cache = make(map[string]string)
		}
		if _, exists_sc := ctx.spec_cache[imp.path]; !exists_sc {
			ctx.spec_cache[strings.clone(imp.path, context.allocator)] = strings.clone(target.key, context.allocator)
		}
	}

	target_path := target.key
	if existing_idx, exists := ctx.by_path[target_path]; exists {
		state := ctx.packages[existing_idx].state
		if state == .InProgress {
			add_at_loc(ctx, parent_loc, imp.pos, "import cycle detected involving '%s'", target_path)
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

	append(&ctx.packages, Package{
		path  = key_copy,
		dir   = dir_copy,
		files = nil,
		state = .InProgress,
	})
	ctx.by_path[key_copy] = idx

	if strings.has_suffix(target_path, "/base/builtin") {
		// Documentation-only package: load as empty (compiler provides builtins).
		ctx.packages[idx].state = .Done
		return idx, true
	}

	expected_name := ""
	have_expected_name := false
	paths := files_copy
	defer {
		for p in paths {
			delete(p)
		}
		delete(paths)
	}

	pkg_defined_names := make(map[string]bool)
	defer delete(pkg_defined_names)
	cached_datas := make([][]u8, len(paths))
	defer delete(cached_datas)
	included := make([]bool, len(paths))
	defer delete(included)
	{
		for scan_path, si_p in paths {
			scan_data, scan_err := os.read_entire_file(scan_path, context.allocator)
			if scan_err != nil {
				continue
			}
			cached_datas[si_p] = scan_data
		}
		for scan_data, si_p in cached_datas {
			if scan_data == nil {
				continue
			}
			if !build_directive_excludes(string(scan_data)) {
				included[si_p] = true
				scan_defined_names(string(scan_data), &pkg_defined_names)
			}
		}
	}

	for file_path, fi_p in paths {
		_ = file_path
		if cached_datas[fi_p] == nil {
			add_at_loc(ctx, parent_loc, imp.pos, "could not read imported file '%s': %s", imp.path, os.error_string(.Not_Exist))
			ctx.packages[idx].state = .Failed
			return idx, false
		}
		append(&ctx.loaded.texts, cached_datas[fi_p])
	}

	results := make([]Parse_File_Result, len(paths))
	defer delete(results)
	n_included := 0
	for b_inc in included {
		if b_inc {
			n_included += 1
		}
	}
	n_workers := 1
	if n_included > 1 {
		n_workers = 8
		if n_workers > n_included {
			n_workers = n_included
		}
	}
	if n_workers <= 1 {
		job := Parse_Worker_Job{
			paths = paths[:],
			datas = cached_datas,
			included = included,
			defined_names = pkg_defined_names,
			results = results,
			worker_id = 0,
			worker_count = 1,
		}
		for fi in 0 ..< len(paths) {
			if included[fi] {
				parse_one_import_file(&job, fi)
			}
		}
	} else {
		threads := make([]u64, n_workers)
		defer delete(threads)
		created := make([]bool, n_workers)
		defer delete(created)
		jobs := make([]Parse_Worker_Job, n_workers)
		defer delete(jobs)
		for wi in 0 ..< n_workers {
			jobs[wi] = Parse_Worker_Job{
				paths = paths[:],
				datas = cached_datas,
				included = included,
				defined_names = pkg_defined_names,
				results = results,
				worker_id = wi,
				worker_count = n_workers,
			}
			rc := pthread_create(&threads[wi], nil, parse_worker_entry, &jobs[wi])
			if rc == 0 {
				created[wi] = true
			} else {
				parse_worker_entry(&jobs[wi])
			}
		}
		for wi in 0 ..< n_workers {
			if created[wi] {
				pthread_join(threads[wi], nil)
			}
		}
	}

	for fi_p in 0 ..< len(paths) {
		res := &results[fi_p]
		if !included[fi_p] {
			diag.destroy(&res.diags)
			continue
		}
		parsed := res.parsed
		parsed_loc := res.loc
		if !res.lex_ok || !res.parse_ok {
			for item in res.diags.items {
				append(&ctx.diags.items, item)
			}
			delete(res.diags.items)
			res.diags.items = nil
			res.parsed = nil
			res.loc = nil
			cleanup_parse_results(results, fi_p)
			ctx.packages[idx].state = .Failed
			return idx, false
		}
		for item in res.diags.items {
			append(&ctx.diags.items, item)
		}
		delete(res.diags.items)
		res.diags.items = nil
		if !have_expected_name {
			expected_name = parsed.package_name
			have_expected_name = true
		} else if parsed.package_name != expected_name {
			add_at_loc(ctx, parent_loc, imp.pos, "package name mismatch in '%s': expected '%s', got '%s'", key_copy, expected_name, parsed.package_name)
			res.parsed = nil
			res.loc = nil
			cleanup_parse_results(results, fi_p)
			ctx.packages[idx].state = .Failed
			return idx, false
		}
		append(&ctx.packages[idx].files, parsed)
		ctx.file_locs[parsed] = parsed_loc
		append(&ctx.locs, parsed_loc)
	}

	if !load_package_imports(ctx, idx) {
		return idx, false
	}
	return idx, true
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
	return fmt.aprintf("%s\x01%d", name, file_idx)
}

@(private)
register_symbol_scoped :: proc(ctx: ^Load_Context, pkg_index: int, orig: string, file_idx: int) {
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
symbol_lookup :: proc(ctx: ^Load_Context, pkg_index: int, name: string) -> (string, bool) {
	if name == "_" {
		return "", false
	}
	pkg := &ctx.packages[pkg_index]
	if ctx.rewrite_file_idx >= 0 && pkg.scoped_names != nil && pkg.scoped_names[name] {
		if mangled, ok := pkg.symbols[scoped_symbol_key(name, ctx.rewrite_file_idx)]; ok {
			return mangled, true
		}
	}
	return pkg.symbols[name]
}

@(private)
register_symbol :: proc(ctx: ^Load_Context, pkg_index: int, orig: string) {
	if orig == "" {
		return
	}
	pkg := &ctx.packages[pkg_index]
	if _, exists := pkg.symbols[orig]; exists {
		return
	}
	if pkg_index == 0 {
		pkg.symbols[orig] = orig
		return
	}

	prefix := pkg.prefix
	buf := make([]u8, len(prefix) + len(orig))
	copy(buf[:len(prefix)], transmute([]u8)prefix)
	copy(buf[len(prefix):], transmute([]u8)orig)
	append(&ctx.owned_mangle_bytes, buf)
	pkg.symbols[orig] = string(buf)
}

@(private)
build_symbols :: proc(ctx: ^Load_Context) {
	for i in 1 ..< len(ctx.packages) {
		ctx.packages[i].prefix = fmt.aprintf("__pkg%d$", i)
	}

	for i := 0; i < len(ctx.packages); i += 1 {
		for f, fi in ctx.packages[i].files {
			if f == nil {
				continue
			}
			for pd in f.procs {
				if pd.private_file { register_symbol_scoped(ctx, i, pd.name, fi) } else { register_symbol(ctx, i, pd.name) }
			}
			for pgd in f.proc_groups {
				if pgd.private_file { register_symbol_scoped(ctx, i, pgd.name, fi) } else { register_symbol(ctx, i, pgd.name) }
			}
			for cd in f.consts {
				if cd.private_file { register_symbol_scoped(ctx, i, cd.name, fi) } else { register_symbol(ctx, i, cd.name) }
			}
			for gd in f.globals {
				if gd.private_file { register_symbol_scoped(ctx, i, gd.name, fi) } else { register_symbol(ctx, i, gd.name) }
			}
			for sd in f.structs {
				if sd.private_file { register_symbol_scoped(ctx, i, sd.name, fi) } else { register_symbol(ctx, i, sd.name) }
			}
			for ed in f.enums {
				if ed.private_file { register_symbol_scoped(ctx, i, ed.name, fi) } else { register_symbol(ctx, i, ed.name) }
			}
			for dd in f.distincts {
				if dd.private_file { register_symbol_scoped(ctx, i, dd.name, fi) } else { register_symbol(ctx, i, dd.name) }
			}
			for ptd in f.proc_types {
				if ptd.private_file { register_symbol_scoped(ctx, i, ptd.name, fi) } else { register_symbol(ctx, i, ptd.name) }
			}
			for ud in f.unions {
				if ud.private_file { register_symbol_scoped(ctx, i, ud.name, fi) } else { register_symbol(ctx, i, ud.name) }
			}
			for bd in f.bit_sets {
				if bd.private_file { register_symbol_scoped(ctx, i, bd.name, fi) } else { register_symbol(ctx, i, bd.name) }
			}
			for sd in f.simd_types {
				if sd.private_file { register_symbol_scoped(ctx, i, sd.name, fi) } else { register_symbol(ctx, i, sd.name) }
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
			lookup_decl :: proc(pkg2: ^Package, name: string, private_file: bool, fi2: int) -> (string, bool) {
				if private_file {
					return pkg2.symbols[scoped_symbol_key(name, fi2)]
				}
				return pkg2.symbols[name]
			}
			for &pd in f.procs {
				if pd.is_foreign && pd.foreign_link_name == "" {
					pd.foreign_link_name = pd.name
				}
				if mangled, ok := lookup_decl(pkg, pd.name, pd.private_file, fi); ok {
					pd.name = mangled
				}
			}
			for &pgd in f.proc_groups {
				if mangled, ok := lookup_decl(pkg, pgd.name, pgd.private_file, fi); ok {
					pgd.name = mangled
				}
				for &member in pgd.members {
					if dot_i_pg := strings.index_byte(member, '.'); dot_i_pg > 0 {
						alias_pg := member[:dot_i_pg]
						mname_pg := member[dot_i_pg+1:]
						if tidx_pg, alias_ok_pg := pkg.aliases[alias_pg]; alias_ok_pg {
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
							if mangled, ok := pkg.symbols[member]; ok {
								member = mangled
							}
						}
					}
				}
			}
			for &cd in f.consts {
				if mangled, ok := lookup_decl(pkg, cd.name, cd.private_file, fi); ok {
					cd.name = mangled
				}
			}
			for &gd in f.globals {
				if mangled, ok := lookup_decl(pkg, gd.name, gd.private_file, fi); ok {
					gd.name = mangled
				}
			}
			for &sd in f.structs {
				if mangled, ok := lookup_decl(pkg, sd.name, sd.private_file, fi); ok {
					sd.name = mangled
				}
			}
			for &ed in f.enums {
				if mangled, ok := lookup_decl(pkg, ed.name, ed.private_file, fi); ok {
					ed.name = mangled
				}
			}
			for &dd in f.distincts {
				if mangled, ok := lookup_decl(pkg, dd.name, dd.private_file, fi); ok {
					dd.name = mangled
				}
			}
			for &ptd in f.proc_types {
				if mangled, ok := lookup_decl(pkg, ptd.name, ptd.private_file, fi); ok {
					ptd.name = mangled
				}
			}
			for &ud in f.unions {
				if mangled, ok := lookup_decl(pkg, ud.name, ud.private_file, fi); ok {
					ud.name = mangled
				}
			}
			for &bd in f.bit_sets {
				if mangled, ok := lookup_decl(pkg, bd.name, bd.private_file, fi); ok {
					bd.name = mangled
				}
			}
			for &sd in f.simd_types {
				if mangled, ok := lookup_decl(pkg, sd.name, sd.private_file, fi); ok {
					sd.name = mangled
				}
			}
		}
	}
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

	for &pd in f.procs {
		for &param in pd.params {
			if param.name != "" && param.name != "_" {
				if mangled, ok := ctx.packages[pkg_index].symbols[param.name]; ok {
					param.name = mangled
				}
			}
			rewrite_type(ctx, pkg_index, param.type_expr, loc)
			rewrite_expr(ctx, pkg_index, param.default_expr, loc)
		}
		rewrite_type(ctx, pkg_index, pd.return_type, loc)
		for &ret in pd.returns {
			rewrite_type(ctx, pkg_index, ret.type_expr, loc)
		}
		for stmt in pd.body {
			rewrite_stmt(ctx, pkg_index, stmt, loc)
		}
	}

	for &cd in f.consts {
		rewrite_expr(ctx, pkg_index, cd.expr, loc)
	}

	for &gd in f.globals {
		rewrite_type(ctx, pkg_index, gd.type_expr, loc)
		rewrite_expr(ctx, pkg_index, gd.expr, loc)
	}

	for &sd in f.structs {
		for &field in sd.fields {
			rewrite_type(ctx, pkg_index, field.type_expr, loc)
		}
		for &cstr_sd in sd.poly_constraints {
			if cstr_sd != "" {
				if mangled_sd, ok_sd := symbol_lookup(ctx, pkg_index, cstr_sd); ok_sd {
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
	}
}

@(private)
rewrite_stmt :: proc(ctx: ^Load_Context, pkg_index: int, s: ^ast.Stmt, loc: ^File_Loc) {
	if s == nil {
		return
	}

	if s.kind == .Var_Decl && s.name != "" {
		if mangled, ok := ctx.packages[pkg_index].symbols[s.name]; ok {
			s.name = mangled
		}
	}

	rewrite_type(ctx, pkg_index, s.type_expr, loc)
	rewrite_expr(ctx, pkg_index, s.lhs, loc)
	for le in s.lhs_list {
		rewrite_expr(ctx, pkg_index, le, loc)
	}
	rewrite_expr(ctx, pkg_index, s.expr, loc)
	for ee in s.exprs {
		rewrite_expr(ctx, pkg_index, ee, loc)
	}
	rewrite_expr(ctx, pkg_index, s.cond, loc)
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
	return fmt.aprintf("__builtin$%s", member)
}

@(private)
target_is_empty :: proc(target: ^Package) -> bool {
	if len(target.files) == 0 {
		return true
	}
	return strings.has_suffix(target.path, "/base/builtin") || strings.has_suffix(target.path, "/base/intrinsics")
}

@(private)
rewrite_expr :: proc(ctx: ^Load_Context, pkg_index: int, e: ^ast.Expr, loc: ^File_Loc) {
	if e == nil {
		return
	}

	pkg := &ctx.packages[pkg_index]

	#partial switch e.kind {
	case .Ident:
		if mangled, ok := symbol_lookup(ctx, pkg_index, e.name); ok {
			e.name = mangled
		}

	case .Field:
		if e.left != nil && e.left.kind == .Ident {
			if target_idx, alias_ok := pkg.aliases[e.left.name]; alias_ok {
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
				if mangled, member_ok := target.symbols[e.name]; member_ok {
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
				append(&ctx.missing_member_positions, e.pos)
			}
		}

	case .Call, .Struct_Literal:
		if e.pkg != "" {
			if target_idx, alias_ok := pkg.aliases[e.pkg]; alias_ok {
				target := &ctx.packages[target_idx]
				if target_is_empty(target) {
					e.name = builtin_member_name(e.name)
					e.pkg = ""
				} else if mangled, member_ok := target.symbols[e.name]; member_ok {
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
			if mangled, ok := symbol_lookup(ctx, pkg_index, e.name); ok {
				e.name = mangled
			}
		}
	}

	for arg in e.args {
		rewrite_expr(ctx, pkg_index, arg, loc)
	}
	rewrite_expr(ctx, pkg_index, e.left, loc)
	rewrite_expr(ctx, pkg_index, e.right, loc)
	rewrite_expr(ctx, pkg_index, e.low, loc)
	rewrite_expr(ctx, pkg_index, e.high, loc)
	rewrite_type(ctx, pkg_index, e.type_expr, loc)
}

@(private)
rewrite_type :: proc(ctx: ^Load_Context, pkg_index: int, te: ^ast.Type_Expr, loc: ^File_Loc) {
	if te == nil {
		return
	}
	if ctx.types_seen[te] {
		return
	}
	ctx.types_seen[te] = true

	if te.pkg != "" && te.array_len_name != "" {
		pkg2 := &ctx.packages[pkg_index]
		if target_idx, alias_ok := pkg2.aliases[te.pkg]; alias_ok {
			target := &ctx.packages[target_idx]
			if mangled, member_ok := target.symbols[te.array_len_name]; member_ok {
				te.array_len_name = mangled
			}
		}
		te.pkg = ""
	}
	if te.array_len_name != "" && te.array_len_name != "?" && !strings.has_prefix(te.array_len_name, "$") {
		if mangled, ok := symbol_lookup(ctx, pkg_index, te.array_len_name); ok {
			te.array_len_name = mangled
		}
	}
	if te.bitset_underlying != "" && !strings.has_prefix(te.bitset_underlying, "__builtin$") && !strings.has_prefix(te.bitset_underlying, "$") {
		if mangled, ok := symbol_lookup(ctx, pkg_index, te.bitset_underlying); ok {
			te.bitset_underlying = mangled
		}
	}
	if te.kind == .Named {
		pkg := &ctx.packages[pkg_index]
		if te.pkg != "" {
			if target_idx, alias_ok := pkg.aliases[te.pkg]; alias_ok {
				target := &ctx.packages[target_idx]
				if target_is_empty(target) {
					te.name = builtin_member_name(te.name)
					te.pkg = ""
				} else if mangled, member_ok := target.symbols[te.name]; member_ok {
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
			if mangled, ok := symbol_lookup(ctx, pkg_index, te.name); ok {
				te.name = mangled
			}
		}
	}

	if te.elem != nil {
		rewrite_type(ctx, pkg_index, te.elem, loc)
	}
	if te.key_elem != nil {
		key_te_rw := te.key_elem
		for key_depth_rw in 0 ..< 6 {
			if key_te_rw == nil { break }
			if key_te_rw.kind == .Named && key_te_rw.pkg == "" {
				if mangled_rw, ok_rw := symbol_lookup(ctx, pkg_index, key_te_rw.name); ok_rw {
					key_te_rw.name = mangled_rw
				}
				break
			}
			if key_te_rw.kind == .Named && key_te_rw.pkg != "" {
				pkg_rw := &ctx.packages[pkg_index]
				if tidx_rw, alias_ok_rw := pkg_rw.aliases[key_te_rw.pkg]; alias_ok_rw {
					if mangled_rw2, ok_rw2 := ctx.packages[tidx_rw].symbols[key_te_rw.name]; ok_rw2 {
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
		rewrite_type(ctx, pkg_index, param.type_expr, loc)
		rewrite_expr(ctx, pkg_index, param.default_expr, loc)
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
	rewrite_expr(ctx, pkg_index, te.array_len_expr, loc)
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
}

Rewrite_Worker_Job :: struct {
	base_ctx:      ^Load_Context,
	tasks:         []Rewrite_Task,
	worker_id:     int,
	worker_count:  int,
	state:         ^Rewrite_Worker_State,
}

@(private)
rewrite_worker_entry :: proc "c" (arg: rawptr) -> rawptr {
	context = runtime.default_context()
	ar := new(arena.Arena)
	context.allocator = arena.allocator(ar)
	job := cast(^Rewrite_Worker_Job)arg
	wc := job.base_ctx^
	wc.rewrite_file_idx = -1
	wc.types_seen = make(map[^ast.Type_Expr]bool)
	wc.missing_member_positions = nil
	wc.ok = true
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
	delete(wc.types_seen)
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
			append(&tasks, Rewrite_Task{pkg_index = i, f = f, loc = file_loc_of(ctx, f)})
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
	threads := make([]u64, n_workers)
	defer delete(threads)
	created := make([]bool, n_workers)
	defer delete(created)
	states := make([]Rewrite_Worker_State, n_workers)
	defer delete(states)
	jobs := make([]Rewrite_Worker_Job, n_workers)
	defer delete(jobs)
	for wi in 0 ..< n_workers {
		jobs[wi] = Rewrite_Worker_Job{
			base_ctx = ctx,
			tasks = tasks[:],
			worker_id = wi,
			worker_count = n_workers,
			state = &states[wi],
		}
		rc := pthread_create(&threads[wi], nil, rewrite_worker_entry, &jobs[wi])
		if rc == 0 {
			created[wi] = true
		} else {
			rewrite_worker_entry(&jobs[wi])
		}
	}
	for wi in 0 ..< n_workers {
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
			append(&ctx.diags.items, item)
		}
		delete(st.diags.items)
		for mp in st.missing {
			append(&ctx.missing_member_positions, mp)
		}
		delete(st.missing)
	}
}

@(private)
merge_into_main :: proc(ctx: ^Load_Context) {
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

	for i in 1 ..< n {
		for f in ctx.packages[i].files {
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
		new_procs[pi] = pd
		pi += 1
	}
	for pgd in main.proc_groups {
		new_groups[gi2] = pgd
		gi2 += 1
	}
	for cd in main.consts {
		new_consts[ci] = cd
		ci += 1
	}
	for gd in main.globals {
		new_globals[gi] = gd
		gi += 1
	}
	for sd in main.structs {
		new_structs[si] = sd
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

	for i := 1; i < n; i += 1 {
		for f in ctx.packages[i].files {
			if f == nil {
				continue
			}
			for pd in f.procs {
				new_procs[pi] = pd
				pi += 1
			}
			for pgd in f.proc_groups {
				new_groups[gi2] = pgd
				gi2 += 1
			}
			for cd in f.consts {
				new_consts[ci] = cd
				ci += 1
			}
			for gd in f.globals {
				new_globals[gi] = gd
				gi += 1
			}
			for sd in f.structs {
				new_structs[si] = sd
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

	for i := 1; i < n; i += 1 {
		for &f in ctx.packages[i].files {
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
}
