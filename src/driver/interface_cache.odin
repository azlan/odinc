// Per-package interface store (docs/export_data_design.md, S4).
//
// Interfaces are content-addressed: one blob per package key, where the key is
//     H(compiler fingerprint,
//       package content fingerprint,
//       interface keys of the package's direct imports)
// so a change to one package invalidates it and everything that imports it,
// and nothing else. Loading and saving are off by default
// (ODINC_INTERFACE_CACHE=1 enables them in cache-enabled builds); any failure
// is a miss and the normal check path runs.

package driver

import "core:fmt"
import "core:os"
import "../packages"
import "../types"
import "../sema"
import "../checked"

@(private)
INTERFACE_CACHE_FORMAT :: "odinc-iface-v1"

@(private)
IFACE_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'I', 'F', '0', '2'}

@(private)
IFACE_HEADER_SIZE :: 32

@(private)
interface_cache_enabled :: proc() -> bool {
	if cache_disabled() {
		return false
	}
	if v, ok := os.lookup_env("ODINC_INTERFACE_CACHE", context.allocator); ok && v != "" && v != "0" {
		return true
	}
	return false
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
	delete(l.keys)
	l^ = {}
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
	out := make([dynamic]types.Interface_Enum, 0, len(program.enum_names))
	for enum_id, names in program.enum_names {
		values := program.enum_values[enum_id]
		members := make([]types.Anon_Enum_Member, len(names))
		for n, i in names {
			members[i] = types.Anon_Enum_Member{name = n, value = values[i]}
		}
		append(&out, types.Interface_Enum{id = types.ID(enum_id), members = members})
	}
	return out[:]
}
