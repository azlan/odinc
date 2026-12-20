// Path confinement for -sandbox-root and library collections.
//
// The official driver resolves every path a source file names (#load,
// #exists, #load_directory, foreign imports, package imports) and, when
// -sandbox-root is given, requires the resolved path to stay inside one of
// the sandbox roots (or inside the collection it was named through). This
// package holds that configuration and the resolution/probe logic, shared by
// the driver, the package loader and the checker.
//
// The official implementation confines by walking the path one component at a
// time with openat2/O_NOFOLLOW. This one canonicalizes with realpath instead:
// the resolved path is compared against the roots' spelled and real paths.
// Both reject escapes through '..' and through symlinks; realpath is not
// race-free, which the official openat walk is, but a compiler's reads are
// not an adversarial setting.
package sandbox

import "core:os"
import "core:strings"

import "../diag"

// Scope of a path probe: which non-sandbox roots are eligible. Sandbox roots
// are always eligible.
SCOPE_SANDBOX :: -1
SCOPE_ANY :: -2

Root :: struct {
	// Path as spelled on the command line (absolute, lexical).
	spelled: string,
	// The same path with symlinks resolved.
	real: string,
	sandbox: bool,
	// Collection name for non-sandbox roots ("" for -sandbox-root).
	collection: string,
}

roots: [dynamic]Root
// -collection:name=dir entries (the builtin core/base/vendor collections are
// resolved against ODIN_ROOT on demand).
collections: map[string]string
// At least one -sandbox-root was given.
active: bool

// absolute_lexical makes a path absolute and cleans it without resolving
// symlinks.
absolute_lexical :: proc(path: string) -> (string, bool) {
	if os.is_absolute_path(path) {
		cleaned, cerr := os.clean_path(path, context.allocator)
		return cleaned, cerr == nil
	}
	cwd, err := os.get_working_directory(context.allocator)
	if err != nil {
		return "", false
	}
	defer delete(cwd)
	joined, jerr := os.join_path({cwd, path}, context.allocator)
	if jerr != nil {
		return "", false
	}
	defer delete(joined)
	cleaned, cerr := os.clean_path(joined, context.allocator)
	return cleaned, cerr == nil
}

// canonical resolves '.', '..' and symlinks. A path that does not exist is
// resolved through its deepest existing ancestor, with the remainder appended
// lexically (the official probe also checks confinement of missing paths).
canonical :: proc(path: string) -> (string, bool) {
	if full, err := os.get_absolute_path(path, context.allocator); err == nil && len(full) > 0 {
		return full, true
	}
	rest: [dynamic]string
	defer delete(rest)
	p := path
	for {
		dir := os.dir(p)
		base := os.base(p)
		if dir == "" || dir == p {
			break
		}
		append(&rest, base)
		p = dir
		if full, err := os.get_absolute_path(p, context.allocator); err == nil && len(full) > 0 {
			out := full
			for i := len(rest) - 1; i >= 0; i -= 1 {
				joined, jerr := os.join_path({out, rest[i]}, context.allocator)
				delete(out)
				if jerr != nil {
					return "", false
				}
				out = joined
			}
			cleaned, cerr := os.clean_path(out, context.allocator)
			delete(out)
			if cerr != nil {
				return "", false
			}
			return cleaned, true
		}
	}
	return "", false
}

// collection_path finds a library collection: a -collection:name=dir first,
// then core/base/vendor under ODIN_ROOT.
collection_path :: proc(name: string) -> (string, bool) {
	if p, ok := collections[name]; ok {
		return p, true
	}
	root, root_ok := os.lookup_env("ODIN_ROOT", context.allocator)
	if !root_ok || root == "" {
		return "", false
	}
	switch name {
	case "core", "base", "vendor":
		joined, err := os.join_path({root, name}, context.allocator)
		if err != nil {
			return "", false
		}
		return joined, true
	}
	return "", false
}

// add_sandbox_root registers one -sandbox-root. The directory must exist.
add_sandbox_root :: proc(dir: string) -> (ok: bool) {
	spelled, s_ok := absolute_lexical(dir)
	if !s_ok || !os.is_dir(spelled) {
		if s_ok {
			delete(spelled)
		}
		return false
	}
	real, r_ok := canonical(spelled)
	if !r_ok {
		delete(spelled)
		return false
	}
	append(&roots, Root{spelled = spelled, real = real, sandbox = true})
	active = true
	return true
}

// add_collection registers one -collection:name=dir.
add_collection :: proc(name, dir: string) -> (ok: bool) {
	spelled, s_ok := absolute_lexical(dir)
	if !s_ok || !os.is_dir(spelled) {
		if s_ok {
			delete(spelled)
		}
		return false
	}
	collections[strings.clone(name, context.allocator)] = spelled
	return true
}

// register_collection_roots adds the collection directories as non-sandbox
// roots: paths named through a collection are allowed inside that collection.
register_collection_roots :: proc() {
	add := proc(name: string) {
		if p, ok := collection_path(name); ok {
			if real, r_ok := canonical(p); r_ok {
				spelled, s_ok := absolute_lexical(p)
				if s_ok {
					append(&roots, Root{spelled = spelled, real = real,
					                    collection = strings.clone(name, context.allocator)})
				} else {
					delete(real)
				}
			}
		}
	}
	for name in collections {
		add(name)
	}
	for name in ([]string{"core", "base", "vendor"}) {
		add(name)
	}
}

@(private)
contains :: proc(path, root: string) -> bool {
	if len(root) == 0 || len(path) < len(root) {
		return false
	}
	if path[:len(root)] != root {
		return false
	}
	if len(path) == len(root) {
		return true
	}
	return root[len(root) - 1] == '/' || path[len(root)] == '/'
}

@(private)
find_root :: proc(path: string, scope: int) -> int {
	best := -1
	best_len := 0
	for r, i in roots {
		if scope != SCOPE_ANY && !r.sandbox && i != scope {
			continue
		}
		if contains(path, r.spelled) && (best < 0 || len(r.spelled) > best_len) {
			best = i
			best_len = len(r.spelled)
		}
		if contains(path, r.real) && (best < 0 || len(r.real) > best_len) {
			best = i
			best_len = len(r.real)
		}
	}
	return best
}

// collection_root_index returns the root index of a registered collection.
collection_root_index :: proc(name: string) -> int {
	for r, i in roots {
		if r.collection == name {
			return i
		}
	}
	return SCOPE_SANDBOX
}

// scope_of is the collection whose root contains dir, or SCOPE_SANDBOX.
scope_of :: proc(dir: string) -> int {
	cpath, ok := canonical(dir)
	if !ok {
		return SCOPE_SANDBOX
	}
	defer delete(cpath)
	for r, i in roots {
		if r.sandbox {
			continue
		}
		if contains(cpath, r.real) || contains(cpath, r.spelled) {
			return i
		}
	}
	return SCOPE_SANDBOX
}

// path_in_sandbox reports whether path stays inside the eligible roots.
path_in_sandbox :: proc(path: string, scope: int) -> bool {
	if !active {
		return true
	}
	cpath, ok := canonical(path)
	if !ok {
		cpath = path
	}
	res := find_root(cpath, scope) >= 0
	if ok {
		delete(cpath)
	}
	return res
}

// resolve_path turns a source-named path into an absolute clean path. A
// `name:rest` prefix selects a library collection (returned in collection).
resolve_path :: proc(path, base: string) -> (full: string, collection: string, ok: bool) {
	if i := strings.index_byte(path, ':'); i > 0 && !strings.contains(path[:i], "/") {
		name := path[:i]
		rest := path[i + 1:]
		if root, found := collection_path(name); found {
			joined, jerr := os.join_path({root, rest}, context.allocator)
			if jerr != nil {
				return "", name, false
			}
			cleaned, cerr := os.clean_path(joined, context.allocator)
			delete(joined)
			if cerr != nil {
				return "", name, false
			}
			return cleaned, name, true
		}
		return "", name, false
	}
	if os.is_absolute_path(path) {
		cleaned, cerr := os.clean_path(path, context.allocator)
		if cerr != nil {
			return "", "", false
		}
		return cleaned, "", true
	}
	b := base
	if b == "" {
		b = "."
	}
	joined, jerr := os.join_path({b, path}, context.allocator)
	if jerr != nil {
		return "", "", false
	}
	cleaned, cerr := os.clean_path(joined, context.allocator)
	delete(joined)
	if cerr != nil {
		return "", "", false
	}
	return cleaned, "", true
}

// check_path resolves a path named by a source directive and enforces the
// sandbox. It returns the absolute path when resolution succeeded and the
// path is allowed.
check_path :: proc(path, base: string, pos: int, diags: ^diag.List) -> (string, bool) {
	if strings.index_byte(path, 0) >= 0 {
		diag.add(diags, pos, "Invalid path: it contains a NUL byte")
		return "", false
	}
	full, coll, ok := resolve_path(path, base)
	if !ok {
		if coll != "" {
			diag.add(diags, pos, "Unknown library collection: '%s'", coll)
		} else {
			diag.add(diags, pos, "Failed to resolve path '%s'", path)
		}
		return "", false
	}
	if !active {
		return full, true
	}
	scope := SCOPE_SANDBOX
	if coll != "" {
		scope = collection_root_index(coll)
	} else {
		scope = scope_of(base)
	}
	if !path_in_sandbox(full, scope) {
		if coll != "" {
			diag.add(diags, pos, "Path '%s' leaves the '%s' collection and every -sandbox-root", path, coll)
		} else {
			diag.add(diags, pos, "Path '%s' is outside every -sandbox-root", path)
		}
		return full, false
	}
	return full, true
}

// check_foreign_lib applies the sandbox rules to one `foreign import` spec.
// A `system:` library must be a plain name under a sandbox.
check_foreign_lib :: proc(spec, dir: string, pos: int, diags: ^diag.List) -> bool {
	if !active {
		return true
	}
	if strings.has_prefix(spec, "system:") {
		name := spec[len("system:"):]
		is_name := !strings.has_prefix(name, "..")
		for ch in name {
			if ch == '/' || ch == '\\' {
				is_name = false
			}
		}
		if !is_name {
			diag.add(diags, pos, "With -sandbox-root, a 'system:' library must be a name, not a path: '%s'", name)
			return false
		}
		return true
	}
	if strings.has_suffix(spec, ".lib") {
		return true
	}
	_, ok := check_path(spec, dir, pos, diags)
	return ok
}

// check_main_package requires the main package directory inside a sandbox
// root. It returns the path when it is outside (the caller reports it, like
// the official driver's "The main package ... is outside every -sandbox-root"
// message).
check_main_package :: proc(dir: string) -> bool {
	if !active {
		return true
	}
	return path_in_sandbox(dir, SCOPE_SANDBOX)
}
