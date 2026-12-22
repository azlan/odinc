// Persistent daemon session: export and import of the whole checker session
// (the checked program, the type table and the const/template/group tables
// that incremental re-checks need).
//
// The format is private to one compiler build. Every AST pointer the session
// holds is stored as a declaration identity (name and source position) and
// re-attached to the freshly parsed file on import: the file is deterministic
// for the same source closure, and a missing identity aborts the import
// instead of leaving a dangling or nil pointer behind.
package sema

import "core:fmt"
import big "core:math/big"
import "core:slice"
import "core:time"
import "../ast"
import "../diag"
import "../checked"
import "../persist"
import "../strtab"
import "../types"

// session_io_debug makes a refused session import explain itself. The driver
// sets it from ODINC_DEBUG_SESSION; it never affects behavior.
session_io_debug: bool

// session_export writes the session state. The AST file is not stored: it is
// reparsed by the importer. Returns false when some part of the session has no
// faithful representation (the caller falls back to a full check).
session_export :: proc(s: ^Session, w: ^persist.Writer, table_data_out: ^[]u8 = nil) -> bool {
	return session_export_impl(s, w, table_data_out, nil, nil, nil)
}

// session_export_delta is session_export with dirty-only procedure records:
// procs whose changed flag is false are copied byte-for-byte from the
// previous payload at prev_ranges[i] (see checked.program_export).
// `table_override`, when non-empty, must be the previous entry's type-table
// bytes verified to reconstruct this table on import
// (session_table_export_matches): they are written verbatim instead of
// re-exporting, and table_data_out is left nil (the bytes are borrowed).
session_export_delta :: proc(s: ^Session, w: ^persist.Writer, table_data_out: ^[]u8, prev_payload: []u8, prev_ranges: [][2]int, changed: []bool, table_override: []u8 = nil) -> bool {
	return session_export_impl(s, w, table_data_out, prev_payload, prev_ranges, changed, table_override)
}

@(private)
session_export_impl :: proc(s: ^Session, w: ^persist.Writer, table_data_out: ^[]u8, prev_payload: []u8, prev_ranges: [][2]int, changed: []bool, table_override: []u8 = nil) -> bool {
	if s == nil || s.file == nil {
		return false
	}
	// Mapping between AST declarations and checked procedures comes first:
	// the checked program's borrowed default expressions are resolved
	// through it.
	persist.put_u32(w, u32(len(s.proc_index_of_apd)))
	for v in s.proc_index_of_apd {
		persist.put_int(w, v)
	}

	// Type table (canonical export data).
	if len(table_override) > 0 {
		// Verified to reconstruct this table by the caller: write the
		// previous entry's bytes (borrowed - table_data_out stays nil).
		persist.put_bytes(w, table_override)
	} else {
		tt_data, tt_err := types.export_table(&s.program.types, true)
		if tt_err != .None {
			if session_io_debug { fmt.eprintfln("session export: type table %v", tt_err) }
			return false
		}
		if table_data_out != nil {
			table_data_out^ = tt_data
		}
		// Proc-scope defer (an else-block defer would fire before the copy below).
		defer if table_data_out == nil { delete(tt_data) }
		persist.put_bytes(w, tt_data)
	}
	// Generic struct/union templates are AST-backed: the type table export
	// omits them and their evaluated data is stored here, next to the identity
	// of the declaration the importer re-attaches them to.
	persist.put_u32(w, u32(len(s.program.types.generic_structs)))
	for &g in s.program.types.generic_structs {
		persist.put_str(w, g.name)
		persist.put_bool(w, g.is_raw_union)
		persist.put_bool(w, g.is_packed)
		persist.put_bool(w, g.is_simple)
		persist.put_int(w, g.align_val)
		persist.put_int(w, g.min_field_align_val)
		persist.put_int(w, g.max_field_align_val)
	}
	persist.put_u32(w, u32(len(s.program.types.generic_unions)))
	for &u in s.program.types.generic_unions {
		persist.put_str(w, u.name)
	}

	if !checked.program_export(w, &s.program, s.file, s.proc_index_of_apd, prev_payload, prev_ranges, changed) {
		if session_io_debug { fmt.eprintln("session export: checked program") }
		return false
	}
	if !const_env_export(w, &s.const_env, s.file) {
		if session_io_debug { fmt.eprintln("session export: const env") }
		return false
	}
	persist.put_u32(w, u32(len(s.enum_infos)))
	for &ei in s.enum_infos {
		persist.put_int(w, ei.id)
		persist.put_u32(w, u32(len(ei.members)))
		for &m in ei.members {
			persist.put_str(w, m.name)
			persist.put_u64(w, m.value)
		}
	}
	persist.put_u32(w, u32(len(s.templates)))
	for &t in s.templates {
		persist.put_str(w, t.decl.name if t.decl != nil else "")
		persist.put_u32(w, u32(len(t.poly_names)))
		for pn in t.poly_names {
			persist.put_str(w, pn)
		}
	}
	persist.put_u32(w, u32(len(s.instantiations)))
	for &inst in s.instantiations {
		persist.put_int(w, inst.template)
		persist.put_u32(w, u32(len(inst.bounds)))
		for b in inst.bounds {
			persist.put_int(w, b)
		}
		persist.put_u32(w, u32(len(inst.int_bounds)))
		for ib in inst.int_bounds {
			persist.put_str(w, ib.name)
			persist.put_i64(w, i64(ib.value))
			persist.put_int(w, ib.type_id)
		}
		persist.put_u32(w, u32(len(inst.string_bounds)))
		for sb in inst.string_bounds {
			persist.put_str(w, sb.name)
			persist.put_str(w, sb.value)
		}
		persist.put_int(w, inst.proc_index)
	}
	persist.put_u32(w, u32(len(s.proc_groups)))
	for &g in s.proc_groups {
		persist.put_str(w, g.name)
		persist.put_bool(w, g.is_builtin_wrapper)
		persist.put_u32(w, u32(len(g.members)))
		for m in g.members {
			persist.put_int(w, m)
		}
	}
	persist.put_bool(w, s.reachable_only)
	persist.put_bool(w, s.full_entry_package)
	return true
}

// Session_Import_Env is the freshly parsed context a session is restored into.
Session_Import_Env :: struct {
	file:  ^ast.File,
	diags: ^diag.List,
	// When set, the type table's stored bytes are checked against a
	// fingerprint the caller already validated (the entry's raw type-table
	// hash): the identity import then reproduces a table whose normalized
	// fingerprint is known to match the entry's, without re-exporting it.
	check_type_table_raw: bool,
	type_table_raw_fp:    u64,
}

// session_import restores a session written by session_export. On failure the
// caller must destroy whatever was imported so far and run a full check;
// nothing here can be half-trusted.
session_import :: proc(s: ^Session, r: ^persist.Reader, env: Session_Import_Env) -> bool {
	if s == nil || env.file == nil {
		return false
	}
	file := env.file
	ix := ast_decl_index_make(file)
	defer ast_decl_index_destroy(&ix)
	t_prev := time.tick_now()
	Stage_Times :: struct {
		apd:     f64,
		types:   f64,
		program: f64,
		consts:  f64,
		tables:  f64,
	}
	st: Stage_Times
	lap :: proc(t_prev: ^time.Tick) -> f64 {
		now := time.tick_now()
		ms := time.duration_milliseconds(time.tick_diff(t_prev^, now))
		t_prev^ = now
		return ms
	}
	defer {
		if session_io_debug {
			fmt.eprintfln("session import stages: apd %.1f ms, type table %.1f ms, program %.1f ms, consts %.1f ms, session tables %.1f ms",
				st.apd, st.types, st.program, st.consts, st.tables)
		}
	}
	n_apd := int(persist.get_u32(r))
	if !r.ok || n_apd < 0 || n_apd > 1 << 24 {
		return false
	}
	s.proc_index_of_apd = make([]int, n_apd)
	for i in 0 ..< n_apd {
		s.proc_index_of_apd[i] = persist.get_int(r)
	}
	s.file = file
	st.apd = lap(&t_prev)

	tt_data := persist.get_bytes(r)
	if !r.ok || tt_data == nil {
		return false
	}
	defer delete(tt_data)
	if env.check_type_table_raw {
		raw: u64 = 0xcbf29ce484222325
		for b in tt_data {
			raw = (raw ~ u64(b)) * 0x100000001b3
		}
		if raw != env.type_table_raw_fp {
			if session_io_debug { fmt.eprintln("session import: type table raw fingerprint mismatch") }
			return false
		}
	}
	types.table_init(&s.program.types)
	if err := types.import_table(&s.program.types, tt_data, true, true); err != .None {
		if session_io_debug { fmt.eprintfln("session import: type table %v", err) }
		return false
	}
	if !restore_generic_templates(s, r, file) {
		if session_io_debug { fmt.eprintln("session import: generic templates") }
		return false
	}
	st.types = lap(&t_prev)

	if !checked.program_import(r, &s.program, file, s.proc_index_of_apd) {
		if session_io_debug { fmt.eprintln("session import: checked program") }
		return false
	}
	st.program = lap(&t_prev)
	if !const_env_import(r, &s.const_env, file, &ix, env.diags) {
		if session_io_debug { fmt.eprintln("session import: const env") }
		return false
	}
	st.consts = lap(&t_prev)
	n_enums := int(persist.get_u32(r))
	if !r.ok || n_enums < 0 || n_enums > 1 << 24 {
		return false
	}
	s.enum_infos = make([dynamic]Enum_Info, n_enums)
	for i in 0 ..< n_enums {
		s.enum_infos[i].id = types.ID(persist.get_int(r))
		n := int(persist.get_u32(r))
		if !r.ok || n < 0 || n > 1 << 24 {
			return false
		}
		s.enum_infos[i].members = make([dynamic]Enum_Member_Info, n)
		for j in 0 ..< n {
			s.enum_infos[i].members[j].name = persist.get_str(r)
			s.enum_infos[i].members[j].value = persist.get_u64(r)
		}
	}
	n_templates := int(persist.get_u32(r))
	if !r.ok || n_templates < 0 || n_templates > 1 << 24 {
		return false
	}
	s.templates = make([dynamic]Generic_Template, n_templates)
	for i in 0 ..< n_templates {
		name := persist.get_str(r)
		n := int(persist.get_u32(r))
		if !r.ok || n < 0 || n > 1 << 24 {
			return false
		}
		s.templates[i].decl = find_ast_proc(file, &ix, name)
		if s.templates[i].decl == nil && name != "" {
			return false
		}
		s.templates[i].poly_names = make([dynamic]string, n)
		for j in 0 ..< n {
			s.templates[i].poly_names[j] = persist.get_str(r)
		}
	}
	n_insts := int(persist.get_u32(r))
	if !r.ok || n_insts < 0 || n_insts > 1 << 24 {
		return false
	}
	s.instantiations = make([dynamic]Instantiation, n_insts)
	for i in 0 ..< n_insts {
		inst := &s.instantiations[i]
		inst.template = persist.get_int(r)
		nb := int(persist.get_u32(r))
		if !r.ok || nb < 0 || nb > 1 << 24 {
			return false
		}
		if nb > 0 {
			inst.bounds = make([]types.ID, nb)
			for j in 0 ..< nb {
				inst.bounds[j] = types.ID(persist.get_int(r))
			}
		}
		nib := int(persist.get_u32(r))
		if !r.ok || nib < 0 || nib > 1 << 24 {
			return false
		}
		if nib > 0 {
			inst.int_bounds = make([]Int_Bound, nib)
			for j in 0 ..< nib {
				inst.int_bounds[j].name = persist.get_str(r)
				inst.int_bounds[j].value = int(persist.get_i64(r))
				inst.int_bounds[j].type_id = types.ID(persist.get_int(r))
			}
		}
		nsb := int(persist.get_u32(r))
		if !r.ok || nsb < 0 || nsb > 1 << 24 {
			return false
		}
		if nsb > 0 {
			inst.string_bounds = make([]String_Bound, nsb)
			for j in 0 ..< nsb {
				inst.string_bounds[j].name = persist.get_str(r)
				inst.string_bounds[j].value = persist.get_str(r)
			}
		}
		inst.proc_index = persist.get_int(r)
	}
	n_groups := int(persist.get_u32(r))
	if !r.ok || n_groups < 0 || n_groups > 1 << 24 {
		return false
	}
	s.proc_groups = make([dynamic]Proc_Group_Info, n_groups)
	for i in 0 ..< n_groups {
		g := &s.proc_groups[i]
		g.name = persist.get_str(r)
		g.is_builtin_wrapper = persist.get_bool(r)
		n := int(persist.get_u32(r))
		if !r.ok || n < 0 || n > 1 << 24 {
			return false
		}
		g.members = make([dynamic]int, n)
		for j in 0 ..< n {
			g.members[j] = persist.get_int(r)
		}
	}
	s.reachable_only = persist.get_bool(r)
	s.full_entry_package = persist.get_bool(r)
	st.tables = lap(&t_prev)
	if !r.ok {
		if session_io_debug { fmt.eprintln("session import: trailing data") }
		return false
	}
	// Rebuild the derived tables exactly as a check leaves them.
	init_enum_member_maps(&s.const_env)
	return true
}

// Ast_Decl_Index answers the by-identity AST lookups the session import
// performs per stored entry. A linear scan per lookup is quadratic in the
// declaration count (OLS: thousands of consts and templates); the index is
// built once per import.
@(private)
Ast_Decl_Index :: struct {
	// First declaration with a name (the scan returns the first match).
	procs:  map[string]int,
	// Declarations by (name, position): the first one wins, like the scan.
	consts: map[Const_Decl_Id]int,
}

// Const_Decl_Id names one declaration of the flattened file by name and
// position: both are deterministic for a fixed source closure.
Const_Decl_Id :: struct {
	name: string,
	pos:  int,
}

@(private)
ast_decl_index_make :: proc(file: ^ast.File) -> Ast_Decl_Index {
	ix: Ast_Decl_Index
	if file == nil {
		return ix
	}
	ix.procs = make(map[string]int, len(file.procs))
	for &p, i in file.procs {
		if _, ok := ix.procs[p.name]; !ok {
			ix.procs[p.name] = i
		}
	}
	ix.consts = make(map[Const_Decl_Id]int, len(file.consts))
	for &cd, i in file.consts {
		id := Const_Decl_Id{name = cd.name, pos = cd.pos}
		if _, ok := ix.consts[id]; !ok {
			ix.consts[id] = i
		}
	}
	return ix
}

@(private)
ast_decl_index_destroy :: proc(ix: ^Ast_Decl_Index) {
	delete(ix.procs)
	delete(ix.consts)
	ix^ = {}
}

@(private)
find_ast_proc :: proc(file: ^ast.File, ix: ^Ast_Decl_Index, name: string) -> ^ast.Proc {
	if file == nil || name == "" {
		return nil
	}
	if i, ok := ix.procs[name]; ok && i < len(file.procs) {
		return &file.procs[i]
	}
	return nil
}

@(private)
find_ast_const :: proc(file: ^ast.File, ix: ^Ast_Decl_Index, id: Const_Decl_Id) -> ^ast.Const_Decl {
	if file == nil {
		return nil
	}
	if i, ok := ix.consts[id]; ok && i < len(file.consts) {
		return &file.consts[i]
	}
	return nil
}

@(private)
put_cv :: proc(w: ^persist.Writer, v: Const_Value) {
	persist.put_int(w, v.type)
	persist.put_u64(w, v.int_value)
	persist.put_u64(w, v.int_hi)
	persist.put_bool(w, v.int_wide)
	persist.put_bool(w, v.bool_value)
	persist.put_f64(w, v.float_value)
	persist.put_bool(w, v.float_rounded)
	put_cv_rat(w, v.exact)
	put_cv_rat(w, v.imag_exact)
	put_cv_rat(w, v.j_exact)
	put_cv_rat(w, v.k_exact)
	persist.put_f64(w, v.imag_value)
	persist.put_f64(w, v.j_value)
	persist.put_f64(w, v.k_value)
	persist.put_bytes(w, v.string_bytes)
	persist.put_bytes(w, v.bytes)
}

@(private)
put_cv_rat :: proc(w: ^persist.Writer, r: ^big.Rat) {
	persist.put_bool(w, r != nil)
	if r == nil {
		return
	}
	a_str, _ := big.int_to_string(&r.a)
	b_str, _ := big.int_to_string(&r.b)
	persist.put_str(w, a_str)
	persist.put_str(w, b_str)
}

@(private)
get_cv_rat :: proc(r: ^persist.Reader) -> ^big.Rat {
	if !persist.get_bool(r) {
		return nil
	}
	as := persist.get_str(r)
	bs := persist.get_str(r)
	a, b: big.Int
	big.string_to_int(&a, as, 10)
	big.string_to_int(&b, bs, 10)
	rr := new(big.Rat)
	big.rat_set_frac_int(rr, &a, &b)
	return rr
}

// get_cv copies the stored payload and registers the copies as owned strings
// of the environment, so the session's destructor frees them like a checked one.
@(private)
get_cv :: proc(r: ^persist.Reader, env: ^Const_Env) -> Const_Value {
	v: Const_Value
	v.type = types.ID(persist.get_int(r))
	v.int_value = persist.get_u64(r)
	v.int_hi = persist.get_u64(r)
	v.int_wide = persist.get_bool(r)
	v.bool_value = persist.get_bool(r)
	v.float_value = persist.get_f64(r)
	v.float_rounded = persist.get_bool(r)
	v.exact = get_cv_rat(r)
	v.imag_exact = get_cv_rat(r)
	v.j_exact = get_cv_rat(r)
	v.k_exact = get_cv_rat(r)
	v.imag_value = persist.get_f64(r)
	v.j_value = persist.get_f64(r)
	v.k_value = persist.get_f64(r)
	v.string_bytes = persist.get_bytes(r)
	if v.string_bytes != nil {
		append_fast(&env.owned_strings, v.string_bytes)
	}
	v.bytes = persist.get_bytes(r)
	if v.bytes != nil {
		append_fast(&env.owned_strings, v.bytes)
	}
	return v
}

@(private)
const_env_export :: proc(w: ^persist.Writer, env: ^Const_Env, file: ^ast.File) -> bool {
	if env == nil {
		persist.put_u32(w, 0)
		return true
	}
	// Groups carry AST condition pointers; they are rebuilt on import from the
	// group's candidate declarations, so only the candidate identities are
	// stored.
	if len(env.when_nested_groups) > 0 {
		for &grp in env.when_nested_groups {
			if grp.cond != nil && len(grp.candidates) == 0 {
				return false
			}
		}
	}
	persist.put_u32(w, u32(len(env.entries)))
	for &e in env.entries {
		if e.decl == nil {
			return false
		}
		persist.put_str(w, e.decl.name)
		persist.put_int(w, e.decl.pos)
		persist.put_u32(w, u32(e.state))
		put_cv(w, e.value)
		persist.put_int(w, e.fail_count)
		persist.put_bool(w, e.when_checked)
		persist.put_bool(w, e.when_active)
		persist.put_str(w, e.intrinsic_base)
	}
	persist.put_u32(w, u32(len(env.when_nested_groups)))
	for &grp in env.when_nested_groups {
		persist.put_str(w, grp.gname)
		persist.put_u32(w, u32(len(grp.candidates)))
		for cd in grp.candidates {
			if cd == nil {
				return false
			}
			persist.put_str(w, cd.name)
			persist.put_int(w, cd.pos)
		}
	}
	persist.put_u32(w, u32(len(env.nested_overrides)))
	for &o in env.nested_overrides {
		if o.decl == nil {
			return false
		}
		persist.put_str(w, o.name)
		persist.put_str(w, o.decl.name)
		persist.put_int(w, o.decl.pos)
	}
	persist.put_u32(w, u32(len(env.global_consts)))
	gc_keys := make([]string, len(env.global_consts))
	defer delete(gc_keys)
	{
		i := 0
		for k in env.global_consts {
			gc_keys[i] = k
			i += 1
		}
	}
	slice.sort(gc_keys)
	for k in gc_keys {
		persist.put_str(w, k)
		put_cv(w, env.global_consts[k])
	}
	return true
}

@(private)
const_env_import :: proc(r: ^persist.Reader, env: ^Const_Env, file: ^ast.File, ix: ^Ast_Decl_Index, diags: ^diag.List) -> bool {
	env^ = {}
	env.ast_file = file
	env.diags = diags
	n_entries := int(persist.get_u32(r))
	if !r.ok || n_entries < 0 || n_entries > 1 << 24 {
		return false
	}
	env.entries = make([dynamic]Const_Entry, n_entries)
	for i in 0 ..< n_entries {
		e := &env.entries[i]
		name := persist.get_str(r)
		pos := persist.get_int(r)
		e.decl = find_ast_const(file, ix, Const_Decl_Id{name = name, pos = pos})
		if e.decl == nil {
			return false
		}
		e.state = Const_State(persist.get_u32(r))
		e.value = get_cv(r, env)
		e.fail_count = persist.get_int(r)
		e.when_checked = persist.get_bool(r)
		e.when_active = persist.get_bool(r)
		e.intrinsic_base = persist.get_str(r)
	}
	// Rebuild the per-name index in entry order (first wins, like insertion).
	strtab.init(&env.entry_indices_by_name, n_entries)
	for &e, i in env.entries {
		if p := strtab.get_ptr(&env.entry_indices_by_name, e.decl.name); p != nil {
			append_fast(&p.list, i)
		} else {
			ne := Const_Name_Entry{first = i}
			append_fast(&ne.list, i)
			_, _ = strtab.set(&env.entry_indices_by_name, e.decl.name, ne)
		}
	}
	n_groups := int(persist.get_u32(r))
	if !r.ok || n_groups < 0 || n_groups > 1 << 24 {
		return false
	}
	if n_groups > 0 {
		env.when_nested_groups = make([dynamic]When_Nested_Group, 0, n_groups)
		for _ in 0 ..< n_groups {
			gname := persist.get_str(r)
			n_cand := int(persist.get_u32(r))
			if !r.ok || n_cand < 0 || n_cand > 1 << 24 {
				return false
			}
			grp := When_Nested_Group{gname = gname}
			for _ in 0 ..< n_cand {
				name := persist.get_str(r)
				pos := persist.get_int(r)
				cd := find_ast_const(file, ix, Const_Decl_Id{name = name, pos = pos})
				if cd == nil {
					return false
				}
				append_fast(&grp.candidates, cd)
			}
			if len(grp.candidates) > 0 {
				grp.cond = grp.candidates[0].when_cond
			}
			append_fast(&env.when_nested_groups, grp)
		}
	}
	n_over := int(persist.get_u32(r))
	if !r.ok || n_over < 0 || n_over > 1 << 24 {
		return false
	}
	if n_over > 0 {
		env.nested_overrides = make([dynamic]Nested_Override, 0, n_over)
		env.nested_override_index = make(map[string]int, n_over)
		for _ in 0 ..< n_over {
			o := Nested_Override{name = persist.get_str(r)}
			name := persist.get_str(r)
			pos := persist.get_int(r)
			o.decl = find_ast_const(file, ix, Const_Decl_Id{name = name, pos = pos})
			if o.decl == nil {
				return false
			}
			env.nested_override_index[o.name] = len(env.nested_overrides)
			append_fast(&env.nested_overrides, o)
		}
	}
	n_gc := int(persist.get_u32(r))
	if !r.ok || n_gc < 0 || n_gc > 1 << 24 {
		return false
	}
	if n_gc > 0 {
		env.global_consts = make(map[string]Const_Value, n_gc)
		for _ in 0 ..< n_gc {
			k := persist.get_str(r)
			env.global_consts[k] = get_cv(r, env)
		}
	}
	return r.ok
}

// restore_generic_templates re-creates the AST-backed generic struct/union
// templates the type table export omits. Their evaluated layout values come
// from the payload; everything else is re-derived from the declaration, which
// is deterministic for the same source closure.
@(private)
restore_generic_templates :: proc(s: ^Session, r: ^persist.Reader, file: ^ast.File) -> bool {
	n_gs := int(persist.get_u32(r))
	if !r.ok || n_gs < 0 || n_gs > 1 << 24 {
		return false
	}
	tt := &s.program.types
	for _ in 0 ..< n_gs {
		name := persist.get_str(r)
		is_raw_union := persist.get_bool(r)
		is_packed := persist.get_bool(r)
		is_simple := persist.get_bool(r)
		align_val := persist.get_int(r)
		min_align := persist.get_int(r)
		max_align := persist.get_int(r)
		sd: ^ast.Struct_Decl
		for &d in file.structs {
			if d.name == name {
				sd = &d
				break
			}
		}
		if sd == nil {
			return false
		}
		gfields := make([]types.Generic_Field, len(sd.fields))
		for f, fi in sd.fields {
			gfields[fi] = types.Generic_Field{name = f.name, name_pos = f.name_pos, type_expr = f.type_expr, is_using = f.is_using, is_subtype = f.is_subtype, tag = f.tag}
		}
		append_fast(&tt.generic_structs, types.Generic_Struct_Info{
			name = name,
			is_raw_union = is_raw_union,
			is_packed = is_packed,
			is_simple = is_simple,
			align_val = align_val,
			min_field_align_val = min_align,
			max_field_align_val = max_align,
			poly_names = sd.poly_names,
			poly_defaults = sd.poly_defaults,
			poly_constraints = sd.poly_constraints,
			fields = gfields,
		})
	}
	n_gu := int(persist.get_u32(r))
	if !r.ok || n_gu < 0 || n_gu > 1 << 24 {
		return false
	}
	for _ in 0 ..< n_gu {
		name := persist.get_str(r)
		ud: ^ast.Union_Decl
		for &d in file.unions {
			if d.name == name {
				ud = &d
				break
			}
		}
		if ud == nil {
			return false
		}
		append_fast(&tt.generic_unions, types.Generic_Union_Info{name = name, poly_names = ud.poly_names, no_nil = ud.no_nil, shared_nil = ud.shared_nil, variants = ud.variants})
	}
	return true
}

// ---------------------------------------------------------------------------
// Type-table export verification (save-side reuse)
// ---------------------------------------------------------------------------
//
// The type table is the single largest fixed cost of a save (its export is a
// long walk over every info, struct, proc type, union and intern map), yet it
// changes rarely: a body edit that adds no new type must still write the
// table into the entry. A save can write the previous entry's table bytes
// verbatim - and skip the export - exactly when a resume from those bytes
// would reconstruct the table the session holds now: the entry is then what
// the resume would have accepted anyway, so every load-side validation
// (payload checksum, raw table fingerprint, identity import) is unchanged.
//
// session_table_export_matches decides that. It replays the export format
// (types/export.odin) against the table, compares every exported field, and
// mirrors the importer's normalization for the maps (see the map readers):
//
//   - the stored format version must be the one this mirror was written
//     against (a future export format change is refused until the mirror is
//     updated, never silently accepted);
//   - every array section count must equal the table's own length;
//   - every map is parsed like the importer parses it (duplicates collapse),
//     normalized by the importer's rule for that map, and must then equal
//     the table's map;
//   - the walk must consume the stored bytes exactly (an added trailing
//     section desynchronizes it).
//
// A wrong "true" would let a resumed session restore a table the checked
// trees were not checked against, so the mirror is deliberately strict: any
// doubt is a "false" and the caller pays the real export.

// SESSION_TABLE_EXPORT_VERSION is the export format version the mirror below
// was written against. types.EXPORT_FORMAT_VERSION is checked against it, so
// a format bump disables the reuse until this verifier is updated.
@(private)
SESSION_TABLE_EXPORT_VERSION :: u16(3)

@(private)
tr_id :: proc(r: ^persist.Reader) -> types.ID {
	return types.ID(i32(persist.get_u32(r)))
}

// Map readers mirror the importer's map restore exactly, because the reuse
// decision is "would importing the stored bytes leave this table?". The
// stored entries are parsed into a scratch map first (the importer parses
// them into its own map, so a duplicated key collapses the same way), then
// the importer's rule for that map is applied:
//   - intern maps (restore_map_id_id / restore_map_int_id) drop values
//     outside [0, n_infos);
//   - string -> ID maps (restore_map_string_id) remap values through the
//     identity remap, which turns anything past the stored infos into
//     types.INVALID;
//   - the remaining maps are merged as-is into the pristine table.
// The result must equal the table's map: same count and every entry.
@(private)
tr_map_string_id :: proc(r: ^persist.Reader, m: map[string]types.ID, n_infos: int) -> bool {
	n := int(persist.get_u32(r))
	// Every map entry is at least 8 bytes: bound the count by the remaining
	// input before allocating a scratch map from it.
	if !r.ok || n < 0 || n > (len(r.data) - r.off) / 8 {
		return false
	}
	tmp := make(map[string]types.ID, n)
	defer delete(tmp)
	for _ in 0 ..< n {
		k := persist.get_str_view(r)
		v := tr_id(r)
		if !r.ok { return false }
		tmp[k] = v
	}
	if len(tmp) != len(m) {
		return false
	}
	for k, v in tmp {
		mapped := v
		if mapped >= 0 && int(mapped) >= n_infos {
			mapped = types.INVALID
		}
		if mv, ok := m[k]; !ok || mv != mapped { return false }
	}
	return true
}

@(private)
tr_map_id_id :: proc(r: ^persist.Reader, m: map[types.ID]types.ID, n_infos: int) -> bool {
	n := int(persist.get_u32(r))
	// Every map entry is at least 8 bytes: bound the count by the remaining
	// input before allocating a scratch map from it.
	if !r.ok || n < 0 || n > (len(r.data) - r.off) / 8 {
		return false
	}
	tmp := make(map[types.ID]types.ID, n)
	defer delete(tmp)
	for _ in 0 ..< n {
		k := tr_id(r)
		v := tr_id(r)
		if !r.ok { return false }
		tmp[k] = v
	}
	kept := 0
	for k, v in tmp {
		if v >= 0 && int(v) < n_infos {
			kept += 1
			if mv, ok := m[k]; !ok || mv != v { return false }
		}
	}
	return kept == len(m)
}

@(private)
tr_map_int_id :: proc(r: ^persist.Reader, m: map[int]types.ID, n_infos: int) -> bool {
	n := int(persist.get_u32(r))
	// Every map entry is at least 8 bytes: bound the count by the remaining
	// input before allocating a scratch map from it.
	if !r.ok || n < 0 || n > (len(r.data) - r.off) / 8 {
		return false
	}
	tmp := make(map[int]types.ID, n)
	defer delete(tmp)
	for _ in 0 ..< n {
		k := persist.get_int(r)
		v := tr_id(r)
		if !r.ok { return false }
		tmp[k] = v
	}
	kept := 0
	for k, v in tmp {
		if v >= 0 && int(v) < n_infos {
			kept += 1
			if mv, ok := m[k]; !ok || mv != v { return false }
		}
	}
	return kept == len(m)
}

@(private)
tr_map_string_int :: proc(r: ^persist.Reader, m: map[string]int) -> bool {
	n := int(persist.get_u32(r))
	// Every map entry is at least 8 bytes: bound the count by the remaining
	// input before allocating a scratch map from it.
	if !r.ok || n < 0 || n > (len(r.data) - r.off) / 8 {
		return false
	}
	tmp := make(map[string]int, n)
	defer delete(tmp)
	for _ in 0 ..< n {
		k := persist.get_str_view(r)
		v := persist.get_int(r)
		if !r.ok { return false }
		tmp[k] = v
	}
	if len(tmp) != len(m) {
		return false
	}
	for k, v in tmp {
		if mv, ok := m[k]; !ok || mv != v { return false }
	}
	return true
}

@(private)
tr_map_string_string :: proc(r: ^persist.Reader, m: map[string]string) -> bool {
	n := int(persist.get_u32(r))
	// Every map entry is at least 8 bytes: bound the count by the remaining
	// input before allocating a scratch map from it.
	if !r.ok || n < 0 || n > (len(r.data) - r.off) / 8 {
		return false
	}
	tmp := make(map[string]string, n)
	defer delete(tmp)
	for _ in 0 ..< n {
		k := persist.get_str_view(r)
		v := persist.get_str_view(r)
		if !r.ok { return false }
		tmp[k] = v
	}
	if len(tmp) != len(m) {
		return false
	}
	for k, v in tmp {
		if mv, ok := m[k]; !ok || mv != v { return false }
	}
	return true
}

@(private)
tr_map_string_u64 :: proc(r: ^persist.Reader, m: map[string]u64) -> bool {
	n := int(persist.get_u32(r))
	// Every map entry is at least 8 bytes: bound the count by the remaining
	// input before allocating a scratch map from it.
	if !r.ok || n < 0 || n > (len(r.data) - r.off) / 8 {
		return false
	}
	tmp := make(map[string]u64, n)
	defer delete(tmp)
	for _ in 0 ..< n {
		k := persist.get_str_view(r)
		v := persist.get_u64(r)
		if !r.ok { return false }
		tmp[k] = v
	}
	if len(tmp) != len(m) {
		return false
	}
	for k, v in tmp {
		if mv, ok := m[k]; !ok || mv != v { return false }
	}
	return true
}

@(private)
tr_map_id_members :: proc(r: ^persist.Reader, m: map[types.ID][]types.Anon_Enum_Member, n_infos: int) -> bool {
	n := int(persist.get_u32(r))
	// Every map entry is at least 8 bytes: bound the count by the remaining
	// input before allocating a scratch map from it.
	if !r.ok || n < 0 || n > (len(r.data) - r.off) / 8 {
		return false
	}
	tmp := make(map[types.ID][]types.Anon_Enum_Member, n)
	defer {
		for _, members in tmp {
			delete(members)
		}
		delete(tmp)
	}
	for _ in 0 ..< n {
		k := tr_id(r)
		cnt := int(persist.get_u32(r))
		if !r.ok || cnt < 0 { return false }
		members := make([]types.Anon_Enum_Member, cnt)
		for j in 0 ..< cnt {
			members[j].name = persist.get_str_view(r)
			members[j].value = persist.get_u64(r)
			if !r.ok {
				delete(members)
				return false
			}
		}
		if old, ok := tmp[k]; ok {
			delete(old)
		}
		tmp[k] = members
	}
	if len(tmp) != len(m) {
		return false
	}
	for k, members in tmp {
		mapped := k
		if mapped >= 0 && int(mapped) >= n_infos {
			mapped = types.INVALID
		}
		// The importer refuses a key that remaps to INVALID.
		if mapped == types.INVALID {
			return false
		}
		existing, ok := m[mapped]
		if !ok || len(existing) != len(members) { return false }
		for i in 0 ..< len(members) {
			if existing[i].name != members[i].name || existing[i].value != members[i].value {
				return false
			}
		}
	}
	return true
}

@(private)
tr_info :: proc(r: ^persist.Reader, info: types.Info) -> bool {
	if persist.get_u8(r) != u8(info.kind) { return false }
	if persist.get_int(r) != info.size { return false }
	if persist.get_int(r) != info.align { return false }
	if tr_id(r) != info.elem { return false }
	if tr_id(r) != info.key_elem { return false }
	if tr_id(r) != info.map_entry { return false }
	if persist.get_int(r) != info.array_len { return false }
	if persist.get_bool(r) != info.is_sparse { return false }
	if persist.get_i64(r) != info.enum_min_value { return false }
	if persist.get_i64(r) != info.enum_max_value { return false }
	if persist.get_i64(r) != info.bitset_lower { return false }
	if persist.get_i64(r) != info.bitset_upper { return false }
	if persist.get_u8(r) != info.string_encoding { return false }
	if persist.get_int(r) != info.mat_rows { return false }
	if persist.get_int(r) != info.mat_cols { return false }
	if persist.get_bool(r) != info.mat_row_major { return false }
	if persist.get_bool(r) != info.is_fixed_cap { return false }
	if persist.get_u8(r) != info.soa_kind { return false }
	if persist.get_int(r) != info.struct_index { return false }
	if persist.get_int(r) != info.proc_index { return false }
	if persist.get_int(r) != info.union_index { return false }
	if persist.get_str_view(r) != info.name { return false }
	if persist.get_bool(r) != info.is_enum { return false }
	if persist.get_bool(r) != info.is_distinct { return false }
	if persist.get_bool(r) != info.is_rune { return false }
	if persist.get_u8(r) != info.endian { return false }
	return r.ok
}

@(private)
tr_struct_data :: proc(r: ^persist.Reader, sd: types.Struct_Data) -> bool {
	n := int(persist.get_u32(r))
	if !r.ok || n != len(sd.fields) {
		return false
	}
	for i in 0 ..< n {
		f := sd.fields[i]
		if persist.get_str_view(r) != f.name { return false }
		if tr_id(r) != f.type { return false }
		if persist.get_int(r) != f.offset { return false }
		if persist.get_bool(r) != f.is_using { return false }
		if persist.get_bool(r) != f.is_subtype { return false }
		if persist.get_str_view(r) != f.tag { return false }
		if persist.get_u16(r) != f.bit_offset { return false }
		if persist.get_u16(r) != f.bit_width { return false }
	}
	if persist.get_int(r) != sd.size { return false }
	if persist.get_int(r) != sd.align { return false }
	if persist.get_bool(r) != sd.complete { return false }
	if persist.get_bool(r) != sd.is_raw_union { return false }
	if persist.get_bool(r) != sd.is_packed { return false }
	if persist.get_bool(r) != sd.is_simple { return false }
	if persist.get_int(r) != sd.align_override { return false }
	if persist.get_bool(r) != sd.is_bit_field { return false }
	if tr_id(r) != sd.bit_backing { return false }
	return r.ok
}

@(private)
tr_proc_data :: proc(r: ^persist.Reader, pd: types.Proc_Data) -> bool {
	n := int(persist.get_u32(r))
	if !r.ok || n != len(pd.params) {
		return false
	}
	for i in 0 ..< n {
		if tr_id(r) != pd.params[i] { return false }
	}
	n = int(persist.get_u32(r))
	if !r.ok || n != len(pd.returns) {
		return false
	}
	for i in 0 ..< n {
		if tr_id(r) != pd.returns[i] { return false }
	}
	n = int(persist.get_u32(r))
	if !r.ok || n != len(pd.param_names) {
		return false
	}
	for i in 0 ..< n {
		if persist.get_str_view(r) != pd.param_names[i] { return false }
	}
	if persist.get_bool(r) != pd.is_variadic { return false }
	if persist.get_bool(r) != pd.is_contextless { return false }
	if tr_id(r) != pd.variadic_elem { return false }
	if persist.get_int(r) != pd.variadic_index { return false }
	if persist.get_bool(r) != pd.is_never { return false }
	return r.ok
}

@(private)
tr_union_data :: proc(r: ^persist.Reader, ud: types.Union_Data) -> bool {
	n := int(persist.get_u32(r))
	if !r.ok || n != len(ud.variants) {
		return false
	}
	for i in 0 ..< n {
		if tr_id(r) != ud.variants[i] { return false }
	}
	if persist.get_int(r) != ud.size { return false }
	if persist.get_int(r) != ud.align { return false }
	if persist.get_int(r) != ud.data_size { return false }
	if persist.get_int(r) != ud.tag_offset { return false }
	if persist.get_int(r) != ud.tag_size { return false }
	if persist.get_bool(r) != ud.no_nil { return false }
	if persist.get_bool(r) != ud.shared_nil { return false }
	if persist.get_bool(r) != ud.complete { return false }
	return r.ok
}

// session_table_export_matches reports whether importing `data` would
// reconstruct this table (see the block comment above). It never mutates the
// table; it allocates only scratch maps for the map sections.
session_table_export_matches :: proc(t: ^types.Table, data: []u8) -> bool {
	if t == nil || len(data) == 0 {
		return false
	}
	// The mirror below describes one format version: after a bump it must be
	// updated, and until then every reuse is refused.
	if types.EXPORT_FORMAT_VERSION != SESSION_TABLE_EXPORT_VERSION {
		return false
	}
	r := persist.reader_make(data)
	for b in types.EXPORT_MAGIC {
		if persist.get_u8(&r) != b {
			return false
		}
	}
	if persist.get_u16(&r) != SESSION_TABLE_EXPORT_VERSION {
		return false
	}
	if persist.get_u16(&r) != 0 { // flags
		return false
	}
	n_infos := int(persist.get_u32(&r))
	if !r.ok || n_infos != len(t.infos) {
		return false
	}
	for i in 0 ..< n_infos {
		if !tr_info(&r, t.infos[i]) {
			return false
		}
	}
	n_structs := int(persist.get_u32(&r))
	if !r.ok || n_structs != len(t.structs) {
		return false
	}
	for i in 0 ..< n_structs {
		if !tr_struct_data(&r, t.structs[i]) {
			return false
		}
	}
	n_proc_types := int(persist.get_u32(&r))
	if !r.ok || n_proc_types != len(t.proc_types) {
		return false
	}
	for i in 0 ..< n_proc_types {
		if !tr_proc_data(&r, t.proc_types[i]) {
			return false
		}
	}
	n_unions := int(persist.get_u32(&r))
	if !r.ok || n_unions != len(t.unions) {
		return false
	}
	for i in 0 ..< n_unions {
		if !tr_union_data(&r, t.unions[i]) {
			return false
		}
	}
	n_proc_infos := int(persist.get_u32(&r))
	if !r.ok || n_proc_infos != len(t.proc_infos) {
		return false
	}
	for i in 0 ..< n_proc_infos {
		if tr_id(&r) != t.proc_infos[i] {
			return false
		}
	}
	if !tr_map_string_id(&r, t.aliases, n_infos) { return false }
	if !tr_map_string_id(&r, t.named_ids, n_infos) { return false }
	if !tr_map_string_id(&r, t.suffix_ids, n_infos) { return false }
	if !tr_map_id_id(&r, t.pointer_ids, n_infos) { return false }
	if !tr_map_id_id(&r, t.multi_pointer_ids, n_infos) { return false }
	if !tr_map_id_id(&r, t.slice_ids, n_infos) { return false }
	if !tr_map_id_id(&r, t.dynamic_ids, n_infos) { return false }
	if !tr_map_int_id(&r, t.array_ids, n_infos) { return false }
	if !tr_map_int_id(&r, t.enum_array_ids, n_infos) { return false }
	if !tr_map_string_id(&r, t.bit_set_ids, n_infos) { return false }
	if !tr_map_int_id(&r, t.simd_ids, n_infos) { return false }
	if !tr_map_string_id(&r, t.matrix_ids, n_infos) { return false }
	if !tr_map_int_id(&r, t.map_ids, n_infos) { return false }
	if !tr_map_string_id(&r, t.anon_struct_shapes, n_infos) { return false }
	if !tr_map_string_int(&r, t.array_len_consts) { return false }
	if !tr_map_string_int(&r, t.const_array_lens) { return false }
	if !tr_map_string_string(&r, t.string_consts) { return false }
	if !tr_map_string_u64(&r, t.enum_member_values) { return false }
	if !tr_map_id_members(&r, t.anon_enum_members, n_infos) { return false }
	n_missing := int(persist.get_u32(&r))
	if !r.ok || n_missing != len(t.missing_member_positions) {
		return false
	}
	for i in 0 ..< n_missing {
		if persist.get_int(&r) != t.missing_member_positions[i] {
			return false
		}
	}
	return r.ok && r.off == len(data)
}

// session_prev_proc_ranges walks a previous session payload (as written by
// session_export) and returns the [start, end) byte ranges of its
// length-prefixed procedure records, in payload coordinates. It mirrors
// the export section order exactly and fails cleanly on any inconsistency;
// callers fall back to a full export when it does.
session_prev_proc_ranges :: proc(payload: []u8) -> (ranges: [][2]int, ok: bool) {
	r := persist.reader_make(payload)
	fail := proc(r: ^persist.Reader) -> bool { return !r.ok }
	skip_str :: proc(r: ^persist.Reader) {
		n := int(persist.get_u32(r))
		if n < 0 {
			r.ok = false
			return
		}
		persist.skip(r, n)
	}
	_ = fail
	n_apd := int(persist.get_u32(&r))
	if !r.ok || n_apd < 0 || n_apd > 1 << 24 {
		return nil, false
	}
	persist.skip(&r, n_apd * 8)
	tt_len := int(persist.get_u32(&r))
	if tt_len < 0 {
		return nil, false
	}
	persist.skip(&r, tt_len)
	n_gs := int(persist.get_u32(&r))
	if !r.ok || n_gs < 0 || n_gs > 1 << 24 {
		return nil, false
	}
	for _ in 0 ..< n_gs {
		skip_str(&r)
		// Three bools (1 byte each) plus three ints (8 bytes each), as
		// session_export writes them.
		persist.skip(&r, 3 + 24)
		if !r.ok { return nil, false }
	}
	n_gu := int(persist.get_u32(&r))
	if !r.ok || n_gu < 0 || n_gu > 1 << 24 {
		return nil, false
	}
	for _ in 0 ..< n_gu {
		skip_str(&r)
		if !r.ok { return nil, false }
	}
	// enum_names: int -> []string
	n_en := int(persist.get_u32(&r))
	if !r.ok || n_en < 0 || n_en > 1 << 24 {
		return nil, false
	}
	for _ in 0 ..< n_en {
		persist.skip(&r, 8)
		m := int(persist.get_u32(&r))
		if !r.ok || m < 0 || m > 1 << 24 { return nil, false }
		for _ in 0 ..< m {
			skip_str(&r)
			if !r.ok { return nil, false }
		}
	}
	// enum_values: int -> []u64 (pod slices)
	n_ev := int(persist.get_u32(&r))
	if !r.ok || n_ev < 0 || n_ev > 1 << 24 {
		return nil, false
	}
	for _ in 0 ..< n_ev {
		persist.skip(&r, 8)
		m := int(persist.get_u32(&r))
		if !r.ok || m < 0 || m > 1 << 24 { return nil, false }
		persist.skip(&r, m * 8)
		if !r.ok { return nil, false }
	}
	n_procs := int(persist.get_u32(&r))
	if !r.ok || n_procs < 0 || n_procs > 1 << 24 {
		return nil, false
	}
	out := make([dynamic][2]int, 0, n_procs)
	for i in 0 ..< n_procs {
		start := r.off
		rec_len := int(persist.get_u32(&r))
		if !r.ok || rec_len < 0 || rec_len > len(payload) - r.off {
			delete(out)
			return nil, false
		}
		append(&out, [2]int{start, r.off + rec_len})
		persist.skip(&r, rec_len)
		if !r.ok {
			delete(out)
			return nil, false
		}
	}
	return out[:], r.ok
}
