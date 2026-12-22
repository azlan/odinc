package types

import "core:testing"

// build_corpus constructs a table that touches every serializable feature:
// interning maps for each composite kind, named and anonymous entries, structs,
// unions, procedure types, bit sets, SIMD, matrices, SOA, and the constant maps.
@(private)
build_corpus :: proc(t: ^Table) {
	table_init(t)

	// Composite interning paths.
	_ = add_pointer(t, INT)
	_ = add_multi_pointer(t, U8)
	_ = add_slice(t, INT)
	_ = add_dynamic(t, F64)
	_ = add_fixed_dynamic(t, U16, 4)
	_ = add_array(t, INT, 4)

	color := add_enum(t, "Color", U8)
	info_of(t, color).array_len = 3
	_ = add_enumerated_array(t, F32, color, false)
	_ = add_enumerated_array(t, F64, color, true)

	_ = add_bit_set(t, color, 8)
	_ = add_named_bit_set(t, "Color_Set", color, 8)

	_ = add_simd(t, F32, 4)
	_ = add_named_simd(t, "Vec4", F32, 4)
	_ = add_matrix(t, F32, 4, 4, true)
	_ = add_distinct(t, "Meters", F64)

	proc_ty := add_proc_type(t, []ID{INT, STRING}, []ID{BOOL}, false, false, INVALID, -1, []string{"a", "b"})
	_ = add_named_proc_type(t, "Callback", proc_ty)
	// Diverging procedure type: same shape as `proc()` but with the never
	// marker, which must survive the roundtrip as a distinct type.
	_ = add_proc_type(t, nil, nil, false, false, INVALID, -1, nil, nil, true)

	point := add_struct_placeholder(t, "Point")
	pdata := struct_data(t, point)
	append(&pdata.fields, Field{name = "x", type = INT, offset = 0})
	append(&pdata.fields, Field{name = "y", type = INT, offset = 8, tag = "json:\"y\""})
	pdata.size = 16
	pdata.align = 8
	pdata.complete = true
	info_of(t, point).size = 16
	info_of(t, point).align = 8

	// A struct that refers to a type created after it (forward reference).
	holder := add_struct_placeholder(t, "Holder")
	hdata := struct_data(t, holder)
	value_union := add_union_placeholder(t, "Value")
	append(&hdata.fields, Field{name = "v", type = value_union, offset = 0})
	hdata.size = 24
	hdata.align = 8
	hdata.complete = true
	info_of(t, holder).size = 24
	info_of(t, holder).align = 8

	udata := union_data(t, value_union)
	append(&udata.variants, INT)
	append(&udata.variants, STRING)
	finalize_union_layout(t, value_union, 16, 8, false, false)

	_ = add_map(t, STRING, INT)

	soa := add_soa(t, point, 1, 3)
	_ = add_soa_pointer(t, soa)

	add_alias(t, "MyInt", INT)
	t.array_len_consts["N"] = 8
	t.const_array_lens["M"] = 4
	t.string_consts["greeting"] = "hello"
	t.enum_member_values["Color.Red"] = 0
	t.enum_member_values["Color.Green"] = 1
	members := make([]Anon_Enum_Member, 2)
	members[0] = Anon_Enum_Member{name = "Red", value = 0}
	members[1] = Anon_Enum_Member{name = "Green", value = 1}
	t.anon_enum_members[color] = members
	append(&t.missing_member_positions, 123)
}

@(test)
test_export_roundtrip_corpus :: proc(t: ^testing.T) {
	src: Table
	build_corpus(&src)
	defer table_destroy(&src)

	data, err := export_table(&src)
	testing.expect_value(t, err, Export_Error.None)
	defer delete(data)

	dst: Table
	table_init(&dst)
	defer table_destroy(&dst)
	ierr := import_table(&dst, data)
	testing.expect_value(t, ierr, Export_Error.None)
	testing.expect(t, table_semantically_equal(&src, &dst))
	// IDs are identical, not merely equivalent.
	testing.expect_value(t, len(dst.infos), len(src.infos))

	// Interning still resolves to the imported entries.
	ptr, _ := src.pointer_ids[INT]
	testing.expect(t, ptr != INVALID)
	testing.expect_value(t, add_pointer(&dst, INT), ptr)
	testing.expect_value(t, find_named_exact(&dst, "Point"), find_named_exact(&src, "Point"))
	testing.expect_value(t, find_named_exact(&dst, "MyInt"), find_named_exact(&src, "MyInt"))
	testing.expect_value(t, len(struct_data(&dst, find_named_exact(&dst, "Point")).fields), 2)

	// A diverging proc type stays distinct from `proc()` after the roundtrip.
	plain := add_proc_type(&dst, nil, nil, false)
	never := add_proc_type(&dst, nil, nil, false, false, INVALID, -1, nil, nil, true)
	testing.expect(t, never != plain)
	testing.expect_value(t, proc_data(&dst, never).is_never, true)
	testing.expect_value(t, proc_data(&dst, plain).is_never, false)
}

@(test)
test_export_deterministic :: proc(t: ^testing.T) {
	src: Table
	build_corpus(&src)
	defer table_destroy(&src)

	a, aerr := export_table(&src)
	defer delete(a)
	b, berr := export_table(&src)
	defer delete(b)
	testing.expect_value(t, aerr, Export_Error.None)
	testing.expect_value(t, berr, Export_Error.None)
	testing.expect_value(t, len(a), len(b))
	testing.expect(t, string(a) == string(b))
}

@(test)
test_import_owns_its_strings :: proc(t: ^testing.T) {
	src: Table
	build_corpus(&src)
	defer table_destroy(&src)

	data, err := export_table(&src)
	testing.expect_value(t, err, Export_Error.None)
	defer delete(data)

	dst: Table
	table_init(&dst)
	defer table_destroy(&dst)
	testing.expect_value(t, import_table(&dst, data), Export_Error.None)

	point := find_named_exact(&dst, "Point")
	testing.expect(t, point != INVALID)
	// Overwrite the serialized bytes: the imported table must not alias them.
	for &b in data {
		b = 0xAA
	}
	testing.expect_value(t, info_of(&dst, point).name, "Point")
	testing.expect_value(t, struct_data(&dst, point).fields[0].name, "x")
	testing.expect_value(t, struct_data(&dst, point).fields[1].tag, "json:\"y\"")
}

@(test)
test_import_is_idempotent :: proc(t: ^testing.T) {
	src: Table
	build_corpus(&src)
	defer table_destroy(&src)

	data, err := export_table(&src)
	testing.expect_value(t, err, Export_Error.None)
	defer delete(data)

	dst: Table
	table_init(&dst)
	defer table_destroy(&dst)
	testing.expect_value(t, import_table(&dst, data), Export_Error.None)
	infos_before := len(dst.infos)
	testing.expect_value(t, import_table(&dst, data), Export_Error.None)
	testing.expect_value(t, len(dst.infos), infos_before)
	testing.expect(t, table_semantically_equal(&src, &dst))
}

@(test)
test_import_rejects_corruption :: proc(t: ^testing.T) {
	src: Table
	build_corpus(&src)
	defer table_destroy(&src)

	data, err := export_table(&src)
	testing.expect_value(t, err, Export_Error.None)
	defer delete(data)

	// Truncation at any point must fail cleanly, never crash.
	cuts := []int{0, 1, 7, 11, 12, 13, len(data) / 2, len(data) - 1}
	for cut in cuts {
		dst: Table
		table_init(&dst)
		res := import_table(&dst, data[:cut])
		testing.expectf(t, res != Export_Error.None, "truncated at %d bytes was accepted", cut)
		table_destroy(&dst)
	}

	{
		dst: Table
		table_init(&dst)
		bad := make([]u8, len(data))
		copy(bad, data)
		bad[0] ~= 0xFF
		testing.expect_value(t, import_table(&dst, bad), Export_Error.Bad_Magic)
		delete(bad)
		table_destroy(&dst)
	}
	{
		dst: Table
		table_init(&dst)
		bad := make([]u8, len(data))
		copy(bad, data)
		bad[8] = 0xFF // version
		testing.expect_value(t, import_table(&dst, bad), Export_Error.Unsupported_Version)
		delete(bad)
		table_destroy(&dst)
	}
	{
		dst: Table
		table_init(&dst)
		bad := make([]u8, len(data))
		copy(bad, data)
		bad[10] = 0x01 // unknown flag bit
		testing.expect_value(t, import_table(&dst, bad), Export_Error.Unsupported_Flags)
		delete(bad)
		table_destroy(&dst)
	}
}

@(test)
test_import_skips_unknown_sections :: proc(t: ^testing.T) {
	src: Table
	build_corpus(&src)
	defer table_destroy(&src)

	data, err := export_table(&src)
	testing.expect_value(t, err, Export_Error.None)
	defer delete(data)

	// Append a section a future writer might add: id 999, three bytes.
	extended := make([]u8, len(data) + EXPORT_SECTION_HEADER_SIZE + 3)
	copy(extended, data)
	pos := len(data)
	extended[pos] = 0xE7 // 999 low
	extended[pos + 1] = 0x03
	extended[pos + 2] = 3 // length
	extended[pos + 3] = 0
	extended[pos + 4] = 0
	extended[pos + 5] = 0
	extended[pos + 6] = 1
	extended[pos + 7] = 2
	extended[pos + 8] = 3
	defer delete(extended)

	dst: Table
	table_init(&dst)
	defer table_destroy(&dst)
	testing.expect_value(t, import_table(&dst, extended), Export_Error.None)
	testing.expect(t, table_semantically_equal(&src, &dst))
}

@(test)
test_export_rejects_generic_templates :: proc(t: ^testing.T) {
	src: Table
	table_init(&src)
	defer table_destroy(&src)
	append(&src.generic_structs, Generic_Struct_Info{name = "G"})
	_, err := export_table(&src)
	testing.expect_value(t, err, Export_Error.Unsupported_State)
}

@(test)
test_import_rejects_prefix_mismatch :: proc(t: ^testing.T) {
	src: Table
	build_corpus(&src)
	defer table_destroy(&src)

	data, err := export_table(&src)
	testing.expect_value(t, err, Export_Error.None)
	defer delete(data)

	dst: Table
	table_init(&dst)
	defer table_destroy(&dst)
	// Corrupt one builtin entry: the target is no longer a prefix of the export.
	info_of(&dst, U8).size = 99
	testing.expect_value(t, import_table(&dst, data), Export_Error.Prefix_Mismatch)
}

// ---------------------------------------------------------------------------
// S1: merge imports (relocation, named reuse, idempotence)
// ---------------------------------------------------------------------------

@(private)
build_pkg_x :: proc(t: ^Table) {
	x := add_struct_placeholder(t, "X")
	sd := struct_data(t, x)
	append(&sd.fields, Field{name = "s", type = add_slice(t, U8), offset = 0})
	sd.size = 16
	sd.align = 8
	sd.complete = true
	info_of(t, x).size = 16
	info_of(t, x).align = 8
	_ = add_array(t, F64, 2)
}

@(private)
build_pkg_a :: proc(t: ^Table) {
	foo := add_struct_placeholder(t, "Foo")
	sd := struct_data(t, foo)
	append(&sd.fields, Field{name = "x", type = INT, offset = 0})
	sd.size = 8
	sd.align = 8
	sd.complete = true
	info_of(t, foo).size = 8
	info_of(t, foo).align = 8
	_ = add_slice(t, foo)
	_ = add_pointer(t, foo)
}

@(private)
build_pkg_b :: proc(t: ^Table) {
	foo := find_named_exact(t, "Foo")
	assert(foo != INVALID)
	bar := add_struct_placeholder(t, "Bar")
	sd := struct_data(t, bar)
	append(&sd.fields, Field{name = "foo", type = foo, offset = 0})
	append(&sd.fields, Field{name = "p", type = add_pointer(t, foo), offset = 8})
	sd.size = 16
	sd.align = 8
	sd.complete = true
	info_of(t, bar).size = 16
	info_of(t, bar).align = 8
	pt := add_proc_type(t, []ID{foo}, []ID{add_pointer(t, foo)}, false)
	_ = add_named_proc_type(t, "Foo_Cb", pt)
	// A diverging procedure type: the interface payload must carry the never
	// marker or the imported `proc() -> !` collapses into `proc()`.
	_ = add_named_proc_type(t, "Never_Cb", add_proc_type(t, nil, nil, false, false, INVALID, -1, nil, nil, true))
}

@(test)
test_import_merge_relocates_and_reuses :: proc(t: ^testing.T) {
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
	build_pkg_b(&ab)
	data_ab, err_ab := export_table(&ab)
	defer delete(data_ab)
	testing.expect_value(t, err_ab, Export_Error.None)

	// The target already holds an unrelated package X and A, so A's IDs are
	// relocated relative to the AB interface.
	merged: Table
	table_init(&merged)
	defer table_destroy(&merged)
	build_pkg_x(&merged)
	testing.expect_value(t, import_table(&merged, data_a), Export_Error.None)
	foo_before := find_named_exact(&merged, "Foo")
	testing.expect(t, foo_before != INVALID)

	testing.expect_value(t, import_table(&merged, data_ab), Export_Error.None)
	foo_after := find_named_exact(&merged, "Foo")
	// Single shared identity: B's reference resolved to A's existing type.
	testing.expect_value(t, foo_after, foo_before)
	bar := find_named_exact(&merged, "Bar")
	testing.expect(t, bar != INVALID)
	testing.expect_value(t, struct_data(&merged, bar).fields[0].type, foo_before)
	testing.expect_value(t, struct_data(&merged, bar).fields[1].type, add_pointer(&merged, foo_before))
	cb := find_named_exact(&merged, "Foo_Cb")
	testing.expect(t, cb != INVALID)
	if cb != INVALID {
		// The procedure signature is relocated to the shared Foo as well.
		cb_info := info_of(&merged, cb)
		cb_pd := &merged.proc_types[cb_info.proc_index]
		testing.expect_value(t, cb_pd.params[0], foo_before)
		testing.expect_value(t, cb_pd.returns[0], add_pointer(&merged, foo_before))
	}

	// Same result as building X, A, B in order in one table.
	reference: Table
	table_init(&reference)
	defer table_destroy(&reference)
	build_pkg_x(&reference)
	build_pkg_a(&reference)
	build_pkg_b(&reference)
	testing.expect(t, table_semantically_equal(&merged, &reference))

	// Importing the same interface again changes nothing.
	infos_before := len(merged.infos)
	structs_before := len(merged.structs)
	procs_before := len(merged.proc_types)
	testing.expect_value(t, import_table(&merged, data_ab), Export_Error.None)
	testing.expect_value(t, len(merged.infos), infos_before)
	testing.expect_value(t, len(merged.structs), structs_before)
	testing.expect_value(t, len(merged.proc_types), procs_before)
	testing.expect(t, table_semantically_equal(&merged, &reference))
}
