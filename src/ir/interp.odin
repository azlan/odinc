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
// two machine words), field/element pointers, br/cond_br/ret/phi, and direct
// calls (including recursion).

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
		copy(it.memory[int(addr):int(addr) + len(g.aggregate_bytes)], g.aggregate_bytes)
		return
	}
	if len(g.inits) > 0 {
		// Runtime-initialized descriptor (string/pointer/slice): the M8.1
		// lowering rejects programs that read it, so leaving zeros is safe.
		return
	}
	if is_float_scalar(k) {
		if k == .F32 {
			_ = mem_write_int(it, addr, 4, u64(transmute(u32)f32(g.float_value)))
		} else {
			_ = mem_write_int(it, addr, 8, transmute(u64)g.float_value)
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
		if types.info_of(tt, g.type).endian == 2 {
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
		if cls == .Pair_Int {
			return Reg{class = .Pair_Int, i = inst.int_value}, true
		}
		return Reg{class = cls, i = inst.int_value}, true
	case .Const_Float:
		return Reg{class = .Float, f = inst.float_value}, true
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
		return reg_int(it, inst.type, arg(values, args, 0).i + arg(values, args, 1).i), true
	case .Sub:
		return reg_int(it, inst.type, arg(values, args, 0).i - arg(values, args, 1).i), true
	case .Mul:
		return reg_int(it, inst.type, arg(values, args, 0).i * arg(values, args, 1).i), true
	case .SDiv:
		a := i128(i64(arg(values, args, 0).i))
		b := i128(i64(arg(values, args, 1).i))
		if b == 0 {
			interp_error(it, "%s: integer division by zero", fn.name)
			return {}, false
		}
		return reg_int(it, inst.type, u64(a / b)), true
	case .UDiv:
		a := arg(values, args, 0).i
		b := arg(values, args, 1).i
		if b == 0 {
			interp_error(it, "%s: integer division by zero", fn.name)
			return {}, false
		}
		return reg_int(it, inst.type, a / b), true
	case .SRem:
		a := i128(i64(arg(values, args, 0).i))
		b := i128(i64(arg(values, args, 1).i))
		if b == 0 {
			interp_error(it, "%s: integer remainder by zero", fn.name)
			return {}, false
		}
		return reg_int(it, inst.type, u64(a % b)), true
	case .URem:
		a := arg(values, args, 0).i
		b := arg(values, args, 1).i
		if b == 0 {
			interp_error(it, "%s: integer remainder by zero", fn.name)
			return {}, false
		}
		return reg_int(it, inst.type, a % b), true
	case .And:
		return reg_int(it, inst.type, arg(values, args, 0).i & arg(values, args, 1).i), true
	case .Or:
		return reg_int(it, inst.type, arg(values, args, 0).i | arg(values, args, 1).i), true
	case .Xor:
		return reg_int(it, inst.type, arg(values, args, 0).i ~ arg(values, args, 1).i), true
	case .Shl:
		return reg_int(it, inst.type, arg(values, args, 0).i << (arg(values, args, 1).i & 63)), true
	case .Shr:
		return reg_int(it, inst.type, arg(values, args, 0).i >> (arg(values, args, 1).i & 63)), true
	case .Sar:
		return reg_int(it, inst.type, u64(i64(arg(values, args, 0).i) >> (arg(values, args, 1).i & 63))), true
	case .Neg:
		return reg_int(it, inst.type, 0 - arg(values, args, 0).i), true
	case .Not:
		return reg_int(it, inst.type, ~arg(values, args, 0).i), true
	case .Popcount:
		v := arg(values, args, 0).i
		bits := types.size_of(it.m.tt, fn.values[int(args[0])].type) * 8
		if bits > 0 && bits < 64 {
			v &= (u64(1) << u64(bits)) - 1
		}
		count := u64(0)
		for v != 0 {
			v &= v - 1
			count += 1
		}
		return reg_int(it, inst.type, count), true
	case .Byte_Swap:
		v := arg(values, args, 0).i
		bits := types.size_of(it.m.tt, inst.type) * 8
		bytes := bits / 8
		res := u64(0)
		for i in 0 ..< bytes {
			res = (res << 8) | ((v >> (8 * u64(i))) & 0xff)
		}
		return reg_int(it, inst.type, res), true
	case .FAdd:
		return reg_float(it, inst.type, arg(values, args, 0).f + arg(values, args, 1).f), true
	case .FSub:
		return reg_float(it, inst.type, arg(values, args, 0).f - arg(values, args, 1).f), true
	case .FMul:
		return reg_float(it, inst.type, arg(values, args, 0).f * arg(values, args, 1).f), true
	case .FDiv:
		return reg_float(it, inst.type, arg(values, args, 0).f / arg(values, args, 1).f), true
	case .FNeg:
		return reg_float(it, inst.type, -arg(values, args, 0).f), true
	case .Sqrt:
		return reg_float(it, inst.type, math.sqrt(arg(values, args, 0).f)), true
	case .ICmp:
		av := arg(values, args, 0)
		bv := arg(values, args, 1)
		res: bool
		if av.class == .Pair_Int {
			res = interp_pair_icmp(Cmp_Pred(inst.op), av, bv, types.kind_of(tt, fn.values[int(args[0])].type) == .Bit_Set)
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
	case .Select:
		cond := arg(values, args, 0)
		if cond.i != 0 {
			return arg(values, args, 1), true
		}
		return arg(values, args, 2), true
	case .Ext, .Trunc:
		k := types.kind_of(tt, inst.type)
		return reg_int(it, inst.type, arg(values, args, 0).i), true
	case .SIToFP:
		return reg_float(it, inst.type, f64(i64(arg(values, args, 0).i))), true
	case .UIToFP:
		return reg_float(it, inst.type, f64(arg(values, args, 0).i)), true
	case .FPToSI:
		v := i64(arg(values, args, 0).f)
		return reg_int(it, inst.type, u64(v)), true
	case .FPToUI:
		v := u64(i64(arg(values, args, 0).f))
		return reg_int(it, inst.type, v), true
	case .FPExt:
		src := arg(values, args, 0)
		if src.class == .Int {
			// f16 is the raw 16-bit pattern in an integer word (the only
			// integer-class source of a float extension).
			return reg_float(it, inst.type, types.f16_bits_to_f64(u16(src.i))), true
		}
		return reg_float(it, inst.type, src.f), true
	case .FPTrunc:
		src := arg(values, args, 0)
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
	case .Vec_Select:
		// Bitwise select: mask lanes are all ones or all zeros.
		m := arg(values, args, 0)
		x := arg(values, args, 1)
		y := arg(values, args, 2)
		return Reg{class = .Vec128, i = (x.i & m.i) | (y.i & ~m.i), i2 = (x.i2 & m.i2) | (y.i2 & ~m.i2)}, true
	case .Alloca:
		align := u64(inst.align)
		if align == 0 {
			align = 8
		}
		addr := align_up_u64(it.stack_top, align)
		size := u64(inst.size)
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
	case .Atomic_RMW:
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
		}
		if !interp_store(it, addr, inst.type, new) {
			return {}, false
		}
		return old, true
	case .Atomic_CAS:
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
		if types.info_of(tt, type_id).endian == 2 {
			lo = byte_swap(lo, 8)
			hi = byte_swap(hi, 8)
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
		return Reg{class = .Float, f = f64(transmute(f32)u32(v))}, true
	}
	if k == .F64 {
		v, read_ok := mem_read_int(it, addr, 8)
		if !read_ok {
			return {}, false
		}
		return Reg{class = .Float, f = transmute(f64)v}, true
	}
	v, read_ok := mem_read_int(it, addr, size)
	if !read_ok {
		return {}, false
	}
	if types.info_of(tt, type_id).endian == 2 {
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
		if types.info_of(tt, type_id).endian == 2 {
			lo = byte_swap(lo, 8)
			hi = byte_swap(hi, 8)
		}
		if !mem_write_int(it, addr, 8, lo) {
			return false
		}
		size := types.size_of(tt, type_id)
		if k == .Bit_Set && size > 8 && size < 16 {
			// 9..15-byte set: store only the exact tail bytes of the high
			// word, never a whole second word past the object.
			return mem_write_int(it, addr + 8, size - 8, hi)
		}
		return mem_write_int(it, addr + 8, 8, hi)
	}
	size := types.size_of(tt, type_id)
	if k == .F32 {
		return mem_write_int(it, addr, 4, u64(transmute(u32)f32(r.f)))
	}
	if k == .F64 {
		return mem_write_int(it, addr, 8, transmute(u64)r.f)
	}
	v := r.i
	if types.info_of(tt, type_id).endian == 2 {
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

// interp_vec_reduce folds every lane of a 16-byte vector to one scalar lane,
// mirroring the backend: float lanes fold with their scalar operations (f32
// rounds per step; min/max keep the second operand on NaN or equality, like
// minss/maxss), integer and half lanes fold at 64 bits (sign-extended for
// signed lanes) and normalize to the lane width once.
@(private)
interp_vec_reduce :: proc(it: ^Interp, inst: ^Inst, a: Reg) -> (r: Reg, ok: bool) {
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
