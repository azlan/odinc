package x64

import ir "../../ir"

// M8.225: block layout.
//
// The selector emits MIR blocks in IR block order, which is the order the
// Odin frontend created them in (roughly source order, with dispatch chains,
// case bodies and join blocks interleaved). The encoder then emits that order
// literally, so a join block that sits early in the list is reached by a
// backward jump from every arm, and a `Jcc T; Jmp U` diamond pays its
// unconditional jump even when U is the very next block.
//
// This pass reorders whole blocks with a greedy trace: starting at the entry,
// each block is followed by the successor that would make its trailing branch
// redundant (a `Jmp` to the next block is dropped, a conditional branch whose
// taken target is next is inverted, a bare conditional branch is kept when
// its fallthrough is next). Blocks keep their instructions verbatim; only the
// order of the label-delimited ranges and the shape of each block's trailing
// branch change. Every rewritten block re-states its successors explicitly, so
// the pass never depends on the old fallthrough.
//
// The trace follows the successor that came next in the original layout first
// (the source-order fallthrough). Following the conditional branch's taken
// target instead was measured on OLS and lost: -4,305 instructions and +4,008
// text bytes against -9,249 / -5,484 for this preference.

// m_layout_result is the debug/benchmark accounting of one layout run.
m_layout_result :: struct {
	blocks:       int,
	jumps_before: int, // Jmp + Jcc instructions in the input
	jumps_after:  int, // ... in the output (after tail rewriting)
	added:        int, // Jmp instructions the rewrite had to append
}

// m_layout_blocks reorders fn's blocks in place. It is a MIR-level pass that
// runs at the end of allocation, on the rewritten (physical-register) MIR, and
// the post-allocation peepholes clean up the branches it makes adjacent.
@(private)
m_layout_blocks :: proc(fn: ^M_Function) -> m_layout_result {
	insts := fn.insts[:]
	res := m_layout_result{}
	if len(insts) == 0 {
		return res
	}
	for &inst in insts {
		if inst.op == .Jmp || inst.op == .Jcc {
			res.jumps_before += 1
		}
	}

	// Block starts: index 0 always begins a block (the entry may or may not
	// carry a label), then every Label.
	starts := make([dynamic]int, 0, 16, context.temp_allocator)
	labels := make([dynamic]i64, 0, 16, context.temp_allocator) // label id of each block, -1 if none
	append(&starts, 0)
	if insts[0].op == .Label {
		append(&labels, insts[0].imm)
	} else {
		append(&labels, i64(-1))
	}
	for &inst, i in insts {
		if inst.op != .Label || i == 0 {
			continue
		}
		append(&starts, i)
		append(&labels, inst.imm)
	}
	nb := len(starts)
	res.blocks = nb
	if nb <= 1 {
		return res
	}

	// Label id -> block index. Hand-built MIR (unit tests) may not maintain
	// fn.next_label, so size the map from the labels actually present.
	max_label := i64(-1)
	for l in labels {
		if l > max_label {
			max_label = l
		}
	}
	label_block := make([]int, max(int(max_label) + 1, 1), context.temp_allocator)
	for &lb in label_block {
		lb = -1
	}
	for l, b in labels {
		if l >= 0 && int(l) < len(label_block) {
			label_block[int(l)] = b
		}
	}
	label_index :: proc(label_block: []int, id: i64) -> int {
		if id < 0 || int(id) >= len(label_block) {
			return -1
		}
		return label_block[int(id)]
	}
	// Every branch target must resolve, or the rewrite below could not
	// restate the edges: leave such a function untouched.
	for &inst in insts {
		if (inst.op == .Jmp || inst.op == .Jcc) && label_index(label_block, inst.imm) < 0 {
			return res
		}
	}

	// Successors of each block. A `Jcc T; Jmp U` tail has both T and U as
	// successors; a bare `Jcc T` at the block end has T and the fallthrough;
	// a `Jmp T` (or a plain fallthrough) has one.
	succs := make([][2]int, nb, context.temp_allocator)
	succ_n := make([]int, nb, context.temp_allocator)
	for b in 0 ..< nb {
		end := starts[b + 1] if b + 1 < nb else len(insts)
		next_b := b + 1 if b + 1 < nb else -1
		last := insts[end - 1]
		#partial switch last.op {
		case .Jmp:
			succs[b][0] = label_index(label_block, last.imm)
			succ_n[b] = 1
			if end - 2 >= starts[b] && insts[end - 2].op == .Jcc {
				succs[b][1] = succs[b][0]
				succs[b][0] = label_index(label_block, insts[end - 2].imm)
				succ_n[b] = 2
			}
		case .Jcc:
			succs[b][0] = label_index(label_block, last.imm)
			succ_n[b] = 1
			if next_b >= 0 {
				succs[b][1] = next_b
				succ_n[b] = 2
			}
		case .Ret, .Trap, .Ud2, .Abort:
			succ_n[b] = 0
		case:
			if next_b >= 0 {
				succs[b][0] = next_b
				succ_n[b] = 1
			}
		}
	}

	// Predecessor counts: among two unplaced successors, chaining into the
	// one with fewer predecessors wastes fewer edges (a block can be the
	// fallthrough of only one predecessor).
	preds := make([]int, nb, context.temp_allocator)
	for b in 0 ..< nb {
		for k in 0 ..< succ_n[b] {
			t := succs[b][k]
			if t >= 0 && t != b {
				preds[t] += 1
			}
		}
	}

	// Greedy trace: follow one preferred successor per block.
	order := make([dynamic]int, 0, nb, context.temp_allocator)
	placed := make([]bool, nb, context.temp_allocator)
	queue := make([dynamic]int, 0, nb, context.temp_allocator)
	append(&queue, 0)
	for qi := 0; qi < len(queue); qi += 1 {
		b := queue[qi]
		if placed[b] {
			continue
		}
		placed[b] = true
		append(&order, b)
		pick := -1
		if succ_n[b] == 2 {
			// succs[0] is the branch target, succs[1] the original
			// fallthrough (or the partner of a Jcc/Jmp pair).
			t, o := succs[b][0], succs[b][1]
			if placed[o] {
				pick = t
			} else if placed[t] {
				pick = o
			} else if preds[t] != preds[o] {
				pick = preds[t] < preds[o] ? t : o
			} else {
				pick = o
			}
		} else if succ_n[b] == 1 {
			pick = succs[b][0]
		}
		if pick >= 0 && !placed[pick] {
			append(&queue, pick)
		}
	}
	for b in 0 ..< nb {
		if !placed[b] {
			append(&order, b)
		}
	}

	// Rewrite: emit blocks in the new order, restating each trailing branch.
	out := make([dynamic]M_Instr, 0, len(insts))
	for b, k in order {
		next := order[k + 1] if k + 1 < len(order) else -1
		start := starts[b]
		end := starts[b + 1] if b + 1 < nb else len(insts)
		if end <= start {
			continue
		}
		base := len(out)
		append(&out, ..insts[start:end])
		last := &out[len(out) - 1]
		prev_jcc := -1
		if last.op == .Jmp && len(out) - base >= 2 && out[len(out) - 2].op == .Jcc {
			prev_jcc = len(out) - 2
		}
		fall := b + 1 if b + 1 < nb else -1
		#partial switch last.op {
		case .Jmp:
			tgt := label_block[int(last.imm)]
			if next == tgt {
				pop(&out)
			} else if prev_jcc >= 0 && next == label_block[int(out[prev_jcc].imm)] {
				out[prev_jcc].op2 = u8(invert_pred(ir.Cmp_Pred(out[prev_jcc].op2)))
				out[prev_jcc].imm = last.imm
				pop(&out)
			}
		case .Jcc:
			tgt := label_block[int(last.imm)]
			if next == tgt && fall >= 0 && fall != tgt && labels[fall] >= 0 {
				// Both paths lead to the next block: branch to the block
				// that no longer falls through, so the fallthrough stays.
				last.op2 = u8(invert_pred(ir.Cmp_Pred(last.op2)))
				last.imm = labels[fall]
			} else if next != fall && fall >= 0 && labels[fall] >= 0 {
				append(&out, M_Instr{op = .Jmp, imm = labels[fall]})
				res.added += 1
			}
		case .Ret, .Trap, .Ud2, .Abort:
		// Fallthrough: the next block must still follow, or the edge is lost.
		case:
			if next != fall && fall >= 0 && labels[fall] >= 0 {
				append(&out, M_Instr{op = .Jmp, imm = labels[fall]})
				res.added += 1
			}
		}
	}
	for &inst in out {
		if inst.op == .Jmp || inst.op == .Jcc {
			res.jumps_after += 1
		}
	}
	delete(fn.insts)
	fn.insts = out
	return res
}
