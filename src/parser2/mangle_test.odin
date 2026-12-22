// Regression tests for the fused nested-declaration mangling pass
// (docs/parser2_mangle_semantics.md). They pin the exact names it leaves
// behind, including the historical quirks the fused pass reproduces: a
// reference is only renamed when no local declaration shadows it on the path,
// declaration expressions ignore shadowing, and hoisted sibling procedures
// are matched by name regardless of the scope they were declared in.
package parser2

import "core:strings"
import "core:testing"

import "../ast"

@(private)
mangle_const :: proc(f: ^ast.File, name: string) -> ^ast.Const_Decl {
	for &cd in f.consts {
		if cd.name == name {
			return &cd
		}
	}
	return nil
}

@(private)
mangle_proc_ending :: proc(f: ^ast.File, suffix: string) -> ^ast.Proc {
	for &pd in f.procs {
		if strings.has_suffix(pd.name, suffix) {
			return &pd
		}
	}
	return nil
}

@(private)
mangle_main :: proc(f: ^ast.File) -> ^ast.Proc {
	for &pd in f.procs {
		if pd.name == "main" {
			return &pd
		}
	}
	return nil
}

// A local declaration inside a nested procedure shadows a sibling procedure
// of the enclosing body: the reference stays the local name, while the alias
// statement names the hoisted procedure.
@(test)
test_mangle_local_shadows_sibling_proc :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

main :: proc() {
	p :: proc() -> int { return 1 }
	q :: proc() -> int {
		p := 2
		return p
	}
	_ = p() + q()
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)
	main := mangle_main(f)
	q := mangle_proc_ending(f, "_q")
	testing.expect(t, main != nil && q != nil)
	testing.expect_value(t, len(main.body), 3)
	testing.expect_value(t, main.body[0].kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, main.body[0].name, "p")
	testing.expect(t, strings.has_prefix(main.body[0].expr.name, "__odinc_nested_"))
	testing.expect_value(t, len(q.body), 2)
	testing.expect_value(t, q.body[0].kind, ast.Stmt_Kind.Var_Decl)
	testing.expect_value(t, q.body[0].name, "p")
	testing.expect_value(t, q.body[1].kind, ast.Stmt_Kind.Return)
	testing.expect_value(t, q.body[1].expr.name, "p")
}

// An unshadowed call to a sibling procedure is renamed to its hoisted name.
@(test)
test_mangle_sibling_proc_call :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

main :: proc() {
	p :: proc() -> int { return 1 }
	q :: proc() -> int { return p() }
	_ = q()
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)
	p := mangle_proc_ending(f, "_p")
	q := mangle_proc_ending(f, "_q")
	testing.expect(t, p != nil && q != nil)
	testing.expect_value(t, len(q.body), 1)
	testing.expect_value(t, q.body[0].expr.kind, ast.Expr_Kind.Call)
	testing.expect_value(t, q.body[0].expr.name, p.name)
}

// Same-named declarations in sibling scopes get different mangled names, and
// a procedure's call resolves through the sibling rule by name order (the
// historical behaviour: the second block's b calls the first block's a).
@(test)
test_mangle_sibling_scopes :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

main :: proc() {
	{
		a :: proc() -> int { return 1 }
		b :: proc() -> int { return a() }
		_ = b()
	}
	{
		a :: proc() -> int { return 2 }
		b :: proc() -> int { return a() }
		_ = b()
	}
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)
	testing.expect_value(t, len(f.procs), 5) // main + 2 a + 2 b
	names := make(map[string]bool)
	defer delete(names)
	for pd in f.procs {
		names[pd.name] = true
	}
	testing.expect(t, names["__odinc_nested_1_a"])
	testing.expect(t, names["__odinc_nested_2_b"])
	testing.expect(t, names["__odinc_nested_3_a"])
	testing.expect(t, names["__odinc_nested_4_b"])
	b1 := mangle_proc_ending(f, "_2_b")
	b2 := mangle_proc_ending(f, "_4_b")
	testing.expect(t, b1 != nil && b2 != nil)
	testing.expect_value(t, b1.body[0].expr.name, "__odinc_nested_1_a")
	testing.expect_value(t, b2.body[0].expr.name, "__odinc_nested_1_a")
}

// A parameter shadows a hoisted name for the procedure's body only: the
// parameter type and the call argument are still renamed.
@(test)
test_mangle_param_shadow :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

main :: proc() {
	k :: 1
	f :: proc(k: int) -> int {
		return k
	}
	_ = f(k)
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)
	k := mangle_const(f, "k$nested2")
	fp := mangle_proc_ending(f, "_f")
	testing.expect(t, k != nil && fp != nil)
	testing.expect_value(t, len(fp.body), 1)
	testing.expect_value(t, fp.body[0].expr.name, "k")
	main := mangle_main(f)
	testing.expect(t, main != nil)
	call := main.body[2].expr
	testing.expect_value(t, call.kind, ast.Expr_Kind.Call)
	testing.expect_value(t, call.args[0].name, "k$nested2")
}

// Deeply nested constants are renamed deepest-first and the references in
// the body resolve to the innermost declaration.
@(test)
test_mangle_nested_const_chain :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

main :: proc() {
	x :: 1
	{
		x :: 2
		{
			x :: 3
			_ = x
		}
		_ = x
	}
	_ = x
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)
	testing.expect(t, mangle_const(f, "x$nested1") != nil)
	testing.expect(t, mangle_const(f, "x$nested2") != nil)
	testing.expect(t, mangle_const(f, "x$nested3") != nil)
	main := mangle_main(f)
	testing.expect(t, main != nil)
	// Outer block: the second nested block, then the outer reference.
	testing.expect_value(t, main.body[1].kind, ast.Stmt_Kind.Block)
	testing.expect_value(t, main.body[2].expr.name, "x$nested3")
	mid := main.body[1]
	testing.expect_value(t, mid.body[2].expr.name, "x$nested2")
	inner := mid.body[1]
	testing.expect_value(t, inner.body[1].expr.name, "x$nested1")
}

// A constant whose initializer names a procedure declared in the same body is
// rewritten to the hoisted procedure name.
@(test)
test_mangle_const_names_later_proc :: proc(t: ^testing.T) {
	f, ok := lower_text(t, `package test

main :: proc() {
	h :: proc() {}
	y :: h
	_ = y
}
`)
	if !ok || f == nil {
		return
	}
	defer ast.destroy_file(f)
	h := mangle_proc_ending(f, "_h")
	y := mangle_const(f, "y$nested2")
	testing.expect(t, h != nil && y != nil)
	testing.expect_value(t, y.expr.name, h.name)
}
