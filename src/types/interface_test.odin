package types

import "core:testing"

// The delta interface of B references A's named struct only by key.
@(test)
test_interface_delta_shared_identity :: proc(t: ^testing.T) {
	a: Table
	table_init(&a)
	defer table_destroy(&a)
	build_pkg_a(&a)
	data_a, err_a := export_table(&a)
	defer delete(data_a)
	testing.expect_value(t, err_a, Export_Error.None)

	ab: Table
	table_init(&ab)
	defer table_destroy(&ab)
	build_pkg_a(&ab)
	base := len(ab.infos)
	build_pkg_b(&ab)
	keep := make([]bool, len(ab.infos))
	defer delete(keep)
	for i in base ..< len(ab.infos) {
		keep[i] = true
	}
	data_b, err_b := interface_export(&ab, keep)
	defer delete(data_b)
	testing.expect_value(t, err_b, Export_Error.None)

	// Target already holds A (relocated after nothing else).
	merged: Table
	table_init(&merged)
	defer table_destroy(&merged)
	testing.expect_value(t, import_table(&merged, data_a), Export_Error.None)
	foo := find_named_exact(&merged, "Foo")
	testing.expect(t, foo != INVALID)

	testing.expect_value(t, interface_import(&merged, data_b), Export_Error.None)
	bar := find_named_exact(&merged, "Bar")
	testing.expect(t, bar != INVALID)
	testing.expect_value(t, struct_data(&merged, bar).fields[0].type, foo)
	testing.expect_value(t, struct_data(&merged, bar).fields[1].type, add_pointer(&merged, foo))
	cb := find_named_exact(&merged, "Foo_Cb")
	testing.expect(t, cb != INVALID)
	if cb != INVALID {
		pd := &merged.proc_types[info_of(&merged, cb).proc_index]
		testing.expect_value(t, pd.params[0], foo)
		testing.expect_value(t, pd.returns[0], add_pointer(&merged, foo))
	}

	// Idempotent.
	infos_before := len(merged.infos)
	testing.expect_value(t, interface_import(&merged, data_b), Export_Error.None)
	testing.expect_value(t, len(merged.infos), infos_before)

	// Without A the same interface cannot resolve its external keys.
	fresh: Table
	table_init(&fresh)
	defer table_destroy(&fresh)
	testing.expect_value(t, interface_import(&fresh, data_b), Export_Error.Missing_Key)
}

// Importing the interface into a table that lacks the dependency must fail
// cleanly, and a corrupt interface must be rejected.
@(test)
test_interface_rejects_bad_input :: proc(t: ^testing.T) {
	a: Table
	table_init(&a)
	defer table_destroy(&a)
	build_pkg_a(&a)
	keep := make([]bool, len(a.infos))
	defer delete(keep)
	for i in 0 ..< len(a.infos) {
		keep[i] = true
	}
	data, err := interface_export(&a, keep)
	defer delete(data)
	testing.expect_value(t, err, Export_Error.None)

	for cut in ([]int{0, 11, len(data) / 2, len(data) - 1}) {
		fresh: Table
		table_init(&fresh)
		res := interface_import(&fresh, data[:cut])
		testing.expectf(t, res != Export_Error.None, "truncated at %d accepted", cut)
		table_destroy(&fresh)
	}
	{
		fresh: Table
		table_init(&fresh)
		bad := make([]u8, len(data))
		copy(bad, data)
		bad[0] ~= 0xFF
		testing.expect_value(t, interface_import(&fresh, bad), Export_Error.Bad_Magic)
		delete(bad)
		table_destroy(&fresh)
	}
}

// Enum member payloads survive the interface round trip (member lookup and
// bit_set sizing need them after a skipped enum declaration).
@(test)
test_interface_enum_payload :: proc(t: ^testing.T) {
	tt: Table
	table_init(&tt)
	defer table_destroy(&tt)
	color := add_enum(&tt, "Color", U8)
	info_of(&tt, color).array_len = 8

	keep := make([]bool, len(tt.infos))
	defer delete(keep)
	for i in 0 ..< len(keep) {
		keep[i] = true
	}
	enums := []Interface_Enum{{
		id = color,
		members = []Anon_Enum_Member{{name = "Red", value = 0}, {name = "Green", value = 7}},
	}}
	data, err := interface_export(&tt, keep, enums)
	defer delete(data)
	testing.expect_value(t, err, Export_Error.None)

	dst: Table
	table_init(&dst)
	defer table_destroy(&dst)
	out: [dynamic]Interface_Enum
	defer {
		for &e in out { interface_enum_destroy(&e) }
		delete(out)
	}
	testing.expect_value(t, interface_import(&dst, data, &out), Export_Error.None)
	testing.expect_value(t, len(out), 1)
	if len(out) == 1 {
		testing.expect_value(t, out[0].id, color)
		testing.expect_value(t, len(out[0].members), 2)
		testing.expect_value(t, out[0].members[1].name, "Green")
		testing.expect_value(t, out[0].members[1].value, u64(7))
	}
}
