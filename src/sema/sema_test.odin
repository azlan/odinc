package sema

import "core:testing"
import "core:fmt"
import "core:strings"
import "../source"
import "../diag"
import "../lexer2"
import "../parser2"
import "../ast"
import "../checked"
import "../strtab"
import "../types"

@(private)
check_text :: proc(file: ^source.File, text: string, diags: ^diag.List) -> (checked.Program, bool) {
	source.file_init(file, "test.odin", text)
	tokens := lexer2.lex_all(file, diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return {}, false
	}
	p2file := new(parser2.File)
	p2ok: bool
	p2file^, p2ok = parser2.parse_official(file, tokens, diags, false)
	if !p2ok {
		parser2.destroy_file(p2file)
		free(p2file)
		return {}, false
	}
	f, lowered := parser2.lower_file(p2file, file, diags, nil, 0, nil, nil, nil)
	parser2.destroy_file(p2file)
	free(p2file)
	if !lowered || f == nil {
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
	testing.expect_value(t, len(main_p.locals), 3) // x, y, context
	testing.expect_value(t, len(main_p.stmts), 4)
	testing.expect_value(t, main_p.stmts[2].kind, checked.Stmt_Kind.Assign)
	// `add` is a tiny single-return procedure, so the automatic inliner
	// replaces the call with `x + y`.
	testing.expect_value(t, main_p.stmts[2].expr.kind, checked.Expr_Kind.Binary)
	testing.expect_value(t, main_p.stmts[3].expr.kind, checked.Expr_Kind.Local)
}

@(test)
test_inline_checked_tree :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
sq :: #force_inline proc(x: int) -> int {
	return x * x
}
no :: #force_no_inline proc(x: int) -> int {
	return x - 1
}
idcall :: proc(x: int) -> int {
	return x
}
bump :: proc(c: ^int) -> int {
	c^ += 1
	return c^
}
named :: #force_inline proc(x: int) -> (r: int) {
	return
}
main :: proc() -> int {
	a := sq(3)
	b := no(5)
	c := idcall(bump(&a))
	d := named(5)
	return a + b + c + d
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	main_p := &program.procs[mi]
	// sq(3): force-inlined, so no call to sq survives.
	sq_i := proc_index(&program, "sq")
	testing.expect(t, sq_i >= 0 && !stmts_have_call(main_p.stmts[:], sq_i), "sq call was not inlined")
	// no(5): #force_no_inline keeps the call.
	no_i := proc_index(&program, "no")
	testing.expect(t, no_i >= 0 && stmts_have_call(main_p.stmts[:], no_i), "force_no_inline call was inlined")
	// named(5): the checker desugars the bare return into an explicit return
	// of the named result local, so the splicer can reproduce it with its
	// result temp.
	named_i := proc_index(&program, "named")
	testing.expect(t, named_i >= 0 && !stmts_have_call(main_p.stmts[:], named_i), "named-result call was not inlined")
}

// An if-return chain (the accessor shape) folds into one ternary expression:
// `if C { return A }; return B` becomes `C ? A : B`, so the call disappears.
@(test)
test_inline_if_return_chain :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
accessor :: proc(pos, end: int, src: string) -> string {
	if pos == end {
		return "\n"
	}
	return src[pos:end]
}
pick :: proc(x: int) -> int {
	if x < 0 {
		return -1
	} else {
		return 1
	}
}
two_if :: proc(x: int) -> int {
	if x < 0 {
		return -1
	}
	if x == 0 {
		return 0
	}
	return 5
}
multi_stmt :: proc(x: int) -> int {
	y := x + 1
	return y
}
main :: proc() {
	s := accessor(0, 0, "x")
	a := pick(-1)
	b := two_if(0)
	c := multi_stmt(2)
	_ = s
	_ = a
	_ = b
	_ = c
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	main_p := &program.procs[mi]
	acc_i := proc_index(&program, "accessor")
	testing.expect(t, acc_i >= 0 && !stmts_have_call(main_p.stmts[:], acc_i), "chain accessor call was not folded")
	pick_i := proc_index(&program, "pick")
	testing.expect(t, pick_i >= 0 && !stmts_have_call(main_p.stmts[:], pick_i), "terminal if/else call was not folded")
	two_i := proc_index(&program, "two_if")
	testing.expect(t, two_i >= 0 && !stmts_have_call(main_p.stmts[:], two_i), "two-if chain call was not folded")
	// A body with a local before the return is not an expression chain, but
	// it is small enough for automatic statement splicing.
	ms_i := proc_index(&program, "multi_stmt")
	testing.expect(t, ms_i >= 0 && !stmts_have_call(main_p.stmts[:], ms_i), "multi-statement call was not inlined")
	// The folded call site is a ternary, not a call.
	saw_ternary := false
	for s in main_p.stmts {
		if e := s.expr; e != nil && e.kind == checked.Expr_Kind.Ternary {
			saw_ternary = true
		}
	}
	testing.expect(t, saw_ternary, "expected a folded ternary")
}

@(private)
stmts_have_call :: proc(stmts: []^checked.Stmt, callee: int) -> bool {
	for s in stmts {
		if s == nil {
			continue
		}
		if expr_has_call(s.lhs, callee) || expr_has_call(s.expr, callee) || expr_has_call(s.cond, callee) || expr_has_call(s.switch_base, callee) {
			return true
		}
		for e in s.lhs_list {
			if expr_has_call(e, callee) {
				return true
			}
		}
		for e in s.exprs {
			if expr_has_call(e, callee) {
				return true
			}
		}
		if stmts_have_call({s.init} if s.init != nil else nil, callee) || stmts_have_call({s.post} if s.post != nil else nil, callee) {
			return true
		}
		if stmts_have_call(s.body, callee) || stmts_have_call(s.else_body, callee) {
			return true
		}
		for cs in s.cases {
			if stmts_have_call(cs.body, callee) {
				return true
			}
		}
	}
	return false
}

@(private)
expr_has_call :: proc(e: ^checked.Expr, callee: int) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Call && e.callee == callee {
		return true
	}
	if expr_has_call(e.left, callee) || expr_has_call(e.right, callee) || expr_has_call(e.low, callee) || expr_has_call(e.high, callee) {
		return true
	}
	for a in e.args {
		if expr_has_call(a, callee) {
			return true
		}
	}
	return false
}

@(test)
test_inline_statement_body :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
inc :: #force_inline proc(p: ^int) {
	p^ += 1
}
clamp :: #force_inline proc(p: ^int, hi: int) -> int {
	if p^ < hi {
		p^ += 1
		return p^
	}
	return hi
}
deferred :: #force_inline proc(p: ^int) -> int {
	defer p^ += 1
	return p^
}
main :: proc() {
	x := 0
	inc(&x)
	y := clamp(&x, 10)
	z := deferred(&x)
	_ = y
	_ = z
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	main_p := &program.procs[mi]
	// inc(&x) is spliced as: parameter init, then the increment.
	testing.expect_value(t, main_p.stmts[0].kind, checked.Stmt_Kind.Init_Local)
	testing.expect_value(t, main_p.stmts[1].kind, checked.Stmt_Kind.Init_Local)
	testing.expect_value(t, main_p.stmts[2].kind, checked.Stmt_Kind.Assign)
	// clamp(&x, 10): a body with a return inside `if` needs the wrapper block.
	found_wrapper := false
	for s in main_p.stmts {
		if s.kind == checked.Stmt_Kind.Block && s.label != "" {
			found_wrapper = true
			break
		}
	}
	testing.expect(t, found_wrapper, "expected an inlined wrapper block")
	// deferred(&x): a body with `defer` is never inlined.
	found_call := false
	for s in main_p.stmts {
		if s.expr != nil && s.expr.kind == checked.Expr_Kind.Call {
			found_call = true
			break
		}
	}
	testing.expect(t, found_call, "expected the deferred call to remain")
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
f :: proc() {}
main :: proc() -> int {
	defer f()
}`, "missing return"},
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

// A trailing call to a `-> !` procedure terminates the procedure: the
// missing-return check must not reject it (the ABI corpus generator ends
// procedures with fmt.panicf).
@(test)
test_never_call_terminates_procedure :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
die :: proc() -> ! {
	panic("boom")
}
f :: proc(x: int) -> int {
	switch x {
	case 1:
		return 10
	}
	die()
}
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok, "a trailing never-returning call must satisfy the missing-return check")
	testing.expect_value(t, len(diags.items), 0)
}

// A call through a value whose declared type is diverging terminates the
// procedure too: the marker lives on the procedure TYPE, not on the callee.
@(test)
test_never_call_through_value_terminates_procedure :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
S :: struct { die: proc() -> ! }
g: proc() -> !

by_param :: proc(p: proc() -> !) -> int {
	p()
}
by_field :: proc(s: S) -> int {
	s.die()
}
by_global :: proc() -> int {
	g()
}
by_local :: proc(p: proc() -> !) -> int {
	q := p
	q()
}
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok, "a trailing call through a proc() -> ! value must satisfy the missing-return check")
	testing.expect_value(t, len(diags.items), 0)
}

// The same call through a non-diverging procedure value is still an error.
@(test)
test_plain_call_through_value_needs_return :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
by_param :: proc(p: proc()) -> int {
	p()
}
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, !ok, "a trailing call through a proc() value must not satisfy the missing-return check")
}

@(test)
test_struct_using_cycle_is_allowed :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	// The promoted-name walk must terminate on a using cycle; distinct names
	// are legal.
	program, ok := check_text(&file, `package main
A :: struct { using b: ^B, ax: int }
B :: struct { using a: ^A, by: int }
main :: proc() {}`, &diags)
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

@(test)
test_check_variadic_foreign_calls :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(format: cstring, args: ..any) -> i32 ---
	takes_many :: proc(a: int, b: f64, rest: ..cstring) -> i32 ---
}
main :: proc() -> int {
	printf("%d\n", 42)
	printf("%s\n", "hi")
	printf("plain\n")
	x: f32 = 2.5
	printf("%.1f\n", x)
	printf("%d %d %c %d\n", 1, 2, 'A', true)
	takes_many(1, 2.5, "a", "b")
	return 0
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)

	pi := proc_index(&program, "printf")
	testing.expect(t, pi >= 0)
	testing.expect(t, program.procs[pi].is_foreign)
	testing.expect(t, program.procs[pi].is_variadic)
	testing.expect_value(t, program.procs[pi].param_count, 1)

	ti := proc_index(&program, "takes_many")
	testing.expect(t, ti >= 0)
	testing.expect(t, program.procs[ti].is_variadic)
	testing.expect_value(t, program.procs[ti].param_count, 2)

	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	main_p := &program.procs[mi]
	testing.expect_value(t, len(main_p.stmts), 8)

	// printf("%s\n", "hi"): string literal coerces to cstring in variadic position.
	str_call := main_p.stmts[1].expr
	testing.expect_value(t, str_call.kind, checked.Expr_Kind.Call)
	testing.expect_value(t, len(str_call.args), 2)
	testing.expect_value(t, str_call.args[1].type, types.CSTRING)

	// printf("plain\n"): variadic call with zero extra arguments.
	plain_call := main_p.stmts[2].expr
	testing.expect_value(t, len(plain_call.args), 1)

	// printf("%.1f\n", x): fixed f32 argument preserved in checked tree.
	f32_call := main_p.stmts[4].expr
	testing.expect_value(t, len(f32_call.args), 2)
	testing.expect_value(t, f32_call.args[1].type, types.F32)

	mixed_call := main_p.stmts[5].expr
	testing.expect_value(t, len(mixed_call.args), 5)
	testing.expect_value(t, mixed_call.args[1].type, types.INT)
	testing.expect_value(t, mixed_call.args[3].type, types.RUNE)
	testing.expect_value(t, mixed_call.args[4].type, types.BOOL)

	many_call := main_p.stmts[6].expr
	testing.expect_value(t, len(many_call.args), 4)
	testing.expect_value(t, many_call.args[2].type, types.CSTRING)
	testing.expect_value(t, many_call.args[3].type, types.CSTRING)
}

@(test)
test_check_foreign_multi_return :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
foreign import libc "system:c"
foreign libc {
	divmod :: proc(a, b: i32) -> (q: i32, r: i32) ---
}
main :: proc() {
	q, r := divmod(7, 2)
	_, _ = q, r
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	pi := proc_index(&program, "divmod")
	testing.expect(t, pi >= 0)
	if pi < 0 {
		return
	}
	testing.expect(t, program.procs[pi].is_foreign)
	testing.expect_value(t, len(program.procs[pi].returns), 2)
	testing.expect_value(t, program.procs[pi].returns[0].type, types.I32)
	testing.expect_value(t, program.procs[pi].returns[1].type, types.I32)
	testing.expect_value(t, program.procs[pi].returns[0].name, "q")
	testing.expect_value(t, program.procs[pi].returns[1].name, "r")
}

@(test)
test_check_variadic_errors :: proc(t: ^testing.T) {
	// NOTE: the type-mismatch cases use a '..int' variadic. With '..any'
	// (as in test_check_variadic_foreign_calls) the official compiler
	// accepts string/struct/array/slice arguments, since every type is
	// assignable to 'any'; only a concrete element type rejects them.
	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(format: cstring, args: ..any) -> i32 ---
}
main :: proc() {
	printf()
}`, "expects 1 argument(s), got 0"},
		{`package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(format: cstring, args: ..int) -> i32 ---
}
main :: proc() {
	s := "hi"
	printf("%s", s)
}`, "variadic argument 2 to 'printf' has type string"},
		{`package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(format: cstring, args: ..int) -> i32 ---
}
S :: struct { x: int }
main :: proc() {
	s := S{1}
	printf("%d", s)
}`, "variadic argument 2 to 'printf' has type S"},
		{`package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(format: cstring, args: ..int) -> i32 ---
}
main :: proc() {
	a := [2]int{1, 2}
	printf("%d", a)
}`, "variadic argument 2 to 'printf' has type [2]int"},
		{`package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(format: cstring, args: ..int) -> i32 ---
}
main :: proc() {
	a := [2]int{1, 2}
	s := a[0:2]
	printf("%d", s)
}`, "variadic argument 2 to 'printf' has type []int"},
		{`package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(format: cstring, args: ..any) -> i32 ---
}
v :: proc() {
}
main :: proc() {
	printf("%d", v())
}`, "variadic argument 2 to 'printf' has no value"},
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
test_check_keyed_struct_literals :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
S :: struct {
	x: int,
	y: u8,
}
g: S = S{y = 3}
main :: proc() -> int {
	a := S{x = 1, y = 2}
	b := S{y = 3}
	c := S{x = 4, y = 5,}
	d := S{6, 7}
	return a.x + int(b.y) + c.x + int(d.y)
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	body := program.procs[mi].stmts
	testing.expect_value(t, len(body), 5)

	a := body[0].expr
	testing.expect_value(t, a.kind, checked.Expr_Kind.Struct_Literal)
	testing.expect_value(t, a.type, types.find_named(&program.types, "S"))
	testing.expect_value(t, len(a.args), 2)
	testing.expect(t, a.args[0] != nil)
	testing.expect(t, a.args[1] != nil)
	testing.expect_value(t, a.args[0].type, types.INT)
	testing.expect_value(t, a.args[1].type, types.U8)

	b := body[1].expr
	testing.expect_value(t, b.kind, checked.Expr_Kind.Struct_Literal)
	testing.expect_value(t, len(b.args), 2)
	testing.expect(t, b.args[0] == nil)
	testing.expect(t, b.args[1] != nil)
	testing.expect_value(t, b.args[1].type, types.U8)

	c := body[2].expr
	testing.expect_value(t, len(c.args), 2)
	testing.expect(t, c.args[0] != nil)
	testing.expect(t, c.args[1] != nil)

	d := body[3].expr
	testing.expect_value(t, d.kind, checked.Expr_Kind.Struct_Literal)
	testing.expect_value(t, len(d.args), 2)
	testing.expect(t, d.args[0] != nil)
	testing.expect(t, d.args[1] != nil)

	testing.expect_value(t, len(program.globals), 1)
	testing.expect_value(t, program.globals[0].type, types.find_named(&program.types, "S"))
}

@(test)
test_key_index_cache :: proc(t: ^testing.T) {
	cache := key_index_cache_make(8)
	defer key_index_cache_destroy(&cache)

	// Increasing indices take the O(1) append fast path.
	testing.expect(t, key_index_add_index(&cache, 0))
	testing.expect(t, key_index_add_index(&cache, 1))
	testing.expect(t, key_index_add_index(&cache, 2))
	// A covered index is a duplicate, in the fast path's interval and in one
	// appended out of order.
	testing.expect(t, !key_index_add_index(&cache, 1))
	testing.expect(t, key_index_add_index(&cache, 10))
	testing.expect(t, !key_index_add_index(&cache, 10))
	testing.expect(t, key_index_add_index(&cache, 5))
	testing.expect(t, !key_index_add_index(&cache, 5))

	// Ranges merge into an intersecting interval and are rejected.
	testing.expect(t, key_index_add_range(&cache, 20, 30))
	testing.expect(t, !key_index_add_range(&cache, 25, 40))
	testing.expect(t, !key_index_add_index(&cache, 30))
	testing.expect(t, !key_index_add_index(&cache, 40))
	// Extending an earlier interval must keep the max covered index exact:
	// [0,2] merged with [3,8] covers 3 even though [10,10] and [20,30] exist.
	testing.expect(t, key_index_add_range(&cache, 3, 4))
	testing.expect(t, !key_index_add_range(&cache, 2, 8))
	testing.expect(t, !key_index_add_index(&cache, 8))
	testing.expect(t, key_index_add_index(&cache, 11))
}

@(test)
test_literal_has_designators :: proc(t: ^testing.T) {
	e: ast.Expr
	testing.expect(t, !literal_has_designators(&e))

	e.key_exprs = make([]^ast.Expr, 2)
	defer delete(e.key_exprs)
	testing.expect(t, !literal_has_designators(&e))
	k := new(ast.Expr)
	defer free(k)
	e.key_exprs[1] = k
	testing.expect(t, literal_has_designators(&e))

	e2: ast.Expr
	e2.arg_names = make([]string, 1)
	defer delete(e2.arg_names)
	testing.expect(t, !literal_has_designators(&e2))
	e2.arg_names[0] = "x"
	testing.expect(t, literal_has_designators(&e2))
}

@(test)
test_check_string_ordering :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
lt1: bool = "abc" < "abd"
lt2: bool = "abc" < "ab"
le: bool = "abc" <= "abc"
gt: bool = "b" > "aa"
ge: bool = "abc" >= "abc"
less :: proc(a, b: string) -> bool {
	return a < b
}
main :: proc() -> int {
	if less("a", "b") {
		return 1
	}
	return 0
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 5)
	testing.expect_value(t, program.globals[0].bool_value, true)
	testing.expect_value(t, program.globals[1].bool_value, false)
	testing.expect_value(t, program.globals[2].bool_value, true)
	testing.expect_value(t, program.globals[3].bool_value, true)
	testing.expect_value(t, program.globals[4].bool_value, true)
	li := proc_index(&program, "less")
	testing.expect(t, li >= 0)
	ret := program.procs[li].stmts[0].expr
	testing.expect_value(t, ret.kind, checked.Expr_Kind.Binary)
	testing.expect_value(t, ret.type, types.BOOL)
	testing.expect_value(t, ret.left.type, types.STRING)
	testing.expect_value(t, ret.right.type, types.STRING)
}

@(test)
test_check_string_concatenation :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
A :: "ab" + "cd"
B :: A + "!"
G1: string = A
G2: string = "x" + "y" + "z"
G3: string = "" + "q"
G4: string = "" + ""
main :: proc() -> int {
	a := "hi"
	b := " there"
	c := a + b
	d := "x" + "y"
	return 0
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 4)
	testing.expect_value(t, program.globals[0].type, types.STRING)
	testing.expect_value(t, string(program.globals[0].string_bytes), "abcd")
	testing.expect_value(t, string(program.globals[1].string_bytes), "xyz")
	testing.expect_value(t, string(program.globals[2].string_bytes), "q")
	testing.expect_value(t, string(program.globals[3].string_bytes), "")
	// Plain UTF-8 strings are statically initialized from the global's own
	// payload; runtime init descriptors are only for UTF-16 re-encoding.
	for i in 0 ..< 4 {
		testing.expect_value(t, len(program.globals[i].inits), 0)
	}

	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	main_p := &program.procs[mi]
	c := main_p.stmts[2].expr
	testing.expect_value(t, c.kind, checked.Expr_Kind.Binary)
	testing.expect_value(t, c.type, types.STRING)
	testing.expect_value(t, c.left.type, types.STRING)
	testing.expect_value(t, c.right.type, types.STRING)

	// A constant concatenation in a body folds to a literal: nothing is
	// allocated at run time (the x64 emitter's runtime concat mmaps a page
	// per call, which must not happen for constant strings).
	d := main_p.stmts[3].expr
	testing.expect_value(t, d.kind, checked.Expr_Kind.String_Literal)
	testing.expect_value(t, d.type, types.STRING)
	testing.expect_value(t, string(d.string_bytes), "xy")

	// Mixing string with a non-string is still rejected.
	bad_cases := [2]string{
		`package main
main :: proc() -> int {
	s := "a" + 1
	return 0
}`,
		`package main
X :: "a" + 1
main :: proc() {}`,
	}
	for text in bad_cases {
		bad_file: source.File
		bad_diags: diag.List
		bad_program, bad_ok := check_text(&bad_file, text, &bad_diags)
		testing.expect(t, !bad_ok)
		checked.destroy_program(&bad_program)
		found := false
		for item in bad_diags.items {
			if len(item.message) >= len("operator requires") && item.message[:len("operator requires")] == "operator requires" {
				found = true
			}
		}
		testing.expect(t, found)
		diag.destroy(&bad_diags)
		source.file_destroy(&bad_file)
	}
}

@(test)
test_check_numeric_conversions :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
C1 :: u8(300)
C2 :: int(u8(3))
C3 :: f64(u8(7))
C4 :: i64(-3.9)
C5 :: f64(5)
C6 :: i32(2.5)
C7 :: f32(2.5)
main :: proc() -> int {
	a := u8(300)
	b := f32(2)
	c := i64(a)
	d := f64(1.5)
	e := int(b)
	f := i32(3)
	return e + int(c) + int(a) + int(d) + int(b) + int(f)
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	body := program.procs[mi].stmts
	testing.expect_value(t, len(body), 7)

	a := body[0].expr
	testing.expect_value(t, a.kind, checked.Expr_Kind.Conversion)
	testing.expect_value(t, a.type, types.U8)
	testing.expect(t, a.left != nil)
	testing.expect_value(t, a.left.type, types.INT)

	b := body[1].expr
	testing.expect_value(t, b.kind, checked.Expr_Kind.Float_Literal)
	testing.expect_value(t, b.type, types.F32)
	testing.expect_value(t, b.float_value, f64(2))

	c := body[2].expr
	testing.expect_value(t, c.kind, checked.Expr_Kind.Conversion)
	testing.expect_value(t, c.type, types.I64)
	testing.expect_value(t, c.left.type, types.U8)

	d := body[3].expr
	testing.expect_value(t, d.kind, checked.Expr_Kind.Float_Literal)
	testing.expect_value(t, d.type, types.F64)
	testing.expect_value(t, d.float_value, f64(1.5))

	// Constant conversion results.
	testing.expect_value(t, len(program.globals), 0)
}

@(test)
test_check_constant_numeric_conversions :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
a: u8 = C1
b: int = C2
c: f64 = C3
d: int = int(C4)
e: f64 = C5
f: int = int(C6)
g: f32 = C7
C1 :: u8(300)
C2 :: int(u8(3))
C3 :: f64(u8(7))
C4 :: i64(-3.9)
C5 :: f64(5)
C6 :: i32(2.5)
C7 :: f32(2.5)
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 7)
	testing.expect_value(t, program.globals[0].int_value, u64(300 & 0xff))
	testing.expect_value(t, program.globals[1].int_value, u64(3))
	testing.expect_value(t, program.globals[2].float_value, f64(7))
	testing.expect_value(t, program.globals[3].int_value, ~u64(2))
	testing.expect_value(t, program.globals[4].float_value, f64(5))
	testing.expect_value(t, program.globals[5].int_value, u64(2))
	testing.expect_value(t, program.globals[6].float_value, f64(2.5))
}

@(test)
test_check_conversion_errors_and_literal_args :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
f :: proc() -> f64 {
	return f64(2)
}
main :: proc() -> int {
	x: u8 = u8(7)
	y: f32 = f32(3)
	return int(x) + int(y)
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, ok)
	if ok {
		testing.expect_value(t, len(diags.items), 0)
	}

	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
main :: proc() -> int {
	return int("x")
}`, "requires a numeric argument"},
		{`package main
main :: proc() -> int {
	return int(1, 2)
}`, "expects exactly 1 argument"},
		{`package main
main :: proc() -> int {
	return u8(missing)
}`, "undeclared identifier"},
	}
	for tc in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, tc.text, &d)
		testing.expect(t, !p_ok, tc.needle)
		checked.destroy_program(&p)
		found := false
		for item in d.items {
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
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

@(test)
test_check_defer_statements :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
f :: proc() {}
main :: proc() {
	defer f()
	defer {
		f()
		defer f()
	}
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	body := program.procs[mi].stmts
	testing.expect_value(t, len(body), 2)

	call_defer := body[0]
	testing.expect_value(t, call_defer.kind, checked.Stmt_Kind.Defer)
	testing.expect(t, call_defer.expr == nil)
	testing.expect_value(t, len(call_defer.body), 1)
	testing.expect_value(t, call_defer.body[0].kind, checked.Stmt_Kind.Expr)
	testing.expect_value(t, call_defer.body[0].expr.kind, checked.Expr_Kind.Call)

	block_defer := body[1]
	testing.expect_value(t, block_defer.kind, checked.Stmt_Kind.Defer)
	testing.expect(t, block_defer.expr == nil)
	testing.expect_value(t, len(block_defer.body), 2)
	testing.expect_value(t, block_defer.body[1].kind, checked.Stmt_Kind.Defer)
}

@(test)
test_check_type_query_intrinsics_runtime :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
Point :: struct {
	x: int,
	y: u8,
}
main :: proc() -> int {
	a := size_of(int)
	b := size_of(i32)
	c := size_of(i64)
	d := size_of(u8)
	e := size_of(f32)
	f := size_of(f64)
	g := size_of(bool)
	h := size_of(cstring)
	i := size_of(string)
	j := align_of(f64)
	k := offset_of(Point, y)
	l := offset_of(Point, "x")
	m := offset_of(Point, "y")
	n := size_of(Point)
	o := align_of(Point)
	return a + b + c + d + e + f + g + h + i + j + k + l + m + n + o
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	body := program.procs[mi].stmts
	expected := []u64{8, 4, 8, 1, 4, 8, 1, 8, 16, 8, 8, 0, 8, 16, 8}
	for i in 0 ..< len(body) - 1 {
		expr := body[i].expr
		testing.expect(t, expr != nil)
		if expr == nil {
			continue
		}
		testing.expect_value(t, expr.kind, checked.Expr_Kind.Int_Literal)
		testing.expect_value(t, expr.type, types.INT)
		testing.expect_value(t, expr.int_value, expected[i])
	}
}

@(test)
test_check_type_query_intrinsics_constants :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
Point :: struct {
	x: int,
	y: u8,
}
N :: size_of(Point)
A :: align_of(Point)
Y :: offset_of(Point, y)
X :: offset_of(Point, "x")
B :: size_of(bool)
C :: size_of(cstring)
S :: size_of(string)
gN: int = N
gA: int = A
gY: int = Y
gX: int = X
gB: int = B
gC: int = C
gS: int = S
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 7)
	expected := []u64{16, 8, 8, 0, 1, 8, 16}
	for g, i in program.globals {
		testing.expect_value(t, g.type, types.INT)
		testing.expect_value(t, g.int_value, expected[i])
	}
}

@(test)
test_check_type_query_intrinsics_errors :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
main :: proc() -> int {
	return size_of(Missing)
}`, "unknown type 'Missing' in size_of"},
		{`package main
main :: proc() -> int {
	return size_of()
}`, "'size_of' expects exactly 1 argument, got 0"},
		{`package main
main :: proc() -> int {
	return size_of(int, u8)
}`, "'size_of' expects exactly 1 argument, got 2"},
		{`package main
main :: proc() -> int {
	return align_of(int, u8)
}`, "'align_of' expects exactly 1 argument, got 2"},
		{`package main
Point :: struct { x: int, y: u8 }
main :: proc() -> int {
	return offset_of(Point)
}`, "'offset_of' expects exactly 2 arguments, got 1"},
		{`package main
Point :: struct { x: int, y: u8 }
main :: proc() -> int {
	return offset_of(Point, x, y)
}`, "'offset_of' expects exactly 2 arguments, got 3"},
		{`package main
Point :: struct { x: int, y: u8 }
main :: proc() -> int {
	return offset_of(Point, z)
}`, "struct 'Point' has no field 'z'"},
		{`package main
Point :: struct { x: int, y: u8 }
main :: proc() -> int {
	return offset_of(Point, "z")
}`, "struct 'Point' has no field 'z'"},
		{`package main
main :: proc() -> int {
	return offset_of(int, x)
}`, "requires a struct type"},
		{`package main
Point :: struct { x: int, y: u8 }
main :: proc() -> int {
	return offset_of(Point, 1)
}`, "expects a field name"},
		{`package main
N :: size_of(Missing)
main :: proc() {}`, "unknown type 'Missing' in size_of"},
		{`package main
Point :: struct { x: int }
N :: offset_of(Point, z)
main :: proc() {}`, "struct 'Point' has no field 'z'"},
		{`package main
N :: offset_of(int, x)
main :: proc() {}`, "requires a struct type"},
	}
	for tc in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, tc.text, &d)
		testing.expect(t, !p_ok, tc.needle)
		checked.destroy_program(&p)
		found := false
		for item in d.items {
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
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

@(test)
test_check_global_string_aggregate_inits :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
G :: "hi"
P :: struct { name: string, id: int }
gp: P = P{G, 42}
A: [2]cstring = [2]cstring{"a", "b"}
Q :: struct { inner: [2]string, n: int }
gq: Q = Q{[2]string{"x", "yz"}, 3}
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 3)

	p := &program.globals[0]
	testing.expect_value(t, p.type, types.find_named(&program.types, "P"))
	testing.expect_value(t, len(p.aggregate_bytes), types.size_of(&program.types, p.type))
	testing.expect_value(t, len(p.inits), 1)
	testing.expect_value(t, p.inits[0].kind, checked.Global_Init_Kind.String)
	testing.expect_value(t, p.inits[0].offset, 0)
	testing.expect_value(t, string(p.inits[0].bytes), "hi")
	testing.expect_value(t, p.inits[0].length, 2)

	a := &program.globals[1]
	testing.expect_value(t, len(a.aggregate_bytes), 16)
	testing.expect_value(t, len(a.inits), 2)
	testing.expect_value(t, a.inits[0].kind, checked.Global_Init_Kind.CString)
	testing.expect_value(t, a.inits[0].offset, 0)
	testing.expect_value(t, string(a.inits[0].bytes), "a")
	testing.expect_value(t, a.inits[1].kind, checked.Global_Init_Kind.CString)
	testing.expect_value(t, a.inits[1].offset, 8)
	testing.expect_value(t, string(a.inits[1].bytes), "b")

	q := &program.globals[2]
	testing.expect_value(t, q.type, types.find_named(&program.types, "Q"))
	testing.expect_value(t, len(q.aggregate_bytes), types.size_of(&program.types, q.type))
	testing.expect_value(t, len(q.inits), 2)
	testing.expect_value(t, q.inits[0].kind, checked.Global_Init_Kind.String)
	testing.expect_value(t, q.inits[0].offset, 0)
	testing.expect_value(t, string(q.inits[0].bytes), "x")
	testing.expect_value(t, q.inits[1].kind, checked.Global_Init_Kind.String)
	testing.expect_value(t, q.inits[1].offset, 16)
	testing.expect_value(t, string(q.inits[1].bytes), "yz")
}

@(test)
test_check_global_pointer_inits :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
p: ^int = &g
Q :: struct { p: ^int, n: int }
q: Q = Q{&g, 7}
arr: [3]int = [3]int{10, 20, 30}
pe: ^int = &arr[1]
later := &after
after: int = 9
g: int = 5
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 7)

	g_index := find_global(&program, "g")
	arr_index := find_global(&program, "arr")
	after_index := find_global(&program, "after")
	testing.expect(t, g_index >= 0)
	testing.expect(t, arr_index >= 0)
	testing.expect(t, after_index >= 0)

	testing.expect_value(t, types.kind_of(&program.types, program.globals[0].type), types.Kind.Pointer)
	testing.expect_value(t, types.elem_of(&program.types, program.globals[0].type), types.INT)
	testing.expect_value(t, len(program.globals[0].inits), 1)
	testing.expect_value(t, program.globals[0].inits[0].kind, checked.Global_Init_Kind.Pointer)
	testing.expect_value(t, program.globals[0].inits[0].offset, 0)
	testing.expect_value(t, program.globals[0].inits[0].target, g_index)
	testing.expect_value(t, program.globals[0].inits[0].target_offset, 0)

	q := &program.globals[1]
	testing.expect_value(t, len(q.inits), 1)
	testing.expect_value(t, q.inits[0].kind, checked.Global_Init_Kind.Pointer)
	testing.expect_value(t, q.inits[0].offset, 0)
	testing.expect_value(t, q.inits[0].target, g_index)

	pe := &program.globals[3]
	testing.expect_value(t, len(pe.inits), 1)
	testing.expect_value(t, pe.inits[0].target, arr_index)
	testing.expect_value(t, pe.inits[0].target_offset, 8)

	later := &program.globals[4]
	testing.expect_value(t, len(later.inits), 1)
	testing.expect_value(t, later.inits[0].target, after_index)
}

@(test)
test_check_global_slice_inits :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
a: [4]int = [4]int{10, 20, 30, 40}
s: []int = a[1:3]
s2 := a[:]
mat: [2][3]int = [2][3]int{[3]int{1, 2, 3}, [3]int{4, 5, 6}}
ms: []int = mat[1][1:]
Holder :: struct { values: [3]int, s: []int }
h: Holder = Holder{[3]int{7, 8, 9}, a[0:2]}
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 6)

	a_index := find_global(&program, "a")
	mat_index := find_global(&program, "mat")
	testing.expect(t, a_index >= 0)
	testing.expect(t, mat_index >= 0)

	s := &program.globals[1]
	testing.expect_value(t, types.kind_of(&program.types, s.type), types.Kind.Slice)
	testing.expect_value(t, types.elem_of(&program.types, s.type), types.INT)
	testing.expect_value(t, len(s.inits), 1)
	testing.expect_value(t, s.inits[0].kind, checked.Global_Init_Kind.Slice)
	testing.expect_value(t, s.inits[0].offset, 0)
	testing.expect_value(t, s.inits[0].target, a_index)
	testing.expect_value(t, s.inits[0].target_offset, 8)
	testing.expect_value(t, s.inits[0].length, 2)

	s2 := &program.globals[2]
	testing.expect_value(t, types.kind_of(&program.types, s2.type), types.Kind.Slice)
	testing.expect_value(t, s2.inits[0].target, a_index)
	testing.expect_value(t, s2.inits[0].target_offset, 0)
	testing.expect_value(t, s2.inits[0].length, 4)

	ms := &program.globals[4]
	testing.expect_value(t, ms.inits[0].target, mat_index)
	testing.expect_value(t, ms.inits[0].target_offset, 32)
	testing.expect_value(t, ms.inits[0].length, 2)

	h := &program.globals[5]
	testing.expect_value(t, h.type, types.find_named(&program.types, "Holder"))
	testing.expect_value(t, len(h.inits), 1)
	testing.expect_value(t, h.inits[0].kind, checked.Global_Init_Kind.Slice)
	testing.expect_value(t, h.inits[0].offset, 24)
	testing.expect_value(t, h.inits[0].target, a_index)
	testing.expect_value(t, h.inits[0].target_offset, 0)
	testing.expect_value(t, h.inits[0].length, 2)
}

@(test)
test_check_global_richer_init_errors :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
a: [2]int = [2]int{1, 2}
s: []int = a[1:3]
main :: proc() {}`, "slice bounds are out of range"},
		{`package main
s: []int = [2]int{1, 2}[0:1]
main :: proc() {}`, "slice global initializer must be based on a global array"},
		{`package main
p: ^int = &missing
main :: proc() {}`, "pointer initializer must be the address of a global variable"},
		{`package main
P :: struct { p: ^int }
g: P = P{&missing}
main :: proc() {}`, "pointer initializer must be the address of a global variable"},
		{`package main
a: [2]int = [2]int{1, 2}
s: []u8 = a[:]
main :: proc() {}`, "cannot initialize global 's'"},
		{`package main
P :: struct { s: cstring }
g: P = P{1}
main :: proc() {}`, "cannot initialize cstring field"},
	}
	for tc in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, tc.text, &d)
		testing.expect(t, !p_ok, tc.needle)
		checked.destroy_program(&p)
		found := false
		for item in d.items {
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
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

@(test)
test_check_multi_return_and_named_results :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
divmod :: #force_no_inline proc(a, b: int) -> (q, r: int) {
	q = a / b
	r = a % b
	return
}
main :: proc() -> int {
	q, r := divmod(17, 5)
	x, y := 0, 0
	x, y = y, x
	q, r = divmod(q + r, 2)
	if q == 3 && r == 1 {
		return 0
	}
	return 1
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	di := proc_index(&program, "divmod")
	testing.expect(t, di >= 0)
	div := &program.procs[di]
	testing.expect_value(t, len(div.returns), 2)
	testing.expect_value(t, div.returns[0].name, "q")
	testing.expect_value(t, div.returns[1].name, "r")
	testing.expect(t, div.returns[0].local >= 2)
	testing.expect(t, div.returns[1].local >= 2)
	testing.expect_value(t, div.return_type, types.VOID)
	testing.expect_value(t, div.stmts[2].kind, checked.Stmt_Kind.Return)
	testing.expect_value(t, len(div.stmts[2].exprs), 2)

	mi := proc_index(&program, "main")
	main_p := &program.procs[mi]
	testing.expect_value(t, main_p.stmts[0].kind, checked.Stmt_Kind.Init_Locals)
	testing.expect_value(t, len(main_p.stmts[0].locals), 2)
	testing.expect_value(t, main_p.stmts[2].kind, checked.Stmt_Kind.Multi_Assign)
	testing.expect_value(t, len(main_p.stmts[2].lhs_list), 2)
}

@(test)
test_check_multi_return_errors :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
f :: proc() -> (int, int) { return 1, 2, 3 }
main :: proc() {}`, "return count mismatch"},
		{`package main
f :: proc() -> (int, int) { return 1 }
main :: proc() {}`, "return count mismatch"},
		{`package main
f :: proc() -> (int, int) { return 1, 2 }
main :: proc() -> int { x := f(); return x }`, "cannot use multiple return values"},
		{`package main
f :: proc() -> (int, int) { return 1, 2 }
main :: proc() -> int { x := 1; x = f(); return x }`, "cannot use multiple return values"},
		{`package main
f :: proc() -> (int, int) { return 1, 2 }
main :: proc() { a, b, c := f() }`, "declaration mismatch"},
		{`package main
f :: proc() -> (int, int) { return 1, 2 }
main :: proc() { a := 1; a, b := f() }`, "redeclaration"},
		{`package main
f :: proc() -> (a, b: int) { return 1 }
main :: proc() { a, b := f() }`, "return count mismatch"},
		{`package main
f :: proc() -> (int, int) { return }
main :: proc() {}`, "missing return values"},
		{`package main
f :: proc(x: int) -> (x: int) { return x }
main :: proc() {}`, "duplicate result name"},
		{`package main
f :: proc() -> (int, int) { return 1, true }
main :: proc() {}`, "cannot return value of type bool"},
	}
	for tc in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, tc.text, &d)
		testing.expect(t, !p_ok, tc.needle)
		checked.destroy_program(&p)
		found := false
		for item in d.items {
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
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

@(test)
test_check_switch :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
f :: proc(x: int) -> int {
	switch x {
	case 1: return 10
	case 2, 3:
		return 20
	case:
		return 30
	}
}
main :: proc() -> int {
	x := 2
	r := 0
	switch x {
	case 1: r = 1
	case 2:
		r = 2
		break
	case:
		r = 3
	}
	switch {
	case r < 0: r = 4
	case:
		r = 5
	}
	return r
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	fi := proc_index(&program, "f")
	testing.expect(t, fi >= 0)
	fp := &program.procs[fi]
	testing.expect_value(t, fp.stmts[0].kind, checked.Stmt_Kind.Switch)
	testing.expect(t, fp.stmts[0].expr != nil)
	testing.expect_value(t, len(fp.stmts[0].cases), 3)
	testing.expect(t, fp.stmts[0].cases[2].is_default)
	testing.expect_value(t, len(fp.stmts[0].cases[1].values), 2)

	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	mp := &program.procs[mi]
	testing.expect_value(t, mp.stmts[2].kind, checked.Stmt_Kind.Switch)
	testing.expect_value(t, mp.stmts[3].kind, checked.Stmt_Kind.Switch)
	testing.expect(t, mp.stmts[3].expr == nil)
}

@(test)
test_check_switch_errors :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
main :: proc() -> int {
	switch 1 {
	case 1: return 1
	case: return 2
	case: return 3
	}
}`, "multiple default"},
		{`package main
main :: proc() -> int {
	switch 1 {
	case: break
	case: return 1
	}
}`, "multiple default"},
		{`package main
main :: proc() -> int {
	switch "x" {
	case 1: return 1
	case: return 0
	}
}`, "case value has type"},
		{`package main
main :: proc() -> int {
	x := 1
	switch x {
	case "a": return 1
	case: return 0
	}
}`, "case value has type"},
		{`package main
main :: proc() -> int {
	switch {
	case 1: return 1
	case: return 0
	}
}`, "condition must be 'bool'"},
		{`package main
main :: proc() -> int {
	switch 1 {
	case 1:
		continue
	case:
	}
	return 0
}`, "only allowed inside a loop"},
		{`package main
f :: proc(x: int) -> int {
	switch x {
	case 1: return 1
	case:
		x += 1
	}
}
main :: proc() {}`, "missing return"},
	}
	for tc in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, tc.text, &d)
		testing.expect(t, !p_ok, tc.needle)
		checked.destroy_program(&p)
		found := false
		for item in d.items {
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
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

@(test)
test_check_uninitialized_declarations :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
P :: struct { a: int, b: u8, c: f64 }
gi: int
gu: u8
gf32: f32
gf64: f64
gb: bool
gc: cstring
gp: ^int
gs: string
gsl: []int
gar: [2]int
gst: P
main :: proc() -> int {
	x: int
	u: u8
	fv32: f32
	fv64: f64
	flag: bool
	ptr: ^int
	str: string
	sl: []int
	arr: [3]f64
	st: P
	a, b: int
	x = 7
	ptr = &x
	arr[0] = 1.5
	st.a = 3
	if flag {
		return 1
	}
	if len(sl) != 0 && len(str) != 0 {
		return 2
	}
	return x + int(u) + int(fv32) + int(fv64) + a + b + gi + int(gu) + int(gf32) + int(gf64) + len(gs) + len(gsl) + len(gar) + gst.a
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(program.globals), 11)

	globals := []struct {
		name: string,
		kind: types.Kind,
	}{
		{"gi", .Int},
		{"gu", .U8},
		{"gf32", .F32},
		{"gf64", .F64},
		{"gb", .Bool},
		{"gc", .CString},
		{"gp", .Pointer},
		{"gs", .String},
		{"gsl", .Slice},
		{"gar", .Array},
		{"gst", .Struct},
	}
	for tc in globals {
		idx := find_global(&program, tc.name)
		testing.expect(t, idx >= 0)
		if idx < 0 {
			continue
		}
		g := &program.globals[idx]
		testing.expect_value(t, types.kind_of(&program.types, g.type), tc.kind)
		testing.expect_value(t, g.int_value, u64(0))
		testing.expect_value(t, g.float_value, f64(0))
		testing.expect_value(t, g.bool_value, false)
		testing.expect(t, g.string_bytes == nil)
		testing.expect(t, g.aggregate_bytes == nil)
		testing.expect_value(t, len(g.inits), 0)
		testing.expect(t, g.zero_initialized)
	}
	testing.expect_value(t, types.elem_of(&program.types, program.globals[find_global(&program, "gp")].type), types.INT)
	testing.expect_value(t, types.elem_of(&program.types, program.globals[find_global(&program, "gsl")].type), types.INT)
	testing.expect_value(t, types.elem_of(&program.types, program.globals[find_global(&program, "gar")].type), types.INT)
	testing.expect_value(t, types.info_of(&program.types, program.globals[find_global(&program, "gar")].type).array_len, 2)

	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	main_p := &program.procs[mi]
	testing.expect_value(t, len(main_p.locals), 13) // 12 declared + context

	expected_local_types := []types.ID{
		types.INT,
		types.U8,
		types.F32,
		types.F64,
		types.BOOL,
		types.INVALID, // pointer, checked below
		types.STRING,
		types.INVALID, // slice, checked below
		types.INVALID, // array, checked below
		types.find_named(&program.types, "P"),
		types.INT,
		types.INT,
	}
	for expected, i in expected_local_types {
		if expected != types.INVALID {
			testing.expect_value(t, main_p.locals[i + 1].type, expected)
		}
	}
	testing.expect_value(t, types.kind_of(&program.types, main_p.locals[6].type), types.Kind.Pointer)
	testing.expect_value(t, types.elem_of(&program.types, main_p.locals[6].type), types.INT)
	testing.expect_value(t, types.kind_of(&program.types, main_p.locals[8].type), types.Kind.Slice)
	testing.expect_value(t, types.elem_of(&program.types, main_p.locals[8].type), types.INT)
	testing.expect_value(t, types.kind_of(&program.types, main_p.locals[9].type), types.Kind.Array)
	testing.expect_value(t, types.elem_of(&program.types, main_p.locals[9].type), types.F64)
	testing.expect_value(t, types.info_of(&program.types, main_p.locals[9].type).array_len, 3)
	testing.expect_value(t, main_p.locals[11].name, "a")
	testing.expect_value(t, main_p.locals[12].name, "b")

	for i in 0 ..< 10 {
		stmt := main_p.stmts[i]
		testing.expect_value(t, stmt.kind, checked.Stmt_Kind.Init_Local)
		testing.expect_value(t, stmt.local, i + 1)
		testing.expect(t, stmt.expr == nil)
	}
	multi := main_p.stmts[10]
	testing.expect_value(t, multi.kind, checked.Stmt_Kind.Init_Locals)
	testing.expect_value(t, len(multi.locals), 2)
	testing.expect_value(t, multi.locals[0], 11)
	testing.expect_value(t, multi.locals[1], 12)
	testing.expect_value(t, len(multi.exprs), 0)
}

// Creating a backing global for a slice literal inside an aggregate global
// initializer appends to program.globals, which may reallocate it while the
// global being checked is still written through a pointer into it. Every slice
// field must keep its runtime-init descriptor.
@(test)
test_check_global_slice_inits_survive_global_reallocation :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	N :: 96
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "package main\nP :: struct {\n")
	for i in 0 ..< N {
		fmt.sbprintf(&sb, "\ts%d: []int,\n", i)
	}
	strings.write_string(&sb, "}\nG: P = {\n")
	for i in 0 ..< N {
		fmt.sbprintf(&sb, "\ts%d = ", i)
		strings.write_string(&sb, "{")
		fmt.sbprintf(&sb, "%d, %d", i, i + 1)
		strings.write_string(&sb, "},\n")
	}
	strings.write_string(&sb, "}\nmain :: proc() {}\n")
	text := strings.to_string(sb)

	program, ok := check_text(&file, text, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	gi := find_global(&program, "G")
	testing.expect(t, gi >= 0)
	if gi < 0 {
		return
	}
	g := &program.globals[gi]
	testing.expect_value(t, len(g.inits), N)
	for &init in g.inits {
		testing.expect_value(t, init.kind, checked.Global_Init_Kind.Slice)
		testing.expect(t, init.target >= 0 && init.target < len(program.globals))
		testing.expect_value(t, init.length, 2)
	}
}

@(test)
test_check_uninitialized_declarations_require_types :: proc(t: ^testing.T) {
	cases := []string{
		`package main
main :: proc() { x: }`,
	}
	for text in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, text, &d)
		testing.expect(t, !p_ok)
		testing.expect(t, len(d.items) > 0)
		checked.destroy_program(&p)
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

@(test)
test_check_nil_literals :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
S :: struct { p: ^int, s: string, sl: []int, c: cstring }
g_i: int = 5
gp: ^int = nil
gc: cstring = nil
gs: string = nil
gsl: []int = nil
gst: S = S{p = nil, s = nil, sl = nil, c = nil}
garr: [2]string = [2]string{nil, "ok"}
take_ptr :: proc(p: ^int) {}
take_str :: proc(s: string) {}
ret_ptr :: proc() -> ^int { return nil }
ret_str :: proc() -> string { return nil }
ret_sl :: proc() -> []int { return nil }
ret_multi :: proc() -> (^int, string) { return nil, nil }
main :: proc() -> int {
	p: ^int = nil
	s: string = nil
	sl: []int = nil
	c: cstring = nil
	a: ^int = &g_i
	p = nil
	p = a
	s = "hi"
	s = nil
	sl = nil
	c = nil
	p = nil
	sp: S = S{p = nil, s = nil, sl = nil, c = nil}
	arr: [2]string = [2]string{nil, s}
	take_ptr(nil)
	take_str(nil)
	rp := ret_ptr()
	rs := ret_str()
	rsl := ret_sl()
	m1, m2 := ret_multi()
	m1, m2 = nil, nil
	tp, ts: ^int = nil, nil
	if p == nil { c = nil }
	if p != nil { p = nil }
	if sl == nil { sl = nil }
	if sl != nil { sl = nil }
	if s == nil { s = nil }
	if s != nil { s = nil }
	if c == nil { c = nil }
	if c != nil { c = nil }
	if nil == p { p = nil }
	if nil != s { s = nil }
	if nil == sl { sl = nil }
	if rp == nil && rs == nil && rsl == nil && m1 == nil && m2 == nil && tp == nil && ts == nil {
		return len(s) + len(sl) + len(arr[1])
	}
	return 0
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)

	nil_globals := []string{"gp", "gc", "gs", "gsl"}
	for name in nil_globals {
		idx := find_global(&program, name)
		testing.expect(t, idx >= 0)
		if idx < 0 {
			continue
		}
		g := &program.globals[idx]
		testing.expect_value(t, len(g.inits), 0)
		testing.expect(t, g.string_bytes == nil)
		testing.expect(t, g.aggregate_bytes == nil)
		testing.expect(t, g.zero_initialized)
	}

	gst_idx := find_global(&program, "gst")
	testing.expect(t, gst_idx >= 0)
	if gst_idx >= 0 {
		gst := &program.globals[gst_idx]
		testing.expect_value(t, len(gst.inits), 0)
		testing.expect_value(t, len(gst.aggregate_bytes), types.size_of(&program.types, gst.type))
		for b in gst.aggregate_bytes {
			testing.expect_value(t, b, u8(0))
		}
	}

	garr_idx := find_global(&program, "garr")
	testing.expect(t, garr_idx >= 0)
	if garr_idx >= 0 {
		garr := &program.globals[garr_idx]
		testing.expect_value(t, len(garr.aggregate_bytes), 32)
		for i in 0 ..< 16 {
			testing.expect_value(t, garr.aggregate_bytes[i], u8(0))
		}
		testing.expect_value(t, len(garr.inits), 1)
		testing.expect_value(t, garr.inits[0].kind, checked.Global_Init_Kind.String)
		testing.expect_value(t, garr.inits[0].offset, 16)
		testing.expect_value(t, string(garr.inits[0].bytes), "ok")
	}

	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	if mi >= 0 {
		body := program.procs[mi].stmts
		testing.expect_value(t, body[0].expr.kind, checked.Expr_Kind.Nil_Literal)
		// Nil was coerced to the declared pointer type.
		testing.expect_value(t, body[0].expr.type, program.procs[mi].locals[1].type)
		testing.expect_value(t, types.kind_of(&program.types, program.procs[mi].locals[1].type), types.Kind.Pointer)
	}
}

@(test)
test_check_nil_literal_errors :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
main :: proc() { x := nil }`, "cannot infer type"},
		{`package main
main :: proc() { x: int = nil }`, "cannot initialize 'x' of type int"},
		{`package main
main :: proc() { a, b := nil, nil }`, "cannot infer type"},
		{`package main
main :: proc() { nil }`, "expected a statement"},
		{`package main
main :: proc() { if nil == 1 {} }`, "cannot compare 'nil' with int"},
		{`package main
main :: proc() { p: ^int = nil; if nil == nil {} }`, "cannot compare two untyped"},
		{`package main
main :: proc() { p: ^int = nil; if p < nil {} }`, "ordered comparisons"},
		{`package main
f :: proc(x: int) {}
main :: proc() { f(nil) }`, "argument 1"},
		{`package main
f :: proc() -> int { return nil }
main :: proc() {}`, "cannot return value"},
		{`package main
S :: struct { x: int }
main :: proc() { s := S{x = nil} }`, "field"},
		{`package main
g: int = nil
main :: proc() {}`, "cannot initialize global 'g' of type int with 'nil'"},
		{`package main
g := nil
main :: proc() {}`, "cannot infer type for global 'g'"},
	}
	for tc in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, tc.text, &d)
		testing.expect(t, !p_ok, tc.needle)
		checked.destroy_program(&p)
		found := false
		for item in d.items {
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
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

@(test)
test_check_fixed_width_types_and_aliases :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
S :: struct {
	a: i8,
	b: i16,
	c: i32,
	d: i64,
	e: u8,
	f: u16,
	g: u32,
	h: u64,
}
s_i8: int = size_of(i8)
s_i16: int = size_of(i16)
s_i32: int = size_of(i32)
s_i64: int = size_of(i64)
s_u8: int = size_of(u8)
s_u16: int = size_of(u16)
s_u32: int = size_of(u32)
s_u64: int = size_of(u64)
a_i16: int = align_of(i16)
a_u32: int = align_of(u32)
off_b: int = offset_of(S, b)
off_d: int = offset_of(S, d)
off_h: int = offset_of(S, h)
sz_s: int = size_of(S)
al_s: int = align_of(S)
bu: byte = 7
rn: rune = -2
un: uint = 18446744073709551615
up: uintptr = 123
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect(t, types.kind_of(&program.types, types.I8) == .I8)
	testing.expect(t, types.is_integer(&program.types, types.I16))
	testing.expect(t, types.is_integer(&program.types, types.U64))
	testing.expect(t, types.is_signed_integer(&program.types, types.I32))
	testing.expect(t, types.is_unsigned_integer(&program.types, types.U16))
	// Locate the global for each name using the existing helper style.
	names := []string{
		"s_i8", "s_i16", "s_i32", "s_i64", "s_u8", "s_u16", "s_u32", "s_u64",
		"a_i16", "a_u32", "off_b", "off_d", "off_h", "sz_s", "al_s",
	}
	wants := []u64{1, 2, 4, 8, 1, 2, 4, 8, 2, 4, 2, 8, 24, 32, 8}
	for name, i in names {
		idx := find_global(&program, name)
		testing.expect(t, idx >= 0)
		if idx >= 0 {
			testing.expect_value(t, program.globals[idx].int_value, wants[i])
		}
	}
	bu := find_global(&program, "bu")
	rn := find_global(&program, "rn")
	un := find_global(&program, "un")
	up := find_global(&program, "up")
	testing.expect(t, bu >= 0 && rn >= 0 && un >= 0 && up >= 0)
	if bu >= 0 && rn >= 0 && un >= 0 && up >= 0 {
		testing.expect_value(t, program.globals[bu].type, types.U8)
		testing.expect_value(t, program.globals[rn].type, types.RUNE)
		testing.expect_value(t, program.globals[un].type, types.UINT)
		up_id := types.find_named(&program.types, "uintptr")
		testing.expect(t, up_id != types.INVALID && up_id != types.U64)
		testing.expect_value(t, program.globals[up].type, up_id)
		testing.expect_value(t, program.globals[rn].int_value, ~u64(1))
		testing.expect_value(t, program.globals[un].int_value, ~u64(0))
	}
}

@(test)
test_check_fixed_width_constants_and_conversions :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
CA :: i8(127) + 1
CB :: u8(255) + 2
CC :: i16(-32767) - 1
CD :: i8(-7) / i8(2)
CE :: u8(250) % u8(7)
CF :: i8(-1) < i8(1)
CG :: u8(250) > u8(7)
CH :: u16(65535) / 256
CI :: u64(18446744073709551615) + 1
ga: i8 = CA
gb: u8 = CB
gc: i16 = CC
gd: i8 = CD
ge: u8 = CE
gf: bool = CF
gg: bool = CG
gh: u16 = CH
gi: u64 = CI
maxu: u64 = 18446744073709551615
i8min: i8 = -128
u16max: u16 = 65535
main :: proc() -> int {
	x: i8 = -5
	y := i32(300)
	z := u64(18446744073709551615)
	w := i8(y)
	u := f64(x)
	return int(w) + int(z) + int(u) + int(y)
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	global_names := []string{"ga", "gb", "gc", "gd", "ge", "gh", "gi", "maxu", "i8min", "u16max"}
	global_wants := []u64{~u64(127), u64(1), ~u64(32767), ~u64(2), u64(5), u64(255), u64(0), ~u64(0), ~u64(127), u64(65535)}
	for name, i in global_names {
		idx := find_global(&program, name)
		testing.expect(t, idx >= 0)
		if idx >= 0 {
			testing.expect_value(t, program.globals[idx].int_value, global_wants[i])
		}
	}
	testing.expect_value(t, program.globals[find_global(&program, "gf")].bool_value, true)
	testing.expect_value(t, program.globals[find_global(&program, "gg")].bool_value, true)

	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	body := program.procs[mi].stmts
	// x, y, z, w, u declarations.
	testing.expect_value(t, body[0].expr.type, types.I8)
	testing.expect_value(t, body[1].expr.type, types.I32)
	testing.expect_value(t, body[2].expr.type, types.U64)
	testing.expect_value(t, body[3].expr.kind, checked.Expr_Kind.Conversion)
	testing.expect_value(t, body[3].expr.type, types.I8)
	testing.expect_value(t, body[4].expr.type, types.F64)
}

@(test)
test_check_fixed_width_rejections :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		needle: string,
	}{
		{`package main
main :: proc() -> int {
	x: i8 = 128
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: i8 = -129
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: u8 = 256
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: u8 = -1
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: u16 = 65536
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: i16 = -32769
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: i32 = 2147483648
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: u32 = 4294967296
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: i64 = 9223372036854775808
	return 0
}`, "cannot initialize"},
		{`package main
main :: proc() -> int {
	x: i8 = 1
	x = 200
	return 0
}`, "cannot assign"},
		{`package main
f :: proc(a: i8) {}
main :: proc() {
	f(128)
}`, "argument 1"},
		{`package main
f :: proc(a: u32) {}
main :: proc() {
	f(-1)
}`, "argument 1"},
		{`package main
main :: proc() -> int {
	x: i32 = 2
	y: i16 = 3
	return int(x + y)
}`, "operator requires"},
	}
	for tc in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, tc.text, &d)
		testing.expect(t, !p_ok, tc.needle)
		checked.destroy_program(&p)
		found := false
		for item in d.items {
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
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

// The inliner must not leave a switch case's bound_local at its zero value:
// only cases that really bind a variable may point at a local.
@(test)
test_inline_switch_cases_have_no_binding :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
pick :: #force_inline proc(x: int) -> int {
	switch x {
	case 1:
		return 10
	case:
		return 20
	}
}
main :: proc() -> int {
	p := 2
	q := pick(p)
	return p * 100 + q
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, ok)
	if !ok {
		return
	}
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	if mi < 0 {
		return
	}
	found := 0
	check_switch_bindings(t, program.procs[mi].stmts[:], &found)
	testing.expectf(t, found > 0, "no inlined switch found")
}

@(private)
check_switch_bindings :: proc(t: ^testing.T, stmts: []^checked.Stmt, found: ^int) {
	for s in stmts {
		if s == nil {
			continue
		}
		if s.kind == .Switch {
			found^ += 1
			for c in s.cases {
				testing.expectf(t, c.bound_local < 0, "inlined switch case claims a binding of local %d", c.bound_local)
			}
		}
		check_switch_bindings(t, s.body, found)
		check_switch_bindings(t, s.else_body, found)
		for cs in s.cases {
			check_switch_bindings(t, cs.body, found)
		}
	}
}

// call_base_name_is must agree with call_base_name(name) == base for every
// name shape: plain, package-prefixed, poly-suffixed, multi-suffixed, empty.
@(test)
test_call_base_name_is :: proc(t: ^testing.T) {
	names := []string{
		"",
		"$",
		"foo",
		"foo$T=int",
		"__pkg1$foo",
		"__pkg1$foo$file0",
		"foo$file0$T=int",
		"a$b",
	}
	bases := []string{
		"",
		"$",
		"foo",
		"T=int",
		"file0",
		"bar",
		"a",
		"b",
		"__pkg1$foo",
	}
	for name in names {
		for base in bases {
			want := call_base_name(name) == base
			got := call_base_name_is(name, base)
			testing.expectf(t, got == want, "call_base_name_is(%q, %q) = %v, want %v (call_base_name = %q)", name, base, got, want, call_base_name(name))
		}
	}
}

// The base-name fallback of the const evaluator's proc lookup keeps a
// package-qualified callee inside its own package: the flattened AST of a
// merged program holds every package's procedures, so __pkg4$sign must not
// resolve to __pkg10$sign.
@(test)
test_proc_base_lookup_key :: proc(t: ^testing.T) {
	expect := proc(t: ^testing.T, name, want: string) {
		got := proc_base_lookup_key(name)
		testing.expectf(t, got == want, "proc_base_lookup_key(%q) = %q, want %q", name, got, want)
	}
	expect(t, "foo", "foo")
	expect(t, "foo$T=int", "T=int")
	expect(t, "__pkg1$foo", "__pkg1$foo")
	expect(t, "__pkg1$foo$file0", "__pkg1$foo")
	expect(t, "__pkg1$foo$T=int", "__pkg1$foo")
	expect(t, "__pkg10$sign", "__pkg10$sign")
	// A different package with the same base name is a different key.
	testing.expect(t, proc_base_lookup_key("__pkg4$sign") != proc_base_lookup_key("__pkg10$sign"))
}

// A bit_set constant with an explicit backing type wider than 128 bits
// may name elements above bit 127 in every constant-required context: a
// `::` constant, constant operators, and a file-scope global initializer
// (M8.127). The official compiler accepts all of these.
@(test)
test_check_wide_bit_set_constants :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
S :: bit_set[0..<256; [4]u64]
X :: S{127, 128, 200, 255}
Y :: X | S{1}
Z :: ~X
C :: 200 in X && X == S{127, 128, 200, 255}
g: S = X
h: S : {200}
main :: proc() -> int {
	if !(200 in X) || !(200 in g) || !(200 in h) || !C { return 1 }
	return 0
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	testing.expect_value(t, len(diags.items), 0)
}

// Elements at or beyond the valid range of a wide bit_set are rejected,
// as is a backing type too small for the range and an enum range wider
// than 128 bits without a backing type (the official compiler's rules).
@(test)
test_check_wide_bit_set_constants_rejected :: proc(t: ^testing.T) {
	cases := []string{
		`package main
S :: bit_set[0..<256; [4]u64]
X :: S{256}
main :: proc() {}`, // element past the range
		`package main
S :: bit_set[0..<256; u64]
main :: proc() {}`, // backing smaller than the range
		`package main
E :: enum { A = 0, B = 200 }
S :: bit_set[E]
main :: proc() {}`, // >128 bits without a backing type
	}
	for text in cases {
		file: source.File
		defer source.file_destroy(&file)
		diags: diag.List
		defer diag.destroy(&diags)
		program, ok := check_text(&file, text, &diags)
		defer checked.destroy_program(&program)
		testing.expectf(t, !ok && len(diags.items) > 0, "wide bit_set case unexpectedly accepted:\n%s", text)
	}
}

// An untyped brace literal with no bit_set type in context is rejected
// ("Missing type in compound literal"), in constant and runtime contexts
// alike; a bit_set type from an expected type or a typed sibling operand
// still determines it, wide elements included.
@(test)
test_check_untyped_bit_set_literal_rejected :: proc(t: ^testing.T) {
	cases := []string{
		`package main
X :: {200}
main :: proc() {}`, // untyped constant declaration
		`package main
X :: {}
main :: proc() {}`, // untyped empty constant declaration
		`package main
X :: {1} + {2}
main :: proc() {}`, // no typed operand to infer from
		`package main
main :: proc() { x := {1, 2}; _ = x }`, // inferred local variable
		`package main
X := {200}
main :: proc() {}`, // inferred global
	}
	for text in cases {
		file: source.File
		defer source.file_destroy(&file)
		diags: diag.List
		defer diag.destroy(&diags)
		program, ok := check_text(&file, text, &diags)
		defer checked.destroy_program(&program)
		testing.expectf(t, !ok && len(diags.items) > 0, "untyped bit_set case unexpectedly accepted:\n%s", text)
	}
}

@(test)
test_check_bit_set_literal_sibling_inference :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
S :: bit_set[0..<256; [4]u64]
X :: S{1} | {200}
Y :: {200} | S{1}
Z :: {200} <= S{200, 1}
main :: proc() -> int {
	x: S = {200}
	if !(200 in X) || !(200 in Y) || !Z || !(200 in x) { return 1 }
	return 0
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	testing.expect_value(t, len(diags.items), 0)
}

@(test)
test_check_pointer_using_equality :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	// Pointer equality upcasts a derived pointer to a base reached through
	// `using` fields (either operand order, `!=`, transitively, and at a
	// nonzero offset), matching the return/argument conversion.
	program, ok := check_text(&file, `package main
Base :: struct { x: int }
Mid :: struct { using b: Base, y: int }
Derived :: struct { using m: Mid, z: int }
OffBase :: struct { x: int }
OffDerived :: struct { pad: [2]int, using b: OffBase, w: int }
f :: proc(p: ^Derived, q: ^Base) -> bool { return p == q }
g :: proc(p: ^Base, q: ^Derived) -> bool { return p != q }
h :: proc(p: ^OffDerived, q: ^OffBase) -> bool { return p == q }
i :: proc(p: ^OffBase, q: ^OffDerived) -> bool { return p == q }
main :: proc() {}
`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	testing.expect_value(t, len(diags.items), 0)

	// Unrelated pointer types still cannot be compared for equality.
	file2: source.File
	defer source.file_destroy(&file2)
	diags2: diag.List
	defer diag.destroy(&diags2)

	program2, ok2 := check_text(&file2, `package main
Base :: struct { x: int }
Derived :: struct { using b: Base, y: int }
Other :: struct { x: int }
f :: proc(p: ^Derived, q: ^Other) -> bool { return p == q }
main :: proc() {}
`, &diags2)
	defer checked.destroy_program(&program2)

	testing.expect(t, !ok2)
	testing.expect(t, len(diags2.items) > 0)
}

@(test)
test_check_ref_and_forwarded_using_conversions :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	// A reference local auto-dereferences to its element value, which
	// may convert further through a `using` chain (^Expr element where
	// ^Node is expected), and a multi-value return forwarding one call
	// may convert each forwarded result the same way.
	program, ok := check_text(&file, `package main
Node :: struct { x: int }
Expr :: struct { using node_base: Node, y: int }
Call_Expr :: struct { using expr_base: Expr, args: []^Expr }
take_node :: proc(n: ^Node) -> bool { return n != nil }
f :: proc(v: ^Call_Expr) -> bool {
	for &arg in v.args {
		if !take_node(arg) { return false }
	}
	return true
}
g :: proc(v: ^Call_Expr) -> ^Node {
	for &arg in v.args { return arg }
	return nil
}
get_call :: proc() -> (^Call_Expr, bool) { return nil, true }
get_expr :: proc() -> (^Expr, bool) { return get_call() }
get_node :: proc() -> (^Node, bool) { return get_call() }
main :: proc() {}
`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	testing.expect_value(t, len(diags.items), 0)

	// A forwarded result with no implicit conversion (i32 -> i64) and a
	// reference value used where a pointer to its element is expected
	// are still rejected.
	file2: source.File
	defer source.file_destroy(&file2)
	diags2: diag.List
	defer diag.destroy(&diags2)

	program2, ok2 := check_text(&file2, `package main
get_i32 :: proc() -> (i32, bool) { return 1, true }
fwd :: proc() -> (i64, bool) { return get_i32() }
take_ptr :: proc(n: ^int) -> bool { return n != nil }
h :: proc(s: []int) -> bool {
	for &x in s { return take_ptr(x) }
	return false
}
main :: proc() {}
`, &diags2)
	defer checked.destroy_program(&program2)

	testing.expect(t, !ok2)
	testing.expect(t, len(diags2.items) > 0)
}

// Complex/quaternion arithmetic the reference accepts: compound assignment
// on scalars, element-wise binary/unary/compound operations on arrays
// (including nested arrays, scalar broadcasts by element/component type or
// literal, and distinct element types). The checked tree desugars the
// array forms per element and scalar complex compound assignment to a
// plain binary assignment, which both backends already emit.
@(test)
test_check_complex_compound_and_array_arith :: proc(t: ^testing.T) {
	cases := []string{
		`package main
main :: proc() { a: complex32; b: complex32; a += b; a -= b; a *= b; a /= b; _ = a }`,
		`package main
main :: proc() { a: complex64; b: complex64; a += b; a -= b; a *= b; a /= b; _ = a }`,
		`package main
main :: proc() { a: complex128; b: complex128; a += b; a -= b; a *= b; a /= b; _ = a }`,
		`package main
main :: proc() { a: complex64; a += 1; a *= 2.5; a += -1; a += complex(1, 2); a += 1 + 2i; _ = a }`,
		`package main
main :: proc() { a: [3]complex32; b: [3]complex32; _ = a + b; _ = a - b; _ = a * b; _ = a / b; _ = -a }`,
		`package main
main :: proc() { a: [3]complex64; b: [3]complex64; _ = a + b; _ = a - b; _ = a * b; _ = a / b; _ = -a }`,
		`package main
main :: proc() { a: [3]complex128; b: [3]complex128; _ = a + b; _ = a * b; _ = -a }`,
		`package main
main :: proc() { a: [3]quaternion128; b: [3]quaternion128; _ = a + b; _ = a * b; _ = a / b; _ = -a }`,
		`package main
main :: proc() { a: [3]quaternion256; b: [3]quaternion256; _ = a + b; _ = a * b; _ = -a }`,
		`package main
main :: proc() { a: [3]complex64; a += a; a -= a; a *= a; a /= a; _ = a }`,
		`package main
main :: proc() { a: [3]quaternion128; a += a; a *= a; a /= a; _ = a }`,
		`package main
main :: proc() { a: [3]complex64; b: complex64; _ = a + b; _ = b + a; _ = a * b; _ = b / a; a += b; a *= b; _ = a }`,
		`package main
main :: proc() { a: [3]complex64; f: f32; _ = a + f; a += f; _ = a }`,
		`package main
main :: proc() { a: [3]complex32; f: f16; _ = a + f; _ = a }`,
		`package main
main :: proc() { a: [3]quaternion128; f: f32; _ = a + f; a += f; _ = a }`,
		`package main
main :: proc() { a: [3]complex64; _ = a + 1; _ = a + complex(1, 2); _ = a + (1 + 2i); a += 1; a += 1 + 2i; _ = a }`,
		`package main
main :: proc() { a: [2][3]complex64; b: [2][3]complex64; c: complex64; _ = a + b; _ = a * b; _ = -a; a += b; a += c; _ = a }`,
		`package main
MyC :: distinct complex64
main :: proc() { a: MyC; b: MyC; a += b; a *= b; _ = a; x: [3]MyC; _ = x + x; _ = -x; x += x; _ = x }`,
		`package main
A :: -[3]complex64{1, 2, 3}
main :: proc() { _ = A }`,
		`package main
main :: proc() { m := make(map[string]complex64); m["a"] = complex(1, 1); m["a"] *= complex(0, 1); m["a"] += 1; _ = m["a"] }`,
		`package main
main :: proc() { m := make(map[string][3]complex64); b: [3]complex64; m["a"] += b; _ = m["a"] }`,
	}
	for text in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, text, &d)
		testing.expectf(t, p_ok && len(d.items) == 0, "complex arith case unexpectedly rejected:\n%s", text)
		checked.destroy_program(&p)
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

// The still-rejected complex/quaternion forms: remainder compound
// assignment, mismatched scalar broadcasts (a wider float or integer
// variable is not the element/component type), mismatched array shapes,
// and map compound assignment with a mismatched operand.
@(test)
test_check_complex_arith_rejected :: proc(t: ^testing.T) {
	cases := []struct {
		text:   string,
		needle: string,
	}{
		{`package main
main :: proc() { a: complex64; b: complex64; a %= b; _ = a }`, "compound assignment requires"},
		{`package main
main :: proc() { a: [3]complex64; b: [3]complex64; a %= b; _ = a }`, "compound assignment requires"},
		{`package main
main :: proc() { a: complex64; b: f64; a += b; _ = a }`, "compound assignment requires"},
		{`package main
main :: proc() { a: [3]complex64; b: f64; _ = a + b }`, "operator requires"},
		{`package main
main :: proc() { a: [3]complex64; b: i32; _ = a + b }`, "operator requires"},
		{`package main
main :: proc() { a: [3]complex64; b: complex128; _ = a + b }`, "operator requires"},
		{`package main
main :: proc() { a: [3]complex64; b: [2]complex64; _ = a + b }`, "operator requires"},
		{`package main
main :: proc() { a: [3]quaternion128; b: f64; _ = a + b }`, "operator requires"},
		{`package main
main :: proc() { m := make(map[string]complex64); b: f32; m["a"] += b; _ = m["a"] }`, "compound assignment requires"},
	}
	for tc in cases {
		f: source.File
		d: diag.List
		p, p_ok := check_text(&f, tc.text, &d)
		testing.expect(t, !p_ok, tc.needle)
		checked.destroy_program(&p)
		found := false
		for item in d.items {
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
		diag.destroy(&d)
		source.file_destroy(&f)
	}
}

// A when-compaction rewrites file.procs in place (prune_inactive_when_decls),
// which used to leave the per-file AST proc index covering the old, longer
// list: the next constant lookup sliced file.procs out of range and the
// compiler trapped (SIGILL on the bounds check).
@(test)
test_ast_proc_index_survives_proc_compaction :: proc(t: ^testing.T) {
	old := ast_proc_index_cache
	cache := Ast_Proc_Index_Cache{}
	ast_proc_index_cache = &cache
	defer {
		for _, &idx in cache.files {
			strtab.destroy(&idx.by_name)
			strtab.destroy(&idx.by_base_nonpoly)
		}
		delete(cache.files)
		ast_proc_index_cache = old
	}

	file := ast.File{}
	file.procs = make([]ast.Proc, 3)
	defer delete(file.procs)
	file.procs[0].name = "a"
	file.procs[1].name = "b"
	file.procs[2].name = "c"

	testing.expect_value(t, ast_proc_index_find(&file, "b"), 1)

	// Simulate the compaction dropping the last procedure: the cached index
	// still covers the old length and must rebuild instead of slicing
	// 3:2.
	file.procs = file.procs[:2]
	testing.expect_value(t, ast_proc_index_find(&file, "a"), 0)
	testing.expect_value(t, ast_proc_index_find(&file, "c"), -1)

	// Explicit invalidation drops the entry entirely.
	ast_proc_index_invalidate(&file)
	_, exists := cache.files[&file]
	testing.expect(t, !exists)
}

// A procedure-group call resolves per argument: a type argument (int) only
// fits the member whose parameter is `$T: typeid`, a value argument (7) only
// fits the polymorphic value member `x: $T`. The consumed argument belongs to
// the winning candidate.
@(test)
test_proc_group_type_and_value_parameter :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
proc_type  :: #force_no_inline proc($T: typeid) -> int { return 1 }
proc_value :: #force_no_inline proc(x: $T)      -> int { return 2 }
group :: proc{proc_type, proc_value}
main :: proc() -> int {
	a := group(int)
	b := group(7)
	return a + b
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	mi := proc_index(&program, "main")
	testing.expect(t, mi >= 0)
	if mi < 0 {
		return
	}
	main_p := &program.procs[mi]
	// The members are specialized as "proc_type$0" / "proc_value$1", so match
	// the base name by prefix.
	base_index :: proc(program: ^checked.Program, base: string) -> int {
		for i in 0 ..< len(program.procs) {
			if strings.has_prefix(program.procs[i].name, base) {
				return i
			}
		}
		return -1
	}
	// group(int): the typeid member wins.
	pt_i := base_index(&program, "proc_type")
	testing.expect(t, pt_i >= 0 && stmts_have_call(main_p.stmts[:], pt_i), "group(int) did not resolve to proc_type")
	// group(7): the polymorphic value member wins.
	pv_i := base_index(&program, "proc_value")
	testing.expect(t, pv_i >= 0 && stmts_have_call(main_p.stmts[:], pv_i), "group(7) did not resolve to proc_value")
}

@(test)
test_main_package_names_scoped_to_main :: proc(t: ^testing.T) {
	// Main-package declarations are plain-named; imported packages are
	// "__pkgN$"-prefixed. An imported package's unqualified lookup must not
	// resolve the main package's declarations (the official compiler scopes
	// them to the main package), while the main package itself resolves both.
	program := checked.Program{}
	append(&program.procs, checked.Procedure{name = "unreachable"})
	append(&program.procs, checked.Procedure{name = "__pkg1$probe"})
	defer delete(program.procs)
	append(&program.globals, checked.Global{name = "counter"})
	append(&program.globals, checked.Global{name = "__pkg1$counter"})
	defer delete(program.globals)
	wrap_decl := ast.Proc{name = "wrap"}
	wrap_imported := ast.Proc{name = "__pkg1$wrap"}
	templates: [dynamic]Generic_Template
	append(&templates, Generic_Template{decl = &wrap_decl})
	append(&templates, Generic_Template{decl = &wrap_imported})
	defer delete(templates)

	c := Checker{program = &program, templates = &templates}
	defer {
		delete(c.template_index)
		delete(c.template_by_base)
	}

	main_p := &program.procs[0]
	imported_p := &program.procs[1]

	c.procedure = main_p
	testing.expect_value(t, find_proc_in_scope(&c, "unreachable"), 0)
	testing.expect_value(t, find_proc_in_scope(&c, "__pkg1$probe"), 1)
	testing.expect_value(t, find_global_in_scope(&c, "counter"), 0)
	testing.expect_value(t, find_generic_template_in_scope(&c, "wrap"), 0)

	c.procedure = imported_p
	testing.expect_value(t, find_proc_in_scope(&c, "unreachable"), -1)
	testing.expect_value(t, find_proc_in_scope(&c, "__pkg1$probe"), 1)
	testing.expect_value(t, find_global_in_scope(&c, "counter"), -1)
	testing.expect_value(t, find_global_in_scope(&c, "__pkg1$counter"), 1)
	testing.expect_value(t, find_generic_template_in_scope(&c, "wrap"), -1)
	testing.expect_value(t, find_generic_template_in_scope(&c, "__pkg1$wrap"), 1)
}

@(test)
test_keyword_and_blank_identifier_declaration_names :: proc(t: ^testing.T) {
	// `context` is a keyword in the reference tokenizer: it can never name a
	// declaration, a loop variable or a label, in any scope. It stays usable
	// as the implicit context value, and an inactive `when` branch is not
	// checked (the reference accepts the same programs).
	reject := []struct {
		text:   string,
		needle: string,
	}{
		{`package main
main :: proc() {
	context := 3
	_ = context
}`, "A variable declaration must be an identifier, got 'context'"},
		{`package main
main :: proc() {
	context: int
	_ = context
}`, "A variable declaration must be an identifier, got 'context'"},
		{`package main
main :: proc() {
	context: int = 3
	_ = context
}`, "A variable declaration must be an identifier, got 'context'"},
		{`package main
main :: proc() {
	context, x := 1, 2
	_, _ = context, x
}`, "A variable declaration must be an identifier, got 'context'"},
		{`package main
context: int
main :: proc() { _ = context }`, "A declaration's name must be an identifier, got implicit"},
		{`package main
context :: 3
main :: proc() { _ = context }`, "A declaration's name must be an identifier, got implicit"},
		{`package main
main :: proc() {
	context :: 3
	_ = context
}`, "A declaration's name must be an identifier, got implicit"},
		{`package main
context :: proc() {}
main :: proc() { context() }`, "A declaration's name must be an identifier, got implicit"},
		{`package main
context :: struct { x: int }
main :: proc() {}`, "A declaration's name must be an identifier, got implicit"},
		{`package main
main :: proc() {
	for context in 0..<3 {
		_ = context
	}
}`, "A variable declaration must be an identifier, got 'context'"},
		{`package main
main :: proc() {
	for context, i in 0..<3 {
		_, _ = context, i
	}
}`, "A variable declaration must be an identifier, got 'context'"},
		{`package main
main :: proc() {
	context: for i in 0..<3 {
		_ = i
	}
}`, "A label's name must be an identifier"},
		{`package main
main :: proc() {
	x: context
	_ = x
}`, "unsupported local type"},
		{`package main
S :: struct { ctx: int }
main :: proc() {
	_ = S{context = 3}
}`, "has no field 'context'"},
		{`package main
f :: proc(ctx: int) {}
main :: proc() { f(context = 3) }`, "unknown named argument 'context'"},
		// The blank identifier rules next to it.
		{`package main
main :: proc() {
	_ := 3
}`, "No new declarations on the left hand side"},
		{`package main
main :: proc() {
	_: int
}`, "No new declarations on the left hand side"},
		{`package main
main :: proc() {
	_, _ := 1, 2
}`, "No new declarations on the left hand side"},
		{`package main
main :: proc() {
	_: for i in 0..<3 {
		_ = i
	}
}`, "A label's name cannot be a blank identifier"},
		// Non-identifier range/iterator values: the reference keeps the value
		// expressions and rejects the non-identifier ones.
		{`package main
main :: proc() {
	s := []int{1}
	for typeid in s {
	}
}`, "A variable declaration must be an identifier, got 'typeid'"},
		{`package main
main :: proc() {
	for typeid in 0..<3 {
	}
}`, "A variable declaration must be an identifier, got 'typeid'"},
		{`package main
main :: proc() {
	s := []int{1}
	for x.a in s {
	}
}`, "A variable declaration must be an identifier, got 'x.a'"},
		{`package main
main :: proc() {
	for 1 in 0..<3 {
	}
}`, "A variable declaration must be an identifier, got '1'"},
		// A keyword where the field list expects a type: rejected like the
		// reference, and it must not crash the parser.
		{`package main
f :: proc(enum: int) {}
main :: proc() { f(1) }`, "Expected a type, got ':'"},
	}
	for tc in reject {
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

	accept := []string{
		// The implicit context value stays usable.
		`package main
main :: proc() {
	c := context
	_ = c
}`,
		// An inactive `when` branch is not checked.
		`package main
main :: proc() {
	when false {
		context := 3
		_ = context
		_ := 3
	}
}`,
		`package main
when false {
	context :: 3
}
main :: proc() {}`,
		// Blank identifiers that discard are fine.
		`package main
main :: proc() {
	_ = 3
	x, _ := 1, 2
	_ = x
	for _ in 0..<1 {}
}`,
		`package main
main :: proc() {
	_ :: 3
}`,
		// A blank declaration declares nothing: a nearby `_ =` stays a
		// discard (the nested-const mangling must not rewrite it).
		`package main
main :: proc() {
	_ = 3
	_ :: 3
}`,
		`package main
main :: proc() {
	_ :: 3
	_ = 3
}`,
		`package main
main :: proc() {
	_ :: 3
	_ :: 4
	_ = 3
}`,
		// A non-identifier loop value in an inactive `when` branch is not
		// checked.
		`package main
main :: proc() {
	when false {
		for typeid in 0..<3 {
		}
		for 1 in 0..<3 {
		}
	}
}`,
		`package main
_ :: 3
f :: proc(_: int) {}
main :: proc() { f(3) }`,
	}
	for text in accept {
		file: source.File
		diags: diag.List
		program, ok := check_text(&file, text, &diags)
		if !ok {
			for item in diags.items {
				testing.expectf(t, false, "unexpected diagnostic: %s", item.message)
			}
		}
		testing.expect(t, ok)
		testing.expect_value(t, len(diags.items), 0)
		checked.destroy_program(&program)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

@(test)
test_parent_statics_deterministic_order :: proc(t: ^testing.T) {
	// The static locals a nested procedure inherits from its parent are
	// appended to its locals in this order, and the frame layout depends on
	// it: map iteration order here once made identical builds differ by one
	// stack slot (core:math gamma_f64 / is_neg_int).
	saved_list := parent_statics_list
	saved_reg := parent_statics_registry
	parent_statics_list = nil
	parent_statics_registry = nil
	defer {
		delete(parent_statics_list)
		for _, inner in parent_statics_registry {
			delete(inner)
		}
		delete(parent_statics_registry)
		parent_statics_list = saved_list
		parent_statics_registry = saved_reg
	}

	pk := "__pkg1$gamma_f64"
	other := "__pkg2$gamma_f64"
	// Deliberately not alphabetical; `q` is declared twice (a later scope
	// shadows the earlier one for a nested proc below it) and `foreign`
	// belongs to another package's procedure.
	append(&parent_statics_list, Static_Entry{parent = pk, name = "zeta", gi = 1, pos = 10})
	append(&parent_statics_list, Static_Entry{parent = pk, name = "alpha", gi = 2, pos = 20})
	append(&parent_statics_list, Static_Entry{parent = pk, name = "q", gi = 3, pos = 30})
	append(&parent_statics_list, Static_Entry{parent = other, name = "foreign", gi = 4, pos = 15})
	append(&parent_statics_list, Static_Entry{parent = pk, name = "q", gi = 5, pos = 40})

	got := select_parent_statics(pk, 35)
	defer delete(got)
	testing.expect_value(t, len(got), 3)
	testing.expect_value(t, got[0].name, "zeta")
	testing.expect_value(t, got[1].name, "alpha")
	testing.expect_value(t, got[2].name, "q")
	// The latest declaration at or before the nested proc, not the later one.
	testing.expect_value(t, got[2].gi, 3)

	// A forward reference (before every declaration) keeps the earliest
	// declaration of each name, still in declaration order.
	got2 := select_parent_statics(pk, 0)
	defer delete(got2)
	testing.expect_value(t, len(got2), 3)
	testing.expect_value(t, got2[0].name, "zeta")
	testing.expect_value(t, got2[1].name, "alpha")
	testing.expect_value(t, got2[2].gi, 3)

	// No list entries for the key: the registry fallback is name-sorted.
	clear(&parent_statics_list)
	parent_statics_registry = make(map[string]map[string]int)
	inner := make(map[string]int)
	inner["omega"] = 10
	inner["beta"] = 11
	inner["delta"] = 12
	parent_statics_registry[pk] = inner
	got3 := select_parent_statics(pk, 0)
	defer delete(got3)
	testing.expect_value(t, len(got3), 3)
	testing.expect_value(t, got3[0].name, "beta")
	testing.expect_value(t, got3[1].name, "delta")
	testing.expect_value(t, got3[2].name, "omega")
}

@(test)
test_parent_key_deterministic :: proc(t: ^testing.T) {
	reg := make(map[string]map[string]int)
	defer {
		for _, inner in reg {
			delete(inner)
		}
		delete(reg)
	}
	for k in ([]string{"__pkg2$gamma_f64", "__pkg1$gamma_f64", "__pkg1$gamma_f64$7", "other"}) {
		reg[k] = make(map[string]int)
	}
	// An exact match wins.
	testing.expect_value(t, find_parent_key(reg, "__pkg1$gamma_f64", "__pkg1$x"), "__pkg1$gamma_f64")
	// The nested procedure's own package is preferred over map order.
	testing.expect_value(t, find_parent_key(reg, "gamma_f64", "__pkg1$__odinc_nested_1_is_neg_int"), "__pkg1$gamma_f64")
	// No package hint: the lexicographically smallest match.
	testing.expect_value(t, find_parent_key(reg, "gamma_f64", "x"), "__pkg1$gamma_f64")
	// The suffix must sit on a '$' boundary.
	testing.expect_value(t, find_parent_key(reg, "amma_f64", "__pkg1$x"), "")
}
