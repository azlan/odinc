package x64

import ir "../../ir"
import types "../../types"
import arena "../../arena"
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
// rsp/rbp are reserved. The encoder's scratch registers (rax rcx rdx r10 in GP
// and xmm0 xmm1 in SSE) are modelled as fixed clobber points (m_instr_scratch),
// so every other register - including r11 and xmm15 - is allocatable. Parallel
// moves break cycles through a dedicated frame temp (never a live register),
// so no register is permanently reserved for move resolution.

Regalloc_Mode :: enum u8 {
	Spill,  // M8.2 all-spilled allocation (reference mode)
	Linear, // M8.3 linear scan
}

// --- Allocatable register file ---

@(private)
GP_ALLOCATABLE := [?]Reg{.RSI, .RDI, .R8, .R9, .RBX, .R12, .R13, .R14, .R15, .RAX, .RCX, .RDX, .R10, .R11}

@(private)
XMM_ALLOCATABLE := [?]Xmm{.XMM2, .XMM3, .XMM4, .XMM5, .XMM6, .XMM7, .XMM8, .XMM9, .XMM10, .XMM11, .XMM12, .XMM13, .XMM14, .XMM0, .XMM1, .XMM15}

// Default cycle-breaking scratch used by resolve_moves when no dedicated frame
// temporary is supplied (the all-spilled reference and unit tests). The linear
// allocator reserves an 8-byte frame temp instead, which cannot collide with
// any live register.
PAR_SCRATCH_GP :: Reg.R11
PAR_SCRATCH_XMM :: Xmm.XMM15

// Caller-saved GP registers the allocator can hand out. Values live across a
// call cannot use them (fixed ABI clobber points). All XMM registers are
// caller-saved under SysV, so XMM values live across calls always spill.
@(private)
GP_CALLER_SAVED := [?]Reg{.RAX, .RCX, .RDX, .RSI, .RDI, .R8, .R9, .R10, .R11}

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

// Ra_Def_Prov is one definition site of a vreg, recorded by a plain
// per-instruction scan that does not share the rewrite's unit/group logic. It
// is the independent oracle for "every spilled value's definition got its
// slot store": a rewrite that misses a definition (the 2nd member of a
// parallel-move group) cannot hide it by walking the same units.
Ra_Def_Prov :: struct {
	vreg: int,
	inst: int, // original MIR instruction index (-1: ABI prologue)
	pos:  int, // doubled definition position
}

// Ra_Store_Prov is one spill-slot word store emitted by the rewrite. It links
// the emitted store back to the value it claims to save, so the post-rewrite
// verifier can check provenance (which value went into the slot, from where,
// in which block) instead of only definite assignment, which counts any store
// as a definition - including one that saved a stale register.
Ra_Store_Prov :: struct {
	inst:     int, // rewritten MIR index of the store move
	vreg:     int,
	seg:      int,   // segment whose slot word is written
	word:     int,   // which machine word of the value
	from:     M_Loc, // register location the store reads
	to:       M_Loc, // slot location of the word
	at_def:   bool,
	def_inst: int, // at_def: original MIR index of the definition (-1: ABI prologue)
	at:       int, // original MIR index the store is emitted before
	block:    int, // block the store is meant to execute in
}

// Ra_Read_Prov is one read of a spill-slot word in the rewritten MIR, with the
// vreg/segment the reader believes it is reading.
Ra_Read_Prov :: struct {
	inst: int, // rewritten MIR index of the reading instruction
	vreg: int,
	seg:  int,
	word: int,
	slot: i32, // frame distance of the word read
}

// Ra_Prov is the rewrite's provenance trace for the post-rewrite verifier.
// Debug only: ra_rewrite fills it when ODINC_DEBUG_SSA_VERIFY asks for it, and it is
// empty otherwise.
Ra_Prov :: struct {
	recorded: bool,
	defs:     []Ra_Def_Prov,
	stores:   []Ra_Store_Prov,
	reads:    []Ra_Read_Prov,
}

M_Alloc :: struct {
	mode:       Regalloc_Mode,
	slots:      []i32,   // .Spill: per vreg positive distance below rbp
	locs:       []M_Loc, // per vreg: the location of its first segment
	frame_size: int,
	// Over-aligned frame: some alloca needs more than 16-byte alignment.
	// frame_align is the required alignment (a power of two) and the prologue
	// rounds rbp down to it, so every slot laid out below rbp is aligned. The
	// original rbp is saved at [rbp - rbp_save_disp] and the epilogue restores
	// rsp from that slot. frame_align is 1 (and rbp_save_disp 0) otherwise.
	frame_align:   int,
	rbp_save_disp: i32,
	// Debug only: spill-store provenance recorded by ra_rewrite for the
	// post-rewrite verifier (ODINC_DEBUG_SSA_VERIFY).
	prov:       Ra_Prov,
	// .Linear: the segment chain of every vreg after splitting (the machine
	// verifier and the rewrite consume it). segs is ordered by creation;
	// seg_head[v] is the first segment of vreg v, linked through Ra_Seg.next.
	segs:      []Ra_Seg,
	seg_head:  []int,
	// Callee-saved GP registers used by the function, with the frame distance
	// of their save slot (prologue stores, epilogue restores).
	saved_gp:    [5]Reg,
	saved_disp:  [5]i32,
	saved_count: int,
	// Per vreg: the frame distance of the object when the vreg is an Alloca
	// result (0 otherwise). The prologue copies incoming aggregate
	// parameters into these objects by frame address.
	alloca_off: []i32,
	// Linear mode: frame distance (below rbp) of the 8-byte temporary used to
	// break parallel-copy cycles. Never allocated to a value.
	scratch_off: i32,
	// Debug only: frame composition in bytes, printed by ODINC_DEBUG_FRAME.
	// frame_slots is the spill-slot area (including alignment padding),
	// frame_allocas the alloca-object area; when frame_unified is set both
	// kinds share one pool and frame_allocas is its whole area.
	frame_slots:   int,
	frame_allocas: int,
	frame_unified: bool,
	// Debug only: the unified pool's area and the separate layout's area.
	frame_pool: int,
	frame_base: int,
	// Statistics: the differential tests use them as proof that real
	// allocation happened.
	vregs:         int,
	in_regs:       int,
	spilled:       int,
	pair_regs:     int,
	call_crossing: int,
	coalesced:     int,
	folds:         int,
	splits:        int, // intervals split for a second chance at a register
	remat:         int, // uses served by rematerialization instead of a reload
	peeps:         int, // post-allocation peephole rewrites
}

m_alloc_destroy :: proc(alloc: ^M_Alloc) {
	delete(alloc.slots)
	delete(alloc.locs)
	delete(alloc.segs)
	delete(alloc.seg_head)
	delete(alloc.alloca_off)
	delete(alloc.prov.defs)
	delete(alloc.prov.stores)
	delete(alloc.prov.reads)
	alloc^ = M_Alloc{}
}

// ra_scope_promote_slice copies a slice out of a scoped arena into the
// arena's parent allocator when the slice lives in the scope; a parent-owned
// slice is returned unchanged.
@(private)
ra_scope_promote_slice :: proc(s: ^arena.Scoped, data: []$T) -> []T {
	if len(data) == 0 || !arena.scoped_owns(s, raw_data(data)) {
		return data
	}
	out := make([]T, len(data), s.parent)
	copy(out, data)
	return out
}

// ra_scope_promote copies everything allocate_mir returns out of its scoped
// arena into the parent (the build arena), so the scope can be destroyed while
// the encoder still reads the allocation. The rewritten instruction list and
// every M_Alloc slice are plain data, with no pointers back into the scope.
@(private)
ra_scope_promote :: proc(s: ^arena.Scoped, fn: ^M_Function, alloc: ^M_Alloc) {
	if arena.scoped_owns(s, raw_data(fn.insts)) {
		n := len(fn.insts)
		p := make([dynamic]M_Instr, n, n, s.parent)
		copy(p[:], fn.insts[:])
		fn.insts = p
	}
	alloc.slots = ra_scope_promote_slice(s, alloc.slots)
	alloc.locs = ra_scope_promote_slice(s, alloc.locs)
	alloc.segs = ra_scope_promote_slice(s, alloc.segs)
	alloc.seg_head = ra_scope_promote_slice(s, alloc.seg_head)
	alloc.alloca_off = ra_scope_promote_slice(s, alloc.alloca_off)
	alloc.prov.defs = ra_scope_promote_slice(s, alloc.prov.defs)
	alloc.prov.stores = ra_scope_promote_slice(s, alloc.prov.stores)
	alloc.prov.reads = ra_scope_promote_slice(s, alloc.prov.reads)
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

// Ra_Loop is one natural loop in instruction positions: every block from the
// header to the latch. A split inside the loop for a value live at the header
// needs the restore plan of ra_loop_split_plan; without it the split is
// declined and the value spills (or keeps its register) as a whole segment.
@(private)
Ra_Loop :: struct {
	header:        int, // doubled position of the header block's first instruction
	latch_end:     int, // doubled position after the latch block's last instruction
	header_block:  int, // block index of the header
	latch_block:   int, // block index of the latch (the back-edge source)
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
	loops:      [dynamic]Ra_Loop,
	// Dominators (Cooper-Harvey-Kennedy over reverse postorder), built on
	// demand by ra_build_dominators. idom[b] is b's immediate dominator,
	// rpo_num[b] its reverse-postorder number (-1 when unreachable).
	idom:       []int,
	rpo_num:    []int,
	dom_ready:  bool,
}

@(private)
ra_liveness_destroy :: proc(lv: ^Ra_Liveness) {
	delete(lv.block_of)
	for s in lv.succs {
		delete(s)
	}
	delete(lv.succs)
	delete(lv.blocks)
	delete(lv.idom)
	delete(lv.rpo_num)
	delete(lv.live_in)
	delete(lv.live_out)
	delete(lv.loop_depth)
	delete(lv.loops)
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
		if inst.c.kind == .VReg { append(uses, int(inst.c.id)) }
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

	// Loop ranges and depth: every back edge (a successor at or before the
	// block in layout order) spans one natural loop [header, latch].
	lv.loop_depth = make([]int, nblocks)
	for b in 0 ..< nblocks {
		for s in lv.succs[b] {
			if s > b {
				continue
			}
			append(&lv.loops, Ra_Loop{
				header = 2 * lv.blocks[s].first,
				latch_end = 2 * lv.blocks[b].last + 1,
				header_block = s,
				latch_block = b,
			})
			for k in s ..= b {
				lv.loop_depth[k] += 1
			}
		}
	}
	return lv
}

// ra_build_dominators fills lv.idom/rpo_num on demand (Cooper, Harvey and
// Kennedy's iterative algorithm over reverse postorder). Splits need dominance
// queries: a spill store at a split point must dominate every later read of
// the tail, not just the first reload.
@(private)
ra_build_dominators :: proc(lv: ^Ra_Liveness) {
	if lv.dom_ready {
		return
	}
	lv.dom_ready = true
	n := len(lv.blocks)
	lv.idom = make([]int, n)
	lv.rpo_num = make([]int, n)
	for &d in lv.idom {
		d = -1
	}
	for &r in lv.rpo_num {
		r = -1
	}
	if n == 0 {
		return
	}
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
	// Reverse postorder by iterative DFS from the entry block.
	order := make([dynamic]int, 0, n)
	defer delete(order)
	visited := make([]bool, n)
	defer delete(visited)
	stack := make([dynamic]int, 0, n)
	defer delete(stack)
	append(&stack, 0)
	visited[0] = true
	for len(stack) > 0 {
		b := stack[len(stack) - 1]
		advanced := false
		for s in lv.succs[b] {
			if !visited[s] {
				visited[s] = true
				append(&stack, s)
				advanced = true
				break
			}
		}
		if !advanced {
			append(&order, b)
			pop(&stack)
		}
	}
	// `order` is postorder; number blocks in reverse.
	for b, i in order {
		lv.rpo_num[b] = len(order) - 1 - i
	}
	idom := lv.idom
	rpo_num := lv.rpo_num
	idom[0] = 0
	for changed := true; changed; {
		changed = false
		for b in 0 ..< n {
			if b == 0 || rpo_num[b] < 0 {
				continue
			}
			new_idom := -1
			for p in preds[b] {
				if rpo_num[p] < 0 || idom[p] < 0 {
					continue
				}
				new_idom = new_idom < 0 ? p : ra_dom_intersect(idom, rpo_num, p, new_idom)
			}
			if new_idom >= 0 && idom[b] != new_idom {
				idom[b] = new_idom
				changed = true
			}
		}
	}
}

@(private)
ra_dom_intersect :: proc(idom, rpo_num: []int, a, b: int) -> int {
	x, y := a, b
	for x != y {
		for rpo_num[x] > rpo_num[y] {
			x = idom[x]
		}
		for rpo_num[y] > rpo_num[x] {
			y = idom[y]
		}
	}
	return x
}

// ra_block_dominates reports whether block `a` dominates block `b`. Blocks
// outside the reachable set can never be proven, so a split relying on one is
// declined.
@(private)
ra_block_dominates :: proc(lv: ^Ra_Liveness, a, b: int) -> bool {
	if a == b {
		return true
	}
	if !lv.dom_ready || lv.rpo_num[a] < 0 || lv.rpo_num[b] < 0 {
		return false
	}
	x := b
	for steps := 0; x != a && x != 0 && steps <= len(lv.blocks); steps += 1 {
		x = lv.idom[x]
	}
	return x == a
}

// --- Scratch clobber points ---

// Ra_Clobbers indexes, per physical register, the MIR instructions whose
// encoding writes it as scratch (m_instr_scratch in ssa_encode). A segment may
// never be assigned a register over a range that contains one of its clobber
// points, which is what makes the encoder's fixed scratch usage safe with a
// fully allocatable register file.
@(private)
Ra_Clobbers :: struct {
	gp:  [16][dynamic]int, // instruction indices, ascending
	xmm: [16][dynamic]int,
}

@(private)
ra_clobbers_destroy :: proc(c: ^Ra_Clobbers) {
	for &l in c.gp {
		delete(l)
	}
	for &l in c.xmm {
		delete(l)
	}
	c^ = Ra_Clobbers{}
}

@(private)
ra_clobber_in_range :: proc(list: []int, lo, hi: int) -> bool {
	if hi < lo {
		return false
	}
	i, j := 0, len(list)
	for i < j {
		mid := (i + j) / 2
		if list[mid] < lo {
			i = mid + 1
		} else {
			j = mid
		}
	}
	return i < len(list) && list[i] <= hi
}

// ra_seg_clobber_mask returns the registers clobbered by any instruction in
// [start, end) (doubled positions).
@(private)
ra_seg_clobber_mask :: proc(c: ^Ra_Clobbers, start, end: int) -> (gp, xmm: u16) {
	lo := start / 2
	hi := (end - 1) / 2
	if end <= start {
		lo = start / 2
		hi = lo
	}
	for r in 0 ..< 16 {
		if ra_clobber_in_range(c.gp[r][:], lo, hi) {
			gp |= u16(1) << u16(r)
		}
		if ra_clobber_in_range(c.xmm[r][:], lo, hi) {
			xmm |= u16(1) << u16(r)
		}
	}
	return
}

@(private)
ra_build_clobbers :: proc(fn: ^M_Function) -> Ra_Clobbers {
	c := Ra_Clobbers{}
	for &inst, i in fn.insts {
		gp, xmm: u16
		if inst.par == 0 {
			gp, xmm = m_instr_scratch(&inst, fn.tt)
		}
		// A parallel-move group is expanded into concrete Mov instructions
		// during the rewrite; those encodings preserve every register they
		// touch (memory-to-memory and XMM staging save/restore rax) and break
		// cycles through the frame temp, so the pre-allocation group itself
		// clobbers no register.
		if i == 0 {
			// The prologue's parameter moves use rax/xmm0 as temporaries.
			gp |= mgp(.RAX)
			xmm |= mxmm(.XMM0)
		}
		for r in 0 ..< 16 {
			if gp & (u16(1) << u16(r)) != 0 {
				append(&c.gp[r], i)
			}
			if xmm & (u16(1) << u16(r)) != 0 {
				append(&c.xmm[r], i)
			}
		}
	}
	return c
}

// --- Live intervals and segments ---

@(private)
Remat_Kind :: enum u8 {
	None,
	Const, // defined by Mov_Imm: every use becomes an immediate
	Addr,  // defined by Alloca/Global_Addr/Proc_Addr: re-emit instead of reload
}

@(private)
Ra_Interval :: struct {
	vreg:          int,
	start:         int, // doubled instruction positions, half-open [start, end)
	end:           int,
	weight:        f64,
	hint:          int, // vreg to coalesce with, or -1
	// M8.225: preferred fixed locations for the two words of the value, from
	// the ABI moves that read or write it (call arguments, call results, the
	// hidden result buffer, the context). The allocator tries them like a
	// coalescing hint when the segment covers the move's position, so the
	// move becomes a self-move and disappears.
	fixed_hint:     [2]M_Loc,
	fixed_hint_pos: int, // doubled MIR position of the hint-producing move, -1 if none
	words:         u8,
	crossed_calls: int,
	remat:         Remat_Kind,
	remat_inst:    int, // MIR index of the defining instruction (remat template)
	remat_imm:     i64, // constant value for Remat_Kind.Const
	loop_carried:  bool, // extended across a back edge: splitting needs the ra_loop_split_plan restore plan
}

// Ra_Slot is one storage slot for a spilled segment. The span is the segment's
// linear range extended to whole blocks and to the value's full (loop-extended)
// interval: two segments whose spans are disjoint can never be live at the same
// point, so they may share the slot. vreg keeps the segments of one value apart
// even when their spans do not overlap.
@(private)
Ra_Slot :: struct {
	size:  int,
	start: int,
	end:   int,
	vreg:  int,
}

@(private)
Ra_Seg_State :: enum u8 {
	Unhandled, // queued for allocation
	Active,    // holds a register
	Spilled,   // lives in a stack slot
	Remat,     // constant: every use is materialized as an immediate
}

// Ra_Seg is one contiguous range of one virtual register with one location.
// Splitting replaces a range by a chain of segments; the head keeps the
// original register assignment for the positions before the split point.
@(private)
Ra_Seg :: struct {
	vreg:       int,
	start:      int, // doubled position, [start, end)
	end:        int,
	weight:     f64,
	loc:        M_Loc,
	slot_id:    int,
	state:      Ra_Seg_State,
	next:       int, // next segment of the same vreg in time order, -1 at the end
	remat_imm:    i64, // Remat only: the constant to materialize
	remat_inst:   int, // >= 0: MIR instruction to re-emit when this segment gets a register (or, on a loop-split Addr tail, into the head register at the latch, M8.151)
	crossed_calls: int, // call clobber points inside [start, end)
	gp_mask:      u16, // registers clobbered by the encoding inside [start, end)
	xmm_mask:     u16,
	// loop_split marks the head segment of a split inside a loop the value is
	// live-in to (ra_loop_split_plan): the head keeps its register up to the
	// split point, the next segment is the spill slot (or, for a
	// rematerializable Const, a rematerialized tail, M8.151), and ra_rewrite
	// emits a slot->register restore move - or a re-emitted definition for a
	// rematerializable value - before every unconditional jump from the
	// tail segment back to a head-segment block (the latch), so the next
	// iteration reads the header location again. Conditional tail->head
	// edges restore on a trampoline block the rewrite appends at the end of
	// the function, reached only by the taken branch.
	loop_split:   bool,
}

@(private)
Ra_Use_Index :: struct {
	positions: []int, // per vreg, sorted doubled use positions
	offset:    []int, // per vreg start into positions
	count:     []int, // per vreg number of uses
}

@(private)
ra_use_index_destroy :: proc(u: ^Ra_Use_Index) {
	delete(u.positions)
	delete(u.offset)
	delete(u.count)
	u^ = Ra_Use_Index{}
}

// ra_next_use returns the first use position of vreg `v` in [from, limit), or
// `limit` when there is none.
@(private)
ra_next_use :: proc(u: ^Ra_Use_Index, v: int, from: int, limit: int) -> int {
	for i in u.offset[v] ..< u.offset[v] + u.count[v] {
		p := u.positions[i]
		if p < from {
			continue
		}
		if p >= limit {
			return limit
		}
		return p
	}
	return limit
}

// Ra_Heap is a binary min-heap of segment indices ordered by (start, index):
// deterministic and O(log n) for the split tails pushed during allocation.
@(private)
Ra_Heap :: struct {
	items: [dynamic]int,
}

@(private)
ra_heap_less :: proc(segs: []Ra_Seg, a, b: int) -> bool {
	if segs[a].start != segs[b].start {
		return segs[a].start < segs[b].start
	}
	return a < b
}

@(private)
ra_heap_push :: proc(h: ^Ra_Heap, segs: []Ra_Seg, si: int) {
	append(&h.items, si)
	i := len(h.items) - 1
	for i > 0 {
		parent := (i - 1) / 2
		if !ra_heap_less(segs, h.items[i], h.items[parent]) {
			break
		}
		h.items[i], h.items[parent] = h.items[parent], h.items[i]
		i = parent
	}
}

@(private)
ra_heap_pop :: proc(h: ^Ra_Heap, segs: []Ra_Seg) -> int {
	top := h.items[0]
	last := pop(&h.items)
	if len(h.items) > 0 {
		h.items[0] = last
		i := 0
		for {
			l := 2 * i + 1
			r := l + 1
			small := i
			if l < len(h.items) && ra_heap_less(segs, h.items[l], h.items[small]) {
				small = l
			}
			if r < len(h.items) && ra_heap_less(segs, h.items[r], h.items[small]) {
				small = r
			}
			if small == i {
				break
			}
			h.items[i], h.items[small] = h.items[small], h.items[i]
			i = small
		}
	}
	return top
}

// --- Bank and location helpers ---

@(private)
ra_vreg_words :: proc(fn: ^M_Function, v: int) -> u8 {
	class := fn.vregs[v].class
	if class == .Pair_Int || class == .Pair_Float {
		return 2
	}
	return 1
}

// ra_vreg_bytes is the storage size of one vreg: a Vec128 value is one XMM
// register but 16 bytes of spill slot.
@(private)
ra_vreg_bytes :: proc(fn: ^M_Function, v: int) -> int {
	if fn.vregs[v].class == .Vec128 {
		return 16
	}
	return int(ra_vreg_words(fn, v)) * 8
}

@(private)
ra_vreg_is_float :: proc(fn: ^M_Function, v: int) -> bool {
	class := fn.vregs[v].class
	return class == .Float || class == .Pair_Float || class == .Vec128
}

@(private)
ra_loc_eq :: proc(a, b: M_Loc) -> bool {
	if a.kind != b.kind {
		return false
	}
	#partial switch a.kind {
	case .GP, .XMM:
		return a.reg == b.reg && a.reg2 == b.reg2
	case .Slot:
		return a.slot == b.slot
	}
	return true
}

// ra_seg_reg_ok reports whether `reg` can be assigned to segment `cur` in the
// given bank: it must respect call clobber points (fixed ABI intervals) and not
// be held by an active overlapping segment.
@(private)
ra_seg_reg_ok :: proc(reg: u8, kind: M_Loc_Kind, active: []int, segs: []Ra_Seg, cur: ^Ra_Seg) -> bool {
	if kind == .GP && cur.gp_mask & (u16(1) << u16(reg)) != 0 {
		return false
	}
	if kind == .XMM && cur.xmm_mask & (u16(1) << u16(reg)) != 0 {
		return false
	}
	if cur.crossed_calls > 0 {
		if kind == .XMM {
			return false // every XMM register is caller-saved
		}
		if kind == .GP && ra_gp_caller_saved(Reg(reg)) {
			return false
		}
	}
	for ai in active {
		s := &segs[ai]
		if s.loc.kind != kind {
			continue
		}
		if s.loc.reg == reg || s.loc.reg2 == reg {
			return false
		}
	}
	return true
}

@(private)
ra_seg_loc_ok :: proc(loc: M_Loc, active: []int, segs: []Ra_Seg, cur: ^Ra_Seg) -> bool {
	if !ra_seg_reg_ok(loc.reg, loc.kind, active, segs, cur) {
		return false
	}
	if loc.reg2 != 0 && !ra_seg_reg_ok(loc.reg2, loc.kind, active, segs, cur) {
		return false
	}
	return true
}

@(private)
ra_active_insert :: proc(active: ^[dynamic]int, idx: int, segs: []Ra_Seg) {
	end := segs[idx].end
	i := 0
	for i < len(active^) && segs[active[i]].end <= end {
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

@(private)
ra_claim :: proc(loc: M_Loc, gp_used, xmm_used: ^[16]bool) {
	if loc.kind == .GP {
		gp_used[loc.reg] = true
		if loc.reg2 != 0 {
			gp_used[loc.reg2] = true
		}
	} else if loc.kind == .XMM {
		xmm_used[loc.reg] = true
		if loc.reg2 != 0 {
			xmm_used[loc.reg2] = true
		}
	}
}

@(private)
ra_release :: proc(loc: M_Loc, gp_used, xmm_used: ^[16]bool) {
	if loc.kind == .GP {
		gp_used[loc.reg] = false
		if loc.reg2 != 0 {
			gp_used[loc.reg2] = false
		}
	} else if loc.kind == .XMM {
		xmm_used[loc.reg] = false
		if loc.reg2 != 0 {
			xmm_used[loc.reg2] = false
		}
	}
}

// ra_crossed_calls counts the call clobber points inside [start, end).
@(private)
ra_crossed_calls :: proc(call_positions: []int, start, end: int) -> int {
	n := 0
	for p in call_positions {
		if start < 2 * p + 2 && 2 * p < end {
			n += 1
		}
	}
	return n
}

// ra_slot_span is the position range a slot for `seg` must stay reserved over:
// the segment's own range, the value's whole loop-extended interval (the same
// interference range register assignment trusts), widened to whole blocks so a
// shared slot never aliases a value that is live elsewhere in the same block.
@(private)
ra_slot_span :: proc(seg: ^Ra_Seg, iv: Ra_Interval, lv: ^Ra_Liveness) -> (start, end: int) {
	start = min(seg.start, iv.start)
	end = max(seg.end, iv.end)
	if len(lv.block_of) == 0 {
		return
	}
	lo := lv.block_of[start / 2]
	hi := lv.block_of[(end - 1) / 2]
	if lo > hi {
		lo, hi = hi, lo
	}
	start = min(start, 2 * lv.blocks[lo].first)
	end = max(end, 2 * lv.blocks[hi].last + 1)
	return
}

// ra_spill_seg puts segment `seg` in a stack slot. Slots are colored for reuse
// later (ra_color_slots): the span recorded here is the range over which the
// slot must stay reserved.
@(private)
ra_spill_seg :: proc(fn: ^M_Function, seg: ^Ra_Seg, slot_list: ^[dynamic]Ra_Slot, intervals: []Ra_Interval, lv: ^Ra_Liveness) {
	seg.state = .Spilled
	seg.loc = M_Loc{kind = .Slot}
	size := ra_vreg_bytes(fn, seg.vreg)
	start, end := ra_slot_span(seg, intervals[seg.vreg], lv)
	append(slot_list, Ra_Slot{size = size, start = start, end = end, vreg = seg.vreg})
	seg.slot_id = len(slot_list^) - 1
}

// Ra_Reservation is one header register of a loop-carried split
// (ra_loop_split_plan) held back from values that are live-in to a spanned
// loop header: such a value reads its header location in the next iteration,
// and the restore move at the latch writes the reserved register with the
// split value, so no other live-in value may sit there. A 2-word split value
// has one reservation per word register (same blocked set, copied), because
// the restore writes both. Values that are not live-in to any spanned header
// (their segment starts inside the loop and they are dead, or redefined,
// before any header-region read) may reuse the register in the loop body -
// freeing it is the point of the split.
@(private)
Ra_Reservation :: struct {
	reg:     u8,
	kind:    M_Loc_Kind,
	until:   int, // doubled latch_end of the outermost spanned loop
	vreg:    int,
	blocked: []bool, // per vreg: live-in to a spanned header (or the split value)
}

// ra_reservation_blocks reports whether `reg` of bank `kind` is reserved
// against the segment starting at `cur_start` of vreg `cur_vreg`.
@(private)
ra_reservation_blocks :: proc(reservations: []Ra_Reservation, kind: M_Loc_Kind, reg: u8, cur_vreg, cur_start: int) -> bool {
	for r in reservations {
		if r.kind == kind && r.reg == reg && cur_start < r.until && cur_vreg >= 0 && cur_vreg < len(r.blocked) && r.blocked[cur_vreg] {
			return true
		}
	}
	return false
}

// ra_find_partner picks the second register of a 2-word segment. `prefer` is
// the ABI partner register the value's second-word move wants (M8.225), or 0.
@(private)
ra_find_partner :: proc(fn: ^M_Function, cur: ^Ra_Seg, active: []int, segs: []Ra_Seg, gp_used, xmm_used: ^[16]bool, first: u8, reservations: []Ra_Reservation = nil, prefer: u8 = 0) -> u8 {
	if prefer != 0 && prefer != first {
		kind := M_Loc_Kind.XMM if ra_vreg_is_float(fn, cur.vreg) else M_Loc_Kind.GP
		used := xmm_used[Xmm(prefer)] if kind == .XMM else gp_used[Reg(prefer)]
		if !used && !ra_reservation_blocks(reservations, kind, prefer, cur.vreg, cur.start) && ra_seg_reg_ok(prefer, kind, active, segs, cur) {
			return prefer
		}
	}
	if ra_vreg_is_float(fn, cur.vreg) {
		for x in XMM_ALLOCATABLE {
			if xmm_used[x] || u8(x) == first {
				continue
			}
			if ra_reservation_blocks(reservations, .XMM, u8(x), cur.vreg, cur.start) {
				continue
			}
			if ra_seg_reg_ok(u8(x), .XMM, active, segs, cur) {
				return u8(x)
			}
		}
	} else {
		for r in GP_ALLOCATABLE {
			if gp_used[r] || u8(r) == first {
				continue
			}
			if ra_reservation_blocks(reservations, .GP, u8(r), cur.vreg, cur.start) {
				continue
			}
			if ra_seg_reg_ok(u8(r), .GP, active, segs, cur) {
				return u8(r)
			}
		}
	}
	return 0
}

// ra_pick_regs assigns registers to `cur`: the coalescing hint first (only for
// a vreg's first segment), then any free register of the right bank, then a
// partner register for 2-word values.
@(private)
ra_pick_regs :: proc(fn: ^M_Function, cur: ^Ra_Seg, active: []int, segs: []Ra_Seg, gp_used, xmm_used: ^[16]bool, hint: M_Loc, has_hint: bool, reservations: []Ra_Reservation = nil, hint2: M_Loc = {}, has_hint2 := false) -> (M_Loc, bool) {
	is_float := ra_vreg_is_float(fn, cur.vreg)
	words := int(ra_vreg_words(fn, cur.vreg))
	picked := M_Loc{}
	if has_hint {
		bank_ok := (is_float && hint.kind == .XMM) || (!is_float && hint.kind == .GP)
		if bank_ok && !ra_reservation_blocks(reservations, hint.kind, hint.reg, cur.vreg, cur.start) && ra_seg_loc_ok(hint, active, segs, cur) {
			picked = M_Loc{kind = hint.kind, reg = hint.reg}
			if words == 2 {
				prefer := u8(0)
				if has_hint2 && hint2.kind == hint.kind {
					prefer = hint2.reg
				}
				picked.reg2 = ra_find_partner(fn, cur, active, segs, gp_used, xmm_used, picked.reg, reservations, prefer)
				if picked.reg2 == 0 {
					picked = M_Loc{}
				}
			}
			if picked.kind != .None {
				return picked, true
			}
		}
	}
	if is_float {
		for x in XMM_ALLOCATABLE {
			if xmm_used[x] {
				continue
			}
			if ra_reservation_blocks(reservations, .XMM, u8(x), cur.vreg, cur.start) {
				continue
			}
			if ra_seg_reg_ok(u8(x), .XMM, active, segs, cur) {
				picked = M_Loc{kind = .XMM, reg = u8(x)}
				break
			}
		}
	} else {
		for r in GP_ALLOCATABLE {
			if gp_used[r] {
				continue
			}
			if ra_reservation_blocks(reservations, .GP, u8(r), cur.vreg, cur.start) {
				continue
			}
			if ra_seg_reg_ok(u8(r), .GP, active, segs, cur) {
				picked = M_Loc{kind = .GP, reg = u8(r)}
				break
			}
		}
	}
	if picked.kind == .None {
		return M_Loc{}, false
	}
	if words == 2 {
		picked.reg2 = ra_find_partner(fn, cur, active, segs, gp_used, xmm_used, picked.reg, reservations)
		if picked.reg2 == 0 {
			return M_Loc{}, false
		}
	}
	return picked, true
}

// --- Driver ---

// allocate_mir allocates every virtual register of `fn`: all-spilled in .Spill
// mode, linear scan in .Linear mode. `outgoing` is the outgoing call-argument
// area size; it is reserved at the bottom of the frame.
allocate_mir :: proc(fn: ^M_Function, outgoing: int, mode: Regalloc_Mode = .Linear, verify := false, name: string = "") -> M_Alloc {
	if mode == .Spill {
		alloc := ra_allocate_spill(fn, outgoing)
		if verify {
			ra_verify_or_panic(fn, &alloc)
		}
		return alloc
	}
	return ra_allocate_linear(fn, outgoing, verify, name)
}

// ra_verify_or_panic runs the machine-level verifier and aborts on failure.
// Debug only: tests and ODINC_DEBUG_SSA_VERIFY=1 reach it.
@(private)
ra_verify_or_panic :: proc(fn: ^M_Function, alloc: ^M_Alloc) {
	errs := verify_allocation(fn, alloc)
	defer verify_errors_destroy(&errs)
	if len(errs) > 0 {
		for e in errs {
			fmt.eprintfln("ssa verifier: %s", e)
		}
		// The function and its segment chain make the failure debuggable.
		m_function_dump(fn, "verifier failure")
		for s, i in alloc.segs {
			fmt.eprintf("seg %d v%d [%d,%d) state=%v reg=%d reg2=%d slot=%d\n", i, s.vreg, s.start, s.end, s.state, s.loc.reg, s.loc.reg2, s.loc.slot)
		}
		panic("SSA machine verification failed")
	}
}

// ra_expand_groups resolves parallel-move groups into ordered sequential
// moves at the vreg level (used by the all-spilled reference, whose operands
// stay virtual). A group's moves must read all sources before writing any
// destination: emitting them in program order is wrong whenever one move reads
// a vreg another move writes (phi swaps, crossed copies).
@(private)
ra_expand_groups :: proc(fn: ^M_Function) {
	out := make([dynamic]M_Instr, 0, len(fn.insts))
	i := 0
	for i < len(fn.insts) {
		inst := fn.insts[i]
		if inst.par == 0 {
			append(&out, inst)
			i += 1
			continue
		}
		j := i
		for j < len(fn.insts) && fn.insts[j].par == inst.par {
			j += 1
		}
		moves := make([]M_Move, j - i)
		for k in i ..< j {
			moves[k - i] = M_Move{dst = fn.insts[k].dst, src = fn.insts[k].a, type_id = fn.insts[k].type, op = fn.insts[k].op}
		}
		resolved := resolve_moves(moves)
		for mv in resolved {
			if ra_operand_eq(mv.dst, mv.src) {
				continue
			}
			append(&out, M_Instr{op = mv.op, type = mv.type_id, dst = mv.dst, a = mv.src})
		}
		delete(resolved)
		delete(moves)
		i = j
	}
	delete(fn.insts)
	fn.insts = out
}

// ra_max_alloca_align returns the largest alignment any Alloca in `fn`
// requires, rounded up to a power of two (the prologue realigns rbp with a
// mask). 1 when there is no alloca. Dynamic allocas are excluded: their
// alignment is applied to rsp at run time, not by the frame layout.
@(private)
ra_max_alloca_align :: proc(fn: ^M_Function) -> int {
	align := 1
	for inst in fn.insts {
		if inst.op != .Alloca || inst.size < 0 {
			continue
		}
		if a := int(inst.align); a > align {
			align = a
		}
	}
	pow := 1
	for pow < align {
		pow <<= 1
	}
	return pow
}

// ra_layout_frame_align reserves the saved-rbp slot of an over-aligned frame.
// Returns the starting `used` distance and records frame_align/rbp_save_disp.
// An alloca aligned beyond 16 cannot be placed relative to a merely
// 16-byte-aligned rbp, so the prologue rounds rbp down and saves the original
// value at the top of the frame (the direct emitter's aligned_frame scheme).
@(private)
ra_layout_frame_align :: proc(fn: ^M_Function, alloc: ^M_Alloc) -> int {
	alloc.frame_align = ra_max_alloca_align(fn)
	if alloc.frame_align <= 16 {
		return 0
	}
	alloc.rbp_save_disp = 8
	return 8
}

// ra_allocate_spill is the M8.2 reference allocator: one frame slot per vreg.
@(private)
ra_allocate_spill :: proc(fn: ^M_Function, outgoing: int) -> M_Alloc {
	ra_expand_groups(fn)
	alloc := M_Alloc{mode = .Spill}
	alloc.slots = make([]i32, len(fn.vregs))
	alloc.locs = make([]M_Loc, len(fn.vregs))
	alloc.vregs = len(fn.vregs)
	used := ra_layout_frame_align(fn, &alloc)
	slot_start := used
	for &slot, i in alloc.slots {
		used = align_up_int(used + ra_vreg_bytes(fn, i), 8)
		slot = i32(used)
		alloc.locs[i] = M_Loc{kind = .Slot, slot = slot}
	}
	alloc.frame_slots = used - slot_start
	alloc.spilled = len(fn.vregs)
	alloca_start := used
	for &inst in fn.insts {
		// Dynamic allocas live below the frame (rsp-lowered at run time):
		// no static slot, and alloca_off stays 0 for their results.
		if inst.op != .Alloca || inst.size < 0 {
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
		if alloc.alloca_off == nil {
			alloc.alloca_off = make([]i32, len(fn.vregs))
		}
		if inst.dst.kind == .VReg && int(inst.dst.id) < len(alloc.alloca_off) {
			alloc.alloca_off[int(inst.dst.id)] = i32(used)
		}
	}
	alloc.frame_allocas = used - alloca_start
	alloc.frame_size = align_up_int(used + outgoing, 16)
	return alloc
}

// ra_remat_kind classifies a value's definition for rematerialization.@(private)
ra_remat_kind :: proc(fn: ^M_Function, v: int, def_inst: int) -> (Remat_Kind, i64) {
	if def_inst < 0 || ra_vreg_words(fn, v) != 1 {
		return .None, 0
	}
	// A Vec128 value has no materializable immediate form in MIR: its moves
	// are whole-register movups, never a folded immediate.
	if fn.vregs[v].class == .Vec128 {
		return .None, 0
	}
	inst := &fn.insts[def_inst]
	#partial switch inst.op {
	case .Mov_Imm:
		// Only constants the encoder materializes in one short instruction.
		if u64(inst.imm) <= 0xffff_ffff {
			return .Const, inst.imm
		}
	case .Alloca:
		// A dynamic alloca's address is a run-time rsp value, not a frame
		// offset: never rematerialize it.
		if inst.size >= 0 {
			return .Addr, 0
		}
	case .Global_Addr, .Proc_Addr:
		return .Addr, 0
	}
	return .None, 0
}

@(private)
ra_allocate_linear :: proc(fn: ^M_Function, outgoing: int, verify := false, name: string = "") -> M_Alloc {
	alloc := M_Alloc{mode = .Linear}
	nv := len(fn.vregs)
	alloc.vregs = nv
	alloc.locs = make([]M_Loc, nv)
	for &l in alloc.locs {
		l = M_Loc{kind = .None}
	}
	if nv == 0 {
		// Nothing to allocate and no move can need the cycle temp.
		alloc.frame_size = align_up_int(outgoing, 16)
		return alloc
	}

	lv := ra_build_liveness(fn)
	defer ra_liveness_destroy(&lv)
	clobbers := ra_build_clobbers(fn)
	defer ra_clobbers_destroy(&clobbers)

	// --- Intervals from the unit walk ---
	intervals := make([]Ra_Interval, nv)
	defer delete(intervals)
	present := make([]bool, nv)
	defer delete(present)
	for &iv, i in intervals {
		iv = Ra_Interval{vreg = i, start = max(int), end = -1, hint = -1, fixed_hint_pos = -1, remat_inst = -1, words = ra_vreg_words(fn, i)}
	}
	// Use positions per vreg (sorted): needed for split points and weights.
	raw_use_vreg := make([dynamic]int)
	raw_use_pos := make([dynamic]int)
	defer {
		delete(raw_use_vreg)
		delete(raw_use_pos)
	}
	uses := make([dynamic]int)
	defs := make([dynamic]int)
	defer {
		delete(uses)
		delete(defs)
	}
	def_inst := make([]int, nv)
	defer delete(def_inst)
	for &d in def_inst {
		d = -1
	}
	// MIR vregs are not SSA values: a vreg may be defined more than once
	// (branch joins, phi copies). Rematerialization replays a single defining
	// instruction, so it is only sound for a vreg with exactly one definition.
	def_count := make([]int, nv)
	defer delete(def_count)
	// last_def[v] is the doubled position of v's last definition, or -1: a
	// split at p may only drop the remainder when no definition lives in
	// [p, end) (the encoder needs a location for every written operand).
	last_def := make([]int, nv)
	defer delete(last_def)
	for &d in last_def {
		d = -1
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
			append(&raw_use_vreg, u)
			append(&raw_use_pos, 2 * pos)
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
			if def_inst[d] < 0 {
				def_inst[d] = pos
			}
			def_count[d] += 1
			last_def[d] = def_pos
		}
	}
	// Bucket the uses by vreg, preserving the walk order.
	use_idx := Ra_Use_Index{
		offset = make([]int, nv + 1),
		count  = make([]int, nv),
	}
	defer ra_use_index_destroy(&use_idx)
	for u in raw_use_vreg {
		use_idx.count[u] += 1
	}
	total := 0
	for v in 0 ..< nv {
		use_idx.offset[v] = total
		total += use_idx.count[v]
	}
	use_idx.offset[nv] = total
	use_idx.positions = make([]int, total)
	fill := make([]int, nv)
	defer delete(fill)
	copy(fill, use_idx.offset[:nv])
	for i in 0 ..< len(raw_use_vreg) {
		u := raw_use_vreg[i]
		use_idx.positions[fill[u]] = raw_use_pos[i]
		fill[u] += 1
	}

	// Entry parameters are defined by the prologue, before the body.
	//
	// The prologue moves are one parallel group reading the incoming ABI
	// registers, so every entry parameter occupies its ABI register at
	// position 0 even when the body never uses it. Keep its interval
	// non-empty ([0,1)): an empty [0,0) interval expires exactly where the
	// next entry parameter starts, letting both share one register and the
	// group clobber one with the other (an unused parameter moved over the
	// live context pointer was the mip.odin crash, M8.52).
	for p in fn.params {
		if int(p) >= nv {
			continue
		}
		present[int(p)] = true
		if intervals[int(p)].start > 0 {
			intervals[int(p)].start = 0
		}
		if intervals[int(p)].end < 1 {
			intervals[int(p)].end = 1
		}
	}
	// The hidden result-buffer pointer is an entry parameter too, moved out of
	// the first argument register by the prologue.
	if fn.hidden_out != INVALID_VREG && int(fn.hidden_out) < nv {
		h := int(fn.hidden_out)
		present[h] = true
		if intervals[h].start > 0 {
			intervals[h].start = 0
		}
		if intervals[h].end < 1 {
			intervals[h].end = 1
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
	// It is also live at the branch that reaches the block: the edge copy that
	// (re)defines it sits in the successor, so a value live-in to a branch
	// target must be covered from the branch position itself.
	{
		label_block := make(map[u32]int)
		defer delete(label_block)
		for b in 0 ..< len(lv.blocks) {
			fi := lv.blocks[b].first
			if fn.insts[fi].op == .Label {
				label_block[u32(fn.insts[fi].imm)] = b
			}
		}
		for &inst, q in fn.insts {
			#partial switch inst.op {
			case .Jcc, .Jmp:
				t, found := label_block[u32(inst.imm)]
				if !found {
					continue
				}
				for v in 0 ..< nv {
					if !ra_bits_has(lv.live_in[t * lv.words:][:lv.words], v) {
						continue
					}
					if intervals[v].start > 2 * q {
						intervals[v].start = 2 * q
					}
				}
			}
		}
	}
	for &iv in intervals {
		if iv.end < iv.start {
			iv.end = iv.start
		}
	}

	// --- Call clobber points ---
	call_positions := make([dynamic]int)
	defer delete(call_positions)
	for &inst, i in fn.insts {
		if inst.op == .Call || inst.op == .Call_Indirect || inst.op == .Helper_Call {
			append(&call_positions, i)
		}
	}

	// --- Rematerialization candidates, call crossing, move hints ---
	for v in 0 ..< nv {
		if !present[v] {
			continue
		}
		kind, imm := ra_remat_kind(fn, v, def_inst[v])
		if def_count[v] != 1 {
			kind, imm = .None, 0
		}
		intervals[v].remat = kind
		intervals[v].remat_imm = imm
		intervals[v].remat_inst = def_inst[v]
		intervals[v].crossed_calls = ra_crossed_calls(call_positions[:], intervals[v].start, intervals[v].end)
		if intervals[v].crossed_calls > 0 {
			alloc.call_crossing += 1
		}
	}
	hint_of := make([]int, nv)
	defer delete(hint_of)
	for &h in hint_of {
		h = -1
	}
	// M8.225: ABI moves. A Mov between a vreg and a fixed ABI register (call
	// argument/result, hidden result buffer, context) makes that register a
	// preferred location for the vreg: allocated there, the move is a
	// self-move and the rewrite drops it.
	fixed_hint := make([][2]M_Loc, nv)
	fixed_hint_pos := make([]int, nv)
	defer delete(fixed_hint)
	defer delete(fixed_hint_pos)
	for &p in fixed_hint_pos {
		p = -1
	}
	for &inst, i in fn.insts {
		if inst.op != .Mov {
			continue
		}
		dv, dw := int(inst.dst.id), int(inst.dst.word)
		sv, sw := int(inst.a.id), int(inst.a.word)
		switch {
		case inst.dst.kind == .VReg && (inst.a.kind == .GP || inst.a.kind == .XMM):
			if dw < 2 && fixed_hint[dv][dw].kind == .None {
				fixed_hint[dv][dw] = M_Loc{kind = inst.a.kind == .GP ? .GP : .XMM, reg = u8(inst.a.id)}
				if dw == 0 {
					fixed_hint_pos[dv] = 2 * i
				}
			}
		case (inst.dst.kind == .GP || inst.dst.kind == .XMM) && inst.a.kind == .VReg:
			if sw < 2 && fixed_hint[sv][sw].kind == .None {
				fixed_hint[sv][sw] = M_Loc{kind = inst.dst.kind == .GP ? .GP : .XMM, reg = u8(inst.dst.id)}
				if sw == 0 {
					fixed_hint_pos[sv] = 2 * i + 1
				}
			}
		}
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
		iv.fixed_hint = fixed_hint[i]
		iv.fixed_hint_pos = fixed_hint_pos[i]
	}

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

	// --- Segments: one per present vreg, split during the scan ---
	segs := make([dynamic]Ra_Seg, 0, nv)
	seg_head := make([]int, nv)
	seg_last := make([]int, nv)
	defer {
		delete(segs)
		delete(seg_head)
		delete(seg_last)
	}
	for v in 0 ..< nv {
		seg_head[v] = -1
		seg_last[v] = -1
	}
	heap := Ra_Heap{}
	defer delete(heap.items)
	for v in 0 ..< nv {
		if !present[v] {
			continue
		}
		// A constant used once is never cheaper in a register: the use
		// materializes the immediate anyway, so rematerialize it and keep the
		// register for something that cannot fold.
		if intervals[v].remat == .Const && use_idx.count[v] <= 1 {
			si := len(segs)
			append(&segs, Ra_Seg{
				vreg = v, start = intervals[v].start, end = intervals[v].end,
				slot_id = -1, state = .Remat, next = -1, remat_inst = -1,
				remat_imm = intervals[v].remat_imm,
			})
			seg_head[v] = si
			seg_last[v] = si
			alloc.remat += 1
			continue
		}
		si := len(segs)
		gp_mask, xmm_mask := ra_seg_clobber_mask(&clobbers, intervals[v].start, intervals[v].end)
		append(&segs, Ra_Seg{
			vreg = v, start = intervals[v].start, end = intervals[v].end,
			weight = intervals[v].weight, slot_id = -1, state = .Unhandled, next = -1,
			remat_inst = -1, crossed_calls = intervals[v].crossed_calls,
			gp_mask = gp_mask, xmm_mask = xmm_mask,
		})
		seg_head[v] = si
		seg_last[v] = si
		ra_heap_push(&heap, segs[:], si)
	}

	// Benchmarking aid: ODINC_DEBUG_SSA_NOSPLIT disables interval splitting so the
	// whole-segment eviction path can be measured against it. Correctness
	// never depends on it.
	allow_split := os.get_env("ODINC_DEBUG_SSA_NOSPLIT", context.temp_allocator) == ""
	active := make([dynamic]int) // segment indices, sorted by end
	defer delete(active)
	gp_used := [16]bool{}
	xmm_used := [16]bool{}
	slot_list := make([dynamic]Ra_Slot)
	defer delete(slot_list)
	// Header-register reservations of loop-carried splits (ra_loop_split_plan):
	// the register stays unavailable to values live-in to a spanned header
	// until the outermost spanned latch.
	reservations := make([dynamic]Ra_Reservation)
	defer {
		for r in reservations {
			delete(r.blocked)
		}
		delete(reservations)
	}
	loop_header_blocks := make([dynamic]int)
	defer delete(loop_header_blocks)

	for len(heap.items) > 0 {
		si := ra_heap_pop(&heap, segs[:])
		if segs[si].state != .Unhandled {
			continue
		}
		// A constant split tail never needs storage: every use is an immediate.
		if segs[si].remat_inst >= 0 && intervals[segs[si].vreg].remat == .Const {
			segs[si].state = .Remat
			segs[si].remat_imm = intervals[segs[si].vreg].remat_imm
			segs[si].loc = M_Loc{}
			alloc.remat += 1
			continue
		}
		// Expire segments that end before this one starts.
		for len(active) > 0 && segs[active[0]].end <= segs[si].start {
			old := active[0]
			ra_release(segs[old].loc, &gp_used, &xmm_used)
			ordered_remove(&active, 0)
		}
		hint := M_Loc{}
		hint2 := M_Loc{}
		has_hint := false
		has_hint2 := false
		{
			iv := &intervals[segs[si].vreg]
			if iv.fixed_hint[0].kind != .None && iv.fixed_hint_pos >= 0 && segs[si].start <= iv.fixed_hint_pos && iv.fixed_hint_pos <= segs[si].end {
				// M8.225: the ABI move reading or writing this value wants it
				// in a fixed register.
				hint = iv.fixed_hint[0]
				has_hint = true
				if iv.fixed_hint[1].kind != .None {
					hint2 = iv.fixed_hint[1]
					has_hint2 = true
				}
			} else if iv.hint >= 0 && segs[si].start == iv.start && seg_head[iv.hint] >= 0 {
				// The hint is the value a move reads: look at its location just
				// before the current position (it may expire exactly here).
				hint_pos := segs[si].start - 1
				if hint_pos < 0 {
					hint_pos = 0
				}
				hs := ra_seg_seek(segs[:], seg_head[iv.hint], hint_pos)
				if hs >= 0 && segs[hs].state != .Spilled && segs[hs].state != .Remat && segs[hs].loc.kind != .None {
					hint = segs[hs].loc
					has_hint = true
				}
			}
		}
		for {
			loc, ok := ra_pick_regs(fn, &segs[si], active[:], segs[:], &gp_used, &xmm_used, hint, has_hint, reservations[:], hint2, has_hint2)
			if ok {
				segs[si].loc = loc
				segs[si].state = .Active
				ra_claim(loc, &gp_used, &xmm_used)
				if ra_vreg_words(fn, segs[si].vreg) == 2 {
					alloc.pair_regs += 1
				}
				alloc.in_regs += 1
				ra_active_insert(&active, si, segs[:])
				break
			}
			if intervals[segs[si].vreg].remat == .Const {
				// Rematerialize instead of evicting or spilling: every use
				// becomes an immediate and the defining move is dropped by
				// the rewrite.
				segs[si].state = .Remat
				segs[si].remat_imm = intervals[segs[si].vreg].remat_imm
				segs[si].loc = M_Loc{}
				alloc.remat += 1
				break
			}
			// Evict the active segment with the lowest weight, but only when
			// it is clearly cheaper than spilling the current one: this
			// backend folds most reloads into memory operands, so a spill costs
			// about one store while an eviction adds boundary moves.
			victim := -1
			victim_weight := segs[si].weight / 2
			for ai in active {
				if segs[ai].weight < victim_weight {
					victim_weight = segs[ai].weight
					victim = ai
				}
			}
			if victim >= 0 && segs[victim].start < segs[si].start {
				vv := segs[victim].vreg
				// A split inside a spanned loop is declined by ra_split_unsafe
				// unless the restore plan (ra_loop_split_plan) proves the
				// slot->register restore at the latch sound; on any decline
				// the victim spills as a whole segment below, as before.
				unsafe_loop := ra_split_unsafe(intervals[vv].start, segs[si].start, lv.loops[:])
				loop_plan := false
				if unsafe_loop {
					loop_plan = ra_loop_split_plan(fn, &lv, intervals[:], segs[:], seg_head, &use_idx, last_def, victim, segs[si].start, &loop_header_blocks)
				}
				// A rematerializable victim approved by the plan splits
				// with a rematerialized restore at the latch (M8.151):
				// a Const tail becomes immediates, an Addr tail keeps its
				// slot but its segment records the defining instruction
				// for the rewrite to re-emit.
				loop_remat := loop_plan && intervals[vv].remat != .None
				can_split := allow_split && (!unsafe_loop || loop_plan)
				if can_split && ra_split_victim(fn, &segs, seg_last, &slot_list, &alloc, &use_idx, last_def, intervals[:], &lv, victim, segs[si].start, loop_remat) {
					if loop_plan && seg_last[vv] >= 0 && (segs[seg_last[vv]].state == .Spilled || segs[seg_last[vv]].state == .Remat) {
						segs[victim].loop_split = true
						until := 0
						blocked := make([]bool, nv)
						for hb in loop_header_blocks {
							for lp in lv.loops {
								if lp.header_block == hb && lp.latch_end > until {
									until = lp.latch_end
								}
							}
							for w in 0 ..< nv {
								if ra_bits_has(lv.live_in[hb * lv.words:][:lv.words], w) {
									blocked[w] = true
								}
							}
						}
						blocked[vv] = true
						append(&reservations, Ra_Reservation{reg = segs[victim].loc.reg, kind = segs[victim].loc.kind, until = until, vreg = vv, blocked = blocked})
						if ra_vreg_words(fn, vv) == 2 {
							// The second word's register gets the same
							// reservation (its own copy of the blocked set):
							// the latch restore writes it with the pair's
							// word 1, so no header-live-in value may sit
							// there either.
							blocked2 := make([]bool, nv)
							copy(blocked2, blocked)
							append(&reservations, Ra_Reservation{reg = segs[victim].loc.reg2, kind = segs[victim].loc.kind, until = until, vreg = vv, blocked = blocked2})
						}
					}
					ra_release(segs[victim].loc, &gp_used, &xmm_used)
					ra_active_remove(&active, victim)
					continue
				}
				// A victim that cannot be split (loop-carried across the back
				// edge without a restore plan from ra_loop_split_plan, or a
				// split whose spill store would not dominate its reloads) is
				// moved to a slot as a whole segment: its defs and
				// uses all map to the slot, no boundary move is introduced,
				// and its register goes to the higher-weight interval.
				ra_release(segs[victim].loc, &gp_used, &xmm_used)
				ra_spill_seg(fn, &segs[victim], &slot_list, intervals, &lv)
				alloc.spilled += 1
				ra_active_remove(&active, victim)
				continue
			}
			ra_spill_seg(fn, &segs[si], &slot_list, intervals[:], &lv)
			alloc.spilled += 1
			break
		}
	}

	// --- Callee-saved registers used by the final assignment ---
	for r in GP_CALLEE_SAVED {
		used := false
		for s in segs {
			if s.loc.kind != .GP {
				continue
			}
			if s.loc.reg == u8(r) || s.loc.reg2 == u8(r) {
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
	// Color the slot requests first: segments whose spans are disjoint share
	// one slot, so the frame only holds one slot per simultaneously-live set.
	slot_color, colored_slots := ra_color_slots(slot_list[:])
	defer {
		delete(slot_color)
		delete(colored_slots)
	}
	for &s in segs {
		if s.state == .Spilled {
			s.slot_id = slot_color[s.slot_id]
		}
	}
	slot_offs := make([]i32, len(colored_slots))
	defer delete(slot_offs)
	ra_layout_frame(fn, &alloc, colored_slots[:], slot_offs, outgoing, &lv, verify)
	for &s in segs {
		if s.state == .Spilled {
			s.loc = M_Loc{kind = .Slot, slot = slot_offs[s.slot_id]}
		}
	}
	if verify {
		// Debug invariant: segments sharing a frame slot must not overlap in
		// time - a slot is only handed to a new segment after the previous
		// occupant is dead. An overlap means the slot-reuse bookkeeping kept a
		// stale segment alive.
		for a in 0 ..< len(segs) {
			if segs[a].state != .Spilled {
				continue
			}
			for b in a + 1 ..< len(segs) {
				if segs[b].state != .Spilled || segs[b].slot_id != segs[a].slot_id {
					continue
				}
				if segs[a].start < segs[b].end && segs[b].start < segs[a].end {
					panic("ssa: overlapping spill slot segments")
				}
			}
		}
	}
	for v in 0 ..< nv {
		if seg_head[v] >= 0 {
			alloc.locs[v] = segs[seg_head[v]].loc
		}
	}
	alloc.segs = make([]Ra_Seg, len(segs))
	copy(alloc.segs, segs[:])
	alloc.seg_head = make([]int, nv)
	copy(alloc.seg_head, seg_head)

	if verify {
		ra_verify_or_panic(fn, &alloc)
	}
	if env := os.get_env("ODINC_DEBUG_SSA_DUMP", context.temp_allocator); env != "" {
		for s, i in segs {
			fmt.eprintf("seg %d v%d [%d,%d) state=%v reg=%d reg2=%d slot=%d\n", i, s.vreg, s.start, s.end, s.state, s.loc.reg, s.loc.reg2, s.loc.slot)
		}
	}
	if os.get_env("ODINC_DEBUG_SSA_DUMP_SEGS", context.temp_allocator) != "" {
		filter := os.get_env("ODINC_DEBUG_SSA_DUMP_PROC", context.temp_allocator)
		if filter == "" || contains_substring(name, filter) {
			// Per MIR position: the covering segment of every vreg operand
			// (state and location), the join point with the all-spilled dump.
			for &inst, i in fn.insts {
				ops := [4]M_Operand{inst.dst, inst.a, inst.b, inst.c}
				for op, oi in ops {
					if op.kind != .VReg {
						continue
					}
					v := int(op.id)
					pos := 2 * i + (oi == 0 ? 1 : 0)
					sg := ra_seg_seek(segs[:], seg_head[v], pos, oi == 0)
					if sg < 0 {
						fmt.eprintfln("pos %d op%d v%d word%d NO SEGMENT", i, oi, v, op.word)
						continue
					}
					seg := segs[sg]
					fmt.eprintfln("pos %d op%d v%d word%d seg[%d,%d) %v reg=%d reg2=%d slot=%d", i, oi, v, op.word, seg.start, seg.end, seg.state, seg.loc.reg, seg.loc.reg2, seg.loc.slot)
				}
			}
		}
	}
	ra_rewrite(fn, &alloc, verify)
	if verify {
		// Verify the rewrite before the peepholes: the provenance records
		// carry rewritten-MIR indices, and the peepholes (which only remove
		// redundant instructions, never labels or slot stores) would shift
		// them.
		errs := verify_rewritten(fn, &alloc)
		defer verify_errors_destroy(&errs)
		if len(errs) > 0 {
			for e in errs {
				fmt.eprintfln("ssa verifier: %s", e)
			}
			if name != "" {
				m_function_dump(fn, fmt.aprintf("verifier failure after rewrite: %s", name, allocator = context.temp_allocator))
			}
			for s, si in alloc.segs {
				fmt.eprintf("seg %d v%d [%d,%d) state=%v reg=%d reg2=%d slot=%d\n", si, s.vreg, s.start, s.end, s.state, s.loc.reg, s.loc.reg2, s.loc.slot)
			}
			panic("SSA machine verification failed after rewrite")
		}
	}
	// M8.225: order blocks for fallthrough now that every operand is
	// physical, so allocation decisions above are those of the unreordered
	// code, then let the peepholes clean up the newly adjacent branches.
	if os.get_env("ODINC_DEBUG_SSA_LAYOUT", context.temp_allocator) != "none" {
		lr := m_layout_blocks(fn)
		if os.get_env("ODINC_DEBUG_LAYOUT", context.temp_allocator) != "" {
			fmt.eprintfln("layout: %s blocks=%d jumps %d -> %d (added %d)", name, lr.blocks, lr.jumps_before, lr.jumps_after, lr.added)
		}
	}
	ra_peepholes(fn, &alloc, fn.tt)
	return alloc
}

// ra_seg_seek returns the segment of a chain covering position `pos` (or -1).
// With inclusive_end (definition positions, which sit exactly at an interval's
// end) a segment that strictly contains the position wins over one that merely
// ends there: at a split point both exist, and the value defined at `pos`
// belongs to the part that starts there, not to the one that just ended.
@(private)
ra_seg_seek :: proc(segs: []Ra_Seg, head: int, pos: int, inclusive_end := false) -> int {
	touching := -1
	for s := head; s >= 0; s = segs[s].next {
		if segs[s].start > pos {
			break
		}
		if pos < segs[s].end {
			return s
		}
		if inclusive_end && pos == segs[s].end && touching < 0 {
			touching = s
		}
	}
	return touching
}

// ra_split_unsafe reports whether splitting a segment of a value whose
// interval starts at `iv_start` at position `p` would break the back edge
// without a restore plan. A value live at a loop header keeps flowing around
// the loop: after the back edge the next iteration reads positions before
// `p`, which would map to the head's (clobbered) register. Splits at or
// before the header, or after the latch, are safe - the whole loop stays in
// one part. Inside the loop, ra_loop_split_plan may still approve the split
// with a slot->register restore move at the latch (see Ra_Seg.loop_split).
//
// The loop-carried property belongs to the value's interval, not to the
// current segment: an earlier allowed split (at the header) leaves a tail that
// starts at a use inside the loop, and splitting that tail would strand the
// back-edge definition outside every segment.
@(private)
ra_split_unsafe :: proc(iv_start: int, p: int, loops: []Ra_Loop) -> bool {
	for lp in loops {
		if p > lp.header && p <= lp.latch_end && iv_start <= lp.header {
			return true
		}
	}
	return false
}

// ra_label_blocks maps every label immediate to its block index (the same
// correspondence ra_build_liveness uses for successors).
@(private)
ra_label_blocks :: proc(fn: ^M_Function, lv: ^Ra_Liveness) -> map[u32]int {
	m := make(map[u32]int)
	for b in 0 ..< len(lv.blocks) {
		fi := lv.blocks[b].first
		if fi >= 0 && fi < len(fn.insts) && fn.insts[fi].op == .Label {
			m[u32(fn.insts[fi].imm)] = b
		}
	}
	return m
}

// ra_loop_split_plan reports whether cutting the active segment `vi` at `p`
// (inside a loop the value's interval spans, the case ra_split_unsafe
// declines) can be made sound with per-range locations: the head segment
// keeps its register in [iv.start, p), the tail lives in its spill slot in
// [p, end), and ra_rewrite emits a slot->register restore move before every
// unconditional jump from the tail back to a head block, so the next
// iteration reads the header location again. A conditional tail->head edge
// gets the same restore on an edge trampoline instead: ra_rewrite redirects
// the Jcc to a fresh block appended at the end of the function - restore
// moves, then a jump to the original target - so the restore runs only on
// the taken edge and the fallthrough path keeps whatever the freed head
// register holds for its own live-out values (a restore emitted before the
// Jcc would clobber those). The slot is canonical between
// definitions (ra_rewrite's at-def stores), so exits from the head region to
// a post-loop read of the slot stay correct without an edge move; the
// dominance checks in ra_split_victim still gate the tail reads.
//
// Declines (the caller then falls back to spilling or keeping the whole
// segment, exactly as before this plan existed):
//   - the victim is not the value's first segment;
//   - the value is rematerializable but not the head of its interval (see
//     the guard below). A rematerializable head (M8.151) is covered: a
//     Const's tail is the rematerialized segment ra_split_victim already
//     builds for second splits (every tail use is an immediate), an Addr's
//     tail is its plain spill slot (its re-emitted definition needs no
//     per-use register, so no new tail state is required), and in both
//     cases the latch/trampoline restore re-emits the defining instruction
//     into the head register instead of loading the slot. Both templates
//     are operand-free (Mov_Imm carries only `imm`; Alloca/Global_Addr/
//     Proc_Addr carry only `imm` - a frame offset already laid out, or a
//     global/procedure index), and ra_remat_kind guarantees exactly one
//     definition, so re-emission needs no operand to still be live at the
//     latch and no domination of the latch by the definition. A 2-word
//     value (Pair_Int/Pair_Float) is covered: the
//     head keeps both registers, the tail is its 16-byte slot pair
//     (ra_vreg_bytes), the restore boundary
//     moves both words (ra_boundary_moves loops over the boundary's word
//     count, word 1 coming from slot-8), and the allocator reserves both
//     head registers against header-live-in values (one Ra_Reservation
//     per word register, see the split site in ra_allocate_linear).
//     A Vec128 value is covered with the 1-word shape: the head keeps its
//     one XMM register (ra_vreg_words is 1 and reg2 stays the no-partner
//     sentinel, so the split site reserves just that one register), the
//     tail is its 16-byte slot (ra_vreg_bytes, colored in the 16-byte
//     class), and the restore boundary is a single move carrying the
//     value's SIMD type, which the encoder emits as one 16-byte movups
//     (Frame -> XMM restore, XMM -> Frame at-def store alike);
//   - no tail segment would exist (no use at or after `p` and no definition
//     at or after `p`): there is nothing to restore from at the latch;
//   - the value is not live-in to every spanned loop's header (the header
//     reads are then redefined from definitions inside the loop and this
//     plan's restore does not describe them);
//   - a spanned loop's latch block has no edge (jump or conditional jump)
//     to its header;
//   - a conditional jump in the tail region targets a head-region block but
//     its taken-edge trampoline cannot be built safely: the function's last
//     instruction can fall through (the trampoline blocks are appended after
//     it, where fallthrough would enter them), the Jcc sits in a parallel
//     group, or the target block opens with parallel phi copies the restore
//     would have to precede (restoring first could clobber a copy source
//     that lives in the head register; the selector's own phi trampolines
//     target blocks after the split point and take the unconditional
//     restore at their latch jump instead, so this shape only arises in
//     hand-built MIR).
//
// On success `header_blocks` receives the header block of every spanned loop.
@(private)
ra_loop_split_plan :: proc(fn: ^M_Function, lv: ^Ra_Liveness, intervals: []Ra_Interval, segs: []Ra_Seg, seg_head: []int, use_idx: ^Ra_Use_Index, last_def: []int, vi: int, p: int, header_blocks: ^[dynamic]int) -> bool {
	v := segs[vi].vreg
	if v < 0 || v >= len(intervals) || seg_head[v] != vi {
		return false
	}
	iv := &intervals[v]
	if iv.remat != .None {
		// Only the interval head may split rematerialized (M8.151): the
		// head check above pins vi to the first segment, and this pins its
		// start to the interval start, which is exactly the case where
		// ra_split_victim's tail is a slot (Addr) or, with loop_remat, the
		// rematerialized tail (Const) - never a bare rematerialized tail
		// of an already-split Const, whose head register no longer exists
		// to restore into.
		if segs[vi].start != iv.start || iv.remat_inst < 0 {
			return false
		}
	}
	if segs[vi].loc.kind != .GP && segs[vi].loc.kind != .XMM {
		return false
	}
	// A 2-word head must really hold a register pair: without reg2 there is
	// no second word to restore into (and reg2 == 0 is the allocator's
	// no-partner sentinel, never a live pair assignment).
	if ra_vreg_words(fn, v) == 2 && segs[vi].loc.reg2 == 0 {
		return false
	}
	if ra_next_use(use_idx, v, p, segs[vi].end) >= segs[vi].end && last_def[v] < p {
		return false
	}
	clear(header_blocks)
	any_spanned := false
	for lp in lv.loops {
		if iv.start > lp.header || p <= lp.header || p > lp.latch_end {
			continue
		}
		any_spanned = true
		if lp.header_block < 0 || lp.header_block >= len(lv.blocks) {
			return false
		}
		if !ra_bits_has(lv.live_in[lp.header_block * lv.words:][:lv.words], v) {
			return false
		}
		append(header_blocks, lp.header_block)
	}
	if !any_spanned {
		return false
	}
	label_block := ra_label_blocks(fn, lv)
	defer delete(label_block)
	for &inst, i in fn.insts {
		if inst.op != .Jmp && inst.op != .Jcc {
			continue
		}
		t, found := label_block[u32(inst.imm)]
		if !found {
			continue
		}
		tpos := 2 * lv.blocks[t].first
		if inst.op == .Jcc && 2*i >= p && tpos < p {
			// A taken-edge-only restore: ra_rewrite redirects this Jcc to
			// a trampoline block at the end of the function. Decline when
			// that block cannot be placed or reached safely (see the
			// decline list above). A target before the interval start is
			// included: execution reaching the header from there still
			// reads the head segment.
			if inst.par != 0 {
				return false
			}
			if len(fn.insts) == 0 {
				return false
			}
			last_op := fn.insts[len(fn.insts) - 1].op
			if last_op != .Ret && last_op != .Ud2 && last_op != .Jmp {
				return false
			}
			for k in lv.blocks[t].first ..= lv.blocks[t].last {
				if fn.insts[k].par != 0 {
					return false
				}
			}
		}
	}
	for lp in lv.loops {
		spanned := false
		for hb in header_blocks^ {
			if hb == lp.header_block && iv.start <= lp.header && p > lp.header && p <= lp.latch_end {
				spanned = true
				break
			}
		}
		if !spanned {
			continue
		}
		if lp.latch_block < 0 || lp.latch_block >= len(lv.blocks) {
			return false
		}
		has_edge := false
		for i in lv.blocks[lp.latch_block].first ..= lv.blocks[lp.latch_block].last {
			inst := &fn.insts[i]
			if inst.op != .Jmp && inst.op != .Jcc {
				continue
			}
			if t, found := label_block[u32(inst.imm)]; found && t == lp.header_block {
				has_edge = true
				break
			}
		}
		if !has_edge {
			return false
		}
	}
	return true
}

// ra_tail_dominated reports whether the store block dominates every read of
// vreg `v` in [lo, hi).
@(private)
ra_tail_dominated :: proc(use_idx: ^Ra_Use_Index, v, lo, hi: int, lv: ^Ra_Liveness, store_block: int) -> bool {
	for i in use_idx.offset[v] ..< use_idx.offset[v] + use_idx.count[v] {
		q := use_idx.positions[i]
		if q < lo || q >= hi {
			continue
		}
		if !ra_block_dominates(lv, store_block, lv.block_of[q / 2]) {
			return false
		}
	}
	return true
}

// ra_split_victim cuts the active segment `vi` at position `p`: the head keeps
// its register for the positions before `p` and the remainder of the range
// lives in the segment's slot. Constants are rematerialized at every later use
// instead of being stored. With `loop_remat` (a loop-carried split approved
// by ra_loop_split_plan for a rematerializable head, M8.151) the first split
// of a Const takes that same rematerialized tail - the latch restore
// re-emits the Mov_Imm into the head register - while an Addr keeps its
// slot tail and records the defining instruction on it for the same
// re-emitted restore.
//
// The remainder is deliberately not re-queued for a second chance at a
// register: the tail's short segments then need a restore move at the loop
// latch, which measured worse than the folded reloads a plain spill gets
// (pressure_loop 244M vs 210M retired instructions; fib and call_heavy
// unchanged, pressure_straight 182 vs 156). A loop-carried split approved by
// ra_loop_split_plan is the one exception: its tail is the plain spill slot
// (never re-queued) and ra_rewrite restores the head register at the latch.
//
// Returns false (leaving the segment untouched) when the split would separate
// the spill store from a reload: the store at `p` must dominate every read of
// the tail. The first reload must be on one straight-line path (same block),
// and a later read in a block the store does not dominate would see whatever
// the slot held before - a loop header reached without passing the store is
// the usual case. A rematerialized tail reads no store, but the machine
// verifier still names the tail start as the last location boundary before
// every tail use, so an undominated rematerialized tail declines the same
// way (M8.165): the caller spills the whole segment instead.
@(private)
ra_split_victim :: proc(fn: ^M_Function, segs: ^[dynamic]Ra_Seg, seg_last: []int, slot_list: ^[dynamic]Ra_Slot, alloc: ^M_Alloc, use_idx: ^Ra_Use_Index, last_def: []int, intervals: []Ra_Interval, lv: ^Ra_Liveness, vi: int, p: int, loop_remat := false) -> bool {
	v := segs[vi].vreg
	end := segs[vi].end
	iv := &intervals[v]
	// A rematerialized tail reads no store: its uses are immediates, so the
	// same-block first-reload check below does not apply to it (loop_remat
	// is the M8.151 first-split case). Its boundary-dominance check does:
	// the tail start is the last location boundary the verifier sees.
	remat_tail := iv.remat == .Const && (loop_remat || segs[vi].start > iv.start)
	u := ra_next_use(use_idx, v, p, end)
	// The boundary store for this split is emitted before instruction p/2,
	// or right after it when p/2 is a block label (so a jump to the label
	// cannot skip it). Either way it executes in block_of[p/2], and
	// dominance must be checked against that block: checking the previous
	// instruction's block instead proves the store for a block it never
	// runs in (and wrongly declines the split when a loop header's label
	// directly follows the latch, where the previous block is the latch).
	store_block := lv.block_of[p / 2]
	if u < end && !remat_tail && store_block != lv.block_of[u / 2] {
		return false
	}
	if u < end && !remat_tail {
		ra_build_dominators(lv)
		if !ra_tail_dominated(use_idx, v, u, end, lv, store_block) {
			return false
		}
	}
	if u < end && remat_tail {
		// The tail start (`p` for a loop-carried split, the first tail use
		// otherwise) is the last location boundary before every tail use,
		// so its block must dominate them all - an early-exit block laid
		// out after the split point but reached from before it is the
		// usual counterexample (M8.165, OLS add_return_hints). Declining
		// here spills the whole segment, whose at-def store dominates
		// every read.
		ra_build_dominators(lv)
		tail_start := loop_remat ? p : u
		if !ra_tail_dominated(use_idx, v, tail_start, end, lv, lv.block_of[tail_start / 2]) {
			return false
		}
	}
	segs[vi].end = p
	alloc.splits += 1
	if u >= end {
		// No use of the victim remains in [p, end), but a definition in that
		// range still writes the vreg, and the encoder needs a location for
		// every operand: without mem2reg dead definitions survive (phi edge
		// copies, call-argument groups), so dropping the remainder would
		// leave them as bare vregs ("MIR vreg has no slot"). Keep the dead
		// range as a spilled segment instead.
		if last_def[v] >= p {
			ti := len(segs)
			append(segs, Ra_Seg{vreg = v, start = p, end = end, slot_id = -1, next = -1, state = .Spilled, remat_inst = -1})
			segs[seg_last[v]].next = ti
			seg_last[v] = ti
			ra_spill_seg(fn, &segs[ti], slot_list, intervals, lv)
		}
		return true
	}
	if remat_tail {
		// A loop-carried rematerialized tail starts at the split point,
		// not at the next use: the latch restore is keyed on the tail
		// covering the latch jump, which may sit before that use in
		// layout order.
		ti := len(segs)
		append(segs, Ra_Seg{
			vreg = v, start = loop_remat ? p : u, end = end, slot_id = -1, next = -1,
			state = .Remat, remat_imm = iv.remat_imm, remat_inst = iv.remat_inst,
		})
		segs[seg_last[v]].next = ti
		seg_last[v] = ti
		return true
	}
	// The rest of the range simply lives in the slot. An Addr tail of a
	// loop-carried remat split records its defining instruction so the
	// latch restore re-emits it instead of loading the slot (M8.151); the
	// slot store at the definition still feeds the tail-region uses.
	ti := len(segs)
	append(segs, Ra_Seg{vreg = v, start = p, end = end, slot_id = -1, next = -1, state = .Spilled, remat_inst = loop_remat ? iv.remat_inst : -1})
	segs[seg_last[v]].next = ti
	seg_last[v] = ti
	ra_spill_seg(fn, &segs[ti], slot_list, intervals, lv)
	return true
}
// --- Spill-slot coloring ---
//
// Every spilled segment requests a slot, but a slot is storage: two segments
// that can never be live at the same point may share it. Segment spans
// (ra_slot_span) are the value's loop-extended interval widened to whole
// blocks, so disjoint spans mean disjoint liveness. Coloring is the classic
// greedy interval assignment: process requests by span start, keep the colored
// slots of each size class in a heap by span end, and hand the next request the
// earliest-ending expired slot (or a new one when none expired).

@(private)
Ra_Slot_Heap :: struct {
	items: [dynamic]int,
}

@(private)
ra_slot_heap_less :: proc(slots: []Ra_Slot, a, b: int) -> bool {
	if slots[a].end != slots[b].end {
		return slots[a].end < slots[b].end
	}
	return a < b
}

@(private)
ra_slot_heap_push :: proc(h: ^Ra_Slot_Heap, slots: []Ra_Slot, si: int) {
	append(&h.items, si)
	i := len(h.items) - 1
	for i > 0 {
		parent := (i - 1) / 2
		if !ra_slot_heap_less(slots, h.items[i], h.items[parent]) {
			break
		}
		h.items[i], h.items[parent] = h.items[parent], h.items[i]
		i = parent
	}
}

@(private)
ra_slot_heap_pop :: proc(h: ^Ra_Slot_Heap, slots: []Ra_Slot) -> int {
	top := h.items[0]
	last := pop(&h.items)
	if len(h.items) > 0 {
		h.items[0] = last
		i := 0
		for {
			l := 2 * i + 1
			r := l + 1
			small := i
			if l < len(h.items) && ra_slot_heap_less(slots, h.items[l], h.items[small]) {
				small = l
			}
			if r < len(h.items) && ra_slot_heap_less(slots, h.items[r], h.items[small]) {
				small = r
			}
			if small == i {
				break
			}
			h.items[i], h.items[small] = h.items[small], h.items[i]
			i = small
		}
	}
	return top
}

@(private)
Ra_Slot_Key :: struct {
	start: int,
	index: int,
}

// ra_color_slots maps every slot request to a colored slot. Returns the color
// of each request (slot_id space after coloring) and the colored slot list.
@(private)
ra_color_slots :: proc(slot_list: []Ra_Slot) -> (color: []int, colored: [dynamic]Ra_Slot) {
	color = make([]int, len(slot_list))
	if len(slot_list) == 0 {
		return
	}
	keys := make([]Ra_Slot_Key, len(slot_list))
	defer delete(keys)
	for sl, i in slot_list {
		keys[i] = Ra_Slot_Key{start = sl.start, index = i}
	}
	slice.sort_by(keys, proc(a, b: Ra_Slot_Key) -> bool {
		if a.start != b.start {
			return a.start < b.start
		}
		return a.index < b.index
	})
	// One heap per size class: ra_vreg_bytes is 8 or 16.
	heaps := [2]Ra_Slot_Heap{}
	defer {
		delete(heaps[0].items)
		delete(heaps[1].items)
	}
	deferred := make([dynamic]int)
	defer delete(deferred)
	for k in keys {
		sl := slot_list[k.index]
		h := &heaps[sl.size == 16 ? 1 : 0]
		chosen := -1
		for len(h.items) > 0 && colored[h.items[0]].end <= sl.start {
			c := ra_slot_heap_pop(h, colored[:])
			if colored[c].vreg == sl.vreg {
				// The segments of one value keep distinct slots.
				append(&deferred, c)
				continue
			}
			chosen = c
			break
		}
		for c in deferred {
			ra_slot_heap_push(h, colored[:], c)
		}
		clear(&deferred)
		if chosen >= 0 {
			colored[chosen].end = sl.end
			colored[chosen].vreg = sl.vreg
			color[k.index] = chosen
			ra_slot_heap_push(h, colored[:], chosen)
		} else {
			append(&colored, sl)
			color[k.index] = len(colored) - 1
			ra_slot_heap_push(h, colored[:], color[k.index])
		}
	}
	return
}

// --- Alloca object layout ---
//
// An Alloca reserves a frame object for a local. The object is reached through
// the Alloca's dst vreg and every pointer derived from it by copies and field
// Leas: that address class bounds the object's lifetime. When the class never
// escapes (every use is a memory access through it, a copy, or a Lea), the
// object's storage can be shared with another confined object whose span is
// disjoint - the same coloring idea as spill slots, in one pool for allocas.

@(private)
Ra_Alloca_Item :: struct {
	inst:  int, // MIR index of the Alloca instruction
	start: int,
	end:   int,
	size:  int,
	align: int,
	share: bool, // address class provably confined to the span
}

// Ra_Alloca_Heap is a min-heap of color indices ordered by span end (then
// index) over a Ra_Alloca_Item list.
@(private)
Ra_Alloca_Heap :: struct {
	items: [dynamic]int,
}

@(private)
ra_alloca_heap_less :: proc(slots: []Ra_Alloca_Item, a, b: int) -> bool {
	if slots[a].end != slots[b].end {
		return slots[a].end < slots[b].end
	}
	return a < b
}

@(private)
ra_alloca_heap_push :: proc(h: ^Ra_Alloca_Heap, slots: []Ra_Alloca_Item, si: int) {
	append(&h.items, si)
	i := len(h.items) - 1
	for i > 0 {
		parent := (i - 1) / 2
		if !ra_alloca_heap_less(slots, h.items[i], h.items[parent]) {
			break
		}
		h.items[i], h.items[parent] = h.items[parent], h.items[i]
		i = parent
	}
}

@(private)
ra_alloca_heap_pop :: proc(h: ^Ra_Alloca_Heap, slots: []Ra_Alloca_Item) -> int {
	top := h.items[0]
	last := pop(&h.items)
	if len(h.items) > 0 {
		h.items[0] = last
		i := 0
		for {
			l := 2 * i + 1
			r := l + 1
			small := i
			if l < len(h.items) && ra_alloca_heap_less(slots, h.items[l], h.items[small]) {
				small = l
			}
			if r < len(h.items) && ra_alloca_heap_less(slots, h.items[r], h.items[small]) {
				small = r
			}
			if small == i {
				break
			}
			h.items[i], h.items[small] = h.items[small], h.items[i]
			i = small
		}
	}
	return top
}

@(private)
ra_alloca_find :: proc(parent: []int, x: int) -> int {
	root := x
	for parent[root] != root {
		root = parent[root]
	}
	cur := x
	for parent[cur] != root {
		parent[cur], cur = root, parent[cur]
	}
	return root
}

@(private)
ra_alloca_union :: proc(parent: []int, a, b: int) {
	ra, rb := ra_alloca_find(parent, a), ra_alloca_find(parent, b)
	if ra != rb {
		parent[ra] = rb
	}
}

// Ra_Alloca_Plan is the address-class analysis of the Alloca objects of one
// function: one item per static Alloca with its size, alignment, span and
// confinement, plus the instruction -> item map.
@(private)
Ra_Alloca_Plan :: struct {
	items:        [dynamic]Ra_Alloca_Item,
	item_of_inst: []int,
	any:          bool, // the function has at least one Alloca instruction
}

@(private)
ra_alloca_plan_destroy :: proc(plan: ^Ra_Alloca_Plan) {
	delete(plan.items)
	delete(plan.item_of_inst)
	plan^ = Ra_Alloca_Plan{}
}

// ra_alloca_plan builds the plan of `fn`.
@(private)
ra_alloca_plan :: proc(fn: ^M_Function, lv: ^Ra_Liveness) -> Ra_Alloca_Plan {
	plan := Ra_Alloca_Plan{}
	nv := len(fn.vregs)
	for inst in fn.insts {
		if inst.op == .Alloca {
			plan.any = true
			break
		}
	}
	if !plan.any {
		return plan
	}
	parent := make([]int, nv)
	defer delete(parent)
	for i in 0 ..< nv {
		parent[i] = i
	}

	// Follow Mov/Lea edges outward from every Alloca address: a class is the
	// set of pointers derived from one object, never a merge of unrelated
	// pointer values. Edges are a per-vreg linked list over one flat array.
	head := make([]int, nv)
	defer delete(head)
	for &h in head {
		h = -1
	}
	to := make([dynamic]int)
	next := make([dynamic]int)
	defer {
		delete(to)
		delete(next)
	}
	for inst in fn.insts {
		// Mov/Lea copy an address, Elem_Ptr adds an index to it: the result
		// still points inside (or one past) the same object.
		if inst.op != .Mov && inst.op != .Lea && inst.op != .Elem_Ptr {
			continue
		}
		if inst.dst.kind != .VReg || inst.a.kind != .VReg || inst.dst.word != 0 || inst.a.word != 0 {
			continue
		}
		d := int(inst.dst.id)
		a := int(inst.a.id)
		if d >= nv || a >= nv || d == a {
			continue
		}
		append(&to, a)
		append(&next, head[d])
		head[d] = len(to) - 1
		append(&to, d)
		append(&next, head[a])
		head[a] = len(to) - 1
	}
	queue := make([dynamic]int)
	defer delete(queue)
	for inst in fn.insts {
		if inst.op != .Alloca || inst.size < 0 || inst.dst.kind != .VReg {
			continue
		}
		if int(inst.dst.id) < nv {
			append(&queue, int(inst.dst.id))
		}
	}
	for len(queue) > 0 {
		x := pop(&queue)
		for e := head[x]; e >= 0; e = next[e] {
			y := to[e]
			if ra_alloca_find(parent, y) == ra_alloca_find(parent, x) {
				continue
			}
			ra_alloca_union(parent, x, y)
			append(&queue, y)
		}
	}
	marked := make([]bool, nv)
	defer delete(marked)
	for inst in fn.insts {
		if inst.op == .Alloca && inst.size >= 0 && inst.dst.kind == .VReg && int(inst.dst.id) < nv {
			marked[ra_alloca_find(parent, int(inst.dst.id))] = true
		}
	}
	in_class :: proc(parent: []int, marked: []bool, v: int) -> bool {
		return marked[ra_alloca_find(parent, v)]
	}

	// The ABI prologue writes aggregate-parameter objects, the hidden result
	// pointer and the context before the first MIR instruction: their classes
	// are never reused.
	prologue := make([]bool, nv)
	defer delete(prologue)
	for p in fn.param_dsts {
		if p != INVALID_VREG && int(p) < nv {
			prologue[ra_alloca_find(parent, int(p))] = true
		}
	}
	for v in ([2]VReg{fn.hidden_out, fn.context_param}) {
		if v != INVALID_VREG && int(v) < nv {
			prologue[ra_alloca_find(parent, int(v))] = true
		}
	}

	// Escape: every use of a class member must be a memory access through the
	// address, a copy/Lea inside the class, or the Alloca definition itself.
	// Anything else (the address stored as a value, passed to a call, cast,
	// compared, returned, spilled to a frame slot...) makes the class escape.
	// The one exception is a compiler-generated result buffer handed to a
	// callee through RDI (M_Instr.sret, M8.139): selection marks only the
	// callees whose convention ends the buffer's lifetime at the return.
	escaped := make([]bool, nv)
	defer delete(escaped)
	for inst in fn.insts {
		ops := [4]M_Operand{inst.dst, inst.a, inst.b, inst.c}
		for op, oi in ops {
			if op.kind != .VReg || int(op.id) >= nv {
				continue
			}
			v := int(op.id)
			if !in_class(parent, marked, v) {
				continue
			}
			// A class member as the destination is a definition, not a leak:
			// whatever the instruction computes is written into a vreg whose
			// uses are all checked below. (An address moved into a physical
			// register or a frame slot is the source operand of that move,
			// and is caught by the Mov rule.)
			if oi == 0 {
				continue
			}
			safe := false
			#partial switch inst.op {
			case .Mov:
				safe = op.word == 0 &&
					inst.dst.kind == .VReg && inst.a.kind == .VReg &&
					inst.dst.word == 0 && inst.a.word == 0 &&
					ra_alloca_find(parent, int(inst.dst.id)) == ra_alloca_find(parent, int(inst.a.id))
				if inst.sret && oi == 1 && op.word == 0 {
					// A compiler-generated result buffer handed over
					// through RDI (M_Instr.sret): the callee writes the
					// results through it and the storage lifetime ends
					// at the return, so this move does not escape the
					// class. Selection marks only callees whose
					// convention guarantees that (M8.139).
					safe = true
				}
			case .Lea, .Elem_Ptr:
				// The base is read; the result (if any) is in the class.
				safe = oi == 1
			case .Load, .Store, .Rep_Zero:
				safe = oi == 1
			case .Rep_Copy:
				safe = oi == 1 || oi == 2
			case .Cmp, .Test:
				// Reading an address to compare it against another value
				// (nil checks) does not leak it.
				safe = true
			case .Rep_Copy_Dyn:
				safe = oi == 1 || oi == 2
			case .Rep_Zero_Dyn:
				safe = oi == 1
			}
			if !safe {
				escaped[ra_alloca_find(parent, v)] = true
			}
		}
	}

	// Span of each class: every position where a member is defined or used.
	span_start := make([]int, nv)
	span_end := make([]int, nv)
	defer delete(span_start)
	defer delete(span_end)
	for &s in span_start {
		s = max(int)
	}
	for inst, i in fn.insts {
		for op in ([4]M_Operand{inst.dst, inst.a, inst.b, inst.c}) {
			if op.kind != .VReg || int(op.id) >= nv {
				continue
			}
			root := ra_alloca_find(parent, int(op.id))
			if !marked[root] {
				continue
			}
			if i < span_start[root] {
				span_start[root] = i
			}
			if i + 1 > span_end[root] {
				span_end[root] = i + 1
			}
		}
	}
	// A value live across a back edge has no use in the block it is live at
	// (its next use may be after the loop), so use positions alone would let
	// an object with a disjoint-looking span share its slot across the loop.
	// Extend every class to the blocks its members are live in.
	for b in 0 ..< len(lv.blocks) {
		for w in 0 ..< lv.words {
			bits := lv.live_in[b * lv.words + w] | lv.live_out[b * lv.words + w]
			bit := 0
			for bits != 0 {
				if bits & 1 != 0 {
					v := w * 64 + bit
					if v < nv {
						root := ra_alloca_find(parent, v)
						if marked[root] {
							if lv.blocks[b].first < span_start[root] {
								span_start[root] = lv.blocks[b].first
							}
							if lv.blocks[b].last + 1 > span_end[root] {
								span_end[root] = lv.blocks[b].last + 1
							}
						}
					}
				}
				bits >>= 1
				bit += 1
			}
		}
	}

	items := make([dynamic]Ra_Alloca_Item)
	item_of_inst := make([]int, len(fn.insts))
	for &it in item_of_inst {
		it = -1
	}
	for inst, i in fn.insts {
		// Dynamic allocas (size < 0) get no frame slot: they live in the
		// rsp-lowered region below the frame.
		if inst.op != .Alloca || inst.size < 0 {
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
		it := Ra_Alloca_Item{inst = i, start = i, end = i + 1, size = size, align = align}
		if inst.dst.kind == .VReg && int(inst.dst.id) < nv {
			root := ra_alloca_find(parent, int(inst.dst.id))
			it.start = span_start[root]
			it.end = span_end[root]
			it.share = !escaped[root] && !prologue[root]
		}
		item_of_inst[i] = len(items)
		append(&items, it)
	}
	return Ra_Alloca_Plan{items = items, item_of_inst = item_of_inst, any = true}
}

// Ra_Alloca_Placement is the colored placement of a plan's items: the colored
// slot list (one entry per distinct storage block), the color of every item,
// the frame offset of every item, and the area the placement occupies.
@(private)
Ra_Alloca_Placement :: struct {
	colored: [dynamic]Ra_Alloca_Item,
	color:   []int,
	offs:    []i32,
	area:    int,
}

@(private)
ra_alloca_placement_destroy :: proc(pl: ^Ra_Alloca_Placement) {
	delete(pl.colored)
	delete(pl.color)
	delete(pl.offs)
	pl^ = Ra_Alloca_Placement{}
}

// ra_alloca_place colors the plan's items and places them starting at frame
// distance `start`. Objects share one slot when their address classes are
// confined and their spans are disjoint; a shared slot's size and alignment
// are the maxima of its occupants, and every occupant of a slot is addressed
// by the same offset.
@(private)
ra_alloca_place :: proc(fn: ^M_Function, plan: Ra_Alloca_Plan, start: int) -> Ra_Alloca_Placement {
	res := Ra_Alloca_Placement{}
	used := start
	items := plan.items
	item_of_inst := plan.item_of_inst
	// Color: greedy by span start, earliest-ending free slot first. Slots of
	// confined objects are offered for reuse; unconfined objects get their own.
	keys := make([]Ra_Slot_Key, len(items))
	defer delete(keys)
	for it, i in items {
		keys[i] = Ra_Slot_Key{start = it.start, index = i}
	}
	slice.sort_by(keys, proc(a, b: Ra_Slot_Key) -> bool {
		if a.start != b.start {
			return a.start < b.start
		}
		return a.index < b.index
	})
	colored := make([dynamic]Ra_Alloca_Item)
	heap := Ra_Alloca_Heap{} // slot indices of `colored`, ordered by span end
	defer delete(heap.items)
	color := make([]int, len(items))
	free := make([dynamic]int)
	defer delete(free)
	for k in keys {
		it := items[k.index]
		chosen := -1
		if it.share {
			// Every color whose last occupant ended before this item starts is
			// free. Popping all of them (not only the earliest-ending one) lets
			// the choice below minimize the area this item adds: a color that
			// already holds a big enough object absorbs it for free, while the
			// earliest-ending color may be tiny and have to grow.
			for len(heap.items) > 0 && colored[heap.items[0]].end <= it.start {
				append(&free, ra_alloca_heap_pop(&heap, colored[:]))
			}
			best_grow := max(int)
			best_size := max(int)
			for c in free {
				grow := it.size - colored[c].size
				if grow < 0 {
					grow = 0
				}
				if grow < best_grow || (grow == best_grow && colored[c].size < best_size) {
					best_grow = grow
					best_size = colored[c].size
					chosen = c
				}
			}
			for c in free {
				if c != chosen {
					ra_alloca_heap_push(&heap, colored[:], c)
				}
			}
			clear(&free)
		}
		if chosen >= 0 {
			if it.size > colored[chosen].size {
				colored[chosen].size = it.size
			}
			if it.align > colored[chosen].align {
				colored[chosen].align = it.align
			}
			colored[chosen].end = it.end
			color[k.index] = chosen
			ra_alloca_heap_push(&heap, colored[:], chosen)
		} else {
			append(&colored, it)
			color[k.index] = len(colored) - 1
			if it.share {
				ra_alloca_heap_push(&heap, colored[:], color[k.index])
			}
		}
	}
	// Place the most-aligned objects first: each base offset is aligned to the
	// object's own requirement, so satisfying the strictest requirements while
	// `used` is still small wastes less padding on the milder ones.
	order := make([dynamic]int, 0, len(colored))
	defer delete(order)
	{
		placed := make([]bool, len(colored))
		defer delete(placed)
		for len(order) < len(colored) {
			best := 0
			for it, c in colored {
				if !placed[c] && it.align > best {
					best = it.align
				}
			}
			for it, c in colored {
				if !placed[c] && it.align == best {
					placed[c] = true
					append(&order, c)
				}
			}
		}
	}
	for c in order {
		used = align_up_int(used + colored[c].size, colored[c].align)
		colored[c].start = used // reuse the field as the assigned offset
	}
	if os.get_env("ODINC_DEBUG_FRAME", context.temp_allocator) != "" {
		shareable := 0
		for it in items {
			if it.share {
				shareable += 1
			}
		}
		unshared := 0
		for it in items {
			unshared = align_up_int(unshared + it.size, it.align)
		}
		fmt.eprintfln("allocas: items=%d shareable=%d colors=%d area=%d unshared=%d", len(items), shareable, len(colored), used - start, unshared)
		occ := make([][dynamic]int, len(colored))
		defer {
			for o in occ {
				delete(o)
			}
			delete(occ)
		}
		for it, i in items {
			append(&occ[color[i]], i)
		}
		for c in 0 ..< len(colored) {
			if len(occ[c]) < 2 {
				continue
			}
			fmt.eprintf("alloca color %d off=%d size=%d align=%d:", c, colored[c].start, colored[c].size, colored[c].align)
			for i in occ[c] {
				v := int(fn.insts[items[i].inst].dst.id)
				fmt.eprintf(" [inst %d v%d span %d..%d size %d align %d]", items[i].inst, v, items[i].start, items[i].end, items[i].size, items[i].align)
			}
			fmt.eprintln()
		}
		// Large objects are what dominates a frame, and their type tells an
		// aggregate temporary from a genuine local: print them with their
		// type name.
		{
			saved := context.allocator
			context.allocator = context.temp_allocator
			defer context.allocator = saved
			for it, i in items {
				if it.size < 128 {
					continue
				}
				v := int(fn.insts[it.inst].dst.id)
				tname := "?"
				if fn.tt != nil {
					tname = types.display_type_name(fn.tt, fn.insts[it.inst].type)
				}
				fmt.eprintfln("alloca item %d: inst=%d v%d size=%d align=%d span=%d..%d share=%v color=%d type=%s", i, it.inst, v, it.size, it.align, it.start, it.end, it.share, color[i], tname)
			}
		}
	}
	res.colored = colored
	res.color = color
	res.offs = make([]i32, len(items))
	for i in 0 ..< len(items) {
		res.offs[i] = i32(colored[color[i]].start)
	}
	res.area = used - start
	return res
}

// ra_alloca_commit writes a placement's offsets into the function's Alloca
// instructions and the allocator's per-vreg alloca table.
@(private)
ra_alloca_commit :: proc(fn: ^M_Function, alloc: ^M_Alloc, plan: Ra_Alloca_Plan, offs: []i32) {
	if !plan.any {
		return
	}
	if alloc.alloca_off == nil {
		alloc.alloca_off = make([]i32, len(fn.vregs))
	}
	for &inst, i in fn.insts {
		if inst.op != .Alloca || inst.size < 0 {
			continue
		}
		ii := plan.item_of_inst[i]
		if ii < 0 {
			continue
		}
		off := offs[ii]
		inst.imm = i64(off)
		if inst.dst.kind == .VReg && int(inst.dst.id) < len(alloc.alloca_off) {
			alloc.alloca_off[int(inst.dst.id)] = i32(off)
		}
	}
}

// ra_layout_allocas assigns frame offsets to every Alloca object of `fn`,
// starting at distance `used`, and returns the new used distance.
@(private)
ra_layout_allocas :: proc(fn: ^M_Function, alloc: ^M_Alloc, start: int, lv: ^Ra_Liveness) -> int {
	plan := ra_alloca_plan(fn, lv)
	defer ra_alloca_plan_destroy(&plan)
	if !plan.any {
		return start
	}
	place := ra_alloca_place(fn, plan, start)
	defer ra_alloca_placement_destroy(&place)
	ra_alloca_commit(fn, alloc, plan, place.offs)
	return start + place.area
}

// --- Unified frame pool ---
//
// Spill slots and Alloca objects are both storage reserved over a span of MIR
// positions: two requests with disjoint spans may share bytes. The separate
// layouts color each pool alone and then place one pool after the other; a
// single pool lets the smaller kind fill the other kind's gaps. Requests are
// packed by span start with a free list: a finished region returns its bytes
// and the next request takes the smallest free block that fits (splitting it),
// so objects of different sizes and alignments coexist instead of being
// rounded up to one shared maximum.

@(private)
Ra_Frame_Kind :: enum u8 {
	Slot,   // a colored spill slot
	Alloca, // an Alloca object item
}

@(private)
Ra_Frame_Req :: struct {
	start: int, // doubled MIR position range the storage stays reserved over
	end:   int,
	size:  int,
	align: int,
	share: bool, // the region may host another request after `end`
	kind:  Ra_Frame_Kind,
	index: int, // slot index or alloca item index
}

@(private)
Ra_Frame_Key :: struct {
	start: int,
	size:  int,
	index: int,
}

@(private)
Ra_Free_Block :: struct {
	lo, hi: int, // frame distances; the block is free over [lo, hi)
}

@(private)
Ra_Region :: struct {
	lo, hi: int,
	end:   int, // the region is free again from this position
	share: bool,
}

@(private)
ra_region_heap_less :: proc(regs: []Ra_Region, a, b: int) -> bool {
	if regs[a].end != regs[b].end {
		return regs[a].end < regs[b].end
	}
	return a < b
}

@(private)
ra_region_heap_push :: proc(h: ^[dynamic]int, regs: []Ra_Region, ri: int) {
	append(h, ri)
	i := len(h^) - 1
	for i > 0 {
		parent := (i - 1) / 2
		if !ra_region_heap_less(regs, h[i], h[parent]) {
			break
		}
		h[i], h[parent] = h[parent], h[i]
		i = parent
	}
}

@(private)
ra_region_heap_pop :: proc(h: ^[dynamic]int, regs: []Ra_Region) -> int {
	top := h[0]
	last := pop(h)
	if len(h^) > 0 {
		h[0] = last
		i := 0
		for {
			l := 2 * i + 1
			r := l + 1
			small := i
			if l < len(h^) && ra_region_heap_less(regs, h[l], h[small]) {
				small = l
			}
			if r < len(h^) && ra_region_heap_less(regs, h[r], h[small]) {
				small = r
			}
			if small == i {
				break
			}
			h[i], h[small] = h[small], h[i]
			i = small
		}
	}
	return top
}

// ra_free_insert adds a free block to the sorted, coalesced free list.
@(private)
ra_free_insert :: proc(free: ^[dynamic]Ra_Free_Block, blk: Ra_Free_Block) {
	if blk.hi <= blk.lo {
		return
	}
	i := 0
	for i < len(free) && free[i].lo < blk.lo {
		i += 1
	}
	append(free, Ra_Free_Block{})
	copy(free[i + 1:], free[i:])
	free[i] = blk
	if i + 1 < len(free) && free[i].hi == free[i + 1].lo {
		free[i].hi = free[i + 1].hi
		unordered_remove(free, i + 1)
	}
	if i > 0 && free[i - 1].hi == free[i].lo {
		free[i - 1].hi = free[i].hi
		unordered_remove(free, i)
	}
}

@(private)
ra_align_down_int :: proc(v, align: int) -> int {
	if align <= 1 {
		return v
	}
	return v - v % align
}

// ra_frame_pack packs `reqs` into distances [base, base + area). offs[i] is the
// distance of request i's base address (the object occupies [off-size, off)).
// A request whose span ends returns its bytes to the free list unless it was
// unshareable (an escaped address may outlive every local use).
@(private)
ra_frame_pack :: proc(reqs: []Ra_Frame_Req, base: int) -> (offs: []int, area: int) {
	offs = make([]int, len(reqs))
	if len(reqs) == 0 {
		return
	}
	keys := make([]Ra_Frame_Key, len(reqs))
	defer delete(keys)
	for r, i in reqs {
		keys[i] = Ra_Frame_Key{start = r.start, size = r.size, index = i}
	}
	slice.sort_by(keys, proc(a, b: Ra_Frame_Key) -> bool {
		if a.start != b.start {
			return a.start < b.start
		}
		if a.size != b.size {
			return a.size > b.size
		}
		return a.index < b.index
	})
	top := base
	free := make([dynamic]Ra_Free_Block)
	defer delete(free)
	regions := make([dynamic]Ra_Region)
	defer delete(regions)
	heap := make([dynamic]int)
	defer delete(heap)
	for k in keys {
		r := reqs[k.index]
		// Expire every region that is dead before this request starts.
		for len(heap) > 0 && regions[heap[0]].end <= r.start {
			ri := ra_region_heap_pop(&heap, regions[:])
			if regions[ri].share {
				ra_free_insert(&free, Ra_Free_Block{lo = regions[ri].lo, hi = regions[ri].hi})
			}
		}
		// Best fit: the smallest free block that can hold the request.
		chosen := -1
		best_waste := max(int)
		for fb, bi in free {
			hi := ra_align_down_int(fb.hi, r.align)
			if hi-r.size < fb.lo {
				continue
			}
			if waste := (fb.hi - fb.lo) - r.size; waste < best_waste {
				best_waste = waste
				chosen = bi
			}
		}
		hi := 0
		if chosen >= 0 {
			fb := free[chosen]
			hi = ra_align_down_int(fb.hi, r.align)
			lo := hi - r.size
			if lo == fb.lo {
				if hi == fb.hi {
					unordered_remove(&free, chosen)
				} else {
					free[chosen].lo = hi
				}
			} else if hi == fb.hi {
				free[chosen].hi = lo
			} else {
				free[chosen].hi = lo
				append(&free, Ra_Free_Block{})
				copy(free[chosen + 2:], free[chosen + 1:])
				free[chosen + 1] = Ra_Free_Block{lo = hi, hi = fb.hi}
			}
			append(&regions, Ra_Region{lo = lo, hi = hi, end = r.end, share = r.share})
		} else {
			hi = align_up_int(top+r.size, r.align)
			lo := hi - r.size
			if lo > top {
				ra_free_insert(&free, Ra_Free_Block{lo = top, hi = lo})
			}
			top = hi
			append(&regions, Ra_Region{lo = lo, hi = hi, end = r.end, share = r.share})
		}
		offs[k.index] = hi
		ra_region_heap_push(&heap, regions[:], len(regions) - 1)
	}
	area = top - base
	return
}

// ra_frame_pack_verify checks the packing invariant (debug only): bytes are
// only handed to a later request when the earlier occupant was shareable and
// its span had ended, so two requests with overlapping spans never overlap in
// memory and an unshareable region is never reused.
@(private)
ra_frame_pack_verify :: proc(reqs: []Ra_Frame_Req, offs: []int) {
	for a in 0 ..< len(reqs) {
		for b in a + 1 ..< len(reqs) {
			ea, eb := a, b
			if reqs[eb].start < reqs[ea].start {
				ea, eb = eb, ea
			}
			lo_a, hi_a := offs[ea] - reqs[ea].size, offs[ea]
			lo_b, hi_b := offs[eb] - reqs[eb].size, offs[eb]
			if !(lo_a < hi_b && lo_b < hi_a) {
				continue
			}
			if !reqs[ea].share || reqs[eb].start < reqs[ea].end {
				panic("ssa: frame regions overlap in time")
			}
		}
	}
}

// ra_layout_frame assigns frame offsets: callee-saved save area, spill slots,
// alloca objects, then the outgoing call area at the bottom. All distances are
// below rbp. An over-aligned frame (some alloca needs more than 16-byte
// alignment) starts with the saved-rbp slot: the prologue rounds rbp down and
// every slot below it is aligned to its own requirement.
@(private)
ra_layout_frame :: proc(fn: ^M_Function, alloc: ^M_Alloc, slot_list: []Ra_Slot, slot_offs: []i32, outgoing: int, lv: ^Ra_Liveness, verify := false) {
	used := ra_layout_frame_align(fn, alloc)
	for i in 0 ..< alloc.saved_count {
		used = align_up_int(used + 8, 8)
		alloc.saved_disp[i] = i32(used)
	}
	// Fixed parallel-move cycle temp at the top of the frame area. A Vec128
	// value is saved there as a whole 16-byte XMM word, so the temp is 16
	// bytes whenever the function has one (8 bytes otherwise).
	scratch_size := 8
	for v in fn.vregs {
		if v.class == .Vec128 {
			scratch_size = 16
			break
		}
	}
	used = align_up_int(used + scratch_size, 8)
	alloc.scratch_off = i32(used)
	pool_start := used

	// Baseline: the separate pools - spill slots first, then alloca objects.
	base_slot_offs := make([]i32, len(slot_list))
	defer delete(base_slot_offs)
	for sl, si in slot_list {
		used = align_up_int(used + sl.size, 8)
		base_slot_offs[si] = i32(used)
	}
	slots_area := used - pool_start
	plan := ra_alloca_plan(fn, lv)
	defer ra_alloca_plan_destroy(&plan)
	place := ra_alloca_place(fn, plan, used)
	defer ra_alloca_placement_destroy(&place)
	base_area := slots_area + place.area

	// Alternative: one pool for both kinds, so the smaller kind fills the
	// other's gaps. Keep whichever layout is smaller for this function.
	reqs := make([dynamic]Ra_Frame_Req, 0, len(slot_list) + len(plan.items))
	defer delete(reqs)
	for sl, si in slot_list {
		append(&reqs, Ra_Frame_Req{start = sl.start, end = sl.end, size = sl.size, align = 8, share = true, kind = .Slot, index = si})
	}
	for it, i in plan.items {
		// Alloca spans are instruction indices; slot spans are doubled.
		append(&reqs, Ra_Frame_Req{start = 2 * it.start, end = 2 * it.end, size = it.size, align = it.align, share = it.share, kind = .Alloca, index = i})
	}
	pool_offs, pool_area := ra_frame_pack(reqs[:], pool_start)
	defer delete(pool_offs)
	alloc.frame_pool = pool_area
	alloc.frame_base = base_area
	if verify {
		ra_frame_pack_verify(reqs[:], pool_offs)
	}
	if pool_area < base_area {
		alloc.frame_unified = true
		alloc.frame_allocas = pool_area
		for r, i in reqs {
			if r.kind == .Slot {
				slot_offs[r.index] = i32(pool_offs[i])
			}
		}
		alloca_offs := make([]i32, len(plan.items))
		defer delete(alloca_offs)
		for r, i in reqs {
			if r.kind == .Alloca {
				alloca_offs[r.index] = i32(pool_offs[i])
			}
		}
		ra_alloca_commit(fn, alloc, plan, alloca_offs)
		used = pool_start + pool_area
	} else {
		copy(slot_offs, base_slot_offs)
		ra_alloca_commit(fn, alloc, plan, place.offs)
		alloc.frame_slots = slots_area
		alloc.frame_allocas = place.area
		used = pool_start + base_area
	}
	alloc.frame_size = align_up_int(used + outgoing, 16)
}

// --- Parallel moves ---

M_Move :: struct {
	dst:     M_Operand,
	src:     M_Operand,
	type_id: types.ID,
	// The MIR op this move came from. A parallel group is normally plain
	// Moves, but a member can be a merging move (High_Out) whose encoding
	// differs from a plain move; the op travels with the move through the
	// parallel resolution so the rewrite emits it back unchanged.
	op:      M_Op,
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
	case .Frame_Addr:
		return a.disp == b.disp
	case .VReg, .GP, .XMM:
		return a.id == b.id && a.word == b.word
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

// ra_scratch_usable reports whether `cand` can hold a saved destination
// without disturbing any move: it must not equal any destination (including
// ones already emitted, whose final value must survive) nor any source the
// remaining moves still read.
@(private)
ra_scratch_usable :: proc(cand: M_Operand, work: []M_Move, done: []bool) -> bool {
	for j in 0 ..< len(work) {
		if ra_operand_eq(work[j].dst, cand) {
			return false
		}
		if !done[j] && ra_operand_eq(work[j].src, cand) {
			return false
		}
	}
	return true
}

// resolve_moves orders a parallel copy: every source is read before any
// destination is written, cycles are broken with a scratch location, and
// self-moves are dropped. `scratch_override` (a dedicated frame temp in the
// linear allocator) is preferred for cycle breaking; when it is empty the
// historical GP/XMM scratch registers are used. Returns the ordered move list.
resolve_moves :: proc(moves: []M_Move, scratch_override: M_Operand = {}) -> [dynamic]M_Move {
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
		// Cycle: save one destination to a scratch register, then redirect
		// every remaining reader of that destination to the scratch. The
		// scratch must differ from the saved destination and appear in no
		// remaining operand; otherwise the save makes no progress and the
		// loop never terminates.
		save := -1
		scratch := M_Operand{}
		if scratch_override.kind != .None {
			for cand in 0 ..< len(work) {
				if done[cand] {
					continue
				}
				if ra_scratch_usable(scratch_override, work, done) {
					save = cand
					scratch = scratch_override
					break
				}
			}
		}
		if save < 0 {
			for cand in 0 ..< len(work) {
				if done[cand] {
					continue
				}
				sc := ra_scratch_for(work[cand].dst)
				if ra_scratch_usable(sc, work, done) {
					save = cand
					scratch = sc
					break
				}
			}
		}
		if save < 0 {
			// Every candidate's default scratch is in use: scan for any
			// register (same bank as the first remaining destination) that
			// no remaining move reads or writes.
			for cand in 0 ..< len(work) {
				if done[cand] {
					continue
				}
				save = cand
				break
			}
			if work[save].dst.kind == .XMM {
				for x in XMM_ALLOCATABLE {
					cand := m_xmm(x)
					if ra_scratch_usable(cand, work, done) {
						scratch = cand
						break
					}
				}
			} else {
				for r in GP_ALLOCATABLE {
					cand := m_gp(r)
					if ra_scratch_usable(cand, work, done) {
						scratch = cand
						break
					}
				}
			}
		}
		if save < 0 || scratch.kind == .None {
			panic("resolve_moves: parallel copy cycle cannot be broken")
		}
		// The saved register holds the value its readers expect, not the value
		// the move writing it will produce: take the type from a remaining
		// move reading the destination. Using the writer's type normalized a
		// context pointer as a 32-bit integer and truncated it (M8.52).
		save_type := work[save].type_id
		for i in 0 ..< len(work) {
			if done[i] || i == save {
				continue
			}
			if ra_operand_eq(work[i].src, work[save].dst) {
				save_type = work[i].type_id
				break
			}
		}
		append(&out, M_Move{dst = scratch, src = work[save].dst, type_id = save_type, op = .Mov})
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
// --- Rewrite ---

// Ra_Boundary is one location change of a vreg between consecutive segments:
// a store, a reload, a register move, or a re-emitted definition (remat).
@(private)
Ra_Boundary :: struct {
	inst:       int, // emit before this MIR instruction
	vreg:       int,
	from:       M_Loc,
	to:         M_Loc,
	words:      u8,
	type_id:    types.ID,
	remat_inst: int, // >= 0: re-emit this MIR instruction with dst = to
	// at_def boundaries are spill stores written right after a definition:
	// they belong to the defining block, so when the following instruction
	// is a label they are emitted BEFORE it (still in the defining block),
	// while segment-change boundaries at a label are emitted after it.
	at_def:     bool,
	// Provenance (only filled when the rewrite records it for the verifier):
	// the spilled segment the store fills, the definition it follows, and the
	// block it is meant to execute in.
	seg:        int,
	def_inst:   int,
	block:      int,
}

// Ra_Jcc_Tramp is one taken-edge-only restore block for a conditional
// tail->head edge of a loop-carried split: the Jcc at `jcc` is redirected to
// `label`, a block ra_rewrite appends at the end of the function holding the
// slot->register restores in `bounds` followed by a jump to `target` (the
// Jcc's original label). The fallthrough edge never enters it.
@(private)
Ra_Jcc_Tramp :: struct {
	jcc:    int,
	label:  u32,
	target: i64,
	bounds: [dynamic]Ra_Boundary,
}

@(private)
ra_boundary_cmp :: proc(a, b: Ra_Boundary) -> bool {
	if a.inst != b.inst {
		return a.inst < b.inst
	}
	// At one instruction, definition stores come before segment changes so
	// the label emission can consume them as one prefix.
	if a.at_def != b.at_def {
		return a.at_def
	}
	return a.vreg < b.vreg
}

// ra_map_operand resolves one vreg operand at doubled position `pos` to its
// segment's location (or to an immediate for a rematerialized constant).
@(private)
ra_map_operand :: proc(alloc: ^M_Alloc, op: M_Operand, pos: int, is_def := false) -> M_Operand {
	if op.kind != .VReg {
		return op
	}
	s := ra_seg_seek(alloc.segs, alloc.seg_head[int(op.id)], pos, is_def)
	if s < 0 {
		return op
	}
	seg := &alloc.segs[s]
	if seg.state == .Remat {
		return M_Operand{kind = .Imm, imm = seg.remat_imm}
	}
	w := int(op.word)
	switch seg.loc.kind {
	case .GP:
		return m_gp(Reg(w == 0 ? seg.loc.reg : seg.loc.reg2))
	case .XMM:
		return m_xmm(Xmm(w == 0 ? seg.loc.reg : seg.loc.reg2))
	case .Slot:
		return m_frame(int(seg.loc.slot) - 8 * w)
	case .None:
	}
	return op
}

// ra_boundary_word returns the word-`w` locations of one boundary's move.
@(private)
ra_boundary_word :: proc(b: Ra_Boundary, w: int) -> (fw, tw: M_Loc) {
	fw = b.from
	tw = b.to
	if b.words <= 1 {
		return
	}
	#partial switch b.from.kind {
	case .GP: fw = M_Loc{kind = .GP, reg = w == 0 ? b.from.reg : b.from.reg2}
	case .XMM: fw = M_Loc{kind = .XMM, reg = w == 0 ? b.from.reg : b.from.reg2}
	case .Slot: fw = M_Loc{kind = .Slot, slot = b.from.slot - i32(8 * w)}
	case .None:
	}
	#partial switch b.to.kind {
	case .GP: tw = M_Loc{kind = .GP, reg = w == 0 ? b.to.reg : b.to.reg2}
	case .XMM: tw = M_Loc{kind = .XMM, reg = w == 0 ? b.to.reg : b.to.reg2}
	case .Slot: tw = M_Loc{kind = .Slot, slot = b.to.slot - i32(8 * w)}
	case .None:
	}
	return
}

// ra_boundary_moves appends the moves of one boundary to `moves`. A
// rematerialization has no source operand (src.kind == .None): after the
// parallel resolution it is emitted as the definition itself.
@(private)
ra_boundary_moves :: proc(fn: ^M_Function, moves: ^[dynamic]M_Move, b: Ra_Boundary) {
	for w in 0 ..< int(b.words) {
		fw, tw := ra_boundary_word(b, w)
		dst := loc_operand(tw)
		src := loc_operand(fw)
		remat := b.remat_inst >= 0 && w == 0
		if remat {
			src = M_Operand{kind = .None}
		} else if ra_operand_eq(dst, src) {
			continue
		}
		append(moves, M_Move{dst = dst, src = src, type_id = b.type_id, op = .Mov})
	}
}

// ra_find_move finds the resolved move with the given dst (or src) operand.
@(private)
ra_find_move :: proc(resolved: []M_Move, op: M_Operand, by_dst: bool) -> int {
	for mv, i in resolved {
		if by_dst {
			if ra_operand_eq(mv.dst, op) {
				return i
			}
		} else if ra_operand_eq(mv.src, op) {
			return i
		}
	}
	return -1
}

// ra_emit_boundaries emits every boundary that starts at instruction `i` as
// one parallel copy: a tail's reload must not clobber a register another tail
// still has to read. Rematerializations run after the moves that read their
// destination.
//
// When prov is non-nil (debug builds with ODINC_DEBUG_SSA_VERIFY) it also records
// the provenance of every slot store and slot reload it emits, so the
// post-rewrite verifier can check which value each slot word received.
@(private)
ra_emit_boundaries :: proc(fn: ^M_Function, alloc: ^M_Alloc, out: ^[dynamic]M_Instr, boundaries: []Ra_Boundary, bi: ^int, i: int, before_label := false, prov_stores: ^[dynamic]Ra_Store_Prov = nil, prov_reads: ^[dynamic]Ra_Read_Prov = nil) {
	moves := make([dynamic]M_Move, 0, 4)
	defer delete(moves)
	Remat :: struct {
		inst: int,
		reg:  u8,
		kind: M_Loc_Kind,
	}
	// Unbounded: a latch may restore several rematerialized loop splits at
	// one jump (M8.151), and dropping one would leave a header register
	// unrestored.
	remats := make([dynamic]Remat, 0, 4)
	defer delete(remats)
	first_b := bi^
	for bi^ < len(boundaries) {
		b := boundaries[bi^]
		if b.inst > i {
			break
		}
		// With before_label, stop at the segment-change boundaries of
		// instruction i: they belong after the label, while definition
		// stores (at_def) at i still belong to the preceding block.
		if before_label && b.inst == i && !b.at_def {
			break
		}
		before := len(moves)
		ra_boundary_moves(fn, &moves, b)
		if b.remat_inst >= 0 && len(moves) > before {
			append(&remats, Remat{inst = b.remat_inst, reg = u8(b.to.reg), kind = b.to.kind})
		}
		bi^ += 1
	}
	resolved := resolve_moves(moves[:], m_frame(int(alloc.scratch_off)))
	batch_start := len(out^)
	out_idx := make([]int, len(resolved), context.temp_allocator)
	k := 0
	for mv, ri in resolved {
		if mv.src.kind == .None {
			out_idx[ri] = -1
			continue
		}
		out_idx[ri] = batch_start + k
		k += 1
		append(out, M_Instr{op = mv.op, type = mv.type_id, dst = mv.dst, a = mv.src})
	}
	if prov_stores != nil || prov_reads != nil {
		for b in boundaries[first_b:bi^] {
			for w in 0 ..< int(b.words) {
				fw, tw := ra_boundary_word(b, w)
				// Only moves that were really emitted are recorded: a
				// boundary whose two locations coincide emits nothing.
				if prov_stores != nil && tw.kind == .Slot && fw.kind != .None {
					if ri := ra_find_move(resolved[:], loc_operand(tw), true); ri >= 0 && out_idx[ri] >= 0 {
						append(prov_stores, Ra_Store_Prov{
							inst = out_idx[ri], vreg = b.vreg, seg = b.seg, word = w,
							from = fw, to = tw, at_def = b.at_def,
							def_inst = b.def_inst, at = b.inst, block = b.block,
						})
					}
				}
				if prov_reads != nil && fw.kind == .Slot {
					if ri := ra_find_move(resolved[:], loc_operand(fw), false); ri >= 0 && out_idx[ri] >= 0 {
						append(prov_reads, Ra_Read_Prov{
							inst = out_idx[ri], vreg = b.vreg, seg = ra_slot_owner_seg(alloc, b.vreg, fw.slot + i32(8 * w)),
							word = w, slot = fw.slot,
						})
					}
				}
			}
		}
	}
	delete(resolved)
	for r in remats {
		tmpl := fn.insts[r.inst]
		// The template's bank follows the destination location: a Const
		// head may be an XMM register (a float constant's Mov_Imm), an
		// Addr head is always GP.
		tmpl.dst = r.kind == .XMM ? m_xmm(Xmm(r.reg)) : m_gp(Reg(r.reg))
		tmpl.a = M_Operand{}
		tmpl.b = M_Operand{}
		tmpl.c = M_Operand{}
		tmpl.par = 0
		append(out, tmpl)
	}
}

// ra_region_of is the label-relative block identity of an instruction index:
// the number of Label instructions before it. The rewrite keeps every label in
// order, so a region computed on the original MIR and one computed on the
// rewritten MIR name the same block even when boundary moves are inserted in
// front of a label (which shifts the liveness block numbering).
@(private)
ra_region_of :: proc(insts: []M_Instr, idx: int) -> int {
	if idx < 0 {
		return 0
	}
	n := 0
	for i in 0 ..< min(idx, len(insts)) {
		if insts[i].op == .Label {
			n += 1
		}
	}
	return n
}

// ra_slot_owner_seg returns the segment of `v` whose word 0 slot is `slot`, or
// -1.
@(private)
ra_slot_owner_seg :: proc(alloc: ^M_Alloc, v: int, slot: i32) -> int {
	for s := alloc.seg_head[v]; s >= 0; s = alloc.segs[s].next {
		if alloc.segs[s].loc.kind == .Slot && alloc.segs[s].loc.slot == slot {
			return s
		}
	}
	return -1
}

// ra_rewrite maps every vreg operand to the location of its segment at that
// position, inserts the moves between segments, and expands parallel-move
// groups into ordered sequential moves.
//
// With record_prov (the ODINC_DEBUG_SSA_VERIFY path) it also records the provenance
// of every spill-slot store and read into alloc.prov for the post-rewrite
// verifier: which value each slot word received, from which register, and in
// which block the allocator meant to execute the store. Recording is
// debug-only; the rewrite itself does the same work either way.
@(private)
ra_rewrite :: proc(fn: ^M_Function, alloc: ^M_Alloc, record_prov := false) {
	boundaries := make([dynamic]Ra_Boundary)
	defer delete(boundaries)
	prov_defs := make([dynamic]Ra_Def_Prov)
	prov_stores := make([dynamic]Ra_Store_Prov)
	prov_reads := make([dynamic]Ra_Read_Prov)
	if record_prov {
		// The independent definition oracle: a plain per-instruction scan of
		// dst operands, deliberately not the unit/group walk the store
		// placement uses.
		group_start := 0
		for &pinst, pi in fn.insts {
			if pinst.par != 0 && (pi == 0 || fn.insts[pi - 1].par != pinst.par) {
				group_start = pi
			}
			if pinst.dst.kind != .VReg {
				continue
			}
			pos := pinst.par != 0 ? 2 * group_start : 2 * pi + 1
			append(&prov_defs, Ra_Def_Prov{vreg = int(pinst.dst.id), inst = pi, pos = pos})
		}
		for p in fn.params {
			append(&prov_defs, Ra_Def_Prov{vreg = int(p), inst = -1, pos = 1})
		}
		if fn.hidden_out != INVALID_VREG {
			append(&prov_defs, Ra_Def_Prov{vreg = int(fn.hidden_out), inst = -1, pos = 1})
		}
	}
	// A spilled value's slot is written right after the value is defined, not
	// where its register segment ends. The split point is only proven to
	// dominate the later reads, but the register it reads there can already be
	// reused: a block later in the linear order that jumps back over the split
	// (a loop body) may have clobbered it, so the store would save the wrong
	// value, and paths that jump straight into the tail would skip it
	// entirely. The defining instruction dominates every use, so the slot is
	// written there and the reg->slot boundary moves are dropped.
	nv := len(alloc.seg_head)
	has_spill := make([]bool, nv)
	defer delete(has_spill)
	slot_stored := make([]bool, nv)
	defer delete(slot_stored)
	for v in 0 ..< nv {
		s := alloc.seg_head[v]
		for s >= 0 {
			if alloc.segs[s].state == .Spilled {
				has_spill[v] = true
				break
			}
			s = alloc.segs[s].next
		}
	}
	// store_at_def appends the slot store for one definition and reports
	// whether a real store was emitted. A definition whose segment has no
	// location (a rematerialized constant) has nothing to store from: the
	// resulting move would have a .None source and be dropped at emission,
	// so it must not mark the slot stored.
	store_at_def :: proc(fn: ^M_Function, alloc: ^M_Alloc, boundaries: ^[dynamic]Ra_Boundary, v, pos, after, def_inst: int) -> bool {
		si := ra_seg_seek(alloc.segs, alloc.seg_head[v], pos, true)
		if si < 0 {
			return false
		}
		from := alloc.segs[si].loc
		if from.kind == .None {
			return false
		}
		block := ra_region_of(fn.insts[:], def_inst)
		stored := false
		s := alloc.seg_head[v]
		for s >= 0 {
			if alloc.segs[s].state == .Spilled {
				append(boundaries, Ra_Boundary{
					inst = after, vreg = v, from = from, to = alloc.segs[s].loc,
					words = ra_vreg_words(fn, v), type_id = fn.vregs[v].type, remat_inst = -1,
					at_def = true, seg = s, def_inst = def_inst, block = block,
				})
				stored = true
			}
			s = alloc.segs[s].next
		}
		return stored
	}
	for p in fn.params {
		v := int(p)
		if v < nv && has_spill[v] && ra_seg_seek(alloc.segs, alloc.seg_head[v], 1, true) >= 0 {
			if store_at_def(fn, alloc, &boundaries, v, 1, 0, -1) {
				slot_stored[v] = true
			}
		}
	}
	if h := int(fn.hidden_out); h >= 0 && h < nv && has_spill[h] && ra_seg_seek(alloc.segs, alloc.seg_head[h], 1, true) >= 0 {
		if store_at_def(fn, alloc, &boundaries, h, 1, 0, -1) {
			slot_stored[h] = true
		}
	}
	{
		i := 0
		for i < len(fn.insts) {
			inst := &fn.insts[i]
			j := i + 1
			is_group := inst.par != 0
			if is_group {
				j = i
				for j < len(fn.insts) && fn.insts[j].par == inst.par {
					j += 1
				}
			}
			// Every member of a parallel group defines its destination:
			// phi edge copies land here as second and later moves, and a
			// spilled phi destination whose slot is only written for the
			// group's first move reads a stale slot on the other edges.
			if j < len(fn.insts) {
				for k in i ..< j {
					if fn.insts[k].dst.kind != .VReg {
						continue
					}
					v := int(fn.insts[k].dst.id)
					pos := is_group ? 2 * i : 2 * i + 1
					if v < nv && has_spill[v] && ra_seg_seek(alloc.segs, alloc.seg_head[v], pos, true) >= 0 {
						if store_at_def(fn, alloc, &boundaries, v, pos, j, k) {
							slot_stored[v] = true
						}
					}
				}
			}
			i = j
		}
	}
	for v in 0 ..< len(alloc.seg_head) {
		s := alloc.seg_head[v]
		for s >= 0 && alloc.segs[s].next >= 0 {
			n := alloc.segs[s].next
			a := alloc.segs[s]
			b := alloc.segs[n]
			if b.state != .Remat && !ra_loc_eq(a.loc, b.loc) {
				if a.loc.kind != .Slot && b.loc.kind == .Slot && slot_stored[v] {
					// The slot was written at the definition; this store would
					// read a register that may already be reused.
					s = n
					continue
				}
				bd := Ra_Boundary{
					inst = b.start / 2, vreg = v, from = a.loc, to = b.loc,
					words = ra_vreg_words(fn, v), type_id = fn.vregs[v].type, remat_inst = -1,
					seg = n,
				}
				if record_prov {
					// The region the boundary is meant to execute in: the
					// block of the split instruction, or the block the label
					// starts when the split point is a label (segment-change
					// boundaries are emitted after it).
					bd.block = ra_region_of(fn.insts[:], b.start / 2)
					if b.start / 2 < len(fn.insts) && fn.insts[b.start / 2].op == .Label {
						bd.block += 1
					}
				}
				if b.remat_inst >= 0 && b.state == .Active {
					bd.remat_inst = b.remat_inst
				}
				append(&boundaries, bd)
			}
			s = n
		}
	}
	// Loop-carried splits (segs marked loop_split by ra_loop_split_plan): the
	// tail segment lives in the slot from the split point on, but the next
	// iteration reads the head segment's register at the loop header. Emit a
	// slot->register restore before every unconditional jump from the tail
	// segment to a head-segment block (the latch), executed after the phi
	// copies in that block. A rematerializable split (M8.151) instead
	// re-emits its defining instruction into the head register at the same
	// points: the boundary carries remat_inst (a Const tail has no slot at
	// all; an Addr tail's slot still feeds its body uses but the restore
	// ignores it). A conditional jump from the tail to a
	// head-region block (target before the split point) instead redirects
	// to a trampoline appended at the end of the rewritten function: the
	// restore runs there, only on the taken edge, and the fallthrough path
	// is untouched - emitting it before the Jcc would clobber whatever
	// live-out value the freed head register holds for the exit. The
	// trampoline moves are emitted after the main rewrite loop below (the
	// plan declines the split unless the original last instruction cannot
	// fall through into them). For a 2-word value the boundary carries
	// words=2, so both head registers are restored from the tail's slot
	// pair (word 1 from slot-8) in the same parallel batch.
	// Exits need no move: the at-def stores above keep the slot canonical at
	// every definition, so a post-loop read of the slot sees the current
	// value on every path.
	tramps := make([dynamic]Ra_Jcc_Tramp)
	defer {
		for &tr in tramps {
			delete(tr.bounds)
		}
		delete(tramps)
	}
	{
		has_loop_split := false
		for v in 0 ..< len(alloc.seg_head) {
			if h := alloc.seg_head[v]; h >= 0 && alloc.segs[h].loop_split {
				has_loop_split = true
				break
			}
		}
		if has_loop_split {
			lv2 := ra_build_liveness(fn)
			defer ra_liveness_destroy(&lv2)
			label_block := ra_label_blocks(fn, &lv2)
			defer delete(label_block)
			for v in 0 ..< len(alloc.seg_head) {
				h := alloc.seg_head[v]
				if h < 0 || !alloc.segs[h].loop_split {
					continue
				}
				t := alloc.segs[h].next
				// A rematerialized Const tail (M8.151) is a .Remat segment
				// with no slot; every other loop-split tail is the slot
				// segment. Its remat_inst (only an Addr loop tail sets it)
				// selects the re-emitted restore below.
				if t < 0 || (alloc.segs[t].state != .Spilled && alloc.segs[t].state != .Remat) {
					continue
				}
				if alloc.segs[t].state == .Spilled && alloc.segs[t].loc.kind != .Slot {
					continue
				}
				for &inst, i in fn.insts {
					if inst.op != .Jmp && inst.op != .Jcc {
						continue
					}
					tb, found := label_block[u32(inst.imm)]
					if !found {
						continue
					}
					if ra_seg_seek(alloc.segs, h, 2 * i) != t {
						continue
					}
					bd := Ra_Boundary{
						inst = i, vreg = v, from = alloc.segs[t].loc, to = alloc.segs[h].loc,
						words = ra_vreg_words(fn, v), type_id = fn.vregs[v].type, remat_inst = alloc.segs[t].remat_inst,
						seg = t,
					}
					if record_prov {
						bd.block = ra_region_of(fn.insts[:], i)
					}
					if inst.op == .Jmp {
						if ra_seg_seek(alloc.segs, h, 2 * lv2.blocks[tb].first) != h {
							continue
						}
						append(&boundaries, bd)
					} else {
						// Conditional edge into the head region: restore on
						// the taken edge only, via a trampoline (see above).
						// One trampoline per Jcc collects every split value
						// whose tail covers it.
						if 2 * lv2.blocks[tb].first >= alloc.segs[h].end {
							continue
						}
						ti := -1
						for &tr, tri in tramps {
							if tr.jcc == i {
								ti = tri
								break
							}
						}
						if ti < 0 {
							append(&tramps, Ra_Jcc_Tramp{jcc = i, label = m_new_label(fn), target = inst.imm})
							ti = len(tramps) - 1
						}
						append(&tramps[ti].bounds, bd)
					}
				}
			}
		}
	}
	slice.sort_by(boundaries[:], ra_boundary_cmp)

	out := make([dynamic]M_Instr, 0, len(fn.insts))
	bi := 0
	i := 0
	for i < len(fn.insts) {
		if fn.insts[i].op == .Label {
			// A segment-change boundary at a label belongs to the block
			// the label starts (that is the block ra_split_victim proved
			// dominates the later uses). Emitting it before the label
			// would put it in the predecessor block, so a jump to the
			// label would skip the move. Definition stores at the label
			// are the opposite: they belong to the block that just ended,
			// before any jump away from it, so they stay before the label.
			idx := i
			ra_emit_boundaries(fn, alloc, &out, boundaries[:], &bi, idx, true, record_prov ? &prov_stores : nil, record_prov ? &prov_reads : nil)
			append(&out, fn.insts[i])
			i += 1
			ra_emit_boundaries(fn, alloc, &out, boundaries[:], &bi, idx, false, record_prov ? &prov_stores : nil, record_prov ? &prov_reads : nil)
			continue
		}
		ra_emit_boundaries(fn, alloc, &out, boundaries[:], &bi, i, false, record_prov ? &prov_stores : nil, record_prov ? &prov_reads : nil)
		inst := fn.insts[i]
		if inst.par != 0 {
			j := i
			for j < len(fn.insts) && fn.insts[j].par == inst.par {
				j += 1
			}
			moves := make([]M_Move, j - i)
			read_v := make([dynamic]int, context.temp_allocator)
			read_seg := make([dynamic]int, context.temp_allocator)
			read_op := make([dynamic]M_Operand, context.temp_allocator)
			def_dst := make([dynamic]M_Operand, context.temp_allocator)
			def_v := make([dynamic]int, context.temp_allocator)
			def_seg := make([dynamic]int, context.temp_allocator)
			for k in i ..< j {
				dst := ra_map_operand(alloc, fn.insts[k].dst, 2 * i, true)
				src := ra_map_operand(alloc, fn.insts[k].a, 2 * i)
				if ra_operand_eq(dst, src) {
					alloc.coalesced += 1
				}
				if record_prov {
					if fn.insts[k].a.kind == .VReg && src.kind == .Frame {
						sv := int(fn.insts[k].a.id)
						append(&read_v, sv)
						append(&read_seg, ra_seg_seek(alloc.segs, alloc.seg_head[sv], 2 * i))
						append(&read_op, M_Operand{kind = src.kind, id = src.id, word = fn.insts[k].a.word, disp = src.disp, imm = src.imm})
					}
					if fn.insts[k].dst.kind == .VReg && dst.kind == .Frame {
						dv := int(fn.insts[k].dst.id)
						append(&def_v, dv)
						append(&def_seg, ra_seg_seek(alloc.segs, alloc.seg_head[dv], 2 * i, true))
						append(&def_dst, M_Operand{kind = dst.kind, id = dst.id, word = fn.insts[k].dst.word, disp = dst.disp, imm = dst.imm})
					}
				}
				moves[k - i] = M_Move{dst = dst, src = src, type_id = fn.insts[k].type, op = fn.insts[k].op}
			}
			resolved := resolve_moves(moves, m_frame(int(alloc.scratch_off)))
			batch := len(out)
			pos_of := make([]int, len(resolved), context.temp_allocator)
			k := 0
			for mv, ri in resolved {
				if ra_operand_eq(mv.dst, mv.src) {
					pos_of[ri] = -1
					continue
				}
				pos_of[ri] = batch + k
				k += 1
				append(&out, M_Instr{op = mv.op, type = mv.type_id, dst = mv.dst, a = mv.src})
			}
			if record_prov {
				for op, ri in read_op {
					mi := ra_find_move(resolved[:], op, false)
					inst_i := batch
					if mi >= 0 && pos_of[mi] >= 0 {
						inst_i = pos_of[mi]
					}
					append(&prov_reads, Ra_Read_Prov{inst = inst_i, vreg = read_v[ri], seg = read_seg[ri], word = int(op.word), slot = op.disp})
				}
				for op, di in def_dst {
					mi := ra_find_move(resolved[:], op, true)
					inst_i := batch
					if mi >= 0 && pos_of[mi] >= 0 {
						inst_i = pos_of[mi]
					}
					append(&prov_stores, Ra_Store_Prov{
						inst = inst_i, vreg = def_v[di], seg = def_seg[di], word = int(op.word),
						to = M_Loc{kind = .Slot, slot = op.disp}, at_def = false,
						def_inst = i, at = i, block = ra_region_of(fn.insts[:], i),
					})
				}
			}
			delete(resolved)
			delete(moves)
			i = j
			continue
		}
		dst_v := inst.dst.kind == .VReg ? int(inst.dst.id) : -1
		src_a_v := inst.a.kind == .VReg ? int(inst.a.id) : -1
		src_b_v := inst.b.kind == .VReg ? int(inst.b.id) : -1
		src_c_v := inst.c.kind == .VReg ? int(inst.c.id) : -1
		ds := -1
		if dst_v >= 0 {
			ds = ra_seg_seek(alloc.segs, alloc.seg_head[dst_v], 2 * i + 1, true)
			if ds >= 0 && alloc.segs[ds].state == .Remat {
				// The value has no storage: all uses are immediates, so the
				// defining instruction is dead.
				i += 1
				continue
			}
		}
		dst_word := inst.dst.word
		a_word := inst.a.word
		b_word := inst.b.word
		c_word := inst.c.word
		// A memory address that is just a spilled static alloca needs no
		// reload: the spill slot provably holds the alloca's constant
		// address (it is only ever written by that value's spill code), so
		// the operand folds into an rbp-relative address. This is the
		// address half of the "direct header load" the direct emitter gets
		// for free from its tree.
		if (inst.op == .Load || inst.op == .Store) && inst.a.kind == .VReg && inst.a.word == 0 {
			av := int(inst.a.id)
			if av < len(alloc.alloca_off) && alloc.alloca_off[av] != 0 {
				as := ra_seg_seek(alloc.segs, alloc.seg_head[av], 2 * i)
				if as >= 0 && (alloc.segs[as].state == .Spilled || alloc.segs[as].state == .Remat) {
					inst.a = m_frame_addr(int(alloc.alloca_off[av]))
				}
			}
		}
		inst.dst = ra_map_operand(alloc, inst.dst, 2 * i + 1, true)
		inst.a = ra_map_operand(alloc, inst.a, 2 * i)
		inst.b = ra_map_operand(alloc, inst.b, 2 * i)
		if inst.c.kind != .None {
			inst.c = ra_map_operand(alloc, inst.c, 2 * i)
		}
		if inst.op == .Mov && ra_operand_eq(inst.dst, inst.a) {
			alloc.coalesced += 1
			i += 1
			continue
		}
		if inst.op == .Jcc {
			// Taken-edge restore trampoline (see the loop_split section
			// above): the branch now lands on the appended trampoline
			// block, which restores and jumps to the original target.
			// The fallthrough instruction after the Jcc is unchanged.
			for &tr in tramps {
				if tr.jcc == i {
					inst.imm = i64(tr.label)
					break
				}
			}
		}
		out_i := len(out)
		append(&out, inst)
		if record_prov {
			for op, oi in ([3]M_Operand{inst.a, inst.b, inst.c}) {
				sv := oi == 0 ? src_a_v : (oi == 1 ? src_b_v : src_c_v)
				if sv < 0 || op.kind != .Frame {
					continue
				}
				ow := oi == 0 ? a_word : (oi == 1 ? b_word : c_word)
				append(&prov_reads, Ra_Read_Prov{inst = out_i, vreg = sv, seg = ra_seg_seek(alloc.segs, alloc.seg_head[sv], 2 * i), word = int(ow), slot = op.disp})
			}
			if dst_v >= 0 && inst.dst.kind == .Frame && ds >= 0 {
				append(&prov_stores, Ra_Store_Prov{
					inst = out_i, vreg = dst_v, seg = ds, word = int(dst_word),
					to = M_Loc{kind = .Slot, slot = inst.dst.disp}, at_def = false,
					def_inst = i, at = i, block = ra_region_of(fn.insts[:], i),
				})
			}
		}
		i += 1
	}
	// Append the conditional-edge trampolines after every rewritten
	// instruction. Placement at the end is safe because the plan only
	// approved a trampoline when the original last instruction cannot fall
	// through (Ret/Ud2/Jmp): the fallthrough path never reaches them, only
	// the redirected Jcc does. Each block restores the split values whose
	// tails cover its Jcc (one parallel batch, both words of a pair), then
	// jumps to the Jcc's original target.
	for &tr in tramps {
		append(&out, M_Instr{op = .Label, imm = i64(tr.label)})
		moves := make([dynamic]M_Move, 0, 4)
		for &bd in tr.bounds {
			ra_boundary_moves(fn, &moves, bd)
		}
		resolved := resolve_moves(moves[:], m_frame(int(alloc.scratch_off)))
		batch_start := len(out)
		out_idx := make([]int, len(resolved), context.temp_allocator)
		k := 0
		for mv, ri in resolved {
			if mv.src.kind == .None {
				out_idx[ri] = -1
				continue
			}
			out_idx[ri] = batch_start + k
			k += 1
			append(&out, M_Instr{op = mv.op, type = mv.type_id, dst = mv.dst, a = mv.src})
		}
		if record_prov {
			for &bd in tr.bounds {
				for w in 0 ..< int(bd.words) {
					fw, _ := ra_boundary_word(bd, w)
					if fw.kind != .Slot {
						continue
					}
					if ri := ra_find_move(resolved[:], loc_operand(fw), false); ri >= 0 && out_idx[ri] >= 0 {
						append(&prov_reads, Ra_Read_Prov{
							inst = out_idx[ri], vreg = bd.vreg, seg = ra_slot_owner_seg(alloc, bd.vreg, fw.slot + i32(8 * w)),
							word = w, slot = fw.slot,
						})
					}
				}
			}
		}
		delete(resolved)
		delete(moves)
		// Rematerialized restores (M8.151) run after the parallel moves,
		// exactly as in ra_emit_boundaries: the re-emitted definition
		// writes the head register the moves may still read.
		for &bd in tr.bounds {
			if bd.remat_inst < 0 {
				continue
			}
			tmpl := fn.insts[bd.remat_inst]
			tmpl.dst = bd.to.kind == .XMM ? m_xmm(Xmm(bd.to.reg)) : m_gp(Reg(bd.to.reg))
			tmpl.a = M_Operand{}
			tmpl.b = M_Operand{}
			tmpl.c = M_Operand{}
			tmpl.par = 0
			append(&out, tmpl)
		}
		append(&out, M_Instr{op = .Jmp, imm = tr.target})
	}
	if record_prov {
		alloc.prov = Ra_Prov{
			recorded = true,
			defs = prov_defs[:],
			stores = prov_stores[:],
			reads = prov_reads[:],
		}
	} else {
		delete(prov_defs)
		delete(prov_stores)
		delete(prov_reads)
	}
	delete(fn.insts)
	fn.insts = out
}
