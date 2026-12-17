package x64

// M8.2: naive all-spilled register allocation.
//
// Every virtual register gets its own frame slot; no value is kept in a
// register across MIR instructions. Each MIR instruction therefore has the
// whole caller-saved register file available as scratch, which makes the
// encoder straightforward and correct by construction. This is the
// correctness-first allocation that linear scan (M8.3) replaces; the MIR
// interface (vreg operands rewritten to frame slots) stays the same.
//
// Frame layout, from rbp downward: spill slots, then Alloca objects, then the
// outgoing call-argument area at the bottom so [rsp + offset] addresses it
// while rsp stays 16-byte aligned at every call.

M_Alloc :: struct {
	slots:      []i32, // per vreg: positive distance below rbp
	frame_size: int,
}

allocate_mir :: proc(fn: ^M_Function, outgoing: int) -> M_Alloc {
	alloc := M_Alloc{}
	alloc.slots = make([]i32, len(fn.vregs))
	used := 0
	for &slot in alloc.slots {
		used = align_up_int(used + 8, 8)
		slot = i32(used)
	}
	for &inst in fn.insts {
		if inst.op != .Alloca {
			continue
		}
		size := int(inst.size)
		if size < 1 {
			size = 1
		}
		align := int(inst.align)
		if align < 1 {
			align = 1
		}
		used = align_up_int(used + size, align)
		inst.imm = i64(used)
	}
	alloc.frame_size = align_up_int(used + outgoing, 16)
	return alloc
}
