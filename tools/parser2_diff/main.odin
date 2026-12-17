// Differential parser driver for the experimental parser2 port.
//
// Usage: parser2_diff <parser2|production> <file.odin>...
//
// For every file this lexes the file once with the production lexer, runs the
// requested parser over the token stream, and prints one tab-separated record:
//
//   lex_ok  ok  first_diag  path
//
// where ok fields are 1/0 and first_diag is "-" when there is none. The shell
// driver (tools/parser2_diff.sh) adds the official compiler oracle and
// computes agreement. Running one parser per process keeps a crash in either
// parser attributable to a single file (the production parser currently
// aborts on a few large inputs).
package main

import "core:fmt"
import "core:os"

import "../../src/ast"
import "../../src/diag"
import "../../src/lexer"
import "../../src/lexer2"
import "../../src/parser"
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

	lex_diags: diag.List
	defer diag.destroy(&lex_diags)
	tokens := lexer.lex_all(&file, &lex_diags)
	defer delete(tokens)
	lex_ok := len(lex_diags.items) == 0

	ok := false
	msg := "-"
	diags: diag.List
	defer diag.destroy(&diags)
	switch mode {
	case "ast":
		f, prod_ok := parser.parse(&file, tokens, &diags)
		ok = prod_ok
		msg = first_diag(&file, &diags)
		if f != nil {
			fmt.print(parser2.dump_ast_file(f))
			ast.destroy_file(f)
		}
	case "lower":
		l2tokens := lexer2.lex_all(&file, &diags)
		defer delete(l2tokens)
		f2, p2_ok := parser2.parse_official(&file, l2tokens, &diags)
		ok = p2_ok
		msg = first_diag(&file, &diags)
		if p2_ok && f2.is_ignored {
			// The file is excluded for this target; the real pipeline never
			// parses it, so there is nothing to compare.
			parser2.destroy_file(&f2)
			os.exit(3)
		}
		if p2_ok {
			defined := make(map[string]bool)
			depth := 0
			for t, ti in tokens {
				if t.kind == .LBrace { depth += 1 }
				if t.kind == .RBrace { depth -= 1 }
				if depth == 0 && t.kind == .Ident && ti + 1 < len(tokens) && tokens[ti + 1].kind == .Colon_Colon {
					defined[file.text[t.pos:t.end]] = true
				}
			}
			lf, lower_ok := parser2.lower_file(&f2, &file, &diags, tokens, defined)
			ok = lower_ok
			msg = first_diag(&file, &diags)
			if lf != nil {
				fmt.print(parser2.dump_ast_file(lf))
			}
		}
		parser2.destroy_file(&f2)
	case "parser2":
		l2tokens := lexer2.lex_all(&file, &diags)
		defer delete(l2tokens)
		f, p2_ok := parser2.parse_official(&file, l2tokens, &diags)
		ok = p2_ok
		msg = first_diag(&file, &diags)
		parser2.destroy_file(&f)
	case "parser2-adapter":
		// Reference/fallback: the retired adapter over the production lexer.
		f, p2_ok := parser2.parse_official_adapted(&file, tokens, &diags)
		ok = p2_ok
		msg = first_diag(&file, &diags)
		parser2.destroy_file(&f)
	case "production":
		f, prod_ok := parser.parse(&file, tokens, &diags)
		ok = prod_ok
		msg = first_diag(&file, &diags)
		if f != nil {
			ast.destroy_file(f)
		}
	}

	fmt.printf("%d\t%d\t%s\t%s\n", b2i(lex_ok), b2i(ok), msg, path)
	if (mode == "ast" || mode == "lower") && !ok {
		os.exit(1)
	}
}

main :: proc() {
	args := os.args
	if len(args) < 3 {
		fmt.eprintln("usage: parser2_diff <parser2|production> <file.odin>...")
		os.exit(2)
	}
	mode := args[1]
	if mode != "parser2" && mode != "parser2-adapter" && mode != "production" && mode != "lower" && mode != "ast" {
		fmt.eprintfln("parser2_diff: unknown mode '%s'", mode)
		os.exit(2)
	}
	for path in args[2:] {
		run_file(mode, path)
	}
}
