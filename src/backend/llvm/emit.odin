package llvm

import "../../checked"
import "../../ir"
import "../../types"
import "core:fmt"
import "core:os"
import "core:strings"

// Optional LLVM backend (experiment L0): lowers the scalar subset of the typed
// SSA IR (src/ir) to textual LLVM IR.
//
// This package only produces text. Invoking clang/llc is the driver's job
// (-backend:llvm), and nothing here is part of the default pipeline.
//
// Covered: one-word Int and Float values (bools, integers, floats, pointers),
// locals through allocas, integer/float arithmetic, compares, conversions,
// direct calls, branches, phis, returns, traps, and byte copies/zeroing.
// Everything else fails with a reason instead of emitting wrong IR; the design
// (docs/llvm_backend_design.md) keeps LLVM opt-in, so a failure is reported to
// the user and never silently changes the default backend.
//
// ABI: Odin-internal calls use our own SysV-derived convention, not LLVM's
// classification. For the scalar subset every argument is one ABI word, so the
// LLVM signature is the checked procedure's parameters in order, preceded by
// the implicit context pointer when the procedure takes one. Aggregate and
// two-word arguments need the classifier-based signature synthesis of slice L2
// and are rejected here.

MODULE_HEADER :: `; ModuleID = 'odinc'
source_filename = "odinc"
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-pc-linux-gnu"

`

// The bounds-check helper mirrors the direct emitter's shared stub: write
// "odinc: index out of bounds\n" to stderr, then exit(1).
TRAP_MESSAGE :: "odinc: index out of bounds\n"

// emit_program lowers every procedure reachable from main and renders one
// LLVM module as text. text and reason are allocated with the context
// allocator; the caller owns and deletes them. ok is false with a reason when
// the program is outside the L0 subset.
emit_program :: proc(m: ^ir.Lower_Module) -> (text: string, ok: bool, reason: string) {
	e: Emitter
	e.m = m
	e.tt = m.tt
	e.program = m.program
	// On failure the partially built module text is dropped; on success the
	// caller owns it through the returned string.
	owns_text := false
	defer if !owns_text {
		delete(e.out.buf)
	}
	defer {
		delete(e.globals_used)
		delete(e.global_order)
	}

	if m.main_index < 0 {
		return "", false, fmt.aprintf("no main procedure")
	}
	for &pd in m.program.procs {
		if pd.is_init || pd.is_fini {
			return "", false, fmt.aprintf("program initialization procedures are not supported yet ('%s')", pd.name)
		}
	}
	if len(m.program.global_init_procs) > 0 {
		return "", false, fmt.aprintf("runtime global initialization is not supported yet")
	}

	// Reachability: main plus everything referenced by Proc_Addr. Lowering is
	// demand-driven, exactly like the SSA backend's plan.
	seen := make([]bool, len(m.program.procs))
	defer delete(seen)
	queue := make([dynamic]int)
	defer delete(queue)
	append(&queue, m.main_index)
	seen[m.main_index] = true
	for qi := 0; qi < len(queue); qi += 1 {
		index := queue[qi]
		fn, lowered, why := ir.lower_module_proc(m, index)
		if !lowered {
			return "", false, fmt.aprintf("%s: %s", m.program.procs[index].name, why)
		}
		for inst in fn.insts {
			#partial switch inst.kind {
			case .Proc_Addr:
				pi := int(inst.int_value)
				if pi < 0 || pi >= len(m.program.procs) {
					return "", false, fmt.aprintf("%s: procedure address out of range", m.program.procs[index].name)
				}
				if m.program.procs[pi].is_foreign {
					return "", false, fmt.aprintf("%s: foreign procedure '%s' is not supported yet", m.program.procs[index].name, m.program.procs[pi].name)
				}
				if !seen[pi] {
					seen[pi] = true
					append(&queue, pi)
				}
			case .Global_Addr:
				gi := int(inst.int_value)
				if gi < 0 || gi >= len(m.program.globals) {
					return "", false, fmt.aprintf("%s: global address out of range", m.program.procs[index].name)
				}
				if !(gi in e.globals_used) {
					e.globals_used[gi] = true
					append(&e.global_order, gi)
				}
			}
		}
	}

	strings.write_string(&e.out, MODULE_HEADER)

	// Procedures in program order: deterministic output regardless of the
	// order the reachability walk discovered them.
	for index in 0 ..< len(m.program.procs) {
		if !seen[index] {
			continue
		}
		emit_function(&e, index)
		if e.failed {
			return "", false, e.reason
		}
	}
	emit_entry_wrapper(&e)
	if e.failed {
		return "", false, e.reason
	}

	for gi in e.global_order {
		emit_global(&e, gi)
		if e.failed {
			return "", false, e.reason
		}
	}

	if e.need_memcpy {
		strings.write_string(&e.out, "declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)\n")
	}
	if e.need_memset {
		strings.write_string(&e.out, "declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)\n")
	}
	if e.need_trap {
		emit_trap_helper(&e)
	}

	owns_text = true
	return strings.to_string(e.out), true, ""
}

// emit_trap_helper writes the shared bounds-check stub: the diagnostic global,
// the libc declarations and a noreturn helper that writes the message to
// stderr and exits 1, matching the direct emitter's stub observably.
@(private)
emit_trap_helper :: proc(e: ^Emitter) {
	fmt.sbprintf(&e.out, "@odinc.trap.msg = private unnamed_addr constant [%d x i8] c\"%s\\0A\"\n", len(TRAP_MESSAGE), TRAP_MESSAGE[:len(TRAP_MESSAGE) - 1])
	strings.write_string(&e.out, "declare i64 @write(i32, ptr, i64)\n")
	strings.write_string(&e.out, "declare void @exit(i32)\n")
	strings.write_string(&e.out, "define void @odinc.trap.bounds() {\n")
	strings.write_string(&e.out, "b0:\n")
	fmt.sbprintf(&e.out, "  %%w = call i64 @write(i32 2, ptr @odinc.trap.msg, i64 %d)\n", len(TRAP_MESSAGE))
	strings.write_string(&e.out, "  call void @exit(i32 1)\n")
	strings.write_string(&e.out, "  unreachable\n")
	strings.write_string(&e.out, "}\n")
}

@(private)
Emitter :: struct {
	m:       ^ir.Lower_Module,
	tt:      ^types.Table,
	program: ^checked.Program,

	out: strings.Builder,

	fn:      ^ir.Function,
	pd:      ^checked.Procedure,
	has_ctx: bool,
	tmp:     int, // per-function temporary counter

	need_trap:   bool,
	need_memcpy: bool,
	need_memset: bool,

	globals_used: map[int]bool,
	global_order: [dynamic]int,

	failed: bool,
	reason: string, // owned when set
}

@(private)
fail :: proc(e: ^Emitter, format: string, args: ..any) {
	if e.failed {
		return
	}
	e.failed = true
	msg := fmt.aprintf(format, ..args)
	if e.pd != nil {
		e.reason = fmt.aprintf("%s: %s", e.pd.name, msg)
		delete(msg)
	} else {
		e.reason = msg
	}
}

// --- symbols ---

// write_quoted writes a quoted LLVM identifier: @"<prefix><name>", escaping
// anything outside the printable ASCII range (LLVM's \XX escapes).
@(private)
write_quoted :: proc(e: ^Emitter, prefix, name: string) {
	strings.write_string(&e.out, "@\"")
	strings.write_string(&e.out, prefix)
	for i in 0 ..< len(name) {
		c := name[i]
		if c >= 0x20 && c <= 0x7e && c != '"' && c != '\\' {
			strings.write_byte(&e.out, c)
		} else {
			fmt.sbprintf(&e.out, "\\%02X", c)
		}
	}
	strings.write_string(&e.out, "\"")
}

// proc_symbol_name is the LLVM symbol of a checked procedure. Odin names get
// an "odinc." prefix so they can never collide with libc symbols; the entry
// point is "odinc.main" and the C-ABI wrapper takes "main".
@(private)
write_proc_symbol :: proc(e: ^Emitter, index: int) {
	if index == e.m.main_index {
		strings.write_string(&e.out, "@\"odinc.main\"")
		return
	}
	write_quoted(e, "odinc.", e.program.procs[index].name)
}

@(private)
write_global_symbol :: proc(e: ^Emitter, index: int) {
	write_quoted(e, "odinc.g.", e.program.globals[index].name)
}

// --- types ---

// abi_scalar_type is the LLVM type of one ABI word for `id`, or "" when the
// type is not a single scalar word. Bools are i8 in memory and in the ABI (the
// Odin representation is one byte); their SSA values are i1.
abi_scalar_type :: proc(tt: ^types.Table, id: types.ID) -> string {
	k := types.kind_of(tt, id)
	#partial switch k {
	case .Bool:
		return "i8"
	case .F32:
		return "float"
	case .F64:
		return "double"
	case .Pointer, .Multi_Pointer, .Rawptr, .CString, .Procedure:
		return "ptr"
	case .I128, .U128:
		return "i128"
	}
	sz := types.size_of(tt, id)
	switch sz {
	case 1:
		return "i8"
	case 2:
		return "i16"
	case 4:
		return "i32"
	case 8:
		return "i64"
	}
	return ""
}

// write_type writes the LLVM value type of `id`.
@(private)
write_type :: proc(e: ^Emitter, id: types.ID) {
	k := types.kind_of(e.tt, id)
	#partial switch k {
	case .Invalid, .Void:
		strings.write_string(&e.out, "void")
	case .Bool:
		strings.write_string(&e.out, "i1")
	case .F32:
		strings.write_string(&e.out, "float")
	case .F64:
		strings.write_string(&e.out, "double")
	case .Pointer, .Multi_Pointer, .Rawptr, .CString, .Procedure:
		strings.write_string(&e.out, "ptr")
	case .I128, .U128:
		strings.write_string(&e.out, "i128")
	case .String, .Slice, .Any:
		strings.write_string(&e.out, "{ ptr, i64 }")
	case .Complex64:
		strings.write_string(&e.out, "{ float, float }")
	case .Complex128:
		strings.write_string(&e.out, "{ double, double }")
	case .Bit_Set:
		fmt.sbprintf(&e.out, "i%d", types.size_of(e.tt, id) * 8)
	case .Struct, .Array, .Union, .Dynamic, .Map, .Context, .Simd, .Matrix, .Quaternion64, .Quaternion128, .Quaternion256, .Soa, .Soa_Pointer:
		fmt.sbprintf(&e.out, "[%d x i8]", max(types.size_of(e.tt, id), 1))
	case:
		sz := types.size_of(e.tt, id)
		switch sz {
		case 1:
			strings.write_string(&e.out, "i8")
		case 2:
			strings.write_string(&e.out, "i16")
		case 4:
			strings.write_string(&e.out, "i32")
		case 8:
			strings.write_string(&e.out, "i64")
		case:
			fmt.sbprintf(&e.out, "[%d x i8]", max(sz, 1))
		}
	}
}

// write_mem_type is the memory representation of `id`: bools are one byte.
@(private)
write_mem_type :: proc(e: ^Emitter, id: types.ID) {
	if types.kind_of(e.tt, id) == .Bool {
		strings.write_string(&e.out, "i8")
		return
	}
	write_type(e, id)
}

// --- values ---

@(private)
param_index :: proc(fn: ^ir.Function, v: ir.Value_ID) -> int {
	for p, i in fn.params {
		if p == v {
			return i
		}
	}
	return -1
}

// write_value writes the LLVM operand text for an IR value. Constants, address
// instructions and copies are materialized inline; real instructions are named
// %v<value id>.
@(private)
write_value :: proc(e: ^Emitter, v: ir.Value_ID) {
	val := e.fn.values[int(v)]
	if val.inst == max(u32) {
		if e.fn.context_param != ir.INVALID_VALUE && v == e.fn.context_param {
			// The incoming context is the LLVM function's own %ctx.
			strings.write_string(&e.out, "%ctx")
			return
		}
		pi := param_index(e.fn, v)
		if types.kind_of(e.tt, val.type) == .Bool {
			fmt.sbprintf(&e.out, "%%p%d", pi)
		} else {
			fmt.sbprintf(&e.out, "%%a%d", pi)
		}
		return
	}
	inst := &e.fn.insts[int(val.inst)]
	#partial switch inst.kind {
	case .Copy:
		write_value(e, ir.inst_args(e.fn, inst)[0])
	case .Const_Int:
		write_const_int(e, inst)
	case .Const_Float:
		write_const_float(e, inst)
	case .Const_Str:
		fail(e, "string literals are not supported yet")
	case .Global_Addr:
		write_global_symbol(e, int(inst.int_value))
	case .Proc_Addr:
		write_proc_symbol(e, int(inst.int_value))
	case .Undef:
		strings.write_string(&e.out, "undef")
	case:
		fmt.sbprintf(&e.out, "%%v%d", u32(v))
	}
}

@(private)
write_const_int :: proc(e: ^Emitter, inst: ^ir.Inst) {
	k := types.kind_of(e.tt, inst.type)
	if k == .Bool {
		fmt.sbprintf(&e.out, "%d", inst.int_value != 0 ? 1 : 0)
		return
	}
	#partial switch k {
	case .Pointer, .Multi_Pointer, .Rawptr, .CString, .Procedure:
		if inst.int_value == 0 {
			strings.write_string(&e.out, "null")
		} else {
			fmt.sbprintf(&e.out, "inttoptr (i64 %d to ptr)", inst.int_value)
		}
		return
	}
	switch types.size_of(e.tt, inst.type) {
	case 1:
		fmt.sbprintf(&e.out, "%d", i8(inst.int_value))
	case 2:
		fmt.sbprintf(&e.out, "%d", i16(inst.int_value))
	case 4:
		fmt.sbprintf(&e.out, "%d", i32(inst.int_value))
	case 8:
		fmt.sbprintf(&e.out, "%d", i64(inst.int_value))
	case:
		fail(e, "128-bit integer constants are not supported yet")
	}
}

@(private)
write_const_float :: proc(e: ^Emitter, inst: ^ir.Inst) {
	k := types.kind_of(e.tt, inst.type)
	bits: u64
	if k == .F32 {
		bits = transmute(u64)f64(f32(inst.float_value))
	} else if k == .F64 {
		bits = transmute(u64)inst.float_value
	} else {
		fail(e, "unsupported float constant type")
		return
	}
	fmt.sbprintf(&e.out, "0x%016x", bits)
}

// --- instructions ---

@(private)
write_result :: proc(e: ^Emitter, inst: ^ir.Inst) {
	fmt.sbprintf(&e.out, "  %%v%d = ", u32(inst.result))
}

@(private)
newline :: proc(e: ^Emitter) {
	strings.write_string(&e.out, "\n")
}

@(private)
write_block_ref :: proc(e: ^Emitter, b: ir.Block_ID) {
	fmt.sbprintf(&e.out, "%%b%d", u32(b))
}

@(private)
binop_text :: proc(kind: ir.Inst_Kind) -> string {
	#partial switch kind {
	case .Add: return "add"
	case .Sub: return "sub"
	case .Mul: return "mul"
	case .And: return "and"
	case .Or:  return "or"
	case .Xor: return "xor"
	case .FAdd: return "fadd"
	case .FSub: return "fsub"
	case .FMul: return "fmul"
	case .FDiv: return "fdiv"
	}
	return ""
}

@(private)
divop_text :: proc(kind: ir.Inst_Kind) -> string {
	#partial switch kind {
	case .SDiv: return "sdiv"
	case .UDiv: return "udiv"
	case .SRem: return "srem"
	case .URem: return "urem"
	}
	return ""
}

@(private)
icmp_text :: proc(pred: ir.Cmp_Pred) -> string {
	#partial switch pred {
	case .Eq:  return "eq"
	case .Ne:  return "ne"
	case .Lt:  return "slt"
	case .Le:  return "sle"
	case .Gt:  return "sgt"
	case .Ge:  return "sge"
	case .Ult: return "ult"
	case .Ule: return "ule"
	case .Ugt: return "ugt"
	case .Uge: return "uge"
	}
	return "eq"
}

@(private)
fcmp_text :: proc(pred: ir.Cmp_Pred) -> string {
	// Ordered predicates match IEEE/x86 except Ne, which is true for NaN.
	#partial switch pred {
	case .Eq:  return "oeq"
	case .Ne:  return "une"
	case .Lt:  return "olt"
	case .Le:  return "ole"
	case .Gt:  return "ogt"
	case .Ge:  return "oge"
	case .Ult: return "ult"
	case .Ule: return "ule"
	case .Ugt: return "ugt"
	case .Uge: return "uge"
	}
	return "oeq"
}

@(private)
convert_text :: proc(kind: ir.Inst_Kind, op: u8) -> string {
	#partial switch kind {
	case .Ext:    return op != 0 ? "sext" : "zext"
	case .Trunc:  return "trunc"
	case .Bitcast: return "bitcast"
	case .SIToFP: return "sitofp"
	case .UIToFP: return "uitofp"
	case .FPToSI: return "fptosi"
	case .FPToUI: return "fptoui"
	case .FPExt:  return "fpext"
	case .FPTrunc: return "fptrunc"
	}
	return ""
}

@(private)
write_align :: proc(e: ^Emitter, align: int) {
	if align > 1 {
		fmt.sbprintf(&e.out, ", align %d", align)
	}
}

@(private)
emit_inst :: proc(e: ^Emitter, inst: ^ir.Inst) {
	args := ir.inst_args(e.fn, inst)
	#partial switch inst.kind {
	case .Const_Int, .Const_Float, .Const_Str, .Global_Addr, .Proc_Addr, .Undef, .Copy:
		// Materialized inline by write_value; no LLVM instruction. Const_Str
		// fails only when it is actually consumed.

	case .Phi:
		write_result(e, inst)
		strings.write_string(&e.out, "phi ")
		write_type(e, inst.type)
		strings.write_string(&e.out, " ")
		preds := ir.inst_phi_preds(e.fn, inst)
		for a, i in args {
			if i > 0 {
				strings.write_string(&e.out, ", ")
			}
			strings.write_string(&e.out, "[ ")
			write_value(e, a)
			strings.write_string(&e.out, ", ")
			write_block_ref(e, preds[i])
			strings.write_string(&e.out, " ]")
		}
		newline(e)

	case .Select:
		write_result(e, inst)
		strings.write_string(&e.out, "select i1 ")
		write_value(e, args[0])
		for a in args[1:] {
			strings.write_string(&e.out, ", ")
			write_type(e, inst.type)
			strings.write_string(&e.out, " ")
			write_value(e, a)
		}
		newline(e)

	case .Add, .Sub, .Mul, .And, .Or, .Xor, .FAdd, .FSub, .FMul, .FDiv:
		write_result(e, inst)
		fmt.sbprintf(&e.out, "%s ", binop_text(inst.kind))
		write_type(e, inst.type)
		strings.write_string(&e.out, " ")
		write_value(e, args[0])
		strings.write_string(&e.out, ", ")
		write_value(e, args[1])
		newline(e)

	case .SDiv, .UDiv, .SRem, .URem:
		// No guard yet: the direct emitter relies on the hardware trap for a
		// zero divisor, which LLVM treats as UB. The corpus never divides by
		// zero; explicit guards are slice L1/L3 work.
		write_result(e, inst)
		fmt.sbprintf(&e.out, "%s ", divop_text(inst.kind))
		write_type(e, inst.type)
		strings.write_string(&e.out, " ")
		write_value(e, args[0])
		strings.write_string(&e.out, ", ")
		write_value(e, args[1])
		newline(e)

	case .Shl, .Shr, .Sar:
		// x86 masks the shift count; LLVM poisons on count >= bitwidth.
		bits := types.size_of(e.tt, inst.type) * 8
		fmt.sbprintf(&e.out, "  %%t%d = and ", e.tmp)
		write_type(e, inst.type)
		strings.write_string(&e.out, " ")
		write_value(e, args[1])
		fmt.sbprintf(&e.out, ", %d\n", bits - 1)
		write_result(e, inst)
		fmt.sbprintf(&e.out, "%s ", inst.kind == .Shl ? "shl" : inst.kind == .Shr ? "lshr" : "ashr")
		write_type(e, inst.type)
		strings.write_string(&e.out, " ")
		write_value(e, args[0])
		fmt.sbprintf(&e.out, ", %%t%d\n", e.tmp)
		e.tmp += 1

	case .Neg:
		write_result(e, inst)
		strings.write_string(&e.out, "sub ")
		write_type(e, inst.type)
		strings.write_string(&e.out, " 0, ")
		write_value(e, args[0])
		newline(e)

	case .Not:
		write_result(e, inst)
		strings.write_string(&e.out, "xor ")
		write_type(e, inst.type)
		strings.write_string(&e.out, " ")
		write_value(e, args[0])
		strings.write_string(&e.out, ", -1")
		newline(e)

	case .FNeg:
		write_result(e, inst)
		strings.write_string(&e.out, "fneg ")
		write_type(e, inst.type)
		strings.write_string(&e.out, " ")
		write_value(e, args[0])
		newline(e)

	case .Sqrt:
		fail(e, "sqrt instructions are not supported yet")

	case .ICmp:
		write_result(e, inst)
		fmt.sbprintf(&e.out, "icmp %s ", icmp_text(ir.Cmp_Pred(inst.op)))
		write_type(e, e.fn.values[int(args[0])].type)
		strings.write_string(&e.out, " ")
		write_value(e, args[0])
		strings.write_string(&e.out, ", ")
		write_value(e, args[1])
		newline(e)

	case .FCmp:
		write_result(e, inst)
		fmt.sbprintf(&e.out, "fcmp %s ", fcmp_text(ir.Cmp_Pred(inst.op)))
		write_type(e, e.fn.values[int(args[0])].type)
		strings.write_string(&e.out, " ")
		write_value(e, args[0])
		strings.write_string(&e.out, ", ")
		write_value(e, args[1])
		newline(e)

	case .Ext, .Trunc, .Bitcast, .SIToFP, .UIToFP, .FPToSI, .FPToUI, .FPExt, .FPTrunc:
		write_result(e, inst)
		fmt.sbprintf(&e.out, "%s ", convert_text(inst.kind, inst.op))
		write_type(e, e.fn.values[int(args[0])].type)
		strings.write_string(&e.out, " ")
		write_value(e, args[0])
		strings.write_string(&e.out, " to ")
		write_type(e, inst.type)
		newline(e)

	case .Alloca:
		write_result(e, inst)
		pointee := types.elem_of(e.tt, inst.type)
		// alloca_raw reserves an arbitrary byte count through a ^u8 result.
		raw := types.kind_of(e.tt, pointee) == .U8 && inst.size > i64(types.size_of(e.tt, pointee))
		if raw {
			fmt.sbprintf(&e.out, "alloca i8, i64 %d", inst.size)
		} else {
			strings.write_string(&e.out, "alloca ")
			write_mem_type(e, pointee)
		}
		if inst.align > 1 {
			fmt.sbprintf(&e.out, ", align %d", inst.align)
		}
		newline(e)

	case .Load:
		align := types.align_of(e.tt, inst.type)
		if types.kind_of(e.tt, inst.type) == .Bool {
			fmt.sbprintf(&e.out, "  %%t%d = load i8, ptr ", e.tmp)
			write_value(e, args[0])
			write_align(e, align)
			newline(e)
			fmt.sbprintf(&e.out, "  %%v%d = trunc i8 %%t%d to i1\n", u32(inst.result), e.tmp)
			e.tmp += 1
		} else {
			write_result(e, inst)
			strings.write_string(&e.out, "load ")
			write_mem_type(e, inst.type)
			strings.write_string(&e.out, ", ptr ")
			write_value(e, args[0])
			write_align(e, align)
			newline(e)
		}

	case .Store:
		vt := e.fn.values[int(args[1])].type
		align := types.align_of(e.tt, vt)
		if types.kind_of(e.tt, vt) == .Bool {
			fmt.sbprintf(&e.out, "  %%t%d = zext i1 ", e.tmp)
			write_value(e, args[1])
			strings.write_string(&e.out, " to i8")
			newline(e)
			strings.write_string(&e.out, "  store i8 ")
			fmt.sbprintf(&e.out, "%%t%d, ptr ", e.tmp)
			write_value(e, args[0])
			write_align(e, align)
			newline(e)
			e.tmp += 1
		} else {
			strings.write_string(&e.out, "  store ")
			write_mem_type(e, vt)
			strings.write_string(&e.out, " ")
			write_value(e, args[1])
			strings.write_string(&e.out, ", ptr ")
			write_value(e, args[0])
			write_align(e, align)
			newline(e)
		}

	case .Blit:
		e.need_memcpy = true
		strings.write_string(&e.out, "  call void @llvm.memcpy.p0.p0.i64(ptr ")
		write_value(e, args[0])
		strings.write_string(&e.out, ", ptr ")
		write_value(e, args[1])
		fmt.sbprintf(&e.out, ", i64 %d, i1 false)\n", inst.size)

	case .Mem_Zero:
		e.need_memset = true
		strings.write_string(&e.out, "  call void @llvm.memset.p0.i64(ptr ")
		write_value(e, args[0])
		fmt.sbprintf(&e.out, ", i8 0, i64 %d, i1 false)\n", inst.size)

	case .Field_Ptr:
		write_result(e, inst)
		strings.write_string(&e.out, "getelementptr i8, ptr ")
		write_value(e, args[0])
		fmt.sbprintf(&e.out, ", i64 %d\n", inst.size)

	case .Elem_Ptr:
		// base + index*stride + offset, all in bytes.
		idx_type := e.fn.values[int(args[1])].type
		idx_temp := -1
		if types.size_of(e.tt, idx_type) != 8 {
			idx_temp = e.tmp
			e.tmp += 1
			signed := types.is_signed_integer(e.tt, idx_type)
			fmt.sbprintf(&e.out, "  %%t%d = %s ", idx_temp, signed ? "sext" : "zext")
			write_type(e, idx_type)
			strings.write_string(&e.out, " ")
			write_value(e, args[1])
			strings.write_string(&e.out, " to i64\n")
		}
		mul_id := e.tmp
		e.tmp += 1
		fmt.sbprintf(&e.out, "  %%t%d = mul i64 ", mul_id)
		if idx_temp >= 0 {
			fmt.sbprintf(&e.out, "%%t%d", idx_temp)
		} else {
			write_value(e, args[1])
		}
		fmt.sbprintf(&e.out, ", %d\n", inst.size)
		off := int(inst.align)
		addr_id := mul_id
		if off != 0 {
			addr_id = e.tmp
			e.tmp += 1
			fmt.sbprintf(&e.out, "  %%t%d = add i64 %%t%d, %d\n", addr_id, mul_id, off)
		}
		write_result(e, inst)
		strings.write_string(&e.out, "getelementptr i8, ptr ")
		write_value(e, args[0])
		fmt.sbprintf(&e.out, ", i64 %%t%d\n", addr_id)

	case .Make_Pair, .Pair_Lo, .Pair_Hi:
		fail(e, "pair values are not supported yet")

	case .Call:
		emit_call(e, inst)

	case .Br:
		strings.write_string(&e.out, "  br label ")
		write_block_ref(e, ir.Block_ID(args[0]))
		newline(e)

	case .Cond_Br:
		strings.write_string(&e.out, "  br i1 ")
		write_value(e, args[0])
		strings.write_string(&e.out, ", label ")
		write_block_ref(e, ir.Block_ID(args[1]))
		strings.write_string(&e.out, ", label ")
		write_block_ref(e, ir.Block_ID(args[2]))
		newline(e)

	case .Switch:
		fail(e, "switch instructions are not supported yet")

	case .Ret:
		if len(args) == 0 {
			strings.write_string(&e.out, "  ret void\n")
		} else if types.kind_of(e.tt, e.fn.values[int(args[0])].type) == .Bool {
			fmt.sbprintf(&e.out, "  %%t%d = zext i1 ", e.tmp)
			write_value(e, args[0])
			strings.write_string(&e.out, " to i8\n")
			fmt.sbprintf(&e.out, "  ret i8 %%t%d\n", e.tmp)
			e.tmp += 1
		} else {
			abi := abi_scalar_type(e.tt, e.fn.values[int(args[0])].type)
			if abi == "" {
				fail(e, "unsupported return value type")
				return
			}
			fmt.sbprintf(&e.out, "  ret %s ", abi)
			write_value(e, args[0])
			newline(e)
		}

	case .Unreachable:
		strings.write_string(&e.out, "  unreachable\n")

	case .Trap:
		e.need_trap = true
		strings.write_string(&e.out, "  call void @odinc.trap.bounds()\n")
		strings.write_string(&e.out, "  unreachable\n")
	}
}

// callee_index resolves a call's callee operand to a checked procedure index
// by following copies back to a Proc_Addr. -1 for indirect calls.
@(private)
callee_index :: proc(e: ^Emitter, v: ir.Value_ID) -> int {
	cur := v
	for _ in 0 ..< 64 {
		val := e.fn.values[int(cur)]
		if val.inst == max(u32) {
			return -1
		}
		inst := &e.fn.insts[int(val.inst)]
		#partial switch inst.kind {
		case .Proc_Addr:
			return int(inst.int_value)
		case .Copy:
			cur = ir.inst_args(e.fn, inst)[0]
		case:
			return -1
		}
	}
	return -1
}

@(private)
emit_call :: proc(e: ^Emitter, inst: ^ir.Inst) {
	args := ir.inst_args(e.fn, inst)
	if len(args) < 1 {
		fail(e, "call without a callee")
		return
	}
	index := callee_index(e, args[0])
	if index < 0 {
		fail(e, "indirect calls are not supported yet")
		return
	}
	callee := &e.program.procs[index]
	if callee.is_foreign {
		fail(e, "foreign calls are not supported yet ('%s')", callee.name)
		return
	}
	if len(callee.returns) > 1 || inst.op == 1 {
		fail(e, "multi-return calls are not supported yet")
		return
	}
	if callee.is_variadic {
		fail(e, "variadic calls are not supported yet")
		return
	}

	ret_abi := "void"
	if len(callee.returns) == 1 {
		ret_abi = abi_scalar_type(e.tt, callee.returns[0].type)
		if ret_abi == "" {
			fail(e, "unsupported call return type")
			return
		}
	}
	is_bool_ret := inst.result != ir.INVALID_VALUE && types.kind_of(e.tt, inst.type) == .Bool
	is_void := ret_abi == "void" || inst.result == ir.INVALID_VALUE

	// Bool arguments cross the ABI as i8: materialize the extensions first.
	conv := make([]int, len(args) - 1)
	defer delete(conv)
	for a, i in args[1:] {
		conv[i] = -1
		pt := callee.locals[i].type
		if types.kind_of(e.tt, pt) == .Bool && types.kind_of(e.tt, e.fn.values[int(a)].type) == .Bool {
			id := e.tmp
			e.tmp += 1
			fmt.sbprintf(&e.out, "  %%t%d = zext i1 ", id)
			write_value(e, a)
			strings.write_string(&e.out, " to i8\n")
			conv[i] = id
		}
	}

	if is_void {
		strings.write_string(&e.out, "  call void ")
	} else if is_bool_ret {
		fmt.sbprintf(&e.out, "  %%t%d = call i8 ", e.tmp)
	} else {
		fmt.sbprintf(&e.out, "  %%v%d = call %s ", u32(inst.result), ret_abi)
	}
	write_proc_symbol(e, index)
	strings.write_string(&e.out, "(")
	first := true
	if callee.has_context {
		if e.has_ctx {
			strings.write_string(&e.out, "ptr %ctx")
		} else {
			strings.write_string(&e.out, "ptr null")
		}
		first = false
	}
	// The IR appends the caller's context to calls of context-taking
	// callees; the LLVM text passes %ctx itself (above), so the declared
	// parameters are all that is left.
	nargs := len(args) - 1
	if nargs > callee.param_count {
		nargs = callee.param_count
	}
	for a, i in args[1:1 + nargs] {
		if !first {
			strings.write_string(&e.out, ", ")
		}
		first = false
		if conv[i] >= 0 {
			fmt.sbprintf(&e.out, "i8 %%t%d", conv[i])
		} else {
			write_type(e, callee.locals[i].type)
			strings.write_string(&e.out, " ")
			write_value(e, a)
		}
	}
	strings.write_string(&e.out, ")\n")
	if is_bool_ret {
		fmt.sbprintf(&e.out, "  %%v%d = trunc i8 %%t%d to i1\n", u32(inst.result), e.tmp)
		e.tmp += 1
	}
}

// --- functions ---

@(private)
emit_function :: proc(e: ^Emitter, index: int) {
	e.fn = &e.m.functions[index]
	e.pd = &e.program.procs[index]
	e.has_ctx = e.pd.has_context
	e.tmp = 0

	if e.fn.multi_out != ir.INVALID_VALUE {
		fail(e, "multi-return procedures are not supported yet")
		return
	}
	if len(e.pd.returns) > 1 {
		fail(e, "multiple return values are not supported yet")
		return
	}
	ret_abi := "void"
	if len(e.pd.returns) == 1 {
		ret_abi = abi_scalar_type(e.tt, e.pd.returns[0].type)
		if ret_abi == "" {
			fail(e, "unsupported return type '%s'", types.name_of(e.tt, e.pd.returns[0].type))
			return
		}
	}

	fmt.sbprintf(&e.out, "define %s ", ret_abi)
	write_proc_symbol(e, index)
	strings.write_string(&e.out, "(")
	if e.has_ctx {
		strings.write_string(&e.out, "ptr %ctx")
		if e.pd.param_count > 0 {
			strings.write_string(&e.out, ", ")
		}
	}
	for pi in 0 ..< e.pd.param_count {
		if pi > 0 {
			strings.write_string(&e.out, ", ")
		}
		pt := abi_scalar_type(e.tt, e.pd.locals[pi].type)
		if pt == "" {
			fail(e, "unsupported parameter type '%s'", types.name_of(e.tt, e.pd.locals[pi].type))
			return
		}
		fmt.sbprintf(&e.out, "%s %%a%d", pt, pi)
	}
	strings.write_string(&e.out, ") {\n")

	for &block, b in e.fn.blocks {
		emit_block(e, ir.Block_ID(b))
		if e.failed {
			return
		}
	}
	strings.write_string(&e.out, "}\n\n")
}

@(private)
emit_block :: proc(e: ^Emitter, b: ir.Block_ID) {
	fmt.sbprintf(&e.out, "b%d:\n", u32(b))
	if b == 0 {
		// Entry prologue: bool parameters arrive as i8 ABI words.
		for pi in 0 ..< e.pd.param_count {
			if types.kind_of(e.tt, e.pd.locals[pi].type) == .Bool {
				fmt.sbprintf(&e.out, "  %%p%d = trunc i8 %%a%d to i1\n", pi, pi)
			}
		}
	}
	block := &e.fn.blocks[int(b)]
	for inst_idx in block.insts {
		emit_inst(e, &e.fn.insts[int(inst_idx)])
		if e.failed {
			return
		}
	}
}

// emit_entry_wrapper mirrors the direct emitter's C-ABI main: call the Odin
// entry point with a null context and return its int result (0 for void).
@(private)
emit_entry_wrapper :: proc(e: ^Emitter) {
	e.fn = nil
	e.pd = &e.program.procs[e.m.main_index]
	e.has_ctx = e.pd.has_context
	e.tmp = 0
	if e.pd.param_count > 0 {
		fail(e, "the entry point takes parameters, which is not supported yet")
		return
	}
	ret_abi := "void"
	if len(e.pd.returns) == 1 {
		ret_abi = abi_scalar_type(e.tt, e.pd.returns[0].type)
		if ret_abi == "" {
			fail(e, "unsupported entry point return type")
			return
		}
	}
	strings.write_string(&e.out, "define i32 @main() {\n")
	strings.write_string(&e.out, "b0:\n")
	ctx_arg := e.has_ctx ? "ptr null" : ""
	if ret_abi == "void" {
		fmt.sbprintf(&e.out, "  call void @\"odinc.main\"(%s)\n", ctx_arg)
		strings.write_string(&e.out, "  ret i32 0\n")
	} else {
		fmt.sbprintf(&e.out, "  %%r = call %s @\"odinc.main\"(%s)\n", ret_abi, ctx_arg)
		switch ret_abi {
		case "i64":
			strings.write_string(&e.out, "  %x = trunc i64 %r to i32\n")
		case "i32":
			strings.write_string(&e.out, "  %x = add i32 %r, 0\n")
		case "i16":
			strings.write_string(&e.out, "  %x = sext i16 %r to i32\n")
		case "i8":
			strings.write_string(&e.out, "  %x = zext i8 %r to i32\n")
		case "ptr":
			strings.write_string(&e.out, "  %x = ptrtoint ptr %r to i32\n")
		case:
			fail(e, "unsupported entry point return type")
			return
		}
		strings.write_string(&e.out, "  ret i32 %x\n")
	}
	strings.write_string(&e.out, "}\n\n")
}

// --- globals ---

@(private)
write_byte_string :: proc(e: ^Emitter, bytes: []u8) {
	fmt.sbprintf(&e.out, "c\"")
	for b in bytes {
		if b >= 0x20 && b <= 0x7e && b != '"' && b != '\\' {
			strings.write_byte(&e.out, b)
		} else {
			fmt.sbprintf(&e.out, "\\%02X", b)
		}
	}
	strings.write_string(&e.out, "\"")
}

@(private)
emit_global :: proc(e: ^Emitter, index: int) {
	g := &e.program.globals[index]
	e.pd = nil
	if g.is_foreign {
		fail(e, "foreign global '%s' is not supported yet", g.name)
		return
	}
	if g.is_thread_local {
		fail(e, "thread-local global '%s' is not supported yet", g.name)
		return
	}
	if len(g.inits) > 0 {
		fail(e, "global '%s' needs runtime initialization", g.name)
		return
	}
	if len(g.string_bytes) > 0 {
		fail(e, "global '%s' with string data is not supported yet", g.name)
		return
	}
	write_global_symbol(e, index)
	strings.write_string(&e.out, " = ")
	strings.write_string(&e.out, g.is_const ? "constant " : "global ")

	k := types.kind_of(e.tt, g.type)
	is_scalar := k != .Struct && k != .Array && k != .Union && k != .Dynamic && k != .Map && k != .Context && k != .Simd && k != .Matrix && k != .Quaternion64 && k != .Quaternion128 && k != .Quaternion256 && k != .Soa && k != .Soa_Pointer && k != .String && k != .Slice && k != .Any
	if is_scalar {
		// Memory representation: a bool global is one byte, not i1.
		write_mem_type(e, g.type)
		strings.write_string(&e.out, " ")
		if k == .F32 || k == .F64 {
			fmt.sbprintf(&e.out, "0x%016x", k == .F32 ? transmute(u64)f64(f32(g.float_value)) : transmute(u64)g.float_value)
		} else if k == .Bool {
			fmt.sbprintf(&e.out, "%d", g.bool_value ? 1 : 0)
		} else if g.zero_initialized {
			strings.write_string(&e.out, "0")
		} else {
			write_const_int_for(e, g.type, g.int_value)
		}
	} else if len(g.aggregate_bytes) > 0 {
		fmt.sbprintf(&e.out, "[%d x i8] ", len(g.aggregate_bytes))
		write_byte_string(e, g.aggregate_bytes)
	} else {
		write_type(e, g.type)
		strings.write_string(&e.out, " zeroinitializer")
	}
	strings.write_string(&e.out, "\n")
}

// write_const_int_for is write_const_int for a raw payload (globals).
@(private)
write_const_int_for :: proc(e: ^Emitter, id: types.ID, value: u64) {
	tmp := ir.Inst{kind = .Const_Int, type = id, int_value = value}
	write_const_int(e, &tmp)
}

// --- tools ---

// find_in_path locates an executable by name (PATH search, or a path
// containing a slash). Returns an allocated string, or "" when missing. The
// caller owns the result.
find_in_path :: proc(name: string, allocator := context.allocator) -> string {
	has_slash := false
	for i in 0 ..< len(name) {
		if name[i] == '/' {
			has_slash = true
			break
		}
	}
	if has_slash {
		return os.exists(name) ? strings.clone(name, allocator) : ""
	}
	path_env := os.get_env("PATH", context.temp_allocator)
	if len(path_env) == 0 {
		return ""
	}
	start := 0
	for i := 0; i <= len(path_env); i += 1 {
		if i != len(path_env) && path_env[i] != ':' {
			continue
		}
		dir := path_env[start:i]
		if len(dir) == 0 {
			dir = "."
		}
		candidate := fmt.aprintf("%s/%s", dir, name, allocator = context.temp_allocator)
		if os.exists(candidate) {
			return strings.clone(candidate, allocator)
		}
		start = i + 1
	}
	return ""
}
