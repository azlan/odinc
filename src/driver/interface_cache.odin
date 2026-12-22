// Per-package interface store (docs/export_data_design.md, S4).
//
// Interfaces are content-addressed: one blob per package key, where the key is
//     H(compiler fingerprint,
//       package index,
//       package content fingerprint,
//       interface keys of the package's direct imports)
// so a change to one package invalidates it and everything that imports it,
// and nothing else. The package index is part of the key because an interface
// stores flattened names ("__pkgN$"), which are only meaningful for the same
// discovery order. Loading and saving are on by default whenever the disk cache
// is enabled (ODINC_NO_CACHE unset; ODINC_CACHE without "iface" opts out).
// Only the check driver consumes them: builds need procedure bodies. Any
// failure is a miss and the normal check path runs.
//
// Beside each blob the store keeps a per-package *manifest* (keyed by the
// resolved package path, not by content) with the file stats, content
// fingerprint, dependency paths, symbol table and package name of the run that
// produced the interface. Discovery validates it with one stat per file (the
// same trust model as the whole-program cache manifest), which lets a package
// be served from its interface without being read, scanned or parsed at all.

package driver

import "core:fmt"
import "core:os"
import "core:slice"
import "../packages"
import "../types"
import "../sema"
import "../checked"

@(private)
INTERFACE_CACHE_FORMAT :: "odinc-iface-v2"

@(private)
IFACE_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'I', 'F', '0', '2'}

@(private)
IFACE_HEADER_SIZE :: 32

@(private)
interface_cache_enabled :: proc() -> bool {
	// The interface path is pure cache with a source retry, and only `check`
	// consults it. ODINC_CACHE disables it with "-iface" (or by not listing it).
	return cache_feature_enabled(.Iface)
}

// build_iface_enabled is the "build_iface" ODINC_CACHE feature: use the
// interface store to prune packages while building too. On by default
// (ODINC_CACHE=all,-build_iface opts out, ODINC_NO_CACHE still disables
// everything): with the interface and package emission stores warm, a pruned
// build of bst/hello checks in ~45 ms instead of ~110 and completes without a
// retry. An attempt that cannot replay every procedure of a pruned package
// falls back to one full build, never a loop.
build_iface_enabled :: proc() -> bool {
	return cache_feature_enabled(.Build_Iface)
}

// interface_keys derives one key per loaded package (index 0 is the main
// package, which is never stored). Dependencies are resolved first; a package
// left in an import cycle simply gets a zero key and never hits.
@(private)
interface_keys :: proc(loaded: ^packages.Loaded, compiler_fp: packages.Fingerprint) -> []packages.Fingerprint {
	n := len(loaded.packages)
	keys := make([]packages.Fingerprint, n)
	done := make([]bool, n)
	defer delete(done)
	for _ in 0 ..< n {
		progress := false
		for i in 0 ..< n {
			if done[i] {
				continue
			}
			ready := true
			for d in loaded.packages[i].deps {
				if d < 0 || d >= n || !done[d] {
					ready = false
					break
				}
			}
			if !ready {
				continue
			}
			key := compiler_fp
			packages.fingerprint_add_string(&key, INTERFACE_CACHE_FORMAT)
			// Flattened names embed the package index ("__pkgN$"), so an
			// interface is only reusable at the same index.
			packages.fingerprint_add_u64(&key, u64(i))
			packages.fingerprint_add_u64(&key, loaded.packages[i].fp.a)
			packages.fingerprint_add_u64(&key, loaded.packages[i].fp.b)
			for d in loaded.packages[i].deps {
				packages.fingerprint_add_u64(&key, keys[d].a)
				packages.fingerprint_add_u64(&key, keys[d].b)
			}
			keys[i] = key
			done[i] = true
			progress = true
		}
		if !progress {
			break
		}
	}
	return keys
}

@(private)
iface_path :: proc(dir: string, key: packages.Fingerprint) -> string {
	sub := fmt.aprintf("%s/iface", dir)
	defer delete(sub)
	return keyed_path(sub, key, ".bin")
}

// Interface_Load owns the blob buffers: the interface payloads point into
// them, so the load must outlive the sema.check call.
Interface_Load :: struct {
	buffers:    [dynamic][]u8,
	interfaces: sema.Package_Interfaces,
	keys:       []packages.Fingerprint,
	hits:       int,
}

interface_load_destroy :: proc(l: ^Interface_Load) {
	for b in l.buffers {
		delete(b)
	}
	delete(l.buffers)
	delete(l.interfaces.by_package)
	delete(l.interfaces.skipped)
	delete(l.interfaces.pruned_names)
	delete(l.keys)
	l^ = {}
}

// interface_collect_pruned_names records every top-level name declared by a
// skipped package, from its manifest symbol table. The checker uses it to
// tell a real builtin use from a declaration the interface payload did not
// carry: an unresolved call to one of these names must mark the interface
// incomplete (retry from source), never be lowered as a builtin.
interface_collect_pruned_names :: proc(ifaces: ^sema.Package_Interfaces, loaded: ^packages.Loaded) {
	for p, i in loaded.packages {
		if i == 0 || !p.skipped {
			continue
		}
		if ifaces.pruned_names == nil {
			ifaces.pruned_names = make(map[string]bool, 64)
		}
		for s in p.symbols {
			// Scoped (file-private) symbols are keyed "name\x01file": the base
			// name is what a call site can spell.
			key := s.key
			for j in 0 ..< len(key) {
				if key[j] == 1 {
					key = key[:j]
					break
				}
			}
			ifaces.pruned_names[key] = true
		}
	}
}

@(private)
interface_try_load :: proc(dir: string, key: packages.Fingerprint) -> ([]u8, bool) {
	path := iface_path(dir, key)
	defer delete(path)
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return nil, false
	}
	if len(bytes) < IFACE_HEADER_SIZE {
		delete(bytes)
		return nil, false
	}
	magic := IFACE_MAGIC
	for i in 0 ..< 8 {
		if bytes[i] != magic[i] {
			delete(bytes)
			return nil, false
		}
	}
	a := read_u64_le(bytes, 8)
	b := read_u64_le(bytes, 16)
	plen := read_u64_le(bytes, 24)
	if a != key.a || b != key.b || plen != u64(len(bytes) - IFACE_HEADER_SIZE) {
		delete(bytes)
		return nil, false
	}
	return bytes, true
}

// interface_load reads every package interface whose key is present. Missing
// entries are simply not included, so sema falls back per package.
interface_load :: proc(keys: []packages.Fingerprint) -> Interface_Load {
	l: Interface_Load
	l.keys = keys
	l.interfaces.by_package = make(map[int][]u8)
	dir := cache_dir()
	for key, i in keys {
		if i == 0 {
			continue
		}
		if bytes, ok := interface_try_load(dir, key); ok {
			l.interfaces.by_package[i] = bytes[IFACE_HEADER_SIZE:]
			append(&l.buffers, bytes)
			l.hits += 1
		}
	}
	return l
}

// interface_save stores the interface of every imported package that is not
// already present. Returns the number of newly stored interfaces.
interface_save :: proc(keys: []packages.Fingerprint, program: ^checked.Program) -> int {
	dir := cache_dir()
	saved := 0
	origins := types.origin_map(&program.types)
	defer delete(origins)
	for key, i in keys {
		if i == 0 || i >= len(origins) {
			continue
		}
		// Any node of this package means it has a type interface to store.
		has_types := false
		for o in origins {
			if o == i {
				has_types = true
				break
			}
		}
		if !has_types {
			continue
		}
		path := iface_path(dir, key)
		defer delete(path)
		if os.exists(path) {
			continue
		}
		keep := types.package_interface_nodes(&program.types, i, true)
		decls := sema.interface_decls_capture(program, i, keep)
		roots := sema.interface_decls_type_roots(&decls)
		// A package's aliases may name types declared elsewhere
		// (`mem.Raw_Map :: runtime.Raw_Map`). The name map only writes an
		// alias entry whose target is in the selection, so the targets of the
		// package's own aliases are roots too; otherwise the alias is dropped
		// and a pruned importer cannot resolve the name.
		for alias_name, alias_target in program.types.aliases {
			if ap := types.package_index_of_name(alias_name); ap < 0 || ap == i {
				append(&roots, alias_target)
			}
		}
		types.package_interface_close_over(&program.types, keep, roots[:])
		delete(roots)
		enums := interface_enums(program)
		data, err := types.interface_export(&program.types, keep, enums, &decls, i)
		types.interface_decls_destroy(&decls)
		delete(keep)
		for &e in enums {
			// Enum member names are borrowed from the checked program.
			delete(e.members)
		}
		delete(enums)
		if err != types.Export_Error.None {
			continue
		}
		defer delete(data)
		sub := fmt.aprintf("%s/iface", dir)
		defer delete(sub)
		os.make_directory_all(sub)
		buf := make([]u8, IFACE_HEADER_SIZE + len(data))
		magic := IFACE_MAGIC
		for j in 0 ..< 8 {
			buf[j] = magic[j]
		}
		write_u64_le(buf, 8, key.a)
		write_u64_le(buf, 16, key.b)
		write_u64_le(buf, 24, u64(len(data)))
		copy(buf[IFACE_HEADER_SIZE:], data)
		tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
		defer delete(tmp)
		werr := os.write_entire_file(tmp, buf, os.Permissions_Read_All + {.Write_User})
		if werr == nil {
			werr = os.rename(tmp, path)
		}
		if werr != nil {
			os.remove(tmp)
			delete(buf)
			continue
		}
		delete(buf)
		saved += 1
	}
	return saved
}

// interface_enums extracts the enum member lists the interface needs
// (borrowing the names from the checked program).
@(private)
interface_enums :: proc(program: ^checked.Program) -> []types.Interface_Enum {
	out := make([dynamic]types.Interface_Enum, 0, len(program.enum_names) + len(program.types.anon_enum_members))
	for enum_id, names in program.enum_names {
		values := program.enum_values[enum_id]
		members := make([]types.Anon_Enum_Member, len(names))
		for n, i in names {
			members[i] = types.Anon_Enum_Member{name = n, value = values[i]}
		}
		append(&out, types.Interface_Enum{id = types.ID(enum_id), members = members})
	}
	// Inline anonymous enums (a struct field `layout: enum u8 { ... }`, a
	// bit_set's element enum) have no entry in enum_names: their members live
	// in the table's anon_enum_members only. They are part of the enum payload
	// too, or a pruned importer materializes the type without its members.
	for enum_id, amembers in program.types.anon_enum_members {
		if _, exists := program.enum_names[int(enum_id)]; exists {
			continue
		}
		members := make([]types.Anon_Enum_Member, len(amembers))
		copy(members, amembers)
		append(&out, types.Interface_Enum{id = enum_id, members = members})
	}
	return out[:]
}

// ---------------------------------------------------------------------------
// Per-package manifest: lets discovery skip read/scan/parse of a package
// ---------------------------------------------------------------------------
//
// One file per resolved package path, validated by stat exactly like the
// whole-program cache manifest. It carries everything a later process needs
// to re-establish the package without reading its source: content
// fingerprint, dependency paths, symbol table and package name. The interface
// blob itself stays content-addressed and is loaded separately.

@(private)
IFACE_MANIFEST_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'I', 'F', 'M', '1'}

@(private)
IFACE_MANIFEST_VERSION :: u32(1)

@(private)
Interface_Manifest :: struct {
	// Owned file contents; every string below aliases it.
	buf:           []u8,
	name:          string,
	fp:            packages.Fingerprint,
	needs_runtime: bool,
	deps:          []packages.Prune_Dep,
	symbols:       []packages.Prune_Symbol,
	files:         []string,
}

@(private)
Interface_Pruner :: struct {
	// Cache directory (borrowed).
	dir:         string,
	compiler_fp: packages.Fingerprint,
	// Manifests validated during this run; their buffers must stay alive while
	// load_program uses the returned strings.
	entries: [dynamic]^Interface_Manifest,
}

@(private)
interface_pruner_destroy :: proc(p: ^Interface_Pruner) {
	for m in p.entries {
		delete(m.buf)
		delete(m.deps)
		delete(m.symbols)
		delete(m.files)
		free(m)
	}
	delete(p.entries)
	p.entries = nil
}

@(private)
Man_Reader :: struct {
	buf: []u8,
	pos: int,
	ok:  bool,
}

@(private)
mr_need :: proc(r: ^Man_Reader, n: int) -> bool {
	if !r.ok || n < 0 || r.pos + n > len(r.buf) {
		r.ok = false
		return false
	}
	return true
}

@(private)
mr_u8 :: proc(r: ^Man_Reader) -> u8 {
	if !mr_need(r, 1) { return 0 }
	v := r.buf[r.pos]
	r.pos += 1
	return v
}

@(private)
mr_u32 :: proc(r: ^Man_Reader) -> u32 {
	if !mr_need(r, 4) { return 0 }
	v := read_u32_le(r.buf, r.pos)
	r.pos += 4
	return v
}

@(private)
mr_u64 :: proc(r: ^Man_Reader) -> u64 {
	if !mr_need(r, 8) { return 0 }
	v := read_u64_le(r.buf, r.pos)
	r.pos += 8
	return v
}

@(private)
mr_string :: proc(r: ^Man_Reader) -> string {
	n := int(mr_u32(r))
	if !mr_need(r, n) { return "" }
	s := string(r.buf[r.pos:r.pos + n])
	r.pos += n
	return s
}

@(private)
mr_meta :: proc(r: ^Man_Reader) -> File_Meta {
	m: File_Meta
	m.size = mr_u64(r)
	m.mtime_sec = mr_u64(r)
	m.mtime_nsec = mr_u64(r)
	m.ctime_sec = mr_u64(r)
	m.ctime_nsec = mr_u64(r)
	m.inode = mr_u64(r)
	return m
}

@(private)
mw_u8 :: proc(w: ^[dynamic]u8, v: u8) {
	append(w, v)
}

@(private)
mw_u32 :: proc(w: ^[dynamic]u8, v: u32) {
	for i in 0 ..< 4 {
		append(w, u8(v >> uint(i * 8)))
	}
}

@(private)
mw_u64 :: proc(w: ^[dynamic]u8, v: u64) {
	for i in 0 ..< 8 {
		append(w, u8(v >> uint(i * 8)))
	}
}

@(private)
mw_string :: proc(w: ^[dynamic]u8, s: string) {
	mw_u32(w, u32(len(s)))
	for b in transmute([]u8)s {
		append(w, b)
	}
}

@(private)
mw_meta :: proc(w: ^[dynamic]u8, m: File_Meta) {
	mw_u64(w, m.size)
	mw_u64(w, m.mtime_sec)
	mw_u64(w, m.mtime_nsec)
	mw_u64(w, m.ctime_sec)
	mw_u64(w, m.ctime_nsec)
	mw_u64(w, m.inode)
}

@(private)
interface_manifest_path :: proc(dir: string, package_path: string) -> string {
	fp := packages.fingerprint_new()
	packages.fingerprint_add_string(&fp, package_path)
	sub := fmt.aprintf("%s/iface/m", dir)
	defer delete(sub)
	return keyed_path(sub, fp, ".man")
}

// interface_manifest_write stores one package's manifest. Called after a
// successful check, only for packages whose interface can stand alone.
interface_manifest_write :: proc(dir: string, compiler_fp: packages.Fingerprint, index: int, lp: ^packages.Loaded_Package) -> bool {
	w: [dynamic]u8
	defer delete(w)
	for b in IFACE_MANIFEST_MAGIC {
		append(&w, b)
	}
	mw_u32(&w, IFACE_MANIFEST_VERSION)
	mw_u32(&w, u32(index))
	mw_u64(&w, compiler_fp.a)
	mw_u64(&w, compiler_fp.b)
	mw_string(&w, lp.path)
	mw_string(&w, lp.name)
	mw_u64(&w, lp.fp.a)
	mw_u64(&w, lp.fp.b)
	mw_u8(&w, 1 if lp.needs_runtime else 0)
	mw_u32(&w, u32(len(lp.dep_info)))
	for d in lp.dep_info {
		mw_string(&w, d.alias)
		mw_string(&w, d.path)
		mw_string(&w, d.dir)
	}
	mw_u32(&w, u32(len(lp.files)))
	for f in lp.files {
		meta, meta_ok := fast_stat(f)
		if !meta_ok {
			return false
		}
		mw_string(&w, f)
		mw_meta(&w, meta)
	}
	syms := make([]packages.Prune_Symbol, len(lp.symbols))
	defer delete(syms)
	copy(syms, lp.symbols[:])
	slice.sort_by(syms, proc(a, b: packages.Prune_Symbol) -> bool { return a.key < b.key })
	mw_u32(&w, u32(len(syms)))
	for s in syms {
		mw_string(&w, s.key)
		mw_string(&w, s.mangled)
	}
	sub := fmt.aprintf("%s/iface/m", dir)
	defer delete(sub)
	os.make_directory_all(sub)
	path := interface_manifest_path(dir, lp.path)
	defer delete(path)
	if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" {
		fmt.eprintfln("iface manifest write: %q -> %s", lp.path, path)
	}
	tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	defer delete(tmp)
	if err := os.write_entire_file(tmp, w[:], os.Permissions_Read_All + {.Write_User}); err != nil {
		return false
	}
	if err := os.rename(tmp, path); err != nil {
		os.remove(tmp)
		return false
	}
	return true
}

// interface_manifest_load reads and stat-validates the manifest for one
// package. files is the candidate .odin file list just resolved from the
// directory; a mismatch (added/removed file) invalidates the entry.
@(private)
interface_manifest_load :: proc(p: ^Interface_Pruner, index: int, package_path: string, files: []string) -> (^Interface_Manifest, bool) {
	dbg := false
	if v, ok := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); ok && v != "" && v != "0" {
		dbg = true
	}
	path := interface_manifest_path(p.dir, package_path)
	defer delete(path)
	buf, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return nil, false
	}
	fail :: proc(dbg: bool, package_path, why: string) {
		if dbg {
			fmt.eprintfln("iface prune: reject %s: %s", package_path, why)
		}
	}
	m := new(Interface_Manifest)
	m.buf = buf
	r := Man_Reader{buf = buf, ok = true}
	magic := IFACE_MANIFEST_MAGIC
	for i in 0 ..< 8 {
		if mr_u8(&r) != magic[i] {
			r.ok = false
		}
	}
	if mr_u32(&r) != IFACE_MANIFEST_VERSION {
		r.ok = false
		fail(dbg, package_path, "version")
	}
	if int(mr_u32(&r)) != index {
		r.ok = false
		fail(dbg, package_path, "package index")
	}
	if mr_u64(&r) != p.compiler_fp.a || mr_u64(&r) != p.compiler_fp.b {
		r.ok = false
		fail(dbg, package_path, "compiler fingerprint")
	}
	if mr_string(&r) != package_path {
		r.ok = false
	}
	m.name = mr_string(&r)
	m.fp.a = mr_u64(&r)
	m.fp.b = mr_u64(&r)
	m.needs_runtime = mr_u8(&r) != 0
	n_deps := int(mr_u32(&r))
	if n_deps < 0 || n_deps > len(buf) {
		r.ok = false
	}
	if r.ok {
		deps := make([]packages.Prune_Dep, n_deps)
		for i in 0 ..< n_deps {
			deps[i].alias = mr_string(&r)
			deps[i].path = mr_string(&r)
			deps[i].dir = mr_string(&r)
		}
		m.deps = deps
	}
	n_files := int(mr_u32(&r))
	if r.ok && (n_files < 0 || n_files != len(files)) {
		r.ok = false
		fail(dbg, package_path, "file count")
	}
	if r.ok {
		m.files = make([]string, n_files)
	}
	for i in 0 ..< n_files {
		if !r.ok {
			break
		}
		stored_path := mr_string(&r)
		stored_meta := mr_meta(&r)
		if !r.ok {
			break
		}
		if stored_path != files[i] {
			r.ok = false
			break
		}
		meta, meta_ok := fast_stat(stored_path)
		if !meta_ok || !meta_matches_file(meta, stored_meta) {
			r.ok = false
			fail(dbg, package_path, "file stat")
			break
		}
		m.files[i] = stored_path
	}
	n_symbols := int(mr_u32(&r))
	if n_symbols < 0 || n_symbols > len(buf) {
		r.ok = false
	}
	if r.ok {
		syms := make([]packages.Prune_Symbol, n_symbols)
		for i in 0 ..< n_symbols {
			syms[i].key = mr_string(&r)
			syms[i].mangled = mr_string(&r)
		}
		m.symbols = syms
	}
	if !r.ok || r.pos != len(buf) {
		delete(m.deps)
		delete(m.symbols)
		delete(m.files)
		delete(m.buf)
		free(m)
		return nil, false
	}
	return m, true
}

// interface_prune_try is the packages.Package_Pruner callback: on a validated
// manifest the package is served from its interface and its files are never
// read.
@(private)
interface_prune_try :: proc(user_data: rawptr, index: int, path: string, files: []string) -> (packages.Prune_Package, bool) {
	p := cast(^Interface_Pruner)user_data
	m, ok := interface_manifest_load(p, index, path, files)
	if !ok {
		if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" {
			mpath := interface_manifest_path(p.dir, path)
			fmt.eprintfln("iface prune: no manifest for %s (index %d, dir %q, path %s, exists=%v)", path, index, p.dir, mpath, os.exists(mpath))
			delete(mpath)
		}
		return {}, false
	}
	append(&p.entries, m)
	return packages.Prune_Package{
		name          = m.name,
		fp            = m.fp,
		needs_runtime = m.needs_runtime,
		deps          = m.deps,
		symbols       = m.symbols,
	}, true
}
