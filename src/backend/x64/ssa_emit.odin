package x64

import ir "../../ir"
import types "../../types"

// M8.2: per-procedure SSA backend driver.
//
// For each procedure the backend:
//   1. lowers the checked procedure to SSA IR (src/ir/lower.odin),
//   2. selects MIR (ssa_select.odin),
//   3. allocates every vreg to a frame slot (ssa_regalloc.odin),
//   4. emits a prologue (params from ABI locations), the MIR body, and the
//      shared epilogue via the encoder (ssa_encode.odin).
//
// Procedures outside the covered subset fall back to the direct emitter. To
// keep mixed modules sound, an SSA procedure may only call procedures that are
// themselves SSA-emitted: the SSA caller does not carry a context value, so it
// never hands one to a direct-emitted callee that might use it. The fallback
// count is reported through Emitted_Module and printed with -show-timings.

@(private)
SSA_Proc_State :: enum u8 {
	Unknown,
	Ok,
	No,
}

@(private)
SSA_State :: struct {
	lower:      ir.Lower_Module,
	ready:      bool, // lower is initialized
	planned:    bool, // proc_state is computed
	proc_state: []SSA_Proc_State,
	emitted:    int,
	fell_back:  int,
}

@(private)
ssa_state_init :: proc(m: ^Module_Builder) {
	if m.ssa.ready {
		return
	}
	ir.lower_module_init(&m.ssa.lower, m.program)
	m.ssa.proc_state = make([]SSA_Proc_State, len(m.program.procs))
	m.ssa.ready = true
}

@(private)
ssa_state_destroy :: proc(m: ^Module_Builder) {
	if !m.ssa.ready {
		return
	}
	ir.lower_module_destroy(&m.ssa.lower)
	delete(m.ssa.proc_state)
	m.ssa = SSA_State{}
}

// ssa_plan decides once per module which procedures the SSA backend emits.
// A procedure is SSA-emittable when it lowers, selects, and every procedure it
// calls is SSA-emittable too (greatest fixpoint over the call graph, so
// recursive cycles are fine as long as every member is emittable).
@(private)
ssa_plan :: proc(m: ^Module_Builder) {
	if m.ssa.planned {
		return
	}
	m.ssa.planned = true
	ssa_state_init(m)
	n := len(m.program.procs)
	states := make([]SSA_Proc_State, n)
	calls := make([][]int, n)
	defer {
		for c in calls {
			delete(c)
		}
		delete(calls)
	}
	for i in 0 ..< n {
		fn, lowered, _ := ir.lower_module_proc(&m.ssa.lower, i)
		if !lowered {
			continue
		}
		mir: M_Function
		sel_ok, _ := select_function(m, fn, &mir)
		if sel_ok {
			states[i] = .Ok
			calls[i] = make([]int, len(mir.calls))
			copy(calls[i], mir.calls[:])
		}
		m_function_destroy(&mir)
	}
	changed := true
	for changed {
		changed = false
		for i in 0 ..< n {
			if states[i] != .Ok {
				continue
			}
			for c in calls[i] {
				if c < 0 || c >= n || states[c] != .Ok {
					states[i] = .No
					changed = true
					break
				}
			}
		}
	}
	m.ssa.proc_state = states
}

// emit_procedure_ssa emits procedure `index` with the SSA backend. Returns
// false when the procedure is not in the SSA subset; the caller then emits it
// with the direct emitter. On success offsets[index] is set like
// emit_procedure does.
@(private)
emit_procedure_ssa :: proc(m: ^Module_Builder, offsets: []int, index: int) -> bool {
	ssa_plan(m)
	if index < 0 || index >= len(m.ssa.proc_state) || m.ssa.proc_state[index] != .Ok {
		m.ssa.fell_back += 1
		return false
	}
	fn, lowered, _ := ir.lower_module_proc(&m.ssa.lower, index)
	if !lowered {
		m.ssa.fell_back += 1
		return false
	}
	mir: M_Function
	defer m_function_destroy(&mir)
	sel_ok, _ := select_function(m, fn, &mir)
	if !sel_ok {
		m.ssa.fell_back += 1
		return false
	}
	pd := &m.program.procs[index]
	tt := &m.program.types
	param_types := make([]types.ID, pd.param_count)
	defer delete(param_types)
	for pi in 0 ..< pd.param_count {
		param_types[pi] = pd.locals[pi].type
	}
	layout := classify_arguments(tt, pd.return_type, false, param_types, pd.has_context, false)
	defer delete(layout.locations)
	assert(!layout.uses_sret && !layout.uses_multi_out, "ssa: hidden result pointer in selected proc")

	alloc := allocate_mir(&mir, mir.outgoing)
	defer delete(alloc.slots)

	offsets[index] = len(m.e.code)
	e := &m.e
	push_r64(e, .RBP)
	mov_r64_r64(e, .RBP, .RSP)
	if alloc.frame_size > 0 {
		sub_r64_imm32(e, .RSP, u32(alloc.frame_size))
	}

	// Store incoming ABI locations into parameter slots. Values are kept in
	// canonical 64-bit form in slots, so narrow integers are normalized first.
	for loc, i in layout.locations {
		if i >= len(mir.params) {
			break
		}
		v := mir.params[i]
		slot := alloc.slots[int(v)]
		type_id := pd.locals[i].type
		kind := types.kind_of(tt, type_id)
		if loc.kind == .Stack {
			disp := 16 + i32(loc.stack_offset)
			if kind == .F32 {
				movss_xmm_m32(e, .XMM0, .RBP, disp)
				movss_m32_xmm(e, .RBP, -slot, .XMM0)
			} else if kind == .F64 {
				movsd_xmm_m64(e, .XMM0, .RBP, disp)
				movsd_m64_xmm(e, .RBP, -slot, .XMM0)
			} else if is_int_scalar_kind(kind) {
				emit_load_int_from_mem(e, kind, .RBP, disp)
				mov_m64_r64(e, .RBP, -slot, .RAX)
			} else {
				mov_r64_m64(e, .RAX, .RBP, disp)
				mov_m64_r64(e, .RBP, -slot, .RAX)
			}
		} else if loc.float_reg {
			if kind == .F32 {
				movss_m32_xmm(e, .RBP, -slot, Xmm(u8(loc.reg_start)))
			} else {
				movsd_m64_xmm(e, .RBP, -slot, Xmm(u8(loc.reg_start)))
			}
		} else {
			reg := ARG_REGS[loc.word_reg[0]]
			if is_int_scalar_kind(kind) {
				mov_r64_r64(e, .RAX, reg)
				emit_normalize_rax(e, kind)
				mov_m64_r64(e, .RBP, -slot, .RAX)
			} else {
				mov_m64_r64(e, .RBP, -slot, reg)
			}
		}
	}

	encode_mir(m, &mir, alloc)
	m.ssa.emitted += 1
	return true
}
