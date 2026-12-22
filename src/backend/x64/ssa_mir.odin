package x64

import ir "../../ir"
import types "../../types"
import "core:fmt"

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
	// Mov_High: dst is an XMM register and only its upper eightbyte is
	// written from a (the low half loaded earlier stays). This is the SysV
	// SSEUP rule: the upper eightbyte of a vector shares the XMM register of
	// the lower one.
	Mov_High,
	// High_Out: dst receives the upper eightbytes of the XMM register a, in
	// its low half (the inverse of Mov_High, used to capture call results).
	High_Out,
	Lea,     // dst = a + imm
	Alloca,  // dst = frame address of the object; size/align; imm set by regalloc.
	         // size < 0: dynamic alloca (the user's intrinsics.alloca): a =
	         // runtime byte count; the encoder lowers rsp by the rounded
	         // count (the epilogue's rsp restore reclaims every block)

	// Integer ALU. Adc/Sbb consume the carry/borrow of the preceding Add/Sub
	// (nothing between them may write flags): the high word of a 2-word add.
	Add, Sub, Adc, Sbb, IMul, MulHi, Div, Rem, And, Or, Xor, Shl, Shr, Sar, Neg, Not,
	Clz, Ctz, // count leading/trailing zeros within type2's bit width
	Popcnt,   // count one bits within type2's bit width
	Bswap,    // reverse the operand's bytes within its bit width
	Elem_Ptr, // dst = a + b*size + align

	// Float ALU.
	FAdd, FSub, FMul, FDiv, FNeg, Sqrt,

	// 16-byte SIMD ALU (Vec128 values: one XMM register each). The packed
	// opcode is derived from `type` (the SIMD type) at encode time.
	Vec_Add,     // dst = a + b, packed lane add (padd*/addps/addpd)
	Vec_Sub,     // dst = a - b, packed lane subtract (psub*/subps/subpd)
	Vec_Mul,     // dst = a * b, packed lane multiply (mulps/mulpd)
	Vec_Div,     // dst = a / b, packed lane divide (divps/divpd)
	Vec_And,     // dst = a & b (pand)
	Vec_Or,      // dst = a | b (por)
	Vec_Xor,     // dst = a ^ b (pxor)
	Vec_Shl,     // dst = a << b, packed lane shift left by vector count (psll*)
	Vec_Shr,     // dst = a >> b, packed lane logical shift right (psrl*)
	Vec_Shr_A,   // dst = a >> b, packed lane arithmetic shift right (psra*)
	Vec_Shuffle, // dst = pshufd(a, imm8)
	Vec_Reduce,  // dst = horizontal reduce of a; op2 = ir.Vec_Reduce_Op
	Vec_Cmp,     // dst = lane-wise compare of a and b; op2 = ir.Cmp_Pred

	// Conversions.
	Ext,     // dst = extend a; type = dst, type2 = src, op2 = 1 when signed
	Trunc,   // dst = truncate a to type
	Bitcast_Int_Float, // dst(float) = bits of a(int); type = dst, type2 = src
	Bitcast_Float_Int, // dst(int) = bits of a(float)
	F16_To_F32_Bits, // dst = f32 bit pattern of the f16 pattern in a (GPR words)
	F32_To_F16_Bits, // dst = f16 bit pattern of the f32 pattern in a (round-even)
	SIToFP, UIToFP, FPToSI, FPToUI, FPExt, FPTrunc,
	Normalize, // dst = a normalized to the storage width of type

	// Memory and addresses.
	Global_Addr,   // dst = address of global `imm` (relocation against .Data)
	Tls_Addr,      // dst = address of thread-local global `imm` (fs-relative, Tpoff32)
	Atomic_RMW,    // a = address, b = value, dst = old value; op2 = ir.Atomic_RMW_Op
	Atomic_CAS,    // a = address; expected in RAX and new in RDX (staged by a
	               // parallel group); dst = old memory value
	Rodata_Addr,   // dst = address of string literal `imm` (index into strings)
	Map_Info_Addr,  // dst = address of map info `imm` (a types.ID, patched fixup)
	Type_Info_Addr, // dst = address of type info `imm` (a types.ID, patched fixup)
	Type_Info_Table_Addr, // dst = address of the runtime type-info table (patched)
	Proc_Addr,   // dst = address of procedure `imm` (proc_value fixup)
	Hasher_Addr, // dst = address of generated type hasher `imm` (a types.ID, patched fixup)
	Load,        // dst = *[a + imm]; type = loaded type; imm is a byte displacement (0 = plain)
	Store,       // *[a + imm] = b; type = stored type; imm is a byte displacement (0 = plain)
	Store_Stack, // [rsp + a.disp] = b; type = stored type (outgoing call args)
	Rep_Zero,    // zero `imm` bytes at address a (rep stosb)
	Rep_Copy,    // copy `imm` bytes from address b to address a (rep movsb)
	Rep_Zero_Dyn, // zero the bytes counted by c at address a (rep stosb)
	Rep_Copy_Dyn, // copy the bytes counted by c from address b to address a (rep movsb)

	// Calls and returns.
	Call,    // imm = callee procedure index
	Call_Indirect, // a = callee address register (moved there by a parallel group)
	// Helper_Call: call to a shared backend helper (imm = memcmp_key for a
	// memcmp helper, or deep_eq_key for a per-type equality helper). The
	// arguments were moved into RDI/RSI/RDX/RCX by a parallel group and the
	// result is in RAX; like Call it is a call-clobber point for allocation.
	Helper_Call,
	Syscall, // the args were moved into the ABI registers; the result is in rax
	// Machine-state builtins (op2 = ir.Stack_Source for Stack_Addr).
	Stack_Addr, // dst = rsp, or rbp walked `imm` frames up (op2 selects the source)
	Rdtsc,      // dst = time-stamp counter, edx:eax combined
	Cpuid,      // a = result buffer; imm = packed 16-bit slot offsets
	Xgetbv,     // a = result buffer; imm = packed 16-bit slot offsets
	Int3,       // debug trap
	Ret,  // jump to the shared epilogue
	Trap, // call the shared bounds-failure helper, then ud2
	// Write the message at [a] (imm bytes) to stderr, exit(1), ud2.
	Abort,
	Ud2,
	// Vec_Pclmulqdq: dst = pclmulqdq(a, b, imm8), the 128-bit carry-less
	// multiply selected by the selector for calls to the stub-runtime
	// foreign intrinsic llvm.x86.pclmulqdq (the _mm_clmulepi64_si128
	// wrapper shape). Appended at the end so existing op values do not
	// move.
	Vec_Pclmulqdq,
	// Vec_Psadbw / Vec_Pmaddwd / Vec_Pmaddubsw: the 128-bit packed byte
	// absolute-difference sum, i16-pair multiply-add and saturating
	// unsigned-by-signed byte multiply-add selected for calls to the
	// stub-runtime foreign intrinsics llvm.x86.sse2.psad.bw,
	// llvm.x86.sse2.pmadd.wd and llvm.x86.ssse3.pmadd.ub.sw.128 (the
	// _mm_sad_epu8 / _mm_madd_epi16 / _mm_maddubs_epi16 wrappers). The
	// 256-bit AVX2 forms select as two lane-wise applications of these
	// ops (the AVX2 instructions are lane-local). Appended after
	// Vec_Pclmulqdq so existing op values do not move.
	Vec_Psadbw,
	Vec_Pmaddwd,
	Vec_Pmaddubsw,
	// Scalar SSE4.2/AES/SHA/SSSE3 intrinsics selected by the selector for
	// calls to the stub-runtime foreign llvm.x86.* declarations the direct
	// emitter lowers at call sites (intrinsics.odin), mirroring its shapes:
	// binary Vec_* ops are dst = op(a, b) over 128-bit vectors with imm8
	// where the instruction takes one (Vec_Sha1rnds4, Vec_Aeskeygenassist
	// is unary); Vec_Sha256rnds2 is ternary (dst = sha256rnds2(a, b, k),
	// k in `c`, read implicitly from xmm0 by the instruction). Appended at
	// the end so existing op values do not move.
	Vec_Aesenc,
	Vec_Aesenclast,
	Vec_Aesdec,
	Vec_Aesdeclast,
	Vec_Aesimc,          // dst = aesimc(a)
	Vec_Aeskeygenassist, // dst = aeskeygenassist(a, imm8)
	Vec_Pshufb,
	Vec_Sha1nexte,
	Vec_Sha1msg1,
	Vec_Sha1msg2,
	Vec_Sha256msg1,
	Vec_Sha256msg2,
	Vec_Sha1rnds4,       // dst = sha1rnds4(a, b, imm8 & 3)
	Vec_Sha256rnds2,     // dst = sha256rnds2(a, b, c)
	Vec_Cvtsd2ss,        // dst = cvtsd2ss(a, b): low lane of a from low f64 of b
	Crc32,               // dst = crc32(a, b); imm = source byte size (1/2/4/8)
}

M_Operand_Kind :: enum u8 { None, VReg, GP, XMM, Frame, Stack, Imm, Frame_Addr }

// M_Operand is a small tagged operand. Frame addresses are [rbp - disp] with
// disp stored as a positive distance below rbp; Stack addresses are
// [rsp + disp].
M_Operand :: struct {
	kind: M_Operand_Kind,
	id:   u32, // vreg id or physical register number
	// Which machine word of a 2-word value this operand names (0 or 1).
	// Selection legalizes 2-word operations into one MIR instruction per
	// word; the allocator resolves word 1 to the vreg's second register (or
	// the second half of its 16-byte spill slot).
	word: u8,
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
	// Third source operand, used only by Rep_Copy_Dyn/Rep_Zero_Dyn as the
	// runtime byte count. Every other instruction leaves it None, and the
	// allocator/verifier treat it as a use at the instruction's position.
	c:     M_Operand,
	imm:   i64,
	size:  i64,
	align: i64,
	// Parallel-move group id (0 = not in a group). Contiguous Mov instructions
	// with the same non-zero `par` id are one parallel copy: every source is
	// read before any destination is written. Linear-scan allocation resolves
	// each group into ordered sequential moves (breaking cycles with a
	// scratch register); all-spilled allocation can emit them in order
	// because every vreg operand is a distinct memory slot.
	par: u32,
	// Mov only: the source is a compiler-generated result buffer handed to
	// a callee through the hidden sret pointer (RDI). The buffer's address
	// is not user-visible in the callee, and its storage lifetime ends at
	// the return, so the frame layout may treat the move as a confined use
	// of the source's alloca class (the class's other uses still count).
	sret: bool,
}

M_Function :: struct {
	tt:         ^types.Table, // borrowed: the module's type table (nil in hand-built tests)
	insts:      [dynamic]M_Instr,
	vregs:      [dynamic]VReg_Info,
	params:     [dynamic]VReg, // vreg of each IR entry parameter, in order
	// Parallel to params: alloca vreg receiving an aggregate parameter's ABI
	// words in the prologue (INVALID_VREG for scalar parameters).
	param_dsts: [dynamic]VReg,
	// Hidden result-buffer pointer of a multi-return procedure (INVALID_VREG
	// otherwise): it arrives in the first argument register and is not part
	// of `params`.
	hidden_out: VReg,
	// Entry parameter carrying the incoming context pointer (INVALID_VREG
	// otherwise): it arrives in the layout's context register and is not part
	// of `params`.
	context_param: VReg,
	calls:      [dynamic]int,  // callee procedure indices, in program order
	strings:    [dynamic][]u8, // string literal bytes, by Rodata_Addr index
	next_label: u32,
	next_par:   u32, // next parallel-move group id
	epilogue:   u32, // label bound at the end of the function
	outgoing:   int, // max aligned outgoing stack-argument bytes over all calls
}

m_function_destroy :: proc(f: ^M_Function) {
	delete(f.insts)
	delete(f.vregs)
	delete(f.params)
	delete(f.param_dsts)
	delete(f.calls)
	delete(f.strings)
	f^ = M_Function{}
}

// --- Operand constructors ---

m_vreg :: proc(v: VReg) -> M_Operand { return M_Operand{kind = .VReg, id = u32(v)} }
m_vreg_word :: proc(v: VReg, word: int) -> M_Operand {
	return M_Operand{kind = .VReg, id = u32(v), word = u8(word)}
}
m_gp :: proc(r: Reg) -> M_Operand { return M_Operand{kind = .GP, id = u32(r)} }
m_xmm :: proc(x: Xmm) -> M_Operand { return M_Operand{kind = .XMM, id = u32(x)} }
m_frame :: proc(off: int) -> M_Operand { return M_Operand{kind = .Frame, disp = i32(off)} }
// m_frame_addr is the *address* [rbp - off] of a frame object, as opposed to
// m_frame's value stored at that address. Only memory-address operands
// (Load/Store) accept it.
m_frame_addr :: proc(off: int) -> M_Operand { return M_Operand{kind = .Frame_Addr, disp = i32(off)} }
m_stack :: proc(off: int) -> M_Operand { return M_Operand{kind = .Stack, disp = i32(off)} }
m_imm :: proc(v: i64) -> M_Operand { return M_Operand{kind = .Imm, imm = v} }

// memcmp_key packs a Mem_Cmp (unit, mode) pair into the Helper_Call class
// key the encoder records in a Memcmp_Fixup: one shared helper per key.
memcmp_key :: proc(unit: int, mode: ir.Mem_Cmp_Mode) -> int {
	return unit + 256 * int(mode)
}

// deep_eq_key packs a compared type id into the Helper_Call class key for a
// per-type equality helper call (ensure_type_equal): negative, so it can
// never collide with a memcmp_key (always >= 0). The encoder records these
// in Module_Builder.deep_eq_pending, converted to helper calls in
// finish_module like the direct emitter's cyclic cut-overs.
deep_eq_key :: proc(tid: int) -> int {
	return -1 - tid
}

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

// --- Debug dump ---

@(private)
m_op_name :: proc(op: M_Op) -> string {
	switch op {
	case .Invalid: return "invalid"
	case .Label: return "label"
	case .Jmp: return "jmp"
	case .Jcc: return "jcc"
	case .Cmp: return "cmp"
	case .UCmp: return "ucmp"
	case .Test: return "test"
	case .Setcc: return "setcc"
	case .Setcc_F: return "setcc_f"
	case .Mov: return "mov"
	case .Mov_Imm: return "mov_imm"
	case .Mov_High: return "mov_high"
	case .High_Out: return "high_out"
	case .Lea: return "lea"
	case .Alloca: return "alloca"
	case .Add: return "add"
	case .Sub: return "sub"
	case .Adc: return "adc"
	case .Sbb: return "sbb"
	case .IMul: return "imul"
	case .MulHi: return "mulhi"
	case .Div: return "div"
	case .Rem: return "rem"
	case .And: return "and"
	case .Or: return "or"
	case .Xor: return "xor"
	case .Shl: return "shl"
	case .Shr: return "shr"
	case .Sar: return "sar"
	case .Neg: return "neg"
	case .Not: return "not"
	case .Clz: return "clz"
	case .Ctz: return "ctz"
	case .Popcnt: return "popcnt"
	case .Bswap: return "bswap"
	case .Elem_Ptr: return "elem_ptr"
	case .FAdd: return "fadd"
	case .FSub: return "fsub"
	case .FMul: return "fmul"
	case .FDiv: return "fdiv"
	case .FNeg: return "fneg"
	case .Sqrt: return "sqrt"
	case .Vec_Add: return "vec_add"
	case .Vec_Sub: return "vec_sub"
	case .Vec_Mul: return "vec_mul"
	case .Vec_Div: return "vec_div"
	case .Vec_And: return "vec_and"
	case .Vec_Or: return "vec_or"
	case .Vec_Xor: return "vec_xor"
	case .Vec_Shl: return "vec_shl"
	case .Vec_Shr: return "vec_shr"
	case .Vec_Shr_A: return "vec_shr_a"
	case .Vec_Shuffle: return "vec_shuffle"
	case .Vec_Reduce: return "vec_reduce"
	case .Vec_Cmp: return "vec_cmp"
	case .Ext: return "ext"
	case .Trunc: return "trunc"
	case .Bitcast_Int_Float: return "bitcast_i_f"
	case .Bitcast_Float_Int: return "bitcast_f_i"
	case .SIToFP: return "si_to_fp"
	case .UIToFP: return "ui_to_fp"
	case .FPToSI: return "fp_to_si"
	case .FPToUI: return "fp_to_ui"
	case .FPExt: return "fp_ext"
	case .FPTrunc: return "fp_trunc"
	case .Normalize: return "normalize"
	case .F16_To_F32_Bits: return "f16_to_f32_bits"
	case .F32_To_F16_Bits: return "f32_to_f16_bits"
	case .Global_Addr: return "global_addr"
	case .Tls_Addr: return "tls_addr"
	case .Atomic_RMW: return "atomic_rmw"
	case .Atomic_CAS: return "atomic_cas"
	case .Rodata_Addr: return "rodata_addr"
	case .Map_Info_Addr: return "map_info_addr"
	case .Type_Info_Addr: return "type_info_addr"
	case .Type_Info_Table_Addr: return "type_info_table_addr"
	case .Proc_Addr: return "proc_addr"
	case .Hasher_Addr: return "hasher_addr"
	case .Load: return "load"
	case .Store: return "store"
	case .Store_Stack: return "store_stack"
	case .Rep_Zero: return "rep_zero"
	case .Rep_Copy: return "rep_copy"
	case .Rep_Zero_Dyn: return "rep_zero_dyn"
	case .Rep_Copy_Dyn: return "rep_copy_dyn"
	case .Call: return "call"
	case .Call_Indirect: return "call_indirect"
	case .Helper_Call: return "helper_call"
	case .Syscall: return "syscall"
	case .Stack_Addr: return "stack_addr"
	case .Rdtsc: return "rdtsc"
	case .Cpuid: return "cpuid"
	case .Xgetbv: return "xgetbv"
	case .Int3: return "int3"
	case .Ret: return "ret"
	case .Trap: return "trap"
	case .Abort: return "abort"
	case .Ud2: return "ud2"
	case .Vec_Pclmulqdq: return "vec_pclmulqdq"
	case .Vec_Psadbw: return "vec_psadbw"
	case .Vec_Pmaddwd: return "vec_pmaddwd"
	case .Vec_Pmaddubsw: return "vec_pmaddubsw"
	case .Vec_Aesenc: return "vec_aesenc"
	case .Vec_Aesenclast: return "vec_aesenclast"
	case .Vec_Aesdec: return "vec_aesdec"
	case .Vec_Aesdeclast: return "vec_aesdeclast"
	case .Vec_Aesimc: return "vec_aesimc"
	case .Vec_Aeskeygenassist: return "vec_aeskeygenassist"
	case .Vec_Pshufb: return "vec_pshufb"
	case .Vec_Sha1nexte: return "vec_sha1nexte"
	case .Vec_Sha1msg1: return "vec_sha1msg1"
	case .Vec_Sha1msg2: return "vec_sha1msg2"
	case .Vec_Sha256msg1: return "vec_sha256msg1"
	case .Vec_Sha256msg2: return "vec_sha256msg2"
	case .Vec_Sha1rnds4: return "vec_sha1rnds4"
	case .Vec_Sha256rnds2: return "vec_sha256rnds2"
	case .Vec_Cvtsd2ss: return "vec_cvtsd2ss"
	case .Crc32: return "crc32"
	}
	return "?"
}

@(private)
m_operand_dump :: proc(op: M_Operand) {
	switch op.kind {
	case .None:
		fmt.eprint("-")
	case .VReg:
		if op.word != 0 {
			fmt.eprintf("v%d.%d", op.id, op.word)
		} else {
			fmt.eprintf("v%d", op.id)
		}
	case .GP:
		fmt.eprintf("gp%d", op.id)
	case .XMM:
		fmt.eprintf("xmm%d", op.id)
	case .Frame:
		fmt.eprintf("[rbp-%d]", op.disp)
	case .Frame_Addr:
		fmt.eprintf("&[rbp-%d]", op.disp)
	case .Stack:
		fmt.eprintf("[rsp+%d]", op.disp)
	case .Imm:
		fmt.eprintf("%d", op.imm)
	}
}

// m_function_dump prints the MIR in a compact text form (debug aid, enabled
// with ODINC_DEBUG_SSA_DUMP=1).
m_function_dump :: proc(f: ^M_Function, tag: string) {
	fmt.eprintf("--- MIR %s (%d insts, %d vregs) ---\n", tag, len(f.insts), len(f.vregs))
	for &inst, i in f.insts {
		fmt.eprintf("%3d %-12s ", i, m_op_name(inst.op))
		m_operand_dump(inst.dst)
		fmt.eprint(", ")
		m_operand_dump(inst.a)
		fmt.eprint(", ")
		m_operand_dump(inst.b)
		if inst.c.kind != .None {
			fmt.eprint(", ")
			m_operand_dump(inst.c)
		}
		if inst.imm != 0 {
			fmt.eprintf("  imm=%d", inst.imm)
		}
		if inst.size != 0 {
			fmt.eprintf("  size=%d", inst.size)
		}
		if inst.par != 0 {
			fmt.eprintf("  par=%d", inst.par)
		}
		if inst.op2 != 0 {
			fmt.eprintf("  op2=%d", inst.op2)
		}
		fmt.eprint("\n")
	}
}

