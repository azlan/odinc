package x64

import ir "../../ir"
import types "../../types"
import "core:testing"

// --- M8.225 block layout tests ---

// layout_test_vreg appends a fresh vreg of the given class to fn.
@(private)
layout_test_vreg :: proc(fn: ^M_Function) -> VReg {
	return m_new_vreg(fn, .Int, types.INT)
}

// layout_edges summarizes a function's CFG by the successor label set of
// every block, keyed by the block's label id (-1 for a label-less entry).
// The fallthrough edge is included, so two layouts that preserve the program
// must produce the same map.
@(private)
layout_edges :: proc(fn: ^M_Function) -> map[i64]map[i64]bool {
	res := make(map[i64]map[i64]bool)
	starts: [dynamic]int
	labels: [dynamic]i64
	defer delete(starts)
	defer delete(labels)
	insts := fn.insts[:]
	append(&starts, 0)
	if insts[0].op == .Label {
		append(&labels, insts[0].imm)
	} else {
		append(&labels, -1)
	}
	for &inst, i in insts {
		if inst.op == .Label && i != 0 {
			append(&starts, i)
			append(&labels, inst.imm)
		}
	}
	for b in 0 ..< len(starts) {
		end := starts[b + 1] if b + 1 < len(starts) else len(insts)
		next_label := labels[b + 1] if b + 1 < len(labels) else i64(-2)
		succs := make(map[i64]bool)
		last := insts[end - 1]
		#partial switch last.op {
		case .Jmp:
			succs[last.imm] = true
			if end - 2 >= starts[b] && insts[end - 2].op == .Jcc {
				succs[insts[end - 2].imm] = true
			}
		case .Jcc:
			succs[last.imm] = true
			succs[next_label] = true
		case .Ret, .Trap, .Ud2, .Abort:
		case:
			succs[next_label] = true
		}
		res[labels[b]] = succs
	}
	return res
}

@(private)
layout_edges_equal :: proc(a, b: map[i64]map[i64]bool) -> bool {
	if len(a) != len(b) {
		return false
	}
	for k, va in a {
		vb, ok := b[k]
		if !ok || len(va) != len(vb) {
			return false
		}
		for s in va {
			if !vb[s] {
				return false
			}
		}
	}
	return true
}

@(private)
layout_edges_destroy :: proc(m: map[i64]map[i64]bool) {
	for _, v in m {
		delete(v)
	}
	delete(m)
}

@(private)
layout_count_jumps :: proc(fn: ^M_Function) -> int {
	n := 0
	for &inst in fn.insts {
		if inst.op == .Jmp || inst.op == .Jcc {
			n += 1
		}
	}
	return n
}

// A diamond whose join block is emitted between the two arms: after layout the
// arms chain into the join and only the taken conditional branches remain.
@(test)
test_layout_diamond_chains_arms :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	c := layout_test_vreg(&fn)
	entry_jcc := m_new_label(&fn)
	then_lbl := m_new_label(&fn)
	else_lbl := m_new_label(&fn)
	join := m_new_label(&fn)

	m_emit(&fn, M_Instr{op = .Label, imm = i64(entry_jcc)})
	m_emit(&fn, M_Instr{op = .Test, type = types.BOOL, a = m_vreg(c)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = i64(then_lbl), op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = i64(else_lbl)})
	// then arm
	m_emit(&fn, M_Instr{op = .Label, imm = i64(then_lbl)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(c), imm = 1})
	m_emit(&fn, M_Instr{op = .Jmp, imm = i64(join)})
	// else arm, placed before the join
	m_emit(&fn, M_Instr{op = .Label, imm = i64(else_lbl)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(c), imm = 2})
	// join
	m_emit(&fn, M_Instr{op = .Label, imm = i64(join)})
	m_emit(&fn, M_Instr{op = .Ret})

	before := layout_count_jumps(&fn)
	edges_before := layout_edges(&fn)
	defer layout_edges_destroy(edges_before)
	res := m_layout_blocks(&fn)
	edges_after := layout_edges(&fn)
	defer layout_edges_destroy(edges_after)

	testing.expect(t, layout_edges_equal(edges_before, edges_after), "layout must preserve the CFG")
	testing.expect_value(t, layout_count_jumps(&fn), before - 1) // the then arm's jump to the join
	testing.expect_value(t, res.jumps_before, before)
	testing.expect_value(t, res.jumps_after, before - 1)
	testing.expect_value(t, res.added, 0)
}

// A chain of conditional checks with a shared early join: the layout keeps a
// branch's taken target next by inverting the condition, never adding jumps.
@(test)
test_layout_inverts_to_keep_fallthrough :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	c := layout_test_vreg(&fn)
	l1 := m_new_label(&fn)
	l2 := m_new_label(&fn)
	l3 := m_new_label(&fn)
	m_emit(&fn, M_Instr{op = .Label, imm = 0})
	m_emit(&fn, M_Instr{op = .Test, type = types.BOOL, a = m_vreg(c)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = i64(l1), op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Jmp, imm = i64(l2)})
	m_emit(&fn, M_Instr{op = .Label, imm = i64(l1)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(c), imm = 7})
	m_emit(&fn, M_Instr{op = .Jmp, imm = i64(l3)})
	m_emit(&fn, M_Instr{op = .Label, imm = i64(l2)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(c), imm = 8})
	m_emit(&fn, M_Instr{op = .Jmp, imm = i64(l3)})
	m_emit(&fn, M_Instr{op = .Label, imm = i64(l3)})
	m_emit(&fn, M_Instr{op = .Ret})

	edges_before := layout_edges(&fn)
	defer layout_edges_destroy(edges_before)
	res := m_layout_blocks(&fn)
	edges_after := layout_edges(&fn)
	defer layout_edges_destroy(edges_after)

	testing.expect(t, layout_edges_equal(edges_before, edges_after), "layout must preserve the CFG")
	testing.expect_value(t, res.added, 0)
	testing.expect(t, res.jumps_after < res.jumps_before)
	// No jump may target the instruction right after it.
	insts := fn.insts[:]
	next_jump := false
	for &inst, i in insts {
		if inst.op != .Jmp {
			continue
		}
		for j in i + 1 ..< len(insts) {
			if insts[j].op == .Label && insts[j].imm == inst.imm {
				next_jump = true
			}
			if insts[j].op != .Label {
				break
			}
		}
	}
	testing.expect(t, !next_jump, "layout left a jump to the next label")
}

// A loop back edge and an unreachable block survive layout unchanged in count.
@(test)
test_layout_loop_and_dead_block :: proc(t: ^testing.T) {
	fn: M_Function
	defer m_function_destroy(&fn)
	c := layout_test_vreg(&fn)
	head := m_new_label(&fn)
	body := m_new_label(&fn)
	exit := m_new_label(&fn)
	dead := m_new_label(&fn)
	m_emit(&fn, M_Instr{op = .Label, imm = 0})
	m_emit(&fn, M_Instr{op = .Jmp, imm = i64(head)})
	m_emit(&fn, M_Instr{op = .Label, imm = i64(head)})
	m_emit(&fn, M_Instr{op = .Test, type = types.BOOL, a = m_vreg(c)})
	m_emit(&fn, M_Instr{op = .Jcc, imm = i64(exit), op2 = u8(ir.Cmp_Pred.Ne)})
	m_emit(&fn, M_Instr{op = .Label, imm = i64(body)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(c), imm = 1})
	m_emit(&fn, M_Instr{op = .Jmp, imm = i64(head)})
	m_emit(&fn, M_Instr{op = .Label, imm = i64(exit)})
	m_emit(&fn, M_Instr{op = .Ret})
	m_emit(&fn, M_Instr{op = .Label, imm = i64(dead)})
	m_emit(&fn, M_Instr{op = .Mov_Imm, type = types.INT, dst = m_vreg(c), imm = 2})
	m_emit(&fn, M_Instr{op = .Ret})

	edges_before := layout_edges(&fn)
	defer layout_edges_destroy(edges_before)
	res := m_layout_blocks(&fn)
	edges_after := layout_edges(&fn)
	defer layout_edges_destroy(edges_after)
	testing.expect(t, layout_edges_equal(edges_before, edges_after), "layout must preserve the CFG")
	testing.expect_value(t, res.added, 0)
}
