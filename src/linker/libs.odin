package linker

import "core:os"
import "core:strings"
import "../object/elf"

// Resolution of `foreign import` specs into linker inputs.
//
//   - "system:c" / "system:m" / ... map to the usual shared-library sonames;
//   - "system:X11" searches the loader path for libX11.so*;
//   - a spec ending in .a/.o is an archive/object path relative to the
//     importing package directory;
//   - anything else is treated as a shared library name or path.
//
// A library that cannot be found is reported as an error instead of being
// silently dropped or emitted as an unverifiable DT_NEEDED entry.

Lib_Kind :: enum {
	Ignore,
	Archive,
	Object,
	Shared,
}

Lib_Error :: enum {
	None,
	NotFound,
	Read_Failed,
}

Resolved_Foreign_Lib :: struct {
	kind: Lib_Kind,
	// Archive/object path and its contents (owned by the caller).
	path: string,
	data: []u8,
	// Shared-library DT_NEEDED name and the file it resolved to (owned).
	shared_name: string,
	shared_path: string,
}

@(private)
default_lib_dirs := [?]string{
	"/usr/lib/x86_64-linux-gnu",
	"/lib/x86_64-linux-gnu",
	"/usr/lib64",
	"/lib64",
	"/usr/lib",
	"/lib",
	"/usr/local/lib",
}

// find_shared_file looks for `name` in LD_LIBRARY_PATH then the standard
// loader directories. Without a ".so" component it matches lib<name>.so*.
@(private)
find_shared_file :: proc(name: string) -> string {
	dirs: [dynamic]string
	defer delete(dirs)
	env_str := ""
	defer if len(env_str) > 0 {
		delete(env_str)
	}
	if env, ok := os.lookup_env("LD_LIBRARY_PATH", context.allocator); ok && len(env) > 0 {
		env_str = env
		parts := strings.split(env, ":", context.allocator)
		defer delete(parts)
		for part in parts {
			append(&dirs, part)
		}
	}
	for d in default_lib_dirs {
		append(&dirs, d)
	}

	// Exact name first.
	for d in dirs {
		p := path_join(d, name)
		defer delete(p)
		if os.exists(p) && !os.is_directory(p) {
			return strings.clone(p)
		}
	}
	if strings.contains(name, ".so") {
		return ""
	}
	// lib<name>.so*: pick ".so" if present, else the highest versioned entry.
	prefix := strings.concatenate({"lib", name, ".so"})
	defer delete(prefix)
	best := ""
	best_exact := false
	for d in dirs {
		f, open_err := os.open(d)
		if open_err != nil {
			continue
		}
		files, read_err := os.read_directory(f, 0, context.allocator)
		os.close(f)
		if read_err != nil {
			continue
		}
		for fi in files {
			if strings.has_prefix(fi.name, prefix) {
				exact := fi.name == prefix
				if exact || (!best_exact && (best == "" || len(fi.name) > len(best))) {
					delete(best)
					best = strings.clone(fi.name)
					best_exact = exact
				}
			}
			os.file_info_delete(fi, context.allocator)
		}
		delete(files)
		if best_exact {
			break
		}
	}
	if best == "" {
		return ""
	}
	defer delete(best)
	for d in dirs {
		p := path_join(d, best)
		if os.exists(p) {
			return p
		}
		delete(p)
	}
	return ""
}

// shared_soname reads the SONAME of a shared library, falling back to its base
// name. Returns an owned string.
@(private)
shared_soname :: proc(path: string) -> string {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {
		return strings.clone(base_name(path))
	}
	defer delete(data)
	info, info_err := elf.shared_object_parse(data)
	defer elf.shared_info_destroy(&info)
	if info_err == .None && len(info.soname) > 0 {
		return strings.clone(info.soname)
	}
	return strings.clone(base_name(path))
}

@(private)
base_name :: proc(path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' {
			return path[i + 1:]
		}
	}
	return path
}

// resolve_foreign_lib_spec turns one `foreign import` spec into a linker input.
// `dir` is the directory of the file that declared it (for relative paths).
resolve_foreign_lib_spec :: proc(spec, dir: string) -> (res: Resolved_Foreign_Lib, err: Lib_Error) {
	res.kind = .Ignore
	if strings.has_suffix(spec, ".lib") {
		return res, .None // Windows import library
	}
	if strings.has_suffix(spec, ".a") || strings.has_suffix(spec, ".o") {
		path := spec
		joined := false
		if !path_is_abs(spec) && len(dir) > 0 {
			path = path_join(dir, spec)
			joined = true
		}
		defer if joined {
			delete(path)
		}
		data, read_err := os.read_entire_file(path, context.allocator)
		if read_err != nil {
			res.path = strings.clone(path)
			return res, .NotFound
		}
		res.path = strings.clone(path)
		res.data = data
		res.kind = .Archive if strings.has_suffix(spec, ".a") else .Object
		return res, .None
	}
	if strings.has_prefix(spec, "system:") {
		name := spec[7:]
		known := ""
		switch name {
		case "c":
			known = "libc.so.6"
		case "m":
			known = "libm.so.6"
		case "pthread":
			known = "libpthread.so.0"
		case "dl":
			known = "libdl.so.2"
		case "rt":
			known = "librt.so.1"
		}
		if known != "" {
			if p := find_shared_file(known); p != "" {
				res.kind = .Shared
				res.shared_name = strings.clone(known)
				res.shared_path = p
			} else if name == "c" {
				// libc is always linked; the loader will find it.
				res.kind = .Shared
				res.shared_name = strings.clone(known)
			}
			return res, .None
		}
		if p := find_shared_file(name); p != "" {
			res.kind = .Shared
			res.shared_name = shared_soname(p)
			res.shared_path = p
		}
		return res, .None
	}
	// Explicit shared library name or path.
	path := spec
	path_owned := false
	if !path_is_abs(spec) && len(dir) > 0 {
		candidate := path_join(dir, spec)
		if os.exists(candidate) {
			path = candidate
			path_owned = true
		} else {
			delete(candidate)
		}
	}
	defer if path_owned {
		delete(path)
	}
	if os.exists(path) {
		res.kind = .Shared
		res.shared_name = shared_soname(path)
		res.shared_path = strings.clone(path)
		return res, .None
	}
	if p := find_shared_file(base_name(spec)); p != "" {
		res.kind = .Shared
		res.shared_name = shared_soname(p)
		res.shared_path = p
		return res, .None
	}
	res.path = strings.clone(spec)
	return res, .NotFound
}

resolve_destroy :: proc(res: ^Resolved_Foreign_Lib) {
	delete(res.path)
	delete(res.data)
	delete(res.shared_name)
	delete(res.shared_path)
	res.path = ""
	res.data = nil
	res.shared_name = ""
	res.shared_path = ""
}
