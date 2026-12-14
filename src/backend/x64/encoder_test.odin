package x64

import "core:testing"

@(private)
expect_code :: proc(t: ^testing.T, got: []u8, want: []u8) {
	if !testing.expect_value(t, len(got), len(want)) {
		return
	}
	for i in 0 ..< len(got) {
		if !testing.expect_value(t, got[i], want[i]) {
			return
		}
	}
}

@(test)
test_mov_imm32 :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 16)
	defer emitter_destroy(&e)

	mov_r32_imm32(&e, .RAX, 1)
	mov_r32_imm32(&e, .R8, 0x11223344)
	mov_r32_imm32(&e, .R15, 0)
	expect_code(t, e.code[:], []u8{
		0xB8, 0x01, 0x00, 0x00, 0x00,
		0x41, 0xB8, 0x44, 0x33, 0x22, 0x11,
		0x41, 0xBF, 0x00, 0x00, 0x00, 0x00,
	})
}

@(test)
test_mov_imm64 :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)

	mov_r64_imm64(&e, .RAX, 0x1122334455667788)
	mov_r64_imm64(&e, .R15, 1)
	expect_code(t, e.code[:], []u8{
		0x48, 0xB8, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
		0x49, 0xBF, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
	})
}

@(test)
test_mov_and_alu :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)

	mov_r64_r64(&e, .RAX, .RCX)
	mov_r64_r64(&e, .R8, .R15)
	mov_r32_r32(&e, .RDX, .R9)
	add_r64_r64(&e, .RAX, .RDX)
	sub_r64_r64(&e, .RDI, .RSI)
	and_r64_r64(&e, .R10, .R11)
	or_r64_r64(&e, .RAX, .RAX)
	xor_r64_r64(&e, .R8, .R8)
	xor_r32_r32(&e, .R8, .R8)
	cmp_r64_r64(&e, .RAX, .RBX)
	expect_code(t, e.code[:], []u8{
		0x48, 0x89, 0xC8,
		0x4D, 0x89, 0xF8,
		0x44, 0x89, 0xCA,
		0x48, 0x01, 0xD0,
		0x48, 0x29, 0xF7,
		0x4D, 0x21, 0xDA,
		0x48, 0x09, 0xC0,
		0x4D, 0x31, 0xC0,
		0x45, 0x31, 0xC0,
		0x48, 0x39, 0xD8,
	})
}

@(test)
test_stack_and_misc :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)

	push_r64(&e, .RAX)
	push_r64(&e, .R11)
	pop_r64(&e, .RBP)
	pop_r64(&e, .R12)
	syscall(&e)
	ret(&e)
	nop(&e)
	ud2(&e)
	expect_code(t, e.code[:], []u8{
		0x50,
		0x41, 0x53,
		0x5D,
		0x41, 0x5C,
		0x0F, 0x05,
		0xC3,
		0x90,
		0x0F, 0x0B,
	})
}

@(test)
test_patch_immediates :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)

	mov_r32_imm32(&e, .RSI, 0)
	patch_u32(&e, 1, 0x401000)
	mov_r64_imm64(&e, .RDI, 0)
	patch_u64(&e, 7, 0xAABBCCDDEEFF0011)
	expect_code(t, e.code[:], []u8{
		0xBE, 0x00, 0x10, 0x40, 0x00,
		0x48, 0xBF, 0x11, 0x00, 0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA,
	})
}

@(test)
test_memory_operands :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)

	mov_r64_m64(&e, .RAX, .RBP, -8)
	mov_m64_r64(&e, .RBP, -8, .RAX)
	mov_r64_m64(&e, .RAX, .RBP, -200)
	mov_r64_m64(&e, .RAX, .RSP, 0)
	mov_r64_m64(&e, .RAX, .R13, 0)
	mov_m64_r64(&e, .R12, 16, .R9)
	expect_code(t, e.code[:], []u8{
		0x48, 0x8B, 0x45, 0xF8,
		0x48, 0x89, 0x45, 0xF8,
		0x48, 0x8B, 0x85, 0x38, 0xFF, 0xFF, 0xFF,
		0x48, 0x8B, 0x04, 0x24,
		0x49, 0x8B, 0x45, 0x00,
		0x4D, 0x89, 0x4C, 0x24, 0x10,
	})
}

@(test)
test_codegen_ops :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)

	imul_r64_r64(&e, .RAX, .RCX)
	imul_r64_r64(&e, .R8, .R9)
	neg_r64(&e, .RAX)
	neg_r64(&e, .R8)
	idiv_r64(&e, .RCX)
	idiv_r64(&e, .R8)
	cqo(&e)
	sub_r64_imm32(&e, .RSP, 16)
	sub_r64_imm32(&e, .RSP, 200)
	expect_code(t, e.code[:], []u8{
		0x48, 0x0F, 0xAF, 0xC1,
		0x4D, 0x0F, 0xAF, 0xC1,
		0x48, 0xF7, 0xD8,
		0x49, 0xF7, 0xD8,
		0x48, 0xF7, 0xF9,
		0x49, 0xF7, 0xF8,
		0x48, 0x99,
		0x48, 0x83, 0xEC, 0x10,
		0x48, 0x81, 0xEC, 0xC8, 0x00, 0x00, 0x00,
	})
}

@(test)
test_control_flow_and_calls :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)

	call_off := call_rel32(&e)
	patch_u32(&e, call_off, 0x00000010)
	jmp_off := jmp_rel32(&e)
	patch_u32(&e, jmp_off, 0xFFFFFFF0)
	je_off := jcc_rel32(&e, .E)
	patch_u32(&e, je_off, 0x00000020)
	jne_off := jcc_rel32(&e, .NE)
	_ = jne_off
	expect_code(t, e.code[:], []u8{
		0xE8, 0x10, 0x00, 0x00, 0x00,
		0xE9, 0xF0, 0xFF, 0xFF, 0xFF,
		0x0F, 0x84, 0x20, 0x00, 0x00, 0x00,
		0x0F, 0x85, 0x00, 0x00, 0x00, 0x00,
	})
}

@(test)
test_compare_test_and_bool_materialization :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)

	test_r64_r64(&e, .RAX, .RAX)
	emit_bool_from_flags(&e, .L)
	emit_bool_from_flags(&e, .GE)
	add_r64_imm32(&e, .RSP, 8)
	add_r64_imm32(&e, .RSP, 200)
	sub_r64_imm32(&e, .RSP, 8)
	expect_code(t, e.code[:], []u8{
		0x48, 0x85, 0xC0,
		0x0F, 0x9C, 0xC0, 0x0F, 0xB6, 0xC0,
		0x0F, 0x9D, 0xC0, 0x0F, 0xB6, 0xC0,
		0x48, 0x83, 0xC4, 0x08,
		0x48, 0x81, 0xC4, 0xC8, 0x00, 0x00, 0x00,
		0x48, 0x83, 0xEC, 0x08,
	})
}

@(test)
test_lea_rip :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 16)
	defer emitter_destroy(&e)
	off := lea_rax_rip(&e)
	patch_u32(&e, off, 0xFFFFFFFC)
	expect_code(t, e.code[:], []u8{0x48, 0x8D, 0x05, 0xFC, 0xFF, 0xFF, 0xFF})
}

@(test)
test_rip_relative_mov :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)
	o1 := mov_r64_rip_m64(&e, .RAX)
	patch_u32(&e, o1, 0xFFFFFF00)
	o2 := mov_rip_m64_r64(&e, .RAX)
	patch_u32(&e, o2, 0x00000100)
	o3 := mov_r64_rip_m64(&e, .R8)
	patch_u32(&e, o3, 0)
	o4 := mov_rip_m64_r64(&e, .R9)
	patch_u32(&e, o4, 0)
	expect_code(t, e.code[:], []u8{
		0x48, 0x8B, 0x05, 0x00, 0xFF, 0xFF, 0xFF,
		0x48, 0x89, 0x05, 0x00, 0x01, 0x00, 0x00,
		0x4C, 0x8B, 0x05, 0x00, 0x00, 0x00, 0x00,
		0x4C, 0x89, 0x0D, 0x00, 0x00, 0x00, 0x00,
	})
}

@(test)
test_lea_local :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)
	lea_r64_m64(&e, .RAX, .RBP, -8)
	lea_r64_m64(&e, .R8, .RSP, 16)
	expect_code(t, e.code[:], []u8{0x48, 0x8D, 0x45, 0xF8, 0x4C, 0x8D, 0x44, 0x24, 0x10})
}

@(test)
test_sub_rsp_fixed :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 16)
	defer emitter_destroy(&e)
	off := sub_rsp_imm32_fixed(&e)
	patch_u32(&e, off, 128)
	expect_code(t, e.code[:], []u8{0x48, 0x81, 0xEC, 0x80, 0x00, 0x00, 0x00})
}

@(test)
test_byte_load_and_store :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)

	movzx_r32_m8(&e, .RAX, .RBP, -8)
	movzx_r32_m8(&e, .RDX, .R9, 0)
	mov_m8_r64(&e, .RCX, 0, .RAX)
	mov_m8_r64(&e, .RBP, -8, .RDI)
	mov_m8_r64(&e, .R8, 0, .R9)
	expect_code(t, e.code[:], []u8{
		0x0F, 0xB6, 0x45, 0xF8,
		0x41, 0x0F, 0xB6, 0x11,
		0x40, 0x88, 0x01,
		0x40, 0x88, 0x7D, 0xF8,
		0x45, 0x88, 0x08,
	})
}
