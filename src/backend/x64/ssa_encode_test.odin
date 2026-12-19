package x64

import checked "../../checked"
import types "../../types"
import "core:testing"

// The Adc of a legalized 2-word add consumes the carry of the preceding Add.
// After allocation its first operand can be a Frame operand (a spilled value),
// and Adc is commutative, so the encoder's "swap and fold" path applies - but
// that path has no Adc memory form and used to drop the instruction entirely,
// turning `hi = a.hi + b.hi + carry` into `hi = b.hi`. The encoded sequence
// must contain a real `adc` (REX.W 0x11).
@(test)
test_encode_adc_keeps_instruction_with_spilled_first_operand :: proc(t: ^testing.T) {
	prog: checked.Program
	types.table_init(&prog.types)
	defer types.table_destroy(&prog.types)
	mb: Module_Builder
	mb.program = &prog

	fn: M_Function
	defer m_function_destroy(&fn)
	fn.tt = &prog.types
	fn.epilogue = m_new_label(&fn)

	lo := tv(&fn)
	carry_in := tv(&fn)
	acc := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(lo), imm = 0})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(carry_in), imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(lo), a = m_vreg(lo), b = m_vreg(carry_in)})
	m_emit(&fn, M_Instr{op = .Adc, type = types.INT, dst = m_vreg(acc), a = m_frame(-8), b = m_vreg(carry_in)})
	m_emit(&fn, M_Instr{op = .Adc, type = types.INT, dst = m_vreg(acc), a = m_frame(-16), b = m_frame(-24)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 16, .Spill)
	defer m_alloc_destroy(&alloc)
	encode_mir(&mb, &fn, &alloc)

	code := mb.e.code[:]
	has_adc := false
	for i in 0 ..< len(code) - 1 {
		if code[i] == 0x48 && code[i + 1] == 0x11 {
			has_adc = true
		}
	}
	testing.expect(t, has_adc, "the Adc with a spilled first operand must still encode an adc")
}
