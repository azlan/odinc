// Differential harness for package interfaces (docs/export_data_design.md, S3).
//
// Checks a program importing a real stdlib package twice - once normally and
// once with the package's prechecked interface wired into sema's skip path -
// then validates every type of the reference program against the interface
// program up to ID relocation. Run with ODIN_ROOT pointing at the official
// Odin tree; exits non-zero on any mismatch.
//
// This lives outside the unit tests because loading real packages in the test
// runner's environment is nondeterministic on this project (a pre-existing
// issue unrelated to export data), while a normal process is stable.

package main

import "core:fmt"
import "core:os"
import "core:strings"
import "../../src/source"
import "../../src/diag"
import "../../src/lexer2"
import "../../src/parser2"
import "../../src/ast"
import "../../src/checked"
import "../../src/types"
import "../../src/packages"
import "../../src/sema"
import "../../src/arena"

// The stdlib packages exercised below. hex is small and self-contained; fmt
// is large, has globals, many constants, and self-referential types.
Case :: struct {
	pkg:   string,
	probe: string,
	// Statements of main, so the package's procedures are reachable.
	body:  string,
}
CASES := [?]Case{
	{"core:encoding/hex", "hex_digit", "b, _ := hex.decode_sequence(\"41\")\n\treturn int(b)"},
	{"core:fmt", "println", "fmt.println(\"x\")\n\treturn 0"},
}

Check_Result :: struct {
	program: checked.Program,
	ok:      bool,
	pkg:     int,
	// Top-level procedure names of the AST; body-generated procs (nested,
	// instantiations) legitimately differ when a body is not checked.
	apd_names: map[string]bool,
}

run_check :: proc(text, path: string, interfaces: ^sema.Package_Interfaces, probe: string, skip_imported_bodies := false) -> (res: Check_Result) {
	res.pkg = -1
	file: source.File
	source.file_init(&file, path, text)
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lexer2.lex_all(&file, &diags)
	defer delete(tokens)
	if len(diags.items) > 0 {
		return
	}
	p2file := new(parser2.File)
	p2ok: bool
	p2file^, p2ok = parser2.parse_official(&file, tokens, &diags, false)
	if !p2ok {
		parser2.destroy_file(p2file)
		free(p2file)
		return
	}
	f, lowered := parser2.lower_file(p2file, &file, &diags, nil, 0, nil, nil, nil)
	parser2.destroy_file(p2file)
	free(p2file)
	if !lowered || f == nil {
		return
	}
	loaded, loaded_ok := packages.load_program(path, f, &diags)
	if !loaded_ok {
		return
	}
	for apd in f.procs {
		if strings.contains(apd.name, probe) {
			res.pkg = types.package_index_of_name(apd.name)
			break
		}
	}
	res.apd_names = make(map[string]bool, len(f.procs))
	for apd in f.procs {
		res.apd_names[apd.name] = true
	}
	res.program, res.ok = sema.check(f, &diags, true, false, skip_imported_bodies, nil, nil, interfaces)
	if !res.ok {
		for d in diags.items {
			fmt.eprintfln("export_diff: diag: %s", d.message)
		}
	}
	return
}

collect_enums :: proc(program: ^checked.Program) -> [dynamic]types.Interface_Enum {
	out: [dynamic]types.Interface_Enum
	for enum_id, names in program.enum_names {
		values := program.enum_values[enum_id]
		members := make([]types.Anon_Enum_Member, len(names))
		for n, i in names {
			members[i] = types.Anon_Enum_Member{name = n, value = values[i]}
		}
		append(&out, types.Interface_Enum{id = types.ID(enum_id), members = members})
	}
	return out
}

destroy_enums :: proc(enums: ^[dynamic]types.Interface_Enum) {
	for &e in enums {
		// Member names are borrowed from the checked program.
		delete(e.members)
	}
	delete(enums^)
}

same_bytes :: proc(a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for v, i in a {
		if b[i] != v {
			return false
		}
	}
	return true
}

// same_const_value compares a captured constant value across two programs:
// type IDs are relocated through canonical keys, byte payloads must match.
same_const_value :: proc(a: ^checked.Program, av: types.Interface_Const_Value, b: ^checked.Program, bv: types.Interface_Const_Value) -> bool {
	return types.type_equal_by_key(&a.types, av.type, &b.types, bv.type) &&
	       av.int_value == bv.int_value && av.int_hi == bv.int_hi &&
	       av.int_wide == bv.int_wide && av.bool_value == bv.bool_value &&
	       av.float_value == bv.float_value && av.imag_value == bv.imag_value &&
	       av.j_value == bv.j_value && av.k_value == bv.k_value &&
	       same_bytes(av.string_bytes, bv.string_bytes) &&
	       same_bytes(av.bytes, bv.bytes)
}

run_case :: proc(c: Case) -> bool {
	text := strings.concatenate({"package main\n\nimport \"", c.pkg, "\"\n\nmain :: proc() -> int {\n\t", c.body, "\n}\n"})
	defer delete(text)
	tmp_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		fmt.eprintln("export_diff: FAIL cannot locate the temporary directory")
		return false
	}
	defer delete(tmp_root)
	dir := fmt.aprintf("%s/export_diff_%d", tmp_root, os.get_pid())
	defer delete(dir)
	os.make_directory_all(dir)
	path := strings.concatenate({dir, "/main.odin"})
	defer delete(path)
	if err := os.write_entire_file(path, text); err != nil {
		fmt.eprintln("export_diff: FAIL cannot write the temporary source")
		return false
	}
	defer os.remove(path)

	// Reference: the normal pipeline. An empty interface set is passed so the
	// check captures constant values for the payload (as the driver does when
	// the interface cache is enabled).
	empty: sema.Package_Interfaces
	defer delete(empty.by_package)
	ref := run_check(text, path, &empty, c.probe)
	defer checked.destroy_program(&ref.program)
	defer delete(ref.apd_names)
	if !ref.ok {
		fmt.eprintfln("export_diff: FAIL reference check (%s)", c.pkg)
		return false
	}
	if ref.pkg < 0 {
		fmt.eprintfln("export_diff: FAIL stdlib package not located (%s)", c.pkg)
		return false
	}

	// Capture the package interface, declaration payload included.
	keep := types.package_interface_nodes(&ref.program.types, ref.pkg, true)
	defer delete(keep)
	decls := sema.interface_decls_capture(&ref.program, ref.pkg, keep)
	defer types.interface_decls_destroy(&decls)
	roots := sema.interface_decls_type_roots(&decls)
	types.package_interface_close_over(&ref.program.types, keep, roots[:])
	delete(roots)
	enums := collect_enums(&ref.program)
	defer destroy_enums(&enums)
	data, err := types.interface_export(&ref.program.types, keep, enums[:], &decls, ref.pkg)
	defer delete(data)
	if err != types.Export_Error.None {
		fmt.eprintfln("export_diff: FAIL interface export: %v", err)
		return false
	}

	// Same program with the skip path enabled.
	interfaces: sema.Package_Interfaces
	defer delete(interfaces.by_package)
	interfaces.by_package[ref.pkg] = data
	// Same program with the skip path enabled. Imported bodies are skipped:
	// the interface alone must recreate the package's checked surface, and
	// checking the bodies anyway would make the signature comparison below
	// read per-check body locals as interface locals.
	iface := run_check(text, path, &interfaces, c.probe, true)
	defer checked.destroy_program(&iface.program)
	defer delete(iface.apd_names)
	if !iface.ok {
		fmt.eprintfln("export_diff: FAIL interface check (%s)", c.pkg)
		return false
	}

	// Differential: every reference type must exist with identical
	// properties in the interface-driven program.
	index := types.build_key_index(&iface.program.types)
	defer {
		for k in index {
			delete(k)
		}
		delete(index)
	}
	mismatches := 0
	for info, i in ref.program.types.infos {
		if i >= len(keep) || !keep[i] {
			// Body-local type of a procedure the interface covers: it is not
			// part of the interface contract.
			continue
		}
		key := types.type_key(&ref.program.types, types.ID(i))
		id, found := index[key]
		matches := found && types.type_equal_by_key(&ref.program.types, types.ID(i), &iface.program.types, id)
		if !matches {
			fmt.eprintfln("export_diff: MISMATCH type %d (%s) found=%v", i, info.name, found)
			mismatches += 1
		}
		delete(key)
	}

	// Procedure signatures of the package.
	proc_by_name := make(map[string]int, len(iface.program.procs))
	defer delete(proc_by_name)
	for &cp, i in iface.program.procs {
		proc_by_name[cp.name] = i
	}
	checked_procs := 0
	for &cp in ref.program.procs {
		if types.package_index_of_name(cp.name) != ref.pkg || !ref.apd_names[cp.name] {
			continue
		}
		other, found := proc_by_name[cp.name]
		if !found {
			fmt.eprintfln("export_diff: MISMATCH proc %s missing", cp.name)
			mismatches += 1
			continue
		}
		ocp := &iface.program.procs[other]
		ok := cp.return_type == ocp.return_type || types.type_equal_by_key(&ref.program.types, cp.return_type, &iface.program.types, ocp.return_type)
		// The interface carries signature locals only: body locals are
		// per-check state recreated by whoever checks the body.
		ref_local_count := len(cp.locals)
		if cp.body_local_base < ref_local_count {
			ref_local_count = cp.body_local_base
		}
		ok = ok && cp.param_count == ocp.param_count && len(cp.returns) == len(ocp.returns) &&
		     cp.is_variadic == ocp.is_variadic && cp.has_context == ocp.has_context &&
		     cp.context_local == ocp.context_local && cp.variadic_index == ocp.variadic_index &&
		     cp.is_foreign == ocp.is_foreign && cp.is_never == ocp.is_never &&
		     cp.optional_ok == ocp.optional_ok && cp.is_init == ocp.is_init && cp.is_fini == ocp.is_fini &&
		     ref_local_count == len(ocp.locals)
		if ok {
			for l, li in cp.locals[:ref_local_count] {
				ol := ocp.locals[li]
				if l.name != ol.name || l.any_int != ol.any_int ||
				   !types.type_equal_by_key(&ref.program.types, l.type, &iface.program.types, ol.type) {
					ok = false
					break
				}
			}
		}
		if ok {
			for r, ri in cp.returns {
				or := ocp.returns[ri]
				if r.name != or.name || r.local != or.local ||
				   !types.type_equal_by_key(&ref.program.types, r.type, &iface.program.types, or.type) {
					ok = false
					break
				}
			}
		}
		if !ok {
			fmt.eprintfln("export_diff: MISMATCH proc %s signature", cp.name)
			mismatches += 1
		}
		checked_procs += 1
	}

	// Globals of the package.
	global_by_name := make(map[string]int, len(iface.program.globals))
	defer delete(global_by_name)
	for &g, i in iface.program.globals {
		global_by_name[g.name] = i
	}
	checked_globals := 0
	for &g in ref.program.globals {
		if types.package_index_of_name(g.name) != ref.pkg {
			continue
		}
		other, found := global_by_name[g.name]
		if !found {
			fmt.eprintfln("export_diff: MISMATCH global %s missing", g.name)
			mismatches += 1
			continue
		}
		og := &iface.program.globals[other]
		ok := types.type_equal_by_key(&ref.program.types, g.type, &iface.program.types, og.type) &&
		      g.int_value == og.int_value && g.float_value == og.float_value &&
		      g.bool_value == og.bool_value && g.imag_value == og.imag_value &&
		      g.zero_initialized == og.zero_initialized && g.is_const == og.is_const &&
		      g.is_thread_local == og.is_thread_local && g.is_foreign == og.is_foreign &&
		      g.foreign_link_name == og.foreign_link_name &&
		      same_bytes(g.string_bytes, og.string_bytes) &&
		      same_bytes(g.aggregate_bytes, og.aggregate_bytes) && len(g.inits) == len(og.inits)
		if !ok {
			fmt.eprintfln("export_diff: MISMATCH global %s", g.name)
			mismatches += 1
		}
		checked_globals += 1
	}

	// Constant values captured for the package.
	checked_consts := 0
	for name, v in ref.program.const_values {
		if types.package_index_of_name(name) != ref.pkg {
			continue
		}
		ov, found := iface.program.const_values[name]
		if !found || !same_const_value(&ref.program, v, &iface.program, ov) {
			fmt.eprintfln("export_diff: MISMATCH const %s", name)
			mismatches += 1
		}
		checked_consts += 1
	}

	// Folded array lengths and enum member values must agree for the package.
	checked_maps := 0
	for name, v in ref.program.types.array_len_consts {
		if types.package_index_of_name(name) != ref.pkg {
			continue
		}
		if ov, found := iface.program.types.array_len_consts[name]; !found || ov != v {
			fmt.eprintfln("export_diff: MISMATCH array_len_const %s", name)
			mismatches += 1
		}
		checked_maps += 1
	}
	for name, v in ref.program.types.enum_member_values {
		if types.package_index_of_name(name) != ref.pkg {
			continue
		}
		if ov, found := iface.program.types.enum_member_values[name]; !found || ov != v {
			fmt.eprintfln("export_diff: MISMATCH enum_member_value %s", name)
			mismatches += 1
		}
		checked_maps += 1
	}
	// Canonical anon-struct shapes of the package must be interned identically.
	for key, id in ref.program.types.anon_struct_shapes {
		if types.origin_of(&ref.program.types, id) != ref.pkg {
			continue
		}
		if _, found := iface.program.types.anon_struct_shapes[key]; !found {
			fmt.eprintfln("export_diff: MISMATCH anon struct shape %s", key)
			mismatches += 1
		}
		checked_maps += 1
	}

	// Generic specializations of the package: each captured record must carry
	// the canonical key of a reference instantiation and the same checked
	// signature (up to ID relocation).
	ref_inst_by_key := make(map[string]int, len(ref.program.inst_keys))
	defer delete(ref_inst_by_key)
	for proc_index, key in ref.program.inst_keys {
		if proc_index < 0 || proc_index >= len(ref.program.procs) {
			continue
		}
		if types.package_index_of_name(ref.program.procs[proc_index].name) != ref.pkg {
			continue
		}
		ref_inst_by_key[key] = proc_index
	}
	checked_insts := 0
	for &inst in decls.insts {
		pi, found := ref_inst_by_key[inst.key]
		if !found {
			fmt.eprintfln("export_diff: MISMATCH instantiation %s has no reference proc", inst.key)
			mismatches += 1
			continue
		}
		cp := &ref.program.procs[pi]
		ref_local_count := len(cp.locals)
		if cp.body_local_base < ref_local_count {
			ref_local_count = cp.body_local_base
		}
		ok := inst.signature.param_count == cp.param_count && len(inst.signature.locals) == ref_local_count &&
		      len(inst.signature.returns) == len(cp.returns) &&
		      types.type_equal_by_key(&ref.program.types, inst.signature.return_type, &ref.program.types, cp.return_type)
		if ok {
			for l, li in inst.signature.locals {
				if l.name != cp.locals[li].name || !types.type_equal_by_key(&ref.program.types, l.type, &ref.program.types, cp.locals[li].type) {
					ok = false
					break
				}
			}
		}
		if ok {
			for r, ri in inst.signature.returns {
				if r.name != cp.returns[ri].name || r.local != cp.returns[ri].local ||
				   !types.type_equal_by_key(&ref.program.types, r.type, &ref.program.types, cp.returns[ri].type) {
					ok = false
					break
				}
			}
		}
		if !ok {
			fmt.eprintfln("export_diff: MISMATCH instantiation %s signature", inst.key)
			mismatches += 1
		}
		checked_insts += 1
	}
	// Coverage: every reference specialization of the package must be stored.
	for key in ref_inst_by_key {
		stored := false
		for &inst in decls.insts {
			if inst.key == key {
				stored = true
				break
			}
		}
		if !stored {
			fmt.eprintfln("export_diff: MISMATCH instantiation %s not captured", key)
			mismatches += 1
		}
	}

	if mismatches > 0 {
		fmt.eprintfln("export_diff: FAIL %s: %d mismatch(es)", c.pkg, mismatches)
		return false
	}
	fmt.printfln("export_diff: OK %s (%d types, %d procs, %d globals, %d consts, %d map entries, %d specializations validated; %d interface bytes)", c.pkg, len(ref.program.types.infos), checked_procs, checked_globals, checked_consts, checked_maps, checked_insts, len(data))
	return true
}

main :: proc() {
	// The compiler pipeline is written against an arena allocator (see the
	// driver); using it here also exercises the same ownership model.
	ar := arena.make()
	defer arena.destroy(&ar)
	context.allocator = arena.allocator(&ar)
	if _, has_root := os.lookup_env("ODIN_ROOT", context.allocator); !has_root {
		fmt.println("export_diff: skipped (ODIN_ROOT not set)")
		return
	}
	all_ok := true
	for c in CASES {
		if !run_case(c) {
			all_ok = false
		}
	}
	if !all_ok {
		os.exit(1)
	}
}
