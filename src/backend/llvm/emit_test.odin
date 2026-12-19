package llvm

import "../../ast"
import "../../checked"
import "../../diag"
import "../../ir"
import "../../lexer2"
import "../../parser2"
import "../../sema"
import "../../source"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Differential test for the optional LLVM backend (experiment L0).
//
// The scalar programs are the same snippets as the src/ir interpreter corpus
// (src/ir/lower_test.odin), minus the multi-return case, plus a bool-global
// case the interpreter corpus does not cover. Each one is checked by
// the real frontend, lowered to IR, emitted as LLVM text, verified with `opt
// -passes=verify` when available, compiled with clang at -O0 and -O2, run, and
// compared with the direct emitter's exit status.
//
// The test needs ODINC_BIN (set by tests/run.sh) and an external clang; it
// returns without asserting anything when either is missing, so the default
// test suite never depends on LLVM.

@(private)
Llvm_Case :: struct {
	name: string,
	text: string,
	exit: int, // low 8 bits are the process exit status
}

@(private)
LLVM_CASES := []Llvm_Case{
	{
		// Not in the interpreter corpus: a bool global is one byte in memory
		// and its initializer comes from checked.Global.bool_value.
		"bool_global",
		`package main
flag: bool = true
count: u8 = 7
main :: proc() -> int {
	if flag {
		count += 1
	}
	return int(count)
}`,
		8,
	},
	{
		"straight",
		`package main
main :: proc() -> int {
	x := 40
	y := 2
	return x + y
}`,
		42,
	},
	{
		"if_no_else",
		`package main
main :: proc() -> int {
	x := 5
	if x > 3 {
		return 1
	}
	return 0
}`,
		1,
	},
	{
		"if_else",
		`package main
main :: proc() -> int {
	x := 1
	if x > 3 {
		return 1
	} else {
		return 2
	}
}`,
		2,
	},
	{
		"calls",
		`package main
add :: proc(a, b: int) -> int {
	return a + b
}
mul :: proc(a, b: int) -> int {
	return a * b
}
main :: proc() -> int {
	return add(mul(3, 4), 30)
}`,
		42,
	},
	{
		"fib_recursive",
		`package main
fib :: proc(n: int) -> int {
	if n < 2 {
		return n
	}
	return fib(n - 1) + fib(n - 2)
}
main :: proc() -> int {
	return fib(10)
}`,
		55,
	},
	{
		"compound_assign",
		`package main
main :: proc() -> int {
	x := 1
	x += 4
	x *= 3
	x -= 1
	return x
}`,
		14,
	},
	{
		"u8_wraps",
		`package main
main :: proc() -> int {
	u: u8 = 200
	u += 100
	return int(u)
}`,
		44,
	},
	{
		"f64_math",
		`package main
main :: proc() -> int {
	x: f64 = 2.5
	y := x * 4.0
	return int(y)
}`,
		10,
	},
	{
		"f32_math",
		`package main
main :: proc() -> int {
	x: f32 = 1.5
	y := x * 2
	return int(y)
}`,
		3,
	},
	{
		"named_result",
		`package main
f :: proc() -> (r: int) {
	r = 7
	return
}
main :: proc() -> int {
	return f()
}`,
		7,
	},
	{
		"short_circuit",
		`package main
main :: proc() -> int {
	x := 0
	if x != 0 && 10 / x > 1 {
		return 1
	}
	if x == 0 || 10 / x > 1 {
		return 2
	}
	return 3
}`,
		2,
	},
	{
		"multi_assign_swap",
		`package main
main :: proc() -> int {
	a, b := 3, 7
	a, b = b, a
	return a * 10 + b
}`,
		73,
	},
	{
		"gcd",
		`package main
gcd :: proc(a, b: int) -> int {
	if b == 0 {
		return a
	}
	return gcd(b, a % b)
}
main :: proc() -> int {
	return gcd(48, 36)
}`,
		12,
	},
	{
		"global_scalar",
		`package main
g: int = 5
main :: proc() -> int {
	g += 2
	return g
}`,
		7,
	},
	{
		"pointer_param",
		`package main
inc :: proc(p: ^int) {
	p^ += 1
}
main :: proc() -> int {
	x := 5
	inc(&x)
	return x
}`,
		6,
	},
	{
		"unsigned_shift",
		`package main
main :: proc() -> int {
	x: u32 = 0xffff_ffff
	x >>= 4
	return int(x & 0xff)
}`,
		255,
	},
	{
		"signed_shift",
		`package main
main :: proc() -> int {
	x := -16
	x >>= 2
	return -x
}`,
		4,
	},
	{
		"u8_shift",
		`package main
main :: proc() -> int {
	u: u8 = 3
	u <<= 2
	return int(u)
}`,
		12,
	},
	{
		"signed_compare",
		`package main
main :: proc() -> int {
	x := -1
	if x < 0 {
		return 1
	}
	return 0
}`,
		1,
	},
	{
		"float_compare",
		`package main
main :: proc() -> int {
	x: f64 = 1.5
	if x < 2.0 {
		return 1
	}
	return 0
}`,
		1,
	},
	{
		"for_count",
		`package main
main :: proc() -> int {
	x := 0
	for i := 0; i < 5; i += 1 {
		x += i
	}
	return x
}`,
		10,
	},
	{
		"for_range",
		`package main
main :: proc() -> int {
	x := 0
	for i in 0..<5 {
		x += i
	}
	for i in 1..=3 {
		x += i
	}
	return x
}`,
		16,
	},
	{
		"for_while",
		`package main
main :: proc() -> int {
	x := 0
	for x < 3 {
		x += 1
	}
	return x
}`,
		3,
	},
	{
		"for_break_continue",
		`package main
main :: proc() -> int {
	x := 0
	for i := 0; i < 10; i += 1 {
		if i == 3 {
			continue
		}
		if i == 6 {
			break
		}
		x += i
	}
	return x
}`,
		12,
	},
	{
		"for_infinite",
		`package main
main :: proc() -> int {
	x := 0
	for {
		x += 1
		if x == 4 {
			break
		}
	}
	return x
}`,
		4,
	},
	{
		"bool_logic",
		`package main
main :: proc() -> int {
	a := true
	b := false
	if a && !b || b {
		return 3
	}
	return 4
}`,
		3,
	},
	{
		"switch_int",
		`package main
f :: proc(x: int) -> int {
	r := 0
	switch x {
	case 1:
		r += 10
		fallthrough
	case 2:
		r += 100
	case 3..<6:
		r += 1000
	case:
		r += 10000
	}
	return r
}
main :: proc() -> int {
	return f(1) + f(3) + f(9)
}`,
		11110 % 256,
	},
}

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
	return sema.check(f, diags)
}

@(private)
run_command :: proc(cmd: []string) -> (exit: int, stdout, stderr: []u8, ok: bool) {
	state, out, err_out, err := os.process_exec(os.Process_Desc{command = cmd}, context.allocator)
	if err != nil {
		return -1, nil, nil, false
	}
	return state.exit_code, out, err_out, true
}

@(private)
run_llvm_case :: proc(t: ^testing.T, odinc, clang, opt, tmp_root: string, c: Llvm_Case) {
	dir := fmt.aprintf("%s/llvm_%s", tmp_root, c.name)
	defer delete(dir)
	_ = os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expectf(t, false, "%s: cannot create temp dir", c.name)
		return
	}
	defer {
		_ = os.remove_all(dir)
	}

	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, checked_ok := check_text(&file, c.text, &diags)
	if !checked_ok {
		for d in diags.items {
			testing.expectf(t, false, "%s: check failed: %s", c.name, d.message)
		}
		return
	}
	defer checked.destroy_program(&program)

	m: ir.Lower_Module
	ir.lower_module_init(&m, &program)
	defer ir.lower_module_destroy(&m)

	text, emitted, reason := emit_program(&m)
	if !emitted {
		testing.expectf(t, false, "%s: llvm emit failed: %s", c.name, reason)
		delete(reason)
		return
	}
	defer delete(text)

	ll_path := fmt.aprintf("%s/main.ll", dir)
	defer delete(ll_path)
	src_path := fmt.aprintf("%s/main.odin", dir)
	defer delete(src_path)
	if err := os.write_entire_file(ll_path, transmute([]u8)text); err != nil {
		testing.expectf(t, false, "%s: cannot write .ll", c.name)
		return
	}
	if err := os.write_entire_file(src_path, transmute([]u8)c.text); err != nil {
		testing.expectf(t, false, "%s: cannot write source", c.name)
		return
	}

	if len(opt) > 0 {
		ex, out, err_out, ok := run_command([]string{opt, "-passes=verify", ll_path, "-o", "/dev/null"})
		if !ok || ex != 0 {
			testing.expectf(t, false, "%s: opt verify failed (%d): %s", c.name, ex, err_out)
		}
		delete(out)
		delete(err_out)
	}

	// Direct emitter baseline.
	direct_bin := fmt.aprintf("%s/main_direct", dir)
	defer delete(direct_bin)
	build_exit, build_out, build_err, build_ok := run_command([]string{odinc, "build", src_path, "-o", direct_bin, "-no-cache"})
	if !build_ok || build_exit != 0 {
		testing.expectf(t, false, "%s: odinc build failed (%d): %s", c.name, build_exit, build_err)
		delete(build_out)
		delete(build_err)
		return
	}
	delete(build_out)
	delete(build_err)
	direct_exit, direct_out, direct_err, direct_ok := run_command([]string{direct_bin})
	delete(direct_out)
	delete(direct_err)
	if !direct_ok {
		testing.expectf(t, false, "%s: cannot run direct binary", c.name)
		return
	}
	testing.expectf(t, direct_exit & 0xff == c.exit & 0xff, "%s: direct emitter exit %d, want %d", c.name, direct_exit, c.exit)

	for opt_flag in ([]string{"-O0", "-O2"}) {
		bin := fmt.aprintf("%s/main_llvm_%s", dir, opt_flag[1:])
		defer delete(bin)
		ex, out, err_out, ok := run_command([]string{clang, "-Wno-override-module", "-x", "ir", ll_path, opt_flag, "-o", bin})
		if !ok || ex != 0 {
			testing.expectf(t, false, "%s (%s): clang failed (%d): %s", c.name, opt_flag, ex, err_out)
			delete(out)
			delete(err_out)
			continue
		}
		delete(out)
		delete(err_out)
		run_exit, run_out, run_err, run_ok := run_command([]string{bin})
		delete(run_out)
		delete(run_err)
		if !run_ok {
			testing.expectf(t, false, "%s (%s): cannot run LLVM binary", c.name, opt_flag)
			continue
		}
		testing.expectf(t, run_exit == direct_exit, "%s (%s): llvm exit %d != direct exit %d", c.name, opt_flag, run_exit, direct_exit)
	}
}

@(test)
test_emit_llvm_scalar_corpus :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	clang := find_in_path("clang", context.allocator)
	if clang == "" {
		return
	}
	defer delete(clang)
	opt := find_in_path("opt", context.allocator)
	defer delete(opt)

	tmp_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(tmp_root)

	for c in LLVM_CASES {
		run_llvm_case(t, odinc, clang, opt, tmp_root, c)
	}
}

// Golden dump of the LLVM mapping for a small program with a call: pins the
// ABI signature (context word first), entry allocas, inline constants, branch
// blocks and the C main wrapper.
@(test)
test_emit_llvm_golden :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, checked_ok := check_text(&file, `package main
add :: #force_no_inline proc(a, b: int) -> int {
	return a + b
}
main :: proc() -> int {
	x := 40
	y := 2
	if x > 3 {
		return add(x, y)
	}
	return 0
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, checked_ok)
	if !checked_ok {
		return
	}
	m: ir.Lower_Module
	ir.lower_module_init(&m, &program)
	defer ir.lower_module_destroy(&m)
	text, emitted, reason := emit_program(&m)
	testing.expectf(t, emitted, "emit failed: %s", reason)
	if !emitted {
		delete(reason)
		return
	}
	defer delete(text)
	want := `; ModuleID = 'odinc'
source_filename = "odinc"
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-pc-linux-gnu"

define i64 @"odinc.add"(ptr %ctx, i64 %a0, i64 %a1) {
b0:
  %v0 = alloca i64, align 8
  %v1 = alloca i64, align 8
  %v2 = alloca [8 x i8], align 8
  store i64 %a0, ptr %v0, align 8
  store i64 %a1, ptr %v1, align 8
  %v6 = getelementptr i8, ptr %v2, i64 0
  store ptr %ctx, ptr %v6, align 8
  %v7 = load i64, ptr %v0, align 8
  %v8 = load i64, ptr %v1, align 8
  %v9 = add i64 %v7, %v8
  ret i64 %v9
}

define i64 @"odinc.main"(ptr %ctx) {
b0:
  %v0 = alloca [8 x i8], align 8
  %v1 = alloca i64, align 8
  %v2 = alloca i64, align 8
  %v3 = getelementptr i8, ptr %v0, i64 0
  store ptr null, ptr %v3, align 8
  store i64 40, ptr %v1, align 8
  store i64 2, ptr %v2, align 8
  %v7 = load i64, ptr %v1, align 8
  %v9 = icmp sgt i64 %v7, 3
  br i1 %v9, label %b1, label %b2
b1:
  %v10 = load i64, ptr %v1, align 8
  %v11 = load i64, ptr %v2, align 8
  %v12 = getelementptr i8, ptr %v0, i64 0
  %v13 = load i64, ptr %v12, align 8
  %v15 = call i64 @"odinc.add"(ptr %ctx, i64 %v10, i64 %v11)
  ret i64 %v15
b2:
  br label %b3
b3:
  ret i64 0
}

define i32 @main() {
b0:
  %r = call i64 @"odinc.main"(ptr null)
  %x = trunc i64 %r to i32
  ret i32 %x
}

`
	testing.expect_value(t, text, want)
}

// The bounds-check helper must match the direct emitter observably: the same
// stderr text and exit status 1. Built and run with clang when available.
@(test)
test_emit_trap_helper :: proc(t: ^testing.T) {
	clang := find_in_path("clang", context.allocator)
	if clang == "" {
		return
	}
	defer delete(clang)
	tmp_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		return
	}
	defer delete(tmp_root)
	dir := fmt.aprintf("%s/llvm_trap", tmp_root)
	defer delete(dir)
	_ = os.remove_all(dir)
	if err := os.make_directory_all(dir); err != nil {
		return
	}
	defer {
		_ = os.remove_all(dir)
	}

	e: Emitter
	emit_trap_helper(&e)
	helper := strings.to_string(e.out)
	defer delete(helper)
	main_text := "define i32 @main() {\nb0:\n  call void @odinc.trap.bounds()\n  ret i32 0\n}\n"
	text := fmt.aprintf("%s%s\n%s", MODULE_HEADER, helper, main_text)
	defer delete(text)
	ll_path := fmt.aprintf("%s/trap.ll", dir)
	defer delete(ll_path)
	bin := fmt.aprintf("%s/trap", dir)
	defer delete(bin)
	if err := os.write_entire_file(ll_path, transmute([]u8)text); err != nil {
		return
	}
	ex, out, err_out, ok := run_command([]string{clang, "-Wno-override-module", "-x", "ir", ll_path, "-O2", "-o", bin})
	defer {
		delete(out)
		delete(err_out)
	}
	if !ok || ex != 0 {
		testing.expectf(t, false, "clang failed on the trap helper: %s\n--- module ---\n%s", err_out, text)
		return
	}
	run_exit, run_out, run_err, run_ok := run_command([]string{bin})
	defer {
		delete(run_out)
		delete(run_err)
	}
	if !run_ok {
		testing.expect(t, false, "cannot run the trap binary")
		return
	}
	testing.expect_value(t, run_exit, 1)
	testing.expectf(t, string(run_err) == TRAP_MESSAGE, "trap stderr %q, want %q", string(run_err), TRAP_MESSAGE)
}
