package types

import "core:testing"

@(test)
test_canonical_type_name :: proc(t: ^testing.T) {
	tab: Table
	table_init(&tab)
	defer table_destroy(&tab)
	tab.package_name = "main"

	testing.expect_value(t, canonical_type_name(&tab, INVALID), CANONICAL_NONE_TYPE)
	testing.expect_value(t, canonical_type_name(&tab, INT), "int")
	testing.expect_value(t, canonical_type_name(&tab, add_pointer(&tab, INT)), "^int")
	testing.expect_value(t, canonical_type_name(&tab, add_array(&tab, F32, 3)), "[3]f32")
	testing.expect_value(t, canonical_type_name(&tab, add_slice(&tab, STRING)), "[]string")
	testing.expect_value(t, canonical_type_name(&tab, add_map(&tab, STRING, INT)), "map[string]int")

	foo := add_struct_placeholder(&tab, "Foo")
	sd := struct_data(&tab, foo)
	append(&sd.fields, Field{name = "x", type = INT, offset = 0})
	sd.complete = true
	testing.expect_value(t, canonical_type_name(&tab, foo), "main::Foo")
	testing.expect_value(t, canonical_type_name(&tab, add_pointer(&tab, foo)), "^main::Foo")

	// Display text adds spaces after separators, leaving quoted strings alone.
	testing.expect_value(t, canonical_to_display(`{"a, b","c"}`), `{"a, b", "c"}`)
}
