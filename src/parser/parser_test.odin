package parser

import "core:testing"
import "core:math"
import "../source"
import "../diag"
import "../lexer"
import "../ast"

@(private)
parse_text :: proc(file: ^source.File, text: string, diags: ^diag.List) -> ^ast.File {
	source.file_init(file, "test.odin", text)
	tokens := lexer.lex_all(file, diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return nil
	}
	f, ok := parse(file, tokens, diags)
	if !ok {
		return nil
	}
	return f
}

@(test)
test_parse_arith_and_vars :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() -> int {
	x := 1 + 2 * 3
	y: int = (x - 4) / 2
	y = -y
	return y
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, f.package_name, "main")
	testing.expect_value(t, len(f.procs), 1)
	pd := f.procs[0]
	testing.expect_value(t, pd.name, "main")
	testing.expect(t, pd.return_type != nil && pd.return_type.kind == ast.Type_Expr_Kind.Named)
	testing.expect_value(t, pd.return_type.name, "int")
	testing.expect_value(t, len(pd.body), 4)

	// x := 1 + (2 * 3)
	init_expr := pd.body[0].expr
	testing.expect_value(t, init_expr.kind, ast.Expr_Kind.Binary)
	testing.expect_value(t, init_expr.binary_op, ast.Binary_Op.Add)
	testing.expect_value(t, init_expr.right.binary_op, ast.Binary_Op.Mul)

	testing.expect_value(t, pd.body[1].kind, ast.Stmt_Kind.Var_Decl)
	testing.expect(t, pd.body[1].type_expr != nil)
	testing.expect_value(t, pd.body[1].type_expr.name, "int")
	testing.expect_value(t, pd.body[2].kind, ast.Stmt_Kind.Assign)
	testing.expect_value(t, pd.body[2].expr.kind, ast.Expr_Kind.Unary)
	testing.expect_value(t, pd.body[3].kind, ast.Stmt_Kind.Return)
}

@(test)
test_parse_float_literals :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	x := 1.5e-2
	return 2E+4
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.procs), 1)
	x_expr := f.procs[0].body[0].expr
	testing.expect_value(t, x_expr.kind, ast.Expr_Kind.Float_Literal)
	testing.expect(t, math.abs(x_expr.float_value - 0.015) < 1e-9)
	ret_expr := f.procs[0].body[1].expr
	testing.expect_value(t, ret_expr.kind, ast.Expr_Kind.Float_Literal)
	testing.expect_value(t, ret_expr.float_value, f64(20000.0))
}

@(test)
test_parse_failures_do_not_leak :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, "package main\nmain :: proc() -> int { x := 1 + }", &diags)
	testing.expect(t, f == nil)
	testing.expect(t, len(diags.items) > 0)
}

@(test)
test_parse_params_control_flow_and_calls :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
add :: proc(a, b: int) -> int {
	return a + b
}
main :: proc() -> int {
	total := 0
	for i := 0; i < 10; i += 1 {
		if i % 2 == 0 && !false {
			total += add(i, 1)
		} else if i == 5 {
			break
		} else {
			continue
		}
	}
	return total
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.procs), 2)
	testing.expect_value(t, len(f.procs[0].params), 2)
	testing.expect_value(t, f.procs[0].params[0].name, "a")
	testing.expect_value(t, f.procs[0].params[1].name, "b")
	testing.expect_value(t, f.procs[0].params[1].type_expr.name, "int")
	testing.expect_value(t, len(f.procs[1].body), 3)
	loop := f.procs[1].body[1]
	testing.expect_value(t, loop.kind, ast.Stmt_Kind.For)
	testing.expect_value(t, loop.init.kind, ast.Stmt_Kind.Var_Decl)
	testing.expect(t, loop.cond != nil)
	testing.expect_value(t, loop.post.kind, ast.Stmt_Kind.Assign)
	testing.expect_value(t, len(loop.body), 1)
	if_stmt := loop.body[0]
	testing.expect_value(t, if_stmt.kind, ast.Stmt_Kind.If)
	testing.expect_value(t, if_stmt.cond.kind, ast.Expr_Kind.Binary)
	testing.expect_value(t, len(if_stmt.else_body), 1)
	testing.expect_value(t, if_stmt.else_body[0].kind, ast.Stmt_Kind.If)
}

@(test)
test_parse_imports :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
import "foo/bar"
import geo "geo"
main :: proc() {}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.imports), 2)
	testing.expect_value(t, f.imports[0].alias, "")
	testing.expect_value(t, f.imports[0].path, "foo/bar")
	testing.expect(t, f.imports[0].pos > 0)
	testing.expect_value(t, f.imports[1].alias, "geo")
	testing.expect_value(t, f.imports[1].path, "geo")
	testing.expect(t, f.imports[1].pos > f.imports[0].pos)
}

@(test)
test_parse_qualified_types_and_exprs :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc(p: geo.Point) -> geo.Point {
	geo.fn(1, 2)
	q := geo.Point{1, 2}
	x := p.x
	return p
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.procs), 1)
	pd := f.procs[0]
	testing.expect(t, pd.params[0].type_expr != nil)
	testing.expect_value(t, pd.params[0].type_expr.pkg, "geo")
	testing.expect_value(t, pd.params[0].type_expr.name, "Point")
	testing.expect(t, pd.return_type != nil)
	testing.expect_value(t, pd.return_type.pkg, "geo")
	testing.expect_value(t, pd.return_type.name, "Point")

	call := pd.body[0].expr
	testing.expect_value(t, call.kind, ast.Expr_Kind.Call)
	testing.expect_value(t, call.pkg, "geo")
	testing.expect_value(t, call.name, "fn")
	testing.expect(t, call.left == nil)
	testing.expect_value(t, len(call.args), 2)

	lit := pd.body[1].expr
	testing.expect_value(t, lit.kind, ast.Expr_Kind.Struct_Literal)
	testing.expect_value(t, lit.pkg, "geo")
	testing.expect_value(t, lit.name, "Point")
	testing.expect(t, lit.left == nil)
	testing.expect_value(t, len(lit.args), 2)

	field := pd.body[2].expr
	testing.expect_value(t, field.kind, ast.Expr_Kind.Field)
	testing.expect_value(t, field.pkg, "")
	testing.expect_value(t, field.name, "x")
	testing.expect(t, field.left != nil)
	testing.expect_value(t, field.left.kind, ast.Expr_Kind.Ident)
	testing.expect_value(t, field.left.name, "p")
}

@(test)
test_parse_variadic_foreign_proc :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(format: cstring, args: ..any) -> i32 ---
	foo :: proc(x: int, rest: ..int,) ---
}
main :: proc() {
	printf("%d\n", 42)
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.procs), 3)

	printf_pd := f.procs[0]
	testing.expect_value(t, printf_pd.name, "printf")
	testing.expect(t, printf_pd.is_foreign)
	testing.expect(t, printf_pd.variadic)
	testing.expect_value(t, len(printf_pd.params), 1)
	testing.expect_value(t, printf_pd.params[0].name, "format")
	testing.expect(t, printf_pd.return_type != nil)
	testing.expect_value(t, printf_pd.return_type.name, "i32")

	foo_pd := f.procs[1]
	testing.expect_value(t, foo_pd.name, "foo")
	testing.expect(t, foo_pd.is_foreign)
	testing.expect(t, foo_pd.variadic)
	testing.expect_value(t, len(foo_pd.params), 1)
	testing.expect_value(t, foo_pd.params[0].name, "x")

	main_pd := f.procs[2]
	testing.expect_value(t, main_pd.name, "main")
	testing.expect(t, !main_pd.is_foreign)
	testing.expect(t, !main_pd.variadic)
	testing.expect_value(t, len(main_pd.params), 0)
	testing.expect_value(t, len(main_pd.body), 1)
	call := main_pd.body[0].expr
	testing.expect_value(t, call.kind, ast.Expr_Kind.Call)
	testing.expect_value(t, len(call.args), 2)
}
