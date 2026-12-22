// Interface store worker support: the per-package blob of interface_save is
// independent of every other package's (its own key, its own file, a
// read-only view of the checked program), so the store runs on parallel
// workers once the table's one-time export state is materialized.
//
// This file is part of src/driver (same package as interface_cache.odin).

package driver

import "core:os"
import "core:fmt"
import "../checked"
import "../packages"
import "../sema"
import "../types"

@(private)
Iface_Save_Job :: struct {
	dir:     string,
	program: ^checked.Program,
	keys:    []packages.Fingerprint,
	origins: []int,
	enums:   []types.Interface_Enum,
	start:   int,
	end:     int,
	saved:   int,
}

@(private)
_iface_save_one :: proc(job: ^Iface_Save_Job, i: int) -> bool {
	key := job.keys[i]
	program := job.program
	origins := job.origins
	// Any node of this package means it has a type interface to store.
	has_types := false
	for o in origins {
		if o == i {
			has_types = true
			break
		}
	}
	if !has_types {
		return false
	}
	path := iface_path(job.dir, key)
	defer delete(path)
	if os.exists(path) {
		return false
	}
	keep := types.package_interface_nodes_with_origins(&program.types, i, true, origins)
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
	data, err := types.interface_export(&program.types, keep, job.enums, &decls, i)
	types.interface_decls_destroy(&decls)
	delete(keep)
	if err != types.Export_Error.None {
		return false
	}
	defer delete(data)
	sub := fmt.aprintf("%s/iface", job.dir)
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
		return false
	}
	delete(buf)
	return true
}

@(private)
_iface_save_run :: proc(job: ^Iface_Save_Job) {
	for i in job.start ..< job.end {
		if _iface_save_one(job, i) {
			job.saved += 1
		}
	}
}

// _iface_save_range is the parallel split's callback: range w of the split
// is exactly the [start, end) the serial walk would give that worker.
@(private)
_iface_save_range :: proc(user: rawptr, worker: int, lo: int, hi: int) {
	jobs := cast(^[]Iface_Save_Job)user
	jobs[worker].start = 1 + lo
	jobs[worker].end = 1 + hi
	_iface_save_run(&jobs[worker])
}
