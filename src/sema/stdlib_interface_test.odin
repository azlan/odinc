package sema

import "core:testing"
import "core:os"
import "core:strings"
import "core:fmt"
import "../source"
import "../diag"
import "../lexer"
import "../parser"
import "../ast"
import "../checked"
import "../types"
import "../packages"

// Captures the interface of a real stdlib package (core:math/bits, loaded via
// the official Odin tree) out of a whole-program check, imports it into a
// fresh table and differentially validates every type of that package.
// Skipped when ODIN_ROOT is not set.
@(test)
test_interface_capture_stdlib :: proc(t: ^testing.T) {
	root, has_root := os.lookup_env("ODIN_ROOT", context.allocator)
	defer if has_root { delete(root) }
	if !has_root || root == "" {
		return
	}
	text := `package main

import "core:encoding/hex"

main :: proc() -> int {
	b, _ := hex.encode(transmute([]byte)"hi")
	return len(b)
}
`
	dir := fmt.aprintf("/tmp/opencode/odinc_stdlib_iface_%d", os.get_pid())
	defer delete(dir)
	os.make_directory_all(dir)
	path := strings.concatenate({dir, "/main.odin"})
	defer delete(path)
	if err := os.write_entire_file(path, transmute([]u8)text); err != nil {
		return
	}
	defer os.remove(path)

	file: source.File
	source.file_init(&file, path, text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lexer.lex_all(&file, &diags)
	defer delete(tokens)
	if len(diags.items) > 0 {
		return
	}
	ast_file, parsed := parser.parse(&file, tokens, &diags)
	if !parsed {
		return
	}
	defer ast.destroy_file(ast_file)
	loaded, loaded_ok := packages.load_program(path, ast_file, &diags)
	defer packages.destroy_loaded(&loaded)
	testing.expect(t, loaded_ok)
	if !loaded_ok {
		return
	}
	// Stdlib bodies are pruned exactly like the driver's validated-stdlib
	// path; declarations and signatures are still checked.
	validated_procs := make(map[string]bool)
	defer delete(validated_procs)
	for apd in ast_file.procs {
		if types.package_index_of_name(apd.name) > 0 {
			validated_procs[apd.name] = true
		}
	}
	program, checked_ok := check(ast_file, &diags, true, false, true, validated_procs)
	defer checked.destroy_program(&program)
	testing.expect(t, checked_ok)
	if !checked_ok {
		for d in diags.items {
			fmt.eprintfln("STDLIB DIAG: %s", d.message)
		}
		return
	}

	// Locate the flattened package by a distinctive declaration name in the
	// flattened AST (the type table only names types, not procs/consts).
	pkg := -1
	for apd in ast_file.procs {
		if strings.contains(apd.name, "hex_digit") || strings.contains(apd.name, "encode_upper") {
			pkg = types.package_index_of_name(apd.name)
			if pkg >= 0 {
				break
			}
		}
	}
	testing.expect(t, pkg >= 0)
	if pkg < 0 {
		return
	}

	keep := types.package_interface_nodes(&program.types, pkg, true)
	defer delete(keep)
	data, err := types.interface_export(&program.types, keep)
	testing.expect_value(t, err, types.Export_Error.None)
	defer delete(data)

	dst: types.Table
	types.table_init(&dst)
	defer types.table_destroy(&dst)
	testing.expect_value(t, types.interface_import(&dst, data), types.Export_Error.None)

	index := types.build_key_index(&dst)
	defer {
		for k in index {
			delete(k)
		}
		delete(index)
	}
	origins := types.origin_map(&program.types)
	defer delete(origins)
	validated := 0
	for info, i in program.types.infos {
		if origins[i] != pkg {
			continue
		}
		key := types.type_key(&program.types, types.ID(i))
		defer delete(key)
		id, found := index[key]
		testing.expectf(t, found, "stdlib type %d (%s) not captured", i, info.name)
		if found {
			testing.expectf(t, types.type_equal_by_key(&program.types, types.ID(i), &dst, id), "stdlib type %d (%s) differs", i, info.name)
			validated += 1
		}
	}
	testing.expect(t, validated > 0)

	// Idempotent capture import.
	infos_before := len(dst.infos)
	testing.expect_value(t, types.interface_import(&dst, data), types.Export_Error.None)
	testing.expect_value(t, len(dst.infos), infos_before)
}
