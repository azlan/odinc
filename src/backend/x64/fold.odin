// Identical code folding over the emitted text image.
//
// Odin monomorphizes generic procedures and the same helper body can be
// emitted once per specialization or package, so the text image regularly
// holds several byte-identical copies of a body. After every procedure body
// has been emitted, bodies that are structurally identical are merged into one
// representative and the duplicates' bytes are removed from the image:
//
// - the bytes outside patched sites (call displacements, helper calls,
//   relocation fields) are equal;
// - the fixups at the same relative positions have the same kinds and
//   equivalent targets: procedure targets are compared by folding class
//   (the fixed point over the call graph), helper targets by identity, type
//   hasher/equality fixups by type id;
// - the relocations at the same relative positions are identical (kind,
//   target section, symbol, addend), so a folded body references exactly the
//   same data.
//
// The class computation starts from a partition by (length, masked bytes,
// fixup and relocation shape with procedure targets wildcarded) and refines
// by callee class until stable: that is the greatest fixed point of the
// equivalence, so two merged bodies behave identically for every input (their
// callees are themselves merged and equivalent).
//
// Procedures whose address is observable are never merged: an exported
// procedure, one whose address is taken (proc value fixups, procedure
// addresses stored in @(rodata) globals, runtime init descriptors), or one
// targeted by a call into its middle (relative calls from replayed package
// records). Merging those would change pointer identity or intra-procedure
// targets.
//
// The fold runs at the start of finish_module, before call displacements are
// patched: every later patch resolves through the folded offsets, so calls to
// a merged procedure land on its representative.

package x64

import types "../../types"
import elf "../../object/elf"

@(private)
Fold_Kind :: enum u8 {
	Call,
	Proc_Value,
	Hasher,
	Memcmp,
	Bounds,
	Deep_Eq,
	Helper_Call,
}

// One patched field inside a procedure body, at an absolute text position.
@(private)
Fold_Ref :: struct {
	pos:    int,
	kind:   Fold_Kind,
	// Call/Proc_Value: callee procedure index. Helper_Call: absolute text
	// offset of the shared helper.
	target: int,
	tid:    types.ID, // Hasher, Deep_Eq
	key:    int,      // Memcmp
}

// One relocation whose site is inside a procedure body.
@(private)
Fold_Reloc :: struct {
	pos:    int,
	kind:   elf.Reloc_Kind,
	target: elf.Reloc_Target,
	addend: i64,
	symbol: string,
	// Identity of a reference whose addend is only resolved after the fold
	// (type info, type table, map info): bodies equal in bytes but different
	// here point at different data once patched and must not be merged.
	tag_kind: Fold_Tag_Kind,
	tag_id:   u64,
}

// A relocation patched by a fixup list after the fold. At fold time every one
// of these fields still holds a placeholder, so the tag is what distinguishes
// them.
@(private)
Fold_Tag_Kind :: enum u8 {
	None,
	Type_Info,
	Type_Table,
	Map_Info,
	Map_Cell,
}

@(private)
Fold_Tag :: struct {
	kind: Fold_Tag_Kind,
	id:   u64,
}

@(private)
Fold :: struct {
	code:    []u8,
	start:   []int,
	end:     []int,
	emitted: [dynamic]int,
	refs:    [dynamic]Fold_Ref,
	relocs:  [dynamic]Fold_Reloc,
	ref_span:   []Span,
	reloc_span: []Span,
	no_fold: []bool,
	class:   []int,
	rep:     []int,
	folded:  []bool,
	// Compaction: shifts[k] bytes are removed before emitted[k]'s start.
	shifts:        []int,
	total_removed: int,
	text_end:      int,
	folded_procs:  int,
	folded_bytes:  int,
}

// fold_find_proc returns the procedure whose body contains text position pos,
// or -1 outside every body.
@(private)
fold_find_proc :: proc(f: ^Fold, pos: int) -> int {
	if len(f.emitted) == 0 || pos < f.start[f.emitted[0]] || pos >= f.text_end {
		return -1
	}
	lo, hi := 0, len(f.emitted) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if f.start[f.emitted[mid]] <= pos {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	i := f.emitted[lo]
	if pos < f.end[i] {
		return i
	}
	return -1
}

// fold_lists_sorted reports whether every fixup list, and the text-section part
// of the relocation list, is in increasing text order (the span walk needs it).
@(private)
fold_lists_sorted :: proc(m: ^Module_Builder) -> bool {
	for k in 1 ..< len(m.call_fixups) {
		if m.call_fixups[k].disp_offset < m.call_fixups[k - 1].disp_offset { return false }
	}
	for k in 1 ..< len(m.proc_value_fixups) {
		if m.proc_value_fixups[k].disp_offset < m.proc_value_fixups[k - 1].disp_offset { return false }
	}
	for k in 1 ..< len(m.hasher_value_fixups) {
		if m.hasher_value_fixups[k].disp_offset < m.hasher_value_fixups[k - 1].disp_offset { return false }
	}
	for k in 1 ..< len(m.memcmp_fixups) {
		if m.memcmp_fixups[k].disp_offset < m.memcmp_fixups[k - 1].disp_offset { return false }
	}
	for k in 1 ..< len(m.bounds_fixups) {
		if m.bounds_fixups[k].disp_offset < m.bounds_fixups[k - 1].disp_offset { return false }
	}
	for k in 1 ..< len(m.deep_eq_pending) {
		if m.deep_eq_pending[k].disp_offset < m.deep_eq_pending[k - 1].disp_offset { return false }
	}
	for k in 1 ..< len(m.helper_call_fixups) {
		if m.helper_call_fixups[k].disp_offset < m.helper_call_fixups[k - 1].disp_offset { return false }
	}
	last := -1
	for rel in m.relocations {
		if rel.reloc_section != .Undefined && rel.reloc_section != .Text {
			continue
		}
		if int(rel.offset) < last { return false }
		last = int(rel.offset)
	}
	return true
}

// fold_reloc_tags names every relocation whose field is patched by a fixup
// list after the fold. Two bodies that differ only in such a reference have
// byte-identical masked text and identical placeholder relocations, so without
// the tag they would be merged and the folded body would silently use the
// representative's type info (M8.221: abi_fill($T) specializations sharing the
// first T's type information).
@(private)
fold_reloc_tags :: proc(m: ^Module_Builder) -> []Fold_Tag {
	if len(m.relocations) == 0 {
		return nil
	}
	tags := make([]Fold_Tag, len(m.relocations), context.temp_allocator)
	for fix in m.ti_fixups {
		if fix.reloc_index >= 0 && fix.reloc_index < len(tags) {
			tags[fix.reloc_index] = Fold_Tag{kind = .Type_Info, id = u64(fix.tid)}
		}
	}
	for idx in m.ti_table_relocs {
		if idx >= 0 && idx < len(tags) {
			tags[idx] = Fold_Tag{kind = .Type_Table}
		}
	}
	for fix in m.map_info_fixups {
		if fix.reloc_index >= 0 && fix.reloc_index < len(tags) {
			tags[fix.reloc_index] = Fold_Tag{kind = .Map_Info, id = u64(fix.tid)}
		}
	}
	for fix in m.map_cell_fixups {
		if fix.reloc_index >= 0 && fix.reloc_index < len(tags) {
			tags[fix.reloc_index] = Fold_Tag{kind = .Map_Cell, id = u64(fix.tid)}
		}
	}
	return tags
}

// fold_collect assigns every patched field and text relocation to the
// procedure body that contains it.
@(private)
fold_collect :: proc(f: ^Fold, m: ^Module_Builder) -> bool {
	n := len(m.program.procs)
	f.ref_span = make([]Span, n)
	f.reloc_span = make([]Span, n)
	if !fold_lists_sorted(m) {
		return false
	}
	tags := fold_reloc_tags(m)
	cur_call, cur_pval, cur_hash, cur_mem, cur_bnd, cur_deq, cur_help := 0, 0, 0, 0, 0, 0, 0
	cur_rel := 0
	for i in f.emitted {
		s, e := f.start[i], f.end[i]
		lo := len(f.refs)
		for cur_call < len(m.call_fixups) && m.call_fixups[cur_call].disp_offset < s { cur_call += 1 }
		for cur_call < len(m.call_fixups) && m.call_fixups[cur_call].disp_offset < e {
			fix := m.call_fixups[cur_call]
			append(&f.refs, Fold_Ref{pos = fix.disp_offset, kind = .Call, target = fix.callee})
			cur_call += 1
		}
		for cur_pval < len(m.proc_value_fixups) && m.proc_value_fixups[cur_pval].disp_offset < s { cur_pval += 1 }
		for cur_pval < len(m.proc_value_fixups) && m.proc_value_fixups[cur_pval].disp_offset < e {
			fix := m.proc_value_fixups[cur_pval]
			append(&f.refs, Fold_Ref{pos = fix.disp_offset, kind = .Proc_Value, target = fix.callee})
			cur_pval += 1
		}
		for cur_hash < len(m.hasher_value_fixups) && m.hasher_value_fixups[cur_hash].disp_offset < s { cur_hash += 1 }
		for cur_hash < len(m.hasher_value_fixups) && m.hasher_value_fixups[cur_hash].disp_offset < e {
			fix := m.hasher_value_fixups[cur_hash]
			append(&f.refs, Fold_Ref{pos = fix.disp_offset, kind = .Hasher, tid = fix.tid})
			cur_hash += 1
		}
		for cur_mem < len(m.memcmp_fixups) && m.memcmp_fixups[cur_mem].disp_offset < s { cur_mem += 1 }
		for cur_mem < len(m.memcmp_fixups) && m.memcmp_fixups[cur_mem].disp_offset < e {
			fix := m.memcmp_fixups[cur_mem]
			append(&f.refs, Fold_Ref{pos = fix.disp_offset, kind = .Memcmp, key = fix.key})
			cur_mem += 1
		}
		for cur_bnd < len(m.bounds_fixups) && m.bounds_fixups[cur_bnd].disp_offset < s { cur_bnd += 1 }
		for cur_bnd < len(m.bounds_fixups) && m.bounds_fixups[cur_bnd].disp_offset < e {
			fix := m.bounds_fixups[cur_bnd]
			append(&f.refs, Fold_Ref{pos = fix.disp_offset, kind = .Bounds})
			cur_bnd += 1
		}
		for cur_deq < len(m.deep_eq_pending) && m.deep_eq_pending[cur_deq].disp_offset < s { cur_deq += 1 }
		for cur_deq < len(m.deep_eq_pending) && m.deep_eq_pending[cur_deq].disp_offset < e {
			fix := m.deep_eq_pending[cur_deq]
			append(&f.refs, Fold_Ref{pos = fix.disp_offset, kind = .Deep_Eq, tid = fix.tid})
			cur_deq += 1
		}
		for cur_help < len(m.helper_call_fixups) && m.helper_call_fixups[cur_help].disp_offset < s { cur_help += 1 }
		for cur_help < len(m.helper_call_fixups) && m.helper_call_fixups[cur_help].disp_offset < e {
			fix := m.helper_call_fixups[cur_help]
			append(&f.refs, Fold_Ref{pos = fix.disp_offset, kind = .Helper_Call, target = fix.callee})
			cur_help += 1
		}
		f.ref_span[i] = Span{lo = lo, hi = len(f.refs)}

		lo = len(f.relocs)
		for cur_rel < len(m.relocations) {
			rel := m.relocations[cur_rel]
			if rel.reloc_section != .Undefined && rel.reloc_section != .Text {
				cur_rel += 1
				continue
			}
			pos := int(rel.offset)
			if pos >= e { break }
			if pos >= s {
				tag := Fold_Tag{}
				if cur_rel < len(tags) {
					tag = tags[cur_rel]
				}
				append(&f.relocs, Fold_Reloc{
					pos = pos, kind = rel.kind, target = rel.target,
					addend = rel.addend, symbol = rel.symbol,
					tag_kind = tag.kind, tag_id = tag.id,
				})
			}
			cur_rel += 1
		}
		f.reloc_span[i] = Span{lo = lo, hi = len(f.relocs)}
	}
	return true
}

// fold_fill_masked copies body i into buf and zeroes every patched field, so
// structurally equal bodies compare equal regardless of their stale contents.
@(private)
fold_fill_masked :: proc(f: ^Fold, buf: []u8, i: int) -> []u8 {
	s, e := f.start[i], f.end[i]
	size := e - s
	copy(buf[:size], f.code[s:e])
	rs := f.ref_span[i]
	for r in f.refs[rs.lo:rs.hi] {
		for k in 0 ..< 4 {
			p := r.pos - s + k
			if p >= 0 && p < size { buf[p] = 0 }
		}
	}
	ls := f.reloc_span[i]
	for r in f.relocs[ls.lo:ls.hi] {
		width := 4
		if r.kind == .Abs64 { width = 8 }
		for k in 0 ..< width {
			p := r.pos - s + k
			if p >= 0 && p < size { buf[p] = 0 }
		}
	}
	return buf[:size]
}

// fold_mix_bytes hashes a byte range eight bytes at a time with one multiply
// per word (the compiler itself is built without optimization, so a per-byte
// hash call would show up in build time). Collisions are resolved by the exact
// comparison in the partition, so a single accumulator is enough. The buffer
// is a scratch allocation (16-byte aligned), so reading it as u64 words is
// both aligned and cheaper than eight bounds-checked byte loads.
@(private)
fold_mix_bytes :: proc(h: ^Hasher, b: []u8) {
	hb: u64 = 0xcbf29ce484222325
	words := len(b) / 8
	if words > 0 {
		wp := cast([^]u64)rawptr(&b[0])
		for k in 0 ..< words {
			hb = (hb ~ wp[k]) * 0x100000001b3
		}
	}
	tail: u64 = 0
	for k in words * 8 ..< len(b) {
		tail = (tail << 8) | u64(b[k])
	}
	hb = (hb ~ tail) * 0x100000001b3
	hs_u64(h, hb)
	hs_int(h, len(b))
}

// fold_hash is the equivalence key of procedure i. With use_classes it only
// covers the refinement part - the previous class and the class of every
// procedure target - because procedures inside one class already proved their
// bytes, fixups and relocations equal; the first partition hashes everything
// with procedure targets wildcarded.
@(private)
fold_hash :: proc(f: ^Fold, scratch: []u8, i: int, use_classes: bool) -> [2]u64 {
	h := hs_init()
	rs := f.ref_span[i]
	if use_classes {
		hs_int(&h, f.class[i])
		for r in f.refs[rs.lo:rs.hi] {
			hs_int(&h, r.pos - f.start[i])
			hs_u64(&h, u64(r.kind))
			switch r.kind {
			case .Call, .Proc_Value:
				hs_int(&h, f.class[r.target])
			case .Helper_Call:
				hs_int(&h, r.target)
			case .Hasher, .Deep_Eq:
				hs_u64(&h, u64(r.tid))
			case .Memcmp:
				hs_int(&h, r.key)
			case .Bounds:
			}
		}
		return [2]u64{h.a, h.b}
	}
	body := fold_fill_masked(f, scratch, i)
	hs_int(&h, len(body))
	fold_mix_bytes(&h, body)
	hs_int(&h, rs.hi - rs.lo)
	for r in f.refs[rs.lo:rs.hi] {
		hs_int(&h, r.pos - f.start[i])
		hs_u64(&h, u64(r.kind))
		switch r.kind {
		case .Call, .Proc_Value:
			hs_u64(&h, 0xffffffffffffffff)
		case .Helper_Call:
			hs_int(&h, r.target)
		case .Hasher, .Deep_Eq:
			hs_u64(&h, u64(r.tid))
		case .Memcmp:
			hs_int(&h, r.key)
		case .Bounds:
		}
	}
	ls := f.reloc_span[i]
	hs_int(&h, ls.hi - ls.lo)
	for r in f.relocs[ls.lo:ls.hi] {
		hs_int(&h, r.pos - f.start[i])
		hs_u64(&h, u64(r.kind))
		hs_u64(&h, u64(r.target))
		hs_u64(&h, transmute(u64)r.addend)
		hs_str(&h, r.symbol)
		hs_u64(&h, u64(r.tag_kind))
		hs_u64(&h, r.tag_id)
	}
	return [2]u64{h.a, h.b}
}

// fold_equal is the exact comparison behind the hash partition. On the first
// partition it checks masked bytes, fixup structure and relocations; on a
// refinement round it only has to compare the procedure-target class vectors
// (everything else is equal inside a previous class already).
@(private)
fold_equal :: proc(f: ^Fold, buf_a, buf_b: []u8, a, b: int, use_classes: bool) -> bool {
	ra := f.refs[f.ref_span[a].lo:f.ref_span[a].hi]
	rb := f.refs[f.ref_span[b].lo:f.ref_span[b].hi]
	if len(ra) != len(rb) {
		return false
	}
	if use_classes {
		for r, k in ra {
			q := rb[k]
			if r.pos - f.start[a] != q.pos - f.start[b] || r.kind != q.kind {
				return false
			}
			#partial switch r.kind {
			case .Call, .Proc_Value:
				if f.class[r.target] != f.class[q.target] {
					return false
				}
			}
		}
		return true
	}
	if f.end[a] - f.start[a] != f.end[b] - f.start[b] {
		return false
	}
	for r, k in ra {
		q := rb[k]
		if r.pos - f.start[a] != q.pos - f.start[b] { return false }
		if r.kind != q.kind { return false }
		switch r.kind {
		case .Call, .Proc_Value:
		case .Helper_Call:
			if r.target != q.target { return false }
		case .Hasher, .Deep_Eq:
			if r.tid != q.tid { return false }
		case .Memcmp:
			if r.key != q.key { return false }
		case .Bounds:
		}
	}
	la := f.relocs[f.reloc_span[a].lo:f.reloc_span[a].hi]
	lb := f.relocs[f.reloc_span[b].lo:f.reloc_span[b].hi]
	if len(la) != len(lb) {
		return false
	}
	for r, k in la {
		q := lb[k]
		if r.pos - f.start[a] != q.pos - f.start[b] { return false }
		if r.kind != q.kind || r.target != q.target || r.addend != q.addend || r.symbol != q.symbol { return false }
		if r.tag_kind != q.tag_kind || r.tag_id != q.tag_id { return false }
	}
	ba := fold_fill_masked(f, buf_a, a)
	bb := fold_fill_masked(f, buf_b, b)
	for k in 0 ..< len(ba) {
		if ba[k] != bb[k] { return false }
	}
	return true
}

// fold_partition groups the emitted procedures by the current equivalence key
// and returns the number of classes. Class ids are assigned in procedure index
// order, so the result is deterministic.
@(private)
fold_partition :: proc(f: ^Fold, scratch_a, scratch_b: []u8, use_classes: bool) -> int {
	next := make([]int, len(f.class), context.temp_allocator)
	buckets := make(map[[2]u64][dynamic]int, 256)
	defer {
		for _, v in buckets {
			delete(v)
		}
		delete(buckets)
	}
	next_id := 0
	for i in f.emitted {
		key := fold_hash(f, scratch_a, i, use_classes)
		matched := false
		if bucket, ok := buckets[key]; ok {
			for rep in bucket {
				if fold_equal(f, scratch_a, scratch_b, rep, i, use_classes) {
					next[i] = next[rep]
					matched = true
					break
				}
			}
		}
		if !matched {
			next[i] = next_id
			next_id += 1
			bucket := buckets[key]
			append(&bucket, i)
			buckets[key] = bucket
		}
	}
	for i in f.emitted {
		f.class[i] = next[i]
	}
	return next_id
}

// fold_pos maps a pre-fold text position to its compacted position, or -1 when
// it lies inside a folded body (the field is then dropped).
@(private)
fold_pos :: proc(f: ^Fold, pos: int) -> int {
	if len(f.emitted) == 0 {
		return pos
	}
	if pos < f.start[f.emitted[0]] {
		return pos
	}
	if pos >= f.text_end {
		return pos - f.total_removed
	}
	lo, hi := 0, len(f.emitted) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if f.start[f.emitted[mid]] <= pos {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	i := f.emitted[lo]
	if f.folded[i] {
		return -1
	}
	return pos - f.shifts[lo]
}

// fold_pos_any maps a pre-fold text position into the folded layout even when
// it lies inside a folded body: that body's bytes live on in the
// representative at the same relative position. Requires the final offsets.
@(private)
fold_pos_any :: proc(f: ^Fold, offsets: []int, pos: int) -> int {
	if pos <= 0 {
		return pos
	}
	i := fold_find_proc(f, pos)
	if i < 0 {
		return fold_pos(f, pos)
	}
	return offsets[i] + (pos - f.start[i])
}

// fold_pos_end maps an exclusive end boundary. A boundary exactly at a folded
// body's start is not inside that body: it is the end of the preceding span,
// so it maps to the folded body's (zero-width) new position instead of being
// dropped like fold_pos would.
@(private)
fold_pos_end :: proc(f: ^Fold, pos: int) -> int {
	if len(f.emitted) == 0 {
		return pos
	}
	if pos <= f.start[f.emitted[0]] {
		return pos
	}
	if pos >= f.text_end {
		return pos - f.total_removed
	}
	lo, hi := 0, len(f.emitted) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if f.start[f.emitted[mid]] < pos {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return pos - f.shifts[lo]
}

@(private)
fold_compact_calls :: proc(list: ^[dynamic]Call_Fixup, f: ^Fold) -> []int {
	n := len(list^)
	prefix := make([]int, n + 1, context.temp_allocator)
	kept := 0
	for v, k in list^ {
		prefix[k] = kept
		np := fold_pos(f, v.disp_offset)
		if np < 0 { continue }
		list[kept] = Call_Fixup{disp_offset = np, callee = v.callee}
		kept += 1
	}
	prefix[n] = kept
	resize(list, kept)
	return prefix
}

@(private)
fold_compact_hashers :: proc(list: ^[dynamic]Hasher_Fixup, f: ^Fold) -> []int {
	n := len(list^)
	prefix := make([]int, n + 1, context.temp_allocator)
	kept := 0
	for v, k in list^ {
		prefix[k] = kept
		np := fold_pos(f, v.disp_offset)
		if np < 0 { continue }
		list[kept] = Hasher_Fixup{disp_offset = np, tid = v.tid}
		kept += 1
	}
	prefix[n] = kept
	resize(list, kept)
	return prefix
}

@(private)
fold_compact_memcmp :: proc(list: ^[dynamic]Memcmp_Fixup, f: ^Fold) -> []int {
	n := len(list^)
	prefix := make([]int, n + 1, context.temp_allocator)
	kept := 0
	for v, k in list^ {
		prefix[k] = kept
		np := fold_pos(f, v.disp_offset)
		if np < 0 { continue }
		list[kept] = Memcmp_Fixup{disp_offset = np, key = v.key}
		kept += 1
	}
	prefix[n] = kept
	resize(list, kept)
	return prefix
}

@(private)
fold_compact_bounds :: proc(list: ^[dynamic]Bounds_Fixup, f: ^Fold) -> []int {
	n := len(list^)
	prefix := make([]int, n + 1, context.temp_allocator)
	kept := 0
	for v, k in list^ {
		prefix[k] = kept
		np := fold_pos(f, v.disp_offset)
		if np < 0 { continue }
		list[kept] = Bounds_Fixup{disp_offset = np}
		kept += 1
	}
	prefix[n] = kept
	resize(list, kept)
	return prefix
}

@(private)
fold_compact_deep_eq :: proc(list: ^[dynamic]Deep_Eq_Pending, f: ^Fold) -> []int {
	n := len(list^)
	prefix := make([]int, n + 1, context.temp_allocator)
	kept := 0
	for v, k in list^ {
		prefix[k] = kept
		np := fold_pos(f, v.disp_offset)
		if np < 0 { continue }
		list[kept] = Deep_Eq_Pending{disp_offset = np, tid = v.tid}
		kept += 1
	}
	prefix[n] = kept
	resize(list, kept)
	return prefix
}

@(private)
fold_compact_relocs :: proc(list: ^[dynamic]elf.Relocation, f: ^Fold) -> []int {
	n := len(list^)
	prefix := make([]int, n + 1, context.temp_allocator)
	kept := 0
	for v, k in list^ {
		prefix[k] = kept
		rel := v
		if rel.reloc_section == .Undefined || rel.reloc_section == .Text {
			np := fold_pos(f, int(rel.offset))
			if np < 0 { continue }
			rel.offset = u64(np)
		}
		list[kept] = rel
		kept += 1
	}
	prefix[n] = kept
	resize(list, kept)
	return prefix
}

// fold_remap_index maps a relocation index through a compaction prefix,
// returning -1 when the relocation was dropped.
@(private)
fold_remap_index :: proc(idx: int, prefix: []int) -> int {
	if idx < 0 || idx + 1 >= len(prefix) {
		return -1
	}
	if prefix[idx] == prefix[idx + 1] {
		return -1
	}
	return prefix[idx]
}

// fold_compact_by_reloc compacts a fixup list keyed by a relocation index: an
// entry whose relocation was dropped is removed, the rest are remapped through
// pref_rel. Returns the compaction prefix (prefix[k] = kept entries before k)
// so capture spans over this list can be rebased with it.
@(private)
fold_compact_by_reloc :: proc(list: ^[dynamic]$T, pref_rel: []int) -> []int {
	n := len(list^)
	prefix := make([]int, n + 1, context.temp_allocator)
	kept := 0
	for v, k in list^ {
		prefix[k] = kept
		ni := fold_remap_index(v.reloc_index, pref_rel)
		if ni < 0 {
			continue
		}
		w := v
		w.reloc_index = ni
		list[kept] = w
		kept += 1
	}
	prefix[n] = kept
	resize(list, kept)
	return prefix
}

// fold_compact_indices is fold_compact_by_reloc for a bare list of relocation
// indices.
@(private)
fold_compact_indices :: proc(list: ^[dynamic]int, pref_rel: []int) -> []int {
	n := len(list^)
	prefix := make([]int, n + 1, context.temp_allocator)
	kept := 0
	for v, k in list^ {
		prefix[k] = kept
		ni := fold_remap_index(v, pref_rel)
		if ni < 0 {
			continue
		}
		list[kept] = ni
		kept += 1
	}
	prefix[n] = kept
	resize(list, kept)
	return prefix
}

// fold_apply performs the compaction for the current classes and rewrites
// offsets, capture ranges and every fixup list to the folded layout.
@(private)
fold_apply :: proc(f: ^Fold, m: ^Module_Builder, offsets: []int, capture: ^Emit_Capture, alias_of: []int) {
	n_procs := len(m.program.procs)
	// Class representatives are the lowest procedure index of each class.
	rep_min := make(map[int]int, 64)
	defer delete(rep_min)
	for i in f.emitted {
		if _, ok := rep_min[f.class[i]]; !ok {
			rep_min[f.class[i]] = i
		}
	}
	for i in f.emitted {
		f.rep[i] = rep_min[f.class[i]]
		f.folded[i] = f.rep[i] != i
		if f.folded[i] {
			f.folded_procs += 1
			f.folded_bytes += f.end[i] - f.start[i]
		}
	}

	// Compaction shifts.
	f.shifts = make([]int, len(f.emitted), context.temp_allocator)
	removed := 0
	for i, k in f.emitted {
		f.shifts[k] = removed
		if f.folded[i] {
			removed += f.end[i] - f.start[i]
		}
	}
	f.total_removed = removed
	if removed == 0 {
		return
	}

	// Compact the text: [entry) + kept bodies + [trailing helpers).
	new_code := make([dynamic]u8, 0, len(m.e.code) - removed)
	append(&new_code, ..m.e.code[:f.start[f.emitted[0]]])
	for i in f.emitted {
		if !f.folded[i] {
			append(&new_code, ..m.e.code[f.start[i]:f.end[i]])
		}
	}
	append(&new_code, ..m.e.code[f.text_end:])
	delete(m.e.code)
	m.e.code = new_code

	// Offsets: kept procedures first, then folded ones point at their
	// representative.
	for i, k in f.emitted {
		if !f.folded[i] {
			offsets[i] = f.start[i] - f.shifts[k]
		}
	}
	for i in f.emitted {
		if f.folded[i] {
			offsets[i] = offsets[f.rep[i]]
		}
	}
	// Procedures aliased by an earlier fold round (replayed from a folded
	// cache) have no text of their own; they follow their representative,
	// which may have been folded again just now. Representative indices are
	// always lower, so one pass in index order resolves chains.
	for i in 0 ..< n_procs {
		if alias_of[i] >= 0 {
			offsets[i] = offsets[alias_of[i]]
		}
	}

	if m.dbg_sizes {
		for &s in m.dbg_proc_sizes {
			if f.folded[s.index] {
				m.dbg_fold_procs += 1
				m.dbg_fold_bytes += s.bytes
				s.bytes = 0
				s.start = 0
			} else {
				s.start = fold_pos(f, s.start)
			}
		}
	}
	// Fixup lists: drop the entries inside folded bodies, shift the rest.
	pref_call := fold_compact_calls(&m.call_fixups, f)
	pref_pval := fold_compact_calls(&m.proc_value_fixups, f)
	pref_help := fold_compact_calls(&m.helper_call_fixups, f)
	pref_hash := fold_compact_hashers(&m.hasher_value_fixups, f)
	pref_mem  := fold_compact_memcmp(&m.memcmp_fixups, f)
	pref_bnd  := fold_compact_bounds(&m.bounds_fixups, f)
	pref_deq  := fold_compact_deep_eq(&m.deep_eq_pending, f)
	pref_rel  := fold_compact_relocs(&m.relocations, f)

	// Shared-helper targets recorded before the fold can point into a folded
	// body (a hasher emitted inside one): map them onto the representative's
	// byte-identical copy. The memoized helper offsets are used by code
	// emitted after the fold, so they are remapped the same way.
	for &fix in m.helper_call_fixups {
		if fix.callee >= 0 {
			fix.callee = fold_pos_any(f, offsets, fix.callee)
		}
	}
	for _, &v in m.hasher_offsets {
		v = fold_pos_any(f, offsets, v)
	}
	for _, &v in m.equal_offsets {
		v = fold_pos_any(f, offsets, v)
	}
	if m.hash_bytes_off >= 0 { m.hash_bytes_off = fold_pos_any(f, offsets, m.hash_bytes_off) }
	if m.eq_bytes_off >= 0 { m.eq_bytes_off = fold_pos_any(f, offsets, m.eq_bytes_off) }
	if m.hash_cstr_off >= 0 { m.hash_cstr_off = fold_pos_any(f, offsets, m.hash_cstr_off) }
	if m.eq_cstr_off >= 0 { m.eq_cstr_off = fold_pos_any(f, offsets, m.eq_cstr_off) }
	if m.hash_cstr16_off >= 0 { m.hash_cstr16_off = fold_pos_any(f, offsets, m.hash_cstr16_off) }
	if m.eq_cstr16_off >= 0 { m.eq_cstr16_off = fold_pos_any(f, offsets, m.eq_cstr16_off) }
	if m.tls_addr_off >= 0 { m.tls_addr_off = fold_pos_any(f, offsets, m.tls_addr_off) }

	for &rc in m.relative_calls {
		np := fold_pos(f, rc.disp_offset)
		if np >= 0 {
			rc.disp_offset = np
		}
	}

	// Relocation-index-dependent lists. Their capture spans are rebased with
	// the same prefixes below: a stale span would attribute another
	// procedure's fixups to a record.
	pref_ti   := fold_compact_by_reloc(&m.ti_fixups, pref_rel)
	pref_tit  := fold_compact_indices(&m.ti_table_relocs, pref_rel)
	pref_minf := fold_compact_by_reloc(&m.map_info_fixups, pref_rel)
	pref_mcell := fold_compact_by_reloc(&m.map_cell_fixups, pref_rel)
	pref_stmp := fold_compact_by_reloc(&m.static_temp_fixups, pref_rel)
	pref_rproc := fold_compact_by_reloc(&m.rodata_proc_fixups, pref_rel)

	if capture == nil {
		return
	}
	// Capture ranges: kept procedures are rebased, folded ones become aliases
	// of their representative (their byte span no longer exists).
	for &rr, i in capture.proc_ranges {
		if !rr.valid || rr.alias != 0 {
			continue
		}
		if f.folded[i] {
			rr.alias = f.rep[i] + 1
			rr.start = 0
			rr.end = 0
			rr.call_fixups = {}
			rr.proc_value_fixups = {}
			rr.helper_call_fixups = {}
			rr.hasher_value_fixups = {}
			rr.memcmp_fixups = {}
			rr.bounds_fixups = {}
			rr.relocations = {}
			rr.ti_fixups = {}
			rr.ti_table_relocs = {}
			rr.map_info_fixups = {}
			rr.map_cell_fixups = {}
			rr.static_temp_fixups = {}
			rr.deep_eq_fixups = {}
			rr.rodata_proc_fixups = {}
			rr.rodata = {}
			rr.data = {}
			continue
		}
		rr.start = fold_pos(f, rr.start)
		rr.end = fold_pos_end(f, rr.end)
		rr.call_fixups = Span{lo = pref_call[rr.call_fixups.lo], hi = pref_call[rr.call_fixups.hi]}
		rr.proc_value_fixups = Span{lo = pref_pval[rr.proc_value_fixups.lo], hi = pref_pval[rr.proc_value_fixups.hi]}
		rr.helper_call_fixups = Span{lo = pref_help[rr.helper_call_fixups.lo], hi = pref_help[rr.helper_call_fixups.hi]}
		rr.hasher_value_fixups = Span{lo = pref_hash[rr.hasher_value_fixups.lo], hi = pref_hash[rr.hasher_value_fixups.hi]}
		rr.memcmp_fixups = Span{lo = pref_mem[rr.memcmp_fixups.lo], hi = pref_mem[rr.memcmp_fixups.hi]}
		rr.bounds_fixups = Span{lo = pref_bnd[rr.bounds_fixups.lo], hi = pref_bnd[rr.bounds_fixups.hi]}
		rr.relocations = Span{lo = pref_rel[rr.relocations.lo], hi = pref_rel[rr.relocations.hi]}
		rr.ti_fixups = Span{lo = pref_ti[rr.ti_fixups.lo], hi = pref_ti[rr.ti_fixups.hi]}
		rr.ti_table_relocs = Span{lo = pref_tit[rr.ti_table_relocs.lo], hi = pref_tit[rr.ti_table_relocs.hi]}
		rr.map_info_fixups = Span{lo = pref_minf[rr.map_info_fixups.lo], hi = pref_minf[rr.map_info_fixups.hi]}
		rr.map_cell_fixups = Span{lo = pref_mcell[rr.map_cell_fixups.lo], hi = pref_mcell[rr.map_cell_fixups.hi]}
		rr.static_temp_fixups = Span{lo = pref_stmp[rr.static_temp_fixups.lo], hi = pref_stmp[rr.static_temp_fixups.hi]}
		rr.deep_eq_fixups = Span{lo = pref_deq[rr.deep_eq_fixups.lo], hi = pref_deq[rr.deep_eq_fixups.hi]}
		rr.rodata_proc_fixups = Span{lo = pref_rproc[rr.rodata_proc_fixups.lo], hi = pref_rproc[rr.rodata_proc_fixups.hi]}
	}
}

// fold_module merges structurally identical procedure bodies in the text image.
// It must run before the patched fields are resolved (start of finish_module);
// offsets, the fixup lists, relocations and the capture ranges are rewritten to
// the folded layout. Returns true when at least one body was folded.
@(private)
fold_module :: proc(m: ^Module_Builder, offsets: []int, capture: ^Emit_Capture) -> bool {
	proc_count := len(m.program.procs)
	if m.proc_text_end <= 0 {
		return false
	}
	f := Fold{}
	f.code = m.e.code[:]
	f.text_end = m.proc_text_end
	f.start = make([]int, proc_count, context.temp_allocator)
	f.end = make([]int, proc_count, context.temp_allocator)
	f.emitted = make([dynamic]int, 0, proc_count, context.temp_allocator)
	alias_of := make([]int, proc_count, context.temp_allocator)
	for i in 0 ..< proc_count {
		alias_of[i] = -1
		if offsets[i] <= 0 {
			continue
		}
		if capture != nil && capture.proc_ranges != nil && i < len(capture.proc_ranges) && capture.proc_ranges[i].alias != 0 {
			alias_of[i] = capture.proc_ranges[i].alias - 1
			continue
		}
		f.start[i] = offsets[i]
		append(&f.emitted, i)
	}
	if len(f.emitted) < 2 {
		return false
	}
	for i, k in f.emitted {
		if k + 1 < len(f.emitted) {
			f.end[i] = f.start[f.emitted[k + 1]]
		} else {
			f.end[i] = f.text_end
		}
		if f.end[i] <= f.start[i] {
			// A zero-length body (e.g. an empty naked template): spans no
			// longer tile the text, so leave the module unfolded.
			return false
		}
	}

	f.refs = make([dynamic]Fold_Ref, 0, 4096)
	defer delete(f.refs)
	f.relocs = make([dynamic]Fold_Reloc, 0, 4096)
	defer delete(f.relocs)
	if !fold_collect(&f, m) {
		return false
	}

	// Procedures whose address is observable are never merged.
	f.no_fold = make([]bool, proc_count, context.temp_allocator)
	for &p, i in m.program.procs {
		if p.is_export {
			f.no_fold[i] = true
		}
	}
	for fix in m.proc_value_fixups {
		if fix.callee >= 0 && fix.callee < proc_count { f.no_fold[fix.callee] = true }
	}
	for fix in m.rodata_proc_fixups {
		if fix.callee >= 0 && fix.callee < proc_count { f.no_fold[fix.callee] = true }
	}
	for rc in m.relative_calls {
		if rc.owner >= 0 && rc.owner < proc_count { f.no_fold[rc.owner] = true }
		caller := fold_find_proc(&f, rc.disp_offset)
		if caller >= 0 { f.no_fold[caller] = true }
	}

	max_len := 0
	for i in f.emitted {
		if f.end[i] - f.start[i] > max_len { max_len = f.end[i] - f.start[i] }
	}
	scratch_a := make([]u8, max_len)
	defer delete(scratch_a)
	scratch_b := make([]u8, max_len)
	defer delete(scratch_b)

	f.class = make([]int, proc_count, context.temp_allocator)
	class_count := fold_partition(&f, scratch_a, scratch_b, false)
	for iter in 0 ..< len(f.emitted) {
		next := fold_partition(&f, scratch_a, scratch_b, true)
		if next == class_count {
			break
		}
		class_count = next
	}
	// Address-observable procedures get a class of their own.
	unique := class_count
	for i in f.emitted {
		if f.no_fold[i] {
			f.class[i] = unique
			unique += 1
		}
	}

	f.rep = make([]int, proc_count, context.temp_allocator)
	f.folded = make([]bool, proc_count, context.temp_allocator)
	fold_apply(&f, m, offsets, capture, alias_of)
	return f.folded_procs > 0
}
