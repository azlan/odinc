package sema

import "core:testing"
import "core:fmt"
import "../source"
import "../diag"
import "../checked"
import "../types"

// A real check produces the corpus: every type a small program creates is
// serialized, imported into a fresh table, and compared property by property.
@(test)
test_export_roundtrip_from_check :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main

Vec :: struct { x, y: f64 }
Shape :: union { Vec, [4]int }
Mode :: enum u8 { A, B = 7, C }
Handle :: distinct rawptr
Mask :: bit_set[Mode]
Callback :: proc(a: int, b: string) -> bool
counts: map[string]int
by_mode: [Mode][4]f32
names: [dynamic]string
grid: matrix[4, 4]f32
lanes: #simd[4]f32
points: #soa[]Vec
pp: ^^int

identity :: proc($T: typeid, v: T) -> T { return v }

main :: proc() -> int {
	m: Mask = {.A, .C}
	h := Handle(uintptr(4))
	v := Vec{1, 2}
	s := Shape(v)
	_ = identity(int, 3)
	_ = counts
	_ = by_mode
	_ = names
	_ = grid
	_ = lanes
	_ = points
	_ = pp
	_ = h
	_ = m
	_ = s
	return int(v.x)
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, ok)
	if !ok {
		for d in diags.items {
			fmt.eprintfln("DIAG: %s", d.message)
		}
		return
	}
	testing.expect_value(t, len(diags.items), 0)

	data, err := types.export_table(&program.types)
	testing.expect_value(t, err, types.Export_Error.None)
	defer delete(data)

	dst: types.Table
	types.table_init(&dst)
	defer types.table_destroy(&dst)
	testing.expect_value(t, types.import_table(&dst, data), types.Export_Error.None)
	testing.expect(t, types.table_semantically_equal(&program.types, &dst))
	testing.expect_value(t, len(dst.infos), len(program.types.infos))

	// Re-exporting the imported table reproduces the exact bytes: the format
	// is canonical and the import lost nothing it carries.
	again, aerr := types.export_table(&dst)
	defer delete(again)
	testing.expect_value(t, aerr, types.Export_Error.None)
	testing.expect_value(t, len(again), len(data))
	testing.expect(t, string(again) == string(data))

	// Interning in the imported table resolves to the same type IDs.
	vec := types.find_named_exact(&program.types, "Vec")
	testing.expect(t, vec != types.INVALID)
	testing.expect_value(t, types.find_named_exact(&dst, "Vec"), vec)
	testing.expect_value(t, types.add_pointer(&dst, vec), types.add_pointer(&program.types, vec))
}

// The key-based package interface format on a real checked table: capture the
// main package's types, import them into a fresh table, and verify every type
// resolves to an equal entry by canonical key.
@(test)
test_interface_capture_from_check :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main

Vec :: struct { x, y: f64 }
Shape :: union { Vec, [4]int }
Mode :: enum u8 { A, B = 7, C }
Handle :: distinct rawptr
Mask :: bit_set[Mode]
Callback :: proc(a: int, b: string) -> bool
counts: map[string]int
by_mode: [Mode][4]f32
names: [dynamic]string
pp: ^^int

main :: proc() -> int {
	v := Vec{1, 2}
	m: Mask = {.A, .C}
	_ = counts
	_ = by_mode
	_ = names
	_ = pp
	_ = m
	return int(v.x)
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, ok)
	if !ok {
		return
	}

	// A direct check has no flattened packages: everything past the builtin
	// prefix is the main package.
	keep := make([]bool, len(program.types.infos))
	defer delete(keep)
	for i in types.builtin_type_count() ..< len(keep) {
		keep[i] = true
	}
	data, err := types.interface_export(&program.types, keep)
	testing.expect_value(t, err, types.Export_Error.None)
	defer delete(data)

	dst: types.Table
	types.table_init(&dst)
	defer types.table_destroy(&dst)
	testing.expect_value(t, types.interface_import(&dst, data), types.Export_Error.None)

	index := types.build_key_index(&dst)
	defer {
		for k in index {
			delete(k)
		}
		delete(index)
	}
	for info, i in program.types.infos {
		key := types.type_key(&program.types, types.ID(i))
		defer delete(key)
		id, found := index[key]
		testing.expectf(t, found, "type %d (%s) not captured", i, info.name)
		if found {
			// IDs are relocated: compare the types up to interning order.
			testing.expectf(t, types.type_equal_by_key(&program.types, types.ID(i), &dst, id), "type %d (%s) differs", i, info.name)
		}
	}

	// Idempotent capture import.
	infos_before := len(dst.infos)
	testing.expect_value(t, types.interface_import(&dst, data), types.Export_Error.None)
	testing.expect_value(t, len(dst.infos), infos_before)
}
