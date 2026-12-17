package ir

import "../types"
import "core:testing"

@(test)
test_dump_scalar_function :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "id")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	add_return_type(&b, types.INT)
	switch_block(&b, create_block(&b))
	p := add_param(&b, types.INT)
	slot := alloca(&b, types.INT)
	store(&b, slot, p)
	v := load(&b, slot, types.INT)
	ret(&b, v)

	got := dump_function(&fn, &tt)
	defer delete(got)
	want := `function $id(%0: int) -> int {
@entry:
	%1 = alloca 8, align 8
	store %1, %0
	%2 = load %1
	ret %2
}
`
	testing.expect_value(t, got, want)
}

@(test)
test_dump_branchy_function :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "branchy")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	add_return_type(&b, types.INT)
	entry := create_block(&b)
	switch_block(&b, entry)
	a := const_int(&b, types.INT, 1)
	c := const_int(&b, types.INT, 2)
	sum := add(&b, types.INT, a, c)
	pos := icmp(&b, .Gt, types.INT, sum, c)
	then_bb := create_block(&b)
	else_bb := create_block(&b)
	join := create_block(&b)
	cond_br(&b, pos, then_bb, else_bb)
	switch_block(&b, then_bb)
	br(&b, join)
	switch_block(&b, else_bb)
	br(&b, join)
	switch_block(&b, join)
	merged := phi(&b, types.INT, []Value_ID{sum, c}, []Block_ID{then_bb, else_bb})
	ret(&b, merged)

	got := dump_function(&fn, &tt)
	defer delete(got)
	want := `function $branchy() -> int {
@entry:
	%0 = const_int 1
	%1 = const_int 2
	%2 = add %0, %1
	%3 = icmp gt %2, %1
	cond_br %3, @b1, @b2
@b1:
	br @b3
@b2:
	br @b3
@b3:
	%4 = phi [@b1: %2, @b2: %1]
	ret %4
}
`
	testing.expect_value(t, got, want)
}

@(test)
test_dump_calls_and_conversions :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)
	fn: Function
	function_init(&fn, "calls")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	add_return_type(&b, types.F64)
	switch_block(&b, create_block(&b))
	i := const_int(&b, types.INT, 7)
	f := convert(&b, .SIToFP, types.F64, i)
	ptype := types.add_proc_type(&tt, []types.ID{types.F64}, []types.ID{types.F64}, false)
	callee := proc_addr(&b, ptype, 3)
	res := call(&b, callee, []Value_ID{f}, types.F64)
	ret(&b, res)

	got := dump_function(&fn, &tt)
	defer delete(got)
	want := `function $calls() -> f64 {
@entry:
	%0 = const_int 7
	%1 = sitofp %0
	%2 = proc_addr 3
	%3 = call %2(%1)
	ret %3
}
`
	testing.expect_value(t, got, want)
}
