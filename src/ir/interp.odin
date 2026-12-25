package ir

import "../checked"
import "../types"
import "core:fmt"
import "core:math"

// A tiny IR interpreter for the M8.1 subset.
//
// It executes lowered IR directly - walking the SSA form with u64/f64 register
// values and a flat byte-addressed memory - so lowering can be validated
// against the direct emitter's observable behavior before any codegen from the
// IR exists. It is a test/debugging tool, not part of the compiler pipeline.
//
// Supported: Int/Float scalar values, integer and float arithmetic,
// comparisons, scalar conversions, alloca/load/store (16-byte SIMD values as
// two machine words, with lane-wise Vec128 arithmetic, shuffles, compares,
// selects and reductions), field/element pointers, br/cond_br/ret/phi, and
// direct calls (including recursion).

Reg :: struct {
	class: Val_Class,
	i:     u64, // Int value, or low word of Pair_Int, or Mem address
	i2:    u64, // high word of Pair_Int
	f:     f64, // Float value, or first component of Pair_Float
	f2:    f64, // second component of Pair_Float
}

Interp :: struct {
	m:            ^Lower_Module,
	memory:       []u8,
	global_addrs: []u64,
	stack_base:   u64,
	stack_top:    u64,
	stack_limit:  u64,
	// String literal bytes live in a pool after the stack area so repeated
	// evaluation (e.g. inside a loop) does not consume stack space.
	str_cache:    map[string]u64,
	const_top:    u64,
	const_limit:  u64,
	// Heap arena for mmap syscalls (c_va_start's fabricated va_list block):
	// allocated upward from the end of the constant area and never reused.
	heap_top:     u64,
	heap_limit:   u64,
	steps:        u64,
	max_steps:    u64,
	call_depth:   int,
	// Fake frame pointer of the current call: each call pushes a 16-byte
	// record [caller frame][return address] so frame_address / return_address
	// walk a chain like the real rbp one.
	frame:        u64,
	err_buf:      [256]u8,
	err:          string, // aliases err_buf when set
}

Interp_Result :: struct {
	ok:    bool,
	value: u64,
	err:   string,
}

INTERP_STACK_SIZE :: 1 << 20
INTERP_CONST_SIZE :: 1 << 20
INTERP_HEAP_SIZE :: 1 << 20
INTERP_GLOBAL_BASE :: u64(0x1000)
INTERP_MAX_CALL_DEPTH :: 4096
INTERP_DEFAULT_STEPS :: 10_000_000

interp_init :: proc(it: ^Interp, m: ^Lower_Module) {
	it.m = m
	it.max_steps = INTERP_DEFAULT_STEPS
	it.steps = it.max_steps
	tt := m.tt
	n := len(m.program.globals)
	it.global_addrs = make([]u64, n)
	cursor := INTERP_GLOBAL_BASE
	for &g, i in m.program.globals {
		align := u64(types.align_of(tt, g.type))
		if align < 8 {
			align = 8
		}
		cursor = align_up_u64(cursor, align)
		it.global_addrs[i] = cursor
		size := u64(types.size_of(tt, g.type))
		if size < 8 {
			size = 8
		}
		cursor += size
	}
	it.stack_base = align_up_u64(cursor, 16)
	it.stack_limit = it.stack_base + INTERP_STACK_SIZE
	it.stack_top = it.stack_base
	it.const_top = it.stack_limit
	it.const_limit = it.stack_limit + INTERP_CONST_SIZE
	it.heap_top = it.const_limit
	it.heap_limit = it.const_limit + INTERP_HEAP_SIZE
	it.str_cache = make(map[string]u64)
	it.memory = make([]u8, it.heap_limit)
	for &g, i in m.program.globals {
		interp_init_global(it, &g, it.global_addrs[i])
	}
}

interp_destroy :: proc(it: ^Interp) {
	delete(it.str_cache)
	delete(it.memory)
	delete(it.global_addrs)
	it^ = Interp{}
}

// interp_init_global writes a global's compile-time image into the
// interpreter's memory. Globals whose initialization is deferred to runtime
// (string/pointer/slice descriptors) start zeroed, matching their bytes before
// the entry wrapper runs; the M8.1 lowering rejects programs that read them.
@(private)
interp_init_global :: proc(it: ^Interp, g: ^checked.Global, addr: u64) {
	tt := it.m.tt
	k := types.kind_of(tt, g.type)
	size := types.size_of(tt, g.type)
	if g.aggregate_bytes != nil {
		// Sema's aggregate image holds BE bit sets in little-endian logical
		// byte order; the interpreter memory holds the BE memory image the
		// native backends build (module_emit's permute), so typed loads,
		// mirrored wide-set accesses and raw byte reads all agree.
		img := make([]u8, len(g.aggregate_bytes))
		defer delete(img)
		copy(img, g.aggregate_bytes)
		interp_bitset_image_permute_be(tt, g.type, img, 0)
		copy(it.memory[int(addr):int(addr) + len(img)], img)
		return
	}
	if len(g.inits) > 0 {
		// Runtime-initialized descriptor (string/pointer/slice): the M8.1
		// lowering rejects programs that read it, so leaving zeros is safe.
		return
	}
	if is_float_scalar(k) {
		if k == .F32 {
			bits := u64(transmute(u32)f32(g.float_value))
			if interp_endian_be(tt, g.type) {
				bits = byte_swap(bits, 4)
			}
			_ = mem_write_int(it, addr, 4, bits)
		} else {
			bits := transmute(u64)g.float_value
			if interp_endian_be(tt, g.type) {
				bits = byte_swap(bits, 8)
			}
			_ = mem_write_int(it, addr, 8, bits)
		}
		return
	}
	if k == .String || k == .Slice || k == .Any || k == .Soa_Pointer {
		return // zeroed descriptor
	}
	if k == .Bool {
		_ = mem_write_int(it, addr, 1, g.bool_value ? 1 : 0)
		return
	}
	if size <= 8 {
		v := g.int_value
		if es := bitset_be_elem_size(tt, g.type); es > 1 {
			v = interp_bitset_chunk_swap(v, size, es)
		} else if interp_endian_be(tt, g.type) {
			v = byte_swap(v, size)
		}
		_ = mem_write_int(it, addr, size, v)
	}
}

@(private)
align_up_u64 :: proc(v, a: u64) -> u64 {
	if a <= 1 {
		return v
	}
	return (v + a - 1) & ~(a - 1)
}

@(private)
interp_error :: proc(it: ^Interp, format: string, args: ..any) {
	if it.err != "" {
		return
	}
	it.err = fmt.bprintf(it.err_buf[:], format, ..args)
}

// interp_run_main interprets the program's main procedure and returns its
// exit value (the integer result, or 0 for a void main).
interp_run_main :: proc(it: ^Interp) -> Interp_Result {
	if it.m.main_index < 0 {
		return Interp_Result{ok = false, err = "no main procedure"}
	}
	ret, ok := interp_exec_proc(it, it.m.main_index, nil)
	if !ok {
		err := it.err
		if err == "" {
			err = "interpretation failed"
		}
		return Interp_Result{ok = false, err = err}
	}
	value := ret.i
	if ret.class == .Float {
		value = u64(i64(ret.f))
	}
	return Interp_Result{ok = true, value = value}
}

@(private)
interp_exec_proc :: proc(it: ^Interp, proc_index: int, args: []Reg) -> (ret: Reg, ok: bool) {
	fn, lowered, reason := lower_module_proc(it.m, proc_index)
	if !lowered {
		name := "?"
		if proc_index >= 0 && proc_index < len(it.m.program.procs) {
			name = it.m.program.procs[proc_index].name
		}
		interp_error(it, "cannot lower %s: %s", name, reason)
		return {}, false
	}
	if it.call_depth >= INTERP_MAX_CALL_DEPTH {
		interp_error(it, "call depth exceeded in %s", fn.name)
		return {}, false
	}
	it.call_depth += 1
	defer it.call_depth -= 1
	saved_top := it.stack_top
	defer it.stack_top = saved_top

	// Push a fake frame record [caller frame][return address] so the
	// frame_address / return_address builtins walk a chain like the real one.
	saved_frame := it.frame
	defer it.frame = saved_frame
	{
		frame_addr := align_up_u64(it.stack_top, 8)
		if frame_addr + 16 > it.stack_limit {
			interp_error(it, "%s: interpreter stack overflow", fn.name)
			return {}, false
		}
		it.stack_top = frame_addr + 16
		interp_store(it, frame_addr, types.U64, Reg{class = .Int, i = saved_frame})
		// A synthetic non-zero return address: nothing can jump to it, but the
		// return_address builtin must not read as nil.
		interp_store(it, frame_addr + 8, types.U64, Reg{class = .Int, i = frame_addr})
		it.frame = frame_addr
	}

	if len(fn.params) != len(args) {
		interp_error(it, "%s: expected %d argument(s), got %d", fn.name, len(fn.params), len(args))
		return {}, false
	}
	values := make([]Reg, len(fn.values))
	defer delete(values)
	for p, i in fn.params {
		values[int(p)] = args[i]
	}
	// Aggregate parameters: the local alloca receives a byte copy of the
	// caller's aggregate when the alloca executes in the entry block.
	pending_param := make([]int, len(fn.values))
	defer delete(pending_param)
	for &q in pending_param {
		q = -1
	}
	for d, pi in fn.param_dsts {
		if d != INVALID_VALUE && int(d) < len(pending_param) && pi < len(fn.params) {
			pending_param[int(d)] = pi
		}
	}

	block := Block_ID(0)
	prev_block := INVALID_BLOCK
	for {
		if int(block) >= len(fn.blocks) {
			interp_error(it, "%s: branch to invalid block %d", fn.name, u32(block))
			return {}, false
		}
		b_idx := int(block)
		blk := &fn.blocks[b_idx]

		// Phi nodes: read every incoming value before writing any result, so
		// the parallel copy semantics are preserved.
		phi_ids: [dynamic]Value_ID
		phi_vals: [dynamic]Reg
		for inst_idx in blk.insts {
			inst := &fn.insts[int(inst_idx)]
			if inst.kind != .Phi {
				break
			}
			incoming := inst_args(fn, inst)
			preds := inst_phi_preds(fn, inst)
			slot := -1
			for p, i in preds {
				if p == prev_block {
					slot = i
					break
				}
			}
			if slot < 0 {
				interp_error(it, "%s: phi %%%d has no incoming value for predecessor", fn.name, u32(inst.result))
				delete(phi_ids)
				delete(phi_vals)
				return {}, false
			}
			append(&phi_ids, inst.result)
			append(&phi_vals, values[int(incoming[slot])])
		}
		for id, i in phi_ids {
			values[int(id)] = phi_vals[i]
		}
		delete(phi_ids)
		delete(phi_vals)

		terminated := false
		for inst_idx in blk.insts {
			inst := &fn.insts[int(inst_idx)]
			if inst.kind == .Phi {
				continue
			}
			if it.steps == 0 {
				interp_error(it, "%s: step budget exhausted", fn.name)
				return {}, false
			}
			it.steps -= 1
			args := inst_args(fn, inst)

			// Terminators.
			#partial switch inst.kind {
			case .Br:
				prev_block = block
				block = Block_ID(args[0])
				terminated = true
			case .Cond_Br:
				cond := values[int(args[0])]
				prev_block = block
				block = Block_ID(args[cond.i != 0 ? 1 : 2])
				terminated = true
			case .Ret:
				if len(args) == 0 {
					return {}, true
				}
				r := values[int(args[0])]
				if len(fn.return_types) == 1 && value_class(it.m.tt, fn.return_types[0]) == .Int {
					r.i = normalize_int_bits(types.kind_of(it.m.tt, fn.return_types[0]), r.i)
				}
				return r, true
			case .Unreachable:
				interp_error(it, "%s: reached an unreachable block", fn.name)
				return {}, false
			case .Trap:
				interp_error(it, "%s: trap (bounds check failed)", fn.name)
				return {}, false
			}
			if terminated {
				break
			}

			r, eval_ok := interp_eval(it, fn, inst, values[:])
			if !eval_ok {
				return {}, false
			}
			if inst.kind == .Alloca && inst.result != INVALID_VALUE {
				if pi := pending_param[int(inst.result)]; pi >= 0 {
					dst := r.i
					src := values[int(fn.params[pi])].i
					// The alloca's pointee is the local's declared type.
					size := types.size_of(it.m.tt, types.elem_of(it.m.tt, inst.type))
					if !interp_copy_bytes(it, dst, src, size) {
						return {}, false
					}
				}
			}
			if inst.result != INVALID_VALUE {
				values[int(inst.result)] = r
			}
		}
		if !terminated {
			interp_error(it, "%s: block @b%d ended without a terminator", fn.name, b_idx)
			return {}, false
		}
	}
}

@(private)
interp_eval :: proc(it: ^Interp, fn: ^Function, inst: ^Inst, values: []Reg) -> (r: Reg, ok: bool) {
	tt := it.m.tt
	args := inst_args(fn, inst)
	arg :: proc(values: []Reg, args: []Value_ID, i: int) -> Reg {
		if i >= len(args) || int(args[i]) >= len(values) {
			return Reg{}
		}
		return values[int(args[i])]
	}
	kind := types.kind_of(tt, inst.type)

	#partial switch inst.kind {
	case .Const_Int:
		cls := value_class(tt, inst.type)
		if cls == .Vec128 && inst.int_value != 0 {
			// Only the all-zero vector has a Const_Int form (selection
			// declines a non-zero vector constant the same way).
			interp_error(it, "%s: non-zero vector constant", fn.name)
			return {}, false
		}
		if cls == .Pair_Int {
			return Reg{class = .Pair_Int, i = inst.int_value}, true
		}
		return Reg{class = cls, i = inst.int_value}, true
	case .Const_Float:
		r := Reg{class = .Float, f = inst.float_value}
		if kind == .Complex64 {
			// A packed complex word travels in the integer field (see
			// .Bitcast below): recover it from the stored float - the
			// f32 pattern at 4 bytes (complex32), the f64 bits at 8.
			r.i = types.size_of(tt, inst.type) <= 4 ? u64(transmute(u32)f32(inst.float_value)) : transmute(u64)inst.float_value
		}
		return r, true
	case .Const_Str:
		return interp_const_str(it, inst), true
	case .Undef:
		return Reg{class = value_class(tt, inst.type)}, true
	case .Copy:
		return arg(values, args, 0), true
	case .Global_Addr:
		return Reg{class = .Int, i = it.global_addrs[int(inst.int_value)]}, true
	case .Proc_Addr:
		return Reg{class = .Int, i = inst.int_value}, true
	case .Add:
		a := arg(values, args, 0)
		b := arg(values, args, 1)
		if a.class == .Vec128 || b.class == .Vec128 {
			return interp_vec_bin(it, fn, inst, a, b, fn.values[int(args[1])].type)
		}
		if a.class == .Pair_Float || b.class == .Pair_Float {
			interp_error(it, "%s: arithmetic on a float pair value (%v)", fn.name, inst.kind)
			return {}, false
		}
		if a.class == .Pair_Int || b.class == .Pair_Int {
			// One scalar IR op on a 2-word value (the lower_binary
			// fallthrough for u128/i128 +/-): selection legalizes it as a
			// 128-bit add with carry, except on a bit set, where Add is
			// union (word-wise Or) like the direct emitter.
			if types.kind_of(tt, inst.type) == .Bit_Set {
				return interp_reg_pair(it, inst.type, a.i | b.i, a.i2 | b.i2), true
			}
			return interp_reg_pair_u128(it, inst.type, interp_pair_u128(a) + interp_pair_u128(b)), true
		}
		return reg_int(it, inst.type, a.i + b.i), true
	case .Sub:
		a := arg(values, args, 0)
		b := arg(values, args, 1)
		if a.class == .Vec128 || b.class == .Vec128 {
			return interp_vec_bin(it, fn, inst, a, b, fn.values[int(args[1])].type)
		}
		if a.class == .Pair_Float || b.class == .Pair_Float {
			interp_error(it, "%s: arithmetic on a float pair value (%v)", fn.name, inst.kind)
			return {}, false
		}
		if a.class == .Pair_Int || b.class == .Pair_Int {
			// Pair subtraction with borrow; on a bit set it is the
			// difference (word-wise AndNot), as in selection. Pair
			// negation also arrives here (Sub from zero).
			if types.kind_of(tt, inst.type) == .Bit_Set {
				return interp_reg_pair(it, inst.type, a.i &~ b.i, a.i2 &~ b.i2), true
			}
			return interp_reg_pair_u128(it, inst.type, interp_pair_u128(a) - interp_pair_u128(b)), true
		}
		return reg_int(it, inst.type, a.i - b.i), true
	case .Mul:
		a := arg(values, args, 0)
		b := arg(values, args, 1)
		if a.class == .Vec128 || b.class == .Vec128 {
			return interp_vec_bin(it, fn, inst, a, b, fn.values[int(args[1])].type)
		}
		if a.class == .Pair_Float || b.class == .Pair_Float {
			interp_error(it, "%s: complex multiply on a 2-word value", fn.name)
			return {}, false
		}
		if a.class == .Pair_Int || b.class == .Pair_Int {
			return interp_reg_pair_u128(it, inst.type, interp_pair_u128(a) * interp_pair_u128(b)), true
		}
		return reg_int(it, inst.type, a.i * b.i), true
	case .SDiv, .UDiv, .SRem, .URem:
		// Lowering expands 128-bit division/remainder word by word and
		// selection declines a scalar div/rem on a pair, so one reaching
		// the interpreter is declined precisely instead of dividing the
		// low words.
		a := arg(values, args, 0)
		b := arg(values, args, 1)
		if a.class == .Vec128 || b.class == .Vec128 {
			return interp_vec_bin(it, fn, inst, a, b, fn.values[int(args[1])].type)
		}
		if interp_is_pair(a) || interp_is_pair(b) {
			interp_error(it, "%s: arithmetic on a 2-word value (%v)", fn.name, inst.kind)
			return {}, false
		}
		if inst.kind == .SDiv || inst.kind == .SRem {
			sa := i128(i64(a.i))
			sb := i128(i64(b.i))
			if sb == 0 {
				interp_error(it, "%s: integer %s by zero", fn.name, inst.kind == .SDiv ? "division" : "remainder")
				return {}, false
			}
			if inst.kind == .SDiv {
				return reg_int(it, inst.type, u64(sa / sb)), true
			}
			return reg_int(it, inst.type, u64(sa % sb)), true
		}
		if b.i == 0 {
			interp_error(it, "%s: integer %s by zero", fn.name, inst.kind == .UDiv ? "division" : "remainder")
			return {}, false
		}
		if inst.kind == .UDiv {
			return reg_int(it, inst.type, a.i / b.i), true
		}
		return reg_int(it, inst.type, a.i % b.i), true
	case .And, .Or, .Xor:
		a := arg(values, args, 0)
		b := arg(values, args, 1)
		if a.class == .Vec128 || b.class == .Vec128 {
			return interp_vec_bin(it, fn, inst, a, b, fn.values[int(args[1])].type)
		}
		if interp_is_pair(a) || interp_is_pair(b) {
			alo, ahi := interp_pair_words(a)
			blo, bhi := interp_pair_words(b)
			lo, hi: u64
			#partial switch inst.kind {
			case .And: lo, hi = alo & blo, ahi & bhi
			case .Or:  lo, hi = alo | blo, ahi | bhi
			case .Xor: lo, hi = alo ~ blo, ahi ~ bhi
			}
			return interp_reg_pair(it, inst.type, lo, hi), true
		}
		if inst.kind == .And {
			return reg_int(it, inst.type, a.i & b.i), true
		}
		if inst.kind == .Or {
			return reg_int(it, inst.type, a.i | b.i), true
		}
		return reg_int(it, inst.type, a.i ~ b.i), true
	case .Shl, .Shr, .Sar:
		a := arg(values, args, 0)
		b := arg(values, args, 1)
		if a.class == .Vec128 || b.class == .Vec128 || value_class(tt, inst.type) == .Vec128 {
			return interp_vec_bin(it, fn, inst, a, b, fn.values[int(args[1])].type)
		}
		if interp_is_pair(a) {
			if a.class == .Pair_Float || b.class == .Pair_Float {
				interp_error(it, "%s: shift of a float pair", fn.name)
				return {}, false
			}
			// Mirrors sel_pair_shift: the count is a one-word unsigned
			// number (lowering diverts 2-word counts to lower_shift_pair),
			// 0 is the identity and >= 128 saturates (zero, or the sign
			// fill for an arithmetic right shift).
			cnt := b.i
			v := interp_pair_u128(a)
			if cnt >= 128 {
				if inst.kind == .Sar && i64(a.i2) < 0 {
					return interp_reg_pair_u128(it, inst.type, ~u128(0)), true
				}
				return interp_reg_pair_u128(it, inst.type, 0), true
			}
			#partial switch inst.kind {
			case .Shl:
				return interp_reg_pair_u128(it, inst.type, v << cnt), true
			case .Shr:
				return interp_reg_pair_u128(it, inst.type, v >> cnt), true
			case .Sar:
				return interp_reg_pair_u128(it, inst.type, transmute(u128)(transmute(i128)v >> cnt)), true
			}
		}
		if inst.kind == .Shl {
			return reg_int(it, inst.type, a.i << (b.i & 63)), true
		}
		if inst.kind == .Shr {
			return reg_int(it, inst.type, a.i >> (b.i & 63)), true
		}
		return reg_int(it, inst.type, u64(i64(a.i) >> (b.i & 63))), true
	case .Neg:
		a := arg(values, args, 0)
		if a.class == .Vec128 {
			return interp_vec_neg(it, fn, inst, a)
		}
		if a.class == .Pair_Float {
			// Complex128 negation: component-wise (sel_pair_neg).
			return Reg{class = .Pair_Float, f = -a.f, f2 = -a.f2}, true
		}
		if a.class == .Pair_Int {
			return interp_reg_pair_u128(it, inst.type, 0 - interp_pair_u128(a)), true
		}
		return reg_int(it, inst.type, 0 - a.i), true
	case .Not:
		a := arg(values, args, 0)
		if a.class == .Vec128 {
			// Whole-word complement: lane-agnostic, like the direct
			// emitter's pand/pnot on the bit patterns.
			return Reg{class = .Vec128, i = ~a.i, i2 = ~a.i2}, true
		}
		if a.class == .Pair_Float {
			interp_error(it, "%s: not of a float pair value", fn.name)
			return {}, false
		}
		if a.class == .Pair_Int {
			return interp_reg_pair(it, inst.type, ~a.i, ~a.i2), true
		}
		return reg_int(it, inst.type, ~a.i), true
	case .Clz, .Ctz, .Popcount:
		a := arg(values, args, 0)
		if a.class == .Vec128 {
			interp_error(it, "%s: unsupported vector unary operation (%v)", fn.name, inst.kind)
			return {}, false
		}
		if a.class == .Pair_Float {
			interp_error(it, "%s: %v of a float pair value", fn.name, inst.kind)
			return {}, false
		}
		// Counts are within the operand's bit width (128 for a pair);
		// a zero operand counts at the width.
		lo, hi, bits := interp_count_words(it, fn.values[int(args[0])].type, a)
		count: u64
		#partial switch inst.kind {
		case .Clz:
			n128 := hi != 0 ? count_leading_zeros64(hi) : 64 + count_leading_zeros64(lo)
			count = n128 - u64(128 - bits)
		case .Ctz:
			if lo != 0 {
				count = count_trailing_zeros64(lo)
			} else if bits > 64 && hi != 0 {
				count = 64 + count_trailing_zeros64(hi)
			} else {
				count = u64(bits)
			}
		case .Popcount:
			count = count_ones64(lo) + count_ones64(hi)
		}
		return reg_int(it, inst.type, count), true
	case .Byte_Swap:
		a := arg(values, args, 0)
		if a.class == .Vec128 {
			interp_error(it, "%s: unsupported vector unary operation (%v)", fn.name, inst.kind)
			return {}, false
		}
		if a.class == .Pair_Float {
			interp_error(it, "%s: byte swap of a float pair value", fn.name)
			return {}, false
		}
		if a.class == .Pair_Int {
			// Reverse the operand's bytes across both words (16 bytes
			// for a 128-bit pair; sel_pair_byte_swap exchanges the words
			// and byte-swaps each).
			n := types.size_of(tt, inst.type)
			res_lo, res_hi: u64
			for i in 0 ..< n {
				src := n - 1 - i
				sw := src < 8 ? a.i : a.i2
				sb := (sw >> u64((src % 8) * 8)) & 0xff
				if i < 8 {
					res_lo |= sb << u64(i * 8)
				} else {
					res_hi |= sb << u64((i - 8) * 8)
				}
			}
			return interp_reg_pair(it, inst.type, res_lo, res_hi), true
		}
		v := a.i
		bits := types.size_of(it.m.tt, inst.type) * 8
		bytes := bits / 8
		res := u64(0)
		for i in 0 ..< bytes {
			res = (res << 8) | ((v >> (8 * u64(i))) & 0xff)
		}
		return reg_int(it, inst.type, res), true
	case .FAdd, .FSub, .FMul, .FDiv:
		// Complex128 add/sub divert to component FAdd/FSub on scalar
		// floats at lowering; a float op on a pair operand reaching the
		// interpreter is declined (selection declines it too) instead of
		// silently using the first component.
		a := arg(values, args, 0)
		b := arg(values, args, 1)
		if a.class == .Vec128 || b.class == .Vec128 {
			return interp_vec_bin(it, fn, inst, a, b, fn.values[int(args[1])].type)
		}
		if interp_is_pair(a) || interp_is_pair(b) {
			interp_error(it, "%s: float arithmetic on a 2-word value", fn.name)
			return {}, false
		}
		fres: f64
		#partial switch inst.kind {
		case .FAdd: fres = a.f + b.f
		case .FSub: fres = a.f - b.f
		case .FMul: fres = a.f * b.f
		case .FDiv: fres = a.f / b.f
		}
		return reg_float(it, inst.type, fres), true
	case .FNeg:
		a := arg(values, args, 0)
		if a.class == .Vec128 {
			return interp_vec_neg(it, fn, inst, a)
		}
		if a.class == .Pair_Float {
			return Reg{class = .Pair_Float, f = -a.f, f2 = -a.f2}, true
		}
		if a.class == .Pair_Int {
			interp_error(it, "%s: float negation of an integer pair value", fn.name)
			return {}, false
		}
		return reg_float(it, inst.type, -a.f), true
	case .Sqrt:
		a := arg(values, args, 0)
		if a.class == .Vec128 {
			interp_error(it, "%s: unsupported vector unary operation (%v)", fn.name, inst.kind)
			return {}, false
		}
		if interp_is_pair(a) {
			interp_error(it, "%s: sqrt of a 2-word value", fn.name)
			return {}, false
		}
		return reg_float(it, inst.type, math.sqrt(a.f)), true
	case .ICmp:
		av := arg(values, args, 0)
		bv := arg(values, args, 1)
		if av.class == .Vec128 || bv.class == .Vec128 {
			// Selection declines a scalar compare of vectors; lane
			// compares arrive as Vec_Cmp masks instead.
			interp_error(it, "%s: vector comparison (%v)", fn.name, inst.kind)
			return {}, false
		}
		res: bool
		if av.class == .Pair_Int {
			res = interp_pair_icmp(Cmp_Pred(inst.op), av, bv, types.kind_of(tt, fn.values[int(args[0])].type) == .Bit_Set)
			return Reg{class = .Int, i = res ? 1 : 0}, true
		}
		if av.class == .Pair_Float || bv.class == .Pair_Float {
			// Selection compares a float pair's words as GP words; mirror
			// it on the components' bit patterns (lowering diverts user
			// complex compares to deep equality, so this is internal).
			alo, ahi := interp_pair_words(av)
			blo, bhi := interp_pair_words(bv)
			res = interp_pair_icmp(Cmp_Pred(inst.op), Reg{class = .Pair_Int, i = alo, i2 = ahi}, Reg{class = .Pair_Int, i = blo, i2 = bhi}, false)
			return Reg{class = .Int, i = res ? 1 : 0}, true
		}
		a := av.i
		b := bv.i
		#partial switch Cmp_Pred(inst.op) {
		case .Eq: res = a == b
		case .Ne: res = a != b
		case .Lt: res = i64(a) < i64(b)
		case .Le: res = i64(a) <= i64(b)
		case .Gt: res = i64(a) > i64(b)
		case .Ge: res = i64(a) >= i64(b)
		case .Ult: res = a < b
		case .Ule: res = a <= b
		case .Ugt: res = a > b
		case .Uge: res = a >= b
		}
		return Reg{class = .Int, i = res ? 1 : 0}, true
	case .FCmp:
		if arg(values, args, 0).class == .Vec128 || arg(values, args, 1).class == .Vec128 {
			interp_error(it, "%s: vector comparison (%v)", fn.name, inst.kind)
			return {}, false
		}
		if interp_is_pair(arg(values, args, 0)) || interp_is_pair(arg(values, args, 1)) {
			interp_error(it, "%s: float comparison of a 2-word value", fn.name)
			return {}, false
		}
		a := arg(values, args, 0).f
		b := arg(values, args, 1).f
		res: bool
		#partial switch Cmp_Pred(inst.op) {
		case .Eq: res = a == b
		case .Ne: res = a != b
		case .Lt: res = a < b
		case .Le: res = a <= b
		case .Gt: res = a > b
		case .Ge: res = a >= b
		}
		return Reg{class = .Int, i = res ? 1 : 0}, true
	case .Mem_Cmp:
		return interp_mem_cmp(it, fn, inst, arg(values, args, 0).i, arg(values, args, 1).i, arg(values, args, 2).i, arg(values, args, 3).i)
	case .Deep_Eq:
		eq, ok_eq := interp_deep_eq_at(it, types.ID(inst.int_value), arg(values, args, 0).i, arg(values, args, 1).i, 0)
		if !ok_eq {
			return {}, false
		}
		return Reg{class = .Int, i = eq ? 1 : 0}, true
	case .Select:
		cond := arg(values, args, 0)
		if cond.i != 0 {
			return arg(values, args, 1), true
		}
		return arg(values, args, 2), true
	case .Ext, .Trunc:
		src := arg(values, args, 0)
		if src.class == .Vec128 || value_class(tt, inst.type) == .Vec128 {
			interp_error(it, "%s: %s of a vector value", fn.name, inst.kind == .Ext ? "extend" : "truncate")
			return {}, false
		}
		if inst.kind == .Ext {
			// Widening to a 2-word integer: the high word is the source's
			// sign extension (or its own high word for a 128->128 retype).
			// Selection declines pair Ext/Trunc and lowering diverts user
			// casts around them (Make_Pair / Pair_Lo), so this only fires
			// for internal coercions.
			if value_class(tt, inst.type) == .Pair_Int {
				if src.class == .Pair_Int {
					return interp_reg_pair(it, inst.type, src.i, src.i2), true
				}
				if src.class == .Pair_Float {
					interp_error(it, "%s: extend of a float pair value", fn.name)
					return {}, false
				}
				hi: u64
				if inst.op & 1 != 0 && i64(src.i) < 0 {
					hi = ~u64(0)
				}
				return interp_reg_pair(it, inst.type, src.i, hi), true
			}
			if src.class == .Pair_Float || value_class(tt, inst.type) == .Pair_Float {
				interp_error(it, "%s: extend of a 2-word value", fn.name)
				return {}, false
			}
		} else if src.class == .Pair_Float {
			interp_error(it, "%s: truncate of a float pair value", fn.name)
			return {}, false
		}
		// Truncating a pair to one word is its low word (Pair_Lo at
		// lowering for user casts; the low-word Reg field here).
		return reg_int(it, inst.type, src.i), true
	case .SIToFP, .UIToFP:
		src := arg(values, args, 0)
		if src.class == .Vec128 || value_class(tt, inst.type) == .Vec128 {
			interp_error(it, "%s: conversion of a vector value (%v)", fn.name, inst.kind)
			return {}, false
		}
		if src.class == .Pair_Float {
			interp_error(it, "%s: conversion of a float pair value", fn.name)
			return {}, false
		}
		if src.class == .Pair_Int {
			// The host 128-bit conversion, cast at the destination
			// precision (no f64->f32 double rounding): probed identical
			// in the direct emitter and the oracle, correctly rounded.
			if types.kind_of(tt, inst.type) == .F32 {
				if inst.kind == .SIToFP {
					return Reg{class = .Float, f = f64(f32(transmute(i128)interp_pair_u128(src)))}, true
				}
				return Reg{class = .Float, f = f64(f32(interp_pair_u128(src)))}, true
			}
			if inst.kind == .SIToFP {
				return reg_float(it, inst.type, f64(transmute(i128)interp_pair_u128(src))), true
			}
			return reg_float(it, inst.type, f64(interp_pair_u128(src))), true
		}
		if inst.kind == .SIToFP {
			return reg_float(it, inst.type, f64(i64(src.i))), true
		}
		return reg_float(it, inst.type, f64(src.i)), true
	case .FPToSI, .FPToUI:
		src := arg(values, args, 0)
		if src.class == .Vec128 || value_class(tt, inst.type) == .Vec128 {
			interp_error(it, "%s: conversion of a vector value (%v)", fn.name, inst.kind)
			return {}, false
		}
		if src.class == .Pair_Float {
			interp_error(it, "%s: conversion of a float pair value", fn.name)
			return {}, false
		}
		if value_class(tt, inst.type) == .Pair_Int {
			// Host 128-bit conversion at the source precision: probed
			// identical in the direct emitter and the oracle for every
			// finite value and infinities (saturating). NaN is declined:
			// the two compilers disagree there (the direct emitter keeps
			// the cvttsd2si sentinel bits, the oracle saturates).
			if src.f != src.f {
				interp_error(it, "%s: float to 128-bit conversion of NaN", fn.name)
				return {}, false
			}
			src32 := types.kind_of(tt, fn.values[int(args[0])].type) == .F32
			if inst.kind == .FPToSI {
				v: i128 = src32 ? i128(f32(src.f)) : i128(src.f)
				return interp_reg_pair_u128(it, inst.type, transmute(u128)v), true
			}
			v: u128 = src32 ? u128(f32(src.f)) : u128(src.f)
			return interp_reg_pair_u128(it, inst.type, v), true
		}
		if inst.kind == .FPToSI {
			return reg_int(it, inst.type, u64(i64(src.f))), true
		}
		return reg_int(it, inst.type, u64(i64(src.f))), true
	case .FPExt:
		src := arg(values, args, 0)
		if src.class == .Vec128 || value_class(tt, inst.type) == .Vec128 {
			interp_error(it, "%s: conversion of a vector value (%v)", fn.name, inst.kind)
			return {}, false
		}
		if interp_is_pair(src) {
			interp_error(it, "%s: float extension of a 2-word value", fn.name)
			return {}, false
		}
		if src.class == .Int {
			// f16 is the raw 16-bit pattern in an integer word (the only
			// integer-class source of a float extension).
			return reg_float(it, inst.type, types.f16_bits_to_f64(u16(src.i))), true
		}
		return reg_float(it, inst.type, src.f), true
	case .FPTrunc:
		src := arg(values, args, 0)
		if src.class == .Vec128 || value_class(tt, inst.type) == .Vec128 {
			interp_error(it, "%s: conversion of a vector value (%v)", fn.name, inst.kind)
			return {}, false
		}
		if interp_is_pair(src) {
			interp_error(it, "%s: float truncation of a 2-word value", fn.name)
			return {}, false
		}
		if types.kind_of(tt, inst.type) == .F16 {
			return Reg{class = .Int, i = u64(types.f64_to_f16_bits(src.f))}, true
		}
		return reg_float(it, inst.type, src.f), true
	case .Bitcast:
		src := arg(values, args, 0)
		if types.kind_of(tt, fn.values[int(args[0])].type) == .Complex64 || kind == .Complex64 {
			// A packed complex word (complex32's 4 bytes, complex64's 8)
			// travels in the integer field, matching its load/store
			// paths; a plain float on the other side still converts
			// through its f field.
			bits := src.i
			src_kind := types.kind_of(tt, fn.values[int(args[0])].type)
			if src_kind == .F32 {
				bits = u64(transmute(u32)f32(src.f))
			} else if src_kind == .F64 {
				bits = transmute(u64)src.f
			}
			r := Reg{class = value_class(tt, inst.type), i = bits}
			if kind == .F32 {
				r.f = f64(transmute(f32)u32(bits))
			} else if kind == .F64 {
				r.f = transmute(f64)bits
			}
			return r, true
		}
		if (src.class == .Vec128 || value_class(tt, inst.type) == .Vec128) &&
		   !(src.class == .Vec128 && value_class(tt, inst.type) == .Vec128) {
			// Selection declines a vector <-> non-vector reinterpretation;
			// vector <-> vector is the whole-XMM move handled below.
			interp_error(it, "%s: bitcast between a vector and a non-vector value", fn.name)
			return {}, false
		}
		if src.class == .Float {
			if types.size_of(tt, inst.type) == 4 {
				return Reg{class = value_class(tt, inst.type), i = u64(transmute(u32)f32(src.f))}, true
			}
			return Reg{class = value_class(tt, inst.type), i = transmute(u64)src.f}, true
		}
		if value_class(tt, inst.type) == .Float {
			if types.size_of(tt, inst.type) == 4 {
				return Reg{class = .Float, f = f64(transmute(f32)u32(src.i))}, true
			}
			return Reg{class = .Float, f = transmute(f64)src.i}, true
		}
		if src.class == .Vec128 && value_class(tt, inst.type) == .Vec128 {
			// One XMM word retyped: keep both halves.
			return Reg{class = .Vec128, i = src.i, i2 = src.i2}, true
		}
		dst_cls := value_class(tt, inst.type)
		if (src.class == .Pair_Int || src.class == .Pair_Float) && (dst_cls == .Pair_Int || dst_cls == .Pair_Float) {
			// A 2-word reinterpretation (i128 <-> u128, ...) keeps both
			// words, reinterpreting the bit patterns across classes.
			lo_i := src.class == .Pair_Int ? src.i : transmute(u64)src.f
			hi_i := src.class == .Pair_Int ? src.i2 : transmute(u64)src.f2
			lo_f := src.class == .Pair_Float ? src.f : transmute(f64)src.i
			hi_f := src.class == .Pair_Float ? src.f2 : transmute(f64)src.i2
			return Reg{class = dst_cls, i = lo_i, i2 = hi_i, f = lo_f, f2 = hi_f}, true
		}
		return Reg{class = value_class(tt, inst.type), i = src.i}, true
	case .Syscall:
		// Only the mmap the C-varargs block allocation uses: hand out zeroed
		// memory from the heap arena. The number is the first operand.
		if len(args) != 7 || arg(values, args, 0).i != 9 {
			num := len(args) > 0 ? arg(values, args, 0).i : 0
			interp_error(it, "%s: unsupported syscall %d", fn.name, num)
			return {}, false
		}
		size := arg(values, args, 2).i
		addr := align_up_u64(it.heap_top, 16)
		if addr + size > it.heap_limit {
			interp_error(it, "%s: interpreter heap exhausted", fn.name)
			return {}, false
		}
		it.heap_top = addr + size
		return Reg{class = .Int, i = addr}, true

	case .Vec_Cmp:
		return interp_vec_cmp(it, inst, arg(values, args, 0), arg(values, args, 1))
	case .Vec_Reduce:
		return interp_vec_reduce(it, inst, arg(values, args, 0))
	case .Vec_Shuffle:
		return interp_vec_shuffle(it, fn, inst, args, values)
	case .Vec_Select:
		// Bitwise select: mask lanes are all ones or all zeros.
		m := arg(values, args, 0)
		x := arg(values, args, 1)
		y := arg(values, args, 2)
		if m.class != .Vec128 || x.class != .Vec128 || y.class != .Vec128 {
			interp_error(it, "%s: vec_select of non-vector operands", fn.name)
			return {}, false
		}
		return Reg{class = .Vec128, i = (x.i & m.i) | (y.i & ~m.i), i2 = (x.i2 & m.i2) | (y.i2 & ~m.i2)}, true
	case .Alloca:
		align := u64(inst.align)
		if align == 0 {
			align = 8
		}
		// size == -1: the runtime-sized form takes its byte count from the
		// first operand; a second operand is a runtime alignment, clamped
		// to at least 16 and rounded up to a power of two (the encoder's
		// contract for the same IR shape, M8.169).
		size := u64(inst.size)
		if inst.size < 0 {
			size = arg(values, args, 0).i
			if len(args) == 2 {
				raw := i64(arg(values, args, 1).i)
				if raw < 16 {
					align = 16
				} else {
					a := u64(raw) - 1
					a |= a >> 1
					a |= a >> 2
					a |= a >> 4
					a |= a >> 8
					a |= a >> 16
					a |= a >> 32
					align = a + 1
				}
			}
		}
		addr := align_up_u64(it.stack_top, align)
		if size == 0 {
			size = 1
		}
		if addr + size > it.stack_limit {
			interp_error(it, "%s: interpreter stack overflow", fn.name)
			return {}, false
		}
		it.stack_top = addr + size
		return Reg{class = .Int, i = addr}, true
	case .Stack_Addr:
		switch Stack_Source(inst.op) {
		case .Stack_Pointer:
			return Reg{class = .Int, i = it.stack_top}, true
		case .Frame_Address, .Return_Address, .Address_Of_Return_Address:
			cur := it.frame
			for _ in 0 ..< int(inst.int_value) {
				prev, _ := interp_load(it, cur, types.U64)
				cur = prev.i
			}
			if Stack_Source(inst.op) == .Frame_Address {
				return Reg{class = .Int, i = cur}, true
			}
			if Stack_Source(inst.op) == .Return_Address {
				ret, _ := interp_load(it, cur + 8, types.U64)
				return Reg{class = .Int, i = ret.i}, true
			}
			return Reg{class = .Int, i = cur + 8}, true
		}
		return {}, true
	case .Read_Cycle_Counter:
		// No time-stamp counter at compile time; a deterministic zero keeps
		// #run evaluation reproducible.
		return Reg{class = .Int, i = 0}, true
	case .Cpuid, .Xgetbv:
		// The machine values are not available at compile time: the result
		// slots are zero-filled.
		buf := arg(values, args, len(args) - 1).i
		for i in 0 ..< len(args) - 1 {
			off := unpack_slot_offset(inst.int_value, i)
			if !interp_store(it, buf + u64(off), types.U32, Reg{class = .Int, i = 0}) {
				return {}, false
			}
		}
		return {}, true
	case .Debug_Trap:
		interp_error(it, "%s: debug trap", fn.name)
		return {}, false
	case .Load:
		addr := arg(values, args, 0).i
		return interp_load(it, addr, inst.type)
	case .Store:
		addr := arg(values, args, 0).i
		if !interp_store(it, addr, fn.values[int(args[1])].type, arg(values, args, 1)) {
			return {}, false
		}
		return {}, true
	case .Atomic_Load:
		return interp_load(it, arg(values, args, 0).i, inst.type)
	case .Atomic_Store:
		if !interp_store(it, arg(values, args, 0).i, fn.values[int(args[1])].type, arg(values, args, 1)) {
			return {}, false
		}
		return {}, true
	case .Atomic_RMW, .Atomic_CAS:
		// Lowering and selection both decline atomics on 2-word values;
		// decline precisely instead of operating on the low word only.
		if cls := value_class(tt, inst.type); cls == .Pair_Int || cls == .Pair_Float || cls == .Vec128 {
			interp_error(it, "%s: atomic operation on a 2-word value", fn.name)
			return {}, false
		}
		if inst.kind == .Atomic_RMW {
			addr := arg(values, args, 0).i
			val := arg(values, args, 1)
			old, ok := interp_load(it, addr, inst.type)
			if !ok {
				return {}, false
			}
			new := old
			switch Atomic_RMW_Op(inst.op) {
			case .Add: new.i = old.i + val.i
			case .Sub: new.i = old.i - val.i
			case .And: new.i = old.i & val.i
			case .Or:  new.i = old.i | val.i
			case .Xor: new.i = old.i ~ val.i
			case .Xchg: new = val
			case .Nand: new.i = ~(old.i & val.i)
			}
			if !interp_store(it, addr, inst.type, new) {
				return {}, false
			}
			return old, true
		}
		// Atomic_CAS (the RMW shape returned above).
		addr := arg(values, args, 0).i
		expected := arg(values, args, 1)
		new := arg(values, args, 2)
		old, ok := interp_load(it, addr, inst.type)
		if !ok {
			return {}, false
		}
		if old.i == expected.i && old.f == expected.f {
			if !interp_store(it, addr, inst.type, new) {
				return {}, false
			}
		}
		return old, true
	case .Atomic_Fence:
		return {}, true
	case .Blit:
		dst := arg(values, args, 0).i
		src := arg(values, args, 1).i
		if !interp_copy_bytes(it, dst, src, int(inst.size)) {
			return {}, false
		}
		return {}, true
	case .Mem_Zero:
		addr := arg(values, args, 0).i
		size := int(inst.size)
		if addr > u64(len(it.memory)) || u64(max(size, 0)) > u64(len(it.memory)) - addr {
			interp_error(it, "invalid memory zero at %#x (%d bytes)", addr, size)
			return {}, false
		}
		for k in 0 ..< max(size, 0) {
			it.memory[int(addr) + k] = 0
		}
		return {}, true
	case .Mem_Copy_Dyn:
		// The size is a signed int value; a non-positive count copies nothing
		// (the old IR byte loop's guard). Compiled code faults on a negative
		// count through the unsigned rep count, like the direct emitter.
		dst := arg(values, args, 0).i
		src := arg(values, args, 1).i
		n := int(i64(arg(values, args, 2).i))
		if !interp_copy_bytes(it, dst, src, n) {
			return {}, false
		}
		return {}, true
	case .Mem_Zero_Dyn:
		addr := arg(values, args, 0).i
		n := int(i64(arg(values, args, 1).i))
		if n > 0 {
			if addr > u64(len(it.memory)) || u64(n) > u64(len(it.memory)) - addr {
				interp_error(it, "invalid memory zero at %#x (%d bytes)", addr, n)
				return {}, false
			}
			for k in 0 ..< n {
				it.memory[int(addr) + k] = 0
			}
		}
		return {}, true
	case .Field_Ptr:
		return Reg{class = .Int, i = arg(values, args, 0).i + u64(inst.size)}, true
	case .Elem_Ptr:
		base := arg(values, args, 0).i
		idx := arg(values, args, 1).i
		return Reg{class = .Int, i = base + idx * u64(inst.size) + u64(inst.align)}, true
	case .Make_Pair:
		cls := value_class(tt, inst.type)
		lo := arg(values, args, 0)
		hi := arg(values, args, 1)
		if cls == .Pair_Float {
			return Reg{class = .Pair_Float, f = lo.f, f2 = hi.f}, true
		}
		return Reg{class = cls, i = lo.i, i2 = hi.i}, true
	case .Pair_Lo, .Pair_Hi:
		src := arg(values, args, 0)
		hi_word := inst.kind == .Pair_Hi
		cls := value_class(tt, inst.type)
		if src.class == .Pair_Float {
			return Reg{class = .Float, f = hi_word ? src.f2 : src.f}, true
		}
		return Reg{class = cls, i = hi_word ? src.i2 : src.i, f = 0}, true
	case .Call:
		callee := arg(values, args, 0)
		callee_idx := -1
		if int(inst.args_len) >= 1 && int(args[0]) < len(fn.values) {
			def := fn.values[int(args[0])].inst
			if def != max(u32) && int(def) < len(fn.insts) && fn.insts[int(def)].kind == .Proc_Addr {
				callee_idx = int(fn.insts[int(def)].int_value)
			}
		}
		if callee_idx < 0 {
			// Indirect call: a procedure value is the callee's index.
			v := arg(values, args, 0)
			if v.class != .Int || v.i < 0 || int(v.i) >= len(it.m.program.procs) {
				interp_error(it, "%s: indirect call target is not a procedure value", fn.name)
				return {}, false
			}
			callee_idx = int(v.i)
		}
		call_args := make([]Reg, len(args) - 1)
		defer delete(call_args)
		for a, i in args[1:] {
			call_args[i] = values[int(a)]
		}
		ret, call_ok := interp_exec_proc(it, callee_idx, call_args)
		if !call_ok {
			return {}, false
		}
		if inst.type != types.INVALID && value_class(tt, inst.type) == .Mem {
			// Small aggregate return: the callee returned the address of an
			// object in its own (now released) frame; copy the bytes into a
			// caller-owned temp, matching the selector's materialized temp.
			size := types.size_of(tt, inst.type)
			align := types.align_of(tt, inst.type)
			if align < 8 {
				align = 8
			}
			dst := align_up_u64(it.stack_top, u64(align))
			n := max(size, 1)
			if dst + u64(n) > it.stack_limit {
				interp_error(it, "%s: interpreter stack overflow", fn.name)
				return {}, false
			}
			it.stack_top = dst + u64((size + 7) &~ 7)
			if !interp_copy_bytes(it, dst, ret.i, size) {
				return {}, false
			}
			return Reg{class = .Int, i = dst}, true
		}
		return ret, true
	}
	interp_error(it, "%s: unsupported instruction %s", fn.name, inst.kind)
	return {}, false
}

@(private)
reg_int :: proc(it: ^Interp, type_id: types.ID, v: u64) -> Reg {
	k := types.kind_of(it.m.tt, type_id)
	return Reg{class = value_class(it.m.tt, type_id), i = normalize_int_bits(k, v)}
}

@(private)
reg_float :: proc(it: ^Interp, type_id: types.ID, v: f64) -> Reg {
	if types.kind_of(it.m.tt, type_id) == .F32 {
		return Reg{class = .Float, f = f64(f32(v))}
	}
	return Reg{class = .Float, f = v}
}

@(private)
mem_read_int :: proc(it: ^Interp, addr: u64, size: int) -> (v: u64, ok: bool) {
	if size <= 0 || addr > u64(len(it.memory)) || u64(size) > u64(len(it.memory)) - addr {
		interp_error(it, "invalid memory read at %#x (%d bytes)", addr, size)
		return 0, false
	}
	for i in 0 ..< size {
		v |= u64(it.memory[int(addr) + i]) << u64(8 * i)
	}
	return v, true
}

@(private)
mem_write_int :: proc(it: ^Interp, addr: u64, size: int, v: u64) -> bool {
	if size <= 0 || addr > u64(len(it.memory)) || u64(size) > u64(len(it.memory)) - addr {
		interp_error(it, "invalid memory write at %#x (%d bytes)", addr, size)
		return false
	}
	for i in 0 ..< size {
		it.memory[int(addr) + i] = u8(v >> u64(8 * i))
	}
	return true
}

@(private)
interp_copy_bytes :: proc(it: ^Interp, dst, src: u64, size: int) -> bool {
	if size <= 0 {
		return true
	}
	n := u64(size)
	if dst > u64(len(it.memory)) || n > u64(len(it.memory)) - dst ||
	   src > u64(len(it.memory)) || n > u64(len(it.memory)) - src {
		interp_error(it, "invalid memory copy dst=%#x src=%#x size=%d", dst, src, size)
		return false
	}
	// Forward byte copy, matching the direct emitter's emit_copy_bytes.
	for k in 0 ..< size {
		it.memory[int(dst) + k] = it.memory[int(src) + k]
	}
	return true
}

@(private)
interp_const_str :: proc(it: ^Interp, inst: ^Inst) -> Reg {
	tt := it.m.tt
	cls := value_class(tt, inst.type)
	key := string(inst.bytes)
	addr, ok := it.str_cache[key]
	if !ok {
		need := len(inst.bytes) + 2
		if it.const_top + u64(need) > it.const_limit {
			interp_error(it, "interpreter string pool exhausted")
			return Reg{class = cls}
		}
		addr = it.const_top
		for b, i in inst.bytes {
			it.memory[int(addr) + i] = b
		}
		it.const_top += u64(need)
		it.str_cache[key] = addr
	}
	if cls == .Pair_Int {
		str_ty := inst.type
		for types.is_distinct(tt, str_ty) {
			str_ty = types.elem_of(tt, str_ty)
		}
		elem := types.elem_of(tt, str_ty)
		esize := types.size_of(tt, elem)
		if esize <= 0 {
			esize = 1
		}
		return Reg{class = .Pair_Int, i = addr, i2 = u64(len(inst.bytes) / esize)}
	}
	return Reg{class = cls, i = addr}
}

// interp_is_pair reports whether a register holds a 2-word value.
@(private)
interp_is_pair :: proc(r: Reg) -> bool {
	return r.class == .Pair_Int || r.class == .Pair_Float
}

// interp_pair_u128 combines a Pair_Int register's words into one 128-bit
// integer (low word in Reg.i, high word in Reg.i2).
@(private)
interp_pair_u128 :: proc(r: Reg) -> u128 {
	return u128(r.i2) << 64 | u128(r.i)
}

// interp_pair_words returns the two machine words of a 2-word register:
// the GP words of a Pair_Int, the bit patterns of a Pair_Float's
// components. A one-word register's high word reads as zero.
@(private)
interp_pair_words :: proc(r: Reg) -> (lo, hi: u64) {
	if r.class == .Pair_Float {
		return transmute(u64)r.f, transmute(u64)r.f2
	}
	return r.i, r.i2
}

// interp_reg_pair builds a 2-word result of `type_id`'s class from two
// words, masking a narrow (9..15-byte) bit set's high word to its exact
// tail bits.
@(private)
interp_reg_pair :: proc(it: ^Interp, type_id: types.ID, lo, hi_in: u64) -> Reg {
	tt := it.m.tt
	hi := hi_in
	if value_class(tt, type_id) == .Pair_Float {
		return Reg{class = .Pair_Float, f = transmute(f64)lo, f2 = transmute(f64)hi}
	}
	if types.kind_of(tt, type_id) == .Bit_Set {
		if size := types.size_of(tt, type_id); size > 8 && size < 16 {
			hi &= (u64(1) << u64((size - 8) * 8)) - 1
		}
	}
	return Reg{class = .Pair_Int, i = lo, i2 = hi}
}

@(private)
interp_reg_pair_u128 :: proc(it: ^Interp, type_id: types.ID, v: u128) -> Reg {
	return interp_reg_pair(it, type_id, u64(v), u64(v >> 64))
}

@(private)
count_leading_zeros64 :: proc(v: u64) -> u64 {
	n := u64(0)
	for n < 64 && (v >> (63 - n)) & 1 == 0 {
		n += 1
	}
	return n
}

@(private)
count_trailing_zeros64 :: proc(v: u64) -> u64 {
	n := u64(0)
	for n < 64 && (v >> n) & 1 == 0 {
		n += 1
	}
	return n
}

@(private)
count_ones64 :: proc(v_in: u64) -> u64 {
	v := v_in
	n := u64(0)
	for v != 0 {
		v &= v - 1
		n += 1
	}
	return n
}

// interp_count_words returns an operand's words masked to its bit width
// (the operand type's storage width: 128 for a pair, at most 64 for a
// scalar) together with that width, for the count builtins.
@(private)
interp_count_words :: proc(it: ^Interp, operand_type: types.ID, r: Reg) -> (lo, hi: u64, bits: int) {
	tt := it.m.tt
	bits = types.size_of(tt, operand_type) * 8
	lo, hi = interp_pair_words(r)
	if bits < 64 {
		lo &= (u64(1) << u64(bits)) - 1
		hi = 0
	} else if bits > 64 && bits < 128 {
		hi &= (u64(1) << u64(bits - 64)) - 1
	}
	return
}

@(private)
interp_pair_icmp :: proc(pred: Cmp_Pred, a, b: Reg, is_bitset: bool) -> bool {
	if pred == .Eq {
		return a.i == b.i && a.i2 == b.i2
	}
	if pred == .Ne {
		return a.i != b.i || a.i2 != b.i2
	}
	if is_bitset {
		// Subset/superset ordering matches sel_pair_bitset_icmp.
		sub := (a.i &~ b.i) == 0 && (a.i2 &~ b.i2) == 0
		sup := (b.i &~ a.i) == 0 && (b.i2 &~ a.i2) == 0
		eq := a.i == b.i && a.i2 == b.i2
		#partial switch pred {
		case .Ult, .Lt: return sub && !eq
		case .Ule, .Le: return sub
		case .Ugt, .Gt: return sup && !eq
		case .Uge, .Ge: return sup
		}
		return false
	}
	signed := pred == .Lt || pred == .Le || pred == .Gt || pred == .Ge
	// Lexicographic: compare high words (signed or unsigned), then low words
	// as unsigned when the highs are equal.
	hi_cmp: int
	if signed {
		ha := i64(a.i2)
		hb := i64(b.i2)
		hi_cmp = ha < hb ? -1 : (ha > hb ? 1 : 0)
	} else {
		hi_cmp = a.i2 < b.i2 ? -1 : (a.i2 > b.i2 ? 1 : 0)
	}
	lo_cmp := a.i < b.i ? -1 : (a.i > b.i ? 1 : 0)
	order := hi_cmp if hi_cmp != 0 else lo_cmp
	#partial switch pred {
	case .Lt, .Ult: return order < 0
	case .Le, .Ule: return order <= 0
	case .Gt, .Ugt: return order > 0
	case .Ge, .Uge: return order >= 0
	}
	return false
}

// interp_mem_cmp evaluates a Mem_Cmp on the interpreter's byte memory,
// mirroring the backend helpers' contracts: Lex compares unsigned units and
// a shorter prefix sorts first; C_Str walks to the NUL unit with nil first.
@(private)
interp_mem_cmp :: proc(it: ^Interp, fn: ^Function, inst: ^Inst, a_ptr, b_ptr, a_len, b_len: u64) -> (r: Reg, ok: bool) {
	unit := u64(inst.size)
	if unit == 0 {
		interp_error(it, "%s: mem_cmp with a zero unit", fn.name)
		return {}, false
	}
	order := 0
	if Mem_Cmp_Mode(inst.op) == .C_Str {
		switch {
		case a_ptr == 0 && b_ptr == 0:
			order = 0
		case a_ptr == 0:
			order = -1
		case b_ptr == 0:
			order = 1
		case:
			off: u64
			for {
				av, ok_a := mem_read_int(it, a_ptr + off, int(unit))
				bv, ok_b := mem_read_int(it, b_ptr + off, int(unit))
				if !ok_a || !ok_b {
					return {}, false
				}
				if av != bv {
					order = av < bv ? -1 : 1
					break
				}
				if av == 0 {
					break
				}
				off += unit
			}
		}
	} else {
		n := min(a_len, b_len)
		for i: u64 = 0; i < n; i += 1 {
			av, ok_a := mem_read_int(it, a_ptr + i * unit, int(unit))
			bv, ok_b := mem_read_int(it, b_ptr + i * unit, int(unit))
			if !ok_a || !ok_b {
				return {}, false
			}
			if av != bv {
				order = av < bv ? -1 : 1
				break
			}
		}
		if order == 0 {
			order = a_len < b_len ? -1 : (a_len > b_len ? 1 : 0)
		}
	}
	return Reg{class = .Int, i = u64(i64(order))}, true
}

// interp_bytes_eq compares `size` raw bytes at two interpreter addresses.
@(private)
interp_bytes_eq :: proc(it: ^Interp, a, b: u64, size: int) -> (eq: bool, ok: bool) {
	if size <= 0 {
		return true, true
	}
	n := u64(size)
	if a > u64(len(it.memory)) || n > u64(len(it.memory)) - a ||
	   b > u64(len(it.memory)) || n > u64(len(it.memory)) - b {
		interp_error(it, "invalid memory read in deep_eq (%d bytes)", size)
		return false, false
	}
	ma := it.memory[int(a):int(a) + size]
	mb := it.memory[int(b):int(b) + size]
	for i in 0 ..< size {
		if ma[i] != mb[i] {
			return false, true
		}
	}
	return true, true
}

// interp_deep_eq_at evaluates the per-type equality helper's semantics (the
// backend's ensure_type_equal) on two objects in interpreter memory:
// field-wise structs (raw bytes for `#simple`/bit-fields), tag plus active
// variant for unions, length plus element-wise slices/dynamic arrays,
// content for strings/cstrings, IEEE for f32/f64 lanes, and raw bytes for
// every scalar kind (pointers compare by identity). Recursion follows the
// value, so cyclic types terminate on the finite object graph; a depth
// guard keeps a corrupt cyclic image from spinning.
@(private)
interp_deep_eq_at :: proc(it: ^Interp, ty: types.ID, a, b: u64, depth: int) -> (eq: bool, ok: bool) {
	if depth > 4096 {
		interp_error(it, "deep_eq recursion too deep")
		return false, false
	}
	tt := it.m.tt
	base := resolve_distinct_type(tt, ty)
	kind := types.kind_of(tt, base)
	size := types.size_of(tt, base)
	if size <= 0 {
		return true, true
	}
	#partial switch kind {
	case .F32:
		av, ok_a := mem_read_int(it, a, 4)
		bv, ok_b := mem_read_int(it, b, 4)
		if !ok_a || !ok_b { return false, false }
		return transmute(f32)u32(av) == transmute(f32)u32(bv), true
	case .F64:
		av, ok_a := mem_read_int(it, a, 8)
		bv, ok_b := mem_read_int(it, b, 8)
		if !ok_a || !ok_b { return false, false }
		return transmute(f64)av == transmute(f64)bv, true
	case .String:
		dpa, ok_a := mem_read_int(it, a, 8)
		la, ok_la := mem_read_int(it, a + 8, 8)
		dpb, ok_b := mem_read_int(it, b, 8)
		lb, ok_lb := mem_read_int(it, b + 8, 8)
		if !ok_a || !ok_la || !ok_b || !ok_lb { return false, false }
		if la != lb { return false, true }
		unit := 2 if types.info_of(tt, base).string_encoding == 1 else 1
		return interp_bytes_eq(it, dpa, dpb, int(la) * unit)
	case .CString:
		pa, ok_a := mem_read_int(it, a, 8)
		pb, ok_b := mem_read_int(it, b, 8)
		if !ok_a || !ok_b { return false, false }
		if pa == pb { return true, true }
		if pa == 0 || pb == 0 { return false, true }
		unit := 2 if types.info_of(tt, base).string_encoding == 1 else 1
		off: u64
		for {
			av, oka := mem_read_int(it, pa + off, unit)
			bv, okb := mem_read_int(it, pb + off, unit)
			if !oka || !okb { return false, false }
			if av != bv { return false, true }
			if av == 0 { return true, true }
			off += u64(unit)
		}
	case .Slice, .Dynamic:
		dpa, ok_a := mem_read_int(it, a, 8)
		la, ok_la := mem_read_int(it, a + 8, 8)
		dpb, ok_b := mem_read_int(it, b, 8)
		lb, ok_lb := mem_read_int(it, b + 8, 8)
		if !ok_a || !ok_la || !ok_b || !ok_lb { return false, false }
		if la != lb { return false, true }
		elem := types.elem_of(tt, base)
		esize := types.size_of(tt, elem)
		if esize <= 0 { return true, true }
		for i: u64 = 0; i < la; i += 1 {
			e, o := interp_deep_eq_at(it, elem, dpa + i * u64(esize), dpb + i * u64(esize), depth + 1)
			if !o || !e { return e, o }
		}
		return true, true
	case .Array, .Matrix, .Simd:
		info := types.info_of(tt, base)
		esize := types.size_of(tt, info.elem)
		if esize <= 0 { return true, true }
		for i in 0 ..< info.array_len {
			e, o := interp_deep_eq_at(it, info.elem, a + u64(i * esize), b + u64(i * esize), depth + 1)
			if !o || !e { return e, o }
		}
		return true, true
	case .Quaternion64, .Quaternion128, .Quaternion256:
		elem := types.elem_of(tt, base)
		esize := types.size_of(tt, elem)
		if esize <= 0 { return true, true }
		for i in 0 ..< 4 {
			e, o := interp_deep_eq_at(it, elem, a + u64(i * esize), b + u64(i * esize), depth + 1)
			if !o || !e { return e, o }
		}
		return true, true
	case .Complex64, .Complex128:
		elem := types.elem_of(tt, base)
		esize := types.size_of(tt, elem)
		if esize <= 0 { return true, true }
		for i in 0 ..< 2 {
			e, o := interp_deep_eq_at(it, elem, a + u64(i * esize), b + u64(i * esize), depth + 1)
			if !o || !e { return e, o }
		}
		return true, true
	case .Struct:
		data := types.struct_data(tt, base)
		if data.is_simple || data.is_bit_field {
			return interp_bytes_eq(it, a, b, size)
		}
		for f in data.fields {
			if types.size_of(tt, f.type) <= 0 { continue }
			e, o := interp_deep_eq_at(it, f.type, a + u64(f.offset), b + u64(f.offset), depth + 1)
			if !o || !e { return e, o }
		}
		return true, true
	case .Union:
		ud := types.union_data(tt, base)
		if ud.tag_size == 0 {
			if len(ud.variants) == 0 { return true, true }
			return interp_deep_eq_at(it, ud.variants[0], a, b, depth + 1)
		}
		ta, ok_a := mem_read_int(it, a + u64(ud.tag_offset), ud.tag_size)
		tb, ok_b := mem_read_int(it, b + u64(ud.tag_offset), ud.tag_size)
		if !ok_a || !ok_b { return false, false }
		if ta != tb { return false, true }
		if !ud.no_nil && ta == 0 { return true, true }
		idx := int(ta) if ud.no_nil else int(ta) - 1
		if idx < 0 || idx >= len(ud.variants) { return false, true }
		return interp_deep_eq_at(it, ud.variants[idx], a, b, depth + 1)
	}
	return interp_bytes_eq(it, a, b, size)
}

// interp_endian_be reports whether values of type_id use big-endian
// memory order (a bit set takes its underlying type's endianness, like
// the direct emitter's effective_endian).
@(private)
interp_endian_be :: proc(tt: ^types.Table, type_id: types.ID) -> bool {
	info := types.info_of(tt, type_id)
	if info.kind == .Bit_Set && info.key_elem != types.INVALID {
		return types.info_of(tt, info.key_elem).endian == 2
	}
	return info.endian == 2
}

// interp_bitset_chunk_swap permutes `size` bytes held little-endianly in v
// by the BE bit-set byte layout (whole-value reversal for scalar backings,
// per-element reversal for array backings). An involution: the same
// conversion serves loads and stores.
@(private)
interp_bitset_chunk_swap :: proc(v: u64, size: int, es: int) -> u64 {
	res: u64 = 0
	for i in 0 ..< size {
		b := (v >> uint(8 * i)) & 0xff
		res |= b << uint(8 * bitset_be_byte_pos(i, es, size))
	}
	return res
}

// interp_bitset_chunk_swap_word swaps the bytes within each es-byte chunk
// of one full machine word (es 2, 4 or 8).
@(private)
interp_bitset_chunk_swap_word :: proc(v: u64, es: int) -> u64 {
	res: u64 = 0
	for off := 0; off < 8; off += es {
		mask: u64 = ~u64(0) if es >= 8 else (u64(1) << uint(8 * es)) - 1
		chunk := (v >> uint(8 * off)) & mask
		res |= byte_swap(chunk, es) << uint(8 * off)
	}
	return res
}

// interp_bitset_image_permute_be permutes the BE bit-set segments of a
// little-endian logical byte image into their BE memory representation, in
// place (mirrors the direct emitter's bitset_image_permute_be).
@(private)
interp_bitset_image_permute_be :: proc(tt: ^types.Table, type_id: types.ID, buf: []u8, base: int, depth: int = 0) {
	if depth > 32 {
		return
	}
	sid := resolve_distinct_type(tt, type_id)
	k := types.kind_of(tt, sid)
	#partial switch k {
	case .Bit_Set:
		es := bitset_be_elem_size(tt, type_id)
		if es <= 1 {
			return
		}
		sz := types.size_of(tt, sid)
		if base < 0 || base + sz > len(buf) {
			return
		}
		tmp := make([]u8, sz)
		defer delete(tmp)
		copy(tmp, buf[base:base + sz])
		for i in 0 ..< sz {
			buf[base + bitset_be_byte_pos(i, es, sz)] = tmp[i]
		}
	case .Struct:
		for f in types.struct_data(tt, sid).fields {
			interp_bitset_image_permute_be(tt, f.type, buf, base + f.offset, depth + 1)
		}
	case .Array:
		info := types.info_of(tt, sid)
		ek := types.kind_of(tt, resolve_distinct_type(tt, info.elem))
		if ek != .Bit_Set && ek != .Struct && ek != .Array && ek != .Union {
			return
		}
		esz := types.size_of(tt, info.elem)
		if esz <= 0 {
			return
		}
		for i in 0 ..< info.array_len {
			interp_bitset_image_permute_be(tt, info.elem, buf, base + i * esz, depth + 1)
		}
	case .Union:
		udata := types.union_data(tt, sid)
		if udata.tag_size == 0 || udata.tag_size > 8 {
			return
		}
		tag_off := base + udata.tag_offset
		if tag_off < 0 || tag_off + udata.tag_size > len(buf) {
			return
		}
		tag: u64 = 0
		for i in 0 ..< udata.tag_size {
			tag |= u64(buf[tag_off + i]) << (8 * uint(i))
		}
		idx := i64(tag) if udata.no_nil else i64(tag) - 1
		if idx < 0 || idx >= i64(len(udata.variants)) {
			return
		}
		interp_bitset_image_permute_be(tt, udata.variants[idx], buf, base, depth + 1)
	}
}

@(private)
interp_load :: proc(it: ^Interp, addr: u64, type_id: types.ID) -> (r: Reg, ok: bool) {
	tt := it.m.tt
	k := types.kind_of(tt, type_id)
	cls := value_class(tt, type_id)
	if cls == .Mem {
		interp_error(it, "load of an aggregate value")
		return {}, false
	}
	if cls == .Vec128 {
		lo, ok1 := mem_read_int(it, addr, 8)
		hi, ok2 := mem_read_int(it, addr + 8, 8)
		if !ok1 || !ok2 {
			return {}, false
		}
		return Reg{class = .Vec128, i = lo, i2 = hi}, true
	}
	if cls == .Pair_Int || cls == .Pair_Float {
		lo, ok1 := mem_read_int(it, addr, 8)
		if !ok1 {
			return {}, false
		}
		hi: u64
		size := types.size_of(tt, type_id)
		if k == .Bit_Set && size > 8 && size < 16 {
			// 9..15-byte set: the high word is the exact tail bytes
			// zero-extended, not a whole second word (which would read past
			// the object).
			tail, ok2 := mem_read_int(it, addr + 8, size - 8)
			if !ok2 {
				return {}, false
			}
			hi = tail
		} else {
			h, ok2 := mem_read_int(it, addr + 8, 8)
			if !ok2 {
				return {}, false
			}
			hi = h
		}
		if es := bitset_be_elem_size(tt, type_id); es > 1 {
			// BE bit set: whole-value exchange for a scalar backing
			// spanning the pair, per-element chunk swaps otherwise.
			if es >= 16 {
				lo, hi = byte_swap(hi, 8), byte_swap(lo, 8)
			} else {
				lo = interp_bitset_chunk_swap_word(lo, es)
				hi = interp_bitset_chunk_swap_word(hi, es)
			}
		} else if interp_endian_be(tt, type_id) {
			if size == 16 {
				// Big-endian pair: the high word's bytes come first.
				lo, hi = byte_swap(hi, 8), byte_swap(lo, 8)
			} else {
				lo = byte_swap(lo, 8)
				hi = byte_swap(hi, 8)
			}
		}
		if cls == .Pair_Float {
			return Reg{class = .Pair_Float, f = transmute(f64)lo, f2 = transmute(f64)hi}, true
		}
		return Reg{class = .Pair_Int, i = lo, i2 = hi}, true
	}
	size := types.size_of(tt, type_id)
	if k == .F32 {
		v, read_ok := mem_read_int(it, addr, 4)
		if !read_ok {
			return {}, false
		}
		if interp_endian_be(tt, type_id) {
			v = byte_swap(v, 4)
		}
		return Reg{class = .Float, f = f64(transmute(f32)u32(v))}, true
	}
	if k == .F64 {
		v, read_ok := mem_read_int(it, addr, 8)
		if !read_ok {
			return {}, false
		}
		if interp_endian_be(tt, type_id) {
			v = byte_swap(v, 8)
		}
		return Reg{class = .Float, f = transmute(f64)v}, true
	}
	v, read_ok := mem_read_int(it, addr, size)
	if !read_ok {
		return {}, false
	}
	if es := bitset_be_elem_size(tt, type_id); es > 1 {
		v = interp_bitset_chunk_swap(v, size, es)
	} else if interp_endian_be(tt, type_id) {
		v = byte_swap(v, size)
	}
	return Reg{class = cls, i = normalize_int_bits(k, v)}, true
}

@(private)
interp_store :: proc(it: ^Interp, addr: u64, type_id: types.ID, r: Reg) -> bool {
	tt := it.m.tt
	k := types.kind_of(tt, type_id)
	cls := value_class(tt, type_id)
	if cls == .Mem {
		interp_error(it, "store of an aggregate value")
		return false
	}
	if cls == .Vec128 {
		if !mem_write_int(it, addr, 8, r.i) {
			return false
		}
		return mem_write_int(it, addr + 8, 8, r.i2)
	}
	if cls == .Pair_Int || cls == .Pair_Float {
		lo := r.i
		hi := r.i2
		if cls == .Pair_Float {
			lo = transmute(u64)r.f
			hi = transmute(u64)r.f2
		}
		size := types.size_of(tt, type_id)
		w_lo, w_hi := lo, hi
		if es := bitset_be_elem_size(tt, type_id); es > 1 {
			if es >= 16 {
				w_lo = byte_swap(hi, 8)
				w_hi = byte_swap(lo, 8)
			} else {
				w_lo = interp_bitset_chunk_swap_word(lo, es)
				w_hi = interp_bitset_chunk_swap_word(hi, es)
			}
		} else if interp_endian_be(tt, type_id) {
			if size == 16 {
				// Big-endian pair: the swapped high word goes first.
				w_lo = byte_swap(hi, 8)
				w_hi = byte_swap(lo, 8)
			} else {
				w_lo = byte_swap(lo, 8)
				w_hi = byte_swap(hi, 8)
			}
		}
		if !mem_write_int(it, addr, 8, w_lo) {
			return false
		}
		lo, hi = w_lo, w_hi
		if k == .Bit_Set && size > 8 && size < 16 {
			// 9..15-byte set: store only the exact tail bytes of the high
			// word, never a whole second word past the object.
			return mem_write_int(it, addr + 8, size - 8, hi)
		}
		return mem_write_int(it, addr + 8, 8, hi)
	}
	size := types.size_of(tt, type_id)
	if k == .F32 {
		bits := u64(transmute(u32)f32(r.f))
		if interp_endian_be(tt, type_id) {
			bits = byte_swap(bits, 4)
		}
		return mem_write_int(it, addr, 4, bits)
	}
	if k == .F64 {
		bits := transmute(u64)r.f
		if interp_endian_be(tt, type_id) {
			bits = byte_swap(bits, 8)
		}
		return mem_write_int(it, addr, 8, bits)
	}
	v := r.i
	if es := bitset_be_elem_size(tt, type_id); es > 1 {
		v = interp_bitset_chunk_swap(v, size, es)
	} else if interp_endian_be(tt, type_id) {
		v = byte_swap(v, size)
	}
	return mem_write_int(it, addr, size, v)
}

@(private)
byte_swap :: proc(v: u64, size: int) -> u64 {
	if size <= 1 {
		return v
	}
	if size == 2 {
		return u64(u16(v << 8 | v >> 8))
	}
	if size == 4 {
		return u64(u32(v << 24 | (v & 0xff00) << 8 | (v >> 8) & 0xff00 | v >> 24))
	}
	// 8 bytes (and the default): reverse all bytes.
	res := u64(0)
	for i in 0 ..< 8 {
		res = res << 8 | (v >> u64(8 * i)) & 0xff
	}
	return res
}

// interp_lane_word extracts lane `i` (of `esize` bytes) from a 16-byte value
// held as two machine words.
@(private)
interp_lane_word :: proc(words: [2]u64, i, esize: int) -> u64 {
	byte := i * esize
	v := words[byte / 8] >> u64((byte % 8) * 8)
	if esize < 8 {
		v &= (u64(1) << u64(esize * 8)) - 1
	}
	return v
}

// interp_float_pred applies a comparison predicate to float lanes with IEEE
// semantics: NaN is unordered, so only Ne matches it; -0.0 equals 0.0.
@(private)
interp_float_pred :: proc(a, b: f64, pred: Cmp_Pred) -> bool {
	if a != a || b != b {
		return pred == .Ne
	}
	#partial switch pred {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt, .Ult: return a < b
	case .Le, .Ule: return a <= b
	case .Gt, .Ugt: return a > b
	case .Ge, .Uge: return a >= b
	}
	return false
}

// interp_set_lane_word writes the low `esize` bytes of `v` into lane `i` of a
// 16-byte value held as two machine words.
@(private)
interp_set_lane_word :: proc(words: ^[2]u64, i, esize: int, v: u64) {
	mask := (u64(1) << u64(esize * 8)) - 1
	byte := i * esize
	sh := u64((byte % 8) * 8)
	words[byte / 8] = words[byte / 8] & ~(mask << sh) | (v & mask) << sh
}

// interp_vec_lane returns the lane facts of a 16-byte SIMD type (through
// distincts): element type, lane byte size, lane count and lane kind.
@(private)
interp_vec_lane :: proc(tt: ^types.Table, type_id: types.ID) -> (elem: types.ID, esize: int, lanes: int, kind: types.Kind, ok: bool) {
	t := type_id
	for types.is_distinct(tt, t) {
		t = types.elem_of(tt, t)
	}
	if types.kind_of(tt, t) != .Simd {
		return
	}
	info := types.info_of(tt, t)
	elem = info.elem
	esize = types.size_of(tt, elem)
	lanes = info.array_len
	kind = types.kind_of(tt, elem)
	if esize <= 0 || esize > 8 || esize&(esize - 1) != 0 || lanes <= 0 || lanes * esize != 16 {
		return elem, 0, 0, kind, false
	}
	return elem, esize, lanes, kind, true
}

// interp_lane_sign_extend sign-extends a lane word from its lane width.
@(private)
interp_lane_sign_extend :: proc(w: u64, esize: int) -> i64 {
	if esize >= 8 {
		return i64(w)
	}
	sh := u64(64 - esize * 8)
	return (i64(w) << sh) >> sh
}

// interp_lane_f64 decodes a float lane's bit pattern to a host f64 (f32 lanes
// widen exactly; the operation rounds back at the lane width on encode).
@(private)
interp_lane_f64 :: proc(w: u64, kind: types.Kind) -> f64 {
	#partial switch kind {
	case .F32:
		return f64(transmute(f32)u32(w))
	case .F16:
		return types.f16_bits_to_f64(u16(w))
	case:
		return transmute(f64)w
	}
}

// interp_lane_bits encodes a host f64 result back into a float lane's bit
// pattern at the lane width (f32 rounds to single precision).
@(private)
interp_lane_bits :: proc(v: f64, kind: types.Kind) -> u64 {
	#partial switch kind {
	case .F32:
		return u64(transmute(u32)f32(v))
	case .F16:
		return u64(types.f64_to_f16_bits(v))
	case:
		return transmute(u64)v
	}
}

// interp_vec_bin executes one scalar IR binary operation on Vec128 operands
// lane by lane, mirroring the packed MIR forms the selector emits (Vec_Add
// and friends) and, for the shapes selection declines (integer multiply,
// float-lane and f16-lane shifts), the direct emitter's lane loop. f16
// arithmetic never reaches here as a scalar op (lowering diverts it to the
// lane loop) and is declined with the selector's message.
@(private)
interp_vec_bin :: proc(it: ^Interp, fn: ^Function, inst: ^Inst, a, b: Reg, b_type: types.ID) -> (r: Reg, ok: bool) {
	tt := it.m.tt
	elem, esize, lanes, lane_kind, lane_ok := interp_vec_lane(tt, inst.type)
	is_shift := inst.kind == .Shl || inst.kind == .Shr || inst.kind == .Sar
	if !lane_ok {
		interp_error(it, "%s: unsupported vector element type (%v)", fn.name, inst.kind)
		return {}, false
	}
	if a.class != .Vec128 || (!is_shift && b.class != .Vec128) {
		interp_error(it, "%s: scalar operand to a vector operation (%v)", fn.name, inst.kind)
		return {}, false
	}
	// Bitwise ops are lane-agnostic whole-word operations on the patterns.
	#partial switch inst.kind {
	case .And:
		return Reg{class = .Vec128, i = a.i & b.i, i2 = a.i2 & b.i2}, true
	case .Or:
		return Reg{class = .Vec128, i = a.i | b.i, i2 = a.i2 | b.i2}, true
	case .Xor:
		return Reg{class = .Vec128, i = a.i ~ b.i, i2 = a.i2 ~ b.i2}, true
	}
	is_float := lane_kind == .F32 || lane_kind == .F64
	is_half := lane_kind == .F16
	if is_half {
		#partial switch inst.kind {
		case .Add, .Sub, .Mul, .SDiv, .UDiv, .SRem, .URem, .FAdd, .FSub, .FMul, .FDiv:
			interp_error(it, "%s: f16 vector operation (%v)", fn.name, inst.kind)
			return {}, false
		}
	} else if is_float {
		#partial switch inst.kind {
		case .Add, .Sub, .Mul, .SDiv, .UDiv, .FAdd, .FSub, .FMul, .FDiv, .Shl, .Shr, .Sar:
		case:
			interp_error(it, "%s: unsupported float vector operation (%v)", fn.name, inst.kind)
			return {}, false
		}
	} else if !types.is_integer(tt, elem) {
		interp_error(it, "%s: unsupported vector element type (%v)", fn.name, inst.kind)
		return {}, false
	}
	b_esize := esize
	if b.class == .Vec128 {
		_, bes, _, _, bok := interp_vec_lane(tt, b_type)
		if !bok {
			interp_error(it, "%s: unsupported vector element type (%v)", fn.name, inst.kind)
			return {}, false
		}
		b_esize = bes
	}
	aw := [2]u64{a.i, a.i2}
	bw := [2]u64{b.i, b.i2}
	out: [2]u64
	for i in 0 ..< lanes {
		av := interp_lane_word(aw, i, esize)
		if is_float && !is_shift {
			af := interp_lane_f64(av, lane_kind)
			bf := interp_lane_f64(interp_lane_word(bw, i, esize), lane_kind)
			res: f64
			#partial switch inst.kind {
			case .Add, .FAdd: res = af + bf
			case .Sub, .FSub: res = af - bf
			case .Mul, .FMul: res = af * bf
			case .SDiv, .UDiv, .FDiv: res = af / bf
			case:
				interp_error(it, "%s: unsupported float vector operation (%v)", fn.name, inst.kind)
				return {}, false
			}
			interp_set_lane_word(&out, i, esize, interp_lane_bits(res, lane_kind))
			continue
		}
		if is_shift {
			// The packed encoder and the direct emitter's lane loop agree:
			// the lane widens to 64 bits (sign-extended for Sar), the
			// count is masked to 6 bits, and the result truncates back.
			cnt: u64
			if b.class == .Vec128 {
				cnt = interp_lane_word(bw, i, b_esize)
			} else if b.class == .Float {
				if types.kind_of(tt, b_type) == .F32 {
					cnt = u64(transmute(u32)f32(b.f))
				} else {
					cnt = transmute(u64)b.f
				}
			} else {
				cnt = b.i
			}
			cnt &= 63
			res: u64
			#partial switch inst.kind {
			case .Shl: res = av << cnt
			case .Shr: res = av >> cnt
			case .Sar: res = u64(interp_lane_sign_extend(av, esize) >> cnt)
			}
			interp_set_lane_word(&out, i, esize, res)
			continue
		}
		bv := interp_lane_word(bw, i, esize)
		res: u64
		#partial switch inst.kind {
		case .Add, .FAdd: res = av + bv
		case .Sub, .FSub: res = av - bv
		case .Mul, .FMul: res = av * bv
		case .SDiv, .SRem:
			sa := i128(interp_lane_sign_extend(av, esize))
			sb := i128(interp_lane_sign_extend(bv, esize))
			if sb == 0 {
				interp_error(it, "%s: integer %s by zero in lane %d (%v)", fn.name, inst.kind == .SDiv ? "division" : "remainder", i, inst.kind)
				return {}, false
			}
			res = u64(sa / sb) if inst.kind == .SDiv else u64(sa % sb)
		case .UDiv, .URem:
			if bv == 0 {
				interp_error(it, "%s: integer %s by zero in lane %d (%v)", fn.name, inst.kind == .UDiv ? "division" : "remainder", i, inst.kind)
				return {}, false
			}
			res = av / bv if inst.kind == .UDiv else av % bv
		case:
			interp_error(it, "%s: unsupported vector operation (%v)", fn.name, inst.kind)
			return {}, false
		}
		interp_set_lane_word(&out, i, esize, res)
	}
	return Reg{class = .Vec128, i = out[0], i2 = out[1]}, true
}

// interp_vec_neg negates a Vec128 lane by lane: integer lanes wrap, float
// (and half) lanes flip their sign bit, matching the direct emitter. The
// selector declines vector unary operations, so compiled code falls back to
// the direct emitter for these shapes; the interpreter still executes them.
@(private)
interp_vec_neg :: proc(it: ^Interp, fn: ^Function, inst: ^Inst, a: Reg) -> (r: Reg, ok: bool) {
	tt := it.m.tt
	elem, esize, lanes, lane_kind, lane_ok := interp_vec_lane(tt, inst.type)
	if !lane_ok {
		interp_error(it, "%s: unsupported vector element type (%v)", fn.name, inst.kind)
		return {}, false
	}
	is_float_bits := lane_kind == .F32 || lane_kind == .F64 || lane_kind == .F16
	if inst.kind == .FNeg && !is_float_bits {
		interp_error(it, "%s: float negation of a vector value", fn.name)
		return {}, false
	}
	if !is_float_bits && !types.is_integer(tt, elem) {
		// A non-integer, non-float lane kind (bool) has no negation.
		interp_error(it, "%s: unsupported vector element type (%v)", fn.name, inst.kind)
		return {}, false
	}
	aw := [2]u64{a.i, a.i2}
	out: [2]u64
	for i in 0 ..< lanes {
		w := interp_lane_word(aw, i, esize)
		res: u64
		if is_float_bits {
			res = w ~ (u64(1) << u64(esize * 8 - 1))
		} else {
			res = 0 - w
		}
		interp_set_lane_word(&out, i, esize, res)
	}
	return Reg{class = .Vec128, i = out[0], i2 = out[1]}, true
}

// interp_vec_shuffle executes a Vec_Shuffle: the packed pshufd form (imm8
// dword selector over one source) and the general lane form (per-lane source
// indices over the concatenated sources), as the selector expands them.
@(private)
interp_vec_shuffle :: proc(it: ^Interp, fn: ^Function, inst: ^Inst, args: []Value_ID, values: []Reg) -> (r: Reg, ok: bool) {
	word_of :: proc(values: []Reg, args: []Value_ID, i: int) -> Reg {
		if i >= len(args) || int(args[i]) >= len(values) {
			return Reg{}
		}
		return values[int(args[i])]
	}
	if inst.bytes == nil {
		if len(args) != 1 || word_of(values, args, 0).class != .Vec128 {
			interp_error(it, "%s: vec_shuffle of a non-vector value", fn.name)
			return {}, false
		}
		src := word_of(values, args, 0)
		sw := [2]u64{src.i, src.i2}
		out: [2]u64
		for i in 0 ..< 4 {
			sel := int((inst.op >> u8(2 * i)) & 3)
			interp_set_lane_word(&out, i, 4, interp_lane_word(sw, sel, 4))
		}
		return Reg{class = .Vec128, i = out[0], i2 = out[1]}, true
	}
	esize := int(inst.size)
	if esize <= 0 || esize > 8 || esize&(esize - 1) != 0 || 16 % esize != 0 {
		interp_error(it, "%s: unsupported general shuffle (%v)", fn.name, inst.kind)
		return {}, false
	}
	lanes := 16 / esize
	if len(inst.bytes) != lanes {
		interp_error(it, "%s: unsupported general shuffle (%v)", fn.name, inst.kind)
		return {}, false
	}
	for a in args {
		if values[int(a)].class != .Vec128 {
			interp_error(it, "%s: general shuffle of a non-vector operand", fn.name)
			return {}, false
		}
	}
	out: [2]u64
	for idxb, j in inst.bytes {
		idx := int(idxb)
		s := idx / lanes
		l := idx % lanes
		if s < 0 || s >= len(args) {
			interp_error(it, "%s: vec_shuffle lane out of range", fn.name)
			return {}, false
		}
		sv := values[int(args[s])]
		sw := [2]u64{sv.i, sv.i2}
		interp_set_lane_word(&out, j, esize, interp_lane_word(sw, l, esize))
	}
	return Reg{class = .Vec128, i = out[0], i2 = out[1]}, true
}

// interp_vec_reduce folds every lane of a 16-byte vector to one scalar lane,
// mirroring the backend: float lanes fold with their scalar operations (f32
// rounds per step; min/max keep the second operand on NaN or equality, like
// minss/maxss), integer and half lanes fold at 64 bits (sign-extended for
// signed lanes) and normalize to the lane width once.
@(private)
interp_vec_reduce :: proc(it: ^Interp, inst: ^Inst, a: Reg) -> (r: Reg, ok: bool) {
	if a.class != .Vec128 {
		interp_error(it, "vec_reduce of a non-vector value")
		return {}, false
	}
	tt := it.m.tt
	res_ty := inst.type
	lane := types.kind_of(tt, res_ty)
	esize := types.size_of(tt, res_ty)
	if esize <= 0 || esize > 8 || 16 % esize != 0 {
		interp_error(it, "vec_reduce of unsupported lane size %d", esize)
		return {}, false
	}
	lanes := 16 / esize
	words := [2]u64{a.i, a.i2}
	op := Vec_Reduce_Op(inst.op)
	if lane == .F32 || lane == .F64 {
		is_f32 := lane == .F32
		acc: f64
		for i in 0 ..< lanes {
			w := interp_lane_word(words, i, esize)
			v := is_f32 ? f64(transmute(f32)u32(w)) : transmute(f64)w
			if i == 0 {
				acc = v
				continue
			}
			#partial switch op {
			case .Add:
				acc = is_f32 ? f64(f32(acc + v)) : acc + v
			case .Mul:
				acc = is_f32 ? f64(f32(acc * v)) : acc * v
			case .Min:
				acc = acc < v ? acc : v
			case .Max:
				acc = acc > v ? acc : v
			case:
			}
		}
		return reg_float(it, res_ty, acc), true
	}
	signed := types.is_signed_integer(tt, res_ty)
	acc: i64
	for i in 0 ..< lanes {
		w := interp_lane_word(words, i, esize)
		v := i64(w)
		if esize < 8 && signed {
			sh := u64(64 - esize * 8)
			v = (i64(w) << sh) >> sh
		}
		if i == 0 {
			acc = v
			continue
		}
		#partial switch op {
		case .Add:
			acc = acc + v
		case .Mul:
			acc = acc * v
		case .And:
			acc = acc & v
		case .Or:
			acc = acc | v
		case .Xor:
			acc = acc ~ v
		case .Min:
			if signed { acc = acc <= v ? acc : v } else { acc = u64(acc) <= u64(v) ? acc : v }
		case .Max:
			if signed { acc = acc >= v ? acc : v } else { acc = u64(acc) >= u64(v) ? acc : v }
		}
	}
	return reg_int(it, res_ty, u64(acc)), true
}

// interp_int_pred applies a comparison predicate to integer lanes of `esize`
// bytes: signed predicates sign-extend from the lane width.
@(private)
interp_int_pred :: proc(a, b: u64, pred: Cmp_Pred, esize: int) -> bool {
	sa := i64(a)
	sb := i64(b)
	if bits := esize * 8; bits < 64 {
		sh := u64(64 - bits)
		sa = (i64(a) << sh) >> sh
		sb = (i64(b) << sh) >> sh
	}
	#partial switch pred {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt: return sa < sb
	case .Le: return sa <= sb
	case .Gt: return sa > sb
	case .Ge: return sa >= sb
	case .Ult: return a < b
	case .Ule: return a <= b
	case .Ugt: return a > b
	case .Uge: return a >= b
	}
	return false
}

// interp_vec_cmp evaluates a lane-wise vector comparison on two 16-byte
// Vec128 words, producing the all-ones/zero mask the backend's Vec_Cmp
// encodes.
@(private)
interp_vec_cmp :: proc(it: ^Interp, inst: ^Inst, a, b: Reg) -> (r: Reg, ok: bool) {
	if a.class != .Vec128 || b.class != .Vec128 {
		interp_error(it, "vec_cmp of a non-vector value")
		return {}, false
	}
	tt := it.m.tt
	ty := inst.type
	for types.is_distinct(tt, ty) {
		ty = types.elem_of(tt, ty)
	}
	info := types.info_of(tt, ty)
	esize := types.size_of(tt, info.elem)
	lane := types.kind_of(tt, info.elem)
	pred := Cmp_Pred(inst.op)
	if esize <= 0 || esize > 8 || esize & (esize - 1) != 0 {
		interp_error(it, "vec_cmp of unsupported lane size %d", esize)
		return {}, false
	}
	a_words := [2]u64{a.i, a.i2}
	b_words := [2]u64{b.i, b.i2}
	out: [2]u64
	for i in 0 ..< info.array_len {
		av := interp_lane_word(a_words, i, esize)
		bv := interp_lane_word(b_words, i, esize)
		held: bool
		#partial switch lane {
		case .F32:
			held = interp_float_pred(f64(transmute(f32)u32(av)), f64(transmute(f32)u32(bv)), pred)
		case .F64:
			held = interp_float_pred(transmute(f64)av, transmute(f64)bv, pred)
		case .F16:
			held = interp_float_pred(types.f16_bits_to_f64(u16(av)), types.f16_bits_to_f64(u16(bv)), pred)
		case:
			held = interp_int_pred(av, bv, pred, esize)
		}
		if held {
			bits: u64
			for _ in 0 ..< esize {
				bits = bits << 8 | 0xff
			}
			byte := i * esize
			out[byte / 8] |= bits << u64((byte % 8) * 8)
		}
	}
	return Reg{class = .Vec128, i = out[0], i2 = out[1]}, true
}
