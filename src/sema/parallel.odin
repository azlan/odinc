package sema

// Parallel checking of independent procedure bodies.
//
// The serial body loop (check_impl) checks bodies in queue order; generic
// instantiations are checked inline during their caller's body. This file
// parallelizes the queue bodies that are provably independent of each
// other and of the bodies checked serially around them:
//
//   - A static AST scan rejects bodies containing constructs that write
//     shared global state outside the cloned per-worker environment
//     (static/thread-local/rodata locals, nested type/proc declarations,
//     #load, references to nested-declaration names).
//   - Each worker checks its bodies against a full clone of the checker
//     state (types table, program, constant environment, enums, templates,
//     instantiations). A body is accepted only if the clone is bit-for-bit
//     unchanged in every shared table afterwards (no new types, no new
//     instantiations/procs/globals, no newly resolved constants) and it
//     produced no diagnostics. Accepted results are merged by the serial
//     loop in exact serial queue order (program element, diagnostics,
//     reach discoveries), so the final program, diagnostic order and
//     validity are identical to serial checking. Anything else falls back
//     to the serial path at its queue position.
//
// Bodies that trigger instantiations are never parallelized: instantiation
// creation order (proc indices, type ids, constant resolutions) is defined
// by the serial depth-first encounter order inside caller bodies, which a
// speculative worker cannot reproduce without a deterministic merge of
// per-thread type registries. See docs/parallel_body_check.md.
//
// Escape hatch: ODINC_NO_PARALLEL_CHECK=1 disables this entirely.
// ODINC_PAR_CHECK_WORKERS=0..7 sets the worker count (default 7, mirroring
// the package parse pool). ODINC_DEBUG_PAR_CHECK=1 prints a summary.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:time"
import "../arena"
import "../ast"
import "../checked"
import "../diag"
import "../strtab"
import "../types"

foreign import par_libc "system:c"
// pthread_create/pthread_join are declared in sema.odin (lazy prefetch).
foreign par_libc {
	pthread_mutex_init        :: proc(m: rawptr, attr: rawptr) -> i32 ---
	pthread_mutex_destroy     :: proc(m: rawptr) -> i32 ---
	pthread_mutex_lock        :: proc(m: rawptr) -> i32 ---
	pthread_mutex_unlock      :: proc(m: rawptr) -> i32 ---
	pthread_cond_init         :: proc(c: rawptr, attr: rawptr) -> i32 ---
	pthread_cond_destroy      :: proc(c: rawptr) -> i32 ---
	pthread_cond_wait         :: proc(c: rawptr, m: rawptr) -> i32 ---
	pthread_cond_broadcast    :: proc(c: rawptr) -> i32 ---
	pthread_attr_init         :: proc(attr: rawptr) -> i32 ---
	pthread_attr_destroy      :: proc(attr: rawptr) -> i32 ---
	pthread_attr_setstacksize :: proc(attr: rawptr, stack_size: u64) -> i32 ---
}

PAR_WORKER_STACK :: 256 * 1024 * 1024

Par_Result :: struct {
	done:        bool,
	ok:          bool,
	cproc:       checked.Procedure,
	diags:       [dynamic]diag.Item,
	discoveries: [dynamic]int,
	// Journal merge (ODINC_PAR_MERGE=1): the captured write set and the reads
	// taken during the speculative check, validated at the body's serial
	// queue position by par_merge_replay.
	has_diff:    bool,
	diff:        Par_Diff,
	reads:       [dynamic]Par_Read,
}

Par_Ctx :: struct {
	file:              ^ast.File,
	proc_index_of_apd: []int,
	results:           []Par_Result,
	program:           ^checked.Program,
	const_env:         ^Const_Env,
	enums:             ^[dynamic]Enum_Info,
	templates:         ^[dynamic]Generic_Template,
	instantiations:    ^[dynamic]Instantiation,
	proc_groups:       ^[dynamic]Proc_Group_Info,
	deferred:          ^[dynamic]Deferred_Nested_Sig,
	serial_c:          Checker,
	ast_of_proc:       []int,
	// ODINC_PAR_MERGE=1: replay journaled bodies at their serial positions
	// instead of discarding anything that grew a shared table.
	merge_enabled:     bool,
	mutex_storage:     [5]u64,
	cond_storage:      [6]u64,
	jobs:              [dynamic]int,
	next_job:          int,
	done:              bool,
}

// Worker arenas from finished parallel phases. Checked trees built by
// workers live in these arenas; they are destroyed at the start of the
// next parallel phase, when the previous program has been consumed
// (emitted/persisted) by the driver. Access is main-thread only.
@(private)
par_pending_arenas: [dynamic]^arena.Arena

Par_Worker :: struct {
	ctx:         ^Par_Ctx,
	arena:       ^arena.Arena,
	cloned:      bool,
	program:     checked.Program,
	env:         Const_Env,
	enums:       [dynamic]Enum_Info,
	templates:   [dynamic]Generic_Template,
	insts:       [dynamic]Instantiation,
	deferred:    [dynamic]Deferred_Nested_Sig,
	c_template:  Checker,
	reach:       Reach_State,
	diags:       diag.List,
	reads:       [dynamic]Par_Read,
	snap0:       Par_Snap,
}

// Par_Snap is a length/state census of every shared table a body check
// can grow. A body whose check leaves the census unchanged (and emitted
// no diagnostics) is independent of check order.
Par_Snap :: struct {
	infos, structs_, proc_types, unions, generic_insts,
	generic_structs, generic_unions, generic_union_insts,
	subst_names, subst_ids, int_subst_names, int_subst_types, int_subst_values,
	string_subst_names, string_subst_values, proc_infos: int,
	aliases, named_ids, pointer_ids, multi_pointer_ids, slice_ids, dynamic_ids,
	array_ids, enum_array_ids, bit_set_ids, simd_ids, matrix_ids, map_ids,
	anon_struct_shapes, anon_union_shapes, anon_struct_ids, anon_union_ids,
	anon_enum_ids, array_len_consts, const_array_lens, global_array_lens,
	generic_struct_lookup, generic_template_aliases, iface_generic_insts,
	iface_generic_templates, iface_proc_templates, iface_const_aliases, scoped_expr_values: int,
	procs, globals, insts, templates_len,
	const_entries, nested_overrides, pending_reads, parent_statics,
	deferred_sigs, enum_infos: int,
	const_epoch: u64,
}

par_snap_take :: proc(prog: ^checked.Program, env: ^Const_Env, tmpls: ^[dynamic]Generic_Template, insts: ^[dynamic]Instantiation, enums: ^[dynamic]Enum_Info, defs: ^[dynamic]Deferred_Nested_Sig) -> Par_Snap {
	tt := &prog.types
	s: Par_Snap
	s.infos = len(tt.infos); s.structs_ = len(tt.structs); s.proc_types = len(tt.proc_types)
	s.unions = len(tt.unions); s.generic_insts = len(tt.generic_insts)
	s.generic_structs = len(tt.generic_structs); s.generic_unions = len(tt.generic_unions)
	s.generic_union_insts = len(tt.generic_union_insts)
	s.subst_names = len(tt.subst_names); s.subst_ids = len(tt.subst_ids)
	s.int_subst_names = len(tt.int_subst_names); s.int_subst_types = len(tt.int_subst_types)
	s.int_subst_values = len(tt.int_subst_values)
	s.string_subst_names = len(tt.string_subst_names); s.string_subst_values = len(tt.string_subst_values)
	s.proc_infos = len(tt.proc_infos)
	s.aliases = len(tt.aliases); s.named_ids = len(tt.named_ids)
	s.pointer_ids = len(tt.pointer_ids); s.multi_pointer_ids = len(tt.multi_pointer_ids)
	s.slice_ids = len(tt.slice_ids); s.dynamic_ids = len(tt.dynamic_ids)
	s.array_ids = len(tt.array_ids); s.enum_array_ids = len(tt.enum_array_ids)
	s.bit_set_ids = len(tt.bit_set_ids); s.simd_ids = len(tt.simd_ids)
	s.matrix_ids = len(tt.matrix_ids); s.map_ids = len(tt.map_ids)
	s.anon_struct_shapes = len(tt.anon_struct_shapes); s.anon_union_shapes = len(tt.anon_union_shapes)
	s.anon_struct_ids = len(tt.anon_struct_ids); s.anon_union_ids = len(tt.anon_union_ids)
	s.anon_enum_ids = len(tt.anon_enum_ids)
	s.array_len_consts = len(tt.array_len_consts); s.const_array_lens = len(tt.const_array_lens)
	s.global_array_lens = len(tt.global_array_lens)
	s.generic_struct_lookup = len(tt.generic_struct_lookup)
	s.generic_template_aliases = len(tt.generic_template_aliases)
	s.iface_generic_insts = len(tt.iface_generic_insts)
	s.iface_generic_templates = len(tt.iface_generic_templates)
	s.iface_proc_templates = len(tt.iface_proc_templates)
	s.iface_const_aliases = len(tt.iface_const_aliases)
	s.scoped_expr_values = len(tt.scoped_expr_values)
	s.procs = len(prog.procs); s.globals = len(prog.globals)
	s.insts = len(insts^); s.templates_len = len(tmpls^)
	s.const_entries = len(env.entries)
	s.const_epoch = const_state_epoch
	s.nested_overrides = len(env.nested_overrides)
	s.pending_reads = len(env.pending_global_reads)
	s.parent_statics = len(parent_statics_list)
	s.deferred_sigs = len(defs^)
	s.enum_infos = len(enums^)
	return s
}

// par_snap_impure reports whether the census changed. Pure cache fills
// that cannot affect results are deliberately absent: suffix_ids (written
// only alongside new registrations, which infos catches), the nominal
// name cache, enum key interning and string_consts.
par_snap_impure :: proc(a, b: Par_Snap) -> bool {
	return a.infos != b.infos || a.structs_ != b.structs_ || a.proc_types != b.proc_types ||
		a.unions != b.unions || a.generic_insts != b.generic_insts ||
		a.generic_structs != b.generic_structs || a.generic_unions != b.generic_unions ||
		a.generic_union_insts != b.generic_union_insts ||
		a.subst_names != b.subst_names || a.subst_ids != b.subst_ids ||
		a.int_subst_names != b.int_subst_names || a.int_subst_types != b.int_subst_types ||
		a.int_subst_values != b.int_subst_values ||
		a.string_subst_names != b.string_subst_names || a.string_subst_values != b.string_subst_values ||
		a.proc_infos != b.proc_infos ||
		a.aliases != b.aliases || a.named_ids != b.named_ids ||
		a.pointer_ids != b.pointer_ids || a.multi_pointer_ids != b.multi_pointer_ids ||
		a.slice_ids != b.slice_ids || a.dynamic_ids != b.dynamic_ids ||
		a.array_ids != b.array_ids || a.enum_array_ids != b.enum_array_ids ||
		a.bit_set_ids != b.bit_set_ids || a.simd_ids != b.simd_ids ||
		a.matrix_ids != b.matrix_ids || a.map_ids != b.map_ids ||
		a.anon_struct_shapes != b.anon_struct_shapes || a.anon_union_shapes != b.anon_union_shapes ||
		a.anon_struct_ids != b.anon_struct_ids || a.anon_union_ids != b.anon_union_ids ||
		a.anon_enum_ids != b.anon_enum_ids ||
		a.array_len_consts != b.array_len_consts || a.const_array_lens != b.const_array_lens ||
		a.global_array_lens != b.global_array_lens ||
		a.generic_struct_lookup != b.generic_struct_lookup ||
		a.generic_template_aliases != b.generic_template_aliases ||
		a.iface_generic_insts != b.iface_generic_insts ||
		a.iface_generic_templates != b.iface_generic_templates ||
		a.iface_proc_templates != b.iface_proc_templates ||
		a.iface_const_aliases != b.iface_const_aliases ||
		a.scoped_expr_values != b.scoped_expr_values ||
		a.procs != b.procs || a.globals != b.globals ||
		a.insts != b.insts || a.templates_len != b.templates_len ||
		a.const_epoch != b.const_epoch ||
		a.const_entries != b.const_entries ||
		a.nested_overrides != b.nested_overrides ||
		a.pending_reads != b.pending_reads ||
		a.parent_statics != b.parent_statics ||
		a.deferred_sigs != b.deferred_sigs ||
		a.enum_infos != b.enum_infos
}

@(private)
par_clone_dyn :: proc(src: []$T) -> [dynamic]T {
	r := make([dynamic]T, len(src))
	copy(r[:], src)
	return r
}

@(private)
par_clone_map :: proc(m: map[$K]$V) -> map[K]V {
	if m == nil {
		return nil
	}
	r := make(map[K]V, len(m))
	for k, v in m {
		r[k] = v
	}
	return r
}

@(private)
par_clone_strtab :: proc(t: ^strtab.Str_Table($V)) -> strtab.Str_Table(V) {
	r: strtab.Str_Table(V)
	if t.hashes != nil {
		r.hashes = make([]u64, len(t.hashes)); copy(r.hashes, t.hashes)
		r.keys = make([]string, len(t.keys)); copy(r.keys, t.keys)
		r.vals = make([]V, len(t.vals)); copy(r.vals, t.vals)
		r.count = t.count
	}
	return r
}

@(private)
par_clone_bytes :: proc(src: []u8) -> []u8 {
	if src == nil {
		return nil
	}
	r := make([]u8, len(src))
	copy(r, src)
	return r
}

par_clone_types :: proc(src: ^types.Table) -> types.Table {
	t := src^
	t.generic_structs = par_clone_dyn(src.generic_structs[:])
	t.generic_struct_lookup = par_clone_map(src.generic_struct_lookup)
	t.generic_unions = par_clone_dyn(src.generic_unions[:])
	t.generic_union_insts = par_clone_dyn(src.generic_union_insts[:])
	t.generic_insts = par_clone_dyn(src.generic_insts[:])
	t.iface_generic_templates = par_clone_map(src.iface_generic_templates)
	t.iface_generic_insts = par_clone_map(src.iface_generic_insts)
	t.iface_proc_templates = par_clone_map(src.iface_proc_templates)
	t.iface_const_aliases = par_clone_map(src.iface_const_aliases)
	t.subst_names = par_clone_dyn(src.subst_names[:])
	t.subst_ids = par_clone_dyn(src.subst_ids[:])
	t.int_subst_names = par_clone_dyn(src.int_subst_names[:])
	t.int_subst_types = par_clone_dyn(src.int_subst_types[:])
	t.int_subst_values = par_clone_dyn(src.int_subst_values[:])
	t.string_subst_names = par_clone_dyn(src.string_subst_names[:])
	t.string_subst_values = par_clone_dyn(src.string_subst_values[:])
	t.infos = par_clone_dyn(src.infos[:])
	t.proc_infos = par_clone_dyn(src.proc_infos[:])
	t.structs = make([dynamic]types.Struct_Data, len(src.structs))
	for &sd, i in t.structs {
		sd = src.structs[i]
		sd.fields = par_clone_dyn(src.structs[i].fields[:])
	}
	t.proc_types = make([dynamic]types.Proc_Data, len(src.proc_types))
	for &pd, i in t.proc_types {
		pd = src.proc_types[i]
		pd.params = par_clone_dyn(src.proc_types[i].params[:])
		pd.returns = par_clone_dyn(src.proc_types[i].returns[:])
		pd.param_names = par_clone_dyn(src.proc_types[i].param_names)[:]
		pd.defaults = par_clone_dyn(src.proc_types[i].defaults)[:]
	}
	t.unions = make([dynamic]types.Union_Data, len(src.unions))
	for &ud, i in t.unions {
		ud = src.unions[i]
		ud.variants = par_clone_dyn(src.unions[i].variants[:])
	}
	t.array_len_consts = par_clone_map(src.array_len_consts)
	t.const_array_lens = par_clone_map(src.const_array_lens)
	t.global_array_lens = par_clone_map(src.global_array_lens)
	t.string_consts = par_clone_map(src.string_consts)
	t.anon_enum_members = par_clone_map(src.anon_enum_members)
	t.enum_member_values = par_clone_map(src.enum_member_values)
	// Exact-size copy: the next interned key must reallocate (grow)
	// instead of writing into the shared backing array.
	t.enum_key_arena = make([]u8, src.enum_key_used)
	copy(t.enum_key_arena, src.enum_key_arena[:src.enum_key_used])
	t.enum_key_used = src.enum_key_used
	t.missing_member_positions = par_clone_dyn(src.missing_member_positions[:])
	t.aliases = par_clone_map(src.aliases)
	t.generic_template_aliases = par_clone_map(src.generic_template_aliases)
	t.named_ids = par_clone_map(src.named_ids)
	t.suffix_ids = par_clone_map(src.suffix_ids)
	t.nominal_cache = par_clone_dyn(src.nominal_cache)[:]
	t.pointer_ids = par_clone_map(src.pointer_ids)
	t.multi_pointer_ids = par_clone_map(src.multi_pointer_ids)
	t.slice_ids = par_clone_map(src.slice_ids)
	t.dynamic_ids = par_clone_map(src.dynamic_ids)
	t.array_ids = par_clone_map(src.array_ids)
	t.enum_array_ids = par_clone_map(src.enum_array_ids)
	t.bit_set_ids = par_clone_map(src.bit_set_ids)
	t.simd_ids = par_clone_map(src.simd_ids)
	t.matrix_ids = par_clone_map(src.matrix_ids)
	t.map_ids = par_clone_map(src.map_ids)
	t.anon_struct_ids = par_clone_map(src.anon_struct_ids)
	t.anon_struct_shapes = par_clone_map(src.anon_struct_shapes)
	t.anon_union_ids = par_clone_map(src.anon_union_ids)
	t.anon_union_shapes = par_clone_map(src.anon_union_shapes)
	t.anon_enum_ids = par_clone_map(src.anon_enum_ids)
	t.int_subst_index = par_clone_map(src.int_subst_index)
	t.subst_index = par_clone_map(src.subst_index)
	t.scoped_expr_values = par_clone_map(src.scoped_expr_values)
	return t
}

par_clone_program :: proc(src: ^checked.Program) -> checked.Program {
	p := src^
	p.types = par_clone_types(&src.types)
	p.enum_names = par_clone_map(src.enum_names)
	p.enum_values = par_clone_map(src.enum_values)
	p.procs = par_clone_dyn(src.procs[:])
	// A shallow-copied [dynamic] shares its backing array with the global
	// procedure: an append with spare capacity would write into memory the
	// serial checker still owns (and another worker may write too). Give
	// every array that has spare capacity an exact-size copy, so appends
	// reallocate in the worker arena instead.
	for &cp, i in p.procs {
		if cap(cp.stmts) > len(cp.stmts) { cp.stmts = par_clone_dyn(src.procs[i].stmts[:]) }
		if cap(cp.exprs) > len(cp.exprs) { cp.exprs = par_clone_dyn(src.procs[i].exprs[:]) }
		if cap(cp.stmt_nodes) > len(cp.stmt_nodes) { cp.stmt_nodes = par_clone_dyn(src.procs[i].stmt_nodes[:]) }
		if cap(cp.locals) > len(cp.locals) { cp.locals = par_clone_dyn(src.procs[i].locals[:]) }
		if cap(cp.returns) > len(cp.returns) { cp.returns = par_clone_dyn(src.procs[i].returns[:]) }
	}
	p.proc_first_by_name = par_clone_strtab(&src.proc_first_by_name)
	p.proc_count_by_name = par_clone_strtab(&src.proc_count_by_name)
	p.proc_base_index = par_clone_strtab(&src.proc_base_index)
	p.proc_declared_index = par_clone_strtab(&src.proc_declared_index)
	p.globals = make([dynamic]checked.Global, len(src.globals))
	for &g, i in p.globals {
		g = src.globals[i]
		// Deep-copy the mutable payloads: constant evaluation during a
		// body check can write aggregate bytes and append init records.
		g.string_bytes = par_clone_bytes(src.globals[i].string_bytes)
		g.aggregate_bytes = par_clone_bytes(src.globals[i].aggregate_bytes)
		g.inits = par_clone_dyn(src.globals[i].inits[:])
	}
	p.global_index = par_clone_map(src.global_index)
	p.globals_declared_index = par_clone_strtab(&src.globals_declared_index)
	p.global_init_procs = par_clone_dyn(src.global_init_procs[:])
	p.foreign_lib_specs = par_clone_dyn(src.foreign_lib_specs[:])
	p.const_values = par_clone_map(src.const_values)
	p.const_value_bytes = par_clone_dyn(src.const_value_bytes[:])
	p.iface_skippable = par_clone_map(src.iface_skippable)
	p.inst_keys = par_clone_map(src.inst_keys)
	p.inst_templates = par_clone_map(src.inst_templates)
	p.inst_procs = par_clone_map(src.inst_procs)
	p.inst_covered = par_clone_map(src.inst_covered)
	p.default_values = par_clone_map(src.default_values)
	p.defaults_covered = par_clone_map(src.defaults_covered)
	p.iface_groups = par_clone_dyn(src.iface_groups[:])
	p.groups_covered = par_clone_map(src.groups_covered)
	p.dyn_globals = par_clone_map(src.dyn_globals)
	p.globals_covered = par_clone_map(src.globals_covered)
	p.iface_generic_templates = par_clone_dyn(src.iface_generic_templates[:])
	p.iface_generic_insts = par_clone_dyn(src.iface_generic_insts[:])
	p.generic_types_covered = par_clone_map(src.generic_types_covered)
	return p
}

par_clone_env :: proc(src: ^Const_Env, prog: ^checked.Program, enums: ^[dynamic]Enum_Info, tt: ^types.Table, diags: ^diag.List) -> Const_Env {
	e := src^
	e.entries = par_clone_dyn(src.entries[:])
	e.entry_indices_by_name = par_clone_strtab(&src.entry_indices_by_name)
	e.when_nested_groups = par_clone_dyn(src.when_nested_groups[:])
	e.nested_overrides = par_clone_dyn(src.nested_overrides[:])
	e.nested_override_index = par_clone_map(src.nested_override_index)
	e.global_consts = par_clone_map(src.global_consts)
	e.owned_strings = par_clone_dyn(src.owned_strings[:])
	e.enum_members = par_clone_strtab(&src.enum_members)
	e.enum_scope_members = par_clone_dyn(src.enum_scope_members)[:]
	e.foreign_lib_aliases = par_clone_map(src.foreign_lib_aliases)
	e.global_init_done = par_clone_dyn(src.global_init_done)[:]
	e.pending_global_reads = par_clone_dyn(src.pending_global_reads[:])
	e.ast_proc_by_name = par_clone_map(src.ast_proc_by_name)
	e.ast_proc_by_base_nonpoly = par_clone_map(src.ast_proc_by_base_nonpoly)
	e.locals = par_clone_map(src.locals)
	e.local_types = par_clone_map(src.local_types)
	e.multi_ret = par_clone_dyn(src.multi_ret[:])
	e.tt = tt
	e.program = prog
	e.enums = enums
	e.diags = diags
	return e
}

// par_worker_clone (re)builds the worker's isolated checker state from
// the frozen serial snapshot. Old clone memory stays in the worker arena
// (results already handed off may reference it) and is reclaimed with it.
par_worker_clone :: proc(w: ^Par_Worker) {
	ctx := w.ctx
	w.program = par_clone_program(ctx.program)
	w.enums = par_clone_dyn(ctx.enums^[:])
	w.templates = par_clone_dyn(ctx.templates^[:])
	w.insts = par_clone_dyn(ctx.instantiations^[:])
	w.deferred = par_clone_dyn(ctx.deferred^[:])
	w.env = par_clone_env(ctx.const_env, &w.program, &w.enums, &w.program.types, &w.diags)
	sc := &ctx.serial_c
	w.c_template = Checker{
		program = &w.program,
		const_env = &w.env,
		enums = &w.enums,
		templates = &w.templates,
		instantiations = &w.insts,
		proc_groups = ctx.proc_groups,
		diags = &w.diags,
		file_globals = ctx.file.globals,
		ast_file = ctx.file,
		reach = &w.reach,
		nested_plain_entries = sc.nested_plain_entries,
		when_group_index = sc.when_group_index,
		nested_base_index = sc.nested_base_index,
		nested_entry_pkg = sc.nested_entry_pkg,
		when_group_pkg = sc.when_group_pkg,
		nested_pkg_ready = sc.nested_pkg_ready,
		nested_simd_types = sc.nested_simd_types,
		nested_distincts = sc.nested_distincts,
		nested_bit_sets = sc.nested_bit_sets,
		deferred_nested_sigs = &w.deferred,
		group_by_name = sc.group_by_name,
		group_by_base = sc.group_by_base,
		template_index = par_clone_map(sc.template_index),
		template_index_count = sc.template_index_count,
		runtime_prefix = sc.runtime_prefix,
		runtime_prefix_done = sc.runtime_prefix_done,
		ok = true,
	}
	// template_scan/ast_nested are per-worker persistent states: the
	// per-task Checker copies share them, so their lazy index builds run
	// once per worker instead of once per body. They are built against
	// the clone (templates/ast_file), never shared state.
	w.c_template.template_scan = new(Template_Scan_State)
	w.c_template.ast_nested = new(Ast_Nested_State)
	// Normalize value-field watermarks the per-task Checker copies would
	// otherwise re-derive on every body: the template index tail rebuild
	// (find_generic_template) and the nested-package arrays (nested_pkgs).
	wtc := &w.c_template
	if wtc.template_index == nil {
		wtc.template_index = make(map[string]int, len(w.templates))
		wtc.template_by_base = make(map[string]int, len(w.templates))
		wtc.template_index_count = 0
	}
	if wtc.template_index_count > len(w.templates) {
		clear(&wtc.template_index)
		clear(&wtc.template_by_base)
		wtc.template_index_count = 0
	}
	for t, i in w.templates[wtc.template_index_count:] {
		idx_t := wtc.template_index_count + i
		if _, exists := wtc.template_index[t.decl.name]; !exists {
			wtc.template_index[t.decl.name] = idx_t
		}
		base_t := call_base_name(t.decl.name)
		if _, exists_b := wtc.template_by_base[base_t]; !exists_b {
			wtc.template_by_base[base_t] = idx_t
		}
	}
	wtc.template_index_count = len(w.templates)
	if !wtc.nested_pkg_ready {
		nested_pkgs(wtc)
	}
	needed := w.reach.needed
	if needed == nil {
		needed = make([]bool, len(ctx.file.procs))
	} else {
		// An impure task may have marked flags before being discarded:
		// restore the all-false invariant.
		for &b in needed {
			b = false
		}
	}
	w.reach = Reach_State{prog = &w.program, ast_of_proc = ctx.ast_of_proc, needed = needed}
	w.snap0 = par_snap_take(&w.program, &w.env, &w.templates, &w.insts, &w.enums, &w.deferred)
	w.cloned = true
}

par_run_task :: proc(w: ^Par_Worker, apd_i: int) {
	ctx := w.ctx
	if !w.cloned {
		par_worker_clone(w)
		check_const_env = cast(^Const_Env)rawptr(&w.env) // worker-lived env, outlives every task
		active_ast_file = ctx.file
		active_const_env = nil
	}
	res := &ctx.results[apd_i]
	apd := &ctx.file.procs[apd_i]
	pi := ctx.proc_index_of_apd[apd_i]
	c := w.c_template
	c.scopes = Scopes{}
	c.local_const_marks = nil
	w.diags.items = nil
	if ctx.merge_enabled {
		resize(&w.reads, 0)
		par_reads = &w.reads
	}
	defer if ctx.merge_enabled {
		par_reads = nil
	}
	w.env.diags = &w.diags
	// Mirror the serial loop's per-body setup on the clone.
	c.procedure = &w.program.procs[pi]
	c.procedure_index = pi
	c.loop_depth = 0
	c.break_depth = 0
	c.switch_depth = 0
	c.ok = true
	saved_over := 0
	saved_isn_len := len(w.program.types.int_subst_names)
	saved_ist_len := len(w.program.types.int_subst_types)
	saved_isv_len := len(w.program.types.int_subst_values)
	if c.const_env != nil {
		saved_over = len(c.const_env.nested_overrides)
		activate_when_nested_overrides(&c, apd)
	}
	check_apd_body(&c, apd, pi)
	if c.const_env != nil {
		resize(&c.const_env.nested_overrides, saved_over)
	}
	resize(&w.program.types.int_subst_names, saved_isn_len)
	resize(&w.program.types.int_subst_types, saved_ist_len)
	resize(&w.program.types.int_subst_values, saved_isv_len)
	// Missing-return diagnostic (asm bodies are never candidates).
	if c.ok && len(c.procedure.returns) > 0 && !c.procedure.is_never && !sequence_always_returns(c.procedure.stmts[:]) {
		diag.add(c.diags, apd.end_pos, "missing return statement in procedure '%s'", apd.name)
		c.ok = false
	}
	for len(c.scopes.marks) > 0 {
		scopes_pop(&c.scopes)
	}
	snap1 := par_snap_take(&w.program, &w.env, &w.templates, &w.insts, &w.enums, &w.deferred)
	if len(w.diags.items) == 0 && ctx.merge_enabled && par_snap_impure(w.snap0, snap1) {
		// Journaled body: capture its write set and reads; the merge at its
		// serial queue position replays them or rejects it.
		d := par_diff_capture(w, pi)
		if par_diff_supported(&d, w) {
			resize(&w.reach.queue, 0)
			reach_collect_stmts(w.program.procs[pi].stmts[:], &w.reach)
			res.cproc = w.program.procs[pi]
			res.ok = c.ok
			res.diags = w.diags.items
			w.diags.items = nil
			res.discoveries = make([dynamic]int, len(w.reach.queue))
			copy(res.discoveries[:], w.reach.queue[:])
			res.diff = d
			res.has_diff = true
			res.reads = w.reads
			w.reads = nil
			res.done = true
			for ai in w.reach.queue {
				if ai >= 0 && ai < len(w.reach.needed) {
					w.reach.needed[ai] = false
				}
			}
			// The clone is dirty: rebuild it from the frozen snapshot.
			par_worker_clone(w)
			return
		}
		if os.get_env("ODINC_DEBUG_PAR_CHECK", context.temp_allocator) == "1" {
			fmt.eprintfln("parreject %d %s: %s", apd_i, apd.name, d.reject_reason)
		}
	}
	if len(w.diags.items) > 0 || par_snap_impure(w.snap0, snap1) {
		// Impure or failed: discard the clone state (the serial loop will
		// re-check this body at its queue position) and rebuild clean.
		par_worker_clone(w)
		return
	}
	resize(&w.reach.queue, 0)
	reach_collect_stmts(w.program.procs[pi].stmts[:], &w.reach)
	res.cproc = w.program.procs[pi]
	if os.get_env("ODINC_DEBUG_PAR_CHECK", context.temp_allocator) == "1" {
		fmt.eprintfln("paraccept %d %s", apd_i, apd.name)
	}
	res.ok = c.ok
	res.diags = w.diags.items
	w.diags.items = nil
	res.discoveries = make([dynamic]int, len(w.reach.queue))
	copy(res.discoveries[:], w.reach.queue[:])
	res.done = true
	// Restore the all-false needed invariant for the next task.
	for ai in w.reach.queue {
		if ai >= 0 && ai < len(w.reach.needed) {
			w.reach.needed[ai] = false
		}
	}
}

par_pool_worker :: proc "c" (arg: rawptr) -> rawptr {
	context = runtime.default_context()
	ctx := cast(^Par_Ctx)arg
	ar := new(arena.Arena, runtime.heap_allocator())
	context.allocator = arena.allocator(ar)
	w: Par_Worker
	w.ctx = ctx
	w.arena = ar
	for {
		pthread_mutex_lock(rawptr(&ctx.mutex_storage))
		for !ctx.done && ctx.next_job >= len(ctx.jobs) {
			pthread_cond_wait(rawptr(&ctx.cond_storage), rawptr(&ctx.mutex_storage))
		}
		if ctx.done && ctx.next_job >= len(ctx.jobs) {
			pthread_mutex_unlock(rawptr(&ctx.mutex_storage))
			break
		}
		job := ctx.jobs[ctx.next_job]
		ctx.next_job += 1
		pthread_mutex_unlock(rawptr(&ctx.mutex_storage))
		par_run_task(&w, job)
	}
	pthread_mutex_lock(rawptr(&ctx.mutex_storage))
	append_fast(&par_pending_arenas, ar)
	pthread_mutex_unlock(rawptr(&ctx.mutex_storage))
	return nil
}

// --- candidate classification ---

@(private)
Par_Scan :: struct {
	guard:     map[string]bool,
	templates: map[string]bool,
	// Journal merge (ODINC_PAR_MERGE=1): calls that may instantiate a
	// template are admitted; the merge replays or rejects the instantiation.
	allow_templates: bool,
}

// par_collect_guard_names gathers the plain names of nested declarations
// (local types and constants in any procedure body, including templates).
// Nested declarations are registered by plain name in shared tables
// during serial checking, so a candidate body that mentions one of these
// names could resolve differently in a snapshot clone than at its serial
// queue position; such bodies stay serial.
par_collect_guard_names :: proc(file: ^ast.File) -> map[string]bool {
	g := make(map[string]bool)
	for &sd in file.structs {
		if is_nested_decl_name(sd.name) {
			g[nested_decl_orig_name(sd.name)] = true
		}
	}
	for &ed in file.enums {
		if is_nested_decl_name(ed.name) {
			g[nested_decl_orig_name(ed.name)] = true
		}
	}
	for &dd in file.distincts {
		if is_nested_decl_name(dd.name) {
			g[nested_decl_orig_name(dd.name)] = true
		}
	}
	for &bd in file.bit_sets {
		if is_nested_decl_name(bd.name) {
			g[nested_decl_orig_name(bd.name)] = true
		}
	}
	for &sd in file.simd_types {
		if is_nested_decl_name(sd.name) {
			g[nested_decl_orig_name(sd.name)] = true
		}
	}
	for &apd in file.procs {
		for &s in apd.body {
			par_collect_marker_names(s, &g)
		}
	}
	return g
}

par_collect_marker_names :: proc(st: ^ast.Stmt, g: ^map[string]bool) {
	if st == nil {
		return
	}
	if st.kind == .Block && st.nested_kind == 1 {
		if st.name != "" {
			g^[st.name] = true
		}
		for n in st.names {
			if n != "" {
				g^[n] = true
			}
		}
	}
	for &ch in st.body {
		par_collect_marker_names(ch, g)
	}
	for &ch in st.else_body {
		par_collect_marker_names(ch, g)
	}
	if st.init != nil {
		par_collect_marker_names(st.init, g)
	}
	if st.post != nil {
		par_collect_marker_names(st.post, g)
	}
	for &cs in st.cases {
		for &ch in cs.body {
			par_collect_marker_names(ch, g)
		}
	}
}

par_scan_type_expr :: proc(sc: ^Par_Scan, te: ^ast.Type_Expr) -> bool {
	if te == nil {
		return true
	}
	if sc.guard != nil && te.name != "" && sc.guard[te.name] {
		return false
	}
	if len(te.type_args) > 0 && !sc.allow_templates {
		// Generic type instantiation syntax (`Box(T)`): resolving it may
		// create a new generic instantiation in the clone.
		return false
	}
	if !par_scan_type_expr(sc, te.elem) { return false }
	if !par_scan_type_expr(sc, te.key_elem) { return false }
	if !par_scan_type_expr(sc, te.array_index_type) { return false }
	if !par_scan_type_expr(sc, te.bitset_underlying_te) { return false }
	if !par_scan_type_expr(sc, te.when_else) { return false }
	if !par_scan_type_expr(sc, te.anon_bit_backing) { return false }
	for ta in te.type_args {
		if !par_scan_type_expr(sc, ta) { return false }
	}
	for v in te.anon_variants {
		if !par_scan_type_expr(sc, v) { return false }
	}
	if !par_scan_expr(sc, te.array_len_expr) { return false }
	if !par_scan_expr(sc, te.const_expr) { return false }
	if !par_scan_expr(sc, te.bitset_lower_expr) { return false }
	if !par_scan_expr(sc, te.bitset_upper_expr) { return false }
	if !par_scan_expr(sc, te.mat_cols_expr) { return false }
	if !par_scan_expr(sc, te.when_cond) { return false }
	for &f in te.anon_fields {
		if !par_scan_type_expr(sc, f.type_expr) { return false }
		if !par_scan_expr(sc, f.default_expr) { return false }
	}
	for &p in te.proc_params {
		if !par_scan_type_expr(sc, p.type_expr) { return false }
		if !par_scan_expr(sc, p.default_expr) { return false }
	}
	for &r in te.proc_returns {
		if !par_scan_type_expr(sc, r.type_expr) { return false }
		if !par_scan_expr(sc, r.default_expr) { return false }
	}
	for be in te.anon_bit_sizes {
		if !par_scan_expr(sc, be) { return false }
	}
	return true
}

par_scan_expr :: proc(sc: ^Par_Scan, e: ^ast.Expr) -> bool {
	if e == nil {
		return true
	}
	if e.kind == .Load {
		return false
	}
	if e.kind == .Hash_Directive {
		// #run executes the constant interpreter against the (shared,
		// order-dependent) environment locals; keep it serial.
		return false
	}
	if sc.guard != nil && e.name != "" && sc.guard[e.name] {
		#partial switch e.kind {
		case .Ident, .Field, .Implicit_Selector, .Call:
			return false
		}
	}
	if e.kind == .Call && !sc.allow_templates && sc.templates != nil && e.name != "" {
		// A call that may instantiate a generic template is serial: the
		// clone would either resolve a snapshot instantiation or create
		// one (detected, but at the cost of a clone rebuild).
		if sc.templates[e.name] || sc.templates[call_base_name(e.name)] || sc.templates[base_name_after_last_dollar(e.name)] {
			return false
		}
	}
	if !par_scan_type_expr(sc, e.type_expr) { return false }
	if !par_scan_expr(sc, e.left) { return false }
	if !par_scan_expr(sc, e.right) { return false }
	if !par_scan_expr(sc, e.low) { return false }
	if !par_scan_expr(sc, e.high) { return false }
	for a in e.args {
		if !par_scan_expr(sc, a) { return false }
	}
	for ke in e.key_exprs {
		if !par_scan_expr(sc, ke) { return false }
	}
	return true
}

par_scan_stmt :: proc(sc: ^Par_Scan, st: ^ast.Stmt) -> bool {
	if st == nil {
		return true
	}
	if st.kind == .Var_Decl && (st.is_static || st.is_thread_local || st.is_rodata) {
		return false
	}
	if st.kind == .For_Iter {
		// For-iter desugaring consumes the shared Checker.iter_counter
		// sequence for synthetic local names; a speculative worker cannot
		// reproduce the serial numbering (the names reach session hashes).
		return false
	}
	if st.kind == .Block && st.nested_kind >= 2 {
		// Nested type/procedure declaration marker: registration happens
		// in shared tables with order-dependent visibility.
		return false
	}
	if !par_scan_expr(sc, st.lhs) { return false }
	for le in st.lhs_list {
		if !par_scan_expr(sc, le) { return false }
	}
	if !par_scan_expr(sc, st.expr) { return false }
	for ee in st.exprs {
		if !par_scan_expr(sc, ee) { return false }
	}
	if !par_scan_expr(sc, st.cond) { return false }
	if !par_scan_stmt(sc, st.init) { return false }
	if !par_scan_stmt(sc, st.post) { return false }
	for &ch in st.body {
		if !par_scan_stmt(sc, ch) { return false }
	}
	for &ch in st.else_body {
		if !par_scan_stmt(sc, ch) { return false }
	}
	for &cs in st.cases {
		for v in cs.values {
			if !par_scan_expr(sc, v) { return false }
		}
		for &ch in cs.body {
			if !par_scan_stmt(sc, ch) { return false }
		}
	}
	for &ua in st.unroll_args {
		if !par_scan_expr(sc, ua.expr) { return false }
	}
	return true
}

par_body_candidate :: proc(apd: ^ast.Proc, guard: map[string]bool, tmpl_names: map[string]bool, allow_templates := false) -> bool {
	if apd.is_asm || apd.is_disabled || apd.lazy.fetch != nil {
		return false
	}
	if apd.parent_proc_name != "" {
		// Parent statics are registered in shared state while the parent
		// body is checked serially; a snapshot clone would see a stale
		// (or missing) set and assign different local indices.
		return false
	}
	sc := Par_Scan{guard = guard, templates = tmpl_names, allow_templates = allow_templates}
	for &s in apd.body {
		if !par_scan_stmt(&sc, s) {
			return false
		}
	}
	return true
}

// par_types_read_hook forwards a shared-table lookup from src/types into the
// active worker's read journal. Installed for the duration of the pool.
@(private)
par_types_read_hook :: proc(op: types.Read_Journal_Op, key: string, val: types.ID, found: bool) {
	par_op: Par_Read_Op
	switch op {
	case .Named_Exact: par_op = .Named_Exact
	case .Named:       par_op = .Named
	case .Alias:       par_op = .Alias
	case .By_Suffix:   par_op = .By_Suffix
	case .Runtime_Context: par_op = .Runtime_Context
	}
	par_read_note(par_op, key, i64(val), found)
}

// par_check_bodies speculatively checks candidate bodies on the worker
// pool and returns per-apd results (done entries only for accepted pure
// bodies). Returns nil when parallel checking is disabled or pointless;
// the serial loop then runs exactly as before. The caller merges done
// results at their serial queue positions.
par_check_bodies :: proc(file: ^ast.File, program: ^checked.Program, const_env: ^Const_Env, enums: ^[dynamic]Enum_Info, templates: ^[dynamic]Generic_Template, insts: ^[dynamic]Instantiation, proc_groups: ^[dynamic]Proc_Group_Info, deferred: ^[dynamic]Deferred_Nested_Sig, proc_index_of_apd: []int, iface_apd: []bool, ast_needed: []bool, serial_c: ^Checker, ast_of_proc: []int, session_mode: bool, skip_imported: bool, validated_stdlib: map[string]bool) -> []Par_Result {
	if session_mode {
		// Session programs outlive the check (the daemon keeps them), so
		// worker-arena trees cannot be reclaimed at the next phase.
		return nil
	}
	if os.get_env("ODINC_NO_PARALLEL_CHECK", context.temp_allocator) == "1" {
		return nil
	}
	workers := 7
	if v := os.get_env("ODINC_PAR_CHECK_WORKERS", context.temp_allocator); v != "" {
		n := 0
		valid_v := true
		for ch in v {
			if ch < '0' || ch > '9' {
				valid_v = false
				break
			}
			n = n * 10 + int(ch - '0')
		}
		if valid_v && n <= 7 {
			workers = n
		}
	}
	if workers == 0 {
		return nil
	}
	debug := os.get_env("ODINC_DEBUG_PAR_CHECK", context.temp_allocator) == "1"
	merge_enabled := os.get_env("ODINC_PAR_MERGE", context.temp_allocator) == "1"
	t_par0 := time.tick_now()
	t_classify := f64(0)
	t_pool := f64(0)
	// Cheap pre-gate: pure candidate bodies are small (tens of microseconds
	// serial; ~50ms total for the self-host check's 811 pure bodies), so
	// the pool only pays off on very large checks. Counting ast_needed
	// first avoids the classification walks entirely below the threshold,
	// keeping disabled checks at serial cost. The debug min-jobs knob
	// bypasses the pre-gate so engagement can be forced in tests.
	min_jobs := 2048
	forced := false
	if v := os.get_env("ODINC_DEBUG_PAR_MIN_JOBS", context.temp_allocator); v != "" {
		n := 0
		for ch in v {
			if ch >= '0' && ch <= '9' {
				n = n * 10 + int(ch - '0')
			}
		}
		min_jobs = n
		forced = true
	}
	needed_n := 0
	for i in 0 ..< len(file.procs) {
		if ast_needed != nil && i < len(ast_needed) && ast_needed[i] && proc_index_of_apd[i] >= 0 && !file.procs[i].is_foreign {
			needed_n += 1
		}
	}
	if !forced && needed_n < 8192 {
		if debug {
			fmt.eprintfln("parcheck: %d ast-needed bodies below pre-gate, staying serial", needed_n)
		}
		return nil
	}
	// Reclaim the previous phase's worker arenas (their programs have
	// been consumed by now) before starting new work.
	for ar in par_pending_arenas {
		arena.destroy(ar)
		free(ar, runtime.heap_allocator())
	}
	clear(&par_pending_arenas)
	reserve(&par_pending_arenas, workers + 4)
	ctx: Par_Ctx
	ctx.file = file
	ctx.proc_index_of_apd = proc_index_of_apd
	ctx.program = program
	ctx.const_env = const_env
	ctx.enums = enums
	ctx.templates = templates
	ctx.instantiations = insts
	ctx.proc_groups = proc_groups
	ctx.deferred = deferred
	ctx.serial_c = serial_c^
	ctx.merge_enabled = merge_enabled
	if !ctx.serial_c.runtime_prefix_done {
		ctx.serial_c.runtime_prefix = runtime_package_prefix(file)
		ctx.serial_c.runtime_prefix_done = true
	}
	ctx.ast_of_proc = ast_of_proc
	ctx.results = make([]Par_Result, len(file.procs))
	defer {
		// Results stay alive in ctx.results (owned by the caller after
		// this returns); only the job list is ours to release here. The
		// caller deletes ctx.results and its owned slices.
		delete(ctx.jobs)
	}
	guard := par_collect_guard_names(file)
	defer delete(guard)
	// Unresolved constant entries: a body mentioning one would resolve it
	// in the clone (order-dependent first-touch semantics). Keep serial.
	for &e in const_env.entries {
		if e.state != .Resolved {
			guard[e.decl.name] = true
		}
	}
	// Template names (full, base and declared-base spellings): calls to
	// these may instantiate and are kept serial.
	tmpl_names := make(map[string]bool)
	defer delete(tmpl_names)
	for &tmpl in templates^ {
		nm := tmpl.decl.name
		tmpl_names[nm] = true
		tmpl_names[call_base_name(nm)] = true
		tmpl_names[base_name_after_last_dollar(nm)] = true
	}
	for &grp in proc_groups^ {
		has_tmpl := false
		for m in grp.members {
			if m < 0 {
				has_tmpl = true
				break
			}
		}
		if has_tmpl {
			tmpl_names[grp.name] = true
			tmpl_names[call_base_name(grp.name)] = true
			tmpl_names[base_name_after_last_dollar(grp.name)] = true
		}
	}
	for i in 0 ..< len(file.procs) {
		apd := &file.procs[i]
		if apd.is_foreign || proc_index_of_apd[i] < 0 {
			continue
		}
		if iface_apd != nil && i < len(iface_apd) && iface_apd[i] {
			continue
		}
		// Mirror the serial loop's validated-stdlib skip so speculative
		// work is not spent on bodies the loop will never reach.
		if skip_imported && apd.is_stdlib && apd.deferred_kind == .None {
			if validated_stdlib == nil || validated_stdlib[apd.name] {
				continue
			}
		}
		if ast_needed == nil || !ast_needed[i] {
			continue
		}
		if par_body_candidate(apd, guard, tmpl_names, merge_enabled) {
			append_fast(&ctx.jobs, i)
		}
	}
	t_classify = time.duration_milliseconds(time.tick_diff(t_par0, time.tick_now()))
	if len(ctx.jobs) < min_jobs {
		if debug {
			fmt.eprintfln("parcheck: %d candidates below threshold, staying serial (classify %.1f ms, %d const entries, %d ast-needed)", len(ctx.jobs), t_classify, len(const_env.entries), needed_n)
		}
		delete(ctx.results)
		return nil
	}
	// Census of the frozen snapshot: the merge compares it with the serial
	// state at each body position to prove untouched tables are unchanged.
	par_phase_base = par_snap_take(program, const_env, templates, insts, enums, deferred)
	par_phase_groups = len(proc_groups^)
	types.read_journal_hook = par_types_read_hook
	pthread_mutex_init(rawptr(&ctx.mutex_storage), nil)
	pthread_cond_init(rawptr(&ctx.cond_storage), nil)
	attr_storage: [64]u64
	pthread_attr_init(rawptr(&attr_storage))
	pthread_attr_setstacksize(rawptr(&attr_storage), PAR_WORKER_STACK)
	threads := make([]u64, workers)
	created := make([]bool, workers)
	spawned := 0
	for wi in 0 ..< workers {
		if pthread_create(&threads[wi], rawptr(&attr_storage), par_pool_worker, &ctx) == 0 {
			created[wi] = true
			spawned += 1
		}
	}
	pthread_attr_destroy(rawptr(&attr_storage))
	if spawned == 0 {
		pthread_mutex_destroy(rawptr(&ctx.mutex_storage))
		pthread_cond_destroy(rawptr(&ctx.cond_storage))
		delete(threads)
		delete(created)
		delete(ctx.results)
		return nil
	}
	pthread_mutex_lock(rawptr(&ctx.mutex_storage))
	ctx.done = true
	pthread_cond_broadcast(rawptr(&ctx.cond_storage))
	pthread_mutex_unlock(rawptr(&ctx.mutex_storage))
	for wi in 0 ..< workers {
		if created[wi] {
			pthread_join(threads[wi], nil)
		}
	}
	pthread_mutex_destroy(rawptr(&ctx.mutex_storage))
	pthread_cond_destroy(rawptr(&ctx.cond_storage))
	types.read_journal_hook = nil
	delete(threads)
	delete(created)
	t_pool = time.duration_milliseconds(time.tick_diff(t_par0, time.tick_now())) - t_classify
	if debug {
		pure_n := 0
		for &r in ctx.results {
			if r.done {
				pure_n += 1
			}
		}
		fmt.eprintfln("parcheck: %d candidates, %d accepted pure, %d fell back (classify %.1f ms, pool %.1f ms, %d const entries)", len(ctx.jobs), pure_n, len(ctx.jobs) - pure_n, t_classify, t_pool, len(const_env.entries))
	}
	// ctx.results ownership passes to the caller.
	results := ctx.results
	ctx.results = nil
	return results
}

@(private)
par_free_results :: proc(results: []Par_Result) {
	if results == nil {
		return
	}
	for &r in results {
		delete(r.diags)
		delete(r.discoveries)
	}
	delete(results)
}
