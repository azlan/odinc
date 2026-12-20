package ir

import "../types"

// SSA construction / mem2reg with the sealed-block algorithm of Braun,
// Buchwald, Hack, Leissa, Mallon and Zwinkau, "Simple and Efficient
// Construction of Static Single Assignment Form" (2013).
//
// Every local lowered from the checked tree is an entry alloca plus loads and
// stores. This pass promotes allocas whose address never escapes (only used as
// the pointer operand of Load/Store) to SSA values: a phi is inserted where a
// variable's reaching definitions merge, loads become the reaching value, and
// the alloca/load/store instructions are dropped.
//
// Blocks are processed in reverse postorder. A block is "sealed" once every
// predecessor has been processed; a read in an unsealed block creates an
// incomplete phi that is filled at seal time. Address-taken allocas stay in
// memory and later passes leave their loads/stores alone.

@(private)
Mem2Reg :: struct {
	fn:         ^Function,
	tt:         ^types.Table,
	nvars:      int,
	var_of:     []i32, // per value: variable index, -1 when not a promoted alloca
	alloca_of:  [dynamic]Value_ID, // per variable: the alloca value
	var_type:   [dynamic]types.ID, // per variable: pointee type
	current:    []Value_ID, // per block * nvars: current definition
	sealed:     []bool,
	pending:    []int, // predecessors not processed yet
	incomplete: [dynamic][dynamic]Value_ID, // per block: phis waiting for their operands
	first_phi:  int, // values[first_phi..] were created by this pass
	phi_var:    [dynamic]i32, // per created phi: variable
	phi_block:  [dynamic]Block_ID, // per created phi: defining block
	phi_users:  [dynamic][dynamic]Value_ID, // per created phi: the phis that use it
	block_phis: [dynamic][dynamic]u32, // per block: phi instruction indices, prepended at the end
	repl:       [dynamic]Value_ID, // load result -> reaching definition (path-compressed)
}

@(private)
m2r_resolve :: proc(repl: []Value_ID, v: Value_ID) -> Value_ID {
	cur := v
	for int(cur) < len(repl) && repl[int(cur)] != INVALID_VALUE && repl[int(cur)] != cur {
		cur = repl[int(cur)]
	}
	// Path compression.
	walk := v
	for walk != cur {
		next := repl[int(walk)]
		repl[int(walk)] = cur
		walk = next
	}
	return cur
}

@(private)
m2r_new_phi :: proc(s: ^Mem2Reg, block: Block_ID, var: int) -> Value_ID {
	inst_idx := u32(len(s.fn.insts))
	value := Value_ID(len(s.fn.values))
	type_id := s.var_type[var]
	append(&s.fn.values, Value{inst = inst_idx, type = type_id, class = value_class(s.tt, type_id)})
	append(&s.fn.insts, Inst{kind = .Phi, type = type_id, result = value})
	append(&s.block_phis[int(block)], inst_idx)
	append(&s.phi_var, i32(var))
	append(&s.phi_block, block)
	append(&s.phi_users, {})
	append(&s.repl, INVALID_VALUE)
	return value
}

// m2r_try_remove_trivial_phi implements trivial-phi elimination (Braun et al.,
// section 3): a phi whose incoming values are only itself and one other value
// X is equivalent to X, so it is replaced by X. Replacing a phi can make the
// phis that used it trivial in turn, so those are retried recursively. Without
// this, a loop-invariant slot read across a retry edge keeps a self-referential
// phi like %p = phi(X, %p), which has no definition order for the allocator.
@(private)
m2r_try_remove_trivial_phi :: proc(s: ^Mem2Reg, phi: Value_ID) -> Value_ID {
	if s.repl[int(phi)] != INVALID_VALUE {
		// Already replaced (the recursion can come back through a use cycle).
		return m2r_resolve(s.repl[:], phi)
	}
	pi := int(phi) - s.first_phi
	args := inst_args(s.fn, &s.fn.insts[int(s.fn.values[int(phi)].inst)])
	same := INVALID_VALUE
	for a in args {
		x := m2r_resolve(s.repl[:], a)
		if x == phi || x == same {
			continue
		}
		if same != INVALID_VALUE {
			return phi // two distinct non-self values: not trivial
		}
		same = x
	}
	if same == INVALID_VALUE {
		// Every incoming value is the phi itself: an unreachable merge has
		// no better representative to offer.
		return phi
	}
	s.repl[int(phi)] = same
	for user in s.phi_users[pi] {
		_ = m2r_try_remove_trivial_phi(s, user)
	}
	return m2r_resolve(s.repl[:], phi)
}

// m2r_fill_phi appends the phi's incoming values, one per predecessor in
// predecessor order. Values are resolved before any operand is appended:
// reading a predecessor can create and fill other phis, which would otherwise
// interleave with this phi's operand range.
@(private)
m2r_fill_phi :: proc(s: ^Mem2Reg, phi: Value_ID) {
	pi := int(phi) - s.first_phi
	block := s.phi_block[pi]
	var := int(s.phi_var[pi])
	preds := s.fn.blocks[int(block)].preds
	vals := make([]Value_ID, len(preds))
	defer delete(vals)
	for p, i in preds {
		vals[i] = m2r_read(s, var, p)
	}
	start := u32(len(s.fn.operands))
	pred_start := u32(len(s.fn.phi_preds))
	append(&s.fn.operands, ..vals)
	append(&s.fn.phi_preds, ..preds[:])
	for v in vals {
		if v != phi && int(v) >= s.first_phi && int(v) < len(s.fn.values) {
			append(&s.phi_users[int(v) - s.first_phi], phi)
		}
	}
	inst := &s.fn.insts[int(s.fn.values[int(phi)].inst)]
	inst.args_start = start
	inst.args_len = u16(len(preds))
	inst.preds_start = pred_start
	_ = m2r_try_remove_trivial_phi(s, phi)
}

@(private)
m2r_read :: proc(s: ^Mem2Reg, var: int, block: Block_ID) -> Value_ID {
	key := int(block) * s.nvars + var
	if s.current[key] != INVALID_VALUE {
		return s.current[key]
	}
	if s.sealed[int(block)] {
		preds := s.fn.blocks[int(block)].preds
		if len(preds) == 1 && preds[0] != block {
			value := m2r_read(s, var, preds[0])
			s.current[key] = value
			return value
		}
		phi := m2r_new_phi(s, block, var)
		s.current[key] = phi
		m2r_fill_phi(s, phi)
		return phi
	}
	phi := m2r_new_phi(s, block, var)
	s.current[key] = phi
	append(&s.incomplete[int(block)], phi)
	return phi
}

@(private)
m2r_write :: proc(s: ^Mem2Reg, var: int, block: Block_ID, value: Value_ID) {
	s.current[int(block) * s.nvars + var] = value
}

@(private)
m2r_seal :: proc(s: ^Mem2Reg, block: Block_ID) {
	s.sealed[int(block)] = true
	for phi in s.incomplete[int(block)] {
		m2r_fill_phi(s, phi)
	}
	clear(&s.incomplete[int(block)])
}

// mem2reg promotes non-escaping entry allocas to SSA values. Returns the number
// of allocas promoted and whether the function changed.
mem2reg :: proc(fn: ^Function, tt: ^types.Table) -> (promoted: int, changed: bool) {
	if len(fn.blocks) == 0 || len(fn.insts) == 0 {
		return 0, false
	}
	// Unreachable blocks have no place in the sealed-block walk and their
	// predecessors could never be sealed; the pipeline drops them first anyway,
	// but a direct caller may not have.
	changed = remove_unreachable_blocks(fn)

	s := Mem2Reg{fn = fn, tt = tt}
	defer {
		delete(s.var_of)
		delete(s.alloca_of)
		delete(s.var_type)
		delete(s.current)
		delete(s.sealed)
		delete(s.pending)
		for list in s.incomplete { delete(list) }
		delete(s.incomplete)
		delete(s.phi_var)
		delete(s.phi_block)
		for list in s.phi_users { delete(list) }
		delete(s.phi_users)
		for list in s.block_phis { delete(list) }
		delete(s.block_phis)
		delete(s.repl)
	}

	nblocks := len(fn.blocks)
	inst_block := make([]Block_ID, len(fn.insts))
	defer delete(inst_block)
	for b in 0 ..< nblocks {
		for idx in fn.blocks[b].insts {
			inst_block[int(idx)] = Block_ID(b)
		}
	}

	// --- 1. Which allocas never escape? --------------------------------------
	s.var_of = make([]i32, len(fn.values))
	for &v in s.var_of {
		v = -1
	}
	candidate := make([]bool, len(fn.values))
	defer delete(candidate)
	for inst, i in fn.insts {
		if inst.kind != .Alloca || inst.result == INVALID_VALUE {
			continue
		}
		// Only entry allocas: one object per procedure, matching lowering.
		if inst_block[i] != Block_ID(0) {
			continue
		}
		if inst.size <= 0 || types.kind_of(tt, inst.type) != .Pointer {
			continue
		}
		candidate[int(inst.result)] = true
	}
	for inst, i in fn.insts {
		args := inst_args(fn, &fn.insts[i])
		for a, ai in args {
			// Block targets are stored as Value_ID(block) and can collide
			// numerically with alloca values.
			if is_block_operand(&fn.insts[i], ai) {
				continue
			}
			if int(a) >= len(candidate) || !candidate[int(a)] {
				continue
			}
			ok := ai == 0 && (inst.kind == .Load || inst.kind == .Store)
			if !ok {
				candidate[int(a)] = false
			}
		}
	}
	s.nvars = 0
	for c, v in candidate {
		if !c {
			continue
		}
		s.var_of[v] = i32(s.nvars)
		append(&s.alloca_of, Value_ID(v))
		append(&s.var_type, types.elem_of(tt, fn.values[v].type))
		s.nvars += 1
	}
	if s.nvars == 0 {
		return 0, changed
	}
	promoted = s.nvars

	// --- 2. Sealed-block state ----------------------------------------------
	s.current = make([]Value_ID, nblocks * s.nvars)
	for &v in s.current {
		v = INVALID_VALUE
	}
	s.sealed = make([]bool, nblocks)
	s.pending = make([]int, nblocks)
	for b in 0 ..< nblocks {
		s.pending[b] = len(fn.blocks[b].preds)
	}
	s.sealed[0] = true // the entry block has no predecessors
	s.incomplete = make([dynamic][dynamic]Value_ID, nblocks)
	s.block_phis = make([dynamic][dynamic]u32, nblocks)
	s.first_phi = len(fn.values)
	resize(&s.repl, len(fn.values))
	for &v in s.repl {
		v = INVALID_VALUE
	}

	rpo, rpo_num, reachable := compute_rpo(fn)
	defer delete(rpo)
	defer delete(rpo_num)
	defer delete(reachable)

	dead := make([]bool, len(fn.insts))
	defer delete(dead)

	// --- 3. Walk the blocks in RPO, sealing successors when ready ------------
	for b in rpo {
		for idx in fn.blocks[int(b)].insts {
			// No pointers into the function are held across m2r_read: it can
			// append new phi instructions and values, reallocating the arrays.
			ii := int(idx)
			kind := fn.insts[ii].kind
			#partial switch kind {
			case .Load:
				ptr := fn.operands[int(fn.insts[ii].args_start)]
				if int(ptr) < len(s.var_of) && s.var_of[int(ptr)] >= 0 {
					v := m2r_read(&s, int(s.var_of[int(ptr)]), b)
					s.repl[int(fn.insts[ii].result)] = v
					dead[ii] = true
				}
			case .Store:
				ptr := fn.operands[int(fn.insts[ii].args_start)]
				if int(ptr) < len(s.var_of) && s.var_of[int(ptr)] >= 0 {
					m2r_write(&s, int(s.var_of[int(ptr)]), b, fn.operands[int(fn.insts[ii].args_start) + 1])
					dead[ii] = true
				}
			}
		}
		for succ in fn.blocks[int(b)].succs {
			s.pending[int(succ)] -= 1
			if s.pending[int(succ)] == 0 {
				m2r_seal(&s, succ)
			}
		}
	}

	// --- 4. Rewrite uses and drop the promoted memory traffic -----------------
	for &inst in fn.insts {
		args := inst_args(fn, &inst)
		for a, ai in args {
			if is_block_operand(&inst, ai) {
				continue
			}
			args[ai] = m2r_resolve(s.repl[:], a)
		}
	}
	for a in s.alloca_of {
		def := fn.values[int(a)].inst
		if def != max(u32) {
			dead[int(def)] = true
		}
	}

	// Phis go at the top of their block, in creation order.
	for b in 0 ..< nblocks {
		if len(s.block_phis[b]) == 0 {
			continue
		}
		old := fn.blocks[b].insts
		merged := make([dynamic]u32, 0, len(old) + len(s.block_phis[b]))
		append(&merged, ..s.block_phis[b][:])
		append(&merged, ..old[:])
		delete(old)
		fn.blocks[b].insts = merged
	}

	keep := make([]bool, len(fn.insts))
	defer delete(keep)
	for &k in keep {
		k = true
	}
	for d, i in dead {
		if d {
			keep[i] = false
		}
	}
	compact_insts(fn, keep)
	return promoted, true
}
