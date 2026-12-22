package x64

import "core:fmt"
import "core:math/bits"
import "core:strings"
import checked "../../checked"
import types "../../types"
import elf "../../object/elf"
import ir "../../ir"
import "core:os"
import "core:time"

// Direct x86-64 code generation for checked procedures. There is no MIR or SSA:
// checked nodes emit instructions immediately. Expression temporaries and call
// arguments use the machine stack, with depth tracked for SysV stack alignment.
// The output is a code/rodata/data image plus symbols and relocations for the ELF writer.

ARG_REGS := [6]Reg{.RDI, .RSI, .RDX, .RCX, .R8, .R9}

// Runtime procedures the bounds-check failure paths call directly from
// emitted code; no checked statement references them, so they are seeded as
// reachable roots in compute_reachable_procs.
BOUNDS_ERROR_ROOT_NAMES := [12]string{
	"bounds_check_error_with_context",
	"bounds_check_error_contextless",
	"slice_expr_error_hi_with_context",
	"slice_expr_error_hi_contextless",
	"slice_expr_error_lo_hi_with_context",
	"slice_expr_error_lo_hi_contextless",
	"multi_pointer_slice_expr_error_with_context",
	"multi_pointer_slice_expr_error_contextless",
	"assert",
	"assert_contextless",
	"panic",
	"panic_contextless",
}
FRAME_SLOT_SIZE :: 8
FRAME_ALIGNMENT :: 16
// Temp arena (M8.201): slots live in the ARENA_BYTES window right above the
// pre-body frame and are addressed through R15 (see encoder.odin ARENA_BIAS),
// so their displacements are disp8. The window is released per statement.

// Relative_Call is one call whose target is an offset inside another
// procedure (a nested body or a local entry point).
Relative_Call :: struct {
	disp_offset: int,
	owner:       int,
	intra:       int,
}

// Arena_Alloc is one temp-arena slot: its granule range as absolute frame
// offsets (start, end].
ARENA_MAX_ALLOCS :: 64
Arena_Alloc :: struct {
	start: int,
	end:   int,
}

@(private)
Emit_Span :: struct {
	lo: int,
	hi: int,
}

Emitted_Module :: struct {
	// Set when emission was aborted on purpose (a pruned package's
	// procedure could not be replayed): the caller must fall back, never use
	// the module.
	failed:        bool,
	text:          []u8,
	rodata:        []u8,
	data:          []u8,
	entry_offset:  int,
	symbols:       []elf.Symbol,
	relocations:   []elf.Relocation,
	// Thread-local storage image (offset into .data) and its alignment, for
	// the PT_TLS segment of dynamically linked executables.
	tls_template_off:  int,
	tls_template_size: int,
	tls_align:         int,
	// SSA backend statistics: procedures it emitted, procedures that fell
	// back to the direct emitter, and virtual-register allocation totals
	// (vregs, spilled vregs, vregs in registers). Zero when the direct backend
	// was used.
	ssa_procs:     int,
	ssa_fallbacks: int,
	ssa_vregs:     int,
	ssa_spilled:   int,
	ssa_in_regs:   int,
	ssa_folds:     int,
	ssa_coalesced: int,
	ssa_splits:    int,
	ssa_remat:     int,
	ssa_pair_regs: int,
	ssa_peeps:     int,
	// IR pass totals (M8.4): allocas promoted by mem2reg, constants folded,
	// copies/phis unified, instructions removed by DCE, blocks removed.
	ssa_promoted:   int,
	ssa_folded:     int,
	ssa_unified:    int,
	ssa_cse:        int,
	ssa_forwarded:  int,
	ssa_eliminated: int,
	ssa_blocks:     int,
}

@(private)
Call_Fixup :: struct {
	disp_offset: int,
	callee: int,
}

Hasher_Fixup :: struct {
	disp_offset: int,
	tid: types.ID,
}

// A call site where inline deep equality recursed into a type already on
// its expansion stack (a cyclic type graph): the displacement is recorded
// by type and converted in finish_module into a helper_call_fixup once the
// per-type equality helper is materialized there.
Deep_Eq_Pending :: struct {
	disp_offset: int,
	tid: types.ID,
}

// A call to a shared memcmp helper (M8.127): the helper for `key` (a
// memcmp_key) is emitted in finish_module and the displacement patched
// there, like a hasher call.
Memcmp_Fixup :: struct {
	disp_offset: int,
	key:         int,
}

@(private)
Bounds_Fixup :: struct {
	disp_offset: int,
}

@(private)
Label :: struct {
	bound:  bool,
	offset: int,
	// Procedure-scoped value cache across branches (M8.213): the merge of the
	// block-scoped cache over every jump that reached this label before it was
	// bound. An entry survives only when every incoming path agrees on it
	// (slot, register and width), the phi-free conservative merge: any doubt
	// drops the entry and the code falls back to the frame slot.
	cache:      [PEEP_CACHE_N]Peep_Entry,
	cache_used: int,
	cache_seen: bool,
	// The state installed at the bind: a later backward jump must arrive with
	// the same state, or the code after the label (emitted for this state) is
	// invalid on the loop path.
	installed:      [PEEP_CACHE_N]Peep_Entry,
	installed_used: int,
}

// Jump_Kind is the branch encoding a jump fixup was emitted with. Both are
// emitted in their rel32 form and may be relaxed to rel8 once the procedure
// body is complete (see relax_and_patch_jumps).
@(private)
Jump_Kind :: enum u8 {
	Jmp,
	Jcc,
}

@(private)
Jump_Fixup :: struct {
	disp_offset: int,
	label:       int,
	kind:        Jump_Kind,
	cond:        Condition,
}

// An asm template branch or RIP-relative reference, deferred until the
// procedure's jump relaxation is final: the template resolves its own labels
// to offsets, but the bytes between may still move.
@(private)
Asm_Resolved_Fixup :: struct {
	disp_offset: int,
	target:      int,
	addend:      i32,
}

@(private)
Loop_Target :: struct {
	break_label: int,
	continue_label: int,
	defer_mark: int,
	is_switch: bool,
	// True for loops and switches: the constructs an unlabeled `break`
	// leaves. A labeled if/block is only reachable with `break label`.
	unlabeled_break: bool,
	label: string,
}

@(private)
Data_Reloc_Fixup :: struct {
	reloc_index: int,
	tid: types.ID,
}

// A RIP-relative reference to a static aggregate-literal slot in .data. The
// relocation's addend is the slot offset inside the module's data image; the
// emit cache stores these fixups so a replayed procedure can rebase them when
// its data span moves.
@(private)
Static_Temp_Fixup :: struct {
	reloc_index: int,
	slot_off:    int,
}

// A procedure address stored in a @(rodata) global's static initializer. The
// procedure's text offset is only known once every procedure is placed, so
// the relocation's addend is patched in finish_module.
@(private)
Rodata_Proc_Fixup :: struct {
	reloc_index: int,
	callee:      int,
}

@(private)
Direct_Call_Result :: struct {
	buf_off: int,
	uses_sret: bool,
	uses_multi: bool,
}

@(private)
Module_Builder :: struct {
	e:       Emitter,
	program: ^checked.Program,
	backend: Backend,
	// Set when a patched reference targets an unplaced procedure: the
	// emitted module is invalid and must not be used.
	unplaced_ref: bool,
	// Set when an asm operand could not be encoded (the reason was already
	// reported to stderr): the emitted module is invalid.
	asm_error: bool,
	// Calls into the middle of another procedure's text, from replayed
	// records: the target is offsets[owner] + intra.
	relative_calls: [dynamic]Relative_Call,
	ssa_regalloc: Regalloc_Mode,
	ssa_passes:   ir.Pass_Mode,
	ssa:     SSA_State,
	call_fixups: [dynamic]Call_Fixup,
	proc_value_fixups: [dynamic]Call_Fixup,
	helper_call_fixups: [dynamic]Call_Fixup,
	hasher_value_fixups: [dynamic]Hasher_Fixup,
	deep_eq_pending: [dynamic]Deep_Eq_Pending,
	memcmp_fixups:      [dynamic]Memcmp_Fixup,
	memcmp_offsets:     map[int]int,
	bounds_fixups: [dynamic]Bounds_Fixup,
	relocations: [dynamic]elf.Relocation,
	ti_fixups: [dynamic]Ti_Fixup,
	ti_table_relocs: [dynamic]int,
	ti_table_off: int,
	ti_offsets: map[types.ID]int,
	// Base (non-named) blobs emitted for named aggregates by the force_base
	// path: memoized so a recursive type graph terminates (see ti_alloc).
	ti_base_offsets: map[types.ID]int,
	needed_ti_table: map[types.ID]bool,
	map_info_fixups: [dynamic]Data_Reloc_Fixup,
	map_cell_fixups: [dynamic]Data_Reloc_Fixup,
	// RIP-relative references into static aggregate-literal slots (see
	// emit_array_literal's global-init path): the relocation addend is the
	// slot's .data offset, remapped on emit-cache replay.
	static_temp_fixups: [dynamic]Static_Temp_Fixup,
	map_info_offsets: map[types.ID]int,
	map_cell_offsets: map[types.ID]int,
	hasher_offsets: map[types.ID]int,
	equal_offsets: map[types.ID]int,
	proc_by_base: map[string]int,
	suffix_memo: map[string]types.ID,
	hash_bytes_off: int,
	eq_bytes_off: int,
	hash_cstr_off: int,
	eq_cstr_off: int,
	// UTF-16 variants (string16/cstring16): units are 2 bytes and a
	// terminating unit is a zero u16.
	hash_cstr16_off: int,
	eq_cstr16_off: int,
	reachable: []bool,
	reachable_globals: []bool,
	rodata: [dynamic]u8,
	// Interned NUL-terminated string blobs in rodata, so equal literals share
	// one address (the reference merges identical constants too). The value
	// records the offset and the procedure whose emission first interned it
	// (see Rodata_String): an emission replay rebuilds this table procedure by
	// procedure so a re-emitted procedure interns exactly like the full
	// emission did at its position.
	rodata_strings: map[string]Rodata_String,
	// Procedure whose body is being emitted (index into program.procs), set by
	// emit_one_proc; -1 for the entry stub and helper code outside procedures.
	cur_proc: int,
	data: [dynamic]u8,
	// Procedure addresses in @(rodata) static initializers, resolved once the
	// procedure offsets are final (see Rodata_Proc_Fixup).
	rodata_proc_fixups: [dynamic]Rodata_Proc_Fixup,
	global_offsets: []int,
	tls_offsets: []int,
	tls_template_off: int,
	tls_template_size: int,
	tls_block_size: int,
	tls_align: int,
	tls_registry_off: int,
	tls_lock_off: int,
	tls_addr_off: int,
	// Count of thread-local address computations emitted so far; used to mark
	// procedures whose bytes embed the TLS layout.
	tls_refs: int,
	// TLS globals addressed by the procedure being emitted (indices into
	// program.globals). Reset per procedure by the capture loop.
	tls_used: [dynamic]int,
	// When true the output has no ELF loader, so thread-local globals go
	// through the mmap-based registry helper. Dynamic executables get a
	// PT_TLS segment instead and access TLS directly off the thread pointer.
	freestanding: bool,
	// When true the output is a shared library (-build-mode:dll): the entry
	// code is the library initializer (no main call), the "main" symbol is
	// not published, and thread-local globals use the registry helper like
	// freestanding output (a shared object cannot know its TLS offset at
	// link time; see docs/shared_library_output.md).
	shared: bool,
	ti_data_start: int,
	ti_region: Proc_Emit_Range,
	// Interned type-info name blobs (field, package, enum member and parameter
	// names) by their offset in the data image: the same name repeats across
	// hundreds of types, and a name is just a {ptr, len} header pointing here.
	ti_names: map[string]int,
	// ODINC_DEBUG_EMIT_SIZES bookkeeping: when the variable is set, emission
	// records where the output bytes go and finish_module prints the
	// attribution (text by procedure and category, rodata/data by category).
	dbg_sizes:         bool,
	dbg_proc_sizes:    [dynamic]Dbg_Proc_Size,
	dbg_entry_bytes:   int,
	dbg_bounds_code:   int,
	dbg_ti_code:       int,
	dbg_rodata_strs:   int,
	dbg_globals_data:  int,
	dbg_globals_rodat: int,
	dbg_tls_data:      int,
	dbg_type_count:    int,
	dbg_needed_count:  int,
	dbg_ti_table:      int,
	dbg_ti_fixups:     int,
	// ODINC_DEBUG_JUMP: branch relaxation totals.
	dbg_jumps:      bool,
	dbg_jmp_count:  int,
	dbg_jmp_short:  int,
	dbg_jcc_count:  int,
	dbg_jcc_short:  int,
	dbg_jump_saved: int,
	dbg_fold_procs:    int,
	dbg_fold_bytes:    int,
	// End of the last procedure body in the text image (set after the
	// procedure loop; helper code emitted later lives past it). Identical
	// code folding uses it to delimit the last procedure's span.
	proc_text_end: int,
}

// One procedure's emitted text size, for ODINC_DEBUG_EMIT_SIZES.
@(private)
Dbg_Proc_Size :: struct {
	name:  string,
	bytes: int,
	start: int,
	index: int,
}

// One call argument deferred to its argument register: a simple leaf whose
// load can be emitted directly after the staged arguments are popped.
@(private)
Simple_Arg :: struct {
	expr: ^checked.Expr,
	reg:  Reg,
}

@(private)
Proc_Builder :: struct {
	m: ^Module_Builder,
	procedure: ^checked.Procedure,
	labels: [dynamic]Label,
	jump_fixups: [dynamic]Jump_Fixup,
	// asm template fixups resolved to offsets but not yet patched: relaxation
	// may still move the bytes around them (see Asm_Resolved_Fixup).
	asm_fixups: [dynamic]Asm_Resolved_Fixup,
	loops: [dynamic]Loop_Target,
	defers: [dynamic]^checked.Stmt,
	// defer_ctx_offs[i] is the frame temp holding the context captured when
	// defers[i] was registered (0 = nothing captured); Odin defers run with
	// the context as of the defer statement, so execute_defer restores it.
	defer_ctx_offs: [dynamic]int,
	// `#branch_location`: position of the branch statement whose defers are
	// currently being emitted. Set around execute_defer by the defer emission
	// helpers and read by the branch-location expression.
	branch_pos:       int,
	branch_pos_valid: bool,
	// Inside the right-hand side of a multi-assignment: like the reference,
	// each value is copied before it is assigned, so an `any` conversion
	// boxes the copy instead of aliasing the source lvalue.
	in_multi_assign: bool,
	stack_depth: int,
	// Nesting depth of binary operands staged in RBX (see the generic binary
	// path of emit_expr). RBX is callee-saved: emit_procedure saves the
	// caller's value in a frame slot and restores it in the epilogue, so a
	// staged left operand survives the right operand's evaluation without
	// push/pop - as long as nothing entered during it stages in RBX itself,
	// which expr_can_clobber_stage conservatively rules out, and only in a
	// direct-backend module (SSA code keeps its own values there). Nested
	// stages fall back to the machine stack.
	stage_depth: int,
	// Frame slot holding the caller's RBX (0 = none, see emit_procedure):
	// the staging path uses RBX as scratch, and it is callee-saved, so every
	// procedure that may stage must restore it before returning.
	rbx_save_offset: int,
	// Set after an unconditional control transfer (jmp, ret) until the next
	// label bind: the bytes in between are unreachable, so their cache state
	// must not be merged into the label as if it were a real predecessor. The
	// zero value means reachable, so builders that do not track flow (helpers)
	// merge conservatively by default.
	flow_unreachable: bool,
	return_type: types.ID,
	// Positive byte offsets below rbp for locals and lazily allocated aggregate temps.
	local_offsets: []int,
	frame_used: int,
	// Recyclable temp arena (M8.201): temps allocated while a statement is
	// being emitted come from a small window right above the pre-body frame,
	// addressed through R15 so their displacements stay disp8; the window is
	// released at the end of each statement. `arena_top` is the pre-body
	// frame size (arena base), `arena_granules` the slots in use, `arena_depth`
	// counts active emit_stmt scopes (0 = allocations are permanent), and
	// `arena_enabled` gates the scheme (off for asm/naked procedures and
	// realigned frames).
	arena_top: int,
	arena_depth: int,
	arena_enabled: bool,
	// One bit per 8-byte granule of the arena window: a granule is set while an
	// allocation of the current statement uses it, or forever once an
	// allocation's address escaped (pinned).
	arena_granules: u32,
	// Allocations of the current statement, freed at its end unless pinned.
	arena_allocs: [ARENA_MAX_ALLOCS]Arena_Alloc,
	arena_nallocs: int,
	// ODINC_DEBUG_FRAME statistics: arena high-water mark and temp bytes that
	// spilled to the permanent region while a statement was active.
	arena_peak: int,
	arena_perm_bytes: int,
	frame_imm_offset: int,
	aligned_frame: bool,
	// Outgoing-argument area, reserved once in the frame instead of being
	// sub/add-ed around every call (the frame reservation is patched after
	// the body, so `out_max` is only final at the end). `out_filling` marks
	// the span between placing a call's stack arguments and the call itself:
	// a call nested there must keep its own area below the reserved one.
	// `rsp_shifted` records that RSP no longer equals the reservation base
	// (an inline #alloca moved it, or a failure stub reset it to RBP).
	out_area: bool,
	out_max: int,
	out_filling: bool,
	rsp_shifted: bool,
	sret_offset: int,
	// The prologue decided this procedure returns through the hidden result
	// pointer (large aggregate, or a MEMORY-class one with unaligned fields).
	uses_sret: bool,
	is_multi_return: bool,
	no_bounds_check: bool,
	out_ptr_offset: int,
	return_offsets: []int,
	// Destination hint for vector results (docs/xmm_registers.md): when a
	// vector expression is the whole RHS of an assignment to a local, the
	// helper may write its result straight there instead of a temporary that
	// is then copied. simd_dst_hint is a positive frame offset (0 = none),
	// simd_dst_size the destination's byte size, simd_dst_used records that
	// the hint was consumed.
	simd_dst_hint: int,
	simd_dst_size: int,
	simd_dst_used: bool,
	// Cached multi-return call result buffers keyed by the call expression, so
	// several Multi_Result extracts in one expression evaluate the call once.
	multi_results: map[^checked.Expr]int,
	// Reused argument slots for runtime bounds-error calls (see
	// ensure_bounds_temps). Zero means not allocated yet.
	bounds_temps: [6]int,
	// Shared out-of-line failure stubs for bounds checks (-1 = none yet):
	// each check jumps there instead of carrying its own copy of the
	// argument setup. Index 0 = index check, 1 = slice lo:hi check.
	bounds_stubs: [2]int,
	// Types on the current inline deep-equality expansion path (see
	// emit_deep_eq_depth): a repeat is a cyclic type graph and cuts over
	// to the per-type equality helper. Bounded: exceeding the array also
	// cuts over, which is always semantics-preserving.
	eq_stack: [64]types.ID,
	eq_depth: int,
	// Branch-context flags (M8.187): a statement that branches on a boolean
	// sets want_branch_flags before evaluating the condition; the generic
	// comparison tail then leaves the flags live and records the condition
	// in pending_cc instead of materializing a 0/1 value, so the consumer
	// can emit cmp + jcc directly. Both are consumed by the first emit_expr
	// entered, so they can never leak into a nested expression.
	want_branch_flags: bool,
	pending_cc:        Condition,
	pending_cc_valid:  bool,
}

@(private)
align_frame :: proc(n: int) -> int {
	return ((n + FRAME_ALIGNMENT - 1) / FRAME_ALIGNMENT) * FRAME_ALIGNMENT
}

@(private)
align_up_int :: proc(n, alignment: int) -> int {
	return ((n + alignment - 1) / alignment) * alignment
}

@(private)
local_disp_of :: proc(p: ^Proc_Builder, local: int) -> i32 {
	return -i32(p.local_offsets[local])
}

// simple_frame_local returns the frame displacement of a local stored in
// place: not a reference, static or by-pointer local (whose slot holds an
// address instead of the value). Leaf operands and header loads use it to
// address the slot directly instead of materializing its address first.
@(private)
simple_frame_local :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> (disp: i32, ok: bool) {
	if expr == nil || expr.kind != .Local {
		return 0, false
	}
	if expr.local < 0 || expr.local >= len(p.procedure.locals) {
		return 0, false
	}
	loc := p.procedure.locals[expr.local]
	if loc.is_ref || loc.is_static || loc.is_soa_for_ref || loc.by_ptr {
		return 0, false
	}
	return local_disp_of(p, expr.local), true
}

// local_field_disp sums the constant field offsets of a Field chain rooted at
// a plain frame local. Fails for anything with runtime offset semantics
// (unions, #soa columns) or a bit field.
@(private)
local_field_disp :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> (disp: i32, ok: bool) {
	total: i32
	cur := expr
	for cur != nil && cur.kind == .Field {
		if cur.bit_width != 0 || cur.is_soa_column || cur.left == nil {
			return 0, false
		}
		if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, cur.left.type)) != .Struct {
			return 0, false
		}
		total += i32(cur.field_offset)
		cur = cur.left
	}
	if cur == nil || cur.kind != .Local {
		return 0, false
	}
	base, ok2 := simple_frame_local(p, cur)
	if !ok2 {
		return 0, false
	}
	return base + total, true
}

// local_ptr_field_disp resolves a Field chain rooted at a scalar pointer local:
// the address of the field is [p + total], with p itself in the frame slot at
// `base`. Unlike local_field_disp the chain may pass through struct values -
// field offsets add up - but the root must be a pointer local.
@(private)
local_ptr_field_disp :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> (base: i32, off: i32, ok: bool) {
	tt := &p.m.program.types
	total: i32
	cur := expr
	for cur != nil && cur.kind == .Field {
		if cur.bit_width != 0 || cur.is_soa_column || cur.left == nil {
			return 0, 0, false
		}
		// A chain segment through another Field is offset arithmetic on its
		// value only when that value is a struct; a pointer field's value is
		// the pointee address, so the total-offset shortcut would be wrong.
		if cur.left.kind == .Field && types.kind_of(tt, strip_distinct_mat(tt, cur.left.type)) != .Struct {
			return 0, 0, false
		}
		total += i32(cur.field_offset)
		cur = cur.left
	}
	if cur == nil || cur.kind != .Local {
		return 0, 0, false
	}
	if types.kind_of(tt, strip_distinct_mat(tt, cur.type)) != .Pointer {
		return 0, 0, false
	}
	slot, ok2 := simple_frame_local(p, cur)
	if !ok2 {
		return 0, 0, false
	}
	return slot, total, true
}

// scalar_store_kind reports whether storing a value of `type_id` is a plain
// scalar store (one register, no aggregate copy, bit set, 128-bit pair, F16 or
// endian-swapped image).
@(private)
scalar_store_kind :: proc(p: ^Proc_Builder, type_id: types.ID) -> (kind: types.Kind, ok: bool) {
	tt := &p.m.program.types
	kind = types.kind_of(tt, type_id)
	if is_aggregate_type(p, type_id) || kind == .Bit_Set || kind == .I128 || kind == .U128 || kind == .F16 {
		return kind, false
	}
	if effective_endian(tt, type_id) == 2 {
		return kind, false
	}
	return kind, true
}

@(private)
scalar_store_ok :: proc(p: ^Proc_Builder, type_id: types.ID) -> bool {
	_, ok := scalar_store_kind(p, type_id)
	return ok
}

// field_store_direct reports whether a Field-chain store can address the field
// as [base + total_offset]: no bit fields, no SOA column or #soa pointer in the
// chain, and a root whose value is the base address (a local, or the deref of a
// pointer local).
@(private)
field_store_direct :: proc(p: ^Proc_Builder, lhs: ^checked.Expr) -> bool {
	tt := &p.m.program.types
	if lhs.kind != .Field {
		return false
	}
	cur := lhs
	for cur != nil && cur.kind == .Field {
		if cur.bit_width != 0 || cur.is_soa_column || cur.left == nil {
			return false
		}
		if types.kind_of(tt, strip_distinct_mat(tt, cur.type)) == .Soa ||
		   types.kind_of(tt, strip_distinct_mat(tt, cur.left.type)) == .Soa_Pointer {
			return false
		}
		// The total offset is only the field address when the chain nests in
		// struct values; through a pointer field the value is the pointee.
		if cur.left.kind == .Field && types.kind_of(tt, strip_distinct_mat(tt, cur.left.type)) != .Struct {
			return false
		}
		cur = cur.left
	}
	if cur == nil {
		return false
	}
	if cur.kind == .Deref && cur.left != nil && cur.left.kind == .Local {
		return types.kind_of(tt, strip_distinct_mat(tt, cur.left.type)) != .Soa_Pointer
	}
	return cur.kind == .Local
}

// store_lvalue_direct reports whether `lhs` is a scalar lvalue whose address
// computation ends with the address in RAX and no side band the generic store
// path handles (bit fields, SOA views, multi-assign targets).
@(private)
store_lvalue_direct :: proc(p: ^Proc_Builder, lhs: ^checked.Expr) -> bool {
	if p.in_multi_assign {
		return false
	}
	#partial switch lhs.kind {
	case .Field:
		return lhs.bit_width == 0 && !lhs.is_soa_column
	case .Index, .Deref:
		return true
	}
	return false
}

// field_compound_direct reports whether `p.f op= rhs` can address the field as
// [base + offset] with the base kept in RAX: a direct field chain of a scalar
// integer, and an RHS that is either a literal with a single ALU form or a
// leaf operand.
@(private)
field_compound_direct :: proc(p: ^Proc_Builder, stmt: ^checked.Stmt) -> bool {
	tt := &p.m.program.types
	kind := types.kind_of(tt, stmt.lhs.type)
	if !is_int_scalar_kind(kind) || kind == .F16 {
		return false
	}
	if !field_store_direct(p, stmt.lhs) || !scalar_store_ok(p, stmt.lhs.type) {
		return false
	}
	if stmt.expr.kind == .Int_Literal && stmt.expr.int_hi == 0 {
		if _, aok := alu_ext_for_assign(stmt.assign_op); aok {
			if int_scalar_size(kind) != 8 {
				return true
			}
			if _, fits := imm32_exact(stmt.expr.int_value); fits {
				return true
			}
		}
	}
	return simple_operand_supported(p, stmt.expr)
}

@(private)
align8 :: proc(n: int) -> int {
	return ((n + 7) / 8) * 8
}

// arena_alloc tries to place a temp of `size` bytes, aligned for `alignment`,
// in the recyclable arena: first fit over the granule bitmap, with the slot's
// end aligned exactly like the permanent allocators. Returns false when no run
// fits (the caller then allocates the temp permanently).
@(private)
arena_alloc :: proc(p: ^Proc_Builder, size, alignment: int) -> (int, bool) {
	al := alignment
	if al < 8 {
		al = 8
	}
	n := align_up_int(align_up_int(size, al), 8) / 8
	if n <= 0 || n > ARENA_BYTES / 8 || p.arena_nallocs >= ARENA_MAX_ALLOCS {
		return 0, false
	}
	for g in 0 ..= ARENA_BYTES / 8 - n {
		run := u32((u64(1) << uint(n)) - 1) << uint(g)
		if p.arena_granules & run != 0 {
			continue
		}
		end := p.arena_top + 8 * (g + n)
		if end % al != 0 {
			continue
		}
		p.arena_granules |= run
		p.arena_allocs[p.arena_nallocs] = Arena_Alloc{start = p.arena_top + 8 * g, end = end}
		p.arena_nallocs += 1
		if end - p.arena_top > p.arena_peak {
			p.arena_peak = end - p.arena_top
		}
		return end, true
	}
	return 0, false
}

// arena_release_stmt frees the allocations made since `alloc_mark`, except the
// ones whose address escaped: a pinned level inside a slot keeps that slot
// allocated for the rest of the procedure (a pointer to it may still be used).
@(private)
arena_release_stmt :: proc(p: ^Proc_Builder, alloc_mark: int) {
	for k in alloc_mark ..< p.arena_nallocs {
		a := p.arena_allocs[k]
		g0 := (a.start - p.arena_top) / 8
		g1 := (a.end - p.arena_top) / 8
		pinned := false
		// A slot's own pin levels are (start, end]: `end` is the slot's
		// address and field addresses are end-8, end-16, ...; `start` is the
		// address level of the neighbouring slot closer to rbp, so scanning
		// it would let a nested release consume that neighbour's pin and
		// recycle a slot that is still live.
		for lvl in a.start + 1 ..= a.end {
			l := lvl - p.arena_top
			if l < 0 || l > ARENA_BYTES {
				continue
			}
			idx := l / 64
			bit := u64(1) << uint(l % 64)
			if p.m.e.arena_pins[idx] & bit != 0 {
				p.m.e.arena_pins[idx] &~= bit
				pinned = true
			}
		}
		if !pinned {
			for g in g0 ..< g1 {
				p.arena_granules &~= u32(1) << uint(g)
			}
		}
	}
	p.arena_nallocs = alloc_mark
}

// arena_scope_mark returns a release mark for a nested region of a statement
// whose temps die at its end (one switch case-value comparison), or -1 when
// the arena is inactive. Without it, per-case temps accumulate in the window
// for the whole switch and every case-body temp spills permanently.
@(private)
arena_scope_mark :: proc(p: ^Proc_Builder) -> int {
	if p.arena_enabled && p.arena_depth > 0 {
		return p.arena_nallocs
	}
	return -1
}

@(private)
arena_scope_release :: proc(p: ^Proc_Builder, mark: int) {
	if mark >= 0 {
		arena_release_stmt(p, mark)
	}
}

// Allocate an aggregate temporary in the frame. The frame size is patched into
// the prologue after the procedure body has been emitted.
@(private)
alloc_temp :: proc(p: ^Proc_Builder, size: int) -> int {
	// Inside a statement, temps come from the recyclable arena (disp8
	// addressing through R15); when it is full they spill to the permanent
	// region above it.
	if p.arena_enabled && p.arena_depth > 0 {
		// Only a slot that can hold a 16-byte value needs 16-byte alignment
		// (an XMM move at its end); 8-byte slots are accessed at most 8 bytes
		// wide and pack at granule granularity.
		al := 8
		if align8(size) >= 16 {
			al = 16
		}
		if off, ok := arena_alloc(p, size, al); ok {
			return off
		}
		if os.get_env("ODINC_DEBUG_FRAME", context.temp_allocator) != "" {
			fmt.eprintfln("arena-overflow: %s size=%d top=%d frame=%d code=%d depth=%d nallocs=%d granules=%x pins=%x,%x,%x,%x", p.procedure.name, size, p.arena_top, p.frame_used, len(p.m.e.code), p.arena_depth, p.arena_nallocs, p.arena_granules, p.m.e.arena_pins[0], p.m.e.arena_pins[1], p.m.e.arena_pins[2], p.m.e.arena_pins[3])
		}
		p.arena_perm_bytes += align8(size)
	}
	// 16-byte slots by default: XMM-width values (vectors, aggregates holding
	// them) are the widest thing a temp holds without an explicit alignment,
	// and aligned SSE moves on a misaligned address fault.
	p.frame_used = align_up_int(p.frame_used, 16)
	p.frame_used = p.frame_used + align8(size)
	return p.frame_used
}

// alloc_temp_aligned is alloc_temp for a value whose type needs more than the
// 16-byte default (#simd[8]f32 has align 32, for example). The returned offset
// is the slot's end; the slot starts at a multiple of `alignment`.
@(private)
alloc_temp_aligned :: proc(p: ^Proc_Builder, size, alignment: int) -> int {
	if p.arena_enabled && p.arena_depth > 0 {
		if off, ok := arena_alloc(p, size, alignment); ok {
			return off
		}
		p.arena_perm_bytes += size
	}
	al := alignment
	if al < 8 {
		al = 8
	}
	p.frame_used = align_up_int(p.frame_used, al)
	p.frame_used = p.frame_used + align_up_int(size, al)
	return p.frame_used
}

// pin_temp keeps an arena slot from being recycled: the value is still
// reachable after its statement (a defer's captured context or arguments, a
// cached multi-return buffer, a bounds-check temp).
@(private)
pin_temp :: proc(p: ^Proc_Builder, off: int) {
	if !p.arena_enabled || off <= p.arena_top {
		return
	}
	lvl := i32(off - p.arena_top)
	if lvl > ARENA_BYTES {
		return // permanent slot: never recycled anyway
	}
	p.m.e.arena_pins[int(lvl) / 64] |= u64(1) << uint(int(lvl) % 64)
}

// alloc_temp_type allocates a temp holding a value of type `id`, aligned for
// that type (over-aligned vectors must not be handed to aligned SSE moves).
@(private)
alloc_temp_type :: proc(p: ^Proc_Builder, id: types.ID) -> int {
	return alloc_temp_aligned(p, types.size_of(&p.m.program.types, id), types.align_of(&p.m.program.types, id))
}

// returns_max_align is the strictest alignment among a procedure's results,
// for the buffer that stages them.
@(private)
returns_max_align :: proc(tt: ^types.Table, returns: []checked.Return_Info) -> int {
	a := 8
	for r in returns {
		al := types.align_of(tt, r.type)
		if al > a {
			a = al
		}
	}
	return a
}

// Layout slots for the internal multi-return output buffer. Shared with the
// SSA lowering (ir.multi_return_slot_offset) so both backends agree on the
// buffer layout across a call boundary.
@(private)
return_slot_offset :: proc(tt: ^types.Table, type_id: types.ID, cursor: ^int) -> int {
	return ir.multi_return_slot_offset(tt, type_id, cursor)
}

@(private)
return_buffer_size :: proc(tt: ^types.Table, returns: []checked.Return_Info) -> int {
	cursor := 0
	for ret in returns {
		return_slot_offset(tt, ret.type, &cursor)
	}
	return align_up_int(cursor, 8)
}

@(private)
is_aggregate_type :: proc(p: ^Proc_Builder, id: types.ID) -> bool {
	return types.is_aggregate(&p.m.program.types, id)
}

@(private)
is_float_kind :: proc(k: types.Kind) -> bool {
	return k == .F32 || k == .F64
}

@(private)
is_byte_kind :: proc(k: types.Kind) -> bool {
	return k == .U8 || k == .Bool
}

@(private)
is_int_scalar_kind :: proc(k: types.Kind) -> bool {
	return types.is_integer_kind(k) || k == .Bool || k == .F16
}

// Boolean-like types for eq/ne: `bool` and the b8/b16/b32/b64 family (distinct
// integer types with boolean semantics).
@(private)
bool_like_type :: proc(tt: ^types.Table, id: types.ID) -> bool {
	cur := id
	for _ in 0 ..< 8 {
		if types.kind_of(tt, cur) == .Bool {
			return true
		}
		if !types.is_distinct(tt, cur) {
			return false
		}
		n := types.name_of(tt, cur)
		if n == "b8" || n == "b16" || n == "b32" || n == "b64" {
			return true
		}
		cur = types.elem_of(tt, cur)
	}
	return false
}

@(private)
int_scalar_size :: proc(k: types.Kind) -> int {
	#partial switch k {
	case .Bool, .U8, .I8:
		return 1
	case .I16, .U16, .F16:
		return 2
	case .I32, .U32:
		return 4
	case .Int, .I64, .U64:
		return 8
	}
	return 8
}

@(private)
is_signed_int_kind :: proc(k: types.Kind) -> bool {
	return k == .Int || k == .I8 || k == .I16 || k == .I32 || k == .I64
}

// Canonical scalar register representation: signed fixed-width integers are
// sign-extended to 64 bits and unsigned ones are zero-extended to 64 bits.
emit_normalize_reg :: proc(e: ^Emitter, kind: types.Kind, reg: Reg) {
	switch kind {
	case .I8:
		movsx_r64_r8(e, reg, reg)
	case .I16:
		movsx_r64_r16(e, reg, reg)
	case .I32:
		movsxd_r64_r32(e, reg, reg)
	case .U8, .Bool:
		movzx_r64_r8(e, reg, reg)
	case .U16, .F16:
		movzx_r64_r16(e, reg, reg)
	case .U32:
		mov_r32_r32(e, reg, reg)
	case .Int, .I64, .U64, .Typeid, .Rawptr, .I128, .U128:
		// Already represented in a full 64-bit register word (i128/u128 stub: low 64 bits only).
	case .Invalid, .Void, .CString, .Pointer, .Multi_Pointer, .Array, .Struct, .String, .Slice, .F32, .F64, .Procedure, .Any, .Union, .Bit_Set, .Complex64, .Complex128, .Simd, .Dynamic, .Context, .Map, .Quaternion64, .Quaternion128, .Quaternion256, .Matrix, .Soa, .Soa_Pointer:
	}
}

@(private)
emit_normalize_rax :: proc(e: ^Emitter, kind: types.Kind) {
	emit_normalize_reg(e, kind, .RAX)
}

// lit_needs_normalize reports whether an integer literal loaded with
// mov r32, imm32 still needs the kind's canonicalization. A 32-bit write
// zeroes the upper half, which is already canonical for every unsigned kind
// up to 32 bits (a literal of that type fits the kind by construction);
// signed sub-64 kinds need the sign extension, and 64-bit kinds are no-ops
// either way.
@(private)
lit_needs_normalize :: proc(kind: types.Kind, value: u64) -> bool {
	if value == 0 || !is_int_scalar_kind(kind) {
		return false
	}
	#partial switch kind {
	case .U8, .U16, .U32, .Bool:
		return false
	}
	return true
}

// conversion_needs_normalize reports whether converting a canonical value of
// kind `src` to `dst` still needs the dst normalization. The canonical form of
// an unsigned kind is a subset of the wider unsigned range and of the positive
// signed range, and a signed value sign-extends into wider signed kinds - in
// those cases the register already holds the canonical dst value.
@(private)
conversion_needs_normalize :: proc(src, dst: types.Kind) -> bool {
	if !is_int_scalar_kind(dst) || src == dst {
		return false
	}
	sb := int_scalar_size(src)
	db := int_scalar_size(dst)
	s_signed := is_signed_int_kind(src)
	d_signed := is_signed_int_kind(dst)
	if !d_signed {
		// Canonical dst is zero-extended: an unsigned source no wider than
		// dst is already there.
		return !(!s_signed && sb <= db)
	}
	// Canonical dst is sign-extended: a signed source no wider than dst, or
	// an unsigned one strictly narrower (its top bit is clear).
	return !((s_signed && sb <= db) || (!s_signed && sb < db))
}

// mask_keeps_canonical reports whether `x & mask` (mask is the unsigned
// 64-bit mask) is already in the canonical register form of `kind`: the
// result is at most mask, so it is canonical when mask fits in the kind's
// value range without touching its sign bit.
@(private)
mask_keeps_canonical :: proc(kind: types.Kind, mask: u64) -> bool {
	sz := int_scalar_size(kind)
	if sz >= 8 {
		return true
	}
	if is_signed_int_kind(kind) {
		return mask <= (u64(1) << uint(8 * sz - 1)) - 1
	}
	return mask <= (u64(1) << uint(8 * sz)) - 1
}

// emit_shift_checked emits a variable-count shift of RAX by CL with the
// official semantics: a count >= the operand's bit width yields 0 (or the
// sign fill for a signed right shift). x86 masks the count to 5/6 bits, so
// without the check `u8(1) << 256` would shift by 0.
@(private)
emit_shift_checked :: proc(p: ^Proc_Builder, kind: types.Kind, is_left: bool) {
	e := &p.m.e
	signed := is_signed_int_kind(kind)
	ok_l := new_label(p)
	done_l := new_label(p)
	cmp_r64_imm32(e, .RCX, u32(kind_bit_width(kind)))
	emit_jcc(p, .B, ok_l)
	if !is_left && signed {
		// RAX is sign extended for the kind, so shifting by 63 is the fill.
		mov_r64_imm64(e, .RCX, 63)
		sar_r64_cl(e, .RAX)
	} else {
		xor_r32_r32(e, .RAX, .RAX)
	}
	emit_jmp(p, done_l)
	bind_label(p, ok_l)
	if kind == .U32 {
		// The 32-bit shift truncates to 32 bits and zero-extends, exactly the
		// canonical u32 form (the guard above keeps the count below 32).
		if is_left {
			shl_r32_cl(e, .RAX)
		} else {
			shr_r32_cl(e, .RAX)
		}
	} else if is_left {
		shl_r64_cl(e, .RAX)
	} else if signed {
		sar_r64_cl(e, .RAX)
	} else {
		shr_r64_cl(e, .RAX)
	}
	bind_label(p, done_l)
}

// emit_int_div_guard emits the divisor == 0 check of an integer division or
// modulo with the dividend in RAX and the divisor in RCX. Under the default
// trap mode it emits ud2 (SIGILL), matching the reference's llvm.trap. The
// non-trapping modes load the mode's defined result into RAX and jump to
// `done`, skipping the hardware divide; the caller binds `done` after it.
// Common-path cost: one test and one not-taken branch per divide.
@(private)
emit_int_div_guard :: proc(p: ^Proc_Builder, op: checked.Binary_Op, done: int) {
	e := &p.m.e
	ok_l := new_label(p)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .NE, ok_l)
	switch checked.int_div_zero_mode {
	case .Trap:
		ud2(e)
	case .Zero:
		if op == .Quo { xor_r32_r32(e, .RAX, .RAX) }
		emit_jmp(p, done)
	case .Self:
		if op != .Quo { xor_r32_r32(e, .RAX, .RAX) }
		emit_jmp(p, done)
	case .AllBits:
		if op == .Quo { mov_r64_imm64(e, .RAX, ~u64(0)) }
		emit_jmp(p, done)
	}
	bind_label(p, ok_l)
}

@(private)
emit_load_int_from_mem :: proc(e: ^Emitter, kind: types.Kind, base: Reg, disp: i32) {
	switch kind {
	case .Bool, .U8:
		movzx_r64_m8(e, .RAX, base, disp)
	case .I8:
		movsx_r64_m8(e, .RAX, base, disp)
	case .U16, .F16:
		movzx_r64_m16(e, .RAX, base, disp)
	case .I16:
		movsx_r64_m16(e, .RAX, base, disp)
	case .U32:
		mov_r32_m32(e, .RAX, base, disp)
	case .I32:
		movsxd_r64_m32(e, .RAX, base, disp)
	case .Int, .I64, .U64, .I128, .U128, .Context:
		// `context` is an 8-byte pointer-sized placeholder: one word.
		mov_r64_m64(e, .RAX, base, disp)
	case .Invalid, .Void, .CString, .Pointer, .Multi_Pointer, .Array, .Struct, .String, .Slice, .F32, .F64, .Procedure, .Typeid, .Rawptr, .Any, .Union, .Bit_Set, .Complex64, .Complex128, .Simd, .Dynamic, .Map, .Quaternion64, .Quaternion128, .Quaternion256, .Matrix, .Soa, .Soa_Pointer:
		unreachable()
	}
}

@(private)
emit_load_int_from_mem_to_reg :: proc(e: ^Emitter, kind: types.Kind, dst, base: Reg, disp: i32) {
	// Used for parameter values that are stored into locals without first
	// touching rax.
	if kind == .Bool || kind == .U8 {
		movzx_r64_m8(e, dst, base, disp)
	} else if kind == .I8 {
		movsx_r64_m8(e, dst, base, disp)
	} else if kind == .U16 || kind == .F16 {
		movzx_r64_m16(e, dst, base, disp)
	} else if kind == .I16 {
		movsx_r64_m16(e, dst, base, disp)
	} else if kind == .U32 {
		mov_r32_m32(e, dst, base, disp)
	} else if kind == .I32 {
		movsxd_r64_m32(e, dst, base, disp)
	} else {
		mov_r64_m64(e, dst, base, disp)
	}
}

// Load an integer of `kind` from [base + index*scale] into `dst`, with the
// kind's sign/zero extension (the SIB counterpart of
// emit_load_int_from_mem_to_reg).
@(private)
emit_load_int_from_mem_indexed :: proc(e: ^Emitter, kind: types.Kind, dst, base, index: Reg, scale: u8) {
	#partial switch kind {
	case .Bool, .U8:
		emit_load_sib(e, dst, base, index, scale, 0x0F, 0xB6, false)
	case .I8:
		emit_load_sib(e, dst, base, index, scale, 0x0F, 0xBE, true)
	case .U16, .F16:
		emit_load_sib(e, dst, base, index, scale, 0x0F, 0xB7, false)
	case .I16:
		emit_load_sib(e, dst, base, index, scale, 0x0F, 0xBF, true)
	case .U32:
		emit_load_sib(e, dst, base, index, scale, 0x8B, 0, false)
	case .I32:
		emit_load_sib(e, dst, base, index, scale, 0x63, 0, true)
	case:
		emit_load_sib(e, dst, base, index, scale, 0x8B, 0, true)
	}
}

@(private)
emit_store_int_reg_to_mem :: proc(e: ^Emitter, kind: types.Kind, base: Reg, disp: i32, src: Reg) {
	switch kind {
	case .Bool, .U8, .I8:
		mov_m8_r64(e, base, disp, src)
	case .I16, .U16, .F16:
		mov_m16_r64(e, base, disp, src)
	case .I32, .U32:
		mov_m32_r64(e, base, disp, src)
	case .Int, .I64, .U64, .I128, .U128, .CString, .Pointer, .Multi_Pointer, .Procedure, .Typeid, .Rawptr, .Context:
		mov_m64_r64(e, base, disp, src)
	case .Invalid, .Void, .Array, .Struct, .String, .Slice, .F32, .F64, .Any, .Union, .Bit_Set, .Complex64, .Complex128, .Simd, .Dynamic, .Map, .Quaternion64, .Quaternion128, .Quaternion256, .Matrix, .Soa, .Soa_Pointer:
		unreachable()
	}
}

@(private)
emit_store_rax_int_to_mem :: proc(e: ^Emitter, kind: types.Kind, base: Reg, disp: i32) {
	emit_store_int_reg_to_mem(e, kind, base, disp, .RAX)
}

@(private)
emit_store_int_result_to_mem :: proc(p: ^Proc_Builder, type_id: types.ID, base: Reg, disp: i32) {
	kind := types.kind_of(&p.m.program.types, type_id)
	if kind == .Bit_Set {
		emit_store_bitset_to_mem(p, type_id, base, disp)
	} else if kind == .I128 || kind == .U128 {
		emit_endian_mem_swap(p, type_id)
		mov_m64_r64(&p.m.e, base, disp, .RAX)
		mov_m64_r64(&p.m.e, base, disp + 8, .RDX)
	} else if is_int_scalar_kind(kind) {
		emit_endian_mem_swap(p, type_id)
		emit_store_rax_int_to_mem(&p.m.e, kind, base, disp)
	} else {
		mov_m64_r64(&p.m.e, base, disp, .RAX)
	}
}

// Swap a host-order integer value in RAX (and RDX for 16-byte types) to or
// from big-endian memory representation. No-op for non-big-endian types.
@(private)
effective_endian :: proc(tt: ^types.Table, type_id: types.ID) -> u8 {
	info := types.info_of(tt, type_id)
	if info.kind == .Bit_Set && info.key_elem != types.INVALID {
		return types.info_of(tt, info.key_elem).endian
	}
	return info.endian
}

@(private)
emit_endian_mem_swap :: proc(p: ^Proc_Builder, type_id: types.ID) {
	if effective_endian(&p.m.program.types, type_id) != 2 {
		return
	}
	e := &p.m.e
	sz := types.size_of(&p.m.program.types, type_id)
	if sz == 16 {
		bswap_r64(e, .RAX)
		bswap_r64(e, .RDX)
		xchg_r64_r64(e, .RAX, .RDX)
	} else {
		if sz < 8 {
			mask_val := u64((u64(1) << uint(8 * sz)) - 1)
			if mask_val <= 0xffffffff {
				and_r64_imm32(e, .RAX, u32(mask_val))
			} else {
				mov_r64_imm64(e, .RCX, mask_val)
				and_r64_r64(e, .RAX, .RCX)
			}
		}
		bswap_r64(e, .RAX)
		if sz < 8 {
			// Shift counts are compile-time constants: immediate shifts
			// need no CL and clobber no live register.
			shr_r64_imm8(e, .RAX, u8(64 - 8 * sz))
			if types.is_signed_integer(&p.m.program.types, type_id) {
				shl_r64_imm8(e, .RAX, u8(64 - 8 * sz))
				sar_r64_imm8(e, .RAX, u8(64 - 8 * sz))
			}
		}
	}
}

// Big-endian element size of a bit set's backing layout, in bytes: the
// size of a scalar BE backing type (u16be/u32be/u64be/u128be), or of the
// element type of a BE array backing ([4]u64be). Zero for little-endian
// sets. Distinct bit sets carry the backing in key_elem like the plain
// type (add_distinct copies it), so this covers them as well.
@(private)
bitset_be_elem_size :: proc(tt: ^types.Table, type_id: types.ID) -> int {
	info := types.info_of(tt, type_id)
	if info.kind != .Bit_Set {
		sid := strip_distinct_mat(tt, type_id)
		if sid == type_id {
			return 0
		}
		info = types.info_of(tt, sid)
		if info.kind != .Bit_Set {
			return 0
		}
	}
	if info.key_elem == types.INVALID {
		return 0
	}
	kid := strip_distinct_mat(tt, info.key_elem)
	kinfo := types.info_of(tt, kid)
	if kinfo.endian == 2 {
		return types.size_of(tt, kid)
	}
	if kinfo.kind == .Array {
		eid := strip_distinct_mat(tt, kinfo.elem)
		if types.info_of(tt, eid).endian == 2 {
			return types.size_of(tt, eid)
		}
	}
	return 0
}

// Byte position of logical backing byte `byte_idx` in the memory image of
// a BE bit set (host-side computation).
@(private)
bitset_be_byte_pos :: proc(byte_idx, elem_size, total: int) -> int {
	if elem_size <= 1 {
		return byte_idx
	}
	if elem_size >= total {
		return total - 1 - byte_idx
	}
	within := byte_idx % elem_size
	return byte_idx - within + (elem_size - 1 - within)
}

// Swap the bytes within each elem_size-byte chunk of `reg` (which holds
// byte_width bytes, at most 8), using R10/R11 as scratch.
@(private)
emit_bitset_swap_chunks :: proc(e: ^Emitter, reg: Reg, byte_width, elem_size: int) {
	if elem_size <= 1 {
		return
	}
	for off := 0; off < byte_width; off += elem_size {
		chunk := elem_size
		if off + chunk > byte_width {
			chunk = byte_width - off
		}
		mov_r64_r64(e, .R10, reg)
		if off > 0 {
			shr_r64_imm8(e, .R10, u8(8 * off))
		}
		if chunk < 8 {
			chunk_mask := (u64(1) << uint(8 * chunk)) - 1
			if chunk_mask <= 0xFFFF_FFFF {
				and_r64_imm32(e, .R10, u32(chunk_mask))
			} else {
				mov_r64_imm64(e, .R11, chunk_mask)
				and_r64_r64(e, .R10, .R11)
			}
		}
		bswap_r64(e, .R10)
		if chunk < 8 {
			shr_r64_imm8(e, .R10, u8(64 - 8 * chunk))
		}
		if off > 0 {
			shl_r64_imm8(e, .R10, u8(8 * off))
		}
		if chunk == 8 && off == 0 {
			// The chunk is the whole register: the swapped value replaces
			// it. OR-ing would keep the unswapped bits as well, so a u64be
			// bit set ended up holding both the native and the big-endian
			// pattern (0x1201 became 0x0112_0000_0000_1201).
			mov_r64_r64(e, reg, .R10)
		} else {
			clear_mask := ~(((u64(1) << uint(8 * chunk)) - 1) << uint(8 * off))
			mov_r64_imm64(e, .R11, clear_mask)
			and_r64_r64(e, reg, .R11)
			or_r64_r64(e, reg, .R10)
		}
	}
}

// Swap a bit set's host register value (RAX, plus RDX for sets wider than
// one word) to or from its big-endian memory representation. Scalar BE
// backings byte-swap the whole value (with the word exchange for 16-byte
// pairs); array BE backings byte-swap each element in place. No-op for
// little-endian sets and for wide sets (whose memory image is the object
// itself, copied as bytes).
@(private)
emit_bitset_endian_swap :: proc(p: ^Proc_Builder, type_id: types.ID) {
	tt := &p.m.program.types
	es := bitset_be_elem_size(tt, type_id)
	if es <= 1 {
		return
	}
	size := types.size_of(tt, type_id)
	if size > 16 {
		return
	}
	e := &p.m.e
	if es >= size {
		if size == 16 {
			// Whole-value byte swap with word exchange (the scalar BE
			// pair form; also covers a one-element BE array backing,
			// whose effective_endian is the array's zero flag).
			bswap_r64(e, .RAX)
			bswap_r64(e, .RDX)
			mov_r64_r64(e, .R10, .RAX)
			mov_r64_r64(e, .RAX, .RDX)
			mov_r64_r64(e, .RDX, .R10)
			return
		}
		emit_bitset_swap_chunks(e, .RAX, size, es)
		return
	}
	emit_bitset_swap_chunks(e, .RAX, 8, es)
	if size > 8 {
		emit_bitset_swap_chunks(e, .RDX, size - 8, es)
	}
}

// Transform a logical backing byte index held in `reg` to its byte
// position in the BE memory image. Clobbers R8 and R9.
@(private)
emit_bitset_be_byte_index :: proc(p: ^Proc_Builder, type_id: types.ID, reg: Reg) {
	tt := &p.m.program.types
	es := bitset_be_elem_size(tt, type_id)
	if es <= 1 {
		return
	}
	size := types.size_of(tt, type_id)
	e := &p.m.e
	if es >= size {
		mov_r32_imm32(e, .R8, u32(size - 1))
		sub_r64_r64(e, .R8, reg)
		mov_r64_r64(e, reg, .R8)
		return
	}
	mov_r64_r64(e, .R8, reg)
	and_r64_imm32(e, .R8, u32(es - 1))
	and_r64_imm32(e, reg, u32(-es))
	mov_r32_imm32(e, .R9, u32(es - 1))
	sub_r64_r64(e, .R9, .R8)
	or_r64_r64(e, reg, .R9)
}

@(private)
emit_load_typed_float :: proc(p: ^Proc_Builder, type_id: types.ID, base: Reg, disp: i32) {
	e := &p.m.e
	kind := types.kind_of(&p.m.program.types, type_id)
	if types.info_of(&p.m.program.types, type_id).endian != 2 {
		emit_load_float_at_reg(e, kind, base, disp)
		return
	}
	if kind == .F32 {
		mov_r32_m32(e, .RAX, base, disp)
		emit_endian_mem_swap(p, type_id)
		movd_xmm_r32(e, .XMM0, .RAX)
	} else {
		mov_r64_m64(e, .RAX, base, disp)
		emit_endian_mem_swap(p, type_id)
		movq_xmm_r64(e, .XMM0, .RAX)
	}
}

@(private)
emit_store_typed_float :: proc(p: ^Proc_Builder, type_id: types.ID, base: Reg, disp: i32) {
	e := &p.m.e
	kind := types.kind_of(&p.m.program.types, type_id)
	if types.info_of(&p.m.program.types, type_id).endian != 2 {
		emit_store_float_at_reg(e, kind, base, disp)
		return
	}
	if kind == .F32 {
		movd_r32_xmm(e, .RAX, .XMM0)
		emit_endian_mem_swap(p, type_id)
		mov_m32_r64(e, base, disp, .RAX)
	} else {
		movq_r64_xmm(e, .RAX, .XMM0)
		emit_endian_mem_swap(p, type_id)
		mov_m64_r64(e, base, disp, .RAX)
	}
}

// Mask of the storage bits in `lane` that correspond to named elements
// of a bit_set type (enum members, or the contiguous range for integer
// element types). Complement results keep only named bits.
bitset_named_mask_lane :: proc(p: ^Proc_Builder, type_id: types.ID, lane: int) -> u64 {
	tt := &p.m.program.types
	info := types.info_of(tt, strip_distinct_mat(tt, type_id))
	elem := info.elem
	mask: u64 = 0
	if types.is_enum(tt, elem) {
		if tt.enum_member_values != nil {
			en_name := types.name_of(tt, elem)
			for key_nm, val_nm in tt.enum_member_values {
				if len(key_nm) > len(en_name) && key_nm[:len(en_name)] == en_name && key_nm[len(en_name)] == '.' {
					bit := i64(val_nm) - info.bitset_lower
					lb := i64(lane * 64)
					if bit >= lb && bit < lb + 64 {
						mask |= u64(1) << uint(bit - lb)
					}
				}
			}
		}
		return mask
	}
	for b in 0 ..< 64 {
		v := info.bitset_lower + i64(lane * 64 + b)
		if v >= info.bitset_lower && v <= info.bitset_upper {
			mask |= u64(1) << uint(b)
		}
	}
	return mask
}

@(private)
emit_mask_bits :: proc(p: ^Proc_Builder, type_id: types.ID) {
	info := types.info_of(&p.m.program.types, type_id)
	nbits := info.array_len
	if types.size_of(&p.m.program.types, type_id) > 8 {
		if nbits <= 64 {
			xor_r32_r32(&p.m.e, .RDX, .RDX)
		}
		if nbits > 64 && nbits < 128 {
			mask_hi := u64((u64(1) << uint(nbits - 64)) - 1)
			if mask_hi <= 0xffffffff {
				and_r64_imm32(&p.m.e, .RDX, u32(mask_hi))
			} else {
				// RCX can hold a live value here (the bit index of an `in`
				// test), so the scratch use must not clobber it.
				push_reg(p, .RCX)
				mov_r64_imm64(&p.m.e, .RCX, mask_hi)
				and_r64_r64(&p.m.e, .RDX, .RCX)
				pop_reg(p, .RCX)
			}
		}
		return
	}
	if nbits >= 64 {
		return
	}
	mask := u64((u64(1) << uint(nbits)) - 1)
	if mask <= 0xffffffff {
		and_r64_imm32(&p.m.e, .RAX, u32(mask))
	} else {
		push_reg(p, .RCX)
		mov_r64_imm64(&p.m.e, .RCX, mask)
		and_r64_r64(&p.m.e, .RAX, .RCX)
		pop_reg(p, .RCX)
	}
}

// Mask of the named bits in the 8-byte backing chunk at byte offset
// `chunk_off` of a BE bit set's memory image, as loaded into a register
// (a little-endian read of the chunk bytes): the logical lane masks
// permuted by the BE byte layout.
@(private)
bitset_be_chunk_mask :: proc(p: ^Proc_Builder, type_id: types.ID, chunk_off: int) -> u64 {
	tt := &p.m.program.types
	es := bitset_be_elem_size(tt, type_id)
	size := types.size_of(tt, type_id)
	mask: u64 = 0
	lanes := (size + 7) / 8
	for lane in 0 ..< lanes {
		lm := bitset_named_mask_lane(p, type_id, lane)
		for b in 0 ..< 64 {
			if lm & (u64(1) << uint(b)) != 0 {
				lbit := lane * 64 + b
				bp := bitset_be_byte_pos(lbit / 8, es, size)
				if bp >= chunk_off && bp < chunk_off + 8 {
					mask |= u64(1) << uint((bp - chunk_off) * 8 + (lbit % 8))
				}
			}
		}
	}
	return mask
}

// Whether any segment of `type_id` is a BE bit set (the gate for the
// image permute below; keeps the walk off plain aggregate globals).
@(private)
bitset_type_has_be :: proc(tt: ^types.Table, type_id: types.ID, depth: int = 0) -> bool {
	if depth > 32 {
		return false
	}
	sid := strip_distinct_mat(tt, type_id)
	#partial switch types.kind_of(tt, sid) {
	case .Bit_Set:
		return bitset_be_elem_size(tt, type_id) > 1
	case .Struct:
		for f in types.struct_data(tt, sid).fields {
			if bitset_type_has_be(tt, f.type, depth + 1) {
				return true
			}
		}
	case .Array:
		return bitset_type_has_be(tt, types.info_of(tt, sid).elem, depth + 1)
	case .Union:
		for v in types.union_data(tt, sid).variants {
			if bitset_type_has_be(tt, v, depth + 1) {
				return true
			}
		}
	}
	return false
}

// Permute the BE bit-set segments of a little-endian logical byte image
// (the form sema builds for aggregate global initializers) into their
// big-endian memory representation, in place. Walks struct fields and
// array elements; other segments are untouched.
@(private)
bitset_image_permute_be :: proc(tt: ^types.Table, type_id: types.ID, buf: []u8, base: int, depth: int = 0) {
	if depth > 32 {
		return
	}
	sid := strip_distinct_mat(tt, type_id)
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
			bitset_image_permute_be(tt, f.type, buf, base + f.offset, depth + 1)
		}
	case .Array:
		info := types.info_of(tt, sid)
		ek := types.kind_of(tt, strip_distinct_mat(tt, info.elem))
		if ek != .Bit_Set && ek != .Struct && ek != .Array && ek != .Union {
			return
		}
		esz := types.size_of(tt, info.elem)
		if esz <= 0 {
			return
		}
		for i in 0 ..< info.array_len {
			bitset_image_permute_be(tt, info.elem, buf, base + i * esz, depth + 1)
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
		bitset_image_permute_be(tt, udata.variants[idx], buf, base, depth + 1)
	}
}

// bitset_is_pair reports whether a bit set travels as the two-word RAX:RDX
// value: more than one machine word and at most two (16 bytes). One-word sets
// are plain integers; wider sets are memory objects.
@(private)
bitset_is_pair :: proc(tt: ^types.Table, type_id: types.ID) -> bool {
	if types.kind_of(tt, type_id) != .Bit_Set {
		return false
	}
	size := types.size_of(tt, type_id)
	return size > 8 && size <= 16
}

// Load the `count` (1..7) trailing bytes of a 9..15-byte bit set into `dst`,
// zero-extended: the pair's high word is clean so two-word operations (eq,
// subset, named masks) never see stale bits.
@(private)
emit_load_bitset_tail :: proc(e: ^Emitter, dst: Reg, base: Reg, disp: i32, count: int) {
	switch count {
	case 1:
		movzx_r32_m8(e, dst, base, disp)
	case 2:
		movzx_r64_m16(e, dst, base, disp)
	case 4:
		mov_r32_m32(e, dst, base, disp)
	case:
		xor_r32_r32(e, dst, dst)
		for i in 0 ..< count {
			movzx_r32_m8(e, .R11, base, disp + i32(i))
			if i > 0 {
				shl_r64_imm8(e, .R11, u8(8 * i))
			}
			or_r64_r64(e, dst, .R11)
		}
	}
}

// Store the `count` (1..7) trailing bytes of a 9..15-byte bit set from `src`.
@(private)
emit_store_bitset_tail :: proc(e: ^Emitter, src: Reg, base: Reg, disp: i32, count: int) {
	switch count {
	case 1:
		mov_m8_r64(e, base, disp, src)
	case 2:
		mov_m16_r64(e, base, disp, src)
	case 4:
		mov_m32_r64(e, base, disp, src)
	case:
		for i in 0 ..< count {
			mov_r64_r64(e, .R11, src)
			if i > 0 {
				shr_r64_imm8(e, .R11, u8(8 * i))
			}
			mov_m8_r64(e, base, disp + i32(i), .R11)
		}
	}
}

// Load `count` (1..8) bytes at [base + disp] into `dst`, zero-extended: a
// full word for count == 8, exactly the trailing bytes otherwise. `dst`
// must differ from `base` (the byte path zeroes `dst` first).
@(private)
emit_load_mem_chunk :: proc(e: ^Emitter, dst: Reg, base: Reg, disp: i32, count: int) {
	if count == 8 {
		mov_r64_m64(e, dst, base, disp)
	} else {
		emit_load_bitset_tail(e, dst, base, disp, count)
	}
}

// Store the low `count` (1..8) bytes of `src` at [base + disp].
@(private)
emit_store_mem_chunk :: proc(e: ^Emitter, src: Reg, base: Reg, disp: i32, count: int) {
	if count == 8 {
		mov_m64_r64(e, base, disp, src)
	} else {
		emit_store_bitset_tail(e, src, base, disp, count)
	}
}

@(private)
emit_load_bitset_from_mem :: proc(p: ^Proc_Builder, type_id: types.ID, base: Reg, disp: i32) {
	e := &p.m.e
	size := types.size_of(&p.m.program.types, type_id)
	if size > 16 {
		// Wide sets are aggregates: the value is its address.
		lea_r64_m64(e, .RAX, base, disp)
		return
	}
	if size == 1 {
		movzx_r32_m8(e, .RAX, base, disp)
	} else if size == 2 {
		movzx_r64_m16(e, .RAX, base, disp)
	} else if size == 4 {
		mov_r32_m32(e, .RAX, base, disp)
	} else if size == 16 {
		if base == .RAX {
			mov_r64_m64(e, .RCX, base, disp)
			mov_r64_m64(e, .RDX, base, disp + 8)
			mov_r64_r64(e, .RAX, .RCX)
		} else {
			mov_r64_m64(e, .RAX, base, disp)
			mov_r64_m64(e, .RDX, base, disp + 8)
		}
	} else if size > 8 {
		// 9..15-byte set: low word plus the exact tail bytes in RDX.
		if base == .RAX {
			mov_r64_m64(e, .RCX, base, disp)
			emit_load_bitset_tail(e, .RDX, base, disp + 8, size - 8)
			mov_r64_r64(e, .RAX, .RCX)
		} else {
			mov_r64_m64(e, .RAX, base, disp)
			emit_load_bitset_tail(e, .RDX, base, disp + 8, size - 8)
		}
	} else {
		mov_r64_m64(e, .RAX, base, disp)
	}
	emit_bitset_endian_swap(p, type_id)
	emit_mask_bits(p, type_id)
}

@(private)
emit_store_bitset_to_mem :: proc(p: ^Proc_Builder, type_id: types.ID, base: Reg, disp: i32) {
	e := &p.m.e
	emit_bitset_endian_swap(p, type_id)
	size := types.size_of(&p.m.program.types, type_id)
	if size > 16 {
		// Wide sets are aggregates: RAX addresses the value to copy.
		lea_r64_m64(e, .RCX, base, disp)
		emit_copy_bytes(e, size)
		return
	}
	if size == 1 {
		mov_m8_r64(e, base, disp, .RAX)
	} else if size == 2 {
		mov_m16_r64(e, base, disp, .RAX)
	} else if size == 4 {
		mov_m32_r64(e, base, disp, .RAX)
	} else if size == 16 {
		mov_m64_r64(e, base, disp, .RAX)
		mov_m64_r64(e, base, disp + 8, .RDX)
	} else if size > 8 {
		mov_m64_r64(e, base, disp, .RAX)
		emit_store_bitset_tail(e, .RDX, base, disp + 8, size - 8)
	} else {
		mov_m64_r64(e, base, disp, .RAX)
	}
}

@(private)
emit_load_float_at_reg :: proc(e: ^Emitter, kind: types.Kind, base: Reg, disp: i32) {
	if kind == .F32 {
		movss_xmm_m32(e, .XMM0, base, disp)
	} else {
		movsd_xmm_m64(e, .XMM0, base, disp)
	}
}

@(private)
emit_store_float_at_reg :: proc(e: ^Emitter, kind: types.Kind, base: Reg, disp: i32) {
	if kind == .F32 {
		movss_m32_xmm(e, base, disp, .XMM0)
	} else {
		movsd_m64_xmm(e, base, disp, .XMM0)
	}
}

@(private)
emit_float_bits_to_rax :: proc(e: ^Emitter, kind: types.Kind) {
	if kind == .F32 {
		movd_r32_xmm(e, .RAX, .XMM0)
	} else {
		movq_r64_xmm(e, .RAX, .XMM0)
	}
}

@(private)
emit_float_bits_to_rcx :: proc(e: ^Emitter, kind: types.Kind) {
	if kind == .F32 {
		movd_r32_xmm(e, .RCX, .XMM0)
	} else {
		movq_r64_xmm(e, .RCX, .XMM0)
	}
}

@(private)
emit_load_float_pair_from_bits :: proc(e: ^Emitter, kind: types.Kind) {
	// left bits in rax, right bits in rcx -> xmm0=left, xmm1=right
	if kind == .F32 {
		movd_xmm_r32(e, .XMM0, .RAX)
		movd_xmm_r32(e, .XMM1, .RCX)
	} else {
		movq_xmm_r64(e, .XMM0, .RAX)
		movq_xmm_r64(e, .XMM1, .RCX)
	}
}

@(private)
emit_float_arith_op :: proc(e: ^Emitter, op: checked.Binary_Op, kind: types.Kind) {
	if kind == .F32 {
		#partial switch op {
		case .Add: addss_xmm_xmm(e, .XMM0, .XMM1)
		case .Sub: subss_xmm_xmm(e, .XMM0, .XMM1)
		case .Mul: mulss_xmm_xmm(e, .XMM0, .XMM1)
		case .Quo: divss_xmm_xmm(e, .XMM0, .XMM1)
		case: unreachable()
		}
	} else {
		#partial switch op {
		case .Add: addsd_xmm_xmm(e, .XMM0, .XMM1)
		case .Sub: subsd_xmm_xmm(e, .XMM0, .XMM1)
		case .Mul: mulsd_xmm_xmm(e, .XMM0, .XMM1)
		case .Quo: divsd_xmm_xmm(e, .XMM0, .XMM1)
		case: unreachable()
		}
	}
}

@(private)
emit_float_assign_op :: proc(e: ^Emitter, op: checked.Assign_Op, kind: types.Kind) {
	if kind == .F32 {
		#partial switch op {
		case .Add: addss_xmm_xmm(e, .XMM0, .XMM1)
		case .Sub: subss_xmm_xmm(e, .XMM0, .XMM1)
		case .Mul: mulss_xmm_xmm(e, .XMM0, .XMM1)
		case .Quo: divss_xmm_xmm(e, .XMM0, .XMM1)
		case: unreachable()
		}
	} else {
		#partial switch op {
		case .Add: addsd_xmm_xmm(e, .XMM0, .XMM1)
		case .Sub: subsd_xmm_xmm(e, .XMM0, .XMM1)
		case .Mul: mulsd_xmm_xmm(e, .XMM0, .XMM1)
		case .Quo: divsd_xmm_xmm(e, .XMM0, .XMM1)
		case: unreachable()
		}
	}
}

// Ensure an aggregate at the address in rax can be loaded as whole eightbytes
// without reading past the object by copying non-multiple-of-8 sizes into a
// rounded frame temp.
@(private)
ensure_aggregate_loadable :: proc(p: ^Proc_Builder, size: int) {
	if size <= 0 || size % 8 == 0 {
		return
	}
	e := &p.m.e
	temp_off := alloc_temp(p, size)
	emit_copy_bytes_to(e, size, .RBP, -i32(temp_off))
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

// Copy `size` bytes from [RAX] to [base + disp]. Same as
// emit_copy_bytes with the destination address given directly: callers that
// would otherwise `lea` the slot into a register avoid both the lea and the
// arena pin it causes (the slot's address never escapes).
@(private)
emit_copy_bytes_to :: proc(e: ^Emitter, size: int, base: Reg, disp: i32) {
	if size >= 48 {
		push_r64(e, .RSI)
		push_r64(e, .RDI)
		push_r64(e, .RCX)
		mov_r64_r64(e, .RSI, .RAX)
		lea_r64_m64(e, .RDI, base, disp)
		mov_r32_imm32(e, .RCX, u32(size))
		peep_cache_clear(e)
		append(&e.code, 0xF3, 0xA4) // rep movsb
		pop_r64(e, .RCX)
		pop_r64(e, .RDI)
		pop_r64(e, .RSI)
		return
	}
	off := 0
	for off + 16 <= size {
		movups_xmm_m128(e, .XMM6, .RAX, i32(off))
		movups_m128_xmm(e, base, disp + i32(off), .XMM6)
		off += 16
	}
	for off + 8 <= size {
		mov_r64_m64(e, .R8, .RAX, i32(off))
		mov_m64_r64(e, base, disp + i32(off), .R8)
		off += 8
	}
	for off < size {
		movzx_r32_m8(e, .R8, .RAX, i32(off))
		mov_m8_r64(e, base, disp + i32(off), .R8)
		off += 1
	}
}

// Copy `size` bytes from [RAX] to [RCX]. Small copies are unrolled; a large
// one becomes `rep movsb`, whose fixed setup is a few bytes where the unrolled
// form would be one load/store pair per 8-16 bytes. RSI/RDI/RCX are saved so
// callers see the same clobber set as the unrolled form (R8/R9/XMM6 aside).
@(private)
emit_copy_bytes :: proc(e: ^Emitter, size: int) {
	if size >= 48 {
		push_r64(e, .RSI)
		push_r64(e, .RDI)
		push_r64(e, .RCX)
		mov_r64_r64(e, .RSI, .RAX)
		mov_r64_r64(e, .RDI, .RCX)
		mov_r32_imm32(e, .RCX, u32(size))
		peep_cache_clear(e)
		append(&e.code, 0xF3, 0xA4) // rep movsb
		pop_r64(e, .RCX)
		pop_r64(e, .RDI)
		pop_r64(e, .RSI)
		return
	}
	off := 0
	// 16-byte blocks go through an XMM scratch register: one load/store pair
	// instead of two GPR pairs. XMM6 is not used anywhere else in the direct
	// emitter (XMM0-5 are the helpers' scratch, see docs/xmm_registers.md), and
	// unlike XMM8-15 it needs no REX prefix: one byte less on every move.
	for off + 16 <= size {
		movups_xmm_m128(e, .XMM6, .RAX, i32(off))
		movups_m128_xmm(e, .RCX, i32(off), .XMM6)
		off += 16
	}
	for off + 8 <= size {
		mov_r64_m64(e, .R8, .RAX, i32(off))
		mov_m64_r64(e, .RCX, i32(off), .R8)
		off += 8
	}
	for off < size {
		movzx_r32_m8(e, .R8, .RAX, i32(off))
		mov_m8_r64(e, .RCX, i32(off), .R8)
		off += 1
	}
}

// Load a scalar from the address in rax. Aggregate values stay as addresses.
@(private)
emit_load_at_rax :: proc(p: ^Proc_Builder, type_id: types.ID) {
	if is_aggregate_type(p, type_id) {
		return
	}
	kind := types.kind_of(&p.m.program.types, type_id)
	if kind == .Bit_Set {
		emit_load_bitset_from_mem(p, type_id, .RAX, 0)
	} else if kind == .I128 || kind == .U128 {
		mov_r64_r64(&p.m.e, .RCX, .RAX)
		mov_r64_m64(&p.m.e, .RAX, .RCX, 0)
		mov_r64_m64(&p.m.e, .RDX, .RCX, 8)
		emit_endian_mem_swap(p, type_id)
	} else if is_int_scalar_kind(kind) {
		emit_load_int_from_mem(&p.m.e, kind, .RAX, 0)
		emit_endian_mem_swap(p, type_id)
	} else if is_float_kind(kind) {
		emit_load_typed_float(p, type_id, .RAX, 0)
	} else {
		mov_r64_m64(&p.m.e, .RAX, .RAX, 0)
	}
}

// Load a value of `type_id` from [rbp + disp] into the normal expression result
// location: address in RAX for aggregates, XMM0 for floats, value in RAX
// otherwise.
@(private)
emit_load_value_from_rbp :: proc(p: ^Proc_Builder, type_id: types.ID, disp: i32) {
	if types.kind_of(&p.m.program.types, type_id) == .Bit_Set {
		emit_load_bitset_from_mem(p, type_id, .RBP, disp)
		return
	}
	if is_aggregate_type(p, type_id) {
		lea_r64_m64(&p.m.e, .RAX, .RBP, disp)
		return
	}
	kind := types.kind_of(&p.m.program.types, type_id)
	if kind == .I128 || kind == .U128 {
		mov_r64_m64(&p.m.e, .RAX, .RBP, disp)
		mov_r64_m64(&p.m.e, .RDX, .RBP, disp + 8)
		emit_endian_mem_swap(p, type_id)
	} else if is_int_scalar_kind(kind) {
		emit_load_int_from_mem(&p.m.e, kind, .RBP, disp)
		emit_endian_mem_swap(p, type_id)
	} else if is_float_kind(kind) {
		emit_load_typed_float(p, type_id, .RBP, disp)
	} else {
		mov_r64_m64(&p.m.e, .RAX, .RBP, disp)
	}
}

// Long zero fill at [base + disp] as a string store: the per-word stores cost
// 4-7 bytes each, the rep sequence ~20 for any size. RDI/RCX are borrowed and
// restored; RAX is the caller-visible scratch and is left zero.
@(private)
emit_zero_fill_at :: proc(p: ^Proc_Builder, base: Reg, disp: i32, size: int) {
	e := &p.m.e
	push_r64(e, .RDI)
	push_r64(e, .RCX)
	if base == .RBP {
		lea_r64_m64(e, .RDI, .RBP, disp)
	} else {
		// base may itself be RDI or RCX: the saved values are on the stack
		// and restored below.
		mov_r64_r64(e, .RDI, base)
		if disp != 0 {
			add_r64_imm32(e, .RDI, u32(disp))
		}
	}
	xor_r32_r32(e, .RAX, .RAX)
	mov_r32_imm32(e, .RCX, u32(size / 8))
	peep_cache_clear(e)
	append(&e.code, 0xF3, 0x48, 0xAB) // rep stosq
	if size % 8 != 0 {
		mov_r32_imm32(e, .RCX, u32(size % 8))
		append(&e.code, 0xF3, 0xAA) // rep stosb
	}
	pop_r64(e, .RCX)
	pop_r64(e, .RDI)
}

// Zero exactly `size` bytes at [rbp + disp], leaving any frame-slot padding
// beyond the object untouched. Uses rax as scratch.
@(private)
emit_zero_bytes_at_rbp :: proc(p: ^Proc_Builder, disp: i32, size: int) {
	if size <= 0 {
		return
	}
	e := &p.m.e
	// Long zero fills (large zero-initialized locals) as a string store: the
	// per-word stores cost 4-7 bytes each, the rep sequence ~20 for any size.
	// RDI/RCX are borrowed and restored; RAX is the caller-visible scratch.
	if size >= 32 {
		emit_zero_fill_at(p, .RBP, disp, size)
		return
	}
	xor_r32_r32(e, .RAX, .RAX)
	off := 0
	for off + 8 <= size {
		mov_m64_r64(e, .RBP, disp + i32(off), .RAX)
		off += 8
	}
	if off + 4 <= size {
		mov_m32_r64(e, .RBP, disp + i32(off), .RAX)
		off += 4
	}
	if off + 2 <= size {
		mov_m16_r64(e, .RBP, disp + i32(off), .RAX)
		off += 2
	}
	if off < size {
		mov_m8_r64(e, .RBP, disp + i32(off), .RAX)
		off += 1
	}
}

@(private)
emit_zero_bytes_at_rbp_with_reg :: proc(p: ^Proc_Builder, disp: i32, size: int, zreg: Reg) {
	if size <= 0 {
		return
	}
	e := &p.m.e
	xor_r32_r32(e, zreg, zreg)
	off := 0
	for off + 8 <= size {
		mov_m64_r64(e, .RBP, disp + i32(off), zreg)
		off += 8
	}
	if off + 4 <= size {
		mov_m32_r64(e, .RBP, disp + i32(off), zreg)
		off += 4
	}
	if off + 2 <= size {
		mov_m16_r64(e, .RBP, disp + i32(off), zreg)
		off += 2
	}
	if off < size {
		mov_m8_r64(e, .RBP, disp + i32(off), zreg)
		off += 1
	}
}

// Store the current expression result (same convention as emit_load_value_from_rbp)
// into [rbp + disp].
@(private)
emit_store_value_at_rbp :: proc(p: ^Proc_Builder, type_id: types.ID, disp: i32) {
	e := &p.m.e
	if types.kind_of(&p.m.program.types, type_id) == .Bit_Set {
		emit_store_bitset_to_mem(p, type_id, .RBP, disp)
		return
	}
	if is_aggregate_type(p, type_id) {
		emit_copy_bytes_to(e, types.size_of(&p.m.program.types, type_id), .RBP, disp)
		return
	}
	kind := types.kind_of(&p.m.program.types, type_id)
	if kind == .I128 || kind == .U128 {
		emit_endian_mem_swap(p, type_id)
		mov_m64_r64(e, .RBP, disp, .RAX)
		mov_m64_r64(e, .RBP, disp + 8, .RDX)
	} else if is_int_scalar_kind(kind) {
		emit_endian_mem_swap(p, type_id)
		emit_store_rax_int_to_mem(e, kind, .RBP, disp)
	} else if is_float_kind(kind) {
		emit_store_typed_float(p, type_id, .RBP, disp)
	} else {
		mov_m64_r64(e, .RBP, disp, .RAX)
	}
}

// Store the current expression result through the pointer saved in frame slot
// [rbp + ptr_slot_disp], plus dst_off bytes.
@(private)
emit_store_value_via_ptr_slot :: proc(p: ^Proc_Builder, type_id: types.ID, ptr_slot_disp: i32, dst_off: i32) {
	e := &p.m.e
	mov_r64_m64(e, .RCX, .RBP, ptr_slot_disp)
	if dst_off != 0 {
		add_r64_imm32(e, .RCX, u32(dst_off))
	}
	if kind_of_store := types.kind_of(&p.m.program.types, type_id); kind_of_store == .Bit_Set {
		emit_store_bitset_to_mem(p, type_id, .RCX, 0)
		return
	}
	if is_aggregate_type(p, type_id) {
		emit_copy_bytes(e, types.size_of(&p.m.program.types, type_id))
		return
	}
	kind := types.kind_of(&p.m.program.types, type_id)
	if kind == .I128 || kind == .U128 {
		emit_endian_mem_swap(p, type_id)
		mov_m64_r64(e, .RCX, 0, .RAX)
		mov_m64_r64(e, .RCX, 8, .RDX)
	} else if is_int_scalar_kind(kind) {
		emit_endian_mem_swap(p, type_id)
		emit_store_rax_int_to_mem(e, kind, .RCX, 0)
	} else if is_float_kind(kind) {
		emit_store_typed_float(p, type_id, .RCX, 0)
	} else {
		mov_m64_r64(e, .RCX, 0, .RAX)
	}
}

@(private)
new_label :: proc(p: ^Proc_Builder) -> int {
	append(&p.labels, Label{})
	return len(p.labels) - 1
}

// record_label_cache merges the current value cache into `label`'s incoming
// state: a label's state is the intersection over every path that reaches it,
// so an entry is kept only while all paths agree on it.
@(private)
record_label_cache :: proc(p: ^Proc_Builder, label: int) {
	e := &p.m.e
	if !e.peep.enabled {
		return
	}
	l := &p.labels[label]
	if l.bound {
		return
	}
	if !l.cache_seen {
		l.cache_seen = true
		l.cache_used = e.peep.cache_used
		for i in 0 ..< l.cache_used {
			l.cache[i] = e.peep.cache[i]
		}
		return
	}
	j := 0
	for i in 0 ..< l.cache_used {
		ent := l.cache[i]
		for k in 0 ..< e.peep.cache_used {
			if e.peep.cache[k] == ent {
				l.cache[j] = ent
				j += 1
				break
			}
		}
	}
	l.cache_used = j
}

// label_cache_missing reports whether the current state lacks an entry the
// label's code was emitted for.
@(private)
label_cache_missing :: proc(p: ^Proc_Builder, label: int) -> bool {
	e := &p.m.e
	l := &p.labels[label]
	for i in 0 ..< l.installed_used {
		ent := l.installed[i]
		found := false
		for k in 0 ..< e.peep.cache_used {
			if e.peep.cache[k] == ent {
				found = true
				break
			}
		}
		if !found {
			return true
		}
	}
	return false
}

// restore_label_cache re-establishes a label's installed state at a backward
// jump, so the code after the label holds on the loop path too. Entries still
// live are kept; missing ones are reloaded from their frame slot - memory is
// authoritative for a slot while the entry is live, and a load is exactly what
// the target code would have done at its next use.
@(private)
restore_label_cache :: proc(p: ^Proc_Builder, label: int) {
	e := &p.m.e
	l := &p.labels[label]
	for i in 0 ..< l.installed_used {
		ent := l.installed[i]
		found := false
		for k in 0 ..< e.peep.cache_used {
			if e.peep.cache[k] == ent {
				found = true
				break
			}
		}
		if found {
			continue
		}
		if ent.bits >= 64 {
			mov_r64_m64(e, ent.reg, .RBP, ent.slot)
		} else {
			mov_r32_m32(e, ent.reg, .RBP, ent.slot)
		}
		e.peep.dbg_cache_restores += 1
	}
}

@(private)
bind_label :: proc(p: ^Proc_Builder, label: int) {
	e := &p.m.e
	p.labels[label].bound = true
	p.labels[label].offset = len(e.code)
	// Control can enter here from a jump, so the mov peephole's single-entry
	// chains (which assume straight-line fall-through) must not extend across
	// the label. The value cache instead merges the states of every incoming
	// path: an entry survives only when all of them agree on it.
	e.peep.valid = false
	e.peep.addr_valid = false
	e.peep.bool_valid = false
	if !e.peep.enabled {
		peep_cache_clear(e)
		return
	}
	l := &p.labels[label]
	if !l.cache_seen {
		// Only the fall-through reaches here. A later backward jump would
		// arrive with a cleared cache, so nothing may be assumed: drop it,
		// like the block-scoped cache did.
		peep_cache_clear(e)
		p.flow_unreachable = false
		return
	}
	if !p.flow_unreachable {
		j := 0
		for i in 0 ..< e.peep.cache_used {
			ent := e.peep.cache[i]
			for k in 0 ..< l.cache_used {
				if l.cache[k] == ent {
					e.peep.cache[j] = ent
					j += 1
					break
				}
			}
		}
		e.peep.cache_used = j
		e.peep.cache_next = 0
	} else {
		// The bytes before the label are unreachable (a jmp/ret precedes):
		// the incoming jumps are the only predecessors.
		for i in 0 ..< l.cache_used {
			e.peep.cache[i] = l.cache[i]
		}
		e.peep.cache_used = l.cache_used
		e.peep.cache_next = 0
	}
	// A later backward jump must arrive with this state: the code after the
	// label was emitted for it. restore_label_cache repairs the loop path.
	l.installed_used = 0
	for i in 0 ..< e.peep.cache_used {
		reg := e.peep.cache[i].reg
		if reg == .RSP || reg == .RBP {
			continue // never reload into the stack or frame pointer
		}
		l.installed[l.installed_used] = e.peep.cache[i]
		l.installed_used += 1
	}
	p.flow_unreachable = false
}

@(private)
emit_jmp :: proc(p: ^Proc_Builder, label: int) {
	if p.m.e.peep.enabled && p.labels[label].bound {
		restore_label_cache(p, label)
	}
	record_label_cache(p, label)
	off := jmp_rel32(&p.m.e)
	append(&p.jump_fixups, Jump_Fixup{disp_offset = off, label = label, kind = .Jmp})
	p.flow_unreachable = true
}

@(private)
emit_jcc :: proc(p: ^Proc_Builder, cond: Condition, label: int) {
	e := &p.m.e
	if e.peep.enabled && p.labels[label].bound && label_cache_missing(p, label) {
		// A backward branch whose target state is not reproduced: keep the
		// fall-through path untouched by branching over a repair block.
		saved: [PEEP_CACHE_N]Peep_Entry
		saved_used := e.peep.cache_used
		for i in 0 ..< saved_used {
			saved[i] = e.peep.cache[i]
		}
		over := new_label(p)
		inv := invert_condition(cond)
		off := jcc_rel32(e, inv)
		append(&p.jump_fixups, Jump_Fixup{disp_offset = off, label = over, kind = .Jcc, cond = inv})
		restore_label_cache(p, label)
		off2 := jmp_rel32(e)
		append(&p.jump_fixups, Jump_Fixup{disp_offset = off2, label = label, kind = .Jmp})
		// Bind `over` without the merge: the fall-through resumes with the
		// state saved before the branch.
		p.labels[over].bound = true
		p.labels[over].offset = len(e.code)
		e.peep.valid = false
		e.peep.addr_valid = false
		e.peep.bool_valid = false
		e.peep.cache_used = saved_used
		for i in 0 ..< saved_used {
			e.peep.cache[i] = saved[i]
		}
		return
	}
	off := jcc_rel32(e, cond)
	append(&p.jump_fixups, Jump_Fixup{disp_offset = off, label = label, kind = .Jcc, cond = cond})
	// The fall-through continues with the current state; the branch target
	// merges this state with its other predecessors when it is bound.
	record_label_cache(p, label)
}

// --- Jump relaxation --------------------------------------------------------
//
// Branches are emitted in their rel32 form because the target offset is not
// known while emitting. Once a procedure body is complete every label is
// bound, so a branch whose displacement fits in 8 bits can be re-encoded in
// its rel8 form (jmp: E9 rel32 -> EB rel8, 3 bytes shorter; jcc: 0F 8x rel32
// -> 7x rel8, 4 bytes shorter). Shortening a branch moves every later byte of
// the procedure, so every position recorded while emitting it (other
// branches, calls, relocations, helper offsets, deferred asm references) is
// re-based through one mapping.
//
// The decision is a fixpoint, and it is monotone: shortening a branch never
// increases the distance between another branch and its target (a branch
// between them sees its target come closer, one outside sees both ends move
// together), so a branch that fits once stays fitting. A branch is judged
// with its own short instruction length already in place, so its own
// shortening can only be enabled, never undone.

@(private)
Jump_Relax :: struct {
	start:   int, // first byte of the instruction in the original layout
	old_len: int, // 5 for jmp rel32, 6 for jcc rel32
	target:  int, // label offset in the original layout
	kind:    Jump_Kind,
	cond:    Condition,
	short:   bool,
	// The branch targets the instruction right after it: it is removed
	// entirely (the fall-through goes there anyway).
	removed: bool,
}

// Pos_Map translates an offset in a procedure's pre-relaxation layout to the
// final one: the bytes of a shortened branch past its opcode are removed.
@(private)
Pos_Map :: struct {
	cuts:    []int, // sorted starts of the shortened branches
	removed: []int, // removed[i] is the total removed by cuts[0..i]
}

@(private)
pos_map_pos :: proc(pm: Pos_Map, pos: int) -> int {
	lo, hi := 0, len(pm.cuts)
	for lo < hi {
		mid := (lo + hi) / 2
		if pm.cuts[mid] < pos {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == 0 {
		return pos
	}
	return pos - pm.removed[lo - 1]
}

@(private)
pos_map_build :: proc(shapes: []Jump_Relax, cuts: ^[dynamic]int, removed: ^[dynamic]int) -> Pos_Map {
	resize(cuts, 0)
	resize(removed, 0)
	total := 0
	for s in shapes {
		if s.removed {
			total += s.old_len
			append(cuts, s.start)
			append(removed, total)
			continue
		}
		if !s.short {
			continue
		}
		total += s.old_len - 2
		append(cuts, s.start)
		append(removed, total)
	}
	return Pos_Map{cuts = cuts[:], removed = removed[:]}
}

// relax_and_patch_jumps shortens every rel32 branch of the procedure just
// emitted into rel8 where the displacement fits, compacts the procedure text,
// re-bases the offsets recorded while emitting it and patches every branch and
// deferred asm reference to its final displacement.
@(private)
relax_and_patch_jumps :: proc(m: ^Module_Builder, pb: ^Proc_Builder, proc_start: int, lens_before: Emit_Lens, deep_eq_lo: int) {
	proc_end := len(m.e.code)
	pm: Pos_Map
	if len(pb.jump_fixups) > 0 {
		shapes := make([]Jump_Relax, len(pb.jump_fixups), context.temp_allocator)
		for fix, i in pb.jump_fixups {
			label := pb.labels[fix.label]
			assert(label.bound, "relax: unbound label")
			is_jmp := fix.kind == .Jmp
			shapes[i] = Jump_Relax{
				start = fix.disp_offset - (1 if is_jmp else 2),
				old_len = 5 if is_jmp else 6,
				target = label.offset,
				kind = fix.kind,
				cond = fix.cond,
				// A branch to the very next instruction: nothing between the
				// branch and its target can move, so this stays true through
				// every other shortening.
				removed = label.offset == fix.disp_offset + 4,
			}
		}

		// Fixpoint over the short/long decision.
		cuts := make([dynamic]int, context.temp_allocator)
		removed := make([dynamic]int, context.temp_allocator)
		changed := true
		for changed {
			changed = false
			probe := pos_map_build(shapes, &cuts, &removed)
			for &s in shapes {
				if s.short || s.removed {
					continue
				}
				// Displacement if this branch took its rel8 form. The probe
				// map does not contain it, so a forward target is still at
				// its pre-shortening offset: shortening the branch removes
				// old_len - 2 bytes before that target.
				disp := pos_map_pos(probe, s.target) - (pos_map_pos(probe, s.start) + 2)
				if s.target > s.start {
					disp -= s.old_len - 2
				}
				if disp >= -128 && disp <= 127 {
					s.short = true
					changed = true
				}
			}
		}
		pm = pos_map_build(shapes, &cuts, &removed)

		// Compact the procedure text: copy the unchanged stretches and write
		// each shortened branch in its rel8 form.
		span := proc_end - proc_start
		new_span := span - (pm.removed[len(pm.removed) - 1] if len(pm.removed) > 0 else 0)
		if len(pm.cuts) > 0 {
			src := m.e.code[proc_start:proc_end]
			buf := make([]u8, new_span, context.temp_allocator)
			si, di := 0, 0
			for s in shapes {
				if s.removed {
					n := s.start - proc_start - si
					copy(buf[di:di + n], src[si:si + n])
					si += n
					di += n
					si += s.old_len
					continue
				}
				if !s.short {
					continue
				}
				n := s.start - proc_start - si
				copy(buf[di:di + n], src[si:si + n])
				si += n
				di += n
				buf[di] = 0xEB if s.kind == .Jmp else 0x70 + u8(s.cond)
				disp := pos_map_pos(pm, s.target) - (pos_map_pos(pm, s.start) + 2)
				buf[di + 1] = u8(disp & 0xFF)
				di += 2
				si += s.old_len
			}
			copy(buf[di:], src[si:])
			resize(&m.e.code, proc_start)
			peep_cache_clear(&m.e)
			append(&m.e.code, ..buf)
		}

		// Patch every branch. The decision is final: assert the fixpoint.
		for s in shapes {
			if s.removed {
				continue
			}
			ns := pos_map_pos(pm, s.start)
			nt := pos_map_pos(pm, s.target)
			// Displacement the rel8 form would have in the final layout.
			disp := nt - (ns + 2)
			if !s.short && s.target > s.start {
				disp -= s.old_len - 2
			}
			if (disp >= -128 && disp <= 127) != s.short {
				panic(fmt.aprintf("relax: not a fixpoint: start %d target %d old_len %d short %v disp %d ns %d nt %d", s.start, s.target, s.old_len, s.short, disp, ns, nt))
			}
			disp = nt - (ns + (2 if s.short else s.old_len))
			if s.short {
				m.e.code[ns + 1] = u8(disp & 0xFF)
			} else {
				patch_u32(&m.e, ns + (1 if s.kind == .Jmp else 2), u32(i32(disp)))
			}
		}

		if m.dbg_jumps {
			for s in shapes {
				if s.kind == .Jmp {
					m.dbg_jmp_count += 1
					if s.short {
						m.dbg_jmp_short += 1
					}
				} else {
					m.dbg_jcc_count += 1
					if s.short {
						m.dbg_jcc_short += 1
					}
				}
			}
			m.dbg_jump_saved += span - new_span
		}
	}

	// Deferred asm references: template-internal targets shift with their
	// source, external ones (RIP-relative label references) do not.
	for f in pb.asm_fixups {
		sd := pos_map_pos(pm, f.disp_offset)
		st := pos_map_pos(pm, f.target)
		diff := st + int(f.addend) - (sd + 4)
		patch_u32(&m.e, sd, u32(i32(diff)))
	}

	// Re-base every position recorded while this procedure was emitted. With
	// no shortened branch the mapping is the identity, so nothing to do.
	if len(pm.cuts) > 0 {
		for &fix in m.call_fixups[lens_before.call_fixups:] {
			fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
		}
		for &fix in m.proc_value_fixups[lens_before.proc_value_fixups:] {
			fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
		}
		for &fix in m.helper_call_fixups[lens_before.helper_call_fixups:] {
			fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
		}
		for &fix in m.hasher_value_fixups[lens_before.hasher_value_fixups:] {
			fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
		}
		for &fix in m.memcmp_fixups[lens_before.memcmp_fixups:] {
			fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
		}
		for &fix in m.bounds_fixups[lens_before.bounds_fixups:] {
			fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
		}
		for &fix in m.deep_eq_pending[deep_eq_lo:] {
			fix.disp_offset = pos_map_pos(pm, fix.disp_offset)
		}
		for &rel in m.relocations[lens_before.relocations:] {
			rel.offset = u64(pos_map_pos(pm, int(rel.offset)))
		}
		rebase_text_map(&m.hasher_offsets, pm)
		rebase_text_map(&m.equal_offsets, pm)
		rebase_text_map(&m.map_info_offsets, pm)
		rebase_text_map(&m.map_cell_offsets, pm)
		rebase_text_map(&m.memcmp_offsets, pm)
		rebase_text_scalar(&m.hash_bytes_off, pm)
		rebase_text_scalar(&m.eq_bytes_off, pm)
		rebase_text_scalar(&m.hash_cstr_off, pm)
		rebase_text_scalar(&m.eq_cstr_off, pm)
		rebase_text_scalar(&m.hash_cstr16_off, pm)
		rebase_text_scalar(&m.eq_cstr16_off, pm)
		rebase_text_scalar(&m.tls_addr_off, pm)
	}
}

@(private)
rebase_text_map :: proc(offs: ^map[types.ID]int, pm: Pos_Map) {
	for _, &v in offs {
		if v < 0 {
			continue
		}
		v = pos_map_pos(pm, v)
	}
}

@(private)
rebase_text_scalar :: proc(off: ^int, pm: Pos_Map) {
	if off^ < 0 {
		return
	}
	off^ = pos_map_pos(pm, off^)
}

@(private)
push_rax :: proc(p: ^Proc_Builder) {
	push_r64(&p.m.e, .RAX)
	p.stack_depth += 8
}

@(private)
push_reg :: proc(p: ^Proc_Builder, reg: Reg) {
	push_r64(&p.m.e, reg)
	p.stack_depth += 8
}

@(private)
pop_reg :: proc(p: ^Proc_Builder, reg: Reg) {
	pop_r64(&p.m.e, reg)
	p.stack_depth -= 8
}

// outgoing_pre_reserved opens a call's stack-argument placement. When the
// procedure reserved an outgoing area in its frame (out_area) and RSP is still
// at that reservation (no #alloca ran, no nested fill), the arguments are
// addressed at [rsp + off] directly and no sub is emitted: the area is already
// there, sized by the largest call. Otherwise the area is made on the stack
// for this call only, padded so the call sees a 16-byte aligned RSP (the
// outstanding pushes of a staging sequence count against the alignment).
@(private)
outgoing_pre_reserved :: proc(p: ^Proc_Builder, stack_bytes: int) -> (pre: bool, total_stack: int) {
	total_stack = stack_bytes
	pre = p.out_area && !p.rsp_shifted && !p.out_filling && p.stack_depth == 0
	if pre {
		if total_stack > p.out_max {
			p.out_max = total_stack
		}
		return
	}
	if (p.stack_depth + total_stack) % 16 != 0 {
		total_stack += 8
	}
	if total_stack > 0 {
		sub_r64_imm32(&p.m.e, .RSP, u32(total_stack))
	}
	return
}

@(private)
outgoing_release :: proc(p: ^Proc_Builder, pre: bool, total_stack: int) {
	if total_stack > 0 && !pre {
		add_r64_imm32(&p.m.e, .RSP, u32(total_stack))
	}
}

@(private)
emit_epilogue :: proc(p: ^Proc_Builder) {
	if p.aligned_frame {
		mov_r64_m64(&p.m.e, .RSP, .RBP, -8)
		if p.rbx_save_offset > 0 {
			mov_r64_m64(&p.m.e, .RBX, .RBP, -i32(p.rbx_save_offset))
		}
	} else {
		// Restore the caller's R15 from its frame slot before dropping the
		// frame (robust against a dynamic #alloca stack).
		if p.arena_enabled {
			mov_r64_m64(&p.m.e, .R15, .RBP, -8)
		}
		if p.rbx_save_offset > 0 {
			mov_r64_m64(&p.m.e, .RBX, .RBP, -i32(p.rbx_save_offset))
		}
		leave(&p.m.e)
		ret(&p.m.e)
		p.flow_unreachable = true
		return
	}
	pop_r64(&p.m.e, .RBP)
	ret(&p.m.e)
	p.flow_unreachable = true
}

@(private)
Arg_Location_Kind :: enum { Register, Stack }
@(private)
Arg_Location :: struct {
	kind: Arg_Location_Kind,
	reg_start: int,
	words: int,
	stack_offset: int,
	size: int,
	float_reg: bool,
	// Per-eightbyte assignment for aggregate register arguments. Scalar float
	// arguments use float_reg/reg_start; integer, string, and slice words use
	// word_reg with word_is_float false.
	word_is_float: [2]bool,
	// Upper half of the same XMM register as the preceding word (SSEUP).
	word_high: [2]bool,
	word_reg: [2]int,
}
@(private)
Call_Layout :: struct {
	locations: []Arg_Location,
	stack_bytes: int,
	uses_sret: bool,
	uses_multi_out: bool,
	has_context: bool,
	context_reg: int,
}

@(private)
Eightbyte_Class :: enum u8 { None, Integer, SSE, SSEUP }

// SysV merge rule: INTEGER dominates SSE when fields of different classes share
// an eightbyte; SSEUP merges with SSE into SSE (the eightbyte holds float data
// in its low half). Our supported layouts never require MEMORY classification
// for <=16-byte aggregates.
@(private)
merge_eightbyte_class :: proc(existing, incoming: Eightbyte_Class) -> Eightbyte_Class {
	if existing == .None {
		return incoming
	}
	if incoming == .None || existing == incoming {
		return existing
	}
	if existing == .Integer || incoming == .Integer {
		return .Integer
	}
	return .SSE
}

@(private)
mark_eightbyte_class :: proc(classes: ^[2]Eightbyte_Class, offset: int, cls: Eightbyte_Class) {
	word := offset / 8
	if word < 0 || word >= len(classes) {
		return
	}
	classes[word] = merge_eightbyte_class(classes[word], cls)
}

// mark_eightbyte_span marks every eightbyte a value of `size` bytes at
// `offset` overlaps. A field that straddles an eightbyte boundary contributes
// its class to both (e.g. the high byte of an f64 at offset 1 is SSE).
@(private)
mark_eightbyte_span :: proc(classes: ^[2]Eightbyte_Class, offset: int, size: int, cls: Eightbyte_Class) {
	if size <= 0 {
		mark_eightbyte_class(classes, offset, cls)
		return
	}
	first := offset / 8
	last := (offset + size - 1) / 8
	for word in first ..= last {
		if word < 0 || word >= len(classes) {
			continue
		}
		classes[word] = merge_eightbyte_class(classes[word], cls)
	}
}

@(private)
classify_type_into :: proc(tt: ^types.Table, id: types.ID, base: int, classes: ^[2]Eightbyte_Class) {
	k := types.kind_of(tt, id)
	switch k {
	case .Struct:
		data := types.struct_data(tt, id)
		for f in data.fields {
			classify_type_into(tt, f.type, base + f.offset, classes)
		}
	case .Soa:
		data := types.struct_data(tt, id)
		for f in data.fields {
			classify_type_into(tt, f.type, base + f.offset, classes)
		}
		if types.info_of(tt, id).soa_kind == 2 || types.info_of(tt, id).soa_kind == 3 {
			mark_eightbyte_class(classes, base + types.soa_len_offset(tt, id), .Integer)
		}
		if types.info_of(tt, id).soa_kind == 3 {
			mark_eightbyte_class(classes, base + types.soa_cap_offset(tt, id), .Integer)
		}
	case .Dynamic:
		if types.info_of(tt, id).is_fixed_cap {
			info := types.info_of(tt, id)
			elem_size := types.size_of(tt, info.elem)
			if elem_size == 0 {
				return
			}
			for i in 0 ..< info.array_len {
				classify_type_into(tt, info.elem, base + i * elem_size, classes)
			}
		} else {
			mark_eightbyte_span(classes, base, types.size_of(tt, id), .Integer)
		}
	case .Array, .Matrix:
		info := types.info_of(tt, id)
		elem_size := types.size_of(tt, info.elem)
		if elem_size == 0 {
			return
		}
		for i in 0 ..< info.array_len {
			classify_type_into(tt, info.elem, base + i * elem_size, classes)
		}
	case .Union:
		{
			udata := types.union_data(tt, id)
			for variant in udata.variants {
				tmp_classes: [2]Eightbyte_Class
				classify_type_into(tt, variant, base, &tmp_classes)
				for w in 0 ..< 2 {
					cur := classes[w]
					merged := merge_eightbyte_class(cur, tmp_classes[w])
					classes[w] = merged
				}
			}
			if udata.tag_size > 0 {
				mark_eightbyte_span(classes, base + udata.tag_offset, udata.tag_size, .Integer)
			}
		}
	case .Quaternion64:
		// Four f16 components (8 bytes): mark every component's eightbyte so a
		// quaternion straddling an eightbyte boundary is classified fully.
		mark_eightbyte_span(classes, base, 8, .SSE)
	case .Quaternion128, .Quaternion256:
		mark_eightbyte_span(classes, base, 16, .SSE)
	case .Complex64:
		// Two f32 components: they can sit in different eightbytes.
		mark_eightbyte_span(classes, base, 8, .SSE)
	case .Complex128:
		mark_eightbyte_span(classes, base, 16, .SSE)
	case .Simd:
		{
			sz := types.size_of(tt, id)
			if sz < 8 {
				// 1/2/4-byte vectors travel in integer registers: clang
				// classifies them INTEGER, not SSE.
				mark_eightbyte_span(classes, base, sz, .Integer)
				return
			}
			words := (sz + 7) / 8
			if words > 2 {
				words = 2
			}
			if words < 1 {
				words = 1
			}
			// A vector's first eightbyte is SSE; every further eightbyte is
			// the upper half (SSEUP) of the same register.
			mark_eightbyte_class(classes, base, .SSE)
			for w in 1 ..< words {
				mark_eightbyte_class(classes, base + w * 8, .SSEUP)
			}
		}
	case .String, .Slice, .Any, .Soa_Pointer:
		mark_eightbyte_span(classes, base, types.size_of(tt, id), .Integer)
	case .F32, .F64, .F16:
		mark_eightbyte_span(classes, base, types.size_of(tt, id), .SSE)
	case .Int, .U8, .I8, .I16, .I32, .I64, .U16, .U32, .U64, .Bool, .CString, .Pointer, .Multi_Pointer, .Procedure, .Typeid, .Rawptr, .Bit_Set, .Context, .Map:
		mark_eightbyte_span(classes, base, types.size_of(tt, id), .Integer)
	case .I128, .U128:
		mark_eightbyte_span(classes, base, 16, .Integer)
	case .Invalid, .Void:
	}
}

// aggregate_has_unaligned_field reports whether any field inside an aggregate
// sits at an offset that is not a multiple of its natural alignment (the
// flattened absolute offset: a packed struct nested at offset 1 can still have
// all its own fields aligned). The SysV psABI classifies such an aggregate as
// MEMORY - passed on the stack and returned through a hidden pointer - and
// LLVM's classifier implements exactly that rule, so a C compiler disagrees
// with us otherwise (`struct #packed { a: i8, b: i32 }`).
// aggregate_has_unaligned_field and return_uses_memory are the shared SysV
// classification in src/types/abi.odin: the IR lowering must agree with this
// backend about which results travel through a hidden pointer.
@(private)
aggregate_has_unaligned_field :: proc(tt: ^types.Table, id: types.ID, base: int = 0, depth: int = 0) -> bool {
	return types.aggregate_has_unaligned_field(tt, id, base, depth)
}

@(private)
return_uses_memory :: proc(tt: ^types.Table, id: types.ID) -> bool {
	return types.return_uses_memory(tt, id)
}

// Classify a <=16-byte aggregate into one or two eightbytes. A NO_CLASS
// eightbyte (pure padding, e.g. `struct #align(16) { a: i8, b: i32 }`) stays
// None: it consumes no argument register.
@(private)
classify_aggregate :: proc(tt: ^types.Table, id: types.ID) -> ([2]Eightbyte_Class, int) {
	classes: [2]Eightbyte_Class
	size := types.size_of(tt, id)
	words := (size + 7) / 8
	if words < 1 {
		words = 1
	}
	if words > 2 {
		words = 2
	}
	classify_type_into(tt, id, 0, &classes)
	return classes, words
}

// C ABI view of a foreign procedure's multiple results. The official compiler
// models the results as a tuple laid out like a struct (natural alignment of
// each field) and lets the SysV classifier decide: up to two eightbytes come
// back in RAX/RDX (INTEGER) and XMM0/XMM1 (SSE), anything larger goes through a
// hidden result pointer in RDI.
@(private)
Foreign_Return_Layout :: struct {
	// Tuple field offsets, parallel to the procedure's returns.
	offsets: []int,
	size: int,
	classes: [2]Eightbyte_Class,
	words: int,
	uses_memory: bool,
}

@(private)
foreign_return_layout :: proc(tt: ^types.Table, returns: []checked.Return_Info) -> Foreign_Return_Layout {
	fl := Foreign_Return_Layout{}
	fl.offsets = make([]int, len(returns))
	off := 0
	max_align := 1
	for ret, i in returns {
		a := types.align_of(tt, ret.type)
		if a < 1 {
			a = 1
		}
		off = align_up_int(off, a)
		fl.offsets[i] = off
		off += types.size_of(tt, ret.type)
		if a > max_align {
			max_align = a
		}
	}
	fl.size = align_up_int(off, max_align)
	fl.words = (fl.size + 7) / 8
	if fl.words < 1 {
		fl.words = 1
	}
	if fl.words > 2 {
		fl.words = 2
	}
	fl.uses_memory = fl.size > 16
	for ret, i in returns {
		if aggregate_has_unaligned_field(tt, ret.type, fl.offsets[i]) {
			fl.uses_memory = true
		}
	}
	if !fl.uses_memory {
		for ret, i in returns {
			classify_type_into(tt, ret.type, fl.offsets[i], &fl.classes)
		}
	}
	return fl
}

// stack_arg_off is the offset of the next stack-passed argument: the SysV
// argument area aligns each argument to its natural alignment (at least 8), so
// a 16-byte __int128 aggregate lands on 16 and an over-aligned struct or a
// 64-byte vector on 64. The C compiler lays the area out exactly this way.
@(private)
stack_arg_off :: proc(tt: ^types.Table, id: types.ID, stack_bytes: int) -> int {
	align := types.align_of(tt, id)
	if align < 8 {
		align = 8
	}
	return align_up_int(stack_bytes, align)
}

// Abi_Word is one eightbyte's register assignment inside an aggregate.
// `reg` is the index within its bank (integer or SSE); `high` marks the upper
// half of the same XMM register as the preceding word (SSEUP).
@(private)
Abi_Word :: struct {
	is_float: bool,
	high: bool,
	reg: int,
}

// map_aggregate_words assigns each eightbyte of a classified aggregate to its
// register bank slot following the SysV SSEUP rule: the upper eightbyte of a
// vector shares the XMM register of the lower one, unless no SSE register was
// used yet (then it starts a new one). Returns the per-word map and how many
// integer / SSE registers the aggregate consumes.
@(private)
map_aggregate_words :: proc(classes: [2]Eightbyte_Class, words: int) -> (out: [2]Abi_Word, int_regs: int, sse_regs: int) {
	last_sse := -1
	for w in 0 ..< words {
		o := Abi_Word{reg = -1}
		switch classes[w] {
		case .SSE:
			o.is_float = true
			o.reg = sse_regs
			last_sse = sse_regs
			sse_regs += 1
		case .SSEUP:
			o.is_float = true
			if last_sse >= 0 {
				o.reg = last_sse
				o.high = true
			} else {
				o.reg = sse_regs
				last_sse = sse_regs
				sse_regs += 1
			}
		case .Integer:
			o.reg = int_regs
			int_regs += 1
			last_sse = -1
		case .None:
		}
		out[w] = o
	}
	return
}

// SysV AMD64 argument classification. Scalar integers and strings/slices use
// the integer register bank; scalar floats use XMM0-XMM7; <=16-byte aggregates
// classify each eightbyte into the integer or SSE bank. If all needed registers
// are available the whole aggregate is assigned registers, otherwise it is
// passed entirely on the stack. Larger aggregates always go on the stack. A
// large aggregate return consumes the first integer register as a hidden result
// pointer.
@(private)
classify_arguments :: proc(tt: ^types.Table, return_type: types.ID, multi_return: bool, arg_types: []types.ID, has_context: bool = false, is_foreign: bool = false, force_sret: bool = false) -> Call_Layout {
	locations := make([]Arg_Location, len(arg_types))
	reg_used := 0
	xmm_used := 0
	uses_sret := force_sret || (!multi_return && return_uses_memory(tt, return_type))
	if multi_return || uses_sret {
		reg_used = 1
	}
	context_reg := -1
	if has_context {
		context_reg = reg_used
		reg_used += 1
	}
	stack_bytes := 0
	for id, i in arg_types {
		k := types.kind_of(tt, id)
		size := types.size_of(tt, id)
		if k == .String || k == .Slice || k == .Any || k == .Soa_Pointer || k == .I128 || k == .U128 || bitset_is_pair(tt, id) {
			if reg_used + 2 <= len(ARG_REGS) {
				loc := Arg_Location{kind = .Register, reg_start = reg_used, words = 2, size = 16}
				loc.word_reg[0] = reg_used
				loc.word_reg[1] = reg_used + 1
				locations[i] = loc
				reg_used += 2
			} else {
				off := stack_arg_off(tt, id, stack_bytes)
				locations[i] = Arg_Location{kind = .Stack, stack_offset = off, words = 2, size = 16}
				stack_bytes = off + 16
			}
		} else if k == .Struct || k == .Array || k == .Union || k == .Complex64 || k == .Complex128 || k == .Simd || k == .Dynamic || k == .Map || k == .Quaternion64 || k == .Quaternion128 || k == .Quaternion256 || k == .Soa || k == .Matrix {
			// An aggregate with an unaligned field is MEMORY class (SysV).
			if size > 16 || aggregate_has_unaligned_field(tt, id) {
				off := stack_arg_off(tt, id, stack_bytes)
				locations[i] = Arg_Location{kind = .Stack, stack_offset = off, words = (size + 7) / 8, size = size}
				stack_bytes = off + align_up_int(size, 8)
			} else {
				classes, words := classify_aggregate(tt, id)
				words_map, int_words, sse_words := map_aggregate_words(classes, words)
				if reg_used + int_words <= len(ARG_REGS) && xmm_used + sse_words <= 8 {
					loc := Arg_Location{kind = .Register, words = words, size = size}
					for w in 0 ..< words {
						wm := words_map[w]
						if wm.reg < 0 {
							// Padding: consumes no register.
							loc.word_reg[w] = -1
						} else if wm.is_float {
							loc.word_is_float[w] = true
							loc.word_high[w] = wm.high
							loc.word_reg[w] = xmm_used + wm.reg
						} else {
							loc.word_reg[w] = reg_used + wm.reg
						}
					}
					xmm_used += sse_words
					reg_used += int_words
					locations[i] = loc
				} else {
					off := stack_arg_off(tt, id, stack_bytes)
					locations[i] = Arg_Location{kind = .Stack, stack_offset = off, words = words, size = size}
					stack_bytes = off + align_up_int(size, 8)
				}
			}
		} else if k == .Bit_Set && size > 16 {
			off := stack_arg_off(tt, id, stack_bytes)
			locations[i] = Arg_Location{kind = .Stack, stack_offset = off, words = (size + 7) / 8, size = size}
			stack_bytes = off + align_up_int(size, 8)
		} else if k == .F32 || k == .F64 || k == .F16 {
			if xmm_used < 8 {
				locations[i] = Arg_Location{kind = .Register, reg_start = xmm_used, words = 1, size = size, float_reg = true}
				xmm_used += 1
			} else {
				off := stack_arg_off(tt, id, stack_bytes)
				locations[i] = Arg_Location{kind = .Stack, stack_offset = off, words = 1, size = 8}
				stack_bytes = off + 8
			}
		} else {
			if reg_used < len(ARG_REGS) {
				loc := Arg_Location{kind = .Register, reg_start = reg_used, words = 1, size = size}
				loc.word_reg[0] = reg_used
				locations[i] = loc
				reg_used += 1
			} else {
				off := stack_arg_off(tt, id, stack_bytes)
				locations[i] = Arg_Location{kind = .Stack, stack_offset = off, words = 1, size = 8}
				stack_bytes = off + 8
			}
		}
	}
	return Call_Layout{locations = locations, stack_bytes = stack_bytes, uses_sret = uses_sret, uses_multi_out = multi_return, has_context = has_context, context_reg = context_reg}
}

@(private)
emit_copy_rbp_to_rbp :: proc(e: ^Emitter, src_disp, dst_disp: i32, size: int) {
	if size >= 48 {
		push_r64(e, .RSI)
		push_r64(e, .RDI)
		push_r64(e, .RCX)
		lea_r64_m64(e, .RSI, .RBP, src_disp)
		lea_r64_m64(e, .RDI, .RBP, dst_disp)
		mov_r32_imm32(e, .RCX, u32(size))
		peep_cache_clear(e)
		append(&e.code, 0xF3, 0xA4) // rep movsb
		pop_r64(e, .RCX)
		pop_r64(e, .RDI)
		pop_r64(e, .RSI)
		return
	}
	off := 0
	for off + 16 <= size {
		movups_xmm_m128(e, .XMM6, .RBP, src_disp + i32(off))
		movups_m128_xmm(e, .RBP, dst_disp + i32(off), .XMM6)
		off += 16
	}
	for off + 8 <= size {
		mov_r64_m64(e, .R8, .RBP, src_disp + i32(off))
		mov_m64_r64(e, .RBP, dst_disp + i32(off), .R8)
		off += 8
	}
	for off < size {
		movzx_r32_m8(e, .R8, .RBP, src_disp + i32(off))
		mov_m8_r64(e, .RBP, dst_disp + i32(off), .R8)
		off += 1
	}
}

@(private)
emit_copy_rbp_to_rsp :: proc(e: ^Emitter, src_disp, rsp_disp: i32, size: int) {
	// This runs while the outgoing stack area is being filled, before any
	// argument register is loaded (emit_call loads them afterwards), so
	// RSI/RDI/RCX are free scratch and need no saving.
	if size >= 48 {
		lea_r64_m64(e, .RSI, .RBP, src_disp)
		lea_r64_m64(e, .RDI, .RSP, rsp_disp)
		mov_r32_imm32(e, .RCX, u32(size))
		peep_cache_clear(e)
		append(&e.code, 0xF3, 0xA4) // rep movsb
		return
	}
	off := 0
	for off + 16 <= size {
		movups_xmm_m128(e, .XMM6, .RBP, src_disp + i32(off))
		movups_m128_xmm(e, .RSP, rsp_disp + i32(off), .XMM6)
		off += 16
	}
	for off + 8 <= size {
		mov_r64_m64(e, .R8, .RBP, src_disp + i32(off))
		mov_m64_r64(e, .RSP, rsp_disp + i32(off), .R8)
		off += 8
	}
	for off < size {
		movzx_r32_m8(e, .R8, .RBP, src_disp + i32(off))
		mov_m8_r64(e, .RSP, rsp_disp + i32(off), .R8)
		off += 1
	}
}

@(private)
is_libm_llvm_intrinsic :: proc(name: string) -> bool {
	if len(name) <= 5 || name[:5] != "llvm." {
		return false
	}
	base := name[5:]
	dot := -1
	for i in 0 ..< len(base) {
		if base[i] == '.' {
			dot = i
		}
	}
	if dot > 0 {
		base = base[:dot]
	}
	switch base {
	case "sin", "cos", "pow", "fmuladd", "exp", "fabs", "floor", "ceil", "trunc", "round", "roundeven", "log", "log2", "log10", "exp2", "exp10", "sinh", "cosh", "tanh", "atan", "atan2", "asin", "acos", "sqrt", "fma":
		return true
	}
	return false
}

@(private)
is_stub_runtime_foreign :: proc(pr: ^checked.Procedure) -> bool {
	if !pr.is_foreign {
		return false
	}
	if len(pr.foreign_link_name) >= 3 && pr.foreign_link_name[:3] == "__$" {
		return true
	}
	if len(pr.foreign_link_name) >= 5 && pr.foreign_link_name[:5] == "llvm." {
		return !is_libm_llvm_intrinsic(pr.foreign_link_name)
	}
	for suffix in ([2]string{"_cleanup_runtime", "_startup_runtime"}) {
		if len(pr.name) >= len(suffix) && pr.name[len(pr.name)-len(suffix):] == suffix {
			return true
		}
	}
	return false
}

// inline_lowered_stub reports whether the call emitter lowers this stub
// builtin inline after argument staging (see emit_cpuid_call and
// emit_xgetbv_call). The lowering reads its arguments back from the staged
// frame slots, so their staging must never use the machine stack or defer
// the loads into argument registers.
@(private)
inline_lowered_stub :: proc(pr: ^checked.Procedure) -> bool {
	if pr == nil {
		return false
	}
	return pr.name == "__builtin$x86_cpuid" || pr.name == "__builtin$x86_xgetbv"
}

@(private)
foreign_symbol_name :: proc(name: string) -> string {
	if len(name) > 5 && name[:5] == "llvm." {
		rest := name[5:]
		dot := -1
		for i in 0 ..< len(rest) {
			if rest[i] == '.' {
				dot = i
			}
		}
		base := rest
		suffix := ""
		if dot >= 0 {
			base = rest[:dot]
			suffix = rest[dot+1:]
		}
		if base == "fmuladd" {
			base = "fma"
		}
		buf := make([dynamic]u8, 0, len(base) + 8)
		for i in 0 ..< len(base) {
			append(&buf, base[i])
		}
		if suffix == "f32" || suffix == "f16" {
			append(&buf, 'f')
		}
		return string(buf[:])
	}
	return name
}

// Multi-return slot offsets (eax, ebx, ecx, edx order) for a cpuid result
// buffer, shared by the emitter and the feature mask.
@(private)
cpuid_result_offsets :: proc(tt: ^types.Table) -> [4]int {
	cursor := 0
	offsets: [4]int
	for i in 0 ..< 4 {
		offsets[i] = return_slot_offset(tt, types.U32, &cursor)
	}
	return offsets
}

// x86_cpuid is a compiler builtin: the sema stub proc exists only so calls
// type-check, and this lowers them to the actual instruction. The two u32
// arguments are the leaf and subleaf; the four u32 results go to the
// multi-return buffer.
@(private)
emit_cpuid_call :: proc(p: ^Proc_Builder, stage_offsets: []int, ret_off: int) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	mov_r32_m32(e, .RAX, .RBP, -i32(stage_offsets[0]))
	mov_r32_m32(e, .RCX, .RBP, -i32(stage_offsets[1]))
	// Keep the leaf/subleaf for the feature filter: cpuid overwrites both.
	mov_r32_r32(e, .R8, .RAX)
	mov_r32_r32(e, .R9, .RCX)
	push_r64(e, .RBX)
	cpuid(e)
	emit_cpuid_feature_filter(p)
	offsets := cpuid_result_offsets(tt)
	mov_m32_r64(e, .RBP, -i32(ret_off) + i32(offsets[0]), .RAX)
	mov_m32_r64(e, .RBP, -i32(ret_off) + i32(offsets[1]), .RBX)
	mov_m32_r64(e, .RBP, -i32(ret_off) + i32(offsets[2]), .RCX)
	mov_m32_r64(e, .RBP, -i32(ret_off) + i32(offsets[3]), .RDX)
	pop_r64(e, .RBX)
	return ret_off
}

// x86_xgetbv: ecx selects the state component, results are eax and edx.
@(private)
emit_xgetbv_call :: proc(p: ^Proc_Builder, stage_offsets: []int, ret_off: int) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	mov_r32_m32(e, .RCX, .RBP, -i32(stage_offsets[0]))
	xgetbv(e)
	cursor := 0
	off_eax := return_slot_offset(tt, types.U32, &cursor)
	off_edx := return_slot_offset(tt, types.U32, &cursor)
	mov_m32_r64(e, .RBP, -i32(ret_off) + i32(off_eax), .RAX)
	mov_m32_r64(e, .RBP, -i32(ret_off) + i32(off_edx), .RDX)
	return ret_off
}

// push_pair_ok reports whether a 2-word argument can be staged with two
// pushes: both words in general-purpose registers and no floating word.
@(private)
push_pair_ok :: proc(loc: Arg_Location) -> bool {
	return loc.kind == .Register && !loc.float_reg && loc.words == 2 &&
		!loc.word_is_float[0] && !loc.word_is_float[1] &&
		loc.word_reg[0] >= 0 && loc.word_reg[1] >= 0
}

// expr_contains_alloca reports whether evaluating `e` can move RSP without
// restoring it (an inline #alloca): such a call must not stage arguments on
// the machine stack (the pops would read below the alloca'd block).
@(private)
expr_contains_alloca :: proc(e: ^checked.Expr) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Alloca {
		return true
	}
	if expr_contains_alloca(e.left) || expr_contains_alloca(e.right) || expr_contains_alloca(e.low) || expr_contains_alloca(e.high) {
		return true
	}
	for a in e.args {
		if expr_contains_alloca(a) {
			return true
		}
	}
	return false
}

// stmt_contains_alloca walks every child of a statement tree (all Expr child
// pointers are left/right/low/high/args, see the checked.Expr definition) so a
// procedure can decide up front whether RSP may move mid-body. A #alloca in a
// loop makes even calls emitted before it unsafe: they can execute after it.
@(private)
stmt_contains_alloca :: proc(s: ^checked.Stmt) -> bool {
	if s == nil {
		return false
	}
	if expr_contains_alloca(s.lhs) || expr_contains_alloca(s.expr) || expr_contains_alloca(s.cond) || expr_contains_alloca(s.switch_base) {
		return true
	}
	for x in s.lhs_list {
		if expr_contains_alloca(x) {
			return true
		}
	}
	for x in s.exprs {
		if expr_contains_alloca(x) {
			return true
		}
	}
	for c in s.cases {
		for v in c.values {
			if expr_contains_alloca(v) {
				return true
			}
		}
		for b in c.body {
			if stmt_contains_alloca(b) {
				return true
			}
		}
	}
	for b in s.body {
		if stmt_contains_alloca(b) {
			return true
		}
	}
	for b in s.else_body {
		if stmt_contains_alloca(b) {
			return true
		}
	}
	if stmt_contains_alloca(s.init) || stmt_contains_alloca(s.post) {
		return true
	}
	return false
}

emit_call :: proc(p: ^Proc_Builder, call_expr: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	// Temps allocated while lowering a call are dead once it returns - except
	// when the call's result is an aggregate staged in a frame buffer that the
	// caller goes on reading (aggregate/sret/multi-out returns), which is
	// excluded below. Buffers cached for later (multi_results) and deferred
	// call arguments are pinned at their allocation sites.
	arena_release := false
	arena_mark := 0
	if p.arena_enabled && p.arena_depth > 0 {
		arena_mark = p.arena_nallocs
		arena_release = true
		defer if arena_release {
			arena_release_stmt(p, arena_mark)
		}
	}
	callee := call_expr.callee
	args := call_expr.args
	is_indirect := callee < 0
	callee_proc: ^checked.Procedure = nil
	ret_type := types.VOID
	callee_is_variadic := false
	callee_param_count := 0
	callee_multi := false
	callee_has_context := false
	callee_is_foreign := false
	// A foreign procedure value keeps its C variadic tail flat (the checker
	// does not pack it, unlike an Odin `..T` one): it needs AL too.
	callee_variadic_flat := false
	foreign_multi := false
	foreign_layout: Foreign_Return_Layout
	llvm_f16_wrap := false
	indirect_returns := make([dynamic]checked.Return_Info, 0, 0)
	defer delete(indirect_returns)
	if is_indirect {
		pd := types.proc_data(tt, call_expr.left.type)
		callee_is_variadic = pd.is_variadic
		callee_variadic_flat = pd.is_variadic && pd.variadic_index < 0
		callee_has_context = !pd.is_contextless
		callee_param_count = len(pd.params)
		callee_multi = len(pd.returns) > 1
		if len(pd.returns) == 1 {
			ret_type = pd.returns[0]
		}
		for rt in pd.returns {
			append(&indirect_returns, checked.Return_Info{type = rt, local = -1})
		}
	} else {
		callee_proc = &p.m.program.procs[callee]
		ret_type = callee_proc.return_type
		callee_is_variadic = callee_proc.is_variadic
		callee_has_context = callee_proc.has_context
		callee_is_foreign = callee_proc.is_foreign && !is_stub_runtime_foreign(callee_proc)
		if callee_is_foreign && len(callee_proc.foreign_link_name) > 4 && callee_proc.foreign_link_name[:5] == "llvm." && callee_proc.foreign_link_name[len(callee_proc.foreign_link_name)-4:] == ".f16" {
			llvm_f16_wrap = true
		}
		callee_param_count = callee_proc.param_count
		callee_multi = len(callee_proc.returns) > 1
		foreign_multi = callee_is_foreign && callee_multi
	}
	if foreign_multi {
		foreign_layout = foreign_return_layout(tt, callee_proc.returns[:])
	}
	// Proc-scope defer: block-scope defer would free the offsets before use.
	defer if foreign_multi {
		delete(foreign_layout.offsets)
	}

	if callee_proc != nil && callee_proc.name == "__builtin$read_cycle_counter" {
		peep_kill_pair(e, .RAX, .RDX)
		append(&e.code, 0x0F, 0x31) // rdtsc -> edx:eax
		mov_r64_r64(e, .RCX, .RDX)
		shl_r64_imm8(e, .RCX, 32)
		or_r64_r64(e, .RAX, .RCX)
		return 0
	}
	if callee_proc != nil && callee_proc.name == "__builtin$debug_trap" {
		peep_cache_clear(e)
		append(&e.code, 0xCC) // int3: the reference's debug trap
		return 0
	}
	if callee_proc != nil && (callee_proc.name == "__builtin$stack_pointer" || callee_proc.name == "__builtin$frame_address" || callee_proc.name == "__builtin$return_address" || callee_proc.name == "__builtin$address_of_return_address") {
		level := int(call_expr.int_value)
		if call_expr.or_index == 0 {
			mov_r64_r64(e, .RAX, .RSP)
		} else {
			mov_r64_r64(e, .RAX, .RBP)
			for _ in 0 ..< level {
				mov_r64_m64(e, .RAX, .RAX, 0)
			}
			if call_expr.or_index == 2 {
				mov_r64_m64(e, .RAX, .RAX, 8)
			} else if call_expr.or_index == 3 {
				add_r64_imm32(e, .RAX, 8)
			}
		}
		return 0
	}
	if callee_proc != nil && callee_proc.name == "__builtin$c_va_start" {
		emit_c_va_start(p, call_expr)
		return 0
	}
	if callee_proc != nil && callee_proc.name == "__builtin$c_va_copy" {
		emit_c_va_copy(p, call_expr)
		return 0
	}
	if callee_proc != nil && callee_proc.name == "__builtin$c_va_arg" {
		emit_c_va_arg(p, call_expr)
		return 0
	}
	if callee_proc != nil && callee_proc.name == "__builtin$c_va_end" {
		return 0
	}

	arg_types := make([]types.ID, len(args))
	defer delete(arg_types)
	// C variadic default promotion: extra f32 variadic arguments are passed as f64.
	promoted_f32 := make([]bool, len(args))
	defer delete(promoted_f32)
	for arg, i in args {
		if callee_is_variadic && i >= callee_param_count && types.kind_of(tt, arg.type) == .F32 {
			promoted_f32[i] = true
			arg_types[i] = types.F64
		} else if llvm_f16_wrap && types.kind_of(tt, arg.type) == .F16 {
			arg_types[i] = types.F32
		} else {
			arg_types[i] = arg.type
		}
	}
	layout := classify_arguments(tt, ret_type, callee_multi && !foreign_multi, arg_types, callee_has_context, callee_is_foreign, foreign_multi && foreign_layout.uses_memory)
	defer delete(layout.locations)
	// Scalar GP arguments are staged with push/pop instead of frame temps:
	// `push rax` is one byte where a temp costs a store plus a reload. When
	// the callee also gets stack-passed arguments, the area is placed before
	// the pops (see below), since the placement's scratch registers overlap
	// the argument registers. Unavailable when the callee's staged inputs are
	// kept for a deferred call, and when an argument can move RSP (#alloca).
	push_stage := true
	if push_stage && callee_proc != nil {
		if callee_proc.deferred_kind != .None || callee_proc.is_asm {
			push_stage = false
		}
		// Stub-runtime builtins are lowered inline from the staged offsets.
		if callee_proc.is_foreign && is_stub_runtime_foreign(callee_proc) {
			push_stage = false
		}
		// cpuid/xgetbv are lowered after staging and read their arguments
		// back from the staged frame slots: they must be staged there.
		if inline_lowered_stub(callee_proc) {
			push_stage = false
		}
	}
	if push_stage {
		for arg in args {
			if expr_contains_alloca(arg) {
				push_stage = false
				break
			}
		}
	}
	if arena_release {
		// The caller reads an aggregate result out of the frame after the
		// call returns: keep everything in that case.
		if layout.uses_multi_out || layout.uses_sret || foreign_multi || is_aggregate_type(p, ret_type) {
			arena_release = false
		}
	}

	ret_temp_off := 0
	c_ret_off := 0
	if layout.uses_multi_out {
		if is_indirect {
			ret_temp_off = alloc_temp_aligned(p, return_buffer_size(tt, indirect_returns[:]), returns_max_align(tt, indirect_returns[:]))
		} else {
			ret_temp_off = alloc_temp_aligned(p, return_buffer_size(tt, callee_proc.returns[:]), returns_max_align(tt, callee_proc.returns[:]))
		}
	} else if foreign_multi {
		// The internal result buffer keeps its own slot layout; the C ABI
		// result (registers or hidden pointer memory) is staged separately
		// and scattered into it after the call.
		ret_temp_off = alloc_temp(p, return_buffer_size(tt, callee_proc.returns[:]))
		c_ret_off = alloc_temp(p, max(foreign_layout.size, 8))
	} else if layout.uses_sret {
		ret_temp_off = alloc_temp_type(p, ret_type)
	}

	target_temp_off := 0
	if is_indirect {
		// Evaluate and save the callee expression first; argument evaluation
		// may clobber registers.
		target_temp_off = alloc_temp(p, 8)
		emit_expr(p, call_expr.left)
		mov_m64_r64(e, .RBP, -i32(target_temp_off), .RAX)
	}

	// Evaluate all arguments left-to-right and stage each value in the frame.
	// Named arguments may have reordered the slots (arg_order is indexed by
	// source position): evaluate them in source order, defaults last.
	stage_offsets := make([]int, len(args))
	defer delete(stage_offsets)
	pushed_arg := make([]bool, len(args))
	defer delete(pushed_arg)
	pushed_regs := make([dynamic]Reg, 0, len(args))
	defer delete(pushed_regs)
	// One-word GP arguments that are simple leaves: loaded straight into their
	// argument register after the staging pops instead of mov+push+pop.
	simple_args := make([dynamic]Simple_Arg, 0, len(args))
	defer delete(simple_args)
	eval_slots := make([dynamic]int, 0, len(args))
	defer delete(eval_slots)
	if call_expr.arg_order != nil {
		covered_es := make([]bool, len(args))
		defer delete(covered_es)
		for slot_es in call_expr.arg_order {
			if slot_es >= 0 && slot_es < len(args) && !covered_es[slot_es] {
				append(&eval_slots, slot_es)
				covered_es[slot_es] = true
			}
		}
		for i_es in 0 ..< len(args) {
			if !covered_es[i_es] {
				append(&eval_slots, i_es)
			}
		}
	} else {
		for i_es in 0 ..< len(args) {
			append(&eval_slots, i_es)
		}
	}
	// A one-word GP argument that is a simple leaf can be loaded straight into
	// its argument register after the staged pops: no mov+push+pop. That is
	// only sound when no later-evaluated argument can have a side effect
	// (a call could change the leaf's storage before the deferred load).
	simple_slot := make([]bool, len(args))
	defer delete(simple_slot)
	if push_stage {
		for si in 0 ..< len(args) {
			arg_s := args[si]
			if promoted_f32[si] || arg_s.kind == .Multi_Result {
				continue
			}
			spread_here := false
			for later_sp in args[si+1:] {
				if later_sp.kind == .Multi_Result && later_sp.left == arg_s {
					spread_here = true
					break
				}
			}
			if spread_here {
				continue
			}
			loc_s := layout.locations[si]
			if !(loc_s.kind == .Register && !loc_s.float_reg && loc_s.words == 1 && !loc_s.word_is_float[0] && loc_s.word_reg[0] >= 0) {
				continue
			}
			if simple_operand_supported(p, arg_s) {
				simple_slot[si] = true
			}
		}
	}
	tail_simple := make([]bool, len(eval_slots))
	defer delete(tail_simple)
	{
		all_simple := true
		for k := len(eval_slots) - 1; k >= 0; k -= 1 {
			if !simple_slot[eval_slots[k]] {
				all_simple = false
			}
			tail_simple[k] = all_simple
		}
	}
	slot_ordinal := 0
	for i in eval_slots {
		arg := args[i]
		arg_kind := types.kind_of(tt, arg.type)
		size := types.size_of(tt, arg.type)
		spread_call_sp: ^checked.Expr = nil
		spread_idx_sp := 0
		if arg.kind == .Multi_Result {
			spread_call_sp = arg.left
			spread_idx_sp = arg.or_index
		} else {
			for later_sp in args[i+1:] {
				if later_sp.kind == .Multi_Result && later_sp.left == arg {
					spread_call_sp = arg
					break
				}
			}
		}
		// A one-word GP argument that is a simple leaf is loaded straight into
		// its argument register after the staged pops: no mov+push+pop.
		simple_reg := Reg(0)
		defer_simple := false
		if simple_slot[i] && tail_simple[slot_ordinal] {
			defer_simple = true
			simple_reg = ARG_REGS[layout.locations[i].word_reg[0]]
		}
		slot_ordinal += 1
		if defer_simple {
			pushed_arg[i] = true
			append(&simple_args, Simple_Arg{expr = arg, reg = simple_reg})
			continue
		}
		if spread_call_sp != nil {
			emit_multi_result_slot(p, spread_call_sp, spread_idx_sp)
		} else {
			emit_expr(p, arg)
		}
		if promoted_f32[i] {
			temp := alloc_temp(p, 8)
			stage_offsets[i] = temp
			cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			movsd_m64_xmm(e, .RBP, -i32(temp), .XMM0)
		} else if arg_kind == .String || arg_kind == .Slice || arg_kind == .Any || arg_kind == .Soa_Pointer {
			if push_stage && push_pair_ok(layout.locations[i]) {
				// RAX addresses the 16-byte header {ptr, len}: push it
				// straight from memory (len first, so the pops deliver ptr
				// then len to their registers).
				push_m64(e, .RAX, 8)
				push_m64(e, .RAX, 0)
				p.stack_depth += 16
				pushed_arg[i] = true
				append(&pushed_regs, ARG_REGS[layout.locations[i].word_reg[1]])
				append(&pushed_regs, ARG_REGS[layout.locations[i].word_reg[0]])
				continue
			}
			temp := alloc_temp(p, 16)
			stage_offsets[i] = temp
			// RAX addresses the 16-byte header: copy it with one XMM pair
			// instead of two GPR load/store pairs through an address temp.
			movups_xmm_m128(e, .XMM6, .RAX, 0)
			movups_m128_xmm(e, .RBP, -i32(temp), .XMM6)
		} else if arg_kind == .I128 || arg_kind == .U128 || bitset_is_pair(tt, arg.type) {
			if push_stage && push_pair_ok(layout.locations[i]) {
				push_reg(p, .RDX)
				push_reg(p, .RAX)
				pushed_arg[i] = true
				append(&pushed_regs, ARG_REGS[layout.locations[i].word_reg[1]])
				append(&pushed_regs, ARG_REGS[layout.locations[i].word_reg[0]])
				continue
			}
			temp := alloc_temp(p, 16)
			stage_offsets[i] = temp
			mov_m64_r64(e, .RBP, -i32(temp), .RAX)
			mov_m64_r64(e, .RBP, -i32(temp) + 8, .RDX)
		} else if llvm_f16_wrap && arg_kind == .F16 {
			temp := alloc_temp(p, 8)
			stage_offsets[i] = temp
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
			movss_m32_xmm(e, .RBP, -i32(temp), .XMM0)
		} else if arg_kind == .F32 || arg_kind == .F64 {
			temp := alloc_temp(p, 8)
			stage_offsets[i] = temp
			if arg_kind == .F32 {
				movss_m32_xmm(e, .RBP, -i32(temp), .XMM0)
			} else {
				movsd_m64_xmm(e, .RBP, -i32(temp), .XMM0)
			}
		} else if arg_kind == .Struct || arg_kind == .Array || arg_kind == .Union || arg_kind == .Complex64 || arg_kind == .Complex128 || arg_kind == .Simd || arg_kind == .Dynamic || arg_kind == .Map || arg_kind == .Quaternion64 || arg_kind == .Quaternion128 || arg_kind == .Quaternion256 || arg_kind == .Soa || arg_kind == .Matrix || (arg_kind == .Bit_Set && size > 16) {
			temp := alloc_temp_aligned(p, size, types.align_of(tt, arg.type))
			stage_offsets[i] = temp
			emit_copy_bytes_to(e, size, .RBP, -i32(temp))
		} else if push_stage && layout.locations[i].kind == .Register && !layout.locations[i].float_reg && layout.locations[i].words == 1 && !layout.locations[i].word_is_float[0] && layout.locations[i].word_reg[0] >= 0 {
			// One-word GP argument: straight to the machine stack, popped
			// into its register below.
			push_rax(p)
			pushed_arg[i] = true
			append(&pushed_regs, ARG_REGS[layout.locations[i].word_reg[0]])
		} else {
			temp := alloc_temp(p, 8)
			stage_offsets[i] = temp
			mov_m64_r64(e, .RBP, -i32(temp), .RAX)
		}
	}
	// Pop the register arguments staged above, in reverse, into their
	// registers (restores RSP before any outgoing-area arithmetic). With a
	// late pop they are popped after the stack area is placed (see below).
	if layout.stack_bytes == 0 {
		for k := len(pushed_regs) - 1; k >= 0; k -= 1 {
			pop_reg(p, pushed_regs[k])
		}
		for s in simple_args {
			if !emit_simple_operand_to_reg(p, s.expr, s.reg) {
				assert(false, "simple operand became unsupported")
			}
		}
	}

	// Compiler builtins with a stub proc: lower to the real instruction here,
	// after the arguments are staged and the multi-return buffer is allocated.
	if !is_indirect && callee_proc != nil && layout.uses_multi_out {
		switch callee_proc.name {
		case "__builtin$x86_cpuid":
			return emit_cpuid_call(p, stage_offsets, ret_temp_off)
		case "__builtin$x86_xgetbv":
			return emit_xgetbv_call(p, stage_offsets, ret_temp_off)
		}
	}

	// @(deferred_in) / @(deferred_in_by_ptr): queue the deferred procedure
	// with the call's input arguments. @(deferred_in_out) and
	// @(deferred_in_out_by_ptr) queue a single call after the call, with both
	// inputs and results (the input temps are captured here, before the call).
	if !is_indirect && callee_proc != nil && (callee_proc.deferred_kind == .In || callee_proc.deferred_kind == .In_By_Ptr) {
		append_deferred_input_call(p, callee_proc, stage_offsets[:])
	}
	// A call whose register arguments are staged on the machine stack places
	// its stack area before the pops: the placement's scratch registers
	// (RSI/RDI/RCX for rep copies, R8/RAX otherwise) overlap the argument
	// registers, and the staged words are safe in memory until popped. The
	// area sits one reservation below the staged words and the call's single
	// add reclaims both.
	pushed_bytes := 8 * len(pushed_regs)
	late_pop := pushed_bytes > 0 && layout.stack_bytes > 0
	pre_area := false
	total_stack := layout.stack_bytes
	if late_pop {
		if (p.stack_depth + total_stack) % 16 != 0 {
			total_stack += 8
		}
	} else {
		pre_area, total_stack = outgoing_pre_reserved(p, layout.stack_bytes)
	}
	prev_filling := p.out_filling
	p.out_filling = pre_area
	area_off: i32 = -i32(total_stack) if late_pop else 0

	// Place stack-passed arguments starting at [rsp].
	for loc, i in layout.locations {
		if loc.kind != .Stack || pushed_arg[i] {
			continue
		}
		arg_kind := types.kind_of(tt, args[i].type)
		src_disp := -i32(stage_offsets[i])
		if arg_kind == .String || arg_kind == .Slice || arg_kind == .Any || arg_kind == .Soa_Pointer || arg_kind == .I128 || arg_kind == .U128 || (arg_kind == .Bit_Set && types.size_of(tt, args[i].type) == 16) {
			if effective_endian(tt, args[i].type) == 2 || bitset_be_elem_size(tt, args[i].type) != 0 {
				mov_r64_m64(e, .RAX, .RBP, src_disp)
				mov_r64_m64(e, .RDX, .RBP, src_disp + 8)
				if arg_kind == .Bit_Set {
					emit_bitset_endian_swap(p, args[i].type)
				} else {
					emit_endian_mem_swap(p, args[i].type)
				}
				mov_m64_r64(e, .RSP, i32(loc.stack_offset) + area_off, .RAX)
				mov_m64_r64(e, .RSP, i32(loc.stack_offset) + area_off + 8, .RDX)
			} else {
				emit_copy_rbp_to_rsp(e, src_disp, i32(loc.stack_offset) + area_off, 16)
			}
		} else if arg_kind == .Bit_Set && types.size_of(tt, args[i].type) <= 16 && bitset_be_elem_size(tt, args[i].type) != 0 {
			// One-word BE set: the stack slot holds the memory image, like
			// the generic scalar path below (the raw copy in the aggregate
			// branch would leave host-order bytes there).
			mov_r64_m64(e, .RAX, .RBP, src_disp)
			if types.size_of(tt, args[i].type) > 8 {
				mov_r64_m64(e, .RDX, .RBP, src_disp + 8)
			}
			emit_store_bitset_to_mem(p, args[i].type, .RSP, i32(loc.stack_offset) + area_off)
		} else if arg_kind == .Struct || arg_kind == .Array || arg_kind == .Union || arg_kind == .Complex64 || arg_kind == .Complex128 || arg_kind == .Simd || arg_kind == .Dynamic || arg_kind == .Map || arg_kind == .Quaternion64 || arg_kind == .Quaternion128 || arg_kind == .Quaternion256 || arg_kind == .Soa || arg_kind == .Matrix || arg_kind == .Bit_Set {
			emit_copy_rbp_to_rsp(e, src_disp, i32(loc.stack_offset) + area_off, loc.size)
		} else {
			mov_r64_m64(e, .RAX, .RBP, src_disp)
			emit_endian_mem_swap(p, args[i].type)
			mov_m64_r64(e, .RSP, i32(loc.stack_offset) + area_off, .RAX)
		}
	}
	if layout.stack_bytes > 0 {
		for k := len(pushed_regs) - 1; k >= 0; k -= 1 {
			pop_reg(p, pushed_regs[k])
		}
	}
	if late_pop {
		sub_r64_imm32(e, .RSP, u32(total_stack + pushed_bytes))
	}
	for s in simple_args {
		if !emit_simple_operand_to_reg(p, s.expr, s.reg) {
			assert(false, "simple operand became unsupported")
		}
	}

	// Load register-passed arguments after stack writes use scratch registers.
	for loc, i in layout.locations {
		if loc.kind != .Register || pushed_arg[i] {
			continue
		}
		src_disp := -i32(stage_offsets[i])
		if loc.float_reg {
			arg_kind := types.kind_of(tt, arg_types[i])
			xmm := Xmm(u8(loc.reg_start))
			if arg_kind == .F32 || arg_kind == .F16 {
				movss_xmm_m32(e, xmm, .RBP, src_disp)
			} else {
				movsd_xmm_m64(e, xmm, .RBP, src_disp)
			}
			continue
		}
		arg_kind := types.kind_of(tt, arg_types[i])
		if arg_kind == .Struct || arg_kind == .Array || arg_kind == .Union || arg_kind == .Complex64 || arg_kind == .Complex128 || arg_kind == .Simd || arg_kind == .Dynamic || arg_kind == .Map || arg_kind == .Quaternion64 || arg_kind == .Quaternion128 || arg_kind == .Quaternion256 || arg_kind == .Soa || arg_kind == .Matrix {
			for w in 0 ..< loc.words {
				if loc.word_reg[w] < 0 {
					continue
				}
				if loc.word_is_float[w] {
					if loc.word_high[w] {
						movhps_xmm_m64(e, Xmm(u8(loc.word_reg[w])), .RBP, src_disp + i32(w * 8))
					} else {
						mov_r64_m64(e, .RAX, .RBP, src_disp + i32(w * 8))
						movq_xmm_r64(e, Xmm(u8(loc.word_reg[w])), .RAX)
					}
				} else {
					mov_r64_m64(e, ARG_REGS[loc.word_reg[w]], .RBP, src_disp + i32(w * 8))
				}
			}
			continue
		}
		for w in 0 ..< loc.words {
			mov_r64_m64(e, ARG_REGS[loc.word_reg[w]], .RBP, src_disp + i32(w * 8))
		}
	}
	if foreign_multi && foreign_layout.uses_memory {
		// C ABI: the hidden result pointer is the first integer argument and
		// addresses the tuple's C layout, not the internal slot buffer.
		lea_r64_m64(e, ARG_REGS[0], .RBP, -i32(c_ret_off))
	} else if layout.uses_sret || layout.uses_multi_out {
		lea_r64_m64(e, ARG_REGS[0], .RBP, -i32(ret_temp_off))
	}
	if layout.has_context {
		if p.procedure.context_local >= 0 {
			ctx_t_call := p.procedure.locals[p.procedure.context_local].type
			if types.kind_of(tt, ctx_t_call) == .Struct {
				lea_r64_m64(e, ARG_REGS[layout.context_reg], .RBP, local_disp_of(p, p.procedure.context_local))
			} else {
				mov_r64_m64(e, ARG_REGS[layout.context_reg], .RBP, local_disp_of(p, p.procedure.context_local))
			}
		} else {
			mov_r32_imm32(e, ARG_REGS[layout.context_reg], 0)
		}
	}
	if callee_is_variadic && (callee_is_foreign || callee_variadic_flat) {
		xmm_used := 0
		for loc in layout.locations {
			if loc.kind != .Register {
				continue
			}
			if loc.float_reg {
				xmm_used += 1
			} else {
				for w in 0 ..< loc.words {
					if loc.word_is_float[w] {
						xmm_used += 1
					}
				}
			}
		}
		if xmm_used > 8 {
			xmm_used = 8
		}
		mov_r32_imm32(e, .RAX, u32(xmm_used))
	}

	off := 0
	inline_lowered := false
	if !is_indirect && callee_proc != nil && callee_proc.is_foreign && is_stub_runtime_foreign(callee_proc) {
		inline_lowered = emit_lowered_intrinsic(p, call_expr, callee_proc.foreign_link_name, stage_offsets[:])
	}
	if !inline_lowered {
		if is_indirect {
			// The target register (R11) would only be loaded for this call and
			// is caller-saved anyway: call through the temp slot directly.
			call_m64(e, .RBP, -i32(target_temp_off))
		} else {
			off = call_rel32(e)
		}
		if !is_indirect && callee_proc.is_foreign && !is_stub_runtime_foreign(callee_proc) {
			symbol := callee_proc.foreign_link_name
			if symbol == "" {
				symbol = callee_proc.name
			}
			symbol = foreign_symbol_name(symbol)
			append(&p.m.relocations, elf.Relocation{
				offset = u64(off),
				kind = .PLT32,
				target = .Symbol,
				symbol = symbol,
				addend = -4,
			})
		} else if !is_indirect {
			append(&p.m.call_fixups, Call_Fixup{disp_offset = off, callee = callee})
		}
		if p.arena_enabled && (is_indirect || (callee_proc != nil && callee_proc.is_asm)) {
			// An asm template (or a call through a pointer, which may target
			// one) can clobber any register, including R15 - the temp-arena
			// base. Re-establish it; the address is unchanged.
			reload_arena_base(e)
		}
	}
	if total_stack > 0 && !pre_area {
		add_r64_imm32(e, .RSP, u32(total_stack + (pushed_bytes if late_pop else 0)))
	}
	p.out_filling = prev_filling

	if llvm_f16_wrap && types.kind_of(tt, ret_type) == .F16 {
		movd_r32_xmm(e, .RAX, .XMM0)
		emit_f32_to_f16_bits_rax(p)
	}
	if !layout.uses_multi_out && !layout.uses_sret {
		call_ret_kind := types.kind_of(tt, ret_type)
		if call_ret_kind == .F16 && !llvm_f16_wrap {
			// f16 is carried in RAX internally, but the ABI returns it in
			// XMM0 like every other floating type.
			movd_r32_xmm(e, .RAX, .XMM0)
		}
		// An Odin procedure returns its value already canonical (its return
		// path normalizes it), so the load-side normalization is only needed
		// for a foreign callee or an indirect call whose target is unknown.
		odin_callee_known := !is_indirect && callee_proc != nil && !callee_proc.is_foreign && !callee_proc.is_asm
		if is_int_scalar_kind(call_ret_kind) && !odin_callee_known {
			emit_normalize_rax(e, call_ret_kind)
		}
	}

	if foreign_multi {
		// Spill the C ABI eightbytes to the staged tuple image (the callee
		// already wrote it for the memory class), then scatter each result
		// into its internal-buffer slot so the rest of the emitter (and SSA
		// procedure boundaries) see the usual layout.
		if !foreign_layout.uses_memory {
			words_map, _, _ := map_aggregate_words(foreign_layout.classes, foreign_layout.words)
			for w in 0 ..< foreign_layout.words {
				wm := words_map[w]
				if wm.reg < 0 {
					continue
				}
				disp := -i32(c_ret_off) + i32(w * 8)
				if wm.is_float {
					if wm.high {
						movhps_m64_xmm(e, .RBP, disp, Xmm(u8(wm.reg)))
					} else {
						movsd_m64_xmm(e, .RBP, disp, Xmm(u8(wm.reg)))
					}
				} else if wm.reg == 0 {
					mov_m64_r64(e, .RBP, disp, .RAX)
				} else {
					mov_m64_r64(e, .RBP, disp, .RDX)
				}
			}
		}
		cursor := 0
		for ret, i in callee_proc.returns {
			slot := return_slot_offset(tt, ret.type, &cursor)
			emit_copy_rbp_to_rbp(e, -i32(c_ret_off) + i32(foreign_layout.offsets[i]), -i32(ret_temp_off) + i32(slot), types.size_of(tt, ret.type))
		}
		if call_expr.single_optional {
			first_type := call_return_type_at(p, call_expr, 0)
			first_cursor := 0
			first_off := return_slot_offset(tt, first_type, &first_cursor)
			emit_load_value_from_rbp(p, first_type, -i32(ret_temp_off) + i32(first_off))
			return 0
		}
		return ret_temp_off
	}

	if layout.uses_multi_out {
		if !is_indirect && callee_proc != nil && (callee_proc.deferred_kind == .Out || callee_proc.deferred_kind == .In_Out || callee_proc.deferred_kind == .Out_By_Ptr || callee_proc.deferred_kind == .In_Out_By_Ptr) {
			append_deferred_output_call(p, callee_proc, ret_temp_off, stage_offsets[:])
		}
		if call_expr.single_optional {
			first_type := call_return_type_at(p, call_expr, 0)
			cursor := 0
			first_off := return_slot_offset(tt, first_type, &cursor)
			emit_load_value_from_rbp(p, first_type, -i32(ret_temp_off) + i32(first_off))
			return 0
		}
		return ret_temp_off
	}

	// Return values of aggregate type arrive in rax:rdx / xmm0:xmm1 (or just
	// rax for <=8 bytes); materialize them in a frame temp so aggregate
	// expressions evaluate to an address.
	ret_kind := types.kind_of(tt, ret_type)
	if layout.uses_sret {
		lea_r64_m64(e, .RAX, .RBP, -i32(ret_temp_off))
	} else if ret_kind == .String || ret_kind == .Slice || ret_kind == .Any || ret_kind == .Soa_Pointer {
		temp_off := alloc_temp(p, 16)
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		mov_m64_r64(e, .RCX, 0, .RAX)
		mov_m64_r64(e, .RCX, 8, .RDX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
	} else if ret_kind == .Struct || ret_kind == .Array || ret_kind == .Union || ret_kind == .Complex64 || ret_kind == .Complex128 || ret_kind == .Simd || ret_kind == .Dynamic || ret_kind == .Map || ret_kind == .Quaternion64 || ret_kind == .Quaternion128 || ret_kind == .Quaternion256 || ret_kind == .Soa || ret_kind == .Matrix {
		size := types.size_of(tt, ret_type)
		if ret_kind == .Simd && size > 16 {
			// 32/64-byte vectors come back in consecutive XMM registers
			// (the halves of ymm0 / zmm0), not in rax:rdx.
			temp_off := alloc_temp_aligned(p, size, types.align_of(tt, ret_type))
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
			for chunk in 0 ..< (size + 15) / 16 {
				movups_m128_xmm(e, .RCX, i32(chunk * 16), Xmm(u8(chunk)))
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		} else {
			classes, words := classify_aggregate(tt, ret_type)
			words_map, _, _ := map_aggregate_words(classes, words)
			temp_off := alloc_temp(p, size)
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
			for w in 0 ..< words {
				disp := i32(w * 8)
				wm := words_map[w]
				if wm.reg < 0 {
					// Padding eightbyte: no register carries it.
					xor_r32_r32(e, .R8, .R8)
					mov_m64_r64(e, .RCX, disp, .R8)
				} else if wm.is_float {
					if wm.high {
						movhps_m64_xmm(e, .RCX, disp, Xmm(u8(wm.reg)))
					} else {
						movq_r64_xmm(e, .R8, Xmm(u8(wm.reg)))
						mov_m64_r64(e, .RCX, disp, .R8)
					}
				} else {
					if wm.reg == 0 {
						mov_m64_r64(e, .RCX, disp, .RAX)
					} else {
						mov_m64_r64(e, .RCX, disp, .RDX)
					}
				}
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		}
	}
	if !is_indirect && callee_proc != nil && (callee_proc.deferred_kind == .Out || callee_proc.deferred_kind == .In_Out || callee_proc.deferred_kind == .Out_By_Ptr || callee_proc.deferred_kind == .In_Out_By_Ptr) {
		if layout.uses_sret {
			// The aggregate result lives in the caller-provided buffer at
			// ret_temp_off until the scope ends: queue it from there before
			// the caller can modify its copy.
			append_deferred_output_call(p, callee_proc, ret_temp_off, stage_offsets[:], false)
		} else if is_int_scalar_kind(types.kind_of(tt, ret_type)) {
			ret_stage := alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(ret_stage), .RAX)
			append_deferred_output_call(p, callee_proc, ret_stage, stage_offsets[:], false)
		} else {
			// Aggregate or header result materialized in a frame temp: RAX
			// addresses it. Copy it out now like the other staged results.
			ret_kind_dp := types.kind_of(tt, ret_type)
			if ret_kind_dp == .Struct || ret_kind_dp == .Array || ret_kind_dp == .Union || ret_kind_dp == .Complex64 || ret_kind_dp == .Complex128 || ret_kind_dp == .Simd || ret_kind_dp == .Dynamic || ret_kind_dp == .Map || ret_kind_dp == .Quaternion64 || ret_kind_dp == .Quaternion128 || ret_kind_dp == .Quaternion256 || ret_kind_dp == .Soa || ret_kind_dp == .Matrix || ret_kind_dp == .String || ret_kind_dp == .Slice || ret_kind_dp == .Any || ret_kind_dp == .Soa_Pointer {
				sz_dp := types.size_of(tt, ret_type)
				if sz_dp < 1 { sz_dp = 1 }
				stage_dp := alloc_temp(p, sz_dp)
				emit_copy_bytes_to(e, sz_dp, .RBP, -i32(stage_dp))
				append_deferred_output_call(p, callee_proc, stage_dp, stage_offsets[:], false)
			}
		}
	}
	return 0
}

// append_deferred_call queues a call to the procedure `target` (index
// `target_idx`) at the end of the current scope, with one frame-temp argument
// per offset in `arg_temps`.
@(private)
append_deferred_call :: proc(p: ^Proc_Builder, target_idx: int, arg_temps: []int) {
	target := &p.m.program.procs[target_idx]
	dp_args := make([]^checked.Expr, len(arg_temps))
	for off, i in arg_temps {
		dp_args[i] = frame_temp_expr(target.locals[i].type, off)
	}
	dp_call := new(checked.Expr)
	dp_call.kind = .Call
	dp_call.callee = target_idx
	dp_call.type = target.return_type if len(target.returns) == 1 else types.VOID
	dp_call.args = dp_args
	dp_stmt := new(checked.Stmt)
	dp_stmt.kind = .Defer
	dp_stmt.expr = dp_call
	register_defer(p, dp_stmt, true)
}

// stage_temp_addr returns a frame temp holding the address of the staged
// value at `off`, for by-pointer deferred procedures.
@(private)
stage_temp_addr :: proc(p: ^Proc_Builder, off: int) -> int {
	addr := alloc_temp(p, 8)
	lea_r64_m64(&p.m.e, .RAX, .RBP, -i32(off))
	mov_m64_r64(&p.m.e, .RBP, -i32(addr), .RAX)
	// Both are read when the deferred call runs at scope exit.
	pin_temp(p, off)
	pin_temp(p, addr)
	return addr
}

// append_deferred_input_call queues @(deferred_in) with the staged inputs.
@(private)
append_deferred_input_call :: proc(p: ^Proc_Builder, callee: ^checked.Procedure, in_args: []int) {
	if callee.deferred_proc < 0 || callee.deferred_proc >= len(p.m.program.procs) {
		return
	}
	target := &p.m.program.procs[callee.deferred_proc]
	argc := len(in_args)
	if target.param_count < argc {
		argc = target.param_count
	}
	if callee.deferred_kind == .In_By_Ptr || callee.deferred_kind == .In_Out_By_Ptr {
		by_ptr := make([]int, argc)
		defer delete(by_ptr)
		for off, i in in_args[:argc] {
			by_ptr[i] = stage_temp_addr(p, off)
		}
		append_deferred_call(p, callee.deferred_proc, by_ptr)
		return
	}
	// The staged inputs are read when the deferred call runs at scope exit.
	for off in in_args[:argc] {
		pin_temp(p, off)
	}
	append_deferred_call(p, callee.deferred_proc, in_args[:argc])
}

// append_deferred_output_call queues @(deferred_out) (or @(deferred_in_out))
// with the result values staged in `ret_temp`, keeping the results in the
// procedure's frame until the scope ends.
@(private)
append_deferred_output_call :: proc(p: ^Proc_Builder, callee: ^checked.Procedure, ret_temp: int, in_args: []int, multi: bool = true) {
	if callee.deferred_proc < 0 || callee.deferred_proc >= len(p.m.program.procs) {
		return
	}
	tt := &p.m.program.types
	target := &p.m.program.procs[callee.deferred_proc]
	arg_temps := make([dynamic]int, 0, target.param_count)
	defer delete(arg_temps)
	if callee.deferred_kind == .In_Out {
		for off in in_args {
			if len(arg_temps) >= target.param_count {
				break
			}
			append(&arg_temps, off)
		}
	} else if callee.deferred_kind == .In_Out_By_Ptr {
		for off in in_args {
			if len(arg_temps) >= target.param_count {
				break
			}
			append(&arg_temps, stage_temp_addr(p, off))
		}
	}
	cursor := 0
	e := &p.m.e
	for ret in callee.returns {
		if len(arg_temps) >= target.param_count {
			break
		}
		if multi {
			// Copy each result out of the call's return buffer now: the
			// buffer is only guaranteed to hold them at the call site, not
			// when the deferred call runs at the end of the scope.
			slot := return_slot_offset(tt, ret.type, &cursor)
			sz := types.size_of(tt, ret.type)
			if sz < 8 {
				sz = 8
			}
			stage := alloc_temp(p, sz)
			emit_copy_rbp_to_rbp(e, -i32(ret_temp) + i32(slot), -i32(stage), sz)
			if callee.deferred_kind == .Out_By_Ptr || callee.deferred_kind == .In_Out_By_Ptr {
				append(&arg_temps, stage_temp_addr(p, stage))
			} else {
				append(&arg_temps, stage)
			}
		} else {
			if callee.deferred_kind == .Out_By_Ptr || callee.deferred_kind == .In_Out_By_Ptr {
				append(&arg_temps, stage_temp_addr(p, ret_temp))
			} else {
				append(&arg_temps, ret_temp)
			}
		}
	}
	// Read when the deferred call runs at scope exit.
	for off in arg_temps {
		pin_temp(p, off)
	}
	pin_temp(p, ret_temp)
	append_deferred_call(p, callee.deferred_proc, arg_temps[:])
}

@(private)
emit_bounds_failure :: proc(p: ^Proc_Builder) {
	if p.no_bounds_check {
		return
	}
	off := call_rel32(&p.m.e)
	append(&p.m.bounds_fixups, Bounds_Fixup{disp_offset = off})
	ud2(&p.m.e)
}

// proc_base_is reports whether a mangled name's last `$` segment is `base`.
@(private)
proc_base_is :: #force_inline proc(name, base: string) -> bool {
	if len(name) <= len(base) + 1 {
		return false
	}
	if name[len(name) - len(base) - 1] != '$' {
		return false
	}
	return name[len(name) - len(base):] == base
}

// find_runtime_proc returns the index of the procedure whose mangled name ends
// in `$<base>`, e.g. "bounds_check_error_with_context", or -1.
@(private)
find_runtime_proc :: proc(p: ^Proc_Builder, base: string) -> int {
	for &pr, i in p.m.program.procs {
		if proc_base_is(pr.name, base) {
			return i
		}
	}
	return -1
}

// emit_error_proc_call emits a call to a runtime error procedure from the
// values staged in frame temps (one 8-byte word per argument word; a string is
// two words). Returns false when the procedure is not part of the program.
@(private)
emit_error_proc_call :: proc(p: ^Proc_Builder, with_ctx_name, ctxless_name: string, arg_types: []types.ID, arg_temps: []int) -> bool {
	e := &p.m.e
	tt := &p.m.program.types
	pi := -1
	if p.procedure.context_local >= 0 {
		pi = find_runtime_proc(p, with_ctx_name)
	}
	if pi < 0 {
		pi = find_runtime_proc(p, ctxless_name)
	}
	if pi < 0 {
		return false
	}
	callee_has_ctx := p.procedure.context_local >= 0 && p.m.program.procs[pi].has_context
	layout := classify_arguments(tt, types.VOID, false, arg_types, callee_has_ctx, false)
	defer delete(layout.locations)
	total_stack := layout.stack_bytes
	if (p.stack_depth + total_stack) % 16 != 0 {
		total_stack += 8
	}
	if total_stack > 0 {
		sub_r64_imm32(e, .RSP, u32(total_stack))
	}
	for loc, i in layout.locations {
		if loc.kind != .Stack {
			continue
		}
		for w in 0 ..< loc.words {
			mov_r64_m64(e, .RAX, .RBP, -i32(arg_temps[i]) + i32(w * 8))
			mov_m64_r64(e, .RSP, i32(loc.stack_offset) + i32(w * 8), .RAX)
		}
	}
	for loc, i in layout.locations {
		if loc.kind != .Register {
			continue
		}
		for w in 0 ..< loc.words {
			mov_r64_m64(e, ARG_REGS[loc.word_reg[w]], .RBP, -i32(arg_temps[i]) + i32(w * 8))
		}
	}
	if layout.has_context {
		if p.procedure.context_local >= 0 {
			ctx_t := p.procedure.locals[p.procedure.context_local].type
			if types.kind_of(tt, ctx_t) == .Struct {
				lea_r64_m64(e, ARG_REGS[layout.context_reg], .RBP, local_disp_of(p, p.procedure.context_local))
			} else {
				mov_r64_m64(e, ARG_REGS[layout.context_reg], .RBP, local_disp_of(p, p.procedure.context_local))
			}
		} else {
			mov_r32_imm32(e, ARG_REGS[layout.context_reg], 0)
		}
	}
	off := call_rel32(e)
	append(&p.m.call_fixups, Call_Fixup{disp_offset = off, callee = pi})
	return true
}

// Bounds failure argument slots, shared by every check in a procedure: the
// failure branches never return, so the slots can be reused.
@(private)
ensure_bounds_temps :: proc(p: ^Proc_Builder) -> (file, line, col, v0, v1, v2: int) {
	if p.bounds_temps[0] == 0 {
		p.bounds_temps[0] = alloc_temp(p, 16)
		for i in 1 ..< 6 {
			p.bounds_temps[i] = alloc_temp(p, 8)
		}
		// Shared by every later check, not just this statement.
		for i in 0 ..< 6 {
			pin_temp(p, p.bounds_temps[i])
		}
	}
	return p.bounds_temps[0], p.bounds_temps[1], p.bounds_temps[2], p.bounds_temps[3], p.bounds_temps[4], p.bounds_temps[5]
}

// zero_bounds_location clears the location words of a bounds failure. The
// slots are shared by every check in the procedure, and the first emitted
// check may sit on a path that never executes at runtime, so a one-time
// initialization at that site would leave later failures reporting through
// garbage file/line/column values (an uninitialized string whose data pointer
// is then dereferenced while printing). Zero them on every failure path
// instead; the callers stage index/count first, so clobbering RAX is fine.
@(private)
zero_bounds_location :: proc(p: ^Proc_Builder) {
	emit_zero_bytes_at_rbp(p, -i32(p.bounds_temps[0]), 16)
	emit_zero_bytes_at_rbp(p, -i32(p.bounds_temps[1]), 8)
	emit_zero_bytes_at_rbp(p, -i32(p.bounds_temps[2]), 8)
}

// emit_bounds_fail_index reports index (rax) out of range 0..<count (rcx)
// through the runtime, as the reference compiler does.
@(private)
emit_bounds_fail_index :: proc(p: ^Proc_Builder) {
	emit_bounds_fail_index_reg(p, .RAX)
}

// emit_bounds_fail_index_reg is emit_bounds_fail_index with the index in
// `idx_reg` (count stays in RCX), so a check that already holds the index in a
// register stores it straight into the shared slots.
@(private)
emit_bounds_fail_index_reg :: proc(p: ^Proc_Builder, idx_reg: Reg) {
	if p.no_bounds_check {
		return
	}
	e := &p.m.e
	_, _, _, v0, v1, _ := ensure_bounds_temps(p)
	mov_m64_r64(e, .RBP, -i32(v0), idx_reg)
	mov_m64_r64(e, .RBP, -i32(v1), .RCX)
	// The stub reads index/count back from the slots: no need to round-trip
	// them through RAX/RCX here (the old load-back pair was dead).
	if p.bounds_stubs[0] < 0 {
		p.bounds_stubs[0] = new_label(p)
	}
	emit_jmp(p, p.bounds_stubs[0])
}

// emit_bounds_fail_index_stub is the shared tail of every index bounds check
// in the procedure: the slots are the common bounds_temps, the location is
// cleared here (once per procedure instead of once per check), and the call
// never returns.
@(private)
emit_bounds_fail_index_stub :: proc(p: ^Proc_Builder) {
	e := &p.m.e
	file, line, col, v0, v1, _ := ensure_bounds_temps(p)
	// The check site may have pushed scratch values: the failure path never
	// returns, so RSP can simply be reset to the (16-byte aligned) frame
	// pointer before the call.
	mov_r64_r64(e, .RSP, .RBP)
	// RSP is reset to RBP here, not the outgoing-area base; this path never
	// returns, so its call keeps the per-call area.
	p.rsp_shifted = true
	zero_bounds_location(p)
	arg_types := [5]types.ID{types.STRING, types.I32, types.I32, types.INT, types.INT}
	arg_temps := [5]int{file, line, col, v0, v1}
	if !emit_error_proc_call(p, "bounds_check_error_with_context", "bounds_check_error_contextless", arg_types[:], arg_temps[:]) {
		emit_bounds_failure(p)
		return
	}
	ud2(e)
}

// rodata_string interns a NUL-terminated string blob in rodata and returns its
// offset: identical literals share one address, matching the reference's
// constant merging. Two NUL bytes are emitted so a UTF-16 terminator can share
// the same blob. The first interning wins and records its owning procedure:
// the offset is baked into every later reference.
@(private)
rodata_string :: proc(m: ^Module_Builder, bytes: []u8) -> int {
	if v, ok := m.rodata_strings[string(bytes)]; ok {
		return v.off
	}
	off := len(m.rodata)
	for b in bytes {
		append(&m.rodata, b)
	}
	append(&m.rodata, 0)
	append(&m.rodata, 0)
	if m.dbg_sizes {
		m.dbg_rodata_strs += len(bytes) + 2
	}
	if m.rodata_strings == nil {
		m.rodata_strings = make(map[string]Rodata_String)
	}
	key := make([]u8, len(bytes))
	copy(key, bytes)
	m.rodata_strings[string(key)] = Rodata_String{off = off, owner = m.cur_proc}
	return off
}

// emit_string_literal_temp writes `bytes` to rodata and returns the frame slot
// of a {data, len} string header for it.
@(private)
emit_string_literal_temp :: proc(p: ^Proc_Builder, bytes: []u8) -> int {
	e := &p.m.e
	str_off := rodata_string(p.m, bytes)
	temp_off := alloc_temp(p, 16)
	lea_off := lea_rax_rip(e)
	append(&p.m.relocations, elf.Relocation{
		offset = u64(lea_off),
		kind = .PC32,
		target = .Rodata,
		addend = i64(str_off) - 4,
	})
	lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
	mov_m64_r64(e, .RCX, 0, .RAX)
	mov_r64_imm64(e, .RAX, u64(len(bytes)))
	mov_m64_r64(e, .RCX, 8, .RAX)
	return temp_off
}

// emit_string_value_temp evaluates a string expression and returns the frame
// slot of its {data, len} header.
@(private)
emit_string_value_temp :: proc(p: ^Proc_Builder, ex: ^checked.Expr) -> int {
	e := &p.m.e
	temp_off := alloc_temp(p, 16)
	emit_expr(p, ex)
	mov_r64_m64(e, .RCX, .RAX, 0)
	mov_m64_r64(e, .RBP, -i32(temp_off), .RCX)
	mov_r64_m64(e, .RCX, .RAX, 8)
	mov_m64_r64(e, .RBP, -i32(temp_off) + 8, .RCX)
	return temp_off
}

@(private)
emit_message_temp :: proc(p: ^Proc_Builder, msg_expr: ^checked.Expr, fallback: []u8) -> int {
	if msg_expr == nil {
		return emit_string_literal_temp(p, fallback)
	}
	if msg_expr.kind == .String_Literal {
		return emit_string_literal_temp(p, msg_expr.string_bytes)
	}
	return emit_string_value_temp(p, msg_expr)
}

// emit_assert_fail calls the runtime's `assert` procedure with a false
// condition, so context.assertion_failure_proc reports it (the reference
// behavior). Returns false when the procedure is not part of the program.
@(private)
emit_assert_fail :: proc(p: ^Proc_Builder, msg_expr, loc_expr: ^checked.Expr) -> bool {
	e := &p.m.e
	cond_temp := alloc_temp(p, 8)
	emit_zero_bytes_at_rbp(p, -i32(cond_temp), 8)
	msg_temp := emit_message_temp(p, msg_expr, transmute([]u8)string("assertion failed"))
	loc_temp := emit_location_temp(p, loc_expr)
	arg_types := [3]types.ID{types.BOOL, types.STRING, types.CALLER_LOCATION}
	arg_temps := [3]int{cond_temp, msg_temp, loc_temp}
	return emit_error_proc_call(p, "assert", "assert_contextless", arg_types[:], arg_temps[:])
}

// emit_location_temp materializes a Source_Code_Location argument slot for a
// runtime error call. The checked location expression (a #location() value)
// carries the file, line, column and procedure of the call site; without one
// the slot stays zeroed, as before.
@(private)
emit_location_temp :: proc(p: ^Proc_Builder, loc_expr: ^checked.Expr) -> int {
	e := &p.m.e
	loc_temp := alloc_temp(p, 40)
	if loc_expr == nil {
		emit_zero_bytes_at_rbp(p, -i32(loc_temp), 40)
		return loc_temp
	}
	emit_expr(p, loc_expr)
	// RAX addresses the materialized location; copy it into the slot.
	for w in 0 ..< 5 {
		mov_r64_m64(e, .RCX, .RAX, i32(w * 8))
		mov_m64_r64(e, .RBP, -i32(loc_temp) + i32(w * 8), .RCX)
	}
	return loc_temp
}

// emit_panic_fail calls the runtime's `panic` procedure with the message.
@(private)
emit_panic_fail :: proc(p: ^Proc_Builder, msg_expr, loc_expr: ^checked.Expr) -> bool {
	e := &p.m.e
	msg_temp := emit_message_temp(p, msg_expr, transmute([]u8)string("panic"))
	loc_temp := emit_location_temp(p, loc_expr)
	arg_types := [2]types.ID{types.STRING, types.CALLER_LOCATION}
	arg_temps := [2]int{msg_temp, loc_temp}
	return emit_error_proc_call(p, "panic", "panic_contextless", arg_types[:], arg_temps[:])
}

// emit_bounds_fail_slice reports lo:hi out of range 0..<len through the runtime.
@(private)
emit_bounds_fail_slice :: proc(p: ^Proc_Builder, lo_temp, hi_temp, len_temp: int) {
	if p.no_bounds_check {
		return
	}
	e := &p.m.e
	_, _, _, v0, v1, v2 := ensure_bounds_temps(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(lo_temp))
	mov_m64_r64(e, .RBP, -i32(v0), .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(hi_temp))
	mov_m64_r64(e, .RBP, -i32(v1), .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
	mov_m64_r64(e, .RBP, -i32(v2), .RAX)
	emit_bounds_fail_slice_direct(p)
}

// emit_bounds_fail_slice_direct jumps to the slice failure stub when the
// lo/hi/len slots were just stored: the stub reads them back itself, so the
// load/store round trip above would be dead.
@(private)
emit_bounds_fail_slice_direct :: proc(p: ^Proc_Builder) {
	if p.no_bounds_check {
		return
	}
	if p.bounds_stubs[1] < 0 {
		p.bounds_stubs[1] = new_label(p)
	}
	emit_jmp(p, p.bounds_stubs[1])
}

// emit_bounds_fail_slice_stub is emit_bounds_fail_index_stub for lo:hi:len.
@(private)
emit_bounds_fail_slice_stub :: proc(p: ^Proc_Builder) {
	e := &p.m.e
	file, line, col, v0, v1, v2 := ensure_bounds_temps(p)
	mov_r64_r64(e, .RSP, .RBP)
	// RSP is reset to RBP here, not the outgoing-area base; this path never
	// returns, so its call keeps the per-call area.
	p.rsp_shifted = true
	zero_bounds_location(p)
	arg_types := [6]types.ID{types.STRING, types.I32, types.I32, types.INT, types.INT, types.INT}
	arg_temps := [6]int{file, line, col, v0, v1, v2}
	if !emit_error_proc_call(p, "slice_expr_error_lo_hi_with_context", "slice_expr_error_lo_hi_contextless", arg_types[:], arg_temps[:]) {
		emit_bounds_failure(p)
		return
	}
	ud2(e)
}

// emit_bounds_stubs emits the shared failure stubs requested by the checks
// above. Placed after the procedure's epilogue (which ends in ret/ud2), so the
// stubs are only reachable through their jumps.
@(private)
emit_bounds_stubs :: proc(p: ^Proc_Builder) {
	if p.bounds_stubs[0] >= 0 {
		bind_label(p, p.bounds_stubs[0])
		emit_bounds_fail_index_stub(p)
	}
	if p.bounds_stubs[1] >= 0 {
		bind_label(p, p.bounds_stubs[1])
		emit_bounds_fail_slice_stub(p)
	}
}

@(private)
emit_direct_call :: proc(p: ^Proc_Builder, callee_idx: int, arg_offs: []int) -> Direct_Call_Result {
	e := &p.m.e
	tt := &p.m.program.types
	callee := &p.m.program.procs[callee_idx]
	multi_return := len(callee.returns) > 1
	ret_type := callee.return_type
	arg_types := make([]types.ID, len(callee.locals))
	defer delete(arg_types)
	for i in 0 ..< callee.param_count {
		arg_types[i] = callee.locals[i].type
	}
	arg_types = arg_types[:callee.param_count]
	layout := classify_arguments(tt, ret_type, multi_return, arg_types, callee.has_context, false)
	defer delete(layout.locations)
	ret_off := 0
	if layout.uses_multi_out {
		ret_off = alloc_temp_aligned(p, return_buffer_size(tt, callee.returns[:]), returns_max_align(tt, callee.returns[:]))
	} else if layout.uses_sret {
		ret_off = alloc_temp_type(p, ret_type)
	}
	total_stack := layout.stack_bytes
	if (p.stack_depth + total_stack) % 16 != 0 {
		total_stack += 8
	}
	if total_stack > 0 {
		sub_r64_imm32(e, .RSP, u32(total_stack))
	}
	for loc, i in layout.locations {
		if loc.kind != .Stack {
			continue
		}
		src_disp := -i32(arg_offs[i])
		arg_kind := types.kind_of(tt, arg_types[i])
		if arg_kind == .String || arg_kind == .Slice || arg_kind == .Any || arg_kind == .Soa_Pointer || arg_kind == .I128 || arg_kind == .U128 || (arg_kind == .Bit_Set && types.size_of(tt, arg_types[i]) == 16) {
			if effective_endian(tt, arg_types[i]) == 2 || bitset_be_elem_size(tt, arg_types[i]) != 0 {
				mov_r64_m64(e, .RAX, .RBP, src_disp)
				mov_r64_m64(e, .RDX, .RBP, src_disp + 8)
				if arg_kind == .Bit_Set {
					emit_bitset_endian_swap(p, arg_types[i])
				} else {
					emit_endian_mem_swap(p, arg_types[i])
				}
				mov_m64_r64(e, .RSP, i32(loc.stack_offset), .RAX)
				mov_m64_r64(e, .RSP, i32(loc.stack_offset) + 8, .RDX)
			} else {
				emit_copy_rbp_to_rsp(e, src_disp, i32(loc.stack_offset), 16)
			}
		} else if arg_kind == .Struct || arg_kind == .Array || arg_kind == .Union || arg_kind == .Complex64 || arg_kind == .Complex128 || arg_kind == .Simd || arg_kind == .Dynamic || arg_kind == .Map || arg_kind == .Quaternion64 || arg_kind == .Quaternion128 || arg_kind == .Quaternion256 || arg_kind == .Soa || arg_kind == .Matrix || arg_kind == .Bit_Set {
			emit_copy_rbp_to_rsp(e, src_disp, i32(loc.stack_offset), loc.size)
		} else {
			mov_r64_m64(e, .RAX, .RBP, src_disp)
			emit_endian_mem_swap(p, arg_types[i])
			mov_m64_r64(e, .RSP, i32(loc.stack_offset), .RAX)
		}
	}
	for loc, i in layout.locations {
		if loc.kind != .Register {
			continue
		}
		src_disp := -i32(arg_offs[i])
		arg_kind := types.kind_of(tt, arg_types[i])
		if loc.float_reg {
			xmm := Xmm(u8(loc.reg_start))
			if arg_kind == .F32 || arg_kind == .F16 {
				movss_xmm_m32(e, xmm, .RBP, src_disp)
			} else {
				movsd_xmm_m64(e, xmm, .RBP, src_disp)
			}
			continue
		}
		if arg_kind == .Struct || arg_kind == .Array || arg_kind == .Union || arg_kind == .Complex64 || arg_kind == .Complex128 || arg_kind == .Simd || arg_kind == .Dynamic || arg_kind == .Map || arg_kind == .Quaternion64 || arg_kind == .Quaternion128 || arg_kind == .Quaternion256 || arg_kind == .Soa || arg_kind == .Matrix {
			for w in 0 ..< loc.words {
				if loc.word_reg[w] < 0 {
					continue
				}
				if loc.word_is_float[w] {
					if loc.word_high[w] {
						movhps_xmm_m64(e, Xmm(u8(loc.word_reg[w])), .RBP, src_disp + i32(w * 8))
					} else {
						mov_r64_m64(e, .RAX, .RBP, src_disp + i32(w * 8))
						movq_xmm_r64(e, Xmm(u8(loc.word_reg[w])), .RAX)
					}
				} else {
					mov_r64_m64(e, ARG_REGS[loc.word_reg[w]], .RBP, src_disp + i32(w * 8))
				}
			}
		} else if arg_kind == .String || arg_kind == .Slice || arg_kind == .Any || arg_kind == .Soa_Pointer || arg_kind == .I128 || arg_kind == .U128 || bitset_is_pair(tt, arg_types[i]) {
			for w in 0 ..< loc.words {
				mov_r64_m64(e, ARG_REGS[loc.word_reg[w]], .RBP, src_disp + i32(w * 8))
			}
		} else {
			mov_r64_m64(e, ARG_REGS[loc.word_reg[0]], .RBP, src_disp)
		}
	}
	if layout.uses_sret || layout.uses_multi_out {
		lea_r64_m64(e, ARG_REGS[0], .RBP, -i32(ret_off))
	}
	if layout.has_context {
		if p.procedure.context_local >= 0 {
			ctx_t_call := p.procedure.locals[p.procedure.context_local].type
			if types.kind_of(tt, ctx_t_call) == .Struct {
				lea_r64_m64(e, ARG_REGS[layout.context_reg], .RBP, local_disp_of(p, p.procedure.context_local))
			} else {
				mov_r64_m64(e, ARG_REGS[layout.context_reg], .RBP, local_disp_of(p, p.procedure.context_local))
			}
		} else {
			mov_r32_imm32(e, ARG_REGS[layout.context_reg], 0)
		}
	}
	off := call_rel32(e)
	append(&p.m.call_fixups, Call_Fixup{disp_offset = off, callee = callee_idx})
	if total_stack > 0 {
		add_r64_imm32(e, .RSP, u32(total_stack))
	}
	if !layout.uses_multi_out && !layout.uses_sret {
		if is_int_scalar_kind(types.kind_of(tt, ret_type)) {
			emit_normalize_rax(e, types.kind_of(tt, ret_type))
		}
	}
	return Direct_Call_Result{buf_off = ret_off, uses_sret = layout.uses_sret, uses_multi = layout.uses_multi_out}
}

@(private)
get_proc_by_base :: proc(m: ^Module_Builder, base: string) -> int {
	if idx, ok := m.proc_by_base[base]; ok {
		return idx
	}
	if len(m.proc_by_base) == 0 {
		for &p, i in m.program.procs {
			nm := p.name
			for ci := len(nm) - 1; ci >= 0; ci -= 1 {
				if nm[ci] == '$' {
					nm = nm[ci + 1:]
					break
				}
			}
			if _, exists := m.proc_by_base[nm]; !exists {
				m.proc_by_base[nm] = i
			}
		}
	}
	if idx, ok := m.proc_by_base[base]; ok {
		return idx
	}
	return -1
}

@(private)
helper_patch_labels :: proc(m: ^Module_Builder, pb: ^Proc_Builder) {
	for fix in pb.jump_fixups {
		label := pb.labels[fix.label]
		assert(label.bound)
		diff := label.offset - (fix.disp_offset + 4)
		patch_u32(&m.e, fix.disp_offset, u32(i32(diff)))
	}
}

// helper_call emits a call to already-emitted helper code. The displacement is
// resolved in finish_module like other fixups so cached procedure bytes stay
// valid when text is relaid out around them.
@(private)
helper_call :: proc(m: ^Module_Builder, target_off: int) {
	// No target means no helper was materialized: emitting the call anyway
	// would leave a zero displacement with no fixup to re-base it. Every
	// call the emitter produces must carry a fixup (the procedure record
	// only describes fixed calls).
	if target_off < 0 {
		return
	}
	off := call_rel32(&m.e)
	append(&m.helper_call_fixups, Call_Fixup{disp_offset = off, callee = target_off})
}

@(private)
helper_begin :: proc(m: ^Module_Builder) -> Proc_Builder {
	pb := Proc_Builder{m = m}
	push_r64(&m.e, .RBP)
	mov_r64_r64(&m.e, .RBP, .RSP)
	pb.frame_imm_offset = sub_rsp_imm32_fixed(&m.e)
	return pb
}

@(private)
helper_finish :: proc(m: ^Module_Builder, pb: ^Proc_Builder) {
	mov_r64_r64(&m.e, .RSP, .RBP)
	pop_r64(&m.e, .RBP)
	ret(&m.e)
	helper_patch_labels(m, pb)
	patch_u32(&m.e, pb.frame_imm_offset, u32(align_frame(pb.frame_used)))
	delete(pb.labels)
	delete(pb.jump_fixups)
}

@(private)
ensure_hash_bytes_helper :: proc(m: ^Module_Builder) -> int {
	if m.hash_bytes_off >= 0 {
		return m.hash_bytes_off
	}
	off_start := len(m.e.code)
	m.hash_bytes_off = off_start
	e := &m.e
	// The helper is emitted once but runs in every caller's frame: never
	// re-encode its frame accesses through the emitting procedure's arena.
	prev_arena_top := e.arena_top
	e.arena_top = 0
	defer e.arena_top = prev_arena_top
	pb := Proc_Builder{m = m}
	// The reference's default_hasher_fixed: mix 8-byte words with a 128-bit
	// multiply fold, then the seed, then clear the top bit and avoid 0.
	// RDI=ptr, RSI=seed, RDX=len
	lab_ge8 := new_label(&pb)
	lab_tail8 := new_label(&pb)
	lab_after8 := new_label(&pb)
	lab_ge4 := new_label(&pb)
	lab_less4 := new_label(&pb)
	lab_finish := new_label(&pb)
	lab_nonzero := new_label(&pb)
	lab_loop8 := new_label(&pb)
	mov_r64_r64(e, .RAX, .RDX) // h = N
	mov_r64_r64(e, .R10, .RDI) // p
	mov_r64_imm64(e, .R8, 0x9e3779b97f4a7c15) // HASH_K0
	mov_r64_imm64(e, .R9, 0xbf58476d1ce4e5b9) // HASH_K1
	mov_r64_r64(e, .R11, .RDX) // remaining
	cmp_r64_imm32(e, .RDX, 8)
	emit_jcc(&pb, .AE, lab_ge8)
	cmp_r64_imm32(e, .RDX, 4)
	emit_jcc(&pb, .AE, lab_ge4)
	emit_jmp(&pb, lab_less4)
	bind_label(&pb, lab_ge8)
	bind_label(&pb, lab_loop8)
	cmp_r64_imm32(e, .R11, 8)
	emit_jcc(&pb, .B, lab_tail8)
	mov_r64_m64(e, .RCX, .R10, 0)
	xor_r64_r64(e, .RAX, .RCX)
	mul_r64(e, .R8)
	xor_r64_r64(e, .RAX, .RDX)
	add_r64_imm32(e, .R10, 8)
	sub_r64_imm32(e, .R11, 8)
	emit_jmp(&pb, lab_loop8)
	bind_label(&pb, lab_tail8)
	test_r64_r64(e, .R11, .R11)
	emit_jcc(&pb, .E, lab_after8)
	// N % 8 != 0: fold the last full word ending at p + N.
	add_r64_r64(e, .R10, .R11)
	mov_r64_m64(e, .RCX, .R10, -8)
	xor_r64_r64(e, .RAX, .RCX)
	mul_r64(e, .R8)
	xor_r64_r64(e, .RAX, .RDX)
	bind_label(&pb, lab_after8)
	emit_jmp(&pb, lab_finish)

	bind_label(&pb, lab_ge4)
	// lo = u32[p], hi = u32[p+N-4]; h = fold(h ~ (lo | hi<<32))
	mov_r32_m32(e, .RCX, .R10, 0)
	mov_r64_r64(e, .R11, .RDX)
	add_r64_r64(e, .R11, .R10)
	mov_r32_m32(e, .RDX, .R11, -4)
	shl_r64_imm8(e, .RDX, 32)
	or_r64_r64(e, .RCX, .RDX)
	xor_r64_r64(e, .RAX, .RCX)
	mul_r64(e, .R8)
	xor_r64_r64(e, .RAX, .RDX)
	emit_jmp(&pb, lab_finish)

	bind_label(&pb, lab_less4)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(&pb, .E, lab_finish)
	// b0 = p[0], b1 = p[N/2], b2 = p[N-1]; h = fold(h ~ (b0 | b1<<8 | b2<<16))
	movzx_r64_m8(e, .RCX, .R10, 0)
	mov_r64_r64(e, .R11, .RDX)
	shr_r64_imm8(e, .R11, 1)
	add_r64_r64(e, .R11, .R10)
	movzx_r64_m8(e, .R11, .R11, 0)
	shl_r64_imm8(e, .R11, 8)
	or_r64_r64(e, .RCX, .R11)
	mov_r64_r64(e, .R11, .RDX)
	add_r64_r64(e, .R11, .R10)
	movzx_r64_m8(e, .R11, .R11, -1)
	shl_r64_imm8(e, .R11, 16)
	or_r64_r64(e, .RCX, .R11)
	xor_r64_r64(e, .RAX, .RCX)
	mul_r64(e, .R8)
	xor_r64_r64(e, .RAX, .RDX)

	bind_label(&pb, lab_finish)
	// h = fold(h ~ seed, K1); mask; avoid 0
	xor_r64_r64(e, .RAX, .RSI)
	mul_r64(e, .R9)
	xor_r64_r64(e, .RAX, .RDX)
	mov_r64_imm64(e, .RCX, 0x7fffffffffffffff)
	and_r64_r64(e, .RAX, .RCX)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(&pb, .NE, lab_nonzero)
	mov_r32_imm32(e, .RAX, 1)
	bind_label(&pb, lab_nonzero)
	ret(e)
	helper_patch_labels(m, &pb)
	delete(pb.labels)
	delete(pb.jump_fixups)
	return off_start
}

@(private)
ensure_eq_bytes_helper :: proc(m: ^Module_Builder) -> int {
	if m.eq_bytes_off >= 0 {
		return m.eq_bytes_off
	}
	off_start := len(m.e.code)
	m.eq_bytes_off = off_start
	e := &m.e
	// The helper is emitted once but runs in every caller's frame: never
	// re-encode its frame accesses through the emitting procedure's arena.
	prev_arena_top := e.arena_top
	e.arena_top = 0
	defer e.arena_top = prev_arena_top
	pb := Proc_Builder{m = m}
	loop := new_label(&pb)
	done := new_label(&pb)
	eq := new_label(&pb)
	neq := new_label(&pb)
	// RDI=lhs, RSI=rhs, RDX=len
	bind_label(&pb, loop)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(&pb, .E, eq)
	movzx_r32_m8(e, .RAX, .RDI, 0)
	movzx_r32_m8(e, .RCX, .RSI, 0)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(&pb, .NE, neq)
	add_r64_imm32(e, .RDI, 1)
	add_r64_imm32(e, .RSI, 1)
	sub_r64_imm32(e, .RDX, 1)
	emit_jmp(&pb, loop)
	bind_label(&pb, eq)
	mov_r32_imm32(e, .RAX, 1)
	emit_jmp(&pb, done)
	bind_label(&pb, neq)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(&pb, done)
	ret(e)
	helper_patch_labels(m, &pb)
	delete(pb.labels)
	delete(pb.jump_fixups)
	return off_start
}

// Per-thread storage for thread-local globals. The helper takes a byte
// offset in RDI and returns the address of that offset inside the calling
// thread's block (allocated with mmap and initialized from the template on
// first use). A small registry in .data maps gettid() to blocks; lookups are
// serialized with a spinlock. Preserves rbx/r12-r15; clobbers caller-saved.
@(private)
ensure_tls_addr_helper :: proc(m: ^Module_Builder) -> int {
	if m.tls_addr_off >= 0 {
		return m.tls_addr_off
	}
	off_start := len(m.e.code)
	m.tls_addr_off = off_start
	e := &m.e
	// The helper is emitted once but runs in every caller's frame: never
	// re-encode its frame accesses through the emitting procedure's arena.
	prev_arena_top := e.arena_top
	e.arena_top = 0
	defer e.arena_top = prev_arena_top
	pb := Proc_Builder{m = m}
	lab_lock := new_label(&pb)
	lab_scan := new_label(&pb)
	lab_alloc := new_label(&pb)
	lab_found := new_label(&pb)
	lab_fallback := new_label(&pb)
	lab_fb_template := new_label(&pb)
	lab_unlock := new_label(&pb)
	push_r64(e, .RBX)
	push_r64(e, .R12)
	push_r64(e, .R13)
	push_r64(e, .R14)
	push_r64(e, .R15)
	mov_r64_r64(e, .R13, .RDI)
	// gettid
	mov_r32_imm32(e, .RAX, 186)
	syscall(e)
	mov_r64_r64(e, .R12, .RAX)
	bind_label(&pb, lab_lock)
	mov_r32_imm32(e, .RAX, 1)
	peep_kill(e, .RAX)
	append(&e.code, 0xF0, 0x48, 0x87, 0x05) // lock xchg [rip+disp32], rax
	lock_disp := len(e.code)
	emit_u32(e, 0)
	append(&m.relocations, elf.Relocation{offset = u64(lock_disp), kind = .PC32, target = .Data, addend = i64(m.tls_lock_off) - 4})
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(&pb, .NE, lab_lock)
	reg_off := lea_rax_rip(e)
	append(&m.relocations, elf.Relocation{offset = u64(reg_off), kind = .PC32, target = .Data, addend = i64(m.tls_registry_off) - 4})
	mov_r64_r64(e, .R14, .RAX)
	xor_r32_r32(e, .RCX, .RCX)
	bind_label(&pb, lab_scan)
	mov_r64_imm64(e, .RDX, 8192)
	cmp_r64_r64(e, .RCX, .RDX)
	emit_jcc(&pb, .GE, lab_fallback)
	mov_r64_r64(e, .RDX, .RCX)
	shl_r64_imm8(e, .RDX, 4)
	add_r64_r64(e, .RDX, .R14)
	mov_r64_m64(e, .RAX, .RDX, 0)
	cmp_r64_r64(e, .RAX, .R12)
	emit_jcc(&pb, .E, lab_found)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(&pb, .E, lab_alloc)
	add_r64_imm32(e, .RCX, 1)
	emit_jmp(&pb, lab_scan)
	bind_label(&pb, lab_alloc)
	mov_r64_r64(e, .RDX, .RCX)
	shl_r64_imm8(e, .RDX, 4)
	add_r64_r64(e, .RDX, .R14)
	mov_r64_r64(e, .RBX, .RDX) // entry ptr survives syscall
	// mmap(0, block_size, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0)
	xor_r32_r32(e, .RDI, .RDI)
	mov_r32_imm32(e, .RSI, u32(m.tls_block_size))
	mov_r32_imm32(e, .RDX, 3)
	mov_r64_imm64(e, .R10, 0x22)
	mov_r64_imm64(e, .R8, 0xFFFF_FFFF_FFFF_FFFF)
	xor_r32_r32(e, .R9, .R9)
	mov_r32_imm32(e, .RAX, 9)
	syscall(e)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(&pb, .S, lab_fallback)
	mov_r64_r64(e, .R15, .RAX)
	mov_m64_r64(e, .RBX, 0, .R12)
	mov_m64_r64(e, .RBX, 8, .R15)
	tpl_off := lea_rax_rip(e)
	append(&m.relocations, elf.Relocation{offset = u64(tpl_off), kind = .PC32, target = .Data, addend = i64(m.tls_template_off) - 4})
	mov_r64_r64(e, .RSI, .RAX)
	mov_r64_r64(e, .RDI, .R15)
	mov_r64_imm64(e, .RCX, u64(m.tls_template_size))
	append(&e.code, 0xF3, 0xA4) // rep movsb
	emit_jmp(&pb, lab_unlock)
	bind_label(&pb, lab_fallback)
	// Registry full: allocate a private (unregistered) block rather than
	// sharing the template, so threads cannot corrupt each other's TLS.
	xor_r32_r32(e, .RDI, .RDI)
	mov_r32_imm32(e, .RSI, u32(m.tls_block_size))
	mov_r32_imm32(e, .RDX, 3)
	mov_r64_imm64(e, .R10, 0x22)
	mov_r64_imm64(e, .R8, 0xFFFF_FFFF_FFFF_FFFF)
	xor_r32_r32(e, .R9, .R9)
	mov_r32_imm32(e, .RAX, 9)
	syscall(e)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(&pb, .S, lab_fb_template)
	mov_r64_r64(e, .R15, .RAX)
	fb_off := lea_rax_rip(e)
	append(&m.relocations, elf.Relocation{offset = u64(fb_off), kind = .PC32, target = .Data, addend = i64(m.tls_template_off) - 4})
	mov_r64_r64(e, .RSI, .RAX)
	mov_r64_r64(e, .RDI, .R15)
	mov_r64_imm64(e, .RCX, u64(m.tls_template_size))
	append(&e.code, 0xF3, 0xA4) // rep movsb
	emit_jmp(&pb, lab_unlock)
	bind_label(&pb, lab_fb_template)
	fb_tpl_off := lea_rax_rip(e)
	append(&m.relocations, elf.Relocation{offset = u64(fb_tpl_off), kind = .PC32, target = .Data, addend = i64(m.tls_template_off) - 4})
	mov_r64_r64(e, .R15, .RAX)
	emit_jmp(&pb, lab_unlock)
	bind_label(&pb, lab_found)
	mov_r64_r64(e, .RDX, .RCX)
	shl_r64_imm8(e, .RDX, 4)
	add_r64_r64(e, .RDX, .R14)
	mov_r64_m64(e, .R15, .RDX, 8)
	bind_label(&pb, lab_unlock)
	unlk_off := lea_rax_rip(e)
	append(&m.relocations, elf.Relocation{offset = u64(unlk_off), kind = .PC32, target = .Data, addend = i64(m.tls_lock_off) - 4})
	xor_r32_r32(e, .RCX, .RCX)
	mov_m64_r64(e, .RAX, 0, .RCX)
	mov_r64_r64(e, .RAX, .R15)
	add_r64_r64(e, .RAX, .R13)
	pop_r64(e, .R15)
	pop_r64(e, .R14)
	pop_r64(e, .R13)
	pop_r64(e, .R12)
	pop_r64(e, .RBX)
	ret(e)
	helper_patch_labels(m, &pb)
	delete(pb.labels)
	delete(pb.jump_fixups)
	return off_start
}

@(private)
emit_tls_addr :: proc(p: ^Proc_Builder, global_index: int) {
	p.m.tls_refs += 1
	append(&p.m.tls_used, global_index)
	e := &p.m.e
	if !p.m.freestanding && !p.m.shared {
		// Dynamic executable: the loader places this module's PT_TLS block
		// immediately below the thread pointer, so a thread-local address is
		// a single fs-relative load at a link-time offset.
		//
		// The offset is left for the linker: archive members may append their
		// own TLS to the block, which moves the base the offset is relative
		// to. The addend carries this variable's offset in the template.
		peep_kill(e, .RAX)
		append(&e.code, 0x64, 0x48, 0x8B, 0x04, 0x25, 0, 0, 0, 0) // mov rax, fs:[0]
		// lea rax, [rax+disp32] with an explicit 32-bit displacement: the
		// encoder would shrink a zero displacement, and the linker patches it.
		peep_kill(e, .RAX)
		append(&e.code, 0x48, 0x8D, 0x80, 0, 0, 0, 0)
		lea_off := len(e.code) - 4
		append(&p.m.relocations, elf.Relocation{
			offset = u64(lea_off),
			kind = .Tpoff32,
			target = .Tls,
			addend = i64(p.m.tls_offsets[global_index]),
		})
		return
	}
	push_r64(e, .RCX)
	push_r64(e, .RSI)
	push_r64(e, .RDX)
	push_r64(e, .R8)
	push_r64(e, .R9)
	push_r64(e, .R10)
	push_r64(e, .R11)
	mov_r64_imm64(e, .RDI, u64(p.m.tls_offsets[global_index]))
	helper_call(p.m, ensure_tls_addr_helper(p.m))
	pop_r64(e, .R11)
	pop_r64(e, .R10)
	pop_r64(e, .R9)
	pop_r64(e, .R8)
	pop_r64(e, .RDX)
	pop_r64(e, .RSI)
	pop_r64(e, .RCX)
}

// global_section is the ELF section a global's storage lives in: @(rodata)
// globals are placed in the read-only image (see the layout in
// emit_module_full), everything else in .data.
@(private)
global_section :: proc(m: ^Module_Builder, global_index: int) -> elf.Reloc_Target {
	if global_index >= 0 && global_index < len(m.program.globals) && m.program.globals[global_index].is_rodata && !m.program.globals[global_index].is_thread_local {
		return .Rodata
	}
	return .Data
}

@(private)
emit_global_addr_to_rax :: proc(p: ^Proc_Builder, global_index: int) {
	if p.m.program.globals[global_index].is_foreign {
		// Address of an imported data symbol: load it from its GOT slot.
		g_fg := &p.m.program.globals[global_index]
		sym_fg := g_fg.foreign_link_name
		if sym_fg == "" {
			sym_fg = g_fg.name
		}
		sym_fg = foreign_symbol_name(sym_fg)
		peep_kill(&p.m.e, .RAX)
		append(&p.m.e.code, 0x48, 0x8B, 0x05) // mov rax, [rip+disp32]
		off_fg := len(p.m.e.code)
		emit_u32(&p.m.e, 0)
		append(&p.m.relocations, elf.Relocation{
			offset = u64(off_fg),
			kind = .GOTPCREL,
			target = .Symbol,
			symbol = sym_fg,
			addend = -4,
		})
		return
	}
	if p.m.program.globals[global_index].is_thread_local {
		emit_tls_addr(p, global_index)
		return
	}
	e := &p.m.e
	off := lea_rax_rip(e)
	append(&p.m.relocations, elf.Relocation{
		offset = u64(off),
		kind = .PC32,
		target = global_section(p.m, global_index),
		addend = i64(p.m.global_offsets[global_index]) - 4,
	})
}

@(private)
ensure_hash_cstr_helper :: proc(m: ^Module_Builder) -> int {
	if m.hash_cstr_off >= 0 {
		return m.hash_cstr_off
	}
	hb := ensure_hash_bytes_helper(m)
	off_start := len(m.e.code)
	m.hash_cstr_off = off_start
	e := &m.e
	// The helper is emitted once but runs in every caller's frame: never
	// re-encode its frame accesses through the emitting procedure's arena.
	prev_arena_top := e.arena_top
	e.arena_top = 0
	defer e.arena_top = prev_arena_top
	pb := Proc_Builder{m = m}
	loop := new_label(&pb)
	done := new_label(&pb)
	// RDI=ptr, RSI=seed: hash the bytes before the terminating NUL exactly
	// like the reference's default_hasher_cstring (cstring_len, then
	// default_hasher_fixed). A nil cstring has length 0.
	mov_r64_r64(e, .RAX, .RDI)
	test_r64_r64(e, .RDI, .RDI)
	emit_jcc(&pb, .E, done)
	bind_label(&pb, loop)
	movzx_r32_m8(e, .RCX, .RAX, 0)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(&pb, .E, done)
	add_r64_imm32(e, .RAX, 1)
	emit_jmp(&pb, loop)
	bind_label(&pb, done)
	sub_r64_r64(e, .RAX, .RDI)
	mov_r64_r64(e, .RDX, .RAX)
	helper_call(m, hb)
	ret(e)
	helper_patch_labels(m, &pb)
	delete(pb.labels)
	delete(pb.jump_fixups)
	return off_start
}

@(private)
ensure_hash_cstr16_helper :: proc(m: ^Module_Builder) -> int {
	if m.hash_cstr16_off >= 0 {
		return m.hash_cstr16_off
	}
	hb := ensure_hash_bytes_helper(m)
	off_start := len(m.e.code)
	m.hash_cstr16_off = off_start
	e := &m.e
	// The helper is emitted once but runs in every caller's frame: never
	// re-encode its frame accesses through the emitting procedure's arena.
	prev_arena_top := e.arena_top
	e.arena_top = 0
	defer e.arena_top = prev_arena_top
	pb := Proc_Builder{m = m}
	loop := new_label(&pb)
	done := new_label(&pb)
	// RDI=ptr, RSI=seed: a cstring16 hashes as its units' bytes (the
	// reference's default_hasher_cstring16), i.e. `len*2` bytes of the
	// zero-terminated UTF-16 data.
	test_r64_r64(e, .RDI, .RDI)
	emit_jcc(&pb, .E, done)
	mov_r64_r64(e, .RAX, .RDI)
	bind_label(&pb, loop)
	movzx_r64_m16(e, .RCX, .RAX, 0)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(&pb, .E, done)
	add_r64_imm32(e, .RAX, 2)
	emit_jmp(&pb, loop)
	bind_label(&pb, done)
	sub_r64_r64(e, .RAX, .RDI)
	mov_r64_r64(e, .RDX, .RAX)
	helper_call(m, hb)
	ret(e)
	helper_patch_labels(m, &pb)
	delete(pb.labels)
	delete(pb.jump_fixups)
	return off_start
}

@(private)
ensure_eq_cstr_helper :: proc(m: ^Module_Builder) -> int {
	if m.eq_cstr_off >= 0 {
		return m.eq_cstr_off
	}
	off_start := len(m.e.code)
	m.eq_cstr_off = off_start
	e := &m.e
	// The helper is emitted once but runs in every caller's frame: never
	// re-encode its frame accesses through the emitting procedure's arena.
	prev_arena_top := e.arena_top
	e.arena_top = 0
	defer e.arena_top = prev_arena_top
	pb := Proc_Builder{m = m}
	loop := new_label(&pb)
	done := new_label(&pb)
	eq := new_label(&pb)
	neq := new_label(&pb)
	// RDI=lhs cstring ptr, RSI=rhs cstring ptr
	// Match the official cstring_eq: equal pointers are equal, and a nil
	// pointer only equals another nil pointer (not a non-nil empty string).
	cmp_r64_r64(e, .RDI, .RSI)
	emit_jcc(&pb, .E, eq)
	test_r64_r64(e, .RDI, .RDI)
	emit_jcc(&pb, .E, neq)
	test_r64_r64(e, .RSI, .RSI)
	emit_jcc(&pb, .E, neq)
	bind_label(&pb, loop)
	movzx_r32_m8(e, .RAX, .RDI, 0)
	movzx_r32_m8(e, .RCX, .RSI, 0)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(&pb, .NE, neq)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(&pb, .E, eq)
	add_r64_imm32(e, .RDI, 1)
	add_r64_imm32(e, .RSI, 1)
	emit_jmp(&pb, loop)
	bind_label(&pb, eq)
	mov_r32_imm32(e, .RAX, 1)
	emit_jmp(&pb, done)
	bind_label(&pb, neq)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(&pb, done)
	ret(e)
	helper_patch_labels(m, &pb)
	delete(pb.labels)
	delete(pb.jump_fixups)
	return off_start
}

@(private)
ensure_eq_cstr16_helper :: proc(m: ^Module_Builder) -> int {
	if m.eq_cstr16_off >= 0 {
		return m.eq_cstr16_off
	}
	off_start := len(m.e.code)
	m.eq_cstr16_off = off_start
	e := &m.e
	// The helper is emitted once but runs in every caller's frame: never
	// re-encode its frame accesses through the emitting procedure's arena.
	prev_arena_top := e.arena_top
	e.arena_top = 0
	defer e.arena_top = prev_arena_top
	pb := Proc_Builder{m = m}
	loop := new_label(&pb)
	done := new_label(&pb)
	eq := new_label(&pb)
	neq := new_label(&pb)
	// RDI=lhs cstring16 ptr, RSI=rhs cstring16 ptr, compared as u16 units.
	cmp_r64_r64(e, .RDI, .RSI)
	emit_jcc(&pb, .E, eq)
	test_r64_r64(e, .RDI, .RDI)
	emit_jcc(&pb, .E, neq)
	test_r64_r64(e, .RSI, .RSI)
	emit_jcc(&pb, .E, neq)
	bind_label(&pb, loop)
	movzx_r64_m16(e, .RAX, .RDI, 0)
	movzx_r64_m16(e, .RCX, .RSI, 0)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(&pb, .NE, neq)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(&pb, .E, eq)
	add_r64_imm32(e, .RDI, 2)
	add_r64_imm32(e, .RSI, 2)
	emit_jmp(&pb, loop)
	bind_label(&pb, eq)
	mov_r32_imm32(e, .RAX, 1)
	emit_jmp(&pb, done)
	bind_label(&pb, neq)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(&pb, done)
	ret(e)
	helper_patch_labels(m, &pb)
	delete(pb.labels)
	delete(pb.jump_fixups)
	return off_start
}

// ensure_memcmp_helper emits (once per class key) the shared content-compare
// helper the SSA backend's Mem_Cmp selects to (M8.127). Internal ABI:
// RDI = a data, RSI = b data, RDX = a length, RCX = b length (units), and
// RAX returns -1/0/1. Only caller-saved registers are touched. Lex compares
// unsigned units (a shorter prefix sorts first); the one-byte form first
// walks whole words so long strings stay fast. C_Str ignores the lengths:
// nil sorts first, then units (bytes, or 16-bit units for cstring16) until
// a zero unit.
@(private)
ensure_memcmp_helper :: proc(m: ^Module_Builder, key: int) -> int {
	if off, ok := m.memcmp_offsets[key]; ok {
		return off
	}
	off_start := len(m.e.code)
	m.memcmp_offsets[key] = off_start
	e := &m.e
	// The helper is emitted once but runs in every caller's frame: never
	// re-encode its frame accesses through the emitting procedure's arena.
	prev_arena_top := e.arena_top
	e.arena_top = 0
	defer e.arena_top = prev_arena_top
	pb := Proc_Builder{m = m}
	mode := ir.Mem_Cmp_Mode(key / 256)
	unit := key % 256
	less_l := new_label(&pb)
	greater_l := new_label(&pb)
	equal_l := new_label(&pb)
	done_l := new_label(&pb)
	if mode == .C_Str {
		loop_l := new_label(&pb)
		cmp_r64_r64(e, .RDI, .RSI)
		emit_jcc(&pb, .E, equal_l)
		test_r64_r64(e, .RDI, .RDI)
		emit_jcc(&pb, .E, less_l)
		test_r64_r64(e, .RSI, .RSI)
		emit_jcc(&pb, .E, greater_l)
		bind_label(&pb, loop_l)
		switch unit {
		case 1:
			movzx_r32_m8(e, .RAX, .RDI, 0)
			movzx_r32_m8(e, .R9, .RSI, 0)
		case 2:
			movzx_r64_m16(e, .RAX, .RDI, 0)
			movzx_r64_m16(e, .R9, .RSI, 0)
		case 4:
			mov_r32_m32(e, .RAX, .RDI, 0)
			mov_r32_m32(e, .R9, .RSI, 0)
		case:
			mov_r64_m64(e, .RAX, .RDI, 0)
			mov_r64_m64(e, .R9, .RSI, 0)
		}
		cmp_r64_r64(e, .RAX, .R9)
		emit_jcc(&pb, .B, less_l)
		emit_jcc(&pb, .A, greater_l)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(&pb, .E, equal_l)
		add_r64_imm32(e, .RDI, u32(unit))
		add_r64_imm32(e, .RSI, u32(unit))
		emit_jmp(&pb, loop_l)
	} else {
		header_l := new_label(&pb)
		if unit == 1 {
			// Whole-word fast path: while both sides hold a full word,
			// compare eight bytes at once; on a differing word the byte
			// loop resumes at the same pointers (earlier words matched).
			word_l := new_label(&pb)
			bind_label(&pb, word_l)
			cmp_r64_imm32(e, .RDX, 8)
			emit_jcc(&pb, .B, header_l)
			cmp_r64_imm32(e, .RCX, 8)
			emit_jcc(&pb, .B, header_l)
			mov_r64_m64(e, .R8, .RDI, 0)
			mov_r64_m64(e, .R9, .RSI, 0)
			cmp_r64_r64(e, .R8, .R9)
			emit_jcc(&pb, .NE, header_l)
			add_r64_imm32(e, .RDI, 8)
			add_r64_imm32(e, .RSI, 8)
			sub_r64_imm32(e, .RDX, 8)
			sub_r64_imm32(e, .RCX, 8)
			emit_jmp(&pb, word_l)
		}
		left_done_l := new_label(&pb)
		bind_label(&pb, header_l)
		test_r64_r64(e, .RDX, .RDX)
		emit_jcc(&pb, .E, left_done_l)
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(&pb, .E, greater_l)
		switch unit {
		case 1:
			movzx_r32_m8(e, .RAX, .RDI, 0)
			movzx_r32_m8(e, .R9, .RSI, 0)
		case 2:
			movzx_r64_m16(e, .RAX, .RDI, 0)
			movzx_r64_m16(e, .R9, .RSI, 0)
		case 4:
			mov_r32_m32(e, .RAX, .RDI, 0)
			mov_r32_m32(e, .R9, .RSI, 0)
		case:
			mov_r64_m64(e, .RAX, .RDI, 0)
			mov_r64_m64(e, .R9, .RSI, 0)
		}
		cmp_r64_r64(e, .RAX, .R9)
		emit_jcc(&pb, .B, less_l)
		emit_jcc(&pb, .A, greater_l)
		add_r64_imm32(e, .RDI, u32(unit))
		add_r64_imm32(e, .RSI, u32(unit))
		sub_r64_imm32(e, .RDX, 1)
		sub_r64_imm32(e, .RCX, 1)
		emit_jmp(&pb, header_l)
		bind_label(&pb, left_done_l)
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(&pb, .NE, less_l)
		emit_jmp(&pb, equal_l)
	}
	bind_label(&pb, less_l)
	mov_r64_imm64(e, .RAX, 0xFFFF_FFFF_FFFF_FFFF)
	emit_jmp(&pb, done_l)
	bind_label(&pb, greater_l)
	mov_r32_imm32(e, .RAX, 1)
	emit_jmp(&pb, done_l)
	bind_label(&pb, equal_l)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(&pb, done_l)
	ret(e)
	helper_patch_labels(m, &pb)
	delete(pb.labels)
	delete(pb.jump_fixups)
	return off_start
}

@(private)
type_raw_key_safe :: proc(tt: ^types.Table, tid: types.ID, depth: int = 0) -> bool {
	if depth > 16 {
		return false
	}
	k := types.kind_of(tt, tid)
	#partial switch k {
	case .Bool, .U8, .I8, .U16, .I16, .U32, .I32, .U64, .I64, .Int, .I128, .U128, .Typeid, .Pointer, .Multi_Pointer, .Rawptr, .Bit_Set:
		return true
	case .F16, .F32, .F64:
		// Floats compare equal across signed zeros: the hash and the
		// equality of a float (or a vector of floats) must normalize.
		return false
	case .Array:
		return type_raw_key_safe(tt, types.elem_of(tt, tid), depth + 1)
	case .Struct:
		// Structs can contain padding; compare/hash field by field instead,
		// unless `#simple` promises the raw bytes are the value's identity.
		return types.struct_data(tt, tid).is_simple
	}
	return false
}

// type_core strips distinct layers, like the reference's core_type (bounded
// against a malformed distinct cycle).
@(private)
type_core :: proc(tt: ^types.Table, tid: types.ID) -> types.ID {
	cur := tid
	for _ in 0 ..< 1024 {
		if !types.is_distinct(tt, cur) {
			break
		}
		next := types.elem_of(tt, cur)
		if next == cur || next <= 0 {
			break
		}
		cur = next
	}
	return cur
}

// is_type_simple_compare: the type's bytes (padding included) can be hashed
// as-is. Mirrors the reference compiler's types.cpp rule. A `#simple` struct
// promises its fields are (nearly) simple-comparable, so it is raw-compared
// even when a field (a float) is not simple on its own.
@(private)
type_simple_compare :: proc(tt: ^types.Table, tid: types.ID, depth: int = 0) -> bool {
	if depth > 1024 {
		return false
	}
	id := type_core(tt, tid)
	info := types.info_of(tt, id)
	#partial switch info.kind {
	case .Bool, .U8, .I8, .U16, .I16, .U32, .I32, .U64, .I64, .Int, .I128, .U128, .Rawptr, .Typeid:
		return true
	case .Pointer, .Multi_Pointer, .Soa_Pointer, .Procedure, .Bit_Set:
		return true
	case .Array, .Simd, .Matrix:
		return type_simple_compare(tt, info.elem, depth + 1)
	case .Struct:
		if info.soa_kind != 0 {
			return false
		}
		if types.struct_data(tt, id).is_simple {
			return true
		}
		for f in types.struct_data(tt, id).fields {
			if !type_simple_compare(tt, f.type, depth + 1) {
				return false
			}
		}
		return true
	case .Union:
		ud := types.union_data(tt, id)
		for v in ud.variants {
			if !type_simple_compare(tt, v, depth + 1) {
				return false
			}
		}
		return len(ud.variants) == 1
	}
	return false
}

// call hasher(data + field_off, seed), keeping the returned seed.
@(private)
emit_hasher_call :: proc(m: ^Module_Builder, target: int, data_slot, seed_slot, field_off: int) {
	if target < 0 {
		return
	}
	e := &m.e
	mov_r64_m64(e, .RDI, .RBP, -i32(data_slot))
	if field_off != 0 {
		add_r64_imm32(e, .RDI, u32(field_off))
	}
	mov_r64_m64(e, .RSI, .RBP, -i32(seed_slot))
	helper_call(m, target)
	mov_m64_r64(e, .RBP, -i32(seed_slot), .RAX)
}

// Per-type hasher helper (RDI=data, RSI=seed -> RAX), mirroring the official
// compiler's lb_hasher_proc_for_type: simple-compare types hash their raw
// bytes (padding included), structs hash each field in order (padding
// skipped), unions hash the active variant (nil leaves the seed untouched),
// arrays/matrices/SIMD vectors hash each element, strings hash their bytes,
// cstrings hash up to the NUL and floats widen to f64 through
// default_hasher_f64 (signed zeros hash as +0, NaN by bit pattern).
@(private)
ensure_type_hasher :: proc(m: ^Module_Builder, tid: types.ID) -> int {
	if off, ok := m.hasher_offsets[tid]; ok {
		return off
	}
	tt := &m.program.types
	base_tid_h := type_core(tt, tid)
	k := types.kind_of(tt, base_tid_h)
	info := types.info_of(tt, base_tid_h)
	size := types.size_of(tt, tid)
	if size < 0 {
		size = 0
	}
	simple := type_simple_compare(tt, tid)
	elem_hasher_off := -1
	field_hashers := make([dynamic]int, 0, 4)
	defer delete(field_hashers)
	variant_hashers := make([dynamic]int, 0, 4)
	defer delete(variant_hashers)
	variant_tags := make([dynamic]u64, 0, 4)
	defer delete(variant_tags)
	variant_tag_ok := make([dynamic]bool, 0, 4)
	defer delete(variant_tag_ok)
	hb_off := -1
	hc_off := -1
	hc16_off := -1
	maybe_ptr := false
	if simple {
		hb_off = ensure_hash_bytes_helper(m)
	} else {
		#partial switch k {
		case .Array, .Simd, .Matrix:
			elem_hasher_off = ensure_type_hasher(m, info.elem)
		case .Struct:
			if info.soa_kind == 0 {
				for f in types.struct_data(tt, base_tid_h).fields {
					append(&field_hashers, ensure_type_hasher(m, f.type))
				}
			} else {
				hb_off = ensure_hash_bytes_helper(m)
			}
		case .Union:
			ud := types.union_data(tt, base_tid_h)
			maybe_ptr = types.union_is_tagless(tt, base_tid_h)
			for v in ud.variants {
				tag, ok := types.union_tag_for_variant(tt, base_tid_h, v)
				append(&variant_hashers, ensure_type_hasher(m, v))
				append(&variant_tags, tag)
				append(&variant_tag_ok, ok)
			}
		case .String:
			hb_off = ensure_hash_bytes_helper(m)
		case .CString:
			if info.string_encoding == 1 {
				hc16_off = ensure_hash_cstr16_helper(m)
			} else {
				hc_off = ensure_hash_cstr_helper(m)
			}
		case:
			hb_off = ensure_hash_bytes_helper(m)
		}
	}
	off_start := len(m.e.code)
	m.hasher_offsets[tid] = off_start
	e := &m.e
	pb := helper_begin(m)
	data_slot := alloc_temp(&pb, 8)
	seed_slot := alloc_temp(&pb, 8)
	mov_m64_r64(e, .RBP, -i32(data_slot), .RDI)
	mov_m64_r64(e, .RBP, -i32(seed_slot), .RSI)
	end_l := new_label(&pb)
	if simple {
		mov_r64_m64(e, .RDI, .RBP, -i32(data_slot))
		mov_r64_m64(e, .RSI, .RBP, -i32(seed_slot))
		mov_r64_imm64(e, .RDX, u64(size))
		helper_call(m, hb_off)
	} else {
		#partial switch k {
		case .Struct:
			if info.soa_kind == 0 {
				for f, fi in types.struct_data(tt, base_tid_h).fields {
					emit_hasher_call(m, field_hashers[fi], data_slot, seed_slot, f.offset)
				}
				mov_r64_m64(e, .RAX, .RBP, -i32(seed_slot))
			} else {
				// #soa columns can have padding between them: raw bytes
				// keep maps correct but are not oracle-identical.
				mov_r64_m64(e, .RDI, .RBP, -i32(data_slot))
				mov_r64_m64(e, .RSI, .RBP, -i32(seed_slot))
				mov_r64_imm64(e, .RDX, u64(size))
				helper_call(m, hb_off)
			}
		case .Union:
			if maybe_ptr {
				emit_hasher_call(m, variant_hashers[0], data_slot, seed_slot, 0)
			} else {
				case_labels := make([dynamic]int, 0, len(variant_hashers))
				defer delete(case_labels)
				mov_r64_m64(e, .RAX, .RBP, -i32(data_slot))
				emit_load_union_tag(e, tt, base_tid_h, .R10, .RAX, 0)
				for vi in 0 ..< len(variant_hashers) {
					l := new_label(&pb)
					append(&case_labels, l)
					if variant_tag_ok[vi] {
						mov_r64_imm64(e, .R11, variant_tags[vi])
						cmp_r64_r64(e, .R10, .R11)
						emit_jcc(&pb, .E, l)
					}
				}
				// nil (or an unknown tag) hashes as the untouched seed,
				// like the reference switch's default block.
				mov_r64_m64(e, .RAX, .RBP, -i32(seed_slot))
				emit_jmp(&pb, end_l)
				for vi in 0 ..< len(variant_hashers) {
					bind_label(&pb, case_labels[vi])
					emit_hasher_call(m, variant_hashers[vi], data_slot, seed_slot, 0)
					emit_jmp(&pb, end_l)
				}
			}
		case .Array, .Simd, .Matrix:
			idx_slot := alloc_temp(&pb, 8)
			xor_r32_r32(e, .RAX, .RAX)
			mov_m64_r64(e, .RBP, -i32(idx_slot), .RAX)
			loop_l := new_label(&pb)
			done_l := new_label(&pb)
			count := info.array_len
			elem_size := types.size_of(tt, info.elem)
			bind_label(&pb, loop_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(idx_slot))
			mov_r64_imm64(e, .RCX, u64(count))
			cmp_r64_r64(e, .RAX, .RCX)
			emit_jcc(&pb, .AE, done_l)
			mov_r64_m64(e, .RDI, .RBP, -i32(data_slot))
			mov_r64_m64(e, .RDX, .RBP, -i32(idx_slot))
			mov_r64_imm64(e, .R8, u64(elem_size))
			imul_r64_r64(e, .RDX, .R8)
			add_r64_r64(e, .RDI, .RDX)
			mov_r64_m64(e, .RSI, .RBP, -i32(seed_slot))
			helper_call(m, elem_hasher_off)
			mov_m64_r64(e, .RBP, -i32(seed_slot), .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(idx_slot))
			add_r64_imm32(e, .RAX, 1)
			mov_m64_r64(e, .RBP, -i32(idx_slot), .RAX)
			emit_jmp(&pb, loop_l)
			bind_label(&pb, done_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(seed_slot))
		case .String:
			mov_r64_m64(e, .RAX, .RBP, -i32(data_slot))
			mov_r64_m64(e, .RCX, .RAX, 8)
			mov_r64_m64(e, .RDI, .RAX, 0)
			mov_r64_m64(e, .RSI, .RBP, -i32(seed_slot))
			mov_r64_r64(e, .RDX, .RCX)
			// string16: `len` counts UTF-16 code units, the hasher takes bytes.
			if info.string_encoding == 1 {
				shl_r64_imm8(e, .RDX, 1)
			}
			helper_call(m, hb_off)
		case .CString:
			mov_r64_m64(e, .RDI, .RBP, -i32(data_slot))
			mov_r64_m64(e, .RDI, .RDI, 0)
			mov_r64_m64(e, .RSI, .RBP, -i32(seed_slot))
			if hc16_off >= 0 {
				helper_call(m, hc16_off)
			} else {
				helper_call(m, hc_off)
			}
		case .F16, .F32, .F64:
			// Widen to f64 like the reference's default_hasher_f64: signed
			// zeros hash as +0, NaN hashes its (widened) bit pattern.
			temp_h := alloc_temp(&pb, 8)
			bits_l := new_label(&pb)
			do_hash := new_label(&pb)
			mov_r64_m64(e, .RAX, .RBP, -i32(data_slot))
			if k == .F16 {
				movzx_r64_m16(e, .RAX, .RAX, 0)
				emit_f16_to_f32_bits_rax(&pb)
				movd_xmm_r32(e, .XMM0, .RAX)
				cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			} else if k == .F32 {
				movss_xmm_m32(e, .XMM0, .RAX, 0)
				cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			} else {
				movsd_xmm_m64(e, .XMM0, .RAX, 0)
			}
			xorpd_xmm_xmm(e, .XMM1, .XMM1)
			ucomisd_xmm_xmm(e, .XMM0, .XMM1)
			emit_jcc(&pb, .P, bits_l)
			emit_jcc(&pb, .NE, bits_l)
			xor_r32_r32(e, .RAX, .RAX)
			mov_m64_r64(e, .RBP, -i32(temp_h), .RAX)
			emit_jmp(&pb, do_hash)
			bind_label(&pb, bits_l)
			movsd_m64_xmm(e, .RBP, -i32(temp_h), .XMM0)
			bind_label(&pb, do_hash)
			lea_r64_m64(e, .RDI, .RBP, -i32(temp_h))
			mov_r64_m64(e, .RSI, .RBP, -i32(seed_slot))
			mov_r64_imm64(e, .RDX, 8)
			helper_call(m, hb_off)
		case .Complex64, .Complex128, .Quaternion64, .Quaternion128, .Quaternion256:
			// The reference hashes each component through default_hasher_f64
			// (widening f16/f32 components), one after another.
			components := 2
			if k == .Quaternion64 || k == .Quaternion128 || k == .Quaternion256 {
				components = 4
			}
			comp_size := size / components
			comp_hasher := ensure_type_hasher(m, info.elem)
			for i in 0 ..< components {
				emit_hasher_call(m, comp_hasher, data_slot, seed_slot, i * comp_size)
			}
			mov_r64_m64(e, .RAX, .RBP, -i32(seed_slot))
		case:
			mov_r64_m64(e, .RDI, .RBP, -i32(data_slot))
			mov_r64_m64(e, .RSI, .RBP, -i32(seed_slot))
			mov_r64_imm64(e, .RDX, u64(size))
			helper_call(m, hb_off)
		}
	}
	bind_label(&pb, end_l)
	helper_finish(m, &pb)
	return off_start
}

@(private)
ensure_type_equal :: proc(m: ^Module_Builder, tid: types.ID) -> int {
	if off, ok := m.equal_offsets[tid]; ok {
		return off
	}
	// Register a jmp stub before recursing into the field/variant/element
	// helpers and patch it to the body once emitted (after the
	// sub-helpers): a cyclic type graph (union -> struct -> []elem ->
	// elem struct -> the same union) re-enters this proc for `tid` while
	// the body is still being computed, and must find the stub instead of
	// recursing forever.
	stub_off := len(m.e.code)
	m.equal_offsets[tid] = stub_off
	stub_disp := jmp_rel32(&m.e)
	tt := &m.program.types
	base_tid_e := tid
	for types.is_distinct(tt, base_tid_e) {
		base_tid_e = types.elem_of(tt, base_tid_e)
	}
	k := types.kind_of(tt, base_tid_e)
	size := types.size_of(tt, tid)
	if size < 0 { size = 0 }
	elem_equal_off := -1
	slice_elem: types.ID
	field_equals := make([dynamic]int, 0, 4)
	defer delete(field_equals)
	variant_equals := make([dynamic]int, 0, 4)
	defer delete(variant_equals)
	variant_tags := make([dynamic]u64, 0, 4)
	defer delete(variant_tags)
	variant_tag_ok := make([dynamic]bool, 0, 4)
	defer delete(variant_tag_ok)
	maybe_ptr := false
	eqb_off := -1
	eqc_off := -1
	eqc16_off := -1
	raw_safe := type_raw_key_safe(tt, tid)
	if k == .Array || k == .Simd {
		if raw_safe {
			eqb_off = ensure_eq_bytes_helper(m)
		} else {
			elem := types.elem_of(tt, base_tid_e)
			elem_equal_off = ensure_type_equal(m, elem)
		}
	} else if k == .Struct {
		data := types.struct_data(tt, tid)
		if data.is_simple {
			// `#simple`: raw bytes are the value's identity (padding included).
			eqb_off = ensure_eq_bytes_helper(m)
		} else {
			for f in data.fields {
				if types.size_of(tt, f.type) > 0 {
					append(&field_equals, ensure_type_equal(m, f.type))
				} else {
					append(&field_equals, -1)
				}
			}
		}
	} else if k == .String {
		eqb_off = ensure_eq_bytes_helper(m)
	} else if k == .CString {
		if types.info_of(tt, base_tid_e).string_encoding == 1 {
			eqc16_off = ensure_eq_cstr16_helper(m)
		} else {
			eqc_off = ensure_eq_cstr_helper(m)
		}
	} else if k == .Union {
		// A union equals another by comparing the tag and then the active
		// variant with its own equality (the variant payload starts at
		// offset 0). This mirrors the reference's equal proc for unions and
		// keeps equality consistent with the union hasher (tag + active
		// variant), so raw padding bytes never participate.
		ud := types.union_data(tt, base_tid_e)
		maybe_ptr = types.union_is_tagless(tt, base_tid_e)
		for v in ud.variants {
			tag, tag_ok := types.union_tag_for_variant(tt, base_tid_e, v)
			append(&variant_equals, ensure_type_equal(m, v))
			append(&variant_tags, tag)
			append(&variant_tag_ok, tag_ok)
		}
	} else if k == .Slice || k == .Dynamic {
		// Element-wise deep equality, mirroring the inline expansion: the
		// slice header words (data pointer, len, cap) are not the value.
		slice_elem = types.elem_of(tt, base_tid_e)
		elem_equal_off = ensure_type_equal(m, slice_elem)
	} else {
		eqb_off = ensure_eq_bytes_helper(m)
	}
	body_off := len(m.e.code)
	patch_u32(&m.e, stub_disp, u32(i32(body_off - (stub_disp + 4))))
	off_start := stub_off
	e := &m.e
	pb := helper_begin(m)
	lhs_slot := alloc_temp(&pb, 8)
	rhs_slot := alloc_temp(&pb, 8)
	mov_m64_r64(e, .RBP, -i32(lhs_slot), .RDI)
	mov_m64_r64(e, .RBP, -i32(rhs_slot), .RSI)
	if k == .String {
		false_l := new_label(&pb)
		done_l := new_label(&pb)
		mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
		mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
		mov_r64_m64(e, .RAX, .RDI, 8)
		mov_r64_m64(e, .RCX, .RSI, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(&pb, .NE, false_l)
		mov_r64_m64(e, .R8, .RDI, 0)
		mov_r64_m64(e, .R9, .RSI, 0)
		mov_r64_r64(e, .RDX, .RAX)
		// string16: `len` counts UTF-16 code units, the bytes are 2 each.
		if types.info_of(tt, base_tid_e).string_encoding == 1 {
			shl_r64_imm8(e, .RDX, 1)
		}
		mov_r64_r64(e, .RDI, .R8)
		mov_r64_r64(e, .RSI, .R9)
		helper_call(m, eqb_off)
		emit_jmp(&pb, done_l)
		bind_label(&pb, false_l)
		xor_r32_r32(e, .RAX, .RAX)
		bind_label(&pb, done_l)
	} else if k == .CString {
		mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
		mov_r64_m64(e, .RDI, .RDI, 0)
		mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
		mov_r64_m64(e, .RSI, .RSI, 0)
		if eqc16_off >= 0 {
			helper_call(m, eqc16_off)
		} else {
			helper_call(m, eqc_off)
		}
	} else if k == .Union {
		ud := types.union_data(tt, base_tid_e)
		if maybe_ptr {
			// A single pointer-like variant: the reference stores no tag,
			// so it compares the variant value itself.
			mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
			mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
			helper_call(m, variant_equals[0])
		} else {
			false_l := new_label(&pb)
			done_l := new_label(&pb)
			tag_slot := alloc_temp(&pb, 8)
			mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
			emit_load_union_tag(e, tt, base_tid_e, .RAX, .RDI, 0)
			mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
			emit_load_union_tag(e, tt, base_tid_e, .RCX, .RSI, 0)
			cmp_r64_r64(e, .RAX, .RCX)
			emit_jcc(&pb, .NE, false_l)
			mov_m64_r64(e, .RBP, -i32(tag_slot), .RAX)
			if !ud.no_nil {
				dispatch_l := new_label(&pb)
				test_r64_r64(e, .RAX, .RAX)
				emit_jcc(&pb, .NE, dispatch_l)
				// nil == nil
				mov_r32_imm32(e, .RAX, 1)
				emit_jmp(&pb, done_l)
				bind_label(&pb, dispatch_l)
			}
			for vi in 0 ..< len(variant_equals) {
				next_l := new_label(&pb)
				if variant_tag_ok[vi] {
					mov_r64_m64(e, .RAX, .RBP, -i32(tag_slot))
					mov_r64_imm64(e, .RCX, variant_tags[vi])
					cmp_r64_r64(e, .RAX, .RCX)
					emit_jcc(&pb, .NE, next_l)
				} else {
					// No tag resolved for this variant: it can never match.
					emit_jmp(&pb, next_l)
				}
				mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
				mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
				helper_call(m, variant_equals[vi])
				emit_jmp(&pb, done_l)
				bind_label(&pb, next_l)
			}
			// Unknown tag: unequal.
			bind_label(&pb, false_l)
			xor_r32_r32(e, .RAX, .RAX)
			bind_label(&pb, done_l)
		}
	} else if k == .Struct {
		data := types.struct_data(tt, tid)
		false_l := new_label(&pb)
		done_l := new_label(&pb)
		for f, fi in data.fields {
			if fi >= len(field_equals) || field_equals[fi] < 0 { continue }
			mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
			if f.offset != 0 { add_r64_imm32(e, .RDI, u32(f.offset)) }
			mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
			if f.offset != 0 { add_r64_imm32(e, .RSI, u32(f.offset)) }
			helper_call(m, field_equals[fi])
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(&pb, .E, false_l)
		}
		mov_r32_imm32(e, .RAX, 1)
		emit_jmp(&pb, done_l)
		bind_label(&pb, false_l)
		xor_r32_r32(e, .RAX, .RAX)
		bind_label(&pb, done_l)
	} else if k == .F32 || k == .F64 {
		// Signed zeros are equal: compare the payloads with -0.0 as 0.0.
		neg_l := new_label(&pb)
		neg_r := new_label(&pb)
		neq_l := new_label(&pb)
		done_l := new_label(&pb)
		mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
		mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
		if k == .F64 {
			mov_r64_m64(e, .RAX, .RDI, 0)
			mov_r64_m64(e, .RCX, .RSI, 0)
			mov_r64_imm64(e, .R8, 0x8000000000000000)
		} else {
			mov_r32_m32(e, .RAX, .RDI, 0)
			mov_r32_m32(e, .RCX, .RSI, 0)
			mov_r64_imm64(e, .R8, 0x80000000)
		}
		cmp_r64_r64(e, .RAX, .R8)
		emit_jcc(&pb, .NE, neg_l)
		xor_r32_r32(e, .RAX, .RAX)
		bind_label(&pb, neg_l)
		cmp_r64_r64(e, .RCX, .R8)
		emit_jcc(&pb, .NE, neg_r)
		xor_r32_r32(e, .RCX, .RCX)
		bind_label(&pb, neg_r)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(&pb, .NE, neq_l)
		mov_r32_imm32(e, .RAX, 1)
		emit_jmp(&pb, done_l)
		bind_label(&pb, neq_l)
		xor_r32_r32(e, .RAX, .RAX)
		bind_label(&pb, done_l)
	} else if k == .Slice || k == .Dynamic {
		idx_slot := alloc_temp(&pb, 8)
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RBP, -i32(idx_slot), .RAX)
		loop_l := new_label(&pb)
		false_l := new_label(&pb)
		true_l := new_label(&pb)
		done_l := new_label(&pb)
		elem_size := types.size_of(tt, slice_elem)
		if elem_size < 1 { elem_size = 1 }
		// Lengths must match (headers are {data, len, cap, ...}).
		mov_r64_m64(e, .RAX, .RBP, -i32(lhs_slot))
		mov_r64_m64(e, .RAX, .RAX, 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(rhs_slot))
		mov_r64_m64(e, .RCX, .RCX, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(&pb, .NE, false_l)
		bind_label(&pb, loop_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_slot))
		mov_r64_m64(e, .RCX, .RBP, -i32(lhs_slot))
		mov_r64_m64(e, .RCX, .RCX, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(&pb, .AE, true_l)
		mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
		mov_r64_m64(e, .RDI, .RDI, 0)
		mov_r64_m64(e, .RDX, .RBP, -i32(idx_slot))
		if elem_size != 1 {
			mov_r64_imm64(e, .R8, u64(elem_size))
			imul_r64_r64(e, .RDX, .R8)
		}
		add_r64_r64(e, .RDI, .RDX)
		mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
		mov_r64_m64(e, .RSI, .RSI, 0)
		mov_r64_m64(e, .RDX, .RBP, -i32(idx_slot))
		if elem_size != 1 {
			mov_r64_imm64(e, .R8, u64(elem_size))
			imul_r64_r64(e, .RDX, .R8)
		}
		add_r64_r64(e, .RSI, .RDX)
		helper_call(m, elem_equal_off)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(&pb, .E, false_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_slot))
		add_r64_imm32(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(idx_slot), .RAX)
		emit_jmp(&pb, loop_l)
		bind_label(&pb, true_l)
		mov_r32_imm32(e, .RAX, 1)
		emit_jmp(&pb, done_l)
		bind_label(&pb, false_l)
		xor_r32_r32(e, .RAX, .RAX)
		bind_label(&pb, done_l)
	} else if (k == .Array || k == .Simd) && !raw_safe {
		idx_slot := alloc_temp(&pb, 8)
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RBP, -i32(idx_slot), .RAX)
		loop_l := new_label(&pb)
		false_l := new_label(&pb)
		true_l := new_label(&pb)
		done_l := new_label(&pb)
		elem := types.elem_of(tt, tid)
		elem_size := types.size_of(tt, elem)
		count := types.info_of(tt, tid).array_len
		bind_label(&pb, loop_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_slot))
		mov_r64_imm64(e, .RCX, u64(count))
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(&pb, .AE, true_l)
		mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
		mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
		mov_r64_m64(e, .RDX, .RBP, -i32(idx_slot))
		mov_r64_imm64(e, .R8, u64(elem_size))
		imul_r64_r64(e, .RDX, .R8)
		add_r64_r64(e, .RDI, .RDX)
		add_r64_r64(e, .RSI, .RDX)
		helper_call(m, elem_equal_off)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(&pb, .E, false_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_slot))
		add_r64_imm32(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(idx_slot), .RAX)
		emit_jmp(&pb, loop_l)
		bind_label(&pb, true_l)
		mov_r32_imm32(e, .RAX, 1)
		emit_jmp(&pb, done_l)
		bind_label(&pb, false_l)
		xor_r32_r32(e, .RAX, .RAX)
		bind_label(&pb, done_l)
	} else {
		mov_r64_m64(e, .RDI, .RBP, -i32(lhs_slot))
		mov_r64_m64(e, .RSI, .RBP, -i32(rhs_slot))
		mov_r64_imm64(e, .RDX, u64(size))
		helper_call(m, eqb_off)
	}
	helper_finish(m, &pb)
	return off_start
}

// swizzle_flatten resolves a (possibly chained) swizzle to its base expression
// and the composed lane indices (`c.zyx.xy` -> base c, lanes {2, 1}).
@(private)
swizzle_flatten :: proc(e: ^checked.Expr, lanes: ^[16]int) -> (base: ^checked.Expr, count: int) {
	cur := e
	if cur == nil || cur.kind != .Swizzle || len(cur.args) == 0 {
		return e, 0
	}
	count = len(cur.indices)
	for idx, i in cur.indices {
		if i < 16 { lanes[i] = idx }
	}
	cur = cur.args[0]
	for cur != nil && cur.kind == .Swizzle && len(cur.args) > 0 {
		next: [16]int
		for i in 0 ..< count {
			li := lanes[i]
			next[i] = cur.indices[li] if li >= 0 && li < len(cur.indices) else li
		}
		lanes^ = next
		cur = cur.args[0]
	}
	return cur, count
}

@(private)
emit_lvalue_addr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	switch expr.kind {
	case .Local:
		lea_r64_m64(e, .RAX, .RBP, local_disp_of(p, expr.local))

	case .Global:
		emit_global_addr_to_rax(p, expr.global)

	case .Deref:
		if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Soa_Pointer {
			soa_id_dp := types.info_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)).elem
			emit_expr(p, expr.left)
			base_slot_dp := alloc_temp(p, 8)
			idx_slot_dp := alloc_temp(p, 8)
			mov_r64_m64(e, .RCX, .RAX, 0)
			mov_m64_r64(e, .RBP, -i32(base_slot_dp), .RCX)
			mov_r64_m64(e, .RCX, .RAX, 8)
			mov_m64_r64(e, .RBP, -i32(idx_slot_dp), .RCX)
			emit_soa_gather_slots(p, base_slot_dp, idx_slot_dp, soa_id_dp)
			return
		}
		// The address held by the pointer operand is the lvalue's address.
		emit_expr(p, expr.left)

	case .Soa_Zip:
		emit_expr(p, expr)

	case .Field:
		{
			if expr.or_index == 1 && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.type)) == .Soa {
				emit_soa_split_view(p, expr)
				break
			}
			total_off_f := expr.field_offset
			cur_f := expr.left
			for cur_f != nil && cur_f.kind == .Field && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, cur_f.type)) != .Soa_Pointer {
				total_off_f += cur_f.field_offset
				cur_f = cur_f.left
			}
			soa_ptr_expr_sp: ^checked.Expr = nil
			if cur_f != nil && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, cur_f.type)) == .Soa_Pointer {
				soa_ptr_expr_sp = cur_f
			} else if cur_f != nil && cur_f.kind == .Deref && cur_f.left != nil && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, cur_f.left.type)) == .Soa_Pointer {
				soa_ptr_expr_sp = cur_f.left
			}
			if soa_ptr_expr_sp != nil && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.type)) != .Soa_Pointer {
				soa_id_sp := types.info_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, soa_ptr_expr_sp.type)).elem
				elem_base_sp := strip_distinct_mat(&p.m.program.types, types.info_of(&p.m.program.types, soa_id_sp).elem)
				leaves_sp := types.soa_flatten_fields(&p.m.program.types, elem_base_sp)
				field_sz_sp := types.size_of(&p.m.program.types, expr.type)
				col_idx_sp := -1
				sub_off_sp := 0
				for leaf_sp, li_sp in leaves_sp {
					leaf_sz_sp := types.size_of(&p.m.program.types, leaf_sp.type)
					if total_off_f >= leaf_sp.elem_offset && total_off_f < leaf_sp.elem_offset + leaf_sz_sp {
						col_idx_sp = li_sp
						sub_off_sp = total_off_f - leaf_sp.elem_offset
						break
					}
				}
				if col_idx_sp >= 0 {
					// The field lies in one leaf: its address is the column's.
					leaf_sz_sp := types.size_of(&p.m.program.types, leaves_sp[col_idx_sp].type)
					if total_off_f + field_sz_sp <= leaves_sp[col_idx_sp].elem_offset + leaf_sz_sp {
						emit_expr(p, soa_ptr_expr_sp)
						base_slot_sp := alloc_temp(p, 8)
						idx_slot_sp := alloc_temp(p, 8)
						mov_r64_m64(e, .RCX, .RAX, 0)
						mov_m64_r64(e, .RBP, -i32(base_slot_sp), .RCX)
						mov_r64_m64(e, .RCX, .RAX, 8)
						mov_m64_r64(e, .RBP, -i32(idx_slot_sp), .RCX)
						emit_soa_col_addr(p, base_slot_sp, idx_slot_sp, soa_id_sp, col_idx_sp)
						if sub_off_sp != 0 {
							add_r64_imm32(e, .RAX, u32(sub_off_sp))
						}
						delete(leaves_sp)
						return
					}
					// Several leaves: gather them into a temp like the index path.
					temp_sp := alloc_temp(p, field_sz_sp)
					emit_zero_bytes_at_rbp(p, -i32(temp_sp), field_sz_sp)
					emit_expr(p, soa_ptr_expr_sp)
					base_slot_sp2 := alloc_temp(p, 8)
					idx_slot_sp2 := alloc_temp(p, 8)
					mov_r64_m64(e, .RCX, .RAX, 0)
					mov_m64_r64(e, .RBP, -i32(base_slot_sp2), .RCX)
					mov_r64_m64(e, .RCX, .RAX, 8)
					mov_m64_r64(e, .RBP, -i32(idx_slot_sp2), .RCX)
					for leaf_g3, li_g3 in leaves_sp {
						fsz_g3 := types.size_of(&p.m.program.types, leaf_g3.type)
						lo_g3 := max(leaf_g3.elem_offset, total_off_f)
						hi_g3 := min(leaf_g3.elem_offset + fsz_g3, total_off_f + field_sz_sp)
						if lo_g3 >= hi_g3 {
							continue
						}
						emit_soa_col_addr(p, base_slot_sp2, idx_slot_sp2, soa_id_sp, li_g3)
						if lo_g3 - leaf_g3.elem_offset != 0 {
							add_r64_imm32(e, .RAX, u32(lo_g3 - leaf_g3.elem_offset))
						}
						emit_copy_bytes_to(e, hi_g3 - lo_g3, .RBP, -i32(temp_sp) + i32(lo_g3 - total_off_f))
					}
					lea_r64_m64(e, .RAX, .RBP, -i32(temp_sp))
					delete(leaves_sp)
					return
				}
				delete(leaves_sp)
			}
			if cur_f != nil && cur_f.kind == .Index {
				soa_base_ty := cur_f.left.type
				if types.kind_of(&p.m.program.types, soa_base_ty) == .Pointer {
					soa_base_ty = types.elem_of(&p.m.program.types, soa_base_ty)
				}
				soa_base_ty = strip_distinct_mat(&p.m.program.types, soa_base_ty)
				if types.kind_of(&p.m.program.types, soa_base_ty) == .Soa {
					soa_info_f := types.info_of(&p.m.program.types, soa_base_ty)
					elem_base_f := strip_distinct_mat(&p.m.program.types, soa_info_f.elem)
					leaves_f := types.soa_flatten_fields(&p.m.program.types, elem_base_f)
					col_idx_f := -1
					sub_off_f := 0
					direct_f := false
					field_size_f := types.size_of(&p.m.program.types, expr.type)
					for leaf_f, li_f in leaves_f {
						leaf_sz_f := types.size_of(&p.m.program.types, leaf_f.type)
						if total_off_f >= leaf_f.elem_offset && total_off_f < leaf_f.elem_offset + leaf_sz_f {
							col_idx_f = li_f
							sub_off_f = total_off_f - leaf_f.elem_offset
							direct_f = total_off_f + field_size_f <= leaf_f.elem_offset + leaf_sz_f
							break
						}
					}
					if col_idx_f >= 0 && sub_off_f == 0 && !direct_f {
						// Field starts at a leaf boundary but spans multiple leaves:
						// fall through to the temp-gather path below by keeping
						// col_idx_f set and skipping the direct path.
					}
					if col_idx_f >= 0 {
						base_slot_f, idx_slot_f, soa_id_f := emit_soa_setup(p, cur_f)
						if direct_f {
							emit_soa_col_addr(p, base_slot_f, idx_slot_f, soa_id_f, col_idx_f)
							if sub_off_f != 0 {
								add_r64_imm32(e, .RAX, u32(sub_off_f))
							}
							delete(leaves_f)
							return
						}
						leaf_count_f := 0
						for leaf_c in leaves_f {
							if leaf_c.elem_offset >= total_off_f && leaf_c.elem_offset < total_off_f + field_size_f {
								leaf_count_f += 1
							}
						}
						if leaf_count_f <= 1 {
							emit_soa_col_addr(p, base_slot_f, idx_slot_f, soa_id_f, col_idx_f)
							if sub_off_f != 0 {
								add_r64_imm32(e, .RAX, u32(sub_off_f))
							}
							delete(leaves_f)
							return
						}
						temp_f := alloc_temp(p, field_size_f)
						emit_zero_bytes_at_rbp(p, -i32(temp_f), field_size_f)
						for leaf_g2, li_g2 in leaves_f {
							if leaf_g2.elem_offset < total_off_f || leaf_g2.elem_offset >= total_off_f + field_size_f {
								continue
							}
							fsz_g2 := types.size_of(&p.m.program.types, leaf_g2.type)
							emit_soa_col_addr(p, base_slot_f, idx_slot_f, soa_id_f, li_g2)
							emit_copy_bytes_to(e, fsz_g2, .RBP, -i32(temp_f) + i32(leaf_g2.elem_offset - total_off_f))
						}
						lea_r64_m64(e, .RAX, .RBP, -i32(temp_f))
						delete(leaves_f)
						return
					}
					delete(leaves_f)
				}
			}
		}
		// Struct values evaluate to their address; pointer values are addresses.
		emit_expr(p, expr.left)
		if expr.field_offset != 0 {
			// lea, not add: the addr peephole folds it into the following
			// load's displacement when that load overwrites RAX.
			lea_r64_m64(e, .RAX, .RAX, i32(expr.field_offset))
		}

	case .Swizzle:
		if len(expr.indices) == 1 && len(expr.args) > 0 && expr.args[0].kind == .Index && expr.args[0].left != nil {
			lt_si := strip_distinct_mat(&p.m.program.types, expr.args[0].left.type)
			if types.kind_of(&p.m.program.types, lt_si) == .Pointer { lt_si = types.elem_of(&p.m.program.types, lt_si) }
			if types.kind_of(&p.m.program.types, lt_si) == .Soa {
				base_slot_si, idx_slot_si, soa_id_si := emit_soa_setup(p, expr.args[0])
				emit_soa_col_addr(p, base_slot_si, idx_slot_si, soa_id_si, expr.indices[0])
				return
			}
		}
		if len(expr.indices) == 1 && len(expr.args) > 0 && expr.args[0].kind == .Deref && expr.args[0].left != nil && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.args[0].left.type)) == .Soa_Pointer {
			base_slot_sw, idx_slot_sw, soa_id_sw := emit_soa_ptr_pair_slots(p, expr.args[0].left)
			emit_soa_col_addr(p, base_slot_sw, idx_slot_sw, soa_id_sw, expr.indices[0])
			return
		}
		if len(expr.indices) == 1 && len(expr.args) > 0 {
			// Compose chained swizzles (`c.zyx.x`) down to the base storage.
			lanes: [16]int
			base, count := swizzle_flatten(expr, &lanes)
			if count == 1 {
				sw_elem_sz0 := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, base.type)))
				if loc_sw, ok_sw := soa_target(p, base); ok_sw {
					// The lane may be a single leaf of a split field: address it in its column.
					if emit_soa_single_leaf_addr(p, loc_sw, loc_sw.elem_off + lanes[0] * sw_elem_sz0, sw_elem_sz0) {
						return
					}
				}
			}
			emit_lvalue_addr(p, base)
			sw_elem_sz := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, base.type)))
			if sw_elem_sz > 0 && count == 1 && lanes[0] != 0 {
				add_r64_imm32(e, .RAX, u32(lanes[0] * sw_elem_sz))
			}
		} else if len(expr.args) > 0 {
			// Multi-lane contiguous-from-0 swizzles are addressable as a block;
			// other multi-lane forms are handled in the Assign case.
			contiguous_sw := len(expr.indices) > 0
			for si, sidx in expr.indices {
				if sidx != si {
					contiguous_sw = false
					break
				}
			}
			if contiguous_sw {
				emit_lvalue_addr(p, expr.args[0])
			} else {
				emit_expr(p, expr)
			}
		} else {
			emit_expr(p, expr)
		}

	case .Index:
		if is_map_expr_type(&p.m.program.types, expr.left.type) {
			emit_map_index_addr(p, expr)
			return
		}
		if loc_dt, ok_dt := soa_target(p, expr); ok_dt && loc_dt.dyn != nil {
			// soa[i].field[j] with a runtime j: select the lane's column.
			if soa_dynamic_lane_addr(p, loc_dt) {
				return
			}
		}
		if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Soa_Pointer {
			// ep[i]: lane i of the pointed SOA element (array/simd elem).
			soa_ty_ix := types.info_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)).elem
			elem_ty_ix := types.elem_of(&p.m.program.types, soa_ty_ix)
			lanes_ix := types.info_of(&p.m.program.types, elem_ty_ix).array_len
			emit_expr(p, expr.right)
			lane_off_ix := alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(lane_off_ix), .RAX)
			ok_low_ix := new_label(p)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .GE, ok_low_ix)
			emit_bounds_failure(p)
			bind_label(p, ok_low_ix)
			ok_high_ix := new_label(p)
			cmp_r64_imm32(e, .RAX, u32(lanes_ix))
			emit_jcc(p, .L, ok_high_ix)
			emit_bounds_failure(p)
			bind_label(p, ok_high_ix)
			base_slot_ix, idx_slot_ix, soa_id_ix := emit_soa_ptr_pair_slots(p, expr.left)
			emit_soa_col_addr_dyn(p, base_slot_ix, idx_slot_ix, soa_id_ix, lane_off_ix)
			return
		}
		// Chained indexing into an SOA array element: soa[i][j][k]... The
		// outer indices select a lane column plus an offset inside the
		// (contiguous) leaf, giving a real address instead of a gather temp.
		{
			tt_c := &p.m.program.types
			chain_c := make([dynamic]^checked.Expr, 0, 4)
			cur_c := expr
			for cur_c != nil && cur_c.kind == .Index {
				append(&chain_c, cur_c)
				cur_c = cur_c.left
			}
			handled_c := false
			if cur_c != nil && len(chain_c) >= 1 {
				base_ty_c := types.kind_of(tt_c, cur_c.type) == .Pointer ? types.elem_of(tt_c, cur_c.type) : cur_c.type
				base_ty_c = strip_distinct_mat(tt_c, base_ty_c)
				base_kind_c := types.kind_of(tt_c, base_ty_c)
				// Deref of a #soa pointer: the pointer already carries the
				// element index, so every chain level is a within-element index.
				deref_ptr_c: ^checked.Expr = nil
				if cur_c.kind == .Deref && cur_c.left != nil && types.kind_of(tt_c, strip_distinct_mat(tt_c, cur_c.left.type)) == .Soa_Pointer {
					deref_ptr_c = cur_c.left
					base_kind_c = .Soa_Pointer
					base_ty_c = strip_distinct_mat(tt_c, cur_c.left.type)
				}
				if (base_kind_c == .Soa || base_kind_c == .Soa_Pointer) && (deref_ptr_c != nil || len(chain_c) >= 2) {
					soa_id_c := base_ty_c
					if base_kind_c == .Soa_Pointer {
						soa_id_c = types.info_of(tt_c, base_ty_c).elem
					}
					elem_ty_c := strip_distinct_mat(tt_c, types.info_of(tt_c, soa_id_c).elem)
					lane_from_end_c := 1 if (deref_ptr_c != nil || base_kind_c == .Soa_Pointer) else 2
					// Pre-validate the whole chain type-wise before emitting.
					chain_ok_c := types.kind_of(tt_c, elem_ty_c) == .Array
					lvl_ty_c := elem_ty_c
					if chain_ok_c {
						for li_c := len(chain_c) - lane_from_end_c; li_c >= 0; li_c -= 1 {
							if types.kind_of(tt_c, lvl_ty_c) != .Array {
								chain_ok_c = false
								break
							}
							lvl_ty_c = strip_distinct_mat(tt_c, types.elem_of(tt_c, lvl_ty_c))
						}
					}
					if chain_ok_c {
						base_slot_c, idx_slot_c: int
						if deref_ptr_c != nil {
							base_slot_c, idx_slot_c, _ = emit_soa_ptr_pair_slots(p, deref_ptr_c)
						} else if base_kind_c == .Soa_Pointer {
							base_slot_c, idx_slot_c, _ = emit_soa_ptr_pair_slots(p, cur_c)
						} else {
							inner_c := chain_c[len(chain_c) - 1]
							base_slot_c, idx_slot_c, _ = emit_soa_setup(p, inner_c)
						}
						lanes_c := types.info_of(tt_c, elem_ty_c).array_len
						lane_node_c := chain_c[len(chain_c) - lane_from_end_c]
						emit_expr(p, lane_node_c.right)
						lane_slot_c := alloc_temp(p, 8)
						mov_m64_r64(e, .RBP, -i32(lane_slot_c), .RAX)
						if lanes_c > 0 {
							ok_low_c := new_label(p)
							test_r64_r64(e, .RAX, .RAX)
							emit_jcc(p, .GE, ok_low_c)
							emit_bounds_failure(p)
							bind_label(p, ok_low_c)
							ok_high_c := new_label(p)
							cmp_r64_imm32(e, .RAX, u32(lanes_c))
							emit_jcc(p, .L, ok_high_c)
							emit_bounds_failure(p)
							bind_label(p, ok_high_c)
						}
						off_slot_c := alloc_temp(p, 8)
						xor_r32_r32(e, .RAX, .RAX)
						mov_m64_r64(e, .RBP, -i32(off_slot_c), .RAX)
						cur_ty_c := strip_distinct_mat(tt_c, types.elem_of(tt_c, elem_ty_c))
						for li_c := len(chain_c) - lane_from_end_c - 1; li_c >= 0; li_c -= 1 {
							emit_expr(p, chain_c[li_c].right)
							lvl_len_c := types.info_of(tt_c, cur_ty_c).array_len
							if lvl_len_c > 0 {
								ok_low2_c := new_label(p)
								test_r64_r64(e, .RAX, .RAX)
								emit_jcc(p, .GE, ok_low2_c)
								emit_bounds_failure(p)
								bind_label(p, ok_low2_c)
								ok_high2_c := new_label(p)
								cmp_r64_imm32(e, .RAX, u32(lvl_len_c))
								emit_jcc(p, .L, ok_high2_c)
								emit_bounds_failure(p)
								bind_label(p, ok_high2_c)
							}
							stride_c := types.size_of(tt_c, types.elem_of(tt_c, cur_ty_c))
							mov_r64_imm64(e, .RDX, u64(stride_c))
							imul_r64_r64(e, .RAX, .RDX)
							mov_r64_m64(e, .RCX, .RBP, -i32(off_slot_c))
							add_r64_r64(e, .RAX, .RCX)
							mov_m64_r64(e, .RBP, -i32(off_slot_c), .RAX)
							cur_ty_c = strip_distinct_mat(tt_c, types.elem_of(tt_c, cur_ty_c))
						}
						emit_soa_col_addr_dyn(p, base_slot_c, idx_slot_c, soa_id_c, lane_slot_c)
						mov_r64_m64(e, .RCX, .RBP, -i32(off_slot_c))
						add_r64_r64(e, .RAX, .RCX)
						handled_c = true
					}
				}
			}
			delete(chain_c)
			if handled_c {
				return
			}
		}
		arr_type := expr.left.type
		if types.kind_of(&p.m.program.types, arr_type) == .Pointer {
			arr_type = types.elem_of(&p.m.program.types, arr_type)
		}
		for types.is_distinct(&p.m.program.types, arr_type) {
			arr_type = types.elem_of(&p.m.program.types, arr_type)
		}
		arr_info := types.info_of(&p.m.program.types, arr_type)
		elem_size := types.size_of(&p.m.program.types, arr_info.elem)
		// Array values evaluate to their base address; string/slice values to their
		// header, whose first word is the element data pointer.
		base_kind := types.kind_of(&p.m.program.types, expr.left.type)
		if types.kind_of(&p.m.program.types, arr_type) == .Matrix {
			minfo_ix := types.info_of(&p.m.program.types, arr_type)
			mat_bounds :: proc(p2: ^Proc_Builder, limit: int) {
				e2 := &p2.m.e
				ok_low_ix := new_label(p2)
				test_r64_r64(e2, .RAX, .RAX)
				emit_jcc(p2, .GE, ok_low_ix)
				emit_bounds_failure(p2)
				bind_label(p2, ok_low_ix)
				ok_high_ix := new_label(p2)
				cmp_r64_imm32(e2, .RAX, u32(limit))
				emit_jcc(p2, .L, ok_high_ix)
				emit_bounds_failure(p2)
				bind_label(p2, ok_high_ix)
			}
			emit_expr(p, expr.left)
			push_rax(p)
			if len(expr.args) > 0 {
				emit_expr(p, expr.right)
				mat_bounds(p, minfo_ix.mat_rows)
				push_rax(p)
				emit_expr(p, expr.args[0])
				mat_bounds(p, minfo_ix.mat_cols)
				pop_reg(p, .RCX)
				if minfo_ix.mat_row_major {
					mov_r64_imm64(e, .RDX, u64(minfo_ix.mat_cols))
					imul_r64_r64(e, .RCX, .RDX)
					add_r64_r64(e, .RCX, .RAX)
					mov_r64_r64(e, .RAX, .RCX)
				} else {
					mov_r64_imm64(e, .RDX, u64(minfo_ix.mat_rows))
					imul_r64_r64(e, .RAX, .RDX)
					add_r64_r64(e, .RAX, .RCX)
				}
			} else {
				emit_expr(p, expr.right)
				lim_ix := minfo_ix.mat_rows if minfo_ix.mat_row_major else minfo_ix.mat_cols
				mat_bounds(p, lim_ix)
				stride_ix := (minfo_ix.mat_cols if minfo_ix.mat_row_major else minfo_ix.mat_rows) * elem_size
				mov_r64_imm64(e, .RCX, u64(stride_ix))
				imul_r64_r64(e, .RAX, .RCX)
				pop_reg(p, .RCX)
				add_r64_r64(e, .RAX, .RCX)
				return
			}
			emit_scale_reg(p, .RAX, elem_size)
			pop_reg(p, .RCX)
			add_r64_r64(e, .RAX, .RCX)
			return
		}
		if types.kind_of(&p.m.program.types, arr_type) == .Soa {
			emit_soa_gather(p, expr)
			return
		}
		slice_like := base_kind == .Slice || base_kind == .String || base_kind == .Dynamic
		fixed_cap := base_kind == .Dynamic && types.info_of(&p.m.program.types, arr_type).is_fixed_cap
		hdr_disp: i32 = 0
		hdr_direct := false
		if slice_like && !fixed_cap {
			if disp, ok := simple_frame_local(p, expr.left); ok {
				hdr_disp = disp
				hdr_direct = true
			}
		}
		if !hdr_direct {
			emit_expr(p, expr.left)
		}
		// M8.187: a leaf index (literal or scalar local) is evaluated straight
		// into RDX, so the base pointer and length stay in RAX/RCX instead of
		// round-tripping through the machine stack.
		// `a[0]` in unchecked code: neither the bounds check nor the scaled add
		// needs the index, so the whole index tail disappears.
		zero_idx := p.no_bounds_check && expr.right != nil && expr.right.kind == .Int_Literal &&
			expr.right.int_value == 0 && expr.right.int_hi == 0 &&
			(arr_info.key_elem == types.INVALID || types.info_of(&p.m.program.types, arr_info.key_elem).enum_min_value == 0)
		fast_index := false
		if fixed_cap {
			mov_r64_m64(e, .RCX, .RAX, i32(types.fixed_cap_len_offset(&p.m.program.types, types.elem_of(&p.m.program.types, arr_type), types.info_of(&p.m.program.types, arr_type).array_len)))
			push_rax(p)
			push_reg(p, .RCX)
		} else if slice_like {
			// The length is only needed by the bounds check and the failure
			// message: unchecked code skips both.
			if !p.no_bounds_check {
				if hdr_direct {
					// {ptr, len} of a local slice header: two direct frame loads.
					mov_r64_m64(e, .RCX, .RBP, hdr_disp + 8) // length
				} else {
					mov_r64_m64(e, .RCX, .RAX, 8) // length
				}
			}
			if hdr_direct {
				mov_r64_m64(e, .RAX, .RBP, hdr_disp) // data pointer
			} else {
				mov_r64_m64(e, .RAX, .RAX, 0) // data pointer
			}
			if zero_idx || emit_simple_operand_to_reg(p, expr.right, .RDX) {
				fast_index = true
			} else {
				push_rax(p)
				push_reg(p, .RCX)
			}
		} else if base_kind == .Array || base_kind == .Pointer || base_kind == .Multi_Pointer {
			if zero_idx || emit_simple_operand_to_reg(p, expr.right, .RDX) {
				fast_index = true
			} else {
				push_rax(p)
			}
		} else {
			push_rax(p)
		}
		idx_reg := Reg.RDX if fast_index else Reg.RAX
		if !fast_index {
			emit_expr(p, expr.right) // rax = index
		}
		if arr_info.key_elem != types.INVALID && types.is_enum(&p.m.program.types, arr_info.key_elem) {
			min_idx := types.info_of(&p.m.program.types, arr_info.key_elem).enum_min_value
			if min_idx > 0 {
				sub_r64_imm32(e, idx_reg, u32(min_idx))
			} else if min_idx < 0 {
				add_val := -min_idx
				if add_val <= 0x7fffffff {
					add_r64_imm32(e, idx_reg, u32(add_val))
				} else {
					// idx_reg is RDX or RAX, never R11.
					mov_r64_imm64(e, .R11, u64(add_val))
					add_r64_r64(e, idx_reg, .R11)
				}
			}
		}

		// Bounds check: 0 <= index < length. Pointers and multi-pointers are
		// unchecked and allow negative indices (e.g. ([^]T)(p)[-1]).
		// Zero-length arrays are flexible-array members and are unchecked.
		if base_kind != .Pointer && base_kind != .Multi_Pointer && !(base_kind == .Array && arr_info.array_len == 0) {
			// The length is loaded before both checks so a failure can report
			// index and count together (the reference's message).
			if !fast_index && slice_like {
				pop_reg(p, .RCX) // length
			}
			// One unsigned compare covers both range checks: a negative
			// index is a huge unsigned value. The failure stub reports the
			// index as staged, so its message is the same as when a separate
			// sign check jumped there. In a #no_bounds_check procedure the
			// check has no failure path at all: the compare would be dead.
			if !p.no_bounds_check {
				ok_high := new_label(p)
				if !slice_like && arr_info.array_len <= 0x7fff_ffff {
					// A fixed array's length is an immediate; the unsigned
					// compare against it covers the negative case too.
					cmp_r64_imm32(e, idx_reg, u32(arr_info.array_len))
				} else {
					if !slice_like {
						// Only a >2^31-element fixed array gets here: the
						// immediate compare above could not encode it.
						mov_r64_imm64(e, .RCX, u64(arr_info.array_len))
					}
					cmp_r64_r64(e, idx_reg, .RCX)
				}
				emit_jcc(p, .B, ok_high)
				emit_bounds_fail_index_reg(p, idx_reg)
				bind_label(p, ok_high)
			}
		}

		if fast_index {
			if zero_idx {
				// The element address is the base itself.
			} else {
				switch elem_size {
				case 1:
					add_r64_r64(e, .RAX, .RDX)
				case 2, 4, 8:
					lea_r64_m64_indexed(e, .RAX, .RAX, .RDX, u8(elem_size), 0)
				case:
					emit_scale_reg(p, .RDX, elem_size)
					add_r64_r64(e, .RAX, .RDX)
				}
			}
		} else {
			emit_scale_reg(p, .RAX, elem_size)
			pop_reg(p, .RCX)
			add_r64_r64(e, .RAX, .RCX)
		}

	case .Array_Literal, .Struct_Literal, .Set_Literal, .Map_Literal, .Dynamic_Literal, .Simd_Permute, .Simd_Round, .Fused_Mul_Add, .Load_Data, .Reserve_Soa, .Soa_Pointer_Make:
		emit_expr(p, expr)

	case .Conversion:
		// Address of a literal conversion (e.g. `&Bytes{...}`): aggregate
		// conversions leave the address of their result temporary in RAX.
		emit_expr(p, expr)

	case .Frame_Temp:
		lea_r64_m64(e, .RAX, .RBP, -i32(expr.int_value))

	case .Nil_Literal:
		nil_size := types.size_of(&p.m.program.types, expr.type)
		if nil_size < 8 { nil_size = 8 }
		nil_temp := alloc_temp(p, nil_size)
		emit_zero_bytes_at_rbp(p, -i32(nil_temp), nil_size)
		lea_r64_m64(e, .RAX, .RBP, -i32(nil_temp))

	case .Make, .New_Alloc, .Free, .Ternary, .Variadic_Pack, .Spread, .Caller_Location, .Min_Max, .Range_Expr, .Shuffle, .Mem_Copy, .Mem_Zero, .Mem_Move, .Mem_Compare, .Int_Literal, .Float_Literal, .Bool_Literal, .String_Literal, .Unary, .Binary, .Call, .Address_Of,
	     .Slice_Expr, .Len, .To_CString, .Assert, .Panic, .Trap, .Transmute, .Proc_Value, .Or_Return, .Or_Break, .Or_Continue, .Or_Else, .Type_Assert, .Type_Of, .Imaginary_Literal, .Component, .Append, .Pop, .Clear, .Cap, .Syscall, .Raw_Data, .Type_Info_Of, .Simd_Extract, .Simd_Replace, .Simd_Indices, .Simd_Select, .Simd_Swizzle, .Simd_Reduce, .Unaligned_Store, .Atomic, .Complex_Construct, .Overflow_Op, .Multi_Result, .Alloca, .Map_Info, .Map_Cell_Info, .Simd_Deinterleave, .Matrix_Transpose, .Matrix_Hadamard, .Matrix_Outer, .Fixed_Point, .Simd_Approx_Recip, .Simd_Approx_Recip_Sqrt, .Simd_Pairwise, .Soa_Unzip:
		unreachable()
	}
}

// compound_op_keeps_rhs reports whether emit_compound_op only reads RCX (the
// right operand). The shifts mask the count in place, so they are excluded.
@(private)
compound_op_keeps_rhs :: proc(op: checked.Assign_Op) -> bool {
	#partial switch op {
	case .Shl, .Shr:
		return false
	}
	return true
}

// alu_ext_for_assign maps a compound assign op to its group-1 ALU extension
// (0 add, 1 or, 4 and, 5 sub, 6 xor); false for ops without a single ALU form.
@(private)
alu_ext_for_assign :: proc(op: checked.Assign_Op) -> (ext: u8, ok: bool) {
	#partial switch op {
	case .Add:
		return 0, true
	case .Or:
		return 1, true
	case .And:
		return 4, true
	case .Sub:
		return 5, true
	case .Xor:
		return 6, true
	}
	return 0, false
}

// emit_int_alu_norm applies the group-1 ALU op `extension` to RAX/RCX and
// re-canonicalizes the result for `kind`. For u32 the 32-bit form zero-extends
// into the full register, which is exactly the canonical form - so it replaces
// the 64-bit op plus the mov eax,eax normalization.
@(private)
emit_int_alu_norm :: proc(p: ^Proc_Builder, extension: u8, kind: types.Kind) {
	emit_int_alu_norm_src(p, extension, kind, .RCX)
}

@(private)
emit_int_alu_norm_src :: proc(p: ^Proc_Builder, extension: u8, kind: types.Kind, src: Reg) {
	e := &p.m.e
	opcode := u8(0x01) | (extension << 3)
	if kind == .U32 {
		emit_alu_rr(e, opcode, .RAX, src, false)
		return
	}
	emit_alu_rr(e, opcode, .RAX, src, true)
	if is_int_scalar_kind(kind) {
		emit_normalize_rax(e, kind)
	}
}

// emit_int_alu_mem is emit_int_alu_norm_src with the source read straight from
// a frame slot: the ALU's r, r/m form combines RAX with [base + disp], so no
// register is loaded (and none needs to be proven dead).
@(private)
emit_int_alu_mem :: proc(p: ^Proc_Builder, extension: u8, kind: types.Kind, base: Reg, disp: i32) {
	e := &p.m.e
	opcode := u8(0x03) | (extension << 3)
	if kind == .U32 {
		emit_mem_op(e, opcode, .RAX, base, disp, false)
		return
	}
	emit_mem_op(e, opcode, .RAX, base, disp, true)
	if is_int_scalar_kind(kind) {
		emit_normalize_rax(e, kind)
	}
}

@(private)
emit_compound_op :: proc(p: ^Proc_Builder, op: checked.Assign_Op, kind: types.Kind) {
	e := &p.m.e
	// rax = lhs value, rcx = rhs value; result in rax.
	if kind == .Bit_Set {
		#partial switch op {
		case .Add, .Or:
			or_r64_r64(e, .RAX, .RCX)
		case .And:
			and_r64_r64(e, .RAX, .RCX)
		case .Xor:
			xor_r64_r64(e, .RAX, .RCX)
		case .Sub, .AndNot:
			mov_r64_imm64(e, .RDX, ~u64(0))
			xor_r64_r64(e, .RDX, .RCX)
			and_r64_r64(e, .RAX, .RDX)
		case:
			unreachable()
		}
		return
	}
	signed := is_signed_int_kind(kind)
	switch op {
	case .Add:
		emit_int_alu_norm(p, 0, kind)
	case .Sub:
		emit_int_alu_norm(p, 5, kind)
	case .Mul:
		if kind == .U32 {
			imul_r32_r32(e, .RAX, .RCX)
		} else {
			imul_r64_r64(e, .RAX, .RCX)
			emit_normalize_rax(e, kind)
		}
	case .Quo:
		{
			q_done := new_label(p)
			emit_int_div_guard(p, .Quo, q_done)
			if signed {
				cqo(e)
				idiv_r64(e, .RCX)
			} else {
				xor_r32_r32(e, .RDX, .RDX)
				div_r64(e, .RCX)
			}
			bind_label(p, q_done)
		}
		emit_normalize_rax(e, kind)
	case .Rem:
		{
			r_done := new_label(p)
			emit_int_div_guard(p, .Rem, r_done)
			if signed {
				cqo(e)
				idiv_r64(e, .RCX)
			} else {
				xor_r32_r32(e, .RDX, .RDX)
				div_r64(e, .RCX)
			}
			mov_r64_r64(e, .RAX, .RDX)
			bind_label(p, r_done)
		}
		emit_normalize_rax(e, kind)
	case .Mod:
		{
			m_done := new_label(p)
			emit_int_div_guard(p, .Mod, m_done)
			if signed {
				cqo(e)
				idiv_r64(e, .RCX)
			} else {
				xor_r32_r32(e, .RDX, .RDX)
				div_r64(e, .RCX)
			}
			mov_r64_r64(e, .RAX, .RDX)
			bind_label(p, m_done)
		}
		{
			cmp_done := new_label(p)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, cmp_done)
			mov_r64_r64(e, .RDX, .RAX)
			xor_r64_r64(e, .RDX, .RCX)
			emit_jcc(p, .GE, cmp_done)
			add_r64_r64(e, .RAX, .RCX)
			bind_label(p, cmp_done)
		}
		emit_normalize_rax(e, kind)
	case .And:
		emit_int_alu_norm(p, 4, kind)
	case .AndNot:
		not_r64(e, .RCX)
		and_r64_r64(e, .RAX, .RCX)
		emit_normalize_rax(e, kind)
	case .Shl:
		emit_shift_checked(p, kind, true)
		if kind != .U32 { emit_normalize_rax(e, kind) }
	case .Shr:
		emit_shift_checked(p, kind, false)
		if kind != .U32 { emit_normalize_rax(e, kind) }
	case .LAnd:
		and_r64_r64(e, .RAX, .RCX)
		emit_normalize_rax(e, kind)
	case .LOr:
		or_r64_r64(e, .RAX, .RCX)
		emit_normalize_rax(e, kind)
	case .Or:
		emit_int_alu_norm(p, 1, kind)
	case .Xor:
		emit_int_alu_norm(p, 6, kind)
	case .Set:
		unreachable()
	}
}

@(private)
emit_soa_zip :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	soa_id := strip_distinct_mat(tt, expr.type)
	temp_off := alloc_temp(p, types.size_of(tt, expr.type))
	emit_zero_bytes_at_rbp(p, -i32(temp_off), types.size_of(tt, expr.type))
	len_temp := alloc_temp(p, 8)
	for arg_z, i_z in expr.args {
		emit_expr(p, arg_z)
		col_z := expr.indices[i_z] if i_z < len(expr.indices) else i_z
		mov_r64_m64(e, .RCX, .RAX, 0)
		mov_m64_r64(e, .RBP, -i32(temp_off) + i32(col_z * 8), .RCX)
		if i_z == 0 {
			mov_r64_m64(e, .RCX, .RAX, 8)
			mov_m64_r64(e, .RBP, -i32(len_temp), .RCX)
		}
	}
	mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
	mov_m64_r64(e, .RBP, -i32(temp_off) + i32(types.soa_len_offset(tt, soa_id)), .RAX)
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}
@(private)
emit_struct_literal :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	stype := expr.type
	if types.kind_of(&p.m.program.types, stype) == .Pointer {
		stype = types.elem_of(&p.m.program.types, stype)
	}
	for types.is_distinct(&p.m.program.types, stype) {
		stype = types.elem_of(&p.m.program.types, stype)
	}
	stype_size := types.size_of(&p.m.program.types, stype)
	info := types.info_of(&p.m.program.types, stype)
	if stype == types.ANY {
		temp_off_any := alloc_temp(p, 16)
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off_any))
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RCX, 0, .RAX)
		mov_m64_r64(e, .RCX, 8, .RAX)
		if len(expr.args) > 0 && expr.args[0] != nil {
			emit_expr(p, expr.args[0])
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off_any))
			mov_m64_r64(e, .RCX, 0, .RAX)
		}
		if len(expr.args) > 1 && expr.args[1] != nil {
			emit_expr(p, expr.args[1])
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off_any))
			mov_m64_r64(e, .RCX, 8, .RAX)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_any))
		return
	}
	temp_off := alloc_temp(p, stype_size)
	data := types.struct_data(&p.m.program.types, stype)
	// Zero the whole rounded allocation first so omitted keyed fields are
	// initialized and padding bytes stay deterministic. Long zero fills go
	// through the rep sequence (the per-word stores cost 4-7 bytes each).
	rounded := align8(stype_size)
	if rounded >= 32 {
		emit_zero_fill_at(p, .RBP, -i32(temp_off), rounded)
	} else {
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		xor_r32_r32(e, .RAX, .RAX)
		for off := 0; off < rounded; off += 8 {
			mov_m64_r64(e, .RCX, i32(off), .RAX)
		}
	}
	for arg, i in expr.args {
		if arg == nil {
			continue
		}
		field := data.fields[i]
		if field.bit_width > 0 {
			// Pack into the shared storage: mask the value to the field's
			// width, shift it into place and merge it into the zeroed temp.
			width := int(field.bit_width)
			off := int(field.bit_offset)
			emit_expr(p, arg)
			mask: u64 = ~u64(0)
			if width < 64 {
				mask = (u64(1) << uint(width)) - 1
			}
			mov_r64_imm64(e, .RCX, mask)
			and_r64_r64(e, .RAX, .RCX)
			if off > 0 {
				shl_r64_imm8(e, .RAX, u8(off))
			}
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
			mov_r64_m64(e, .RDX, .RCX, 0)
			or_r64_r64(e, .RDX, .RAX)
			mov_m64_r64(e, .RCX, 0, .RDX)
			continue
		}
		emit_expr(p, arg)
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		field_kind := types.kind_of(&p.m.program.types, field.type)
		if is_aggregate_type(p, field.type) {
			if field.offset != 0 {
				add_r64_imm32(e, .RCX, u32(field.offset))
			}
			emit_copy_bytes(e, types.size_of(&p.m.program.types, field.type))
		} else if field_kind == .Bit_Set {
			emit_store_bitset_to_mem(p, field.type, .RCX, i32(field.offset))
		} else if is_int_scalar_kind(field_kind) {
			emit_store_int_result_to_mem(p, field.type, .RCX, i32(field.offset))
		} else if is_float_kind(field_kind) {
			emit_store_typed_float(p, field.type, .RCX, i32(field.offset))
		} else {
			mov_m64_r64(e, .RCX, i32(field.offset), .RAX)
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

@(private)
is_soa_index_base :: proc(tt: ^types.Table, idx_expr: ^checked.Expr) -> bool {
	if idx_expr == nil || idx_expr.left == nil { return false }
	lt := strip_distinct_mat(tt, idx_expr.left.type)
	if types.kind_of(tt, lt) == .Pointer { lt = types.elem_of(tt, lt) }
	return types.kind_of(tt, lt) == .Soa
}

emit_soa_setup :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> (base_slot: int, idx_slot: int, soa_id: types.ID) {
	e := &p.m.e
	tt := &p.m.program.types
	soa_id = expr.left.type
	if types.kind_of(tt, soa_id) == .Pointer {
		soa_id = types.elem_of(tt, soa_id)
	}
	soa_id = strip_distinct_mat(tt, soa_id)
	info_s := types.info_of(tt, soa_id)
	base_slot = alloc_temp(p, 8)
	idx_slot = alloc_temp(p, 8)
	emit_expr(p, expr.left)
	mov_m64_r64(e, .RBP, -i32(base_slot), .RAX)
	emit_expr(p, expr.right)
	// Bounds check. The length is loaded before both checks so a failure can
	// report index and count together (the reference's message).
	if info_s.soa_kind == 1 {
		mov_r32_imm32(e, .RCX, u32(info_s.array_len))
	} else if info_s.soa_kind == 4 {
		mov_r64_m64(e, .RCX, .RBP, -i32(base_slot))
		mov_r64_m64(e, .RCX, .RCX, i32(types.size_of(tt, soa_id) - 8))
	} else {
		mov_r64_m64(e, .RCX, .RBP, -i32(base_slot))
		mov_r64_m64(e, .RCX, .RCX, i32(types.soa_len_offset(tt, soa_id)))
	}
	ok_low_s := new_label(p)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .GE, ok_low_s)
	emit_bounds_fail_index(p)
	bind_label(p, ok_low_s)
	ok_high_s := new_label(p)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .L, ok_high_s)
	emit_bounds_fail_index(p)
	bind_label(p, ok_high_s)
	mov_m64_r64(e, .RBP, -i32(idx_slot), .RAX)
	return base_slot, idx_slot, soa_id
}

@(private)
// emit_soa_split_view builds the #soa slice header of a `#soa_split` field:
// one pointer per sub-column plus the parent's length. expr.field_offset is
// the field's offset in the element struct, so the first column is the first
// leaf at or after it.
emit_soa_split_view :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	parent := expr.left.type
	if types.kind_of(tt, parent) == .Pointer {
		parent = types.elem_of(tt, parent)
	}
	parent = strip_distinct_mat(tt, parent)
	info_p := types.info_of(tt, parent)
	data_p := types.soa_data_current(tt, parent)
	elem_base := strip_distinct_mat(tt, info_p.elem)
	leaves := types.soa_flatten_fields(tt, elem_base)
	defer delete(leaves)
	base_col := 0
	for leaf in leaves {
		if leaf.elem_offset < expr.field_offset {
			base_col += 1
		}
	}
	view_ncols := types.soa_col_count(tt, strip_distinct_mat(tt, expr.type))
	temp := alloc_temp(p, view_ncols * 8 + 8)
	emit_expr(p, expr.left)
	base_slot := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(base_slot), .RAX)
	for j in 0 ..< view_ncols {
		col := base_col + j
		mov_r64_m64(e, .RCX, .RBP, -i32(base_slot))
		if col < len(data_p.fields) {
			if info_p.soa_kind == 1 || info_p.soa_kind == 4 {
				if data_p.fields[col].offset != 0 {
					add_r64_imm32(e, .RCX, u32(data_p.fields[col].offset))
				}
			} else {
				mov_r64_m64(e, .RCX, .RCX, i32(data_p.fields[col].offset))
			}
		}
		mov_m64_r64(e, .RBP, -i32(temp) + i32(j*8), .RCX)
	}
	if info_p.soa_kind == 1 {
		mov_r64_imm64(e, .RCX, u64(info_p.array_len))
	} else if info_p.soa_kind == 4 {
		mov_r64_m64(e, .RCX, .RBP, -i32(base_slot))
		mov_r64_m64(e, .RCX, .RCX, i32(types.size_of(tt, parent) - 8))
	} else {
		mov_r64_m64(e, .RCX, .RBP, -i32(base_slot))
		mov_r64_m64(e, .RCX, .RCX, i32(types.soa_len_offset(tt, parent)))
	}
	mov_m64_r64(e, .RBP, -i32(temp) + i32(view_ncols*8), .RCX)
	lea_r64_m64(e, .RAX, .RBP, -i32(temp))
}

// emit_soa_column_view builds the slice header of an #soa column access:
// data is the column storage (inline array or stored pointer) and len is the
// #soa's own length, so a column of a slice/dynamic array is a slice of its
// `len` elements, not of the inline capacity.
@(private)
emit_soa_column_view :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	base_ty := expr.left.type
	if types.kind_of(tt, base_ty) == .Pointer {
		base_ty = types.elem_of(tt, base_ty)
	}
	base_ty = strip_distinct_mat(tt, base_ty)
	info := types.info_of(tt, base_ty)
	emit_expr(p, expr.left)
	hdr_slot := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(hdr_slot), .RAX)
	len_off := types.size_of(tt, base_ty) - 8 if info.soa_kind == 4 else types.soa_len_offset(tt, base_ty)
	mov_r64_m64(e, .RCX, .RBP, -i32(hdr_slot))
	mov_r64_m64(e, .RCX, .RCX, i32(len_off))
	mov_r64_m64(e, .RAX, .RBP, -i32(hdr_slot))
	if info.soa_kind == 1 || info.soa_kind == 4 {
		if expr.field_offset != 0 {
			add_r64_imm32(e, .RAX, u32(expr.field_offset))
		}
	} else {
		mov_r64_m64(e, .RAX, .RAX, i32(expr.field_offset))
	}
	temp := alloc_temp(p, 16)
	mov_m64_r64(e, .RBP, -i32(temp), .RAX)
	mov_m64_r64(e, .RBP, -i32(temp) + 8, .RCX)
	lea_r64_m64(e, .RAX, .RBP, -i32(temp))
}

@(private)
emit_soa_col_addr :: proc(p: ^Proc_Builder, base_slot: int, idx_slot: int, soa_id: types.ID, col_idx: int) {
	e := &p.m.e
	tt := &p.m.program.types
	info_s := types.info_of(tt, soa_id)
	data_s := types.soa_data_current(tt, soa_id)
	col_f := data_s.fields[col_idx]
	fsz := types.size_of(tt, types.elem_of(tt, col_f.type)) if (info_s.soa_kind == 2 || info_s.soa_kind == 3) else types.size_of(tt, types.info_of(tt, col_f.type).elem)
	mov_r64_m64(e, .RAX, .RBP, -i32(base_slot))
	if info_s.soa_kind == 1 || info_s.soa_kind == 4 {
		if col_f.offset != 0 {
			add_r64_imm32(e, .RAX, u32(col_f.offset))
		}
	} else {
		mov_r64_m64(e, .RAX, .RAX, i32(col_f.offset))
	}
	mov_r64_m64(e, .RDX, .RBP, -i32(idx_slot))
	mov_r64_imm64(e, .RCX, u64(fsz))
	imul_r64_r64(e, .RDX, .RCX)
	add_r64_r64(e, .RAX, .RDX)
}

@(private)
emit_soa_ptr_pair_slots :: proc(p: ^Proc_Builder, ptr_expr: ^checked.Expr) -> (base_slot: int, idx_slot: int, soa_id: types.ID) {
	e := &p.m.e
	tt := &p.m.program.types
	soa_id = types.info_of(tt, strip_distinct_mat(tt, ptr_expr.type)).elem
	base_slot = alloc_temp(p, 8)
	idx_slot = alloc_temp(p, 8)
	emit_expr(p, ptr_expr)
	mov_r64_m64(e, .RCX, .RAX, 0)
	mov_m64_r64(e, .RBP, -i32(base_slot), .RCX)
	mov_r64_m64(e, .RCX, .RAX, 8)
	mov_m64_r64(e, .RBP, -i32(idx_slot), .RCX)
	return
}

@(private)
emit_soa_col_addr_dyn :: proc(p: ^Proc_Builder, base_slot: int, idx_slot: int, soa_id: types.ID, lane_slot: int) {
	e := &p.m.e
	tt := &p.m.program.types
	info_s := types.info_of(tt, soa_id)
	data_s := types.soa_data_current(tt, soa_id)
	if len(data_s.fields) == 0 {
		xor_r32_r32(e, .RAX, .RAX)
		return
	}
	col_f := data_s.fields[0]
	fsz := types.size_of(tt, types.elem_of(tt, col_f.type)) if (info_s.soa_kind == 2 || info_s.soa_kind == 3) else types.size_of(tt, types.info_of(tt, col_f.type).elem)
	mov_r64_m64(e, .RAX, .RBP, -i32(base_slot))
	if info_s.soa_kind == 1 || info_s.soa_kind == 4 {
		stride := 0
		if len(data_s.fields) > 1 { stride = data_s.fields[1].offset - data_s.fields[0].offset }
		if stride != 0 {
			mov_r64_m64(e, .RCX, .RBP, -i32(lane_slot))
			mov_r64_imm64(e, .RDX, u64(stride))
			imul_r64_r64(e, .RCX, .RDX)
			add_r64_r64(e, .RAX, .RCX)
		}
	} else {
		mov_r64_m64(e, .RCX, .RBP, -i32(lane_slot))
		shl_r64_imm8(e, .RCX, 3)
		add_r64_r64(e, .RAX, .RCX)
		mov_r64_m64(e, .RAX, .RAX, 0)
	}
	mov_r64_m64(e, .RDX, .RBP, -i32(idx_slot))
	mov_r64_imm64(e, .RCX, u64(fsz))
	imul_r64_r64(e, .RDX, .RCX)
	add_r64_r64(e, .RAX, .RDX)
}

@(private)
emit_soa_gather :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	base_slot, idx_slot, soa_id := emit_soa_setup(p, expr)
	emit_soa_gather_slots(p, base_slot, idx_slot, soa_id)
}

@(private)
emit_soa_gather_slots :: proc(p: ^Proc_Builder, base_slot: int, idx_slot: int, soa_id: types.ID) {
	e := &p.m.e
	tt := &p.m.program.types
	info_s := types.info_of(tt, soa_id)
	elem_base := strip_distinct_mat(tt, info_s.elem)
	elem_size := types.size_of(tt, info_s.elem)
	temp_off := alloc_temp(p, elem_size)
	emit_zero_bytes_at_rbp(p, -i32(temp_off), elem_size)
	leaves_g := types.soa_flatten_fields(tt, elem_base)
	defer delete(leaves_g)
	for leaf_g, li_g in leaves_g {
		fsz := types.size_of(tt, leaf_g.type)
		emit_soa_col_addr(p, base_slot, idx_slot, soa_id, li_g)
		emit_copy_bytes_to(e, fsz, .RBP, -i32(temp_off) + i32(leaf_g.elem_offset))
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}
// Scatter-back merge for SOA ref loops: store a leaf from the loop-var copy
// only when it differs from the iteration-start snapshot, so direct writes
// through &v (to real storage) are not clobbered by stale copy values.
@(private)
emit_soa_merge :: proc(p: ^Proc_Builder, stmt: ^checked.Stmt) {
	e := &p.m.e
	tt := &p.m.program.types
	if stmt.lhs == nil || stmt.expr == nil || stmt.local < 0 {
		return
	}
	base_slot, idx_slot, soa_id := emit_soa_setup(p, stmt.lhs)
	info_s := types.info_of(tt, soa_id)
	elem_base := strip_distinct_mat(tt, info_s.elem)
	leaves_m := types.soa_flatten_fields(tt, elem_base)
	defer delete(leaves_m)
	col_slot_m := alloc_temp(p, 8)
	for leaf_m, li_m in leaves_m {
		fsz_m := types.size_of(tt, leaf_m.type)
		if fsz_m == 0 { continue }
		emit_soa_col_addr(p, base_slot, idx_slot, soa_id, li_m)
		mov_m64_r64(e, .RBP, -i32(col_slot_m), .RAX)
		// Reload per leaf: emit_copy_bytes clobbers R8/R9.
		lea_r64_m64(e, .R8, .RBP, local_disp_of(p, stmt.expr.local))
		lea_r64_m64(e, .R9, .RBP, local_disp_of(p, stmt.local))
		loop_m := new_label(p)
		store_m := new_label(p)
		done_m := new_label(p)
		xor_r32_r32(e, .RCX, .RCX)
		bind_label(p, loop_m)
		cmp_r64_imm32(e, .RCX, u32(fsz_m))
		emit_jcc(p, .AE, done_m)
		mov_r64_r64(e, .RAX, .R8)
		add_r64_r64(e, .RAX, .RCX)
		movzx_r64_m8(e, .RAX, .RAX, i32(leaf_m.elem_offset))
		mov_r64_r64(e, .RDX, .R9)
		add_r64_r64(e, .RDX, .RCX)
		movzx_r64_m8(e, .RDX, .RDX, i32(leaf_m.elem_offset))
		cmp_r64_r64(e, .RAX, .RDX)
		emit_jcc(p, .NE, store_m)
		add_r64_imm32(e, .RCX, 1)
		emit_jmp(p, loop_m)
		bind_label(p, store_m)
		mov_r64_r64(e, .RAX, .R8)
		if leaf_m.elem_offset != 0 {
			add_r64_imm32(e, .RAX, u32(leaf_m.elem_offset))
		}
		mov_r64_m64(e, .RCX, .RBP, -i32(col_slot_m))
		emit_copy_bytes(e, fsz_m)
		emit_jmp(p, done_m)
		bind_label(p, done_m)
	}
}

// Soa_Loc identifies one element of an #soa collection: either an Index into
// it or a '#soa^' pointer to the element, plus the byte offset of the final
// value inside the element.
@(private)
Soa_Loc :: struct {
	index:      ^checked.Expr, // Index into an #soa value (nil for a pointer)
	ptr:        ^checked.Expr, // #soa pointer to the element (nil for an index)
	elem_off:   int,
	size:       int,
	dyn:        ^checked.Expr, // runtime index into an array inside the element
	dyn_stride: int,
}

// A multi-assignment target that is a multi-lane swizzle of an #soa element:
// the element base and index are evaluated once, in target order, and every
// lane is written into its real column from the assignment's result temp.
@(private)
Soa_Sw_Target :: struct {
	base_slot: int,
	idx_slot:  int,
	soa_id:    types.ID,
	first:     int,
	ok:        bool,
}

@(private)
soa_loc_id :: proc(tt: ^types.Table, loc: Soa_Loc) -> types.ID {
	t := loc.ptr.type if loc.ptr != nil else loc.index.left.type
	for types.is_distinct(tt, t) {
		t = types.elem_of(tt, t)
	}
	if types.kind_of(tt, t) == .Soa_Pointer {
		return types.info_of(tt, t).elem
	}
	if types.kind_of(tt, t) == .Pointer {
		t = types.elem_of(tt, t)
		for types.is_distinct(tt, t) {
			t = types.elem_of(tt, t)
		}
	}
	return t
}

// soa_loc_prepare evaluates the element base and index of a location.
@(private)
soa_loc_prepare :: proc(p: ^Proc_Builder, loc: Soa_Loc) -> (base_slot: int, idx_slot: int, soa_id: types.ID) {
	if loc.ptr != nil {
		return emit_soa_ptr_pair_slots(p, loc.ptr)
	}
	return emit_soa_setup(p, loc.index)
}

// soa_target resolves an lvalue expression to the #soa element it addresses
// and the static byte offset of the final value inside that element: it walks
// fields and array indices down to the Index into the SOA collection (or the
// dereference of an '#soa^' pointer). A non-constant index is returned as
// `dyn` (scaled by `dyn_stride`); the caller can still resolve it when the
// lanes it selects are uniform SOA leaves.
@(private)
soa_target :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> (loc: Soa_Loc, ok: bool) {
	tt := &p.m.program.types
	cur := expr
	off := 0
	for cur != nil {
		if types.kind_of(tt, strip_distinct_mat(tt, cur.type)) == .Soa_Pointer {
			loc.ptr = cur
			loc.elem_off = off
			loc.size = types.size_of(tt, expr.type)
			return loc, true
		}
		#partial switch cur.kind {
		case .Field:
			off += cur.field_offset
			cur = cur.left
		case .Swizzle:
			if len(cur.args) != 1 {
				return {}, false
			}
			cur = cur.args[0]
		case .Index:
			if is_soa_index_base(tt, cur) {
				loc.index = cur
				loc.elem_off = off
				loc.size = types.size_of(tt, expr.type)
				loc.dyn = loc.dyn
				return loc, true
			}
			if cur.left == nil || cur.right == nil {
				return {}, false
			}
			base_t := cur.left.type
			if types.kind_of(tt, base_t) == .Pointer {
				base_t = types.elem_of(tt, base_t)
			}
			stride := types.size_of(tt, types.elem_of(tt, base_t))
			if cur.right.kind == .Int_Literal {
				off += int(cur.right.int_value) * stride
			} else {
				if loc.dyn != nil || types.kind_of(tt, base_t) != .Array {
					return {}, false
				}
				loc.dyn = cur.right
				loc.dyn_stride = stride
			}
			cur = cur.left
		case .Deref:
			if cur.left == nil || types.kind_of(tt, strip_distinct_mat(tt, cur.left.type)) != .Soa_Pointer {
				return {}, false
			}
			loc.ptr = cur.left
			loc.elem_off = off
			loc.size = types.size_of(tt, expr.type)
			return loc, true
		case:
			return {}, false
		}
	}
	return {}, false
}

// emit_soa_single_leaf_addr addresses [byte_off, byte_off+size) of an SOA
// element when it lies entirely in one leaf column; reports whether it did.
@(private)
emit_soa_single_leaf_addr :: proc(p: ^Proc_Builder, loc: Soa_Loc, byte_off: int, size: int) -> bool {
	tt := &p.m.program.types
	soa_id := soa_loc_id(tt, loc)
	info := types.info_of(tt, soa_id)
	leaves := types.soa_flatten_fields(tt, strip_distinct_mat(tt, info.elem))
	defer delete(leaves)
	for leaf, li in leaves {
		lsz := types.size_of(tt, leaf.type)
		if byte_off >= leaf.elem_offset && byte_off + size <= leaf.elem_offset + lsz {
			base_slot, idx_slot, _ := soa_loc_prepare(p, loc)
			emit_soa_col_addr(p, base_slot, idx_slot, soa_id, li)
			if sub := byte_off - leaf.elem_offset; sub != 0 {
				add_r64_imm32(&p.m.e, .RAX, u32(sub))
			}
			return true
		}
	}
	return false
}

// soa_dynamic_lane_addr resolves `soa[i].field[j]` (j runtime) to a real column
// address when the field's lanes are uniform SOA leaves: lane = first leaf + j.
@(private)
soa_dynamic_lane_addr :: proc(p: ^Proc_Builder, loc: Soa_Loc) -> bool {
	e := &p.m.e
	tt := &p.m.program.types
	field_off := loc.elem_off
	dyn := loc.dyn
	stride := loc.dyn_stride
	soa_id := soa_loc_id(tt, loc)
	info := types.info_of(tt, soa_id)
	leaves := types.soa_flatten_fields(tt, strip_distinct_mat(tt, info.elem))
	defer delete(leaves)
	first := -1
	for leaf, li in leaves {
		if leaf.elem_offset == field_off {
			first = li
			break
		}
	}
	if first < 0 {
		return false
	}
	// Every lane must be its own leaf of `stride` bytes, in order.
	nlanes := 0
	for k := 0; first + k < len(leaves); k += 1 {
		leaf := leaves[first + k]
		if leaf.elem_offset != field_off + k * stride || types.size_of(tt, leaf.type) != stride {
			break
		}
		nlanes += 1
	}
	if nlanes == 0 {
		return false
	}
	base_slot, idx_slot, _ := soa_loc_prepare(p, loc)
	lane_slot := alloc_temp(p, 8)
	emit_expr(p, dyn)
	mov_m64_r64(e, .RBP, -i32(lane_slot), .RAX)
	ok_lane := new_label(p)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .GE, ok_lane)
	mov_r32_imm32(e, .RCX, u32(nlanes))
	emit_bounds_fail_index(p)
	bind_label(p, ok_lane)
	ok_high := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(lane_slot))
	cmp_r64_imm32(e, .RAX, u32(nlanes))
	emit_jcc(p, .L, ok_high)
	mov_r32_imm32(e, .RCX, u32(nlanes))
	emit_bounds_fail_index(p)
	bind_label(p, ok_high)
	// The columns of a split field need not be evenly spaced (page
	// staggering, mixed field sizes): dispatch on the lane instead of
	// assuming one stride.
	done_l := new_label(p)
	for k in 0 ..< nlanes {
		next_l := new_label(p)
		mov_r64_m64(e, .RAX, .RBP, -i32(lane_slot))
		cmp_r64_imm32(e, .RAX, u32(k))
		emit_jcc(p, .NE, next_l)
		emit_soa_col_addr(p, base_slot, idx_slot, soa_id, first + k)
		leaf_off := leaves[first + k].elem_offset
		sub_off := field_off + k * stride - leaf_off
		if sub_off != 0 {
			add_r64_imm32(e, .RAX, u32(sub_off))
		}
		emit_jmp(p, done_l)
		bind_label(p, next_l)
	}
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(p, done_l)
	return true
}

// soa_multileaf_target reports whether the lvalue covers more than one SOA
// leaf column (a whole '#soa_split' field, for instance): such a target has no
// single address, so it is read into a temp and scattered back.
@(private)
soa_multileaf_target :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> (loc: Soa_Loc, ok: bool) {
	loc_t, loc_ok := soa_target(p, expr)
	if !loc_ok || loc_t.dyn != nil {
		return {}, false
	}
	tt := &p.m.program.types
	soa_id := soa_loc_id(tt, loc_t)
	info := types.info_of(tt, soa_id)
	leaves := types.soa_flatten_fields(tt, strip_distinct_mat(tt, info.elem))
	defer delete(leaves)
	n := 0
	for leaf in leaves {
		fsz := types.size_of(tt, leaf.type)
		if leaf.elem_offset < loc_t.elem_off + loc_t.size && loc_t.elem_off < leaf.elem_offset + fsz {
			n += 1
		}
	}
	if n > 1 {
		return loc_t, true
	}
	return {}, false
}

// soa_swizzle_target_check reports whether a multi-lane swizzle target selects
// uniform leaves of one #soa element, without evaluating anything: the
// element location, its type and the first selected column.
@(private)
soa_swizzle_target_check :: proc(p: ^Proc_Builder, lhs: ^checked.Expr) -> (loc: Soa_Loc, soa_id: types.ID, first: int, ok: bool) {
	tt := &p.m.program.types
	lanes: [16]int
	base, count := swizzle_flatten(lhs, &lanes)
	if base == nil || count < 2 || count > 16 {
		return {}, types.INVALID, -1, false
	}
	loc_v, loc_ok := soa_target(p, base)
	if !loc_ok || loc_v.dyn != nil {
		return {}, types.INVALID, -1, false
	}
	soa_id = soa_loc_id(tt, loc_v)
	lane_sz := types.size_of(tt, types.elem_of(tt, strip_distinct_mat(tt, lhs.type)))
	first_v, _, plan_ok := soa_swizzle_plan(tt, loc_v, soa_id, count, lanes, lane_sz)
	if !plan_ok {
		return {}, types.INVALID, -1, false
	}
	return loc_v, soa_id, first_v, true
}

// emit_soa_swizzle_from_temp writes the lanes of a multi-lane swizzle target
// staged in the result temp at src_off into their real #soa columns. The
// source lane order is the swizzle's written order; `broadcast` replays the
// single source lane for every target lane (a scalar assigned to a swizzle).
@(private)
emit_soa_swizzle_from_temp :: proc(p: ^Proc_Builder, t: Soa_Sw_Target, lhs: ^checked.Expr, src_off: int, broadcast: bool) {
	e := &p.m.e
	tt := &p.m.program.types
	lanes: [16]int
	_, count := swizzle_flatten(lhs, &lanes)
	lane_sz := types.size_of(tt, types.elem_of(tt, strip_distinct_mat(tt, lhs.type)))
	for k in 0 ..< count {
		emit_soa_col_addr(p, t.base_slot, t.idx_slot, t.soa_id, t.first + lanes[k])
		mov_r64_r64(e, .RCX, .RAX)
		src_k := 0 if broadcast else k
		lea_r64_m64(e, .RAX, .RBP, -i32(src_off) + i32(src_k * lane_sz))
		emit_copy_bytes(e, lane_sz)
	}
}

// emit_soa_field_scatter writes the bytes of a field staged at src_slot (a
// pointer to field_size bytes) into the SOA leaf columns they came from.
@(private)
emit_soa_field_scatter :: proc(p: ^Proc_Builder, loc: Soa_Loc, src_slot: int) {
	e := &p.m.e
	tt := &p.m.program.types
	base_slot, idx_slot, soa_id := soa_loc_prepare(p, loc)
	info_s := types.info_of(tt, soa_id)
	elem_base := strip_distinct_mat(tt, info_s.elem)
	leaves := types.soa_flatten_fields(tt, elem_base)
	defer delete(leaves)
	for leaf, li in leaves {
		fsz := types.size_of(tt, leaf.type)
		lo := max(leaf.elem_offset, loc.elem_off)
		hi := min(leaf.elem_offset + fsz, loc.elem_off + loc.size)
		if lo >= hi {
			continue
		}
		emit_soa_col_addr(p, base_slot, idx_slot, soa_id, li)
		mov_r64_r64(e, .RCX, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(src_slot))
		if lo - loc.elem_off != 0 {
			add_r64_imm32(e, .RAX, u32(lo - loc.elem_off))
		}
		emit_copy_bytes(e, hi - lo)
	}
}

// soa_swizzle_plan checks that every lane of a swizzle selects a uniform leaf
// of the #soa element field at loc: it returns the first selected leaf index
// and the number of consecutive leaves starting there.
@(private)
soa_swizzle_plan :: proc(tt: ^types.Table, loc: Soa_Loc, soa_id: types.ID, count: int, lanes: [16]int, lane_sz: int) -> (first: int, nlanes: int, ok: bool) {
	info := types.info_of(tt, soa_id)
	leaves := types.soa_flatten_fields(tt, strip_distinct_mat(tt, info.elem))
	defer delete(leaves)
	first = -1
	for leaf, li in leaves {
		if leaf.elem_offset == loc.elem_off {
			first = li
			break
		}
	}
	if first < 0 {
		return -1, 0, false
	}
	for k := 0; first + k < len(leaves); k += 1 {
		leaf := leaves[first + k]
		if lane_sz == 0 || leaf.elem_offset != loc.elem_off + k * lane_sz || types.size_of(tt, leaf.type) != lane_sz {
			break
		}
		nlanes += 1
	}
	for k in 0 ..< count {
		lane_i := lanes[k]
		if lane_i < 0 || lane_i >= nlanes {
			return first, nlanes, false
		}
	}
	return first, nlanes, true
}

// emit_soa_swizzle_store writes a multi-lane swizzle assigned to an #soa
// element field (`s[i].col.yx = v`, `p.pos.yx = v`): each lane goes to its own
// leaf column. Reports whether it handled the target (the lanes must be
// uniform leaves of the field).
@(private)
emit_soa_swizzle_store :: proc(p: ^Proc_Builder, stmt: ^checked.Stmt) -> bool {
	e := &p.m.e
	tt := &p.m.program.types
	sw := stmt.lhs
	// Compose chained swizzles down to their base storage and the selected
	// base lanes (`s[i].zyx.xy` -> base s[i], lanes {2, 1}).
	sw_lanes: [16]int
	sw_base, sw_count := swizzle_flatten(sw, &sw_lanes)
	if sw_base == nil || sw_count < 2 || sw_count > 16 {
		return false
	}
	loc, ok := soa_target(p, sw_base)
	if !ok || loc.dyn != nil {
		return false
	}
	soa_id := soa_loc_id(tt, loc)
	lane_sz := types.size_of(tt, types.elem_of(tt, strip_distinct_mat(tt, sw.type)))
	first, _, plan_ok := soa_swizzle_plan(tt, loc, soa_id, sw_count, sw_lanes, lane_sz)
	if !plan_ok {
		return false
	}
	rhs_sz := types.size_of(tt, sw.type)
	rhs_off := alloc_temp(p, rhs_sz)
	emit_expr(p, stmt.expr)
	emit_copy_bytes_to(e, rhs_sz, .RBP, -i32(rhs_off))
	base_slot, idx_slot, _ := soa_loc_prepare(p, loc)
	for k in 0 ..< sw_count {
		lane_i := sw_lanes[k]
		emit_soa_col_addr(p, base_slot, idx_slot, soa_id, first + lane_i)
		mov_r64_r64(e, .RCX, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(rhs_off) + i32(k * lane_sz))
		emit_copy_bytes(e, lane_sz)
	}
	return true
}

@(private)
emit_soa_scatter :: proc(p: ^Proc_Builder, expr: ^checked.Expr, src_slot: int) {	e := &p.m.e
	tt := &p.m.program.types
	base_slot, idx_slot, soa_id := emit_soa_setup(p, expr)
	info_s := types.info_of(tt, soa_id)
	elem_base := strip_distinct_mat(tt, info_s.elem)
	leaves_s := types.soa_flatten_fields(tt, elem_base)
	defer delete(leaves_s)
	for leaf_s, li_s in leaves_s {
		fsz := types.size_of(tt, leaf_s.type)
		emit_soa_col_addr(p, base_slot, idx_slot, soa_id, li_s)
		mov_r64_r64(e, .RCX, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(src_slot))
		if leaf_s.elem_offset != 0 {
			add_r64_imm32(e, .RAX, u32(leaf_s.elem_offset))
		}
		emit_copy_bytes(e, fsz)
	}
}
@(private)
emit_soa_literal :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	soa_id := strip_distinct_mat(tt, expr.type)
	info_s := types.info_of(tt, soa_id)
	data_s := types.soa_data_current(tt, soa_id)
	elem_base := strip_distinct_mat(tt, info_s.elem)
	temp_off := alloc_temp(p, types.size_of(tt, expr.type))
	emit_zero_bytes_at_rbp(p, -i32(temp_off), types.size_of(tt, expr.type))
	src_slot := alloc_temp(p, 8)
	written_l := 0
	leaves_l := types.soa_flatten_fields(tt, elem_base)
	defer delete(leaves_l)
	for arg_l, i_l in expr.args {
		if arg_l == nil { continue }
		written_l = i_l + 1
		emit_expr(p, arg_l)
		mov_m64_r64(e, .RBP, -i32(src_slot), .RAX)
		for leaf_l, li_l in leaves_l {
			fsz := types.size_of(tt, leaf_l.type)
			col_f := data_s.fields[li_l]
			mov_r64_m64(e, .RAX, .RBP, -i32(src_slot))
			if leaf_l.elem_offset != 0 {
				add_r64_imm32(e, .RAX, u32(leaf_l.elem_offset))
			}
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off) + i32(col_f.offset + i_l * fsz))
			emit_copy_bytes(e, fsz)
		}
	}
	if info_s.soa_kind == 4 {
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		mov_r64_imm64(e, .RDX, u64(written_l))
		mov_m64_r64(e, .RCX, i32(types.size_of(tt, expr.type) - 8), .RDX)
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

// Scatter one element into a dynamic/fixed-dynamic SOA header.
// R12 must hold the destination index on entry.
// src_temp: staged element temp when src_soa == INVALID; otherwise a SOA slice header temp
// with src_idx_reg holding the source index.
@(private)
emit_array_literal :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.type)) == .Soa {
		emit_soa_literal(p, expr)
		return
	}
	lit_type := expr.type
	for types.is_distinct(&p.m.program.types, lit_type) {
		lit_type = types.elem_of(&p.m.program.types, lit_type)
	}
	info := types.info_of(&p.m.program.types, lit_type)
	elem_type := info.elem
	elem_size := types.size_of(&p.m.program.types, elem_type)
	lit_size := types.size_of(&p.m.program.types, expr.type)
	// The global-init procedure runs once at startup, and its frame is gone
	// by the time anything it stored is used again (a map value's slice
	// backing array, for instance). Aggregate literals in it therefore live
	// in static data instead of its frame.
	static_slot := -1
	temp_off := 0
	if p.procedure != nil && p.procedure.is_global_init {
		static_slot = ti_alloc_data(p.m, lit_size, types.align_of(&p.m.program.types, expr.type))
		emit_literal_base(p, .RCX, static_slot, 0)
		emit_zero_bytes_at_base(p, .RCX, lit_size)
	} else {
		temp_off = alloc_temp(p, lit_size)
		emit_zero_bytes_at_rbp(p, -i32(temp_off), lit_size)
	}
	written_count := 0
	for arg, i in expr.args {
		if arg == nil {
			continue
		}
		emit_expr(p, arg)
		emit_literal_base(p, .RCX, static_slot, temp_off)
		off := i * elem_size
		elem_kind := types.kind_of(&p.m.program.types, elem_type)
		if is_aggregate_type(p, elem_type) {
			if off != 0 {
				add_r64_imm32(e, .RCX, u32(off))
			}
			emit_copy_bytes(e, elem_size)
		} else if elem_kind == .Bit_Set {
			emit_store_bitset_to_mem(p, elem_type, .RCX, i32(off))
		} else if is_int_scalar_kind(elem_kind) {
			emit_store_int_result_to_mem(p, elem_type, .RCX, i32(off))
		} else if is_float_kind(elem_kind) {
			emit_store_typed_float(p, elem_type, .RCX, i32(off))
		} else {
			mov_m64_r64(e, .RCX, i32(off), .RAX)
		}
		// Keyed literals leave holes before the last value: the length of a
		// fixed capacity dynamic literal is one past its highest given index.
		written_count = i + 1
	}
	if types.kind_of(&p.m.program.types, lit_type) == .Dynamic && types.info_of(&p.m.program.types, lit_type).is_fixed_cap {
		emit_literal_base(p, .RCX, static_slot, temp_off)
		mov_r64_imm64(e, .RDX, u64(written_count))
		mov_m64_r64(e, .RCX, i32(types.fixed_cap_len_offset(&p.m.program.types, elem_type, types.info_of(&p.m.program.types, lit_type).array_len)), .RDX)
	}
	emit_literal_base(p, .RAX, static_slot, temp_off)
}

// emit_literal_base loads the base of an aggregate literal into dst: a static
// .data slot when the global-init procedure materialized one, else the frame
// temporary at -temp_off(%rbp).
@(private)
emit_literal_base :: proc(p: ^Proc_Builder, dst: Reg, static_slot, temp_off: int) {
	if static_slot >= 0 {
		disp := lea_reg_rip(&p.m.e, dst)
		append(&p.m.relocations, elf.Relocation{
			offset = u64(disp),
			kind = .PC32,
			target = .Data,
			addend = i64(static_slot) - 4,
		})
		append(&p.m.static_temp_fixups, Static_Temp_Fixup{
			reloc_index = len(p.m.relocations) - 1,
			slot_off = static_slot,
		})
	} else {
		lea_r64_m64(&p.m.e, dst, .RBP, -i32(temp_off))
	}
}

// emit_zero_bytes_at_base zeroes size bytes at [base], which must not be RAX.
@(private)
emit_zero_bytes_at_base :: proc(p: ^Proc_Builder, base: Reg, size: int) {
	if size <= 0 {
		return
	}
	e := &p.m.e
	if size >= 32 {
		emit_zero_fill_at(p, base, 0, size)
		return
	}
	xor_r32_r32(e, .RAX, .RAX)
	off := 0
	for off + 8 <= size {
		mov_m64_r64(e, base, i32(off), .RAX)
		off += 8
	}
	for off < size {
		mov_m8_r64(e, base, i32(off), .RAX)
		off += 1
	}
}

@(private)
emit_soa_slice :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	soa_id := strip_distinct_mat(tt, expr.left.type)
	info_s := types.info_of(tt, soa_id)
	data_s := types.soa_data_current(tt, soa_id)
	base_slot := alloc_temp(p, 8)
	emit_expr(p, expr.left)
	mov_m64_r64(e, .RBP, -i32(base_slot), .RAX)
	len_slot := alloc_temp(p, 8)
	if info_s.soa_kind == 1 {
		mov_r64_imm64(e, .RAX, u64(info_s.array_len))
	} else if info_s.soa_kind == 4 {
		mov_r64_m64(e, .RAX, .RBP, -i32(base_slot))
		mov_r64_m64(e, .RAX, .RAX, i32(types.size_of(tt, soa_id) - 8))
	} else {
		mov_r64_m64(e, .RAX, .RBP, -i32(base_slot))
		mov_r64_m64(e, .RAX, .RAX, i32(types.soa_len_offset(tt, soa_id)))
	}
	mov_m64_r64(e, .RBP, -i32(len_slot), .RAX)
	lo_slot := alloc_temp(p, 8)
	hi_slot := alloc_temp(p, 8)
	if expr.low != nil {
		emit_expr(p, expr.low)
	} else {
		xor_r32_r32(e, .RAX, .RAX)
	}
	mov_m64_r64(e, .RBP, -i32(lo_slot), .RAX)
	if expr.high != nil {
		emit_expr(p, expr.high)
	} else {
		mov_r64_m64(e, .RAX, .RBP, -i32(len_slot))
	}
	mov_m64_r64(e, .RBP, -i32(hi_slot), .RAX)
	// Bounds: 0 <= lo <= hi <= len
	test_r64_r64(e, .RAX, .RAX)
	lo_ok := new_label(p)
	emit_jcc(p, .GE, lo_ok)
	emit_bounds_fail_slice(p, lo_slot, hi_slot, len_slot)
	bind_label(p, lo_ok)
	mov_r64_m64(e, .RAX, .RBP, -i32(lo_slot))
	mov_r64_m64(e, .RCX, .RBP, -i32(hi_slot))
	cmp_r64_r64(e, .RAX, .RCX)
	hi_ok := new_label(p)
	emit_jcc(p, .BE, hi_ok)
	emit_bounds_fail_slice(p, lo_slot, hi_slot, len_slot)
	bind_label(p, hi_ok)
	mov_r64_m64(e, .RCX, .RBP, -i32(hi_slot))
	mov_r64_m64(e, .RDX, .RBP, -i32(len_slot))
	cmp_r64_r64(e, .RCX, .RDX)
	len_ok := new_label(p)
	emit_jcc(p, .BE, len_ok)
	emit_bounds_fail_slice(p, lo_slot, hi_slot, len_slot)
	bind_label(p, len_ok)
	res_id := strip_distinct_mat(tt, expr.type)
	temp_off := alloc_temp(p, types.size_of(tt, expr.type))
	emit_zero_bytes_at_rbp(p, -i32(temp_off), types.size_of(tt, expr.type))
	for ci_sl in 0 ..< types.soa_col_count(tt, soa_id) {
		col_f := data_s.fields[ci_sl]
		fsz := types.size_of(tt, types.elem_of(tt, col_f.type)) if (info_s.soa_kind == 2 || info_s.soa_kind == 3) else types.size_of(tt, types.info_of(tt, col_f.type).elem)
		if info_s.soa_kind == 1 || info_s.soa_kind == 4 {
			mov_r64_m64(e, .RAX, .RBP, -i32(base_slot))
			if col_f.offset != 0 {
				add_r64_imm32(e, .RAX, u32(col_f.offset))
			}
		} else {
			mov_r64_m64(e, .RAX, .RBP, -i32(base_slot))
			mov_r64_m64(e, .RAX, .RAX, i32(col_f.offset))
		}
		mov_r64_m64(e, .RDX, .RBP, -i32(lo_slot))
		mov_r64_imm64(e, .RCX, u64(fsz))
		imul_r64_r64(e, .RDX, .RCX)
		add_r64_r64(e, .RAX, .RDX)
		mov_m64_r64(e, .RBP, -i32(temp_off) + i32(ci_sl * 8), .RAX)
	}
	mov_r64_m64(e, .RAX, .RBP, -i32(hi_slot))
	mov_r64_m64(e, .RCX, .RBP, -i32(lo_slot))
	sub_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .RBP, -i32(temp_off) + i32(types.soa_len_offset(tt, res_id)), .RAX)
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

@(private)
emit_slice_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	base_kind := types.kind_of(tt, expr.left.type)
	// A multi-pointer slice with no high bound stays a plain pointer even if
	// sema retagged the result type (e.g. implicit conversion to rawptr).
	is_mp_result := base_kind == .Multi_Pointer && expr.high == nil && types.kind_of(tt, expr.type) != .Slice && types.kind_of(tt, expr.type) != .Dynamic
	if types.kind_of(tt, expr.type) == .Multi_Pointer || is_mp_result {
		stride_mp := types.size_of(tt, types.elem_of(tt, expr.left.type))
		emit_expr(p, expr.left)
		if expr.low != nil {
			push_rax(p)
			emit_expr(p, expr.low)
			if stride_mp != 1 {
				mov_r64_imm64(e, .RCX, u64(stride_mp))
				imul_r64_r64(e, .RAX, .RCX)
			}
			pop_reg(p, .RCX)
			add_r64_r64(e, .RAX, .RCX)
		}
		return
	}
	if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Soa {
		emit_soa_slice(p, expr)
		return
	}
	temp_off := alloc_temp(p, 16)
	stride := 1

	slice_base_ty := expr.left.type
	for types.is_distinct(tt, slice_base_ty) {
		slice_base_ty = types.elem_of(tt, slice_base_ty)
	}
	if base_kind == .Pointer && types.kind_of(tt, types.elem_of(tt, expr.left.type)) == .Array {
		ptr_elem_sl := types.elem_of(tt, expr.left.type)
		for types.is_distinct(tt, ptr_elem_sl) { ptr_elem_sl = types.elem_of(tt, ptr_elem_sl) }
		info := types.info_of(tt, ptr_elem_sl)
		stride = types.size_of(tt, info.elem)
		emit_expr(p, expr.left)
		mov_r64_r64(e, .RCX, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		mov_m64_r64(e, .RAX, 0, .RCX)
		mov_r64_imm64(e, .RCX, u64(info.array_len))
		mov_m64_r64(e, .RAX, 8, .RCX)
	} else if base_kind == .Pointer {
		stride = types.size_of(tt, types.elem_of(tt, expr.left.type))
		emit_expr(p, expr.left)
		mov_r64_r64(e, .RCX, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		mov_m64_r64(e, .RAX, 0, .RCX)
		mov_r64_imm64(e, .RCX, 0x7fffffffffffffff)
		mov_m64_r64(e, .RAX, 8, .RCX)
	} else if base_kind == .Array {
		info := types.info_of(tt, slice_base_ty)
		stride = types.size_of(tt, info.elem)
		emit_expr(p, expr.left)
		mov_r64_r64(e, .RCX, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		mov_m64_r64(e, .RAX, 0, .RCX)
		mov_r64_imm64(e, .RCX, u64(info.array_len))
		mov_m64_r64(e, .RAX, 8, .RCX)
	} else if base_kind == .Rawptr {
		stride = types.size_of(tt, types.elem_of(tt, expr.type))
		emit_expr(p, expr.left)
		mov_r64_r64(e, .RCX, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		mov_m64_r64(e, .RAX, 0, .RCX)
		mov_r64_imm64(e, .RCX, 0x7fffffffffffffff)
		mov_m64_r64(e, .RAX, 8, .RCX)
	} else if base_kind == .Multi_Pointer {
		stride = types.size_of(tt, types.elem_of(tt, expr.left.type))
		emit_expr(p, expr.left)
		mov_r64_r64(e, .RCX, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		mov_m64_r64(e, .RAX, 0, .RCX)
		mov_r64_imm64(e, .RCX, 0x7fffffffffffffff)
		mov_m64_r64(e, .RAX, 8, .RCX)
	} else {
		if base_kind == .Slice || base_kind == .Dynamic || base_kind == .String || base_kind == .CString {
			stride = types.size_of(tt, types.elem_of(tt, slice_base_ty))
		}
		emit_expr(p, expr.left) // address of string/slice header
		if base_kind == .Dynamic && types.info_of(tt, slice_base_ty).is_fixed_cap {
			mov_r64_r64(e, .RCX, .RAX)
			mov_r64_m64(e, .RDX, .RAX, i32(types.fixed_cap_len_offset(tt, types.elem_of(tt, slice_base_ty), types.info_of(tt, slice_base_ty).array_len)))
		} else {
			mov_r64_m64(e, .RCX, .RAX, 0)
			mov_r64_m64(e, .RDX, .RAX, 8)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		mov_m64_r64(e, .RAX, 0, .RCX)
		mov_m64_r64(e, .RAX, 8, .RDX)
	}

	// Low bound (default 0).
	if expr.low != nil {
		emit_expr(p, expr.low)
	} else {
		mov_r32_imm32(e, .RAX, 0)
	}
	push_rax(p)

	// High bound (default = current length).
	if expr.high != nil {
		emit_expr(p, expr.high)
	} else {
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		mov_r64_m64(e, .RAX, .RCX, 8)
	}

	// Bounds check: 0 <= low <= high <= total length. Slicing a zero-length
	// (flexible) array member is unchecked.
	flex_zero_arr := false
	{
		flex_ty := slice_base_ty
		if base_kind == .Pointer {
			flex_ty = types.elem_of(tt, expr.left.type)
			for types.is_distinct(tt, flex_ty) {
				flex_ty = types.elem_of(tt, flex_ty)
			}
		}
		if types.kind_of(tt, flex_ty) == .Array && types.info_of(tt, flex_ty).array_len == 0 {
			flex_zero_arr = true
		}
	}
	if flex_zero_arr || p.no_bounds_check {
		// No failure path: #no_bounds_check code (and flexible-array members)
		// goes straight to the scaled start pointer below.
		pop_reg(p, .RCX) // low bound; rax = high bound
	} else {
		lea_r64_m64(e, .R10, .RBP, -i32(temp_off))
		mov_r64_m64(e, .R10, .R10, 8) // total length
		ok_high := new_label(p)
		cmp_r64_r64(e, .RAX, .R10)
		emit_jcc(p, .LE, ok_high)
		{
			// low is still on the stack; the high-only failure reports 0:hi.
			_, _, _, v0, v1, v2 := ensure_bounds_temps(p)
			mov_r32_imm32(e, .RCX, 0)
			mov_m64_r64(e, .RBP, -i32(v0), .RCX)
			mov_m64_r64(e, .RBP, -i32(v1), .RAX)
			mov_m64_r64(e, .RBP, -i32(v2), .R10)
			emit_bounds_fail_slice_direct(p)
		}
		bind_label(p, ok_high)

		pop_reg(p, .RCX) // low bound; rax = high bound
		ok_low := new_label(p)
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(p, .GE, ok_low)
		{
			_, _, _, v0, v1, v2 := ensure_bounds_temps(p)
			mov_m64_r64(e, .RBP, -i32(v0), .RCX)
			mov_m64_r64(e, .RBP, -i32(v1), .RAX)
			mov_m64_r64(e, .RBP, -i32(v2), .R10)
			emit_bounds_fail_slice_direct(p)
		}
		bind_label(p, ok_low)
		ok_order := new_label(p)
		cmp_r64_r64(e, .RCX, .RAX)
		emit_jcc(p, .LE, ok_order)
		{
			_, _, _, v0, v1, v2 := ensure_bounds_temps(p)
			mov_m64_r64(e, .RBP, -i32(v0), .RCX)
			mov_m64_r64(e, .RBP, -i32(v1), .RAX)
			mov_m64_r64(e, .RBP, -i32(v2), .R10)
			emit_bounds_fail_slice_direct(p)
		}
		bind_label(p, ok_order)
	}

	mov_r64_r64(e, .RDX, .RAX) // rdx = high
	sub_r64_r64(e, .RDX, .RCX) // length = high - low (before scaling low)
	lea_r64_m64(e, .R8, .RBP, -i32(temp_off))
	mov_r64_m64(e, .R8, .R8, 0) // r8 = base data pointer
	if stride != 1 {
		mov_r64_imm64(e, .R9, u64(stride))
		imul_r64_r64(e, .RCX, .R9) // rcx = low * stride
	}
	add_r64_r64(e, .R8, .RCX) // start = data + low * stride
	lea_r64_m64(e, .R9, .RBP, -i32(temp_off))
	mov_m64_r64(e, .R9, 0, .R8)
	mov_m64_r64(e, .R9, 8, .RDX)
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

// Concatenate two string values. Each operand evaluates to the address of a
// {data, len} header in rax. Allocate a fresh header + bytes with SYS_mmap and
// return the address of the new header in rax.
@(private)
emit_map_key_not_equal :: proc(p: ^Proc_Builder, key_type: types.ID, a_base: Reg, a_off: i32, b_base: Reg, b_off: i32, ne_label: int) {
	e := &p.m.e
	tt := &p.m.program.types
	pa_temp := alloc_temp(p, 8)
	pb_temp := alloc_temp(p, 8)
	mov_r64_m64(e, .RAX, a_base, a_off)
	mov_m64_r64(e, .RBP, -i32(pa_temp), .RAX)
	lea_r64_m64(e, .RAX, b_base, b_off)
	mov_m64_r64(e, .RBP, -i32(pb_temp), .RAX)
	key_kind := types.kind_of(tt, key_type)
	if key_kind == .String {
		mov_r64_m64(e, .RAX, .RBP, -i32(pa_temp))
		mov_r64_m64(e, .RAX, .RAX, 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(pb_temp))
		mov_r64_m64(e, .RCX, .RCX, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		mov_r64_m64(e, .R8, .RBP, -i32(pa_temp))
		mov_r64_m64(e, .R8, .R8, 0)
		mov_r64_m64(e, .R9, .RBP, -i32(pb_temp))
		mov_r64_m64(e, .R9, .R9, 0)
		mov_r64_r64(e, .R10, .RAX)
		loop_label := new_label(p)
		done_label := new_label(p)
		bind_label(p, loop_label)
		test_r64_r64(e, .R10, .R10)
		emit_jcc(p, .E, done_label)
		movzx_r32_m8(e, .RAX, .R8, 0)
		movzx_r32_m8(e, .RCX, .R9, 0)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		add_r64_imm32(e, .R8, 1)
		add_r64_imm32(e, .R9, 1)
		sub_r64_imm32(e, .R10, 1)
		emit_jmp(p, loop_label)
		bind_label(p, done_label)
		return
	}
	if key_kind == .CString {
		mov_r64_m64(e, .R8, .RBP, -i32(pa_temp))
		mov_r64_m64(e, .R8, .R8, 0)
		mov_r64_m64(e, .R9, .RBP, -i32(pb_temp))
		mov_r64_m64(e, .R9, .R9, 0)
		loop_label := new_label(p)
		done_label := new_label(p)
		bind_label(p, loop_label)
		movzx_r32_m8(e, .RAX, .R8, 0)
		movzx_r32_m8(e, .RCX, .R9, 0)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, done_label)
		add_r64_imm32(e, .R8, 1)
		add_r64_imm32(e, .R9, 1)
		emit_jmp(p, loop_label)
		bind_label(p, done_label)
		return
	}
	key_size := types.size_of(tt, key_type)
	mov_r64_m64(e, .R8, .RBP, -i32(pa_temp))
	mov_r64_m64(e, .R9, .RBP, -i32(pb_temp))
	mov_r64_imm64(e, .R10, u64(key_size))
	loop_label := new_label(p)
	done_label := new_label(p)
	bind_label(p, loop_label)
	test_r64_r64(e, .R10, .R10)
	emit_jcc(p, .E, done_label)
	movzx_r32_m8(e, .RAX, .R8, 0)
	movzx_r32_m8(e, .RCX, .R9, 0)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .NE, ne_label)
	add_r64_imm32(e, .R8, 1)
	add_r64_imm32(e, .R9, 1)
	sub_r64_imm32(e, .R10, 1)
	emit_jmp(p, loop_label)
	bind_label(p, done_label)
}

// Linear scan over map entry slots. found_temp/idx_temp/free_temp/entry_temp
// are caller-allocated frame temps (8 bytes each); on exit found_temp is 1
// when a live entry matched the key in key_temp, idx_temp is its slot (or
// the slot count), free_temp is the first free slot or -1, and entry_temp
// points at the matching entry when found.
@(private)
emit_map_scan :: proc(p: ^Proc_Builder, map_type: types.ID, map_temp: int, key_temp: int, found_temp: int, idx_temp: int, free_temp: int, entry_temp: int) {
	e := &p.m.e
	tt := &p.m.program.types
	minfo := types.info_of(tt, map_type)
	entry_type := minfo.map_entry
	edata := types.struct_data(tt, entry_type)
	entry_size := types.size_of(tt, entry_type)
	used_off := edata.fields[2].offset
	key_type := minfo.key_elem
	i_temp := alloc_temp(p, 8)
	mov_r32_imm32(e, .RAX, 0)
	mov_m64_r64(e, .RBP, -i32(i_temp), .RAX)
	mov_m64_r64(e, .RBP, -i32(found_temp), .RAX)
	mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
	mov_r64_imm64(e, .RAX, ~u64(0))
	mov_m64_r64(e, .RBP, -i32(free_temp), .RAX)
	loop_label := new_label(p)
	next_label := new_label(p)
	done_label := new_label(p)
	bind_label(p, loop_label)
	mov_r64_m64(e, .RAX, .RBP, -i32(i_temp))
	mov_r64_m64(e, .RCX, .RBP, -i32(map_temp))
	mov_r64_m64(e, .RDX, .RCX, 8)
	cmp_r64_r64(e, .RAX, .RDX)
	emit_jcc(p, .AE, done_label)
	mov_r64_m64(e, .RAX, .RCX, 0)
	mov_r64_r64(e, .RCX, .RAX)
	mov_r64_m64(e, .RDX, .RBP, -i32(i_temp))
	mov_r64_imm64(e, .RAX, u64(entry_size))
	imul_r64_r64(e, .RDX, .RAX)
	add_r64_r64(e, .RCX, .RDX)
	mov_m64_r64(e, .RBP, -i32(entry_temp), .RCX)
	mov_r64_r64(e, .RAX, .RCX)
	movzx_r32_m8(e, .RAX, .RAX, i32(used_off))
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, next_label)
	emit_map_key_not_equal(p, key_type, .RBP, -i32(entry_temp), .RBP, -i32(key_temp), next_label)
	mov_r32_imm32(e, .RAX, 1)
	mov_m64_r64(e, .RBP, -i32(found_temp), .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(i_temp))
	mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
	emit_jmp(p, done_label)
	bind_label(p, next_label)
	mov_r64_m64(e, .RAX, .RBP, -i32(i_temp))
	add_r64_imm32(e, .RAX, 1)
	mov_m64_r64(e, .RBP, -i32(i_temp), .RAX)
	emit_jmp(p, loop_label)
	bind_label(p, done_label)
}

@(private)
emit_map_entry_ptr :: proc(p: ^Proc_Builder, map_type: types.ID, map_temp: int, idx_temp: int, entry_temp: int) {
	e := &p.m.e
	tt := &p.m.program.types
	entry_type := types.info_of(tt, map_type).map_entry
	entry_size := types.size_of(tt, entry_type)
	mov_r64_m64(e, .RAX, .RBP, -i32(map_temp))
	mov_r64_m64(e, .RAX, .RAX, 0)
	mov_r64_m64(e, .RCX, .RBP, -i32(idx_temp))
	mov_r64_imm64(e, .RDX, u64(entry_size))
	imul_r64_r64(e, .RCX, .RDX)
	add_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .RBP, -i32(entry_temp), .RAX)
}

@(private)
is_map_expr_type :: proc(tt: ^types.Table, ty: types.ID) -> bool {
	return types.kind_of(tt, map_expr_base_type(tt, ty)) == .Map
}

@(private)
map_expr_base_type :: proc(tt: ^types.Table, ty: types.ID) -> types.ID {
	mid := ty
	if types.kind_of(tt, mid) == .Pointer {
		mid = types.elem_of(tt, mid)
	}
	return map_base_type_id(tt, mid)
}

@(private)
map_cell_params :: proc(tt: ^types.Table, tid: types.ID) -> (elem_size: int, epc: int, cell_size: int) {
	sz := types.size_of(tt, tid)
	epc = 1
	if sz > 0 && sz < 64 { epc = 64 / sz }
	cell_size = align_up_int(epc * sz, 64)
	if cell_size < 64 { cell_size = 64 }
	return sz, epc, cell_size
}

// Emit offset computation for map element index in RAX: result in RAX.
// offset = idx*elem_size + (idx/epc)*padding (packed-cell layout).
emit_map_elem_offset :: proc(p: ^Proc_Builder, elem_size: int, epc: int, cell_size: int) {
	e := &p.m.e
	if epc <= 1 {
		mov_r64_imm64(e, .RCX, u64(cell_size))
		imul_r64_r64(e, .RAX, .RCX)
		return
	}
	padding := cell_size - epc * elem_size
	if padding == 0 {
		mov_r64_imm64(e, .RCX, u64(elem_size))
		imul_r64_r64(e, .RAX, .RCX)
		return
	}
	idx_slot_eo := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(idx_slot_eo), .RAX)
	xor_r32_r32(e, .RDX, .RDX)
	mov_r64_imm64(e, .RCX, u64(epc))
	div_r64(e, .RCX)
	mov_r64_imm64(e, .RCX, u64(padding))
	imul_r64_r64(e, .RAX, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(idx_slot_eo))
	mov_r64_imm64(e, .RDX, u64(elem_size))
	imul_r64_r64(e, .RCX, .RDX)
	add_r64_r64(e, .RAX, .RCX)
}

emit_map_lookup_common :: proc(p: ^Proc_Builder, map_expr: ^checked.Expr, key_expr: ^checked.Expr, insert_missing: bool = false) -> (found_temp: int, ptr_temp: int) {
	e := &p.m.e
	tt := &p.m.program.types
	base_map := map_expr_base_type(tt, map_expr.type)
	key_type, value_type := map_key_value_types(tt, base_map)
	key_size := types.size_of(tt, key_type)
	if key_size < 1 { key_size = 1 }
	key_temp := alloc_temp(p, key_size)
	emit_expr(p, key_expr)
	emit_store_value_at_rbp(p, key_type, -i32(key_temp))
	map_ptr_temp := alloc_temp(p, 8)
	emit_expr(p, map_expr)
	mov_m64_r64(e, .RBP, -i32(map_ptr_temp), .RAX)
	lookup_idx := get_proc_by_base(p.m, "map_lookup_dynamic")
	found_temp = alloc_temp(p, 8)
	ptr_temp = alloc_temp(p, 8)
	xor_r32_r32(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(found_temp), .RAX)
	mov_m64_r64(e, .RBP, -i32(ptr_temp), .RAX)
	if lookup_idx < 0 {
		return
	}
	callee := &p.m.program.procs[lookup_idx]
	arg0_type := callee.locals[0].type if callee.param_count > 0 else types.INVALID
	arg0_size := types.size_of(tt, arg0_type)
	if arg0_size < 1 { arg0_size = 32 }
	raw_map_temp := alloc_temp(p, arg0_size)
	mov_r64_m64(e, .RAX, .RBP, -i32(map_ptr_temp))
	emit_copy_bytes_to(e, arg0_size, .RBP, -i32(raw_map_temp))
	info_temp := alloc_temp(p, 8)
	emit_map_info_ref(p, base_map)
	mov_m64_r64(e, .RBP, -i32(info_temp), .RAX)
	key_ptr_temp := alloc_temp(p, 8)
	lea_r64_m64(e, .RAX, .RBP, -i32(key_temp))
	mov_m64_r64(e, .RBP, -i32(key_ptr_temp), .RAX)
	arg_offs := [3]int{raw_map_temp, info_temp, key_ptr_temp}
	// A map cell that must exist (multi-assignment target): a missing key is
	// inserted with a zero value and looked up again. The retry flag bounds
	// it when the insert cannot make progress (allocation failure).
	lookup_l := new_label(p)
	retry_temp := 0
	if insert_missing {
		retry_temp = alloc_temp(p, 8)
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RBP, -i32(retry_temp), .RAX)
	}
	bind_label(p, lookup_l)
	res := emit_direct_call(p, lookup_idx, arg_offs[:])
	if len(callee.returns) < 2 {
		return
	}
	cursor := 0
	idx_slot := return_slot_offset(tt, callee.returns[0].type, &cursor)
	ok_slot := return_slot_offset(tt, callee.returns[1].type, &cursor)
	emit_load_value_from_rbp(p, callee.returns[1].type, -i32(res.buf_off) + i32(ok_slot))
	mov_m64_r64(e, .RBP, -i32(found_temp), .RAX)
	idx_temp := alloc_temp(p, 8)
	emit_load_value_from_rbp(p, callee.returns[0].type, -i32(res.buf_off) + i32(idx_slot))
	mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
	done_l := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(found_temp))
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, done_l)
	key_elem_lu, key_epc_lu, key_stride := map_cell_params(tt, key_type)
	val_elem_lu, val_epc_lu, value_stride := map_cell_params(tt, value_type)
	mov_r64_m64(e, .R8, .RBP, -i32(raw_map_temp))
	mov_r64_r64(e, .R9, .R8)
	mov_r64_r64(e, .RCX, .R9)
	and_r64_imm32(e, .RCX, 63)
	mov_r64_r64(e, .R10, .R9)
	mov_r64_imm64(e, .R11, ~u64(63))
	and_r64_r64(e, .R10, .R11)
	mov_r64_imm64(e, .R11, 1)
	shl_r64_cl(e, .R11)
	mov_r64_r64(e, .RAX, .R11)
	emit_map_elem_offset(p, key_elem_lu, key_epc_lu, key_stride)
	add_r64_r64(e, .R10, .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
	emit_map_elem_offset(p, val_elem_lu, val_epc_lu, value_stride)
	add_r64_r64(e, .R10, .RAX)
	mov_m64_r64(e, .RBP, -i32(ptr_temp), .R10)
	bind_label(p, done_l)
	if insert_missing {
		ins_done := new_label(p)
		mov_r64_m64(e, .RAX, .RBP, -i32(found_temp))
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .NE, ins_done)
		mov_r64_m64(e, .RAX, .RBP, -i32(retry_temp))
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .NE, ins_done)
		mov_r64_imm64(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(retry_temp), .RAX)
		val_size_ins := types.size_of(tt, value_type)
		if val_size_ins < 1 { val_size_ins = 1 }
		zero_ins := alloc_temp(p, val_size_ins)
		emit_zero_bytes_at_rbp(p, -i32(zero_ins), val_size_ins)
		valptr_ins := alloc_temp(p, 8)
		lea_r64_m64(e, .RAX, .RBP, -i32(zero_ins))
		mov_m64_r64(e, .RBP, -i32(valptr_ins), .RAX)

		if set_idx_ins := get_proc_by_base(p.m, "__dynamic_map_set_without_hash"); set_idx_ins >= 0 {
			set_callee_ins := &p.m.program.procs[set_idx_ins]
			loc_ins := 0
			if set_callee_ins.param_count >= 5 {
				loc_size_ins := types.size_of(tt, set_callee_ins.locals[4].type)
				if loc_size_ins < 1 { loc_size_ins = 1 }
				loc_ins = alloc_temp(p, loc_size_ins)
				emit_zero_bytes_at_rbp(p, -i32(loc_ins), loc_size_ins)
			}
			// The setter takes a pointer to the map header (the lookup above
			// took the header by value).
			ins_args := [5]int{map_ptr_temp, info_temp, key_ptr_temp, valptr_ins, loc_ins}
			n_ins := 5 if set_callee_ins.param_count >= 5 else 4
			_ = emit_direct_call(p, set_idx_ins, ins_args[:n_ins])
			// The insert may have allocated or rehashed: refresh the header
			// copy the lookup reads.
			mov_r64_m64(e, .RAX, .RBP, -i32(map_ptr_temp))
			emit_copy_bytes_to(e, arg0_size, .RBP, -i32(raw_map_temp))
			emit_jmp(p, lookup_l)
		}
		bind_label(p, ins_done)
	}
	return
}

@(private)
emit_map_index_value :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	found_t, ptr_t := emit_map_lookup_common(p, expr.left, expr.right)
	_ = found_t
	value_type := expr.type
	value_size := types.size_of(tt, value_type)
	zero_temp := alloc_temp(p, max(value_size, 1))
	emit_zero_bytes_at_rbp(p, -i32(zero_temp), value_size)
	zero_l := new_label(p)
	done_l := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(ptr_t))
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, zero_l)
	emit_jmp(p, done_l)
	bind_label(p, zero_l)
	lea_r64_m64(e, .RAX, .RBP, -i32(zero_temp))
	bind_label(p, done_l)
}

@(private)
emit_map_index_found :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	found_t, _ := emit_map_lookup_common(p, expr.left, expr.right)
	mov_r64_m64(e, .RAX, .RBP, -i32(found_t))
}

@(private)
emit_map_index_addr :: proc(p: ^Proc_Builder, expr: ^checked.Expr, insert_missing: bool = false) {
	e := &p.m.e
	found_t, ptr_t := emit_map_lookup_common(p, expr.left, expr.right, insert_missing)
	missing_l := new_label(p)
	done_l := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(found_t))
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, missing_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(ptr_t))
	emit_jmp(p, done_l)
	bind_label(p, missing_l)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(p, done_l)
}

@(private)
emit_map_insert :: proc(p: ^Proc_Builder, lhs: ^checked.Expr, rhs: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	base_map := map_expr_base_type(tt, lhs.left.type)
	key_type, value_type := map_key_value_types(tt, base_map)
	key_size := types.size_of(tt, key_type)
	if key_size < 1 { key_size = 1 }
	val_size := types.size_of(tt, value_type)
	if val_size < 1 { val_size = 1 }
	key_temp := alloc_temp(p, key_size)
	val_temp := alloc_temp(p, val_size)
	map_ptr_temp := alloc_temp(p, 8)
	emit_expr(p, lhs.left)
	mov_m64_r64(e, .RBP, -i32(map_ptr_temp), .RAX)
	emit_expr(p, lhs.right)
	emit_store_value_at_rbp(p, key_type, -i32(key_temp))
	emit_expr(p, rhs)
	emit_store_value_at_rbp(p, value_type, -i32(val_temp))
	set_idx := get_proc_by_base(p.m, "__dynamic_map_set_without_hash")
	if set_idx < 0 {
		return
	}
	callee := &p.m.program.procs[set_idx]
	info_temp := alloc_temp(p, 8)
	emit_map_info_ref(p, base_map)
	mov_m64_r64(e, .RBP, -i32(info_temp), .RAX)
	key_ptr_temp := alloc_temp(p, 8)
	lea_r64_m64(e, .RAX, .RBP, -i32(key_temp))
	mov_m64_r64(e, .RBP, -i32(key_ptr_temp), .RAX)
	val_ptr_temp := alloc_temp(p, 8)
	lea_r64_m64(e, .RAX, .RBP, -i32(val_temp))
	mov_m64_r64(e, .RBP, -i32(val_ptr_temp), .RAX)
	loc_temp := 0
	if callee.param_count >= 5 {
		loc_size := types.size_of(tt, callee.locals[4].type)
		if loc_size < 1 { loc_size = 1 }
		loc_temp = alloc_temp(p, loc_size)
		emit_zero_bytes_at_rbp(p, -i32(loc_temp), loc_size)
	}
	arg_offs: [5]int
	arg_offs[0] = map_ptr_temp
	arg_offs[1] = info_temp
	arg_offs[2] = key_ptr_temp
	arg_offs[3] = val_ptr_temp
	arg_offs[4] = loc_temp
	nargs := 5 if callee.param_count >= 5 else callee.param_count
	_ = emit_direct_call(p, set_idx, arg_offs[:nargs])
}

@(private)
emit_map_literal :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	base_map := map_expr_base_type(tt, expr.type)
	minfo := types.info_of(tt, base_map)
	key_type := minfo.key_elem
	value_type := minfo.elem
	map_size := types.size_of(tt, base_map)
	if map_size < 32 {
		map_size = 32
	}
	map_off := alloc_temp(p, map_size)
	emit_zero_bytes_at_rbp(p, -i32(map_off), map_size)
	alloc_info := get_allocator_backend_info(p)
	if alloc_info.available {
		proc_temp := alloc_temp(p, 8)
		data_temp := alloc_temp(p, 8)
		if emit_allocator_to_temps(p, alloc_info, nil, proc_temp, data_temp) {
			emit_allocator_temps_to_disp(p, alloc_info, -i32(map_off), 16, proc_temp, data_temp)
		}
	}
	if len(expr.args) >= 2 {
		key_size := types.size_of(tt, key_type)
		if key_size < 1 { key_size = 1 }
		val_size := types.size_of(tt, value_type)
		if val_size < 1 { val_size = 1 }
		set_idx := get_proc_by_base(p.m, "__dynamic_map_set_without_hash")
		if set_idx >= 0 {
			callee := &p.m.program.procs[set_idx]
			map_ptr_temp := alloc_temp(p, 8)
			key_temp := alloc_temp(p, key_size)
			val_temp := alloc_temp(p, val_size)
			info_temp := alloc_temp(p, 8)
			emit_map_info_ref(p, base_map)
			mov_m64_r64(e, .RBP, -i32(info_temp), .RAX)
			key_ptr_temp := alloc_temp(p, 8)
			val_ptr_temp := alloc_temp(p, 8)
			loc_temp := 0
			if callee.param_count >= 5 {
				loc_size := types.size_of(tt, callee.locals[4].type)
				if loc_size < 1 { loc_size = 1 }
				loc_temp = alloc_temp(p, loc_size)
				emit_zero_bytes_at_rbp(p, -i32(loc_temp), loc_size)
			}
			for i := 0; i + 1 < len(expr.args); i += 2 {
				emit_expr(p, expr.args[i])
				emit_store_value_at_rbp(p, key_type, -i32(key_temp))
				emit_expr(p, expr.args[i + 1])
				emit_store_value_at_rbp(p, value_type, -i32(val_temp))
				lea_r64_m64(e, .RAX, .RBP, -i32(map_off))
				mov_m64_r64(e, .RBP, -i32(map_ptr_temp), .RAX)
				lea_r64_m64(e, .RAX, .RBP, -i32(key_temp))
				mov_m64_r64(e, .RBP, -i32(key_ptr_temp), .RAX)
				lea_r64_m64(e, .RAX, .RBP, -i32(val_temp))
				mov_m64_r64(e, .RBP, -i32(val_ptr_temp), .RAX)
				arg_offs_buf: [5]int
				arg_offs_buf[0] = map_ptr_temp
				arg_offs_buf[1] = info_temp
				arg_offs_buf[2] = key_ptr_temp
				arg_offs_buf[3] = val_ptr_temp
				arg_offs_buf[4] = loc_temp
				nargs_buf := 5 if callee.param_count >= 5 else callee.param_count
				_ = emit_direct_call(p, set_idx, arg_offs_buf[:nargs_buf])
			}
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(map_off))
}

@(private)
emit_map_delete_key :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	base_map := map_expr_base_type(tt, expr.left.type)
	key_type, _ := map_key_value_types(tt, base_map)
	key_size := types.size_of(tt, key_type)
	if key_size < 1 { key_size = 1 }
	emit_expr(p, expr.args[0])
	key_temp := alloc_temp(p, key_size)
	emit_store_value_at_rbp(p, key_type, -i32(key_temp))
	map_ptr_temp := alloc_temp(p, 8)
	emit_expr(p, expr.left)
	mov_m64_r64(e, .RBP, -i32(map_ptr_temp), .RAX)
	erase_idx := get_proc_by_base(p.m, "map_erase_dynamic")
	if erase_idx < 0 {
		return
	}
	callee := &p.m.program.procs[erase_idx]
	info_temp := alloc_temp(p, 8)
	emit_map_info_ref(p, base_map)
	mov_m64_r64(e, .RBP, -i32(info_temp), .RAX)
	key_ptr_temp := alloc_temp(p, 8)
	lea_r64_m64(e, .RAX, .RBP, -i32(key_temp))
	mov_m64_r64(e, .RBP, -i32(key_ptr_temp), .RAX)
	arg_offs := [3]int{map_ptr_temp, info_temp, key_ptr_temp}
	nargs := min(callee.param_count, 3)
	_ = emit_direct_call(p, erase_idx, arg_offs[:nargs])
}

@(private)
emit_map_clear :: proc(p: ^Proc_Builder, map_expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	base_map := map_expr_base_type(tt, map_expr.type)
	emit_expr(p, map_expr)
	map_ptr_temp := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(map_ptr_temp), .RAX)
	clear_idx := get_proc_by_base(p.m, "map_clear_dynamic")
	if clear_idx < 0 {
		return
	}
	info_temp := alloc_temp(p, 8)
	emit_map_info_ref(p, base_map)
	mov_m64_r64(e, .RBP, -i32(info_temp), .RAX)
	arg_offs := [2]int{map_ptr_temp, info_temp}
	_ = emit_direct_call(p, clear_idx, arg_offs[:2])
}

@(private)
emit_swizzle_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	// Single-lane swizzles have scalar result type: load the lane directly.
	if len(expr.indices) == 1 && !is_aggregate_type(p, expr.type) && len(expr.args) > 0 {
		emit_expr(p, expr.args[0])
		// The base may be a distinct array/simd (vendor:microui
		// Vec2 :: distinct [2]i32): the lane stride is the underlying element's.
		elem1_sz := types.size_of(tt, types.elem_of(tt, strip_distinct_mat(tt, expr.args[0].type)))
		if expr.indices[0] != 0 && elem1_sz > 0 {
			add_r64_imm32(e, .RAX, u32(expr.indices[0] * elem1_sz))
		}
		emit_load_at_rax(p, expr.type)
		return
	}
	elem_size := types.size_of(tt, types.elem_of(tt, expr.type))
	out_size := types.size_of(tt, expr.type)
	is_shuffle := expr.kind == .Shuffle
	n_ops := 2 if is_shuffle else 1
	op_temps := make([]int, n_ops)
	defer delete(op_temps)
	// Operands may contain nested vector operations: they must not consume a
	// destination hint meant for this swizzle's result.
	saved_hint := p.simd_dst_hint
	p.simd_dst_hint = 0
	for op, oi in expr.args {
		emit_expr(p, op)
		op_temps[oi] = alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(op_temps[oi]), .RAX)
	}
	p.simd_dst_hint = saved_hint
	lanes_a := types.info_of(tt, expr.args[0].type).array_len
	// 128-bit dword swizzle whose lanes all come from one operand: pshufd
	// does the whole shuffle in one instruction.
	if out_size == 16 && elem_size == 4 && len(expr.indices) == 4 {
		oi0 := 0
		if is_shuffle && expr.indices[0] >= lanes_a { oi0 = 1 }
		imm := u8(0)
		ok := true
		for idx_value, lane in expr.indices {
			oi := 0
			src_lane := idx_value
			if is_shuffle && idx_value >= lanes_a {
				oi = 1
				src_lane = idx_value - lanes_a
			}
			if oi != oi0 || src_lane < 0 || src_lane >= 4 {
				ok = false
				break
			}
			imm |= u8(src_lane) << (2 * u8(lane))
		}
		if ok {
			// The pshufd path reads the whole source before storing, so it may
			// write the destination even when the source is the same local.
			// The lane loop below interleaves reads and writes and must not.
			use_hint := p.simd_dst_hint != 0 && !p.simd_dst_used && p.simd_dst_size == out_size
			out_temp := use_hint ? p.simd_dst_hint : alloc_temp(p, out_size)
			if use_hint {
				p.simd_dst_used = true
			}
			mov_r64_m64(e, .RAX, .RBP, -i32(op_temps[oi0]))
			movups_xmm_m128(e, .XMM0, .RAX, 0)
			pshufd_xmm_xmm_imm(e, .XMM0, .XMM0, imm)
			movups_m128_xmm(e, .RBP, -i32(out_temp), .XMM0)
			lea_r64_m64(e, .RAX, .RBP, -i32(out_temp))
			return
		}
	}
	out_temp := alloc_temp(p, out_size)
	for idx_value, lane in expr.indices {
		oi := 0
		src_lane := idx_value
		if is_shuffle && idx_value >= lanes_a {
			oi = 1
			src_lane = idx_value - lanes_a
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(op_temps[oi]))
		if src_lane * elem_size != 0 {
			add_r64_imm32(e, .RAX, u32(src_lane * elem_size))
		}
		lea_r64_m64(e, .RCX, .RBP, -i32(out_temp))
		if lane * elem_size != 0 {
			add_r64_imm32(e, .RCX, u32(lane * elem_size))
		}
		emit_copy_bytes(e, elem_size)
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(out_temp))
}

@(private)
emit_mem_op_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	dst_temp := alloc_temp(p, 8)
	src_temp := alloc_temp(p, 8)
	emit_expr(p, expr.left)
	mov_m64_r64(e, .RBP, -i32(dst_temp), .RAX)
	if expr.kind != .Mem_Zero {
		emit_expr(p, expr.right)
		mov_m64_r64(e, .RBP, -i32(src_temp), .RAX)
	}
	emit_expr(p, expr.args[0])
	mov_r64_r64(e, .R10, .RAX)
	if expr.kind == .Mem_Copy || expr.kind == .Mem_Move || expr.kind == .Mem_Zero {
		mov_r64_m64(e, .RCX, .RBP, -i32(dst_temp))
		mov_r64_r64(e, .RDX, .R10)
		if expr.kind == .Mem_Zero {
			xor_r32_r32(e, .RAX, .RAX)
			word_label := new_label(p)
			tail_label := new_label(p)
			done_label := new_label(p)
			bind_label(p, word_label)
			cmp_r64_imm32(e, .RDX, 8)
			emit_jcc(p, .B, tail_label)
			mov_m64_r64(e, .RCX, 0, .RAX)
			add_r64_imm32(e, .RCX, 8)
			sub_r64_imm32(e, .RDX, 8)
			emit_jmp(p, word_label)
			bind_label(p, tail_label)
			test_r64_r64(e, .RDX, .RDX)
			emit_jcc(p, .E, done_label)
			mov_m8_r64(e, .RCX, 0, .RAX)
			add_r64_imm32(e, .RCX, 1)
			sub_r64_imm32(e, .RDX, 1)
			emit_jmp(p, tail_label)
			bind_label(p, done_label)
		} else if expr.kind == .Mem_Move {
			// The byte-copy primitive is overlap-safe in both directions.
			mov_r64_m64(e, .RAX, .RBP, -i32(src_temp))
			emit_runtime_byte_copy(p)
		} else {
			mov_r64_m64(e, .RAX, .RBP, -i32(src_temp))
			emit_runtime_byte_copy(p)
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(dst_temp))
		return
	}
	// Mem_Compare: byte-wise difference of the first mismatching pair.
	mov_r64_m64(e, .R8, .RBP, -i32(dst_temp))
	mov_r64_m64(e, .R9, .RBP, -i32(src_temp))
	mov_r64_r64(e, .R10, .R10)
	loop_label := new_label(p)
	done_label := new_label(p)
	not_equal_label := new_label(p)
	equal_label := new_label(p)
	bind_label(p, loop_label)
	test_r64_r64(e, .R10, .R10)
	emit_jcc(p, .E, equal_label)
	movzx_r32_m8(e, .RAX, .R8, 0)
	movzx_r32_m8(e, .RCX, .R9, 0)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .NE, not_equal_label)
	add_r64_imm32(e, .R8, 1)
	add_r64_imm32(e, .R9, 1)
	sub_r64_imm32(e, .R10, 1)
	emit_jmp(p, loop_label)
	bind_label(p, not_equal_label)
	sub_r64_r64(e, .RAX, .RCX)
	emit_jmp(p, done_label)
	bind_label(p, equal_label)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(p, done_label)
}

@(private)
emit_caller_location_string_field :: proc(p: ^Proc_Builder, bytes: []u8, dst_disp: i32) {
	e := &p.m.e
	str_off := rodata_string(p.m, bytes)
	disp_off := lea_rax_rip(e)
	append(&p.m.relocations, elf.Relocation{
		offset = u64(disp_off),
		kind = .PC32,
		target = .Rodata,
		addend = i64(str_off) - 4,
	})
	mov_m64_r64(e, .RBP, dst_disp, .RAX)
	mov_r64_imm64(e, .RAX, u64(len(bytes)))
	mov_m64_r64(e, .RBP, dst_disp + 8, .RAX)
}

@(private)
emit_caller_location_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	scl_size := types.size_of(&p.m.program.types, types.CALLER_LOCATION)
	temp_off := alloc_temp(p, scl_size)
	emit_zero_bytes_at_rbp(p, -i32(temp_off), scl_size)
	emit_caller_location_string_field(p, expr.string_bytes, -i32(temp_off))
	line := int(expr.int_value)
	col := int(expr.or_index)
	if expr.is_branch_location {
		// The branch statement's location: the defer emission helpers set the
		// position around the deferred statements; without one (scope exit)
		// the directive's own position is the best available answer.
		pos := expr.pos
		if p.branch_pos_valid {
			pos = p.branch_pos
		}
		line, col = checked.line_col_from_starts(p.procedure.branch_line_starts, pos)
	}
	mov_r64_imm64(e, .RAX, u64(line))
	mov_m32_r64(e, .RBP, -i32(temp_off) + 16, .RAX)
	mov_r64_imm64(e, .RAX, u64(col))
	mov_m32_r64(e, .RBP, -i32(temp_off) + 20, .RAX)
	proc_bytes := make([]u8, len(expr.loc_proc))
	copy(proc_bytes, expr.loc_proc)
	defer delete(proc_bytes)
	emit_caller_location_string_field(p, proc_bytes, -i32(temp_off) + 24)
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

@(private)
emit_min_max_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	kind := types.kind_of(tt, expr.type)
	is_float := kind == .F32 || kind == .F64
	is128_mm := kind == .I128 || kind == .U128
	best_temp := alloc_temp(p, 16 if is128_mm || kind == .String else 8)
	if kind == .String {
		// Lexicographic compare of the {data, len} headers (string16 by u16 units).
		emit_expr(p, expr.args[0])
		emit_store_value_at_rbp(p, expr.type, -i32(best_temp))
		next_temp_s := alloc_temp(p, 16)
		is_u16_mm := types.info_of(tt, expr.type).string_encoding == 1
		for arg in expr.args[1:] {
			emit_expr(p, arg)
			emit_store_value_at_rbp(p, expr.type, -i32(next_temp_s))
			mov_r64_m64(e, .R9, .RBP, -i32(next_temp_s))
			mov_r64_m64(e, .RCX, .RBP, -i32(next_temp_s) + 8)
			mov_r64_m64(e, .R8, .RBP, -i32(best_temp))
			mov_r64_m64(e, .RDX, .RBP, -i32(best_temp) + 8)
			emit_string_cmp_to_rax(p, is_u16_mm)
			cmp_r64_imm32(e, .RAX, 0)
			skip_mm := new_label(p)
			if expr.or_index == 1 {
				emit_jcc(p, .LE, skip_mm)
			} else {
				emit_jcc(p, .GE, skip_mm)
			}
			mov_r64_m64(e, .RAX, .RBP, -i32(next_temp_s))
			mov_m64_r64(e, .RBP, -i32(best_temp), .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(next_temp_s) + 8)
			mov_m64_r64(e, .RBP, -i32(best_temp) + 8, .RAX)
			bind_label(p, skip_mm)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(best_temp))
		return
	}
	if kind == .F16 {
		emit_expr(p, expr.args[0])
		emit_f16_to_f32_bits_rax(p)
		mov_m64_r64(e, .RBP, -i32(best_temp), .RAX)
		for arg in expr.args[1:] {
			emit_expr(p, arg)
			emit_f16_to_f32_bits_rax(p)
			mov_r64_r64(e, .R9, .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(best_temp))
			movd_xmm_r32(e, .XMM0, .RAX)
			movd_xmm_r32(e, .XMM1, .R9)
			ucomiss_xmm_xmm(e, .XMM1, .XMM0)
			take_label := new_label(p)
			done_label := new_label(p)
			emit_jcc(p, .P, done_label)
			if expr.or_index == 1 {
				emit_jcc(p, .A, take_label)
			} else {
				emit_jcc(p, .B, take_label)
			}
			emit_jmp(p, done_label)
			bind_label(p, take_label)
			mov_m64_r64(e, .RBP, -i32(best_temp), .R9)
			bind_label(p, done_label)
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(best_temp))
		emit_f32_to_f16_bits_rax(p)
		return
	}
	emit_expr(p, expr.args[0])
	emit_store_value_at_rbp(p, expr.type, -i32(best_temp))
	next_temp := alloc_temp(p, 16 if is128_mm else 8)
	for arg in expr.args[1:] {
		if is_float {
			emit_expr(p, arg)
			emit_store_value_at_rbp(p, expr.type, -i32(next_temp))
			if kind == .F64 {
				movsd_xmm_m64(e, .XMM1, .RBP, -i32(next_temp))
				movsd_xmm_m64(e, .XMM0, .RBP, -i32(best_temp))
				ucomisd_xmm_xmm(e, .XMM1, .XMM0)
			} else {
				movss_xmm_m32(e, .XMM1, .RBP, -i32(next_temp))
				movss_xmm_m32(e, .XMM0, .RBP, -i32(best_temp))
				ucomiss_xmm_xmm(e, .XMM1, .XMM0)
			}
			take_label := new_label(p)
			done_label := new_label(p)
			emit_jcc(p, .P, done_label)
			if expr.or_index == 1 {
				emit_jcc(p, .A, take_label)
			} else {
				emit_jcc(p, .B, take_label)
			}
			emit_jmp(p, done_label)
			bind_label(p, take_label)
			if kind == .F64 {
				movsd_m64_xmm(e, .RBP, -i32(best_temp), .XMM1)
			} else {
				movss_m32_xmm(e, .RBP, -i32(best_temp), .XMM1)
			}
			bind_label(p, done_label)
		} else if is128_mm {
			emit_expr(p, arg)
			emit_store_value_at_rbp(p, expr.type, -i32(next_temp))
			take_label := new_label(p)
			done_label := new_label(p)
			signed128 := kind == .I128
			is_max128 := expr.or_index == 1
			// Compare high words first (next in RCX vs best in RDX).
			emit_load_value_from_rbp(p, expr.type, -i32(next_temp))
			mov_r64_r64(e, .RCX, .RDX)
			emit_load_value_from_rbp(p, expr.type, -i32(best_temp))
			cmp_r64_r64(e, .RCX, .RDX)
			if is_max128 {
				emit_jcc(p, .G if signed128 else .A, take_label)
				emit_jcc(p, .L if signed128 else .B, done_label)
			} else {
				emit_jcc(p, .L if signed128 else .B, take_label)
				emit_jcc(p, .G if signed128 else .A, done_label)
			}
			// High words equal: compare low words (unsigned in both cases).
			emit_load_value_from_rbp(p, expr.type, -i32(next_temp))
			mov_r64_r64(e, .RCX, .RAX)
			emit_load_value_from_rbp(p, expr.type, -i32(best_temp))
			cmp_r64_r64(e, .RCX, .RAX)
			if is_max128 {
				emit_jcc(p, .A, take_label)
			} else {
				emit_jcc(p, .B, take_label)
			}
			emit_jmp(p, done_label)
			bind_label(p, take_label)
			emit_load_value_from_rbp(p, expr.type, -i32(next_temp))
			emit_store_value_at_rbp(p, expr.type, -i32(best_temp))
			bind_label(p, done_label)
		} else {
			emit_expr(p, arg)
			mov_r64_r64(e, .RCX, .RAX)
			emit_load_value_from_rbp(p, expr.type, -i32(best_temp))
			cmp_r64_r64(e, .RCX, .RAX)
			take_label := new_label(p)
			done_label := new_label(p)
			signed_cmp := is_signed_int_kind(kind)
			if expr.or_index == 1 {
				emit_jcc(p, .G if signed_cmp else .A, take_label)
			} else {
				emit_jcc(p, .L if signed_cmp else .B, take_label)
			}
			emit_jmp(p, done_label)
			bind_label(p, take_label)
			mov_r64_r64(e, .RAX, .RCX)
			bind_label(p, done_label)
			emit_store_value_at_rbp(p, expr.type, -i32(best_temp))
		}
	}
	emit_load_value_from_rbp(p, expr.type, -i32(best_temp))
}

@(private)
emit_variadic_pack :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	elem := types.elem_of(tt, expr.type)
	elem_size := types.size_of(tt, elem)
	buf_size := len(expr.args) * elem_size
	if buf_size < 1 { buf_size = 1 }
	buf_temp := alloc_temp(p, buf_size)
	for extra, i in expr.args {
		emit_expr(p, extra)
		emit_store_value_at_rbp(p, elem, -i32(buf_temp) + i32(i * elem_size))
	}
	hdr_temp := alloc_temp(p, 16)
	lea_r64_m64(e, .RCX, .RBP, -i32(hdr_temp))
	lea_r64_m64(e, .RAX, .RBP, -i32(buf_temp))
	mov_m64_r64(e, .RCX, 0, .RAX)
	mov_r64_imm64(e, .RAX, u64(len(expr.args)))
	mov_m64_r64(e, .RCX, 8, .RAX)
	lea_r64_m64(e, .RAX, .RBP, -i32(hdr_temp))
}

@(private)
emit_spread_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	hdr_temp := alloc_temp(p, 16)
	emit_expr(p, expr.left)
	lea_r64_m64(e, .RCX, .RBP, -i32(hdr_temp))
	if types.kind_of(tt, expr.left.type) == .Array {
		mov_m64_r64(e, .RCX, 0, .RAX)
		mov_r64_imm64(e, .RAX, u64(types.info_of(tt, expr.left.type).array_len))
		mov_m64_r64(e, .RCX, 8, .RAX)
	} else {
		mov_r64_m64(e, .R8, .RAX, 0)
		mov_m64_r64(e, .RCX, 0, .R8)
		mov_r64_m64(e, .R8, .RAX, 8)
		mov_m64_r64(e, .RCX, 8, .R8)
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(hdr_temp))
}

@(private)
emit_string_concat :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	temp_off := alloc_temp(p, 32)
	base_disp := -i32(temp_off)

	// Save left {data, len} in temp[0..16).
	emit_expr(p, expr.left)
	mov_r64_m64(e, .RCX, .RAX, 0)
	mov_r64_m64(e, .RDX, .RAX, 8)
	mov_m64_r64(e, .RBP, base_disp + 0, .RCX)
	mov_m64_r64(e, .RBP, base_disp + 8, .RDX)

	// Save right {data, len} in temp[16..32).
	emit_expr(p, expr.right)
	mov_r64_m64(e, .RCX, .RAX, 0)
	mov_r64_m64(e, .RDX, .RAX, 8)
	mov_m64_r64(e, .RBP, base_disp + 16, .RCX)
	mov_m64_r64(e, .RBP, base_disp + 24, .RDX)

	// total = left_len + right_len; size = 16 + total + 1 for a trailing NUL
	// so cstring(concat_result) is also NUL-terminated.
	mov_r64_m64(e, .RCX, .RBP, base_disp + 8)
	mov_r64_m64(e, .RDX, .RBP, base_disp + 24)
	add_r64_r64(e, .RCX, .RDX)
	mov_r64_r64(e, .RSI, .RCX)
	add_r64_imm32(e, .RSI, 17)

	// SYS_mmap(NULL, 16 + total + 1, PROT_READ|PROT_WRITE,
	//          MAP_PRIVATE|MAP_ANONYMOUS, -1, 0).
	mov_r32_imm32(e, .RAX, 9)
	mov_r64_imm64(e, .RDI, 0)
	mov_r64_imm64(e, .RDX, 3)
	mov_r64_imm64(e, .R10, 0x22)
	mov_r64_imm64(e, .R8, 0xffffffffffffffff)
	mov_r64_imm64(e, .R9, 0)
	syscall(e)

	// rax = mapping base. Store header {base + 16, total} at [base].
	mov_r64_m64(e, .RCX, .RBP, base_disp + 8)
	mov_r64_m64(e, .RDX, .RBP, base_disp + 24)
	add_r64_r64(e, .RCX, .RDX)
	lea_r64_m64(e, .R10, .RAX, 16)
	mov_m64_r64(e, .RAX, 0, .R10)
	mov_m64_r64(e, .RAX, 8, .RCX)
	// Write trailing NUL at data[total].
	mov_r64_r64(e, .R9, .R10)
	add_r64_r64(e, .R9, .RCX)
	xor_r32_r32(e, .R11, .R11)
	mov_m8_r64(e, .R9, 0, .R11)
	mov_r64_r64(e, .RDI, .RAX) // preserve header address

	// Copy left bytes to base + 16.
	mov_r64_m64(e, .R8, .RBP, base_disp + 0)
	mov_r64_m64(e, .R10, .RBP, base_disp + 8)
	lea_r64_m64(e, .R9, .RDI, 16)
	left_loop := new_label(p)
	left_done := new_label(p)
	bind_label(p, left_loop)
	test_r64_r64(e, .R10, .R10)
	emit_jcc(p, .E, left_done)
	movzx_r32_m8(e, .R11, .R8, 0)
	mov_m8_r64(e, .R9, 0, .R11)
	add_r64_imm32(e, .R8, 1)
	add_r64_imm32(e, .R9, 1)
	sub_r64_imm32(e, .R10, 1)
	emit_jmp(p, left_loop)
	bind_label(p, left_done)

	// Copy right bytes to base + 16 + left_len.
	mov_r64_m64(e, .R8, .RBP, base_disp + 16)
	mov_r64_m64(e, .R10, .RBP, base_disp + 24)
	mov_r64_m64(e, .RCX, .RBP, base_disp + 8)
	lea_r64_m64(e, .R9, .RDI, 16)
	add_r64_r64(e, .R9, .RCX)
	right_loop := new_label(p)
	right_done := new_label(p)
	bind_label(p, right_loop)
	test_r64_r64(e, .R10, .R10)
	emit_jcc(p, .E, right_done)
	movzx_r32_m8(e, .R11, .R8, 0)
	mov_m8_r64(e, .R9, 0, .R11)
	add_r64_imm32(e, .R8, 1)
	add_r64_imm32(e, .R9, 1)
	sub_r64_imm32(e, .R10, 1)
	emit_jmp(p, right_loop)
	bind_label(p, right_done)

	mov_r64_r64(e, .RAX, .RDI)
}

@(private)
string_cmp_result :: proc(op: checked.Binary_Op, order: int) -> u32 {
	#partial switch op {
	case .Eq: return 1 if order == 0 else 0
	case .Ne: return 1 if order != 0 else 0
	case .Lt: return 1 if order < 0 else 0
	case .Le: return 1 if order <= 0 else 0
	case .Gt: return 1 if order > 0 else 0
	case .Ge: return 1 if order >= 0 else 0
	}
	return 0
}

// Lexicographic comparison over string bytes. Bytes compare as unsigned values;
// if one string is an equal-length prefix of the other, the shorter is less.
// Compare a case string value (header address in rax) with a tag header
// stored in a frame temp. Jumps to target if the contents are equal.
@(private)
emit_string_match_from_temp :: proc(p: ^Proc_Builder, tag_disp: i32, target: int) {
	e := &p.m.e
	mov_r64_r64(e, .R8, .RAX) // right header
	mov_r64_m64(e, .R9, .RBP, tag_disp) // left data
	mov_r64_m64(e, .RCX, .RBP, tag_disp + 8) // left length
	mov_r64_m64(e, .RDX, .R8, 8) // right length
	mov_r64_m64(e, .R8, .R8, 0) // right data
	no_match := new_label(p)
	loop := new_label(p)
	cmp_r64_r64(e, .RCX, .RDX)
	emit_jcc(p, .NE, no_match)
	bind_label(p, loop)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .E, target)
	movzx_r32_m8(e, .RAX, .R9, 0)
	movzx_r32_m8(e, .R11, .R8, 0)
	cmp_r64_r64(e, .RAX, .R11)
	emit_jcc(p, .NE, no_match)
	add_r64_imm32(e, .R9, 1)
	add_r64_imm32(e, .R8, 1)
	sub_r64_imm32(e, .RCX, 1)
	emit_jmp(p, loop)
	bind_label(p, no_match)
}

// Compare a case cstring (pointer in rax) with a tag cstring pointer stored in
// a frame temp. Jumps to target if the NUL-terminated contents are equal.
@(private)
emit_cstring_match_from_temp :: proc(p: ^Proc_Builder, tag_disp: i32, target: int) {
	e := &p.m.e
	mov_r64_m64(e, .R9, .RBP, tag_disp) // left pointer
	mov_r64_r64(e, .R8, .RAX)           // right pointer
	no_match := new_label(p)
	loop := new_label(p)
	bind_label(p, loop)
	movzx_r32_m8(e, .RAX, .R9, 0)
	movzx_r32_m8(e, .R11, .R8, 0)
	cmp_r64_r64(e, .RAX, .R11)
	emit_jcc(p, .NE, no_match)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, target)
	add_r64_imm32(e, .R9, 1)
	add_r64_imm32(e, .R8, 1)
	emit_jmp(p, loop)
	bind_label(p, no_match)
}

// Compare two string headers lexicographically and leave -1/0/1 in RAX.
// Inputs: R9 = left data, RCX = left length, R8 = right data, RDX = right
// length. is_u16 selects two-byte code units (string16).
@(private)
emit_string_cmp_to_rax :: proc(p: ^Proc_Builder, is_u16: bool) {
	e := &p.m.e
	step: u32 = 2 if is_u16 else 1
	less := new_label(p)
	greater := new_label(p)
	end := new_label(p)
	loop := new_label(p)
	left_end := new_label(p)
	bind_label(p, loop)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .E, left_end)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .E, greater)
	if is_u16 {
		movzx_r64_m16(e, .RAX, .R9, 0)
		movzx_r64_m16(e, .R11, .R8, 0)
	} else {
		movzx_r32_m8(e, .RAX, .R9, 0)
		movzx_r32_m8(e, .R11, .R8, 0)
	}
	cmp_r64_r64(e, .RAX, .R11)
	emit_jcc(p, .B, less)
	emit_jcc(p, .A, greater)
	add_r64_imm32(e, .R9, step)
	add_r64_imm32(e, .R8, step)
	sub_r64_imm32(e, .RCX, 1)
	sub_r64_imm32(e, .RDX, 1)
	emit_jmp(p, loop)
	bind_label(p, left_end)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .NE, less)
	xor_r32_r32(e, .RAX, .RAX)
	emit_jmp(p, end)
	bind_label(p, less)
	mov_r64_imm64(e, .RAX, 0xFFFF_FFFF_FFFF_FFFF)
	emit_jmp(p, end)
	bind_label(p, greater)
	mov_r32_imm32(e, .RAX, 1)
	bind_label(p, end)
}

// Compare the NUL-terminated strings at R9 and R8 lexicographically and leave
// -1/0/1 in RAX. is_u16 selects two-byte units (cstring16).
@(private)
emit_cstring_cmp_to_rax :: proc(p: ^Proc_Builder, is_u16: bool) {
	e := &p.m.e
	step: u32 = 2 if is_u16 else 1
	less := new_label(p)
	equal := new_label(p)
	greater := new_label(p)
	end := new_label(p)
	loop := new_label(p)
	bind_label(p, loop)
	if is_u16 {
		movzx_r64_m16(e, .RAX, .R9, 0)
		movzx_r64_m16(e, .R11, .R8, 0)
	} else {
		movzx_r32_m8(e, .RAX, .R9, 0)
		movzx_r32_m8(e, .R11, .R8, 0)
	}
	cmp_r64_r64(e, .RAX, .R11)
	emit_jcc(p, .B, less)
	emit_jcc(p, .A, greater)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, equal)
	add_r64_imm32(e, .R9, step)
	add_r64_imm32(e, .R8, step)
	emit_jmp(p, loop)
	bind_label(p, less)
	mov_r64_imm64(e, .RAX, 0xFFFF_FFFF_FFFF_FFFF)
	emit_jmp(p, end)
	bind_label(p, equal)
	xor_r32_r32(e, .RAX, .RAX)
	emit_jmp(p, end)
	bind_label(p, greater)
	mov_r32_imm32(e, .RAX, 1)
	bind_label(p, end)
}

// Compare a string/slice value against nil. Nil is represented by a zero
// {data=0, len=0} header, so equality is true iff both header words are zero.
@(private)
emit_nil_header_comparison :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	non_nil := expr.right if expr.left.kind == .Nil_Literal else expr.left
	emit_expr(p, non_nil) // rax = address of {data, len} header
	if types.kind_of(tt, non_nil.type) == .Soa {
		// Official semantics for an #soa: the first column pointer decides,
		// or len (slice) / cap (dynamic) when there are no columns.
		soa_id := strip_distinct_mat(tt, non_nil.type)
		if types.soa_col_count(tt, soa_id) > 0 {
			mov_r64_m64(e, .RCX, .RAX, 0)
		} else {
			off := types.soa_len_offset(tt, soa_id)
			if types.info_of(tt, soa_id).soa_kind == 3 {
				off = types.soa_cap_offset(tt, soa_id)
			}
			mov_r64_m64(e, .RCX, .RAX, i32(off))
		}
	} else {
		mov_r64_m64(e, .RCX, .RAX, 0)
		if types.kind_of(tt, non_nil.type) != .Any && types.kind_of(tt, non_nil.type) != .Soa_Pointer {
			// A #soa pointer is nil by its base pointer alone (the index word
			// is irrelevant), like the official compiler.
			mov_r64_m64(e, .RDX, .RAX, 8)
			or_r64_r64(e, .RCX, .RDX)
		}
	}
	test_r64_r64(e, .RCX, .RCX)
	cond: Condition
	#partial switch expr.binary_op {
	case .Eq: cond = .E
	case .Ne: cond = .NE
	case: unreachable()
	}
	emit_bool_from_flags(e, cond)
}

@(private)
emit_any_equality :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	is_eq := expr.binary_op == .Eq
	emit_expr(p, expr.left)
	push_rax(p)
	emit_expr(p, expr.right)
	mov_r64_r64(e, .R8, .RAX)
	pop_reg(p, .R9)
	not_equal := new_label(p)
	mov_r64_m64(e, .RCX, .R9, 0)
	mov_r64_m64(e, .RDX, .R8, 0)
	cmp_r64_r64(e, .RCX, .RDX)
	emit_jcc(p, .NE, not_equal)
	mov_r64_m64(e, .RCX, .R9, 8)
	mov_r64_m64(e, .RDX, .R8, 8)
	cmp_r64_r64(e, .RCX, .RDX)
	emit_jcc(p, .NE, not_equal)
	mov_r32_imm32(e, .RAX, 1 if is_eq else 0)
	end_label := new_label(p)
	emit_jmp(p, end_label)
	bind_label(p, not_equal)
	mov_r32_imm32(e, .RAX, 0 if is_eq else 1)
	bind_label(p, end_label)
}

@(private)
emit_string_comparison :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	// string16 lengths count u16 code units, so the loop must load and step
	// by the element type; comparing bytes against an element count would
	// only inspect half of each string.
	is_u16 := types.info_of(tt, strip_distinct_mat(tt, expr.left.type)).string_encoding == 1
	step: i32 = 2 if is_u16 else 1

	emit_expr(p, expr.left)
	push_rax(p)
	emit_expr(p, expr.right)
	mov_r64_r64(e, .R8, .RAX) // right header
	pop_reg(p, .R9)           // left header

	mov_r64_m64(e, .RCX, .R9, 8) // left length
	mov_r64_m64(e, .RDX, .R8, 8) // right length
	mov_r64_m64(e, .R9, .R9, 0)  // left data
	mov_r64_m64(e, .R8, .R8, 0)  // right data

	// Equality only needs to know whether any byte differs, so a differing
	// length decides at once and the common prefix is compared eight bytes at
	// a time (the lexicographic loop below must keep the byte order and the
	// first-difference position for <, <=, > and >=).
	if !is_u16 && (expr.binary_op == .Eq || expr.binary_op == .Ne) {
		neq := new_label(p)
		same := new_label(p)
		words := new_label(p)
		tail := new_label(p)
		done := new_label(p)
		cmp_r64_r64(e, .RCX, .RDX)
		emit_jcc(p, .NE, neq)
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(p, .E, same)
		bind_label(p, words)
		cmp_r64_imm32(e, .RCX, 8)
		emit_jcc(p, .B, tail)
		mov_r64_m64(e, .RAX, .R9, 0)
		cmp_reg_r64_m64(e, .RAX, .R8, 0)
		emit_jcc(p, .NE, neq)
		add_r64_imm32(e, .R9, 8)
		add_r64_imm32(e, .R8, 8)
		sub_r64_imm32(e, .RCX, 8)
		emit_jmp(p, words)
		bind_label(p, tail)
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(p, .E, same)
		movzx_r32_m8(e, .RAX, .R9, 0)
		movzx_r32_m8(e, .R11, .R8, 0)
		cmp_r64_r64(e, .RAX, .R11)
		emit_jcc(p, .NE, neq)
		add_r64_imm32(e, .R9, 1)
		add_r64_imm32(e, .R8, 1)
		sub_r64_imm32(e, .RCX, 1)
		emit_jmp(p, tail)
		bind_label(p, same)
		mov_r32_imm32(e, .RAX, string_cmp_result(expr.binary_op, 0))
		emit_jmp(p, done)
		bind_label(p, neq)
		mov_r32_imm32(e, .RAX, string_cmp_result(expr.binary_op, 1))
		bind_label(p, done)
		return
	}

	less := new_label(p)
	equal := new_label(p)
	greater := new_label(p)
	end := new_label(p)
	loop_label := new_label(p)
	left_exhausted := new_label(p)

	bind_label(p, loop_label)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .E, left_exhausted)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .E, greater)
	if is_u16 {
		movzx_r64_m16(e, .RAX, .R9, 0)
		movzx_r64_m16(e, .R11, .R8, 0)
	} else {
		movzx_r32_m8(e, .RAX, .R9, 0)
		movzx_r32_m8(e, .R11, .R8, 0)
	}
	cmp_r64_r64(e, .RAX, .R11)
	emit_jcc(p, .B, less)
	emit_jcc(p, .A, greater)
	add_r64_imm32(e, .R9, u32(step))
	add_r64_imm32(e, .R8, u32(step))
	sub_r64_imm32(e, .RCX, 1)
	sub_r64_imm32(e, .RDX, 1)
	emit_jmp(p, loop_label)

	bind_label(p, left_exhausted)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .NE, less)
	emit_jmp(p, equal)

	bind_label(p, less)
	mov_r32_imm32(e, .RAX, string_cmp_result(expr.binary_op, -1))
	emit_jmp(p, end)
	bind_label(p, equal)
	mov_r32_imm32(e, .RAX, string_cmp_result(expr.binary_op, 0))
	emit_jmp(p, end)
	bind_label(p, greater)
	mov_r32_imm32(e, .RAX, string_cmp_result(expr.binary_op, 1))
	bind_label(p, end)
}

// Content comparison for cstring/cstring16 values (nil sorts first, matching
// runtime.cstring_cmp/cstring16_cmp semantics).
@(private)
emit_cstring_comparison :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	is_u16 := types.info_of(tt, expr.left.type).string_encoding == 1
	step: i32 = 2 if is_u16 else 1

	emit_expr(p, expr.left)
	mov_r64_r64(e, .R9, .RAX)
	emit_expr(p, expr.right)
	mov_r64_r64(e, .R8, .RAX)

	less := new_label(p)
	equal := new_label(p)
	greater := new_label(p)
	end := new_label(p)
	loop_label := new_label(p)

	cmp_r64_r64(e, .R9, .R8)
	emit_jcc(p, .E, equal)
	test_r64_r64(e, .R9, .R9)
	emit_jcc(p, .E, less)
	test_r64_r64(e, .R8, .R8)
	emit_jcc(p, .E, greater)

	bind_label(p, loop_label)
	if is_u16 {
		movzx_r64_m16(e, .RAX, .R9, 0)
		movzx_r64_m16(e, .R11, .R8, 0)
	} else {
		movzx_r32_m8(e, .RAX, .R9, 0)
		movzx_r32_m8(e, .R11, .R8, 0)
	}
	cmp_r64_r64(e, .RAX, .R11)
	emit_jcc(p, .B, less)
	emit_jcc(p, .A, greater)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, equal)
	add_r64_imm32(e, .R9, u32(step))
	add_r64_imm32(e, .R8, u32(step))
	emit_jmp(p, loop_label)

	bind_label(p, less)
	mov_r32_imm32(e, .RAX, string_cmp_result(expr.binary_op, -1))
	emit_jmp(p, end)
	bind_label(p, equal)
	mov_r32_imm32(e, .RAX, string_cmp_result(expr.binary_op, 0))
	emit_jmp(p, end)
	bind_label(p, greater)
	mov_r32_imm32(e, .RAX, string_cmp_result(expr.binary_op, 1))
	bind_label(p, end)
}

// Fabricate a SysV va_list from the materialized #c_vararg slice of an Odin
// "c" procedure: register save area (6 GP + 8 XMM slots) plus overflow area.
@(private)
emit_c_va_start :: proc(p: ^Proc_Builder, call: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	list_slot := alloc_temp(p, 8)
	data_slot := alloc_temp(p, 8)
	len_slot := alloc_temp(p, 8)
	block_slot := alloc_temp(p, 8)
	i_slot := alloc_temp(p, 8)
	gp_slot := alloc_temp(p, 8)
	fp_slot := alloc_temp(p, 8)
	ov_slot := alloc_temp(p, 8)
	eptr_slot := alloc_temp(p, 8)
	tid_slot := alloc_temp(p, 8)
	vptr_slot := alloc_temp(p, 8)
	dst_slot := alloc_temp(p, 8)
	src_slot := vptr_slot
	emit_expr(p, call.args[0])
	mov_m64_r64(e, .RBP, -i32(list_slot), .RAX)
	emit_expr(p, call.args[1])
	mov_r64_m64(e, .RCX, .RAX, 0)
	mov_m64_r64(e, .RBP, -i32(data_slot), .RCX)
	mov_r64_m64(e, .RCX, .RAX, 8)
	mov_m64_r64(e, .RBP, -i32(len_slot), .RCX)
	elem_t := types.elem_of(tt, strip_distinct_mat(tt, call.args[1].type))
	esz := types.size_of(tt, elem_t)
	if esz < 1 { esz = 1 }
	is_any := types.kind_of(tt, strip_distinct_mat(tt, elem_t)) == .Any
	// Block: 176-byte register save area + overflow slots (16 per arg max).
	mov_r64_m64(e, .RCX, .RBP, -i32(len_slot))
	shl_r64_imm8(e, .RCX, 4)
	add_r64_imm32(e, .RCX, 176)
	emit_mmap_alloc(p, .RCX)
	mov_m64_r64(e, .RBP, -i32(block_slot), .RAX)
	gpu0 := call.or_index & 0xffff
	fpu0 := (call.or_index >> 16) & 0xffff
	mov_r32_imm32(e, .RAX, u32(gpu0))
	mov_m64_r64(e, .RBP, -i32(gp_slot), .RAX)
	mov_r32_imm32(e, .RAX, u32(fpu0))
	mov_m64_r64(e, .RBP, -i32(fp_slot), .RAX)
	xor_r32_r32(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(ov_slot), .RAX)
	mov_m64_r64(e, .RBP, -i32(i_slot), .RAX)

	loop_l := new_label(p)
	done_l := new_label(p)
	next_l := new_label(p)
	ov_l := new_label(p)
	float16_l := new_label(p)
	float32_l := new_label(p)
	float64_l := new_label(p)
	pair_l := new_label(p)

	// Static path classification for concrete element types.
	path_kind := 0 // 0 gp1, 1 gp2, 2 f16, 3 f32, 4 f64, 5 ov, 6 any-dispatch
	ov_copy_n := 16
	if is_any {
		path_kind = 6
	} else {
		ek := types.kind_of(tt, strip_distinct_mat(tt, elem_t))
		#partial switch ek {
		case .F16: path_kind = 2
		case .F32: path_kind = 3
		case .F64: path_kind = 4
		case .String, .Slice, .Any, .Dynamic, .Map, .Soa_Pointer:
			path_kind = 1
		case .Struct, .Array, .Union, .Matrix, .Simd, .Complex64, .Complex128, .Quaternion64, .Quaternion128, .Quaternion256, .Soa:
			path_kind = 5
			ov_copy_n = esz
		case:
			path_kind = 0
		}
		src_slot = eptr_slot
	}

	emit_va_ov_copy :: proc(p2: ^Proc_Builder, block_slot2, ov_slot2, src_slot2, dst_slot2: int, copy_n2, stride2: int) {
		e2 := &p2.m.e
		mov_r64_m64(e2, .RCX, .RBP, -i32(block_slot2))
		add_r64_imm32(e2, .RCX, 176)
		mov_r64_m64(e2, .RDX, .RBP, -i32(ov_slot2))
		add_r64_r64(e2, .RCX, .RDX)
		mov_m64_r64(e2, .RBP, -i32(dst_slot2), .RCX)
		mov_r64_m64(e2, .RAX, .RBP, -i32(src_slot2))
		mov_r64_m64(e2, .RCX, .RBP, -i32(dst_slot2))
		emit_copy_bytes(e2, copy_n2)
		mov_r64_m64(e2, .RAX, .RBP, -i32(ov_slot2))
		add_r64_imm32(e2, .RAX, u32(stride2))
		mov_m64_r64(e2, .RBP, -i32(ov_slot2), .RAX)
	}
	emit_va_gp1 :: proc(p2: ^Proc_Builder, block_slot2, gp_slot2, ov_slot2, src_slot2, dst_slot2, next_l2: int) {
		e2 := &p2.m.e
		ov1_l := new_label(p2)
		mov_r64_m64(e2, .RAX, .RBP, -i32(gp_slot2))
		cmp_r64_imm32(e2, .RAX, 6)
		emit_jcc(p2, .AE, ov1_l)
		mov_r64_m64(e2, .RCX, .RBP, -i32(block_slot2))
		mov_r64_m64(e2, .RDX, .RBP, -i32(gp_slot2))
		shl_r64_imm8(e2, .RDX, 3)
		add_r64_r64(e2, .RCX, .RDX)
		mov_m64_r64(e2, .RBP, -i32(dst_slot2), .RCX)
		mov_r64_m64(e2, .RAX, .RBP, -i32(src_slot2))
		mov_r64_m64(e2, .RCX, .RBP, -i32(dst_slot2))
		emit_copy_bytes(e2, 8)
		mov_r64_m64(e2, .RAX, .RBP, -i32(gp_slot2))
		add_r64_imm32(e2, .RAX, 1)
		mov_m64_r64(e2, .RBP, -i32(gp_slot2), .RAX)
		emit_jmp(p2, next_l2)
		bind_label(p2, ov1_l)
		emit_va_ov_copy(p2, block_slot2, ov_slot2, src_slot2, dst_slot2, 8, 8)
		emit_jmp(p2, next_l2)
	}
	emit_va_gp2 :: proc(p2: ^Proc_Builder, block_slot2, gp_slot2, ov_slot2, src_slot2, dst_slot2, next_l2: int) {
		e2 := &p2.m.e
		ov2_l := new_label(p2)
		mov_r64_m64(e2, .RAX, .RBP, -i32(gp_slot2))
		add_r64_imm32(e2, .RAX, 2)
		cmp_r64_imm32(e2, .RAX, 6)
		emit_jcc(p2, .A, ov2_l)
		mov_r64_m64(e2, .RCX, .RBP, -i32(block_slot2))
		mov_r64_m64(e2, .RDX, .RBP, -i32(gp_slot2))
		shl_r64_imm8(e2, .RDX, 3)
		add_r64_r64(e2, .RCX, .RDX)
		mov_m64_r64(e2, .RBP, -i32(dst_slot2), .RCX)
		mov_r64_m64(e2, .RAX, .RBP, -i32(src_slot2))
		mov_r64_m64(e2, .RCX, .RBP, -i32(dst_slot2))
		emit_copy_bytes(e2, 16)
		mov_r64_m64(e2, .RAX, .RBP, -i32(gp_slot2))
		add_r64_imm32(e2, .RAX, 2)
		mov_m64_r64(e2, .RBP, -i32(gp_slot2), .RAX)
		emit_jmp(p2, next_l2)
		bind_label(p2, ov2_l)
		emit_va_ov_copy(p2, block_slot2, ov_slot2, src_slot2, dst_slot2, 16, 16)
		emit_jmp(p2, next_l2)
	}
	emit_va_float :: proc(p2: ^Proc_Builder, block_slot2, fp_slot2, ov_slot2, src_slot2, dst_slot2, next_l2: int, fkind: int) {
		e2 := &p2.m.e
		ovf_l := new_label(p2)
		// The double a va_arg consumer reads (the C default promotion), loaded
		// once for both destinations: the register save area and the overflow
		// area keep the same promoted value.
		mov_r64_m64(e2, .RAX, .RBP, -i32(src_slot2))
		if fkind == 4 {
			movsd_xmm_m64(e2, .XMM0, .RAX, 0)
		} else if fkind == 3 {
			movss_xmm_m32(e2, .XMM0, .RAX, 0)
			cvtss2sd_xmm_xmm(e2, .XMM0, .XMM0)
		} else {
			movzx_r64_m16(e2, .RAX, .RAX, 0)
			emit_f16_to_f32_bits_rax(p2)
			movd_xmm_r32(e2, .XMM0, .RAX)
			cvtss2sd_xmm_xmm(e2, .XMM0, .XMM0)
		}
		mov_r64_m64(e2, .RAX, .RBP, -i32(fp_slot2))
		cmp_r64_imm32(e2, .RAX, 8)
		emit_jcc(p2, .AE, ovf_l)
		mov_r64_m64(e2, .RCX, .RBP, -i32(block_slot2))
		mov_r64_m64(e2, .RDX, .RBP, -i32(fp_slot2))
		shl_r64_imm8(e2, .RDX, 4)
		add_r64_r64(e2, .RCX, .RDX)
		add_r64_imm32(e2, .RCX, 48)
		movsd_m64_xmm(e2, .RCX, 0, .XMM0)
		mov_r64_m64(e2, .RAX, .RBP, -i32(fp_slot2))
		add_r64_imm32(e2, .RAX, 1)
		mov_m64_r64(e2, .RBP, -i32(fp_slot2), .RAX)
		emit_jmp(p2, next_l2)
		bind_label(p2, ovf_l)
		mov_r64_m64(e2, .RCX, .RBP, -i32(block_slot2))
		add_r64_imm32(e2, .RCX, 176)
		mov_r64_m64(e2, .RDX, .RBP, -i32(ov_slot2))
		add_r64_r64(e2, .RCX, .RDX)
		movsd_m64_xmm(e2, .RCX, 0, .XMM0)
		mov_r64_m64(e2, .RAX, .RBP, -i32(ov_slot2))
		add_r64_imm32(e2, .RAX, 8)
		mov_m64_r64(e2, .RBP, -i32(ov_slot2), .RAX)
		emit_jmp(p2, next_l2)
	}

	bind_label(p, loop_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(i_slot))
	mov_r64_m64(e, .RCX, .RBP, -i32(len_slot))
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .AE, done_l)
	// eptr = data + i*esz
	mov_r64_m64(e, .RAX, .RBP, -i32(data_slot))
	mov_r64_m64(e, .RCX, .RBP, -i32(i_slot))
	mov_r64_imm64(e, .RDX, u64(esz))
	imul_r64_r64(e, .RCX, .RDX)
	add_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .RBP, -i32(eptr_slot), .RAX)
	if is_any {
		// Internal `any` layout is {data@0, id@8}.
		mov_r64_m64(e, .RAX, .RBP, -i32(eptr_slot))
		mov_r64_m64(e, .RAX, .RAX, 8)
		mov_m64_r64(e, .RBP, -i32(tid_slot), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(eptr_slot))
		mov_r64_m64(e, .RAX, .RAX, 0)
		mov_m64_r64(e, .RBP, -i32(vptr_slot), .RAX)
		for id_chk in 0 ..< len(tt.infos) {
			kk := types.kind_of(tt, types.ID(id_chk))
			lbl_chk: int
			#partial switch kk {
			case .F16: lbl_chk = float16_l
			case .F32: lbl_chk = float32_l
			case .F64: lbl_chk = float64_l
			case .String, .Slice: lbl_chk = pair_l
			case .Struct, .Array, .Union, .Matrix, .Simd, .Complex64, .Complex128, .Quaternion64, .Quaternion128, .Quaternion256:
				if types.size_of(tt, types.ID(id_chk)) > 8 { lbl_chk = ov_l }
			case:
				continue
			}
			if lbl_chk == 0 { continue }
			mov_r64_m64(e, .RAX, .RBP, -i32(tid_slot))
			cmp_r64_imm32(e, .RAX, u32(id_chk))
			emit_jcc(p, .E, lbl_chk)
		}
		// Default: one GP slot.
		emit_va_gp1(p, block_slot, gp_slot, ov_slot, src_slot, dst_slot, next_l)
		bind_label(p, float16_l)
		emit_va_float(p, block_slot, fp_slot, ov_slot, src_slot, dst_slot, next_l, 2)
		bind_label(p, float32_l)
		emit_va_float(p, block_slot, fp_slot, ov_slot, src_slot, dst_slot, next_l, 3)
		bind_label(p, float64_l)
		emit_va_float(p, block_slot, fp_slot, ov_slot, src_slot, dst_slot, next_l, 4)
		bind_label(p, pair_l)
		emit_va_gp2(p, block_slot, gp_slot, ov_slot, src_slot, dst_slot, next_l)
	} else {
		switch path_kind {
		case 0:
			emit_va_gp1(p, block_slot, gp_slot, ov_slot, src_slot, dst_slot, next_l)
		case 1:
			emit_va_gp2(p, block_slot, gp_slot, ov_slot, src_slot, dst_slot, next_l)
		case 2:
			emit_va_float(p, block_slot, fp_slot, ov_slot, src_slot, dst_slot, next_l, 2)
		case 3:
			emit_va_float(p, block_slot, fp_slot, ov_slot, src_slot, dst_slot, next_l, 3)
		case 4:
			emit_va_float(p, block_slot, fp_slot, ov_slot, src_slot, dst_slot, next_l, 4)
		case:
			emit_jmp(p, ov_l)
		}
	}
	bind_label(p, ov_l)
	mov_r64_m64(e, .RCX, .RBP, -i32(block_slot))
	add_r64_imm32(e, .RCX, 176)
	mov_r64_m64(e, .RDX, .RBP, -i32(ov_slot))
	add_r64_r64(e, .RCX, .RDX)
	mov_m64_r64(e, .RBP, -i32(dst_slot), .RCX)
	mov_r64_m64(e, .RAX, .RBP, -i32(src_slot))
	mov_r64_m64(e, .RCX, .RBP, -i32(dst_slot))
	emit_copy_bytes(e, ov_copy_n)
	mov_r64_m64(e, .RAX, .RBP, -i32(ov_slot))
	add_r64_imm32(e, .RAX, u32((ov_copy_n + 7) / 8 * 8))
	mov_m64_r64(e, .RBP, -i32(ov_slot), .RAX)
	bind_label(p, next_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(i_slot))
	add_r64_imm32(e, .RAX, 1)
	mov_m64_r64(e, .RBP, -i32(i_slot), .RAX)
	emit_jmp(p, loop_l)
	bind_label(p, done_l)
	// Write the va_list fields.
	mov_r64_m64(e, .RAX, .RBP, -i32(list_slot))
	mov_r64_imm64(e, .RCX, u64(gpu0 * 8))
	mov_m32_r64(e, .RAX, 0, .RCX)
	mov_r64_imm64(e, .RCX, u64(48 + fpu0 * 16))
	mov_m32_r64(e, .RAX, 4, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(block_slot))
	add_r64_imm32(e, .RCX, 176)
	mov_m64_r64(e, .RAX, 8, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(block_slot))
	mov_m64_r64(e, .RAX, 16, .RCX)
}

@(private)
emit_c_va_copy :: proc(p: ^Proc_Builder, call: ^checked.Expr) {
	e := &p.m.e
	src_slot := alloc_temp(p, 8)
	emit_expr(p, call.args[1])
	mov_m64_r64(e, .RBP, -i32(src_slot), .RAX)
	emit_expr(p, call.args[0])
	mov_r64_r64(e, .RCX, .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(src_slot))
	emit_copy_bytes(e, 24)
}

@(private)
emit_c_va_arg :: proc(p: ^Proc_Builder, call: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	tid := strip_distinct_mat(tt, call.type)
	tk := types.kind_of(tt, tid)
	tsize := types.size_of(tt, tid)
	list_slot := alloc_temp(p, 8)
	gpo_slot := alloc_temp(p, 8)
	fpo_slot := alloc_temp(p, 8)
	ovp_slot := alloc_temp(p, 8)
	regp_slot := alloc_temp(p, 8)
	addr_slot := alloc_temp(p, 8)
	emit_expr(p, call.args[0])
	mov_m64_r64(e, .RBP, -i32(list_slot), .RAX)
	movzx_r64_m32(e, .RCX, .RAX, 0)
	mov_m64_r64(e, .RBP, -i32(gpo_slot), .RCX)
	movzx_r64_m32(e, .RCX, .RAX, 4)
	mov_m64_r64(e, .RBP, -i32(fpo_slot), .RCX)
	mov_r64_m64(e, .RCX, .RAX, 8)
	mov_m64_r64(e, .RBP, -i32(ovp_slot), .RCX)
	mov_r64_m64(e, .RCX, .RAX, 16)
	mov_m64_r64(e, .RBP, -i32(regp_slot), .RCX)
	done_l := new_label(p)
	ov_l := new_label(p)
	is_float := tk == .F16 || tk == .F32 || tk == .F64
	is_pair := tk == .String || tk == .Slice || tk == .Any || tk == .Dynamic || tk == .Map || tk == .Soa_Pointer
	// An f16 result is carried in RAX as raw bits, but the offset bookkeeping
	// below reuses RAX, so the bits are parked in a temp until the end.
	f16_bits_slot := 0
	if tk == .F16 {
		f16_bits_slot = alloc_temp(p, 8)
	}
	if is_float {
		mov_r64_m64(e, .RAX, .RBP, -i32(fpo_slot))
		cmp_r64_imm32(e, .RAX, 176)
		emit_jcc(p, .AE, ov_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(regp_slot))
		mov_r64_m64(e, .RCX, .RBP, -i32(fpo_slot))
		add_r64_r64(e, .RAX, .RCX)
		if tk == .F64 {
			movsd_xmm_m64(e, .XMM0, .RAX, 0)
		} else {
			movsd_xmm_m64(e, .XMM0, .RAX, 0)
			if tk == .F32 {
				cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
			} else {
				cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
				movd_r32_xmm(e, .RAX, .XMM0)
				emit_f32_to_f16_bits_rax(p)
				mov_m64_r64(e, .RBP, -i32(f16_bits_slot), .RAX)
			}
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(fpo_slot))
		add_r64_imm32(e, .RAX, 16)
		mov_m64_r64(e, .RBP, -i32(fpo_slot), .RAX)
		emit_jmp(p, done_l)
		bind_label(p, ov_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(ovp_slot))
		if tk == .F64 {
			movsd_xmm_m64(e, .XMM0, .RAX, 0)
		} else {
			movsd_xmm_m64(e, .XMM0, .RAX, 0)
			if tk == .F32 {
				cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
			} else {
				cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
				movd_r32_xmm(e, .RAX, .XMM0)
				emit_f32_to_f16_bits_rax(p)
				mov_m64_r64(e, .RBP, -i32(f16_bits_slot), .RAX)
			}
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(ovp_slot))
		add_r64_imm32(e, .RAX, 8)
		mov_m64_r64(e, .RBP, -i32(ovp_slot), .RAX)
		emit_jmp(p, done_l)
		// Both float paths jump here; the other two shapes bind it in place.
		bind_label(p, done_l)
	} else if is_pair || tsize > 8 {
		copy_n := tsize
		if copy_n < 1 { copy_n = 1 }
		temp_off := alloc_temp(p, copy_n if copy_n > 8 else 8)
		// GP path requires room for the value's eightbytes.
		mov_r64_m64(e, .RAX, .RBP, -i32(gpo_slot))
		add_r64_imm32(e, .RAX, u32(copy_n))
		cmp_r64_imm32(e, .RAX, 48)
		emit_jcc(p, .A, ov_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(regp_slot))
		mov_r64_m64(e, .RCX, .RBP, -i32(gpo_slot))
		add_r64_r64(e, .RAX, .RCX)
		emit_copy_bytes_to(e, copy_n, .RBP, -i32(temp_off))
		mov_r64_m64(e, .RAX, .RBP, -i32(gpo_slot))
		add_r64_imm32(e, .RAX, u32((copy_n + 7) / 8 * 8))
		mov_m64_r64(e, .RBP, -i32(gpo_slot), .RAX)
		emit_jmp(p, done_l)
		bind_label(p, ov_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(ovp_slot))
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		emit_copy_bytes(e, copy_n)
		mov_r64_m64(e, .RAX, .RBP, -i32(ovp_slot))
		add_r64_imm32(e, .RAX, u32((copy_n + 7) / 8 * 8))
		mov_m64_r64(e, .RBP, -i32(ovp_slot), .RAX)
		bind_label(p, done_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(list_slot))
		mov_r64_m64(e, .RCX, .RBP, -i32(gpo_slot))
		mov_m32_r64(e, .RAX, 0, .RCX)
		mov_r64_m64(e, .RCX, .RBP, -i32(fpo_slot))
		mov_m32_r64(e, .RAX, 4, .RCX)
		mov_r64_m64(e, .RCX, .RBP, -i32(ovp_slot))
		mov_m64_r64(e, .RAX, 8, .RCX)
		mov_r64_m64(e, .RCX, .RBP, -i32(regp_slot))
		mov_m64_r64(e, .RAX, 16, .RCX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	} else {
		// Single GP eightbyte.
		mov_r64_m64(e, .RAX, .RBP, -i32(gpo_slot))
		cmp_r64_imm32(e, .RAX, 48)
		emit_jcc(p, .AE, ov_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(regp_slot))
		mov_r64_m64(e, .RCX, .RBP, -i32(gpo_slot))
		add_r64_r64(e, .RAX, .RCX)
		#partial switch tk {
		case .I8: movsx_r64_m8(e, .RAX, .RAX, 0)
		case .U8, .Bool: movzx_r64_m8(e, .RAX, .RAX, 0)
		case .I16: movsx_r64_m16(e, .RAX, .RAX, 0)
		case .U16: movzx_r64_m16(e, .RAX, .RAX, 0)
		case .I32, .Int:
			if tk == .I32 || types.size_of(tt, tid) == 4 {
				movsxd_r64_m32(e, .RAX, .RAX, 0)
			} else {
				mov_r64_m64(e, .RAX, .RAX, 0)
			}
		case .U32: movzx_r64_m32(e, .RAX, .RAX, 0)
		case:
			mov_r64_m64(e, .RAX, .RAX, 0)
		}
		mov_r64_m64(e, .RCX, .RBP, -i32(gpo_slot))
		add_r64_imm32(e, .RCX, 8)
		mov_m64_r64(e, .RBP, -i32(gpo_slot), .RCX)
		emit_jmp(p, done_l)
		bind_label(p, ov_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(ovp_slot))
		#partial switch tk {
		case .I8: movsx_r64_m8(e, .RAX, .RAX, 0)
		case .U8, .Bool: movzx_r64_m8(e, .RAX, .RAX, 0)
		case .I16: movsx_r64_m16(e, .RAX, .RAX, 0)
		case .U16: movzx_r64_m16(e, .RAX, .RAX, 0)
		case .I32, .Int:
			if tk == .I32 || types.size_of(tt, tid) == 4 {
				movsxd_r64_m32(e, .RAX, .RAX, 0)
			} else {
				mov_r64_m64(e, .RAX, .RAX, 0)
			}
		case .U32: movzx_r64_m32(e, .RAX, .RAX, 0)
		case:
			mov_r64_m64(e, .RAX, .RAX, 0)
		}
		mov_r64_m64(e, .RCX, .RBP, -i32(ovp_slot))
		add_r64_imm32(e, .RCX, 8)
		mov_m64_r64(e, .RBP, -i32(ovp_slot), .RCX)
		bind_label(p, done_l)
	}
	// Store offsets back.
	mov_r64_r64(e, .R8, .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(list_slot))
	mov_r64_m64(e, .RCX, .RBP, -i32(gpo_slot))
	mov_m32_r64(e, .RAX, 0, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(fpo_slot))
	mov_m32_r64(e, .RAX, 4, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(ovp_slot))
	mov_m64_r64(e, .RAX, 8, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(regp_slot))
	mov_m64_r64(e, .RAX, 16, .RCX)
	mov_r64_r64(e, .RAX, .R8)
	if tk == .F16 {
		mov_r64_m64(e, .RAX, .RBP, -i32(f16_bits_slot))
	}
}

@(private)
emit_f16_to_f32_bits_rax :: proc(p: ^Proc_Builder) {
	e := &p.m.e
	// Input: raw f16 bits in rax. Output: f32 bits in rax.
	and_r64_imm32(e, .RAX, 0xFFFF)
	// sign in r8
	mov_r64_r64(e, .R8, .RAX)
	and_r64_imm32(e, .R8, 0x8000)
	shl_r64_imm8(e, .R8, 16)
	// exponent in r9
	mov_r64_r64(e, .R9, .RAX)
	shr_r64_imm8(e, .R9, 10)
	and_r64_imm32(e, .R9, 0x1F)
	// mantissa in r10
	mov_r64_r64(e, .R10, .RAX)
	and_r64_imm32(e, .R10, 0x3FF)

	zero_exp := new_label(p)
	special := new_label(p)
	done := new_label(p)
	test_r64_r64(e, .R9, .R9)
	emit_jcc(p, .E, zero_exp)
	cmp_r64_imm32(e, .R9, 31)
	emit_jcc(p, .E, special)

	// Normal half: rebias exponent by 112 and widen mantissa.
	mov_r64_r64(e, .RAX, .R9)
	add_r64_imm32(e, .RAX, 112)
	shl_r64_imm8(e, .RAX, 23)
	mov_r64_r64(e, .RCX, .R10)
	shl_r64_imm8(e, .RCX, 13)
	or_r64_r64(e, .RAX, .RCX)
	or_r64_r64(e, .RAX, .R8)
	emit_jmp(p, done)

	// Zero exponent: signed zero or subnormal.
	bind_label(p, zero_exp)
	zero_mant := new_label(p)
	test_r64_r64(e, .R10, .R10)
	emit_jcc(p, .E, zero_mant)
	mov_r32_imm32(e, .R11, 113)
	norm_loop := new_label(p)
	norm_done := new_label(p)
	bind_label(p, norm_loop)
	mov_r64_r64(e, .RCX, .R10)
	and_r64_imm32(e, .RCX, 0x400)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .NE, norm_done)
	shl_r64_imm8(e, .R10, 1)
	sub_r64_imm32(e, .R11, 1)
	emit_jmp(p, norm_loop)
	bind_label(p, norm_done)
	and_r64_imm32(e, .R10, 0x3FF)
	shl_r64_imm8(e, .R10, 13)
	mov_r64_r64(e, .RAX, .R11)
	shl_r64_imm8(e, .RAX, 23)
	or_r64_r64(e, .RAX, .R10)
	or_r64_r64(e, .RAX, .R8)
	emit_jmp(p, done)
	bind_label(p, zero_mant)
	mov_r64_r64(e, .RAX, .R8)
	emit_jmp(p, done)

	// Special exponent: infinity / NaN.
	bind_label(p, special)
	mov_r64_r64(e, .RCX, .R10)
	shl_r64_imm8(e, .RCX, 13)
	mov_r64_r64(e, .RAX, .RCX)
	mov_r64_imm64(e, .RDX, 0x7F800000)
	or_r64_r64(e, .RAX, .RDX)
	or_r64_r64(e, .RAX, .R8)
	bind_label(p, done)
}

@(private)
emit_f32_to_f16_bits_rax :: proc(p: ^Proc_Builder) {
	e := &p.m.e
	// Input: f32 bits in low 32 bits of rax. Output: raw f16 bits in rax.
	mov_r32_r32(e, .RAX, .RAX)
	// sign in r8
	mov_r64_r64(e, .R8, .RAX)
	shr_r64_imm8(e, .R8, 16)
	and_r64_imm32(e, .R8, 0x8000)
	// exponent in r9
	mov_r64_r64(e, .R9, .RAX)
	shr_r64_imm8(e, .R9, 23)
	and_r64_imm32(e, .R9, 0xFF)
	// mantissa in r10
	mov_r64_r64(e, .R10, .RAX)
	and_r64_imm32(e, .R10, 0x7FFFFF)

	done := new_label(p)
	special := new_label(p)
	cmp_r64_imm32(e, .R9, 0xFF)
	emit_jcc(p, .E, special)

	subzero := new_label(p)
	test_r64_r64(e, .R9, .R9)
	emit_jcc(p, .E, subzero)

	// ne = exp - 112 in r11
	mov_r64_r64(e, .R11, .R9)
	sub_r64_imm32(e, .R11, 112)
	inf := new_label(p)
	cmp_r64_imm32(e, .R11, 31)
	emit_jcc(p, .GE, inf)
	sub_path := new_label(p)
	normal_path := new_label(p)
	test_r64_r64(e, .R11, .R11)
	emit_jcc(p, .LE, sub_path)
	emit_jmp(p, normal_path)

	// exp == 255: infinity or NaN.
	bind_label(p, special)
	mov_r64_r64(e, .RAX, .R8)
	mov_r64_imm64(e, .RCX, 0x7C00)
	or_r64_r64(e, .RAX, .RCX)
	mov_r64_r64(e, .RCX, .R10)
	shr_r64_imm8(e, .RCX, 13)
	nan_ok := new_label(p)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .NE, nan_ok)
	test_r64_r64(e, .R10, .R10)
	emit_jcc(p, .E, nan_ok)
	mov_r32_imm32(e, .RCX, 1)
	bind_label(p, nan_ok)
	or_r64_r64(e, .RAX, .RCX)
	emit_jmp(p, done)

	// Overflow to infinity.
	bind_label(p, inf)
	mov_r64_r64(e, .RAX, .R8)
	mov_r64_imm64(e, .RCX, 0x7C00)
	or_r64_r64(e, .RAX, .RCX)
	emit_jmp(p, done)

	// exp == 0: signed zero.
	bind_label(p, subzero)
	mov_r64_r64(e, .RAX, .R8)
	emit_jmp(p, done)

	// Subnormal rounding path.
	bind_label(p, sub_path)
	// shift = 14 - ne in rcx
	mov_r64_imm64(e, .RCX, 14)
	sub_r64_r64(e, .RCX, .R11)
	underflow := new_label(p)
	cmp_r64_imm32(e, .RCX, 24)
	emit_jcc(p, .G, underflow)
	// full = mant | 0x800000 in rdx
	mov_r64_r64(e, .RDX, .R10)
	mov_r64_imm64(e, .RSI, 0x800000)
	or_r64_r64(e, .RDX, .RSI)
	// out = full >> shift in rax
	mov_r64_r64(e, .RAX, .RDX)
	shr_r64_cl(e, .RAX)
	// mask = (1 << shift) - 1 in rsi
	mov_r64_imm64(e, .RSI, 1)
	shl_r64_cl(e, .RSI)
	sub_r64_imm32(e, .RSI, 1)
	// rem in rdi
	mov_r64_r64(e, .RDI, .RDX)
	and_r64_r64(e, .RDI, .RSI)
	// half = 1 << (shift - 1)
	sub_r64_imm32(e, .RCX, 1)
	mov_r64_imm64(e, .RSI, 1)
	shl_r64_cl(e, .RSI)
	// round to nearest even.
	xor_r32_r32(e, .R11, .R11)
	round_up := new_label(p)
	no_round := new_label(p)
	cmp_r64_r64(e, .RDI, .RSI)
	emit_jcc(p, .A, round_up)
	emit_jcc(p, .B, no_round)
	mov_r64_r64(e, .RDX, .RAX)
	and_r64_imm32(e, .RDX, 1)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .E, no_round)
	bind_label(p, round_up)
	mov_r64_imm64(e, .R11, 1)
	bind_label(p, no_round)
	skip_add := new_label(p)
	test_r64_r64(e, .R11, .R11)
	emit_jcc(p, .E, skip_add)
	add_r64_imm32(e, .RAX, 1)
	bind_label(p, skip_add)
	or_r64_r64(e, .RAX, .R8)
	emit_jmp(p, done)
	bind_label(p, underflow)
	mov_r64_r64(e, .RAX, .R8)
	emit_jmp(p, done)

	// Normal rounding path.
	bind_label(p, normal_path)
	// hm = (mant + 0xFFF + ((mant >> 13) & 1)) >> 13
	mov_r64_r64(e, .RDX, .R10)
	shr_r64_imm8(e, .RDX, 13)
	and_r64_imm32(e, .RDX, 1)
	add_r64_r64(e, .R10, .RDX)
	add_r64_imm32(e, .R10, 0xFFF)
	shr_r64_imm8(e, .R10, 13)
	no_carry := new_label(p)
	cmp_r64_imm32(e, .R10, 0x400)
	emit_jcc(p, .L, no_carry)
	mov_r32_imm32(e, .R10, 0)
	add_r64_imm32(e, .R11, 1)
	cmp_r64_imm32(e, .R11, 31)
	emit_jcc(p, .L, no_carry)
	mov_r64_r64(e, .RAX, .R8)
	mov_r64_imm64(e, .RCX, 0x7C00)
	or_r64_r64(e, .RAX, .RCX)
	emit_jmp(p, done)
	bind_label(p, no_carry)
	mov_r64_r64(e, .RAX, .R11)
	shl_r64_imm8(e, .RAX, 10)
	or_r64_r64(e, .RAX, .R10)
	or_r64_r64(e, .RAX, .R8)
	bind_label(p, done)
}

@(private)
emit_f16_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	emit_expr(p, expr.left)
	emit_f16_to_f32_bits_rax(p)
	push_rax(p)
	emit_expr(p, expr.right)
	emit_f16_to_f32_bits_rax(p)
	mov_r64_r64(e, .RDX, .RAX)
	pop_reg(p, .RAX)
	movd_xmm_r32(e, .XMM0, .RAX)
	movd_xmm_r32(e, .XMM1, .RDX)

	#partial switch expr.binary_op {
	case .Add, .Sub, .Mul, .Quo:
		emit_float_arith_op(e, expr.binary_op, .F32)
		movd_r32_xmm(e, .RAX, .XMM0)
		emit_f32_to_f16_bits_rax(p)
	case .Mod:
		// Float remainder via quotient truncation, mirroring the f32 path.
		movd_r32_xmm(e, .RAX, .XMM0)
		push_rax(p)
		divss_xmm_xmm(e, .XMM0, .XMM1)
		cvttss2si_r64_xmm(e, .RAX, .XMM0)
		cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
		mulss_xmm_xmm(e, .XMM0, .XMM1)
		pop_reg(p, .RCX)
		movd_xmm_r32(e, .XMM2, .RCX)
		subss_xmm_xmm(e, .XMM2, .XMM0)
		mod_done := new_label(p)
		movd_r32_xmm(e, .RAX, .XMM2)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, mod_done)
		movd_r32_xmm(e, .RDX, .XMM1)
		xor_r64_r64(e, .RAX, .RDX)
		emit_jcc(p, .GE, mod_done)
		addss_xmm_xmm(e, .XMM2, .XMM1)
		bind_label(p, mod_done)
		movd_r32_xmm(e, .RAX, .XMM2)
		emit_f32_to_f16_bits_rax(p)
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
		ucomiss_xmm_xmm(e, .XMM0, .XMM1)
		cond: Condition = .E
		#partial switch expr.binary_op {
		case .Eq: cond = .E
		case .Ne: cond = .NE
		case .Lt: cond = .B
		case .Le: cond = .BE
		case .Gt: cond = .A
		case .Ge: cond = .AE
		}
		unordered := new_label(p)
		done := new_label(p)
		emit_jcc(p, .P, unordered)
		emit_bool_from_flags(e, cond)
		emit_jmp(p, done)
		bind_label(p, unordered)
		mov_r32_imm32(e, .RAX, 1 if expr.binary_op == .Ne else 0)
		bind_label(p, done)
	}
}

@(private)
emit_float_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	kind := types.kind_of(&p.m.program.types, expr.left.type)

	emit_expr(p, expr.left)
	emit_float_bits_to_rax(e, kind)
	push_rax(p)
	emit_expr(p, expr.right)
	emit_float_bits_to_rcx(e, kind)
	pop_reg(p, .RAX)
	emit_load_float_pair_from_bits(e, kind)

	#partial switch expr.binary_op {
	case .Add, .Sub, .Mul, .Quo:
		emit_float_arith_op(e, expr.binary_op, kind)
	case .Mod:
		if kind == .F64 {
			movq_r64_xmm(e, .RAX, .XMM0)
			push_rax(p)
			divsd_xmm_xmm(e, .XMM0, .XMM1)
			cvttsd2si_r64_xmm(e, .RAX, .XMM0)
			cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
			mulsd_xmm_xmm(e, .XMM0, .XMM1)
			pop_reg(p, .RCX)
			movq_xmm_r64(e, .XMM2, .RCX)
			subsd_xmm_xmm(e, .XMM2, .XMM0)
			mod_done := new_label(p)
			movq_r64_xmm(e, .RAX, .XMM2)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, mod_done)
			movq_r64_xmm(e, .RDX, .XMM1)
			xor_r64_r64(e, .RAX, .RDX)
			emit_jcc(p, .GE, mod_done)
			addsd_xmm_xmm(e, .XMM2, .XMM1)
			bind_label(p, mod_done)
			movq_r64_xmm(e, .RAX, .XMM2)
			movq_xmm_r64(e, .XMM0, .RAX)
		} else {
			movd_r32_xmm(e, .RAX, .XMM0)
			push_rax(p)
			divss_xmm_xmm(e, .XMM0, .XMM1)
			cvttss2si_r64_xmm(e, .RAX, .XMM0)
			cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
			mulss_xmm_xmm(e, .XMM0, .XMM1)
			pop_reg(p, .RCX)
			movd_xmm_r32(e, .XMM2, .RCX)
			subss_xmm_xmm(e, .XMM2, .XMM0)
			mod_done := new_label(p)
			movd_r32_xmm(e, .RAX, .XMM2)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, mod_done)
			movd_r32_xmm(e, .RDX, .XMM1)
			xor_r64_r64(e, .RAX, .RDX)
			emit_jcc(p, .GE, mod_done)
			addss_xmm_xmm(e, .XMM2, .XMM1)
			bind_label(p, mod_done)
			movd_r32_xmm(e, .RAX, .XMM2)
			movd_xmm_r32(e, .XMM0, .RAX)
		}
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
		if kind == .F32 {
			ucomiss_xmm_xmm(e, .XMM0, .XMM1)
		} else {
			ucomisd_xmm_xmm(e, .XMM0, .XMM1)
		}
		cond: Condition
		#partial switch expr.binary_op {
		case .Eq: cond = .E
		case .Ne: cond = .NE
		case .Lt: cond = .B
		case .Le: cond = .BE
		case .Gt: cond = .A
		case .Ge: cond = .AE
		}
		unordered := new_label(p)
		done := new_label(p)
		emit_jcc(p, .P, unordered)
		emit_bool_from_flags(e, cond)
		emit_jmp(p, done)
		bind_label(p, unordered)
		mov_r32_imm32(e, .RAX, 1 if expr.binary_op == .Ne else 0)
		bind_label(p, done)
	}
}

@(private)
emit_u64_to_float :: proc(p: ^Proc_Builder, to_f32: bool) {
	e := &p.m.e
	done := new_label(p)
	end := new_label(p)
	// If the sign bit is clear, the value fits a signed 64-bit conversion.
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .GE, done)
	// Standard unsigned64 -> float conversion: round away the low bit and
	// convert the halved value, then double it.
	mov_r64_r64(e, .RCX, .RAX)
	mov_r64_imm64(e, .RDX, 1)
	and_r64_r64(e, .RCX, .RDX)
	shr_r64_imm8(e, .RAX, 1)
	or_r64_r64(e, .RAX, .RCX)
	if to_f32 {
		cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
		addss_xmm_xmm(e, .XMM0, .XMM0)
	} else {
		cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
		addsd_xmm_xmm(e, .XMM0, .XMM0)
	}
	emit_jmp(p, end)
	bind_label(p, done)
	if to_f32 {
		cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
	} else {
		cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
	}
	bind_label(p, end)
}


@(private)
emit_i128_mag_to_f64 :: proc(p: ^Proc_Builder) {
	e := &p.m.e
	lo_temp := alloc_temp(p, 8)
	hi_temp := alloc_temp(p, 8)
	exp_temp := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(lo_temp), .RAX)
	mov_m64_r64(e, .RBP, -i32(hi_temp), .RDX)
	u64_l := new_label(p)
	shift_lt_l := new_label(p)
	shift_ge_l := new_label(p)
	mant_done_l := new_label(p)
	no_round_l := new_label(p)
	do_round_l := new_label(p)
	sticky_set_l := new_label(p)
	sticky_done_l := new_label(p)
	s2_pos_l := new_label(p)
	done_l := new_label(p)
	end_l := new_label(p)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .E, u64_l)
	// hb = bsr(hi) in RCX; R11 = shift = hb+12; exp_temp = total bits = hb+65
	mov_r64_m64(e, .RCX, .RBP, -i32(hi_temp))
	bsr_r64_r64(e, .RCX, .RCX)
	mov_r64_r64(e, .R11, .RCX)
	add_r64_imm32(e, .R11, 12)
	mov_r64_r64(e, .R10, .RCX)
	add_r64_imm32(e, .R10, 65)
	mov_m64_r64(e, .RBP, -i32(exp_temp), .R10)
	cmp_r64_imm32(e, .R11, 64)
	emit_jcc(p, .B, shift_lt_l)
	// shift >= 64: s2 = shift-64 in RCX; mant = hi >> s2 (RAX)
	mov_r64_r64(e, .RCX, .R11)
	sub_r64_imm32(e, .RCX, 64)
	mov_r64_m64(e, .RAX, .RBP, -i32(hi_temp))
	shr_r64_cl(e, .RAX)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .NE, s2_pos_l)
	// s2 == 0: guard = lo>>63, sticky = (lo & 0x7fffffffffffffff) != 0
	mov_r64_m64(e, .R8, .RBP, -i32(lo_temp))
	mov_r64_imm64(e, .RCX, 63)
	shr_r64_cl(e, .R8)
	mov_r64_m64(e, .R9, .RBP, -i32(lo_temp))
	mov_r64_imm64(e, .R10, 0x7fffffffffffffff)
	and_r64_r64(e, .R9, .R10)
	test_r64_r64(e, .R9, .R9)
	emit_jcc(p, .NE, sticky_set_l)
	xor_r32_r32(e, .R9, .R9)
	emit_jmp(p, mant_done_l)
	bind_label(p, s2_pos_l)
	// RCX still holds s2 (1..11): guard = (hi >> (s2-1)) & 1
	sub_r64_imm32(e, .RCX, 1)
	mov_r64_m64(e, .R8, .RBP, -i32(hi_temp))
	shr_r64_cl(e, .R8)
	and_r64_imm32(e, .R8, 1)
	// sticky: ((hi >> (s2-1)) discarded bits) or lo != 0; RCX = s2-1 here
	mov_r64_imm64(e, .R9, 1)
	shl_r64_cl(e, .R9)
	sub_r64_imm32(e, .R9, 1)
	mov_r64_m64(e, .R10, .RBP, -i32(hi_temp))
	and_r64_r64(e, .R9, .R10)
	test_r64_r64(e, .R9, .R9)
	emit_jcc(p, .NE, sticky_set_l)
	mov_r64_m64(e, .R10, .RBP, -i32(lo_temp))
	test_r64_r64(e, .R10, .R10)
	emit_jcc(p, .NE, sticky_set_l)
	xor_r32_r32(e, .R9, .R9)
	emit_jmp(p, mant_done_l)
	bind_label(p, shift_lt_l)
	// shift < 64: mant = (hi << (64-shift)) | (lo >> shift)
	mov_r64_m64(e, .RAX, .RBP, -i32(hi_temp))
	mov_r64_imm64(e, .RCX, 64)
	sub_r64_r64(e, .RCX, .R11)
	shl_r64_cl(e, .RAX)
	mov_r64_m64(e, .R10, .RBP, -i32(lo_temp))
	mov_r64_r64(e, .RCX, .R11)
	shr_r64_cl(e, .R10)
	or_r64_r64(e, .RAX, .R10)
	// guard = (lo >> (shift-1)) & 1
	mov_r64_m64(e, .R8, .RBP, -i32(lo_temp))
	mov_r64_r64(e, .RCX, .R11)
	sub_r64_imm32(e, .RCX, 1)
	shr_r64_cl(e, .R8)
	and_r64_imm32(e, .R8, 1)
	// sticky = (lo & ((1 << (shift-1)) - 1)) != 0; RCX = shift-1 here
	mov_r64_imm64(e, .R9, 1)
	shl_r64_cl(e, .R9)
	sub_r64_imm32(e, .R9, 1)
	mov_r64_m64(e, .R10, .RBP, -i32(lo_temp))
	and_r64_r64(e, .R9, .R10)
	test_r64_r64(e, .R9, .R9)
	emit_jcc(p, .NE, sticky_set_l)
	xor_r32_r32(e, .R9, .R9)
	emit_jmp(p, mant_done_l)
	bind_label(p, sticky_set_l)
	mov_r64_imm64(e, .R9, 1)
	bind_label(p, mant_done_l)
	// rounding: if guard && (sticky || mant odd) mant++
	test_r64_r64(e, .R8, .R8)
	emit_jcc(p, .E, no_round_l)
	test_r64_r64(e, .R9, .R9)
	emit_jcc(p, .NE, do_round_l)
	test_r64_r64(e, .RAX, .RAX)
	// mant odd check needs LSB: test sets flags for whole reg; use and via RCX copy
	mov_r64_r64(e, .RCX, .RAX)
	and_r64_imm32(e, .RCX, 1)
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .E, no_round_l)
	bind_label(p, do_round_l)
	add_r64_imm32(e, .RAX, 1)
	bind_label(p, no_round_l)
	// mantissa overflow to 2^53
	mov_r64_imm64(e, .RCX, 0x20000000000000)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .NE, done_l)
	shr_r64_imm8(e, .RAX, 1)
	mov_r64_m64(e, .R10, .RBP, -i32(exp_temp))
	add_r64_imm32(e, .R10, 1)
	mov_m64_r64(e, .RBP, -i32(exp_temp), .R10)
	bind_label(p, done_l)
	// bits = ((total+1022) << 52) | (mant - 2^52)
	mov_r64_m64(e, .RCX, .RBP, -i32(exp_temp))
	add_r64_imm32(e, .RCX, 1022)
	shl_r64_imm8(e, .RCX, 52)
	mov_r64_imm64(e, .R10, 0x10000000000000)
	sub_r64_r64(e, .RAX, .R10)
	or_r64_r64(e, .RCX, .RAX)
	mov_r64_r64(e, .RAX, .RCX)
	movq_xmm_r64(e, .XMM0, .RAX)
	emit_jmp(p, end_l)
	bind_label(p, u64_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(lo_temp))
	emit_u64_to_float(p, false)
	bind_label(p, end_l)
}

// Input RAX=low, RDX=high. Result: XMM0 = f64 value.
@(private)
emit_i128_to_f64 :: proc(p: ^Proc_Builder, signed: bool) {
	e := &p.m.e
	if !signed {
		emit_i128_mag_to_f64(p)
		return
	}
	pos_l := new_label(p)
	end_l := new_label(p)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .NS, pos_l)
	not_r64(e, .RAX)
	not_r64(e, .RDX)
	xor_r32_r32(e, .R8, .R8)
	add_r64_imm32(e, .RAX, 1)
	adc_r64_r64(e, .RDX, .R8)
	emit_i128_mag_to_f64(p)
	movq_r64_xmm(e, .RAX, .XMM0)
	mov_r64_imm64(e, .RCX, 0x8000000000000000)
	xor_r64_r64(e, .RAX, .RCX)
	movq_xmm_r64(e, .XMM0, .RAX)
	emit_jmp(p, end_l)
	bind_label(p, pos_l)
	emit_i128_mag_to_f64(p)
	bind_label(p, end_l)
}

// dst = trunc(src) modulo 2^64, for a non-negative f64 src below 2^64.
@(private)
emit_f64x_to_u64 :: proc(p: ^Proc_Builder, src: Xmm, dst: Reg) {
	e := &p.m.e
	big_l := new_label(p)
	done_l := new_label(p)
	movq_r64_xmm(e, .RCX, src)
	movq_xmm_r64(e, .XMM3, .RCX)
	mov_r64_imm64(e, .RCX, 0x43E0000000000000) // 2^63
	movq_xmm_r64(e, .XMM4, .RCX)
	ucomisd_xmm_xmm(e, .XMM3, .XMM4)
	emit_jcc(p, .AE, big_l)
	cvttsd2si_r64_xmm(e, dst, .XMM3)
	emit_jmp(p, done_l)
	bind_label(p, big_l)
	subsd_xmm_xmm(e, .XMM3, .XMM4)
	cvttsd2si_r64_xmm(e, dst, .XMM3)
	mov_r64_imm64(e, .RCX, 0x8000000000000000)
	xor_r64_r64(e, dst, .RCX)
	bind_label(p, done_l)
}

// Input XMM0 = f64. Result RAX=low, RDX=high (two's complement if signed).
@(private)
emit_f64x_to_i128 :: proc(p: ^Proc_Builder, signed: bool) {
	e := &p.m.e
	small_l := new_label(p)
	conv_done_l := new_label(p)
	end_l := new_label(p)
	sat_max_l := new_label(p)
	sat_check_u_l := new_label(p)
	movq_r64_xmm(e, .R8, .XMM0)
	mov_r64_r64(e, .R9, .R8)
	shr_r64_imm8(e, .R9, 63)
	mov_r64_imm64(e, .RAX, 0x7fffffffffffffff)
	and_r64_r64(e, .R8, .RAX)
	movq_xmm_r64(e, .XMM0, .R8)
	if signed {
		conv_entry_sat_l := new_label(p)
		mov_r64_imm64(e, .RCX, 0x47E0000000000000) // 2^127
		movq_xmm_r64(e, .XMM1, .RCX)
		ucomisd_xmm_xmm(e, .XMM0, .XMM1)
		emit_jcc(p, .B, conv_entry_sat_l)
		test_r64_r64(e, .R9, .R9)
		emit_jcc(p, .E, sat_max_l)
		xor_r32_r32(e, .RAX, .RAX)
		mov_r64_imm64(e, .RDX, 0x8000000000000000)
		emit_jmp(p, end_l)
		bind_label(p, sat_max_l)
		mov_r64_imm64(e, .RAX, 0xffffffffffffffff)
		mov_r64_imm64(e, .RDX, 0x7fffffffffffffff)
		emit_jmp(p, end_l)
		bind_label(p, conv_entry_sat_l)
	} else {
		conv_entry_sat_l := new_label(p)
		sat_max_u_l := new_label(p)
		test_r64_r64(e, .R9, .R9)
		emit_jcc(p, .E, sat_check_u_l)
		xor_r32_r32(e, .RAX, .RAX)
		xor_r32_r32(e, .RDX, .RDX)
		emit_jmp(p, end_l)
		bind_label(p, sat_check_u_l)
		mov_r64_imm64(e, .RCX, 0x47F0000000000000) // 2^128
		movq_xmm_r64(e, .XMM1, .RCX)
		ucomisd_xmm_xmm(e, .XMM0, .XMM1)
		emit_jcc(p, .B, conv_entry_sat_l)
		mov_r64_imm64(e, .RAX, 0xffffffffffffffff)
		mov_r64_imm64(e, .RDX, 0xffffffffffffffff)
		emit_jmp(p, end_l)
		bind_label(p, conv_entry_sat_l)
	}
	mov_r64_imm64(e, .RCX, 0x43F0000000000000) // 2^64
	movq_xmm_r64(e, .XMM1, .RCX)
	ucomisd_xmm_xmm(e, .XMM0, .XMM1)
	emit_jcc(p, .B, small_l)
	movq_r64_xmm(e, .RAX, .XMM0)
	movq_xmm_r64(e, .XMM1, .RAX)
	mov_r64_imm64(e, .RCX, 0x3BF0000000000000) // 2^-64
	movq_xmm_r64(e, .XMM2, .RCX)
	mulsd_xmm_xmm(e, .XMM1, .XMM2)
	emit_f64x_to_u64(p, .XMM1, .RDX)
	hi_temp_l := alloc_temp(p, 8)
	af_temp_l := alloc_temp(p, 8)
	movq_r64_xmm(e, .RAX, .XMM0)
	mov_m64_r64(e, .RBP, -i32(af_temp_l), .RAX)
	mov_m64_r64(e, .RBP, -i32(hi_temp_l), .RDX)
	mov_r64_r64(e, .RAX, .RDX)
	emit_u64_to_float(p, false)
	movq_r64_xmm(e, .RAX, .XMM0)
	movq_xmm_r64(e, .XMM1, .RAX)
	mov_r64_m64(e, .RDX, .RBP, -i32(hi_temp_l))
	mov_r64_imm64(e, .RCX, 0x43F0000000000000)
	movq_xmm_r64(e, .XMM2, .RCX)
	mulsd_xmm_xmm(e, .XMM1, .XMM2)
	mov_r64_m64(e, .RAX, .RBP, -i32(af_temp_l))
	movq_xmm_r64(e, .XMM0, .RAX)
	subsd_xmm_xmm(e, .XMM0, .XMM1)
	emit_f64x_to_u64(p, .XMM0, .RAX)
	emit_jmp(p, conv_done_l)
	bind_label(p, small_l)
	emit_f64x_to_u64(p, .XMM0, .RAX)
	xor_r32_r32(e, .RDX, .RDX)
	bind_label(p, conv_done_l)
	if signed {
		test_r64_r64(e, .R9, .R9)
		emit_jcc(p, .E, end_l)
		not_r64(e, .RAX)
		not_r64(e, .RDX)
		xor_r32_r32(e, .R8, .R8)
		add_r64_imm32(e, .RAX, 1)
		adc_r64_r64(e, .RDX, .R8)
	}
	bind_label(p, end_l)
}

@(private)
emit_load_complex_part :: proc(e: ^Emitter, is128: bool, dst: Xmm, base: Reg, disp: i32) {
	if is128 {
		movsd_xmm_m64(e, dst, base, disp)
	} else {
		movss_xmm_m32(e, dst, base, disp)
	}
}

@(private)
emit_store_complex_part :: proc(e: ^Emitter, is128: bool, base: Reg, disp: i32, src: Xmm) {
	if is128 {
		movsd_m64_xmm(e, base, disp, src)
	} else {
		movss_m32_xmm(e, base, disp, src)
	}
}

@(private)
emit_complex_arith :: proc(e: ^Emitter, op: checked.Binary_Op, is128: bool, dst, src: Xmm) {
	if is128 {
		#partial switch op {
		case .Add: addsd_xmm_xmm(e, dst, src)
		case .Sub: subsd_xmm_xmm(e, dst, src)
		case .Mul: mulsd_xmm_xmm(e, dst, src)
		case .Quo: divsd_xmm_xmm(e, dst, src)
		case:
		}
	} else {
		#partial switch op {
		case .Add: addss_xmm_xmm(e, dst, src)
		case .Sub: subss_xmm_xmm(e, dst, src)
		case .Mul: mulss_xmm_xmm(e, dst, src)
		case .Quo: divss_xmm_xmm(e, dst, src)
		case:
		}
	}
}

@(private)
emit_complex_abs_scaled :: proc(p: ^Proc_Builder, is64: bool) {
	e := &p.m.e
	// Input: XMM0 = real, XMM1 = imaginary (f32 or f64); infinities are
	// handled by the caller. Output: XMM0 = hypot(real, imaginary), using the
	// same magnitude-scaling algorithm as base:runtime's abs_complex*.
	swap_l := new_label(p)
	after_swap_l := new_label(p)
	nonzero_l := new_label(p)
	done_l := new_label(p)
	if is64 {
		mov_r64_imm64(e, .R10, 0x7fffffffffffffff)
		movq_r64_xmm(e, .R8, .XMM0)
		and_r64_r64(e, .R8, .R10)
		movq_xmm_r64(e, .XMM2, .R8)
		movq_r64_xmm(e, .R8, .XMM1)
		and_r64_r64(e, .R8, .R10)
		movq_xmm_r64(e, .XMM3, .R8)
		// if p < q { p, q = q, p } (ordered compare: unordered is false)
		ucomisd_xmm_xmm(e, .XMM3, .XMM2)
		emit_jcc(p, .A, swap_l)
		emit_jmp(p, after_swap_l)
		bind_label(p, swap_l)
		movq_r64_xmm(e, .R8, .XMM2)
		movq_r64_xmm(e, .R9, .XMM3)
		movq_xmm_r64(e, .XMM2, .R9)
		movq_xmm_r64(e, .XMM3, .R8)
		bind_label(p, after_swap_l)
		movq_r64_xmm(e, .R8, .XMM2)
		test_r64_r64(e, .R8, .R8)
		emit_jcc(p, .NE, nonzero_l)
		// p == 0: return p + q
		addsd_xmm_xmm(e, .XMM2, .XMM3)
		movq_r64_xmm(e, .R8, .XMM2)
		movq_xmm_r64(e, .XMM0, .R8)
		emit_jmp(p, done_l)
		bind_label(p, nonzero_l)
		divsd_xmm_xmm(e, .XMM3, .XMM2)
		mulsd_xmm_xmm(e, .XMM3, .XMM3)
		mov_r64_imm64(e, .R8, 0x3ff0000000000000)
		movq_xmm_r64(e, .XMM4, .R8)
		addsd_xmm_xmm(e, .XMM3, .XMM4)
		sqrtsd_xmm_xmm(e, .XMM3, .XMM3)
		mulsd_xmm_xmm(e, .XMM2, .XMM3)
		movq_r64_xmm(e, .R8, .XMM2)
		movq_xmm_r64(e, .XMM0, .R8)
		bind_label(p, done_l)
	} else {
		movd_r32_xmm(e, .R8, .XMM0)
		and_r64_imm32(e, .R8, 0x7fffffff)
		movd_xmm_r32(e, .XMM2, .R8)
		movd_r32_xmm(e, .R8, .XMM1)
		and_r64_imm32(e, .R8, 0x7fffffff)
		movd_xmm_r32(e, .XMM3, .R8)
		ucomiss_xmm_xmm(e, .XMM3, .XMM2)
		emit_jcc(p, .A, swap_l)
		emit_jmp(p, after_swap_l)
		bind_label(p, swap_l)
		movd_r32_xmm(e, .R8, .XMM2)
		movd_r32_xmm(e, .R9, .XMM3)
		movd_xmm_r32(e, .XMM2, .R9)
		movd_xmm_r32(e, .XMM3, .R8)
		bind_label(p, after_swap_l)
		movd_r32_xmm(e, .R8, .XMM2)
		test_r64_r64(e, .R8, .R8)
		emit_jcc(p, .NE, nonzero_l)
		addss_xmm_xmm(e, .XMM2, .XMM3)
		movd_r32_xmm(e, .R8, .XMM2)
		movd_xmm_r32(e, .XMM0, .R8)
		emit_jmp(p, done_l)
		bind_label(p, nonzero_l)
		divss_xmm_xmm(e, .XMM3, .XMM2)
		mulss_xmm_xmm(e, .XMM3, .XMM3)
		mov_r32_imm32(e, .R8, 0x3f800000)
		movd_xmm_r32(e, .XMM4, .R8)
		addss_xmm_xmm(e, .XMM3, .XMM4)
		sqrtss_xmm_xmm(e, .XMM3, .XMM3)
		mulss_xmm_xmm(e, .XMM2, .XMM3)
		movd_r32_xmm(e, .R8, .XMM2)
		movd_xmm_r32(e, .XMM0, .R8)
		bind_label(p, done_l)
	}
}

@(private)
simd_lane_load :: proc(e: ^Emitter, elem_kind: types.Kind, dst: Reg, base: Reg, disp: i32) {
	#partial switch elem_kind {
	case .U8, .I8, .Bool:
		movzx_r64_m8(e, dst, base, disp)
	case .I16, .U16:
		movzx_r64_m16(e, dst, base, disp)
	case .I32, .U32:
		mov_r32_m32(e, dst, base, disp)
	case:
		mov_r64_m64(e, dst, base, disp)
	}
}

// simd_lane_load_bits loads one lane of `elem_size` bytes into `dst` as its raw
// bit pattern, zero-extended to 64 bits. Unlike simd_lane_load it never reads
// past the lane, whatever the lane's type kind is.
@(private)
simd_lane_load_bits :: proc(e: ^Emitter, elem_size: int, dst: Reg, base: Reg, disp: i32) {
	switch elem_size {
	case 1: movzx_r64_m8(e, dst, base, disp)
	case 2: movzx_r64_m16(e, dst, base, disp)
	case 4: mov_r32_m32(e, dst, base, disp)
	case:   mov_r64_m64(e, dst, base, disp)
	}
}

// Sign-extend a lane loaded by simd_lane_load (which zero-extends) to 64 bits,
// for signed operations such as division.
@(private)
simd_lane_sign_extend :: proc(e: ^Emitter, elem_kind: types.Kind, reg: Reg) {
	#partial switch elem_kind {
	case .I8:
		movsx_r64_r8(e, reg, reg)
	case .I16:
		movsx_r64_r16(e, reg, reg)
	case .I32:
		movsxd_r64_r32(e, reg, reg)
	}
}

@(private)
simd_lane_store :: proc(e: ^Emitter, elem_size: int, base: Reg, disp: i32, src: Reg) {	switch elem_size {
	case 1:
		mov_m8_r64(e, base, disp, src)
	case 2:
		mov_m16_r64(e, base, disp, src)
	case 4:
		mov_m32_r64(e, base, disp, src)
	case:
		mov_m64_r64(e, base, disp, src)
	}
}

// SSE2 opcode for an element-wise integer SIMD operation, or 0 when the
// operation has no packed equivalent.
@(private)
simd_packed_opcode :: proc(op: checked.Binary_Op, elem_size: int) -> u8 {
	if op == .And { return 0xDB } // pand
	if op == .Or { return 0xEB }  // por
	if op == .Xor { return 0xEF } // pxor
	if op == .Add {
		if elem_size == 1 { return 0xFC } // paddb
		if elem_size == 2 { return 0xFD } // paddw
		if elem_size == 4 { return 0xFE } // paddd
		if elem_size == 8 { return 0xD4 } // paddq
	}
	if op == .Sub {
		if elem_size == 1 { return 0xF8 } // psubb
		if elem_size == 2 { return 0xF9 } // psubw
		if elem_size == 4 { return 0xFA } // psubd
		if elem_size == 8 { return 0xFB } // psubq
	}
	return 0
}

// Packed arithmetic/bitwise op over two SIMD buffers; result written to dst_base.

@(private)
emit_simd_arith_mem :: proc(p: ^Proc_Builder, op: checked.Binary_Op, simd_type: types.ID, left_base: Reg, right_base: Reg, dst_base: Reg) {
	e := &p.m.e
	tt := &p.m.program.types
	elem := types.elem_of(tt, simd_type)
	elem_kind := types.kind_of(tt, elem)
	size := types.size_of(tt, simd_type)
	if elem_kind == .F32 || elem_kind == .F64 {
		is64 := elem_kind == .F64
		for off := 0; off < size; off += 16 {
			// A vector narrower than 16 bytes (one #simd word: 8-byte
			// vectors, or 4-byte f32) must move exactly its own width:
			// a 16-byte movups would read and write past the object.
			switch min(16, size - off) {
			case 16:
				movups_xmm_m128(e, .XMM0, left_base, i32(off))
				movups_xmm_m128(e, .XMM1, right_base, i32(off))
			case 8:
				movsd_xmm_m64(e, .XMM0, left_base, i32(off))
				movsd_xmm_m64(e, .XMM1, right_base, i32(off))
			case 4:
				movss_xmm_m32(e, .XMM0, left_base, i32(off))
				movss_xmm_m32(e, .XMM1, right_base, i32(off))
			case:
				panic("simd: partial float vector chunk")
			}
			if is64 {
				#partial switch op {
				case .Add: addpd_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subpd_xmm_xmm(e, .XMM0, .XMM1)
				case .Mul: mulpd_xmm_xmm(e, .XMM0, .XMM1)
				case .Quo: divpd_xmm_xmm(e, .XMM0, .XMM1)
				case .Min: minpd_xmm_xmm(e, .XMM0, .XMM1)
				case .Max: maxpd_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
			} else {
				#partial switch op {
				case .Add: addps_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subps_xmm_xmm(e, .XMM0, .XMM1)
				case .Mul: mulps_xmm_xmm(e, .XMM0, .XMM1)
				case .Quo: divps_xmm_xmm(e, .XMM0, .XMM1)
				case .Min: minps_xmm_xmm(e, .XMM0, .XMM1)
				case .Max: maxps_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
			}
			switch min(16, size - off) {
			case 16:
				movups_m128_xmm(e, dst_base, i32(off), .XMM0)
			case 8:
				movsd_m64_xmm(e, dst_base, i32(off), .XMM0)
			case 4:
				movss_m32_xmm(e, dst_base, i32(off), .XMM0)
			}
		}
		return
	}
	elem_size := types.size_of(tt, elem)
	if elem_kind == .F16 {
		emit_f16_arith_mem(p, op, size, elem_size, left_base, right_base, dst_base)
		return
	}
	// Packed integer path: one SSE2 instruction per 16-byte chunk when the
	// operation is exactly element-wise. The remaining lanes stay scalar.
	packed_off := 0
	if is_int_scalar_kind(elem_kind) {
		for ; packed_off + 16 <= size; packed_off += 16 {
			opcode := simd_packed_opcode(op, elem_size)
			if opcode == 0 {
				break
			}
			movups_xmm_m128(e, .XMM0, left_base, i32(packed_off))
			movups_xmm_m128(e, .XMM1, right_base, i32(packed_off))
			emit_sse_rr(e, 0x66, opcode, u8(Xmm.XMM0), u8(Xmm.XMM1), false)
			movups_m128_xmm(e, dst_base, i32(packed_off), .XMM0)
		}
	}
	for off := packed_off; off < size; off += elem_size {
		simd_lane_load(e, elem_kind, .RAX, left_base, i32(off))
		simd_lane_load(e, elem_kind, .RCX, right_base, i32(off))
		#partial switch op {
		case .Add: add_r64_r64(e, .RAX, .RCX)
		case .Sub: sub_r64_r64(e, .RAX, .RCX)
		case .Mul: imul_r64_r64(e, .RAX, .RCX)
		case .And: and_r64_r64(e, .RAX, .RCX)
		case .AndNot:
			not_r64(e, .RCX)
			and_r64_r64(e, .RAX, .RCX)
		case .Or: or_r64_r64(e, .RAX, .RCX)
		case .Xor: xor_r64_r64(e, .RAX, .RCX)
		case .Shl:
			emit_shift_checked(p, elem_kind, true)
			if is_int_scalar_kind(elem_kind) && elem_kind != .U32 { emit_normalize_rax(e, elem_kind) }
		case .Shr:
			// A lane load may be zero extended: sign extend a signed
			// narrow element first so the shift (and its sign fill) sees
			// the true value.
			if is_signed_int_kind(elem_kind) {
				#partial switch elem_kind {
				case .I8:
					movsx_r64_r8(e, .RAX, .RAX)
				case .I16:
					movsx_r64_r16(e, .RAX, .RAX)
				case .I32:
					movsxd_r64_r32(e, .RAX, .RAX)
				}
			}
			emit_shift_checked(p, elem_kind, false)
			if is_int_scalar_kind(elem_kind) && elem_kind != .U32 { emit_normalize_rax(e, elem_kind) }
		case .Min, .Max:
			{
				if is_signed_int_kind(elem_kind) {
					#partial switch elem_kind {
					case .I8:
						movsx_r64_r8(e, .RAX, .RAX)
						movsx_r64_r8(e, .RCX, .RCX)
					case .I16:
						movsx_r64_r16(e, .RAX, .RAX)
						movsx_r64_r16(e, .RCX, .RCX)
					case .I32:
						movsxd_r64_r32(e, .RAX, .RAX)
						movsxd_r64_r32(e, .RCX, .RCX)
					}
				}
				cmp_r64_r64(e, .RAX, .RCX)
				keep_l := new_label(p)
				if op == .Min {
					if is_signed_int_kind(elem_kind) { emit_jcc(p, .LE, keep_l) } else { emit_jcc(p, .BE, keep_l) }
				} else {
					if is_signed_int_kind(elem_kind) { emit_jcc(p, .GE, keep_l) } else { emit_jcc(p, .AE, keep_l) }
				}
				mov_r64_r64(e, .RAX, .RCX)
				bind_label(p, keep_l)
			}
		case:
		}
		simd_lane_store(e, elem_size, dst_base, i32(off), .RAX)
	}
}

// Element-wise f16 arithmetic for aggregate (array/SIMD) operands. x86-64 has
// no scalar f16 arithmetic, so each lane is widened to f32, operated on, and
// rounded back to f16, mirroring the scalar emit_f16_binary path.
@(private)
emit_f16_arith_mem :: proc(p: ^Proc_Builder, op: checked.Binary_Op, size, elem_size: int, left_base: Reg, right_base: Reg, dst_base: Reg) {
	e := &p.m.e
	// The f16<->f32 conversion helpers clobber the GPRs that hold the buffer
	// bases (R8/R9/R10 and friends), so spill the bases to stack slots first.
	l_off := alloc_temp(p, 8)
	r_off := alloc_temp(p, 8)
	d_off := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(l_off), left_base)
	mov_m64_r64(e, .RBP, -i32(r_off), right_base)
	mov_m64_r64(e, .RBP, -i32(d_off), dst_base)
	for off := 0; off < size; off += elem_size {
		mov_r64_m64(e, .RAX, .RBP, -i32(l_off))
		movzx_r64_m16(e, .RAX, .RAX, i32(off))
		emit_f16_to_f32_bits_rax(p)
		movd_xmm_r32(e, .XMM0, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(r_off))
		movzx_r64_m16(e, .RAX, .RAX, i32(off))
		emit_f16_to_f32_bits_rax(p)
		movd_xmm_r32(e, .XMM1, .RAX)
		#partial switch op {
		case .Add: addss_xmm_xmm(e, .XMM0, .XMM1)
		case .Sub: subss_xmm_xmm(e, .XMM0, .XMM1)
		case .Mul: mulss_xmm_xmm(e, .XMM0, .XMM1)
		case .Quo: divss_xmm_xmm(e, .XMM0, .XMM1)
		// minss/maxss return the second operand on a NaN or an equal pair:
		// the same per-lane choice the reference compiler makes.
		case .Min: minss_xmm_xmm(e, .XMM0, .XMM1)
		case .Max: maxss_xmm_xmm(e, .XMM0, .XMM1)
		case:
		}
		movd_r32_xmm(e, .RAX, .XMM0)
		emit_f32_to_f16_bits_rax(p)
		mov_r64_m64(e, .RCX, .RBP, -i32(d_off))
		mov_m16_r64(e, .RCX, i32(off), .RAX)
	}
}

// emit_f16_reduce_minmax folds the widened lane in XMM1 into the widened
// accumulator XMM0 with fmin/fmax semantics, matching the reference compiler's
// half reduction: a NaN lane is ignored, an accumulator NaN is replaced by the
// lane, and an equal pair keeps the accumulator (so -0.0 beats a later 0.0).
@(private)
emit_f16_reduce_minmax :: proc(p: ^Proc_Builder, is_max: bool) {
	e := &p.m.e
	v_nan := new_label(p)
	a_nan := new_label(p)
	keep := new_label(p)
	done := new_label(p)
	ucomiss_xmm_xmm(e, .XMM1, .XMM1)
	emit_jcc(p, .P, v_nan)
	ucomiss_xmm_xmm(e, .XMM0, .XMM0)
	emit_jcc(p, .P, a_nan)
	ucomiss_xmm_xmm(e, .XMM0, .XMM1)
	if is_max {
		emit_jcc(p, .AE, keep)
	} else {
		emit_jcc(p, .BE, keep)
	}
	movaps_xmm_xmm(e, .XMM0, .XMM1)
	emit_jmp(p, done)
	bind_label(p, v_nan)
	emit_jmp(p, done)
	bind_label(p, a_nan)
	movaps_xmm_xmm(e, .XMM0, .XMM1)
	bind_label(p, keep)
	bind_label(p, done)
}

// Negate the sign bit of a 2/4/8-byte float component at base+off.
@(private)
emit_flip_sign_bit :: proc(e: ^Emitter, base: Reg, off: i32, comp_size: int) {
	switch comp_size {
	case 2:
		movzx_r64_m16(e, .RCX, base, off)
		mov_r32_imm32(e, .RDX, 0x8000)
		xor_r64_r64(e, .RCX, .RDX)
		mov_m16_r64(e, base, off, .RCX)
	case 4:
		mov_r32_m32(e, .RCX, base, off)
		mov_r32_imm32(e, .RDX, 0x80000000)
		xor_r32_r32(e, .RCX, .RDX)
		mov_m32_r64(e, base, off, .RCX)
	case 8:
		mov_r64_m64(e, .RCX, base, off)
		mov_r64_imm64(e, .RDX, 0x8000000000000000)
		xor_r64_r64(e, .RCX, .RDX)
		mov_m64_r64(e, base, off, .RCX)
	case:
	}
}

// Conjugate every complex/quaternion leaf stored under base+off.
@(private)
emit_conj_parts :: proc(p: ^Proc_Builder, base: Reg, off: i32, type_id: types.ID) {
	tt := &p.m.program.types
	t := strip_distinct_mat(tt, type_id)
	#partial switch types.kind_of(tt, t) {
	case .Complex64, .Complex128:
		comp := types.size_of(tt, types.elem_of(tt, t))
		emit_flip_sign_bit(&p.m.e, base, off + i32(comp), comp)
	case .Quaternion64, .Quaternion128, .Quaternion256:
		comp := types.size_of(tt, types.elem_of(tt, t))
		for part in 0 ..< 3 {
			emit_flip_sign_bit(&p.m.e, base, off + i32(part * comp), comp)
		}
	case .Array, .Matrix, .Simd:
		info := types.info_of(tt, t)
		esize := types.size_of(tt, info.elem)
		if esize > 0 {
			count := types.size_of(tt, t) / esize
			for i in 0 ..< count {
				emit_conj_parts(p, base, off + i32(i * esize), info.elem)
			}
		}
	case:
	}
}

// Lane-wise elementwise arithmetic over two array buffers (also used
// for compound assignment in place).
@(private)
emit_array_arith_mem :: proc(p: ^Proc_Builder, op: checked.Binary_Op, arr_type: types.ID, left_base: Reg, right_base: Reg, dst_base: Reg) {
	e := &p.m.e
	tt := &p.m.program.types
	base_at := arr_type
	for types.is_distinct(tt, base_at) {
		base_at = types.elem_of(tt, base_at)
	}
	elem := types.elem_of(tt, base_at)
	elem_kind := types.kind_of(tt, elem)
	elem_size := types.size_of(tt, elem)
	size := types.size_of(tt, base_at)
	if elem_kind == .F16 {
		emit_f16_arith_mem(p, op, size, elem_size, left_base, right_base, dst_base)
		return
	}
	if elem_kind == .F32 || elem_kind == .F64 {
		is64 := elem_kind == .F64
		for off := 0; off < size; off += elem_size {
			emit_load_complex_part(e, is64, .XMM0, left_base, i32(off))
			emit_load_complex_part(e, is64, .XMM1, right_base, i32(off))
			if is64 {
				#partial switch op {
				case .Add: addsd_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subsd_xmm_xmm(e, .XMM0, .XMM1)
				case .Mul: mulsd_xmm_xmm(e, .XMM0, .XMM1)
				case .Quo: divsd_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
			} else {
				#partial switch op {
				case .Add: addss_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subss_xmm_xmm(e, .XMM0, .XMM1)
				case .Mul: mulss_xmm_xmm(e, .XMM0, .XMM1)
				case .Quo: divss_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
			}
			emit_store_complex_part(e, is64, dst_base, i32(off), .XMM0)
		}
		return
	}
	for off := 0; off < size; off += elem_size {
		simd_lane_load(e, elem_kind, .RAX, left_base, i32(off))
		simd_lane_load(e, elem_kind, .RCX, right_base, i32(off))
		#partial switch op {
		case .Add: add_r64_r64(e, .RAX, .RCX)
		case .Sub: sub_r64_r64(e, .RAX, .RCX)
		case .Mul: imul_r64_r64(e, .RAX, .RCX)
		case .And: and_r64_r64(e, .RAX, .RCX)
		case .AndNot:
			not_r64(e, .RCX)
			and_r64_r64(e, .RAX, .RCX)
		case .Or: or_r64_r64(e, .RAX, .RCX)
		case .Xor: xor_r64_r64(e, .RAX, .RCX)
		case .Quo, .Rem, .Mod:
			z_done := new_label(p)
			emit_int_div_guard(p, op, z_done)
			if is_signed_int_kind(elem_kind) {
				simd_lane_sign_extend(e, elem_kind, .RAX)
				simd_lane_sign_extend(e, elem_kind, .RCX)
				// min(T) / -1 wraps instead of trapping in idiv.
				d_norm := new_label(p)
				d_done := new_label(p)
				cmp_r64_imm32(e, .RCX, 0xFFFF_FFFF)
				emit_jcc(p, .NE, d_norm)
				if op == .Quo {
					neg_r64(e, .RAX)
				} else {
					xor_r32_r32(e, .RAX, .RAX)
				}
				emit_jmp(p, d_done)
				bind_label(p, d_norm)
				cqo(e)
				idiv_r64(e, .RCX)
				if op != .Quo {
					mov_r64_r64(e, .RAX, .RDX)
				}
				bind_label(p, d_done)
			} else {
				xor_r32_r32(e, .RDX, .RDX)
				div_r64(e, .RCX)
				if op != .Quo {
					mov_r64_r64(e, .RAX, .RDX)
				}
			}
			if op == .Mod {
				// Floored modulo: adjust truncated remainder.
				redo_l := new_label(p)
				done_l := new_label(p)
				test_r64_r64(e, .RAX, .RAX)
				emit_jcc(p, .E, done_l)
				if is_signed_int_kind(elem_kind) {
					// if (rem < 0) != (divisor < 0) { rem += divisor }
					// R11 is the scratch: R8/R9 hold the operand bases for
					// the next lane.
					mov_r64_r64(e, .R11, .RCX)
					xor_r64_r64(e, .R11, .RAX)
					emit_jcc(p, .GE, done_l)
					add_r64_r64(e, .RAX, .RCX)
				}
				bind_label(p, redo_l)
				bind_label(p, done_l)
			}
			bind_label(p, z_done)
		case:
		}
		if is_int_scalar_kind(elem_kind) { emit_normalize_rax(e, elem_kind) }
		simd_lane_store(e, elem_size, dst_base, i32(off), .RAX)
	}
}

@(private)
mat_storage_off :: proc(info: ^types.Info, elem_size: int, r: int, c: int) -> i32 {
	idx := r * info.mat_cols + c if info.mat_row_major else c * info.mat_rows + r
	return i32(idx * elem_size)
}

@(private)
strip_distinct_mat :: proc(tt: ^types.Table, id: types.ID) -> types.ID {
	cur := id
	for types.is_distinct(tt, cur) {
		cur = types.elem_of(tt, cur)
	}
	return cur
}

// Complex32 matrix helpers (M8.164 follow-up): matrix lanes are packed
// f16 halves, so every element goes through the same widen/narrow steps as
// scalar complex32 (emit_complex_binary / SSA lower_complex32_binary). The
// f16 conversion helpers clobber R8-R11/RCX/RDX/RAX, so buffer bases live in
// stack slots and are reloaded per half; widened parts and results stage in
// RBP temps.

// Widen the f16 half at base+disp into XMM dst as f32. The base register is
// consumed before the conversion helpers clobber it; callers needing it again
// must reload it (or address through a slot / RBP).
@(private)
emit_c32_widen_half_xmm :: proc(p: ^Proc_Builder, base: Reg, disp: i32, dst: Xmm) {
	e := &p.m.e
	movzx_r64_m16(e, .RAX, base, disp)
	emit_f16_to_f32_bits_rax(p)
	movd_xmm_r32(e, dst, .RAX)
}

// Store XMM src narrowed to f16 at RBP+disp.
@(private)
emit_c32_narrow_xmm_to_rbp :: proc(p: ^Proc_Builder, src: Xmm, disp: i32) {
	e := &p.m.e
	movd_r32_xmm(e, .RAX, src)
	emit_f32_to_f16_bits_rax(p)
	mov_m16_r64(e, .RBP, disp, .RAX)
}

// Widen both halves of the complex32 at RBP+disp into f32 temps.
@(private)
emit_c32_widen_elem_rbp :: proc(p: ^Proc_Builder, disp, re_disp, im_disp: i32) {
	e := &p.m.e
	emit_c32_widen_half_xmm(p, .RBP, disp, .XMM0)
	movss_m32_xmm(e, .RBP, re_disp, .XMM0)
	emit_c32_widen_half_xmm(p, .RBP, disp + 2, .XMM0)
	movss_m32_xmm(e, .RBP, im_disp, .XMM0)
}

// Widen both halves of the complex32 at [slot]+off, where the RBP-relative
// slot holds the buffer base; the base is reloaded per half.
@(private)
emit_c32_widen_elem_slot :: proc(p: ^Proc_Builder, slot_disp, off, re_disp, im_disp: i32) {
	e := &p.m.e
	mov_r64_m64(e, .R10, .RBP, slot_disp)
	emit_c32_widen_half_xmm(p, .R10, off, .XMM0)
	movss_m32_xmm(e, .RBP, re_disp, .XMM0)
	mov_r64_m64(e, .R10, .RBP, slot_disp)
	emit_c32_widen_half_xmm(p, .R10, off + 2, .XMM0)
	movss_m32_xmm(e, .RBP, im_disp, .XMM0)
}

// Complex32 multiply on widened f32 temps (ar/ai/br/bi are RBP disps): every
// product and the final sum/difference narrowed to f16, mirroring
// emit_complex_binary's complex32 Mul. The 4-byte result lands at
// RBP+dst_disp.
@(private)
emit_c32_mul_widened :: proc(p: ^Proc_Builder, ar, ai, br, bi, dst_disp: i32) {
	e := &p.m.e
	prod_re1 := alloc_temp(p, 2)
	prod_im1 := alloc_temp(p, 2)
	prod_re2 := alloc_temp(p, 2)
	prod_im2 := alloc_temp(p, 2)
	emit_complex32_product_narrowed(p, ar, br, -i32(prod_re1))
	emit_complex32_product_narrowed(p, ai, bi, -i32(prod_im1))
	emit_complex32_product_narrowed(p, ar, bi, -i32(prod_re2))
	emit_complex32_product_narrowed(p, ai, br, -i32(prod_im2))
	emit_c32_widen_half_xmm(p, .RBP, -i32(prod_re1), .XMM0)
	emit_c32_widen_half_xmm(p, .RBP, -i32(prod_im1), .XMM1)
	emit_complex_arith(e, .Sub, false, .XMM0, .XMM1)
	emit_c32_narrow_xmm_to_rbp(p, .XMM0, dst_disp)
	// im = z + w with z = ai*br first, matching the oracle's source
	// order (the destination operand's NaN payload wins).
	emit_c32_widen_half_xmm(p, .RBP, -i32(prod_im2), .XMM0)
	emit_c32_widen_half_xmm(p, .RBP, -i32(prod_re2), .XMM1)
	emit_complex_arith(e, .Add, false, .XMM0, .XMM1)
	emit_c32_narrow_xmm_to_rbp(p, .XMM0, dst_disp + 2)
}

// Complex32 add/sub on widened f32 temps: one f32 op per part, narrowed once
// (mirrors emit_complex_binary's complex32 Add/Sub).
@(private)
emit_c32_addsub_widened :: proc(p: ^Proc_Builder, op: checked.Binary_Op, ar, ai, br, bi, dst_disp: i32) {
	e := &p.m.e
	movss_xmm_m32(e, .XMM0, .RBP, ar)
	movss_xmm_m32(e, .XMM1, .RBP, br)
	emit_complex_arith(e, op, false, .XMM0, .XMM1)
	emit_c32_narrow_xmm_to_rbp(p, .XMM0, dst_disp)
	movss_xmm_m32(e, .XMM0, .RBP, ai)
	movss_xmm_m32(e, .XMM1, .RBP, bi)
	emit_complex_arith(e, op, false, .XMM0, .XMM1)
	emit_c32_narrow_xmm_to_rbp(p, .XMM0, dst_disp + 2)
}

// Copy the 4-byte complex32 at RBP+src_disp into the buffer whose base is in
// the stack slot at dst_slot_disp, at byte offset off.
@(private)
emit_c32_copy_to_slot :: proc(p: ^Proc_Builder, src_disp, dst_slot_disp, off: i32) {
	e := &p.m.e
	mov_r32_m32(e, .RAX, .RBP, src_disp)
	mov_r64_m64(e, .RCX, .RBP, dst_slot_disp)
	mov_m32_r64(e, .RCX, off, .RAX)
}

@(private)
emit_matrix_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	lt := strip_distinct_mat(tt, expr.left.type)
	rt := strip_distinct_mat(tt, expr.right.type)
	ot := strip_distinct_mat(tt, expr.type)
	lk := types.kind_of(tt, lt)
	rk := types.kind_of(tt, rt)
	linfo := types.info_of(tt, lt)
	rinfo := types.info_of(tt, rt)
	oinfo := types.info_of(tt, ot)
	elem_id := linfo.elem if lk == .Matrix else rinfo.elem
	elem_id = strip_distinct_mat(tt, elem_id)
	ek := types.kind_of(tt, elem_id)
	elem_size := types.size_of(tt, elem_id)
	is_f64 := ek == .F64 || ek == .Complex128
	is_float_elem := ek == .F32 || ek == .F64
	is_cplx_elem := ek == .Complex64 || ek == .Complex128
	// complex32 lanes are packed f16 halves (4 bytes), not f32 parts: the
	// generic complex paths below load/store them at f32 width and diverge.
	is_c32_elem := ek == .Complex64 && types.kind_of(tt, types.elem_of(tt, elem_id)) == .F16
	op := expr.binary_op

	scalar_right := lk == .Matrix && rk != .Matrix && rk != .Array
	scalar_left := rk == .Matrix && lk != .Matrix && lk != .Array
	is_scalar_op := scalar_right || scalar_left
	is_matmul := op == .Mul && !is_scalar_op

	scalar_off := 0
	if scalar_right {
		scalar_off = alloc_temp(p, types.size_of(tt, expr.right.type))
		emit_expr(p, expr.left)
		push_rax(p)
		emit_expr(p, expr.right)
		emit_store_value_at_rbp(p, expr.right.type, -i32(scalar_off))
		pop_reg(p, .R8)
		mov_r64_r64(e, .R9, .R8)
	} else if scalar_left {
		scalar_off = alloc_temp(p, types.size_of(tt, expr.left.type))
		emit_expr(p, expr.right)
		push_rax(p)
		emit_expr(p, expr.left)
		emit_store_value_at_rbp(p, expr.left.type, -i32(scalar_off))
		pop_reg(p, .R9)
		mov_r64_r64(e, .R8, .R9)
	} else {
		emit_expr(p, expr.left)
		push_rax(p)
		emit_expr(p, expr.right)
		mov_r64_r64(e, .R9, .RAX)
		pop_reg(p, .R8)
	}

	result_size := types.size_of(tt, expr.type)
	temp_off := alloc_temp(p, result_size)
	emit_zero_bytes_at_rbp(p, -i32(temp_off), result_size)
	lea_r64_m64(e, .R10, .RBP, -i32(temp_off))

	if is_scalar_op {
		// Matrix (in R8) op scalar (stored at RBP-scalar_off).
		mat_off_base: Reg = .R8
		part_size := 8 if is_f64 else 4
		if is_c32_elem && (op == .Add || op == .Sub || op == .Mul) {
			// An untyped literal scalar operand initializes a diagonal
			// matrix in the reference checker, so `M * 2` / `2 * M` (and
			// `M *= 2`) are diagonal-matrix products: the off-diagonal zero
			// terms participate with their 0*inf -> NaN and signed-zero
			// contributions. A typed scalar (variable or construct) stays
			// an elementwise scalar operation.
			c32_diag_scalar := false
			if op == .Mul {
				sc_ex := scalar_left ? expr.left : expr.right
				for sc_ex.kind == .Conversion && sc_ex.left != nil {
					sc_ex = sc_ex.left
				}
				c32_diag_scalar = sc_ex.kind == .Int_Literal || sc_ex.kind == .Float_Literal
			}
			// Per-element scalar complex32 op with per-step f16 narrowing
			// (M8.164 follow-up), operand order following scalar_left.
			mbase := alloc_temp(p, 8)
			dbase := alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(mbase), mat_off_base)
			mov_m64_r64(e, .RBP, -i32(dbase), .R10)
			c32_ar := alloc_temp(p, 4)
			c32_ai := alloc_temp(p, 4)
			c32_br := alloc_temp(p, 4)
			c32_bi := alloc_temp(p, 4)
			c32_dst := alloc_temp(p, 4)
			if op == .Mul && c32_diag_scalar {
				// Diagonal-matrix product: result[i,j] accumulates
				// M[i,k]*D[k,j] (right scalar) or D[i,k]*M[k,j] (left
				// scalar) over k, with D diagonal = the scalar and
				// off-diagonal entries +0, exactly like matrix multiply.
				zero_t := alloc_temp(p, 4)
				emit_zero_bytes_at_rbp(p, -i32(zero_t), 4)
				c32_acc := alloc_temp(p, 4)
				nn := rinfo.mat_rows if scalar_left else linfo.mat_rows
				for r in 0 ..< nn {
					for c in 0 ..< nn {
						ooff := mat_storage_off(oinfo, 4, r, c)
						for k in 0 ..< nn {
							if scalar_left {
								if k == r {
									emit_c32_widen_elem_rbp(p, -i32(scalar_off), -i32(c32_ar), -i32(c32_ai))
								} else {
									emit_c32_widen_elem_rbp(p, -i32(zero_t), -i32(c32_ar), -i32(c32_ai))
								}
								emit_c32_widen_elem_slot(p, -i32(mbase), mat_storage_off(rinfo, 4, k, c), -i32(c32_br), -i32(c32_bi))
							} else {
								emit_c32_widen_elem_slot(p, -i32(mbase), mat_storage_off(linfo, 4, r, k), -i32(c32_ar), -i32(c32_ai))
								if k == c {
									emit_c32_widen_elem_rbp(p, -i32(scalar_off), -i32(c32_br), -i32(c32_bi))
								} else {
									emit_c32_widen_elem_rbp(p, -i32(zero_t), -i32(c32_br), -i32(c32_bi))
								}
							}
							emit_c32_mul_widened(p, -i32(c32_ar), -i32(c32_ai), -i32(c32_br), -i32(c32_bi), -i32(c32_dst))
							emit_c32_widen_elem_rbp(p, -i32(c32_dst), -i32(c32_ar), -i32(c32_ai))
							emit_c32_widen_elem_slot(p, -i32(dbase), ooff, -i32(c32_br), -i32(c32_bi))
							emit_c32_addsub_widened(p, .Add, -i32(c32_ar), -i32(c32_ai), -i32(c32_br), -i32(c32_bi), -i32(c32_acc))
							emit_c32_copy_to_slot(p, -i32(c32_acc), -i32(dbase), ooff)
						}
					}
				}
			} else {
				for off := 0; off < result_size; off += 4 {
					if scalar_left {
						emit_c32_widen_elem_rbp(p, -i32(scalar_off), -i32(c32_ar), -i32(c32_ai))
						emit_c32_widen_elem_slot(p, -i32(mbase), i32(off), -i32(c32_br), -i32(c32_bi))
					} else {
						emit_c32_widen_elem_slot(p, -i32(mbase), i32(off), -i32(c32_ar), -i32(c32_ai))
						emit_c32_widen_elem_rbp(p, -i32(scalar_off), -i32(c32_br), -i32(c32_bi))
					}
					if op == .Mul {
						emit_c32_mul_widened(p, -i32(c32_ar), -i32(c32_ai), -i32(c32_br), -i32(c32_bi), -i32(c32_dst))
					} else {
						emit_c32_addsub_widened(p, op, -i32(c32_ar), -i32(c32_ai), -i32(c32_br), -i32(c32_bi), -i32(c32_dst))
					}
					emit_c32_copy_to_slot(p, -i32(c32_dst), -i32(dbase), i32(off))
				}
			}
		} else if is_cplx_elem && op == .Mul {
			t0 := alloc_temp(p, 8)
			t1 := alloc_temp(p, 8)
			t2 := alloc_temp(p, 8)
			t3 := alloc_temp(p, 8)
			for off := 0; off < result_size; off += elem_size {
				emit_load_complex_part(e, is_f64, .XMM0, mat_off_base, i32(off))
				emit_store_complex_part(e, is_f64, .RBP, -i32(t0), .XMM0)
				emit_load_complex_part(e, is_f64, .XMM0, mat_off_base, i32(off + part_size))
				emit_store_complex_part(e, is_f64, .RBP, -i32(t1), .XMM0)
				emit_load_complex_part(e, is_f64, .XMM0, .RBP, -i32(scalar_off))
				emit_store_complex_part(e, is_f64, .RBP, -i32(t2), .XMM0)
				emit_load_complex_part(e, is_f64, .XMM0, .RBP, -i32(scalar_off) + i32(part_size))
				emit_store_complex_part(e, is_f64, .RBP, -i32(t3), .XMM0)
				// re = a_re*b_re - a_im*b_im ; im = a_re*b_im + a_im*b_re
				emit_load_complex_part(e, is_f64, .XMM0, .RBP, -i32(t0))
				emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(t2))
				if is_f64 { mulsd_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
				emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(t1))
				emit_load_complex_part(e, is_f64, .XMM2, .RBP, -i32(t3))
				if is_f64 { mulsd_xmm_xmm(e, .XMM1, .XMM2) } else { mulss_xmm_xmm(e, .XMM1, .XMM2) }
				if is_f64 { subsd_xmm_xmm(e, .XMM0, .XMM1) } else { subss_xmm_xmm(e, .XMM0, .XMM1) }
				emit_store_complex_part(e, is_f64, .R10, i32(off), .XMM0)
				emit_load_complex_part(e, is_f64, .XMM0, .RBP, -i32(t0))
				emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(t3))
				if is_f64 { mulsd_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
				emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(t1))
				emit_load_complex_part(e, is_f64, .XMM2, .RBP, -i32(t2))
				if is_f64 { mulsd_xmm_xmm(e, .XMM1, .XMM2) } else { mulss_xmm_xmm(e, .XMM1, .XMM2) }
				if is_f64 { addsd_xmm_xmm(e, .XMM0, .XMM1) } else { addss_xmm_xmm(e, .XMM0, .XMM1) }
				emit_store_complex_part(e, is_f64, .R10, i32(off + part_size), .XMM0)
			}
		} else if ek == .F16 {
			// No scalar f16 arithmetic on x86-64: widen both lanes to f32,
			// operate, and round back. The conversion helpers clobber R8-R11,
			// so the matrix and destination bases are spilled.
			mbase := alloc_temp(p, 8)
			dbase := alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(mbase), mat_off_base)
			mov_m64_r64(e, .RBP, -i32(dbase), .R10)
			for off := 0; off < result_size; off += elem_size {
				if scalar_left {
					movzx_r64_m16(e, .RAX, .RBP, -i32(scalar_off))
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM0, .RAX)
					mov_r64_m64(e, .RAX, .RBP, -i32(mbase))
					movzx_r64_m16(e, .RAX, .RAX, i32(off))
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM1, .RAX)
				} else {
					mov_r64_m64(e, .RAX, .RBP, -i32(mbase))
					movzx_r64_m16(e, .RAX, .RAX, i32(off))
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM0, .RAX)
					movzx_r64_m16(e, .RAX, .RBP, -i32(scalar_off))
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM1, .RAX)
				}
				#partial switch op {
				case .Add: addss_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subss_xmm_xmm(e, .XMM0, .XMM1)
				case .Mul: mulss_xmm_xmm(e, .XMM0, .XMM1)
				case .Quo: divss_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
				movd_r32_xmm(e, .RAX, .XMM0)
				emit_f32_to_f16_bits_rax(p)
				mov_r64_m64(e, .RCX, .RBP, -i32(dbase))
				mov_m16_r64(e, .RCX, i32(off), .RAX)
			}
		} else if is_float_elem || is_cplx_elem {
			step := part_size if is_cplx_elem else elem_size
			for off := 0; off < result_size; off += step {
				poff := off % elem_size
				if scalar_left {
					emit_load_complex_part(e, is_f64, .XMM0, .RBP, -i32(scalar_off) + i32(poff))
					emit_load_complex_part(e, is_f64, .XMM1, mat_off_base, i32(off))
				} else {
					emit_load_complex_part(e, is_f64, .XMM0, mat_off_base, i32(off))
					emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(scalar_off) + i32(poff))
				}
				if is_f64 {
					#partial switch op {
					case .Add: addsd_xmm_xmm(e, .XMM0, .XMM1)
					case .Sub: subsd_xmm_xmm(e, .XMM0, .XMM1)
					case .Mul: mulsd_xmm_xmm(e, .XMM0, .XMM1)
					case:
					}
				} else {
					#partial switch op {
					case .Add: addss_xmm_xmm(e, .XMM0, .XMM1)
					case .Sub: subss_xmm_xmm(e, .XMM0, .XMM1)
					case .Mul: mulss_xmm_xmm(e, .XMM0, .XMM1)
					case:
					}
				}
				emit_store_complex_part(e, is_f64, .R10, i32(off), .XMM0)
			}
		} else {
			for off := 0; off < result_size; off += elem_size {
				if scalar_left {
					simd_lane_load(e, ek, .RAX, .RBP, -i32(scalar_off))
					simd_lane_load(e, ek, .RCX, mat_off_base, i32(off))
				} else {
					simd_lane_load(e, ek, .RAX, mat_off_base, i32(off))
					simd_lane_load(e, ek, .RCX, .RBP, -i32(scalar_off))
				}
				#partial switch op {
				case .Add: add_r64_r64(e, .RAX, .RCX)
				case .Sub: sub_r64_r64(e, .RAX, .RCX)
				case .Mul: imul_r64_r64(e, .RAX, .RCX)
				case:
				}
				emit_normalize_rax(e, ek)
				simd_lane_store(e, elem_size, .R10, i32(off), .RAX)
			}
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}

	if is_matmul {
		rows_r := 0
		cols_r := 0
		inner_k := 0
		if lk == .Matrix && rk == .Matrix {
			rows_r = linfo.mat_rows
			cols_r = rinfo.mat_cols
			inner_k = linfo.mat_cols
		} else if lk == .Matrix {
			rows_r = linfo.mat_rows
			cols_r = 1
			inner_k = linfo.mat_cols
		} else {
			rows_r = 1
			cols_r = rinfo.mat_cols
			inner_k = rinfo.mat_rows
		}
		part_size := 8 if is_f64 else 4
		t0 := 0
		t1 := 0
		t2 := 0
		t3 := 0
		if is_cplx_elem {
			t0 = alloc_temp(p, 8)
			t1 = alloc_temp(p, 8)
			t2 = alloc_temp(p, 8)
			t3 = alloc_temp(p, 8)
		}
		// f16 lanes go through f32; the conversion helpers clobber R8-R11, so
		// the operand bases live in stack slots for the whole product.
		f16_l := 0
		f16_r := 0
		f16_d := 0
		if ek == .F16 {
			f16_l = alloc_temp(p, 8)
			f16_r = alloc_temp(p, 8)
			f16_d = alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(f16_l), .R8)
			mov_m64_r64(e, .RBP, -i32(f16_r), .R9)
			mov_m64_r64(e, .RBP, -i32(f16_d), .R10)
		}
		// complex32 lanes likewise spill their bases for the f16 helpers.
		c32_l := 0
		c32_r := 0
		c32_d := 0
		c32_ar := 0
		c32_ai := 0
		c32_br := 0
		c32_bi := 0
		c32_prod := 0
		c32_acc := 0
		if is_c32_elem {
			c32_l = alloc_temp(p, 8)
			c32_r = alloc_temp(p, 8)
			c32_d = alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(c32_l), .R8)
			mov_m64_r64(e, .RBP, -i32(c32_r), .R9)
			mov_m64_r64(e, .RBP, -i32(c32_d), .R10)
			c32_ar = alloc_temp(p, 4)
			c32_ai = alloc_temp(p, 4)
			c32_br = alloc_temp(p, 4)
			c32_bi = alloc_temp(p, 4)
			c32_prod = alloc_temp(p, 4)
			c32_acc = alloc_temp(p, 4)
		}
		for r in 0 ..< rows_r {
			for c in 0 ..< cols_r {
				ooff := mat_storage_off(oinfo, elem_size, r, c) if lk == .Matrix && rk == .Matrix else (i32(r * elem_size) if lk == .Matrix else i32(c * elem_size))
				for k in 0 ..< inner_k {
					aoff: i32 = 0
					boff: i32 = 0
					if lk == .Matrix {
						aoff = mat_storage_off(linfo, elem_size, r, k)
					} else {
						aoff = i32(k * elem_size)
					}
					if rk == .Matrix {
						boff = mat_storage_off(rinfo, elem_size, k, c)
					} else {
						boff = i32(k * elem_size)
					}
					if is_float_elem {
						emit_load_complex_part(e, is_f64, .XMM0, .R8, aoff)
						emit_load_complex_part(e, is_f64, .XMM1, .R9, boff)
						if is_f64 { mulsd_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
						emit_load_complex_part(e, is_f64, .XMM1, .R10, ooff)
						if is_f64 { addsd_xmm_xmm(e, .XMM0, .XMM1) } else { addss_xmm_xmm(e, .XMM0, .XMM1) }
						emit_store_complex_part(e, is_f64, .R10, ooff, .XMM0)
					} else if is_c32_elem {
						// prod = a*b as scalar complex32 (per-step f16
						// narrowing), then acc += prod as scalar complex32
						// add, sequentially over k (the result buffer starts
						// zeroed): the oracle's accumulation order.
						emit_c32_widen_elem_slot(p, -i32(c32_l), aoff, -i32(c32_ar), -i32(c32_ai))
						emit_c32_widen_elem_slot(p, -i32(c32_r), boff, -i32(c32_br), -i32(c32_bi))
						emit_c32_mul_widened(p, -i32(c32_ar), -i32(c32_ai), -i32(c32_br), -i32(c32_bi), -i32(c32_prod))
						emit_c32_widen_elem_rbp(p, -i32(c32_prod), -i32(c32_ar), -i32(c32_ai))
						emit_c32_widen_elem_slot(p, -i32(c32_d), ooff, -i32(c32_br), -i32(c32_bi))
						// prod + acc (the oracle's accumulation order: both-NaN
						// payload selection follows the product operand).
						emit_c32_addsub_widened(p, .Add, -i32(c32_ar), -i32(c32_ai), -i32(c32_br), -i32(c32_bi), -i32(c32_acc))
						emit_c32_copy_to_slot(p, -i32(c32_acc), -i32(c32_d), ooff)
					} else if is_cplx_elem {
						emit_load_complex_part(e, is_f64, .XMM0, .R8, aoff)
						emit_store_complex_part(e, is_f64, .RBP, -i32(t0), .XMM0)
						emit_load_complex_part(e, is_f64, .XMM0, .R8, aoff + i32(part_size))
						emit_store_complex_part(e, is_f64, .RBP, -i32(t1), .XMM0)
						emit_load_complex_part(e, is_f64, .XMM0, .R9, boff)
						emit_store_complex_part(e, is_f64, .RBP, -i32(t2), .XMM0)
						emit_load_complex_part(e, is_f64, .XMM0, .R9, boff + i32(part_size))
						emit_store_complex_part(e, is_f64, .RBP, -i32(t3), .XMM0)
						// res_re += a_re*b_re - a_im*b_im
						emit_load_complex_part(e, is_f64, .XMM0, .RBP, -i32(t0))
						emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(t2))
						if is_f64 { mulsd_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
						emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(t1))
						emit_load_complex_part(e, is_f64, .XMM2, .RBP, -i32(t3))
						if is_f64 { mulsd_xmm_xmm(e, .XMM1, .XMM2) } else { mulss_xmm_xmm(e, .XMM1, .XMM2) }
						if is_f64 { subsd_xmm_xmm(e, .XMM0, .XMM1) } else { subss_xmm_xmm(e, .XMM0, .XMM1) }
						emit_load_complex_part(e, is_f64, .XMM1, .R10, ooff)
						if is_f64 { addsd_xmm_xmm(e, .XMM1, .XMM0) } else { addss_xmm_xmm(e, .XMM1, .XMM0) }
						emit_store_complex_part(e, is_f64, .R10, ooff, .XMM1)
						// res_im += a_re*b_im + a_im*b_re
						emit_load_complex_part(e, is_f64, .XMM0, .RBP, -i32(t0))
						emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(t3))
						if is_f64 { mulsd_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
						emit_load_complex_part(e, is_f64, .XMM1, .RBP, -i32(t1))
						emit_load_complex_part(e, is_f64, .XMM2, .RBP, -i32(t2))
						if is_f64 { mulsd_xmm_xmm(e, .XMM1, .XMM2) } else { mulss_xmm_xmm(e, .XMM1, .XMM2) }
						if is_f64 { addsd_xmm_xmm(e, .XMM1, .XMM0) } else { addss_xmm_xmm(e, .XMM1, .XMM0) }
						emit_load_complex_part(e, is_f64, .XMM0, .R10, ooff + i32(part_size))
						if is_f64 { addsd_xmm_xmm(e, .XMM0, .XMM1) } else { addss_xmm_xmm(e, .XMM0, .XMM1) }
						emit_store_complex_part(e, is_f64, .R10, ooff + i32(part_size), .XMM0)
					} else if ek == .F16 {
						// acc = acc + widen(a) * widen(b), rounded to f16 once.
						mov_r64_m64(e, .RAX, .RBP, -i32(f16_l))
						movzx_r64_m16(e, .RAX, .RAX, aoff)
						emit_f16_to_f32_bits_rax(p)
						movd_xmm_r32(e, .XMM0, .RAX)
						mov_r64_m64(e, .RAX, .RBP, -i32(f16_r))
						movzx_r64_m16(e, .RAX, .RAX, boff)
						emit_f16_to_f32_bits_rax(p)
						movd_xmm_r32(e, .XMM1, .RAX)
						mulss_xmm_xmm(e, .XMM0, .XMM1)
						// Round the product to f16 before accumulating: the
						// reference performs half-precision mul and add.
						movd_r32_xmm(e, .RAX, .XMM0)
						emit_f32_to_f16_bits_rax(p)
						emit_f16_to_f32_bits_rax(p)
						movd_xmm_r32(e, .XMM0, .RAX)
						mov_r64_m64(e, .RCX, .RBP, -i32(f16_d))
						movzx_r64_m16(e, .RAX, .RCX, ooff)
						emit_f16_to_f32_bits_rax(p)
						movd_xmm_r32(e, .XMM1, .RAX)
						addss_xmm_xmm(e, .XMM0, .XMM1)
						movd_r32_xmm(e, .RAX, .XMM0)
						emit_f32_to_f16_bits_rax(p)
						mov_r64_m64(e, .RCX, .RBP, -i32(f16_d))
						mov_m16_r64(e, .RCX, ooff, .RAX)
					} else {
						simd_lane_load(e, ek, .RAX, .R8, aoff)
						simd_lane_load(e, ek, .RCX, .R9, boff)
						imul_r64_r64(e, .RAX, .RCX)
						simd_lane_load(e, ek, .RDX, .R10, ooff)
						add_r64_r64(e, .RAX, .RDX)
						emit_normalize_rax(e, ek)
						simd_lane_store(e, elem_size, .R10, ooff, .RAX)
					}
				}
			}
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}

	// Elementwise Add/Sub with matching layouts (same stripped type).
	part_size := 8 if is_f64 else 4
	if ek == .F16 {
		emit_f16_arith_mem(p, op, result_size, elem_size, .R8, .R9, .R10)
	} else if is_c32_elem {
		// Elementwise complex32 add/sub: widen both halves, one f32 op,
		// narrow once (the f32-width loop below would add the packed halves
		// as one f32).
		c32_l := alloc_temp(p, 8)
		c32_r := alloc_temp(p, 8)
		c32_d := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(c32_l), .R8)
		mov_m64_r64(e, .RBP, -i32(c32_r), .R9)
		mov_m64_r64(e, .RBP, -i32(c32_d), .R10)
		c32_ar := alloc_temp(p, 4)
		c32_ai := alloc_temp(p, 4)
		c32_br := alloc_temp(p, 4)
		c32_bi := alloc_temp(p, 4)
		c32_dst := alloc_temp(p, 4)
		for off := 0; off < result_size; off += 4 {
			emit_c32_widen_elem_slot(p, -i32(c32_l), i32(off), -i32(c32_ar), -i32(c32_ai))
			emit_c32_widen_elem_slot(p, -i32(c32_r), i32(off), -i32(c32_br), -i32(c32_bi))
			emit_c32_addsub_widened(p, op, -i32(c32_ar), -i32(c32_ai), -i32(c32_br), -i32(c32_bi), -i32(c32_dst))
			emit_c32_copy_to_slot(p, -i32(c32_dst), -i32(c32_d), i32(off))
		}
	} else if is_float_elem {
		for off := 0; off < result_size; off += elem_size {
			emit_load_complex_part(e, is_f64, .XMM0, .R8, i32(off))
			emit_load_complex_part(e, is_f64, .XMM1, .R9, i32(off))
			if is_f64 {
				#partial switch op {
				case .Add: addsd_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subsd_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
			} else {
				#partial switch op {
				case .Add: addss_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subss_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
			}
			emit_store_complex_part(e, is_f64, .R10, i32(off), .XMM0)
		}
	} else if is_cplx_elem {
		for off := 0; off < result_size; off += part_size {
			emit_load_complex_part(e, is_f64, .XMM0, .R8, i32(off))
			emit_load_complex_part(e, is_f64, .XMM1, .R9, i32(off))
			if is_f64 {
				#partial switch op {
				case .Add: addsd_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subsd_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
			} else {
				#partial switch op {
				case .Add: addss_xmm_xmm(e, .XMM0, .XMM1)
				case .Sub: subss_xmm_xmm(e, .XMM0, .XMM1)
				case:
				}
			}
			emit_store_complex_part(e, is_f64, .R10, i32(off), .XMM0)
		}
	} else {
		for off := 0; off < result_size; off += elem_size {
			simd_lane_load(e, ek, .RAX, .R8, i32(off))
			simd_lane_load(e, ek, .RCX, .R9, i32(off))
			#partial switch op {
			case .Add: add_r64_r64(e, .RAX, .RCX)
			case .Sub: sub_r64_r64(e, .RAX, .RCX)
			case:
			}
			emit_normalize_rax(e, ek)
			simd_lane_store(e, elem_size, .R10, i32(off), .RAX)
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

@(private)
emit_elem_move :: proc(e: ^Emitter, src: Reg, soff: i32, dst: Reg, doff: i32, size: int) {
	off := 0
	for off + 8 <= size {
		mov_r64_m64(e, .R8, src, soff + i32(off))
		mov_m64_r64(e, dst, doff + i32(off), .R8)
		off += 8
	}
	for off + 4 <= size {
		mov_r32_m32(e, .R8, src, soff + i32(off))
		mov_m32_r64(e, dst, doff + i32(off), .R8)
		off += 4
	}
	for off + 2 <= size {
		movzx_r64_m16(e, .R8, src, soff + i32(off))
		mov_m16_r64(e, dst, doff + i32(off), .R8)
		off += 2
	}
	for off < size {
		movzx_r32_m8(e, .R8, src, soff + i32(off))
		mov_m8_r64(e, dst, doff + i32(off), .R8)
		off += 1
	}
}

// dst = lhs * rhs for one matrix/array element. The f16<->f32 conversion
// helpers clobber the GPRs holding the buffer bases, so the bases are spilled
// and reloaded around each step.
@(private)
emit_elem_mul :: proc(p: ^Proc_Builder, elem: types.ID, lb: Reg, lo: i32, rb: Reg, ro: i32, db: Reg, doff: i32) {
	e := &p.m.e
	tt := &p.m.program.types
	base := strip_distinct_mat(tt, elem)
	ek := types.kind_of(tt, base)
	esize := types.size_of(tt, elem)
	l_s := alloc_temp(p, 8)
	r_s := alloc_temp(p, 8)
	d_s := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(l_s), lb)
	mov_m64_r64(e, .RBP, -i32(r_s), rb)
	mov_m64_r64(e, .RBP, -i32(d_s), db)
	#partial switch ek {
	case .F32, .F64:
		is64 := ek == .F64
		mov_r64_m64(e, .RAX, .RBP, -i32(l_s))
		emit_load_complex_part(e, is64, .XMM0, .RAX, lo)
		mov_r64_m64(e, .RAX, .RBP, -i32(r_s))
		emit_load_complex_part(e, is64, .XMM1, .RAX, ro)
		if is64 { mulsd_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
		mov_r64_m64(e, .RAX, .RBP, -i32(d_s))
		emit_store_complex_part(e, is64, .RAX, doff, .XMM0)
	case .F16:
		mov_r64_m64(e, .RAX, .RBP, -i32(l_s))
		movzx_r64_m16(e, .RAX, .RAX, lo)
		emit_f16_to_f32_bits_rax(p)
		movd_xmm_r32(e, .XMM0, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(r_s))
		movzx_r64_m16(e, .RAX, .RAX, ro)
		emit_f16_to_f32_bits_rax(p)
		movd_xmm_r32(e, .XMM1, .RAX)
		mulss_xmm_xmm(e, .XMM0, .XMM1)
		movd_r32_xmm(e, .RAX, .XMM0)
		emit_f32_to_f16_bits_rax(p)
		mov_r64_m64(e, .RCX, .RBP, -i32(d_s))
		mov_m16_r64(e, .RCX, doff, .RAX)
	case .Complex64, .Complex128:
		is128 := ek == .Complex128
		if !is128 && types.kind_of(tt, types.elem_of(tt, base)) == .F16 {
			// complex32 element multiply (hadamard/outer/array lanes):
			// scalar complex32 narrowing per product and sum.
			c32_ar := alloc_temp(p, 4)
			c32_ai := alloc_temp(p, 4)
			c32_br := alloc_temp(p, 4)
			c32_bi := alloc_temp(p, 4)
			c32_dst := alloc_temp(p, 4)
			emit_c32_widen_elem_slot(p, -i32(l_s), lo, -i32(c32_ar), -i32(c32_ai))
			emit_c32_widen_elem_slot(p, -i32(r_s), ro, -i32(c32_br), -i32(c32_bi))
			emit_c32_mul_widened(p, -i32(c32_ar), -i32(c32_ai), -i32(c32_br), -i32(c32_bi), -i32(c32_dst))
			emit_c32_copy_to_slot(p, -i32(c32_dst), -i32(d_s), doff)
		} else {
			part := 8 if is128 else 4
			mov_r64_m64(e, .R8, .RBP, -i32(l_s))
			mov_r64_m64(e, .R9, .RBP, -i32(r_s))
			emit_load_complex_part(e, is128, .XMM0, .R8, lo)
			emit_load_complex_part(e, is128, .XMM1, .R8, lo + i32(part))
			emit_load_complex_part(e, is128, .XMM2, .R9, ro)
			emit_load_complex_part(e, is128, .XMM3, .R9, ro + i32(part))
			// re = are*bre - aim*bim
			if is128 {
				movsd_xmm_xmm(e, .XMM4, .XMM0)
				movsd_xmm_xmm(e, .XMM5, .XMM1)
				mulsd_xmm_xmm(e, .XMM4, .XMM2)
				mulsd_xmm_xmm(e, .XMM5, .XMM3)
				subsd_xmm_xmm(e, .XMM4, .XMM5)
			} else {
				movss_xmm_xmm(e, .XMM4, .XMM0)
				movss_xmm_xmm(e, .XMM5, .XMM1)
				mulss_xmm_xmm(e, .XMM4, .XMM2)
				mulss_xmm_xmm(e, .XMM5, .XMM3)
				subss_xmm_xmm(e, .XMM4, .XMM5)
			}
			mov_r64_m64(e, .R10, .RBP, -i32(d_s))
			emit_store_complex_part(e, is128, .R10, doff, .XMM4)
			// im = are*bim + aim*bre
			if is128 {
				mulsd_xmm_xmm(e, .XMM0, .XMM3)
				mulsd_xmm_xmm(e, .XMM1, .XMM2)
				addsd_xmm_xmm(e, .XMM0, .XMM1)
			} else {
				mulss_xmm_xmm(e, .XMM0, .XMM3)
				mulss_xmm_xmm(e, .XMM1, .XMM2)
				addss_xmm_xmm(e, .XMM0, .XMM1)
			}
			emit_store_complex_part(e, is128, .R10, doff + i32(part), .XMM0)
		}
	case .Array, .Simd:
		einfo := types.info_of(tt, base)
		sub := einfo.elem
		ssz := types.size_of(tt, sub)
		lanes := einfo.array_len
		for k in 0 ..< lanes {
			mov_r64_m64(e, .R8, .RBP, -i32(l_s))
			mov_r64_m64(e, .R9, .RBP, -i32(r_s))
			mov_r64_m64(e, .R10, .RBP, -i32(d_s))
			emit_elem_mul(p, sub, .R8, lo + i32(k * ssz), .R9, ro + i32(k * ssz), .R10, doff + i32(k * ssz))
		}
	case:
		if types.is_integer_kind(ek) {
			mov_r64_m64(e, .R8, .RBP, -i32(l_s))
			mov_r64_m64(e, .R9, .RBP, -i32(r_s))
			simd_lane_load(e, ek, .RAX, .R8, lo)
			simd_lane_load(e, ek, .RCX, .R9, ro)
			imul_r64_r64(e, .RAX, .RCX)
			emit_normalize_rax(e, ek)
			mov_r64_m64(e, .R10, .RBP, -i32(d_s))
			simd_lane_store(e, esize if esize < 8 else 8, .R10, doff, .RAX)
		}
	}
}

@(private)
emit_matrix_transpose :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	src_t := strip_distinct_mat(tt, expr.left.type)
	emit_expr(p, expr.left)
	if types.kind_of(tt, src_t) == .Array {
		ainfo := types.info_of(tt, src_t)
		inner := strip_distinct_mat(tt, ainfo.elem)
		if types.kind_of(tt, inner) != .Array {
			return // rank-1 array: unchanged
		}
		iinfo := types.info_of(tt, inner)
		esize := types.size_of(tt, iinfo.elem)
		n := ainfo.array_len
		m := iinfo.array_len
		src_slot := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(src_slot), .RAX)
		dst_slot := alloc_temp(p, n * m * esize)
		for i in 0 ..< n {
			for j in 0 ..< m {
				mov_r64_m64(e, .R9, .RBP, -i32(src_slot))
				lea_r64_m64(e, .R10, .RBP, -i32(dst_slot))
				emit_elem_move(e, .R9, i32((i * m + j) * esize), .R10, i32((j * n + i) * esize), esize)
			}
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(dst_slot))
		return
	}
	sinfo := types.info_of(tt, src_t)
	dinfo := types.info_of(tt, strip_distinct_mat(tt, expr.type))
	esize := types.size_of(tt, sinfo.elem)
	src_slot := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(src_slot), .RAX)
	dst_slot := alloc_temp(p, types.size_of(tt, expr.type))
	for i in 0 ..< sinfo.mat_rows {
		for j in 0 ..< sinfo.mat_cols {
			mov_r64_m64(e, .R9, .RBP, -i32(src_slot))
			lea_r64_m64(e, .R10, .RBP, -i32(dst_slot))
			soff := mat_storage_off(sinfo, esize, i, j)
			doff := mat_storage_off(dinfo, esize, j, i)
			emit_elem_move(e, .R9, soff, .R10, doff, esize)
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(dst_slot))
}

@(private)
emit_hadamard_product :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	mt := strip_distinct_mat(tt, expr.type)
	info := types.info_of(tt, mt)
	esize := types.size_of(tt, info.elem)
	size := types.size_of(tt, mt)
	emit_expr(p, expr.left)
	l_base := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(l_base), .RAX)
	emit_expr(p, expr.right)
	r_base := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(r_base), .RAX)
	dst := alloc_temp(p, size)
	for off := 0; off < size; off += esize {
		// The f16 conversion helpers clobber r8/r9, so reload the bases.
		mov_r64_m64(e, .R8, .RBP, -i32(l_base))
		mov_r64_m64(e, .R9, .RBP, -i32(r_base))
		emit_elem_mul(p, info.elem, .R8, i32(off), .R9, i32(off), .RBP, -i32(dst) + i32(off))
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(dst))
}

@(private)
emit_matrix_outer :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	ainfo := types.info_of(tt, strip_distinct_mat(tt, expr.args[0].type))
	binfo := types.info_of(tt, strip_distinct_mat(tt, expr.args[1].type))
	info := types.info_of(tt, strip_distinct_mat(tt, expr.type))
	esize := types.size_of(tt, info.elem)
	emit_expr(p, expr.args[0])
	a_base := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(a_base), .RAX)
	emit_expr(p, expr.args[1])
	b_base := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(b_base), .RAX)
	dst := alloc_temp(p, types.size_of(tt, expr.type))
	for i in 0 ..< ainfo.array_len {
		for j in 0 ..< binfo.array_len {
			// The f16 conversion helpers clobber r8/r9, so reload the bases.
			mov_r64_m64(e, .R8, .RBP, -i32(a_base))
			mov_r64_m64(e, .R9, .RBP, -i32(b_base))
			doff := mat_storage_off(info, esize, i, j)
			emit_elem_mul(p, info.elem, .R8, i32(i * esize), .R9, i32(j * esize), .RBP, -i32(dst) + doff)
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(dst))
}

// snapshot_aggregate copies the aggregate at RAX into a fresh frame temp and
// returns the temp's offset. A binary operator's later operand may mutate the
// storage the earlier one named (a call writing a global), so the earlier
// value is read when it is evaluated, like the reference's SSA values.
@(private)
snapshot_aggregate :: proc(p: ^Proc_Builder, tid: types.ID) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	size := types.size_of(tt, tid)
	off := alloc_temp_aligned(p, size, types.align_of(tt, tid))
	emit_copy_bytes_to(e, size, .RBP, -i32(off))
	return off
}

emit_array_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	size := types.size_of(tt, expr.left.type)
	// Only the outermost vector operation may consume the destination hint:
	// a nested one (this array op is an operand of an enclosing op) must not
	// write the destination before the enclosing op has read it.
	saved_hint_ab := p.simd_dst_hint
	p.simd_dst_hint = 0
	emit_expr(p, expr.left)
	snap_ab := snapshot_aggregate(p, expr.left.type)
	emit_expr(p, expr.right)
	p.simd_dst_hint = saved_hint_ab
	mov_r64_r64(e, .R9, .RAX)
	lea_r64_m64(e, .R8, .RBP, -i32(snap_ab))
	temp_off := alloc_temp(p, size)
	lea_r64_m64(e, .R10, .RBP, -i32(temp_off))
	emit_array_arith_mem(p, expr.binary_op, expr.left.type, .R8, .R9, .R10)
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}


@(private)
emit_fused_mul_add :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	is_simd_fma := types.kind_of(tt, expr.type) == .Simd
	elem_fma := types.elem_of(tt, expr.type) if is_simd_fma else expr.type
	is64_fma := elem_fma == types.F64
	is16_fma := elem_fma == types.F16
	esz_fma := 8 if is64_fma else (2 if is16_fma else 4)
	lanes_fma := types.info_of(tt, expr.type).array_len if is_simd_fma else 1
	total_fma := types.size_of(tt, expr.type) if is_simd_fma else esz_fma
	operand_offs_fma := make([]int, 3)
	defer delete(operand_offs_fma)
	for arg_fma, ai_fma in expr.args {
		emit_expr(p, arg_fma)
		operand_offs_fma[ai_fma] = alloc_temp(p, total_fma)
		if is_simd_fma {
			emit_copy_bytes_to(e, total_fma, .RBP, -i32(operand_offs_fma[ai_fma]))
		} else if is16_fma {
			mov_m64_r64(e, .RBP, -i32(operand_offs_fma[ai_fma]), .RAX)
		} else if is64_fma {
			movsd_m64_xmm(e, .RBP, -i32(operand_offs_fma[ai_fma]), .XMM0)
		} else {
			movss_m32_xmm(e, .RBP, -i32(operand_offs_fma[ai_fma]), .XMM0)
		}
	}
	out_off_fma := alloc_temp(p, total_fma)
	for lane_fma in 0 ..< lanes_fma {
		off_fma := lane_fma * esz_fma
		for oi_fma in 0 ..< 3 {
			dst_xmm_fma := Xmm(u8(oi_fma))
			src_off_fma := operand_offs_fma[oi_fma]
			if is16_fma {
				movzx_r64_m16(e, .RAX, .RBP, -i32(src_off_fma) + i32(off_fma))
				emit_f16_to_f32_bits_rax(p)
				movd_xmm_r32(e, dst_xmm_fma, .RAX)
			} else if is64_fma {
				movsd_xmm_m64(e, dst_xmm_fma, .RBP, -i32(src_off_fma) + i32(off_fma))
			} else {
				movss_xmm_m32(e, dst_xmm_fma, .RBP, -i32(src_off_fma) + i32(off_fma))
			}
		}
		if is64_fma {
			vfmadd213sd_xmm(e, .XMM0, .XMM1, .XMM2)
		} else {
			vfmadd213ss_xmm(e, .XMM0, .XMM1, .XMM2)
		}
		if is16_fma {
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
			emit_store_int_reg_to_mem(e, .F16, .RBP, -i32(out_off_fma) + i32(off_fma), .RAX)
		} else if is64_fma {
			movsd_m64_xmm(e, .RBP, -i32(out_off_fma) + i32(off_fma), .XMM0)
		} else {
			movss_m32_xmm(e, .RBP, -i32(out_off_fma) + i32(off_fma), .XMM0)
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(out_off_fma))
	if is16_fma && !is_simd_fma {
		movzx_r64_m16(e, .RAX, .RAX, 0)
	}
}

@(private)
emit_simd_round :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	elem_r := types.elem_of(tt, expr.type)
	is64_r := elem_r == types.F64
	is16_r := elem_r == types.F16
	esz_r := 8 if is64_r else (2 if is16_r else 4)
	lanes_r := types.info_of(tt, expr.type).array_len
	emit_expr(p, expr.left)
	out_off := alloc_temp(p, types.size_of(tt, expr.type))
	emit_copy_bytes_to(e, types.size_of(tt, expr.type), .RBP, -i32(out_off))
	save_off := alloc_temp(p, 8)
	for lane_r in 0 ..< lanes_r {
		off_r := lane_r * esz_r
		lea_r64_m64(e, .RAX, .RBP, -i32(out_off) + i32(off_r))
		if is16_r {
			movzx_r64_m16(e, .RAX, .RAX, 0)
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
		} else if is64_r {
			movsd_xmm_m64(e, .XMM0, .RAX, 0)
			movq_r64_xmm(e, .RAX, .XMM0)
		} else {
			movss_xmm_m32(e, .XMM0, .RAX, 0)
			movd_r32_xmm(e, .RAX, .XMM0)
		}
		mov_m64_r64(e, .RBP, -i32(save_off), .RAX)
		if expr.or_index == 3 {
			if is64_r {
				cvtsd2si_r64_xmm(e, .RAX, .XMM0)
				cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
			} else {
				cvtss2si_r64_xmm(e, .RAX, .XMM0)
				cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
			}
		} else {
			if is64_r {
				cvttsd2si_r64_xmm(e, .RAX, .XMM0)
				cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
			} else {
				cvttss2si_r64_xmm(e, .RAX, .XMM0)
				cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
			}
			if expr.or_index == 1 || expr.or_index == 2 {
				mov_r64_m64(e, .RAX, .RBP, -i32(save_off))
				if is64_r {
					movq_xmm_r64(e, .XMM1, .RAX)
					mov_r64_imm64(e, .RAX, transmute(u64)f64(1.0))
					movq_xmm_r64(e, .XMM2, .RAX)
					ucomisd_xmm_xmm(e, .XMM1, .XMM0)
				} else {
					movd_xmm_r32(e, .XMM1, .RAX)
					mov_r32_imm32(e, .RAX, transmute(u32)f32(1.0))
					movd_xmm_r32(e, .XMM2, .RAX)
					ucomiss_xmm_xmm(e, .XMM1, .XMM0)
				}
				adj_label := new_label(p)
				done_label := new_label(p)
				emit_jcc(p, .B if expr.or_index == 1 else .A, adj_label)
				emit_jmp(p, done_label)
				bind_label(p, adj_label)
				if is64_r {
					if expr.or_index == 1 {
						subsd_xmm_xmm(e, .XMM0, .XMM2)
					} else {
						addsd_xmm_xmm(e, .XMM0, .XMM2)
					}
				} else {
					if expr.or_index == 1 {
						subss_xmm_xmm(e, .XMM0, .XMM2)
					} else {
						addss_xmm_xmm(e, .XMM0, .XMM2)
					}
				}
				bind_label(p, done_label)
			}
		}
		// Preserve the sign of a zero result (e.g. trunc(-0.5) == -0.0).
		sign_done := new_label(p)
		if is64_r {
			movq_r64_xmm(e, .RAX, .XMM0)
			mov_r64_r64(e, .RCX, .RAX)
			mov_r64_imm64(e, .RDX, 0x7fffffffffffffff)
			and_r64_r64(e, .RCX, .RDX)
		} else {
			movd_r32_xmm(e, .RAX, .XMM0)
			mov_r64_r64(e, .RCX, .RAX)
			mov_r64_imm64(e, .RDX, 0x7fffffff)
			and_r64_r64(e, .RCX, .RDX)
		}
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(p, .NE, sign_done)
		mov_r64_m64(e, .RAX, .RBP, -i32(save_off))
		if is64_r {
			mov_r64_imm64(e, .RDX, 0x8000000000000000)
			and_r64_r64(e, .RAX, .RDX)
			movq_xmm_r64(e, .XMM0, .RAX)
		} else {
			mov_r64_imm64(e, .RDX, 0x80000000)
			and_r64_r64(e, .RAX, .RDX)
			movd_xmm_r32(e, .XMM0, .RAX)
		}
		bind_label(p, sign_done)
		if is16_r {
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
			lea_r64_m64(e, .RCX, .RBP, -i32(out_off) + i32(off_r))
			emit_store_int_reg_to_mem(e, .F16, .RCX, 0, .RAX)
		} else {
			lea_r64_m64(e, .RAX, .RBP, -i32(out_off) + i32(off_r))
			if is64_r {
				movsd_m64_xmm(e, .RAX, 0, .XMM0)
			} else {
				movss_m32_xmm(e, .RAX, 0, .XMM0)
			}
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(out_off))
}

@(private)
// Approximate reciprocal (and reciprocal square root) of a SIMD vector. The
// hardware approximations are what the reference emits; the exact 1/x and
// 1/sqrt(x) per lane are within the documented tolerance and need no
// target-specific instruction.
emit_simd_approx_recip :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	elem := types.elem_of(tt, expr.type)
	elem_kind := types.kind_of(tt, elem)
	elem_size := types.size_of(tt, elem)
	size := types.size_of(tt, expr.type)
	do_sqrt := expr.kind == .Simd_Approx_Recip_Sqrt
	emit_expr(p, expr.left)
	out_off := alloc_temp(p, size)
	emit_copy_bytes_to(e, size, .RBP, -i32(out_off))
	for k in 0 ..< size / elem_size {
		off := k * elem_size
		lea_r64_m64(e, .RAX, .RBP, -i32(out_off) + i32(off))
		if elem_kind == .F64 {
			movsd_xmm_m64(e, .XMM0, .RAX, 0)
			if do_sqrt { sqrtsd_xmm_xmm(e, .XMM0, .XMM0) }
			mov_r64_imm64(e, .RAX, transmute(u64)f64(1.0))
			movq_xmm_r64(e, .XMM1, .RAX)
			divsd_xmm_xmm(e, .XMM1, .XMM0)
			movq_r64_xmm(e, .RAX, .XMM1)
			mov_m64_r64(e, .RBP, -i32(out_off - off), .RAX)
		} else {
			movss_xmm_m32(e, .XMM0, .RAX, 0)
			if do_sqrt { sqrtss_xmm_xmm(e, .XMM0, .XMM0) }
			mov_r32_imm32(e, .RAX, transmute(u32)f32(1.0))
			movd_xmm_r32(e, .XMM1, .RAX)
			divss_xmm_xmm(e, .XMM1, .XMM0)
			movd_r32_xmm(e, .RAX, .XMM1)
			mov_m32_r64(e, .RBP, -i32(out_off - off), .RAX)
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(out_off))
}

@(private)
// Pairwise add/sub of two SIMD vectors: the concatenated lane sequence is
// reduced in adjacent pairs (a0 op a1, a2 op a3, ..., b0 op b1, ...), the
// same shuffle-then-op lowering the reference uses.
emit_simd_pairwise :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	elem := types.elem_of(tt, expr.type)
	elem_kind := types.kind_of(tt, elem)
	elem_size := types.size_of(tt, elem)
	size := types.size_of(tt, expr.type)
	lanes := types.info_of(tt, expr.type).array_len
	half := lanes / 2
	emit_expr(p, expr.left)
	l_off := alloc_temp(p, size)
	emit_copy_bytes_to(e, size, .RBP, -i32(l_off))
	emit_expr(p, expr.right)
	r_off := alloc_temp(p, size)
	lea_r64_m64(e, .RCX, .RBP, -i32(r_off))
	emit_copy_bytes(e, size)
	x_off := alloc_temp(p, size)
	y_off := alloc_temp(p, size)
	// 8-byte lane reads of 4-byte lanes may touch the bytes after a temp.
	_ = alloc_temp(p, 16)
	for i in 0 ..< lanes {
		src_off := l_off if i < half else r_off
		k := i if i < half else i - half
		simd_lane_load(e, elem_kind, .RCX, .RBP, -i32(src_off) + i32(2*k*elem_size))
		simd_lane_store(e, elem_size, .RBP, -i32(x_off) + i32(i*elem_size), .RCX)
		simd_lane_load(e, elem_kind, .RCX, .RBP, -i32(src_off) + i32((2*k+1)*elem_size))
		simd_lane_store(e, elem_size, .RBP, -i32(y_off) + i32(i*elem_size), .RCX)
	}
	lea_r64_m64(e, .R8, .RBP, -i32(x_off))
	lea_r64_m64(e, .R9, .RBP, -i32(y_off))
	lea_r64_m64(e, .R10, .RBP, -i32(x_off))
	emit_simd_arith_mem(p, .Add if expr.or_index == 0 else .Sub, expr.type, .R8, .R9, .R10)
	lea_r64_m64(e, .RAX, .RBP, -i32(x_off))
}

emit_simd_permute :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	info_p := types.info_of(tt, expr.type)
	elem_size_p := types.size_of(tt, info_p.elem)
	src_temps := make([]int, len(expr.args))
	defer delete(src_temps)
	src_lanes := types.info_of(tt, expr.args[0].type).array_len
	// One 128-bit dword shuffle whose lanes all come from one source:
	// pshufd does it in one instruction instead of a per-lane copy.
	if len(expr.indices) >= 4 && info_p.array_len == 4 && elem_size_p == 4 && src_lanes == 4 {
		slot0 := expr.indices[0] / src_lanes
		imm := u8(0)
		ok_p := slot0 >= 0 && slot0 < len(expr.args)
		for lane_p in 0 ..< 4 {
			idx_p := expr.indices[lane_p]
			if idx_p < 0 || idx_p / src_lanes != slot0 {
				ok_p = false
				break
			}
			imm |= u8(idx_p % src_lanes) << (2 * u8(lane_p))
		}
		if ok_p {
			out_off_p := alloc_temp(p, 16)
			emit_expr(p, expr.args[slot0])
			movups_xmm_m128(e, .XMM0, .RAX, 0)
			pshufd_xmm_xmm_imm(e, .XMM0, .XMM0, imm)
			movups_m128_xmm(e, .RBP, -i32(out_off_p), .XMM0)
			lea_r64_m64(e, .RAX, .RBP, -i32(out_off_p))
			return
		}
	}
	for src_p, si_p in expr.args {
		src_temps[si_p] = alloc_temp(p, types.size_of(tt, src_p.type))
		emit_expr(p, src_p)
		mov_r64_r64(e, .R10, .RAX)
		emit_copy_bytes_to(e, types.size_of(tt, src_p.type), .RBP, -i32(src_temps[si_p]))
		mov_r64_r64(e, .RAX, .R10)
	}
	out_off := alloc_temp(p, types.size_of(tt, expr.type))
	emit_zero_bytes_at_rbp(p, -i32(out_off), types.size_of(tt, expr.type))
	for lane_p in 0 ..< info_p.array_len {
		idx_p := expr.indices[lane_p] if lane_p < len(expr.indices) else -1
		if idx_p < 0 { continue }
		slot_p := idx_p / src_lanes
		inner_p := idx_p % src_lanes
		emit_copy_rbp_to_rbp(e, -i32(src_temps[slot_p]) + i32(inner_p * elem_size_p), -i32(out_off) + i32(lane_p * elem_size_p), elem_size_p)
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(out_off))
}

// emit_f16_simd_lane loads lane `off` of the f16 vector whose base address is
// in the stack slot at `base_slot` and widens it to f32 bits in `xmm`. The
// f16->f32 helper clobbers r8-r11, so the vector base is kept in a stack slot
// instead of a register while it runs.
@(private)
emit_f16_simd_lane :: proc(p: ^Proc_Builder, xmm: Xmm, base_slot: int, off: i32) {
	e := &p.m.e
	mov_r64_m64(e, .RAX, .RBP, -i32(base_slot))
	movzx_r64_m16(e, .RAX, .RAX, off)
	emit_f16_to_f32_bits_rax(p)
	movd_xmm_r32(e, xmm, .RAX)
}

@(private)
emit_simd_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	elem := types.elem_of(tt, expr.left.type)
	elem_kind := types.kind_of(tt, elem)
	size := types.size_of(tt, expr.left.type)
	// Only the outermost vector operation may consume the destination hint:
	// a nested one could write the destination before the outer operation
	// has read it as an operand.
	saved_hint := p.simd_dst_hint
	p.simd_dst_hint = 0
	emit_expr(p, expr.left)
	// The right operand may mutate the left's storage: snapshot the left
	// value as it is now.
	snap_sb := snapshot_aggregate(p, expr.left.type)
	emit_expr(p, expr.right)
	mov_r64_r64(e, .R9, .RAX)
	lea_r64_m64(e, .R8, .RBP, -i32(snap_sb))
	p.simd_dst_hint = saved_hint
	if (expr.binary_op == .Eq || expr.binary_op == .Ne || expr.binary_op == .Lt || expr.binary_op == .Le || expr.binary_op == .Gt || expr.binary_op == .Ge) && types.kind_of(tt, expr.type) == .Simd {
		elem_size := types.size_of(tt, elem)
		out_off := alloc_temp(p, size)
		// f16 lanes widen to f32 for the compare; the conversion clobbers
		// r8/r9, so the operand bases move to stack slots first.
		left_slot, right_slot: int
		if elem_kind == .F16 {
			left_slot = alloc_temp(p, 8)
			right_slot = alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(left_slot), .R8)
			mov_m64_r64(e, .RBP, -i32(right_slot), .R9)
		}
		for off := 0; off < size; off += elem_size {
			if elem_kind == .F32 || elem_kind == .F64 || elem_kind == .F16 {
				is64 := elem_kind == .F64
				if elem_kind == .F16 {
					emit_f16_simd_lane(p, .XMM0, left_slot, i32(off))
					emit_f16_simd_lane(p, .XMM1, right_slot, i32(off))
				} else {
					emit_load_complex_part(e, is64, .XMM0, .R8, i32(off))
					emit_load_complex_part(e, is64, .XMM1, .R9, i32(off))
				}
				if is64 { ucomisd_xmm_xmm(e, .XMM0, .XMM1) } else { ucomiss_xmm_xmm(e, .XMM0, .XMM1) }
				true_l := new_label(p)
				false_l := new_label(p)
				done_l := new_label(p)
				#partial switch expr.binary_op {
				case .Eq:
					emit_jcc(p, .P, false_l)
					emit_jcc(p, .NE, false_l)
					emit_jmp(p, true_l)
				case .Ne:
					emit_jcc(p, .P, true_l)
					emit_jcc(p, .NE, true_l)
					emit_jmp(p, false_l)
				case .Lt:
					emit_jcc(p, .P, false_l)
					emit_jcc(p, .B, true_l)
					emit_jmp(p, false_l)
				case .Le:
					emit_jcc(p, .P, false_l)
					emit_jcc(p, .BE, true_l)
					emit_jmp(p, false_l)
				case .Gt:
					emit_jcc(p, .P, false_l)
					emit_jcc(p, .A, true_l)
					emit_jmp(p, false_l)
				case .Ge:
					emit_jcc(p, .P, false_l)
					emit_jcc(p, .AE, true_l)
					emit_jmp(p, false_l)
				case:
				}
				bind_label(p, false_l)
				xor_r32_r32(e, .RAX, .RAX)
				emit_jmp(p, done_l)
				bind_label(p, true_l)
				mov_r64_imm64(e, .RAX, ~u64(0))
				bind_label(p, done_l)
			} else {
				simd_lane_load(e, elem_kind, .RAX, .R8, i32(off))
				simd_lane_load(e, elem_kind, .RCX, .R9, i32(off))
				if is_signed_int_kind(elem_kind) {
					#partial switch elem_kind {
					case .I8:
						movsx_r64_r8(e, .RAX, .RAX)
						movsx_r64_r8(e, .RCX, .RCX)
					case .I16:
						movsx_r64_r16(e, .RAX, .RAX)
						movsx_r64_r16(e, .RCX, .RCX)
					case .I32:
						movsxd_r64_r32(e, .RAX, .RAX)
						movsxd_r64_r32(e, .RCX, .RCX)
					}
				}
				cmp_r64_r64(e, .RAX, .RCX)
				signed := is_signed_int_kind(elem_kind)
				cond: Condition
				#partial switch expr.binary_op {
				case .Eq: cond = .E
				case .Ne: cond = .NE
				case .Lt: cond = .L if signed else .B
				case .Le: cond = .LE if signed else .BE
				case .Gt: cond = .G if signed else .A
				case .Ge: cond = .GE if signed else .AE
				}
				emit_bool_from_flags(e, cond)
				neg_r64(e, .RAX)
			}
			simd_lane_store(e, elem_size, .RBP, -i32(out_off) + i32(off), .RAX)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(out_off))
		return
	}
	if expr.binary_op == .Eq || expr.binary_op == .Ne {
		elem_size := types.size_of(tt, elem)
		not_equal := new_label(p)
		end_label := new_label(p)
		// See the mask path above: f16 lanes widen to f32 and the conversion
		// clobbers r8/r9, so the bases live in stack slots.
		left_slot, right_slot: int
		if elem_kind == .F16 {
			left_slot = alloc_temp(p, 8)
			right_slot = alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(left_slot), .R8)
			mov_m64_r64(e, .RBP, -i32(right_slot), .R9)
		}
		for off := 0; off < size; off += elem_size {
			if elem_kind == .F32 || elem_kind == .F64 || elem_kind == .F16 {
				is64 := elem_kind == .F64
				if elem_kind == .F16 {
					emit_f16_simd_lane(p, .XMM0, left_slot, i32(off))
					emit_f16_simd_lane(p, .XMM1, right_slot, i32(off))
				} else {
					emit_load_complex_part(e, is64, .XMM0, .R8, i32(off))
					emit_load_complex_part(e, is64, .XMM1, .R9, i32(off))
				}
				if is64 { ucomisd_xmm_xmm(e, .XMM0, .XMM1) } else { ucomiss_xmm_xmm(e, .XMM0, .XMM1) }
				emit_jcc(p, .NE, not_equal)
				emit_jcc(p, .P, not_equal)
			} else {
				simd_lane_load(e, elem_kind, .RAX, .R8, i32(off))
				simd_lane_load(e, elem_kind, .RCX, .R9, i32(off))
				cmp_r64_r64(e, .RAX, .RCX)
				emit_jcc(p, .NE, not_equal)
			}
		}
		mov_r32_imm32(e, .RAX, 1 if expr.binary_op == .Eq else 0)
		emit_jmp(p, end_label)
		bind_label(p, not_equal)
		mov_r32_imm32(e, .RAX, 0 if expr.binary_op == .Eq else 1)
		bind_label(p, end_label)
		return
	}
	if expr.binary_op == .Shl || expr.binary_op == .Shr {
		// Shift counts may be a scalar (simd_shr(v, 32)) held in R9 as a
		// value, or a vector of counts addressed by R9. Dereferencing a
		// scalar count as an address segfaults, so handle both here.
		right_is_simd := types.is_simd(tt, expr.right.type)
		right_elem_kind := types.kind_of(tt, types.elem_of(tt, expr.right.type)) if right_is_simd else elem_kind
		right_esize_sh := types.size_of(tt, types.elem_of(tt, expr.right.type)) if right_is_simd else 0
		if !right_is_simd {
			// A float scalar count is used as its raw bit pattern, exactly like
			// a float vector count lane: the value lives in XMM0, so move the
			// bits into R9 (where an integer count already is).
			#partial switch types.kind_of(tt, expr.right.type) {
			case .F32: movd_r32_xmm(e, .R9, .XMM0)
			case .F64: movq_r64_xmm(e, .R9, .XMM0)
			case:
			}
		}
		elem_size_sh := types.size_of(tt, elem)
		use_hint_sh := p.simd_dst_hint != 0 && !p.simd_dst_used && p.simd_dst_size == size
		shift_temp := use_hint_sh ? p.simd_dst_hint : alloc_temp(p, size)
		if use_hint_sh {
			p.simd_dst_used = true
		}
		// Uniform-count fast path: for one 128-bit vector of dword lanes the
		// packed shift does every lane at once. It is exact only for counts
		// 0..31 (the scalar path masks the count by the hardware's 63), so the
		// count is checked first; with a vector count every lane must agree.
		uniform_fast := size == 16 && elem_size_sh == 4 && is_int_scalar_kind(elem_kind) && (!right_is_simd || right_esize_sh == 4)
		slow_l := new_label(p)
		done_l := new_label(p)
		if uniform_fast {
			if right_is_simd {
				movups_xmm_m128(e, .XMM1, .R9, 0)
				pshufd_xmm_xmm_imm(e, .XMM2, .XMM1, 0)
				pcmpeqd_xmm_xmm(e, .XMM2, .XMM1)
				pmovmskb_r32_xmm(e, .RAX, .XMM2)
				cmp_r64_imm32(e, .RAX, 0xffff)
				emit_jcc(p, .NE, slow_l)
				movd_r32_xmm(e, .RAX, .XMM1)
				cmp_r64_imm32(e, .RAX, 31)
				emit_jcc(p, .A, slow_l)
				// The packed shift takes its count from the low 64 bits, so
				// the count has to be one dword with the rest zero, not a
				// broadcast vector.
				movd_xmm_r32(e, .XMM1, .RAX)
			} else {
				mov_r64_r64(e, .RCX, .R9)
				cmp_r64_imm32(e, .RCX, 31)
				emit_jcc(p, .A, slow_l)
				movd_xmm_r32(e, .XMM1, .RCX)
			}
			movups_xmm_m128(e, .XMM0, .R8, 0)
			if expr.binary_op == .Shl {
				pslld_xmm_xmm(e, .XMM0, .XMM1)
			} else if is_signed_int_kind(elem_kind) {
				psrad_xmm_xmm(e, .XMM0, .XMM1)
			} else {
				psrld_xmm_xmm(e, .XMM0, .XMM1)
			}
			movups_m128_xmm(e, .RBP, -i32(shift_temp), .XMM0)
			emit_jmp(p, done_l)
			bind_label(p, slow_l)
		}
		for off_sh := 0; off_sh < size; off_sh += elem_size_sh {
			simd_lane_load(e, elem_kind, .RAX, .R8, i32(off_sh))
			if right_is_simd {
				simd_lane_load(e, right_elem_kind, .RCX, .R9, i32((off_sh / elem_size_sh) * right_esize_sh))
			} else {
				mov_r64_r64(e, .RCX, .R9)
			}
			if expr.binary_op == .Shl {
				shl_r64_cl(e, .RAX)
			} else if is_signed_int_kind(elem_kind) {
				#partial switch elem_kind {
				case .I8:
					movsx_r64_r8(e, .RAX, .RAX)
				case .I16:
					movsx_r64_r16(e, .RAX, .RAX)
				case .I32:
					movsxd_r64_r32(e, .RAX, .RAX)
				}
				sar_r64_cl(e, .RAX)
			} else {
				shr_r64_cl(e, .RAX)
			}
			if is_int_scalar_kind(elem_kind) { emit_normalize_rax(e, elem_kind) }
			simd_lane_store(e, elem_size_sh, .RBP, -i32(shift_temp) + i32(off_sh), .RAX)
		}
		if uniform_fast {
			bind_label(p, done_l)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(shift_temp))
		return
	}
	use_hint := p.simd_dst_hint != 0 && !p.simd_dst_used && p.simd_dst_size == size
	if use_hint {
		p.simd_dst_used = true
		lea_r64_m64(e, .R10, .RBP, -i32(p.simd_dst_hint))
		emit_simd_arith_mem(p, expr.binary_op, expr.left.type, .R8, .R9, .R10)
		lea_r64_m64(e, .RAX, .RBP, -i32(p.simd_dst_hint))
		return
	}
	temp_off := alloc_temp(p, size)
	lea_r64_m64(e, .R10, .RBP, -i32(temp_off))
	emit_simd_arith_mem(p, expr.binary_op, expr.left.type, .R8, .R9, .R10)
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

@(private)
quat_part_load :: proc(p: ^Proc_Builder, base: Reg, off: i32, elem_kind: types.Kind) {
	e := &p.m.e
	if elem_kind == .F16 {
		movzx_r64_m16(e, .RAX, base, off)
		emit_f16_to_f32_bits_rax(p)
		movd_xmm_r32(e, .XMM0, .RAX)
	} else if elem_kind == .F64 {
		emit_load_complex_part(e, true, .XMM0, base, off)
	} else {
		emit_load_complex_part(e, false, .XMM0, base, off)
	}
}

@(private)
quat_part_store :: proc(p: ^Proc_Builder, base: Reg, off: i32, elem_kind: types.Kind) {
	e := &p.m.e
	if elem_kind == .F16 {
		// The f32->f16 conversion clobbers most GPRs, including any register
		// the caller passes as the base, so stash the base first.
		base_slot := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(base_slot), base)
		movd_r32_xmm(e, .RAX, .XMM0)
		emit_f32_to_f16_bits_rax(p)
		mov_r64_m64(e, .RCX, .RBP, -i32(base_slot))
		mov_m16_r64(e, .RCX, off, .RAX)
	} else if elem_kind == .F64 {
		emit_store_complex_part(e, true, base, off, .XMM0)
	} else {
		emit_store_complex_part(e, false, base, off, .XMM0)
	}
}

@(private)
quat_move_xmm0_to :: proc(e: ^Emitter, dst: Xmm) {
	movq_r64_xmm(e, .RAX, .XMM0)
	movq_xmm_r64(e, dst, .RAX)
}

@(private)
quat_move_xmm :: proc(e: ^Emitter, src: Xmm, dst: Xmm) {
	movq_r64_xmm(e, .RAX, src)
	movq_xmm_r64(e, dst, .RAX)
}

@(private)
emit_quaternion_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	qtype := strip_distinct_mat(tt, expr.left.type)
	if !types.is_quaternion(tt, qtype) {
		qtype = strip_distinct_mat(tt, expr.right.type)
	}
	elem_t := types.elem_of(tt, qtype)
	elem_kind := types.kind_of(tt, elem_t)
	comp_size := types.size_of(tt, elem_t)
	is64 := elem_kind == .F64
	op := expr.binary_op
	left_is_quat := types.is_quaternion(tt, strip_distinct_mat(tt, expr.left.type))
	right_is_quat := types.is_quaternion(tt, strip_distinct_mat(tt, expr.right.type))
	scalar_slot := 0
	if !left_is_quat {
		scalar_slot = alloc_temp(p, 8)
		emit_expr(p, expr.left)
		emit_store_value_at_rbp(p, expr.left.type, -i32(scalar_slot))
		emit_expr(p, expr.right)
		mov_r64_r64(e, .R9, .RAX)
	} else {
		emit_expr(p, expr.left)
		push_rax(p)
		if right_is_quat {
			emit_expr(p, expr.right)
			mov_r64_r64(e, .R9, .RAX)
		} else {
			scalar_slot = alloc_temp(p, 8)
			emit_expr(p, expr.right)
			emit_store_value_at_rbp(p, expr.right.type, -i32(scalar_slot))
			lea_r64_m64(e, .R9, .RBP, -i32(scalar_slot))
		}
		pop_reg(p, .R8)
	}
	temp_off := alloc_temp(p, types.size_of(tt, expr.type))
	emit_zero_bytes_at_rbp(p, -i32(temp_off), types.size_of(tt, expr.type))
	lea_r64_m64(e, .R10, .RBP, -i32(temp_off))
	// The f16 conversion helpers clobber R8-R11, so keep every base that is
	// live across a quat_part_load/quat_part_store in a stack slot instead.
	lbase_slot := alloc_temp(p, 8)
	rbase_slot := alloc_temp(p, 8)
	dst_slot := alloc_temp(p, 8)
	if left_is_quat { mov_m64_r64(e, .RBP, -i32(lbase_slot), .R8) }
	if right_is_quat { mov_m64_r64(e, .RBP, -i32(rbase_slot), .R9) }
	mov_m64_r64(e, .RBP, -i32(dst_slot), .R10)
	at := make([]int, 4)
	bt := make([]int, 4)
	for ti in 0 ..< 4 {
		at[ti] = alloc_temp(p, 8)
		bt[ti] = alloc_temp(p, 8)
	}
	slot_of :: proc(logical: int) -> int {
		return 3 if logical == 0 else logical - 1
	}
	for logical in 0 ..< 4 {
		sl := slot_of(logical)
		if left_is_quat {
			if elem_kind == .F16 { mov_r64_m64(e, .R8, .RBP, -i32(lbase_slot)) }
			quat_part_load(p, .R8, i32(sl * comp_size), elem_kind)
		} else if logical == 0 {
			quat_part_load(p, .RBP, -i32(scalar_slot), elem_kind)
		} else {
			xor_r32_r32(e, .RAX, .RAX)
			movd_xmm_r32(e, .XMM0, .RAX)
		}
		quat_part_store(p, .RBP, -i32(at[logical]), elem_kind)
		if right_is_quat {
			if elem_kind == .F16 { mov_r64_m64(e, .R9, .RBP, -i32(rbase_slot)) }
			quat_part_load(p, .R9, i32(sl * comp_size), elem_kind)
		} else if logical == 0 {
			quat_part_load(p, .RBP, -i32(scalar_slot), elem_kind)
		} else {
			xor_r32_r32(e, .RAX, .RAX)
			movd_xmm_r32(e, .XMM0, .RAX)
		}
		quat_part_store(p, .RBP, -i32(bt[logical]), elem_kind)
	}
	if op == .Quo {
		norm_t := alloc_temp(p, 8)
		xor_r32_r32(e, .RAX, .RAX)
		movd_xmm_r32(e, .XMM0, .RAX)
		quat_part_store(p, .RBP, -i32(norm_t), elem_kind)
		for logical in 0 ..< 4 {
			quat_part_load(p, .RBP, -i32(bt[logical]), elem_kind)
			quat_move_xmm0_to(e, .XMM1)
			quat_part_load(p, .RBP, -i32(bt[logical]), elem_kind)
			if is64 { mulsd_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
			quat_move_xmm0_to(e, .XMM2)
			quat_part_load(p, .RBP, -i32(norm_t), elem_kind)
			quat_move_xmm0_to(e, .XMM1)
			if is64 { addsd_xmm_xmm(e, .XMM1, .XMM2) } else { addss_xmm_xmm(e, .XMM1, .XMM2) }
			movq_r64_xmm(e, .RAX, .XMM1)
			movq_xmm_r64(e, .XMM0, .RAX)
			quat_part_store(p, .RBP, -i32(norm_t), elem_kind)
		}
		for logical in 0 ..< 4 {
			quat_part_load(p, .RBP, -i32(bt[logical]), elem_kind)
			if logical > 0 {
				if is64 {
					movq_r64_xmm(e, .RAX, .XMM0)
					mov_r64_imm64(e, .RCX, 0x8000000000000000)
					xor_r64_r64(e, .RAX, .RCX)
					movq_xmm_r64(e, .XMM0, .RAX)
				} else {
					movd_r32_xmm(e, .RAX, .XMM0)
					mov_r32_imm32(e, .RCX, 0x80000000)
					xor_r64_r64(e, .RAX, .RCX)
					movd_xmm_r32(e, .XMM0, .RAX)
				}
			}
			quat_move_xmm0_to(e, .XMM1)
			quat_part_load(p, .RBP, -i32(norm_t), elem_kind)
			if is64 { divsd_xmm_xmm(e, .XMM1, .XMM0) } else { divss_xmm_xmm(e, .XMM1, .XMM0) }
			movq_r64_xmm(e, .RAX, .XMM1)
			movq_xmm_r64(e, .XMM0, .RAX)
			quat_part_store(p, .RBP, -i32(bt[logical]), elem_kind)
		}
		op = .Mul
	}
	if op == .Add || op == .Sub {
		for logical in 0 ..< 4 {
			quat_part_load(p, .RBP, -i32(at[logical]), elem_kind)
			quat_move_xmm0_to(e, .XMM1)
			quat_part_load(p, .RBP, -i32(bt[logical]), elem_kind)
			if is64 {
				if op == .Add { addsd_xmm_xmm(e, .XMM1, .XMM0) } else { subsd_xmm_xmm(e, .XMM1, .XMM0) }
			} else {
				if op == .Add { addss_xmm_xmm(e, .XMM1, .XMM0) } else { subss_xmm_xmm(e, .XMM1, .XMM0) }
			}
			movq_r64_xmm(e, .RAX, .XMM1)
			movq_xmm_r64(e, .XMM0, .RAX)
			mov_r64_m64(e, .R10, .RBP, -i32(dst_slot))
			quat_part_store(p, .R10, i32(slot_of(logical) * comp_size), elem_kind)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}
	terms_w := [4][2]int{{0, 0}, {1, 1}, {2, 2}, {3, 3}}
	signs_w := [4]int{1, -1, -1, -1}
	terms_x := [4][2]int{{0, 1}, {1, 0}, {2, 3}, {3, 2}}
	signs_x := [4]int{1, 1, 1, -1}
	terms_y := [4][2]int{{0, 2}, {1, 3}, {2, 0}, {3, 1}}
	signs_y := [4]int{1, -1, 1, 1}
	terms_z := [4][2]int{{0, 3}, {1, 2}, {2, 1}, {3, 0}}
	signs_z := [4]int{1, 1, -1, 1}
	for logical in 0 ..< 4 {
		terms: [4][2]int
		signs: [4]int
		if logical == 0 { terms = terms_w; signs = signs_w } else if logical == 1 { terms = terms_x; signs = signs_x } else if logical == 2 { terms = terms_y; signs = signs_y } else { terms = terms_z; signs = signs_z }
		acc_t := alloc_temp(p, 8)
		xor_r32_r32(e, .RAX, .RAX)
		movd_xmm_r32(e, .XMM0, .RAX)
		quat_part_store(p, .RBP, -i32(acc_t), elem_kind)
		for ti in 0 ..< 4 {
			quat_part_load(p, .RBP, -i32(at[terms[ti][0]]), elem_kind)
			quat_move_xmm0_to(e, .XMM1)
			quat_part_load(p, .RBP, -i32(bt[terms[ti][1]]), elem_kind)
			if is64 { mulsd_xmm_xmm(e, .XMM1, .XMM0) } else { mulss_xmm_xmm(e, .XMM1, .XMM0) }
			quat_move_xmm(e, .XMM1, .XMM2)
			quat_part_load(p, .RBP, -i32(acc_t), elem_kind)
			quat_move_xmm0_to(e, .XMM1)
			if signs[ti] < 0 {
				if is64 { subsd_xmm_xmm(e, .XMM1, .XMM2) } else { subss_xmm_xmm(e, .XMM1, .XMM2) }
			} else {
				if is64 { addsd_xmm_xmm(e, .XMM1, .XMM2) } else { addss_xmm_xmm(e, .XMM1, .XMM2) }
			}
			movq_r64_xmm(e, .RAX, .XMM1)
			movq_xmm_r64(e, .XMM0, .RAX)
			quat_part_store(p, .RBP, -i32(acc_t), elem_kind)
		}
		quat_part_load(p, .RBP, -i32(acc_t), elem_kind)
		mov_r64_m64(e, .R10, .RBP, -i32(dst_slot))
		quat_part_store(p, .R10, i32(slot_of(logical) * comp_size), elem_kind)
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

// One complex32 multiply product: f32 operands at a_disp/b_disp (RBP-relative
// widened parts), f32 multiply, narrowed to f16 bits stored at dst_disp.
// Mirrors one SSA complex_component_op .FMul step in lower_complex32_binary.
@(private)
emit_complex32_product_narrowed :: proc(p: ^Proc_Builder, a_disp, b_disp, dst_disp: i32) {
	e := &p.m.e
	movss_xmm_m32(e, .XMM0, .RBP, a_disp)
	movss_xmm_m32(e, .XMM1, .RBP, b_disp)
	emit_complex_arith(e, .Mul, false, .XMM0, .XMM1)
	movd_r32_xmm(e, .RAX, .XMM0)
	emit_f32_to_f16_bits_rax(p)
	mov_m16_r64(e, .RBP, dst_disp, .RAX)
}
// emit_complex32_div_scaled emits the oracle's complex32 division
// (base:runtime quo_complex32, M8.167) on the widened f32 parts in the
// ltmp/rtmp frame temps: (nr, ni) / (mr, mi) at f32 precision, the
// result pair (un-narrowed) to res_tmp. The branch is the runtime
// proc's abs(mr) >= abs(mi) (unordered falls to the second arm, which
// ucomiss reports as below); each arm keeps the source expression's
// left operand in the destination register, like the naive sequence
// it replaces. scratch_tmp holds ratio at +0 and denom at +4.
@(private)
emit_complex32_div_scaled :: proc(p: ^Proc_Builder, ltmp, rtmp, scratch_tmp, res_tmp: int) {
	e := &p.m.e
	else_l := new_label(p)
	done_l := new_label(p)
	movss_xmm_m32(e, .XMM4, .RBP, -i32(rtmp))
	movd_r32_xmm(e, .R8, .XMM4)
	and_r64_imm32(e, .R8, 0x7fffffff)
	movd_xmm_r32(e, .XMM4, .R8)
	movss_xmm_m32(e, .XMM5, .RBP, -i32(rtmp) + 4)
	movd_r32_xmm(e, .R8, .XMM5)
	and_r64_imm32(e, .R8, 0x7fffffff)
	movd_xmm_r32(e, .XMM5, .R8)
	ucomiss_xmm_xmm(e, .XMM4, .XMM5)
	emit_jcc(p, .B, else_l)
	// ratio = mi/mr; denom = mr + ratio*mi
	movss_xmm_m32(e, .XMM0, .RBP, -i32(rtmp) + 4)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(rtmp))
	divss_xmm_xmm(e, .XMM0, .XMM1)
	movss_m32_xmm(e, .RBP, -i32(scratch_tmp), .XMM0)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(scratch_tmp))
	movss_xmm_m32(e, .XMM2, .RBP, -i32(rtmp) + 4)
	mulss_xmm_xmm(e, .XMM1, .XMM2)
	movss_xmm_m32(e, .XMM0, .RBP, -i32(rtmp))
	addss_xmm_xmm(e, .XMM0, .XMM1)
	movss_m32_xmm(e, .RBP, -i32(scratch_tmp) + 4, .XMM0)
	// re = (nr + ni*ratio)/denom
	movss_xmm_m32(e, .XMM1, .RBP, -i32(ltmp) + 4)
	movss_xmm_m32(e, .XMM2, .RBP, -i32(scratch_tmp))
	mulss_xmm_xmm(e, .XMM1, .XMM2)
	movss_xmm_m32(e, .XMM0, .RBP, -i32(ltmp))
	addss_xmm_xmm(e, .XMM0, .XMM1)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(scratch_tmp) + 4)
	divss_xmm_xmm(e, .XMM0, .XMM1)
	movss_m32_xmm(e, .RBP, -i32(res_tmp), .XMM0)
	// im = (ni - nr*ratio)/denom
	movss_xmm_m32(e, .XMM1, .RBP, -i32(ltmp))
	movss_xmm_m32(e, .XMM2, .RBP, -i32(scratch_tmp))
	mulss_xmm_xmm(e, .XMM1, .XMM2)
	movss_xmm_m32(e, .XMM0, .RBP, -i32(ltmp) + 4)
	subss_xmm_xmm(e, .XMM0, .XMM1)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(scratch_tmp) + 4)
	divss_xmm_xmm(e, .XMM0, .XMM1)
	movss_m32_xmm(e, .RBP, -i32(res_tmp) + 4, .XMM0)
	emit_jmp(p, done_l)
	bind_label(p, else_l)
	// ratio = mr/mi; denom = mi + ratio*mr
	movss_xmm_m32(e, .XMM0, .RBP, -i32(rtmp))
	movss_xmm_m32(e, .XMM1, .RBP, -i32(rtmp) + 4)
	divss_xmm_xmm(e, .XMM0, .XMM1)
	movss_m32_xmm(e, .RBP, -i32(scratch_tmp), .XMM0)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(scratch_tmp))
	movss_xmm_m32(e, .XMM2, .RBP, -i32(rtmp))
	mulss_xmm_xmm(e, .XMM1, .XMM2)
	movss_xmm_m32(e, .XMM0, .RBP, -i32(rtmp) + 4)
	addss_xmm_xmm(e, .XMM0, .XMM1)
	movss_m32_xmm(e, .RBP, -i32(scratch_tmp) + 4, .XMM0)
	// re = (nr*ratio + ni)/denom
	movss_xmm_m32(e, .XMM0, .RBP, -i32(ltmp))
	movss_xmm_m32(e, .XMM1, .RBP, -i32(scratch_tmp))
	mulss_xmm_xmm(e, .XMM0, .XMM1)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(ltmp) + 4)
	addss_xmm_xmm(e, .XMM0, .XMM1)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(scratch_tmp) + 4)
	divss_xmm_xmm(e, .XMM0, .XMM1)
	movss_m32_xmm(e, .RBP, -i32(res_tmp), .XMM0)
	// im = (ni*ratio - nr)/denom
	movss_xmm_m32(e, .XMM0, .RBP, -i32(ltmp) + 4)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(scratch_tmp))
	mulss_xmm_xmm(e, .XMM0, .XMM1)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(ltmp))
	subss_xmm_xmm(e, .XMM0, .XMM1)
	movss_xmm_m32(e, .XMM1, .RBP, -i32(scratch_tmp) + 4)
	divss_xmm_xmm(e, .XMM0, .XMM1)
	movss_m32_xmm(e, .RBP, -i32(res_tmp) + 4, .XMM0)
	bind_label(p, done_l)
}

// emit_complex_div_scaled emits the oracle's complex64/128 division
// (base:runtime quo_complex64/quo_complex128, M8.180) in the runtime's source
// order: Smith's scaled formula, not the naive
// ((ar*br + ai*bi)/d, (ai*br - ar*bi)/d), d = br*br + bi*bi, which overflows
// to a NaN when the squares do and rounds differently in the last place.
// R8/R9 hold the operand addresses and R10 the result address. The branch is
// the runtime proc's abs(mr) >= abs(mi); ucomis reports an unordered compare
// as below, so the second arm runs for NaNs, like the ordered `>=`.
@(private)
emit_complex_div_scaled :: proc(p: ^Proc_Builder, is128: bool) {
	e := &p.m.e
	comp_size := 8 if is128 else 4
	else_l := new_label(p)
	done_l := new_label(p)
	// abs(mr) >= abs(mi)?
	emit_load_complex_part(e, is128, .XMM0, .R9, 0)
	emit_load_complex_part(e, is128, .XMM1, .R9, i32(comp_size))
	if is128 {
		mov_r64_imm64(e, .R11, 0x7fffffffffffffff)
		movq_r64_xmm(e, .RAX, .XMM0)
		and_r64_r64(e, .RAX, .R11)
		movq_xmm_r64(e, .XMM0, .RAX)
		movq_r64_xmm(e, .RAX, .XMM1)
		and_r64_r64(e, .RAX, .R11)
		movq_xmm_r64(e, .XMM1, .RAX)
		ucomisd_xmm_xmm(e, .XMM0, .XMM1)
	} else {
		movd_r32_xmm(e, .RAX, .XMM0)
		and_r64_imm32(e, .RAX, 0x7fffffff)
		movd_xmm_r32(e, .XMM0, .RAX)
		movd_r32_xmm(e, .RAX, .XMM1)
		and_r64_imm32(e, .RAX, 0x7fffffff)
		movd_xmm_r32(e, .XMM1, .RAX)
		ucomiss_xmm_xmm(e, .XMM0, .XMM1)
	}
	emit_jcc(p, .B, else_l)
	// Arm A (|mr| >= |mi|): ratio = mi/mr; denom = mr + ratio*mi
	emit_load_complex_part(e, is128, .XMM0, .R9, i32(comp_size))
	emit_load_complex_part(e, is128, .XMM1, .R9, 0)
	emit_complex_arith(e, .Quo, is128, .XMM0, .XMM1)
	emit_load_complex_part(e, is128, .XMM1, .R9, i32(comp_size))
	emit_complex_arith(e, .Mul, is128, .XMM1, .XMM0)
	emit_load_complex_part(e, is128, .XMM2, .R9, 0)
	emit_complex_arith(e, .Add, is128, .XMM2, .XMM1)
	// re = (nr + ni*ratio)/denom
	emit_load_complex_part(e, is128, .XMM3, .R8, i32(comp_size))
	emit_complex_arith(e, .Mul, is128, .XMM3, .XMM0)
	emit_load_complex_part(e, is128, .XMM4, .R8, 0)
	emit_complex_arith(e, .Add, is128, .XMM4, .XMM3)
	emit_complex_arith(e, .Quo, is128, .XMM4, .XMM2)
	emit_store_complex_part(e, is128, .R10, 0, .XMM4)
	// im = (ni - nr*ratio)/denom
	emit_load_complex_part(e, is128, .XMM5, .R8, 0)
	emit_complex_arith(e, .Mul, is128, .XMM5, .XMM0)
	emit_load_complex_part(e, is128, .XMM1, .R8, i32(comp_size))
	emit_complex_arith(e, .Sub, is128, .XMM1, .XMM5)
	emit_complex_arith(e, .Quo, is128, .XMM1, .XMM2)
	emit_store_complex_part(e, is128, .R10, i32(comp_size), .XMM1)
	emit_jmp(p, done_l)
	bind_label(p, else_l)
	// Arm B: ratio = mr/mi; denom = mi + ratio*mr
	emit_load_complex_part(e, is128, .XMM0, .R9, 0)
	emit_load_complex_part(e, is128, .XMM1, .R9, i32(comp_size))
	emit_complex_arith(e, .Quo, is128, .XMM0, .XMM1)
	emit_load_complex_part(e, is128, .XMM1, .R9, 0)
	emit_complex_arith(e, .Mul, is128, .XMM1, .XMM0)
	emit_load_complex_part(e, is128, .XMM2, .R9, i32(comp_size))
	emit_complex_arith(e, .Add, is128, .XMM2, .XMM1)
	// re = (nr*ratio + ni)/denom
	emit_load_complex_part(e, is128, .XMM3, .R8, 0)
	emit_complex_arith(e, .Mul, is128, .XMM3, .XMM0)
	emit_load_complex_part(e, is128, .XMM4, .R8, i32(comp_size))
	emit_complex_arith(e, .Add, is128, .XMM3, .XMM4)
	emit_complex_arith(e, .Quo, is128, .XMM3, .XMM2)
	emit_store_complex_part(e, is128, .R10, 0, .XMM3)
	// im = (ni*ratio - nr)/denom
	emit_load_complex_part(e, is128, .XMM5, .R8, i32(comp_size))
	emit_complex_arith(e, .Mul, is128, .XMM5, .XMM0)
	emit_load_complex_part(e, is128, .XMM1, .R8, 0)
	emit_complex_arith(e, .Sub, is128, .XMM5, .XMM1)
	emit_complex_arith(e, .Quo, is128, .XMM5, .XMM2)
	emit_store_complex_part(e, is128, .R10, i32(comp_size), .XMM5)
	bind_label(p, done_l)
}

@(private)
emit_complex_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	if types.kind_of(tt, types.elem_of(tt, strip_distinct_mat(tt, expr.left.type))) == .F16 {
		ltmp := alloc_temp(p, 8)
		rtmp := alloc_temp(p, 8)
		emit_expr(p, expr.left)
		laddr := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(laddr), .RAX)
		for part_i in 0 ..< 2 {
			mov_r64_m64(e, .R8, .RBP, -i32(laddr))
			movzx_r64_m16(e, .RAX, .R8, i32(part_i * 2))
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
			movss_m32_xmm(e, .RBP, -i32(ltmp) + i32(part_i * 4), .XMM0)
		}
		emit_expr(p, expr.right)
		raddr := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(raddr), .RAX)
		for part_i in 0 ..< 2 {
			mov_r64_m64(e, .R8, .RBP, -i32(raddr))
			movzx_r64_m16(e, .RAX, .R8, i32(part_i * 2))
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
			movss_m32_xmm(e, .RBP, -i32(rtmp) + i32(part_i * 4), .XMM0)
		}
		if expr.binary_op == .Mul {
			// complex32 multiply narrows every step to f16 (M8.164
			// follow-up, mirroring lower_complex32_binary in src/ir):
			// re = narrow(narrow(ar*br) - narrow(ai*bi)) and
			// im = narrow(narrow(ar*bi) + narrow(ai*br)), with the
			// widened f32 parts in ltmp/rtmp above. Keeping the
			// products at f32 (the generic path below) diverges from
			// the oracle whenever a product overflows f16 or low bits
			// later cancel. Add/Sub/Quo keep the single final narrowing.
			prod_re1 := alloc_temp(p, 2)
			prod_im1 := alloc_temp(p, 2)
			prod_re2 := alloc_temp(p, 2)
			prod_im2 := alloc_temp(p, 2)
			res_tmp_m := alloc_temp(p, 4)
			emit_complex32_product_narrowed(p, -i32(ltmp), -i32(rtmp), -i32(prod_re1))
			emit_complex32_product_narrowed(p, -i32(ltmp) + 4, -i32(rtmp) + 4, -i32(prod_im1))
			emit_complex32_product_narrowed(p, -i32(ltmp), -i32(rtmp) + 4, -i32(prod_re2))
			emit_complex32_product_narrowed(p, -i32(ltmp) + 4, -i32(rtmp), -i32(prod_im2))
			// re = prod_re1 - prod_im1, narrowed to f16.
			movzx_r64_m16(e, .RAX, .RBP, -i32(prod_re1))
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
			movzx_r64_m16(e, .RAX, .RBP, -i32(prod_im1))
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM1, .RAX)
			emit_complex_arith(e, .Sub, false, .XMM0, .XMM1)
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
			mov_m16_r64(e, .RBP, -i32(res_tmp_m), .RAX)
			// im = prod_im2 + prod_re2, narrowed to f16. The oracle's
			// source order is `z + w` with z = ai*br first; with two NaN
			// products the SSE add keeps the destination (z) payload, so
			// the operand order is observable.
			movzx_r64_m16(e, .RAX, .RBP, -i32(prod_im2))
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
			movzx_r64_m16(e, .RAX, .RBP, -i32(prod_re2))
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM1, .RAX)
			emit_complex_arith(e, .Add, false, .XMM0, .XMM1)
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
			mov_m16_r64(e, .RBP, -i32(res_tmp_m) + 2, .RAX)
			lea_r64_m64(e, .RAX, .RBP, -i32(res_tmp_m))
			return
		}
		if expr.binary_op == .Quo {
			// The oracle's scaled quo_complex32 arms on the widened f32
			// parts (M8.167); the narrowing below consumes the f32 pair
			// exactly like the fake complex64 result.
			scratch_tmp := alloc_temp(p, 8)
			res64_tmp := alloc_temp(p, 8)
			emit_complex32_div_scaled(p, ltmp, rtmp, scratch_tmp, res64_tmp)
			lea_r64_m64(e, .RAX, .RBP, -i32(res64_tmp))
		} else {
			fake := new(checked.Expr)
			fake.kind = .Binary
			fake.binary_op = expr.binary_op
			fake.type = types.COMPLEX64
			fake.left = frame_temp_expr(types.COMPLEX64, ltmp)
			fake.right = frame_temp_expr(types.COMPLEX64, rtmp)
			emit_complex_binary(p, fake)
			if expr.binary_op == .Eq || expr.binary_op == .Ne {
				return
			}
		}
		res_tmp := alloc_temp(p, 4)
		res_addr := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(res_addr), .RAX)
		for part_i in 0 ..< 2 {
			mov_r64_m64(e, .R8, .RBP, -i32(res_addr))
			movss_xmm_m32(e, .XMM0, .R8, i32(part_i * 4))
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
			mov_m16_r64(e, .RBP, -i32(res_tmp) + i32(part_i * 2), .RAX)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(res_tmp))
		return
	}
	is128 := types.kind_of(tt, expr.left.type) == .Complex128
	comp_size := 8 if is128 else 4
	size := 16 if is128 else 8
	emit_expr(p, expr.left)
	push_rax(p)
	emit_expr(p, expr.right)
	mov_r64_r64(e, .R9, .RAX)
	pop_reg(p, .R8)
	temp_off := alloc_temp(p, size)
	lea_r64_m64(e, .R10, .RBP, -i32(temp_off))
	if expr.binary_op == .Eq || expr.binary_op == .Ne {
		not_equal := new_label(p)
		end_label := new_label(p)
		emit_load_complex_part(e, is128, .XMM0, .R8, 0)
		emit_load_complex_part(e, is128, .XMM1, .R9, 0)
		if is128 { ucomisd_xmm_xmm(e, .XMM0, .XMM1) } else { ucomiss_xmm_xmm(e, .XMM0, .XMM1) }
		emit_jcc(p, .NE, not_equal)
		emit_jcc(p, .P, not_equal)
		emit_load_complex_part(e, is128, .XMM0, .R8, i32(comp_size))
		emit_load_complex_part(e, is128, .XMM1, .R9, i32(comp_size))
		if is128 { ucomisd_xmm_xmm(e, .XMM0, .XMM1) } else { ucomiss_xmm_xmm(e, .XMM0, .XMM1) }
		emit_jcc(p, .NE, not_equal)
		emit_jcc(p, .P, not_equal)
		mov_r32_imm32(e, .RAX, 1 if expr.binary_op == .Eq else 0)
		emit_jmp(p, end_label)
		bind_label(p, not_equal)
		mov_r32_imm32(e, .RAX, 0 if expr.binary_op == .Eq else 1)
		bind_label(p, end_label)
		return
	}
	if expr.binary_op == .Add || expr.binary_op == .Sub {
		emit_load_complex_part(e, is128, .XMM0, .R8, 0)
		emit_load_complex_part(e, is128, .XMM1, .R9, 0)
		emit_complex_arith(e, expr.binary_op, is128, .XMM0, .XMM1)
		emit_store_complex_part(e, is128, .R10, 0, .XMM0)
		emit_load_complex_part(e, is128, .XMM0, .R8, i32(comp_size))
		emit_load_complex_part(e, is128, .XMM1, .R9, i32(comp_size))
		emit_complex_arith(e, expr.binary_op, is128, .XMM0, .XMM1)
		emit_store_complex_part(e, is128, .R10, i32(comp_size), .XMM0)
	} else if expr.binary_op == .Mul {
		emit_load_complex_part(e, is128, .XMM0, .R8, 0)
		emit_load_complex_part(e, is128, .XMM1, .R9, 0)
		emit_complex_arith(e, .Mul, is128, .XMM0, .XMM1)
		emit_load_complex_part(e, is128, .XMM2, .R8, i32(comp_size))
		emit_load_complex_part(e, is128, .XMM3, .R9, i32(comp_size))
		emit_complex_arith(e, .Mul, is128, .XMM2, .XMM3)
		emit_complex_arith(e, .Sub, is128, .XMM0, .XMM2)
		emit_load_complex_part(e, is128, .XMM1, .R8, 0)
		emit_complex_arith(e, .Mul, is128, .XMM1, .XMM3)
		emit_load_complex_part(e, is128, .XMM2, .R8, i32(comp_size))
		emit_load_complex_part(e, is128, .XMM4, .R9, 0)
		emit_complex_arith(e, .Mul, is128, .XMM2, .XMM4)
		// The oracle's source order is z + w with z = ai*br first; the
		// destination operand's NaN payload wins when both are NaN.
		emit_complex_arith(e, .Add, is128, .XMM2, .XMM1)
		emit_store_complex_part(e, is128, .R10, 0, .XMM0)
		emit_store_complex_part(e, is128, .R10, i32(comp_size), .XMM2)
	} else if expr.binary_op == .Quo {
		emit_complex_div_scaled(p, is128)
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

@(private)
union_tag_kind :: proc(tag_size: int) -> types.Kind {
	if tag_size == 1 {
		return .U8
	} else if tag_size == 2 {
		return .U16
	} else if tag_size == 4 {
		return .U32
	}
	return .U64
}

@(private)
union_variant_tag :: proc(tt: ^types.Table, union_id, variant_id: types.ID) -> u64 {
	if tag, ok := types.union_tag_for_variant(tt, union_id, variant_id); ok {
		return tag
	}
	return 0
}

// union_assert_variant is union_variant_tag for a type assertion: when the
// target is not a variant itself but `^target` is (the deprecated
// `Type_Info.variant.(T)` shim), it returns that variant's tag and flags that
// the payload must be dereferenced.
@(private)
union_assert_variant :: proc(tt: ^types.Table, union_id, target: types.ID) -> (tag: u64, deref: bool) {
	if t, ok := types.union_tag_for_variant(tt, union_id, target); ok {
		return t, false
	}
	for vt in types.union_data(tt, union_id).variants {
		elem := strip_distinct_mat(tt, vt)
		if types.kind_of(tt, elem) == .Pointer && types.elem_of(tt, elem) == target {
			if t2, ok2 := types.union_tag_for_variant(tt, union_id, vt); ok2 {
				return t2, true
			}
		}
	}
	return 0, false
}

@(private)
emit_load_union_tag :: proc(e: ^Emitter, tt: ^types.Table, union_id: types.ID, dst, base: Reg, disp: i32) {
	udata := types.union_data(tt, union_id)
	if udata.tag_size == 0 {
		// Tagless union: the value is the single pointer-like variant, so the
		// effective tag is 1 for a non-nil pointer and 0 for nil (the
		// reference derives the same condition from the pointer itself).
		mov_r64_m64(e, dst, base, disp)
		neg_r64(e, dst)
		sbb_r64_r64(e, dst, dst)
		neg_r64(e, dst)
		return
	}
	emit_load_int_from_mem_to_reg(e, union_tag_kind(udata.tag_size), dst, base, disp + i32(udata.tag_offset))
}

@(private)
emit_store_union_tag :: proc(e: ^Emitter, tt: ^types.Table, union_id: types.ID, base: Reg, disp: i32, src: Reg) {
	udata := types.union_data(tt, union_id)
	if udata.tag_size == 0 {
		// Tagless union: the payload store already wrote the pointer value.
		return
	}
	emit_store_int_reg_to_mem(e, union_tag_kind(udata.tag_size), base, disp + i32(udata.tag_offset), src)
}

@(private)
emit_source_nil_branch :: proc(p: ^Proc_Builder, src_type: types.ID, done_label: int) -> bool {
	e := &p.m.e
	tt := &p.m.program.types
	kind := types.kind_of(tt, src_type)
	if types.is_integer(tt, src_type) || kind == .Bool || kind == .Pointer || kind == .Multi_Pointer || kind == .Rawptr || kind == .CString || kind == .Procedure || kind == .Typeid || kind == .Map || kind == .Bit_Set {
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, done_label)
		return true
	} else if kind == .String || kind == .Slice || kind == .Dynamic {
		mov_r64_m64(e, .RCX, .RAX, 0)
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(p, .E, done_label)
		return true
	} else if kind == .Any {
		mov_r64_m64(e, .RCX, .RAX, 0)
		mov_r64_m64(e, .RDX, .RAX, 8)
		or_r64_r64(e, .RCX, .RDX)
		emit_jcc(p, .E, done_label)
		return true
	} else if kind == .Union {
		emit_load_union_tag(e, tt, src_type, .RCX, .RAX, 0)
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(p, .E, done_label)
		return true
	}
	return false
}

@(private)
emit_endian_swap_value :: proc(p: ^Proc_Builder, type_id: types.ID) {
	e := &p.m.e
	tt := &p.m.program.types
	kind := types.kind_of(tt, type_id)
	if kind == .F32 || kind == .F64 {
		if kind == .F32 {
			movd_r32_xmm(e, .RAX, .XMM0)
		} else {
			movq_r64_xmm(e, .RAX, .XMM0)
		}
		sz := types.size_of(tt, type_id)
		bswap_r64(e, .RAX)
		if sz < 8 {
			mov_r64_imm64(e, .RCX, u64(64 - 8 * sz))
			shr_r64_cl(e, .RAX)
		}
		if kind == .F32 {
			emit_normalize_rax(e, .U32)
			movd_xmm_r32(e, .XMM0, .RAX)
		} else {
			movq_xmm_r64(e, .XMM0, .RAX)
		}
		return
	}
	sz := types.size_of(tt, type_id)
	if kind == .I128 || kind == .U128 || sz == 16 {
		mov_r64_r64(e, .RCX, .RAX)
		mov_r64_r64(e, .RAX, .RDX)
		bswap_r64(e, .RAX)
		mov_r64_r64(e, .RDX, .RCX)
		bswap_r64(e, .RDX)
		return
	}
	bswap_r64(e, .RAX)
	if sz < 8 {
		mov_r64_imm64(e, .RCX, u64(64 - 8 * sz))
		shr_r64_cl(e, .RAX)
	}
	if sz == 2 {
		emit_normalize_rax(e, .U16)
	} else if sz == 4 {
		emit_normalize_rax(e, .U32)
	}
}

@(private)

// Transcode between UTF-8 and UTF-16 string encodings. On entry RAX holds
// the source value (header address for .String, data pointer for .CString).
// Result in RAX: header base for .String destinations, data pointer for
// .CString destinations. Buffer is mmap'd like string concat results.
emit_string_transcode :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	src_kind := types.kind_of(tt, expr.left.type)
	dst_kind := types.kind_of(tt, expr.type)
	src_enc := types.info_of(tt, expr.left.type).string_encoding
	dst_enc := types.info_of(tt, expr.type).string_encoding
	to_u16 := src_enc == 0 && dst_enc == 1

	t_ptr := alloc_temp(p, 8)
	t_len := alloc_temp(p, 8)
	t_idx := alloc_temp(p, 8)
	t_cp := alloc_temp(p, 8)
	t_w := alloc_temp(p, 8)
	t_dst := alloc_temp(p, 8)
	t_cnt := alloc_temp(p, 8)
	t_base := alloc_temp(p, 8)

	// Extract source pointer/length.
	if src_kind == .String {
		mov_r64_m64(e, .RCX, .RAX, 0)
		mov_m64_r64(e, .RBP, -i32(t_ptr), .RCX)
		mov_r64_m64(e, .RCX, .RAX, 8)
		mov_m64_r64(e, .RBP, -i32(t_len), .RCX)
	} else {
		mov_m64_r64(e, .RBP, -i32(t_ptr), .RAX)
		xor_r32_r32(e, .RCX, .RCX)
		cl_done := new_label(p)
		cl_loop := new_label(p)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, cl_done)
		bind_label(p, cl_loop)
		mov_r64_m64(e, .R8, .RBP, -i32(t_ptr))
		mov_r64_m64(e, .R9, .RBP, -i32(t_ptr) + 0)
		mov_r64_r64(e, .R9, .RCX)
		if src_enc == 1 {
			add_r64_r64(e, .R9, .R9)
		}
		add_r64_r64(e, .R8, .R9)
		if src_enc == 1 {
			movzx_r64_m16(e, .RAX, .R8, 0)
		} else {
			movzx_r32_m8(e, .RAX, .R8, 0)
		}
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, cl_done)
		add_r64_imm32(e, .RCX, 1)
		emit_jmp(p, cl_loop)
		bind_label(p, cl_done)
		mov_m64_r64(e, .RBP, -i32(t_len), .RCX)
	}

	// Allocate dst buffer (+16 header, like string concat).
	mov_r64_m64(e, .RCX, .RBP, -i32(t_len))
	if to_u16 {
		add_r64_r64(e, .RCX, .RCX)
		add_r64_imm32(e, .RCX, 18)
	} else {
		mov_r64_r64(e, .RDX, .RCX)
		add_r64_r64(e, .RCX, .RCX)
		add_r64_r64(e, .RCX, .RDX)
		add_r64_imm32(e, .RCX, 17)
	}
	mov_r64_r64(e, .RSI, .RCX)
	mov_r32_imm32(e, .RAX, 9)
	mov_r64_imm64(e, .RDI, 0)
	mov_r64_imm64(e, .RDX, 3)
	mov_r64_imm64(e, .R10, 0x22)
	mov_r64_imm64(e, .R8, 0xffffffffffffffff)
	mov_r64_imm64(e, .R9, 0)
	syscall(e)
	mov_m64_r64(e, .RBP, -i32(t_base), .RAX)
	lea_r64_m64(e, .RCX, .RAX, 16)
	mov_m64_r64(e, .RAX, 0, .RCX)
	mov_m64_r64(e, .RBP, -i32(t_dst), .RCX)
	xor_r32_r32(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(t_idx), .RAX)
	mov_m64_r64(e, .RBP, -i32(t_cnt), .RAX)

	cond_l := new_label(p)
	done_l := new_label(p)
	enc_l := new_label(p)
	adv_l := new_label(p)
	bind_label(p, cond_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(t_idx))
	mov_r64_m64(e, .RCX, .RBP, -i32(t_len))
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .AE, done_l)

	if to_u16 {
		inv_l := new_label(p)
		two_l := new_label(p)
		three_l := new_label(p)
		three_ok_l := new_label(p)
		bmp_l := new_label(p)
		mov_r64_m64(e, .R8, .RBP, -i32(t_ptr))
		mov_r64_m64(e, .R9, .RBP, -i32(t_idx))
		add_r64_r64(e, .R8, .R9)
		movzx_r32_m8(e, .RAX, .R8, 0)
		mov_r64_r64(e, .RCX, .RAX)
		mov_m64_r64(e, .RBP, -i32(t_cp), .RAX)
		mov_r64_imm64(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(t_w), .RAX)
		cmp_r64_imm32(e, .RCX, 0x80)
		emit_jcc(p, .B, enc_l)
		cmp_r64_imm32(e, .RCX, 0xC2)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RCX, 0xE0)
		emit_jcc(p, .B, two_l)
		cmp_r64_imm32(e, .RCX, 0xF0)
		emit_jcc(p, .B, three_l)
		cmp_r64_imm32(e, .RCX, 0xF5)
		emit_jcc(p, .AE, inv_l)
		// 4-byte sequence.
		mov_r64_m64(e, .RAX, .RBP, -i32(t_len))
		mov_r64_m64(e, .RDX, .RBP, -i32(t_idx))
		sub_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 4)
		emit_jcc(p, .B, inv_l)
		movzx_r32_m8(e, .R10, .R8, 1)
		cmp_r64_imm32(e, .R10, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .R10, 0xC0)
		emit_jcc(p, .AE, inv_l)
		movzx_r32_m8(e, .R11, .R8, 2)
		cmp_r64_imm32(e, .R11, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .R11, 0xC0)
		emit_jcc(p, .AE, inv_l)
		movzx_r32_m8(e, .RDX, .R8, 3)
		cmp_r64_imm32(e, .RDX, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RDX, 0xC0)
		emit_jcc(p, .AE, inv_l)
		mov_r64_r64(e, .RAX, .RCX)
		and_r64_imm32(e, .RAX, 7)
		shl_r64_imm8(e, .RAX, 18)
		mov_r64_r64(e, .RDX, .R10)
		and_r64_imm32(e, .RDX, 0x3F)
		shl_r64_imm8(e, .RDX, 12)
		or_r64_r64(e, .RAX, .RDX)
		mov_r64_r64(e, .RDX, .R11)
		and_r64_imm32(e, .RDX, 0x3F)
		shl_r64_imm8(e, .RDX, 6)
		or_r64_r64(e, .RAX, .RDX)
		movzx_r32_m8(e, .RDX, .R8, 3)
		and_r64_imm32(e, .RDX, 0x3F)
		or_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 0x10000)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RAX, 0x110000)
		emit_jcc(p, .AE, inv_l)
		mov_m64_r64(e, .RBP, -i32(t_cp), .RAX)
		mov_r64_imm64(e, .RAX, 4)
		mov_m64_r64(e, .RBP, -i32(t_w), .RAX)
		emit_jmp(p, enc_l)
		bind_label(p, three_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_len))
		mov_r64_m64(e, .RDX, .RBP, -i32(t_idx))
		sub_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 3)
		emit_jcc(p, .B, inv_l)
		movzx_r32_m8(e, .R10, .R8, 1)
		cmp_r64_imm32(e, .R10, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .R10, 0xC0)
		emit_jcc(p, .AE, inv_l)
		movzx_r32_m8(e, .R11, .R8, 2)
		cmp_r64_imm32(e, .R11, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .R11, 0xC0)
		emit_jcc(p, .AE, inv_l)
		mov_r64_r64(e, .RAX, .RCX)
		and_r64_imm32(e, .RAX, 0xF)
		shl_r64_imm8(e, .RAX, 12)
		mov_r64_r64(e, .RDX, .R10)
		and_r64_imm32(e, .RDX, 0x3F)
		shl_r64_imm8(e, .RDX, 6)
		or_r64_r64(e, .RAX, .RDX)
		mov_r64_r64(e, .RDX, .R11)
		and_r64_imm32(e, .RDX, 0x3F)
		or_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 0x800)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RAX, 0xD800)
		emit_jcc(p, .B, three_ok_l)
		cmp_r64_imm32(e, .RAX, 0xE000)
		emit_jcc(p, .B, inv_l)
		bind_label(p, three_ok_l)
		mov_m64_r64(e, .RBP, -i32(t_cp), .RAX)
		mov_r64_imm64(e, .RAX, 3)
		mov_m64_r64(e, .RBP, -i32(t_w), .RAX)
		emit_jmp(p, enc_l)
		bind_label(p, two_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_len))
		mov_r64_m64(e, .RDX, .RBP, -i32(t_idx))
		sub_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 2)
		emit_jcc(p, .B, inv_l)
		movzx_r32_m8(e, .R10, .R8, 1)
		cmp_r64_imm32(e, .R10, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .R10, 0xC0)
		emit_jcc(p, .AE, inv_l)
		mov_r64_r64(e, .RAX, .RCX)
		and_r64_imm32(e, .RAX, 0x1F)
		shl_r64_imm8(e, .RAX, 6)
		mov_r64_r64(e, .RDX, .R10)
		and_r64_imm32(e, .RDX, 0x3F)
		or_r64_r64(e, .RAX, .RDX)
		mov_m64_r64(e, .RBP, -i32(t_cp), .RAX)
		mov_r64_imm64(e, .RAX, 2)
		mov_m64_r64(e, .RBP, -i32(t_w), .RAX)
		emit_jmp(p, enc_l)
		bind_label(p, inv_l)
		mov_r64_imm64(e, .RAX, 0xFFFD)
		mov_m64_r64(e, .RBP, -i32(t_cp), .RAX)
		mov_r64_imm64(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(t_w), .RAX)
		bind_label(p, enc_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_cp))
		cmp_r64_imm32(e, .RAX, 0x10000)
		emit_jcc(p, .B, bmp_l)
		mov_r64_m64(e, .RCX, .RBP, -i32(t_cp))
		sub_r64_imm32(e, .RCX, 0x10000)
		mov_r64_r64(e, .RDX, .RCX)
		shr_r64_imm8(e, .RDX, 10)
		add_r64_imm32(e, .RDX, 0xD800)
		mov_r64_m64(e, .R10, .RBP, -i32(t_dst))
		mov_m16_r64(e, .R10, 0, .RDX)
		mov_r64_r64(e, .RDX, .RCX)
		and_r64_imm32(e, .RDX, 0x3FF)
		add_r64_imm32(e, .RDX, 0xDC00)
		mov_m16_r64(e, .R10, 2, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_dst))
		add_r64_imm32(e, .RAX, 4)
		mov_m64_r64(e, .RBP, -i32(t_dst), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_cnt))
		add_r64_imm32(e, .RAX, 2)
		mov_m64_r64(e, .RBP, -i32(t_cnt), .RAX)
		emit_jmp(p, adv_l)
		bind_label(p, bmp_l)
		mov_r64_m64(e, .RCX, .RBP, -i32(t_dst))
		mov_r64_m64(e, .RDX, .RBP, -i32(t_cp))
		mov_m16_r64(e, .RCX, 0, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_dst))
		add_r64_imm32(e, .RAX, 2)
		mov_m64_r64(e, .RBP, -i32(t_dst), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_cnt))
		add_r64_imm32(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(t_cnt), .RAX)
	} else {
		high_l := new_label(p)
		fffd_l := new_label(p)
		mov_r64_m64(e, .R8, .RBP, -i32(t_ptr))
		mov_r64_m64(e, .R9, .RBP, -i32(t_idx))
		add_r64_r64(e, .R9, .R9)
		add_r64_r64(e, .R8, .R9)
		movzx_r64_m16(e, .RAX, .R8, 0)
		mov_r64_r64(e, .RCX, .RAX)
		mov_m64_r64(e, .RBP, -i32(t_cp), .RAX)
		mov_r64_imm64(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(t_w), .RAX)
		cmp_r64_imm32(e, .RCX, 0xD800)
		emit_jcc(p, .B, enc_l)
		cmp_r64_imm32(e, .RCX, 0xDC00)
		emit_jcc(p, .B, high_l)
		cmp_r64_imm32(e, .RCX, 0xE000)
		emit_jcc(p, .AE, enc_l)
		emit_jmp(p, fffd_l)
		bind_label(p, high_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_idx))
		add_r64_imm32(e, .RAX, 1)
		mov_r64_m64(e, .RDX, .RBP, -i32(t_len))
		cmp_r64_r64(e, .RAX, .RDX)
		emit_jcc(p, .AE, fffd_l)
		movzx_r64_m16(e, .RDX, .R8, 2)
		cmp_r64_imm32(e, .RDX, 0xDC00)
		emit_jcc(p, .B, fffd_l)
		cmp_r64_imm32(e, .RDX, 0xE000)
		emit_jcc(p, .AE, fffd_l)
		mov_r64_r64(e, .RAX, .RCX)
		sub_r64_imm32(e, .RAX, 0xD800)
		shl_r64_imm8(e, .RAX, 10)
		sub_r64_imm32(e, .RDX, 0xDC00)
		add_r64_r64(e, .RAX, .RDX)
		add_r64_imm32(e, .RAX, 0x10000)
		mov_m64_r64(e, .RBP, -i32(t_cp), .RAX)
		mov_r64_imm64(e, .RAX, 2)
		mov_m64_r64(e, .RBP, -i32(t_w), .RAX)
		emit_jmp(p, enc_l)
		bind_label(p, fffd_l)
		mov_r64_imm64(e, .RAX, 0xFFFD)
		mov_m64_r64(e, .RBP, -i32(t_cp), .RAX)
		mov_r64_imm64(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(t_w), .RAX)
		bind_label(p, enc_l)
		// Encode cp (in t_cp) as UTF-8 at t_dst.
		enc1_l := new_label(p)
		enc2_l := new_label(p)
		enc3_l := new_label(p)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_cp))
		cmp_r64_imm32(e, .RAX, 0x80)
		emit_jcc(p, .B, enc1_l)
		cmp_r64_imm32(e, .RAX, 0x800)
		emit_jcc(p, .B, enc2_l)
		cmp_r64_imm32(e, .RAX, 0x10000)
		emit_jcc(p, .B, enc3_l)
		mov_r64_m64(e, .RCX, .RBP, -i32(t_dst))
		mov_r64_r64(e, .RDX, .RAX)
		shr_r64_imm8(e, .RDX, 18)
		emit_alu_r64_imm32(e, 1, .RDX, 0xF0)
		mov_m8_r64(e, .RCX, 0, .RDX)
		mov_r64_r64(e, .RDX, .RAX)
		shr_r64_imm8(e, .RDX, 12)
		and_r64_imm32(e, .RDX, 0x3F)
		emit_alu_r64_imm32(e, 1, .RDX, 0x80)
		mov_m8_r64(e, .RCX, 1, .RDX)
		mov_r64_r64(e, .RDX, .RAX)
		shr_r64_imm8(e, .RDX, 6)
		and_r64_imm32(e, .RDX, 0x3F)
		emit_alu_r64_imm32(e, 1, .RDX, 0x80)
		mov_m8_r64(e, .RCX, 2, .RDX)
		mov_r64_r64(e, .RDX, .RAX)
		and_r64_imm32(e, .RDX, 0x3F)
		emit_alu_r64_imm32(e, 1, .RDX, 0x80)
		mov_m8_r64(e, .RCX, 3, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_dst))
		add_r64_imm32(e, .RAX, 4)
		mov_m64_r64(e, .RBP, -i32(t_dst), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_cnt))
		add_r64_imm32(e, .RAX, 4)
		mov_m64_r64(e, .RBP, -i32(t_cnt), .RAX)
		emit_jmp(p, adv_l)
		bind_label(p, enc3_l)
		mov_r64_m64(e, .RCX, .RBP, -i32(t_dst))
		mov_r64_r64(e, .RDX, .RAX)
		shr_r64_imm8(e, .RDX, 12)
		emit_alu_r64_imm32(e, 1, .RDX, 0xE0)
		mov_m8_r64(e, .RCX, 0, .RDX)
		mov_r64_r64(e, .RDX, .RAX)
		shr_r64_imm8(e, .RDX, 6)
		and_r64_imm32(e, .RDX, 0x3F)
		emit_alu_r64_imm32(e, 1, .RDX, 0x80)
		mov_m8_r64(e, .RCX, 1, .RDX)
		mov_r64_r64(e, .RDX, .RAX)
		and_r64_imm32(e, .RDX, 0x3F)
		emit_alu_r64_imm32(e, 1, .RDX, 0x80)
		mov_m8_r64(e, .RCX, 2, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_dst))
		add_r64_imm32(e, .RAX, 3)
		mov_m64_r64(e, .RBP, -i32(t_dst), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_cnt))
		add_r64_imm32(e, .RAX, 3)
		mov_m64_r64(e, .RBP, -i32(t_cnt), .RAX)
		emit_jmp(p, adv_l)
		bind_label(p, enc2_l)
		mov_r64_m64(e, .RCX, .RBP, -i32(t_dst))
		mov_r64_r64(e, .RDX, .RAX)
		shr_r64_imm8(e, .RDX, 6)
		emit_alu_r64_imm32(e, 1, .RDX, 0xC0)
		mov_m8_r64(e, .RCX, 0, .RDX)
		mov_r64_r64(e, .RDX, .RAX)
		and_r64_imm32(e, .RDX, 0x3F)
		emit_alu_r64_imm32(e, 1, .RDX, 0x80)
		mov_m8_r64(e, .RCX, 1, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_dst))
		add_r64_imm32(e, .RAX, 2)
		mov_m64_r64(e, .RBP, -i32(t_dst), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_cnt))
		add_r64_imm32(e, .RAX, 2)
		mov_m64_r64(e, .RBP, -i32(t_cnt), .RAX)
		emit_jmp(p, adv_l)
		bind_label(p, enc1_l)
		mov_r64_m64(e, .RCX, .RBP, -i32(t_dst))
		mov_m8_r64(e, .RCX, 0, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_dst))
		add_r64_imm32(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(t_dst), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_cnt))
		add_r64_imm32(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(t_cnt), .RAX)
	}
	bind_label(p, adv_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(t_idx))
	mov_r64_m64(e, .RCX, .RBP, -i32(t_w))
	add_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .RBP, -i32(t_idx), .RAX)
	emit_jmp(p, cond_l)

	bind_label(p, done_l)
	if dst_kind == .CString {
		mov_r64_m64(e, .RCX, .RBP, -i32(t_dst))
		xor_r32_r32(e, .RAX, .RAX)
		if dst_enc == 1 {
			mov_m16_r64(e, .RCX, 0, .RAX)
		} else {
			mov_m8_r64(e, .RCX, 0, .RAX)
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(t_base))
		add_r64_imm32(e, .RAX, 16)
	} else {
		mov_r64_m64(e, .RAX, .RBP, -i32(t_base))
		mov_r64_m64(e, .RCX, .RBP, -i32(t_cnt))
		mov_m64_r64(e, .RAX, 8, .RCX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t_base))
	}
}

@(private)
lane_scalar_kind :: proc(k: types.Kind) -> bool {
	return types.is_integer_kind(k) || k == .Bool || k == .F16 || k == .F32 || k == .F64
}

emit_conversion :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	if expr.or_index == 2 && expr.left != nil && expr.left.kind == .Field && expr.left.left != nil {
		// #soa slice/dynamic column used as a slice: build the header
		// from the column pointer slot and the SOA length slot.
		field_c := expr.left
		parent_c := field_c.left.type
		if types.kind_of(tt, parent_c) == .Pointer {
			parent_c = types.elem_of(tt, parent_c)
		}
		parent_c = strip_distinct_mat(tt, parent_c)
		temp_c := alloc_temp(p, 16)
		emit_expr(p, field_c.left)
		base_slot_c := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(base_slot_c), .RAX)
		mov_r64_m64(e, .RCX, .RBP, -i32(base_slot_c))
		mov_r64_m64(e, .RCX, .RCX, i32(field_c.field_offset))
		mov_m64_r64(e, .RBP, -i32(temp_c), .RCX)
		mov_r64_m64(e, .RCX, .RBP, -i32(base_slot_c))
		mov_r64_m64(e, .RCX, .RCX, i32(types.soa_len_offset(tt, parent_c)))
		mov_m64_r64(e, .RBP, -i32(temp_c) + 8, .RCX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_c))
		return
	}
	src := types.kind_of(tt, expr.left.type)
	dst := types.kind_of(tt, expr.type)
	if dst == .Union && expr.left.kind == .Nil_Literal && (expr.left.type == types.INVALID || expr.left.type == expr.type) {
		udata := types.union_data(tt, expr.type)
		temp_off := alloc_temp(p, udata.size)
		emit_zero_bytes_at_rbp(p, -i32(temp_off), udata.size)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}
	// Scalar to #simd conversion broadcasts the scalar into every lane.
	if dst == .Simd && src != .Simd && (types.is_integer_kind(src) || src == .F16 || src == .F32 || src == .F64 || src == .Bool) {
		emit_expr(p, expr.left)
		if src == .F16 || src == .F32 || src == .F64 {
			emit_float_bits_to_rax(e, src)
		}
		elem_b := types.elem_of(tt, expr.type)
		lanes_b := types.info_of(tt, expr.type).array_len
		esz_b := types.size_of(tt, elem_b)
		buf_b := alloc_temp(p, lanes_b * esz_b)
		for li_b in 0 ..< lanes_b {
			simd_lane_store(e, esz_b, .RBP, -i32(buf_b) + i32(li_b * esz_b), .RAX)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(buf_b))
		return
	}
	emit_expr(p, expr.left)
	if expr.type == expr.left.type {
		return
	}
	if src == .Matrix && dst == .Matrix {
		// Layout-changing matrix conversion (#row_major <-> column major) or
		// a same-layout copy: move every element to its logical position in
		// the destination layout.
		sinfo_cv := types.info_of(tt, strip_distinct_mat(tt, expr.left.type))
		dinfo_cv := types.info_of(tt, strip_distinct_mat(tt, expr.type))
		if sinfo_cv.elem == dinfo_cv.elem && sinfo_cv.mat_rows == dinfo_cv.mat_rows && sinfo_cv.mat_cols == dinfo_cv.mat_cols {
			if sinfo_cv.mat_row_major == dinfo_cv.mat_row_major {
				return
			}
			esize_cv := types.size_of(tt, sinfo_cv.elem)
			src_slot_cv := alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(src_slot_cv), .RAX)
			dst_slot_cv := alloc_temp(p, types.size_of(tt, expr.type))
			for i_cv in 0 ..< sinfo_cv.mat_rows {
				for j_cv in 0 ..< sinfo_cv.mat_cols {
					mov_r64_m64(e, .R9, .RBP, -i32(src_slot_cv))
					lea_r64_m64(e, .R10, .RBP, -i32(dst_slot_cv))
					soff_cv := mat_storage_off(sinfo_cv, esize_cv, i_cv, j_cv)
					doff_cv := mat_storage_off(dinfo_cv, esize_cv, i_cv, j_cv)
					emit_elem_move(e, .R9, soff_cv, .R10, doff_cv, esize_cv)
				}
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(dst_slot_cv))
			return
		}
	}
	// Procedure values (including distinct proc types) have the same
	// representation; conversions between them are no-ops.
	if src == .Procedure && dst == .Procedure {
		return
	}
	if (src == .String || src == .CString) && (dst == .String || dst == .CString) && types.info_of(tt, expr.left.type).string_encoding != types.info_of(tt, expr.type).string_encoding {
		emit_string_transcode(p, expr)
		return
	}
	if dst == .CString && src == .CString {
		return
	}
	// Endian types hold host-order values in registers; byte swapping happens
	// only at memory boundaries (emit_endian_mem_swap), not in conversions.
	if (dst == .Pointer || dst == .Multi_Pointer) && (src == .Pointer || src == .Multi_Pointer || src == .Rawptr) {
		return
	}
	if dst == .Rawptr {
		if src == .Slice || src == .String || src == .Dynamic {
			mov_r64_m64(e, .RAX, .RAX, 0)
		}
		return
	}
	if dst == .String && src == .String {
		return
	}
	if dst == .Slice && src == .Array {
		temp_off := alloc_temp(p, 16)
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		if types.info_of(tt, expr.left.type).array_len == 0 {
			// Empty slice literals have a nil data pointer in Odin
			// (deleting/freeing them is a no-op, unlike a slice of a
			// zero-length array variable).
			xor_r32_r32(e, .RAX, .RAX)
		}
		mov_m64_r64(e, .RCX, 0, .RAX)
		mov_r64_imm64(e, .RAX, u64(types.info_of(tt, expr.left.type).array_len))
		mov_m64_r64(e, .RCX, 8, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}
	if dst == .String && src == .CString {
		// Build {data, len} header pointing at the cstring bytes (no copy).
		temp_off := alloc_temp(p, 16)
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		mov_m64_r64(e, .RCX, 0, .RAX)
		done_label := new_label(p)
		loop_label := new_label(p)
		xor_r32_r32(e, .RDX, .RDX)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, done_label)
		bind_label(p, loop_label)
		src_u16_sc := types.info_of(tt, expr.left.type).string_encoding == 1
		if src_u16_sc {
			movzx_r64_m16(e, .R8, .RAX, 0)
		} else {
			movzx_r32_m8(e, .R8, .RAX, 0)
		}
		test_r64_r64(e, .R8, .R8)
		emit_jcc(p, .E, done_label)
		add_r64_imm32(e, .RAX, 2 if src_u16_sc else 1)
		add_r64_imm32(e, .RDX, 1)
		emit_jmp(p, loop_label)
		bind_label(p, done_label)
		mov_m64_r64(e, .RCX, 8, .RDX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}
	if (src == .Simd || src == .Array) && (dst == .Simd || dst == .Array) && lane_scalar_kind(types.kind_of(tt, types.elem_of(tt, expr.left.type))) && lane_scalar_kind(types.kind_of(tt, types.elem_of(tt, expr.type))) {
		src_elem_s := types.elem_of(tt, expr.left.type)
		dst_elem_s := types.elem_of(tt, expr.type)
		if src_elem_s == dst_elem_s {
			return
		}
		// Per-lane numeric conversion (e.g. #simd[W]u64 -> #simd[W]u32).
		// Returning the source address here would bitcast instead.
		src_info_s := types.info_of(tt, expr.left.type)
		dst_info_s := types.info_of(tt, expr.type)
		src_kind_s := types.kind_of(tt, src_elem_s)
		dst_kind_s := types.kind_of(tt, dst_elem_s)
		src_esize := types.size_of(tt, src_elem_s)
		dst_esize := types.size_of(tt, dst_elem_s)
		dst_size_s := types.size_of(tt, expr.type)
		temp_s := alloc_temp(p, dst_size_s)
		addr_s := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(addr_s), .RAX)
		emit_zero_bytes_at_rbp(p, -i32(temp_s), dst_size_s)
		lane_count_s := dst_info_s.array_len
		if src_info_s.array_len < lane_count_s {
			lane_count_s = src_info_s.array_len
		}
		for li_s in 0 ..< lane_count_s {
			mov_r64_m64(e, .R8, .RBP, -i32(addr_s))
			src_off_s := i32(li_s * src_esize)
			dst_off_s := i32(li_s * dst_esize)
			src_is_float_s := src_kind_s == .F32 || src_kind_s == .F64 || src_kind_s == .F16
			dst_is_float_s := dst_kind_s == .F32 || dst_kind_s == .F64 || dst_kind_s == .F16
			if src_is_float_s && dst_is_float_s {
				if src_kind_s == .F16 {
					movzx_r64_m16(e, .RAX, .R8, src_off_s)
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM0, .RAX)
				} else {
					emit_load_complex_part(e, src_kind_s == .F64, .XMM0, .R8, src_off_s)
				}
				if src_kind_s == .F64 && dst_kind_s != .F64 { cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0) }
				if src_kind_s == .F32 && dst_kind_s == .F64 { cvtss2sd_xmm_xmm(e, .XMM0, .XMM0) }
				if dst_kind_s == .F16 {
					movd_r32_xmm(e, .RAX, .XMM0)
					emit_f32_to_f16_bits_rax(p)
					mov_m16_r64(e, .RBP, -i32(temp_s) + dst_off_s, .RAX)
				} else {
					emit_store_complex_part(e, dst_kind_s == .F64, .RBP, -i32(temp_s) + dst_off_s, .XMM0)
				}
			} else if dst_is_float_s {
				simd_lane_load(e, src_kind_s, .RAX, .R8, src_off_s)
				emit_normalize_rax(e, src_kind_s)
				if src_kind_s == .U64 || src_kind_s == .Int {
					emit_u64_to_float(p, dst_kind_s != .F64)
				} else if dst_kind_s != .F64 {
					cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
				} else {
					cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
				}
				if dst_kind_s == .F16 {
					movd_r32_xmm(e, .RAX, .XMM0)
					emit_f32_to_f16_bits_rax(p)
					mov_m16_r64(e, .RBP, -i32(temp_s) + dst_off_s, .RAX)
				} else {
					emit_store_complex_part(e, dst_kind_s == .F64, .RBP, -i32(temp_s) + dst_off_s, .XMM0)
				}
			} else if src_is_float_s {
				if src_kind_s == .F16 {
					movzx_r64_m16(e, .RAX, .R8, src_off_s)
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM0, .RAX)
					cvttss2si_r64_xmm(e, .RAX, .XMM0)
				} else {
					emit_load_complex_part(e, src_kind_s == .F64, .XMM0, .R8, src_off_s)
					if src_kind_s == .F32 { cvttss2si_r64_xmm(e, .RAX, .XMM0) } else { cvttsd2si_r64_xmm(e, .RAX, .XMM0) }
				}
				emit_normalize_rax(e, dst_kind_s)
				simd_lane_store(e, dst_esize, .RBP, -i32(temp_s) + dst_off_s, .RAX)
			} else {
				simd_lane_load(e, src_kind_s, .RAX, .R8, src_off_s)
				emit_normalize_rax(e, src_kind_s)
				emit_normalize_rax(e, dst_kind_s)
				simd_lane_store(e, dst_esize, .RBP, -i32(temp_s) + dst_off_s, .RAX)
			}
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_s))
		return
	}
	if types.is_complex(tt, expr.type) && expr.type == expr.left.type {
		return
	}
	if (types.is_quaternion(tt, expr.type) || types.is_complex(tt, expr.type)) && (types.is_quaternion(tt, expr.left.type) || types.is_complex(tt, expr.left.type) || is_int_scalar_kind(src) || src == .F32 || src == .F64 || src == .F16) && expr.type != expr.left.type && (types.is_quaternion(tt, expr.type) || types.is_quaternion(tt, expr.left.type)) && !(types.is_quaternion(tt, expr.type) && types.is_quaternion(tt, expr.left.type) && types.kind_of(tt, types.elem_of(tt, expr.type)) != .F16 && types.kind_of(tt, types.elem_of(tt, expr.left.type)) != .F16) {
		dst_elem_q := types.elem_of(tt, strip_distinct_mat(tt, expr.type))
		dst_kind_q := types.kind_of(tt, dst_elem_q)
		dst_csize := types.size_of(tt, dst_elem_q)
		dst_is_quat_q := types.is_quaternion(tt, expr.type)
		src_is_quat_q := types.is_quaternion(tt, expr.left.type)
		src_is_cplx_q := types.is_complex(tt, expr.left.type)
		src_elem_q := types.INVALID
		src_kind_q := types.Kind.Invalid
		src_csize_q := 0
		src128_q := false
		if src_is_quat_q || src_is_cplx_q {
			src_elem_q = types.elem_of(tt, strip_distinct_mat(tt, expr.left.type))
			src_kind_q = types.kind_of(tt, src_elem_q)
			src_csize_q = types.size_of(tt, src_elem_q)
			src128_q = src_kind_q == .F64
		}
		dst_temp_q := alloc_temp(p, types.size_of(tt, expr.type))
		src_addr_q := alloc_temp(p, 8)
		scalar_t_q := alloc_temp(p, 8)
		if src_is_quat_q || src_is_cplx_q {
			mov_m64_r64(e, .RBP, -i32(src_addr_q), .RAX)
		} else {
			emit_store_value_at_rbp(p, expr.left.type, -i32(scalar_t_q))
		}
		emit_zero_bytes_at_rbp(p, -i32(dst_temp_q), types.size_of(tt, expr.type))
		ncomp_q := 4 if dst_is_quat_q else 2
		for logical_q in 0 ..< ncomp_q {
			// Load logical comp (w,x,y,z) into XMM0 as f64-work (F16 loads give f32 then widened when dst is F64).
			loaded_q := true
			if src_is_quat_q {
				slot_q := 3 if logical_q == 0 else logical_q - 1
				mov_r64_m64(e, .R8, .RBP, -i32(src_addr_q))
				quat_part_load(p, .R8, i32(slot_q * src_csize_q), src_kind_q)
			} else if src_is_cplx_q {
				if logical_q < 2 {
					mov_r64_m64(e, .R8, .RBP, -i32(src_addr_q))
					emit_load_complex_part(e, src128_q, .XMM0, .R8, i32(logical_q * src_csize_q))
				} else {
					loaded_q = false
				}
			} else {
				// scalar source: only real comp nonzero
				if logical_q == 0 {
					if src == .F16 {
						quat_part_load(p, .RBP, -i32(scalar_t_q), .F16)
						cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
					} else if src == .F32 {
						emit_load_complex_part(e, false, .XMM0, .RBP, -i32(scalar_t_q))
						cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
					} else if src == .F64 {
						emit_load_complex_part(e, true, .XMM0, .RBP, -i32(scalar_t_q))
					} else if src == .U64 {
						mov_r64_m64(e, .RAX, .RBP, -i32(scalar_t_q))
						emit_u64_to_float(p, false)
					} else {
						simd_lane_load(e, src, .RAX, .RBP, -i32(scalar_t_q))
						cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
					}
				} else {
					loaded_q = false
				}
			}
			if !loaded_q {
				xor_r32_r32(e, .RAX, .RAX)
				movd_xmm_r32(e, .XMM0, .RAX)
				if dst_kind_q == .F64 { movq_xmm_r64(e, .XMM0, .RAX) }
			}
			// Convert XMM0 to dst element width.
			src_is64_work := src128_q || (src_is_quat_q && src_kind_q == .F64) || (!src_is_quat_q && !src_is_cplx_q)
			if dst_kind_q == .F64 && !src_is64_work {
				cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			} else if dst_kind_q != .F64 && src_is64_work {
				cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
			}
			dst_slot_q := logical_q
			if dst_is_quat_q {
				dst_slot_q = 3 if logical_q == 0 else logical_q - 1
			}
			quat_part_store(p, .RBP, -i32(dst_temp_q) + i32(dst_slot_q * dst_csize), dst_kind_q)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(dst_temp_q))
		return
	}
	dst_elem_cx := types.elem_of(tt, strip_distinct_mat(tt, expr.type)) if types.is_complex(tt, expr.type) else types.INVALID
	src_elem_cx := types.elem_of(tt, strip_distinct_mat(tt, expr.left.type)) if types.is_complex(tt, expr.left.type) else types.INVALID
	if types.is_complex(tt, expr.type) && types.is_complex(tt, expr.left.type) && (types.kind_of(tt, dst_elem_cx) == .F16 || types.kind_of(tt, src_elem_cx) == .F16) {
		dst_elem_c := dst_elem_cx
		src_elem_c := src_elem_cx
		temp_cc := alloc_temp(p, types.size_of(tt, expr.type))
		addr_cc := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(addr_cc), .RAX)
		for part_i in 0 ..< 2 {
			mov_r64_m64(e, .R8, .RBP, -i32(addr_cc))
			if types.kind_of(tt, src_elem_c) == .F16 {
				movzx_r64_m16(e, .RAX, .R8, i32(part_i * 2))
				emit_f16_to_f32_bits_rax(p)
				movd_xmm_r32(e, .XMM0, .RAX)
				if types.kind_of(tt, dst_elem_c) == .F64 { cvtss2sd_xmm_xmm(e, .XMM0, .XMM0) }
			} else if types.kind_of(tt, src_elem_c) == .F64 {
				movsd_xmm_m64(e, .XMM0, .R8, i32(part_i * 8))
				if types.kind_of(tt, dst_elem_c) != .F64 { cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0) }
			} else {
				movss_xmm_m32(e, .XMM0, .R8, i32(part_i * 4))
				if types.kind_of(tt, dst_elem_c) == .F64 { cvtss2sd_xmm_xmm(e, .XMM0, .XMM0) }
			}
			if types.kind_of(tt, dst_elem_c) == .F16 {
				movd_r32_xmm(e, .RAX, .XMM0)
				emit_f32_to_f16_bits_rax(p)
				mov_m16_r64(e, .RBP, -i32(temp_cc) + i32(part_i * 2), .RAX)
			} else if types.kind_of(tt, dst_elem_c) == .F64 {
				movsd_m64_xmm(e, .RBP, -i32(temp_cc) + i32(part_i * 8), .XMM0)
			} else {
				movss_m32_xmm(e, .RBP, -i32(temp_cc) + i32(part_i * 4), .XMM0)
			}
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_cc))
		return
	}
	if types.is_complex(tt, expr.type) && types.is_complex(tt, expr.left.type) {
		// Convert between complex64 and complex128 component-wise.
		dst128 := dst == .Complex128
		src128 := src == .Complex128
		temp_off := alloc_temp(p, types.size_of(tt, expr.type))
		emit_load_complex_part(e, src128, .XMM0, .RAX, 0)
		emit_load_complex_part(e, src128, .XMM1, .RAX, i32(8 if src128 else 4))
		if src128 && !dst128 {
			cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
			cvtsd2ss_xmm_xmm(e, .XMM1, .XMM1)
		} else if !src128 && dst128 {
			cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			cvtss2sd_xmm_xmm(e, .XMM1, .XMM1)
		}
		lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
		emit_store_complex_part(e, dst128, .RCX, 0, .XMM0)
		emit_store_complex_part(e, dst128, .RCX, i32(8 if dst128 else 4), .XMM1)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}
	if types.is_complex(tt, expr.type) && types.kind_of(tt, dst_elem_cx) == .F16 {
		temp_nc := alloc_temp(p, 4)
		if src == .F32 || src == .F64 {
			if src == .F64 { cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0) }
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
		} else if src == .F16 {
			and_r64_imm32(e, .RAX, 0xFFFF)
		} else if src == .U64 {
			emit_u64_to_float(p, true)
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
		} else if is_int_scalar_kind(src) {
			cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
		} else {
			unreachable()
		}
		mov_m16_r64(e, .RBP, -i32(temp_nc), .RAX)
		xor_r32_r32(e, .RAX, .RAX)
		mov_m16_r64(e, .RBP, -i32(temp_nc) + 2, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_nc))
		return
	}
	if types.is_complex(tt, expr.type) {
		// Numeric -> complex: real component from converted source, imag = 0.
		temp_off := alloc_temp(p, types.size_of(tt, expr.type))
		if src == .F32 || src == .F64 {
			// xmm0 already holds the real component.
		} else if src == .F16 {
			// A half is a raw 16-bit pattern: widen it through f32 like every
			// other f16 -> f32 conversion (M8.181). Feeding the bits to
			// cvtsi2ss/sd as an integer made complex128(f16(1.5)) 15872+0i.
			and_r64_imm32(e, .RAX, 0xFFFF)
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
			if types.elem_of(tt, expr.type) == types.F64 {
				cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			}
		} else if src == .U64 {
			emit_u64_to_float(p, types.elem_of(tt, expr.type) == types.F32)
		} else if types.elem_of(tt, expr.type) == types.F32 {
			cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
		} else {
			cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
		}
		if src == .F64 && types.elem_of(tt, expr.type) == types.F32 {
			cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
		} else if src == .F32 && types.elem_of(tt, expr.type) == types.F64 {
			cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
		}
		emit_store_complex_part(e, types.elem_of(tt, expr.type) == types.F64, .RBP, -i32(temp_off), .XMM0)
		xor_r32_r32(e, .RAX, .RAX)
		comp := types.size_of(tt, types.elem_of(tt, expr.type))
		if comp == 4 {
			mov_m32_r64(e, .RBP, -i32(temp_off) + 4, .RAX)
		} else {
			mov_m64_r64(e, .RBP, -i32(temp_off) + 8, .RAX)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}
	if types.is_quaternion(tt, expr.type) && types.is_quaternion(tt, expr.left.type) && expr.type != expr.left.type {
		dst_elem_q := types.elem_of(tt, strip_distinct_mat(tt, expr.type))
		src_elem_q := types.elem_of(tt, strip_distinct_mat(tt, expr.left.type))
		dst_comp_q := types.size_of(tt, dst_elem_q)
		src_comp_q := types.size_of(tt, src_elem_q)
		dst64_q := dst_comp_q == 8
		src64_q := src_comp_q == 8
		temp_off_q := alloc_temp(p, types.size_of(tt, expr.type))
		mov_r64_r64(e, .R10, .RAX)
		for ci_q in 0 ..< 4 {
			emit_load_complex_part(e, src64_q, .XMM0, .R10, i32(ci_q * src_comp_q))
			if src64_q && !dst64_q {
				cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
			} else if !src64_q && dst64_q {
				cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			}
			emit_store_complex_part(e, dst64_q, .RBP, -i32(temp_off_q) + i32(ci_q*dst_comp_q), .XMM0)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_q))
		return
	}
	if types.is_complex(tt, expr.left.type) {
		// Complex -> numeric: load the real component and fall through with
		// `src` rewritten to the component float kind.
		emit_load_complex_part(e, src == .Complex128, .XMM0, .RAX, 0)
		src = types.kind_of(tt, types.elem_of(tt, expr.left.type))
	}
	if dst == .Simd && src != .Simd {
		// Scalar -> SIMD broadcast conversion.
		dst_info := types.info_of(tt, expr.type)
		elem_id := dst_info.elem
		elem_kind := types.kind_of(tt, elem_id)
		elem_size := types.size_of(tt, elem_id)
		lanes := dst_info.array_len
		size := types.size_of(tt, expr.type)
		temp_off := alloc_temp(p, size)
		if elem_kind == .F32 || elem_kind == .F64 {
			want64 := elem_kind == .F64
			if src == .F64 {
				if !want64 { cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0) }
			} else if src == .F32 {
				if want64 { cvtss2sd_xmm_xmm(e, .XMM0, .XMM0) }
			} else if src == .U64 {
				emit_u64_to_float(p, !want64)
			} else if is_int_scalar_kind(src) || src == .Bool || src == .Pointer || src == .Multi_Pointer || src == .Rawptr || src == .CString {
				if want64 { cvtsi2sd_xmm_r64(e, .XMM0, .RAX) } else { cvtsi2ss_xmm_r64(e, .XMM0, .RAX) }
			} else {
				unreachable()
			}
			for li in 0 ..< lanes {
				if want64 {
					movsd_m64_xmm(e, .RBP, -i32(temp_off) + i32(li * elem_size), .XMM0)
				} else {
					movss_m32_xmm(e, .RBP, -i32(temp_off) + i32(li * elem_size), .XMM0)
				}
			}
		} else {
			if src == .F32 {
				cvttss2si_r64_xmm(e, .RAX, .XMM0)
			} else if src == .F64 {
				cvttsd2si_r64_xmm(e, .RAX, .XMM0)
			}
			emit_normalize_rax(e, elem_kind)
			for li in 0 ..< lanes {
				emit_store_int_reg_to_mem(e, elem_kind, .RBP, -i32(temp_off) + i32(li * elem_size), .RAX)
			}
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}
	if dst == .Any {
		src_type := expr.left.type
		header_off := alloc_temp(p, 16)
		// Odin's implicit `any` conversion aliases an addressable lvalue; this
		// is required by reflection helpers such as set_union_variant_typeid.
		// A bit-field member is not addressable: its masked value is
		// materialized in a temp instead of aliasing the raw storage.
		is_bit_field_any := expr.left.kind == .Field && expr.left.bit_width > 0
		is_lvalue_any := false
		if !p.in_multi_assign {
			#partial switch expr.left.kind {
			case .Local, .Global, .Field:
				is_lvalue_any = !is_bit_field_any
			case .Deref:
				// A load intrinsic's result is a value: box a copy of it.
				is_lvalue_any = !is_bit_field_any && !expr.left.is_load_result
			case .Index:
				is_lvalue_any = types.kind_of(tt, expr.left.left.type) != .Map
			}
		}
		if is_lvalue_any {
			emit_lvalue_addr(p, expr.left)
		} else {
			storage_off := alloc_temp(p, types.size_of(tt, src_type))
			if is_bit_field_any {
				emit_expr(p, expr.left)
			}
			emit_store_value_at_rbp(p, src_type, -i32(storage_off))
			lea_r64_m64(e, .RAX, .RBP, -i32(storage_off))
		}
		lea_r64_m64(e, .RCX, .RBP, -i32(header_off))
		mov_m64_r64(e, .RCX, 0, .RAX)
		mov_r64_imm64(e, .RAX, u64(src_type))
		mov_m64_r64(e, .RCX, 8, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(header_off))
		return
	}
	if dst == .Union {
		src_type := expr.left.type
		udata := types.union_data(tt, expr.type)
		temp_off := alloc_temp(p, udata.size)
		// The value is still live in RAX (and RDX for a 128-bit source): zero the
		// slot with a scratch register that is not part of the result.
		emit_zero_bytes_at_rbp_with_reg(p, -i32(temp_off), udata.size, .RCX)
		done_label := -1
		if udata.shared_nil {
			done_label = new_label(p)
			if !emit_source_nil_branch(p, src_type, done_label) {
				done_label = -1
			}
		}
		emit_store_value_at_rbp(p, src_type, -i32(temp_off))
		tag := union_variant_tag(tt, expr.type, src_type)
				mov_r64_imm64(e, .RAX, tag)
		emit_store_union_tag(e, tt, expr.type, .RBP, -i32(temp_off), .RAX)
		if done_label >= 0 {
			bind_label(p, done_label)
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return
	}
	if types.is_aggregate(tt, expr.type) && types.is_aggregate(tt, expr.left.type) && types.size_of(tt, expr.type) == types.size_of(tt, expr.left.type) {
		// Aggregate-to-aggregate conversion (e.g. distinct array/struct
		// retag): copy the bytes into a fresh temp.
		agg_temp := alloc_temp(p, types.size_of(tt, expr.type))
		emit_copy_bytes_to(e, types.size_of(tt, expr.type), .RBP, -i32(agg_temp))
		lea_r64_m64(e, .RAX, .RBP, -i32(agg_temp))
		return
	}
	if dst == .Bool {
		if src == .F32 || src == .F64 {
			emit_float_bits_to_rax(e, src)
		}
		test_r64_r64(e, .RAX, .RAX)
		emit_bool_from_flags(e, .NE)
		return
	}
	switch dst {
	case .Bit_Set:
		emit_mask_bits(p, expr.type)
	case .Int, .U8, .I8, .I16, .I32, .I64, .U16, .U32, .U64, .Typeid, .I128, .U128:
		if (dst == .I128 || dst == .U128) && (src == .F32 || src == .F64 || src == .F16) {
			if src == .F32 {
				cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			} else if src == .F16 {
				emit_f16_to_f32_bits_rax(p)
				movd_xmm_r32(e, .XMM0, .RAX)
				cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
			}
			emit_f64x_to_i128(p, dst == .I128)
		} else {
			is_float_src := src == .F32 || src == .F64 || src == .F16
			if src == .F32 {
				cvttss2si_r64_xmm(e, .RAX, .XMM0)
			} else if src == .F64 {
				cvttsd2si_r64_xmm(e, .RAX, .XMM0)
			} else if src == .F16 {
				emit_f16_to_f32_bits_rax(p)
				movd_xmm_r32(e, .XMM0, .RAX)
				cvttss2si_r64_xmm(e, .RAX, .XMM0)
			}
			// Integer-to-integer conversions wrap/truncate to the target width and
			// re-establish the canonical sign/zero extension. A float source's
			// 64-bit result always needs that; a canonical integer source already
			// in the target's range needs nothing (see conversion_needs_normalize).
			if is_float_src || conversion_needs_normalize(src, dst) {
				emit_normalize_rax(e, dst)
			}
			if dst == .U128 || dst == .I128 {
				if src == .I128 || src == .U128 {
					// high word already in RDX from the source expression
				} else if types.is_signed_integer(tt, expr.left.type) {
					mov_r64_r64(e, .RDX, .RAX)
					sar_r64_imm8(e, .RDX, 63)
				} else {
					xor_r32_r32(e, .RDX, .RDX)
				}
			}
		}
	case .F16:
		if src == .I128 || src == .U128 {
			emit_i128_to_f64(p, src == .I128)
			cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
		} else if src == .F16 {
			and_r64_imm32(e, .RAX, 0xFFFF)
		} else if src == .F64 || src == .F32 {
			if src == .F64 { cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0) }
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
		} else {
			if src == .Bool || src == .Pointer || src == .Multi_Pointer || src == .Rawptr || src == .CString {
				cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
			} else if src == .U64 {
				emit_u64_to_float(p, true)
			} else if is_int_scalar_kind(src) {
				cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
			} else {
				unreachable()
			}
			movd_r32_xmm(e, .RAX, .XMM0)
			emit_f32_to_f16_bits_rax(p)
		}
	case .F32:
		if src == .I128 || src == .U128 {
			emit_i128_to_f64(p, src == .I128)
			cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
		} else if src == .F64 {
			cvtsd2ss_xmm_xmm(e, .XMM0, .XMM0)
		} else if src == .F16 {
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
		} else if src == .F32 {
		} else if src == .U64 {
			emit_u64_to_float(p, true)
		} else if is_int_scalar_kind(src) {
			cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
		} else {
			unreachable()
		}
	case .F64:
		if src == .I128 || src == .U128 {
			emit_i128_to_f64(p, src == .I128)
		} else if src == .F32 {
			cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
		} else if src == .F16 {
			emit_f16_to_f32_bits_rax(p)
			movd_xmm_r32(e, .XMM0, .RAX)
			cvtss2sd_xmm_xmm(e, .XMM0, .XMM0)
		} else if src == .F64 {
		} else if src == .U64 {
			emit_u64_to_float(p, false)
		} else if is_int_scalar_kind(src) {
			cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
		} else {
			unreachable()
		}
	case .CString:
		// Pointer-valued sources already hold the address in RAX (string
		// sources arrive as .To_CString from the checker).
		return
	case .Invalid, .Void, .Bool, .Pointer, .Multi_Pointer, .Array, .Struct, .String, .Slice, .Procedure, .Rawptr, .Any, .Union, .Complex64, .Complex128, .Simd, .Dynamic, .Context, .Map, .Quaternion64, .Quaternion128, .Quaternion256, .Matrix, .Soa, .Soa_Pointer:
		unreachable()
	}
}

@(private)
emit_zero_through_out_slot :: proc(p: ^Proc_Builder, type_id: types.ID, dst_off: i32) {
	e := &p.m.e
	mov_r64_m64(e, .RCX, .RBP, -i32(p.out_ptr_offset))
	if dst_off != 0 {
		add_r64_imm32(e, .RCX, u32(dst_off))
	}
	size := types.size_of(&p.m.program.types, type_id)
	if size >= 32 {
		emit_zero_fill_at(p, .RCX, 0, size)
		return
	}
	xor_r32_r32(e, .RAX, .RAX)
	off := 0
	for off + 8 <= size {
		mov_m64_r64(e, .RCX, i32(off), .RAX)
		off += 8
	}
	for off < size {
		mov_m8_r64(e, .RCX, i32(off), .RAX)
		off += 1
	}
}

@(private)
emit_box_union_value :: proc(p: ^Proc_Builder, err_type: types.ID, union_type: types.ID, err_temp_off: int) {
	e := &p.m.e
	tt := &p.m.program.types
	udata := types.union_data(tt, union_type)
	temp_off := alloc_temp(p, udata.size)
	emit_zero_bytes_at_rbp(p, -i32(temp_off), udata.size)
	done_label := -1
	if udata.shared_nil {
		done_label = new_label(p)
		ekind := types.kind_of(tt, err_type)
		if ekind == .I128 || ekind == .U128 {
			mov_r64_m64(e, .RAX, .RBP, -i32(err_temp_off))
			mov_r64_m64(e, .RCX, .RBP, -i32(err_temp_off) + 8)
			or_r64_r64(e, .RAX, .RCX)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, done_label)
		} else if is_int_scalar_kind(ekind) {
			// Return buffers may have stale high bytes after narrow (enum/bool)
			// values; load using the value's actual width before testing nil.
			emit_load_value_from_rbp(p, err_type, -i32(err_temp_off))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, done_label)
		} else if ekind == .Pointer || ekind == .Multi_Pointer || ekind == .Rawptr || ekind == .CString || ekind == .Procedure || ekind == .Typeid || ekind == .Map || ekind == .Bit_Set {
			mov_r64_m64(e, .RAX, .RBP, -i32(err_temp_off))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, done_label)
		} else if ekind == .String || ekind == .Slice || ekind == .Dynamic {
			mov_r64_m64(e, .RCX, .RBP, -i32(err_temp_off))
			test_r64_r64(e, .RCX, .RCX)
			emit_jcc(p, .E, done_label)
		} else if ekind == .Union {
			emit_load_union_tag(e, tt, err_type, .RAX, .RBP, -i32(err_temp_off))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, done_label)
		} else {
			done_label = -1
		}
	}
	emit_copy_rbp_to_rbp(e, -i32(err_temp_off), -i32(temp_off), types.size_of(tt, err_type))
	tag_b := union_variant_tag(tt, union_type, err_type)
	mov_r64_imm64(e, .RAX, tag_b)
	emit_store_union_tag(e, tt, union_type, .RBP, -i32(temp_off), .RAX)
	if done_label >= 0 {
		bind_label(p, done_label)
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
}

@(private)
emit_multi_or_return_check :: proc(p: ^Proc_Builder, call: ^checked.Expr, res_off: int, or_err_index: int, or_action: u8 = 1, or_label: string = "") {
	e := &p.m.e
	tt := &p.m.program.types
	nret := 1
	if call.callee >= 0 {
		nret = len(p.m.program.procs[call.callee].returns)
	} else if call.kind == .Append {
		nret = 2
	} else if call.kind == .Make && call.or_index == 1 {
		nret = 2
	} else if call.kind == .Overflow_Op {
		nret = 2
	} else if call.kind == .Type_Assert {
		nret = 2
	} else if call.kind == .Address_Of && call.or_index == 1 {
		nret = 2
	} else if call.kind == .Atomic && call.or_index == 6 {
		nret = 2
	} else {
		nret = len(types.proc_data(tt, call.left.type).returns)
	}
	err_type := call_return_type_at(p, call, nret - 1)
	err_temp_off := alloc_temp(p, types.size_of(tt, err_type))
	cursor := 0
	err_slot_off := 0
	for i in 0 ..< nret {
		slot := return_slot_offset(tt, call_return_type_at(p, call, i), &cursor)
		if i == nret - 1 {
			err_slot_off = slot
		}
	}
	emit_load_value_from_rbp(p, err_type, -i32(res_off) + i32(err_slot_off))
	emit_store_value_at_rbp(p, err_type, -i32(err_temp_off))
	ok_label := new_label(p)
	err_kind := types.kind_of(tt, err_type)
	if err_kind == .Union {
		emit_load_union_tag(e, tt, err_type, .RAX, .RBP, -i32(err_temp_off))
	} else if is_aggregate_type(p, err_type) {
		mov_r64_m64(e, .RAX, .RBP, -i32(err_temp_off))
		mov_r64_m64(e, .RCX, .RAX, 0)
		mov_r64_m64(e, .RAX, .RAX, 8)
		or_r64_r64(e, .RAX, .RCX)
	} else {
		emit_load_value_from_rbp(p, err_type, -i32(err_temp_off))
	}
	test_r64_r64(e, .RAX, .RAX)
	if err_kind == .Bool {
		emit_jcc(p, .NE, ok_label)
	} else {
		emit_jcc(p, .E, ok_label)
	}
	if or_action == 2 {
		assert(len(p.loops) > 0)
		tb_idx_m := -1
		if or_label != "" {
			for ti_bm := len(p.loops) - 1; ti_bm >= 0; ti_bm -= 1 {
				if p.loops[ti_bm].label == or_label { tb_idx_m = ti_bm; break }
			}
		} else {
			// Like `break`: skip labeled if/block targets.
			for ti_bm := len(p.loops) - 1; ti_bm >= 0; ti_bm -= 1 {
				if p.loops[ti_bm].unlabeled_break { tb_idx_m = ti_bm; break }
			}
		}
		assert(tb_idx_m >= 0)
		target_bm := p.loops[tb_idx_m]
		emit_defers_above(p, target_bm.defer_mark, call.pos)
		emit_jmp(p, target_bm.break_label)
	} else if or_action == 3 {
		idx_bm := len(p.loops) - 1
		if or_label != "" {
			for ti_bm2 := len(p.loops) - 1; ti_bm2 >= 0; ti_bm2 -= 1 {
				if !p.loops[ti_bm2].is_switch && p.loops[ti_bm2].label == or_label { idx_bm = ti_bm2; break }
			}
		} else {
			for idx_bm >= 0 && p.loops[idx_bm].is_switch { idx_bm -= 1 }
		}
		assert(idx_bm >= 0)
		target_bm2 := p.loops[idx_bm]
		emit_defers_above(p, target_bm2.defer_mark, call.pos)
		emit_jmp(p, target_bm2.continue_label)
	} else {
		emit_or_return_error(p, err_type, or_err_index, err_temp_off)
	}
	bind_label(p, ok_label)
}

@(private)
emit_or_return_error :: proc(p: ^Proc_Builder, err_type: types.ID, err_index: int, err_temp_off: int) {
	e := &p.m.e
	tt := &p.m.program.types
	if p.is_multi_return {
		for ret, i in p.procedure.returns {
			dst_off := i32(p.return_offsets[i])
			if i == err_index {
				if types.kind_of(tt, ret.type) == .Union && ret.type != err_type {
					emit_box_union_value(p, err_type, ret.type, err_temp_off)
				} else {
					emit_load_value_from_rbp(p, ret.type, -i32(err_temp_off))
				}
				emit_store_value_via_ptr_slot(p, ret.type, -i32(p.out_ptr_offset), dst_off)
				if ret.local >= 0 {
					// Defers below must observe the named error result.
					if types.kind_of(tt, ret.type) == .Union && ret.type != err_type {
						emit_box_union_value(p, err_type, ret.type, err_temp_off)
					} else {
						emit_load_value_from_rbp(p, ret.type, -i32(err_temp_off))
					}
					emit_store_value_at_rbp(p, ret.type, local_disp_of(p, ret.local))
				}
			} else if ret.local >= 0 {
				emit_load_value_from_rbp(p, ret.type, local_disp_of(p, ret.local))
				emit_store_value_via_ptr_slot(p, ret.type, -i32(p.out_ptr_offset), dst_off)
			} else {
				emit_zero_through_out_slot(p, ret.type, dst_off)
			}
		}
		emit_defers_above(p, 0)
		emit_epilogue(p)
		return
	}
	ret_type := p.return_type
	ret_kind := types.kind_of(tt, ret_type)
	if len(p.procedure.returns) == 1 && p.procedure.returns[0].local >= 0 {
		// Defers below must observe the named error result.
		if ret_type != err_type && ret_kind == .Union {
			emit_box_union_value(p, err_type, ret_type, err_temp_off)
		} else {
			emit_load_value_from_rbp(p, ret_type, -i32(err_temp_off))
		}
		emit_store_value_at_rbp(p, ret_type, local_disp_of(p, p.procedure.returns[0].local))
	}
	emit_defers_above(p, 0)
	boxed_ptr := false
	if ret_type != err_type && ret_kind == .Union {
		emit_box_union_value(p, err_type, ret_type, err_temp_off)
		boxed_ptr = true
	}
	is_agg_ret := ret_kind == .Struct || ret_kind == .Array || ret_kind == .Union || ret_kind == .Complex64 || ret_kind == .Complex128 || ret_kind == .Simd || ret_kind == .Dynamic || ret_kind == .Map || ret_kind == .Quaternion64 || ret_kind == .Quaternion128 || ret_kind == .Quaternion256 || ret_kind == .Soa || ret_kind == .Matrix || (ret_kind == .Bit_Set && types.size_of(tt, ret_type) > 16)
	if is_agg_ret {
		if boxed_ptr {
			// RAX already points at the boxed union temp.
		} else if ret_type == err_type {
			lea_r64_m64(e, .RAX, .RBP, -i32(err_temp_off))
		} else {
			emit_load_value_from_rbp(p, ret_type, -i32(err_temp_off))
		}
		size := types.size_of(tt, ret_type)
		if p.uses_sret {
			mov_r64_m64(e, .RCX, .RBP, -i32(p.sret_offset))
			emit_copy_bytes(e, size)
			mov_r64_m64(e, .RAX, .RBP, -i32(p.sret_offset))
		} else {
			ret_temp := alloc_temp_aligned(p, size, types.align_of(tt, ret_type))
			emit_copy_bytes_to(e, size, .RBP, -i32(ret_temp))
			classes, words := classify_aggregate(tt, ret_type)
			words_map, _, _ := map_aggregate_words(classes, words)
			for w in 0 ..< words {
				disp := i32(w * 8)
				wm := words_map[w]
				if wm.reg < 0 {
					continue
				} else if wm.is_float {
					if wm.high {
						movhps_xmm_m64(e, Xmm(u8(wm.reg)), .RBP, -i32(ret_temp) + disp)
					} else {
						mov_r64_m64(e, .R8, .RBP, -i32(ret_temp) + disp)
						movq_xmm_r64(e, Xmm(u8(wm.reg)), .R8)
					}
				} else {
					if wm.reg == 0 {
						mov_r64_m64(e, .RAX, .RBP, -i32(ret_temp) + disp)
					} else {
						mov_r64_m64(e, .RDX, .RBP, -i32(ret_temp) + disp)
					}
				}
			}
		}
	} else if ret_kind == .String || ret_kind == .Slice || ret_kind == .Any || ret_kind == .Soa_Pointer {
		mov_r64_m64(e, .RAX, .RBP, -i32(err_temp_off))
		mov_r64_m64(e, .RDX, .RBP, -i32(err_temp_off) + 8)
	} else if ret_kind == .I128 || ret_kind == .U128 || bitset_is_pair(tt, p.return_type) {
		mov_r64_m64(e, .RAX, .RBP, -i32(err_temp_off))
		mov_r64_m64(e, .RDX, .RBP, -i32(err_temp_off) + 8)
	} else if is_float_kind(ret_kind) {
		emit_load_float_at_reg(e, ret_kind, .RBP, -i32(err_temp_off))
	} else {
		emit_load_value_from_rbp(p, ret_type, -i32(err_temp_off))
	}
	emit_epilogue(p)
}

@(private)
emit_abort_with_message :: proc(p: ^Proc_Builder, bytes: []u8) {
	e := &p.m.e
	str_off := len(p.m.rodata)
	for b in bytes {
		append(&p.m.rodata, b)
	}
	append(&p.m.rodata, 0)
	lea_off := lea_rax_rip(e)
	append(&p.m.relocations, elf.Relocation{
		offset = u64(lea_off), kind = .PC32, target = .Rodata, addend = i64(str_off) - 4,
	})
	mov_r64_r64(e, .RSI, .RAX)
	mov_r32_imm32(e, .RDI, 2)
	mov_r32_imm32(e, .RDX, u32(len(bytes)))
	mov_r32_imm32(e, .RAX, 1) // SYS_write
	syscall(e)
	mov_r32_imm32(e, .RDI, 1)
	mov_r32_imm32(e, .RAX, 60) // SYS_exit
	syscall(e)
	ud2(e)
}

// Write the message to stderr and trap with an illegal instruction, the way
// the reference runtime's bounds/assert traps do (a signal the test runner
// can catch, unlike emit_abort_with_message's exit).
@(private)
emit_trap_with_message :: proc(p: ^Proc_Builder, bytes: []u8) {
	e := &p.m.e
	str_off := len(p.m.rodata)
	for b in bytes {
		append(&p.m.rodata, b)
	}
	append(&p.m.rodata, 0)
	lea_off := lea_rax_rip(e)
	append(&p.m.relocations, elf.Relocation{
		offset = u64(lea_off), kind = .PC32, target = .Rodata, addend = i64(str_off) - 4,
	})
	mov_r64_r64(e, .RSI, .RAX)
	mov_r32_imm32(e, .RDI, 2)
	mov_r32_imm32(e, .RDX, u32(len(bytes)))
	mov_r32_imm32(e, .RAX, 1) // SYS_write
	syscall(e)
	ud2(e)
}

// Copy RDX bytes from [RAX] to [RCX]. When the destination is above the
// source the copy runs backwards, so an overlapping range (an LZ match whose
// distance is below its length) reads every source byte before it is
// overwritten; otherwise it runs forwards. Large forward copies use
// `rep movsb` (ERMS/FSRM turn it into wide block moves in hardware); medium
// ones copy eight bytes per iteration and finish the tail with one
// overlapping word move; the tail of a small copy is 4/2/1. The backwards
// path is eight bytes per iteration with a byte-wise remainder. This is the
// variable-size memory primitive behind copy/mem_copy/mem_move, append
// growth and aggregate assignment, so it must not degrade to one byte per
// iteration. Post-state matches the old byte loop: RAX/RCX advanced by the
// size (walked back to the start on the backwards path), RDX zero, R8 used
// (plus RSI/RDI/RCX on the `rep movsb` path).
@(private)
emit_runtime_byte_copy :: proc(p: ^Proc_Builder) {
	e := &p.m.e
	word_loop := new_label(p)
	tail4 := new_label(p)
	tail2 := new_label(p)
	fwd_tail := new_label(p)
	done_label := new_label(p)
	small_label := new_label(p)
	back_start := new_label(p)
	back_loop := new_label(p)
	back_tail := new_label(p)
	// dst > src: backwards (the only case where a forward copy can clobber
	// source bytes it has not read yet).
	cmp_r64_r64(e, .RCX, .RAX)
	emit_jcc(p, .A, back_start)
	cmp_r64_imm32(e, .RDX, 128)
	emit_jcc(p, .B, small_label)
	// rep movsb: RSI/RDI are caller-saved scratch in emitted code, but save
	// them anyway so this stays a drop-in replacement for the byte loop.
	push_r64(e, .RSI)
	push_r64(e, .RDI)
	mov_r64_r64(e, .RSI, .RAX)
	mov_r64_r64(e, .RDI, .RCX)
	mov_r64_r64(e, .RCX, .RDX)
	peep_cache_clear(e)
	append(&e.code, 0xF3, 0xA4) // rep movsb
	mov_r64_r64(e, .RAX, .RSI)
	mov_r64_r64(e, .RCX, .RDI)
	xor_r32_r32(e, .RDX, .RDX)
	pop_r64(e, .RDI)
	pop_r64(e, .RSI)
	emit_jmp(p, done_label)
	bind_label(p, small_label)
	cmp_r64_imm32(e, .RDX, 8)
	emit_jcc(p, .B, tail4)
	bind_label(p, word_loop)
	mov_r64_m64(e, .R8, .RAX, 0)
	mov_m64_r64(e, .RCX, 0, .R8)
	add_r64_imm32(e, .RAX, 8)
	add_r64_imm32(e, .RCX, 8)
	sub_r64_imm32(e, .RDX, 8)
	cmp_r64_imm32(e, .RDX, 8)
	emit_jcc(p, .AE, word_loop)
	// 0 <= RDX < 8: exact-width 4/2/1 moves (an overlapping load/store pair of
	// the same width copies correctly; the tail cannot read ahead of what the
	// word loop already wrote).
	bind_label(p, tail4)
	cmp_r64_imm32(e, .RDX, 4)
	emit_jcc(p, .B, tail2)
	mov_r32_m32(e, .R8, .RAX, 0)
	mov_m32_r64(e, .RCX, 0, .R8)
	add_r64_imm32(e, .RAX, 4)
	add_r64_imm32(e, .RCX, 4)
	sub_r64_imm32(e, .RDX, 4)
	bind_label(p, tail2)
	cmp_r64_imm32(e, .RDX, 2)
	emit_jcc(p, .B, fwd_tail)
	movzx_r64_m16(e, .R8, .RAX, 0)
	mov_m16_r64(e, .RCX, 0, .R8)
	add_r64_imm32(e, .RAX, 2)
	add_r64_imm32(e, .RCX, 2)
	sub_r64_imm32(e, .RDX, 2)
	bind_label(p, fwd_tail)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .E, done_label)
	movzx_r32_m8(e, .R8, .RAX, 0)
	mov_m8_r64(e, .RCX, 0, .R8)
	add_r64_imm32(e, .RAX, 1)
	add_r64_imm32(e, .RCX, 1)
	sub_r64_imm32(e, .RDX, 1)
	emit_jmp(p, done_label)
	// Backwards: from the end down to the start.
	bind_label(p, back_start)
	add_r64_r64(e, .RAX, .RDX)
	add_r64_r64(e, .RCX, .RDX)
	bind_label(p, back_loop)
	cmp_r64_imm32(e, .RDX, 8)
	emit_jcc(p, .B, back_tail)
	mov_r64_m64(e, .R8, .RAX, -8)
	mov_m64_r64(e, .RCX, -8, .R8)
	sub_r64_imm32(e, .RAX, 8)
	sub_r64_imm32(e, .RCX, 8)
	sub_r64_imm32(e, .RDX, 8)
	emit_jmp(p, back_loop)
	bind_label(p, back_tail)
	test_r64_r64(e, .RDX, .RDX)
	emit_jcc(p, .E, done_label)
	sub_r64_imm32(e, .RAX, 1)
	sub_r64_imm32(e, .RCX, 1)
	sub_r64_imm32(e, .RDX, 1)
	movzx_r32_m8(e, .R8, .RAX, 0)
	mov_m8_r64(e, .RCX, 0, .R8)
	emit_jmp(p, back_tail)
	bind_label(p, done_label)
}

@(private)
emit_mmap_alloc :: proc(p: ^Proc_Builder, size_reg: Reg) {
	e := &p.m.e
	mov_r64_r64(e, .RSI, size_reg)
	mov_r32_imm32(e, .RAX, 9)
	mov_r32_imm32(e, .RDI, 0)
	mov_r32_imm32(e, .RDX, 3)
	mov_r64_imm64(e, .R10, 0x22)
	mov_r64_imm64(e, .R8, ~u64(0))
	mov_r32_imm32(e, .R9, 0)
	syscall(e)
}

@(private)
Allocator_Backend_Info :: struct {
	available:       bool,
	context_available: bool,
	alloc_field_off: int,
	proc_off:        int,
	data_off:        int,
	proc_type:       types.ID,
	loc_type:        types.ID,
	loc_size:        int,
	ret_data_off:    int,
	ret_err_off:     int,
	ret_err_type:    types.ID,
	alloc_type:      types.ID,
	param_types:     []types.ID,
}

@(private)
frame_temp_expr :: proc(type_id: types.ID, temp_off: int) -> ^checked.Expr {
	ex := new(checked.Expr)
	ex.kind = .Frame_Temp
	ex.type = type_id
	ex.int_value = u64(temp_off)
	return ex
}

@(private)
int_literal_expr :: proc(type_id: types.ID, value: u64) -> ^checked.Expr {
	ex := new(checked.Expr)
	ex.kind = .Int_Literal
	ex.type = type_id
	ex.int_value = value
	return ex
}

@(private)
nil_literal_expr :: proc(type_id: types.ID) -> ^checked.Expr {
	ex := new(checked.Expr)
	ex.kind = .Nil_Literal
	ex.type = type_id
	return ex
}

@(private)
get_allocator_backend_info :: proc(p: ^Proc_Builder) -> Allocator_Backend_Info {
	info := Allocator_Backend_Info{}
	tt := &p.m.program.types
	alloc_type: types.ID = types.INVALID
	if p.procedure != nil && p.procedure.context_local >= 0 {
		ctx_id := types.find_runtime_context(tt)
		if ctx_id != types.INVALID {
			ctx_local_type := p.procedure.locals[p.procedure.context_local].type
			ctx_ltk := types.kind_of(tt, ctx_local_type)
			if ctx_ltk != .Struct && ctx_ltk != .Context {
				ctx_id = types.INVALID
			}
		}
		if ctx_id != types.INVALID {
			ctx_data := types.struct_data(tt, ctx_id)
			for f in ctx_data.fields {
				if f.name == "allocator" {
					info.alloc_field_off = f.offset
					alloc_type = f.type
					info.context_available = true
					break
				}
			}
		}
	}
	if alloc_type == types.INVALID {
		alloc_type = types.find_by_suffix(tt, "$Allocator")
	}
	if alloc_type == types.INVALID || types.kind_of(tt, alloc_type) != .Struct {
		return info
	}
	alloc_data := types.struct_data(tt, alloc_type)
	proc_off := -1
	data_off := -1
	proc_type: types.ID = types.INVALID
	for f in alloc_data.fields {
		if f.name == "procedure" {
			proc_off = f.offset
			proc_type = f.type
		} else if f.name == "data" {
			data_off = f.offset
		}
	}
	if proc_off < 0 || data_off < 0 || types.kind_of(tt, proc_type) != .Procedure {
		return info
	}
	pd := types.proc_data(tt, proc_type)
	if len(pd.params) < 6 || len(pd.returns) < 2 {
		return info
	}
	info.available = true
	info.proc_off = proc_off
	info.data_off = data_off
	info.proc_type = proc_type
	info.param_types = pd.params[:]
	if len(pd.params) >= 7 {
		info.loc_type = pd.params[6]
		info.loc_size = types.size_of(tt, info.loc_type)
	}
	cursor := 0
	info.ret_data_off = return_slot_offset(tt, pd.returns[0], &cursor)
	info.ret_err_off = return_slot_offset(tt, pd.returns[1], &cursor)
	info.ret_err_type = pd.returns[1]
	info.alloc_type = alloc_type
	return info
}

@(private)
emit_context_ptr_to_reg :: proc(p: ^Proc_Builder, dst: Reg) {
	e := &p.m.e
	ctx_local := p.procedure.context_local
	ctx_type := p.procedure.locals[ctx_local].type
	if types.kind_of(&p.m.program.types, ctx_type) == .Struct {
		lea_r64_m64(e, dst, .RBP, local_disp_of(p, ctx_local))
	} else {
		mov_r64_m64(e, dst, .RBP, local_disp_of(p, ctx_local))
	}
}

@(private)
emit_context_allocator_to_temps :: proc(p: ^Proc_Builder, info: Allocator_Backend_Info, proc_temp, data_temp: int) {
	e := &p.m.e
	emit_context_ptr_to_reg(p, .RAX)
	lea_r64_m64(e, .RCX, .RAX, i32(info.alloc_field_off))
	mov_r64_m64(e, .RDX, .RCX, i32(info.proc_off))
	mov_m64_r64(e, .RBP, -i32(proc_temp), .RDX)
	mov_r64_m64(e, .RDX, .RCX, i32(info.data_off))
	mov_m64_r64(e, .RBP, -i32(data_temp), .RDX)
}

@(private)
emit_allocator_to_temps :: proc(p: ^Proc_Builder, info: Allocator_Backend_Info, alloc_expr: ^checked.Expr, proc_temp, data_temp: int) -> bool {
	e := &p.m.e
	if !info.available {
		return false
	}
	if alloc_expr != nil {
		if alloc_expr.kind == .Nil_Literal {
			xor_r32_r32(e, .RAX, .RAX)
			mov_m64_r64(e, .RBP, -i32(proc_temp), .RAX)
			mov_m64_r64(e, .RBP, -i32(data_temp), .RAX)
			return true
		}
		emit_expr(p, alloc_expr)
		// Allocator is a 16-byte aggregate result: RAX is its address.
		mov_r64_r64(e, .RCX, .RAX)
		if alloc_expr.type != info.alloc_type {
			if off_u, ok_u := types.find_using_allocator_offset(&p.m.program.types, alloc_expr.type, info.alloc_type); ok_u && off_u != 0 {
				add_r64_imm32(e, .RCX, u32(off_u))
			}
		}
		mov_r64_m64(e, .RAX, .RCX, i32(info.proc_off))
		mov_m64_r64(e, .RBP, -i32(proc_temp), .RAX)
		mov_r64_m64(e, .RAX, .RCX, i32(info.data_off))
		mov_m64_r64(e, .RBP, -i32(data_temp), .RAX)
		return true
	}
	if !info.context_available || p.procedure == nil || p.procedure.context_local < 0 {
		return false
	}
	emit_context_allocator_to_temps(p, info, proc_temp, data_temp)
	return true
}

@(private)
emit_allocator_temps_to_disp :: proc(p: ^Proc_Builder, info: Allocator_Backend_Info, disp: i32, allocator_field_off: int, proc_temp, data_temp: int) {
	e := &p.m.e
	mov_r64_m64(e, .RAX, .RBP, -i32(proc_temp))
	mov_m64_r64(e, .RBP, disp + i32(allocator_field_off + info.proc_off), .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(data_temp))
	mov_m64_r64(e, .RBP, disp + i32(allocator_field_off + info.data_off), .RAX)
}

@(private)
emit_allocator_invoke_temps :: proc(p: ^Proc_Builder, info: Allocator_Backend_Info, mode: u64, size_temp, align_temp, old_ptr_temp, old_size_temp, proc_temp, data_temp: int) -> (res_data_temp: int, res_len_temp: int, res_err_temp: int, ok: bool) {
	if !info.available || len(info.param_types) < 6 {
		return 0, 0, 0, false
	}
	e := &p.m.e
	res_data_temp = alloc_temp(p, 8)
	res_len_temp = alloc_temp(p, 8)
	res_err_temp = alloc_temp(p, 8)
	emit_zero_bytes_at_rbp(p, -i32(res_data_temp), 8)
	emit_zero_bytes_at_rbp(p, -i32(res_len_temp), 8)
	emit_zero_bytes_at_rbp(p, -i32(res_err_temp), 8)
	skip_call := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(proc_temp))
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, skip_call)
	loc_slot := info.loc_size
	if loc_slot < 8 {
		loc_slot = 8
	}
	loc_temp := alloc_temp(p, loc_slot)
	emit_zero_bytes_at_rbp(p, -i32(loc_temp), loc_slot)
	args_buf: [8]^checked.Expr
	argc := 0
	args_buf[argc] = frame_temp_expr(info.param_types[0], data_temp)
	argc += 1
	args_buf[argc] = int_literal_expr(info.param_types[1], mode)
	argc += 1
	args_buf[argc] = frame_temp_expr(info.param_types[2], size_temp)
	argc += 1
	args_buf[argc] = frame_temp_expr(info.param_types[3], align_temp)
	argc += 1
	if old_ptr_temp >= 0 {
		args_buf[argc] = frame_temp_expr(info.param_types[4], old_ptr_temp)
	} else {
		args_buf[argc] = nil_literal_expr(info.param_types[4])
	}
	argc += 1
	args_buf[argc] = frame_temp_expr(info.param_types[5], old_size_temp)
	argc += 1
	if len(info.param_types) >= 7 {
		args_buf[argc] = frame_temp_expr(info.param_types[6], loc_temp)
		argc += 1
	}
	call := new(checked.Expr)
	call.kind = .Call
	call.callee = -1
	call.left = frame_temp_expr(info.proc_type, proc_temp)
	call.args = args_buf[:argc]
	ret_buf := emit_call(p, call)
	lea_r64_m64(e, .RAX, .RBP, -i32(ret_buf) + i32(info.ret_data_off))
	mov_r64_m64(e, .RCX, .RAX, 0)
	mov_m64_r64(e, .RBP, -i32(res_data_temp), .RCX)
	mov_r64_m64(e, .RCX, .RAX, 8)
	mov_m64_r64(e, .RBP, -i32(res_len_temp), .RCX)
	if info.ret_err_type != types.INVALID {
		emit_load_value_from_rbp(p, info.ret_err_type, -i32(ret_buf) + i32(info.ret_err_off))
		emit_store_value_at_rbp(p, info.ret_err_type, -i32(res_err_temp))
	}
	bind_label(p, skip_call)
	ok = true
	return
}

@(private)
emit_allocator_invoke_context :: proc(p: ^Proc_Builder, mode: u64, size_temp, align_temp, old_ptr_temp, old_size_temp: int) -> (res_data_temp: int, res_len_temp: int, res_err_temp: int, ok: bool) {
	info := get_allocator_backend_info(p)
	if !info.available || !info.context_available {
		return 0, 0, 0, false
	}
	proc_temp := alloc_temp(p, 8)
	data_temp := alloc_temp(p, 8)
	emit_context_allocator_to_temps(p, info, proc_temp, data_temp)
	return emit_allocator_invoke_temps(p, info, mode, size_temp, align_temp, old_ptr_temp, old_size_temp, proc_temp, data_temp)
}

@(private)
emit_store_context_allocator_to_disp :: proc(p: ^Proc_Builder, info: Allocator_Backend_Info, disp: i32, allocator_field_off: int) {
	e := &p.m.e
	emit_context_ptr_to_reg(p, .RAX)
	lea_r64_m64(e, .RCX, .RAX, i32(info.alloc_field_off))
	mov_r64_m64(e, .RDX, .RCX, i32(info.proc_off))
	mov_m64_r64(e, .RBP, disp + i32(allocator_field_off + info.proc_off), .RDX)
	mov_r64_m64(e, .RDX, .RCX, i32(info.data_off))
	mov_m64_r64(e, .RBP, disp + i32(allocator_field_off + info.data_off), .RDX)
}

@(private)
emit_dynamic_literal :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	base_t := strip_distinct_mat(tt, expr.type)
	elem_t := types.elem_of(tt, base_t)
	n := len(expr.args)
	syn_make := new(checked.Expr)
	syn_make.kind = .Make
	syn_make.type = expr.type
	syn_make.pos = expr.pos
	len_node := new(checked.Expr)
	len_node.kind = .Int_Literal
	len_node.type = types.INT
	len_node.pos = expr.pos
	len_node.int_value = u64(n)
	cap_node := new(checked.Expr)
	cap_node.kind = .Int_Literal
	cap_node.type = types.INT
	cap_node.pos = expr.pos
	cap_node.int_value = u64(n)
	syn_make.left = len_node
	syn_make.right = cap_node
	_ = emit_make_expr(p, syn_make)
	if n == 0 {
		return
	}
	hdr_off := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(hdr_off), .RAX)
	arr_t := types.add_array(tt, elem_t, n)
	syn_arr := new(checked.Expr)
	syn_arr.kind = .Array_Literal
	syn_arr.type = arr_t
	syn_arr.pos = expr.pos
	syn_arr.args = expr.args
	emit_array_literal(p, syn_arr)
	mov_r64_r64(e, .R9, .RAX)
	mov_r64_m64(e, .RCX, .RBP, -i32(hdr_off))
	mov_r64_m64(e, .RAX, .RCX, 0)
	mov_r64_r64(e, .RCX, .RAX)
	mov_r64_r64(e, .RAX, .R9)
	emit_copy_bytes(e, n * types.size_of(tt, elem_t))
	mov_r64_m64(e, .RAX, .RBP, -i32(hdr_off))
}

@(private)
soa_align_up_reg :: proc(p: ^Proc_Builder, reg: Reg, align_v: int) {
	e := &p.m.e
	if align_v <= 1 { return }
	add_r64_imm32(e, reg, u32(align_v - 1))
	and_r64_imm32(e, reg, u32(~(align_v - 1)))
}

@(private)
soa_col_offsets_runtime :: proc(p: ^Proc_Builder, soa_id: types.ID, cap_temp: int) -> (off_temps: []int, total_temp: int) {
	e := &p.m.e
	tt := &p.m.program.types
	data_s := types.soa_data_current(tt, soa_id)
	info_s := types.info_of(tt, soa_id)
	off_temps = make([]int, types.soa_col_count(tt, soa_id))
	total_temp = alloc_temp(p, 8)
	// RCX = running offset
	xor_r32_r32(e, .RCX, .RCX)
	if info_s.soa_kind == 4 {
		for ci_s in 0 ..< types.soa_col_count(tt, soa_id) {
			fld_s := data_s.fields[ci_s]
			fsz_s := types.size_of(tt, types.elem_of(tt, fld_s.type))
			fal_s := types.align_of(tt, types.elem_of(tt, fld_s.type))
			soa_align_up_reg(p, .RCX, fal_s)
			off_temps[ci_s] = alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(off_temps[ci_s]), .RCX)
			mov_r64_m64(e, .RDX, .RBP, -i32(cap_temp))
			mov_r64_imm64(e, .RAX, u64(fsz_s))
			imul_r64_r64(e, .RDX, .RAX)
			add_r64_r64(e, .RCX, .RDX)
		}
		mov_m64_r64(e, .RBP, -i32(total_temp), .RCX)
		return off_temps, total_temp
	}
	// Oracle _soa_layout: sequential columns aligned to max_align plus
	// 4 KiB page staggering. Runtime reserve/copy code (_reserve_soa)
	// assumes exactly this layout, so allocation must match it.
	max_align_gc := types.align_of(tt, types.elem_of(tt, soa_id))
	step_gc := max(max_align_gc, 128)
	for ci_s in 0 ..< types.soa_col_count(tt, soa_id) {
		fld_s := data_s.fields[ci_s]
		fsz_s := types.size_of(tt, types.elem_of(tt, fld_s.type))
		soa_align_up_reg(p, .RCX, max_align_gc)
		off_temps[ci_s] = alloc_temp(p, 8)
		if ci_s > 0 && ci_s < 32 {
			start_slot_gc := alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(start_slot_gc), .RCX)
			stagger_top_gc := new_label(p)
			done_stagger_gc := new_label(p)
			bind_label(p, stagger_top_gc)
			for j_s in 0 ..< ci_s {
				adjust_gc := new_label(p)
				next_gc := new_label(p)
				// apart = RCX - offs[j]; if apart < 3968 next
				mov_r64_m64(e, .RAX, .RBP, -i32(off_temps[j_s]))
				mov_r64_r64(e, .RDX, .RCX)
				sub_r64_r64(e, .RDX, .RAX)
				cmp_r64_imm32(e, .RDX, 3968)
				emit_jcc(p, .L, next_gc)
				and_r64_imm32(e, .RDX, 4095)
				cmp_r64_imm32(e, .RDX, 128)
				emit_jcc(p, .B, adjust_gc)
				cmp_r64_imm32(e, .RDX, 3968)
				emit_jcc(p, .A, adjust_gc)
				emit_jmp(p, next_gc)
				bind_label(p, adjust_gc)
				add_r64_imm32(e, .RCX, 1)
				soa_align_up_reg(p, .RCX, step_gc)
				mov_r64_m64(e, .RAX, .RBP, -i32(start_slot_gc))
				mov_r64_r64(e, .RDX, .RCX)
				sub_r64_r64(e, .RDX, .RAX)
				mov_r64_m64(e, .RAX, .RBP, -i32(cap_temp))
				mov_r64_imm64(e, .R10, u64(fsz_s))
				imul_r64_r64(e, .RAX, .R10)
				cmp_r64_imm32(e, .RAX, 4096)
				jbe_keep_gc := new_label(p)
				emit_jcc(p, .BE, jbe_keep_gc)
				mov_r64_imm64(e, .RAX, 4096)
				bind_label(p, jbe_keep_gc)
				cmp_r64_r64(e, .RDX, .RAX)
				emit_jcc(p, .BE, stagger_top_gc)
				mov_r64_m64(e, .RCX, .RBP, -i32(start_slot_gc))
				emit_jmp(p, done_stagger_gc)
				bind_label(p, next_gc)
			}
			bind_label(p, done_stagger_gc)
		}
		mov_m64_r64(e, .RBP, -i32(off_temps[ci_s]), .RCX)
		mov_r64_m64(e, .RDX, .RBP, -i32(cap_temp))
		mov_r64_imm64(e, .RAX, u64(fsz_s))
		imul_r64_r64(e, .RDX, .RAX)
		add_r64_r64(e, .RCX, .RDX)
	}
	soa_align_up_reg(p, .RCX, max_align_gc)
	mov_m64_r64(e, .RBP, -i32(total_temp), .RCX)
	return off_temps, total_temp
}

@(private)
emit_soa_alloc_block :: proc(p: ^Proc_Builder, info: Allocator_Backend_Info, size_temp: int, align_v: int, alloc_expr: ^checked.Expr) -> (block_temp: int, proc_temp: int, data_temp: int) {
	e := &p.m.e
	block_temp = alloc_temp(p, 8)
	proc_temp = alloc_temp(p, 8)
	data_temp = alloc_temp(p, 8)
	done_l := new_label(p)
	if info.available {
		align_temp := alloc_temp(p, 8)
		old_size_temp := alloc_temp(p, 8)
		mov_r64_imm64(e, .R10, u64(align_v))
		mov_m64_r64(e, .RBP, -i32(align_temp), .R10)
		xor_r32_r32(e, .R10, .R10)
		mov_m64_r64(e, .RBP, -i32(old_size_temp), .R10)
		if emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp) {
			res_data, _, _, ok_alloc := emit_allocator_invoke_temps(p, info, 0, size_temp, align_temp, -1, old_size_temp, proc_temp, data_temp)
			if ok_alloc {
				mov_r64_m64(e, .RAX, .RBP, -i32(res_data))
				mov_m64_r64(e, .RBP, -i32(block_temp), .RAX)
				emit_jmp(p, done_l)
			} else {
				mov_r64_m64(e, .RCX, .RBP, -i32(size_temp))
				emit_mmap_alloc(p, .RCX)
				mov_m64_r64(e, .RBP, -i32(block_temp), .RAX)
				emit_jmp(p, done_l)
			}
		}
	}
	mov_r64_m64(e, .RCX, .RBP, -i32(size_temp))
	emit_mmap_alloc(p, .RCX)
	mov_m64_r64(e, .RBP, -i32(block_temp), .RAX)
	bind_label(p, done_l)
	return block_temp, proc_temp, data_temp
}

@(private)
emit_soa_make :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	info := get_allocator_backend_info(p)
	soa_id := strip_distinct_mat(tt, expr.type)
	soa_info := types.info_of(tt, soa_id)
	err_temp := alloc_temp(p, 8)
	emit_zero_bytes_at_rbp(p, -i32(err_temp), 8)
	hdr_temp := alloc_temp(p, types.size_of(tt, expr.type))
	emit_zero_bytes_at_rbp(p, -i32(hdr_temp), types.size_of(tt, expr.type))
	len_temp := alloc_temp(p, 8)
	cap_temp := alloc_temp(p, 8)
	if expr.left != nil {
		emit_expr(p, expr.left)
	} else {
		xor_r32_r32(e, .RAX, .RAX)
	}
	mov_m64_r64(e, .RBP, -i32(len_temp), .RAX)
	if expr.right != nil {
		emit_expr(p, expr.right)
	} else {
		mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
	}
	mov_m64_r64(e, .RBP, -i32(cap_temp), .RAX)
	alloc_expr: ^checked.Expr = nil
	if len(expr.args) > 0 {
		alloc_expr = expr.args[0]
	}
	off_temps, total_temp := soa_col_offsets_runtime(p, soa_id, cap_temp)
	max_align := 1
	data_s := types.soa_data_current(tt, soa_id)
	for fld_m in data_s.fields {
		fal_m := types.align_of(tt, types.elem_of(tt, fld_m.type))
		if fal_m > max_align { max_align = fal_m }
	}
	block_temp, proc_temp, data_temp := emit_soa_alloc_block(p, info, total_temp, max_align, alloc_expr)
	// Zero-size allocation: block ptr may be nil-ish from mmap(0); acceptable.
	for ci_m in 0 ..< types.soa_col_count(tt, soa_id) {
		lea_r64_m64(e, .RCX, .RBP, -i32(hdr_temp) + i32(ci_m * 8))
		mov_r64_m64(e, .RAX, .RBP, -i32(block_temp))
		mov_r64_m64(e, .RDX, .RBP, -i32(off_temps[ci_m]))
		add_r64_r64(e, .RAX, .RDX)
		mov_m64_r64(e, .RCX, 0, .RAX)
	}
	len_off_m := types.soa_len_offset(tt, soa_id)
	mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
	mov_m64_r64(e, .RBP, -i32(hdr_temp) + i32(len_off_m), .RAX)
	if soa_info.soa_kind == 3 {
		mov_r64_m64(e, .RAX, .RBP, -i32(cap_temp))
		mov_m64_r64(e, .RBP, -i32(hdr_temp) + i32(len_off_m + 8), .RAX)
		if info.available {
			emit_allocator_temps_to_disp(p, info, -i32(hdr_temp), len_off_m + 16, proc_temp, data_temp)
		}
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(hdr_temp))
	return err_temp
}

@(private)
emit_soa_append :: proc(p: ^Proc_Builder, expr: ^checked.Expr, reserve_req_temp: int = -1) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	soa_id := strip_distinct_mat(tt, expr.left.type)
	soa_info := types.info_of(tt, soa_id)
	data_s := types.soa_data_current(tt, soa_id)
	elem_base := strip_distinct_mat(tt, soa_info.elem)
	elem_size := types.size_of(tt, soa_info.elem)
	is_spread := expr.or_index == 1
	err_temp := alloc_temp(p, 8)
	emit_zero_bytes_at_rbp(p, -i32(err_temp), 8)
	// The scatter below uses R12 as the destination index. R12 is
	// callee-saved on x86-64, so preserve it for the caller: SSA-emitted
	// code keeps long-lived values in callee-saved registers across calls.
	r12_save := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(r12_save), .R12)
	stage_temps := make([dynamic]int, 0, 4)
	defer delete(stage_temps)
	spread_temp := 0
	spread_id := types.INVALID
	src_flat_spread := false
	if is_spread {
		emit_expr(p, expr.args[0])
		spread_id = strip_distinct_mat(tt, expr.args[0].type)
		if types.kind_of(tt, spread_id) != .Soa {
			src_flat_spread = true
			spread_id = types.INVALID
		}
		spread_temp = alloc_temp(p, types.size_of(tt, expr.args[0].type))
		emit_copy_bytes_to(e, types.size_of(tt, expr.args[0].type), .RBP, -i32(spread_temp))
	} else {
		for arg_a in expr.args {
			emit_expr(p, arg_a)
			t_a := alloc_temp(p, elem_size)
			emit_store_value_at_rbp(p, elem_type_of(tt, soa_id), -i32(t_a))
			append(&stage_temps, t_a)
		}
	}
	hdr_slot := alloc_temp(p, 8)
	emit_lvalue_addr(p, expr.left)
	mov_m64_r64(e, .RBP, -i32(hdr_slot), .RAX)
	// A nil header (a missing map key's &m[k], or a nil ^#soa[dynamic]T)
	// appends nothing: the runtime _append_soa_elem/_reserve_soa nil-checks
	// its array pointer. Fixed-capacity SOA append has no such check, so it
	// stays unguarded (soa_kind 4 below).
	nil_hdr_s := new_label(p)
	soa_end_l := new_label(p)
	if soa_info.soa_kind != 4 {
		mov_r64_m64(e, .RAX, .RBP, -i32(hdr_slot))
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, nil_hdr_s)
	}
	len_off := types.soa_len_offset(tt, soa_id)
	cap_off := len_off + 8
	old_len_temp := alloc_temp(p, 8)
	mov_r64_m64(e, .RAX, .RBP, -i32(hdr_slot))
	if soa_info.soa_kind == 4 {
		mov_r64_m64(e, .RCX, .RAX, i32(types.size_of(tt, soa_id) - 8))
	} else {
		mov_r64_m64(e, .RCX, .RAX, i32(len_off))
	}
	mov_m64_r64(e, .RBP, -i32(old_len_temp), .RCX)
	count_temp := alloc_temp(p, 8)
	if reserve_req_temp >= 0 {
		mov_r64_imm64(e, .RAX, 0)
		mov_m64_r64(e, .RBP, -i32(count_temp), .RAX)
	} else if is_spread {
		mov_r64_m64(e, .RAX, .RBP, -i32(spread_temp) + (i32(types.soa_len_offset(tt, spread_id)) if spread_id != types.INVALID else 8))
		mov_m64_r64(e, .RBP, -i32(count_temp), .RAX)
	} else {
		mov_r64_imm64(e, .RAX, u64(len(expr.args)))
		mov_m64_r64(e, .RBP, -i32(count_temp), .RAX)
	}
	done_l := new_label(p)
	if soa_info.soa_kind == 4 {
		len_off4 := types.size_of(tt, soa_id) - 8
		// R11 = avail; R10 = write count
		mov_r64_imm64(e, .R11, u64(soa_info.array_len))
		mov_r64_m64(e, .R8, .RBP, -i32(hdr_slot))
		mov_r64_m64(e, .RCX, .R8, i32(len_off4))
		sub_r64_r64(e, .R11, .RCX)
		mov_r64_m64(e, .R10, .RBP, -i32(count_temp))
		cmp_r64_r64(e, .R10, .R11)
		keep_f := new_label(p)
		emit_jcc(p, .BE, keep_f)
		mov_r64_r64(e, .R10, .R11)
		bind_label(p, keep_f)
		write_cnt_temp := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(write_cnt_temp), .R10)
		// Scatter staged/spread elements at indices [len, len+write).
		if is_spread {
			xor_r32_r32(e, .R11, .R11)
			loop_s := new_label(p)
			done_s := new_label(p)
			bind_label(p, loop_s)
			mov_r64_m64(e, .R10, .RBP, -i32(write_cnt_temp))
			cmp_r64_r64(e, .R11, .R10)
			emit_jcc(p, .AE, done_s)
			mov_r64_m64(e, .R12, .RBP, -i32(hdr_slot))
			mov_r64_m64(e, .R12, .R12, i32(len_off4))
			add_r64_r64(e, .R12, .R11)
			emit_soa_scatter_at(p, hdr_slot, soa_id, spread_temp, spread_id, .R11, src_flat_spread)
			add_r64_imm32(e, .R11, 1)
			emit_jmp(p, loop_s)
			bind_label(p, done_s)
		} else {
			for stage_t, si_s in stage_temps {
				skip_s := new_label(p)
				cmp_r64_imm32(e, .R10, u32(si_s))
				emit_jcc(p, .BE, skip_s)
				mov_r64_m64(e, .R12, .RBP, -i32(hdr_slot))
				mov_r64_m64(e, .R12, .R12, i32(len_off4))
				if si_s > 0 {
					add_r64_imm32(e, .R12, u32(si_s))
				}
				emit_soa_scatter_at(p, hdr_slot, soa_id, stage_t, types.INVALID, .R12)
				_ = si_s
				bind_label(p, skip_s)
			}
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(hdr_slot))
		mov_r64_m64(e, .RCX, .RAX, i32(len_off4))
		mov_r64_m64(e, .R10, .RBP, -i32(write_cnt_temp))
		add_r64_r64(e, .RCX, .R10)
		mov_m64_r64(e, .RAX, i32(len_off4), .RCX)
		mov_r64_r64(e, .RAX, .RCX)
		mov_r64_m64(e, .RCX, .RBP, -i32(old_len_temp))
		sub_r64_r64(e, .RAX, .RCX)
		bind_label(p, done_l)
		mov_r64_m64(e, .R12, .RBP, -i32(r12_save))
		return err_temp
	}
	if is_spread && spread_id != types.INVALID {
		// Stage the source columns into a private block: growth below
		// frees the destination's old block, which may alias the source
		// (append(&d, d[:]) and friends).
		stage_offs_st, stage_total_st := soa_col_offsets_runtime(p, spread_id, count_temp)
		stage_block_st := alloc_temp(p, 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(stage_total_st))
		emit_mmap_alloc(p, .RCX)
		mov_m64_r64(e, .RBP, -i32(stage_block_st), .RAX)
		src_data_st := types.struct_data(tt, spread_id)
		for ci_st in 0 ..< types.soa_col_count(tt, spread_id) {
			fld_st := src_data_st.fields[ci_st]
			fsz_st := types.size_of(tt, types.elem_of(tt, fld_st.type))
			lea_r64_m64(e, .RAX, .RBP, -i32(spread_temp))
			mov_r64_m64(e, .RAX, .RAX, i32(ci_st * 8))
			mov_r64_m64(e, .RCX, .RBP, -i32(stage_block_st))
			mov_r64_m64(e, .RDX, .RBP, -i32(stage_offs_st[ci_st]))
			add_r64_r64(e, .RCX, .RDX)
			mov_r64_m64(e, .RDX, .RBP, -i32(count_temp))
			mov_r64_imm64(e, .R10, u64(fsz_st))
			imul_r64_r64(e, .RDX, .R10)
			copy_n_st := new_label(p)
			copy_loop_st := new_label(p)
			bind_label(p, copy_loop_st)
			test_r64_r64(e, .RDX, .RDX)
			emit_jcc(p, .E, copy_n_st)
			movzx_r32_m8(e, .R10, .RAX, 0)
			mov_m8_r64(e, .RCX, 0, .R10)
			add_r64_imm32(e, .RAX, 1)
			add_r64_imm32(e, .RCX, 1)
			sub_r64_imm32(e, .RDX, 1)
			emit_jmp(p, copy_loop_st)
			bind_label(p, copy_n_st)
		}
		stage_hdr_st := alloc_temp(p, types.size_of(tt, expr.args[0].type))
		emit_zero_bytes_at_rbp(p, -i32(stage_hdr_st), types.size_of(tt, expr.args[0].type))
		for ci_hst in 0 ..< types.soa_col_count(tt, spread_id) {
			mov_r64_m64(e, .RAX, .RBP, -i32(stage_block_st))
			mov_r64_m64(e, .RDX, .RBP, -i32(stage_offs_st[ci_hst]))
			add_r64_r64(e, .RAX, .RDX)
			mov_m64_r64(e, .RBP, -i32(stage_hdr_st) + i32(ci_hst * 8), .RAX)
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(count_temp))
		mov_m64_r64(e, .RBP, -i32(stage_hdr_st) + i32(types.soa_len_offset(tt, spread_id)), .RAX)
		spread_temp = stage_hdr_st
	}
	// Dynamic: grow if needed.
	mov_r64_m64(e, .R8, .RBP, -i32(hdr_slot))
	mov_r64_m64(e, .RCX, .R8, i32(len_off))
	mov_r64_m64(e, .RDX, .RBP, -i32(count_temp))
	add_r64_r64(e, .RCX, .RDX)
	if reserve_req_temp >= 0 {
		mov_r64_m64(e, .RCX, .RBP, -i32(reserve_req_temp))
	}
	mov_r64_m64(e, .RDX, .R8, i32(cap_off))
	cmp_r64_r64(e, .RCX, .RDX)
	no_grow := new_label(p)
	emit_jcc(p, .BE, no_grow)
	// newcap = max(len+count, cap*2, 4) -> R10
	mov_r64_r64(e, .R10, .RCX)
	mov_r64_r64(e, .RAX, .RDX)
	add_r64_r64(e, .RAX, .RAX)
	cmp_r64_r64(e, .R10, .RAX)
	nc1 := new_label(p)
	emit_jcc(p, .AE, nc1)
	mov_r64_r64(e, .R10, .RAX)
	bind_label(p, nc1)
	cmp_r64_imm32(e, .R10, 4)
	nc2 := new_label(p)
	emit_jcc(p, .AE, nc2)
	mov_r64_imm64(e, .R10, 4)
	bind_label(p, nc2)
	newcap_temp := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(newcap_temp), .R10)
	// Allocate new block; free old after copying.
	off_new, total_new := soa_col_offsets_runtime(p, soa_id, newcap_temp)
	max_align := 1
	for fld_g in data_s.fields {
		fal_g := types.align_of(tt, types.elem_of(tt, fld_g.type))
		if fal_g > max_align { max_align = fal_g }
	}
	info := get_allocator_backend_info(p)
	// Allocator temps from header allocator fields.
	proc_temp := alloc_temp(p, 8)
	data_temp := alloc_temp(p, 8)
	use_hdr_alloc := false
	if info.available {
		mov_r64_m64(e, .RAX, .R8, i32(len_off + 16 + info.proc_off))
		mov_m64_r64(e, .RBP, -i32(proc_temp), .RAX)
		mov_r64_m64(e, .RAX, .R8, i32(len_off + 16 + info.data_off))
		mov_m64_r64(e, .RBP, -i32(data_temp), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(proc_temp))
		test_r64_r64(e, .RAX, .RAX)
		have_alloc := new_label(p)
		emit_jcc(p, .NE, have_alloc)
		emit_allocator_to_temps(p, info, nil, proc_temp, data_temp)
		bind_label(p, have_alloc)
		use_hdr_alloc = true
	}
	block_temp := alloc_temp(p, 8)
	if info.available && use_hdr_alloc {
		align_temp := alloc_temp(p, 8)
		old_size_temp := alloc_temp(p, 8)
		mov_r64_imm64(e, .R10, u64(max_align))
		mov_m64_r64(e, .RBP, -i32(align_temp), .R10)
		xor_r32_r32(e, .R10, .R10)
		mov_m64_r64(e, .RBP, -i32(old_size_temp), .R10)
		res_data, _, _, ok_alloc := emit_allocator_invoke_temps(p, info, 0, total_new, align_temp, -1, old_size_temp, proc_temp, data_temp)
		if ok_alloc {
			mov_r64_m64(e, .RAX, .RBP, -i32(res_data))
			mov_m64_r64(e, .RBP, -i32(block_temp), .RAX)
		} else {
			mov_r64_m64(e, .RCX, .RBP, -i32(total_new))
			emit_mmap_alloc(p, .RCX)
			mov_m64_r64(e, .RBP, -i32(block_temp), .RAX)
		}
	} else {
		mov_r64_m64(e, .RCX, .RBP, -i32(total_new))
		emit_mmap_alloc(p, .RCX)
		mov_m64_r64(e, .RBP, -i32(block_temp), .RAX)
	}
	mov_r64_m64(e, .R8, .RBP, -i32(hdr_slot))
	len0_temp := alloc_temp(p, 8)
	mov_r64_m64(e, .RAX, .R8, i32(len_off))
	mov_m64_r64(e, .RBP, -i32(len0_temp), .RAX)
	oldcap_temp := alloc_temp(p, 8)
	mov_r64_m64(e, .RAX, .R8, i32(cap_off))
	mov_m64_r64(e, .RBP, -i32(oldcap_temp), .RAX)
	oldblock_temp := alloc_temp(p, 8)
	mov_r64_m64(e, .RAX, .R8, 0)
	mov_m64_r64(e, .RBP, -i32(oldblock_temp), .RAX)
	// Copy columns.
	for ci_c in 0 ..< types.soa_col_count(tt, soa_id) {
		fld_c := data_s.fields[ci_c]
		fsz_c := types.size_of(tt, types.elem_of(tt, fld_c.type))
		mov_r64_m64(e, .RAX, .R8, i32(ci_c * 8))
		mov_r64_m64(e, .RCX, .RBP, -i32(block_temp))
		mov_r64_m64(e, .RDX, .RBP, -i32(off_new[ci_c]))
		add_r64_r64(e, .RCX, .RDX)
		mov_r64_m64(e, .RDX, .RBP, -i32(len0_temp))
		mov_r64_imm64(e, .R10, u64(fsz_c))
		imul_r64_r64(e, .RDX, .R10)
		// copy RDX bytes RAX->RCX
		copy_n_fx := new_label(p)
		copy_loop_fx := new_label(p)
		bind_label(p, copy_loop_fx)
		test_r64_r64(e, .RDX, .RDX)
		emit_jcc(p, .E, copy_n_fx)
		movzx_r32_m8(e, .R10, .RAX, 0)
		mov_m8_r64(e, .RCX, 0, .R10)
		add_r64_imm32(e, .RAX, 1)
		add_r64_imm32(e, .RCX, 1)
		sub_r64_imm32(e, .RDX, 1)
		emit_jmp(p, copy_loop_fx)
		bind_label(p, copy_n_fx)
	}
	// Free old block if any.
	if info.available {
		old_ptr_t := alloc_temp(p, 8)
		mov_r64_m64(e, .RAX, .RBP, -i32(oldblock_temp))
		mov_m64_r64(e, .RBP, -i32(old_ptr_t), .RAX)
		test_r64_r64(e, .RAX, .RAX)
		no_free := new_label(p)
		emit_jcc(p, .E, no_free)
		off_old, total_old := soa_col_offsets_runtime(p, soa_id, oldcap_temp)
		_ = off_old
		zero_t := alloc_temp(p, 8)
		xor_r32_r32(e, .R10, .R10)
		mov_m64_r64(e, .RBP, -i32(zero_t), .R10)
		_, _, _, ok_free := emit_allocator_invoke_temps(p, info, 1, zero_t, zero_t, old_ptr_t, total_old, proc_temp, data_temp)
		_ = ok_free
		bind_label(p, no_free)
	}
	mov_r64_m64(e, .R8, .RBP, -i32(hdr_slot))
	// Write new ptrs + cap.
	for ci_w in 0 ..< types.soa_col_count(tt, soa_id) {
		mov_r64_m64(e, .RAX, .RBP, -i32(block_temp))
		mov_r64_m64(e, .RDX, .RBP, -i32(off_new[ci_w]))
		add_r64_r64(e, .RAX, .RDX)
		mov_m64_r64(e, .R8, i32(ci_w * 8), .RAX)
	}
	mov_r64_m64(e, .RAX, .RBP, -i32(newcap_temp))
	mov_m64_r64(e, .R8, i32(cap_off), .RAX)
	if info.available && use_hdr_alloc {
		mov_r64_m64(e, .RAX, .RBP, -i32(proc_temp))
		mov_m64_r64(e, .R8, i32(len_off + 16 + info.proc_off), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(data_temp))
		mov_m64_r64(e, .R8, i32(len_off + 16 + info.data_off), .RAX)
	}
	bind_label(p, no_grow)
	// Scatter appended elements at [len, len+count).
	mov_r64_m64(e, .R8, .RBP, -i32(hdr_slot))
	if is_spread {
		xor_r32_r32(e, .R11, .R11)
		loop_d := new_label(p)
		done_d := new_label(p)
		bind_label(p, loop_d)
		mov_r64_m64(e, .RDX, .RBP, -i32(count_temp))
		cmp_r64_r64(e, .R11, .RDX)
		emit_jcc(p, .AE, done_d)
		mov_r64_m64(e, .R12, .RBP, -i32(hdr_slot))
		mov_r64_m64(e, .R12, .R12, i32(len_off))
		add_r64_r64(e, .R12, .R11)
		emit_soa_scatter_at(p, hdr_slot, soa_id, spread_temp, spread_id, .R11, src_flat_spread)
		add_r64_imm32(e, .R11, 1)
		emit_jmp(p, loop_d)
		bind_label(p, done_d)
	} else {
		for stage_t2, si_d in stage_temps {
			mov_r64_m64(e, .R12, .RBP, -i32(hdr_slot))
			mov_r64_m64(e, .R12, .R12, i32(len_off))
			if si_d > 0 {
				add_r64_imm32(e, .R12, u32(si_d))
			}
			emit_soa_scatter_at(p, hdr_slot, soa_id, stage_t2, types.INVALID, .R12)
			_ = si_d
		}
	}
	mov_r64_m64(e, .R8, .RBP, -i32(hdr_slot))
	mov_r64_m64(e, .RAX, .R8, i32(len_off))
	mov_r64_m64(e, .RCX, .RBP, -i32(count_temp))
	add_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .R8, i32(len_off), .RAX)
	mov_r64_m64(e, .RCX, .RBP, -i32(old_len_temp))
	sub_r64_r64(e, .RAX, .RCX)
	bind_label(p, done_l)
	mov_r64_m64(e, .R12, .RBP, -i32(r12_save))
	emit_jmp(p, soa_end_l)
	bind_label(p, nil_hdr_s)
	xor_r32_r32(e, .RAX, .RAX)
	mov_r64_m64(e, .R12, .RBP, -i32(r12_save))
	bind_label(p, soa_end_l)
	return err_temp
}

@(private)
elem_type_of :: proc(tt: ^types.Table, soa_id: types.ID) -> types.ID {
	return types.info_of(tt, strip_distinct_mat(tt, soa_id)).elem
}

// Scatter one element into a dynamic/fixed-dynamic SOA header.
// R12 must hold the destination index on entry.
// src_temp: staged element temp when src_soa == INVALID; otherwise a SOA slice header temp
// with src_idx_reg holding the source index.
@(private)
emit_soa_scatter_at :: proc(p: ^Proc_Builder, hdr_slot: int, soa_id: types.ID, src_temp: int, src_soa: types.ID, src_idx_reg: Reg, src_flat: bool = false) {
	e := &p.m.e
	tt := &p.m.program.types
	info_s := types.info_of(tt, soa_id)
	data_s := types.soa_data_current(tt, soa_id)
	elem_base := strip_distinct_mat(tt, info_s.elem)
	is_spread_src := src_soa != types.INVALID
	leaves_a := types.soa_flatten_fields(tt, elem_base)
	defer delete(leaves_a)
	for leaf_a, li_a in leaves_a {
		fsz := types.size_of(tt, leaf_a.type)
		col_f := data_s.fields[li_a]
		if info_s.soa_kind == 4 {
			mov_r64_imm64(e, .RCX, u64(col_f.offset))
			mov_r64_m64(e, .RDX, .RBP, -i32(hdr_slot))
			add_r64_r64(e, .RCX, .RDX)
		} else {
			mov_r64_m64(e, .RDX, .RBP, -i32(hdr_slot))
			mov_r64_m64(e, .RCX, .RDX, i32(col_f.offset))
		}
		mov_r64_r64(e, .RAX, .R12)
		mov_r64_imm64(e, .RDX, u64(fsz))
		imul_r64_r64(e, .RAX, .RDX)
		add_r64_r64(e, .RCX, .RAX)
		if is_spread_src {
			src_col_off := col_f.offset
			src_data_a := types.soa_data_current(tt, src_soa)
			if li_a < len(src_data_a.fields) { src_col_off = src_data_a.fields[li_a].offset }
			mov_r64_m64(e, .RAX, .RBP, -i32(src_temp) + i32(src_col_off))
			mov_r64_r64(e, .RDX, src_idx_reg)
			mov_r64_imm64(e, .R10, u64(fsz))
			imul_r64_r64(e, .RDX, .R10)
			add_r64_r64(e, .RAX, .RDX)
		} else if src_flat {
			mov_r64_m64(e, .RAX, .RBP, -i32(src_temp))
			mov_r64_r64(e, .RDX, src_idx_reg)
			mov_r64_imm64(e, .R10, u64(types.size_of(tt, info_s.elem)))
			imul_r64_r64(e, .RDX, .R10)
			add_r64_r64(e, .RAX, .RDX)
			if leaf_a.elem_offset != 0 {
				add_r64_imm32(e, .RAX, u32(leaf_a.elem_offset))
			}
		} else {
			lea_r64_m64(e, .RAX, .RBP, -i32(src_temp) + i32(leaf_a.elem_offset))
		}
		emit_copy_bytes(e, fsz)
	}
}
@(private)
emit_soa_reserve :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> int {
	e := &p.m.e
	req_temp := alloc_temp(p, 8)
	emit_expr(p, expr.right)
	mov_m64_r64(e, .RBP, -i32(req_temp), .RAX)
	return emit_soa_append(p, expr, req_temp)
}
@(private)
emit_make_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	info := get_allocator_backend_info(p)
	alloc_expr: ^checked.Expr = nil
	if len(expr.args) > 0 {
		alloc_expr = expr.args[0]
	}
	err_temp := alloc_temp(p, 8)
	emit_zero_bytes_at_rbp(p, -i32(err_temp), 8)
	make_base := expr.type
	for types.is_distinct(tt, make_base) {
		make_base = types.elem_of(tt, make_base)
	}
	make_kind := types.kind_of(tt, make_base)
	if make_kind == .Map {
		temp_off := alloc_temp(p, 32)
		emit_zero_bytes_at_rbp(p, -i32(temp_off), 32)
		// A capacity argument (positional in left, named cap/capacity in
		// right) reserves the bucket block, mirroring the reference
		// make_map_cap: the resulting map is non-nil, which nil checks
		// after the make observe. Evaluate it before the allocator,
		// matching the builtin's argument order.
		cap_expr := expr.left
		if cap_expr == nil {
			cap_expr = expr.right
		}
		cap_temp := 0
		if cap_expr != nil {
			cap_temp = alloc_temp(p, 8)
			emit_expr(p, cap_expr)
			mov_m64_r64(e, .RBP, -i32(cap_temp), .RAX)
		}
		if info.available {
			proc_temp := alloc_temp(p, 8)
			data_temp := alloc_temp(p, 8)
			if emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp) {
				emit_allocator_temps_to_disp(p, info, -i32(temp_off), 16, proc_temp, data_temp)
			}
		}
		if cap_temp > 0 {
			if reserve_idx := get_proc_by_base(p.m, "map_reserve_dynamic"); reserve_idx >= 0 {
				callee := &p.m.program.procs[reserve_idx]
				neg_l := new_label(p)
				ok_l := new_label(p)
				mov_r64_m64(e, .RAX, .RBP, -i32(cap_temp))
				test_r64_r64(e, .RAX, .RAX)
				emit_jcc(p, .S, neg_l)
				emit_jmp(p, ok_l)
				bind_label(p, neg_l)
				if !p.no_bounds_check {
					emit_trap_with_message(p, transmute([]u8)string("Invalid map capacity for make\n"))
					// emit_trap_with_message does not return; the
					// error store below is for the no-bounds path.
				}
				mov_r64_imm64(e, .RAX, 3) // Allocator_Error.Invalid_Argument
				mov_m64_r64(e, .RBP, -i32(err_temp), .RAX)
				emit_jmp(p, ok_l)
				bind_label(p, ok_l)
				// Only reserve a non-negative capacity (zero is a
				// no-op in the runtime and keeps the map nil).
				mov_r64_m64(e, .RAX, .RBP, -i32(cap_temp))
				test_r64_r64(e, .RAX, .RAX)
				skip_l := new_label(p)
				emit_jcc(p, .E, skip_l)
				map_ptr_temp := alloc_temp(p, 8)
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				mov_m64_r64(e, .RBP, -i32(map_ptr_temp), .RAX)
				info_temp := alloc_temp(p, 8)
				emit_map_info_ref(p, make_base)
				mov_m64_r64(e, .RBP, -i32(info_temp), .RAX)
				loc_temp := 0
				if callee.param_count >= 4 {
					loc_size := types.size_of(tt, callee.locals[3].type)
					if loc_size < 1 { loc_size = 1 }
					loc_temp = alloc_temp(p, loc_size)
					emit_zero_bytes_at_rbp(p, -i32(loc_temp), loc_size)
				}
				arg_offs := [4]int{map_ptr_temp, info_temp, cap_temp, loc_temp}
				nargs := 4 if callee.param_count >= 4 else callee.param_count
				_ = emit_direct_call(p, reserve_idx, arg_offs[:nargs])
				// The reserve returns an Allocator_Error: keep it as the
				// make expression's error. Dropping it let an out-of-memory
				// map allocation pass silently and the map was grown (and
				// succeeded) later by the first insert.
				mov_m64_r64(e, .RBP, -i32(err_temp), .RAX)
				bind_label(p, skip_l)
			}
		}
		lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		return err_temp
	}
	if make_kind == .Soa {
		return emit_soa_make(p, expr)
	}
	is_dynamic := make_kind == .Dynamic
	is_multi_ptr := make_kind == .Multi_Pointer
	header_size := 40 if is_dynamic else (8 if is_multi_ptr else 16)
	elem_type := types.elem_of(tt, make_base)
	elem_size := types.size_of(tt, elem_type)
	if elem_size < 1 {
		elem_size = 1
	}
	temp_off := alloc_temp(p, header_size)
	base := -i32(temp_off)
	emit_zero_bytes_at_rbp(p, base, header_size)
	len_temp := alloc_temp(p, 8)
	cap_temp := alloc_temp(p, 8)
	if expr.left != nil {
		emit_expr(p, expr.left)
	} else {
		xor_r32_r32(e, .RAX, .RAX)
	}
	mov_m64_r64(e, .RBP, -i32(len_temp), .RAX)
	if expr.right != nil {
		emit_expr(p, expr.right)
	} else {
		mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
	}
	mov_m64_r64(e, .RBP, -i32(cap_temp), .RAX)
	// A negative length (or, for dynamic arrays, a capacity below the length)
	// traps like the reference runtime's make_slice_error_loc /
	// make_dynamic_array_error_loc instead of quietly returning an allocation
	// error.
	len_fail_l := -1
	len_fail_end_l := -1
	if !p.no_bounds_check && !is_multi_ptr {
		len_fail_l = new_label(p)
		len_fail_end_l = new_label(p)
		mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .S, len_fail_l)
		if is_dynamic {
			mov_r64_m64(e, .RCX, .RBP, -i32(cap_temp))
			cmp_r64_r64(e, .RCX, .RAX)
			emit_jcc(p, .L, len_fail_l)
		}
	}
	size_temp := alloc_temp(p, 8)
	zero_alloc_l := new_label(p)
	done_l := new_label(p)
	write_header_l := new_label(p)
	ov_l := new_label(p)
	alloc_l := new_label(p)
	mov_r64_m64(e, .RCX, .RBP, -i32(cap_temp))
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .S, ov_l)
	mov_r64_imm64(e, .RDX, u64(elem_size))
	imul_r64_r64(e, .RCX, .RDX)
	emit_jcc(p, .O, ov_l)
	mov_m64_r64(e, .RBP, -i32(size_temp), .RCX)
	emit_jmp(p, alloc_l)
	bind_label(p, ov_l)
	mov_r32_imm32(e, .RAX, 1) // Allocator_Error.Out_Of_Memory
	mov_m64_r64(e, .RBP, -i32(err_temp), .RAX)
	emit_jmp(p, done_l)
	bind_label(p, alloc_l)
	// Capture/select the allocator (explicit argument takes precedence over context).
	use_allocator := false
	proc_temp := 0
	data_temp := 0
	if info.available {
		proc_temp = alloc_temp(p, 8)
		data_temp = alloc_temp(p, 8)
		use_allocator = emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp)
		if use_allocator && is_dynamic {
			emit_allocator_temps_to_disp(p, info, base, 24, proc_temp, data_temp)
		}
	}
	mov_r64_m64(e, .RCX, .RBP, -i32(size_temp))
	test_r64_r64(e, .RCX, .RCX)
	emit_jcc(p, .E, zero_alloc_l)
	if use_allocator {
		align_temp := alloc_temp(p, 8)
		old_size_temp := alloc_temp(p, 8)
		align_val := types.align_of(tt, elem_type)
		if align_val < 1 {
			align_val = 1
		}
		mov_r64_imm64(e, .R10, u64(align_val))
		mov_m64_r64(e, .RBP, -i32(align_temp), .R10)
		xor_r32_r32(e, .R10, .R10)
		mov_m64_r64(e, .RBP, -i32(old_size_temp), .R10)
		res_data, _, res_err, ok_alloc := emit_allocator_invoke_temps(p, info, 0, size_temp, align_temp, -1, old_size_temp, proc_temp, data_temp)
		if ok_alloc {
			fail_l := new_label(p)
			if info.ret_err_type != types.INVALID {
				emit_load_value_from_rbp(p, info.ret_err_type, -i32(res_err))
				test_r64_r64(e, .RAX, .RAX)
				emit_jcc(p, .NE, fail_l)
			}
			mov_r64_m64(e, .RAX, .RBP, -i32(res_data))
			mov_m64_r64(e, .RBP, base, .RAX)
			emit_jmp(p, write_header_l)
			bind_label(p, fail_l)
			if info.ret_err_type != types.INVALID {
				emit_load_value_from_rbp(p, info.ret_err_type, -i32(res_err))
				emit_store_value_at_rbp(p, info.ret_err_type, -i32(err_temp))
			}
			emit_jmp(p, done_l)
		} else {
			mov_r64_m64(e, .RCX, .RBP, -i32(size_temp))
			emit_mmap_alloc(p, .RCX)
			mov_m64_r64(e, .RBP, base, .RAX)
			emit_jmp(p, write_header_l)
		}
	} else {
		mov_r64_m64(e, .RCX, .RBP, -i32(size_temp))
		emit_mmap_alloc(p, .RCX)
		mov_m64_r64(e, .RBP, base, .RAX)
		emit_jmp(p, write_header_l)
	}
	bind_label(p, zero_alloc_l)
	bind_label(p, write_header_l)
	// Odin make zero-initializes; allocator blocks may be recycled.
	mov_r64_m64(e, .RDI, .RBP, base)
	mov_r64_m64(e, .RCX, .RBP, -i32(size_temp))
	xor_r32_r32(e, .RAX, .RAX)
	peep_cache_clear(e)
	append(&e.code, 0xF3, 0xAA) // rep stosb
	if !is_multi_ptr {
		mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
		mov_m64_r64(e, .RBP, base + 8, .RAX)
	}
	if is_dynamic {
		mov_r64_m64(e, .RAX, .RBP, -i32(cap_temp))
		mov_m64_r64(e, .RBP, base + 16, .RAX)
	}
	bind_label(p, done_l)
	if is_multi_ptr {
		mov_r64_m64(e, .RAX, .RBP, base)
	} else {
		lea_r64_m64(e, .RAX, .RBP, base)
	}
	if len_fail_l >= 0 {
		emit_jmp(p, len_fail_end_l)
		bind_label(p, len_fail_l)
		if is_dynamic {
			emit_trap_with_message(p, transmute([]u8)string("Invalid dynamic array parameters for make\n"))
		} else {
			emit_trap_with_message(p, transmute([]u8)string("Invalid slice length for make\n"))
		}
		bind_label(p, len_fail_end_l)
	}
	return err_temp
}

@(private)
emit_new_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	err_temp := alloc_temp(p, 8)
	emit_zero_bytes_at_rbp(p, -i32(err_temp), 8)
	alloc_expr: ^checked.Expr = nil
	if len(expr.args) > 0 {
		alloc_expr = expr.args[0]
	}
	elem_type := types.elem_of(tt, expr.type)
	size := types.size_of(tt, elem_type)
	if size < 1 {
		size = 1
	}
	info := get_allocator_backend_info(p)
	if info.available {
		proc_temp := alloc_temp(p, 8)
		data_temp := alloc_temp(p, 8)
		if emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp) {
			size_temp := alloc_temp(p, 8)
			mov_r64_imm64(e, .RAX, u64(size))
			mov_m64_r64(e, .RBP, -i32(size_temp), .RAX)
			align_temp := alloc_temp(p, 8)
			align_val := types.align_of(tt, elem_type)
			if align_val < 1 {
				align_val = 1
			}
			mov_r64_imm64(e, .RAX, u64(align_val))
			mov_m64_r64(e, .RBP, -i32(align_temp), .RAX)
			old_size_temp := alloc_temp(p, 8)
			xor_r32_r32(e, .RAX, .RAX)
			mov_m64_r64(e, .RBP, -i32(old_size_temp), .RAX)
			res_data, _, res_err, ok_alloc := emit_allocator_invoke_temps(p, info, 0, size_temp, align_temp, -1, old_size_temp, proc_temp, data_temp)
			if ok_alloc {
				fail_l := new_label(p)
				done_l := new_label(p)
				if info.ret_err_type != types.INVALID {
					emit_load_value_from_rbp(p, info.ret_err_type, -i32(res_err))
					test_r64_r64(e, .RAX, .RAX)
					emit_jcc(p, .NE, fail_l)
				}
				mov_r64_m64(e, .RAX, .RBP, -i32(res_data))
				push_r64(e, .RAX)
				mov_r64_r64(e, .RDI, .RAX)
				mov_r64_imm64(e, .RCX, u64(size))
				xor_r32_r32(e, .RAX, .RAX)
				peep_cache_clear(e)
				append(&e.code, 0xF3, 0xAA) // rep stosb
				pop_r64(e, .RAX)
				emit_jmp(p, done_l)
				bind_label(p, fail_l)
				if info.ret_err_type != types.INVALID {
					emit_load_value_from_rbp(p, info.ret_err_type, -i32(res_err))
					emit_store_value_at_rbp(p, info.ret_err_type, -i32(err_temp))
				}
				xor_r32_r32(e, .RAX, .RAX)
				bind_label(p, done_l)
				return err_temp
			}
		}
	}
	mov_r64_imm64(e, .RCX, u64(size))
	emit_mmap_alloc(p, .RCX)
	return err_temp
}

@(private)
emit_free_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	arg_kind := types.kind_of(tt, expr.left.type)
	info := get_allocator_backend_info(p)
	err_type := expr.type
	err_temp := alloc_temp(p, 8)
	emit_zero_bytes_at_rbp(p, -i32(err_temp), 8)
	alloc_expr: ^checked.Expr = nil
	if len(expr.args) > 0 {
		alloc_expr = expr.args[0]
	}
	if !info.available {
		emit_expr(p, expr.left)
		xor_r32_r32(e, .RAX, .RAX)
		return
	}
	zero_temp := alloc_temp(p, 8)
	xor_r32_r32(e, .R10, .R10)
	mov_m64_r64(e, .RBP, -i32(zero_temp), .R10)
	done_l := new_label(p)
	invoke_l := new_label(p)
	if arg_kind == .Pointer || arg_kind == .Multi_Pointer || arg_kind == .Rawptr || arg_kind == .CString {
		emit_expr(p, expr.left)
		ptr_temp := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(ptr_temp), .RAX)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, done_l)
		proc_temp := alloc_temp(p, 8)
		data_temp := alloc_temp(p, 8)
		if emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp) {
			res_data_t, res_len_t, res_err_t, ok_free := emit_allocator_invoke_temps(p, info, 1, zero_temp, zero_temp, ptr_temp, zero_temp, proc_temp, data_temp)
			_ = res_data_t
			_ = res_len_t
			if ok_free {
				if err_type != types.RAWPTR && info.ret_err_type != types.INVALID {
					emit_load_value_from_rbp(p, info.ret_err_type, -i32(res_err_t))
					emit_store_value_at_rbp(p, info.ret_err_type, -i32(err_temp))
				}
			}
		}
		emit_jmp(p, done_l)
	} else {
		emit_expr(p, expr.left)
		hdr_temp := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(hdr_temp), .RAX)
		ptr_temp := alloc_temp(p, 8)
		old_size_temp := alloc_temp(p, 8)
		proc_temp := alloc_temp(p, 8)
		data_temp := alloc_temp(p, 8)
		if arg_kind == .Soa && (types.info_of(tt, strip_distinct_mat(tt, expr.left.type)).soa_kind == 3 || types.info_of(tt, strip_distinct_mat(tt, expr.left.type)).soa_kind == 2) {
			soa_id_fd := strip_distinct_mat(tt, expr.left.type)
			is_slice_fd := types.info_of(tt, soa_id_fd).soa_kind == 2
			len_off_fd := types.soa_len_offset(tt, soa_id_fd)
			cap_temp_fd := alloc_temp(p, 8)
			// Slice SOA stores no cap/allocator: cap is the length and the
			// allocator comes from context/explicit argument.
			mov_r64_m64(e, .RAX, .RAX, i32(len_off_fd) if is_slice_fd else i32(len_off_fd + 8))
			mov_m64_r64(e, .RBP, -i32(cap_temp_fd), .RAX)
			_, total_fd := soa_col_offsets_runtime(p, soa_id_fd, cap_temp_fd)
			mov_r64_m64(e, .RAX, .RBP, -i32(hdr_temp))
			mov_r64_m64(e, .RCX, .RAX, 0)
			mov_m64_r64(e, .RBP, -i32(ptr_temp), .RCX)
			mov_r64_m64(e, .RDX, .RBP, -i32(total_fd))
			mov_m64_r64(e, .RBP, -i32(old_size_temp), .RDX)
			if is_slice_fd {
				emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp)
			} else {
				mov_r64_m64(e, .RDX, .RAX, i32(len_off_fd + 16 + info.proc_off))
				mov_m64_r64(e, .RBP, -i32(proc_temp), .RDX)
				mov_r64_m64(e, .RDX, .RAX, i32(len_off_fd + 16 + info.data_off))
				mov_m64_r64(e, .RBP, -i32(data_temp), .RDX)
				mov_r64_m64(e, .RDX, .RBP, -i32(proc_temp))
				test_r64_r64(e, .RDX, .RDX)
				have_alloc_fd := new_label(p)
				emit_jcc(p, .NE, have_alloc_fd)
				emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp)
				bind_label(p, have_alloc_fd)
			}
			mov_r64_m64(e, .RCX, .RBP, -i32(ptr_temp))
			test_r64_r64(e, .RCX, .RCX)
			skip_free_fd := new_label(p)
			emit_jcc(p, .E, skip_free_fd)
			_, _, res_err_fd, ok_free_fd := emit_allocator_invoke_temps(p, info, 1, zero_temp, zero_temp, ptr_temp, old_size_temp, proc_temp, data_temp)
			if ok_free_fd && err_type != types.RAWPTR && info.ret_err_type != types.INVALID {
				emit_load_value_from_rbp(p, info.ret_err_type, -i32(res_err_fd))
				emit_store_value_at_rbp(p, err_type, -i32(err_temp))
			}
			bind_label(p, skip_free_fd)
			// Zero the header.
			emit_expr(p, expr.left)
			xor_r32_r32(e, .R10, .R10)
			for off_fd := 0; off_fd < types.size_of(tt, expr.left.type); off_fd += 8 {
				mov_m64_r64(e, .RAX, i32(off_fd), .R10)
			}
			for off_fd2 := types.size_of(tt, expr.left.type) &~ 7; off_fd2 < types.size_of(tt, expr.left.type); off_fd2 += 1 {
				mov_m8_r64(e, .RAX, i32(off_fd2), .R10)
			}
			emit_jmp(p, done_l)
		} else if arg_kind == .Dynamic && types.info_of(tt, expr.left.type).is_fixed_cap {
			mov_r64_imm64(e, .RCX, 0)
			mov_m64_r64(e, .RBP, -i32(ptr_temp), .RCX)
		} else if arg_kind == .Dynamic {
			mov_r64_m64(e, .RCX, .RAX, 0)
			mov_m64_r64(e, .RBP, -i32(ptr_temp), .RCX)
			base_dyn := expr.left.type
			for types.is_distinct(tt, base_dyn) { base_dyn = types.elem_of(tt, base_dyn) }
			elem_size := types.size_of(tt, types.elem_of(tt, base_dyn))
			if elem_size < 1 { elem_size = 1 }
			mov_r64_m64(e, .RDX, .RAX, 16)
			mov_r64_imm64(e, .R10, u64(elem_size))
			imul_r64_r64(e, .RDX, .R10)
			mov_m64_r64(e, .RBP, -i32(old_size_temp), .RDX)
			mov_r64_m64(e, .RDX, .RAX, i32(24 + info.proc_off))
			mov_m64_r64(e, .RBP, -i32(proc_temp), .RDX)
			mov_r64_m64(e, .RDX, .RAX, i32(24 + info.data_off))
			mov_m64_r64(e, .RBP, -i32(data_temp), .RDX)
			mov_r64_m64(e, .RDX, .RBP, -i32(proc_temp))
			test_r64_r64(e, .RDX, .RDX)
			emit_jcc(p, .NE, invoke_l)
			emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp)
		} else if arg_kind == .Slice || arg_kind == .String {
			mov_r64_m64(e, .RCX, .RAX, 0)
			mov_m64_r64(e, .RBP, -i32(ptr_temp), .RCX)
			old_size_val := 1
			if arg_kind == .Slice {
				old_size_val = types.size_of(tt, types.elem_of(tt, expr.left.type))
				if old_size_val < 1 { old_size_val = 1 }
			}
			mov_r64_m64(e, .RDX, .RAX, 8)
			if old_size_val != 1 {
				mov_r64_imm64(e, .R10, u64(old_size_val))
				imul_r64_r64(e, .RDX, .R10)
			}
			mov_m64_r64(e, .RBP, -i32(old_size_temp), .RDX)
			emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp)
		} else {
			// Map: data pointer has log2 capacity in the low six bits.
			mov_r64_m64(e, .RCX, .RAX, 0)
			mov_r64_imm64(e, .RDX, ~u64(63))
			and_r64_r64(e, .RCX, .RDX)
			mov_m64_r64(e, .RBP, -i32(ptr_temp), .RCX)
			mov_r64_imm64(e, .RDX, 0)
			mov_m64_r64(e, .RBP, -i32(old_size_temp), .RDX)
			mov_r64_m64(e, .RDX, .RAX, i32(16 + info.proc_off))
			mov_m64_r64(e, .RBP, -i32(proc_temp), .RDX)
			mov_r64_m64(e, .RDX, .RAX, i32(16 + info.data_off))
			mov_m64_r64(e, .RBP, -i32(data_temp), .RDX)
			mov_r64_m64(e, .RDX, .RBP, -i32(proc_temp))
			test_r64_r64(e, .RDX, .RDX)
			emit_jcc(p, .NE, invoke_l)
			emit_allocator_to_temps(p, info, alloc_expr, proc_temp, data_temp)
		}
		bind_label(p, invoke_l)
		mov_r64_m64(e, .RCX, .RBP, -i32(ptr_temp))
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(p, .E, done_l)
		res_data_t, res_len_t, res_err_t, ok_free := emit_allocator_invoke_temps(p, info, 1, zero_temp, zero_temp, ptr_temp, old_size_temp, proc_temp, data_temp)
		_ = res_data_t
		_ = res_len_t
		if ok_free {
			if err_type != types.RAWPTR && info.ret_err_type != types.INVALID {
				emit_load_value_from_rbp(p, info.ret_err_type, -i32(res_err_t))
				emit_store_value_at_rbp(p, info.ret_err_type, -i32(err_temp))
			}
		}
		emit_jmp(p, done_l)
	}
	bind_label(p, done_l)
	if err_type != types.RAWPTR {
		emit_load_value_from_rbp(p, err_type, -i32(err_temp))
	} else {
		xor_r32_r32(e, .RAX, .RAX)
	}
}

@(private)
emit_append_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	if types.kind_of(tt, strip_distinct_mat(tt, expr.left.type)) == .Soa {
		return emit_soa_append(p, expr)
	}
	dyn_base := expr.left.type
	for types.is_distinct(tt, dyn_base) {
		dyn_base = types.elem_of(tt, dyn_base)
	}
	elem_type := types.elem_of(tt, dyn_base)
	elem_size := types.size_of(tt, elem_type)
	is_spread := expr.or_index == 1
	spread_temp := 0
	stage_temps := make([dynamic]int, 0, 4)
	defer delete(stage_temps)
	staged_temp := 0
	spread_bytes_temp := 0
	if is_spread {
		emit_expr(p, expr.args[0])
		spread_temp = alloc_temp(p, 16)
		emit_copy_bytes_to(e, 16, .RBP, -i32(spread_temp))
	} else {
		for arg in expr.args {
			emit_expr(p, arg)
			t := alloc_temp(p, elem_size)
			emit_store_value_at_rbp(p, elem_type, -i32(t))
			append(&stage_temps, t)
		}
	}
	header_temp := alloc_temp(p, 8)
	newcap_temp := alloc_temp(p, 8)
	buf_temp := alloc_temp(p, 8)
	count_temp := alloc_temp(p, 8)
	err_temp := alloc_temp(p, 8)
	emit_zero_bytes_at_rbp(p, -i32(err_temp), 8)
	append_error_label := new_label(p)
	append_done_label := new_label(p)
	nil_hdr_l := new_label(p)
	append_end_l := new_label(p)
	emit_lvalue_addr(p, expr.left)
	mov_m64_r64(e, .RBP, -i32(header_temp), .RAX)
	mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
	if is_spread {
		mov_r64_m64(e, .R8, .RBP, -i32(spread_temp) + 8)
	} else {
		mov_r64_imm64(e, .R8, u64(len(expr.args)))
	}
	mov_m64_r64(e, .RBP, -i32(count_temp), .R8)
	if types.info_of(tt, dyn_base).is_fixed_cap {
		cap_fx := types.info_of(tt, dyn_base).array_len
		len_off_fx := i32(types.fixed_cap_len_offset(tt, elem_type, cap_fx))
		fixed_done := new_label(p)
		// R11 = avail = cap - len; R10 = write_count = min(avail, count)
		mov_r64_imm64(e, .R11, u64(cap_fx))
		mov_r64_m64(e, .RCX, .R9, len_off_fx)
		sub_r64_r64(e, .R11, .RCX)
		mov_r64_m64(e, .R10, .RBP, -i32(count_temp))
		cmp_r64_r64(e, .R10, .R11)
		keep_wc := new_label(p)
		emit_jcc(p, .BE, keep_wc)
		mov_r64_r64(e, .R10, .R11)
		bind_label(p, keep_wc)
		if is_spread {
			xor_r32_r32(e, .R11, .R11)
			loop_fx := new_label(p)
			done_write_fx := new_label(p)
			bind_label(p, loop_fx)
			cmp_r64_r64(e, .R11, .R10)
			emit_jcc(p, .AE, done_write_fx)
			mov_r64_m64(e, .RAX, .RBP, -i32(spread_temp))
			mov_r64_r64(e, .RDX, .R11)
			emit_scale_reg(p, .RDX, elem_size)
			add_r64_r64(e, .RAX, .RDX)
			mov_r64_m64(e, .RCX, .R9, len_off_fx)
			add_r64_r64(e, .RCX, .R11)
			mov_r64_imm64(e, .RDX, u64(elem_size))
			imul_r64_r64(e, .RCX, .RDX)
			add_r64_r64(e, .RCX, .R9)
			emit_copy_bytes(e, elem_size)
			add_r64_imm32(e, .R11, 1)
			emit_jmp(p, loop_fx)
			bind_label(p, done_write_fx)
		} else {
			mov_r64_m64(e, .R10, .R9, len_off_fx)
			emit_scale_reg(p, .R10, elem_size)
			for stage_t, si_fx in stage_temps {
				skip_i := new_label(p)
				mov_r64_imm64(e, .RCX, u64(cap_fx))
				mov_r64_m64(e, .RDX, .R9, len_off_fx)
				sub_r64_r64(e, .RCX, .RDX)
				cmp_r64_imm32(e, .RCX, u32(si_fx))
				emit_jcc(p, .BE, skip_i)
				lea_r64_m64(e, .RAX, .RBP, -i32(stage_t))
				mov_r64_r64(e, .RCX, .R10)
				if si_fx > 0 {
					add_r64_imm32(e, .RCX, u32(si_fx * elem_size))
				}
				add_r64_r64(e, .RCX, .R9)
				emit_copy_bytes(e, elem_size)
				bind_label(p, skip_i)
			}
			mov_r64_m64(e, .R10, .RBP, -i32(count_temp))
			mov_r64_imm64(e, .RCX, u64(cap_fx))
			mov_r64_m64(e, .RDX, .R9, len_off_fx)
			sub_r64_r64(e, .RCX, .RDX)
			cmp_r64_r64(e, .R10, .RCX)
			keep_wc2 := new_label(p)
			emit_jcc(p, .BE, keep_wc2)
			mov_r64_r64(e, .R10, .RCX)
			bind_label(p, keep_wc2)
		}
		mov_r64_m64(e, .RAX, .R9, len_off_fx)
		add_r64_r64(e, .RAX, .R10)
		mov_m64_r64(e, .R9, len_off_fx, .RAX)
		// The append expression's value is the number of elements appended
		// (R10 = min(requested, available)), not the updated length.
		mov_r64_r64(e, .RAX, .R10)
		bind_label(p, fixed_done)
		return err_temp
	}
	// A nil header (a missing map key's &m[k], or a nil ^[dynamic]T) appends
	// nothing: the runtime append_elem/_elems nil-checks its array pointer
	// and reports (0, nil), and &m[k] for a missing key is nil without
	// inserting. Fixed-capacity append has no such runtime check and
	// dereferences the header, so it stays unguarded above.
	mov_r64_m64(e, .RAX, .RBP, -i32(header_temp))
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, nil_hdr_l)
	if is_spread {
		// Stage the source bytes only if they alias the destination buffer:
		// growth below may free that buffer (append(&d, ..d[:])).
		staged_temp       = alloc_temp(p, 8)
		spread_bytes_temp = alloc_temp(p, 8)
		src_temp          := alloc_temp(p, 8)
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RBP, -i32(staged_temp), .RAX)
		mov_r64_m64(e, .RCX, .RBP, -i32(spread_temp) + 8)
		mov_r64_imm64(e, .R8, u64(elem_size))
		imul_r64_r64(e, .RCX, .R8)
		mov_m64_r64(e, .RBP, -i32(spread_bytes_temp), .RCX)
		test_r64_r64(e, .RCX, .RCX)
		no_stage := new_label(p)
		emit_jcc(p, .E, no_stage)
		mov_r64_m64(e, .R10, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RDX, .R10, 0)
		mov_r64_m64(e, .R8, .R10, 16)
		mov_r64_imm64(e, .R11, u64(elem_size))
		imul_r64_r64(e, .R8, .R11)
		add_r64_r64(e, .R8, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(spread_temp))
		cmp_r64_r64(e, .RAX, .R8)
		emit_jcc(p, .AE, no_stage)
		add_r64_r64(e, .RCX, .RAX)
		cmp_r64_r64(e, .RCX, .RDX)
		emit_jcc(p, .BE, no_stage)
		// The source overlaps the destination allocation: copy it aside.
		mov_m64_r64(e, .RBP, -i32(src_temp), .RAX)
		mov_r64_m64(e, .RCX, .RBP, -i32(spread_bytes_temp))
		emit_mmap_alloc(p, .RCX)
		mov_m64_r64(e, .RBP, -i32(staged_temp), .RAX)
		mov_m64_r64(e, .RBP, -i32(spread_temp), .RAX)
		mov_r64_r64(e, .RCX, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(src_temp))
		mov_r64_m64(e, .RDX, .RBP, -i32(spread_bytes_temp))
		copy_loop_st := new_label(p)
		copy_done_st := new_label(p)
		bind_label(p, copy_loop_st)
		test_r64_r64(e, .RDX, .RDX)
		emit_jcc(p, .E, copy_done_st)
		movzx_r32_m8(e, .R10, .RAX, 0)
		mov_m8_r64(e, .RCX, 0, .R10)
		add_r64_imm32(e, .RAX, 1)
		add_r64_imm32(e, .RCX, 1)
		sub_r64_imm32(e, .RDX, 1)
		emit_jmp(p, copy_loop_st)
		bind_label(p, copy_done_st)
		bind_label(p, no_stage)
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .R8, .RBP, -i32(count_temp))
	}
	mov_r64_m64(e, .RCX, .R9, 8)
	add_r64_r64(e, .RCX, .R8)
	mov_r64_m64(e, .RDX, .R9, 16)
	cmp_r64_r64(e, .RCX, .RDX)
	skip_grow := new_label(p)
	emit_jcc(p, .BE, skip_grow)
	mov_r64_r64(e, .RAX, .RDX)
	add_r64_r64(e, .RAX, .RAX)
	test_r64_r64(e, .RAX, .RAX)
	have_first := new_label(p)
	emit_jcc(p, .NE, have_first)
	mov_r64_imm64(e, .RAX, 4)
	bind_label(p, have_first)
	grow_loop := new_label(p)
	grow_done := new_label(p)
	bind_label(p, grow_loop)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .AE, grow_done)
	add_r64_r64(e, .RAX, .RAX)
	emit_jmp(p, grow_loop)
	bind_label(p, grow_done)
	mov_m64_r64(e, .RBP, -i32(newcap_temp), .RAX)
	alloc_info := get_allocator_backend_info(p)
	if alloc_info.available {
		size_temp := alloc_temp(p, 8)
		align_temp := alloc_temp(p, 8)
		old_size_temp := alloc_temp(p, 8)
		old_ptr_temp := alloc_temp(p, 8)
		proc_temp := alloc_temp(p, 8)
		data_temp := alloc_temp(p, 8)
		zero_temp := alloc_temp(p, 8)
		emit_scale_reg(p, .RAX, elem_size)
		mov_m64_r64(e, .RBP, -i32(size_temp), .RAX)
		align_val := types.align_of(tt, elem_type)
		if align_val < 1 { align_val = 1 }
		mov_r64_imm64(e, .R10, u64(align_val))
		mov_m64_r64(e, .RBP, -i32(align_temp), .R10)
		xor_r32_r32(e, .R10, .R10)
		mov_m64_r64(e, .RBP, -i32(zero_temp), .R10)
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RAX, .R9, 0)
		mov_m64_r64(e, .RBP, -i32(old_ptr_temp), .RAX)
		mov_r64_m64(e, .RDX, .R9, 16)
		mov_r64_imm64(e, .R10, u64(elem_size))
		imul_r64_r64(e, .RDX, .R10)
		mov_m64_r64(e, .RBP, -i32(old_size_temp), .RDX)
		mov_r64_m64(e, .RAX, .R9, i32(24 + alloc_info.proc_off))
		mov_m64_r64(e, .RBP, -i32(proc_temp), .RAX)
		mov_r64_m64(e, .RAX, .R9, i32(24 + alloc_info.data_off))
		mov_m64_r64(e, .RBP, -i32(data_temp), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(proc_temp))
		test_r64_r64(e, .RAX, .RAX)
		has_proc_l := new_label(p)
		emit_jcc(p, .NE, has_proc_l)
		emit_context_allocator_to_temps(p, alloc_info, proc_temp, data_temp)
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RAX, .RBP, -i32(proc_temp))
		mov_m64_r64(e, .R9, i32(24 + alloc_info.proc_off), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(data_temp))
		mov_m64_r64(e, .R9, i32(24 + alloc_info.data_off), .RAX)
		bind_label(p, has_proc_l)
		// Grow via allocator Resize when there is an old buffer (so arena
		// allocators can extend in place); fall back to Alloc+copy+Free
		// when the old pointer is nil or Resize is not implemented.
		resize_done_l := new_label(p)
		alloc_path_l := new_label(p)
		mov_r64_m64(e, .RAX, .RBP, -i32(old_ptr_temp))
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, alloc_path_l)
		res_rsz, _, res_rsz_err, ok_rsz := emit_allocator_invoke_temps(p, alloc_info, 3, size_temp, align_temp, old_ptr_temp, old_size_temp, proc_temp, data_temp)
		if ok_rsz {
			err_type_ap := append_error_type(tt)
			emit_load_value_from_rbp(p, err_type_ap, -i32(res_rsz_err))
			emit_store_value_at_rbp(p, err_type_ap, -i32(err_temp))
			cmp_r64_imm32(e, .RAX, 4)
			emit_jcc(p, .E, alloc_path_l)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .NE, append_error_label)
			// A nil result for a non-zero request is a failed allocation even
			// when the allocator reports no error.
			resize_data_ok_l := new_label(p)
			mov_r64_m64(e, .RAX, .RBP, -i32(size_temp))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, resize_data_ok_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(res_rsz))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .NE, resize_data_ok_l)
			emit_jmp(p, append_error_label)
			bind_label(p, resize_data_ok_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(res_rsz))
			mov_m64_r64(e, .RBP, -i32(buf_temp), .RAX)
			test_r64_r64(e, .RAX, .RAX)
			got_rsz_buf_l := new_label(p)
			emit_jcc(p, .NE, got_rsz_buf_l)
			mov_r64_m64(e, .RCX, .RBP, -i32(size_temp))
			test_r64_r64(e, .RCX, .RCX)
			emit_jcc(p, .E, got_rsz_buf_l)
			mov_r64_imm64(e, .RAX, 1) // Allocator_Error.Out_Of_Memory
			emit_store_value_at_rbp(p, err_type_ap, -i32(err_temp))
			emit_jmp(p, append_error_label)
			bind_label(p, got_rsz_buf_l)
			emit_jmp(p, resize_done_l)
		}
		bind_label(p, alloc_path_l)
		res_new, _, res_new_err, ok_new := emit_allocator_invoke_temps(p, alloc_info, 0, size_temp, align_temp, -1, zero_temp, proc_temp, data_temp)
		if ok_new {
			err_type_ap := append_error_type(tt)
			emit_load_value_from_rbp(p, err_type_ap, -i32(res_new_err))
			emit_store_value_at_rbp(p, err_type_ap, -i32(err_temp))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .NE, append_error_label)
			// A nil result for a non-zero request is a failed allocation even
			// when the allocator reports no error.
			alloc_data_ok_l := new_label(p)
			mov_r64_m64(e, .RAX, .RBP, -i32(size_temp))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, alloc_data_ok_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(res_new))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .NE, alloc_data_ok_l)
			emit_jmp(p, append_error_label)
			bind_label(p, alloc_data_ok_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(res_new))
			mov_m64_r64(e, .RBP, -i32(buf_temp), .RAX)
			// nil data with no error but non-zero size => Out_Of_Memory (e.g. mem.nil_allocator).
			test_r64_r64(e, .RAX, .RAX)
			got_buf_l := new_label(p)
			emit_jcc(p, .NE, got_buf_l)
			mov_r64_m64(e, .RCX, .RBP, -i32(size_temp))
			test_r64_r64(e, .RCX, .RCX)
			emit_jcc(p, .E, got_buf_l)
			mov_r64_imm64(e, .RAX, 1) // Allocator_Error.Out_Of_Memory
			emit_store_value_at_rbp(p, err_type_ap, -i32(err_temp))
			emit_jmp(p, append_error_label)
			bind_label(p, got_buf_l)
		}
		// Copy the old elements into the new buffer.
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RDX, .R9, 8)
		mov_r64_imm64(e, .RAX, u64(elem_size))
		imul_r64_r64(e, .RDX, .RAX)
		mov_r64_m64(e, .RAX, .R9, 0)
		mov_r64_m64(e, .RCX, .RBP, -i32(buf_temp))
		emit_runtime_byte_copy(p)
		// Free the old buffer if present, using the same allocator.
		mov_r64_m64(e, .RAX, .RBP, -i32(old_ptr_temp))
		test_r64_r64(e, .RAX, .RAX)
		skip_free_l := new_label(p)
		emit_jcc(p, .E, skip_free_l)
		res_fdata, res_flen, res_ferr, _ok_free := emit_allocator_invoke_temps(p, alloc_info, 1, zero_temp, zero_temp, old_ptr_temp, old_size_temp, proc_temp, data_temp)
		_ = res_fdata
		_ = res_flen
		_ = res_ferr
		bind_label(p, skip_free_l)
		bind_label(p, resize_done_l)
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RAX, .RBP, -i32(buf_temp))
		mov_m64_r64(e, .R9, 0, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(newcap_temp))
		mov_m64_r64(e, .R9, 16, .RAX)
	} else {
		emit_scale_reg(p, .RAX, elem_size)
		mov_r64_r64(e, .RSI, .RAX)
		mov_r32_imm32(e, .RDI, 0)
		mov_r32_imm32(e, .RDX, 3)
		mov_r64_imm64(e, .R10, 0x22)
		mov_r64_imm64(e, .R8, ~u64(0))
		mov_r32_imm32(e, .R9, 0)
		mov_r64_imm64(e, .RAX, 9)
		syscall(e)
		mov_m64_r64(e, .RBP, -i32(buf_temp), .RAX)
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RDX, .R9, 8)
		mov_r64_imm64(e, .RAX, u64(elem_size))
		imul_r64_r64(e, .RDX, .RAX)
		mov_r64_m64(e, .RAX, .R9, 0)
		mov_r64_m64(e, .RCX, .RBP, -i32(buf_temp))
		emit_runtime_byte_copy(p)
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RAX, .RBP, -i32(buf_temp))
		mov_m64_r64(e, .R9, 0, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(newcap_temp))
		mov_m64_r64(e, .R9, 16, .RAX)
	}
	bind_label(p, skip_grow)
	if is_spread {
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RAX, .R9, 0)
		mov_r64_r64(e, .RCX, .RAX)
		mov_r64_m64(e, .RDX, .R9, 8)
		mov_r64_imm64(e, .RAX, u64(elem_size))
		imul_r64_r64(e, .RDX, .RAX)
		add_r64_r64(e, .RCX, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(spread_temp))
		mov_r64_m64(e, .RDX, .RBP, -i32(spread_temp) + 8)
		mov_r64_imm64(e, .R8, u64(elem_size))
		imul_r64_r64(e, .RDX, .R8)
		emit_runtime_byte_copy(p)
	} else {
		for t, i in stage_temps {
			mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
			mov_r64_m64(e, .RAX, .R9, 0)
			mov_r64_r64(e, .RCX, .RAX)
			mov_r64_m64(e, .RDX, .R9, 8)
			add_r64_imm32(e, .RDX, u32(i))
			mov_r64_imm64(e, .RAX, u64(elem_size))
			imul_r64_r64(e, .RDX, .RAX)
			add_r64_r64(e, .RCX, .RDX)
			lea_r64_m64(e, .RAX, .RBP, -i32(t))
			mov_r64_imm64(e, .RDX, u64(elem_size))
			emit_runtime_byte_copy(p)
		}
	}
	mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
	mov_r64_m64(e, .RAX, .R9, 8)
	if is_spread {
		mov_r64_m64(e, .RCX, .RBP, -i32(spread_temp) + 8)
		add_r64_r64(e, .RAX, .RCX)
	} else {
		add_r64_imm32(e, .RAX, u32(len(expr.args)))
	}
	mov_m64_r64(e, .R9, 8, .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(count_temp))
	emit_jmp(p, append_done_label)
	bind_label(p, append_error_label)
	// Partial success (mirrors runtime _append_elems): fill whatever
	// room remains in the existing capacity and report that count.
	{
		partial_temp := alloc_temp(p, 8)
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RAX, .R9, 16)
		mov_r64_m64(e, .RCX, .R9, 8)
		sub_r64_r64(e, .RAX, .RCX)
		mov_m64_r64(e, .RBP, -i32(partial_temp), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(count_temp))
		mov_r64_m64(e, .RCX, .RBP, -i32(partial_temp))
		cmp_r64_r64(e, .RAX, .RCX)
		room_ge_l := new_label(p)
		emit_jcc(p, .AE, room_ge_l)
		mov_m64_r64(e, .RBP, -i32(partial_temp), .RAX)
		bind_label(p, room_ge_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(partial_temp))
		test_r64_r64(e, .RAX, .RAX)
		no_partial_l := new_label(p)
		emit_jcc(p, .E, no_partial_l)
		if is_spread {
			mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
			mov_r64_m64(e, .RAX, .R9, 0)
			mov_r64_r64(e, .RCX, .RAX)
			mov_r64_m64(e, .RDX, .R9, 8)
			mov_r64_imm64(e, .RAX, u64(elem_size))
			imul_r64_r64(e, .RDX, .RAX)
			add_r64_r64(e, .RCX, .RDX)
			mov_r64_m64(e, .RAX, .RBP, -i32(spread_temp))
			mov_r64_m64(e, .RDX, .RBP, -i32(partial_temp))
			mov_r64_imm64(e, .R8, u64(elem_size))
			imul_r64_r64(e, .RDX, .R8)
			emit_runtime_byte_copy(p)
		} else {
			for t_pa, i_pa in stage_temps {
				mov_r64_m64(e, .RAX, .RBP, -i32(partial_temp))
				cmp_r64_imm32(e, .RAX, u32(i_pa))
				skip_pa_l := new_label(p)
				emit_jcc(p, .LE, skip_pa_l)
				mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
				mov_r64_m64(e, .RAX, .R9, 0)
				mov_r64_r64(e, .RCX, .RAX)
				mov_r64_m64(e, .RDX, .R9, 8)
				add_r64_imm32(e, .RDX, u32(i_pa))
				mov_r64_imm64(e, .RAX, u64(elem_size))
				imul_r64_r64(e, .RDX, .RAX)
				add_r64_r64(e, .RCX, .RDX)
				lea_r64_m64(e, .RAX, .RBP, -i32(t_pa))
				mov_r64_imm64(e, .RDX, u64(elem_size))
				emit_runtime_byte_copy(p)
				bind_label(p, skip_pa_l)
			}
		}
		mov_r64_m64(e, .R9, .RBP, -i32(header_temp))
		mov_r64_m64(e, .RAX, .R9, 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(partial_temp))
		add_r64_r64(e, .RAX, .RCX)
		mov_m64_r64(e, .R9, 8, .RAX)
		bind_label(p, no_partial_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(partial_temp))
	}
	bind_label(p, append_done_label)
	if is_spread {
		// Release the staged copy, if one was made.
		no_unmap := new_label(p)
		mov_r64_m64(e, .RDI, .RBP, -i32(staged_temp))
		test_r64_r64(e, .RDI, .RDI)
		emit_jcc(p, .E, no_unmap)
		mov_r64_m64(e, .RSI, .RBP, -i32(spread_bytes_temp))
		mov_r32_imm32(e, .RAX, 11) // SYS_munmap
		syscall(e)
		bind_label(p, no_unmap)
	}
	emit_jmp(p, append_end_l)
	bind_label(p, nil_hdr_l)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(p, append_end_l)
	return err_temp
}

@(private)
emit_lock_xadd_mem_rcx :: proc(e: ^Emitter, src: Reg, opcode: u8) {
	// lock <op> [rcx], src  (opcode: 0x01 add, 0x29 sub, 0x21 and, 0x09 or, 0x31 xor, 0x87 xchg, 0xC1 xadd handled separately)
	// LOCK prefix must precede REX, otherwise both are ignored.
	peep_cache_clear(e)
	append(&e.code, 0xF0)
	emit_rex_bits(e, true, false, false, (u8(src) & 0x08) != 0)
	append(&e.code, opcode, 0x01 | ((u8(src) & 0x07) << 3))
}

@(private)
emit_lock_xadd_rcx :: proc(e: ^Emitter, src: Reg, asz: int = 8) {
	// lock xadd [rcx], src: the store goes through an unknown pointer (any
	// escaped frame slot may be its target) and src receives the old memory
	// value, so no cached slot or register fact survives it.
	peep_cache_clear(e)
	append(&e.code, 0xF0)
	if asz == 2 {
		append(&e.code, 0x66)
	}
	emit_rex_bits(e, asz >= 8, false, false, (u8(src) & 0x08) != 0)
	if asz == 1 {
		append(&e.code, 0x0F, 0xC0, 0x01 | ((u8(src) & 0x07) << 3))
	} else {
		append(&e.code, 0x0F, 0xC1, 0x01 | ((u8(src) & 0x07) << 3))
	}
}

@(private)
emit_lock_xchg_mem_rcx :: proc(e: ^Emitter, src: Reg, asz: int = 8) {
	// lock xchg [rcx], src: unknown-pointer store plus src written with the
	// old memory value (see emit_lock_xadd_rcx).
	peep_cache_clear(e)
	append(&e.code, 0xF0)
	if asz == 2 {
		append(&e.code, 0x66)
	}
	emit_rex_bits(e, asz >= 8, false, false, (u8(src) & 0x08) != 0)
	if asz == 1 {
		append(&e.code, 0x86, 0x01 | ((u8(src) & 0x07) << 3))
	} else {
		append(&e.code, 0x87, 0x01 | ((u8(src) & 0x07) << 3))
	}
}

@(private)
emit_lock_cmpxchg_mem_rcx :: proc(e: ^Emitter, src: Reg, asz: int = 8) {
	// lock cmpxchg [rcx], src: unknown-pointer store; rax always ends up with
	// the old memory value (see emit_lock_xadd_rcx).
	peep_cache_clear(e)
	append(&e.code, 0xF0)
	if asz == 2 {
		append(&e.code, 0x66)
	}
	emit_rex_bits(e, asz >= 8, false, false, (u8(src) & 0x08) != 0)
	if asz == 1 {
		append(&e.code, 0x0F, 0xB0, 0x01 | ((u8(src) & 0x07) << 3))
	} else {
		append(&e.code, 0x0F, 0xB1, 0x01 | ((u8(src) & 0x07) << 3))
	}
}

@(private)
emit_int128_negate_slot :: proc(p: ^Proc_Builder, off: int) {
	e := &p.m.e
	xor_r32_r32(e, .R9, .R9)
	mov_r64_m64(e, .RAX, .RBP, -i32(off))
	not_r64(e, .RAX)
	add_r64_imm32(e, .RAX, 1)
	mov_m64_r64(e, .RBP, -i32(off), .RAX)
	mov_r64_m64(e, .RCX, .RBP, -i32(off) + 8)
	not_r64(e, .RCX)
	adc_r64_r64(e, .RCX, .R9)
	mov_m64_r64(e, .RBP, -i32(off) + 8, .RCX)
}

@(private)
emit_int128_dynamic_shift_slots :: proc(p: ^Proc_Builder, is_shl: bool, signed_right: bool, t1: int) {
	e := &p.m.e
	done_l := new_label(p)
	mov_r64_r64(e, .R10, .RAX) // shift count
	test_r64_r64(e, .R10, .R10)
	nz_l := new_label(p)
	emit_jcc(p, .NE, nz_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(t1))
	mov_r64_m64(e, .RDX, .RBP, -i32(t1) + 8)
	emit_jmp(p, done_l)
	bind_label(p, nz_l)
	mov_r32_imm32(e, .RCX, 128)
	cmp_r64_r64(e, .R10, .RCX)
	lt128_l := new_label(p)
	emit_jcc(p, .B, lt128_l)
	if signed_right {
		mov_r64_m64(e, .RDX, .RBP, -i32(t1) + 8)
		sar_r64_imm8(e, .RDX, 63)
		mov_r64_r64(e, .RAX, .RDX)
	} else {
		xor_r32_r32(e, .RAX, .RAX)
		xor_r32_r32(e, .RDX, .RDX)
	}
	emit_jmp(p, done_l)
	bind_label(p, lt128_l)
	mov_r32_imm32(e, .RCX, 64)
	cmp_r64_r64(e, .R10, .RCX)
	lt64_l := new_label(p)
	emit_jcc(p, .B, lt64_l)
	sub_r64_imm32(e, .R10, 64)
	if is_shl {
		mov_r64_m64(e, .RDX, .RBP, -i32(t1))
		mov_r64_r64(e, .RCX, .R10)
		shl_r64_cl(e, .RDX)
		xor_r32_r32(e, .RAX, .RAX)
	} else if signed_right {
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_r64(e, .RDX, .RAX)
		sar_r64_imm8(e, .RDX, 63)
		mov_r64_r64(e, .RCX, .R10)
		sar_r64_cl(e, .RAX)
	} else {
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_r64(e, .RCX, .R10)
		shr_r64_cl(e, .RAX)
		xor_r32_r32(e, .RDX, .RDX)
	}
	emit_jmp(p, done_l)
	bind_label(p, lt64_l)
	mov_r64_m64(e, .R8, .RBP, -i32(t1))
	mov_r64_m64(e, .R9, .RBP, -i32(t1) + 8)
	if is_shl {
		mov_r64_r64(e, .RAX, .R8)
		mov_r64_r64(e, .RCX, .R10)
		shl_r64_cl(e, .RAX)
		mov_r32_imm32(e, .RCX, 64)
		sub_r64_r64(e, .RCX, .R10)
		mov_r64_r64(e, .R11, .R8)
		shr_r64_cl(e, .R11)
		mov_r64_r64(e, .RDX, .R9)
		mov_r64_r64(e, .RCX, .R10)
		shl_r64_cl(e, .RDX)
		or_r64_r64(e, .RDX, .R11)
	} else {
		mov_r64_r64(e, .RAX, .R8)
		mov_r64_r64(e, .RCX, .R10)
		shr_r64_cl(e, .RAX)
		mov_r32_imm32(e, .RCX, 64)
		sub_r64_r64(e, .RCX, .R10)
		mov_r64_r64(e, .R11, .R9)
		shl_r64_cl(e, .R11)
		or_r64_r64(e, .RAX, .R11)
		mov_r64_r64(e, .RDX, .R9)
		mov_r64_r64(e, .RCX, .R10)
		if signed_right {
			sar_r64_cl(e, .RDX)
		} else {
			shr_r64_cl(e, .RDX)
		}
	}
	bind_label(p, done_l)
}

@(private)
emit_int128_divmod_slots :: proc(p: ^Proc_Builder, op: checked.Binary_Op, signed128: bool, t1, t2: int) {
	e := &p.m.e
	q_off := alloc_temp(p, 16)
	r_off := alloc_temp(p, 16)
	xor_r32_r32(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(q_off), .RAX)
	mov_m64_r64(e, .RBP, -i32(q_off) + 8, .RAX)
	mov_m64_r64(e, .RBP, -i32(r_off), .RAX)
	mov_m64_r64(e, .RBP, -i32(r_off) + 8, .RAX)
	if signed128 {
		xor_r32_r32(e, .R11, .R11)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		test_r64_r64(e, .RAX, .RAX)
		pos_a_l := new_label(p)
		emit_jcc(p, .NS, pos_a_l)
		mov_r32_imm32(e, .R11, 1)
		emit_int128_negate_slot(p, t1)
		bind_label(p, pos_a_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(t2) + 8)
		test_r64_r64(e, .RAX, .RAX)
		pos_b_l := new_label(p)
		emit_jcc(p, .NS, pos_b_l)
		add_r64_imm32(e, .R11, 2)
		emit_int128_negate_slot(p, t2)
		bind_label(p, pos_b_l)
	}
	// Divisor == 0 follows -integer-division-by-zero: ud2 under the default
	// trap, or the mode's defined quotient/remainder. The magnitudes are
	// already in t1/t2 and R11 holds the operand signs.
	div_zero_l := new_label(p)
	div_ok_l := new_label(p)
	div_done_l := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(t2))
	mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
	or_r64_r64(e, .RAX, .RCX)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, div_zero_l)
	emit_jmp(p, div_ok_l)
	bind_label(p, div_zero_l)
	switch checked.int_div_zero_mode {
	case .Trap:
		ud2(e)
	case .Zero, .Self, .AllBits:
		if op == .Quo {
			switch checked.int_div_zero_mode {
			case .Zero: // q_off is already zero
			case .Self:
				mov_r64_m64(e, .RAX, .RBP, -i32(t1))
				mov_m64_r64(e, .RBP, -i32(q_off), .RAX)
				mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
				mov_m64_r64(e, .RBP, -i32(q_off) + 8, .RAX)
			case .AllBits:
				mov_r64_imm64(e, .RAX, ~u64(0))
				mov_m64_r64(e, .RBP, -i32(q_off), .RAX)
				mov_m64_r64(e, .RBP, -i32(q_off) + 8, .RAX)
			case .Trap:
				unreachable()
			}
		} else {
			switch checked.int_div_zero_mode {
			case .Self: // r_off is already zero
			case .Zero, .AllBits:
				mov_r64_m64(e, .RAX, .RBP, -i32(t1))
				mov_m64_r64(e, .RBP, -i32(r_off), .RAX)
				mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
				mov_m64_r64(e, .RBP, -i32(r_off) + 8, .RAX)
			case .Trap:
				unreachable()
			}
		}
		if signed128 && !(checked.int_div_zero_mode == .AllBits && op == .Quo) {
			// The divisor is zero, so only the dividend's sign applies. The
			// all-bits quotient is the edge value itself, like the reference.
			sign_done := new_label(p)
			mov_r64_r64(e, .RAX, .R11)
			and_r64_imm32(e, .RAX, 1)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, sign_done)
			emit_int128_negate_slot(p, q_off if op == .Quo else r_off)
			bind_label(p, sign_done)
		}
		emit_jmp(p, div_done_l)
	}
	bind_label(p, div_ok_l)
	mov_r32_imm32(e, .R10, 128)
	loop_l := new_label(p)
	bind_label(p, loop_l)
	mov_r64_m64(e, .R8, .RBP, -i32(t1) + 8)
	shr_r64_imm8(e, .R8, 63)
	mov_r64_m64(e, .RAX, .RBP, -i32(r_off))
	mov_r64_m64(e, .RCX, .RBP, -i32(r_off) + 8)
	add_r64_r64(e, .RAX, .RAX)
	adc_r64_r64(e, .RCX, .RCX)
	or_r64_r64(e, .RAX, .R8)
	mov_m64_r64(e, .RBP, -i32(r_off), .RAX)
	mov_m64_r64(e, .RBP, -i32(r_off) + 8, .RCX)
	mov_r64_m64(e, .RAX, .RBP, -i32(t1))
	add_r64_r64(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(t1), .RAX)
	mov_r64_m64(e, .RCX, .RBP, -i32(t1) + 8)
	adc_r64_r64(e, .RCX, .RCX)
	mov_m64_r64(e, .RBP, -i32(t1) + 8, .RCX)
	less_l := new_label(p)
	ge_l := new_label(p)
	done_sub_l := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(r_off) + 8)
	mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .B, less_l)
	emit_jcc(p, .A, ge_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(r_off))
	mov_r64_m64(e, .RCX, .RBP, -i32(t2))
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .B, less_l)
	bind_label(p, ge_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(r_off))
	mov_r64_m64(e, .RCX, .RBP, -i32(t2))
	sub_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .RBP, -i32(r_off), .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(r_off) + 8)
	mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
	sbb_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .RBP, -i32(r_off) + 8, .RAX)
	mov_r32_imm32(e, .R9, 1)
	emit_jmp(p, done_sub_l)
	bind_label(p, less_l)
	xor_r32_r32(e, .R9, .R9)
	bind_label(p, done_sub_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(q_off))
	add_r64_r64(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(q_off), .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(q_off) + 8)
	adc_r64_r64(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(q_off) + 8, .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(q_off))
	or_r64_r64(e, .RAX, .R9)
	mov_m64_r64(e, .RBP, -i32(q_off), .RAX)
	sub_r64_imm32(e, .R10, 1)
	emit_jcc(p, .NE, loop_l)
	if signed128 {
		// Quotient is negative iff exactly one operand was negative.
		q_sign_done := new_label(p)
		mov_r64_r64(e, .RAX, .R11)
		shr_r64_imm8(e, .RAX, 1)
		xor_r64_r64(e, .RAX, .R11)
		and_r64_imm32(e, .RAX, 1)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, q_sign_done)
		emit_int128_negate_slot(p, q_off)
		bind_label(p, q_sign_done)
		// Remainder has the sign of the dividend.
		r_sign_done := new_label(p)
		mov_r64_r64(e, .RAX, .R11)
		and_r64_imm32(e, .RAX, 1)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, r_sign_done)
		emit_int128_negate_slot(p, r_off)
		bind_label(p, r_sign_done)
		if op == .Mod {
			mod_done_l := new_label(p)
			mod_add_l := new_label(p)
			mov_r64_r64(e, .RAX, .R11)
			shr_r64_imm8(e, .RAX, 1)
			xor_r64_r64(e, .RAX, .R11)
			and_r64_imm32(e, .RAX, 1)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, mod_done_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(r_off))
			mov_r64_m64(e, .RCX, .RBP, -i32(r_off) + 8)
			or_r64_r64(e, .RAX, .RCX)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, mod_done_l)
			mov_r64_r64(e, .RAX, .R11)
			and_r64_imm32(e, .RAX, 2)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, mod_add_l)
			// divisor was negative: remainder += original divisor = remainder - abs(divisor)
			mov_r64_m64(e, .RAX, .RBP, -i32(r_off))
			mov_r64_m64(e, .RCX, .RBP, -i32(t2))
			sub_r64_r64(e, .RAX, .RCX)
			mov_m64_r64(e, .RBP, -i32(r_off), .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(r_off) + 8)
			mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
			sbb_r64_r64(e, .RAX, .RCX)
			mov_m64_r64(e, .RBP, -i32(r_off) + 8, .RAX)
			emit_jmp(p, mod_done_l)
			bind_label(p, mod_add_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(r_off))
			mov_r64_m64(e, .RCX, .RBP, -i32(t2))
			add_r64_r64(e, .RAX, .RCX)
			mov_m64_r64(e, .RBP, -i32(r_off), .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(r_off) + 8)
			mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
			adc_r64_r64(e, .RAX, .RCX)
			mov_m64_r64(e, .RBP, -i32(r_off) + 8, .RAX)
			bind_label(p, mod_done_l)
		}
	}
	bind_label(p, div_done_l)
	if op == .Quo {
		mov_r64_m64(e, .RAX, .RBP, -i32(q_off))
		mov_r64_m64(e, .RDX, .RBP, -i32(q_off) + 8)
	} else {
		mov_r64_m64(e, .RAX, .RBP, -i32(r_off))
		mov_r64_m64(e, .RDX, .RBP, -i32(r_off) + 8)
	}
}

@(private)
emit_int128_compound_op :: proc(p: ^Proc_Builder, op: checked.Assign_Op, signed128: bool, old_off, rhs_off: int) {
	e := &p.m.e
	t1 := alloc_temp(p, 16)
	t2 := alloc_temp(p, 16)
	mov_r64_m64(e, .R8, .RBP, -i32(old_off))
	mov_m64_r64(e, .RBP, -i32(t1), .R8)
	mov_r64_m64(e, .R8, .RBP, -i32(old_off) + 8)
	mov_m64_r64(e, .RBP, -i32(t1) + 8, .R8)
	mov_r64_m64(e, .R8, .RBP, -i32(rhs_off))
	mov_m64_r64(e, .RBP, -i32(t2), .R8)
	mov_r64_m64(e, .R8, .RBP, -i32(rhs_off) + 8)
	mov_m64_r64(e, .RBP, -i32(t2) + 8, .R8)
	switch op {
	case .Add:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		add_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		adc_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .RDX, .RAX)
		mov_r64_r64(e, .RAX, .R8)
	case .Sub:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		sub_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		sbb_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .RDX, .RAX)
		mov_r64_r64(e, .RAX, .R8)
	case .Mul:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		mul_r64(e, .RCX)
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_r64(e, .R9, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		imul_r64_r64(e, .RAX, .RCX)
		add_r64_r64(e, .R9, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		imul_r64_r64(e, .RAX, .RCX)
		add_r64_r64(e, .R9, .RAX)
		mov_r64_r64(e, .RAX, .R8)
		mov_r64_r64(e, .RDX, .R9)
	case .And, .Or, .Xor, .AndNot:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		if op == .AndNot { not_r64(e, .RCX) }
		if op == .AndNot || op == .And { and_r64_r64(e, .RAX, .RCX) }
		else if op == .Or { or_r64_r64(e, .RAX, .RCX) }
		else { xor_r64_r64(e, .RAX, .RCX) }
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		if op == .AndNot { not_r64(e, .RCX) }
		if op == .AndNot || op == .And { and_r64_r64(e, .RAX, .RCX) }
		else if op == .Or { or_r64_r64(e, .RAX, .RCX) }
		else { xor_r64_r64(e, .RAX, .RCX) }
		mov_r64_r64(e, .RDX, .RAX)
		mov_r64_r64(e, .RAX, .R8)
	case .Quo, .Rem, .Mod:
		bop := checked.Binary_Op.Quo
		if op == .Rem { bop = .Rem }
		else if op == .Mod { bop = .Mod }
		emit_int128_divmod_slots(p, bop, signed128, t1, t2)
	case .Shl, .Shr:
		count_high_l := new_label(p)
		count_ready_l := new_label(p)
		mov_r64_m64(e, .RAX, .RBP, -i32(t2) + 8)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, count_high_l)
		mov_r32_imm32(e, .RAX, 128)
		emit_jmp(p, count_ready_l)
		bind_label(p, count_high_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(t2))
		bind_label(p, count_ready_l)
		emit_int128_dynamic_shift_slots(p, op == .Shl, op == .Shr && signed128, t1)
	case .Set, .LAnd, .LOr:
		unreachable()
	case:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RDX, .RBP, -i32(t1) + 8)
	}
}


@(private)
emit_bitset_wide_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	size := types.size_of(&p.m.program.types, expr.left.type)
	t1 := alloc_temp(p, size)
	t2 := alloc_temp(p, size)
	emit_expr(p, expr.left)
	emit_store_value_at_rbp(p, expr.left.type, -i32(t1))
	emit_expr(p, expr.right)
	emit_store_value_at_rbp(p, expr.right.type, -i32(t2))
	if expr.binary_op == .Eq || expr.binary_op == .Ne {
		xor_r32_r32(e, .RAX, .RAX)
		for off := 0; off < size; off += 8 {
			chunk_wb := size - off
			if chunk_wb > 8 { chunk_wb = 8 }
			emit_load_mem_chunk(e, .RCX, .RBP, -i32(t1) + i32(off), chunk_wb)
			emit_load_mem_chunk(e, .RDX, .RBP, -i32(t2) + i32(off), chunk_wb)
			xor_r64_r64(e, .RCX, .RDX)
			or_r64_r64(e, .RAX, .RCX)
		}
		test_r64_r64(e, .RAX, .RAX)
		emit_bool_from_flags(e, .E if expr.binary_op == .Eq else .NE)
		return
	}
	if expr.binary_op == .Lt || expr.binary_op == .Le || expr.binary_op == .Gt || expr.binary_op == .Ge {
		// Subset/superset over the whole value (see the 128-bit path).
		strict := expr.binary_op == .Lt || expr.binary_op == .Gt
		subset := expr.binary_op == .Lt || expr.binary_op == .Le
		false_l := new_label(p)
		done_l := new_label(p)
		if strict {
			xor_r32_r32(e, .RAX, .RAX)
			for off := 0; off < size; off += 8 {
				chunk_wb := size - off
				if chunk_wb > 8 { chunk_wb = 8 }
				emit_load_mem_chunk(e, .RCX, .RBP, -i32(t1) + i32(off), chunk_wb)
				emit_load_mem_chunk(e, .RDX, .RBP, -i32(t2) + i32(off), chunk_wb)
				xor_r64_r64(e, .RCX, .RDX)
				or_r64_r64(e, .RAX, .RCX)
			}
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, false_l)
		}
		for off := 0; off < size; off += 8 {
			chunk_wb := size - off
			if chunk_wb > 8 { chunk_wb = 8 }
			emit_load_mem_chunk(e, .RAX, .RBP, -i32(t1) + i32(off), chunk_wb)
			emit_load_mem_chunk(e, .RCX, .RBP, -i32(t2) + i32(off), chunk_wb)
			if subset {
				not_r64(e, .RCX)
				and_r64_r64(e, .RAX, .RCX)
			} else {
				not_r64(e, .RAX)
				and_r64_r64(e, .RCX, .RAX)
				mov_r64_r64(e, .RAX, .RCX)
			}
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .NE, false_l)
		}
		mov_r32_imm32(e, .RAX, 1)
		emit_jmp(p, done_l)
		bind_label(p, false_l)
		xor_r32_r32(e, .RAX, .RAX)
		bind_label(p, done_l)
		return
	}
	res := alloc_temp(p, size)
	for off := 0; off < size; off += 8 {
		chunk_wb := size - off
		if chunk_wb > 8 { chunk_wb = 8 }
		emit_load_mem_chunk(e, .RAX, .RBP, -i32(t1) + i32(off), chunk_wb)
		emit_load_mem_chunk(e, .RCX, .RBP, -i32(t2) + i32(off), chunk_wb)
		#partial switch expr.binary_op {
		case .Add, .Or:
			or_r64_r64(e, .RAX, .RCX)
		case .And:
			and_r64_r64(e, .RAX, .RCX)
		case .Xor:
			xor_r64_r64(e, .RAX, .RCX)
		case .Sub, .AndNot:
			not_r64(e, .RCX)
			and_r64_r64(e, .RAX, .RCX)
		case:
		}
		emit_store_mem_chunk(e, .RAX, .RBP, -i32(res) + i32(off), chunk_wb)
	}
	lea_r64_m64(e, .RAX, .RBP, -i32(res))
}

emit_bitset128_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	t1 := alloc_temp(p, 16)
	t2 := alloc_temp(p, 16)
	// The operands may be 9..15-byte sets: zero both slots first so the
	// bytes past a short operand read as zero in eq and subset tests.
	xor_r32_r32(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(t1), .RAX)
	mov_m64_r64(e, .RBP, -i32(t1) + 8, .RAX)
	mov_m64_r64(e, .RBP, -i32(t2), .RAX)
	mov_m64_r64(e, .RBP, -i32(t2) + 8, .RAX)
	emit_expr(p, expr.left)
	emit_store_value_at_rbp(p, expr.left.type, -i32(t1))
	emit_expr(p, expr.right)
	emit_store_value_at_rbp(p, expr.right.type, -i32(t2))
	if expr.binary_op == .Eq || expr.binary_op == .Ne {
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		xor_r64_r64(e, .RAX, .RCX)
		mov_r64_m64(e, .RDX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .R8, .RBP, -i32(t2) + 8)
		xor_r64_r64(e, .RDX, .R8)
		or_r64_r64(e, .RAX, .RDX)
		test_r64_r64(e, .RAX, .RAX)
		emit_bool_from_flags(e, .E if expr.binary_op == .Eq else .NE)
		return
	}
	if expr.binary_op == .Lt || expr.binary_op == .Le || expr.binary_op == .Gt || expr.binary_op == .Ge {
		// Bit set ordering is subset/superset over the whole value, not a
		// numeric compare of the limbs: `<=` is (lhs &~ rhs) == {}, `>=` is
		// (rhs &~ lhs) == {}, and the strict forms additionally require
		// lhs != rhs. The scalar path below only ever sees the low word, so a
		// 128-bit set must be handled here where both limbs are in slots.
		strict := expr.binary_op == .Lt || expr.binary_op == .Gt
		subset := expr.binary_op == .Lt || expr.binary_op == .Le
		false_l := new_label(p)
		done_l := new_label(p)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RDX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		mov_r64_m64(e, .R8, .RBP, -i32(t2) + 8)
		if strict {
			// Inequality is checked first: the subset/superset computation
			// below overwrites RCX and R8.
			mov_r64_r64(e, .R9, .RAX)
			xor_r64_r64(e, .R9, .RCX)
			mov_r64_r64(e, .R10, .RDX)
			xor_r64_r64(e, .R10, .R8)
			or_r64_r64(e, .R9, .R10)
			test_r64_r64(e, .R9, .R9)
			emit_jcc(p, .E, false_l)
		}
		if subset {
			not_r64(e, .RCX)
			not_r64(e, .R8)
			and_r64_r64(e, .RAX, .RCX)
			and_r64_r64(e, .RDX, .R8)
		} else {
			not_r64(e, .RAX)
			not_r64(e, .RDX)
			and_r64_r64(e, .RCX, .RAX)
			and_r64_r64(e, .R8, .RDX)
			mov_r64_r64(e, .RAX, .RCX)
			mov_r64_r64(e, .RDX, .R8)
		}
		or_r64_r64(e, .RAX, .RDX)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .NE, false_l)
		mov_r32_imm32(e, .RAX, 1)
		emit_jmp(p, done_l)
		bind_label(p, false_l)
		xor_r32_r32(e, .RAX, .RAX)
		bind_label(p, done_l)
		return
	}
	for half in 0 ..< 2 {
		off := i32(half * 8)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + off)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + off)
		#partial switch expr.binary_op {
		case .Add, .Or:
			or_r64_r64(e, .RAX, .RCX)
		case .And:
			and_r64_r64(e, .RAX, .RCX)
		case .Xor:
			xor_r64_r64(e, .RAX, .RCX)
		case .Sub, .AndNot:
			not_r64(e, .RCX)
			and_r64_r64(e, .RAX, .RCX)
		case:
		}
		if half == 0 {
			mov_r64_r64(e, .R8, .RAX)
		} else {
			mov_r64_r64(e, .RDX, .RAX)
			mov_r64_r64(e, .RAX, .R8)
		}
	}
	// The limbs above were computed on the memory-image words staged in
	// the temps; swap the result pair back to host order for BE sets.
	emit_bitset_endian_swap(p, expr.type)
	emit_mask_bits(p, expr.type)
}

// imm32_exact reports whether v is exactly representable as the sign-extended
// 32-bit immediate of an ALU instruction, returning its encoding.
@(private)
imm32_exact :: proc(v: u64) -> (imm: u32, ok: bool) {
	if v <= 0x7FFF_FFFF {
		return u32(v), true
	}
	if v >= 0xFFFF_FFFF_8000_0000 {
		return u32(v), true
	}
	return 0, false
}

// emit_binary_const_right emits an integer binary expression whose right
// operand is an int literal using immediate instruction forms, avoiding the
// generic push/evaluate/pop sequence. Returns false when the shape is not
// handled and the generic path should run.
@(private)
emit_binary_const_right :: proc(p: ^Proc_Builder, expr: ^checked.Expr, left_kind: types.Kind, want_flags: bool) -> bool {
	e := &p.m.e
	if expr.right.int_hi != 0 {
		return false
	}
	is_ptr := left_kind == .Pointer || left_kind == .Multi_Pointer || left_kind == .Rawptr
	if !is_ptr && (!is_int_scalar_kind(left_kind) || left_kind == .F16 || left_kind == .Bool) {
		return false
	}
	v := expr.right.int_value
	op := expr.binary_op
	signed := is_signed_int_kind(left_kind)

	#partial switch op {
	case .Shl, .Shr:
		// Counts >= 64 keep the generic path so the constant and dynamic
		// forms have identical semantics.
		if v >= 64 {
			return false
		}
		emit_expr(p, expr.left)
		if op == .Shl {
			if left_kind == .U32 {
				if v >= 32 {
					// Every bit is shifted out of a 32-bit value.
					xor_r32_r32(e, .RAX, .RAX)
				} else {
					// The 32-bit shift truncates and zero-extends: the
					// canonical u32 form, no mov eax,eax needed.
					shl_r32_imm8(e, .RAX, u8(v))
				}
			} else {
				shl_r64_imm8(e, .RAX, u8(v))
				emit_normalize_rax(e, left_kind)
			}
		} else if signed {
			// Arithmetic and logical right shifts preserve the canonical
			// representation (sign bits stay sign bits, zeros stay zeros).
			sar_r64_imm8(e, .RAX, u8(v))
		} else {
			shr_r64_imm8(e, .RAX, u8(v))
		}
		return true
	case .Add, .Sub, .And, .Or, .Xor, .Mul, .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
	case:
		return false
	}

	imm, fits := imm32_exact(v)
	if !fits {
		return false
	}
	if op == .Sub && is_ptr {
		return false
	}
	if (op == .And || op == .Or || op == .Xor || op == .Mul) && is_ptr {
		return false
	}
	// A whole-slot local (an 8-byte scalar) compares in place: the memory
	// operand is the same 64-bit word the register load would read, so the
	// load itself is elided. The immediate sign-extends, which matches a
	// signed kind's canonical value; for unsigned kinds it only matches a
	// non-negative immediate. Narrower kinds keep a partial slot (only a
	// byte/half/word is stored), so a qword compare would see stale upper
	// bytes. A big-endian local keeps the byte-swapped image in memory, so
	// it must be loaded (and swapped) instead.
	if op == .Eq || op == .Ne || op == .Lt || op == .Le || op == .Gt || op == .Ge {
		if int_scalar_size(left_kind) == 8 && (signed || (i64(v) >= 0 && v <= 0x7fff_ffff)) && effective_endian(&p.m.program.types, expr.left.type) != 2 {
			if disp, ok := simple_frame_local(p, expr.left); ok {
				cmp_m64_imm32(e, .RBP, disp, imm)
				cond_m: Condition
				#partial switch op {
				case .Eq: cond_m = .E
				case .Ne: cond_m = .NE
				case .Lt: cond_m = signed ? .L : .B
				case .Le: cond_m = signed ? .LE : .BE
				case .Gt: cond_m = signed ? .G : .A
				case .Ge: cond_m = signed ? .GE : .AE
				}
				if want_flags {
					p.pending_cc = cond_m
					p.pending_cc_valid = true
				} else {
					emit_bool_from_flags(e, cond_m)
				}
				return true
			}
		}
	}
	emit_expr(p, expr.left)
	#partial switch op {
	case .Add:
		add_r64_imm32(e, .RAX, imm)
	case .Sub:
		sub_r64_imm32(e, .RAX, imm)
	case .And:
		and_r64_imm32(e, .RAX, imm)
		// The result is at most `imm`: it is already canonical when the mask
		// cannot reach the sign bit of the kind (for signed kinds) or its
		// width bound (unsigned).
		if mask_keeps_canonical(left_kind, u64(imm)) {
			return true
		}
	case .Or:
		or_r64_imm32(e, .RAX, imm)
	case .Xor:
		xor_r64_imm32(e, .RAX, imm)
	case .Mul:
		imul_r64_r64_imm32(e, .RAX, .RAX, imm)
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
		cmp_r64_imm32(e, .RAX, imm)
		cond: Condition
		#partial switch op {
		case .Eq: cond = .E
		case .Ne: cond = .NE
		case .Lt: cond = signed ? .L : .B
		case .Le: cond = signed ? .LE : .BE
		case .Gt: cond = signed ? .G : .A
		case .Ge: cond = signed ? .GE : .AE
		}
		if want_flags {
			p.pending_cc = cond
			p.pending_cc_valid = true
		} else {
			emit_bool_from_flags(e, cond)
		}
		return true
	}
	emit_normalize_rax(e, left_kind)
	return true
}

@(private)
emit_bitset_compare :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	// Bit set ordering is subset/superset, not numeric compare: `<=` is
	// (lhs &~ rhs) == {}, `>=` is (rhs &~ lhs) == {}, and the strict forms
	// additionally require lhs != rhs. Inputs are in RAX (lhs) and RCX (rhs).
	e := &p.m.e
	op := expr.binary_op
	strict := op == .Lt || op == .Gt
	subset := op == .Lt || op == .Le
	false_l := new_label(p)
	done_l := new_label(p)
	// The strict inequality is checked first: the subset/superset computation
	// below overwrites RCX.
	if strict {
		mov_r64_r64(e, .RDX, .RAX)
		xor_r64_r64(e, .RDX, .RCX)
		test_r64_r64(e, .RDX, .RDX)
		emit_jcc(p, .E, false_l)
	}
	if subset {
		not_r64(e, .RCX)
		and_r64_r64(e, .RAX, .RCX)
	} else {
		not_r64(e, .RAX)
		and_r64_r64(e, .RAX, .RCX)
	}
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .NE, false_l)
	mov_r32_imm32(e, .RAX, 1)
	emit_jmp(p, done_l)
	bind_label(p, false_l)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(p, done_l)
}

// emit_pair_operand evaluates `expr` as a 128-bit operand and stores it in the
// 16-byte slot at -slot(%rbp): a pair-class value is stored as is, a one-word
// integer is widened to 64 bits (sign or zero) and its high word filled. The
// frontend can leave a one-word operand in a 128-bit binary (e.g. a map
// compound assignment whose hand-built binary was not fully coerced), and the
// literal/load then only defines RAX - the high word must not be the stale RDX.
@(private)
emit_pair_operand :: proc(p: ^Proc_Builder, expr: ^checked.Expr, slot: int) {
	e := &p.m.e
	tt := &p.m.program.types
	emit_expr(p, expr)
	mov_m64_r64(e, .RBP, -i32(slot), .RAX)
	if types.is_integer(tt, expr.type) && types.size_of(tt, expr.type) <= 8 {
		if types.is_signed_integer(tt, expr.type) {
			mov_r64_r64(e, .RDX, .RAX)
			sar_r64_imm8(e, .RDX, 63)
		} else {
			xor_r32_r32(e, .RDX, .RDX)
		}
	}
	mov_m64_r64(e, .RBP, -i32(slot) + 8, .RDX)
}

@(private)
emit_int128_binary :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt128 := &p.m.program.types
	signed128 := types.is_signed_integer(tt128, expr.type) || types.is_signed_integer(tt128, expr.left.type)
	if expr.binary_op != .Shl && expr.binary_op != .Shr {
		signed128 = signed128 || types.is_signed_integer(tt128, expr.right.type)
	}
	t1 := alloc_temp(p, 16)
	t2 := alloc_temp(p, 16)
	emit_pair_operand(p, expr.left, t1)
	if (expr.binary_op == .Shr || expr.binary_op == .Shl) && expr.right.kind == .Int_Literal {
		cnt := int(expr.right.int_value)
		if expr.right.int_hi != 0 {
			cnt = 128
		}
		if cnt == 0 {
			return
		}
		if cnt >= 128 {
			if expr.binary_op == .Shr && signed128 {
				mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
				sar_r64_imm8(e, .RAX, 63)
				mov_r64_r64(e, .RDX, .RAX)
			} else {
				xor_r32_r32(e, .RAX, .RAX)
				xor_r32_r32(e, .RDX, .RDX)
			}
			return
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RDX, .RBP, -i32(t1) + 8)
		if expr.binary_op == .Shr {
			if cnt >= 64 {
				mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
				if cnt == 64 {
					if signed128 {
						mov_r64_r64(e, .RDX, .RAX)
						sar_r64_imm8(e, .RDX, 63)
					} else {
						xor_r32_r32(e, .RDX, .RDX)
					}
				} else {
					mov_r64_r64(e, .RDX, .RAX)
					if signed128 {
						sar_r64_imm8(e, .RDX, 63)
						sar_r64_imm8(e, .RAX, u8(cnt - 64))
					} else {
						xor_r32_r32(e, .RDX, .RDX)
						shr_r64_imm8(e, .RAX, u8(cnt - 64))
					}
				}
				return
			}
			mov_r64_r64(e, .R8, .RDX)
			if signed128 {
				sar_r64_imm8(e, .RDX, u8(cnt))
			} else {
				shr_r64_imm8(e, .RDX, u8(cnt))
			}
			mov_r64_r64(e, .R9, .R8)
			shl_r64_imm8(e, .R9, u8(64 - cnt))
			shr_r64_imm8(e, .RAX, u8(cnt))
			or_r64_r64(e, .RAX, .R9)
			return
		} else {
			if cnt >= 64 {
				if cnt > 64 {
					shl_r64_imm8(e, .RAX, u8(cnt - 64))
				}
				mov_r64_r64(e, .RDX, .RAX)
				xor_r32_r32(e, .RAX, .RAX)
				return
			}
			mov_r64_r64(e, .R9, .RAX)
			shr_r64_imm8(e, .R9, u8(64 - cnt))
			shl_r64_imm8(e, .RDX, u8(cnt))
			or_r64_r64(e, .RDX, .R9)
			shl_r64_imm8(e, .RAX, u8(cnt))
			return
		}
	}
	if expr.binary_op == .Shl || expr.binary_op == .Shr {
		emit_expr(p, expr.right)
		// A 2-word count saturates when its high word is nonzero, exactly
		// like the compound-assignment path (emit_int128_compound_op) and
		// the literal path above: the count is one unsigned 128-bit number.
		if types.size_of(tt128, expr.right.type) == 16 {
			count_high_zero_l := new_label(p)
			test_r64_r64(e, .RDX, .RDX)
			emit_jcc(p, .E, count_high_zero_l)
			mov_r32_imm32(e, .RAX, 128)
			emit_jmp(p, count_high_zero_l)
			bind_label(p, count_high_zero_l)
		}
		signed_right := expr.binary_op == .Shr && signed128
		emit_int128_dynamic_shift_slots(p, expr.binary_op == .Shl, signed_right, t1)
		return
	}
	emit_pair_operand(p, expr.right, t2)
	#partial switch expr.binary_op {
	case .Eq, .Ne:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		xor_r64_r64(e, .RAX, .RCX)
		mov_r64_m64(e, .RDX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		xor_r64_r64(e, .RDX, .RCX)
		or_r64_r64(e, .RAX, .RDX)
		test_r64_r64(e, .RAX, .RAX)
		emit_bool_from_flags(e, .E if expr.binary_op == .Eq else .NE)
	case .Lt, .Le, .Gt, .Ge:
		{
			hi_less := Condition.B if !signed128 else Condition.L
			hi_greater := Condition.A if !signed128 else Condition.G
			// When the high words are equal, the low word decides and must be
			// compared unsigned even for signed 128-bit operands.
			lo_cond := Condition.B
			#partial switch expr.binary_op {
			case .Lt: lo_cond = .B
			case .Le: lo_cond = .BE
			case .Gt: lo_cond = .A
			case .Ge: lo_cond = .AE
			}
			true_l := new_label(p)
			false_l := new_label(p)
			done_l := new_label(p)
			hi_true := hi_less
			hi_false := hi_greater
			if expr.binary_op == .Gt || expr.binary_op == .Ge {
				hi_true = hi_greater
				hi_false = hi_less
			}
			mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
			mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
			cmp_r64_r64(e, .RAX, .RCX)
			emit_jcc(p, hi_true, true_l)
			emit_jcc(p, hi_false, false_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(t1))
			mov_r64_m64(e, .RCX, .RBP, -i32(t2))
			cmp_r64_r64(e, .RAX, .RCX)
			emit_bool_from_flags(e, lo_cond)
			emit_jmp(p, done_l)
			bind_label(p, true_l)
			mov_r32_imm32(e, .RAX, 1)
			emit_jmp(p, done_l)
			bind_label(p, false_l)
			xor_r32_r32(e, .RAX, .RAX)
			bind_label(p, done_l)
		}
	case .Add:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		add_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		adc_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .RDX, .RAX)
		mov_r64_r64(e, .RAX, .R8)
	case .Sub:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		sub_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		sbb_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .RDX, .RAX)
		mov_r64_r64(e, .RAX, .R8)
	case .Mul:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		mul_r64(e, .RCX)
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_r64(e, .R9, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		imul_r64_r64(e, .RAX, .RCX)
		add_r64_r64(e, .R9, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		imul_r64_r64(e, .RAX, .RCX)
		add_r64_r64(e, .R9, .RAX)
		mov_r64_r64(e, .RAX, .R8)
		mov_r64_r64(e, .RDX, .R9)
	case .And, .Or, .Xor, .AndNot:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		if expr.binary_op == .AndNot { not_r64(e, .RCX) }
		if expr.binary_op == .AndNot || expr.binary_op == .And { and_r64_r64(e, .RAX, .RCX) }
		else if expr.binary_op == .Or { or_r64_r64(e, .RAX, .RCX) }
		else { xor_r64_r64(e, .RAX, .RCX) }
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		if expr.binary_op == .AndNot { not_r64(e, .RCX) }
		if expr.binary_op == .AndNot || expr.binary_op == .And { and_r64_r64(e, .RAX, .RCX) }
		else if expr.binary_op == .Or { or_r64_r64(e, .RAX, .RCX) }
		else { xor_r64_r64(e, .RAX, .RCX) }
		mov_r64_r64(e, .RDX, .RAX)
		mov_r64_r64(e, .RAX, .R8)
	case .Quo, .Rem, .Mod:
		emit_int128_divmod_slots(p, expr.binary_op, signed128, t1, t2)
	case:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		xor_r32_r32(e, .RDX, .RDX)
	}
}

// ---------------------------------------------------------------------------
// Wide integer helpers for the fixed-point intrinsics.
//
// fixed_point_mul/div are defined at twice the operand width, so a 128-bit
// operand needs a 256-bit intermediate. Values are kept in stack slots as
// little-endian arrays of 64-bit limbs; RAX:RDX remains the normal expression
// result convention at the boundaries.
// ---------------------------------------------------------------------------

@(private)
wide_is_signed :: proc(kind: types.Kind) -> bool {
	return kind == .Int || kind == .I8 || kind == .I16 || kind == .I32 || kind == .I64 || kind == .I128
}

// Store the value currently in RAX:RDX into a 4-limb slot, sign- or
// zero-extending it to 256 bits.
@(private)
emit_wide_store_extended :: proc(p: ^Proc_Builder, slot: int, kind: types.Kind) {
	e := &p.m.e
	signed := wide_is_signed(kind)
	emit_normalize_rax(e, kind)
	if kind != .I128 && kind != .U128 {
		if signed {
			mov_r64_r64(e, .RDX, .RAX)
			sar_r64_imm8(e, .RDX, 63)
		} else {
			xor_r32_r32(e, .RDX, .RDX)
		}
	}
	mov_m64_r64(e, .RBP, -i32(slot), .RAX)
	mov_m64_r64(e, .RBP, -i32(slot) + 8, .RDX)
	if signed {
		mov_r64_r64(e, .RAX, .RDX)
		sar_r64_imm8(e, .RAX, 63)
	} else {
		xor_r32_r32(e, .RAX, .RAX)
	}
	mov_m64_r64(e, .RBP, -i32(slot) + 16, .RAX)
	mov_m64_r64(e, .RBP, -i32(slot) + 24, .RAX)
}

@(private)
emit_wide_copy :: proc(p: ^Proc_Builder, dst, src: int, nlimbs: int) {
	e := &p.m.e
	for k in 0 ..< nlimbs {
		mov_r64_m64(e, .RAX, .RBP, -i32(src) + i32(8*k))
		mov_m64_r64(e, .RBP, -i32(dst) + i32(8*k), .RAX)
	}
}

@(private)
emit_wide_zero :: proc(p: ^Proc_Builder, slot: int, nlimbs: int) {
	e := &p.m.e
	xor_r32_r32(e, .RAX, .RAX)
	for k in 0 ..< nlimbs {
		mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .RAX)
	}
}

@(private)
emit_wide_store_const :: proc(p: ^Proc_Builder, slot: int, limbs: [4]u64) {
	e := &p.m.e
	for k in 0 ..< 4 {
		mov_r64_imm64(e, .RAX, limbs[k])
		mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .RAX)
	}
}

// out[0..3] = a[0..1] * b[0..1] (the exact 256-bit product of 128-bit values).
@(private)
emit_wide_mul_128 :: proc(p: ^Proc_Builder, a, b, out: int, signed: bool) {
	e := &p.m.e
	xor_r32_r32(e, .R9, .R9)
	// i = 0
	mov_r64_m64(e, .RAX, .RBP, -i32(a))
	mov_r64_m64(e, .RCX, .RBP, -i32(b))
	mul_r64(e, .RCX)
	mov_m64_r64(e, .RBP, -i32(out), .RAX)
	mov_r64_r64(e, .R8, .RDX)
	// i = 0, j = 1
	mov_r64_m64(e, .RAX, .RBP, -i32(a))
	mov_r64_m64(e, .RCX, .RBP, -i32(b) + 8)
	mul_r64(e, .RCX)
	add_r64_r64(e, .RAX, .R8)
	adc_r64_r64(e, .RDX, .R9)
	mov_m64_r64(e, .RBP, -i32(out) + 8, .RAX)
	mov_r64_r64(e, .R8, .RDX)
	mov_m64_r64(e, .RBP, -i32(out) + 16, .R8)
	// i = 1, j = 0 (the carry chain restarts for each row)
	mov_r64_m64(e, .RAX, .RBP, -i32(a) + 8)
	mov_r64_m64(e, .RCX, .RBP, -i32(b))
	mul_r64(e, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(out) + 8)
	add_r64_r64(e, .RAX, .RCX)
	adc_r64_r64(e, .RDX, .R9)
	mov_m64_r64(e, .RBP, -i32(out) + 8, .RAX)
	mov_r64_r64(e, .R8, .RDX)
	// i = 1, j = 1
	mov_r64_m64(e, .RAX, .RBP, -i32(a) + 8)
	mov_r64_m64(e, .RCX, .RBP, -i32(b) + 8)
	mul_r64(e, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(out) + 16)
	add_r64_r64(e, .RAX, .RCX)
	adc_r64_r64(e, .RDX, .R9)
	add_r64_r64(e, .RAX, .R8)
	adc_r64_r64(e, .RDX, .R9)
	mov_m64_r64(e, .RBP, -i32(out) + 16, .RAX)
	mov_m64_r64(e, .RBP, -i32(out) + 24, .RDX)
	// The operands above are 128-bit patterns, but the intrinsic operates on
	// their signed 256-bit two's-complement extensions: a negative operand A
	// is really A - 2^128, so the high half of the product loses B.
	if signed {
		emit_wide_mul_sign_fix(p, a, b, out)
		emit_wide_mul_sign_fix(p, b, a, out)
	}
}

@(private)
emit_wide_mul_sign_fix :: proc(p: ^Proc_Builder, operand, other, out: int) {
	e := &p.m.e
	mov_r64_m64(e, .RAX, .RBP, -i32(operand) + 8)
	skip_l := new_label(p)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .NS, skip_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(out) + 16)
	mov_r64_m64(e, .RCX, .RBP, -i32(other))
	sub_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .RBP, -i32(out) + 16, .RAX)
	mov_r64_m64(e, .RAX, .RBP, -i32(out) + 24)
	mov_r64_m64(e, .RCX, .RBP, -i32(other) + 8)
	sbb_r64_r64(e, .RAX, .RCX)
	mov_m64_r64(e, .RBP, -i32(out) + 24, .RAX)
	bind_label(p, skip_l)
}

// Shift a 4-limb slot right by a constant count (in place).
@(private)
emit_wide_shr_const :: proc(p: ^Proc_Builder, slot: int, shift: int, arithmetic: bool) {
	e := &p.m.e
	if shift <= 0 {
		return
	}
	if shift >= 256 {
		mov_r64_m64(e, .RAX, .RBP, -i32(slot) + 24)
		if arithmetic {
			sar_r64_imm8(e, .RAX, 63)
		} else {
			xor_r32_r32(e, .RAX, .RAX)
		}
		for k in 0 ..< 4 {
			mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .RAX)
		}
		return
	}
	if arithmetic {
		mov_r64_m64(e, .R11, .RBP, -i32(slot) + 24)
		sar_r64_imm8(e, .R11, 63)
	}
	ls := shift / 64
	bs := shift % 64
	for k in 0 ..< 4 {
		src := k + ls
		if src > 3 {
			if arithmetic {
				mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .R11)
			} else {
				xor_r32_r32(e, .RAX, .RAX)
				mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .RAX)
			}
			continue
		}
		mov_r64_m64(e, .RAX, .RBP, -i32(slot) + i32(8*src))
		if bs > 0 {
			shr_r64_imm8(e, .RAX, u8(bs))
			if src + 1 <= 3 {
				mov_r64_m64(e, .RCX, .RBP, -i32(slot) + i32(8*(src+1)))
			} else if arithmetic {
				mov_r64_r64(e, .RCX, .R11)
			} else {
				xor_r32_r32(e, .RCX, .RCX)
			}
			shl_r64_imm8(e, .RCX, u8(64 - bs))
			or_r64_r64(e, .RAX, .RCX)
		}
		mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .RAX)
	}
}

// Shift a 4-limb slot left by a constant count (in place).
@(private)
emit_wide_shl_const :: proc(p: ^Proc_Builder, slot: int, shift: int) {
	e := &p.m.e
	if shift <= 0 {
		return
	}
	if shift >= 256 {
		emit_wide_zero(p, slot, 4)
		return
	}
	ls := shift / 64
	bs := shift % 64
	for k_rev in 0 ..< 4 {
		k := 3 - k_rev
		src := k - ls
		if src < 0 {
			xor_r32_r32(e, .RAX, .RAX)
		} else {
			mov_r64_m64(e, .RAX, .RBP, -i32(slot) + i32(8*src))
			if bs > 0 {
				shl_r64_imm8(e, .RAX, u8(bs))
				if src - 1 >= 0 {
					mov_r64_m64(e, .RCX, .RBP, -i32(slot) + i32(8*(src-1)))
					shr_r64_imm8(e, .RCX, u8(64 - bs))
					or_r64_r64(e, .RAX, .RCX)
				}
			}
		}
		mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .RAX)
	}
}

// Two's complement negation of a multi-limb slot (in place).
@(private)
emit_wide_neg_slot :: proc(p: ^Proc_Builder, slot: int, nlimbs: int) {
	e := &p.m.e
	mov_r32_imm32(e, .R9, 1)
	for k in 0 ..< nlimbs {
		mov_r64_m64(e, .RAX, .RBP, -i32(slot) + i32(8*k))
		not_r64(e, .RAX)
		add_r64_r64(e, .RAX, .R9)
		mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .RAX)
		mov_r32_imm32(e, .R9, 0)
		adc_r64_r64(e, .R9, .R9)
	}
}

// Add one to a multi-limb slot (in place).
@(private)
emit_wide_add_one :: proc(p: ^Proc_Builder, slot: int, nlimbs: int) {
	e := &p.m.e
	mov_r64_m64(e, .RAX, .RBP, -i32(slot))
	add_r64_imm32(e, .RAX, 1)
	mov_m64_r64(e, .RBP, -i32(slot), .RAX)
	for k in 1 ..< nlimbs {
		mov_r64_m64(e, .RAX, .RBP, -i32(slot) + i32(8*k))
		adc_r64_imm32(e, .RAX, 0)
		mov_m64_r64(e, .RBP, -i32(slot) + i32(8*k), .RAX)
	}
}

// Branch to less_l/greater_l when the 4-limb slot compares below/above a
// constant; falls through on equality.
@(private)
emit_wide_cmp_const :: proc(p: ^Proc_Builder, slot: int, limbs: [4]u64, signed: bool, less_l, greater_l: int) {
	e := &p.m.e
	for k_rev in 0 ..< 4 {
		k := 3 - k_rev
		mov_r64_m64(e, .RAX, .RBP, -i32(slot) + i32(8*k))
		mov_r64_imm64(e, .RCX, limbs[k])
		cmp_r64_r64(e, .RAX, .RCX)
		if signed && k == 3 {
			emit_jcc(p, .L, less_l)
			emit_jcc(p, .G, greater_l)
		} else {
			emit_jcc(p, .B, less_l)
			emit_jcc(p, .A, greater_l)
		}
	}
}

@(private)
wide_kind_bounds :: proc(tt: ^types.Table, type_id: types.ID) -> (max4, min4: [4]u64) {
	kind := types.kind_of(tt, type_id)
	w := int(types.integer_size(tt, type_id)) * 8
	if wide_is_signed(kind) {
		maxv: u128
		if w >= 128 {
			maxv = (u128(1) << 127) - 1
		} else {
			maxv = (u128(1) << uint(w-1)) - 1
		}
		minmag: u128
		if w >= 128 {
			minmag = u128(1) << 127
		} else {
			minmag = u128(1) << uint(w-1)
		}
		// Two's complement of the magnitude in the low 128 bits, sign in the rest.
		minbits := 0 - minmag
		max4 = [4]u64{u64(maxv), u64(maxv >> 64), 0, 0}
		min4 = [4]u64{u64(minbits), u64(minbits >> 64), ~u64(0), ~u64(0)}
	} else {
		maxv: u128
		if w >= 128 {
			maxv = ~u128(0)
		} else {
			maxv = (u128(1) << uint(w)) - 1
		}
		max4 = [4]u64{u64(maxv), u64(maxv >> 64), 0, 0}
		min4 = [4]u64{0, 0, 0, 0}
	}
	return
}

// Clamp a 4-limb slot (two's complement) to the value range of `type_id`.
@(private)
emit_wide_saturate :: proc(p: ^Proc_Builder, slot: int, type_id: types.ID) {
	e := &p.m.e
	tt := &p.m.program.types
	kind := types.kind_of(tt, type_id)
	signed := wide_is_signed(kind)
	max4, min4 := wide_kind_bounds(tt, type_id)
	above_l := new_label(p)
	below_l := new_label(p)
	cmp_min_l := new_label(p)
	done_l := new_label(p)
	emit_wide_cmp_const(p, slot, max4, signed, cmp_min_l, above_l)
	emit_jmp(p, done_l)
	bind_label(p, cmp_min_l)
	emit_wide_cmp_const(p, slot, min4, signed, below_l, done_l)
	emit_jmp(p, done_l)
	bind_label(p, above_l)
	emit_wide_store_const(p, slot, max4)
	emit_jmp(p, done_l)
	bind_label(p, below_l)
	emit_wide_store_const(p, slot, min4)
	bind_label(p, done_l)
}

// Leave a 4-limb slot in the normal integer result registers (RAX:RDX for
// 128-bit results, normalized RAX otherwise).
@(private)
emit_wide_to_result :: proc(p: ^Proc_Builder, slot: int, kind: types.Kind) {
	e := &p.m.e
	mov_r64_m64(e, .RAX, .RBP, -i32(slot))
	if kind == .I128 || kind == .U128 {
		mov_r64_m64(e, .RDX, .RBP, -i32(slot) + 8)
	} else {
		emit_normalize_rax(e, kind)
	}
}

@(private)
emit_fixed_point :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	kind := types.kind_of(tt, expr.type)
	signed := wide_is_signed(kind)
	is_div := (expr.or_index & 1) != 0
	is_sat := (expr.or_index & 2) != 0
	scale := int(expr.int_value)

	a_slot := alloc_temp(p, 32)
	b_slot := alloc_temp(p, 32)
	w_slot := alloc_temp(p, 32)
	q_slot := alloc_temp(p, 32)
	r_slot := alloc_temp(p, 16)

	emit_expr(p, expr.left)
	emit_wide_store_extended(p, a_slot, kind)
	emit_expr(p, expr.right)
	emit_wide_store_extended(p, b_slot, kind)

	if !is_div {
		emit_wide_mul_128(p, a_slot, b_slot, w_slot, signed)
		emit_wide_shr_const(p, w_slot, scale, signed)
		if is_sat {
			emit_wide_saturate(p, w_slot, expr.type)
		}
		emit_wide_to_result(p, w_slot, kind)
		return
	}

	neg_slots := [2]int{alloc_temp(p, 8), alloc_temp(p, 8)}
	neg_a := neg_slots[0]
	neg_b := neg_slots[1]
	xor_r32_r32(e, .RAX, .RAX)
	mov_m64_r64(e, .RBP, -i32(neg_a), .RAX)
	mov_m64_r64(e, .RBP, -i32(neg_b), .RAX)
	if signed {
		for operand, oi in ([2]int{a_slot, b_slot}) {
			mov_r64_m64(e, .RAX, .RBP, -i32(operand) + 24)
			shr_r64_imm8(e, .RAX, 63)
			mov_m64_r64(e, .RBP, -i32(neg_slots[oi]), .RAX)
			skip_l := new_label(p)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, skip_l)
			emit_wide_neg_slot(p, operand, 4)
			bind_label(p, skip_l)
		}
	}
	// Numerator N = |a| << scale, divisor D = |b| (two limbs).
	emit_wide_copy(p, w_slot, a_slot, 4)
	emit_wide_shl_const(p, w_slot, scale)
	emit_wide_zero(p, q_slot, 4)

	// Division by zero follows -integer-division-by-zero: ud2 under the
	// default trap, or the mode's defined result. The reference returns the
	// edge value without sign correction or saturation (all-bits is exempt
	// from the quotient sign below).
	sign_l := new_label(p)
	after_sign_l := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(b_slot))
	mov_r64_m64(e, .RCX, .RBP, -i32(b_slot) + 8)
	or_r64_r64(e, .RAX, .RCX)
	div_ok_l := new_label(p)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .NE, div_ok_l)
	switch checked.int_div_zero_mode {
	case .Trap:
		ud2(e)
	case .Zero, .Self, .AllBits:
		switch checked.int_div_zero_mode {
		case .Zero: // q_slot is already zero
		case .Self:
			emit_wide_copy(p, q_slot, a_slot, 4)
		case .AllBits:
			mov_r64_imm64(e, .RAX, ~u64(0))
			for k in 0 ..< 4 {
				mov_m64_r64(e, .RBP, -i32(q_slot) + i32(8*k), .RAX)
			}
		case .Trap:
			unreachable()
		}
		if checked.int_div_zero_mode == .AllBits {
			emit_jmp(p, after_sign_l)
		} else {
			emit_jmp(p, sign_l)
		}
	}
	bind_label(p, div_ok_l)

	// Restoring division, one bit at a time: N (4 limbs) in RBX,R13,R14,R15,
	// remainder R (129 bits) in R8,R9,R10, quotient Q in memory. All four are
	// callee-saved, so they are saved here (R15 is also the temp-arena base in
	// this procedure, so the arena re-encoding is suspended while the limb
	// lives in it, and restored after the loop lands).
	push_r64(e, .RBX)
	push_r64(e, .R13)
	push_r64(e, .R14)
	push_r64(e, .R15)
	prev_arena_top_div := e.arena_top
	e.arena_top = 0
	mov_r64_m64(e, .RBX, .RBP, -i32(w_slot))
	mov_r64_m64(e, .R13, .RBP, -i32(w_slot) + 8)
	mov_r64_m64(e, .R14, .RBP, -i32(w_slot) + 16)
	mov_r64_m64(e, .R15, .RBP, -i32(w_slot) + 24)
	xor_r32_r32(e, .R8, .R8)
	xor_r32_r32(e, .R9, .R9)
	xor_r32_r32(e, .R10, .R10)
	mov_r32_imm32(e, .R11, 256)
	loop_l := new_label(p)
	do_sub_l := new_label(p)
	no_sub_l := new_label(p)
	shift_q_l := new_label(p)
	bind_label(p, loop_l)
	// N <<= 1; the top bit shifts into the remainder.
	shl_r64_imm8(e, .RBX, 1)
	rcl_r64_1(e, .R13)
	rcl_r64_1(e, .R14)
	rcl_r64_1(e, .R15)
	// R = R << 1 | bit.
	rcl_r64_1(e, .R8)
	rcl_r64_1(e, .R9)
	rcl_r64_1(e, .R10)
	// if R >= D: R -= D, qbit = 1.
	test_r64_r64(e, .R10, .R10)
	emit_jcc(p, .NE, do_sub_l)
	mov_r64_m64(e, .RCX, .RBP, -i32(b_slot) + 8)
	cmp_r64_r64(e, .R9, .RCX)
	emit_jcc(p, .A, do_sub_l)
	emit_jcc(p, .B, no_sub_l)
	mov_r64_m64(e, .RCX, .RBP, -i32(b_slot))
	cmp_r64_r64(e, .R8, .RCX)
	emit_jcc(p, .B, no_sub_l)
	bind_label(p, do_sub_l)
	mov_r64_m64(e, .RCX, .RBP, -i32(b_slot))
	sub_r64_r64(e, .R8, .RCX)
	mov_r64_m64(e, .RCX, .RBP, -i32(b_slot) + 8)
	sbb_r64_r64(e, .R9, .RCX)
	sbb_r64_imm32(e, .R10, 0)
	mov_r32_imm32(e, .RCX, 1)
	emit_jmp(p, shift_q_l)
	bind_label(p, no_sub_l)
	xor_r32_r32(e, .RCX, .RCX)
	bind_label(p, shift_q_l)
	// Q = Q << 1 | qbit.
	shr_r64_imm8(e, .RCX, 1)
	for k in 0 ..< 4 {
		mov_r64_m64(e, .RAX, .RBP, -i32(q_slot) + i32(8*k))
		rcl_r64_1(e, .RAX)
		mov_m64_r64(e, .RBP, -i32(q_slot) + i32(8*k), .RAX)
	}
	sub_r64_imm32(e, .R11, 1)
	emit_jcc(p, .NE, loop_l)
	mov_m64_r64(e, .RBP, -i32(r_slot), .R8)
	mov_m64_r64(e, .RBP, -i32(r_slot) + 8, .R9)
	e.arena_top = prev_arena_top_div
	pop_r64(e, .R15)
	pop_r64(e, .R14)
	pop_r64(e, .R13)
	pop_r64(e, .RBX)

	// Floored quotient: truncation rounds up, one less when inexact and the
	// signs differ.
	no_corr_l := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(r_slot))
	mov_r64_m64(e, .RCX, .RBP, -i32(r_slot) + 8)
	or_r64_r64(e, .RAX, .RCX)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, no_corr_l)
	mov_r64_m64(e, .RAX, .RBP, -i32(neg_a))
	mov_r64_m64(e, .RCX, .RBP, -i32(neg_b))
	xor_r64_r64(e, .RAX, .RCX)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, no_corr_l)
	emit_wide_add_one(p, q_slot, 4)
	bind_label(p, no_corr_l)

	// Apply the quotient sign.
	bind_label(p, sign_l)
	pos_l := new_label(p)
	mov_r64_m64(e, .RAX, .RBP, -i32(neg_a))
	mov_r64_m64(e, .RCX, .RBP, -i32(neg_b))
	xor_r64_r64(e, .RAX, .RCX)
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .E, pos_l)
	emit_wide_neg_slot(p, q_slot, 4)
	bind_label(p, pos_l)
	bind_label(p, after_sign_l)

	if is_sat {
		emit_wide_saturate(p, q_slot, expr.type)
	}
	emit_wide_to_result(p, q_slot, kind)
}

// Storage size in bytes of a bit-field access: the base object's type is the
// bit_field struct (or a pointer to it), whose size is the backing integer's.
@(private)
bit_field_storage_size :: proc(tt: ^types.Table, expr: ^checked.Expr) -> int {
	bt := expr.left.type
	if types.kind_of(tt, bt) == .Pointer {
		bt = types.elem_of(tt, bt)
	}
	size := types.size_of(tt, bt)
	if size < 1 || size > 8 {
		size = 8
	}
	return size
}

// Load a bit-field member: the storage at the member's address, shifted by the
// member's bit offset, masked to its width and normalized to the declared
// field type (a signed field sign-extends).
@(private)
emit_bit_field_load :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	emit_lvalue_addr(p, expr)
	emit_bit_field_extract(p, expr)
}

// emit_bit_field_extract reads a bit-field member with the storage address in
// RAX, leaving the normalized field value in RAX.
@(private)
emit_bit_field_extract :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	switch bit_field_storage_size(tt, expr) {
	case 1:
		movzx_r64_m8(e, .RAX, .RAX, 0)
	case 2:
		movzx_r64_m16(e, .RAX, .RAX, 0)
	case 4:
		mov_r32_m32(e, .RAX, .RAX, 0)
	case:
		mov_r64_m64(e, .RAX, .RAX, 0)
	}
	if expr.bit_offset > 0 {
		shr_r64_imm8(e, .RAX, u8(expr.bit_offset))
	}
	width := int(expr.bit_width)
	if width < 64 {
		mov_r64_imm64(e, .RCX, (u64(1) << uint(width)) - 1)
		and_r64_r64(e, .RAX, .RCX)
	}
	if width < 64 && types.is_signed_integer(tt, expr.type) {
		// A signed field is sign-extended from its width, not its type's.
		shl_r64_imm8(e, .RAX, u8(64 - width))
		sar_r64_imm8(e, .RAX, u8(64 - width))
	} else {
		emit_normalize_rax(e, types.kind_of(tt, expr.type))
	}
}

// emit_bit_field_store writes the field value in RAX into the bit-field member
// whose storage address is saved at frame slot addr_off: read-modify-write of
// the backing integer so neighbouring fields are preserved.
@(private)
emit_bit_field_store :: proc(p: ^Proc_Builder, expr: ^checked.Expr, addr_off: int) {
	e := &p.m.e
	tt := &p.m.program.types
	size := bit_field_storage_size(tt, expr)
	width := int(expr.bit_width)
	off := int(expr.bit_offset)
	mask: u64 = ~u64(0)
	if width < 64 {
		mask = (u64(1) << uint(width)) - 1
	}
	// New value, masked and shifted into place.
	mov_r64_imm64(e, .RCX, mask)
	and_r64_r64(e, .RAX, .RCX)
	if off > 0 {
		shl_r64_imm8(e, .RAX, u8(off))
	}
	// Load the storage into RDX.
	mov_r64_m64(e, .RCX, .RBP, -i32(addr_off))
	switch size {
	case 1:
		movzx_r64_m8(e, .RDX, .RCX, 0)
	case 2:
		movzx_r64_m16(e, .RDX, .RCX, 0)
	case 4:
		mov_r32_m32(e, .RDX, .RCX, 0)
	case:
		mov_r64_m64(e, .RDX, .RCX, 0)
	}
	// Clear the field's bits and merge the new value.
	mov_r64_imm64(e, .R8, ~(mask << uint(off)))
	and_r64_r64(e, .RDX, .R8)
	or_r64_r64(e, .RDX, .RAX)
	switch size {
	case 1:
		mov_m8_r64(e, .RCX, 0, .RDX)
	case 2:
		mov_m16_r64(e, .RCX, 0, .RDX)
	case 4:
		mov_m32_r64(e, .RCX, 0, .RDX)
	case:
		mov_m64_r64(e, .RCX, 0, .RDX)
	}
}

// Assignment to a bit-field member, including compound assignments: the new
// field value is computed first, then merged into the storage.
@(private)
emit_bit_field_assign :: proc(p: ^Proc_Builder, stmt: ^checked.Stmt) {
	e := &p.m.e
	lhs := stmt.lhs
	addr_off := alloc_temp(p, 8)
	emit_lvalue_addr(p, lhs)
	mov_m64_r64(e, .RBP, -i32(addr_off), .RAX)
	if stmt.assign_op == .Set {
		emit_expr(p, stmt.expr)
	} else {
		// old = masked read; rax = old, rcx = rhs, like the generic path.
		old_off := alloc_temp(p, 8)
		mov_r64_m64(e, .RAX, .RBP, -i32(addr_off))
		emit_bit_field_extract(p, lhs)
		mov_m64_r64(e, .RBP, -i32(old_off), .RAX)
		emit_expr(p, stmt.expr)
		mov_r64_r64(e, .RCX, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(old_off))
		emit_compound_op(p, stmt.assign_op, types.kind_of(&p.m.program.types, lhs.type))
	}
	emit_bit_field_store(p, lhs, addr_off)
}

// invert_condition flips a condition code to its logical negation: the x86
// condition encodings pair each condition with its complement at the low bit.
@(private)
invert_condition :: proc(cc: Condition) -> Condition {
	return Condition(u8(cc) ~ 1)
}

// emit_scale_reg multiplies `reg` by a constant stride: a shift for powers of
// two, an immediate multiply otherwise (RCX is scratch in the last case).
@(private)
emit_scale_reg :: proc(p: ^Proc_Builder, reg: Reg, scale: int) {
	if scale <= 1 {
		return
	}
	e := &p.m.e
	if scale & (scale - 1) == 0 {
		sh: u8
		v := scale
		for v > 1 {
			v >>= 1
			sh += 1
		}
		shl_r64_imm8(e, reg, sh)
	} else if scale <= 0x7fff_ffff {
		imul_r64_r64_imm32(e, reg, reg, u32(scale))
	} else {
		mov_r64_imm64(e, .RCX, u64(scale))
		imul_r64_r64(e, reg, .RCX)
	}
}

// simple_operand_supported reports whether emit_simple_operand_to_reg can
// lower `expr` (a leaf literal or a scalar local) into an arbitrary register.
@(private)
simple_operand_supported :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> bool {
	tt := &p.m.program.types
	#partial switch expr.kind {
	case .Int_Literal:
		return expr.int_hi == 0
	case .Bool_Literal:
		return true
	case .Local:
		kind := types.kind_of(tt, expr.type)
		if is_aggregate_type(p, expr.type) || kind == .Bit_Set || kind == .I128 || kind == .U128 || is_float_kind(kind) {
			return false
		}
		return effective_endian(tt, expr.type) != 2
	case .Field:
		// Scalar field of a local struct: one direct frame load.
		kind := types.kind_of(tt, expr.type)
		if is_aggregate_type(p, expr.type) || kind == .Bit_Set || kind == .I128 || kind == .U128 || is_float_kind(kind) {
			return false
		}
		if effective_endian(tt, expr.type) == 2 {
			return false
		}
		if _, ok := local_field_disp(p, expr); ok {
			return true
		}
		_, _, ok := local_ptr_field_disp(p, expr)
		return ok
	case .Address_Of:
		// &local: a pure address computation, no RAX or stack traffic.
		if expr.left == nil || expr.left.kind != .Local {
			return false
		}
		_, ok := simple_frame_local(p, expr.left)
		return ok
	case .Index:
		_, ok := index_operand_ok(p, expr)
		return ok
	case .Conversion:
		// Endian-backed types must be byte-swapped at their memory
		// boundaries; the leaf path loads the inner operand without that
		// swap, so an endian type on either side takes the full path (like
		// the .Index case below).
		if effective_endian(tt, expr.type) == 2 || effective_endian(tt, expr.left.type) == 2 {
			return false
		}
		src_k := types.kind_of(tt, expr.left.type)
		dst_k := types.kind_of(tt, expr.type)
		return is_int_scalar_kind(dst_k) && !conversion_needs_normalize(src_k, dst_k) && simple_operand_supported(p, expr.left)
	case .Binary:
		// `leaf op literal`: the common index/shift/mask shapes. Pointer
		// arithmetic scales by the element size, so only integers qualify.
		kind_b := types.kind_of(tt, expr.type)
		if !is_int_scalar_kind(kind_b) {
			return false
		}
		op_b := expr.binary_op
		#partial switch op_b {
		case .Add, .Sub, .And, .Or, .Xor, .Mul, .Shl, .Shr:
		case:
			return false
		}
		leaf_e := expr.left
		lit_e := expr.right
		#partial switch op_b {
		case .Add, .And, .Or, .Xor, .Mul:
			if expr.left != nil && expr.left.kind == .Int_Literal {
				leaf_e = expr.right
				lit_e = expr.left
			}
		}
		if leaf_e == nil || lit_e == nil || lit_e.kind != .Int_Literal || lit_e.int_hi != 0 {
			return false
		}
		v := lit_e.int_value
		if op_b == .Shl || op_b == .Shr {
			if kind_b != .U32 && v >= 64 {
				return false
			}
		} else {
			_, fits := imm32_exact(v)
			if !fits && !(kind_b == .U32 && v <= 0xffffffff) {
				return false
			}
		}
		return simple_operand_supported(p, leaf_e)
	}
	return false
}

// simple_operand_uses_r11 reports whether lowering `expr` as a leaf operand
// would need R11 (an Index uses it as the index register), so an enclosing
// Index leaf knows it cannot have one nested in its index.
@(private)
simple_operand_uses_r11 :: proc(expr: ^checked.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch expr.kind {
	case .Index:
		return true
	case .Binary:
		return simple_operand_uses_r11(expr.left) || simple_operand_uses_r11(expr.right)
	}
	return false
}

// index_operand_ok validates `base[idx]` for the leaf-operand path: a scalar
// load from a local pointer/multi-pointer/array (or, in unchecked code, a
// slice-like header) with a leaf index and no enum adjustment. Returns the
// element size.
@(private)
index_operand_ok :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> (elem_size: int, ok: bool) {
	tt := &p.m.program.types
	if expr.left == nil || expr.right == nil || expr.left.kind != .Local {
		return 0, false
	}
	if !simple_operand_supported(p, expr.right) || simple_operand_uses_r11(expr.right) {
		return 0, false
	}
	if is_soa_index_base(tt, expr) || is_map_expr_type(tt, expr.left.type) {
		return 0, false
	}
	bk := types.kind_of(tt, strip_distinct_mat(tt, expr.left.type))
	#partial switch bk {
	case .Array, .Slice, .String, .Dynamic:
		// The bounds check and the slice header's length load both want
		// RAX/RCX, which the leaf path must not touch.
		if !p.no_bounds_check {
			return 0, false
		}
	case .Pointer, .Multi_Pointer:
	case:
		return 0, false
	}
	if bk == .Dynamic && types.info_of(tt, strip_distinct_mat(tt, expr.left.type)).is_fixed_cap {
		return 0, false
	}
	if _, ok2 := simple_frame_local(p, expr.left); !ok2 {
		return 0, false
	}
	kind := types.kind_of(tt, expr.type)
	if !is_int_scalar_kind(kind) && kind != .Pointer && kind != .Multi_Pointer && kind != .Rawptr && kind != .CString && kind != .Procedure {
		return 0, false
	}
	if effective_endian(tt, expr.type) == 2 {
		return 0, false
	}
	at := expr.left.type
	if types.kind_of(tt, at) == .Pointer {
		at = types.elem_of(tt, at)
	}
	for types.is_distinct(tt, at) {
		at = types.elem_of(tt, at)
	}
	info := types.info_of(tt, at)
	if info.key_elem != types.INVALID && types.is_enum(tt, info.key_elem) {
		return 0, false
	}
	return types.size_of(tt, info.elem), true
}

// simple_slot_operand resolves a simple leaf whose value sits in a plain frame
// slot and whose load is a plain 32/64-bit move (no movzx/movsx/normalize), so
// an ALU or compare can read it as a memory operand instead of loading it into
// a register first. `wide` is the width of that load (64-bit unless the value
// is a u32).
@(private)
simple_slot_operand :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> (disp: i32, wide: bool, ok: bool) {
	if expr == nil {
		return 0, false, false
	}
	tt := &p.m.program.types
	kind := types.kind_of(tt, expr.type)
	if is_aggregate_type(p, expr.type) || kind == .Bit_Set || kind == .I128 || kind == .U128 || is_float_kind(kind) {
		return 0, false, false
	}
	if effective_endian(tt, expr.type) == 2 {
		return 0, false, false
	}
	#partial switch kind {
	case .Bool, .U8, .I8, .U16, .I16, .I32, .F16:
		// The leaf path loads these with an extension or normalization that a
		// plain memory operand would not reproduce.
		return 0, false, false
	case .U32:
		wide = false
	case:
		wide = true
	}
	#partial switch expr.kind {
	case .Local:
		return local_disp_of(p, expr.local), wide, true
	case .Field:
		if d, fok := local_field_disp(p, expr); fok {
			return d, wide, true
		}
	}
	return 0, false, false
}

// emit_simple_operand_to_reg evaluates a leaf operand (a literal or a scalar
// local) directly into `dst`, without touching RAX or the machine stack, so a
// binary operation can read its right operand without push/evaluate/pop.
// Returns false - having emitted nothing - when the shape is not handled.
@(private)
emit_simple_operand_to_reg :: proc(p: ^Proc_Builder, expr: ^checked.Expr, dst: Reg) -> bool {
	e := &p.m.e
	tt := &p.m.program.types
	#partial switch expr.kind {
	case .Int_Literal:
		if expr.int_hi != 0 {
			return false
		}
		if expr.int_value == 0 {
			xor_r32_r32(e, dst, dst)
		} else if expr.int_value <= 0xffffffff {
			mov_r32_imm32(e, dst, u32(expr.int_value))
		} else {
			mov_r64_imm64(e, dst, expr.int_value)
		}
		lit_kind := types.kind_of(tt, expr.type)
		if lit_needs_normalize(lit_kind, expr.int_value) {
			emit_normalize_reg(e, lit_kind, dst)
		}
		return true
	case .Bool_Literal:
		mov_r32_imm32(e, dst, 1 if expr.bool_value else 0)
		return true
	case .Local:
		kind := types.kind_of(tt, expr.type)
		if is_aggregate_type(p, expr.type) || kind == .Bit_Set || kind == .I128 || kind == .U128 || is_float_kind(kind) {
			return false
		}
		if effective_endian(tt, expr.type) == 2 {
			return false
		}
		disp := local_disp_of(p, expr.local)
		if is_int_scalar_kind(kind) {
			emit_load_int_from_mem_to_reg(e, kind, dst, .RBP, disp)
		} else {
			mov_r64_m64(e, dst, .RBP, disp)
		}
		return true
	case .Field:
		kind := types.kind_of(tt, expr.type)
		// Aggregate, bit set and 128-bit fields need the full path's own
		// load (a bit set is narrower than the 8-byte register load below,
		// which would swallow the neighbouring bytes), and a big-endian
		// field lives in memory byte-swapped: the leaf load reads the raw
		// image. Same rule as .Local and simple_operand_supported.
		if is_aggregate_type(p, expr.type) || kind == .Bit_Set || kind == .I128 || kind == .U128 || is_float_kind(kind) {
			return false
		}
		if effective_endian(tt, expr.type) == 2 {
			return false
		}
		if disp, ok := local_field_disp(p, expr); ok {
			if is_int_scalar_kind(kind) {
				emit_load_int_from_mem_to_reg(e, kind, dst, .RBP, disp)
			} else {
				mov_r64_m64(e, dst, .RBP, disp)
			}
			return true
		}
		// `p.field` through a pointer local: load p, then the field.
		if base, off, ok := local_ptr_field_disp(p, expr); ok {
			mov_r64_m64(e, dst, .RBP, base)
			if is_int_scalar_kind(kind) {
				emit_load_int_from_mem_to_reg(e, kind, dst, dst, off)
			} else {
				mov_r64_m64(e, dst, dst, off)
			}
			return true
		}
		return false
	case .Address_Of:
		disp, ok := simple_frame_local(p, expr.left)
		if !ok {
			return false
		}
		lea_r64_m64(e, dst, .RBP, disp)
		return true
	case .Conversion:
		// A conversion whose target form is already implied by the source's
		// canonical representation emits nothing in emit_conversion. An
		// endian-backed side needs its memory-boundary swap, which the leaf
		// path does not emit: leave it to the full path.
		if effective_endian(tt, expr.type) == 2 || effective_endian(tt, expr.left.type) == 2 {
			return false
		}
		src_k := types.kind_of(tt, expr.left.type)
		dst_k := types.kind_of(tt, expr.type)
		if is_int_scalar_kind(dst_k) && !conversion_needs_normalize(src_k, dst_k) {
			return emit_simple_operand_to_reg(p, expr.left, dst)
		}
		return false
	case .Index:
		esize, ok := index_operand_ok(p, expr)
		if !ok || dst == .R11 {
			return false
		}
		// Index first: nothing has been emitted if it cannot be lowered.
		if !emit_simple_operand_to_reg(p, expr.right, .R11) {
			return false
		}
		bk := types.kind_of(tt, strip_distinct_mat(tt, expr.left.type))
		disp, _ := simple_frame_local(p, expr.left)
		if bk == .Array {
			lea_r64_m64(e, dst, .RBP, disp)
		} else {
			// Pointer value, or the data pointer of a slice-like header.
			mov_r64_m64(e, dst, .RBP, disp)
		}
		scale: u8 = 1
		if esize == 2 || esize == 4 || esize == 8 {
			scale = u8(esize)
		} else if esize != 1 {
			emit_scale_reg(p, .R11, esize)
		}
		emit_load_int_from_mem_indexed(e, types.kind_of(tt, expr.type), dst, dst, .R11, scale)
		return true
	case .Binary:
		// `leaf op literal` - the common `i - 1`, `x << 8`, `x & mask` shapes.
		// Validate fully before emitting anything, since callers fall back to
		// the generic path when this returns false.
		kind_b := types.kind_of(tt, expr.type)
		if !is_int_scalar_kind(kind_b) {
			return false
		}
		op_b := expr.binary_op
		#partial switch op_b {
		case .Add, .Sub, .And, .Or, .Xor, .Mul, .Shl, .Shr:
		case:
			return false
		}
		// A commutative op can take its literal on either side.
		leaf_e := expr.left
		lit_e := expr.right
		#partial switch op_b {
		case .Add, .And, .Or, .Xor, .Mul:
			if expr.left != nil && expr.left.kind == .Int_Literal {
				leaf_e = expr.right
				lit_e = expr.left
			}
		}
		if leaf_e == nil || lit_e == nil || lit_e.kind != .Int_Literal || lit_e.int_hi != 0 {
			return false
		}
		v := lit_e.int_value
		imm: u32
		fits := false
		if op_b == .Shl || op_b == .Shr {
			// Counts past the operand width are encoded as a zero result
			// (or the sign fill); the 64-bit forms only cover v < 64.
			if kind_b != .U32 && v >= 64 {
				return false
			}
		} else {
			imm, fits = imm32_exact(v)
			if kind_b == .U32 && v <= 0xffffffff {
				// The 32-bit immediate form is exact for every u32.
				imm = u32(v)
				fits = true
			}
			if !fits {
				return false
			}
		}
		if !simple_operand_supported(p, leaf_e) {
			return false
		}
		if !emit_simple_operand_to_reg(p, leaf_e, dst) {
			return false
		}
		#partial switch op_b {
		case .Add:
			if kind_b == .U32 {
				emit_alu_r32_imm32(e, 0, dst, imm)
			} else {
				add_r64_imm32(e, dst, imm)
				emit_normalize_reg(e, kind_b, dst)
			}
		case .Sub:
			if kind_b == .U32 {
				emit_alu_r32_imm32(e, 5, dst, imm)
			} else {
				sub_r64_imm32(e, dst, imm)
				emit_normalize_reg(e, kind_b, dst)
			}
		case .And:
			if kind_b == .U32 {
				emit_alu_r32_imm32(e, 4, dst, imm)
			} else {
				and_r64_imm32(e, dst, imm)
				if !mask_keeps_canonical(kind_b, u64(imm)) {
					emit_normalize_reg(e, kind_b, dst)
				}
			}
		case .Or:
			if kind_b == .U32 {
				emit_alu_r32_imm32(e, 1, dst, imm)
			} else {
				or_r64_imm32(e, dst, imm)
				emit_normalize_reg(e, kind_b, dst)
			}
		case .Xor:
			if kind_b == .U32 {
				emit_alu_r32_imm32(e, 6, dst, imm)
			} else {
				xor_r64_imm32(e, dst, imm)
				emit_normalize_reg(e, kind_b, dst)
			}
		case .Mul:
			if kind_b == .U32 {
				imul_r32_r32_imm32(e, dst, dst, u32(v))
			} else {
				imul_r64_r64_imm32(e, dst, dst, imm)
				emit_normalize_reg(e, kind_b, dst)
			}
		case .Shl:
			if v >= u64(kind_bit_width(kind_b)) {
				xor_r32_r32(e, dst, dst)
			} else if kind_b == .U32 {
				shl_r32_imm8(e, dst, u8(v))
			} else {
				shl_r64_imm8(e, dst, u8(v))
				emit_normalize_reg(e, kind_b, dst)
			}
		case .Shr:
			if is_signed_int_kind(kind_b) {
				sar_r64_imm8(e, dst, u8(v))
			} else if v >= u64(kind_bit_width(kind_b)) {
				xor_r32_r32(e, dst, dst)
			} else if kind_b == .U32 {
				shr_r32_imm8(e, dst, u8(v))
			} else {
				shr_r64_imm8(e, dst, u8(v))
			}
		case:
			unreachable()
		}
		return true
	}
	return false
}

// emit_cond_jump branches on a boolean condition. When the condition lowered
// to a plain comparison the flags are still live (see want_branch_flags), so a
// single jcc replaces setcc + movzx + test + jcc; otherwise the value is tested.
@(private)
emit_cond_jump :: proc(p: ^Proc_Builder, target: int, jump_if_true: bool) {
	if p.pending_cc_valid {
		cc := p.pending_cc
		if !jump_if_true {
			cc = invert_condition(cc)
		}
		emit_jcc(p, cc, target)
		p.pending_cc_valid = false
		return
	}
	e := &p.m.e
	// A bool just materialized from flags (`setcc al; movzx eax, al`) and now
	// tested is branchable on the original flags: neither instruction changes
	// them, so drop both plus the test and branch on the condition directly.
	if e.peep.enabled && e.peep.bool_valid && e.peep.bool_end == len(e.code) {
		cc := e.peep.bool_cond
		if !jump_if_true {
			cc = invert_condition(cc)
		}
		resize(&e.code, e.peep.bool_start)
		e.peep.bool_valid = false
		e.peep.valid = false
		e.peep.addr_valid = false
		emit_jcc(p, cc, target)
		return
	}
	test_r64_r64(e, .RAX, .RAX)
	emit_jcc(p, .NE if jump_if_true else .E, target)
}

// emit_cond_branch branches on a boolean condition, lowering `&&` and `||`
// to short-circuit control flow first: each leaf comparison is branched on
// its flags (emit_cond_jump), so a compound condition costs one compare and
// one jcc per operand with no 0/1 materialization at all. Only valid where
// the condition's value is not needed afterwards (if/for/assert/ternary).
@(private)
emit_cond_branch :: proc(p: ^Proc_Builder, cond: ^checked.Expr, target: int, jump_if_true: bool) {
	if cond.kind == .Binary {
		#partial switch cond.binary_op {
		case .LAnd:
			if !jump_if_true {
				// a && b is false when either is: check a, then b.
				emit_cond_branch(p, cond.left, target, false)
				emit_cond_branch(p, cond.right, target, false)
				return
			}
			skip := new_label(p)
			emit_cond_branch(p, cond.left, skip, false)
			emit_cond_branch(p, cond.right, target, true)
			bind_label(p, skip)
			return
		case .LOr:
			if jump_if_true {
				// a || b is true when either is: check a, then b.
				emit_cond_branch(p, cond.left, target, true)
				emit_cond_branch(p, cond.right, target, true)
				return
			}
			skip := new_label(p)
			emit_cond_branch(p, cond.left, skip, true)
			emit_cond_branch(p, cond.right, target, false)
			bind_label(p, skip)
			return
		}
	}
	p.want_branch_flags = true
	emit_expr(p, cond)
	emit_cond_jump(p, target, jump_if_true)
}

// expr_can_clobber_stage reports whether lowering `expr` can enter another
// Odin procedure - a real call, or a helper emitted for a runtime operation.
// A value staged in RBX survives ordinary evaluation, but a callee that stages
// its own binary operands in the same register would overwrite it (a callee
// preserves RBX for its caller, not for a staged value of the caller's), so
// staging falls back to the machine stack when this returns true. Anything
// not known safe is reported as true.
// Staging itself is only enabled for the direct backend: in an SSA module the
// SSA-emitted procedures keep their own values in RBX across calls to the
// direct-emitted helpers, which must therefore leave it alone.
@(private)
expr_can_clobber_stage :: proc(p: ^Proc_Builder, expr: ^checked.Expr) -> bool {
	tt := &p.m.program.types
	if expr == nil {
		return false
	}
	#partial switch expr.kind {
	case .Int_Literal, .Float_Literal, .Bool_Literal, .Nil_Literal, .String_Literal,
	     .Local, .Global, .Proc_Value, .Type_Of, .Type_Info_Of:
		return false
	case .Field, .Deref, .Address_Of, .Unary, .Conversion, .Component, .Len, .Cap, .Raw_Data:
		return expr_can_clobber_stage(p, expr.left)
	case .Index:
		if expr.left == nil {
			return true
		}
		if is_map_expr_type(tt, expr.left.type) || is_soa_index_base(tt, expr) {
			return true
		}
		return expr_can_clobber_stage(p, expr.left) || expr_can_clobber_stage(p, expr.right)
	case .Slice_Expr:
		if expr_can_clobber_stage(p, expr.left) || expr_can_clobber_stage(p, expr.right) {
			return true
		}
		for a in expr.args {
			if expr_can_clobber_stage(p, a) {
				return true
			}
		}
		return false
	case .Simd_Extract, .Simd_Replace, .Simd_Select, .Ternary:
		for a in expr.args {
			if expr_can_clobber_stage(p, a) {
				return true
			}
		}
		return expr_can_clobber_stage(p, expr.left) || expr_can_clobber_stage(p, expr.right)
	case .Binary:
		// A map/aggregate operation or a membership test lowers to helper code.
		#partial switch expr.binary_op {
		case .In, .Not_In, .Min, .Max:
			return true
		}
		if expr.left != nil && (is_aggregate_type(p, expr.left.type) || types.kind_of(tt, expr.left.type) == .Map) {
			return true
		}
		if expr.right != nil && (is_aggregate_type(p, expr.right.type) || types.kind_of(tt, expr.right.type) == .Map) {
			return true
		}
		return expr_can_clobber_stage(p, expr.left) || expr_can_clobber_stage(p, expr.right)
	}
	return true
}

@(private)
emit_expr :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	// A branch context applies to this expression only: consuming it here
	// means nested expressions (operands, arguments) never see it.
	want_flags := p.want_branch_flags
	p.want_branch_flags = false
	switch expr.kind {
	case .Fixed_Point:
		emit_fixed_point(p, expr)

	case .Int_Literal:
		if expr.int_value == 0 {
			xor_r32_r32(e, .RAX, .RAX)
		} else if expr.int_value <= 0xffffffff {
			mov_r32_imm32(e, .RAX, u32(expr.int_value))
		} else {
			mov_r64_imm64(e, .RAX, expr.int_value)
		}
		lit_kind := types.kind_of(&p.m.program.types, expr.type)
		if lit_kind == .I128 || lit_kind == .U128 || bitset_is_pair(&p.m.program.types, expr.type) {
			if expr.int_hi == 0 {
				xor_r32_r32(e, .RDX, .RDX)
			} else {
				mov_r64_imm64(e, .RDX, expr.int_hi)
			}
		} else if lit_needs_normalize(lit_kind, expr.int_value) {
			// Zero is already canonical in a 64-bit register (xor clears it
			// all), and an unsigned literal's 32-bit immediate load is too.
			emit_normalize_rax(e, lit_kind)
		}

	case .Imaginary_Literal:
		{
			tt_im := &p.m.program.types
			total_im := types.size_of(tt_im, expr.type)
			elem_im := types.elem_of(tt_im, expr.type)
			esize_im := types.size_of(tt_im, elem_im)
			// A complex is stored [real, imag], so the i suffix lands one
			// lane in. A quaternion is stored [i, j, k, real]: the i/j/k
			// suffixes are lanes 0/1/2 and the real part is last.
			off_im: i32
			if types.is_quaternion(tt_im, strip_distinct_mat(tt_im, expr.type)) {
				off_im = i32(expr.or_index * esize_im)
			} else {
				off_im = i32((expr.or_index + 1) * esize_im)
			}
			temp_off := alloc_temp(p, total_im)
			emit_zero_bytes_at_rbp(p, -i32(temp_off), total_im)
			if types.kind_of(tt_im, elem_im) == .F32 {
				mov_r32_imm32(e, .RAX, transmute(u32)f32(expr.float_value))
				mov_m32_r64(e, .RBP, -i32(temp_off) + off_im, .RAX)
			} else {
				mov_r64_imm64(e, .RAX, transmute(u64)expr.float_value)
				movq_xmm_r64(e, .XMM0, .RAX)
				movsd_m64_xmm(e, .RBP, -i32(temp_off) + off_im, .XMM0)
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		}

	case .Component:
		emit_expr(p, expr.left)
		{
			comp_kind := types.kind_of(&p.m.program.types, types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)))
			comp_size := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)))
			comp_idx := expr.or_index
			if types.is_quaternion(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) {
				comp_idx = 3 if comp_idx == 0 else comp_idx - 1
			}
			if comp_kind == .F16 {
				movzx_r64_m16(e, .RAX, .RAX, i32(comp_idx * comp_size))
			} else {
				emit_load_float_at_reg(e, comp_kind, .RAX, i32(comp_idx * comp_size))
			}
		}

	case .Float_Literal:
		if types.kind_of(&p.m.program.types, expr.type) == .F16 {
			bits: u16
			if expr.float_ndigits > 0 && expr.float_ndigits <= 4 {
				bits = u16(expr.float_bits)
			} else {
				bits = types.f64_to_f16_bits(expr.float_value)
			}
			mov_r32_imm32(e, .RAX, u32(bits))
		} else if types.kind_of(&p.m.program.types, expr.type) == .F32 {
			bits: u32
			if expr.float_ndigits > 4 && expr.float_ndigits <= 8 {
				bits = u32(expr.float_bits)
			} else {
				bits = transmute(u32)f32(expr.float_value)
			}
			mov_r32_imm32(e, .RAX, bits)
			movd_xmm_r32(e, .XMM0, .RAX)
		} else {
			bits: u64
			if expr.float_ndigits > 8 {
				bits = expr.float_bits
			} else {
				bits = transmute(u64)expr.float_value
			}
			mov_r64_imm64(e, .RAX, bits)
			movq_xmm_r64(e, .XMM0, .RAX)
		}

	case .Bool_Literal:
		mov_r32_imm32(e, .RAX, 1 if expr.bool_value else 0)

	case .Nil_Literal:
		nil_kind := types.kind_of(&p.m.program.types, expr.type)
		switch nil_kind {
		case .Pointer, .Multi_Pointer, .CString, .Procedure, .Rawptr, .Invalid:
			mov_r32_imm32(e, .RAX, 0)
		case .String, .Slice, .Any, .Soa_Pointer:
			temp_off := alloc_temp(p, 16)
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
			xor_r32_r32(e, .RAX, .RAX)
			mov_m64_r64(e, .RCX, 0, .RAX)
			mov_m64_r64(e, .RCX, 8, .RAX)
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		case .Int, .Bool, .U8, .I8, .I16, .I32, .I64, .U16, .U32, .U64, .Typeid, .I128, .U128, .Bit_Set, .F16:
			mov_r32_imm32(e, .RAX, 0)
		case .Union, .Dynamic, .Map, .Soa:
			temp_off_u := alloc_temp(p, types.size_of(&p.m.program.types, expr.type))
			emit_zero_bytes_at_rbp(p, -i32(temp_off_u), types.size_of(&p.m.program.types, expr.type))
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_u))
		case .Void, .F32, .F64, .Array, .Struct, .Complex64, .Complex128, .Simd, .Context, .Quaternion64, .Quaternion128, .Quaternion256, .Matrix:
			ud2(e)
		}

	case .Or_Return, .Or_Break, .Or_Continue:
		{
			tt := &p.m.program.types
			left_call := expr.left
			if left_call.kind != .Call && left_call.kind != .Make && left_call.kind != .New_Alloc && left_call.kind != .Overflow_Op && left_call.kind != .Type_Assert && left_call.kind != .Atomic && left_call.kind != .Append && !(left_call.kind == .Address_Of && left_call.or_index == 1) && !(left_call.kind == .Index && left_call.left != nil && types.kind_of(tt, left_call.left.type) == .Map) {
				err_temp_off_b := alloc_temp(p, types.size_of(tt, left_call.type))
				emit_expr(p, left_call)
				emit_store_value_at_rbp(p, left_call.type, -i32(err_temp_off_b))
				ok_label_b := new_label(p)
				if types.kind_of(tt, left_call.type) == .Union {
					emit_load_union_tag(e, tt, left_call.type, .RAX, .RBP, -i32(err_temp_off_b))
				} else if is_aggregate_type(p, left_call.type) {
					mov_r64_m64(e, .RAX, .RBP, -i32(err_temp_off_b))
					mov_r64_m64(e, .RCX, .RAX, 0)
					mov_r64_m64(e, .RAX, .RAX, 8)
					or_r64_r64(e, .RAX, .RCX)
				} else if types.kind_of(tt, left_call.type) == .F32 || types.kind_of(tt, left_call.type) == .F64 {
					emit_load_float_at_reg(e, types.kind_of(tt, left_call.type), .RBP, -i32(err_temp_off_b))
					emit_float_bits_to_rax(e, types.kind_of(tt, left_call.type))
				} else {
					emit_load_value_from_rbp(p, left_call.type, -i32(err_temp_off_b))
				}
				test_r64_r64(e, .RAX, .RAX)
				if types.kind_of(tt, left_call.type) == .Bool {
					emit_jcc(p, .NE, ok_label_b)
				} else {
					emit_jcc(p, .E, ok_label_b)
				}
				if expr.kind == .Or_Return {
					emit_or_return_error(p, left_call.type, expr.or_index, err_temp_off_b)
				} else if expr.kind == .Or_Break {
					assert(len(p.loops) > 0)
					tb_idx := -1
					if expr.label != "" {
						for ti_b := len(p.loops) - 1; ti_b >= 0; ti_b -= 1 {
							if p.loops[ti_b].label == expr.label { tb_idx = ti_b; break }
						}
					} else {
						// Like `break`: an unlabeled or_break leaves the
						// innermost loop or switch, not a labeled if/block.
						for ti_b := len(p.loops) - 1; ti_b >= 0; ti_b -= 1 {
							if p.loops[ti_b].unlabeled_break { tb_idx = ti_b; break }
						}
					}
					assert(tb_idx >= 0)
					target_b := p.loops[tb_idx]
					emit_defers_above(p, target_b.defer_mark, expr.pos)
					emit_jmp(p, target_b.break_label)
				} else {
					idx_b := len(p.loops) - 1
					if expr.label != "" {
						for ti_b2 := len(p.loops) - 1; ti_b2 >= 0; ti_b2 -= 1 {
							if !p.loops[ti_b2].is_switch && p.loops[ti_b2].label == expr.label { idx_b = ti_b2; break }
						}
					} else {
						for idx_b >= 0 && p.loops[idx_b].is_switch {
							idx_b -= 1
						}
					}
					assert(idx_b >= 0)
					target_b2 := p.loops[idx_b]
					emit_defers_above(p, target_b2.defer_mark, expr.pos)
					emit_jmp(p, target_b2.continue_label)
				}
				bind_label(p, ok_label_b)
			} else {
			nret := 1
			if left_call.kind == .Append {
				nret = 2
			} else if left_call.kind == .Make && left_call.or_index == 1 {
				nret = 2
			} else if left_call.kind == .New_Alloc {
				nret = 2
			} else if left_call.kind == .Overflow_Op {
				nret = 2
			} else if left_call.kind == .Type_Assert {
				nret = 1 + left_call.or_index
			} else if left_call.kind == .Address_Of && left_call.or_index == 1 {
				nret = 2
			} else if left_call.kind == .Atomic && left_call.or_index == 6 {
				nret = 2
			} else if left_call.kind == .Index && left_call.left != nil && types.kind_of(tt, left_call.left.type) == .Map {
				nret = 2
			} else if left_call.callee >= 0 {
				nret = len(p.m.program.procs[left_call.callee].returns)
			} else {
				nret = len(types.proc_data(tt, left_call.left.type).returns)
			}
			err_type := call_return_type_at(p, left_call, nret - 1)
			err_temp_off := alloc_temp(p, types.size_of(tt, err_type))
			res_off := 0
			err_slot_off := 0
			if nret > 1 {
				res_off = emit_multi_call_or_assert(p, left_call)
				cursor := 0
				for i in 0 ..< nret {
					slot := return_slot_offset(tt, call_return_type_at(p, left_call, i), &cursor)
					if i == nret - 1 {
						err_slot_off = slot
					}
				}
				emit_load_value_from_rbp(p, err_type, -i32(res_off) + i32(err_slot_off))
			} else {
				emit_expr(p, left_call)
			}
			emit_store_value_at_rbp(p, err_type, -i32(err_temp_off))
			// Zero check from the saved error value.
			ok_label := new_label(p)
			err_kind := types.kind_of(tt, err_type)
			if err_kind == .Union {
				emit_load_union_tag(e, tt, err_type, .RAX, .RBP, -i32(err_temp_off))
			} else if is_aggregate_type(p, err_type) {
				// String/slice: error is nil iff both header words are zero.
				mov_r64_m64(e, .RAX, .RBP, -i32(err_temp_off))
				mov_r64_m64(e, .RCX, .RAX, 0)
				mov_r64_m64(e, .RAX, .RAX, 8)
				or_r64_r64(e, .RAX, .RCX)
			} else {
				emit_load_value_from_rbp(p, err_type, -i32(err_temp_off))
			}
			test_r64_r64(e, .RAX, .RAX)
			if err_kind == .Bool {
				// Bool "errors" are inverted: true means ok/continue, false returns.
				emit_jcc(p, .NE, ok_label)
			} else {
				emit_jcc(p, .E, ok_label)
			}
			if expr.kind == .Or_Return {
				emit_or_return_error(p, err_type, expr.or_index, err_temp_off)
			} else if expr.kind == .Or_Break {
				assert(len(p.loops) > 0)
				t_idx := -1
				if expr.label != "" {
					for ti_c := len(p.loops) - 1; ti_c >= 0; ti_c -= 1 {
						if p.loops[ti_c].label == expr.label { t_idx = ti_c; break }
					}
				} else {
					// Like `break`: skip labeled if/block targets.
					for ti_c := len(p.loops) - 1; ti_c >= 0; ti_c -= 1 {
						if p.loops[ti_c].unlabeled_break { t_idx = ti_c; break }
					}
				}
				assert(t_idx >= 0)
				target := p.loops[t_idx]
				emit_defers_above(p, target.defer_mark, expr.pos)
				emit_jmp(p, target.break_label)
			} else {
				idx := len(p.loops) - 1
				if expr.label != "" {
					for ti_c2 := len(p.loops) - 1; ti_c2 >= 0; ti_c2 -= 1 {
						if !p.loops[ti_c2].is_switch && p.loops[ti_c2].label == expr.label { idx = ti_c2; break }
					}
				} else {
					for idx >= 0 && p.loops[idx].is_switch {
						idx -= 1
					}
				}
				assert(idx >= 0)
				target := p.loops[idx]
				emit_defers_above(p, target.defer_mark, expr.pos)
				emit_jmp(p, target.continue_label)
			}
			bind_label(p, ok_label)
			if nret > 1 {
				first_type := call_return_type_at(p, left_call, 0)
				cursor := 0
				first_slot := return_slot_offset(tt, first_type, &cursor)
				if is_aggregate_type(p, expr.type) {
					lea_r64_m64(e, .RAX, .RBP, -i32(res_off) + i32(first_slot))
				} else {
					emit_load_value_from_rbp(p, first_type, -i32(res_off) + i32(first_slot))
				}
			}
		}

			}
	case .Soa_Zip:
		emit_soa_zip(p, expr)

	case .Or_Else:
		{
			tt := &p.m.program.types
			left_call := expr.left
			nret := 1
			if left_call.kind == .Append {
				nret = 2
			} else if left_call.kind == .Make && left_call.or_index == 1 {
				nret = 2
			} else if left_call.kind == .New_Alloc {
				nret = 2
			} else if left_call.kind == .Overflow_Op {
				nret = 2
			} else if left_call.kind == .Type_Assert {
				nret = 1 + left_call.or_index
			} else if left_call.kind == .Address_Of && left_call.or_index == 1 {
				nret = 2
			} else if left_call.kind == .Atomic && left_call.or_index == 6 {
				nret = 2
			} else if left_call.kind == .Index && left_call.left != nil && types.kind_of(tt, left_call.left.type) == .Map {
				nret = 2
			} else if left_call.callee >= 0 {
				nret = len(p.m.program.procs[left_call.callee].returns)
			} else {
				nret = len(types.proc_data(tt, left_call.left.type).returns)
			}
			err_type := call_return_type_at(p, left_call, nret - 1)
			err_temp_off := alloc_temp(p, types.size_of(tt, err_type))
			res_off := emit_multi_call_or_assert(p, left_call)
			cursor := 0
			err_slot_off := 0
			for i in 0 ..< nret {
				slot := return_slot_offset(tt, call_return_type_at(p, left_call, i), &cursor)
				if i == nret - 1 {
					err_slot_off = slot
				}
			}
			emit_load_value_from_rbp(p, err_type, -i32(res_off) + i32(err_slot_off))
			emit_store_value_at_rbp(p, err_type, -i32(err_temp_off))
			success_label := new_label(p)
			end_label := new_label(p)
			err_kind := types.kind_of(tt, err_type)
			if err_kind == .Union {
				emit_load_union_tag(e, tt, err_type, .RAX, .RBP, -i32(err_temp_off))
			} else if is_aggregate_type(p, err_type) {
				mov_r64_m64(e, .RAX, .RBP, -i32(err_temp_off))
				mov_r64_m64(e, .RCX, .RAX, 0)
				mov_r64_m64(e, .RAX, .RAX, 8)
				or_r64_r64(e, .RAX, .RCX)
			} else {
				emit_load_value_from_rbp(p, err_type, -i32(err_temp_off))
			}
			test_r64_r64(e, .RAX, .RAX)
			if err_kind == .Bool {
				emit_jcc(p, .NE, success_label)
			} else {
				emit_jcc(p, .E, success_label)
			}
			emit_expr(p, expr.right)
			emit_jmp(p, end_label)
			bind_label(p, success_label)
			first_type := call_return_type_at(p, left_call, 0)
			cursor2 := 0
			first_slot := return_slot_offset(tt, first_type, &cursor2)
			if is_aggregate_type(p, expr.type) {
				lea_r64_m64(e, .RAX, .RBP, -i32(res_off) + i32(first_slot))
			} else {
				emit_load_value_from_rbp(p, first_type, -i32(res_off) + i32(first_slot))
			}
			bind_label(p, end_label)
		}

	case .Type_Of:
		emit_expr(p, expr.left)
		if types.kind_of(&p.m.program.types, expr.left.type) == .Union {
			emit_load_union_tag(e, &p.m.program.types, expr.left.type, .RAX, .RAX, 0)
		} else {
			mov_r64_m64(e, .RAX, .RAX, 8)
		}

	case .Type_Assert:
		emit_expr(p, expr.left)
		push_rax(p)
		is_union_ta := types.kind_of(&p.m.program.types, expr.left.type) == .Union
		deref_ta := false
		if is_union_ta {
			emit_load_union_tag(e, &p.m.program.types, expr.left.type, .RCX, .RAX, 0)
			tag_ta, dr_ta := union_assert_variant(&p.m.program.types, expr.left.type, expr.type)
			deref_ta = dr_ta
			mov_r64_imm64(e, .RAX, tag_ta)
		} else {
			mov_r64_m64(e, .RCX, .RAX, 8)
			mov_r64_imm64(e, .RAX, u64(expr.type))
		}
		cmp_r64_r64(e, .RCX, .RAX)
		pop_reg(p, .RAX)
		ok_label := new_label(p)
		emit_jcc(p, .E, ok_label)
		emit_abort_with_message(p, transmute([]u8)string("odinc: type assertion failed\n"))
		bind_label(p, ok_label)
		if !is_union_ta {
			mov_r64_m64(e, .RAX, .RAX, 0)
		}
		if deref_ta {
			mov_r64_m64(e, .RAX, .RAX, 0)
		}
		emit_load_at_rax(p, expr.type)

	case .Proc_Value:
		if expr.callee == -3 {
			// type_hasher_proc(T) sentinel: address of the generated
			// per-type hasher helper, patched after proc emission.
			off_thp := lea_rax_rip(e)
			append(&p.m.hasher_value_fixups, Hasher_Fixup{disp_offset = off_thp, tid = types.ID(expr.or_index)})
			break
		}
		if expr.callee < 0 {
			xor_r32_r32(e, .RAX, .RAX)
			break
		}
		callee_p := &p.m.program.procs[expr.callee]
		if callee_p.is_foreign && !is_stub_runtime_foreign(callee_p) {
			symbol := callee_p.foreign_link_name
			if symbol == "" {
				symbol = callee_p.name
			}
			symbol = foreign_symbol_name(symbol)
			off := lea_rax_rip(e)
			append(&p.m.relocations, elf.Relocation{
				offset = u64(off), kind = .PLT32, target = .Symbol, symbol = symbol, addend = -4,
			})
		} else {
			off := lea_rax_rip(e)
			append(&p.m.proc_value_fixups, Call_Fixup{disp_offset = off, callee = expr.callee})
		}

	case .String_Literal:
		is_cstr_lit := types.kind_of(&p.m.program.types, expr.type) == .CString
		if !is_cstr_lit && len(expr.string_bytes) == 0 {
			temp_zero := alloc_temp(p, 16)
			emit_zero_bytes_at_rbp(p, -i32(temp_zero), 16)
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_zero))
			break
		}
		str_off := rodata_string(p.m, expr.string_bytes)
		if is_cstr_lit {
			disp_off := lea_rax_rip(e)
			append(&p.m.relocations, elf.Relocation{
				offset = u64(disp_off),
				kind = .PC32,
				target = .Rodata,
				addend = i64(str_off) - 4,
			})
		} else {
			// string value: {data pointer, length} in a frame temp.
			temp_off := alloc_temp(p, 16)
			lea_off := lea_rax_rip(e)
			append(&p.m.relocations, elf.Relocation{
				offset = u64(lea_off),
				kind = .PC32,
				target = .Rodata,
				addend = i64(str_off) - 4,
			})
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
			mov_m64_r64(e, .RCX, 0, .RAX)
			lit_len_val := len(expr.string_bytes)
			if types.info_of(&p.m.program.types, expr.type).string_encoding == 1 {
				lit_len_val /= 2
			}
			mov_r64_imm64(e, .RAX, u64(lit_len_val))
			mov_m64_r64(e, .RCX, 8, .RAX)
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		}

	case .Frame_Temp:
		emit_load_value_from_rbp(p, expr.type, -i32(expr.int_value))

	case .Local:
		local_kind := types.kind_of(&p.m.program.types, expr.type)
		if is_aggregate_type(p, expr.type) {
			lea_r64_m64(e, .RAX, .RBP, local_disp_of(p, expr.local))
		} else if local_kind == .I128 || local_kind == .U128 {
			ldisp := local_disp_of(p, expr.local)
			mov_r64_m64(e, .RAX, .RBP, ldisp)
			mov_r64_m64(e, .RDX, .RBP, ldisp + 8)
			emit_endian_mem_swap(p, expr.type)
		} else if local_kind == .Bit_Set {
			emit_load_bitset_from_mem(p, expr.type, .RBP, local_disp_of(p, expr.local))
		} else if is_int_scalar_kind(local_kind) {
			emit_load_int_from_mem(e, local_kind, .RBP, local_disp_of(p, expr.local))
			emit_endian_mem_swap(p, expr.type)
		} else if is_float_kind(local_kind) {
			emit_load_typed_float(p, expr.type, .RBP, local_disp_of(p, expr.local))
		} else {
			mov_r64_m64(e, .RAX, .RBP, local_disp_of(p, expr.local))
		}

	case .Global:
		global_kind := types.kind_of(&p.m.program.types, expr.type)
		if global_kind == .I128 || global_kind == .U128 {
			emit_global_addr_to_rax(p, expr.global)
			mov_r64_r64(e, .RCX, .RAX)
			mov_r64_m64(e, .RAX, .RCX, 0)
			mov_r64_m64(e, .RDX, .RCX, 8)
			emit_endian_mem_swap(p, expr.type)
			break
		}
		needs_address_load := is_aggregate_type(p, expr.type) || is_float_kind(global_kind) || global_kind == .Bit_Set ||
			(is_int_scalar_kind(global_kind) && int_scalar_size(global_kind) < 8) ||
			((is_int_scalar_kind(global_kind) || is_float_kind(global_kind)) && types.info_of(&p.m.program.types, expr.type).endian == 2)
		if needs_address_load {
			emit_global_addr_to_rax(p, expr.global)
			if global_kind == .Bit_Set {
				emit_load_bitset_from_mem(p, expr.type, .RAX, 0)
			} else if is_int_scalar_kind(global_kind) {
				emit_load_int_from_mem(e, global_kind, .RAX, 0)
				emit_endian_mem_swap(p, expr.type)
			} else if is_float_kind(global_kind) {
				emit_load_typed_float(p, expr.type, .RAX, 0)
			}
		} else if p.m.program.globals[expr.global].is_foreign {
			emit_global_addr_to_rax(p, expr.global)
			mov_r64_m64(e, .RAX, .RAX, 0)
		} else if p.m.program.globals[expr.global].is_thread_local {
			emit_tls_addr(p, expr.global)
			mov_r64_m64(e, .RAX, .RAX, 0)
		} else {
			off := mov_r64_rip_m64(e, .RAX)
			append(&p.m.relocations, elf.Relocation{
				offset = u64(off), kind = .PC32, target = global_section(p.m, expr.global),
				addend = i64(p.m.global_offsets[expr.global]) - 4,
			})
		}

	case .Address_Of:
		if expr.left != nil && expr.left.kind == .Type_Assert {
			emit_type_assert_addr(p, expr.left)
		} else {
			emit_lvalue_addr(p, expr.left)
		}

	case .Deref:
		if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Soa_Pointer {
			soa_id_d := types.info_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)).elem
			emit_expr(p, expr.left)
			base_slot_d := alloc_temp(p, 8)
			idx_slot_d := alloc_temp(p, 8)
			mov_r64_m64(e, .RCX, .RAX, 0)
			mov_m64_r64(e, .RBP, -i32(base_slot_d), .RCX)
			mov_r64_m64(e, .RCX, .RAX, 8)
			mov_m64_r64(e, .RBP, -i32(idx_slot_d), .RCX)
			emit_soa_gather_slots(p, base_slot_d, idx_slot_d, soa_id_d)
		} else {
			emit_expr(p, expr.left)
		}
		emit_load_at_rax(p, expr.type)

	case .Len:
		if disp, ok := simple_frame_local(p, expr.left); ok {
			len_kind := types.kind_of(&p.m.program.types, expr.left.type)
			if len_kind == .String || len_kind == .Slice || (len_kind == .Dynamic && !types.info_of(&p.m.program.types, expr.left.type).is_fixed_cap) {
				mov_r64_m64(e, .RAX, .RBP, disp + 8)
				break
			}
		}
		emit_expr(p, expr.left)
		if types.kind_of(&p.m.program.types, expr.left.type) == .CString {
			// Runtime strlen: count bytes (or u16 units for cstring16) until NUL.
			is_u16_len := types.info_of(&p.m.program.types, expr.left.type).string_encoding == 1
			done_label := new_label(p)
			loop_label := new_label(p)
			xor_r32_r32(e, .RCX, .RCX)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, done_label)
			bind_label(p, loop_label)
			if is_u16_len {
				movzx_r64_m16(e, .RDX, .RAX, 0)
			} else {
				movzx_r32_m8(e, .RDX, .RAX, 0)
			}
			test_r64_r64(e, .RDX, .RDX)
			emit_jcc(p, .E, done_label)
			add_r64_imm32(e, .RAX, 2 if is_u16_len else 1)
			add_r64_imm32(e, .RCX, 1)
			emit_jmp(p, loop_label)
			bind_label(p, done_label)
			mov_r64_r64(e, .RAX, .RCX)
		} else if types.kind_of(&p.m.program.types, expr.left.type) == .Map {
			mov_r64_m64(e, .RAX, .RAX, 8)
		} else if types.kind_of(&p.m.program.types, expr.left.type) == .Dynamic && types.info_of(&p.m.program.types, expr.left.type).is_fixed_cap {
			mov_r64_m64(e, .RAX, .RAX, i32(types.fixed_cap_len_offset(&p.m.program.types, types.elem_of(&p.m.program.types, expr.left.type), types.info_of(&p.m.program.types, expr.left.type).array_len)))
		} else if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Soa {
			soa_info_ln := types.info_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type))
			if soa_info_ln.soa_kind == 4 {
				mov_r64_m64(e, .RAX, .RAX, i32(types.size_of(&p.m.program.types, expr.left.type) - 8))
			} else {
				mov_r64_m64(e, .RAX, .RAX, i32(types.soa_len_offset(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type))))
			}
		} else {
			mov_r64_m64(e, .RAX, .RAX, 8)
		}

	case .To_CString:
		emit_expr(p, expr.left)
		if types.info_of(&p.m.program.types, expr.left.type).string_encoding != types.info_of(&p.m.program.types, expr.type).string_encoding {
			emit_string_transcode(p, expr)
			break
		}
		if types.kind_of(&p.m.program.types, expr.left.type) == .String {
			mov_r64_m64(e, .RAX, .RAX, 0)
		}

	case .Slice_Expr:
		emit_slice_expr(p, expr)

	case .Field, .Index:
		if expr.kind == .Field && expr.is_soa_column {
			emit_soa_column_view(p, expr)
			break
		}
		if expr.kind == .Field && expr.bit_width > 0 {
			emit_bit_field_load(p, expr)
			break
		}
		if expr.kind == .Index && is_map_expr_type(&p.m.program.types, expr.left.type) {
			if expr.or_index == 1 {
				emit_map_index_found(p, expr)
			} else {
				emit_map_index_value(p, expr)
				emit_load_at_rax(p, expr.type)
			}
			break
		}
		emit_lvalue_addr(p, expr)
		emit_load_at_rax(p, expr.type)

	case .Set_Literal:
		{
			{
				sk_sl := types.kind_of(&p.m.program.types, expr.type)
				if sk_sl == .Slice || sk_sl == .String || sk_sl == .Dynamic || sk_sl == .Array || sk_sl == .Matrix || sk_sl == .Struct || sk_sl == .Simd || sk_sl == .Map || sk_sl == .Union || sk_sl == .Any || sk_sl == .Context {
					temp_off_sl := alloc_temp(p, types.size_of(&p.m.program.types, expr.type))
					emit_zero_bytes_at_rbp(p, -i32(temp_off_sl), types.size_of(&p.m.program.types, expr.type))
					lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_sl))
					break
				}
			}
			if types.kind_of(&p.m.program.types, expr.type) == .Dynamic {
				temp_off_dyn := alloc_temp(p, types.size_of(&p.m.program.types, expr.type))
				emit_zero_bytes_at_rbp(p, -i32(temp_off_dyn), types.size_of(&p.m.program.types, expr.type))
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_dyn))
				break
			}
			is_bs_sl := types.kind_of(&p.m.program.types, expr.type) == .Bit_Set
			is_bs128_sl := is_bs_sl && bitset_is_pair(&p.m.program.types, expr.type)
			// A 128-bit value travels as the RAX:RDX pair: a two-word bit set,
			// or an i128/u128 integer. The zero literal must materialize BOTH
			// words - leaving RDX stale stores garbage in the high half.
			is_int128_sl := types.kind_of(&p.m.program.types, expr.type) == .I128 || types.kind_of(&p.m.program.types, expr.type) == .U128
			is_pair_sl := is_bs128_sl || is_int128_sl
			bs_sz_sl := types.size_of(&p.m.program.types, expr.type)
			if is_bs_sl && bs_sz_sl > 16 {
				// Set with an array backing wider than two words: build the
				// whole value in a temp and test each member's bit in place.
				temp_off_w := alloc_temp(p, bs_sz_sl)
				emit_zero_bytes_at_rbp(p, -i32(temp_off_w), bs_sz_sl)
				lower_w := types.info_of(&p.m.program.types, expr.type).bitset_lower
				for arg in expr.args {
					emit_expr(p, arg)
					if lower_w > 0 {
						sub_r64_imm32(e, .RAX, u32(lower_w))
					} else if lower_w < 0 {
						add_r64_imm32(e, .RAX, u32(-lower_w))
					}
					skip_w := new_label(p)
					cmp_r64_imm32(e, .RAX, u32(bs_sz_sl * 8))
					emit_jcc(p, .AE, skip_w)
					lea_r64_m64(e, .RDX, .RBP, -i32(temp_off_w))
					mov_r64_r64(e, .RCX, .RAX)
					shr_r64_imm8(e, .RCX, 3)
					emit_bitset_be_byte_index(p, expr.type, .RCX)
					add_r64_r64(e, .RDX, .RCX)
					movzx_r64_m8(e, .R8, .RDX, 0)
					mov_r64_r64(e, .RCX, .RAX)
					and_r64_imm32(e, .RCX, 7)
					mov_r64_imm64(e, .R9, 1)
					shl_r64_cl(e, .R9)
					or_r64_r64(e, .R8, .R9)
					mov_m8_r64(e, .RDX, 0, .R8)
					bind_label(p, skip_w)
				}
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_w))
				break
			}
			temp_off := alloc_temp(p, 16 if is_pair_sl else 8)
			xor_r32_r32(e, .RAX, .RAX)
			mov_m64_r64(e, .RBP, -i32(temp_off), .RAX)
			if is_pair_sl {
				mov_m64_r64(e, .RBP, -i32(temp_off) + 8, .RAX)
			}
			lower_sl: i64 = 0
			if is_bs_sl {
				lower_sl = types.info_of(&p.m.program.types, expr.type).bitset_lower
			}
			for arg in expr.args {
				emit_expr(p, arg)
				if lower_sl > 0 {
					sub_r64_imm32(e, .RAX, u32(lower_sl))
				} else if lower_sl < 0 {
					add_r64_imm32(e, .RAX, u32(-lower_sl))
				}
				if is_bs128_sl {
					hi_bit_l := new_label(p)
					done_bit_l := new_label(p)
					cmp_r64_imm32(e, .RAX, 64)
					emit_jcc(p, .AE, hi_bit_l)
					mov_r64_r64(e, .RCX, .RAX)
					mov_r64_m64(e, .RAX, .RBP, -i32(temp_off))
					mov_r64_imm64(e, .RDX, 1)
					shl_r64_cl(e, .RDX)
					or_r64_r64(e, .RAX, .RDX)
					mov_m64_r64(e, .RBP, -i32(temp_off), .RAX)
					emit_jmp(p, done_bit_l)
					bind_label(p, hi_bit_l)
					sub_r64_imm32(e, .RAX, 64)
					mov_r64_r64(e, .RCX, .RAX)
					mov_r64_m64(e, .RAX, .RBP, -i32(temp_off) + 8)
					mov_r64_imm64(e, .RDX, 1)
					shl_r64_cl(e, .RDX)
					or_r64_r64(e, .RAX, .RDX)
					mov_m64_r64(e, .RBP, -i32(temp_off) + 8, .RAX)
					bind_label(p, done_bit_l)
					continue
				}
				mov_r64_r64(e, .RCX, .RAX)
				mov_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				mov_r64_imm64(e, .RDX, 1)
				shl_r64_cl(e, .RDX)
				or_r64_r64(e, .RAX, .RDX)
				mov_m64_r64(e, .RBP, -i32(temp_off), .RAX)
			}
			mov_r64_m64(e, .RAX, .RBP, -i32(temp_off))
			if is_pair_sl {
				mov_r64_m64(e, .RDX, .RBP, -i32(temp_off) + 8)
			}
			if is_bs_sl {
				emit_mask_bits(p, expr.type)
			}
		}

	case .Cap:
		emit_expr(p, expr.left)
		if types.kind_of(&p.m.program.types, expr.left.type) == .Map {
			done_cap := new_label(p)
			xor_r32_r32(e, .RDX, .RDX)
			mov_r64_m64(e, .RAX, .RAX, 0)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, done_cap)
			mov_r64_r64(e, .RCX, .RAX)
			and_r64_imm32(e, .RCX, 63)
			mov_r64_imm64(e, .RDX, 1)
			shl_r64_cl(e, .RDX)
			bind_label(p, done_cap)
			mov_r64_r64(e, .RAX, .RDX)
		} else if types.kind_of(&p.m.program.types, expr.left.type) == .Dynamic && types.info_of(&p.m.program.types, expr.left.type).is_fixed_cap {
			mov_r64_imm64(e, .RAX, u64(types.info_of(&p.m.program.types, expr.left.type).array_len))
		} else if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Soa {
			mov_r64_m64(e, .RAX, .RAX, i32(types.soa_cap_offset(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type))))
		} else {
			mov_r64_m64(e, .RAX, .RAX, 16)
		}

	case .Clear:
		if expr.or_index == 1 {
			emit_map_delete_key(p, expr)
			break
		}
		if types.kind_of(&p.m.program.types, expr.left.type) == .Map {
			emit_map_clear(p, expr.left)
			break
		}
		emit_lvalue_addr(p, expr.left)
		mov_r64_r64(e, .RCX, .RAX)
		// The runtime clear_* procedures nil-check their array pointer
		// (a missing map key's &m[k] is nil): clearing nil is a no-op.
		clear_nil_l := new_label(p)
		test_r64_r64(e, .RCX, .RCX)
		emit_jcc(p, .E, clear_nil_l)
		xor_r32_r32(e, .RAX, .RAX)
		if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Soa {
			soa_id_cl := strip_distinct_mat(&p.m.program.types, expr.left.type)
			cl_off: i32 = i32(types.soa_len_offset(&p.m.program.types, soa_id_cl))
			if types.info_of(&p.m.program.types, soa_id_cl).soa_kind == 4 {
				cl_off = i32(types.size_of(&p.m.program.types, soa_id_cl) - 8)
			}
			mov_m64_r64(e, .RCX, cl_off, .RAX)
		} else if types.kind_of(&p.m.program.types, expr.left.type) == .Dynamic && types.info_of(&p.m.program.types, expr.left.type).is_fixed_cap {
			mov_m64_r64(e, .RCX, i32(types.fixed_cap_len_offset(&p.m.program.types, types.elem_of(&p.m.program.types, expr.left.type), types.info_of(&p.m.program.types, expr.left.type).array_len)), .RAX)
		} else {
			mov_m64_r64(e, .RCX, 8, .RAX)
		}
		bind_label(p, clear_nil_l)

	case .Pop:
		if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Soa {
			soa_id_pop := strip_distinct_mat(&p.m.program.types, expr.left.type)
			soa_info_pop := types.info_of(&p.m.program.types, soa_id_pop)
			len_node_pop := new(checked.Expr)
			len_node_pop.kind = .Len
			len_node_pop.type = types.INT
			len_node_pop.pos = expr.pos
			len_node_pop.left = expr.left
			one_node := new(checked.Expr)
			one_node.kind = .Int_Literal
			one_node.type = types.INT
			one_node.pos = expr.pos
			one_node.int_value = 1
			idx_node_pop := new(checked.Expr)
			idx_node_pop.kind = .Binary
			idx_node_pop.binary_op = .Sub
			idx_node_pop.type = types.INT
			idx_node_pop.pos = expr.pos
			idx_node_pop.left = len_node_pop
			idx_node_pop.right = one_node
			syn_pop := new(checked.Expr)
			syn_pop.kind = .Index
			syn_pop.pos = expr.pos
			syn_pop.left = expr.left
			syn_pop.right = idx_node_pop
			syn_pop.type = soa_info_pop.elem
			emit_soa_gather(p, syn_pop)
			push_rax(p)
			emit_lvalue_addr(p, expr.left)
			len_off_pop_s: i32 = i32(types.soa_len_offset(&p.m.program.types, soa_id_pop))
			if soa_info_pop.soa_kind == 4 {
				len_off_pop_s = i32(types.size_of(&p.m.program.types, soa_id_pop) - 8)
			}
			mov_r64_m64(e, .RCX, .RAX, len_off_pop_s)
			sub_r64_imm32(e, .RCX, 1)
			mov_m64_r64(e, .RAX, len_off_pop_s, .RCX)
			pop_reg(p, .RAX)
			emit_load_at_rax(p, soa_info_pop.elem)
			break
		}
		{
			elem_type := types.elem_of(&p.m.program.types, expr.left.type)
			elem_size := types.size_of(&p.m.program.types, elem_type)
			emit_lvalue_addr(p, expr.left)
			len_off_pop: i32 = 8
			is_fixed_pop := types.kind_of(&p.m.program.types, expr.left.type) == .Dynamic && types.info_of(&p.m.program.types, expr.left.type).is_fixed_cap
			if is_fixed_pop {
				len_off_pop = i32(types.fixed_cap_len_offset(&p.m.program.types, elem_type, types.info_of(&p.m.program.types, expr.left.type).array_len))
			}
			mov_r64_m64(e, .RDX, .RAX, len_off_pop)
			sub_r64_imm32(e, .RDX, 1)
			mov_m64_r64(e, .RAX, len_off_pop, .RDX)
			if !is_fixed_pop {
				mov_r64_m64(e, .RAX, .RAX, 0)
			}
			emit_scale_reg(p, .RDX, elem_size)
			add_r64_r64(e, .RAX, .RDX)
			emit_load_at_rax(p, elem_type)
		}

	case .Append:
		emit_append_expr(p, expr)

	case .Reserve_Soa:
		{
			err_t_r := emit_soa_reserve(p, expr)
			emit_load_value_from_rbp(p, expr.type, -i32(err_t_r))
		}

	case .Make:
		_ = emit_make_expr(p, expr)

	case .Dynamic_Literal:
		emit_dynamic_literal(p, expr)

	case .New_Alloc:
		_ = emit_new_expr(p, expr)

	case .Free:
		emit_free_expr(p, expr)

	case .Caller_Location:
		emit_caller_location_expr(p, expr)

	case .Min_Max:
		emit_min_max_expr(p, expr)

	case .Range_Expr:
		unreachable()

	case .Variadic_Pack:
		emit_variadic_pack(p, expr)

	case .Spread:
		emit_spread_expr(p, expr)

	case .Ternary:
	{
		is_agg := is_aggregate_type(p, expr.type)
		result_off := 0
		if is_agg {
			result_off = alloc_temp(p, types.size_of(&p.m.program.types, expr.type))
		}
		else_label := new_label(p)
		end_label := new_label(p)
		emit_cond_branch(p, expr.left, else_label, false)
		emit_expr(p, expr.right)
		if is_agg {
			emit_copy_bytes_to(e, types.size_of(&p.m.program.types, expr.type), .RBP, -i32(result_off))
		}
		emit_jmp(p, end_label)
		bind_label(p, else_label)
		emit_expr(p, expr.low)
		if is_agg {
			emit_copy_bytes_to(e, types.size_of(&p.m.program.types, expr.type), .RBP, -i32(result_off))
		}
		bind_label(p, end_label)
		if is_agg {
			lea_r64_m64(e, .RAX, .RBP, -i32(result_off))
		}
	}

	case .Swizzle, .Shuffle:
		emit_swizzle_expr(p, expr)

		case .Raw_Data:
		emit_expr(p, expr.left)
		{
			ak := types.kind_of(&p.m.program.types, expr.left.type)
			if ak == .Slice || ak == .String || ak == .Dynamic {
				mov_r64_m64(e, .RAX, .RAX, 0)
			}
		}

	case .Syscall:
		{
			emit_expr(p, expr.left)
			push_rax(p)
			for a in expr.args {
				emit_expr(p, a)
				push_rax(p)
			}
			arg_regs := [6]Reg{.RDI, .RSI, .RDX, .R10, .R8, .R9}
			nargs := len(expr.args)
			for ri := nargs - 1; ri >= 0; ri -= 1 {
				pop_reg(p, arg_regs[ri])
			}
			pop_reg(p, .RAX)
			for ri := nargs; ri < 6; ri += 1 {
				xor_r32_r32(e, arg_regs[ri], arg_regs[ri])
			}
			peep_kill_pair(e, .RCX, .R11)
			append(&e.code, 0x0F, 0x05)
		}

	case .Type_Info_Of:
		{
			tt := &p.m.program.types
			if expr.dyn_ti {
				emit_expr(p, expr.left)
				mov_r64_r64(e, .RCX, .RAX)
				disp_off := lea_rax_rip(e)
				append(&p.m.relocations, elf.Relocation{
					offset = u64(disp_off), kind = .PC32, target = .Data, addend = -4,
				})
				append(&p.m.ti_table_relocs, len(p.m.relocations) - 1)
				// The table is dense over type ids, but a runtime typeid may be
				// out of range (or name a type without info): fall back to
				// type_table[0] like the reference's __type_info_of instead of
				// reading out of bounds.
				mov_r64_r64(e, .RDX, .RAX) // table base
				mov_r64_m64(e, .R8, .RDX, 8) // table length
				cmp_r64_r64(e, .RCX, .R8)
				invalid_l := new_label(p)
				done_l := new_label(p)
				emit_jcc(p, .AE, invalid_l)
				mov_r64_r64(e, .R9, .RCX)
				shl_r64_imm8(e, .R9, 3)
				add_r64_r64(e, .R9, .RDX)
				mov_r64_m64(e, .RAX, .R9, 0)
				test_r64_r64(e, .RAX, .RAX)
				emit_jcc(p, .NE, done_l)
				bind_label(p, invalid_l)
				mov_r64_m64(e, .RAX, .RDX, 0)
				bind_label(p, done_l)
				if expr.or_index == 1 {
					ti_struct_b := types.find_by_suffix(tt, "$Type_Info")
					named_b := types.find_by_suffix(tt, "$Type_Info_Named")
					if ti_struct_b != types.INVALID && named_b != types.INVALID {
						variant_off_b := ti_field_off(tt, ti_struct_b, "variant")
						base_off_b := ti_field_off(tt, named_b, "base")
						union_b := types.INVALID
						for f_b in types.struct_data(tt, ti_struct_b).fields {
							if f_b.name == "variant" {
								union_b = f_b.type
								break
							}
						}
						if variant_off_b >= 0 && base_off_b >= 0 && union_b != types.INVALID && types.kind_of(tt, union_b) == .Union {
							ud_b := types.union_data(tt, union_b)
							named_tag_b: u64 = 0
							for v_b in ud_b.variants {
								cand_b := v_b
								if types.kind_of(tt, cand_b) == .Pointer {
									cand_b = types.elem_of(tt, cand_b)
								}
								if cand_b == named_b {
									if tv_b, tok_b := types.union_tag_for_variant(tt, union_b, v_b); tok_b {
										named_tag_b = tv_b
									}
									break
								}
							}
							loop_top_b := new_label(p)
							loop_end_b := new_label(p)
							bind_label(p, loop_top_b)
							emit_load_union_tag(e, tt, union_b, .RCX, .RAX, i32(variant_off_b))
							mov_r64_imm64(e, .RDX, named_tag_b)
							cmp_r64_r64(e, .RCX, .RDX)
							emit_jcc(p, .NE, loop_end_b)
							mov_r64_m64(e, .RAX, .RAX, i32(base_off_b))
							emit_jmp(p, loop_top_b)
							bind_label(p, loop_end_b)
						}
					}
				}
			} else {
				disp_off := lea_rax_rip(e)
				append(&p.m.relocations, elf.Relocation{
					offset = u64(disp_off), kind = .PC32, target = .Data, addend = -4,
				})
				append(&p.m.ti_fixups, Ti_Fixup{reloc_index = len(p.m.relocations) - 1, tid = types.ID(expr.int_value)})
			}
		}

	case .Simd_Extract:
		{
			tt := &p.m.program.types
			info := types.info_of(tt, expr.left.type)
			elem_size := types.size_of(tt, info.elem)
			if expr.or_index == 2 {
				base_off := alloc_temp(p, 8)
				emit_expr(p, expr.left)
				mov_m64_r64(e, .RBP, -i32(base_off), .RAX)
				emit_expr(p, expr.right)
				emit_scale_reg(p, .RAX, elem_size)
				mov_r64_m64(e, .RCX, .RBP, -i32(base_off))
				add_r64_r64(e, .RAX, .RCX)
				emit_load_at_rax(p, info.elem)
			} else {
				emit_expr(p, expr.left)
				mov_r64_r64(e, .R11, .RAX)
				res_size := types.size_of(tt, expr.type)
				words := (res_size + 7) / 8
				bitpos := u64(elem_size * 8 - 1) if expr.or_index == 0 else 0
				if words <= 2 {
					// Lane bit li lands in bit li%64 of word li/64: keep the
					// two words in R10 (low) and R9 (high). Lane bits past the
					// storage are not representable and drop out.
					xor_r32_r32(e, .R10, .R10)
					xor_r32_r32(e, .R9, .R9)
					for li := info.array_len - 1; li >= 0; li -= 1 {
						if li >= words * 64 { continue }
						simd_lane_load_bits(e, elem_size, .RAX, .R11, i32(li * elem_size))
						if bitpos > 0 {
							shr_r64_imm8(e, .RAX, u8(bitpos))
						}
						and_r64_imm32(e, .RAX, 1)
						if bi := li % 64; bi > 0 {
							shl_r64_imm8(e, .RAX, u8(bi))
						}
						if li < 64 {
							or_r64_r64(e, .R10, .RAX)
						} else {
							or_r64_r64(e, .R9, .RAX)
						}
					}
					mov_r64_r64(e, .RAX, .R10)
					mov_r64_r64(e, .RDX, .R9)
				} else {
					// More than two words: the set is a memory object, built
					// in a temp whose address is the result.
					res_off := alloc_temp(p, res_size)
					emit_zero_bytes_at_rbp(p, -i32(res_off), res_size)
					for li := info.array_len - 1; li >= 0; li -= 1 {
						if li >= words * 64 { continue }
						simd_lane_load_bits(e, elem_size, .RAX, .R11, i32(li * elem_size))
						if bitpos > 0 {
							shr_r64_imm8(e, .RAX, u8(bitpos))
						}
						and_r64_imm32(e, .RAX, 1)
						if bi := li % 64; bi > 0 {
							shl_r64_imm8(e, .RAX, u8(bi))
						}
						word_disp := -i32(res_off) + i32((li / 64) * 8)
						mov_r64_m64(e, .RCX, .RBP, word_disp)
						or_r64_r64(e, .RCX, .RAX)
						mov_m64_r64(e, .RBP, word_disp, .RCX)
					}
					lea_r64_m64(e, .RAX, .RBP, -i32(res_off))
				}
			}
		}

	case .Simd_Replace:
		{
			tt := &p.m.program.types
			info := types.info_of(tt, expr.left.type)
			elem_type := info.elem
			elem_size := types.size_of(tt, elem_type)
			size := types.size_of(tt, expr.type)
			out_off := alloc_temp(p, size)
			emit_expr(p, expr.left)
			lea_r64_m64(e, .RCX, .RBP, -i32(out_off))
			emit_copy_bytes(e, size)
			idx_off := alloc_temp(p, 8)
			emit_expr(p, expr.right)
			mov_m64_r64(e, .RBP, -i32(idx_off), .RAX)
			elem_off := alloc_temp(p, elem_size)
			emit_expr(p, expr.args[0])
			emit_store_value_at_rbp(p, elem_type, -i32(elem_off))
			dest_slot := alloc_temp(p, 8)
			mov_r64_m64(e, .RAX, .RBP, -i32(idx_off))
			emit_scale_reg(p, .RAX, elem_size)
			lea_r64_m64(e, .RCX, .RBP, -i32(out_off))
			add_r64_r64(e, .RCX, .RAX)
			mov_m64_r64(e, .RBP, -i32(dest_slot), .RCX)
			emit_load_value_from_rbp(p, elem_type, -i32(elem_off))
			emit_store_value_via_ptr_slot(p, elem_type, -i32(dest_slot), 0)
			lea_r64_m64(e, .RAX, .RBP, -i32(out_off))
		}

	case .Simd_Indices:
		{
			tt := &p.m.program.types
			tid := types.ID(expr.int_value)
			info := types.info_of(tt, tid)
			elem_size := types.size_of(tt, info.elem)
			temp_off := alloc_temp(p, types.size_of(tt, tid))
			lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
			ek := types.kind_of(tt, info.elem)
			for li in 0 ..< info.array_len {
				mov_r64_imm64(e, .RAX, u64(li))
				if ek == .F32 {
					cvtsi2ss_xmm_r64(e, .XMM0, .RAX)
					movd_r32_xmm(e, .RAX, .XMM0)
				} else if ek == .F64 {
					cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
					movq_r64_xmm(e, .RAX, .XMM0)
				}
				if ek == .F32 {
					mov_m32_r64(e, .RCX, i32(li * elem_size), .RAX)
				} else if ek == .F64 {
					mov_m64_r64(e, .RCX, i32(li * elem_size), .RAX)
				} else {
					emit_store_int_reg_to_mem(e, ek, .RCX, i32(li * elem_size), .RAX)
				}
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		}

	case .Simd_Select:
		{
			tt := &p.m.program.types
			size := types.size_of(tt, expr.type)
			// The mask object is its own type's size, which may differ from the
			// data's when the mask and data lane sizes differ.
			mask_size := types.size_of(tt, expr.left.type)
			mask_off := alloc_temp(p, mask_size)
			emit_expr(p, expr.left)
			mov_r64_r64(e, .RCX, .RAX)
			emit_copy_bytes_to(e, mask_size, .RBP, -i32(mask_off))
			a_off := alloc_temp(p, size)
			emit_expr(p, expr.args[0])
			mov_r64_r64(e, .RCX, .RAX)
			emit_copy_bytes_to(e, size, .RBP, -i32(a_off))
			b_off := alloc_temp(p, size)
			emit_expr(p, expr.args[1])
			mov_r64_r64(e, .RCX, .RAX)
			emit_copy_bytes_to(e, size, .RBP, -i32(b_off))
			out_off := alloc_temp(p, size)
			lea_r64_m64(e, .RDX, .RBP, -i32(out_off))
			// Start from the false operand, then overwrite whole data lanes
			// whose mask lane is non-zero: a mask lane is selected when it is
			// non-zero, and the data lanes are copied whole (a b32 mask lane
			// with only its high byte set must not mix two operands byte by
			// byte). Mask and data lane sizes may differ; lane i of the mask
			// selects lane i of the data.
			emit_copy_rbp_to_rbp(e, -i32(b_off), -i32(out_off), size)
			mask_elem := types.elem_of(tt, strip_distinct_mat(tt, expr.left.type))
			mask_elem_size := types.size_of(tt, mask_elem)
			if mask_elem_size < 1 { mask_elem_size = 1 }
			data_elem := types.elem_of(tt, strip_distinct_mat(tt, expr.type))
			data_elem_size := types.size_of(tt, data_elem)
			if data_elem_size < 1 { data_elem_size = 1 }
			lanes := size / data_elem_size
			for li in 0 ..< lanes {
				mask_pos := li * mask_elem_size
				if mask_pos + mask_elem_size > mask_size { break }
				simd_lane_load_bits(e, mask_elem_size, .RAX, .RBP, -i32(mask_off) + i32(mask_pos))
				test_r64_r64(e, .RAX, .RAX)
				je_next := new_label(p)
				emit_jcc(p, .E, je_next)
				for k in 0 ..< data_elem_size {
					movzx_r64_m8(e, .RCX, .RBP, -i32(a_off) + i32(li * data_elem_size + k))
					mov_m8_r64(e, .RDX, i32(li * data_elem_size + k), .RCX)
				}
				bind_label(p, je_next)
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(out_off))
		}

	case .Simd_Permute:
		emit_simd_permute(p, expr)

	case .Simd_Round:
		emit_simd_round(p, expr)

	case .Simd_Approx_Recip, .Simd_Approx_Recip_Sqrt:
		emit_simd_approx_recip(p, expr)

	case .Simd_Pairwise:
		emit_simd_pairwise(p, expr)

	case .Simd_Deinterleave:
		{
			res_off_di := emit_multi_call_or_assert(p, expr)
			emit_load_value_from_rbp(p, expr.type, -i32(res_off_di))
		}

	case .Fused_Mul_Add:
		emit_fused_mul_add(p, expr)

	case .Matrix_Transpose:
		emit_matrix_transpose(p, expr)

	case .Matrix_Hadamard:
		emit_hadamard_product(p, expr)

	case .Matrix_Outer:
		emit_matrix_outer(p, expr)

	case .Load_Data:
		{
			tt_ld := &p.m.program.types
			// The data is read as elements of the target type: align it for
			// them and count elements, not bytes.
			align_ld := 1
			elem_sz_ld := 1
			if types.kind_of(tt_ld, expr.type) == .Slice {
				elem_ld := types.elem_of(tt_ld, expr.type)
				align_ld = types.align_of(tt_ld, elem_ld)
				elem_sz_ld = types.size_of(tt_ld, elem_ld)
				if elem_sz_ld < 1 { elem_sz_ld = 1 }
			}
			if align_ld > 1 {
				for len(p.m.rodata) % align_ld != 0 {
					append(&p.m.rodata, 0)
				}
			}
			ld_off := len(p.m.rodata)
			for b_ld in expr.string_bytes {
				append(&p.m.rodata, b_ld)
			}
			append(&p.m.rodata, 0)
			tk_ld := types.kind_of(tt_ld, expr.type)
			if tk_ld == .Array {
				temp_ld := alloc_temp(p, types.size_of(tt_ld, expr.type))
				disp_ld := lea_rax_rip(e)
				append(&p.m.relocations, elf.Relocation{
					offset = u64(disp_ld),
					kind = .PC32,
					target = .Rodata,
					addend = i64(ld_off) - 4,
				})
				emit_copy_bytes_to(e, len(expr.string_bytes), .RBP, -i32(temp_ld))
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_ld))
			} else {
				temp_ld2 := alloc_temp(p, 16)
				disp_ld2 := lea_rax_rip(e)
				append(&p.m.relocations, elf.Relocation{
					offset = u64(disp_ld2),
					kind = .PC32,
					target = .Rodata,
					addend = i64(ld_off) - 4,
				})
				lea_r64_m64(e, .RCX, .RBP, -i32(temp_ld2))
				mov_m64_r64(e, .RCX, 0, .RAX)
				mov_r64_imm64(e, .RAX, u64(len(expr.string_bytes)) / u64(elem_sz_ld))
				mov_m64_r64(e, .RCX, 8, .RAX)
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_ld2))
			}
		}

	case .Soa_Pointer_Make:
		{
			base_slot_pm, idx_slot_pm, _soa_pm := emit_soa_setup(p, expr.left)
			temp_pm := alloc_temp(p, 16)
			emit_zero_bytes_at_rbp(p, -i32(temp_pm), 16)
			mov_r64_m64(e, .RAX, .RBP, -i32(base_slot_pm))
			mov_m64_r64(e, .RBP, -i32(temp_pm), .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(idx_slot_pm))
			mov_m64_r64(e, .RBP, -i32(temp_pm) + 8, .RAX)
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_pm))
		}

	case .Simd_Swizzle:
		{
			tt := &p.m.program.types
			size := types.size_of(tt, expr.type)
			info := types.info_of(tt, expr.type)
			elem_size := types.size_of(tt, info.elem)
			ek := types.kind_of(tt, info.elem)
			v_off := alloc_temp(p, size)
			emit_expr(p, expr.left)
			mov_r64_r64(e, .RCX, .RAX)
			emit_copy_bytes_to(e, size, .RBP, -i32(v_off))
			idx_off := alloc_temp(p, size)
			emit_expr(p, expr.args[0])
			mov_r64_r64(e, .RCX, .RAX)
			lea_r64_m64(e, .RCX, .RBP, -i32(idx_off))
			emit_copy_bytes(e, size)
			out_off := alloc_temp(p, size)
			lea_r64_m64(e, .RDX, .RBP, -i32(out_off))
			lea_r64_m64(e, .R11, .RBP, -i32(v_off))
			for bi in 0 ..< info.array_len {
				emit_load_int_from_mem(e, ek, .RBP, -i32(idx_off) + i32(bi * elem_size))
				emit_scale_reg(p, .RAX, elem_size)
				add_r64_r64(e, .RAX, .R11)
				emit_load_int_from_mem_to_reg(e, ek, .RCX, .RAX, 0)
				emit_store_int_reg_to_mem(e, ek, .RDX, i32(bi * elem_size), .RCX)
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(out_off))
		}

	case .Simd_Reduce:
		{
			tt := &p.m.program.types
			info := types.info_of(tt, expr.left.type)
			elem_size := types.size_of(tt, info.elem)
			emit_expr(p, expr.left)
			tmp_off := alloc_temp(p, types.size_of(tt, expr.left.type))
			mov_r64_r64(e, .RCX, .RAX)
			emit_copy_bytes_to(e, types.size_of(tt, expr.left.type), .RBP, -i32(tmp_off))
			ek := types.kind_of(tt, info.elem)
			// Half lanes are folded as floating point too, but there is no
			// scalar half arithmetic: every step widens to f32. Only the
			// arithmetic reductions take this path - bitwise and/or/xor stay
			// on the integer bit pattern below.
			is_half := ek == .F16 && expr.or_index <= 3
			is_float := ek == .F32 || ek == .F64
			if is_half {
				if expr.or_index == 0 {
					mov_r32_imm32(e, .RAX, 0) // +0.0
					movd_xmm_r32(e, .XMM0, .RAX)
				} else if expr.or_index == 1 {
					mov_r32_imm32(e, .RAX, 0x3F80_0000) // 1.0
					movd_xmm_r32(e, .XMM0, .RAX)
				} else {
					movzx_r64_m16(e, .RAX, .RBP, -i32(tmp_off))
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM0, .RAX)
				}
				first := (expr.or_index == 0 || expr.or_index == 1) ? 0 : 1
				for li in first ..< info.array_len {
					movzx_r64_m16(e, .RAX, .RBP, -i32(tmp_off) + i32(li * elem_size))
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM1, .RAX)
					switch expr.or_index {
					case 0, 1:
						if expr.or_index == 0 { addss_xmm_xmm(e, .XMM0, .XMM1) } else { mulss_xmm_xmm(e, .XMM0, .XMM1) }
						// Round back to a half after every step (the reference
						// rounds each operation in half precision), then widen
						// again for the next one.
						movd_r32_xmm(e, .RAX, .XMM0)
						emit_f32_to_f16_bits_rax(p)
						emit_f16_to_f32_bits_rax(p)
						movd_xmm_r32(e, .XMM0, .RAX)
					case 2, 3:
						emit_f16_reduce_minmax(p, expr.or_index == 3)
					}
				}
				movd_r32_xmm(e, .RAX, .XMM0)
				emit_f32_to_f16_bits_rax(p)
			} else if is_float {
				if ek == .F32 {
					movss_xmm_m32(e, .XMM0, .RBP, -i32(tmp_off))
				} else {
					movsd_xmm_m64(e, .XMM0, .RBP, -i32(tmp_off))
				}
				for li in 1 ..< info.array_len {
					if ek == .F32 {
						movss_xmm_m32(e, .XMM1, .RBP, -i32(tmp_off) + i32(li * elem_size))
					} else {
						movsd_xmm_m64(e, .XMM1, .RBP, -i32(tmp_off) + i32(li * elem_size))
					}
					switch expr.or_index {
					case 0:
						if ek == .F32 { addss_xmm_xmm(e, .XMM0, .XMM1) } else { addsd_xmm_xmm(e, .XMM0, .XMM1) }
					case 1:
						if ek == .F32 { mulss_xmm_xmm(e, .XMM0, .XMM1) } else { mulsd_xmm_xmm(e, .XMM0, .XMM1) }
					case 2:
						if ek == .F32 { minss_xmm_xmm(e, .XMM0, .XMM1) } else { minsd_xmm_xmm(e, .XMM0, .XMM1) }
					case 3:
						if ek == .F32 { maxss_xmm_xmm(e, .XMM0, .XMM1) } else { maxsd_xmm_xmm(e, .XMM0, .XMM1) }
					}
				}
			} else {
				emit_load_int_from_mem(e, ek, .RBP, -i32(tmp_off))
				for li in 1 ..< info.array_len {
					emit_load_int_from_mem_to_reg(e, ek, .RCX, .RBP, -i32(tmp_off) + i32(li * elem_size))
					switch expr.or_index {
					case 0: add_r64_r64(e, .RAX, .RCX)
					case 1: imul_r64_r64(e, .RAX, .RCX)
					case 2:
						cmp_r64_r64(e, .RAX, .RCX)
						jge_keep := new_label(p)
						if is_signed_int_kind(ek) { emit_jcc(p, .LE, jge_keep) } else { emit_jcc(p, .BE, jge_keep) }
						mov_r64_r64(e, .RAX, .RCX)
						bind_label(p, jge_keep)
					case 3:
						cmp_r64_r64(e, .RAX, .RCX)
						jle_keep := new_label(p)
						if is_signed_int_kind(ek) { emit_jcc(p, .GE, jle_keep) } else { emit_jcc(p, .AE, jle_keep) }
						mov_r64_r64(e, .RAX, .RCX)
						bind_label(p, jle_keep)
					case 4: and_r64_r64(e, .RAX, .RCX)
					case 5: or_r64_r64(e, .RAX, .RCX)
					case 6: xor_r64_r64(e, .RAX, .RCX)
					}
				}
				emit_normalize_rax(e, ek)
			}
		}

	case .Unaligned_Store:
		{
			emit_expr(p, expr.left)
			push_rax(p)
			src_size := types.size_of(&p.m.program.types, expr.args[0].type)
			src_off := alloc_temp(p, src_size)
			emit_expr(p, expr.args[0])
			{
				sk := types.kind_of(&p.m.program.types, expr.args[0].type)
				if is_aggregate_type(p, expr.args[0].type) {
					emit_copy_bytes_to(e, src_size, .RBP, -i32(src_off))
				} else if sk == .F32 || sk == .F64 {
					// Typed float store: byte-swaps f32be/f64be values
					// to memory order (the plain float store did not).
					emit_store_typed_float(p, expr.args[0].type, .RBP, -i32(src_off))
				} else if sk == .I128 || sk == .U128 {
					// Pair value: low word in RAX, high word in RDX (see
					// emit_store_value_at_rbp). Staging only RAX here
					// drops the high word before emit_copy_bytes.
					emit_endian_mem_swap(p, expr.args[0].type)
					mov_m64_r64(e, .RBP, -i32(src_off), .RAX)
					mov_m64_r64(e, .RBP, -i32(src_off) + 8, .RDX)
				} else if sk == .Bit_Set {
					emit_bitset_endian_swap(p, expr.args[0].type)
					mov_m64_r64(e, .RBP, -i32(src_off), .RAX)
					if src_size > 8 {
						mov_m64_r64(e, .RBP, -i32(src_off) + 8, .RDX)
					}
				} else {
					emit_endian_mem_swap(p, expr.args[0].type)
					emit_store_int_reg_to_mem(e, sk, .RBP, -i32(src_off), .RAX)
				}
			}
			pop_reg(p, .RCX)
			lea_r64_m64(e, .RAX, .RBP, -i32(src_off))
			emit_copy_bytes(e, src_size)
		}

	case .Atomic:
		{
			// Spill the address: argument evaluation may clobber RCX.
			asz_at := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, expr.left.type))
			wide_at := asz_at >= 8
			emit_expr(p, expr.left)
			addr_temp_at := alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(addr_temp_at), .RAX)
			switch expr.or_index {
			case 7:
				mov_r64_m64(e, .RCX, .RBP, -i32(addr_temp_at))
				if asz_at >= 8 {
					mov_r64_m64(e, .RAX, .RCX, 0)
				} else if asz_at == 4 {
					mov_r32_m32(e, .RAX, .RCX, 0)
				} else if asz_at == 2 {
					movzx_r64_m16(e, .RAX, .RCX, 0)
				} else {
					movzx_r64_m8(e, .RAX, .RCX, 0)
				}
			case 8:
				if len(expr.args) > 0 {
					emit_expr(p, expr.args[0])
					mov_r64_m64(e, .RCX, .RBP, -i32(addr_temp_at))
					if asz_at >= 8 {
						mov_m64_r64(e, .RCX, 0, .RAX)
					} else if asz_at == 4 {
						mov_m32_r64(e, .RCX, 0, .RAX)
					} else if asz_at == 2 {
						mov_m16_r64(e, .RCX, 0, .RAX)
					} else {
						mov_m8_r64(e, .RCX, 0, .RAX)
					}
				}
			case 6:
				if len(expr.args) >= 2 {
					emit_expr(p, expr.args[1])
					push_rax(p)
					emit_expr(p, expr.args[0])
					pop_reg(p, .RDX)
					mov_r64_m64(e, .RCX, .RBP, -i32(addr_temp_at))
					emit_lock_cmpxchg_mem_rcx(e, .RDX, asz_at)
					// cmpxchg leaves the old memory value in RAX, which is the
					// single-value result of the intrinsic (the trailing `ok`
					// is only materialized in the two-value form).
				}
			case 5:
				if len(expr.args) > 0 {
					emit_expr(p, expr.args[0])
					mov_r64_m64(e, .RCX, .RBP, -i32(addr_temp_at))
					emit_lock_xchg_mem_rcx(e, .RAX, asz_at)
				}
			case 0, 1, 2, 3, 4:
				if len(expr.args) > 0 {
					emit_expr(p, expr.args[0])
					mov_r64_m64(e, .RCX, .RBP, -i32(addr_temp_at))
					switch expr.or_index {
					case 0: emit_lock_xadd_rcx(e, .RAX, asz_at)
					case 1:
						neg_r64(e, .RAX)
						emit_lock_xadd_rcx(e, .RAX, asz_at)
					case 2, 3, 4:
						// lock or/and/xor don't return the old value; use a CAS loop.
						mov_r64_r64(e, .R8, .RAX)
						mov_r64_m64(e, .RAX, .RCX, 0)
						loop_at := new_label(p)
						bind_label(p, loop_at)
						mov_r64_r64(e, .RDX, .RAX)
						if expr.or_index == 2 {
							and_r64_r64(e, .RDX, .R8)
						} else if expr.or_index == 3 {
							or_r64_r64(e, .RDX, .R8)
						} else {
							xor_r64_r64(e, .RDX, .R8)
						}
						emit_lock_cmpxchg_mem_rcx(e, .RDX, asz_at)
						emit_jcc(p, .NE, loop_at)
					}
				}
			}
		}

case .Complex_Construct:
		{
			tt := &p.m.program.types
			comp_size := types.size_of(tt, types.elem_of(tt, strip_distinct_mat(tt, expr.type)))
			total := types.size_of(tt, expr.type)
			temp_off := alloc_temp(p, total)
			emit_zero_bytes_at_rbp(p, -i32(temp_off), total)
			is_quat_cc := types.is_quaternion(tt, strip_distinct_mat(tt, expr.type))
			for carg, ci in expr.args {
				if carg == nil { continue }
				emit_expr(p, carg)
				slot_cc := ci
				if is_quat_cc {
					slot_cc = 3 if ci == 0 else ci - 1
				}
				emit_store_value_at_rbp(p, carg.type, -i32(temp_off) + i32(slot_cc * comp_size))
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		}

	case .Alloca:
		{
			emit_expr(p, expr.args[0])
			add_r64_imm32(e, .RAX, 15)
			and_r64_imm32(e, .RAX, 0xfffffff0)
			sub_rsp_rax(e)
			mov_r64_rsp(e, .RAX)
			// RSP is no longer the outgoing-area reservation base: every
			// later call in this procedure must make its own area.
			p.rsp_shifted = true
		}

	case .Multi_Result:
		emit_multi_result_slot(p, expr.left, expr.or_index)

	case .Soa_Unzip:
		{
			buf_uz2 := get_multi_call_buffer(p, expr)
			emit_load_value_from_rbp(p, expr.type, -i32(buf_uz2))
		}
	case .Overflow_Op:
		{
			emit_overflow_compute(p, expr, false)
			if is_int_scalar_kind(types.kind_of(&p.m.program.types, expr.type)) { emit_normalize_rax(e, types.kind_of(&p.m.program.types, expr.type)) }
		}

	case .Mem_Copy, .Mem_Zero, .Mem_Move, .Mem_Compare:
		emit_mem_op_expr(p, expr)

	case .Struct_Literal:
		emit_struct_literal(p, expr)

	case .Array_Literal:
		emit_array_literal(p, expr)

	case .Map_Literal:
		emit_map_literal(p, expr)

	case .Unary:
		emit_expr(p, expr.left)
		switch expr.unary_op {
		case .Conj:
			// Conjugate an aggregate (array/matrix of complex or quaternion
			// elements): copy it, then negate the sign bit of every imaginary
			// component. Complex stores [re, im]; quaternions store
			// [i, j, k, real].
			tt_cj := &p.m.program.types
			size_cj := types.size_of(tt_cj, expr.type)
			temp_cj := alloc_temp(p, size_cj)
			emit_copy_bytes_to(e, size_cj, .RBP, -i32(temp_cj))
			emit_conj_parts(p, .RBP, -i32(temp_cj), expr.type)
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_cj))
		case .Complement:
			if types.kind_of(&p.m.program.types, expr.type) == .Bit_Set && types.size_of(&p.m.program.types, expr.type) > 16 {
				// Wide (array-backed) bit sets evaluate to an address:
				// copy to a temp, complement lane by lane, and mask off
				// bits no element names.
				tt_cb := &p.m.program.types
				size_cb := types.size_of(tt_cb, expr.type)
				nbits_cb := types.info_of(tt_cb, expr.type).array_len
				temp_cb := alloc_temp(p, size_cb)
				lea_r64_m64(e, .RCX, .RBP, -i32(temp_cb))
				emit_copy_bytes(e, size_cb)
				for off_cb := 0; off_cb < size_cb; off_cb += 8 {
					chunk_cb := size_cb - off_cb
					if chunk_cb > 8 { chunk_cb = 8 }
					emit_load_mem_chunk(e, .RCX, .RBP, -i32(temp_cb) + i32(off_cb), chunk_cb)
					not_r64(e, .RCX)
					mask_cb := bitset_named_mask_lane(p, expr.type, off_cb / 8)
					if bitset_be_elem_size(tt_cb, expr.type) != 0 {
						mask_cb = bitset_be_chunk_mask(p, expr.type, off_cb)
					}
					_ = nbits_cb
					if mask_cb != ~u64(0) {
						mov_r64_imm64(e, .RAX, mask_cb)
						and_r64_r64(e, .RCX, .RAX)
					}
					emit_store_mem_chunk(e, .RCX, .RBP, -i32(temp_cb) + i32(off_cb), chunk_cb)
				}
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_cb))
				break
			}
			if types.is_simd(&p.m.program.types, expr.type) || types.kind_of(&p.m.program.types, expr.type) == .Array {
				tt := &p.m.program.types
				elem := types.elem_of(tt, expr.type)
				elem_size := types.size_of(tt, elem)
				size := types.size_of(tt, expr.type)
				temp_off := alloc_temp(p, size)
				for off := 0; off < size; off += elem_size {
					simd_lane_load(e, types.kind_of(tt, elem), .RCX, .RAX, i32(off))
					not_r64(e, .RCX)
					if types.kind_of(tt, elem) == .Bool {
						and_r64_imm32(e, .RCX, 1)
					}
					simd_lane_store(e, elem_size, .RBP, -i32(temp_off - off), .RCX)
				}
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				break
			}
			not_r64(e, .RAX)
			if types.kind_of(&p.m.program.types, expr.type) == .I128 || types.kind_of(&p.m.program.types, expr.type) == .U128 {
				not_r64(e, .RDX)
			} else if types.kind_of(&p.m.program.types, expr.type) == .Bit_Set {
				if bitset_is_pair(&p.m.program.types, expr.type) {
					not_r64(e, .RDX)
					mask_hi_cb := bitset_named_mask_lane(p, expr.type, 1)
					if mask_hi_cb == 0 {
						xor_r32_r32(e, .RDX, .RDX)
					} else if mask_hi_cb != ~u64(0) {
						mov_r64_imm64(e, .RCX, mask_hi_cb)
						and_r64_r64(e, .RDX, .RCX)
					}
				}
				mask_lo_cb := bitset_named_mask_lane(p, expr.type, 0)
				if mask_lo_cb == 0 {
					xor_r32_r32(e, .RAX, .RAX)
				} else if mask_lo_cb != ~u64(0) {
					if mask_lo_cb <= 0xffffffff {
						and_r64_imm32(e, .RAX, u32(mask_lo_cb))
					} else {
						mov_r64_imm64(e, .RCX, mask_lo_cb)
						and_r64_r64(e, .RAX, .RCX)
					}
				}
			} else if is_int_scalar_kind(types.kind_of(&p.m.program.types, expr.type)) {
				emit_normalize_rax(e, types.kind_of(&p.m.program.types, expr.type))
			}
		case .Neg:
			if types.is_quaternion(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) {
				tt_q := &p.m.program.types
				elem_kind_q := types.kind_of(tt_q, types.elem_of(tt_q, strip_distinct_mat(tt_q, expr.left.type)))
				comp_size_q := types.size_of(tt_q, types.elem_of(tt_q, strip_distinct_mat(tt_q, expr.left.type)))
				size_q := types.size_of(tt_q, expr.left.type)
				temp_off_q := alloc_temp(p, size_q)
				base_off_q := alloc_temp(p, 8)
				mov_m64_r64(e, .RBP, -i32(base_off_q), .RAX)
				for off_q in 0 ..< size_q {
					if off_q % comp_size_q != 0 { continue }
					// f16 conversion helpers clobber R10, so reload the base.
					mov_r64_m64(e, .R10, .RBP, -i32(base_off_q))
					quat_part_load(p, .R10, i32(off_q), elem_kind_q)
					if elem_kind_q == .F64 {
						movq_r64_xmm(e, .RAX, .XMM0)
						mov_r64_imm64(e, .RCX, 0x8000000000000000)
						xor_r64_r64(e, .RAX, .RCX)
						movq_xmm_r64(e, .XMM0, .RAX)
					} else {
						movd_r32_xmm(e, .RAX, .XMM0)
						mov_r32_imm32(e, .RCX, 0x80000000)
						xor_r64_r64(e, .RAX, .RCX)
						movd_xmm_r32(e, .XMM0, .RAX)
					}
					quat_part_store(p, .RBP, -i32(temp_off_q) + i32(off_q), elem_kind_q)
				}
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_q))
				break
			}
			if types.is_simd(&p.m.program.types, expr.left.type) || types.kind_of(&p.m.program.types, expr.left.type) == .Array || types.kind_of(&p.m.program.types, expr.left.type) == .Matrix {
				tt := &p.m.program.types
				is_mat_neg := types.kind_of(tt, strip_distinct_mat(tt, expr.left.type)) == .Matrix
				elem_neg := types.elem_of(tt, expr.left.type)
				if is_mat_neg {
					// A distinct matrix (or a matrix of a distinct element)
					// hides the real element type behind the wrapper; the
					// lane decisions below need the underlying kind.
					elem_neg = types.elem_of(tt, strip_distinct_mat(tt, expr.left.type))
					for types.is_distinct(tt, elem_neg) {
						elem_neg = types.elem_of(tt, elem_neg)
					}
				}
				elem_kind := types.kind_of(tt, elem_neg)
				if types.is_integer(tt, elem_neg) {
					elem_size := types.size_of(tt, elem_neg)
					size := types.size_of(tt, expr.left.type)
					temp_off := alloc_temp(p, size)
					for off := 0; off < size; off += elem_size {
						simd_lane_load(e, elem_kind, .RCX, .RAX, i32(off))
						neg_r64(e, .RCX)
						simd_lane_store(e, elem_size, .RBP, -i32(temp_off - off), .RCX)
					}
					lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
					break
				}
				if is_mat_neg && elem_kind == .F16 {
					// A matrix of halves negates as 0 - a per lane (M8.184
					// follow-up): the reference turns matrix negation into
					// element-wise subtraction from zero, so +0 stays +0 and a
					// signaling NaN quiets keeping its sign - unlike the sign
					// flip an array or #simd value gets. Widen to f32, subtract
					// from zero, narrow back. The f16 helpers clobber R8-R11,
					// so reload the matrix base each lane.
					size_m16 := types.size_of(tt, expr.left.type)
					temp_off_m16 := alloc_temp(p, size_m16)
					base_off_m16 := alloc_temp(p, 8)
					mov_m64_r64(e, .RBP, -i32(base_off_m16), .RAX)
					for off_m16 := 0; off_m16 < size_m16; off_m16 += 2 {
						mov_r64_m64(e, .RCX, .RBP, -i32(base_off_m16))
						movzx_r64_m16(e, .RAX, .RCX, i32(off_m16))
						emit_f16_to_f32_bits_rax(p)
						movd_xmm_r32(e, .XMM0, .RAX)
						xor_r32_r32(e, .RCX, .RCX)
						movd_xmm_r32(e, .XMM1, .RCX)
						subss_xmm_xmm(e, .XMM1, .XMM0)
						movd_r32_xmm(e, .RAX, .XMM1)
						emit_f32_to_f16_bits_rax(p)
						mov_m16_r64(e, .RBP, -i32(temp_off_m16 - off_m16), .RAX)
					}
					lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_m16))
					break
				}
				if elem_kind == .F16 {
					// A half negates by flipping its sign bit (no f16 negation
					// exists); the 4-byte float path below would flip the sign
					// of every second lane instead.
					elem_size := types.size_of(tt, types.elem_of(tt, expr.left.type))
					size := types.size_of(tt, expr.left.type)
					temp_off := alloc_temp(p, size)
					for off := 0; off < size; off += elem_size {
						movzx_r64_m16(e, .RCX, .RAX, i32(off))
						mov_r32_imm32(e, .RDX, 0x8000)
						xor_r64_r64(e, .RCX, .RDX)
						mov_m16_r64(e, .RBP, -i32(temp_off - off), .RCX)
					}
					lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
					break
				}
				elem_base_c32 := strip_distinct_mat(tt, types.elem_of(tt, strip_distinct_mat(tt, expr.left.type)))
				if types.kind_of(tt, elem_base_c32) == .Complex64 && types.kind_of(tt, types.elem_of(tt, elem_base_c32)) == .F16 {
					// Aggregate of complex32 (matrix lanes): the oracle
					// negates elementwise as 0 - a (signed-zero imag and
					// sNaN quieting included), not by sign flips; the
					// float loop below would also flip only the imag sign
					// of each f32-width chunk. The f16 helpers clobber
					// registers, so reload the base each half.
					size_c32 := types.size_of(tt, expr.left.type)
					temp_off_c32 := alloc_temp(p, size_c32)
					base_off_c32 := alloc_temp(p, 8)
					mov_m64_r64(e, .RBP, -i32(base_off_c32), .RAX)
					for off_c32 := 0; off_c32 < size_c32; off_c32 += 4 {
						for part_c32 in 0 ..< 2 {
							mov_r64_m64(e, .R10, .RBP, -i32(base_off_c32))
							movzx_r64_m16(e, .RAX, .R10, i32(off_c32 + part_c32 * 2))
							emit_f16_to_f32_bits_rax(p)
							movd_xmm_r32(e, .XMM0, .RAX)
							xor_r32_r32(e, .RCX, .RCX)
							movd_xmm_r32(e, .XMM1, .RCX)
							emit_complex_arith(e, .Sub, false, .XMM1, .XMM0)
							movd_r32_xmm(e, .RAX, .XMM1)
							emit_f32_to_f16_bits_rax(p)
							mov_m16_r64(e, .RBP, -i32(temp_off_c32 - off_c32) + i32(part_c32 * 2), .RAX)
						}
					}
					lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_c32))
					break
				}
				if types.kind_of(tt, strip_distinct_mat(tt, expr.left.type)) == .Matrix {
					cx_kind := types.kind_of(tt, elem_base_c32)
					if (cx_kind == .Complex64 || cx_kind == .Complex128) && types.kind_of(tt, types.elem_of(tt, elem_base_c32)) != .F16 {
						// Matrix lanes of complex64/complex128: the oracle
						// negates a matrix elementwise as 0 - a per component
						// (signed zeros become +0, signaling NaNs quiet), not
						// by sign flips like a scalar or an array element. The
						// float loop below also flips only the low f32 of each
						// f64 component, corrupting every complex128 lane.
						is128_cx := cx_kind == .Complex128
						comp_size_cx := 8 if is128_cx else 4
						elem_size_cx := comp_size_cx * 2
						size_cx := types.size_of(tt, expr.left.type)
						temp_off_cx := alloc_temp(p, size_cx)
						for off_cx := 0; off_cx < size_cx; off_cx += elem_size_cx {
							for part_cx in 0 ..< 2 {
								emit_load_complex_part(e, is128_cx, .XMM0, .RAX, i32(off_cx + part_cx * comp_size_cx))
								xor_r32_r32(e, .RCX, .RCX)
								movd_xmm_r32(e, .XMM1, .RCX)
								emit_complex_arith(e, .Sub, is128_cx, .XMM1, .XMM0)
								emit_store_complex_part(e, is128_cx, .RBP, -i32(temp_off_cx - off_cx) + i32(part_cx * comp_size_cx), .XMM1)
							}
						}
						lea_r64_m64(e, .RAX, .RBP, -i32(temp_off_cx))
						break
					}
				}
				is64 := elem_kind == .F64
				comp_size := 8 if is64 else 4
				size := types.size_of(tt, expr.left.type)
				temp_off := alloc_temp(p, size)
				lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
				for off := 0; off < size; off += comp_size {
					emit_load_complex_part(e, is64, .XMM0, .RAX, i32(off))
					if is_mat_neg {
						// Matrix float lanes negate as 0 - a (M8.184 follow-up),
						// matching the reference's element-wise subtraction:
						// +0 stays +0 and a signaling NaN quiets keeping its
						// sign, where a sign flip would give -0 and keep the
						// signaling payload.
						xor_r32_r32(e, .RDX, .RDX)
						movd_xmm_r32(e, .XMM1, .RDX)
						if is64 {
							subsd_xmm_xmm(e, .XMM1, .XMM0)
						} else {
							subss_xmm_xmm(e, .XMM1, .XMM0)
						}
						emit_store_complex_part(e, is64, .RCX, i32(off), .XMM1)
						continue
					}
					if is64 {
						movq_r64_xmm(e, .RDX, .XMM0)
						mov_r64_imm64(e, .R8, 0x8000000000000000)
						xor_r64_r64(e, .RDX, .R8)
						movq_xmm_r64(e, .XMM0, .RDX)
					} else {
						movd_r32_xmm(e, .RDX, .XMM0)
						mov_r32_imm32(e, .R8, 0x80000000)
						xor_r32_r32(e, .RDX, .R8)
						movd_xmm_r32(e, .XMM0, .RDX)
					}
					emit_store_complex_part(e, is64, .RCX, i32(off), .XMM0)
				}
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				break
			}
			if types.is_complex(&p.m.program.types, expr.left.type) {
				tt_neg := &p.m.program.types
				if types.kind_of(tt_neg, types.elem_of(tt_neg, strip_distinct_mat(tt_neg, expr.left.type))) == .F16 {
					// complex32 negation flips both f16 sign bits (M8.164
					// follow-up): one 4-byte word load/store, no over-read
					// past the packed value and no f32 part loads.
					temp_off32 := alloc_temp(p, 4)
					mov_r32_m32(e, .RCX, .RAX, 0)
					mov_r32_imm32(e, .RDX, 0x80008000)
					xor_r32_r32(e, .RCX, .RDX)
					mov_m32_r64(e, .RBP, -i32(temp_off32), .RCX)
					lea_r64_m64(e, .RAX, .RBP, -i32(temp_off32))
					break
				}
				is128 := types.kind_of(&p.m.program.types, expr.left.type) == .Complex128
				comp_size := 8 if is128 else 4
				temp_off := alloc_temp(p, 16 if is128 else 8)
				emit_load_complex_part(e, is128, .XMM0, .RAX, 0)
				emit_load_complex_part(e, is128, .XMM1, .RAX, i32(comp_size))
				if is128 {
					movq_r64_xmm(e, .RAX, .XMM0)
					mov_r64_imm64(e, .RCX, 0x8000000000000000)
					xor_r64_r64(e, .RAX, .RCX)
					movq_xmm_r64(e, .XMM0, .RAX)
					movq_r64_xmm(e, .RAX, .XMM1)
					mov_r64_imm64(e, .RCX, 0x8000000000000000)
					xor_r64_r64(e, .RAX, .RCX)
					movq_xmm_r64(e, .XMM1, .RAX)
				} else {
					movd_r32_xmm(e, .RAX, .XMM0)
					mov_r32_imm32(e, .RCX, 0x80000000)
					xor_r32_r32(e, .RAX, .RCX)
					movd_xmm_r32(e, .XMM0, .RAX)
					movd_r32_xmm(e, .RAX, .XMM1)
					mov_r32_imm32(e, .RCX, 0x80000000)
					xor_r32_r32(e, .RAX, .RCX)
					movd_xmm_r32(e, .XMM1, .RAX)
				}
				lea_r64_m64(e, .RCX, .RBP, -i32(temp_off))
				emit_store_complex_part(e, is128, .RCX, 0, .XMM0)
				emit_store_complex_part(e, is128, .RCX, i32(comp_size), .XMM1)
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				break
			}
			neg_left_kind := types.kind_of(&p.m.program.types, expr.left.type)
			if neg_left_kind == .F16 {
				mov_r64_imm64(e, .RCX, 0x8000)
				xor_r64_r64(e, .RAX, .RCX)
				and_r64_imm32(e, .RAX, 0xFFFF)
			} else if neg_left_kind == .F32 {
				movd_r32_xmm(e, .RAX, .XMM0)
				mov_r32_imm32(e, .RCX, 0x80000000)
				xor_r32_r32(e, .RAX, .RCX)
				movd_xmm_r32(e, .XMM0, .RAX)
			} else if neg_left_kind == .F64 {
				movq_r64_xmm(e, .RAX, .XMM0)
				mov_r64_imm64(e, .RCX, 0x8000000000000000)
				xor_r64_r64(e, .RAX, .RCX)
				movq_xmm_r64(e, .XMM0, .RAX)
			} else if types.kind_of(&p.m.program.types, expr.left.type) == .I128 || types.kind_of(&p.m.program.types, expr.left.type) == .U128 {
				not_r64(e, .RAX)
				not_r64(e, .RDX)
				xor_r32_r32(e, .R8, .R8)
				add_r64_imm32(e, .RAX, 1)
				adc_r64_r64(e, .RDX, .R8)
			} else {
				neg_r64(e, .RAX)
				neg_result_kind := types.kind_of(&p.m.program.types, expr.type)
				if is_int_scalar_kind(neg_result_kind) {
					emit_normalize_rax(e, neg_result_kind)
				}
			}
		case .Abs:
			{
				ak := types.kind_of(&p.m.program.types, expr.left.type)
				if types.is_complex(&p.m.program.types, expr.left.type) {
					ek_abs := types.kind_of(&p.m.program.types, types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)))
					if ek_abs == .F64 {
						movsd_xmm_m64(e, .XMM0, .RAX, 0)
						movsd_xmm_m64(e, .XMM1, .RAX, 8)
						inf_l := new_label(p)
						done_l := new_label(p)
						mov_r64_imm64(e, .R10, 0x7fffffffffffffff)
						mov_r64_imm64(e, .R9, 0x7ff0000000000000)
						movq_r64_xmm(e, .R8, .XMM0)
						and_r64_r64(e, .R8, .R10)
						cmp_r64_r64(e, .R8, .R9)
						emit_jcc(p, .E, inf_l)
						movq_r64_xmm(e, .R8, .XMM1)
						and_r64_r64(e, .R8, .R10)
						cmp_r64_r64(e, .R8, .R9)
						emit_jcc(p, .E, inf_l)
						emit_complex_abs_scaled(p, true)
						emit_jmp(p, done_l)
						bind_label(p, inf_l)
						mov_r64_imm64(e, .R8, 0x7ff0000000000000)
						movq_xmm_r64(e, .XMM0, .R8)
						bind_label(p, done_l)
					} else if ek_abs == .F32 {
						movss_xmm_m32(e, .XMM0, .RAX, 0)
						movss_xmm_m32(e, .XMM1, .RAX, 4)
						inf_l := new_label(p)
						done_l := new_label(p)
						movd_r32_xmm(e, .R8, .XMM0)
						and_r64_imm32(e, .R8, 0x7fffffff)
						cmp_r64_imm32(e, .R8, 0x7f800000)
						emit_jcc(p, .E, inf_l)
						movd_r32_xmm(e, .R8, .XMM1)
						and_r64_imm32(e, .R8, 0x7fffffff)
						cmp_r64_imm32(e, .R8, 0x7f800000)
						emit_jcc(p, .E, inf_l)
						emit_complex_abs_scaled(p, false)
						emit_jmp(p, done_l)
						bind_label(p, inf_l)
						mov_r32_imm32(e, .R8, 0x7f800000)
						movd_xmm_r32(e, .XMM0, .R8)
						bind_label(p, done_l)
					} else if ek_abs == .F16 {
						addr_f16 := alloc_temp(p, 8)
						mov_m64_r64(e, .RBP, -i32(addr_f16), .RAX)
						mov_r64_m64(e, .R8, .RBP, -i32(addr_f16))
						movzx_r64_m16(e, .RAX, .R8, 0)
						emit_f16_to_f32_bits_rax(p)
						movd_xmm_r32(e, .XMM0, .RAX)
						mov_r64_m64(e, .R8, .RBP, -i32(addr_f16))
						movzx_r64_m16(e, .RAX, .R8, 2)
						emit_f16_to_f32_bits_rax(p)
						movd_xmm_r32(e, .XMM1, .RAX)
						inf_l := new_label(p)
						done_l := new_label(p)
						movd_r32_xmm(e, .R9, .XMM0)
						and_r64_imm32(e, .R9, 0x7fffffff)
						cmp_r64_imm32(e, .R9, 0x7f800000)
						emit_jcc(p, .E, inf_l)
						movd_r32_xmm(e, .R9, .XMM1)
						and_r64_imm32(e, .R9, 0x7fffffff)
						cmp_r64_imm32(e, .R9, 0x7f800000)
						emit_jcc(p, .E, inf_l)
						emit_complex_abs_scaled(p, false)
						emit_jmp(p, done_l)
						bind_label(p, inf_l)
						mov_r32_imm32(e, .R9, 0x7f800000)
						movd_xmm_r32(e, .XMM0, .R9)
						bind_label(p, done_l)
						movd_r32_xmm(e, .RAX, .XMM0)
						emit_f32_to_f16_bits_rax(p)
					}
					break
				}
				if types.is_quaternion(&p.m.program.types, expr.left.type) {
					// Mirrors base:runtime's abs_quaternion*: the Euclidean
					// norm of the four components (no scaling).
					ek_q := types.kind_of(&p.m.program.types, types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)))
					if ek_q == .F64 {
						movsd_xmm_m64(e, .XMM0, .RAX, 0)
						mulsd_xmm_xmm(e, .XMM0, .XMM0)
						for qoff in ([3]i32{8, 16, 24}) {
							movsd_xmm_m64(e, .XMM1, .RAX, qoff)
							mulsd_xmm_xmm(e, .XMM1, .XMM1)
							addsd_xmm_xmm(e, .XMM0, .XMM1)
						}
						sqrtsd_xmm_xmm(e, .XMM0, .XMM0)
					} else if ek_q == .F32 {
						movss_xmm_m32(e, .XMM0, .RAX, 0)
						mulss_xmm_xmm(e, .XMM0, .XMM0)
						for qoff in ([3]i32{4, 8, 12}) {
							movss_xmm_m32(e, .XMM1, .RAX, qoff)
							mulss_xmm_xmm(e, .XMM1, .XMM1)
							addss_xmm_xmm(e, .XMM0, .XMM1)
						}
						sqrtss_xmm_xmm(e, .XMM0, .XMM0)
					} else if ek_q == .F16 {
						qaddr := alloc_temp(p, 8)
						mov_m64_r64(e, .RBP, -i32(qaddr), .RAX)
						for qlane in 0 ..< 4 {
							mov_r64_m64(e, .R8, .RBP, -i32(qaddr))
							movzx_r64_m16(e, .RAX, .R8, i32(qlane * 2))
							emit_f16_to_f32_bits_rax(p)
							movd_xmm_r32(e, Xmm(u8(qlane)), .RAX)
						}
						mulss_xmm_xmm(e, .XMM0, .XMM0)
						for qlane in 1 ..< 4 {
							mulss_xmm_xmm(e, Xmm(u8(qlane)), Xmm(u8(qlane)))
							addss_xmm_xmm(e, .XMM0, Xmm(u8(qlane)))
						}
						sqrtss_xmm_xmm(e, .XMM0, .XMM0)
						movd_r32_xmm(e, .RAX, .XMM0)
						emit_f32_to_f16_bits_rax(p)
					}
					break
				}
				if ak == .F32 {
					movd_r32_xmm(e, .RAX, .XMM0)
					mov_r32_imm32(e, .RCX, 0x7fffffff)
					and_r64_r64(e, .RAX, .RCX)
					movd_xmm_r32(e, .XMM0, .RAX)
				} else if ak == .F64 {
					movq_r64_xmm(e, .RAX, .XMM0)
					mov_r64_imm64(e, .RCX, 0x7fffffffffffffff)
					and_r64_r64(e, .RAX, .RCX)
					movq_xmm_r64(e, .XMM0, .RAX)
				} else if ak == .F16 {
					and_r64_imm32(e, .RAX, 0x7FFF)
				} else if ak == .I128 || ak == .U128 {
					if ak == .I128 {
						done_l := new_label(p)
						test_r64_r64(e, .RDX, .RDX)
						emit_jcc(p, .NS, done_l)
						not_r64(e, .RAX)
						not_r64(e, .RDX)
						xor_r32_r32(e, .R8, .R8)
						add_r64_imm32(e, .RAX, 1)
						adc_r64_r64(e, .RDX, .R8)
						bind_label(p, done_l)
					}
				} else if types.is_unsigned_integer(&p.m.program.types, expr.left.type) {
					if is_int_scalar_kind(ak) { emit_normalize_rax(e, ak) }
				} else {
					done_l := new_label(p)
					test_r64_r64(e, .RAX, .RAX)
					emit_jcc(p, .GE, done_l)
					neg_r64(e, .RAX)
					bind_label(p, done_l)
					if is_int_scalar_kind(ak) { emit_normalize_rax(e, ak) }
				}
			}
		case .Sqrt:
			{
				ak := types.kind_of(&p.m.program.types, expr.left.type)
				elem_sq := types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type))
				ek_sq := types.kind_of(&p.m.program.types, elem_sq)
				if (ak == .Simd || ak == .Array || ak == .Matrix) && (ek_sq == .F32 || ek_sq == .F64 || ek_sq == .F16) {
					// Per-lane square root of a vector operand.
					size_sq := types.size_of(&p.m.program.types, expr.left.type)
					esz_sq := types.size_of(&p.m.program.types, elem_sq)
					if esz_sq < 1 { esz_sq = 1 }
					out_sq := alloc_temp(p, size_sq)
					// The f16 conversion works in RAX: keep the base in R10.
					mov_r64_r64(e, .R10, .RAX)
					for off in 0 ..< size_sq {
						if off % esz_sq != 0 { continue }
						if ek_sq == .F16 {
							movzx_r64_m16(e, .RAX, .R10, i32(off))
							emit_f16_to_f32_bits_rax(p)
							movd_xmm_r32(e, .XMM0, .RAX)
							sqrtss_xmm_xmm(e, .XMM0, .XMM0)
							movd_r32_xmm(e, .RAX, .XMM0)
							emit_f32_to_f16_bits_rax(p)
							mov_m16_r64(e, .RBP, -i32(out_sq) + i32(off), .RAX)
						} else if ek_sq == .F32 {
							movss_xmm_m32(e, .XMM0, .R10, i32(off))
							sqrtss_xmm_xmm(e, .XMM0, .XMM0)
							movss_m32_xmm(e, .RBP, -i32(out_sq) + i32(off), .XMM0)
						} else {
							movsd_xmm_m64(e, .XMM0, .R10, i32(off))
							sqrtsd_xmm_xmm(e, .XMM0, .XMM0)
							movsd_m64_xmm(e, .RBP, -i32(out_sq) + i32(off), .XMM0)
						}
					}
					lea_r64_m64(e, .RAX, .RBP, -i32(out_sq))
				} else if ak == .F32 {
					sqrtss_xmm_xmm(e, .XMM0, .XMM0)
				} else if ak == .F64 {
					sqrtsd_xmm_xmm(e, .XMM0, .XMM0)
				} else if ak == .F16 {
					emit_f16_to_f32_bits_rax(p)
					movd_xmm_r32(e, .XMM0, .RAX)
					sqrtss_xmm_xmm(e, .XMM0, .XMM0)
					movd_r32_xmm(e, .RAX, .XMM0)
					emit_f32_to_f16_bits_rax(p)
				} else {
					cvtsi2sd_xmm_r64(e, .XMM0, .RAX)
					sqrtsd_xmm_xmm(e, .XMM0, .XMM0)
				}
			}
		case .Count_Leading_Zeros:
			{
				bw_clz := types.size_of(&p.m.program.types, expr.left.type) * 8
				if bw_clz == 128 {
					hi_l := new_label(p)
					lo_l := new_label(p)
					done128_l := new_label(p)
					test_r64_r64(e, .RDX, .RDX)
					emit_jcc(p, .E, lo_l)
					bsr_r64_r64(e, .RAX, .RDX)
					mov_r64_imm64(e, .RCX, 63)
					xor_r64_r64(e, .RAX, .RCX)
					emit_jmp(p, done128_l)
					bind_label(p, lo_l)
					test_r64_r64(e, .RAX, .RAX)
					emit_jcc(p, .E, hi_l)
					bsr_r64_r64(e, .RAX, .RAX)
					mov_r64_imm64(e, .RCX, 127)
					xor_r64_r64(e, .RAX, .RCX)
					emit_jmp(p, done128_l)
					bind_label(p, hi_l)
					mov_r64_imm64(e, .RAX, 128)
					bind_label(p, done128_l)
					xor_r32_r32(e, .RDX, .RDX)
					break
				}
				if bw_clz > 0 && bw_clz < 64 {
					mov_r64_imm64(e, .RCX, (u64(1) << u64(bw_clz)) - 1)
					and_r64_r64(e, .RAX, .RCX)
				}
				zero_l := new_label(p)
				done_l := new_label(p)
				test_r64_r64(e, .RAX, .RAX)
				emit_jcc(p, .E, zero_l)
				bsr_r64_r64(e, .RAX, .RAX)
				mov_r64_imm64(e, .RCX, u64(bw_clz - 1))
				xor_r64_r64(e, .RAX, .RCX)
				emit_jmp(p, done_l)
				bind_label(p, zero_l)
				mov_r64_imm64(e, .RAX, u64(bw_clz))
				bind_label(p, done_l)
				if is_int_scalar_kind(types.kind_of(&p.m.program.types, expr.type)) { emit_normalize_rax(e, types.kind_of(&p.m.program.types, expr.type)) }
			}
		case .Count_Trailing_Zeros:
			{
				bw_ctz := types.size_of(&p.m.program.types, expr.left.type) * 8
				if bw_ctz == 128 {
					lo_l := new_label(p)
					hi_l := new_label(p)
					done128_l := new_label(p)
					test_r64_r64(e, .RAX, .RAX)
					emit_jcc(p, .E, hi_l)
					bsf_r64_r64(e, .RAX, .RAX)
					emit_jmp(p, done128_l)
					bind_label(p, hi_l)
					test_r64_r64(e, .RDX, .RDX)
					emit_jcc(p, .E, lo_l)
					bsf_r64_r64(e, .RAX, .RDX)
					add_r64_imm32(e, .RAX, 64)
					emit_jmp(p, done128_l)
					bind_label(p, lo_l)
					mov_r64_imm64(e, .RAX, 128)
					bind_label(p, done128_l)
					xor_r32_r32(e, .RDX, .RDX)
					break
				}
				if bw_ctz > 0 && bw_ctz < 64 {
					mov_r64_imm64(e, .RCX, (u64(1) << u64(bw_ctz)) - 1)
					and_r64_r64(e, .RAX, .RCX)
				}
				zero_l := new_label(p)
				done_l := new_label(p)
				test_r64_r64(e, .RAX, .RAX)
				emit_jcc(p, .E, zero_l)
				bsf_r64_r64(e, .RAX, .RAX)
				emit_jmp(p, done_l)
				bind_label(p, zero_l)
				mov_r64_imm64(e, .RAX, u64(bw_ctz))
				bind_label(p, done_l)
				if is_int_scalar_kind(types.kind_of(&p.m.program.types, expr.type)) { emit_normalize_rax(e, types.kind_of(&p.m.program.types, expr.type)) }
			}
		case .Count_Ones:
			bw_co := types.size_of(&p.m.program.types, expr.left.type) * 8
			if bw_co == 128 {
				popcnt_r64_r64(e, .RAX, .RAX)
				popcnt_r64_r64(e, .RCX, .RDX)
				add_r64_r64(e, .RAX, .RCX)
				xor_r32_r32(e, .RDX, .RDX)
				break
			}
			if bw_co > 0 && bw_co < 64 {
				mov_r64_imm64(e, .RCX, (u64(1) << u64(bw_co)) - 1)
				and_r64_r64(e, .RAX, .RCX)
			}
			popcnt_r64_r64(e, .RAX, .RAX)
			if is_int_scalar_kind(types.kind_of(&p.m.program.types, expr.type)) { emit_normalize_rax(e, types.kind_of(&p.m.program.types, expr.type)) }
		case .Count_Zeros:
			bw_cz := types.size_of(&p.m.program.types, expr.left.type) * 8
			if bw_cz == 128 {
				popcnt_r64_r64(e, .RAX, .RAX)
				popcnt_r64_r64(e, .RCX, .RDX)
				add_r64_r64(e, .RAX, .RCX)
				mov_r64_imm64(e, .RCX, 128)
				sub_r64_r64(e, .RCX, .RAX)
				mov_r64_r64(e, .RAX, .RCX)
				xor_r32_r32(e, .RDX, .RDX)
				break
			}
			if bw_cz > 0 && bw_cz < 64 {
				mov_r64_imm64(e, .RCX, (u64(1) << u64(bw_cz)) - 1)
				and_r64_r64(e, .RAX, .RCX)
			}
			popcnt_r64_r64(e, .RAX, .RAX)
			mov_r64_imm64(e, .RCX, u64(bw_cz))
			sub_r64_r64(e, .RCX, .RAX)
			mov_r64_r64(e, .RAX, .RCX)
			if is_int_scalar_kind(types.kind_of(&p.m.program.types, expr.type)) { emit_normalize_rax(e, types.kind_of(&p.m.program.types, expr.type)) }
		case .Byte_Swap:
			{
				sz_bs := types.size_of(&p.m.program.types, expr.left.type)
				if sz_bs == 16 {
					bswap_r64(e, .RAX)
					bswap_r64(e, .RDX)
					mov_r64_r64(e, .RCX, .RAX)
					mov_r64_r64(e, .RAX, .RDX)
					mov_r64_r64(e, .RDX, .RCX)
				} else {
					bswap_r64(e, .RAX)
					if sz_bs < 8 {
						mov_r64_imm64(e, .RCX, u64(64 - 8 * sz_bs))
						shr_r64_cl(e, .RAX)
					}
				}
				if is_int_scalar_kind(types.kind_of(&p.m.program.types, expr.type)) { emit_normalize_rax(e, types.kind_of(&p.m.program.types, expr.type)) }
			}
		case .Not:
			test_r64_r64(e, .RAX, .RAX)
			emit_bool_from_flags(e, .E)
		}

	case .Call:
		if expr.disabled_call {
			// Calls to a disabled procedure are dropped; its value may still
			// be taken (an indirect call through it is not disabled).
			xor_r32_r32(e, .RAX, .RAX)
			break
		}
		buf_off_c := emit_call(p, expr)
		if buf_off_c != 0 {
			emit_load_value_from_rbp(p, expr.type, -i32(buf_off_c))
		}

	case .Map_Info:
		emit_map_info_ref(p, types.ID(expr.int_value))

	case .Map_Cell_Info:
		emit_map_cell_info_ref(p, types.ID(expr.int_value))

	case .Conversion:
		emit_conversion(p, expr)

	case .Binary:
		left_kind := types.kind_of(&p.m.program.types, expr.left.type)
		if left_kind == .I128 || left_kind == .U128 || types.kind_of(&p.m.program.types, expr.type) == .I128 || types.kind_of(&p.m.program.types, expr.type) == .U128 {
			emit_int128_binary(p, expr)
			return
		}
		if bitset_is_pair(&p.m.program.types, expr.left.type) || bitset_is_pair(&p.m.program.types, expr.right.type) {
			bsop := expr.binary_op
			if bsop == .Add || bsop == .Sub || bsop == .And || bsop == .Or || bsop == .Xor || bsop == .AndNot || bsop == .Eq || bsop == .Ne ||
			   bsop == .Lt || bsop == .Le || bsop == .Gt || bsop == .Ge {
				emit_bitset128_binary(p, expr)
				return
			}
		}
		if (left_kind == .Bit_Set && types.size_of(&p.m.program.types, expr.left.type) > 16) || (types.kind_of(&p.m.program.types, expr.right.type) == .Bit_Set && types.size_of(&p.m.program.types, expr.right.type) > 16) {
			bsop_w := expr.binary_op
			if bsop_w == .Add || bsop_w == .Sub || bsop_w == .And || bsop_w == .Or || bsop_w == .Xor || bsop_w == .AndNot || bsop_w == .Eq || bsop_w == .Ne ||
			   bsop_w == .Lt || bsop_w == .Le || bsop_w == .Gt || bsop_w == .Ge {
				emit_bitset_wide_binary(p, expr)
				return
			}
		}
		if (left_kind == .String || left_kind == .Slice || left_kind == .Any || left_kind == .Dynamic || left_kind == .Map || left_kind == .Soa_Pointer || (left_kind == .Soa && types.type_has_nil(&p.m.program.types, expr.left.type))) && (expr.left.kind == .Nil_Literal || expr.right.kind == .Nil_Literal) {
			emit_nil_header_comparison(p, expr)
			return
		}
		if left_kind == .Soa_Pointer && (expr.binary_op == .Eq || expr.binary_op == .Ne) {
			// A #soa pointer is the pair (base, index): both words take part
			// in equality (unlike nil comparison, which only looks at base).
			l_slot := alloc_temp(p, 16)
			emit_expr(p, expr.left)
			mov_r64_r64(e, .RCX, .RAX)
			lea_r64_m64(e, .RDX, .RBP, -i32(l_slot))
			mov_r64_m64(e, .RAX, .RCX, 0)
			mov_m64_r64(e, .RDX, 0, .RAX)
			mov_r64_m64(e, .RAX, .RCX, 8)
			mov_m64_r64(e, .RDX, 8, .RAX)
			emit_expr(p, expr.right)
			mov_r64_r64(e, .RCX, .RAX)
			lea_r64_m64(e, .RDX, .RBP, -i32(l_slot))
			mov_r64_m64(e, .RAX, .RDX, 0)
			cmp_r64_m64(e, .RCX, 0, .RAX)
			neq_l := new_label(p)
			emit_jcc(p, .NE, neq_l)
			mov_r64_m64(e, .RAX, .RDX, 8)
			cmp_r64_m64(e, .RCX, 8, .RAX)
			bind_label(p, neq_l)
			emit_bool_from_flags(e, .E if expr.binary_op == .Eq else .NE)
			return
		}
		if left_kind == .Any && (expr.binary_op == .Eq || expr.binary_op == .Ne) && expr.left.kind != .Nil_Literal && expr.right.kind != .Nil_Literal {
			emit_any_equality(p, expr)
			return
		}
		if left_kind == .CString && (types.kind_of(&p.m.program.types, expr.right.type) == .CString || expr.right.kind == .Nil_Literal) && expr.binary_op != .In && expr.binary_op != .Not_In {
			emit_cstring_comparison(p, expr)
			return
		}
		if left_kind == .String && expr.binary_op != .In && expr.binary_op != .Not_In {
			if expr.binary_op == .Add {
				emit_string_concat(p, expr)
			} else {
				emit_string_comparison(p, expr)
			}
			return
		}
		if expr.binary_op == .In || expr.binary_op == .Not_In {
			if is_map_expr_type(&p.m.program.types, expr.right.type) {
				swapped_in := expr^
				swapped_in.left = expr.right
				swapped_in.right = expr.left
				emit_map_index_found(p, &swapped_in)
				if expr.binary_op == .Not_In {
					mov_r32_imm32(e, .RCX, 1)
					xor_r64_r64(e, .RAX, .RCX)
				}
				break
			}
			right_size_in := types.size_of(&p.m.program.types, expr.right.type)
			temp_off := alloc_temp(p, right_size_in if right_size_in > 8 else 8)
			emit_expr(p, expr.right)
			emit_store_value_at_rbp(p, expr.right.type, -i32(temp_off))
			emit_expr(p, expr.left)
			if types.kind_of(&p.m.program.types, expr.right.type) == .Bit_Set {
				lower_in_b := types.info_of(&p.m.program.types, expr.right.type).bitset_lower
				if lower_in_b > 0 {
					sub_r64_imm32(e, .RAX, u32(lower_in_b))
				} else if lower_in_b < 0 {
					add_r64_imm32(e, .RAX, u32(-lower_in_b))
				}
			}
			mov_r64_r64(e, .RCX, .RAX)
			if types.kind_of(&p.m.program.types, expr.right.type) == .Bit_Set {
				// Test bit RCX of the set whatever its backing width: index
				// the backing bytes (little endian) instead of assuming the
				// set fits in one or two machine words.
				absent_in_l := new_label(p)
				done_in_l := new_label(p)
				cmp_r64_imm32(e, .RCX, u32(right_size_in * 8))
				emit_jcc(p, .AE, absent_in_l)
				lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				mov_r64_r64(e, .RDX, .RCX)
				shr_r64_imm8(e, .RDX, 3)
				// The temp holds the memory image: for BE backings the
				// byte index mirrors (whole value for scalar backings,
				// within each element for array backings).
				emit_bitset_be_byte_index(p, expr.right.type, .RDX)
				add_r64_r64(e, .RAX, .RDX)
				movzx_r64_m8(e, .RAX, .RAX, 0)
				and_r64_imm32(e, .RCX, 7)
				shr_r64_cl(e, .RAX)
				and_r64_imm32(e, .RAX, 1)
				emit_jmp(p, done_in_l)
				bind_label(p, absent_in_l)
				xor_r32_r32(e, .RAX, .RAX)
				bind_label(p, done_in_l)
			} else {
				emit_load_value_from_rbp(p, expr.right.type, -i32(temp_off))
				shr_r64_cl(e, .RAX)
				and_r64_imm32(e, .RAX, 1)
			}
			if expr.binary_op == .Not_In {
				mov_r32_imm32(e, .RCX, 1)
				xor_r64_r64(e, .RAX, .RCX)
			}
			break
		}
		if (expr.binary_op == .Eq || expr.binary_op == .Ne) && types.kind_of(&p.m.program.types, expr.left.type) == .Union {
			emit_union_equality(p, expr)
			break
		}
		if (expr.binary_op == .Eq || expr.binary_op == .Ne) && (types.kind_of(&p.m.program.types, expr.left.type) == .Array || types.kind_of(&p.m.program.types, expr.right.type) == .Array || types.kind_of(&p.m.program.types, expr.left.type) == .Struct || types.is_quaternion(&p.m.program.types, expr.left.type) || types.is_quaternion(&p.m.program.types, expr.right.type) || types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Matrix || types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.right.type)) == .Matrix) {
			emit_array_equality(p, expr)
			break
		}
		if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) == .Matrix || types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.right.type)) == .Matrix {
			emit_matrix_binary(p, expr)
			break
		}
		if types.is_simd(&p.m.program.types, expr.left.type) {
			emit_simd_binary(p, expr)
			break
		}
		if types.kind_of(&p.m.program.types, expr.left.type) == .Array {
			emit_array_binary(p, expr)
			break
		}
		if types.is_quaternion(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.left.type)) || types.is_quaternion(&p.m.program.types, strip_distinct_mat(&p.m.program.types, expr.right.type)) {
			emit_quaternion_binary(p, expr)
			break
		}
		if left_kind == .F16 {
			emit_f16_binary(p, expr)
			break
		}
		if types.is_complex(&p.m.program.types, expr.left.type) {
			emit_complex_binary(p, expr)
			break
		}
		if types.is_float(&p.m.program.types, expr.left.type) {
			emit_float_binary(p, expr)
			break
		}
		if expr.right.kind == .Int_Literal && emit_binary_const_right(p, expr, left_kind, want_flags) {
			break
		}
		// `x == nil` / `x != nil` on a single-word pointer-like value: test it
		// directly instead of staging a zero through the operand machinery.
		if (expr.binary_op == .Eq || expr.binary_op == .Ne) && (expr.left.kind == .Nil_Literal || expr.right.kind == .Nil_Literal) {
			non_nil := expr.left
			if expr.left.kind == .Nil_Literal && expr.right.kind != .Nil_Literal {
				non_nil = expr.right
			}
			nk := types.kind_of(&p.m.program.types, non_nil.type)
			if nk == .Pointer || nk == .Multi_Pointer || nk == .Procedure || nk == .Rawptr || nk == .CString {
				emit_expr(p, non_nil)
				test_r64_r64(e, .RAX, .RAX)
				cond := Condition.E if expr.binary_op == .Eq else Condition.NE
				if want_flags {
					p.pending_cc = cond
					p.pending_cc_valid = true
				} else {
					emit_bool_from_flags(e, cond)
				}
				break
			}
		}
		switch expr.binary_op {
		case .Min, .Max:
			unreachable()
		case .In, .Not_In:
			unreachable()
		case .LAnd:
			end := new_label(p)
			emit_expr(p, expr.left)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, end)
			emit_expr(p, expr.right)
			bind_label(p, end)

		case .LOr:
			end := new_label(p)
			emit_expr(p, expr.left)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .NE, end)
			emit_expr(p, expr.right)
			bind_label(p, end)

		case .Add, .Sub, .Mul, .Quo, .Rem, .And, .Or, .Xor, .AndNot, .Shl, .Shr, .Mod,
		     .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			emit_expr(p, expr.left)
			// The right operand ends up in `rhs` (RCX by default).
			rhs := Reg.RCX
			// A plain slot operand for the ALU/compare is read as a memory
			// operand instead: no register load at all. Excluded where the
			// value is needed in RCX itself (shifts, division) or where the
			// comparison path transforms the operands (bit sets, booleans).
			rhs_mem: i32 = 0
			rhs_is_mem := false
			{
				mem_op := false
				#partial switch expr.binary_op {
				case .Add, .Sub, .And, .Or, .Xor, .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
					mem_op = true
				}
				if left_kind == .Bit_Set {
					mem_op = false
				}
				if mem_op && (expr.binary_op == .Eq || expr.binary_op == .Ne) && bool_like_type(&p.m.program.types, expr.left.type) {
					mem_op = false
				}
				if mem_op && expr.binary_op == .Sub && (left_kind == .Pointer || left_kind == .Multi_Pointer) && expr.left.type == expr.right.type {
					// Element distance: the pointer difference divides by
					// the element size, which needs the value in a register.
					mem_op = false
				}
				if mem_op {
					if d, w, ok := simple_slot_operand(p, expr.right); ok {
						is_cmp := false
						#partial switch expr.binary_op {
						case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
							is_cmp = true
						}
						// A 64-bit compare reads the whole slot; a 32-bit
						// leaf load would have zero-extended first.
						if !is_cmp || w {
							rhs_mem = d
							rhs_is_mem = true
						}
					}
				}
			}
			if rhs_is_mem {
				// nothing to load
			} else if !emit_simple_operand_to_reg(p, expr.right, .RCX) {
				if p.m.backend == .Direct && p.stage_depth == 0 && p.rbx_save_offset > 0 && !expr_can_clobber_stage(p, expr.right) {
					// Stage the left value in RBX: it survives the right
					// operand's evaluation (callee-saved, pushes/pops itself
					// around its few internal uses) without stack traffic.
					p.stage_depth += 1
					mov_r64_r64(e, .RBX, .RAX)
					emit_expr(p, expr.right)
					p.stage_depth -= 1
					#partial switch expr.binary_op {
					case .Add, .Mul, .And, .Or, .Xor, .Eq, .Ne:
						// Commutative: the left value stays in RBX and is
						// read as the second operand directly.
						rhs = .RBX
					case:
						// Order matters: bring the right value to RCX and
						// the left back to RAX, exactly like the pop path.
						mov_r64_r64(e, .RCX, .RAX)
						mov_r64_r64(e, .RAX, .RBX)
					}
				} else {
					push_rax(p)
					emit_expr(p, expr.right)
					#partial switch expr.binary_op {
					case .Add, .Mul, .And, .Or, .Xor, .Eq, .Ne:
						// Commutative: the left value can come back in RCX
						// instead of moving the right one there.
						pop_reg(p, .RCX)
					case:
						mov_r64_r64(e, .RCX, .RAX)
						pop_reg(p, .RAX)
					}
				}
			}

			int_signed := is_signed_int_kind(left_kind)
			// Shifts and division read their operand from RCX specifically.
			#partial switch expr.binary_op {
			case .Shl, .Shr, .Quo, .Rem, .Mod:
				if rhs != .RCX {
					mov_r64_r64(e, .RCX, rhs)
				}
			}
			switch expr.binary_op {
			case .Add:
				if left_kind == .Bit_Set {
					or_r64_r64(e, .RAX, rhs)
				} else if rhs_is_mem {
					emit_int_alu_mem(p, 0, left_kind, .RBP, rhs_mem)
				} else {
					emit_int_alu_norm_src(p, 0, left_kind, rhs)
				}
			case .Sub:
				if left_kind == .Bit_Set {
					not_r64(e, rhs)
					and_r64_r64(e, .RAX, rhs)
					break
				}
				if (left_kind == .Pointer || left_kind == .Multi_Pointer) && expr.left.type == expr.right.type {
					sub_r64_r64(e, .RAX, rhs)
					stride_pd := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, expr.left.type))
					if stride_pd > 1 {
						mov_r64_imm64(e, .R8, u64(stride_pd))
						cqo(e)
						idiv_r64(e, .R8)
					}
				} else if rhs_is_mem {
					emit_int_alu_mem(p, 5, left_kind, .RBP, rhs_mem)
				} else {
					emit_int_alu_norm(p, 5, left_kind)
				}
			case .Mul:
				if left_kind == .U32 {
					imul_r32_r32(e, .RAX, rhs)
				} else {
					imul_r64_r64(e, .RAX, rhs)
					if is_int_scalar_kind(left_kind) { emit_normalize_rax(e, left_kind) }
				}
			case .Quo:
				q_done := new_label(p)
				emit_int_div_guard(p, .Quo, q_done)
				if int_signed {
					// min(T) / -1 wraps to min(T) (Odin's arithmetic wraps);
					// idiv would raise #DE for the one overflowing case.
					q_norm := new_label(p)
					cmp_r64_imm32(e, .RCX, 0xFFFF_FFFF)
					emit_jcc(p, .NE, q_norm)
					neg_r64(e, .RAX)
					emit_jmp(p, q_done)
					bind_label(p, q_norm)
					cqo(e)
					idiv_r64(e, .RCX)
				} else {
					xor_r32_r32(e, .RDX, .RDX)
					div_r64(e, .RCX)
				}
				bind_label(p, q_done)
				if is_int_scalar_kind(left_kind) { emit_normalize_rax(e, left_kind) }
			case .Rem:
				r_done := new_label(p)
				emit_int_div_guard(p, .Rem, r_done)
				if int_signed {
					r_norm := new_label(p)
					cmp_r64_imm32(e, .RCX, 0xFFFF_FFFF)
					emit_jcc(p, .NE, r_norm)
					xor_r32_r32(e, .RAX, .RAX)
					emit_jmp(p, r_done)
					bind_label(p, r_norm)
					cqo(e)
					idiv_r64(e, .RCX)
					mov_r64_r64(e, .RAX, .RDX)
				} else {
					xor_r32_r32(e, .RDX, .RDX)
					div_r64(e, .RCX)
					mov_r64_r64(e, .RAX, .RDX)
				}
				bind_label(p, r_done)
				if is_int_scalar_kind(left_kind) { emit_normalize_rax(e, left_kind) }
			case .Mod:
				m_done := new_label(p)
				emit_int_div_guard(p, .Mod, m_done)
				if int_signed {
					m_norm := new_label(p)
					cmp_r64_imm32(e, .RCX, 0xFFFF_FFFF)
					emit_jcc(p, .NE, m_norm)
					xor_r32_r32(e, .RAX, .RAX)
					emit_jmp(p, m_done)
					bind_label(p, m_norm)
					cqo(e)
					idiv_r64(e, .RCX)
					mov_r64_r64(e, .RAX, .RDX)
				} else {
					xor_r32_r32(e, .RDX, .RDX)
					div_r64(e, .RCX)
					mov_r64_r64(e, .RAX, .RDX)
				}
				bind_label(p, m_done)
				{
					mod_done := new_label(p)
					test_r64_r64(e, .RAX, .RAX)
					emit_jcc(p, .E, mod_done)
					// For unsigned operands `%%` is `%`: no floor adjustment.
					if int_signed {
						mov_r64_r64(e, .RDX, .RAX)
						xor_r64_r64(e, .RDX, .RCX)
						emit_jcc(p, .GE, mod_done)
						add_r64_r64(e, .RAX, .RCX)
					}
					bind_label(p, mod_done)
				}
				if is_int_scalar_kind(left_kind) { emit_normalize_rax(e, left_kind) }
			case .And:
				if rhs_is_mem {
					emit_int_alu_mem(p, 4, left_kind, .RBP, rhs_mem)
				} else {
					emit_int_alu_norm_src(p, 4, left_kind, rhs)
				}
			case .AndNot:
				not_r64(e, rhs)
				and_r64_r64(e, .RAX, rhs)
				if is_int_scalar_kind(left_kind) { emit_normalize_rax(e, left_kind) }
			case .Or:
				if rhs_is_mem {
					emit_int_alu_mem(p, 1, left_kind, .RBP, rhs_mem)
				} else {
					emit_int_alu_norm_src(p, 1, left_kind, rhs)
				}
			case .Xor:
				if rhs_is_mem {
					emit_int_alu_mem(p, 6, left_kind, .RBP, rhs_mem)
				} else {
					emit_int_alu_norm_src(p, 6, left_kind, rhs)
				}
			case .Shl:
				emit_shift_checked(p, left_kind, true)
				if is_int_scalar_kind(left_kind) && left_kind != .U32 { emit_normalize_rax(e, left_kind) }
			case .Shr:
				emit_shift_checked(p, left_kind, false)
			case .Not_In:
				unreachable()
			case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
				if rhs != .RCX {
					mov_r64_r64(e, .RCX, rhs)
				}
				if left_kind == .Bit_Set && expr.binary_op != .Eq && expr.binary_op != .Ne {
					emit_bitset_compare(p, expr)
					break
				}
				if expr.binary_op == .Eq || expr.binary_op == .Ne {
					// A boolean compares by truthiness (any non-zero payload
					// is true), not by its raw payload.
					if bool_like_type(&p.m.program.types, expr.left.type) {
						test_r64_r64(e, .RCX, .RCX)
						emit_bool_from_flags_r11(e, .NE)
						test_r64_r64(e, .RAX, .RAX)
						emit_bool_from_flags(e, .NE)
						mov_r64_r64(e, .RCX, .R11)
					}
				}
				if rhs_is_mem {
					emit_mem_op(e, 0x3B, .RAX, .RBP, rhs_mem, true)
				} else {
					cmp_r64_r64(e, .RAX, .RCX)
				}
				cond: Condition
				#partial switch expr.binary_op {
				case .Eq: cond = .E
				case .Ne: cond = .NE
				case .Lt: cond = int_signed ? .L : .B
				case .Le: cond = int_signed ? .LE : .BE
				case .Gt: cond = int_signed ? .G : .A
				case .Ge: cond = int_signed ? .GE : .AE
				}
				if want_flags {
					// The consumer branches: leave the flags live.
					p.pending_cc = cond
					p.pending_cc_valid = true
				} else {
					emit_bool_from_flags(e, cond)
				}
			case .Min, .Max:
				unreachable()
			case .LAnd, .LOr, .In:
				unreachable()
			}
		}

	case .Transmute:
		src_kind := types.kind_of(&p.m.program.types, expr.left.type)
		dst_kind := types.kind_of(&p.m.program.types, expr.type)
		dst_agg := is_aggregate_type(p, expr.type)
		src_agg := is_aggregate_type(p, expr.left.type)
		if dst_agg {
			size_t := types.size_of(&p.m.program.types, expr.type)
			temp_off := alloc_temp(p, size_t)
			if src_agg {
				emit_expr(p, expr.left)
				emit_copy_bytes_to(e, size_t, .RBP, -i32(temp_off))
			} else {
				emit_expr(p, expr.left)
				emit_store_value_at_rbp(p, expr.left.type, -i32(temp_off))
			}
			lea_r64_m64(e, .RAX, .RBP, -i32(temp_off))
		} else if src_agg {
			emit_expr(p, expr.left)
			emit_load_at_rax(p, expr.type)
		} else {
			emit_expr(p, expr.left)
			src_be := effective_endian(&p.m.program.types, expr.left.type) == 2
			dst_be := effective_endian(&p.m.program.types, expr.type) == 2
			swap_tid := expr.type if dst_be else expr.left.type
			if src_be != dst_be && is_float_kind(dst_kind) && !is_float_kind(src_kind) {
				emit_endian_mem_swap(p, swap_tid)
			}
			if src_kind == .F64 && dst_kind != .F64 {
				movq_r64_xmm(e, .RAX, .XMM0)
			} else if src_kind != .F64 && dst_kind == .F64 {
				movq_xmm_r64(e, .XMM0, .RAX)
			} else if src_kind == .F32 && dst_kind != .F32 {
				movd_r32_xmm(e, .RAX, .XMM0)
			} else if src_kind != .F32 && dst_kind == .F32 {
				movd_xmm_r32(e, .XMM0, .RAX)
			}
			if src_be != dst_be {
				if is_float_kind(src_kind) && is_float_kind(dst_kind) {
					if src_kind == .F32 {
						movd_r32_xmm(e, .RAX, .XMM0)
						emit_endian_mem_swap(p, swap_tid)
						movd_xmm_r32(e, .XMM0, .RAX)
					} else {
						movq_r64_xmm(e, .RAX, .XMM0)
						emit_endian_mem_swap(p, swap_tid)
						movq_xmm_r64(e, .XMM0, .RAX)
					}
				} else if !is_float_kind(dst_kind) {
					emit_endian_mem_swap(p, swap_tid)
				}
			}
			if is_int_scalar_kind(dst_kind) {
				emit_normalize_rax(e, dst_kind)
			}
		}

	case .Assert:
		ok_label := new_label(p)
		emit_cond_branch(p, expr.left, ok_label, true)
		loc_expr: ^checked.Expr = expr.args[0] if len(expr.args) > 0 else nil
		if !emit_assert_fail(p, expr.right, loc_expr) {
			if expr.right != nil && expr.right.kind == .String_Literal {
				emit_abort_with_message(p, expr.right.string_bytes)
			} else {
				emit_abort_with_message(p, transmute([]u8)string("odinc: assertion failed\n"))
			}
		}
		bind_label(p, ok_label)

	case .Panic:
		loc_expr_p: ^checked.Expr = expr.args[0] if len(expr.args) > 0 else nil
		if !emit_panic_fail(p, expr.left, loc_expr_p) {
			if expr.left != nil && expr.left.kind == .String_Literal {
				emit_abort_with_message(p, expr.left.string_bytes)
			} else {
				emit_abort_with_message(p, transmute([]u8)string("odinc: panic\n"))
			}
		}

	case .Trap:
		ud2(e)
	}
}

// defer_context_info locates this procedure's implicit context slot: the
// rbp displacement of its first byte and its size in bytes. It is the slot
// a deferred statement must observe as of its defer statement.
@(private)
defer_context_info :: proc(p: ^Proc_Builder) -> (disp: i32, size: int, ok: bool) {
	if p.procedure == nil || p.procedure.context_local < 0 || p.procedure.context_local >= len(p.local_offsets) {
		return 0, 0, false
	}
	ctx_type := p.procedure.locals[p.procedure.context_local].type
	size = types.size_of(&p.m.program.types, ctx_type)
	if size <= 0 {
		return 0, 0, false
	}
	return local_disp_of(p, p.procedure.context_local), size, true
}

// emit_copy_rbp_slots copies size bytes between two rbp-relative slots.
// (The copy clobbers rax/rcx/r8/xmm15 in its rep movsb and XMM forms; the
// callers below treat those registers as dead or preserve them.)
@(private)
emit_copy_rbp_slots :: proc(p: ^Proc_Builder, dst, src: i32, size: int) {
	emit_copy_rbp_to_rbp(&p.m.e, src, dst, size)
}

// register_defer queues a deferred statement, capturing the current
// context into a frame temp first: Odin defers run with the context as it
// was at the defer statement (the reference backend restores its context
// stack per defer), so a later `context.allocator = ...` (or any other
// context field write) in the same scope must not change what the
// deferred statement observes.
@(private)
register_defer :: proc(p: ^Proc_Builder, stmt: ^checked.Stmt, mid_expression := false) {
	append(&p.defers, stmt)
	ctx_off := 0
	if disp, size, ok := defer_context_info(p); ok {
		ctx_off = alloc_temp(p, size)
		// Executed when the defer runs at scope exit, not in this statement.
		pin_temp(p, ctx_off)
		e := &p.m.e
		if mid_expression {
			// The copy clobbers r8/xmm15 (emit_copy_bytes scratch). The
			// @(deferred_*) registration site is mid-expression (rax can
			// address the call's result temp), so preserve the scratch set.
			push_r64(e, .RAX)
			push_r64(e, .RCX)
			push_r64(e, .R8)
			sub_r64_imm32(e, .RSP, 16)
			movups_m128_xmm(e, .RSP, 0, .XMM6)
			emit_copy_rbp_slots(p, -i32(ctx_off), disp, size)
			movups_xmm_m128(e, .XMM6, .RSP, 0)
			add_r64_imm32(e, .RSP, 16)
			pop_r64(e, .R8)
			pop_r64(e, .RCX)
			pop_r64(e, .RAX)
		} else {
			// A plain defer statement is a statement boundary: the scratch
			// registers hold nothing live, so the copy may use them freely.
			emit_copy_rbp_slots(p, -i32(ctx_off), disp, size)
		}
	}
	append(&p.defer_ctx_offs, ctx_off)
}

@(private)
execute_defer :: proc(p: ^Proc_Builder, stmt: ^checked.Stmt, ctx_off: int = 0) {
	// Run the deferred statement with the context captured at its defer
	// statement, then restore the context in effect at this exit point.
	disp, size, swapped := i32(0), 0, false
	saved_off := 0
	if ctx_off > 0 {
		if d, s, ok := defer_context_info(p); ok {
			disp, size, swapped = d, s, true
			saved_off = alloc_temp(p, size)
			emit_copy_rbp_slots(p, -i32(saved_off), disp, size)
			emit_copy_rbp_slots(p, disp, -i32(ctx_off), size)
		}
	}
	if stmt.expr != nil {
		emit_expr(p, stmt.expr)
	} else {
		mark := len(p.defers)
		for s in stmt.body {
			emit_stmt(p, s)
		}
		// Defers registered inside a deferred block run in LIFO order when that
		// block finishes executing.
		emit_and_pop_defers(p, mark)
	}
	if swapped {
		emit_copy_rbp_slots(p, disp, -i32(saved_off), size)
	}
}

// Emit active defers above mark in LIFO order without removing them from the
// compile-time list. Used by return/break/continue, where emission continues
// for other control-flow paths. `branch_pos` is the position of the branch
// statement, read by `#branch_location` (-1 when unknown).
@(private)
emit_defers_above :: proc(p: ^Proc_Builder, mark: int, branch_pos: int = -1) {
	prev_pos := p.branch_pos
	prev_valid := p.branch_pos_valid
	if branch_pos >= 0 {
		p.branch_pos = branch_pos
		p.branch_pos_valid = true
	}
	defer {
		p.branch_pos = prev_pos
		p.branch_pos_valid = prev_valid
	}
	count := len(p.defers)
	for i := count - 1; i >= mark; i -= 1 {
		execute_defer(p, p.defers[i], p.defer_ctx_offs[i])
	}
}

// Emit active defers above mark in LIFO order and remove them from the
// compile-time list. Used when a lexical scope exits normally.
@(private)
emit_and_pop_defers :: proc(p: ^Proc_Builder, mark: int) {
	for len(p.defers) > mark {
		idx := len(p.defers) - 1
		d := p.defers[idx]
		ctx_off := p.defer_ctx_offs[idx]
		resize(&p.defers, idx)
		resize(&p.defer_ctx_offs, idx)
		execute_defer(p, d, ctx_off)
	}
}

@(private)
append_error_type :: proc(tt: ^types.Table) -> types.ID {
	if ae := types.find_by_suffix(tt, "$Allocator_Error"); ae != types.INVALID {
		return ae
	}
	return types.RAWPTR
}

@(private)
call_return_type_at :: proc(p: ^Proc_Builder, e: ^checked.Expr, index: int) -> types.ID {
	if e.kind == .Index && e.left != nil && types.kind_of(&p.m.program.types, e.left.type) == .Map {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Append {
		return types.INT if index == 0 else append_error_type(&p.m.program.types)
	}
	if e.kind == .Make && e.or_index == 1 {
		return e.type if index == 0 else append_error_type(&p.m.program.types)
	}
	if e.kind == .New_Alloc {
		return e.type if index == 0 else append_error_type(&p.m.program.types)
	}
	if e.kind == .Overflow_Op {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Pop && e.or_index == 1 {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Simd_Deinterleave {
		return types.add_simd(&p.m.program.types, types.elem_of(&p.m.program.types, e.left.type), types.info_of(&p.m.program.types, e.left.type).array_len / e.or_index)
	}
	if e.kind == .Soa_Unzip {
		rts_su := types.soa_unzip_result_types(&p.m.program.types, strip_distinct_mat(&p.m.program.types, e.left.type))
		defer delete(rts_su)
		if index >= 0 && index < len(rts_su) {
			return rts_su[index]
		}
		return types.VOID
	}
	if e.kind == .Type_Assert {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Address_Of && e.or_index == 1 {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Atomic && e.or_index == 6 {
		return e.type if index == 0 else types.BOOL
	}
	if e.kind == .Free {
		return e.type
	}
	if e.kind == .Conversion || e.kind == .Transmute {
		return e.type
	}
	if e.callee >= 0 {
		rets_b := p.m.program.procs[e.callee].returns
		if index < 0 || index >= len(rets_b) {
			return types.VOID
		}
		return rets_b[index].type
	}
	pd := types.proc_data(&p.m.program.types, e.left.type)
	return pd.returns[index]
}

@(private)
emit_overflow_compute128 :: proc(p: ^Proc_Builder, call: ^checked.Expr, want_flag: bool) {
	e := &p.m.e
	tt := &p.m.program.types
	tk := types.kind_of(tt, call.type)
	signed128 := tk == .I128 || is_signed_int_kind(tk)
	t1 := alloc_temp(p, 16)
	t2 := alloc_temp(p, 16)
	res := alloc_temp(p, 16)
	emit_expr(p, call.args[0])
	mov_m64_r64(e, .RBP, -i32(t1), .RAX)
	mov_m64_r64(e, .RBP, -i32(t1) + 8, .RDX)
	emit_expr(p, call.args[1])
	mov_m64_r64(e, .RBP, -i32(t2), .RAX)
	mov_m64_r64(e, .RBP, -i32(t2) + 8, .RDX)
	xor_r32_r32(e, .R11, .R11)
	switch call.or_index {
	case 0:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		add_r64_r64(e, .RAX, .RCX)
		mov_m64_r64(e, .RBP, -i32(res), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		adc_r64_r64(e, .RAX, .RCX)
		mov_m64_r64(e, .RBP, -i32(res) + 8, .RAX)
		if want_flag {
			ov_l := new_label(p)
			done_l := new_label(p)
			if signed128 {
				// Overflow iff sign(a)==sign(b) && sign(r)!=sign(a).
				mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
				mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
				xor_r64_r64(e, .RAX, .RCX)
				noov_l := new_label(p)
				emit_jcc(p, .S, noov_l)
				mov_r64_m64(e, .RAX, .RBP, -i32(res) + 8)
				mov_r64_m64(e, .RCX, .RBP, -i32(t1) + 8)
				xor_r64_r64(e, .RAX, .RCX)
				emit_jcc(p, .S, ov_l)
				emit_jmp(p, done_l)
				bind_label(p, noov_l)
				emit_jmp(p, done_l)
			} else {
				emit_jcc(p, .B, ov_l)
				emit_jmp(p, done_l)
			}
			bind_label(p, ov_l)
			mov_r32_imm32(e, .R11, 1)
			bind_label(p, done_l)
		}
	case 1:
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		sub_r64_r64(e, .RAX, .RCX)
		mov_m64_r64(e, .RBP, -i32(res), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		sbb_r64_r64(e, .RAX, .RCX)
		mov_m64_r64(e, .RBP, -i32(res) + 8, .RAX)
		if want_flag {
			ov_l := new_label(p)
			done_l := new_label(p)
			if signed128 {
				// Overflow iff sign(a)!=sign(b) && sign(r)!=sign(a).
				mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
				mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
				xor_r64_r64(e, .RAX, .RCX)
				noov_l := new_label(p)
				emit_jcc(p, .NS, noov_l)
				mov_r64_m64(e, .RAX, .RBP, -i32(res) + 8)
				mov_r64_m64(e, .RCX, .RBP, -i32(t1) + 8)
				xor_r64_r64(e, .RAX, .RCX)
				emit_jcc(p, .S, ov_l)
				emit_jmp(p, done_l)
				bind_label(p, noov_l)
				emit_jmp(p, done_l)
			} else {
				emit_jcc(p, .B, ov_l)
				emit_jmp(p, done_l)
			}
			bind_label(p, ov_l)
			mov_r32_imm32(e, .R11, 1)
			bind_label(p, done_l)
		}
	case 2:
		// Wrapped 128-bit product (low 128 bits; same for signed/unsigned).
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		mul_r64(e, .RCX)
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_r64(e, .R9, .RDX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1))
		mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
		imul_r64_r64(e, .RAX, .RCX)
		add_r64_r64(e, .R9, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
		mov_r64_m64(e, .RCX, .RBP, -i32(t2))
		imul_r64_r64(e, .RAX, .RCX)
		add_r64_r64(e, .R9, .RAX)
		mov_m64_r64(e, .RBP, -i32(res), .R8)
		mov_m64_r64(e, .RBP, -i32(res) + 8, .R9)
		if want_flag {
			// Overflow iff a != 0 and (wrapped_product / a) != b, using the
			// software 128-bit divmod on copies (it is destructive).
			ov_l := new_label(p)
			done_l := new_label(p)
			mov_r64_m64(e, .RAX, .RBP, -i32(t1))
			mov_r64_m64(e, .RCX, .RBP, -i32(t1) + 8)
			or_r64_r64(e, .RAX, .RCX)
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, done_l)
			d1 := alloc_temp(p, 16)
			d2 := alloc_temp(p, 16)
			mov_r64_m64(e, .RAX, .RBP, -i32(res))
			mov_m64_r64(e, .RBP, -i32(d1), .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(res) + 8)
			mov_m64_r64(e, .RBP, -i32(d1) + 8, .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(t1))
			mov_m64_r64(e, .RBP, -i32(d2), .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(t1) + 8)
			mov_m64_r64(e, .RBP, -i32(d2) + 8, .RAX)
			emit_int128_divmod_slots(p, .Quo, signed128, d1, d2)
			xor_r32_r32(e, .R11, .R11)
			mov_r64_m64(e, .RCX, .RBP, -i32(t2))
			xor_r64_r64(e, .RAX, .RCX)
			mov_r64_r64(e, .R8, .RAX)
			mov_r64_m64(e, .RCX, .RBP, -i32(t2) + 8)
			xor_r64_r64(e, .RDX, .RCX)
			or_r64_r64(e, .R8, .RDX)
			test_r64_r64(e, .R8, .R8)
			emit_jcc(p, .NE, ov_l)
			emit_jmp(p, done_l)
			bind_label(p, ov_l)
			mov_r32_imm32(e, .R11, 1)
			bind_label(p, done_l)
		}
	}
	mov_r64_m64(e, .RAX, .RBP, -i32(res))
	mov_r64_m64(e, .RDX, .RBP, -i32(res) + 8)
}

@(private)
emit_overflow_compute :: proc(p: ^Proc_Builder, call: ^checked.Expr, want_flag: bool) {
	e := &p.m.e
	tt := &p.m.program.types
	tk := types.kind_of(tt, call.type)
	if types.size_of(tt, call.type) == 16 && (tk == .I128 || tk == .U128) {
		emit_overflow_compute128(p, call, want_flag)
		return
	}
	emit_expr(p, call.args[0])
	push_rax(p)
	emit_expr(p, call.args[1])
	mov_r64_r64(e, .RCX, .RAX)
	pop_reg(p, .RAX)
	bw := types.size_of(tt, call.type) * 8
	unsigned_mul64 := want_flag && call.or_index == 2 && bw >= 64 && !is_signed_int_kind(tk)
	// For unsigned 64-bit add/sub the overflow flag is exactly CF, so setb
	// materializes it without a compare, a branch or the r8/r9/r10 saves.
	fast_carry := want_flag && bw == 64 && is_int_scalar_kind(tk) && !is_signed_int_kind(tk) && (call.or_index == 0 || call.or_index == 1)
	if !fast_carry {
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_r64(e, .R9, .RCX)
		xor_r32_r32(e, .R11, .R11)
	}
	switch call.or_index {
	case 0: add_r64_r64(e, .RAX, .RCX)
	case 1: sub_r64_r64(e, .RAX, .RCX)
	case 2:
		if unsigned_mul64 {
			mul_r64(e, .RCX)
		} else {
			imul_r64_r64(e, .RAX, .RCX)
		}
	}
	if fast_carry {
		// CF holds the carry/borrow of the add/sub just emitted.
		emit_bool_from_flags_r11(e, .B)
		return
	}
	mov_r64_r64(e, .R10, .RAX)
	if want_flag {
		ov_l := new_label(p)
		done_l := new_label(p)
		if bw < 64 {
			if is_int_scalar_kind(tk) { emit_normalize_rax(e, tk) }
			cmp_r64_r64(e, .RAX, .R10)
			emit_jcc(p, .NE, ov_l)
		} else {
			if call.or_index == 2 {
				if unsigned_mul64 {
					test_r64_r64(e, .RDX, .RDX)
					emit_jcc(p, .NE, ov_l)
				} else {
					// imul's OF flag is still live: mov above preserves flags.
					emit_jcc(p, .O, ov_l)
				}
			} else if is_signed_int_kind(tk) {
				// add: sign(a)==sign(b) && sign(r)!=sign(a); sub: sign(a)!=sign(b) && sign(r)!=sign(a)
				mov_r64_r64(e, .RAX, .R8)
				xor_r64_r64(e, .RAX, .R9)
				js_noov := new_label(p)
				if call.or_index == 0 {
					emit_jcc(p, .S, js_noov)
				} else {
					emit_jcc(p, .NS, js_noov)
				}
				mov_r64_r64(e, .RAX, .R10)
				xor_r64_r64(e, .RAX, .R8)
				emit_jcc(p, .S, ov_l)
				bind_label(p, js_noov)
				mov_r64_r64(e, .RAX, .R10)
			} else {
				// unsigned 64-bit add/sub carry/borrow
				if call.or_index == 0 {
					cmp_r64_r64(e, .R10, .R8)
					emit_jcc(p, .B, ov_l)
				} else {
					cmp_r64_r64(e, .R8, .R9)
					emit_jcc(p, .B, ov_l)
				}
			}
		}
		emit_jmp(p, done_l)
		bind_label(p, ov_l)
		if bw >= 64 && is_signed_int_kind(tk) && (call.or_index == 0 || call.or_index == 1) {
			mov_r64_r64(e, .RAX, .R10)
		}
		mov_r64_imm64(e, .R11, 1)
		bind_label(p, done_l)
	}
}

@(private)
emit_overflow_multi :: proc(p: ^Proc_Builder, call: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	rets := make([dynamic]checked.Return_Info, 0, 2)
	defer delete(rets)
	append(&rets, checked.Return_Info{type = call.type, local = -1})
	append(&rets, checked.Return_Info{type = types.BOOL, local = -1})
	buf_off := alloc_temp(p, return_buffer_size(tt, rets[:]))
	cursor := 0
	val_slot := return_slot_offset(tt, call.type, &cursor)
	bool_slot := return_slot_offset(tt, types.BOOL, &cursor)
	emit_overflow_compute(p, call, true)
	if is_int_scalar_kind(types.kind_of(tt, call.type)) && types.size_of(tt, call.type) < 8 {
		// rax already normalized for <64 widths in flag path; ensure canonical
		emit_normalize_rax(e, types.kind_of(tt, call.type))
	}
	emit_store_value_at_rbp(p, call.type, -i32(buf_off) + i32(val_slot))
	mov_r64_r64(e, .RAX, .R11)
	mov_m64_r64(e, .RBP, -i32(buf_off) + i32(bool_slot), .RAX)
	return buf_off
}

@(private)
emit_address_of_multi :: proc(p: ^Proc_Builder, call: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	inner := call.left
	ptr_type := call.type
	rets := make([dynamic]checked.Return_Info, 0, 2)
	defer delete(rets)
	append(&rets, checked.Return_Info{type = ptr_type, local = -1})
	append(&rets, checked.Return_Info{type = types.BOOL, local = -1})
	buf_off := alloc_temp(p, return_buffer_size(tt, rets[:]))
	cursor := 0
	ptr_slot := return_slot_offset(tt, ptr_type, &cursor)
	bool_slot := return_slot_offset(tt, types.BOOL, &cursor)
	if inner != nil && inner.kind == .Type_Assert {
		target := inner.type
		emit_expr(p, inner.left)
		push_rax(p)
		is_union_am := types.kind_of(tt, inner.left.type) == .Union
		deref_am := false
		if is_union_am {
			emit_load_union_tag(e, tt, inner.left.type, .RCX, .RAX, 0)
			tag_am, dr_am := union_assert_variant(tt, inner.left.type, target)
			deref_am = dr_am
			mov_r64_imm64(e, .RAX, tag_am)
		} else {
			mov_r64_m64(e, .RCX, .RAX, 8)
			mov_r64_imm64(e, .RAX, u64(target))
		}
		cmp_r64_r64(e, .RCX, .RAX)
		pop_reg(p, .RAX)
		match_l := new_label(p)
		done_l := new_label(p)
		emit_jcc(p, .E, match_l)
		emit_zero_bytes_at_rbp(p, -i32(buf_off), return_buffer_size(tt, rets[:]))
		emit_jmp(p, done_l)
		bind_label(p, match_l)
		if !is_union_am {
			mov_r64_m64(e, .RAX, .RAX, 0)
		}
		if deref_am {
			mov_r64_m64(e, .RAX, .RAX, 0)
		}
		mov_m64_r64(e, .RBP, -i32(buf_off) + i32(ptr_slot), .RAX)
		mov_r64_imm64(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(buf_off) + i32(bool_slot), .RAX)
		bind_label(p, done_l)
		return buf_off
	}
	// Address of map index: pointer to value and found flag.
	if inner != nil && inner.kind == .Index {
		found_t, ptr_t := emit_map_lookup_common(p, inner.left, inner.right)
		mov_r64_m64(e, .RAX, .RBP, -i32(ptr_t))
		mov_m64_r64(e, .RBP, -i32(buf_off) + i32(ptr_slot), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(found_t))
		mov_m64_r64(e, .RBP, -i32(buf_off) + i32(bool_slot), .RAX)
		return buf_off
	}
	return buf_off
}

@(private)
emit_type_assert_addr :: proc(p: ^Proc_Builder, ta: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	target := ta.type
	emit_expr(p, ta.left)
	push_rax(p)
	is_union_taa := types.kind_of(tt, ta.left.type) == .Union
	if is_union_taa {
		emit_load_union_tag(e, tt, ta.left.type, .RCX, .RAX, 0)
		tag_taa, _ := union_assert_variant(tt, ta.left.type, target)
		mov_r64_imm64(e, .RAX, tag_taa)
	} else {
		mov_r64_m64(e, .RCX, .RAX, 8)
		mov_r64_imm64(e, .RAX, u64(target))
	}
	cmp_r64_r64(e, .RCX, .RAX)
	pop_reg(p, .RAX)
	ok_l := new_label(p)
	emit_jcc(p, .E, ok_l)
	emit_abort_with_message(p, transmute([]u8)string("odinc: type assertion failed\n"))
	bind_label(p, ok_l)
	if !is_union_taa {
		mov_r64_m64(e, .RAX, .RAX, 0)
	}
	if is_union_taa {
		if _, dr_taa := union_assert_variant(tt, ta.left.type, target); dr_taa {
			mov_r64_m64(e, .RAX, .RAX, 0)
		}
	}
}

@(private)
get_multi_call_buffer :: proc(p: ^Proc_Builder, call: ^checked.Expr) -> int {
	if p.multi_results == nil {
		p.multi_results = make(map[^checked.Expr]int)
	}
	if buf_off, ok := p.multi_results[call]; ok {
		return buf_off
	}
	buf_off := emit_multi_call_or_assert(p, call)
	// The buffer is cached for later extracts, which may be in another
	// statement (or a re-emitted deferred call): never recycle it.
	pin_temp(p, buf_off)
	p.multi_results[call] = buf_off
	return buf_off
}

@(private)
emit_multi_result_slot :: proc(p: ^Proc_Builder, call: ^checked.Expr, index: int) {
	tt := &p.m.program.types
	buf_off := get_multi_call_buffer(p, call)
	cursor := 0
	slot_type: types.ID = types.INVALID
	slot_off := 0
	for ri in 0 ..= index {
		rt := call_return_type_at(p, call, ri)
		if ri == index {
			slot_type = rt
			slot_off = return_slot_offset(tt, rt, &cursor)
		} else {
			return_slot_offset(tt, rt, &cursor)
		}
	}
	emit_load_value_from_rbp(p, slot_type, -i32(buf_off) + i32(slot_off))
}

@(private)
emit_deinterleave_multi :: proc(p: ^Proc_Builder, call: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	n_di := call.or_index
	elem_di := types.elem_of(tt, call.left.type)
	elem_kind_di := types.kind_of(tt, elem_di)
	esz_di := types.size_of(tt, elem_di)
	lanes_di := types.info_of(tt, call.left.type).array_len
	per_di := lanes_di / n_di
	rets_di := make([dynamic]checked.Return_Info, 0, n_di)
	defer delete(rets_di)
	for _ in 0 ..< n_di {
		append(&rets_di, checked.Return_Info{type = call.type, local = -1})
	}
	buf_di := alloc_temp(p, return_buffer_size(tt, rets_di[:]))
	emit_expr(p, call.left)
	src_temp_di := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(src_temp_di), .RAX)
	mov_r64_m64(e, .RCX, .RBP, -i32(src_temp_di))
	cursor_di := 0
	for g_di in 0 ..< n_di {
		slot_di := return_slot_offset(tt, call.type, &cursor_di)
		for j_di in 0 ..< per_di {
			src_lane_di := g_di + j_di * n_di
			simd_lane_load(e, elem_kind_di, .RAX, .RCX, i32(src_lane_di * esz_di))
			simd_lane_store(e, esz_di, .RBP, -i32(buf_di) + i32(slot_di) + i32(j_di * esz_di), .RAX)
		}
	}
	return buf_di
}

@(private)
emit_pop_safe_multi :: proc(p: ^Proc_Builder, call: ^checked.Expr) -> int {
	e := &p.m.e
	tt := &p.m.program.types
	rets := make([dynamic]checked.Return_Info, 0, 2)
	defer delete(rets)
	append(&rets, checked.Return_Info{type = call.type, local = -1})
	append(&rets, checked.Return_Info{type = types.BOOL, local = -1})
	buf_size := return_buffer_size(tt, rets[:])
	buf_off := alloc_temp(p, buf_size)
	emit_zero_bytes_at_rbp(p, -i32(buf_off), buf_size)
	cursor := 0
	val_slot := return_slot_offset(tt, call.type, &cursor)
	ok_slot := return_slot_offset(tt, types.BOOL, &cursor)
	if types.kind_of(tt, strip_distinct_mat(tt, call.left.type)) == .Soa {
		// #soa arrays keep their elements in per-field columns, so gather the
		// last element like the single-value .Pop path instead of indexing a
		// flat data pointer.
		soa_id_ps := strip_distinct_mat(tt, call.left.type)
		soa_info_ps := types.info_of(tt, soa_id_ps)
		len_off_s: i32 = i32(types.soa_len_offset(tt, soa_id_ps))
		if soa_info_ps.soa_kind == 4 {
			len_off_s = i32(types.size_of(tt, soa_id_ps) - 8)
		}
		done_s := new_label(p)
		emit_lvalue_addr(p, call.left)
		mov_r64_m64(e, .RDX, .RAX, len_off_s)
		test_r64_r64(e, .RDX, .RDX)
		emit_jcc(p, .E, done_s)
		len_node := new(checked.Expr)
		len_node.kind = .Len
		len_node.type = types.INT
		len_node.pos = call.pos
		len_node.left = call.left
		one_node := new(checked.Expr)
		one_node.kind = .Int_Literal
		one_node.type = types.INT
		one_node.pos = call.pos
		one_node.int_value = 1
		idx_node := new(checked.Expr)
		idx_node.kind = .Binary
		idx_node.binary_op = .Sub
		idx_node.type = types.INT
		idx_node.pos = call.pos
		idx_node.left = len_node
		idx_node.right = one_node
		syn := new(checked.Expr)
		syn.kind = .Index
		syn.pos = call.pos
		syn.left = call.left
		syn.right = idx_node
		syn.type = soa_info_ps.elem
		emit_soa_gather(p, syn)
		emit_load_at_rax(p, soa_info_ps.elem)
		emit_store_value_at_rbp(p, call.type, -i32(buf_off) + i32(val_slot))
		emit_lvalue_addr(p, call.left)
		mov_r64_m64(e, .RCX, .RAX, len_off_s)
		sub_r64_imm32(e, .RCX, 1)
		mov_m64_r64(e, .RAX, len_off_s, .RCX)
		mov_r64_imm64(e, .RAX, 1)
		emit_store_value_at_rbp(p, types.BOOL, -i32(buf_off) + i32(ok_slot))
		bind_label(p, done_s)
		return buf_off
	}
	elem_size := types.size_of(tt, call.type)
	emit_lvalue_addr(p, call.left)
	len_off_ps: i32 = 8
	is_fixed_ps := types.kind_of(tt, call.left.type) == .Dynamic && types.info_of(tt, call.left.type).is_fixed_cap
	if is_fixed_ps {
		len_off_ps = i32(types.fixed_cap_len_offset(tt, call.type, types.info_of(tt, call.left.type).array_len))
	}
	mov_r64_m64(e, .RDX, .RAX, len_off_ps)
	test_r64_r64(e, .RDX, .RDX)
	done_ps := new_label(p)
	emit_jcc(p, .E, done_ps)
	sub_r64_imm32(e, .RDX, 1)
	mov_m64_r64(e, .RAX, len_off_ps, .RDX)
	if !is_fixed_ps {
		mov_r64_m64(e, .RCX, .RAX, 0)
	} else {
		mov_r64_r64(e, .RCX, .RAX)
	}
	mov_r64_imm64(e, .RAX, u64(elem_size))
	imul_r64_r64(e, .RDX, .RAX)
	add_r64_r64(e, .RCX, .RDX)
	mov_r64_r64(e, .RAX, .RCX)
	emit_load_at_rax(p, call.type)
	emit_store_value_at_rbp(p, call.type, -i32(buf_off) + i32(val_slot))
	mov_r64_imm64(e, .RAX, 1)
	emit_store_value_at_rbp(p, types.BOOL, -i32(buf_off) + i32(ok_slot))
	bind_label(p, done_ps)
	return buf_off
}

emit_multi_call_or_assert :: proc(p: ^Proc_Builder, call: ^checked.Expr) -> int {
	if call.kind == .Pop && call.or_index == 1 {
		return emit_pop_safe_multi(p, call)
	}
	if call.kind == .Append {
		e := &p.m.e
		tt := &p.m.program.types
		err_type := append_error_type(tt)
		rets := make([dynamic]checked.Return_Info, 0, 2)
		defer delete(rets)
		append(&rets, checked.Return_Info{type = types.INT, local = -1})
		append(&rets, checked.Return_Info{type = err_type, local = -1})
		buf_off := alloc_temp(p, return_buffer_size(tt, rets[:]))
		err_temp_ap := emit_append_expr(p, call)
		cursor := 0
		val_slot := return_slot_offset(tt, types.INT, &cursor)
		err_slot := return_slot_offset(tt, err_type, &cursor)
		emit_store_value_at_rbp(p, types.INT, -i32(buf_off) + i32(val_slot))
		emit_load_value_from_rbp(p, err_type, -i32(err_temp_ap))
		emit_store_value_at_rbp(p, err_type, -i32(buf_off) + i32(err_slot))
		return buf_off
	}
	if call.kind == .Make && call.or_index == 1 {
		e := &p.m.e
		tt := &p.m.program.types
		err_type_mk := append_error_type(tt)
		rets := make([dynamic]checked.Return_Info, 0, 2)
		defer delete(rets)
		append(&rets, checked.Return_Info{type = call.type, local = -1})
		append(&rets, checked.Return_Info{type = err_type_mk, local = -1})
		buf_off := alloc_temp(p, return_buffer_size(tt, rets[:]))
		err_temp_mk := emit_make_expr(p, call)
		cursor := 0
		val_slot_mk := return_slot_offset(tt, call.type, &cursor)
		mk_kind := types.kind_of(tt, call.type)
		if mk_kind == .Pointer || mk_kind == .Multi_Pointer || mk_kind == .Rawptr {
			// emit_make_expr leaves the pointer value itself in RAX for
			// these result kinds (aggregates leave their header address).
			emit_store_value_at_rbp(p, call.type, -i32(buf_off) + i32(val_slot_mk))
		} else {
			emit_copy_bytes_to(e, types.size_of(tt, call.type), .RBP, -i32(buf_off))
		}
		err_slot := return_slot_offset(tt, err_type_mk, &cursor)
		emit_load_value_from_rbp(p, err_type_mk, -i32(err_temp_mk))
		emit_store_value_at_rbp(p, err_type_mk, -i32(buf_off) + i32(err_slot))
		return buf_off
	}
	if call.kind == .Overflow_Op {
		return emit_overflow_multi(p, call)
	}
	if call.kind == .Simd_Deinterleave {
		return emit_deinterleave_multi(p, call)
	}
	if call.kind == .Soa_Unzip {
		e := &p.m.e
		tt := &p.m.program.types
		soa_uz := strip_distinct_mat(tt, call.left.type)
		rts_uz := types.soa_unzip_result_types(tt, soa_uz)
		defer delete(rts_uz)
		cursor_size_uz := 0
		for rt_sz in rts_uz {
			return_slot_offset(tt, rt_sz, &cursor_size_uz)
		}
		buf_off_uz := alloc_temp(p, align_up_int(cursor_size_uz, 8))
		emit_expr(p, call.left)
		base_uz := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(base_uz), .RAX)
		len_uz := alloc_temp(p, 8)
		mov_r64_m64(e, .RCX, .RAX, i32(types.soa_len_offset(tt, soa_uz)))
		mov_m64_r64(e, .RBP, -i32(len_uz), .RCX)
		column_uz := 0
		cursor_uz := 0
		for rt_uz in rts_uz {
			slot_uz := return_slot_offset(tt, rt_uz, &cursor_uz)
			if types.kind_of(tt, strip_distinct_mat(tt, rt_uz)) == .Slice {
				mov_r64_m64(e, .RCX, .RBP, -i32(base_uz))
				mov_r64_m64(e, .RCX, .RCX, i32(column_uz * 8))
				mov_m64_r64(e, .RBP, -i32(buf_off_uz) + i32(slot_uz), .RCX)
				mov_r64_m64(e, .RCX, .RBP, -i32(len_uz))
				mov_m64_r64(e, .RBP, -i32(buf_off_uz) + i32(slot_uz) + 8, .RCX)
				column_uz += 1
			} else {
				k_uz := types.soa_col_count(tt, strip_distinct_mat(tt, rt_uz))
				for j_uz in 0 ..< k_uz {
					mov_r64_m64(e, .RCX, .RBP, -i32(base_uz))
					mov_r64_m64(e, .RCX, .RCX, i32((column_uz + j_uz) * 8))
					mov_m64_r64(e, .RBP, -i32(buf_off_uz) + i32(slot_uz) + i32(j_uz * 8), .RCX)
				}
				mov_r64_m64(e, .RCX, .RBP, -i32(len_uz))
				mov_m64_r64(e, .RBP, -i32(buf_off_uz) + i32(slot_uz) + i32(k_uz * 8), .RCX)
				column_uz += k_uz
			}
		}
		return buf_off_uz
	}
	if call.kind == .New_Alloc {
		e := &p.m.e
		tt := &p.m.program.types
		err_type_nw := append_error_type(tt)
		rets := make([dynamic]checked.Return_Info, 0, 2)
		defer delete(rets)
		append(&rets, checked.Return_Info{type = call.type, local = -1})
		append(&rets, checked.Return_Info{type = err_type_nw, local = -1})
		buf_off := alloc_temp(p, return_buffer_size(tt, rets[:]))
		err_temp_nw := emit_new_expr(p, call)
		cursor := 0
		ptr_slot := return_slot_offset(tt, call.type, &cursor)
		err_slot := return_slot_offset(tt, err_type_nw, &cursor)
		mov_m64_r64(e, .RBP, -i32(buf_off) + i32(ptr_slot), .RAX)
		emit_load_value_from_rbp(p, err_type_nw, -i32(err_temp_nw))
		emit_store_value_at_rbp(p, err_type_nw, -i32(buf_off) + i32(err_slot))
		return buf_off
	}
	if call.kind == .Atomic && call.or_index == 6 {
		e := &p.m.e
		tt := &p.m.program.types
		rets := make([dynamic]checked.Return_Info, 0, 2)
		defer delete(rets)
		append(&rets, checked.Return_Info{type = call.type, local = -1})
		append(&rets, checked.Return_Info{type = types.BOOL, local = -1})
		buf_off := alloc_temp(p, return_buffer_size(tt, rets[:]))
		cursor := 0
		val_slot := return_slot_offset(tt, call.type, &cursor)
		bool_slot := return_slot_offset(tt, types.BOOL, &cursor)
		emit_expr(p, call.left)
		addr_temp_at2 := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(addr_temp_at2), .RAX)
		emit_expr(p, call.args[1])
		push_rax(p)
		emit_expr(p, call.args[0])
		pop_reg(p, .RDX)
		mov_r64_m64(e, .RCX, .RBP, -i32(addr_temp_at2))
		emit_lock_cmpxchg_mem_rcx(e, .RDX, types.size_of(tt, types.elem_of(tt, call.left.type)))
		emit_store_value_at_rbp(p, call.type, -i32(buf_off) + i32(val_slot))
		emit_bool_from_flags(e, .E)
		mov_m64_r64(e, .RBP, -i32(buf_off) + i32(bool_slot), .RAX)
		return buf_off
	}
	if call.kind == .Address_Of {
		return emit_address_of_multi(p, call)
	}
	if call.kind == .Index && call.left != nil && types.kind_of(&p.m.program.types, call.left.type) == .Map {
		// Map lookup as (value, found): zero value when missing.
		e := &p.m.e
		tt := &p.m.program.types
		rets := make([dynamic]checked.Return_Info, 0, 2)
		defer delete(rets)
		append(&rets, checked.Return_Info{type = call.type, local = -1})
		append(&rets, checked.Return_Info{type = types.BOOL, local = -1})
		buf_off := alloc_temp(p, return_buffer_size(tt, rets[:]))
		cursor := 0
		val_slot := return_slot_offset(tt, call.type, &cursor)
		bool_slot := return_slot_offset(tt, types.BOOL, &cursor)
		emit_zero_bytes_at_rbp(p, -i32(buf_off), return_buffer_size(tt, rets[:]))
		found_t, ptr_t := emit_map_lookup_common(p, call.left, call.right)
		mov_r64_m64(e, .RAX, .RBP, -i32(ptr_t))
		not_found_l := new_label(p)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, not_found_l)
		mov_r64_r64(e, .RCX, .RAX)
		lea_r64_m64(e, .RAX, .RBP, -i32(buf_off) + i32(val_slot))
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_r64(e, .RAX, .RCX)
		mov_r64_r64(e, .RCX, .R8)
		emit_copy_bytes(e, types.size_of(tt, call.type))
		bind_label(p, not_found_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(found_t))
		emit_store_value_at_rbp(p, types.BOOL, -i32(buf_off) + i32(bool_slot))
		return buf_off
	}
	if call.kind != .Type_Assert {
		return emit_call(p, call)
	}
	e := &p.m.e
	tt := &p.m.program.types
	target := call.type
	rets := make([dynamic]checked.Return_Info, 0, 2)
	defer delete(rets)
	append(&rets, checked.Return_Info{type = target, local = -1})
	append(&rets, checked.Return_Info{type = types.BOOL, local = -1})
	buf_off := alloc_temp(p, return_buffer_size(tt, rets[:]))
	cursor := 0
	target_slot := return_slot_offset(tt, target, &cursor)
	bool_slot := return_slot_offset(tt, types.BOOL, &cursor)
	emit_expr(p, call.left)
	push_rax(p)
	is_union_mo := types.kind_of(tt, call.left.type) == .Union
	deref_mo := false
	if is_union_mo {
		emit_load_union_tag(e, tt, call.left.type, .RCX, .RAX, 0)
		tag_mo, dr_mo := union_assert_variant(tt, call.left.type, target)
		deref_mo = dr_mo
		mov_r64_imm64(e, .RAX, tag_mo)
	} else {
		mov_r64_m64(e, .RCX, .RAX, 8)
		mov_r64_imm64(e, .RAX, u64(target))
	}
	cmp_r64_r64(e, .RCX, .RAX)
	pop_reg(p, .RAX)
	match_label := new_label(p)
	done_label := new_label(p)
	emit_jcc(p, .E, match_label)
	emit_zero_bytes_at_rbp(p, -i32(buf_off), return_buffer_size(tt, rets[:]))
	emit_jmp(p, done_label)
	bind_label(p, match_label)
	if !is_union_mo {
		mov_r64_m64(e, .RAX, .RAX, 0)
	}
	if deref_mo {
		mov_r64_m64(e, .RAX, .RAX, 0)
	}
	emit_load_at_rax(p, target)
	if is_aggregate_type(p, target) {
		emit_copy_bytes_to(e, types.size_of(tt, target), .RBP, -i32(buf_off) + i32(target_slot))
	} else {
		emit_store_value_at_rbp(p, target, -i32(buf_off) + i32(target_slot))
	}
	mov_r64_imm64(e, .RAX, 1)
	mov_m64_r64(e, .RBP, -i32(buf_off) + i32(bool_slot), .RAX)
	bind_label(p, done_label)
	return buf_off
}

@(private)
stmt_multi_call :: proc(p: ^Proc_Builder, exprs: []^checked.Expr) -> bool {
	if len(exprs) != 1 {
		return false
	}
	e := exprs[0]
	if e.kind == .Type_Assert {
		return e.or_index == 1
	}
	if e.kind == .Address_Of {
		return e.or_index == 1
	}
	if e.kind == .Make && e.or_index == 1 {
		return true
	}
	if e.kind == .Overflow_Op {
		return true
	}
	if e.kind == .Simd_Deinterleave {
		return true
	}
	if e.kind == .Soa_Unzip {
		return e.or_index > 1
	}
	if e.kind == .Atomic && e.or_index == 6 {
		return true
	}
	if e.kind == .New_Alloc {
		return true
	}
	if e.kind == .Append {
		return true
	}
	if e.kind == .Pop && e.or_index == 1 {
		return true
	}
	if e.kind != .Call {
		return false
	}
	if e.callee >= 0 {
		return len(p.m.program.procs[e.callee].returns) > 1
	}
	return len(types.proc_data(&p.m.program.types, e.left.type).returns) > 1
}

@(private)
emit_deep_eq :: proc(p: ^Proc_Builder, type_id: types.ID, ltemp, rtemp, ne_label: int) {
	emit_deep_eq_depth(p, type_id, ltemp, rtemp, ne_label)
}

@(private)
emit_deep_eq_depth :: proc(p: ^Proc_Builder, type_id: types.ID, ltemp, rtemp, ne_label: int) {
	e := &p.m.e
	tt := &p.m.program.types
	base_tid := type_id
	for types.is_distinct(tt, base_tid) {
		base_tid = types.elem_of(tt, base_tid)
	}
	// A cyclic type graph (union -> struct -> []elem -> elem struct ->
	// the same union) has no runtime base case for the inline expansion,
	// so it would recurse forever at compile time. A type already on the
	// expansion path cuts over to the per-type equality helper: load the
	// operand addresses for its RDI/RSI ABI, call, and jump to ne_label
	// on a zero result. The helper cannot be appended mid-body (helpers
	// are materialized after the bodies), so the call displacement is
	// recorded by type and converted to a helper_call fixup in
	// finish_module.
	cycle := p.eq_depth >= len(p.eq_stack)
	if !cycle {
		for i in 0 ..< p.eq_depth {
			if p.eq_stack[i] == base_tid {
				cycle = true
				break
			}
		}
	}
	if cycle {
		mov_r64_m64(e, .RDI, .RBP, -i32(ltemp))
		mov_r64_m64(e, .RSI, .RBP, -i32(rtemp))
		off_cyc := call_rel32(e)
		append(&p.m.deep_eq_pending, Deep_Eq_Pending{disp_offset = off_cyc, tid = base_tid})
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, ne_label)
		return
	}
	p.eq_stack[p.eq_depth] = base_tid
	p.eq_depth += 1
	emit_deep_eq_depth_inner(p, type_id, ltemp, rtemp, ne_label)
	p.eq_depth -= 1
}

@(private)
emit_deep_eq_depth_inner :: proc(p: ^Proc_Builder, type_id: types.ID, ltemp, rtemp, ne_label: int) {
	e := &p.m.e
	tt := &p.m.program.types
	base_tid := type_id
	for types.is_distinct(tt, base_tid) {
		base_tid = types.elem_of(tt, base_tid)
	}
	kind := types.kind_of(tt, base_tid)
	off_amt :: proc(e2: ^Emitter, reg: Reg, amt: i32) {
		if amt == 0 { return }
		if amt <= 0x7fffffff {
			add_r64_imm32(e2, reg, u32(amt))
		} else {
			mov_r64_imm64(e2, .R11, u64(amt))
			add_r64_r64(e2, reg, .R11)
		}
	}
	#partial switch kind {
	case .Struct:
		if type_simple_compare(tt, base_tid) {
			// The reference compares a simple record with memcmp: all bytes,
			// padding included (a `#simple` struct relies on that promise).
			// Emitted inline: helper procs are materialized after the
			// procedure bodies, never in the middle of one.
			size := types.size_of(tt, base_tid)
			if size > 0 {
				mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
				mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
				mov_r64_imm64(e, .RCX, u64(size))
				loop_l := new_label(p)
				done_l := new_label(p)
				bind_label(p, loop_l)
				test_r64_r64(e, .RCX, .RCX)
				emit_jcc(p, .E, done_l)
				movzx_r32_m8(e, .RAX, .R8, 0)
				movzx_r32_m8(e, .RDX, .R9, 0)
				cmp_r64_r64(e, .RAX, .RDX)
				emit_jcc(p, .NE, ne_label)
				add_r64_imm32(e, .R8, 1)
				add_r64_imm32(e, .R9, 1)
				sub_r64_imm32(e, .RCX, 1)
				emit_jmp(p, loop_l)
				bind_label(p, done_l)
			}
			return
		}
		data := types.struct_data(tt, base_tid)
		for fld in data.fields {
			lt2 := alloc_temp(p, 8)
			rt2 := alloc_temp(p, 8)
			mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
			mov_r64_r64(e, .R10, .R8)
			off_amt(e, .R10, i32(fld.offset))
			mov_m64_r64(e, .RBP, -i32(lt2), .R10)
			mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
			mov_r64_r64(e, .R10, .R9)
			off_amt(e, .R10, i32(fld.offset))
			mov_m64_r64(e, .RBP, -i32(rt2), .R10)
			emit_deep_eq_depth(p, fld.type, lt2, rt2, ne_label)
		}
		return
	case .Array, .Simd, .Matrix:
		info := types.info_of(tt, base_tid)
		elem := info.elem
		esize := types.size_of(tt, elem)
		lt2 := alloc_temp(p, 8)
		rt2 := alloc_temp(p, 8)
		idx_temp := alloc_temp(p, 8)
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
		loop_l := new_label(p)
		done_l := new_label(p)
		bind_label(p, loop_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
		cmp_r64_imm32(e, .RAX, u32(info.array_len))
		emit_jcc(p, .AE, done_l)
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_r64(e, .R10, .RAX)
		if esize != 1 {
			mov_r64_imm64(e, .R11, u64(esize))
			imul_r64_r64(e, .R10, .R11)
		}
		add_r64_r64(e, .R8, .R10)
		mov_m64_r64(e, .RBP, -i32(lt2), .R8)
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
		mov_r64_r64(e, .R10, .RAX)
		if esize != 1 {
			mov_r64_imm64(e, .R11, u64(esize))
			imul_r64_r64(e, .R10, .R11)
		}
		add_r64_r64(e, .R9, .R10)
		mov_m64_r64(e, .RBP, -i32(rt2), .R9)
		emit_deep_eq_depth(p, elem, lt2, rt2, ne_label)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
		add_r64_imm32(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
		emit_jmp(p, loop_l)
		bind_label(p, done_l)
		return
	case .String:
		// string16 lengths count u16 code units: loads and steps are two
		// bytes (comparing `len` bytes would only inspect half the units).
		is_u16_str := types.info_of(tt, base_tid).string_encoding == 1
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .RAX, .R8, 8)
		mov_r64_m64(e, .RCX, .R9, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		test_r64_r64(e, .RAX, .RAX)
		done_l := new_label(p)
		emit_jcc(p, .E, done_l)
		mov_r64_m64(e, .R8, .R8, 0)
		mov_r64_m64(e, .R9, .R9, 0)
		mov_r64_r64(e, .R10, .RAX)
		loop_l := new_label(p)
		bind_label(p, loop_l)
		if is_u16_str {
			movzx_r64_m16(e, .RAX, .R8, 0)
			movzx_r64_m16(e, .RCX, .R9, 0)
		} else {
			movzx_r32_m8(e, .RAX, .R8, 0)
			movzx_r32_m8(e, .RCX, .R9, 0)
		}
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		add_r64_imm32(e, .R8, 2 if is_u16_str else 1)
		add_r64_imm32(e, .R9, 2 if is_u16_str else 1)
		sub_r64_imm32(e, .R10, 1)
		emit_jcc(p, .NE, loop_l)
		bind_label(p, done_l)
		return
	case .Slice, .Dynamic:
		info := types.info_of(tt, base_tid)
		elem := info.elem
		esize := types.size_of(tt, elem)
		if esize < 1 { esize = 1 }
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .RAX, .R8, 8)
		mov_r64_m64(e, .RCX, .R9, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		lt2 := alloc_temp(p, 8)
		rt2 := alloc_temp(p, 8)
		idx_temp := alloc_temp(p, 8)
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
		loop_l := new_label(p)
		done_l := new_label(p)
		bind_label(p, loop_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
		mov_r64_m64(e, .RCX, .RBP, -i32(ltemp))
		mov_r64_m64(e, .RCX, .RCX, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .AE, done_l)
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R8, .R8, 0)
		mov_r64_r64(e, .R10, .RAX)
		if esize != 1 {
			mov_r64_imm64(e, .R11, u64(esize))
			imul_r64_r64(e, .R10, .R11)
		}
		add_r64_r64(e, .R8, .R10)
		mov_m64_r64(e, .RBP, -i32(lt2), .R8)
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .R9, .R9, 0)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
		mov_r64_r64(e, .R10, .RAX)
		if esize != 1 {
			mov_r64_imm64(e, .R11, u64(esize))
			imul_r64_r64(e, .R10, .R11)
		}
		add_r64_r64(e, .R9, .R10)
		mov_m64_r64(e, .RBP, -i32(rt2), .R9)
		emit_deep_eq_depth(p, elem, lt2, rt2, ne_label)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
		add_r64_imm32(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
		emit_jmp(p, loop_l)
		bind_label(p, done_l)
		return
	case .Union:
		udata := types.union_data(tt, base_tid)
		if types.union_is_tagless(tt, base_tid) {
			// A tagless union stores just the variant value (nil is the nil
			// pointer), so compare the variant itself.
			emit_deep_eq_depth(p, udata.variants[0], ltemp, rtemp, ne_label)
			return
		}
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		emit_load_union_tag(e, tt, base_tid, .RAX, .R8, 0)
		emit_load_union_tag(e, tt, base_tid, .RCX, .R9, 0)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		done_l := new_label(p)
		if !udata.no_nil {
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, done_l)
		}
		for v_u, vi_u in udata.variants {
			want_u := u64(vi_u) if udata.no_nil else u64(vi_u + 1)
			next_u := new_label(p)
			mov_r64_imm64(e, .RCX, want_u)
			cmp_r64_r64(e, .RAX, .RCX)
			emit_jcc(p, .NE, next_u)
			emit_deep_eq_depth(p, v_u, ltemp, rtemp, ne_label)
			emit_jmp(p, done_l)
			bind_label(p, next_u)
		}
		bind_label(p, done_l)
		return
	case .Complex64, .Complex128, .Quaternion64, .Quaternion128, .Quaternion256:
		elem := types.elem_of(tt, base_tid)
		ncomp: int = 2
		if types.is_quaternion(tt, base_tid) { ncomp = 4 }
		esize := types.size_of(tt, elem)
		for ci in 0 ..< ncomp {
			lt2 := alloc_temp(p, 8)
			rt2 := alloc_temp(p, 8)
			mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
			mov_r64_r64(e, .R10, .R8)
			off_amt(e, .R10, i32(ci * esize))
			mov_m64_r64(e, .RBP, -i32(lt2), .R10)
			mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
			mov_r64_r64(e, .R10, .R9)
			off_amt(e, .R10, i32(ci * esize))
			mov_m64_r64(e, .RBP, -i32(rt2), .R10)
			emit_deep_eq_depth(p, elem, lt2, rt2, ne_label)
		}
		return
	case .Bit_Set:
		bsz := types.size_of(tt, base_tid)
		if bsz > 16 {
			// Memory-class sets load as their address, not a register
			// pair: compare the backing bytes chunk by chunk (the tail
			// chunk reads exactly the remaining bytes).
			mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
			mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
			for off_bs := 0; off_bs < bsz; off_bs += 8 {
				chunk_bs := bsz - off_bs
				if chunk_bs > 8 { chunk_bs = 8 }
				emit_load_mem_chunk(e, .RAX, .R8, i32(off_bs), chunk_bs)
				emit_load_mem_chunk(e, .RCX, .R9, i32(off_bs), chunk_bs)
				cmp_r64_r64(e, .RAX, .RCX)
				emit_jcc(p, .NE, ne_label)
			}
			return
		}
		save_t := alloc_temp(p, 16)
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		emit_load_bitset_from_mem(p, base_tid, .R8, 0)
		mov_m64_r64(e, .RBP, -i32(save_t), .RAX)
		if bsz > 8 {
			mov_m64_r64(e, .RBP, -i32(save_t) + 8, .RDX)
		}
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		emit_load_bitset_from_mem(p, base_tid, .R9, 0)
		mov_r64_m64(e, .RCX, .RBP, -i32(save_t))
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		if bsz > 8 {
			mov_r64_m64(e, .RCX, .RBP, -i32(save_t) + 8)
			cmp_r64_r64(e, .RDX, .RCX)
			emit_jcc(p, .NE, ne_label)
		}
		return
	case .F32, .F64:
		// Float fields compare with IEEE semantics (element-wise `==`), so
		// NaN is never equal and -0.0 equals 0.0.
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		if kind == .F32 {
			mov_r32_m32(e, .RAX, .R8, 0)
			movd_xmm_r32(e, .XMM0, .RAX)
			mov_r32_m32(e, .RCX, .R9, 0)
			movd_xmm_r32(e, .XMM1, .RCX)
			ucomiss_xmm_xmm(e, .XMM0, .XMM1)
		} else {
			mov_r64_m64(e, .RAX, .R8, 0)
			movq_xmm_r64(e, .XMM0, .RAX)
			mov_r64_m64(e, .RCX, .R9, 0)
			movq_xmm_r64(e, .XMM1, .RCX)
			ucomisd_xmm_xmm(e, .XMM0, .XMM1)
		}
		emit_jcc(p, .P, ne_label)
		emit_jcc(p, .NE, ne_label)
		return
	case .F16:
		// Widen both halves to f32 and compare IEEE-style (the conversion
		// helper clobbers r8-r11, so stash the right operand's bits).
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		movzx_r64_m16(e, .RAX, .R8, 0)
		movzx_r64_m16(e, .RCX, .R9, 0)
		right_bits := alloc_temp(p, 8)
		mov_m64_r64(e, .RBP, -i32(right_bits), .RCX)
		emit_f16_to_f32_bits_rax(p)
		movd_xmm_r32(e, .XMM0, .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(right_bits))
		emit_f16_to_f32_bits_rax(p)
		movd_xmm_r32(e, .XMM1, .RAX)
		ucomiss_xmm_xmm(e, .XMM0, .XMM1)
		emit_jcc(p, .P, ne_label)
		emit_jcc(p, .NE, ne_label)
		return
	case .I128, .U128:
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .RAX, .R8, 0)
		mov_r64_m64(e, .RCX, .R9, 0)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		mov_r64_m64(e, .RAX, .R8, 8)
		mov_r64_m64(e, .RCX, .R9, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		return
	case .Any:
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .RAX, .R8, 8)
		mov_r64_m64(e, .RCX, .R9, 8)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		mov_r64_m64(e, .RAX, .R8, 0)
		mov_r64_m64(e, .RCX, .R9, 0)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		return
	case .Map:
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .RAX, .R8, 0)
		mov_r64_m64(e, .RCX, .R9, 0)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		return
	case .CString:
		// C strings compare by content, not by address.
		is_u16_cs := types.info_of(tt, base_tid).string_encoding == 1
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R8, .R8, 0)
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .R9, .R9, 0)
		cs_loop := new_label(p)
		cs_done := new_label(p)
		// Match `cstring ==`: equal pointers are equal, and a nil pointer
		// only equals another nil pointer (never a non-nil empty string).
		cmp_r64_r64(e, .R8, .R9)
		emit_jcc(p, .E, cs_done)
		test_r64_r64(e, .R8, .R8)
		emit_jcc(p, .E, ne_label)
		test_r64_r64(e, .R9, .R9)
		emit_jcc(p, .E, ne_label)
		bind_label(p, cs_loop)
		if is_u16_cs {
			movzx_r64_m16(e, .RAX, .R8, 0)
			movzx_r64_m16(e, .RCX, .R9, 0)
		} else {
			movzx_r32_m8(e, .RAX, .R8, 0)
			movzx_r32_m8(e, .RCX, .R9, 0)
		}
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, cs_done)
		add_r64_imm32(e, .R8, 2 if is_u16_cs else 1)
		add_r64_imm32(e, .R9, 2 if is_u16_cs else 1)
		emit_jmp(p, cs_loop)
		bind_label(p, cs_done)
		return
	case .Pointer, .Multi_Pointer, .Rawptr, .Procedure, .Typeid:
		mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
		mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
		mov_r64_m64(e, .RAX, .R8, 0)
		mov_r64_m64(e, .RCX, .R9, 0)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .NE, ne_label)
		return
	}
	// Scalar integer/bool/enum fallthrough.
	mov_r64_m64(e, .R8, .RBP, -i32(ltemp))
	mov_r64_m64(e, .R9, .RBP, -i32(rtemp))
	emit_load_int_from_mem(e, kind, .R8, 0)
	emit_load_int_from_mem_to_reg(e, kind, .RCX, .R9, 0)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .NE, ne_label)
}

@(private)
emit_array_equality :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	is_agg_eq :: proc(tt2: ^types.Table, tid: types.ID) -> bool {
		k := types.kind_of(tt2, tid)
		return k == .Array || k == .Struct || k == .Matrix || types.is_quaternion(tt2, tid)
	}
	left_is_arr := is_agg_eq(tt, expr.left.type)
	arr_type := expr.left.type if left_is_arr else expr.right.type
	other_is_arr := is_agg_eq(tt, expr.right.type) if left_is_arr else false
	size_ae := types.size_of(tt, arr_type)
	if left_is_arr {
		emit_expr(p, expr.left)
		// The right operand may mutate the left's storage: snapshot the
		// left value as it is now.
		snap_ae := snapshot_aggregate(p, expr.left.type)
		lea_r64_m64(e, .RAX, .RBP, -i32(snap_ae))
	} else {
		emit_expr(p, expr.right)
	}
	push_rax(p)
	if other_is_arr {
		if left_is_arr {
			emit_expr(p, expr.right)
		} else {
			emit_expr(p, expr.left)
		}
		mov_r64_r64(e, .RCX, .RAX)
	}
	pop_reg(p, .RAX)
	ltemp := alloc_temp(p, 8)
	rtemp := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(ltemp), .RAX)
	if other_is_arr {
		mov_m64_r64(e, .RBP, -i32(rtemp), .RCX)
	} else {
		ztemp := alloc_temp(p, size_ae if size_ae > 1 else 1)
		emit_zero_bytes_at_rbp(p, -i32(ztemp), size_ae)
		lea_r64_m64(e, .RAX, .RBP, -i32(ztemp))
		mov_m64_r64(e, .RBP, -i32(rtemp), .RAX)
	}
	ne_label := new_label(p)
	done_label := new_label(p)
	emit_deep_eq(p, arr_type, ltemp, rtemp, ne_label)
	mov_r64_imm64(e, .RAX, 1)
	emit_jmp(p, done_label)
	bind_label(p, ne_label)
	xor_r32_r32(e, .RAX, .RAX)
	bind_label(p, done_label)
	if expr.binary_op == .Ne {
		mov_r32_imm32(e, .RCX, 1)
		xor_r64_r64(e, .RAX, .RCX)
	}
}

@(private)
emit_union_equality :: proc(p: ^Proc_Builder, expr: ^checked.Expr) {
	e := &p.m.e
	tt := &p.m.program.types
	if expr.left.kind == .Nil_Literal || expr.right.kind == .Nil_Literal {
		non_nil := expr.right if expr.left.kind == .Nil_Literal else expr.left
		if types.kind_of(tt, non_nil.type) == .Union && types.union_data(tt, non_nil.type).shared_nil {
			// A union equals nil iff its tag is zero (all unions, shared or
			// not); #shared_nil only changes variant stores of nil values.
			emit_expr(p, non_nil)
			emit_load_union_tag(e, tt, non_nil.type, .RCX, .RAX, 0)
			test_r64_r64(e, .RCX, .RCX)
			cond_sn: Condition = .E if expr.binary_op == .Eq else .NE
			emit_bool_from_flags(e, cond_sn)
			return
		}
	}
	emit_expr(p, expr.left)
	// The right operand may mutate the left's storage: snapshot the left
	// value as it is now.
	snap_ue := snapshot_aggregate(p, expr.left.type)
	emit_expr(p, expr.right)
	mov_r64_r64(e, .R9, .RAX)
	lea_r64_m64(e, .R8, .RBP, -i32(snap_ue))
	ltemp := alloc_temp(p, 8)
	rtemp := alloc_temp(p, 8)
	mov_m64_r64(e, .RBP, -i32(ltemp), .R8)
	mov_m64_r64(e, .RBP, -i32(rtemp), .R9)
	ne_label := new_label(p)
	done_label := new_label(p)
	emit_deep_eq(p, expr.left.type, ltemp, rtemp, ne_label)
	mov_r64_imm64(e, .RAX, 1 if expr.binary_op == .Eq else 0)
	emit_jmp(p, done_label)
	bind_label(p, ne_label)
	mov_r64_imm64(e, .RAX, 0 if expr.binary_op == .Eq else 1)
	bind_label(p, done_label)
}

@(private)
emit_union_case_compare :: proc(p: ^Proc_Builder, tag_disp: i32, union_type: types.ID, value: ^checked.Expr, body_label: int) {
	e := &p.m.e
	tt := &p.m.program.types
	udata := types.union_data(tt, union_type)
	if value.kind == .Nil_Literal {
		emit_load_union_tag(e, tt, union_type, .RAX, .RBP, tag_disp)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, body_label)
		return
	}
	if value.kind == .Conversion && value.left != nil {
		variant_id := value.left.type
		tag_val := union_variant_tag(tt, union_type, variant_id)
		emit_load_union_tag(e, tt, union_type, .RAX, .RBP, tag_disp)
		mov_r64_imm64(e, .RCX, tag_val)
		cmp_r64_r64(e, .RAX, .RCX)
		next_label := new_label(p)
		emit_jcc(p, .NE, next_label)
		if udata.data_size == 1 {
			movzx_r64_m8(e, .RCX, .RBP, tag_disp)
		} else if udata.data_size == 2 {
			movzx_r64_m16(e, .RCX, .RBP, tag_disp)
		} else if udata.data_size == 4 {
			movzx_r64_m32(e, .RCX, .RBP, tag_disp)
		} else {
			mov_r64_m64(e, .RCX, .RBP, tag_disp)
		}
		emit_expr(p, value.left)
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .E, body_label)
		bind_label(p, next_label)
		return
	}
	emit_expr(p, value)
	value_union := union_type
	if types.kind_of(tt, value.type) == .Union {
		value_union = value.type
	}
	emit_load_union_tag(e, tt, value_union, .RCX, .RAX, 0)
	emit_load_union_tag(e, tt, union_type, .RAX, .RBP, tag_disp)
	cmp_r64_r64(e, .RAX, .RCX)
	emit_jcc(p, .E, body_label)
}

@(private)
emit_stmt :: proc(p: ^Proc_Builder, stmt: ^checked.Stmt) {
	prev_nbc := p.no_bounds_check
	if stmt.no_bounds_check {
		p.no_bounds_check = true
	}
	if p.arena_enabled {
		// Temps allocated while this statement is emitted come from the arena
		// and are released at its end, unless an address was taken from one
		// (see emit_mem_op's lea hook): that slot may still be reachable.
		mark := p.arena_nallocs
		p.arena_depth += 1
		emit_stmt_inner(p, stmt)
		p.arena_depth -= 1
		arena_release_stmt(p, mark)
	} else {
		emit_stmt_inner(p, stmt)
	}
	p.no_bounds_check = prev_nbc
}

// True when a RHS expression is a single vector operation whose helper can
// write its result straight to the assignment destination (the destination
// hint). Only the top-level operation may consume it: every helper clears the
// hint while it evaluates operands.
@(private)
inline_hint_rhs :: proc(e: ^checked.Expr) -> bool {
	return e.kind == .Binary || e.kind == .Swizzle || e.kind == .Shuffle
}

@(private)
emit_stmt_inner :: proc(p: ^Proc_Builder, stmt: ^checked.Stmt) {
	e := &p.m.e
	switch stmt.kind {
	case .Init_Local:
		local_type := p.procedure.locals[stmt.local].type
		if stmt.expr == nil {
			emit_zero_bytes_at_rbp(p, local_disp_of(p, stmt.local), types.size_of(&p.m.program.types, local_type))
		} else {
			local_kind := types.kind_of(&p.m.program.types, local_type)
			if is_aggregate_type(p, local_type) {
				sz_il := types.size_of(&p.m.program.types, local_type)
				p.simd_dst_used = false
				if stmt.expr != nil && stmt.expr.kind == .Local {
					// A local source is a static frame slot: copy slot to slot.
					emit_copy_rbp_to_rbp(e, local_disp_of(p, stmt.expr.local), local_disp_of(p, stmt.local), sz_il)
				} else {
					if stmt.expr != nil && inline_hint_rhs(stmt.expr) {
						p.simd_dst_hint = -int(local_disp_of(p, stmt.local))
						p.simd_dst_size = sz_il
					}
					emit_expr(p, stmt.expr) // address of source aggregate
					used_il := p.simd_dst_used
					p.simd_dst_hint = 0
					p.simd_dst_used = false
					if !used_il {
						emit_copy_bytes_to(e, sz_il, .RBP, local_disp_of(p, stmt.local))
					}
				}
			} else if is_float_kind(local_kind) {
				emit_expr(p, stmt.expr)
				emit_store_typed_float(p, local_type, .RBP, local_disp_of(p, stmt.local))
			} else {
				emit_expr(p, stmt.expr)
				if local_kind == .Bit_Set {
					emit_store_bitset_to_mem(p, local_type, .RBP, local_disp_of(p, stmt.local))
				} else if is_int_scalar_kind(local_kind) {
					emit_store_int_result_to_mem(p, local_type, .RBP, local_disp_of(p, stmt.local))
				} else {
					mov_m64_r64(e, .RBP, local_disp_of(p, stmt.local), .RAX)
				}
			}
		}

	case .Init_Locals:
		tt := &p.m.program.types
		if len(stmt.exprs) == 0 {
			for local_index in stmt.locals {
				local_type := p.procedure.locals[local_index].type
				emit_zero_bytes_at_rbp(p, local_disp_of(p, local_index), types.size_of(&p.m.program.types, local_type))
			}
		} else if stmt_multi_call(p, stmt.exprs) {
			call := stmt.exprs[0]
			res_off := emit_multi_call_or_assert(p, call)
			if stmt.or_err_index >= 0 || stmt.or_action != 0 { emit_multi_or_return_check(p, call, res_off, stmt.or_err_index, stmt.or_action, stmt.or_label) }
			cursor := 0
			for i in 0 ..< len(stmt.locals) {
				ret_type := call_return_type_at(p, call, i)
				src_off := return_slot_offset(tt, ret_type, &cursor)
				local_index := stmt.locals[i]
				local_type := p.procedure.locals[local_index].type
				emit_load_value_from_rbp(p, local_type, -i32(res_off) + i32(src_off))
				emit_store_value_at_rbp(p, local_type, local_disp_of(p, local_index))
			}
		} else {
			for i in 0 ..< len(stmt.locals) {
				local_index := stmt.locals[i]
				local_type := p.procedure.locals[local_index].type
				src := stmt.exprs[i]
				// A local source is a static frame slot: copy slot to slot
				// instead of materializing both addresses in registers.
				if src != nil && src.kind == .Local && is_aggregate_type(p, local_type) {
					sz := types.size_of(&p.m.program.types, local_type)
					if sz > 0 {
						emit_copy_rbp_to_rbp(e, local_disp_of(p, src.local), local_disp_of(p, local_index), sz)
						continue
					}
				}
				emit_expr(p, stmt.exprs[i])
				emit_store_value_at_rbp(p, local_type, local_disp_of(p, local_index))
			}
		}

	case .Multi_Assign:
		tt := &p.m.program.types
		n := len(stmt.lhs_list)
		is_multi := stmt_multi_call(p, stmt.exprs)
		// Simple locals are static frame slots, so their addresses need no
		// pre-call evaluation and no address temps: the results are stored
		// straight into the local after the call. Union boxing still needs
		// the result buffer, so it keeps the general path.
		direct := true
		for lhs in stmt.lhs_list {
			if lhs.kind != .Local {
				direct = false
				break
			}
		}
		if direct && is_multi {
			call := stmt.exprs[0]
			for lhs, i in stmt.lhs_list {
				ret_type := call_return_type_at(p, call, i)
				if ret_type != lhs.type && types.kind_of(tt, lhs.type) == .Union {
					direct = false
					break
				}
			}
		}
		lhs_slots_off := 0
		// A multi-leaf #soa target has no single address: its lvalue is a
		// gather temp, so the columns are written back after the store.
		lhs_soa_locs: []Soa_Loc = nil
		lhs_soa_ok: []bool = nil
		lhs_sw: []Soa_Sw_Target = nil
		if !direct {
			lhs_slots_off = alloc_temp(p, n * 8)
			lhs_soa_locs = make([]Soa_Loc, n)
			lhs_soa_ok = make([]bool, n)
			lhs_sw = make([]Soa_Sw_Target, n)
			defer {
				delete(lhs_soa_locs)
				delete(lhs_soa_ok)
				delete(lhs_sw)
			}
			for lhs, i in stmt.lhs_list {
				if loc_ms, ok_ms := soa_multileaf_target(p, lhs); ok_ms {
					lhs_soa_locs[i] = loc_ms
					lhs_soa_ok[i] = true
				}
			}
			for lhs, i in stmt.lhs_list {
				// A multi-lane swizzle has no single address: keep the base
				// address and scatter the lanes from the result temp below.
				if lhs.kind == .Swizzle && len(lhs.indices) > 1 && len(lhs.args) > 0 {
					loc_sw, id_sw, first_sw, ok_sw := soa_swizzle_target_check(p, lhs)
					// A multi-call target can only take the per-lane path when
					// the returned value has the swizzle's type, or is a scalar
					// replayed for every lane.
					usable_sw := ok_sw
					if usable_sw && is_multi {
						ret_sw := call_return_type_at(p, stmt.exprs[0], i)
						lane_sz_sw := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, lhs.type)))
						usable_sw = ret_sw == lhs.type || types.size_of(&p.m.program.types, ret_sw) == lane_sz_sw
					}
					if usable_sw {
						base_slot_sw, idx_slot_sw, _ := soa_loc_prepare(p, loc_sw)
						lhs_sw[i] = Soa_Sw_Target{base_slot = base_slot_sw, idx_slot = idx_slot_sw, soa_id = id_sw, first = first_sw, ok = true}
					} else {
						emit_lvalue_addr(p, lhs.args[0])
					}
				} else if lhs.kind == .Index && lhs.left != nil && is_map_expr_type(&p.m.program.types, lhs.left.type) {

					// A map target has no address until its key exists:
					// insert a zero entry for a missing key.
					emit_map_index_addr(p, lhs, true)
				} else {
					emit_lvalue_addr(p, lhs)
				}
				if lhs_sw != nil && lhs_sw[i].ok {
					continue
				}
				mov_m64_r64(e, .RBP, -i32(lhs_slots_off) + i32(i * 8), .RAX)
			}
		}
		if is_multi {
			call := stmt.exprs[0]
			// A multi-return overflow intrinsic assigned to two plain locals
			// needs no result buffer at all: compute leaves the value in
			// rax(:rdx) and the overflow flag in r11.
			if direct && call.kind == .Overflow_Op && n == 2 &&
			   stmt.or_err_index < 0 && stmt.or_action == 0 &&
			   stmt.lhs_list[0].type == call.type && stmt.lhs_list[1].type == types.BOOL {
				emit_overflow_compute(p, call, true)
				emit_store_value_at_rbp(p, stmt.lhs_list[0].type, local_disp_of(p, stmt.lhs_list[0].local))
				mov_r64_r64(e, .RAX, .R11)
				emit_store_value_at_rbp(p, stmt.lhs_list[1].type, local_disp_of(p, stmt.lhs_list[1].local))
			} else {
				res_off := emit_multi_call_or_assert(p, call)
				if stmt.or_err_index >= 0 || stmt.or_action != 0 { emit_multi_or_return_check(p, call, res_off, stmt.or_err_index, stmt.or_action, stmt.or_label) }
				cursor := 0
				for i in 0 ..< len(stmt.lhs_list) {
					ret_type := call_return_type_at(p, call, i)
					src_off := return_slot_offset(tt, ret_type, &cursor)
					target_type := stmt.lhs_list[i].type
					if ret_type != target_type && types.kind_of(tt, target_type) == .Union {
						emit_box_union_value(p, ret_type, target_type, res_off - src_off)
					} else {
						emit_load_value_from_rbp(p, target_type, -i32(res_off) + i32(src_off))
					}
					if direct {
						emit_store_value_at_rbp(p, target_type, local_disp_of(p, stmt.lhs_list[i].local))
					} else if stmt.lhs_list[i].bit_width > 0 {
						slot_tmp := alloc_temp(p, 8)
						mov_r64_m64(e, .RCX, .RBP, -i32(lhs_slots_off) + i32(i * 8))
						mov_m64_r64(e, .RBP, -i32(slot_tmp), .RCX)
						emit_bit_field_store(p, stmt.lhs_list[i], slot_tmp)
					} else if lhs_sw != nil && lhs_sw[i].ok {
						// Each lane goes to its real #soa column.
						emit_soa_swizzle_from_temp(p, lhs_sw[i], stmt.lhs_list[i], res_off - src_off, ret_type != target_type)
					} else {
						emit_store_value_via_ptr_slot(p, target_type, -i32(lhs_slots_off) + i32(i * 8), 0)
						if lhs_soa_ok != nil && lhs_soa_ok[i] {
							emit_soa_field_scatter(p, lhs_soa_locs[i], lhs_slots_off - i * 8)
						}
					}
				}
			}
		} else {
			total := 0
			for lhs in stmt.lhs_list {
				return_slot_offset(tt, lhs.type, &total)
			}
			total = align_up_int(total, 8)
			result_off := alloc_temp(p, total)
			cursor := 0
			p.in_multi_assign = true
			for i in 0 ..< n {
				off := return_slot_offset(tt, stmt.lhs_list[i].type, &cursor)
				emit_expr(p, stmt.exprs[i])
				emit_store_value_at_rbp(p, stmt.lhs_list[i].type, -i32(result_off) + i32(off))
			}
			p.in_multi_assign = false
			cursor = 0
			for i in 0 ..< n {
				lhs := stmt.lhs_list[i]
				off := return_slot_offset(tt, lhs.type, &cursor)
				if lhs.kind == .Swizzle && len(lhs.indices) > 1 && len(lhs.args) > 0 {
					if lhs_sw != nil && lhs_sw[i].ok {
						// Each lane goes to its real #soa column.
						emit_soa_swizzle_from_temp(p, lhs_sw[i], lhs, result_off - off, false)
					} else {
						elem_sz := types.size_of(tt, types.elem_of(tt, strip_distinct_mat(tt, lhs.type)))
						for sw_idx, sw_lane in lhs.indices {
							emit_load_value_from_rbp(p, types.elem_of(tt, strip_distinct_mat(tt, lhs.type)), -i32(result_off) + i32(off) + i32(sw_lane * elem_sz))
							emit_store_value_via_ptr_slot(p, types.elem_of(tt, strip_distinct_mat(tt, lhs.type)), -i32(lhs_slots_off) + i32(i * 8), i32(sw_idx * elem_sz))
						}
					}
				} else {
					emit_load_value_from_rbp(p, lhs.type, -i32(result_off) + i32(off))
					if direct {
						emit_store_value_at_rbp(p, lhs.type, local_disp_of(p, lhs.local))
					} else if lhs.bit_width > 0 {
						slot_tmp := alloc_temp(p, 8)
						mov_r64_m64(e, .RCX, .RBP, -i32(lhs_slots_off) + i32(i * 8))
						mov_m64_r64(e, .RBP, -i32(slot_tmp), .RCX)
						emit_bit_field_store(p, lhs, slot_tmp)
					} else {
						emit_store_value_via_ptr_slot(p, lhs.type, -i32(lhs_slots_off) + i32(i * 8), 0)
						if lhs_soa_ok != nil && lhs_soa_ok[i] {
							emit_soa_field_scatter(p, lhs_soa_locs[i], lhs_slots_off - i * 8)
						}
					}
				}
			}
		}

	case .Assign:
		// Compute target address once, keep it on the stack, then evaluate RHS.
		wb_soa, wb_ok := soa_multileaf_target(p, stmt.lhs)
		if stmt.lhs.kind == .Index && is_map_expr_type(&p.m.program.types, stmt.lhs.left.type) {
			emit_map_insert(p, stmt.lhs, stmt.expr)
		} else if stmt.lhs.kind == .Field && stmt.lhs.bit_width > 0 {
			emit_bit_field_assign(p, stmt)
		} else if stmt.lhs.kind == .Swizzle && stmt.assign_op == .Set && len(stmt.lhs.indices) > 1 && len(stmt.lhs.args) > 0 && stmt.lhs.args[0].kind == .Index && stmt.lhs.args[0].left != nil && is_soa_index_base(&p.m.program.types, stmt.lhs.args[0]) {
			base_slot_sci, idx_slot_sci, soa_id_sci := emit_soa_setup(p, stmt.lhs.args[0])
			sw_rhs_sz_sci := types.size_of(&p.m.program.types, stmt.lhs.type)
			sw_rhs_off_sci := alloc_temp(p, sw_rhs_sz_sci)
			emit_expr(p, stmt.expr)
			emit_copy_bytes_to(e, sw_rhs_sz_sci, .RBP, -i32(sw_rhs_off_sci))
			sw_elem_sz_sci := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, stmt.lhs.type))
			for sw_idx_sci, sw_lane_sci in stmt.lhs.indices {
				emit_soa_col_addr(p, base_slot_sci, idx_slot_sci, soa_id_sci, sw_idx_sci)
				mov_r64_r64(e, .RCX, .RAX)
				lea_r64_m64(e, .RAX, .RBP, -i32(sw_rhs_off_sci) + i32(sw_lane_sci * sw_elem_sz_sci))
				emit_copy_bytes(e, sw_elem_sz_sci)
			}
		} else if stmt.lhs.kind == .Swizzle && stmt.assign_op == .Set && len(stmt.lhs.indices) > 1 && len(stmt.lhs.args) > 0 && stmt.lhs.args[0].kind == .Deref && stmt.lhs.args[0].left != nil && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, stmt.lhs.args[0].left.type)) == .Soa_Pointer {
			sw_ptr_scp := stmt.lhs.args[0].left
			base_slot_scp, idx_slot_scp, soa_id_scp := emit_soa_ptr_pair_slots(p, sw_ptr_scp)
			sw_rhs_sz_scp := types.size_of(&p.m.program.types, stmt.lhs.type)
			sw_rhs_off_scp := alloc_temp(p, sw_rhs_sz_scp)
			emit_expr(p, stmt.expr)
			emit_copy_bytes_to(e, sw_rhs_sz_scp, .RBP, -i32(sw_rhs_off_scp))
			sw_elem_sz_scp := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, stmt.lhs.type))
			for sw_idx_scp, sw_lane_scp in stmt.lhs.indices {
				emit_soa_col_addr(p, base_slot_scp, idx_slot_scp, soa_id_scp, sw_idx_scp)
				mov_r64_r64(e, .RCX, .RAX)
				lea_r64_m64(e, .RAX, .RBP, -i32(sw_rhs_off_scp) + i32(sw_lane_scp * sw_elem_sz_scp))
				emit_copy_bytes(e, sw_elem_sz_scp)
			}
		} else if stmt.lhs.kind == .Swizzle && stmt.assign_op == .Set && len(stmt.lhs.indices) > 1 && len(stmt.lhs.args) > 0 && emit_soa_swizzle_store(p, stmt) {
			// The lanes were written to their real #soa columns.
		} else if stmt.lhs.kind == .Swizzle && stmt.assign_op == .Set && len(stmt.lhs.indices) > 1 && len(stmt.lhs.args) > 0 {
			sw_base_off := alloc_temp(p, 8)
			sw_lanes: [16]int
			sw_base, sw_count := swizzle_flatten(stmt.lhs, &sw_lanes)
			sw_soa := sw_base.kind == .Index && sw_base.left != nil && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, sw_base.left.type)) == .Soa
			if !sw_soa {
				emit_lvalue_addr(p, sw_base)
				mov_m64_r64(e, .RBP, -i32(sw_base_off), .RAX)
			}
			sw_rhs_sz := types.size_of(&p.m.program.types, stmt.lhs.type)
			sw_rhs_off := alloc_temp(p, sw_rhs_sz)
			emit_expr(p, stmt.expr)
			emit_copy_bytes_to(e, sw_rhs_sz, .RBP, -i32(sw_rhs_off))
			sw_elem_sz2 := types.size_of(&p.m.program.types, types.elem_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, stmt.lhs.type)))
			if sw_soa {
				base_slot_s3, idx_slot_s3, soa_id_s3 := emit_soa_setup(p, sw_base)
				for sw_lane in 0 ..< sw_count {
					emit_soa_col_addr(p, base_slot_s3, idx_slot_s3, soa_id_s3, sw_lanes[sw_lane])
					mov_r64_r64(e, .RCX, .RAX)
					lea_r64_m64(e, .RAX, .RBP, -i32(sw_rhs_off) + i32(sw_lane * sw_elem_sz2))
					emit_copy_bytes(e, sw_elem_sz2)
				}
				break
			}
			for sw_lane in 0 ..< sw_count {
				mov_r64_m64(e, .RAX, .RBP, -i32(sw_base_off))
				if sw_lanes[sw_lane] != 0 {
					add_r64_imm32(e, .RAX, u32(sw_lanes[sw_lane] * sw_elem_sz2))
				}
				mov_r64_r64(e, .RCX, .RAX)
				lea_r64_m64(e, .RAX, .RBP, -i32(sw_rhs_off) + i32(sw_lane * sw_elem_sz2))
				emit_copy_bytes(e, sw_elem_sz2)
			}
			if wb_ok {
				emit_soa_field_scatter(p, wb_soa, sw_base_off)
			}
		} else if types.is_simd(&p.m.program.types, stmt.lhs.type) && stmt.assign_op != .Set {
			op := checked.Binary_Op.Add
			#partial switch stmt.assign_op {
			case .Add: op = .Add
			case .Sub: op = .Sub
			case .Mul: op = .Mul
			case .Quo: op = .Quo
			case .And: op = .And
			case .Or: op = .Or
			case .Xor: op = .Xor
			case .AndNot: op = .AndNot
			case:
			}
			assign_t_off := alloc_temp(p, 8)
			emit_lvalue_addr(p, stmt.lhs)
			mov_m64_r64(e, .RBP, -i32(assign_t_off), .RAX)
			emit_expr(p, stmt.expr)
			mov_r64_r64(e, .R9, .RAX)
			mov_r64_m64(e, .R8, .RBP, -i32(assign_t_off))
			emit_simd_arith_mem(p, op, stmt.lhs.type, .R8, .R9, .R8)
			if wb_ok {
				emit_soa_field_scatter(p, wb_soa, assign_t_off)
			}
		} else if types.kind_of(&p.m.program.types, stmt.lhs.type) == .Array && stmt.assign_op != .Set {
			op := checked.Binary_Op.Add
			#partial switch stmt.assign_op {
			case .Add: op = .Add
			case .Sub: op = .Sub
			case .Mul: op = .Mul
			case .Quo: op = .Quo
			case .Rem: op = .Rem
			case .Mod: op = .Mod
			case .And: op = .And
			case .Or: op = .Or
			case .Xor: op = .Xor
			case .AndNot: op = .AndNot
			case:
			}
			assign_t_off := alloc_temp(p, 8)
			emit_lvalue_addr(p, stmt.lhs)
			mov_m64_r64(e, .RBP, -i32(assign_t_off), .RAX)
			emit_expr(p, stmt.expr)
			mov_r64_r64(e, .R9, .RAX)
			mov_r64_m64(e, .R8, .RBP, -i32(assign_t_off))
			emit_array_arith_mem(p, op, stmt.lhs.type, .R8, .R9, .R8)
			if wb_ok {
				emit_soa_field_scatter(p, wb_soa, assign_t_off)
			}
		} else if types.kind_of(&p.m.program.types, stmt.lhs.type) == .F16 {
			assign_f16_off := alloc_temp(p, 8)
			emit_lvalue_addr(p, stmt.lhs)
			mov_m64_r64(e, .RBP, -i32(assign_f16_off), .RAX)
			if stmt.assign_op == .Set {
				emit_expr(p, stmt.expr)
			} else {
				emit_load_int_from_mem(e, .F16, .RAX, 0)
				emit_f16_to_f32_bits_rax(p)
				push_rax(p)
				emit_expr(p, stmt.expr)
				emit_f16_to_f32_bits_rax(p)
				mov_r64_r64(e, .R9, .RAX)
				pop_reg(p, .RAX)
				movd_xmm_r32(e, .XMM0, .RAX)
				movd_xmm_r32(e, .XMM1, .R9)
				op := checked.Binary_Op.Add
				#partial switch stmt.assign_op {
				case .Add: op = .Add
				case .Sub: op = .Sub
				case .Mul: op = .Mul
				case .Quo: op = .Quo
				case:
				}
				emit_float_arith_op(e, op, .F32)
				movd_r32_xmm(e, .RAX, .XMM0)
				emit_f32_to_f16_bits_rax(p)
			}
			mov_r64_m64(e, .RCX, .RBP, -i32(assign_f16_off))
			emit_store_int_reg_to_mem(e, .F16, .RCX, 0, .RAX)
		} else if stmt.lhs.kind == .Index && stmt.assign_op == .Set && types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, types.elem_of(&p.m.program.types, stmt.lhs.left.type) if types.kind_of(&p.m.program.types, stmt.lhs.left.type) == .Pointer else stmt.lhs.left.type)) == .Soa {
			emit_expr(p, stmt.expr)
			src_slot_sc := alloc_temp(p, 8)
			mov_m64_r64(e, .RBP, -i32(src_slot_sc), .RAX)
			emit_soa_scatter(p, stmt.lhs, src_slot_sc)
		} else if types.is_quaternion(&p.m.program.types, strip_distinct_mat(&p.m.program.types, stmt.lhs.type)) && stmt.assign_op != .Set {
			bin_op_q := checked.Binary_Op.Add
			#partial switch stmt.assign_op {
			case .Add: bin_op_q = .Add
			case .Sub: bin_op_q = .Sub
			case .Mul: bin_op_q = .Mul
			case .Quo: bin_op_q = .Quo
			case:
			}
			syn_q := new(checked.Expr)
			syn_q.kind = .Binary
			syn_q.binary_op = bin_op_q
			syn_q.pos = stmt.pos
			syn_q.left = stmt.lhs
			syn_q.right = stmt.expr
			syn_q.type = stmt.lhs.type
			emit_quaternion_binary(p, syn_q)
			push_rax(p)
			emit_lvalue_addr(p, stmt.lhs)
			mov_r64_r64(e, .RCX, .RAX)
			pop_reg(p, .RAX)
			emit_copy_bytes(e, types.size_of(&p.m.program.types, stmt.lhs.type))
		} else if types.kind_of(&p.m.program.types, strip_distinct_mat(&p.m.program.types, stmt.lhs.type)) == .Matrix && stmt.assign_op != .Set {
			bin_op_m := checked.Binary_Op.Add
			#partial switch stmt.assign_op {
			case .Add: bin_op_m = .Add
			case .Sub: bin_op_m = .Sub
			case .Mul: bin_op_m = .Mul
			case:
			}
			syn_m := new(checked.Expr)
			syn_m.kind = .Binary
			syn_m.binary_op = bin_op_m
			syn_m.pos = stmt.pos
			syn_m.left = stmt.lhs
			syn_m.right = stmt.expr
			syn_m.type = stmt.lhs.type
			emit_matrix_binary(p, syn_m)
			push_rax(p)
			emit_lvalue_addr(p, stmt.lhs)
			mov_r64_r64(e, .RCX, .RAX)
			pop_reg(p, .RAX)
			emit_copy_bytes(e, types.size_of(&p.m.program.types, stmt.lhs.type))
		} else if is_aggregate_type(p, stmt.lhs.type) {
			// A simple local destination is a static frame slot: the vector
			// helper may write its result there directly.
			sz_a := types.size_of(&p.m.program.types, stmt.lhs.type)
			direct_a := stmt.lhs.kind == .Local
			assign_a_off := 0
			if !direct_a {
				assign_a_off = alloc_temp(p, 8)
				emit_lvalue_addr(p, stmt.lhs)
				mov_m64_r64(e, .RBP, -i32(assign_a_off), .RAX)
			}
			// Only a top-level vector binary may consume the hint: it reads
			// both operands before writing the destination. A nested vector
			// op could write the destination while an enclosing expression
			// still reads it.
			p.simd_dst_used = false
			if direct_a && stmt.expr != nil && stmt.expr.kind == .Local {
				// Both ends are static frame slots: copy slot to slot.
				emit_copy_rbp_to_rbp(e, local_disp_of(p, stmt.expr.local), local_disp_of(p, stmt.lhs.local), sz_a)
			} else {
				if direct_a && stmt.expr != nil && inline_hint_rhs(stmt.expr) {
					p.simd_dst_hint = -int(local_disp_of(p, stmt.lhs.local))
					p.simd_dst_size = sz_a
				}
				emit_expr(p, stmt.expr) // source address
				used_a := p.simd_dst_used
				p.simd_dst_hint = 0
				p.simd_dst_used = false
				if !used_a {
					if direct_a {
						emit_copy_bytes_to(e, sz_a, .RBP, local_disp_of(p, stmt.lhs.local))
					} else {
						mov_r64_m64(e, .RCX, .RBP, -i32(assign_a_off)) // destination address
						emit_copy_bytes(e, sz_a)
					}
				}
			}
			if wb_ok && !direct_a {
				emit_soa_field_scatter(p, wb_soa, assign_a_off)
			}
		} else if is_float_kind(types.kind_of(&p.m.program.types, stmt.lhs.type)) {
			lhs_kind := types.kind_of(&p.m.program.types, stmt.lhs.type)
			assign_f_off := alloc_temp(p, 8)
			emit_lvalue_addr(p, stmt.lhs)
			if stmt.assign_op == .Set {
				mov_m64_r64(e, .RBP, -i32(assign_f_off), .RAX)
				emit_expr(p, stmt.expr)
				mov_r64_m64(e, .RCX, .RBP, -i32(assign_f_off))
			} else {
				mov_m64_r64(e, .RBP, -i32(assign_f_off), .RAX)
				emit_load_typed_float(p, stmt.lhs.type, .RAX, 0)
				old_bits_f := alloc_temp(p, 8)
				emit_float_bits_to_rax(e, lhs_kind)
				mov_m64_r64(e, .RBP, -i32(old_bits_f), .RAX)
				emit_expr(p, stmt.expr)
				emit_float_bits_to_rcx(e, lhs_kind)
				mov_r64_m64(e, .RAX, .RBP, -i32(old_bits_f))
				emit_load_float_pair_from_bits(e, lhs_kind)
				emit_float_assign_op(e, stmt.assign_op, lhs_kind)
				mov_r64_m64(e, .RCX, .RBP, -i32(assign_f_off))
			}
			emit_store_typed_float(p, stmt.lhs.type, .RCX, 0)
		} else if types.kind_of(&p.m.program.types, stmt.lhs.type) == .I128 || types.kind_of(&p.m.program.types, stmt.lhs.type) == .U128 {
			assign_128_off := alloc_temp(p, 8)
			emit_lvalue_addr(p, stmt.lhs)
			mov_m64_r64(e, .RBP, -i32(assign_128_off), .RAX)
			if stmt.assign_op == .Set {
				emit_expr(p, stmt.expr)
			} else {
				emit_load_at_rax(p, stmt.lhs.type)
				old_off := alloc_temp(p, 16)
				mov_m64_r64(e, .RBP, -i32(old_off), .RAX)
				mov_m64_r64(e, .RBP, -i32(old_off) + 8, .RDX)
				emit_expr(p, stmt.expr)
				rhs_off := alloc_temp(p, 16)
				mov_m64_r64(e, .RBP, -i32(rhs_off), .RAX)
				rhs_kind := types.kind_of(&p.m.program.types, stmt.expr.type)
				if rhs_kind == .I128 || rhs_kind == .U128 {
					mov_m64_r64(e, .RBP, -i32(rhs_off) + 8, .RDX)
				} else {
					xor_r32_r32(e, .RDX, .RDX)
					mov_m64_r64(e, .RBP, -i32(rhs_off) + 8, .RDX)
				}
				lhs_kind_128 := types.kind_of(&p.m.program.types, stmt.lhs.type)
				emit_int128_compound_op(p, stmt.assign_op, lhs_kind_128 == .I128, old_off, rhs_off)
			}
			mov_r64_m64(e, .RCX, .RBP, -i32(assign_128_off))
			emit_endian_mem_swap(p, stmt.lhs.type)
			mov_m64_r64(e, .RCX, 0, .RAX)
			mov_m64_r64(e, .RCX, 8, .RDX)
		} else if (stmt.assign_op == .LAnd || stmt.assign_op == .LOr) && types.kind_of(&p.m.program.types, stmt.lhs.type) == .Bool {
			assign_b_off := alloc_temp(p, 8)
			emit_lvalue_addr(p, stmt.lhs)
			mov_m64_r64(e, .RBP, -i32(assign_b_off), .RAX)
			emit_load_at_rax(p, stmt.lhs.type)
			test_r64_r64(e, .RAX, .RAX)
			skip_label := new_label(p)
			if stmt.assign_op == .LAnd {
				emit_jcc(p, .E, skip_label)
			} else {
				emit_jcc(p, .NE, skip_label)
			}
			emit_expr(p, stmt.expr)
			bind_label(p, skip_label)
			mov_r64_m64(e, .RCX, .RBP, -i32(assign_b_off))
			mov_m8_r64(e, .RCX, 0, .RAX)
		} else if stmt.lhs.kind == .Local && stmt.assign_op == .Set {
			// A simple local target is a static frame slot: skip the address
			// temp and store the value directly.
			emit_expr(p, stmt.expr)
			lhs_kind_l := types.kind_of(&p.m.program.types, stmt.lhs.type)
			dst_l := local_disp_of(p, stmt.lhs.local)
			if lhs_kind_l == .Bit_Set {
				emit_store_bitset_to_mem(p, stmt.lhs.type, .RBP, dst_l)
			} else if is_int_scalar_kind(lhs_kind_l) {
				emit_store_int_result_to_mem(p, stmt.lhs.type, .RBP, dst_l)
			} else {
				mov_m64_r64(e, .RBP, dst_l, .RAX)
			}
		} else if stmt.lhs.kind == .Local && is_int_scalar_kind(types.kind_of(&p.m.program.types, stmt.lhs.type)) && types.kind_of(&p.m.program.types, stmt.lhs.type) != .F16 {
			// Compound assignment to a simple local: same direct store, and the
			// old value comes straight from the slot (no address temp). The old
			// value is still read before the RHS runs: the RHS could alias the
			// slot through a pointer.
			lhs_kind_c := types.kind_of(&p.m.program.types, stmt.lhs.type)
			dst_c := local_disp_of(p, stmt.lhs.local)
			if stmt.assign_op == .Shl || stmt.assign_op == .Shr {
				// A shift by a literal needs no count register and no
				// width guard (the count is known at emit time): load, one
				// immediate shift, store - never the staging temp.
				if stmt.expr.kind == .Int_Literal && stmt.expr.int_hi == 0 && effective_endian(&p.m.program.types, stmt.lhs.type) != 2 {
					v_c := stmt.expr.int_value
					if v_c == 0 {
						break
					}
					emit_load_value_from_rbp(p, stmt.lhs.type, dst_c)
					if stmt.assign_op == .Shl {
						if v_c >= u64(kind_bit_width(lhs_kind_c)) {
							xor_r32_r32(e, .RAX, .RAX)
						} else if lhs_kind_c == .U32 {
							shl_r32_imm8(e, .RAX, u8(v_c))
						} else {
							shl_r64_imm8(e, .RAX, u8(v_c))
							emit_normalize_rax(e, lhs_kind_c)
						}
					} else if is_signed_int_kind(lhs_kind_c) {
						sar_r64_imm8(e, .RAX, u8(min(v_c, 63)))
					} else if v_c >= u64(kind_bit_width(lhs_kind_c)) {
						xor_r32_r32(e, .RAX, .RAX)
					} else if lhs_kind_c == .U32 {
						shr_r32_imm8(e, .RAX, u8(v_c))
					} else {
						shr_r64_imm8(e, .RAX, u8(v_c))
					}
					emit_store_int_result_to_mem(p, stmt.lhs.type, .RBP, dst_c)
					break
				}
			}
			if effective_endian(&p.m.program.types, stmt.lhs.type) != 2 && stmt.expr.kind == .Int_Literal && stmt.expr.int_hi == 0 {
				// `x op= literal` is one read-modify-write ALU instruction on
				// the slot: no load, no register op, no store. The op is done
				// at the kind's width, which is the same modular arithmetic
				// the register form computes before the narrow store.
				if ext, aok := alu_ext_for_assign(stmt.assign_op); aok {
					szc := int_scalar_size(lhs_kind_c)
					fits := true
					if szc == 8 {
						_, fits = imm32_exact(stmt.expr.int_value)
					}
					if fits {
						emit_alu_mem_imm(e, ext, .RBP, dst_c, u32(stmt.expr.int_value), szc)
						break
					}
				}
			}
			if effective_endian(&p.m.program.types, stmt.lhs.type) != 2 && simple_operand_supported(p, stmt.expr) && compound_op_keeps_rhs(stmt.assign_op) {
				// The RHS is a pure leaf (literal or scalar local read), so it
				// cannot change the slot: evaluate it into RCX first and load
				// the old value afterwards - no temp round trip.
				_ = emit_simple_operand_to_reg(p, stmt.expr, .RCX)
				emit_load_value_from_rbp(p, stmt.lhs.type, dst_c)
			} else {
				old_c := alloc_temp(p, 8)
				emit_load_value_from_rbp(p, stmt.lhs.type, dst_c)
				mov_m64_r64(e, .RBP, -i32(old_c), .RAX)
				emit_expr(p, stmt.expr)
				mov_r64_r64(e, .RCX, .RAX)
				mov_r64_m64(e, .RAX, .RBP, -i32(old_c))
			}
			emit_compound_op(p, stmt.assign_op, lhs_kind_c)
			emit_store_int_result_to_mem(p, stmt.lhs.type, .RBP, dst_c)
		} else if stmt.assign_op == .Set && simple_operand_supported(p, stmt.expr) && store_lvalue_direct(p, stmt.lhs) && scalar_store_ok(p, stmt.lhs.type) {
			// `lvalue = leaf`: the leaf cannot change under the address
			// computation, so keep the address in R8 and store from RCX -
			// no address temp round trip through the arena.
			lhs_kind_t := types.kind_of(&p.m.program.types, stmt.lhs.type)
			if stmt.lhs.kind == .Field && field_store_direct(p, stmt.lhs) {
				// The field offset becomes the store displacement: no lea.
				total_t: i32
				cur_t := stmt.lhs
				for cur_t.kind == .Field {
					total_t += i32(cur_t.field_offset)
					cur_t = cur_t.left
				}
				_ = emit_simple_operand_to_reg(p, stmt.expr, .RCX)
				emit_expr(p, cur_t)
				if is_int_scalar_kind(lhs_kind_t) {
					emit_store_int_reg_to_mem(e, lhs_kind_t, .RAX, total_t, .RCX)
				} else {
					mov_m64_r64(e, .RAX, total_t, .RCX)
				}
			} else {
				emit_lvalue_addr(p, stmt.lhs)
				// The leaf operand is evaluated into RCX only - it never
				// touches RAX - so the address can stay there.
				_ = emit_simple_operand_to_reg(p, stmt.expr, .RCX)
				if is_int_scalar_kind(lhs_kind_t) {
					emit_store_int_reg_to_mem(e, lhs_kind_t, .RAX, 0, .RCX)
				} else {
					mov_m64_r64(e, .RAX, 0, .RCX)
				}
			}
		} else if stmt.assign_op != .Set && stmt.lhs.kind == .Field && field_compound_direct(p, stmt) {
			// `p.f op= ...`: the field is [base + total], so the load and the
			// store carry the offset and the base stays in RAX. A literal RHS
			// is one memory-immediate ALU op.
			total_t: i32
			cur_t := stmt.lhs
			for cur_t.kind == .Field {
				total_t += i32(cur_t.field_offset)
				cur_t = cur_t.left
			}
			lhs_kind_t := types.kind_of(&p.m.program.types, stmt.lhs.type)
			handled_t := false
			if stmt.expr.kind == .Int_Literal && stmt.expr.int_hi == 0 {
				if ext, aok := alu_ext_for_assign(stmt.assign_op); aok {
					szc := int_scalar_size(lhs_kind_t)
					fits := true
					if szc == 8 {
						_, fits = imm32_exact(stmt.expr.int_value)
					}
					if fits {
						emit_expr(p, cur_t)
						emit_alu_mem_imm(e, ext, .RAX, total_t, u32(stmt.expr.int_value), szc)
						handled_t = true
					}
				}
			}
			if !handled_t {
				_ = emit_simple_operand_to_reg(p, stmt.expr, .RCX)
				emit_expr(p, cur_t)
				mov_r64_r64(e, .R8, .RAX)
				emit_load_int_from_mem_to_reg(e, lhs_kind_t, .RAX, .RAX, total_t)
				emit_compound_op(p, stmt.assign_op, lhs_kind_t)
				emit_store_int_result_to_mem(p, stmt.lhs.type, .R8, total_t)
			}
		} else if stmt.assign_op != .Set && is_int_scalar_kind(types.kind_of(&p.m.program.types, stmt.lhs.type)) && types.kind_of(&p.m.program.types, stmt.lhs.type) != .F16 && simple_operand_supported(p, stmt.expr) {
			// `a[i] op= leaf`: the leaf cannot write the target, so the
			// address stays in R8 across its evaluation and the old value
			// is read afterwards - no address or old-value temp.
			lhs_kind_s := types.kind_of(&p.m.program.types, stmt.lhs.type)
			emit_lvalue_addr(p, stmt.lhs)
			mov_r64_r64(e, .R8, .RAX)
			emit_simple_operand_to_reg(p, stmt.expr, .RCX)
			mov_r64_r64(e, .RAX, .R8)
			emit_load_at_rax(p, stmt.lhs.type)
			emit_compound_op(p, stmt.assign_op, lhs_kind_s)
			emit_store_int_result_to_mem(p, stmt.lhs.type, .R8, 0)
		} else {
			assign_s_off := alloc_temp(p, 8)
			emit_lvalue_addr(p, stmt.lhs)
			mov_m64_r64(e, .RBP, -i32(assign_s_off), .RAX)
			lhs_kind_w := types.kind_of(&p.m.program.types, stmt.lhs.type)
			if stmt.assign_op != .Set && lhs_kind_w == .Bit_Set && types.size_of(&p.m.program.types, stmt.lhs.type) > 16 {
				// Wide set: RAX addresses the aggregate, so a compound op is
				// applied word by word in place (the value is already stored).
				emit_expr(p, stmt.expr)
				bs_w_sz := types.size_of(&p.m.program.types, stmt.lhs.type)
				for w_bs := 0; w_bs < bs_w_sz; w_bs += 8 {
					chunk_bs := bs_w_sz - w_bs
					if chunk_bs > 8 { chunk_bs = 8 }
					emit_load_mem_chunk(e, .R8, .RAX, i32(w_bs), chunk_bs)
					mov_r64_m64(e, .R10, .RBP, -i32(assign_s_off))
					emit_load_mem_chunk(e, .R9, .R10, i32(w_bs), chunk_bs)
					#partial switch stmt.assign_op {
					case .And: and_r64_r64(e, .R9, .R8)
					case .Xor: xor_r64_r64(e, .R9, .R8)
					case .AndNot, .Sub:
						not_r64(e, .R8)
						and_r64_r64(e, .R9, .R8)
					case: or_r64_r64(e, .R9, .R8)
					}
					mov_r64_m64(e, .R10, .RBP, -i32(assign_s_off))
					emit_store_mem_chunk(e, .R9, .R10, i32(w_bs), chunk_bs)
				}
				break
			}
			if stmt.assign_op == .Set {
				emit_expr(p, stmt.expr)
			} else if lhs_kind_w == .Bit_Set && bitset_is_pair(&p.m.program.types, stmt.lhs.type) {
				// Two-word set: keep both limbs of the old value and of the
				// right operand, then combine limb by limb.
				assign_old_off := alloc_temp(p, 16)
				emit_load_at_rax(p, stmt.lhs.type)
				mov_m64_r64(e, .RBP, -i32(assign_old_off), .RAX)
				mov_m64_r64(e, .RBP, -i32(assign_old_off) + 8, .RDX)
				emit_expr(p, stmt.expr)
				mov_r64_r64(e, .RCX, .RAX)
				mov_r64_r64(e, .R8, .RDX)
				mov_r64_m64(e, .RAX, .RBP, -i32(assign_old_off))
				mov_r64_m64(e, .RDX, .RBP, -i32(assign_old_off) + 8)
				for half in 0 ..< 2 {
					lo := half == 0 ? Reg.RAX : Reg.RDX
					rhs_r := half == 0 ? Reg.RCX : Reg.R8
					#partial switch stmt.assign_op {
					case .And:
						and_r64_r64(e, lo, rhs_r)
					case .Xor:
						xor_r64_r64(e, lo, rhs_r)
					case .AndNot, .Sub:
						not_r64(e, rhs_r)
						and_r64_r64(e, lo, rhs_r)
					case:
						or_r64_r64(e, lo, rhs_r)
					}
				}
				emit_mask_bits(p, stmt.lhs.type)
			} else {
				// Load old value from the saved address.
				assign_old_off := alloc_temp(p, 8)
				emit_load_at_rax(p, stmt.lhs.type)
				mov_m64_r64(e, .RBP, -i32(assign_old_off), .RAX)
				emit_expr(p, stmt.expr)
				mov_r64_r64(e, .RCX, .RAX)
				mov_r64_m64(e, .RAX, .RBP, -i32(assign_old_off)) // old value
				lhs_kind := types.kind_of(&p.m.program.types, stmt.lhs.type)
				emit_compound_op(p, stmt.assign_op, lhs_kind)
				if lhs_kind == .Bit_Set {
					emit_mask_bits(p, stmt.lhs.type)
				}
			}
			mov_r64_m64(e, .RCX, .RBP, -i32(assign_s_off)) // target address
			lhs_kind := types.kind_of(&p.m.program.types, stmt.lhs.type)
			if lhs_kind == .Bit_Set {
				emit_store_bitset_to_mem(p, stmt.lhs.type, .RCX, 0)
			} else if is_int_scalar_kind(lhs_kind) {
				emit_store_int_result_to_mem(p, stmt.lhs.type, .RCX, 0)
			} else {
				mov_m64_r64(e, .RCX, 0, .RAX)
			}
		}

	case .Return:
		if p.is_multi_return {
			tt := &p.m.program.types
			if stmt_multi_call(p, stmt.exprs) {
				call := stmt.exprs[0]
				res_off := emit_multi_call_or_assert(p, call)
				cursor := 0
				for ret, i in p.procedure.returns {
					slot_type_rt := call_return_type_at(p, call, i)
					src_off := return_slot_offset(tt, slot_type_rt, &cursor)
					dst_off := p.return_offsets[i]
					if slot_type_rt != ret.type && types.kind_of(tt, ret.type) == .Union {
						emit_box_union_value(p, slot_type_rt, ret.type, res_off - src_off)
					} else {
						emit_load_value_from_rbp(p, ret.type, -i32(res_off) + i32(src_off))
					}
					if ret.local >= 0 {
						emit_store_value_at_rbp(p, ret.type, local_disp_of(p, ret.local))
						emit_load_value_from_rbp(p, ret.type, local_disp_of(p, ret.local))
					}
					emit_store_value_via_ptr_slot(p, ret.type, -i32(p.out_ptr_offset), i32(dst_off))
				}
			} else if len(stmt.exprs) == 0 {
				for ret, i in p.procedure.returns {
					if ret.local >= 0 {
						emit_load_value_from_rbp(p, ret.type, -i32(p.local_offsets[ret.local]))
						emit_store_value_via_ptr_slot(p, ret.type, -i32(p.out_ptr_offset), i32(p.return_offsets[i]))
					}
				}
			} else {
				// Evaluate every return expression into a temp first: later
				// expressions may read named-result locals that earlier
				// results would otherwise clobber (return nil, d.err).
				temp_offs_rt := make([]int, len(p.procedure.returns))
				defer delete(temp_offs_rt)
				for ret, i in p.procedure.returns {
					sz_rt := types.size_of(tt, ret.type)
					if sz_rt < 8 { sz_rt = 8 }
					temp_offs_rt[i] = alloc_temp(p, sz_rt)
					emit_expr(p, stmt.exprs[i])
					emit_store_value_at_rbp(p, ret.type, -i32(temp_offs_rt[i]))
				}
				for ret, i in p.procedure.returns {
					if ret.local >= 0 {
						emit_load_value_from_rbp(p, ret.type, -i32(temp_offs_rt[i]))
						emit_store_value_at_rbp(p, ret.type, local_disp_of(p, ret.local))
					}
					emit_load_value_from_rbp(p, ret.type, -i32(temp_offs_rt[i]))
					emit_store_value_via_ptr_slot(p, ret.type, -i32(p.out_ptr_offset), i32(p.return_offsets[i]))
				}
			}
			emit_defers_above(p, 0, stmt.pos)
			emit_epilogue(p)
		} else if p.return_type != types.VOID {
			if stmt.expr != nil {
				emit_expr(p, stmt.expr)
			}
			if len(p.procedure.returns) == 1 && p.procedure.returns[0].local >= 0 && stmt.expr != nil {
				ret_local := p.procedure.returns[0].local
				emit_store_value_at_rbp(p, p.return_type, local_disp_of(p, ret_local))
				emit_load_value_from_rbp(p, p.return_type, local_disp_of(p, ret_local))
			}
			ret_kind := types.kind_of(&p.m.program.types, p.return_type)
			if ret_kind == .String || ret_kind == .Slice || ret_kind == .Any || ret_kind == .Soa_Pointer {
				// Snapshot the 16-byte header, run defers, then return in rax:rdx.
				temp_off := alloc_temp(p, 16)
				emit_copy_bytes_to(e, 16, .RBP, -i32(temp_off))
				emit_defers_above(p, 0, stmt.pos)
				mov_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				mov_r64_m64(e, .RDX, .RBP, -i32(temp_off) + 8)
			} else if ret_kind == .I128 || ret_kind == .U128 || bitset_is_pair(&p.m.program.types, p.return_type) {
				temp_off := alloc_temp(p, 16)
				mov_m64_r64(e, .RBP, -i32(temp_off), .RAX)
				mov_m64_r64(e, .RBP, -i32(temp_off) + 8, .RDX)
				emit_defers_above(p, 0, stmt.pos)
				mov_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				mov_r64_m64(e, .RDX, .RBP, -i32(temp_off) + 8)
			} else if ret_kind == .Struct || ret_kind == .Array || ret_kind == .Union || ret_kind == .Complex64 || ret_kind == .Complex128 || ret_kind == .Simd || ret_kind == .Dynamic || ret_kind == .Map || ret_kind == .Quaternion64 || ret_kind == .Quaternion128 || ret_kind == .Quaternion256 || ret_kind == .Soa || ret_kind == .Matrix || (ret_kind == .Bit_Set && types.size_of(&p.m.program.types, p.return_type) > 16) {
				size := types.size_of(&p.m.program.types, p.return_type)
				if p.uses_sret {
					// Hidden result pointer was passed in rdi; copy into it before
					// defers, then return the pointer in rax as SysV requires.
					mov_r64_m64(e, .RCX, .RBP, -i32(p.sret_offset))
					emit_copy_bytes(e, size)
					emit_defers_above(p, 0, stmt.pos)
					mov_r64_m64(e, .RAX, .RBP, -i32(p.sret_offset))
				} else {
					temp_off := alloc_temp_aligned(p, size, types.align_of(&p.m.program.types, p.return_type))
					emit_copy_bytes_to(e, size, .RBP, -i32(temp_off))
					emit_defers_above(p, 0, stmt.pos)
					if ret_kind == .Simd && size > 16 {
						// 32/64-byte vectors return in consecutive XMM
						// registers (the halves of ymm0 / zmm0).
						for chunk in 0 ..< (size + 15) / 16 {
							movups_xmm_m128(e, Xmm(u8(chunk)), .RBP, -i32(temp_off) + i32(chunk * 16))
						}
					} else {
						classes, words := classify_aggregate(&p.m.program.types, p.return_type)
						words_map, _, _ := map_aggregate_words(classes, words)
						for w in 0 ..< words {
							disp := i32(w * 8)
							wm := words_map[w]
							if wm.reg < 0 {
								continue
							} else if wm.is_float {
								if wm.high {
									movhps_xmm_m64(e, Xmm(u8(wm.reg)), .RBP, -i32(temp_off) + disp)
								} else {
									mov_r64_m64(e, .R8, .RBP, -i32(temp_off) + disp)
									movq_xmm_r64(e, Xmm(u8(wm.reg)), .R8)
								}
							} else {
								if wm.reg == 0 {
									mov_r64_m64(e, .RAX, .RBP, -i32(temp_off) + disp)
								} else {
									mov_r64_m64(e, .RDX, .RBP, -i32(temp_off) + disp)
								}
							}
						}
					}
				}
			} else if is_float_kind(ret_kind) {
				temp_off := alloc_temp(p, 8)
				if ret_kind == .F32 {
					movss_m32_xmm(e, .RBP, -i32(temp_off), .XMM0)
				} else {
					movsd_m64_xmm(e, .RBP, -i32(temp_off), .XMM0)
				}
				emit_defers_above(p, 0, stmt.pos)
				emit_load_float_at_reg(e, ret_kind, .RBP, -i32(temp_off))
			} else {
				if is_int_scalar_kind(ret_kind) {
					emit_normalize_rax(e, ret_kind)
				}
				temp_off := alloc_temp(p, 8)
				mov_m64_r64(e, .RBP, -i32(temp_off), .RAX)
				emit_defers_above(p, 0, stmt.pos)
				mov_r64_m64(e, .RAX, .RBP, -i32(temp_off))
				if is_int_scalar_kind(ret_kind) {
					emit_normalize_rax(e, ret_kind)
				}
				if ret_kind == .F16 {
					// The ABI returns f16 in XMM0, while the internal
					// expression convention keeps it in RAX.
					movd_xmm_r32(e, .XMM0, .RAX)
				}
			}
		} else {
			emit_defers_above(p, 0, stmt.pos)
		}
		emit_epilogue(p)

	case .Expr:
		emit_expr(p, stmt.expr)

	case .Defer:
		register_defer(p, stmt)

	case .Block:
		block_end := new_label(p)
		if stmt.label != "" {
			append(&p.loops, Loop_Target{break_label = block_end, continue_label = -1, defer_mark = len(p.defers), is_switch = true, label = stmt.label})
		}
		mark := len(p.defers)
		for s in stmt.body {
			emit_stmt(p, s)
		}
		// `when` blocks are compile-time only and open no scope: their defers
		// stay registered for the enclosing scope.
		if !stmt.no_defer_scope {
			emit_and_pop_defers(p, mark)
		}
		if stmt.label != "" {
			resize(&p.loops, len(p.loops) - 1)
			bind_label(p, block_end)
		}

	case .If:
		else_label := new_label(p)
		after_label := new_label(p)
		if_mark := len(p.defers)
		if stmt.label != "" {
			append(&p.loops, Loop_Target{break_label = after_label, continue_label = -1, defer_mark = if_mark, is_switch = true, label = stmt.label})
		}
		emit_cond_branch(p, stmt.cond, else_label, false)
		then_mark := len(p.defers)
		for s in stmt.body {
			emit_stmt(p, s)
		}
		emit_and_pop_defers(p, then_mark)
		if len(stmt.else_body) > 0 {
			end_label := new_label(p)
			emit_jmp(p, end_label)
			bind_label(p, else_label)
			else_mark := len(p.defers)
			for s in stmt.else_body {
				emit_stmt(p, s)
			}
			emit_and_pop_defers(p, else_mark)
			bind_label(p, end_label)
		} else {
			bind_label(p, else_label)
		}
		emit_and_pop_defers(p, if_mark)
		if stmt.label != "" {
			resize(&p.loops, len(p.loops) - 1)
			bind_label(p, after_label)
		}

	case .Switch:
		end_label := new_label(p)
		body_labels := make([]int, len(stmt.cases))
		defer delete(body_labels)
		default_index := -1
		for c, i in stmt.cases {
			body_labels[i] = new_label(p)
			if c.is_default {
				default_index = i
			}
		}
		tag_off := 0
		tag_disp: i32 = 0
		base_off := 0
		base_disp: i32 = 0
		has_base_temp := false
		is_ts_base := stmt.switch_base != nil && stmt.expr != nil && stmt.expr.kind == .Type_Of
		need_base_temp := false
		if is_ts_base {
			for c in stmt.cases {
				if c.bound_local >= 0 {
					need_base_temp = true
					break
				}
			}
		}
		if need_base_temp {
			base_size := types.size_of(&p.m.program.types, stmt.switch_base.type)
			if base_size < 8 { base_size = 8 }
			base_off = alloc_temp(p, base_size)
			base_disp = -i32(base_off)
			emit_expr(p, stmt.switch_base)
			emit_store_value_at_rbp(p, stmt.switch_base.type, base_disp)
			has_base_temp = true
		}
		if stmt.expr != nil {
			tag := stmt.expr
			tag_kind := types.kind_of(&p.m.program.types, tag.type)
			tag_bs_size := types.size_of(&p.m.program.types, tag.type) if tag_kind == .Bit_Set else 0
			tag_size := 16 if tag_kind == .String else (types.size_of(&p.m.program.types, tag.type) if tag_kind == .Union else 8)
			if tag_bs_size > tag_size { tag_size = tag_bs_size }
			// A 16-byte scalar tag (u128/i128) is stored whole below: the slot
			// must hold it (an 8-byte slot only survived while the arena
			// reserved 16 bytes per allocation).
			if tag_sz_real := types.size_of(&p.m.program.types, tag.type); tag_sz_real > tag_size { tag_size = tag_sz_real }
			tag_off = alloc_temp(p, tag_size)
			tag_disp = -i32(tag_off)
			if has_base_temp {
				if types.kind_of(&p.m.program.types, stmt.switch_base.type) == .Union {
					emit_load_union_tag(e, &p.m.program.types, stmt.switch_base.type, .RAX, .RBP, base_disp)
				} else {
					mov_r64_m64(e, .RAX, .RBP, base_disp + 8)
				}
				mov_m64_r64(e, .RBP, tag_disp, .RAX)
			} else {
				emit_expr(p, tag)
				emit_store_value_at_rbp(p, tag.type, tag_disp)
				if bool_like_type(&p.m.program.types, tag.type) {
					// Switch on a boolean matches by truthiness (a non-zero
					// payload is `true`), like `if`. Load the payload at its
					// real width: the tag temp is 8 bytes for scalars but the
					// store above wrote only size_of(tag.type) bytes, so a
					// full 8-byte load would treat uninitialized stack bytes
					// as the upper payload (a decoded `false` flipping to
					// `true` depending on what previously used the slot).
					tag_size_real := types.size_of(&p.m.program.types, tag.type)
					switch {
					case tag_size_real <= 1: movzx_r64_m8(e, .RAX, .RBP, tag_disp)
					case tag_size_real == 2: movzx_r64_m16(e, .RAX, .RBP, tag_disp)
					case tag_size_real == 4: mov_r32_m32(e, .RAX, .RBP, tag_disp)
					case:                   mov_r64_m64(e, .RAX, .RBP, tag_disp)
					}
					test_r64_r64(e, .RAX, .RAX)
					emit_bool_from_flags(e, .NE)
					mov_m64_r64(e, .RBP, tag_disp, .RAX)
				}
			}
			// A scalar switch whose case values are all plain integer
			// literals: load the tag once and compare each case against it.
			// Each case then costs one compare against an immediate, instead
			// of reloading the tag for every case. The typeid tag of a type
			// switch is a scalar too (its case values are the type ids as
			// integer literals), and it is the heaviest user of this shape,
			// so it is included. The tag is counted over case *values* (one
			// case may list several), and it stays in RAX so the compares can
			// use the accumulator forms; only a value wider than imm32 needs
			// it parked in RCX first (`wide`).
			tag_hoisted := false
			tag_cmp_reg := Reg.RAX
			scalar_tag := is_int_scalar_kind(tag_kind) || tag_kind == .Typeid
			if scalar_tag && tag_kind != .F16 && tag_kind != .I128 && tag_kind != .U128 {
				all_lit := true
				wide := false
				nvalues := 0
				for c in stmt.cases {
					if c.is_default {
						continue
					}
					for value in c.values {
						nvalues += 1
						if value.kind != .Int_Literal || value.int_hi != 0 {
							all_lit = false
							break
						}
						if value.int_value > 0x7fff_ffff {
							wide = true
						}
					}
					if !all_lit {
						break
					}
				}
				if all_lit && nvalues > 0 {
					emit_load_value_from_rbp(p, tag.type, tag_disp)
					tag_hoisted = true
					if wide {
						mov_r64_r64(e, .RCX, .RAX)
						tag_cmp_reg = .RCX
					}
				}
			}
			for c, i in stmt.cases {
				if c.is_default {
					continue
				}
				for value in c.values {
					vmark := arena_scope_mark(p)
					defer arena_scope_release(p, vmark)
					if tag_kind == .Union {
						emit_union_case_compare(p, tag_disp, tag.type, value, body_labels[i])
						continue
					}
					if tag_hoisted {
						// The tag sits in tag_cmp_reg; compare the case
						// constant against it. A constant that fits the
						// sign-extended imm32 form is compared as an
						// immediate (the encoder picks the 1-byte imm form
						// when it fits); anything wider materializes in RAX
						// first (a literal only writes RAX, and the tag was
						// parked in RCX for this case).
						if value.int_hi == 0 && value.int_value <= 0x7fff_ffff {
							cmp_r64_imm32(e, tag_cmp_reg, u32(value.int_value))
						} else {
							if value.int_value == 0 {
								xor_r32_r32(e, .RAX, .RAX)
							} else if value.int_value <= 0xffff_ffff {
								mov_r32_imm32(e, .RAX, u32(value.int_value))
							} else {
								mov_r64_imm64(e, .RAX, value.int_value)
							}
							cmp_r64_r64(e, tag_cmp_reg, .RAX)
						}
						emit_jcc(p, .E, body_labels[i])
						continue
					}
					if value.kind == .Range_Expr {
						if tag_kind == .String {
							// String/string16 bounds compare lexicographically.
							is_u16_sr := types.info_of(&p.m.program.types, tag.type).string_encoding == 1
							hi_label_sr := new_label(p)
							next_label_sr := new_label(p)
							bound_sr_off := alloc_temp(p, 8)
							emit_expr(p, value.left)
							mov_m64_r64(e, .RBP, -i32(bound_sr_off), .RAX)
							mov_r64_m64(e, .R9, .RBP, tag_disp)
							mov_r64_m64(e, .RCX, .RBP, tag_disp + 8)
							mov_r64_m64(e, .R8, .RBP, -i32(bound_sr_off))
							mov_r64_m64(e, .RDX, .R8, 8)
							mov_r64_m64(e, .R8, .R8, 0)
							emit_string_cmp_to_rax(p, is_u16_sr)
							cmp_r64_imm32(e, .RAX, 0)
							emit_jcc(p, .GE, hi_label_sr)
							emit_jmp(p, next_label_sr)
							bind_label(p, hi_label_sr)
							emit_expr(p, value.right)
							mov_m64_r64(e, .RBP, -i32(bound_sr_off), .RAX)
							mov_r64_m64(e, .R9, .RBP, tag_disp)
							mov_r64_m64(e, .RCX, .RBP, tag_disp + 8)
							mov_r64_m64(e, .R8, .RBP, -i32(bound_sr_off))
							mov_r64_m64(e, .RDX, .R8, 8)
							mov_r64_m64(e, .R8, .R8, 0)
							emit_string_cmp_to_rax(p, is_u16_sr)
							cmp_r64_imm32(e, .RAX, 0)
							if value.or_index == 1 {
								emit_jcc(p, .LE, body_labels[i])
							} else {
								emit_jcc(p, .L, body_labels[i])
							}
							bind_label(p, next_label_sr)
							continue
						}
						if tag_kind == .CString {
							// cstring/cstring16 bounds compare lexicographically,
							// not by pointer value.
							is_u16_r := types.info_of(&p.m.program.types, tag.type).string_encoding == 1
							hi_label_r := new_label(p)
							next_label_r := new_label(p)
							bound_r_off := alloc_temp(p, 8)
							emit_expr(p, value.left)
							mov_m64_r64(e, .RBP, -i32(bound_r_off), .RAX)
							mov_r64_m64(e, .R9, .RBP, tag_disp)
							mov_r64_m64(e, .R8, .RBP, -i32(bound_r_off))
							emit_cstring_cmp_to_rax(p, is_u16_r)
							cmp_r64_imm32(e, .RAX, 0)
							emit_jcc(p, .GE, hi_label_r)
							emit_jmp(p, next_label_r)
							bind_label(p, hi_label_r)
							emit_expr(p, value.right)
							mov_m64_r64(e, .RBP, -i32(bound_r_off), .RAX)
							mov_r64_m64(e, .R9, .RBP, tag_disp)
							mov_r64_m64(e, .R8, .RBP, -i32(bound_r_off))
							emit_cstring_cmp_to_rax(p, is_u16_r)
							cmp_r64_imm32(e, .RAX, 0)
							if value.or_index == 1 {
								emit_jcc(p, .LE, body_labels[i])
							} else {
								emit_jcc(p, .L, body_labels[i])
							}
							bind_label(p, next_label_r)
							continue
						}
						signed_range := is_signed_int_kind(tag_kind)
						hi_label := new_label(p)
						next_label := new_label(p)
						emit_load_value_from_rbp(p, tag.type, tag_disp)
						emit_expr(p, value.left)
						mov_r64_r64(e, .RCX, .RAX)
						emit_load_value_from_rbp(p, tag.type, tag_disp)
						cmp_r64_r64(e, .RAX, .RCX)
						emit_jcc(p, .GE if signed_range else .AE, hi_label)
						emit_jmp(p, next_label)
						bind_label(p, hi_label)
						emit_load_value_from_rbp(p, tag.type, tag_disp)
						emit_expr(p, value.right)
						mov_r64_r64(e, .RCX, .RAX)
						emit_load_value_from_rbp(p, tag.type, tag_disp)
						cmp_r64_r64(e, .RAX, .RCX)
						if value.or_index == 1 {
							emit_jcc(p, .LE if signed_range else .BE, body_labels[i])
						} else {
							emit_jcc(p, .L if signed_range else .B, body_labels[i])
						}
						bind_label(p, next_label)
						continue
					}
					emit_expr(p, value)
					if tag_kind == .String {
						emit_string_match_from_temp(p, tag_disp, body_labels[i])
					} else if tag_kind == .CString {
						emit_cstring_match_from_temp(p, tag_disp, body_labels[i])
					} else if tag_kind == .Bit_Set && tag_bs_size > 8 {
						// Pair and memory-class sets compare by their
						// backing bytes: materialize the case value next
						// to the tag temp and compare chunk by chunk.
						bound_bs_off := alloc_temp(p, tag_bs_size)
						emit_store_value_at_rbp(p, value.type, -i32(bound_bs_off))
						next_bs_l := new_label(p)
						for off_bs := 0; off_bs < tag_bs_size; off_bs += 8 {
							chunk_bs := tag_bs_size - off_bs
							if chunk_bs > 8 { chunk_bs = 8 }
							emit_load_mem_chunk(e, .RAX, .RBP, tag_disp + i32(off_bs), chunk_bs)
							emit_load_mem_chunk(e, .RCX, .RBP, -i32(bound_bs_off) + i32(off_bs), chunk_bs)
							cmp_r64_r64(e, .RAX, .RCX)
							emit_jcc(p, .NE, next_bs_l)
						}
						emit_jmp(p, body_labels[i])
						bind_label(p, next_bs_l)
					} else if is_float_kind(tag_kind) {
						emit_float_bits_to_rcx(e, tag_kind)
						emit_load_float_at_reg(e, tag_kind, .RBP, tag_disp)
						if tag_kind == .F32 {
							movd_xmm_r32(e, .XMM1, .RCX)
							ucomiss_xmm_xmm(e, .XMM0, .XMM1)
						} else {
							movq_xmm_r64(e, .XMM1, .RCX)
							ucomisd_xmm_xmm(e, .XMM0, .XMM1)
						}
						emit_jcc(p, .E, body_labels[i])
					} else {
						mov_r64_r64(e, .RCX, .RAX)
						emit_load_value_from_rbp(p, tag.type, tag_disp)
						cmp_r64_r64(e, .RAX, .RCX)
						emit_jcc(p, .E, body_labels[i])
					}
				}
			}
		} else {
			for c, i in stmt.cases {
				if c.is_default {
					continue
				}
				for value in c.values {
					vmark := arena_scope_mark(p)
					defer arena_scope_release(p, vmark)
					emit_expr(p, value)
					test_r64_r64(e, .RAX, .RAX)
					emit_jcc(p, .NE, body_labels[i])
				}
			}
		}
		if default_index >= 0 {
			emit_jmp(p, body_labels[default_index])
		} else {
			emit_jmp(p, end_label)
		}
		switch_mark := len(p.defers)
		append(&p.loops, Loop_Target{
			break_label = end_label,
			continue_label = -1,
			defer_mark = switch_mark,
			is_switch = true,
			unlabeled_break = true,
			label = stmt.label,
		})
		for c, i in stmt.cases {
			bind_label(p, body_labels[i])
			if c.bound_local >= 0 && stmt.switch_base != nil {
				// The deprecated Type_Info.variant shim (`case Type_Info_X:`
				// while the union holds `^Type_Info_X`) binds the pointee: the
				// payload is a `^T` that must be dereferenced once, for value
				// and reference bindings alike.
				shim_deref := false
				if types.kind_of(&p.m.program.types, stmt.switch_base.type) == .Union && c.bound_type != types.INVALID && c.bound_type != types.VOID {
					deref_target := c.bound_type
					if c.bound_ref && types.kind_of(&p.m.program.types, deref_target) == .Pointer {
						deref_target = types.elem_of(&p.m.program.types, deref_target)
					}
					if _, dr := union_assert_variant(&p.m.program.types, stmt.switch_base.type, deref_target); dr {
						shim_deref = true
					}
				}
				if has_base_temp {
					// Reference bindings must alias the original storage,
					// not the base temp copy, when the base is an lvalue.
					base_is_lvalue := stmt.switch_base.kind == .Local || stmt.switch_base.kind == .Global || stmt.switch_base.kind == .Field || stmt.switch_base.kind == .Index || stmt.switch_base.kind == .Deref
					if c.bound_ref && base_is_lvalue {
						emit_lvalue_addr(p, stmt.switch_base)
						if types.kind_of(&p.m.program.types, stmt.switch_base.type) != .Union || shim_deref {
							mov_r64_m64(e, .RAX, .RAX, 0)
						}
					} else {
						lea_r64_m64(e, .RAX, .RBP, base_disp)
						if types.kind_of(&p.m.program.types, stmt.switch_base.type) != .Union || shim_deref {
							mov_r64_m64(e, .RAX, .RAX, 0)
						}
						if !c.bound_ref {
							emit_load_at_rax(p, c.bound_type)
						}
					}
				} else if stmt.expr != nil && !is_ts_base && (!c.bound_ref || types.kind_of(&p.m.program.types, stmt.switch_base.type) == .Union) {
					lea_r64_m64(e, .RAX, .RBP, tag_disp)
					if !c.bound_ref {
						emit_load_at_rax(p, c.bound_type)
					}
				} else if c.bound_ref {
					emit_expr(p, stmt.switch_base)
					if types.kind_of(&p.m.program.types, stmt.switch_base.type) != .Union {
						mov_r64_m64(e, .RAX, .RAX, 0)
					}
				} else if c.is_default {
					emit_expr(p, stmt.switch_base)
				} else {
					emit_expr(p, stmt.switch_base)
					if types.kind_of(&p.m.program.types, stmt.switch_base.type) != .Union {
						mov_r64_m64(e, .RAX, .RAX, 0)
					}
					emit_load_at_rax(p, c.bound_type)
				}
				emit_store_value_at_rbp(p, c.bound_type, local_disp_of(p, c.bound_local))
			}
			case_mark := len(p.defers)
			for s in c.body {
				emit_stmt(p, s)
			}
			emit_and_pop_defers(p, case_mark)
			if !c.has_fallthrough {
				emit_jmp(p, end_label)
			}
		}
		resize(&p.loops, len(p.loops) - 1)
		bind_label(p, end_label)

	case .Soa_Merge:
		emit_soa_merge(p, stmt)

	case .For_String:
		tt_fs := &p.m.program.types
		str_type_fs := stmt.expr.type
		is_cstr_fs := types.kind_of(tt_fs, str_type_fs) == .CString
		is_u16_fs := types.info_of(tt_fs, str_type_fs).string_encoding == 1
		ptr_elem_kind_fs := types.Kind.Invalid
		if types.kind_of(tt_fs, str_type_fs) == .Pointer {
			ptr_elem_fs := types.elem_of(tt_fs, str_type_fs)
			ptr_elem_kind_fs = types.kind_of(tt_fs, ptr_elem_fs)
			is_u16_fs = types.info_of(tt_fs, ptr_elem_fs).string_encoding == 1
			if ptr_elem_kind_fs == .CString { is_cstr_fs = true }
		}
		hdr_temp := alloc_temp(p, 16)
		ptr_temp := alloc_temp(p, 8)
		len_temp := alloc_temp(p, 8)
		idx_temp := alloc_temp(p, 8)
		width_temp := alloc_temp(p, 8)
		cp_temp := alloc_temp(p, 8)
		emit_expr(p, stmt.expr)
		if ptr_elem_kind_fs == .String {
			mov_r64_r64(e, .RCX, .RAX)
			mov_r64_m64(e, .RAX, .RCX, 0)
			mov_m64_r64(e, .RBP, -i32(ptr_temp), .RAX)
			mov_r64_m64(e, .RAX, .RCX, 8)
			mov_m64_r64(e, .RBP, -i32(len_temp), .RAX)
		} else if is_cstr_fs {
			if ptr_elem_kind_fs == .CString { mov_r64_m64(e, .RAX, .RAX, 0) }
			mov_m64_r64(e, .RBP, -i32(ptr_temp), .RAX)
			xor_r32_r32(e, .RAX, .RAX)
			mov_m64_r64(e, .RBP, -i32(len_temp), .RAX)
			strlen_loop_l := new_label(p)
			strlen_done_l := new_label(p)
			mov_r64_m64(e, .RAX, .RBP, -i32(ptr_temp))
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, strlen_done_l)
			bind_label(p, strlen_loop_l)
			mov_r64_m64(e, .R8, .RBP, -i32(ptr_temp))
			mov_r64_m64(e, .R9, .RBP, -i32(len_temp))
			if is_u16_fs { add_r64_r64(e, .R9, .R9) }
			add_r64_r64(e, .R8, .R9)
			if is_u16_fs { movzx_r64_m16(e, .RAX, .R8, 0) } else { movzx_r32_m8(e, .RAX, .R8, 0) }
			test_r64_r64(e, .RAX, .RAX)
			emit_jcc(p, .E, strlen_done_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
			add_r64_imm32(e, .RAX, 1)
			mov_m64_r64(e, .RBP, -i32(len_temp), .RAX)
			emit_jmp(p, strlen_loop_l)
			bind_label(p, strlen_done_l)
		} else {
			emit_store_value_at_rbp(p, str_type_fs, -i32(hdr_temp))
			mov_r64_m64(e, .RAX, .RBP, -i32(hdr_temp))
			mov_m64_r64(e, .RBP, -i32(ptr_temp), .RAX)
			mov_r64_m64(e, .RAX, .RBP, -i32(hdr_temp) + 8)
			mov_m64_r64(e, .RBP, -i32(len_temp), .RAX)
		}
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
		cond_label := new_label(p)
		post_label := new_label(p)
		end_label := new_label(p)
		bind_label(p, cond_label)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
		mov_r64_m64(e, .RCX, .RBP, -i32(len_temp))
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .AE, end_label)
		// decode rune at ptr+idx into cp_temp, width into width_temp
		mov_r64_m64(e, .R8, .RBP, -i32(ptr_temp))
		mov_r64_m64(e, .R9, .RBP, -i32(idx_temp))
		if is_u16_fs { add_r64_r64(e, .R9, .R9) }
		add_r64_r64(e, .R8, .R9)
		if is_u16_fs { movzx_r64_m16(e, .RAX, .R8, 0) } else { movzx_r32_m8(e, .RAX, .R8, 0) }
		mov_r64_r64(e, .RCX, .RAX)
		mov_m64_r64(e, .RBP, -i32(cp_temp), .RAX)
		mov_r64_imm64(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(width_temp), .RAX)
		inv_l := new_label(p)
		dec_done_l := new_label(p)
		two_l := new_label(p)
		three_l := new_label(p)
		four_l := new_label(p)
		if is_u16_fs {
			// UTF-16: RCX = u16 unit; combine surrogate pairs, unpaired -> FFFD.
			u16_high_l := new_label(p)
			u16_fffd_l := new_label(p)
			cmp_r64_imm32(e, .RCX, 0xD800)
			emit_jcc(p, .B, dec_done_l)
			cmp_r64_imm32(e, .RCX, 0xDC00)
			emit_jcc(p, .B, u16_high_l)
			cmp_r64_imm32(e, .RCX, 0xE000)
			emit_jcc(p, .AE, dec_done_l)
			emit_jmp(p, u16_fffd_l)
			bind_label(p, u16_high_l)
			mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
			add_r64_imm32(e, .RAX, 1)
			mov_r64_m64(e, .RDX, .RBP, -i32(len_temp))
			cmp_r64_r64(e, .RAX, .RDX)
			emit_jcc(p, .AE, u16_fffd_l)
			movzx_r64_m16(e, .RDX, .R8, 2)
			cmp_r64_imm32(e, .RDX, 0xDC00)
			emit_jcc(p, .B, u16_fffd_l)
			cmp_r64_imm32(e, .RDX, 0xE000)
			emit_jcc(p, .AE, u16_fffd_l)
			mov_r64_r64(e, .RAX, .RCX)
			sub_r64_imm32(e, .RAX, 0xD800)
			shl_r64_imm8(e, .RAX, 10)
			sub_r64_imm32(e, .RDX, 0xDC00)
			add_r64_r64(e, .RAX, .RDX)
			add_r64_imm32(e, .RAX, 0x10000)
			mov_m64_r64(e, .RBP, -i32(cp_temp), .RAX)
			mov_r64_imm64(e, .RAX, 2)
			mov_m64_r64(e, .RBP, -i32(width_temp), .RAX)
			emit_jmp(p, dec_done_l)
			bind_label(p, u16_fffd_l)
			mov_r64_imm64(e, .RAX, 0xFFFD)
			mov_m64_r64(e, .RBP, -i32(cp_temp), .RAX)
			mov_r64_imm64(e, .RAX, 1)
			mov_m64_r64(e, .RBP, -i32(width_temp), .RAX)
			emit_jmp(p, dec_done_l)
		}
		cmp_r64_imm32(e, .RCX, 0x80)
		emit_jcc(p, .B, dec_done_l)
		cmp_r64_imm32(e, .RCX, 0xC2)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RCX, 0xE0)
		emit_jcc(p, .B, two_l)
		cmp_r64_imm32(e, .RCX, 0xF0)
		emit_jcc(p, .B, three_l)
		cmp_r64_imm32(e, .RCX, 0xF5)
		emit_jcc(p, .AE, inv_l)
		bind_label(p, four_l)
		// remaining >= 4?
		mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
		mov_r64_m64(e, .RDX, .RBP, -i32(idx_temp))
		sub_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 4)
		emit_jcc(p, .B, inv_l)
		movzx_r32_m8(e, .RAX, .R8, 1)
		cmp_r64_imm32(e, .RAX, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RAX, 0xC0)
		emit_jcc(p, .AE, inv_l)
		movzx_r32_m8(e, .RDX, .R8, 2)
		cmp_r64_imm32(e, .RDX, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RDX, 0xC0)
		emit_jcc(p, .AE, inv_l)
		movzx_r32_m8(e, .R9, .R8, 3)
		cmp_r64_imm32(e, .R9, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .R9, 0xC0)
		emit_jcc(p, .AE, inv_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(cp_temp))
		and_r64_imm32(e, .RAX, 7)
		shl_r64_imm8(e, .RAX, 18)
		movzx_r32_m8(e, .RDX, .R8, 1)
		and_r64_imm32(e, .RDX, 0x3F)
		shl_r64_imm8(e, .RDX, 12)
		or_r64_r64(e, .RAX, .RDX)
		movzx_r32_m8(e, .RDX, .R8, 2)
		and_r64_imm32(e, .RDX, 0x3F)
		shl_r64_imm8(e, .RDX, 6)
		or_r64_r64(e, .RAX, .RDX)
		movzx_r32_m8(e, .RDX, .R8, 3)
		and_r64_imm32(e, .RDX, 0x3F)
		or_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 0x10000)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RAX, 0x110000)
		emit_jcc(p, .AE, inv_l)
		mov_m64_r64(e, .RBP, -i32(cp_temp), .RAX)
		mov_r64_imm64(e, .RAX, 4)
		mov_m64_r64(e, .RBP, -i32(width_temp), .RAX)
		emit_jmp(p, dec_done_l)
		bind_label(p, three_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
		mov_r64_m64(e, .RDX, .RBP, -i32(idx_temp))
		sub_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 3)
		emit_jcc(p, .B, inv_l)
		movzx_r32_m8(e, .RAX, .R8, 1)
		cmp_r64_imm32(e, .RAX, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RAX, 0xC0)
		emit_jcc(p, .AE, inv_l)
		movzx_r32_m8(e, .RDX, .R8, 2)
		cmp_r64_imm32(e, .RDX, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RDX, 0xC0)
		emit_jcc(p, .AE, inv_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(cp_temp))
		and_r64_imm32(e, .RAX, 0xF)
		shl_r64_imm8(e, .RAX, 12)
		movzx_r32_m8(e, .RDX, .R8, 1)
		and_r64_imm32(e, .RDX, 0x3F)
		shl_r64_imm8(e, .RDX, 6)
		or_r64_r64(e, .RAX, .RDX)
		movzx_r32_m8(e, .RDX, .R8, 2)
		and_r64_imm32(e, .RDX, 0x3F)
		or_r64_r64(e, .RAX, .RDX)
		mov_m64_r64(e, .RBP, -i32(cp_temp), .RAX)
		mov_r64_imm64(e, .RAX, 3)
		mov_m64_r64(e, .RBP, -i32(width_temp), .RAX)
		mov_r64_m64(e, .RAX, .RBP, -i32(cp_temp))
		cmp_r64_imm32(e, .RAX, 0x800)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RAX, 0xD800)
		emit_jcc(p, .B, dec_done_l)
		cmp_r64_imm32(e, .RAX, 0xE000)
		emit_jcc(p, .B, inv_l)
		emit_jmp(p, dec_done_l)
		bind_label(p, two_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(len_temp))
		mov_r64_m64(e, .RDX, .RBP, -i32(idx_temp))
		sub_r64_r64(e, .RAX, .RDX)
		cmp_r64_imm32(e, .RAX, 2)
		emit_jcc(p, .B, inv_l)
		movzx_r32_m8(e, .RAX, .R8, 1)
		cmp_r64_imm32(e, .RAX, 0x80)
		emit_jcc(p, .B, inv_l)
		cmp_r64_imm32(e, .RAX, 0xC0)
		emit_jcc(p, .AE, inv_l)
		mov_r64_m64(e, .RAX, .RBP, -i32(cp_temp))
		and_r64_imm32(e, .RAX, 0x1F)
		shl_r64_imm8(e, .RAX, 6)
		movzx_r32_m8(e, .RDX, .R8, 1)
		and_r64_imm32(e, .RDX, 0x3F)
		or_r64_r64(e, .RAX, .RDX)
		mov_m64_r64(e, .RBP, -i32(cp_temp), .RAX)
		mov_r64_imm64(e, .RAX, 2)
		mov_m64_r64(e, .RBP, -i32(width_temp), .RAX)
		emit_jmp(p, dec_done_l)
		bind_label(p, inv_l)
		mov_r64_imm64(e, .RAX, 0xFFFD)
		mov_m64_r64(e, .RBP, -i32(cp_temp), .RAX)
		mov_r64_imm64(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(width_temp), .RAX)
		bind_label(p, dec_done_l)
		if stmt.value_local >= 0 {
			mov_r64_m64(e, .RAX, .RBP, -i32(cp_temp))
			mov_m32_r64(e, .RBP, local_disp_of(p, stmt.value_local), .RAX)
		}
		if stmt.key_local >= 0 {
			mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
			mov_m64_r64(e, .RBP, local_disp_of(p, stmt.key_local), .RAX)
		}
		loop_defer_mark_fs := len(p.defers)
		append(&p.loops, Loop_Target{break_label = end_label, continue_label = post_label, defer_mark = loop_defer_mark_fs, unlabeled_break = true, label = stmt.label})
		for s in stmt.body {
			emit_stmt(p, s)
		}
		resize(&p.loops, len(p.loops) - 1)
		// Pop the body's defers before binding the continue target: a
		// `continue` already emitted them inline (see .Continue), and running
		// the post_label code would execute them a second time. This mirrors
		// the .For and .For_Map paths below.
		emit_and_pop_defers(p, loop_defer_mark_fs)
		bind_label(p, post_label)
		mov_r64_m64(e, .RAX, .RBP, -i32(idx_temp))
		mov_r64_m64(e, .RCX, .RBP, -i32(width_temp))
		add_r64_r64(e, .RAX, .RCX)
		mov_m64_r64(e, .RBP, -i32(idx_temp), .RAX)
		emit_jmp(p, cond_label)
		bind_label(p, end_label)

	case .For:
		cond_label := new_label(p)
		post_label := new_label(p)
		end_label := new_label(p)

		if stmt.init != nil {
			emit_stmt(p, stmt.init)
		}
		bind_label(p, cond_label)
		if stmt.cond != nil {
			emit_cond_branch(p, stmt.cond, end_label, false)
		}
		loop_defer_mark := len(p.defers)
		append(&p.loops, Loop_Target{break_label = end_label, continue_label = post_label, defer_mark = loop_defer_mark, unlabeled_break = true, label = stmt.label})
		for s in stmt.body {
			emit_stmt(p, s)
		}
		emit_and_pop_defers(p, loop_defer_mark)
		resize(&p.loops, len(p.loops) - 1)
		bind_label(p, post_label)
		if stmt.post != nil {
			emit_stmt(p, stmt.post)
		}
		emit_jmp(p, cond_label)
		bind_label(p, end_label)

	case .For_Map:
		tt := &p.m.program.types
		map_expr := stmt.expr
		base_map := map_expr_base_type(tt, map_expr.type)
		key_type, value_type := map_key_value_types(tt, base_map)
		key_size := types.size_of(tt, key_type)
		value_size := types.size_of(tt, value_type)
		if key_size < 1 { key_size = 1 }
		if value_size < 1 { value_size = 1 }
		key_elem_fm, key_epc_fm, key_stride := map_cell_params(tt, key_type)
		val_elem_fm, val_epc_fm, value_stride := map_cell_params(tt, value_type)
		map_ptr_temp := alloc_temp(p, 8)
		data_base_temp := alloc_temp(p, 8)
		val_base_temp := alloc_temp(p, 8)
		hash_base_temp := alloc_temp(p, 8)
		cap_temp := alloc_temp(p, 8)
		i_temp := alloc_temp(p, 8)
		cur_hash_temp := alloc_temp(p, 8)
		key_ptr_temp := alloc_temp(p, 8)
		val_ptr_temp := alloc_temp(p, 8)
		emit_expr(p, map_expr)
		mov_m64_r64(e, .RBP, -i32(map_ptr_temp), .RAX)
		cond_label := new_label(p)
		inc_label := new_label(p)
		end_label := new_label(p)
		// map ptr -> data_word; if zero => end
		mov_r64_m64(e, .RCX, .RBP, -i32(map_ptr_temp))
		mov_r64_m64(e, .RAX, .RCX, 0)
		test_r64_r64(e, .RAX, .RAX)
		emit_jcc(p, .E, end_label)
		// log2 cap -> cap
		mov_r64_r64(e, .RDX, .RAX)
		and_r64_imm32(e, .RDX, 63)
		mov_r64_r64(e, .RCX, .RDX)
		mov_r64_r64(e, .R8, .RAX)
		mov_r64_imm64(e, .R9, ~u64(63))
		and_r64_r64(e, .R8, .R9)
		mov_m64_r64(e, .RBP, -i32(data_base_temp), .R8)
		mov_r64_imm64(e, .R9, 1)
		shl_r64_cl(e, .R9)
		mov_m64_r64(e, .RBP, -i32(cap_temp), .R9)
		// val_base = data_base + region_bytes(cap, key)
		mov_r64_r64(e, .RAX, .R9)
		emit_map_elem_offset(p, key_elem_fm, key_epc_fm, key_stride)
		add_r64_r64(e, .R8, .RAX)
		mov_m64_r64(e, .RBP, -i32(val_base_temp), .R8)
		// hash_base = val_base + region_bytes(cap, value)
		mov_r64_m64(e, .RAX, .RBP, -i32(cap_temp))
		emit_map_elem_offset(p, val_elem_fm, val_epc_fm, value_stride)
		add_r64_r64(e, .R8, .RAX)
		mov_m64_r64(e, .RBP, -i32(hash_base_temp), .R8)
		xor_r32_r32(e, .RAX, .RAX)
		mov_m64_r64(e, .RBP, -i32(i_temp), .RAX)
		bind_label(p, cond_label)
		mov_r64_m64(e, .RAX, .RBP, -i32(i_temp))
		mov_r64_m64(e, .RCX, .RBP, -i32(cap_temp))
		cmp_r64_r64(e, .RAX, .RCX)
		emit_jcc(p, .AE, end_label)
		// hash = [hash_base + i*8]
		mov_r64_m64(e, .RCX, .RBP, -i32(hash_base_temp))
		mov_r64_r64(e, .RDX, .RAX)
		shl_r64_imm8(e, .RDX, 3)
		add_r64_r64(e, .RCX, .RDX)
		mov_r64_m64(e, .RDX, .RCX, 0)
		mov_m64_r64(e, .RBP, -i32(cur_hash_temp), .RDX)
		test_r64_r64(e, .RDX, .RDX)
		emit_jcc(p, .E, inc_label)
		// tombstone if MSB set
		mov_r64_r64(e, .R8, .RDX)
		shr_r64_imm8(e, .R8, 63)
		test_r64_r64(e, .R8, .R8)
		emit_jcc(p, .NE, inc_label)
		// key ptr = data_base + elem_offset(i, key)
		mov_r64_m64(e, .RAX, .RBP, -i32(i_temp))
		emit_map_elem_offset(p, key_elem_fm, key_epc_fm, key_stride)
		mov_r64_m64(e, .R9, .RBP, -i32(data_base_temp))
		add_r64_r64(e, .R9, .RAX)
		mov_m64_r64(e, .RBP, -i32(key_ptr_temp), .R9)
		// val ptr = val_base + elem_offset(i, value)
		mov_r64_m64(e, .RAX, .RBP, -i32(i_temp))
		emit_map_elem_offset(p, val_elem_fm, val_epc_fm, value_stride)
		mov_r64_m64(e, .R9, .RBP, -i32(val_base_temp))
		add_r64_r64(e, .R9, .RAX)
		mov_m64_r64(e, .RBP, -i32(val_ptr_temp), .R9)
		if stmt.key_local >= 0 {
			mov_r64_m64(e, .RAX, .RBP, -i32(key_ptr_temp))
			if stmt.key_ref {
				mov_m64_r64(e, .RBP, local_disp_of(p, stmt.key_local), .RAX)
			} else {
				emit_copy_bytes_to(e, key_size, .RBP, local_disp_of(p, stmt.key_local))
			}
		}
		if stmt.value_local >= 0 {
			mov_r64_m64(e, .RAX, .RBP, -i32(val_ptr_temp))
			if stmt.iter_ref {
				mov_m64_r64(e, .RBP, local_disp_of(p, stmt.value_local), .RAX)
			} else {
				emit_copy_bytes_to(e, value_size, .RBP, local_disp_of(p, stmt.value_local))
			}
		}
		loop_defer_mark := len(p.defers)
		append(&p.loops, Loop_Target{break_label = end_label, continue_label = inc_label, defer_mark = loop_defer_mark, unlabeled_break = true, label = stmt.label})
		for bs in stmt.body {
			emit_stmt(p, bs)
		}
		emit_and_pop_defers(p, loop_defer_mark)
		resize(&p.loops, len(p.loops) - 1)
		bind_label(p, inc_label)
		mov_r64_m64(e, .RAX, .RBP, -i32(i_temp))
		add_r64_imm32(e, .RAX, 1)
		mov_m64_r64(e, .RBP, -i32(i_temp), .RAX)
		emit_jmp(p, cond_label)
		bind_label(p, end_label)

	case .Fallthrough:
	case .Break:
		assert(len(p.loops) > 0)
		break_idx := -1
		if stmt.label != "" {
			for i := len(p.loops) - 1; i >= 0; i -= 1 {
				if p.loops[i].label == stmt.label {
					break_idx = i
					break
				}
			}
		} else {
			// An unlabeled `break` leaves the innermost loop or switch; a
			// labeled if/block is only a target for `break label`.
			for i := len(p.loops) - 1; i >= 0; i -= 1 {
				if p.loops[i].unlabeled_break {
					break_idx = i
					break
				}
			}
		}
		assert(break_idx >= 0)
		target := p.loops[break_idx]
		emit_defers_above(p, target.defer_mark, stmt.pos)
		emit_jmp(p, target.break_label)

	case .Continue:
		idx := len(p.loops) - 1
		if stmt.label != "" {
			idx = -1
			for i := len(p.loops) - 1; i >= 0; i -= 1 {
				if !p.loops[i].is_switch && p.loops[i].label == stmt.label {
					idx = i
					break
				}
			}
		} else {
			for idx >= 0 && p.loops[idx].is_switch {
				idx -= 1
			}
		}
		assert(idx >= 0)
		target := p.loops[idx]
		emit_defers_above(p, target.defer_mark, stmt.pos)
		emit_jmp(p, target.continue_label)
	}
}
@(private)
name_ends_with :: proc(s, suffix: string) -> bool {
	if len(suffix) > len(s) {
		return false
	}
	return s[len(s) - len(suffix):] == suffix
}

@(private)
find_context_init_proc :: proc(tt: ^types.Table, program: ^checked.Program, ctx_type: types.ID) -> int {
	for &p, i in program.procs {
		if p.is_foreign || p.has_context || p.param_count != 0 || len(p.returns) != 1 {
			continue
		}
		if p.returns[0].type != ctx_type {
			continue
		}
		if name_ends_with(p.name, "default_context") {
			return i
		}
	}
	return -1
}

// global_align_of is a global's storage alignment: its type's natural
// alignment raised by an `@(align=N)` attribute on the declaration.
@(private)
global_align_of :: proc(tt: ^types.Table, g: checked.Global) -> int {
	alignment := types.align_of(tt, g.type)
	if g.align > alignment {
		alignment = g.align
	}
	return alignment
}

// local_align_of is a local's stack alignment: its type's natural alignment
// raised by an `@(align=N)` attribute on the declaration.
@(private)
local_align_of :: proc(tt: ^types.Table, local: checked.Local) -> int {
	alignment := types.align_of(tt, local.type)
	if local.align > alignment {
		alignment = local.align
	}
	return alignment
}

// DISP8_FRAME_REACH is how far below rbp a one-byte displacement reaches:
// [rbp - off] is disp8 for off in 0..128.
DISP8_FRAME_REACH :: 128

// count_local_expr adds one to each local's use count for every `.Local`
// reference in `e`. The count is static (per occurrence in the checked body),
// which is exactly what a frame layout wants: every occurrence costs the same
// number of displacement bytes, loop frequency does not change that.
@(private)
count_local_expr :: proc(e: ^checked.Expr, counts: []int) {
	if e == nil {
		return
	}
	if e.kind == .Local && e.local >= 0 && e.local < len(counts) {
		counts[e.local] += 1
	}
	count_local_expr(e.left, counts)
	count_local_expr(e.right, counts)
	count_local_expr(e.low, counts)
	count_local_expr(e.high, counts)
	for a in e.args {
		count_local_expr(a, counts)
	}
}

@(private)
count_local_stmt :: proc(s: ^checked.Stmt, counts: []int) {
	if s == nil {
		return
	}
	count_local_expr(s.lhs, counts)
	for l in s.lhs_list {
		count_local_expr(l, counts)
	}
	count_local_expr(s.expr, counts)
	for x in s.exprs {
		count_local_expr(x, counts)
	}
	count_local_expr(s.cond, counts)
	count_local_expr(s.switch_base, counts)
	count_local_stmt(s.init, counts)
	count_local_stmt(s.post, counts)
	for b in s.body {
		count_local_stmt(b, counts)
	}
	for b in s.else_body {
		count_local_stmt(b, counts)
	}
	for c in s.cases {
		for v in c.values {
			count_local_expr(v, counts)
		}
		for b in c.body {
			count_local_stmt(b, counts)
		}
	}
}

// local_layout_order returns local indices by descending use count (ties in
// declaration order): slots nearest rbp are the only ones a disp8 can reach,
// so the hottest locals must own that 128-byte budget. A slot only *gets* that
// budget if it fits inside the window (a hot 16 KB array would otherwise
// consume the near slots while every access to it stays disp32), so the order
// is: fitting locals by count first, then the rest.
@(private)
local_layout_order :: proc(pd: ^checked.Procedure) -> []int {
	n := len(pd.locals)
	order := make([]int, n)
	counts := make([]int, n)
	defer delete(counts)
	for i in 0 ..< n {
		order[i] = i
	}
	for s in pd.stmts {
		count_local_stmt(s, counts)
	}
	// Insertion sort: n is small (locals per procedure) and the order must be
	// stable so equal-count locals keep declaration order.
	for a in 1 ..< n {
		v := order[a]
		b := a
		for b > 0 && counts[order[b - 1]] < counts[v] {
			order[b] = order[b - 1]
			b -= 1
		}
		order[b] = v
	}
	return order
}

@(private)
emit_procedure :: proc(m: ^Module_Builder, offsets: []int, index: int, pd: ^checked.Procedure) {
	offsets[index] = len(m.e.code)
	// Positions recorded from here on belong to this procedure: jump
	// relaxation at the end re-bases them (see relax_and_patch_jumps).
	proc_lens_before := emit_lens(m)
	deep_eq_lo := len(m.deep_eq_pending)
	multi_return := len(pd.returns) > 1

	// Lay out locals using type sizes/alignment, rounding each slot up to an
	// 8-byte frame allocation so rbp-relative offsets stay aligned.
	// `@(align=N)` on a declaration raises its slot's alignment.
	max_local_align := 1
	for local in pd.locals {
		alignment := local_align_of(&m.program.types, local)
		if alignment > max_local_align {
			max_local_align = alignment
		}
	}
	param_types := make([]types.ID, pd.param_count)
	defer delete(param_types)
	for pi in 0 ..< pd.param_count {
		param_types[pi] = pd.locals[pi].type
	}
	layout := classify_arguments(&m.program.types, pd.return_type, multi_return, param_types, pd.has_context)
	defer delete(layout.locations)

	// With no stack-passed arguments, rbp can be realigned for over-aligned
	// locals; the original frame pointer is kept in a reserved slot.
	aligned_frame := max_local_align > 16 && layout.stack_bytes == 0
	// The temp arena keeps its base register (R15) in the frame slot at [rbp-8]
	// (restored by the epilogue; not a push, so a dynamic #alloca stack does
	// not disturb it). Realigned frames own [rbp-8] for the original RBP and
	// do not use the arena.
	arena_enabled := !aligned_frame && !pd.is_asm && !pd.is_naked
	// Reserve the outgoing-argument area once in the frame instead of
	// sub/add-ing around every call. An inline #alloca moves RSP for the rest
	// of the body (and a loop can make a call emitted before it run after
	// it), so such a procedure keeps the per-call area.
	out_area := !pd.is_asm && !pd.is_naked
	if out_area {
		for stmt in pd.stmts {
			if stmt_contains_alloca(stmt) {
				out_area = false
				break
			}
		}
	}
	local_offsets := make([]int, len(pd.locals))
	defer delete(local_offsets)
	frame_used := 0
	if aligned_frame {
		frame_used = 16
	} else if arena_enabled {
		frame_used = 8
	}
	layout_order := local_layout_order(pd)
	defer delete(layout_order)
	// Two passes: the first fills the disp8 window (the only 128 bytes of the
	// frame a short displacement can reach) with the hottest slots that fit
	// entirely inside it, the second places everything else. A slot whose end
	// lies past the window gains nothing from being near rbp, however hot it
	// is.
	placed := make([]bool, len(pd.locals))
	defer delete(placed)
	for pass in 0 ..< 2 {
		for li in layout_order {
			if placed[li] {
				continue
			}
			local := pd.locals[li]
			alignment := local_align_of(&m.program.types, local)
			if alignment < 8 {
				alignment = 8
			}
			alloc_size := align8(types.size_of(&m.program.types, local.type))
			if alloc_size < 8 {
				alloc_size = 8
			}
			// A local is addressed at the top of its slot (rbp - offset), so
			// the slot's end must be aligned, not its start.
			start := align_up_int(frame_used, alignment)
			end := start + alloc_size
			if pass == 0 && end > DISP8_FRAME_REACH {
				continue
			}
			frame_used = end
			if alignment > 8 {
				frame_used = align_up_int(frame_used, alignment)
			}
			local_offsets[li] = frame_used
			placed[li] = true
		}
	}

	// Large aggregate returns use a hidden result pointer in rdi, saved in a
	// dedicated frame slot for return statements. Multiple returns use a hidden
	// result-buffer pointer in rdi occupying the first integer argument slot.
	uses_sret := !multi_return && return_uses_memory(&m.program.types, pd.return_type)
	sret_offset := 0
	if uses_sret {
		start := align_up_int(frame_used, 8)
		frame_used = start + 8
		sret_offset = frame_used
	}
	out_ptr_offset := 0
	if multi_return {
		start := align_up_int(frame_used, 8)
		frame_used = start + 8
		out_ptr_offset = frame_used
	}
	return_offsets := make([]int, len(pd.returns))
	defer delete(return_offsets)
	if multi_return {
		cursor := 0
		for ret, i in pd.returns {
			return_offsets[i] = return_slot_offset(&m.program.types, ret.type, &cursor)
		}
	}

	if pd.is_naked {
		// `proc "naked"`: no prologue, no parameter spill, no epilogue. The
		// body (normally an asm template) owns the frame and the return.
		pb := Proc_Builder{
			m = m,
			procedure = pd,
			return_type = pd.return_type,
			local_offsets = local_offsets,
			frame_used = frame_used,
			is_multi_return = multi_return,
			no_bounds_check = pd.no_bounds_check,
			out_ptr_offset = out_ptr_offset,
			return_offsets = return_offsets,
			bounds_stubs = {-1, -1},
		}
		for stmt in pd.stmts {
			// A naked body is the frame and the return: a call to a plain asm
			// template is emitted in place (its `ret` then returns from this
			// procedure, matching the reference compiler's inlined templates).
			if stmt.kind == .Expr && stmt.expr != nil && stmt.expr.kind == .Call {
				ce := stmt.expr
				if ce.callee >= 0 && ce.callee < len(m.program.procs) {
					ce_pd := &m.program.procs[ce.callee]
					if ce_pd.is_asm && ce_pd.param_count == 0 && len(ce_pd.returns) == 0 {
						asm_emit_procedure(&pb, ce_pd, local_offsets)
						continue
					}
				}
			}
			emit_stmt(&pb, stmt)
		}
		emit_bounds_stubs(&pb)
		for fix in pb.jump_fixups {
			label := pb.labels[fix.label]
			assert(label.bound)
		}
		relax_and_patch_jumps(m, &pb, offsets[index], proc_lens_before, deep_eq_lo)
		delete(pb.labels)
		delete(pb.jump_fixups)
		delete(pb.asm_fixups)
		delete(pb.loops)
		delete(pb.defers)
		delete(pb.defer_ctx_offs)
		if pb.multi_results != nil {
			delete(pb.multi_results)
		}
		return
	}
	// RBX is used as scratch by the binary-operand staging path, and it is
	// callee-saved: save the caller's value in a frame slot here and restore
	// it in the epilogue. Asm procedures own their instruction stream (their
	// templates may return directly), so they keep their own register
	// discipline.
	rbx_save_offset := 0
	if !pd.is_asm {
		frame_used = align_up_int(frame_used, 8) + 8
		rbx_save_offset = frame_used
	}
	push_r64(&m.e, .RBP)
	mov_r64_r64(&m.e, .RBP, .RSP)
	if aligned_frame {
		mov_r64_r64(&m.e, .RAX, .RBP)
		and_r64_imm32(&m.e, .RBP, u32(~u64(max_local_align - 1)))
	}
	if arena_enabled {
		// push is 2 bytes where the store to the reserved slot is 4, and it
		// fills that [rbp-8] slot (the epilogue still reloads it from there).
		// It must come before the frame reservation so RSP is still RBP: the
		// pushed word lands at [rbp-8].
		push_r64(&m.e, .R15)
	}
	frame_imm_offset := sub_rsp_imm32_fixed(&m.e)
	if rbx_save_offset > 0 {
		mov_m64_r64(&m.e, .RBP, -i32(rbx_save_offset), .RBX)
	}
	// Temp-arena base (M8.201): R15 = rbp - arena_top - ARENA_BIAS, so an
	// arena slot at level k encodes disp = ARENA_BIAS - k (a disp8 for every
	// k in the window). R15 is callee-saved, so callers (Odin and foreign)
	// preserve it, and the caller's R15 is saved in [rbp-8].
	if arena_enabled {
		lea_r64_m64(&m.e, .R15, .RBP, -i32(frame_used + ARENA_BIAS))
	}
	if aligned_frame {
		mov_m64_r64(&m.e, .RBP, -8, .RAX)
	}
	if uses_sret {
		mov_m64_r64(&m.e, .RBP, -i32(sret_offset), .RDI)
	}
	if multi_return {
		mov_m64_r64(&m.e, .RBP, -i32(out_ptr_offset), .RDI)
	}

	// Named results are ordinary locals initialized to zero on entry.
	zero_started := false
	for ret in pd.returns {
		if ret.local < 0 {
			continue
		}
		if !zero_started {
			xor_r32_r32(&m.e, .RAX, .RAX)
			zero_started = true
		}
		local_type := pd.locals[ret.local].type
		rounded := align_up_int(types.size_of(&m.program.types, local_type), 8)
		if rounded < 8 {
			rounded = 8
		}
		disp := -i32(local_offsets[ret.local])
		for off := 0; off < rounded; off += 8 {
			mov_m64_r64(&m.e, .RBP, disp + i32(off), .RAX)
		}
	}

	tmp_pb := Proc_Builder{m = m}
	for loc, pi in layout.locations {
		if loc.kind != .Register {
			continue
		}
		ptype := pd.locals[pi].type
		disp := -i32(local_offsets[pi])
		pkind := types.kind_of(&m.program.types, ptype)
		if loc.float_reg {
			xmm := Xmm(u8(loc.reg_start))
			if types.info_of(&m.program.types, ptype).endian == 2 {
				if pkind == .F32 {
					movd_r32_xmm(&m.e, .RAX, xmm)
					emit_endian_mem_swap(&tmp_pb, ptype)
					mov_m32_r64(&m.e, .RBP, disp, .RAX)
				} else {
					movq_r64_xmm(&m.e, .RAX, xmm)
					emit_endian_mem_swap(&tmp_pb, ptype)
					mov_m64_r64(&m.e, .RBP, disp, .RAX)
				}
			} else if pkind == .F32 || pkind == .F16 {
				movss_m32_xmm(&m.e, .RBP, disp, xmm)
			} else {
				movsd_m64_xmm(&m.e, .RBP, disp, xmm)
			}
		} else if pkind == .Struct || pkind == .Array || pkind == .Union || pkind == .Complex64 || pkind == .Complex128 || pkind == .Simd || pkind == .Dynamic || pkind == .Map || pkind == .Quaternion64 || pkind == .Quaternion128 || pkind == .Quaternion256 || pkind == .Soa || pkind == .Matrix {
			for w in 0 ..< loc.words {
				if loc.word_reg[w] < 0 {
					continue
				}
				if loc.word_is_float[w] {
					if loc.word_high[w] {
						movhps_m64_xmm(&m.e, .RBP, disp + i32(w * 8), Xmm(u8(loc.word_reg[w])))
					} else {
						movq_r64_xmm(&m.e, .RAX, Xmm(u8(loc.word_reg[w])))
						mov_m64_r64(&m.e, .RBP, disp + i32(w * 8), .RAX)
					}
				} else {
					mov_m64_r64(&m.e, .RBP, disp + i32(w * 8), ARG_REGS[loc.word_reg[w]])
				}
			}
		} else if pkind == .String || pkind == .Slice || pkind == .Any || pkind == .Soa_Pointer || pkind == .Union || pkind == .Complex64 || pkind == .Complex128 || pkind == .Simd || pkind == .Quaternion64 || pkind == .Quaternion128 || pkind == .Quaternion256 || pkind == .I128 || pkind == .U128 || bitset_is_pair(&m.program.types, ptype) {
			is_wide_int := pkind == .I128 || pkind == .U128 || bitset_is_pair(&m.program.types, ptype)
			if is_wide_int && loc.words == 2 && (effective_endian(&m.program.types, ptype) == 2 || bitset_be_elem_size(&m.program.types, ptype) != 0) {
				mov_r64_r64(&m.e, .RAX, ARG_REGS[loc.word_reg[0]])
				mov_r64_r64(&m.e, .RDX, ARG_REGS[loc.word_reg[1]])
				if pkind == .Bit_Set {
					emit_bitset_endian_swap(&tmp_pb, ptype)
				} else {
					emit_endian_mem_swap(&tmp_pb, ptype)
				}
				mov_m64_r64(&m.e, .RBP, disp, .RAX)
				mov_m64_r64(&m.e, .RBP, disp + 8, .RDX)
			} else {
				for w in 0 ..< loc.words {
					mov_m64_r64(&m.e, .RBP, disp + i32(w * 8), ARG_REGS[loc.word_reg[w]])
				}
			}
		} else if is_int_scalar_kind(pkind) {
			if types.info_of(&m.program.types, ptype).endian == 2 {
				mov_r64_r64(&m.e, .RAX, ARG_REGS[loc.word_reg[0]])
				emit_endian_mem_swap(&tmp_pb, ptype)
				emit_store_int_reg_to_mem(&m.e, pkind, .RBP, disp, .RAX)
			} else {
				emit_store_int_reg_to_mem(&m.e, pkind, .RBP, disp, ARG_REGS[loc.word_reg[0]])
			}
		} else if pkind == .Bit_Set {
			mov_r64_r64(&m.e, .RAX, ARG_REGS[loc.word_reg[0]])
			emit_store_bitset_to_mem(&tmp_pb, ptype, .RBP, disp)
		} else {
			mov_m64_r64(&m.e, .RBP, disp, ARG_REGS[loc.word_reg[0]])
		}
	}
	// Stack-passed parameters are copied after register parameters so scratch
	// registers used by copies do not clobber incoming argument registers.
	for loc, pi in layout.locations {
		if loc.kind != .Stack {
			continue
		}
		ptype := pd.locals[pi].type
		disp := -i32(local_offsets[pi])
		pkind := types.kind_of(&m.program.types, ptype)
		stack_disp := 16 + i32(loc.stack_offset)
		if pkind == .F32 {
			movss_xmm_m32(&m.e, .XMM0, .RBP, stack_disp)
			movss_m32_xmm(&m.e, .RBP, disp, .XMM0)
		} else if pkind == .F64 {
			movsd_xmm_m64(&m.e, .XMM0, .RBP, stack_disp)
			movsd_m64_xmm(&m.e, .RBP, disp, .XMM0)
		} else if pkind == .String || pkind == .Slice || pkind == .Any || pkind == .Soa_Pointer || pkind == .Struct || pkind == .Array || pkind == .Union || pkind == .Complex64 || pkind == .Complex128 || pkind == .Simd || pkind == .Dynamic || pkind == .Soa || pkind == .Map || pkind == .Quaternion64 || pkind == .Quaternion128 || pkind == .Quaternion256 || pkind == .Matrix || pkind == .I128 || pkind == .U128 || pkind == .Bit_Set {
			emit_copy_rbp_to_rbp(&m.e, stack_disp, disp, loc.size)
		} else {
			if is_int_scalar_kind(pkind) {
				emit_load_int_from_mem(&m.e, .I64, .RBP, stack_disp)
				emit_store_rax_int_to_mem(&m.e, pkind, .RBP, disp)
			} else {
				mov_r64_m64(&m.e, .RAX, .RBP, stack_disp)
				mov_m64_r64(&m.e, .RBP, disp, .RAX)
			}
		}
	}

	if pd.context_local >= 0 {
		ctx_disp := -i32(local_offsets[pd.context_local])
		ctx_type := pd.locals[pd.context_local].type
		if types.kind_of(&m.program.types, ctx_type) == .Struct {
			if pd.name == "main" || pd.name == "__odinc_global_init" || !layout.has_context {
				ctx_init_pi := find_context_init_proc(&m.program.types, m.program, ctx_type)
				if ctx_init_pi >= 0 {
					lea_r64_m64(&m.e, .RDI, .RBP, ctx_disp)
					off_ci := call_rel32(&m.e)
					append(&m.call_fixups, Call_Fixup{disp_offset = off_ci, callee = ctx_init_pi})
				} else {
					xor_r32_r32(&m.e, .RAX, .RAX)
					size_ci := types.size_of(&m.program.types, ctx_type)
					off_ci2 := 0
					for off_ci2 + 8 <= size_ci {
						mov_m64_r64(&m.e, .RBP, ctx_disp + i32(off_ci2), .RAX)
						off_ci2 += 8
					}
					for off_ci2 < size_ci {
						mov_m8_r64(&m.e, .RBP, ctx_disp + i32(off_ci2), .RAX)
						off_ci2 += 1
					}
				}
			} else {
				mov_r64_r64(&m.e, .RAX, ARG_REGS[layout.context_reg])
				lea_r64_m64(&m.e, .RCX, .RBP, ctx_disp)
				emit_copy_bytes(&m.e, types.size_of(&m.program.types, ctx_type))
			}
		} else {
			if pd.name == "main" || !layout.has_context {
				xor_r32_r32(&m.e, .RAX, .RAX)
				mov_m64_r64(&m.e, .RBP, ctx_disp, .RAX)
			} else {
				mov_m64_r64(&m.e, .RBP, ctx_disp, ARG_REGS[layout.context_reg])
			}
		}
	}

	pb := Proc_Builder{
		m = m,
		procedure = pd,
		return_type = pd.return_type,
		local_offsets = local_offsets,
		frame_used = frame_used,
		arena_top = frame_used,
		arena_enabled = arena_enabled,
		out_area = out_area,
		frame_imm_offset = frame_imm_offset,
		aligned_frame = aligned_frame,
		sret_offset = sret_offset,
		uses_sret = uses_sret,
		is_multi_return = multi_return,
		no_bounds_check = pd.no_bounds_check,
		out_ptr_offset = out_ptr_offset,
		return_offsets = return_offsets,
		bounds_stubs = {-1, -1},
		rbx_save_offset = rbx_save_offset,
	}
	if pb.arena_enabled {
		// Permanent temps (and anything allocated outside a statement) live
		// above the arena window.
		pb.frame_used = frame_used + ARENA_BYTES
	}
	if pd.is_asm {
		asm_emit_procedure(&pb, pd, local_offsets)
	}
	// The mov peephole is only maintained by the direct statement emitter:
	// asm templates own their instruction stream (and their labels).
	if !pd.is_asm && !pd.is_naked {
		pb.m.e.peep.enabled = true
		peep_invalidate(&pb.m.e)
	}
	if pb.arena_enabled {
		pb.m.e.arena_top = i32(pb.arena_top)
		pb.m.e.arena_pins = {}
	}
	pb.m.e.dbg_count = m.dbg_sizes
	for stmt in pd.stmts {
		emit_stmt(&pb, stmt)
	}
	pb.m.e.dbg_count = false

	if len(pd.returns) == 0 {
		emit_and_pop_defers(&pb, 0)
		emit_epilogue(&pb)
	} else {
		ud2(&m.e)
	}
	emit_bounds_stubs(&pb)
	pb.m.e.arena_top = 0

	for fix in pb.jump_fixups {
		label := pb.labels[fix.label]
		if !label.bound {
			panic_msg := fmt.aprintf("unbound label %d in proc %s", fix.label, pd.name)
			assert(label.bound, panic_msg)
		}
	}
	relax_and_patch_jumps(m, &pb, offsets[index], proc_lens_before, deep_eq_lo)

	if os.get_env("ODINC_DEBUG_FRAME", context.temp_allocator) != "" {
		pinned := 0
		for w in pb.m.e.arena_pins {
			pinned += int(bits.count_ones(w))
		}
		fmt.eprintfln("frame: %s locals=%d total=%d arena_peak=%d pins=%d perm=%d granules=%d", pd.name, frame_used, pb.frame_used, pb.arena_peak, pinned, pb.arena_perm_bytes, bits.count_ones(pb.arena_granules))
	}
	// Patch the prologue frame reservation now that aggregate temps are known.
	// A realigned frame pointer sits below the original one, so the reservation
	// (measured from the unaligned rsp) must also cover the alignment slack;
	// otherwise temps allocated near frame_used fall below rsp and are
	// clobbered by outgoing call arguments staged there.
	frame_alloc := align_frame(pb.frame_used)
	if aligned_frame {
		frame_alloc = align_frame(pb.frame_used + max_local_align)
	}
	// The outgoing area is reserved below the frame, one shared area for
	// every call, sized by the largest call in the body.
	frame_alloc += align_frame(pb.out_max)
	// The prologue's r15 push sits above the frame but moved RSP down by 8:
	// pad the reservation so calls still see a 16-byte aligned RSP.
	if pb.arena_enabled {
		frame_alloc += 8
	}
	patch_u32(&m.e, frame_imm_offset, u32(frame_alloc))
	// The peephole never spans procedures.
	pb.m.e.peep.enabled = false
	pb.m.e.peep.valid = false
	peep_cache_clear(&pb.m.e)

	delete(pb.labels)
	delete(pb.jump_fixups)
	delete(pb.asm_fixups)
	delete(pb.loops)
	delete(pb.defers)
	delete(pb.defer_ctx_offs)
	if pb.multi_results != nil {
		delete(pb.multi_results)
	}
}

Ti_Fixup :: struct {
	reloc_index: int,
	tid: types.ID,
}

@(private)
ti_put_u64 :: proc(data: []u8, off: int, v: u64) {
	for i in 0 ..< 8 {
		data[off + i] = u8(v >> (8 * u32(i)))
	}
}

@(private)
ti_put_u32 :: proc(data: []u8, off: int, v: u32) {
	for i in 0 ..< 4 {
		data[off + i] = u8(v >> (8 * u32(i)))
	}
}

@(private)
ti_put_i32 :: proc(data: []u8, off: int, v: i32) {
	ti_put_u32(data, off, u32(v))
}

// Writes a placeholder pointer into .data and records an Abs64 relocation so
// the linker patches it with the final section virtual address.
@(private)
ti_put_ptr :: proc(m: ^Module_Builder, slot_off: int, target_off: int) {
	if target_off < 0 {
		return
	}
	ti_put_u64(m.data[:], slot_off, 0)
	append(&m.relocations, elf.Relocation{
		offset = u64(slot_off),
		kind = .Abs64,
		target = .Data,
		addend = i64(target_off),
		reloc_section = .Data,
	})
}

@(private)
ti_put_slice :: proc(m: ^Module_Builder, slot_off: int, target_off: int, length: int) {
	ti_put_ptr(m, slot_off, target_off)
	ti_put_u64(m.data[:], slot_off + 8, u64(length))
}

// ti_name interns a type-info name blob in the data image and returns its
// offset: identical names share one copy (the headers are {ptr, len}, so two
// fields named "data" pointing at the same bytes is exactly equivalent).
@(private)
ti_name :: proc(m: ^Module_Builder, s: string) -> int {
	if off, ok := m.ti_names[s]; ok {
		return off
	}
	off := len(m.data)
	for i in 0 ..< len(s) {
		append(&m.data, s[i])
	}
	m.ti_names[s] = off
	return off
}

@(private)
ti_field_off :: proc(tt: ^types.Table, struct_id: types.ID, name: string) -> int {
	data := types.struct_data(tt, struct_id)
	for f in data.fields {
		if f.name == name {
			return f.offset
		}
	}
	return -1
}

@(private)
map_base_type_id :: proc(tt: ^types.Table, tid: types.ID) -> types.ID {
	base := tid
	for types.is_distinct(tt, base) {
		base = types.elem_of(tt, base)
	}
	return base
}

@(private)
map_key_value_types :: proc(tt: ^types.Table, map_tid: types.ID) -> (key: types.ID, value: types.ID) {
	base := map_base_type_id(tt, map_tid)
	if types.kind_of(tt, base) != .Map {
		return types.INVALID, types.INVALID
	}
	info := types.info_of(tt, base)
	return info.key_elem, info.elem
}

@(private)
ensure_map_cell_info :: proc(m: ^Module_Builder, tid: types.ID) -> int {
	if off, ok := m.map_cell_offsets[tid]; ok {
		return off
	}
	tt := &m.program.types
	cell_struct := types.find_by_suffix(tt, "$Map_Cell_Info")
	if cell_struct == types.INVALID {
		return -1
	}
	sz := types.size_of(tt, tid)
	align := types.align_of(tt, tid)
	if align < 1 { align = 1 }
	// Oracle Map_Cell(T): #align(64) struct holding 64/size_of(T) elements
	// (1 when size is 0 or >= 64), size rounded up to a 64 multiple.
	epc := 1
	if sz > 0 && sz < 64 { epc = 64 / sz }
	cell_size := align_up_int(epc * max(sz, 0), 64)
	if cell_size < 64 { cell_size = 64 }
	if sz < 1 { sz = 1 }
	blob_size := types.size_of(tt, cell_struct)
	blob_align := types.align_of(tt, cell_struct)
	off := ti_alloc_data(m, blob_size, blob_align)
	m.map_cell_offsets[tid] = off
	put_cell_field :: proc(m2: ^Module_Builder, cs: types.ID, base: int, name: string, val: u64) {
		fo := ti_field_off(&m2.program.types, cs, name)
		if fo >= 0 {
			ti_put_u64(m2.data[:], base + fo, val)
		}
	}
	put_cell_field(m, cell_struct, off, "size_of_type", u64(sz))
	put_cell_field(m, cell_struct, off, "align_of_type", u64(align))
	put_cell_field(m, cell_struct, off, "size_of_cell", u64(cell_size))
	put_cell_field(m, cell_struct, off, "elements_per_cell", u64(epc))
	return off
}

@(private)
ti_put_code_ptr :: proc(m: ^Module_Builder, slot_off: int, code_off: int) {
	ti_put_u64(m.data[:], slot_off, 0)
	append(&m.relocations, elf.Relocation{
		offset = u64(slot_off),
		kind = .Abs64,
		target = .Text,
		addend = i64(code_off),
		reloc_section = .Data,
	})
}

@(private)
ensure_map_info :: proc(m: ^Module_Builder, map_tid: types.ID) -> int {
	tt := &m.program.types
	base := map_base_type_id(tt, map_tid)
	if types.kind_of(tt, base) != .Map {
		return -1
	}
	if off, ok := m.map_info_offsets[base]; ok {
		return off
	}
	mi_struct := types.find_by_suffix(tt, "$Map_Info")
	if mi_struct == types.INVALID {
		return -1
	}
	key_tid, val_tid := map_key_value_types(tt, map_tid)
	if key_tid == types.INVALID { return -1 }
	ks_off := ensure_map_cell_info(m, key_tid)
	vs_off := ensure_map_cell_info(m, val_tid)
	h_off := ensure_type_hasher(m, key_tid)
	e_off := ensure_type_equal(m, key_tid)
	blob_size := types.size_of(tt, mi_struct)
	blob_align := types.align_of(tt, mi_struct)
	off := ti_alloc_data(m, blob_size, blob_align)
	m.map_info_offsets[base] = off
	put_ptr_field :: proc(m2: ^Module_Builder, mi: types.ID, base_off: int, name: string, data_target: int) {
		fo := ti_field_off(&m2.program.types, mi, name)
		if fo >= 0 {
			ti_put_ptr(m2, base_off + fo, data_target)
		}
	}
	put_code_field :: proc(m2: ^Module_Builder, mi: types.ID, base_off: int, name: string, code_target: int) {
		fo := ti_field_off(&m2.program.types, mi, name)
		if fo >= 0 {
			ti_put_code_ptr(m2, base_off + fo, code_target)
		}
	}
	put_ptr_field(m, mi_struct, off, "ks", ks_off)
	put_ptr_field(m, mi_struct, off, "vs", vs_off)
	put_code_field(m, mi_struct, off, "key_hasher", h_off)
	put_code_field(m, mi_struct, off, "key_equal", e_off)
	return off
}

@(private)
emit_map_info_ref :: proc(p: ^Proc_Builder, map_tid: types.ID) {
	off := lea_rax_rip(&p.m.e)
	append(&p.m.relocations, elf.Relocation{
		offset = u64(off), kind = .PC32, target = .Data, addend = 0,
	})
	append(&p.m.map_info_fixups, Data_Reloc_Fixup{reloc_index = len(p.m.relocations) - 1, tid = map_tid})
}

@(private)
emit_map_cell_info_ref :: proc(p: ^Proc_Builder, cell_tid: types.ID) {
	off := lea_rax_rip(&p.m.e)
	append(&p.m.relocations, elf.Relocation{
		offset = u64(off), kind = .PC32, target = .Data, addend = 0,
	})
	append(&p.m.map_cell_fixups, Data_Reloc_Fixup{reloc_index = len(p.m.relocations) - 1, tid = cell_tid})
}

@(private)
emit_finalize_map_fixups :: proc(m: ^Module_Builder) {
	for fix in m.map_info_fixups {
		off := ensure_map_info(m, fix.tid)
		if off >= 0 && fix.reloc_index >= 0 && fix.reloc_index < len(m.relocations) {
			m.relocations[fix.reloc_index].addend = i64(off) - 4
		}
	}
	for fix in m.map_cell_fixups {
		off := ensure_map_cell_info(m, fix.tid)
		if off >= 0 && fix.reloc_index >= 0 && fix.reloc_index < len(m.relocations) {
			m.relocations[fix.reloc_index].addend = i64(off) - 4
		}
	}
}

@(private)
ti_variant_struct :: proc(m: ^Module_Builder, tid: types.ID) -> types.ID {
	tt := &m.program.types
	if types.is_rune(tt, tid) {
		return ti_suffix(m, "$Type_Info_Rune")
	}
	// Builtin bool-width types report the Boolean variant directly.
	{
		tn_vs := types.name_of(tt, tid)
		if tn_vs == "b8" || tn_vs == "b16" || tn_vs == "b32" || tn_vs == "b64" {
			return ti_suffix(m, "$Type_Info_Boolean")
		}
	}
	if types.is_distinct(tt, tid) {
		return ti_suffix(m, "$Type_Info_Named")
	}
	if types.is_enum(tt, tid) {
		return ti_suffix(m, "$Type_Info_Enum")
	}
	suffix := ""
	#partial switch types.kind_of(tt, tid) {
	case .Invalid:
		// Type id 0 is the invalid type. The reference's type_table[0] is a
		// zeroed Type_Info with no variant (__type_info_of returns it for
		// unknown ids and callers inspect its variant), so there is nothing
		// to describe here.
		return types.INVALID
	case .Bool: suffix = "$Type_Info_Boolean"
	case .F16, .F32, .F64: suffix = "$Type_Info_Float"
	case .Complex64, .Complex128: suffix = "$Type_Info_Complex"
	case .Quaternion64, .Quaternion128, .Quaternion256: suffix = "$Type_Info_Quaternion"
	case .String, .CString: suffix = "$Type_Info_String"
	case .Pointer, .Rawptr: suffix = "$Type_Info_Pointer"
	case .Multi_Pointer: suffix = "$Type_Info_Multi_Pointer"
	case .Procedure: suffix = "$Type_Info_Procedure"
	case .Array:
		ainfo_vs := types.info_of(tt, tid)
		if ainfo_vs.key_elem != types.INVALID && types.is_enum(tt, ainfo_vs.key_elem) {
			suffix = "$Type_Info_Enumerated_Array"
		} else {
			suffix = "$Type_Info_Array"
		}
	case .Slice: suffix = "$Type_Info_Slice"
	case .Dynamic:
		if types.info_of(tt, tid).is_fixed_cap {
			suffix = "$Type_Info_Fixed_Capacity_Dynamic_Array"
		} else {
			suffix = "$Type_Info_Dynamic_Array"
		}
	case .Soa: suffix = "$Type_Info_Struct"
	case .Soa_Pointer: suffix = "$Type_Info_Soa_Pointer"
	case .Struct:
		if types.struct_data(tt, tid).is_bit_field {
			suffix = "$Type_Info_Bit_Field"
		} else {
			suffix = "$Type_Info_Struct"
		}
	case .Union: suffix = "$Type_Info_Union"
	case .Map: suffix = "$Type_Info_Map"
	case .Bit_Set: suffix = "$Type_Info_Bit_Set"
	case .Simd: suffix = "$Type_Info_Simd_Vector"
	case .Matrix: suffix = "$Type_Info_Matrix"
	case .Any: suffix = "$Type_Info_Any"
	case .Typeid: suffix = "$Type_Info_Type_Id"
	case .Context: suffix = "$Type_Info_Struct"
	case:
		suffix = "$Type_Info_Integer"
	}
	if suffix == "$Type_Info_Struct" && types.kind_of(tt, tid) == .Context {
		if cid := types.find_runtime_context(tt); cid != types.INVALID {
			return cid
		}
	}
	return ti_suffix(m, suffix)
}

// ti_suffix memoizes builtin type lookups for the type-info phase: the suffix
// scan is linear in the type table, and blob emission asks thousands of times.
@(private)
ti_suffix :: proc(m: ^Module_Builder, suffix: string) -> types.ID {
	if id, ok := m.suffix_memo[suffix]; ok {
		return id
	}
	id := types.find_by_suffix(&m.program.types, suffix)
	m.suffix_memo[suffix] = id
	return id
}

@(private)
ti_alloc_data :: proc(m: ^Module_Builder, size: int, align: int) -> int {
	a := align
	if a < 1 {
		a = 1
	}
	target := align_up_int(len(m.data), a)
	for len(m.data) < target {
		append(&m.data, 0)
	}
	off := len(m.data)
	resize(&m.data, off + size)
	for k in off ..< off + size {
		m.data[k] = 0
	}
	return off
}

@(private)
ti_simple_compare :: proc(tt: ^types.Table, tid: types.ID, depth: int) -> bool {
	if depth > 8 {
		return false
	}
	if types.is_distinct(tt, tid) {
		return ti_simple_compare(tt, types.elem_of(tt, tid), depth + 1)
	}
	if types.is_enum(tt, tid) {
		return ti_simple_compare(tt, types.elem_of(tt, tid), depth + 1)
	}
	#partial switch types.kind_of(tt, tid) {
	case .Bool, .Int, .U8, .I8, .I16, .I32, .I64, .U16, .U32, .U64, .I128, .U128, .Rawptr, .Typeid:
		return true
	case .Pointer, .Multi_Pointer, .Soa_Pointer, .Procedure, .Bit_Set:
		return true
	case .Array, .Simd, .Matrix:
		return ti_simple_compare(tt, types.elem_of(tt, tid), depth + 1)
	case .Union:
		data := types.union_data(tt, tid)
		for v in data.variants {
			if !ti_simple_compare(tt, v, depth + 1) {
				return false
			}
		}
		return len(data.variants) == 1
	case .Struct:
		data := types.struct_data(tt, tid)
		if !data.complete {
			return false
		}
		if data.is_simple {
			return true
		}
		for f in data.fields {
			if !ti_simple_compare(tt, f.type, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

@(private)
ti_union_variant_tag_for :: proc(tt: ^types.Table, union_id, variant_struct: types.ID) -> u64 {
	udata := types.union_data(tt, union_id)
	for v, i in udata.variants {
		elem := v
		if types.kind_of(tt, elem) == .Pointer {
			elem = types.elem_of(tt, elem)
		}
		if elem == variant_struct {
			if udata.no_nil {
				return u64(i)
			}
			return u64(i + 1)
		}
	}
	return 0
}

@(private)
ti_put_uint_le :: proc(data: []u8, at, width: int, val: u64) {
	for i in 0 ..< width {
		if at + i >= 0 && at + i < len(data) {
			data[at + i] = u8(val >> u32(8 * i))
		}
	}
}

@(private)
ti_display_type_name :: proc(full: string) -> string {
	s := full
	if len(s) >= 5 && s[:5] == "__pkg" {
		for i in 5 ..< len(s) {
			if s[i] == '$' {
				s = s[i + 1:]
				break
			}
		}
	}
	for i in 0 ..< len(s) {
		if s[i] == '$' && i > 0 {
			return s[:i]
		}
	}
	return s
}

@(private)
ti_is_named_aggregate :: proc(tt: ^types.Table, tid: types.ID) -> bool {
	if types.is_distinct(tt, tid) {
		return false
	}
	is_aggregate := types.kind_of(tt, tid) == .Struct || types.kind_of(tt, tid) == .Union || types.is_enum(tt, tid)
	if !is_aggregate {
		return false
	}
	nm := ti_display_type_name(types.name_of(tt, tid))
	if len(nm) >= 5 && nm[:5] == "anon_" {
		return false
	}
	return len(nm) > 0
}

@(private)
ti_alloc :: proc(m: ^Module_Builder, tid: types.ID, ti_struct: types.ID, force_base: bool = false) -> int {
	if force_base {
		// The base blob of a named aggregate is memoized too: a type that
		// refers back to itself through its base variant would otherwise
		// expand without bound (the entry is inserted before the fields are
		// filled, so the recursive reference resolves to the final offset).
		if base, done := m.ti_base_offsets[tid]; done {
			return base
		}
	} else {
		if existing, found := m.ti_offsets[tid]; found {
			return existing
		}
	}
	tt := &m.program.types
	variant_id := ti_variant_struct(m, tid)
	is_distinct_named := types.is_distinct(tt, tid)
	is_named_agg := !is_distinct_named && !force_base && ti_is_named_aggregate(tt, tid)
	if is_named_agg {
		if nid := ti_suffix(m, "$Type_Info_Named"); nid != types.INVALID {
			variant_id = nid
		}
	}
	if variant_id == types.INVALID {
		return -1
	}
	blob_size := types.size_of(tt, variant_id)
	blob_align := types.align_of(tt, variant_id)
	if blob_size < 48 {
		// Variant structs embed the 48-byte Type_Info header; anything
		// smaller has a broken layout and cannot hold header fields.
		if !force_base {
			m.ti_offsets[tid] = -1
		}
		return -1
	}
	off := ti_alloc_data(m, blob_size, blob_align)
	if force_base {
		m.ti_base_offsets[tid] = off
	} else {
		m.ti_offsets[tid] = off
	}
	// Header fields.
	put_field_u64 :: proc(m2: ^Module_Builder, base: int, struct_id: types.ID, name: string, v: u64) {
		foff := ti_field_off(&m2.program.types, struct_id, name)
		if foff >= 0 {
			ti_put_u64(m2.data[:], base + foff, v)
		}
	}
	put_field_u32 :: proc(m2: ^Module_Builder, base: int, struct_id: types.ID, name: string, v: u32) {
		foff := ti_field_off(&m2.program.types, struct_id, name)
		if foff >= 0 {
			ti_put_u32(m2.data[:], base + foff, v)
		}
	}
	put_field_u8 :: proc(m2: ^Module_Builder, base: int, struct_id: types.ID, name: string, v: u8) {
		foff := ti_field_off(&m2.program.types, struct_id, name)
		if foff >= 0 && base + foff < len(m2.data) {
			m2.data[base + foff] = v
		}
	}
	put_field_ptr :: proc(m2: ^Module_Builder, base: int, struct_id: types.ID, name: string, target_off: int) {
		foff := ti_field_off(&m2.program.types, struct_id, name)
		if foff >= 0 {
			ti_put_ptr(m2, base + foff, target_off)
		}
	}
	put_field_slice :: proc(m2: ^Module_Builder, base: int, struct_id: types.ID, name: string, target_off: int, length: int) {
		foff := ti_field_off(&m2.program.types, struct_id, name)
		if foff >= 0 {
			ti_put_slice(m2, base + foff, target_off, length)
		}
	}
	ti_off_of :: proc(m2: ^Module_Builder, tid2: types.ID, ti_struct2: types.ID) -> int {
		if tid2 == types.INVALID || tid2 == 0 {
			return -1
		}
		return ti_alloc(m2, tid2, ti_struct2)
	}
	eff_tid := tid
	is_named := is_distinct_named || is_named_agg
	if is_distinct_named {
		eff_tid = types.elem_of(tt, tid)
	}
	put_field_u64(m, off, ti_struct, "size", u64(types.size_of(tt, tid)))
	put_field_u64(m, off, ti_struct, "align", u64(types.align_of(tt, tid)))
	put_field_u64(m, off, ti_struct, "id", u64(tid))
	flags: u32 = 0
	comparable := true
	kk := types.kind_of(tt, eff_tid)
	#partial switch kk {
	case .Slice, .Dynamic, .Map, .Procedure:
		comparable = false
	}
	if comparable {
		flags |= 1
	}
	if ti_simple_compare(tt, tid, 0) {
		flags |= 2
	}
	put_field_u32(m, off, ti_struct, "type_flags", flags)
	// Variant pointer + tag.
	variant_off := ti_field_off(tt, ti_struct, "variant")
	if variant_off >= 0 {
		ti_put_ptr(m, off + variant_off, off)
		union_id := types.INVALID
		for f in types.struct_data(tt, ti_struct).fields {
			if f.name == "variant" {
				union_id = f.type
				break
			}
		}
		if types.kind_of(tt, union_id) == .Union {
			udata := types.union_data(tt, union_id)
			tag_v := ti_union_variant_tag_for(tt, union_id, variant_id)
			ti_put_uint_le(m.data[:], off + variant_off + udata.tag_offset, udata.tag_size, tag_v)
		}
	}
	if is_named {
		base_off := -1
		if is_named_agg {
			base_off = ti_alloc(m, tid, ti_struct, true)
		} else {
			base_off = ti_off_of(m, eff_tid, ti_struct)
		}
		put_field_ptr(m, off, variant_id, "base", base_off)
		if foff := ti_field_off(tt, variant_id, "name"); foff >= 0 {
			short_name := types.short_display_type_name(tt, tid)
			str_off := ti_name(m, short_name)
			ti_put_slice(m, off + foff, str_off, len(short_name))
		}
		if foff := ti_field_off(tt, variant_id, "pkg"); foff >= 0 {
			// Only the entry package's name is known to the type table;
			// types from imported packages keep a mangled `__pkgN$` name
			// and report an empty package rather than a wrong one.
			pkg_name := ""
			full_name := types.name_of(tt, tid)
			if !(len(full_name) >= 5 && full_name[:5] == "__pkg") {
				pkg_name = tt.package_name
			}
			str_off := ti_name(m, pkg_name)
			ti_put_slice(m, off + foff, str_off, len(pkg_name))
		}
		return off
	}
	if types.is_enum(tt, tid) {
		base_tid := types.elem_of(tt, tid)
		put_field_ptr(m, off, variant_id, "base", ti_off_of(m, base_tid, ti_struct))
		names := m.program.enum_names[int(tid)] if m.program.enum_names != nil else nil
		values := m.program.enum_values[int(tid)] if m.program.enum_values != nil else nil
		if names != nil {
			arr_off := ti_alloc_data(m, len(names) * 16, 8)
			for nm, ni in names {
				str_off := ti_name(m, nm)
				ti_put_slice(m, arr_off + ni * 16, str_off, len(nm))
			}
			put_field_slice(m, off, variant_id, "names", arr_off, len(names))
			varr_off := ti_alloc_data(m, len(values) * 8, 8)
			for vv, vi in values {
				ti_put_u64(m.data[:], varr_off + vi * 8, vv)
			}
			put_field_slice(m, off, variant_id, "values", varr_off, len(values))
		} else if tt.anon_enum_members != nil {
			if ams, ok := tt.anon_enum_members[tid]; ok && len(ams) > 0 {
				arr_off := ti_alloc_data(m, len(ams) * 16, 8)
				for am, ni in ams {
					str_off := ti_name(m, am.name)
					ti_put_slice(m, arr_off + ni * 16, str_off, len(am.name))
				}
				put_field_slice(m, off, variant_id, "names", arr_off, len(ams))
				varr_off := ti_alloc_data(m, len(ams) * 8, 8)
				for am, vi in ams {
					ti_put_u64(m.data[:], varr_off + vi * 8, am.value)
				}
				put_field_slice(m, off, variant_id, "values", varr_off, len(ams))
			}
		}
		return off
	}
	#partial switch kk {
	case .Int, .I8, .I16, .I32, .I64, .U8, .U16, .U32, .U64, .I128, .U128:
		put_field_u8(m, off, variant_id, "signed", 1 if types.is_signed_integer(tt, tid) else 0)
		put_field_u8(m, off, variant_id, "endianness", types.info_of(tt, tid).endian)
	case .F16, .F32, .F64:
		put_field_u8(m, off, variant_id, "endianness", types.info_of(tt, tid).endian)
	case .String, .CString:
		put_field_u8(m, off, variant_id, "is_cstring", 1 if kk == .CString else 0)
		put_field_u8(m, off, variant_id, "encoding", types.info_of(tt, eff_tid).string_encoding)
	case .Pointer, .Multi_Pointer, .Soa_Pointer:
		elem_tid := types.elem_of(tt, tid)
		put_field_ptr(m, off, variant_id, "elem", ti_off_of(m, elem_tid, ti_struct))
	case .Rawptr:
	case .Array:
		info_ta := types.info_of(tt, eff_tid)
		elem_tid := types.elem_of(tt, eff_tid)
		put_field_ptr(m, off, variant_id, "elem", ti_off_of(m, elem_tid, ti_struct))
		put_field_u64(m, off, variant_id, "elem_size", u64(types.size_of(tt, elem_tid)))
		put_field_u64(m, off, variant_id, "count", u64(info_ta.array_len))
		if info_ta.key_elem != types.INVALID && types.is_enum(tt, info_ta.key_elem) {
			put_field_ptr(m, off, variant_id, "index", ti_off_of(m, info_ta.key_elem, ti_struct))
			einfo_ta := types.info_of(tt, info_ta.key_elem)
			put_field_u64(m, off, variant_id, "min_value", u64(einfo_ta.enum_min_value))
			put_field_u64(m, off, variant_id, "max_value", u64(einfo_ta.enum_max_value))
			put_field_u8(m, off, variant_id, "is_sparse", 1 if info_ta.is_sparse else 0)
		}
	case .Dynamic:
		elem_tid := types.elem_of(tt, tid)
		put_field_ptr(m, off, variant_id, "elem", ti_off_of(m, elem_tid, ti_struct))
		put_field_u64(m, off, variant_id, "elem_size", u64(types.size_of(tt, elem_tid)))
		if types.info_of(tt, eff_tid).is_fixed_cap {
			put_field_u64(m, off, variant_id, "capacity", u64(types.info_of(tt, eff_tid).array_len))
			put_field_u64(m, off, variant_id, "len_offset", u64(types.fixed_cap_len_offset(tt, elem_tid, types.info_of(tt, eff_tid).array_len)))
		}
	case .Slice:
		elem_tid := types.elem_of(tt, tid)
		put_field_ptr(m, off, variant_id, "elem", ti_off_of(m, elem_tid, ti_struct))
		put_field_u64(m, off, variant_id, "elem_size", u64(types.size_of(tt, elem_tid)))
	case .Simd:
		elem_tid := types.elem_of(tt, tid)
		put_field_ptr(m, off, variant_id, "elem", ti_off_of(m, elem_tid, ti_struct))
		put_field_u64(m, off, variant_id, "elem_size", u64(types.size_of(tt, elem_tid)))
		put_field_u64(m, off, variant_id, "count", u64(types.info_of(tt, tid).array_len))
	case .Matrix:
		minfo_ti := types.info_of(tt, eff_tid)
		elem_tid_m := types.elem_of(tt, eff_tid)
		put_field_ptr(m, off, variant_id, "elem", ti_off_of(m, elem_tid_m, ti_struct))
		put_field_u64(m, off, variant_id, "elem_size", u64(types.size_of(tt, elem_tid_m)))
		stride_ti := minfo_ti.mat_cols if minfo_ti.mat_row_major else minfo_ti.mat_rows
		put_field_u64(m, off, variant_id, "elem_stride", u64(stride_ti))
		put_field_u64(m, off, variant_id, "row_count", u64(minfo_ti.mat_rows))
		put_field_u64(m, off, variant_id, "column_count", u64(minfo_ti.mat_cols))
		put_field_u8(m, off, variant_id, "layout", 1 if minfo_ti.mat_row_major else 0)
	case .Map:
		minfo := types.info_of(tt, eff_tid)
		put_field_ptr(m, off, variant_id, "key", ti_off_of(m, minfo.key_elem, ti_struct))
		put_field_ptr(m, off, variant_id, "value", ti_off_of(m, minfo.elem, ti_struct))
		mi_off := ensure_map_info(m, tid)
		if mi_off >= 0 {
			put_field_ptr(m, off, variant_id, "map_info", mi_off)
		}
	case .Bit_Set:
		elem_tid := types.elem_of(tt, tid)
		put_field_ptr(m, off, variant_id, "elem", ti_off_of(m, elem_tid, ti_struct))
		bsz := types.size_of(tt, tid)
		bs_under_ti := types.info_of(tt, eff_tid).key_elem
		if bs_under_ti != types.INVALID {
			put_field_ptr(m, off, variant_id, "underlying", ti_off_of(m, bs_under_ti, ti_struct))
			put_field_u8(m, off, variant_id, "explicit_underlying", 1)
		} else {
			under_tid: types.ID = types.U64
			if types.info_of(tt, eff_tid).bitset_lower < 0 {
				switch bsz {
				case 1: under_tid = types.I8
				case 2: under_tid = types.I16
				case 4: under_tid = types.I32
				case 8: under_tid = types.I64
				case 16: under_tid = types.I128
				}
			} else {
				switch bsz {
				case 1: under_tid = types.U8
				case 2: under_tid = types.U16
				case 4: under_tid = types.U32
				case 8: under_tid = types.U64
				case 16: under_tid = types.U128
				}
			}
			put_field_ptr(m, off, variant_id, "underlying", ti_off_of(m, under_tid, ti_struct))
		}
		bsinfo_ti := types.info_of(tt, eff_tid)
		put_field_u64(m, off, variant_id, "lower", u64(bsinfo_ti.bitset_lower))
		put_field_u64(m, off, variant_id, "upper", u64(bsinfo_ti.bitset_upper))
	case .Struct, .Soa:
		data := types.struct_data(tt, tid)
		if data.is_bit_field {
			// `bit_field Backing { ... }`: the runtime describes the members
			// by bit size and bit offset into the backing integer instead of
			// byte offsets.
			put_field_ptr(m, off, variant_id, "backing_type", ti_off_of(m, data.bit_backing, ti_struct))
			bf_count := len(data.fields)
			bf_types_off := ti_alloc_data(m, bf_count * 8, 8)
			bf_names_off := ti_alloc_data(m, bf_count * 16, 8)
			bf_sizes_off := ti_alloc_data(m, bf_count * 8, 8)
			bf_offsets_off := ti_alloc_data(m, bf_count * 8, 8)
			bf_tags_off := ti_alloc_data(m, bf_count * 16, 8)
			for f, fi in data.fields {
				ti_put_ptr(m, bf_types_off + fi * 8, ti_off_of(m, f.type, ti_struct))
				str_off := ti_name(m, f.name)
				ti_put_slice(m, bf_names_off + fi * 16, str_off, len(f.name))
				ti_put_u64(m.data[:], bf_sizes_off + fi * 8, u64(f.bit_width))
				ti_put_u64(m.data[:], bf_offsets_off + fi * 8, u64(f.bit_offset))
				if len(f.tag) > 0 {
					tag_off := ti_name(m, f.tag)
					ti_put_slice(m, bf_tags_off + fi * 16, tag_off, len(f.tag))
				}
			}
			put_field_ptr(m, off, variant_id, "names", bf_names_off)
			put_field_ptr(m, off, variant_id, "types", bf_types_off)
			put_field_ptr(m, off, variant_id, "bit_sizes", bf_sizes_off)
			put_field_ptr(m, off, variant_id, "bit_offsets", bf_offsets_off)
			put_field_ptr(m, off, variant_id, "tags", bf_tags_off)
			put_field_u32(m, off, variant_id, "field_count", u32(bf_count))
			return off
		}
		count := len(data.fields)
		types_off := ti_alloc_data(m, count * 8, 8)
		names_off := ti_alloc_data(m, count * 16, 8)
		offsets_off := ti_alloc_data(m, count * 8, 8)
		flags_off := ti_alloc_data(m, count, 1)
		tags_off := ti_alloc_data(m, count * 16, 8)
		for f, fi in data.fields {
			ti_put_ptr(m, types_off + fi * 8, ti_off_of(m, f.type, ti_struct))
			str_off := ti_name(m, f.name)
			ti_put_slice(m, names_off + fi * 16, str_off, len(f.name))
			ti_put_u64(m.data[:], offsets_off + fi * 8, u64(f.offset))
			if len(f.tag) > 0 {
				tag_off := ti_name(m, f.tag)
				ti_put_slice(m, tags_off + fi * 16, tag_off, len(f.tag))
			}
			if f.is_using {
				m.data[flags_off + fi] = 1
			}
			if f.is_subtype {
				m.data[flags_off + fi] |= 2
			}
			for ti_ in 0 ..< len(f.tag) - 8 {
				if f.tag[ti_:ti_+9] == "soa_split" {
					m.data[flags_off + fi] |= 4
					break
				}
			}
		}
		put_field_ptr(m, off, variant_id, "types", types_off)
		put_field_ptr(m, off, variant_id, "names", names_off)
		put_field_ptr(m, off, variant_id, "offsets", offsets_off)
		put_field_ptr(m, off, variant_id, "field_flags", flags_off)
		put_field_ptr(m, off, variant_id, "tags", tags_off)
		put_field_u32(m, off, variant_id, "field_count", u32(count))
		sflags: u32 = 0
		if data.is_raw_union {
			sflags |= 2
		}
		if data.is_packed {
			sflags |= 1
		}
		put_field_u32(m, off, variant_id, "flags", sflags)
		// `.equal` is set iff the struct is comparable but not simple
		// (memcmp) comparable, matching the runtime Type_Info contract.
		if comparable && !ti_simple_compare(tt, tid, 0) {
			if foff_eq := ti_field_off(tt, variant_id, "equal"); foff_eq >= 0 {
				ti_put_code_ptr(m, off + foff_eq, ensure_type_equal(m, tid))
			}
		}
		if types.kind_of(tt, eff_tid) == .Soa {
			soa_info_ti := types.info_of(tt, eff_tid)
			put_field_u8(m, off, variant_id, "soa_kind", soa_info_ti.soa_kind)
			put_field_u32(m, off, variant_id, "soa_len", u32(soa_info_ti.array_len) if soa_info_ti.soa_kind == 1 || soa_info_ti.soa_kind == 4 else ~u32(0))
			put_field_ptr(m, off, variant_id, "soa_base_type", ti_off_of(m, soa_info_ti.elem, ti_struct))
		}
	case .Union:
		udata := types.union_data(tt, tid)
		varr_off := ti_alloc_data(m, len(udata.variants) * 8, 8)
		for v_id, vi in udata.variants {
			ti_put_ptr(m, varr_off + vi * 8, ti_off_of(m, v_id, ti_struct))
		}
		put_field_slice(m, off, variant_id, "variants", varr_off, len(udata.variants))
		put_field_u64(m, off, variant_id, "tag_offset", u64(udata.tag_offset))
		tag_tid := types.U64
		if udata.tag_size == 1 {
			tag_tid = types.U8
		} else if udata.tag_size == 2 {
			tag_tid = types.U16
		} else if udata.tag_size == 4 {
			tag_tid = types.U32
		}
		put_field_ptr(m, off, variant_id, "tag_type", ti_off_of(m, tag_tid, ti_struct))
		put_field_u8(m, off, variant_id, "no_nil", 1 if udata.no_nil else 0)
		put_field_u8(m, off, variant_id, "shared_nil", 1 if udata.shared_nil else 0)
		if comparable && !ti_simple_compare(tt, tid, 0) {
			if foff_eq := ti_field_off(tt, variant_id, "equal"); foff_eq >= 0 {
				ti_put_code_ptr(m, off + foff_eq, ensure_type_equal(m, tid))
			}
		}
	case .Procedure:
		pd := types.proc_data(tt, tid)
		params_off := ti_make_params_blob(m, ti_struct, pd.params[:], pd.param_names)
		results_off := ti_make_params_blob(m, ti_struct, pd.returns[:], nil)
		put_field_ptr(m, off, variant_id, "params", params_off)
		put_field_ptr(m, off, variant_id, "results", results_off)
		put_field_u8(m, off, variant_id, "variadic", 1 if pd.is_variadic else 0)
	}
	return off
}

@(private)
ti_make_params_blob :: proc(m: ^Module_Builder, ti_struct: types.ID, params: []types.ID, names: []string) -> int {
	tt := &m.program.types
	params_struct := ti_suffix(m, "$Type_Info_Parameters")
	if params_struct == types.INVALID {
		return -1
	}
	blob_size := types.size_of(tt, params_struct)
	off := ti_alloc_data(m, blob_size, types.align_of(tt, params_struct))
	if foff := ti_field_off(tt, ti_struct, "size"); foff >= 0 {
		ti_put_u64(m.data[:], off + foff, u64(blob_size))
	}
	if foff := ti_field_off(tt, ti_struct, "align"); foff >= 0 {
		ti_put_u64(m.data[:], off + foff, u64(types.align_of(tt, params_struct)))
	}
	if foff := ti_field_off(tt, params_struct, "types"); foff >= 0 {
		arr_off := ti_alloc_data(m, len(params) * 8, 8)
		for p_tid, pi in params {
			o := ti_alloc(m, p_tid, ti_struct)
			if o >= 0 {
				ti_put_ptr(m, arr_off + pi * 8, o)
			}
		}
		ti_put_slice(m, off + foff, arr_off, len(params))
	}
	if foff := ti_field_off(tt, params_struct, "names"); foff >= 0 {
		arr_off := ti_alloc_data(m, len(params) * 16, 8)
		for ni in 0 ..< len(params) {
			nm := ""
			if names != nil && ni < len(names) {
				nm = names[ni]
			}
			str_off := ti_name(m, nm)
			ti_put_slice(m, arr_off + ni * 16, str_off, len(nm))
		}
		ti_put_slice(m, off + foff, arr_off, len(params))
	}
	variant_off := ti_field_off(tt, ti_struct, "variant")
	if variant_off >= 0 {
		ti_put_ptr(m, off + variant_off, off)
		union_id := types.INVALID
		for f in types.struct_data(tt, ti_struct).fields {
			if f.name == "variant" {
				union_id = f.type
				break
			}
		}
		if union_id != types.INVALID && types.kind_of(tt, union_id) == .Union {
			udata := types.union_data(tt, union_id)
			tag_v := ti_union_variant_tag_for(tt, union_id, params_struct)
			ti_put_uint_le(m.data[:], off + variant_off + udata.tag_offset, udata.tag_size, tag_v)
		}
	}
	return off
}

@(private)
mark_ti_closure :: proc(tt: ^types.Table, tid: types.ID, needed: ^map[types.ID]bool, visited: ^map[types.ID]bool) {
	if tid <= 1 || int(tid) >= len(tt.infos) {
		return
	}
	if visited^[tid] {
		return
	}
	visited^[tid] = true
	needed^[tid] = true
	if types.is_distinct(tt, tid) || types.is_enum(tt, tid) {
		mark_ti_closure(tt, types.elem_of(tt, tid), needed, visited)
	}
	kind := types.kind_of(tt, tid)
	#partial switch kind {
	case .Array, .Matrix:
		mark_ti_closure(tt, types.elem_of(tt, tid), needed, visited)
		ainfo_mt := types.info_of(tt, tid)
		if ainfo_mt.key_elem != types.INVALID {
			mark_ti_closure(tt, ainfo_mt.key_elem, needed, visited)
		}
	case .Pointer, .Slice, .Dynamic, .Multi_Pointer, .Simd, .Bit_Set, .Soa_Pointer:
		mark_ti_closure(tt, types.elem_of(tt, tid), needed, visited)
	case .Map:
		inf := types.info_of(tt, map_base_type_id(tt, tid))
		mark_ti_closure(tt, inf.key_elem, needed, visited)
		mark_ti_closure(tt, inf.elem, needed, visited)
	case .Union:
		for v in types.union_data(tt, tid).variants {
			mark_ti_closure(tt, v, needed, visited)
		}
	case .Struct, .Soa:
		sdata_mt := types.struct_data(tt, tid)
		if sdata_mt.is_bit_field && sdata_mt.bit_backing != types.INVALID {
			mark_ti_closure(tt, sdata_mt.bit_backing, needed, visited)
		}
		for f in sdata_mt.fields {
			mark_ti_closure(tt, f.type, needed, visited)
		}
	case .Procedure:
		pd := types.proc_data(tt, tid)
		for p_id in pd.params {
			mark_ti_closure(tt, p_id, needed, visited)
		}
		for r_id in pd.returns {
			mark_ti_closure(tt, r_id, needed, visited)
		}
	}
}

@(private)
emit_type_info_blobs :: proc(m: ^Module_Builder) {
	if len(m.ti_fixups) == 0 && len(m.ti_table_relocs) == 0 {
		return
	}
	m.ti_offsets = make(map[types.ID]int)
	m.ti_base_offsets = make(map[types.ID]int)
	defer {
		delete(m.ti_offsets)
		m.ti_offsets = nil
		delete(m.ti_base_offsets)
		m.ti_base_offsets = nil
	}
	tt := &m.program.types
	// Expand the type table to all types reachable through type info blobs so
	// runtime type_info_of lookups on union variants, fields, etc. succeed.
	{
		initial := make([dynamic]types.ID, 0, len(m.needed_ti_table))
		defer delete(initial)
		for tid_k in m.needed_ti_table {
			append(&initial, tid_k)
		}
		visited := make(map[types.ID]bool)
		defer delete(visited)
		for tid_k in initial {
			mark_ti_closure(tt, tid_k, &m.needed_ti_table, &visited)
		}
	}
	ti_struct := ti_suffix(m, "$Type_Info")
	if m.dbg_sizes {
		m.dbg_type_count = len(tt.infos)
		m.dbg_needed_count = len(m.needed_ti_table)
	}
	if len(m.ti_table_relocs) > 0 {
		table_start := len(m.data)
		table_off := ti_alloc_data(m, len(tt.infos) * 8, 8)
		// Only the needed closure gets a real blob. Every other slot points at
		// the invalid Type_Info instead of staying nil: the runtime
		// __type_info_of probes this table as an open-addressing hash table and
		// stops at the first nil slot (base/runtime/core.odin), so a hole
		// breaks the probe chain of every type placed after it - even types
		// whose blobs exist. The invalid entry (id 0, no variant) is exactly
		// what __type_info_of returns for an unknown id, so a pruned type
		// degrades to the reference's unknown-id behaviour and no lookup of a
		// kept type can be lost to a hole.
		//
		// type_table[0] is the invalid type: callers inspect its variant, so
		// it must be a valid zeroed Type_Info, never nil.
		invalid_off := ti_alloc(m, 0, ti_struct)
		if invalid_off < 0 && ti_struct != types.INVALID {
			invalid_off = ti_alloc_data(m, types.size_of(tt, ti_struct), types.align_of(tt, ti_struct))
		}
		prune := invalid_off >= 0
		if prune {
			ti_put_ptr(m, table_off, invalid_off)
		}
		for tid_i in 1 ..< len(tt.infos) {
			if prune && !m.needed_ti_table[types.ID(tid_i)] {
				ti_put_ptr(m, table_off + tid_i * 8, invalid_off)
				continue
			}
			off_ti := ti_alloc(m, types.ID(tid_i), ti_struct)
			if off_ti >= 0 {
				ti_put_ptr(m, table_off + tid_i * 8, off_ti)
			} else if prune {
				// A needed type without an allocatable blob: keep the chain
				// intact rather than leaving a hole. Lookups of it return the
				// invalid entry either way.
				ti_put_ptr(m, table_off + tid_i * 8, invalid_off)
			}
		}
		if m.dbg_sizes {
			m.dbg_ti_table = len(m.data) - table_start
		}
		for rel_idx in m.ti_table_relocs {
			m.relocations[rel_idx].addend = i64(table_off) - 4
		}
		// Initialize the runtime type_table slice global so __type_info_of's
		// binary search over the dense table works.
		if m.global_offsets != nil {
			for &g_tt, gi_tt in m.program.globals {
				if types.kind_of(tt, g_tt.type) == .Slice {
					nm_tt := g_tt.name
					is_tt := false
					if len(nm_tt) >= 11 {
						for ci_tt in 0 ..= len(nm_tt) - 11 {
							if nm_tt[ci_tt:ci_tt+11] == "$type_table" { is_tt = true; break }
						}
					}
					if is_tt && gi_tt >= 0 && gi_tt < len(m.global_offsets) && m.global_offsets[gi_tt] >= 0 {
						ti_put_ptr(m, m.global_offsets[gi_tt], table_off)
						ti_put_u64(m.data[:], m.global_offsets[gi_tt] + 8, u64(len(tt.infos)))
					}
				}
			}
		}
	}
	fix_start := len(m.data)
	for fix in m.ti_fixups {
		off := ti_alloc(m, fix.tid, ti_struct)
		if off >= 0 {
			m.relocations[fix.reloc_index].addend = i64(off) - 4
		}
	}
	if m.dbg_sizes {
		m.dbg_ti_fixups = len(m.data) - fix_start
	}
}

// put_rodata_abs64 records an absolute 64-bit relocation into a @(rodata)
// global: the field at `field_off` in .rodata takes the address of `target`
// section plus `addend`.
@(private)
put_rodata_abs64 :: proc(m: ^Module_Builder, field_off: int, target: elf.Reloc_Target, addend: int) {
	append(&m.relocations, elf.Relocation{
		offset = u64(field_off),
		kind = .Abs64,
		target = target,
		addend = i64(addend),
		reloc_section = .Rodata,
	})
}

// put_rodata_u64 writes an already-final 64-bit value into the read-only image.
@(private)
put_rodata_u64 :: proc(m: ^Module_Builder, field_off: int, v: u64) {
	for k in 0 ..< 8 {
		m.rodata[field_off + k] = u8(v >> (8 * u32(k)))
	}
}

// emit_rodata_global_inits initializes a @(rodata) global statically: its
// runtime init descriptors become plain bytes plus absolute relocations in the
// read-only image, since nothing may write it at startup. The checker rejects
// a @(rodata) global whose initialization cannot be represented this way
// (see resolve_atomic_attrs' constant-initialization rule).
@(private)
emit_rodata_global_inits :: proc(m: ^Module_Builder, i: int, g: ^checked.Global, global_offsets: []int) {
	tt := &m.program.types
	base := global_offsets[i]
	kind := types.kind_of(tt, g.type)
	is_slice_lit := kind == .Slice && !g.zero_initialized && len(g.string_bytes) > 0
	if (kind == .CString || kind == .String || is_slice_lit) && !g.zero_initialized && !(kind == .String && len(g.string_bytes) == 0) {
		str_off := len(m.rodata)
		if is_slice_lit {
			for b in g.string_bytes {
				append(&m.rodata, b)
			}
		} else {
			str_off = rodata_string(m, g.string_bytes)
		}
		put_rodata_abs64(m, base, .Rodata, str_off)
		if kind != .CString {
			len_val := len(g.string_bytes)
			if types.info_of(tt, g.type).string_encoding == 1 && !is_slice_lit {
				len_val /= 2
			}
			if is_slice_lit {
				elem_size_sl := types.size_of(tt, types.elem_of(tt, g.type))
				if elem_size_sl > 0 {
					len_val /= elem_size_sl
				}
			}
			put_rodata_u64(m, base + 8, u64(len_val))
		}
	}
	for &init in g.inits {
		field := base + init.offset
		#partial switch init.kind {
		case .String, .CString:
			if init.kind == .String && len(init.bytes) == 0 {
				break
			}
			str_off := rodata_string(m, init.bytes)
			put_rodata_abs64(m, field, .Rodata, str_off)
			if init.kind == .String {
				put_rodata_u64(m, field + 8, u64(init.length))
			}

		case .Proc_Value:
			// The procedure's text offset is final only in finish_module.
			reloc_index := len(m.relocations)
			put_rodata_abs64(m, field, .Text, 0)
			append(&m.rodata_proc_fixups, Rodata_Proc_Fixup{reloc_index = reloc_index, callee = init.target})

		case .Pointer:
			put_rodata_abs64(m, field, global_section(m, init.target), global_offsets[init.target] + init.target_offset)

		case .Slice:
			put_rodata_abs64(m, field, global_section(m, init.target), global_offsets[init.target] + init.target_offset)
			put_rodata_u64(m, field + 8, u64(init.length))

		case .Slice_Literal:
			data_off := len(m.rodata)
			for b in init.bytes {
				append(&m.rodata, b)
			}
			put_rodata_abs64(m, field, .Rodata, data_off)
			put_rodata_u64(m, field + 8, u64(init.length))

		case .Soa_Slice:
			// #soa slice header: one pointer per column, then the length.
			back_g := &m.program.globals[init.target]
			bdata := types.struct_data(tt, strip_distinct_mat(tt, back_g.type))
			for col_b, ci_b in bdata.fields {
				put_rodata_abs64(m, field + ci_b * 8, global_section(m, init.target), global_offsets[init.target] + col_b.offset)
			}
			put_rodata_u64(m, field + len(bdata.fields) * 8, u64(init.length))
		}
	}
}

@(private)
emit_global_inits :: proc(m: ^Module_Builder, global_offsets: []int) {
	for &g, i in m.program.globals {
		if global_offsets[i] < 0 || g.is_thread_local {
			continue
		}
		if global_section(m, i) == .Rodata {
			emit_rodata_global_inits(m, i, &g, global_offsets)
			continue
		}
		kind := types.kind_of(&m.program.types, g.type)
		is_slice_lit := kind == .Slice && !g.zero_initialized && len(g.string_bytes) > 0
		if (kind == .CString || kind == .String || is_slice_lit) && !g.zero_initialized && !(kind == .String && len(g.string_bytes) == 0) {
			str_off := len(m.rodata)
			if is_slice_lit {
				for b in g.string_bytes {
					append(&m.rodata, b)
				}
			} else {
				str_off = rodata_string(m, g.string_bytes)
			}
			lea_off := lea_rax_rip(&m.e)
			append(&m.relocations, elf.Relocation{
				offset = u64(lea_off), kind = .PC32, target = .Rodata, addend = i64(str_off) - 4,
			})
			store_off := mov_rip_m64_r64(&m.e, .RAX)
			append(&m.relocations, elf.Relocation{
				offset = u64(store_off), kind = .PC32, target = global_section(m, i), addend = i64(global_offsets[i]) - 4,
			})
			if kind != .CString {
				len_val := len(g.string_bytes)
				if types.info_of(&m.program.types, g.type).string_encoding == 1 && !is_slice_lit {
					len_val /= 2
				}
				if is_slice_lit {
					elem_size_sl := types.size_of(&m.program.types, types.elem_of(&m.program.types, g.type))
					if elem_size_sl > 0 { len_val /= elem_size_sl }
				}
				mov_r64_imm64(&m.e, .RCX, u64(len_val))
				len_off := mov_rip_m64_r64(&m.e, .RCX)
				append(&m.relocations, elf.Relocation{
					offset = u64(len_off), kind = .PC32, target = global_section(m, i), addend = i64(global_offsets[i] + 8) - 4,
				})
			}
		}

		for &init in g.inits {
			#partial switch init.kind {
			case .String, .CString:
				if init.kind == .String && len(init.bytes) == 0 {
					break
				}
				str_off := rodata_string(m, init.bytes)
				lea_off := lea_rax_rip(&m.e)
				append(&m.relocations, elf.Relocation{
					offset = u64(lea_off), kind = .PC32, target = .Rodata, addend = i64(str_off) - 4,
				})
				store_off := mov_rip_m64_r64(&m.e, .RAX)
				append(&m.relocations, elf.Relocation{
					offset = u64(store_off), kind = .PC32, target = global_section(m, i),
					addend = i64(global_offsets[i] + init.offset) - 4,
				})
				if init.kind == .String {
					mov_r64_imm64(&m.e, .RCX, u64(init.length))
					len_off := mov_rip_m64_r64(&m.e, .RCX)
					append(&m.relocations, elf.Relocation{
						offset = u64(len_off), kind = .PC32, target = global_section(m, i),
						addend = i64(global_offsets[i] + init.offset + 8) - 4,
					})
				}

			case .Proc_Value:
				callee_p := &m.program.procs[init.target]
				if callee_p.is_foreign && !is_stub_runtime_foreign(callee_p) {
					symbol := callee_p.foreign_link_name
					if symbol == "" {
						symbol = callee_p.name
					}
					symbol = foreign_symbol_name(symbol)
					lea_off := lea_rax_rip(&m.e)
					append(&m.relocations, elf.Relocation{
						offset = u64(lea_off), kind = .PLT32, target = .Symbol, symbol = symbol, addend = -4,
					})
				} else {
					lea_off := lea_rax_rip(&m.e)
					append(&m.proc_value_fixups, Call_Fixup{disp_offset = lea_off, callee = init.target})
				}
				store_off := mov_rip_m64_r64(&m.e, .RAX)
				append(&m.relocations, elf.Relocation{
					offset = u64(store_off), kind = .PC32, target = global_section(m, i),
					addend = i64(global_offsets[i] + init.offset) - 4,
				})

			case .Pointer:
				lea_off := lea_rax_rip(&m.e)
				append(&m.relocations, elf.Relocation{
					offset = u64(lea_off), kind = .PC32, target = global_section(m, init.target),
					addend = i64(global_offsets[init.target] + init.target_offset) - 4,
				})
				store_off := mov_rip_m64_r64(&m.e, .RAX)
				append(&m.relocations, elf.Relocation{
					offset = u64(store_off), kind = .PC32, target = global_section(m, i),
					addend = i64(global_offsets[i] + init.offset) - 4,
				})

			case .Slice:
				lea_off := lea_rax_rip(&m.e)
				append(&m.relocations, elf.Relocation{
					offset = u64(lea_off), kind = .PC32, target = global_section(m, init.target),
					addend = i64(global_offsets[init.target] + init.target_offset) - 4,
				})
				store_off := mov_rip_m64_r64(&m.e, .RAX)
				append(&m.relocations, elf.Relocation{
					offset = u64(store_off), kind = .PC32, target = global_section(m, i),
					addend = i64(global_offsets[i] + init.offset) - 4,
				})
				mov_r64_imm64(&m.e, .RCX, u64(init.length))
				len_off := mov_rip_m64_r64(&m.e, .RCX)
				append(&m.relocations, elf.Relocation{
					offset = u64(len_off), kind = .PC32, target = global_section(m, i),
					addend = i64(global_offsets[i] + init.offset + 8) - 4,
				})

			case .Slice_Literal:
				data_off := len(m.rodata)
				for b in init.bytes {
					append(&m.rodata, b)
				}
				lea_off := lea_rax_rip(&m.e)
				append(&m.relocations, elf.Relocation{
					offset = u64(lea_off), kind = .PC32, target = .Rodata,
					addend = i64(data_off) - 4,
				})
				store_off := mov_rip_m64_r64(&m.e, .RAX)
				append(&m.relocations, elf.Relocation{
					offset = u64(store_off), kind = .PC32, target = global_section(m, i),
					addend = i64(global_offsets[i] + init.offset) - 4,
				})
				mov_r64_imm64(&m.e, .RCX, u64(init.length))
				len_off := mov_rip_m64_r64(&m.e, .RCX)
				append(&m.relocations, elf.Relocation{
					offset = u64(len_off), kind = .PC32, target = global_section(m, i),
					addend = i64(global_offsets[i] + init.offset + 8) - 4,
				})

			case .Soa_Slice:
				// #soa slice header: one pointer per column, then the length.
				back_g := &m.program.globals[init.target]
				bdata := types.struct_data(&m.program.types, strip_distinct_mat(&m.program.types, back_g.type))
				for col_b, ci_b in bdata.fields {
					lea_off_b := lea_rax_rip(&m.e)
					append(&m.relocations, elf.Relocation{
						offset = u64(lea_off_b), kind = .PC32, target = global_section(m, init.target),
						addend = i64(global_offsets[init.target] + col_b.offset) - 4,
					})
					store_off_b := mov_rip_m64_r64(&m.e, .RAX)
					append(&m.relocations, elf.Relocation{
						offset = u64(store_off_b), kind = .PC32, target = global_section(m, i),
						addend = i64(global_offsets[i] + init.offset + ci_b * 8) - 4,
					})
				}
				mov_r64_imm64(&m.e, .RCX, u64(init.length))
				len_off_b := mov_rip_m64_r64(&m.e, .RCX)
				append(&m.relocations, elf.Relocation{
					offset = u64(len_off_b), kind = .PC32, target = global_section(m, i),
					addend = i64(global_offsets[i] + init.offset + len(bdata.fields) * 8) - 4,
				})
			}
		}
	}
}

@(private)
mark_reachable_proc :: proc(program: ^checked.Program, reach: []bool, work: ^[dynamic]int, idx: int) {
	if idx < 0 || idx >= len(reach) {
		return
	}
	was_needed := reach[idx]
	if !was_needed {
		reach[idx] = true
		append(work, idx)
	}
	if program != nil && idx < len(program.procs) {
		cp_dp := &program.procs[idx]
		if cp_dp.deferred_kind != .None && cp_dp.deferred_proc >= 0 && cp_dp.deferred_proc != idx && cp_dp.deferred_proc < len(reach) && !reach[cp_dp.deferred_proc] {
			mark_reachable_proc(program, reach, work, cp_dp.deferred_proc)
		}
	}
}

@(private)
mark_reachable_global :: proc(program: ^checked.Program, reach_g: []bool, work_g: ^[dynamic]int, idx: int) {
	if idx < 0 || idx >= len(reach_g) {
		return
	}
	if !reach_g[idx] {
		reach_g[idx] = true
		append(work_g, idx)
	}
}

// collect_ti_need_here applies the type-info need rules of one expression
// node: types a runtime __type_info_of lookup can ask for without any emitted
// relocation naming them (an interface conversion bakes the dynamic type id, a
// typeid literal is an immediate). The reach walk and the package emission
// records share these rules: a pruned body is not in the AST, so its stored
// record is the only source of its needs.
@(private)
collect_ti_need_here :: proc(e: ^checked.Expr, n_types: int, needed_ti: ^map[types.ID]bool) {
	if e.kind == .Conversion && e.type == types.ANY && e.left != nil {
		if e.left.type != types.ANY && e.left.type != types.INVALID && e.left.type != types.VOID {
			needed_ti^[e.left.type] = true
		}
	}
	if e.kind == .Int_Literal && e.type == types.TYPEID {
		tid := types.ID(e.int_value)
		if tid > 1 && int(tid) < n_types {
			needed_ti^[tid] = true
		}
	}
	if e.kind == .Type_Info_Of && !e.dyn_ti {
		tid := types.ID(e.int_value)
		if tid > 1 && int(tid) < n_types {
			needed_ti^[tid] = true
		}
	}
}

@(private)
collect_ti_need_expr :: proc(e: ^checked.Expr, n_types: int, needed_ti: ^map[types.ID]bool) {
	if e == nil {
		return
	}
	collect_ti_need_here(e, n_types, needed_ti)
	collect_ti_need_expr(e.left, n_types, needed_ti)
	collect_ti_need_expr(e.right, n_types, needed_ti)
	collect_ti_need_expr(e.low, n_types, needed_ti)
	collect_ti_need_expr(e.high, n_types, needed_ti)
	for a in e.args {
		collect_ti_need_expr(a, n_types, needed_ti)
	}
}

// collect_ti_need_stmt is collect_ti_need_expr over a whole statement tree,
// mirroring the shape walk of collect_reach_stmt_backend.
@(private)
collect_ti_need_stmt :: proc(st: ^checked.Stmt, n_types: int, needed_ti: ^map[types.ID]bool) {
	if st == nil {
		return
	}
	collect_ti_need_expr(st.lhs, n_types, needed_ti)
	for le in st.lhs_list {
		collect_ti_need_expr(le, n_types, needed_ti)
	}
	collect_ti_need_expr(st.expr, n_types, needed_ti)
	for ee in st.exprs {
		collect_ti_need_expr(ee, n_types, needed_ti)
	}
	collect_ti_need_expr(st.cond, n_types, needed_ti)
	collect_ti_need_expr(st.switch_base, n_types, needed_ti)
	collect_ti_need_stmt(st.init, n_types, needed_ti)
	collect_ti_need_stmt(st.post, n_types, needed_ti)
	for ch in st.body {
		collect_ti_need_stmt(ch, n_types, needed_ti)
	}
	for ch in st.else_body {
		collect_ti_need_stmt(ch, n_types, needed_ti)
	}
	for &c in st.cases {
		for v in c.values {
			collect_ti_need_expr(v, n_types, needed_ti)
		}
		for ch in c.body {
			collect_ti_need_stmt(ch, n_types, needed_ti)
		}
	}
}

@(private)
collect_reach_expr_backend :: proc(e: ^checked.Expr, program: ^checked.Program, reach: []bool, work: ^[dynamic]int, reach_g: []bool, work_g: ^[dynamic]int, needed_ti: ^map[types.ID]bool) {
	if e == nil {
		return
	}
	if e.kind == .Call || e.kind == .Proc_Value {
		mark_reachable_proc(program, reach, work, e.callee)
	}
	if e.kind == .Global {
		mark_reachable_global(program, reach_g, work_g, e.global)
	}
	collect_ti_need_here(e, len(program.types.infos), needed_ti)
	collect_reach_expr_backend(e.left, program, reach, work, reach_g, work_g, needed_ti)
	collect_reach_expr_backend(e.right, program, reach, work, reach_g, work_g, needed_ti)
	collect_reach_expr_backend(e.low, program, reach, work, reach_g, work_g, needed_ti)
	collect_reach_expr_backend(e.high, program, reach, work, reach_g, work_g, needed_ti)
	for a in e.args {
		collect_reach_expr_backend(a, program, reach, work, reach_g, work_g, needed_ti)
	}
}

@(private)
collect_reach_stmt_backend :: proc(st: ^checked.Stmt, program: ^checked.Program, reach: []bool, work: ^[dynamic]int, reach_g: []bool, work_g: ^[dynamic]int, needed_ti: ^map[types.ID]bool) {
	if st == nil {
		return
	}
	collect_reach_expr_backend(st.lhs, program, reach, work, reach_g, work_g, needed_ti)
	for le in st.lhs_list {
		collect_reach_expr_backend(le, program, reach, work, reach_g, work_g, needed_ti)
	}
	collect_reach_expr_backend(st.expr, program, reach, work, reach_g, work_g, needed_ti)
	for ee in st.exprs {
		collect_reach_expr_backend(ee, program, reach, work, reach_g, work_g, needed_ti)
	}
	collect_reach_expr_backend(st.cond, program, reach, work, reach_g, work_g, needed_ti)
	collect_reach_expr_backend(st.switch_base, program, reach, work, reach_g, work_g, needed_ti)
	collect_reach_stmt_backend(st.init, program, reach, work, reach_g, work_g, needed_ti)
	collect_reach_stmt_backend(st.post, program, reach, work, reach_g, work_g, needed_ti)
	for ch in st.body {
		collect_reach_stmt_backend(ch, program, reach, work, reach_g, work_g, needed_ti)
	}
	for ch in st.else_body {
		collect_reach_stmt_backend(ch, program, reach, work, reach_g, work_g, needed_ti)
	}
	for &c in st.cases {
		for v in c.values {
			collect_reach_expr_backend(v, program, reach, work, reach_g, work_g, needed_ti)
		}
		for ch in c.body {
			collect_reach_stmt_backend(ch, program, reach, work, reach_g, work_g, needed_ti)
		}
	}
}

@(private)
reach_tid_is_map :: proc(tt: ^types.Table, tid: types.ID) -> bool {
	cur := tid
	if types.kind_of(tt, cur) == .Pointer {
		cur = types.elem_of(tt, cur)
	}
	for types.is_distinct(tt, cur) {
		cur = types.elem_of(tt, cur)
	}
	return types.kind_of(tt, cur) == .Map
}

@(private)
Map_Op_Needs :: struct {
	lookup:  bool,
	set:     bool,
	erase:   bool,
	clear:   bool,
	reserve: bool,
}

@(private)
collect_map_op_needs_expr :: proc(e: ^checked.Expr, tt: ^types.Table, needs: ^Map_Op_Needs, as_lhs: bool) {
	if e == nil { return }
	if e.kind == .Index && reach_tid_is_map(tt, e.left.type) {
		if as_lhs {
			needs.set = true
		} else {
			needs.lookup = true
		}
	}
	if e.kind == .Binary && (e.binary_op == .In || e.binary_op == .Not_In) && reach_tid_is_map(tt, e.right.type) {
		needs.lookup = true
	}
	if e.kind == .Map_Literal {
		needs.set = true
	}
	if e.kind == .Make && reach_tid_is_map(tt, e.type) && (e.left != nil || e.right != nil) {
		// make(map, capacity) reserves the bucket block through the
		// runtime's reserve wrapper, called directly from emitted code.
		needs.reserve = true
	}
	if e.kind == .Clear && reach_tid_is_map(tt, e.left.type) {
		if e.or_index == 1 {
			needs.erase = true
		} else {
			needs.clear = true
		}
	}
	collect_map_op_needs_expr(e.left, tt, needs, false)
	collect_map_op_needs_expr(e.right, tt, needs, false)
	collect_map_op_needs_expr(e.low, tt, needs, false)
	collect_map_op_needs_expr(e.high, tt, needs, false)
	for a in e.args {
		collect_map_op_needs_expr(a, tt, needs, false)
	}
}

@(private)
collect_map_op_needs_stmt :: proc(st: ^checked.Stmt, tt: ^types.Table, needs: ^Map_Op_Needs) {
	if st == nil { return }
	collect_map_op_needs_expr(st.lhs, tt, needs, st.kind == .Assign)
	for le in st.lhs_list {
		collect_map_op_needs_expr(le, tt, needs, st.kind == .Multi_Assign)
	}
	collect_map_op_needs_expr(st.expr, tt, needs, false)
	for ee in st.exprs {
		collect_map_op_needs_expr(ee, tt, needs, false)
	}
	collect_map_op_needs_expr(st.cond, tt, needs, false)
	collect_map_op_needs_stmt(st.init, tt, needs)
	collect_map_op_needs_stmt(st.post, tt, needs)
	for ch in st.body { collect_map_op_needs_stmt(ch, tt, needs) }
	for ch in st.else_body { collect_map_op_needs_stmt(ch, tt, needs) }
	for &c in st.cases {
		for v in c.values { collect_map_op_needs_expr(v, tt, needs, false) }
		for ch in c.body { collect_map_op_needs_stmt(ch, tt, needs) }
	}
}

@(private)
compute_reachable_procs :: proc(program: ^checked.Program, needed_ti: ^map[types.ID]bool, pkg_cache: ^Pkg_Emit_Cache = nil) -> (reach: []bool, reach_g: []bool) {
	reach = make([]bool, len(program.procs))
	reach_g = make([]bool, len(program.globals))
	work := make([dynamic]int, 0, 64)
	work_g := make([dynamic]int, 0, 64)
	defer delete(work)
	defer delete(work_g)
	// Procedures already expanded through a stored emission record. Only
	// used when a package was served from its interface (no checked body).
	expanded: []bool
	if pkg_cache != nil {
		expanded = make([]bool, len(program.procs))
		defer delete(expanded)
	}
	// Exported globals are roots: they are laid out and get a data symbol even
	// when no Odin code references them.
	for &g, i in program.globals {
		if g.is_export && !g.is_foreign {
			mark_reachable_global(program, reach_g, &work_g, i)
		}
	}
	for &p, i in program.procs {
		if p.name == "main" || p.is_init || p.is_fini || p.is_export {
			mark_reachable_proc(program, reach, &work, i)
		}
		if !p.is_foreign && !p.has_context && p.param_count == 0 && len(p.returns) == 1 && name_ends_with(p.name, "default_context") {
			mark_reachable_proc(program, reach, &work, i)
		}
		// The bounds-check failure paths call these directly from emitted
		// code, so no checked statement references them.
		for br in BOUNDS_ERROR_ROOT_NAMES {
			if proc_base_is(p.name, br) {
				mark_reachable_proc(program, reach, &work, i)
				break
			}
		}
	}
	for gi_dyn in program.global_init_procs {
		if gi_dyn >= 0 && gi_dyn < len(program.procs) {
			mark_reachable_proc(program, reach, &work, gi_dyn)
		}
	}
	map_roots_seeded := false
	for {
		for len(work) > 0 {
			i := work[len(work) - 1]
			resize(&work, len(work) - 1)
			p := &program.procs[i]
			if p.is_foreign {
				continue
			}
			// Procedures called from asm bodies are invisible to the statement
			// walk; the checker recorded them on the procedure.
			for at in p.asm_call_targets {
				mark_reachable_proc(program, reach, &work, at.proc_index)
			}
			for st in p.stmts {
				collect_reach_stmt_backend(st, program, reach, &work, reach_g, &work_g, needed_ti)
			}
		}
		for len(work_g) > 0 {
			gi := work_g[len(work_g) - 1]
			resize(&work_g, len(work_g) - 1)
			g := &program.globals[gi]
			if g.type == types.TYPEID {
				tid := types.ID(g.int_value)
				if tid > 1 && int(tid) < len(program.types.infos) {
					needed_ti^[tid] = true
				}
			}
			for &init in g.inits {
				#partial switch init.kind {
				case .Proc_Value:
					mark_reachable_proc(program, reach, &work, init.target)
				case .Pointer, .Slice, .Soa_Slice:
					mark_reachable_global(program, reach_g, &work_g, init.target)
				}
			}
		}
		if len(work) == 0 && len(work_g) == 0 {
			// A pruned package's procedures have no checked statements: their
			// callees and globals are only known from the stored emission
			// records. Expand them to a fixpoint; the loop above then treats
			// the newly reachable procedures like any AST-reachable one.
			if pkg_cache != nil && expand_pruned_reach(program, pkg_cache, reach, expanded, &work, reach_g, &work_g, needed_ti) {
				continue
			}
			if !map_roots_seeded {
				map_roots_seeded = true
				needs: Map_Op_Needs
				tt_r := &program.types
				for gi_r in 0 ..< len(program.procs) {
					if !reach[gi_r] { continue }
					pr := &program.procs[gi_r]
					if pr.is_foreign { continue }
					for st_r in pr.stmts {
						collect_map_op_needs_stmt(st_r, tt_r, &needs)
					}
				}
				if needs.lookup || needs.set || needs.erase || needs.clear || needs.reserve {
					for &p_m, i_m in program.procs {
						if p_m.is_foreign { continue }
						base_m := p_m.name
						for ci_m := len(base_m) - 1; ci_m >= 0; ci_m -= 1 {
							if base_m[ci_m] == '$' {
								base_m = base_m[ci_m + 1:]
								break
							}
						}
						want_m := false
						switch base_m {
						case "map_lookup_dynamic":
							want_m = needs.lookup
						case "__dynamic_map_set_without_hash":
							want_m = needs.set
						case "map_erase_dynamic":
							want_m = needs.erase
						case "map_clear_dynamic":
							want_m = needs.clear
						case "map_reserve_dynamic":
							want_m = needs.reserve
						}
						if want_m {
							mark_reachable_proc(program, reach, &work, i_m)
						}
					}
					if len(work) > 0 { continue }
				}
			}
			break
		}
	}
	return reach, reach_g
}

// pkg_identity_lookup resolves a stored call target to a procedure index.
@(private)
pkg_identity_lookup :: proc(c: ^Pkg_Emit_Cache, program: ^checked.Program, fix: Pkg_Call) -> (int, bool) {
	if fix.inst {
		return pkg_lookup_inst(c, program, fix.callee)
	}
	return pkg_lookup_proc(c, program, fix.callee)
}

// expand_pruned_reach marks the callees, globals and type-info needs of
// replayed procedures reachable. A package served from its interface has no
// checked statements, so the AST walk cannot see what its procedures call; the
// stored emission records can. Newly reachable procedures are pushed on the
// work queues and processed by the caller's fixpoint like any AST-reachable
// one. Returns true when anything was newly marked.
@(private)
expand_pruned_reach :: proc(program: ^checked.Program, c: ^Pkg_Emit_Cache, reach: []bool, expanded: []bool, work: ^[dynamic]int, reach_g: []bool, work_g: ^[dynamic]int, needed_ti: ^map[types.ID]bool) -> bool {
	if c.pruned == nil {
		// Nothing was served from an interface: every body is in the AST, so
		// the normal reach walk is complete. A stored record must not add
		// reachability here - it would lay out globals and specializations a
		// normal build does not, changing the emitted module.
		return false
	}
	progress := false
	for i in 0 ..< len(program.procs) {
		if !reach[i] || expanded[i] {
			continue
		}
		pi := pkg_index_of_proc(program.procs[i].name)
		// A record of a pruned package's procedure is the only description of
		// its body, so every dependency must resolve. A parsed package has a
		// real body: its record only adds reachability hints, and a miss there
		// must not abort the attempt.
		strict := pi > 0 && pi < len(c.pruned) && c.pruned[pi]
		expanded[i] = true
		progress = true
		// Closure proof: a record that is about to be replayed must have every
		// transitive dependency present and reachable. Anything missing aborts
		// the whole attempt (the driver retries from source) instead of
		// patching a call into a stub.
		_, rec := pkg_record_of(c, program, i)
		if rec == nil {
			if strict {
				c.aborted = true
				c.abort_name = program.procs[i].name
			}
			continue
		}
		if rec.alias_of != "" {
			// A folded procedure reaches exactly what its representative
			// reaches (its bytes are the representative's): the target must be
			// in the reach closure for the alias to have a placement at all.
			target: int
			ok: bool
			if rec.alias_inst {
				target, ok = pkg_lookup_inst(c, program, rec.alias_of)
			} else {
				target, ok = pkg_lookup_proc(c, program, rec.alias_of)
			}
			if !ok {
				if strict {
					c.aborted = true
					c.abort_name = rec.alias_of
				}
				continue
			}
			if !reach[target] {
				reach[target] = true
				append(work, target)
			}
			continue
		}
		for fix in rec.call_fixups {
			idx, ok := pkg_identity_lookup(c, program, fix)
			if !ok {
				if strict {
					c.aborted = true
					c.abort_name = fix.callee
				}
				continue
			}
			if !reach[idx] {
				reach[idx] = true
				append(work, idx)
			}
		}
		for fix in rec.proc_value_fixups {
			idx, ok := pkg_identity_lookup(c, program, fix)
			if !ok {
				if strict {
					c.aborted = true
					c.abort_name = fix.callee
				}
				continue
			}
			if !reach[idx] {
				reach[idx] = true
				append(work, idx)
			}
		}
		for rel in rec.relocations {
			if rel.class != PKG_REL_GLOBAL {
				continue
			}
			gi, ok := pkg_lookup_global(c, program, rel.global)
			if !ok {
				if strict {
					c.aborted = true
					c.abort_name = rel.global
				}
				continue
			}
			if !reach_g[gi] {
				reach_g[gi] = true
				append(work_g, gi)
			}
		}
		// Thread-local addresses are baked into instructions with no
		// relocation: the record's TLS global list is the only way to know
		// they are needed (and they must be laid out for the offsets to match).
		for tg in rec.tls_globals {
			gi, ok := pkg_lookup_global(c, program, tg.name)
			if ok && !reach_g[gi] {
				reach_g[gi] = true
				append(work_g, gi)
			}
		}
		for fix in rec.ti_fixups {
			if tid, ok := pkg_lookup_type(c, program, fix.key); ok {
				needed_ti^[tid] = true
			} else if strict {
				// The record references a type this program cannot resolve:
				// its type-info blob would be dropped from a replayed body.
				c.aborted = true
				c.abort_name = fix.key
			}
		}
		// Type-info needs with no emitted fixup (an interface conversion
		// bakes the dynamic type id; a typeid literal is an immediate): a
		// full build learns them from the AST reach walk, which a pruned body
		// does not have. The record carries them, or the replayed body would
		// look up a pruned dense-table slot.
		for key in rec.ti_needs {
			if tid, ok := pkg_lookup_type(c, program, key); ok {
				needed_ti^[tid] = true
			} else if strict {
				c.aborted = true
				c.abort_name = key
			}
		}
	}
	return progress
}

// emit_module emits an entry stub (freestanding syscall exit or C-ABI "main"
// wrapper) followed by every internal checked procedure in one .text image.
// Foreign procedures emit no code; their calls become relocations.
emit_module :: proc(program: ^checked.Program, freestanding: bool) -> Emitted_Module {
	return emit_module_cached(program, freestanding, nil, nil, context.allocator)
}

@(private)
debug_emit_sizes :: proc() -> bool {
	v, ok := os.lookup_env("ODINC_DEBUG_EMIT_SIZES", context.temp_allocator)
	if ok && v != "" && v != "0" {
		return true
	}
	// The image dump reuses the per-procedure size records for its symbol
	// table, so it turns the bookkeeping on too.
	d, dok := os.lookup_env("ODINC_DEBUG_EMIT_DUMP", context.temp_allocator)
	return dok && d != ""
}

// dump_emit_image writes the final text image and a symbol table
// (offset, size, name per line) under the ODINC_DEBUG_EMIT_DUMP prefix, so
// external disassemblers can be pointed at individual procedures. Offsets are
// final (after identical-code folding and relocation).
@(private)
dump_emit_image :: proc(m: ^Module_Builder, offsets: []int, text: []u8, prefix: string) {
	_ = os.write_entire_file(fmt.aprintf("%s.text", prefix), text)
	sb := strings.builder_make(context.temp_allocator)
	for s in m.dbg_proc_sizes {
		if s.index < 0 || s.index >= len(offsets) || offsets[s.index] <= 0 {
			continue
		}
		fmt.sbprintfln(&sb, "%d\t%d\t%s", offsets[s.index], s.bytes, s.name)
	}
	_ = os.write_entire_file(fmt.aprintf("%s.syms", prefix), strings.to_string(sb))
}

@(private)
module_builder_init :: proc(m: ^Module_Builder) {
	m.dbg_sizes = debug_emit_sizes()
	if v, ok := os.lookup_env("ODINC_DEBUG_JUMP", context.temp_allocator); ok && v != "" && v != "0" {
		m.dbg_jumps = true
	}
	m.needed_ti_table = make(map[types.ID]bool)
	m.map_info_fixups = make([dynamic]Data_Reloc_Fixup)
	m.map_cell_fixups = make([dynamic]Data_Reloc_Fixup)
	m.static_temp_fixups = make([dynamic]Static_Temp_Fixup)
	m.map_info_offsets = make(map[types.ID]int)
	m.map_cell_offsets = make(map[types.ID]int)
	m.hasher_offsets = make(map[types.ID]int)
	m.equal_offsets = make(map[types.ID]int)
	m.deep_eq_pending = make([dynamic]Deep_Eq_Pending)
	m.memcmp_offsets = make(map[int]int)
	m.ti_names = make(map[string]int)
	m.proc_by_base = make(map[string]int)
	m.suffix_memo = make(map[string]types.ID)
	m.cur_proc = -1
	m.hash_bytes_off = -1
	m.eq_bytes_off = -1
	m.hash_cstr_off = -1
	m.eq_cstr_off = -1
	m.hash_cstr16_off = -1
	m.eq_cstr16_off = -1
	m.tls_addr_off = -1
}

@(private)
module_builder_deinit :: proc(m: ^Module_Builder) {
	ssa_state_destroy(m)
	delete(m.needed_ti_table)
	delete(m.map_info_fixups)
	delete(m.map_cell_fixups)
	delete(m.static_temp_fixups)
	delete(m.map_info_offsets)
	delete(m.map_cell_offsets)
	delete(m.hasher_offsets)
	delete(m.equal_offsets)
	delete(m.deep_eq_pending)
	delete(m.memcmp_offsets)
	delete(m.ti_names)
	delete(m.proc_by_base)
	delete(m.suffix_memo)
	delete(m.reachable)
	delete(m.reachable_globals)
	delete(m.call_fixups)
	delete(m.proc_value_fixups)
	delete(m.helper_call_fixups)
	delete(m.hasher_value_fixups)
	delete(m.memcmp_fixups)
	delete(m.bounds_fixups)
	delete(m.relocations)
	delete(m.ti_fixups)
	delete(m.ti_table_relocs)
	delete(m.rodata)
	delete(m.data)
	delete(m.rodata_strings)
	delete(m.rodata_proc_fixups)
	delete(m.tls_offsets)
	delete(m.tls_used)
	delete(m.relative_calls)
	delete(m.dbg_proc_sizes)
}

// emit_module_full emits the module from scratch: entry stub, every reachable
// checked procedure, then the shared finalize in finish_module.
@(private)
emit_module_full :: proc(m: ^Module_Builder, offsets: []int, freestanding: bool, capture: ^Emit_Capture, pkg_cache: ^Pkg_Emit_Cache = nil) {
	program := m.program
	m.freestanding = freestanding
	proc_count := len(program.procs)
	m.reachable, m.reachable_globals = compute_reachable_procs(program, &m.needed_ti_table, pkg_cache)
	entry_lens := emit_lens(m)
	entry_start := len(m.e.code)

	// Lay out package-level variables in .data using their exact size/alignment.
	// CString globals get a zeroed slot here and are initialized by the entry
	// wrapper via code.
	global_offsets := make([]int, len(program.globals))
	defer delete(global_offsets)
	for i_gu in 0 ..< len(global_offsets) {
		global_offsets[i_gu] = -1
	}
	m.global_offsets = global_offsets
	for &g, i in program.globals {
		if !m.reachable_globals[i] || g.is_foreign {
			continue
		}
		// @(rodata) storage lives in the read-only image (thread-local storage
		// is a per-thread template in .data instead).
		img := &m.data
		if g.is_rodata && !g.is_thread_local {
			img = &m.rodata
		}
		size := types.size_of(&program.types, g.type)
		align := global_align_of(&program.types, g)
		if align < 1 {
			align = 1
		}
		target := align_up_int(len(img^), align)
		for len(img^) < target {
			append(img, 0)
		}
		global_offsets[i] = len(img^)
		kind := types.kind_of(&program.types, g.type)
		if kind == .Struct || kind == .Array || kind == .Union || kind == .Bit_Set || kind == .Simd || kind == .Map || kind == .Matrix || kind == .Quaternion64 || kind == .Quaternion128 || kind == .Quaternion256 || kind == .Soa || kind == .Any || ((kind == .Pointer || kind == .Multi_Pointer || kind == .Rawptr) && g.aggregate_bytes != nil) {
			if (kind == .Struct || kind == .Array || kind == .Bit_Set || kind == .Union) && bitset_type_has_be(&program.types, g.type) {
				// Sema's aggregate image holds BE bit sets in little-endian
				// logical byte order; the memory image must be BE.
				seg := make([]u8, size)
				defer delete(seg)
				if g.aggregate_bytes != nil {
					copy(seg, g.aggregate_bytes)
				}
				bitset_image_permute_be(&program.types, g.type, seg, 0)
				for bi in 0 ..< size {
					append(img, seg[bi])
				}
			} else {
				for bi in 0 ..< size {
					b := u8(0)
					if bi < len(g.aggregate_bytes) {
						b = g.aggregate_bytes[bi]
					}
					append(img, b)
				}
			}
			continue
		}
		if kind == .Complex64 || kind == .Complex128 {
			esz_cx := types.size_of(&program.types, types.elem_of(&program.types, g.type))
			parts_cx := [2]f64{g.float_value, g.imag_value}
			for pi_cx in 0 ..< 2 {
				bits_cx: u64 = transmute(u64)parts_cx[pi_cx] if esz_cx == 8 else u64(transmute(u32)f32(parts_cx[pi_cx]))
				for bi_cx in 0 ..< esz_cx {
					append(img, u8(bits_cx >> (8 * u32(bi_cx))))
				}
			}
			continue
		}
		if kind == .CString && g.int_value != 0 && g.string_bytes == nil && len(g.inits) == 0 {
			for bi_cstr in 0 ..< size {
				append(img, u8(g.int_value >> (8 * u32(bi_cstr))))
			}
			continue
		}
		if kind == .String || kind == .CString {
			for _ in 0 ..< size {
				append(img, 0)
			}
			continue
		}
		bits := u64(0)
		if types.is_integer(&program.types, g.type) || kind == .Bit_Set || kind == .Typeid {
			bits = g.int_value
		} else if kind == .Bool {
			bits = 1 if g.bool_value else 0
		} else if kind == .F64 {
			bits = transmute(u64)g.float_value
		} else if kind == .F32 {
			bits = u64(transmute(u32)f32(g.float_value))
		} else if kind == .F16 {
			bits = u64(types.f64_to_f16_bits(g.float_value))
		}
		is_be_global := types.info_of(&program.types, g.type).endian == 2 && size <= 8
		for bi in 0 ..< size {
			shift_amt := u32(bi) if !is_be_global else u32(size - 1 - bi)
			append(img, u8(bits >> (8 * shift_amt)))
		}
	}
	if m.dbg_sizes {
		m.dbg_globals_data = len(m.data)
		m.dbg_globals_rodat = len(m.rodata)
	}

	// Thread-local globals are not used from .data: each thread gets a block
	// copied from this template. Dynamic executables expose it as PT_TLS and
	// access it off the thread pointer (see emit_tls_addr); freestanding ones
	// keep the mmap-based registry helper (see ensure_tls_addr_helper).
	m.tls_offsets = make([]int, len(program.globals))
	for i_tls_init in 0 ..< len(m.tls_offsets) {
		m.tls_offsets[i_tls_init] = -1
	}
	{
		tls_template := make([dynamic]u8, 0, 64)
		defer delete(tls_template)
		tls_cur := 0
		tls_any := false
		tls_align := 1
		// The layout is canonical (sorted by global name), not program order:
		// offsets are baked into instructions without relocations, so a pruned
		// program that materializes the same TLS globals in a different order
		// must still produce the same layout (and the same layout fingerprint
		// for the emission caches).
		tls_indices := make([dynamic]int, 0, 8)
		defer delete(tls_indices)
		for &g_tls, i_tls in program.globals {
			if !g_tls.is_thread_local || !m.reachable_globals[i_tls] || g_tls.is_foreign {
				continue
			}
			append(&tls_indices, i_tls)
		}
		for a in 1 ..< len(tls_indices) {
			v := tls_indices[a]
			b := a
			for b > 0 && program.globals[tls_indices[b - 1]].name > program.globals[v].name {
				tls_indices[b] = tls_indices[b - 1]
				b -= 1
			}
			tls_indices[b] = v
		}
		for i_tls in tls_indices {
			g_tls := &program.globals[i_tls]
			tls_any = true
			sz_tls := types.size_of(&program.types, g_tls.type)
			al_tls := global_align_of(&program.types, g_tls^)
			if al_tls < 1 {
				al_tls = 1
			}
			if al_tls > tls_align {
				tls_align = al_tls
			}
			off_tls := align_up_int(tls_cur, al_tls)
			for len(tls_template) < off_tls {
				append(&tls_template, 0)
			}
			m.tls_offsets[i_tls] = off_tls
			kind_tls := types.kind_of(&program.types, g_tls.type)
			if kind_tls == .Struct || kind_tls == .Array || kind_tls == .Union || kind_tls == .Bit_Set || kind_tls == .Simd || kind_tls == .Map || kind_tls == .Matrix || kind_tls == .Quaternion64 || kind_tls == .Quaternion128 || kind_tls == .Quaternion256 || kind_tls == .Soa || ((kind_tls == .Pointer || kind_tls == .Multi_Pointer || kind_tls == .Rawptr) && g_tls.aggregate_bytes != nil) {
				if (kind_tls == .Struct || kind_tls == .Array || kind_tls == .Bit_Set || kind_tls == .Union) && bitset_type_has_be(&program.types, g_tls.type) {
					seg_tls := make([]u8, sz_tls)
					defer delete(seg_tls)
					if g_tls.aggregate_bytes != nil {
						copy(seg_tls, g_tls.aggregate_bytes)
					}
					bitset_image_permute_be(&program.types, g_tls.type, seg_tls, 0)
					for bi_tls in 0 ..< sz_tls {
						append(&tls_template, seg_tls[bi_tls])
					}
				} else {
					for bi_tls in 0 ..< sz_tls {
						b_tls: u8 = 0
						if bi_tls < len(g_tls.aggregate_bytes) {
							b_tls = g_tls.aggregate_bytes[bi_tls]
						}
						append(&tls_template, b_tls)
					}
				}
			} else if kind_tls == .Complex64 || kind_tls == .Complex128 {
				esz_tls := types.size_of(&program.types, types.elem_of(&program.types, g_tls.type))
				parts_tls := [2]f64{g_tls.float_value, g_tls.imag_value}
				for pi_tls in 0 ..< 2 {
					bits_tls: u64 = transmute(u64)parts_tls[pi_tls] if esz_tls == 8 else u64(transmute(u32)f32(parts_tls[pi_tls]))
					for bi_tls in 0 ..< esz_tls {
						append(&tls_template, u8(bits_tls >> (8 * u32(bi_tls))))
					}
				}
			} else if kind_tls == .CString && g_tls.int_value != 0 && g_tls.string_bytes == nil && len(g_tls.inits) == 0 {
				for bi_tls in 0 ..< sz_tls {
					append(&tls_template, u8(g_tls.int_value >> (8 * u32(bi_tls))))
				}
			} else if kind_tls == .String || kind_tls == .CString {
				for _ in 0 ..< sz_tls {
					append(&tls_template, 0)
				}
			} else {
				bits_tls: u64 = 0
				if types.is_integer(&program.types, g_tls.type) || kind_tls == .Bit_Set || kind_tls == .Typeid {
					bits_tls = g_tls.int_value
				} else if kind_tls == .Bool {
					bits_tls = 1 if g_tls.bool_value else 0
				} else if kind_tls == .F64 {
					bits_tls = transmute(u64)g_tls.float_value
				} else if kind_tls == .F32 {
					bits_tls = u64(transmute(u32)f32(g_tls.float_value))
				} else if kind_tls == .F16 {
					bits_tls = u64(types.f64_to_f16_bits(g_tls.float_value))
				}
				is_be_tls := types.info_of(&program.types, g_tls.type).endian == 2 && sz_tls <= 8
				for bi_tls in 0 ..< sz_tls {
					shift_tls := u32(bi_tls) if !is_be_tls else u32(sz_tls - 1 - bi_tls)
					append(&tls_template, u8(bits_tls >> (8 * u32(shift_tls))))
				}
			}
			tls_cur = off_tls + sz_tls
		}
		if tls_any {
			m.tls_align = tls_align
			for len(m.data) % tls_align != 0 {
				append(&m.data, 0)
			}
			m.tls_template_off = len(m.data)
			for b_tls in tls_template {
				append(&m.data, b_tls)
			}
			m.tls_template_size = len(tls_template)
			if freestanding || m.shared {
				for len(m.data) % 8 != 0 {
					append(&m.data, 0)
				}
				m.tls_registry_off = len(m.data)
				for _ in 0 ..< 131072 {
					append(&m.data, 0)
				}
				m.tls_lock_off = len(m.data)
				for _ in 0 ..< 8 {
					append(&m.data, 0)
				}
				m.tls_block_size = align_up_int(max(tls_cur, 1), 4096)
			}
		}
	}

	main_index := -1
	if m.dbg_sizes {
		m.dbg_tls_data = len(m.data) - m.dbg_globals_data
	}
	for i in 0 ..< proc_count {
		if program.procs[i].name == "main" {
			main_index = i
			break
		}
	}
	if !m.shared {
		assert(main_index >= 0)
	}

	if freestanding && !m.shared {
		// Raw Linux _start entry: RSP is 16-byte aligned at process entry. Initialize
		// globals, call odinc main, then exit with its result via SYS_exit.
		emit_global_inits(m, global_offsets)
		for gi_dyn in program.global_init_procs {
			xor_r32_r32(&m.e, .RDI, .RDI)
			ginit_off := call_rel32(&m.e)
			append(&m.call_fixups, Call_Fixup{disp_offset = ginit_off, callee = gi_dyn})
		}
	for ip in 0 ..< proc_count {
			if program.procs[ip].is_init {
				xor_r32_r32(&m.e, .RDI, .RDI)
				init_off := call_rel32(&m.e)
				append(&m.call_fixups, Call_Fixup{disp_offset = init_off, callee = ip})
			}
		}
		main_call_off := call_rel32(&m.e)
		append(&m.call_fixups, Call_Fixup{disp_offset = main_call_off, callee = main_index})
		push_r64(&m.e, .RAX)
		for fp := proc_count - 1; fp >= 0; fp -= 1 {
			if program.procs[fp].is_fini {
				xor_r32_r32(&m.e, .RDI, .RDI)
				fini_off := call_rel32(&m.e)
				append(&m.call_fixups, Call_Fixup{disp_offset = fini_off, callee = fp})
			}
		}
		pop_r64(&m.e, .RAX)
		if types.kind_of(&program.types, program.procs[main_index].return_type) == .Int {
			mov_r64_r64(&m.e, .RDI, .RAX)
		} else {
			mov_r32_imm32(&m.e, .RDI, 0)
		}
		mov_r32_imm32(&m.e, .RAX, 60) // SYS_exit
		syscall(&m.e)
	} else {
		// C-ABI main(argc, argv, envp) wrapper at text offset 0. The CRT calls this;
		// it calls odinc's main and returns its int result (or 0 for void main).
		push_r64(&m.e, .RBP)
		mov_r64_r64(&m.e, .RBP, .RSP)
		sub_r64_imm32(&m.e, .RSP, 16)
		mov_m64_r64(&m.e, .RBP, -8, .RDI)
		mov_m64_r64(&m.e, .RBP, -16, .RSI)
		// Initialize runtime.args__ (I = []cstring) from argc/argv.
		for &g_ar, gi_ar in program.globals {
			if !m.reachable_globals[gi_ar] || global_offsets[gi_ar] < 0 {
				continue
			}
			name_ar := g_ar.name
			is_args_global := name_ar == "args__" || (len(name_ar) > 7 && name_ar[len(name_ar) - 7:] == "$args__")
			if !is_args_global || types.kind_of(&program.types, g_ar.type) != .Union {
				continue
			}
			udata_ar := types.union_data(&program.types, g_ar.type)
			variant_ar: types.ID = types.INVALID
			for v_ar in udata_ar.variants {
				if types.kind_of(&program.types, v_ar) == .Slice && types.elem_of(&program.types, v_ar) == types.CSTRING {
					variant_ar = v_ar
					break
				}
			}
			if variant_ar == types.INVALID {
				continue
			}
			lea_off_ar := lea_rax_rip(&m.e)
			append(&m.relocations, elf.Relocation{
				offset = u64(lea_off_ar), kind = .PC32, target = .Data,
				addend = i64(global_offsets[gi_ar]) - 4,
			})
			mov_r64_m64(&m.e, .RCX, .RBP, -16)
			mov_m64_r64(&m.e, .RAX, 0, .RCX)
			mov_r64_m64(&m.e, .RCX, .RBP, -8)
			mov_m64_r64(&m.e, .RAX, 8, .RCX)
			if tag_ar, tag_ar_ok := types.union_tag_for_variant(&program.types, g_ar.type, variant_ar); tag_ar_ok && udata_ar.tag_size > 0 {
				mov_r64_imm64(&m.e, .RCX, tag_ar)
				emit_store_int_reg_to_mem(&m.e, union_tag_kind(udata_ar.tag_size), .RAX, i32(udata_ar.tag_offset), .RCX)
			}
			break
		}
		emit_global_inits(m, global_offsets)
		for gi_dyn in program.global_init_procs {
			xor_r32_r32(&m.e, .RDI, .RDI)
			ginit_off := call_rel32(&m.e)
			append(&m.call_fixups, Call_Fixup{disp_offset = ginit_off, callee = gi_dyn})
		}
	for ip2 in 0 ..< proc_count {
			if program.procs[ip2].is_init {
				xor_r32_r32(&m.e, .RDI, .RDI)
				init_off2 := call_rel32(&m.e)
				append(&m.call_fixups, Call_Fixup{disp_offset = init_off2, callee = ip2})
			}
		}
		if !m.shared {
			main_call_off := call_rel32(&m.e)
			append(&m.call_fixups, Call_Fixup{disp_offset = main_call_off, callee = main_index})
			push_r64(&m.e, .RAX)
			for fp2 := proc_count - 1; fp2 >= 0; fp2 -= 1 {
				if program.procs[fp2].is_fini {
					xor_r32_r32(&m.e, .RDI, .RDI)
					fini_off2 := call_rel32(&m.e)
					append(&m.call_fixups, Call_Fixup{disp_offset = fini_off2, callee = fp2})
				}
			}
			pop_r64(&m.e, .RAX)
			if types.kind_of(&program.types, program.procs[main_index].return_type) != .Int {
				mov_r32_imm32(&m.e, .RAX, 0)
			}
		}
		add_r64_imm32(&m.e, .RSP, 16)
		pop_r64(&m.e, .RBP)
		ret(&m.e)
	}

	if m.tls_block_size > 0 {
		ensure_tls_addr_helper(m)
	}
	if capture != nil {
		capture.entry = emit_range(entry_start, len(m.e.code), entry_lens, emit_lens(m))
	}
	if m.dbg_sizes {
		m.dbg_entry_bytes = len(m.e.code) - entry_start
	}

	for i in 0 ..< proc_count {
		if !m.reachable[i] {
			continue
		}
		// A cached package procedure is spliced back byte for byte; its
		// fixups are re-based by the text delta (see pkg_emit_cache.odin).
		if pkg_cache != nil && pkg_emit_try_replay(m, offsets, i, capture, pkg_cache) {
			continue
		}
		// A pruned package has no checked body here: emitting it normally
		// would silently produce an empty procedure. Abort instead; the
		// driver retries the whole build from source.
		// A procedure materialized from an interface has no checked body:
		// emitting it normally would silently produce a stub. This is checked
		// on the procedure itself, not on package classification, so a pruned
		// or partially pruned program cannot miss it.
		pd_ab := &m.program.procs[i]
		// A procedure with no checked body must replay, whatever else it is:
		// base:runtime procedures are all marked builtin wrappers, and many
		// of them have real bodies, so the wrapper exemption would let a
		// refused replay emit an empty stub. Foreign stubs lower from the
		// signature alone and stub declarations have no body by definition.
		needs_store := pd_ab.from_interface && !pd_ab.is_foreign && !pd_ab.is_stub
		if pkg_cache != nil && ((pkg_cache.require_replay != nil && i < len(pkg_cache.require_replay) && pkg_cache.require_replay[i]) || needs_store) {
			pkg_cache.aborted = true
			pkg_cache.abort_name = pd_ab.name
			return
		}
		dbg_start := len(m.e.code)
		if capture != nil {
			plens := emit_lens(m)
			tls_before := m.tls_refs
			tls_lo := len(m.tls_used)
			pstart, pend := emit_one_proc(m, offsets, i)
			capture.proc_ranges[i] = emit_range(pstart, pend, plens, emit_lens(m))
			capture.proc_tls[i] = m.tls_refs != tls_before
			if capture.proc_tls_globals != nil {
				capture.proc_tls_globals[i] = Span{lo = tls_lo, hi = len(m.tls_used)}
			}
		} else {
			emit_one_proc(m, offsets, i)
		}
		if m.dbg_sizes {
			append(&m.dbg_proc_sizes, Dbg_Proc_Size{name = program.procs[i].name, bytes = len(m.e.code) - dbg_start, start = dbg_start, index = i})
		}
		if os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
			// Every emitted procedure, direct ones included. Offsets are
			// module offsets: the linker prints the text's virtual address
			// under the same environment variable.
			fmt.eprintfln("emit: %s @%d", program.procs[i].name, offsets[i])
		}
	}
	m.proc_text_end = len(m.e.code)
	// Folded procedures replayed as aliases of a representative now get its
	// placement, or the attempt aborts (never a procedure without text).
	if pkg_cache != nil && len(pkg_cache.pending_aliases) > 0 {
		if !pkg_resolve_pending_aliases(pkg_cache, m, offsets, capture) {
			return
		}
	}
	if capture != nil {
		// Every byte of the text emitted so far must belong to the entry stub
		// or to one captured procedure: emission outside a procedure would be
		// invisible to the replay cache and to the strict replay invariant.
		if pkg_cache != nil {
			spans := make([dynamic]Emit_Span, 0, proc_count + 1)
			append(&spans, Emit_Span{lo = capture.entry.start, hi = capture.entry.end})
			for i in 0 ..< proc_count {
				rr := capture.proc_ranges[i]
				if rr.valid && rr.end > rr.start {
					append(&spans, Emit_Span{lo = rr.start, hi = rr.end})
				}
			}
			for a in 1 ..< len(spans) {
				v := spans[a]
				b := a
				for b > 0 && spans[b - 1].lo > v.lo {
					spans[b] = spans[b - 1]
					b -= 1
				}
				spans[b] = v
			}
			pos := 0
			for sp in spans {
				if sp.lo > pos {
					// Text emitted between procedures: helper code ensured
					// during a record's resolution. It is fresh in this run and
					// addressed through the helper maps, so it is not a replay
					// hazard; reported for diagnosis only.
					if pkg_cache.debug {
						fmt.eprintfln("emit: text [%d,%d) emitted outside any procedure", pos, sp.lo)
					}
				}
				if sp.hi > pos {
					pos = sp.hi
				}
			}
			if pos < len(m.e.code) && pkg_cache.debug {
				fmt.eprintfln("emit: text [%d,%d) emitted outside any procedure", pos, len(m.e.code))
			}
			delete(spans)
		}
		capture.helpers_empty = helpers_empty_now(m)
	}
}

// debug_report_sizes prints the ODINC_DEBUG_EMIT_SIZES attribution for the
// module just finished: section totals, text by category, the largest
// procedures and the per-package text aggregate, rodata and data by category.
@(private)
debug_report_sizes :: proc(m: ^Module_Builder) {
	text := len(m.e.code)
	rodata := len(m.rodata)
	data := len(m.data)
	n := len(m.dbg_proc_sizes)
	proc_total := 0
	for s in m.dbg_proc_sizes {
		proc_total += s.bytes
	}
	helpers := text - m.dbg_entry_bytes - m.dbg_bounds_code - m.dbg_ti_code - proc_total
	fmt.eprintfln("emit sizes: text=%d rodata=%d data=%d addr_folds=%d cache_hits=%d cache_restores=%d store_redundant=%d", text, rodata, data, m.e.peep.dbg_folds, m.e.peep.dbg_cache_hits, m.e.peep.dbg_cache_restores, m.e.peep.dbg_store_redundant)
	fmt.eprintfln("emit sizes: frame-mem local=%d arena=%d perm=%d disp8=%d disp32=%d operand-bytes=%d",
		m.e.dbg_mem_local, m.e.dbg_mem_arena, m.e.dbg_mem_perm, m.e.dbg_mem_disp8, m.e.dbg_mem_disp32, m.e.dbg_mem_bytes)
	fmt.eprintln("emit sizes: perm-access buckets (256B above arena window):", m.e.dbg_perm_buckets)
	fmt.eprintln("emit sizes: local-access buckets (128B below rbp):", m.e.dbg_local_buckets)
	fmt.eprintfln("emit sizes: text: entry=%d procs=%d (%d proc(s)) helpers=%d bounds-helper=%d type-info=%d",
		m.dbg_entry_bytes, proc_total, len(m.dbg_proc_sizes), helpers, m.dbg_bounds_code, m.dbg_ti_code)
	lazy_data := len(m.data) - m.ti_data_start
	zero_data := 0
	for b in m.data {
		if b == 0 {
			zero_data += 1
		}
	}
	fmt.eprintfln("emit sizes: data: globals=%d tls=%d lazy(type/map info, static temps)=%d zero-bytes=%d",
		m.dbg_globals_data, m.dbg_tls_data, lazy_data, zero_data)
	fmt.eprintfln("emit sizes: rodata: strings=%d globals=%d other=%d",
		m.dbg_rodata_strs, m.dbg_globals_rodat, rodata - m.dbg_rodata_strs - m.dbg_globals_rodat)
	// Exact duplicate bodies remaining after folding: anything here means the
	// fold could not merge a byte-identical pair (address taken, exported, or
	// different callees/data at the same bytes).
	dup_bytes := 0
	dup_procs := 0
	for a in 0 ..< n {
		sa := m.dbg_proc_sizes[a]
		if sa.bytes == 0 {
			continue
		}
		for b in a + 1 ..< n {
			sb := m.dbg_proc_sizes[b]
			if sb.bytes != sa.bytes {
				continue
			}
			same := true
			for k in 0 ..< sa.bytes {
				if m.e.code[sa.start + k] != m.e.code[sb.start + k] {
					same = false
					break
				}
			}
			if same {
				dup_bytes += sa.bytes
				dup_procs += 1
				break
			}
		}
	}
	fmt.eprintfln("emit sizes: duplicate bodies: %d proc(s), %d bytes (folded %d proc(s), %d bytes)",
		dup_procs, dup_bytes, m.dbg_fold_procs, m.dbg_fold_bytes)
	fmt.eprintfln("emit sizes: types: table-count=%d needed=%d type-info-table-data=%d type-info-fixup-data=%d",
		m.dbg_type_count, m.dbg_needed_count, m.dbg_ti_table, m.dbg_ti_fixups)

	// Largest procedures first.
	order := make([]int, n, context.temp_allocator)
	for i in 0 ..< n {
		order[i] = i
	}
	for a in 1 ..< n {
		v := order[a]
		b := a
		for b > 0 && m.dbg_proc_sizes[order[b - 1]].bytes < m.dbg_proc_sizes[v].bytes {
			order[b] = order[b - 1]
			b -= 1
		}
		order[b] = v
	}
	shown := 40
	if v, ok := os.lookup_env("ODINC_DEBUG_EMIT_SIZES", context.temp_allocator); ok && v == "all" {
		shown = n
	}
	if n < shown {
		shown = n
	}
	for k in 0 ..< shown {
		s := m.dbg_proc_sizes[order[k]]
		fmt.eprintfln("emit sizes: proc %-8d @%-8d %s", s.bytes, s.start, s.name)
	}
	if n > shown {
		rest := 0
		for k in shown ..< n {
			rest += m.dbg_proc_sizes[order[k]].bytes
		}
		fmt.eprintfln("emit sizes: proc %-8d (%d smaller proc(s))", rest, n - shown)
	}

	// Per-package aggregate: the name up to its last dot.
	agg_keys := make([dynamic]string, 0, 64, context.temp_allocator)
	agg_bytes := make([dynamic]int, 0, 64, context.temp_allocator)
	for s in m.dbg_proc_sizes {
		key := s.name
		if len(key) > 5 && key[:5] == "__pkg" {
			// Mangled package-local name: group by the package prefix.
			for ci in 5 ..< len(key) {
				if key[ci] == '$' {
					key = key[:ci]
					break
				}
			}
		} else {
			for ci := len(key) - 1; ci >= 0; ci -= 1 {
				if key[ci] == '.' {
					key = key[:ci]
					break
				}
			}
		}
		found := false
		for k, ki in agg_keys {
			if k == key {
				agg_bytes[ki] += s.bytes
				found = true
				break
			}
		}
		if !found {
			append(&agg_keys, key)
			append(&agg_bytes, s.bytes)
		}
	}
	an := len(agg_keys)
	aorder := make([]int, an, context.temp_allocator)
	for i in 0 ..< an {
		aorder[i] = i
	}
	for a in 1 ..< an {
		v := aorder[a]
		b := a
		for b > 0 && agg_bytes[aorder[b - 1]] < agg_bytes[v] {
			aorder[b] = aorder[b - 1]
			b -= 1
		}
		aorder[b] = v
	}
	ashown := 25
	if an < ashown {
		ashown = an
	}
	for k in 0 ..< ashown {
		i := aorder[k]
		fmt.eprintfln("emit sizes: pkg  %-8d %s", agg_bytes[i], agg_keys[i])
	}
	if an > ashown {
		rest := 0
		for k in ashown ..< an {
			rest += agg_bytes[aorder[k]]
		}
		fmt.eprintfln("emit sizes: pkg  %-8d (%d smaller package(s))", rest, an - ashown)
	}
}

// finish_module patches call/label fixups, appends the shared runtime helpers
// and the type-info blobs, and copies the sections out of the builder. When
// `cache` holds an identical type-info result for this program shape the blob
// emission is skipped and the cached data/relocation patches are re-applied.
// Identical code folding runs first, over unpatched bodies, so every later
// patch resolves through the folded offsets; `capture` records the folded
// ranges for the emission caches.
@(private)
finish_module :: proc(m: ^Module_Builder, offsets: []int, cache: ^Emit_Cache = nil, pkg_cache: ^Pkg_Emit_Cache = nil, capture: ^Emit_Capture = nil, stats: ^Emit_Stats = nil) -> Emitted_Module {
	t_fold0 := time.tick_now()
	fold_module(m, offsets, capture)
	if stats != nil {
		stats.split_fold_ms = time.duration_milliseconds(time.tick_diff(t_fold0, time.tick_now()))
	}
	// Closure proof on the patched references: text offset 0 is the entry
	// stub, so a call target with offset 0 was never placed. Patching it
	// would silently call the entry; fail the module instead and let the
	// driver retry from source.
	for fix in m.call_fixups {
		if offsets[fix.callee] == 0 {
			fmt.eprintfln("emit: unplaced call target %q (foreign=%v stub=%v wrapper=%v)", m.program.procs[fix.callee].name, m.program.procs[fix.callee].is_foreign, m.program.procs[fix.callee].is_stub, m.program.procs[fix.callee].is_builtin_wrapper)
			m.unplaced_ref = true
			continue
		}
		diff := offsets[fix.callee] - (fix.disp_offset + 4)
		patch_u32(&m.e, fix.disp_offset, u32(i32(diff)))
	}
	for fix in m.proc_value_fixups {
		if offsets[fix.callee] == 0 {
			fmt.eprintfln("emit: unplaced proc value %q (foreign=%v stub=%v wrapper=%v)", m.program.procs[fix.callee].name, m.program.procs[fix.callee].is_foreign, m.program.procs[fix.callee].is_stub, m.program.procs[fix.callee].is_builtin_wrapper)
			m.unplaced_ref = true
			continue
		}
		diff := offsets[fix.callee] - (fix.disp_offset + 4)
		patch_u32(&m.e, fix.disp_offset, u32(i32(diff)))
	}
	// A procedure address stored in a @(rodata) global is an absolute
	// relocation into .text: its addend is the procedure's final offset.
	for fix in m.rodata_proc_fixups {
		if fix.callee < 0 || fix.callee >= len(offsets) || fix.reloc_index < 0 || fix.reloc_index >= len(m.relocations) {
			m.unplaced_ref = true
			continue
		}
		if offsets[fix.callee] == 0 {
			fmt.eprintfln("emit: unplaced rodata proc value %q", m.program.procs[fix.callee].name)
			m.unplaced_ref = true
			continue
		}
		m.relocations[fix.reloc_index].addend = i64(offsets[fix.callee])
	}
	for rc in m.relative_calls {
		if rc.owner < 0 || rc.owner >= len(offsets) || offsets[rc.owner] == 0 {
			m.unplaced_ref = true
			continue
		}
		// A relative call targets the middle of the owner's text, so the
		// owner must have been replayed byte for byte: an owner emitted
		// normally has different instruction offsets and `intra` would point
		// into the wrong instruction. Every replay has happened by now, so
		// the decision is final (checking it at replay time was order-
		// dependent: the owner can be processed after its caller).
		if pkg_cache != nil && !pkg_cache.replayed[rc.owner] {
			m.unplaced_ref = true
			continue
		}
		target := offsets[rc.owner] + rc.intra
		patch_u32(&m.e, rc.disp_offset, u32(i32(target - (rc.disp_offset + 4))))
	}
	if m.unplaced_ref || m.asm_error {
		return Emitted_Module{failed = true}
	}
	t_dbg0 := len(m.e.code)
	for fix in m.hasher_value_fixups {
		hoff := ensure_type_hasher(m, fix.tid)
		diff := hoff - (fix.disp_offset + 4)
		patch_u32(&m.e, fix.disp_offset, u32(i32(diff)))
	}
	t_dbg1 := len(m.e.code)
	// Shared memcmp helpers (M8.127): emitted after the procedures like the
	// hashers above, one per class key actually called.
	for fix in m.memcmp_fixups {
		hoff := ensure_memcmp_helper(m, fix.key)
		diff := hoff - (fix.disp_offset + 4)
		patch_u32(&m.e, fix.disp_offset, u32(i32(diff)))
	}
	t_dbg2 := len(m.e.code)
	// Deep-equality cycle cut-overs: materialize the per-type equality
	// helpers now (after every body) and rebase the recorded call sites
	// as helper calls, patched with the other helper fixups below.
	for fix in m.deep_eq_pending {
		eoff := ensure_type_equal(m, fix.tid)
		append(&m.helper_call_fixups, Call_Fixup{disp_offset = fix.disp_offset, callee = eoff})
	}
	t_dbg3 := len(m.e.code)

	// Shared bounds-check failure helper: write a diagnostic to stderr and exit(1).
	helper_offset := len(m.e.code)
	if len(m.bounds_fixups) > 0 {
		msg := "odinc: index out of bounds\n"
		msg_off := len(m.rodata)
		for i in 0 ..< len(msg) {
			append(&m.rodata, msg[i])
		}
		append(&m.rodata, 0)
		lea_off := lea_rax_rip(&m.e)
		append(&m.relocations, elf.Relocation{
			offset = u64(lea_off), kind = .PC32, target = .Rodata, addend = i64(msg_off) - 4,
		})
		mov_r64_r64(&m.e, .RSI, .RAX)
		mov_r32_imm32(&m.e, .RDI, 2)
		mov_r32_imm32(&m.e, .RDX, u32(len(msg)))
		mov_r32_imm32(&m.e, .RAX, 1) // SYS_write
		syscall(&m.e)
		mov_r32_imm32(&m.e, .RDI, 1)
		mov_r32_imm32(&m.e, .RAX, 60) // SYS_exit
		syscall(&m.e)
		ud2(&m.e)
		for fix in m.bounds_fixups {
			diff := helper_offset - (fix.disp_offset + 4)
			patch_u32(&m.e, fix.disp_offset, u32(i32(diff)))
		}
	}
	if m.dbg_sizes {
		m.dbg_bounds_code = len(m.e.code) - helper_offset
	}

	m.ti_data_start = len(m.data)
	ti_start := len(m.e.code)
	ti_lens := emit_lens(m)
	if !replay_type_info(m, cache, ti_start) {
		emit_type_info_blobs(m)
		m.ti_region = emit_range(ti_start, len(m.e.code), ti_lens, emit_lens(m))
	}
	if m.dbg_sizes {
		m.dbg_ti_code = len(m.e.code) - ti_start
	}
	m.ti_region.data = Span{lo = m.ti_data_start, hi = len(m.data)}
	emit_finalize_map_fixups(m)
	for fix in m.helper_call_fixups {
		diff := fix.callee - (fix.disp_offset + 4)
		patch_u32(&m.e, fix.disp_offset, u32(i32(diff)))
	}
	if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" {
		fmt.eprintfln("emit finalize: text %d (procs %d, hashers +%d, memcmp +%d, deep eq +%d), ti [%d,%d) (%d), data %d, hashers %d, equals %d, map info %d, map cells %d, helper calls %d",
			len(m.e.code), t_dbg0, t_dbg1 - t_dbg0, t_dbg2 - t_dbg1, t_dbg3 - t_dbg2, m.ti_region.start, m.ti_region.end, m.ti_region.end - m.ti_region.start, len(m.data),
			len(m.hasher_offsets), len(m.equal_offsets), len(m.map_info_offsets), len(m.map_cell_offsets), len(m.helper_call_fixups))
	}

	text := make([]u8, len(m.e.code))
	copy(text, m.e.code[:])
	rodata := make([]u8, len(m.rodata))
	copy(rodata, m.rodata[:])
	data := make([]u8, len(m.data))
	copy(data, m.data[:])
	relocs := make([]elf.Relocation, len(m.relocations))
	copy(relocs, m.relocations[:])

	symbols_buf: [dynamic]elf.Symbol
	if !m.shared {
		// A shared library has no C `main`: its text starts with the library
		// initializer, published through DT_INIT, not a "main" symbol.
		append(&symbols_buf, elf.Symbol{
			name = "main",
			section = .Text,
			value = 0,
			size = 0,
			binding = .Global,
			sym_type = .Func,
		})
	}
	// @(export) procedures publish their external symbol at their code offset
	// so foreign objects (C callbacks) can resolve calls back into Odin code.
	for &pd_sym, i_sym in m.program.procs {
		if !pd_sym.is_export || pd_sym.export_name == "" || !m.reachable[i_sym] {
			continue
		}
		if offsets[i_sym] <= 0 {
			continue
		}
		append(&symbols_buf, elf.Symbol{
			name = pd_sym.export_name,
			section = .Text,
			value = u64(offsets[i_sym]),
			size = 0,
			binding = .Global,
			sym_type = .Func,
		})
	}
	symbols := symbols_buf[:]
	// @(export) globals publish a data symbol at their .data offset.
	for &gd_sym, i_sym in m.program.globals {
		if !gd_sym.is_export || gd_sym.export_name == "" || gd_sym.is_foreign {
			continue
		}
		if !m.reachable_globals[i_sym] || m.global_offsets[i_sym] < 0 {
			continue
		}
		section_sym := elf.Section_Kind.Data
		if gd_sym.is_rodata && !gd_sym.is_thread_local {
			section_sym = .Rodata
		}
		append(&symbols_buf, elf.Symbol{
			name = gd_sym.export_name,
			section = section_sym,
			value = u64(m.global_offsets[i_sym]),
			size = u64(types.size_of(&m.program.types, gd_sym.type)),
			binding = .Global,
			sym_type = .Object,
		})
	}
	symbols = symbols_buf[:]

	if m.dbg_sizes {
		debug_report_sizes(m)
	}
	if v, ok := os.lookup_env("ODINC_DEBUG_EMIT_DUMP", context.temp_allocator); ok && v != "" {
		dump_emit_image(m, offsets, text, v)
	}
	if m.dbg_jumps {
		fmt.eprintfln("jump relax: jmp %d/%d short, jcc %d/%d short, %d bytes saved",
			m.dbg_jmp_short, m.dbg_jmp_count, m.dbg_jcc_short, m.dbg_jcc_count, m.dbg_jump_saved)
	}

	return Emitted_Module{
		text = text,
		rodata = rodata,
		data = data,
		entry_offset = 0,
		symbols = symbols,
		relocations = relocs,
		tls_template_off = m.tls_template_off,
		tls_template_size = m.tls_template_size,
		tls_align = m.tls_align,
		ssa_procs = m.ssa.emitted,
		ssa_fallbacks = m.ssa.fell_back,
		ssa_vregs = m.ssa.vregs,
		ssa_spilled = m.ssa.spilled,
		ssa_in_regs = m.ssa.in_regs,
		ssa_folds = m.ssa.folds,
		ssa_coalesced = m.ssa.coalesced,
		ssa_splits = m.ssa.splits,
		ssa_remat = m.ssa.remat,
		ssa_pair_regs = m.ssa.pair_regs,
		ssa_peeps = m.ssa.peeps,
		ssa_promoted = m.ssa.promoted,
		ssa_folded = m.ssa.folded_const,
		ssa_unified = m.ssa.unified,
		ssa_cse = m.ssa.cse,
		ssa_forwarded = m.ssa.forwarded,
		ssa_eliminated = m.ssa.eliminated,
		ssa_blocks = m.ssa.blocks_gone,
	}
}
