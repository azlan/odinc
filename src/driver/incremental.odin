package driver

import "core:fmt"
import "core:os"
import "base:runtime"
import "core:time"
import "core:slice"
import "core:strconv"
import "core:strings"
import "../arena"
import "../ast"
import "../diag"
import "../lexer2"
import "../linker"
import "../packages"
import "../sandbox"
import "../sema"
import x64 "../backend/x64"
import src "../source"

foreign import libc "system:c"
foreign libc {
	@(link_name="fork")
	c_fork    :: proc() -> i32 ---
	@(link_name="socket")
	c_socket  :: proc(domain, kind, protocol: i32) -> i32 ---
	@(link_name="bind")
	c_bind    :: proc(fd: i32, addr: rawptr, addrlen: u32) -> i32 ---
	@(link_name="listen")
	c_listen  :: proc(fd: i32, backlog: i32) -> i32 ---
	@(link_name="accept")
	c_accept  :: proc(fd: i32, addr: rawptr, addrlen: rawptr) -> i32 ---
	@(link_name="connect")
	c_connect :: proc(fd: i32, addr: rawptr, addrlen: u32) -> i32 ---
	@(link_name="read")
	c_read    :: proc(fd: i32, buf: rawptr, count: int) -> int ---
	@(link_name="write")
	c_write   :: proc(fd: i32, buf: rawptr, count: int) -> int ---
	@(link_name="close")
	c_close   :: proc(fd: i32) -> i32 ---
	@(link_name="unlink")
	c_unlink  :: proc(path: cstring) -> i32 ---
	@(link_name="poll")
	c_poll    :: proc(fds: rawptr, nfds: u64, timeout_ms: i32) -> i32 ---
	@(link_name="_exit")
	c__exit   :: proc(status: i32) ---
}

Main_Counts :: struct {
	procs:       int,
	groups:      int,
	consts:      int,
	globals:     int,
	structs:     int,
	enums:       int,
	distincts:   int,
	proc_types:  int,
	unions:      int,
	bit_sets:    int,
	simd_types:  int,
	foreigns:    int,
	imports:     int,
}

Incremental_State :: struct {
	session:         sema.Session,
	rewriting:       packages.Rewriting_Context,
	main_abs:        string,
	main_counts:     Main_Counts,
	skel_hash:       packages.Fingerprint,
	skel_base_hash:  packages.Fingerprint,
	// Pre-load (unrewritten) skeleton fingerprint of the current main text,
	// stored in the session header so a later process can gate candidacy
	// before loading. Body edits leave it unchanged; const edits served by
	// this daemon recompute it from the request's parse before rewriting.
	preload_fp:      packages.Fingerprint,
	preload_ok:      bool,
	body_hashes:     []packages.Fingerprint,
	imports_fp:      packages.Fingerprint,
	// Layout-only identity of the program's sources (emit_persist_identity):
	// the bucket key of the persistent emission replay. Contents are never in
	// it, so an edit keeps the daemon's saved entry reachable.
	identity_fp:     packages.Fingerprint,
	compiler_fp:     packages.Fingerprint,
	manifest_paths:  packages.Manifest_Paths,
	test_mode:       bool,
	sock_path:       string,
	persistent_alloc: runtime.Allocator,
	file_metas:      []File_Meta,
	strict_metas:    []File_Meta,
	build_count:     int,
	emit_cache:      x64.Emit_Cache,
	cache_arena:     arena.Arena,
	// Reusable dynamic-link state across requests (docs/incremental_link.md):
	// the cache and the arena holding its retained image and tables.
	link_cache:       linker.Link_Cache,
	link_cache_arena: arena.Arena,
	// Program table sizes when the daemon started. Replaying a constant edit
	// is only byte-faithful when re-checking adds no entries to these tables
	// (a fresh check would not have the stale ones).
	guard_proc_count:   int,
	guard_type_count:   int,
	guard_global_count: int,
	guard_template_count: int,
	guard_inst_count:     int,
	guard_group_count:    int,
	// Dependency-edit baseline: one record per imported source file, in
	// source-id order (see Dep_File). nil disables dependency editing (the
	// daemon then falls back on any imported-file change, as before).
	dep_files:       []Dep_File,
	dir_deps:        []Dir_Dep,
	main_meta:       File_Meta,
	// Entry text the daemon's state was built from, for cache seeds (the main
	// file is unchanged on a dependency edit, so it is the request's text).
	main_text:       string,
	// Whether imports_fp can be recomputed from dep_files' texts (their fold
	// reproduces the loader's fingerprint exactly; verified at baseline).
	imports_fp_mirrorable: bool,
	// A dependency edit was served: the session no longer matches the stored
	// entry's package identity records, so saving it would either be rejected
	// later (new import fingerprint) or, worse, be accepted for reverted
	// sources with stale package records. No session is saved after that.
	session_save_disabled: bool,
	// Directory entry (odinc build src/): the entry package has several
	// files. main_abs/main_meta/main_text then describe entry file 0 only
	// (the file the main-edit path handles); every other entry file is the
	// first entry_dep_count records of dep_files. entry_dir/entry_file_names
	// pin the package's file set (a sorted basename list) so an added,
	// removed or renamed entry file falls back to the full build while an
	// output binary written into the directory does not.
	entry_is_dir:    bool,
	entry_dep_count: int,
	entry_dir:       string,
	entry_file_names: []string,
	// The entry spelling the baseline client used (src_path as given). A
	// request may only be served when it spells the entry the same way: the
	// retained procedures embed the spelling in their locations, so a
	// different spelling needs a fresh full build.
	entry_display:   string,
	// A directory entry's baseline could not be captured (or its main-file
	// parse failed): the daemon must never serve it, since an entry file
	// outside the baseline would go unnoticed.
	serve_disabled:  bool,
	// A main-file import addition this request can splice into the live
	// session (see Added_Import): planned in the request handler, before the
	// main file is rewritten, because the new alias must already resolve
	// there; consumed by incremental_apply_body_edits.
	added_import:         Added_Import,
	added_import_planned: bool,
	// Cached load_gate_blocked verdict for the session's flattened AST. The
	// walk covers the whole program (~15 ms on OLS) and the verdict only
	// changes when sources change: dependency edits can only remove loads
	// (any #load in an edited file rejects the edit), so they keep it; a
	// served main-file edit clears it.
	load_gate_known:   bool,
	load_gate_verdict: bool,
	// The same cache for the flattened AST's whole-file load fingerprint,
	// which fp_with_flattened_loads mixes into every main-edit skeleton hash
	// (another whole-program walk). Same validity rules as the gate.
	flattened_load_fp:    packages.Fingerprint,
	flattened_load_has:   bool,
	flattened_load_known: bool,
	// The daemon's listening socket, set by incremental_server_loop. Used to
	// tell whether the next request is already waiting before doing
	// post-reply cache saves.
	listener: i32,
	// Resident set size when serving started (bytes), and the growth budget.
	// The daemon's arena never gives memory back, so every served request
	// grows this process permanently; it retires once the growth passes
	// mem_limit.
	mem_base:  int,
	mem_limit: int,
}

// How much the daemon's resident set may grow past its serving-start
// footprint before it retires. A daemon is a long-lived process and its arena
// cannot give memory back: each served request parses, rewrites and re-checks
// into it permanently (the measurements are in docs/incremental_plan.md).
// Retiring bounds RSS: the request that crossed the budget is already served,
// and the next build is an ordinary build that resumes the saved session when
// valid and spawns a fresh daemon. ODINC_DEBUG_DAEMON_MEM_MB overrides it.
DAEMON_MEM_GROWTH_LIMIT :: 128 * 1024 * 1024

// Dir_Dep is one dependency directory (a package directory or a
// #load_directory target): its stat metadata plus the regular file names seen
// at baseline, so an editor's rename-on-save (which bumps the directory
// timestamp without changing its contents) is not mistaken for a file-set
// change.
Dir_Dep :: struct {
	path:  string,
	meta:  File_Meta,
	names: []string,
}

// Dep_File is one imported source file the daemon's session was built from.
// Its text is the source the flattened AST was parsed from (the AST's names
// point into it), kept so a later edit can be compared against it token by
// token and so the imports fingerprint can be recomputed.
Dep_File :: struct {
	path:       string,
	text:       string,
	meta:       File_Meta,
	pkg_index:  int,
	file_index: int,
	source_id:  u32,
	// Whether the loader included the file (the build-tag scan); the imports
	// fingerprint folds it.
	included:   bool,
	// The file's procedures in the flattened AST: session.file.procs is
	// grouped by source id in merge order, so they are contiguous.
	proc_start: int,
	proc_count: int,
}

// Added_Import is one main-file import addition the live session can absorb:
// the imported package is already part of the session's load (the same package
// the source names, under an alias no existing code in the file mentions), so
// the flattened AST gains no declarations and the checked program is unchanged
// - the request is a pure emission replay.
Added_Import :: struct {
	// Position of the new import in the main file's import list.
	index: int,
	// Its package in the rewriting context's package order.
	pkg:   int,
	// Effective alias (the explicit one, or the path's last segment).
	alias: string,
}

capture_main_counts :: proc(f: ^ast.File) -> Main_Counts {
	if f == nil {
		return {}
	}
	return Main_Counts{
		procs = len(f.procs),
		groups = len(f.proc_groups),
		consts = len(f.consts),
		globals = len(f.globals),
		structs = len(f.structs),
		enums = len(f.enums),
		distincts = len(f.distincts),
		proc_types = len(f.proc_types),
		unions = len(f.unions),
		bit_sets = len(f.bit_sets),
		simd_types = len(f.simd_types),
		foreigns = len(f.foreign_libs),
		imports = len(f.imports),
	}
}

@(private)
hash_u64 :: proc(fp: ^packages.Fingerprint, v: u64) {
	packages.fingerprint_add_u64(fp, v)
}

@(private)
hash_int :: proc(fp: ^packages.Fingerprint, v: int) {
	hash_u64(fp, u64(v))
}

@(private)
hash_bool :: proc(fp: ^packages.Fingerprint, v: bool) {
	hash_u64(fp, 1 if v else 0)
}

@(private)
hash_str :: proc(fp: ^packages.Fingerprint, s: string) {
	packages.fingerprint_add_string(fp, s)
}

@(private)
hash_param :: proc(fp: ^packages.Fingerprint, p: ast.Param) {
	hash_str(fp, p.name)
	hash_type_expr_opt(fp, p.type_expr)
	hash_expr_opt(fp, p.default_expr)
	hash_bool(fp, p.is_using)
	hash_bool(fp, p.variadic)
	hash_bool(fp, p.any_int)
}

@(private)
hash_params :: proc(fp: ^packages.Fingerprint, ps: []ast.Param) {
	hash_int(fp, len(ps))
	for p in ps {
		hash_param(fp, p)
	}
}

@(private)
hash_type_expr_opt :: proc(fp: ^packages.Fingerprint, te: ^ast.Type_Expr) {
	if te == nil {
		hash_bool(fp, false)
		return
	}
	hash_bool(fp, true)
	hash_u64(fp, u64(te.kind))
	hash_bool(fp, te.proc_variadic)
	hash_bool(fp, te.proc_contextless)
	hash_bool(fp, te.union_no_nil)
	hash_bool(fp, te.union_shared_nil)
	hash_bool(fp, te.struct_raw_union)
	hash_bool(fp, te.struct_packed)
	hash_bool(fp, te.struct_simple)
	hash_bool(fp, te.is_sparse)
	hash_bool(fp, te.bitset_inclusive)
	hash_bool(fp, te.mat_row_major)
	hash_bool(fp, te.dyn_fixed)
	hash_u64(fp, u64(te.soa_kind))
	hash_bool(fp, te.soa_ptr)
	hash_type_expr_opt(fp, te.elem)
	hash_type_expr_opt(fp, te.key_elem)
	hash_int(fp, te.array_len)
	hash_type_expr_opt(fp, te.array_index_type)
	hash_expr_opt(fp, te.array_len_expr)
	hash_expr_opt(fp, te.const_expr)
	hash_str(fp, te.pkg)
	hash_str(fp, te.name)
	hash_str(fp, te.array_len_name)
	hash_str(fp, te.bitset_underlying)
	hash_expr_opt(fp, te.bitset_lower_expr)
	hash_expr_opt(fp, te.bitset_upper_expr)
	hash_expr_opt(fp, te.mat_cols_expr)
	hash_str(fp, te.mat_cols_name)
	hash_int(fp, te.mat_cols)
	hash_params(fp, te.anon_fields)
	hash_int(fp, len(te.anon_members))
	for m in te.anon_members {
		hash_str(fp, m.name)
		hash_expr_opt(fp, m.value)
	}
	hash_int(fp, len(te.anon_variants))
	for v in te.anon_variants {
		hash_type_expr_opt(fp, v)
	}
	hash_params(fp, te.proc_params)
	hash_params(fp, te.proc_returns)
	hash_int(fp, len(te.type_args))
	for a in te.type_args {
		hash_type_expr_opt(fp, a)
	}
}

@(private)
hash_expr_opt :: proc(fp: ^packages.Fingerprint, e: ^ast.Expr) {
	if e == nil {
		hash_bool(fp, false)
		return
	}
	hash_bool(fp, true)
	hash_u64(fp, u64(e.kind))
	hash_bool(fp, e.bool_value)
	hash_bool(fp, e.assert_ok)
	hash_bool(fp, e.type_switch)
	hash_u64(fp, u64(e.unary_op))
	hash_u64(fp, u64(e.binary_op))
	hash_u64(fp, e.int_value)
	hash_u64(fp, e.int_hi)
	hash_bool(fp, e.int_overflow)
	hash_u64(fp, transmute(u64)e.float_value)
	hash_bool(fp, e.arrow_call)
	hash_expr_opt(fp, e.left)
	hash_expr_opt(fp, e.right)
	hash_expr_opt(fp, e.low)
	hash_expr_opt(fp, e.high)
	hash_type_expr_opt(fp, e.type_expr)
	hash_int(fp, len(e.string_bytes))
	if len(e.string_bytes) > 0 {
		packages.fingerprint_add_bytes(fp, e.string_bytes)
	}
	hash_str(fp, e.pkg)
	hash_str(fp, e.name)
	hash_int(fp, len(e.args))
	for a in e.args {
		hash_expr_opt(fp, a)
	}
	hash_int(fp, len(e.key_exprs))
	for a in e.key_exprs {
		hash_expr_opt(fp, a)
	}
	hash_int(fp, len(e.arg_names))
	for a in e.arg_names {
		hash_str(fp, a)
	}
}

@(private)
hash_stmts :: proc(fp: ^packages.Fingerprint, stmts: []^ast.Stmt) {
	hash_int(fp, len(stmts))
	for s in stmts {
		hash_stmt_opt(fp, s)
	}
}

@(private)
hash_stmt_opt :: proc(fp: ^packages.Fingerprint, s: ^ast.Stmt) {
	if s == nil {
		hash_bool(fp, false)
		return
	}
	hash_bool(fp, true)
	hash_u64(fp, u64(s.kind))
	hash_u64(fp, u64(s.assign_op))
	hash_bool(fp, s.is_static)
	hash_bool(fp, s.is_thread_local)
	hash_bool(fp, s.iter_ref)
	hash_bool(fp, s.iter_ref2)
	hash_bool(fp, s.reverse)
	hash_str(fp, s.name)
	hash_str(fp, s.label)
	hash_type_expr_opt(fp, s.type_expr)
	hash_expr_opt(fp, s.lhs)
	hash_expr_opt(fp, s.expr)
	hash_expr_opt(fp, s.cond)
	hash_stmt_opt(fp, s.init)
	hash_stmt_opt(fp, s.post)
	hash_str(fp, s.switch_var)
	hash_int(fp, len(s.names))
	for n in s.names {
		hash_str(fp, n)
	}
	hash_int(fp, len(s.lhs_list))
	for e in s.lhs_list {
		hash_expr_opt(fp, e)
	}
	hash_int(fp, len(s.exprs))
	for e in s.exprs {
		hash_expr_opt(fp, e)
	}
	hash_stmts(fp, s.body)
	hash_stmts(fp, s.else_body)
	hash_int(fp, len(s.cases))
	for c in s.cases {
		hash_int(fp, len(c.values))
		for v in c.values {
			hash_expr_opt(fp, v)
		}
		hash_bool(fp, c.is_default)
		hash_stmts(fp, c.body)
	}
}

@(private)
hash_asm_maps :: proc(fp: ^packages.Fingerprint, maps: []ast.Asm_Map) {
	hash_int(fp, len(maps))
	for m in maps {
		hash_str(fp, m.name)
		hash_str(fp, m.reg)
		hash_str(fp, m.pair)
		hash_bool(fp, m.is_scratch)
	}
}

@(private)
hash_proc_skeleton :: proc(fp: ^packages.Fingerprint, p: ast.Proc) {
	hash_str(fp, p.name)
	hash_params(fp, p.params)
	hash_type_expr_opt(fp, p.return_type)
	hash_params(fp, p.returns)
	hash_bool(fp, p.variadic)
	hash_bool(fp, p.is_foreign)
	hash_bool(fp, p.is_stub)
	hash_bool(fp, p.is_test)
	hash_bool(fp, p.is_init)
	hash_bool(fp, p.is_fini)
	hash_bool(fp, p.is_export)
	hash_str(fp, p.export_name)
	hash_expr_opt(fp, p.export_expr)
	hash_bool(fp, p.optional_ok)
	hash_bool(fp, p.contextless)
	hash_bool(fp, p.c_conv)
	hash_str(fp, p.foreign_link_name)
	hash_bool(fp, p.is_asm)
	hash_int(fp, len(p.enclosing_poly_names))
	for n in p.enclosing_poly_names {
		hash_str(fp, n)
	}
	hash_u64(fp, u64(p.privacy))
	hash_str(fp, p.asm_body)
	hash_asm_maps(fp, p.asm_ins)
	hash_asm_maps(fp, p.asm_outs)
	hash_int(fp, len(p.asm_clobbers))
	for c in p.asm_clobbers {
		hash_str(fp, c)
	}
	hash_int(fp, len(p.poly_names))
	for n in p.poly_names {
		hash_str(fp, n)
	}
}

hash_file_skeleton :: proc(f: ^ast.File, counts: Main_Counts) -> packages.Fingerprint {
	return hash_file_skeleton_impl(f, counts, true)
}

// preload_skeleton_fp_of hashes the declaration skeleton of an
// unrewritten main-file parse (the parse entry_parse/load would start
// from, before any package rewriting or mangling). It is the gate
// fingerprint stored in the session header: computable before
// packages.load_program, so a stale entry is recognised before the load
// instead of after it. Hashing bodies is deliberately excluded (via
// hash_file_skeleton), so body-only edits keep the fingerprint and still
// resume; every declaration-level field the post-load skeleton hashes is
// hashed here too, in the same order, so a mismatch here means the
// post-load skeleton (the same hash over the rewritten parse, plus the
// flattened #load fingerprint) cannot match either. The fingerprint never
// enables a resume by itself: it can only retire a candidate, and the
// post-load validation still decides.
preload_skeleton_fp_of :: proc(f: ^ast.File) -> packages.Fingerprint {
	return hash_file_skeleton(f, capture_main_counts(f))
}

// Skeleton hash with constant values (expressions and declared types) left
// out. A change between two base hashes means something other than a constant
// value changed, which the incremental server cannot replay.
hash_file_skeleton_base :: proc(f: ^ast.File, counts: Main_Counts) -> packages.Fingerprint {
	return hash_file_skeleton_impl(f, counts, false)
}

@(private)
hash_file_skeleton_impl :: proc(f: ^ast.File, counts: Main_Counts, include_const_values: bool) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	if f == nil {
		return fp
	}
	hash_str(&fp, f.package_name)
	if len(f.procs) < counts.procs || len(f.proc_groups) < counts.groups ||
	   len(f.consts) < counts.consts || len(f.globals) < counts.globals ||
	   len(f.structs) < counts.structs || len(f.enums) < counts.enums ||
	   len(f.distincts) < counts.distincts || len(f.proc_types) < counts.proc_types ||
	   len(f.unions) < counts.unions || len(f.bit_sets) < counts.bit_sets ||
	   len(f.simd_types) < counts.simd_types || len(f.foreign_libs) < counts.foreigns ||
	   len(f.imports) < counts.imports {
		hash_u64(&fp, 0xffffffffffffffff)
		return fp
	}
	hash_int(&fp, counts.procs)
	for i in 0 ..< counts.procs {
		hash_proc_skeleton(&fp, f.procs[i])
	}
	hash_int(&fp, counts.groups)
	for i in 0 ..< counts.groups {
		g := f.proc_groups[i]
		hash_str(&fp, g.name)
		hash_u64(&fp, u64(g.privacy))
		hash_int(&fp, len(g.members))
		for m in g.members {
			hash_str(&fp, m)
		}
		hash_int(&fp, len(g.member_wheres))
		for mw in g.member_wheres {
			hash_expr_opt(&fp, mw)
		}
	}
	hash_int(&fp, counts.consts)
	for i in 0 ..< counts.consts {
		c := f.consts[i]
		hash_str(&fp, c.name)
		hash_u64(&fp, u64(c.privacy))
		if include_const_values {
			hash_expr_opt(&fp, c.expr)
			hash_type_expr_opt(&fp, c.type_expr)
		}
		hash_expr_opt(&fp, c.when_cond)
		hash_bool(&fp, c.when_neg)
	}
	hash_int(&fp, counts.globals)
	for i in 0 ..< counts.globals {
		g := f.globals[i]
		hash_str(&fp, g.name)
		hash_u64(&fp, u64(g.privacy))
		hash_type_expr_opt(&fp, g.type_expr)
		hash_expr_opt(&fp, g.expr)
		hash_bool(&fp, g.is_export)
		hash_str(&fp, g.export_name)
		hash_expr_opt(&fp, g.export_expr)
	}
	hash_int(&fp, counts.structs)
	for i in 0 ..< counts.structs {
		s := f.structs[i]
		hash_str(&fp, s.name)
		hash_u64(&fp, u64(s.privacy))
		hash_int(&fp, len(s.poly_names))
		for n in s.poly_names { hash_str(&fp, n) }
		hash_int(&fp, len(s.poly_defaults))
		for e in s.poly_defaults { hash_expr_opt(&fp, e) }
		hash_int(&fp, len(s.poly_constraints))
		for c in s.poly_constraints { hash_str(&fp, c) }
		hash_params(&fp, s.fields)
		// Layout tags change the type's size/alignment, so they are part of
		// the skeleton.
		hash_expr_opt(&fp, s.align_expr)
		hash_expr_opt(&fp, s.min_field_align_expr)
		hash_expr_opt(&fp, s.max_field_align_expr)
		hash_bool(&fp, s.is_raw_union)
		hash_bool(&fp, s.is_packed)
	}
	hash_int(&fp, counts.enums)
	for i in 0 ..< counts.enums {
		e := f.enums[i]
		hash_str(&fp, e.name)
		hash_u64(&fp, u64(e.privacy))
		hash_type_expr_opt(&fp, e.underlying)
		hash_int(&fp, len(e.fields))
		for fld in e.fields {
			hash_str(&fp, fld.name)
			hash_expr_opt(&fp, fld.value)
		}
	}
	hash_int(&fp, counts.distincts)
	for i in 0 ..< counts.distincts {
		d := f.distincts[i]
		hash_str(&fp, d.name)
		hash_u64(&fp, u64(d.privacy))
		hash_type_expr_opt(&fp, d.underlying)
	}
	hash_int(&fp, counts.proc_types)
	for i in 0 ..< counts.proc_types {
		p := f.proc_types[i]
		hash_str(&fp, p.name)
		hash_u64(&fp, u64(p.privacy))
		hash_type_expr_opt(&fp, p.type_expr)
	}
	hash_int(&fp, counts.unions)
	for i in 0 ..< counts.unions {
		u := f.unions[i]
		hash_str(&fp, u.name)
		hash_u64(&fp, u64(u.privacy))
		hash_bool(&fp, u.no_nil)
		hash_bool(&fp, u.shared_nil)
		hash_int(&fp, len(u.poly_names))
		for n in u.poly_names { hash_str(&fp, n) }
		hash_int(&fp, len(u.variants))
		for v in u.variants { hash_type_expr_opt(&fp, v) }
	}
	hash_int(&fp, counts.bit_sets)
	for i in 0 ..< counts.bit_sets {
		b := f.bit_sets[i]
		hash_str(&fp, b.name)
		hash_u64(&fp, u64(b.privacy))
		hash_type_expr_opt(&fp, b.type_expr)
	}
	hash_int(&fp, counts.simd_types)
	for i in 0 ..< counts.simd_types {
		s := f.simd_types[i]
		hash_str(&fp, s.name)
		hash_u64(&fp, u64(s.privacy))
		hash_type_expr_opt(&fp, s.type_expr)
	}
	hash_int(&fp, counts.foreigns)
	for i in 0 ..< counts.foreigns {
		fl := f.foreign_libs[i]
		hash_str(&fp, fl.alias)
		hash_str(&fp, fl.spec)
	}
	hash_int(&fp, counts.imports)
	for i in 0 ..< counts.imports {
		im := f.imports[i]
		hash_str(&fp, im.alias)
		hash_str(&fp, im.path)
	}
	// Loaded bytes are part of the checked state: a data-file edit must
	// change the skeleton exactly like a declaration edit, while an
	// unrelated main-file edit (loaded content unchanged) must not.
	if lfp, has := file_load_fp(f); has {
		hash_u64(&fp, lfp.a)
		hash_u64(&fp, lfp.b)
	}
	return fp
}

hash_proc_body :: proc(f: ^ast.File, index: int) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	if f != nil && index >= 0 && index < len(f.procs) {
		hash_stmts(&fp, f.procs[index].body)
		// A body embedding #load constants must re-check when the loaded
		// bytes change, even if its AST is untouched.
		if lfp, has := proc_load_fp(f, index); has {
			hash_u64(&fp, lfp.a)
			hash_u64(&fp, lfp.b)
		}
	}
	return fp
}

// ---- #load content hashing ----
//
// Loaded bytes are baked into constants at check time. Hashing them into
// the skeleton (whole file) and body hashes (per procedure) makes data-file
// edits invalidate exactly like declaration edits, while unrelated edits
// keep the hashes stable so replay/resume still applies. #load_directory
// targets expand to their regular files (sorted by name). Expression paths
// are resolved statically where possible (literals, #file/#directory
// lowers, concatenation, const identifiers); anything still unresolvable
// is reported by load_gate_blocked so callers fall back to a full check.

Load_Entry :: struct {
	path:  string,
	bytes: []u8,
	meta:  File_Meta,
}

Load_Dir_Entry :: struct {
	path:  string,
	names: []string,
	meta:  File_Meta,
}

file_loads_cache_file: ^ast.File
file_loads_cache: []Load_Entry
file_loads_cache_dirs: []Load_Dir_Entry
file_loads_cache_unres: bool

load_sink :: struct {
	paths: [dynamic]string,
	dirs:  [dynamic]string,
	unres: bool,
}

// resolve_load_path statically evaluates a #load path argument: string
// literals (the parser already absolutizes relative literals and lowers
// #file/#directory to literals), concatenation thereof, and identifiers
// naming constant declarations in the same file.
resolve_load_path :: proc(e: ^ast.Expr, f: ^ast.File, depth: int) -> (string, bool) {
	if e == nil || depth > 16 {
		return "", false
	}
	#partial switch e.kind {
	case .String_Literal:
		return string(e.string_bytes), true
	case .Binary:
		if e.binary_op == .Add {
			l, ok_l := resolve_load_path(e.left, f, depth + 1)
			if !ok_l {
				return "", false
			}
			r, ok_r := resolve_load_path(e.right, f, depth + 1)
			if !ok_r {
				return "", false
			}
			res, cerr := strings.concatenate([]string{l, r}, context.temp_allocator)
			if cerr != nil {
				return "", false
			}
			return res, true
		}
	case .Ident:
		if f != nil {
			for c in f.consts {
				if c.name == e.name {
					return resolve_load_path(c.expr, f, depth + 1)
				}
			}
			for g in f.globals {
				if g.name == e.name && g.expr != nil {
					return resolve_load_path(g.expr, f, depth + 1)
				}
			}
		}
	}
	return "", false
}

collect_load_expr :: proc(e: ^ast.Expr, f: ^ast.File, sink: ^load_sink) {
	if e == nil {
		return
	}
	if e.kind == .Load {
		path, path_ok := resolve_load_path(e.args[0] if len(e.args) == 1 else nil, f, 0)
		if path_ok {
			// The target may still be relative (a path computed from a
			// constant) or use a library collection: resolve it exactly like
			// the checker does before reading. #exists targets are hashed by
			// content when they are readable files, and stay conservative
			// (unresolvable) otherwise.
			full, _, resolved := sandbox.resolve_path(path, e.load_base)
			if resolved {
				path = full
			}
			if e.load_dir {
				append(&sink.dirs, path)
			} else {
				append(&sink.paths, path)
			}
		} else {
			sink.unres = true
		}
	}
	collect_load_expr(e.left, f, sink)
	collect_load_expr(e.right, f, sink)
	collect_load_expr(e.low, f, sink)
	collect_load_expr(e.high, f, sink)
	collect_load_texpr(e.type_expr, f, sink)
	for a in e.args {
		collect_load_expr(a, f, sink)
	}
	for a in e.key_exprs {
		collect_load_expr(a, f, sink)
	}
}

collect_load_texpr :: proc(te: ^ast.Type_Expr, f: ^ast.File, sink: ^load_sink) {
	if te == nil {
		return
	}
	collect_load_expr(te.array_len_expr, f, sink)
	collect_load_expr(te.const_expr, f, sink)
	collect_load_expr(te.bitset_lower_expr, f, sink)
	collect_load_expr(te.bitset_upper_expr, f, sink)
	collect_load_expr(te.mat_cols_expr, f, sink)
	collect_load_texpr(te.elem, f, sink)
	collect_load_texpr(te.key_elem, f, sink)
	collect_load_texpr(te.array_index_type, f, sink)
	collect_load_texpr(te.bitset_underlying_te, f, sink)
}

collect_load_stmt :: proc(st: ^ast.Stmt, f: ^ast.File, sink: ^load_sink) {
	if st == nil {
		return
	}
	collect_load_texpr(st.type_expr, f, sink)
	collect_load_expr(st.lhs, f, sink)
	for le in st.lhs_list {
		collect_load_expr(le, f, sink)
	}
	collect_load_expr(st.expr, f, sink)
	for ee in st.exprs {
		collect_load_expr(ee, f, sink)
	}
	collect_load_expr(st.cond, f, sink)
	collect_load_stmt(st.init, f, sink)
	collect_load_stmt(st.post, f, sink)
	for c in st.cases {
		for v in c.values {
			collect_load_expr(v, f, sink)
		}
		for b in c.body {
			collect_load_stmt(b, f, sink)
		}
	}
	for b in st.body {
		collect_load_stmt(b, f, sink)
	}
	for b in st.else_body {
		collect_load_stmt(b, f, sink)
	}
}

collect_load_params :: proc(params: []ast.Param, f: ^ast.File, sink: ^load_sink) {
	for prm in params {
		collect_load_texpr(prm.type_expr, f, sink)
		collect_load_expr(prm.default_expr, f, sink)
	}
}

collect_load_proc :: proc(pr: ^ast.Proc, f: ^ast.File, sink: ^load_sink) {
	collect_load_params(pr.params, f, sink)
	collect_load_params(pr.returns, f, sink)
	collect_load_texpr(pr.return_type, f, sink)
	collect_load_expr(pr.where_expr, f, sink)
	collect_load_expr(pr.export_expr, f, sink)
	collect_load_expr(pr.disabled_expr, f, sink)
	for st in pr.body {
		collect_load_stmt(st, f, sink)
	}
}

// collect_file_loads walks f's declarations, splitting main-file loads
// (index < counts per category) from imported loads.
collect_file_loads :: proc(f: ^ast.File, counts: Main_Counts, main_sink, imp_sink: ^load_sink) {
	for c, i in f.consts {
		sink := main_sink if i < counts.consts else imp_sink
		collect_load_expr(c.expr, f, sink)
		collect_load_texpr(c.type_expr, f, sink)
		collect_load_expr(c.when_cond, f, sink)
	}
	for g, i in f.globals {
		sink := main_sink if i < counts.globals else imp_sink
		collect_load_texpr(g.type_expr, f, sink)
		collect_load_expr(g.expr, f, sink)
		collect_load_expr(g.export_expr, f, sink)
	}
	for sd, i in f.structs {
		sink := main_sink if i < counts.structs else imp_sink
		collect_load_params(sd.fields, f, sink)
		collect_load_expr(sd.align_expr, f, sink)
		collect_load_expr(sd.min_field_align_expr, f, sink)
		collect_load_expr(sd.max_field_align_expr, f, sink)
		collect_load_texpr(sd.bit_field_backing, f, sink)
		for e in sd.bit_sizes {
			collect_load_expr(e, f, sink)
		}
		for e in sd.poly_defaults {
			collect_load_expr(e, f, sink)
		}
	}
	for ed, i in f.enums {
		sink := main_sink if i < counts.enums else imp_sink
		collect_load_texpr(ed.underlying, f, sink)
		for fld in ed.fields {
			collect_load_expr(fld.value, f, sink)
		}
	}
	for d, i in f.distincts {
		sink := main_sink if i < counts.distincts else imp_sink
		collect_load_texpr(d.underlying, f, sink)
	}
	for pt, i in f.proc_types {
		sink := main_sink if i < counts.proc_types else imp_sink
		collect_load_texpr(pt.type_expr, f, sink)
	}
	for u, i in f.unions {
		sink := main_sink if i < counts.unions else imp_sink
		for v in u.variants {
			collect_load_texpr(v, f, sink)
		}
	}
	for bs, i in f.bit_sets {
		sink := main_sink if i < counts.bit_sets else imp_sink
		collect_load_texpr(bs.type_expr, f, sink)
	}
	for sd, i in f.simd_types {
		sink := main_sink if i < counts.simd_types else imp_sink
		collect_load_texpr(sd.type_expr, f, sink)
		collect_load_expr(sd.when_cond, f, sink)
		collect_load_texpr(sd.when_else, f, sink)
	}
	for i in 0 ..< len(f.procs) {
		sink := main_sink if i < counts.procs else imp_sink
		collect_load_proc(&f.procs[i], f, sink)
	}
}

// read_load_dir_names returns the sorted regular-file names in dir.
read_load_dir_names :: proc(dir: string) -> (names: []string, ok: bool) {
	fis, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return nil, false
	}
	defer os.file_info_slice_delete(fis, context.allocator)
	out := make([dynamic]string, 0, len(fis))
	for fi in fis {
		if fi.type == .Regular {
			append(&out, strings.clone(fi.name, context.allocator))
		}
	}
	slice.sort(out[:])
	return out[:], true
}

free_loads_cache :: proc() {
	for e in file_loads_cache {
		delete(e.bytes)
	}
	delete(file_loads_cache)
	file_loads_cache = nil
	for d in file_loads_cache_dirs {
		for n in d.names {
			delete(n)
		}
		delete(d.names)
	}
	delete(file_loads_cache_dirs)
	file_loads_cache_dirs = nil
	file_loads_cache_file = nil
	file_loads_cache_unres = false
}

// file_load_entries returns the sorted, deduplicated resolvable #load
// targets of f with their contents (directories expand to their regular
// files), cached per file pointer and validated by stat + directory
// listings so data edits are picked up without re-walking the file.
file_load_entries :: proc(f: ^ast.File) -> (entries: []Load_Entry, dirs: []Load_Dir_Entry, unresolvable: bool) {
	if f == nil {
		return nil, nil, false
	}
	if file_loads_cache_file == f {
		valid := true
		for e in file_loads_cache {
			meta, ok_st := fast_stat(e.path)
			if !ok_st || !meta_matches_file(meta, e.meta) {
				valid = false
				break
			}
		}
		if valid {
			for d in file_loads_cache_dirs {
				names, ok_rd := read_load_dir_names(d.path)
				if !ok_rd || len(names) != len(d.names) {
					valid = false
				} else {
					for ni in 0 ..< len(names) {
						if names[ni] != d.names[ni] {
							valid = false
							break
						}
					}
				}
				for n in names {
					delete(n)
				}
				delete(names)
				if !valid {
					break
				}
			}
		}
		if valid {
			return file_loads_cache, file_loads_cache_dirs, file_loads_cache_unres
		}
		free_loads_cache()
	}
	all_counts := Main_Counts{
		procs = len(f.procs), groups = len(f.proc_groups), consts = len(f.consts),
		globals = len(f.globals), structs = len(f.structs), enums = len(f.enums),
		distincts = len(f.distincts), proc_types = len(f.proc_types), unions = len(f.unions),
		bit_sets = len(f.bit_sets), simd_types = len(f.simd_types), foreigns = len(f.foreign_libs),
		imports = len(f.imports),
	}
	sink: load_sink
	defer delete(sink.paths)
	defer delete(sink.dirs)
	imp_sink: load_sink
	defer delete(imp_sink.paths)
	defer delete(imp_sink.dirs)
	collect_file_loads(f, all_counts, &sink, &imp_sink)
	unres := sink.unres || imp_sink.unres
	slice.sort(sink.paths[:])
	out := make([dynamic]Load_Entry, 0, len(sink.paths))
	prev_path := ""
	read_one := proc(path: string, out: ^[dynamic]Load_Entry, unres: ^bool) {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			unres^ = true
			return
		}
		meta, _ := fast_stat(path)
		append(out, Load_Entry{path = path, bytes = data, meta = meta})
	}
	for path in sink.paths {
		if path == prev_path {
			continue
		}
		prev_path = path
		read_one(path, &out, &unres)
	}
	dir_entries := make([dynamic]Load_Dir_Entry, 0, len(sink.dirs))
	slice.sort(sink.dirs[:])
	prev_dir := ""
	for dir in sink.dirs {
		if dir == prev_dir {
			continue
		}
		prev_dir = dir
		names, ok_rd := read_load_dir_names(dir)
		if !ok_rd {
			unres = true
			continue
		}
		dmeta, _ := fast_stat(dir)
		append(&dir_entries, Load_Dir_Entry{path = dir, names = names, meta = dmeta})
		base := strings.trim_suffix(dir, "/")
		for n in names {
			full := strings.concatenate([]string{base, "/", n}, context.temp_allocator)
			read_one(full, &out, &unres)
		}
	}
	// Expanded directory files sort into the same namespace: re-sort the
	// merged entries by path so the fingerprint is order-stable.
	slice.sort_by(out[:], proc(a, b: Load_Entry) -> bool { return a.path < b.path })
	file_loads_cache = out[:]
	file_loads_cache_dirs = dir_entries[:]
	file_loads_cache_file = f
	file_loads_cache_unres = unres
	return file_loads_cache, file_loads_cache_dirs, unres
}

// file_load_fp fingerprints every resolvable #load target in f.
file_load_fp :: proc(f: ^ast.File) -> (fp: packages.Fingerprint, has: bool) {
	entries, _, unres := file_load_entries(f)
	if len(entries) == 0 && !unres {
		return {}, false
	}
	fp = packages.fingerprint_new()
	hash_u64(&fp, 0x10ad10ad10ad10ad)
	if unres {
		hash_u64(&fp, 1)
	}
	for e in entries {
		hash_str(&fp, e.path)
		hash_int(&fp, len(e.bytes))
		packages.fingerprint_add_bytes(&fp, e.bytes)
	}
	return fp, true
}

// proc_load_fp fingerprints only the #load targets one procedure uses.
proc_load_fp :: proc(f: ^ast.File, index: int) -> (fp: packages.Fingerprint, has: bool) {
	if f == nil || index < 0 || index >= len(f.procs) {
		return {}, false
	}
	sink: load_sink
	defer delete(sink.paths)
	defer delete(sink.dirs)
	collect_load_proc(&f.procs[index], f, &sink)
	if len(sink.paths) == 0 && len(sink.dirs) == 0 && !sink.unres {
		return {}, false
	}
	entries, _, _ := file_load_entries(f)
	slice.sort(sink.paths[:])
	slice.sort(sink.dirs[:])
	fp = packages.fingerprint_new()
	hash_u64(&fp, 0x10ad10ad10ad10ae)
	if sink.unres {
		hash_u64(&fp, 1)
	}
	seen := make(map[string]bool)
	defer delete(seen)
	mix_path := proc(fp: ^packages.Fingerprint, path: string, entries: []Load_Entry, seen: ^map[string]bool) {
		if seen^[path] {
			return
		}
		seen^[path] = true
		hash_str(fp, path)
		for e in entries {
			if e.path == path {
				hash_int(fp, len(e.bytes))
				packages.fingerprint_add_bytes(fp, e.bytes)
				break
			}
		}
	}
	for path in sink.paths {
		mix_path(&fp, path, entries, &seen)
	}
	for dir in sink.dirs {
		base := strings.trim_suffix(dir, "/")
		for e in entries {
			if strings.has_prefix(e.path, base) && (len(e.path) == len(base) || e.path[len(base)] == '/') {
				mix_path(&fp, e.path, entries, &seen)
			}
		}
	}
	return fp, true
}

// load_gate_blocked reports whether persist/daemon replay must fall back
// for this file: any #load that cannot be resolved statically (non-literal
// path expression or directory). Resolvable loads anywhere in the file —
// main or imported — are covered by the content fingerprints.
load_gate_blocked :: proc(f: ^ast.File, counts: Main_Counts) -> bool {
	if f == nil {
		return true
	}
	// The stat-validated load entry cache answers this: it walks the same
	// expressions and flags unresolvable (or unreadable) targets in the same
	// way - the main/imported sink split only classifies where a path is
	// recorded, not whether one is unresolvable - and file_load_fp reads the
	// same cache, so one walk serves the gate and the fingerprint.
	_, _, unres := file_load_entries(f)
	return unres
}

// incremental_load_gate caches load_gate_blocked for the daemon's session:
// the walk covers the whole flattened program (~15 ms on OLS) and a daemon
// serves many requests against the same sources. The verdict only changes
// when the load structure of the sources changes: a dependency edit is
// rejected whenever its file has any #load (resolvable or not), so it can
// only remove loads and the cached verdict stays valid; a served main-file
// edit clears the cache (its bodies may add or remove loads).
@(private)
incremental_load_gate :: proc(state: ^Incremental_State) -> bool {
	if !state.load_gate_known {
		state.load_gate_verdict = load_gate_blocked(state.session.file, state.main_counts)
		state.load_gate_known = true
	}
	return state.load_gate_verdict
}

// incremental_changed_has_loads reports whether any changed procedure (APD
// indices into the session's flattened file) contains a #load, #load_directory
// or #exists expression, resolvable or not. The load gate and the flattened
// load fingerprint depend only on those expressions, so a served edit whose
// changed bodies have none leaves both caches exact instead of re-walking the
// whole program.
@(private)
incremental_changed_has_loads :: proc(state: ^Incremental_State, changed: []int) -> bool {
	f := state.session.file
	if f == nil {
		return true
	}
	sink: load_sink
	defer delete(sink.paths)
	defer delete(sink.dirs)
	for ai in changed {
		if ai < 0 || ai >= len(f.procs) {
			// Unknown index: be conservative and let the caller recompute.
			return true
		}
		collect_load_proc(&f.procs[ai], f, &sink)
	}
	return len(sink.paths) > 0 || len(sink.dirs) > 0 || sink.unres
}

// incremental_fp_with_flattened_loads is fp_with_flattened_loads for the
// daemon's session, with the flattened file's load fingerprint cached: the
// computation walks the whole program and every main-edit request compares
// it against the baseline. Same validity rules as incremental_load_gate.
@(private)
incremental_fp_with_flattened_loads :: proc(base: packages.Fingerprint, state: ^Incremental_State) -> packages.Fingerprint {
	if !state.flattened_load_known {
		state.flattened_load_fp, state.flattened_load_has = file_load_fp(state.session.file)
		state.flattened_load_known = true
	}
	if !state.flattened_load_has {
		return base
	}
	out := packages.fingerprint_new()
	vals := [4]u64{base.a, base.b, state.flattened_load_fp.a, state.flattened_load_fp.b}
	for v in vals {
		packages.fingerprint_add_u64(&out, v)
	}
	return out
}

// fp_with_flattened_loads mixes f's whole-file load fingerprint into a
// skeleton computed from a main-only parse, so imported loads invalidate
// session entries and daemon baselines exactly like main-file loads.
fp_with_flattened_loads :: proc(base: packages.Fingerprint, f: ^ast.File) -> packages.Fingerprint {
	lfp, has := file_load_fp(f)
	if !has {
		return base
	}
	out := packages.fingerprint_new()
	vals := [4]u64{base.a, base.b, lfp.a, lfp.b}
	for v in vals {
		packages.fingerprint_add_u64(&out, v)
	}
	return out
}

// collect_load_targets returns every statically resolvable #load file and
// #load_directory directory target in f, for cache-manifest registration
// so the whole-program cache and daemon dependency checks stat them like
// source files. Caller owns both lists.
collect_load_targets :: proc(f: ^ast.File) -> (files, dirs: [dynamic]string) {
	if f == nil {
		return nil, nil
	}
	all_counts := Main_Counts{
		procs = len(f.procs), groups = len(f.proc_groups), consts = len(f.consts),
		globals = len(f.globals), structs = len(f.structs), enums = len(f.enums),
		distincts = len(f.distincts), proc_types = len(f.proc_types), unions = len(f.unions),
		bit_sets = len(f.bit_sets), simd_types = len(f.simd_types), foreigns = len(f.foreign_libs),
		imports = len(f.imports),
	}
	sink: load_sink
	imp_sink: load_sink
	collect_file_loads(f, all_counts, &sink, &imp_sink)
	delete(imp_sink.paths)
	delete(imp_sink.dirs)
	// Expand directories into their regular files too: the manifest stats
	// files individually, and a directory meta alone does not change when
	// a file's contents are edited in place.
	for dir in sink.dirs {
		if names, ok_rd := read_load_dir_names(dir); ok_rd {
			base := strings.trim_suffix(dir, "/")
			for n in names {
				full := strings.concatenate([]string{base, "/", n}, context.temp_allocator)
				append(&sink.paths, full)
			}
			for n in names {
				delete(n)
			}
			delete(names)
		}
	}
	return sink.paths, sink.dirs
}

fingerprints_equal :: proc(a, b: packages.Fingerprint) -> bool {
	return a.a == b.a && a.b == b.b
}

counts_equal :: proc(f: ^ast.File, c: Main_Counts) -> bool {
	if f == nil {
		return false
	}
	return len(f.procs) == c.procs && len(f.proc_groups) == c.groups &&
	       len(f.consts) == c.consts && len(f.globals) == c.globals &&
	       len(f.structs) == c.structs && len(f.enums) == c.enums &&
	       len(f.distincts) == c.distincts && len(f.proc_types) == c.proc_types &&
	       len(f.unions) == c.unions && len(f.bit_sets) == c.bit_sets &&
	       len(f.simd_types) == c.simd_types && len(f.foreign_libs) == c.foreigns &&
	       len(f.imports) == c.imports
}

@(private)
hash_const_decl :: proc(c: ast.Const_Decl) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	hash_str(&fp, c.name)
	hash_u64(&fp, u64(c.privacy))
	hash_bool(&fp, c.is_poly_nested)
	hash_expr_opt(&fp, c.expr)
	hash_type_expr_opt(&fp, c.type_expr)
	hash_expr_opt(&fp, c.when_cond)
	hash_bool(&fp, c.when_neg)
	return fp
}

// Name_Sink collects identifiers that may refer to a constant while walking an
// expression or type expression, and notes whether a procedure call appears.
@(private)
Name_Sink :: struct {
	names: ^map[string]bool,
	call:  bool,
}

@(private)
collect_expr_names :: proc(e: ^ast.Expr, sink: ^Name_Sink) {
	if e == nil {
		return
	}
	if e.kind == .Call {
		sink.call = true
	}
	#partial switch e.kind {
	case .Ident, .Implicit_Selector, .Call:
		if e.name != "" && sink.names != nil {
			sink.names[e.name] = true
		}
	}
	collect_expr_names(e.left, sink)
	collect_expr_names(e.right, sink)
	collect_expr_names(e.low, sink)
	collect_expr_names(e.high, sink)
	collect_type_expr_names(e.type_expr, sink)
	for a in e.args {
		collect_expr_names(a, sink)
	}
	for a in e.key_exprs {
		collect_expr_names(a, sink)
	}
}

@(private)
collect_param_names :: proc(p: ast.Param, sink: ^Name_Sink) {
	collect_type_expr_names(p.type_expr, sink)
	collect_expr_names(p.default_expr, sink)
}

@(private)
collect_type_expr_names :: proc(te: ^ast.Type_Expr, sink: ^Name_Sink) {
	if te == nil {
		return
	}
	if sink.names != nil {
		if te.name != "" { sink.names[te.name] = true }
		if te.array_len_name != "" { sink.names[te.array_len_name] = true }
		if te.bitset_underlying != "" { sink.names[te.bitset_underlying] = true }
		if te.mat_cols_name != "" { sink.names[te.mat_cols_name] = true }
	}
	collect_type_expr_names(te.elem, sink)
	collect_type_expr_names(te.key_elem, sink)
	collect_type_expr_names(te.array_index_type, sink)
	collect_expr_names(te.array_len_expr, sink)
	collect_expr_names(te.const_expr, sink)
	collect_expr_names(te.bitset_lower_expr, sink)
	collect_expr_names(te.bitset_upper_expr, sink)
	collect_expr_names(te.mat_cols_expr, sink)
	for p in te.anon_fields {
		collect_param_names(p, sink)
	}
	for m in te.anon_members {
		collect_expr_names(m.value, sink)
	}
	for v in te.anon_variants {
		collect_type_expr_names(v, sink)
	}
	for p in te.proc_params {
		collect_param_names(p, sink)
	}
	for p in te.proc_returns {
		collect_param_names(p, sink)
	}
	for a in te.type_args {
		collect_type_expr_names(a, sink)
	}
}

@(private)
Const_Dep :: struct {
	from: string,
	to:   string,
}

@(private)
same_poly_name :: proc(a, b: string) -> bool {
	if a == b {
		return true
	}
	if len(a) == len(b) + 1 && a[0] == '$' && a[1:] == b {
		return true
	}
	if len(b) == len(a) + 1 && b[0] == '$' && b[1:] == a {
		return true
	}
	return false
}

// Reports whether `name` is a polymorphic parameter name anywhere in the
// program's generic declarations.
@(private)
poly_name_in_use :: proc(state: ^Incremental_State, name: string) -> bool {
	for &t in state.session.templates {
		for pn in t.poly_names {
			if same_poly_name(pn, name) {
				return true
			}
		}
	}
	tt := &state.session.program.types
	for &g in tt.generic_structs {
		for pn in g.poly_names {
			if same_poly_name(pn, name) {
				return true
			}
		}
	}
	for &g in tt.generic_unions {
		for pn in g.poly_names {
			if same_poly_name(pn, name) {
				return true
			}
		}
	}
	return false
}

// collect_when_cond_names gathers constant names used by `when` conditions,
// including when statements nested in any statement body.
@(private)
collect_when_cond_names :: proc(s: ^ast.Stmt, names: ^map[string]bool) {
	if s == nil {
		return
	}
	if s.kind == .When {
		sink := Name_Sink{names = names}
		collect_expr_names(s.cond, &sink)
	}
	collect_when_cond_names(s.init, names)
	collect_when_cond_names(s.post, names)
	for b in s.body {
		collect_when_cond_names(b, names)
	}
	for b in s.else_body {
		collect_when_cond_names(b, names)
	}
	for c in s.cases {
		for b in c.body {
			collect_when_cond_names(b, names)
		}
	}
}

// collect_stmt_names gathers every identifier that may name a constant from a
// statement tree.
@(private)
collect_stmt_names :: proc(s: ^ast.Stmt, names: ^map[string]bool) {
	if s == nil {
		return
	}
	sink := Name_Sink{names = names}
	collect_type_expr_names(s.type_expr, &sink)
	collect_expr_names(s.lhs, &sink)
	collect_expr_names(s.expr, &sink)
	collect_expr_names(s.cond, &sink)
	for e in s.lhs_list {
		collect_expr_names(e, &sink)
	}
	for e in s.exprs {
		collect_expr_names(e, &sink)
	}
	collect_stmt_names(s.init, names)
	collect_stmt_names(s.post, names)
	for b in s.body {
		collect_stmt_names(b, names)
	}
	for b in s.else_body {
		collect_stmt_names(b, names)
	}
	for c in s.cases {
		for v in c.values {
			collect_expr_names(v, &sink)
		}
		for b in c.body {
			collect_stmt_names(b, names)
		}
	}
}

@(private)
proc_is_generic_template :: proc(p: ast.Proc) -> bool {
	return len(p.poly_names) > 0 || len(p.enclosing_poly_names) > 0
}

// Decides whether a constant-value-only edit can be replayed on the live
// session. Returns the constant indices whose cached resolution must be
// dropped and the AST procedure indices that must be re-checked, or ok=false
// when the edit touches state the session cannot rebuild in place (type-level
// constant uses, aliases, generic constructs).
plan_const_edits :: proc(state: ^Incremental_State, new_ast: ^ast.File) -> (affected: []int, recheck: []int, ok: bool) {
	counts := state.main_counts
	s := &state.session
	changed := make([dynamic]int, 0, 4)
	defer delete(changed)
	for i in 0 ..< counts.consts {
		if !fingerprints_equal(hash_const_decl(s.file.consts[i]), hash_const_decl(new_ast.consts[i])) {
			append(&changed, i)
		}
	}
	if len(changed) == 0 {
		return nil, nil, false
	}
	changed_names := make(map[string]bool, len(changed))
	defer delete(changed_names)
	for i in changed {
		if new_ast.consts[i].is_poly_nested || s.file.consts[i].is_poly_nested {
			return nil, nil, false
		}
		changed_names[new_ast.consts[i].name] = true
	}
	// A constant whose name collides with a polymorphic parameter name can be
	// picked up by the global name-keyed constant maps while generic stdlib
	// code is checked, leaving baseline-only instantiations behind. Rebuild.
	for n in changed_names {
		if poly_name_in_use(state, n) {
			return nil, nil, false
		}
	}
	// Dependency edges between main-file constants (from -> to means from's
	// value may depend on to).
	deps := make([dynamic]Const_Dep, 0, 16)
	defer delete(deps)
	call_names := make(map[string]bool, 4)
	defer delete(call_names)
	for i in 0 ..< counts.consts {
		cd := &new_ast.consts[i]
		refs := make(map[string]bool, 8)
		sink := Name_Sink{names = &refs}
		collect_expr_names(cd.expr, &sink)
		collect_type_expr_names(cd.type_expr, &sink)
		collect_expr_names(cd.when_cond, &sink)
		if sink.call {
			call_names[cd.name] = true
		}
		for r in refs {
			if r != cd.name {
				append(&deps, Const_Dep{from = cd.name, to = r})
			}
		}
		delete(refs)
	}
	// Reverse closure: constants whose cached values must be dropped. A const
	// calling a procedure may read any constant from that procedure, so its
	// value is treated as potentially changed too.
	affected_names := make(map[string]bool, counts.consts)
	defer delete(affected_names)
	for n in changed_names { affected_names[n] = true }
	for n in call_names { affected_names[n] = true }
	for progress := true; progress; {
		progress = false
		for d in deps {
			if affected_names[d.from] || !affected_names[d.to] {
				continue
			}
			affected_names[d.from] = true
			progress = true
		}
	}
	// A `when` condition selecting a different branch changes which code was
	// checked. The session keeps types/instantiations from the previously
	// checked branch, so the result could not match a full build byte for
	// byte; rebuild instead.
	when_names := make(map[string]bool, 16)
	defer delete(when_names)
	for i in 0 ..< counts.procs {
		for st in new_ast.procs[i].body {
			collect_when_cond_names(st, &when_names)
		}
	}
	for n in when_names {
		if affected_names[n] {
			return nil, nil, false
		}
	}
	// Non-body contexts (signatures, globals, type declarations, when
	// conditions) embed checked values. If a changed constant reaches one,
	// only a full rebuild is safe.
	seeds := make(map[string]bool, 32)
	defer delete(seeds)
	sink_seed := Name_Sink{names = &seeds}
	for i in 0 ..< counts.procs {
		p := new_ast.procs[i]
		for param in p.params { collect_param_names(param, &sink_seed) }
		collect_type_expr_names(p.return_type, &sink_seed)
		for r in p.returns { collect_param_names(r, &sink_seed) }
		collect_expr_names(p.where_expr, &sink_seed)
	}
	for i in 0 ..< counts.globals {
		g := new_ast.globals[i]
		collect_type_expr_names(g.type_expr, &sink_seed)
		collect_expr_names(g.expr, &sink_seed)
	}
	for i in 0 ..< counts.structs {
		sd := new_ast.structs[i]
		collect_expr_names(sd.align_expr, &sink_seed)
		for d in sd.poly_defaults { collect_expr_names(d, &sink_seed) }
		for fld in sd.fields { collect_param_names(fld, &sink_seed) }
	}
	for i in 0 ..< counts.enums {
		ed := new_ast.enums[i]
		collect_type_expr_names(ed.underlying, &sink_seed)
		for fld in ed.fields { collect_expr_names(fld.value, &sink_seed) }
	}
	for i in 0 ..< counts.distincts {
		collect_type_expr_names(new_ast.distincts[i].underlying, &sink_seed)
	}
	for i in 0 ..< counts.proc_types {
		collect_type_expr_names(new_ast.proc_types[i].type_expr, &sink_seed)
	}
	for i in 0 ..< counts.unions {
		for v in new_ast.unions[i].variants { collect_type_expr_names(v, &sink_seed) }
	}
	for i in 0 ..< counts.bit_sets {
		collect_type_expr_names(new_ast.bit_sets[i].type_expr, &sink_seed)
	}
	for i in 0 ..< counts.simd_types {
		sd := new_ast.simd_types[i]
		collect_type_expr_names(sd.type_expr, &sink_seed)
		collect_expr_names(sd.when_cond, &sink_seed)
		collect_type_expr_names(sd.when_else, &sink_seed)
	}
	for i in 0 ..< counts.consts {
		collect_expr_names(new_ast.consts[i].when_cond, &sink_seed)
	}
	// Forward closure from the seed names through constant dependencies.
	seen := make(map[string]bool, len(seeds))
	defer delete(seen)
	work := make([dynamic]string, 0, len(seeds))
	defer delete(work)
	for n in seeds {
		seen[n] = true
		append(&work, n)
	}
	for len(work) > 0 {
		n := work[len(work) - 1]
		resize(&work, len(work) - 1)
		if changed_names[n] || call_names[n] {
			return nil, nil, false
		}
		for d in deps {
			if d.from == n && !seen[d.to] {
				seen[d.to] = true
				append(&work, d.to)
			}
		}
	}
	n_affected := 0
	for i in 0 ..< counts.consts {
		if affected_names[new_ast.consts[i].name] {
			n_affected += 1
		}
	}
	if n_affected == 0 {
		return nil, nil, false
	}
	affected = make([]int, n_affected)
	k := 0
	for i in 0 ..< counts.consts {
		if affected_names[new_ast.consts[i].name] {
			affected[k] = i
			k += 1
		}
	}
	// Ordinary procedures are always re-checked. Generic templates are only
	// re-checked when they mention an affected constant: their concrete
	// instantiations live in the program, so a template mentioning the
	// constant cannot be replayed and recheck_session_procs rejects it.
	recheck_dyn := make([dynamic]int, 0, counts.procs)
	for i in 0 ..< counts.procs {
		p := &new_ast.procs[i]
		include := true
		if proc_is_generic_template(p^) {
			body_names := make(map[string]bool, 16)
			for st in p.body {
				collect_stmt_names(st, &body_names)
			}
			include = false
			for n in body_names {
				if affected_names[n] {
					include = true
					break
				}
			}
			delete(body_names)
		}
		if include {
			append(&recheck_dyn, i)
		}
	}
	recheck = recheck_dyn[:]
	return affected, recheck, true
}

// Prepares baseline hashes and metadata in state after a full build.
incremental_finalize_baseline :: proc(state: ^Incremental_State, file: ^ast.File, counts: Main_Counts, imports_fp, identity_fp: packages.Fingerprint, compiler_fp: packages.Fingerprint, manifest_paths: packages.Manifest_Paths, test_mode: bool, cache_dir_path, abs_src: string, loaded: ^packages.Loaded = nil, main_text: string = "", entry: ^Entry = nil, display_src: string = "") {
	state.main_counts = counts
	state.skel_hash = hash_file_skeleton(file, counts)
	state.skel_base_hash = hash_file_skeleton_base(file, counts)
	state.body_hashes = make([]packages.Fingerprint, counts.procs)
	for i in 0 ..< counts.procs {
		state.body_hashes[i] = hash_proc_body(file, i)
	}
	state.imports_fp = imports_fp
	state.identity_fp = identity_fp
	state.compiler_fp = compiler_fp
	state.manifest_paths = manifest_paths
	state.test_mode = test_mode
	state.main_abs = abs_src
	state.entry_display = display_src
	// A directory entry's main-edit path handles entry file 0 only (the rest
	// are dep_files records); the socket stays keyed by the directory.
	if entry != nil && entry.is_dir && len(entry.files) > 0 {
		state.main_abs = entry.files[0].path
	}
	state.sock_path = incremental_socket_path(cache_dir_path, abs_src, test_mode, compiler_fp)
	state.persistent_alloc = context.allocator
	state.guard_proc_count = len(state.session.program.procs)
	state.guard_type_count = len(state.session.program.types.infos)
	state.guard_global_count = len(state.session.program.globals)
	state.guard_template_count = len(state.session.templates)
	state.guard_inst_count = len(state.session.instantiations)
	state.guard_group_count = len(state.session.proc_groups)
	state.file_metas = make([]File_Meta, len(manifest_paths.files))
	for path, i in manifest_paths.files {
		meta, ok := fast_stat(path)
		if ok {
			state.file_metas[i] = meta
		}
	}
	dir_deps := make([dynamic]Dir_Dep, 0, len(manifest_paths.dirs))
	for path in manifest_paths.dirs {
		meta, ok := fast_stat(path)
		names, names_ok := dep_dir_names(path)
		append(&dir_deps, Dir_Dep{path = path, meta = meta if ok else {}, names = names if names_ok else nil})
	}
	state.dir_deps = dir_deps[:]
	if entry != nil && entry.is_dir {
		// The entry package's file set is part of the daemon's identity: an
		// added, removed or renamed entry file changes the program. Only
		// .odin files count (the directory may hold the output binary).
		state.entry_dir = strings.clone(abs_src, context.allocator)
		state.entry_file_names = make([]string, len(entry.files))
		for ef, i in entry.files {
			state.entry_file_names[i] = strings.clone(os.base(ef.path), context.allocator)
		}
		slice.sort(state.entry_file_names)
	}
	state.strict_metas = make([]File_Meta, len(manifest_paths.strict))
	for path, i in manifest_paths.strict {
		meta, ok := fast_stat(path)
		if ok {
			state.strict_metas[i] = meta
		}
	}
	if main_text != "" {
		state.main_text = strings.clone(main_text, context.allocator)
	}
	if m, ok := fast_stat(state.main_abs); ok {
		state.main_meta = m
	}
	incremental_capture_dep_files(state, loaded, entry)
}

// incremental_capture_dep_files records, for every imported source file, its
// path, baseline text, stat metadata and where its procedures live in the
// flattened AST, then verifies that folding those texts reproduces the
// loader's imports fingerprint (the proof the daemon can recompute it after an
// edit). Anything unexpected leaves dep_files nil: dependency editing is then
// disabled and the daemon keeps falling back, never serving a stale image.
//
// For a directory entry, the entry package's files beyond the first are
// recorded too (entry_dep_count leading records): they are merged into the
// main file exactly like imported files (source ids 2..N; the main file is 1)
// and their edits are served by the same per-file path. The entry's first
// file stays the main file of the daemon (the main-edit path).
@(private)
incremental_capture_dep_files :: proc(state: ^Incremental_State, loaded: ^packages.Loaded, entry: ^Entry = nil) {
	if loaded == nil || len(loaded.packages) == 0 {
		return
	}
	state.entry_is_dir = entry != nil && entry.is_dir
	if state.entry_is_dir {
		// Cleared only at the end of a complete baseline: any early return
		// below leaves the daemon unable to serve (an entry file outside the
		// baseline would go unnoticed).
		state.serve_disabled = true
	}
	entry_extra := 0
	if entry != nil && entry.is_dir && len(entry.files) > 0 {
		entry_extra = len(entry.files) - 1
	}
	imported := 0
	for i in 0 ..< len(loaded.packages) {
		imported += len(loaded.packages[i].files)
	}
	if imported != len(loaded.texts) || state.session.file == nil {
		inc_debug_log("dep baseline: %d files but %d texts", imported, len(loaded.texts))
		return
	}
	total := entry_extra + imported
	for k in 0 ..< len(loaded.texts) {
		if loaded.texts[k] == nil {
			// Already transferred by an earlier finalize of this same load
			// (a rejected session resume finalizes twice): the existing
			// baseline still describes it.
			return
		}
	}
	deps := make([]Dep_File, total)
	included_deps := make([dynamic]int, 0, total)
	k := 0
	for j in 1 ..< 1 + entry_extra {
		ef := entry.files[j]
		meta, ok := fast_stat(ef.path)
		if !ok {
			inc_debug_log("dep baseline: cannot stat %s", ef.path)
			return
		}
		deps[k] = Dep_File{
			path       = ef.path,
			text       = ef.text,
			meta       = meta,
			pkg_index  = 0,
			file_index = j,
			included   = true,
			source_id  = u32(j + 1),
			proc_start = -1,
		}
		append(&included_deps, k)
		k += 1
	}
	next_sid := u32(2 + entry_extra)
	for i in 0 ..< len(loaded.packages) {
		lp := &loaded.packages[i]
		for j in 0 ..< len(lp.files) {
			meta, ok := fast_stat(lp.files[j])
			if !ok {
				inc_debug_log("dep baseline: cannot stat %s", lp.files[j])
				return
			}
			if j >= len(lp.file_included) {
				inc_debug_log("dep baseline: no include flag for %s", lp.files[j])
				return
			}
			inc := lp.file_included[j]
			deps[k] = Dep_File{
				path       = lp.files[j],
				text       = string(loaded.texts[k - entry_extra]),
				meta       = meta,
				pkg_index  = i,
				file_index = j,
				included   = inc,
				proc_start = -1,
			}
			if inc {
				// Source ids count only included files, in merge order.
				deps[k].source_id = next_sid
				next_sid += 1
				append(&included_deps, k)
			}
			k += 1
		}
	}
	// Procedures of the flattened AST group by source id in merge order (the
	// main file is id 1; the entry package's other files and imported files
	// follow in the order above). Files without procedures simply have no
	// group.
	prev_sid := u32(0)
	for &p, ai in state.session.file.procs {
		sid := p.source_id
		if sid == 0 {
			// Synthetic (the test runner's main) or unknown: not part of a file.
			continue
		}
		if sid < prev_sid || (sid > 1 && int(sid) - 2 >= len(included_deps)) {
			inc_debug_log("dep baseline: unexpected source id %d at proc %d", sid, ai)
			return
		}
		prev_sid = sid
		if sid == 1 {
			// The entry file itself; its edits go through the main path.
			continue
		}
		d := &deps[included_deps[int(sid) - 2]]
		if d.proc_start < 0 {
			d.proc_start = ai
		}
		d.proc_count += 1
	}
	state.entry_dep_count = entry_extra
	state.dep_files = deps
	for k2 in 0 ..< len(loaded.texts) {
		loaded.texts[k2] = nil
	}
	state.imports_fp_mirrorable = fingerprints_equal(incremental_recompute_imports_fp(state), state.imports_fp)
	if !state.imports_fp_mirrorable {
		inc_debug_log("dep baseline: imports fingerprint is not mirrorable")
	}
	if state.entry_is_dir {
		state.serve_disabled = false
	}
	inc_debug_log("dep baseline: %d file(s), %d entry, %d included, mirrorable %v", total, entry_extra, len(included_deps), state.imports_fp_mirrorable)
}

// incremental_recompute_imports_fp replays the loader's imports fingerprint
// fold over the retained dependency texts (path, included flag, bytes - in
// discovery order). It is only trusted when the baseline self-check proved it
// equal to the loader's value. Entry-package files are skipped: the loader's
// fingerprint covers imported packages only, and a directory entry's extra
// files are merged like imports but are not part of it.
@(private)
incremental_recompute_imports_fp :: proc(state: ^Incremental_State) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	flag: [1]u8
	for &d in state.dep_files[state.entry_dep_count:] {
		flag[0] = 1 if d.included else 0
		packages.fingerprint_add_bytes(&fp, transmute([]u8)d.path)
		packages.fingerprint_add_bytes(&fp, flag[:])
		packages.fingerprint_add_bytes(&fp, transmute([]u8)d.text)
	}
	return fp
}

// incremental_entry_text rebuilds the entry package's combined text (every
// file preceded by its name, exactly as entry_read lays it out) from the
// retained per-file texts: dep_files for a directory entry's files beyond the
// first, main_file_text for the first. Whole-program cache seeds hash this text
// (main_hash and seed fingerprint), so after any entry file edit it must be the
// text the next client will compute, or the image cache entry could never match.
// For a file entry it is just the main text.
incremental_entry_text :: proc(state: ^Incremental_State, main_file_text: string) -> string {
	if !state.entry_is_dir {
		return main_file_text
	}
	total := 0
	for j in 0 ..< state.entry_dep_count + 1 {
		path := state.main_abs
		t := main_file_text
		if j > 0 {
			d := &state.dep_files[j - 1]
			path = d.path
			t = d.text
		}
		total += len(path) + 1 + len(t) + 1
	}
	buf := make([]u8, total)
	off := 0
	for j in 0 ..< state.entry_dep_count + 1 {
		path := state.main_abs
		t := main_file_text
		if j > 0 {
			d := &state.dep_files[j - 1]
			path = d.path
			t = d.text
		}
		copy(buf[off:], path)
		off += len(path)
		buf[off] = '\n'
		off += 1
		copy(buf[off:], t)
		off += len(t)
		buf[off] = '\n'
		off += 1
	}
	return string(buf)
}

// dep_dir_names returns the sorted regular-file names of a dependency
// directory (caller frees each name and the slice).
@(private)
dep_dir_names :: proc(path: string) -> (names: []string, ok: bool) {
	fis, err := os.read_all_directory_by_path(path, context.allocator)
	if err != nil {
		return nil, false
	}
	defer os.file_info_slice_delete(fis, context.allocator)
	out := make([dynamic]string, 0, len(fis))
	for fi in fis {
		if fi.type == .Regular {
			append(&out, strings.clone(fi.name, context.allocator))
		}
	}
	slice.sort(out[:])
	return out[:], true
}

// incremental_changed_deps stats every dependency: manifest directories and
// #load targets must be untouched (ok=false means fall back), source files are
// collected as changed indices for the dependency-edit path. Without a
// dependency baseline (dep_files nil) any manifest file change falls back, as
// every daemon request did before dependency editing.
@(private)
incremental_changed_deps :: proc(state: ^Incremental_State) -> (changed: [dynamic]int, ok: bool) {
	ok = true
	if state.serve_disabled {
		inc_debug_log("serving disabled for this entry")
		return changed, false
	}
	if state.entry_is_dir {
		// The entry package's file set: an added, removed or renamed .odin
		// file changes the program this session was built from.
		names, scan_ok := packages.collect_entry_files(state.entry_dir)
		if !scan_ok {
			inc_debug_log("entry dir unreadable: %s", state.entry_dir)
			return changed, false
		}
		same := len(names) == len(state.entry_file_names)
		if same {
			bases := make([]string, len(names))
			defer delete(bases)
			for n, i in names {
				bases[i] = os.base(n)
			}
			slice.sort(bases)
			for k in 0 ..< len(bases) {
				if bases[k] != state.entry_file_names[k] {
					same = false
					break
				}
			}
		}
		packages.free_entry_files(names)
		if !same {
			inc_debug_log("entry file set changed in %s", state.entry_dir)
			return changed, false
		}
	}
	for &d in state.dir_deps {
		meta, st_ok := fast_stat(d.path)
		if !st_ok {
			inc_debug_log("dependency dir unreadable: %s", d.path)
			return changed, false
		}
		if meta_matches_dir(meta, d.meta) {
			continue
		}
		// The directory entry changed without necessarily changing the
		// program: an editor's atomic save renames a file over itself, which
		// bumps the directory timestamp. Accept only an unchanged file set;
		// content edits of existing files are caught by their own stats.
		names, names_ok := dep_dir_names(d.path)
		same := names_ok && len(names) == len(d.names)
		if same {
			for k in 0 ..< len(names) {
				if names[k] != d.names[k] {
					same = false
					break
				}
			}
		}
		if names_ok {
			for n in names { delete(n) }
			delete(names)
		}
		if !same {
			inc_debug_log("dependency dir changed: %s", d.path)
			return changed, false
		}
		d.meta = meta
	}
	for path, i in state.manifest_paths.strict {
		meta, st_ok := fast_stat(path)
		if !st_ok || !meta_matches_file(meta, state.strict_metas[i]) {
			inc_debug_log("dependency load target changed: %s", path)
			return changed, false
		}
	}
	if state.dep_files == nil {
		for path, i in state.manifest_paths.files {
			meta, st_ok := fast_stat(path)
			if !st_ok || !meta_matches_file(meta, state.file_metas[i]) {
				inc_debug_log("dependency changed: %s", path)
				return changed, false
			}
		}
		return changed, true
	}
	for &d, i in state.dep_files {
		meta, st_ok := fast_stat(d.path)
		if !st_ok || !meta_matches_file(meta, d.meta) {
			inc_debug_log("dependency changed: %s", d.path)
			append(&changed, i)
		}
	}
	return changed, true
}

@(private)
incremental_socket_path :: proc(cache_dir_path, abs_src: string, test_mode: bool, compiler_fp: packages.Fingerprint) -> string {
	fp := packages.fingerprint_new()
	packages.fingerprint_add_string(&fp, "odinc-inc-sock-v1")
	packages.fingerprint_add_string(&fp, cache_dir_path)
	packages.fingerprint_add_string(&fp, abs_src)
	flag: [1]u8
	flag[0] = 1 if test_mode else 0
	packages.fingerprint_add_bytes(&fp, flag[:])
	packages.fingerprint_add_u64(&fp, compiler_fp.a)
	packages.fingerprint_add_u64(&fp, compiler_fp.b)
	if root, ok := os.lookup_env("ODIN_ROOT", context.allocator); ok && root != "" {
		packages.fingerprint_add_string(&fp, root)
	}
	return fmt.aprintf("/tmp/odinc-inc-%x-%x.sock", fp.a, fp.b)
}

Sockaddr_Un :: struct {
	family: u16,
	path:   [108]u8,
}

@(private)
fill_sockaddr :: proc(addr: ^Sockaddr_Un, path: string) -> u32 {
	addr^ = {}
	addr.family = 1 // AF_UNIX
	n := len(path)
	if n > 107 {
		n = 107
	}
	copy(addr.path[:n], transmute([]u8)path[:n])
	addr.path[n] = 0
	return u32(2 + n + 1)
}

@(private)
sock_read_exact :: proc(fd: i32, buf: []u8) -> bool {
	off := 0
	for off < len(buf) {
		n := c_read(fd, rawptr(&buf[off]), len(buf) - off)
		if n <= 0 {
			return false
		}
		off += n
	}
	return true
}

@(private)
sock_write_all :: proc(fd: i32, buf: []u8) -> bool {
	off := 0
	for off < len(buf) {
		n := c_write(fd, rawptr(&buf[off]), len(buf) - off)
		if n <= 0 {
			return false
		}
		off += n
	}
	return true
}

@(private)
put_u32 :: proc(buf: []u8, off: ^int, v: u32) {
	write_u32_le(buf, off^, v)
	off^ += 4
}

@(private)
get_u32 :: proc(buf: []u8, off: ^int) -> (u32, bool) {
	if off^ + 4 > len(buf) {
		return 0, false
	}
	v := read_u32_le(buf, off^)
	off^ += 4
	return v, true
}

@(private)
send_incremental_reply :: proc(fd: i32, status: u32, msg: string) -> bool {
	n := 8 + len(msg)
	buf := make([]u8, n)
	pos := 0
	put_u32(buf, &pos, status)
	put_u32(buf, &pos, u32(len(msg)))
	if len(msg) > 0 {
		copy(buf[pos:], transmute([]u8)msg)
	}
	return sock_write_all(fd, buf)
}

Incremental_Client_Result :: enum {
	Not_Available,
	Ok,
	Fallback,
}

// incremental_disabled is ODINC_NO_INCREMENTAL=1: the build never connects to
// or spawns the daemon (the persisted emission replay and the whole-program
// cache still apply). Used by the cache tests and benchmarks that must
// exercise the disk path.
incremental_disabled :: proc() -> bool {
	v, ok := os.lookup_env("ODINC_NO_INCREMENTAL", context.allocator)
	return ok && v != "" && v != "0"
}

@(private)
incremental_try_client :: proc(out_path, src_path, abs_src: string, test_mode, show_timings: bool, compiler_fp: packages.Fingerprint) -> (Incremental_Client_Result, string) {
	if incremental_disabled() {
		return .Not_Available, ""
	}
	cache_dir_path := cache_dir()
	sock_path := incremental_socket_path(cache_dir_path, abs_src, test_mode, compiler_fp)
	inc_debug_log("client %s (pid %d)", sock_path, os.get_pid())
	addr: Sockaddr_Un
	addr_len := fill_sockaddr(&addr, sock_path)
	fd := c_socket(1, 1, 0)
	if fd < 0 {
		return .Not_Available, ""
	}
	if c_connect(fd, rawptr(&addr), addr_len) != 0 {
		c_close(fd)
		inc_debug_log("client connect failed")
		return .Not_Available, ""
	}
	// The daemon writes the output itself, so it must receive a path that does
	// not depend on the daemon's working directory: a daemon is spawned by
	// whichever client started it, not necessarily this one. Resolving a
	// relative path through realpath fails for an output that does not exist
	// yet (the common case), so anchor it to this client's cwd directly.
	abs_out := out_path
	if !os.is_absolute_path(out_path) {
		if cwd, cwd_err := os.get_working_directory(context.allocator); cwd_err == nil && cwd != "" {
			abs_out = fmt.aprintf("%s/%s", cwd, out_path)
		}
	}
	req_len := 12 + 4 + len(src_path) + 4 + len(abs_out)
	req := make([]u8, req_len)
	pos := 0
	put_u32(req, &pos, 0x4f44494e) // ODIN
	put_u32(req, &pos, 1)          // protocol version
	flags: u32 = 0
	if test_mode { flags |= 1 }
	if show_timings { flags |= 2 }
	put_u32(req, &pos, flags)
	put_u32(req, &pos, u32(len(src_path)))
	if len(src_path) > 0 {
		copy(req[pos:], transmute([]u8)src_path)
		pos += len(src_path)
	}
	put_u32(req, &pos, u32(len(abs_out)))
	if len(abs_out) > 0 {
		copy(req[pos:], transmute([]u8)abs_out)
		pos += len(abs_out)
	}
	if !sock_write_all(fd, req) {
		c_close(fd)
		return .Not_Available, ""
	}
	hdr: [8]u8
	if !sock_read_exact(fd, hdr[:]) {
		c_close(fd)
		return .Fallback, ""
	}
	hp := 0
	status, s_ok := get_u32(hdr[:], &hp)
	mlen, m_ok := get_u32(hdr[:], &hp)
	if !s_ok || !m_ok {
		c_close(fd)
		return .Fallback, ""
	}
	msg := ""
	if mlen > 0 {
		if mlen > 1024 * 1024 {
			c_close(fd)
			return .Fallback, ""
		}
		mbuf := make([]u8, int(mlen))
		if !sock_read_exact(fd, mbuf) {
			c_close(fd)
			return .Fallback, ""
		}
		msg = string(mbuf)
	}
	c_close(fd)
	if status == 0 {
		return .Ok, msg
	}
	return .Fallback, msg
}

@(private)
unlink_socket_path :: proc(path: string) {
	cpath := make([]u8, len(path) + 1)
	copy(cpath, transmute([]u8)path)
	cpath[len(path)] = 0
	c_unlink(cstring(raw_data(cpath)))
	delete(cpath)
}

@(private)
Poll_Fd :: struct {
	fd:      i32,
	events:  i16,
	revents: i16,
}

// daemon_request_pending reports whether a client is already waiting on the
// daemon's listening socket (waiting up to wait_ms for one to arrive).
// Post-reply cache saves are pure optimizations for later invocations: when
// the next request is queued, serving it first is strictly better than
// finishing a save (the client would block for its whole duration), and every
// entry is re-validated on load, so skipping is safe.
@(private)
daemon_request_pending :: proc(state: ^Incremental_State, wait_ms: i32) -> bool {
	if state == nil || state.listener <= 0 {
		return false
	}
	pfd := Poll_Fd{fd = state.listener, events = 1, revents = 0}
	return c_poll(rawptr(&pfd), 1, wait_ms) > 0
}

@(private)
incremental_spawn_server :: proc(state: ^Incremental_State) {
	if state == nil || state.sock_path == "" || incremental_disabled() {
		return
	}
	unlink_socket_path(state.sock_path)
	addr: Sockaddr_Un
	addr_len := fill_sockaddr(&addr, state.sock_path)
	lfd := c_socket(1, 1, 0)
	if lfd < 0 {
		return
	}
	if c_bind(lfd, rawptr(&addr), addr_len) != 0 {
		c_close(lfd)
		return
	}
	if c_listen(lfd, 8) != 0 {
		c_close(lfd)
		unlink_socket_path(state.sock_path)
		return
	}
	pid := c_fork()
	if pid < 0 {
		c_close(lfd)
		unlink_socket_path(state.sock_path)
		return
	}
	if pid == 0 {
		// Child daemon: close stdio so the parent's pipes are released promptly.
		c_close(0)
		c_close(1)
		c_close(2)
		incremental_server_loop(lfd, state)
		c__exit(0)
	}
	c_close(lfd)
}

@(private)
incremental_fallback_reply :: proc(fd: i32, state: ^Incremental_State, reason: string = "") -> bool {
	if reason != "" {
		inc_debug_log("fallback: %s", reason)
	}
	// Unlink before replying so a subsequent full build that respawns a daemon
	// cannot have its freshly-bound socket removed by this exiting process.
	unlink_socket_path(state.sock_path)
	send_incremental_reply(fd, 1, "")
	c_close(fd)
	return false
}

// emit_split_note renders the emission phase split (setup / procedure loop /
// finish / store) of a served request when ODINC_DEBUG_EMIT_SPLIT is set. It
// travels in the reply because the daemon has no stderr.
@(private)
emit_split_note :: proc(stats: ^x64.Emit_Stats) -> string {
	if !emit_split_debug() {
		return ""
	}
	return fmt.aprintf("timings:   incremental emit split: setup %.1f ms, loop %.1f ms, finish %.1f ms (fold %.1f), store %.1f ms\n",
		stats.split_setup_ms, stats.split_loop_ms, stats.split_finish_ms, stats.split_fold_ms, stats.split_store_ms)
}

// parse_split_note renders the front of a served request: the dependency stat
// scan, the main file read, its parse, the import plan + pre-load fingerprint,
// and the AST rewrite. Debug-gated like emit_split_note.
@(private)
parse_split_note :: proc(t0, deps, read, gate, parsed, planned, parse_done: time.Tick) -> string {
	if !emit_split_debug() {
		return ""
	}
	ms :: proc(a, b: time.Tick) -> f64 {
		return time.duration_milliseconds(time.tick_diff(a, b))
	}
	return fmt.aprintf("timings:   incremental parse split: deps+req %.1f ms, read %.1f ms, load gate %.1f ms, parse %.1f ms, plan+rewrite %.1f ms\n",
		ms(t0, deps), ms(deps, read), ms(read, gate), ms(gate, parsed), ms(parsed, parse_done))
}

// inc_debug_log appends a diagnostic line to ODINC_DEBUG_INC_LOG when set. The
// daemon closes its stdio at spawn, so a file is the only way to see inside it.
@(private)
inc_debug_log :: proc(format: string, args: ..any) {
	path, ok := os.lookup_env("ODINC_DEBUG_INC_LOG", context.allocator)
	if !ok || path == "" {
		return
	}
	f, err := os.open(path, os.O_APPEND | os.O_CREATE | os.O_WRONLY, os.Permissions_Read_All + {.Write_User})
	if err != nil {
		return
	}
	defer os.close(f)
	fmt.fprintf(f, format, ..args)
	fmt.fprintln(f)
}

// inc_mem_debug is set once per daemon from ODINC_DEBUG_INC_LOG: the memory
// traces below are diagnostic and cost nothing when the log is off.
inc_mem_debug: bool

// inc_mem_log traces the daemon's memory footprint through ODINC_DEBUG_INC_LOG:
// the arena package's global accounting (live = allocated - reclaimed) and the
// two arenas the daemon swaps per request. Diagnostic only.
@(private)
inc_mem_log :: proc(tag: string, state: ^Incremental_State) {
	if !inc_mem_debug || state == nil {
		return
	}
	inc_debug_log("mem[%s] live=%d alloc=%d reclaimed=%d cache_ar=%d link_ar=%d procs=%d types=%d globals=%d",
		tag, arena.total_allocated - arena.total_reclaimed, arena.total_allocated, arena.total_reclaimed,
		state.cache_arena.total, state.link_cache_arena.total,
		len(state.session.program.procs), len(state.session.program.types.infos), len(state.session.program.globals))
}


// proc_skel_fp is a procedure's declaration skeleton fingerprint (name and
// signature; no positions, no body).
@(private)
proc_skel_fp :: proc(p: ast.Proc) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	hash_proc_skeleton(&fp, p)
	return fp
}

// incremental_try_added_proc serves a main-file edit that adds exactly one
// plain procedure and changes nothing else: the existing procedures keep
// their bodies, the file's other declarations (constants, globals, types,
// imports, groups) are skeleton-identical, and the new procedure checks
// cleanly through sema.session_add_proc. The added procedure is spliced into
// the session's flattened AST at its source position and becomes a regular
// part of the session (its checked record is appended to the program).
// Anything else returns false and the caller falls back to a full check.
@(private)
incremental_try_added_proc :: proc(state: ^Incremental_State, new_ast: ^ast.File, diags: ^diag.List) -> bool {
	if state.session.file == nil {
		return false
	}
	old_n := state.main_counts.procs
	new_n := len(new_ast.procs)
	if old_n < 0 || new_n != old_n + 1 {
		return false
	}
	counts := state.main_counts
	counts.procs = new_n
	if !counts_equal(new_ast, counts) {
		return false
	}
	// Align old and new procedures by declaration skeleton. The skeleton
	// hashes the name and the signature and nothing positional, so it is
	// unique per declaration and unchanged by body edits; exactly one new
	// procedure may be unmatched.
	old_sk := make([]packages.Fingerprint, old_n)
	defer delete(old_sk)
	new_sk := make([]packages.Fingerprint, new_n)
	defer delete(new_sk)
	for i in 0 ..< old_n {
		old_sk[i] = proc_skel_fp(state.session.file.procs[i])
	}
	for i in 0 ..< new_n {
		new_sk[i] = proc_skel_fp(new_ast.procs[i])
	}
	k := -1
	for i in 0 ..< new_n {
		matches := 0
		for j in 0 ..< old_n {
			if fingerprints_equal(new_sk[i], old_sk[j]) {
				matches += 1
			}
		}
		if matches == 0 {
			if k >= 0 {
				return false
			}
			k = i
		} else if matches > 1 {
			return false
		}
	}
	if k < 0 {
		return false
	}
	for j in 0 ..< old_n {
		matches := 0
		for i in 0 ..< new_n {
			if fingerprints_equal(new_sk[i], old_sk[j]) {
				matches += 1
			}
		}
		if matches != 1 {
			return false
		}
	}
	// Every existing procedure must keep its body: a simultaneous body edit
	// could make the added procedure reachable, and a reachable added
	// procedure would be emitted into the previous layout (not byte-identical
	// to a full build).
	for i in 0 ..< old_n {
		j := i if i < k else i + 1
		if !fingerprints_equal(hash_proc_body(new_ast, j), state.body_hashes[i]) {
			return false
		}
	}
	// The file skeleton without the added procedure must be the session's:
	// every other declaration (and constant value) is unchanged.
	tmp_procs := make([]ast.Proc, old_n)
	defer delete(tmp_procs)
	copy(tmp_procs[:k], new_ast.procs[:k])
	copy(tmp_procs[k:], new_ast.procs[k + 1:])
	tmp_file := new_ast^
	tmp_file.procs = tmp_procs
	if !fingerprints_equal(incremental_fp_with_flattened_loads(hash_file_skeleton(&tmp_file, state.main_counts), state), state.skel_hash) {
		return false
	}
	// A #load in the added procedure would change the flattened load
	// fingerprint the caches above are keyed by. (The file pointer is the
	// long-lived request AST: the per-file load cache keeps it.)
	if _, has_load := proc_load_fp(new_ast, k); has_load {
		return false
	}
	if !incremental_plain_proc_guard(&new_ast.procs[k]) {
		return false
	}
	// Splice the procedure into the session's flattened AST (the main file's
	// procedures are its prefix) and shift the parallel per-procedure tables.
	old_procs := state.session.file.procs
	spliced := make([]ast.Proc, len(old_procs) + 1)
	copy(spliced[:k], old_procs[:k])
	spliced[k] = new_ast.procs[k]
	spliced[k].source_id = 1
	copy(spliced[k + 1:], old_procs[k:])
	state.session.file.procs = spliced
	old_map := state.session.proc_index_of_apd
	new_map := make([]int, len(old_map) + 1)
	copy(new_map[:k], old_map[:k])
	new_map[k] = -1
	copy(new_map[k + 1:], old_map[k:])
	state.session.proc_index_of_apd = new_map
	old_hashes := state.body_hashes
	new_hashes := make([]packages.Fingerprint, new_n)
	copy(new_hashes[:k], old_hashes[:k])
	new_hashes[k] = hash_proc_body(new_ast, k)
	copy(new_hashes[k + 1:], old_hashes[k:])
	state.body_hashes = new_hashes
	state.main_counts.procs = new_n
	// Dependency procedure ranges shift with the insertion.
	incremental_reindex_dep_ranges(state)
	if !sema.session_add_proc(&state.session, k, diags) {
		return false
	}
	state.skel_hash = incremental_fp_with_flattened_loads(hash_file_skeleton(new_ast, state.main_counts), state)
	state.skel_base_hash = incremental_fp_with_flattened_loads(hash_file_skeleton_base(new_ast, state.main_counts), state)
	// The added body may contain #load expressions (rejected above) or nested
	// declarations: the cached whole-program verdicts describe the old AST.
	state.load_gate_known = false
	state.flattened_load_known = false
	inc_debug_log("served added procedure %s at %d", new_ast.procs[k].name, k)
	return true
}

// dep_base_name is the last '$'-separated segment of a flattened name, the
// key sema's proc_base_index groups procedures by (call_base_name).
@(private)
dep_base_name :: proc(name: string) -> string {
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '$' {
			return name[i + 1:]
		}
	}
	return name
}

// incremental_plain_proc_guard reports whether a procedure is plain enough
// for the single-procedure session paths: top-level, non-generic, with no
// attribute or nested-declaration machinery whose registration lives in the
// full pipeline.
@(private)
incremental_plain_proc_guard :: proc(p: ^ast.Proc) -> bool {
	if p.parent_proc_name != "" || len(p.poly_names) > 0 || len(p.enclosing_poly_names) > 0 {
		return false
	}
	if p.is_foreign || p.is_stub || p.is_asm || p.naked || p.is_disabled || p.is_test || p.is_init || p.is_fini || p.is_export || p.is_builtin_wrapper {
		return false
	}
	if p.where_expr != nil || p.disabled_expr != nil || p.export_expr != nil || p.link_name_expr != nil || p.when_tag.cond != nil {
		return false
	}
	if p.c_conv || p.optional_ok || len(p.target_features) > 0 || p.deferred_kind != .None {
		return false
	}
	if p.futex.expr != nil || p.futex_parameter.expr != nil || p.synchronizes.expr != nil || p.synchronizes_shared.expr != nil {
		return false
	}
	return true
}

// incremental_try_removed_proc serves a main-file edit that removes exactly
// one plain procedure and changes nothing else, provided the removed
// procedure has no checked record (one added earlier and kept unchecked, or
// pruned by the session's load): the AST entry and its parallel mappings are
// dropped and the checked program is untouched, so emission replays every
// procedure and the binary is the previous one.
@(private)
incremental_try_removed_proc :: proc(state: ^Incremental_State, new_ast: ^ast.File) -> bool {
	if state.session.file == nil {
		return false
	}
	old_n := state.main_counts.procs
	new_n := len(new_ast.procs)
	if old_n < 1 || new_n != old_n - 1 {
		return false
	}
	counts := state.main_counts
	counts.procs = new_n
	if !counts_equal(new_ast, counts) {
		return false
	}
	old_sk := make([]packages.Fingerprint, old_n)
	defer delete(old_sk)
	new_sk := make([]packages.Fingerprint, new_n)
	defer delete(new_sk)
	for i in 0 ..< old_n {
		old_sk[i] = proc_skel_fp(state.session.file.procs[i])
	}
	for i in 0 ..< new_n {
		new_sk[i] = proc_skel_fp(new_ast.procs[i])
	}
	k := -1
	for j in 0 ..< old_n {
		matches := 0
		for i in 0 ..< new_n {
			if fingerprints_equal(new_sk[i], old_sk[j]) {
				matches += 1
			}
		}
		if matches == 0 {
			if k >= 0 {
				return false
			}
			k = j
		} else if matches > 1 {
			return false
		}
	}
	if k < 0 {
		return false
	}
	for i in 0 ..< new_n {
		matches := 0
		for j in 0 ..< old_n {
			if fingerprints_equal(new_sk[i], old_sk[j]) {
				matches += 1
			}
		}
		if matches != 1 {
			return false
		}
	}
	for j in 0 ..< old_n {
		if j == k {
			continue
		}
		i := j if j < k else j - 1
		if !fingerprints_equal(hash_proc_body(new_ast, i), state.body_hashes[j]) {
			return false
		}
	}
	removed := state.session.file.procs[k]
	if !incremental_plain_proc_guard(&removed) {
		return false
	}
	// Only a procedure the session never checked can be dropped: a checked
	// record in the program cannot be removed without renumbering it.
	if state.session.proc_index_of_apd[k] >= 0 {
		return false
	}
	// Its name must not belong to another checked procedure or group.
	for &p in state.session.program.procs {
		if p.name == removed.name {
			return false
		}
	}
	for &gd in state.session.file.proc_groups {
		for m in gd.members {
			if m == removed.name || dep_base_name(m) == dep_base_name(removed.name) {
				return false
			}
		}
	}
	for &g in state.session.proc_groups {
		for m in g.members {
			if m >= 0 && m < len(state.session.program.procs) && state.session.program.procs[m].name == removed.name {
				return false
			}
		}
	}
	// The whole file skeleton, with the removed procedure put back, must be
	// the session's: every other declaration is unchanged.
	tmp_procs := make([]ast.Proc, old_n)
	defer delete(tmp_procs)
	copy(tmp_procs[:k], new_ast.procs[:k])
	tmp_procs[k] = removed
	copy(tmp_procs[k + 1:], new_ast.procs[k:])
	tmp_file := new_ast^
	tmp_file.procs = tmp_procs
	if !fingerprints_equal(incremental_fp_with_flattened_loads(hash_file_skeleton(&tmp_file, state.main_counts), state), state.skel_hash) {
		return false
	}
	if _, has_load := proc_load_fp(state.session.file, k); has_load {
		return false
	}
	old_procs := state.session.file.procs
	spliced := make([]ast.Proc, len(old_procs) - 1)
	copy(spliced[:k], old_procs[:k])
	copy(spliced[k:], old_procs[k + 1:])
	state.session.file.procs = spliced
	old_map := state.session.proc_index_of_apd
	new_map := make([]int, len(old_map) - 1)
	copy(new_map[:k], old_map[:k])
	copy(new_map[k:], old_map[k + 1:])
	state.session.proc_index_of_apd = new_map
	old_hashes := state.body_hashes
	new_hashes := make([]packages.Fingerprint, new_n)
	copy(new_hashes[:k], old_hashes[:k])
	copy(new_hashes[k:], old_hashes[k + 1:])
	state.body_hashes = new_hashes
	state.main_counts.procs = new_n
	incremental_reindex_dep_ranges(state)
	state.skel_hash = incremental_fp_with_flattened_loads(hash_file_skeleton(new_ast, state.main_counts), state)
	state.skel_base_hash = incremental_fp_with_flattened_loads(hash_file_skeleton_base(new_ast, state.main_counts), state)
	state.load_gate_known = false
	state.flattened_load_known = false
	inc_debug_log("served removed procedure %s at %d", removed.name, k)
	return true
}

// incremental_try_added_const serves a main-file edit that adds exactly one
// top-level constant and changes nothing else: the existing constants keep
// their declarations, the new one is spliced into the session's flattened AST
// and constant environment at its source position, and the ordinary body-edit
// path continues - a body edited in the same request may use it. No checked
// program entry is created by the splice itself, so an unused added constant
// is a pure emission replay. Anything else returns false and the caller falls
// back to a full check.
@(private)
incremental_try_added_const :: proc(state: ^Incremental_State, new_ast: ^ast.File) -> bool {
	if state.session.file == nil {
		return false
	}
	old_n := state.main_counts.consts
	new_n := len(new_ast.consts)
	if old_n < 0 || new_n != old_n + 1 {
		return false
	}
	counts := state.main_counts
	counts.consts = new_n
	if !counts_equal(new_ast, counts) {
		return false
	}
	// Align old and new constants by declaration fingerprint: exactly one new
	// declaration may be unmatched and every old one must match exactly once.
	old_sk := make([]packages.Fingerprint, old_n)
	defer delete(old_sk)
	new_sk := make([]packages.Fingerprint, new_n)
	defer delete(new_sk)
	for i in 0 ..< old_n {
		old_sk[i] = hash_const_decl(state.session.file.consts[i])
	}
	for i in 0 ..< new_n {
		new_sk[i] = hash_const_decl(new_ast.consts[i])
	}
	k := -1
	for i in 0 ..< new_n {
		matches := 0
		for j in 0 ..< old_n {
			if fingerprints_equal(new_sk[i], old_sk[j]) {
				matches += 1
			}
		}
		if matches == 0 {
			if k >= 0 {
				return false
			}
			k = i
		} else if matches > 1 {
			return false
		}
	}
	if k < 0 {
		return false
	}
	for j in 0 ..< old_n {
		matches := 0
		for i in 0 ..< new_n {
			if fingerprints_equal(new_sk[i], old_sk[j]) {
				matches += 1
			}
		}
		if matches != 1 {
			return false
		}
	}
	added := &new_ast.consts[k]
	// A `when`-guarded constant selects declarations at load time, a poly
	// nested one belongs to a generic body, and a #load in its expression
	// changes the flattened load fingerprint the caches are keyed by.
	if added.when_cond != nil || added.is_poly_nested {
		return false
	}
	if const_decl_has_load(state.session.file, added^) {
		return false
	}
	// The file skeleton without the added constant must be the session's:
	// every other declaration (and constant value) is unchanged.
	tmp_consts := make([]ast.Const_Decl, old_n)
	defer delete(tmp_consts)
	copy(tmp_consts[:k], new_ast.consts[:k])
	copy(tmp_consts[k:], new_ast.consts[k + 1:])
	tmp_file := new_ast^
	tmp_file.consts = tmp_consts
	if !fingerprints_equal(incremental_fp_with_flattened_loads(hash_file_skeleton(&tmp_file, state.main_counts), state), state.skel_hash) {
		return false
	}
	if !sema.session_add_const(&state.session, k, added^) {
		inc_debug_log("added const: %s does not check in the session", added.name)
		return false
	}
	state.main_counts.consts = new_n
	state.skel_hash = incremental_fp_with_flattened_loads(hash_file_skeleton(new_ast, state.main_counts), state)
	state.skel_base_hash = incremental_fp_with_flattened_loads(hash_file_skeleton_base(new_ast, state.main_counts), state)
	state.load_gate_known = false
	state.flattened_load_known = false
	inc_debug_log("served added constant %s at %d", added.name, k)
	return true
}

// const_decl_has_load reports whether a constant declaration carries a #load
// (directly or through a constant its path names): its target's content is
// invisible to the skeleton hashes, and the flattened load fingerprint cached
// by the session would go stale.
@(private)
const_decl_has_load :: proc(f: ^ast.File, c: ast.Const_Decl) -> bool {
	sink: load_sink
	defer delete(sink.paths)
	defer delete(sink.dirs)
	collect_load_expr(c.expr, f, &sink)
	collect_load_texpr(c.type_expr, f, &sink)
	return len(sink.paths) > 0 || len(sink.dirs) > 0 || sink.unres
}

// ---- signature changes ----
//
// A signature edit keeps every declaration count and changes exactly one
// procedure's declaration skeleton. Resuming it requires the changed
// procedure's checked record to be rebuilt exactly like a declaration pass and
// every procedure whose checked tree can depend on it to be re-checked:
// callers bake the callee's parameter and return types into their trees. The
// set is the transitive mention closure over the entry package's source files
// (a mention of a procedure's name pulls the mentioning procedure in, and
// through it its own name again), which over-approximates the callers instead
// of trying to prove exactly which references are calls. Everything else - a
// mention outside a procedure body, a generic procedure in the closure, an
// unchecked one - falls back to the full check.

// SIGNATURE_CLOSURE_CAP bounds the transitive caller closure a signature
// resume may re-check: beyond it a full check is the better deal.
SIGNATURE_CLOSURE_CAP :: 64

// Sig_Mention_File is one entry-package source file the caller scan reads: its
// current text, its procedures in flattened order and the flattened index of
// the first one.
@(private)
Sig_Mention_File :: struct {
	text:  string,
	procs: []ast.Proc,
	base:  int,
}

// sig_proc_body_start is the first position of a procedure's body (its
// signature ends there). A procedure without a body has no body span.
@(private)
sig_proc_body_start :: proc(p: ^ast.Proc) -> int {
	if len(p.body) > 0 {
		return p.body[0].pos
	}
	return p.end_pos
}

@(private)
sig_expr_fp :: proc(e: ^ast.Expr) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	hash_expr_opt(&fp, e)
	return fp
}

// sig_defaults_changed reports whether a parameter or return default argument
// was added, removed or edited. A default expression is checked in the
// callee's context and its calls are part of the program's reachability, so a
// changed one is not a pure signature edit.
@(private)
sig_defaults_changed :: proc(old: ^ast.Proc, new: ^ast.Proc) -> bool {
	for prm in new.params {
		if prm.default_expr == nil {
			continue
		}
		found := false
		for oprm in old.params {
			if oprm.name != prm.name {
				continue
			}
			if oprm.default_expr == nil || !fingerprints_equal(sig_expr_fp(oprm.default_expr), sig_expr_fp(prm.default_expr)) {
				return true
			}
			found = true
			break
		}
		if !found {
			return true
		}
	}
	for oprm in old.params {
		if oprm.default_expr == nil {
			continue
		}
		found := false
		for prm in new.params {
			if prm.name == oprm.name {
				if prm.default_expr == nil {
					return true
				}
				found = true
				break
			}
		}
		if !found {
			return true
		}
	}
	for prm in new.returns {
		if prm.default_expr == nil {
			continue
		}
		found := false
		for oprm in old.returns {
			if oprm.name != prm.name {
				continue
			}
			if oprm.default_expr == nil || !fingerprints_equal(sig_expr_fp(oprm.default_expr), sig_expr_fp(prm.default_expr)) {
				return true
			}
			found = true
			break
		}
		if !found {
			return true
		}
	}
	for oprm in old.returns {
		if oprm.default_expr == nil {
			continue
		}
		found := false
		for prm in new.returns {
			if prm.name == oprm.name {
				if prm.default_expr == nil {
					return true
				}
				found = true
				break
			}
		}
		if !found {
			return true
		}
	}
	return false
}

// incremental_signature_name_unique reports whether `name` names exactly one
// checked procedure (`pi`) and that procedure belongs to no procedure group.
// A grouped procedure's calls resolve through group tables a single-record
// rebuild does not update.
@(private)
incremental_signature_name_unique :: proc(state: ^Incremental_State, pi: int, name: string) -> bool {
	for &g in state.session.proc_groups {
		if g.name == name {
			return false
		}
		for m in g.members {
			if m == pi {
				return false
			}
			if m >= 0 && m < len(state.session.program.procs) && state.session.program.procs[m].name == name {
				return false
			}
		}
	}
	for &g in state.session.file.proc_groups {
		if g.name == name {
			return false
		}
		for m in g.members {
			if m == name {
				return false
			}
		}
	}
	count := 0
	for &p in state.session.program.procs {
		if p.name == name {
			count += 1
		}
	}
	return count == 1
}

// incremental_signature_closure returns the flattened-AST indices whose
// checked trees may depend on procedure `k`: `k` itself and, transitively,
// every entry-package procedure whose body mentions the name of a procedure
// already in the set. It refuses when a mention is outside a procedure body
// (a constant, global, type, import or signature reference would keep its old
// checked state), when the file cannot be lexed, or when the closure grows
// past SIGNATURE_CLOSURE_CAP.
@(private)
incremental_signature_closure :: proc(state: ^Incremental_State, new_ast: ^ast.File, k: int, text: string, edited: []int) -> (closure: []int, ok: bool) {
	files: [dynamic]Sig_Mention_File
	defer delete(files)
	append(&files, Sig_Mention_File{text = text, procs = new_ast.procs, base = 0})
	for j in 0 ..< state.entry_dep_count {
		if j >= len(state.dep_files) {
			return nil, false
		}
		d := &state.dep_files[j]
		if d.proc_count == 0 {
			continue
		}
		if d.text == "" || d.proc_start < 0 || d.proc_start + d.proc_count > len(state.session.file.procs) {
			return nil, false
		}
		append(&files, Sig_Mention_File{text = d.text, procs = state.session.file.procs[d.proc_start:d.proc_start + d.proc_count], base = d.proc_start})
	}
	tokens: [dynamic][]lexer2.Token
	defer {
		for ts in tokens {
			delete(ts)
		}
		delete(tokens)
	}
	name_positions: [dynamic][]int
	defer {
		for ns in name_positions {
			delete(ns)
		}
		delete(name_positions)
	}
	for &f in files {
		if f.text == "" {
			return nil, false
		}
		file_src: src.File
		src.file_init(&file_src, "", f.text)
		dl: diag.List
		ts := lexer2.lex_all(&file_src, &dl)
		bad := len(dl.items) > 0
		diag.destroy(&dl)
		if bad {
			delete(ts)
			return nil, false
		}
		append(&tokens, ts)
		// A declaration's own name token is not a mention; neither is the
		// package clause's name (a procedure named like its package).
		ns := make([dynamic]int, 0, len(f.procs) + 1)
		for &p in f.procs {
			append(&ns, p.name_pos)
		}
		for t, ti in ts {
			if t.kind == .Token_package {
				if ti + 1 < len(ts) && ts[ti + 1].kind == .Token_Ident {
					append(&ns, int(ts[ti + 1].pos))
				}
				break
			}
		}
		slice.sort(ns[:])
		append(&name_positions, ns[:])
	}
	seen := make(map[int]bool)
	defer delete(seen)
	seen_name := make(map[string]bool)
	defer delete(seen_name)
	queue: [dynamic]string
	defer delete(queue)
	stack: [dynamic]int
	defer delete(stack)
	closure_dyn: [dynamic]int
	append(&closure_dyn, k)
	seen[k] = true
	append(&queue, state.session.file.procs[k].name)
	seen_name[state.session.file.procs[k].name] = true
	for qi := 0; qi < len(queue); qi += 1 {
		name := queue[qi]
		for &f, fi in files {
			resize(&stack, 0)
			next_proc := 0
			for t in tokens[fi] {
				if t.kind != .Token_Ident || t.text != name {
					continue
				}
				pos := int(t.pos)
				lo, hi := 0, len(name_positions[fi])
				is_decl_name := false
				for lo < hi {
					mid := (lo + hi) / 2
					if name_positions[fi][mid] == pos {
						is_decl_name = true
						break
					} else if name_positions[fi][mid] < pos {
						lo = mid + 1
					} else {
						hi = mid
					}
				}
				if is_decl_name {
					continue
				}
				for len(stack) > 0 && f.procs[stack[len(stack) - 1]].end_pos <= pos {
					resize(&stack, len(stack) - 1)
				}
				for next_proc < len(f.procs) && f.procs[next_proc].pos <= pos {
					if f.procs[next_proc].end_pos > pos {
						append(&stack, next_proc)
					}
					next_proc += 1
				}
				if len(stack) == 0 {
					// Outside every procedure: a declaration-level reference.
					return nil, false
				}
				for si in stack {
					p := &f.procs[si]
					if pos < sig_proc_body_start(p) {
						// A signature reference keeps its checked state.
						return nil, false
					}
					ai := f.base + si
					if seen[ai] {
						continue
					}
					seen[ai] = true
					append(&closure_dyn, ai)
					if len(closure_dyn) > SIGNATURE_CLOSURE_CAP {
						return nil, false
					}
					if !seen_name[p.name] {
						seen_name[p.name] = true
						append(&queue, p.name)
					}
				}
			}
		}
	}
	// A body edited by the same request must be inside the re-check set: its
	// checked tree is being replaced, and only a re-checked procedure may be
	// re-emitted.
	for ai in edited {
		if !seen[ai] {
			return nil, false
		}
	}
	return closure_dyn[:], true
}


// incremental_try_signature_change serves a main-file edit that changes
// exactly one procedure's signature and no other declaration (constant values
// included); bodies may change only for procedures inside the re-check set.
// The changed procedure's checked record is rebuilt in place from its new
// declaration, then it and its transitive mention closure are re-checked. The
// request falls back whenever the program shape would change (new types,
// templates, instantiations, globals or groups), the closure is too large, or
// a member cannot be re-checked in place.
@(private)
incremental_try_signature_change :: proc(state: ^Incremental_State, new_ast: ^ast.File, diags: ^diag.List, text: string, new_skel: packages.Fingerprint, edited: []int) -> (changed: []int, ok: bool) {
	if state == nil || state.session.file == nil || new_ast == nil || text == "" {
		return nil, false
	}
	if state.test_mode {
		return nil, false
	}
	old_n := state.main_counts.procs
	if old_n < 1 || len(new_ast.procs) != old_n {
		return nil, false
	}
	k := -1
	for i in 0 ..< old_n {
		op := &state.session.file.procs[i]
		np := &new_ast.procs[i]
		if op.name != np.name {
			return nil, false
		}
		if !fingerprints_equal(proc_skel_fp(op^), proc_skel_fp(np^)) {
			if k >= 0 {
				return nil, false
			}
			k = i
		}
	}
	if k < 0 {
		return nil, false
	}
	// Everything but the changed declaration must be the session's: put the
	// session's procedure back and compare the whole skeleton.
	tmp_procs := make([]ast.Proc, old_n)
	defer delete(tmp_procs)
	copy(tmp_procs, new_ast.procs)
	tmp_procs[k] = state.session.file.procs[k]
	tmp_file := new_ast^
	tmp_file.procs = tmp_procs
	tmp_matches := fingerprints_equal(incremental_fp_with_flattened_loads(hash_file_skeleton(&tmp_file, state.main_counts), state), state.skel_hash)
	// The view is a stack copy: drop the per-file #load cache keyed by it.
	free_loads_cache()
	if !tmp_matches {
		return nil, false
	}
	old_p := &state.session.file.procs[k]
	new_p := &new_ast.procs[k]
	if !incremental_plain_proc_guard(old_p) || !incremental_plain_proc_guard(new_p) {
		return nil, false
	}
	if old_p.name == "main" || old_p.name == "context" || old_p.name == "_" {
		return nil, false
	}
	if _, has := proc_load_fp(new_ast, k); has {
		return nil, false
	}
	if _, has := proc_load_fp(state.session.file, k); has {
		return nil, false
	}
	if sig_defaults_changed(old_p, new_p) {
		return nil, false
	}
	if !incremental_signature_name_unique(state, state.session.proc_index_of_apd[k], old_p.name) {
		return nil, false
	}
	closure, closure_ok := incremental_signature_closure(state, new_ast, k, text, edited)
	if !closure_ok {
		return nil, false
	}
	if state.session.proc_index_of_apd[k] < 0 {
		// An uncharted procedure (added earlier and kept unchecked) has no
		// checked record to rebuild in place; a later body edit checks it
		// afresh, a signature edit falls back.
		return nil, false
	}
	for ai in closure {
		if ai != k && !incremental_plain_proc_guard(&state.session.file.procs[ai]) {
			return nil, false
		}
		if ai >= len(state.session.proc_index_of_apd) || state.session.proc_index_of_apd[ai] < 0 {
			return nil, false
		}
	}
	// Guards: a re-check that appends entries could not be replayed
	// byte-faithfully (a fresh check would not have the stale ones).
	guard_proc_count := len(state.session.program.procs)
	guard_type_count := len(state.session.program.types.infos)
	guard_global_count := len(state.session.program.globals)
	guard_template_count := len(state.session.templates)
	guard_inst_count := len(state.session.instantiations)
	guard_group_count := len(state.session.proc_groups)
	// The session AST entry is the declaration the record is rebuilt from (and
	// the body the re-check reads); the request AST lives in the daemon's
	// persistent arena.
	state.session.file.procs[k] = new_ast.procs[k]
	state.session.file.procs[k].source_id = 1
	if !sema.session_change_proc_signature(&state.session, k, diags) {
		return nil, false
	}
	if !sema.recheck_session_procs(&state.session, closure, diags) {
		return nil, false
	}
	if len(state.session.program.procs) != guard_proc_count ||
	   len(state.session.program.types.infos) != guard_type_count ||
	   len(state.session.program.globals) != guard_global_count ||
	   len(state.session.templates) != guard_template_count ||
	   len(state.session.instantiations) != guard_inst_count ||
	   len(state.session.proc_groups) != guard_group_count {
		inc_debug_log("signature recheck grew the program (procs %d/%d types %d/%d globals %d/%d templates %d/%d insts %d/%d groups %d/%d)",
			len(state.session.program.procs), guard_proc_count,
			len(state.session.program.types.infos), guard_type_count,
			len(state.session.program.globals), guard_global_count,
			len(state.session.templates), guard_template_count,
			len(state.session.instantiations), guard_inst_count,
			len(state.session.proc_groups), guard_group_count)
		return nil, false
	}
	state.skel_hash = new_skel
	state.skel_base_hash = incremental_fp_with_flattened_loads(hash_file_skeleton_base(new_ast, state.main_counts), state)
	inc_debug_log("served signature change of %s: %d procedure(s) re-checked", old_p.name, len(closure))
	return closure, true
}

// effective_import_alias is the name an import introduces, exactly as the
// loader derives it: the explicit alias, or the last path segment.
@(private)
effective_import_alias :: proc(imp: ast.Import_Decl) -> string {
	if imp.alias != "" {
		return imp.alias
	}
	path := imp.path
	base_start := len(path)
	for base_start > 0 && path[base_start - 1] != '/' && path[base_start - 1] != ':' {
		base_start -= 1
	}
	return path[base_start:]
}

// import_path_matches_package reports whether the import path `imp_path`
// names the loaded package at `pkg_path`. Collections are not resolvable in
// the daemon, so the collection prefix is dropped and the remaining relative
// path must be a whole suffix of the resolved path; callers require a unique
// match. Relative imports are not modelled (the importing file's directory is
// known, but the loader's normalization is not worth duplicating).
@(private)
import_path_matches_package :: proc(imp_path, pkg_path: string) -> bool {
	if imp_path == "" || pkg_path == "" || imp_path[0] == '.' {
		return false
	}
	rel := imp_path
	for i in 0 ..< len(imp_path) {
		if imp_path[i] == ':' {
			rel = imp_path[i + 1:]
			break
		}
	}
	if rel == "" || pkg_path[len(pkg_path) - 1] == '/' {
		return false
	}
	if len(rel) >= len(pkg_path) {
		return false
	}
	return strings.has_suffix(pkg_path, rel) && pkg_path[len(pkg_path) - len(rel) - 1] == '/'
}

// import_target_package resolves an import path to its package index in the
// rewriting context, requiring the match to be unique.
@(private)
import_target_package :: proc(state: ^Incremental_State, path: string) -> (pkg: int, ok: bool) {
	if state == nil || len(state.rewriting.packages) == 0 {
		return -1, false
	}
	found := -1
	for rp, i in state.rewriting.packages {
		if !import_path_matches_package(path, rp.path) {
			continue
		}
		if found >= 0 {
			return -1, false
		}
		found = i
	}
	return found, found >= 0
}

// incremental_plan_added_import decides whether a main-file edit that adds
// exactly one import is absorbable by the live session: every other
// declaration count is unchanged, the existing import list is the new one
// with one entry removed, the imported package is already loaded (matched
// uniquely by its resolved path), and the alias is new to the file. The
// flattened AST is unchanged by such an edit (the package was merged once),
// so the checked program is unchanged; whether the alias is safe to introduce
// is decided after the rewrite (incremental_import_alias_confined).
@(private)
incremental_plan_added_import :: proc(state: ^Incremental_State, new_ast: ^ast.File) -> (plan: Added_Import, ok: bool) {
	if state == nil || state.session.file == nil || new_ast == nil {
		return {}, false
	}
	// The deprecated core: import error under -vet is a loader diagnostic and
	// the splice below never runs the loader: refuse the edit so the client
	// falls back to a full build, which reports it.
	if packages.vet_deprecated_active() {
		return {}, false
	}
	old_n := state.main_counts.imports
	new_n := len(new_ast.imports)
	if old_n < 0 || new_n != old_n + 1 {
		return {}, false
	}
	old_im := state.session.file.imports
	if len(old_im) < old_n {
		return {}, false
	}
	// The old list must be the new one with exactly one entry removed, in
	// order: an import edit that also reorders or changes others is refused.
	k := -1
	i := 0
	for j in 0 ..< new_n {
		if i < old_n && new_ast.imports[j].alias == old_im[i].alias && new_ast.imports[j].path == old_im[i].path {
			i += 1
			continue
		}
		if k >= 0 {
			return {}, false
		}
		k = j
	}
	if k < 0 || i != old_n {
		return {}, false
	}
	imp := new_ast.imports[k]
	alias := effective_import_alias(imp)
	if alias == "" || alias == "_" || alias == "." {
		return {}, false
	}
	for j in 0 ..< new_n {
		if j != k && effective_import_alias(new_ast.imports[j]) == alias {
			return {}, false
		}
	}
	pkg, found := import_target_package(state, imp.path)
	if !found {
		return {}, false
	}
	// The alias table is the exact one the rewrite resolves selectors with:
	// it may already hold this alias only if it is this same package.
	if len(state.rewriting.packages) == 0 {
		return {}, false
	}
	if existing, exists := state.rewriting.packages[0].aliases[alias]; exists && existing != pkg {
		return {}, false
	}
	return Added_Import{index = k, pkg = pkg, alias = alias}, true
}

// incremental_register_import_alias makes the planned import's alias resolve
// for the main file's rewrite. The daemon exits on any later rejection of the
// request, so a registration that is not followed by a served edit cannot leak
// into another request's rewrite.
@(private)
incremental_register_import_alias :: proc(state: ^Incremental_State, plan: Added_Import) {
	if state == nil || len(state.rewriting.packages) == 0 || plan.pkg < 0 || plan.pkg >= len(state.rewriting.packages) {
		return
	}
	rp := &state.rewriting.packages[0]
	if rp.aliases == nil {
		rp.aliases = make(map[string]int)
	}
	rp.aliases[plan.alias] = plan.pkg
	if len(rp.file_aliases) > 0 {
		if rp.file_aliases[0] == nil {
			rp.file_aliases[0] = make(map[string]int)
		}
		rp.file_aliases[0][plan.alias] = plan.pkg
	}
	if state.rewriting.aliases == nil {
		state.rewriting.aliases = make(map[string]int)
	}
	state.rewriting.aliases[plan.alias] = plan.pkg
}

// incremental_import_alias_confined reports whether `alias` appears as an
// identifier token in `text` only inside the one import declaration that
// starts at `import_pos` (its explicit alias ident; an implicit alias only
// occurs inside the path string) and inside top-level procedure bodies.
// Adding an import changes how every `alias.x` selector in the file resolves.
// A body is re-checked when its rewritten text changed, and an unchanged body
// rewrites to the same AST it was checked from, so its checked tree stays
// valid either way. A mention anywhere else - a constant, a global, a type, a
// signature, a default - would keep its old checked tree while a fresh build
// would resolve it against the new alias.
@(private)
incremental_import_alias_confined :: proc(text: string, procs: []ast.Proc, alias: string, import_pos: int) -> bool {
	if alias == "" || text == "" {
		return false
	}
	for &p in procs {
		// A nested procedure's body overlaps its enclosing one and is not
		// re-checked with it: refuse files that have any.
		if p.parent_proc_name != "" {
			return false
		}
	}
	file_src: src.File
	src.file_init(&file_src, "", text)
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lexer2.lex_all(&file_src, &diags)
	defer delete(tokens)
	if len(diags.items) > 0 {
		return false
	}
	// Body spans: from the body's opening brace (the last `{` before the first
	// statement; a signature never has one after it) to the procedure's end.
	braces: [dynamic]int
	defer delete(braces)
	for t in tokens {
		if t.kind == .Token_OpenBrace {
			append(&braces, int(t.pos))
		}
	}
	ranges: [dynamic][2]int
	defer delete(ranges)
	for &p in procs {
		if len(p.body) == 0 {
			continue
		}
		bpos := p.body[0].pos
		if bpos <= p.pos || p.end_pos <= bpos || p.end_pos > len(text) {
			return false
		}
		lo, hi := 0, len(braces)
		for lo < hi {
			mid := (lo + hi) / 2
			if braces[mid] < bpos {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo == 0 || braces[lo - 1] < p.pos {
			return false
		}
		append(&ranges, [2]int{braces[lo - 1], p.end_pos})
	}
	slice.sort_by(ranges[:], proc(a, b: [2]int) -> bool { return a[0] < b[0] })
	walk := Dep_Range_Walk{ranges = ranges[:]}
	for t in tokens {
		if t.kind != .Token_Ident || t.text != alias {
			continue
		}
		if int(t.pos) == import_pos {
			continue
		}
		if dep_range_walk_masked(&walk, int(t.pos), int(t.end)) {
			continue
		}
		return false
	}
	return true
}

// incremental_try_added_import splices the planned import into the session's
// flattened AST and updates the main-file counts and skeleton hashes, so the
// caller's body-edit path continues as for an ordinary edit. The checked
// program is untouched.
@(private)
incremental_try_added_import :: proc(state: ^Incremental_State, new_ast: ^ast.File, text: string) -> bool {
	if state == nil || state.session.file == nil || !state.added_import_planned {
		return false
	}
	plan := state.added_import
	if plan.index < 0 || plan.index >= len(new_ast.imports) {
		return false
	}
	counts := state.main_counts
	counts.imports += 1
	if !counts_equal(new_ast, counts) {
		inc_debug_log("added import: counts differ")
		return false
	}
	if !incremental_import_alias_confined(text, new_ast.procs, plan.alias, new_ast.imports[plan.index].pos) {
		inc_debug_log("added import: alias %s not confined", plan.alias)
		return false
	}
	old_im := state.session.file.imports
	spliced := make([]ast.Import_Decl, len(old_im) + 1)
	copy(spliced[:plan.index], old_im[:plan.index])
	spliced[plan.index] = new_ast.imports[plan.index]
	copy(spliced[plan.index + 1:], old_im[plan.index:])
	// The import must be the only change: a file view of the session's
	// declarations with the import spliced in must hash exactly like the new
	// parse. Refreshing the skeleton hashes from the new file below would
	// otherwise swallow a simultaneous signature, constant, global or type
	// edit and serve a pure replay of the old program. (The view is a stack
	// copy, so the per-file #load cache is dropped afterwards.)
	view := new_ast^
	view.procs = state.session.file.procs[:counts.procs]
	view.proc_groups = state.session.file.proc_groups[:counts.groups]
	view.consts = state.session.file.consts[:counts.consts]
	view.globals = state.session.file.globals[:counts.globals]
	view.structs = state.session.file.structs[:counts.structs]
	view.enums = state.session.file.enums[:counts.enums]
	view.distincts = state.session.file.distincts[:counts.distincts]
	view.proc_types = state.session.file.proc_types[:counts.proc_types]
	view.unions = state.session.file.unions[:counts.unions]
	view.bit_sets = state.session.file.bit_sets[:counts.bit_sets]
	view.simd_types = state.session.file.simd_types[:counts.simd_types]
	view.foreign_libs = state.session.file.foreign_libs[:counts.foreigns]
	view.imports = spliced
	view_matches := fingerprints_equal(hash_file_skeleton(&view, counts), hash_file_skeleton(new_ast, counts))
	free_loads_cache()
	if !view_matches {
		inc_debug_log("added import: other declarations changed")
		return false
	}
	state.session.file.imports = spliced
	state.main_counts.imports = counts.imports
	state.skel_hash = incremental_fp_with_flattened_loads(hash_file_skeleton(new_ast, state.main_counts), state)
	state.skel_base_hash = incremental_fp_with_flattened_loads(hash_file_skeleton_base(new_ast, state.main_counts), state)
	state.added_import_planned = false
	inc_debug_log("served added import %s at %d (package %d)", plan.alias, plan.index, plan.pkg)
	return true
}

// incremental_reindex_dep_ranges recomputes each dependency file's procedure
// range in the flattened AST (source ids group procedures in merge order, the
// main file is id 1) after a main-file procedure was inserted.
@(private)
incremental_reindex_dep_ranges :: proc(state: ^Incremental_State) {
	if len(state.dep_files) == 0 {
		return
	}
	for &d in state.dep_files {
		d.proc_start = -1
		d.proc_count = 0
	}
	sid_dep := make([dynamic]int, 0, len(state.dep_files))
	defer delete(sid_dep)
	for &d, di in state.dep_files {
		if d.included {
			append(&sid_dep, di)
		}
	}
	prev_sid := u32(0)
	for &p, ai in state.session.file.procs {
		sid := p.source_id
		if sid == 0 || sid == 1 {
			continue
		}
		if sid < prev_sid || int(sid) - 2 >= len(sid_dep) {
			inc_debug_log("dep reindex: unexpected source id %d at proc %d", sid, ai)
			return
		}
		prev_sid = sid
		d := &state.dep_files[sid_dep[int(sid) - 2]]
		if d.proc_start < 0 {
			d.proc_start = ai
		}
		d.proc_count += 1
	}
}

// same_line_layout reports whether two versions of one source file have the
// same line structure (the same newline offsets). Checked data resolved
// against one layout - Caller_Location line/column values (assert, panic,
// #caller_location, default arguments) and #branch_location's line table -
// is only valid for a text with that layout: an edit that moves lines makes
// every retained procedure embedding positions stale unless it is re-checked.
@(private)
same_line_layout :: proc(a, b: string) -> bool {
	ia, ib := 0, 0
	for {
		na := -1
		for i := ia; i < len(a); i += 1 {
			if a[i] == '\n' {
				na = i
				break
			}
		}
		nb := -1
		for i := ib; i < len(b); i += 1 {
			if b[i] == '\n' {
				nb = i
				break
			}
		}
		if na != nb {
			return false
		}
		if na < 0 {
			return true
		}
		ia, ib = na + 1, nb + 1
	}
}

// session_position_proc reports whether the checked procedure at index pi
// embeds source positions in emitted data: a Caller_Location expression
// (line and column stored at check time) or #branch_location (the file line
// table stored on the procedure).
@(private)
session_position_proc :: proc(s: ^sema.Session, pi: int) -> bool {
	if s == nil || pi < 0 || pi >= len(s.program.procs) {
		return false
	}
	p := &s.program.procs[pi]
	if len(p.branch_line_starts) > 0 {
		return true
	}
	for e in p.exprs {
		if e != nil && e.kind == .Caller_Location {
			return true
		}
	}
	return false
}

// main_file_has_position_procs reports whether any checked main-file
// procedure embeds source positions (see session_position_proc).
@(private)
main_file_has_position_procs :: proc(state: ^Incremental_State) -> bool {
	if state == nil || state.session.proc_index_of_apd == nil {
		return false
	}
	for i in 0 ..< state.main_counts.procs {
		if i >= len(state.session.proc_index_of_apd) {
			break
		}
		if session_position_proc(&state.session, state.session.proc_index_of_apd[i]) {
			return true
		}
	}
	return false
}

// incremental_apply_body_edits re-checks the procedures of `new_ast` whose
// bodies differ from the session's, applying plain body edits and, when the
// skeleton except constant values changed, constant edits. The session's AST
// bodies are updated in place. refresh_position_procs forces a re-check of
// every main-file procedure embedding source positions even when the text
// layout did not visibly change (a restored session cannot prove its stored
// line data matches the current text). Returns false when the edit cannot be
// replayed and the caller must rebuild.
incremental_apply_body_edits :: proc(state: ^Incremental_State, new_ast: ^ast.File, diags: ^diag.List, text: string = "", refresh_position_procs: bool = false) -> (changed: []int, ok: bool) {
	if state == nil || new_ast == nil || state.session.file == nil {
		if session_persist_debug() { fmt.eprintfln("incremental edit: missing state (state %v, ast %v, file %v)", state != nil, new_ast != nil, state != nil && state.session.file != nil) }
		return nil, false
	}
	const_added := false
	layout_changed := refresh_position_procs || (text != "" && !same_line_layout(state.main_text, text))
	if !counts_equal(new_ast, state.main_counts) {
		// The added/removed procedure paths splice declarations without
		// re-checking the procedures after them: their stored positions would
		// stay resolved against the old line layout. Refuse to serve instead
		// of emitting stale locations.
		if layout_changed && main_file_has_position_procs(state) {
			if session_persist_debug() { fmt.eprintln("incremental edit: line layout changed with position-bearing procedures") }
			return nil, false
		}
		if incremental_try_added_proc(state, new_ast, diags) {
			return []int{}, true
		}
		if incremental_try_removed_proc(state, new_ast) {
			return []int{}, true
		}
		// A constant addition is spliced before the body loop below: a body
		// edit of the same request may use the new constant.
		const_added = incremental_try_added_const(state, new_ast)
		if !const_added {
			// An import addition is spliced after the body hashes below: the
			// alias may only be mentioned in bodies that get re-checked.
			if !state.added_import_planned {
				if session_persist_debug() {
					fmt.eprintfln("incremental edit: counts differ procs %d/%d groups %d/%d consts %d/%d globals %d/%d structs %d/%d enums %d/%d imports %d/%d", len(new_ast.procs), state.main_counts.procs, len(new_ast.proc_groups), state.main_counts.groups, len(new_ast.consts), state.main_counts.consts, len(new_ast.globals), state.main_counts.globals, len(new_ast.structs), state.main_counts.structs, len(new_ast.enums), state.main_counts.enums, len(new_ast.imports), state.main_counts.imports)
				}
				return nil, false
			}
		}
	}
	new_hashes := make([]packages.Fingerprint, state.main_counts.procs)
	changed_dyn := make([dynamic]int, 0, 4)
	for i in 0 ..< state.main_counts.procs {
		nh := hash_proc_body(new_ast, i)
		new_hashes[i] = nh
		if !fingerprints_equal(nh, state.body_hashes[i]) {
			append(&changed_dyn, i)
			base := &state.session.file.procs[i]
			np := &new_ast.procs[i]
			base.body = np.body
			base.pos = np.pos
			base.name_pos = np.name_pos
			base.end_pos = np.end_pos
		}
	}
	state.body_hashes = new_hashes
	inc_mem_log("hashed", state)
	if state.added_import_planned {
		// An added import shifts every line after it and nothing is re-checked
		// on that path (it is a pure emission replay).
		if layout_changed && main_file_has_position_procs(state) {
			return nil, false
		}
		if !incremental_try_added_import(state, new_ast, text) {
			return nil, false
		}
	}
	new_skel := incremental_fp_with_flattened_loads(hash_file_skeleton(new_ast, state.main_counts), state)
	const_path := false
	if !fingerprints_equal(new_skel, state.skel_hash) {
		// Not a plain body edit. If the skeleton except constant values is
		// unchanged, the edit only touched constant declarations; replaying it
		// requires rebuilding every cached value derived from them.
		new_base := incremental_fp_with_flattened_loads(hash_file_skeleton_base(new_ast, state.main_counts), state)
		if !fingerprints_equal(new_base, state.skel_base_hash) {
			// A signature edit changes exactly one procedure declaration:
			// rebuild its checked record and re-check it with its transitive
			// callers when the closure is small and every doubt resolves. The
			// closure is not the position refresh set, so a line-moving edit
			// with position-bearing procedures elsewhere is refused instead.
			if layout_changed && main_file_has_position_procs(state) {
				if session_persist_debug() { fmt.eprintln("incremental edit: signature change with position-bearing procedures") }
				return nil, false
			}
			if sig_changed, sig_ok := incremental_try_signature_change(state, new_ast, diags, text, new_skel, changed_dyn[:]); sig_ok {
				return sig_changed, true
			}
			if session_persist_debug() { fmt.eprintln("incremental edit: skeleton base differs") }
			return nil, false
		}
		affected, dep_recheck, const_ok := plan_const_edits(state, new_ast)
		if !const_ok {
			if session_persist_debug() { fmt.eprintln("incremental edit: const plan failed") }
			return nil, false
		}
		if !sema.apply_session_const_edits(&state.session, new_ast.consts[:state.main_counts.consts], affected[:]) {
			if session_persist_debug() { fmt.eprintln("incremental edit: const apply failed") }
			return nil, false
		}
		state.skel_hash = new_skel
		const_path = true
		// Re-check every ordinary procedure, plus the generic templates that
		// mention an affected constant (recheck_session_procs rejects those).
		recheck_set := make([]bool, state.main_counts.procs)
		for i in changed_dyn {
			recheck_set[i] = true
		}
		for i in dep_recheck {
			recheck_set[i] = true
		}
		resize(&changed_dyn, 0)
		for i in 0 ..< state.main_counts.procs {
			if recheck_set[i] {
				append(&changed_dyn, i)
			}
		}
	}
	if !const_path {
		// A procedure with no checked record (one added earlier and kept
		// unchecked, or pruned by the session's load) cannot be rechecked in
		// place; when its declaration can be checked afresh, do that instead
		// of discarding the session.
		kept := 0
		for i in changed_dyn {
			if state.session.proc_index_of_apd[i] < 0 {
				if !sema.session_add_proc(&state.session, i, diags) {
					if session_persist_debug() { fmt.eprintfln("incremental edit: unchecked procedure %d cannot be checked", i) }
					return nil, false
				}
			} else {
				changed_dyn[kept] = i
				kept += 1
			}
		}
		resize(&changed_dyn, kept)
	}
	if !const_path && layout_changed {
		// Line numbers moved: every retained main-file procedure that embeds
		// source positions must be re-checked against the fresh parse, whose
		// nodes are spliced in exactly like a body edit's. The constant path
		// already re-checks every ordinary procedure.
		for i in 0 ..< state.main_counts.procs {
			if i >= len(state.session.proc_index_of_apd) {
				break
			}
			if !session_position_proc(&state.session, state.session.proc_index_of_apd[i]) {
				continue
			}
			already := false
			for c in changed_dyn {
				if c == i {
					already = true
					break
				}
			}
			if already {
				continue
			}
			base := &state.session.file.procs[i]
			np := &new_ast.procs[i]
			base.body = np.body
			base.pos = np.pos
			base.name_pos = np.name_pos
			base.end_pos = np.end_pos
			append(&changed_dyn, i)
		}
	}
	if !sema.recheck_session_procs(&state.session, changed_dyn[:], diags) {
		if session_persist_debug() { fmt.eprintln("incremental edit: recheck failed") }
		return nil, false
	}
	inc_mem_log("rechecked", state)
	if const_path {
		// Re-checking may have appended types/procedures that a fresh check of
		// the edited source would never have created. Replaying then could not
		// reproduce a full build byte for byte, so rebuild instead.
		if len(state.session.program.procs) != state.guard_proc_count ||
		   len(state.session.program.types.infos) != state.guard_type_count ||
		   len(state.session.program.globals) != state.guard_global_count {
			if session_persist_debug() { fmt.eprintfln("incremental edit: const guard (procs %d/%d types %d/%d globals %d/%d)", len(state.session.program.procs), state.guard_proc_count, len(state.session.program.types.infos), state.guard_type_count, len(state.session.program.globals), state.guard_global_count) }
			return nil, false
		}
	}
	if const_added {
		// The re-check of bodies that use the added constant may have
		// appended entries a fresh check would not have created (a new type,
		// specialization, global or group). Replaying then could not
		// reproduce a full build byte for byte, so rebuild instead.
		if len(state.session.program.procs) != state.guard_proc_count ||
		   len(state.session.program.types.infos) != state.guard_type_count ||
		   len(state.session.program.globals) != state.guard_global_count ||
		   len(state.session.templates) != state.guard_template_count ||
		   len(state.session.instantiations) != state.guard_inst_count ||
		   len(state.session.proc_groups) != state.guard_group_count {
			if session_persist_debug() { fmt.eprintfln("incremental edit: added-const guard (procs %d/%d types %d/%d globals %d/%d templates %d/%d insts %d/%d groups %d/%d)", len(state.session.program.procs), state.guard_proc_count, len(state.session.program.types.infos), state.guard_type_count, len(state.session.program.globals), state.guard_global_count, len(state.session.templates), state.guard_template_count, len(state.session.instantiations), state.guard_inst_count, len(state.session.proc_groups), state.guard_group_count) }
			return nil, false
		}
	}
	return changed_dyn[:], true
}

// ---- dependency edits ----
//
// The daemon keeps the checker session of the whole program live, but its
// dependency check is stat-based: any imported-file change used to make it
// reply "fallback" and exit, so the client did a full check. The path below
// serves the common case instead: an imported source file whose declarations
// are unchanged and whose edit only touched procedure bodies. The file is
// re-parsed and re-rewritten with the retained package tables, its bodies are
// spliced into the session AST, only procedures whose checked content changed
// are re-checked through the existing per-proc edit path, and emission replays
// the rest. Anything else - a declaration, constant, type, file-set or dir
// change, a generic procedure, a test-mode program, an unresolvable #load -
// still falls back to the full check.

// Dep_Range_Walk walks sorted, possibly nested [lo, hi) ranges alongside a
// token stream (tokens are visited in source order).
@(private)
Dep_Range_Walk :: struct {
	ranges: [][2]int,
	next:   int,
}

@(private)
dep_range_walk_masked :: proc(w: ^Dep_Range_Walk, pos, end: int) -> bool {
	for w.next < len(w.ranges) && w.ranges[w.next][1] <= pos {
		w.next += 1
	}
	if w.next < len(w.ranges) {
		r := w.ranges[w.next]
		return pos < r[1] && end > r[0]
	}
	return false
}

// incremental_collect_body_ranges appends the source ranges procedure bodies
// occupy. They are what a dependency edit may change; everything else in the
// file must stay token-identical. false means a position is unusable and the
// caller must fall back rather than mask too much or too little.
@(private)
incremental_collect_body_ranges :: proc(text_len: int, procs: []ast.Proc, ranges: ^[dynamic][2]int) -> bool {
	for &p in procs {
		if len(p.body) == 0 {
			continue
		}
		bpos := p.body[0].pos
		if bpos <= p.pos || bpos >= p.end_pos || p.end_pos > text_len {
			inc_debug_log("body range unusable for %s: pos %d body %d end %d len %d", p.name, p.pos, bpos, p.end_pos, text_len)
			return false
		}
		append(ranges, [2]int{bpos, p.end_pos})
	}
	slice.sort_by(ranges[:], proc(a, b: [2]int) -> bool { return a[0] < b[0] })
	return true
}

// incremental_decl_text_equal reports whether two versions of one source file
// are token-identical outside their procedure bodies: declarations, types,
// attributes, `when` conditions, imports - everything but body code. Comments
// count as tokens, so a comment moved outside a body also rejects the edit
// (conservative; the full check is always correct).
@(private)
incremental_decl_text_equal :: proc(old_text: string, old_procs: []ast.Proc, new_text: string, new_procs: []ast.Proc) -> bool {
	old_ranges: [dynamic][2]int
	new_ranges: [dynamic][2]int
	defer delete(old_ranges)
	defer delete(new_ranges)
	if !incremental_collect_body_ranges(len(old_text), old_procs, &old_ranges) { return false }
	if !incremental_collect_body_ranges(len(new_text), new_procs, &new_ranges) { return false }
	old_src: src.File
	src.file_init(&old_src, "", old_text)
	new_src: src.File
	src.file_init(&new_src, "", new_text)
	old_diags: diag.List
	new_diags: diag.List
	defer diag.destroy(&old_diags)
	defer diag.destroy(&new_diags)
	old_tokens := lexer2.lex_all(&old_src, &old_diags)
	defer delete(old_tokens)
	new_tokens := lexer2.lex_all(&new_src, &new_diags)
	defer delete(new_tokens)
	if len(old_diags.items) > 0 || len(new_diags.items) > 0 {
		return false
	}
	old_walk := Dep_Range_Walk{ranges = old_ranges[:]}
	new_walk := Dep_Range_Walk{ranges = new_ranges[:]}
	oi, ni := 0, 0
	for {
		for oi < len(old_tokens) && dep_range_walk_masked(&old_walk, int(old_tokens[oi].pos), int(old_tokens[oi].end)) { oi += 1 }
		for ni < len(new_tokens) && dep_range_walk_masked(&new_walk, int(new_tokens[ni].pos), int(new_tokens[ni].end)) { ni += 1 }
		if oi >= len(old_tokens) || ni >= len(new_tokens) {
			return oi >= len(old_tokens) && ni >= len(new_tokens)
		}
		a := old_tokens[oi]
		b := new_tokens[ni]
		if a.kind != b.kind || a.text != b.text {
			inc_debug_log("token mismatch: old %v %q @%d vs new %v %q @%d", a.kind, a.text, a.pos, b.kind, b.text, b.pos)
			return false
		}
		oi += 1
		ni += 1
	}
}

// incremental_materialize_file_bodies forces the deferred (lazy) procedure
// bodies of one dependency file to be parsed and rewritten. The build that
// spawned the daemon may have deferred unreachable imported bodies; the body
// comparison below needs them all. Deferred bodies never contain nested
// declarations (the deferral scan rejects those tokens), so materializing
// cannot grow the file's procedure list.
@(private)
incremental_materialize_file_bodies :: proc(state: ^Incremental_State, d: ^Dep_File) -> bool {
	diags: diag.List
	defer diag.destroy(&diags)
	for i in 0 ..< d.proc_count {
		ai := d.proc_start + i
		p := &state.session.file.procs[ai]
		if p.lazy.ctx == nil {
			continue
		}
		if !p.lazy.fetch(p.lazy.ctx, state.session.file, ai, p.lazy.id, &diags) {
			return false
		}
	}
	return len(diags.items) == 0
}

// dep_proc_decl_fp fingerprints a procedure declaration without its body:
// the skeleton the flattened AST shares with a re-parse, plus the fields the
// skeleton omits (where/disabled/link-name attributes, a deferred when tag and
// the enclosing procedure's name). Equal means the splice may only touch the
// body.
@(private)
dep_proc_decl_fp :: proc(p: ^ast.Proc) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	hash_proc_skeleton(&fp, p^)
	hash_expr_opt(&fp, p.where_expr)
	hash_expr_opt(&fp, p.disabled_expr)
	hash_expr_opt(&fp, p.link_name_expr)
	hash_expr_opt(&fp, p.when_tag.cond)
	hash_bool(&fp, p.when_tag.is_else)
	hash_str(&fp, p.parent_proc_name)
	return fp
}

// incremental_reparse_file re-parses one changed source file for the daemon's
// per-file edit path with exactly the environment the original load used:
// imported files take their package's retained name sets and nested seed,
// while entry-package files (a directory entry's files beyond the first) parse
// like parse_main_file - their own text's scanned names and the per-file
// nested seed entry_parse gave them (entry_file_nested_seed).
@(private)
incremental_reparse_file :: proc(state: ^Incremental_State, d: ^Dep_File, text: string, diags: ^diag.List) -> (f: ^ast.File, ok: bool) {
	rp := &state.rewriting.packages[d.pkg_index]
	if d.pkg_index != 0 {
		return packages.reparse_incremental_file(d.path, text, rp.defined_names, rp.type_names, rp.value_names, packages.file_nested_seed(rp.path, d.file_index), diags)
	}
	names: [dynamic]string
	tnames: [dynamic]string
	vnames: [dynamic]string
	imports: [dynamic]packages.Scanned_Import
	defer delete(names)
	defer delete(tnames)
	defer delete(vnames)
	defer delete(imports)
	packages.scan_source_meta(text, &names, &tnames, &vnames, &imports)
	defined_names := make(map[string]bool, len(names))
	type_names := make(map[string]bool, len(tnames))
	value_names := make(map[string]bool, len(vnames))
	defer delete(defined_names)
	defer delete(type_names)
	defer delete(value_names)
	for n in names { defined_names[n] = true }
	for n in tnames { type_names[n] = true }
	for n in vnames { value_names[n] = true }
	return packages.reparse_incremental_file(d.path, text, defined_names, type_names, value_names, entry_file_nested_seed(d.file_index), diags)
}

// incremental_dep_edit_procs applies changed dependency files to the live
// session: re-parse each one, re-rewrite it with the retained package tables,
// guard its declarations and splice its edited bodies into the session AST.
// The flattened-AST indices of procedures whose bodies changed are appended to
// changed_apd. false means the edit cannot be replayed and the caller must
// fall back; the session may then be inconsistent (the caller discards it or
// ends the daemon).
@(private)
incremental_dep_edit_procs :: proc(state: ^Incremental_State, changed: []int, changed_apd: ^[dynamic]int) -> bool {
	for di in changed {
		d := &state.dep_files[di]
		if !d.included {
			// An excluded file may become included by its own edit.
			inc_debug_log("dep %s: excluded file changed", d.path)
			return false
		}
		if d.pkg_index < 0 || d.pkg_index >= len(state.rewriting.packages) {
			inc_debug_log("dep %s: unknown package %d", d.path, d.pkg_index)
			return false
		}
		data, read_err := os.read_entire_file(d.path, context.allocator)
		if read_err != nil {
			inc_debug_log("dep %s: unreadable", d.path)
			return false
		}
		new_text := string(data)
		meta, stat_ok := fast_stat(d.path)
		if !stat_ok {
			inc_debug_log("dep %s: unstat-able", d.path)
			return false
		}
		parse_diags: diag.List
		nf, parsed := incremental_reparse_file(state, d, new_text, &parse_diags)
		parse_clean := len(parse_diags.items) == 0
		diag.destroy(&parse_diags)
		if !parsed || !parse_clean {
			inc_debug_log("dep %s: parse failed", d.path)
			return false
		}
		rewrite_diags: diag.List
		rw_ok := packages.rewrite_incremental_dep_file(&state.rewriting, nf, d.pkg_index, d.file_index, d.path, new_text, &rewrite_diags)
		rewrite_clean := len(rewrite_diags.items) == 0
		diag.destroy(&rewrite_diags)
		if !rw_ok || !rewrite_clean {
			inc_debug_log("dep %s: rewrite failed", d.path)
			return false
		}
		// #load targets of the edited file would need manifest tracking from
		// here on; the flattened program's manifest still names the old ones.
		if _, has_load := file_load_fp(nf); has_load {
			inc_debug_log("dep %s: #load", d.path)
			return false
		}
		if !incremental_materialize_file_bodies(state, d) {
			inc_debug_log("dep %s: body materialization failed", d.path)
			return false
		}
		old_procs := state.session.file.procs[0:0]
		if d.proc_count > 0 {
			old_procs = state.session.file.procs[d.proc_start:d.proc_start + d.proc_count]
		}
		if len(nf.procs) != d.proc_count {
			inc_debug_log("dep %s: proc count %d != %d", d.path, len(nf.procs), d.proc_count)
			return false
		}
		if !incremental_decl_text_equal(d.text, old_procs, new_text, nf.procs) {
			inc_debug_log("dep %s: declaration text differs", d.path)
			return false
		}
		layout_changed := !same_line_layout(d.text, new_text)
		for i in 0 ..< len(nf.procs) {
			ai := d.proc_start + i
			base := &state.session.file.procs[ai]
			np := &nf.procs[i]
			if base.name != np.name {
				inc_debug_log("dep %s: procedure identity changed", d.path)
				return false
			}
			// The declaration must be unchanged (the text guard already covers
			// everything outside procedure bodies; this also covers nested
			// procedures, whose declarations live inside an enclosing body).
			if !fingerprints_equal(dep_proc_decl_fp(base), dep_proc_decl_fp(np)) {
				inc_debug_log("dep %s: procedure declaration changed", d.path)
				return false
			}
			same := fingerprints_equal(hash_proc_body(state.session.file, ai), hash_proc_body(nf, i))
			recheck := !same
			if !recheck && layout_changed {
				// A line moved: a retained procedure embedding source
				// positions must be re-checked against the fresh parse.
				pi := -1
				if ai < len(state.session.proc_index_of_apd) {
					pi = state.session.proc_index_of_apd[ai]
				}
				recheck = session_position_proc(&state.session, pi)
			}
			if recheck {
				if len(np.poly_names) > 0 || len(np.enclosing_poly_names) > 0 {
					inc_debug_log("dep %s: generic procedure", d.path)
					return false
				}
				if ai >= len(state.session.proc_index_of_apd) || state.session.proc_index_of_apd[ai] < 0 {
					inc_debug_log("dep %s: uncharted procedure", d.path)
					return false
				}
				append(changed_apd, ai)
			}
			// Take the new body and positions for every procedure (even an
			// equal body may have moved), so the retained text and the AST
			// positions stay consistent for the next comparison.
			base.body = np.body
			base.pos = np.pos
			base.name_pos = np.name_pos
			base.end_pos = np.end_pos
		}
		// The re-parsed file is deliberately retained: the spliced bodies and
		// their names live in it (and in new_text), exactly like the daemon
		// keeps every main-file parse it splices from.
		d.text = new_text
		d.meta = meta
		inc_debug_log("dep served %s: %d proc(s), %d changed", d.path, d.proc_count, len(changed_apd))
	}
	return true
}

// incremental_recheck_dep_procs re-checks the spliced dependency bodies. A
// recheck that appends program entries could not be replayed byte-faithfully
// (a fresh check would not have the stale ones), so the table sizes are
// guarded against their values before the recheck.
@(private)
incremental_recheck_dep_procs :: proc(state: ^Incremental_State, changed_apd: []int, diags: ^diag.List) -> bool {
	if len(changed_apd) == 0 {
		return true
	}
	guard_proc_count := len(state.session.program.procs)
	guard_type_count := len(state.session.program.types.infos)
	guard_global_count := len(state.session.program.globals)
	guard_template_count := len(state.session.templates)
	guard_inst_count := len(state.session.instantiations)
	guard_group_count := len(state.session.proc_groups)
	if !sema.recheck_session_procs(&state.session, changed_apd, diags) {
		return false
	}
	if len(state.session.program.procs) != guard_proc_count ||
	   len(state.session.program.types.infos) != guard_type_count ||
	   len(state.session.program.globals) != guard_global_count ||
	   len(state.session.templates) != guard_template_count ||
	   len(state.session.instantiations) != guard_inst_count ||
	   len(state.session.proc_groups) != guard_group_count {
		inc_debug_log("dep recheck grew the program (procs %d/%d types %d/%d globals %d/%d templates %d/%d insts %d/%d groups %d/%d)",
			len(state.session.program.procs), guard_proc_count,
			len(state.session.program.types.infos), guard_type_count,
			len(state.session.program.globals), guard_global_count,
			len(state.session.templates), guard_template_count,
			len(state.session.instantiations), guard_inst_count,
			len(state.session.proc_groups), guard_group_count)
		return false
	}
	return true
}

// incremental_resume_dep_edits applies dependency body edits to a session
// restored from disk: the entry recorded the edited files whose declaration
// identity was unchanged (with per-procedure changed flags), and the restored
// session is the state they were saved against. The restored AST carries the
// current text's bodies, so the stored flags decide exactly which checked
// procedures are re-checked. Returns the flattened-AST indices re-checked;
// false means the restored session must be discarded (the caller falls back to
// a full check).
incremental_resume_dep_edits :: proc(state: ^Incremental_State, dirty: []Session_Dirty_File, diags: ^diag.List) -> (changed_apd: []int, ok: bool) {
	if state == nil || state.dep_files == nil || state.session.file == nil {
		return nil, false
	}
	if state.test_mode {
		return nil, false
	}
	if incremental_load_gate(state) {
		return nil, false
	}
	indexes := make([dynamic]int, 0, len(dirty))
	defer delete(indexes)
	changed := make([dynamic]int, 0, 8)
	for df in dirty {
		found := -1
		for &d, i in state.dep_files {
			if d.path == df.path {
				found = i
				break
			}
		}
		if found < 0 {
			if session_persist_debug() {
				fmt.eprintfln("session persist: edited file %q is not in the dependency baseline", df.path)
			}
			delete(changed)
			return nil, false
		}
		d := &state.dep_files[found]
		if d.proc_count != len(df.changed) {
			if session_persist_debug() {
				fmt.eprintfln("session persist: %q has %d procedures, the entry recorded %d", df.path, d.proc_count, len(df.changed))
			}
			delete(changed)
			return nil, false
		}
		append(&indexes, found)
	}
	// The shared file guards (procedure count, names, declaration
	// fingerprints) run exactly as for a daemon request; the changed set comes
	// from the entry's body identities instead of the text comparison, because
	// the restored AST already carries the new text's bodies.
	if !incremental_dep_edit_procs(state, indexes[:], &changed) {
		delete(changed)
		return nil, false
	}
	// The entry's apd->proc mapping was recorded against the AST of its own
	// build, which can have a different procedure layout (a pruned load
	// synthesizes fewer declarations). The dirty file's procedures are
	// re-mapped by their (unique) program name before the re-check, so the
	// mapping cannot splice an edit into the wrong checked procedure.
	pi_by_name := make(map[string]int, len(state.session.program.procs))
	defer delete(pi_by_name)
	for &pp, pi in state.session.program.procs {
		if _, exists := pi_by_name[pp.name]; exists {
			pi_by_name[pp.name] = -1
		} else {
			pi_by_name[pp.name] = pi
		}
	}
	for di in indexes {
		d := &state.dep_files[di]
		for i in 0 ..< d.proc_count {
			ai := d.proc_start + i
			if ai < 0 || ai >= len(state.session.file.procs) {
				delete(changed)
				return nil, false
			}
			pi, found := pi_by_name[state.session.file.procs[ai].name]
			if found && pi >= 0 && ai < len(state.session.proc_index_of_apd) {
				state.session.proc_index_of_apd[ai] = pi
			}
		}
	}
	for df in dirty {
		for flag, k in df.changed {
			ai := -1
			for &d, i in state.dep_files {
				if d.path == df.path {
					ai = d.proc_start + k
					break
				}
			}
			// A procedure whose checked tree embeds source positions is
			// re-checked even when the entry recorded its body unchanged: the
			// restored line data cannot be proven to match the current text.
			if !flag {
				pi := -1
				if ai >= 0 && ai < len(state.session.proc_index_of_apd) {
					pi = state.session.proc_index_of_apd[ai]
				}
				if !session_position_proc(&state.session, pi) {
					continue
				}
			}
			if ai < 0 || ai >= len(state.session.proc_index_of_apd) || state.session.proc_index_of_apd[ai] < 0 {
				if session_persist_debug() {
					fmt.eprintfln("session persist: changed procedure %d of %q cannot be re-checked", k, df.path)
				}
				delete(changed)
				return nil, false
			}
			already := false
			for c in changed {
				if c == ai {
					already = true
					break
				}
			}
			if !already {
				append(&changed, ai)
			}
		}
	}
	if !incremental_recheck_dep_procs(state, changed[:], diags) {
		delete(changed)
		return nil, false
	}
	return changed[:], true
}

// incremental_handle_dep_edits serves a request whose only changes are imported
// source files. The session, type table and emission cache are updated in
// place; a false return (after a fallback reply) ends the daemon.
@(private)
incremental_handle_dep_edits :: proc(fd: i32, state: ^Incremental_State, changed: []int, src_req, out_path: string, t_start: time.Tick, show_timings: bool) -> bool {
	if state.test_mode {
		return incremental_fallback_reply(fd, state, "test-mode dependency edit")
	}
	if len(state.rewriting.packages) == 0 || state.session.file == nil {
		return incremental_fallback_reply(fd, state, "no dependency baseline")
	}
	if incremental_load_gate(state) {
		return incremental_fallback_reply(fd, state, "load gate")
	}
	changed_apd := make([dynamic]int, 0, 8)
	defer delete(changed_apd)
	if !incremental_dep_edit_procs(state, changed, &changed_apd) {
		return incremental_fallback_reply(fd, state, "dependency edit rejected")
	}
	t_parse := time.tick_now()
	{
		diags: diag.List
		defer diag.destroy(&diags)
		if !incremental_recheck_dep_procs(state, changed_apd[:], &diags) {
			if state.session.reach_shrank {
				emit_persist_remove(emit_persist_key(state.compiler_fp, .Direct, .Linear, .Basic, state.test_mode, state.identity_fp))
			}
			return incremental_fallback_reply(fd, state, "dependency recheck failed")
		}
	}
	t_sema := time.tick_now()

	persistent_alloc := context.allocator
	req_ar := arena.make()
	context.allocator = arena.allocator(&req_ar)
	t_emit0 := time.tick_now()
	changed_procs := make([dynamic]int, 0, len(changed_apd))
	for ai in changed_apd {
		if ai >= 0 && ai < len(state.session.proc_index_of_apd) {
			pi := state.session.proc_index_of_apd[ai]
			if pi >= 0 {
				append(&changed_procs, pi)
			}
		}
	}
	new_cache_ar := arena.make()
	// Link cache storage exactly like the main-edit path: only a full link
	// stores anything, and the arena is kept exactly then (a hit allocates
	// nothing). Without it a dependency edit rebuilt the whole dynamic link
	// (~11 ms on OLS) after the ~25 ms replay.
	link_ar := arena.make()
	link_kept := false
	defer if !link_kept {
		arena.destroy(&link_ar)
	}
	link_enabled := cache_feature_enabled(.Link_Cache)
	link_cache_ptr: ^linker.Link_Cache = nil
	if link_enabled {
		link_cache_ptr = &state.link_cache
	}
	link_generation := state.link_cache.generation
	link_patches := state.link_cache.patches
	link_mismatches := state.link_cache.verify_mismatches
	emit_stats: x64.Emit_Stats
	image, emit_ok := emit_and_link_cached(&state.session.program, &state.emit_cache, changed_procs[:], arena.allocator(&new_cache_ar), &emit_stats, link_cache_ptr, arena.allocator(&link_ar))
	if state.link_cache.generation != link_generation {
		arena.destroy(&state.link_cache_arena)
		state.link_cache_arena = link_ar
		link_kept = true
	}
	if !emit_ok {
		state.emit_cache = {}
		arena.destroy(&new_cache_ar)
		context.allocator = persistent_alloc
		arena.destroy(&req_ar)
		return incremental_fallback_reply(fd, state, "emit failed")
	}
	// A pure replay returns the cached module without rebuilding the cache:
	// the old cache arena still owns every byte the cache points into. Only
	// swap it when this request actually stored a new cache.
	if new_cache_ar.total > 0 {
		arena.destroy(&state.cache_arena)
		state.cache_arena = new_cache_ar
	} else {
		arena.destroy(&new_cache_ar)
	}
	t_emit := time.tick_now()
	if !write_image_file(out_path, image) {
		context.allocator = persistent_alloc
		arena.destroy(&req_ar)
		return incremental_fallback_reply(fd, state, "output write failed")
	}
	t_write := time.tick_now()
	msg := ""
	if show_timings {
		t_end := time.tick_now()
		emit_note := ""
		if emit_stats.replayed {
			emit_note = fmt.aprintf(" (%d replayed, %d emitted)", emit_stats.procs_replayed, emit_stats.procs_emitted)
		}
		if state.link_cache.patches != link_patches {
			emit_note = fmt.aprintf("%s (link patched)", emit_note)
		}
		if link_enabled {
			emit_note = fmt.aprintf("%s (link %.1f ms)", emit_note, state.link_cache.last_ms)
		}
		if state.link_cache.verify_mismatches != link_mismatches {
			emit_note = fmt.aprintf("%s (LINK VERIFY MISMATCH)", emit_note)
		}
		msg = fmt.aprintf("timings:   incremental parse %.1f ms (dependency)\ntimings:   incremental sema %.1f ms\ntimings:   incremental emit+link %.1f ms%s\ntimings:   incremental write %.1f ms\ntimings: incremental server %.1f ms\n%s",
			time.duration_milliseconds(time.tick_diff(t_start, t_parse)),
			time.duration_milliseconds(time.tick_diff(t_parse, t_sema)),
			time.duration_milliseconds(time.tick_diff(t_emit0, t_emit)), emit_note,
			time.duration_milliseconds(time.tick_diff(t_emit, t_write)),
			time.duration_milliseconds(time.tick_diff(t_start, t_end)),
			emit_split_note(&emit_stats))
	}
	ok := send_incremental_reply(fd, 0, msg)
	inc_debug_log("served %s (dependency edit) in %.1f ms", src_req, time.duration_milliseconds(time.tick_diff(t_start, time.tick_now())))
	// The imported graph's content changed: recompute the imports fingerprint
	// from the retained texts when the baseline proved the fold exact, so the
	// image cache entry stays valid. Otherwise nothing content-keyed is
	// stored (a stale key could serve an old image for reverted sources).
	// Done after the reply: it is a pure optimization for a later request,
	// and the image write is already on the client's path.
	if state.imports_fp_mirrorable {
		state.imports_fp = incremental_recompute_imports_fp(state)
	}
	// Everything below only warms caches for later invocations. A client
	// already waiting on the socket is a better use of the daemon than
	// finishing them (it would sit blocked for the whole save), and every
	// entry involved is re-validated on load, so skipping is always safe: the
	// next request's own save, or the last one of a burst, refreshes them.
	//
	// The image store above is NOT skippable: it is what makes the next
	// invocation's no-op a whole-program cache hit (the e2e
	// incremental_dep_edit_rebuilds asserts it), while the emission entry is
	// only consulted after a daemon restart.
	cc2: Cache_Context
	cache_text := state.main_text
	cache_text_owned := false
	defer if cache_text_owned {
		delete(cache_text)
	}
	if state.entry_is_dir {
		cache_text = incremental_entry_text(state, state.main_text)
		cache_text_owned = true
	}
	cache_prepare_context_known(&cc2, src_req, cache_text, state.test_mode, state.compiler_fp)
	cc2.key = packages.combine_fingerprints(cc2.seed_fp, state.imports_fp)
	if state.imports_fp_mirrorable && cache_store(cc2.key, image) {
		manifest_write(cc2.context_key, cc2.key, &cc2, &state.manifest_paths)
	}
	// The session is not re-saved here (nor by later requests of this daemon):
	// its entry names per-package identities the daemon no longer has, so the
	// written entry would either never be accepted or, with reused package
	// records, could be accepted for reverted sources holding edited content.
	state.session_save_disabled = true
	if daemon_request_pending(state, 25) {
		inc_debug_log("post emit save skipped: next request pending")
		context.allocator = persistent_alloc
		arena.destroy(&req_ar)
		return ok
	}
	memo := proc_hash_memo_init(&state.session.program)
	if emit_persist_enabled() {
		pkey := emit_persist_key(state.compiler_fp, .Direct, .Linear, .Basic, state.test_mode, state.identity_fp)
		emit_persist_save(pkey, &state.emit_cache, &state.session.program, &memo)
	}
	proc_hash_memo_destroy(&memo)
	context.allocator = persistent_alloc
	arena.destroy(&req_ar)
	return ok
}


@(private)
incremental_handle_request :: proc(fd: i32, state: ^Incremental_State) -> bool {
	t_start := time.tick_now()
	// Read fixed request prefix.
	pre: [16]u8
	if !sock_read_exact(fd, pre[:]) {
		return true
	}
	p := 0
	magic, m_ok := get_u32(pre[:], &p)
	ver, v_ok := get_u32(pre[:], &p)
	flags, f_ok := get_u32(pre[:], &p)
	slen, sl_ok := get_u32(pre[:], &p)
	if !m_ok || !v_ok || !f_ok || !sl_ok || magic != 0x4f44494e || ver != 1 || slen > 1024 * 1024 {
		inc_debug_log("bad request prefix: magic %x ver %x flags %x slen %x", magic, ver, flags, slen)
		send_incremental_reply(fd, 1, "")
		return false
	}
	src_buf := make([]u8, int(slen))
	if len(src_buf) > 0 && !sock_read_exact(fd, src_buf) {
		return true
	}
	olen_buf: [4]u8
	if !sock_read_exact(fd, olen_buf[:]) {
		return true
	}
	op := 0
	olen, ol_ok := get_u32(olen_buf[:], &op)
	if !ol_ok || olen > 1024 * 1024 {
		send_incremental_reply(fd, 1, "")
		return false
	}
	out_buf := make([]u8, int(olen))
	if len(out_buf) > 0 && !sock_read_exact(fd, out_buf) {
		return true
	}
	src_req := string(src_buf)
	out_path := string(out_buf)
	show_timings := (flags & 2) != 0
	inc_debug_log("request %s", src_req)
	// The session embeds the entry spelling in every retained location, so a
	// client spelling the same entry differently cannot be served from it: a
	// full build (which respawns the daemon under the new spelling) is the
	// only way to keep the emitted Source_Code_Location data consistent.
	if !state.entry_is_dir && state.entry_display != "" && src_req != state.entry_display {
		return incremental_fallback_reply(fd, state, "entry spelling changed")
	}
	inc_mem_log("req-start", state)
	t_split0 := time.tick_now()

	dep_changed, deps_ok := incremental_changed_deps(state)
	if !deps_ok {
		delete(dep_changed)
		return incremental_fallback_reply(fd, state, "dependencies changed")
	}
	if len(dep_changed) > 0 {
		// A dependency edit is served from the live session only when the main
		// file did not change too: both edits would have to be applied, and
		// the main path already owns the main file's state.
		main_meta, main_ok := fast_stat(state.main_abs)
		if state.dep_files != nil && (!main_ok || !meta_matches_file(main_meta, state.main_meta)) {
			delete(dep_changed)
			return incremental_fallback_reply(fd, state, "main and dependencies changed")
		}
		served := incremental_handle_dep_edits(fd, state, dep_changed[:], src_req, out_path, t_start, show_timings)
		delete(dep_changed)
		return served
	}
	delete(dep_changed)
	t_deps_done := time.tick_now()
	data, read_err := os.read_entire_file(state.main_abs, context.allocator)
	if read_err != nil {
		return incremental_fallback_reply(fd, state, "main file unreadable")
	}
	text := string(data)
	inc_mem_log("read", state)
	t_read := time.tick_now()
	// #load content is invisible to the body/skeleton hashes that gate
	// replay below, so an edit touching only a loaded file would keep
	// stale constants. Fall back to a full build (which also respawns a
	// daemon with fresh state), exactly like the persistent-session gate.
	if incremental_load_gate(state) {
		return incremental_fallback_reply(fd, state, "load gate")
	}
	t_gate := time.tick_now()
	// Parse the main file under the client's spelling of the entry, not the
	// daemon's absolute path: positions carry the file name into diagnostics
	// and into emitted Source_Code_Location data, and a full build (which
	// seeds the session's baseline) uses the argument as given. A directory
	// entry keeps the absolute main-file path: it is one file of several that
	// the loader discovered.
	display_path := state.main_abs
	if !state.entry_is_dir {
		display_path = src_req
	}
	file_src: src.File
	src.file_init(&file_src, display_path, text)
	diags: diag.List
	new_ast, parsed := parse_main_file(&file_src, &diags)
	if !parsed || len(diags.items) > 0 || new_ast == nil {
		return incremental_fallback_reply(fd, state, "main parse failed")
	}
	t_parsed := time.tick_now()
	// An added import of an already-loaded package must resolve before the
	// rewrite below (the rewrite is what mangles `alias.name` selectors). The
	// plan is only a registration here; the edit itself is applied by
	// incremental_apply_body_edits, and any later rejection of this request
	// exits the daemon, so the registration cannot leak into another one.
	state.added_import_planned = false
	if plan, planned := incremental_plan_added_import(state, new_ast); planned {
		incremental_register_import_alias(state, plan)
		state.added_import = plan
		state.added_import_planned = true
	}
	// The gate fingerprint must come from the parse before rewriting mangles
	// it. A served const edit changes the skeleton (hence this value), so it
	// is refreshed from every served request below, not just body edits.
	req_preload_fp := preload_skeleton_fp_of(new_ast)
	t_planned := time.tick_now()
	if !packages.rewrite_incremental_file(&state.rewriting, new_ast, state.main_abs, text, &diags) {
		return incremental_fallback_reply(fd, state, "rewrite failed")
	}
	inc_mem_log("rewritten", state)
	t_parse := time.tick_now()
	// Since the new AST and its source text live in the persistent arena, they
	// remain valid for future incremental requests.
	changed, edit_ok := incremental_apply_body_edits(state, new_ast, &diags, text)
	if !edit_ok {
		if state.session.reach_shrank {
			// The persisted emission entry's reach set now over-approximates
			// the program; the fallback build must not replay it.
			emit_persist_remove(emit_persist_key(state.compiler_fp, .Direct, .Linear, .Basic, state.test_mode, state.identity_fp))
		}
		return incremental_fallback_reply(fd, state, "edit replay failed")
	}
	state.preload_fp = req_preload_fp
	state.preload_ok = true
	t_sema := time.tick_now()
	inc_mem_log("checked", state)

	persistent_alloc := context.allocator
	req_ar := arena.make()
	context.allocator = arena.allocator(&req_ar)
	t_emit0 := time.tick_now()
	changed_procs := make([dynamic]int, 0, len(changed))
	for ai in changed {
		if ai >= 0 && ai < len(state.session.proc_index_of_apd) {
			pi := state.session.proc_index_of_apd[ai]
			if pi >= 0 {
				append(&changed_procs, pi)
			}
		}
	}
	new_cache_ar := arena.make()
	// Link cache storage: only a full link stores anything, and the arena is
	// kept exactly then (a hit allocates nothing).
	link_ar := arena.make()
	link_kept := false
	defer if !link_kept {
		arena.destroy(&link_ar)
	}
	link_enabled := cache_feature_enabled(.Link_Cache)
	link_cache_ptr: ^linker.Link_Cache = nil
	if link_enabled {
		link_cache_ptr = &state.link_cache
	}
	link_generation := state.link_cache.generation
	link_patches := state.link_cache.patches
	link_mismatches := state.link_cache.verify_mismatches
	emit_stats: x64.Emit_Stats
	image, emit_ok := emit_and_link_cached(&state.session.program, &state.emit_cache, changed_procs[:], arena.allocator(&new_cache_ar), &emit_stats, link_cache_ptr, arena.allocator(&link_ar))
	if state.link_cache.generation != link_generation {
		arena.destroy(&state.link_cache_arena)
		state.link_cache_arena = link_ar
		link_kept = true
	}
	if !emit_ok {
		state.emit_cache = {}
		arena.destroy(&new_cache_ar)
		context.allocator = persistent_alloc
		arena.destroy(&req_ar)
		return incremental_fallback_reply(fd, state, "emit failed")
	}
	// A pure replay returns the cached module without rebuilding the cache:
	// the old cache arena still owns every byte the cache points into. Only
	// swap it when this request actually stored a new cache.
	if new_cache_ar.total > 0 {
		arena.destroy(&state.cache_arena)
		state.cache_arena = new_cache_ar
	} else {
		arena.destroy(&new_cache_ar)
	}
	t_emit := time.tick_now()
	if !write_image_file(out_path, image) {
		context.allocator = persistent_alloc
		arena.destroy(&req_ar)
		return incremental_fallback_reply(fd, state, "output write failed")
	}
	t_write := time.tick_now()
	inc_mem_log("emitted", state)
	cc2: Cache_Context
	cache_text := text
	cache_text_owned := false
	defer if cache_text_owned {
		delete(cache_text)
	}
	if state.entry_is_dir {
		cache_text = incremental_entry_text(state, text)
		cache_text_owned = true
	}
	cache_prepare_context_known(&cc2, src_req, cache_text, state.test_mode, state.compiler_fp)
	cc2.key = packages.combine_fingerprints(cc2.seed_fp, state.imports_fp)
	if cache_store(cc2.key, image) {
		manifest_write(cc2.context_key, cc2.key, &cc2, &state.manifest_paths)
	}
	msg := ""
	if show_timings {
		t_end := time.tick_now()
		emit_note := ""
		if emit_stats.replayed {
			emit_note = fmt.aprintf(" (%d replayed, %d emitted)", emit_stats.procs_replayed, emit_stats.procs_emitted)
		}
		if state.link_cache.patches != link_patches {
			emit_note = fmt.aprintf("%s (link patched)", emit_note)
		}
		if link_enabled {
			emit_note = fmt.aprintf("%s (link %.1f ms)", emit_note, state.link_cache.last_ms)
		}
		if state.link_cache.verify_mismatches != link_mismatches {
			emit_note = fmt.aprintf("%s (LINK VERIFY MISMATCH)", emit_note)
		}
		msg = fmt.aprintf("timings:   incremental parse %.1f ms\ntimings:   incremental sema %.1f ms\ntimings:   incremental emit+link %.1f ms%s\ntimings:   incremental write %.1f ms\ntimings: incremental server %.1f ms\n%s",
			time.duration_milliseconds(time.tick_diff(t_start, t_parse)),
			time.duration_milliseconds(time.tick_diff(t_parse, t_sema)),
			time.duration_milliseconds(time.tick_diff(t_emit0, t_emit)), emit_note,
			time.duration_milliseconds(time.tick_diff(t_emit, t_write)),
			time.duration_milliseconds(time.tick_diff(t_start, t_end)),
			fmt.aprintf("%s%s", emit_split_note(&emit_stats), parse_split_note(t_split0, t_deps_done, t_read, t_gate, t_parsed, t_planned, t_parse)))
	}
	ok := send_incremental_reply(fd, 0, msg)
	inc_debug_log("served %s in %.1f ms", src_req, time.duration_milliseconds(time.tick_diff(t_start, time.tick_now())))
	// Keep the persisted emission entry current *after* the reply: a daemon
	// restart then resumes from the last served request instead of the last
	// full build, and the entry is re-validated on load like any other, so a
	// stale one costs a replay, never correctness. Saving before the reply
	// would put the export and the write of the whole module state (~10 ms on
	// bst) on the client's critical path.
	//
	// One memo serves both saves: the emission entry and the session identity
	// block need the same per-procedure checked-content hashes.
	//
	// A client already waiting on the socket takes priority over both saves
	// (see the dependency handler): they only warm caches for later
	// invocations and are re-validated on load, so the next request's save,
	// or the last one of a burst, is enough.
	if daemon_request_pending(state, 25) {
		inc_debug_log("post saves skipped: next request pending")
	} else {
		memo := proc_hash_memo_init(&state.session.program)
		if emit_persist_enabled() {
			pkey := emit_persist_key(state.compiler_fp, .Direct, .Linear, .Basic, state.test_mode, state.identity_fp)
			emit_persist_save(pkey, &state.emit_cache, &state.session.program, &memo)
		}
		// Persist the checker session too, so a later process can resume the
		// re-check state instead of re-checking the program: the next build after
		// a daemon restart is then warm. Saved after the reply, like the emission
		// entry; the entry is re-validated on load, so a stale one is only a miss.
		if session_persist_enabled() && !state.session_save_disabled && !state.entry_is_dir {
			if session_persist_save(&state.session, state.session.file, state.main_counts, state.body_hashes, state.imports_fp, state.compiler_fp, state.skel_hash, state.test_mode, state.main_abs, &memo, state.preload_fp, state.preload_ok, nil, state.entry_display) {
				session_persist_trim()
			}
		}
		proc_hash_memo_destroy(&memo)
	}
	// The served main-file edit is the new baseline for both later main edits
	// and dependency edits (which refuse to combine with a main change).
	if m, m_ok := fast_stat(state.main_abs); m_ok {
		state.main_meta = m
	}
	state.main_text = text
	if len(changed) > 0 && incremental_changed_has_loads(state, changed[:]) {
		// A re-checked body contains a #load expression, so it may have added
		// or removed one: the cached load-gate verdict and flattened load
		// fingerprint no longer describe the program. Without one (the common
		// body edit) both stay exact and the next request skips the ~25 ms
		// whole-program walk on OLS.
		state.load_gate_known = false
		state.flattened_load_known = false
	}
	context.allocator = persistent_alloc
	arena.destroy(&req_ar)
	inc_mem_log("req-end", state)
	return ok
}

// process_rss_bytes reads this process's resident set size from
// /proc/self/status, or -1 when it cannot be read (non-Linux, unreadable).
// Allocation-free on purpose: the daemon calls it once per request.
@(private)
process_rss_bytes :: proc() -> int {
	f, ferr := os.open("/proc/self/status")
	if ferr != nil {
		return -1
	}
	defer os.close(f)
	buf: [8192]u8
	n, rerr := os.read(f, buf[:])
	if rerr != nil || n <= 0 {
		return -1
	}
	needle := "VmRSS:"
	for i in 0 ..< n {
		if i + len(needle) > n {
			break
		}
		match := true
		for j in 0 ..< len(needle) {
			if buf[i + j] != needle[j] {
				match = false
				break
			}
		}
		if !match {
			continue
		}
		k := i + len(needle)
		for k < n && (buf[k] == ' ' || buf[k] == '\t') {
			k += 1
		}
		v := 0
		for k < n && buf[k] >= '0' && buf[k] <= '9' {
			v = v * 10 + int(buf[k] - '0')
			k += 1
		}
		return v * 1024
	}
	return -1
}

// incremental_daemon_over_budget reports whether the daemon's resident set grew
// past the serving budget. RSS is the figure, not the arena accounting: arena
// blocks are backed by huge pages, so committed RSS can exceed the bytes the
// allocator handed out, and the process footprint is what a budget must bound.
// A negative limit disables the budget; a zero one retires on any growth.
@(private)
incremental_daemon_over_budget :: proc(state: ^Incremental_State) -> bool {
	if state == nil || state.mem_limit < 0 || state.mem_base <= 0 {
		return false
	}
	rss := process_rss_bytes()
	if rss <= 0 {
		return false
	}
	return rss - state.mem_base > state.mem_limit
}

// daemon_mem_growth_limit returns the retirement budget, with the diagnostic
// override ODINC_DEBUG_DAEMON_MEM_MB (in MiB; 0 retires after any served
// request, which the e2e uses).
@(private)
daemon_mem_growth_limit :: proc() -> int {
	if v, ok := os.lookup_env("ODINC_DEBUG_DAEMON_MEM_MB", context.allocator); ok && v != "" {
		if mb, parse_ok := strconv.parse_int(v); parse_ok && mb >= 0 {
			return int(mb) * 1024 * 1024
		}
	}
	return DAEMON_MEM_GROWTH_LIMIT
}

@(private)
incremental_server_loop :: proc(listener: i32, state: ^Incremental_State) {
	// A live daemon keeps cache entries in use: hold the shared side of the
	// cache's daemon lock so a concurrent collector skips its sweep (best
	// effort - a collector already running must not stall the spawn).
	daemon_lock := cache_daemon_lock_shared()
	defer if daemon_lock != nil {
		os.close(daemon_lock)
	}
	// The incremental path hashes and re-checks the parsed AST directly, so it
	// needs every procedure body materialized: no deferred bodies here.
	lazy_bodies = false
	packages.lazy_bodies_enabled = false
	state.listener = listener
	state.mem_base = process_rss_bytes()
	state.mem_limit = daemon_mem_growth_limit()
	if _, ok := os.lookup_env("ODINC_DEBUG_INC_LOG", context.allocator); ok {
		inc_mem_debug = true
	}
	// Guards are taken when serving starts (a resumed session may have applied
	// edits after the baseline was finalized).
	state.guard_proc_count = len(state.session.program.procs)
	state.guard_type_count = len(state.session.program.types.infos)
	state.guard_global_count = len(state.session.program.globals)
	state.guard_template_count = len(state.session.templates)
	state.guard_inst_count = len(state.session.instantiations)
	state.guard_group_count = len(state.session.proc_groups)
	for {
		pfd := Poll_Fd{fd = listener, events = 1, revents = 0}
		r := c_poll(rawptr(&pfd), 1, 300000)
		if r <= 0 {
			break
		}
		conn := c_accept(listener, nil, nil)
		if conn < 0 {
			continue
		}
		inc_debug_log("accept fd %d", conn)
		keep := incremental_handle_request(conn, state)
		c_close(conn)
		state.build_count += 1
		// Temporary allocations of the request (the emission path's fold and
		// jump-relax workspaces go through context.temp_allocator) are
		// request-scoped by definition. Nothing resets the temp arena on its
		// own, and this process serves requests forever.
		free_all(context.temp_allocator)
		if !keep {
			break
		}
		if incremental_daemon_over_budget(state) {
			// The request was served; the daemon's footprint can only grow.
			// Retire so the next build is a fresh process (it resumes the
			// session that was saved after this request when still valid).
			// The socket is left in place: a stale one only fails the next
			// client's connect (the full build then rebinds it), while
			// unlinking could remove a fresh daemon's socket if one was
			// spawned in the meantime.
			inc_debug_log("retiring daemon: rss %d kB over the %d kB serving budget (base %d kB)",
				process_rss_bytes() / 1024, state.mem_limit / 1024, state.mem_base / 1024)
			break
		}
	}
	c_close(listener)
}
