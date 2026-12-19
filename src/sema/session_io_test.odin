package sema

import "core:testing"
import "../ast"
import "../diag"
import "../lexer2"
import "../parser2"
import "../persist"
import "../source"

// parse_text_ast parses and lowers `text` into a flattened ast.File. The
// caller owns the file and the source it was parsed from.
@(private)
parse_text_ast :: proc(file: ^source.File, text: string, diags: ^diag.List) -> ^ast.File {
	source.file_init(file, "test.odin", text)
	tokens := lexer2.lex_all(file, diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return nil
	}
	p2file := new(parser2.File)
	p2ok: bool
	p2file^, p2ok = parser2.parse_official(file, tokens, diags, false)
	if !p2ok {
		parser2.destroy_file(p2file)
		free(p2file)
		return nil
	}
	f, lowered := parser2.lower_file(p2file, file, diags, nil, 0, nil, nil, nil)
	parser2.destroy_file(p2file)
	free(p2file)
	if !lowered || f == nil {
		return nil
	}
	return f
}

// check_text_session checks `text` and keeps the checker session (the
// returned program shares its storage with the session: only the session
// owns it).
@(private)
check_text_session :: proc(file: ^source.File, text: string, diags: ^diag.List, session: ^Session) -> bool {
	f := parse_text_ast(file, text, diags)
	if f == nil {
		return false
	}
	_, ok := check_with_session(f, diags, false, false, session)
	return ok
}

SESSION_ROUNDTRIP_SRC :: `package main

LIMIT :: 4

Node :: struct {
	value: int,
	next:  ^Node,
}

Shape :: union { int, f32 }

Color :: enum u8 { Red, Green = 3, Blue }

KEYS: [LIMIT]string

double :: proc(x: int) -> int {
	return x * 2
}

sum :: proc(xs: []int) -> int {
	total := 0
	for x in xs {
		total += x
	}
	return total
}

main :: proc() -> int {
	n := Node{value = LIMIT, next = nil}
	xs := []int{1, 2, 3}
	s: Shape = int(7)
	_ = s
	_ = Color.Green
	_ = KEYS[0]
	return 0
}
`

@(test)
test_session_roundtrip :: proc(t: ^testing.T) {
	diags: diag.List
	defer diag.destroy(&diags)
	file1: source.File
	defer source.file_destroy(&file1)
	s1: Session
	if !check_text_session(&file1, SESSION_ROUNDTRIP_SRC, &diags, &s1) {
		testing.fail_now(t, "baseline check failed")
	}
	testing.expect_value(t, len(diags.items), 0)
	if len(s1.program.procs) == 0 {
		testing.fail_now(t, "baseline has no procedures")
	}

	w1 := persist.writer_make()
	defer persist.writer_destroy(&w1)
	testing.expect(t, session_export(&s1, &w1), "session_export refused the baseline")

	// A fresh parse of the same text, with different AST pointers.
	diags2: diag.List
	defer diag.destroy(&diags2)
	file2: source.File
	defer source.file_destroy(&file2)
	f2 := parse_text_ast(&file2, SESSION_ROUNDTRIP_SRC, &diags2)
	if f2 == nil {
		testing.fail_now(t, "second parse failed")
	}
	defer ast.destroy_file(f2)
	s2: Session
	r := persist.reader_make(persist.writer_bytes(&w1))
	testing.expect(t, session_import(&s2, &r, Session_Import_Env{file = f2, diags = &diags2}), "session_import failed")

	// Re-exporting the imported session must reproduce the same bytes: every
	// serialized field, every map entry and every AST identity round trips.
	w2 := persist.writer_make()
	defer persist.writer_destroy(&w2)
	testing.expect(t, session_export(&s2, &w2), "session_export refused the imported session")
	a := persist.writer_bytes(&w1)
	b := persist.writer_bytes(&w2)
	testing.expect_value(t, len(b), len(a))
	if len(a) == len(b) {
		eq := true
		for i in 0 ..< len(a) {
			if a[i] != b[i] {
				eq = false
				break
			}
		}
		testing.expect(t, eq, "re-exported session differs")
	}

	// The imported session is usable: re-checking a procedure against it must
	// succeed and produce the same statement shape as the baseline.
	pi := s2.proc_index_of_apd[0]
	testing.expect(t, pi >= 0)
	if pi >= 0 {
		before := len(s1.program.procs[pi].stmts)
		ok := recheck_session_procs(&s2, []int{0}, &diags2)
		testing.expect(t, ok, "recheck against the imported session failed")
		testing.expect_value(t, len(s2.program.procs[pi].stmts), before)
	}
}
