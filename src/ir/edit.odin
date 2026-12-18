package ir

// Structural editing helpers shared by the IR passes.
//
// The IR keeps instructions in one flat array and blocks own index lists, and
// operands refer to values by dense ids. Removing instructions or blocks
// therefore needs a renumbering step: these helpers do it once, deterministically,
// instead of every pass open-coding it.

@(private)
INVALID_INDEX :: u32(0xffff_ffff)

// recompute_cfg rebuilds every block's preds/succs from the terminators.
// Predecessors are listed in block order, successors in terminator operand
// order. Passes that only rewrite terminators in place can use this instead of
// maintaining the lists incrementally, but phi incoming lists must then be
// rebuilt to match (preds order may change).
recompute_cfg :: proc(fn: ^Function) {
	for &blk in fn.blocks {
		clear(&blk.preds)
		clear(&blk.succs)
	}
	for b in 0 ..< len(fn.blocks) {
		blk := &fn.blocks[b]
		if len(blk.insts) == 0 {
			continue
		}
		term := &fn.insts[int(blk.insts[len(blk.insts) - 1])]
		args := inst_args(fn, term)
		#partial switch term.kind {
		case .Br:
			if len(args) >= 1 {
				to := Block_ID(args[0])
				append(&fn.blocks[int(to)].preds, Block_ID(b))
				append(&blk.succs, to)
			}
		case .Cond_Br:
			if len(args) >= 3 {
				for a in args[1:3] {
					to := Block_ID(a)
					append(&fn.blocks[int(to)].preds, Block_ID(b))
					append(&blk.succs, to)
				}
			}
		case .Switch:
			for a in args[1:] {
				to := Block_ID(a)
				append(&fn.blocks[int(to)].preds, Block_ID(b))
				append(&blk.succs, to)
			}
		}
	}
}

// compute_reachable returns a per-block reachability mask from the entry block
// over the stored successor lists.
compute_reachable :: proc(fn: ^Function) -> []bool {
	n := len(fn.blocks)
	reachable := make([]bool, n)
	if n == 0 {
		return reachable
	}
	reachable[0] = true
	stack: [dynamic]Block_ID
	append(&stack, Block_ID(0))
	for len(stack) > 0 {
		b := pop(&stack)
		for s in fn.blocks[int(b)].succs {
			if int(s) < n && !reachable[int(s)] {
				reachable[int(s)] = true
				append(&stack, s)
			}
		}
	}
	delete(stack)
	return reachable
}

// compact_blocks drops blocks where keep[b] is false, frees their storage and
// renumbers the rest. Every block reference that can still be read afterwards
// (terminator targets, phi incoming blocks, preds, succs) is remapped.
// Instructions owned by dropped blocks must be dropped with compact_insts.
compact_blocks :: proc(fn: ^Function, keep: []bool) {
	nblocks := len(fn.blocks)
	block_map := make([]Block_ID, nblocks)
	defer delete(block_map)
	for &b in block_map {
		b = INVALID_BLOCK
	}
	kept := make([dynamic]Block, 0, nblocks)
	for b in 0 ..< nblocks {
		if !keep[b] {
			delete(fn.blocks[b].insts)
			delete(fn.blocks[b].preds)
			delete(fn.blocks[b].succs)
			continue
		}
		block_map[b] = Block_ID(len(kept))
		append(&kept, fn.blocks[b])
	}
	delete(fn.blocks)
	fn.blocks = kept

	// Remap block ids stored as operands and in phi incoming lists. Dead
	// instructions in dropped blocks may reference dropped blocks; their
	// ranges are discarded by compact_insts, so mapping them to INVALID is
	// harmless.
	for &inst in fn.insts {
		args := inst_args(fn, &inst)
		for a, ai in args {
			if !is_block_operand(&inst, ai) {
				continue
			}
			if int(a) < nblocks && block_map[int(a)] != INVALID_BLOCK {
				args[ai] = Value_ID(block_map[int(a)])
			}
		}
		if inst.kind == .Phi {
			for &p in inst_phi_preds(fn, &inst) {
				if int(p) < nblocks && block_map[int(p)] != INVALID_BLOCK {
					p = block_map[int(p)]
				}
			}
		}
	}
	for &blk in fn.blocks {
		for &p in blk.preds {
			p = block_map[int(p)]
		}
		for &s in blk.succs {
			s = block_map[int(s)]
		}
	}
}

// compact_insts drops instructions where keep[i] is false and renumbers the
// remaining instructions and values. Operands (except block targets) and the
// block instruction lists are remapped, and Value.inst is renumbered.
compact_insts :: proc(fn: ^Function, keep: []bool) {
	ninsts := len(fn.insts)
	// Renumber in block layout order, not flat array order: mem2reg appends
	// new phis at the end of the flat array but puts them first in their
	// block, and the verifier requires a definition to precede its uses in
	// the same block.
	inst_map := make([]u32, ninsts)
	defer delete(inst_map)
	for &v in inst_map {
		v = INVALID_INDEX
	}
	kept_insts := make([dynamic]Inst, 0, ninsts)
	for b in 0 ..< len(fn.blocks) {
		for idx in fn.blocks[b].insts {
			if !keep[int(idx)] || inst_map[int(idx)] != INVALID_INDEX {
				continue
			}
			inst_map[int(idx)] = u32(len(kept_insts))
			append(&kept_insts, fn.insts[int(idx)])
		}
	}
	for i in 0 ..< ninsts {
		if keep[i] && inst_map[i] == INVALID_INDEX {
			inst_map[i] = u32(len(kept_insts))
			append(&kept_insts, fn.insts[i])
		}
	}

	// Values: entry parameters keep their identity first, then the results of
	// kept instructions in instruction order.
	val_map := make([]Value_ID, len(fn.values))
	defer delete(val_map)
	for &v in val_map {
		v = INVALID_VALUE
	}
	kept_values := make([dynamic]Value, 0, len(fn.values))
	for v, i in fn.values {
		if v.inst == max(u32) {
			val_map[i] = Value_ID(len(kept_values))
			append(&kept_values, v)
		}
	}
	for &inst, j in kept_insts {
		if inst.result == INVALID_VALUE {
			continue
		}
		old := fn.values[int(inst.result)]
		val_map[int(inst.result)] = Value_ID(len(kept_values))
		append(&kept_values, Value{inst = u32(j), type = old.type, class = old.class})
	}

	for &inst in kept_insts {
		args := inst_args(fn, &inst)
		for a, ai in args {
			if is_block_operand(&inst, ai) {
				continue
			}
			if int(a) < len(val_map) {
				args[ai] = val_map[int(a)]
			}
		}
		if inst.result != INVALID_VALUE {
			inst.result = val_map[int(inst.result)]
		}
	}

	for &blk in fn.blocks {
		kept_list := make([dynamic]u32, 0, len(blk.insts))
		for idx in blk.insts {
			if keep[int(idx)] {
				append(&kept_list, inst_map[int(idx)])
			}
		}
		delete(blk.insts)
		blk.insts = kept_list
	}
	for &p in fn.params {
		p = val_map[int(p)]
	}
	// The context parameter is not part of `params`'s ABI list but is one of
	// the entry values, so it follows the same remapping.
	if fn.context_param != INVALID_VALUE && int(fn.context_param) < len(val_map) {
		fn.context_param = val_map[int(fn.context_param)]
	}
	for &d in fn.param_dsts {
		if d != INVALID_VALUE && int(d) < len(val_map) {
			d = val_map[int(d)]
		}
	}
	delete(fn.insts)
	delete(fn.values)
	fn.insts = kept_insts
	fn.values = kept_values
}

// drop_unreachable_edges removes every edge from an unreachable block into a
// reachable one, keeping the stored preds lists and the phi incoming lists in
// step (both are parallel and ordered). The source blocks are about to be
// dropped; their succs lists are not maintained.
@(private)
drop_unreachable_edges :: proc(fn: ^Function, reachable: []bool) {
	for b in 0 ..< len(fn.blocks) {
		if reachable[b] {
			continue
		}
		// Count occurrences per successor so the k-th succ occurrence matches
		// the k-th preds occurrence.
		counts: map[Block_ID]int
		for s in fn.blocks[b].succs {
			counts[s] += 1
		}
		// Walk the successor list (not the map) so the operand pool layout is
		// deterministic.
		done: map[Block_ID]bool
		for s in fn.blocks[b].succs {
			if done[s] {
				continue
			}
			done[s] = true
			n := counts[s]
			if int(s) >= len(fn.blocks) || !reachable[int(s)] {
				continue
			}
			blk := &fn.blocks[int(s)]
			removed: [dynamic]int
			defer delete(removed)
			occ := 0
			for p, i in blk.preds {
				if p != Block_ID(b) {
					continue
				}
				if occ < n {
					append(&removed, i)
				}
				occ += 1
			}
			if len(removed) == 0 {
				continue
			}
			// Rebuild the phis without the removed incoming entries first:
			// they read the old preds order.
			for idx in blk.insts {
				inst := &fn.insts[int(idx)]
				if inst.kind != .Phi {
					continue
				}
				old_args := inst_args(fn, inst)
				old_preds := inst_phi_preds(fn, inst)
				args := make([]Value_ID, len(old_args))
				defer delete(args)
				copy(args, old_args)
				preds := make([]Block_ID, len(old_preds))
				defer delete(preds)
				copy(preds, old_preds)
				start := u32(len(fn.operands))
				pred_start := u32(len(fn.phi_preds))
				ri := 0
				for a, i in args {
					if ri < len(removed) && removed[ri] == i {
						ri += 1
						continue
					}
					append(&fn.operands, a)
					append(&fn.phi_preds, preds[i])
				}
				inst.args_start = start
				inst.preds_start = pred_start
				inst.args_len = u16(len(args) - len(removed))
			}
			for i := len(removed) - 1; i >= 0; i -= 1 {
				ordered_remove(&blk.preds, removed[i])
			}
		}
		delete(done)
		delete(counts)
	}
}

// remove_unreachable_blocks drops every block not reachable from the entry
// block, along with the instructions they own. Returns true when anything was
// removed.
remove_unreachable_blocks :: proc(fn: ^Function) -> bool {
	reachable := compute_reachable(fn)
	defer delete(reachable)
	any := false
	for r in reachable {
		if !r {
			any = true
			break
		}
	}
	if !any {
		return false
	}
	drop_unreachable_edges(fn, reachable)
	keep_inst := make([]bool, len(fn.insts))
	defer delete(keep_inst)
	for b in 0 ..< len(fn.blocks) {
		if !reachable[b] {
			continue
		}
		for idx in fn.blocks[b].insts {
			keep_inst[int(idx)] = true
		}
	}
	compact_blocks(fn, reachable)
	compact_insts(fn, keep_inst)
	return true
}
