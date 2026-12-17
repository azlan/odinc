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
import "../../src/lexer"
import "../../src/parser"
import "../../src/ast"
import "../../src/checked"
import "../../src/types"
import "../../src/packages"
import "../../src/sema"
import "../../src/arena"

// The stdlib package exercised below. It is small, self-contained enough, and
// has structs, unions, enums and a bit_set-typed field.
STDLIB_IMPORT :: "core:encoding/hex"
PROBE_PROC :: "hex_digit"

Check_Result :: struct {
	program: checked.Program,
	ok:      bool,
	pkg:     int,
}

run_check :: proc(text, path: string, interfaces: ^sema.Package_Interfaces) -> (res: Check_Result) {
	res.pkg = -1
	file: source.File
	source.file_init(&file, path, text)
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lexer.lex_all(&file, &diags)
	defer delete(tokens)
	if len(diags.items) > 0 {
		return
	}
	f, parsed := parser.parse(&file, tokens, &diags)
	if !parsed {
		return
	}
	loaded, loaded_ok := packages.load_program(path, f, &diags)
	if !loaded_ok {
		return
	}
	for apd in f.procs {
		if strings.contains(apd.name, PROBE_PROC) {
			res.pkg = types.package_index_of_name(apd.name)
			break
		}
	}
	res.program, res.ok = sema.check(f, &diags, true, false, false, nil, nil, interfaces)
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
	text := `package main

import "` + STDLIB_IMPORT + `"

main :: proc() -> int {
	b, _ := hex.decode_sequence("41")
	return int(b)
}
`
	dir := fmt.aprintf("/tmp/opencode/export_diff_%d", os.get_pid())
	defer delete(dir)
	os.make_directory_all(dir)
	path := strings.concatenate({dir, "/main.odin"})
	defer delete(path)
	if err := os.write_entire_file(path, transmute([]u8)text); err != nil {
		fmt.eprintln("export_diff: FAIL cannot write the temporary source")
		os.exit(1)
	}
	defer os.remove(path)

	// Reference: the normal pipeline.
	ref := run_check(text, path, nil)
	defer checked.destroy_program(&ref.program)
	if !ref.ok {
		fmt.eprintln("export_diff: FAIL reference check")
		os.exit(1)
	}
	if ref.pkg < 0 {
		fmt.eprintln("export_diff: FAIL stdlib package not located")
		os.exit(1)
	}

	// Capture the package interface.
	keep := types.package_interface_nodes(&ref.program.types, ref.pkg, true)
	defer delete(keep)
	enums := collect_enums(&ref.program)
	defer destroy_enums(&enums)
	data, err := types.interface_export(&ref.program.types, keep, enums[:])
	defer delete(data)
	if err != types.Export_Error.None {
		fmt.eprintfln("export_diff: FAIL interface export: %v", err)
		os.exit(1)
	}

	// Same program with the skip path enabled.
	interfaces: sema.Package_Interfaces
	defer delete(interfaces.by_package)
	interfaces.by_package[ref.pkg] = data
	iface := run_check(text, path, &interfaces)
	defer checked.destroy_program(&iface.program)
	if !iface.ok {
		fmt.eprintln("export_diff: FAIL interface check")
		os.exit(1)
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
		key := types.type_key(&ref.program.types, types.ID(i))
		id, found := index[key]
		matches := found && types.type_equal_by_key(&ref.program.types, types.ID(i), &iface.program.types, id)
		if !matches {
			fmt.eprintfln("export_diff: MISMATCH type %d (%s) found=%v", i, info.name, found)
			mismatches += 1
		}
		delete(key)
	}
	if mismatches > 0 {
		fmt.eprintfln("export_diff: FAIL %d mismatch(es)", mismatches)
		os.exit(1)
	}
	fmt.printfln("export_diff: OK (%d types validated; reference table %d types, interface table %d types; %d interface bytes)", len(ref.program.types.infos), len(ref.program.types.infos), len(iface.program.types.infos), len(data))
}
