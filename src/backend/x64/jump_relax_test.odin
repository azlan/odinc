package x64

import "core:testing"
import elf "../../object/elf"

// A relaxation test builds a procedure body by hand in a bare
// Module_Builder, runs relax_and_patch_jumps once and inspects the final
// bytes. The builder's maps and fixup arrays are zero values: relaxation
// ranges over them and finds nothing, and only entries a test appends matter.

@(private)
relax_test_setup :: proc(m: ^Module_Builder) -> int {
	emitter_init(&m.e)
	return len(m.e.code)
}

@(private)
relax_test_patch :: proc(m: ^Module_Builder, pb: ^Proc_Builder, start: int) {
	relax_and_patch_jumps(m, pb, start, Emit_Lens{}, 0)
}

@(private)
relax_test_cleanup :: proc(m: ^Module_Builder, pb: ^Proc_Builder) {
	delete(pb.labels)
	delete(pb.jump_fixups)
	delete(pb.asm_fixups)
	delete(m.call_fixups)
	delete(m.relocations)
	emitter_destroy(&m.e)
}

@(test)
jump_relax_forward_shortens :: proc(t: ^testing.T) {
	m: Module_Builder
	start := relax_test_setup(&m)
	pb := Proc_Builder{m = &m}
	defer relax_test_cleanup(&m, &pb)
	l := new_label(&pb)
	emit_jmp(&pb, l)
	nop(&m.e)
	bind_label(&pb, l)
	relax_test_patch(&m, &pb, start)
	// EB 01: short jmp over the nop.
	testing.expect_value(t, len(m.e.code), start + 3)
	testing.expect_value(t, m.e.code[start + 0], u8(0xEB))
	testing.expect_value(t, m.e.code[start + 1], u8(1))
}

@(test)
jump_relax_jcc_forward_shortens :: proc(t: ^testing.T) {
	m: Module_Builder
	start := relax_test_setup(&m)
	pb := Proc_Builder{m = &m}
	defer relax_test_cleanup(&m, &pb)
	l := new_label(&pb)
	emit_jcc(&pb, .E, l)
	nop(&m.e)
	bind_label(&pb, l)
	relax_test_patch(&m, &pb, start)
	// 74 01: short je over the nop.
	testing.expect_value(t, len(m.e.code), start + 3)
	testing.expect_value(t, m.e.code[start + 0], u8(0x74))
	testing.expect_value(t, m.e.code[start + 1], u8(1))
}

@(test)
jump_relax_backward_shortens :: proc(t: ^testing.T) {
	m: Module_Builder
	start := relax_test_setup(&m)
	pb := Proc_Builder{m = &m}
	defer relax_test_cleanup(&m, &pb)
	l := new_label(&pb)
	bind_label(&pb, l)
	nop(&m.e)
	emit_jmp(&pb, l)
	relax_test_patch(&m, &pb, start)
	// 90 EB FD: the jmp is two bytes, disp = -(1 + 2).
	testing.expect_value(t, len(m.e.code), start + 3)
	testing.expect_value(t, m.e.code[start + 0], u8(0x90))
	testing.expect_value(t, m.e.code[start + 1], u8(0xEB))
	testing.expect_value(t, m.e.code[start + 2], u8(0xFD))
}

@(test)
jump_relax_boundary :: proc(t: ^testing.T) {
	// A jmp's short displacement is the number of bytes between the branch
	// and the target: 127 fits, 128 does not.
	ns := [2]int{127, 128}
	for n in ns {
		m: Module_Builder
		start := relax_test_setup(&m)
		pb := Proc_Builder{m = &m}
		l := new_label(&pb)
		emit_jmp(&pb, l)
		for _ in 0 ..< n {
			nop(&m.e)
		}
		bind_label(&pb, l)
		relax_test_patch(&m, &pb, start)
		short := m.e.code[start] == 0xEB
		testing.expect_value(t, short, n == 127)
		if short {
			testing.expect_value(t, m.e.code[start + 1], u8(127))
			testing.expect_value(t, len(m.e.code), start + 2 + n)
		} else {
			testing.expect_value(t, len(m.e.code), start + 5 + n)
			disp := i32(u32(m.e.code[start + 1]) | u32(m.e.code[start + 2]) << 8 | u32(m.e.code[start + 3]) << 16 | u32(m.e.code[start + 4]) << 24)
			testing.expect_value(t, disp, i32(n))
		}
		relax_test_cleanup(&m, &pb)
	}
}

@(test)
jump_relax_fixpoint_cascade :: proc(t: ^testing.T) {
	// J1 can only be shortened once the two backward jcc over 110 bytes are
	// shortened: its distance drops from 135 to 127.
	m: Module_Builder
	start := relax_test_setup(&m)
	pb := Proc_Builder{m = &m}
	defer relax_test_cleanup(&m, &pb)
	a := new_label(&pb)
	l := new_label(&pb)
	emit_jmp(&pb, a) // J1
	bind_label(&pb, l)
	for _ in 0 ..< 110 {
		nop(&m.e)
	}
	emit_jcc(&pb, .E, l) // J2
	emit_jcc(&pb, .E, l) // J3
	for _ in 0 ..< 5 {
		nop(&m.e)
	}
	bind_label(&pb, a)
	relax_test_patch(&m, &pb, start)
	// 132 initial bytes - 3 (J1) - 4 (J2) - 4 (J3).
	testing.expect_value(t, len(m.e.code), start + 121)
	testing.expect_value(t, m.e.code[start + 0], u8(0xEB))
	testing.expect_value(t, m.e.code[start + 1], u8(119))
	// J2 at 2 + 110, J3 right after it, both short.
	testing.expect_value(t, m.e.code[start + 112], u8(0x74))
	testing.expect_value(t, m.e.code[start + 114], u8(0x74))
}

@(test)
jump_relax_rebases_fixups_and_relocations :: proc(t: ^testing.T) {
	m: Module_Builder
	start := relax_test_setup(&m)
	pb := Proc_Builder{m = &m}
	defer relax_test_cleanup(&m, &pb)
	l := new_label(&pb)
	emit_jmp(&pb, l)
	call_off := call_rel32(&m.e)
	append(&m.call_fixups, Call_Fixup{disp_offset = call_off, callee = 0})
	reloc_off := len(m.e.code)
	append(&m.relocations, elf.Relocation{offset = u64(reloc_off)})
	bind_label(&pb, l)
	relax_test_patch(&m, &pb, start)
	// The jmp shrank from 5 to 2 bytes: every later position moved by 3.
	testing.expect_value(t, m.call_fixups[0].disp_offset, call_off - 3)
	testing.expect_value(t, int(m.relocations[0].offset), reloc_off - 3)
}
