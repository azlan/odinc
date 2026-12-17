// EXPERIMENTAL: tests for the parser2 -> ast.File lowering.
package parser2

import "core:testing"

import "../ast"
import "../diag"
import "../lexer"
import "../lexer2"
import "../source"

@(private)
lower_text :: proc(t: ^testing.T, text: string) -> (^ast.File, bool) {
	file: source.File
	source.file_init(&file, "test.odin", text)
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lexer.lex_all(&file, &diags)
	defer delete(tokens)
	if !testing.expect_value(t, len(diags.items), 0) {
		return nil, false
	}
	l2tokens := lexer2.lex_all(&file, &diags)
	defer delete(l2tokens)
	p2, ok := parse_official(&file, l2tokens, &diags)
	defer destroy_file(&p2)
	if !testing.expect(t, ok) {
		for item in diags.items {
			testing.expectf(t, false, "parser2 diagnostic: %s", item.message)
		}
		return nil, false
	}
	f, lower_ok := lower_file(&p2, &file, &diags, tokens, nil)
	if !testing.expect(t, lower_ok) {
		for item in diags.items {
			testing.expectf(t, false, "lowering diagnostic: %s", item.message)
		}
	}
	return f, lower_ok
}

LOWER_TEST_SOURCE :: `package test

import "core:fmt"

@(private="file")
hidden :: proc(x: int) -> int { return x + 1 }

Data :: struct { a: int, b: []u8 }

when ODIN_OS == .Linux {
	Platform_Value :: 42
} else {
	Platform_Value :: 7
}

outer :: proc($T: type, v: T) -> T {
	Inner :: struct { x: T }
	helper :: proc(y: T) -> T { return y }
	return helper(v)
}

main :: proc() {}
`

@(test)
test_lower_declarations :: proc(t: ^testing.T) {
	f, ok := lower_text(t, LOWER_TEST_SOURCE)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, f.package_name, "test")
	testing.expect_value(t, len(f.imports), 1)
	testing.expect_value(t, f.imports[0].path, "core:fmt")

	hidden_found := false
	outer_found := false
	main_found := false
	for pd in f.procs {
		switch pd.name {
		case "hidden":
			hidden_found = true
			testing.expect(t, pd.private_file)
		case "outer":
			outer_found = true
			testing.expect_value(t, len(pd.poly_names), 1)
			testing.expect_value(t, pd.poly_names[0], "T")
		case "main":
			main_found = true
		}
	}
	testing.expect(t, hidden_found)
	testing.expect(t, outer_found)
	testing.expect(t, main_found)

	data_fields := -1
	for sd in f.structs {
		if sd.name == "Data" {
			data_fields = len(sd.fields)
		}
	}
	testing.expect_value(t, data_fields, 2)

	platform_value := -1
	for cd in f.consts {
		if cd.name == "Platform_Value" && cd.expr != nil {
			platform_value = int(cd.expr.int_value)
		}
	}
	testing.expect_value(t, platform_value, 42)

	// The nested struct and procedure are hoisted to the file with
	// per-(package,file) mangled names.
	nested_struct := false
	nested_proc := false
	for sd in f.structs {
		if len(sd.name) > len("Inner$nested") && sd.name[:len("Inner$nested")] == "Inner$nested" {
			nested_struct = true
		}
	}
	for pd in f.procs {
		if len(pd.name) > len("__odinc_nested_") && pd.name[:len("__odinc_nested_")] == "__odinc_nested_" {
			nested_proc = true
		}
	}
	testing.expect(t, nested_struct)
	testing.expect(t, nested_proc)
}

@(test)
test_lower_struct_poly_constraints :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

Shared :: struct($N: int, $W: typeid, $D: int = 4) {
	words: [N]W,
}

main :: proc() {}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)

	found := false
	for sd in f.structs {
		if sd.name != "Shared" {
			continue
		}
		found = true
		testing.expect_value(t, len(sd.poly_names), 3)
		testing.expect_value(t, len(sd.poly_constraints), 3)
		if len(sd.poly_constraints) == 3 {
			testing.expect_value(t, sd.poly_constraints[0], "int")
			testing.expect_value(t, sd.poly_constraints[1], "typeid")
			testing.expect_value(t, sd.poly_constraints[2], "int")
		}
		testing.expect_value(t, len(sd.poly_defaults), 3)
		if len(sd.poly_defaults) == 3 {
			testing.expect(t, sd.poly_defaults[0] == nil)
			testing.expect(t, sd.poly_defaults[2] != nil)
		}
	}
	testing.expect(t, found)
}

@(test)
test_lower_positions_map_to_source :: proc(t: ^testing.T) {
	f, ok := lower_text(t, LOWER_TEST_SOURCE)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)

	text := LOWER_TEST_SOURCE
	for pd in f.procs {
		if pd.name != "hidden" {
			continue
		}
		// The name position must point at the identifier in the source.
		testing.expect_value(t, text[pd.name_pos:pd.name_pos + len("hidden")], "hidden")
	}
	for sd in f.structs {
		if sd.name == "Data" {
			testing.expect_value(t, text[sd.name_pos:sd.name_pos + len("Data")], "Data")
		}
	}
}
