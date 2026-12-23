package x64

import checked "../../checked"
import types "../../types"
import elf "../../object/elf"
import ir "../../ir"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Incremental module emission. The daemon keeps the last Emitted_Module's
// sections plus a per-procedure index of where each procedure's bytes, fixups,
// relocations and data contributions live. A later request that only changed
// some procedure bodies replays the cached bytes for everything else and
// re-emits just the changed procedures, then patches fixups as usual.
//
// The cache is only used when the checked program's shape matches the cached
// one (same procedure/global/type counts, same reachable sets) and when the
// previous emit needed no shared hash/equality/map helpers; anything else
// falls back to a full emit, which also refreshes the cache.

@(private)
Span :: struct {
	lo: int,
	hi: int,
}

@(private)
Map_Entry :: struct {
	key: types.ID,
	val: int,
}

// Ti_Need is one type-info need justified by one procedure's body: the
// procedure index and the type it needs type info for. A replay recomputes a
// changed procedure's needs from its new body and drops the old ones, so it
// needs to know which procedure justified each cached need.
Ti_Need :: struct {
	proc_index: int,
	tid:        types.ID,
}

@(private)
Proc_Emit_Range :: struct {
	valid:               bool,
	// Identical-code-folding alias: 0 when this procedure has its own text,
	// otherwise representative index + 1. An aliased procedure has no text
	// of its own (its bytes were folded into the representative) and replays
	// by pointing its offset at the representative's.
	alias:               int,
	start:               int,
	end:                 int,
	call_fixups:         Span,
	proc_value_fixups:   Span,
	helper_call_fixups:  Span,
	hasher_value_fixups: Span,
	memcmp_fixups:       Span,
	bounds_fixups:       Span,
	relocations:         Span,
	ti_fixups:           Span,
	ti_table_relocs:     Span,
	map_info_fixups:     Span,
	map_cell_fixups:     Span,
	static_temp_fixups:  Span,
	deep_eq_fixups:      Span,
	rodata_proc_fixups:  Span,
	rodata:              Span,
	data:                Span,
}

@(private)
Emit_Lens :: struct {
	call_fixups:         int,
	proc_value_fixups:   int,
	helper_call_fixups:  int,
	hasher_value_fixups: int,
	memcmp_fixups:       int,
	bounds_fixups:       int,
	relocations:         int,
	ti_fixups:           int,
	ti_table_relocs:     int,
	map_info_fixups:     int,
	map_cell_fixups:     int,
	static_temp_fixups:  int,
	deep_eq_fixups:      int,
	rodata_proc_fixups:  int,
	rodata:              int,
	data:                int,
}

@(private)
Emit_Capture :: struct {
	entry:         Proc_Emit_Range,
	proc_ranges:   []Proc_Emit_Range,
	// Per procedure: it emitted at least one thread-local access (whose TLS
	// displacement is baked into the text without a relocation), and the span
	// of the TLS global list (module builder tls_used) it addressed.
	proc_tls:      []bool,
	proc_tls_globals: []Span,
	helpers_empty: bool,
	// The type-info needs split as in Emit_Cache: per-procedure needs (a full
	// emit records them during the reach walk, a replay replaces changed
	// procedures' entries with the walk of their new bodies) and the ones no
	// body justifies.
	ti_needs:      [dynamic]Ti_Need,
	other_ti_needs: []types.ID,
}

// helpers_empty_now reports whether procedure emission so far needed no shared
// hash/equality/map helper code. Cached procedure bytes can only be replayed
// while that holds: helper code lives inside the procedure ranges that
// reference it and is patched into the bytes immediately.
@(private)
helpers_empty_now :: proc(m: ^Module_Builder) -> bool {
	return len(m.hasher_offsets) == 0 && len(m.equal_offsets) == 0 && len(m.map_info_offsets) == 0 && len(m.map_cell_offsets) == 0 &&
		len(m.deep_eq_pending) == 0 &&
		m.hash_bytes_off < 0 && m.eq_bytes_off < 0 && m.hash_cstr_off < 0 && m.eq_cstr_off < 0
}

@(private)
emit_lens :: proc(m: ^Module_Builder) -> Emit_Lens {
	return Emit_Lens{
		call_fixups = len(m.call_fixups),
		proc_value_fixups = len(m.proc_value_fixups),
		helper_call_fixups = len(m.helper_call_fixups),
		hasher_value_fixups = len(m.hasher_value_fixups),
		memcmp_fixups = len(m.memcmp_fixups),
		bounds_fixups = len(m.bounds_fixups),
		relocations = len(m.relocations),
		ti_fixups = len(m.ti_fixups),
		ti_table_relocs = len(m.ti_table_relocs),
		map_info_fixups = len(m.map_info_fixups),
		map_cell_fixups = len(m.map_cell_fixups),
		static_temp_fixups = len(m.static_temp_fixups),
		deep_eq_fixups = len(m.deep_eq_pending),
		rodata_proc_fixups = len(m.rodata_proc_fixups),
		rodata = len(m.rodata),
		data = len(m.data),
	}
}

@(private)
emit_range :: proc(start, end: int, before, after: Emit_Lens) -> Proc_Emit_Range {
	return Proc_Emit_Range{
		valid = true,
		start = start,
		end = end,
		call_fixups = Span{lo = before.call_fixups, hi = after.call_fixups},
		proc_value_fixups = Span{lo = before.proc_value_fixups, hi = after.proc_value_fixups},
		helper_call_fixups = Span{lo = before.helper_call_fixups, hi = after.helper_call_fixups},
		hasher_value_fixups = Span{lo = before.hasher_value_fixups, hi = after.hasher_value_fixups},
		memcmp_fixups = Span{lo = before.memcmp_fixups, hi = after.memcmp_fixups},
		bounds_fixups = Span{lo = before.bounds_fixups, hi = after.bounds_fixups},
		relocations = Span{lo = before.relocations, hi = after.relocations},
		ti_fixups = Span{lo = before.ti_fixups, hi = after.ti_fixups},
		ti_table_relocs = Span{lo = before.ti_table_relocs, hi = after.ti_table_relocs},
		map_info_fixups = Span{lo = before.map_info_fixups, hi = after.map_info_fixups},
		map_cell_fixups = Span{lo = before.map_cell_fixups, hi = after.map_cell_fixups},
		static_temp_fixups = Span{lo = before.static_temp_fixups, hi = after.static_temp_fixups},
		deep_eq_fixups = Span{lo = before.deep_eq_fixups, hi = after.deep_eq_fixups},
		rodata_proc_fixups = Span{lo = before.rodata_proc_fixups, hi = after.rodata_proc_fixups},
		rodata = Span{lo = before.rodata, hi = after.rodata},
		data = Span{lo = before.data, hi = after.data},
	}
}

// emit_one_proc emits procedure i (foreign stub bodies included) and returns
// the text range it produced.
@(private)
emit_one_proc :: proc(m: ^Module_Builder, offsets: []int, i: int) -> (start, end: int) {
	program := m.program
	pd := &program.procs[i]
	m.cur_proc = i
	defer m.cur_proc = -1
	start = len(m.e.code)
	if pd.is_foreign {
		if is_stub_runtime_foreign(pd) {
			offsets[i] = start
			xor_r32_r32(&m.e, .RAX, .RAX)
			xorps_xmm_xmm(&m.e, .XMM0, .XMM0)
			ret(&m.e)
		}
		end = len(m.e.code)
		return
	}
	if m.backend == .SSA {
		if emit_procedure_ssa(m, offsets, i) {
			end = len(m.e.code)
			return
		}
	}
	emit_procedure(m, offsets, i, pd)
	end = len(m.e.code)
	return
}

// Emit_Stats reports how the last emit was produced.
Emit_Stats :: struct {
	replayed:       bool,
	procs_replayed: int,
	procs_emitted:  int,
	// Phase split in milliseconds, for profiling a served edit (printed under
	// ODINC_DEBUG_EMIT_SPLIT): the replay setup (reachability probe, entry
	// stub and helper seeding), the per-procedure replay loop, finish_module,
	// and the cache store after a replay.
	split_setup_ms:  f64,
	split_loop_ms:   f64,
	split_finish_ms: f64,
	split_fold_ms:   f64,
	split_store_ms:  f64,
}

// Rodata_String is one interned NUL-terminated string blob: its offset in
// .rodata and the procedure whose emission first interned it (-1 for the entry
// stub). A replay re-inserts them procedure by procedure so a re-emitted body
// interns exactly like the full emission did at its position.
Rodata_String :: struct {
	off:   int,
	owner: int,
}

// Rodata_String_Entry is the persisted form of one interned rodata string: the
// blob bytes (the interning key), its .rodata offset and the owning procedure
// index. Entries are sorted by owner so the replay can insert them in emission
// order.
Rodata_String_Entry :: struct {
	owner: int,
	off:   int,
	key:   string,
}

// Emit_Cache owns the previous module's emitted state. It is filled by
// emit_module_cached and must be zero-initialized before first use.
Emit_Cache :: struct {
	valid:         bool,
	freestanding:  bool,
	backend:       Backend,
	proc_count:    int,
	global_count:  int,
	type_count:    int,
	types_fp:      u64,
	helpers_empty: bool,
	reach:           []bool,
	reach_globals:   []bool,
	// The cached reach sets were verified against the program in this
	// process (or produced by a full emit of it). Never persisted: an entry
	// loaded from disk starts unverified and is checked once.
	reach_verified:  bool,
	needed_ti_keys:  []types.ID,
	// The type-info needs split by justification: proc_ti_needs (sorted by
	// procedure) are the needs of individual procedure bodies, other_ti_needs
	// are the ones no body justifies (typeid globals, pruned emission
	// records). needed_ti_keys is their union, and it is the set the emitter
	// closes over when it builds the dense type-info table. It is stored
	// BEFORE that closure: a replay reseeds from these and the closure runs
	// again, so a need that only a removed body justified cannot survive.
	proc_ti_needs:   []Ti_Need,
	other_ti_needs:  []types.ID,
	text:          []u8,
	rodata:        []u8,
	data:          []u8,
	relocations:   []elf.Relocation,
	offsets:       []int,
	entry:         Proc_Emit_Range,
	proc_ranges:   []Proc_Emit_Range,

	call_fixups:         []Call_Fixup,
	proc_value_fixups:   []Call_Fixup,
	helper_call_fixups:  []Call_Fixup,
	hasher_value_fixups: []Hasher_Fixup,
	memcmp_fixups:       []Memcmp_Fixup,
	bounds_fixups:       []Bounds_Fixup,
	ti_fixups:           []Ti_Fixup,
	ti_table_relocs:     []int,
	map_info_fixups:     []Data_Reloc_Fixup,
	map_cell_fixups:     []Data_Reloc_Fixup,
	static_temp_fixups:  []Static_Temp_Fixup,
	deep_eq_fixups:      []Deep_Eq_Pending,
	rodata_proc_fixups:  []Rodata_Proc_Fixup,

	ti_data_start:     int,
	ti_addends:        []i64,
	ti_table_addend:   i64,
	ti_region:         Proc_Emit_Range,
	hasher_entries:    []Map_Entry,
	equal_entries:     []Map_Entry,
	map_info_entries:  []Map_Entry,
	map_cell_entries:  []Map_Entry,
	// Interned rodata strings, sorted by owning procedure index: the replay
	// rebuilds the interning table from them in emission order.
	rodata_strings:    []Rodata_String_Entry,
	hash_bytes_off:    int,
	eq_bytes_off:      int,
	hash_cstr_off:     int,
	eq_cstr_off:       int,

	global_offsets:    []int,
	tls_offsets:       []int,
	tls_template_off:  int,
	tls_template_size: int,
	tls_block_size:    int,
	tls_align:         int,
	tls_registry_off:  int,
	tls_lock_off:      int,
	tls_addr_off:      int,
}

// replay_refuse reports why a partial replay gave up (under
// ODINC_DEBUG_EMIT_REPLAY) and returns the failure the caller propagates.
@(private)
replay_refuse :: proc(reason: string) -> (Emitted_Module, bool) {
	if emit_persist_debug_env() {
		fmt.eprintfln("emit replay: refused: %s", reason)
	}
	return {}, false
}

// emit_cache_derive_needed_ti rebuilds the union set from its split storage.
// It is the only place needed_ti_keys is produced, so the three views can
// never disagree.
@(private)
emit_cache_derive_needed_ti :: proc(cache: ^Emit_Cache) {
	total := len(cache.proc_ti_needs) + len(cache.other_ti_needs)
	merged := make([]types.ID, total)
	seen := make(map[types.ID]bool, total)
	defer delete(seen)
	n := 0
	for e in cache.proc_ti_needs {
		if seen[e.tid] { continue }
		seen[e.tid] = true
		merged[n] = e.tid
		n += 1
	}
	for tid in cache.other_ti_needs {
		if seen[tid] { continue }
		seen[tid] = true
		merged[n] = tid
		n += 1
	}
	cache.needed_ti_keys = merged[:n]
}

// seed_rodata_strings_upto inserts the cached interned rodata strings whose
// owning procedure is <= upto into the builder's interning table, advancing
// pos. The entries are sorted by owner and the replay walks procedures in
// index order, so the table at each procedure matches the full emission's.
@(private)
seed_rodata_strings_upto :: proc(m: ^Module_Builder, entries: []Rodata_String_Entry, pos: ^int, upto: int) {
	for pos^ < len(entries) && entries[pos^].owner <= upto {
		e := entries[pos^]
		if m.rodata_strings == nil {
			m.rodata_strings = make(map[string]Rodata_String, len(entries))
		}
		m.rodata_strings[e.key] = Rodata_String{off = e.off, owner = e.owner}
		pos^ += 1
	}
}

@(private)
emit_module_replay :: proc(m: ^Module_Builder, offsets: []int, cache: ^Emit_Cache, changed: []int, capture: ^Emit_Capture, stats: ^Emit_Stats) -> (image: Emitted_Module, ok: bool) {
	program := m.program
	proc_count := len(program.procs)
	t_replay0 := time.tick_now()

	// Reachability must match the cached sets exactly: they decide the entry
	// stub calls and which procedures have bytes in the image. Instead of
	// re-walking the whole program, walk only the changed procedures and
	// require that they reach nothing new.
	m.reachable = make([]bool, proc_count)
	copy(m.reachable, cache.reach)
	m.reachable_globals = make([]bool, len(program.globals))
	copy(m.reachable_globals, cache.reach_globals)
	changed_set := make([]bool, proc_count)
	defer delete(changed_set)
	for ci in changed {
		if ci >= 0 && ci < proc_count {
			changed_set[ci] = true
		}
	}
	// Seed the needs canonically: every unchanged procedure's recorded needs
	// plus the ones no body justifies. A changed procedure's needs are
	// recomputed from the walk of its new body below - seeding the old ones
	// and only ever adding would keep the needs of code an edit removed (a
	// `when` group, say), and their type-info blobs would land in the data
	// section of a replayed binary that a full build never emits.
	for tid in cache.other_ti_needs {
		m.needed_ti_table[tid] = true
	}
	for e in cache.proc_ti_needs {
		if !changed_set[e.proc_index] {
			m.needed_ti_table[e.tid] = true
		}
	}
	{
		probe := make([]bool, proc_count)
		defer delete(probe)
		copy(probe, cache.reach)
		probe_g := make([]bool, len(program.globals))
		defer delete(probe_g)
		copy(probe_g, cache.reach_globals)
		work := make([dynamic]int, 0, 8)
		defer delete(work)
		work_g := make([dynamic]int, 0, 8)
		defer delete(work_g)
		needs_scratch: map[types.ID]bool
		defer delete(needs_scratch)
		map_needs: Map_Op_Needs
		for ci in changed {
			if ci < 0 || ci >= proc_count || !cache.reach[ci] {
				continue
			}
			pd := &program.procs[ci]
			if pd.is_foreign {
				continue
			}
			clear(&needs_scratch)
			for st in pd.stmts {
				collect_reach_stmt_backend(st, program, probe, &work, probe_g, &work_g, &needs_scratch)
				collect_map_op_needs_stmt(st, &program.types, &map_needs)
			}
			for tid in needs_scratch {
				m.needed_ti_table[tid] = true
				append(&capture.ti_needs, Ti_Need{proc_index = ci, tid = tid})
			}
		}
		for i in 0 ..< proc_count {
			if probe[i] != cache.reach[i] {
				return replay_refuse("changed procedures changed procedure reachability")
			}
		}
		for i in 0 ..< len(probe_g) {
			if probe_g[i] != cache.reach_globals[i] {
				return replay_refuse("changed procedures changed global reachability")
			}
		}
		if map_needs.lookup || map_needs.set || map_needs.erase || map_needs.clear {
			for &p_m, i_m in program.procs {
				if p_m.is_foreign {
					continue
				}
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
					want_m = map_needs.lookup
				case "__dynamic_map_set_without_hash":
					want_m = map_needs.set
				case "map_erase_dynamic":
					want_m = map_needs.erase
				case "map_clear_dynamic":
					want_m = map_needs.clear
				}
				if want_m && !cache.reach[i_m] {
					return replay_refuse("map helper needed but not reachable")
				}
			}
		}
	}

	// The helper tables are scanned once per replayed procedure below; a
	// sorted view turns each scan into a binary search (OLS has hundreds of
	// equality helpers over thousands of procedures).
	sorted_hasher: []Map_Entry
	sorted_equal: []Map_Entry
	if !cache.helpers_empty {
		sorted_hasher = slice.clone(cache.hasher_entries)
		slice.sort_by(sorted_hasher, proc(a, b: Map_Entry) -> bool { return a.val < b.val })
		sorted_equal = slice.clone(cache.equal_entries)
		slice.sort_by(sorted_equal, proc(a, b: Map_Entry) -> bool { return a.val < b.val })
	}
	defer delete(sorted_hasher)
	defer delete(sorted_equal)
	if stats != nil {
		stats.split_setup_ms = time.duration_milliseconds(time.tick_diff(t_replay0, time.tick_now()))
	}
	t_loop0 := time.tick_now()

	// Replay the entry stub (offset 0, so its fixups and relocations keep their
	// absolute positions) and restore the module-level state it computed.
	append(&m.e.code, ..cache.text[0:cache.entry.end])
	append(&m.call_fixups, ..cache.call_fixups[cache.entry.call_fixups.lo:cache.entry.call_fixups.hi])
	append(&m.proc_value_fixups, ..cache.proc_value_fixups[cache.entry.proc_value_fixups.lo:cache.entry.proc_value_fixups.hi])
	append(&m.helper_call_fixups, ..cache.helper_call_fixups[cache.entry.helper_call_fixups.lo:cache.entry.helper_call_fixups.hi])
	append(&m.hasher_value_fixups, ..cache.hasher_value_fixups[cache.entry.hasher_value_fixups.lo:cache.entry.hasher_value_fixups.hi])
	append(&m.memcmp_fixups, ..cache.memcmp_fixups[cache.entry.memcmp_fixups.lo:cache.entry.memcmp_fixups.hi])
	append(&m.bounds_fixups, ..cache.bounds_fixups[cache.entry.bounds_fixups.lo:cache.entry.bounds_fixups.hi])
	append(&m.rodata_proc_fixups, ..cache.rodata_proc_fixups[cache.entry.rodata_proc_fixups.lo:cache.entry.rodata_proc_fixups.hi])
	append(&m.relocations, ..cache.relocations[cache.entry.relocations.lo:cache.entry.relocations.hi])
	for fix in cache.ti_fixups[cache.entry.ti_fixups.lo:cache.entry.ti_fixups.hi] {
		append(&m.ti_fixups, fix)
	}
	for idx in cache.ti_table_relocs[cache.entry.ti_table_relocs.lo:cache.entry.ti_table_relocs.hi] {
		append(&m.ti_table_relocs, idx)
	}
	append(&m.rodata, ..cache.rodata[cache.entry.rodata.lo:cache.entry.rodata.hi])
	append(&m.data, ..cache.data[cache.entry.data.lo:cache.entry.data.hi])
	m.global_offsets = cache.global_offsets
	m.tls_offsets = make([]int, len(cache.tls_offsets))
	copy(m.tls_offsets, cache.tls_offsets)
	m.tls_template_off = cache.tls_template_off
	m.tls_template_size = cache.tls_template_size
	m.tls_block_size = cache.tls_block_size
	m.tls_align = cache.tls_align
	m.tls_registry_off = cache.tls_registry_off
	m.tls_lock_off = cache.tls_lock_off
	m.tls_addr_off = cache.tls_addr_off

	// Shared helper state (type hashers/equality, map info and cells): a
	// partial replay may reuse it too, but only where the text it points into
	// is replayed byte for byte at a known new position. The entry stub is
	// replayed at offset 0; each replayed procedure is rebased by its
	// placement delta as it is processed; a re-emitted procedure decides its
	// own layout (cached entries inside it are dropped); the helper tail and
	// the type-info region are regenerated and re-seed themselves with their
	// own deltas. Map info/cell offsets are .data offsets: a partial replay
	// refuses a changed procedure whose data span differs, so the data layout
	// is preserved and every data helper before the type-info tail keeps its
	// offset.
	if !cache.helpers_empty {
		seed_helpers_in_range(m, cache, sorted_hasher, sorted_equal, 0, cache.entry.end, 0)
		for e in cache.map_info_entries {
			if e.val < cache.ti_data_start { m.map_info_offsets[e.key] = e.val }
		}
		for e in cache.map_cell_entries {
			if e.val < cache.ti_data_start { m.map_cell_offsets[e.key] = e.val }
		}
	}

	// The refreshed entry keeps every unchanged procedure's needs and the
	// ones no body justifies; a changed procedure's were just re-recorded
	// from its new body. Together they are the canonical set the seeded walk
	// above produced, so the next replay starts from the same state.
	for e in cache.proc_ti_needs {
		if !changed_set[e.proc_index] {
			append(&capture.ti_needs, e)
		}
	}
	capture.other_ti_needs = cache.other_ti_needs

	placed := make([]bool, proc_count)
	defer delete(placed)
	// The replay appends the cached module piece by piece; reserving the
	// cached totals up front keeps the dynamic arrays from regrowing (and
	// recopying) the whole module during the loop.
	reserve(&m.e.code, len(cache.text))
	reserve(&m.relocations, len(cache.relocations))
	reserve(&m.call_fixups, len(cache.call_fixups))
	reserve(&m.proc_value_fixups, len(cache.proc_value_fixups))
	reserve(&m.helper_call_fixups, len(cache.helper_call_fixups))
	reserve(&m.hasher_value_fixups, len(cache.hasher_value_fixups))
	reserve(&m.memcmp_fixups, len(cache.memcmp_fixups))
	reserve(&m.bounds_fixups, len(cache.bounds_fixups))
	reserve(&m.rodata_proc_fixups, len(cache.rodata_proc_fixups))
	reserve(&m.deep_eq_pending, len(cache.deep_eq_fixups))
	seed_pos: int
	for i in 0 ..< proc_count {
		// The interning state at this procedure's position, exactly as the
		// full emission had it: a re-emitted body must reuse an earlier
		// procedure's string offset, not append a second copy. Strings this
		// procedure itself first interned become visible only after it (the
		// full emission appended them inside its own span).
		seed_rodata_strings_upto(m, cache.rodata_strings, &seed_pos, i - 1)
		defer seed_rodata_strings_upto(m, cache.rodata_strings, &seed_pos, i)
		if !m.reachable[i] {
			continue
		}
		placed[i] = true
		rr := cache.proc_ranges[i]
		is_changed := changed_set[i]
		if rr.alias != 0 && !is_changed {
			// Folded procedure: it has no text of its own. Reuse the
			// representative's offset as long as the representative is still
			// placed and unchanged; otherwise the body this alias stood for is
			// gone from the image and must be re-emitted.
			rep := rr.alias - 1
			rep_ok := rep >= 0 && rep < proc_count && rep != i && m.reachable[rep] && placed[rep]
			if rep_ok && changed_set[rep] {
				rep_ok = false
			}
			if rep_ok {
				offsets[i] = offsets[rep]
				if capture != nil {
					capture.proc_ranges[i] = rr
				}
				continue
			}
			rr = Proc_Emit_Range{}
		}
		if is_changed || !rr.valid {
			if stats != nil { stats.procs_emitted += 1 }
			lens := emit_lens(m)
			start, end := emit_one_proc(m, offsets, i)
			nr := emit_range(start, end, lens, emit_lens(m))
			// A changed procedure may not move .data/.rodata contributions:
			// later cached procedures reference those offsets. Without a cached
			// range there is nothing to compare against, so any contribution
			// forces a full emit.
			if !rr.valid {
				if nr.rodata.hi != nr.rodata.lo || nr.data.hi != nr.data.lo {
					return replay_refuse("changed procedure without a cached range contributed data")
				}
			} else {
				if !span_bytes_equal(m.rodata[:], nr.rodata, cache.rodata, rr.rodata) {
					if emit_persist_debug_env() { fmt.eprintfln("emit replay: rodata new [%d,%d) old [%d,%d)", nr.rodata.lo, nr.rodata.hi, rr.rodata.lo, rr.rodata.hi) }
					return replay_refuse("changed procedure moved .rodata")
				}
				if !span_bytes_equal(m.data[:], nr.data, cache.data, rr.data) {
					if emit_persist_debug_env() { fmt.eprintfln("emit replay: data new [%d,%d) old [%d,%d)", nr.data.lo, nr.data.hi, rr.data.lo, rr.data.hi) }
					return replay_refuse("changed procedure moved .data")
				}
			}
			if capture != nil {
				capture.proc_ranges[i] = nr
			}
			continue
		}

		// Replay the cached bytes and re-base every recorded offset.
		if stats != nil { stats.procs_replayed += 1 }
		lens := emit_lens(m)
		offsets[i] = len(m.e.code)
		delta := offsets[i] - rr.start
		if !cache.helpers_empty {
			seed_helpers_in_range(m, cache, sorted_hasher, sorted_equal, rr.start, rr.end, delta)
		}
		append(&m.e.code, ..cache.text[rr.start:rr.end])
		m.call_fixups = append_fixups(m.call_fixups, cache.call_fixups[rr.call_fixups.lo:rr.call_fixups.hi], delta)
		m.proc_value_fixups = append_fixups(m.proc_value_fixups, cache.proc_value_fixups[rr.proc_value_fixups.lo:rr.proc_value_fixups.hi], delta)
		for fix in cache.helper_call_fixups[rr.helper_call_fixups.lo:rr.helper_call_fixups.hi] {
			target, target_ok := remap_replayed_target(cache, offsets, placed, changed_set, fix.callee)
			if !target_ok {
				return replay_refuse("helper call target inside a re-emitted procedure")
			}
			append(&m.helper_call_fixups, Call_Fixup{disp_offset = fix.disp_offset + delta, callee = target})
		}
		for fix in cache.hasher_value_fixups[rr.hasher_value_fixups.lo:rr.hasher_value_fixups.hi] {
			append(&m.hasher_value_fixups, Hasher_Fixup{disp_offset = fix.disp_offset + delta, tid = fix.tid})
		}
		for fix in cache.memcmp_fixups[rr.memcmp_fixups.lo:rr.memcmp_fixups.hi] {
			append(&m.memcmp_fixups, Memcmp_Fixup{disp_offset = fix.disp_offset + delta, key = fix.key})
		}
		for fix in cache.bounds_fixups[rr.bounds_fixups.lo:rr.bounds_fixups.hi] {
			append(&m.bounds_fixups, Bounds_Fixup{disp_offset = fix.disp_offset + delta})
		}
		// Deferred equality cut-over call sites: finish_module converts them
		// into helper calls after every body. Their displacement lies in this
		// replayed procedure, so it is rebased exactly like the fixups above.
		for fix in cache.deep_eq_fixups[rr.deep_eq_fixups.lo:rr.deep_eq_fixups.hi] {
			append(&m.deep_eq_pending, Deep_Eq_Pending{disp_offset = fix.disp_offset + delta, tid = fix.tid})
		}
		reloc_new_base := len(m.relocations)
		for rel in cache.relocations[rr.relocations.lo:rr.relocations.hi] {
			r2 := rel
			r2.offset = u64(int(rel.offset) + delta)
			append(&m.relocations, r2)
		}
		for fix in cache.ti_fixups[rr.ti_fixups.lo:rr.ti_fixups.hi] {
			append(&m.ti_fixups, Ti_Fixup{reloc_index = reloc_new_base + (fix.reloc_index - rr.relocations.lo), tid = fix.tid})
		}
		for idx in cache.ti_table_relocs[rr.ti_table_relocs.lo:rr.ti_table_relocs.hi] {
			append(&m.ti_table_relocs, reloc_new_base + (idx - rr.relocations.lo))
		}
		for fix in cache.map_info_fixups[rr.map_info_fixups.lo:rr.map_info_fixups.hi] {
			append(&m.map_info_fixups, Data_Reloc_Fixup{reloc_index = reloc_new_base + (fix.reloc_index - rr.relocations.lo), tid = fix.tid})
		}
		for fix in cache.map_cell_fixups[rr.map_cell_fixups.lo:rr.map_cell_fixups.hi] {
			append(&m.map_cell_fixups, Data_Reloc_Fixup{reloc_index = reloc_new_base + (fix.reloc_index - rr.relocations.lo), tid = fix.tid})
		}
		// Procedure addresses stored in .rodata: the relocation addend is the
		// callee's text offset, final only after every procedure is placed, so
		// it is re-patched from these fixups in finish_module.
		for fix in cache.rodata_proc_fixups[rr.rodata_proc_fixups.lo:rr.rodata_proc_fixups.hi] {
			append(&m.rodata_proc_fixups, Rodata_Proc_Fixup{reloc_index = reloc_new_base + (fix.reloc_index - rr.relocations.lo), callee = fix.callee})
		}
		{
			// Static literal slots moved with this procedure's data span:
			// rebase every reference before the span is appended.
			data_new_base := len(m.data)
			for fix in cache.static_temp_fixups[rr.static_temp_fixups.lo:rr.static_temp_fixups.hi] {
				new_reloc := reloc_new_base + (fix.reloc_index - rr.relocations.lo)
				new_slot := data_new_base + (fix.slot_off - rr.data.lo)
				if new_reloc >= 0 && new_reloc < len(m.relocations) {
					m.relocations[new_reloc].addend = i64(new_slot) - 4
				}
				append(&m.static_temp_fixups, Static_Temp_Fixup{reloc_index = new_reloc, slot_off = new_slot})
			}
		}
		append(&m.rodata, ..cache.rodata[rr.rodata.lo:rr.rodata.hi])
		append(&m.data, ..cache.data[rr.data.lo:rr.data.hi])
		if capture != nil {
			// Store the live range: every span is rebuilt from the array
			// lengths around this procedure's appends. Copying the cached
			// spans is only valid while every earlier procedure contributed
			// the same counts as before; a re-emitted procedure can change
			// them, and the copied span would then index another procedure's
			// fixups (or past the end of the array).
			capture.proc_ranges[i] = emit_range(offsets[i], len(m.e.code), lens, emit_lens(m))
		}
	}

	capture.entry = cache.entry
	capture.helpers_empty = helpers_empty_now(m)
	m.proc_text_end = len(m.e.code)
	if stats != nil {
		stats.replayed = true
		stats.split_loop_ms = time.duration_milliseconds(time.tick_diff(t_loop0, time.tick_now()))
	}
	t_fin0 := time.tick_now()
	img := finish_module(m, offsets, cache, nil, capture, stats)
	if stats != nil {
		stats.split_finish_ms = time.duration_milliseconds(time.tick_diff(t_fin0, time.tick_now()))
	}
	if emit_persist_debug_env() {
		fmt.eprintfln("emit replay: module text %d (changed procs %d), hashers %d, equals %d, map info %d, map cells %d, ti region [%d,%d)",
			len(m.e.code), len(changed), len(m.hasher_offsets), len(m.equal_offsets), len(m.map_info_offsets), len(m.map_cell_offsets), m.ti_region.start, m.ti_region.end)
	}
	return img, true
}

@(private)
append_fixups :: proc(dst: [dynamic]Call_Fixup, src: []Call_Fixup, delta: int) -> [dynamic]Call_Fixup {
	out := dst
	for fix in src {
		append(&out, Call_Fixup{disp_offset = fix.disp_offset + delta, callee = fix.callee})
	}
	return out
}

@(private)
span_bytes_equal :: proc(live: []u8, now: Span, old: []u8, was: Span) -> bool {
	if now.hi - now.lo != was.hi - was.lo {
		return false
	}
	for k in 0 ..< now.hi - now.lo {
		if live[now.lo + k] != old[was.lo + k] {
			return false
		}
	}
	return true
}

@(private)
cache_compatible :: proc(cache: ^Emit_Cache, program: ^checked.Program, freestanding: bool, backend: Backend, allow_helpers := false) -> bool {
	dbg := false
	if v, ok := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); ok && v != "" && v != "0" {
		dbg = true
	}
	if cache == nil || !cache.valid {
		if dbg { fmt.eprintln("emit replay: cache invalid") }
		return false
	}
	if cache.freestanding != freestanding || cache.backend != backend {
		if dbg { fmt.eprintfln("emit replay: mode mismatch (freestanding %v/%v backend %v/%v)", cache.freestanding, freestanding, cache.backend, backend) }
		return false
	}
	if !cache.helpers_empty && !allow_helpers {
		if dbg { fmt.eprintln("emit replay: previous emission used shared helper code") }
		return false
	}
	if cache.proc_count != len(program.procs) || cache.global_count != len(program.globals) {
		if dbg { fmt.eprintfln("emit replay: count mismatch (procs %d/%d globals %d/%d)", cache.proc_count, len(program.procs), cache.global_count, len(program.globals)) }
		return false
	}
	if cache.type_count != len(program.types.infos) {
		if dbg { fmt.eprintfln("emit replay: type count mismatch (%d/%d)", cache.type_count, len(program.types.infos)) }
		return false
	}
	if cache.types_fp != types_fingerprint(program) {
		if dbg { fmt.eprintln("emit replay: type table fingerprint mismatch") }
		return false
	}
	if len(cache.offsets) != len(program.procs) || len(cache.proc_ranges) != len(program.procs) {
		if dbg { fmt.eprintln("emit replay: offsets/ranges length mismatch") }
		return false
	}
	if len(cache.global_offsets) != len(program.globals) || len(cache.tls_offsets) != len(program.globals) {
		if dbg { fmt.eprintln("emit replay: global offsets length mismatch") }
		return false
	}
	if len(cache.reach) != len(program.procs) || len(cache.reach_globals) != len(program.globals) {
		if dbg { fmt.eprintln("emit replay: reach length mismatch") }
		return false
	}
	return true
}

// emit_module_identity_replay returns the cached module verbatim when the
// caller has established that the checked program is identical to the one the
// cache was captured from (every reachable procedure's content hash matches,
// globals and type table match, reach sets match). Nothing is re-emitted, so a
// previous emission that contains shared helper code is reusable too: the
// cached text already holds the final helper layout, and a full emit of the
// same program would produce exactly these bytes. Clones the cached sections
// (the caller owns and frees the result; the cache stays live).
@(private)
emit_module_identity_replay :: proc(program: ^checked.Program, cache: ^Emit_Cache, shared: bool, stats: ^Emit_Stats) -> (image: Emitted_Module, ok: bool) {
	if !cache.entry.valid {
		return {}, false
	}
	reachable := 0
	for i in 0 ..< len(program.procs) {
		if !cache.reach[i] {
			continue
		}
		if !cache.proc_ranges[i].valid {
			return {}, false
		}
		reachable += 1
	}
	if !cache.helpers_empty {
		if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" {
			fmt.eprintln("emit replay: pure replay over a module with shared helper code")
		}
	}
	image.text = make([]u8, len(cache.text))
	copy(image.text, cache.text)
	image.rodata = make([]u8, len(cache.rodata))
	copy(image.rodata, cache.rodata)
	image.data = make([]u8, len(cache.data))
	copy(image.data, cache.data)
	image.relocations = make([]elf.Relocation, len(cache.relocations))
	copy(image.relocations, cache.relocations)
	symbols_buf: [dynamic]elf.Symbol
	if !shared {
		append(&symbols_buf, elf.Symbol{
			name = "main",
			section = .Text,
			value = 0,
			size = 0,
			binding = .Global,
			sym_type = .Func,
		})
	}
	for &pd, i in program.procs {
		if !pd.is_export || pd.export_name == "" || !cache.reach[i] {
			continue
		}
		if cache.offsets[i] <= 0 {
			continue
		}
		append(&symbols_buf, elf.Symbol{
			name = pd.export_name,
			section = .Text,
			value = u64(cache.offsets[i]),
			size = 0,
			binding = .Global,
			sym_type = .Func,
		})
	}
	for &gd, i in program.globals {
		if !gd.is_export || gd.export_name == "" || gd.is_foreign {
			continue
		}
		if !cache.reach_globals[i] || cache.global_offsets[i] < 0 {
			continue
		}
		section := elf.Section_Kind.Data
		if gd.is_rodata && !gd.is_thread_local {
			section = .Rodata
		}
		append(&symbols_buf, elf.Symbol{
			name = gd.export_name,
			section = section,
			value = u64(cache.global_offsets[i]),
			size = u64(types.size_of(&program.types, gd.type)),
			binding = .Global,
			sym_type = .Object,
		})
	}
	image.symbols = symbols_buf[:]
	image.entry_offset = 0
	image.tls_template_off = cache.tls_template_off
	image.tls_template_size = cache.tls_template_size
	image.tls_align = cache.tls_align
	if stats != nil {
		stats.replayed = true
		stats.procs_replayed = reachable
	}
	return image, true
}

// cache_reach_matches recomputes the program's reachability and requires the
// cached sets to agree exactly. The replay stores and reuses them: a pure
// replay returns the cached module verbatim, and a partial one starts from
// them (its probe only proves that changed procedures reach nothing new).
// Neither can represent a set that grew or shrank, and a stale one keeps dead
// code or omits live code, so a mismatch falls through to a full emit.
//
// The same walk computes the canonical type-info needs, and they are required
// to agree too: a replay reseeds its needs from the cache, so a cached set
// with entries the program no longer has would emit their type-info blobs into
// the data section - a different binary from a full build (the divergence the
// incremental fuzzer found when a `when` group was removed). This is free
// here: the walk already ran for the reach sets.
@(private)
cache_reach_matches :: proc(program: ^checked.Program, cache: ^Emit_Cache, pkg_cache: ^Pkg_Emit_Cache) -> bool {
	needed: map[types.ID]bool
	defer delete(needed)
	reach, reach_g := compute_reachable_procs(program, &needed, pkg_cache)
	defer delete(reach)
	defer delete(reach_g)
	if len(reach) != len(cache.reach) || len(reach_g) != len(cache.reach_globals) {
		return false
	}
	for r, i in reach {
		if r != cache.reach[i] {
			return false
		}
	}
	for r, i in reach_g {
		if r != cache.reach_globals[i] {
			return false
		}
	}
	if !ti_need_sets_equal(&needed, cache.needed_ti_keys) {
		return false
	}
	return true
}

@(private)
module_builder_reset :: proc(m: ^Module_Builder) {
	program := m.program
	backend := m.backend
	e := m.e
	peep_resize(&e, 0)
	module_builder_deinit(m)
	m^ = Module_Builder{program = program, backend = backend}
	m.e = e
	module_builder_init(m)
}

// emit_module_cached emits the module, reusing `cache` when the program shape
// allows replaying cached procedure bytes and only `changed` procedures need
// re-emission. Any incompatibility falls back to a full emit. The cache is
// refreshed on every successful call and allocated with `cache_alloc`.
emit_module_cached :: proc(program: ^checked.Program, freestanding: bool, cache: ^Emit_Cache, changed: []int, cache_alloc: runtime.Allocator, stats: ^Emit_Stats = nil, backend: Backend = .Direct, regalloc: Regalloc_Mode = .Linear, passes: ir.Pass_Mode = .Basic, pkg_cache: ^Pkg_Emit_Cache = nil, shared: bool = false) -> Emitted_Module {
	m := Module_Builder{program = program, backend = backend, ssa_regalloc = regalloc, ssa_passes = passes, shared = shared}
	module_builder_init(&m)
	defer module_builder_deinit(&m)
	emitter_init(&m.e, 256)
	defer emitter_destroy(&m.e)
	proc_count := len(program.procs)
	offsets := make([]int, proc_count)
	defer delete(offsets)
	if pkg_cache != nil && !shared {
		pkg_emit_cache_prepare(pkg_cache, program, freestanding, backend)
	}

	// A shared-library build has a different entry shape and symbol set than an
	// executable one, so a plain emit cache is never replayed for it.
	//
	// Two replay modes. A pure replay (no procedure changed) accepts a module
	// that contains shared helper code and returns the cached module verbatim:
	// nothing is re-emitted, so no helper layout can move. A partial replay
	// re-emits the changed procedures and replays the rest; shared helper
	// state is reused only where the text it points into is replayed byte for
	// byte (seed_helpers_in_range), and the replay refuses when a changed
	// procedure moves helper code or data another procedure references.
	if cache != nil && !shared && cache_compatible(cache, program, freestanding, backend, true) {
		if !cache.reach_verified {
			if !cache_reach_matches(program, cache, pkg_cache) {
				if v, dbg := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator); dbg && v != "" && v != "0" {
					fmt.eprintln("emit replay: cached reach set does not match the program")
				}
			} else {
				cache.reach_verified = true
			}
		}
		if cache.reach_verified && len(changed) == 0 {
			t_id0 := time.tick_now()
			image, ok := emit_module_identity_replay(program, cache, shared, stats)
			if stats != nil {
				stats.split_loop_ms = time.duration_milliseconds(time.tick_diff(t_id0, time.tick_now()))
			}
			if ok {
				dump_sym_map(program, cache.offsets)
				return image
			}
		} else if cache.reach_verified {
			if emit_persist_debug_env() {
				fmt.eprintfln("emit replay: partial replay attempt over %d proc(s), %d changed", proc_count, len(changed))
			}
			capture: Emit_Capture
			capture.proc_ranges = make([]Proc_Emit_Range, proc_count)
			defer delete(capture.proc_ranges)
			defer delete(capture.ti_needs)
			image, ok := emit_module_replay(&m, offsets, cache, changed, &capture, stats)
			if ok {
				t_st0 := time.tick_now()
				old_alloc := context.allocator
				context.allocator = cache_alloc
				store_cache(cache, &m, offsets, &capture, freestanding)
				context.allocator = old_alloc
				if stats != nil {
					stats.split_store_ms = time.duration_milliseconds(time.tick_diff(t_st0, time.tick_now()))
				}
				dump_sym_map(program, offsets)
				return image
			}
		}
		module_builder_reset(&m)
	}

	capture: Emit_Capture
	capture_ptr: ^Emit_Capture = nil
	if cache != nil || pkg_cache != nil {
		capture.proc_ranges = make([]Proc_Emit_Range, proc_count)
		defer delete(capture.proc_ranges)
		capture.proc_tls = make([]bool, proc_count)
		defer delete(capture.proc_tls)
		capture.proc_tls_globals = make([]Span, proc_count)
		defer delete(capture.proc_tls_globals)
		capture_ptr = &capture
	}
	if stats != nil {
		stats.replayed = false
	}
	t_full0 := time.tick_now()
	emit_module_full(&m, offsets, freestanding, capture_ptr, pkg_cache)
	if stats != nil {
		stats.split_loop_ms = time.duration_milliseconds(time.tick_diff(t_full0, time.tick_now()))
	}
	if pkg_cache != nil && pkg_cache.aborted {
		return Emitted_Module{failed = true}
	}
	t_fin0 := time.tick_now()
	image := finish_module(&m, offsets, nil, pkg_cache, capture_ptr, stats)
	if stats != nil {
		stats.split_finish_ms = time.duration_milliseconds(time.tick_diff(t_fin0, time.tick_now()))
	}
	dump_sym_map(program, offsets)
	if image.failed {
		// Never cache an aborted module: a later replay would reuse it.
		return image
	}
	if pkg_cache != nil {
		pkg_cache.save_offsets = offsets
		saved := pkg_emit_cache_save(pkg_cache, &m, capture_ptr)
		pkg_cache.save_offsets = nil
		if v, ok := os.lookup_env("ODINC_DEBUG_PKG_EMIT", context.allocator); ok && v != "" && v != "0" {
			replayed := 0
			for r in pkg_cache.replayed {
				if r {
					replayed += 1
				}
			}
			fmt.eprintfln("pkg emit cache: %d proc(s) replayed (%d specialization(s)), %d package(s) saved", replayed, pkg_cache.spec_replayed, saved)
		}
	}
	if cache != nil {
		t_st0 := time.tick_now()
		old_alloc := context.allocator
		context.allocator = cache_alloc
		store_cache(cache, &m, offsets, &capture, freestanding)
		context.allocator = old_alloc
		if stats != nil {
			stats.split_store_ms = time.duration_milliseconds(time.tick_diff(t_st0, time.tick_now()))
		}
	}
	delete(capture.ti_needs)
	delete(capture.other_ti_needs)
	return image
}

// dump_sym_map writes "offset name" lines for every emitted procedure when
// ODINC_DEBUG_SYM_MAP names a file; used to symbolize perf profiles of odinc output.
@(private)
dump_sym_map :: proc(program: ^checked.Program, offsets: []int) {
	path, ok := os.lookup_env("ODINC_DEBUG_SYM_MAP", context.allocator)
	if !ok || path == "" {
		return
	}
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for pd, i in program.procs {
		fmt.sbprintf(&b, "%d %s\n", offsets[i], pd.name)
	}
	_ = os.write_entire_file(path, strings.to_string(b))
}

@(private)
store_cache :: proc(cache: ^Emit_Cache, m: ^Module_Builder, offsets: []int, capture: ^Emit_Capture, freestanding: bool) {	program := m.program
	cache.valid = true
	// Both callers establish it: a full emit computed the reach sets from
	// this program, and a partial replay verified the cached sets against it.
	cache.reach_verified = true
	cache.freestanding = freestanding
	cache.backend = m.backend
	cache.proc_count = len(program.procs)
	cache.global_count = len(program.globals)
	cache.type_count = len(program.types.infos)
	cache.types_fp = types_fingerprint(program)
	cache.helpers_empty = capture.helpers_empty

	cache.reach = make([]bool, len(m.reachable))
	copy(cache.reach, m.reachable)
	cache.reach_globals = make([]bool, len(m.reachable_globals))
	copy(cache.reach_globals, m.reachable_globals)
	// Per-procedure needs are persisted sorted (map iteration order is not
	// deterministic); other_ti_needs is sorted for the same reason.
	slice.sort_by(capture.ti_needs[:], proc(a, b: Ti_Need) -> bool {
		if a.proc_index != b.proc_index {
			return a.proc_index < b.proc_index
		}
		return a.tid < b.tid
	})
	cache.proc_ti_needs = make([]Ti_Need, len(capture.ti_needs))
	copy(cache.proc_ti_needs, capture.ti_needs[:])
	cache.other_ti_needs = make([]types.ID, len(capture.other_ti_needs))
	copy(cache.other_ti_needs, capture.other_ti_needs)
	slice.sort(cache.other_ti_needs)
	emit_cache_derive_needed_ti(cache)

	cache.text = make([]u8, len(m.e.code))
	copy(cache.text, m.e.code[:])
	cache.rodata = make([]u8, len(m.rodata))
	copy(cache.rodata, m.rodata[:])
	cache.data = make([]u8, len(m.data))
	copy(cache.data, m.data[:])
	cache.relocations = make([]elf.Relocation, len(m.relocations))
	copy(cache.relocations, m.relocations[:])
	for &rel in cache.relocations {
		if len(rel.symbol) > 0 {
			nm := make([]u8, len(rel.symbol))
			copy(nm, rel.symbol)
			rel.symbol = string(nm)
		}
	}
	cache.offsets = make([]int, len(offsets))
	copy(cache.offsets, offsets)
	cache.entry = capture.entry
	cache.proc_ranges = make([]Proc_Emit_Range, len(capture.proc_ranges))
	copy(cache.proc_ranges, capture.proc_ranges)

	cache.call_fixups = make([]Call_Fixup, len(m.call_fixups))
	copy(cache.call_fixups, m.call_fixups[:])
	cache.helper_call_fixups = make([]Call_Fixup, len(m.helper_call_fixups))
	copy(cache.helper_call_fixups, m.helper_call_fixups[:])
	cache.proc_value_fixups = make([]Call_Fixup, len(m.proc_value_fixups))
	copy(cache.proc_value_fixups, m.proc_value_fixups[:])
	cache.hasher_value_fixups = make([]Hasher_Fixup, len(m.hasher_value_fixups))
	copy(cache.hasher_value_fixups, m.hasher_value_fixups[:])
	cache.memcmp_fixups = make([]Memcmp_Fixup, len(m.memcmp_fixups))
	copy(cache.memcmp_fixups, m.memcmp_fixups[:])
	cache.bounds_fixups = make([]Bounds_Fixup, len(m.bounds_fixups))
	copy(cache.bounds_fixups, m.bounds_fixups[:])
	cache.ti_fixups = make([]Ti_Fixup, len(m.ti_fixups))
	copy(cache.ti_fixups, m.ti_fixups[:])
	cache.ti_table_relocs = make([]int, len(m.ti_table_relocs))
	copy(cache.ti_table_relocs, m.ti_table_relocs[:])
	cache.map_info_fixups = make([]Data_Reloc_Fixup, len(m.map_info_fixups))
	copy(cache.map_info_fixups, m.map_info_fixups[:])
	cache.map_cell_fixups = make([]Data_Reloc_Fixup, len(m.map_cell_fixups))
	copy(cache.map_cell_fixups, m.map_cell_fixups[:])
	cache.static_temp_fixups = make([]Static_Temp_Fixup, len(m.static_temp_fixups))
	copy(cache.static_temp_fixups, m.static_temp_fixups[:])
	cache.deep_eq_fixups = make([]Deep_Eq_Pending, len(m.deep_eq_pending))
	copy(cache.deep_eq_fixups, m.deep_eq_pending[:])
	cache.rodata_proc_fixups = make([]Rodata_Proc_Fixup, len(m.rodata_proc_fixups))
	copy(cache.rodata_proc_fixups, m.rodata_proc_fixups[:])

	cache.ti_data_start = m.ti_data_start
	cache.ti_region = m.ti_region
	cache.hasher_entries = cache_map_entries(m.hasher_offsets)
	cache.equal_entries = cache_map_entries(m.equal_offsets)
	cache.map_info_entries = cache_map_entries(m.map_info_offsets)
	cache.map_cell_entries = cache_map_entries(m.map_cell_offsets)
	cache.rodata_strings = nil
	if len(m.rodata_strings) > 0 {
		entries := make([]Rodata_String_Entry, len(m.rodata_strings))
		k := 0
		for s, v in m.rodata_strings {
			key := make([]u8, len(s))
			copy(key, s)
			entries[k] = Rodata_String_Entry{owner = v.owner, off = v.off, key = string(key)}
			k += 1
		}
		// A map iterates in a random order: sort so the persisted bytes and
		// the replay's insertion order are deterministic.
		slice.sort_by(entries, proc(a, b: Rodata_String_Entry) -> bool {
			if a.owner != b.owner {
				return a.owner < b.owner
			}
			return a.key < b.key
		})
		cache.rodata_strings = entries
	}
	cache.hash_bytes_off = m.hash_bytes_off
	cache.eq_bytes_off = m.eq_bytes_off
	cache.hash_cstr_off = m.hash_cstr_off
	cache.eq_cstr_off = m.eq_cstr_off
	cache.ti_addends = make([]i64, len(m.ti_fixups))
	for fix, k in m.ti_fixups {
		cache.ti_addends[k] = m.relocations[fix.reloc_index].addend
	}
	cache.ti_table_addend = 0
	if len(m.ti_table_relocs) > 0 {
		cache.ti_table_addend = m.relocations[m.ti_table_relocs[0]].addend
	}

	cache.global_offsets = make([]int, len(m.global_offsets))
	copy(cache.global_offsets, m.global_offsets)
	cache.tls_offsets = make([]int, len(m.tls_offsets))
	copy(cache.tls_offsets, m.tls_offsets)
	cache.tls_template_off = m.tls_template_off
	cache.tls_template_size = m.tls_template_size
	cache.tls_block_size = m.tls_block_size
	cache.tls_align = m.tls_align
	cache.tls_registry_off = m.tls_registry_off
	cache.tls_lock_off = m.tls_lock_off
	cache.tls_addr_off = m.tls_addr_off
}


// seed_text_map restores memoized helper offsets that point into the replayed
// type-info text region, shifted by its delta. Entries past the region (text
// emitted after it in the previous run) are dropped so they get re-emitted.
@(private)
seed_text_map :: proc(dst: ^map[types.ID]int, entries: []Map_Entry, reg_lo, reg_hi, delta: int) {
	for e in entries {
		if e.val >= reg_hi {
			continue
		}
		dst^[e.key] = e.val + delta if e.val >= reg_lo else e.val
	}
}

// seed_helpers_in_range rebases the cached text helper offsets that fall
// inside [lo, hi) - one replayed span of the previous module - by `delta`.
// Entries outside the span are left alone: another span owns them (or they
// are dropped because their span is re-emitted).
@(private)
seed_helpers_in_range :: proc(m: ^Module_Builder, cache: ^Emit_Cache, hasher: []Map_Entry, equal: []Map_Entry, lo, hi, delta: int) {
	seed_text_map_range(&m.hasher_offsets, hasher, lo, hi, delta)
	seed_text_map_range(&m.equal_offsets, equal, lo, hi, delta)
	seed_text_scalar_range(&m.hash_bytes_off, cache.hash_bytes_off, lo, hi, delta)
	seed_text_scalar_range(&m.eq_bytes_off, cache.eq_bytes_off, lo, hi, delta)
	seed_text_scalar_range(&m.hash_cstr_off, cache.hash_cstr_off, lo, hi, delta)
	seed_text_scalar_range(&m.eq_cstr_off, cache.eq_cstr_off, lo, hi, delta)
}

// seed_text_map_range rebases the entries whose offset lies in [lo, hi).
// entries are sorted by offset, so the range is found by binary search.
@(private)
seed_text_map_range :: proc(dst: ^map[types.ID]int, entries: []Map_Entry, lo, hi, delta: int) {
	for k := lower_bound_offset(entries, lo); k < len(entries) && entries[k].val < hi; k += 1 {
		dst^[entries[k].key] = entries[k].val + delta
	}
}

@(private)
lower_bound_offset :: proc(entries: []Map_Entry, v: int) -> int {
	lo, hi := 0, len(entries)
	for lo < hi {
		mid := (lo + hi) / 2
		if entries[mid].val < v {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

@(private)
seed_text_scalar_range :: proc(dst: ^int, val, lo, hi, delta: int) {
	if val < lo || val >= hi {
		return
	}
	dst^ = val + delta
}

// seed_data_map restores memoized map-info data offsets. .data before the
// type-info tail is replayed byte-identically, so offsets need no shift; ones
// past the replayed tail are dropped.
@(private)
seed_data_map :: proc(dst: ^map[types.ID]int, entries: []Map_Entry, data_hi: int) {
	for e in entries {
		if e.val >= data_hi {
			continue
		}
		dst^[e.key] = e.val
	}
}

@(private)
seed_text_scalar :: proc(dst: ^int, val, reg_lo, reg_hi, delta: int) {
	if val < 0 || val >= reg_hi {
		return
	}
	dst^ = val + delta if val >= reg_lo else val
}

@(private)
emit_persist_debug_env :: proc() -> bool {
	v, ok := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator)
	return ok && v != "" && v != "0"
}

// ti_need_sets_equal reports whether the needed set is exactly `keys`. The
// keys of a persisted cache are deduplicated, so equal lengths plus a subset
// check is set equality.
@(private)
ti_need_sets_equal :: proc(needed: ^map[types.ID]bool, keys: []types.ID) -> bool {
	if len(needed^) != len(keys) {
		return false
	}
	for tid in keys {
		if !needed[tid] {
			return false
		}
	}
	return true
}

// ti_need_keys_sorted drains a need set into one sorted array: map iteration
// order is not deterministic and the result is persisted.
@(private)
ti_need_keys_sorted :: proc(needed: ^map[types.ID]bool) -> []types.ID {
	out := make([]types.ID, len(needed^))
	n := 0
	for tid in needed {
		out[n] = tid
		n += 1
	}
	slice.sort(out)
	return out
}

// replay_type_info re-applies the previous type-info result when nothing that
// determines it changed: the same requested type ids in the same order, the
// same type-table relocations, and unchanged .data before the blobs. The
// previous run's text, relocations, data tail and addend patches are reused.
@(private)
replay_type_info :: proc(m: ^Module_Builder, cache: ^Emit_Cache, ti_start: int) -> bool {
	if cache == nil || !cache.valid {
		return false
	}
	// The cached region holds the type-info blobs of the cached need closure.
	// A need without an emitted fixup (an interface conversion bakes the
	// dynamic type id, a typeid literal is an immediate) leaves no trace in
	// the fixup lists checked below, so the need set itself must be equal or a
	// blob the program no longer needs is reused silently. Equal raw sets
	// close identically: the type table fingerprint is a shape guard.
	if !ti_need_sets_equal(&m.needed_ti_table, cache.needed_ti_keys) {
		if emit_persist_debug_env() { fmt.eprintfln("emit replay: type info not replayed: needed set differs (%d/%d)", len(m.needed_ti_table), len(cache.needed_ti_keys)) }
		return false
	}
	if len(cache.ti_addends) != len(m.ti_fixups) || len(cache.ti_table_relocs) != len(m.ti_table_relocs) {
		if emit_persist_debug_env() { fmt.eprintfln("emit replay: type info not replayed: fixup count %d/%d reloc %d/%d", len(m.ti_fixups), len(cache.ti_addends), len(m.ti_table_relocs), len(cache.ti_table_relocs)) }
		return false
	}
	if len(m.data) != cache.ti_data_start {
		if emit_persist_debug_env() { fmt.eprintfln("emit replay: type info not replayed: data %d != %d", len(m.data), cache.ti_data_start) }
		return false
	}
	for fix, k in m.ti_fixups {
		if cache.ti_fixups[k].tid != fix.tid {
			if emit_persist_debug_env() { fmt.eprintfln("emit replay: type info not replayed: fixup %d tid %d != %d", k, fix.tid, cache.ti_fixups[k].tid) }
			return false
		}
	}
	reg := cache.ti_region
	delta := ti_start - reg.start
	append(&m.e.code, ..cache.text[reg.start:reg.end])
	reloc_new_base := len(m.relocations)
	for rel in cache.relocations[reg.relocations.lo:reg.relocations.hi] {
		r2 := rel
		if r2.reloc_section == .Data {
			if r2.target == .Text {
				r2.addend += i64(delta)
			}
		} else {
			r2.offset = u64(int(rel.offset) + delta)
		}
		append(&m.relocations, r2)
	}
	{
		old_len := len(m.data)
		resize(&m.data, reg.data.hi)
		copy(m.data[old_len:], cache.data[old_len:reg.data.hi])
	}
	// Restore memoized helper offsets so the map-info finalize below finds
	// them in the replayed text/data instead of re-emitting them.
	seed_text_map(&m.hasher_offsets, cache.hasher_entries, reg.start, reg.end, delta)
	seed_text_map(&m.equal_offsets, cache.equal_entries, reg.start, reg.end, delta)
	seed_data_map(&m.map_info_offsets, cache.map_info_entries, reg.data.hi)
	seed_data_map(&m.map_cell_offsets, cache.map_cell_entries, reg.data.hi)
	seed_text_scalar(&m.hash_bytes_off, cache.hash_bytes_off, reg.start, reg.end, delta)
	seed_text_scalar(&m.eq_bytes_off, cache.eq_bytes_off, reg.start, reg.end, delta)
	seed_text_scalar(&m.hash_cstr_off, cache.hash_cstr_off, reg.start, reg.end, delta)
	seed_text_scalar(&m.eq_cstr_off, cache.eq_cstr_off, reg.start, reg.end, delta)
	for k in 0 ..< len(m.ti_fixups) {
		m.relocations[m.ti_fixups[k].reloc_index].addend = cache.ti_addends[k]
	}
	for k in 0 ..< len(m.ti_table_relocs) {
		m.relocations[m.ti_table_relocs[k]].addend = cache.ti_table_addend
	}
	m.ti_region = Proc_Emit_Range{
		valid = true,
		start = ti_start,
		end = ti_start + (reg.end - reg.start),
		relocations = Span{lo = reloc_new_base, hi = len(m.relocations)},
		data = Span{lo = cache.ti_data_start, hi = reg.data.hi},
	}
	return true
}

@(private)
cache_map_entries :: proc(src: map[types.ID]int) -> []Map_Entry {
	if len(src) == 0 {
		return nil
	}
	out := make([]Map_Entry, len(src))
	i := 0
	for k, v in src {
		out[i] = Map_Entry{key = k, val = v}
		i += 1
	}
	return out
}

// types_fingerprint hashes the numeric shape of the type table. Reusing a
// cached module is only sound while existing type entries are untouched; new
// entries change the count, mutated entries change this hash.
@(private)
types_fingerprint :: proc(program: ^checked.Program) -> u64 {
	h: u64 = 0xcbf29ce484222325
	mix :: proc(h: ^u64, v: u64) {
		h^ = (h^ ~ v) * 0x100000001b3
	}
	tt := &program.types
	for i in 0 ..< len(tt.infos) {
		info := tt.infos[i]
		mix(&h, u64(info.kind))
		mix(&h, u64(info.size))
		mix(&h, u64(info.align))
		mix(&h, u64(info.elem))
		mix(&h, u64(info.key_elem))
		mix(&h, u64(info.array_len))
		mix(&h, u64(info.enum_min_value))
		mix(&h, u64(info.endian))
	}
	// Aggregate payloads are patched in place (placeholders), so the info rows
	// alone do not identify a type: hash their contents too.
	for &sd in tt.structs {
		mix(&h, u64(len(sd.fields)))
		for f in sd.fields {
			mix(&h, u64(len(f.name)))
			for c in f.name {
				mix(&h, u64(c))
			}
			mix(&h, u64(f.type))
			mix(&h, u64(f.offset))
			mix(&h, u64(f.bit_offset))
			mix(&h, u64(f.bit_width))
			mix(&h, 1 if f.is_using else 0)
			mix(&h, 1 if f.is_subtype else 0)
			mix(&h, u64(len(f.tag)))
			for c in f.tag {
				mix(&h, u64(c))
			}
		}
		mix(&h, u64(sd.size))
		mix(&h, u64(sd.align))
		mix(&h, 1 if sd.complete else 0)
		mix(&h, 1 if sd.is_raw_union else 0)
		mix(&h, 1 if sd.is_packed else 0)
		mix(&h, u64(sd.align_override))
		mix(&h, 1 if sd.is_bit_field else 0)
		mix(&h, u64(sd.bit_backing))
	}
	for &ud in tt.unions {
		mix(&h, u64(len(ud.variants)))
		for v in ud.variants {
			mix(&h, u64(v))
		}
		mix(&h, u64(ud.size))
		mix(&h, u64(ud.align))
		mix(&h, u64(ud.data_size))
		mix(&h, u64(ud.tag_offset))
		mix(&h, u64(ud.tag_size))
		mix(&h, 1 if ud.no_nil else 0)
		mix(&h, 1 if ud.shared_nil else 0)
		mix(&h, 1 if ud.complete else 0)
	}
	for &pd in tt.proc_types {
		mix(&h, u64(len(pd.params)))
		for p in pd.params {
			mix(&h, u64(p))
		}
		mix(&h, u64(len(pd.returns)))
		for p in pd.returns {
			mix(&h, u64(p))
		}
		for n in pd.param_names {
			mix(&h, u64(len(n)))
			for c in n {
				mix(&h, u64(c))
			}
		}
		mix(&h, 1 if pd.is_variadic else 0)
		mix(&h, 1 if pd.is_contextless else 0)
		mix(&h, u64(pd.variadic_elem))
		mix(&h, u64(pd.variadic_index))
	}
	return h
}

// remap_replayed_target maps a text offset from the cached layout to the
// current one for a call target recorded by helper_call. Targets always point
// at the entry stub or at an already replayed procedure.
@(private)
remap_replayed_target :: proc(cache: ^Emit_Cache, offsets: []int, placed: []bool, changed: []bool, target: int) -> (int, bool) {
	if target < cache.entry.end {
		return target, true
	}
	for j in 0 ..< len(cache.proc_ranges) {
		rr := cache.proc_ranges[j]
		if !rr.valid || target < rr.start || target >= rr.end {
			continue
		}
		if !placed[j] || changed[j] {
			// A changed procedure's new text has a different internal
			// layout: the old intra-procedure offset cannot be rebased.
			return 0, false
		}
		return offsets[j] + (target - rr.start), true
	}
	return 0, false
}
