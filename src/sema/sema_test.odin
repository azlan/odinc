package sema

import "core:testing"
import "../source"
import "../diag"
import "../lexer"
import "../parser"
import "../ast"
import "../checked"
import "../types"

@(private)
check_text :: proc(file: ^source.File, text: string, diags: ^diag.List) -> (checked.Program, bool) {
	source.file_init(file, "test.odin", text)
	tokens := lexer.lex_all(file, diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return {}, false
	}
	f, parsed := parser.parse(file, tokens, diags)
	if !parsed {
		return {}, false
	}
	defer ast.destroy_file(f)
	return check(f, diags)
}

@(private)
proc_index :: proc(program: ^checked.Program, name: string) -> int {
	for i in 0 ..< len(program.procs) {
		if program.procs[i].name == name {
			return i
		}
	}
	return -1
}

@(test)
test_check_valid_program :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
add :: proc(a, b: int) -> int {
	return a + b
}
main :: proc() -> int {
	x := 40
	y: int = 2
	x = add(x, y)
	return x
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.procs), 2)
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	main_p := &program.procs[mi]
	testing.expect_value(t, len(main_p.locals), 2)
	testing.expect_value(t, len(main_p.stmts), 4)
	testing.expect_value(t, main_p.stmts[2].kind, checked.Stmt_Kind.Assign)
	testing.expect_value(t, main_p.stmts[2].expr.kind, checked.Expr_Kind.Call)
	testing.expect_value(t, main_p.stmts[3].expr.kind, checked.Expr_Kind.Local)
}

@(test)
test_check_errors :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
main :: proc() -> int {
	return missing
}`, "undeclared"},
		{`package main
main :: proc() -> int {
	x := 1
	x := 2
	return x
}`, "redeclaration"},
		{`package main
main :: proc() -> int {
	x := 1
}`, "missing return"},
		{`package main
main :: proc() -> f128 {
	return 1
}`, "unsupported return type"},
		{`package main
main :: proc() -> int {
	x: f128 = 1
	return x
}`, "unsupported local type"},
		{`package main
main :: proc() -> int {
	return 9223372036854775808
}`, "out of range"},
		{`package main
main :: proc() -> int {
	if 1 {
		return 1
	}
	return 0
}`, "if condition must be 'bool'"},
		{`package main
main :: proc() -> int {
	x := true + 1
	return 1
}`, "requires 'int' operands"},
		{`package main
main :: proc() -> int {
	break
	return 1
}`, "only allowed inside a loop"},
		{`package main
main :: proc() -> int {
	return nope(1)
}`, "undeclared procedure"},
		{`package main
add :: proc(a, b: int) -> int {
	return a + b
}
main :: proc() -> int {
	return add(1)
}`, "expects 2 argument"},
		{`package main
add :: proc(a, b: int) -> int {
	return a + b
}
main :: proc() -> int {
	return add(1, true)
}`, "has type bool, expected int"},
		{`package main
f :: proc() {
	return 1
}
main :: proc() {
	f()
}`, "cannot return a value"},
		{`package main
f :: proc() -> int {
	return
}
main :: proc() -> int {
	return f()
}`, "missing return value"},
		{`package main
main :: proc() -> int {
	x := 1
	x = false
	return x
}`, "cannot assign value of type bool"},
		{`package main
f :: proc(x: int) -> int {
	if x > 0 {
		return 1
	}
}
main :: proc() -> int {
	return f(1)
}`, "missing return"},
	}

	for tc in cases {
		file: source.File
		diags: diag.List
		program, ok := check_text(&file, tc.text, &diags)
		testing.expect(t, !ok, tc.needle)
		checked.destroy_program(&program)

		found := false
		for item in diags.items {
			if len(item.message) >= len(tc.needle) {
				for i in 0 ..< len(item.message) - len(tc.needle) + 1 {
					if item.message[i:i + len(tc.needle)] == tc.needle {
						found = true
						break
					}
				}
			}
		}
		if !found {
			testing.expectf(t, false, "missing diagnostic containing %q", tc.needle)
		}
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

@(test)
test_check_allows_i64_min_literal :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
main :: proc() -> int {
	return -9223372036854775808
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	testing.expect_value(t, len(diags.items), 0)
}

@(test)
test_check_procs_bools_and_loops :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
is_even :: proc(n: int) -> bool {
	if n == 0 {
		return true
	}
	return is_odd(n - 1)
}
is_odd :: proc(n: int) -> bool {
	if n == 0 {
		return false
	}
	return is_even(n - 1)
}
main :: proc() {
	total := 0
	for i := 0; i < 10; i += 1 {
		if i % 2 == 0 {
			total += i
		} else {
			continue
		}
	}
	if is_even(total) {
		return
	}
}
`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(program.procs), 3)
	mi := proc_index(&program, "main")
	testing.expect_value(t, program.procs[mi].return_type, types.VOID)
	testing.expect(t, len(program.procs[mi].stmts) >= 2)
}

@(test)
test_check_floats :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
g: f64 = 1.5
h: f32 = 2
scale :: proc(a: f32, b: f32) -> f32 {
	return a * b + 1
}
main :: proc() -> int {
	x := 1.5
	y: f32 = 2
	y += 0.5
	z := x + 2
	w := scale(y - 1, 3.0)
	if y <= 2.0 && x != 3.0 {
		x = z * 2.0 + 0.25
	}
	return 0
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 2)
	testing.expect_value(t, program.globals[0].type, types.F64)
	testing.expect_value(t, program.globals[1].type, types.F32)
}
