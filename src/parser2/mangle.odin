// Nested-declaration mangling for parser2 lowering.
//
// Declarations inside a procedure body are hoisted to file scope and renamed;
// references to them are rewritten in place. The rename has to reproduce
// Odin's block scoping on the ast tree (including the quirks the historical
// per-declaration implementation had), so the work is expressed as a rename
// plan resolved by a single walk: a body with K nested scopes used to be
// walked once per renamed declaration, O(K^2) times, while one walk carries
// the active renames and the shadow state. The mangled names and their
// assignment order are unchanged.
//
// Exact semantics and the equivalence argument: docs/parser2_mangle_semantics.md.
package parser2

import "../ast"
import "core:slice"

// Scope / list keys the walk uses when there is nothing to activate.
M_NO_SCOPE :: max(uintptr)
M_NO_LIST :: max(uintptr)

// M_Entry is one rename (orig -> mangled) with the priority of the rewrite
// that produced it: smaller priority was applied earlier by the original
// algorithm, and since a renamed name never matches another rename's source,
// the smallest-priority applicable entry is the one that wins.
M_Entry :: struct {
	orig:      string,
	mangled:   string,
	prio:      int,
	// Activation sequence number of the rename, and the statement list it is
	// rooted at (M_NO_LIST for statement-rooted renames). A shadow token only
	// applies to a rename activated before it and not pushed in the rename's
	// own root list (a walk starting at a list ignores that list's decls).
	act:       u64,
	root_list: uintptr,
}

M_Stack_Node :: struct {
	entry:     int,
	prev:      int,
	min_entry: int,
}

M_Token :: struct {
	name: string,
	seq:  u64,
	list: uintptr,
}

// M_Track is the per-name rename stack plus the shadow-token stack of one
// walk. The name index is a small open-addressed table (all names of the
// region are known up front, so it never grows or deletes: a scope exit just
// moves the name's top back).
M_Track :: struct {
	entries: []M_Entry,
	stack:   [dynamic]M_Stack_Node,
	tokens:  [dynamic]M_Token,
	hashes:  []u64,
	keys:    []string,
	tops:    []int,
	mask:    int,
	// Signature prefilter: bit (len, first byte) of every name in the region,
	// so an unrelated identifier is rejected without hashing it.
	bloom:   u64,
	seq:     u64,
}

m_track_destroy :: proc(t: ^M_Track) {
	delete(t.stack)
	delete(t.tokens)
	delete(t.hashes)
	delete(t.keys)
	delete(t.tops)
}

m_name_sig :: #force_inline proc(name: string) -> u64 {
	if len(name) == 0 {
		return 0
	}
	return 1 << ((u64(len(name)) * 31 + u64(name[0])) & 63)
}

m_name_hash :: #force_inline proc(name: string) -> u64 {
	h := u64(0xcbf29ce484222325)
	for c in name {
		h = (h ~ u64(c)) * 0x100000001b3
	}
	return h
}

// m_track_init_index builds the name table from every rename of the region.
m_track_init_index :: proc(t: ^M_Track) {
	cap := 8
	for cap < 2 * len(t.entries) + 1 {
		cap *= 2
	}
	t.hashes = make([]u64, cap)
	t.keys = make([]string, cap)
	t.tops = make([]int, cap)
	t.mask = cap - 1
	for i in 0 ..< len(t.tops) {
		t.tops[i] = -1
	}
	for e in t.entries {
		t.bloom |= m_name_sig(e.orig)
		slot := m_name_slot(t, e.orig)
		if t.keys[slot] == "" {
			t.keys[slot] = e.orig
			t.hashes[slot] = m_name_hash(e.orig)
		}
	}
}

m_name_slot :: #force_inline proc(t: ^M_Track, name: string) -> int {
	h := m_name_hash(name)
	i := int(h) & t.mask
	for {
		if t.tops[i] < 0 && t.keys[i] == "" || t.hashes[i] == h && t.keys[i] == name {
			return i
		}
		i = (i + 1) & t.mask
	}
}

// m_name_top is the active rename stack node for `name`, or -1.
m_name_top :: #force_inline proc(t: ^M_Track, name: string) -> int {
	if t.bloom & m_name_sig(name) == 0 {
		return -1
	}
	return t.tops[m_name_slot(t, name)]
}

m_track_push :: proc(t: ^M_Track, entry: int) {
	e := t.entries[entry]
	n := M_Stack_Node{entry = entry, prev = -1, min_entry = entry}
	if top := m_name_top(t, e.orig); top >= 0 {
		n.prev = top
		pm := t.stack[top].min_entry
		if t.entries[pm].prio < e.prio {
			n.min_entry = pm
		}
	}
	// Activation point: shadow tokens already pushed are older than the
	// walk this rename starts.
	t.entries[entry].act = t.seq
	append(&t.stack, n)
	t.tops[m_name_slot(t, e.orig)] = len(t.stack) - 1
}

m_track_pop :: proc(t: ^M_Track, entry: int) {
	e := t.entries[entry]
	slot := m_name_slot(t, e.orig)
	top := t.tops[slot]
	if top < 0 {
		return
	}
	t.tops[slot] = t.stack[top].prev
}

// m_token_push records that `name` is shadowed from here on in the current
// list.
m_token_push :: proc(t: ^M_Track, name: string, list: uintptr) {
	t.seq += 1
	append(&t.tokens, M_Token{name = name, seq = t.seq, list = list})
}

// m_token_top is the newest active token for `name`, if any. The token stack
// is shallow (a token is only pushed for a name an active rename could shadow),
// so a backward scan beats a per-name map.
m_token_top :: proc(tokens: []M_Token, name: string) -> int {
	for i := len(tokens) - 1; i >= 0; i -= 1 {
		if tokens[i].name == name {
			return i
		}
	}
	return -1
}

// m_name_live reports whether a token for `name` could shadow any rename of
// the walk: in a scoped region only an already-active rename counts (a later
// activation starts after the token and ignores it); in a procedure region
// every rename is active from the start.
m_name_live :: #force_inline proc(c: ^M_Ctx, name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	if c.sorted != nil {
		if c.sorted_bloom & m_name_sig(name) == 0 {
			return false
		}
		for e in c.sorted {
			if e.orig == name {
				return true
			}
		}
		return false
	}
	return m_name_top(c.track, name) >= 0
}

m_token_push_if_live :: proc(c: ^M_Ctx, name: string, list: uintptr) {
	if !m_name_live(c, name) {
		return
	}
	m_token_push(c.track, name, list)
}

m_tokens_pop_to :: proc(t: ^M_Track, n: int) {
	for len(t.tokens) > n {
		pop(&t.tokens)
	}
}

// M_Ctx is one region walk: the track it resolves against, how (innermost or
// smallest priority), and - for the procedure body - the scope tables and
// declaration regions.
M_Ctx :: struct {
	h:       ^Helper,
	track:   ^M_Track,
	use_min: bool,
	extra:   []M_Entry,
	bw:      ^M_Body_Walk,
	// Procedure-region renames (no scope stack): a flat list scanned for the
	// smallest-priority match, plus the signature prefilter of its names.
	sorted:       []M_Entry,
	sorted_bloom: u64,
}

// M_Ptr_Table is a small open-addressed pointer -> range table used for scope
// activation (no per-scope allocation: ranges index one flat entry array).
M_Ptr_Table :: struct {
	keys: []uintptr,
	vals: []M_Scope_Val,
	mask: uintptr,
}

M_Scope_Val :: struct {
	start: int,
	count: int,
}

M_Scope_Pair :: struct {
	key:   uintptr,
	entry: int,
}

m_scope_pair_less :: proc(a, b: M_Scope_Pair) -> bool {
	return a.key < b.key
}

m_ptr_table_destroy :: proc(t: ^M_Ptr_Table) {
	delete(t.keys)
	delete(t.vals)
}

m_ptr_table_slot :: #force_inline proc(t: ^M_Ptr_Table, k: uintptr) -> int {
	i := int(((k >> 4) * 0x9E3779B97F4A7C15) >> 32) & int(t.mask)
	for t.keys[i] != 0 && t.keys[i] != k {
		i = (i + 1) & int(t.mask)
	}
	return i
}

// m_scopes_build sorts the (scope, entry) pairs and fills the lookup table and
// the flat entry array (entries of one scope stay in recording order). Scope
// key 0 (the procedure body itself) is not in the table - 0 marks empty slots -
// it is the leading range of the flat array, returned as root_count.
m_scopes_build :: proc(pairs: []M_Scope_Pair) -> (table: M_Ptr_Table, flat: []int, root_count: int) {
	if len(pairs) == 0 {
		return
	}
	slice.sort_by(pairs, m_scope_pair_less)
	cap := 8
	for cap < 2 * len(pairs) {
		cap *= 2
	}
	table.keys = make([]uintptr, cap)
	table.vals = make([]M_Scope_Val, cap)
	table.mask = uintptr(cap - 1)
	flat = make([]int, len(pairs))
	n := 0
	for i := 0; i < len(pairs); {
		j := i
		start := n
		for j < len(pairs) && pairs[j].key == pairs[i].key {
			flat[n] = pairs[j].entry
			n += 1
			j += 1
		}
		if pairs[i].key == 0 {
			root_count = j - i
		} else {
			slot := m_ptr_table_slot(&table, pairs[i].key)
			table.keys[slot] = pairs[i].key
			table.vals[slot] = M_Scope_Val{start = start, count = j - i}
		}
		i = j
	}
	return
}

m_ptr_table_get :: #force_inline proc(t: ^M_Ptr_Table, k: uintptr) -> (M_Scope_Val, bool) {
	if len(t.keys) == 0 {
		return {}, false
	}
	i := m_ptr_table_slot(t, k)
	if t.keys[i] == 0 {
		return {}, false
	}
	return t.vals[i], true
}

// m_scope_for is the entry range of one scope (key 0: the procedure body).
m_scope_for :: #force_inline proc(table: ^M_Ptr_Table, entries: []int, root_count: int, key: uintptr) -> []int {
	if key == 0 {
		return entries[:root_count]
	}
	if val, ok := m_ptr_table_get(table, key); ok {
		return entries[val.start:val.start + val.count]
	}
	return nil
}

M_Body_Walk :: struct {
	body_track: ^M_Track,
	decl_track: ^M_Track,
	scope_body_table: M_Ptr_Table,
	scope_body_entries: []int,
	scope_decl_table: M_Ptr_Table,
	scope_decl_entries: []int,
	scope_body_root: int,
	scope_decl_root: int,
	// Extra renames of one nested const's own expression (rule D), applied
	// only to that declaration's region.
	const_extra: [][dynamic]M_Entry,
}

m_resolve :: #force_inline proc(c: ^M_Ctx, name: string) -> (string, bool) {
	t := c.track
	best: M_Entry
	has := false
	if c.sorted != nil {
		// Few occurrences per procedure region: a linear scan for the
		// smallest-priority matching rename wins over sorting the list.
		for e in c.sorted {
			if e.orig == name && (!has || e.prio < best.prio) {
				best = e
				has = true
			}
		}
	} else if top := m_name_top(t, name); top >= 0 {
		n := t.stack[top]
		ei := n.entry
		if c.use_min {
			ei = n.min_entry
		}
		best = t.entries[ei]
		has = true
	}
	for e in c.extra {
		if e.orig == name && (!has || e.prio < best.prio) {
			best = e
			has = true
		}
	}
	if !has {
		return "", false
	}
	if ti := m_token_top(t.tokens[:], name); ti >= 0 {
		tk := t.tokens[ti]
		if tk.seq > best.act && tk.list != best.root_list {
			return "", false
		}
	}
	return best.mangled, true
}

m_rename :: #force_inline proc(name: ^string, c: ^M_Ctx) {
	if len(name^) == 0 {
		return
	}
	if to, ok := m_resolve(c, name^); ok {
		name^ = to
	}
}

// ---- expression / type walks: the exact field coverage of
// rewrite_expr_ref_name and rewrite_type_ref_name ----

m_walk_expr :: proc(c: ^M_Ctx, e: ^ast.Expr) {
	if e == nil {
		return
	}
	#partial switch e.kind {
	case .Ident:
		m_rename(&e.name, c)
		m_walk_type(c, e.type_expr)
		return
	case .Int_Literal, .Float_Literal, .Char_Literal, .Bool_Literal, .Nil_Literal,
	     .String_Literal, .Imaginary_Literal, .Implicit_Selector,
	     .Caller_Location, .Uninitialized:
		m_walk_type(c, e.type_expr)
		return
	case .Unary, .Address_Of, .Deref, .Or_Return, .Or_Break, .Or_Continue, .Spread, .Field:
		m_walk_expr(c, e.left)
		m_walk_type(c, e.type_expr)
		return
	case .Cast, .Type_Assert:
		m_walk_expr(c, e.left)
		m_walk_type(c, e.type_expr)
		return
	case .Binary, .Or_Else, .Range_Expr:
		m_walk_expr(c, e.left)
		m_walk_expr(c, e.right)
		m_walk_type(c, e.type_expr)
		return
	case .Ternary:
		m_walk_expr(c, e.left)
		m_walk_expr(c, e.right)
		m_walk_expr(c, e.low)
		m_walk_type(c, e.type_expr)
		return
	case .Slice_Expr:
		m_walk_expr(c, e.left)
		m_walk_expr(c, e.low)
		m_walk_expr(c, e.high)
		m_walk_type(c, e.type_expr)
		return
	}
	if e.kind == .Call || e.kind == .Struct_Literal {
		m_rename(&e.name, c)
	}
	m_walk_expr(c, e.left)
	m_walk_expr(c, e.right)
	m_walk_expr(c, e.low)
	m_walk_expr(c, e.high)
	for a in e.args {
		m_walk_expr(c, a)
	}
	for a in e.key_exprs {
		m_walk_expr(c, a)
	}
	m_walk_type(c, e.type_expr)
}

m_walk_type :: proc(c: ^M_Ctx, te: ^ast.Type_Expr) {
	if te == nil {
		return
	}
	if te.kind == .Named {
		if te.pkg == "" {
			m_rename(&te.name, c)
		}
		m_rename(&te.array_len_name, c)
		m_rename(&te.bitset_underlying, c)
		for ta in te.type_args {
			m_walk_type(c, ta)
		}
		return
	}
	if te.kind == .Pointer || te.kind == .Slice || te.kind == .Multi_Pointer {
		m_walk_type(c, te.elem)
		return
	}
	m_rename(&te.array_len_name, c)
	m_rename(&te.bitset_underlying, c)
	m_walk_type(c, te.elem)
	m_walk_type(c, te.key_elem)
	m_walk_type(c, te.array_index_type)
	m_walk_expr(c, te.bitset_lower_expr)
	m_walk_expr(c, te.bitset_upper_expr)
	for ta in te.type_args {
		m_walk_type(c, ta)
	}
	for &pr in te.proc_params {
		m_walk_type(c, pr.type_expr)
	}
	for &pr in te.proc_returns {
		m_walk_type(c, pr.type_expr)
	}
	for &fld in te.anon_fields {
		m_walk_type(c, fld.type_expr)
	}
	for tv in te.anon_variants {
		m_walk_type(c, tv)
	}
	m_walk_expr(c, te.array_len_expr)
	m_walk_expr(c, te.const_expr)
}

// m_decl_region walks one hoisted declaration's expressions with the renames
// visible at its marker plus its own expression's extra renames.
m_decl_region :: proc(c: ^M_Ctx, kind: u8, idx: int) {
	bw := c.bw
	saved_track := c.track
	saved_min := c.use_min
	saved_extra := c.extra
	c.track = bw.decl_track
	c.use_min = true
	if kind == 1 && idx < len(bw.const_extra) {
		c.extra = bw.const_extra[idx][:]
	}
	defer {
		c.track = saved_track
		c.use_min = saved_min
		c.extra = saved_extra
	}
	h := c.h
	switch kind {
	case 1:
		m_walk_type(c, h.nested_consts[idx].type_expr)
		m_walk_expr(c, h.nested_consts[idx].expr)
	case 2:
		for &fld in h.nested_structs[idx].fields {
			m_walk_type(c, fld.type_expr)
		}
	case 3:
		m_walk_type(c, h.nested_enums[idx].underlying)
		for &ef in h.nested_enums[idx].fields {
			m_walk_expr(c, ef.value)
		}
	case 4:
		for tv in h.nested_unions[idx].variants {
			m_walk_type(c, tv)
		}
	case 5:
		m_walk_type(c, h.nested_distincts[idx].underlying)
	case 6:
		m_walk_type(c, h.nested_bit_sets[idx].type_expr)
	case 7:
		m_walk_type(c, h.nested_simd_types[idx].type_expr)
	}
}

// m_walk_list walks a statement list. decl_scope/body_scope are the scope keys
// whose renames activate for this list (M_NO_SCOPE: none), shadow_names and
// shadow_one are names that shadow the list from its start (`for` values,
// `switch` tag).
m_walk_list :: proc(c: ^M_Ctx, stmts: []^ast.Stmt, list_id: uintptr, decl_scope: uintptr, body_scope: uintptr, shadow_names: []string, shadow_one: string) {
	bw := c.bw
	t := c.track
	decl_evs: []int
	body_evs: []int
	if bw != nil {
		if decl_scope != M_NO_SCOPE {
			decl_evs = m_scope_for(&bw.scope_decl_table, bw.scope_decl_entries, bw.scope_decl_root, decl_scope)
			for ei in decl_evs {
				m_track_push(bw.decl_track, ei)
			}
		}
		if body_scope != M_NO_SCOPE {
			body_evs = m_scope_for(&bw.scope_body_table, bw.scope_body_entries, bw.scope_body_root, body_scope)
			for ei in body_evs {
				m_track_push(bw.body_track, ei)
			}
		}
	}
	tok_mark := len(t.tokens)
	for name in shadow_names {
		m_token_push_if_live(c, name, list_id)
	}
	m_token_push_if_live(c, shadow_one, list_id)
	for bs in stmts {
		if bs == nil {
			continue
		}
		m_walk_stmt(c, bs)
		if bs.kind == .Var_Decl {
			m_token_push_if_live(c, bs.name, list_id)
			for n in bs.names {
				m_token_push_if_live(c, n, list_id)
			}
		}
	}
	m_tokens_pop_to(t, tok_mark)
	if bw != nil {
		for i := len(body_evs) - 1; i >= 0; i -= 1 {
			m_track_pop(bw.body_track, body_evs[i])
		}
		for i := len(decl_evs) - 1; i >= 0; i -= 1 {
			m_track_pop(bw.decl_track, decl_evs[i])
		}
	}
}

// m_walk_stmt mirrors rewrite_stmt_ref_name's field coverage; in the body
// region it also activates statement-scoped renames and processes markers.
m_walk_stmt :: proc(c: ^M_Ctx, stmt: ^ast.Stmt) {
	if stmt == nil {
		return
	}
	bw := c.bw
	body_evs: []int
	if bw != nil {
		body_evs = m_scope_for(&bw.scope_body_table, bw.scope_body_entries, bw.scope_body_root, uintptr(rawptr(stmt)))
		for ei in body_evs {
			m_track_push(bw.body_track, ei)
		}
		if stmt.nested_kind != 0 {
			for k in 0 ..< stmt.nested_count {
				m_decl_region(c, stmt.nested_kind, stmt.nested_idx + k)
			}
		}
	}
	#partial switch stmt.kind {
	case .Break, .Continue, .Fallthrough:
	case .Expr:
		m_walk_expr(c, stmt.expr)
	case .Return:
		m_walk_expr(c, stmt.expr)
		for ee in stmt.exprs {
			m_walk_expr(c, ee)
		}
	case .Var_Decl:
		m_walk_type(c, stmt.type_expr)
		m_walk_expr(c, stmt.expr)
		for ee in stmt.exprs {
			m_walk_expr(c, ee)
		}
	case .Assign:
		m_walk_expr(c, stmt.lhs)
		for le in stmt.lhs_list {
			m_walk_expr(c, le)
		}
		m_walk_expr(c, stmt.expr)
		for ee in stmt.exprs {
			m_walk_expr(c, ee)
		}
	case .Using:
		m_walk_expr(c, stmt.expr)
	case .Defer, .Block:
		m_walk_list(c, stmt.body, uintptr(rawptr(stmt)), uintptr(rawptr(stmt)), M_NO_SCOPE, nil, "")
	case .If:
		m_walk_expr(c, stmt.cond)
		m_walk_stmt(c, stmt.init)
		m_walk_stmt(c, stmt.post)
		m_walk_list(c, stmt.body, uintptr(rawptr(stmt)), uintptr(rawptr(stmt)), M_NO_SCOPE, nil, "")
		m_walk_list(c, stmt.else_body, uintptr(rawptr(stmt)), uintptr(rawptr(stmt)), M_NO_SCOPE, nil, "")
	case:
		m_walk_type(c, stmt.type_expr)
		m_walk_expr(c, stmt.lhs)
		for le in stmt.lhs_list {
			m_walk_expr(c, le)
		}
		m_walk_expr(c, stmt.expr)
		for ee in stmt.exprs {
			m_walk_expr(c, ee)
		}
		for arg in stmt.unroll_args {
			m_walk_expr(c, arg.expr)
		}
		m_walk_expr(c, stmt.cond)
		m_walk_stmt(c, stmt.init)
		m_walk_stmt(c, stmt.post)
		decl_key := uintptr(rawptr(stmt))
		if stmt.kind == .When {
			// A `when` branch does not open a scope: its declarations belong
			// to the enclosing one.
			decl_key = M_NO_SCOPE
		}
		shadow_names: []string
		if stmt.kind == .For_Iter {
			shadow_names = stmt.names
		}
		m_walk_list(c, stmt.body, uintptr(rawptr(stmt)), decl_key, M_NO_SCOPE, shadow_names, stmt.switch_var)
		m_walk_list(c, stmt.else_body, uintptr(rawptr(stmt)), decl_key, M_NO_SCOPE, shadow_names, stmt.switch_var)
		for ci in 0 ..< len(stmt.cases) {
			for v in stmt.cases[ci].values {
				m_walk_expr(c, v)
			}
			case_key := uintptr(rawptr(&stmt.cases[ci]))
			m_walk_list(c, stmt.cases[ci].body, case_key, case_key, case_key, shadow_names, stmt.switch_var)
		}
	}
	if bw != nil {
		for i := len(body_evs) - 1; i >= 0; i -= 1 {
			m_track_pop(bw.body_track, body_evs[i])
		}
	}
}

M_Proc_Entry :: struct {
	orig:    string,
	mangled: string,
	prio:    int,
}

// M_Proc_Scratch holds one procedure region's renames, reused across
// procedures so the region walks do not allocate per procedure.
M_Proc_Scratch :: struct {
	sig:     [dynamic]M_Proc_Entry,
	body:    [dynamic]M_Proc_Entry,
	dflt:    [dynamic]M_Proc_Entry,
	entries: [dynamic]M_Entry,
}

m_proc_scratch_destroy :: proc(sc: ^M_Proc_Scratch) {
	delete(sc.sig)
	delete(sc.body)
	delete(sc.dflt)
	delete(sc.entries)
}

m_proc_add :: proc(list: ^[dynamic]M_Proc_Entry, orig, mangled: string, prio: int) {
	if orig == "" {
		return
	}
	append(list, M_Proc_Entry{orig = orig, mangled = mangled, prio = prio})
}

m_proc_bloom :: proc(list: []M_Proc_Entry) -> u64 {
	b: u64
	for e in list {
		b |= m_name_sig(e.orig)
	}
	return b
}

// m_proc_walk applies one nested procedure's consolidated renames: signature
// (rules C3/C4), body (C3/C4 plus the sibling-call renames F) and parameter
// default expressions (F only).
m_proc_walk :: proc(p: ^Helper, ni: int, sc: ^M_Proc_Scratch, track: ^M_Track) {
	np := &p.nested_procs[ni]
	to_entries :: proc(src: []M_Proc_Entry, dst: ^[dynamic]M_Entry) {
		clear(dst)
		for e in src {
			append(dst, M_Entry{orig = e.orig, mangled = e.mangled, prio = e.prio, root_list = M_NO_LIST})
		}
	}

	if len(sc.sig) > 0 {
		to_entries(sc.sig[:], &sc.entries)
		clear(&track.tokens)
		ctx := M_Ctx{h = p, track = track, sorted = sc.entries[:], sorted_bloom = m_proc_bloom(sc.sig[:])}
		for &pr in np.params {
			m_walk_type(&ctx, pr.type_expr)
		}
		for &pr in np.returns {
			m_walk_type(&ctx, pr.type_expr)
		}
		m_walk_type(&ctx, np.return_type)
	}

	if len(sc.body) > 0 {
		to_entries(sc.body[:], &sc.entries)
		clear(&track.tokens)
		ctx := M_Ctx{h = p, track = track, sorted = sc.entries[:], sorted_bloom = m_proc_bloom(sc.body[:])}
		// A parameter with the same name shadows the rename for the body.
		for e in sc.entries {
			for prm in np.params {
				if prm.name == e.orig {
					m_token_push(track, e.orig, 0)
					break
				}
			}
		}
		m_walk_list(&ctx, np.body, uintptr(rawptr(np)), M_NO_SCOPE, M_NO_SCOPE, nil, "")
	}

	if len(sc.dflt) > 0 {
		to_entries(sc.dflt[:], &sc.entries)
		clear(&track.tokens)
		ctx := M_Ctx{h = p, track = track, sorted = sc.entries[:], sorted_bloom = m_proc_bloom(sc.dflt[:])}
		for &pr in np.params {
			if pr.default_expr != nil {
				m_walk_expr(&ctx, pr.default_expr)
			}
		}
	}
}

mangle_nested_decls :: proc(p: ^Helper, body: []^ast.Stmt, snap_consts, snap_structs, snap_enums, snap_unions, snap_distincts, snap_bit_sets, snap_simds, snap_procs, snap_groups: int) {
	// Nothing to mangle (and no nested-proc aliases to hoist) when parsing the
	// body introduced no nested declarations at all: skip the whole walk.
	if len(p.nested_consts) == snap_consts &&
	   len(p.nested_structs) == snap_structs &&
	   len(p.nested_enums) == snap_enums &&
	   len(p.nested_unions) == snap_unions &&
	   len(p.nested_distincts) == snap_distincts &&
	   len(p.nested_bit_sets) == snap_bit_sets &&
	   len(p.nested_simd_types) == snap_simds &&
	   len(p.nested_procs) == snap_procs &&
	   len(p.nested_groups) == snap_groups {
		return
	}

	// ---- marker collection (same walk as the original) ----
	Scope_Info :: struct {
		key:   uintptr,
		stmt:  ^ast.Stmt,
		stmts: []^ast.Stmt,
	}
	Marker :: struct {
		kind:        u8,
		idx:         int,
		scope_key:   uintptr,
		scope_stmt:  ^ast.Stmt,
		scope_stmts: []^ast.Stmt,
		depth:       int,
		anc_off:     int,
		anc_len:     int,
	}
	markers := make([dynamic]Marker, 0, 8)
	defer delete(markers)
	anc_pool := make([dynamic]uintptr, 0, 64)
	defer delete(anc_pool)
	ancestors := make([dynamic]uintptr, 0, 16)
	defer delete(ancestors)
	collect_stmts :: proc(p2: ^Helper, stmts: []^ast.Stmt, scope: Scope_Info, depth: int, ancestors: ^[dynamic]uintptr, markers: ^[dynamic]Marker, anc_pool: ^[dynamic]uintptr) {
		for stmt in stmts {
			if stmt.nested_kind != 0 {
				for k in 0 ..< stmt.nested_count {
					anc_off := len(anc_pool^)
					append(anc_pool, ..ancestors[:])
					append(markers, Marker{kind = stmt.nested_kind, idx = stmt.nested_idx + k, scope_key = scope.key, scope_stmt = scope.stmt, scope_stmts = scope.stmts, depth = depth, anc_off = anc_off, anc_len = len(ancestors^)})
				}
			}
			collect_stmt(p2, stmt, scope, depth, ancestors, markers, anc_pool)
		}
	}
	collect_stmt :: proc(p2: ^Helper, stmt: ^ast.Stmt, scope: Scope_Info, depth: int, ancestors: ^[dynamic]uintptr, markers: ^[dynamic]Marker, anc_pool: ^[dynamic]uintptr) {
		if stmt == nil { return }
		if stmt.kind == .When {
			collect_stmts(p2, stmt.body, scope, depth, ancestors, markers, anc_pool)
			collect_stmts(p2, stmt.else_body, scope, depth, ancestors, markers, anc_pool)
			if stmt.init != nil { collect_stmt(p2, stmt.init, scope, depth, ancestors, markers, anc_pool) }
			if stmt.post != nil { collect_stmt(p2, stmt.post, scope, depth, ancestors, markers, anc_pool) }
			return
		}
		append(ancestors, uintptr(rawptr(stmt)))
		collect_stmts(p2, stmt.body, Scope_Info{key = uintptr(rawptr(stmt)), stmt = stmt}, depth + 1, ancestors, markers, anc_pool)
		collect_stmts(p2, stmt.else_body, Scope_Info{key = uintptr(rawptr(stmt)), stmt = stmt}, depth + 1, ancestors, markers, anc_pool)
		for ci in 0 ..< len(stmt.cases) {
			case_key := uintptr(rawptr(&stmt.cases[ci]))
			append(ancestors, case_key)
			collect_stmts(p2, stmt.cases[ci].body, Scope_Info{key = case_key, stmts = stmt.cases[ci].body}, depth + 1, ancestors, markers, anc_pool)
			pop(ancestors)
		}
		pop(ancestors)
		if stmt.init != nil { collect_stmt(p2, stmt.init, scope, depth, ancestors, markers, anc_pool) }
		if stmt.post != nil { collect_stmt(p2, stmt.post, scope, depth, ancestors, markers, anc_pool) }
	}
	collect_stmts(p, body, Scope_Info{}, 0, &ancestors, &markers, &anc_pool)
	// Process deepest/latest markers first so inner-scope renames win their subtree.
	for i in 0 ..< len(markers) {
		for j in i + 1 ..< len(markers) {
			if markers[j].depth > markers[i].depth {
				tmp_m := markers[i]
				markers[i] = markers[j]
				markers[j] = tmp_m
			}
		}
	}
	decl_name_of :: proc(p2: ^Helper, kind: u8, idx: int) -> string {
		switch kind {
		case 1: return p2.nested_consts[idx].name
		case 2: return p2.nested_structs[idx].name
		case 3: return p2.nested_enums[idx].name
		case 4: return p2.nested_unions[idx].name
		case 5: return p2.nested_distincts[idx].name
		case 6: return p2.nested_bit_sets[idx].name
		case 7: return p2.nested_simd_types[idx].name
		case 8: return p2.nested_groups[idx].name
		}
		return ""
	}
	set_decl_name :: proc(p2: ^Helper, kind: u8, idx: int, name: string) {
		switch kind {
		case 1: p2.nested_consts[idx].name = name
		case 2: p2.nested_structs[idx].name = name
		case 3: p2.nested_enums[idx].name = name
		case 4: p2.nested_unions[idx].name = name
		case 5: p2.nested_distincts[idx].name = name
		case 6: p2.nested_bit_sets[idx].name = name
		case 7: p2.nested_simd_types[idx].name = name
		case 8: p2.nested_groups[idx].name = name
		}
	}

	// ---- alias collection (same walk as the original) ----
	Proc_Scope_Entry :: struct {
		proc_idx:  int,
		orig:      string,
		mangled:   string,
		scope_key: uintptr,
		anc:       []uintptr,
	}
	proc_scopes := make([dynamic]Proc_Scope_Entry, 0, 8)
	defer {
		for pse_free in proc_scopes {
			delete(pse_free.anc)
		}
		delete(proc_scopes)
	}
	alias_ancestors := make([dynamic]uintptr, 0, 16)
	defer delete(alias_ancestors)
	alias_collect_stmts :: proc(p2: ^Helper, stmts: []^ast.Stmt, scope_key: uintptr, ancestors: ^[dynamic]uintptr, entries: ^[dynamic]Proc_Scope_Entry, snap_procs_a: int) {
		for stmt in stmts {
			if stmt != nil && stmt.kind == .Var_Decl && stmt.expr != nil && stmt.expr.kind == .Ident && len(stmt.expr.name) > 15 && stmt.expr.name[:15] == "__odinc_nested_" {
				for ni_a in snap_procs_a ..< len(p2.nested_procs) {
					if p2.nested_procs[ni_a].name == stmt.expr.name {
						anc_copy := make([]uintptr, len(ancestors^))
						copy(anc_copy, ancestors^[:])
						append(entries, Proc_Scope_Entry{proc_idx = ni_a, orig = stmt.name, mangled = stmt.expr.name, scope_key = scope_key, anc = anc_copy})
						break
					}
				}
			}
			alias_collect_stmt(p2, stmt, scope_key, ancestors, entries, snap_procs_a)
		}
	}
	alias_collect_stmt :: proc(p2: ^Helper, stmt: ^ast.Stmt, scope_key: uintptr, ancestors: ^[dynamic]uintptr, entries: ^[dynamic]Proc_Scope_Entry, snap_procs_a: int) {
		if stmt == nil { return }
		if stmt.kind == .When {
			alias_collect_stmts(p2, stmt.body, scope_key, ancestors, entries, snap_procs_a)
			alias_collect_stmts(p2, stmt.else_body, scope_key, ancestors, entries, snap_procs_a)
			if stmt.init != nil { alias_collect_stmt(p2, stmt.init, scope_key, ancestors, entries, snap_procs_a) }
			if stmt.post != nil { alias_collect_stmt(p2, stmt.post, scope_key, ancestors, entries, snap_procs_a) }
			return
		}
		append(ancestors, uintptr(rawptr(stmt)))
		alias_collect_stmts(p2, stmt.body, uintptr(rawptr(stmt)), ancestors, entries, snap_procs_a)
		alias_collect_stmts(p2, stmt.else_body, uintptr(rawptr(stmt)), ancestors, entries, snap_procs_a)
		for ci_a in 0 ..< len(stmt.cases) {
			case_key_a := uintptr(rawptr(&stmt.cases[ci_a]))
			append(ancestors, case_key_a)
			alias_collect_stmts(p2, stmt.cases[ci_a].body, case_key_a, ancestors, entries, snap_procs_a)
			pop(ancestors)
		}
		pop(ancestors)
		if stmt.init != nil { alias_collect_stmt(p2, stmt.init, scope_key, ancestors, entries, snap_procs_a) }
		if stmt.post != nil { alias_collect_stmt(p2, stmt.post, scope_key, ancestors, entries, snap_procs_a) }
	}
	alias_collect_stmts(p, body, 0, &alias_ancestors, &proc_scopes, snap_procs)
	np_has_scope := make([]bool, len(p.nested_procs))
	defer delete(np_has_scope)
	for pse_seen in proc_scopes {
		np_has_scope[pse_seen.proc_idx] = true
	}

	// ---- rename events ----
	// Body references (C1): one event per freshly renamed declaration.
	body_ev := make([dynamic]M_Entry, 0, 16)
	defer delete(body_ev)
	body_scope_pairs := make([dynamic]M_Scope_Pair, 0, 16)
	defer delete(body_scope_pairs)
	// Declaration-expression references (C2, and D for a const's own
	// expression): one event per rename, activated in the renamer's scope.
	decl_ev := make([dynamic]M_Entry, 0, 16)
	defer delete(decl_ev)
	decl_scope_pairs := make([dynamic]M_Scope_Pair, 0, 16)
	defer delete(decl_scope_pairs)
	const_extra := make([][dynamic]M_Entry, len(p.nested_consts))
	defer {
		for &ce in const_extra {
			delete(ce)
		}
		delete(const_extra)
	}
	m_scope_add :: proc(m: ^[dynamic]M_Scope_Pair, key: uintptr, idx: int) {
		append(m, M_Scope_Pair{key = key, entry = idx})
	}

	Processed_Entry :: struct {
		scope_key: uintptr,
		orig:      string,
		mangled:   string,
	}
	processed := make([dynamic]Processed_Entry, 0, 8)
	defer delete(processed)

	for mi in 0 ..< len(markers) {
		mk := markers[mi]
		orig := decl_name_of(p, mk.kind, mk.idx)
		reuse_mangled := ""
		// Procedure groups are always renamed: bodies from different
		// procedures of one file share the file-level group table, so an
		// unrenamed group would merge with every same-named group.
		if mk.kind != 8 {
			for pe in processed {
				if pe.scope_key == mk.scope_key && pe.orig == orig {
					reuse_mangled = pe.mangled
					break
				}
			}
		}
		mangled := reuse_mangled
		if mangled == "" {
			p.nested_counter += 1
			mangled = nested_mangled_name(orig, p.nested_counter)
			set_decl_name(p, mk.kind, mk.idx, mangled)
			append_fast(&processed, Processed_Entry{scope_key = mk.scope_key, orig = orig, mangled = mangled})
			if orig != "_" {
				// C1: body references under the declaration's scope.
				bi := len(body_ev)
				root_list: uintptr
				if mk.scope_stmt == nil && mk.scope_stmts == nil {
					root_list = 0
				} else if mk.scope_stmts != nil {
					root_list = mk.scope_key
				} else {
					root_list = M_NO_LIST
				}
				append(&body_ev, M_Entry{orig = orig, mangled = mangled, prio = mi, root_list = root_list})
				m_scope_add(&body_scope_pairs, mk.scope_key, bi)
				// C2: declaration expressions of markers in the scope.
				ci := len(decl_ev)
				append(&decl_ev, M_Entry{orig = orig, mangled = mangled, prio = 2 * mi})
				m_scope_add(&decl_scope_pairs, mk.scope_key, ci)
			}
		} else {
			set_decl_name(p, mk.kind, mk.idx, mangled)
		}
		// D: a const's own expression may name a procedure alias declared in
		// an enclosing scope (see the original loop).
		if mk.kind == 1 && p.nested_consts[mk.idx].expr != nil {
			for pse_n in proc_scopes {
				vis_n := pse_n.scope_key == 0 || pse_n.scope_key == mk.scope_key
				if !vis_n {
					for ai_n in mk.anc_off ..< mk.anc_off + mk.anc_len {
						if anc_pool[ai_n] == pse_n.scope_key {
							vis_n = true
							break
						}
					}
				}
				if vis_n {
					// prio 2*mi+1: after this marker's C2, before any later
					// (shallower) marker's.
					append(&const_extra[mk.idx], M_Entry{orig = pse_n.orig, mangled = pse_n.mangled, prio = 2 * mi + 1})
				}
			}
		}
	}

	body_scope_table, body_scope_entries, body_root_count := m_scopes_build(body_scope_pairs[:])
	defer {
		m_ptr_table_destroy(&body_scope_table)
		delete(body_scope_entries)
	}
	decl_scope_table, decl_scope_entries, decl_root_count := m_scopes_build(decl_scope_pairs[:])
	defer {
		m_ptr_table_destroy(&decl_scope_table)
		delete(decl_scope_entries)
	}
	// ---- apply: body region ----
	{
		body_track := M_Track{entries = body_ev[:]}
		defer m_track_destroy(&body_track)
		decl_track := M_Track{entries = decl_ev[:]}
		defer m_track_destroy(&decl_track)
		m_track_init_index(&body_track)
		m_track_init_index(&decl_track)
		bw := M_Body_Walk{
			body_track = &body_track,
			decl_track = &decl_track,
			scope_body_table = body_scope_table,
			scope_body_entries = body_scope_entries,
			scope_decl_table = decl_scope_table,
			scope_decl_entries = decl_scope_entries,
			scope_body_root = body_root_count,
			scope_decl_root = decl_root_count,
			const_extra = const_extra,
		}
		ctx := M_Ctx{h = p, track = &body_track, bw = &bw}
		m_walk_list(&ctx, body, 0, 0, 0, nil, "")
	}

	// ---- apply: nested procedure regions ----
	// Each procedure is built and walked once: C3 renames from the alias
	// chains, C4 from every marker (procedures without an alias), F from the
	// sibling procedures (after every marker rename).
	proc_scratch := M_Proc_Scratch{}
	defer m_proc_scratch_destroy(&proc_scratch)
	region_track := M_Track{}
	defer m_track_destroy(&region_track)
	proc_full_names := make([]string, len(p.nested_procs))
	proc_orig_names := make([]string, len(p.nested_procs))
	defer {
		delete(proc_full_names)
		delete(proc_orig_names)
	}
	for ni in 0 ..< len(p.nested_procs) {
		full_name := p.nested_procs[ni].name
		proc_full_names[ni] = full_name
		orig_np := ""
		if len(full_name) > 15 && full_name[:15] == "__odinc_nested_" {
			ci7 := 15
			for ci7 < len(full_name) && full_name[ci7] >= '0' && full_name[ci7] <= '9' {
				ci7 += 1
			}
			if ci7 < len(full_name) && full_name[ci7] == '_' && ci7 + 1 < len(full_name) {
				orig_np = full_name[ci7+1:]
			}
		}
		proc_orig_names[ni] = orig_np
	}
	for ni in snap_procs ..< len(p.nested_procs) {
		clear(&proc_scratch.sig)
		clear(&proc_scratch.body)
		clear(&proc_scratch.dflt)
		clear(&region_track.tokens)
		for pse in proc_scopes {
			if pse.proc_idx != ni {
				continue
			}
			chain := pse.anc
			for i := len(chain) - 1; i >= 0; i -= 1 {
				for ei in m_scope_for(&body_scope_table, body_scope_entries, body_root_count, chain[i]) {
					e := body_ev[ei]
					m_proc_add(&proc_scratch.sig, e.orig, e.mangled, e.prio)
					m_proc_add(&proc_scratch.body, e.orig, e.mangled, e.prio)
				}
			}
			for ei in m_scope_for(&body_scope_table, body_scope_entries, body_root_count, 0) {
				e := body_ev[ei]
				m_proc_add(&proc_scratch.sig, e.orig, e.mangled, e.prio)
				m_proc_add(&proc_scratch.body, e.orig, e.mangled, e.prio)
			}
		}
		if !np_has_scope[ni] {
			for e in body_ev {
				m_proc_add(&proc_scratch.sig, e.orig, e.mangled, e.prio)
				m_proc_add(&proc_scratch.body, e.orig, e.mangled, e.prio)
			}
		}
		for nj in snap_procs ..< len(p.nested_procs) {
			if nj == ni || proc_orig_names[nj] == "" {
				continue
			}
			prio := 2 * len(markers) + (nj - snap_procs)
			m_proc_add(&proc_scratch.body, proc_orig_names[nj], proc_full_names[nj], prio)
			m_proc_add(&proc_scratch.dflt, proc_orig_names[nj], proc_full_names[nj], prio)
		}
		m_proc_walk(p, ni, &proc_scratch, &region_track)
	}

	// ---- group member fixups (same as the original) ----
	if len(p.nested_groups) > snap_groups {
		for gi_a in snap_groups ..< len(p.nested_groups) {
			gscope_a: uintptr = 0
			ganc_off_a, ganc_len_a := 0, 0
			for mk_g in markers {
				if mk_g.kind == 8 && mk_g.idx == gi_a {
					gscope_a = mk_g.scope_key
					ganc_off_a = mk_g.anc_off
					ganc_len_a = mk_g.anc_len
					break
				}
			}
			for &mem_a in p.nested_groups[gi_a].members {
				found_a := false
				for pse_g in proc_scopes {
					if pse_g.orig != mem_a {
						continue
					}
					visible_g := pse_g.scope_key == 0 || pse_g.scope_key == gscope_a
					if !visible_g {
						for anc_g in pse_g.anc {
							if anc_g == gscope_a {
								visible_g = true
								break
							}
						}
					}
					if !visible_g {
						for ai_g in ganc_off_a ..< ganc_off_a + ganc_len_a {
							if anc_pool[ai_g] == pse_g.scope_key {
								visible_g = true
								break
							}
						}
					}
					if visible_g {
						mem_a = pse_g.mangled
						found_a = true
						break
					}
				}
				if !found_a {
					for pse_g2 in proc_scopes {
						if pse_g2.orig == mem_a {
							mem_a = pse_g2.mangled
							found_a = true
							break
						}
					}
				}
				if !found_a && p.nested_proc_names != nil {
					if hoisted_a, ok_a := p.nested_proc_names[mem_a]; ok_a {
						mem_a = hoisted_a
					}
				}
			}
		}
	}

	hoist_nested_aliases(body)
}

