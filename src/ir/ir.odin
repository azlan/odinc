package ir

import "../arena"
import "../types"

// Minimal typed SSA/CFG intermediate representation.
//
// This is the skeleton of the M8 optimizing backend described in
// docs/qbe_backend_design.md. It is intentionally not wired into the pipeline:
// the direct x86-64 emitter stays the only active backend. The IR exists for
// one procedure at a time and is discarded after emission.
//
// Design notes:
// - Every value carries a types.ID; the shared type table owns layout.
// - Val_Class is the machine representation: 1-2 register words or a memory
//   address (aggregates).
// - Instructions live in one flat per-function array; blocks own index lists.
// - Operands live in a flat per-function array; an instruction stores a
//   (start, length) range. No per-instruction allocations.
// - Phi instructions sit at the top of a block; the terminator is last.

Value_ID :: distinct u32
Block_ID :: distinct u32

INVALID_VALUE :: Value_ID(0xffff_ffff)
INVALID_BLOCK :: Block_ID(0xffff_ffff)

// Machine representation of a value. Types.ID says what it means; Val_Class
// says how many machine words are needed to hold it.
Val_Class :: enum u8 {
	Invalid,
	Int,        // 1 GP word
	Float,      // 1 SSE word
	Pair_Int,   // 2 GP words
	Pair_Float, // 2 SSE words
	Mem,        // address of an in-memory object
	Vec128,     // one 16-byte SIMD value: one XMM register
}

Inst_Kind :: enum u8 {
	Invalid,

	// Constants and SSA bookkeeping.
	Const_Int,
	Const_Float,
	Const_Str,
	Global_Addr,
	Proc_Addr,
	Hasher_Addr, // address of the generated type hasher for the type in int_value
	Map_Info,  // address of the runtime map info for the map type in int_value
	Type_Info, // address of the runtime type info for the type in int_value
	Type_Info_Dynamic, // runtime type id lookup: args = index; result = type info
	Undef,
	Phi,
	Copy,
	Select,

	// Integer arithmetic and bits.
	Add,
	Sub,
	Mul,
	SDiv,
	UDiv,
	SRem,
	URem,
	And,
	Or,
	Xor,
	Shl,
	Shr,
	Sar,
	Neg,
	Not,
	Clz, // count leading zeros within the operand type's bit width
	Ctz, // count trailing zeros within the operand type's bit width
	Popcount, // count one bits within the operand type's bit width
	Byte_Swap, // reverse the operand's bytes within its bit width

	// Floating point arithmetic.
	FAdd,
	FSub,
	FMul,
	FDiv,
	FNeg,
	Sqrt, // IEEE square root of the first operand (scalar f32/f64 only)

	// Comparisons.
	ICmp,
	FCmp,

	// Conversions.
	Ext,
	Trunc,
	Bitcast,
	SIToFP,
	UIToFP,
	FPToSI,
	FPToUI,
	FPExt,
	FPTrunc,

	// Memory. Alloca reserves a stack object of `size` bytes (immediate) at
	// `align` alignment; a runtime size is `size == -1` with the byte count
	// as the single operand (the user's intrinsics.alloca). A runtime
	// alignment rides as the second operand (size == -1, align == 0).
	Alloca,
	Load,
	Store,
	Blit,
	Mem_Zero,
	Mem_Copy_Dyn, // args = dst, src, byte count value (runtime size)
	Mem_Zero_Dyn, // args = ptr, byte count value (runtime size)
	Elem_Ptr,
	Field_Ptr,

	// Atomic memory operations. x86-64 gives seq_cst for the lock-prefixed
	// read-modify-writes and acquire/release for plain word loads/stores, so
	// the memory order carried by the source is not an IR operand.
	Atomic_Load,  // args = ptr; result = value
	Atomic_Store, // args = ptr, value
	Atomic_RMW,   // op = Atomic_RMW_Op; args = ptr, value; result = old value
	Atomic_CAS,   // args = ptr, expected, new; result = old memory value
	Atomic_Fence, // no operands, no result (x86 has no instruction for it)

	// Two-word values.
	Make_Pair,
	Pair_Lo,
	Pair_Hi,

	// 16-byte SIMD (Vec128 values).
	Vec_Shuffle, // op = imm8 lane selector within one source (pshufd form);
	             // bytes != nil: general lane shuffle (size = lane bytes)
	Vec_Cmp,     // op = Cmp_Pred; args = x, y; result = mask vector
	Vec_Select,  // args = mask, a, b; result = mask ? a : b per lane
	Vec_Reduce,  // op = Vec_Reduce_Op; args = x; result = lane scalar

	// Calls.
	Call,

	// System call: args = the number, then up to six arguments; the result
	// (if any) is the return word.
	Syscall,

	// Machine-state builtins (the direct emitter expands these inline at the
	// call site). Stack_Addr reads rsp or walks the rbp chain: op = Stack_Source
	// and int_value is the frame level. Cpuid/Xgetbv write their results into
	// the buffer passed as the last argument (int_value packs the per-result
	// slot offsets, 16 bits each, in result order). Debug_Trap is int3.
	Stack_Addr,
	Read_Cycle_Counter,
	Cpuid,
	Xgetbv,
	Debug_Trap,

	// Control flow.
	Br,
	Cond_Br,
	Switch,
	Ret,
	Unreachable,
	Trap, // op = Trap_Reason: runtime check failed

	// Content comparison of two memory sequences, lowered to one call to a
	// shared backend helper instead of an inline loop per site (M8.127).
	// args = a_ptr, b_ptr, a_len, b_len (lengths in units); size = unit size
	// in bytes (1, 2, 4 or 8); op = Mem_Cmp_Mode. Result (INT) is -1, 0 or 1.
	Mem_Cmp,

	// Deep equality of two objects at addresses, lowered to one call to the
	// per-type equality helper (`ensure_type_equal` in the x64 backend).
	// args = lhs_addr, rhs_addr; int_value = the compared type (a types.ID).
	// Result (INT) is 1 when equal and 0 otherwise. Lowering emits this only
	// where the inline deep-equality expansion cannot terminate (a type
	// already on its expansion path - a cyclic type graph - or past its
	// depth cap) and for dynamic-array fields, whose header word layout the
	// element-wise helper already handles.
	Deep_Eq,
}

// Mem_Cmp_Mode selects the sequence semantics of a Mem_Cmp result.
Mem_Cmp_Mode :: enum u8 {
	Lex,   // unsigned lexicographic over units; a shorter prefix sorts first
	C_Str, // NUL-terminated units (cstring/cstring16): lengths ignored, nil sorts first
}

// Vec_Reduce_Op selects the horizontal reduction of a vector to a lane. The
// order matches the checked node's or_index (add, mul, min, max, and, or, xor).
// Atomic_RMW_Op is the read-modify-write operation (the checked tree's
// atomic intrinsic index 0..5, plus Nand for index 9; the enum value does
// not coincide with the checked index for Nand).
Atomic_RMW_Op :: enum u8 {
	Add,
	Sub,
	And,
	Or,
	Xor,
	Xchg,
	Nand,
}

Vec_Reduce_Op :: enum u8 {
	Add,
	Mul,
	Min,
	Max,
	And,
	Or,
	Xor,
}

// Stack_Source selects which machine address a Stack_Addr instruction reads
// (the checked call's or_index, matching the direct emitter).
Stack_Source :: enum u8 {
	Stack_Pointer,            // rsp
	Frame_Address,            // rbp, walked `level` frames up
	Return_Address,           // the return address of the selected frame
	Address_Of_Return_Address, // the address of that return address
}

Cmp_Pred :: enum u8 {
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	Ult,
	Ule,
	Ugt,
	Uge,
}

// A single instruction. Operands are a range into Function.operands, so an
// instruction is plain data and can be copied or reordered freely.
Inst :: struct {
	kind: Inst_Kind,
	type: types.ID, // result type; types.INVALID for void
	op:   u8,       // sub-opcode: Cmp_Pred, signed flag for Ext, ...
	// Result value, or INVALID_VALUE for instructions with no result.
	result:     Value_ID,
	args_start: u32,
	args_len:   u16,
	// Phi only: range into Function.phi_preds, parallel to the arguments.
	preds_start: u32,
	// Constant payloads.
	int_value:   u64,
	float_value: f64,
	// Static layout facts: alloca size, blit size, field offset, ...
	size:  i64,
	align: i64,
	// Const_Str only: the literal bytes (borrowed from the checked tree;
	// the Function does not own them).
	bytes: []u8,
}

Value :: struct {
	inst:  u32, // defining instruction index (max u32 for entry params)
	type:  types.ID,
	class: Val_Class,
}

Block :: struct {
	insts: [dynamic]u32, // instruction indices; terminator is last
	preds: [dynamic]Block_ID,
	succs: [dynamic]Block_ID,
}

Function :: struct {
	name:     string,
	params:   [dynamic]Value_ID, // entry parameters
	// Parallel to params: for an aggregate (.Mem) parameter, the alloca value
	// holding the local copy (the backend prologue copies the ABI words
	// there); INVALID_VALUE for ordinary scalar parameters. The parameter
	// value itself is then an unused synthetic entry parameter.
	param_dsts: [dynamic]Value_ID,
	// Hidden result-buffer pointer of a multi-return procedure: the first
	// entry parameter, or INVALID_VALUE. Multi-return procedures return with
	// a void Ret after storing each result into the buffer.
	multi_out: Value_ID,
	// Entry parameter carrying the incoming context pointer (^Context) when
	// the ABI passes one, or INVALID_VALUE. Calls to context-using callees
	// pass the address of this procedure's context local.
	context_param: Value_ID,
	// Declared result types, parallel to Ret operands. May be empty when the
	// function's returns are only known from its Ret instructions.
	return_types: [dynamic]types.ID,
	blocks:       [dynamic]Block,
	insts:        [dynamic]Inst,
	values:       [dynamic]Value,
	operands:     [dynamic]Value_ID,
	phi_preds:    [dynamic]Block_ID,
	arena:        arena.Arena, // owns per-function data that outlives the builder
}

// value_class classifies a type into the representation the backend keeps it
// in. It mirrors the conventions of the direct emitter (aggregates by address,
// strings/slices as two words).
value_class :: proc(tt: ^types.Table, id: types.ID) -> Val_Class {
	if id == types.INVALID {
		return .Invalid
	}
	k := types.kind_of(tt, id)
	size := types.size_of(tt, id)
	#partial switch k {
	case .F32, .F64, .Complex64:
		return .Float
	case .Complex128:
		return .Pair_Float
	case .String, .Slice, .Any, .I128, .U128:
		return .Pair_Int
	case .Bit_Set:
		if size > 16 {
			// A set wider than 16 bytes is a memory object: its value is the
			// address of its backing storage (the direct emitter's aggregate
			// convention), and its operations are word loops over it.
			return .Mem
		}
		if size > 8 {
			return .Pair_Int
		}
		return .Int
	case .Simd:
		// A 16-byte SIMD value fits one XMM register; wider vectors stay
		// memory objects until the backend grows multi-register vectors.
		if size == 16 {
			return .Vec128
		}
		return .Mem
	case .Struct, .Array, .Union, .Dynamic, .Matrix, .Quaternion64, .Quaternion128, .Quaternion256, .Soa, .Soa_Pointer:
		return .Mem
	}
	if size > 8 {
		return .Mem
	}
	return .Int
}

is_terminator :: proc(kind: Inst_Kind) -> bool {
	#partial switch kind {
	case .Br, .Cond_Br, .Switch, .Ret, .Unreachable, .Trap:
		return true
	}
	return false
}

// is_block_operand reports whether operand `arg_index` of `inst` is a block
// target (stored as Value_ID(block)) rather than a value. Passes that rewrite
// value operands must skip these.
is_block_operand :: proc(inst: ^Inst, arg_index: int) -> bool {
	#partial switch inst.kind {
	case .Br:
		return arg_index == 0
	case .Cond_Br:
		return arg_index >= 1
	case .Switch:
		return arg_index >= 1
	}
	return false
}

function_init :: proc(fn: ^Function, name: string) {
	fn.name = name
	fn.arena = arena.make()
}

function_destroy :: proc(fn: ^Function) {
	for &b in fn.blocks {
		delete(b.insts)
		delete(b.preds)
		delete(b.succs)
	}
	delete(fn.blocks)
	delete(fn.insts)
	delete(fn.values)
	delete(fn.operands)
	delete(fn.phi_preds)
	delete(fn.params)
	delete(fn.param_dsts)
	delete(fn.return_types)
	arena.destroy(&fn.arena)
	fn^ = Function{}
}

// inst_args returns the operand list of an instruction.
inst_args :: proc(fn: ^Function, inst: ^Inst) -> []Value_ID {
	if inst.args_len == 0 {
		return nil
	}
	return fn.operands[int(inst.args_start):int(inst.args_start) + int(inst.args_len)]
}

// inst_phi_preds returns the incoming-block list of a Phi instruction.
inst_phi_preds :: proc(fn: ^Function, inst: ^Inst) -> []Block_ID {
	if inst.args_len == 0 {
		return nil
	}
	return fn.phi_preds[int(inst.preds_start):int(inst.preds_start) + int(inst.args_len)]
}

Builder :: struct {
	tt:      ^types.Table,
	fn:      ^Function,
	current: Block_ID,
}

builder_init :: proc(b: ^Builder, tt: ^types.Table, fn: ^Function) {
	b.tt = tt
	b.fn = fn
	b.current = INVALID_BLOCK
	b.fn.multi_out = INVALID_VALUE
	b.fn.context_param = INVALID_VALUE
}

create_block :: proc(b: ^Builder) -> Block_ID {
	append(&b.fn.blocks, Block{})
	return Block_ID(len(b.fn.blocks) - 1)
}

switch_block :: proc(b: ^Builder, block: Block_ID) {
	b.current = block
}

@(private)
push_operands :: proc(b: ^Builder, args: []Value_ID) -> (u32, u16) {
	start := u32(len(b.fn.operands))
	append(&b.fn.operands, ..args)
	return start, u16(len(args))
}

// append_inst adds an instruction to the current block and returns its result
// value (INVALID_VALUE for instructions with no result).
append_inst :: proc(b: ^Builder, inst: Inst) -> Value_ID {
	assert(b.current != INVALID_BLOCK, "append_inst with no current block")
	inst_idx := u32(len(b.fn.insts))
	result := INVALID_VALUE
	if inst.type != types.INVALID {
		result = Value_ID(len(b.fn.values))
		append(&b.fn.values, Value{
			inst = inst_idx,
			type = inst.type,
			class = value_class(b.tt, inst.type),
		})
	}
	out := inst
	out.result = result
	append(&b.fn.insts, out)
	append(&b.fn.blocks[int(b.current)].insts, inst_idx)
	return result
}

@(private)
link_edge :: proc(b: ^Builder, from, to: Block_ID) {
	append(&b.fn.blocks[int(to)].preds, from)
	append(&b.fn.blocks[int(from)].succs, to)
}

const_int :: proc(b: ^Builder, type: types.ID, value: u64) -> Value_ID {
	return append_inst(b, Inst{kind = .Const_Int, type = type, int_value = value})
}

const_float :: proc(b: ^Builder, type: types.ID, value: f64) -> Value_ID {
	return append_inst(b, Inst{kind = .Const_Float, type = type, float_value = value})
}

// const_str creates a string/cstring literal value. `bytes` is borrowed and
// must outlive the function (checked-tree string bytes do).
const_str :: proc(b: ^Builder, type: types.ID, bytes: []u8) -> Value_ID {
	return append_inst(b, Inst{kind = .Const_Str, type = type, bytes = bytes})
}

binary :: proc(b: ^Builder, kind: Inst_Kind, type: types.ID, x, y: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{x, y})
	return append_inst(b, Inst{kind = kind, type = type, args_start = start, args_len = n})
}

add :: proc(b: ^Builder, type: types.ID, x, y: Value_ID) -> Value_ID {
	return binary(b, .Add, type, x, y)
}

sub :: proc(b: ^Builder, type: types.ID, x, y: Value_ID) -> Value_ID {
	return binary(b, .Sub, type, x, y)
}

icmp :: proc(b: ^Builder, pred: Cmp_Pred, type: types.ID, x, y: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{x, y})
	return append_inst(b, Inst{kind = .ICmp, type = types.BOOL, op = u8(pred), args_start = start, args_len = n})
}

br :: proc(b: ^Builder, target: Block_ID) {
	from := b.current
	start, n := push_operands(b, []Value_ID{Value_ID(target)})
	_ = append_inst(b, Inst{kind = .Br, args_start = start, args_len = n})
	link_edge(b, from, target)
}

cond_br :: proc(b: ^Builder, cond: Value_ID, then_block, else_block: Block_ID) {
	from := b.current
	start, n := push_operands(b, []Value_ID{cond, Value_ID(then_block), Value_ID(else_block)})
	_ = append_inst(b, Inst{kind = .Cond_Br, args_start = start, args_len = n})
	link_edge(b, from, then_block)
	link_edge(b, from, else_block)
}

ret :: proc(b: ^Builder, value: Value_ID) {
	start, n := push_operands(b, []Value_ID{value})
	_ = append_inst(b, Inst{kind = .Ret, args_start = start, args_len = n})
}

ret_void :: proc(b: ^Builder) {
	_ = append_inst(b, Inst{kind = .Ret})
}

// --- Extended builder helpers (M8.1) ---

// add_param declares an entry-block parameter. Parameters are pre-defined
// values of the entry block (Value.inst == max(u32)); lowering maps checked
// procedure parameters to them one-to-one.
add_param :: proc(b: ^Builder, type: types.ID) -> Value_ID {
	id := Value_ID(len(b.fn.values))
	append(&b.fn.values, Value{inst = max(u32), type = type, class = value_class(b.tt, type)})
	append(&b.fn.params, id)
	return id
}

// add_return_type records a declared result type of the function.
add_return_type :: proc(b: ^Builder, type: types.ID) {
	append(&b.fn.return_types, type)
}

// alloca reserves an addressable object of `type` (frame slot). The result is a
// pointer to `type`; the element type is recovered with types.elem_of.
alloca :: proc(b: ^Builder, type: types.ID) -> Value_ID {
	return alloca_aligned(b, type, 0)
}

// alloca_aligned is alloca with a minimum alignment: an `@(align=N)` on the
// declaration raises the frame slot's alignment above the type's natural one.
alloca_aligned :: proc(b: ^Builder, type: types.ID, alignment: int) -> Value_ID {
	align := i64(types.align_of(b.tt, type))
	if i64(alignment) > align {
		align = i64(alignment)
	}
	return append_inst(b, Inst{
		kind = .Alloca,
		type = types.add_pointer(b.tt, type),
		size = i64(types.size_of(b.tt, type)),
		align = align,
	})
}

// alloca_dyn reserves a runtime-sized stack object (the user's
// intrinsics.alloca): `size_value` is the byte count, `align` the requested
// alignment in bytes. The result type is the given pointer type (rawptr for
// the builtin); `size == -1` marks the dynamic form.
alloca_dyn :: proc(b: ^Builder, type: types.ID, size_value: Value_ID, align: i64) -> Value_ID {
	start, n := push_operands(b, []Value_ID{size_value})
	return append_inst(b, Inst{
		kind = .Alloca,
		type = type,
		args_start = start,
		args_len = n,
		size = -1,
		align = align,
	})
}

// alloca_dyn_rt_align is the dynamic form with a runtime alignment
// operand: operands are {size, align}, `align` (the immediate field) is 0
// and the encoder clamps the runtime value to at least 16 and rounds it up
// to a power of two (M8.169). The oracle only accepts constant power-of-two
// alignments; this form covers the shapes odinc's sema accepts beyond that
// (a runtime alignment value, a non-power-of-two constant).
alloca_dyn_rt_align :: proc(b: ^Builder, type: types.ID, size_value, align_value: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{size_value, align_value})
	return append_inst(b, Inst{
		kind = .Alloca,
		type = type,
		args_start = start,
		args_len = n,
		size = -1,
		align = 0,
	})
}

load :: proc(b: ^Builder, ptr: Value_ID, type: types.ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{ptr})
	return append_inst(b, Inst{kind = .Load, type = type, args_start = start, args_len = n})
}

store :: proc(b: ^Builder, ptr: Value_ID, value: Value_ID) {
	start, n := push_operands(b, []Value_ID{ptr, value})
	_ = append_inst(b, Inst{kind = .Store, args_start = start, args_len = n})
}

atomic_load :: proc(b: ^Builder, type: types.ID, ptr: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{ptr})
	return append_inst(b, Inst{kind = .Atomic_Load, type = type, args_start = start, args_len = n})
}

atomic_store :: proc(b: ^Builder, ptr, value: Value_ID) {
	start, n := push_operands(b, []Value_ID{ptr, value})
	_ = append_inst(b, Inst{kind = .Atomic_Store, args_start = start, args_len = n})
}

atomic_rmw :: proc(b: ^Builder, type: types.ID, op: Atomic_RMW_Op, ptr, value: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{ptr, value})
	return append_inst(b, Inst{kind = .Atomic_RMW, type = type, op = u8(op), args_start = start, args_len = n})
}

atomic_cas :: proc(b: ^Builder, type: types.ID, ptr, expected, new: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{ptr, expected, new})
	return append_inst(b, Inst{kind = .Atomic_CAS, type = type, args_start = start, args_len = n})
}

atomic_fence :: proc(b: ^Builder) {
	_ = append_inst(b, Inst{kind = .Atomic_Fence})
}

// blit copies `size` bytes from the address `src` to the address `dst`.
blit :: proc(b: ^Builder, dst, src: Value_ID, size: i64) {
	start, n := push_operands(b, []Value_ID{dst, src})
	_ = append_inst(b, Inst{kind = .Blit, size = size, args_start = start, args_len = n})
}

// mem_zero writes `size` zero bytes at the address `ptr`.
mem_zero :: proc(b: ^Builder, ptr: Value_ID, size: i64) {
	start, n := push_operands(b, []Value_ID{ptr})
	_ = append_inst(b, Inst{kind = .Mem_Zero, size = size, args_start = start, args_len = n})
}

// mem_copy_dyn copies a runtime number of bytes from `src` to `dst`;
// `size` is an int-class value (the byte count), unlike Blit's constant.
mem_copy_dyn :: proc(b: ^Builder, dst, src, size: Value_ID) {
	start, n := push_operands(b, []Value_ID{dst, src, size})
	_ = append_inst(b, Inst{kind = .Mem_Copy_Dyn, args_start = start, args_len = n})
}

// mem_zero_dyn writes a runtime number of zero bytes at `ptr`.
mem_zero_dyn :: proc(b: ^Builder, ptr, size: Value_ID) {
	start, n := push_operands(b, []Value_ID{ptr, size})
	_ = append_inst(b, Inst{kind = .Mem_Zero_Dyn, args_start = start, args_len = n})
}

unary :: proc(b: ^Builder, kind: Inst_Kind, type: types.ID, x: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{x})
	return append_inst(b, Inst{kind = kind, type = type, args_start = start, args_len = n})
}

// convert emits a conversion instruction; `op` carries the signedness flag for
// Ext (1 = sign extend).
convert :: proc(b: ^Builder, kind: Inst_Kind, type: types.ID, x: Value_ID, op: u8 = 0) -> Value_ID {
	start, n := push_operands(b, []Value_ID{x})
	return append_inst(b, Inst{kind = kind, type = type, op = op, args_start = start, args_len = n})
}

copy_value :: proc(b: ^Builder, x: Value_ID) -> Value_ID {
	return unary(b, .Copy, b.fn.values[int(x)].type, x)
}

// make_pair builds a 2-word value from its low and high words.
make_pair :: proc(b: ^Builder, type: types.ID, lo, hi: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{lo, hi})
	return append_inst(b, Inst{kind = .Make_Pair, type = type, args_start = start, args_len = n})
}

// pair_lo / pair_hi extract one machine word of a 2-word value.
pair_lo :: proc(b: ^Builder, type: types.ID, x: Value_ID) -> Value_ID {
	return unary(b, .Pair_Lo, type, x)
}

pair_hi :: proc(b: ^Builder, type: types.ID, x: Value_ID) -> Value_ID {
	return unary(b, .Pair_Hi, type, x)
}

// vec_shuffle shuffles the 4 dword lanes of a 16-byte vector by `imm` (the
// pshufd immediate: lane i takes source lane (imm >> 2i) & 3).
vec_shuffle :: proc(b: ^Builder, type: types.ID, x: Value_ID, imm: u8) -> Value_ID {
	start, n := push_operands(b, []Value_ID{x})
	return append_inst(b, Inst{kind = .Vec_Shuffle, type = type, op = imm, args_start = start, args_len = n})
}

// vec_cmp compares two vectors lane-wise, producing a mask vector (all bits
// set in a lane the predicate holds for).
vec_cmp :: proc(b: ^Builder, type: types.ID, pred: Cmp_Pred, x, y: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{x, y})
	return append_inst(b, Inst{kind = .Vec_Cmp, type = type, op = u8(pred), args_start = start, args_len = n})
}

// vec_select is a lane-wise bitwise select: mask ? a : b.
vec_select :: proc(b: ^Builder, type: types.ID, mask, x, y: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{mask, x, y})
	return append_inst(b, Inst{kind = .Vec_Select, type = type, args_start = start, args_len = n})
}

// mem_cmp compares two unit sequences by content and yields -1/0/1 (INT).
// `unit` is the unit size in bytes; lengths count units (ignored for C_Str).
mem_cmp :: proc(b: ^Builder, mode: Mem_Cmp_Mode, unit: int, a_ptr, b_ptr, a_len, b_len: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{a_ptr, b_ptr, a_len, b_len})
	return append_inst(b, Inst{kind = .Mem_Cmp, type = types.INT, op = u8(mode), size = i64(unit), args_start = start, args_len = n})
}

// deep_eq compares the objects at two addresses by their type's deep-equality
// semantics and yields 1 (equal) or 0 (INT).
deep_eq :: proc(b: ^Builder, tid: types.ID, lhs_addr, rhs_addr: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{lhs_addr, rhs_addr})
	return append_inst(b, Inst{kind = .Deep_Eq, type = types.INT, int_value = u64(tid), args_start = start, args_len = n})
}

// vec_reduce reduces a vector to one lane (the result type is the lane type).
vec_reduce :: proc(b: ^Builder, type: types.ID, op: Vec_Reduce_Op, x: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{x})
	return append_inst(b, Inst{kind = .Vec_Reduce, type = type, op = u8(op), args_start = start, args_len = n})
}

// vec_shuffle_general builds a lane-granular shuffle over 16-byte sources:
// lane_src[j] is the lane of the concatenated sources that output lane j takes
// (sources in argument order), lane_bytes the lane size. The indices are
// borrowed and must outlive the Function.
vec_shuffle_general :: proc(b: ^Builder, type: types.ID, sources: []Value_ID, lane_src: []u8, lane_bytes: int) -> Value_ID {
	start, n := push_operands(b, sources)
	return append_inst(b, Inst{
		kind = .Vec_Shuffle,
		type = type,
		size = i64(lane_bytes),
		bytes = lane_src,
		args_start = start,
		args_len = n,
	})
}

fcmp :: proc(b: ^Builder, pred: Cmp_Pred, x, y: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{x, y})
	return append_inst(b, Inst{kind = .FCmp, type = types.BOOL, op = u8(pred), args_start = start, args_len = n})
}

select_value :: proc(b: ^Builder, type: types.ID, cond, a, c: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{cond, a, c})
	return append_inst(b, Inst{kind = .Select, type = type, args_start = start, args_len = n})
}

// phi adds a Phi to the current block. incoming and preds are parallel; preds
// must list the same blocks as the block's predecessors, in order.
phi :: proc(b: ^Builder, type: types.ID, incoming: []Value_ID, preds: []Block_ID) -> Value_ID {
	assert(len(incoming) == len(preds))
	start, n := push_operands(b, incoming)
	pred_start := u32(len(b.fn.phi_preds))
	append(&b.fn.phi_preds, ..preds)
	return append_inst(b, Inst{kind = .Phi, type = type, args_start = start, args_len = n, preds_start = pred_start})
}

proc_addr :: proc(b: ^Builder, type: types.ID, proc_index: int) -> Value_ID {
	return append_inst(b, Inst{kind = .Proc_Addr, type = type, int_value = u64(proc_index)})
}

// hasher_addr materializes the address of the backend-generated hasher helper
// for `tid` (the `type_hasher_proc(T)` sentinel): the module builder emits the
// helper and patches the address like a procedure address.
hasher_addr :: proc(b: ^Builder, type: types.ID, tid: types.ID) -> Value_ID {
	return append_inst(b, Inst{kind = .Hasher_Addr, type = type, int_value = u64(tid)})
}

// map_info materializes the address of the runtime map info for `map_type`
// (the backend patches it like a procedure address).
map_info :: proc(b: ^Builder, type: types.ID, map_type: types.ID) -> Value_ID {
	return append_inst(b, Inst{kind = .Map_Info, type = type, int_value = u64(map_type)})
}

// type_info materializes the address of the runtime type info for `tid`.
type_info :: proc(b: ^Builder, type: types.ID, tid: types.ID) -> Value_ID {
	return append_inst(b, Inst{kind = .Type_Info, type = type, int_value = u64(tid)})
}

// type_info_dynamic looks up the runtime type info pointer for a runtime type
// id: the type-info table indexed by the id.
type_info_dynamic :: proc(b: ^Builder, type: types.ID, index: Value_ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{index})
	return append_inst(b, Inst{kind = .Type_Info_Dynamic, type = type, args_start = start, args_len = n})
}

global_addr :: proc(b: ^Builder, type: types.ID, global_index: int) -> Value_ID {
	return append_inst(b, Inst{kind = .Global_Addr, type = type, int_value = u64(global_index)})
}

// call emits a Call. args[0] is the callee; the rest are the call arguments in
// Odin order. ret_type is types.INVALID for void calls.
call :: proc(b: ^Builder, callee: Value_ID, args: []Value_ID, ret_type: types.ID) -> Value_ID {
	all := make([]Value_ID, len(args) + 1)
	defer delete(all)
	all[0] = callee
	copy(all[1:], args)
	start, n := push_operands(b, all)
	return append_inst(b, Inst{kind = .Call, type = ret_type, args_start = start, args_len = n})
}

// call_multi emits a Call to a procedure with multiple results. out_ptr is the
// address of the result buffer: it is passed as the callee's hidden first
// argument (op = 1 tells selection), and each result lives at its
// multi_return_slot_offset. The instruction has no result; the caller loads
// the slots it needs.
call_multi :: proc(b: ^Builder, callee: Value_ID, args: []Value_ID, out_ptr: Value_ID) {
	all := make([]Value_ID, len(args) + 2)
	defer delete(all)
	all[0] = callee
	all[1] = out_ptr
	copy(all[2:], args)
	start, n := push_operands(b, all)
	_ = append_inst(b, Inst{kind = .Call, op = 1, args_start = start, args_len = n})
}

// call_foreign_multi emits a Call to a foreign (C ABI) procedure with multiple
// results. out_ptr is the address of the internal result buffer, in the same
// Odin slot layout as call_multi; op = 2 tells selection to use the C ABI
// tuple return layout instead of the hidden-buffer convention (the callee
// returns the tuple in registers or through its own hidden pointer, and
// selection scatters each result into the buffer). The instruction has no
// result.
call_foreign_multi :: proc(b: ^Builder, callee: Value_ID, args: []Value_ID, out_ptr: Value_ID) {
	all := make([]Value_ID, len(args) + 2)
	defer delete(all)
	all[0] = callee
	all[1] = out_ptr
	copy(all[2:], args)
	start, n := push_operands(b, all)
	_ = append_inst(b, Inst{kind = .Call, op = 2, args_start = start, args_len = n})
}

// --- Machine-state builtins ---

// stack_addr reads the stack pointer or walks the frame chain (`level` frames
// up from rbp) and returns an address, per `source`.
stack_addr :: proc(b: ^Builder, type: types.ID, source: Stack_Source, level: u64) -> Value_ID {
	return append_inst(b, Inst{kind = .Stack_Addr, type = type, op = u8(source), int_value = level})
}

// read_cycle_counter is rdtsc: the time-stamp counter as one 64-bit word.
read_cycle_counter :: proc(b: ^Builder, type: types.ID) -> Value_ID {
	return append_inst(b, Inst{kind = .Read_Cycle_Counter, type = type})
}

// cpuid executes the CPUID instruction for `leaf`/`subleaf` and writes the
// four 32-bit results to `buf` at the slot offsets packed in `offsets`.
cpuid :: proc(b: ^Builder, leaf, subleaf, buf: Value_ID, offsets: u64) {
	start, n := push_operands(b, []Value_ID{leaf, subleaf, buf})
	_ = append_inst(b, Inst{kind = .Cpuid, int_value = offsets, args_start = start, args_len = n})
}

// xgetbv reads the extended control register selected by `index` and writes
// eax/edx to `buf` at the slot offsets packed in `offsets`.
xgetbv :: proc(b: ^Builder, index, buf: Value_ID, offsets: u64) {
	start, n := push_operands(b, []Value_ID{index, buf})
	_ = append_inst(b, Inst{kind = .Xgetbv, int_value = offsets, args_start = start, args_len = n})
}

// debug_trap is int3.
debug_trap :: proc(b: ^Builder) {
	_ = append_inst(b, Inst{kind = .Debug_Trap})
}

// pack_slot_offsets packs up to four 16-bit result-slot offsets into one word
// (result order, lowest 16 bits first) for the Cpuid/Xgetbv instruction.
pack_slot_offsets :: proc(offsets: []int) -> u64 {
	packed: u64
	for off, i in offsets {
		if i >= 4 {
			break
		}
		packed |= u64(u16(off)) << (16 * u32(i))
	}
	return packed
}

// unpack_slot_offset extracts result `i`'s offset from a packed word.
unpack_slot_offset :: proc(packed: u64, i: int) -> int {
	return int(u16(packed >> (16 * u32(i))))
}

// --- Multi-return result buffers ---

// multi_return_slot_offset returns the offset of one result in the hidden
// result buffer of a multi-return call and advances the cursor: each result
// starts at an 8-byte aligned offset, string/slice slots occupy 16 bytes and
// aggregates their exact size rounded up for slot spacing. The direct x86-64
// emitter lays out the same buffer (it delegates here), so SSA and direct
// procedures interoperate across a call boundary.
multi_return_slot_offset :: proc(tt: ^types.Table, type_id: types.ID, cursor: ^int) -> int {
	size := types.size_of(tt, type_id)
	align := types.align_of(tt, type_id)
	if align < 8 {
		align = 8
	}
	cursor^ = (cursor^ + align - 1) / align * align
	off := cursor^
	step := (size + 7) / 8 * 8
	if step < 8 {
		step = 8
	}
	cursor^ = off + step
	return off
}

// multi_return_buffer_size is the frame size of a multi-return result buffer
// for the given result types.
multi_return_buffer_size :: proc(tt: ^types.Table, return_types: []types.ID) -> int {
	cursor := 0
	for t in return_types {
		multi_return_slot_offset(tt, t, &cursor)
	}
	return (cursor + 7) / 8 * 8
}

// alloca_raw reserves `size` addressable bytes (no Odin type of that size
// exists for a heterogeneous result buffer). The result has type ^u8; slots
// are addressed with field_ptr carrying their own pointer type.
alloca_raw :: proc(b: ^Builder, size, align: int) -> Value_ID {
	sz := max(size, 1)
	al := max(align, 1)
	return append_inst(b, Inst{
		kind = .Alloca,
		type = types.add_pointer(b.tt, types.U8),
		size = i64(sz),
		align = i64(al),
	})
}

field_ptr :: proc(b: ^Builder, base: Value_ID, offset: int, ptr_type: types.ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{base})
	return append_inst(b, Inst{kind = .Field_Ptr, type = ptr_type, args_start = start, args_len = n, size = i64(offset)})
}

// elem_ptr computes base + index*stride + offset.
elem_ptr :: proc(b: ^Builder, base, index: Value_ID, stride, offset: int, ptr_type: types.ID) -> Value_ID {
	start, n := push_operands(b, []Value_ID{base, index})
	return append_inst(b, Inst{kind = .Elem_Ptr, type = ptr_type, args_start = start, args_len = n, size = i64(stride), align = i64(offset)})
}

// Trap_Reason selects the runtime diagnostic of a Trap instruction.
Trap_Reason :: enum u8 {
	Bounds,         // index out of bounds
	Assertion,      // assert(cond) failed
	Panic,          // panic(msg)
	Type_Assertion, // a failed type assertion
}

trap :: proc(b: ^Builder, reason: Trap_Reason) {
	_ = append_inst(b, Inst{kind = .Trap, op = u8(reason)})
}

unreachable :: proc(b: ^Builder) {
	_ = append_inst(b, Inst{kind = .Unreachable})
}
