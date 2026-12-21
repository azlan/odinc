package ir

import "../types"
import "core:math"

// Cheap simplification passes for the SSA IR, from docs/qbe_backend_design.md
// section 5: constant folding and propagation, copy propagation, dead code
// elimination and block cleanup. Each pass is a linear sweep over the flat
// instruction array plus block lists, and every transformation is validated by
// the verifier in test/debug runs (see run_passes).

// --- Constant folding -------------------------------------------------------

@(private)
const_int_of :: proc(fn: ^Function, v: Value_ID) -> (value: u64, ok: bool) {
	if int(v) >= len(fn.values) {
		return 0, false
	}
	def := fn.values[int(v)].inst
	if def == max(u32) || int(def) >= len(fn.insts) {
		return 0, false
	}
	inst := &fn.insts[int(def)]
	if inst.kind != .Const_Int {
		return 0, false
	}
	return inst.int_value, true
}

@(private)
const_float_of :: proc(fn: ^Function, v: Value_ID) -> (value: f64, ok: bool) {
	if int(v) >= len(fn.values) {
		return 0, false
	}
	def := fn.values[int(v)].inst
	if def == max(u32) || int(def) >= len(fn.insts) {
		return 0, false
	}
	inst := &fn.insts[int(def)]
	if inst.kind != .Const_Float {
		return 0, false
	}
	return inst.float_value, true
}

@(private)
to_const_int :: proc(inst: ^Inst, value: u64) {
	inst.kind = .Const_Int
	inst.op = 0
	inst.args_len = 0
	inst.int_value = value
}

@(private)
to_const_float :: proc(inst: ^Inst, value: f64) {
	inst.kind = .Const_Float
	inst.op = 0
	inst.args_len = 0
	inst.float_value = value
}

@(private)
round_to_type :: proc(tt: ^types.Table, type_id: types.ID, v: f64) -> f64 {
	if types.kind_of(tt, type_id) == .F32 {
		return f64(f32(v))
	}
	return v
}

@(private)
fold_int_bin :: proc(tt: ^types.Table, type_id: types.ID, kind: Inst_Kind, a, b: u64) -> (u64, bool) {
	#partial switch kind {
	case .Add:
		return a + b, true
	case .Sub:
		return a - b, true
	case .Mul:
		return a * b, true
	case .And:
		return a & b, true
	case .Or:
		return a | b, true
	case .Xor:
		return a ~ b, true
	case .Shl, .Shr, .Sar:
		// Odin defines shifts by a count at or above the operand width: the
		// result is zero (or the sign fill for an arithmetic shift). The
		// backend implements exactly this, so the fold must too - masking
		// the count would disagree with the emitted code.
		bits := u64(types.size_of(tt, type_id) * 8)
		if b >= bits {
			if kind == .Sar {
				return u64(i64(a) >> 63), true
			}
			return 0, true
		}
		#partial switch kind {
		case .Shl: return a << b, true
		case .Shr: return a >> b, true
		case .Sar: return u64(i64(a) >> b), true
		}
	}
	return 0, false
}

@(private)
cmp_int :: proc(pred: Cmp_Pred, a, b: u64) -> bool {
	#partial switch pred {
	case .Eq:
		return a == b
	case .Ne:
		return a != b
	case .Lt:
		return i64(a) < i64(b)
	case .Le:
		return i64(a) <= i64(b)
	case .Gt:
		return i64(a) > i64(b)
	case .Ge:
		return i64(a) >= i64(b)
	case .Ult:
		return a < b
	case .Ule:
		return a <= b
	case .Ugt:
		return a > b
	case .Uge:
		return a >= b
	}
	return false
}

@(private)
cmp_float :: proc(pred: Cmp_Pred, a, b: f64) -> bool {
	#partial switch pred {
	case .Eq:
		return a == b
	case .Ne:
		return a != b
	case .Lt:
		return a < b
	case .Le:
		return a <= b
	case .Gt:
		return a > b
	case .Ge:
		return a >= b
	}
	return false
}

// fold_inst replaces an instruction whose operands are all constants with a
// constant of the same result value. Returns true when it folded.
@(private)
fold_inst :: proc(fn: ^Function, tt: ^types.Table, inst: ^Inst) -> bool {
	args := inst_args(fn, inst)
	#partial switch inst.kind {
	case .Add, .Sub, .Mul, .And, .Or, .Xor, .Shl, .Shr, .Sar:
		a, aok := const_int_of(fn, args[0])
		b, bok := const_int_of(fn, args[1])
		if !aok || !bok {
			return false
		}
		val, ok := fold_int_bin(tt, inst.type, inst.kind, a, b)
		if !ok {
			return false
		}
		to_const_int(inst, normalize_int_bits(types.kind_of(tt, inst.type), val))
		return true
	case .Neg:
		a, aok := const_int_of(fn, args[0])
		if !aok {
			return false
		}
		to_const_int(inst, normalize_int_bits(types.kind_of(tt, inst.type), 0 - a))
		return true
	case .Not:
		a, aok := const_int_of(fn, args[0])
		if !aok {
			return false
		}
		to_const_int(inst, normalize_int_bits(types.kind_of(tt, inst.type), ~a))
		return true
	case .ICmp:
		a, aok := const_int_of(fn, args[0])
		b, bok := const_int_of(fn, args[1])
		if !aok || !bok {
			return false
		}
		to_const_int(inst, cmp_int(Cmp_Pred(inst.op), a, b) ? 1 : 0)
		return true
	case .FAdd, .FSub, .FMul, .FDiv:
		a, aok := const_float_of(fn, args[0])
		b, bok := const_float_of(fn, args[1])
		if !aok || !bok {
			return false
		}
		val: f64
		#partial switch inst.kind {
		case .FAdd:
			val = a + b
		case .FSub:
			val = a - b
		case .FMul:
			val = a * b
		case .FDiv:
			val = a / b
		case:
			return false
		}
		to_const_float(inst, round_to_type(tt, inst.type, val))
		return true
	case .FNeg:
		a, aok := const_float_of(fn, args[0])
		if !aok {
			return false
		}
		to_const_float(inst, -a)
		return true
	case .Sqrt:
		a, aok := const_float_of(fn, args[0])
		if !aok {
			return false
		}
		to_const_float(inst, round_to_type(tt, inst.type, math.sqrt(a)))
		return true
	case .FCmp:
		a, aok := const_float_of(fn, args[0])
		b, bok := const_float_of(fn, args[1])
		if !aok || !bok || a != a || b != b {
			return false // NaN compares have architecture-specific unordered semantics
		}
		to_const_int(inst, cmp_float(Cmp_Pred(inst.op), a, b) ? 1 : 0)
		return true
	case .Ext:
		v, ok := const_int_of(fn, args[0])
		if !ok {
			return false
		}
		k := types.kind_of(tt, inst.type)
		if inst.op & 1 != 0 {
			// Signed: the source is already sign-extended to 64 bits.
			to_const_int(inst, normalize_int_bits(k, v))
		} else {
			sz := types.size_of(tt, fn.values[int(args[0])].type)
			mask := sz >= 8 ? ~u64(0) : (u64(1) << u64(8 * sz)) - 1
			to_const_int(inst, normalize_int_bits(k, v & mask))
		}
		return true
	case .Trunc:
		v, ok := const_int_of(fn, args[0])
		if !ok {
			return false
		}
		to_const_int(inst, normalize_int_bits(types.kind_of(tt, inst.type), v))
		return true
	case .Bitcast:
		src_cls := value_class(tt, fn.values[int(args[0])].type)
		dst_cls := value_class(tt, inst.type)
		if src_cls == .Float {
			f, ok := const_float_of(fn, args[0])
			if !ok {
				return false
			}
			if dst_cls == .Float {
				to_const_float(inst, round_to_type(tt, inst.type, f))
			} else if types.size_of(tt, inst.type) == 4 {
				to_const_int(inst, u64(transmute(u32)f32(f)))
			} else {
				to_const_int(inst, transmute(u64)f)
			}
			return true
		}
		v, ok := const_int_of(fn, args[0])
		if !ok {
			return false
		}
		if dst_cls == .Float {
			if types.size_of(tt, inst.type) == 4 {
				to_const_float(inst, f64(transmute(f32)u32(v)))
			} else {
				to_const_float(inst, transmute(f64)v)
			}
			return true
		}
		to_const_int(inst, normalize_int_bits(types.kind_of(tt, inst.type), v))
		return true
	case .SIToFP:
		v, ok := const_int_of(fn, args[0])
		if !ok {
			return false
		}
		to_const_float(inst, round_to_type(tt, inst.type, f64(i64(v))))
		return true
	case .UIToFP:
		v, ok := const_int_of(fn, args[0])
		if !ok {
			return false
		}
		to_const_float(inst, round_to_type(tt, inst.type, f64(v)))
		return true
	case .FPToSI:
		f, ok := const_float_of(fn, args[0])
		if !ok || f != f || f < -9.223_372_036_854_775e18 || f >= 9.223_372_036_854_775e18 {
			return false
		}
		to_const_int(inst, normalize_int_bits(types.kind_of(tt, inst.type), u64(i64(f))))
		return true
	case .FPToUI:
		f, ok := const_float_of(fn, args[0])
		if !ok || f != f || f < 0 || f >= 1.844_674_407_370_955_2e19 {
			return false
		}
		to_const_int(inst, normalize_int_bits(types.kind_of(tt, inst.type), u64(f)))
		return true
	case .FPExt:
		f, ok := const_float_of(fn, args[0])
		if !ok {
			return false
		}
		to_const_float(inst, f)
		return true
	case .FPTrunc:
		f, ok := const_float_of(fn, args[0])
		if !ok {
			return false
		}
		if types.kind_of(tt, inst.type) == .F16 {
			// A half is carried as its raw bit pattern in an integer word:
			// a Const_Float of f16 type is not a valid IR value.
			to_const_int(inst, u64(types.f64_to_f16_bits(f)))
			return true
		}
		to_const_float(inst, round_to_type(tt, inst.type, f))
		return true
	case .Select:
		c, ok := const_int_of(fn, args[0])
		if !ok {
			return false
		}
		fn.operands[int(inst.args_start)] = c != 0 ? args[1] : args[2]
		inst.args_len = 1
		inst.kind = .Copy
		return true
	case .Copy:
		if v, ok := const_int_of(fn, args[0]); ok {
			to_const_int(inst, v)
			return true
		}
		if v, ok := const_float_of(fn, args[0]); ok {
			to_const_float(inst, v)
			return true
		}
	}
	return false
}

// fold_constants folds every instruction with constant operands. Returns the
// number of instructions folded.
fold_constants :: proc(fn: ^Function, tt: ^types.Table) -> int {
	folded := 0
	for &inst in fn.insts {
		if fold_inst(fn, tt, &inst) {
			folded += 1
		}
	}
	return folded
}

// --- Copy propagation -------------------------------------------------------

@(private)
uf_find :: proc(parent: []Value_ID, v: Value_ID) -> Value_ID {
	root := v
	for parent[int(root)] != root {
		root = parent[int(root)]
	}
	cur := v
	for cur != root {
		next := parent[int(cur)]
		parent[int(cur)] = root
		cur = next
	}
	return root
}

// copy_prop unifies Copy results and trivial Phi results (one distinct
// incoming value, ignoring self references) with their source, rewrites all
// operands to the representative and drops the dead copies/phis. Returns the
// number of values unified.
copy_prop :: proc(fn: ^Function) -> int {
	parent := make([]Value_ID, len(fn.values))
	defer delete(parent)
	for &p, i in parent {
		p = Value_ID(i)
	}
	unified := 0
	for &inst in fn.insts {
		#partial switch inst.kind {
		case .Copy:
			args := inst_args(fn, &inst)
			if fn.values[int(inst.result)].type != fn.values[int(args[0])].type {
				// A retagging copy (an aggregate address consumed as the
				// aggregate itself): the operand's type must not replace
				// the result's, or the by-value type is lost.
				continue
			}
			src := uf_find(parent, args[0])
			res := uf_find(parent, inst.result)
			if src != res {
				parent[int(res)] = src
				unified += 1
			}
		case .Phi:
			args := inst_args(fn, &inst)
			res := uf_find(parent, inst.result)
			same := INVALID_VALUE
			trivial := true
			for a in args {
				x := uf_find(parent, a)
				if x == res {
					continue // self reference
				}
				if same == INVALID_VALUE {
					same = x
				} else if x != same {
					trivial = false
					break
				}
			}
			if trivial && same != INVALID_VALUE {
				parent[int(res)] = same
				unified += 1
			}
		}
	}
	if unified == 0 {
		return 0
	}
	for &inst in fn.insts {
		args := inst_args(fn, &inst)
		for a, ai in args {
			if is_block_operand(&inst, ai) {
				continue
			}
			args[ai] = uf_find(parent, a)
		}
	}
	keep := make([]bool, len(fn.insts))
	defer delete(keep)
	for &inst, i in fn.insts {
		keep[i] = true
		#partial switch inst.kind {
		case .Copy, .Phi:
			if inst.result != INVALID_VALUE && uf_find(parent, inst.result) != inst.result {
				keep[i] = false
			}
		}
	}
	compact_insts(fn, keep)
	return unified
}

// --- Value numbering ----------------------------------------------------------

// Cse_Key identifies a pure instruction by everything that determines its
// result: kind, type, sub-opcode and operands (canonicalized through the
// replacement map before lookup).
@(private)
Cse_Key :: struct {
	kind: Inst_Kind,
	type: types.ID,
	op:   u8,
	n:    u8,
	// Pointer arithmetic carries its stride/offset in size/align, and they
	// are part of the identity of the instruction.
	size:  i64,
	align: i64,
	args:  [3]Value_ID,
}

// cse_key classifies an instruction as CSE-able. Memory operations, phis,
// allocas and calls are excluded: two loads may observe different memory and
// two allocas are distinct objects.
@(private)
cse_key :: proc(fn: ^Function, inst: ^Inst) -> (Cse_Key, bool) {
	#partial switch inst.kind {
	case .Add, .Sub, .Mul, .SDiv, .UDiv, .SRem, .URem, .And, .Or, .Xor, .Shl, .Shr,
	     .Sar, .Neg, .Not, .FAdd, .FSub, .FMul, .FDiv, .FNeg, .Sqrt, .ICmp, .FCmp,
	     .Ext, .Trunc, .Bitcast, .SIToFP, .UIToFP, .FPToSI, .FPToUI, .FPExt, .FPTrunc,
	     .Field_Ptr, .Elem_Ptr, .Pair_Lo, .Pair_Hi, .Make_Pair, .Select:
	case:
		return {}, false
	}
	k := Cse_Key{kind = inst.kind, type = inst.type, op = inst.op, size = inst.size, align = inst.align}
	args := inst_args(fn, inst)
	if len(args) > 3 {
		return {}, false
	}
	k.n = u8(len(args))
	for a, i in args {
		k.args[i] = a
	}
	return k, true
}

// apply_uf_rewrite rewrites every operand to its representative and drops the
// pure instructions whose results were replaced.
@(private)
apply_uf_rewrite :: proc(fn: ^Function, parent: []Value_ID) {
	for &inst in fn.insts {
		args := inst_args(fn, &inst)
		for a, ai in args {
			if is_block_operand(&inst, ai) {
				continue
			}
			args[ai] = uf_find(parent, a)
		}
	}
	keep := make([]bool, len(fn.insts))
	defer delete(keep)
	for &inst, i in fn.insts {
		keep[i] = true
		if inst.result == INVALID_VALUE || is_dce_root(inst.kind) {
			continue
		}
		if uf_find(parent, inst.result) != inst.result {
			keep[i] = false
		}
	}
	compact_insts(fn, keep)
}

// --- Store-to-load forwarding -----------------------------------------------

// store_load_forward replaces a load by the value of an earlier store to the
// very same address in the same block, when no other memory write (store,
// blit, zero, call) can have happened in between. Endian types are skipped
// (the load would byte-swap).
store_load_forward :: proc(fn: ^Function, tt: ^types.Table) -> int {
	parent := make([]Value_ID, len(fn.values))
	defer delete(parent)
	for &p, i in parent {
		p = Value_ID(i)
	}
	forwarded := 0
	for &blk in fn.blocks {
		addr := INVALID_VALUE
		val := INVALID_VALUE
		valid := false
		for inst_idx in blk.insts {
			inst := &fn.insts[int(inst_idx)]
			#partial switch inst.kind {
			case .Store:
				args := inst_args(fn, inst)
				addr = uf_find(parent, args[0])
				val = uf_find(parent, args[1])
				valid = true
			case .Load:
				if !valid || inst.result == INVALID_VALUE {
					continue
				}
				args := inst_args(fn, inst)
				if uf_find(parent, args[0]) != addr {
					continue
				}
				if fn.values[int(inst.result)].type != fn.values[int(val)].type {
					continue
				}
				if types.info_of(tt, inst.type).endian != 0 {
					continue
				}
				parent[int(inst.result)] = val
				forwarded += 1
			case .Blit, .Mem_Zero, .Mem_Copy_Dyn, .Mem_Zero_Dyn, .Call, .Syscall, .Atomic_Load, .Atomic_Store, .Atomic_RMW, .Atomic_CAS, .Atomic_Fence, .Cpuid, .Xgetbv, .Debug_Trap:
				valid = false
			}
		}
	}
	if forwarded == 0 {
		return 0
	}
	apply_uf_rewrite(fn, parent)
	return forwarded
}

// --- Dead code elimination --------------------------------------------------

@(private)
is_dce_root :: proc(kind: Inst_Kind) -> bool {
	if is_terminator(kind) {
		return true
	}
	#partial switch kind {
	case .Store, .Blit, .Mem_Zero, .Mem_Copy_Dyn, .Mem_Zero_Dyn, .Call, .Syscall, .Atomic_Store, .Atomic_RMW, .Atomic_CAS, .Atomic_Fence, .Cpuid, .Xgetbv, .Debug_Trap:
		return true
	}
	return false
}

// dce removes pure instructions whose results are unused, walking backwards
// from side-effecting roots and terminators. Returns the number of
// instructions removed.
dce :: proc(fn: ^Function) -> int {
	live := make([]bool, len(fn.insts))
	defer delete(live)
	work: [dynamic]Value_ID
	defer delete(work)
	for &inst, i in fn.insts {
		if !is_dce_root(inst.kind) {
			continue
		}
		live[i] = true
		args := inst_args(fn, &inst)
		for a, ai in args {
			if !is_block_operand(&inst, ai) {
				append(&work, a)
			}
		}
	}
	for len(work) > 0 {
		v := pop(&work)
		if int(v) >= len(fn.values) {
			continue
		}
		def := fn.values[int(v)].inst
		if def == max(u32) || int(def) >= len(fn.insts) || live[int(def)] {
			continue
		}
		live[int(def)] = true
		for a in inst_args(fn, &fn.insts[int(def)]) {
			append(&work, a)
		}
	}
	removed := 0
	for l in live {
		if !l {
			removed += 1
		}
	}
	if removed > 0 {
		compact_insts(fn, live)
	}
	return removed
}

// --- Block cleanup ----------------------------------------------------------

// edge_occurrence returns the index in `list` of the `which`-th entry equal to
// `target` (0-based), or -1.
@(private)
edge_occurrence :: proc(list: []Block_ID, target: Block_ID, which: int) -> int {
	occ := 0
	for x, i in list {
		if x != target {
			continue
		}
		if occ == which {
			return i
		}
		occ += 1
	}
	return -1
}

// remove_terminator_edge removes the `which`-th edge from `from` to `to`,
// keeping preds/succs and the target's phi incoming lists in sync.
@(private)
remove_terminator_edge :: proc(fn: ^Function, from, to: Block_ID, which: int) -> bool {
	pi := edge_occurrence(fn.blocks[int(to)].preds[:], from, which)
	si := edge_occurrence(fn.blocks[int(from)].succs[:], to, which)
	if pi < 0 || si < 0 {
		return false
	}
	ordered_remove(&fn.blocks[int(to)].preds, pi)
	ordered_remove(&fn.blocks[int(from)].succs, si)
	// Rebuild every phi of the target without the `which`-th incoming from
	// `from`. The incoming entry is located by predecessor identity, not by
	// `pi`: a phi's incoming order is supposed to mirror the preds list, but
	// matching by identity keeps a malformed order from silently dropping the
	// wrong value (the verifier rejects such phis, production does not).
	for idx in fn.blocks[int(to)].insts {
		inst := &fn.insts[int(idx)]
		if inst.kind != .Phi {
			continue
		}
		args := inst_args(fn, inst)
		preds := inst_phi_preds(fn, inst)
		drop := edge_occurrence(preds, from, which)
		if drop < 0 {
			continue
		}
		start := u32(len(fn.operands))
		pred_start := u32(len(fn.phi_preds))
		for a, i in args {
			if i == drop {
				continue
			}
			append(&fn.operands, a)
			append(&fn.phi_preds, preds[i])
		}
		inst.args_start = start
		inst.preds_start = pred_start
		inst.args_len -= 1
	}
	return true
}

// simplify_terminators turns Cond_Br into Br when the condition is a constant
// or both targets are the same, removing the dead edge (and its phi incoming).
@(private)
simplify_terminators :: proc(fn: ^Function) -> bool {
	changed := false
	for b in 0 ..< len(fn.blocks) {
		if len(fn.blocks[b].insts) == 0 {
			continue
		}
		term := &fn.insts[int(fn.blocks[b].insts[len(fn.blocks[b].insts) - 1])]
		if term.kind != .Cond_Br {
			continue
		}
		args := inst_args(fn, term)
		if len(args) != 3 {
			continue
		}
		target := Block_ID(args[1])
		remove := -1 // which edge to drop: 0 = then, 1 = else
		if v, ok := const_int_of(fn, args[0]); ok {
			if v == 0 {
				target = Block_ID(args[2])
				remove = 0
			} else {
				remove = 1
			}
		} else if args[1] == args[2] {
			remove = 1
		}
		if remove < 0 {
			continue
		}
		removed_target := Block_ID(args[1 + remove])
		occ := args[1] == args[2] && remove == 1 ? 1 : 0
		remove_terminator_edge(fn, Block_ID(b), removed_target, occ)
		term.kind = .Br
		term.args_len = 1
		fn.operands[int(term.args_start)] = Value_ID(target)
		changed = true
	}
	return changed
}

// merge_blocks splices a block into its only predecessor when that predecessor
// has no other successor. Phis of the merged block must be gone already (copy
// propagation removes single-incoming phis). Returns the number of merges.
@(private)
merge_blocks :: proc(fn: ^Function) -> int {
	merged := 0
	for b in 1 ..< len(fn.blocks) {
		blk := &fn.blocks[b]
		if len(blk.preds) != 1 {
			continue
		}
		p := blk.preds[0]
		if int(p) == b {
			continue
		}
		pb := &fn.blocks[int(p)]
		if len(pb.succs) != 1 || pb.succs[0] != Block_ID(b) || len(pb.insts) == 0 {
			continue
		}
		term := &fn.insts[int(pb.insts[len(pb.insts) - 1])]
		if term.kind != .Br {
			continue
		}
		if len(blk.insts) > 0 && fn.insts[int(blk.insts[0])].kind == .Phi {
			continue
		}
		// Drop the predecessor's terminator and take over the block's body.
		resize(&pb.insts, len(pb.insts) - 1)
		append(&pb.insts, ..blk.insts[:])
		// Bypass the merged block on every successor edge.
		for s in blk.succs {
			sb := &fn.blocks[int(s)]
			for &x in sb.preds {
				if x == Block_ID(b) {
					x = p
				}
			}
			for idx in sb.insts {
				inst := &fn.insts[int(idx)]
				if inst.kind != .Phi {
					continue
				}
				for &pp in inst_phi_preds(fn, inst) {
					if pp == Block_ID(b) {
						pp = p
					}
				}
			}
		}
		clear(&pb.succs)
		append(&pb.succs, ..blk.succs[:])
		clear(&blk.preds)
		clear(&blk.succs)
		merged += 1
	}
	return merged
}

// block_cleanup simplifies terminators, merges straight-line blocks and drops
// unreachable blocks. Returns true when the CFG changed.
block_cleanup :: proc(fn: ^Function) -> bool {
	changed := simplify_terminators(fn)
	if merge_blocks(fn) > 0 {
		changed = true
	}
	if remove_unreachable_blocks(fn) {
		changed = true
	}
	return changed
}

// Global value numbering over the dominator tree.
//
// A scoped hash table carries value numbers from a block into the blocks it
// dominates: an expression repeated in a dominated block is replaced by the
// first one. The scope is undone on the way out so sibling branches never see
// each other's values.

@(private)
Dom_Set :: struct {
	bits:  []u64,
	words: int,
}

@(private)
dom_has :: proc(d: Dom_Set, b, x: int) -> bool {
	return d.bits[b * d.words + x / 64] & (u64(1) << u64(x % 64)) != 0
}

@(private)
dom_set :: proc(d: Dom_Set, b, x: int) {
	d.bits[b * d.words + x / 64] |= u64(1) << u64(x % 64)
}

// compute_immediate_dominators returns the immediate dominator of every block
// (-1 for the entry).
@(private)
compute_immediate_dominators :: proc(fn: ^Function) -> []int {
	n := len(fn.blocks)
	words := (n + 63) / 64
	bits := make([]u64, n * words)
	d := Dom_Set{bits = bits, words = words}
	for b in 0 ..< n {
		for w in 0 ..< words {
			bits[b * words + w] = ~u64(0)
		}
	}
	dom_set(d, 0, 0)
	for changed := true; changed; {
		changed = false
		for b in 1 ..< n {
			acc := make([]u64, words)
			defer delete(acc)
			for w in 0 ..< words {
				acc[w] = ~u64(0)
			}
			has_pred := false
			for p in fn.blocks[b].preds {
				has_pred = true
				for w in 0 ..< words {
					acc[w] &= bits[int(p) * words + w]
				}
			}
			if !has_pred {
				// Unreachable block: only itself, so it never joins the
				// dominator tree of the entry.
				for w in 0 ..< words {
					acc[w] = 0
				}
			}
			acc[b / 64] |= u64(1) << u64(b % 64)
			for w in 0 ..< words {
				if bits[b * words + w] != acc[w] {
					bits[b * words + w] = acc[w]
					changed = true
				}
			}
		}
	}
	// Immediate dominator: the dominator with the largest dominator set.
	idom := make([]int, n)
	depth := make([]int, n)
	for b in 0 ..< n {
		cnt := 0
		for x in 0 ..< n {
			if dom_has(d, b, x) {
				cnt += 1
			}
		}
		depth[b] = cnt
	}
	idom[0] = -1
	for b in 1 ..< n {
		best := -1
		for x in 0 ..< n {
			if x == b || !dom_has(d, b, x) {
				continue
			}
			if best < 0 || depth[x] > depth[best] {
				best = x
			}
		}
		idom[b] = best
	}
	delete(bits)
	return idom
}

@(private)
gvn_block :: proc(fn: ^Function, block: int, idom: []int, seen: ^map[Cse_Key]Value_ID, parent: []Value_ID, unified: ^int) {
	inserted := make([dynamic]Cse_Key)
	defer delete(inserted)
	for inst_idx in fn.blocks[block].insts {
		inst := &fn.insts[int(inst_idx)]
		if inst.result == INVALID_VALUE {
			continue
		}
		key, ok := cse_key(fn, inst)
		if !ok {
			continue
		}
		for i in 0 ..< int(key.n) {
			key.args[i] = uf_find(parent, key.args[i])
		}
		res := uf_find(parent, inst.result)
		if prev, has := seen[key]; has {
			prev_root := uf_find(parent, prev)
			if res != prev_root {
				parent[int(res)] = prev_root
				unified^ += 1
			}
		} else {
			seen[key] = res
			append(&inserted, key)
		}
	}
	for c in 1 ..< len(fn.blocks) {
		if idom[c] == block {
			gvn_block(fn, c, idom, seen, parent, unified)
		}
	}
	// Undo this block's insertions: siblings must not see them.
	for k in inserted {
		delete_key(seen, k)
	}
}

// gvn performs dominator-scoped global value numbering. Returns the number of
// unified values.
gvn :: proc(fn: ^Function) -> int {
	if len(fn.blocks) == 0 {
		return 0
	}
	idom := compute_immediate_dominators(fn)
	defer delete(idom)
	parent := make([]Value_ID, len(fn.values))
	defer delete(parent)
	for &p, i in parent {
		p = Value_ID(i)
	}
	seen := make(map[Cse_Key]Value_ID)
	defer delete(seen)
	unified := 0
	gvn_block(fn, 0, idom, &seen, parent, &unified)
	if unified == 0 {
		return 0
	}
	apply_uf_rewrite(fn, parent)
	return unified
}
