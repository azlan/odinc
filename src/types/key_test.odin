package types

import "core:testing"

@(private)
key_corpus :: proc(t: ^Table, anon_serial: int) {
	table_init(t)
	_ = add_pointer(t, INT)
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
	node := add_struct_placeholder(t, "Node")
	nd := struct_data(t, node)
	append(&nd.fields, Field{name = "next", type = add_pointer(t, node), offset = 0})
	nd.size = 8
	nd.align = 8
	nd.complete = true
	info_of(t, node).size = 8
	info_of(t, node).align = 8
	// Same shape as sema's generated anonymous structs, with a name that
	// depends on table layout.
	anon := add_struct_placeholder(t, aprint(anon_serial))
	ad := struct_data(t, anon)
	append(&ad.fields, Field{name = "a", type = U8, offset = 0})
	append(&ad.fields, Field{name = "b", type = F32, offset = 4})
	ad.size = 8
	ad.align = 4
	ad.complete = true
	info_of(t, anon).size = 8
	info_of(t, anon).align = 4
}

@(private)
aprint :: proc(n: int) -> string {
	// Local helper so the test file only needs core:testing.
	digits: [20]u8
	count := 0
	v := n
	if v == 0 {
		digits[0] = '0'
		count = 1
	}
	for v > 0 {
		digits[count] = u8('0' + v % 10)
		count += 1
		v /= 10
	}
	out := make([]u8, len("anon_struct_") + count)
	copy(out, "anon_struct_")
	for i in 0 ..< count {
		out[len("anon_struct_") + i] = digits[count - 1 - i]
	}
	return string(out[:])
}

@(test)
test_type_key_cross_table :: proc(t: ^testing.T) {
	a: Table
	key_corpus(&a, 3)
	defer table_destroy(&a)
	b: Table
	key_corpus(&b, 7)
	defer table_destroy(&b)
	// Same declarations, different table layouts (the generated name differs),
	// but the canonical keys must agree.
	_ = add_array(&b, U16, 4)

	for name in ([]string{"Foo", "Node"}) {
		ka := type_key(&a, find_named_exact(&a, name))
		defer delete(ka)
		kb := type_key(&b, find_named_exact(&b, name))
		defer delete(kb)
		testing.expectf(t, ka == kb, "%s: %q != %q", name, ka, kb)
	}
	ka := type_key(&a, add_slice(&a, find_named_exact(&a, "Foo")))
	defer delete(ka)
	kb := type_key(&b, add_slice(&b, find_named_exact(&b, "Foo")))
	defer delete(kb)
	testing.expectf(t, ka == kb, "slice: %q != %q", ka, kb)

	// The anonymous struct is keyed by shape, not by its generated name.
	anon_a := find_named_exact(&a, "anon_struct_3")
	anon_b := find_named_exact(&b, "anon_struct_7")
	testing.expect(t, anon_a != INVALID && anon_b != INVALID)
	sa := type_key(&a, anon_a)
	defer delete(sa)
	sb := type_key(&b, anon_b)
	defer delete(sb)
	testing.expectf(t, sa == sb, "anon struct: %q != %q", sa, sb)
	testing.expect(t, sa != type_key(&a, find_named_exact(&a, "Foo")))

	// Builtins are process-stable IDs.
	k := type_key(&a, INT)
	defer delete(k)
	testing.expect_value(t, k, "b:2")
}

@(test)
test_type_key_nominal_distinction :: proc(t: ^testing.T) {
	tt: Table
	table_init(&tt)
	defer table_destroy(&tt)
	make_named :: proc(tt: ^Table, name: string) -> ID {
		id := add_struct_placeholder(tt, name)
		sd := struct_data(tt, id)
		append(&sd.fields, Field{name = "x", type = INT, offset = 0})
		sd.size = 8
		sd.align = 8
		sd.complete = true
		info_of(tt, id).size = 8
		info_of(tt, id).align = 8
		return id
	}
	foo := make_named(&tt, "Foo")
	bar := make_named(&tt, "Bar")
	kf := type_key(&tt, foo)
	defer delete(kf)
	kb := type_key(&tt, bar)
	defer delete(kb)
	// Same layout, different nominal types: keys must differ.
	testing.expect(t, kf != kb)
	testing.expect_value(t, kf, "n:Foo")
	testing.expect_value(t, kb, "n:Bar")
}

@(test)
test_type_key_cycle_terminates :: proc(t: ^testing.T) {
	tt: Table
	table_init(&tt)
	defer table_destroy(&tt)
	// A named recursive struct anchors the cycle.
	node := add_struct_placeholder(&tt, "Tree")
	sd := struct_data(&tt, node)
	append(&sd.fields, Field{name = "kids", type = add_slice(&tt, node), offset = 0})
	sd.size = 16
	sd.align = 8
	sd.complete = true
	info_of(&tt, node).size = 16
	info_of(&tt, node).align = 8
	k := type_key(&tt, node)
	defer delete(k)
	testing.expect_value(t, k, "n:Tree")
	ks := type_key(&tt, add_slice(&tt, node))
	defer delete(ks)
	testing.expect_value(t, ks, "sl:n:Tree")
}

@(test)
test_type_key_proc_never :: proc(t: ^testing.T) {
	tt: Table
	table_init(&tt)
	defer table_destroy(&tt)
	plain := add_proc_type(&tt, []ID{INT}, nil, false)
	never := add_proc_type(&tt, []ID{INT}, nil, false, false, INVALID, -1, nil, nil, true)
	// The diverging marker is part of the type identity.
	testing.expect(t, plain != never)
	kp := type_key(&tt, plain)
	defer delete(kp)
	kn := type_key(&tt, never)
	defer delete(kn)
	testing.expectf(t, kp != kn, "%q == %q", kp, kn)

	// The canonical name carries the reference's trailing '!'.
	cp := canonical_type_name(&tt, plain)
	defer delete(cp)
	cn := canonical_type_name(&tt, never)
	defer delete(cn)
	testing.expect_value(t, cp, "proc(_:int)")
	testing.expect_value(t, cn, "proc(_:int)!")
}

@(test)
test_origin_of :: proc(t: ^testing.T) {
	tt: Table
	table_init(&tt)
	defer table_destroy(&tt)
	foo := add_struct_placeholder(&tt, "__pkg3$Foo")
	_ = add_pointer(&tt, foo)
	_ = add_slice(&tt, INT)
	testing.expect_value(t, origin_of(&tt, foo), 3)
	testing.expect_value(t, origin_of(&tt, add_pointer(&tt, foo)), 3)
	testing.expect_value(t, origin_of(&tt, INT), -1)
}

@(test)
test_instantiation_key :: proc(t: ^testing.T) {
	a: Table
	key_corpus(&a, 3)
	defer table_destroy(&a)
	b: Table
	key_corpus(&b, 7)
	defer table_destroy(&b)
	_ = add_array(&b, U16, 4) // different table layout

	foo_a := find_named_exact(&a, "Foo")
	foo_b := find_named_exact(&b, "Foo")
	sl_a := add_slice(&a, foo_a)
	sl_b := add_slice(&b, foo_b)

	ka, ka_ok := instantiation_key(&a, "__pkg3$foo", 0, []ID{sl_a, INT}, []Instantiation_Int_Bound{{"N", 4}}, []Instantiation_String_Bound{{"S", "abc"}})
	defer delete(ka)
	testing.expect(t, ka_ok)
	kb, kb_ok := instantiation_key(&b, "__pkg3$foo", 0, []ID{sl_b, INT}, []Instantiation_Int_Bound{{"N", 4}}, []Instantiation_String_Bound{{"S", "abc"}})
	defer delete(kb)
	testing.expect(t, kb_ok)
	// Same specialization in two differently laid out tables: same identity.
	testing.expectf(t, ka == kb, "%q != %q", ka, kb)

	// Int/string bound order does not matter (they are sorted).
	k1, _ := instantiation_key(&a, "__pkg3$foo", 0, []ID{INT}, []Instantiation_Int_Bound{{"A", 1}, {"B", 2}}, nil)
	defer delete(k1)
	k2, _ := instantiation_key(&a, "__pkg3$foo", 0, []ID{INT}, []Instantiation_Int_Bound{{"B", 2}, {"A", 1}}, nil)
	defer delete(k2)
	testing.expect_value(t, k1, k2)

	// Different template, declaration, bound or value: different identity.
	k3, _ := instantiation_key(&a, "__pkg3$foo", 1, []ID{INT}, []Instantiation_Int_Bound{{"A", 1}, {"B", 2}}, nil)
	defer delete(k3)
	testing.expect(t, k3 != k1)
	k4, _ := instantiation_key(&a, "__pkg3$foo", 0, []ID{F32}, []Instantiation_Int_Bound{{"A", 1}, {"B", 2}}, nil)
	defer delete(k4)
	testing.expect(t, k4 != k1)
	k5, _ := instantiation_key(&a, "__pkg3$foo", 0, []ID{INT}, []Instantiation_Int_Bound{{"A", 1}, {"B", 3}}, nil)
	defer delete(k5)
	testing.expect(t, k5 != k1)
	k6, _ := instantiation_key(&a, "__pkg3$bar", 0, []ID{INT}, []Instantiation_Int_Bound{{"A", 1}, {"B", 2}}, nil)
	defer delete(k6)
	testing.expect(t, k6 != k1)

	// An INVALID type bound (the parameter was bound by an int/string value)
	// is a stable marker, not an error.
	k7, k7_ok := instantiation_key(&a, "__pkg3$foo", 0, []ID{INVALID}, []Instantiation_Int_Bound{{"N", 8}}, nil)
	defer delete(k7)
	testing.expect(t, k7_ok)
	k8, _ := instantiation_key(&b, "__pkg3$foo", 0, []ID{INVALID}, []Instantiation_Int_Bound{{"N", 8}}, nil)
	defer delete(k8)
	testing.expect_value(t, k7, k8)
}
