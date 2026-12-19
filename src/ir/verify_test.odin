package ir

import "../types"
import "core:strings"
import "core:testing"

@(private)
destroy_errors :: proc(errs: ^[dynamic]string) {
	for e in errs {
		delete(e)
	}
	delete(errs^)
}

@(private)
expect_error :: proc(t: ^testing.T, errs: [dynamic]string, needle: string) {
	for e in errs {
		if strings.contains(e, needle) {
			return
		}
	}
	testing.expectf(t, false, "missing verifier error containing %q (got %v)", needle, errs)
}

@(test)
test_verify_valid_branchy :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "branchy")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	cond := const_int(&b, types.BOOL, 1)
	then_bb := create_block(&b)
	else_bb := create_block(&b)
	join := create_block(&b)
	cond_br(&b, cond, then_bb, else_bb)
	switch_block(&b, then_bb)
	a := const_int(&b, types.INT, 10)
	br(&b, join)
	switch_block(&b, else_bb)
	c := const_int(&b, types.INT, 20)
	br(&b, join)
	switch_block(&b, join)
	merged := phi(&b, types.INT, []Value_ID{a, c}, []Block_ID{then_bb, else_bb})
	ret(&b, merged)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	testing.expectf(t, len(errs) == 0, "expected no errors, got %v", errs)
}

@(test)
test_verify_missing_terminator :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "noterm")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	switch_block(&b, create_block(&b))
	_ = const_int(&b, types.INT, 1)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "does not end with a terminator")
}

@(test)
test_verify_use_before_def :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "ubd")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	switch_block(&b, create_block(&b))
	_ = const_int(&b, types.INT, 1)
	// Use a value that is only defined afterwards.
	_ = binary(&b, .Add, types.INT, Value_ID(0), Value_ID(1))
	_ = const_int(&b, types.INT, 2)
	ret_void(&b)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "defined later in the same block")
}

@(test)
test_verify_non_dominating_use :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "nodom")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	cond := const_int(&b, types.BOOL, 1)
	then_bb := create_block(&b)
	else_bb := create_block(&b)
	join := create_block(&b)
	cond_br(&b, cond, then_bb, else_bb)
	switch_block(&b, then_bb)
	a := const_int(&b, types.INT, 10)
	br(&b, join)
	switch_block(&b, else_bb)
	br(&b, join)
	switch_block(&b, join)
	// `a` is defined only on the then path.
	ret(&b, a)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "does not dominate")
}

@(test)
test_verify_phi_arity_and_preds :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "badphi")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	cond := const_int(&b, types.BOOL, 1)
	then_bb := create_block(&b)
	else_bb := create_block(&b)
	join := create_block(&b)
	cond_br(&b, cond, then_bb, else_bb)
	switch_block(&b, then_bb)
	br(&b, join)
	switch_block(&b, else_bb)
	br(&b, join)
	switch_block(&b, join)
	// Two incoming values but the incoming-block list is wrong on purpose.
	_ = phi(&b, types.INT, []Value_ID{cond, cond}, []Block_ID{join, join})
	ret_void(&b)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "incoming 0 names @b3 but predecessor 0 is @b1")
}

@(test)
test_verify_type_mismatch :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "badtype")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	switch_block(&b, create_block(&b))
	slot := alloca(&b, types.F64)
	v := const_int(&b, types.INT, 1)
	store(&b, slot, v) // int into ^f64
	ret_void(&b)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "is not the pointee")
}

@(test)
test_verify_cond_br_condition_type :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "badcond")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	v := const_int(&b, types.INT, 1) // not bool
	a := create_block(&b)
	c := create_block(&b)
	cond_br(&b, v, a, c)
	switch_block(&b, a)
	ret_void(&b)
	switch_block(&b, c)
	ret_void(&b)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "must be bool")
}

@(test)
test_verify_bad_target_and_entry_pred :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "badtarget")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	br(&b, Block_ID(0)) // placeholder target, patched below
	// Corrupt the branch target to an out-of-range block.
	first_br := len(fn.insts) - 1
	fn.operands[int(fn.insts[first_br].args_start)] = Value_ID(99)
	// Jump back to entry: entry must not have predecessors.
	back := create_block(&b)
	switch_block(&b, back)
	br(&b, entry)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "out-of-range block")
	expect_error(t, errs, "entry block @b0 must not have predecessors")
}

@(test)
test_verify_ret_type_mismatch :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "badret")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	add_return_type(&b, types.INT)
	switch_block(&b, create_block(&b))
	v := const_float(&b, types.F64, 1.5)
	ret(&b, v)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "has type")
	expect_error(t, errs, "expected")
}

@(test)
test_verify_inst_after_terminator :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "afterterm")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	blk := create_block(&b)
	switch_block(&b, blk)
	ret_void(&b)
	_ = const_int(&b, types.INT, 1) // appended after the terminator

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	expect_error(t, errs, "instruction after terminator")
}

@(test)
test_verify_bit_set_pair_arithmetic :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "bitsetops")
	defer function_destroy(&fn)

	// A 128-bit bit set is a 16-byte pair: `+`/`-` are union/difference and
	// the bitwise operators apply word by word, so these are legal operands
	// even though Bit_Set is not an is_integer kind.
	bs := types.add_bit_set(&tt, types.INT, 128)
	b: Builder
	builder_init(&b, &tt, &fn)
	add_return_type(&b, bs)
	switch_block(&b, create_block(&b))
	a := add_param(&b, bs)
	c := add_param(&b, bs)
	u := add(&b, bs, a, c)
	d := binary(&b, .Sub, bs, u, a)
	x := binary(&b, .And, bs, u, d)
	ret(&b, x)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	testing.expectf(t, len(errs) == 0, "expected no errors, got %v", errs)
}

@(test)
test_verify_vec_shuffle_multi_source :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "vecshuf")
	defer function_destroy(&fn)

	v4 := types.add_simd(&tt, types.U32, 4)
	b: Builder
	builder_init(&b, &tt, &fn)
	add_return_type(&b, v4)
	switch_block(&b, create_block(&b))
	x := add_param(&b, v4)
	y := add_param(&b, v4)
	// The general lane form concatenates its sources: a two-source shuffle
	// is legal (the pshufd form is the one-source special case).
	shuffled := vec_shuffle_general(&b, v4, []Value_ID{x, y}, []u8{0, 5, 2, 7}, 4)
	ret(&b, shuffled)

	errs := verify(&fn, &tt)
	defer destroy_errors(&errs)
	testing.expectf(t, len(errs) == 0, "expected no errors, got %v", errs)
}
