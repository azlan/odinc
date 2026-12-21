package ir

import "../types"
import "core:fmt"

// Verifier for the typed SSA/CFG IR.
//
// Checks, in one O(n) sweep plus a dominator computation:
// - value table consistency: every value is defined exactly once, by a
//   parameter or by an instruction result whose type matches;
// - block structure: every block ends in exactly one terminator, phis come
//   first, no instruction belongs to two blocks or none;
// - CFG consistency: terminator edges match the stored preds/succs lists;
// - phi shape: one incoming value per predecessor, in predecessor order;
// - SSA dominance: every operand is defined in a block that dominates the use
//   (phi operands are checked against the incoming edge's predecessor);
// - basic type consistency per instruction kind.
//
// The verifier returns a list of error strings (empty when the function is
// valid). Unreachable blocks are allowed and checked structurally; removing
// them is a later pass's job.

@(private)
verr :: proc(errs: ^[dynamic]string, format: string, args: ..any) {
	append(errs, fmt.aprintf(format, ..args))
}

// mem_type_match reports whether `actual` may stand for a value of the
// aggregate type `expected`: aggregate values are addresses, so a
// pointer-to-expected (or pointer to its distinct-resolved base) matches.
@(private)
mem_type_match :: proc(tt: ^types.Table, actual, expected: types.ID) -> bool {
	if actual == expected {
		return true
	}
	if value_class(tt, expected) != .Mem {
		return false
	}
	if types.kind_of(tt, actual) != .Pointer {
		return false
	}
	exp := expected
	for types.is_distinct(tt, exp) {
		exp = types.elem_of(tt, exp)
	}
	act := types.elem_of(tt, actual)
	for types.is_distinct(tt, act) {
		act = types.elem_of(tt, act)
	}
	return act == exp
}

@(private)
Cfg_Edge :: struct {
	from, to: Block_ID,
}

verify :: proc(fn: ^Function, tt: ^types.Table) -> (errs: [dynamic]string) {
	nblocks := len(fn.blocks)
	nvals := len(fn.values)
	ninsts := len(fn.insts)

	// --- 1. Value table consistency -----------------------------------------
	defined := make([]bool, nvals)
	defer delete(defined)
	for p, i in fn.params {
		if int(p) >= nvals {
			verr(&errs, "param %d: value %%%d out of range", i, u32(p))
			continue
		}
		if fn.values[int(p)].inst != max(u32) {
			verr(&errs, "param %d: value %%%d is not an entry parameter", i, u32(p))
		}
		if defined[int(p)] {
			verr(&errs, "param %d: value %%%d listed twice", i, u32(p))
		}
		defined[int(p)] = true
	}
	if len(fn.param_dsts) > 0 && len(fn.param_dsts) != len(fn.params) {
		verr(&errs, "param_dsts has %d entries for %d params", len(fn.param_dsts), len(fn.params))
	}
	for d, i in fn.param_dsts {
		if d != INVALID_VALUE && int(d) >= nvals {
			verr(&errs, "param_dsts %d: value %%%d out of range", i, u32(d))
		}
	}
	for inst, i in fn.insts {
		if inst.type == types.INVALID {
			if inst.result != INVALID_VALUE {
				verr(&errs, "inst %d (%s): has a result but no result type", i, inst.kind)
			}
		} else if inst.result == INVALID_VALUE || int(inst.result) >= nvals {
			verr(&errs, "inst %d (%s): result value out of range", i, inst.kind)
		} else {
			v := fn.values[int(inst.result)]
			if v.inst != u32(i) {
				verr(&errs, "inst %d: value %%%d points at inst %d instead", i, u32(inst.result), v.inst)
			}
			if v.type != inst.type {
				verr(&errs, "inst %d: value %%%d type %d does not match inst type %d", i, u32(inst.result), v.type, inst.type)
			}
			if defined[int(inst.result)] {
				verr(&errs, "inst %d: value %%%d defined twice", i, u32(inst.result))
			}
			defined[int(inst.result)] = true
		}
		if int(inst.args_start) + int(inst.args_len) > len(fn.operands) {
			verr(&errs, "inst %d (%s): operand range out of bounds", i, inst.kind)
		}
		if inst.kind == .Phi && int(inst.preds_start) + int(inst.args_len) > len(fn.phi_preds) {
			verr(&errs, "inst %d (phi): incoming-block range out of bounds", i)
		}
	}
	for i in 0 ..< nvals {
		if !defined[i] {
			verr(&errs, "value %%%d has no definition", i)
		}
	}

	// --- 2. Block structure and instruction ownership -----------------------
	inst_block := make([]Block_ID, ninsts)
	defer delete(inst_block)
	for &ib in inst_block {
		ib = INVALID_BLOCK
	}
	for b in 0 ..< nblocks {
		block := &fn.blocks[b]
		if len(block.insts) == 0 {
			verr(&errs, "block @b%d: empty (no terminator)", b)
			continue
		}
		saw_non_phi := false
		for inst_idx, k in block.insts {
			if int(inst_idx) >= ninsts {
				verr(&errs, "block @b%d: instruction index %d out of range", b, inst_idx)
				continue
			}
			if inst_block[int(inst_idx)] != INVALID_BLOCK {
				verr(&errs, "block @b%d: inst %d already belongs to block @b%d", b, inst_idx, u32(inst_block[int(inst_idx)]))
			}
			inst_block[int(inst_idx)] = Block_ID(b)
			inst := &fn.insts[int(inst_idx)]
			if inst.kind == .Phi {
				if saw_non_phi {
					verr(&errs, "block @b%d: phi %%%d after a non-phi instruction", b, u32(inst.result))
				}
			} else {
				saw_non_phi = true
			}
			is_last := k == len(block.insts) - 1
			if is_terminator(inst.kind) && !is_last {
				verr(&errs, "block @b%d: instruction after terminator", b)
			}
		}
		last := &fn.insts[int(block.insts[len(block.insts) - 1])]
		if !is_terminator(last.kind) {
			verr(&errs, "block @b%d: does not end with a terminator", b)
		}
	}
	for i in 0 ..< ninsts {
		if inst_block[i] == INVALID_BLOCK {
			verr(&errs, "inst %d (%s) is not in any block", i, fn.insts[i].kind)
		}
	}

	// --- 3. CFG edges vs stored preds/succs ---------------------------------
	edges := make([dynamic]Cfg_Edge)
	defer delete(edges)
	for b in 0 ..< nblocks {
		for inst_idx in fn.blocks[b].insts {
			collect_edges(&edges, fn, Block_ID(b), &fn.insts[int(inst_idx)])
		}
	}
	edge_ok := true
	for e in edges {
		if int(e.from) >= nblocks || int(e.to) >= nblocks {
			verr(&errs, "terminator in @b%d targets out-of-range block @b%d", u32(e.from), u32(e.to))
			edge_ok = false
		}
	}
	if edge_ok {
		check_stored_edges(&errs, fn, edges[:], true)
		check_stored_edges(&errs, fn, edges[:], false)
	}
	if nblocks > 0 && len(fn.blocks[0].preds) > 0 {
		verr(&errs, "entry block @b0 must not have predecessors")
	}

	// --- 4. Phi shape -------------------------------------------------------
	for b in 0 ..< nblocks {
		block := &fn.blocks[b]
		for inst_idx in block.insts {
			inst := &fn.insts[int(inst_idx)]
			if inst.kind != .Phi { continue }
			args := inst_args(fn, inst)
			if len(args) != len(block.preds) {
				verr(&errs, "block @b%d: phi %%%d has %d incoming value(s) but the block has %d predecessor(s)", b, u32(inst.result), len(args), len(block.preds))
				continue
			}
			preds := inst_phi_preds(fn, inst)
			for p, i in preds {
				if p != block.preds[i] {
					verr(&errs, "block @b%d: phi %%%d incoming %d names @b%d but predecessor %d is @b%d", b, u32(inst.result), i, u32(p), i, u32(block.preds[i]))
				}
			}
		}
	}

	// --- 5. Dominance -------------------------------------------------------
	rpo, rpo_num, reachable := compute_rpo(fn)
	defer delete(rpo)
	defer delete(rpo_num)
	defer delete(reachable)
	idom := compute_dominators(fn, rpo[:], rpo_num, reachable)
	defer delete(idom)
	for b in 0 ..< nblocks {
		if !reachable[b] { continue }
		block := &fn.blocks[b]
		for inst_idx in block.insts {
			inst := &fn.insts[int(inst_idx)]
			args := inst_args(fn, inst)
			for arg, ai in args {
				if is_block_operand(inst, ai) { continue }
				if int(arg) >= nvals {
					verr(&errs, "block @b%d: inst %d uses out-of-range value %%%d", b, inst_idx, u32(arg))
					continue
				}
				v := fn.values[int(arg)]
				def_block := def_block_of(fn, inst_block[:], v)
				if def_block == INVALID_BLOCK {
					verr(&errs, "block @b%d: inst %d uses value %%%d with no block", b, inst_idx, u32(arg))
					continue
				}
				if v.inst == max(u32) {
					continue // entry parameter dominates everything
				}
				if inst.kind == .Phi {
					edge_pred := fn.phi_preds[int(inst.preds_start) + ai]
					if !reachable[int(def_block)] || !dominates(idom[:], rpo_num, def_block, edge_pred) {
						verr(&errs, "block @b%d: phi %%%d incoming value %%%d from @b%d does not dominate predecessor @b%d", b, u32(inst.result), u32(arg), u32(def_block), u32(edge_pred))
					}
				} else if !reachable[int(def_block)] {
					verr(&errs, "block @b%d: inst %d uses value %%%d defined in unreachable block @b%d", b, inst_idx, u32(arg), u32(def_block))
				} else if def_block == Block_ID(b) {
					if v.inst >= u32(inst_idx) {
						verr(&errs, "block @b%d: inst %d uses value %%%d defined later in the same block", b, inst_idx, u32(arg))
					}
				} else if !dominates(idom[:], rpo_num, def_block, Block_ID(b)) {
					verr(&errs, "block @b%d: inst %d uses value %%%d from @b%d which does not dominate it", b, inst_idx, u32(arg), u32(def_block))
				}
			}
		}
	}

	// --- 6. Type consistency ------------------------------------------------
	for b in 0 ..< nblocks {
		for inst_idx in fn.blocks[b].insts {
			check_inst_types(&errs, tt, fn, &fn.insts[int(inst_idx)], b)
		}
	}

	return errs
}

// collect_edges appends the CFG edges of a control-flow instruction.
@(private)
collect_edges :: proc(edges: ^[dynamic]Cfg_Edge, fn: ^Function, from: Block_ID, inst: ^Inst) {
	if !is_terminator(inst.kind) { return }
	args := inst_args(fn, inst)
	#partial switch inst.kind {
	case .Br:
		if len(args) >= 1 { append(edges, Cfg_Edge{from, Block_ID(args[0])}) }
	case .Cond_Br:
		if len(args) >= 3 {
			append(edges, Cfg_Edge{from, Block_ID(args[1])})
			append(edges, Cfg_Edge{from, Block_ID(args[2])})
		}
	case .Switch:
		for a in args[1:] {
			append(edges, Cfg_Edge{from, Block_ID(a)})
		}
	case:
	}
}

// check_stored_edges compares the terminator edges with the builder-maintained
// preds (use_preds) or succs lists, as multisets.
@(private)
check_stored_edges :: proc(errs: ^[dynamic]string, fn: ^Function, edges: []Cfg_Edge, use_preds: bool) {
	for b in 0 ..< len(fn.blocks) {
		counts: map[Block_ID]int
		stored := fn.blocks[b].preds if use_preds else fn.blocks[b].succs
		for other in stored {
			counts[other] += 1
		}
		for e in edges {
			from, to := e.from, e.to
			if use_preds {
				if to != Block_ID(b) { continue }
			} else if from != Block_ID(b) {
				continue
			}
			other := to if !use_preds else from
			if counts[other] > 0 {
				counts[other] -= 1
			} else {
				verr(errs, "block @b%d: %s misses @b%d", b, use_preds ? "preds" : "succs", u32(other))
			}
		}
		for other, n in counts {
			if n > 0 {
				verr(errs, "block @b%d: %s lists @b%d %d extra time(s)", b, use_preds ? "preds" : "succs", u32(other), n)
			}
		}
		delete(counts)
	}
}

// def_block_of maps a value to the block containing its definition.
@(private)
def_block_of :: proc(fn: ^Function, inst_block: []Block_ID, v: Value) -> Block_ID {
	if v.inst == max(u32) {
		if len(fn.blocks) == 0 { return INVALID_BLOCK }
		return Block_ID(0)
	}
	if int(v.inst) >= len(inst_block) { return INVALID_BLOCK }
	return inst_block[int(v.inst)]
}

// compute_rpo returns blocks in reverse postorder, the block -> RPO index map,
// and reachability.
@(private)
compute_rpo :: proc(fn: ^Function) -> (rpo: [dynamic]Block_ID, rpo_num: []int, reachable: []bool) {
	nblocks := len(fn.blocks)
	reachable = make([]bool, nblocks)
	rpo_num = make([]int, nblocks)
	for &r in rpo_num { r = -1 }
	if nblocks == 0 { return }
	post: [dynamic]Block_ID
	Stack_Entry :: struct { b: Block_ID, i: int }
	stack: [dynamic]Stack_Entry
	reachable[0] = true
	append(&stack, Stack_Entry{b = Block_ID(0), i = 0})
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		succs := fn.blocks[int(top.b)].succs
		if top.i < len(succs) {
			s := succs[top.i]
			top.i += 1
			if int(s) >= nblocks { continue }
			if !reachable[int(s)] {
				reachable[int(s)] = true
				append(&stack, Stack_Entry{b = s, i = 0})
			}
		} else {
			append(&post, top.b)
			pop(&stack)
		}
	}
	delete(stack)
	for i := len(post) - 1; i >= 0; i -= 1 {
		append(&rpo, post[i])
	}
	delete(post)
	for b, i in rpo {
		rpo_num[int(b)] = i
	}
	return
}

@(private)
compute_dominators :: proc(fn: ^Function, rpo: []Block_ID, rpo_num: []int, reachable: []bool) -> (idom: [dynamic]Block_ID) {
	nblocks := len(fn.blocks)
	resize(&idom, nblocks)
	for &d in idom { d = INVALID_BLOCK }
	if nblocks == 0 { return }
	idom[0] = Block_ID(0)
	changed := true
	for changed {
		changed = false
		for b in rpo {
			if b == Block_ID(0) { continue }
			new_idom := INVALID_BLOCK
			for p in fn.blocks[int(b)].preds {
				if int(p) >= nblocks || !reachable[int(p)] || idom[int(p)] == INVALID_BLOCK { continue }
				if new_idom == INVALID_BLOCK {
					new_idom = p
				} else {
					new_idom = dom_intersect(idom[:], rpo_num, p, new_idom)
				}
			}
			if new_idom != INVALID_BLOCK && idom[int(b)] != new_idom {
				idom[int(b)] = new_idom
				changed = true
			}
		}
	}
	return
}

@(private)
dom_intersect :: proc(idom: []Block_ID, rpo_num: []int, a, b: Block_ID) -> Block_ID {
	x, y := a, b
	for x != y {
		for x != y && rpo_num[int(x)] > rpo_num[int(y)] {
			x = idom[int(x)]
			if x == INVALID_BLOCK { return y }
		}
		for x != y && rpo_num[int(y)] > rpo_num[int(x)] {
			y = idom[int(y)]
			if y == INVALID_BLOCK { return x }
		}
	}
	return x
}

@(private)
dominates :: proc(idom: []Block_ID, rpo_num: []int, a, b: Block_ID) -> bool {
	if a == b { return true }
	cur := b
	for cur != INVALID_BLOCK {
		if cur == a { return true }
		parent := idom[int(cur)]
		if parent == cur { return false }
		cur = parent
	}
	return false
}

// check_inst_types validates operand/result types for the instruction kinds
// with well-defined type rules.
@(private)
check_inst_types :: proc(errs: ^[dynamic]string, tt: ^types.Table, fn: ^Function, inst: ^Inst, b: int) {
	args := inst_args(fn, inst)
	ctx := fmt.aprintf("@b%d %s", b, inst.kind)
	defer delete(ctx)

	arg_type :: proc(fn: ^Function, v: Value_ID) -> types.ID {
		if int(v) >= len(fn.values) { return types.INVALID }
		return fn.values[int(v)].type
	}
	need_args :: proc(errs: ^[dynamic]string, ctx: string, got, want: int) -> bool {
		if got != want {
			verr(errs, "%s: expected %d operand(s), got %d", ctx, want, got)
			return false
		}
		return true
	}

	#partial switch inst.kind {
	case .Const_Int:
		cls := fn.values[int(inst.result)].class
		// A Vec128 constant is only the all-zero vector (an XMM immediate).
		if cls != .Int && cls != .Vec128 {
			verr(errs, "%s: result type must be a one-word integer/pointer scalar", ctx)
		}
	case .Const_Float:
		if fn.values[int(inst.result)].class != .Float {
			verr(errs, "%s: result type must be a float scalar", ctx)
		}
	case .Copy:
		// Aggregate values are addresses: a copy may retag a pointer to an
		// aggregate as the aggregate itself (the variadic C tail needs the
		// by-value type back, which the address representation loses).
		if need_args(errs, ctx, len(args), 1) && !mem_type_match(tt, arg_type(fn, args[0]), inst.type) {
			verr(errs, "%s: operand type %d does not match result type %d", ctx, arg_type(fn, args[0]), inst.type)
		}
	case .Bitcast:
		// A bitcast reinterprets the same bytes: the operand must have the
		// result's size, not its type (int <-> float, bit_set <-> integer).
		if need_args(errs, ctx, len(args), 1) {
			src := arg_type(fn, args[0])
			if types.size_of(tt, src) != types.size_of(tt, inst.type) {
				verr(errs, "%s: bitcast operand size %d does not match result size %d", ctx, types.size_of(tt, src), types.size_of(tt, inst.type))
			}
		}
	case .Phi:
		for a in args {
			if !mem_type_match(tt, arg_type(fn, a), inst.type) {
				verr(errs, "%s: incoming value %%%d type %d does not match phi type %d", ctx, u32(a), arg_type(fn, a), inst.type)
			}
		}
	case .Add, .Sub, .Mul, .SDiv, .UDiv, .SRem, .URem, .And, .Or, .Xor, .Shl, .Shr, .Sar:
		if !need_args(errs, ctx, len(args), 2) { return }
		k := types.kind_of(tt, inst.type)
		// A bit set is an integer-like aggregate: `+`/`-` are union and
		// difference and the bitwise operators apply word by word, so the
		// 16-byte pair form is a legal operand even though is_integer does
		// not list Bit_Set. A 16-byte SIMD vector is a whole XMM value with
		// packed lane arithmetic (Vec128).
		is_vec := k == .Simd && value_class(tt, inst.type) == .Vec128
		if !is_vec && !types.is_integer(tt, inst.type) && k != .Pointer && k != .Multi_Pointer && k != .Rawptr && k != .Bool && k != .Bit_Set {
			verr(errs, "%s: result type %s is not an integer scalar", ctx, types.name_of(tt, inst.type))
		}
		for a, ai in args {
			if (inst.kind == .Shl || inst.kind == .Shr || inst.kind == .Sar) && ai == 1 {
				// A shift count may be any one-word integer type: it is
				// compared against the operand bit width, never truncated.
				continue
			}
			if arg_type(fn, a) != inst.type {
				verr(errs, "%s: operand %%%d type %d does not match result type %d", ctx, u32(a), arg_type(fn, a), inst.type)
			}
		}
	case .Vec_Shuffle:
		// pshufd form (bytes == nil): one source with an imm8 lane selector.
		// General lane form: the concatenated sources, one or more.
		if inst.bytes == nil {
			if !need_args(errs, ctx, len(args), 1) { return }
			if arg_type(fn, args[0]) != inst.type {
				verr(errs, "%s: operand %%%d type %d does not match result type %d", ctx, u32(args[0]), arg_type(fn, args[0]), inst.type)
			}
		} else if len(args) < 1 {
			verr(errs, "%s: expected at least 1 operand, got %d", ctx, len(args))
			return
		}
		if value_class(tt, inst.type) != .Vec128 {
			verr(errs, "%s: result must be a 16-byte SIMD value", ctx)
		}
		for a in args {
			if value_class(tt, arg_type(fn, a)) != .Vec128 {
				verr(errs, "%s: operand %%%d is not a 16-byte SIMD value", ctx, u32(a))
			}
		}
	case .Neg, .Not:
		if need_args(errs, ctx, len(args), 1) && arg_type(fn, args[0]) != inst.type {
			verr(errs, "%s: operand type %d does not match result type %d", ctx, arg_type(fn, args[0]), inst.type)
		}
	case .FAdd, .FSub, .FMul, .FDiv:
		if !need_args(errs, ctx, len(args), 2) { return }
		if !types.is_float(tt, inst.type) {
			verr(errs, "%s: result type %s is not a float", ctx, types.name_of(tt, inst.type))
		}
		for a in args {
			if arg_type(fn, a) != inst.type {
				verr(errs, "%s: operand %%%d type %d does not match result type %d", ctx, u32(a), arg_type(fn, a), inst.type)
			}
		}
	case .FNeg:
		if need_args(errs, ctx, len(args), 1) && arg_type(fn, args[0]) != inst.type {
			verr(errs, "%s: operand type %d does not match result type %d", ctx, arg_type(fn, args[0]), inst.type)
		}
	case .Sqrt:
		if !need_args(errs, ctx, len(args), 1) { return }
		k := types.kind_of(tt, inst.type)
		if k != .F32 && k != .F64 {
			verr(errs, "%s: result type %s is not f32/f64", ctx, types.name_of(tt, inst.type))
		}
		if arg_type(fn, args[0]) != inst.type {
			verr(errs, "%s: operand type %d does not match result type %d", ctx, arg_type(fn, args[0]), inst.type)
		}
	case .ICmp:
		if !need_args(errs, ctx, len(args), 2) { return }
		if arg_type(fn, args[0]) != arg_type(fn, args[1]) {
			verr(errs, "%s: comparison operands have different types %d and %d", ctx, arg_type(fn, args[0]), arg_type(fn, args[1]))
		}
		if types.kind_of(tt, inst.type) != .Bool {
			verr(errs, "%s: result type must be bool", ctx)
		}
	case .FCmp:
		if !need_args(errs, ctx, len(args), 2) { return }
		if arg_type(fn, args[0]) != arg_type(fn, args[1]) {
			verr(errs, "%s: comparison operands have different types %d and %d", ctx, arg_type(fn, args[0]), arg_type(fn, args[1]))
		}
		if !types.is_float(tt, arg_type(fn, args[0])) {
			verr(errs, "%s: operands must be floats", ctx)
		}
		if types.kind_of(tt, inst.type) != .Bool {
			verr(errs, "%s: result type must be bool", ctx)
		}
	case .Ext, .Trunc, .SIToFP, .UIToFP, .FPToSI, .FPToUI, .FPExt, .FPTrunc:
		if !need_args(errs, ctx, len(args), 1) { return }
		src := arg_type(fn, args[0])
		#partial switch inst.kind {
		case .SIToFP, .UIToFP:
			if !types.is_integer(tt, src) && types.kind_of(tt, src) != .Bool {
				verr(errs, "%s: source type %s is not an integer", ctx, types.name_of(tt, src))
			}
			if !types.is_float(tt, inst.type) {
				verr(errs, "%s: result type %s is not a float", ctx, types.name_of(tt, inst.type))
			}
		case .FPToSI, .FPToUI:
			if !types.is_float(tt, src) {
				verr(errs, "%s: source type %s is not a float", ctx, types.name_of(tt, src))
			}
			if !types.is_integer(tt, inst.type) {
				verr(errs, "%s: result type %s is not an integer", ctx, types.name_of(tt, inst.type))
			}
		case .FPExt, .FPTrunc:
			if !types.is_float(tt, src) || !types.is_float(tt, inst.type) {
				verr(errs, "%s: source and result must be floats", ctx)
			}
		case .Ext, .Trunc:
			// A bool is a 0/1 byte and typeid an 8-byte type identity: both
			// are integer-backed and extending them is their zero extension
			// (b8/b16/b32/b64 are integer-backed booleans too).
			sk := types.kind_of(tt, src)
			if !types.is_integer(tt, src) && sk != .Bool && sk != .Typeid {
				verr(errs, "%s: %s source type %s is not an integer", ctx, inst.kind == .Ext ? "Ext" : "Trunc", types.name_of(tt, src))
			}
			if !types.is_integer(tt, inst.type) {
				verr(errs, "%s: %s result type %s is not an integer", ctx, inst.kind == .Ext ? "Ext" : "Trunc", types.name_of(tt, inst.type))
			}
		}
	case .Alloca:
		// size == -1 with one operand is the runtime-sized form (the user's
		// intrinsics.alloca, whose result is a rawptr); a second operand is
		// a runtime alignment (align field 0); any other negative size is
		// malformed.
		if inst.size < 0 {
			if inst.size != -1 || (len(args) != 1 && len(args) != 2) {
				verr(errs, "%s: negative size", ctx)
			} else if !types.is_integer(tt, arg_type(fn, args[0])) {
				verr(errs, "%s: dynamic size operand must be an integer", ctx)
			} else if len(args) == 2 {
				if inst.align != 0 {
					verr(errs, "%s: runtime-alignment alloca carries an immediate alignment", ctx)
				}
				if !types.is_integer(tt, arg_type(fn, args[1])) {
					verr(errs, "%s: dynamic alignment operand must be an integer", ctx)
				}
			}
		} else if len(args) != 0 {
			verr(errs, "%s: static alloca takes no operands", ctx)
		}
		rk := types.kind_of(tt, inst.type)
		if rk != .Pointer && rk != .Multi_Pointer && rk != .Rawptr {
			verr(errs, "%s: result must be a pointer", ctx)
		}
	case .Load:
		if !need_args(errs, ctx, len(args), 1) { return }
		pt := arg_type(fn, args[0])
		if types.kind_of(tt, pt) != .Pointer {
			verr(errs, "%s: operand %%%d is not a pointer (type %d)", ctx, u32(args[0]), pt)
		} else if types.elem_of(tt, pt) != inst.type {
			verr(errs, "%s: result type %s is not the pointee of %%%d (%s)", ctx, types.name_of(tt, inst.type), u32(args[0]), types.name_of(tt, types.elem_of(tt, pt)))
		}
	case .Store:
		if !need_args(errs, ctx, len(args), 2) { return }
		pt := arg_type(fn, args[0])
		if types.kind_of(tt, pt) != .Pointer {
			verr(errs, "%s: operand %%%d is not a pointer (type %d)", ctx, u32(args[0]), pt)
		} else if types.elem_of(tt, pt) != arg_type(fn, args[1]) {
			verr(errs, "%s: stored type %d is not the pointee of %%%d (%d)", ctx, arg_type(fn, args[1]), u32(args[0]), types.elem_of(tt, pt))
		}
	case .Atomic_Load:
		if !need_args(errs, ctx, len(args), 1) { return }
		pt := arg_type(fn, args[0])
		if types.kind_of(tt, pt) != .Pointer {
			verr(errs, "%s: operand %%%d is not a pointer (type %d)", ctx, u32(args[0]), pt)
		} else if types.elem_of(tt, pt) != inst.type {
			verr(errs, "%s: result type %s is not the pointee of %%%d (%s)", ctx, types.name_of(tt, inst.type), u32(args[0]), types.name_of(tt, types.elem_of(tt, pt)))
		}
	case .Atomic_Store:
		if !need_args(errs, ctx, len(args), 2) { return }
		pt := arg_type(fn, args[0])
		if types.kind_of(tt, pt) != .Pointer {
			verr(errs, "%s: operand %%%d is not a pointer (type %d)", ctx, u32(args[0]), pt)
		} else if types.elem_of(tt, pt) != arg_type(fn, args[1]) {
			verr(errs, "%s: stored type %d is not the pointee of %%%d (%d)", ctx, arg_type(fn, args[1]), u32(args[0]), types.elem_of(tt, pt))
		}
	case .Atomic_RMW:
		if !need_args(errs, ctx, len(args), 2) { return }
		pt := arg_type(fn, args[0])
		if types.kind_of(tt, pt) != .Pointer {
			verr(errs, "%s: operand %%%d is not a pointer (type %d)", ctx, u32(args[0]), pt)
		} else if types.elem_of(tt, pt) != inst.type || arg_type(fn, args[1]) != inst.type {
			verr(errs, "%s: operand and result types must be the pointee of %%%d", ctx, u32(args[0]))
		}
	case .Atomic_CAS:
		if !need_args(errs, ctx, len(args), 3) { return }
		pt := arg_type(fn, args[0])
		if types.kind_of(tt, pt) != .Pointer {
			verr(errs, "%s: operand %%%d is not a pointer (type %d)", ctx, u32(args[0]), pt)
		} else if types.elem_of(tt, pt) != inst.type || arg_type(fn, args[1]) != inst.type || arg_type(fn, args[2]) != inst.type {
			verr(errs, "%s: operands and result must be the pointee of %%%d", ctx, u32(args[0]))
		}
	case .Atomic_Fence:
		if !need_args(errs, ctx, len(args), 0) { return }
	case .Mem_Copy_Dyn:
		if !need_args(errs, ctx, len(args), 3) { return }
		for a in args {
			if value_class(tt, arg_type(fn, a)) != .Int {
				verr(errs, "%s: operands must be one-word integer values", ctx)
				break
			}
		}
	case .Mem_Zero_Dyn:
		if !need_args(errs, ctx, len(args), 2) { return }
		for a in args {
			if value_class(tt, arg_type(fn, a)) != .Int {
				verr(errs, "%s: operands must be one-word integer values", ctx)
				break
			}
		}
	case .Field_Ptr:
		if !need_args(errs, ctx, len(args), 1) { return }
		if types.kind_of(tt, inst.type) != .Pointer {
			verr(errs, "%s: result must be a pointer", ctx)
		}
	case .Elem_Ptr:
		if !need_args(errs, ctx, len(args), 2) { return }
		if types.kind_of(tt, inst.type) != .Pointer {
			verr(errs, "%s: result must be a pointer", ctx)
		}
	case .Select:
		if !need_args(errs, ctx, len(args), 3) { return }
		if types.kind_of(tt, arg_type(fn, args[0])) != .Bool {
			verr(errs, "%s: condition must be bool", ctx)
		}
		if !mem_type_match(tt, arg_type(fn, args[1]), inst.type) || !mem_type_match(tt, arg_type(fn, args[2]), inst.type) {
			verr(errs, "%s: arms must match the result type", ctx)
		}
	case .Br:
		if !need_args(errs, ctx, len(args), 1) { return }
	case .Cond_Br:
		if !need_args(errs, ctx, len(args), 3) { return }
		// Integer-backed booleans (b8/b16/b32/b64) branch on nonzero, exactly
		// like the direct emitter.
		if types.kind_of(tt, arg_type(fn, args[0])) != .Bool && !is_boolean_type(tt, arg_type(fn, args[0])) {
			verr(errs, "%s: condition %%%d must be bool, not %s", ctx, u32(args[0]), types.name_of(tt, arg_type(fn, args[0])))
		}
	case .Ret:
		if len(fn.return_types) > 0 {
			if len(args) != len(fn.return_types) {
				verr(errs, "%s: returns %d value(s), function declares %d", ctx, len(args), len(fn.return_types))
				return
			}
			for a, i in args {
				if !mem_type_match(tt, arg_type(fn, a), fn.return_types[i]) {
					verr(errs, "%s: returned value %%%d has type %s, expected %s", ctx, u32(a), types.name_of(tt, arg_type(fn, a)), types.name_of(tt, fn.return_types[i]))
				}
			}
		}
	case .Unreachable:
		if len(args) != 0 {
			verr(errs, "%s: takes no operands", ctx)
		}
	case .Trap:
		// A bounds trap has no operands; assert/panic carry the diagnostic
		// message address as their single operand.
		if len(args) > 1 {
			verr(errs, "%s: takes at most one operand", ctx)
		} else if len(args) == 1 && value_class(tt, arg_type(fn, args[0])) != .Int {
			verr(errs, "%s: message operand must be a pointer word", ctx)
		}
	case .Mem_Cmp:
		if !need_args(errs, ctx, len(args), 4) { return }
		if value_class(tt, inst.type) != .Int {
			verr(errs, "%s: result must be a one-word integer", ctx)
		}
		if inst.size != 1 && inst.size != 2 && inst.size != 4 && inst.size != 8 {
			verr(errs, "%s: unit size %d is not 1, 2, 4 or 8", ctx, inst.size)
		}
		if Mem_Cmp_Mode(inst.op) != .Lex && Mem_Cmp_Mode(inst.op) != .C_Str {
			verr(errs, "%s: unknown Mem_Cmp mode %d", ctx, inst.op)
		}
		for a in args {
			if value_class(tt, arg_type(fn, a)) != .Int {
				verr(errs, "%s: operands must be one-word integers", ctx)
				break
			}
		}
	case .Deep_Eq:
		if !need_args(errs, ctx, len(args), 2) { return }
		if value_class(tt, inst.type) != .Int {
			verr(errs, "%s: result must be a one-word integer", ctx)
		}
		for a in args {
			if value_class(tt, arg_type(fn, a)) != .Int {
				verr(errs, "%s: operands must be one-word integer addresses", ctx)
				break
			}
		}
	case .Call:
		if len(args) < 1 {
			verr(errs, "%s: missing callee operand", ctx)
		}
	case .Syscall:
		if len(args) < 1 || len(args) > 7 {
			verr(errs, "%s: expected a number and at most six arguments", ctx)
			return
		}
		for a in args {
			if value_class(tt, arg_type(fn, a)) != .Int {
				verr(errs, "%s: syscall operands must be one-word integers", ctx)
				break
			}
		}
	case .Proc_Addr, .Hasher_Addr, .Global_Addr, .Map_Info, .Type_Info:
		if len(args) != 0 {
			verr(errs, "%s: takes no operands", ctx)
		}
	}
}
