package x64

import ir "../../ir"
import types "../../types"
import "core:fmt"
import "core:os"
import "core:slice"

// M8.3: register allocation for the SSA backend.
//
// Two allocators share the M_Alloc interface:
//
//   - .Spill  (M8.2 reference): every virtual register gets its own frame slot.
//     No value lives in a register across MIR instructions, so the encoder has
//     the whole scratch file available. Kept as the differential reference.
//   - .Linear (M8.3): block liveness, live intervals (loop-extended), and
//     Wimmer-style linear scan over the GP and XMM banks, with spill slots,
//     slot reuse, move hints and call-clobber-aware register choice.
//
// Both rewrite MIR operands to physical locations. .Spill leaves vreg operands
// in place (encoded through M_Alloc.slots); .Linear rewrites every operand to
// .GP/.XMM/.Frame, resolves parallel-move groups, and reports statistics.
//
// Register file under SysV:
//   GP  caller-saved: rax rcx rdx rsi rdi r8 r9 r10 r11
//   GP  callee-saved: rbx r12 r13 r14 r15
//   SSE: xmm0-xmm15, all caller-saved.
// rsp/rbp are reserved, as are the encoder's scratch registers: rax rcx rdx r10
// r11 (GP) and xmm0 xmm1 xmm15 (SSE). The encoder sequences keep using them, so
// every sequence stays valid for any allocation while 9 GP and 13 SSE registers
// remain for the allocator.

Regalloc_Mode :: enum u8 {
	Spill,  // M8.2 all-spilled allocation (reference mode)
	Linear, // M8.3 linear scan
}

// --- Allocatable register file ---

@(private)
GP_ALLOCATABLE := [?]Reg{.RSI, .RDI, .RBX, .R8, .R9, .R12, .R13, .R14, .R15}

@(private)
XMM_ALLOCATABLE := [?]Xmm{.XMM2, .XMM3, .XMM4, .XMM5, .XMM6, .XMM7, .XMM8, .XMM9, .XMM10, .XMM11, .XMM12, .XMM13, .XMM14}

// Scratch registers are reserved from allocation: the encoder uses them inside
// instruction sequences, and the parallel-move resolver breaks cycles with
// PAR_SCRATCH_GP / PAR_SCRATCH_XMM.
PAR_SCRATCH_GP :: Reg.R11
PAR_SCRATCH_XMM :: Xmm.XMM15

// Caller-saved GP registers the allocator can hand out. Values live across a
// call cannot use them (fixed ABI clobber points). All XMM registers are
// caller-saved under SysV, so XMM values live across calls always spill.
@(private)
GP_CALLER_SAVED := [?]Reg{.RSI, .RDI, .R8, .R9}

@(private)
GP_CALLEE_SAVED := [?]Reg{.RBX, .R12, .R13, .R14, .R15}

@(private)
ra_gp_caller_saved :: proc(r: Reg) -> bool {
	for c in GP_CALLER_SAVED {
		if c == r {
			return true
		}
	}
	return false
}

// --- Allocation result ---

M_Loc_Kind :: enum u8 { None, GP, XMM, Slot }

// M_Loc is the location of one virtual register after allocation: one (or two,
// for 2-word values) physical registers, or a spill slot.
M_Loc :: struct {
	kind: M_Loc_Kind,
	reg:  u8,
	reg2: u8,
	slot: i32,
}

M_Alloc :: struct {
	mode:       Regalloc_Mode,
	slots:      []i32,   // .Spill: per vreg positive distance below rbp
	locs:       []M_Loc, // .Linear: per vreg location
	frame_size: int,
	// Callee-saved GP registers used by the function, with the frame distance
	// of their save slot (prologue stores, epilogue restores).
	saved_gp:    [5]Reg,
	saved_disp:  [5]i32,
	saved_count: int,
	// Statistics: the differential tests use them as proof that real
	// allocation happened.
	vregs:         int,
	in_regs:       int,
	spilled:       int,
	pair_regs:     int,
	call_crossing: int,
	coalesced:     int,
	folds:         int,
}

m_alloc_destroy :: proc(alloc: ^M_Alloc) {
	delete(alloc.slots)
	delete(alloc.locs)
	alloc^ = M_Alloc{}
}

// --- Bitsets (block liveness) ---

@(private)
ra_bits_word :: proc(i: int) -> int { return i >> 6 }

@(private)
ra_bits_mask :: proc(i: int) -> u64 { return u64(1) << u64(i & 63) }

@(private)
ra_bits_has :: proc(s: []u64, i: int) -> bool {
	return (s[ra_bits_word(i)] & ra_bits_mask(i)) != 0
}

@(private)
ra_bits_set :: proc(s: []u64, i: int) {
	s[ra_bits_word(i)] |= ra_bits_mask(i)
}

@(private)
ra_bits_or :: proc(dst, src: []u64) -> bool {
	changed := false
	for i in 0 ..< len(dst) {
		n := dst[i] | src[i]
		if n != dst[i] {
			dst[i] = n
			changed = true
		}
	}
	return changed
}

// --- Liveness ---

@(private)
Ra_Block :: struct {
	first: int, // first MIR instruction index
	last:  int, // last MIR instruction index (inclusive)
}

@(private)
Ra_Liveness :: struct {
	nvreg:      int,
	words:      int,
	block_of:   []int, // per MIR instruction
	blocks:     []Ra_Block,
	succs:      [][]int, // per block
	live_in:    []u64,   // blocks x words
	live_out:   []u64,   // blocks x words
	loop_depth: []int,   // per block, from back edges (weight heuristic)
}

@(private)
ra_liveness_destroy :: proc(lv: ^Ra_Liveness) {
	delete(lv.block_of)
	for s in lv.succs {
		delete(s)
	}
	delete(lv.succs)
	delete(lv.blocks)
	delete(lv.live_in)
	delete(lv.live_out)
	delete(lv.loop_depth)
}

// Ra_Unit_Iter walks MIR instruction units: a single instruction or one whole
// parallel-move group. A group is one semantic step: all sources are read
// before any destination is written.
@(private)
Ra_Unit_Iter :: struct {
	insts: []M_Instr,
	i:     int,
}

@(private)
ra_unit_next :: proc(it: ^Ra_Unit_Iter, uses, defs: ^[dynamic]int) -> (pos: int, is_group: bool, ok: bool) {
	if it.i >= len(it.insts) {
		return 0, false, false
	}
	clear(uses)
	clear(defs)
	pos = it.i
	inst := &it.insts[it.i]
	if inst.par == 0 {
		if inst.a.kind == .VReg { append(uses, int(inst.a.id)) }
		if inst.b.kind == .VReg { append(uses, int(inst.b.id)) }
		if inst.dst.kind == .VReg { append(defs, int(inst.dst.id)) }
		it.i += 1
		return pos, false, true
	}
	par := inst.par
	for it.i < len(it.insts) && it.insts[it.i].par == par {
		m := &it.insts[it.i]
		if m.a.kind == .VReg { append(uses, int(m.a.id)) }
		if m.b.kind == .VReg { append(uses, int(m.b.id)) }
		if m.dst.kind == .VReg { append(defs, int(m.dst.id)) }
		it.i += 1
	}
	return pos, true, true
}

// ra_build_liveness builds the block table, the CFG and the block live-in/out
// sets (standard backward dataflow to fixpoint).
@(private)
ra_build_liveness :: proc(fn: ^M_Function) -> Ra_Liveness {
	lv := Ra_Liveness{}
	lv.nvreg = len(fn.vregs)
	lv.words = (lv.nvreg + 63) / 64
	ninst := len(fn.insts)
	lv.block_of = make([]int, ninst)

	// Blocks: every Label instruction starts a block; instruction 0 starts one
	// even without a leading label (unit tests build MIR by hand).
	label_block := make(map[u32]int)
	defer delete(label_block)
	block_starts := make([dynamic]int)
	for &inst, i in fn.insts {
		if inst.op == .Label {
			label_block[u32(inst.imm)] = len(block_starts)
			append(&block_starts, i)
		} else if i == 0 {
			append(&block_starts, 0)
		}
	}
	if len(block_starts) == 0 {
		append(&block_starts, 0)
	}
	nblocks := len(block_starts)
	lv.blocks = make([]Ra_Block, nblocks)
	for b in 0 ..< nblocks {
		first := block_starts[b]
		last := ninst - 1
		if b + 1 < nblocks {
			last = block_starts[b + 1] - 1
		}
		lv.blocks[b] = Ra_Block{first = first, last = last}
		for i in first ..= last {
			lv.block_of[i] = b
		}
	}
	delete(block_starts)

	// Successor edges from every branch in the block (a block may contain a
	// Jcc followed by more code and a Jmp: the Cond_Br trampoline pattern).
	// Jcc also falls through, so scanning continues; Jmp/Ret/Ud2 end the path.
	lv.succs = make([][]int, nblocks)
	for b in 0 ..< nblocks {
		succs := make([dynamic]int)
		reached_end := false
		for i in lv.blocks[b].first ..= lv.blocks[b].last {
			inst := &fn.insts[i]
			#partial switch inst.op {
			case .Jmp:
				if t, ok := label_block[u32(inst.imm)]; ok {
					append(&succs, t)
				}
				reached_end = true
			case .Jcc:
				if t, ok := label_block[u32(inst.imm)]; ok {
					append(&succs, t)
				}
			case .Ret, .Ud2:
				reached_end = true
			}
			if reached_end {
				break
			}
		}
		if !reached_end && b + 1 < nblocks {
			append(&succs, b + 1)
		}
		lv.succs[b] = succs[:]
	}

	// Block use/def sets, then the dataflow.
	use_sets := make([]u64, nblocks * lv.words)
	def_sets := make([]u64, nblocks * lv.words)
	defer delete(use_sets)
	defer delete(def_sets)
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
		b := lv.block_of[pos]
		use := use_sets[b * lv.words:][:lv.words]
		def := def_sets[b * lv.words:][:lv.words]
		for u in uses {
			if !ra_bits_has(def, u) {
				ra_bits_set(use, u)
			}
		}
		for d in defs {
			ra_bits_set(def, d)
		}
	}

	lv.live_in = make([]u64, nblocks * lv.words)
	lv.live_out = make([]u64, nblocks * lv.words)
	for changed := true; changed; {
		changed = false
		for bi := nblocks - 1; bi >= 0; bi -= 1 {
			out := lv.live_out[bi * lv.words:][:lv.words]
			for s in lv.succs[bi] {
				if ra_bits_or(out, lv.live_in[s * lv.words:][:lv.words]) {
					changed = true
				}
			}
			bin := lv.live_in[bi * lv.words:][:lv.words]
			use := use_sets[bi * lv.words:][:lv.words]
			def := def_sets[bi * lv.words:][:lv.words]
			for w in 0 ..< lv.words {
				n := use[w] | (out[w] &~ def[w])
				if n != bin[w] {
					bin[w] = n
					changed = true
				}
			}
		}
	}

	// Loop depth heuristic: every back edge (a successor at or before the block
	// in layout order) adds one level to the blocks it spans. Used for spill
	// weights only; correctness never depends on it.
	lv.loop_depth = make([]int, nblocks)
	for b in 0 ..< nblocks {
		for s in lv.succs[b] {
			if s > b {
				continue
			}
			for k in s ..= b {
				lv.loop_depth[k] += 1
			}
		}
	}
	return lv
}

// --- Live intervals ---

@(private)
Ra_Interval :: struct {
	vreg:          int,
	start:         int, // doubled instruction positions, half-open [start, end)
	end:           int,
	weight:        f64,
	hint:          int, // vreg to coalesce with, or -1
	words:         u8,
	loc:           M_Loc,
	slot_id:       int,
	spilled:       bool,
	crossed_calls: int,
	active:        bool,
}

@(private)
Ra_Slot :: struct {
	size: int,
	end:  int, // last position of the interval assigned to it
}

@(private)
ra_key_vreg :: proc(key, nv: int) -> int { return key % nv }

// --- Driver ---

// allocate_mir allocates every virtual register of `fn`: all-spilled in .Spill
// mode, linear scan in .Linear mode. `outgoing` is the outgoing call-argument
// area size; it is reserved at the bottom of the frame.
allocate_mir :: proc(fn: ^M_Function, outgoing: int, mode: Regalloc_Mode = .Linear) -> M_Alloc {
	if mode == .Spill {
		return ra_allocate_spill(fn, outgoing)
	}
	return ra_allocate_linear(fn, outgoing)
}

// ra_allocate_spill is the M8.2 reference allocator: one frame slot per vreg.
@(private)
ra_allocate_spill :: proc(fn: ^M_Function, outgoing: int) -> M_Alloc {
	alloc := M_Alloc{mode = .Spill}
	alloc.slots = make([]i32, len(fn.vregs))
	alloc.locs = make([]M_Loc, len(fn.vregs))
	alloc.vregs = len(fn.vregs)
	used := 0
	for &slot, i in alloc.slots {
		used = align_up_int(used + 8, 8)
		slot = i32(used)
		alloc.locs[i] = M_Loc{kind = .Slot, slot = slot}
	}
	alloc.spilled = len(fn.vregs)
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

@(private)
ra_vreg_words :: proc(fn: ^M_Function, v: int) -> u8 {
	class := fn.vregs[v].class
	if class == .Pair_Int || class == .Pair_Float {
		return 2
	}
	return 1
}

@(private)
ra_vreg_is_float :: proc(fn: ^M_Function, v: int) -> bool {
	class := fn.vregs[v].class
	return class == .Float || class == .Pair_Float
}

// ra_reg_ok reports whether `reg` can be assigned to interval `cur` in the
// given bank: it must respect call clobber points (fixed ABI intervals) and not
// be held by an active overlapping interval.
@(private)
ra_reg_ok :: proc(reg: u8, kind: M_Loc_Kind, intervals: []Ra_Interval, active: []int, cur: ^Ra_Interval) -> bool {
	if cur.crossed_calls > 0 {
		if kind == .XMM {
			return false // every XMM register is caller-saved
		}
		if kind == .GP && ra_gp_caller_saved(Reg(reg)) {
			return false
		}
	}
	for ai in active {
		iv := &intervals[ai]
		if iv.loc.kind != kind {
			continue
		}
		if iv.loc.reg == reg || iv.loc.reg2 == reg {
			return false
		}
	}
	return true
}

@(private)
ra_loc_ok :: proc(loc: M_Loc, intervals: []Ra_Interval, active: []int, cur: ^Ra_Interval) -> bool {
	if !ra_reg_ok(loc.reg, loc.kind, intervals, active, cur) {
		return false
	}
	if loc.reg2 != 0 && !ra_reg_ok(loc.reg2, loc.kind, intervals, active, cur) {
		return false
	}
	return true
}

@(private)
ra_active_insert :: proc(active: ^[dynamic]int, idx: int, intervals: []Ra_Interval) {
	end := intervals[idx].end
	i := 0
	for i < len(active^) && intervals[active[i]].end <= end {
		i += 1
	}
	inject_at(active, i, idx)
}

@(private)
ra_active_remove :: proc(active: ^[dynamic]int, idx: int) {
	for i in 0 ..< len(active^) {
		if active[i] == idx {
			ordered_remove(active, i)
			return
		}
	}
}

// ra_spill assigns interval `iv` a spill slot (reusing a slot whose previous
// occupant ended before this interval starts).
@(private)
ra_spill :: proc(iv: ^Ra_Interval, slot_list: ^[dynamic]Ra_Slot) {
	iv.spilled = true
	iv.active = false
	iv.loc = M_Loc{kind = .Slot}
	size := int(iv.words) * 8
	for &sl, si in slot_list {
		if sl.size >= size && sl.end < iv.start {
			sl.end = iv.end
			iv.slot_id = si
			return
		}
	}
	append(slot_list, Ra_Slot{size = size, end = iv.end})
	iv.slot_id = len(slot_list^) - 1
}

@(private)
ra_allocate_linear :: proc(fn: ^M_Function, outgoing: int) -> M_Alloc {
	alloc := M_Alloc{mode = .Linear}
	nv := len(fn.vregs)
	alloc.vregs = nv
	alloc.locs = make([]M_Loc, nv)
	for &l in alloc.locs {
		l = M_Loc{kind = .None}
	}
	if nv == 0 {
		ra_layout_frame(fn, &alloc, nil, nil, outgoing)
		return alloc
	}

	lv := ra_build_liveness(fn)
	defer ra_liveness_destroy(&lv)

	// --- Intervals from the unit walk ---
	intervals := make([]Ra_Interval, nv)
	defer delete(intervals)
	present := make([]bool, nv)
	defer delete(present)
	for &iv, i in intervals {
		iv = Ra_Interval{vreg = i, start = max(int), end = -1, hint = -1, slot_id = -1, words = ra_vreg_words(fn, i)}
	}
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
		depth := lv.loop_depth[lv.block_of[pos]]
		w := f64(1)
		for _ in 0 ..< depth {
			w *= 10
		}
		for u in uses {
			iv := &intervals[u]
			present[u] = true
			if 2 * pos + 1 > iv.end {
				iv.end = 2 * pos + 1
			}
			if 2 * pos < iv.start {
				iv.start = 2 * pos
			}
			iv.weight += w
		}
		for d in defs {
			iv := &intervals[d]
			present[d] = true
			def_pos := 2 * pos + 1
			if is_group {
				// Group destinations start before the group so every
				// destination interferes with every source (parallel copy).
				def_pos = 2 * pos
			}
			if def_pos < iv.start {
				iv.start = def_pos
			}
			if def_pos > iv.end {
				iv.end = def_pos
			}
		}
	}

	// Entry parameters are defined by the prologue, before the body.
	for p in fn.params {
		if int(p) >= nv {
			continue
		}
		present[int(p)] = true
		if intervals[int(p)].start > 0 {
			intervals[int(p)].start = 0
		}
		if intervals[int(p)].end < 0 {
			intervals[int(p)].end = 0
		}
	}

	// --- Loop extension ---
	for bi := len(lv.blocks) - 1; bi >= 0; bi -= 1 {
		for s in lv.succs[bi] {
			if s > bi {
				continue // not a back edge
			}
			for v in 0 ..< nv {
				if !ra_bits_has(lv.live_in[s * lv.words:][:lv.words], v) {
					continue
				}
				end := 2 * lv.blocks[bi].last + 1
				if intervals[v].end < end {
					intervals[v].end = end
				}
			}
		}
	}
	// A value live-in to a block but defined later in layout order (loop-carried
	// values, phi results) is live from the block start; extend backwards so it
	// never shares a register with something it coexists with.
	for bi := 0; bi < len(lv.blocks); bi += 1 {
		for v in 0 ..< nv {
			if !ra_bits_has(lv.live_in[bi * lv.words:][:lv.words], v) {
				continue
			}
			if intervals[v].start > 2 * lv.blocks[bi].first {
				intervals[v].start = 2 * lv.blocks[bi].first
			}
		}
	}
	for &iv in intervals {
		if iv.end < iv.start {
			iv.end = iv.start
		}
	}

	// --- Fixed ABI clobber points (calls) ---
	call_positions := make([dynamic]int)
	defer delete(call_positions)
	for &inst, i in fn.insts {
		if inst.op == .Call {
			append(&call_positions, i)
		}
	}
	for &iv in intervals {
		crossed := 0
		for p in call_positions {
			// The call clobber occupies both halves of the doubled position.
			if iv.start < 2 * p + 2 && 2 * p < iv.end {
				crossed += 1
			}
		}
		iv.crossed_calls = crossed
		if crossed > 0 {
			alloc.call_crossing += 1
		}
	}

	// --- Move hints (coalescing) ---
	hint_of := make([]int, nv)
	defer delete(hint_of)
	for &h in hint_of {
		h = -1
	}
	for &inst in fn.insts {
		if inst.op != .Mov || inst.dst.kind != .VReg || inst.a.kind != .VReg {
			continue
		}
		d := int(inst.dst.id)
		s := int(inst.a.id)
		if hint_of[d] < 0 && hint_of[s] < 0 {
			hint_of[d] = s
			hint_of[s] = d
		}
	}
	for &iv, i in intervals {
		if hint_of[i] >= 0 {
			iv.hint = hint_of[i]
		}
	}

	// --- Linear scan ---
	// Intervals are visited by start position; keys pack (start, vreg) so a
	// plain integer sort is deterministic without closures.
	keys := make([dynamic]int, 0, nv)
	defer delete(keys)
	for v in 0 ..< nv {
		if present[v] {
			append(&keys, intervals[v].start * nv + v)
		}
	}
	slice.sort(keys[:])

	active := make([dynamic]int) // interval indices, sorted by end
	defer delete(active)
	gp_used := [16]bool{}
	xmm_used := [16]bool{}
	slot_list := make([dynamic]Ra_Slot)
	defer delete(slot_list)

	// Spill weights: uses normalized by interval length, with a bonus for
	// values crossing calls (they can only live in callee-saved registers or
	// slots, so evicting them is expensive).
	for &iv in intervals {
		length := (iv.end - iv.start) / 2 + 1
		iv.weight = iv.weight / f64(length)
		if iv.crossed_calls > 0 {
			iv.weight *= f64(1 + 2 * iv.crossed_calls)
		}
	}

	for ki := 0; ki < len(keys); ki += 1 {
		idx := ra_key_vreg(keys[ki], nv)
		cur := &intervals[idx]
		for len(active) > 0 && intervals[active[0]].end <= cur.start {
			removed := active[0]
			iv := &intervals[removed]
			iv.active = false
			if iv.loc.kind == .GP {
				gp_used[iv.loc.reg] = false
				if iv.loc.reg2 != 0 {
					gp_used[iv.loc.reg2] = false
				}
			} else if iv.loc.kind == .XMM {
				xmm_used[iv.loc.reg] = false
				if iv.loc.reg2 != 0 {
					xmm_used[iv.loc.reg2] = false
				}
			}
			ordered_remove(&active, 0)
		}

		is_float := ra_vreg_is_float(fn, idx)
		words := int(cur.words)
		picked := M_Loc{}
		found := false

		// Hint first (move coalescing), then registers of the right bank.
		if cur.hint >= 0 {
			h := intervals[cur.hint].loc
			if !intervals[cur.hint].spilled && h.kind != .None {
				bank_ok := (is_float && h.kind == .XMM) || (!is_float && h.kind == .GP)
				if bank_ok && ra_loc_ok(h, intervals, active[:], cur) {
					picked = M_Loc{kind = h.kind, reg = h.reg}
					found = true
					if words == 2 {
						// The hint only covers the first word; find a partner.
						if is_float {
							for x in XMM_ALLOCATABLE {
								if xmm_used[x] || u8(x) == picked.reg {
									continue
								}
								if ra_reg_ok(u8(x), .XMM, intervals, active[:], cur) {
									picked.reg2 = u8(x)
									break
								}
							}
						} else {
							for r in GP_ALLOCATABLE {
								if gp_used[r] || u8(r) == picked.reg {
									continue
								}
								if ra_reg_ok(u8(r), .GP, intervals, active[:], cur) {
									picked.reg2 = u8(r)
									break
								}
							}
						}
						if picked.reg2 == 0 {
							found = false
							picked = M_Loc{}
						}
					}
				}
			}
		}
		if !found {
			if is_float {
				for x in XMM_ALLOCATABLE {
					if xmm_used[x] {
						continue
					}
					if ra_reg_ok(u8(x), .XMM, intervals, active[:], cur) {
						picked = M_Loc{kind = .XMM, reg = u8(x)}
						found = true
						break
					}
				}
			} else {
				for r in GP_ALLOCATABLE {
					if gp_used[r] {
						continue
					}
					if ra_reg_ok(u8(r), .GP, intervals, active[:], cur) {
						picked = M_Loc{kind = .GP, reg = u8(r)}
						found = true
						break
					}
				}
			}
			if found && words == 2 {
				picked.reg2 = 0
				if is_float {
					for x in XMM_ALLOCATABLE {
						if xmm_used[x] || u8(x) == picked.reg {
							continue
						}
						if ra_reg_ok(u8(x), .XMM, intervals, active[:], cur) {
							picked.reg2 = u8(x)
							break
						}
					}
				} else {
					for r in GP_ALLOCATABLE {
						if gp_used[r] || u8(r) == picked.reg {
							continue
						}
						if ra_reg_ok(u8(r), .GP, intervals, active[:], cur) {
							picked.reg2 = u8(r)
							break
						}
					}
				}
				if picked.reg2 == 0 {
					found = false
					picked = M_Loc{}
				}
			}
		}

		if found {
			cur.loc = picked
			cur.active = true
			if picked.kind == .GP {
				gp_used[picked.reg] = true
				if picked.reg2 != 0 {
					gp_used[picked.reg2] = true
				}
			} else if picked.kind == .XMM {
				xmm_used[picked.reg] = true
				if picked.reg2 != 0 {
					xmm_used[picked.reg2] = true
				}
			}
			if words == 2 {
				alloc.pair_regs += 1
			}
			alloc.in_regs += 1
			ra_active_insert(&active, idx, intervals)
			continue
		}

		// No register: evict the active interval with the lowest weight when
		// it is cheaper than spilling the current one.
		victim := -1
		victim_weight := cur.weight
		for ai in active {
			if intervals[ai].weight < victim_weight {
				victim_weight = intervals[ai].weight
				victim = ai
			}
		}
		if victim >= 0 {
			v := &intervals[victim]
			if v.loc.kind == .GP {
				gp_used[v.loc.reg] = false
				if v.loc.reg2 != 0 {
					gp_used[v.loc.reg2] = false
				}
			} else if v.loc.kind == .XMM {
				xmm_used[v.loc.reg] = false
				if v.loc.reg2 != 0 {
					xmm_used[v.loc.reg2] = false
				}
			}
			ra_active_remove(&active, victim)
			ra_spill(v, &slot_list)
			alloc.spilled += 1
			ki -= 1 // reprocess the current interval with the freed register
			continue
		}
		ra_spill(cur, &slot_list)
		alloc.spilled += 1
	}

	// --- Callee-saved registers used by the final assignment ---
	for r in GP_CALLEE_SAVED {
		used := false
		for &iv in intervals {
			if iv.spilled || iv.loc.kind != .GP {
				continue
			}
			if iv.loc.reg == u8(r) || iv.loc.reg2 == u8(r) {
				used = true
				break
			}
		}
		if used {
			alloc.saved_gp[alloc.saved_count] = r
			alloc.saved_count += 1
		}
	}

	// --- Materialize locations and the frame ---
	slot_offs := make([]i32, len(slot_list))
	defer delete(slot_offs)
	ra_layout_frame(fn, &alloc, slot_list[:], slot_offs, outgoing)
	for &iv in intervals {
		if iv.spilled {
			alloc.locs[iv.vreg] = M_Loc{kind = .Slot, slot = slot_offs[iv.slot_id]}
		} else if iv.loc.kind != .None {
			alloc.locs[iv.vreg] = iv.loc
		}
	}

	if env := os.get_env("ODINC_SSA_DUMP", context.temp_allocator); env != "" {
		for &iv in intervals {
			fmt.eprintf("interval v%d [%d,%d) w=%.2f calls=%d loc=%v reg=%d spill=%v\n", iv.vreg, iv.start, iv.end, iv.weight, iv.crossed_calls, iv.loc.kind, iv.loc.reg, iv.spilled)
		}
	}
	ra_rewrite(fn, &alloc)
	return alloc
}

// ra_layout_frame assigns frame offsets: callee-saved save area, spill slots,
// alloca objects, then the outgoing call area at the bottom. All distances are
// below rbp.
@(private)
ra_layout_frame :: proc(fn: ^M_Function, alloc: ^M_Alloc, slot_list: []Ra_Slot, slot_offs: []i32, outgoing: int) {
	used := 0
	for i in 0 ..< alloc.saved_count {
		used = align_up_int(used + 8, 8)
		alloc.saved_disp[i] = i32(used)
	}
	for sl, si in slot_list {
		used = align_up_int(used + sl.size, 8)
		slot_offs[si] = i32(used)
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
}

// --- Parallel moves ---

M_Move :: struct {
	dst:     M_Operand,
	src:     M_Operand,
	type_id: types.ID,
}

@(private)
ra_operand_eq :: proc(a, b: M_Operand) -> bool {
	if a.kind != b.kind {
		return false
	}
	switch a.kind {
	case .None:
		return true
	case .Imm:
		return a.imm == b.imm
	case .Frame, .Stack:
		return a.disp == b.disp
	case .VReg, .GP, .XMM:
		return a.id == b.id
	}
	return false
}

@(private)
ra_scratch_for :: proc(op: M_Operand) -> M_Operand {
	if op.kind == .XMM {
		return m_xmm(PAR_SCRATCH_XMM)
	}
	return m_gp(PAR_SCRATCH_GP)
}

// resolve_moves orders a parallel copy: every source is read before any
// destination is written, cycles are broken with a scratch register, and
// self-moves are dropped. Returns the ordered sequential move list.
resolve_moves :: proc(moves: []M_Move) -> [dynamic]M_Move {
	out := make([dynamic]M_Move, 0, len(moves))
	work := make([]M_Move, len(moves))
	defer delete(work)
	copy(work, moves)
	done := make([]bool, len(work))
	defer delete(done)
	remaining := 0
	for mv, i in work {
		if ra_operand_eq(mv.dst, mv.src) {
			done[i] = true
		} else {
			remaining += 1
		}
	}
	for remaining > 0 {
		progress := false
		for i in 0 ..< len(work) {
			if done[i] {
				continue
			}
			blocked := false
			for j in 0 ..< len(work) {
				if done[j] || j == i {
					continue
				}
				if ra_operand_eq(work[j].src, work[i].dst) {
					blocked = true
					break
				}
			}
			if blocked {
				continue
			}
			append(&out, work[i])
			done[i] = true
			remaining -= 1
			progress = true
		}
		if progress {
			continue
		}
		// Cycle: save one destination to the scratch register, then redirect
		// every remaining reader of that destination to the scratch.
		save := -1
		for i in 0 ..< len(work) {
			if !done[i] {
				save = i
				break
			}
		}
		scratch := ra_scratch_for(work[save].dst)
		append(&out, M_Move{dst = scratch, src = work[save].dst, type_id = work[save].type_id})
		for i in 0 ..< len(work) {
			if done[i] {
				continue
			}
			if ra_operand_eq(work[i].src, work[save].dst) {
				work[i].src = scratch
			}
		}
	}
	return out
}

// ra_operand maps one MIR operand to its allocated location.
@(private)
ra_operand :: proc(op: M_Operand, alloc: ^M_Alloc) -> M_Operand {
	if op.kind != .VReg {
		return op
	}
	loc := alloc.locs[int(op.id)]
	switch loc.kind {
	case .GP:
		return m_gp(Reg(loc.reg))
	case .XMM:
		return m_xmm(Xmm(loc.reg))
	case .Slot:
		return m_frame(int(loc.slot))
	case .None:
	}
	return op
}

// ra_rewrite maps every vreg operand to its location and expands parallel-move
// groups into ordered sequential moves.
@(private)
ra_rewrite :: proc(fn: ^M_Function, alloc: ^M_Alloc) {
	out := make([dynamic]M_Instr, 0, len(fn.insts))
	i := 0
	for i < len(fn.insts) {
		inst := fn.insts[i]
		if inst.par != 0 {
			j := i
			for j < len(fn.insts) && fn.insts[j].par == inst.par {
				j += 1
			}
			moves := make([]M_Move, j - i)
			for k in i ..< j {
				dst := ra_operand(fn.insts[k].dst, alloc)
				src := ra_operand(fn.insts[k].a, alloc)
				if ra_operand_eq(dst, src) {
					alloc.coalesced += 1
				}
				moves[k - i] = M_Move{dst = dst, src = src, type_id = fn.insts[k].type}
			}
			resolved := resolve_moves(moves)
			for mv in resolved {
				if ra_operand_eq(mv.dst, mv.src) {
					continue
				}
				append(&out, M_Instr{op = .Mov, type = mv.type_id, dst = mv.dst, a = mv.src})
			}
			delete(resolved)
			delete(moves)
			i = j
			continue
		}
		inst.dst = ra_operand(inst.dst, alloc)
		inst.a = ra_operand(inst.a, alloc)
		inst.b = ra_operand(inst.b, alloc)
		if inst.op == .Mov && ra_operand_eq(inst.dst, inst.a) {
			alloc.coalesced += 1
			i += 1
			continue
		}
		append(&out, inst)
		i += 1
	}
	delete(fn.insts)
	fn.insts = out
}
