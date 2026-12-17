package ir

import "core:testing"
import "../types"

@(test)
test_value_class :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)

	testing.expect_value(t, value_class(&tt, types.INT), Val_Class.Int)
	testing.expect_value(t, value_class(&tt, types.F64), Val_Class.Float)
	testing.expect_value(t, value_class(&tt, types.STRING), Val_Class.Pair_Int)
	testing.expect_value(t, value_class(&tt, types.INVALID), Val_Class.Invalid)
}

@(test)
test_builder_blocks_and_insts :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)

	fn: Function
	function_init(&fn, "add")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)

	entry := create_block(&b)
	switch_block(&b, entry)
	a := const_int(&b, types.INT, 1)
	c := const_int(&b, types.INT, 2)
	sum := add(&b, types.INT, a, c)
	pos := icmp(&b, .Gt, types.INT, sum, c)

	then_block := create_block(&b)
	else_block := create_block(&b)
	cond_br(&b, pos, then_block, else_block)

	switch_block(&b, then_block)
	ret(&b, sum)

	switch_block(&b, else_block)
	zero := const_int(&b, types.INT, 0)
	ret(&b, zero)

	testing.expect_value(t, len(fn.blocks), 3)
	testing.expect_value(t, len(fn.values), 5)

	// The entry block branches to both arms.
	testing.expect_value(t, len(fn.blocks[int(entry)].succs), 2)
	testing.expect_value(t, len(fn.blocks[int(then_block)].preds), 1)
	testing.expect_value(t, fn.blocks[int(then_block)].preds[0], entry)

	// Values point back at their defining instruction.
	testing.expect_value(t, fn.insts[int(fn.values[int(sum)].inst)].kind, Inst_Kind.Add)
	testing.expect_value(t, fn.values[int(pos)].class, Val_Class.Int)

	// Each block ends in a terminator.
	for block in fn.blocks {
		last := fn.insts[int(block.insts[len(block.insts) - 1])]
		testing.expect(t, is_terminator(last.kind))
	}

	// The ret in the then-block returns the sum.
	ret_idx := fn.blocks[int(then_block)].insts[len(fn.blocks[int(then_block)].insts) - 1]
	testing.expect_value(t, inst_args(&fn, &fn.insts[int(ret_idx)])[0], sum)
	_ = zero
}
