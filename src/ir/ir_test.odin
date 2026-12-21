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

@(test)
test_intrinsic_insts :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)

	fn: Function
	function_init(&fn, "intrinsics")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)

	buf := alloca_raw(&b, 32, 8)
	leaf := const_int(&b, types.U32, 0)
	subleaf := const_int(&b, types.U32, 0)
	cpuid(&b, leaf, subleaf, buf, 0)
	xgetbv(&b, leaf, buf, 0)

	fp := stack_addr(&b, types.RAWPTR, .Frame_Address, 0)
	sp := stack_addr(&b, types.RAWPTR, .Stack_Pointer, 0)
	ra := stack_addr(&b, types.RAWPTR, .Return_Address, 1)
	ara := stack_addr(&b, types.add_pointer(&tt, types.RAWPTR), .Address_Of_Return_Address, 0)
	cycles := read_cycle_counter(&b, types.I64)
	_ = sp
	_ = ra
	_ = ara
	slot := alloca(&b, types.I64)
	store(&b, slot, cycles)
	pslot := alloca(&b, types.RAWPTR)
	store(&b, pslot, fp)
	ret_void(&b)

	errs := verify(&fn, &tt)
	for e in errs {
		testing.expectf(t, false, "verifier: %s", e)
	}
	destroy_errors(&errs)

	text := dump_function(&fn, &tt)
	defer delete(text)
	testing.expect(t, index_of(text, "stack_addr") >= 0)
	testing.expect(t, index_of(text, "read_cycle_counter") >= 0)
	testing.expect(t, index_of(text, "cpuid") >= 0)
	testing.expect(t, index_of(text, "xgetbv") >= 0)
}

// Mem_Cmp by hand (M8.127): builder shape, verifier acceptance, dump text,
// and interpreter semantics over raw buffers — including the slice-shaped
// use (byte ranges over multi-word elements) that source-level []T ==
// cannot express in Odin.
@(test)
test_mem_cmp_insts :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)

	fn: Function
	function_init(&fn, "mem_cmp_shape")
	defer function_destroy(&fn)

	b: Builder
	builder_init(&b, &tt, &fn)
	entry := create_block(&b)
	switch_block(&b, entry)
	a_ptr := alloca_raw(&b, 32, 8)
	b_ptr := alloca_raw(&b, 32, 8)
	zero := const_int(&b, types.INT, 0)
	three := const_int(&b, types.INT, 3)
	lex := mem_cmp(&b, .Lex, 1, a_ptr, b_ptr, three, three)
	cs := mem_cmp(&b, .C_Str, 1, a_ptr, b_ptr, zero, zero)
	sum := binary(&b, .Add, types.INT, lex, cs)
	ret(&b, sum)

	errs := verify(&fn, &tt)
	for e in errs {
		testing.expectf(t, false, "verifier: %s", e)
	}
	destroy_errors(&errs)

	text := dump_function(&fn, &tt)
	defer delete(text)
	testing.expect(t, index_of(text, "mem_cmp") >= 0)

	// Interpreter semantics on byte buffers at fixed addresses.
	it: Interp
	it.memory = make([]u8, 4096)
	defer delete(it.memory)
	a_addr :: u64(128)
	b_addr :: u64(512)
	copy(it.memory[int(a_addr):int(a_addr) + 6], "foobar")
	copy(it.memory[int(b_addr):int(b_addr) + 6], "foobaz")
	lex_inst := Inst{kind = .Mem_Cmp, type = types.INT, op = u8(Mem_Cmp_Mode.Lex), size = 1}
	cs_inst := Inst{kind = .Mem_Cmp, type = types.INT, op = u8(Mem_Cmp_Mode.C_Str), size = 1}
	u16_inst := Inst{kind = .Mem_Cmp, type = types.INT, op = u8(Mem_Cmp_Mode.Lex), size = 2}
	cases := []struct {
		inst:           ^Inst,
		a, b, la, lb:   u64,
		want:           u64,
	}{
		{&lex_inst, a_addr, b_addr, 6, 6, ~u64(0)}, // 'r' < 'z' at the tail
		{&lex_inst, b_addr, a_addr, 6, 6, 1},
		{&lex_inst, a_addr, a_addr, 6, 6, 0},
		{&lex_inst, a_addr, b_addr, 3, 6, ~u64(0)}, // prefix: shorter first
		{&lex_inst, a_addr, b_addr, 6, 3, 1},
		{&lex_inst, a_addr, b_addr, 0, 0, 0},
		{&lex_inst, 0, 0, 0, 0, 0}, // nil data with zero lengths reads nothing
		{&cs_inst, a_addr, b_addr, 0, 0, ~u64(0)},
		{&cs_inst, 0, b_addr, 0, 0, ~u64(0)}, // nil sorts first
		{&cs_inst, a_addr, 0, 0, 0, 1},
		{&cs_inst, 0, 0, 0, 0, 0},
	}
	for c, i in cases {
		got, ok := interp_mem_cmp(&it, &fn, c.inst, c.a, c.b, c.la, c.lb)
		testing.expectf(t, ok, "case %d: interpreter failed", i)
		testing.expectf(t, got.i == c.want, "case %d: order %d, want %d", i, i64(got.i), i64(c.want))
	}
	// Two-byte units compare as whole units, not bytes: 0x0100 > 0x00FF
	// even though the first byte (little endian) is smaller.
	it.memory[int(a_addr)] = 0x00
	it.memory[int(a_addr) + 1] = 0x01
	it.memory[int(b_addr)] = 0xFF
	it.memory[int(b_addr) + 1] = 0x00
	got, ok := interp_mem_cmp(&it, &fn, &u16_inst, a_addr, b_addr, 1, 1)
	testing.expect(t, ok)
	testing.expect_value(t, got.i, u64(1))
}
