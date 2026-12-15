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

@(test)
test_parse_keyed_struct_literals :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	a := Point{x = 1, y = 2}
	b := Point{x = 1}
	c := geo.Point{y = 2, x = 3,}
	d := Point{1, 2}
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	body := f.procs[0].body
	testing.expect_value(t, len(body), 4)

	a := body[0].expr
	testing.expect_value(t, a.kind, ast.Expr_Kind.Struct_Literal)
	testing.expect_value(t, len(a.args), 2)
	testing.expect_value(t, len(a.arg_names), 2)
	testing.expect_value(t, a.arg_names[0], "x")
	testing.expect_value(t, a.arg_names[1], "y")

	b := body[1].expr
	testing.expect_value(t, b.kind, ast.Expr_Kind.Struct_Literal)
	testing.expect_value(t, len(b.args), 1)
	testing.expect_value(t, len(b.arg_names), 1)
	testing.expect_value(t, b.arg_names[0], "x")

	c := body[2].expr
	testing.expect_value(t, c.kind, ast.Expr_Kind.Struct_Literal)
	testing.expect_value(t, c.pkg, "geo")
	testing.expect_value(t, c.name, "Point")
	testing.expect_value(t, len(c.args), 2)
	testing.expect_value(t, len(c.arg_names), 2)
	testing.expect_value(t, c.arg_names[0], "y")
	testing.expect_value(t, c.arg_names[1], "x")

	d := body[3].expr
	testing.expect_value(t, d.kind, ast.Expr_Kind.Struct_Literal)
	testing.expect_value(t, len(d.args), 2)
	testing.expect_value(t, len(d.arg_names), 0)

	// Existing qualified positional literal remains positional.
	file2: source.File
	defer source.file_destroy(&file2)
	diags2: diag.List
	defer diag.destroy(&diags2)
	f2 := parse_text(&file2, `package main
main :: proc() {
	q := geo.Point{1, 2}
}`, &diags2)
	if !testing.expect(t, f2 != nil) {
		return
	}
	defer ast.destroy_file(f2)
	q := f2.procs[0].body[0].expr
	testing.expect_value(t, len(q.args), 2)
	testing.expect_value(t, len(q.arg_names), 0)
}

@(test)
test_parse_struct_literal_key_errors :: proc(t: ^testing.T) {
	cases := []string{
		`package main
main :: proc() {
	p := Point{x = 1, 2}
}`,
		`package main
main :: proc() {
	p := Point{1, x = 2}
}`,
		`package main
main :: proc() {
	a := [2]int{x = 1, 2}
}`,
	}
	for text in cases {
		file: source.File
		diags: diag.List
		f := parse_text(&file, text, &diags)
		testing.expect(t, f == nil)
		testing.expect(t, len(diags.items) > 0)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

@(test)
test_parse_defer_statements :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	defer puts("bye")
	defer {
		puts("a")
		puts("b")
	}
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	body := f.procs[0].body
	testing.expect_value(t, len(body), 2)

	call_defer := body[0]
	testing.expect_value(t, call_defer.kind, ast.Stmt_Kind.Defer)
	testing.expect(t, call_defer.expr != nil)
	testing.expect_value(t, call_defer.expr.kind, ast.Expr_Kind.Call)
	testing.expect_value(t, call_defer.expr.name, "puts")
	testing.expect_value(t, len(call_defer.body), 0)

	block_defer := body[1]
	testing.expect_value(t, block_defer.kind, ast.Stmt_Kind.Defer)
	testing.expect(t, block_defer.expr == nil)
	testing.expect_value(t, len(block_defer.body), 2)
	for s in block_defer.body {
		testing.expect_value(t, s.kind, ast.Stmt_Kind.Expr)
		testing.expect_value(t, s.expr.kind, ast.Expr_Kind.Call)
	}
}

@(test)
test_parse_multi_returns_and_assignments :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
f :: proc(a, b: int) -> (int, int) {
	return a, b
}
g :: proc() -> (x, y: int) {
	x = 1
	y = 2
	return
}
h :: proc() -> (name: string, n: int) {
	return "ok", 3
}
main :: proc() {
	a, b := f(1, 2)
	a, b = b, a
	c, d: int = f(a, b)
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.procs), 4)

	fp := f.procs[0]
	testing.expect(t, fp.return_type == nil)
	testing.expect_value(t, len(fp.returns), 2)
	testing.expect_value(t, fp.returns[0].name, "")
	testing.expect_value(t, fp.returns[0].type_expr.name, "int")
	testing.expect_value(t, fp.returns[1].type_expr.name, "int")
	testing.expect_value(t, len(fp.body), 1)
	testing.expect_value(t, fp.body[0].kind, ast.Stmt_Kind.Return)
	testing.expect(t, fp.body[0].expr == nil)
	testing.expect_value(t, len(fp.body[0].exprs), 2)

	gp := f.procs[1]
	testing.expect_value(t, len(gp.returns), 2)
	testing.expect_value(t, gp.returns[0].name, "x")
	testing.expect_value(t, gp.returns[1].name, "y")
	testing.expect_value(t, gp.body[2].kind, ast.Stmt_Kind.Return)
	testing.expect(t, gp.body[2].expr == nil)
	testing.expect_value(t, len(gp.body[2].exprs), 0)

	hp := f.procs[2]
	testing.expect_value(t, len(hp.returns), 2)
	testing.expect_value(t, hp.returns[0].name, "name")
	testing.expect_value(t, hp.returns[0].type_expr.name, "string")
	testing.expect_value(t, hp.returns[1].name, "n")
	testing.expect_value(t, hp.returns[1].type_expr.name, "int")

	body := f.procs[3].body
	testing.expect_value(t, len(body), 3)
	decl := body[0]
	testing.expect_value(t, decl.kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, len(decl.names), 2)
	testing.expect_value(t, decl.names[0], "a")
	testing.expect_value(t, decl.names[1], "b")
	testing.expect(t, decl.expr != nil && decl.expr.kind == ast.Expr_Kind.Call)

	assign := body[1]
	testing.expect_value(t, assign.kind, ast.Stmt_Kind.Assign)
	testing.expect_value(t, len(assign.lhs_list), 2)
	testing.expect_value(t, len(assign.exprs), 2)

	typed := body[2]
	testing.expect_value(t, typed.kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, len(typed.names), 2)
	testing.expect(t, typed.type_expr != nil && typed.type_expr.name == "int")
	testing.expect(t, typed.expr != nil && typed.expr.kind == ast.Expr_Kind.Call)
}

@(test)
test_parse_switch :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	x := 2
	switch x {
	case 1: x = 10
	case 2, 3:
		x = 20
	case:
		x = 30
	}
	switch {
	case x < 0: x = 1
	case x == 0:
	case: x = 2
	}
	switch x {}
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	body := f.procs[0].body
	testing.expect_value(t, len(body), 4)
	sw := body[1]
	testing.expect_value(t, sw.kind, ast.Stmt_Kind.Switch)
	testing.expect(t, sw.expr != nil && sw.expr.kind == ast.Expr_Kind.Ident)
	testing.expect_value(t, len(sw.cases), 3)
	testing.expect_value(t, len(sw.cases[0].values), 1)
	testing.expect_value(t, len(sw.cases[0].body), 1)
	testing.expect_value(t, len(sw.cases[1].values), 2)
	testing.expect_value(t, len(sw.cases[1].body), 1)
	testing.expect(t, sw.cases[2].is_default)
	testing.expect_value(t, len(sw.cases[2].values), 0)
	testing.expect_value(t, len(sw.cases[2].body), 1)

	tagless := body[2]
	testing.expect_value(t, tagless.kind, ast.Stmt_Kind.Switch)
	testing.expect(t, tagless.expr == nil)
	testing.expect_value(t, len(tagless.cases), 3)
	testing.expect_value(t, len(tagless.cases[1].body), 0)
	testing.expect(t, tagless.cases[2].is_default)

	empty := body[3]
	testing.expect_value(t, empty.kind, ast.Stmt_Kind.Switch)
	testing.expect_value(t, len(empty.cases), 0)
}

@(test)
test_parse_switch_failure_cleans_up :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, "package main\nmain :: proc() { switch 1 { case 1: x := } }", &diags)
	testing.expect(t, f == nil)
	testing.expect(t, len(diags.items) > 0)
}
