package driver

import "core:testing"
import "../ast"
import "../diag"
import "../packages"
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

// incremental_entry_text rebuilds a directory entry's combined text from the
// retained per-file texts: the whole-program cache seeds hash it, so it must
// match what entry_read laid out (name, newline, file text, newline per file).
@(test)
test_entry_combined_text :: proc(t: ^testing.T) {
	state := Incremental_State{}
	state.entry_is_dir = true
	state.entry_dep_count = 2
	state.main_abs = "src/aaa.odin"
	state.dep_files = []Dep_File{
		{path = "src/mmm.odin", text = "package main\nB :: 1"},
		{path = "src/zzz.odin", text = "package main\nC :: 2"},
	}
	got := incremental_entry_text(&state, "package main\nA :: 0")
	want := "src/aaa.odin\npackage main\nA :: 0\nsrc/mmm.odin\npackage main\nB :: 1\nsrc/zzz.odin\npackage main\nC :: 2\n"
	testing.expect_value(t, got, want)
	delete(got)
	// A file entry has no per-file layout: its main text is the entry text and
	// nothing is allocated.
	fe := Incremental_State{}
	testing.expect_value(t, incremental_entry_text(&fe, "package main"), "package main")
}

// The import-addition plan accepts exactly one added import whose package is
// already part of the session's load under a fresh alias; anything else (a
// duplicate alias, an unloaded package, several added imports) is refused.
@(test)
test_added_import_plan :: proc(t: ^testing.T) {
	base := `package main

import "core:fmt"

main :: proc() {
	fmt.println("hi")
}
`
	old_file := dep_guard_parse(base)
	testing.expect(t, old_file != nil, "base parse")
	if old_file == nil {
		return
	}
	defer ast.destroy_file(old_file)
	state := Incremental_State{}
	state.session.file = old_file
	state.main_counts = capture_main_counts(old_file)
	state.rewriting.packages = make([]packages.Rewrite_Package, 2)
	defer delete(state.rewriting.packages)
	state.rewriting.packages[0].path = "/odin/core/runtime"
	state.rewriting.packages[0].file_aliases = make([]map[string]int, 1)
	state.rewriting.packages[1].path = "/odin/core/fmt"
	defer {
		delete(state.rewriting.packages[0].file_aliases)
		delete(state.rewriting.packages[0].aliases)
		delete(state.rewriting.aliases)
	}

	plan_check :: proc(t: ^testing.T, state: ^Incremental_State, name, text: string, want: bool, want_alias: string = "") {
		f := dep_guard_parse(text)
		testing.expectf(t, f != nil, "%s: parse", name)
		if f == nil {
			return
		}
		defer ast.destroy_file(f)
		plan, ok := incremental_plan_added_import(state, f)
		testing.expectf(t, ok == want, "%s: got %v want %v", name, ok, want)
		if ok && want_alias != "" {
			testing.expectf(t, plan.alias == want_alias, "%s: alias %q want %q", name, plan.alias, want_alias)
		}
	}
	// A second alias for the already-loaded fmt package.
	plan_check(t, &state, "new alias, loaded package", `package main

import "core:fmt"
import f "core:fmt"

main :: proc() {
	fmt.println("hi")
}
`, true, "f")
	// The package is not part of the session's load.
	plan_check(t, &state, "unloaded package", `package main

import "core:fmt"
import "core:strings"

main :: proc() {
	fmt.println("hi")
}
`, false)
	// Duplicate alias for the same package.
	plan_check(t, &state, "duplicate alias", `package main

import "core:fmt"
import "core:fmt"

main :: proc() {
	fmt.println("hi")
}
`, false)
	// Two added imports.
	plan_check(t, &state, "two added imports", `package main

import "core:fmt"
import f "core:fmt"
import r "core:runtime"

main :: proc() {
	fmt.println("hi")
}
`, false)
	// A removed import is not an addition (the reverse direction is not
	// served: code may still reference the removed alias).
	plan_check(t, &state, "removed import", `package main

main :: proc() {
	fmt.println("hi")
}
`, false)
	// The alias is registered into the rewriting tables the rewrite reads.
	plan, ok := Added_Import{}, false
	{
		f := dep_guard_parse(`package main

import "core:fmt"
import f "core:fmt"

main :: proc() {
	fmt.println("hi")
}
`)
		if f != nil {
			plan, ok = incremental_plan_added_import(&state, f)
			ast.destroy_file(f)
		}
	}
	if testing.expect(t, ok, "plan for registration") {
		incremental_register_import_alias(&state, plan)
		testing.expect_value(t, state.rewriting.packages[0].aliases["f"], 1)
		testing.expect_value(t, state.rewriting.packages[0].file_aliases[0]["f"], 1)
		testing.expect_value(t, state.rewriting.aliases["f"], 1)
	}
}

// The alias an added import introduces may only be mentioned inside the
// import itself and inside top-level procedure bodies: a mention in a
// declaration, a signature or a nested procedure would keep a checked tree
// that a fresh build would resolve differently.
@(test)
test_import_alias_confined :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, name, text: string, alias: string, import_pos: int, want: bool) {
		f := dep_guard_parse(text)
		testing.expectf(t, f != nil, "%s: parse", name)
		if f == nil {
			return
		}
		defer ast.destroy_file(f)
		got := incremental_import_alias_confined(text, f.procs, alias, import_pos)
		testing.expectf(t, got == want, "%s: got %v want %v", name, got, want)
	}
	// Position of the alias ident in `import f "core:fmt"`.
	pos_of :: proc(text: string) -> int {
		idx := 0
		for i in 0 ..< len(text) {
			if i + 7 <= len(text) && text[i:i + 7] == "import " && i + 9 <= len(text) && text[i + 7] == 'f' && text[i + 8] == ' ' {
				idx = i + 7
				break
			}
		}
		return idx
	}
	body_use := `package main

import "core:fmt"
import f "core:fmt"

main :: proc() {
	f.println("hi")
}
`
	check(t, "body use", body_use, "f", pos_of(body_use), true)
	global_use := `package main

import "core:fmt"
import f "core:fmt"

X := f.PI

main :: proc() {
	fmt.println("hi")
}
`
	check(t, "global decl use", global_use, "f", pos_of(global_use), false)
	sig_use := `package main

import "core:fmt"
import f "core:fmt"

main :: proc(x: f.Some_Type) {
	fmt.println("hi")
}
`
	check(t, "signature use", sig_use, "f", pos_of(sig_use), false)
	nested_use := `package main

import "core:fmt"
import f "core:fmt"

main :: proc() {
	inner :: proc() {
		f.println("inner")
	}
	inner()
}
`
	check(t, "nested proc use", nested_use, "f", pos_of(nested_use), false)
}

// An import path resolves to a loaded package only by a whole-path suffix
// match: a collection prefix is not resolvable in the daemon.
@(test)
test_import_path_matches_package :: proc(t: ^testing.T) {
	testing.expect(t, import_path_matches_package("core:fmt", "/odin/core/fmt"), "plain")
	testing.expect(t, import_path_matches_package("core:mem/virtual", "/odin/core/mem/virtual"), "nested")
	testing.expect(t, !import_path_matches_package("core:fmt", "/odin/core/fmtx"), "no partial segment")
	testing.expect(t, !import_path_matches_package("core:fmt", "/odin/core/fmtx"), "suffix must be whole")
	testing.expect(t, !import_path_matches_package("./fmt", "/odin/core/fmt"), "relative not modelled")
	testing.expect(t, !import_path_matches_package("core:fmt", ""), "empty path")
	testing.expect_value(t, effective_import_alias(ast.Import_Decl{path = "core:strings"}), "strings")
	testing.expect_value(t, effective_import_alias(ast.Import_Decl{alias = "s", path = "core:strings"}), "s")
	testing.expect_value(t, effective_import_alias(ast.Import_Decl{path = "core:mem/virtual"}), "virtual")
}

// A signature change resumes only when the default arguments are unchanged:
// a default expression's calls are part of the program's reachability, and the
// checked record rebuild takes the defaults from the declaration.
@(test)
test_sig_defaults_changed :: proc(t: ^testing.T) {
	parse := proc(text: string) -> ^ast.File { return dep_guard_parse(text) }
	if parse == nil { testing.fail(t); return }
	base := parse(`package main

f :: proc(a: int, b: int = 2) -> int {
	return a + b
}
`)
	if base == nil || len(base.procs) != 1 {
		testing.fail(t)
		return
	}
	unchanged := parse(`package main

f :: proc(a: int, b: int = 2) -> int {
	return a + b
}
`)
	renamed := parse(`package main

f :: proc(x: int, b: int = 2) -> int {
	return x + b
}
`)
	changed_value := parse(`package main

f :: proc(a: int, b: int = 3) -> int {
	return a + b
}
`)
	added := parse(`package main

f :: proc(a: int, b: int = 2, c: int = 4) -> int {
	return a + b + c
}
`)
	removed := parse(`package main

f :: proc(a: int, b: int) -> int {
	return a + b
}
`)
	if unchanged == nil || renamed == nil || changed_value == nil || added == nil || removed == nil {
		testing.fail(t)
		return
	}
	testing.expect(t, !sig_defaults_changed(&base.procs[0], &unchanged.procs[0]), "identical declaration")
	testing.expect(t, !sig_defaults_changed(&base.procs[0], &renamed.procs[0]), "renamed default-less parameter")
	testing.expect(t, sig_defaults_changed(&base.procs[0], &changed_value.procs[0]), "changed default value")
	testing.expect(t, sig_defaults_changed(&base.procs[0], &added.procs[0]), "added default")
	testing.expect(t, sig_defaults_changed(&base.procs[0], &removed.procs[0]), "removed default")
}

// The daemon's memory budget compares the process RSS with the serving-start
// baseline: a huge budget is never over, a zero budget is over once RSS grew,
// a negative limit disables the check, and an unreadable baseline (<= 0) or a
// failed RSS read can never retire the daemon.
@(test)
test_daemon_mem_budget :: proc(t: ^testing.T) {
	rss := process_rss_bytes()
	testing.expect(t, rss > 0, "this process's RSS is readable")
	if rss <= 0 {
		return
	}
	state := Incremental_State{mem_base = rss, mem_limit = 1 << 40}
	testing.expect(t, !incremental_daemon_over_budget(&state), "huge budget is not over")
	state = Incremental_State{mem_base = rss - 4 * 1024 * 1024, mem_limit = 0}
	testing.expect(t, incremental_daemon_over_budget(&state), "4 MB over a zero budget is over")
	state = Incremental_State{mem_base = rss - 4 * 1024 * 1024, mem_limit = 8 * 1024 * 1024}
	testing.expect(t, !incremental_daemon_over_budget(&state), "4 MB under an 8 MB budget is not over")
	state = Incremental_State{mem_base = rss - 4 * 1024 * 1024, mem_limit = -1}
	testing.expect(t, !incremental_daemon_over_budget(&state), "a negative limit disables the check")
	state = Incremental_State{mem_base = 0, mem_limit = 0}
	testing.expect(t, !incremental_daemon_over_budget(&state), "an unreadable baseline never retires")
}
