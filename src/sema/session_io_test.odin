package sema

import "core:os"
import "core:testing"
import "../ast"
import "../checked"
import "../diag"
import "../lexer2"
import "../parser2"
import "../persist"
import "../source"
import "../types"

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

SESSION_ROUNDTRIP_SRC :: `#+feature dynamic-literals
package main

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

// A map global is built at runtime by the synthesized __odinc_global_init,
// whose aggregate literals the emitter materializes as static .data.
GLOBAL_MAP := map[string]int{"a" = 1}

@(disabled=true)
disabled_helper :: proc() {
}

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
	// A type switch over a union: its case values are union tag literals
	// (is_union_tag), which the emitter must not treat as type ids.
	#partial switch v in s {
	case int:
		_ = v
	}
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

	// The procedure records are exported on parallel workers when the machine
	// allows it. The payload must not depend on the worker count: the same
	// export with one worker and with the maximum must be byte-identical.
	{
		prev, had_prev := os.lookup_env("ODINC_PARALLEL_WORKERS", context.temp_allocator)
		defer if had_prev {
			os.set_env("ODINC_PARALLEL_WORKERS", prev)
		} else {
			os.unset_env("ODINC_PARALLEL_WORKERS")
		}
		w_serial := persist.writer_make()
		defer persist.writer_destroy(&w_serial)
		os.set_env("ODINC_PARALLEL_WORKERS", "1")
		testing.expect(t, session_export(&s1, &w_serial), "serial session_export refused")
		w_parallel := persist.writer_make()
		defer persist.writer_destroy(&w_parallel)
		os.set_env("ODINC_PARALLEL_WORKERS", "7")
		testing.expect(t, session_export(&s1, &w_parallel), "parallel session_export refused")
		serial := persist.writer_bytes(&w_serial)
		par := persist.writer_bytes(&w_parallel)
		testing.expect_value(t, len(par), len(serial))
		if len(serial) == len(par) {
			same := true
			for i in 0 ..< len(serial) {
				if serial[i] != par[i] {
					same = false
					break
				}
			}
			testing.expect(t, same, "parallel session export differs from the serial one")
		}
	}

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

	// The synthesized global-init procedure keeps its flag through the
	// import: the emitter materializes its aggregate literals as static .data
	// instead of stack temps, so a restored session without it emits a
	// different binary than a fresh check.
	global_init_found := false
	for &p2 in s2.program.procs {
		if p2.name == "__odinc_global_init" {
			global_init_found = p2.is_global_init
		}
	}
	testing.expect(t, global_init_found, "the imported session lost is_global_init")
	disabled_found := false
	for &p2 in s2.program.procs {
		if p2.name == "disabled_helper" {
			disabled_found = p2.is_disabled
		}
	}
	testing.expect(t, disabled_found, "the imported session lost is_disabled")
	// Expression flags the emitter reads must survive too: a union tag literal
	// lost its is_union_tag marker (and was then counted as a type-info need,
	// emitting type info a full check does not) before v10.
	testing.expect_value(t, count_union_tag_exprs(s1.program.procs[:]), count_union_tag_exprs(s2.program.procs[:]))
	testing.expect(t, count_union_tag_exprs(s2.program.procs[:]) > 0, "the round-trip source has no union tag literal")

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

// The save-side table reuse writes the previous entry's table bytes instead
// of re-exporting. It may only do that when they are exactly what the current
// table would export: the verifier accepts a real export and rejects every
// export-visible difference. Mutations are applied one at a time to a scratch
// table restored from the export and reverted; the stored bytes stay fixed.
@(test)
test_session_table_export_matches :: proc(t: ^testing.T) {
	diags: diag.List
	defer diag.destroy(&diags)
	file: source.File
	defer source.file_destroy(&file)
	s: Session
	if !check_text_session(&file, SESSION_ROUNDTRIP_SRC, &diags, &s) {
		testing.fail_now(t, "check failed")
	}
	tt, err := types.export_table(&s.program.types, true)
	defer delete(tt)
	testing.expect_value(t, err, types.Export_Error.None)
	testing.expect(t, session_table_export_matches(&s.program.types, tt), "the verifier rejected a fresh export")

	// Truncated, extended and version-mismatched data are refused.
	testing.expect(t, !session_table_export_matches(&s.program.types, tt[:len(tt) - 1]), "accepted a truncated export")
	ext := make([]u8, len(tt) + 1)
	defer delete(ext)
	copy(ext, tt)
	testing.expect(t, !session_table_export_matches(&s.program.types, ext), "accepted an extended export")
	bad := make([]u8, len(tt))
	defer delete(bad)
	copy(bad, tt)
	bad[9] = 3 // format version
	testing.expect(t, !session_table_export_matches(&s.program.types, bad), "accepted a different format version")

	// A scratch table restored from the export matches it (the maps' stale
	// entries, if any, must not fool the count/lookup walk)...
	scratch: types.Table
	types.table_init(&scratch)
	defer types.table_destroy(&scratch)
	testing.expect_value(t, types.import_table(&scratch, tt, true, true), types.Export_Error.None)
	testing.expect(t, session_table_export_matches(&scratch, tt), "a restored table did not match its own export")

	// ...and every export-visible field changed on it must stop matching.
	// Each mutation is reverted; a miss here means the verifier ignores a
	// field the export writes.
	check_mutation :: proc(t: ^testing.T, scratch: ^types.Table, tt: []u8, what: string) {
		testing.expectf(t, !session_table_export_matches(scratch, tt), "verifier accepted a table with a changed %s", what)
	}
	// An info field (instead of the whole info array, one field at a time).
	old_size := scratch.infos[3].size
	scratch.infos[3].size += 1
	check_mutation(t, &scratch, tt, "info size")
	scratch.infos[3].size = old_size
	old_name := scratch.infos[4].name
	scratch.infos[4].name = "renamed"
	check_mutation(t, &scratch, tt, "info name")
	scratch.infos[4].name = old_name
	// Struct data: the bit-field fields are the ones a struct-struct compare
	// misses, so they are checked explicitly.
	if len(scratch.structs) > 0 && len(scratch.structs[0].fields) > 0 {
		old_bw := scratch.structs[0].fields[0].bit_width
		scratch.structs[0].fields[0].bit_width += 1
		check_mutation(t, &scratch, tt, "field bit width")
		scratch.structs[0].fields[0].bit_width = old_bw
	}
	if len(scratch.structs) > 0 {
		old_bf := scratch.structs[0].is_bit_field
		scratch.structs[0].is_bit_field = !old_bf
		check_mutation(t, &scratch, tt, "struct is_bit_field")
		scratch.structs[0].is_bit_field = old_bf
	}
	if len(scratch.unions) > 0 {
		old_ts := scratch.unions[0].tag_size
		scratch.unions[0].tag_size += 1
		check_mutation(t, &scratch, tt, "union tag size")
		scratch.unions[0].tag_size = old_ts
	}
	if len(scratch.proc_types) > 0 {
		old_v := scratch.proc_types[0].is_variadic
		scratch.proc_types[0].is_variadic = !old_v
		check_mutation(t, &scratch, tt, "proc type is_variadic")
		scratch.proc_types[0].is_variadic = old_v
	}
	if len(scratch.proc_infos) > 0 {
		old_pi := scratch.proc_infos[0]
		scratch.proc_infos[0] = scratch.proc_infos[len(scratch.proc_infos) - 1]
		check_mutation(t, &scratch, tt, "proc info")
		scratch.proc_infos[0] = old_pi
	}
	// A map value and a map entry (the count check).
	mutated_map := false
	for k, v in scratch.aliases {
		old_v := v
		scratch.aliases[k] = v ~ 1
		check_mutation(t, &scratch, tt, "alias value")
		scratch.aliases[k] = old_v
		mutated_map = true
		break
	}
	testing.expect(t, mutated_map, "the roundtrip table has no alias entry to mutate")
	scratch.aliases["__verifier_test_entry"] = 1
	check_mutation(t, &scratch, tt, "added alias entry")
	delete_key(&scratch.aliases, "__verifier_test_entry")
	if len(scratch.missing_member_positions) > 0 {
		scratch.missing_member_positions[0] += 1
		check_mutation(t, &scratch, tt, "missing member position")
		scratch.missing_member_positions[0] -= 1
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

	// The save-side table reuse passes the verified previous table bytes as an
	// override: the delta must still write the full export byte for byte (the
	// reuse only skips recomputing bytes that are known equal), and the
	// caller's table slice stays nil (the bytes are borrowed, not owned).
	tt, tt_err := types.export_table(&s.program.types, true)
	defer delete(tt)
	testing.expect_value(t, tt_err, types.Export_Error.None)
	w4 := persist.writer_make()
	defer persist.writer_destroy(&w4)
	tt4: []u8
	defer delete(tt4)
	testing.expect(t, session_export_delta(&s, &w4, &tt4, payload, ranges, changed_all_false, tt), "delta export with a table override refused")
	testing.expect_value(t, len(tt4), 0)
	delta4 := persist.writer_bytes(&w4)
	testing.expect_value(t, len(delta4), len(payload))
	if len(delta4) == len(payload) {
		eq := true
		for i in 0 ..< len(payload) {
			if delta4[i] != payload[i] {
				eq = false
				break
			}
		}
		testing.expect(t, eq, "delta export with a table override differs from the full export")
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

// session_add_const splices one declaration into the session's AST and
// constant environment: entries stay one per declaration in order, the name
// index keeps tracking them across the insertion, and the new name resolves.
// A constant that does not check or redeclares a name is refused.
@(test)
test_session_add_const :: proc(t: ^testing.T) {
	BASE :: `package main

LIMIT :: 4

main :: proc() -> int {
	return LIMIT
}
`
	diags: diag.List
	defer diag.destroy(&diags)
	file: source.File
	defer source.file_destroy(&file)
	s: Session
	if !check_text_session(&file, BASE, &diags, &s) {
		testing.fail_now(t, "baseline check failed")
	}
	// Two additions, the second before every existing declaration: the entry
	// indices and the name index must shift with each splice.
	file2: source.File
	defer source.file_destroy(&file2)
	diags2: diag.List
	defer diag.destroy(&diags2)
	f2 := parse_text_ast(&file2, `package main

LIMIT :: 4
ADDED :: LIMIT + 1

main :: proc() -> int {
	return LIMIT
}
`, &diags2)
	if f2 == nil {
		testing.fail_now(t, "edit parse failed")
	}
	testing.expect(t, session_add_const(&s, 1, f2.consts[1]), "adding a constant at the end refused")
	testing.expect_value(t, len(s.file.consts), 2)
	testing.expect_value(t, s.const_env.entries[0].decl.name, "LIMIT")
	testing.expect_value(t, s.const_env.entries[1].decl.name, "ADDED")
	ai := find_const(&s.const_env, "ADDED")
	testing.expect_value(t, ai, 1)
	if ai >= 0 {
		testing.expect_value(t, s.const_env.entries[ai].state, Const_State.Resolved)
		testing.expect_value(t, s.const_env.entries[ai].value.int_value, 5)
	}
	testing.expect_value(t, find_const(&s.const_env, "LIMIT"), 0)

	file3: source.File
	defer source.file_destroy(&file3)
	diags3: diag.List
	defer diag.destroy(&diags3)
	f3 := parse_text_ast(&file3, `package main

ZERO :: 1
LIMIT :: 4
ADDED :: LIMIT + 1

main :: proc() -> int {
	return LIMIT
}
`, &diags3)
	if f3 == nil {
		testing.fail_now(t, "front edit parse failed")
	}
	testing.expect(t, session_add_const(&s, 0, f3.consts[0]), "adding a constant at the front refused")
	testing.expect_value(t, len(s.file.consts), 3)
	for &e, i in s.const_env.entries {
		testing.expect_value(t, e.decl.name, s.file.consts[i].name)
	}
	testing.expect_value(t, find_const(&s.const_env, "ZERO"), 0)
	testing.expect_value(t, find_const(&s.const_env, "LIMIT"), 1)
	testing.expect_value(t, find_const(&s.const_env, "ADDED"), 2)

	refuse :: proc(t: ^testing.T, base: string, edit: string, index: int, what: string) {
		d: diag.List
		defer diag.destroy(&d)
		f: source.File
		defer source.file_destroy(&f)
		ss: Session
		if !check_text_session(&f, base, &d, &ss) {
			testing.fail_now(t, "refusal baseline check failed")
		}
		d2: diag.List
		defer diag.destroy(&d2)
		f2: source.File
		defer source.file_destroy(&f2)
		fa := parse_text_ast(&f2, edit, &d2)
		if fa == nil {
			testing.fail_now(t, "refusal edit parse failed")
		}
		testing.expect(t, !session_add_const(&ss, index, fa.consts[index]), what)
	}
	// An error in the declaration is refused (the full check reports it)...
	refuse(t, BASE, `package main

LIMIT :: 4
BAD :: missing_name

main :: proc() -> int {
	return LIMIT
}
`, 1, "an erroneous constant was accepted")
	// ... and so is a redeclaration.
	refuse(t, BASE, `package main

LIMIT :: 9

main :: proc() -> int {
	return LIMIT
}
`, 0, "a duplicate constant name was accepted")
}

// count_union_tag_exprs counts the union tag literals of a checked program:
// the round-trip test asserts the count survives a session export/import.
@(private)
count_union_tag_exprs :: proc(procs: []checked.Procedure) -> int {
	n := 0
	for &p in procs {
		for st in p.stmts {
			n += count_union_tag_stmt(st)
		}
	}
	return n
}

@(private)
count_union_tag_stmt :: proc(st: ^checked.Stmt) -> int {
	if st == nil {
		return 0
	}
	n := count_union_tag_expr(st.lhs)
	for e in st.lhs_list {
		n += count_union_tag_expr(e)
	}
	n += count_union_tag_expr(st.expr)
	for e in st.exprs {
		n += count_union_tag_expr(e)
	}
	n += count_union_tag_expr(st.cond)
	n += count_union_tag_expr(st.switch_base)
	n += count_union_tag_stmt(st.init)
	n += count_union_tag_stmt(st.post)
	for ch in st.body {
		n += count_union_tag_stmt(ch)
	}
	for ch in st.else_body {
		n += count_union_tag_stmt(ch)
	}
	for &c in st.cases {
		for v in c.values {
			n += count_union_tag_expr(v)
		}
		for ch in c.body {
			n += count_union_tag_stmt(ch)
		}
	}
	return n
}

@(private)
count_union_tag_expr :: proc(e: ^checked.Expr) -> int {
	if e == nil {
		return 0
	}
	n := 1 if e.is_union_tag else 0
	n += count_union_tag_expr(e.left)
	n += count_union_tag_expr(e.right)
	n += count_union_tag_expr(e.low)
	n += count_union_tag_expr(e.high)
	for a in e.args {
		n += count_union_tag_expr(a)
	}
	return n
}
