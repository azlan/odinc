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
}

Inst_Kind :: enum u8 {
	Invalid,

	// Constants and SSA bookkeeping.
	Const_Int,
	Const_Float,
	Const_Str,
	Global_Addr,
	Proc_Addr,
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

	// Floating point arithmetic.
	FAdd,
	FSub,
	FMul,
	FDiv,
	FNeg,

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

	// Memory.
	Alloca,
	Load,
	Store,
	Blit,
	Mem_Zero,
	Elem_Ptr,
	Field_Ptr,

	// Two-word values.
	Make_Pair,
	Pair_Lo,
	Pair_Hi,

	// Calls.
	Call,

	// Control flow.
	Br,
	Cond_Br,
	Switch,
	Ret,
	Unreachable,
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
	params:   []Value_ID, // entry parameters, allocated by the caller
	blocks:   [dynamic]Block,
	insts:    [dynamic]Inst,
	values:   [dynamic]Value,
	operands: [dynamic]Value_ID,
	phi_preds: [dynamic]Block_ID,
	arena:    arena.Arena, // owns per-function data that outlives the builder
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
		if size > 8 {
			return .Pair_Int
		}
		return .Int
	case .Struct, .Array, .Union, .Dynamic, .Simd, .Matrix, .Quaternion64, .Quaternion128, .Quaternion256, .Soa, .Soa_Pointer:
		return .Mem
	}
	if size > 8 {
		return .Mem
	}
	return .Int
}

is_terminator :: proc(kind: Inst_Kind) -> bool {
	#partial switch kind {
	case .Br, .Cond_Br, .Switch, .Ret, .Unreachable:
		return true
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
	if fn.params != nil {
		delete(fn.params)
	}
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
