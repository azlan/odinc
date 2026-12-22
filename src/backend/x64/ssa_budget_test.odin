package x64

import arena "../../arena"
import ast "../../ast"
import checked "../../checked"
import diag "../../diag"
import lexer2 "../../lexer2"
import parser2 "../../parser2"
import sema "../../sema"
import source "../../source"
import "core:testing"

// The SSA memory budget must be a function of the program, not of the heap
// layout the process happens to have: the frontend's arena footprint (which
// ODINC_PARSE_WORKERS changes) used to be charged against the budget, so the
// same program could get a different SSA/direct split - and different output
// bytes - depending on how much the frontend had allocated by codegen time.
// The plan now charges only memory the SSA backend itself requests, measured
// as arena byte deltas around its own work, so a plan run after any amount of
// pre-existing arena bytes makes exactly the same decisions.

@(private)
budget_check_text :: proc(file: ^source.File, text: string, diags: ^diag.List) -> (checked.Program, bool) {
	source.file_init(file, "test.odin", text)
	tokens := lexer2.lex_all(file, diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return {}, false
	}
	p2file := new(parser2.File)
	p2ok: bool
	p2file^, p2ok = parser2.parse_official(file, tokens, diags, false)
	if !p2ok {
		parser2.destroy_file(p2file)
		free(p2file)
		return {}, false
	}
	f, lowered := parser2.lower_file(p2file, file, diags, nil, 0, nil, nil, nil)
	parser2.destroy_file(p2file)
	free(p2file)
	if !lowered || f == nil {
		return {}, false
	}
	defer ast.destroy_file(f)
	return sema.check(f, diags)
}

// Several nontrivial procedures: the plan allocates IR and MIR for each, so a
// few hundred KB of budget crosses in the middle of the module.
@(private)
SSA_BUDGET_TEST_SRC :: `
package main

fib :: proc(n: int) -> int {
	if n < 2 {
		return n
	}
	return fib(n - 1) + fib(n - 2)
}

sum_loop :: proc(n: int) -> int {
	total := 0
	for i in 0 ..< n {
		total += i * 3 - 1
	}
	return total
}

strs :: proc(n: int) -> int {
	acc := 0
	for i in 0 ..< n {
		s := "abc"
		acc += len(s) + i
	}
	return acc
}

arr :: proc(n: int) -> int {
	a: [64]int
	for i in 0 ..< 64 {
		a[i] = i * n
	}
	t := 0
	for v in a {
		t += v
	}
	return t
}

main :: proc() {
	x := fib(10)
	x += sum_loop(20)
	x += strs(5)
	x += arr(3)
	_ = x
}
`

@(test)
test_ssa_plan_is_independent_of_heap_layout :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, ok := budget_check_text(&file, SSA_BUDGET_TEST_SRC, &diags)
	defer checked.destroy_program(&program)
	if !ok {
		for d in diags.items {
			testing.expectf(t, false, "check failed: %s", d.message)
		}
		return
	}

	ar := arena.make()
	defer arena.destroy(&ar)
	old_alloc := context.allocator
	context.allocator = arena.allocator(&ar)
	defer context.allocator = old_alloc

	budget := 64 * 1024

	// Warm-up plan: the compiler keeps process-global state (type-table
	// memos, shared arrays grown to their final capacity) that the first
	// measured plan would otherwise change for the second one. Planning the
	// same program once first (no budget: every procedure) leaves both
	// measured plans with identical state, so their costs compare exactly.
	mw: Module_Builder
	mw.program = &program
	ssa_state_init(&mw)
	ssa_plan(&mw)
	ssa_state_destroy(&mw)

	m1: Module_Builder
	m1.program = &program
	ssa_state_init(&m1)
	defer ssa_state_destroy(&m1)
	m1.ssa.mem_budget = budget
	ssa_plan(&m1)
	n := len(program.procs)
	first := make([]SSA_Proc_State, n)
	defer delete(first)
	copy(first, m1.ssa.proc_state)
	// The budget must actually have crossed (the last procedure is then never
	// planned), otherwise the comparison below is trivially equal.
	testing.expect(t, m1.ssa.owned > budget, "the test budget crossed in the plan")
	testing.expect(t, m1.ssa.proc_state[n - 1] == .Unknown, "the plan stopped before the last procedure")

	// Simulate a different heap layout: unrelated arena bytes that the
	// frontend (or any earlier phase) left behind.
	junk := make([]u8, 4 * 1024 * 1024)
	defer delete(junk)

	m2: Module_Builder
	m2.program = &program
	ssa_state_init(&m2)
	defer ssa_state_destroy(&m2)
	m2.ssa.mem_budget = budget
	ssa_plan(&m2)
	for i in 0 ..< n {
		testing.expectf(t, m2.ssa.proc_state[i] == first[i],
			"procedure %d (%s): plan changed with the heap layout", i, program.procs[i].name)
	}
	testing.expect_value(t, m2.ssa.owned, m1.ssa.owned)
}
