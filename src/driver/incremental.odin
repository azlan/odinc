package driver

import "core:fmt"
import "core:os"
import "base:runtime"
import "core:time"
import "../arena"
import "../ast"
import "../diag"
import "../lexer"
import "../packages"
import "../parser"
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
	body_hashes:     []packages.Fingerprint,
	imports_fp:      packages.Fingerprint,
	compiler_fp:     packages.Fingerprint,
	manifest_paths:  packages.Manifest_Paths,
	test_mode:       bool,
	sock_path:       string,
	persistent_alloc: runtime.Allocator,
	file_metas:      []File_Meta,
	dir_metas:       []File_Meta,
	build_count:     int,
	emit_cache:      x64.Emit_Cache,
	cache_arena:     arena.Arena,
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
	hash_type_expr_opt(fp, te.elem)
	hash_type_expr_opt(fp, te.key_elem)
	hash_int(fp, te.array_len)
	hash_expr_opt(fp, te.array_len_expr)
	hash_expr_opt(fp, te.const_expr)
	hash_str(fp, te.pkg)
	hash_str(fp, te.name)
	hash_str(fp, te.array_len_name)
	hash_str(fp, te.bitset_underlying)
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
	hash_u64(fp, transmute(u64)e.float_value)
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
	hash_bool(fp, p.optional_ok)
	hash_bool(fp, p.contextless)
	hash_bool(fp, p.c_conv)
	hash_str(fp, p.foreign_link_name)
	hash_bool(fp, p.is_asm)
	hash_int(fp, len(p.enclosing_poly_names))
	for n in p.enclosing_poly_names {
		hash_str(fp, n)
	}
	hash_bool(fp, p.private_file)
	hash_str(fp, p.asm_body)
	hash_asm_maps(fp, p.asm_ins)
	hash_asm_maps(fp, p.asm_outs)
	hash_int(fp, len(p.poly_names))
	for n in p.poly_names {
		hash_str(fp, n)
	}
}

hash_file_skeleton :: proc(f: ^ast.File, counts: Main_Counts) -> packages.Fingerprint {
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
		hash_bool(&fp, g.private_file)
		hash_int(&fp, len(g.members))
		for m in g.members {
			hash_str(&fp, m)
		}
	}
	hash_int(&fp, counts.consts)
	for i in 0 ..< counts.consts {
		c := f.consts[i]
		hash_str(&fp, c.name)
		hash_bool(&fp, c.private_file)
		hash_expr_opt(&fp, c.expr)
		hash_expr_opt(&fp, c.when_cond)
		hash_bool(&fp, c.when_neg)
	}
	hash_int(&fp, counts.globals)
	for i in 0 ..< counts.globals {
		g := f.globals[i]
		hash_str(&fp, g.name)
		hash_bool(&fp, g.private_file)
		hash_type_expr_opt(&fp, g.type_expr)
		hash_expr_opt(&fp, g.expr)
	}
	hash_int(&fp, counts.structs)
	for i in 0 ..< counts.structs {
		s := f.structs[i]
		hash_str(&fp, s.name)
		hash_bool(&fp, s.private_file)
		hash_int(&fp, len(s.poly_names))
		for n in s.poly_names { hash_str(&fp, n) }
		hash_int(&fp, len(s.poly_defaults))
		for e in s.poly_defaults { hash_expr_opt(&fp, e) }
		hash_int(&fp, len(s.poly_constraints))
		for c in s.poly_constraints { hash_str(&fp, c) }
		hash_params(&fp, s.fields)
	}
	hash_int(&fp, counts.enums)
	for i in 0 ..< counts.enums {
		e := f.enums[i]
		hash_str(&fp, e.name)
		hash_bool(&fp, e.private_file)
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
		hash_bool(&fp, d.private_file)
		hash_type_expr_opt(&fp, d.underlying)
	}
	hash_int(&fp, counts.proc_types)
	for i in 0 ..< counts.proc_types {
		p := f.proc_types[i]
		hash_str(&fp, p.name)
		hash_bool(&fp, p.private_file)
		hash_type_expr_opt(&fp, p.type_expr)
	}
	hash_int(&fp, counts.unions)
	for i in 0 ..< counts.unions {
		u := f.unions[i]
		hash_str(&fp, u.name)
		hash_bool(&fp, u.private_file)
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
		hash_bool(&fp, b.private_file)
		hash_type_expr_opt(&fp, b.type_expr)
	}
	hash_int(&fp, counts.simd_types)
	for i in 0 ..< counts.simd_types {
		s := f.simd_types[i]
		hash_str(&fp, s.name)
		hash_bool(&fp, s.private_file)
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
	return fp
}

hash_proc_body :: proc(f: ^ast.File, index: int) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	if f != nil && index >= 0 && index < len(f.procs) {
		hash_stmts(&fp, f.procs[index].body)
	}
	return fp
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

// Prepares baseline hashes and metadata in state after a full build.
incremental_finalize_baseline :: proc(state: ^Incremental_State, file: ^ast.File, counts: Main_Counts, imports_fp: packages.Fingerprint, compiler_fp: packages.Fingerprint, manifest_paths: packages.Manifest_Paths, test_mode: bool, cache_dir_path, abs_src: string) {
	state.main_counts = counts
	state.skel_hash = hash_file_skeleton(file, counts)
	state.body_hashes = make([]packages.Fingerprint, counts.procs)
	for i in 0 ..< counts.procs {
		state.body_hashes[i] = hash_proc_body(file, i)
	}
	state.imports_fp = imports_fp
	state.compiler_fp = compiler_fp
	state.manifest_paths = manifest_paths
	state.test_mode = test_mode
	state.main_abs = abs_src
	state.sock_path = incremental_socket_path(cache_dir_path, abs_src, test_mode, compiler_fp)
	state.persistent_alloc = context.allocator
	state.file_metas = make([]File_Meta, len(manifest_paths.files))
	for path, i in manifest_paths.files {
		meta, ok := fast_stat(path)
		if ok {
			state.file_metas[i] = meta
		}
	}
	state.dir_metas = make([]File_Meta, len(manifest_paths.dirs))
	for path, i in manifest_paths.dirs {
		meta, ok := fast_stat(path)
		if ok {
			state.dir_metas[i] = meta
		}
	}
}

@(private)
incremental_deps_unchanged :: proc(state: ^Incremental_State) -> bool {
	for path, i in state.manifest_paths.files {
		meta, ok := fast_stat(path)
		if !ok || !meta_matches_file(meta, state.file_metas[i]) {
			return false
		}
	}
	for path, i in state.manifest_paths.dirs {
		meta, ok := fast_stat(path)
		if !ok || !meta_matches_dir(meta, state.dir_metas[i]) {
			return false
		}
	}
	return true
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

@(private)
incremental_try_client :: proc(out_path, src_path, abs_src: string, test_mode, show_timings: bool, compiler_fp: packages.Fingerprint) -> (Incremental_Client_Result, string) {
	cache_dir_path := cache_dir()
	sock_path := incremental_socket_path(cache_dir_path, abs_src, test_mode, compiler_fp)
	addr: Sockaddr_Un
	addr_len := fill_sockaddr(&addr, sock_path)
	fd := c_socket(1, 1, 0)
	if fd < 0 {
		return .Not_Available, ""
	}
	if c_connect(fd, rawptr(&addr), addr_len) != 0 {
		c_close(fd)
		return .Not_Available, ""
	}
	abs_out, out_err := os.get_absolute_path(out_path, context.allocator)
	if out_err != nil {
		abs_out = out_path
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

@(private)
incremental_spawn_server :: proc(state: ^Incremental_State) {
	if state == nil || state.sock_path == "" {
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
incremental_fallback_reply :: proc(fd: i32, state: ^Incremental_State) -> bool {
	// Unlink before replying so a subsequent full build that respawns a daemon
	// cannot have its freshly-bound socket removed by this exiting process.
	unlink_socket_path(state.sock_path)
	send_incremental_reply(fd, 1, "")
	c_close(fd)
	return false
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

	if !incremental_deps_unchanged(state) {
		return incremental_fallback_reply(fd, state)
	}
	data, read_err := os.read_entire_file(state.main_abs, context.allocator)
	if read_err != nil {
		return incremental_fallback_reply(fd, state)
	}
	text := string(data)
	file_src: src.File
	src.file_init(&file_src, state.main_abs, text)
	diags: diag.List
	tokens := lexer.lex_all(&file_src, &diags)
	if len(diags.items) > 0 {
		return incremental_fallback_reply(fd, state)
	}
	new_ast, parsed := parser.parse(&file_src, tokens, &diags)
	if !parsed || len(diags.items) > 0 || new_ast == nil {
		return incremental_fallback_reply(fd, state)
	}
	if !packages.rewrite_incremental_file(&state.rewriting, new_ast, state.main_abs, text, &diags) {
		return incremental_fallback_reply(fd, state)
	}
	t_parse := time.tick_now()
	if !counts_equal(new_ast, state.main_counts) {
		return incremental_fallback_reply(fd, state)
	}
	new_skel := hash_file_skeleton(new_ast, state.main_counts)
	if !fingerprints_equal(new_skel, state.skel_hash) {
		return incremental_fallback_reply(fd, state)
	}
	new_hashes := make([]packages.Fingerprint, state.main_counts.procs)
	changed := make([dynamic]int, 0, 4)
	for i in 0 ..< state.main_counts.procs {
		nh := hash_proc_body(new_ast, i)
		new_hashes[i] = nh
		if !fingerprints_equal(nh, state.body_hashes[i]) {
			append(&changed, i)
			base := &state.session.file.procs[i]
			np := &new_ast.procs[i]
			base.body = np.body
			base.pos = np.pos
			base.name_pos = np.name_pos
			base.end_pos = np.end_pos
		}
	}
	state.body_hashes = new_hashes
	// Since the new AST and its source text live in the persistent arena, they
	// remain valid for future incremental requests.
	if !sema.recheck_session_procs(&state.session, changed[:], &diags) {
		return incremental_fallback_reply(fd, state)
	}
	t_sema := time.tick_now()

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
	emit_stats: x64.Emit_Stats
	image, emit_ok := emit_and_link_cached(&state.session.program, &state.emit_cache, changed_procs[:], arena.allocator(&new_cache_ar), &emit_stats)
	if !emit_ok {
		state.emit_cache = {}
		arena.destroy(&new_cache_ar)
		context.allocator = persistent_alloc
		arena.destroy(&req_ar)
		return incremental_fallback_reply(fd, state)
	}
	arena.destroy(&state.cache_arena)
	state.cache_arena = new_cache_ar
	t_emit := time.tick_now()
	perms := os.Permissions_Read_All + os.Permissions_Write_All + os.Permissions_Execute_All
	if write_err := os.write_entire_file(out_path, image, perms); write_err != nil {
		context.allocator = persistent_alloc
		arena.destroy(&req_ar)
		return incremental_fallback_reply(fd, state)
	}
	t_write := time.tick_now()
	cc2: Cache_Context
	cache_prepare_context_known(&cc2, src_req, text, state.test_mode, state.compiler_fp)
	cc2.key = packages.combine_fingerprints(cc2.seed_fp, state.imports_fp)
	if cache_store(cc2.key, image) {
		manifest_write(cc2.context_key, cc2.key, cc2.main_hash, &state.manifest_paths)
	}
	msg := ""
	if show_timings {
		t_end := time.tick_now()
		emit_note := ""
		if emit_stats.replayed {
			emit_note = fmt.aprintf(" (%d replayed, %d emitted)", emit_stats.procs_replayed, emit_stats.procs_emitted)
		}
		msg = fmt.aprintf("timings:   incremental parse %.1f ms\ntimings:   incremental sema %.1f ms\ntimings:   incremental emit+link %.1f ms%s\ntimings:   incremental write %.1f ms\ntimings: incremental server %.1f ms\n",
			time.duration_milliseconds(time.tick_diff(t_start, t_parse)),
			time.duration_milliseconds(time.tick_diff(t_parse, t_sema)),
			time.duration_milliseconds(time.tick_diff(t_emit0, t_emit)), emit_note,
			time.duration_milliseconds(time.tick_diff(t_emit, t_write)),
			time.duration_milliseconds(time.tick_diff(t_start, t_end)))
	}
	ok := send_incremental_reply(fd, 0, msg)
	context.allocator = persistent_alloc
	arena.destroy(&req_ar)
	return ok
}

@(private)
incremental_server_loop :: proc(listener: i32, state: ^Incremental_State) {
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
		keep := incremental_handle_request(conn, state)
		c_close(conn)
		state.build_count += 1
		if !keep {
			break
		}
	}
	c_close(listener)
}
