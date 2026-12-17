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
