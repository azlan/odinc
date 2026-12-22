package x64

import checked "../../checked"
import types "../../types"
import "core:testing"

// encode_probe encodes one integer ALU instruction with explicit operands (the
// allocator is bypassed: the operands are already concrete locations) and
// returns a copy of the emitted code. Caller deletes the result.
@(private)
encode_probe :: proc(op: M_Op, dst, a, b: M_Operand) -> []u8 {
	prog: checked.Program
	types.table_init(&prog.types)
	mb: Module_Builder
	mb.program = &prog
	fn: M_Function
	fn.tt = &prog.types
	fn.epilogue = m_new_label(&fn)
	_ = tv(&fn)
	_ = tv(&fn)
	_ = tv(&fn)
	m_emit(&fn, M_Instr{op = op, type = types.INT, dst = dst, a = a, b = b})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc: M_Alloc
	alloc.slots = make([]i32, len(fn.vregs))
	encode_mir(&mb, &fn, &alloc)
	out := make([]u8, len(mb.e.code))
	copy(out, mb.e.code[:])
	delete(mb.e.code)
	delete(alloc.slots)
	m_function_destroy(&fn)
	types.table_destroy(&prog.types)
	return out
}

// The f16 conversion helpers are shared with the direct emitter; their
// internal jumps must be patched before the bytes are used.
@(test)
test_encode_f16_bit_helpers :: proc(t: ^testing.T) {
	to_f32 := encode_probe(.F16_To_F32_Bits, m_gp(.RAX), m_gp(.RCX), {})
	defer delete(to_f32)
	// The first instruction masks the half: and rax, 0xFFFF (the accumulator
	// short form, since the immediate does not fit imm8).
	testing.expectf(t, code_contains(to_f32, []u8{0x48, 0x25, 0xFF, 0xFF, 0x00, 0x00}), "code: %x", to_f32)

	to_f16 := encode_probe(.F32_To_F16_Bits, m_gp(.RAX), m_gp(.RCX), {})
	defer delete(to_f16)
	// The mantissa extraction: and r10, 0x7FFFFF.
	testing.expectf(t, code_contains(to_f16, []u8{0x49, 0x81, 0xE2, 0xFF, 0xFF, 0x7F, 0x00}), "code: %x", to_f16)
}

// code_contains reports whether the byte sequence `form` occurs in `code`.
@(private)
code_contains :: proc(code, form: []u8) -> bool {
	if len(form) == 0 || len(code) < len(form) {
		return false
	}
	for i in 0 ..= len(code) - len(form) {
		match := true
		for k in 0 ..< len(form) {
			if code[i + k] != form[k] {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

// The two-word add/sub legalization emits Add then Adc. After allocation the
// first operand can be a Frame operand, and Adc is commutative, so the
// encoder's swap-and-fold path applies - but that path has no Adc form, so the
// instruction used to be dropped entirely: hi = a.hi + b.hi + carry became
// hi = b.hi. The encoded sequence must contain a real adc (REX.W 0x11).
@(test)
test_encode_adc_keeps_instruction_with_spilled_first_operand :: proc(t: ^testing.T) {
	for b in ([2]M_Operand{m_gp(.RCX), m_frame(-16)}) {
		code := encode_probe(.Adc, m_gp(.RAX), m_frame(-8), b)
		defer delete(code)
		testing.expect(t, code_contains(code, []u8{0x48, 0x11}), "the Adc with a spilled first operand must still encode an adc")
	}
	// The low word's carry must still be consumed when the destination is a
	// spilled slot rather than a register.
	code := encode_probe(.Adc, m_frame(-32), m_frame(-8), m_gp(.RCX))
	defer delete(code)
	testing.expect(t, code_contains(code, []u8{0x48, 0x11}), "the Adc with a spilled destination must still encode an adc")
}

// Every commutative ALU kind may take the swap-and-fold path when its first
// operand is a Frame operand, so every one of them must still emit its
// operation. This is the systematic guard for the Adc bug class: a kind added
// to the commutative set without a matching fold form fails here.
@(test)
test_commutative_alu_kinds_with_spilled_first_operand_still_operate :: proc(t: ^testing.T) {
	Cases :: struct {
		name:  string,
		op:    M_Op,
		forms: [][2]u8, // accepted opcode bytes (register and memory forms)
	}
	cases := []Cases{
		{"add", .Add, {{0x48, 0x01}, {0x48, 0x03}}},
		{"adc", .Adc, {{0x48, 0x11}}},
		{"and", .And, {{0x48, 0x21}, {0x48, 0x23}}},
		{"or", .Or, {{0x48, 0x09}, {0x48, 0x0b}}},
		{"xor", .Xor, {{0x48, 0x31}, {0x48, 0x33}}},
		{"imul", .IMul, {{0x0f, 0xaf}}},
	}
	for c in cases {
		code := encode_probe(c.op, m_gp(.RAX), m_frame(-8), m_gp(.RCX))
		defer delete(code)
		found := false
		for &form in c.forms {
			if code_contains(code, form[:]) {
				found = true
				break
			}
		}
		testing.expectf(t, found, "%s: the operation is missing from the encoding of a spilled-first-operand instruction", c.name)
	}
}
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

// The machine-state MIR ops encode the direct emitter's sequences: int3,
// rdtsc with the edx:eax halves combined, and the stack/frame address reads.
@(test)
test_encode_machine_state_ops :: proc(t: ^testing.T) {
	int3 := encode_probe(.Int3, {}, {}, {})
	defer delete(int3)
	testing.expectf(t, code_contains(int3, []u8{0xCC}), "int3 code: %x", int3)

	tsc := encode_probe(.Rdtsc, m_gp(.RAX), {}, {})
	defer delete(tsc)
	// rdtsc, then the high half shifted and combined into rax.
	testing.expectf(t, code_contains(tsc, []u8{0x0F, 0x31}), "rdtsc missing: %x", tsc)
	testing.expectf(t, code_contains(tsc, []u8{0x48, 0xC1, 0xE2, 0x20}), "edx shift missing: %x", tsc) // shl rdx, 32
	testing.expectf(t, code_contains(tsc, []u8{0x48, 0x09, 0xD0}), "combine missing: %x", tsc) // or rax, rdx

	// Stack pointer form: mov rax, rsp (the destination is rax, so the final
	// store is a no-op).
	sp := encode_probe(.Stack_Addr, m_gp(.RAX), {}, {})
	defer delete(sp)
	testing.expectf(t, code_contains(sp, []u8{0x48, 0x89, 0xE0}), "mov rax, rsp missing: %x", sp)
}
