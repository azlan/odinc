package x64

import "core:fmt"
import "core:slice"

// Machine-level verifier for the SSA backend (M8.5).
//
// It runs after allocation and checks the invariants the allocator promises:
//
//   - every segment of every vreg is well formed (ordered, non-overlapping,
//     covering every use/def position) and has a final location;
//   - a value's location is valid for its bank and word count: one allocatable
//     register, two distinct registers of the same bank for a 2-word value, or
//     an 8/16-byte stack slot;
//   - no two live values share a register or a stack slot at any point in time
//     (swept per location over the segments that occupy it);
//   - values crossing a call use callee-saved GP registers only (no XMM);
//   - every callee-saved register used is saved in the prologue;
//   - frame offsets stay inside the frame, and the rewritten MIR no longer
//     references virtual registers or parallel-move groups;
//   - on the rewritten MIR, every read of a spill/frame slot word is preceded
//     by a write of that word on every path (definite assignment), so a
//     misplaced or missing spill store cannot slip through.
//
// It is a debug tool: tests call it directly, and the driver runs it when
// ODINC_SSA_VERIFY is set. Errors are returned as strings the caller frees.

@(private)
vr_push :: proc(errs: ^[dynamic]string, format: string, args: ..any) {
	append(errs, fmt.aprintf(format, ..args))
}

verify_errors_destroy :: proc(errs: ^[dynamic]string) {
	for e in errs^ {
		delete(e)
	}
	delete(errs^)
}

@(private)
vr_reg_allocatable :: proc(kind: M_Loc_Kind, reg: u8) -> bool {
	if kind == .GP {
		for r in GP_ALLOCATABLE {
			if u8(r) == reg {
				return true
			}
		}
	} else if kind == .XMM {
		for x in XMM_ALLOCATABLE {
			if u8(x) == reg {
				return true
			}
		}
	}
	return false
}

@(private)
vr_loc_valid :: proc(fn: ^M_Function, v: int, loc: M_Loc, state: Ra_Seg_State) -> bool {
	words := int(ra_vreg_words(fn, v))
	class := fn.vregs[v].class
	switch state {
	case .Remat:
		return true
	case .Active:
		// Bank check: a Vec128 value is one whole XMM register.
		if class == .Vec128 && loc.kind != .XMM {
			return false
		}
		if !vr_reg_allocatable(loc.kind, loc.reg) {
			return false
		}
		if words == 2 {
			return loc.reg2 != 0 && loc.reg2 != loc.reg && vr_reg_allocatable(loc.kind, loc.reg2)
		}
		return loc.reg2 == 0
	case .Spilled:
		return loc.kind == .Slot && loc.slot > 0
	case .Unhandled:
		return false
	}
	return false
}

// vr_slot_words is the number of 8-byte words a vreg occupies in a spill slot:
// a Vec128 value is one register but 16 bytes of slot.
@(private)
vr_slot_words :: proc(fn: ^M_Function, v: int) -> int {
	if fn.vregs[v].class == .Vec128 {
		return 2
	}
	return int(ra_vreg_words(fn, v))
}

// vr_covers reports whether the segment chain of a vreg has a segment covering
// doubled position `pos` (the end is inclusive for defs).
@(private)
vr_covers :: proc(segs: []Ra_Seg, head: int, pos: int, inclusive_end: bool) -> bool {
	s := head
	for s >= 0 {
		seg := &segs[s]
		if seg.start <= pos && (pos < seg.end || (inclusive_end && pos == seg.end)) {
			return true
		}
		if seg.start > pos {
			return false
		}
		s = seg.next
	}
	return false
}

// vr_check_positions checks that every use and def of every vreg is covered by
// one of its segments.
@(private)
vr_check_positions :: proc(fn: ^M_Function, alloc: ^M_Alloc, errs: ^[dynamic]string) {
	uses := make([dynamic]int)
	defs := make([dynamic]int)
	defer {
		delete(uses)
		delete(defs)
	}
	it := Ra_Unit_Iter{insts = fn.insts[:]}
	for {
		pos, is_group, ok := ra_unit_next(&it, &uses, &defs)
		if !ok {
			break
		}
		for u in uses {
			if !vr_covers(alloc.segs, alloc.seg_head[u], 2 * pos, false) {
				vr_push(errs, "vreg v%d has a use at %d outside its segments", u, 2 * pos)
			}
		}
		for d in defs {
			def_pos := 2 * pos + 1
			if is_group {
				def_pos = 2 * pos
			}
			if !vr_covers(alloc.segs, alloc.seg_head[d], def_pos, true) {
				vr_push(errs, "vreg v%d has a def at %d outside its segments", d, def_pos)
			} else {
				// A def at a segment boundary must map to the segment that
				// starts there, not the one ending there: ra_map_operand
				// prefers the ending segment for defs (inclusive end), which
				// would write the new value to the old location while the
				// boundary moves copy the old value into the new one.
				s := ra_seg_seek(alloc.segs, alloc.seg_head[d], def_pos, true)
				if s >= 0 && alloc.segs[s].end == def_pos {
					n := alloc.segs[s].next
					if n >= 0 && alloc.segs[n].start == def_pos {
						vr_push(errs, "vreg v%d def at %d maps to the ending segment %d, not the starting one %d", d, def_pos, s, n)
					}
				}
			}
		}
	}
}

@(private)
Vr_Occupancy :: struct {
	loc:        int, // encoded location: GP 0..15, XMM 16..31, slot 32+offset
	start, end: int,
	vreg:       int,
}

@(private)
vr_occ_cmp :: proc(a, b: Vr_Occupancy) -> bool {
	if a.loc != b.loc {
		return a.loc < b.loc
	}
	if a.start != b.start {
		return a.start < b.start
	}
	return a.vreg < b.vreg
}

// vr_check_loc_overlap verifies that no two segments sharing one physical
// location overlap in time.
@(private)
vr_check_loc_overlap :: proc(fn: ^M_Function, alloc: ^M_Alloc, errs: ^[dynamic]string) {
	occ := make([dynamic]Vr_Occupancy)
	defer delete(occ)
	for seg in alloc.segs {
		if seg.state == .Remat {
			continue
		}
		words := int(ra_vreg_words(fn, seg.vreg))
		if seg.loc.kind == .Slot {
			words = vr_slot_words(fn, seg.vreg)
		}
		for w in 0 ..< words {
			key := 0
			switch seg.loc.kind {
			case .GP:
				key = int(w == 0 ? seg.loc.reg : seg.loc.reg2)
			case .XMM:
				key = 16 + int(w == 0 ? seg.loc.reg : seg.loc.reg2)
			case .Slot:
				key = 32 + int(seg.loc.slot) - 8 * w
			case .None:
				continue
			}
			append(&occ, Vr_Occupancy{loc = key, start = seg.start, end = seg.end, vreg = seg.vreg})
		}
	}
	slice.sort_by(occ[:], vr_occ_cmp)
	for i in 0 ..< len(occ) {
		for j in i + 1 ..< len(occ) {
			if occ[j].loc != occ[i].loc {
				break
			}
			if occ[i].vreg == occ[j].vreg {
				continue
			}
			if max(occ[i].start, occ[j].start) < min(occ[i].end, occ[j].end) {
				vr_push(errs, "v%d and v%d are both live in location %d over [%d,%d)", occ[i].vreg, occ[j].vreg, occ[i].loc, max(occ[i].start, occ[j].start), min(occ[i].end, occ[j].end))
			}
		}
	}
}

// vr_enc_loc encodes one machine word of a segment's location for the
// occupancy sweep: GP 0..15, XMM 16..31, slot 32 + distance below rbp.
@(private)
vr_enc_loc :: proc(kind: M_Loc_Kind, word: int, reg: u8, slot: i32) -> int {
	switch kind {
	case .GP:
		return int(reg)
	case .XMM:
		return 16 + int(reg)
	case .Slot:
		return 32 + int(slot) - 8 * word
	case .None:
	}
	return -1
}

// vr_check_live_set verifies the allocator's invariants at one program point
// (doubled position `pos`): every vreg in the true live set is covered by one
// of its segments, and no two live vregs share a location word. The live set
// comes from the CFG dataflow, not from the allocator's intervals, so this
// catches an interval construction that under-approximates liveness - the
// failure mode where the machine verifier passes but the allocation is wrong.
@(private)
vr_check_live_set :: proc(fn: ^M_Function, alloc: ^M_Alloc, live: []u64, pos: int, owner: []int, errs: ^[dynamic]string) {
	touched := make([dynamic]int, context.temp_allocator)
	defer delete(touched)
	for v in 0 ..< len(fn.vregs) {
		if live[v >> 6] & (u64(1) << u64(v & 63)) == 0 {
			continue
		}
		s := ra_seg_seek(alloc.segs, alloc.seg_head[v], pos)
		if s < 0 {
			// A segment ending exactly at the back-edge boundary is the
			// interval model's half-open edge: the value is still live at
			// the latch (the next read is at the loop header, which the
			// segment covers). Reads later than `pos` are checked at their
			// own positions, so accepting this does not hide a real gap.
			boundary := false
			for k := alloc.seg_head[v]; k >= 0; k = alloc.segs[k].next {
				if alloc.segs[k].end == pos {
					boundary = true
					break
				}
			}
			if !boundary {
				vr_push(errs, "v%d is live at %d but no segment covers it", v, pos)
			}
			continue
		}
		if alloc.segs[s].state == .Remat {
			continue
		}
		words := int(ra_vreg_words(fn, v))
		if alloc.segs[s].loc.kind == .Slot {
			words = vr_slot_words(fn, v)
		}
		for w in 0 ..< words {
			reg := w == 0 ? alloc.segs[s].loc.reg : alloc.segs[s].loc.reg2
			key := vr_enc_loc(alloc.segs[s].loc.kind, w, reg, alloc.segs[s].loc.slot)
			if key < 0 {
				continue
			}
			if owner[key] >= 0 && owner[key] != v {
				vr_push(errs, "v%d and v%d are both live in location %d at %d", owner[key], v, key, pos)
			} else if owner[key] < 0 {
				owner[key] = v
				append(&touched, key)
			}
		}
	}
	for k in touched {
		owner[k] = -1
	}
}

// vr_check_boundary_dominance verifies that every use of a vreg is dominated
// by the last location change before it: when a live range is split, the store
// into the spill slot (or the register move) at the split point must execute on
// every path that reaches a later read, or the read sees stale contents. The
// same-block rule that split selection enforces is the special case this
// generalizes; the check is the invariant, not the policy.
@(private)
vr_check_boundary_dominance :: proc(fn: ^M_Function, alloc: ^M_Alloc, lv: ^Ra_Liveness, errs: ^[dynamic]string) {
	n := len(lv.blocks)
	if n == 0 {
		return
	}
	words := (n + 63) / 64
	dom := make([]u64, n * words)
	defer delete(dom)
	preds := make([][dynamic]int, n)
	defer {
		for p in preds {
			delete(p)
		}
		delete(preds)
	}
	for b in 0 ..< n {
		for s in lv.succs[b] {
			append(&preds[s], b)
		}
	}
	for b in 0 ..< n {
		for w in 0 ..< words {
			dom[b * words + w] = ~u64(0)
		}
	}
	for w in 0 ..< words {
		dom[w] = 0
	}
	dom[0] = 1
	for changed := true; changed; {
		changed = false
		for b in 1 ..< n {
			acc := make([]u64, words, context.temp_allocator)
			for w in 0 ..< words {
				acc[w] = ~u64(0)
			}
			for p in preds[b] {
				for w in 0 ..< words {
					acc[w] &= dom[p * words + w]
				}
			}
			acc[b >> 6] |= u64(1) << u64(b & 63)
			for w in 0 ..< words {
				if dom[b * words + w] != acc[w] {
					dom[b * words + w] = acc[w]
					changed = true
				}
			}
			delete(acc)
		}
	}
	dominates :: proc(dom: []u64, words, a, b: int) -> bool {
		if a == b {
			return true
		}
		return dom[b * words + (a >> 6)] & (u64(1) << u64(a & 63)) != 0
	}

	// Every use must be dominated by the last boundary before it.
	uses := make([dynamic]int)
	defs := make([dynamic]int)
	defer {
		delete(uses)
		delete(defs)
	}
	it := Ra_Unit_Iter{insts = fn.insts[:]}
	for {
		pos, _, ok := ra_unit_next(&it, &uses, &defs)
		if !ok {
			break
		}
		for u in uses {
			last := -1
			prev := M_Loc{}
			s := alloc.seg_head[u]
			first := true
			for s >= 0 && alloc.segs[s].start <= 2 * pos {
				if !first && !ra_loc_eq(prev, alloc.segs[s].loc) {
					last = alloc.segs[s].start
				}
				prev = alloc.segs[s].loc
				first = false
				s = alloc.segs[s].next
			}
			if last < 0 {
				continue
			}
			if !dominates(dom[:], words, lv.block_of[last / 2], lv.block_of[pos]) {
				vr_push(errs, "v%d use at %d is not dominated by its last boundary at %d", u, pos, last)
			}
		}
	}
}

// vr_slot_word_index maps a frame distance (a positive distance below rbp) to
// the 8-byte word it names. ra_map_operand folds an operand's word into the
// displacement, so word 1 of a 2-word value is simply disp - 8.
@(private)
vr_slot_word_index :: proc(disp: i32) -> int {
	return int(disp) / 8
}

@(private)
vr_slot_bit :: proc(acc: []u64, si: int) -> u64 {
	return acc[si / 64] & (u64(1) << u64(si % 64))
}

@(private)
vr_slot_set :: proc(acc: []u64, si: int) {
	acc[si / 64] |= u64(1) << u64(si % 64)
}

// vr_slot_seed_params lists the slot words the ABI prologue has already
// written at entry. A parameter (or hidden result / context pointer) whose
// first location is a spill slot is materialized by the encoder before the
// first MIR instruction, so reads of its slot are defined without a MIR store.
@(private)
vr_slot_seed_params :: proc(fn: ^M_Function, alloc: ^M_Alloc, seed: ^[dynamic]int) {
	if alloc == nil || len(alloc.seg_head) == 0 {
		return
	}
	vs := make([dynamic]int, context.temp_allocator)
	for p in fn.params {
		append(&vs, int(p))
	}
	append(&vs, int(fn.hidden_out))
	append(&vs, int(fn.context_param))
	for v in vs {
		if v < 0 || v >= len(alloc.seg_head) || v >= len(fn.vregs) {
			continue
		}
		s := ra_seg_seek(alloc.segs, alloc.seg_head[v], 1, true)
		if s < 0 || alloc.segs[s].loc.kind != .Slot {
			continue
		}
		slot := alloc.segs[s].loc.slot
		for w in 0 ..< ra_vreg_bytes(fn, v) / 8 {
			append(seed, vr_slot_word_index(slot - i32(8 * w)))
		}
	}
}

// vr_slot_transfer runs one block over the must-written set `acc`: every read
// is checked against the state before its unit (when errs is non-nil), then the
// unit's writes are applied. A parallel-move group is one unit: all its
// members' reads see the pre-group state, and its writes take effect after.
@(private)
vr_slot_transfer :: proc(fn: ^M_Function, lv: ^Ra_Liveness, b: int, acc: []u64, errs: ^[dynamic]string) {
	insts := fn.insts[:]
	last := lv.blocks[b].last
	i := lv.blocks[b].first
	for i <= last {
		j := i + 1
		if insts[i].par != 0 {
			j = i
			for j <= last && insts[j].par == insts[i].par {
				j += 1
			}
		}
		for k in i ..< j {
			for op in ([2]M_Operand{insts[k].a, insts[k].b}) {
				if op.kind != .Frame {
					continue
				}
				si := vr_slot_word_index(op.disp)
				if si < 0 || si >= len(acc) * 64 {
					continue
				}
				if vr_slot_bit(acc, si) == 0 && errs != nil {
					vr_push(errs, "slot -%d is read at %d (block %d) before it is written on some path", op.disp, k, b)
				}
			}
		}
		for k in i ..< j {
			if insts[k].dst.kind != .Frame {
				continue
			}
			si := vr_slot_word_index(insts[k].dst.disp)
			if si >= 0 && si < len(acc) * 64 {
				vr_slot_set(acc, si)
			}
		}
		i = j
	}
}

// vr_check_slot_defs is a definite-assignment analysis over the frame slots:
// every read of a slot word must be preceded by a write of that word on every
// path from entry. Liveness alone cannot see a read of a stale slot (the
// value's segment may claim it is stored when the storing instruction is on
// another path), so this checks the value flow itself.
//
// It runs on rewritten MIR (verify_rewritten), where spill slots exist: the
// pre-rewrite form has no frame operands for spilled values, so a store
// placement bug could never be seen there. `seeded` lists slot words written
// at entry by the ABI prologue (vr_slot_seed_params).
@(private)
vr_check_slot_defs :: proc(fn: ^M_Function, lv: ^Ra_Liveness, seeded: []int, errs: ^[dynamic]string) {
	max_word := -1
	for &inst in fn.insts {
		for op in ([3]M_Operand{inst.dst, inst.a, inst.b}) {
			if op.kind != .Frame {
				continue
			}
			if w := vr_slot_word_index(op.disp); w > max_word {
				max_word = w
			}
		}
	}
	nb := len(lv.blocks)
	if max_word < 0 || nb == 0 {
		return
	}
	nwords := max_word + 1
	words := (nwords + 63) / 64

	// Predecessors. ra_build_liveness models Jmp/Jcc/Ret/Ud2; a block ending
	// in Trap or Abort does not fall through either, but the builder adds the
	// layout edge. Drop it: a spurious edge would under-approximate the
	// must-sets and report false positives.
	no_fall := make([]bool, nb)
	defer delete(no_fall)
	for b in 0 ..< nb {
		if lv.blocks[b].last < lv.blocks[b].first {
			continue
		}
		#partial switch fn.insts[lv.blocks[b].last].op {
		case .Trap, .Abort:
			no_fall[b] = true
		}
	}
	preds := make([]int, nb + 1)
	defer delete(preds)
	for targets, pb in lv.succs {
		for sb in targets {
			if sb < 0 || sb >= nb || (no_fall[pb] && sb == pb + 1) {
				continue
			}
			preds[sb + 1] += 1
		}
	}
	for i in 1 ..< len(preds) {
		preds[i] += preds[i - 1]
	}
	pred_flat := make([]int, preds[nb])
	defer delete(pred_flat)
	{
		fill := make([]int, nb)
		defer delete(fill)
		copy(fill, preds[:nb])
		for targets, pb in lv.succs {
			for sb in targets {
				if sb < 0 || sb >= nb || (no_fall[pb] && sb == pb + 1) {
					continue
				}
				pred_flat[fill[sb]] = pb
				fill[sb] += 1
			}
		}
	}

	// in/out of the must-analysis; unreached blocks start at "all written"
	// (top) and are lowered by the intersection over predecessors. Entry
	// starts empty apart from the ABI-prologue seed.
	in_sets := make([]u64, nb * words)
	out_sets := make([]u64, nb * words)
	defer {
		delete(in_sets)
		delete(out_sets)
	}
	for b in 0 ..< nb {
		for w in 0 ..< words {
			out_sets[b * words + w] = ~u64(0)
		}
	}
	for si in seeded {
		if si >= 0 && si < nwords {
			vr_slot_set(in_sets[:words], si)
		}
	}
	acc := make([]u64, words)
	defer delete(acc)
	for changed := true; changed; {
		changed = false
		for b in 0 ..< nb {
			if b != 0 {
				for w in 0 ..< words {
					in_sets[b * words + w] = ~u64(0)
				}
				for pi in preds[b] ..< preds[b + 1] {
					pb := pred_flat[pi]
					for w in 0 ..< words {
						in_sets[b * words + w] &= out_sets[pb * words + w]
					}
				}
			}
			copy(acc, in_sets[b * words:][:words])
			vr_slot_transfer(fn, lv, b, acc, nil)
			for w in 0 ..< words {
				if out_sets[b * words + w] != acc[w] {
					out_sets[b * words + w] = acc[w]
					changed = true
				}
			}
		}
	}
	// Report once, against the fixed point.
	for b in 0 ..< nb {
		copy(acc, in_sets[b * words:][:words])
		vr_slot_transfer(fn, lv, b, acc, errs)
	}
}

// vr_check_true_liveness recomputes liveness from the CFG and checks every
// unit boundary against the allocation (see vr_check_live_set). The allocator's
// segments are an interval approximation; this is the independent oracle.
@(private)
vr_check_true_liveness :: proc(fn: ^M_Function, alloc: ^M_Alloc, errs: ^[dynamic]string) {
	lv := ra_build_liveness(fn)
	defer ra_liveness_destroy(&lv)
	if lv.words == 0 || len(lv.blocks) == 0 {
		return
	}
	live := make([]u64, lv.words)
	defer delete(live)
	max_slot := 32
	for s in alloc.segs {
		if s.state == .Spilled && int(s.loc.slot) > max_slot {
			max_slot = int(s.loc.slot)
		}
	}
	owner := make([]int, 32 + max_slot + 8)
	defer delete(owner)
	for &o in owner {
		o = -1
	}
	uses := make([dynamic]int)
	defs := make([dynamic]int)
	defer {
		delete(uses)
		delete(defs)
	}
	starts := make([dynamic]int)
	defer delete(starts)
	label_block := make(map[u32]int)
	defer delete(label_block)
	for b in 0 ..< len(lv.blocks) {
		fi := lv.blocks[b].first
		if fn.insts[fi].op == .Label {
			label_block[u32(fn.insts[fi].imm)] = b
		}
	}
	for b in 0 ..< len(lv.blocks) {
		copy(live, lv.live_out[b * lv.words:][:lv.words])
		clear(&starts)
		for i in lv.blocks[b].first ..= lv.blocks[b].last {
			if i == lv.blocks[b].first || fn.insts[i].par == 0 || fn.insts[i - 1].par != fn.insts[i].par {
				append(&starts, i)
			}
		}
		for ui := len(starts) - 1; ui >= 0; ui -= 1 {
			pos := starts[ui]
			inst := &fn.insts[pos]
			// The value is defined (or still live) after the unit. A
			// terminator's successors are live along its edges, but that
			// live-in must not flow backward through the terminator: it is
			// handled per case here.
			#partial switch inst.op {
			case .Jmp:
				if t, ok := label_block[u32(inst.imm)]; ok {
					copy(live, lv.live_in[t * lv.words:][:lv.words])
				} else {
					for &w in live {
						w = 0
					}
				}
				vr_check_live_set(fn, alloc, live, 2 * pos + 1, owner, errs)
			case .Ret, .Ud2:
				for &w in live {
					w = 0
				}
				vr_check_live_set(fn, alloc, live, 2 * pos + 1, owner, errs)
			case .Jcc:
				// Both edges are live after the branch: the fallthrough
				// the backward walk has collected, plus the target's
				// live-in.
				edge := make([]u64, lv.words, context.temp_allocator)
				copy(edge, live)
				if t, ok := label_block[u32(inst.imm)]; ok {
					for w in 0 ..< lv.words {
						edge[w] |= lv.live_in[t * lv.words + w]
					}
				}
				vr_check_live_set(fn, alloc, edge, 2 * pos + 1, owner, errs)
			case:
				vr_check_live_set(fn, alloc, live, 2 * pos + 1, owner, errs)
			}
			it := Ra_Unit_Iter{insts = fn.insts[:], i = pos}
			_, _, _ = ra_unit_next(&it, &uses, &defs)
			for d in defs {
				live[d >> 6] &~= u64(1) << u64(d & 63)
			}
			#partial switch inst.op {
			case .Jmp, .Ret, .Ud2:
				// Nothing falls through: only the operands are read.
				for &w in live {
					w = 0
				}
			}
			for u in uses {
				live[u >> 6] |= u64(1) << u64(u & 63)
			}
			// Everything read by the unit (and live across it) before it runs.
			vr_check_live_set(fn, alloc, live, 2 * pos, owner, errs)
		}
	}
}

@(private)
vr_check_linear :: proc(fn: ^M_Function, alloc: ^M_Alloc, errs: ^[dynamic]string) {
	call_positions := make([dynamic]int)
	defer delete(call_positions)
	for &inst, i in fn.insts {
		if inst.op == .Call || inst.op == .Call_Indirect {
			append(&call_positions, i)
		}
	}
	for v in 0 ..< len(alloc.seg_head) {
		s := alloc.seg_head[v]
		prev_end := -1
		for s >= 0 {
			seg := &alloc.segs[s]
			if seg.vreg != v {
				vr_push(errs, "segment %d of v%d claims v%d", s, v, seg.vreg)
			}
			if seg.start < prev_end {
				vr_push(errs, "v%d has overlapping segments at %d", v, seg.start)
			}
			prev_end = seg.end
			if !vr_loc_valid(fn, v, seg.loc, seg.state) {
				vr_push(errs, "v%d has an invalid location %v (state %v)", v, seg.loc, seg.state)
			}
			if seg.state == .Active {
				crossed := ra_crossed_calls(call_positions[:], seg.start, seg.end)
				if crossed > 0 {
					if seg.loc.kind == .XMM {
						vr_push(errs, "v%d crosses %d call(s) in XMM register %d", v, crossed, seg.loc.reg)
					} else if seg.loc.kind == .GP {
						if ra_gp_caller_saved(Reg(seg.loc.reg)) {
							vr_push(errs, "v%d crosses %d call(s) in caller-saved register %v", v, crossed, Reg(seg.loc.reg))
						}
						if seg.loc.reg2 != 0 && ra_gp_caller_saved(Reg(seg.loc.reg2)) {
							vr_push(errs, "v%d crosses %d call(s) in caller-saved register %v", v, crossed, Reg(seg.loc.reg2))
						}
					}
				}
				if seg.loc.kind == .GP {
					for r in GP_CALLEE_SAVED {
						if seg.loc.reg != u8(r) && seg.loc.reg2 != u8(r) {
							continue
						}
						saved := false
						for i in 0 ..< alloc.saved_count {
							if alloc.saved_gp[i] == r {
								saved = true
							}
						}
						if !saved {
							vr_push(errs, "v%d uses callee-saved register %v without saving it", v, r)
						}
					}
				}
			}
			s = seg.next
		}
		if alloc.seg_head[v] >= 0 && alloc.locs[v].kind != alloc.segs[alloc.seg_head[v]].loc.kind {
			vr_push(errs, "v%d first-segment location does not match locs[]", v)
		}
	}
	vr_check_positions(fn, alloc, errs)
	vr_check_loc_overlap(fn, alloc, errs)
	vr_check_true_liveness(fn, alloc, errs)
	{
		lv := ra_build_liveness(fn)
		defer ra_liveness_destroy(&lv)
		vr_check_boundary_dominance(fn, alloc, &lv, errs)
		vr_check_slot_defs(fn, &lv, nil, errs)
	}

	// No live value may sit in a register that an instruction in its range
	// writes as scratch.
	clobbers := ra_build_clobbers(fn)
	defer ra_clobbers_destroy(&clobbers)
	for seg in alloc.segs {
		if seg.state != .Active {
			continue
		}
		gp_mask, xmm_mask := ra_seg_clobber_mask(&clobbers, seg.start, seg.end)
		if seg.loc.kind == .GP {
			if gp_mask & (u16(1) << u16(seg.loc.reg)) != 0 {
				vr_push(errs, "v%d lives in scratch register %v over [%d,%d)", seg.vreg, Reg(seg.loc.reg), seg.start, seg.end)
			}
			if seg.loc.reg2 != 0 && gp_mask & (u16(1) << u16(seg.loc.reg2)) != 0 {
				vr_push(errs, "v%d lives in scratch register %v over [%d,%d)", seg.vreg, Reg(seg.loc.reg2), seg.start, seg.end)
			}
		} else if seg.loc.kind == .XMM {
			if xmm_mask & (u16(1) << u16(seg.loc.reg)) != 0 {
				vr_push(errs, "v%d lives in scratch register xmm%d over [%d,%d)", seg.vreg, seg.loc.reg, seg.start, seg.end)
			}
			if seg.loc.reg2 != 0 && xmm_mask & (u16(1) << u16(seg.loc.reg2)) != 0 {
				vr_push(errs, "v%d lives in scratch register xmm%d over [%d,%d)", seg.vreg, seg.loc.reg2, seg.start, seg.end)
			}
		}
	}

	// Every spill slot must sit inside the frame below rbp.
	for seg in alloc.segs {
		if seg.state != .Spilled {
			continue
		}
		if int(seg.loc.slot) < ra_vreg_bytes(fn, seg.vreg) || int(seg.loc.slot) > alloc.frame_size {
			vr_push(errs, "v%d slot %d outside the frame (%d)", seg.vreg, seg.loc.slot, alloc.frame_size)
		}
	}
	// Alloca objects are laid out by the same frame pass.
	for &inst in fn.insts {
		if inst.op != .Alloca {
			continue
		}
		if inst.imm <= 0 || int(inst.imm) > alloc.frame_size {
			vr_push(errs, "alloca at %d outside the frame (%d)", inst.imm, alloc.frame_size)
		}
	}

}

@(private)
vr_check_spill :: proc(fn: ^M_Function, alloc: ^M_Alloc, errs: ^[dynamic]string) {
	if len(alloc.slots) != len(fn.vregs) {
		vr_push(errs, "spill mode: %d slots for %d vregs", len(alloc.slots), len(fn.vregs))
	}
	prev_end := 0
	for &slot, i in alloc.slots {
		bytes := ra_vreg_bytes(fn, i)
		if int(slot) <= prev_end {
			vr_push(errs, "spill mode: v%d slot %d overlaps the previous slot", i, slot)
		}
		if int(slot) < bytes {
			vr_push(errs, "spill mode: v%d slot %d has no room for %d byte(s)", i, slot, bytes)
		}
		prev_end = int(slot)
		if int(slot) > alloc.frame_size {
			vr_push(errs, "spill mode: v%d slot %d outside the frame", i, slot)
		}
	}
	for &inst in fn.insts {
		if inst.op != .Alloca {
			continue
		}
		if inst.imm <= 0 || int(inst.imm) > alloc.frame_size {
			vr_push(errs, "spill mode: alloca at %d outside the frame", inst.imm)
		}
	}
}

// verify_rewritten checks the MIR produced by the rewrite: no virtual
// register operand and no unresolved parallel-move group may survive, and the
// spill/frame slots satisfy definite assignment (every read of a slot word is
// preceded by a write of that word on every path). The slot check runs here,
// on the rewritten MIR, because spill slots only exist after the rewrite: a
// misplaced or missing spill store is invisible to the pre-rewrite verifier.
verify_rewritten :: proc(fn: ^M_Function, alloc: ^M_Alloc) -> [dynamic]string {
	errs := make([dynamic]string)
	for &inst, i in fn.insts {
		if inst.par != 0 {
			vr_push(&errs, "parallel-move group left after rewrite at %d", i)
		}
		for op in ([3]M_Operand{inst.dst, inst.a, inst.b}) {
			if op.kind == .VReg {
				vr_push(&errs, "virtual register operand left after rewrite at %d", i)
			}
		}
	}
	{
		lv := ra_build_liveness(fn)
		defer ra_liveness_destroy(&lv)
		seed := make([dynamic]int, context.temp_allocator)
		vr_slot_seed_params(fn, alloc, &seed)
		vr_check_slot_defs(fn, &lv, seed[:], &errs)
	}
	return errs
}

// verify_allocation checks one allocated function before the rewrite. An
// empty result means the allocation satisfies every invariant.
verify_allocation :: proc(fn: ^M_Function, alloc: ^M_Alloc) -> [dynamic]string {
	errs := make([dynamic]string)
	if alloc.mode == .Spill {
		vr_check_spill(fn, alloc, &errs)
		return errs
	}
	vr_check_linear(fn, alloc, &errs)
	return errs
}
