package driver

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "core:sys/linux"
import "../checked"
import "../packages"
import "../parser2"
import "../sandbox"

@(private)
CACHE_FORMAT_VERSION :: "odinc-cache-v3"

@(private)
CACHE_HEADER_SIZE :: 32

// Manifest v3 adds the comment-insensitive code identity of the main text and
// of every source file, plus a strict (stat-only) section for #load targets.
// magic(8) + content key(16) + main content hash(16) + main code identity(16)
// + file count(4) + dir count(4) + strict count(4) + reserved(4)
@(private)
MANIFEST_HEADER_SIZE :: 72

@(private)
Cache_Context :: struct {
	out_path:     string,
	show_timings: bool,
	compiler_fp:  packages.Fingerprint,
	context_key:  packages.Fingerprint,
	// The context key before the driver appends its pruning marker (and any
	// backend flags). The marker distinguishes the pruned and unpruned cache
	// identities of the same program, but the manifest's per-file code
	// identities do not depend on it: a build whose own manifest is missing
	// can reuse the sibling variant's records instead of re-tokenizing every
	// source file (~90 ms on OLS).
	context_key_base: packages.Fingerprint,
	main_hash:    packages.Fingerprint,
	// Comment-insensitive identity of the main text, computed on demand
	// (only when the stored content hash differs).
	main_code:    packages.Fingerprint,
	main_code_ok: bool,
	main_text:    string,
	seed_fp:      packages.Fingerprint,
	key:          packages.Fingerprint,
	hit:          bool,
	// Set when the manifest matched by code identity rather than by exact
	// content/stat (diagnostics and tests).
	hit_code_identity: bool,
}

@(private)
File_Meta :: struct {
	size:       u64,
	mtime_sec:  u64,
	mtime_nsec: u64,
	ctime_sec:  u64,
	ctime_nsec: u64,
	inode:      u64,
}

@(private)
fast_stat :: proc(path: string) -> (File_Meta, bool) {
	cbuf := make([]u8, len(path) + 1)
	copy(cbuf, path)
	cbuf[len(path)] = 0
	st: linux.Statx
	errno := linux.statx(linux.AT_FDCWD, cstring(raw_data(cbuf)), {}, {.TYPE, .SIZE, .INO, .MTIME, .CTIME}, &st)
	if errno != .NONE {
		return {}, false
	}
	return File_Meta{
		size       = st.size,
		mtime_sec  = u64(st.mtime.sec),
		mtime_nsec = u64(st.mtime.nsec),
		ctime_sec  = u64(st.ctime.sec),
		ctime_nsec = u64(st.ctime.nsec),
		inode      = u64(st.ino),
	}, true
}

@(private)
cache_disabled :: proc() -> bool {
	if v, ok := os.lookup_env("ODINC_NO_CACHE", context.allocator); ok && v != "" && v != "0" {
		return true
	}
	return false
}

@(private)
cache_dir :: proc() -> string {
	if v, ok := os.lookup_env("ODINC_CACHE_DIR", context.allocator); ok && v != "" {
		return v
	}
	if xdg, ok := os.lookup_env("XDG_CACHE_HOME", context.allocator); ok && xdg != "" {
		joined, err := os.join_path({xdg, "odinc"}, context.allocator)
		if err == nil {
			return joined
		}
	}
	if home, ok := os.lookup_env("HOME", context.allocator); ok && home != "" {
		joined, err := os.join_path({home, ".cache", "odinc"}, context.allocator)
		if err == nil {
			return joined
		}
	}
	return "/tmp/odinc-cache"
}

// The disk-cache features that ODINC_CACHE can enable or disable one by one.
// ODINC_NO_CACHE=1 disables all of them regardless of ODINC_CACHE.
@(private)
Cache_Feature :: enum {
	Iface,           // per-package interface store (check, and builds with Build_Iface)
	Build_Iface,     // interface-pruned builds
	Emit_Replay,     // persistent emission replay
	Pkg_Emit,        // package emission store
	Session_Persist, // persistent checker session
	Link_Cache,      // in-memory reuse of the previous dynamic link (daemon)
	Gc,              // eviction of dead-compiler and over-budget entries
}

@(private)
cache_feature_name :: proc(f: Cache_Feature) -> string {
	switch f {
	case .Iface:           return "iface"
	case .Build_Iface:     return "build_iface"
	case .Emit_Replay:     return "emit_replay"
	case .Pkg_Emit:        return "pkg_emit"
	case .Session_Persist: return "session_persist"
	case .Link_Cache:      return "link_cache"
	case .Gc:              return "gc"
	}
	return ""
}

// cache_feature_enabled reports whether one cache feature is on.
//
// ODINC_CACHE is a comma-separated feature list:
//   unset, "", "1" or "all"   every feature (the default)
//   "0" or "none"            no feature
//   "iface,pkg_emit"         exactly the named features
//   "all,-session_persist"   every feature except the named ones
// A list whose first token starts with '-' starts from every feature;
// otherwise it starts from none. Unknown names are ignored. ODINC_NO_CACHE=1
// still disables everything.
@(private)
cache_feature_enabled :: proc(f: Cache_Feature) -> bool {
	if cache_disabled() {
		return false
	}
	v, ok := os.lookup_env("ODINC_CACHE", context.allocator)
	if !ok || v == "" {
		return true
	}
	defer delete(v)
	name := cache_feature_name(f)
	enabled := false
	first := true
	rest := v
	for len(rest) > 0 {
		tok := rest
		if i := strings.index_byte(rest, ','); i >= 0 {
			tok = rest[:i]
			rest = rest[i+1:]
		} else {
			rest = ""
		}
		if len(tok) == 0 {
			continue
		}
		neg := tok[0] == '-'
		nm := tok[1:] if neg else tok
		if first {
			// The first token selects the base set.
			enabled = nm == "all" || nm == "1" || neg
			first = false
		}
		switch {
		case nm == "all" || nm == "1":
			enabled = true
		case nm == "none" || nm == "0":
			enabled = false
		case nm == name:
			enabled = !neg
		}
	}
	return enabled
}

@(private)
hex_digit :: proc(v: u8) -> u8 {
	if v < 10 {
		return '0' + v
	}
	return 'a' + (v - 10)
}

@(private)
keyed_path :: proc(dir: string, key: packages.Fingerprint, suffix: string) -> string {
	n := len(dir) + 1 + 32 + len(suffix)
	buf := make([]u8, n)
	copy(buf[:len(dir)], dir)
	off := len(dir)
	buf[off] = '/'
	off += 1
	for hi in 0 ..< 2 {
		v := key.a if hi == 0 else key.b
		for i_hex in 0 ..< 16 {
			shift := uint((15 - i_hex) * 4)
			buf[off + i_hex] = hex_digit(u8((v >> shift) & 0xf))
		}
		off += 16
	}
	copy(buf[off:], transmute([]u8)suffix)
	return string(buf)
}

@(private)
cache_path :: proc(dir: string, key: packages.Fingerprint) -> string {
	return keyed_path(dir, key, ".bin")
}

@(private)
manifest_path :: proc(dir: string, key: packages.Fingerprint) -> string {
	return keyed_path(dir, key, ".man")
}

@(private)
write_u32_le :: proc(buf: []u8, off: int, v: u32) #no_bounds_check {
	buf[off] = u8(v)
	buf[off + 1] = u8(v >> 8)
	buf[off + 2] = u8(v >> 16)
	buf[off + 3] = u8(v >> 24)
}

@(private)
read_u32_le :: proc(buf: []u8, off: int) -> u32 #no_bounds_check {
	return u32(buf[off]) | (u32(buf[off + 1]) << 8) | (u32(buf[off + 2]) << 16) | (u32(buf[off + 3]) << 24)
}

@(private)
write_u64_le :: proc(buf: []u8, off: int, v: u64) #no_bounds_check {
	for i in 0 ..< 8 {
		buf[off + i] = u8(v >> uint(i * 8))
	}
}

@(private)
read_u64_le :: proc(buf: []u8, off: int) -> u64 #no_bounds_check {
	v := u64(0)
	for i in 0 ..< 8 {
		v |= u64(buf[off + i]) << uint(i * 8)
	}
	return v
}

@(private)
compiler_fingerprint :: proc() -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	packages.fingerprint_add_string(&fp, CACHE_FORMAT_VERSION)
	if meta, ok := fast_stat("/proc/self/exe"); ok {
		packages.fingerprint_add_u64(&fp, meta.size)
		packages.fingerprint_add_u64(&fp, meta.mtime_sec)
		packages.fingerprint_add_u64(&fp, meta.mtime_nsec)
		packages.fingerprint_add_u64(&fp, meta.inode)
	} else {
		packages.fingerprint_add_string(&fp, "no-exe-stat")
		if len(os.args) > 0 {
			packages.fingerprint_add_string(&fp, os.args[0])
		}
	}
	if exe_path, err := os.get_executable_path(context.allocator); err == nil && exe_path != "" {
		packages.fingerprint_add_string(&fp, exe_path)
	}
	// -define:NAME=VALUE changes what #config lowers to, hence the AST and
	// everything checked or emitted from it: it is part of the build identity
	// (cache keys, interface/emission records, daemon socket and session names).
	for d in parser2.config_defines_slice() {
		packages.fingerprint_add_string(&fp, "define")
		packages.fingerprint_add_string(&fp, d.name)
		packages.fingerprint_add_string(&fp, d.value)
	}
	// -integer-division-by-zero changes constant folding and the emitted
	// divide guards, so it is part of the build identity too.
	if checked.int_div_zero_mode != .Trap {
		packages.fingerprint_add_string(&fp, "integer-division-by-zero")
		packages.fingerprint_add_u64(&fp, u64(checked.int_div_zero_mode))
	}
	if checked.no_bounds_check_all {
		packages.fingerprint_add_string(&fp, "no-bounds-check")
		packages.fingerprint_add_u64(&fp, 1)
	}
	// -no-rpath changes only the linked image (the DT_RUNPATH entry), not the
	// emitted code, so without it in the identity a cache hit - the whole
	// program image cache or a daemon spawned by a build without the flag -
	// could serve a binary that still has the default RUNPATH.
	if no_rpath {
		packages.fingerprint_add_string(&fp, "no-rpath")
		packages.fingerprint_add_u64(&fp, 1)
	}
	// -vet turns the deprecated core: import warning into an error: a vet
	// build must never be served by a cache entry or daemon checked without
	// it, or the error is silently skipped (and the reverse would report an
	// error a plain build does not).
	if packages.vet_deprecated_active() {
		packages.fingerprint_add_string(&fp, "vet")
		packages.fingerprint_add_u64(&fp, 1)
	}
	// -no-entry-point drops the checker's main-procedure requirement.
	if no_entry_point {
		packages.fingerprint_add_string(&fp, "no-entry-point")
		packages.fingerprint_add_u64(&fp, 1)
	}
	// -lazy-bodies defers bodies the checker never reaches, so parse errors
	// inside them appear or not depending on the setting (verified: an
	// unreachable imported proc with a broken body checks clean lazily and
	// fails eagerly). lazy_bodies_requested, not lazy_bodies: internal paths
	// force eager parsing without changing what the client asked for. The
	// default (lazy) adds nothing, the eager request partitions.
	if !lazy_bodies_requested {
		packages.fingerprint_add_string(&fp, "eager-bodies")
		packages.fingerprint_add_u64(&fp, 1)
	}
	// -collection:name=dir changes which package an import resolves to, so it
	// changes the program and its diagnostics. Sorted: map order is not
	// stable.
	if len(sandbox.collections) > 0 {
		names := make([dynamic]string, 0, len(sandbox.collections))
		defer delete(names)
		for name in sandbox.collections {
			append(&names, name)
		}
		slice.sort(names[:])
		for name in names {
			packages.fingerprint_add_string(&fp, "collection")
			packages.fingerprint_add_string(&fp, name)
			packages.fingerprint_add_string(&fp, sandbox.collections[name])
		}
	}
	// -sandbox-root: confines what a load may read: a daemon warmed under a
	// wider sandbox must not serve a client with a narrower one (the
	// confinement errors would be skipped). Sorted for stability.
	if sandbox.active {
		roots := make([dynamic]string, 0, len(sandbox.roots))
		defer delete(roots)
		for r in sandbox.roots {
			if r.sandbox {
				append(&roots, r.spelled)
			}
		}
		slice.sort(roots[:])
		packages.fingerprint_add_string(&fp, "sandbox")
		for r in roots {
			packages.fingerprint_add_string(&fp, r)
		}
	}
	return fp
}

@(private)
cache_prepare_context_known :: proc(cc: ^Cache_Context, src_path, text: string, test_mode: bool, compiler_fp: packages.Fingerprint) {
	// Opening the cache is the one place every cache-using process passes
	// through: run the (cheap, gated) collector here. It never touches this
	// process's in-flight entries, which do not exist yet.
	cache_gc_maybe(compiler_fp)
	cc.compiler_fp = compiler_fp
	cc.main_text = text
	cc.context_key = compiler_fp
	flag: [1]u8
	flag[0] = 1 if test_mode else 0
	packages.fingerprint_add_bytes(&cc.context_key, flag[:])
	packages.fingerprint_add_string(&cc.context_key, src_path)
	if abs_path, abs_err := os.get_absolute_path(src_path, context.allocator); abs_err == nil {
		packages.fingerprint_add_string(&cc.context_key, abs_path)
	}
	if root, ok := os.lookup_env("ODIN_ROOT", context.allocator); ok && root != "" {
		packages.fingerprint_add_string(&cc.context_key, "ODIN_ROOT=")
		packages.fingerprint_add_string(&cc.context_key, root)
	}
	cc.main_hash = packages.fingerprint_new()
	packages.fingerprint_add_string(&cc.main_hash, text)
	cc.seed_fp = compiler_fp
	packages.fingerprint_add_bytes(&cc.seed_fp, flag[:])
	packages.fingerprint_add_string(&cc.seed_fp, src_path)
	packages.fingerprint_add_string(&cc.seed_fp, text)
	cc.context_key_base = cc.context_key
}

@(private)
cache_prepare_context :: proc(cc: ^Cache_Context, src_path, text: string, test_mode: bool) {
	cache_prepare_context_known(cc, src_path, text, test_mode, compiler_fingerprint())
}

@(private)
cache_seed_fingerprint :: proc(src_path, text: string, test_mode: bool) -> packages.Fingerprint {
	cc: Cache_Context
	cache_prepare_context(&cc, src_path, text, test_mode)
	return cc.seed_fp
}

@(private)
meta_matches_file :: proc(a, b: File_Meta) -> bool {
	return a.size == b.size && a.mtime_sec == b.mtime_sec && a.mtime_nsec == b.mtime_nsec &&
	       a.ctime_sec == b.ctime_sec && a.ctime_nsec == b.ctime_nsec && a.inode == b.inode
}

@(private)
meta_matches_dir :: proc(a, b: File_Meta) -> bool {
	return a.mtime_sec == b.mtime_sec && a.mtime_nsec == b.mtime_nsec &&
	       a.ctime_sec == b.ctime_sec && a.ctime_nsec == b.ctime_nsec && a.inode == b.inode
}

@(private)
cache_try_load :: proc(cc: ^Cache_Context, key: packages.Fingerprint) -> ([]u8, bool) {
	dir := cache_dir()
	path := cache_path(dir, key)
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return nil, false
	}
	if len(bytes) < CACHE_HEADER_SIZE {
		os.remove(path)
		return nil, false
	}
	magic := [8]u8{'O', 'D', 'I', 'N', 'C', 'C', '0', '2'}
	for i in 0 ..< 8 {
		if bytes[i] != magic[i] {
			os.remove(path)
			return nil, false
		}
	}
	a := read_u64_le(bytes, 8)
	b := read_u64_le(bytes, 16)
	plen := read_u64_le(bytes, 24)
	if a != key.a || b != key.b || plen != u64(len(bytes) - CACHE_HEADER_SIZE) {
		os.remove(path)
		return nil, false
	}
	if len(bytes) == CACHE_HEADER_SIZE {
		return nil, false
	}
	return bytes[CACHE_HEADER_SIZE:], true
}

@(private)
write_image_output :: proc(cc: ^Cache_Context, data: []u8) -> bool {
	// In-place overwrite when possible (see write_image_file): the no-op build
	// this serves rewrites an unchanged multi-MB output, where O_TRUNC costs
	// several ms of block reallocation.
	if !write_image_file(cc.out_path, data) {
		return false
	}
	cc.hit = true
	return true
}

// main_code_identity is the comment-insensitive identity of the main text,
// computed once on demand (the exact content hash is tried first).
@(private)
main_code_identity :: proc(cc: ^Cache_Context) -> (packages.Fingerprint, bool) {
	if !cc.main_code_ok {
		fp, ok := code_identity_text(cc.main_text)
		if !ok {
			return {}, false
		}
		cc.main_code = fp
		cc.main_code_ok = true
	}
	return cc.main_code, true
}

@(private)
manifest_read_meta :: proc(buf: []u8, pos: int) -> (meta: File_Meta) {
	meta = File_Meta{
		size       = read_u64_le(buf, pos),
		mtime_sec  = read_u64_le(buf, pos + 8),
		mtime_nsec = read_u64_le(buf, pos + 16),
		ctime_sec  = read_u64_le(buf, pos + 24),
		ctime_nsec = read_u64_le(buf, pos + 32),
		inode      = read_u64_le(buf, pos + 40),
	}
	return
}

// dir_listing_fp fingerprints a directory's entry names (sorted, every entry,
// not only .odin files): a directory is part of the cached program's identity
// because adding or removing a file there can change what is loaded, and a
// data directory (#load_directory) has no other identity at all. Names, not
// stats: an editor's rename-save updates the directory mtime without changing
// the listing, and that must not invalidate the image.
@(private)
dir_listing_fp :: proc(path: string) -> (packages.Fingerprint, bool) {
	fis, err := os.read_all_directory_by_path(path, context.allocator)
	if err != nil {
		return {}, false
	}
	defer os.file_info_slice_delete(fis, context.allocator)
	names := make([]string, len(fis))
	defer delete(names)
	for fi, i in fis {
		names[i] = fi.name
	}
	slice.sort(names)
	fp := packages.fingerprint_new()
	for n in names {
		packages.fingerprint_add_string(&fp, n)
	}
	return fp, true
}

// manifest_validate checks the manifest for this context and returns the
// content key of the image it describes. The main text and every source file
// are matched by exact content first (a stat match needs no read); a mismatch
// is accepted when the code identity (comments/whitespace ignored) still
// matches. #load targets are always matched by stat: their bytes are baked
// into the image and there is no identity that could tell an irrelevant edit
// from a relevant one. Directories are matched by stat, then by entry-name
// listing.
@(private)
manifest_validate :: proc(cc: ^Cache_Context) -> (packages.Fingerprint, bool) {
	dir := cache_dir()
	path := manifest_path(dir, cc.context_key)
	buf, err := os.read_entire_file(path, context.allocator)
	defer delete(buf)
	if err != nil || len(buf) < MANIFEST_HEADER_SIZE {
		return {}, false
	}
	magic := [8]u8{'O', 'D', 'I', 'N', 'C', 'M', '0', '3'}
	for i in 0 ..< 8 {
		if buf[i] != magic[i] {
			return {}, false
		}
	}
	content_key: packages.Fingerprint
	content_key.a = read_u64_le(buf, 8)
	content_key.b = read_u64_le(buf, 16)
	stored_main := packages.Fingerprint{a = read_u64_le(buf, 24), b = read_u64_le(buf, 32)}
	main_ok := stored_main.a == cc.main_hash.a && stored_main.b == cc.main_hash.b
	if !main_ok {
		stored_main_code := packages.Fingerprint{a = read_u64_le(buf, 40), b = read_u64_le(buf, 48)}
		code, code_ok := main_code_identity(cc)
		main_ok = code_ok && code.a == stored_main_code.a && code.b == stored_main_code.b
		cc.hit_code_identity = main_ok
	}
	if !main_ok {
		return {}, false
	}
	file_count := int(read_u32_le(buf, 56))
	dir_count := int(read_u32_le(buf, 60))
	strict_count := int(read_u32_le(buf, 64))
	pos := MANIFEST_HEADER_SIZE
	for i in 0 ..< file_count {
		if pos + 4 > len(buf) {
			return {}, false
		}
		plen := int(read_u32_le(buf, pos))
		pos += 4
		if plen <= 0 || pos + plen + 48 + 16 > len(buf) {
			return {}, false
		}
		path_str := string(buf[pos:pos + plen])
		pos += plen
		stored := manifest_read_meta(buf, pos)
		pos += 48
		stored_code := packages.Fingerprint{a = read_u64_le(buf, pos), b = read_u64_le(buf, pos + 8)}
		pos += 16
		meta, ok := fast_stat(path_str)
		if ok && meta_matches_file(meta, stored) {
			continue
		}
		// The file changed (or moved): comments and whitespace are the only
		// edits the cached image tolerates.
		code, code_ok := code_identity_file(path_str)
		if !code_ok || code.a != stored_code.a || code.b != stored_code.b {
			return {}, false
		}
		cc.hit_code_identity = true
	}
	for i in 0 ..< dir_count + strict_count {
		if pos + 4 > len(buf) {
			return {}, false
		}
		plen := int(read_u32_le(buf, pos))
		pos += 4
		is_dir := i < dir_count
		if plen <= 0 || pos + plen + 48 + (16 if is_dir else 0) > len(buf) {
			return {}, false
		}
		path_str := string(buf[pos:pos + plen])
		pos += plen
		stored := manifest_read_meta(buf, pos)
		pos += 48
		meta, ok := fast_stat(path_str)
		if is_dir {
			stored_listing := packages.Fingerprint{a = read_u64_le(buf, pos), b = read_u64_le(buf, pos + 8)}
			pos += 16
			if ok && meta_matches_dir(meta, stored) {
				continue
			}
			// The directory moved (an editor's rename-save touches its
			// mtime): the listing decides, not the stat.
			listing, list_ok := dir_listing_fp(path_str)
			if !list_ok || listing.a != stored_listing.a || listing.b != stored_listing.b {
				return {}, false
			}
			continue
		}
		if !ok || !meta_matches_file(meta, stored) {
			return {}, false
		}
	}
	if pos != len(buf) {
		return {}, false
	}
	return content_key, true
}

@(private)
cache_fast_hit :: proc(cc: ^Cache_Context) -> bool {
	dir := cache_dir()
	content_key, ok := manifest_validate(cc)
	if !ok {
		return false
	}
	data, load_ok := cache_try_load(cc, content_key)
	if !load_ok {
		return false
	}
	if !write_image_output(cc, data) {
		return false
	}
	cc.key = content_key
	return true
}

@(private)
cache_precheck :: proc(user_data: rawptr, fp: packages.Fingerprint) -> bool {
	cc := cast(^Cache_Context)user_data
	cc.key = fp
	// The fingerprint alone does not cover #load'ed data files (they are
	// not source imports): vet the hit against the manifest metas, which
	// stat every registered file including load targets, like the
	// fast-hit path does.
	if _, ok := manifest_validate(cc); !ok {
		return false
	}
	data, ok := cache_try_load(cc, fp)
	if !ok {
		return false
	}
	return write_image_output(cc, data)
}

@(private)
cache_store :: proc(key: packages.Fingerprint, image: []u8) -> bool {
	if len(image) == 0 {
		return false
	}
	dir := cache_dir()
	os.make_directory_all(dir)
	path := cache_path(dir, key)
	tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	buf := make([]u8, CACHE_HEADER_SIZE + len(image))
	magic := [8]u8{'O', 'D', 'I', 'N', 'C', 'C', '0', '2'}
	for i in 0 ..< 8 {
		buf[i] = magic[i]
	}
	write_u64_le(buf, 8, key.a)
	write_u64_le(buf, 16, key.b)
	write_u64_le(buf, 24, u64(len(image)))
	copy(buf[CACHE_HEADER_SIZE:], image)
	err := os.write_entire_file(tmp, buf, os.Permissions_Read_All + {.Write_User})
	if err == nil {
		err = os.rename(tmp, path)
	}
	if err != nil {
		os.remove(tmp)
		return false
	}
	return true
}

@(private)
write_meta_entry :: proc(buf: []u8, pos: int, path: string, meta: File_Meta) -> int #no_bounds_check {
	p := pos
	write_u32_le(buf, p, u32(len(path)))
	p += 4
	copy(buf[p:p + len(path)], transmute([]u8)path)
	p += len(path)
	write_u64_le(buf, p, meta.size)
	write_u64_le(buf, p + 8, meta.mtime_sec)
	write_u64_le(buf, p + 16, meta.mtime_nsec)
	write_u64_le(buf, p + 24, meta.ctime_sec)
	write_u64_le(buf, p + 32, meta.ctime_nsec)
	write_u64_le(buf, p + 40, meta.inode)
	p += 48
	return p
}

@(private)
Manifest_Code_Record :: struct {
	path: string,
	meta: File_Meta,
	code: packages.Fingerprint,
}

// manifest_prev_code_records reads the source-file records of the previous
// manifest for this context (path views into the returned buffer plus their
// code identities). manifest_write reuses them for files whose stat is
// unchanged, so a rebuild only tokenizes the files that actually changed.
// Both returned values are empty when there is no readable manifest.
@(private)
manifest_prev_code_records :: proc(context_key: packages.Fingerprint) -> (buf: []u8, records: []Manifest_Code_Record) {
	dir := cache_dir()
	path := manifest_path(dir, context_key)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil || len(data) < MANIFEST_HEADER_SIZE {
		return nil, nil
	}
	magic := [8]u8{'O', 'D', 'I', 'N', 'C', 'M', '0', '3'}
	for i in 0 ..< 8 {
		if data[i] != magic[i] {
			delete(data)
			return nil, nil
		}
	}
	file_count := int(read_u32_le(data, 56))
	if file_count < 0 || file_count > len(data) {
		delete(data)
		return nil, nil
	}
	out := make([]Manifest_Code_Record, file_count)
	pos := MANIFEST_HEADER_SIZE
	for i in 0 ..< file_count {
		if pos + 4 > len(data) {
			delete(out)
			delete(data)
			return nil, nil
		}
		plen := int(read_u32_le(data, pos))
		pos += 4
		if plen <= 0 || pos + plen + 48 + 16 > len(data) {
			delete(out)
			delete(data)
			return nil, nil
		}
		out[i].path = string(data[pos:pos + plen])
		pos += plen
		out[i].meta = manifest_read_meta(data, pos)
		pos += 48
		out[i].code.a = read_u64_le(data, pos)
		out[i].code.b = read_u64_le(data, pos + 8)
		pos += 16
	}
	return data, out
}

@(private)
manifest_write :: proc(context_key: packages.Fingerprint, content_key: packages.Fingerprint, cc: ^Cache_Context, paths: ^packages.Manifest_Paths) {
	if paths == nil {
		return
	}
	main_code, main_code_ok := main_code_identity(cc)
	if !main_code_ok {
		return
	}
	prev_buf, prev_records := manifest_prev_code_records(context_key)
	if len(prev_records) == 0 && cc != nil {
		// The manifest is keyed by the full context key, which the driver
		// extends with a pruning marker (and backend flags): the pruned and
		// unpruned variants of the same program keep separate manifests even
		// though their per-file code identities are identical. Reuse the
		// sibling's records when our own are missing: without this every
		// resumed build re-tokenizes every source file (~90 ms on OLS).
		alt := cc.context_key_base
		if alt == context_key {
			marker := [1]u8{7}
			packages.fingerprint_add_bytes(&alt, marker[:])
		}
		if alt != context_key {
			delete(prev_records)
			delete(prev_buf)
			prev_buf, prev_records = manifest_prev_code_records(alt)
		}
	}
	defer {
		delete(prev_records)
		delete(prev_buf)
	}
	file_count := len(paths.files)
	dir_count := len(paths.dirs)
	strict_count := len(paths.strict)
	file_metas := make([]File_Meta, file_count)
	defer delete(file_metas)
	file_codes := make([]packages.Fingerprint, file_count)
	defer delete(file_codes)
	for path, i in paths.files {
		meta, ok := fast_stat(path)
		if !ok {
			return
		}
		file_metas[i] = meta
		code: packages.Fingerprint
		code_ok := false
		for rec in prev_records {
			if rec.path == path && meta_matches_file(meta, rec.meta) {
				code = rec.code
				code_ok = true
				break
			}
		}
		if !code_ok {
			// The loader already mixed this file's token stream while
			// lexing it for parsing; only files it never lexed (the entry
			// package, excluded files) are tokenized here.
			if id, cached := paths.code_ids[path]; cached {
				code = id
				code_ok = true
			}
		}
		if !code_ok {
			code, code_ok = code_identity_file(path)
			if !code_ok {
				return
			}
		}
		file_codes[i] = code
	}
	dir_metas := make([]File_Meta, dir_count)
	defer delete(dir_metas)
	dir_listings := make([]packages.Fingerprint, dir_count)
	defer delete(dir_listings)
	for path, i in paths.dirs {
		meta, ok := fast_stat(path)
		if !ok {
			return
		}
		dir_metas[i] = meta
		listing, list_ok := dir_listing_fp(path)
		if !list_ok {
			return
		}
		dir_listings[i] = listing
	}
	strict_metas := make([]File_Meta, strict_count)
	defer delete(strict_metas)
	for path, i in paths.strict {
		meta, ok := fast_stat(path)
		if !ok {
			return
		}
		strict_metas[i] = meta
	}
	total := MANIFEST_HEADER_SIZE
	for path in paths.files {
		total += 4 + len(path) + 48 + 16
	}
	for path in paths.dirs {
		total += 4 + len(path) + 48 + 16
	}
	for path in paths.strict {
		total += 4 + len(path) + 48
	}
	buf := make([]u8, total)
	magic := [8]u8{'O', 'D', 'I', 'N', 'C', 'M', '0', '3'}
	for i in 0 ..< 8 {
		buf[i] = magic[i]
	}
	write_u64_le(buf, 8, content_key.a)
	write_u64_le(buf, 16, content_key.b)
	write_u64_le(buf, 24, cc.main_hash.a)
	write_u64_le(buf, 32, cc.main_hash.b)
	write_u64_le(buf, 40, main_code.a)
	write_u64_le(buf, 48, main_code.b)
	write_u32_le(buf, 56, u32(file_count))
	write_u32_le(buf, 60, u32(dir_count))
	write_u32_le(buf, 64, u32(strict_count))
	pos := MANIFEST_HEADER_SIZE
	for path, i in paths.files {
		pos = write_meta_entry(buf, pos, path, file_metas[i])
		write_u64_le(buf, pos, file_codes[i].a)
		write_u64_le(buf, pos + 8, file_codes[i].b)
		pos += 16
	}
	for path, i in paths.dirs {
		pos = write_meta_entry(buf, pos, path, dir_metas[i])
		write_u64_le(buf, pos, dir_listings[i].a)
		write_u64_le(buf, pos + 8, dir_listings[i].b)
		pos += 16
	}
	for path, i in paths.strict {
		pos = write_meta_entry(buf, pos, path, strict_metas[i])
	}
	dir := cache_dir()
	os.make_directory_all(dir)
	path := manifest_path(dir, context_key)
	tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	err := os.write_entire_file(tmp, buf, os.Permissions_Read_All + {.Write_User})
	if err == nil {
		err = os.rename(tmp, path)
	}
	if err != nil {
		os.remove(tmp)
	}
}

@(private)
cache_write_manifest :: proc(cc: ^Cache_Context, paths: ^packages.Manifest_Paths) {
	manifest_write(cc.context_key, cc.key, cc, paths)
}
