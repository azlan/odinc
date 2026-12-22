package x64

import ir "../../ir"
import types "../../types"

// Cheap machine-level peepholes run after allocation and rewriting (M8.5).
//
// The selector already fuses a compare that directly feeds a branch, but after
// allocation there are still two kinds of waste this pass removes:
//
//   - a `Normalize` of a value that is already in canonical form (the same
//     sign/zero extension was just performed, or the type needs none);
//   - the boolean materialization of a compare (`Setcc`) followed by `Test` +
//     `Jcc` of the very same register: `Test` only re-derives flags that
//     `Setcc` never clobbered, so the branch can use the compare's own
//     condition.
//
// Every rewrite is local and conservative: a peephole only fires when the
// intervening instructions provably cannot have changed the facts it relies on.
// Only the linear-scan output is touched; the all-spilled reference stays
// byte-identical to M8.2.

@(private)
m_op_writes_flags :: proc(op: M_Op) -> bool {
	#partial switch op {
	case .Cmp, .UCmp, .Test, .Add, .Sub, .Adc, .Sbb, .IMul, .Div, .Rem, .And, .Or, .Xor, .Shl, .Shr, .Sar, .Neg, .Not, .Call, .Call_Indirect, .Helper_Call, .Rep_Zero, .Rep_Zero_Dyn, .Atomic_RMW, .Atomic_CAS:
		return true
	}
	return false
}

@(private)
kind_bit_width :: proc(k: types.Kind) -> int {
	#partial switch k {
	case .Bool, .U8, .I8:
		return 8
	case .U16, .I16, .F16:
		return 16
	case .U32, .I32:
		return 32
	}
	return 64
}

@(private)
kind_is_signed :: proc(k: types.Kind) -> bool {
	return k == .Int || k == .I8 || k == .I16 || k == .I32 || k == .I64
}

// Ext_Fact records that the value in a GP register is known to be the
// sign/zero extension of its low `width` bits.
@(private)
Ext_Fact :: struct {
	valid:  bool,
	width:  int,
	signed: bool,
}

@(private)
fact_from_kind :: proc(k: types.Kind) -> Ext_Fact {
	return Ext_Fact{valid = true, width = kind_bit_width(k), signed = kind_is_signed(k)}
}

@(private)
ra_allocatable_gp :: proc(r: Reg) -> bool {
	for a in GP_ALLOCATABLE {
		if a == r {
			return true
		}
	}
	return false
}

// Only allocatable registers keep facts: the encoder's scratch registers are
// rewritten implicitly by many instruction sequences.
@(private)
set_fact :: proc(facts: ^[16]Ext_Fact, r: Reg, f: Ext_Fact) {
	if ra_allocatable_gp(r) {
		facts[r] = f
	}
}

// ra_peephole_normalize removes Normalize instructions whose extension is
// already guaranteed by a preceding Ext/Normalize/Mov on the same register.
@(private)
ra_peephole_normalize :: proc(fn: ^M_Function, alloc: ^M_Alloc, tt: ^types.Table) {
	facts: [16]Ext_Fact
	old := fn.insts
	out := make([dynamic]M_Instr, 0, len(old))
	defer delete(old)
	for &inst in fn.insts {
		has_dst := inst.dst.kind == .GP
		dst_reg := Reg(inst.dst.id)
		#partial switch inst.op {
		case .Label:
			// A label starts a block that other predecessors can jump to:
			// facts established on the linear path before it do not hold.
			for &f in facts {
				f = Ext_Fact{}
			}
		case .Mov:
			if has_dst {
				if inst.a.kind == .GP {
					set_fact(&facts, dst_reg, facts[inst.a.id])
				} else {
					set_fact(&facts, dst_reg, Ext_Fact{})
				}
			}
		case .Ext:
			if has_dst {
				// enc_inst normalizes to the destination kind after the extend.
				set_fact(&facts, dst_reg, fact_from_kind(types.kind_of(tt, inst.type)))
			}
		case .Normalize:
			kind := types.kind_of(tt, inst.type)
			redundant := !ra_needs_normalize(kind)
			if !redundant && inst.a.kind == .GP && ra_allocatable_gp(Reg(inst.a.id)) {
				f := facts[inst.a.id]
				if f.valid && f.width >= kind_bit_width(kind) && f.signed == kind_is_signed(kind) {
					redundant = true
				}
			}
			if redundant {
				if has_dst && inst.a.kind == .GP && inst.dst.id == inst.a.id {
					alloc.peeps += 1
					continue
				}
				// The value itself is canonical; only the copy is still needed.
				inst.op = .Mov
				if has_dst {
					if inst.a.kind == .GP {
						set_fact(&facts, dst_reg, facts[inst.a.id])
					} else {
						set_fact(&facts, dst_reg, Ext_Fact{})
					}
				}
				append(&out, inst)
				continue
			}
			if has_dst {
				set_fact(&facts, dst_reg, fact_from_kind(kind))
			}
		case:
			if has_dst {
				set_fact(&facts, dst_reg, Ext_Fact{})
			}
			if inst.op == .Call || inst.op == .Call_Indirect || inst.op == .Helper_Call || inst.op == .Atomic_RMW || inst.op == .Atomic_CAS {
				for &f in facts {
					f = Ext_Fact{}
				}
			}
		}
		append(&out, inst)
	}
	fn.insts = out
}

// ra_peephole_cmp_jcc drops the `Test` between a materialized compare and its
// branch: `Cmp; Setcc d; ...; Test d; Jcc Ne` becomes
// `Cmp; Setcc d; ...; Jcc <pred>`, since Setcc does not modify flags.
@(private)
ra_peephole_cmp_jcc :: proc(fn: ^M_Function, alloc: ^M_Alloc) {
	remove := make([]bool, len(fn.insts))
	defer delete(remove)
	pending_valid := false
	pending_pred := ir.Cmp_Pred.Ne
	pending_dst := Reg.RAX
	i := 0
	for i < len(fn.insts) {
		inst := &fn.insts[i]
		if inst.op == .Label {
			// The flags at a label are not known: another predecessor may
			// reach it, so the compare that set them is not necessarily the
			// one that produced the materialized boolean.
			pending_valid = false
		}
		if inst.op == .Cmp && i + 1 < len(fn.insts) && fn.insts[i + 1].op == .Setcc {
			sc := &fn.insts[i + 1]
			if sc.dst.kind == .GP {
				pending_valid = true
				pending_pred = ir.Cmp_Pred(sc.op2)
				pending_dst = Reg(sc.dst.id)
			} else {
				pending_valid = false
			}
			i += 2
			continue
		}
		if inst.op == .Test && pending_valid && i + 1 < len(fn.insts) && fn.insts[i + 1].op == .Jcc && (fn.insts[i + 1].op2 == u8(ir.Cmp_Pred.Ne) || fn.insts[i + 1].op2 == u8(ir.Cmp_Pred.Eq)) && inst.a.kind == .GP && Reg(inst.a.id) == pending_dst {
			// The branch tests the materialized boolean for zero (Jcc Ne) or
			// against zero (Jcc Eq); both reduce to the compare's own
			// condition (inverted for Eq). M8.225: layout may invert the
			// branch, so both forms must match.
			remove[i] = true
			fn.insts[i + 1].op2 = u8(pending_pred) if fn.insts[i + 1].op2 == u8(ir.Cmp_Pred.Ne) else u8(invert_pred(pending_pred))
			alloc.peeps += 1
			pending_valid = false
			i += 2
			continue
		}
		if m_op_writes_flags(inst.op) {
			pending_valid = false
		}
		// Any write to the materialized boolean invalidates the pattern.
		if pending_valid && inst.dst.kind == .GP && Reg(inst.dst.id) == pending_dst {
			pending_valid = false
		}
		i += 1
	}
	old := fn.insts
	out := make([dynamic]M_Instr, 0, len(old))
	defer delete(old)
	for &inst, k in old {
		if remove[k] {
			continue
		}
		append(&out, inst)
	}
	fn.insts = out
}

// invert_pred returns the flag condition that is true exactly when `p` is not.
@(private)
invert_pred :: proc(p: ir.Cmp_Pred) -> ir.Cmp_Pred {
	switch p {
	case .Eq:  return .Ne
	case .Ne:  return .Eq
	case .Lt:  return .Ge
	case .Le:  return .Gt
	case .Gt:  return .Le
	case .Ge:  return .Lt
	case .Ult: return .Uge
	case .Ule: return .Ugt
	case .Ugt: return .Ule
	case .Uge: return .Ult
	}
	return .Ne
}

// ra_peephole_jmp_next removes control-flow instructions that carry no
// information:
//
//   - `Jmp L` immediately followed by `Label L` (fallthrough): the jump is
//     dropped;
//   - `Jcc L1; Jmp L2; Label L1`: the conditional is inverted to `Jcc !p L2`
//     and the unconditional jump is dropped (the fallthrough is L1 either
//     way).
//
// Both only look at adjacent instructions, so no other instruction can
// observe the removed branch.
@(private)
ra_peephole_jmp_next :: proc(fn: ^M_Function, alloc: ^M_Alloc) {
	remove := make([]bool, len(fn.insts))
	defer delete(remove)
	insts := fn.insts
	changed := false
	// next_label_after returns the index of the first label after `i` with id
	// `id`, or -1 if a non-label instruction comes first.
	next_label_after :: proc(insts: []M_Instr, i: int, id: i64) -> int {
		for j := i + 1; j < len(insts); j += 1 {
			if insts[j].op != .Label {
				return -1
			}
			if insts[j].imm == id {
				return j
			}
		}
		return -1
	}
	for i in 0 ..< len(insts) {
		if insts[i].op == .Jmp && next_label_after(insts[:], i, insts[i].imm) >= 0 {
			remove[i] = true
			alloc.peeps += 1
			changed = true
			continue
		}
		if insts[i].op == .Jcc && i + 1 < len(insts) && insts[i + 1].op == .Jmp && next_label_after(insts[:], i + 1, insts[i].imm) >= 0 {
			insts[i].op2 = u8(invert_pred(ir.Cmp_Pred(insts[i].op2)))
			insts[i].imm = insts[i + 1].imm
			remove[i + 1] = true
			alloc.peeps += 1
			changed = true
		}
	}
	if !changed {
		return
	}
	old := fn.insts
	out := make([dynamic]M_Instr, 0, len(old))
	defer delete(old)
	for &inst, k in old {
		if remove[k] {
			continue
		}
		append(&out, inst)
	}
	fn.insts = out
}

// ra_peephole_fold_addr folds an address materialization into the load that
// consumes it. After allocation the common shape is
//
//	mov R, S        (or lea R, S + k)
//	load R, R
//
// where the load overwrites the address register: reading S (at S + k) instead
// leaves every register holding exactly what it held before, so the first
// instruction is pure waste. Only adjacent instructions are considered, and
// only when the load's destination is the address register itself.
@(private)
ra_peephole_fold_addr :: proc(fn: ^M_Function, alloc: ^M_Alloc) {
	remove := make([]bool, len(fn.insts))
	defer delete(remove)
	changed := false
	for i in 0 ..< len(fn.insts) {
		self := &fn.insts[i]
		if self.par == 0 && self.op == .Mov && (self.dst.kind == .GP || self.dst.kind == .XMM) && self.dst.kind == self.a.kind && self.dst.id == self.a.id && self.dst.word == self.a.word {
			// A move of a register onto itself.
			remove[i] = true
			alloc.peeps += 1
			changed = true
			continue
		}
		if i == 0 {
			continue
		}
		cur := &fn.insts[i]
		if cur.op != .Load || cur.a.kind != .GP || cur.dst.kind != .GP || cur.a.id != cur.dst.id {
			continue
		}
		if cur.a.word != 0 || cur.dst.word != 0 {
			continue
		}
		prev := &fn.insts[i - 1]
		if prev.par != 0 || prev.dst.kind != .GP || prev.dst.id != cur.a.id {
			continue
		}
		#partial switch prev.op {
		case .Mov:
			if prev.a.kind == .GP && prev.a.id == prev.dst.id {
				continue
			}
			cur.a = prev.a
		case .Lea:
			if prev.a.kind == .GP && prev.a.id == prev.dst.id && prev.imm == 0 {
				continue
			}
			cur.a = prev.a
			cur.imm += prev.imm
		case:
			continue
		}
		remove[i - 1] = true
		alloc.peeps += 1
		changed = true
	}
	if !changed {
		return
	}
	old := fn.insts
	out := make([dynamic]M_Instr, 0, len(old))
	defer delete(old)
	for &inst, k in old {
		if remove[k] {
			continue
		}
		append(&out, inst)
	}
	fn.insts = out
}

// ra_peephole_shift_imm turns a shift whose count register was just loaded
// with a constant into the immediate form. The count move is kept (its
// register still holds the constant for any later use); only the shift's
// encoding changes, and the width clamp around a runtime count disappears.
@(private)
ra_peephole_shift_imm :: proc(fn: ^M_Function, alloc: ^M_Alloc) {
	for i in 1 ..< len(fn.insts) {
		inst := &fn.insts[i]
		#partial switch inst.op {
		case .Shl, .Shr, .Sar:
		case:
			continue
		}
		if inst.b.kind != .GP || inst.b.word != 0 {
			continue
		}
		prev := &fn.insts[i - 1]
		if prev.op == .Mov_Imm && prev.dst.kind == .GP && prev.dst.id == inst.b.id {
			inst.b = m_imm(prev.imm)
			alloc.peeps += 1
		}
	}
}

// ra_peepholes runs the post-allocation cleanups on the rewritten MIR.
@(private)
ra_peepholes :: proc(fn: ^M_Function, alloc: ^M_Alloc, tt: ^types.Table) {
	if tt != nil {
		ra_peephole_normalize(fn, alloc, tt)
	}
	ra_peephole_cmp_jcc(fn, alloc)
	ra_peephole_jmp_next(fn, alloc)
	ra_peephole_fold_addr(fn, alloc)
	ra_peephole_shift_imm(fn, alloc)
}
