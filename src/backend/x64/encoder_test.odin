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

	// A small non-negative constant stages through the stack (push imm8; pop
	// reg): 3 bytes for a low register, 4 for an extended one, against 5-6.
	mov_r32_imm32(&e, .RAX, 1)
	mov_r32_imm32(&e, .R8, 0x11223344)
	mov_r32_imm32(&e, .R15, 0)
	// 128 no longer fits the sign-extending push imm8 (it would pop 0x80 as
	// -128), and RSP is never staged over.
	mov_r32_imm32(&e, .RCX, 128)
	mov_r32_imm32(&e, .RSP, 0)
	expect_code(t, e.code[:], []u8{
		0x6A, 0x01, 0x58,
		0x41, 0xB8, 0x44, 0x33, 0x22, 0x11,
		0x6A, 0x00, 0x41, 0x5F,
		0xB9, 0x80, 0x00, 0x00, 0x00,
		0xBC, 0x00, 0x00, 0x00, 0x00,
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
		0x6A, 0x01, 0x41, 0x5F,
	})
}

@(test)
test_mov_imm_shortest :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)

	// u32 values zero-extend through the 32-bit form.
	mov_r64_imm64(&e, .RAX, 1)
	mov_r64_imm64(&e, .R8, 0xFFFF_FFFF)
	// A value that only fits as a sign-extended imm32 uses the 64-bit form.
	mov_r64_imm64(&e, .RDX, 0xFFFF_FFFF_FFFF_FFFF)
	expect_code(t, e.code[:], []u8{
		0x6A, 0x01, 0x58,
		0x41, 0xB8, 0xFF, 0xFF, 0xFF, 0xFF,
		0x48, 0xC7, 0xC2, 0xFF, 0xFF, 0xFF, 0xFF,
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

	mov_r32_imm32(&e, .RSI, 0x100)
	patch_u32(&e, 1, 0x401000)
	mov_r64_imm64(&e, .RDI, 0xAABBCCDDEEFF0011)
	patch_u64(&e, 7, 0x1122334455667788)
	expect_code(t, e.code[:], []u8{
		0xBE, 0x00, 0x10, 0x40, 0x00,
		0x48, 0xBF, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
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
test_alu_imm_short_forms :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)

	// A negative imm32 that fits i8 takes the sign-extended imm8 form.
	sub_r64_imm32(&e, .RSP, 8)
	sub_r64_imm32(&e, .RSP, 0xFFFF_FFF8) // -8
	// RAX uses the accumulator short form for imm32 (one byte shorter).
	add_r64_imm32(&e, .RAX, 200)
	add_r64_imm32(&e, .RAX, 8)
	add_r64_imm32(&e, .RCX, 200)
	// cmp reg, 0 is `test reg, reg` (identical flags for every consumer;
	// only AF differs, and nothing outside BCD adjusts reads it). The REX
	// bits must extend both fields for r8-r15.
	cmp_r64_imm32(&e, .RAX, 0)
	cmp_r64_imm32(&e, .R10, 0)
	expect_code(t, e.code[:], []u8{
		0x48, 0x83, 0xEC, 0x08,
		0x48, 0x83, 0xEC, 0xF8,
		0x48, 0x05, 0xC8, 0x00, 0x00, 0x00,
		0x48, 0x83, 0xC0, 0x08,
		0x48, 0x81, 0xC1, 0xC8, 0x00, 0x00, 0x00,
		0x48, 0x85, 0xC0,
		0x4D, 0x85, 0xD2,
	})
}

@(test)
test_lea_rip :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 16)
	defer emitter_destroy(&e)
	// Fixed-address output: the 32-bit form computes the same address and
	// zero-extends it, without REX.W.
	off := lea_rax_rip(&e)
	patch_u32(&e, off, 0xFFFFFFFC)
	expect_code(t, e.code[:], []u8{0x8D, 0x05, 0xFC, 0xFF, 0xFF, 0xFF})
}

@(test)
test_lea_rip_pic :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 16)
	defer emitter_destroy(&e)
	// A shared object is loaded anywhere: the full 64-bit lea stays.
	e.pic = true
	off := lea_reg_rip(&e, .R8)
	patch_u32(&e, off, 0xFFFFFFFC)
	expect_code(t, e.code[:], []u8{0x4C, 0x8D, 0x05, 0xFC, 0xFF, 0xFF, 0xFF})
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
test_reload_arena_base :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 16)
	defer emitter_destroy(&e)

	// No arena: nothing to reload.
	reload_arena_base(&e)
	testing.expect_value(t, len(e.code), 0)

	// With the arena active the reload targets [rbp + disp32] with the arena
	// displacement. It must stay raw: the arena rebase would rewrite the
	// access onto R15 itself and turn the reload into a no-op.
	e.arena_top = 0x150
	reload_arena_base(&e)
	expect_code(t, e.code[:], []u8{
		0x4C, 0x8D, 0xBD, 0x30, 0xFE, 0xFF, 0xFF, // lea r15, [rbp - 0x1D0]
	})

	// A regular arena access still rebases onto R15.
	resize(&e.code, 0)
	mov_r64_m64(&e, .RAX, .RBP, -0x158)
	expect_code(t, e.code[:], []u8{
		0x49, 0x8B, 0x47, 0x78, // mov rax, [r15 + 0x78]
	})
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
		0x88, 0x01,
		0x40, 0x88, 0x7D, 0xF8,
		0x45, 0x88, 0x08,
	})
}

@(test)
test_fixed_width_load_store_and_extensions :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)

	movsx_r64_r8(&e, .RAX, .RCX)
	movsx_r64_r8(&e, .R10, .R9)
	movsx_r64_r16(&e, .RAX, .RCX)
	movzx_r64_r8(&e, .RAX, .RCX)
	// Byte source registers 4-7 (spl/bpl/sil/dil) require a REX prefix; AL
	// and the extended registers do not (R8+ still needs its REX bit).
	movzx_r64_r8(&e, .RAX, .RSP)
	movzx_r64_r8(&e, .R8, .RAX)
	movzx_r64_r16(&e, .RAX, .RCX)
	movsxd_r64_r32(&e, .RAX, .RCX)
	movsxd_r64_r32(&e, .R8, .R9)
	movsx_r64_m8(&e, .RAX, .RBP, -8)
	movsx_r64_m8(&e, .R9, .R12, 16)
	movzx_r64_m8(&e, .RAX, .RBP, -8)
	movsx_r64_m16(&e, .RAX, .RBX, 0)
	movzx_r64_m16(&e, .RAX, .RBP, -8)
	mov_r32_m32(&e, .RAX, .RBP, -8)
	movsxd_r64_m32(&e, .RAX, .RBP, -8)
	mov_m16_r64(&e, .RBP, -8, .RAX)
	mov_m16_r64(&e, .R12, 16, .R8)
	mov_m32_r64(&e, .RBP, -8, .RAX)
	mov_m32_r64(&e, .R12, 16, .R9)
	div_r64(&e, .RCX)
	div_r64(&e, .R8)
	shr_r64_imm8(&e, .RAX, 1)
	shr_r64_imm8(&e, .R8, 3)
	expect_code(t, e.code[:], []u8{
		0x48, 0x0F, 0xBE, 0xC1,
		0x4D, 0x0F, 0xBE, 0xD1,
		0x48, 0x0F, 0xBF, 0xC1,
		0x0F, 0xB6, 0xC1,
		0x40, 0x0F, 0xB6, 0xC4,
		0x44, 0x0F, 0xB6, 0xC0,
		0x0F, 0xB7, 0xC1,
		0x48, 0x63, 0xC1,
		0x4D, 0x63, 0xC1,
		0x48, 0x0F, 0xBE, 0x45, 0xF8,
		0x4D, 0x0F, 0xBE, 0x4C, 0x24, 0x10,
		0x0F, 0xB6, 0x45, 0xF8,
		0x48, 0x0F, 0xBF, 0x03,
		0x0F, 0xB7, 0x45, 0xF8,
		0x8B, 0x45, 0xF8,
		0x48, 0x63, 0x45, 0xF8,
		0x66, 0x89, 0x45, 0xF8,
		0x66, 0x45, 0x89, 0x44, 0x24, 0x10,
		0x89, 0x45, 0xF8,
		0x45, 0x89, 0x4C, 0x24, 0x10,
		0x48, 0xF7, 0xF1,
		0x49, 0xF7, 0xF0,
		0x48, 0xC1, 0xE8, 0x01,
		0x49, 0xC1, 0xE8, 0x03,
	})
}

@(test)
test_sse_scalar_arithmetic :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)

	addsd_xmm_xmm(&e, .XMM0, .XMM0)
	subsd_xmm_xmm(&e, .XMM1, .XMM2)
	mulsd_xmm_xmm(&e, .XMM3, .XMM10)
	divsd_xmm_xmm(&e, .XMM11, .XMM15)
	addsd_xmm_xmm(&e, .XMM8, .XMM9)
	addss_xmm_xmm(&e, .XMM4, .XMM5)
	subss_xmm_xmm(&e, .XMM12, .XMM1)
	mulss_xmm_xmm(&e, .XMM2, .XMM13)
	addss_xmm_xmm(&e, .XMM15, .XMM8)
	divss_xmm_xmm(&e, .XMM14, .XMM7)
	expect_code(t, e.code[:], []u8{
		0xF2, 0x0F, 0x58, 0xC0,
		0xF2, 0x0F, 0x5C, 0xCA,
		0xF2, 0x41, 0x0F, 0x59, 0xDA,
		0xF2, 0x45, 0x0F, 0x5E, 0xDF,
		0xF2, 0x45, 0x0F, 0x58, 0xC1,
		0xF3, 0x0F, 0x58, 0xE5,
		0xF3, 0x44, 0x0F, 0x5C, 0xE1,
		0xF3, 0x41, 0x0F, 0x59, 0xD5,
		0xF3, 0x45, 0x0F, 0x58, 0xF8,
		0xF3, 0x44, 0x0F, 0x5E, 0xF7,
	})
}

@(test)
test_sse_scalar_memory :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)

	movsd_xmm_m64(&e, .XMM0, .RBP, -8)
	movsd_xmm_m64(&e, .XMM8, .R12, 16)
	movsd_m64_xmm(&e, .R13, 0, .XMM9)
	movsd_m64_xmm(&e, .RBX, -200, .XMM3)
	movss_xmm_m32(&e, .XMM1, .RSP, 0)
	movss_xmm_m32(&e, .XMM15, .R8, 127)
	movss_m32_xmm(&e, .RBP, 8, .XMM10)
	expect_code(t, e.code[:], []u8{
		0xF2, 0x0F, 0x10, 0x45, 0xF8,
		0xF2, 0x45, 0x0F, 0x10, 0x44, 0x24, 0x10,
		0xF2, 0x45, 0x0F, 0x11, 0x4D, 0x00,
		0xF2, 0x0F, 0x11, 0x9B, 0x38, 0xFF, 0xFF, 0xFF,
		0xF3, 0x0F, 0x10, 0x0C, 0x24,
		0xF3, 0x45, 0x0F, 0x10, 0x78, 0x7F,
		0xF3, 0x44, 0x0F, 0x11, 0x55, 0x08,
	})
}

@(test)
test_fma_vex :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)

	vfmadd213sd_xmm(&e, .XMM0, .XMM1, .XMM2)
	vfmadd213ss_xmm(&e, .XMM0, .XMM1, .XMM2)
	vfmadd213sd_xmm(&e, .XMM8, .XMM9, .XMM10)
	expect_code(t, e.code[:], []u8{
		0xC4, 0xE2, 0xF1, 0xA9, 0xC2,
		0xC4, 0xE2, 0x71, 0xA9, 0xC2,
		0xC4, 0x42, 0xB1, 0xA9, 0xC2,
	})
}

@(test)
test_sse_movq_movd :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)

	movq_r64_xmm(&e, .RAX, .XMM0)
	movq_r64_xmm(&e, .R9, .XMM12)
	movq_xmm_r64(&e, .XMM0, .RAX)
	movq_xmm_r64(&e, .XMM15, .R10)
	movd_r32_xmm(&e, .RAX, .XMM0)
	movd_r32_xmm(&e, .R8, .XMM9)
	movd_r32_xmm(&e, .R9, .XMM15)
	movd_xmm_r32(&e, .XMM0, .RAX)
	movd_xmm_r32(&e, .XMM13, .R12)
	expect_code(t, e.code[:], []u8{
		0x66, 0x48, 0x0F, 0x7E, 0xC0,
		0x66, 0x4D, 0x0F, 0x7E, 0xE1,
		0x66, 0x48, 0x0F, 0x6E, 0xC0,
		0x66, 0x4D, 0x0F, 0x6E, 0xFA,
		0x66, 0x0F, 0x7E, 0xC0,
		0x66, 0x45, 0x0F, 0x7E, 0xC8,
		0x66, 0x45, 0x0F, 0x7E, 0xF9,
		0x66, 0x0F, 0x6E, 0xC0,
		0x66, 0x45, 0x0F, 0x6E, 0xEC,
	})
}

@(test)
test_sse_conversions_and_compare :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)

	ucomisd_xmm_xmm(&e, .XMM0, .XMM1)
	ucomisd_xmm_xmm(&e, .XMM9, .XMM2)
	ucomiss_xmm_xmm(&e, .XMM0, .XMM1)
	ucomiss_xmm_xmm(&e, .XMM3, .XMM12)
	cvtsi2sd_xmm_r64(&e, .XMM0, .RAX)
	cvtsi2sd_xmm_r64(&e, .XMM14, .R11)
	cvtsi2ss_xmm_r64(&e, .XMM1, .RCX)
	cvtsi2ss_xmm_r64(&e, .XMM8, .R15)
	cvttsd2si_r64_xmm(&e, .RAX, .XMM0)
	cvttsd2si_r64_xmm(&e, .R10, .XMM14)
	cvttss2si_r64_xmm(&e, .RCX, .XMM7)
	cvttss2si_r64_xmm(&e, .R15, .XMM8)
	cvtsd2si_r64_xmm(&e, .RAX, .XMM0)
	cvtss2si_r64_xmm(&e, .RCX, .XMM7)
	cvtss2si_r64_xmm(&e, .R15, .XMM8)
	expect_code(t, e.code[:], []u8{
		0x66, 0x0F, 0x2E, 0xC1,
		0x66, 0x44, 0x0F, 0x2E, 0xCA,
		0x0F, 0x2E, 0xC1,
		0x41, 0x0F, 0x2E, 0xDC,
		0xF2, 0x48, 0x0F, 0x2A, 0xC0,
		0xF2, 0x4D, 0x0F, 0x2A, 0xF3,
		0xF3, 0x48, 0x0F, 0x2A, 0xC9,
		0xF3, 0x4D, 0x0F, 0x2A, 0xC7,
		0xF2, 0x48, 0x0F, 0x2C, 0xC0,
		0xF2, 0x4D, 0x0F, 0x2C, 0xD6,
		0xF3, 0x48, 0x0F, 0x2C, 0xCF,
		0xF3, 0x4D, 0x0F, 0x2C, 0xF8,
		0xF2, 0x48, 0x0F, 0x2D, 0xC0,
		0xF3, 0x48, 0x0F, 0x2D, 0xCF,
		0xF3, 0x4D, 0x0F, 0x2D, 0xF8,
	})
}

@(test)
test_sse_xor_and_extended_conditions :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)

	xorpd_xmm_xmm(&e, .XMM0, .XMM0)
	xorpd_xmm_xmm(&e, .XMM10, .XMM3)
	xorps_xmm_xmm(&e, .XMM0, .XMM0)
	xorps_xmm_xmm(&e, .XMM5, .XMM13)
	emit_bool_from_flags(&e, .B)
	emit_bool_from_flags(&e, .AE)
	emit_bool_from_flags(&e, .BE)
	emit_bool_from_flags(&e, .A)
	emit_bool_from_flags(&e, .P)
	emit_bool_from_flags(&e, .NP)
	_ = jcc_rel32(&e, .B)
	_ = jcc_rel32(&e, .BE)
	expect_code(t, e.code[:], []u8{
		0x66, 0x0F, 0x57, 0xC0,
		0x66, 0x44, 0x0F, 0x57, 0xD3,
		0x0F, 0x57, 0xC0,
		0x41, 0x0F, 0x57, 0xED,
		0x0F, 0x92, 0xC0, 0x0F, 0xB6, 0xC0,
		0x0F, 0x93, 0xC0, 0x0F, 0xB6, 0xC0,
		0x0F, 0x96, 0xC0, 0x0F, 0xB6, 0xC0,
		0x0F, 0x97, 0xC0, 0x0F, 0xB6, 0xC0,
		0x0F, 0x9A, 0xC0, 0x0F, 0xB6, 0xC0,
		0x0F, 0x9B, 0xC0, 0x0F, 0xB6, 0xC0,
		0x0F, 0x82, 0x00, 0x00, 0x00, 0x00,
		0x0F, 0x86, 0x00, 0x00, 0x00, 0x00,
	})
}

@(test)
test_sse_variadic_float_conversions :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)

	cvtss2sd_xmm_xmm(&e, .XMM0, .XMM0)
	cvtss2sd_xmm_xmm(&e, .XMM1, .XMM2)
	cvtss2sd_xmm_xmm(&e, .XMM8, .XMM9)
	cvtsd2ss_xmm_xmm(&e, .XMM0, .XMM1)
	cvtsd2ss_xmm_xmm(&e, .XMM15, .XMM9)
	expect_code(t, e.code[:], []u8{
		0xF3, 0x0F, 0x5A, 0xC0,
		0xF3, 0x0F, 0x5A, 0xCA,
		0xF3, 0x45, 0x0F, 0x5A, 0xC1,
		0xF2, 0x0F, 0x5A, 0xC1,
		0xF2, 0x45, 0x0F, 0x5A, 0xF9,
	})
}

@(test)
test_mov_peephole_store_load :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	// Store then reload into the same register: the load is dropped.
	mov_m64_r64(&e, .RBP, -16, .RAX)
	mov_r64_m64(&e, .RAX, .RBP, -16)
	// Store then reload into another register: the load becomes a reg move.
	mov_m64_r64(&e, .RBP, -24, .RCX)
	mov_r64_m64(&e, .RDX, .RBP, -24)
	// Load then store of the same register: the store is dropped.
	mov_r64_m64(&e, .R9, .RBP, -32)
	mov_m64_r64(&e, .RBP, -32, .R9)
	// A self-mov is dropped.
	mov_r64_r64(&e, .R8, .R8)
	// A non-mov breaks the fusion chain, but not the value cache: the load of
	// -24 into rcx is still dropped (rcx holds the slot's value).
	mov_r64_r64(&e, .R10, .R11)
	mov_r64_m64(&e, .RCX, .RBP, -24)
	// peep_invalidate (what a label bind does) also ends the chain and drops
	// the cache: the store starts a new one, but the load right after the
	// label is not fused with it.
	mov_m64_r64(&e, .RBP, -40, .RAX)
	peep_invalidate(&e)
	mov_r64_m64(&e, .RAX, .RBP, -40)
	expect_code(t, e.code[:], []u8{
		0x48, 0x89, 0x45, 0xF0,
		0x48, 0x89, 0x4D, 0xE8,
		0x48, 0x89, 0xCA,
		0x4C, 0x8B, 0x4D, 0xE0,
		0x4D, 0x89, 0xDA,
		0x48, 0x89, 0x45, 0xD8,
		0x48, 0x8B, 0x45, 0xD8,
	})
}

// peep_dead_before can remove the instruction it reports dead, so the caller's
// captured start is stale afterwards. The following dead-write record must
// span the bytes that were really emitted: with a stale start the next
// removal resized the buffer *up*, splicing zero bytes into the stream (a
// zero-sized-type aggregate copy hit this through the lea address-hold path).
@(test)
test_peep_dead_record_start_after_removal :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	lea_r64_m64(&e, .RAX, .RBP, -8)     // dead: overwritten by the mov
	mov_r64_r64(&e, .RAX, .RCX)         // removes the lea, is dead itself
	lea_r64_m64(&e, .RAX, .RBP, -16)    // removes the mov, emits the lea
	expect_code(t, e.code[:], []u8{
		0x48, 0x8D, 0x45, 0xF0, // lea rax, [rbp-16]
	})
}

@(test)
test_mov_peephole_widths_and_aliasing :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	// A 32-bit reload after a 64-bit store must keep the zero-extension:
	// it becomes `mov eax, eax`, not nothing.
	mov_m64_r64(&e, .RBP, -8, .RAX)
	mov_r32_m32(&e, .RAX, .RBP, -8)
	// A 64-bit reload after a 32-bit store is not fused (upper half unknown).
	mov_m32_r64(&e, .RBP, -16, .RCX)
	mov_r64_m64(&e, .RDX, .RBP, -16)
	// A store through another base may alias the slot: the chain ends.
	mov_m64_r64(&e, .RBP, -24, .RSI)
	mov_m64_r64(&e, .RDI, 0, .R8)
	mov_r64_m64(&e, .R9, .RBP, -24)
	expect_code(t, e.code[:], []u8{
		0x48, 0x89, 0x45, 0xF8,
		0x89, 0xC0,
		0x89, 0x4D, 0xF0,
		0x48, 0x8B, 0x55, 0xF0,
		0x48, 0x89, 0x75, 0xE8,
		0x4C, 0x89, 0x07,
		0x4C, 0x8B, 0x4D, 0xE8,
	})
}

@(test)
test_value_cache_overlapping_store :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	// Invariant: an entry (slot, reg, bits) is valid only while no write has
	// touched any byte of [slot, slot + bits/8). A wider store at an
	// overlapping offset invalidates it, not only a store to the exact slot:
	// frame slots are not disjoint, an aggregate copy spans several of them.
	mov_r64_m64(&e, .RAX, .RBP, -8)
	movups_m128_xmm(&e, .RBP, -16, .XMM0) // 16 bytes at -16..-1 cover -8
	hits := e.peep.dbg_cache_hits
	mov_r64_m64(&e, .RCX, .RBP, -8)
	testing.expect_value(t, e.peep.dbg_cache_hits, hits)
	expect_code(t, e.code[len(e.code) - 4:], []u8{0x48, 0x8B, 0x4D, 0xF8})

	// A partial store that overlaps only the high byte of an entry drops it.
	mov_r64_m64(&e, .RAX, .RBP, -24)
	mov_m16_r64(&e, .RBP, -25, .RDX) // 2 bytes at -25..-24
	hits2 := e.peep.dbg_cache_hits
	mov_r64_m64(&e, .RCX, .RBP, -24)
	testing.expect_value(t, e.peep.dbg_cache_hits, hits2)

	// A store that does not overlap keeps the entry alive.
	mov_m64_r64(&e, .RBP, -32, .RDX)
	mov_m64_r64(&e, .RBP, -48, .RDX)
	hits3 := e.peep.dbg_cache_hits
	mov_r64_m64(&e, .RCX, .RBP, -32)
	testing.expect_value(t, e.peep.dbg_cache_hits, hits3 + 1)

	// An exact-slot store still updates the entry (at the store's width) and
	// the 32-bit value is served (after a non-mov ends the fusion chain).
	mov_m32_r64(&e, .RBP, -40, .RSI)
	add_r64_imm32(&e, .R10, 1)
	hits4 := e.peep.dbg_cache_hits
	mov_r32_m32(&e, .RDI, .RBP, -40)
	testing.expect_value(t, e.peep.dbg_cache_hits, hits4 + 1)
}

@(test)
test_dead_drop_rebases_peephole_positions :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	// A lea records the address it materialized. When the next lea overwrites
	// the same register, the first is dropped as dead - and the records of the
	// surviving lea must be anchored on its real start. A record kept at the
	// pre-drop position points past the end of the code buffer, and the load
	// folded through it resizes the buffer UP, padding the instruction stream
	// with zero bytes that execute as garbage.
	lea_r64_m64(&e, .RAX, .RBP, -272) // 7-byte lea, recorded
	lea_r64_m64(&e, .RAX, .RBP, -16)  // drops it; the 4-byte lea now starts at 0
	mov_r64_m64(&e, .RAX, .RAX, 0)    // fold: must stay inside the buffer
	expect_code(t, e.code[:], []u8{0x48, 0x8B, 0x45, 0xF0})
}

@(test)
test_value_cache_r15_store :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	// A store through R15 addresses the temp arena - the same memory as the
	// rbp-relative accesses of arena slots - so it must drop their entries,
	// not be exempted like rsp (whose writes go below the whole frame).
	mov_m64_r64(&e, .RBP, -512, .RAX)
	testing.expect_value(t, e.peep.cache_used, 1)
	mov_m64_r64(&e, .R15, 8, .RCX)
	testing.expect_value(t, e.peep.cache_used, 0)
}

@(test)
test_value_cache_atomic_ops :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	// The locked read-modify-write atomics store through an unknown pointer
	// and write a register with the old memory value: no cached fact survives
	// them. (A stale entry here made a later read of a local return the old
	// value of the atomically updated variable.)
	xadd := proc(e: ^Emitter) { emit_lock_xadd_rcx(e, .RAX) }
	xchg := proc(e: ^Emitter) { emit_lock_xchg_mem_rcx(e, .RAX) }
	cmpx := proc(e: ^Emitter) { emit_lock_cmpxchg_mem_rcx(e, .RDX) }
	for atomic in ([3]proc(e: ^Emitter){xadd, xchg, cmpx}) {
		mov_m64_r64(&e, .RBP, -8, .RAX)
		testing.expect_value(t, e.peep.cache_used, 1)
		atomic(&e)
		testing.expect_value(t, e.peep.cache_used, 0)
	}
}

@(test)
test_value_cache_branch_merge :: proc(t: ^testing.T) {
	m: Module_Builder
	emitter_init(&m.e, 128)
	defer emitter_destroy(&m.e)
	m.e.peep.enabled = true
	pb := Proc_Builder{m = &m}
	defer delete(pb.labels)
	defer delete(pb.jump_fixups)

	// Diamond: both arms end with the same slot in the same register, so the
	// join keeps the entry and the reload after it is dropped.
	l_else := new_label(&pb)
	l_join := new_label(&pb)
	mov_m64_r64(&m.e, .RBP, -8, .RAX)
	emit_jcc(&pb, .E, l_else)
	mov_m64_r64(&m.e, .RBP, -8, .RAX)
	emit_jmp(&pb, l_join)
	bind_label(&pb, l_else)
	mov_m64_r64(&m.e, .RBP, -8, .RAX)
	bind_label(&pb, l_join)
	hits := m.e.peep.dbg_cache_hits
	mov_r64_m64(&m.e, .RAX, .RBP, -8)
	testing.expect_value(t, m.e.peep.dbg_cache_hits, hits + 1)

	// After an unconditional jump the bytes up to the label are unreachable:
	// the label takes the incoming jump's state, not an intersection with the
	// cleared fall-through.
	l_else2 := new_label(&pb)
	l_join2 := new_label(&pb)
	mov_m64_r64(&m.e, .RBP, -16, .RAX)
	emit_jcc(&pb, .E, l_else2)
	xor_r32_r32(&m.e, .RAX, .RAX)
	emit_jmp(&pb, l_join2)
	bind_label(&pb, l_else2)
	hits2 := m.e.peep.dbg_cache_hits
	mov_r64_m64(&m.e, .RCX, .RBP, -16)
	testing.expect_value(t, m.e.peep.dbg_cache_hits, hits2 + 1)
	bind_label(&pb, l_join2)

	// The arms disagree on the register holding the slot: the merge drops the
	// entry and the reload is emitted.
	l_else3 := new_label(&pb)
	l_join3 := new_label(&pb)
	mov_m64_r64(&m.e, .RBP, -24, .RAX)
	emit_jcc(&pb, .E, l_else3)
	mov_m64_r64(&m.e, .RBP, -24, .RAX)
	emit_jmp(&pb, l_join3)
	bind_label(&pb, l_else3)
	mov_r64_r64(&m.e, .RCX, .RAX)
	mov_m64_r64(&m.e, .RBP, -24, .RCX)
	bind_label(&pb, l_join3)
	hits3 := m.e.peep.dbg_cache_hits
	mov_r64_m64(&m.e, .RAX, .RBP, -24)
	testing.expect_value(t, m.e.peep.dbg_cache_hits, hits3)

	// A backward jump to a label whose state is no longer live repairs it:
	// the missing entry is reloaded from its slot before the jump.
	peep_cache_clear(&m.e)
	l_loop := new_label(&pb)
	mov_m64_r64(&m.e, .RBP, -32, .RAX)
	emit_jcc(&pb, .E, l_loop)
	add_r64_imm32(&m.e, .RDX, 1)
	bind_label(&pb, l_loop)
	xor_r32_r32(&m.e, .RAX, .RAX)
	restores := m.e.peep.dbg_cache_restores
	emit_jmp(&pb, l_loop)
	testing.expect_value(t, m.e.peep.dbg_cache_restores, restores + 1)

	// The same for a conditional back edge: a trampoline branches over the
	// repair so the fall-through path keeps its registers.
	peep_cache_clear(&m.e)
	l_loop2 := new_label(&pb)
	mov_m64_r64(&m.e, .RBP, -40, .RAX)
	emit_jcc(&pb, .E, l_loop2)
	add_r64_imm32(&m.e, .RDX, 1)
	bind_label(&pb, l_loop2)
	xor_r32_r32(&m.e, .RAX, .RAX)
	mov_m64_r64(&m.e, .RBP, -48, .RCX)
	restores2 := m.e.peep.dbg_cache_restores
	emit_jcc(&pb, .NE, l_loop2)
	testing.expect_value(t, m.e.peep.dbg_cache_restores, restores2 + 1)
	// Fall-through after the trampoline: the state before the branch is
	// still live (the repair ran only on the taken path).
	hits4 := m.e.peep.dbg_cache_hits
	mov_r64_m64(&m.e, .RDX, .RBP, -48)
	testing.expect_value(t, m.e.peep.dbg_cache_hits, hits4 + 1)
}

@(test)
test_value_cache_block_scope :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 128)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	// A load records the slot: a later load of the same slot into another
	// register becomes a register move, across an unrelated instruction.
	mov_r64_m64(&e, .RAX, .RBP, -8)
	add_r64_imm32(&e, .RDX, 1)
	mov_r64_m64(&e, .RCX, .RBP, -8)
	// Writing the cached register drops the entry: this reload is emitted.
	add_r64_imm32(&e, .RAX, 2)
	mov_r64_m64(&e, .RCX, .RBP, -8)
	// A store through another base may alias: the entry is gone.
	mov_m64_r64(&e, .RBP, -16, .RSI)
	mov_m64_r64(&e, .RDI, 0, .R8)
	mov_r64_m64(&e, .R9, .RBP, -16)
	// A call clobbers registers and may write escaped slots.
	mov_m64_r64(&e, .RBP, -24, .RSI)
	_ = call_rel32(&e)
	mov_r64_m64(&e, .R9, .RBP, -24)
	expect_code(t, e.code[:], []u8{
		0x48, 0x8B, 0x45, 0xF8,
		0x48, 0x83, 0xC2, 0x01,
		0x48, 0x89, 0xC1,
		0x48, 0x83, 0xC0, 0x02,
		0x48, 0x8B, 0x4D, 0xF8,
		0x48, 0x89, 0x75, 0xF0,
		0x4C, 0x89, 0x07,
		0x4C, 0x8B, 0x4D, 0xF0,
		0x48, 0x89, 0x75, 0xE8,
		0xE8, 0x00, 0x00, 0x00, 0x00,
		0x4C, 0x8B, 0x4D, 0xE8,
	})
}

@(test)
test_dead_drop_keeps_recorded_starts_current :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	// A pure write of RAX (7 bytes) immediately followed by `lea rax, [rbp-8]`:
	// the lea dead-drops the mov. The offsets recorded for the lea must use the
	// post-drop start - a stale one points past the end of the code, and the
	// following load's address fold then "truncates" to it by zero-extending,
	// splicing garbage between the load's operands.
	mov_r64_m64(&e, .RAX, .RBP, -256)
	lea_r64_m64(&e, .RAX, .RBP, -8)
	// [rax] folds to [rbp-8] and drops the lea.
	mov_r64_m64(&e, .RAX, .RAX, 0)
	expect_code(t, e.code[:], []u8{0x48, 0x8B, 0x45, 0xF8})
}
