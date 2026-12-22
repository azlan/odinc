package sema

import "../ast"
import "../diag"
import "../strtab"
import "../types"

// Global `when` cycles
// -------------------
//
// File-scope `when` branches are lowered with both branches kept: every
// declaration carries an accumulated condition tag (ast.When_Tag) or, for
// constants, the branch condition (ast.Const_Decl.when_cond / when_neg). A
// condition that needs a name declared by another branch makes the branch of
// that declaration depend on the other branch. When the dependency is mutual
// no branch can be decided on its own, so the official checker enumerates
// every combination of branches in the cycle, keeps the ones where each
// condition agrees with its chosen branch and where the chosen branches are
// decidable in some order, and then reports:
//
//   - "Contradictory global 'when' conditions" when no choice is consistent,
//   - "Ambiguous global 'when' conditions" when more than one is,
//   - nothing (the single consistent choice is committed) otherwise.
//
// This is that search over odinc's flattened declaration lists. Conditions
// are evaluated for a hypothetical choice by forcing the active state of the
// const entries that belong to the branches in the cycle.
//
// A `when` statement is a decision; `when C == 1 { when D { ... } }` nests the
// decision for D under the one for C. The lowered conditions keep that shape:
// a nested branch's accumulated condition is `<parent> && <branch>`, so
// flattening the left spine of `&&` recovers the path from the root.

@(private)
When_Cycle_Clause :: struct {
	expr: ^ast.Expr,
	neg:  bool,
}

// One level of the `when` tree. Nodes are keyed by their path of clauses.
@(private)
When_Cycle_Trie :: struct {
	parent:       int,
	expr:         ^ast.Expr,
	neg:          bool,
	via:          int, // decision of this level, -1 for the root
	first_child:  int,
	next_sibling: int,
}

// One `when` statement: the condition of one branch level of the tree.
@(private)
When_Cycle_Decision :: struct {
	cond:            ^ast.Expr,
	prefix:          int, // trie node of the enclosing path
	parent:          int, // decision of the enclosing level, -1 at the root
	in_else:         bool,
	pos:             int,
	names:           [dynamic]string,
	non_const_names: [dynamic]string,
	cycle_index:     int, // bit index while a cycle is being searched, else -1
}

@(private)
When_Cycle_Builder :: struct {
	trie:      [dynamic]When_Cycle_Trie,
	decisions: [dynamic]When_Cycle_Decision,
	clauses:   [dynamic]When_Cycle_Clause,
	tag_final: map[^ast.Expr]When_Tag_Final,
}

// A constant entry's branch path, deduplicated by (cond, neg).
@(private)
When_Entry_Path :: struct {
	cond:      ^ast.Expr,
	neg:       bool,
	final:     int,
	final_neg: bool,
}

@(private)
When_Tag_Final :: struct {
	decision: int,
	neg:      bool,
}

@(private)
When_Entry_Override :: struct {
	entry:  int,
	active: bool,
}

@(private)
When_Type_Override :: struct {
	name: string,
	id:   types.ID,
}

// Trial state read by const_entry_active. It is a package-level pointer
// instead of a Const_Env field because Const_Env is part of the persisted
// checker session and must keep its shape.
@(private)
When_Trial_State :: struct {
	used:       ^u32,
	decisions:  []When_Cycle_Decision,
	paths:      []When_Entry_Path,
	entry_path: []int,
	// Type names declared by the chosen branches, so `size_of(T)` sees the
	// branch's type instead of the builtin while a choice is evaluated.
	type_overrides: [dynamic]When_Type_Override,
}

@(private)
@thread_local when_trial_state: ^When_Trial_State

// Marks the cycle branches a constant lookup resolved: the branch's decision
// and every enclosing decision of the cycle, as the official checker does
// ("the branches around it are needed too").
@(private)
when_trial_note_entry :: proc(idx: int) {
	t := when_trial_state
	if t == nil || t.used == nil || idx < 0 || idx >= len(t.entry_path) {
		return
	}
	pi := t.entry_path[idx]
	if pi < 0 || pi >= len(t.paths) {
		return
	}
	d := t.paths[pi].final
	for d >= 0 {
		if t.decisions[d].cycle_index < 0 {
			break
		}
		t.used^ |= u32(1) << u32(t.decisions[d].cycle_index)
		d = t.decisions[d].parent
	}
}

@(private)
When_Cycle_Failure :: enum u8 {
	None,
	Invalid,
	Disagrees,
	Own_Branch,
}

@(private)
When_Cycle_Trial :: struct {
	failure: When_Cycle_Failure,
	source:  int,
	value:   bool,
}

// Splits an accumulated `when` condition into its branch decisions: the left
// spine of `&&`, with `!x` recorded as the else branch of x.
@(private)
when_cycle_flatten :: proc(e: ^ast.Expr, out: ^[dynamic]When_Cycle_Clause) {
	if e == nil {
		return
	}
	if e.kind == .Binary && e.binary_op == .LAnd {
		when_cycle_flatten(e.left, out)
		when_cycle_flatten(e.right, out)
		return
	}
	if e.kind == .Unary && e.unary_op == .Not && e.left != nil {
		append(out, When_Cycle_Clause{expr = e.left, neg = true})
		return
	}
	append(out, When_Cycle_Clause{expr = e, neg = false})
}

// trie_child returns the trie node reached from `node` through the clause
// `cond` (or `!cond`), creating it with its decision `via`.
@(private)
when_cycle_trie_child :: proc(b: ^When_Cycle_Builder, node: int, cond: ^ast.Expr, neg: bool, via: int) -> int {
	ch := b.trie[node].first_child
	for ch >= 0 {
		t := b.trie[ch]
		if t.expr == cond && t.neg == neg {
			return ch
		}
		ch = t.next_sibling
	}
	append(&b.trie, When_Cycle_Trie{
		parent = node,
		expr = cond,
		neg = neg,
		via = via,
		first_child = -1,
		next_sibling = b.trie[node].first_child,
	})
	b.trie[node].first_child = len(b.trie) - 1
	return len(b.trie) - 1
}

@(private)
when_cycle_decision :: proc(b: ^When_Cycle_Builder, node: int, cond: ^ast.Expr) -> int {
	for &d, i in b.decisions {
		if d.prefix == node && d.cond == cond {
			return i
		}
	}
	parent := -1
	in_else := false
	if node > 0 {
		parent = b.trie[node].via
		in_else = b.trie[node].neg
	}
	append(&b.decisions, When_Cycle_Decision{
		cond = cond,
		prefix = node,
		parent = parent,
		in_else = in_else,
		pos = cond.pos,
		cycle_index = -1,
	})
	return len(b.decisions) - 1
}

// Adds one declaration under a `when` tag: its name belongs to the final
// decision of the tag's path.
@(private)
when_cycle_add_decl :: proc(b: ^When_Cycle_Builder, name: string, cond: ^ast.Expr, neg: bool, is_const: bool) {
	if cond == nil {
		return
	}
	resize(&b.clauses, 0)
	when_cycle_flatten(cond, &b.clauses)
	if len(b.clauses) == 0 {
		return
	}
	node := 0
	final := -1
	final_neg := false
	for cl, i in b.clauses {
		d := when_cycle_decision(b, node, cl.expr)
		final = d
		final_neg = cl.neg
		if i == len(b.clauses) - 1 && name != "" {
			append(&b.decisions[d].names, name)
			if !is_const {
				append(&b.decisions[d].non_const_names, name)
			}
		}
		node = when_cycle_trie_child(b, node, cl.expr, cl.neg, d)
	}
	if _, exists := b.tag_final[cond]; !exists {
		b.tag_final[cond] = When_Tag_Final{decision = final, neg = final_neg}
	}
}

@(private)
when_cycle_add_tag :: proc(b: ^When_Cycle_Builder, name: string, tag: ast.When_Tag) {
	if tag.cond == nil {
		return
	}
	when_cycle_add_decl(b, name, tag.cond, false, false)
}

@(private)
when_cycle_collect :: proc(b: ^When_Cycle_Builder, file: ^ast.File) {
	for &cd in file.consts {
		when_cycle_add_decl(b, cd.name, cd.when_cond, cd.when_neg, true)
	}
	for &pd in file.procs        { when_cycle_add_tag(b, pd.name, pd.when_tag) }
	for &gd in file.globals      { when_cycle_add_tag(b, gd.name, gd.when_tag) }
	for &sd in file.structs      { when_cycle_add_tag(b, sd.name, sd.when_tag) }
	for &ed in file.enums        { when_cycle_add_tag(b, ed.name, ed.when_tag) }
	for &dd in file.distincts    { when_cycle_add_tag(b, dd.name, dd.when_tag) }
	for &pt in file.proc_types   { when_cycle_add_tag(b, pt.name, pt.when_tag) }
	for &pg in file.proc_groups  { when_cycle_add_tag(b, pg.name, pg.when_tag) }
	for &ud in file.unions       { when_cycle_add_tag(b, ud.name, ud.when_tag) }
	for &bs in file.bit_sets     { when_cycle_add_tag(b, bs.name, bs.when_tag) }
	for &sm in file.simd_types   { when_cycle_add_tag(b, sm.name, sm.when_tag) }
	for &fl in file.foreign_libs { when_cycle_add_tag(b, fl.alias, fl.when_tag) }
}

// when_name_matches reports whether a declaration name (possibly mangled:
// `pkg$Name`, `Name$nested3`, `int$main0`) can be referred to as `ref`.
@(private)
when_name_matches :: proc(decl_name, ref: string) -> bool {
	if decl_name == ref {
		return true
	}
	if ref == "" {
		return false
	}
	start := 0
	for i in 0 ..= len(decl_name) {
		if i == len(decl_name) || decl_name[i] == '$' {
			if i > start && decl_name[start:i] == ref {
				return true
			}
			start = i + 1
		}
	}
	return false
}

@(private)
when_cycle_decision_declares :: proc(d: ^When_Cycle_Decision, name: string) -> bool {
	for n in d.names {
		if when_name_matches(n, name) {
			return true
		}
	}
	return false
}

// Name -> items index (a chained hash so the map value stays a plain int).
@(private)
When_Name_Index :: struct {
	head: strtab.Str_Table(int),
	next: [dynamic]int,
	item: [dynamic]int,
}

@(private)
when_name_index_add_key :: proc(ix: ^When_Name_Index, key: string, id: int) {
	// set returns the previous chain head: one probe does the get and the set.
	prev, existed := strtab.set(&ix.head, key, len(ix.item))
	append(&ix.next, prev if existed else -1)
	append(&ix.item, id)
}

// Indexes an item under a name and every `$`-separated segment of it, which is
// exactly what when_name_matches considers a match.
@(private)
when_name_index_add :: proc(ix: ^When_Name_Index, name: string, id: int) {
	when_name_index_add_key(ix, name, id)
	start := 0
	for i in 0 ..= len(name) {
		if i == len(name) || name[i] == '$' {
			if i > start {
				when_name_index_add_key(ix, name[start:i], id)
			}
			start = i + 1
		}
	}
}

@(private)
when_name_index_destroy :: proc(ix: ^When_Name_Index) {
	strtab.destroy(&ix.head)
	delete(ix.next)
	delete(ix.item)
}

@(private)
when_cycle_idents_type :: proc(te: ^ast.Type_Expr, names: ^map[string]bool) {
	if te == nil {
		return
	}
	if te.name != "" {
		names[te.name] = true
	}
	when_cycle_idents_type(te.elem, names)
	when_cycle_idents_type(te.key_elem, names)
	when_cycle_idents_type(te.array_index_type, names)
	when_cycle_idents(te.array_len_expr, names)
	when_cycle_idents(te.const_expr, names)
	when_cycle_idents_type(te.bitset_underlying_te, names)
	when_cycle_idents(te.bitset_lower_expr, names)
	when_cycle_idents(te.bitset_upper_expr, names)
	when_cycle_idents(te.mat_cols_expr, names)
	when_cycle_idents_type(te.anon_bit_backing, names)
	for w in te.anon_bit_sizes {
		when_cycle_idents(w, names)
	}
	for f in te.anon_fields {
		when_cycle_idents_type(f.type_expr, names)
	}
	for v in te.anon_variants {
		when_cycle_idents_type(v, names)
	}
	for f in te.proc_params {
		when_cycle_idents_type(f.type_expr, names)
	}
	for f in te.proc_returns {
		when_cycle_idents_type(f.type_expr, names)
	}
	for ta in te.type_args {
		when_cycle_idents_type(ta, names)
	}
	when_cycle_idents(te.when_cond, names)
	when_cycle_idents_type(te.when_else, names)
}

// Collects the names an expression can refer to.
@(private)
when_cycle_idents :: proc(e: ^ast.Expr, names: ^map[string]bool) {
	if e == nil {
		return
	}
	if e.name != "" {
		#partial switch e.kind {
		case .Ident, .Implicit_Selector, .Field, .Call:
			names[e.name] = true
		}
	}
	when_cycle_idents(e.left, names)
	when_cycle_idents(e.right, names)
	when_cycle_idents(e.low, names)
	when_cycle_idents(e.high, names)
	for a in e.args {
		when_cycle_idents(a, names)
	}
	for a in e.key_exprs {
		when_cycle_idents(a, names)
	}
	when_cycle_idents_type(e.type_expr, names)
}

@(private)
when_cycle_edge :: proc(edges: ^[dynamic][dynamic]int, from, to: int) {
	for t in edges[from] {
		if t == to {
			return
		}
	}
	append(&edges[from], to)
}

// Adds the edges from a decision that reads `name`: every decision declaring
// the name, and - through an unconditional constant - the names its value
// reads.
@(private)
when_cycle_name_deps :: proc(
	env: ^Const_Env,
	b: ^When_Cycle_Builder,
	decl_ix: ^When_Name_Index,
	uncond_ix: ^When_Name_Index,
	name: string,
	from: int,
	edges: ^[dynamic][dynamic]int,
	depth: int,
	visited: ^map[string]bool,
) {
	if depth > 8 || visited[name] {
		return
	}
	visited[name] = true
	for li, ok := strtab.get(&decl_ix.head, name); ok && li >= 0; li = decl_ix.next[li] {
		when_cycle_edge(edges, from, decl_ix.item[li])
	}
	for li, ok := strtab.get(&uncond_ix.head, name); ok && li >= 0; li = uncond_ix.next[li] {
		entry := &env.entries[uncond_ix.item[li]]
		names: map[string]bool
		when_cycle_idents(entry.decl.expr, &names)
		for n2 in names {
			when_cycle_name_deps(env, b, decl_ix, uncond_ix, n2, from, edges, depth + 1, visited)
		}
		delete(names)
	}
}

@(private)
when_cycle_build_graph :: proc(env: ^Const_Env, b: ^When_Cycle_Builder) -> [dynamic][dynamic]int {
	n := len(b.decisions)
	edges := make([dynamic][dynamic]int, n)
	decl_ix: When_Name_Index
	uncond_ix: When_Name_Index
	defer when_name_index_destroy(&decl_ix)
	defer when_name_index_destroy(&uncond_ix)
	for &d, i in b.decisions {
		for name in d.names {
			when_name_index_add(&decl_ix, name, i)
		}
	}
	for &entry, i in env.entries {
		if entry.decl.when_cond != nil || entry.decl.expr == nil {
			continue
		}
		when_name_index_add(&uncond_ix, entry.decl.name, i)
	}

	names: map[string]bool
	visited: map[string]bool
	defer delete(names)
	defer delete(visited)
	for &d, i in b.decisions {
		clear(&names)
		when_cycle_idents(d.cond, &names)
		for name in names {
			clear(&visited)
			when_cycle_name_deps(env, b, &decl_ix, &uncond_ix, name, i, &edges, 0, &visited)
		}
		// A nested `when` can only be reached through its parent.
		if d.parent >= 0 {
			when_cycle_edge(&edges, i, d.parent)
		}
	}
	return edges
}

// Strongly connected groups with a cycle (a self edge or more than one node),
// in discovery order.
@(private)
when_cycle_groups :: proc(edges: [dynamic][dynamic]int) -> [dynamic][]int {
	groups: [dynamic][]int
	n := len(edges)
	if n == 0 || n > 4096 {
		return groups
	}
	edge_count := 0
	for e in edges {
		edge_count += len(e)
	}
	if edge_count == 0 {
		return groups
	}
	reach := make([]bool, n * n)
	defer delete(reach)
	stack := make([dynamic]int, 0, n)
	defer delete(stack)
	for i in 0 ..< n {
		resize(&stack, 0)
		for t in edges[i] {
			if !reach[i * n + t] {
				reach[i * n + t] = true
				append(&stack, t)
			}
		}
		for len(stack) > 0 {
			v := stack[len(stack) - 1]
			resize(&stack, len(stack) - 1)
			for t in edges[v] {
				if !reach[i * n + t] {
					reach[i * n + t] = true
					append(&stack, t)
				}
			}
		}
	}
	assigned := make([]bool, n)
	defer delete(assigned)
	for i in 0 ..< n {
		if assigned[i] || !reach[i * n + i] {
			continue
		}
		grp: [dynamic]int
		for j in 0 ..< n {
			if !assigned[j] && reach[i * n + j] && reach[j * n + i] {
				append(&grp, j)
				assigned[j] = true
			}
		}
		if len(grp) > 0 {
			append(&groups, grp[:])
		}
	}
	return groups
}

@(private)
when_cycle_build_entry_paths :: proc(env: ^Const_Env, b: ^When_Cycle_Builder, entry_path: []int, paths: ^[dynamic]When_Entry_Path) {
	clauses: [dynamic]When_Cycle_Clause
	defer delete(clauses)
	for &entry, idx in env.entries {
		cond := entry.decl.when_cond
		if cond == nil {
			continue
		}
		neg := entry.decl.when_neg
		found := -1
		for p, pi in paths^ {
			if p.cond == cond && p.neg == neg {
				found = pi
				break
			}
		}
		if found < 0 {
			resize(&clauses, 0)
			if neg {
				// when_neg negates the whole condition.
				append(&clauses, When_Cycle_Clause{expr = cond, neg = true})
			} else {
				when_cycle_flatten(cond, &clauses)
			}
			final := -1
			final_neg := false
			node := 0
			for cl in clauses {
				d := when_cycle_decision(b, node, cl.expr)
				final = d
				final_neg = cl.neg
				node = when_cycle_trie_child(b, node, cl.expr, cl.neg, d)
			}
			append(paths, When_Entry_Path{cond = cond, neg = neg, final = final, final_neg = final_neg})
			found = len(paths^) - 1
		}
		entry_path[idx] = found
	}
}

// Applies the already committed branch choices to the entries.
@(private)
when_cycle_apply_committed :: proc(env: ^Const_Env, overrides: []When_Entry_Override) {
	for ov in overrides {
		env.entries[ov.entry].when_checked = true
		env.entries[ov.entry].when_active = ov.active
	}
}

// Forces the entries of the branches chosen by `mask` for the current cycle.
@(private)
when_cycle_apply_mask :: proc(env: ^Const_Env, b: ^When_Cycle_Builder, group: []int, mask: u32, entry_path: []int, paths: []When_Entry_Path) {
	for idx in 0 ..< len(entry_path) {
		pi := entry_path[idx]
		if pi < 0 {
			continue
		}
		p := paths[pi]
		if p.final < 0 {
			continue
		}
		ci := b.decisions[p.final].cycle_index
		if ci < 0 {
			continue
		}
		taken := ((mask >> u32(ci)) & 1) != 0
		env.entries[idx].when_checked = true
		env.entries[idx].when_active = taken != p.final_neg
	}
	if when_trial_state == nil {
		return
	}
	resize(&when_trial_state.type_overrides, 0)
	for idx in 0 ..< len(entry_path) {
		pi := entry_path[idx]
		if pi < 0 {
			continue
		}
		p := paths[pi]
		if p.final < 0 || b.decisions[p.final].prefix != 0 {
			// Only a directly guarded name can shadow a type name here.
			continue
		}
		ci := b.decisions[p.final].cycle_index
		if ci < 0 {
			continue
		}
		taken := ((mask >> u32(ci)) & 1) != 0
		if taken == p.final_neg {
			continue
		}
		entry := &env.entries[idx]
		if entry.decl.expr == nil {
			continue
		}
		scratch: diag.List
		env_w := env^
		env_w.diags = &scratch
		cv, ok := const_eval_expr(&env_w, entry.decl.expr, false)
		diag.destroy(&scratch)
		if ok && cv.type == types.TYPEID {
			append(&when_trial_state.type_overrides, When_Type_Override{name = entry.decl.name, id = types.ID(cv.int_value)})
		}
	}
}

// Whether every enclosing decision of `d` is satisfied by `mask` (or by the
// real state for decisions outside the cycle).
@(private)
when_cycle_reachable :: proc(b: ^When_Cycle_Builder, d_index: int, mask: u32, real_cache: []i8) -> bool {
	node := b.decisions[d_index].prefix
	for node > 0 {
		t := b.trie[node]
		pd := t.via
		if pd >= 0 {
			taken := false
			ci := b.decisions[pd].cycle_index
			if ci >= 0 {
				taken = ((mask >> u32(ci)) & 1) != 0
			} else {
				taken = real_cache[pd] == 2
			}
			if taken == t.neg {
				return false
			}
		}
		node = t.parent
	}
	return true
}

// The condition of a decision outside every cycle, evaluated for real.
@(private)
when_cycle_real_taken :: proc(env: ^Const_Env, b: ^When_Cycle_Builder, d_index: int, real_cache: ^[]i8) -> bool {
	if real_cache[d_index] != 0 {
		return real_cache[d_index] == 2
	}
	scratch: diag.List
	env_w := env^
	env_w.diags = &scratch
	cv, ok := const_eval_expr(&env_w, b.decisions[d_index].cond, false)
	diag.destroy(&scratch)
	taken := true
	if ok && cv.type == types.BOOL {
		taken = cv.bool_value
	}
	real_cache[d_index] = taken ? i8(2) : i8(1)
	return taken
}

// Evaluates one mask: every reachable chosen branch must agree with its
// condition, and the branches must be decidable one after another.
@(private)
when_cycle_trial :: proc(env: ^Const_Env, b: ^When_Cycle_Builder, group: []int, mask: u32, reachable: u32, used: []u32) -> When_Cycle_Trial {
	res := When_Cycle_Trial{failure = .None}
	t := when_trial_state
	for g, i in group {
		bit := u32(1) << u32(i)
		if (reachable & bit) == 0 {
			continue
		}
		used[i] = 0
		if t != nil {
			t.used = &used[i]
		}
		scratch: diag.List
		env_w := env^
		env_w.diags = &scratch
		cv, ok := const_eval_expr(&env_w, b.decisions[g].cond, false)
		diag.destroy(&scratch)
		if !ok || cv.type != types.BOOL {
			res.failure = .Invalid
			res.source = i
			return res
		}
		if cv.bool_value != ((mask & bit) != 0) {
			res.failure = .Disagrees
			res.source = i
			res.value = cv.bool_value
			return res
		}
	}
	decided := u32(0)
	for {
		progress := false
		for _, i in group {
			bit := u32(1) << u32(i)
			if (reachable & bit) == 0 || (decided & bit) != 0 {
				continue
			}
			if used[i] & ~decided == 0 {
				decided |= bit
				progress = true
			}
		}
		if !progress {
			break
		}
	}
	if decided != reachable {
		res.failure = .Own_Branch
	}
	return res
}

// Active state of a tag ending at `final` (with final clause negation
// `final_neg`) under the committed choices.
@(private)
when_cycle_committed_active :: proc(b: ^When_Cycle_Builder, env: ^Const_Env, final: int, final_neg: bool, is_member: []bool, committed_taken: []bool, real_cache: ^[]i8) -> (active: bool, has_cycle: bool) {
	active = true
	d := final
	neg := final_neg
	for d >= 0 {
		taken: bool
		if is_member[d] {
			taken = committed_taken[d]
			has_cycle = true
		} else {
			taken = when_cycle_real_taken(env, b, d, real_cache)
		}
		if taken == neg {
			return false, has_cycle
		}
		node := b.decisions[d].prefix
		if node <= 0 {
			break
		}
		neg = b.trie[node].neg
		d = b.trie[node].via
	}
	return active, has_cycle
}

@(private)
when_cycle_commit :: proc(
	env: ^Const_Env,
	b: ^When_Cycle_Builder,
	group: []int,
	mask: u32,
	pristine: []Const_Entry,
	committed_over: ^[dynamic]When_Entry_Override,
	entry_path: []int,
	paths: []When_Entry_Path,
	is_member: []bool,
	committed_taken: []bool,
	real_cache: ^[]i8,
	committed: ^map[^ast.Expr]bool,
	tag_final: map[^ast.Expr]When_Tag_Final,
) {
	for g, i in group {
		committed_taken[g] = ((mask >> u32(i)) & 1) != 0
		is_member[g] = true
	}
	// The last trial's hypothetical type names must not leak into the real
	// evaluation below.
	if when_trial_state != nil {
		resize(&when_trial_state.type_overrides, 0)
	}
	// Entries are clean here (pristine + earlier commits), so real conditions
	// of decisions outside the cycle can still be evaluated.
	entry_overrides: [dynamic]When_Entry_Override
	defer delete(entry_overrides)
	for idx in 0 ..< len(entry_path) {
		pi := entry_path[idx]
		if pi < 0 {
			continue
		}
		p := paths[pi]
		if p.final < 0 || !is_member[p.final] {
			continue
		}
		active, _ := when_cycle_committed_active(b, env, p.final, p.final_neg, is_member, committed_taken, real_cache)
		append(&entry_overrides, When_Entry_Override{entry = idx, active = active})
	}
	for cond, tf in tag_final {
		active, has := when_cycle_committed_active(b, env, tf.decision, tf.neg, is_member, committed_taken, real_cache)
		if has {
			committed[cond] = active
		}
	}
	// Install the committed state for good.
	copy(env.entries[:len(pristine)], pristine)
	for ov in committed_over^ {
		env.entries[ov.entry].when_checked = true
		env.entries[ov.entry].when_active = ov.active
	}
	for ov in entry_overrides {
		env.entries[ov.entry].when_checked = true
		env.entries[ov.entry].when_active = ov.active
		append(committed_over, ov)
	}
}

@(private)
when_cycle_search_group :: proc(
	env: ^Const_Env,
	b: ^When_Cycle_Builder,
	group: []int,
	pristine: []Const_Entry,
	committed_over: ^[dynamic]When_Entry_Override,
	entry_path: []int,
	paths: []When_Entry_Path,
	is_member: []bool,
	committed_taken: []bool,
	real_cache: ^[]i8,
	committed: ^map[^ast.Expr]bool,
	tag_final: map[^ast.Expr]When_Tag_Final,
) -> bool {
	k := len(group)
	if k > 8 {
		diag.add(env.diags, b.decisions[group[0]].pos, "Too many combinations of global 'when' branches: %d 'when's depend on each other, which gives 2^%d combinations, more than 256", k, k)
		return false
	}
	// A condition that needs a non-constant declaration of the cycle cannot
	// be decided here: leave the branches to the normal on-demand resolution.
	need_names: map[string]bool
	defer delete(need_names)
	for g in group {
		when_cycle_idents(b.decisions[g].cond, &need_names)
	}
	for g in group {
		for name in b.decisions[g].non_const_names {
			if need_names[name] {
				return true
			}
		}
	}

	for g, i in group {
		b.decisions[g].cycle_index = i
	}
	defer {
		for g in group {
			b.decisions[g].cycle_index = -1
		}
	}

	// Real state of outside ancestors, computed before any trial overrides.
	copy(env.entries[:len(pristine)], pristine)
	when_cycle_apply_committed(env, committed_over^[:])
	for g in group {
		node := b.decisions[g].prefix
		for node > 0 {
			pd := b.trie[node].via
			if pd >= 0 && b.decisions[pd].cycle_index < 0 {
				_ = when_cycle_real_taken(env, b, pd, real_cache)
			}
			node = b.trie[node].parent
		}
	}

	consistent: [dynamic]u32
	defer delete(consistent)
	used := make([]u32, k)
	defer delete(used)

	trial := When_Trial_State{decisions = b.decisions[:], paths = paths, entry_path = entry_path}
	defer delete(trial.type_overrides)
	prev_trial := when_trial_state
	when_trial_state = &trial
	defer when_trial_state = prev_trial

	for mask in 0 ..< (u32(1) << u32(k)) {
		copy(env.entries[:len(pristine)], pristine)
		when_cycle_apply_committed(env, committed_over^[:])
		when_cycle_apply_mask(env, b, group, mask, entry_path, paths)
		reachable := u32(0)
		for g, i in group {
			if when_cycle_reachable(b, g, mask, real_cache^) {
				reachable |= u32(1) << u32(i)
			}
		}
		if mask & ~reachable != 0 {
			continue
		}
		res := when_cycle_trial(env, b, group, mask, reachable, used)
		if res.failure == .None {
			append(&consistent, mask)
		}
	}
	trial.used = nil

	if len(consistent) == 1 {
		when_cycle_commit(env, b, group, consistent[0], pristine, committed_over, entry_path, paths, is_member, committed_taken, real_cache, committed, tag_final)
		return true
	}
	if len(consistent) == 0 {
		diag.add(env.diags, b.decisions[group[0]].pos, "Contradictory global 'when' conditions: no choice of their branches is consistent")
		when_cycle_commit(env, b, group, 0, pristine, committed_over, entry_path, paths, is_member, committed_taken, real_cache, committed, tag_final)
		return false
	}
	diag.add(env.diags, b.decisions[group[0]].pos, "Ambiguous global 'when' conditions: %d choices of their branches are consistent", len(consistent))
	when_cycle_commit(env, b, group, consistent[0], pristine, committed_over, entry_path, paths, is_member, committed_taken, real_cache, committed, tag_final)
	return false
}

// resolve_when_cycles runs the search for every cycle of file-scope `when`
// branches and fills `committed` with the active state of every tag whose
// branch choice had to be decided by it.
@(private)
resolve_when_cycles :: proc(env: ^Const_Env, file: ^ast.File, committed: ^map[^ast.Expr]bool) -> bool {
	b: When_Cycle_Builder
	defer {
		for &d in b.decisions {
			delete(d.names)
			delete(d.non_const_names)
		}
		delete(b.decisions)
		delete(b.trie)
		delete(b.clauses)
		delete(b.tag_final)
	}
	append(&b.trie, When_Cycle_Trie{parent = -1, via = -1, first_child = -1, next_sibling = -1})
	when_cycle_collect(&b, file)
	if len(b.decisions) == 0 {
		return true
	}

	entry_path := make([]int, len(env.entries))
	defer delete(entry_path)
	for i in 0 ..< len(entry_path) {
		entry_path[i] = -1
	}
	paths: [dynamic]When_Entry_Path
	defer delete(paths)
	when_cycle_build_entry_paths(env, &b, entry_path, &paths)

	edges := when_cycle_build_graph(env, &b)
	defer {
		for &e in edges {
			delete(e)
		}
		delete(edges)
	}
	groups := when_cycle_groups(edges)
	defer {
		for g in groups {
			delete(g)
		}
		delete(groups)
	}
	if len(groups) == 0 {
		return true
	}

	pristine := make([]Const_Entry, len(env.entries))
	copy(pristine, env.entries[:])
	defer delete(pristine)

	committed_over: [dynamic]When_Entry_Override
	defer delete(committed_over)
	is_member := make([]bool, len(b.decisions))
	defer delete(is_member)
	committed_taken := make([]bool, len(b.decisions))
	defer delete(committed_taken)
	real_cache := make([]i8, len(b.decisions))
	defer delete(real_cache)

	ok := true
	for group in groups {
		if !when_cycle_search_group(env, &b, group, pristine, &committed_over, entry_path, paths[:], is_member, committed_taken, &real_cache, committed, b.tag_final) {
			ok = false
		}
	}
	return ok
}
