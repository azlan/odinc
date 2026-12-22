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
	ncb := find_named_exact(&merged, "Never_Cb")
	testing.expect(t, ncb != INVALID)
	if ncb != INVALID {
		// The diverging marker survived the delta interface, and the plain
		// `proc()` did not absorb the entry.
		testing.expect_value(t, proc_data(&merged, ncb).is_never, true)
		testing.expect_value(t, len(proc_data(&merged, ncb).returns), 0)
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

// The declaration payload (procedure signatures, globals, constants, shapes)
// survives the interface round trip with every type reference relocated.
@(test)
test_interface_decl_payload :: proc(t: ^testing.T) {
	tt: Table
	table_init(&tt)
	defer table_destroy(&tt)
	foo := add_struct_placeholder(&tt, "Foo")
	sd := struct_data(&tt, foo)
	append(&sd.fields, Field{name = "n", type = INT, offset = 0})
	sd.size = 8
	sd.align = 8
	sd.complete = true
	info_of(&tt, foo).size = 8
	info_of(&tt, foo).align = 8
	foo_ptr := add_pointer(&tt, foo)
	color := add_enum(&tt, "Color", U8)

	decls: Interface_Decls
	append(&decls.procs, Interface_Proc{
		name = "p",
		param_count = 2,
		return_type = color,
		variadic_elem = foo,
		variadic_index = 1,
		is_variadic = true,
		has_context = true,
		context_local = 2,
		body_local_base = 3,
		locals = []Interface_Local{
			{name = "x", type = foo},
			{name = "y", type = foo_ptr, any_int = true},
			{name = "context", type = RAWPTR},
		},
		returns = []Interface_Return{{type = color, name = "ok", local = 3}},
	})
	append(&decls.globals, Interface_Global{
		name = "g",
		type = foo_ptr,
		int_value = 7,
		zero_initialized = true,
		// @(rodata) decides the global's section and whether its init is
		// static or runs at startup: it must survive the round trip
		// (docs/emit_replay.md S8.3).
		is_rodata = true,
		has_const_value = true,
		const_value = Interface_Const_Value{type = foo, int_value = 9},
		inits = []Interface_Global_Init{
			{kind = u8(1), offset = 8, bytes = transmute([]u8)string("hi"), length = 2},
			{
				kind = u8(3), offset = 16, target_offset = 4, length = 2, has_backing = true,
				backing_bytes = transmute([]u8)string("abcd"),
				backing_inits = []Interface_Global_Init{
					{kind = u8(1), offset = 0, bytes = transmute([]u8)string("x"), length = 1},
				},
			},
			{kind = u8(2), offset = 24, target_name = "g", target_offset = 8},
		},
	})
	append(&decls.consts, Interface_Const{
		name = "K",
		value = Interface_Const_Value{type = foo, int_value = 11, string_bytes = transmute([]u8)string("hi")},
	})
	append(&decls.shapes, Interface_Shape{key = "S|false|false|n:b:1;", id = foo})
	append(&decls.const_array_lens, Interface_Int_Entry{name = "K", value = 3})
	append(&decls.generic_templates, Interface_Generic_Template{
		name = "Box",
		poly_names = []string{"T", "N"},
	})
	append(&decls.generic_insts, Interface_Generic_Inst{
		key = "i1|s3:Box|o0|b2|t3:n:Foo|t1:b|n2|3:N=3|z0|",
		template = "Box",
		id = foo,
	})
	append(&decls.insts, Interface_Inst{
		key = "i1|s6:p|o0|b1|t3:n:Foo|n0|z0|",
		template = "p",
		signature = Interface_Proc{
			name = "p$0",
			param_count = 1,
			return_type = color,
			locals = []Interface_Local{{name = "x", type = foo}},
			returns = []Interface_Return{{type = color, name = "ok", local = 1}},
		},
	})

	keep := make([]bool, len(tt.infos))
	defer delete(keep)
	for i in 0 ..< len(keep) {
		keep[i] = true
	}
	data, err := interface_export(&tt, keep, nil, &decls)
	defer delete(data)
	interface_decls_destroy(&decls)
	testing.expect_value(t, err, Export_Error.None)

	dst: Table
	table_init(&dst)
	defer table_destroy(&dst)
	out: Interface_Decls
	defer interface_decls_destroy(&out)
	testing.expect_value(t, interface_import(&dst, data, nil, &out), Export_Error.None)

	foo2 := find_named_exact(&dst, "Foo")
	testing.expect(t, foo2 != INVALID)
	testing.expect_value(t, len(out.procs), 1)
	if len(out.procs) == 1 {
		p := out.procs[0]
		testing.expect_value(t, p.name, "p")
		testing.expect_value(t, p.param_count, 2)
		testing.expect_value(t, p.locals[0].type, foo2)
		testing.expect_value(t, p.locals[1].type, add_pointer(&dst, foo2))
		testing.expect(t, p.locals[1].any_int)
		testing.expect_value(t, p.context_local, 2)
		testing.expect_value(t, p.body_local_base, 3)
		testing.expect(t, p.is_variadic)
		testing.expect(t, p.has_context)
		testing.expect_value(t, p.variadic_elem, foo2)
		testing.expect_value(t, p.variadic_index, 1)
		testing.expect_value(t, len(p.returns), 1)
		testing.expect_value(t, p.returns[0].name, "ok")
	}
	testing.expect_value(t, len(out.globals), 1)
	if len(out.globals) == 1 {
		g := out.globals[0]
		testing.expect_value(t, g.name, "g")
		testing.expect_value(t, g.type, add_pointer(&dst, foo2))
		testing.expect_value(t, g.int_value, u64(7))
		testing.expect(t, g.zero_initialized)
		testing.expect(t, g.is_rodata)
		testing.expect(t, g.has_const_value)
		testing.expect_value(t, g.const_value.type, foo2)
		testing.expect_value(t, g.const_value.int_value, u64(9))
		testing.expect_value(t, len(g.inits), 3)
		if len(g.inits) == 3 {
			testing.expect_value(t, g.inits[0].offset, 8)
			testing.expect_value(t, string(g.inits[0].bytes), "hi")
			testing.expect_value(t, g.inits[1].target_offset, 4)
			testing.expect(t, g.inits[1].has_backing)
			testing.expect_value(t, string(g.inits[1].backing_bytes), "abcd")
			testing.expect_value(t, len(g.inits[1].backing_inits), 1)
			testing.expect_value(t, g.inits[2].target_name, "g")
			testing.expect_value(t, g.inits[2].target_offset, 8)
		}
	}
	testing.expect_value(t, len(out.consts), 1)
	if len(out.consts) == 1 {
		testing.expect_value(t, out.consts[0].name, "K")
		testing.expect_value(t, out.consts[0].value.int_value, u64(11))
		testing.expect_value(t, string(out.consts[0].value.string_bytes), "hi")
	}
	testing.expect_value(t, len(out.shapes), 1)
	if len(out.shapes) == 1 {
		testing.expect_value(t, out.shapes[0].key, "S|false|false|n:b:1;")
		testing.expect_value(t, out.shapes[0].id, foo2)
	}
	testing.expect_value(t, len(out.generic_templates), 1)
	if len(out.generic_templates) == 1 {
		gt := out.generic_templates[0]
		testing.expect_value(t, gt.name, "Box")
		testing.expect(t, !gt.is_union)
		testing.expect_value(t, len(gt.poly_names), 2)
		testing.expect_value(t, gt.poly_names[0], "T")
		testing.expect_value(t, gt.poly_names[1], "N")
	}
	testing.expect_value(t, len(out.generic_insts), 1)
	if len(out.generic_insts) == 1 {
		testing.expect_value(t, out.generic_insts[0].template, "Box")
		testing.expect_value(t, out.generic_insts[0].id, foo2)
	}
	testing.expect_value(t, len(out.const_array_lens), 1)
	if len(out.const_array_lens) == 1 {
		testing.expect_value(t, out.const_array_lens[0].value, 3)
	}
	testing.expect_value(t, len(out.insts), 1)
	if len(out.insts) == 1 {
		inst := out.insts[0]
		testing.expect_value(t, inst.key, "i1|s6:p|o0|b1|t3:n:Foo|n0|z0|")
		testing.expect_value(t, inst.template, "p")
		testing.expect_value(t, inst.signature.name, "p$0")
		testing.expect_value(t, inst.signature.param_count, 1)
		testing.expect_value(t, inst.signature.locals[0].type, foo2)
		testing.expect_value(t, inst.signature.return_type, find_named_exact(&dst, "Color"))
	}

	// Corrupting the declaration section must be rejected, not half-applied.
	for cut in ([]int{len(data) - 1, len(data) - 7}) {
		bad_dst: Table
		table_init(&bad_dst)
		bad: Interface_Decls
		res := interface_import(&bad_dst, data[:cut], nil, &bad)
		testing.expectf(t, res != Export_Error.None, "declaration payload truncated at %d accepted", cut)
		interface_decls_destroy(&bad)
		table_destroy(&bad_dst)
	}
}

// Interface import materializes types in payload order, never in map iteration
// order. The staged record map is seeded from its allocation address, so map
// order changes from process to process (ASLR): the type IDs a pruned build
// assigns would then differ run to run - and from the producing program's,
// whose baked type ids replayed code carries as immediates. Two imports of the
// same payload must assign the same sequence.
@(test)
test_interface_import_order_is_payload_order :: proc(t: ^testing.T) {
	names := [16]string{
		"K0", "K1", "K2", "K3", "K4", "K5", "K6", "K7",
		"K8", "K9", "K10", "K11", "K12", "K13", "K14", "K15",
	}
	tt: Table
	table_init(&tt)
	defer table_destroy(&tt)
	for name in names {
		id := add_struct_placeholder(&tt, name)
		sd := struct_data(&tt, id)
		sd.size = 8
		sd.align = 8
		sd.complete = true
		info_of(&tt, id).size = 8
		info_of(&tt, id).align = 8
	}
	keep := make([]bool, len(tt.infos))
	defer delete(keep)
	for i in 0 ..< len(keep) {
		keep[i] = true
	}
	data, err := interface_export(&tt, keep)
	defer delete(data)
	testing.expect_value(t, err, Export_Error.None)

	d1: Table
	table_init(&d1)
	defer table_destroy(&d1)
	d2: Table
	table_init(&d2)
	defer table_destroy(&d2)
	testing.expect_value(t, interface_import(&d1, data), Export_Error.None)
	testing.expect_value(t, interface_import(&d2, data), Export_Error.None)

	prev1 := ID(INVALID)
	prev2 := ID(INVALID)
	for name, k in names {
		a := find_named_exact(&d1, name)
		b := find_named_exact(&d2, name)
		testing.expectf(t, a != INVALID && b != INVALID, "%s missing after import", name)
		if a == INVALID || b == INVALID {
			return
		}
		testing.expect_value(t, a, b)
		if k > 0 {
			testing.expectf(t, a > prev1, "%s out of payload order (%d after %d)", name, a, prev1)
			testing.expectf(t, b > prev2, "%s out of payload order (%d after %d)", name, b, prev2)
		}
		prev1, prev2 = a, b
	}
}
