package x64

import "core:testing"

// Straight-line register facts (address holds, the canonicalization record)
// must not survive a label join: a branch into the label may not have run the
// instruction that established them.

// The address-hold cache is a straight-line fact: within one block, a repeated
// lea of the same frame address is a register move (or nothing), because the
// register still holds it.
@(test)
test_addr_hold_reuse_within_block :: proc(t: ^testing.T) {
	m: Module_Builder
	emitter_init(&m.e, 64)
	defer emitter_destroy(&m.e)
	m.e.peep.enabled = true
	m.e.arena_top = 64

	lea_r64_m64(&m.e, .RAX, .RBP, -8)
	start := len(m.e.code)
	lea_r64_m64(&m.e, .RCX, .RBP, -8)
	expect_code(t, m.e.code[start:], []u8{0x48, 0x89, 0xC1}) // mov rcx, rax
	start = len(m.e.code)
	lea_r64_m64(&m.e, .RAX, .RBP, -8)
	testing.expect_value(t, len(m.e.code), start) // already holds it: nothing
}

// Regression (address-hold across a label): a hold established on the
// fall-through path does not hold on a branch into the label, so it must not
// survive the join. Before the fix the lea after the label became a register
// move from a register the branch path never set.
@(test)
test_addr_hold_not_kept_across_label :: proc(t: ^testing.T) {
	m: Module_Builder
	emitter_init(&m.e, 64)
	defer emitter_destroy(&m.e)
	m.e.peep.enabled = true
	m.e.arena_top = 64
	pb := Proc_Builder{m = &m}
	defer delete(pb.labels)

	l := new_label(&pb)
	emit_jcc(&pb, .E, l)              // branch to L
	lea_r64_m64(&m.e, .RAX, .RBP, -8) // fall-through only: rax = rbp-8
	bind_label(&pb, l)               // L: reached with rax set or not
	start := len(m.e.code)
	lea_r64_m64(&m.e, .RCX, .RBP, -8)
	expect_code(t, m.e.code[start:], []u8{0x48, 0x8D, 0x4D, 0xF8}) // lea rcx, [rbp-8]
}

// Regression (canonicalization record across a label): the record says the
// register already holds the canonicalized value, which is a straight-line
// fact. A branch into the label may not have run the canonicalizing write, so
// the record must not survive the join.
@(test)
test_norm_not_kept_across_label :: proc(t: ^testing.T) {
	m: Module_Builder
	emitter_init(&m.e, 64)
	defer emitter_destroy(&m.e)
	m.e.peep.enabled = true
	pb := Proc_Builder{m = &m}
	defer delete(pb.labels)

	l := new_label(&pb)
	emit_jcc(&pb, .E, l)          // branch to L
	movzx_r64_r8(&m.e, .RAX, .RAX) // fall-through only
	bind_label(&pb, l)           // L: reached with rax canonicalized or not
	start := len(m.e.code)
	movzx_r64_r8(&m.e, .RAX, .RAX)
	expect_code(t, m.e.code[start:], []u8{0x0F, 0xB6, 0xC0}) // movzx eax, al
}
