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
