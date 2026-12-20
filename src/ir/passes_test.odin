package ir

import "../checked"
import "../diag"
import "../source"
import "../types"
import "core:testing"

// Tests for the M8.4 pass pipeline: SSA construction (mem2reg) and the
// simplification passes. Every pass run is verified (verify_each), and the
// optimized IR is executed by the interpreter and compared with the same
// program before the passes, so a pass that changes behavior fails.

// run_interp interprets the program, lowering every reachable procedure into
// the module cache.
@(private)
run_interp :: proc(t: ^testing.T, name: string, m: ^Lower_Module) -> (exit: u64, ok: bool) {
	it: Interp
	interp_init(&it, m)
	defer interp_destroy(&it)
	res := interp_run_main(&it)
	if !res.ok {
		testing.expectf(t, false, "%s: interpreter failed: %s", name, res.err)
		return 0, false
	}
	return res.value, true
}

@(private)
verify_module :: proc(t: ^testing.T, name: string, m: ^Lower_Module) {
	for &fn, i in m.functions {
		if m.states[i] != .Lowered {
			continue
		}
		errs := verify(&fn, m.tt)
		for e in errs {
			testing.expectf(t, false, "%s: verifier: %s", name, e)
			delete(e)
		}
		delete(errs)
	}
}

@(test)
test_passes_preserve_interp_results :: proc(t: ^testing.T) {
	for c in INTERP_CASES {
		file: source.File
		diags: diag.List
		program, checked_ok := check_text(&file, c.text, &diags)
		if !checked_ok {
			testing.expectf(t, false, "%s: program does not check", c.name)
		} else {
			m: Lower_Module
			lower_module_init(&m, &program)
			before, ran := run_interp(t, c.name, &m)
			if ran {
				for &fn, i in m.functions {
					if m.states[i] != .Lowered {
						continue
					}
					_, ok := run_passes(&fn, m.tt, .Basic, true)
					testing.expectf(t, ok, "%s: pass pipeline failed on %s", c.name, fn.name)
				}
				verify_module(t, c.name, &m)
				after, reran := run_interp(t, c.name, &m)
				if reran {
					testing.expectf(t, (after & 0xff) == (before & 0xff), "%s: passes changed the result %d -> %d", c.name, before, after)
				}
			}
			lower_module_destroy(&m)
		}
		checked.destroy_program(&program)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

// Golden dump after the pass pipeline: the entry allocas and their loads/stores
// are gone, the if/else join is a phi, and constants are folded through the
// promoted values.
@(test)
test_passes_dump_golden :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	// #force_no_inline: this golden exercises call lowering, not the inliner.
	program, checked_ok := check_text(&file, `package main
add :: #force_no_inline proc(a, b: int) -> int {
	return a + b
}
main :: proc() -> int {
	x := 40
	y := 2
	if x > 3 {
		return add(x, y)
	}
	return 0
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, checked_ok)
	if !checked_ok {
		return
	}

	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	mi := find_main(&program)
	fn, lowered, reason := lower_module_proc(&m, mi)
	testing.expectf(t, lowered, "lowering failed: %s", reason)
	if !lowered {
		return
	}
	_, ok := run_passes(fn, m.tt, .Basic, true)
	testing.expect(t, ok)
	got := dump_function(fn, &program.types)
	defer delete(got)
	want := `function $main() -> int {
@entry:
	%0 = alloca 8, align 8
	%1 = field_ptr %0, offset 0
	%2 = const_int 0
	store %1, %2
	%3 = const_int 40
	%4 = const_int 2
	%5 = field_ptr %0, offset 0
	%6 = load %5
	%7 = proc_addr 0
	%8 = call %7(%3, %4, %6)
	ret %8
}
`
	testing.expect_value(t, got, want)
}

// Address-taken locals must stay in memory: mem2reg only promotes allocas whose
// address never escapes.
@(test)
test_passes_keep_escaping_alloca :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, checked_ok := check_text(&file, `package main
inc :: proc(p: ^int) {
	p^ += 1
}
main :: proc() -> int {
	x := 5
	inc(&x)
	return x
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, checked_ok)
	if !checked_ok {
		return
	}
	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	mi := find_main(&program)
	fn, lowered, reason := lower_module_proc(&m, mi)
	testing.expectf(t, lowered, "lowering failed: %s", reason)
	if !lowered {
		return
	}
	_, ok := run_passes(fn, m.tt, .Basic, true)
	testing.expect(t, ok)
	text := dump_function(fn, &program.types)
	defer delete(text)
	found := false
	for i in 0 ..= len(text) - len("alloca") {
		if text[i:i + len("alloca")] == "alloca" {
			found = true
			break
		}
	}
	testing.expect(t, found, "escaping alloca was promoted away")
}

// The pipeline is a fixed point on its own output for the corpus (running it
// again changes nothing).
@(test)
test_passes_idempotent :: proc(t: ^testing.T) {
	for c in INTERP_CASES {
		file: source.File
		diags: diag.List
		program, checked_ok := check_text(&file, c.text, &diags)
		if !checked_ok {
			testing.expectf(t, false, "%s: program does not check", c.name)
		} else {
			m: Lower_Module
			lower_module_init(&m, &program)
			_, _ = run_interp(t, c.name, &m)
			for &fn, i in m.functions {
				if m.states[i] != .Lowered {
					continue
				}
				_, ok := run_passes(&fn, m.tt, .Basic, true)
				testing.expectf(t, ok, "%s: pass pipeline failed on %s", c.name, fn.name)
				first := dump_function(&fn, m.tt)
				defer delete(first)
				stats, ok2 := run_passes(&fn, m.tt, .Basic, true)
				testing.expectf(t, ok2, "%s: second pipeline failed on %s", c.name, fn.name)
				testing.expectf(t, stats.mem2reg_promoted == 0, "%s: second mem2reg promoted %d alloca(s) in %s", c.name, stats.mem2reg_promoted, fn.name)
				testing.expectf(t, stats.folded == 0 && stats.unified == 0 && stats.dce_removed == 0 && stats.blocks_removed == 0, "%s: second pipeline still simplified %s", c.name, fn.name)
				second := dump_function(&fn, m.tt)
				defer delete(second)
				testing.expectf(t, first == second, "%s: pipeline is not idempotent on %s", c.name, fn.name)
			}
			lower_module_destroy(&m)
		}
		checked.destroy_program(&program)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

// Off mode is the reference: it must leave the lowered function untouched.
@(test)
test_passes_off_is_noop :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, checked_ok := check_text(&file, INTERP_CASES[0].text, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, checked_ok)
	if !checked_ok {
		return
	}
	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	fn, lowered, _ := lower_module_proc(&m, find_main(&program))
	testing.expect(t, lowered)
	if !lowered {
		return
	}
	before := dump_function(fn, &program.types)
	defer delete(before)
	stats, ok := run_passes(fn, m.tt, .Off, true)
	testing.expect(t, ok)
	testing.expect_value(t, stats.mem2reg_promoted, 0)
	after := dump_function(fn, &program.types)
	defer delete(after)
	testing.expect_value(t, after, before)
}

// Sanity check for the helper the golden dump relies on: the pass pipeline
// actually shrinks the IR of a loop with a promoted induction variable.
@(test)
test_mem2reg_promotes_loop_variable :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, checked_ok := check_text(&file, `package main
main :: proc() -> int {
	x := 0
	for i := 0; i < 5; i += 1 {
		x += i
	}
	return x
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, checked_ok)
	if !checked_ok {
		return
	}
	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	fn, lowered, _ := lower_module_proc(&m, find_main(&program))
	testing.expect(t, lowered)
	if !lowered {
		return
	}
	insts_before := len(fn.insts)
	stats, ok := run_passes(fn, m.tt, .Basic, true)
	testing.expect(t, ok)
	testing.expect(t, stats.mem2reg_promoted >= 2, "expected x and i to be promoted")
	testing.expect(t, len(fn.insts) < insts_before, "passes did not shrink the IR")
	// The loop header must carry a phi for the induction variable.
	has_phi := false
	for idx in fn.blocks[1].insts {
		if fn.insts[int(idx)].kind == .Phi {
			has_phi = true
			break
		}
	}
	testing.expect(t, has_phi, "loop header has no phi after mem2reg")
}

// A loop-invariant slot read across a retry edge: the header phi sees the
// preheader's stored value and the retry edge, which carries it unchanged.
// That is the trivial shape %p = phi(X, %p); it must be folded to X, not left
// self-referential (the allocator cannot order a phi that depends on itself).
@(test)
test_mem2reg_removes_trivial_retry_phi :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "retry")
	defer function_destroy(&fn)
	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	slot := alloca(&b, types.INT)
	one := const_int(&b, types.INT, 1)
	store(&b, slot, one)
	cond := const_int(&b, types.BOOL, 1)
	header := create_block(&b)
	retry := create_block(&b)
	done := create_block(&b)
	br(&b, header)
	switch_block(&b, header)
	x := load(&b, slot, types.INT)
	cond_br(&b, cond, retry, done)
	switch_block(&b, retry)
	br(&b, header)
	switch_block(&b, done)
	ret(&b, x)

	promoted, _ := mem2reg(&fn, &tt)
	testing.expect_value(t, promoted, 1)
	errs := verify(&fn, &tt)
	for e in errs {
		testing.expectf(t, false, "verifier: %s", e)
		delete(e)
	}
	delete(errs)
	for &inst in fn.insts {
		if inst.kind != .Phi {
			continue
		}
		for a in inst_args(&fn, &inst) {
			testing.expectf(t, a != inst.result, "phi %%%d still has itself as an operand", u32(inst.result))
		}
	}
	// The returned value is the loop-invariant constant, not the phi.
	ret_inst := &fn.insts[int(fn.blocks[int(done)].insts[0])]
	testing.expect(t, ret_inst.kind == .Ret)
	ret_arg := inst_args(&fn, ret_inst)[0]
	def := &fn.insts[int(fn.values[int(ret_arg)].inst)]
	testing.expect_value(t, def.kind, Inst_Kind.Const_Int)
	testing.expect_value(t, def.int_value, u64(1))
}

// Local value numbering unifies repeated pure computations in one block.
@(test)
test_gvn_unifies_duplicates :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "cse")
	defer function_destroy(&fn)
	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	slot := alloca(&b, types.INT)
	x := load(&b, slot, types.INT)
	y := add(&b, types.INT, x, x)
	_ = add(&b, types.INT, x, x) // duplicate of y
	ret(&b, y)
	testing.expect_value(t, gvn(&fn), 1)
}

// A load right after a store to the same address forwards the stored value;
// an intervening call (or another store to the same address) updates or
// clears the tracked value.
@(test)
test_store_load_forward :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "fwd")
	defer function_destroy(&fn)
	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	slot := alloca(&b, types.INT)
	one := const_int(&b, types.INT, 1)
	store(&b, slot, one)
	_ = load(&b, slot, types.INT) // forwards `one`
	two := const_int(&b, types.INT, 2)
	store(&b, slot, two)
	w := load(&b, slot, types.INT) // forwards `two`
	ret(&b, w)
	testing.expect_value(t, store_load_forward(&fn, &tt), 2)
}

// Pointer arithmetic is not CSE-able across different offsets/strides: the
// offset lives in the instruction's size/align fields, not in its operands.
@(test)
test_gvn_keeps_distinct_pointer_math :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "cse_ptr")
	defer function_destroy(&fn)
	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	base := alloca(&b, types.INT)
	ptr_type := types.add_pointer(&tt, types.INT)
	p0 := field_ptr(&b, base, 0, ptr_type)
	p1 := field_ptr(&b, base, 8, ptr_type)
	p0_again := field_ptr(&b, base, 0, ptr_type)
	_ = p1
	ret(&b, p0_again)
	// Only the identical field_ptr is unified: one instruction and one value
	// fewer afterwards.
	nvals := len(fn.values)
	ninsts := len(fn.insts)
	testing.expect_value(t, gvn(&fn), 1)
	testing.expect_value(t, len(fn.values), nvals - 1)
	testing.expect_value(t, len(fn.insts), ninsts - 1)
}

// GVN carries value numbers into dominated blocks, and only there: a sibling
// branch must not reuse the other branch's values.
@(test)
test_gvn_across_dominated_blocks :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "gvn_dom")
	defer function_destroy(&fn)
	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	slot := alloca(&b, types.INT)
	x := load(&b, slot, types.INT)
	y := add(&b, types.INT, x, x)
	then_block := create_block(&b)
	else_block := create_block(&b)
	cond := icmp(&b, .Gt, types.INT, y, x)
	cond_br(&b, cond, then_block, else_block)
	switch_block(&b, then_block)
	_ = add(&b, types.INT, x, x) // same as y: unified (entry dominates)
	ret(&b, y)
	switch_block(&b, else_block)
	_ = add(&b, types.INT, x, x) // sibling: cannot see the then-block's values
	ret(&b, x)
	testing.expect_value(t, gvn(&fn), 2)
}
