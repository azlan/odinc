package ir

// #soa operations in the SSA lowering: element gather and scatter, column
// addressing, field views, the range-loop write-back merge, make/append/free.
//
// The direct emitter (src/backend/x64/module_emit.odin) is the reference for
// the layout rules, which come from src/types: a #soa header holds one column
// per flattened element leaf. Fixed (#soa[N]) and fixed-capacity dynamic
// (#soa[dynamic; N]) arrays keep the columns inline, staggered; slice
// (#soa[]) and dynamic (#soa[dynamic]) arrays keep a pointer per column plus
// length (and capacity/allocator for dynamic).
//
// Everything here builds plain IR: allocas for the header views and element
// temporaries, loads/stores/field pointers for the columns, blits for leaf
// copies and ordinary branches for the runtime layout strides.

import "../checked"
import "../types"

// Soa_Base is an #soa value reduced to the address of its header and its type.
@(private)
Soa_Base :: struct {
	hdr:    Value_ID, // address of the #soa header (the header value itself)
	soa_id: types.ID,
}

// soa_type_of strips distinct types and returns `t` when it names an #soa
// (directly, or through one pointer level), plus whether it was a pointer.
@(private)
soa_type_of :: proc(tt: ^types.Table, t_in: types.ID) -> (soa_id: types.ID, is_ptr: bool) {
	t := t_in
	for types.is_distinct(tt, t) {
		t = types.elem_of(tt, t)
	}
	if types.kind_of(tt, t) == .Pointer {
		inner := types.elem_of(tt, t)
		for types.is_distinct(tt, inner) {
			inner = types.elem_of(tt, inner)
		}
		if types.kind_of(tt, inner) == .Soa {
			return inner, true
		}
		return types.INVALID, false
	}
	if types.kind_of(tt, t) == .Soa {
		return t, false
	}
	return types.INVALID, false
}

// is_soa_index_expr reports whether `e` is an Index into an #soa value.
@(private)
is_soa_index_expr :: proc(l: ^Lowerer, e: ^checked.Expr) -> bool {
	if e == nil || e.kind != .Index || e.left == nil {
		return false
	}
	soa_id, _ := soa_type_of(l.tt, e.left.type)
	return soa_id != types.INVALID
}

// soa_base_of resolves an #soa-valued expression to its header address.
@(private)
soa_base_of :: proc(l: ^Lowerer, e: ^checked.Expr) -> (base: Soa_Base, ok: bool) {
	soa_id, is_ptr := soa_type_of(l.tt, e.type)
	if soa_id == types.INVALID {
		return {}, false
	}
	if is_ptr {
		hdr := lower_expr(l, e)
		if l.failed {
			return {}, false
		}
		return Soa_Base{hdr = hdr, soa_id = soa_id}, true
	}
	// An #soa value is a memory object: its expression already yields the
	// header address (a local, field or freshly built view).
	hdr := lower_expr(l, e)
	if l.failed {
		return {}, false
	}
	return Soa_Base{hdr = hdr, soa_id = soa_id}, true
}

// soa_len_offset_of is the offset of an #soa's length word.
@(private)
soa_len_offset_of :: proc(tt: ^types.Table, soa_id: types.ID) -> int {
	if types.info_of(tt, soa_id).soa_kind == 4 {
		return types.size_of(tt, soa_id) - 8
	}
	return types.soa_len_offset(tt, soa_id)
}

// soa_len_value loads an #soa's length (a constant for fixed arrays).
@(private)
soa_len_value :: proc(l: ^Lowerer, base: Soa_Base) -> Value_ID {
	info := types.info_of(l.tt, base.soa_id)
	if info.soa_kind == 1 {
		return const_int(&l.b, types.INT, u64(info.array_len))
	}
	len_ptr := field_ptr(&l.b, base.hdr, soa_len_offset_of(l.tt, base.soa_id), types.add_pointer(l.tt, types.INT))
	return load(&l.b, len_ptr, types.INT)
}

// soa_cap_value loads an #soa's capacity word.
@(private)
soa_cap_value :: proc(l: ^Lowerer, base: Soa_Base) -> Value_ID {
	info := types.info_of(l.tt, base.soa_id)
	switch info.soa_kind {
	case 1:
		return const_int(&l.b, types.INT, u64(info.array_len))
	case 2:
		return soa_len_value(l, base)
	case 4:
		return const_int(&l.b, types.INT, u64(info.array_len))
	}
	cap_ptr := field_ptr(&l.b, base.hdr, types.soa_cap_offset(l.tt, base.soa_id), types.add_pointer(l.tt, types.INT))
	return load(&l.b, cap_ptr, types.INT)
}

// lower_soa_len lowers `len(x)` for an #soa value.
@(private)
lower_soa_len :: proc(l: ^Lowerer, e: ^checked.Expr, result_type: types.ID) -> Value_ID {
	base, ok := soa_base_of(l, e.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "len of unsupported #soa expression")
		}
		return INVALID_VALUE
	}
	v := soa_len_value(l, base)
	return convert_value(l, v, types.INT, result_type)
}

// lower_soa_cap lowers `cap(x)` for an #soa value.
@(private)
lower_soa_cap :: proc(l: ^Lowerer, e: ^checked.Expr, result_type: types.ID) -> Value_ID {
	base, ok := soa_base_of(l, e.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "cap of unsupported #soa expression")
		}
		return INVALID_VALUE
	}
	v := soa_cap_value(l, base)
	return convert_value(l, v, types.INT, result_type)
}

// soa_bounds_check traps unless 0 <= idx < len.
@(private)
soa_bounds_check :: proc(l: ^Lowerer, base: Soa_Base, idx: Value_ID) {
	if l.no_bounds_check {
		return
	}
	length := soa_len_value(l, base)
	cond := icmp(&l.b, .Ult, types.BOOL, idx, length)
	ok_block := create_block(&l.b)
	trap_block := create_block(&l.b)
	cond_br(&l.b, cond, ok_block, trap_block)
	switch_block(&l.b, trap_block)
	bounds_fail(l, idx, length)
	switch_block(&l.b, ok_block)
	l.terminated = false
}

// soa_index_int lowers an index expression to int.
@(private)
soa_index_int :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	idx := lower_expr(l, e)
	if l.failed {
		return INVALID_VALUE
	}
	return convert_value(l, idx, e.type, types.INT)
}

// soa_leaf_stride is the per-element size of one column.
@(private)
soa_leaf_stride :: proc(l: ^Lowerer, soa_id: types.ID, col: int) -> int {
	leaves := types.soa_flatten_fields(l.tt, resolve_distinct_type(l.tt, types.info_of(l.tt, soa_id).elem))
	defer delete(leaves)
	return types.size_of(l.tt, leaves[col].type)
}

// soa_col_base returns the address of a column's first element: the inline
// array's address for fixed layouts, the stored column pointer otherwise.
@(private)
soa_col_base :: proc(l: ^Lowerer, base: Soa_Base, col: int) -> Value_ID {
	info := types.info_of(l.tt, base.soa_id)
	data := types.soa_data_current(l.tt, base.soa_id)
	fld := data.fields[col]
	if info.soa_kind == 1 || info.soa_kind == 4 {
		return field_ptr(&l.b, base.hdr, fld.offset, types.add_pointer(l.tt, fld.type))
	}
	// A stored column pointer ({[^]leaf} at the field offset).
	slot := field_ptr(&l.b, base.hdr, fld.offset, types.add_pointer(l.tt, fld.type))
	return load(&l.b, slot, fld.type)
}

// soa_col_elem_addr returns the address of element `idx` in column `col`,
// typed as a pointer to the column's leaf type.
@(private)
soa_col_elem_addr :: proc(l: ^Lowerer, base: Soa_Base, col: int, idx: Value_ID, leaf_type: types.ID) -> Value_ID {
	col_addr := soa_col_base(l, base, col)
	stride := soa_leaf_stride(l, base.soa_id, col)
	return elem_ptr(&l.b, col_addr, idx, stride, 0, types.add_pointer(l.tt, leaf_type))
}

// soa_elem_gather copies element `idx` into a fresh temporary and returns its
// address (the direct emitter's emit_soa_gather_slots).
@(private)
soa_elem_gather :: proc(l: ^Lowerer, base: Soa_Base, idx: Value_ID) -> Value_ID {
	info := types.info_of(l.tt, base.soa_id)
	elem := info.elem
	elem_base := resolve_distinct_type(l.tt, elem)
	elem_size := types.size_of(l.tt, elem)
	tmp := alloca_object(l, elem)
	if elem_size > 0 {
		mem_zero(&l.b, tmp, i64(elem_size))
	}
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	for leaf, li in leaves {
		fsz := types.size_of(l.tt, leaf.type)
		if fsz == 0 {
			continue
		}
		src := soa_col_elem_addr(l, base, li, idx, leaf.type)
		dst := field_ptr(&l.b, tmp, leaf.elem_offset, types.add_pointer(l.tt, leaf.type))
		blit(&l.b, dst, src, i64(fsz))
	}
	return tmp
}

// soa_elem_scatter copies the element at `src` into element `idx`.
@(private)
soa_elem_scatter :: proc(l: ^Lowerer, base: Soa_Base, idx: Value_ID, src: Value_ID) {
	info := types.info_of(l.tt, base.soa_id)
	elem_base := resolve_distinct_type(l.tt, info.elem)
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	for leaf, li in leaves {
		fsz := types.size_of(l.tt, leaf.type)
		if fsz == 0 {
			continue
		}
		dst := soa_col_elem_addr(l, base, li, idx, leaf.type)
		s := field_ptr(&l.b, src, leaf.elem_offset, types.add_pointer(l.tt, leaf.type))
		blit(&l.b, dst, s, i64(fsz))
	}
}

// lower_soa_index_value lowers an rvalue `x[i]` on an #soa value: bounds check,
// gather the element into a temporary.
@(private)
lower_soa_index_value :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base, ok := soa_base_of(l, e.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "index of unsupported #soa expression")
		}
		return INVALID_VALUE
	}
	idx := soa_index_int(l, e.right)
	if l.failed {
		return INVALID_VALUE
	}
	soa_bounds_check(l, base, idx)
	tmp := soa_elem_gather(l, base, idx)
	if value_class(l.tt, e.type) == .Mem {
		return tmp
	}
	return load(&l.b, tmp, e.type)
}

// lower_soa_index_store lowers `x[i] = v` (and compound forms): gather for the
// compound read, then scatter the new element back into the columns.
@(private)
lower_soa_index_store :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	base, ok := soa_base_of(l, stmt.lhs.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "store through an unsupported #soa expression")
		}
		return
	}
	idx := soa_index_int(l, stmt.lhs.right)
	if l.failed {
		return
	}
	soa_bounds_check(l, base, idx)
	if stmt.assign_op == .Set {
		v := lower_expr(l, stmt.expr)
		if l.failed {
			return
		}
		if value_class(l.tt, stmt.expr.type) != .Mem {
			lower_fail(l, "aggregate #soa element from a non-address value")
			return
		}
		soa_elem_scatter(l, base, idx, v)
		return
	}
	// Compound: read the old element, combine, write back.
	old := soa_elem_gather(l, base, idx)
	rhs := lower_expr(l, stmt.expr)
	if l.failed {
		return
	}
	old_v := load(&l.b, old, stmt.lhs.type)
	res := lower_compound(l, stmt.assign_op, stmt.lhs.type, old_v, rhs)
	if l.failed {
		return
	}
	store(&l.b, old, res)
	soa_elem_scatter(l, base, idx, old)
}

// soa_leaf_for_offset finds the leaf column holding [off, off + size).
@(private)
soa_leaf_for_offset :: proc(l: ^Lowerer, elem_base: types.ID, off, size: int) -> (col: int, sub: int, direct: bool) {
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	for leaf, li in leaves {
		loff := leaf.elem_offset
		lsz := types.size_of(l.tt, leaf.type)
		if off >= loff && off < loff + lsz {
			return li, off - loff, off + size <= loff + lsz
		}
	}
	return -1, 0, false
}

// soa_root_index walks down a Field/Swizzle chain to the #soa Index (or #soa
// pointer) it is rooted at, accumulating the offset within the element. A
// single-lane swizzle contributes the lane's byte offset, and a #soa^ pair (a
// field or a local holding one) is the base of the path: its own offset is
// not part of the element.
@(private)
soa_root_index :: proc(l: ^Lowerer, e: ^checked.Expr) -> (root: ^checked.Expr, total_off: int) {
	cur := e
	first := true
	for cur != nil {
		if !first && types.kind_of(l.tt, resolve_distinct_type(l.tt, cur.type)) == .Soa_Pointer {
			break
		}
		first = false
		if cur.kind == .Field {
			total_off += cur.field_offset
			cur = cur.left
			continue
		}
		// A constant index into a leaf array stays inside the element.
		if cur.kind == .Index && !is_soa_index_expr(l, cur) && cur.right != nil && cur.right.kind == .Int_Literal {
			esz := types.size_of(l.tt, cur.type)
			total_off += int(cur.right.int_value) * esz
			cur = cur.left
			continue
		}
		if cur.kind == .Swizzle && len(cur.indices) == 1 && len(cur.args) > 0 {
			at := cur.args[0].type
			for types.is_distinct(l.tt, at) {
				at = types.elem_of(l.tt, at)
			}
			esz := types.size_of(l.tt, types.elem_of(l.tt, at))
			total_off += cur.indices[0] * esz
			cur = cur.args[0]
			continue
		}
		break
	}
	return cur, total_off
}

// soa_elem_base_of_root resolves the {collection, element index} a path root
// addresses: an index into an #soa value or a #soa^ pair (directly or through
// a deref).
@(private)
soa_elem_base_of_root :: proc(l: ^Lowerer, root: ^checked.Expr) -> (base: Soa_Base, idx: Value_ID, ok: bool) {
	if root == nil {
		return {}, INVALID_VALUE, false
	}
	if types.kind_of(l.tt, resolve_distinct_type(l.tt, root.type)) == .Soa_Pointer {
		soa_id := resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, root.type)).elem)
		pv := lower_expr(l, root)
		if l.failed {
			return {}, INVALID_VALUE, false
		}
		hdr, idx_p := soa_pointer_parts(l, pv)
		return Soa_Base{hdr = hdr, soa_id = soa_id}, idx_p, true
	}
	if root.kind == .Deref && root.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root.left.type)) == .Soa_Pointer {
		soa_id := resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, root.left.type)).elem)
		pv := lower_expr(l, root.left)
		if l.failed {
			return {}, INVALID_VALUE, false
		}
		hdr, idx_p := soa_pointer_parts(l, pv)
		return Soa_Base{hdr = hdr, soa_id = soa_id}, idx_p, true
	}
	if is_soa_index_expr(l, root) {
		b, bok := soa_base_of(l, root.left)
		if !bok {
			return {}, INVALID_VALUE, false
		}
		idx_i := soa_index_int(l, root.right)
		if l.failed {
			return {}, INVALID_VALUE, false
		}
		return b, idx_i, true
	}
	return {}, INVALID_VALUE, false
}

// lower_soa_field_addr lowers the address of `x[i].f` (or `x[i].f.g`...):
// the column element address plus the offset inside the leaf. A field that
// spans several leaves materializes a temporary instead (like the direct
// emitter).
@(private)
lower_soa_field_addr :: proc(l: ^Lowerer, e: ^checked.Expr, root: ^checked.Expr, total_off: int) -> Value_ID {
	if root == nil || root.kind != .Index {
		lower_fail(l, "unsupported #soa field access")
		return INVALID_VALUE
	}
	base, ok := soa_base_of(l, root.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "field of an unsupported #soa expression")
		}
		return INVALID_VALUE
	}
	idx := soa_index_int(l, root.right)
	if l.failed {
		return INVALID_VALUE
	}
	soa_bounds_check(l, base, idx)
	elem_base := resolve_distinct_type(l.tt, types.info_of(l.tt, base.soa_id).elem)
	field_size := types.size_of(l.tt, e.type)
	col, sub, direct := soa_leaf_for_offset(l, elem_base, total_off, field_size)
	if col < 0 {
		lower_fail(l, "field not inside an #soa column")
		return INVALID_VALUE
	}
	if direct {
		leaves_d := types.soa_flatten_fields(l.tt, elem_base)
		leaf_type := e.type
		for leaf_d, li_d in leaves_d {
			if li_d == col {
				leaf_type = leaf_d.type
				break
			}
		}
		delete(leaves_d)
		addr := soa_col_elem_addr(l, base, col, idx, leaf_type)
		if sub != 0 {
			return field_ptr(&l.b, addr, sub, types.add_pointer(l.tt, e.type))
		}
		return addr
	}
	// The field spans leaves: gather its leaves into a temporary.
	tmp := alloca_object(l, e.type)
	mem_zero(&l.b, tmp, i64(field_size))
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	for leaf, li in leaves {
		if leaf.elem_offset < total_off || leaf.elem_offset >= total_off + field_size {
			continue
		}
		fsz := types.size_of(l.tt, leaf.type)
		src := soa_col_elem_addr(l, base, li, idx, leaf.type)
		dst := field_ptr(&l.b, tmp, leaf.elem_offset - total_off, types.add_pointer(l.tt, leaf.type))
		blit(&l.b, dst, src, i64(fsz))
	}
	return tmp
}

// lower_soa_lane_col_base returns the storage of column `first + lane` for a
// runtime lane index: stored column pointers through their eight-byte slots,
// inline columns through a dispatch over their staggered offsets.
@(private)
lower_soa_lane_col_base :: proc(l: ^Lowerer, base: Soa_Base, first: int, lane: Value_ID, nlanes: int) -> Value_ID {
	info := types.info_of(l.tt, base.soa_id)
	data := types.soa_data_current(l.tt, base.soa_id)
	if info.soa_kind != 1 && info.soa_kind != 4 {
		slot := field_ptr(&l.b, base.hdr, data.fields[first].offset, types.add_pointer(l.tt, types.RAWPTR))
		slot = elem_ptr(&l.b, slot, lane, 8, 0, types.add_pointer(l.tt, types.RAWPTR))
		return load(&l.b, slot, types.RAWPTR)
	}
	done_bb := create_block(&l.b)
	vals := make([dynamic]Value_ID, 0, nlanes + 1)
	defer delete(vals)
	blocks := make([dynamic]Block_ID, 0, nlanes + 1)
	defer delete(blocks)
	for k in 0 ..< nlanes {
		hit := create_block(&l.b)
		miss := create_block(&l.b)
		cond := icmp(&l.b, .Eq, types.BOOL, lane, const_int(&l.b, types.INT, u64(k)))
		cond_br(&l.b, cond, hit, miss)
		switch_block(&l.b, hit)
		l.terminated = false
		append(&vals, as_type(l, soa_col_base(l, base, first + k), types.RAWPTR))
		append(&blocks, l.b.current)
		br(&l.b, done_bb)
		switch_block(&l.b, miss)
		l.terminated = false
	}
	// The lane bounds check makes this path unreachable; it still joins.
	append(&vals, const_int(&l.b, types.RAWPTR, 0))
	append(&blocks, l.b.current)
	br(&l.b, done_bb)
	switch_block(&l.b, done_bb)
	l.terminated = false
	return phi(&l.b, types.RAWPTR, vals[:], blocks[:])
}

// lower_soa_multileaf_lane_addr addresses one lane of a multi-leaf #soa field
// at a runtime lane index (`s[i].pos[j]`, `p.pos[j]`): every lane is its own
// leaf column, so the address is the lane's real column element, not a gather
// temporary. Reports handled=false when the lanes are not uniform leaves (the
// ordinary gather path then applies).
@(private)
lower_soa_multileaf_lane_addr :: proc(l: ^Lowerer, e: ^checked.Expr) -> (addr: Value_ID, handled: bool) {
	if e == nil || e.kind != .Index || e.left == nil || e.right == nil || e.left.kind != .Field {
		return INVALID_VALUE, false
	}
	root, total_off := soa_root_index(l, e.left)
	if root == nil {
		return INVALID_VALUE, false
	}
	soa_id := types.INVALID
	if types.kind_of(l.tt, resolve_distinct_type(l.tt, root.type)) == .Soa_Pointer {
		soa_id = resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, root.type)).elem)
	} else if root.kind == .Deref && root.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root.left.type)) == .Soa_Pointer {
		soa_id = resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, root.left.type)).elem)
	} else if is_soa_index_expr(l, root) {
		soa_id, _ = soa_type_of(l.tt, root.left.type)
	}
	if soa_id == types.INVALID {
		return INVALID_VALUE, false
	}
	elem_base := resolve_distinct_type(l.tt, types.info_of(l.tt, soa_id).elem)
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	first := -1
	for leaf, li in leaves {
		if leaf.elem_offset == total_off {
			first = li
			break
		}
	}
	if first < 0 {
		return INVALID_VALUE, false
	}
	lane_size := types.size_of(l.tt, e.type)
	nlanes := 0
	for k := 0; first + k < len(leaves); k += 1 {
		leaf := leaves[first + k]
		if lane_size == 0 || leaf.elem_offset != total_off + k * lane_size || types.size_of(l.tt, leaf.type) != lane_size {
			break
		}
		nlanes += 1
	}
	if nlanes < 2 {
		return INVALID_VALUE, false
	}
	base, idx, ok := soa_elem_base_of_root(l, root)
	if !ok {
		return INVALID_VALUE, l.failed
	}
	soa_bounds_check(l, base, idx)
	limit := nlanes
	if lt := resolve_distinct_type(l.tt, e.left.type); types.kind_of(l.tt, lt) == .Array {
		if al := types.info_of(l.tt, lt).array_len; al > 0 && al < limit {
			limit = al
		}
	}
	lane := soa_index_int(l, e.right)
	if l.failed {
		return INVALID_VALUE, true
	}
	soa_bounds_check_limit(l, lane, limit)
	col := lower_soa_lane_col_base(l, base, first, lane, nlanes)
	if l.failed {
		return INVALID_VALUE, true
	}
	return elem_ptr(&l.b, col, idx, lane_size, 0, types.add_pointer(l.tt, e.type)), true
}

// lower_soa_column_view builds the slice header of a column access `x.col`
// on a slice/dynamic/fixed-capacity #soa: {column storage, #soa length}.
@(private)
lower_soa_column_view :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	base, ok := soa_base_of(l, e.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "column of an unsupported #soa expression")
		}
		return INVALID_VALUE
	}
	data := types.soa_data_current(l.tt, base.soa_id)
	col := -1
	for f, fi in data.fields {
		if f.offset == e.field_offset {
			col = fi
			break
		}
	}
	if col < 0 {
		lower_fail(l, "unsupported #soa column")
		return INVALID_VALUE
	}
	col_addr := soa_col_base(l, base, col)
	length := soa_len_value(l, base)
	view := alloca_raw(&l.b, 16, 8)
	store(&l.b, field_ptr(&l.b, view, 0, types.add_pointer(l.tt, types.RAWPTR)), as_type(l, col_addr, types.RAWPTR))
	store(&l.b, field_ptr(&l.b, view, 8, types.add_pointer(l.tt, types.INT)), length)
	return view
}

// lower_soa_swizzle_store handles a multi-lane swizzle assignment whose target
// is rooted at an #soa element (`s[i].col.yx = v`, `p.pos.yx = v`): each lane
// is written to its real leaf column. Returns false when the ordinary address
// path applies (the swizzle is not #soa-rooted, or its lanes are not uniform
// leaves).
@(private)
lower_soa_swizzle_store :: proc(l: ^Lowerer, stmt: ^checked.Stmt) -> bool {
	e := stmt.lhs
	if e == nil || e.kind != .Swizzle || len(e.indices) < 2 || len(e.args) == 0 {
		return false
	}
	// Compose chained swizzles down to the base storage and the selected base
	// lanes (`s[i].zyx.xy` -> base s[i], lanes {2, 1}), like the direct
	// emitter's swizzle_flatten.
	lanes: [16]int
	flat_base, count := swizzle_lanes(e, &lanes)
	if flat_base == nil || count < 2 || count > 16 {
		return false
	}
	root, total_off := soa_root_index(l, flat_base)
	if root == nil {
		return false
	}
	soa_id := types.INVALID
	if types.kind_of(l.tt, resolve_distinct_type(l.tt, root.type)) == .Soa_Pointer {
		soa_id = resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, root.type)).elem)
	} else if root.kind == .Deref && root.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root.left.type)) == .Soa_Pointer {
		soa_id = resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, root.left.type)).elem)
	} else if is_soa_index_expr(l, root) {
		soa_id, _ = soa_type_of(l.tt, root.left.type)
	}
	if soa_id == types.INVALID {
		return false
	}
	elem_base := resolve_distinct_type(l.tt, types.info_of(l.tt, soa_id).elem)
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	first := -1
	for leaf, li in leaves {
		if leaf.elem_offset == total_off {
			first = li
			break
		}
	}
	if first < 0 {
		return false
	}
	lane_size := types.size_of(l.tt, types.elem_of(l.tt, e.type))
	nlanes := 0
	for k := 0; first + k < len(leaves); k += 1 {
		leaf := leaves[first + k]
		if lane_size == 0 || leaf.elem_offset != total_off + k * lane_size || types.size_of(l.tt, leaf.type) != lane_size {
			break
		}
		nlanes += 1
	}
	for k in 0 ..< count {
		lane_i := lanes[k]
		if lane_i < 0 || lane_i >= nlanes {
			return false
		}
	}
	base, idx, ok := soa_elem_base_of_root(l, root)
	if !ok {
		if !l.failed {
			lower_fail(l, "swizzle store through an unsupported #soa expression")
		}
		return true
	}
	soa_bounds_check(l, base, idx)
	rhs := lower_expr(l, stmt.expr)
	if l.failed {
		return true
	}
	src := rhs
	if value_class(l.tt, stmt.expr.type) != .Mem {
		tmp := alloca_object(l, stmt.expr.type)
		store(&l.b, tmp, rhs)
		src = tmp
	}
	lane_ty := types.add_pointer(l.tt, types.elem_of(l.tt, e.type))
	for k in 0 ..< count {
		lane_i := lanes[k]
		dst := soa_col_elem_addr(l, base, first + lane_i, idx, leaves[first + lane_i].type)
		sp := field_ptr(&l.b, src, k * lane_size, lane_ty)
		blit(&l.b, dst, sp, i64(lane_size))
	}
	return true
}

// lower_soa_merge lowers the write-back of a `for &v in soa` iteration: each
// leaf whose bytes differ from the iteration-start snapshot is stored into its
// column, so writes through the element copy do not clobber direct column
// writes (the direct emitter's emit_soa_merge).
@(private)
lower_soa_merge :: proc(l: ^Lowerer, stmt: ^checked.Stmt) {
	if stmt.lhs == nil || stmt.expr == nil || stmt.local < 0 {
		return
	}
	// The merge target is `iter[i]`; a pointer-to-pointer iteration base is
	// reached through a conversion to a multi-pointer (`__iter` holds the
	// address of the #soa pointer parameter): deref it once to get the #soa.
	lhs := stmt.lhs
	if lhs.kind != .Index || lhs.left == nil {
		lower_fail(l, "unsupported #soa merge target")
		return
	}
	base_expr := lhs.left
	if base_expr.kind == .Conversion && base_expr.left != nil {
		base_expr = base_expr.left
		if types.kind_of(l.tt, base_expr.type) == .Pointer {
			d := &checked.Expr{
				kind  = .Deref,
				type  = types.elem_of(l.tt, base_expr.type),
				left  = base_expr,
				pos   = base_expr.pos,
			}
			base_expr = d
		}
	}
	base, ok := soa_base_of(l, base_expr)
	if !ok {
		if !l.failed {
			lower_fail(l, "merge into an unsupported #soa expression")
		}
		return
	}
	idx := soa_index_int(l, lhs.right)
	if l.failed {
		return
	}
	soa_bounds_check(l, base, idx)
	elem_base := resolve_distinct_type(l.tt, types.info_of(l.tt, base.soa_id).elem)
	v_addr := local_slot(l, stmt.expr.local)
	snap_addr := local_slot(l, stmt.local)
	if l.failed {
		return
	}
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	for leaf, li in leaves {
		fsz := types.size_of(l.tt, leaf.type)
		if fsz == 0 {
			continue
		}
		col_addr := soa_col_elem_addr(l, base, li, idx, leaf.type)
		v_leaf := field_ptr(&l.b, v_addr, leaf.elem_offset, types.add_pointer(l.tt, leaf.type))
		s_leaf := field_ptr(&l.b, snap_addr, leaf.elem_offset, types.add_pointer(l.tt, leaf.type))
		differs := bytes_differ(l, v_leaf, s_leaf, fsz)
		store_bb := create_block(&l.b)
		done_bb := create_block(&l.b)
		cond_br(&l.b, differs, store_bb, done_bb)
		switch_block(&l.b, store_bb)
		l.terminated = false
		blit(&l.b, col_addr, v_leaf, i64(fsz))
		br(&l.b, done_bb)
		switch_block(&l.b, done_bb)
		l.terminated = false
	}
}

// bytes_differ compares two memory objects of `size` bytes and returns a
// bool value: per chunk a xor, then `!= 0`, or-ed together. The boolean is
// accumulated, not the xor words: chunks have different integer types (u64,
// then u32/u16/u8 for the tail) and or-ing a narrow chunk into a wide
// accumulator truncates the wide one - a 12-byte element that only differed
// in its second word compared "equal" and the merge dropped the write.
@(private)
bytes_differ :: proc(l: ^Lowerer, a, b: Value_ID, size: int) -> Value_ID {
	acc: Value_ID = INVALID_VALUE
	off := 0
	for off < size {
		chunk := 8
		chunk_type := types.U64
		if size - off < 8 {
			if size - off >= 4 {
				chunk = 4
				chunk_type = types.U32
			} else if size - off >= 2 {
				chunk = 2
				chunk_type = types.U16
			} else {
				chunk = 1
				chunk_type = types.U8
			}
		}
		pa := field_ptr(&l.b, a, off, types.add_pointer(l.tt, chunk_type))
		pb := field_ptr(&l.b, b, off, types.add_pointer(l.tt, chunk_type))
		va := load(&l.b, pa, chunk_type)
		vb := load(&l.b, pb, chunk_type)
		x := binary(&l.b, .Xor, chunk_type, va, vb)
		nz := icmp(&l.b, .Ne, types.BOOL, x, const_int(&l.b, chunk_type, 0))
		acc = nz if acc == INVALID_VALUE else binary(&l.b, .Or, types.BOOL, acc, nz)
		off += chunk
	}
	if acc == INVALID_VALUE {
		return const_int(&l.b, types.BOOL, 0)
	}
	return acc
}

// lower_soa_pointer_make lowers `&x[i]` on an #soa value: the 16-byte
// {header, index} pair the #soa^ type represents.
@(private)
lower_soa_pointer_make :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	idx_expr := e.left
	if idx_expr == nil || idx_expr.kind != .Index {
		lower_fail(l, "unsupported #soa pointer expression")
		return INVALID_VALUE
	}
	base, ok := soa_base_of(l, idx_expr.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "pointer into an unsupported #soa expression")
		}
		return INVALID_VALUE
	}
	idx := soa_index_int(l, idx_expr.right)
	if l.failed {
		return INVALID_VALUE
	}
	soa_bounds_check(l, base, idx)
	pair := alloca_raw(&l.b, 16, 8)
	store(&l.b, field_ptr(&l.b, pair, 0, types.add_pointer(l.tt, types.RAWPTR)), as_type(l, base.hdr, types.RAWPTR))
	store(&l.b, field_ptr(&l.b, pair, 8, types.add_pointer(l.tt, types.INT)), idx)
	return pair
}

// soa_pointer_parts reads an #soa^ value into (header, index) slots.
@(private)
soa_pointer_parts :: proc(l: ^Lowerer, v: Value_ID) -> (hdr: Value_ID, idx: Value_ID) {
	hdr = load(&l.b, field_ptr(&l.b, v, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	idx = load(&l.b, field_ptr(&l.b, v, 8, types.add_pointer(l.tt, types.INT)), types.INT)
	return
}

// lower_soa_pointer_deref lowers `p^` of a #soa^ pointer: gather the pointed
// element.
@(private)
lower_soa_pointer_deref :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	pv := lower_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE
	}
	soa_id := types.info_of(l.tt, resolve_distinct_type(l.tt, e.left.type)).elem
	hdr, idx := soa_pointer_parts(l, pv)
	base := Soa_Base{hdr = hdr, soa_id = resolve_distinct_type(l.tt, soa_id)}
	soa_bounds_check(l, base, idx)
	tmp := soa_elem_gather(l, base, idx)
	if value_class(l.tt, e.type) == .Mem {
		return tmp
	}
	return load(&l.b, tmp, e.type)
}

// lower_soa_ptr_field_addr lowers `p.f` on a #soa^ pointer: the column element
// address of the pointed element.
@(private)
lower_soa_ptr_field_addr :: proc(l: ^Lowerer, e: ^checked.Expr, ptr_expr: ^checked.Expr, total_off: int) -> Value_ID {
	pv := lower_expr(l, ptr_expr)
	if l.failed {
		return INVALID_VALUE
	}
	soa_id := resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, ptr_expr.type)).elem)
	hdr, idx := soa_pointer_parts(l, pv)
	base := Soa_Base{hdr = hdr, soa_id = soa_id}
	soa_bounds_check(l, base, idx)
	elem_base := resolve_distinct_type(l.tt, types.info_of(l.tt, soa_id).elem)
	field_size := types.size_of(l.tt, e.type)
	col, sub, direct := soa_leaf_for_offset(l, elem_base, total_off, field_size)
	if col < 0 {
		lower_fail(l, "field not inside an #soa column")
		return INVALID_VALUE
	}
	leaves_p := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves_p)
	if !direct {
		// The field spans leaves: gather its leaves into a temporary, the
		// same materialization a multi-leaf field of an #soa index uses.
		tmp := alloca_object(l, e.type)
		mem_zero(&l.b, tmp, i64(field_size))
		for leaf_g, li_g in leaves_p {
			if leaf_g.elem_offset < total_off || leaf_g.elem_offset >= total_off + field_size {
				continue
			}
			fsz := types.size_of(l.tt, leaf_g.type)
			src := soa_col_elem_addr(l, base, li_g, idx, leaf_g.type)
			dst := field_ptr(&l.b, tmp, leaf_g.elem_offset - total_off, types.add_pointer(l.tt, leaf_g.type))
			blit(&l.b, dst, src, i64(fsz))
		}
		return tmp
	}
	leaf_type := e.type
	for leaf_p, li_p in leaves_p {
		if li_p == col {
			leaf_type = leaf_p.type
			break
		}
	}
	addr := soa_col_elem_addr(l, base, col, idx, leaf_type)
	if sub != 0 {
		return field_ptr(&l.b, addr, sub, types.add_pointer(l.tt, e.type))
	}
	return addr
}

// soa_dyn_col_base returns the storage of the first leaf column for a runtime
// lane index `lane` (the direct emitter's emit_soa_col_addr_dyn): the inline
// columns are addressed by their staggered field stride, the stored column
// pointers by eight-byte slots.
@(private)
soa_dyn_col_base :: proc(l: ^Lowerer, base: Soa_Base, lane: Value_ID, stride: int) -> Value_ID {
	info := types.info_of(l.tt, base.soa_id)
	data := types.soa_data_current(l.tt, base.soa_id)
	first := data.fields[0]
	if info.soa_kind == 1 || info.soa_kind == 4 {
		start := field_ptr(&l.b, base.hdr, first.offset, types.add_pointer(l.tt, types.U8))
		return elem_ptr(&l.b, start, lane, stride, 0, types.add_pointer(l.tt, types.U8))
	}
	slot := field_ptr(&l.b, base.hdr, first.offset, types.add_pointer(l.tt, types.RAWPTR))
	slot = elem_ptr(&l.b, slot, lane, 8, 0, types.add_pointer(l.tt, types.RAWPTR))
	return load(&l.b, slot, types.RAWPTR)
}

// soa_bounds_check_limit traps unless idx < limit (an unsigned compare, so a
// negative index fails too). A zero limit is a level with no lanes: the direct
// emitter skips its check there too.
@(private)
soa_bounds_check_limit :: proc(l: ^Lowerer, idx: Value_ID, limit: int) {
	if l.no_bounds_check || limit <= 0 {
		return
	}
	lim := const_int(&l.b, types.INT, u64(limit))
	cond := icmp(&l.b, .Ult, types.BOOL, idx, lim)
	ok_block := create_block(&l.b)
	trap_block := create_block(&l.b)
	cond_br(&l.b, cond, ok_block, trap_block)
	switch_block(&l.b, trap_block)
	bounds_fail(l, idx, lim)
	switch_block(&l.b, ok_block)
	l.terminated = false
}

// lower_soa_chain_addr lowers an index chain rooted at an #soa value or an
// #soa^ pointer whose lane index is not a constant (x[i][j], p[i], p[i][j]):
// the lane selects a column at runtime and the deeper indices add a byte
// offset inside it. It handles only chains whose columns share one leaf size
// and one stride, which is what the direct emitter's dynamic column
// addressing assumes; anything else falls back with a reason.
@(private)
lower_soa_chain_addr :: proc(l: ^Lowerer, e: ^checked.Expr) -> (addr: Value_ID, handled: bool) {
	if e == nil || e.kind != .Index {
		return INVALID_VALUE, false
	}
	chain := make([dynamic]^checked.Expr, 0, 4)
	defer delete(chain)
	cur := e
	for cur != nil && cur.kind == .Index {
		append(&chain, cur)
		cur = cur.left
	}
	if len(chain) < 1 || cur == nil {
		return INVALID_VALUE, false
	}
	inner := chain[len(chain) - 1]
	base: Soa_Base
	elem_idx := INVALID_VALUE
	lane_pos := -1
	soa_id, _ := soa_type_of(l.tt, inner.left.type)
	if soa_id != types.INVALID {
		if len(chain) < 2 {
			// A plain x[i]: the element gather/scatter path.
			return INVALID_VALUE, false
		}
		b, ok := soa_base_of(l, inner.left)
		if !ok {
			return INVALID_VALUE, false
		}
		base = b
		elem_idx = soa_index_int(l, inner.right)
		if l.failed {
			return INVALID_VALUE, true
		}
		soa_bounds_check(l, base, elem_idx)
		lane_pos = len(chain) - 2
	} else {
		ptr_expr: ^checked.Expr = nil
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, inner.left.type)) == .Soa_Pointer {
			ptr_expr = inner.left
		} else if inner.left.kind == .Deref && inner.left.left != nil &&
		   types.kind_of(l.tt, resolve_distinct_type(l.tt, inner.left.left.type)) == .Soa_Pointer {
			ptr_expr = inner.left.left
		}
		if ptr_expr == nil {
			return INVALID_VALUE, false
		}
		pv := lower_expr(l, ptr_expr)
		if l.failed {
			return INVALID_VALUE, true
		}
		soa_id_p := resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, ptr_expr.type)).elem)
		hdr, idx := soa_pointer_parts(l, pv)
		base = Soa_Base{hdr = hdr, soa_id = soa_id_p}
		soa_bounds_check(l, base, idx)
		elem_idx = idx
		lane_pos = len(chain) - 1
	}
	elem_base := resolve_distinct_type(l.tt, types.info_of(l.tt, base.soa_id).elem)
	if types.kind_of(l.tt, elem_base) != .Array {
		return INVALID_VALUE, false
	}
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	if len(leaves) == 0 {
		return INVALID_VALUE, false
	}
	fsz := types.size_of(l.tt, leaves[0].type)
	data := types.soa_data_current(l.tt, base.soa_id)
	info := types.info_of(l.tt, base.soa_id)
	if len(data.fields) < len(leaves) {
		lower_fail(l, "runtime lane index over an incomplete #soa column layout")
		return INVALID_VALUE, true
	}
	stride := 0
	if len(data.fields) > 1 {
		stride = data.fields[1].offset - data.fields[0].offset
	}
	for leaf, li in leaves {
		if types.size_of(l.tt, leaf.type) != fsz {
			lower_fail(l, "runtime lane index over #soa columns of differing sizes")
			return INVALID_VALUE, true
		}
		want := data.fields[0].offset + li * stride
		if info.soa_kind != 1 && info.soa_kind != 4 {
			want = data.fields[0].offset + li * 8
		}
		if data.fields[li].offset != want {
			lower_fail(l, "runtime lane index over a staggered #soa column layout")
			return INVALID_VALUE, true
		}
	}
	lane := soa_index_int(l, chain[lane_pos].right)
	if l.failed {
		return INVALID_VALUE, true
	}
	soa_bounds_check_limit(l, lane, types.info_of(l.tt, elem_base).array_len)
	dyn_off := const_int(&l.b, types.INT, 0)
	lane_ty := resolve_distinct_type(l.tt, types.elem_of(l.tt, elem_base))
	for li := lane_pos - 1; li >= 0; li -= 1 {
		if types.kind_of(l.tt, lane_ty) != .Array {
			lower_fail(l, "runtime lane index into a non-array #soa leaf")
			return INVALID_VALUE, true
		}
		iv := soa_index_int(l, chain[li].right)
		if l.failed {
			return INVALID_VALUE, true
		}
		soa_bounds_check_limit(l, iv, types.info_of(l.tt, lane_ty).array_len)
		lvl_stride := types.size_of(l.tt, types.elem_of(l.tt, lane_ty))
		if lvl_stride > 0 {
			step := binary(&l.b, .Mul, types.INT, iv, const_int(&l.b, types.INT, u64(lvl_stride)))
			dyn_off = add(&l.b, types.INT, dyn_off, step)
		}
		lane_ty = resolve_distinct_type(l.tt, types.elem_of(l.tt, lane_ty))
	}
	col := soa_dyn_col_base(l, base, lane, stride)
	off := binary(&l.b, .Mul, types.INT, elem_idx, const_int(&l.b, types.INT, u64(fsz)))
	off = add(&l.b, types.INT, off, dyn_off)
	return elem_ptr(&l.b, col, off, 1, 0, types.add_pointer(l.tt, e.type)), true
}

// --- allocation, growth and free -----------------------------------------

// soa_align_up rounds an integer value up to a power-of-two alignment.
@(private)
soa_align_up :: proc(l: ^Lowerer, v: Value_ID, align: int) -> Value_ID {
	if align <= 1 {
		return v
	}
	a := u64(align)
	added := add(&l.b, types.INT, v, const_int(&l.b, types.INT, a - 1))
	return binary(&l.b, .And, types.INT, added, const_int(&l.b, types.INT, ~(a - 1)))
}

// soa_leaf_size_of is the element size of column `col`.
@(private)
soa_leaf_size_of :: proc(l: ^Lowerer, soa_id: types.ID, col: int) -> int {
	return soa_leaf_stride(l, soa_id, col)
}

// soa_col_offsets computes the byte offset of every column inside one
// allocation of `cap` elements, plus the total size. It is a port of the
// direct emitter's soa_col_offsets_runtime, which mirrors the reference's
// _soa_layout: sequential columns aligned to the element alignment with 4 KiB
// page staggering, so allocations from append, reserve and the runtime's own
// reserve_soa agree on the layout and total size.
@(private)
soa_col_offsets :: proc(l: ^Lowerer, soa_id: types.ID, cap: Value_ID) -> (offs: []Value_ID, total: Value_ID) {
	info := types.info_of(l.tt, soa_id)
	data := types.soa_data_current(l.tt, soa_id)
	ncols := types.soa_col_count(l.tt, soa_id)
	offs = make([]Value_ID, ncols)
	offs_buf := alloca_raw(&l.b, max(ncols, 1) * 8, 8)
	// The loop state (running offset, inner index, stagger start) stays in
	// memory: promoting the running offset miscompiles the staggered layout
	// under the SSA backend (soa_columns_staggered fails with both
	// allocators), and the retry edge carries the offset unchanged - the
	// self-referential phi shape trivial-phi elimination in mem2reg cannot
	// fold. One indexed access keeps the slots as memory (the offsets buffer
	// below is indexed for the same reason).
	state := alloca_raw(&l.b, 24, 8)
	// The slots are typed INT accesses: the raw alloca is addressed through a
	// bitcast so the strict verifier sees matching pointee types, and the
	// bitcast also keeps the slots in memory for mem2reg.
	rcx_slot := as_type(l, state, types.add_pointer(l.tt, types.INT))
	j_slot := field_ptr(&l.b, state, 8, types.add_pointer(l.tt, types.INT))
	start_slot := field_ptr(&l.b, state, 16, types.add_pointer(l.tt, types.INT))
	state_word := elem_ptr(&l.b, state, const_int(&l.b, types.INT, 0), 8, 0, types.add_pointer(l.tt, types.INT))
	store(&l.b, state_word, const_int(&l.b, types.INT, 0))
	store(&l.b, rcx_slot, const_int(&l.b, types.INT, 0))
	zero := const_int(&l.b, types.INT, 0)
	one := const_int(&l.b, types.INT, 1)
	if info.soa_kind == 4 {
		for ci in 0 ..< ncols {
			fsz := soa_leaf_size_of(l, soa_id, ci)
			leaves := types.soa_flatten_fields(l.tt, resolve_distinct_type(l.tt, info.elem))
			fal := types.align_of(l.tt, leaves[ci].type)
			delete(leaves)
			rcx := load(&l.b, rcx_slot, types.INT)
			rcx = soa_align_up(l, rcx, fal)
			store(&l.b, rcx_slot, rcx)
			store(&l.b, field_ptr(&l.b, offs_buf, ci * 8, types.add_pointer(l.tt, types.INT)), rcx)
			n := binary(&l.b, .Mul, types.INT, cap, const_int(&l.b, types.INT, u64(fsz)))
			store(&l.b, rcx_slot, add(&l.b, types.INT, rcx, n))
		}
	} else {
		max_align := types.align_of(l.tt, types.elem_of(l.tt, soa_id))
		if max_align < 1 {
			max_align = 1
		}
		step := max(max_align, 128)
		for ci in 0 ..< ncols {
			fsz := soa_leaf_size_of(l, soa_id, ci)
			rcx := load(&l.b, rcx_slot, types.INT)
			rcx = soa_align_up(l, rcx, max_align)
			store(&l.b, rcx_slot, rcx)
			if ci > 0 && ci < 32 {
				store(&l.b, start_slot, rcx)
				store(&l.b, j_slot, zero)
				top := create_block(&l.b)
				adjust := create_block(&l.b)
				done := create_block(&l.b)
				br(&l.b, top)
				switch_block(&l.b, top)
				l.terminated = false
				rcx_t := load(&l.b, rcx_slot, types.INT)
				j_t := load(&l.b, j_slot, types.INT)
				more := icmp(&l.b, .Ult, types.BOOL, j_t, const_int(&l.b, types.INT, u64(ci)))
				next_j := create_block(&l.b)
				check_bb := create_block(&l.b)
				cond_br(&l.b, more, check_bb, done)
				switch_block(&l.b, check_bb)
				l.terminated = false
				off_j := load(&l.b, elem_ptr(&l.b, offs_buf, j_t, 8, 0, types.add_pointer(l.tt, types.INT)), types.INT)
				apart := sub(&l.b, types.INT, rcx_t, off_j)
				far := icmp(&l.b, .Uge, types.BOOL, apart, const_int(&l.b, types.INT, 3968))
				residue := binary(&l.b, .And, types.INT, apart, const_int(&l.b, types.INT, 4095))
				low := icmp(&l.b, .Ult, types.BOOL, residue, const_int(&l.b, types.INT, 128))
				high := icmp(&l.b, .Ugt, types.BOOL, residue, const_int(&l.b, types.INT, 3968))
				collides := binary(&l.b, .Or, types.BOOL, low, high)
				hit := binary(&l.b, .And, types.BOOL, far, collides)
				cond_br(&l.b, hit, adjust, next_j)
				switch_block(&l.b, next_j)
				l.terminated = false
				store(&l.b, j_slot, add(&l.b, types.INT, j_t, one))
				br(&l.b, top)
				switch_block(&l.b, adjust)
				l.terminated = false
				bumped := soa_align_up(l, add(&l.b, types.INT, rcx_t, one), step)
				delta := sub(&l.b, types.INT, bumped, load(&l.b, start_slot, types.INT))
				col_bytes := binary(&l.b, .Mul, types.INT, cap, const_int(&l.b, types.INT, u64(fsz)))
				limit := select_value(&l.b, types.INT, icmp(&l.b, .Ugt, types.BOOL, col_bytes, const_int(&l.b, types.INT, 4096)), const_int(&l.b, types.INT, 4096), col_bytes)
				fits := icmp(&l.b, .Ule, types.BOOL, delta, limit)
				keep := create_block(&l.b)
				stop := create_block(&l.b)
				cond_br(&l.b, fits, keep, stop)
				switch_block(&l.b, keep)
				l.terminated = false
				store(&l.b, rcx_slot, bumped)
				store(&l.b, j_slot, zero)
				br(&l.b, top)
				switch_block(&l.b, stop)
				l.terminated = false
				store(&l.b, rcx_slot, load(&l.b, start_slot, types.INT))
				br(&l.b, done)
				switch_block(&l.b, done)
				l.terminated = false
			}
			store(&l.b, field_ptr(&l.b, offs_buf, ci * 8, types.add_pointer(l.tt, types.INT)), load(&l.b, rcx_slot, types.INT))
			rcx = load(&l.b, rcx_slot, types.INT)
			n := binary(&l.b, .Mul, types.INT, cap, const_int(&l.b, types.INT, u64(fsz)))
			store(&l.b, rcx_slot, add(&l.b, types.INT, rcx, n))
		}
		rcx := load(&l.b, rcx_slot, types.INT)
		rcx = soa_align_up(l, rcx, max_align)
		store(&l.b, rcx_slot, rcx)
	}
	for ci in 0 ..< ncols {
		offs[ci] = load(&l.b, field_ptr(&l.b, offs_buf, ci * 8, types.add_pointer(l.tt, types.INT)), types.INT)
	}
	total = load(&l.b, rcx_slot, types.INT)
	return
}

// soa_max_align is the alignment the layout gives the whole column block.
@(private)
soa_max_align :: proc(l: ^Lowerer, soa_id: types.ID) -> int {
	max_align := 1
	data := types.soa_data_current(l.tt, soa_id)
	for f in data.fields {
		if types.kind_of(l.tt, resolve_distinct_type(l.tt, f.type)) != .Array &&
		   types.kind_of(l.tt, resolve_distinct_type(l.tt, f.type)) != .Multi_Pointer {
			continue
		}
		fa := types.align_of(l.tt, types.elem_of(l.tt, f.type))
		if fa > max_align {
			max_align = fa
		}
	}
	return max_align
}

// soa_len_of_expr lowers an optional length operand to int.
@(private)
soa_len_of_expr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if e == nil {
		return const_int(&l.b, types.INT, 0)
	}
	v := lower_expr(l, e)
	if l.failed {
		return INVALID_VALUE
	}
	return convert_value(l, v, e.type, types.INT)
}

// lower_soa_make_impl lowers `make(#soa[...]T, len[, cap][, allocator])`.
// Slice and dynamic #soa headers get one heap block holding every column at
// the staggered layout offsets; fixed-capacity dynamic arrays only record the
// length over their inline columns.
@(private)
lower_soa_make_impl :: proc(l: ^Lowerer, e: ^checked.Expr, want_err: bool) -> (value: Value_ID, err: Value_ID) {
	err = INVALID_VALUE
	soa_id := resolve_distinct_type(l.tt, e.type)
	info := types.info_of(l.tt, soa_id)
	alloc := allocator_info(l)
	err_t := allocator_error_type(l.tt)
	hdr_sz := types.size_of(l.tt, soa_id)
	hdr := alloca_raw(&l.b, (hdr_sz + 7) &~ 7, max(types.align_of(l.tt, soa_id), 8))
	mem_zero(&l.b, hdr, i64(hdr_sz))
	len_v := soa_len_of_expr(l, e.left)
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	cap_v := len_v
	if e.right != nil {
		cap_v = soa_len_of_expr(l, e.right)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	}
	// The reference make_soa returns a zero header for a non-positive
	// length instead of storing a negative one.
	{
		zero_c := const_int(&l.b, types.INT, 0)
		len_v = select_value(&l.b, types.INT, icmp(&l.b, .Lt, types.BOOL, len_v, zero_c), zero_c, len_v)
		cap_v = select_value(&l.b, types.INT, icmp(&l.b, .Lt, types.BOOL, cap_v, zero_c), zero_c, cap_v)
	}
	switch info.soa_kind {
	case 1:
		lower_fail(l, "make of a fixed #soa array")
		return INVALID_VALUE, INVALID_VALUE
	case 4:
		// Inline columns: the length is the only header word to set.
		store(&l.b, field_ptr(&l.b, hdr, hdr_sz - 8, types.add_pointer(l.tt, types.INT)), len_v)
		if want_err {
			err = zero_value(l, err_t)
		}
		return hdr, err
	}
	if !alloc.available {
		if len(e.args) > 0 && e.args[0] != nil {
			// A contextless procedure can still allocate through an explicit
			// allocator argument: the Allocator ABI comes from the argument's
			// type, not from the context.
			alloc = allocator_info_from_type(l, allocator_type_of(l.tt, e.args[0].type))
			if !alloc.available {
				lower_fail(l, "make of an #soa with an explicit allocator of an unsupported type")
				return INVALID_VALUE, INVALID_VALUE
			}
		} else {
			// No context (a contextless procedure): the direct emitter allocates
			// the column block with mmap, and the header keeps a zero allocator.
			offs_mm, total_mm := soa_col_offsets(l, soa_id, cap_v)
			defer delete(offs_mm)
			block := cva_mmap(l, total_mm)
			byte_ty := types.add_pointer(l.tt, types.U8)
			for ci in 0 ..< types.soa_col_count(l.tt, soa_id) {
				col := elem_ptr(&l.b, block, offs_mm[ci], 1, 0, byte_ty)
				store(&l.b, field_ptr(&l.b, hdr, ci * 8, types.add_pointer(l.tt, types.RAWPTR)), as_type(l, col, types.RAWPTR))
			}
			store(&l.b, field_ptr(&l.b, hdr, soa_len_offset_of(l.tt, soa_id), types.add_pointer(l.tt, types.INT)), len_v)
			if info.soa_kind == 3 {
				store(&l.b, field_ptr(&l.b, hdr, types.soa_cap_offset(l.tt, soa_id), types.add_pointer(l.tt, types.INT)), cap_v)
			}
			if want_err {
				err = zero_value(l, err_t)
			}
			return hdr, err
		}
	}
	offs, total := soa_col_offsets(l, soa_id, cap_v)
	defer delete(offs)
	align_v := const_int(&l.b, types.INT, u64(soa_max_align(l, soa_id)))
	alloc_proc: Value_ID
	alloc_data: Value_ID
	if len(e.args) > 0 && e.args[0] != nil {
		alloc_proc, alloc_data, _ = allocator_words(l, e.args[0], alloc)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	} else {
		ctx := context_value(l)
		if ctx == INVALID_VALUE {
			lower_fail(l, "make of an #soa needs a context this procedure has none for")
			return INVALID_VALUE, INVALID_VALUE
		}
		alloc_ptr := field_ptr(&l.b, ctx, alloc.alloc_field_off, types.add_pointer(l.tt, alloc.alloc_type))
		alloc_proc = load(&l.b, field_ptr(&l.b, alloc_ptr, alloc.proc_off, types.add_pointer(l.tt, alloc.proc_type)), alloc.proc_type)
		alloc_data = load(&l.b, field_ptr(&l.b, alloc_ptr, alloc.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	}
	buf := allocator_call_from(l, alloc, alloc_proc, alloc_data, 0, total, align_v, const_int(&l.b, types.RAWPTR, 0), const_int(&l.b, types.INT, 0))
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	data := load(&l.b, field_ptr(&l.b, buf, alloc.ret_data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	for ci in 0 ..< types.soa_col_count(l.tt, soa_id) {
		col := elem_ptr(&l.b, data, offs[ci], 1, 0, types.add_pointer(l.tt, types.U8))
		store(&l.b, field_ptr(&l.b, hdr, ci * 8, types.add_pointer(l.tt, types.RAWPTR)), as_type(l, col, types.RAWPTR))
	}
	store(&l.b, field_ptr(&l.b, hdr, soa_len_offset_of(l.tt, soa_id), types.add_pointer(l.tt, types.INT)), len_v)
	if info.soa_kind == 3 {
		store(&l.b, field_ptr(&l.b, hdr, types.soa_cap_offset(l.tt, soa_id), types.add_pointer(l.tt, types.INT)), cap_v)
		store(&l.b, field_ptr(&l.b, hdr, types.soa_len_offset(l.tt, soa_id) + 16 + alloc.proc_off, types.add_pointer(l.tt, alloc.proc_type)), alloc_proc)
		store(&l.b, field_ptr(&l.b, hdr, types.soa_len_offset(l.tt, soa_id) + 16 + alloc.data_off, types.add_pointer(l.tt, types.RAWPTR)), alloc_data)
	}
	if want_err {
		err = coerce_operand(l, slot_value(l, buf, alloc.ret_err_off, alloc.ret_err_type), err_t)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	}
	return hdr, err
}

// Soa_Free_Parts is what lower_free needs from an #soa header to release it.
@(private)
Soa_Free_Parts :: struct {
	ptr:           Value_ID,
	old_size:      Value_ID,
	hdr_alloc_off: int,
	hdr_size:      int,
}

// soa_free_parts reads an #soa header for freeing: the block pointer is the
// first column's storage and the size is the column layout total for the
// capacity (fixed and fixed-capacity arrays own no block).
@(private)
soa_free_parts :: proc(l: ^Lowerer, hdr: Value_ID, soa_id: types.ID) -> Soa_Free_Parts {
	info := types.info_of(l.tt, soa_id)
	p := Soa_Free_Parts{hdr_size = types.size_of(l.tt, soa_id)}
	switch info.soa_kind {
	case 1, 4:
		p.ptr = const_int(&l.b, types.RAWPTR, 0)
		p.old_size = const_int(&l.b, types.INT, 0)
	case 2, 3:
		p.ptr = load(&l.b, field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
		cap_v: Value_ID
		if info.soa_kind == 2 {
			cap_v = load(&l.b, field_ptr(&l.b, hdr, soa_len_offset_of(l.tt, soa_id), types.add_pointer(l.tt, types.INT)), types.INT)
		} else {
			cap_v = load(&l.b, field_ptr(&l.b, hdr, types.soa_cap_offset(l.tt, soa_id), types.add_pointer(l.tt, types.INT)), types.INT)
			p.hdr_alloc_off = types.soa_len_offset(l.tt, soa_id) + 16
		}
		offs, total := soa_col_offsets(l, soa_id, cap_v)
		delete(offs)
		p.old_size = total
	}
	return p
}

// soa_stage_value materializes one appended element into a temporary and
// returns its address.
@(private)
soa_stage_value :: proc(l: ^Lowerer, v: Value_ID, v_type, elem_type: types.ID) -> Value_ID {
	tmp := alloca_object(l, elem_type)
	if value_class(l.tt, elem_type) == .Mem {
		if value_class(l.tt, v_type) != .Mem {
			lower_fail(l, "#soa element from a non-address value")
			return INVALID_VALUE
		}
		blit(&l.b, tmp, v, i64(types.size_of(l.tt, elem_type)))
		return tmp
	}
	cv := convert_value(l, v, v_type, elem_type)
	if l.failed {
		return INVALID_VALUE
	}
	store(&l.b, tmp, cv)
	return tmp
}

// lower_soa_append_impl lowers `append(&x, a, b, ...)` on an #soa dynamic or
// fixed-capacity dynamic array: stage the elements, grow the column block
// through the header allocator (copying the old columns, freeing the old
// block), scatter, bump the length. The value is the number of elements
// appended.
@(private)
lower_soa_append_impl :: proc(l: ^Lowerer, e: ^checked.Expr, want_err: bool, reserve_req: Value_ID = INVALID_VALUE) -> (value: Value_ID, err: Value_ID) {
	err = INVALID_VALUE
	soa_id := resolve_distinct_type(l.tt, e.left.type)
	info := types.info_of(l.tt, soa_id)
	kind := info.soa_kind
	if kind != 3 && kind != 4 {
		lower_fail(l, "append to a non-growable #soa")
		return INVALID_VALUE, INVALID_VALUE
	}
	is_spread := e.or_index == 1 && reserve_req == INVALID_VALUE
	alloc := allocator_info(l)
	if kind == 3 && !alloc.available {
		lower_fail(l, "append to an #soa without an available context allocator")
		return INVALID_VALUE, INVALID_VALUE
	}
	hdr := lower_addr(l, e.left)
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	base := Soa_Base{hdr = hdr, soa_id = soa_id}
	len_off := soa_len_offset_of(l.tt, soa_id)
	len_ptr := field_ptr(&l.b, hdr, len_off, types.add_pointer(l.tt, types.INT))
	// The length is loaded after the arguments are staged (below), so the
	// nil-header guard can branch around every header dereference.
	elem := info.elem
	count: Value_ID
	// The spread source: either a staged #soa header (columns copied out, so
	// growth cannot free the source under the loop) or a flat slice pair.
	src := Soa_Base{hdr = INVALID_VALUE, soa_id = types.INVALID}
	flat_data: Value_ID
	flat_elem_stride := 0
	stage_block := INVALID_VALUE
	stage_total := Value_ID(0)
	stages: []Value_ID
	defer delete(stages)
	if reserve_req != INVALID_VALUE {
		count = const_int(&l.b, types.INT, 0)
	} else if is_spread {
		if len(e.args) != 1 || e.args[0] == nil {
			lower_fail(l, "spread append without a source")
			return INVALID_VALUE, INVALID_VALUE
		}
		src_expr := e.args[0]
		src_soa_id, _ := soa_type_of(l.tt, src_expr.type)
		if src_soa_id != types.INVALID {
			alloc := allocator_info(l)
			if !alloc.available {
				lower_fail(l, "spread append of an #soa without an available context allocator")
				return INVALID_VALUE, INVALID_VALUE
			}
			src_base, ok := soa_base_of(l, src_expr)
			if !ok {
				return INVALID_VALUE, INVALID_VALUE
			}
			count = soa_len_value(l, src_base)
			offs, total := soa_col_offsets(l, src_soa_id, count)
			defer delete(offs)
			stage_total = total
			align_v := const_int(&l.b, types.INT, u64(soa_max_align(l, src_soa_id)))
			ctx := context_value(l)
			if ctx == INVALID_VALUE {
				lower_fail(l, "spread append needs a context this procedure has none for")
				return INVALID_VALUE, INVALID_VALUE
			}
			alloc_ptr := field_ptr(&l.b, ctx, alloc.alloc_field_off, types.add_pointer(l.tt, alloc.alloc_type))
			alloc_proc := load(&l.b, field_ptr(&l.b, alloc_ptr, alloc.proc_off, types.add_pointer(l.tt, alloc.proc_type)), alloc.proc_type)
			alloc_data := load(&l.b, field_ptr(&l.b, alloc_ptr, alloc.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
			buf := allocator_call_from(l, alloc, alloc_proc, alloc_data, 0, total, align_v, const_int(&l.b, types.RAWPTR, 0), const_int(&l.b, types.INT, 0))
			if l.failed {
				return INVALID_VALUE, INVALID_VALUE
			}
			stage_block = load(&l.b, field_ptr(&l.b, buf, alloc.ret_data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
			for ci in 0 ..< types.soa_col_count(l.tt, src_soa_id) {
				s := soa_col_base(l, src_base, ci)
				d := add(&l.b, types.RAWPTR, stage_block, offs[ci])
				fsz := soa_leaf_size_of(l, src_soa_id, ci)
				nbytes := binary(&l.b, .Mul, types.INT, count, const_int(&l.b, types.INT, u64(fsz)))
				lower_copy_bytes(l, d, s, nbytes)
				if l.failed {
					return INVALID_VALUE, INVALID_VALUE
				}
			}
			stage_hdr := alloca_raw(&l.b, types.size_of(l.tt, src_soa_id), max(types.align_of(l.tt, src_soa_id), 8))
			mem_zero(&l.b, stage_hdr, i64(types.size_of(l.tt, src_soa_id)))
			for ci in 0 ..< types.soa_col_count(l.tt, src_soa_id) {
				col := elem_ptr(&l.b, stage_block, offs[ci], 1, 0, types.add_pointer(l.tt, types.U8))
				store(&l.b, field_ptr(&l.b, stage_hdr, ci * 8, types.add_pointer(l.tt, types.RAWPTR)), as_type(l, col, types.RAWPTR))
			}
			store(&l.b, field_ptr(&l.b, stage_hdr, soa_len_offset_of(l.tt, src_soa_id), types.add_pointer(l.tt, types.INT)), count)
			src = Soa_Base{hdr = stage_hdr, soa_id = src_soa_id}
		} else {
			sv := lower_expr(l, src_expr)
			if l.failed {
				return INVALID_VALUE, INVALID_VALUE
			}
			if value_class(l.tt, src_expr.type) != .Pair_Int {
				lower_fail(l, "spread append of an unsupported source")
				return INVALID_VALUE, INVALID_VALUE
			}
			pair_tmp := alloca_raw(&l.b, 16, 8)
			store(&l.b, field_ptr(&l.b, pair_tmp, 0, types.add_pointer(l.tt, types.RAWPTR)), pair_lo(&l.b, types.RAWPTR, sv))
			store(&l.b, field_ptr(&l.b, pair_tmp, 8, types.add_pointer(l.tt, types.INT)), pair_hi(&l.b, types.INT, sv))
			flat_data = load(&l.b, field_ptr(&l.b, pair_tmp, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
			count = load(&l.b, field_ptr(&l.b, pair_tmp, 8, types.add_pointer(l.tt, types.INT)), types.INT)
			flat_elem_stride = types.size_of(l.tt, elem)
		}
	} else {
		n := len(e.args)
		stages = make([]Value_ID, n)
		for arg, i in e.args {
			v := lower_expr(l, arg)
			if l.failed {
				return INVALID_VALUE, INVALID_VALUE
			}
			stages[i] = soa_stage_value(l, v, arg.type, elem)
			if l.failed {
				return INVALID_VALUE, INVALID_VALUE
			}
		}
		count = const_int(&l.b, types.INT, u64(n))
	}
	// A nil header (a missing map key's &m[k], or a nil ^#soa[dynamic]T)
	// appends nothing: the runtime _append_soa_elems/_reserve_soa nil-check
	// its array pointer and report (0, nil). Fixed-capacity SOA append has
	// no such check and stays unguarded.
	soa_done_bb := Block_ID(0)
	soa_nil_end := Block_ID(0)
	soa_nil_zero := INVALID_VALUE
	soa_nil_err := INVALID_VALUE
	if kind == 3 {
		nil_bb := create_block(&l.b)
		body_bb := create_block(&l.b)
		soa_done_bb = create_block(&l.b)
		hdr_nil := icmp(&l.b, .Eq, types.BOOL, as_type(l, hdr, types.RAWPTR), const_int(&l.b, types.RAWPTR, 0))
		cond_br(&l.b, hdr_nil, nil_bb, body_bb)
		open_block(l, nil_bb)
		soa_nil_zero = const_int(&l.b, types.INT, 0)
		if want_err {
			soa_nil_err = zero_value(l, allocator_error_type(l.tt))
		}
		if stage_block != INVALID_VALUE {
			// Release the staged spread source, as on the append path.
			ctx_nil := context_value(l)
			if ctx_nil == INVALID_VALUE {
				lower_fail(l, "append to an #soa needs a context this procedure has none for")
				return INVALID_VALUE, INVALID_VALUE
			}
			alloc_nil := allocator_info(l)
			alloc_ptr_nil := field_ptr(&l.b, ctx_nil, alloc_nil.alloc_field_off, types.add_pointer(l.tt, alloc_nil.alloc_type))
			alloc_proc_nil := load(&l.b, field_ptr(&l.b, alloc_ptr_nil, alloc_nil.proc_off, types.add_pointer(l.tt, alloc_nil.proc_type)), alloc_nil.proc_type)
			alloc_data_nil := load(&l.b, field_ptr(&l.b, alloc_ptr_nil, alloc_nil.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
			_ = allocator_call_from(l, alloc_nil, alloc_proc_nil, alloc_data_nil, 1, const_int(&l.b, types.INT, 0), const_int(&l.b, types.INT, 0), stage_block, stage_total)
			if l.failed {
				return INVALID_VALUE, INVALID_VALUE
			}
		}
		br(&l.b, soa_done_bb)
		soa_nil_end = l.b.current
		open_block(l, body_bb)
	}
	len0 := load(&l.b, len_ptr, types.INT)
	if kind == 4 {
		avail := sub(&l.b, types.INT, const_int(&l.b, types.INT, u64(info.array_len)), len0)
		no_room := icmp(&l.b, .Uge, types.BOOL, count, avail)
		write_count := select_value(&l.b, types.INT, no_room, avail, count)
		if is_spread {
			soa_scatter_range(l, base, len0, write_count, src, flat_data, flat_elem_stride)
		} else {
			for stage, i in stages {
				room := icmp(&l.b, .Ugt, types.BOOL, write_count, const_int(&l.b, types.INT, u64(i)))
				do_bb := create_block(&l.b)
				done_bb := create_block(&l.b)
				cond_br(&l.b, room, do_bb, done_bb)
				switch_block(&l.b, do_bb)
				l.terminated = false
				soa_elem_scatter(l, base, add(&l.b, types.INT, len0, const_int(&l.b, types.INT, u64(i))), stage)
				br(&l.b, done_bb)
				switch_block(&l.b, done_bb)
				l.terminated = false
			}
		}
		store(&l.b, len_ptr, add(&l.b, types.INT, len0, write_count))
		if want_err {
			err = zero_value(l, allocator_error_type(l.tt))
		}
		return write_count, err
	}
	// Dynamic: grow when the capacity is short.
	cap_off := types.soa_cap_offset(l.tt, soa_id)
	cap_ptr := field_ptr(&l.b, hdr, cap_off, types.add_pointer(l.tt, types.INT))
	cap0 := load(&l.b, cap_ptr, types.INT)
	need := add(&l.b, types.INT, len0, count)
	if reserve_req != INVALID_VALUE {
		need = reserve_req
	}
	full := icmp(&l.b, .Ugt, types.BOOL, need, cap0)
	grow_bb := create_block(&l.b)
	cont_bb := create_block(&l.b)
	cond_br(&l.b, full, grow_bb, cont_bb)
	switch_block(&l.b, grow_bb)
	l.terminated = false
	// The official runtime's capacity policy (cap is observable): reserve
	// takes the requested capacity exactly, a single append is 2*cap + 8,
	// several arguments or a spread 2*cap + max(8, count).
	cap2 := binary(&l.b, .Mul, types.INT, cap0, const_int(&l.b, types.INT, 2))
	newcap: Value_ID
	if reserve_req != INVALID_VALUE {
		newcap = reserve_req
	} else if !is_spread && len(e.args) == 1 {
		newcap = add(&l.b, types.INT, cap2, const_int(&l.b, types.INT, 8))
	} else {
		cnt_low := icmp(&l.b, .Lt, types.BOOL, count, const_int(&l.b, types.INT, 8))
		cnt8 := select_value(&l.b, types.INT, cnt_low, const_int(&l.b, types.INT, 8), count)
		newcap = binary(&l.b, .Add, types.INT, cap2, cnt8)
	}
	offs_new, total_new := soa_col_offsets(l, soa_id, newcap)
	defer delete(offs_new)
	align_v := const_int(&l.b, types.INT, u64(soa_max_align(l, soa_id)))
	// The header's allocator when it carries one, else the context's.
	hdr_proc := load(&l.b, field_ptr(&l.b, hdr, types.soa_len_offset(l.tt, soa_id) + 16 + alloc.proc_off, types.add_pointer(l.tt, alloc.proc_type)), alloc.proc_type)
	hdr_data := load(&l.b, field_ptr(&l.b, hdr, types.soa_len_offset(l.tt, soa_id) + 16 + alloc.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	ctx_proc: Value_ID
	ctx_data: Value_ID
	ctx := context_value(l)
	if ctx == INVALID_VALUE {
		lower_fail(l, "append to an #soa needs a context this procedure has none for")
		return INVALID_VALUE, INVALID_VALUE
	}
	alloc_ptr := field_ptr(&l.b, ctx, alloc.alloc_field_off, types.add_pointer(l.tt, alloc.alloc_type))
	ctx_proc = load(&l.b, field_ptr(&l.b, alloc_ptr, alloc.proc_off, types.add_pointer(l.tt, alloc.proc_type)), alloc.proc_type)
	ctx_data = load(&l.b, field_ptr(&l.b, alloc_ptr, alloc.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	has_hdr := icmp(&l.b, .Ne, types.BOOL, hdr_proc, const_int(&l.b, alloc.proc_type, 0))
	use_proc := select_value(&l.b, alloc.proc_type, has_hdr, hdr_proc, ctx_proc)
	use_data := select_value(&l.b, types.RAWPTR, has_hdr, hdr_data, ctx_data)
	buf := allocator_call_from(l, alloc, use_proc, use_data, 0, total_new, align_v, const_int(&l.b, types.RAWPTR, 0), const_int(&l.b, types.INT, 0))
	if l.failed {
		return INVALID_VALUE, INVALID_VALUE
	}
	block := load(&l.b, field_ptr(&l.b, buf, alloc.ret_data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	// Copy the live columns into the new block.
	for ci in 0 ..< types.soa_col_count(l.tt, soa_id) {
		src := soa_col_base(l, base, ci)
		dst := add(&l.b, types.RAWPTR, block, offs_new[ci])
		fsz := soa_leaf_size_of(l, soa_id, ci)
		nbytes := binary(&l.b, .Mul, types.INT, len0, const_int(&l.b, types.INT, u64(fsz)))
		lower_copy_bytes(l, dst, src, nbytes)
		if l.failed {
			return INVALID_VALUE, INVALID_VALUE
		}
	}
	// Free the old block (the first column's storage) when there is one.
	old_block := load(&l.b, field_ptr(&l.b, hdr, 0, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
	do_free := create_block(&l.b)
	no_free := create_block(&l.b)
	non_nil := icmp(&l.b, .Ne, types.BOOL, old_block, const_int(&l.b, types.RAWPTR, 0))
	cond_br(&l.b, non_nil, do_free, no_free)
	switch_block(&l.b, do_free)
	l.terminated = false
	offs_old, total_old := soa_col_offsets(l, soa_id, cap0)
	delete(offs_old)
	free_buf := allocator_call_from(l, alloc, use_proc, use_data, 1, const_int(&l.b, types.INT, 0), const_int(&l.b, types.INT, 0), old_block, total_old)
	if free_buf == INVALID_VALUE {
		return INVALID_VALUE, INVALID_VALUE
	}
	br(&l.b, no_free)
	switch_block(&l.b, no_free)
	l.terminated = false
	for ci in 0 ..< types.soa_col_count(l.tt, soa_id) {
		col := add(&l.b, types.RAWPTR, block, offs_new[ci])
		store(&l.b, field_ptr(&l.b, hdr, ci * 8, types.add_pointer(l.tt, types.RAWPTR)), col)
	}
	store(&l.b, cap_ptr, newcap)
	store(&l.b, field_ptr(&l.b, hdr, types.soa_len_offset(l.tt, soa_id) + 16 + alloc.proc_off, types.add_pointer(l.tt, alloc.proc_type)), use_proc)
	store(&l.b, field_ptr(&l.b, hdr, types.soa_len_offset(l.tt, soa_id) + 16 + alloc.data_off, types.add_pointer(l.tt, types.RAWPTR)), use_data)
	br(&l.b, cont_bb)
	switch_block(&l.b, cont_bb)
	l.terminated = false
	if is_spread {
		soa_scatter_range(l, base, len0, count, src, flat_data, flat_elem_stride)
	} else {
		for stage, i in stages {
			soa_elem_scatter(l, base, add(&l.b, types.INT, len0, const_int(&l.b, types.INT, u64(i))), stage)
		}
	}
	store(&l.b, len_ptr, add(&l.b, types.INT, len0, count))
	if stage_block != INVALID_VALUE {
		// Release the staged source columns.
		ctx := context_value(l)
		alloc_ptr := field_ptr(&l.b, ctx, alloc.alloc_field_off, types.add_pointer(l.tt, alloc.alloc_type))
		alloc_proc := load(&l.b, field_ptr(&l.b, alloc_ptr, alloc.proc_off, types.add_pointer(l.tt, alloc.proc_type)), alloc.proc_type)
		alloc_data := load(&l.b, field_ptr(&l.b, alloc_ptr, alloc.data_off, types.add_pointer(l.tt, types.RAWPTR)), types.RAWPTR)
		_ = allocator_call_from(l, alloc, alloc_proc, alloc_data, 1, const_int(&l.b, types.INT, 0), const_int(&l.b, types.INT, 0), stage_block, stage_total)
	}
	if want_err {
		err = zero_value(l, allocator_error_type(l.tt))
	}
	if kind == 3 {
		body_end := l.b.current
		br(&l.b, soa_done_bb)
		open_block(l, soa_done_bb)
		// Predecessors are in edge-emission order: the nil block branched to
		// the join before the body was lowered.
		value = phi(&l.b, types.INT, []Value_ID{soa_nil_zero, count}, []Block_ID{soa_nil_end, body_end})
		if want_err {
			err = phi(&l.b, allocator_error_type(l.tt), []Value_ID{soa_nil_err, err}, []Block_ID{soa_nil_end, body_end})
		}
		return value, err
	}
	return count, err
}

// lower_soa_slice_expr lowers `x[lo:hi]` on an #soa value to an #soa[]T slice
// header: each column pointer moves by lo elements and the length is hi-lo
// (hi defaults to the source length, lo to zero).
@(private)
lower_soa_slice_expr :: proc(l: ^Lowerer, e: ^checked.Expr, soa_id: types.ID) -> Value_ID {
	base, ok := soa_base_of(l, e.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "slice of an unsupported #soa expression")
		}
		return INVALID_VALUE
	}
	ncols := types.soa_col_count(l.tt, soa_id)
	res_id := resolve_distinct_type(l.tt, e.type)
	low := const_int(&l.b, types.INT, 0)
	if e.low != nil {
		low = soa_index_int(l, e.low)
		if l.failed {
			return INVALID_VALUE
		}
	}
	high := soa_len_value(l, base)
	if e.high != nil {
		high = soa_index_int(l, e.high)
		if l.failed {
			return INVALID_VALUE
		}
	}
	// Bounds: low <= high <= len.
	if !l.no_bounds_check {
		length := soa_len_value(l, base)
		ok_hi := icmp(&l.b, .Ule, types.BOOL, high, length)
		ok_lo := icmp(&l.b, .Ule, types.BOOL, low, high)
		cond := binary(&l.b, .And, types.BOOL, ok_hi, ok_lo)
		ok_block := create_block(&l.b)
		trap_block := create_block(&l.b)
		cond_br(&l.b, cond, ok_block, trap_block)
		switch_block(&l.b, trap_block)
		trap(&l.b, .Bounds)
		switch_block(&l.b, ok_block)
		l.terminated = false
	}
	n := sub(&l.b, types.INT, high, low)
	view_sz := ncols * 8 + 8
	view := alloca_raw(&l.b, (view_sz + 7) &~ 7, 8)
	for ci in 0 ..< ncols {
		src := soa_col_base(l, base, ci)
		fsz := soa_leaf_size_of(l, soa_id, ci)
		col := elem_ptr(&l.b, src, low, fsz, 0, types.add_pointer(l.tt, types.U8))
		store(&l.b, field_ptr(&l.b, view, ci * 8, types.add_pointer(l.tt, types.RAWPTR)), as_type(l, col, types.RAWPTR))
	}
	len_off := types.soa_len_offset(l.tt, res_id)
	store(&l.b, field_ptr(&l.b, view, len_off, types.add_pointer(l.tt, types.INT)), n)
	return view
}

// swizzle_from_base addresses lanes of an array-like value.
@(private)
swizzle_from_base :: proc(l: ^Lowerer, e: ^checked.Expr, base: Value_ID) -> Value_ID {
	at := e.args[0].type
	for types.is_distinct(l.tt, at) {
		at = types.elem_of(l.tt, at)
	}
	lane_type := types.elem_of(l.tt, at)
	esize := types.size_of(l.tt, lane_type)
	if esize <= 0 {
		lower_fail(l, "swizzle of a zero-sized lane")
		return INVALID_VALUE
	}
	if len(e.indices) == 1 {
		idx := const_int(&l.b, types.INT, u64(e.indices[0]))
		return elem_ptr(&l.b, base, idx, esize, 0, types.add_pointer(l.tt, e.type))
	}
	tmp := alloca_object(l, e.type)
	for lane, i in e.indices {
		idx := const_int(&l.b, types.INT, u64(lane))
		src := elem_ptr(&l.b, base, idx, esize, 0, types.add_pointer(l.tt, lane_type))
		dst := field_ptr(&l.b, tmp, i * esize, types.add_pointer(l.tt, lane_type))
		blit(&l.b, dst, src, i64(esize))
	}
	return tmp
}

// lower_swizzle_addr lowers the address of a Swizzle lvalue: an #soa element
// field/lane chain goes straight to its column element, anything else to the
// lane inside its array base.
@(private)
lower_swizzle_addr :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if len(e.args) == 0 {
		lower_fail(l, "swizzle without an operand")
		return INVALID_VALUE
	}
	root, total_off := soa_root_index(l, e)
	if root != nil && root.kind == .Index && is_soa_index_expr(l, root) {
		return lower_soa_field_addr(l, e, root, total_off)
	}
	ptr_f: ^checked.Expr = nil
	if root != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root.type)) == .Soa_Pointer {
		ptr_f = root
	} else if root != nil && root.kind == .Deref && root.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root.left.type)) == .Soa_Pointer {
		ptr_f = root.left
	}
	if ptr_f != nil {
		return lower_soa_ptr_field_addr(l, e, ptr_f, total_off)
	}
	operand := e.args[0]
	base: Value_ID
	if types.kind_of(l.tt, operand.type) == .Pointer || !is_lvalue_kind(operand.kind) {
		base = lower_expr(l, operand)
	} else {
		base = lower_addr(l, operand)
	}
	if l.failed {
		return INVALID_VALUE
	}
	return swizzle_from_base(l, e, base)
}

// soa_scatter_range scatters `upto` elements from a spread source into the
// destination columns starting at `dst_start`: column by column from another
// #soa header, or element by element through a temporary for a flat source.
@(private)
soa_scatter_range :: proc(l: ^Lowerer, dst: Soa_Base, dst_start, upto: Value_ID, src: Soa_Base, flat_data: Value_ID, flat_stride: int) {
	i_slot := alloca_raw(&l.b, 8, 8)
	store(&l.b, i_slot, const_int(&l.b, types.INT, 0))
	loop_bb := create_block(&l.b)
	body_bb := create_block(&l.b)
	done_bb := create_block(&l.b)
	br(&l.b, loop_bb)
	switch_block(&l.b, loop_bb)
	l.terminated = false
	i := load(&l.b, i_slot, types.INT)
	more := icmp(&l.b, .Ult, types.BOOL, i, upto)
	cond_br(&l.b, more, body_bb, done_bb)
	switch_block(&l.b, body_bb)
	l.terminated = false
	i = load(&l.b, i_slot, types.INT)
	dst_idx := add(&l.b, types.INT, dst_start, i)
	if src.soa_id != types.INVALID {
		info := types.info_of(l.tt, src.soa_id)
		elem_base := resolve_distinct_type(l.tt, info.elem)
		leaves := types.soa_flatten_fields(l.tt, elem_base)
		defer delete(leaves)
		for leaf, li in leaves {
			fsz := types.size_of(l.tt, leaf.type)
			if fsz == 0 {
				continue
			}
			s_addr := soa_col_elem_addr(l, src, li, i, leaf.type)
			d_addr := soa_col_elem_addr(l, dst, li, dst_idx, leaf.type)
			blit(&l.b, d_addr, s_addr, i64(fsz))
		}
	} else {
		elem_sz := types.size_of(l.tt, types.info_of(l.tt, dst.soa_id).elem)
		tmp := alloca_object(l, types.info_of(l.tt, dst.soa_id).elem)
		byte_off := binary(&l.b, .Mul, types.INT, i, const_int(&l.b, types.INT, u64(flat_stride)))
		src_ptr := add(&l.b, types.RAWPTR, flat_data, byte_off)
		lower_copy_bytes(l, tmp, src_ptr, const_int(&l.b, types.INT, u64(elem_sz)))
		if l.failed {
			return
		}
		soa_elem_scatter(l, dst, dst_idx, tmp)
	}
	if l.failed {
		return
	}
	store(&l.b, i_slot, add(&l.b, types.INT, i, const_int(&l.b, types.INT, 1)))
	br(&l.b, loop_bb)
	switch_block(&l.b, done_bb)
	l.terminated = false
}

// lower_soa_reserve lowers `reserve(&x, n)` on an #soa dynamic array: the
// append growth without elements, reserving at least `n` capacity.
@(private)
lower_soa_reserve :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	if e.left == nil || e.right == nil {
		lower_fail(l, "reserve without a target or capacity")
		return INVALID_VALUE
	}
	req := lower_expr(l, e.right)
	if l.failed {
		return INVALID_VALUE
	}
	req = convert_value(l, req, e.right.type, types.INT)
	if l.failed {
		return INVALID_VALUE
	}
	_, _ = lower_soa_append_impl(l, e, false, req)
	if l.failed {
		return INVALID_VALUE
	}
	return zero_value(l, allocator_error_type(l.tt))
}

// lower_soa_literal builds an #soa array literal: inline columns for the fixed
// kinds, filled leaf by leaf from each element, with the fixed-capacity
// dynamic length set to the written count (the direct emitter's
// emit_soa_literal).
@(private)
lower_soa_literal :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	soa_id := resolve_distinct_type(l.tt, e.type)
	info := types.info_of(l.tt, soa_id)
	if info.soa_kind != 1 && info.soa_kind != 4 {
		lower_fail(l, "literal of an #soa slice or dynamic array")
		return INVALID_VALUE
	}
	data := types.soa_data_current(l.tt, soa_id)
	elem_base := resolve_distinct_type(l.tt, info.elem)
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	hdr := alloca_object(l, soa_id)
	mem_zero(&l.b, hdr, i64(types.size_of(l.tt, soa_id)))
	written := 0
	for oi_sl := 0; oi_sl < len(e.args); oi_sl += 1 {
		i := oi_sl
		if e.arg_order != nil {
			if oi_sl >= len(e.arg_order) {
				break
			}
			i = e.arg_order[oi_sl]
			if i < 0 || i >= len(e.args) {
				continue
			}
		}
		arg := e.args[i]
		if arg == nil {
			continue
		}
		if i + 1 > written { written = i + 1 }
		v := lower_expr(l, arg)
		if l.failed {
			return INVALID_VALUE
		}
		if value_class(l.tt, arg.type) != .Mem {
			lower_fail(l, "#soa literal element from a non-address value")
			return INVALID_VALUE
		}
		for leaf, li in leaves {
			fsz := types.size_of(l.tt, leaf.type)
			if fsz == 0 {
				continue
			}
			col := data.fields[li]
			dst := field_ptr(&l.b, hdr, col.offset + i * fsz, types.add_pointer(l.tt, leaf.type))
			src := field_ptr(&l.b, v, leaf.elem_offset, types.add_pointer(l.tt, leaf.type))
			blit(&l.b, dst, src, i64(fsz))
		}
	}
	if info.soa_kind == 4 {
		len_ptr := field_ptr(&l.b, hdr, types.size_of(l.tt, soa_id) - 8, types.add_pointer(l.tt, types.INT))
		store(&l.b, len_ptr, const_int(&l.b, types.INT, u64(written)))
	}
	return hdr
}

// lower_soa_zip lowers `soa_zip(x = xs, ...)`: an #soa[]T header whose columns
// are the argument slices and whose length is the first argument's (the
// direct emitter's emit_soa_zip).
@(private)
lower_soa_zip :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	soa_id := resolve_distinct_type(l.tt, e.type)
	hdr := alloca_object(l, soa_id)
	mem_zero(&l.b, hdr, i64(types.size_of(l.tt, soa_id)))
	len_ptr := field_ptr(&l.b, hdr, soa_len_offset_of(l.tt, soa_id), types.add_pointer(l.tt, types.INT))
	for arg, i in e.args {
		if arg == nil {
			continue
		}
		v := lower_expr(l, arg)
		if l.failed {
			return INVALID_VALUE
		}
		if value_class(l.tt, arg.type) != .Pair_Int {
			lower_fail(l, "soa_zip argument is not a slice")
			return INVALID_VALUE
		}
		col := e.indices[i] if i < len(e.indices) else i
		store(&l.b, field_ptr(&l.b, hdr, col * 8, types.add_pointer(l.tt, types.RAWPTR)), pair_lo(&l.b, types.RAWPTR, v))
		if i == 0 {
			store(&l.b, len_ptr, pair_hi(&l.b, types.INT, v))
		}
	}
	return hdr
}

// lower_soa_split_view builds the #soa slice header of a `#soa_split` field:
// one pointer per sub-column plus the parent's length (the direct emitter's
// emit_soa_split_view). The view's columns are contiguous in the parent's
// flattened leaf list starting at the first leaf at or after the field.
@(private)
lower_soa_split_view :: proc(l: ^Lowerer, e: ^checked.Expr) -> Value_ID {
	parent_id, _ := soa_type_of(l.tt, e.left.type)
	if parent_id == types.INVALID {
		lower_fail(l, "split view of an unsupported #soa expression")
		return INVALID_VALUE
	}
	parent, ok := soa_base_of(l, e.left)
	if !ok {
		return INVALID_VALUE
	}
	view_id := resolve_distinct_type(l.tt, e.type)
	view_ncols := types.soa_col_count(l.tt, view_id)
	parent_elem := resolve_distinct_type(l.tt, types.info_of(l.tt, parent_id).elem)
	parent_leaves := types.soa_flatten_fields(l.tt, parent_elem)
	defer delete(parent_leaves)
	base_col := 0
	for leaf in parent_leaves {
		if leaf.elem_offset < e.field_offset {
			base_col += 1
		}
	}
	view_sz := view_ncols * 8 + 8
	view := alloca_raw(&l.b, (view_sz + 7) &~ 7, 8)
	for j in 0 ..< view_ncols {
		col := base_col + j
		if col >= types.soa_col_count(l.tt, parent_id) {
			lower_fail(l, "split view past the parent's columns")
			return INVALID_VALUE
		}
		src := soa_col_base(l, parent, col)
		store(&l.b, field_ptr(&l.b, view, j * 8, types.add_pointer(l.tt, types.RAWPTR)), as_type(l, src, types.RAWPTR))
	}
	length := soa_len_value(l, parent)
	store(&l.b, field_ptr(&l.b, view, types.soa_len_offset(l.tt, view_id), types.add_pointer(l.tt, types.INT)), length)
	return view
}

// soa_unzip_slot_from builds result `slot` of `soa_unzip(x)` from the operand's
// header: a slice {column storage, length} for an element field, or the #soa
// slice view over a #soa_split field's columns (the direct emitter's
// emit_soa_unzip buffer slots).
@(private)
soa_unzip_slot_from :: proc(l: ^Lowerer, base: Soa_Base, slot: int, slot_type: types.ID) -> Value_ID {
	rts := types.soa_unzip_result_types(l.tt, base.soa_id)
	defer delete(rts)
	if slot < 0 || slot >= len(rts) {
		lower_failf(l, "soa_unzip result %d out of range", slot)
		return INVALID_VALUE
	}
	column := 0
	for rt, ri in rts {
		rt_base := resolve_distinct_type(l.tt, rt)
		if types.kind_of(l.tt, rt_base) == .Slice {
			if ri == slot {
				data := soa_col_base(l, base, column)
				data = as_type(l, data, types.add_pointer(l.tt, types.elem_of(l.tt, rt_base)))
				length := soa_len_value(l, base)
				return make_pair(&l.b, slot_type, data, length)
			}
			column += 1
			continue
		}
		k := types.soa_col_count(l.tt, rt_base)
		if ri == slot {
			view_id := resolve_distinct_type(l.tt, slot_type)
			view := alloca_object(l, slot_type)
			mem_zero(&l.b, view, i64(types.size_of(l.tt, slot_type)))
			for j in 0 ..< k {
				col := soa_col_base(l, base, column + j)
				store(&l.b, field_ptr(&l.b, view, j * 8, types.add_pointer(l.tt, types.RAWPTR)), as_type(l, col, types.RAWPTR))
			}
			length := soa_len_value(l, base)
			store(&l.b, field_ptr(&l.b, view, soa_len_offset_of(l.tt, view_id), types.add_pointer(l.tt, types.INT)), length)
			return view
		}
		column += k
	}
	lower_failf(l, "soa_unzip result %d out of range", slot)
	return INVALID_VALUE
}

// lower_soa_unzip_slot lowers result `slot` of a `soa_unzip(x)` expression,
// resolving the operand each time (the shared statement paths resolve it
// once instead).
@(private)
lower_soa_unzip_slot :: proc(l: ^Lowerer, e: ^checked.Expr, slot: int, slot_type: types.ID) -> Value_ID {
	if e.left == nil {
		lower_fail(l, "soa_unzip without an operand")
		return INVALID_VALUE
	}
	base, ok := soa_base_of(l, e.left)
	if !ok {
		if !l.failed {
			lower_fail(l, "soa_unzip of an unsupported #soa expression")
		}
		return INVALID_VALUE
	}
	return soa_unzip_slot_from(l, base, slot, slot_type)
}

// lower_soa_multileaf_field_store handles a whole-field assignment whose
// target spans several leaves, addressed through a #soa^ pointer
// (`p.pos = v`) or an #soa index (`s[i].pos = v`): the address path would
// gather the field into a temporary and the write would be lost, so the value
// is scattered leaf by leaf instead (the direct emitter's scatter). Returns
// false when the ordinary address path applies (a single-leaf field); a form
// it does not model reports a clean lowering failure instead of writing the
// wrong place.
@(private)
lower_soa_multileaf_field_store :: proc(l: ^Lowerer, stmt: ^checked.Stmt) -> bool {
	e := stmt.lhs
	root, total_off := soa_root_index(l, e)
	if root == nil {
		return false
	}
	// Resolve the collection and element offset of the path without emitting
	// anything yet: a single-leaf field takes the ordinary address path.
	soa_id := types.INVALID
	if types.kind_of(l.tt, resolve_distinct_type(l.tt, root.type)) == .Soa_Pointer {
		// p.f = v: p is the {header, index} pair.
		soa_id = resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, root.type)).elem)
	} else if root.kind == .Deref && root.left != nil && types.kind_of(l.tt, resolve_distinct_type(l.tt, root.left.type)) == .Soa_Pointer {
		// p^.f = v through the pair as well.
		soa_id = resolve_distinct_type(l.tt, types.info_of(l.tt, resolve_distinct_type(l.tt, root.left.type)).elem)
	} else if is_soa_index_expr(l, root) {
		// s[i].f = v: the element is the i-th one of the #soa value.
		soa_id, _ = soa_type_of(l.tt, root.left.type)
	}
	if soa_id == types.INVALID {
		return false
	}
	elem_base := resolve_distinct_type(l.tt, types.info_of(l.tt, soa_id).elem)
	field_size := types.size_of(l.tt, e.type)
	col, _, direct := soa_leaf_for_offset(l, elem_base, total_off, field_size)
	if col < 0 || direct {
		return false
	}
	if stmt.assign_op != .Set {
		lower_fail(l, "compound assignment to a multi-leaf #soa field")
		return true
	}
	// Address the element first (the bounds check runs where the ordinary
	// address path would run it), then evaluate and scatter the value.
	base, idx, ok := soa_elem_base_of_root(l, root)
	if !ok {
		if !l.failed {
			lower_fail(l, "store through an unsupported #soa expression")
		}
		return true
	}
	soa_bounds_check(l, base, idx)
	val := lower_expr(l, stmt.expr)
	if l.failed {
		return true
	}
	val_addr := val
	if value_class(l.tt, e.type) != .Mem {
		tmp_v := alloca_object(l, e.type)
		store(&l.b, tmp_v, val)
		val_addr = tmp_v
	}
	leaves := types.soa_flatten_fields(l.tt, elem_base)
	defer delete(leaves)
	for leaf, li in leaves {
		fsz := types.size_of(l.tt, leaf.type)
		lo := max(leaf.elem_offset, total_off)
		hi := min(leaf.elem_offset + fsz, total_off + field_size)
		if lo >= hi {
			continue
		}
		dst := soa_col_elem_addr(l, base, li, idx, leaf.type)
		if lo - leaf.elem_offset != 0 {
			dst = field_ptr(&l.b, dst, lo - leaf.elem_offset, types.add_pointer(l.tt, types.U8))
		}
		src := field_ptr(&l.b, val_addr, lo - total_off, types.add_pointer(l.tt, types.U8))
		blit(&l.b, dst, src, i64(hi - lo))
	}
	return true
}
