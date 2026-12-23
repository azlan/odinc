package x64

import "core:testing"
import checked "../../checked"
import types "../../types"
import elf "../../object/elf"

// Identities stored in the package emission cache name packages by resolved
// path, so the same package at a different flattened index must canonicalize
// to the same string.
@(test)
test_pkg_canon_name_is_program_independent :: proc(t: ^testing.T) {
	c := Pkg_Emit_Cache{}
	c.package_paths = []string{"/main", "/odin/base/runtime"}

	a := pkg_canon_name(&c, "__pkg1$foo")

	other := Pkg_Emit_Cache{}
	other.package_paths = []string{"/main", "/x", "/y", "/odin/base/runtime"}
	b := pkg_canon_name(&other, "__pkg3$foo")

	testing.expect_value(t, a, b)
	testing.expect(t, a != "__pkg1$foo")

	// An unknown index becomes an unresolved sentinel token, which matches no
	// real package path (conservative: never a wrong package, even though the
	// entry key is index-free).
	c.package_paths = c.package_paths[:1]
	kept := pkg_canon_name(&c, "__pkg1$foo")
	testing.expect_value(t, kept, "\x01?unresolved\x02foo")
	_, materialized := pkg_materialize_name(&c, kept)
	testing.expect(t, !materialized)
}

// A stored identity materializes back to the current program's names, and
// fails (never guesses) when the program does not load the package.
@(test)
test_pkg_materialize_name :: proc(t: ^testing.T) {
	c := Pkg_Emit_Cache{}
	c.package_paths = []string{"/main", "/odin/base/runtime"}

	canon := pkg_canon_name(&c, "__pkg1$foo")
	back, ok := pkg_materialize_name(&c, canon)
	testing.expect(t, ok)
	testing.expect_value(t, back, "__pkg1$foo")

	other := Pkg_Emit_Cache{}
	other.package_paths = []string{"/main", "/somewhere/else"}
	_, ok2 := pkg_materialize_name(&other, canon)
	testing.expect(t, !ok2)
}

// Instantiation keys are length-prefixed: canonicalizing must recompute every
// prefix so that keys differing only in package indices become equal.
@(test)
test_pkg_canon_inst_key :: proc(t: ^testing.T) {
	c := Pkg_Emit_Cache{}
	// Index 12 is the same package as index 1, modelling two programs that
	// discovered packages in a different order.
	c.package_paths = []string{"/main", "/odin/base/runtime", "/m", "/f", "/a", "/b", "/c", "/d", "/e", "/g", "/h", "/i", "/odin/base/runtime"}

	// Same template and bound type, named through different indices and so
	// with different length prefixes.
	a := "i1|s17:__pkg1$_ftoa_fast|o0|b1|t20:p:n:__pkg1$Time_Spec|n0|z0|"
	b := "i1|s18:__pkg12$_ftoa_fast|o0|b1|t21:p:n:__pkg12$Time_Spec|n0|z0|"
	ca := pkg_canon_inst_key(&c, a)
	cb := pkg_canon_inst_key(&c, b)
	testing.expect_value(t, ca, cb)

	// Malformed or later-format keys are returned unchanged.
	bad := "i9|s3:abc|"
	testing.expect_value(t, pkg_canon_inst_key(&c, bad), bad)

	// A string bound may contain the field separators; parsing uses lengths.
	with_value := "i1|s11:__pkg1$wrap|o0|b0|n0|z1|1:S=3:a|b|"
	got := pkg_canon_inst_key(&c, with_value)
	_, made_ok := pkg_materialize_name(&c, got)
	testing.expect(t, made_ok)
}

// A replay that cannot resolve a relocation symbol must be refused before it
// changes the module: appending the record's text first and failing after
// would leave text no captured procedure owns (the coverage check in
// emit_module_full reports it) and shift every later procedure.
@(test)
test_pkg_replay_atomic_on_unresolved_symbol :: proc(t: ^testing.T) {
	program := checked.Program{}
	append(&program.procs, checked.Procedure{name = "__pkg1$f"})
	defer delete(program.procs)

	entry := new(Pkg_Emit_Entry)
	entry.key = Pkg_Key{a = 1, b = 2}
	entry.records = make([]Pkg_Proc_Record, 1)
	entry.by_name = make(map[string]int)
	entry.by_name["\x01/somewhere/p\x02f"] = 0
	entry.records[0].name = "\x01/somewhere/p\x02f"
	entry.records[0].text = []u8{0x90, 0x90}
	entry.records[0].relocations = make([]Pkg_Reloc, 1)
	entry.records[0].relocations[0] = Pkg_Reloc{
		rel   = elf.Relocation{offset = 0, symbol = "\x01/absent\x02x"},
		class = PKG_REL_RAW,
	}
	defer {
		delete(entry.records[0].relocations)
		delete(entry.records)
		delete(entry.by_name)
		free(entry)
	}

	keys := [2]Pkg_Key{{}, {1, 2}}
	paths := [2]string{"/main", "/somewhere/p"}
	c := Pkg_Emit_Cache{}
	c.keys = keys[:]
	c.package_paths = paths[:]
	c.entries = make([]^Pkg_Emit_Entry, 2)
	defer delete(c.entries)
	c.loaded = make([]bool, 2)
	defer delete(c.loaded)
	c.loaded[1] = true
	c.entries[1] = entry
	c.replayed = make([]bool, 1)
	defer delete(c.replayed)
	c.pkg_replayed = make([]bool, 2)
	defer delete(c.pkg_replayed)
	c.ready = true

	m := Module_Builder{program = &program, backend = .Direct}
	m.reachable = make([]bool, 1)
	defer delete(m.reachable)
	m.reachable[0] = true
	offsets := make([]int, 1)
	defer delete(offsets)

	ok := pkg_emit_try_replay(&m, offsets, 0, nil, &c)
	testing.expect(t, !ok)
	testing.expect_value(t, len(m.e.code), 0)
	testing.expect_value(t, len(m.relocations), 0)
}

// Same property for a relative call whose owner has not been replayed: the
// owner check must happen before the text is appended.
@(test)
test_pkg_replay_atomic_on_unreplayed_relative_owner :: proc(t: ^testing.T) {
	program := checked.Program{}
	append(&program.procs, checked.Procedure{name = "__pkg1$f"})
	append(&program.procs, checked.Procedure{name = "__pkg1$g"})
	defer delete(program.procs)

	entry := new(Pkg_Emit_Entry)
	entry.key = Pkg_Key{a = 1, b = 2}
	entry.records = make([]Pkg_Proc_Record, 1)
	entry.by_name = make(map[string]int)
	entry.by_name["\x01/somewhere/p\x02f"] = 0
	entry.records[0].name = "\x01/somewhere/p\x02f"
	entry.records[0].text = []u8{0x90, 0x90}
	entry.records[0].call_fixups = make([]Pkg_Call, 1)
	entry.records[0].call_fixups[0] = Pkg_Call{
		disp_offset = 0,
		callee      = "\x01/somewhere/p\x02g",
		relative    = true,
		intra       = 8,
	}
	defer {
		delete(entry.records[0].call_fixups)
		delete(entry.records)
		delete(entry.by_name)
		free(entry)
	}

	keys := [2]Pkg_Key{{}, {1, 2}}
	paths := [2]string{"/main", "/somewhere/p"}
	c := Pkg_Emit_Cache{}
	c.keys = keys[:]
	c.package_paths = paths[:]
	c.entries = make([]^Pkg_Emit_Entry, 2)
	defer delete(c.entries)
	c.loaded = make([]bool, 2)
	defer delete(c.loaded)
	c.loaded[1] = true
	c.entries[1] = entry
	c.replayed = make([]bool, 2) // neither f nor g replayed
	defer delete(c.replayed)
	c.pkg_replayed = make([]bool, 2)
	defer delete(c.pkg_replayed)
	c.ready = true

	m := Module_Builder{program = &program, backend = .Direct}
	m.reachable = make([]bool, 2)
	defer delete(m.reachable)
	m.reachable[0] = true
	m.reachable[1] = true
	offsets := make([]int, 2)
	defer delete(offsets)

	ok := pkg_emit_try_replay(&m, offsets, 0, nil, &c)
	testing.expect(t, !ok)
	testing.expect_value(t, len(m.e.code), 0)
	testing.expect_value(t, len(m.relative_calls), 0)
}

// A record's type-info needs are part of the stored format: an interface
// conversion bakes a dynamic type id into the text with no fixup, so the
// record is the only way a later pruned run can know the blob is needed.
@(test)
test_pkg_record_ti_needs_round_trip :: proc(t: ^testing.T) {
	w := Pkg_Writer{}
	defer {
		if w.buf != nil { delete(w.buf) }
	}
	for b in PKG_EMIT_MAGIC { pw_u8(&w, b) }
	pw_u16(&w, PKG_EMIT_VERSION)
	pw_u16(&w, 0)
	pw_u64(&w, 1) // key.a
	pw_u64(&w, 2) // key.b
	pw_u64(&w, 0) // tls_fp
	pw_u32(&w, 1) // one record
	pw_string(&w, "f")
	pw_string(&w, "") // inst key
	pw_string(&w, "") // alias_of
	pw_u8(&w, 0)      // alias_inst
	pw_i64(&w, 0)     // text_start
	pw_u8(&w, 0)      // uses_tls
	pw_bytes(&w, []u8{0x90})
	pw_u32(&w, 0) // call fixups
	pw_u32(&w, 0) // proc value fixups
	pw_u32(&w, 0) // bounds fixups
	pw_u32(&w, 0) // relocations
	pw_u32(&w, 0) // ti fixups
	pw_u32(&w, 0) // dense type table relocs
	pw_u32(&w, 1) // type-info needs
	pw_string(&w, "n:T")
	pw_u32(&w, 0) // map info
	pw_u32(&w, 0) // map cell
	pw_u32(&w, 0) // hasher
	pw_u32(&w, 0) // memcmp
	pw_u32(&w, 0) // interned strings
	pw_u32(&w, 0) // tls globals
	pw_i64(&w, 0) // tls template size
	pw_i64(&w, 0) // tls align
	pw_bytes(&w, nil) // rodata
	pw_bytes(&w, nil) // data

	e := new(Pkg_Emit_Entry)
	e.key = Pkg_Key{a = 1, b = 2}
	e.buffer = w.buf[:]
	w.buf = nil // the entry owns the buffer now
	ok := pkg_entry_parse(e)
	testing.expect(t, ok)
	testing.expect_value(t, len(e.records), 1)
	testing.expect_value(t, len(e.records[0].ti_needs), 1)
	testing.expect_value(t, e.records[0].ti_needs[0], "n:T")
	pkg_entry_destroy(e)
}

// The replay closure must include a record's type-info needs (no fixup names
// them), and a need that cannot be resolved in this program must abort a
// strict (pruned-package) replay instead of silently pruning the blob.
@(test)
test_pruned_reach_type_info_needs :: proc(t: ^testing.T) {
	program := checked.Program{}
	defer delete(program.procs)
	append(&program.procs, checked.Procedure{name = "__pkg1$f"})
	types.table_init(&program.types)
	defer types.table_destroy(&program.types)
	tid := types.add_struct_placeholder(&program.types, "T")

	c := Pkg_Emit_Cache{}
	c.package_paths = []string{"/main", "/somewhere/p"}
	c.keys = make([]Pkg_Key, 2)
	defer delete(c.keys)
	c.keys[1] = Pkg_Key{a = 1, b = 2}
	c.entries = make([]^Pkg_Emit_Entry, 2)
	defer delete(c.entries)
	c.loaded = make([]bool, 2)
	defer delete(c.loaded)
	c.pruned = make([]bool, 2)
	defer delete(c.pruned)
	c.pruned[1] = true

	entry := new(Pkg_Emit_Entry)
	c.entries[1] = entry
	c.loaded[1] = true
	entry.records = make([]Pkg_Proc_Record, 1)
	defer {
		delete(entry.records[0].ti_needs)
		delete(entry.records)
		free(entry)
	}
	entry.records[0].name = "f"
	entry.by_name = make(map[string]int)
	defer delete(entry.by_name)
	fname := pkg_canon_name(&c, "__pkg1$f")
	entry.by_name[fname] = 0
	defer delete(fname)

	key, key_ok := types.type_key_ok(&program.types, tid)
	defer delete(key)
	testing.expect(t, key_ok)
	entry.records[0].ti_needs = make([]string, 1)
	entry.records[0].ti_needs[0] = pkg_canon_name(&c, key)

	run :: proc(program: ^checked.Program, c: ^Pkg_Emit_Cache) -> (needed: map[types.ID]bool, aborted: bool) {
		reach := make([]bool, 1)
		reach[0] = true
		defer delete(reach)
		expanded := make([]bool, 1)
		defer delete(expanded)
		work := make([dynamic]int, 0, 4)
		defer delete(work)
		reach_g := []bool{}
		work_g := make([dynamic]int, 0, 4)
		defer delete(work_g)
		needed = make(map[types.ID]bool)
		_ = expand_pruned_reach(program, c, reach, expanded, &work, reach_g, &work_g, &needed)
		return needed, c.aborted
	}

	needed, aborted := run(&program, &c)
	defer delete(needed)
	defer delete(c.type_keys) // lazily built by pkg_lookup_type
	testing.expect(t, !aborted)
	testing.expect(t, needed[tid])

	// An unresolvable need is refused, never dropped.
	delete(entry.records[0].ti_needs[0])
	entry.records[0].ti_needs[0] = "n:Not_This_Program"
	c.aborted = false
	needed2, aborted2 := run(&program, &c)
	defer delete(needed2)
	testing.expect(t, aborted2)
}

// A folded procedure has no text of its own: its record is an alias naming the
// representative. Replaying it must append nothing and point the procedure at
// the representative's placement - byte for byte what the fold would produce -
// and the placement is only accepted once every procedure is emitted.
// Invariant: a cache hit never changes output, so an alias that cannot be
// proven (representative unplaced, address observable) aborts the attempt.
@(test)
test_pkg_folded_alias_replays_via_representative :: proc(t: ^testing.T) {
	program := checked.Program{}
	append(&program.procs, checked.Procedure{name = "__pkg1$rep"})
	append(&program.procs, checked.Procedure{name = "__pkg1$folded"})
	defer delete(program.procs)

	entry := new(Pkg_Emit_Entry)
	entry.key = Pkg_Key{a = 1, b = 2}
	entry.records = make([]Pkg_Proc_Record, 2)
	entry.by_name = make(map[string]int)
	rep_name := "\x01/somewhere/p\x02rep"
	fold_name := "\x01/somewhere/p\x02folded"
	entry.by_name[rep_name] = 0
	entry.by_name[fold_name] = 1
	entry.records[0].name = rep_name
	entry.records[0].text = []u8{0x90, 0x90}
	entry.records[1].name = fold_name
	entry.records[1].alias_of = rep_name
	defer {
		delete(entry.records)
		delete(entry.by_name)
		free(entry)
	}

	keys := [2]Pkg_Key{{}, {1, 2}}
	paths := [2]string{"/main", "/somewhere/p"}
	c := Pkg_Emit_Cache{}
	c.keys = keys[:]
	c.package_paths = paths[:]
	c.entries = make([]^Pkg_Emit_Entry, 2)
	defer delete(c.entries)
	c.loaded = make([]bool, 2)
	defer delete(c.loaded)
	c.loaded[1] = true
	c.entries[1] = entry
	c.replayed = make([]bool, 2)
	defer delete(c.replayed)
	c.pkg_replayed = make([]bool, 2)
	defer delete(c.pkg_replayed)
	c.pruned = make([]bool, 2)
	defer delete(c.pruned)
	c.pruned[1] = true
	c.ready = true

	m := Module_Builder{program = &program, backend = .Direct}
	m.reachable = make([]bool, 2)
	defer delete(m.reachable)
	m.reachable[0] = true
	m.reachable[1] = true
	offsets := make([]int, 2)
	defer delete(offsets)
	capture := Emit_Capture{}
	capture.proc_ranges = make([]Proc_Emit_Range, 2)
	defer delete(capture.proc_ranges)
	offsets[0] = 10 // the representative was emitted

	ok := pkg_emit_try_replay(&m, offsets, 1, &capture, &c)
	testing.expect(t, ok)
	// Nothing is appended: the alias has no text of its own.
	testing.expect_value(t, len(m.e.code), 0)
	testing.expect_value(t, capture.proc_ranges[1].alias, 1)
	testing.expect_value(t, offsets[1], 0) // resolved after emission

	resolved := pkg_resolve_pending_aliases(&c, &m, offsets, &capture)
	testing.expect(t, resolved)
	testing.expect_value(t, offsets[1], offsets[0])

	// An address-observable folded procedure is never merged by the fold, so
	// the alias would change its address: refused.
	append(&m.proc_value_fixups, Call_Fixup{disp_offset = 0, callee = 1})
	defer delete(m.proc_value_fixups)
	append(&c.pending_aliases, Pkg_Alias_Pending{proc_index = 1, target = 0})
	offsets[1] = 0
	c.aborted = false
	testing.expect(t, !pkg_resolve_pending_aliases(&c, &m, offsets, &capture))
	testing.expect(t, c.aborted)

	// An unplaced representative gives no text: refused too.
	resize(&m.proc_value_fixups, 0)
	append(&c.pending_aliases, Pkg_Alias_Pending{proc_index = 1, target = 0})
	offsets[0] = 0
	offsets[1] = 0
	c.aborted = false
	testing.expect(t, !pkg_resolve_pending_aliases(&c, &m, offsets, &capture))
	testing.expect(t, c.aborted)
}

// A deferred deep-equality cut-over call is converted to a helper call in
// finish_module, outside every captured per-procedure span: only the
// procedure that contains it is uncacheable. The check used to be
// module-wide, so one cut-over anywhere rejected every procedure of the
// program and later replays missed records that were perfectly replayable
// (OLS: `__pkg1$aprint`), forcing a retry from source.
@(test)
test_pkg_deep_eq_scope_is_per_procedure :: proc(t: ^testing.T) {
	m := Module_Builder{}
	append(&m.deep_eq_pending, Deep_Eq_Pending{disp_offset = 150, tid = 0})
	defer delete(m.deep_eq_pending)

	owner := Proc_Emit_Range{valid = true, start = 100, end = 200}
	before := Proc_Emit_Range{valid = true, start = 0, end = 100}
	after := Proc_Emit_Range{valid = true, start = 200, end = 300}
	testing.expect(t, pkg_range_has_deep_eq(&m, owner))
	testing.expect(t, !pkg_range_has_deep_eq(&m, before))
	testing.expect(t, !pkg_range_has_deep_eq(&m, after))
}
