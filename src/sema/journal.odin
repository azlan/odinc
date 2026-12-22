package sema

// Journal-based deterministic merge for speculative body checking.
//
// A speculative body checks against a *frozen snapshot* clone of the checker
// state. The serial loop merges accepted results at the body's exact serial
// queue position. For the merged state to be exactly the serial one, every
// effect a body can have must be either
//
//   - captured and replayed through the real mutation functions in serial
//     order (the write journal below), or
//   - proven irrelevant because every read the body performed still returns
//     the same value when replayed against the real state at its position
//     (the read journal).
//
// Soundness argument for append-only state: the snapshot is a prefix of the
// serial state (tables only grow during a body phase). A stale read of an
// append-only table can therefore only turn a *hit* into a *miss*, never the
// other way. A miss either creates a duplicate entry - detected by the merge,
// which requires every new procedure name and instantiation key to be absent
// - or takes a fallback path whose effect is journaled like any other. Reads
// of state that changes *in place* (constant entries, aliases, ...) are
// journaled explicitly and replayed at merge; stage 1 additionally rejects
// bodies that write such state, so the set stays small.
//
// The write journal is a *diff* of the worker clone against the frozen
// snapshot (the global tables, which do not move while the pool runs), so no
// mutation site can forget to record itself. The merge replays each new type
// through the same types.add_* function the serial check would have called and
// requires the produced ID to be exactly `local_id + shift`: the tables are
// append-only during a body phase, so one constant shift per table maps every
// local ID onto its serial position. Anything the merge cannot replay exactly
// rejects the body; the serial loop then re-checks it at its position, which
// is always correct, only slower.
//
// Gate: ODINC_PAR_MERGE=1 enables merging (default off). ODINC_DEBUG_PAR_CHECK=1
// prints the summary; ODINC_PAR_CHECK_WORKERS / ODINC_DEBUG_PAR_MIN_JOBS work as
// before.

import "base:runtime"
import "../checked"
import "../diag"
import "core:fmt"
import "../types"

// --- read journal ---

// A read of mutable shared checker state taken during a speculative body.
// At merge the same lookup is re-run against the real state: a different
// answer means the body could have taken a different decision.
Par_Read_Op :: enum u8 {
	// types.Table name lookups (aliases / named ids / suffix ids).
	Named_Exact,
	Named,
	Alias,
	// A linear scan over the type table.
	By_Suffix,
	Runtime_Context,
	// sema lookups over the program.
	Proc_Or_Runtime,
	Find_Proc,
	Find_Global,
	Proc_Group,
	Generic_Template,
	// Constant entry state read: ints = [entry index], val = state.
	Const_Entry,
	// A raw length read: ints = [length], key names the table.
	Length,
}

Par_Read :: struct {
	op:    Par_Read_Op,
	key:   string,
	ints:  [2]int,
	val:   i64,
	found: bool,
}

@(private)
@thread_local par_reads: ^[dynamic]Par_Read

// par_read_note records one read when a speculative merge journal is active.
// Zero cost otherwise: one thread-local nil check.
par_read_note :: proc(op: Par_Read_Op, key: string, val: i64, found: bool, ints: [2]int = {}) {
	if par_reads == nil {
		return
	}
	append(par_reads, Par_Read{op = op, key = key, val = val, found = found, ints = ints})
}

// par_reads_valid re-runs every journaled read against the real serial
///state at the body's position. Recorded procedure/type indices from the
// snapshot are mapped through the same constant shift the merge uses.
par_reads_valid :: proc(c: ^Checker, reads: []Par_Read, m: ^Par_Merge) -> bool {
	for r in reads {
		switch r.op {
		case .Proc_Or_Runtime:
			got := find_proc_or_runtime(c.program, r.key, &c.program.types)
			if i64(par_remap_idx(int(got), m.base_procs, m.shift_procs)) != r.val {
				return false
			}
		case .Find_Proc:
			got := find_proc(c.program, r.key)
			if i64(par_remap_idx(int(got), m.base_procs, m.shift_procs)) != r.val {
				return false
			}
		case .Find_Global:
			got := find_global(c.program, r.key)
			if i64(got) != r.val {
				return false
			}
		case .Proc_Group:
			got := find_proc_group_index(c, r.key, r.found)
			if i64(got) != r.val {
				return false
			}
		case .Generic_Template:
			got := find_generic_template(c, r.key)
			if i64(got) != r.val {
				return false
			}
		case .Const_Entry:
			idx := r.ints[0]
			if idx < 0 || idx >= len(c.const_env.entries) {
				return false
			}
			if i64(c.const_env.entries[idx].state) != r.val {
				return false
			}
		case .Named_Exact:
			got := types.find_named_exact(&c.program.types, r.key)
			if i64(par_map_id(m, got)) != r.val {
				return false
			}
		case .Named:
			got := types.find_named(&c.program.types, r.key)
			if i64(par_map_id(m, got)) != r.val {
				return false
			}
		case .Alias:
			got, ok := types.lookup_alias(&c.program.types, r.key)
			if i64(par_map_id(m, got)) != r.val || ok != r.found {
				return false
			}
		case .By_Suffix:
			got := types.find_by_suffix(&c.program.types, r.key)
			if i64(par_map_id(m, got)) != r.val {
				return false
			}
		case .Runtime_Context:
			got := types.find_runtime_context(&c.program.types)
			if i64(par_map_id(m, got)) != r.val {
				return false
			}
		case .Length:
			return false
		}
	}
	return true
}

// --- write journal ---

// Every mutable type-table map a body can touch. Stage 1 supports the
// interning maps maintained by the replayed add_* functions; any change to
// another map rejects the body.
Par_Map_Kind :: enum u8 {
	Pointer_Ids,
	Multi_Pointer_Ids,
	Slice_Ids,
	Dynamic_Ids,
	Array_Ids,
	Enum_Array_Ids,
	Map_Ids,
	Simd_Ids,
	Matrix_Ids,
	Proc_Infos,
	// Unsupported in stage 1 (any change rejects the body):
	Aliases,
	Named_Ids,
	Suffix_Ids,
	Bit_Set_Ids,
	Array_Len_Consts,
	Const_Array_Lens,
	Global_Array_Lens,
	String_Consts,
	Enum_Member_Values,
	Anon_Enum_Members,
	Int_Subst_Index,
	Subst_Index,
	Scoped_Expr_Values,
}

Par_Map_Op :: enum u8 { Set, Len_Changed }

Par_Map_Change :: struct {
	kind:    Par_Map_Kind,
	op:      Par_Map_Op,
	key_i:   u64,
	key_s:   string,
	val_i:   i64,
	val_s:   string,
	had_old: bool,
	old_i:   i64,
	len_local:  int,
	len_global: int,
}

// One pre-existing procedure (other than the body's own) whose checked tree
// the body extended: the appended suffix is merged in order, remapped.
Par_Proc_Ext :: struct {
	proc_index:  int,
	stmts:       []^checked.Stmt,
	exprs:       []^checked.Expr,
	stmt_nodes:  []^checked.Stmt,
	locals:      []checked.Local,
	returns:     []checked.Return_Info,
	stmt_base:   int,
	expr_base:   int,
	nodes_base:  int,
	local_base:  int,
	ret_base:    int,
}

// Par_Diff is the journaled write set of one speculative body: views into the
// clone's appended entries (the clone outlives the merge) plus changed map
// entries. base_* are the snapshot lengths the local IDs are relative to.
Par_Diff :: struct {
	base_infos:      int,
	base_proc_infos: int,
	base_proc_types: int,
	base_procs:      int,
	base_insts:      int,
	new_infos:       []types.Info,
	new_proc_infos:  []types.ID,
	new_proc_types:  []types.Proc_Data,
	new_procs:       []checked.Procedure,
	new_insts:       []Instantiation,
	proc_exts:       [dynamic]Par_Proc_Ext,
	map_changes:     [dynamic]Par_Map_Change,
	// The worker's type table at capture time (shallow copy: its storage
	// lives in the worker arena and outlives the merge). Entries are read
	// from here - the merged table may hold fewer entries than the clone
	// after duplicate hits.
	src_types:       types.Table,
	// Global procedure index of the body being checked: its own procedure is
	// the only pre-existing one a body may extend.
	own_proc:        int,
	ok:              bool,
	reject_reason:   string,
}

@(private)
par_map_key :: proc(ch: ^Par_Map_Change, k: $K) {
	when K == string {
		ch.key_s = k
	} else {
		ch.key_i = u64(k)
	}
}

@(private)
par_map_val :: proc(ch: ^Par_Map_Change, v: $V) {
	when V == string {
		ch.val_s = v
	} else when V == types.ID || V == int || V == u64 || V == i32 {
		ch.val_i = i64(v)
	} else {
		// Aggregate values are compared by par_map_val_eq; nothing to store.
		ch.val_i = 1
	}
}

@(private)
par_map_val_eq :: proc(a: $V, b: V) -> bool {
	when V == string {
		return a == b
	} else when V == types.ID || V == int || V == u64 || V == i32 {
		return a == b
	} else when V == []types.Anon_Enum_Member {
		if len(a) != len(b) {
			return false
		}
		for x, i in a {
			if x.name != b[i].name || x.value != b[i].value {
				return false
			}
		}
		return true
	} else {
		// Unknown aggregate: conservatively report a change.
		return false
	}
}

// par_diff_map records every entry of `local` that differs from `global`
// (the frozen snapshot). Keys are only inserted or overwritten in this
// surface; a length difference is recorded explicitly so a deletion can
// never pass silently.
@(private)
par_diff_map :: proc(kind: Par_Map_Kind, local: map[$K]$V, global: map[K]V, out: ^[dynamic]Par_Map_Change) {
	if len(local) != len(global) {
		append(out, Par_Map_Change{kind = kind, op = .Len_Changed, len_local = len(local), len_global = len(global)})
	}
	for k, v in local {
		gv, ok := global[k]
		if ok && par_map_val_eq(gv, v) {
			continue
		}
		ch := Par_Map_Change{kind = kind, had_old = ok}
		if ok {
			par_map_val(&ch, gv)
			ch.old_i = ch.val_i
		}
		par_map_key(&ch, k)
		par_map_val(&ch, v)
		append(out, ch)
	}
}

// par_diff_capture fills `d` from the worker clone against the snapshot.
par_diff_capture :: proc(w: ^Par_Worker, own_proc: int) -> Par_Diff {
	tt := &w.program.types
	gt := &w.ctx.program.types
	d := Par_Diff{
		src_types = tt^,
		base_infos = w.snap0.infos,
		base_proc_infos = w.snap0.proc_infos,
		base_proc_types = w.snap0.proc_types,
		base_procs = w.snap0.procs,
		base_insts = w.snap0.insts,
		own_proc = own_proc,
	}
	d.new_infos = tt.infos[w.snap0.infos:]
	d.new_proc_infos = tt.proc_infos[w.snap0.proc_infos:]
	d.new_proc_types = tt.proc_types[w.snap0.proc_types:]
	d.new_procs = w.program.procs[w.snap0.procs:]
	d.new_insts = w.insts[w.snap0.insts:]
	par_diff_map(.Pointer_Ids, tt.pointer_ids, gt.pointer_ids, &d.map_changes)
	par_diff_map(.Multi_Pointer_Ids, tt.multi_pointer_ids, gt.multi_pointer_ids, &d.map_changes)
	par_diff_map(.Slice_Ids, tt.slice_ids, gt.slice_ids, &d.map_changes)
	par_diff_map(.Dynamic_Ids, tt.dynamic_ids, gt.dynamic_ids, &d.map_changes)
	par_diff_map(.Array_Ids, tt.array_ids, gt.array_ids, &d.map_changes)
	par_diff_map(.Enum_Array_Ids, tt.enum_array_ids, gt.enum_array_ids, &d.map_changes)
	par_diff_map(.Map_Ids, tt.map_ids, gt.map_ids, &d.map_changes)
	par_diff_map(.Simd_Ids, tt.simd_ids, gt.simd_ids, &d.map_changes)
	par_diff_map(.Matrix_Ids, tt.matrix_ids, gt.matrix_ids, &d.map_changes)
	par_diff_map(.Aliases, tt.aliases, gt.aliases, &d.map_changes)
	par_diff_map(.Named_Ids, tt.named_ids, gt.named_ids, &d.map_changes)
	par_diff_map(.Suffix_Ids, tt.suffix_ids, gt.suffix_ids, &d.map_changes)
	par_diff_map(.Bit_Set_Ids, tt.bit_set_ids, gt.bit_set_ids, &d.map_changes)
	par_diff_map(.Array_Len_Consts, tt.array_len_consts, gt.array_len_consts, &d.map_changes)
	par_diff_map(.Const_Array_Lens, tt.const_array_lens, gt.const_array_lens, &d.map_changes)
	par_diff_map(.Global_Array_Lens, tt.global_array_lens, gt.global_array_lens, &d.map_changes)
	par_diff_map(.String_Consts, tt.string_consts, gt.string_consts, &d.map_changes)
	par_diff_map(.Enum_Member_Values, tt.enum_member_values, gt.enum_member_values, &d.map_changes)
	par_diff_map(.Anon_Enum_Members, tt.anon_enum_members, gt.anon_enum_members, &d.map_changes)
	par_diff_map(.Int_Subst_Index, tt.int_subst_index, gt.int_subst_index, &d.map_changes)
	par_diff_map(.Subst_Index, tt.subst_index, gt.subst_index, &d.map_changes)
	par_diff_map(.Scoped_Expr_Values, tt.scoped_expr_values, gt.scoped_expr_values, &d.map_changes)
	return d
}

// par_diff_supported classifies the captured diff against the stage-1 replay
// surface. `d.ok`/`d.reject_reason` carry the verdict for the debug summary.
par_diff_supported :: proc(d: ^Par_Diff, w: ^Par_Worker) -> bool {
	tt := &w.program.types
	gt := &w.ctx.program.types
	for &ch in d.map_changes {
		switch ch.kind {
		case .Pointer_Ids, .Multi_Pointer_Ids, .Slice_Ids, .Dynamic_Ids, .Array_Ids,
			.Enum_Array_Ids, .Map_Ids, .Simd_Ids, .Matrix_Ids, .Proc_Infos:
			if ch.op == .Len_Changed && ch.len_local < ch.len_global {
				d.reject_reason = "supported map shrank"
				return false
			}
		case .Int_Subst_Index, .Subst_Index:
			// name -> last appended position caches, validated against the
			// substitution stack on every read: a stale entry is treated as
			// absent, and the stacks are balanced at body boundaries.
		case .Aliases, .Named_Ids, .Suffix_Ids, .Bit_Set_Ids, .Array_Len_Consts,
			.Const_Array_Lens, .Global_Array_Lens, .String_Consts, .Enum_Member_Values,
			.Anon_Enum_Members, .Scoped_Expr_Values:
			d.reject_reason = fmt.aprintf("unsupported map change %v", ch.kind)
			return false
		}
	}
	// Table arrays outside the supported set must be unchanged.
	if len(tt.structs) != len(gt.structs) || len(tt.unions) != len(gt.unions) ||
		len(tt.generic_insts) != len(gt.generic_insts) ||
		len(tt.generic_structs) != len(gt.generic_structs) ||
		len(tt.generic_unions) != len(gt.generic_unions) ||
		len(tt.generic_union_insts) != len(gt.generic_union_insts) ||
		len(tt.subst_names) != len(gt.subst_names) ||
		len(tt.subst_ids) != len(gt.subst_ids) ||
		len(tt.int_subst_names) != len(gt.int_subst_names) ||
		len(tt.int_subst_types) != len(gt.int_subst_types) ||
		len(tt.int_subst_values) != len(gt.int_subst_values) {
		d.reject_reason = "unsupported table growth"
		return false
	}
	// Existing entries must be untouched: a body may only append.
	for i in 0 ..< d.base_infos {
		l := tt.infos[i]
		g := gt.infos[i]
		if l.kind != g.kind || l.size != g.size || l.align != g.align || l.elem != g.elem ||
			l.array_len != g.array_len || l.proc_index != g.proc_index ||
			l.struct_index != g.struct_index || l.union_index != g.union_index ||
			l.key_elem != g.key_elem || l.is_enum != g.is_enum || l.is_distinct != g.is_distinct ||
			l.name != g.name {
			d.reject_reason = "existing info mutated"
			return false
		}
	}
	for i in 0 ..< d.base_proc_types {
		l := tt.proc_types[i]
		g := gt.proc_types[i]
		if len(l.params) != len(g.params) || len(l.returns) != len(g.returns) ||
			len(l.param_names) != len(g.param_names) || len(l.defaults) != len(g.defaults) ||
			l.is_variadic != g.is_variadic || l.is_contextless != g.is_contextless ||
			l.variadic_elem != g.variadic_elem || l.variadic_index != g.variadic_index {
			d.reject_reason = "existing proc data mutated"
			return false
		}
	}
	// Only the body's own procedure may change among the pre-existing ones,
	// except for the checked-tree extensions recorded as proc_exts (the
	// checker materializes named-result defaults and hoisted nested bodies
	// into the enclosing procedure's tree).
	for i in 0 ..< d.base_procs {
		if i == d.own_proc {
			continue
		}
		l := w.program.procs[i]
		g := w.ctx.program.procs[i]
		if len(l.stmts) == len(g.stmts) && len(l.exprs) == len(g.exprs) &&
			len(l.locals) == len(g.locals) && len(l.returns) == len(g.returns) &&
			len(l.stmt_nodes) == len(g.stmt_nodes) {
			continue
		}
		if len(l.stmts) < len(g.stmts) || len(l.exprs) < len(g.exprs) ||
			len(l.locals) < len(g.locals) || len(l.returns) < len(g.returns) ||
			len(l.stmt_nodes) < len(g.stmt_nodes) {
			d.reject_reason = "foreign procedure shrank"
			return false
		}
		ext := Par_Proc_Ext{
			proc_index = i,
			stmts = l.stmts[len(g.stmts):],
			exprs = l.exprs[len(g.exprs):],
			stmt_nodes = l.stmt_nodes[len(g.stmt_nodes):],
			locals = l.locals[len(g.locals):],
			returns = l.returns[len(g.returns):],
			stmt_base = len(g.stmts),
			expr_base = len(g.exprs),
			nodes_base = len(g.stmt_nodes),
			local_base = len(g.locals),
			ret_base = len(g.returns),
		}
		append(&d.proc_exts, ext)
	}
	// Globals, templates, enums, groups, deferred signatures, constant
	// entries and parent statics must be untouched.
	if len(w.program.globals) != w.snap0.globals || len(w.templates) != w.snap0.templates_len ||
		len(w.enums) != w.snap0.enum_infos || len(w.deferred) != w.snap0.deferred_sigs ||
		len(w.env.entries) != w.snap0.const_entries || const_state_epoch != w.snap0.const_epoch {
		d.reject_reason = "unsupported shared state"
		return false
	}
	for i in 0 ..< len(w.program.globals) {
		l := w.program.globals[i]
		g := w.ctx.program.globals[i]
		if len(l.string_bytes) != len(g.string_bytes) || len(l.aggregate_bytes) != len(g.aggregate_bytes) ||
			len(l.inits) != len(g.inits) || l.type != g.type {
			d.reject_reason = "global mutated"
			return false
		}
		for j in 0 ..< len(l.aggregate_bytes) {
			if l.aggregate_bytes[j] != g.aggregate_bytes[j] {
				d.reject_reason = "global bytes mutated"
				return false
			}
		}
	}
	for i in 0 ..< len(w.env.entries) {
		l := w.env.entries[i]
		g := w.ctx.const_env.entries[i]
		if l.state != g.state || l.fail_count != g.fail_count || l.when_checked != g.when_checked ||
			l.when_active != g.when_active || l.intrinsic_base != g.intrinsic_base {
			d.reject_reason = "constant entry mutated"
			return false
		}
	}
	d.ok = true
	return true
}

// --- merge ---

// PAR_ALLOW_EXTS: stage-1 experiment switch for merging checked-tree
// extensions of pre-existing procedures (off while their determinism is
// being measured).
@(private)
PAR_ALLOW_EXTS :: false

// Par_Merge is the merge-side bookkeeping for one body. `infos_map` maps
// every type the body created (local index - base) onto the ID serial
// checking at this position produces: the next free slot for a new type, or
// the existing ID when the merged table already holds an equal type (a
// duplicate hit, exactly what the serial interning call would have returned).
Par_Merge :: struct {
	c:                 ^Checker,
	src:               ^types.Table,
	base_infos:        int,
	base_procs:        int,
	base_insts:        int,
	shift_infos:       int,
	shift_procs:       int,
	shift_insts:       int,
	infos_map:         []types.ID,
	next_info:         int,
	infos_start:       int,
	proc_infos_start:  int,
	proc_types_start:  int,
	procs_start:       int,
	insts_start:       int,
}

// par_map_id maps a local type ID of the speculative body onto its merged ID.
@(private)
par_map_id :: proc(m: ^Par_Merge, id: types.ID) -> types.ID {
	if id == types.INVALID || int(id) < m.base_infos {
		return id
	}
	k := int(id) - m.base_infos
	if k < len(m.infos_map) {
		return m.infos_map[k]
	}
	return id
}

@(private)
par_remap_idx :: proc(idx: int, base: int, shift: int) -> int {
	if shift == 0 || idx < 0 || idx < base {
		return idx
	}
	return idx + shift
}

// par_replay_info re-creates one appended type through the real interning
// function. A fresh entry must land on the next merged slot; an interning hit
// (the type already exists in the merged table) maps onto the existing ID,
// which is exactly what the serial call would have returned.
par_replay_info :: proc(m: ^Par_Merge, local_id: int) -> bool {
	tt := &m.c.program.types
	info := m.src.infos[local_id]
	id := types.ID(0)
	#partial switch info.kind {
	case .Pointer:
		id = types.add_pointer(tt, par_map_id(m, info.elem))
	case .Multi_Pointer:
		id = types.add_multi_pointer(tt, par_map_id(m, info.elem))
	case .Slice:
		id = types.add_slice(tt, par_map_id(m, info.elem))
	case .Dynamic:
		id = types.add_dynamic(tt, par_map_id(m, info.elem))
	case .Array:
		if info.key_elem != types.INVALID {
			id = types.add_enumerated_array(tt, par_map_id(m, info.elem), par_map_id(m, info.key_elem), info.is_sparse)
		} else {
			id = types.add_array(tt, par_map_id(m, info.elem), info.array_len)
		}
	case .Map:
		id = types.add_map(tt, par_map_id(m, info.key_elem), par_map_id(m, info.elem))
	case .Simd:
		id = types.add_simd(tt, par_map_id(m, info.elem), info.array_len)
	case .Matrix:
		id = types.add_matrix(tt, par_map_id(m, info.elem), info.mat_rows, info.mat_cols, info.mat_row_major)
	case .Procedure:
		pd := &m.src.proc_types[info.proc_index]
		params := make([]types.ID, len(pd.params))
		defer delete(params)
		for v, i in pd.params {
			params[i] = par_map_id(m, v)
		}
		ret_ids := make([]types.ID, len(pd.returns))
		defer delete(ret_ids)
		for v, i in pd.returns {
			ret_ids[i] = par_map_id(m, v)
		}
		id = types.add_proc_type(tt, params, ret_ids, pd.is_variadic, pd.is_contextless, par_map_id(m, pd.variadic_elem), pd.variadic_index, pd.param_names, pd.defaults)
	case:
		return false
	}
	k := local_id - m.base_infos
	if id == types.ID(m.next_info) {
		m.infos_map[k] = id
		m.next_info += 1
		return true
	}
	if id != types.INVALID && int(id) < m.next_info {
		// Duplicate: serial interning at this position returns this ID.
		m.infos_map[k] = id
		return true
	}
	return false
}

@(private)
par_merge_reason: string

// par_merge_replay validates and applies a captured diff at the body's serial
// position. The type replay runs first on a scratch copy of the type table;
// only a fully validated journal is applied to the real one, so a rejected
// body leaves no trace.
par_merge_replay :: proc(c: ^Checker, res: ^Par_Result, debug: bool) -> bool {
	d := &res.diff
	par_merge_reason = ""
	tt := &c.program.types
	m := Par_Merge{
		c = c,
		src = &d.src_types,
		base_infos = d.base_infos,
		base_procs = d.base_procs,
		base_insts = d.base_insts,
		shift_infos = len(tt.infos) - d.base_infos,
		shift_procs = len(c.program.procs) - d.base_procs,
		shift_insts = len(c.instantiations^) - d.base_insts,
		infos_start = len(tt.infos),
		proc_infos_start = len(tt.proc_infos),
		proc_types_start = len(tt.proc_types),
		procs_start = len(c.program.procs),
		insts_start = len(c.instantiations^),
	}
	// Validate everything on a scratch copy of the type table first.
	scratch := par_clone_types(tt)
	defer par_free_scratch_types(&scratch)
	scratch_program := c.program^
	scratch_program.types = scratch
	scratch_checker := c^
	scratch_checker.program = &scratch_program
	sm := m
	sm.c = &scratch_checker
	sm.infos_map = make([]types.ID, len(d.new_infos))
	sm.next_info = len(scratch.infos)
	defer delete(sm.infos_map)
	par_merge_reason = "scratch types"
	if !par_replay_types(&sm, d, debug) {
		return false
	}
	// Every journaled read must still return what the worker saw.
	par_merge_reason = "reads"
	if !par_reads_valid(&scratch_checker, res.reads[:], &sm) {
		if debug {
			fmt.eprintfln("PARMERGE: read journal mismatch")
		}
		return false
	}
	// The procedure/instantiation appends must not collide in the merged
	// state (pure checks).
	par_merge_reason = "appends"
	if !par_validate_appends(c, &sm, d, debug) {
		return false
	}
	// Apply for real.
	m.infos_map = make([]types.ID, len(d.new_infos))
	m.next_info = len(tt.infos)
	defer delete(m.infos_map)
	par_merge_reason = "real types"
	if !par_replay_types(&m, d, debug) {
		// The scratch replay succeeded, so this can only be a bug. Fail the
		// check instead of emitting a wrong binary.
		diag.add(c.diags, 0, "internal error: parallel merge replay diverged")
		c.ok = false
		return false
	}
	par_append_procs_insts(c, d, &m)
	// The body's own procedure references the body's types and procedures:
	// remap it with the same maps.
	par_remap_procedure(&res.cproc, &m)
	return true
}

@(private)
par_replay_types :: proc(m: ^Par_Merge, d: ^Par_Diff, debug: bool) -> bool {
	// Types appended by the body, in creation order.
	for li in d.base_infos ..< d.base_infos + len(d.new_infos) {
		if !par_replay_info(m, li) {
			if debug {
				info := m.c.program.types.infos[li]
				fmt.eprintfln("PARMERGE: type replay failed at local %d kind %v elem %d next %d", li, info.kind, info.elem, m.next_info)
			}
			return false
		}
	}
	return true
}

// par_validate_appends checks every new procedure name and instantiation key
// against the merged state before anything is appended.
@(private)
par_validate_appends :: proc(c: ^Checker, m: ^Par_Merge, d: ^Par_Diff, debug: bool) -> bool {
	// Extensions of pre-existing procedures must start exactly at the
	// snapshot lengths: two merged bodies may never both extend one tree.
	for &ext in d.proc_exts {
		if !PAR_ALLOW_EXTS {
			return false
		}
		p := &c.program.procs[ext.proc_index]
		if len(p.stmts) != ext.stmt_base || len(p.exprs) != ext.expr_base ||
			len(p.locals) != ext.local_base || len(p.returns) != ext.ret_base ||
			len(p.stmt_nodes) != ext.nodes_base {
			if debug {
				fmt.eprintfln("PARMERGE: procedure extension base mismatch")
			}
			return false
		}
	}
	for k in 0 ..< len(d.new_procs) {
		name := par_merged_proc_name(d, k, m.shift_insts)
		if name == "" || find_proc(c.program, name) >= 0 {
			if debug {
				fmt.eprintfln("PARMERGE: proc name exists '%s'", name)
			}
			return false
		}
		for k2 in 0 ..< k {
			if par_merged_proc_name(d, k2, m.shift_insts) == name {
				return false
			}
		}
	}
	for k in 0 ..< len(d.new_insts) {
		ins := d.new_insts[k]
		ins_bounds := make([]types.ID, len(ins.bounds))
		defer delete(ins_bounds)
		for v, i in ins.bounds {
			ins_bounds[i] = par_map_id(m, v)
		}
		for i in 0 ..< len(c.instantiations^) {
			ex := c.instantiations^[i]
			if ex.template == ins.template && par_bounds_eq(ex.bounds, ins_bounds, ex.int_bounds, ins.int_bounds) {
				if debug {
					fmt.eprintfln("PARMERGE: duplicate instantiation")
				}
				return false
			}
		}
	}
	return true
}

@(private)
par_merged_proc_name :: proc(d: ^Par_Diff, k: int, shift_insts: int) -> string {
	name := d.new_procs[k].name
	if !par_mangle_serial_ok(name) {
		return name
	}
	return par_proc_name_with_serial(name, d.base_insts + par_inst_serial(d, k) + shift_insts)
}

@(private)
par_append_procs_insts :: proc(c: ^Checker, d: ^Par_Diff, m: ^Par_Merge) {
	for k in 0 ..< len(d.new_procs) {
		cp := d.new_procs[k]
		par_remap_procedure(&cp, m)
		cp.name = par_merged_proc_name(d, k, m.shift_insts)
		idx := len(c.program.procs)
		append_fast(&c.program.procs, cp)
		register_proc_index(c.program, cp.name, idx)
	}
	for k in 0 ..< len(d.new_insts) {
		ins := d.new_insts[k]
		bounds := make([]types.ID, len(ins.bounds))
		for v, i in ins.bounds {
			bounds[i] = par_map_id(m, v)
		}
		ins.bounds = bounds
		ins.proc_index = par_remap_idx(ins.proc_index, d.base_procs, m.shift_procs)
		append(c.instantiations, ins)
		if c.inst_index != nil {
			key := inst_key_encode(c, ins.template, ins.bounds, ins.int_bounds, ins.string_bounds)
			if _, exists := c.inst_index[key]; !exists {
				c.inst_index[inst_key_own(c, key)] = len(c.instantiations^) - 1
			}
		}
	}
	// Extensions of pre-existing procedures: remap the appended suffix once
	// over the ownership lists (the stmt list shares the same nodes), then
	// append at the validated base lengths.
	for &ext in d.proc_exts {
		p := &c.program.procs[ext.proc_index]
		for e in ext.exprs {
			if e == nil { continue }
			e.type = par_map_id(m, e.type)
			e.callee = par_remap_idx(e.callee, d.base_procs, m.shift_procs)
		}
		for st in ext.stmt_nodes {
			if st == nil { continue }
			for &cs in st.cases {
				cs.bound_type = par_map_id(m, cs.bound_type)
			}
		}
		for &l in ext.locals {
			l.type = par_map_id(m, l.type)
		}
		for &r in ext.returns {
			r.type = par_map_id(m, r.type)
		}
		for st in ext.stmts { append_fast(&p.stmts, st) }
		for e in ext.exprs { append_fast(&p.exprs, e) }
		for st in ext.stmt_nodes { append_fast(&p.stmt_nodes, st) }
		for l in ext.locals { append_fast(&p.locals, l) }
		for r in ext.returns { append_fast(&p.returns, r) }
	}
}

// par_remap_procedure rewrites every type/proc ID in a checked procedure
// through the merge maps.
par_remap_procedure :: proc(cp: ^checked.Procedure, m: ^Par_Merge) {
	for e in cp.exprs {
		if e == nil { continue }
		e.type = par_map_id(m, e.type)
		e.callee = par_remap_idx(e.callee, m.base_procs, m.shift_procs)
	}
	for st in cp.stmt_nodes {
		if st == nil { continue }
		for &cs in st.cases {
			cs.bound_type = par_map_id(m, cs.bound_type)
		}
	}
	for &l in cp.locals {
		l.type = par_map_id(m, l.type)
		l.soa_for_type = par_map_id(m, l.soa_for_type)
	}
	for &r in cp.returns {
		r.type = par_map_id(m, r.type)
	}
	cp.return_type = par_map_id(m, cp.return_type)
	cp.variadic_elem = par_map_id(m, cp.variadic_elem)
	for &b in cp.poly_bounds {
		b = par_map_id(m, b)
	}
	for &dv in cp.default_values {
		dv.value.type = par_map_id(m, dv.value.type)
	}
	cp.deferred_proc = par_remap_idx(cp.deferred_proc, m.base_procs, m.shift_procs)
	for &o in cp.asm_outs {
		o.view_type = par_map_id(m, o.view_type)
	}
	for &o in cp.asm_ins {
		o.view_type = par_map_id(m, o.view_type)
	}
	for &ct in cp.asm_call_targets {
		ct.proc_index = par_remap_idx(ct.proc_index, m.base_procs, m.shift_procs)
	}
}

// par_inst_serial returns the index (in d.new_insts) of the instantiation
// that owns the k-th new procedure, or k as the fallback.
@(private)
par_inst_serial :: proc(d: ^Par_Diff, k: int) -> int {
	local := d.base_procs + k
	for &ins, i in d.new_insts {
		if ins.proc_index == local {
			return i
		}
	}
	return k
}

// par_mangle_serial_ok reports whether the trailing '$<digits>' of a name is
// an instantiation serial suffix.
@(private)
par_mangle_serial_ok :: proc(name: string) -> bool {
	if name == "" {
		return false
	}
	last := -1
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '$' {
			last = i
			break
		}
	}
	if last < 0 || last == len(name) - 1 {
		return false
	}
	for i in last + 1 ..< len(name) {
		if name[i] < '0' || name[i] > '9' {
			return false
		}
	}
	return true
}

@(private)
par_proc_name_with_serial :: proc(name: string, serial: int) -> string {
	last := -1
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '$' {
			last = i
			break
		}
	}
	base := name
	if last >= 0 {
		base = name[:last]
	}
	buf := make([dynamic]u8, 0, len(base) + 8)
	append(&buf, base)
	append(&buf, '$')
	digits: [16]u8
	nd := 0
	v := serial
	if v == 0 {
		append(&buf, '0')
	} else {
		for v > 0 {
			digits[nd] = u8('0' + v % 10)
			nd += 1
			v /= 10
		}
		for i := nd - 1; i >= 0; i -= 1 {
			append(&buf, digits[i])
		}
	}
	return string(buf[:])
}

@(private)
par_bounds_eq :: proc(a: []types.ID, b: []types.ID, ai: []Int_Bound, bi: []Int_Bound) -> bool {
	if len(a) != len(b) || len(ai) != len(bi) {
		return false
	}
	for v, i in a {
		if b[i] != v {
			return false
		}
	}
	for v, i in ai {
		if bi[i].value != v.value || bi[i].name != v.name {
			return false
		}
	}
	return true
}

// par_free_scratch_types releases a scratch table clone.
@(private)
par_free_scratch_types := proc(t: ^types.Table) {
	delete(t.generic_structs)
	delete(t.generic_struct_lookup)
	delete(t.generic_unions)
	delete(t.generic_union_insts)
	delete(t.generic_insts)
	delete(t.iface_generic_templates)
	delete(t.iface_generic_insts)
	delete(t.iface_proc_templates)
	delete(t.subst_names)
	delete(t.subst_ids)
	delete(t.int_subst_names)
	delete(t.int_subst_types)
	delete(t.int_subst_values)
	delete(t.string_subst_names)
	delete(t.string_subst_values)
	delete(t.infos)
	delete(t.proc_infos)
	for &sd in t.structs { delete(sd.fields) }
	delete(t.structs)
	for &pd in t.proc_types { delete(pd.params); delete(pd.returns) }
	delete(t.proc_types)
	for &ud in t.unions { delete(ud.variants) }
	delete(t.unions)
	delete(t.array_len_consts)
	delete(t.const_array_lens)
	delete(t.global_array_lens)
	delete(t.string_consts)
	delete(t.anon_enum_members)
	delete(t.enum_member_values)
	delete(t.enum_key_arena)
	delete(t.missing_member_positions)
	delete(t.aliases)
	delete(t.generic_template_aliases)
	delete(t.named_ids)
	delete(t.suffix_ids)
	delete(t.nominal_cache)
	delete(t.pointer_ids)
	delete(t.multi_pointer_ids)
	delete(t.slice_ids)
	delete(t.dynamic_ids)
	delete(t.array_ids)
	delete(t.enum_array_ids)
	delete(t.bit_set_ids)
	delete(t.simd_ids)
	delete(t.matrix_ids)
	delete(t.map_ids)
	delete(t.anon_struct_ids)
	delete(t.anon_struct_shapes)
	delete(t.anon_union_ids)
	delete(t.anon_union_shapes)
	delete(t.anon_enum_ids)
	delete(t.int_subst_index)
	delete(t.subst_index)
	delete(t.scoped_expr_values)
}

// --- phase census ---

// par_phase_base is the census of the frozen snapshot the speculative bodies
// were checked against, taken when the pool starts. The global tables do not
// move until the serial loop begins merging, so at a body's serial position
// any table outside the replayed surface that still matches this census is
// bit-identical to what the worker saw: every read of it is fresh.
// (check_impl runs one check at a time per process; session checks are
// serial, so a package-level record is unambiguous.)
@(private)
par_phase_base: Par_Snap
@(private)
par_phase_groups: int

// par_census_stable compares the current serial state with the snapshot
// census for every table the merge does not replay. Tables in the replayed
// surface (types infos/proc types, procedure and instantiation lists) are
// append-only, so a stale read of them can only turn a hit into a miss, and
// the merge detects the resulting duplicate.
par_census_stable :: proc(c: ^Checker) -> bool {
	return par_census_reject(c) == 0
}

par_census_reject :: proc(c: ^Checker) -> int {
	b := par_phase_base
	cur := par_snap_take(c.program, c.const_env, c.templates, c.instantiations, c.enums, c.deferred_nested_sigs)
	n := 1
	// One group per line so a debug code names the changed table.
	bad := cur.structs_ != b.structs_ || cur.unions != b.unions || cur.generic_insts != b.generic_insts || cur.generic_structs != b.generic_structs
	if bad { return n }; n += 1
	bad = cur.generic_unions != b.generic_unions || cur.generic_union_insts != b.generic_union_insts
	if bad { return n }; n += 1
	bad = cur.subst_names != b.subst_names || cur.subst_ids != b.subst_ids || cur.int_subst_names != b.int_subst_names || cur.int_subst_types != b.int_subst_types || cur.int_subst_values != b.int_subst_values || cur.string_subst_names != b.string_subst_names || cur.string_subst_values != b.string_subst_values
	if bad { return n }; n += 1
	bad = cur.anon_struct_shapes != b.anon_struct_shapes || cur.anon_union_shapes != b.anon_union_shapes || cur.anon_struct_ids != b.anon_struct_ids || cur.anon_union_ids != b.anon_union_ids || cur.anon_enum_ids != b.anon_enum_ids
	if bad { return n }; n += 1
	bad = cur.array_len_consts != b.array_len_consts || cur.const_array_lens != b.const_array_lens || cur.global_array_lens != b.global_array_lens
	if bad { return n }; n += 1
	bad = cur.generic_struct_lookup != b.generic_struct_lookup || cur.generic_template_aliases != b.generic_template_aliases || cur.iface_generic_insts != b.iface_generic_insts || cur.iface_generic_templates != b.iface_generic_templates || cur.iface_proc_templates != b.iface_proc_templates
	if bad { return n }; n += 1
	bad = cur.scoped_expr_values != b.scoped_expr_values
	if bad { return n }; n += 1
	bad = cur.globals != b.globals
	if bad { return n }; n += 1
	bad = cur.templates_len != b.templates_len
	if bad { return n }; n += 1
	bad = cur.nested_overrides != b.nested_overrides
	if bad { return n }; n += 1
	bad = cur.pending_reads != b.pending_reads
	if bad { return n }; n += 1
	bad = cur.parent_statics != b.parent_statics
	if bad { return n }; n += 1
	bad = cur.deferred_sigs != b.deferred_sigs
	if bad { return n }; n += 1
	bad = cur.enum_infos != b.enum_infos
	if bad { return n }; n += 1
	if len(c.proc_groups^) != par_phase_groups {
		return 99
	}
	return 0
}
