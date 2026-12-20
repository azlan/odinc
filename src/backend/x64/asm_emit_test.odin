package x64

import "core:testing"

@(private)
asm_test_bytes :: proc(t: ^testing.T, lines: []string, want: []u8) {
	e: Emitter
	emitter_init(&e)
	defer emitter_destroy(&e)
	s := Asm_State {
		e = &e,
	}
	for line in lines {
		asm_emit_line(&s, line)
	}
	got := e.code[:]
	if len(got) != len(want) {
		testing.expectf(t, false, "asm %v: got %d bytes %v, want %d bytes %v", lines, len(got), got, len(want), want)
		return
	}
	for b, i in want {
		if got[i] != b {
			testing.expectf(t, false, "asm %v: byte %d is %#x, want %#x (got %v)", lines, i, got[i], b, got)
			return
		}
	}
}

@(test)
asm_emit_register_moves :: proc(t: ^testing.T) {
	asm_test_bytes(t, []string{"mov %rax, %rcx"}, []u8{0x48, 0x89, 0xC8})
	asm_test_bytes(t, []string{"mov %r8, %r9"}, []u8{0x4D, 0x89, 0xC8})
	asm_test_bytes(t, []string{"xor %eax, %eax"}, []u8{0x31, 0xC0})
	asm_test_bytes(t, []string{"mov %ax, %cx"}, []u8{0x66, 0x89, 0xC8})
	asm_test_bytes(t, []string{"mov %al, %cl"}, []u8{0x40, 0x88, 0xC8})
}

@(test)
asm_emit_memory_index_and_disp :: proc(t: ^testing.T) {
	// [base + index*scale + disp]
	asm_test_bytes(t, []string{"mov %rax, [%rdi + %rcx*4 + 16]"}, []u8{0x48, 0x8B, 0x44, 0x8F, 0x10})
	// [index*scale] with no base needs disp32.
	asm_test_bytes(t, []string{"mov %rax, [%rcx*8]"}, []u8{0x48, 0x8B, 0x04, 0xCD, 0x00, 0x00, 0x00, 0x00})
}

@(test)
asm_emit_rip_relative_label :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e)
	defer emitter_destroy(&e)
	s := Asm_State {
		e = &e,
	}
	defer delete(s.labels)
	defer delete(s.fixups)
	asm_emit_line(&s, "mov %rax, [.d]")
	asm_emit_line(&s, "jmp .o")
	asm_emit_line(&s, ".d:")
	asm_emit_line(&s, "#byte 1, 2, 3, 4, 5, 6, 7, 8")
	asm_emit_line(&s, ".o:")
	asm_resolve_fixups(&s)
	got := e.code[:]
	// 48 8B 05 disp32 ; E9 disp32 ; 8 data bytes
	testing.expectf(t, len(got) == 3 + 4 + 5 + 8, "got %v", got)
	if len(got) == 20 {
		// The load target is the data label, 5 bytes after the load.
		d0 := u32(got[3]) | u32(got[4]) << 8 | u32(got[5]) << 16 | u32(got[6]) << 24
		testing.expect_value(t, i32(d0), i32(5))
		testing.expect_value(t, got[12], u8(1))
		testing.expect_value(t, got[19], u8(8))
	}
}


@(test)
asm_emit_memory_displacement :: proc(t: ^testing.T) {
	asm_test_bytes(t, []string{"mov [%rdi], %rax"}, []u8{0x48, 0x89, 0x07})
	asm_test_bytes(t, []string{"mov [%rdi + 8], %rax"}, []u8{0x48, 0x89, 0x47, 0x08})
	asm_test_bytes(t, []string{"mov [%rdi + 256], %rax"}, []u8{0x48, 0x89, 0x87, 0x00, 0x01, 0x00, 0x00})
	asm_test_bytes(t, []string{"mov %rax, [%rbp]"}, []u8{0x48, 0x8B, 0x45, 0x00})
	asm_test_bytes(t, []string{"mov %rax, [%rsp]"}, []u8{0x48, 0x8B, 0x04, 0x24})
}

@(test)
asm_emit_index_scaled :: proc(t: ^testing.T) {
	// [p + i*8] -> base rdi, index rcx, scale 8
	asm_test_bytes(t, []string{"mov %rax, [%rdi + %rcx*8]"}, []u8{0x48, 0x8B, 0x04, 0xCF})
}

@(test)
asm_emit_alu_forms :: proc(t: ^testing.T) {
	asm_test_bytes(t, []string{"add %rax, %rcx"}, []u8{0x48, 0x01, 0xC8})
	asm_test_bytes(t, []string{"add %rax, 5"}, []u8{0x48, 0x83, 0xC0, 0x05})
	asm_test_bytes(t, []string{"sub %rax, 0x1234"}, []u8{0x48, 0x81, 0xE8, 0x34, 0x12, 0x00, 0x00})
	asm_test_bytes(t, []string{"cmp %rax, %rcx"}, []u8{0x48, 0x39, 0xC8})
	asm_test_bytes(t, []string{"test %rax, %rax"}, []u8{0x48, 0x85, 0xC0})
}

@(test)
asm_emit_specials :: proc(t: ^testing.T) {
	asm_test_bytes(t, []string{"cpuid"}, []u8{0x0F, 0xA2})
	asm_test_bytes(t, []string{"rdtsc"}, []u8{0x0F, 0x31})
	asm_test_bytes(t, []string{"syscall"}, []u8{0x0F, 0x05})
	asm_test_bytes(t, []string{"lock xadd [%rdi], %rax"}, []u8{0xF0, 0x48, 0x0F, 0xC1, 0x07})
	asm_test_bytes(t, []string{"lock cmpxchg [%rdi], %rcx"}, []u8{0xF0, 0x48, 0x0F, 0xB1, 0x0F})
	asm_test_bytes(t, []string{"rep movsb"}, []u8{0xF3, 0xA4})
	asm_test_bytes(t, []string{"crc32 %rax, %rcx"}, []u8{0xF2, 0x48, 0x0F, 0x38, 0xF1, 0xC1})
	asm_test_bytes(t, []string{"crc32 %eax, %cl"}, []u8{0xF2, 0x0F, 0x38, 0xF0, 0xC1})
	asm_test_bytes(t, []string{"pushf"}, []u8{0x66, 0x9C})
	asm_test_bytes(t, []string{"pushfq"}, []u8{0x9C})
	asm_test_bytes(t, []string{"cqo"}, []u8{0x48, 0x99})
}

@(test)
asm_emit_sse :: proc(t: ^testing.T) {
	// Scalar moves/arithmetic carry F3 (ss) / F2 (sd) mandatory prefixes.
	asm_test_bytes(t, []string{"movss %xmm1, %xmm2"}, []u8{0xF3, 0x0F, 0x10, 0xCA})
	asm_test_bytes(t, []string{"movsd %xmm1, %xmm2"}, []u8{0xF2, 0x0F, 0x10, 0xCA})
	asm_test_bytes(t, []string{"addsd %xmm2, [%rax + 8]"}, []u8{0xF2, 0x0F, 0x58, 0x50, 0x08})
	// Packed arithmetic/logic and moves.
	asm_test_bytes(t, []string{"addps %xmm9, %xmm10"}, []u8{0x45, 0x0F, 0x58, 0xCA})
	asm_test_bytes(t, []string{"pxor %xmm0, %xmm0"}, []u8{0x66, 0x0F, 0xEF, 0xC0})
	asm_test_bytes(t, []string{"movaps %xmm3, %xmm4"}, []u8{0x0F, 0x28, 0xDC})
	asm_test_bytes(t, []string{"movdqa %xmm1, [%rdi]"}, []u8{0x66, 0x0F, 0x6F, 0x0F})
	// Conversions and GP<->XMM moves.
	asm_test_bytes(t, []string{"cvtss2sd %xmm1, %xmm2"}, []u8{0xF3, 0x0F, 0x5A, 0xCA})
	asm_test_bytes(t, []string{"cvtsi2sd %xmm1, %rax"}, []u8{0xF2, 0x48, 0x0F, 0x2A, 0xC8})
	asm_test_bytes(t, []string{"movd %xmm1, %rax"}, []u8{0x66, 0x0F, 0x6E, 0xC8})
	asm_test_bytes(t, []string{"movq %xmm1, %rax"}, []u8{0x66, 0x48, 0x0F, 0x6E, 0xC8})
	asm_test_bytes(t, []string{"movq %xmm1, %xmm2"}, []u8{0xF3, 0x0F, 0x7E, 0xD1})
	// Byte insert/extract with an immediate.
	asm_test_bytes(t, []string{"pinsrb %xmm1, %rax, 3"}, []u8{0x66, 0x0F, 0x3A, 0x20, 0xC8, 0x03})
	asm_test_bytes(t, []string{"pextrb %rax, %xmm1, 3"}, []u8{0x66, 0x0F, 0x3A, 0x14, 0xC8, 0x03})
}

@(test)
asm_emit_vex :: proc(t: ^testing.T) {
	// Three-operand VEX (3-byte form): dst, src1 (vvvv), src2.
	asm_test_bytes(t, []string{"vaddps %xmm1, %xmm2, %xmm3"}, []u8{0xC4, 0xE1, 0x68, 0x58, 0xCB})
	asm_test_bytes(t, []string{"vaddps %ymm1, %ymm2, %ymm3"}, []u8{0xC4, 0xE1, 0x6C, 0x58, 0xCB})
	asm_test_bytes(t, []string{"vxorps %xmm8, %xmm9, %xmm10"}, []u8{0xC4, 0x41, 0x30, 0x57, 0xC2})
	asm_test_bytes(t, []string{"vpxor %xmm1, %xmm2, %xmm3"}, []u8{0xC4, 0xE1, 0x69, 0xEF, 0xCB})
	asm_test_bytes(t, []string{"vmovaps %ymm1, %ymm2"}, []u8{0xC4, 0xE1, 0x7C, 0x28, 0xCA})
	asm_test_bytes(t, []string{"vzeroupper"}, []u8{0xC5, 0xF8, 0x77})
}

@(test)
asm_emit_x87 :: proc(t: ^testing.T) {
	asm_test_bytes(t, []string{"fld [%rax]:f32"}, []u8{0xD9, 0x00})
	asm_test_bytes(t, []string{"fld [%rax]:f64"}, []u8{0xDD, 0x00})
	asm_test_bytes(t, []string{"fstp [%rax]:f32"}, []u8{0xD9, 0x18})
	asm_test_bytes(t, []string{"fstp [%rax]:f64"}, []u8{0xDD, 0x18})
	asm_test_bytes(t, []string{"fild [%rax]:i16"}, []u8{0xDF, 0x00})
	asm_test_bytes(t, []string{"fild [%rax]:i32"}, []u8{0xDB, 0x00})
	asm_test_bytes(t, []string{"fistp [%rax]:i16"}, []u8{0xDF, 0x18})
	asm_test_bytes(t, []string{"fadd [%rax]:f64"}, []u8{0xDC, 0x00})
	asm_test_bytes(t, []string{"fsubp"}, []u8{0xDE, 0xE9})
	asm_test_bytes(t, []string{"fsubrp"}, []u8{0xDE, 0xE1})
	asm_test_bytes(t, []string{"fdivp"}, []u8{0xDE, 0xF9})
	asm_test_bytes(t, []string{"fdivrp"}, []u8{0xDE, 0xF1})
	asm_test_bytes(t, []string{"fld %st(1)"}, []u8{0xD9, 0xC1})
	asm_test_bytes(t, []string{"fstp %st(1)"}, []u8{0xDD, 0xD9})
}

@(test)
asm_emit_labels :: proc(t: ^testing.T) {
	// jnz forward over a single nop: 0F 85 disp32, nop, target.
	e: Emitter
	emitter_init(&e)
	defer emitter_destroy(&e)
	s := Asm_State {
		e = &e,
	}
	defer delete(s.labels)
	defer delete(s.fixups)
	asm_emit_line(&s, "jmp .done")
	asm_emit_line(&s, "nop")
	asm_emit_line(&s, ".done:")
	asm_emit_line(&s, "nop")
	asm_resolve_fixups(&s)
	got := e.code[:]
	// E9 disp32 (disp = 1, skipping the nop), 90, 90
	want := []u8{0xE9, 0x01, 0x00, 0x00, 0x00, 0x90, 0x90}
	testing.expectf(t, len(got) == len(want), "got %v want %v", got, want)
	if len(got) == len(want) {
		for b, i in want {
			testing.expectf(t, got[i] == b, "byte %d: got %#x want %#x", i, got[i], b)
		}
	}
}

@(test)
asm_emit_negative_index :: proc(t: ^testing.T) {
	// [base - index + disp]: index is copied to scratch r11 and complemented
	// (mov r11, rcx; not r11) - not negated, so the flags survive - and the
	// displacement grows by the scale (~x == -x - 1): 8 + 1 = 9.
	asm_test_bytes(t, []string{"mov %rax, [%rdi - %rcx + 8]"}, []u8{0x49, 0x89, 0xCB, 0x49, 0xF7, 0xD3, 0x4A, 0x8B, 0x44, 0x1F, 0x09})
}
