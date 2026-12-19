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

// The ALU encoder folds a spilled operand into the instruction's memory form.
// Adc/Sbb have no memory form in the fold switch, so folding them would drop
// the instruction: that is what happened for a 2-word add whose high-word
// first operand was spilled under linear scan (the carry was lost and the
// high word came out one too small). Only the linear scan turns spilled
// operands into Frame ones; the all-spilled reference keeps VRegs, which is
// why the bug was invisible there.
@(test)
test_alu_fold_plan_never_folds_adc_sbb :: proc(t: ^testing.T) {
	fold, swapped := alu_fold_plan(.Adc, .Frame, .GP)
	testing.expect(t, !fold)
	testing.expect(t, !swapped)
	fold, swapped = alu_fold_plan(.Adc, .GP, .Frame)
	testing.expect(t, !fold)
	testing.expect(t, !swapped)
	fold, swapped = alu_fold_plan(.Sbb, .Frame, .GP)
	testing.expect(t, !fold)
	testing.expect(t, !swapped)
	fold, _ = alu_fold_plan(.Sbb, .GP, .Frame)
	testing.expect(t, !fold)

	// Add still folds either spilled operand, swapping when only the first is.
	fold, swapped = alu_fold_plan(.Add, .Frame, .GP)
	testing.expect(t, fold)
	testing.expect(t, swapped)
	fold, swapped = alu_fold_plan(.Add, .GP, .Frame)
	testing.expect(t, fold)
	testing.expect(t, !swapped)
}
