package x64

import ir "../../ir"
import types "../../types"

// M8.2: machine IR for the SSA backend.
//
// The selector (ssa_select.odin) lowers the typed SSA IR (src/ir) into MIR
// instructions whose operands are virtual registers. The allocator
// (ssa_regalloc.odin) assigns every virtual register a frame slot - the naive
// all-spilled allocation - and the encoder (ssa_encode.odin) turns each MIR
// instruction into machine code using the encoder primitives in encoder.odin.
//
// MIR is deliberately small: one instruction is one encoder-shaped operation
// with at most two sources and one destination. Labels live in the flat
// instruction list; a block is a Label followed by its instructions.

// Which code generator the module uses. Default is the direct stack emitter;
// .SSA selects the M8 SSA backend for procedures it can lower, with a
// per-procedure fallback to the direct emitter (reported in Emitted_Module).
Backend :: enum u8 {
	Direct,
	SSA,
}

// Virtual register: one per SSA value the selector materializes, plus any
// selection temporaries. The allocator maps it to a frame slot.
VReg :: distinct u32

INVALID_VREG :: VReg(0xffff_ffff)

VReg_Info :: struct {
	class: ir.Val_Class, // .Int or .Float in the M8.2 subset
	type:  types.ID,
}

M_Op :: enum u8 {
	Invalid,

	// Control flow / labels.
	Label, // imm = label id
	Jmp,   // imm = label id
	Jcc,   // imm = label id, op2 = Cmp_Pred (integer condition)

	// Flag setters and readers.
	Cmp,   // a, b (integer)
	UCmp,  // a, b (float compare, ordered/unordered flags as ucomis)
	Test,  // a
	Setcc,   // dst, op2 = Cmp_Pred
	Setcc_F, // dst, op2 = Cmp_Pred; after UCmp, handles unordered

	// Data movement.
	Mov,     // dst = a; `type` selects integer or float moves
	Mov_Imm, // dst = imm (integer, or float bit pattern when `type` is float)
	Lea,     // dst = a + imm
	Alloca,  // dst = frame address of the object; size/align; imm set by regalloc

	// Integer ALU.
	Add, Sub, IMul, Div, Rem, And, Or, Xor, Shl, Shr, Sar, Neg, Not,
	Elem_Ptr, // dst = a + b*size + align

	// Float ALU.
	FAdd, FSub, FMul, FDiv, FNeg,

	// Conversions.
	Ext,     // dst = extend a; type = dst, type2 = src, op2 = 1 when signed
	Trunc,   // dst = truncate a to type
	Bitcast_Int_Float, // dst(float) = bits of a(int); type = dst, type2 = src
	Bitcast_Float_Int, // dst(int) = bits of a(float)
	SIToFP, UIToFP, FPToSI, FPToUI, FPExt, FPTrunc,
	Normalize, // dst = a normalized to the storage width of type

	// Memory and addresses.
	Global_Addr, // dst = address of global `imm` (relocation against .Data)
	Proc_Addr,   // dst = address of procedure `imm` (proc_value fixup)
	Load,        // dst = *[a]; type = loaded type
	Store,       // *[a] = b; type = stored type
	Store_Stack, // [rsp + a.disp] = b; type = stored type (outgoing call args)

	// Calls and returns.
	Call, // imm = callee procedure index
	Ret,  // jump to the shared epilogue
	Ud2,
}

M_Operand_Kind :: enum u8 { None, VReg, GP, XMM, Frame, Stack, Imm }

// M_Operand is a small tagged operand. Frame addresses are [rbp - disp] with
// disp stored as a positive distance below rbp; Stack addresses are
// [rsp + disp].
M_Operand :: struct {
	kind: M_Operand_Kind,
	id:   u32, // vreg id or physical register number
	disp: i32,
	imm:  i64,
}

M_Instr :: struct {
	op:    M_Op,
	type:  types.ID, // result / operand type
	type2: types.ID, // secondary type for conversions
	op2:   u8,       // sub-opcode: Cmp_Pred, signed flag
	dst:   M_Operand,
	a:     M_Operand,
	b:     M_Operand,
	imm:   i64,
	size:  i64,
	align: i64,
}

M_Function :: struct {
	insts:      [dynamic]M_Instr,
	vregs:      [dynamic]VReg_Info,
	params:     [dynamic]VReg, // vreg of each IR entry parameter, in order
	calls:      [dynamic]int,  // callee procedure indices, in program order
	next_label: u32,
	epilogue:   u32, // label bound at the end of the function
	outgoing:   int, // max aligned outgoing stack-argument bytes over all calls
}

m_function_destroy :: proc(f: ^M_Function) {
	delete(f.insts)
	delete(f.vregs)
	delete(f.params)
	delete(f.calls)
	f^ = M_Function{}
}

// --- Operand constructors ---

m_vreg :: proc(v: VReg) -> M_Operand { return M_Operand{kind = .VReg, id = u32(v)} }
m_gp :: proc(r: Reg) -> M_Operand { return M_Operand{kind = .GP, id = u32(r)} }
m_xmm :: proc(x: Xmm) -> M_Operand { return M_Operand{kind = .XMM, id = u32(x)} }
m_frame :: proc(off: int) -> M_Operand { return M_Operand{kind = .Frame, disp = i32(off)} }
m_stack :: proc(off: int) -> M_Operand { return M_Operand{kind = .Stack, disp = i32(off)} }
m_imm :: proc(v: i64) -> M_Operand { return M_Operand{kind = .Imm, imm = v} }

// --- MIR helpers ---

m_new_vreg :: proc(f: ^M_Function, class: ir.Val_Class, type_id: types.ID) -> VReg {
	append(&f.vregs, VReg_Info{class = class, type = type_id})
	return VReg(len(f.vregs) - 1)
}

m_new_label :: proc(f: ^M_Function) -> u32 {
	l := f.next_label
	f.next_label += 1
	return l
}

m_emit :: proc(f: ^M_Function, inst: M_Instr) {
	append(&f.insts, inst)
}

