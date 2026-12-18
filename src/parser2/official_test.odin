// EXPERIMENTAL: tests for the official-parser port.
//
// These tests check two things:
//   1. the port accepts real files that our production parser accepts,
//   2. acceptance agrees between the port and the production parser on a
//      small corpus (the port is only useful if it is at least as strict and
//      as permissive on valid code).
package parser2

import "core:testing"

import "../ast"
import "../diag"
import "../lexer"
import "../lexer2"
import "../source"
import our_parser "../parser"

// The worktree's own end-to-end source file, loaded at compile time so the
// test does not depend on the working directory.
BST_SOURCE :: #load("../../tests/src/bst.odin")

@(private)
parse_text :: proc(file: ^source.File, text: string, diags: ^diag.List) -> (File, bool) {
	source.file_init(file, "test.odin", text)
	tokens := lexer2.lex_all(file, diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return File{}, false
	}
	return parse_official(file, tokens, diags)
}

@(private)
current_parser_accepts :: proc(file: ^source.File, text: string) -> bool {
	diags: diag.List
	defer diag.destroy(&diags)
	source.file_init(file, "test.odin", text)
	tokens := lexer.lex_all(file, &diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return false
	}
	f, ok := our_parser.parse(file, tokens, &diags)
	if f != nil {
		ast.destroy_file(f)
	}
	return ok
}

@(test)
test_parse_bst_file :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f, ok := parse_text(&file, string(BST_SOURCE), &diags)
	defer destroy_file(&f)

	if !testing.expect(t, ok) {
		for item in diags.items {
			testing.expectf(t, false, "diagnostic: %s", item.message)
		}
		return
	}
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, f.package_name, "main")
	testing.expect_value(t, f.error_count, 0)
	// 2 imports + 2 structs + 11 procedures.
	testing.expect_value(t, len(f.decls), 15)

	imports := 0
	structs := 0
	procs := 0
	for d in f.decls {
		#partial switch d.kind {
		case .Import_Decl: imports += 1
		case .Value_Decl:
			if len(d.list2) > 0 && d.list2[0] != nil && d.list2[0].kind == .Struct_Type {
				structs += 1
			} else if len(d.list2) > 0 && d.list2[0] != nil && d.list2[0].kind == .Proc_Lit {
				procs += 1
			}
		case:
		}
	}
	testing.expect_value(t, imports, 2)
	testing.expect_value(t, structs, 2)
	testing.expect_value(t, procs, 11)
}

@(test)
test_adapter_fallback_parses :: proc(t: ^testing.T) {
	// The retired adapter path stays available (-parser2-lexer:legacy); keep it
	// honest against the same file as the lexer2 path.
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	source.file_init(&file, "test.odin", string(BST_SOURCE))
	tokens := lexer.lex_all(&file, &diags)
	defer delete(tokens)
	testing.expect_value(t, len(diags.items), 0)

	f, ok := parse_official_adapted(&file, tokens, &diags)
	defer destroy_file(&f)
	testing.expect(t, ok)
	testing.expect_value(t, f.package_name, "main")
	testing.expect_value(t, len(f.decls), 15)
}

@(test)
test_acceptance_matches_current_parser :: proc(t: ^testing.T) {
	samples := []string{
		string(BST_SOURCE),
		`package sample

import "core:fmt"

Color :: enum { Red, Green = 5 }

Vec :: struct {
	x, y: int,
}

main :: proc() {
	x := 1 + 2 * 3
	if x > 2 {
		fmt.println("big")
	} else {
		x -= 1
	}
	for i in 0..<10 {
		if i == 3 {
			break
		}
	}
	switch x {
	case 1:
		return
	case:
		x = 2
	}
	defer fmt.println("done")
}
`,
		`package sample

add :: proc(a, b: int) -> (sum: int) {
	sum = a + b
	return
}
`,
		// S2: matrix and bit_field types, matrix directives.
		`package sample

Mat    :: matrix[2, 3]f32
RowMat :: #row_major matrix[4, 4]f64
ColMat :: #column_major matrix[4, 4]f64

Flags :: bit_field u8 {
	eligible: bool | 1,
	kind:     u8   | 3,
	tagged:   u8   | 4 ` + "`json:\"tagged\"`" + `,
}
`,
		// S2: #simd / #soa / #sparse directives and bit_set ranges.
		`package sample

Vec4  :: #simd[4]f32
Soa   :: #soa[4]int
SoaP  :: #soa ^int
Bits  :: bit_set[0..<8; u8]
Enums :: #sparse [Enum]int
Enum  :: enum { A, B, C }
`,
		// S2: proc types/literals/groups, tags, conventions, where clauses.
		`package sample

Op    :: proc "contextless" (x: int) -> (y: int)
Group :: proc { one, two }
one   :: proc(x: int) {}
two   :: proc(x: f64) {}

poly :: proc($T: typeid) -> T where T == int {
	return 0
}

tagged :: proc() #no_bounds_check {
}

lit :: proc(x: int) -> int {
	f := proc(y: int) -> int { return y }
	return #force_inline f(x)
}
`,
		// S2: selectors, implicit selectors, type assertions, matrix index.
		`package sample

S :: struct { x: int }

f :: proc(p: ^S, v: any, m: matrix[2, 2]f32) {
	_ = p.x
	_ = v.(int)
	_ = v.?(int)
	_ = .x
	_ = m[0, 1]
	_ = p->x
}
`,
		// S2: field prefixes.
		`package sample

Inner :: struct { y: int }

Outer :: struct {
	using inner: Inner,
	#subtype     a: int,
	#soa_split   b: [4]int,
}

Alias :: proc(#no_alias ptr: ^int, args: ..any) {}
`,
		// S2/S3: inlining directives, proc tags, labels and explicit semicolons.
		`package sample

g :: proc() -> int { return 1 }

f :: proc(a: []int) {
	#no_bounds_check {
		_ = a[0]
	}
	#force_inline g()
	x := #force_inline g()
	_ = x

	for i := 0; ; i += 1 {
		if i > 3 { break }
	}
	loop: for j in 0..<3 {
		continue loop
	}
	out: {
		break out
	}
	a1 := 1; a2 := 2; _ = a1 + a2
	defer g()
}
`,
		// S2: asm group and asm template.
		`package sample

f :: proc(x: u64) -> u64 {
	y: u64
	asm {
		y,
	}
	asm(x: u64) -> (r: u64) [#volatile] {
		nop
	}
	return y
}
`,
		// S4: switch/for flags, labels, do-bodies.
		`package sample

f :: proc(x: int) -> int {
	switch x {
	case 1:
		return 1
	case:
		return 0
	}
}

g :: proc(x: int) -> int {
	#partial switch x {
	case 1:
		return 1
	}
	return 0
}

h :: proc(arr: []int) {
	#reverse for v in arr {
		_ = v
	}
	for i := 0; i < 3; i += 1 do arr[i] = i
	if len(arr) > 0 do arr[0] = 1
	for do if len(arr) > 2 do break
	else do break
}
`,
		// S2: struct tags (including a multi-line raw string tag).
		`package sample

S :: struct {
	x: int ` + "`args:\"pos=1\" usage:\"\n\tmulti-line documentation\n\"`" + `,
	y: int,
}
`,
	}

	for sample, i in samples {
		file: source.File
		diags: diag.List
		f, official_ok := parse_text(&file, sample, &diags)
		current_ok := current_parser_accepts(&file, sample)
		testing.expectf(t, official_ok == current_ok,
			"sample %d: acceptance mismatch (port=%v, current parser=%v)", i, official_ok, current_ok)
		if !official_ok {
			for item in diags.items {
				testing.expectf(t, false, "sample %d: port diagnostic: %s", i, item.message)
			}
		}
		testing.expect(t, current_ok)
		destroy_file(&f)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

@(test)
test_file_tags :: proc(t: ^testing.T) {
	cases := []struct {
		text:    string,
		ok:      bool,
		ignored: bool,
	}{
		{"#+build linux\npackage main\n\nmain :: proc() {}\n", true, false},
		{"#+build linux amd64\npackage main\n\nmain :: proc() {}\n", true, false},
		{"#+build linux, windows amd64, darwin\npackage main\n", true, false},
		{"#+build !windows\npackage main\n", true, false},
		{"#+build windows\npackage main\n", true, true},
		{"#+ignore\npackage main\n", true, true},
		{"#+test\npackage main\n", true, true},
		{"#+private file\n#+feature dynamic-literals\n#+vet !unused\n#+analysis escape\n#+lazy\npackage main\n", true, false},
		{"#+buildlinux\npackage main\n", false, false},
		{"#+unknown thing\npackage main\n", false, false},
		{"#+vet bogus-flag\npackage main\n", false, false},
		{"#+analysis bogus\npackage main\n", false, false},
		{"#+feature bogus\npackage main\n", false, false},
		{"#+build windows linux\npackage main\n", false, true},
		{"#+build !\npackage main\n", false, false},
		{"#+build foobar\npackage main\n", false, false},
	}
	for c, i in cases {
		file: source.File
		diags: diag.List
		f, ok := parse_text(&file, c.text, &diags)
		testing.expectf(t, ok == c.ok, "case %d: ok=%v expected %v (%d diagnostics)", i, ok, c.ok, len(diags.items))
		testing.expectf(t, f.is_ignored == c.ignored, "case %d: ignored=%v expected %v", i, f.is_ignored, c.ignored)
		destroy_file(&f)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

@(test)
test_rejects_malformed_files :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	f, ok := parse_text(&file, "package main\n\nmain :: proc() {\n\tx :=\n}\n", &diags)
	defer destroy_file(&f)
	testing.expect(t, !ok)
	testing.expect(t, f.error_count > 0)
	testing.expect(t, len(diags.items) > 0)
	testing.expect(t, !current_parser_accepts(&file, "package main\n\nmain :: proc() {\n\tx :=\n}\n"))
}

@(test)
test_rejects_like_current_parser :: proc(t: ^testing.T) {
	cases := []struct {
		name: string,
		text: string,
	}{
		{"define", "package main\n\n#define X 1\n"},
		{"define_call_like", "package main\n\n#define F(x) x\n"},
		{"define_no_value", "package main\n\n#define\n"},
		{"include", "package main\n\n#include \"foo\"\n"},
		{"do_body_on_next_line", "package main\n\nmain :: proc() {\n\tif true do\n\t\tx := 1\n}\n"},
		{"do_block_body", "package main\n\nmain :: proc() {\n\tif true do { }\n}\n"},
		{"do_empty_body", "package main\n\nmain :: proc() {\n\tif true do ;\n}\n"},
		{"using_import", "package main\n\nmain :: proc() {\n\tusing import \"core:fmt\"\n}\n"},
		{"partial_on_non_switch", "package main\n\nmain :: proc() {\n\t#partial for {\n\t}\n}\n"},
		{"reverse_on_non_range", "package main\n\nmain :: proc() {\n\t#reverse for x := 0; x < 2; x += 1 {\n\t}\n}\n"},
	}
	for c in cases {
		file: source.File
		defer source.file_destroy(&file)
		diags: diag.List
		defer diag.destroy(&diags)
		f, official_ok := parse_text(&file, c.text, &diags)
		testing.expectf(t, !official_ok, "%s: expected the port to reject", c.name)
		destroy_file(&f)
	}
}

// Our own sources are a good stress corpus: they use the same subset of Odin
// that the compiler itself has to support. (At the time of writing the port
// also fully parses src/types/types.odin and src/parser/parser.odin; the
// smaller, more stable files are pinned here so ordinary edits elsewhere do
// not make this experimental test flaky.)
AST_SOURCE    :: #load("../ast/ast.odin")
LEXER_SOURCE  :: #load("../lexer/lexer.odin")
DIAG_SOURCE   :: #load("../diag/diag.odin")
SOURCE_SOURCE :: #load("../source/source.odin")

@(test)
test_parses_own_sources :: proc(t: ^testing.T) {
	files := []struct {
		name: string,
		text: string,
	}{
		{"src/ast/ast.odin", string(AST_SOURCE)},
		{"src/lexer/lexer.odin", string(LEXER_SOURCE)},
		{"src/diag/diag.odin", string(DIAG_SOURCE)},
		{"src/source/source.odin", string(SOURCE_SOURCE)},
	}
	for entry in files {
		file: source.File
		diags: diag.List
		f, ok := parse_text(&file, entry.text, &diags)
		testing.expectf(t, ok, "%s: expected the port to accept the file (%d diagnostics)", entry.name, len(diags.items))
		testing.expect_value(t, f.error_count, 0)
		testing.expect(t, len(f.decls) > 0)
		destroy_file(&f)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}
