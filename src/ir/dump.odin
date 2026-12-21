package ir

import "../types"
import "core:fmt"
import "core:strings"

// Textual IR dump: a deterministic, QBE-like rendering used for debugging and
// golden tests. The format is stable: unchanged IR always dumps identically.
//
// Blocks are named @entry and @b<index>; values are %<id> in creation order.

// dump_function renders one function. The returned string is allocated with
// the context allocator and owned by the caller.
dump_function :: proc(fn: ^Function, tt: ^types.Table) -> string {
	buf: strings.Builder
	fmt.sbprintf(&buf, "function $%s(", fn.name)
	for p, i in fn.params {
		if i > 0 { fmt.sbprintf(&buf, ", ") }
		fmt.sbprintf(&buf, "%%%d: ", u32(p))
		dump_type(&buf, tt, fn.values[int(p)].type)
	}
	fmt.sbprintf(&buf, ") -> ")
	if len(fn.return_types) == 0 {
		fmt.sbprintf(&buf, "()")
	} else if len(fn.return_types) == 1 {
		dump_type(&buf, tt, fn.return_types[0])
	} else {
		fmt.sbprintf(&buf, "(")
		for r, i in fn.return_types {
			if i > 0 { fmt.sbprintf(&buf, ", ") }
			dump_type(&buf, tt, r)
		}
		fmt.sbprintf(&buf, ")")
	}
	fmt.sbprintf(&buf, " {{\n")
	for &block, b in fn.blocks {
		if b == 0 {
			fmt.sbprintf(&buf, "@entry:\n")
		} else {
			fmt.sbprintf(&buf, "@b%d:\n", b)
		}
		for inst_idx in block.insts {
			dump_inst(&buf, fn, &fn.insts[int(inst_idx)])
		}
	}
	fmt.sbprintf(&buf, "}}\n")
	return strings.to_string(buf)
}

// dump_module renders every function in `fns`, separated by a blank line.
dump_functions :: proc(fns: []Function, tt: ^types.Table) -> string {
	buf: strings.Builder
	for &fn, i in fns {
		if i > 0 { fmt.sbprintf(&buf, "\n") }
		fmt.sbprintf(&buf, "%s", dump_function(&fn, tt))
	}
	return strings.to_string(buf)
}

@(private)
dump_type :: proc(buf: ^strings.Builder, tt: ^types.Table, id: types.ID) {
	if id == types.INVALID {
		fmt.sbprintf(buf, "void")
		return
	}
	name := types.name_of(tt, id)
	if name == "" {
		fmt.sbprintf(buf, "#%d", id)
		return
	}
	fmt.sbprintf(buf, "%s", name)
}

@(private)
pred_text :: proc(pred: Cmp_Pred) -> string {
	#partial switch pred {
	case .Eq: return "eq"
	case .Ne: return "ne"
	case .Lt: return "lt"
	case .Le: return "le"
	case .Gt: return "gt"
	case .Ge: return "ge"
	case .Ult: return "ult"
	case .Ule: return "ule"
	case .Ugt: return "ugt"
	case .Uge: return "uge"
	}
	return "?"
}

@(private)
convert_text :: proc(kind: Inst_Kind, op: u8) -> string {
	#partial switch kind {
	case .Ext: return op != 0 ? "sext" : "zext"
	case .Trunc: return "trunc"
	case .Bitcast: return "bitcast"
	case .SIToFP: return "sitofp"
	case .UIToFP: return "uitofp"
	case .FPToSI: return "fptosi"
	case .FPToUI: return "fptoui"
	case .FPExt: return "fpext"
	case .FPTrunc: return "fptrunc"
	case: return "convert"
	}
}

@(private)
dump_inst :: proc(buf: ^strings.Builder, fn: ^Function, inst: ^Inst) {
	args := inst_args(fn, inst)
	fmt.sbprintf(buf, "\t")
	if inst.result != INVALID_VALUE {
		fmt.sbprintf(buf, "%%%d = ", u32(inst.result))
	}
	#partial switch inst.kind {
	case .Const_Int:
		fmt.sbprintf(buf, "const_int %d", i64(inst.int_value))
	case .Const_Float:
		fmt.sbprintf(buf, "const_float %v", inst.float_value)
	case .Const_Str:
		fmt.sbprintf(buf, "const_str %q", string(inst.bytes))
	case .Global_Addr:
		fmt.sbprintf(buf, "global_addr %d", inst.int_value)
	case .Proc_Addr:
		fmt.sbprintf(buf, "proc_addr %d", inst.int_value)
	case .Hasher_Addr:
		fmt.sbprintf(buf, "hasher_addr %d", inst.int_value)
	case .Undef:
		fmt.sbprintf(buf, "undef")
	case .Copy:
		fmt.sbprintf(buf, "copy %%%d", u32(args[0]))
	case .Phi:
		fmt.sbprintf(buf, "phi [")
		preds := inst_phi_preds(fn, inst)
		for a, i in args {
			if i > 0 { fmt.sbprintf(buf, ", ") }
			p := preds[i]
			if p == 0 {
				fmt.sbprintf(buf, "@entry: %%%d", u32(a))
			} else {
				fmt.sbprintf(buf, "@b%d: %%%d", u32(p), u32(a))
			}
		}
		fmt.sbprintf(buf, "]")
	case .Select:
		fmt.sbprintf(buf, "select %%%d, %%%d, %%%d", u32(args[0]), u32(args[1]), u32(args[2]))
	case .Add, .Sub, .Mul, .SDiv, .UDiv, .SRem, .URem, .And, .Or, .Xor, .Shl, .Shr, .Sar:
		fmt.sbprintf(buf, "%s %%%d, %%%d", kind_text(inst.kind), u32(args[0]), u32(args[1]))
	case .Neg, .Not:
		fmt.sbprintf(buf, "%s %%%d", kind_text(inst.kind), u32(args[0]))
	case .FAdd, .FSub, .FMul, .FDiv:
		fmt.sbprintf(buf, "%s %%%d, %%%d", kind_text(inst.kind), u32(args[0]), u32(args[1]))
	case .FNeg:
		fmt.sbprintf(buf, "fneg %%%d", u32(args[0]))
	case .Sqrt:
		fmt.sbprintf(buf, "sqrt %%%d", u32(args[0]))
	case .ICmp:
		fmt.sbprintf(buf, "icmp %s %%%d, %%%d", pred_text(Cmp_Pred(inst.op)), u32(args[0]), u32(args[1]))
	case .FCmp:
		fmt.sbprintf(buf, "fcmp %s %%%d, %%%d", pred_text(Cmp_Pred(inst.op)), u32(args[0]), u32(args[1]))
	case .Ext, .Trunc, .Bitcast, .SIToFP, .UIToFP, .FPToSI, .FPToUI, .FPExt, .FPTrunc:
		fmt.sbprintf(buf, "%s %%%d", convert_text(inst.kind, inst.op), u32(args[0]))
	case .Alloca:
		if inst.size < 0 && len(args) == 2 {
			fmt.sbprintf(buf, "alloca dyn %%%d, align %%%d", u32(args[0]), u32(args[1]))
		} else if inst.size < 0 && len(args) == 1 {
			fmt.sbprintf(buf, "alloca dyn %%%d, align %d", u32(args[0]), inst.align)
		} else {
			fmt.sbprintf(buf, "alloca %d, align %d", inst.size, inst.align)
		}
	case .Load:
		fmt.sbprintf(buf, "load %%%d", u32(args[0]))
	case .Store:
		fmt.sbprintf(buf, "store %%%d, %%%d", u32(args[0]), u32(args[1]))
	case .Blit:
		fmt.sbprintf(buf, "blit %%%d, %%%d, %d", u32(args[0]), u32(args[1]), inst.size)
	case .Mem_Zero:
		fmt.sbprintf(buf, "mem_zero %%%d, %d", u32(args[0]), inst.size)
	case .Mem_Copy_Dyn:
		fmt.sbprintf(buf, "mem_copy_dyn %%%d, %%%d, %%%d", u32(args[0]), u32(args[1]), u32(args[2]))
	case .Mem_Zero_Dyn:
		fmt.sbprintf(buf, "mem_zero_dyn %%%d, %%%d", u32(args[0]), u32(args[1]))
	case .Elem_Ptr:
		fmt.sbprintf(buf, "elem_ptr %%%d, %%%d, stride %d, offset %d", u32(args[0]), u32(args[1]), inst.size, inst.align)
	case .Field_Ptr:
		fmt.sbprintf(buf, "field_ptr %%%d, offset %d", u32(args[0]), inst.size)
	case .Atomic_Load:
		fmt.sbprintf(buf, "atomic_load %%%d", u32(args[0]))
	case .Atomic_Store:
		fmt.sbprintf(buf, "atomic_store %%%d, %%%d", u32(args[0]), u32(args[1]))
	case .Atomic_RMW:
		fmt.sbprintf(buf, "atomic_rmw %v %%%d, %%%d", Atomic_RMW_Op(inst.op), u32(args[0]), u32(args[1]))
	case .Atomic_CAS:
		fmt.sbprintf(buf, "atomic_cas %%%d, %%%d, %%%d", u32(args[0]), u32(args[1]), u32(args[2]))
	case .Atomic_Fence:
		fmt.sbprintf(buf, "atomic_fence")
	case .Stack_Addr:
		fmt.sbprintf(buf, "stack_addr %v, level %d", Stack_Source(inst.op), inst.int_value)
	case .Read_Cycle_Counter:
		fmt.sbprintf(buf, "read_cycle_counter")
	case .Cpuid:
		fmt.sbprintf(buf, "cpuid %%%d, %%%d -> %%%d", u32(args[0]), u32(args[1]), u32(args[2]))
	case .Xgetbv:
		fmt.sbprintf(buf, "xgetbv %%%d -> %%%d", u32(args[0]), u32(args[1]))
	case .Debug_Trap:
		fmt.sbprintf(buf, "debug_trap")
	case .Mem_Cmp:
		fmt.sbprintf(buf, "mem_cmp %v unit %d %%%d, %%%d, %%%d, %%%d", Mem_Cmp_Mode(inst.op), inst.size, u32(args[0]), u32(args[1]), u32(args[2]), u32(args[3]))
	case .Deep_Eq:
		fmt.sbprintf(buf, "deep_eq %d %%%d, %%%d", inst.int_value, u32(args[0]), u32(args[1]))
	case .Make_Pair:
		fmt.sbprintf(buf, "make_pair %%%d, %%%d", u32(args[0]), u32(args[1]))
	case .Pair_Lo:
		fmt.sbprintf(buf, "pair_lo %%%d", u32(args[0]))
	case .Pair_Hi:
		fmt.sbprintf(buf, "pair_hi %%%d", u32(args[0]))
	case .Call:
		if len(args) == 1 {
			fmt.sbprintf(buf, "call %%%d()", u32(args[0]))
		} else {
			fmt.sbprintf(buf, "call %%%d(", u32(args[0]))
			for a, i in args[1:] {
				if i > 0 { fmt.sbprintf(buf, ", ") }
				fmt.sbprintf(buf, "%%%d", u32(a))
			}
			fmt.sbprintf(buf, ")")
		}
	case .Br:
		if args[0] == 0 {
			fmt.sbprintf(buf, "br @entry")
		} else {
			fmt.sbprintf(buf, "br @b%d", u32(args[0]))
		}
	case .Cond_Br:
		if args[1] == 0 {
			fmt.sbprintf(buf, "cond_br %%%d, @entry, ", u32(args[0]))
		} else {
			fmt.sbprintf(buf, "cond_br %%%d, @b%d, ", u32(args[0]), u32(args[1]))
		}
		if args[2] == 0 {
			fmt.sbprintf(buf, "@entry")
		} else {
			fmt.sbprintf(buf, "@b%d", u32(args[2]))
		}
	case .Ret:
		if len(args) == 0 {
			fmt.sbprintf(buf, "ret")
		} else if len(args) == 1 {
			fmt.sbprintf(buf, "ret %%%d", u32(args[0]))
		} else {
			fmt.sbprintf(buf, "ret ")
			for a, i in args {
				if i > 0 { fmt.sbprintf(buf, ", ") }
				fmt.sbprintf(buf, "%%%d", u32(a))
			}
		}
	case .Unreachable:
		fmt.sbprintf(buf, "unreachable")
	case .Trap:
		if len(args) == 1 {
			fmt.sbprintf(buf, "trap %%%d", u32(args[0]))
		} else {
			fmt.sbprintf(buf, "trap")
		}
	case .Switch:
		fmt.sbprintf(buf, "switch %%%d", u32(args[0]))
		for a in args[1:] {
			if a == 0 {
				fmt.sbprintf(buf, ", @entry")
			} else {
				fmt.sbprintf(buf, ", @b%d", u32(a))
			}
		}
	case:
		fmt.sbprintf(buf, "%s", kind_text(inst.kind))
	}
	fmt.sbprintf(buf, "\n")
}

@(private)
kind_text :: proc(kind: Inst_Kind) -> string {
	#partial switch kind {
	case .Add: return "add"
	case .Sub: return "sub"
	case .Mul: return "mul"
	case .SDiv: return "sdiv"
	case .UDiv: return "udiv"
	case .SRem: return "srem"
	case .URem: return "urem"
	case .And: return "and"
	case .Or: return "or"
	case .Xor: return "xor"
	case .Shl: return "shl"
	case .Shr: return "shr"
	case .Sar: return "sar"
	case .Neg: return "neg"
	case .Not: return "not"
	case .FAdd: return "fadd"
	case .FSub: return "fsub"
	case .FMul: return "fmul"
	case .FDiv: return "fdiv"
	case: return "?"
	}
}
