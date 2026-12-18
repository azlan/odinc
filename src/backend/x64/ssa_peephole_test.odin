package x64

import ir "../../ir"
import types "../../types"
import "core:testing"

// Post-allocation peephole tests: the rewrites are local, so hand-built MIR
// plus the allocator's rewrite is enough to pin the exact transformations.

@(private)
count_op :: proc(fn: ^M_Function, op: M_Op) -> int {
	n := 0
	for &inst in fn.insts {
		if inst.op == op {
			n += 1
		}
	}
	return n
}

@(test)
test_peephole_cmp_setcc_test_jcc :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	x := tv(&fn)
	y := tv(&fn)
	b := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(x), imm = 1})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(y), imm = 2})
	m_emit(&fn, M_Instr{op = .Cmp, type = types.INT, a = m_vreg(x), b = m_vreg(y)})
	m_emit(&fn, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(b), op2 = u8(ir.Cmp_Pred.Lt)})
	m_emit(&fn, M_Instr{op = .Test, type = types.BOOL, a = m_vreg(b)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	testing.expect_value(t, count_op(&fn, .Test), 0)
	jccs := 0
	for &inst in fn.insts {
		if inst.op == .Jcc {
			jccs += 1
			testing.expect_value(t, inst.op2, u8(ir.Cmp_Pred.Lt))
		}
	}
	testing.expect_value(t, jccs, 1)
	testing.expect(t, alloc.peeps > 0)
}

@(test)
test_peephole_normalize_after_ext :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)

	fn: M_Function
	defer m_function_destroy(&fn)
	fn.tt = &tt
	s := tv(&fn)
	v := tv(&fn)
	w := tv(&fn)
	m_emit(&fn, M_Instr{op = .Ext, type = types.U32, type2 = types.U8, dst = m_vreg(v), a = m_vreg(s), op2 = 0})
	m_emit(&fn, M_Instr{op = .Normalize, type = types.U32, dst = m_vreg(w), a = m_vreg(v)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	testing.expect_value(t, count_op(&fn, .Normalize), 0)
	testing.expect(t, alloc.peeps > 0)
}

// A label can be entered from another predecessor, so the flags at the Test
// are not necessarily the ones the Cmp+Setcc on the linear path produced: the
// Test must stay.
@(test)
test_peephole_cmp_jcc_stops_at_label :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	x := tv(&fn)
	y := tv(&fn)
	b := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(x), imm = 1})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(y), imm = 2})
	m_emit(&fn, M_Instr{op = .Cmp, type = types.INT, a = m_vreg(x), b = m_vreg(y)})
	m_emit(&fn, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(b), op2 = u8(ir.Cmp_Pred.Lt)})
	m_emit(&fn, M_Instr{op = .Label, imm = 2})
	m_emit(&fn, M_Instr{op = .Test, type = types.BOOL, a = m_vreg(b)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	testing.expect_value(t, count_op(&fn, .Test), 1)
	for &inst in fn.insts {
		if inst.op == .Jcc {
			testing.expect_value(t, inst.op2, u8(ir.Cmp_Pred.Ne))
		}
	}
}

// A register's extension fact does not survive a label: another predecessor
// can reach it with a full-width value.
@(test)
test_peephole_normalize_stops_at_label :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)

	fn: M_Function
	defer m_function_destroy(&fn)
	fn.tt = &tt
	s := tv(&fn)
	v := tv(&fn)
	w := tv(&fn)
	m_emit(&fn, M_Instr{op = .Ext, type = types.U32, type2 = types.U8, dst = m_vreg(v), a = m_vreg(s), op2 = 0})
	m_emit(&fn, M_Instr{op = .Label, imm = 2})
	m_emit(&fn, M_Instr{op = .Normalize, type = types.U32, dst = m_vreg(w), a = m_vreg(v)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	testing.expect_value(t, count_op(&fn, .Normalize), 1)
	testing.expect_value(t, alloc.peeps, 0)
}

// Adc/Sbb consume the carry of the preceding Add/Sub and rewrite flags: a
// materialized compare cannot be fused across them.
@(test)
test_peephole_cmp_jcc_stops_at_adc :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	x := tv(&fn)
	y := tv(&fn)
	b := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(x), imm = 1})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(y), imm = 2})
	m_emit(&fn, M_Instr{op = .Cmp, type = types.INT, a = m_vreg(x), b = m_vreg(y)})
	m_emit(&fn, M_Instr{op = .Setcc, type = types.BOOL, dst = m_vreg(b), op2 = u8(ir.Cmp_Pred.Lt)})
	m_emit(&fn, M_Instr{op = .Adc, type = types.INT, dst = m_vreg(x), a = m_vreg(x), b = m_vreg(y)})
	m_emit(&fn, M_Instr{op = .Test, type = types.BOOL, a = m_vreg(b)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	testing.expect_value(t, count_op(&fn, .Test), 1)
	for &inst in fn.insts {
		if inst.op == .Jcc {
			testing.expect_value(t, inst.op2, u8(ir.Cmp_Pred.Ne))
		}
	}
}
