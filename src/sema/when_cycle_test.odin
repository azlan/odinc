package sema

import "core:strings"
import "core:testing"
import "../checked"
import "../diag"
import "../source"

@(private)
when_test_has_diag :: proc(diags: ^diag.List, needle: string) -> bool {
	for item in diags.items {
		if strings.contains(item.message, needle) {
			return true
		}
	}
	return false
}

// A cycle where no choice of branches is consistent is an error.
@(test)
test_global_when_cycle_contradictory :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
when size_of(int) == 8 { int :: i32 }
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, !ok)
	testing.expect(t, when_test_has_diag(&diags, "Contradictory global 'when' conditions"))
}

// Two consistent choices are ambiguous.
@(test)
test_global_when_cycle_ambiguous :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
when size_of(int) == 8 { uint :: u32 }
when size_of(uint) == 8 { int :: i32 }
main :: proc() {}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, !ok)
	testing.expect(t, when_test_has_diag(&diags, "Ambiguous global 'when' conditions"))
}

// A mutually dependent cycle with exactly one consistent choice commits it.
@(test)
test_global_when_cycle_consistent :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	program, ok := check_text(&file, `package main
when size_of(int) == 8 { Y :: 1 }
when Y == 1 { Z :: 1 } else { int :: i32 }
main :: proc() {
	if Z != 1 { panic("Z") }
}`, &diags)
	defer checked.destroy_program(&program)

	testing.expect(t, ok)
	testing.expect_value(t, len(diags.items), 0)
}
