package types

import "core:testing"

// A single pointer-like variant stores no tag (the reference's
// is_type_union_maybe_pointer): the union is the variant value itself and
// nil is the nil pointer. Any other variant keeps the tag.
@(test)
test_union_tagless_layout :: proc(t: ^testing.T) {
	tab: Table
	table_init(&tab)
	defer table_destroy(&tab)

	ptr_union := add_union_placeholder(&tab, "Ptr_Union")
	data := union_data(&tab, ptr_union)
	append(&data.variants, add_pointer(&tab, INT))
	finalize_union_layout(&tab, ptr_union, 8, 8, false, false)
	u := union_data(&tab, ptr_union)
	testing.expect_value(t, u.tag_size, 0)
	testing.expect_value(t, u.tag_offset, 8)
	testing.expect_value(t, u.data_size, 8)
	testing.expect_value(t, u.size, 8)
	testing.expect_value(t, align_of(&tab, ptr_union), 8)
	testing.expect_value(t, union_is_tagless(&tab, ptr_union), true)
	if tag, ok := union_tag_for_variant(&tab, ptr_union, add_pointer(&tab, INT)); ok {
		testing.expect_value(t, tag, u64(1))
	} else {
		testing.expect(t, false, "pointer variant not found")
	}

	int_union := add_union_placeholder(&tab, "Int_Union")
	idata := union_data(&tab, int_union)
	append(&idata.variants, INT)
	finalize_union_layout(&tab, int_union, 8, 8, false, false)
	iu := union_data(&tab, int_union)
	testing.expect_value(t, iu.tag_size, 8)
	testing.expect_value(t, iu.size, 16)
	testing.expect_value(t, union_is_tagless(&tab, int_union), false)

	// Two pointer variants keep the tag too: the rule is one variant only.
	two_ptr := add_union_placeholder(&tab, "Two_Ptr")
	tdata := union_data(&tab, two_ptr)
	append(&tdata.variants, add_pointer(&tab, INT))
	append(&tdata.variants, add_pointer(&tab, F64))
	finalize_union_layout(&tab, two_ptr, 8, 8, false, false)
	testing.expect_value(t, union_data(&tab, two_ptr).tag_size, 8)
	testing.expect_value(t, union_data(&tab, two_ptr).size, 16)
}

// The reference's pointer-like set: pointer, multi-pointer, cstring,
// cstring16, proc and rawptr, following distinct types to their base.
@(test)
test_union_pointer_like_variants :: proc(t: ^testing.T) {
	tab: Table
	table_init(&tab)
	defer table_destroy(&tab)

	check :: proc(t: ^testing.T, tab: ^Table, name: string, variant: ID, want_tagless: bool) {
		id := add_union_placeholder(tab, name)
		data := union_data(tab, id)
		append(&data.variants, variant)
		finalize_union_layout(tab, id, size_of(tab, variant), align_of(tab, variant), false, false)
		testing.expectf(t, union_is_tagless(tab, id) == want_tagless,
			"%s: tagless = %v, want %v", name, union_is_tagless(tab, id), want_tagless)
	}

	check(t, &tab, "ptr", add_pointer(&tab, INT), true)
	check(t, &tab, "multiptr", add_multi_pointer(&tab, INT), true)
	check(t, &tab, "cstring", CSTRING, true)
	check(t, &tab, "cstring16", CSTRING16, true)
	check(t, &tab, "rawptr", RAWPTR, true)
	proc_id := add_proc_type(&tab, nil, nil, false)
	check(t, &tab, "proc", proc_id, true)
	check(t, &tab, "int", INT, false)
	check(t, &tab, "string", STRING, false)
	check(t, &tab, "map", add_map(&tab, STRING, INT), false)
	check(t, &tab, "any", ANY, false)
}
