package parser

import "core:fmt"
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
test_parse_run_directive :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
X :: #run f(1)
Y :: #run(f(2))
Z :: #run f(3) + 4
main :: proc() {}
`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.consts), 3)
	// `#run f(1)`: the call itself carries the marker.
	testing.expect_value(t, f.consts[0].expr.kind, ast.Expr_Kind.Call)
	testing.expect(t, f.consts[0].expr.is_run)
	// `#run(f(2))`: parentheses only group; the call is still marked.
	testing.expect_value(t, f.consts[1].expr.kind, ast.Expr_Kind.Call)
	testing.expect(t, f.consts[1].expr.is_run)
	// `#run` binds to the primary expression, not the whole `+ 4`.
	testing.expect_value(t, f.consts[2].expr.kind, ast.Expr_Kind.Binary)
	testing.expect(t, !f.consts[2].expr.is_run)
	testing.expect(t, f.consts[2].expr.left.is_run)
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
	testing.expect_value(t, call.pkg, "")
	testing.expect_value(t, call.name, "")
	testing.expect(t, call.left != nil)
	if call.left != nil {
		testing.expect_value(t, call.left.kind, ast.Expr_Kind.Field)
		testing.expect_value(t, call.left.name, "fn")
		testing.expect(t, call.left.left != nil)
		if call.left.left != nil {
			testing.expect_value(t, call.left.left.kind, ast.Expr_Kind.Ident)
			testing.expect_value(t, call.left.left.name, "geo")
		}
	}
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
	testing.expect_value(t, len(printf_pd.params), 2)
	testing.expect_value(t, printf_pd.params[0].name, "format")
	testing.expect_value(t, printf_pd.params[1].name, "args")
	testing.expect(t, printf_pd.params[1].variadic)
	testing.expect(t, printf_pd.return_type != nil)
	testing.expect_value(t, printf_pd.return_type.name, "i32")

	foo_pd := f.procs[1]
	testing.expect_value(t, foo_pd.name, "foo")
	testing.expect(t, foo_pd.is_foreign)
	testing.expect(t, foo_pd.variadic)
	testing.expect_value(t, len(foo_pd.params), 2)
	testing.expect_value(t, foo_pd.params[0].name, "x")
	testing.expect(t, foo_pd.params[1].variadic)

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
	testing.expect(t, call_defer.expr == nil)
	testing.expect_value(t, len(call_defer.body), 1)
	testing.expect_value(t, call_defer.body[0].kind, ast.Stmt_Kind.Expr)
	testing.expect_value(t, call_defer.body[0].expr.kind, ast.Expr_Kind.Call)
	testing.expect_value(t, call_defer.body[0].expr.name, "puts")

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

@(test)
test_parse_uninitialized_declarations :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
g: int
p: ^Point
s: string
arr: [3]f64
st: MyStruct
sl: []int
c: cstring
existing: int = 1
existing2 := 2
main :: proc() {
	x: int
	p: ^Point
	s: string
	arr: [3]f64
	st: MyStruct
	sl: []int
	a, b: int
	semi: u8; after_semi := 1
	y := 2
	z: f64 = 3.5
	u, v := 1, 2
	w, k: int = 3, 4
	endvar: bool
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.globals), 9)

	expect_global_nil_expr :: proc(t: ^testing.T, gd: ast.Global_Decl, name: string) {
		testing.expect_value(t, gd.name, name)
		testing.expect(t, gd.type_expr != nil)
		testing.expect(t, gd.expr == nil)
	}

	expect_global_nil_expr(t, f.globals[0], "g")
	testing.expect_value(t, f.globals[0].type_expr.kind, ast.Type_Expr_Kind.Named)
	testing.expect_value(t, f.globals[0].type_expr.name, "int")
	expect_global_nil_expr(t, f.globals[1], "p")
	testing.expect_value(t, f.globals[1].type_expr.kind, ast.Type_Expr_Kind.Pointer)
	testing.expect_value(t, f.globals[1].type_expr.elem.name, "Point")
	expect_global_nil_expr(t, f.globals[2], "s")
	testing.expect_value(t, f.globals[2].type_expr.name, "string")
	expect_global_nil_expr(t, f.globals[3], "arr")
	testing.expect_value(t, f.globals[3].type_expr.kind, ast.Type_Expr_Kind.Array)
	testing.expect_value(t, f.globals[3].type_expr.array_len, 3)
	testing.expect_value(t, f.globals[3].type_expr.elem.name, "f64")
	expect_global_nil_expr(t, f.globals[4], "st")
	testing.expect_value(t, f.globals[4].type_expr.name, "MyStruct")
	expect_global_nil_expr(t, f.globals[5], "sl")
	testing.expect_value(t, f.globals[5].type_expr.kind, ast.Type_Expr_Kind.Slice)
	testing.expect_value(t, f.globals[5].type_expr.elem.name, "int")
	expect_global_nil_expr(t, f.globals[6], "c")
	testing.expect_value(t, f.globals[6].type_expr.name, "cstring")
	testing.expect_value(t, f.globals[7].name, "existing")
	testing.expect(t, f.globals[7].expr != nil)
	testing.expect_value(t, f.globals[7].expr.kind, ast.Expr_Kind.Int_Literal)
	testing.expect_value(t, f.globals[8].name, "existing2")
	testing.expect(t, f.globals[8].type_expr == nil)
	testing.expect(t, f.globals[8].expr != nil)

	testing.expect_value(t, len(f.procs), 1)
	body := f.procs[0].body
	testing.expect_value(t, len(body), 14)

	testing.expect_value(t, body[0].kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, body[0].name, "x")
	testing.expect(t, body[0].type_expr != nil && body[0].type_expr.name == "int")
	testing.expect(t, body[0].expr == nil)

	testing.expect_value(t, body[1].kind, ast.Stmt_Kind.Var_Decl)
	testing.expect(t, body[1].type_expr != nil && body[1].type_expr.kind == ast.Type_Expr_Kind.Pointer)
	testing.expect(t, body[1].expr == nil)
	testing.expect(t, body[2].type_expr != nil && body[2].type_expr.name == "string")
	testing.expect(t, body[2].expr == nil)
	testing.expect(t, body[3].type_expr != nil && body[3].type_expr.kind == ast.Type_Expr_Kind.Array)
	testing.expect(t, body[3].type_expr.array_len == 3 && body[3].type_expr.elem.name == "f64")
	testing.expect(t, body[3].expr == nil)
	testing.expect(t, body[4].type_expr != nil && body[4].type_expr.name == "MyStruct")
	testing.expect(t, body[4].expr == nil)
	testing.expect(t, body[5].type_expr != nil && body[5].type_expr.kind == ast.Type_Expr_Kind.Slice)
	testing.expect(t, body[5].type_expr.elem.name == "int")
	testing.expect(t, body[5].expr == nil)

	multi_uninit := body[6]
	testing.expect_value(t, multi_uninit.kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, len(multi_uninit.names), 2)
	testing.expect_value(t, multi_uninit.names[0], "a")
	testing.expect_value(t, multi_uninit.names[1], "b")
	testing.expect(t, multi_uninit.type_expr != nil && multi_uninit.type_expr.name == "int")
	testing.expect(t, multi_uninit.expr == nil)
	testing.expect_value(t, len(multi_uninit.exprs), 0)

	testing.expect_value(t, body[7].name, "semi")
	testing.expect(t, body[7].type_expr != nil && body[7].type_expr.name == "u8")
	testing.expect(t, body[7].expr == nil)
	testing.expect_value(t, body[8].name, "after_semi")
	testing.expect(t, body[8].expr != nil && body[8].expr.kind == ast.Expr_Kind.Int_Literal)
	testing.expect(t, body[9].name == "y" && body[9].type_expr == nil && body[9].expr != nil)
	testing.expect(t, body[10].name == "z" && body[10].type_expr != nil && body[10].expr != nil)

	multi_short := body[11]
	testing.expect_value(t, len(multi_short.names), 2)
	testing.expect(t, multi_short.type_expr == nil)
	testing.expect_value(t, len(multi_short.exprs), 2)

	multi_typed := body[12]
	testing.expect_value(t, len(multi_typed.names), 2)
	testing.expect(t, multi_typed.type_expr != nil && multi_typed.type_expr.name == "int")
	testing.expect_value(t, len(multi_typed.exprs), 2)

	testing.expect(t, body[13].name == "endvar" && body[13].type_expr != nil && body[13].type_expr.name == "bool" && body[13].expr == nil)
}

@(test)
test_parse_uninitialized_declarations_require_types :: proc(t: ^testing.T) {
	cases := []string{
		`package main
main :: proc() { x: }`,
		`package main
g: = 1
main :: proc() {}`,
		`package main
main :: proc() { a, b := }`,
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
test_parse_nil_literal :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	p: ^int = nil
	if p == nil {
		p = nil
	}
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	body := f.procs[0].body
	testing.expect_value(t, len(body), 2)
	testing.expect_value(t, body[0].expr.kind, ast.Expr_Kind.Nil_Literal)
	cond := body[1].cond
	testing.expect_value(t, cond.kind, ast.Expr_Kind.Binary)
	testing.expect_value(t, cond.binary_op, ast.Binary_Op.Eq)
	testing.expect_value(t, cond.right.kind, ast.Expr_Kind.Nil_Literal)
	testing.expect_value(t, body[1].body[0].expr.kind, ast.Expr_Kind.Nil_Literal)
}

@(test)
test_parse_collection_for_loops :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
make_arr :: proc() -> [2]int {
	return [2]int{1, 2}
}
main :: proc() -> int {
	total := 0
	for v in make_arr() {
		total += v
	}
	for v, i in make_arr() {
		total += i + v
	}
	for b in "abc" {
		total += int(b)
	}
	for i in 0..<3 {
		total += i
	}
	for i in 1..=3 {
		total += i
	}
	return total
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.procs), 2)
	body := f.procs[1].body
	testing.expect_value(t, len(body), 7)

	// One-variable form: for v in make_arr() { total += v } (call -> For_Iter)
	block1 := body[1]
	testing.expect_value(t, block1.kind, ast.Stmt_Kind.For_Iter)
	testing.expect_value(t, len(block1.names), 1)
	testing.expect_value(t, block1.names[0], "v")
	testing.expect_value(t, block1.expr.kind, ast.Expr_Kind.Call)
	testing.expect_value(t, block1.expr.name, "make_arr")
	testing.expect_value(t, len(block1.expr.args), 0)
	testing.expect_value(t, len(block1.body), 1)
	testing.expect_value(t, block1.body[0].kind, ast.Stmt_Kind.Assign)

	// Two-variable form: for v, i in make_arr() { total += i + v }
	block2 := body[2]
	testing.expect_value(t, block2.kind, ast.Stmt_Kind.For_Iter)
	testing.expect_value(t, len(block2.names), 2)
	testing.expect_value(t, block2.names[0], "v")
	testing.expect_value(t, block2.names[1], "i")
	testing.expect_value(t, block2.expr.kind, ast.Expr_Kind.Call)
	testing.expect_value(t, len(block2.body), 1)

	// String collection uses the same For_Iter form (lowered later by sema).
	block3 := body[3]
	testing.expect_value(t, block3.kind, ast.Stmt_Kind.For_Iter)
	testing.expect_value(t, block3.names[0], "b")
	testing.expect_value(t, block3.expr.kind, ast.Expr_Kind.String_Literal)
	testing.expect_value(t, block3.body[0].kind, ast.Stmt_Kind.Assign)

	// Exclusive range loop remains unchanged.
	block4 := body[4]
	testing.expect_value(t, block4.kind, ast.Stmt_Kind.Block)
	testing.expect_value(t, block4.body[0].kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, block4.body[0].name, "__range_end_1")
	range_loop := block4.body[1]
	testing.expect_value(t, range_loop.kind, ast.Stmt_Kind.For)
	testing.expect_value(t, range_loop.init.kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, range_loop.init.name, "i")
	testing.expect_value(t, range_loop.cond.binary_op, ast.Binary_Op.Lt)
	testing.expect_value(t, range_loop.cond.left.name, "i")
	testing.expect_value(t, range_loop.cond.right.name, "__range_end_1")
	testing.expect_value(t, len(range_loop.body), 1)

	// Inclusive range loop remains unchanged.
	block5 := body[5]
	testing.expect_value(t, block5.kind, ast.Stmt_Kind.Block)
	testing.expect_value(t, block5.body[0].name, "__range_end_2")
	range_loop2 := block5.body[1]
	testing.expect_value(t, range_loop2.cond.binary_op, ast.Binary_Op.Le)
	testing.expect_value(t, len(range_loop2.body), 1)
}

@(test)
test_parse_nested_collection_for_loops :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	rows := [2][2]int{[2]int{1, 2}, [2]int{3, 4}}
	total := 0
	for i, row in rows {
		for x, j in row {
			total += i + j + x
		}
	}
	for k := 0; k < 2; k += 1 {
		total += k
	}
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	body := f.procs[0].body
	testing.expect_value(t, len(body), 4)

	outer := body[2]
	testing.expect_value(t, outer.kind, ast.Stmt_Kind.For_Iter)
	testing.expect_value(t, len(outer.names), 2)
	testing.expect_value(t, outer.names[0], "i")
	testing.expect_value(t, outer.names[1], "row")
	testing.expect_value(t, outer.expr.kind, ast.Expr_Kind.Ident)
	testing.expect_value(t, outer.expr.name, "rows")
	testing.expect_value(t, len(outer.body), 1)

	inner := outer.body[0]
	testing.expect_value(t, inner.kind, ast.Stmt_Kind.For_Iter)
	testing.expect_value(t, len(inner.names), 2)
	testing.expect_value(t, inner.names[0], "x")
	testing.expect_value(t, inner.names[1], "j")
	testing.expect_value(t, inner.expr.name, "row")
	testing.expect_value(t, len(inner.body), 1)
	testing.expect_value(t, inner.body[0].kind, ast.Stmt_Kind.Assign)

	// C-style loop disambiguation still parses as a normal for loop.
	c_loop := body[3]
	testing.expect_value(t, c_loop.kind, ast.Stmt_Kind.For)
	testing.expect_value(t, c_loop.init.name, "k")
	testing.expect_value(t, len(c_loop.body), 1)
}

@(test)
test_parse_collection_for_failure_cases :: proc(t: ^testing.T) {
	cases := []string{
		`package main
main :: proc() {
	for v in {
	}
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

// --- Regression tests for constructs the production parser used to reject or
// crash on when parsing the official Odin corpus. ---

@(test)
test_parse_foreign_import_without_alias :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
foreign import "system:m"
foreign import env "odin_env"
`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.foreign_libs), 2)
	testing.expect_value(t, f.foreign_libs[0].alias, "")
	testing.expect_value(t, f.foreign_libs[0].spec, "system:m")
	testing.expect_value(t, f.foreign_libs[1].alias, "env")
}

@(test)
test_parse_asm_declarations :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
global_asm :: asm($K: i64) -> (r: u64) [r = %rax, #clobber %rax] { mov r, K }
main :: proc() {
	local_asm :: asm() -> ! [ #preserve %rbx ] { xor %eax, %eax }
	_ = local_asm
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	// global_asm, main, then the nested local_asm appended at the end.
	testing.expect_value(t, len(f.procs), 3)
	testing.expect(t, f.procs[0].is_asm)
	testing.expect(t, f.procs[2].is_asm)
}

@(test)
test_parse_struct_poly_params_without_dollar :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
Wrapper :: struct(T: typeid) { value: T }
Strings :: struct($s: [3]string) {}
`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.structs), 2)
	testing.expect_value(t, len(f.structs[0].poly_names), 1)
	testing.expect_value(t, f.structs[0].poly_names[0], "T")
	testing.expect_value(t, f.structs[0].poly_constraints[0], "typeid")
	testing.expect_value(t, f.structs[1].poly_names[0], "s")
}

@(test)
test_parse_bit_set_array_backing :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
E :: enum { A, B }
Set :: bit_set[E; [4]u64]
Ranged :: bit_set[5..<130; [3]u64]
`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(f.bit_sets), 2)
	testing.expect_value(t, f.bit_sets[0].type_expr.array_len, 256)
}

@(test)
test_parse_simd_dynamic_length :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	a := #simd[?]i32{1, 2, 3, 4}
	_ = a
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
}

@(test)
test_parse_range_loop_two_vars :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	for v, i in 2..<5 {
		_ = v + i
	}
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	block := f.procs[0].body[0]
	testing.expect_value(t, block.kind, ast.Stmt_Kind.Block)
	// [index counter, end bound, for loop]
	testing.expect_value(t, len(block.body), 3)
	testing.expect_value(t, block.body[0].kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, block.body[0].name, "i")
	loop := block.body[2]
	testing.expect_value(t, loop.kind, ast.Stmt_Kind.For)
	testing.expect_value(t, loop.init.name, "v")
	testing.expect_value(t, loop.post.kind, ast.Stmt_Kind.Assign)
	testing.expect_value(t, len(loop.post.lhs_list), 2)
	testing.expect_value(t, len(loop.post.exprs), 2)
}

@(test)
test_parse_prefix_star_deref :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	arr := [2]int{1, 2}
	_ = **arr
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	expr := f.procs[0].body[1].expr
	testing.expect_value(t, expr.kind, ast.Expr_Kind.Deref)
	testing.expect_value(t, expr.left.kind, ast.Expr_Kind.Deref)
}

@(test)
test_parse_defer_proc_literal :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	x := 0
	defer proc(n: ^int) {
		n^ += 1
	}(&x)
	_ = x
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, f.procs[0].body[1].kind, ast.Stmt_Kind.Defer)
}

@(test)
test_parse_using_declaration :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	file.feature_using_stmt = true
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
Foo :: struct { a: int }
main :: proc() {
	using g := Foo{a = 7}
	_ = a
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	stmt := f.procs[0].body[0]
	testing.expect_value(t, stmt.kind, ast.Stmt_Kind.Var_Decl)
	testing.expect(t, stmt.is_using)
}

@(test)
test_parse_mixed_struct_literal_fields :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
Pair :: struct { x: int, y: int }
M :: Pair{1, y = 2}
`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	e := f.consts[0].expr
	testing.expect_value(t, e.kind, ast.Expr_Kind.Struct_Literal)
	testing.expect_value(t, len(e.args), 2)
	testing.expect_value(t, e.arg_names[0], "")
	testing.expect_value(t, e.arg_names[1], "y")
}

@(test)
test_parse_compound_literal_after_call :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
Foo :: struct($n: int) { number: int }
F :: Foo(4){number = 1}
`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	e := f.consts[0].expr
	// Const initializers parse through the type-first path, which builds an
	// aggregate literal carrying the instantiated type.
	testing.expect_value(t, e.type_expr.name, "Foo")
	testing.expect_value(t, len(e.type_expr.type_args), 1)
	testing.expect_value(t, len(e.args), 1)
	testing.expect_value(t, len(e.key_exprs), 1)
}

@(test)
test_parse_else_when :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
COND :: true
main :: proc() {
	if COND {
	} else when !COND {
	}
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)

	testing.expect_value(t, len(diags.items), 0)
	if_stmt := f.procs[0].body[0]
	testing.expect_value(t, if_stmt.kind, ast.Stmt_Kind.If)
	testing.expect_value(t, len(if_stmt.else_body), 1)
	testing.expect_value(t, if_stmt.else_body[0].kind, ast.Stmt_Kind.When)
}

// The parser used to free a procedure type's parameter buffer twice: once on
// the error path and again from destroy_file.
@(test)
test_parse_proc_type_error_teardown :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	r: proc(x: int) -> (y: )
	_ = r
}`, &diags)
	testing.expect(t, f == nil)
	testing.expect(t, len(diags.items) > 0)
}

// #directory used to register its bytes both on the expression node and in the
// file's owned_bytes list, so tearing the AST down freed them twice.
@(test)
test_destroy_file_directive_bytes_once :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
DIR :: #directory
A :: "a" + "b"
B :: "c" + "d"
`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	ast.destroy_file(f)
}

// Constant expressions live in the parser's expression chunks; destroy_file
// must free them before the chunks they point into.
@(test)
test_destroy_file_const_exprs_before_chunks :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
A :: "x" + "y"
B :: "z" + "w"
C :: A + B
G: string = A
E :: enum { M = 1, N = 2 }
`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	ast.destroy_file(f)
}

// A '(' on the line after a type name is a new statement, not a type argument
// list: `res: [dynamic]Token` followed by `(^Raw)(&res)^ = ...` used to parse
// the cast as `Token(...)` and fail in sema with "unknown generic type".
@(test)
test_parse_type_stops_at_newline_before_paren :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f := parse_text(&file, `package main
main :: proc() {
	res: [dynamic]Token
	(^Raw)(&res)^ = Raw{}
}`, &diags)
	if !testing.expect(t, f != nil) {
		return
	}
	defer ast.destroy_file(f)
	testing.expect_value(t, len(diags.items), 0)
	pd := f.procs[0]
	testing.expect_value(t, len(pd.body), 2)
	decl_te := pd.body[0].type_expr
	testing.expect(t, decl_te != nil && decl_te.kind == ast.Type_Expr_Kind.Dynamic)
	if decl_te != nil && decl_te.elem != nil {
		testing.expect_value(t, decl_te.elem.kind, ast.Type_Expr_Kind.Named)
		testing.expect_value(t, decl_te.elem.name, "Token")
		testing.expect_value(t, len(decl_te.elem.type_args), 0)
	}
}

// `do` one-statement bodies for if/when/for (and else), matching the official
// parser: accepted forms parse, while block bodies, empty bodies and bodies on
// the next line are rejected with a diagnostic.
@(test)
test_parse_do_bodies :: proc(t: ^testing.T) {
	accepted := []string{
		`package main
main :: proc() {
	x := 0
	if true do x = 4
	for i := 0; i < 3; i += 1 do x += i
	for x < 10 do x += 1
	for v in 0..<3 do x += v
	for do return
	when true do x = 4
	if false do x = 1
	else do x = 2
}`,
	}
	for text in accepted {
		file: source.File
		diags: diag.List
		f := parse_text(&file, text, &diags)
		testing.expectf(t, f != nil, "expected do form to parse:\n%s", text)
		if f != nil {
			ast.destroy_file(f)
		}
		diag.destroy(&diags)
		source.file_destroy(&file)
	}

	rejected := []string{
		"package main\nmain :: proc() { if true do { } }",
		"package main\nmain :: proc() { if true do\n\tx := 1\n\t_ = x }",
		"package main\nmain :: proc() { if true do ; }",
	}
	for text in rejected {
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
test_lazy_body_span_decl_kinds :: proc(t: ^testing.T) {
	// A body is only safe to defer when re-parsing it later cannot create
	// nested declarations: those lists are handed to the file and freed
	// before deferred bodies are fetched.
	body_safe :: proc(t: ^testing.T, body: string, want: bool) {
		file: source.File
		defer source.file_destroy(&file)
		diags: diag.List
		defer diag.destroy(&diags)
		text := fmt.aprintf("package main\nmain :: proc() %s", body)
		defer delete(text)
		source.file_init(&file, "test.odin", text)
		tokens := lexer.lex_all(&file, &diags)
		defer delete(tokens)
		open := -1
		for tok, i in tokens {
			if tok.kind == .LBrace {
				open = i
				break
			}
		}
		if !testing.expect(t, open >= 0) {
			return
		}
		_, safe := lazy_body_span(&file, tokens, open)
		testing.expectf(t, safe == want, "expected safe=%v for body:\n%s", want, body)
	}

	// Typed constants are nested declarations without a `::` token.
	body_safe(t, `{
	V : i16 : 3329
	_ = V
}`, false)
	body_safe(t, `{
	if true {
		V : i16 : 3329
		_ = V
	}
}`, false)
	// Switch case labels and ternaries must not disable deferral.
	body_safe(t, `{
	switch T {
	case A:
		x = 2
	case B:
		x = 3
	}
}`, true)
	body_safe(t, `{
	a := 1
	b := a > 0 ? a : 2
	c := a > 1 ? a : 3
	_ = b + c
}`, true)
	// Plain statements and explicitly typed variables stay deferrable.
	body_safe(t, `{
	x: int = 1
	_ = x
}`, true)
}
