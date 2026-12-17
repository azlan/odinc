package x64

import "core:testing"

// The all-spilled allocator is the only part of the M8.2 SSA backend that can
// be tested without a checked program: MIR is plain data and frames are pure
// layout arithmetic. Selection and encoding are covered end-to-end by the
// 26-case differential test in src/ir/lower_test.odin.

@(test)
test_allocate_mir_slots_and_frame :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	for _ in 0 ..< 3 {
		_ = m_new_vreg(&fn, .Int, 0)
	}
	m_emit(&fn, M_Instr{op = .Alloca, size = 12, align = 4})
	m_emit(&fn, M_Instr{op = .Alloca, size = 16, align = 16})

	alloc := allocate_mir(&fn, 32)
	defer delete(alloc.slots)

	// Every vreg has its own 8-byte slot, 8-byte aligned.
	testing.expect_value(t, len(alloc.slots), 3)
	testing.expect_value(t, alloc.slots[0], i32(8))
	testing.expect_value(t, alloc.slots[1], i32(16))
	testing.expect_value(t, alloc.slots[2], i32(24))

	// Alloca objects are laid out after the vreg slots, honoring alignment:
	// 12 bytes align 4 at offset 36, then 16 bytes align 16 at offset 64.
	testing.expect_value(t, fn.insts[0].imm, i64(36))
	testing.expect_value(t, fn.insts[1].imm, i64(64))

	// The outgoing call area is reserved at the bottom and the frame stays a
	// multiple of 16 so rsp is aligned at every call.
	testing.expect_value(t, alloc.frame_size, 96)
	testing.expect(t, alloc.frame_size % 16 == 0)
	testing.expect(t, alloc.frame_size >= 64 + 32)
}

@(test)
test_allocate_mir_empty :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	alloc := allocate_mir(&fn, 0)
	defer delete(alloc.slots)
	testing.expect_value(t, len(alloc.slots), 0)
	testing.expect_value(t, alloc.frame_size, 0)
}
