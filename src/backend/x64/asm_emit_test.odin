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
	asm_test_bytes(t, []string{"cqo"}, []u8{0x48, 0x99})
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
