package x64

import ir "../../ir"
import types "../../types"
import arena "../../arena"
import "core:testing"

// Allocation is the part of the SSA backend that can be tested without a
// checked program: MIR is plain data and frames are pure layout arithmetic.
// Selection and encoding are covered end-to-end by the 26-case differential
// test in src/ir/lower_test.odin, which runs both allocators.

@(private)
tv :: proc(fn: ^M_Function, class: ir.Val_Class = .Int) -> VReg {
	type_id := types.INT
	if class == .Float || class == .Pair_Float {
		type_id = types.F64
	}
	return m_new_vreg(fn, class, type_id)
}

@(private)
t_reg :: proc(alloc: ^M_Alloc, v: VReg) -> Reg {
	return Reg(alloc.locs[int(v)].reg)
}

// --- Reference (all-spilled) allocator ---

@(test)
test_allocate_mir_spill_slots_and_frame :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	for _ in 0 ..< 3 {
		_ = tv(&fn)
	}
	m_emit(&fn, M_Instr{op = .Alloca, size = 12, align = 4})
	m_emit(&fn, M_Instr{op = .Alloca, size = 16, align = 16})

	alloc := allocate_mir(&fn, 32, .Spill)
	defer m_alloc_destroy(&alloc)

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
	for mode in ([]Regalloc_Mode{.Spill, .Linear}) {
		alloc := allocate_mir(&fn, 0, mode)
		testing.expect_value(t, len(alloc.locs), 0)
		testing.expect_value(t, alloc.frame_size, 0)
		m_alloc_destroy(&alloc)
	}
}

// --- Linear scan ---

@(test)
test_linear_assigns_registers :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	a := tv(&fn)
	b := tv(&fn)
	c := tv(&fn)
	// Non-constant definitions: constants are rematerialized instead.
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(a), a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(b), a = m_gp(.RDI)})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(c), a = m_vreg(a), b = m_vreg(b)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	// Real allocation: nothing spilled, everything in a GP register.
	testing.expect_value(t, alloc.spilled, 0)
	testing.expect_value(t, alloc.in_regs, 3)
	for v in ([]VReg{a, b, c}) {
		testing.expect_value(t, alloc.locs[int(v)].kind, M_Loc_Kind.GP)
	}
	// a and b are simultaneously live at the add: different registers.
	testing.expect(t, t_reg(&alloc, a) != t_reg(&alloc, b))
	// The result c may reuse a or b's register after the add.
	testing.expect(t, t_reg(&alloc, c) != t_reg(&alloc, b) || t_reg(&alloc, b) != t_reg(&alloc, a))
}

@(test)
test_linear_entry_params_never_share_a_register :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	first := tv(&fn)
	dead := tv(&fn)
	live := tv(&fn)
	// All three are entry parameters: the prologue defines them at position 0.
	append(&fn.params, first)
	append(&fn.params, dead)
	append(&fn.params, live)
	r1 := tv(&fn)
	r2 := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(r1), a = m_vreg(first)})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(r2), a = m_vreg(live)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	// The dead parameter's prologue move must not reuse the register of a
	// parameter that is live from entry: the prologue moves are a parallel
	// group, so the write would clobber the live value before the body.
	testing.expect_value(t, alloc.locs[int(dead)].kind, M_Loc_Kind.GP)
	testing.expect_value(t, alloc.locs[int(live)].kind, M_Loc_Kind.GP)
	testing.expect(t, alloc.locs[int(dead)].reg != alloc.locs[int(live)].reg)
	testing.expect(t, alloc.locs[int(dead)].reg != alloc.locs[int(first)].reg)
}

@(test)
test_linear_call_clobber :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	p := tv(&fn)
	q := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(p), imm = 1})
	m_emit(&fn, M_Instr{op = .Call})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(q), a = m_vreg(p), b = m_vreg(p)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	testing.expect_value(t, alloc.call_crossing, 1)
	loc := alloc.locs[int(p)]
	if loc.kind == .GP {
		// A value live across a call must be in a callee-saved register.
		testing.expect(t, !ra_gp_caller_saved(Reg(loc.reg)), "call-crossing value in caller-saved register")
	} else {
		// Spilling is also valid when no callee-saved register is available.
		testing.expect_value(t, loc.kind, M_Loc_Kind.Slot)
	}
	// The allocator must have declared the callee-saved register it used.
	if loc.kind == .GP {
		found := false
		for i in 0 ..< alloc.saved_count {
			if u8(alloc.saved_gp[i]) == loc.reg {
				found = true
			}
		}
		testing.expect(t, found, "callee-saved register not saved")
	}
}

@(test)
test_linear_loop_extension :: proc(t: ^testing.T) {
	// A value defined before a loop and used inside it stays live across the
	// back edge, so it must not share a register with a short-lived value
	// defined later in the loop body.
	fn: M_Function
	defer m_function_destroy(&fn)
	carried := tv(&fn)
	temp := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(carried), imm = 1})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(carried), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(temp), imm = 2})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(temp)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	testing.expect_value(t, alloc.spilled, 0)
	testing.expect(t, t_reg(&alloc, carried) != t_reg(&alloc, temp), "loop-carried value shares a register with a later value")
}

// Hint-based coalescing: a move whose source is already assigned reuses the
// source register when it is free.
@(test)
test_linear_move_hint :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	a := tv(&fn)
	b := tv(&fn)
	// r8 is not the first allocatable register, but the ABI-move hint (M8.225)
	// puts `a` there anyway; the copy then coalesces too.
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(a), a = m_gp(.R8)})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(b), a = m_vreg(a)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	testing.expect_value(t, alloc.locs[int(b)].kind, M_Loc_Kind.GP)
	testing.expect_value(t, alloc.locs[int(b)].reg, alloc.locs[int(a)].reg)
	testing.expect_value(t, alloc.locs[int(a)].reg, u8(Reg.R8))
	// Both moves became self-moves and were dropped.
	testing.expect_value(t, alloc.coalesced, 2)
}

@(test)
test_linear_pair_words :: proc(t: ^testing.T) {
	// 2-word values get two registers from the same bank (the M8.3 encoder
	// subset has no pair operations yet, but the allocator handles them).
	fn: M_Function
	defer m_function_destroy(&fn)
	p := tv(&fn, .Pair_Int)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(p), imm = 0})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear)
	defer m_alloc_destroy(&alloc)

	loc := alloc.locs[int(p)]
	testing.expect_value(t, loc.kind, M_Loc_Kind.GP)
	testing.expect(t, loc.reg2 != 0 && loc.reg2 != loc.reg, "pair value did not get two registers")
	testing.expect_value(t, alloc.pair_regs, 1)
}

// The encoder's scratch registers are allocatable but never across an
// instruction that clobbers them: operands and bystanders of a div stay out of
// rax/rcx/rdx.
@(test)
test_scratch_registers_respected :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	a := tv(&fn)
	b := tv(&fn)
	q := tv(&fn)
	r := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(a), a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(b), a = m_gp(.RDI)})
	m_emit(&fn, M_Instr{op = .Div, type = types.INT, dst = m_vreg(q), a = m_vreg(a), b = m_vreg(b)})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(r), a = m_vreg(a), b = m_vreg(q)})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)
	for v in ([]VReg{a, b}) {
		loc := alloc.locs[int(v)]
		testing.expect_value(t, loc.kind, M_Loc_Kind.GP)
		bad := Reg(loc.reg) == .RAX || Reg(loc.reg) == .RCX || Reg(loc.reg) == .RDX
		testing.expectf(t, !bad, "v%d assigned to scratch register %v across div", v, Reg(loc.reg))
	}
}

// --- Loop-aware splitting ---

// A value live at a loop header splits inside the loop when the restore plan
// proves it sound (ra_loop_split_plan): the head segment keeps its register
// up to the split point (header-region uses read it), the tail lives in its
// spill slot (body uses fold to slot operands and the register is freed for
// body values), and the rewrite emits a slot->register restore before the
// unconditional latch jump so the next iteration reads the header location
// again. `carried` is used once at the header and once after the pressure
// point, so it is the cheapest eviction victim; the 20 body values are used
// four times each and stay expensive.
@(test)
test_loop_carried_value_splits_inside_loop :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(seed), imm = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(carried), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	// Header-region use of carried (before any split point inside the loop).
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(carried), b = m_vreg(seed)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 4 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(v)})
		}
	}
	// Tail use of carried, after the pressure point, in the same block.
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.GP)
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[tail].loc.kind, M_Loc_Kind.Slot)
	testing.expect_value(t, alloc.segs[tail].next, -1)
	testing.expect(t, alloc.splits >= 1, "no split was recorded")
	head_reg := alloc.segs[head].loc.reg
	slot := alloc.segs[tail].loc.slot

	// The freed header register is reused by a body value.
	reused := false
	for v in vals {
		s := alloc.seg_head[int(v)]
		if s >= 0 && alloc.segs[s].state == .Active && alloc.segs[s].loc.kind == .GP && alloc.segs[s].loc.reg == head_reg {
			reused = true
		}
	}
	testing.expect(t, reused, "no body value reused the freed header register")

	// The restore move sits immediately before the latch jump: slot -> head
	// register, in the latch block, after every body instruction.
	restore_at := -1
	for inst, i in fn.insts {
		if inst.op == .Jmp && inst.imm == 1 && i > 0 {
			prev := fn.insts[i - 1]
			if prev.op == .Mov && ra_operand_eq(prev.dst, m_gp(Reg(head_reg))) && prev.a.kind == .Frame && prev.a.disp == slot {
				restore_at = i
			}
		}
	}
	testing.expect(t, restore_at >= 0, "no slot->register restore before the latch jump")
}

// The same shape with a conditional back edge (Jcc to the header): the
// restore runs only on the taken edge, on a trampoline block the rewrite
// appends at the end of the function (M8.144). The Jcc is redirected to the
// trampoline label; the trampoline holds the slot->register restore and a
// jump back to the header, placed after the fallthrough Ret so the exit
// path never enters it and nothing is restored before the Jcc itself.
@(test)
test_loop_carried_value_splits_on_conditional_latch :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(seed), imm = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(carried), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(carried), b = m_vreg(seed)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 4 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_vreg(out)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.GP)
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[tail].loc.kind, M_Loc_Kind.Slot)
	testing.expect_value(t, alloc.segs[tail].next, -1)
	testing.expect(t, alloc.splits >= 1, "no split was recorded")
	head_reg := alloc.segs[head].loc.reg
	slot := alloc.segs[tail].loc.slot

	// The freed header register is reused by a body value.
	reused := false
	for v in vals {
		s := alloc.seg_head[int(v)]
		if s >= 0 && alloc.segs[s].state == .Active && alloc.segs[s].loc.kind == .GP && alloc.segs[s].loc.reg == head_reg {
			reused = true
		}
	}
	testing.expect(t, reused, "no body value reused the freed header register")

	// The Jcc no longer targets the header directly: it targets the
	// trampoline label, nothing was restored before it (the Test still
	// feeds it), and the fallthrough instruction after it is unchanged.
	jcc_at := -1
	tramp_label: i64 = -1
	ret_at := -1
	for inst, i in fn.insts {
		if inst.op == .Ret && ret_at < 0 {
			ret_at = i
		}
		if inst.op == .Jcc && inst.imm != 1 && jcc_at < 0 {
			jcc_at = i
			tramp_label = inst.imm
		}
	}
	testing.expect(t, jcc_at > 0, "no redirected conditional branch to a trampoline")
	if jcc_at <= 0 {
		return
	}
	testing.expect_value(t, fn.insts[jcc_at - 1].op, M_Op.Test)
	testing.expect_value(t, fn.insts[jcc_at + 1].op, M_Op.Ret)

	// The trampoline sits after the Ret (the exit path cannot fall into
	// it): Label tramp, Mov slot->head register, Jmp back to the header.
	tramp_at := -1
	for inst, i in fn.insts {
		if inst.op == .Label && inst.imm == tramp_label {
			tramp_at = i
		}
	}
	testing.expect(t, tramp_at > ret_at && ret_at >= 0, "trampoline is not after the fallthrough Ret")
	if tramp_at < 0 || tramp_at + 2 >= len(fn.insts) {
		testing.expect(t, false, "trampoline block is truncated")
		return
	}
	restore := fn.insts[tramp_at + 1]
	testing.expect_value(t, restore.op, M_Op.Mov)
	testing.expect(t, ra_operand_eq(restore.dst, m_gp(Reg(head_reg))), "trampoline restore does not write the head register")
	testing.expect(t, restore.a.kind == .Frame && restore.a.disp == slot, "trampoline restore does not read the tail slot")
	testing.expect_value(t, fn.insts[tramp_at + 2].op, M_Op.Jmp)
	testing.expect_value(t, fn.insts[tramp_at + 2].imm, i64(1))
}

// The conditional-latch shape whose trampoline cannot be placed: the
// function's last instruction can fall through, so an appended trampoline
// block would be entered on the exit path. ra_loop_split_plan declines
// precisely that shape and the value keeps one segment.
@(test)
test_loop_carried_value_never_splits_on_fallthrough_conditional_latch :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(seed), imm = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(carried), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(carried), b = m_vreg(seed)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 4 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_vreg(out)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	// No Ret/Jmp after the conditional branch: execution can fall off the
	// end, so appending trampoline blocks there would be unsound.
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(seed)})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	count := 0
	s := alloc.seg_head[int(carried)]
	for s >= 0 {
		count += 1
		testing.expectf(t, !alloc.segs[s].loop_split, "fallthrough conditional latch segment %d is marked as a loop split", s)
		s = alloc.segs[s].next
	}
	testing.expect_value(t, count, 1)
}

// A single-use loop-carried constant never needs a split: it is
// rematerialized as a whole (state Remat, no register, no segment chain),
// so the loop shape is irrelevant to it. The multi-use const shape that
// does take a register splits inside the loop since M8.151 (next tests).
@(test)
test_loop_carried_const_never_splits_inside_loop :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	carried := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(carried), imm = 1})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
	}
	for v, i in vals {
		m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(v), imm = i64(i)})
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[0]), a = m_vreg(vals[0]), b = m_vreg(carried)})
	for v in vals {
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[0]), a = m_vreg(vals[0]), b = m_vreg(v)})
	}
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	count := 0
	s := alloc.seg_head[int(carried)]
	for s >= 0 {
		count += 1
		testing.expectf(t, !alloc.segs[s].loop_split, "single-use const segment %d is marked as a loop split", s)
		s = alloc.segs[s].next
	}
	testing.expect_value(t, count, 1)
	testing.expect_value(t, alloc.segs[alloc.seg_head[int(carried)]].state, Ra_Seg_State.Remat)
}

// A multi-use rematerializable constant splits inside the loop (M8.151):
// the head keeps its register up to the split point (header-region uses
// read it), the tail is the rematerialized segment (every tail use is the
// immediate - no slot is ever written), the freed register is reused by a
// body value, and the rewrite re-emits the Mov_Imm into the head register
// immediately before the unconditional latch jump. `carried` has two
// uses (one at the header, one after the pressure point) so it is not
// rematerialized as a whole, and at two loop-depth uses over the whole
// loop span it is the cheapest eviction victim against the 20 body values
// used four times each (the same weight balance as
// test_loop_carried_value_splits_inside_loop). `seed` comes from a
// register move, not a constant, so it cannot compete as a second
// rematerializable victim.
@(test)
test_loop_carried_const_splits_inside_loop :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(seed), a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(carried), imm = 9})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(carried), b = m_vreg(seed)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 4 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.GP)
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried was not split inside the loop")
	if tail < 0 {
		return
	}
	// The rematerialized tail: no slot store, every tail use an immediate.
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Remat)
	testing.expect_value(t, alloc.segs[tail].next, -1)
	testing.expect(t, alloc.splits >= 1, "no split was recorded")
	head_reg := alloc.segs[head].loc.reg

	// The freed header register is reused by a body value.
	reused := false
	for v in vals {
		s := alloc.seg_head[int(v)]
		if s >= 0 && alloc.segs[s].state == .Active && alloc.segs[s].loc.kind == .GP && alloc.segs[s].loc.reg == head_reg {
			reused = true
		}
	}
	testing.expect(t, reused, "no body value reused the freed header register")

	// The restore is the re-emitted definition (Mov_Imm 9) into the head
	// register, immediately before the latch jump - not a slot load.
	restore_at := -1
	for inst, i in fn.insts {
		if inst.op == .Jmp && inst.imm == 1 && i > 0 {
			prev := fn.insts[i - 1]
			if prev.op == .Mov_Imm && prev.imm == 9 && ra_operand_eq(prev.dst, m_gp(Reg(head_reg))) {
				restore_at = i
			}
		}
	}
	testing.expect(t, restore_at >= 0, "no Mov_Imm restore before the latch jump")
}

// The conditional-latch shape of the rematerialized const split: the
// Mov_Imm restore runs only on the taken edge, on the trampoline block
// appended after the fallthrough Ret (M8.144 machinery, M8.151 restore).
@(test)
test_loop_carried_const_splits_on_conditional_latch :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(seed), a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(carried), imm = 9})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(carried), b = m_vreg(seed)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 4 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_vreg(out)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Remat)
	testing.expect_value(t, alloc.segs[tail].next, -1)
	head_reg := alloc.segs[head].loc.reg

	// The Jcc is redirected to the trampoline; nothing is restored before
	// it and the fallthrough Ret is unchanged.
	jcc_at := -1
	tramp_label: i64 = -1
	ret_at := -1
	for inst, i in fn.insts {
		if inst.op == .Ret && ret_at < 0 {
			ret_at = i
		}
		if inst.op == .Jcc && inst.imm != 1 && jcc_at < 0 {
			jcc_at = i
			tramp_label = inst.imm
		}
	}
	testing.expect(t, jcc_at > 0, "no redirected conditional branch to a trampoline")
	if jcc_at <= 0 {
		return
	}
	testing.expect_value(t, fn.insts[jcc_at - 1].op, M_Op.Test)
	testing.expect_value(t, fn.insts[jcc_at + 1].op, M_Op.Ret)

	// The trampoline (after the Ret) holds the re-emitted Mov_Imm restore
	// into the head register and a jump back to the header.
	tramp_at := -1
	for inst, i in fn.insts {
		if inst.op == .Label && inst.imm == tramp_label {
			tramp_at = i
		}
	}
	testing.expect(t, tramp_at > ret_at && ret_at >= 0, "trampoline is not after the fallthrough Ret")
	if tramp_at < 0 || tramp_at + 2 >= len(fn.insts) {
		testing.expect(t, false, "trampoline block is truncated")
		return
	}
	restore := fn.insts[tramp_at + 1]
	testing.expect_value(t, restore.op, M_Op.Mov_Imm)
	testing.expect_value(t, restore.imm, i64(9))
	testing.expect(t, ra_operand_eq(restore.dst, m_gp(Reg(head_reg))), "trampoline restore does not write the head register")
	testing.expect_value(t, fn.insts[tramp_at + 2].op, M_Op.Jmp)
	testing.expect_value(t, fn.insts[tramp_at + 2].imm, i64(1))
}

// A loop-carried constant whose rematerialized tail would also serve a use
// in a block the split point does not dominate (the early-exit block below,
// reached by a branch from before the loop and laid out after it - the OLS
// add_return_hints shape, M8.165) must not split rematerialized: the
// boundary-dominance invariant the machine verifier checks (every use
// dominated by the last location boundary before it) cannot be proven for
// the tail, so the split declines and the value spills as a whole segment
// instead (its at-def store dominates every read). Allocation runs with
// the verifier on, as in the M8.151 shapes above.
@(test)
test_loop_carried_const_undominated_tail_use_declines_remat_split :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(seed), a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(carried), imm = 9})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 2, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(carried), b = m_vreg(seed)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 4 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Label, imm = 2})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried has no segment")
	if head < 0 {
		return
	}
	// No rematerialized tail and no loop-split marking: the whole value
	// spilled, so every use reads the slot its at-def store wrote.
	count := 0
	for s := head; s >= 0; s = alloc.segs[s].next {
		count += 1
		testing.expectf(t, alloc.segs[s].state != Ra_Seg_State.Remat, "carried segment %d is rematerialized despite the undominated tail use", s)
		testing.expectf(t, !alloc.segs[s].loop_split, "carried segment %d is marked as a loop split", s)
	}
	testing.expect_value(t, count, 1)
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.Slot)
}

// The Addr shape of the rematerialized split (M8.151): an Alloca-defined
// loop-carried value. Its tail keeps the plain spill slot (the at-def
// store feeds the tail-region uses, and a .Remat tail cannot serve Addr
// uses, which need a register, not an immediate), but the latch restore
// re-emits the Alloca definition into the head register instead of
// loading the slot.
@(test)
test_loop_carried_addr_splits_inside_loop :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(seed), a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(carried), size = 32, align = 8})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(carried), b = m_vreg(seed)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 4 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.GP)
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[tail].loc.kind, M_Loc_Kind.Slot)
	testing.expect_value(t, alloc.segs[tail].next, -1)
	head_reg := alloc.segs[head].loc.reg

	// The restore re-emits the Alloca definition into the head register
	// immediately before the latch jump.
	restore_at := -1
	for inst, i in fn.insts {
		if inst.op == .Jmp && inst.imm == 1 && i > 0 {
			prev := fn.insts[i - 1]
			if prev.op == .Alloca && ra_operand_eq(prev.dst, m_gp(Reg(head_reg))) {
				restore_at = i
			}
		}
	}
	testing.expect(t, restore_at >= 0, "no re-emitted Alloca restore before the latch jump")
}

// The 2-word shape of test_loop_carried_value_splits_inside_loop (M8.137):
// ra_loop_split_plan approves a Pair_Int victim too - the head keeps its
// register pair up to the split point, the tail lives in its 16-byte slot
// pair, both head registers are reserved against header-live-in values and
// freed for body values, and the rewrite restores BOTH words from the slot
// pair (word 1 from slot-8) immediately before the unconditional latch jump.
// Both words are defined before the loop and used at the header and after
// the pressure point, so the verifier (verify=true) checks the pair shape.
@(test)
test_loop_carried_pair_splits_inside_loop :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn, .Pair_Int)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(seed), imm = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg_word(carried, 0), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg_word(carried, 1), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	// Header-region uses of both words (before any split point inside the loop).
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg_word(carried, 0), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 1)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	// Six rounds, each value used twice per round (a = b = v): the pressure
	// values' weight density stays clearly above half the pair's, so the
	// pair - used only at the header and the tail - is the eviction victim.
	for _ in 0 ..< 6 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v), b = m_vreg(v)})
		}
	}
	// Tail uses of both words, after the pressure point, in the same block.
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 0)})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 1)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried pair has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried pair head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.GP)
	testing.expect(t, alloc.segs[head].loc.reg2 != 0 && alloc.segs[head].loc.reg2 != alloc.segs[head].loc.reg, "carried pair head does not hold a register pair")
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried pair was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[tail].loc.kind, M_Loc_Kind.Slot)
	testing.expect_value(t, alloc.segs[tail].next, -1)
	testing.expect(t, alloc.splits >= 1, "no split was recorded")
	head_reg := alloc.segs[head].loc.reg
	head_reg2 := alloc.segs[head].loc.reg2
	slot := alloc.segs[tail].loc.slot

	// Both words of the tail live in the slot pair: rewritten operands read
	// word 0 at the slot and word 1 at slot-8 somewhere in the function.
	slot0_seen, slot1_seen := false, false
	for inst in fn.insts {
		for op in ([4]M_Operand{inst.dst, inst.a, inst.b, inst.c}) {
			if op.kind == .Frame && op.disp == slot {
				slot0_seen = true
			}
			if op.kind == .Frame && op.disp == slot - 8 {
				slot1_seen = true
			}
		}
	}
	testing.expect(t, slot0_seen, "no rewritten operand uses the pair slot word 0")
	testing.expect(t, slot1_seen, "no rewritten operand uses the pair slot word 1 (slot-8)")

	// Both freed header registers are reused by body values.
	reused0, reused1 := false, false
	for v in vals {
		s := alloc.seg_head[int(v)]
		if s >= 0 && alloc.segs[s].state == .Active && alloc.segs[s].loc.kind == .GP {
			if alloc.segs[s].loc.reg == head_reg || alloc.segs[s].loc.reg2 == head_reg {
				reused0 = true
			}
			if alloc.segs[s].loc.reg == head_reg2 || alloc.segs[s].loc.reg2 == head_reg2 {
				reused1 = true
			}
		}
	}
	testing.expectf(t, reused0, "no body value reused the freed header register %d (reg2 %d)", head_reg, head_reg2)
	testing.expectf(t, reused1, "no body value reused the freed header register %d (reg %d)", head_reg2, head_reg)

	// The restore moves sit immediately before the latch jump: the two
	// instructions before it are slot->head_reg (word 0) and
	// (slot-8)->head_reg2 (word 1), in either order.
	restore0, restore1 := false, false
	for inst, i in fn.insts {
		if inst.op == .Jmp && inst.imm == 1 && i >= 2 {
			for k in i - 2 ..< i {
				prev := fn.insts[k]
				if prev.op == .Mov && prev.a.kind == .Frame && prev.a.disp == slot && ra_operand_eq(prev.dst, m_gp(Reg(head_reg))) {
					restore0 = true
				}
				if prev.op == .Mov && prev.a.kind == .Frame && prev.a.disp == slot - 8 && ra_operand_eq(prev.dst, m_gp(Reg(head_reg2))) {
					restore1 = true
				}
			}
		}
	}
	testing.expect(t, restore0, "no word-0 slot->register restore before the latch jump")
	testing.expect(t, restore1, "no word-1 slot->register restore before the latch jump")
}

// The conditional-latch shape of the 2-word test above (M8.144): the Jcc to
// the header is redirected to a trampoline after the fallthrough Ret, and
// the trampoline restores BOTH pair words (word 1 from slot-8) before
// jumping back to the header.
@(test)
test_loop_carried_pair_splits_on_conditional_latch :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn)
	carried := tv(&fn, .Pair_Int)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(seed), imm = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg_word(carried, 0), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg_word(carried, 1), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg_word(carried, 0), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 1)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 6 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 0)})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 1)})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_vreg(out)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried pair has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried pair head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.GP)
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried pair was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[tail].loc.kind, M_Loc_Kind.Slot)
	head_reg := alloc.segs[head].loc.reg
	head_reg2 := alloc.segs[head].loc.reg2
	slot := alloc.segs[tail].loc.slot

	// The Jcc targets the trampoline; both restores sit in the trampoline
	// block after the fallthrough Ret, followed by the jump to the header.
	jcc_at := -1
	tramp_label: i64 = -1
	ret_at := -1
	tramp_at := -1
	for inst, i in fn.insts {
		if inst.op == .Ret && ret_at < 0 {
			ret_at = i
		}
		if inst.op == .Jcc && inst.imm != 1 && jcc_at < 0 {
			jcc_at = i
			tramp_label = inst.imm
		}
	}
	testing.expect(t, jcc_at > 0, "no redirected conditional branch to a trampoline")
	if jcc_at <= 0 {
		return
	}
	testing.expect_value(t, fn.insts[jcc_at + 1].op, M_Op.Ret)
	for inst, i in fn.insts {
		if inst.op == .Label && inst.imm == tramp_label {
			tramp_at = i
		}
	}
	testing.expect(t, tramp_at > ret_at && ret_at >= 0, "trampoline is not after the fallthrough Ret")
	if tramp_at < 0 {
		return
	}
	restore0, restore1 := false, false
	for k in tramp_at + 1 ..< len(fn.insts) {
		inst := fn.insts[k]
		if inst.op == .Jmp {
			testing.expect_value(t, inst.imm, i64(1))
			break
		}
		if inst.op == .Mov && inst.a.kind == .Frame && inst.a.disp == slot && ra_operand_eq(inst.dst, m_gp(Reg(head_reg))) {
			restore0 = true
		}
		if inst.op == .Mov && inst.a.kind == .Frame && inst.a.disp == slot - 8 && ra_operand_eq(inst.dst, m_gp(Reg(head_reg2))) {
			restore1 = true
		}
	}
	testing.expect(t, restore0, "no word-0 slot->register restore in the trampoline")
	testing.expect(t, restore1, "no word-1 slot->register restore in the trampoline")
}

// The Pair_Float (complex128-class) shape of the test above: same split,
// but the head register pair, the reservation and both latch restores are
// in the XMM bank. The pressure values are floats so the XMM registers are
// the contended resource.
@(test)
test_loop_carried_pair_float_splits_inside_loop :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	seed := tv(&fn, .Float)
	carried := tv(&fn, .Pair_Float)
	out := tv(&fn, .Float)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.F64, dst = m_vreg(seed), imm = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg_word(carried, 0), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg_word(carried, 1), a = m_vreg(seed), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(out), a = m_vreg_word(carried, 0), b = m_vreg(seed)})
	m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 1)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn, .Float)
		m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 6 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(out), a = m_vreg(v), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 0)})
	m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(out), a = m_vreg(out), b = m_vreg_word(carried, 1)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried float pair has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried float pair head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.XMM)
	testing.expect(t, alloc.segs[head].loc.reg2 != 0 && alloc.segs[head].loc.reg2 != alloc.segs[head].loc.reg, "carried float pair head does not hold a register pair")
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried float pair was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[tail].loc.kind, M_Loc_Kind.Slot)
	testing.expect_value(t, alloc.segs[tail].next, -1)
	head_reg := alloc.segs[head].loc.reg
	head_reg2 := alloc.segs[head].loc.reg2
	slot := alloc.segs[tail].loc.slot

	// Both freed header XMM registers are reused by body values.
	reused0, reused1 := false, false
	for v in vals {
		s := alloc.seg_head[int(v)]
		if s >= 0 && alloc.segs[s].state == .Active && alloc.segs[s].loc.kind == .XMM {
			if alloc.segs[s].loc.reg == head_reg || alloc.segs[s].loc.reg2 == head_reg {
				reused0 = true
			}
			if alloc.segs[s].loc.reg == head_reg2 || alloc.segs[s].loc.reg2 == head_reg2 {
				reused1 = true
			}
		}
	}
	testing.expectf(t, reused0, "no body value reused the freed header XMM %d (reg2 %d)", head_reg, head_reg2)
	testing.expectf(t, reused1, "no body value reused the freed header XMM %d (reg %d)", head_reg2, head_reg)

	// Both restore moves sit immediately before the latch jump.
	restore0, restore1 := false, false
	for inst, i in fn.insts {
		if inst.op == .Jmp && inst.imm == 1 && i >= 2 {
			for k in i - 2 ..< i {
				prev := fn.insts[k]
				if prev.op == .Mov && prev.a.kind == .Frame && prev.a.disp == slot && ra_operand_eq(prev.dst, m_xmm(Xmm(head_reg))) {
					restore0 = true
				}
				if prev.op == .Mov && prev.a.kind == .Frame && prev.a.disp == slot - 8 && ra_operand_eq(prev.dst, m_xmm(Xmm(head_reg2))) {
					restore1 = true
				}
			}
		}
	}
	testing.expect(t, restore0, "no word-0 slot->XMM restore before the latch jump")
	testing.expect(t, restore1, "no word-1 slot->XMM restore before the latch jump")
}

// The Vec128 shape of the test above (M8.145): a 16-byte SIMD value is one
// whole XMM register but a 16-byte slot. The head keeps its one XMM register
// (reg2 stays the no-partner sentinel, no second reservation), the tail
// lives in its 16-byte slot, one reservation covers the head register
// against header-live-in values, and the restore is a single 16-byte move
// (typed Vec128, Frame -> XMM) immediately before the latch jump.
@(test)
test_loop_carried_vec128_splits_inside_loop :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)

	fn: M_Function
	defer m_function_destroy(&fn)
	fn.tt = &tt
	vec_t := types.add_simd(&tt, types.F32, 4)
	seed := tv(&fn, .Float)
	carried := m_new_vreg(&fn, .Vec128, vec_t)
	outv := m_new_vreg(&fn, .Vec128, vec_t)
	out := tv(&fn, .Float)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.F64, dst = m_vreg(seed), imm = 3})
	m_emit(&fn, M_Instr{op = .Mov, type = vec_t, dst = m_vreg(carried), a = m_xmm(.XMM0)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	// Header-region uses of carried (before any split point inside the loop).
	m_emit(&fn, M_Instr{op = .Add, type = vec_t, dst = m_vreg(outv), a = m_vreg(carried), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Add, type = vec_t, dst = m_vreg(outv), a = m_vreg(outv), b = m_vreg(carried)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn, .Float)
		m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	// Six rounds, each value used twice per round (a = b = v): the pressure
	// values' weight density stays clearly above the carried value's, so the
	// Vec128 - used only at the header and the tail - is the eviction victim.
	for _ in 0 ..< 6 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(out), a = m_vreg(v), b = m_vreg(v)})
		}
	}
	// Tail use of carried, after the pressure point, in the same block.
	m_emit(&fn, M_Instr{op = .Add, type = vec_t, dst = m_vreg(outv), a = m_vreg(outv), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried Vec128 has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried Vec128 head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.XMM)
	testing.expect_value(t, alloc.segs[head].loc.reg2, u8(0))
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried Vec128 was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[tail].loc.kind, M_Loc_Kind.Slot)
	testing.expect_value(t, alloc.segs[tail].next, -1)
	testing.expect(t, alloc.splits >= 1, "no split was recorded")
	head_reg := alloc.segs[head].loc.reg
	slot := alloc.segs[tail].loc.slot

	// The tail lives in its 16-byte slot: rewritten operands read the whole
	// slot (one Frame operand at the slot distance, never slot-8).
	slot_seen := false
	for inst in fn.insts {
		for op in ([4]M_Operand{inst.dst, inst.a, inst.b, inst.c}) {
			if op.kind == .Frame && op.disp == slot {
				slot_seen = true
			}
		}
	}
	testing.expect(t, slot_seen, "no rewritten operand uses the Vec128 tail slot")

	// The freed header XMM register is reused by a body value.
	reused := false
	for v in vals {
		s := alloc.seg_head[int(v)]
		if s >= 0 && alloc.segs[s].state == .Active && alloc.segs[s].loc.kind == .XMM && alloc.segs[s].loc.reg == head_reg {
			reused = true
		}
	}
	testing.expect(t, reused, "no body value reused the freed header XMM register")

	// The restore move sits immediately before the latch jump: one 16-byte
	// Vec128-typed slot -> head XMM move.
	restore_at := -1
	for inst, i in fn.insts {
		if inst.op == .Jmp && inst.imm == 1 && i > 0 {
			prev := fn.insts[i - 1]
			if prev.op == .Mov && prev.type == vec_t && ra_operand_eq(prev.dst, m_xmm(Xmm(head_reg))) && prev.a.kind == .Frame && prev.a.disp == slot {
				restore_at = i
			}
		}
	}
	testing.expect(t, restore_at >= 0, "no 16-byte slot->XMM restore before the latch jump")
}

// The conditional-latch shape of the Vec128 test above (M8.145): the Jcc to
// the header is redirected to a trampoline after the fallthrough Ret, and
// the trampoline restores the whole Vec128 with one 16-byte move before
// jumping back to the header.
@(test)
test_loop_carried_vec128_splits_on_conditional_latch :: proc(t: ^testing.T) {
	tt: types.Table
	types.table_init(&tt)
	defer types.table_destroy(&tt)

	fn: M_Function
	defer m_function_destroy(&fn)
	fn.tt = &tt
	vec_t := types.add_simd(&tt, types.F32, 4)
	seed := tv(&fn, .Float)
	carried := m_new_vreg(&fn, .Vec128, vec_t)
	outv := m_new_vreg(&fn, .Vec128, vec_t)
	out := tv(&fn, .Float)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.F64, dst = m_vreg(seed), imm = 3})
	m_emit(&fn, M_Instr{op = .Mov, type = vec_t, dst = m_vreg(carried), a = m_xmm(.XMM0)})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Add, type = vec_t, dst = m_vreg(outv), a = m_vreg(carried), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Add, type = vec_t, dst = m_vreg(outv), a = m_vreg(outv), b = m_vreg(carried)})
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(&fn, .Float)
		m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(vals[i]), a = m_vreg(seed), b = m_vreg(seed)})
	}
	for _ in 0 ..< 6 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.F64, dst = m_vreg(out), a = m_vreg(v), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Add, type = vec_t, dst = m_vreg(outv), a = m_vreg(outv), b = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Test, type = types.F64, a = m_vreg(out)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(carried)]
	testing.expect(t, head >= 0, "carried Vec128 has no segment")
	if head < 0 {
		return
	}
	testing.expect(t, alloc.segs[head].loop_split, "carried Vec128 head is not marked as a loop split")
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	testing.expect_value(t, alloc.segs[head].loc.kind, M_Loc_Kind.XMM)
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "carried Vec128 was not split inside the loop")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	testing.expect_value(t, alloc.segs[tail].loc.kind, M_Loc_Kind.Slot)
	head_reg := alloc.segs[head].loc.reg
	slot := alloc.segs[tail].loc.slot

	// The Jcc targets the trampoline; one 16-byte restore sits in the
	// trampoline block after the fallthrough Ret, followed by the jump to
	// the header.
	jcc_at := -1
	tramp_label: i64 = -1
	ret_at := -1
	tramp_at := -1
	for inst, i in fn.insts {
		if inst.op == .Ret && ret_at < 0 {
			ret_at = i
		}
		if inst.op == .Jcc && inst.imm != 1 && jcc_at < 0 {
			jcc_at = i
			tramp_label = inst.imm
		}
	}
	testing.expect(t, jcc_at > 0, "no redirected conditional branch to a trampoline")
	if jcc_at <= 0 {
		return
	}
	testing.expect_value(t, fn.insts[jcc_at + 1].op, M_Op.Ret)
	for inst, i in fn.insts {
		if inst.op == .Label && inst.imm == tramp_label {
			tramp_at = i
		}
	}
	testing.expect(t, tramp_at > ret_at && ret_at >= 0, "trampoline is not after the fallthrough Ret")
	if tramp_at < 0 || tramp_at + 2 >= len(fn.insts) {
		testing.expect(t, false, "trampoline block is truncated")
		return
	}
	restore := fn.insts[tramp_at + 1]
	testing.expect_value(t, restore.op, M_Op.Mov)
	testing.expect_value(t, restore.type, vec_t)
	testing.expect(t, ra_operand_eq(restore.dst, m_xmm(Xmm(head_reg))), "trampoline restore does not write the head XMM register")
	testing.expect(t, restore.a.kind == .Frame && restore.a.disp == slot, "trampoline restore does not read the tail slot as one 16-byte operand")
	testing.expect_value(t, fn.insts[tramp_at + 2].op, M_Op.Jmp)
	testing.expect_value(t, fn.insts[tramp_at + 2].imm, i64(1))
}

// A split must keep its spill store and first reload on one straight-line
// path. Here a long-lived value is evicted under pressure inside one branch
// while its next use sits in the join block: another path reaches the join
// without executing the store, so the value must not be split at all (it is
// spilled into a slot instead, or kept).
@(test)
test_split_never_separates_store_from_reload_across_blocks :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	carried := tv(&fn)
	cond := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(cond), imm = 1})
	// carried is not a constant: it cannot be rematerialized away, it must be
	// either kept in a register or spilled.
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(carried), a = m_vreg(cond), b = m_vreg(cond)})
	// 16 values defined before the branch and used at the join, so they stay
	// live across it and force an eviction. (Defined on every path into the
	// join: the verifier's liveness check rejects use-before-def shapes.)
	vals: [16]VReg
	for i in 0 ..< 16 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(cond), b = m_vreg(cond)})
	}
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_vreg(cond)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 2, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 2})
	m_emit(&fn, M_Instr{op = .Label, imm = 2})
	// Many uses per value make their intervals expensive to spill, so the
	// long-lived carried value (one use, at the very end) is the eviction
	// victim at the pressure point.
	for _ in 0 ..< 16 {
		for v in vals {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(out), b = m_vreg(v)})
		}
	}
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(out), a = m_vreg(carried)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	count := 0
	s := alloc.seg_head[int(carried)]
	for s >= 0 {
		count += 1
		s = alloc.segs[s].next
	}
	testing.expect_value(t, count, 1)
}

// The split-point rule around loops: a value live at the header may only be
// split at or before the header or after the latch; a value defined inside the
// loop body is redefined every iteration and can split anywhere.
@(test)
test_split_point_loop_rule :: proc(t: ^testing.T) {
	loops := []Ra_Loop{{header = 10, latch_end = 40}}
	spanning := Ra_Seg{start = 4, end = 50}
	testing.expect(t, ra_split_unsafe(spanning.start, 20, loops), "split inside a spanned loop accepted")
	testing.expect(t, ra_split_unsafe(spanning.start, 40, loops), "split at the latch accepted")
	testing.expect(t, !ra_split_unsafe(spanning.start, 10, loops), "split at the loop header rejected")
	testing.expect(t, !ra_split_unsafe(spanning.start, 8, loops), "split before the loop rejected")
	testing.expect(t, !ra_split_unsafe(spanning.start, 41, loops), "split after the loop rejected")
	inside := Ra_Seg{start = 15, end = 50}
	testing.expect(t, !ra_split_unsafe(inside.start, 20, loops), "split of a loop-local value rejected")
	// A split tail that starts at a use inside the loop still belongs to a
	// loop-carried value: its interval starts at the header or before.
	tail := Ra_Seg{start = 20, end = 50}
	testing.expect(t, ra_split_unsafe(spanning.start, 30, loops), "split of a loop-carried tail accepted")
}

// A constant used once is rematerialized as an immediate instead of taking a
// register: its defining move is dropped by the rewrite.
@(test)
test_linear_remat_single_use_const :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	c := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(c), imm = 5})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(out), a = m_vreg(c)})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)
	testing.expect_value(t, alloc.segs[alloc.seg_head[int(c)]].state, Ra_Seg_State.Remat)

	// Two uses: the register pays for itself and the constant is kept.
	fn2: M_Function
	defer m_function_destroy(&fn2)
	c2 := tv(&fn2)
	o2 := tv(&fn2)
	m_emit(&fn2, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(c2), imm = 5})
	m_emit(&fn2, M_Instr{op = .Add, type = types.INT, dst = m_vreg(o2), a = m_vreg(c2), b = m_vreg(c2)})
	m_emit(&fn2, M_Instr{op = .Add, type = types.INT, dst = m_vreg(o2), a = m_vreg(o2), b = m_vreg(c2)})
	m_emit(&fn2, M_Instr{op = .Ret})
	alloc2 := allocate_mir(&fn2, 0, .Linear, true)
	defer m_alloc_destroy(&alloc2)
	testing.expect_value(t, alloc2.segs[alloc2.seg_head[int(c2)]].state, Ra_Seg_State.Active)
}

// A vreg defined twice with different immediates must not be rematerialized:
// the rewrite replays one defining instruction, so it would collapse both
// definitions to the same constant.
@(test)
test_linear_no_remat_multi_def :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	v := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(v), imm = 1})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(v), imm = 2})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(out), a = m_vreg(v)})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)
	testing.expect(t, alloc.segs[alloc.seg_head[int(v)]].state != Ra_Seg_State.Remat, "multiply-defined vreg was rematerialized")
}

// --- Machine verifier ---

// build_pressure_fn emits a function that forces spills and splits: 20 values
// live at once across a call, plus a 2-word value and a loop back edge.
@(private)
build_pressure_fn :: proc(fn: ^M_Function) {
	vals: [20]VReg
	for i in 0 ..< 20 {
		vals[i] = tv(fn)
	}
	pair := tv(fn, .Pair_Int)
	loop := tv(fn)
	m_emit(fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(loop), imm = 0})
	m_emit(fn, M_Instr{op = .Label, imm = 1})
	for v, i in vals {
		m_emit(fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(v), imm = i64(i)})
	}
	m_emit(fn, M_Instr{op = .Call})
	m_emit(fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(pair), imm = 0})
	for v in vals {
		m_emit(fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[0]), a = m_vreg(vals[0]), b = m_vreg(v)})
	}
	m_emit(fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(loop), a = m_vreg(loop), b = m_vreg(pair)})
	m_emit(fn, M_Instr{op = .Jmp, imm = 1})
	m_emit(fn, M_Instr{op = .Ret})
}

@(test)
test_verifier_accepts_real_allocation :: proc(t: ^testing.T) {
	// allocate_mir with verify=true aborts on any verifier error, so reaching
	// the end of each iteration is the assertion.
	for mode in ([]Regalloc_Mode{.Linear, .Spill}) {
		fn: M_Function
		build_pressure_fn(&fn)
		alloc := allocate_mir(&fn, 0, mode, true)
		testing.expectf(t, alloc.vregs > 0, "%v: no vregs allocated", mode)
		m_alloc_destroy(&alloc)
		m_function_destroy(&fn)
	}
}

@(test)
test_verifier_rejects_register_overlap :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	a := tv(&fn)
	b := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(a), imm = 1})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(b), imm = 2})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(a), a = m_vreg(a), b = m_vreg(b)})
	m_emit(&fn, M_Instr{op = .Ret})

	// Hand-made allocation: both values live over the add in the same register.
	alloc := M_Alloc{mode = .Linear, frame_size = 16}
	defer m_alloc_destroy(&alloc)
	alloc.locs = make([]M_Loc, 2)
	alloc.locs[0] = M_Loc{kind = .GP, reg = u8(Reg.RSI)}
	alloc.locs[1] = M_Loc{kind = .GP, reg = u8(Reg.RSI)}
	alloc.seg_head = make([]int, 2)
	alloc.segs = make([]Ra_Seg, 2)
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 1, end = 5, state = .Active, loc = alloc.locs[0], next = -1}
	alloc.segs[1] = Ra_Seg{vreg = 1, start = 3, end = 4, state = .Active, loc = alloc.locs[1], next = -1}
	alloc.seg_head[0] = 0
	alloc.seg_head[1] = 1

	errs := verify_allocation(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	found := false
	for e in errs {
		if len(e) > 0 && index_of_substr(e, "both live") {
			found = true
		}
	}
	testing.expect(t, found, "verifier accepted two live values in one register")
}

@(test)
test_verifier_rejects_undominated_store :: proc(t: ^testing.T) {
	// v is defined in one arm of a diamond and used after the join. A split
	// that stores v into its slot in the arm leaves the other arm reading
	// the slot without the store: the verifier must reject it.
	fn: M_Function
	defer m_function_destroy(&fn)
	v := tv(&fn)
	m_emit(&fn, M_Instr{op = .Label, imm = 0})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 3})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	// One arm defines v.
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RAX)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 3})
	m_emit(&fn, M_Instr{op = .Label, imm = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_gp(.RBX), a = m_vreg(v), b = m_vreg(v)})
	m_emit(&fn, M_Instr{op = .Ret})

	// Hand-made allocation: the head holds v in a register up to the
	// definition's end, the tail lives in a slot from the definition on.
	alloc := M_Alloc{mode = .Linear, frame_size = 16}
	defer m_alloc_destroy(&alloc)
	alloc.locs = make([]M_Loc, 1)
	alloc.locs[0] = M_Loc{kind = .GP, reg = u8(Reg.RSI)}
	alloc.seg_head = make([]int, 1)
	alloc.segs = make([]Ra_Seg, 2)
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 0, end = 11, state = .Active, loc = alloc.locs[0], next = 1}
	alloc.segs[1] = Ra_Seg{vreg = 0, start = 11, end = 17, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1}
	alloc.seg_head[0] = 0

	errs := verify_allocation(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	found := false
	for e in errs {
		if len(e) > 0 && index_of_substr(e, "not dominated") {
			found = true
		}
	}
	testing.expect(t, found, "verifier accepted a spill store that does not dominate a read")
}

@(private)
index_of_substr :: proc(text, needle: string) -> bool {
	for i in 0 ..= len(text) - len(needle) {
		if i >= 0 && text[i:i + len(needle)] == needle {
			return true
		}
	}
	return false
}

// --- Parallel moves ---

// simulate_moves runs the resolved move list on a register file and returns
// the final contents, so tests check parallel-copy semantics rather than one
// particular legal ordering.
@(private)
simulate_moves :: proc(res: []M_Move, initial: [16]int) -> [16]int {
	regs := initial
	for mv in res {
		regs[int(mv.dst.id)] = regs[int(mv.src.id)]
	}
	return regs
}

@(test)
test_resolve_moves_cycle :: proc(t: ^testing.T) {
	// RDI <-> RSI swap: a cycle that must go through the scratch register.
	moves := []M_Move{
		{dst = m_gp(.RDI), src = m_gp(.RSI)},
		{dst = m_gp(.RSI), src = m_gp(.RDI)},
	}
	res := resolve_moves(moves)
	defer delete(res)

	initial: [16]int
	initial[int(Reg.RDI)] = 1
	initial[int(Reg.RSI)] = 2
	got := simulate_moves(res[:], initial)
	testing.expect_value(t, got[int(Reg.RDI)], 2)
	testing.expect_value(t, got[int(Reg.RSI)], 1)
}

@(test)
test_resolve_moves_cycle_save_type :: proc(t: ^testing.T) {
	// RDI <-> RSI swap where the move writing RDI is 32-bit but the value
	// currently in RDI is read by a 64-bit (pointer) move. The cycle-breaking
	// save must use the reader's type: normalizing the saved context pointer
	// as a 32-bit integer truncates it.
	moves := []M_Move{
		{dst = m_gp(.RDI), src = m_gp(.RSI), type_id = types.U32},
		{dst = m_gp(.RSI), src = m_gp(.RDI), type_id = types.RAWPTR},
	}
	res := resolve_moves(moves)
	defer delete(res)

	for mv in res {
		if mv.src.kind == .GP && mv.src.id == u32(Reg.RDI) && mv.dst.kind == .GP && mv.dst.id != u32(Reg.RSI) {
			testing.expect_value(t, mv.type_id, types.RAWPTR)
			return
		}
	}
	testing.expect(t, false, "no cycle save of RDI in the resolved moves")
}

@(test)
test_resolve_moves_order :: proc(t: ^testing.T) {
	// RDI <- RSI and RSI <- RAX: the read of RSI must happen before RSI is
	// overwritten, whatever the emitted order is.
	moves := []M_Move{
		{dst = m_gp(.RDI), src = m_gp(.RSI)},
		{dst = m_gp(.RSI), src = m_gp(.RAX)},
	}
	res := resolve_moves(moves)
	defer delete(res)

	initial: [16]int
	initial[int(Reg.RDI)] = 1
	initial[int(Reg.RSI)] = 2
	initial[int(Reg.RAX)] = 3
	got := simulate_moves(res[:], initial)
	testing.expect_value(t, got[int(Reg.RDI)], 2)
	testing.expect_value(t, got[int(Reg.RSI)], 3)
}

@(test)
test_resolve_moves_self :: proc(t: ^testing.T) {
	moves := []M_Move{
		{dst = m_gp(.RDI), src = m_gp(.RDI)},
		{dst = m_gp(.RSI), src = m_gp(.RDX)},
	}
	res := resolve_moves(moves)
	defer delete(res)
	testing.expect_value(t, len(res), 1)
	if len(res) == 1 {
		testing.expect_value(t, Reg(res[0].dst.id), Reg.RSI)
	}
}

// simulate_moves_mem runs a resolved move list with a frame temporary: a
// Frame operand addresses an 8-byte word in `frame_mem` (indexed by disp/8).
@(private)
simulate_moves_mem :: proc(res: []M_Move, initial: [16]int, frame_initial: int) -> (regs: [16]int, frame: int) {
	regs = initial
	frame = frame_initial
	for mv in res {
		val := mv.src.kind == .Frame ? frame : regs[int(mv.src.id)]
		if mv.dst.kind == .Frame {
			frame = val
		} else {
			regs[int(mv.dst.id)] = val
		}
	}
	return
}

@(test)
test_resolve_moves_frame_scratch :: proc(t: ^testing.T) {
	// A swap can break its cycle through the allocator's frame temp, leaving
	// every register (including R11) free for allocation.
	moves := []M_Move{
		{dst = m_gp(.RDI), src = m_gp(.RSI)},
		{dst = m_gp(.RSI), src = m_gp(.RDI)},
	}
	scratch := m_frame(8)
	res := resolve_moves(moves, scratch)
	defer delete(res)
	initial: [16]int
	initial[int(Reg.RDI)] = 1
	initial[int(Reg.RSI)] = 2
	got, frame := simulate_moves_mem(res[:], initial, 99)
	testing.expect_value(t, got[int(Reg.RDI)], 2)
	testing.expect_value(t, got[int(Reg.RSI)], 1)
	// The frame temp holds the saved word (dead after the group).
	testing.expect_value(t, frame, 1)
	used_frame := false
	for mv in res {
		if mv.dst.kind == .GP {
			testing.expect(t, mv.dst.id == u32(Reg.RDI) || mv.dst.id == u32(Reg.RSI), "resolved move used an unexpected register")
		}
		if mv.src.kind == .GP {
			testing.expect(t, mv.src.id == u32(Reg.RDI) || mv.src.id == u32(Reg.RSI), "resolved move read an unexpected register")
		}
		if mv.dst.kind == .Frame || mv.src.kind == .Frame {
			used_frame = true
		}
	}
	testing.expect(t, used_frame, "cycle was not broken through the frame temp")
}

@(test)
test_r11_xmm15_allocatable :: proc(t: ^testing.T) {
	// 16 simultaneous GP values: all 12 scratch-free GP registers (including
	// R11) must be used rather than falling back to spills at 11.
	fn: M_Function
	defer m_function_destroy(&fn)
	base := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(base), a = m_gp(.RSI)})
	vals: [16]VReg
	for i in 0 ..< 16 {
		vals[i] = tv(&fn)
		if i == 0 {
			m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(vals[0]), a = m_vreg(base)})
		} else {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(vals[i]), a = m_vreg(vals[i - 1]), b = m_vreg(base)})
		}
	}
	sum := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(sum), a = m_vreg(vals[0])})
	for v in vals[1:] {
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(sum), a = m_vreg(sum), b = m_vreg(v)})
	}
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RAX), a = m_vreg(sum)})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)
	used_r11 := false
	for s in alloc.segs {
		if s.state == .Active && s.loc.kind == .GP && s.loc.reg == u8(Reg.R11) {
			used_r11 = true
		}
	}
	testing.expect(t, used_r11, "R11 was not used under GP pressure")

	// The same for XMM15 with 16 live float values (all 14 scratch-free XMM
	// registers including XMM15 must be available).
	ffn: M_Function
	defer m_function_destroy(&ffn)
	fbase := tv(&ffn, .Float)
	m_emit(&ffn, M_Instr{op = .Mov, type = types.F64, dst = m_vreg(fbase), a = m_xmm(.XMM2)})
	fvals: [16]VReg
	for i in 0 ..< 16 {
		fvals[i] = tv(&ffn, .Float)
		if i == 0 {
			m_emit(&ffn, M_Instr{op = .Mov, type = types.F64, dst = m_vreg(fvals[0]), a = m_vreg(fbase)})
		} else {
			m_emit(&ffn, M_Instr{op = .FAdd, type = types.F64, dst = m_vreg(fvals[i]), a = m_vreg(fvals[i - 1]), b = m_vreg(fbase)})
		}
	}
	fsum := tv(&ffn, .Float)
	m_emit(&ffn, M_Instr{op = .Mov, type = types.F64, dst = m_vreg(fsum), a = m_vreg(fvals[0])})
	for v in fvals[1:] {
		m_emit(&ffn, M_Instr{op = .FAdd, type = types.F64, dst = m_vreg(fsum), a = m_vreg(fsum), b = m_vreg(v)})
	}
	m_emit(&ffn, M_Instr{op = .Ret})
	falloc := allocate_mir(&ffn, 0, .Linear, true)
	defer m_alloc_destroy(&falloc)
	used_xmm15 := false
	for s in falloc.segs {
		if s.state == .Active && s.loc.kind == .XMM && s.loc.reg == u8(Xmm.XMM15) {
			used_xmm15 = true
		}
	}
	testing.expect(t, used_xmm15, "XMM15 was not used under XMM pressure")
}

// A spilled value defined by a parallel-move group gets its slot store
// right after the group, for every group member - not only the first.
// Phi edge copies define their destinations as second and later group
// moves; missing those left the slot to a split-point boundary store,
// which reads whatever the head register holds at the split point.
@(test)
test_spill_store_after_group_definition :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	first := tv(&fn)
	v := tv(&fn)
	sum := tv(&fn)
	out := tv(&fn)
	// v is the second member of the group.
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(first), a = m_gp(.RSI), par = 7})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RDI), par = 7})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(sum), a = m_vreg(first)})
	vals: [18]VReg
	for i in 0 ..< 18 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(vals[i]), a = m_gp(.RSI)})
	}
	// Each temp is used three times (an expensive interval to spill); v is
	// used once at the very end, so pressure evicts v by splitting it.
	for vreg in vals {
		for _ in 0 ..< 3 {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(sum), a = m_vreg(sum), b = m_vreg(vreg)})
		}
	}
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(out), a = m_vreg(v)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	head := alloc.seg_head[int(v)]
	testing.expect_value(t, alloc.segs[head].state, Ra_Seg_State.Active)
	tail := alloc.segs[head].next
	testing.expect(t, tail >= 0, "v was not split")
	if tail < 0 {
		return
	}
	testing.expect_value(t, alloc.segs[tail].state, Ra_Seg_State.Spilled)
	slot := alloc.segs[tail].loc.slot

	// The slot store must sit right after the group (the first few
	// rewritten instructions), not at the split point under pressure.
	store_idx := -1
	for inst, i in fn.insts {
		if inst.op == .Mov && inst.dst.kind == .Frame && inst.dst.disp == slot {
			store_idx = i
			break
		}
	}
	testing.expectf(t, store_idx >= 0 && store_idx <= 3, "slot store for group-defined v at rewritten index %d, want right after the group", store_idx)
}

// A split whose remainder has no uses must still keep the remainder when a
// definition lives there: the definition writes the vreg and the encoder needs
// a location for every operand. Without mem2reg dead definitions survive
// (phi edge copies, call-argument groups), and dropping the tail left them as
// bare vregs ("MIR vreg has no slot" in enc_slot_disp).
@(test)
test_split_keeps_dead_definition_location :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	v := tv(&fn)
	sum := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RSI)})
	vals: [18]VReg
	for i in 0 ..< 18 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(vals[i]), a = m_gp(.RDI)})
	}
	// Dead re-definition of v: under the pressure of the 18 temps the allocator
	// splits v at a position before this definition and the remainder has no
	// uses at all.
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RDX)})
	for vreg in vals {
		for _ in 0 ..< 3 {
			m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(sum), a = m_vreg(sum), b = m_vreg(vreg)})
		}
	}
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)

	// Every operand must have been rewritten to a concrete location: a
	// leftover vreg aborts the encoder.
	for inst in fn.insts {
		for op in ([3]M_Operand{inst.dst, inst.a, inst.b}) {
			testing.expectf(t, op.kind != .VReg, "%v still has a vreg operand after allocation", inst.op)
		}
	}
}

// ra_split_victim's dominance check must use the block that really
// executes the boundary store. Boundaries at a label are emitted after
// the label, i.e. in the label's block - including when the header label
// directly follows the latch block in layout order, where the previous
// instruction's block is the latch and proves nothing about the header.
@(test)
test_split_at_header_label_following_latch :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	v := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(v), imm = 5}) // 0
	m_emit(&fn, M_Instr{op = .Label, imm = 1})                                     // 1 latch block
	m_emit(&fn, M_Instr{op = .Jmp, imm = 2})                                       // 2
	m_emit(&fn, M_Instr{op = .Label, imm = 2})                                     // 3 header block
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v), b = m_vreg(v)}) // 4 use
	m_emit(&fn, M_Instr{op = .Jmp, imm = 1})                                       // 5
	m_emit(&fn, M_Instr{op = .Ret})                                                // 6

	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	use_idx := Ra_Use_Index{
		positions = make([]int, 1),
		offset    = make([]int, 3),
		count     = make([]int, 2),
	}
	defer {
		delete(use_idx.positions)
		delete(use_idx.offset)
		delete(use_idx.count)
	}
	use_idx.positions[0] = 2 * 4
	use_idx.offset[0] = 0
	use_idx.offset[1] = 1
	use_idx.offset[2] = 1
	use_idx.count[0] = 1
	intervals := make([]Ra_Interval, 2)
	defer delete(intervals)
	intervals[0] = Ra_Interval{vreg = 0, start = 1, end = 12, remat_inst = -1}
	intervals[1] = Ra_Interval{vreg = 1, start = 9, end = 10, remat_inst = -1}
	segs := make([dynamic]Ra_Seg, 0, 2)
	defer delete(segs)
	append(&segs, Ra_Seg{vreg = 0, start = 1, end = 12, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RSI)}, next = -1, remat_inst = -1})
	seg_last := make([]int, 2)
	defer delete(seg_last)
	seg_last[0] = 0
	seg_last[1] = -1
	slot_list := make([dynamic]Ra_Slot)
	defer delete(slot_list)
	last_def := make([]int, 2)
	defer delete(last_def)
	last_def[0] = 1
	last_def[1] = -1
	alloc: M_Alloc

	// Split exactly at the header label (doubled position 2*3).
	ok := ra_split_victim(&fn, &segs, seg_last, &slot_list, &alloc, &use_idx, last_def, intervals[:], &lv, 0, 2 * 3)
	testing.expect(t, ok, "split at a header label following the latch was declined")
	testing.expect_value(t, segs[0].end, 6)
	testing.expect_value(t, len(segs), 2)
	if len(segs) == 2 {
		testing.expect_value(t, segs[1].state, Ra_Seg_State.Spilled)
	}
}

// A spill store written after a definition that is the last instruction
// of its block belongs to that block: it must be emitted before the
// following label, not after it in the successor block (whose other
// predecessors never execute the definition). Hand-built allocation, so
// the rewrite placement is forced exactly.
@(test)
test_spill_store_before_following_label :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	v := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RSI)}) // 0 def1
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RDI)}) // 1 def2, last in block
	m_emit(&fn, M_Instr{op = .Label, imm = 1})                                        // 2
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v), b = m_vreg(v)}) // 3 use
	m_emit(&fn, M_Instr{op = .Ret})                                                   // 4

	alloc := M_Alloc{mode = .Linear, frame_size = 32, scratch_off = 16}
	defer m_alloc_destroy(&alloc)
	alloc.seg_head = make([]int, 2)
	alloc.seg_head[0] = 0
	alloc.seg_head[1] = -1
	alloc.segs = make([]Ra_Seg, 2)
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 0, end = 3, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RSI)}, next = 1, remat_inst = -1}
	alloc.segs[1] = Ra_Seg{vreg = 0, start = 3, end = 9, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}

	ra_rewrite(&fn, &alloc)

	label_idx := -1
	for inst, i in fn.insts {
		if inst.op == .Label && inst.imm == 1 {
			label_idx = i
			break
		}
	}
	testing.expect(t, label_idx > 0, "label lost in rewrite")
	if label_idx > 0 {
		before := fn.insts[label_idx - 1]
		testing.expectf(t, before.op == .Mov && before.dst.kind == .Frame && before.dst.disp == 8,
			"spill store is not the last instruction before the label (op=%v dst.kind=%v)",
			before.op, before.dst.kind)
	}
}

// --- Rewritten-MIR slot definite assignment ---
//
// The post-rewrite verifier runs a definite-assignment analysis over the
// spill slots: every read of a slot word must be preceded by a write of that
// word on every path. Spill slots only exist as frame operands after the
// rewrite, so this is the only verifier that can see a misplaced spill store.

@(private)
t_verifier_has :: proc(errs: []string, needle: string) -> bool {
	for e in errs {
		if index_of_substr(e, needle) {
			return true
		}
	}
	return false
}

@(test)
test_verifier_rewritten_accepts_dominated_store :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	// The slot is written in the entry block; both arms of a diamond read it.
	m_emit(&fn, M_Instr{op = .Label, imm = 0})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RAX)})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 3})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 3})
	m_emit(&fn, M_Instr{op = .Label, imm = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_gp(.RCX), a = m_frame(8), b = m_gp(.RDX)})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc: M_Alloc
	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expectf(t, len(errs) == 0, "verifier rejected a dominated slot store: %v", errs)
}

@(test)
test_verifier_rewritten_rejects_unwritten_slot :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8)})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc: M_Alloc
	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, t_verifier_has(errs[:], "slot -8"), "verifier accepted a read of a never-written slot")
}

@(test)
test_verifier_rewritten_rejects_store_in_one_arm :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	// The store exists, but only in one arm: the join reads the slot on the
	// path that skipped it.
	m_emit(&fn, M_Instr{op = .Label, imm = 0})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 2})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RAX)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 2})
	m_emit(&fn, M_Instr{op = .Label, imm = 2})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8)})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc: M_Alloc
	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, t_verifier_has(errs[:], "slot -8"), "verifier accepted a slot store that does not dominate the read")
}

@(test)
test_verifier_rewritten_group_is_one_step :: proc(t: ^testing.T) {
	// Members of a parallel group read before any of them writes; outside a
	// group the moves are ordered.
	fn: M_Function
	defer m_function_destroy(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RAX), par = 5})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8), par = 5})
	m_emit(&fn, M_Instr{op = .Ret})
	alloc: M_Alloc
	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, t_verifier_has(errs[:], "slot -8"), "a group read saw a write from the same group")

	fn2: M_Function
	defer m_function_destroy(&fn2)
	m_emit(&fn2, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RAX)})
	m_emit(&fn2, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8)})
	m_emit(&fn2, M_Instr{op = .Ret})
	errs2 := verify_rewritten(&fn2, &alloc)
	defer verify_errors_destroy(&errs2)
	testing.expectf(t, len(errs2) == 0, "ordered moves rejected: %v", errs2)
}

@(test)
test_verifier_rewritten_seeds_parameter_slots :: proc(t: ^testing.T) {
	// A parameter spilled from the start is materialized by the ABI prologue,
	// which runs before the first MIR instruction: reads of its slot must not
	// be reported as unwritten.
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	p := m_new_vreg(&fn, .Int, types.INT)
	append(&fn.params, p)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := M_Alloc{mode = .Linear, frame_size = 16}
	defer m_alloc_destroy(&alloc)
	alloc.seg_head = make([]int, 1)
	alloc.segs = make([]Ra_Seg, 1)
	alloc.seg_head[0] = 0
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 0, end = 5, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}

	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expectf(t, len(errs) == 0, "verifier rejected a prologue-initialized parameter slot: %v", errs)

	// Without the parameter, the same read is a real error.
	fn3: M_Function
	defer m_function_destroy(&fn3)
	fn3.hidden_out = INVALID_VREG
	fn3.context_param = INVALID_VREG
	m_emit(&fn3, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8)})
	m_emit(&fn3, M_Instr{op = .Ret})
	errs3 := verify_rewritten(&fn3, &alloc)
	defer verify_errors_destroy(&errs3)
	testing.expect(t, t_verifier_has(errs3[:], "slot -8"), "verifier missed an unwritten slot")
}

@(test)
test_verifier_rewritten_flags_store_in_non_dominating_block :: proc(t: ^testing.T) {
	// v is defined in one arm of a diamond and read at the join. The
	// allocation puts v's head in RSI for one instruction, then spills it:
	// both the definition store and the boundary store for slot 8 land in
	// the defining arm, so the join reads the slot on the path that skipped
	// the arm. ra_split_victim declines such a split; a hand-built
	// allocation forces it and the post-rewrite verifier must reject the
	// result.
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	v := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Label, imm = 0})
	m_emit(&fn, M_Instr{op = .Test, type = types.INT, a = m_gp(.RSI)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1, op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 2})
	m_emit(&fn, M_Instr{op = .Label, imm = 1})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v), a = m_gp(.RAX)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = 2})
	m_emit(&fn, M_Instr{op = .Label, imm = 2})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v), b = m_gp(.RCX)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := M_Alloc{mode = .Linear, frame_size = 32, scratch_off = 16}
	defer m_alloc_destroy(&alloc)
	alloc.seg_head = make([]int, 2)
	alloc.seg_head[0] = 0
	alloc.seg_head[1] = 2
	alloc.segs = make([]Ra_Seg, 3)
	// v: defined at instruction 5 (def position 11), spilled from 12 on.
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 11, end = 12, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RSI)}, next = 1, remat_inst = -1}
	alloc.segs[1] = Ra_Seg{vreg = 0, start = 12, end = 17, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}
	alloc.segs[2] = Ra_Seg{vreg = 1, start = 16, end = 19, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RBX)}, next = -1, remat_inst = -1}

	ra_rewrite(&fn, &alloc)
	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, t_verifier_has(errs[:], "slot -8"), "verifier accepted a spill store that does not dominate the read")
}

// --- Spill-store provenance ---
//
// Definite assignment cannot see which value a slot store saved. These tests
// pin the provenance checks to the historical allocator bugs: each fixture is
// the trace the pre-fix allocator produced (or an allocation whose stores the
// fixed rewrite records for real), and each expects the specific message.

@(private)
t_prov_set :: proc(alloc: ^M_Alloc, defs: []Ra_Def_Prov, stores: []Ra_Store_Prov, reads: []Ra_Read_Prov) {
	alloc.prov.recorded = true
	alloc.prov.defs = make([]Ra_Def_Prov, len(defs))
	copy(alloc.prov.defs, defs)
	alloc.prov.stores = make([]Ra_Store_Prov, len(stores))
	copy(alloc.prov.stores, stores)
	alloc.prov.reads = make([]Ra_Read_Prov, len(reads))
	copy(alloc.prov.reads, reads)
}

// The pre-fix rewrite scanned only the first member of a parallel-move group:
// v1 is defined as the second member and gets no at-def store, so its tail slot
// is written later by a split-point store from a register that may be reused.
// The independent definition scan sees the second member, the store trace does
// not, and the coverage check reports it.
@(test)
test_prov_rejects_missing_group_member_store :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	v0 := tv(&fn)
	v1 := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v0), a = m_gp(.RSI), par = 3})
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(v1), a = m_gp(.RDI), par = 3})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v1), b = m_vreg(v1)})
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := M_Alloc{mode = .Linear, frame_size = 32}
	defer m_alloc_destroy(&alloc)
	alloc.seg_head = make([]int, 2)
	alloc.segs = make([]Ra_Seg, 3)
	alloc.seg_head[0] = 0
	alloc.seg_head[1] = 1
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 0, end = 7, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RSI)}, next = -1, remat_inst = -1}
	// v1: defined in RDI, then its tail lives in slot 8.
	alloc.segs[1] = Ra_Seg{vreg = 1, start = 0, end = 3, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RDI)}, next = 2, remat_inst = -1}
	alloc.segs[2] = Ra_Seg{vreg = 1, start = 3, end = 7, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}

	// The pre-fix trace: both group members are definitions, but only the
	// first member's store is recorded (none here - the point is the gap).
	t_prov_set(&alloc,
		defs = []Ra_Def_Prov{{vreg = 0, inst = 0, pos = 0}, {vreg = 1, inst = 1, pos = 0}},
		stores = nil,
		reads = nil)

	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, t_verifier_has(errs[:], "v1 definition at 1 has 0 at-def store(s) for spilled segment 2, want 1"),
		"verifier accepted a spilled group member with no at-def store")
}

// The pre-fix rewrite emitted a definition store after the label that follows
// the definition, i.e. in the successor block whose other predecessors never
// execute the definition. The store is present and definite assignment is
// happy; only the provenance placement check knows which block it belongs to.
@(test)
test_prov_rejects_store_drifted_after_label :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	_ = tv(&fn) // v0
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RSI), a = m_gp(.RSI)}) // 0 definition of v0
	m_emit(&fn, M_Instr{op = .Label, imm = 1})                                           // 1 next block
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RSI)})   // 2 drifted store
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RAX), a = m_frame(8)})   // 3 read
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := M_Alloc{mode = .Linear, frame_size = 32}
	defer m_alloc_destroy(&alloc)
	alloc.seg_head = make([]int, 1)
	alloc.segs = make([]Ra_Seg, 2)
	alloc.seg_head[0] = 0
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 0, end = 1, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RSI)}, next = 1, remat_inst = -1}
	alloc.segs[1] = Ra_Seg{vreg = 0, start = 1, end = 9, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}

	t_prov_set(&alloc,
		defs = []Ra_Def_Prov{{vreg = 0, inst = 0, pos = 1}},
		stores = []Ra_Store_Prov{{
			inst = 2, vreg = 0, seg = 1, word = 0,
			from = M_Loc{kind = .GP, reg = u8(Reg.RSI)}, to = M_Loc{kind = .Slot, slot = 8},
			at_def = true, def_inst = 0, at = 1, block = 0,
		}},
		reads = nil)

	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, t_verifier_has(errs[:], "definition store of v0 at 2 executes in region 1, allocator claimed 0"),
		"verifier accepted a definition store that drifted after the following label")
}

// The pre-fix allocator reused a slot by linear position. Across a back edge
// the previous occupant is still live, so a read of the slot consumes the
// other value. Definite assignment is satisfied (the slot was written); the
// provenance ownership check is not: one slot word, two values.
// Slot words are shared between segments that never overlap in time
// (ra_color_slots): a second owner with a disjoint range is legal, and a read
// of either owner's value from the shared word is legal too.
@(test)
test_prov_accepts_disjoint_slot_reuse :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	_ = tv(&fn) // v0
	_ = tv(&fn) // v1
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RSI)}) // 0 v0 store
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RAX), a = m_frame(8)}) // 1 v0 read
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RDI)}) // 2 v1 store
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8)}) // 3 v1 read
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := M_Alloc{mode = .Linear, frame_size = 16}
	defer m_alloc_destroy(&alloc)
	alloc.seg_head = make([]int, 2)
	alloc.segs = make([]Ra_Seg, 2)
	alloc.seg_head[0] = 0
	alloc.seg_head[1] = 1
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 0, end = 3, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}
	alloc.segs[1] = Ra_Seg{vreg = 1, start = 4, end = 7, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}

	t_prov_set(&alloc,
		defs = []Ra_Def_Prov{{vreg = 0, inst = 0, pos = 1}, {vreg = 1, inst = 2, pos = 5}},
		stores = []Ra_Store_Prov{
			{inst = 0, vreg = 0, seg = 0, to = M_Loc{kind = .Slot, slot = 8}, def_inst = 0, at = 0},
			{inst = 2, vreg = 1, seg = 1, to = M_Loc{kind = .Slot, slot = 8}, def_inst = 2, at = 2},
		},
		reads = []Ra_Read_Prov{
			{inst = 1, vreg = 0, seg = 0, slot = 8},
			{inst = 3, vreg = 1, seg = 1, slot = 8},
		})

	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, len(errs) == 0, "verifier rejected a slot word shared by two non-overlapping segments")
}

// The same shared slot with overlapping ranges: two live owners of one word is
// exactly the bug slot reuse must never introduce.
@(test)
test_prov_rejects_overlapping_slot_reuse :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	_ = tv(&fn) // v0
	_ = tv(&fn) // v1
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RSI)}) // 0 v0 store
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RAX), a = m_frame(8)}) // 1 v0 read
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_frame(8), a = m_gp(.RDI)}) // 2 v1 store
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_gp(.RBX), a = m_frame(8)}) // 3 v1 read
	m_emit(&fn, M_Instr{op = .Ret})

	alloc := M_Alloc{mode = .Linear, frame_size = 16}
	defer m_alloc_destroy(&alloc)
	alloc.seg_head = make([]int, 2)
	alloc.segs = make([]Ra_Seg, 2)
	alloc.seg_head[0] = 0
	alloc.seg_head[1] = 1
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 0, end = 5, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}
	alloc.segs[1] = Ra_Seg{vreg = 1, start = 4, end = 7, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}

	t_prov_set(&alloc,
		defs = []Ra_Def_Prov{{vreg = 0, inst = 0, pos = 1}, {vreg = 1, inst = 2, pos = 5}},
		stores = []Ra_Store_Prov{
			{inst = 0, vreg = 0, seg = 0, to = M_Loc{kind = .Slot, slot = 8}, def_inst = 0, at = 0},
			{inst = 2, vreg = 1, seg = 1, to = M_Loc{kind = .Slot, slot = 8}, def_inst = 2, at = 2},
		},
		reads = []Ra_Read_Prov{
			{inst = 1, vreg = 0, seg = 0, slot = 8},
			{inst = 3, vreg = 1, seg = 1, slot = 8},
		})

	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, t_verifier_has(errs[:], "slot -8 is written by v0 segment 0 and by v1 segment 1"),
		"verifier accepted one slot word written by two overlapping segments")
}

// A segment-change store that reads a register another value already holds at
// that position: linear position is not dominance, so a block later in the
// order can reuse the register. The stored value is then not v0's.
@(test)
test_prov_rejects_store_from_reused_register :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	v0 := tv(&fn)
	v1 := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v0), b = m_vreg(v0)}) // 0
	m_emit(&fn, M_Instr{op = .Label, imm = 1})                                                        // 1
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v0), b = m_vreg(v0)}) // 2
	m_emit(&fn, M_Instr{op = .Ret})                                                                    // 3

	alloc := M_Alloc{mode = .Linear, frame_size = 32, scratch_off = 16}
	defer m_alloc_destroy(&alloc)
	alloc.seg_head = make([]int, 3)
	alloc.segs = make([]Ra_Seg, 3)
	// v0's head ends at the label; v1 takes the same register there.
	alloc.seg_head[0] = 0
	alloc.seg_head[1] = 2
	alloc.seg_head[2] = -1
	alloc.segs[0] = Ra_Seg{vreg = 0, start = 0, end = 2, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RSI)}, next = 1, remat_inst = -1}
	alloc.segs[1] = Ra_Seg{vreg = 0, start = 2, end = 5, state = .Spilled, loc = M_Loc{kind = .Slot, slot = 8}, next = -1, remat_inst = -1}
	alloc.segs[2] = Ra_Seg{vreg = 1, start = 2, end = 5, state = .Active, loc = M_Loc{kind = .GP, reg = u8(Reg.RSI)}, next = -1, remat_inst = -1}

	ra_rewrite(&fn, &alloc, true)
	defer {
		delete(alloc.prov.defs)
		delete(alloc.prov.stores)
		delete(alloc.prov.reads)
		alloc.prov = {}
	}
	errs := verify_rewritten(&fn, &alloc)
	defer verify_errors_destroy(&errs)
	testing.expect(t, t_verifier_has(errs[:], "reads M_Loc{kind = \"GP\", reg = 6"),
		"verifier accepted a store from a register another value holds")
}

// A real allocation records provenance and passes the checks; the record is
// actually populated (spills happened).
@(test)
test_prov_records_real_allocation :: proc(t: ^testing.T) {
	// 16 simultaneously live non-constant values force spills (the register
	// file is 14 GP registers for them).
	fn: M_Function
	defer m_function_destroy(&fn)
	base := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(base), a = m_gp(.RSI)})
	vals: [16]VReg
	for i in 0 ..< 16 {
		vals[i] = tv(&fn)
		m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(vals[i]), a = i == 0 ? m_vreg(base) : m_vreg(vals[i - 1])})
	}
	sum := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(sum), a = m_vreg(vals[0])})
	for v in vals[1:] {
		m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(sum), a = m_vreg(sum), b = m_vreg(v)})
	}
	m_emit(&fn, M_Instr{op = .Ret})
	alloc := allocate_mir(&fn, 0, .Linear, true)
	defer m_alloc_destroy(&alloc)
	testing.expect(t, alloc.prov.recorded, "no provenance recorded for a verified allocation")
	testing.expect(t, len(alloc.prov.defs) > 0, "no definitions recorded")
	testing.expect(t, alloc.spilled > 0, "the fixture no longer spills")
	testing.expect(t, len(alloc.prov.stores) > 0, "no spill stores recorded")
}

// An alloca aligned beyond 16 makes the frame over-aligned: the prologue
// rounds rbp down to the largest alloca alignment, so every slot below it
// keeps its own alignment, and the original rbp is saved in the first slot.
// Both allocators lay the frame out the same way.
@(test)
test_over_aligned_frame_layout :: proc(t: ^testing.T) {
	for mode in ([]Regalloc_Mode{.Spill, .Linear}) {
		fn: M_Function
		defer m_function_destroy(&fn)
		for _ in 0 ..< 3 {
			_ = tv(&fn)
		}
		m_emit(&fn, M_Instr{op = .Alloca, size = 12, align = 8})
		m_emit(&fn, M_Instr{op = .Alloca, size = 32, align = 32})
		m_emit(&fn, M_Instr{op = .Alloca, size = 8, align = 64})

		alloc := allocate_mir(&fn, 16, mode)
		testing.expectf(t, alloc.frame_align == 64, "%v: frame_align %d, want 64", mode, alloc.frame_align)
		testing.expectf(t, alloc.rbp_save_disp == 8, "%v: rbp save slot at %d", mode, alloc.rbp_save_disp)
		testing.expectf(t, alloc.frame_size % 16 == 0, "%v: frame size %d is not a call-aligned multiple", mode, alloc.frame_size)
		for inst in fn.insts {
			if inst.op != .Alloca {
				continue
			}
			// [rbp - imm] with rbp rounded down to 64 satisfies every slot.
			testing.expectf(t, int(inst.imm) % int(inst.align) == 0, "%v: alloca at %d is not %d-aligned", mode, inst.imm, inst.align)
			testing.expectf(t, inst.imm > i64(alloc.rbp_save_disp), "%v: alloca at %d overlaps the saved rbp", mode, inst.imm)
			testing.expectf(t, int(inst.imm) <= alloc.frame_size, "%v: alloca at %d outside the frame", mode, inst.imm)
		}
		m_alloc_destroy(&alloc)
	}
}

// Slot coloring: requests with disjoint spans share one colored slot, an
// overlapping span forces a new one, different size classes never mix, and the
// segments of one value keep distinct slots.
@(test)
test_color_slots_reuses_disjoint_spans :: proc(t: ^testing.T) {
	reqs := []Ra_Slot{
		{size = 8, start = 0, end = 10, vreg = 0},
		{size = 8, start = 20, end = 30, vreg = 1}, // disjoint from the first: shares
		{size = 8, start = 25, end = 40, vreg = 2}, // overlaps the second: new slot
		{size = 16, start = 21, end = 29, vreg = 3}, // other size class: new slot
	}
	color, colored := ra_color_slots(reqs)
	defer {
		delete(color)
		delete(colored)
	}
	testing.expect(t, color[0] == color[1], "disjoint spans did not share a slot")
	testing.expect(t, color[2] != color[0], "overlapping spans shared a slot")
	testing.expect(t, color[3] != color[0] && color[3] != color[2], "different size classes shared a slot")
	testing.expect(t, len(colored) == 3, "expected three colored slots")

	same := []Ra_Slot{
		{size = 8, start = 0, end = 10, vreg = 0},
		{size = 8, start = 12, end = 20, vreg = 0},
	}
	color2, colored2 := ra_color_slots(same)
	defer {
		delete(color2)
		delete(colored2)
	}
	testing.expect(t, color2[0] != color2[1], "the segments of one value shared a slot")
}

// Alloca objects: a class whose address is only copied, Lead and accessed
// through memory is confined to its span, so two objects with disjoint spans
// share one frame slot (the larger size and alignment win).
@(test)
test_alloca_objects_share_disjoint_slots :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	val := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(val), a = m_gp(.RSI)}) // 0
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 32, align = 8}) // 1
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(a), b = m_vreg(val)}) // 2
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 16, align = 8}) // 3
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(b), b = m_vreg(val)}) // 4
	m_emit(&fn, M_Instr{op = .Ret})                                                    // 5

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 32)
	testing.expect(t, fn.insts[1].imm == fn.insts[3].imm, "disjoint objects did not share a slot")
	testing.expect_value(t, alloc.alloca_off[int(a)], i32(32))
	testing.expect_value(t, alloc.alloca_off[int(b)], i32(32))
}

// A compiler-generated result buffer handed to a callee through RDI
// (M_Instr.sret, marked by selection for callees whose convention ends
// the buffer's lifetime at the return) does not escape its class: two
// sequential buffers with disjoint spans share one slot, and the slot
// covers the post-call reads of the callee-written contents.
@(test)
test_alloca_sret_buffers_share_disjoint_slots :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	out_a := tv(&fn)
	out_b := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 32, align = 8}) // 0
	m_emit(&fn, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(.RDI), a = m_vreg(a), par = 1, sret = true}) // 1
	m_emit(&fn, M_Instr{op = .Call, imm = 0})                                                          // 2
	m_emit(&fn, M_Instr{op = .Load, type = types.INT, dst = m_vreg(out_a), a = m_vreg(a)})              // 3
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 32, align = 8}) // 4
	m_emit(&fn, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(.RDI), a = m_vreg(b), par = 2, sret = true}) // 5
	m_emit(&fn, M_Instr{op = .Call, imm = 0})                                                          // 6
	m_emit(&fn, M_Instr{op = .Load, type = types.INT, dst = m_vreg(out_b), a = m_vreg(b)})              // 7
	m_emit(&fn, M_Instr{op = .Ret})                                                                    // 8

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 32)
	testing.expect(t, fn.insts[0].imm == fn.insts[4].imm, "sequential sret buffers did not share a slot")
}

// The same sequential buffers without the sret marking (a user pointer
// handed to a call) genuinely escape: the callee may retain the address
// past the return, so the slots must not be shared.
@(test)
test_alloca_unmarked_call_arg_keeps_own_slot :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	out_a := tv(&fn)
	out_b := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 32, align = 8}) // 0
	m_emit(&fn, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(.RDI), a = m_vreg(a), par = 1}) // 1 unmarked: escapes
	m_emit(&fn, M_Instr{op = .Call, imm = 0})                                                          // 2
	m_emit(&fn, M_Instr{op = .Load, type = types.INT, dst = m_vreg(out_a), a = m_vreg(a)})              // 3
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 32, align = 8}) // 4
	m_emit(&fn, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(.RDI), a = m_vreg(b), par = 2}) // 5 unmarked: escapes
	m_emit(&fn, M_Instr{op = .Call, imm = 0})                                                          // 6
	m_emit(&fn, M_Instr{op = .Load, type = types.INT, dst = m_vreg(out_b), a = m_vreg(b)})              // 7
	m_emit(&fn, M_Instr{op = .Ret})                                                                    // 8

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 64)
	testing.expect(t, fn.insts[0].imm != fn.insts[4].imm, "escaping call-arg objects shared a slot")
}

// Two sret buffers live across the same call have overlapping spans:
// the sret marking makes them shareable in principle, but overlapping
// occupants must never share a slot.
@(test)
test_alloca_sret_buffers_overlapping_do_not_share :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	out_a := tv(&fn)
	out_b := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 32, align = 8}) // 0
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 32, align = 8}) // 1
	m_emit(&fn, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(.RDI), a = m_vreg(a), par = 1, sret = true}) // 2
	m_emit(&fn, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(.RSI), a = m_vreg(b), par = 1, sret = true}) // 3
	m_emit(&fn, M_Instr{op = .Call, imm = 0})                                                          // 4
	m_emit(&fn, M_Instr{op = .Load, type = types.INT, dst = m_vreg(out_a), a = m_vreg(a)})              // 5
	m_emit(&fn, M_Instr{op = .Load, type = types.INT, dst = m_vreg(out_b), a = m_vreg(b)})              // 6
	m_emit(&fn, M_Instr{op = .Ret})                                                                    // 7

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 64)
	testing.expect(t, fn.insts[0].imm != fn.insts[1].imm, "overlapping sret buffers shared a slot")
}

// The sret marking excuses only the result-buffer move: a buffer whose
// address is also stored as a value still escapes and keeps its slot.
@(test)
test_alloca_sret_buffer_with_other_escape_keeps_slot :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	out_a := tv(&fn)
	holder := tv(&fn)
	val := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 32, align = 8}) // 0
	m_emit(&fn, M_Instr{op = .Mov, type = types.RAWPTR, dst = m_gp(.RDI), a = m_vreg(a), par = 1, sret = true}) // 1
	m_emit(&fn, M_Instr{op = .Call, imm = 0})                                                          // 2
	m_emit(&fn, M_Instr{op = .Load, type = types.INT, dst = m_vreg(out_a), a = m_vreg(a)})              // 3
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(holder), b = m_vreg(a)})            // 4 escapes
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 32, align = 8}) // 5
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(b), b = m_vreg(val)})              // 6
	m_emit(&fn, M_Instr{op = .Ret})                                                                    // 7

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 64)
	testing.expect(t, fn.insts[0].imm != fn.insts[5].imm, "sret buffer with another escape shared a slot")
}

// An object whose address escapes (here stored as a value) keeps its own slot,
// and a Lea-derived pointer extends the object's span.
@(test)
test_alloca_objects_escape_and_derived_span :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	field := tv(&fn)
	val := tv(&fn)
	holder := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 32, align = 8}) // 0
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(holder), b = m_vreg(a)})          // 1 escapes
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 32, align = 8}) // 2
	m_emit(&fn, M_Instr{op = .Lea, type = types.RAWPTR, dst = m_vreg(field), a = m_vreg(b), imm = 8}) // 3
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(field), b = m_vreg(val)})        // 4
	m_emit(&fn, M_Instr{op = .Ret})                                                                // 5

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 64)
	testing.expect(t, fn.insts[0].imm != fn.insts[2].imm, "escaping object shared a slot")
}

// An Elem_Ptr-derived pointer stays inside its object: the object's span
// covers the indexed accesses and the object remains confined.
@(test)
test_alloca_elem_ptr_stays_confined :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	idx := tv(&fn)
	field := tv(&fn)
	val := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 32, align = 8}) // 0
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(idx), a = m_gp(.RSI)})           // 1
	m_emit(&fn, M_Instr{op = .Elem_Ptr, type = types.RAWPTR, dst = m_vreg(field), a = m_vreg(a), b = m_vreg(idx), size = 4}) // 2
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(field), b = m_vreg(val)})        // 3
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 16, align = 8}) // 4
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(b), b = m_vreg(val)})            // 5
	m_emit(&fn, M_Instr{op = .Ret})                                                                // 6

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 32)
	testing.expect(t, fn.insts[0].imm == fn.insts[4].imm, "Elem_Ptr-derived object did not share a slot")
}

// A shared slot's alignment and size are the maxima of its occupants.
@(test)
test_alloca_shared_slot_alignment :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	val := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 8, align = 64}) // 0
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(a), b = m_vreg(val)})            // 1
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 24, align = 8}) // 2
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(b), b = m_vreg(val)})            // 3
	m_emit(&fn, M_Instr{op = .Ret})                                                                // 4

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 64)
	testing.expect(t, fn.insts[0].imm == fn.insts[2].imm, "disjoint objects did not share a slot")
	testing.expect_value(t, fn.insts[0].imm % 64, i64(0))
}

// The layout places the strictest alignment first: an 8-byte object at
// align 8 followed by a 16-byte object at align 16 wastes 8 bytes when laid
// out in creation order (8 then 32), and none in alignment order (16 then 24).
@(test)
test_alloca_layout_places_stricter_alignment_first :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	holder := tv(&fn)
	small := tv(&fn)
	big := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(small), size = 8, align = 8})  // 0
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(holder), b = m_vreg(small)})         // 1 escapes
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(big), size = 16, align = 16})  // 2
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(holder), b = m_vreg(big)})           // 3 escapes
	m_emit(&fn, M_Instr{op = .Ret})                                                                    // 4

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect_value(t, used, 24)
	testing.expect_value(t, fn.insts[0].imm, i64(24))
	testing.expect_value(t, fn.insts[2].imm, i64(16))
}

// Two free colors at one span start: the earliest-ending one is tiny, the
// other already holds a large object. The item must take the color that
// already fits (zero growth) instead of growing the tiny one, which would add
// the item's size to the area instead of nothing.
@(test)
test_alloca_layout_prefers_a_fitting_free_slot :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	c := tv(&fn)
	val := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov, type = types.INT, dst = m_vreg(val), a = m_gp(.RSI)}) // 0
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 8, align = 8})  // 1
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 64, align = 8}) // 2
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(a), b = m_vreg(val)})           // 3 a ends at 4
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(b), b = m_vreg(val)})           // 4 b ends at 5
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(c), size = 32, align = 8}) // 5 both free
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(c), b = m_vreg(val)})           // 6
	m_emit(&fn, M_Instr{op = .Ret})                                                              // 7

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	used := ra_layout_allocas(&fn, &alloc, 0, &lv)
	// 8 (a) + 64 (b, also hosting c) = 72; taking a's color instead would be
	// 32 + 64 = 96.
	testing.expect_value(t, used, 72)
	testing.expect_value(t, fn.insts[2].imm, i64(72))
	testing.expect_value(t, fn.insts[5].imm, i64(72))
}

// A value live across a loop's back edge but used only after the loop has no
// use inside the loop: its use span looks disjoint from an object used in the
// loop body, yet both are live at the header in the second iteration. The
// span must include the blocks the value is live in, not only its uses.
@(test)
test_alloca_span_includes_loop_carried_liveness :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	fn.hidden_out = INVALID_VREG
	fn.context_param = INVALID_VREG
	a := tv(&fn)
	b := tv(&fn)
	val := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(a), size = 8, align = 8}) // 0
	m_emit(&fn, M_Instr{op = .Label, imm = 1})                                                     // 1 header
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(a), b = m_vreg(val)})            // 2 a used in the loop
	m_emit(&fn, M_Instr{op = .Alloca, type = types.RAWPTR, dst = m_vreg(b), size = 8, align = 8}) // 3
	m_emit(&fn, M_Instr{op = .Store, type = types.INT, a = m_vreg(b), b = m_vreg(val)})            // 4
	m_emit(&fn, M_Instr{op = .Jcc, imm = 1})                                                       // 5 back edge
	m_emit(&fn, M_Instr{op = .Load, type = types.INT, dst = m_vreg(out), a = m_vreg(b)})           // 6 b used after the loop
	m_emit(&fn, M_Instr{op = .Ret})                                                                // 7

	alloc := M_Alloc{}
	defer m_alloc_destroy(&alloc)
	lv := ra_build_liveness(&fn)
	defer ra_liveness_destroy(&lv)
	_ = ra_layout_allocas(&fn, &alloc, 0, &lv)
	testing.expect(t, fn.insts[0].imm != fn.insts[3].imm,
		"object live across a back edge shared a slot with one used in the loop")
}

// The unified pool packs a spill slot into a freed alloca region: disjoint
// spans share bytes across the two kinds, where the separate layout placed
// the pools one after the other.
@(test)
test_frame_pack_shares_across_kinds :: proc(t: ^testing.T) {
	reqs := []Ra_Frame_Req{
		{start = 0, end = 10, size = 64, align = 8, share = true, kind = .Alloca, index = 0},
		{start = 10, end = 20, size = 8, align = 8, share = true, kind = .Slot, index = 0},
	}
	offs, area := ra_frame_pack(reqs, 0)
	defer delete(offs)
	testing.expect_value(t, area, 64)
	testing.expect(t, offs[1] <= 64 && offs[1] >= 8, "spill slot did not take the freed alloca bytes")
}

// Overlapping spans never share.
@(test)
test_frame_pack_overlap_does_not_share :: proc(t: ^testing.T) {
	reqs := []Ra_Frame_Req{
		{start = 0, end = 20, size = 16, align = 8, share = true, kind = .Alloca, index = 0},
		{start = 5, end = 10, size = 8, align = 8, share = true, kind = .Slot, index = 0},
	}
	offs, area := ra_frame_pack(reqs, 0)
	defer delete(offs)
	testing.expect_value(t, area, 24)
}

// An unshareable request keeps its bytes forever: a later request with a
// disjoint span does not reuse them.
@(test)
test_frame_pack_unshareable_not_reused :: proc(t: ^testing.T) {
	reqs := []Ra_Frame_Req{
		{start = 0, end = 10, size = 32, align = 8, share = false, kind = .Alloca, index = 0},
		{start = 10, end = 20, size = 32, align = 8, share = true, kind = .Alloca, index = 1},
	}
	offs, area := ra_frame_pack(reqs, 0)
	defer delete(offs)
	testing.expect_value(t, area, 64)
	testing.expect(t, offs[0] != offs[1], "unshareable object's bytes were reused")
}

// Bases are aligned to the request's own alignment.
@(test)
test_frame_pack_alignment :: proc(t: ^testing.T) {
	reqs := []Ra_Frame_Req{
		{start = 0, end = 10, size = 8, align = 8, share = true, kind = .Slot, index = 0},
		{start = 10, end = 20, size = 8, align = 32, share = true, kind = .Alloca, index = 1},
	}
	offs, area := ra_frame_pack(reqs, 0)
	defer delete(offs)
	testing.expect_value(t, offs[0], 8)
	testing.expect_value(t, offs[1] % 32, 0)
	testing.expect(t, area >= offs[1])
}

// Packing invariant on pseudo-random requests: every request's base is aligned
// to its requirement, stays inside the packed area, and two requests whose
// spans overlap never overlap in memory.
@(test)
test_frame_pack_random_spans_never_overlap :: proc(t: ^testing.T) {
	reqs := make([dynamic]Ra_Frame_Req)
	defer delete(reqs)
	seed := u64(0x2545f4914f6cdd1d)
	for i in 0 ..< 2000 {
		seed = seed * 6364136223846793005 + 1442695040888963407
		start := int(seed >> 33) % 1000
		seed = seed * 6364136223846793005 + 1442695040888963407
		length := int(seed >> 33) % 50 + 1
		align := 8
		if i % 7 == 0 {
			align = 16
		}
		if i % 23 == 0 {
			align = 32
		}
		size := (i % 5) * 8 + 8
		append(&reqs, Ra_Frame_Req{
			start = start, end = start + length, size = size, align = align,
			share = i % 4 != 0, kind = i % 2 == 0 ? .Slot : .Alloca, index = i,
		})
	}
	offs, area := ra_frame_pack(reqs[:], 0)
	defer delete(offs)
	for r, i in reqs {
		testing.expectf(t, offs[i] % r.align == 0, "request %d base %d not aligned to %d", i, offs[i], r.align)
		testing.expectf(t, offs[i] - r.size >= 0 && offs[i] <= area, "request %d [%d,%d) outside area %d", i, offs[i] - r.size, offs[i], area)
	}
	for a in 0 ..< len(reqs) {
		for b in a + 1 ..< len(reqs) {
			if reqs[a].start >= reqs[b].end || reqs[b].start >= reqs[a].end {
				continue
			}
			lo_a, hi_a := offs[a] - reqs[a].size, offs[a]
			lo_b, hi_b := offs[b] - reqs[b].size, offs[b]
			testing.expectf(t, !(lo_a < hi_b && lo_b < hi_a),
				"requests %d [%d,%d) and %d [%d,%d) overlap in time and memory",
				a, reqs[a].start, reqs[a].end, b, reqs[b].start, reqs[b].end)
		}
	}
}

// Coloring invariant on pseudo-random requests: two requests sharing a color
// never have overlapping spans (and never belong to the same value).
@(test)
test_color_slots_random_spans_never_overlap :: proc(t: ^testing.T) {
	reqs := make([dynamic]Ra_Slot)
	defer delete(reqs)
	seed := u64(0x9e3779b97f4a7c15)
	for i in 0 ..< 2000 {
		seed = seed * 6364136223846793005 + 1442695040888963407
		start := int(seed >> 33) % 1000
		seed = seed * 6364136223846793005 + 1442695040888963407
		length := int(seed >> 33) % 50 + 1
		size := i % 3 == 0 ? 16 : 8
		append(&reqs, Ra_Slot{size = size, start = start, end = start + length, vreg = i})
	}
	color, colored := ra_color_slots(reqs[:])
	defer {
		delete(color)
		delete(colored)
	}
	for a in 0 ..< len(reqs) {
		for b in a + 1 ..< len(reqs) {
			if color[a] != color[b] {
				continue
			}
			testing.expectf(t, reqs[a].size == reqs[b].size, "size classes %d and %d share slot %d", reqs[a].size, reqs[b].size, color[a])
			testing.expectf(t, reqs[a].vreg != reqs[b].vreg, "segments of v%d share slot %d", reqs[a].vreg, color[a])
			overlap := reqs[a].start < reqs[b].end && reqs[b].start < reqs[a].end
			testing.expectf(t, !overlap, "requests %d [%d,%d) and %d [%d,%d) share slot %d with overlapping spans",
				a, reqs[a].start, reqs[a].end, b, reqs[b].start, reqs[b].end, color[a])
		}
	}
}

// The linear allocator's working set (liveness bitsets, intervals, segments,
// the rewritten instruction list) is the SSA backend's largest allocation
// pool, and the build arena never reuses memory. It runs under a scoped child
// arena whose result is copied out before the scope is destroyed; without
// that, the whole-module SSA build of a compiler-sized program exhausts
// memory and the first failed allocation surfaces as a bogus bounds check in
// ra_build_liveness (M8.202). This pins both halves of the contract: the
// allocator's output is promoted into the parent, and the scope's memory is
// accounted as reclaimed when it ends.
@(test)
test_linear_alloc_scope_promotes_and_reclaims :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	v := tv(&fn)
	out := tv(&fn)
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(v), imm = 5})
	m_emit(&fn, M_Instr{op = .Add, type = types.INT, dst = m_vreg(out), a = m_vreg(v), b = m_vreg(v)})
	m_emit(&fn, M_Instr{op = .Ret})

	parent := arena.make()
	defer arena.destroy(&parent)
	old_alloc := context.allocator
	context.allocator = arena.allocator(&parent)
	defer context.allocator = old_alloc

	sa := arena.scoped_make(context.allocator)
	context.allocator = arena.scoped_allocator(&sa)
	alloc := ra_allocate_linear(&fn, 0)
	// The allocator's rewritten MIR is the input to encoding, and the
	// allocation itself is read there too: both must leave the scope.
	testing.expect(t, arena.scoped_owns(&sa, raw_data(fn.insts)), "the rewrite allocated inside the scope")
	inst_count, loc_count := len(fn.insts), len(alloc.locs)
	first_op := fn.insts[0].op
	ra_scope_promote(&sa, &fn, &alloc)
	testing.expect(t, !arena.scoped_owns(&sa, raw_data(fn.insts)), "the rewrite was promoted to the parent")
	testing.expect(t, !arena.scoped_owns(&sa, raw_data(alloc.locs)), "the allocation was promoted to the parent")

	reclaimed := arena.total_reclaimed
	context.allocator = sa.parent
	arena.scoped_destroy(&sa)
	testing.expect(t, arena.total_reclaimed > reclaimed, "the scope's memory was reclaimed")

	// The promoted data is intact after the scope is gone.
	testing.expect_value(t, len(fn.insts), inst_count)
	testing.expect_value(t, fn.insts[0].op, first_op)
	testing.expect_value(t, len(alloc.locs), loc_count)
	m_alloc_destroy(&alloc)
}
