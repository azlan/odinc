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
import "../source"
import our_parser "../parser"

// The worktree's own end-to-end source file, loaded at compile time so the
// test does not depend on the working directory.
BST_SOURCE :: #load("../../tests/src/bst.odin")

@(private)
parse_text :: proc(file: ^source.File, text: string, diags: ^diag.List) -> (File, bool) {
	source.file_init(file, "test.odin", text)
	tokens := lexer.lex_all(file, diags)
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
	}

	for sample, i in samples {
		file: source.File
		diags: diag.List
		f, official_ok := parse_text(&file, sample, &diags)
		current_ok := current_parser_accepts(&file, sample)
		testing.expectf(t, official_ok == current_ok,
			"sample %d: acceptance mismatch (port=%v, current parser=%v)", i, official_ok, current_ok)
		testing.expect(t, current_ok)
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

// Our own sources are a good stress corpus: they use the same subset of Odin
// that the compiler itself has to support. (At the time of writing the port
// also fully parses src/types/types.odin and src/parser/parser.odin; the
// smaller, more stable files are pinned here so ordinary edits elsewhere do
// not make this experimental test flaky.)
AST_SOURCE   :: #load("../ast/ast.odin")
LEXER_SOURCE :: #load("../lexer/lexer.odin")

@(test)
test_parses_own_sources :: proc(t: ^testing.T) {
	files := []struct {
		name: string,
		text: string,
	}{
		{"src/ast/ast.odin", string(AST_SOURCE)},
		{"src/lexer/lexer.odin", string(LEXER_SOURCE)},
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
