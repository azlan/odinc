// Differential parser driver: parser2 against the official compiler oracle.
//
// Usage: parser2_diff <parser2|lower> <file.odin>...
//
// For every file this lexes with lexer2, runs parser2 (optionally lowering to
// ast.File) and prints one tab-separated record:
//
//   lex_ok  ok  first_diag  path
//
// where ok fields are 1/0 and first_diag is "-" when there is none. The shell
// driver (tools/parser2_diff.sh) runs the official compiler as the oracle and
// computes agreement. Running one file per process keeps a crash attributable
// to a single file.
package main

import "core:fmt"
import "core:os"

import "../../src/ast"
import "../../src/diag"
import "../../src/lexer2"
import "../../src/packages"
import "../../src/parser2"
import "../../src/source"

// Diagnostics are printed as one TSV field; keep them bounded.
MAX_DIAG_LEN :: 200

// sanitize flattens a diagnostic into a single printable line.
sanitize :: proc(s: string) -> string {
	n := min(len(s), MAX_DIAG_LEN)
	b := make([]u8, n)
	for i in 0 ..< n {
		c := s[i]
		switch c {
		case '\t', '\n', '\r':
			b[i] = ' '
		case:
			b[i] = c
		}
	}
	return string(b)
}

b2i :: proc(b: bool) -> int {
	return b ? 1 : 0
}

// first_diag renders the first diagnostic as "line:col message".
first_diag :: proc(file: ^source.File, diags: ^diag.List) -> string {
	if len(diags.items) == 0 {
		return "-"
	}
	item := diags.items[0]
	line, col := item.line, item.col
	if line == 0 {
		line, col = source.location(file, item.pos)
	}
	msg := fmt.aprintf("%d:%d %s", line, col, item.message)
	defer delete(msg)
	return sanitize(msg)
}

run_file :: proc(mode: string, path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {
		fmt.printf("0\t0\tread error\t%s\n", path)
		return
	}
	defer delete(data)

	file: source.File
	source.file_init(&file, path, string(data))
	defer source.file_destroy(&file)

	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lexer2.lex_all(&file, &diags)
	defer delete(tokens)
	lex_ok := len(diags.items) == 0

	ok := false
	msg := "-"
	if lex_ok {
		f2, p2_ok := parser2.parse_official(&file, tokens, &diags, false)
		ok = p2_ok
		msg = first_diag(&file, &diags)
		if p2_ok && f2.is_ignored {
			// The file is excluded for this target; the real pipeline never
			// parses it, so there is nothing to compare.
			parser2.destroy_file(&f2)
			os.exit(3)
		}
		if p2_ok && mode == "lower" {
			// Top-level names, as the driver's lowering environment sees them.
			defined := make(map[string]bool)
			type_names := make(map[string]bool)
			value_names := make(map[string]bool)
			names := make([dynamic]string)
			tnames := make([dynamic]string)
			vnames := make([dynamic]string)
			imports := make([dynamic]packages.Scanned_Import)
			packages.scan_source_meta(file.text, &names, &tnames, &vnames, &imports)
			for n in names { defined[n] = true }
			for n in tnames { type_names[n] = true }
			for n in vnames { value_names[n] = true }
			delete(names)
			delete(tnames)
			delete(vnames)
			delete(imports)

			lf, lower_ok := parser2.lower_file(&f2, &file, &diags, defined, 0, type_names, value_names, nil)
			ok = lower_ok
			msg = first_diag(&file, &diags)
			if lf != nil {
				fmt.print(parser2.dump_ast_file(lf))
				ast.destroy_file(lf)
			}
		}
		parser2.destroy_file(&f2)
	}

	fmt.printf("%d\t%d\t%s\t%s\n", b2i(lex_ok), b2i(ok), msg, path)
	if mode == "lower" && !ok {
		os.exit(1)
	}
}

main :: proc() {
	args := os.args
	if len(args) < 3 {
		fmt.eprintln("usage: parser2_diff <parser2|lower> <file.odin>...")
		os.exit(2)
	}
	mode := args[1]
	if mode != "parser2" && mode != "lower" {
		fmt.eprintfln("parser2_diff: unknown mode '%s'", mode)
		os.exit(2)
	}
	for path in args[2:] {
		run_file(mode, path)
	}
}
