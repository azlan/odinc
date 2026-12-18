// EXPERIMENTAL: tests for the parser2 -> ast.File lowering.
package parser2

import "core:strings"
import "core:testing"

import "../ast"
import "../diag"
import "../lexer2"
import "../source"

@(private)
lower_text :: proc(t: ^testing.T, text: string) -> (^ast.File, bool) {
	file: source.File
	source.file_init(&file, "test.odin", text)
	diags: diag.List
	defer diag.destroy(&diags)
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
	f, lower_ok := lower_file(&p2, &file, &diags, nil)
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
			testing.expect_value(t, pd.privacy, ast.Privacy.File)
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

// File-scope `when ODIN_TEST` branches must follow the actual build: the
// official parser reads ODIN_TEST from its build context, so in test mode the
// true branch is taken (and in a normal build the else branch).
@(test)
test_when_odin_test_file_scope :: proc(t: ^testing.T) {
	SRC :: `package test

when ODIN_TEST {
	in_test: int = 1
} else {
	outside_test: int = 2
}
`
	count_globals :: proc(f: ^ast.File, name: string) -> int {
		n := 0
		for gd in f.globals {
			if gd.name == name {
				n += 1
			}
		}
		return n
	}
	modes := [2]bool{false, true}
	for active in modes {
		set_test_mode(active)
		f, ok := lower_text(t, SRC)
		if ok && f != nil {
			want_in := 0
			want_out := 1
			if active {
				want_in = 1
				want_out = 0
			}
			testing.expect_value(t, count_globals(f, "in_test"), want_in)
			testing.expect_value(t, count_globals(f, "outside_test"), want_out)
			ast.destroy_file(f)
		}
	}
	set_test_mode(false)
}

// A `when` the parser cannot decide is lowered with both branches, and every
// declaration carries the accumulated condition tag sema prunes on.
@(test)
test_lower_deferred_when_tags :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

when UNKNOWN_COND {
	g: int = 1
	when UNKNOWN2 { nested: int = 2 }
} else {
	g2: int = 3
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)
	tags: map[string]ast.When_Tag
	defer delete(tags)
	for gd in f.globals {
		tags[gd.name] = gd.when_tag
	}
	g, g_ok := tags["g"]
	testing.expect(t, g_ok)
	testing.expect(t, g.cond != nil)
	testing.expect(t, !g.is_else)
	g2, g2_ok := tags["g2"]
	testing.expect(t, g2_ok)
	testing.expect(t, g2.cond != nil)
	testing.expect(t, g2.is_else)
	nested, n_ok := tags["nested"]
	testing.expect(t, n_ok)
	testing.expect(t, nested.cond != nil)
	// The nested tag is the conjunction of its parent and its own condition.
	testing.expect(t, nested.cond != g.cond)
}

// #no_bounds_check is a statement state flag. A `:=` declaration is lowered
// into a freshly allocated statement, so the flag has to be re-applied to the
// returned node or it is silently dropped (and bounds checks stay enabled).
@(test)
test_lower_no_bounds_check_on_value_decl :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

main :: proc() {
	a: [8]byte
	off := 8
	#no_bounds_check end := &a[off]
	_ = end
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)

	found := false
	for pd in f.procs {
		if pd.name != "main" {
			continue
		}
		for s in pd.body {
			if s.kind == .Var_Decl && s.name == "end" {
				found = true
				testing.expect(t, s.no_bounds_check)
			}
		}
	}
	testing.expect(t, found)
}

// `using x := expr` carries the Using field flag on the value declaration.
// The lowering rebuilds the statement, so the modifier must be copied over or
// the promoted fields are not in scope.
@(test)
test_lower_using_on_local_decl :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `#+feature using-stmt
package test

S :: struct { x: int }

main :: proc() {
	s := S{41}
	using v := s
	_ = v
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)

	found := false
	for pd in f.procs {
		if pd.name != "main" {
			continue
		}
		for s in pd.body {
			if s.kind == .Var_Decl && s.name == "v" {
				found = true
				testing.expect(t, s.is_using)
			}
		}
	}
	testing.expect(t, found)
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

// String literal payloads have exactly one owner: the ast.Expr holding them
// (ast.destroy_expr frees string_bytes). Registering the same buffer in
// ast.File.owned_bytes as well made ast.destroy_file free it twice, which
// aborted with "free(): invalid size" on large real files once the parser2
// tree had been destroyed.
@(test)
test_lower_string_literal_owned_once :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

GREETING :: "hello"
message :: "world"

main :: proc() -> string {
	return "body"
}
`)
	if !ok || f == nil {
		return
	}
	// The invariant behind the abort: a literal's bytes are owned by the expr
	// (destroy_expr) and must not also appear in the file's ownership list.
	for cd in f.consts {
		if cd.expr == nil || cd.expr.kind != .String_Literal || cd.expr.string_bytes == nil {
			continue
		}
		for bytes in f.owned_bytes {
			testing.expect(t, raw_data(bytes) != raw_data(cd.expr.string_bytes))
		}
	}
	// lower_text has already destroyed the parser2 tree; destroying the
	// lowered file must free every payload exactly once.
	ast.destroy_file(f)
}

// A foreign import path can be an arbitrary constant expression (e.g. a
// `when` ternary), not only a string literal. Its node text is empty, which
// used to slice [1:-1] in the string decoder and crash.
@(test)
test_lower_foreign_import_expression_path :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

foreign import lib {
	"system:c",
	"x" when true else "y",
}

main :: proc() {}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)
	// The plain literal path is kept; the expression path is not decodable
	// into a library spec yet, but it must not crash.
	testing.expect(t, len(f.foreign_libs) >= 1)
	if len(f.foreign_libs) >= 1 {
		testing.expect_value(t, f.foreign_libs[0].spec, "system:c")
	}
}