package x64

import ir "../../ir"
import arena "../../arena"
import types "../../types"
import checked "../../checked"
import "core:fmt"
import "core:os"
import "core:sys/linux"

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
// keep mixed modules sound, an SSA procedure may call a direct-emitted
// callee only when the call needs no context the caller cannot supply
// from a context local (see ssa_plan). The fallback count is reported
// through Emitted_Module and printed with -show-timings.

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
	// optimized[i]: the IR pass pipeline already ran on procedure i. The
	// lowered function is cached, so the passes must run exactly once.
	optimized:   []bool,
	pass_failed: []bool, // the pipeline produced invalid IR (debug verification only)
	verify_ir:   bool,
	verify_alloc: bool,
	// Byte budget for the memory the SSA backend itself has requested (0 = no
	// limit), and the deterministic running total charged against it: past
	// the budget every remaining procedure is emitted by the direct emitter
	// instead of running the compiler out of memory.
	mem_budget:  int,
	owned:       int,
	emitted:     int,
	fell_back:   int,
	vregs:       int,
	spilled:     int,
	in_regs:     int,
	folds:       int,
	coalesced:   int,
	splits:      int,
	remat:       int,
	pair_regs:   int,
	peeps:       int,
	promoted:    int,
	folded_const: int,
	unified:     int,
	cse:         int,
	forwarded:   int,
	eliminated:  int,
	blocks_gone: int,
}

@(private)
ssa_state_init :: proc(m: ^Module_Builder) {
	if m.ssa.ready {
		return
	}
	ir.lower_module_init(&m.ssa.lower, m.program)
	m.ssa.proc_state = make([]SSA_Proc_State, len(m.program.procs))
	m.ssa.optimized = make([]bool, len(m.program.procs))
	m.ssa.pass_failed = make([]bool, len(m.program.procs))
	m.ssa.mem_budget = ssa_mem_budget()
	m.ssa.verify_ir = os.get_env("ODINC_DEBUG_IR_VERIFY", context.temp_allocator) != ""
	m.ssa.verify_alloc = os.get_env("ODINC_DEBUG_SSA_VERIFY", context.temp_allocator) != ""
	m.ssa.ready = true
}

@(private)
ssa_state_destroy :: proc(m: ^Module_Builder) {
	if !m.ssa.ready {
		return
	}
	ir.lower_module_destroy(&m.ssa.lower)
	delete(m.ssa.proc_state)
	delete(m.ssa.optimized)
	delete(m.ssa.pass_failed)
	m.ssa = SSA_State{}
}

// ssa_dump_proc reports whether procedure `name`'s MIR should be dumped:
// ODINC_DEBUG_SSA_DUMP_PROC narrows ODINC_DEBUG_SSA_DUMP / ODINC_DEBUG_SSA_DUMP_ALLOC to
// matching names (a debugging aid for one procedure at a time).
@(private)
ssa_dump_proc :: proc(name: string) -> bool {
	filter := os.get_env("ODINC_DEBUG_SSA_DUMP_PROC", context.temp_allocator)
	return filter == "" || contains_substring(name, filter)
}

// ssa_mem_budget returns the byte budget for the SSA backend's live arena
// footprint. ODINC_SSA_MEM_BUDGET_MB overrides it; by default, when the process
// runs under an address-space limit (ulimit -v, a container limit), half of
// that limit is the budget: the rest of the address space holds the frontend's
// own data, the temp arena and the runtime. Without a limit there is none.
@(private)
ssa_mem_budget :: proc() -> int {
	if v := os.get_env("ODINC_SSA_MEM_BUDGET_MB", context.temp_allocator); v != "" {
		mb := 0
		for c in v {
			if c < '0' || c > '9' {
				return 0
			}
			mb = mb * 10 + int(c - '0')
		}
		return mb * 1024 * 1024
	}
	when ODIN_OS == .Linux {
		lim: linux.RLimit
		if linux.getrlimit(.AS, &lim) == .NONE && lim.cur > 0 && lim.cur != ~uint(0) {
			return int(lim.cur / 2)
		}
	}
	return 0
}

// SSA memory accounting. The budget decision must be a function of the
// program, not of the process's heap layout: the frontend's own arena
// footprint (which the parse worker count changes) has nothing to do with how
// much memory codegen will need, so the SSA backend charges only the memory
// its own work requests. ssa_mem_mark records the arena byte counters and
// ssa_mem_account adds what the bracketed SSA work allocated, minus what it
// returned (a scoped allocator's blocks, a released function arena). The
// counters are sums of requested sizes - no addresses - and the SSA code path
// is deterministic for a given checked program, so the accumulated total is
// too.
@(private)
Ssa_Mem_Mark :: struct {
	allocated: int,
	reclaimed: int,
}

@(private)
ssa_mem_mark :: proc() -> Ssa_Mem_Mark {
	return {allocated = arena.total_allocated, reclaimed = arena.total_reclaimed}
}

@(private)
ssa_mem_account :: proc(m: ^Module_Builder, mark: Ssa_Mem_Mark) {
	m.ssa.owned += (arena.total_allocated - mark.allocated) - (arena.total_reclaimed - mark.reclaimed)
}

// ssa_function lowers procedure `index` and applies the fixed IR pass pipeline
// (mem2reg + simplification) exactly once. The pipeline is skipped with
// -ssa-passes:off, which keeps the pre-pass IR available as a reference mode.
@(private)
ssa_function :: proc(m: ^Module_Builder, index: int) -> (fn: ^ir.Function, ok: bool, reason: string) {
	fn, ok, reason = ir.lower_module_proc(&m.ssa.lower, index)
	if !ok {
		return
	}
	if m.ssa.pass_failed[index] {
		return nil, false, "IR passes produced invalid IR"
	}
	if m.ssa.optimized[index] {
		return
	}
	m.ssa.optimized[index] = true
	stats, pass_ok := ir.run_passes(fn, &m.program.types, m.ssa_passes, m.ssa.verify_ir)
	m.ssa.promoted += stats.mem2reg_promoted
	m.ssa.folded_const += stats.folded
	m.ssa.unified += stats.unified
	m.ssa.cse += stats.cse
	m.ssa.forwarded += stats.forwarded
	m.ssa.eliminated += stats.dce_removed
	m.ssa.blocks_gone += stats.blocks_removed
	if !pass_ok {
		m.ssa.pass_failed[index] = true
		return nil, false, "IR passes produced invalid IR"
	}
	return
}

// ssa_plan decides once per module which procedures the SSA backend emits.
// A procedure is SSA-emittable when it lowers, selects, and it can hand a
// context to every context-taking callee it calls (greatest fixpoint over
// the call graph, so recursive cycles are fine as long as every member is
// emittable).
//
// Handing a context needs a context local (`context_local >= 0`), not an
// incoming one: a contextless procedure that materializes its own context
// (`context = runtime.default_context()` bodies, `"c"` thread entries,
// `__odinc_global_init`) initializes the local exactly like the direct
// emitter and passes its address, so it may call direct-emitted
// context-taking callees (M8.168). A procedure with no context local
// cannot: lowering already fails those calls precisely ("call needs a
// context this procedure has none for"), and this fixpoint is the
// belt-and-braces guard for any call shape lowering might not check.
// Foreign procedures themselves are still rejected by lowering.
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
		if m.ssa.mem_budget > 0 && m.ssa.owned > m.ssa.mem_budget {
			// Out of the SSA memory budget: the remaining procedures are
			// emitted by the direct emitter (never planned as SSA).
			if os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
				fmt.eprintfln("ssa plan: budget exhausted at %s", m.program.procs[i].name)
			}
			break
		}
		if os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
			fmt.eprintfln("ssa plan: %s", m.program.procs[i].name)
		}
		mark := ssa_mem_mark()
		fn, lowered, lower_reason := ssa_function(m, i)
		if !lowered {
			ssa_mem_account(m, mark)
			if os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
				fmt.eprintfln("ssa lower failed: %s (%s)", m.program.procs[i].name, lower_reason)
			}
			continue
		}
		mir: M_Function
		sel_ok, sel_reason := select_function(m, fn, &mir)
		if !sel_ok && os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
			fmt.eprintfln("ssa select failed: %s (%s)", m.program.procs[i].name, sel_reason)
		}
		if sel_ok {
			states[i] = .Ok
			calls[i] = make([]int, len(mir.calls))
			copy(calls[i], mir.calls[:])
		}
		m_function_destroy(&mir)
		ssa_mem_account(m, mark)
	}
	if os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
		// Call graph dump (names only), for building call-closed ONLY sets.
		for i in 0 ..< n {
			if len(calls[i]) == 0 {
				continue
			}
			fmt.eprintf("ssa calls: %s ->", m.program.procs[i].name)
			for c in calls[i] {
				if c >= 0 && c < n {
					fmt.eprintf(" %s", m.program.procs[c].name)
				}
			}
			fmt.eprintln()
		}
	}
	// ODINC_DEBUG_SSA_ONLY / ODINC_DEBUG_SSA_SKIP (comma-separated name substrings) narrow
	// the plan for bisecting a miscompile: the fixpoint below demotes every
	// caller of a removed procedure, so the emitted set stays sound.
	only := os.get_env("ODINC_DEBUG_SSA_ONLY", context.temp_allocator)
	skip := os.get_env("ODINC_DEBUG_SSA_SKIP", context.temp_allocator)
	if only != "" || skip != "" {
		for i in 0 ..< n {
			name := m.program.procs[i].name
			if only != "" && !name_in_list(only, name) {
				states[i] = .No
			}
			if skip != "" && name_in_list(skip, name) {
				states[i] = .No
			}
		}
	}
	changed := true
	for changed {
		changed = false
		for i in 0 ..< n {
			if states[i] != .Ok {
				continue
			}
			for c in calls[i] {
				if c < 0 || c >= n {
					states[i] = .No
					changed = true
					break
				}
				if states[c] == .Ok {
					continue
				}
				// A callee that needs a context is callable when this
				// procedure has a context local to hand it: the lowering
				// passes the address of that local (materialized and
				// initialized like the direct emitter's, for contextful
				// and self-initializing contextless procedures alike).
				// Only a procedure with no context local demotes. The
				// linear-scan bugs the wider set exposed are fixed
				// (docs/ssa_backend_status.md M8.52, M8.168).
				if m.program.procs[c].has_context && m.program.procs[i].context_local < 0 {
					if os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
						fmt.eprintfln("ssa plan: demote %s (callee %s needs a context)", m.program.procs[i].name, m.program.procs[c].name)
					}
					states[i] = .No
					changed = true
					break
				}
			}
		}
	}
	// The plan keeps only the decision and the call list for procedures the
	// SSA backend will not emit: they are handled by the direct emitter,
	// which never reads the IR, and unreachable procedures are not emitted
	// at all. Release their IR now instead of holding every lowered function
	// until the build exits, which is what exhausts memory on a
	// compiler-sized program. Procedures that will be emitted keep theirs
	// (the emitter releases each after emitting it).
	for i in 0 ..< n {
		will_emit := states[i] == .Ok && (i >= len(m.reachable) || m.reachable[i])
		if !will_emit {
			ir.lower_module_proc_release(&m.ssa.lower, i)
		}
	}
	m.ssa.proc_state = states
}

// name_in_list reports whether any comma-separated substring of `list` occurs
// in `name`.
@(private)
name_in_list :: proc(list: string, name: string) -> bool {
	start := 0
	for i in 0 ..< len(list) {
		if list[i] != ',' {
			continue
		}
		part := list[start:i]
		if len(part) > 0 && contains_substring(name, part) {
			return true
		}
		start = i + 1
	}
	part := list[start:]
	return len(part) > 0 && contains_substring(name, part)
}

@(private)
contains_substring :: proc(haystack: string, needle: string) -> bool {
	if len(needle) > len(haystack) {
		return false
	}
	for i in 0 ..= len(haystack) - len(needle) {
		match := true
		for j in 0 ..< len(needle) {
			if haystack[i + j] != needle[j] {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

// emit_procedure_ssa emits procedure `index` with the SSA backend. Returns
// false when the procedure is not in the SSA subset; the caller then emits it
// with the direct emitter. On success offsets[index] is set like
// emit_procedure does.
@(private)
emit_procedure_ssa :: proc(m: ^Module_Builder, offsets: []int, index: int) -> bool {
	ssa_plan(m)
	debug := os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != ""
	if index < 0 || index >= len(m.ssa.proc_state) || m.ssa.proc_state[index] != .Ok {
		m.ssa.fell_back += 1
		if debug {
			fmt.eprintfln("ssa fallback: %s (plan)", m.program.procs[index].name)
		}
		return false
	}
	if m.ssa.mem_budget > 0 && m.ssa.owned > m.ssa.mem_budget {
		m.ssa.fell_back += 1
		if debug {
			fmt.eprintfln("ssa fallback: %s (memory budget)", m.program.procs[index].name)
		}
		return false
	}
	mark := ssa_mem_mark()
	defer ssa_mem_account(m, mark)
	fn, lowered, reason := ssa_function(m, index)
	if !lowered {
		m.ssa.fell_back += 1
		if debug {
			fmt.eprintfln("ssa fallback: %s (lower: %s)", m.program.procs[index].name, reason)
		}
		return false
	}
	mir: M_Function
	defer m_function_destroy(&mir)
	sel_ok, sel_reason := select_function(m, fn, &mir)
	if !sel_ok {
		m.ssa.fell_back += 1
		if debug {
			fmt.eprintfln("ssa fallback: %s (select: %s)", m.program.procs[index].name, sel_reason)
		}
		return false
	}
	pd := &m.program.procs[index]
	if debug {
		fmt.eprintfln("ssa try: %s", pd.name)
	}
	tt := &m.program.types
	param_types := make([]types.ID, pd.param_count)
	defer delete(param_types)
	for pi in 0 ..< pd.param_count {
		param_types[pi] = pd.locals[pi].type
	}
	has_multi := mir.hidden_out != INVALID_VREG
	layout := classify_arguments(tt, pd.return_type, has_multi, param_types, pd.has_context, false)
	defer delete(layout.locations)
	if layout.uses_sret {
		// A procedure returning a >16-byte aggregate takes a hidden result
		// pointer. Selection does not build that ABI yet (callers already fall
		// back with "call with hidden result pointer"), so the procedure itself
		// falls back too instead of being emitted with the wrong convention.
		m.ssa.fell_back += 1
		if debug {
			fmt.eprintfln("ssa fallback: %s (sret)", pd.name)
		}
		return false
	}
	assert(layout.uses_multi_out == has_multi, "ssa: hidden result pointer mismatch")

	if env := os.get_env("ODINC_DEBUG_SSA_DUMP", context.temp_allocator); env != "" && ssa_dump_proc(pd.name) {
		m_function_dump(&mir, fmt.aprintf("pre-alloc %s", pd.name, allocator = context.temp_allocator))
	}
	if m.ssa.verify_alloc {
		// Name the procedure before the verifier can abort: a panic message
		// alone does not say which function failed.
		fmt.eprintfln("ssa verify: %s", pd.name)
	}
	if os.get_env("ODINC_DEBUG_FRAME", context.temp_allocator) != "" {
		// Frame layout prints while allocate_mir runs; this header binds
		// those lines to the procedure.
		fmt.eprintfln("frame-begin: %s", pd.name)
	}
	// The allocator's working set (liveness bitsets, intervals, segments, the
	// rewritten instruction list) is the SSA backend's largest allocation
	// pool, and the build arena never reuses memory. Run it under a scoped
	// child arena and copy its result out: the scope's blocks are returned at
	// once instead of living until the build exits.
	sa := arena.scoped_make(context.allocator)
	context.allocator = arena.scoped_allocator(&sa)
	alloc := allocate_mir(&mir, mir.outgoing, m.ssa_regalloc, m.ssa.verify_alloc, pd.name)
	ra_scope_promote(&sa, &mir, &alloc)
	context.allocator = sa.parent
	arena.scoped_destroy(&sa)
	defer m_alloc_destroy(&alloc)
	if env := os.get_env("ODINC_DEBUG_SSA_DUMP_ALLOC", context.temp_allocator); env != "" && ssa_dump_proc(pd.name) {
		m_function_dump(&mir, fmt.aprintf("post-alloc %s", pd.name, allocator = context.temp_allocator))
	}
	m.ssa.vregs += alloc.vregs
	m.ssa.spilled += alloc.spilled
	m.ssa.in_regs += alloc.in_regs
	m.ssa.coalesced += alloc.coalesced
	m.ssa.splits += alloc.splits
	m.ssa.remat += alloc.remat
	m.ssa.pair_regs += alloc.pair_regs
	m.ssa.peeps += alloc.peeps
	if os.get_env("ODINC_DEBUG_FRAME", context.temp_allocator) != "" {
		fmt.eprintfln("frame: %s total=%d vregs=%d spilled=%d slots=%d allocas=%d outgoing=%d%s pool=%d base=%d", pd.name, alloc.frame_size, alloc.vregs, alloc.spilled, alloc.frame_slots, alloc.frame_allocas, mir.outgoing, alloc.frame_unified ? " unified" : "", alloc.frame_pool, alloc.frame_base)
	}

	offsets[index] = len(m.e.code)
	defer ir.lower_module_proc_release(&m.ssa.lower, index)
	if debug {
		fmt.eprintfln("ssa emit: %s @%d", pd.name, offsets[index])
	}
	e := &m.e
	push_r64(e, .RBP)
	mov_r64_r64(e, .RBP, .RSP)
	if alloc.frame_align > 16 {
		// Over-aligned frame: round rbp down so every slot below it keeps its
		// own alignment (rbp is only 16-byte aligned). The original rbp is
		// saved at the top of the frame for the epilogue and for incoming
		// stack arguments.
		mov_r64_r64(e, .RAX, .RBP)
		and_r64_imm32(e, .RBP, u32(~u64(alloc.frame_align - 1)))
	}
	// rsp is reserved from the original rbp, not from the rounded-down one:
	// afterwards rsp + frame_size + frame_align is the original rbp, so
	// incoming stack arguments stay at a fixed rsp-relative displacement and
	// the extra padding keeps rsp below every frame slot.
	frame := alloc.frame_size
	if alloc.frame_align > 16 {
		frame += alloc.frame_align
	}
	if frame > 0 {
		sub_r64_imm32(e, .RSP, u32(frame))
	}
	if alloc.frame_align > 16 {
		mov_m64_r64(e, .RBP, -alloc.rbp_save_disp, .RAX)
	}
	// Save callee-saved registers the allocator used (restored in the
	// epilogue) before any parameter move can overwrite them.
	for i in 0 ..< alloc.saved_count {
		mov_m64_r64(e, .RBP, -alloc.saved_disp[i], alloc.saved_gp[i])
	}

	if alloc.mode == .Spill {
		// Reference allocator: every vreg lives in a frame slot. Store incoming
		// ABI locations into parameter slots. Values are kept in canonical
		// 64-bit form in slots, so narrow integers are normalized first.
		for loc, i in layout.locations {
			if i >= len(mir.params) {
				break
			}
			v := mir.params[i]
			type_id := pd.locals[i].type
			if ir.value_class(tt, type_id) == .Mem {
				if off := agg_param_frame_off(&mir, &alloc, i); off != 0 {
					emit_aggregate_param(m, &alloc, off, loc)
				}
				continue
			}
			if ir.value_class(tt, type_id) == .Vec128 {
				// One whole XMM word: a single 16-byte store into the slot.
				slot := alloc.slots[int(v)]
				if loc.kind == .Stack {
					base, disp := incoming_stack_base(&alloc, i32(loc.stack_offset))
					movups_xmm_m128(e, .XMM0, base, disp)
					movups_m128_xmm(e, .RBP, -slot, .XMM0)
				} else {
					movups_m128_xmm(e, .RBP, -slot, Xmm(u8(loc.word_reg[0])))
				}
				continue
			}
			slot := alloc.slots[int(v)]
			kind := types.kind_of(tt, type_id)
			words := 1
			if ra_vreg_words(&mir, int(v)) == 2 {
				words = 2
			}
			if loc.kind == .Stack {
				base, base_disp := incoming_stack_base(&alloc, i32(loc.stack_offset))
				for w in 0 ..< words {
					disp := base_disp + i32(8 * w)
					word_slot := slot - i32(8 * w)
					if kind == .F32 {
						movss_xmm_m32(e, .XMM0, base, disp)
						movss_m32_xmm(e, .RBP, -word_slot, .XMM0)
					} else if kind == .F64 {
						movsd_xmm_m64(e, .XMM0, base, disp)
						movsd_m64_xmm(e, .RBP, -word_slot, .XMM0)
					} else if is_int_scalar_kind(kind) {
						emit_load_int_from_mem(e, kind, base, disp)
						mov_m64_r64(e, .RBP, -word_slot, .RAX)
					} else if kind == .Bit_Set {
						// Stack slots hold the BE memory image: swap back to
						// host order (as in emit_param_moves_linear).
						es := bitset_be_elem_size(tt, type_id)
						load_disp := disp
						if es >= 16 && words == 2 {
							load_disp = disp + i32(8 * (1 - 2 * w))
						}
						mov_r64_m64(e, .RAX, base, load_disp)
						if es > 1 && words == 2 && es >= 16 {
							bswap_r64(e, .RAX)
						} else if es > 1 && words == 2 {
							enc_swap_chunks(e, .RAX, 8, es)
						} else if es > 1 {
							sz := types.size_of(tt, type_id)
							if sz < 8 {
								mov_r64_imm64(e, .RCX, (u64(1) << uint(8 * sz)) - 1)
								and_r64_r64(e, .RAX, .RCX)
							}
							enc_bitset_word_swap(e, tt, type_id)
						}
						mov_m64_r64(e, .RBP, -word_slot, .RAX)
					} else {
						mov_r64_m64(e, .RAX, base, disp)
						mov_m64_r64(e, .RBP, -word_slot, .RAX)
					}
				}
			} else if loc.float_reg {
				if kind == .F32 {
					movss_m32_xmm(e, .RBP, -slot, Xmm(u8(loc.reg_start)))
				} else if kind == .F16 {
					// The ABI carries a half in XMM, the SSA value is a
					// normalized integer word.
					movd_r32_xmm(e, .RAX, Xmm(u8(loc.reg_start)))
					emit_normalize_rax(e, kind)
					mov_m64_r64(e, .RBP, -slot, .RAX)
				} else {
					movsd_m64_xmm(e, .RBP, -slot, Xmm(u8(loc.reg_start)))
				}
			} else {
				for w in 0 ..< words {
					if loc.word_reg[w] < 0 {
						continue
					}
					word_slot := slot - i32(8 * w)
					if loc.word_is_float[w] {
						movsd_m64_xmm(e, .RBP, -word_slot, Xmm(u8(loc.word_reg[w])))
						continue
					}
					reg := ARG_REGS[loc.word_reg[w]]
					if is_int_scalar_kind(kind) {
						mov_r64_r64(e, .RAX, reg)
						emit_normalize_rax(e, kind)
						mov_m64_r64(e, .RBP, -word_slot, .RAX)
					} else {
						mov_m64_r64(e, .RBP, -word_slot, reg)
					}
				}
			}
		}
		if has_multi {
			slot := alloc.slots[int(mir.hidden_out)]
			mov_m64_r64(e, .RBP, -slot, ARG_REGS[0])
		}
		if mir.context_param != INVALID_VREG {
			slot := alloc.slots[int(mir.context_param)]
			mov_m64_r64(e, .RBP, -slot, ARG_REGS[layout.context_reg])
		}
	} else {
		emit_param_moves_linear(m, &mir, &alloc, layout, pd, tt)
	}

	if env := os.get_env("ODINC_DEBUG_SSA_DUMP", context.temp_allocator); env != "" && ssa_dump_proc(pd.name) {
		m_function_dump(&mir, fmt.aprintf("post-alloc %s", pd.name, allocator = context.temp_allocator))
	}

	encode_mir(m, &mir, &alloc)
	m.ssa.folds += alloc.folds
	m.ssa.emitted += 1
	return true
}

// loc_operand converts an allocated location to a MIR operand. `word` selects
// one machine word of a 2-word value (second register or the upper half of the
// 16-byte slot).
@(private)
loc_operand :: proc(l: M_Loc, word: int = 0) -> M_Operand {
	switch l.kind {
	case .GP:
		return m_gp(Reg(word == 0 ? l.reg : l.reg2))
	case .XMM:
		return m_xmm(Xmm(word == 0 ? l.reg : l.reg2))
	case .Slot:
		return m_frame(int(l.slot) - 8 * word)
	case .None:
	}
	return M_Operand{}
}

// ra_needs_normalize: narrow integer kinds must be sign/zero-extended to the
// canonical 64-bit register form when they enter a location.
@(private)
ra_needs_normalize :: proc(kind: types.Kind) -> bool {
	#partial switch kind {
	case .Bool, .U8, .I8, .U16, .I16, .U32, .I32, .F16:
		return true
	}
	return false
}

// emit_f16_xmm_move moves a half between an XMM register and an integer
// location (or another XMM register). The SSA value of f16 is a normalized
// 16-bit word; the ABI carries it in the low half of an XMM register.
@(private)
emit_f16_xmm_move :: proc(m: ^Module_Builder, dst, src: M_Operand) {
	e := &m.e
	if dst.kind == .XMM {
		x := Xmm(u8(dst.id))
		#partial switch src.kind {
		case .XMM:
			if x != Xmm(u8(src.id)) {
				movss_xmm_xmm(e, x, Xmm(u8(src.id)))
			}
		case .GP:
			movd_xmm_r32(e, x, Reg(u8(src.id)))
		case .Imm:
			// Preserve rax: a neighbouring parameter move may still read it.
			push_r64(e, .RAX)
			mov_imm_gp(e, .RAX, u64(src.imm))
			movd_xmm_r32(e, x, .RAX)
			pop_r64(e, .RAX)
		case .VReg:
			panic("ssa: virtual register in an f16 parameter move")
		case .Stack:
			movss_xmm_m32(e, x, .RSP, src.disp)
		case:
			movss_xmm_m32(e, x, .RBP, -src.disp)
		}
		return
	}
	x := Xmm(u8(src.id))
	if dst.kind == .GP {
		reg := Reg(u8(dst.id))
		movd_r32_xmm(e, reg, x)
		emit_normalize_reg(e, .F16, reg)
		return
	}
	// Frame or stack destination: stage through rax, preserving it (the
	// surrounding parameter moves may still read it). The push shifts rsp.
	push_r64(e, .RAX)
	movd_r32_xmm(e, .RAX, x)
	emit_normalize_rax(e, .F16)
	if dst.kind == .Stack {
		mov_m64_r64(e, .RSP, dst.disp + 8, .RAX)
	} else {
		mov_m64_r64(e, .RBP, -dst.disp, .RAX)
	}
	pop_r64(e, .RAX)
}

// emit_mach_move emits one machine-level move between allocated locations.
// The source may be a Frame temporary: cycle breaking in the prologue swaps a
// register through the allocator's scratch frame slot, which the encoder's
// concrete Mov instructions also handle (the same locations appear in the
// emitted MIR after the prologue's parallel copy is resolved).
@(private)
emit_mach_move :: proc(m: ^Module_Builder, dst, src: M_Operand, type_id: types.ID) {
	e := &m.e
	kind := types.kind_of(&m.program.types, type_id)
	if kind == .F16 && (src.kind == .XMM || dst.kind == .XMM) {
		emit_f16_xmm_move(m, dst, src)
		return
	}
	if ir.value_class(&m.program.types, type_id) == .Vec128 {
		// One whole XMM register: every move is a 16-byte movups.
		#partial switch dst.kind {
		case .XMM:
			#partial switch src.kind {
			case .XMM:
				if dst.id != src.id {
					movups_xmm_xmm(e, Xmm(u8(dst.id)), Xmm(u8(src.id)))
				}
			case .Frame:
				movups_xmm_m128(e, Xmm(u8(dst.id)), .RBP, -src.disp)
			case:
				panic("ssa: invalid Vec128 parameter source")
			}
		case .Frame:
			#partial switch src.kind {
			case .XMM:
				movups_m128_xmm(e, .RBP, -dst.disp, Xmm(u8(src.id)))
			case .Frame:
				movups_xmm_m128(e, .XMM0, .RBP, -src.disp)
				movups_m128_xmm(e, .RBP, -dst.disp, .XMM0)
			case:
				panic("ssa: invalid Vec128 parameter source")
			}
		case:
			panic("ssa: invalid Vec128 parameter destination")
		}
		return
	}
	if kind == .F32 || kind == .F64 || src.kind == .XMM || dst.kind == .XMM {
		is_f32 := kind == .F32
		#partial switch dst.kind {
		case .XMM:
			dst_x := Xmm(u8(dst.id))
			#partial switch src.kind {
			case .XMM:
				src_x := Xmm(u8(src.id))
				if dst_x != src_x {
					if is_f32 {
						movss_xmm_xmm(e, dst_x, src_x)
					} else {
						movsd_xmm_xmm(e, dst_x, src_x)
					}
				}
			case .Frame:
				if is_f32 {
					movss_xmm_m32(e, dst_x, .RBP, -src.disp)
				} else {
					movsd_xmm_m64(e, dst_x, .RBP, -src.disp)
				}
			case:
				panic("ssa: invalid float parameter source")
			}
		case .Frame:
			#partial switch src.kind {
			case .XMM:
				src_x := Xmm(u8(src.id))
				if is_f32 {
					movss_m32_xmm(e, .RBP, -dst.disp, src_x)
				} else {
					movsd_m64_xmm(e, .RBP, -dst.disp, src_x)
				}
			case .Frame:
				if is_f32 {
					movss_xmm_m32(e, .XMM0, .RBP, -src.disp)
					movss_m32_xmm(e, .RBP, -dst.disp, .XMM0)
				} else {
					movsd_xmm_m64(e, .XMM0, .RBP, -src.disp)
					movsd_m64_xmm(e, .RBP, -dst.disp, .XMM0)
				}
			case:
				panic("ssa: invalid float parameter source")
			}
		case:
			panic("ssa: invalid float parameter destination")
		}
		return
	}
	#partial switch dst.kind {
	case .GP:
		dreg := Reg(u8(dst.id))
		#partial switch src.kind {
		case .GP:
			sreg := Reg(u8(src.id))
			if dreg != sreg {
				mov_r64_r64(e, dreg, sreg)
			}
		case .Frame:
			mov_r64_m64(e, dreg, .RBP, -src.disp)
		case:
			panic("ssa: invalid integer parameter source")
		}
		if ra_needs_normalize(kind) {
			emit_normalize_reg(e, kind, dreg)
		}
	case .Frame:
		#partial switch src.kind {
		case .GP:
			if ra_needs_normalize(kind) {
				mov_r64_r64(e, .RAX, Reg(u8(src.id)))
				emit_normalize_rax(e, kind)
				mov_m64_r64(e, .RBP, -dst.disp, .RAX)
			} else {
				mov_m64_r64(e, .RBP, -dst.disp, Reg(u8(src.id)))
			}
		case .Frame:
			mov_r64_m64(e, .RAX, .RBP, -src.disp)
			if ra_needs_normalize(kind) {
				emit_normalize_rax(e, kind)
			}
			mov_m64_r64(e, .RBP, -dst.disp, .RAX)
		case:
			panic("ssa: invalid integer parameter source")
		}
	case:
		panic("ssa: invalid integer parameter destination")
	}
}

// agg_param_frame_off returns the frame offset of an aggregate parameter's
// destination alloca, or 0 when there is none (the alloca was DCE'd because
// the body never reads the parameter, e.g. an empty pruned specialization).
@(private)
agg_param_frame_off :: proc(mir: ^M_Function, alloc: ^M_Alloc, i: int) -> i32 {
	if i < 0 || i >= len(mir.param_dsts) {
		return 0
	}
	dst := mir.param_dsts[i]
	if dst == INVALID_VREG || int(dst) >= len(alloc.alloca_off) {
		return 0
	}
	return alloc.alloca_off[int(dst)]
}

// incoming_stack_base returns the base register and displacement of a word
// `off` bytes into the caller's outgoing argument area (the incoming stack
// arguments). Normally they sit above rbp. With an over-aligned frame rbp is
// rounded down but rsp was reserved from the original rbp, so
// rsp + frame_size + frame_align is the original rbp and the arguments are
// addressed from rsp instead.
@(private)
incoming_stack_base :: proc(alloc: ^M_Alloc, off: i32) -> (base: Reg, disp: i32) {
	if alloc.frame_align > 16 {
		return .RSP, i32(alloc.frame_size + alloc.frame_align) + 16 + off
	}
	return .RBP, 16 + off
}

// emit_aggregate_param copies the ABI words of one aggregate parameter into
// the frame object of its local alloca (the object is padded to whole words).
@(private)
emit_aggregate_param :: proc(m: ^Module_Builder, alloc: ^M_Alloc, frame_off: i32, loc: Arg_Location) {
	e := &m.e
	for w in 0 ..< loc.words {
		dst := -frame_off + i32(8 * w)
		if loc.kind == .Stack {
			base, disp := incoming_stack_base(alloc, i32(loc.stack_offset) + i32(8 * w))
			mov_r64_m64(e, .RAX, base, disp)
			mov_m64_r64(e, .RBP, dst, .RAX)
		} else if loc.word_reg[w] < 0 {
			// Padding eightbyte: no register carries it.
			continue
		} else if loc.word_high[w] {
			// SSEUP: the upper half of the preceding word's XMM register.
			movhps_m64_xmm(e, .RBP, dst, Xmm(u8(loc.word_reg[w])))
		} else if loc.word_is_float[w] {
			movsd_m64_xmm(e, .RBP, dst, Xmm(u8(loc.word_reg[w])))
		} else {
			mov_m64_r64(e, .RBP, dst, ARG_REGS[loc.word_reg[w]])
		}
	}
}

// emit_param_moves_linear materializes entry parameters with the linear-scan
// allocation: register parameters are one parallel copy from the ABI
// registers to their assigned locations (registers or spill slots), then stack
// parameters are loaded (they never read ABI registers).
@(private)
emit_param_moves_linear :: proc(m: ^Module_Builder, mir: ^M_Function, alloc: ^M_Alloc, layout: Call_Layout, pd: ^checked.Procedure, tt: ^types.Table) {
	e := &m.e
	moves := make([dynamic]M_Move)
	defer delete(moves)
	Stack_Param :: struct {
		loc:     Arg_Location,
		dst:     M_Operand,
		kind:    types.Kind,
		type_id: types.ID,
		words:   int,
		word:    int,
		vec:     bool,
	}
	stack_params := make([dynamic]Stack_Param)
	defer delete(stack_params)

	for loc, i in layout.locations {
		if i >= len(mir.params) {
			break
		}
		v := mir.params[i]
		type_id := pd.locals[i].type
		if ir.value_class(tt, type_id) == .Mem {
			if off := agg_param_frame_off(mir, alloc, i); off != 0 {
				emit_aggregate_param(m, alloc, off, loc)
			}
			continue
		}
		vl := alloc.locs[int(v)]
		kind := types.kind_of(tt, type_id)
		if ir.value_class(tt, type_id) == .Vec128 {
			// One whole XMM word: a single 16-byte move, not per-word moves.
			if loc.kind == .Stack {
				append(&stack_params, Stack_Param{loc = loc, dst = loc_operand(vl), kind = kind, word = 0, vec = true})
			} else {
				append(&moves, M_Move{dst = loc_operand(vl), src = m_xmm(Xmm(u8(loc.word_reg[0]))), type_id = type_id})
			}
			continue
		}
		words := 1
		if ra_vreg_words(mir, int(v)) == 2 {
			words = 2
		}
		if loc.kind == .Stack {
			for w in 0 ..< words {
				append(&stack_params, Stack_Param{loc = loc, dst = loc_operand(vl, w), kind = kind, type_id = type_id, words = words, word = w})
			}
		} else if loc.float_reg {
			append(&moves, M_Move{dst = loc_operand(vl), src = m_xmm(Xmm(u8(loc.reg_start))), type_id = type_id})
		} else {
			for w in 0 ..< words {
				if loc.word_reg[w] < 0 {
					continue
				}
				// The GP index is only evaluated for integer words: a float
				// word's register number is an XMM index, which runs past
				// the end of ARG_REGS (any complex/float aggregate in the
				// 7th or 8th XMM slot crashed here).
				src: M_Operand
				if loc.word_is_float[w] {
					src = m_xmm(Xmm(u8(loc.word_reg[w])))
				} else {
					src = m_gp(ARG_REGS[loc.word_reg[w]])
				}
				append(&moves, M_Move{dst = loc_operand(vl, w), src = src, type_id = type_id})
			}
		}
	}
	// The hidden multi-return buffer pointer is an entry parameter too: it
	// arrives in the first argument register and must move in the same
	// parallel group as the declared parameters (their sources may sit in its
	// destination register and vice versa).
	if mir.hidden_out != INVALID_VREG {
		append(&moves, M_Move{dst = loc_operand(alloc.locs[int(mir.hidden_out)]), src = m_gp(ARG_REGS[0]), type_id = types.RAWPTR})
	}
	if mir.context_param != INVALID_VREG {
		// A dead context parameter (all uses optimized away) has no location.
		if loc := alloc.locs[int(mir.context_param)]; loc.kind != .None {
			append(&moves, M_Move{dst = loc_operand(loc), src = m_gp(ARG_REGS[layout.context_reg]), type_id = types.RAWPTR})
		}
	}
	resolved := resolve_moves(moves[:], m_frame(int(alloc.scratch_off)))
	for mv in resolved {
		emit_mach_move(m, mv.dst, mv.src, mv.type_id)
	}
	delete(resolved)

	for sp in stack_params {
		base, disp := incoming_stack_base(alloc, i32(sp.loc.stack_offset) + i32(8 * sp.word))
		if sp.vec {
			movups_xmm_m128(e, .XMM0, base, disp)
			if sp.dst.kind == .XMM {
				movups_xmm_xmm(e, Xmm(u8(sp.dst.id)), .XMM0)
			} else {
				movups_m128_xmm(e, .RBP, -sp.dst.disp, .XMM0)
			}
			continue
		}
		if sp.kind == .Complex64 {
			// A stack-passed packed complex word rides an XMM register
			// like a float (complex32 at 4 bytes, complex64 at 8): load
			// it through XMM0 at its own width instead of the generic
			// GP path, which stored through a bogus displacement for
			// XMM destinations.
			if sp.loc.size <= 4 {
				movss_xmm_m32(e, .XMM0, base, disp)
				if sp.dst.kind == .XMM {
					movss_xmm_xmm(e, Xmm(u8(sp.dst.id)), .XMM0)
				} else {
					movss_m32_xmm(e, .RBP, -sp.dst.disp, .XMM0)
				}
			} else {
				movsd_xmm_m64(e, .XMM0, base, disp)
				if sp.dst.kind == .XMM {
					movsd_xmm_xmm(e, Xmm(u8(sp.dst.id)), .XMM0)
				} else {
					movsd_m64_xmm(e, .RBP, -sp.dst.disp, .XMM0)
				}
			}
		} else if sp.kind == .F32 {
			movss_xmm_m32(e, .XMM0, base, disp)
			if sp.dst.kind == .XMM {
				movss_xmm_xmm(e, Xmm(u8(sp.dst.id)), .XMM0)
			} else {
				movss_m32_xmm(e, .RBP, -sp.dst.disp, .XMM0)
			}
		} else if sp.kind == .F64 {
			movsd_xmm_m64(e, .XMM0, base, disp)
			if sp.dst.kind == .XMM {
				movsd_xmm_xmm(e, Xmm(u8(sp.dst.id)), .XMM0)
			} else {
				movsd_m64_xmm(e, .RBP, -sp.dst.disp, .XMM0)
			}
		} else if is_int_scalar_kind(sp.kind) {
			emit_load_int_from_mem(e, sp.kind, base, disp)
			if sp.dst.kind == .GP {
				mov_r64_r64(e, Reg(u8(sp.dst.id)), .RAX)
			} else {
				mov_m64_r64(e, .RBP, -sp.dst.disp, .RAX)
			}
		} else if sp.kind == .Bit_Set {
			// Stack slots hold the memory image: swap BE sets back to the
			// host logical value (the caller's typed store swapped to BE;
			// register parameters arrive host-order and skip this).
			es := bitset_be_elem_size(tt, sp.type_id)
			load_disp := disp
			if es >= 16 && sp.words == 2 {
				// Whole-value BE pair: this word holds the other word's
				// bytes, byte-swapped.
				load_disp = disp + i32(8 * (1 - 2 * sp.word))
			}
			mov_r64_m64(e, .RAX, base, load_disp)
			if es > 1 && sp.words == 2 && es >= 16 {
				bswap_r64(e, .RAX)
			} else if es > 1 && sp.words == 2 {
				enc_swap_chunks(e, .RAX, 8, es)
			} else if es > 1 {
				sz := types.size_of(tt, sp.type_id)
				if sz < 8 {
					mov_r64_imm64(e, .RCX, (u64(1) << uint(8 * sz)) - 1)
					and_r64_r64(e, .RAX, .RCX)
				}
				enc_bitset_word_swap(e, tt, sp.type_id)
			}
			if sp.dst.kind == .GP {
				mov_r64_r64(e, Reg(u8(sp.dst.id)), .RAX)
			} else {
				mov_m64_r64(e, .RBP, -sp.dst.disp, .RAX)
			}
		} else {
			mov_r64_m64(e, .RAX, base, disp)
			if sp.dst.kind == .GP {
				mov_r64_r64(e, Reg(u8(sp.dst.id)), .RAX)
			} else {
				mov_m64_r64(e, .RBP, -sp.dst.disp, .RAX)
			}
		}
	}
}
