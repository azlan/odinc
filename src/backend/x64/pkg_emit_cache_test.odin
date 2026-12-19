package x64

import "core:testing"
import checked "../../checked"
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
