// Parallel procedure emission.
//
// The procedure loop is the bulk of emission and every procedure is emitted
// into one shared Module_Builder, so it is single-threaded. Most procedures,
// however, never write shared state: they append their own instructions and
// record fixups that are resolved later. This file splits the loop in two:
//
//   Phase A (parallel): each worker owns a shard - a Module_Builder whose
//   text, rodata, data and fixup lists are private heap buffers and whose
//   type table is a copy with its own lazy memos. A procedure is emitted into
//   the shard; a shared item it needs is materialized in the shard's private
//   copies and recorded as a request (an interned string) or rejects the
//   procedure (a shared helper, a TLS global, a data slot). Accepted
//   procedures only reference shared items that already existed before the
//   loop or that their requests replay.
//
//   Phase B (serial): procedures are visited in program order - the same
//   order the reference loop uses. An accepted procedure's requests are
//   replayed against the shared state, its text is appended and its fixups
//   are re-based onto the shared lists; anything not accepted (or replayable
//   from a package store) is emitted by the reference path.
//
// The result is byte-identical to the serial loop by construction: accepted
// procedures emitted exactly the bytes the serial path would have emitted
// (they cannot observe anything the serial path would not have had yet), and
// the shared state evolves in the same order.
//
// This file is part of src/backend/x64.

package x64

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "base:runtime"
import "../../checked"
import "../../parallel"
import "../../types"
import elf "../../object/elf"

// Shard_Request is one shared item a shard materialized locally. Phase B
// replays them in order against the shared state and re-points every
// reference.
Shard_Request :: struct {
	// Local offset of the blob's first byte, after any alignment padding.
	local_off: int,
	// Alignment padding appended before local_off.
	pad:       int,
	// Bytes appended from local_off on (the blob plus its terminators).
	total:     int,
	// >1: the shared rodata is aligned to this before the blob is appended
	// (a #load blob's element alignment; the shard's local padding cannot be
	// reused because the shared position differs).
	align:     int,
	// Intern the blob as a NUL-terminated string (identical strings share
	// one address) instead of appending it verbatim.
	intern:    bool,
}

// SHARD_BASE is added to every shard-local offset. Shard offsets then never
// collide with module offsets, so a reference can be classified by value
// alone (below the base it is a shared offset, at or above it a shard one).
SHARD_BASE :: 1 << 40

// Shard_State is what a shard's Module_Builder sees of its shard: the reject
// flag the shared-state writers set instead of writing shared memory, and the
// requests of the procedure being emitted.
Shard_State :: struct {
	reject:   bool,
	requests: [dynamic]Shard_Request,
}

// Shard_Proc is one accepted procedure: its text range in the shard's text
// buffer and the lengths of every shard list around it (the fixup spans to
// merge). Rejected procedures leave nothing here - the shard truncates.
@(private)
Shard_Proc :: struct {
	text:   [2]int,
	before: Emit_Lens,
	after:  Emit_Lens,
	// The procedure's entries in the shard's request list.
	req:    [2]int,
	// The procedure's TLS references: span in the shard's tls_used list and
	// the tls_refs delta.
	tls:      [2]int,
	tls_refs: int,
}

// Emit_Shard is one worker's private emission state. It is created by the
// main thread and reused for every procedure the worker attempts.
@(private)
Emit_Shard :: struct {
	m:     Module_Builder,
	prog:  checked.Program,
	state: Shard_State,
	procs: [dynamic]Shard_Proc,
	// Scratch procedure offsets for emit_procedure's writes.
	offsets: []int,
}

// Shard_Result says where an accepted procedure ended up: shard index and
// slot in that shard's procs list. shard < 0 means not accepted.
@(private)
Shard_Result :: struct {
	shard: int,
	slot:  int,
}

@(private)
Emit_Par_Job :: struct {
	m:       ^Module_Builder,
	shards:  []Emit_Shard,
	results: []Shard_Result,
	attempt: []bool,
}

@(private)
shard_dyn :: proc($T: typeid, capacity: int) -> [dynamic]T {
	return make([dynamic]T, 0, capacity, runtime.heap_allocator())
}

// shard_infos copies a type table's info array for a shard. Entries are
// copied shallowly: their owned names stay with the original table, so only
// the array itself is ever freed.
@(private)
shard_infos :: proc(src: []types.Info) -> [dynamic]types.Info {
	dst := make([dynamic]types.Info, len(src), runtime.heap_allocator())
	copy(dst[:], src)
	return dst
}

@(private)
shard_map_id_int :: proc(src: map[types.ID]int) -> map[types.ID]int {
	dst := make(map[types.ID]int, len(src), runtime.heap_allocator())
	for k, v in src {
		dst[k] = v
	}
	return dst
}

// shard_init builds a shard from the main builder's state. Everything the
// serial loop could write is private: the text/rodata/data buffers, every
// fixup list and relocation list, the helper-offset maps, the TLS list, the
// deep-equality list, the proc-by-base and suffix memos. The shared maps a
// procedure may only read (interned strings, type-info offsets, ...) stay
// shared; writers that would touch them reject the procedure instead (see
// rodata_string and the helper ensures).
@(private)
shard_init :: proc(s: ^Emit_Shard, m: ^Module_Builder) {
	s.prog = m.program^
	// The type table's lazy memos write through pointers every copy shares:
	// give this shard its own so two threads never write one.
	s.prog.types.suffix_memo = nil
	s.prog.types.name_index = nil
	s.prog.types.nominal_cache = nil
	s.prog.types.nominal_valid = false
	// Emission may intern a type (a synthesized array or vector type). A
	// shard cannot create one in the shared table, so its table copy owns a
	// private infos array and is frozen: the interning appends land here and
	// the procedure is rejected at the length check below.
	s.prog.types.infos = shard_infos(m.program.types.infos[:])
	s.prog.types.frozen = true

	s.m = Module_Builder{
		program          = &s.prog,
		backend          = m.backend,
		freestanding     = m.freestanding,
		reachable        = m.reachable,
		reachable_globals = m.reachable_globals,
		global_offsets   = m.global_offsets,
		tls_offsets      = m.tls_offsets,
		rodata_strings   = m.rodata_strings,
		suffix_memo      = make(map[string]types.ID, 1024, runtime.heap_allocator()),
		proc_by_base     = make(map[string]int, 1024, runtime.heap_allocator()),
		hasher_offsets   = shard_map_id_int(m.hasher_offsets),
		equal_offsets    = shard_map_id_int(m.equal_offsets),
		hash_bytes_off   = m.hash_bytes_off,
		eq_bytes_off     = m.eq_bytes_off,
		hash_cstr_off    = m.hash_cstr_off,
		eq_cstr_off      = m.eq_cstr_off,
		hash_cstr16_off  = m.hash_cstr16_off,
		eq_cstr16_off    = m.eq_cstr16_off,
		tls_addr_off     = m.tls_addr_off,
		tls_refs         = m.tls_refs,
		tls_used         = shard_dyn(int, 16),
		deep_eq_pending  = shard_dyn(Deep_Eq_Pending, 16),
		call_fixups      = shard_dyn(Call_Fixup, 32),
		proc_value_fixups = shard_dyn(Call_Fixup, 8),
		helper_call_fixups = shard_dyn(Call_Fixup, 8),
		hasher_value_fixups = shard_dyn(Hasher_Fixup, 8),
		memcmp_fixups   = shard_dyn(Memcmp_Fixup, 8),
		bounds_fixups   = shard_dyn(Bounds_Fixup, 8),
		relocations     = shard_dyn(elf.Relocation, 16),
		ti_fixups       = shard_dyn(Ti_Fixup, 8),
		ti_table_relocs = shard_dyn(int, 4),
		map_info_fixups = shard_dyn(Data_Reloc_Fixup, 8),
		map_cell_fixups = shard_dyn(Data_Reloc_Fixup, 8),
		static_temp_fixups = shard_dyn(Static_Temp_Fixup, 8),
		rodata_proc_fixups = shard_dyn(Rodata_Proc_Fixup, 4),
		rodata         = shard_dyn(u8, 1 << 12),
		data           = shard_dyn(u8, 1 << 12),
	}
	s.m.shard = &s.state
	s.state.requests = shard_dyn(Shard_Request, 32)
	s.m.e.code = make([dynamic]u8, 0, 1 << 16, runtime.heap_allocator())
	s.procs = shard_dyn(Shard_Proc, 64)
	s.offsets = make([]int, len(m.program.procs), runtime.heap_allocator())
}

@(private)
shard_destroy :: proc(s: ^Emit_Shard) {
	m := &s.m
	delete(m.e.code)
	delete(m.rodata)
	delete(m.data)
	delete(m.tls_used)
	delete(m.deep_eq_pending)
	delete(m.call_fixups)
	delete(m.proc_value_fixups)
	delete(m.helper_call_fixups)
	delete(m.hasher_value_fixups)
	delete(m.memcmp_fixups)
	delete(m.bounds_fixups)
	delete(m.relocations)
	delete(m.ti_fixups)
	delete(m.ti_table_relocs)
	delete(m.map_info_fixups)
	delete(m.map_cell_fixups)
	delete(m.static_temp_fixups)
	delete(m.rodata_proc_fixups)
	delete(m.suffix_memo)
	delete(m.proc_by_base)
	delete(m.hasher_offsets)
	delete(m.equal_offsets)
	delete(s.state.requests)
	delete(s.procs)
	delete(s.offsets)
	delete(s.m.program.types.infos)
}

// shard_restore_main points every helper offset and seeded map of the shard
// back at the main builder's state. A rejected procedure may have materialized
// helpers into the shard (its own copies), and later procedures must not see
// those local offsets as if they were final.
@(private)
shard_restore_main :: proc(s: ^Emit_Shard, m: ^Module_Builder) {
	s.m.hash_bytes_off = m.hash_bytes_off
	s.m.eq_bytes_off = m.eq_bytes_off
	s.m.hash_cstr_off = m.hash_cstr_off
	s.m.eq_cstr_off = m.eq_cstr_off
	s.m.hash_cstr16_off = m.hash_cstr16_off
	s.m.eq_cstr16_off = m.eq_cstr16_off
	s.m.tls_addr_off = m.tls_addr_off
	s.m.tls_refs = m.tls_refs
	if len(s.m.hasher_offsets) != len(m.hasher_offsets) {
		clear(&s.m.hasher_offsets)
		for k, v in m.hasher_offsets {
			s.m.hasher_offsets[k] = v
		}
	}
	if len(s.m.equal_offsets) != len(m.equal_offsets) {
		clear(&s.m.equal_offsets)
		for k, v in m.equal_offsets {
			s.m.equal_offsets[k] = v
		}
	}
}

// shard_truncate drops everything a procedure appended to the shard,
// restoring the list lengths captured before it.
@(private)
shard_truncate :: proc(s: ^Emit_Shard, code_len: int, lens: Emit_Lens) {
	m := &s.m
	peep_resize(&m.e, code_len)
	resize(&m.rodata, lens.rodata)
	resize(&m.data, lens.data)
	resize(&m.call_fixups, lens.call_fixups)
	resize(&m.proc_value_fixups, lens.proc_value_fixups)
	resize(&m.helper_call_fixups, lens.helper_call_fixups)
	resize(&m.hasher_value_fixups, lens.hasher_value_fixups)
	resize(&m.memcmp_fixups, lens.memcmp_fixups)
	resize(&m.bounds_fixups, lens.bounds_fixups)
	resize(&m.relocations, lens.relocations)
	resize(&m.ti_fixups, lens.ti_fixups)
	resize(&m.ti_table_relocs, lens.ti_table_relocs)
	resize(&m.map_info_fixups, lens.map_info_fixups)
	resize(&m.map_cell_fixups, lens.map_cell_fixups)
	resize(&m.static_temp_fixups, lens.static_temp_fixups)
	resize(&m.deep_eq_pending, lens.deep_eq_fixups)
	resize(&m.rodata_proc_fixups, lens.rodata_proc_fixups)
	resize(&m.tls_used, 0)
}

// Shard_Reject names the first reason a shard's procedure cannot be merged;
// None accepts it. The counters are reported under ODINC_DEBUG_PAR_EMIT.
Shard_Reject :: enum u8 {
	None,
	Write,       // the reject flag: a shared-state writer was intercepted
	Raw_Rodata,  // rodata bytes no request describes
	Data,        // .data appended (a static temp)
	Type_Intern, // a type was interned in the table copy
	Error_Flag,  // asm_error / unplaced_ref
	Helper,      // a shared helper was materialized
	Hasher,      // a hasher/equality helper map grew
	Tls,         // a TLS global or helper was addressed
}

@(private)
shard_reject_counts: [Shard_Reject]int

// shard_accept reports whether a procedure emitted into the shard can be
// merged: it wrote no shared state (the shard's private copies are all still
// at their starting lengths) and requested nothing the serial path did not
// already have.
@(private)
shard_accept :: proc(s: ^Emit_Shard, m: ^Module_Builder) -> bool {
	r := shard_reject_reason(s, m)
	if r != .None {
		shard_reject_counts[r] += 1
	}
	return r == .None
}

@(private)
shard_reject_reason :: proc(s: ^Emit_Shard, m: ^Module_Builder) -> Shard_Reject {
	sm := &s.m
	// Every shard rodata byte must belong to a recorded request: a raw append
	// (a message blob, say) has no request to replay it from.
	covered := 0
	for r in s.state.requests {
		covered += r.pad + r.total
	}
	if s.state.reject {
		return .Write
	}
	if covered != len(sm.rodata) {
		return .Raw_Rodata
	}
	if len(sm.data) != 0 {
		return .Data
	}
	// A type interned during the emission is a shared-table write the shard
	// cannot replay: the private copy grew, so fall back.
	if len(sm.program.types.infos) != len(m.program.types.infos) {
		return .Type_Intern
	}
	// The module-level error flags are the serial path's too: a shard that
	// hit an unencodable asm operand (it already reported it to stderr) or an
	// unplaced reference must not be merged as if it had emitted fine - the
	// serial re-emission sets the flag on the module and fails the build.
	if sm.asm_error || sm.unplaced_ref {
		return .Error_Flag
	}
	// The TLS address helper is text shared by every caller, like the hashers:
	// materializing it is a fallback, addressing a TLS global is not (its
	// displacement comes from the shared layout).
	if sm.hash_bytes_off != m.hash_bytes_off || sm.eq_bytes_off != m.eq_bytes_off ||
	   sm.hash_cstr_off != m.hash_cstr_off || sm.eq_cstr_off != m.eq_cstr_off ||
	   sm.hash_cstr16_off != m.hash_cstr16_off || sm.eq_cstr16_off != m.eq_cstr16_off ||
	   sm.tls_addr_off != m.tls_addr_off {
		return .Helper
	}
	if len(sm.hasher_offsets) != len(m.hasher_offsets) || len(sm.equal_offsets) != len(m.equal_offsets) {
		return .Hasher
	}
	return .None
}

@(private)
par_emit_range :: proc(user: rawptr, worker: int, lo: int, hi: int) {
	job := cast(^Emit_Par_Job)user
	s := &job.shards[worker]
	m := job.m
	for i in lo ..< hi {
		if !job.attempt[i] {
			continue
		}
		code0 := len(s.m.e.code)
		lens0 := emit_lens(&s.m)
		req0 := len(s.state.requests)
		tls0 := len(s.m.tls_used)
		refs0 := s.m.tls_refs
		s.state.reject = false
		s.m.cur_proc = i
		s.m.e.arena_top = 0
		s.m.e.arena_pins = {}
		s.m.e.dbg_count = false
		s.m.e.dbg_peep = m.dbg_peep
		pstart, pend := emit_one_proc(&s.m, s.offsets, i)
		lens1 := emit_lens(&s.m)
		if shard_accept(s, m) {
			// Symbol names were built in this worker's arena, which is gone
			// once the worker returns: the accepted record must own copies.
			for &r in s.m.relocations[lens0.relocations:lens1.relocations] {
				if len(r.symbol) > 0 {
					r.symbol = strings.clone(r.symbol, runtime.heap_allocator())
				}
			}
			append(&s.procs, Shard_Proc{
				text = {pstart, pend}, before = lens0, after = lens1,
				req = {req0, len(s.state.requests)},
				tls = {tls0, len(s.m.tls_used)}, tls_refs = s.m.tls_refs - refs0,
			})
			job.results[i] = Shard_Result{shard = worker, slot = len(s.procs) - 1}
		} else {
			shard_truncate(s, code0, lens0)
			resize(&s.state.requests, req0)
			resize(&s.m.tls_used, tls0)
			shard_restore_main(s, m)
		}
	}
}

// merge_fixups appends one shard fixup range to the shared list, re-basing
// the text fields by `text_delta` and one cross-list index by `reloc_delta`
// (the shared relocation list's length before this procedure's were appended).
@(private)
merge_call_fixups :: proc(dst: ^[dynamic]Call_Fixup, src: []Call_Fixup, lo, hi, text_delta: int) {
	for f in src[lo:hi] {
		g := f
		g.disp_offset += text_delta
		append(dst, g)
	}
}

@(private)
merge_hasher_fixups :: proc(dst: ^[dynamic]Hasher_Fixup, src: []Hasher_Fixup, lo, hi, text_delta: int) {
	for f in src[lo:hi] {
		g := f
		g.disp_offset += text_delta
		append(dst, g)
	}
}

@(private)
merge_memcmp_fixups :: proc(dst: ^[dynamic]Memcmp_Fixup, src: []Memcmp_Fixup, lo, hi, text_delta: int) {
	for f in src[lo:hi] {
		g := f
		g.disp_offset += text_delta
		append(dst, g)
	}
}

@(private)
merge_bounds_fixups :: proc(dst: ^[dynamic]Bounds_Fixup, src: []Bounds_Fixup, lo, hi, text_delta: int) {
	for f in src[lo:hi] {
		g := f
		g.disp_offset += text_delta
		append(dst, g)
	}
}

@(private)
merge_deep_eq :: proc(dst: ^[dynamic]Deep_Eq_Pending, src: []Deep_Eq_Pending, lo, hi, text_delta: int) {
	for f in src[lo:hi] {
		g := f
		g.disp_offset += text_delta
		append(dst, g)
	}
}

@(private)
merge_ti_fixups :: proc(dst: ^[dynamic]Ti_Fixup, src: []Ti_Fixup, lo, hi, reloc_delta: int) {
	for f in src[lo:hi] {
		g := f
		g.reloc_index += reloc_delta
		append(dst, g)
	}
}

@(private)
merge_reloc_indices :: proc(dst: ^[dynamic]int, src: []int, lo, hi, reloc_delta: int) {
	for v in src[lo:hi] {
		append(dst, v + reloc_delta)
	}
}

@(private)
merge_data_reloc_fixups :: proc(dst: ^[dynamic]Data_Reloc_Fixup, src: []Data_Reloc_Fixup, lo, hi, reloc_delta: int) {
	for f in src[lo:hi] {
		g := f
		g.reloc_index += reloc_delta
		append(dst, g)
	}
}

// merge_shard_proc appends one accepted procedure to the main builder: its
// text, then every fixup list re-based onto the shared lists, then the
// relocations (text fields by the text delta; data fields already hold
// module offsets). The capture range is recorded as the serial path does.
@(private)
merge_shard_proc :: proc(m: ^Module_Builder, s: ^Emit_Shard, sp: Shard_Proc, i: int, offsets: []int, capture: ^Emit_Capture) {
	plens := emit_lens(m)
	text_start := len(m.e.code)
	// Mirror the serial path's offsets semantics: a foreign procedure that is
	// not a runtime stub is never placed (0), everything else starts at its
	// text. The shard's own offset cannot tell them apart - a procedure at the
	// very start of the shard's buffer also has local offset 0.
	pd_off := &m.program.procs[i]
	if pd_off.is_foreign && !is_stub_runtime_foreign(pd_off) {
		offsets[i] = 0
	} else {
		offsets[i] = text_start
	}
	append(&m.e.code, ..s.m.e.code[sp.text[0]:sp.text[1]])
	text_delta := text_start - sp.text[0]
	m.cur_proc = i
	// Replay this procedure's shared-item requests in order: the first
	// requester of an item materializes it in the shared state exactly where
	// the serial loop would have, later ones share it. Each request's local
	// range is then re-pointed.
	req_map := make([][3]int, len(s.state.requests[sp.req[0]:sp.req[1]]), context.temp_allocator)
	for r, k in s.state.requests[sp.req[0]:sp.req[1]] {
		idx := r.local_off - SHARD_BASE
		if r.align > 1 {
			for len(m.rodata) % r.align != 0 {
				append(&m.rodata, 0)
			}
		}
		global_off: int
		if r.intern {
			bytes := s.m.rodata[idx:idx + r.total - 2]
			if v, ok := m.rodata_strings[string(bytes)]; ok {
				global_off = v.off
			} else {
				global_off = len(m.rodata)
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
				m.rodata_strings[string(key)] = Rodata_String{off = global_off, owner = i}
			}
		} else {
			global_off = len(m.rodata)
			append(&m.rodata, ..s.m.rodata[idx:idx + r.total])
		}
		req_map[k] = [3]int{r.local_off, r.total, global_off}
	}
	if sp.tls_refs != 0 || sp.tls[1] > sp.tls[0] {
		tls_lo := len(m.tls_used)
		append(&m.tls_used, ..s.m.tls_used[sp.tls[0]:sp.tls[1]])
		m.tls_refs += sp.tls_refs
		if capture != nil {
			capture.proc_tls[i] = true
			if capture.proc_tls_globals != nil {
				capture.proc_tls_globals[i] = Span{lo = tls_lo, hi = len(m.tls_used)}
			}
		}
	}
	reloc_base := len(m.relocations)
	merge_call_fixups(&m.call_fixups, s.m.call_fixups[:], sp.before.call_fixups, sp.after.call_fixups, text_delta)
	merge_call_fixups(&m.proc_value_fixups, s.m.proc_value_fixups[:], sp.before.proc_value_fixups, sp.after.proc_value_fixups, text_delta)
	merge_call_fixups(&m.helper_call_fixups, s.m.helper_call_fixups[:], sp.before.helper_call_fixups, sp.after.helper_call_fixups, text_delta)
	merge_hasher_fixups(&m.hasher_value_fixups, s.m.hasher_value_fixups[:], sp.before.hasher_value_fixups, sp.after.hasher_value_fixups, text_delta)
	merge_memcmp_fixups(&m.memcmp_fixups, s.m.memcmp_fixups[:], sp.before.memcmp_fixups, sp.after.memcmp_fixups, text_delta)
	merge_bounds_fixups(&m.bounds_fixups, s.m.bounds_fixups[:], sp.before.bounds_fixups, sp.after.bounds_fixups, text_delta)
	merge_deep_eq(&m.deep_eq_pending, s.m.deep_eq_pending[:], sp.before.deep_eq_fixups, sp.after.deep_eq_fixups, text_delta)
	// A fixup's relocation index is shard-relative: shift it by where the
	// shard's list entries land in the shared one.
	reloc_delta := reloc_base - sp.before.relocations
	merge_data_reloc_fixups(&m.map_info_fixups, s.m.map_info_fixups[:], sp.before.map_info_fixups, sp.after.map_info_fixups, reloc_delta)
	merge_data_reloc_fixups(&m.map_cell_fixups, s.m.map_cell_fixups[:], sp.before.map_cell_fixups, sp.after.map_cell_fixups, reloc_delta)
	merge_ti_fixups(&m.ti_fixups, s.m.ti_fixups[:], sp.before.ti_fixups, sp.after.ti_fixups, reloc_delta)
	merge_reloc_indices(&m.ti_table_relocs, s.m.ti_table_relocs[:], sp.before.ti_table_relocs, sp.after.ti_table_relocs, reloc_delta)
	for r in s.m.relocations[sp.before.relocations:sp.after.relocations] {
		g := r
		if g.reloc_section == .Text || g.reloc_section == .Undefined {
			g.offset += u64(text_delta)
		}
		if g.target == .Rodata {
			// A reference into a replayed request. The lea addend convention is
			// `blob start - 4`, which is checked exactly first: the trailing
			// range of one blob overlaps the pre-addend of the next, so a range
			// test alone could attribute a reference to the wrong request.
			// Interior references (a UTF-16 terminator, say) then fall in a
			// blob's [start, start + len + 2) range, and those tile.
			matched := false
			for rm in req_map {
				if g.addend == i64(rm[0]) - 4 {
					g.addend = i64(rm[2]) - 4
					matched = true
					break
				}
			}
			if !matched {
				for rm in req_map {
					if g.addend >= i64(rm[0]) && g.addend < i64(rm[0] + rm[1] + 2) {
						g.addend = i64(rm[2]) + (g.addend - i64(rm[0]))
						break
					}
				}
			}
		}
		append(&m.relocations, g)
	}
	if capture != nil {
		capture.proc_ranges[i] = emit_range(text_start, len(m.e.code), plens, emit_lens(m))
		if capture.proc_tls_globals != nil && !capture.proc_tls[i] {
			capture.proc_tls_globals[i] = Span{lo = len(m.tls_used), hi = len(m.tls_used)}
		}
	}
}

// pkg_cache_has_replay reports whether any package emission entry exists on
// disk: a replaying procedure writes shared state (spliced text, interned
// strings, re-based fixups), so the parallel phase is only worth running when
// nothing can replay. Entries load lazily, so the file's presence is what is
// checked here (a concurrent writer can still create one later; the serial
// phase tries the replay first, which keeps that correct).
@(private)
pkg_cache_has_replay :: proc(c: ^Pkg_Emit_Cache) -> bool {
	if c == nil {
		return false
	}
	for k in c.keys {
		if k == {} {
			continue
		}
		path := pkg_emit_path(c.dir, k)
		exists := os.exists(path)
		delete(path)
		if exists {
			return true
		}
	}
	return false
}

// parallel_emit_eligible decides whether the procedure loop may use the
// two-phase path: direct backend, no debug-size attribution, and nothing to
// replay. ODINC_PARALLEL_WORKERS=0/1 disables it (the serial path is the
// reference).
@(private)
parallel_emit_eligible :: proc(m: ^Module_Builder, capture: ^Emit_Capture, pkg_cache: ^Pkg_Emit_Cache) -> bool {
	if m.backend != .Direct || m.dbg_sizes || m.shared {
		return false
	}
	if pkg_cache_has_replay(pkg_cache) {
		return false
	}
	return parallel.worker_count() > 1
}

// emit_proc_serial emits procedure i the reference way: package replay (when
// `replay`), the strict-replay checks, the debug bookkeeping and the capture
// range. Returns false when the emission must abort (a package store miss).
@(private)
emit_proc_serial :: proc(m: ^Module_Builder, offsets: []int, i: int, capture: ^Emit_Capture, pkg_cache: ^Pkg_Emit_Cache, replay := true) -> bool {
	// Foreign stubs and stub declarations have no text of their own: the
	// emitter lowers them from name and signature exactly like a full build,
	// so a record lookup could only report a miss (and a pruned package's
	// stub must not abort on it).
	pd_rp := &m.program.procs[i]
	if replay && pkg_cache != nil && !pd_rp.is_foreign && !pd_rp.is_stub && pkg_emit_try_replay(m, offsets, i, capture, pkg_cache) {
		return true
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
		return false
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
		append(&m.dbg_proc_sizes, Dbg_Proc_Size{name = m.program.procs[i].name, bytes = len(m.e.code) - dbg_start, start = dbg_start, index = i})
	}
	if os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
		// Every emitted procedure, direct ones included. Offsets are
		// module offsets: the linker prints the text's virtual address
		// under the same environment variable.
		fmt.eprintfln("emit: %s @%d", m.program.procs[i].name, offsets[i])
	}
	return true
}

// emit_procs_parallel runs the two-phase procedure loop. Returns false when
// the emission must abort (see emit_proc_serial).
@(private)
emit_procs_parallel :: proc(m: ^Module_Builder, offsets: []int, capture: ^Emit_Capture, pkg_cache: ^Pkg_Emit_Cache) -> bool {
	proc_count := len(m.program.procs)
	workers := parallel.worker_count()
	if workers > proc_count {
		workers = proc_count
	}
	shards := make([]Emit_Shard, workers, runtime.heap_allocator())
	defer {
		for &s in shards {
			shard_destroy(&s)
		}
		delete(shards, runtime.heap_allocator())
	}
	for w in 0 ..< workers {
		shard_init(&shards[w], m)
	}
	results := make([]Shard_Result, proc_count, runtime.heap_allocator())
	defer delete(results, runtime.heap_allocator())
	attempt := make([]bool, proc_count, runtime.heap_allocator())
	defer delete(attempt, runtime.heap_allocator())
	for i in 0 ..< proc_count {
		results[i].shard = -1
		attempt[i] = m.reachable[i]
	}
	job := Emit_Par_Job{m = m, shards = shards, results = results, attempt = attempt}
	t_par0 := time.tick_now()
	parallel.for_range(proc_count, workers, par_emit_range, &job)
	t_par1 := time.tick_now()
	if os.get_env("ODINC_DEBUG_PAR_EMIT", context.temp_allocator) != "" {
		fmt.eprintfln("[par-emit] phase A %.1f ms", time.duration_milliseconds(time.tick_diff(t_par0, t_par1)))
		acc, tot := 0, 0
		for i in 0 ..< proc_count {
			if !attempt[i] { continue }
			tot += 1
			if results[i].shard >= 0 { acc += 1 }
		}
		fmt.eprintfln("[par-emit] workers %d attempted %d accepted %d", workers, tot, acc)
		for r in Shard_Reject {
			if r != .None && shard_reject_counts[r] > 0 {
				fmt.eprintfln("[par-emit]   fallback %v: %d", r, shard_reject_counts[r])
			}
		}
	}

	// Phase B: the reference loop's order over the shared state. An accepted
	// procedure is merged; everything else takes the serial path exactly.
	for i in 0 ..< proc_count {
		if !m.reachable[i] {
			continue
		}
		// The package emission store keeps priority over the shard: its record
		// is the byte-exact emission of an earlier build, and it writes shared
		// state the shard cannot have seen.
		if pkg_cache != nil && pkg_emit_try_replay(m, offsets, i, capture, pkg_cache) {
			continue
		}
		if res := results[i]; res.shard >= 0 {
			merge_shard_proc(m, &shards[res.shard], shards[res.shard].procs[res.slot], i, offsets, capture)
			continue
		}
		if !emit_proc_serial(m, offsets, i, capture, pkg_cache, false) {
			return false
		}
	}
	if os.get_env("ODINC_DEBUG_PAR_EMIT", context.temp_allocator) != "" {
		fmt.eprintfln("[par-emit] phase B %.1f ms", time.duration_milliseconds(time.tick_diff(t_par1, time.tick_now())))
	}
	return true
}
