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
//     references virtual registers or parallel-move groups.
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
	switch state {
	case .Remat:
		return true
	case .Active:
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

@(private)
vr_check_linear :: proc(fn: ^M_Function, alloc: ^M_Alloc, errs: ^[dynamic]string) {
	call_positions := make([dynamic]int)
	defer delete(call_positions)
	for &inst, i in fn.insts {
		if inst.op == .Call {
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
		words := int(ra_vreg_words(fn, seg.vreg))
		if seg.loc.slot - i32(8 * (words - 1)) < 8 || int(seg.loc.slot) > alloc.frame_size {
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
		words := int(ra_vreg_words(fn, i))
		if int(slot) <= prev_end {
			vr_push(errs, "spill mode: v%d slot %d overlaps the previous slot", i, slot)
		}
		if int(slot) - 8 * (words - 1) < 1 {
			vr_push(errs, "spill mode: v%d slot %d has no room for %d word(s)", i, slot, words)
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
// register operand and no unresolved parallel-move group may survive.
verify_rewritten :: proc(fn: ^M_Function) -> [dynamic]string {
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
