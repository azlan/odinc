package driver

import "core:fmt"
import "core:os"
import "core:testing"
import "../arena"
import "../packages"

// The candidate gate reads only the entry header before any package is
// loaded. These cases pin the classification session_persist_load would
// agree with: a current header is Valid and carries the stored preload
// fingerprint; anything this compiler would certainly reject at load
// (old version, bad magic, wrong slot, truncated) is Stale_Header, which
// the gate turns into a non-candidate instead of disabling pruning.
@(test)
test_session_persist_probe :: proc(t: ^testing.T) {
	slot := session_slot_key(packages.Fingerprint{a = 0x0123_4567_89ab_cdef, b = 0xfedc_ba98_7654_3210}, "/some/main.odin", false)
	preload := packages.Fingerprint{a = 0x1111_2222_3333_4444, b = 0x5555_6666_7777_8888}

	tmp_dir := "/tmp"
	tmp_v := ""
	if v, ok := os.lookup_env("TMPDIR", context.allocator); ok && v != "" {
		tmp_v = v
		tmp_dir = v
	}
	defer {
		if tmp_v != "" {
			delete(tmp_v)
		}
	}
	path := fmt.aprintf("%s/odinc-session-probe-test-%d.bin", tmp_dir, os.get_pid())
	defer delete(path)
	defer os.remove(path)

	kind: Session_Probe_Kind
	got_preload: packages.Fingerprint
	kind, _ = session_persist_probe(path, slot)
	testing.expect_value(t, kind, Session_Probe_Kind.None)

	buf := make([]u8, SESSION_PERSIST_HEADER)
	defer delete(buf)
	write_header :: proc(buf: []u8, slot: packages.Fingerprint, version: u16, preload: packages.Fingerprint) {
		magic := SESSION_PERSIST_MAGIC
		for i in 0 ..< 8 {
			buf[i] = magic[i]
		}
		buf[8] = u8(version)
		buf[9] = u8(version >> 8)
		write_u64_le(buf, 12, slot.a)
		write_u64_le(buf, 20, slot.b)
		write_u64_le(buf, 100, preload.a)
		write_u64_le(buf, 108, preload.b)
	}
	write_header(buf, slot, SESSION_PERSIST_VERSION, preload)
	testing.expect(t, os.write_entire_file(path, buf, os.Permissions_Read_All + {.Write_User}) == nil, "write valid header")
	kind, got_preload = session_persist_probe(path, slot)
	testing.expect_value(t, kind, Session_Probe_Kind.Valid)
	testing.expect(t, fingerprints_equal(got_preload, preload), "probe returned a different preload fingerprint")

	// A v3 header is complete for its own format but this compiler rejects
	// it at load, so the gate must retire it without parsing anything.
	write_header(buf, slot, 3, preload)
	testing.expect(t, os.write_entire_file(path, buf[:100], os.Permissions_Read_All + {.Write_User}) == nil, "write v3 header")
	kind, _ = session_persist_probe(path, slot)
	testing.expect_value(t, kind, Session_Probe_Kind.Stale_Header)

	write_header(buf, slot, SESSION_PERSIST_VERSION, preload)
	buf[0] = 'X'
	testing.expect(t, os.write_entire_file(path, buf, os.Permissions_Read_All + {.Write_User}) == nil, "write bad magic")
	kind, _ = session_persist_probe(path, slot)
	testing.expect_value(t, kind, Session_Probe_Kind.Stale_Header)
	buf[0] = SESSION_PERSIST_MAGIC[0]

	other_slot := slot
	other_slot.a ~= 1
	write_header(buf, other_slot, SESSION_PERSIST_VERSION, preload)
	testing.expect(t, os.write_entire_file(path, buf, os.Permissions_Read_All + {.Write_User}) == nil, "write wrong slot")
	kind, _ = session_persist_probe(path, slot)
	testing.expect_value(t, kind, Session_Probe_Kind.Stale_Header)

	write_header(buf, slot, SESSION_PERSIST_VERSION, preload)
	testing.expect(t, os.write_entire_file(path, buf[:40], os.Permissions_Read_All + {.Write_User}) == nil, "write truncated")
	kind, _ = session_persist_probe(path, slot)
	testing.expect_value(t, kind, Session_Probe_Kind.Stale_Header)
}

// The identity split: a body edit keeps the declaration identity while the
// body identity changes; a signature or constant edit changes the declaration
// identity; a nested declaration added inside a body is masked from the
// declaration identity (the procedure guards of the re-check catch it) but
// changes the body identity.
@(test)
test_session_file_identity :: proc(t: ^testing.T) {
	base := "package main\n\nLIMIT :: 4\n\nadd :: proc(a, b: int) -> int {\n\treturn a + b + LIMIT\n}\n\nsub :: proc(a, b: int) -> int {\n\treturn a - b\n}\n"
	identity :: proc(t: ^testing.T, text: string) -> Session_File_Record {
		f := dep_guard_parse(text)
		testing.expect(t, f != nil, "test source did not parse")
		ranges := make([][2]int, len(f.procs), context.temp_allocator)
		for p, i in f.procs {
			if len(p.body) > 0 {
				ranges[i] = [2]int{p.body[0].pos, p.end_pos}
			} else {
				ranges[i] = [2]int{p.end_pos, p.end_pos}
			}
		}
		rec, ok := session_file_identity("identity.odin", text, Session_File_Ranges{procs = ranges})
		testing.expect(t, ok, "identity computation failed")
		return rec
	}
	base_rec := identity(t, base)
	testing.expect_value(t, len(base_rec.body), 2)
	body_edit := "package main\n\nLIMIT :: 4\n\nadd :: proc(a, b: int) -> int {\n\treturn a + b + LIMIT\n}\n\nsub :: proc(a, b: int) -> int {\n\treturn a + b\n}\n"
	body_rec := identity(t, body_edit)
	testing.expect(t, body_rec.code != base_rec.code, "body edit kept the code identity")
	testing.expect(t, body_rec.decl == base_rec.decl, "body edit changed the declaration identity")
	testing.expect(t, body_rec.body[0] == base_rec.body[0], "unrelated procedure body changed")
	testing.expect(t, body_rec.body[1] != base_rec.body[1], "edited procedure body did not change")
	// A length-changing edit shifts every following declaration's position:
	// declaration identity is position-free, so it still matches.
	body_long := "package main\n\nLIMIT :: 4\n\nadd :: proc(a, b: int) -> int {\n\treturn a + b + LIMIT\n}\n\nsub :: proc(a, b: int) -> int {\n\tx := a - b\n\treturn x\n}\n"
	long_rec := identity(t, body_long)
	testing.expect(t, long_rec.decl == base_rec.decl, "length-changing body edit changed the declaration identity")
	sig_edit := "package main\n\nLIMIT :: 4\n\nadd :: proc(a, b: int) -> int {\n\treturn a + b + LIMIT\n}\n\nsub :: proc(a, b, c: int) -> int {\n\treturn a - b\n}\n"
	sig_rec := identity(t, sig_edit)
	testing.expect(t, sig_rec.decl != base_rec.decl, "signature edit kept the declaration identity")
	const_edit := "package main\n\nLIMIT :: 5\n\nadd :: proc(a, b: int) -> int {\n\treturn a + b + LIMIT\n}\n\nsub :: proc(a, b: int) -> int {\n\treturn a - b\n}\n"
	const_rec := identity(t, const_edit)
	testing.expect(t, const_rec.decl != base_rec.decl, "constant edit kept the declaration identity")
	nested_edit := "package main\n\nLIMIT :: 4\n\nadd :: proc(a, b: int) -> int {\n\treturn a + b + LIMIT\n}\n\nsub :: proc(a, b: int) -> int {\n\tnested :: proc(x: int) -> int {\n\t\treturn x\n\t}\n\treturn nested(a - b)\n}\n"
	nested_rec := identity(t, nested_edit)
	testing.expect(t, nested_rec.decl == base_rec.decl, "nested declaration changed the declaration identity")
	testing.expect(t, nested_rec.body[1] != base_rec.body[1], "nested declaration did not change the body identity")
}

// Nested procedure bodies overlap their parent's: the range collector must
// mark the file so the resume refuses it instead of attributing the nested
// tokens to the parent (and re-checking the wrong procedure).
@(test)
test_session_body_ranges_nested :: proc(t: ^testing.T) {
	text := "package main\n\nouter :: proc() -> int {\n\tinner :: proc() -> int {\n\t\treturn 1\n\t}\n\treturn inner()\n}\n"
	f := dep_guard_parse(text)
	testing.expect(t, f != nil, "test source did not parse")
	if f == nil {
		return
	}
	for &p in f.procs {
		p.source_id = 2
	}
	loaded: packages.Loaded
	append(&loaded.packages, packages.Loaded_Package{})
	append(&loaded.packages[0].files, "nested.odin")
	append(&loaded.packages[0].file_included, true)
	ranges, ok := session_body_ranges(f, &loaded)
	defer session_body_ranges_destroy(&ranges)
	testing.expect(t, ok, "body ranges unavailable")
	testing.expect(t, ranges.by_path["nested.odin"].has_nested, "nested procedures not detected")
}

// The package record verdict: content-equal and code-equal are Match, a
// declaration-equal file with a changed body is Dirty with exactly the edited
// procedures flagged, anything else Rejects.
@(test)
test_session_pkg_record_match :: proc(t: ^testing.T) {
	fp :: proc(a: u64) -> packages.Fingerprint { return packages.Fingerprint{a = a, b = a ~ 0x9e37} }
	mk :: proc(content, code, decl: u64, body: []u64) -> Session_Pkg_Record {
		files := make([]Session_File_Record, 1)
		files[0] = Session_File_Record{path = "f.odin", content = fp(content), code = fp(code), decl = fp(decl)}
		files[0].body = make([]packages.Fingerprint, len(body))
		for b, i in body {
			files[0].body[i] = fp(b)
		}
		return Session_Pkg_Record{path = "pkg", content = fp(content), files = files}
	}
	stored := mk(1, 2, 3, []u64{10, 11})
	dirty: [dynamic]Session_Dirty_File
	// Content equal: Match.
	cur := mk(1, 99, 99, []u64{99})
	defer delete(cur.files)
	testing.expect_value(t, session_pkg_record_match(&stored, &cur, nil, &dirty), Pkg_Match_Status.Match)
	// Code equal (comment edit): Match.
	cur = mk(5, 2, 99, []u64{99})
	testing.expect_value(t, session_pkg_record_match(&stored, &cur, nil, &dirty), Pkg_Match_Status.Match)
	delete(cur.files)
	// Declaration equal, second body changed: Dirty with [false, true].
	cur = mk(5, 6, 3, []u64{10, 12})
	testing.expect_value(t, session_pkg_record_match(&stored, &cur, nil, &dirty), Pkg_Match_Status.Dirty)
	testing.expect_value(t, len(dirty), 1)
	if len(dirty) == 1 {
		testing.expect_value(t, len(dirty[0].changed), 2)
		testing.expect(t, !dirty[0].changed[0] && dirty[0].changed[1], "wrong procedures flagged")
		delete(dirty[0].changed)
	}
	delete(dirty)
	delete(cur.files)
	// Declaration differs: Reject.
	cur = mk(5, 6, 4, []u64{10, 11})
	testing.expect_value(t, session_pkg_record_match(&stored, &cur, nil, &dirty), Pkg_Match_Status.Reject)
	delete(cur.files)
	// Procedure list changed: Reject.
	cur = mk(5, 6, 3, []u64{10})
	testing.expect_value(t, session_pkg_record_match(&stored, &cur, nil, &dirty), Pkg_Match_Status.Reject)
	delete(cur.files)
}

// The gate fingerprint is the declaration skeleton of the unrewritten main
// parse: body-only edits must keep it (they resume), while signature,
// constant-value and import edits must change it (the stored session's
// post-load skeleton cannot match them). An unparseable main yields no
// fingerprint, which the gate treats as a candidate (today's behaviour).
@(test)
test_preload_skeleton_fp :: proc(t: ^testing.T) {
	ar := arena.make()
	old_alloc := context.allocator
	context.allocator = arena.allocator(&ar)
	defer {
		context.allocator = old_alloc
		arena.destroy(&ar)
	}

	base := "package main\nimport \"core:fmt\"\nLIMIT :: 4\nadd :: proc(a, b: int) -> int {\n\treturn a + b\n}\nmain :: proc() {\n\tfmt.println(add(1, LIMIT))\n}\n"
	base_fp, base_ok := preload_skeleton_fp(base, "/var/tmp/preload_test.odin")
	testing.expect(t, base_ok, "baseline preload fingerprint unavailable")

	body_edit := "package main\nimport \"core:fmt\"\nLIMIT :: 4\nadd :: proc(a, b: int) -> int {\n\treturn a + b + 1\n}\nmain :: proc() {\n\tfmt.println(add(2, LIMIT))\n}\n"
	body_fp, body_ok := preload_skeleton_fp(body_edit, "/var/tmp/preload_test.odin")
	testing.expect(t, body_ok, "body-edit preload fingerprint unavailable")
	testing.expect(t, fingerprints_equal(base_fp, body_fp), "body-only edit changed the preload fingerprint")

	sig_edit := "package main\nimport \"core:fmt\"\nLIMIT :: 4\nadd :: proc(a, b, c: int) -> int {\n\treturn a + b + c\n}\nmain :: proc() {\n\tfmt.println(add(1, LIMIT, 3))\n}\n"
	sig_fp, sig_ok := preload_skeleton_fp(sig_edit, "/var/tmp/preload_test.odin")
	testing.expect(t, sig_ok, "signature-edit preload fingerprint unavailable")
	testing.expect(t, !fingerprints_equal(base_fp, sig_fp), "signature edit kept the preload fingerprint")

	const_edit := "package main\nimport \"core:fmt\"\nLIMIT :: 5\nadd :: proc(a, b: int) -> int {\n\treturn a + b\n}\nmain :: proc() {\n\tfmt.println(add(1, LIMIT))\n}\n"
	const_fp, const_ok := preload_skeleton_fp(const_edit, "/var/tmp/preload_test.odin")
	testing.expect(t, const_ok, "const-edit preload fingerprint unavailable")
	testing.expect(t, !fingerprints_equal(base_fp, const_fp), "const edit kept the preload fingerprint")

	import_edit := "package main\nimport f \"core:fmt\"\nLIMIT :: 4\nadd :: proc(a, b: int) -> int {\n\treturn a + b\n}\nmain :: proc() {\n\tf.println(add(1, LIMIT))\n}\n"
	import_fp, import_ok := preload_skeleton_fp(import_edit, "/var/tmp/preload_test.odin")
	testing.expect(t, import_ok, "import-edit preload fingerprint unavailable")
	testing.expect(t, !fingerprints_equal(base_fp, import_fp), "import edit kept the preload fingerprint")

	_, bad_ok := preload_skeleton_fp("package main\nmain :: proc( {\n", "/var/tmp/preload_test.odin")
	testing.expect(t, !bad_ok, "unparseable main produced a preload fingerprint")
}
