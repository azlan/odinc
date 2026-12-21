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

Pair :: struct($T: typeid) {
	a: T,
	b: T,
}

Shape :: union { int, f32 }

Color :: enum u8 { Red, Green = 3, Blue }

Box :: struct($T: typeid) {
	v: T,
}

Maybe :: union($T: typeid) { T, int }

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
	p := Pair(int){a = 1, b = 2}
	_ = p
	xs := []int{1, 2, 3}
	s: Shape = int(7)
	b: Box(int) = {9}
	m: Maybe(f32) = f32(1.5)
	_ = s
	_ = b
	_ = m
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

	// The dirty-only delta save mirrors the payload layout by hand: its
	// procedure ranges must cover the same records the full export wrote, and
	// a delta export that copies every record must reproduce the full export
	// byte for byte. A one-byte drift in the mirror silently loses the delta
	// (or copies a wrong record), so both are asserted, not inferred.
	if len(a) == len(b) {
		ranges, ranges_ok := session_prev_proc_ranges(a)
		defer delete(ranges)
		testing.expect(t, ranges_ok, "session_prev_proc_ranges rejected an export it wrote")
		testing.expect_value(t, len(ranges), len(s2.program.procs))
		if ranges_ok && len(ranges) == len(s2.program.procs) {
			bad := 0
			for rg in ranges {
				rr := persist.reader_make(a[rg[0]:rg[1]])
				rl := int(persist.get_u32(&rr))
				if rg[1] - rg[0] != rl + 4 {
					bad += 1
				}
			}
			testing.expect_value(t, bad, 0)
			w3 := persist.writer_make()
			defer persist.writer_destroy(&w3)
			unchanged := make([]bool, len(s2.program.procs))
			defer delete(unchanged)
			testing.expect(t, session_export_delta(&s2, &w3, nil, a, ranges, unchanged), "delta export refused")
			c := persist.writer_bytes(&w3)
			same := len(c) == len(b)
			if same {
				for i in 0 ..< len(b) {
					if c[i] != b[i] {
						same = false
						break
					}
				}
			}
			testing.expect(t, same, "delta export differs from the full export")
		}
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

// The dirty-only delta save reuses unchanged procedure records from the
// previous payload. session_prev_proc_ranges locates them by mirroring the
// export layout exactly; a desynchronized walk would either refuse (safe) or
// copy the wrong bytes. Copying every record with no changed flags must
// reproduce the full export byte for byte.
@(test)
test_session_delta_export_matches_full :: proc(t: ^testing.T) {
	diags: diag.List
	defer diag.destroy(&diags)
	file: source.File
	defer source.file_destroy(&file)
	s: Session
	if !check_text_session(&file, SESSION_ROUNDTRIP_SRC, &diags, &s) {
		testing.fail_now(t, "check failed")
	}
	w1 := persist.writer_make()
	defer persist.writer_destroy(&w1)
	testing.expect(t, session_export(&s, &w1), "session_export refused")
	payload := persist.writer_bytes(&w1)

	ranges, ranges_ok := session_prev_proc_ranges(payload)
	defer delete(ranges)
	testing.expect(t, ranges_ok, "session_prev_proc_ranges failed to walk a freshly exported payload")
	testing.expect_value(t, len(ranges), len(s.program.procs))

	// Every record unchanged: the delta export is the full export.
	changed_all_false := make([]bool, len(s.program.procs))
	defer delete(changed_all_false)
	w2 := persist.writer_make()
	defer persist.writer_destroy(&w2)
	tt2: []u8
	defer delete(tt2)
	testing.expect(t, session_export_delta(&s, &w2, &tt2, payload, ranges, changed_all_false), "delta export refused")
	delta := persist.writer_bytes(&w2)
	testing.expect_value(t, len(delta), len(payload))
	if len(delta) == len(payload) {
		eq := true
		for i in 0 ..< len(payload) {
			if delta[i] != payload[i] {
				eq = false
				break
			}
		}
		testing.expect(t, eq, "delta export with no changes differs from the full export")
	}

	// Marking one record changed re-serializes exactly that record: the
	// located range is the record's own bytes, so the copy is exact.
	changed_one := make([]bool, len(s.program.procs))
	defer delete(changed_one)
	changed_one[1] = true
	w3 := persist.writer_make()
	defer persist.writer_destroy(&w3)
	tt3: []u8
	defer delete(tt3)
	testing.expect(t, session_export_delta(&s, &w3, &tt3, payload, ranges, changed_one), "delta export refused (one changed)")
	delta_one := persist.writer_bytes(&w3)
	testing.expect_value(t, len(delta_one), len(payload))
	if len(delta_one) == len(payload) {
		diff := 0
		for i in 0 ..< len(payload) {
			if delta_one[i] != payload[i] {
				diff += 1
			}
		}
		// Re-serializing record 1 writes the same bytes (same session state),
		// so even that record is identical: the point is that the range
		// boundary did not shift the rest of the payload.
		testing.expect_value(t, diff, 0)
	}
}
