package driver

import "core:testing"
import "../ast"
import "../diag"
import src "../source"

// The dependency-edit guard accepts a file only when its token stream is
// unchanged outside procedure bodies: a body edit passes, anything else
// (constant value, signature, comment outside a body, an added declaration)
// rejects. Positions must be usable, or the guard rejects rather than mask
// too much.

@(private)
dep_guard_parse :: proc(text: string) -> ^ast.File {
	f: src.File
	src.file_init(&f, "guard.odin", text)
	diags: diag.List
	defer diag.destroy(&diags)
	file, ok := parse_main_file(&f, &diags)
	if !ok || len(diags.items) > 0 {
		return nil
	}
	return file
}

@(test)
test_dep_decl_text_guard :: proc(t: ^testing.T) {
	base := `package main

A :: 1

foo :: proc(x: int) -> int {
	y := x + A
	// inner comment
	return y
}

bar :: proc() {
	_ = 0
}
`
	body_edit := `package main

A :: 1

foo :: proc(x: int) -> int {
	y := x - A
	// inner comment
	return y
}

bar :: proc() {
	_ = 0
}
`
	inner_comment_edit := `package main

A :: 1

foo :: proc(x: int) -> int {
	y := x + A
	// another inner comment
	return y
}

bar :: proc() {
	_ = 0
}
`
	const_edit := `package main

A :: 2

foo :: proc(x: int) -> int {
	y := x + A
	// inner comment
	return y
}

bar :: proc() {
	_ = 0
}
`
	sig_edit := `package main

A :: 1

foo :: proc(x: int, z: int) -> int {
	y := x + A
	// inner comment
	return y
}

bar :: proc() {
	_ = 0
}
`
	outer_comment_edit := `package main

// a new comment
A :: 1

foo :: proc(x: int) -> int {
	y := x + A
	// inner comment
	return y
}

bar :: proc() {
	_ = 0
}
`
	added_decl := `package main

A :: 1

extra :: proc() {}

foo :: proc(x: int) -> int {
	y := x + A
	// inner comment
	return y
}

bar :: proc() {
	_ = 0
}
`
	old_file := dep_guard_parse(base)
	testing.expect(t, old_file != nil, "base parse")
	if old_file == nil {
		return
	}
	defer ast.destroy_file(old_file)
	case_check :: proc(t: ^testing.T, name, old_text: string, old_procs: []ast.Proc, new_text: string, want: bool) {
		new_file := dep_guard_parse(new_text)
		testing.expectf(t, new_file != nil, "%s: parse", name)
		if new_file == nil {
			return
		}
		defer ast.destroy_file(new_file)
		got := incremental_decl_text_equal(old_text, old_procs, new_text, new_file.procs)
		testing.expectf(t, got == want, "%s: got %v want %v", name, got, want)
	}
	case_check(t, "body edit", base, old_file.procs, body_edit, true)
	case_check(t, "inner comment edit", base, old_file.procs, inner_comment_edit, true)
	case_check(t, "const edit", base, old_file.procs, const_edit, false)
	case_check(t, "signature edit", base, old_file.procs, sig_edit, false)
	case_check(t, "outer comment edit", base, old_file.procs, outer_comment_edit, false)
	case_check(t, "added declaration", base, old_file.procs, added_decl, false)

	// The same file against itself is always equal.
	testing.expect(t, incremental_decl_text_equal(base, old_file.procs, base, old_file.procs), "identity")
}
