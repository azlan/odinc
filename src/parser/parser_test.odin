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
