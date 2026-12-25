// Lowering of the parser2 AST to the sema-facing ast.File.
//
// parser2 mirrors the official C++ parser's generic Node tree. The rest of
// this compiler (src/packages, src/sema) consumes ast.File, the
// declaration-structured output of the frontend. This file walks the parser2
// tree and builds the same ast.File shape, using the shared semantic helpers
// in shared.odin (nested-declaration mangling, parse-time `when` evaluation,
// polymorphic fixups, string decoding).
//
// Positions are byte offsets into the same source file in both ASTs, so every
// node maps back to its original location without translation.
package parser2

import "../ast"
import "../diag"
import "../source"
import "core:strings"

// ODIN_TEST for this compilation. The official parser reads it from the build
// context, which odinc does not model, so the driver sets it here
// (`odinc test`).
@(private)
test_mode_active: bool

set_test_mode :: proc(active: bool) {
	test_mode_active = active
}

// when_collect_guarded_names records every name a file-scope `when` branch may
// declare, descending into nested `when`s and foreign blocks.
when_collect_guarded_names :: proc(n: ^Node, under_when: bool, names: ^map[string]bool) {
	if n == nil {
		return
	}
	#partial switch n.kind {
	case .When_Stmt:
		when_collect_guarded_names(n.b, true, names)
		when_collect_guarded_names(n.c, true, names)
		return
	case .Foreign_Block_Decl:
		when_collect_guarded_names(n.b, under_when, names)
		return
	case .Block_Stmt:
		for c in n.list {
			when_collect_guarded_names(c, under_when, names)
		}
		return
	case .Value_Decl:
		if under_when {
			for nm in n.list {
				if nm != nil && nm.text != "" {
					names[nm.text] = true
				}
			}
		}
	}
}

when_type_mentions_guarded :: proc(l: ^Lower, te: ^ast.Type_Expr) -> bool {
	if te == nil {
		return false
	}
	if te.name != "" && l.when_declared_names[te.name] {
		return true
	}
	if when_type_mentions_guarded(l, te.elem) || when_type_mentions_guarded(l, te.key_elem) ||
	   when_type_mentions_guarded(l, te.array_index_type) || when_type_mentions_guarded(l, te.when_else) {
		return true
	}
	if when_cond_mentions_guarded(l, te.array_len_expr) || when_cond_mentions_guarded(l, te.const_expr) ||
	   when_cond_mentions_guarded(l, te.when_cond) || when_cond_mentions_guarded(l, te.bitset_lower_expr) ||
	   when_cond_mentions_guarded(l, te.bitset_upper_expr) || when_cond_mentions_guarded(l, te.mat_cols_expr) {
		return true
	}
	for ta in te.type_args {
		if when_type_mentions_guarded(l, ta) {
			return true
		}
	}
	for pr in te.proc_params {
		if when_type_mentions_guarded(l, pr.type_expr) {
			return true
		}
	}
	for pr in te.proc_returns {
		if when_type_mentions_guarded(l, pr.type_expr) {
			return true
		}
	}
	for fld in te.anon_fields {
		if when_type_mentions_guarded(l, fld.type_expr) {
			return true
		}
	}
	for v in te.anon_variants {
		if when_type_mentions_guarded(l, v) {
			return true
		}
	}
	return false
}

// when_cond_mentions_guarded reports whether a condition reads a name that a
// `when` branch may declare: deciding it in source order could contradict a
// branch declared later, so sema decides the whole set instead.
when_cond_mentions_guarded :: proc(l: ^Lower, e: ^ast.Expr) -> bool {
	if e == nil || len(l.when_declared_names) == 0 {
		return false
	}
	if e.name != "" && l.when_declared_names[e.name] {
		#partial switch e.kind {
		case .Ident, .Field, .Implicit_Selector, .Call:
			return true
		}
	}
	if when_type_mentions_guarded(l, e.type_expr) {
		return true
	}
	if when_cond_mentions_guarded(l, e.left) || when_cond_mentions_guarded(l, e.right) ||
	   when_cond_mentions_guarded(l, e.low) || when_cond_mentions_guarded(l, e.high) {
		return true
	}
	for a in e.args {
		if when_cond_mentions_guarded(l, a) {
			return true
		}
	}
	for a in e.key_exprs {
		if when_cond_mentions_guarded(l, a) {
			return true
		}
	}
	return false
}

// when_cond_eval evaluates a file-scope `when` condition like the production
// parser's eval_when_cond, except that ODIN_TEST reflects the current build.
// ok is false when the condition is not parse-time evaluable; the branch is
// then deferred to sema.
when_cond_eval :: proc(l: ^Lower, e: ^ast.Expr) -> (val: bool, ok: bool) {
	if e == nil {
		return true, true
	}
	if when_cond_mentions_guarded(l, e) {
		return false, false
	}
	#partial switch e.kind {
	case .Ident:
		if e.name == "ODIN_TEST" {
			return test_mode_active, true
		}
	case .Unary:
		if e.unary_op == .Not {
			v, vok := when_cond_eval(l, e.left)
			return !v, vok
		}
	case .Binary:
		if e.binary_op == .LAnd || e.binary_op == .LOr {
			lv, lok := when_cond_eval(l, e.left)
			if lok {
				// A decided left operand settles the whole conjunction.
				if e.binary_op == .LAnd && !lv {
					return false, true
				}
				if e.binary_op == .LOr && lv {
					return true, true
				}
			}
			rv, rok := when_cond_eval(l, e.right)
			if !lok || !rok {
				return false, false
			}
			return (lv && rv) if e.binary_op == .LAnd else (lv || rv), true
		}
	}
	// Everything else keeps the production parser's parse-time rules.
	if when_cond_parse_time_safe(&l.helper, e) {
		return eval_when_cond(&l.helper, e), true
	}
	return false, false
}

// Declaration lists a deferred `when` branch can append to. Nested_* entries
// are hoisted into their main list at the end of lowering, after the tags are
// assigned, so a range always describes the final entries.
When_List :: enum u8 {
	Procs, Groups, Globals, Structs, Enums, Unions, Distincts, Bit_Sets, Simds, Proc_Types, Foreign_Libs,
	Nested_Procs, Nested_Groups, Nested_Structs, Nested_Enums, Nested_Unions, Nested_Distincts, Nested_Bit_Sets, Nested_Simds, Nested_Globals,
}

WHEN_LIST_COUNT :: len(When_List)

When_Range :: struct {
	list: When_List,
	lo:   int,
	hi:   int,
}

When_Frame :: struct {
	tag:         ast.When_Tag,
	ranges_from: int,
	ranges_to:   int,
}

when_list_len :: proc(l: ^Lower, list: When_List) -> int {
	switch list {
	case .Procs:           return len(l.procs)
	case .Groups:          return len(l.proc_groups)
	case .Globals:         return len(l.globals)
	case .Structs:         return len(l.structs)
	case .Enums:           return len(l.enums)
	case .Unions:          return len(l.unions)
	case .Distincts:       return len(l.distincts)
	case .Bit_Sets:        return len(l.bit_sets)
	case .Simds:           return len(l.simd_types)
	case .Proc_Types:      return len(l.proc_types)
	case .Foreign_Libs:    return len(l.foreign_libs)
	case .Nested_Procs:    return len(l.helper.nested_procs)
	case .Nested_Groups:   return len(l.helper.nested_groups)
	case .Nested_Structs:  return len(l.helper.nested_structs)
	case .Nested_Enums:    return len(l.helper.nested_enums)
	case .Nested_Unions:   return len(l.helper.nested_unions)
	case .Nested_Distincts: return len(l.helper.nested_distincts)
	case .Nested_Bit_Sets: return len(l.helper.nested_bit_sets)
	case .Nested_Simds:    return len(l.helper.nested_simd_types)
	case .Nested_Globals:  return len(l.helper.nested_globals)
	}
	return 0
}

when_snapshot :: proc(l: ^Lower) -> [WHEN_LIST_COUNT]int {
	snap: [WHEN_LIST_COUNT]int
	for li in 0 ..< WHEN_LIST_COUNT {
		snap[li] = when_list_len(l, When_List(li))
	}
	return snap
}

// when_record_ranges appends one range per list that grew since `snap`.
when_record_ranges :: proc(l: ^Lower, snap: [WHEN_LIST_COUNT]int) {
	for li in 0 ..< WHEN_LIST_COUNT {
		list := When_List(li)
		lo := snap[li]
		hi := when_list_len(l, list)
		if hi > lo {
			append(&l.when_ranges, When_Range{list = list, lo = lo, hi = hi})
		}
	}
}

push_when_frame :: proc(l: ^Lower, tag: ast.When_Tag) -> int {
	append(&l.when_frames, When_Frame{tag = tag, ranges_from = len(l.when_ranges)})
	return len(l.when_frames) - 1
}

pop_when_frame :: proc(l: ^Lower, frame: int) {
	l.when_frames[frame].ranges_to = len(l.when_ranges)
}

// when_combine builds the conjunction `a && b` (`a && !b` when neg), sharing
// the term when one side is nil. The flattened when representation keeps one
// condition per declaration, so nested branches and else chains must
// accumulate their enclosing conditions here instead of replacing them -
// otherwise a declaration in an inactive outer branch stays a candidate.
when_combine :: proc(l: ^Lower, a: ^ast.Expr, b: ^ast.Expr, neg: bool) -> ^ast.Expr {
	if b == nil {
		return a
	}
	term := b
	if neg {
		nn := new_expr_node(l)
		nn.kind = .Unary
		nn.unary_op = .Not
		nn.left = b
		term = nn
	}
	if a == nil {
		return term
	}
	nn := new_expr_node(l)
	nn.kind = .Binary
	nn.binary_op = .LAnd
	nn.left = a
	nn.right = term
	return nn
}

// when_bool_expr builds a boolean literal condition (the false exclusion of an
// already-taken else chain).
when_bool_expr :: proc(l: ^Lower, v: bool) -> ^ast.Expr {
	e := new_expr_node(l)
	e.kind = .Bool_Literal
	e.bool_value = v
	return e
}

// when_extend_tag combines the enclosing branch tag with this branch's
// condition: the declaration is active when every enclosing condition holds
// and this one does (inverted by `neg`).
when_extend_tag :: proc(l: ^Lower, parent: ast.When_Tag, cond: ^ast.Expr, neg: bool, is_else: bool) -> ast.When_Tag {
	return ast.When_Tag{cond = when_combine(l, parent.cond, cond, neg), is_else = parent.is_else || is_else}
}

// assign_when_tags stamps every declaration of a deferred branch with its
// accumulated condition. Frames are in pre-order, so a nested branch
// overwrites its parent's tag with the more specific combined one.
assign_when_tags :: proc(l: ^Lower) {
	for &fr in l.when_frames {
		for ri in fr.ranges_from ..< fr.ranges_to {
			rg := l.when_ranges[ri]
			hi := min(rg.hi, when_list_len(l, rg.list))
			for i in rg.lo ..< hi {
				switch rg.list {
				case .Procs:           l.procs[i].when_tag = fr.tag
				case .Groups:          l.proc_groups[i].when_tag = fr.tag
				case .Globals:         l.globals[i].when_tag = fr.tag
				case .Structs:         l.structs[i].when_tag = fr.tag
				case .Enums:           l.enums[i].when_tag = fr.tag
				case .Unions:          l.unions[i].when_tag = fr.tag
				case .Distincts:       l.distincts[i].when_tag = fr.tag
				case .Bit_Sets:        l.bit_sets[i].when_tag = fr.tag
				case .Simds:           l.simd_types[i].when_tag = fr.tag
				case .Proc_Types:      l.proc_types[i].when_tag = fr.tag
				case .Foreign_Libs:    l.foreign_libs[i].when_tag = fr.tag
				case .Nested_Procs:    l.helper.nested_procs[i].when_tag = fr.tag
				case .Nested_Groups:   l.helper.nested_groups[i].when_tag = fr.tag
				case .Nested_Structs:  l.helper.nested_structs[i].when_tag = fr.tag
				case .Nested_Enums:    l.helper.nested_enums[i].when_tag = fr.tag
				case .Nested_Unions:   l.helper.nested_unions[i].when_tag = fr.tag
				case .Nested_Distincts: l.helper.nested_distincts[i].when_tag = fr.tag
				case .Nested_Bit_Sets: l.helper.nested_bit_sets[i].when_tag = fr.tag
				case .Nested_Simds:    l.helper.nested_simd_types[i].when_tag = fr.tag
				case .Nested_Globals:  l.helper.nested_globals[i].when_tag = fr.tag
				}
			}
		}
	}
}

// File_When is the file-scope `when` inclusion state, mirroring the production
// parser's When_Frame stack.
File_When :: struct {
	// Whether non-constant declarations are appended: true only if every
	// enclosing `when` frame included this branch.
	included:        bool,
	// Whether constant declarations are appended. A deferred else branch
	// (keep_consts_only in the production parser) keeps constants even though
	// its other declarations are dropped.
	consts_included: bool,
	when_cond:       ^ast.Expr, // tag recorded on constants (deferred whens)
	when_neg:        bool,
	// Accumulated condition of every enclosing deferred branch; recorded on
	// each declaration lowered here so sema can prune inactive branches.
	tag:             ast.When_Tag,
}

// Pending_Attr is an attribute value captured for the next declaration: the
// value node (nil for a bare `@(name)`) and the position of the attribute
// element, kept for the checker's diagnostics.
Pending_Attr :: struct {
	node: ^Node,
	pos:  int,
}

// Lower is the lowering driver state. The embedded `helper` is a production
// Parser used purely as a workbench for shared helpers: its nested-declaration
// lists, `when` evaluation maps and polymorphic scope are filled by the
// lowering and consumed by src/parser's exported hook functions.
Lower :: struct {
	p2:     ^File,
	src:    ^source.File,
	diags:  ^diag.List,
	out:    ^ast.File,
	helper: Helper,

	// ast node chunk allocators (ownership mirrors the production parser).
	// Chunk sizes double per chunk up to a cap (like parser2's own node
	// chunks): small files waste little of the zeroed tail chunk, large
	// files take few large allocations instead of thousands of small ones.
	expr_chunks: [dynamic][]ast.Expr,
	expr_cur:    []ast.Expr,
	expr_idx:    int,
	expr_chunk_size: int,
	stmt_chunks: [dynamic][]ast.Stmt,
	stmt_cur:    []ast.Stmt,
	stmt_idx:    int,
	stmt_chunk_size: int,
	type_chunks: [dynamic][]ast.Type_Expr,
	type_cur:    []ast.Type_Expr,
	type_idx:    int,
	type_chunk_size: int,
	call_loc_chunks: [dynamic][]ast.Call_Loc,
	call_loc_cur:    []ast.Call_Loc,
	call_loc_idx:    int,
	call_loc_chunk_size: int,

	// Mirrors of the production parser's pending/current declaration state.
	privacy:                   ast.Privacy,
	pending_privacy_explicit:  bool,
	pending_privacy:           ast.Privacy,
	pending_is_test:           bool,
	pending_is_test_pos:       int,
	pending_is_init:           bool,
	pending_is_fini:           bool,
	pending_is_export:         bool,
	// `@(export=EXPR)` value node, lowered where the declaration is consumed
	// (so an excluded `when` branch never lowers it).
	pending_export_node:       ^Node,
	pending_is_disabled:       bool,
	pending_disabled_node:     ^Node,
	pending_is_static:         bool,
	pending_is_thread_local:   bool,
	pending_is_rodata:         bool,
	pending_is_builtin:        bool,
	// `@(align=EXPR)` on the next declaration, lowered where it is consumed.
	pending_align_expr:        ^ast.Expr,
	pending_link_name:         string,
	// `@(link_name=EXPR)` value node when the attribute is not a literal
	// string; resolved by the checker against the constant environment.
	pending_link_name_node:    ^Node,
	// `@(link_prefix="...")` on a foreign block: prepended to every foreign
	// entity name in the block that has no explicit link_name.
	pending_link_prefix:       string,
	pending_deferred_kind:     ast.Deferred_Proc_Kind,
	pending_deferred_name:     string,
	// Attribute element names of the declaration being lowered, for the
	// duplicate check in process_attributes (reused across declarations).
	attr_names_seen:            [dynamic]string,
	// Atomic-analysis attributes (`@(futex=...)`, `@(synchronizes=...)`, ...)
	// of the next procedure declaration.
	pending_futex:               Pending_Attr,
	pending_futex_parameter:     Pending_Attr,
	pending_synchronizes:        Pending_Attr,
	pending_synchronizes_shared: Pending_Attr,
	// `@(enable_target_feature="...")` values applying to the next declaration.
	pending_target_features:   [dynamic]string,
	foreign_alias:             string,
	// `@(link_prefix=...)` captured at the current foreign block's start.
	foreign_link_prefix:       string,
	cur_proc_name:             string,
	// Current `when` branch tag recorded on hoisted nested constants,
	// mirroring the production parser's cur_when_cond/cur_when_neg.
	when_cond:                 ^ast.Expr,
	when_neg:                  bool,
	// Every name a file-scope `when` branch may declare anywhere in the file.
	// A condition that mentions one of them may be part of a cycle between
	// branches, so it is deferred to sema instead of being decided here.
	when_declared_names:       map[string]bool,
	force_array_lit:           bool,
	// Inside a `where` clause: type-shaped operands become the special
	// `__type_expr` identifier, as in parse_primary's where handling.
	in_where:                  bool,
	// Lowering the callee of a call: an `asm` template is only a valid
	// expression there (or as a declaration).
	asm_callee:                bool,
	// O(1) offset -> line/column lookups for call-location nodes. Built on
	// first use (most files never need one), see lower_line_position.
	line_index:                source.Line_Index,
	line_index_ready:          bool,
	// Cached `#+feature dynamic-literals` bit (per-node check otherwise).
	dyn_literal_ok:            bool,
	// Cached `#+feature using-stmt` bit.
	using_ok:                 bool,

	// Counter used for the production parser's desugared range loops and
	// hoisted procedure literals. Seeded per file like nested_counter.
	range_counter: int,
	// Set when lowering itself reports a diagnostic that must fail the parse
	// (the same inputs the production parser rejects).
	failed: bool,
	// Deferred bodies (lazy.odin): the per-file lazy state shared by every
	// body of this file.
	lazy: ^Lazy_File,

	procs:       [dynamic]ast.Proc,
	consts:      [dynamic]ast.Const_Decl,
	globals:     [dynamic]ast.Global_Decl,
	structs:     [dynamic]ast.Struct_Decl,
	enums:       [dynamic]ast.Enum_Decl,
	distincts:   [dynamic]ast.Distinct_Decl,
	proc_types:  [dynamic]ast.Proc_Type_Decl,
	proc_groups: [dynamic]ast.Proc_Group_Decl,
	unions:      [dynamic]ast.Union_Decl,
	bit_sets:    [dynamic]ast.Bit_Set_Decl,
	simd_types:  [dynamic]ast.Simd_Decl,
	foreign_libs: [dynamic]ast.Foreign_Lib,
	imports:     [dynamic]ast.Import_Decl,
	owned_bytes: [dynamic][]u8,

	// Deferred file-scope `when` branches: every declaration a branch lowered
	// is recorded as an index range so it can be tagged after the walk. The
	// tags then travel with the declarations into sema (ast.When_Tag).
	when_frames: [dynamic]When_Frame,
	when_ranges: [dynamic]When_Range,

	// Slice arena (lower_arena.odin): bump allocator over blocks that are
	// registered in owned_bytes above.
	arena_cur:      []u8,
	arena_used:     int,
	arena_next_cap: int,
	// >0 while lowering a const/global/enum initializer expression whose
	// args slices ast.destroy_expr frees individually; those slices must
	// stay heap-allocated (see lower_arena.odin).
	heap_expr_depth: int,
}

// ---------------------------------------------------------------------------
// Allocation helpers

new_expr_node :: #force_inline proc(l: ^Lower) -> ^ast.Expr #no_bounds_check {
	if l.expr_idx >= len(l.expr_cur) {
		size := l.expr_chunk_size
		if size == 0 { size = 16 }
		chunk := make([]ast.Expr, size)
		l.expr_chunk_size = min(size * 2, 1024)
		l.expr_cur = chunk
		l.expr_idx = 0
		append(&l.expr_chunks, chunk)
	}
	idx := l.expr_idx
	l.expr_idx += 1
	// Mirrors the production alloc_expr: the file's dynamic-literals feature
	// applies to every expression. The file tags are parsed by parser2 itself
	// (the lexer2 stream carries them as FileTag tokens), not by the production
	// lexer, so read the feature from the parser2 File.
	l.expr_cur[idx].dyn_literal_ok = l.dyn_literal_ok
	return &l.expr_cur[idx]
}

new_stmt_node :: #force_inline proc(l: ^Lower) -> ^ast.Stmt #no_bounds_check {
	if l.stmt_idx >= len(l.stmt_cur) {
		size := l.stmt_chunk_size
		if size == 0 { size = 8 }
		chunk := make([]ast.Stmt, size)
		l.stmt_chunk_size = min(size * 2, 512)
		l.stmt_cur = chunk
		l.stmt_idx = 0
		append(&l.stmt_chunks, chunk)
	}
	idx := l.stmt_idx
	l.stmt_idx += 1
	return &l.stmt_cur[idx]
}

new_type_node :: #force_inline proc(l: ^Lower) -> ^ast.Type_Expr #no_bounds_check {
	if l.type_idx >= len(l.type_cur) {
		size := l.type_chunk_size
		if size == 0 { size = 16 }
		chunk := make([]ast.Type_Expr, size)
		l.type_chunk_size = min(size * 2, 1024)
		l.type_cur = chunk
		l.type_idx = 0
		append(&l.type_chunks, chunk)
	}
	idx := l.type_idx
	l.type_idx += 1
	return &l.type_cur[idx]
}

new_call_loc_node :: #force_inline proc(l: ^Lower) -> ^ast.Call_Loc #no_bounds_check {
	if l.call_loc_idx >= len(l.call_loc_cur) {
		size := l.call_loc_chunk_size
		if size == 0 { size = 8 }
		chunk := make([]ast.Call_Loc, size)
		l.call_loc_chunk_size = min(size * 2, 512)
		l.call_loc_cur = chunk
		l.call_loc_idx = 0
		append(&l.call_loc_chunks, chunk)
	}
	idx := l.call_loc_idx
	l.call_loc_idx += 1
	return &l.call_loc_cur[idx]
}

// ---------------------------------------------------------------------------
// Source / token helpers

// literal_token scans the single literal starting at `pos`, so the lowering
// can recover numeric literal values (parser2 nodes keep only text). The
// official-shaped token stream carries no literal values, so re-scan the one
// token from the source text instead. Scanning is deterministic from a token
// start, so this is the token a full pass would have produced at `pos`, at the
// cost of one literal, not one file. The re-scan's literal diagnostics are
// forwarded so malformed literals keep their usual wording.
literal_token :: proc(l: ^Lower, pos: int) -> (Lit_Token, bool) {
	if pos < 0 || pos >= len(l.src.text) {
		return {}, false
	}
	return scan_literal_at(l.src, l.diags, pos), true
}

// decode_raw_string decodes a raw Odin string token text (quotes included)
// with the shared string decoder on a synthetic file so escape handling
// (including multi-line literals) stays identical to a full parse.
//
// Only a quoted literal is decodable: callers also pass node text from
// expressions (e.g. a `when` ternary used as a foreign import path), whose text
// is empty. The decoder assumes at least the two delimiters and would slice
// [1:-1] on an empty buffer, so reject anything that is not a quoted literal.
decode_raw_string :: proc(l: ^Lower, raw: string) -> ([]u8, bool) {
	if len(raw) < 2 || (raw[0] != '"' && raw[0] != '`') {
		return nil, false
	}
	fake: source.File
	fake.text = raw
	tok := Shared_Token{pos = 0, end = u32(len(raw))}
	return decode_string_literal(&l.helper, &fake, tok)
}

// lower_line_position maps a byte offset to a 1-based line/column, building
// the sampling index on first use. Call locations are the only consumer, and
// a file without one never pays for the text scan and table.
lower_line_position :: #force_inline proc(l: ^Lower, offset: u32) -> (line, col: int) {
	if !l.line_index_ready {
		l.line_index = source.line_index_make(l.src)
		l.line_index_ready = true
	}
	return source.line_index_position(&l.line_index, int(offset))
}

text_at :: #force_inline proc(l: ^Lower, n: ^Node) -> string {
	if n == nil {
		return ""
	}
	if n.text != "" {
		return n.text
	}
	if n.begin > u32(len(l.src.text)) {
		return ""
	}
	end := n.end
	if end <= n.begin || end > u32(len(l.src.text)) {
		end = u32(len(l.src.text))
	}
	return l.src.text[int(n.begin):int(end)]
}

// ---------------------------------------------------------------------------
// Entry point

// lower_file converts a parsed parser2 File into the production ast.File.
// `defined_names`, `type_names`, `value_names` and `nested_seed` mirror the
// inputs of parser.parse_with_defined so both frontends see the same
// per-(package,file) environment. When `lazy` is given, procedure bodies that
// were kept as token spans (lazy.odin) are recorded there instead of being
// lowered.
lower_file :: proc(p2: ^File, src: ^source.File, diags: ^diag.List, defined_names: map[string]bool, nested_seed: int = 0, type_names: map[string]bool = nil, value_names: map[string]bool = nil, lazy: ^Lazy_File = nil) -> (result: ^ast.File, ok: bool) {
	diag_start := len(diags.items)
	l: Lower
	l.p2 = p2
	l.src = src
	l.diags = diags
	l.lazy = lazy
	l.dyn_literal_ok = .Dynamic_Literals in p2.feature_flags
	l.using_ok = .Using_Stmt in p2.feature_flags
	defer if l.line_index_ready {
		source.line_index_destroy(&l.line_index)
	}
	f := new(ast.File)
	l.out = f
	if lazy != nil {
		lazy.defined_names = defined_names
		lazy.type_names = type_names
		lazy.value_names = value_names
		lazy.dyn_literal_ok = l.dyn_literal_ok
		lazy.using_ok = l.using_ok
	}

	l.helper.diags = diags
	l.helper.defined_names = defined_names
	if l.helper.defined_names == nil {
		l.helper.defined_names = make(map[string]bool)
	}
	l.helper.type_names = type_names
	l.helper.value_names = value_names
	l.helper.nested_counter = nested_seed
	// File-level `#+private...`: parser2 records it while parsing the tags
	// (the production lexer no longer runs on this path to set src.feature_*).
	// `#+private file` wins over the package variants, like the official parser.
	if .Private_File in p2.flags {
		l.privacy = .File
	} else if .Private_Package in p2.flags {
		l.privacy = .Package
	}
	if lazy != nil {
		lazy.privacy = l.privacy
	}

	f.package_name = p2.package_name
	// parser2 records the position of the `package` keyword; the production
	// parser records the package name token. Recover the name position.
	{
		pos := p2.package_pos
		name_len := len(p2.package_name)
		end := min(pos + len("package") + name_len + 8, len(src.text))
		idx := pos
		for idx < end {
			if idx + name_len <= len(src.text) && src.text[idx:idx + name_len] == p2.package_name {
				break
			}
			idx += 1
		}
		f.package_pos = idx
	}

	// Names that `when` branches may declare anywhere in the file: conditions
	// mentioning them are left to sema, which detects cycles between branches.
	// Without any `when` statement the set is provably empty, so the full
	// declaration walk is skipped (guarded-name checks all test len() == 0).
	if p2.has_when_stmt {
		l.when_declared_names = make(map[string]bool)
		for decl in p2.decls {
			when_collect_guarded_names(decl, false, &l.when_declared_names)
		}
	}
	defer delete(l.when_declared_names)

	ctx := File_When{included = true, consts_included = true}
	walk_file_decls(&l, p2.decls, ctx)

	// Stamp every declaration of a deferred `when` branch with its accumulated
	// condition; sema prunes the inactive branches before registering them.
	assign_when_tags(&l)
	delete(l.when_frames)
	delete(l.when_ranges)
	delete(l.attr_names_seen)

	// Hoisted nested declarations are appended after the top-level ones, in
	// the same order as the production parser.
	for np in l.helper.nested_procs {
		append(&l.procs, np)
	}
	for ng in l.helper.nested_groups {
		append(&l.proc_groups, ng)
	}
	for nc in l.helper.nested_consts {
		append(&l.consts, nc)
	}
	for ns in l.helper.nested_structs {
		append(&l.structs, ns)
	}
	for ne in l.helper.nested_enums {
		append(&l.enums, ne)
	}
	for nu in l.helper.nested_unions {
		append(&l.unions, nu)
	}
	for nd in l.helper.nested_distincts {
		append(&l.distincts, nd)
	}
	for nb in l.helper.nested_bit_sets {
		append(&l.bit_sets, nb)
	}
	for ns2 in l.helper.nested_simd_types {
		append(&l.simd_types, ns2)
	}
	for ng2 in l.helper.nested_globals {
		append(&l.globals, ng2)
	}

	// Only a #caller_location with a named procedure argument can match a
	// procedure, so the fixup walk over every body only runs when one was
	// lowered. It rewrites names in place, so it does not change what exists.
	if l.helper.has_caller_loc_arg {
		for &pr_fx in l.procs {
			for bs_fx in pr_fx.body {
				fixup_location_stmt(bs_fx, src, l.procs[:])
			}
			for &pm_fx in pr_fx.params {
				fixup_location_expr(pm_fx.default_expr, src, l.procs[:])
			}
		}
		for &cd_fx in l.consts {
			fixup_location_expr(cd_fx.expr, src, l.procs[:])
		}
		for &gd_fx in l.globals {
			fixup_location_expr(gd_fx.expr, src, l.procs[:])
		}
	}

	f.procs = l.procs[:]
	f.consts = l.consts[:]
	f.globals = l.globals[:]
	f.structs = l.structs[:]
	f.enums = l.enums[:]
	f.distincts = l.distincts[:]
	f.proc_types = l.proc_types[:]
	f.proc_groups = l.proc_groups[:]
	f.unions = l.unions[:]
	f.bit_sets = l.bit_sets[:]
	f.simd_types = l.simd_types[:]
	f.foreign_libs = l.foreign_libs[:]
	f.imports = l.imports[:]
	f.owned_bytes = l.owned_bytes[:]
	f.expr_chunks = l.expr_chunks[:]
	f.stmt_chunks = l.stmt_chunks[:]
	f.type_chunks = l.type_chunks[:]
	f.call_loc_chunks = l.call_loc_chunks[:]

	// A lowering diagnostic (malformed literal, bad escape, ...) is a syntax
	// error: the reference stops compiling, so a later successful check must
	// not silently discard it.
	had_diags := len(diags.items) != diag_start
	return f, p2.error_count == 0 && !l.failed && !had_diags
}

// ---------------------------------------------------------------------------
// File-scope declaration walking (package header, imports, foreign blocks,
// `when` inclusion, top-level declarations)

walk_file_decls :: proc(l: ^Lower, decls: []^Node, ctx: File_When) {
	for n in decls {
		walk_file_decl(l, n, ctx)
	}
}

block_decls :: #force_inline proc(n: ^Node) -> []^Node {
	if n == nil {
		return nil
	}
	if n.kind == .Block_Stmt {
		return n.list
	}
	return nil
}

walk_file_decl :: proc(l: ^Lower, n: ^Node, ctx: File_When) {
	if n == nil {
		return
	}
	// File-scope `when` tags stay active inside procedure bodies, exactly like
	// the production parser's cur_when_cond state.
	saved_wc := l.when_cond
	saved_wn := l.when_neg
	l.when_cond = ctx.when_cond
	l.when_neg = ctx.when_neg
	defer {
		l.when_cond = saved_wc
		l.when_neg = saved_wn
	}
	if attrs := node_attributes(l.p2, n); len(attrs) > 0 {
		process_attributes(l, attrs)
	}
	#partial switch n.kind {
	case .When_Stmt:
		walk_file_when(l, n, ctx)
	case .Import_Decl:
		if ctx.included {
			lower_import(l, n)
		}
		reset_pending(l)
	case .Foreign_Import_Decl:
		if ctx.included {
			lower_foreign_import(l, n)
		}
		reset_pending(l)
	case .Foreign_Block_Decl:
		if ctx.included {
			lower_foreign_block(l, n, ctx)
		}
		reset_pending(l)
	case .Value_Decl:
		lower_file_value_decl(l, n, ctx)
		reset_pending(l)
	case .Expr_Stmt:
		// A bare expression at file scope: only `#assert(...)`-style
		// directives reach here. Mirror the production parser, which drops
		// #assert and keeps nothing else.
		if ctx.included {
			lower_file_expr_stmt(l, n, ctx)
		}
		reset_pending(l)
	case .Empty_Stmt:
	// Bad nodes already produced diagnostics.
	case .Bad_Stmt, .Bad_Decl:
	case:
		if ctx.included {
			lower_file_value_decl(l, n, ctx)
		}
		reset_pending(l)
	}
}

walk_file_when :: proc(l: ^Lower, n: ^Node, ctx: File_When) {
	cond := lower_expr(l, n.a)
	val, safe := when_cond_eval(l, cond)
	body := block_decls(n.b)

	if safe {
		body_ctx := ctx
		body_ctx.included = ctx.included && val
		body_ctx.consts_included = ctx.consts_included && body_ctx.included
		walk_file_decls(l, body, body_ctx)
		walk_file_else(l, n.c, ctx, val)
		return
	}

	// Deferred: both branches are lowered and every declaration is tagged with
	// the accumulated condition; sema evaluates it and prunes the inactive
	// branch before registering anything. Constants also keep their when tag
	// for the existing branch-selection machinery.
	first := ctx
	first.included = ctx.included
	first.consts_included = ctx.consts_included && ctx.included
	first.tag = when_extend_tag(l, ctx.tag, cond, false, false)
	first.when_cond = first.tag.cond
	first.when_neg = false
	frame := push_when_frame(l, first.tag)
	snap := when_snapshot(l)
	walk_file_decls(l, body, first)
	when_record_ranges(l, snap)
	pop_when_frame(l, frame)

	// The rest of the chain is only reached when this branch is false.
	walk_file_deferred_else(l, n.c, ctx, when_combine(l, nil, cond, true))
}

// walk_file_deferred_else lowers the remainder of a when/else-when/else chain
// whose conditions are decided by sema. `exclusion` is the accumulated
// condition under which every earlier branch of the chain was false
// (`!C1 && !C2 && ...`): an else-when branch is active when the exclusion holds
// and its own condition does, and the next exclusion also negates it; a plain
// else is active exactly when the exclusion holds. Tags and constant when
// conditions carry the same accumulated expression, so exactly one branch of a
// chain can ever be active.
walk_file_deferred_else :: proc(l: ^Lower, n: ^Node, ctx: File_When, exclusion: ^ast.Expr) {
	if n == nil {
		return
	}
	if n.kind == .When_Stmt {
		inner_cond := lower_expr(l, n.a)
		branch := when_combine(l, exclusion, inner_cond, false)
		next_exclusion := when_combine(l, exclusion, inner_cond, true)

		next := ctx
		next.included = ctx.included
		next.consts_included = ctx.consts_included
		next.tag = when_extend_tag(l, ctx.tag, branch, false, true)
		next.when_cond = next.tag.cond
		next.when_neg = false
		frame := push_when_frame(l, next.tag)
		snap := when_snapshot(l)
		walk_file_decls(l, block_decls(n.b), next)
		when_record_ranges(l, snap)
		pop_when_frame(l, frame)
		walk_file_deferred_else(l, n.c, ctx, next_exclusion)
		return
	}
	plain := ctx
	plain.included = ctx.included
	plain.consts_included = ctx.consts_included
	plain.tag = when_extend_tag(l, ctx.tag, exclusion, false, true)
	plain.when_cond = plain.tag.cond
	plain.when_neg = false
	frame := push_when_frame(l, plain.tag)
	snap := when_snapshot(l)
	walk_file_decls(l, block_decls(n), plain)
	when_record_ranges(l, snap)
	pop_when_frame(l, frame)
}

walk_file_else :: proc(l: ^Lower, n: ^Node, ctx: File_When, first_taken: bool) {
	if n == nil {
		return
	}
	if n.kind == .When_Stmt {
		cond := lower_expr(l, n.a)
		val, safe := when_cond_eval(l, cond)
		parent_included := ctx.included && !first_taken
		if safe {
			body_ctx := ctx
			body_ctx.included = parent_included && val
			body_ctx.consts_included = ctx.consts_included && body_ctx.included
			walk_file_decls(l, block_decls(n.b), body_ctx)
			walk_file_else(l, n.c, ctx, first_taken || val)
		} else if parent_included {
			first := ctx
			first.included = true
			first.consts_included = ctx.consts_included
			first.tag = when_extend_tag(l, ctx.tag, cond, false, true)
			first.when_cond = first.tag.cond
			first.when_neg = false
			frame := push_when_frame(l, first.tag)
			snap := when_snapshot(l)
			walk_file_decls(l, block_decls(n.b), first)
			when_record_ranges(l, snap)
			pop_when_frame(l, frame)
			walk_file_deferred_else(l, n.c, ctx, when_combine(l, nil, cond, true))
		} else {
			// An earlier branch is definitely taken: nothing else can be
			// registered, only the constants kept for branch selection.
			skipped := ctx
			skipped.included = false
			exclusion := when_bool_expr(l, false) if first_taken else when_combine(l, nil, cond, true)
			walk_file_deferred_else(l, n.c, skipped, exclusion)
		}
		return
	}
	body_ctx := ctx
	body_ctx.included = ctx.included && !first_taken
	body_ctx.consts_included = ctx.consts_included && body_ctx.included
	walk_file_decls(l, block_decls(n), body_ctx)
}

// ---------------------------------------------------------------------------
// Attributes

process_attributes :: proc(l: ^Lower, attrs: []^Node) {
	// One attribute set is one declaration (every attribute list of it):
	// a repeated element name is an error, as in the official checker.
	resize(&l.attr_names_seen, 0)
	for attr in attrs {
		if attr == nil {
			continue
		}
		elems := attr.list
		if attr.kind != .Attribute {
			elems = []^Node{attr}
		}
		for elem in elems {
			if elem == nil {
				continue
			}
			attr_name := ""
			if elem.kind == .Ident {
				attr_name = elem.text
			} else if elem.kind == .Field_Value && elem.a != nil {
				attr_name = elem.a.text
			}
			if attr_name != "" {
				duplicate := false
				for seen in l.attr_names_seen {
					if seen == attr_name {
						duplicate = true
						break
					}
				}
				if duplicate {
					diag.add(l.diags, int(elem.begin), "Previous declaration of '%s'", attr_name)
					continue
				}
				append(&l.attr_names_seen, attr_name)
			}
			if elem.kind == .Ident {
				switch elem.text {
				case "test":
					l.pending_is_test = true
					l.pending_is_test_pos = int(elem.begin)
				case "init":         l.pending_is_init = true
				case "fini":         l.pending_is_fini = true
				case "export":       l.pending_is_export = true
				case "disabled":     l.pending_is_disabled = true
				case "static":       l.pending_is_static = true
				case "thread_local": l.pending_is_thread_local = true
				case "rodata":       l.pending_is_rodata = true
				case "builtin":      l.pending_is_builtin = true
				case "private":
					l.pending_privacy_explicit = true
					l.pending_privacy = .Package
				case "futex":               l.pending_futex = {pos = int(elem.begin)}
				case "futex_parameter":     l.pending_futex_parameter = {pos = int(elem.begin)}
				case "synchronizes":        l.pending_synchronizes = {pos = int(elem.begin)}
				case "synchronizes_shared": l.pending_synchronizes_shared = {pos = int(elem.begin)}
				}
				continue
			}
			if elem.kind != .Field_Value || elem.a == nil {
				continue
			}
			name := elem.a.text
			value := elem.b
			switch name {
			case "export":
				// Bare `@(export)` is handled above; a literal boolean is
				// resolved here, any other value is a constant expression the
				// checker evaluates (the official checker does the same).
				if value != nil {
					if value.kind == .Basic_Lit || value.kind == .Ident {
						if value.text == "true" {
							l.pending_is_export = true
							l.pending_export_node = nil
							continue
						} else if value.text == "false" {
							l.pending_is_export = false
							l.pending_export_node = nil
							continue
						}
					}
					l.pending_export_node = value
				}
			case "disabled":
				if value != nil {
					if value.kind == .Basic_Lit || value.kind == .Ident {
						if value.text == "true" {
							l.pending_is_disabled = true
							l.pending_disabled_node = nil
							continue
						} else if value.text == "false" {
							l.pending_is_disabled = false
							l.pending_disabled_node = nil
							continue
						}
					}
					l.pending_disabled_node = value
				}
			case "align":
				// `@(align=EXPR)` on a variable declaration: the checker
				// evaluates the expression (it may name poly parameters).
				if value != nil {
					l.pending_align_expr = lower_expr(l, value)
				}
			case "private":
				raw := ""
				if value != nil && value.kind == .Basic_Lit {
					if bytes, ok := decode_raw_string(l, value.text); ok {
						raw = string(bytes)
					}
				}
				l.pending_privacy_explicit = true
				l.pending_privacy = raw == "file" ? .File : .Package
			case "link_name":
				// A literal string is the common case; anything else is a
				// constant expression ("...": SUFFIX, LBASENAME) that the
				// checker evaluates once the constant environment exists.
				lit := value
				if lit != nil && lit.kind == .Basic_Lit {
					if bytes, ok := decode_raw_string(l, lit.text); ok {
						l.pending_link_name = string(bytes)
					}
				} else if lit != nil {
					l.pending_link_name_node = lit
				}
			case "link_prefix":
				lit := value
				if lit != nil && lit.kind == .Binary_Expr {
					lit = lit.a
				}
				if lit != nil && lit.kind == .Basic_Lit {
					if bytes, ok := decode_raw_string(l, lit.text); ok {
						l.pending_link_prefix = string(bytes)
					}
				}
			case "deferred_in", "deferred_out", "deferred_in_out", "deferred_in_by_ptr", "deferred_out_by_ptr", "deferred_in_out_by_ptr":
				dk: ast.Deferred_Proc_Kind = .None
				switch name {
				case "deferred_in":             dk = .In
				case "deferred_out":            dk = .Out
				case "deferred_in_out":         dk = .In_Out
				case "deferred_in_by_ptr":      dk = .In_By_Ptr
				case "deferred_out_by_ptr":     dk = .Out_By_Ptr
				case "deferred_in_out_by_ptr":  dk = .In_Out_By_Ptr
				}
				l.pending_deferred_kind = dk
				l.pending_deferred_name = dotted_name(l, value)
			case "rodata":
				// `@(rodata)` takes no parameters (the official checker
				// rejects a value on every declaration kind).
				diag.add(l.diags, int(elem.begin), "'rodata' does not have any parameters")
			case "futex":
				l.pending_futex = {node = value, pos = int(elem.begin)}
			case "futex_parameter":
				l.pending_futex_parameter = {node = value, pos = int(elem.begin)}
			case "synchronizes":
				l.pending_synchronizes = {node = value, pos = int(elem.begin)}
			case "synchronizes_shared":
				l.pending_synchronizes_shared = {node = value, pos = int(elem.begin)}
			case "enable_target_feature":
				// `@(enable_target_feature="avx")`: the features this
				// declaration's code enables. An inline asm template's
				// features are checked at every call site, since the
				// template is inlined there.
				if value != nil && value.kind == .Basic_Lit {
					if bytes, ok := decode_raw_string(l, value.text); ok {
						s := string(bytes)
						start := 0
						for i in 0 ..= len(s) {
							if i == len(s) || s[i] == ',' || s[i] == ' ' {
								if i > start {
									append(&l.pending_target_features, s[start:i])
								}
								start = i + 1
							}
						}
					}
				}
			}
		}
	}
}

dotted_name :: proc(l: ^Lower, n: ^Node) -> string {
	if n == nil {
		return ""
	}
	if n.kind == .Ident {
		return n.text
	}
	if n.kind == .Selector_Expr && n.a != nil && n.b != nil {
		return arena_str3(l, n.a.text, ".", n.b.text)
	}
	if n.kind == .Binary_Expr && n.op == .Token_where {
		return dotted_name(l, n.a)
	}
	return ""
}

privacy_value :: proc(l: ^Lower) -> ast.Privacy {
	if l.pending_privacy_explicit {
		return l.pending_privacy
	}
	return l.privacy
}

// take_private consumes the pending @(private) state, like the production
// parser's parse_* declaration helpers do.
take_private :: proc(l: ^Lower) -> ast.Privacy {
	v := privacy_value(l)
	l.pending_privacy_explicit = false
	return v
}

reset_pending :: proc(l: ^Lower) {
	l.pending_privacy_explicit = false
	l.pending_is_test = false
	l.pending_is_test_pos = 0
	l.pending_is_init = false
	l.pending_is_fini = false
	l.pending_is_export = false
	l.pending_export_node = nil
	l.pending_is_disabled = false
	l.pending_disabled_node = nil
	l.pending_is_static = false
	l.pending_is_thread_local = false
	l.pending_is_rodata = false
	l.pending_is_builtin = false
	l.pending_align_expr = nil
	l.pending_link_name = ""
	l.pending_link_name_node = nil
	l.pending_link_prefix = ""
	l.pending_deferred_kind = .None
	l.pending_deferred_name = ""
	l.pending_futex = {}
	l.pending_futex_parameter = {}
	l.pending_synchronizes = {}
	l.pending_synchronizes_shared = {}
	clear(&l.pending_target_features)
}

// take_target_features hands the pending @(enable_target_feature) values to the
// declaration being lowered.
take_target_features :: proc(l: ^Lower) -> []string {
	n := len(l.pending_target_features)
	if n == 0 {
		return nil
	}
	out := arena_slice(string, l, n)
	copy(out, l.pending_target_features[:])
	clear(&l.pending_target_features)
	return out
}

// ---------------------------------------------------------------------------
// Imports and foreign blocks

lower_import :: proc(l: ^Lower, n: ^Node) {
	path := ""
	if bytes, ok := decode_raw_string(l, n.text); ok {
		path = string(bytes)
		append(&l.owned_bytes, bytes)
	}
	alias := ""
	pos := n.begin
	if n.a != nil {
		alias = n.a.text
		pos = n.a.begin
	}
	append(&l.imports, ast.Import_Decl{alias = alias, path = path, pos = int(pos)})
}

lower_foreign_import :: proc(l: ^Lower, n: ^Node) {
	alias := n.text
	if alias == "_" {
		alias = ""
	}
	// Directory of this source file, owned through owned_bytes: relative
	// library paths (e.g. "linux/libraylib.a") resolve against it.
	dir := ""
	if i := strings.last_index_byte(l.src.path, '/'); i >= 0 {
		dir_bytes := make([]u8, i)
		copy(dir_bytes, l.src.path[:i])
		append(&l.owned_bytes, dir_bytes)
		dir = string(dir_bytes)
	}
	for path_node in n.list {
		if path_node == nil {
			continue
		}
		spec := ""
		spec_expr: ^ast.Expr = nil
		// A path can also be a constant expression (e.g. `"a.so" when FLAG
		// else "a.a"`), which has no literal text: keep the lowered
		// expression for sema to evaluate against the constant environment.
		if bytes, ok := decode_raw_string(l, path_node.text); ok {
			spec = string(bytes)
			append(&l.owned_bytes, bytes)
		} else {
			spec_expr = lower_expr(l, path_node)
			// `"a.so" when COND else "a.a"`: keep the else branch as a
			// fallback for conditions sema cannot fold (e.g. a #config
			// constant, which always takes its default here). This mirrors
			// how the parser treats unknown `when` conditions elsewhere.
			if path_node.kind == .Ternary_When_Expr && path_node.c != nil {
				if bytes, ok := decode_raw_string(l, path_node.c.text); ok {
					spec = string(bytes)
					append(&l.owned_bytes, bytes)
				}
			}
		}
		append(&l.foreign_libs, ast.Foreign_Lib{alias = alias, spec = spec, dir = dir, spec_expr = spec_expr, pos = int(path_node.begin)})
	}
}

lower_foreign_block :: proc(l: ^Lower, n: ^Node, ctx: File_When) {
	alias := ""
	if n.a != nil && n.a.kind == .Ident && n.a.text != "_" {
		alias = n.a.text
	}
	saved := l.foreign_alias
	l.foreign_alias = alias
	// Block-level attributes (`link_prefix`, `default_calling_convention`, ...)
	// apply to every entry of the block.
	saved_prefix := l.foreign_link_prefix
	if attrs_fb := node_attributes(l.p2, n); len(attrs_fb) > 0 {
		process_attributes(l, attrs_fb)
	}
	if l.pending_link_prefix != "" {
		l.foreign_link_prefix = l.pending_link_prefix
		l.pending_link_prefix = ""
	}
	if n.b != nil && n.b.kind == .Block_Stmt {
		for entry in n.b.list {
			if entry == nil {
				continue
			}
			if entry.kind == .When_Stmt {
				walk_foreign_when(l, entry, ctx, &l.procs, &l.globals)
				continue
			}
			if entry.kind == .Value_Decl {
				lower_foreign_value(l, entry, &l.procs, &l.globals)
			}
		}
	}
	l.foreign_link_prefix = saved_prefix
	l.foreign_alias = saved
}

walk_foreign_when :: proc(l: ^Lower, n: ^Node, ctx: File_When, procs: ^[dynamic]ast.Proc, globals: ^[dynamic]ast.Global_Decl) {
	if n == nil {
		return
	}
	if n.kind == .Block_Stmt {
		for entry in n.list {
			if entry == nil {
				continue
			}
			if entry.kind == .When_Stmt {
				walk_foreign_when(l, entry, ctx, procs, globals)
			} else if entry.kind == .Value_Decl {
				lower_foreign_value(l, entry, procs, globals)
			}
		}
		return
	}
	if n.kind != .When_Stmt {
		return
	}
	cond := lower_expr(l, n.a)
	val, _ := when_cond_eval(l, cond)
	if val {
		walk_foreign_when(l, n.b, ctx, procs, globals)
	} else {
		walk_foreign_when(l, n.c, ctx, procs, globals)
	}
}

// foreign_link_name_with_prefix builds the linker symbol for a foreign entity:
// an explicit `@(link_name)` wins, otherwise the block's `@(link_prefix)` is
// prepended. The bytes are owned by the lowered AST (l.owned_bytes).
foreign_link_name_with_prefix :: proc(l: ^Lower, link_name, prefix, name: string) -> string {
	if link_name != "" {
		return link_name
	}
	if prefix == "" {
		return name
	}
	buf := make([]u8, len(prefix) + len(name))
	copy(buf, prefix)
	copy(buf[len(prefix):], name)
	append(&l.owned_bytes, buf)
	return string(buf)
}

lower_foreign_value :: proc(l: ^Lower, n: ^Node, procs: ^[dynamic]ast.Proc, globals: ^[dynamic]ast.Global_Decl) {
	if attrs := node_attributes(l.p2, n); len(attrs) > 0 {
		process_attributes(l, attrs)
	}
	names := n.list
	if len(names) == 0 {
		return
	}
	name := names[0].text
	name_pos := names[0].begin
	is_var := n.is_mutable && n.a != nil
	if is_var {
		gd := ast.Global_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			type_expr = lower_type(l, n.a),
			is_foreign = true,
			foreign_lib_alias = l.foreign_alias,
			privacy = take_private(l),
		}
		prefix_gd := l.pending_link_prefix if l.pending_link_prefix != "" else l.foreign_link_prefix
		gd.foreign_link_name = foreign_link_name_with_prefix(l, l.pending_link_name, prefix_gd, name)
		if len(n.list2) > 0 {
			gd.expr = lower_expr_heaproot(l, n.list2[0])
		}
		append(globals, gd)
	} else if len(n.list2) > 0 {
		v := n.list2[0]
		if v.kind == .Proc_Lit {
			pd := lower_proc_lit(l, v, name, int(name_pos))
			pd.is_foreign = true
			pd.is_stub = false
			pd.is_test = false
			pd.is_init = false
			pd.is_fini = false
			// A foreign procedure defaults to the "c" calling convention (no
			// hidden context parameter); an explicit "odin" keeps it. The
			// parser recorded the convention enum on the proc-type node.
			if v.a == nil || v.a.cc != .Odin {
				pd.contextless = true
			}
			append(procs, pd)
		}
	}
	reset_pending(l)
}

// ---------------------------------------------------------------------------
// File-scope value declarations

lower_file_value_decl :: proc(l: ^Lower, n: ^Node, ctx: File_When) {
	if n == nil || n.kind == .Bad_Decl || n.kind == .Bad_Stmt {
		return
	}
	if n.kind != .Value_Decl {
		return
	}
	if !ctx.included && !ctx.consts_included {
		// Still evaluate constant expressions for `when` bookkeeping.
		lower_file_value_decl_impl(l, n, false, ctx)
		return
	}
	lower_file_value_decl_impl(l, n, ctx.included, ctx)
}

// Nested_Snapshot records the hoisted-declaration list lengths so an excluded
// (or constants-only) `when` branch can discard what it hoisted, like the
// production parser resizing its lists at the closing brace.
Nested_Snapshot :: struct {
	procs, groups, consts, structs, enums, unions, distincts, globals, bit_sets, simds: int,
}

snapshot_nested :: proc(l: ^Lower) -> Nested_Snapshot {
	return Nested_Snapshot{
		procs = len(l.helper.nested_procs),
		groups = len(l.helper.nested_groups),
		consts = len(l.helper.nested_consts),
		structs = len(l.helper.nested_structs),
		enums = len(l.helper.nested_enums),
		unions = len(l.helper.nested_unions),
		distincts = len(l.helper.nested_distincts),
		globals = len(l.helper.nested_globals),
		bit_sets = len(l.helper.nested_bit_sets),
		simds = len(l.helper.nested_simd_types),
	}
}

restore_nested :: proc(l: ^Lower, snap: Nested_Snapshot, keep_consts: bool) {
	resize(&l.helper.nested_procs, snap.procs)
	resize(&l.helper.nested_groups, snap.groups)
	resize(&l.helper.nested_bit_sets, snap.bit_sets)
	resize(&l.helper.nested_simd_types, snap.simds)
	if !keep_consts {
		resize(&l.helper.nested_consts, snap.consts)
	}
	resize(&l.helper.nested_structs, snap.structs)
	resize(&l.helper.nested_enums, snap.enums)
	resize(&l.helper.nested_unions, snap.unions)
	resize(&l.helper.nested_distincts, snap.distincts)
	resize(&l.helper.nested_globals, snap.globals)
}

lower_file_value_decl_impl :: proc(l: ^Lower, n: ^Node, emit: bool, ctx: File_When) {
	snap_n := snapshot_nested(l)
	defer if !emit && !ctx.consts_included {
		restore_nested(l, snap_n, false)
	} else if !emit {
		restore_nested(l, snap_n, true)
	}
	names := n.list
	if len(names) == 0 {
		return
	}
	// A deferred else branch keeps constants only; every other declaration
	// kind is dropped (the production parser resizes those lists at the
	// closing brace).
	allow_other := emit

	if n.is_mutable {
		lower_global_decl(l, n, allow_other)
		return
	}

	// `name :: value` (a=nil) or typed constant `name: Type: value` (a!=nil).
	if n.a != nil && len(n.list2) > 0 {
		// `name: Type: value` is a typed constant *global* in the production
		// parser (parse_global), not a constant declaration.
		lower_global_decl(l, n, allow_other)
		return
	}
	if n.a != nil && len(n.list2) == 0 {
		lower_global_decl(l, n, allow_other)
		return
	}

	if len(names) > 1 {
		// Grouped constants: one expression per name.
		for i in 0 ..< len(names) {
			value: ^Node = nil
			if i < len(n.list2) {
				value = n.list2[i]
			}
			lower_const_one(l, names[i], value, nil, emit, ctx)
		}
		return
	}
	if len(n.list2) == 0 {
		lower_const_one(l, names[0], nil, nil, emit, ctx)
		return
	}
	value := n.list2[0]
	lower_decl_with_value(l, names[0], value, allow_other, ctx)
}


lower_global_decl :: proc(l: ^Lower, n: ^Node, emit: bool) {
	te: ^ast.Type_Expr = nil
	if n.a != nil {
		te = lower_type(l, n.a)
	}
	is_const := !n.is_mutable && n.a != nil && len(n.list2) > 0
	privacy := privacy_value(l)
	tls := l.pending_is_thread_local
	rodata := l.pending_is_rodata
	decl_export := l.pending_is_export
	decl_export_node := l.pending_export_node
	decl_link_name := l.pending_link_name
	decl_link_name_node := l.pending_link_name_node
	for name_node, i in n.list {
		if !emit {
			// Bookkeeping only: constants can feed later `when` conditions.
			if i < len(n.list2) {
				ex := lower_expr_heaproot(l, n.list2[i])
				_ = ex
			}
			continue
		}
		gd := ast.Global_Decl{
			name = name_node.text,
			name_pos = int(name_node.begin),
			pos = int(name_node.begin),
			type_expr = te,
			privacy = privacy,
			is_const = is_const,
			is_thread_local = tls,
			is_rodata = rodata,
			is_export = decl_export,
		}
		if decl_export_node != nil {
			// Each name gets its own lowered copy (a shared node would be
			// destroyed twice with the AST).
			gd.export_expr = lower_expr_heaproot(l, decl_export_node)
			gd.is_export = true
		}
		if decl_link_name != "" {
			gd.foreign_link_name = decl_link_name
		}
		if l.pending_align_expr != nil && !is_const {
			// One lowered copy per declared name: a shared node would be
			// destroyed twice with the AST.
			gd.align_expr = l.pending_align_expr if i == 0 else clone_expr(l, l.pending_align_expr)
		}
		if decl_link_name_node != nil {
			// Each name gets its own lowered copy (a shared node would be
			// destroyed twice with the AST).
			gd.link_name_expr = lower_expr_heaproot(l, decl_link_name_node)
		}
		if gd.is_export {
			gd.export_name = decl_link_name if decl_link_name != "" else name_node.text
		} else if decl_link_name != "" {
			gd.export_name = decl_link_name
		}
		if is_const && i < len(n.list2) {
			gd.expr = lower_expr_heaproot(l, n.list2[i])
			if cv, ok := eval_parser_const_int(&l.helper, gd.expr); ok {
				if l.helper.const_ints == nil {
					l.helper.const_ints = make(map[string]int)
				}
				l.helper.const_ints[gd.name] = cv
			}
		} else if len(n.list2) == 1 {
			gd.expr = lower_expr_heaproot(l, n.list2[0])
		} else if i < len(n.list2) {
			gd.expr = lower_expr_heaproot(l, n.list2[i])
		}
		append(&l.globals, gd)
	}
}

// const_prefix_is_compound mirrors the production parser's speculative
// type-first parse of a constant value: it only builds an Array_Literal when
// the value's prefix starts with a type followed by `{`.
const_prefix_is_compound :: proc(l: ^Lower, n: ^Node) -> bool {
	x := n
	for x != nil {
		#partial switch x.kind {
		case .Paren_Expr:
			x = x.a
			continue
		case .Binary_Expr:
			x = x.a
			continue
		}
		break
	}
	if x == nil || x.kind != .Compound_Lit {
		return false
	}
	t := unparen(x.a)
	return t != nil && is_type_shaped(t)
}

// lower_decl_with_value dispatches a single `name :: value` declaration.
lower_decl_with_value :: proc(l: ^Lower, name_node: ^Node, value: ^Node, emit: bool, ctx: File_When) {
	name := name_node.text
	name_pos := name_node.begin
	v := unparen(value)
	// `#type` is transparent: the production parser classifies the inner type.
	for v != nil && v.kind == .Helper_Type && v.text != "relative" {
		v = unparen(v.a)
	}
	// `Name :: #simd[..]T [when C else U]` is a simd type declaration.
	if v != nil && (v.kind == .Array_Type || v.kind == .Ternary_When_Expr) {
		if sd, is_simd := lower_simd_decl_value(l, name_node, value); is_simd {
			sd.privacy = take_private(l)
			if emit {
				append(&l.simd_types, sd)
			}
			return
		}
	}

	#partial switch v.kind {
	case .Proc_Lit:
		pd := lower_proc_lit(l, v, name, int(name_pos))
		if emit {
			append(&l.procs, pd)
		}
		return
	case .Asm_Template:
		pd := lower_asm_decl(l, name_node, v)
		if emit {
			append(&l.procs, pd)
		}
		return
	case .Proc_Group, .Asm_Group_Expr:
		gd := ast.Proc_Group_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			privacy = take_private(l),
			is_builtin_wrapper = l.pending_is_builtin,
		}
		members := make([dynamic]string, 0, len(v.list))
		member_wheres := make([dynamic]^ast.Expr, 0, len(v.list))
		for m in v.list {
			if m == nil {
				continue
			}
			mn := dotted_name(l, m)
			if mn != "" {
				append(&members, mn)
				mw: ^ast.Expr = nil
				if m.kind == .Binary_Expr && m.op == .Token_where && m.b != nil {
					mw = lower_expr(l, m.b)
				}
				append(&member_wheres, mw)
			}
		}
		gd.members = members[:]
		gd.member_wheres = member_wheres[:]
		if emit {
			append(&l.proc_groups, gd)
		}
		return
	case .Proc_Type:
		ptd := ast.Proc_Type_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			type_expr = lower_type(l, v),
			privacy = take_private(l),
		}
		if emit {
			append(&l.proc_types, ptd)
		}
		return
	case .Struct_Type:
		sd := ast.Struct_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			privacy = take_private(l),
		}
		sd.is_raw_union = v.tags & 1 != 0
		sd.is_packed = v.tags & 2 != 0
		sd.is_simple = v.tags & 4 != 0
		sd.align_expr = lower_expr(l, v.d)
		sd.min_field_align_expr = lower_expr(l, v.b)
		sd.max_field_align_expr = lower_expr(l, v.c)
		declared := poly_param_names(l, v.a, true)
		saved_ps := len(l.helper.poly_scope)
		for pn in declared {
			append(&l.helper.poly_scope, pn)
		}
		sd.fields = lower_field_params(l, v.list)
		resize(&l.helper.poly_scope, saved_ps)
		for &fld in sd.fields {
			fixup_bare_poly_te(fld.type_expr, declared[:])
		}
		if len(declared) > 0 {
			sd.poly_names = declared[:]
			constraints := arena_slice(string, l, len(declared))
			defaults := arena_slice(^ast.Expr, l, len(declared))
			poly_param_constraints(l, v.a, constraints, defaults)
			sd.poly_constraints = constraints
			sd.poly_defaults = defaults
		}
		sd.where_expr = lower_where_clauses(l, v.list2)
		if sd.where_expr != nil {
			fixup_bare_poly_where(sd.where_expr, l.helper.poly_scope[:], sd.poly_names)
		}
		if emit {
			append(&l.structs, sd)
		}
		return
	case .Enum_Type:
		ed := ast.Enum_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			privacy = take_private(l),
			underlying = lower_type(l, v.a),
		}
		fields := make([]ast.Enum_Field, len(v.list))
		fi := 0
		for m in v.list {
			if m == nil || m.kind != .Enum_Field_Value {
				continue
			}
			ef := ast.Enum_Field{pos = int(m.begin)}
			if m.a != nil {
				ef.name = m.a.text
				ef.name_pos = int(m.a.begin)
			}
			if m.b != nil {
				ef.value = lower_expr_heaproot(l, m.b)
			}
			fields[fi] = ef
			fi += 1
		}
		ed.fields = fields[:fi]
		if emit {
			append(&l.enums, ed)
		}
		return
	case .Union_Type:
		ud := ast.Union_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			privacy = take_private(l),
			no_nil = v.tags & 1 != 0,
			shared_nil = v.tags & 2 != 0,
		}
		declared_u := poly_param_names(l, v.a)
		saved_pu := len(l.helper.poly_scope)
		for pn in declared_u {
			append(&l.helper.poly_scope, pn)
		}
		variants := arena_slice(^ast.Type_Expr, l, len(v.list))
		vi := 0
		for tv in v.list {
			append_variant(l, variants, &vi, tv)
		}
		resize(&l.helper.poly_scope, saved_pu)
		ud.variants = variants[:vi]
		for tv in ud.variants {
			fixup_bare_poly_te(tv, declared_u[:])
		}
		if len(declared_u) > 0 {
			ud.poly_names = declared_u[:]
			constraints_u := arena_slice(string, l, len(declared_u))
			defaults_u := arena_slice(^ast.Expr, l, len(declared_u))
			poly_param_constraints(l, v.a, constraints_u, defaults_u)
			ud.poly_constraints = constraints_u
			ud.poly_defaults = defaults_u
		}
		ud.where_expr = lower_where_clauses(l, v.list2)
		if ud.where_expr != nil {
			fixup_bare_poly_where(ud.where_expr, l.helper.poly_scope[:], ud.poly_names)
		}
		if emit {
			append(&l.unions, ud)
		}
		return
	case .Distinct_Type:
		dd := ast.Distinct_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			underlying = lower_type(l, v.a),
			privacy = take_private(l),
		}
		if emit {
			append(&l.distincts, dd)
		}
		return
	case .Bit_Set_Type:
		bd := ast.Bit_Set_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			type_expr = lower_type(l, v),
			privacy = take_private(l),
		}
		if emit {
			append(&l.bit_sets, bd)
		}
		return
	case .Bit_Field_Type:
		sd := ast.Struct_Decl{
			name = name,
			name_pos = int(name_pos),
			pos = int(name_pos),
			privacy = take_private(l),
			fields = lower_bit_field_params(l, v.list),
			is_bit_field = true,
			bit_field_backing = lower_type(l, v.a),
			bit_sizes = lower_bit_sizes(l, v.list),
		}
		if emit {
			append(&l.structs, sd)
		}
		return
	case .Array_Type:
		if sd, is_simd := lower_simd_decl_value(l, name_node, value); is_simd {
			sd.privacy = take_private(l)
			if emit {
				append(&l.simd_types, sd)
			}
			return
		}
	}

	// Plain constant (including type aliases like `MyInt :: int`).
	lower_const_one(l, name_node, value, nil, ctx.consts_included, ctx)
}

lower_const_one :: proc(l: ^Lower, name_node: ^Node, value: ^Node, type_node: ^Node, emit: bool, ctx: File_When) {
	cd := ast.Const_Decl{
		name = name_node.text,
		name_pos = int(name_node.begin),
		pos = int(name_node.begin),
		privacy = take_private(l),
		when_cond = ctx.when_cond,
		when_neg = ctx.when_neg,
	}
	if type_node != nil {
		cd.type_expr = lower_type(l, type_node)
	}
	if value != nil {
		saved_force := l.force_array_lit
		l.force_array_lit = const_prefix_is_compound(l, value)
		cd.expr = lower_expr_heaproot(l, value)
		l.force_array_lit = saved_force
		// Parse-time ternary selection, mirroring parse_const.
		if cd.expr != nil && cd.expr.kind == .Ternary && cd.expr.left != nil {
			if when_cond_parse_time_safe(&l.helper, cd.expr.left) {
				if eval_when_cond(&l.helper, cd.expr.left) {
					cd.expr = cd.expr.right
				} else {
					cd.expr = cd.expr.low
				}
			}
		}
	}
	if emit {
		append(&l.consts, cd)
	}
	if cd.expr != nil {
		if cv, ok := eval_parser_const_int(&l.helper, cd.expr); ok {
			if l.helper.const_ints == nil {
				l.helper.const_ints = make(map[string]int)
			}
			l.helper.const_ints[cd.name] = cv
		}
	}
}

// lower_simd_decl_value recognises `Name :: #simd[..]T [when C else U]`,
// mirroring parse_simd_decl (including its parse-time branch selection).
lower_simd_decl_value :: proc(l: ^Lower, name_node: ^Node, value: ^Node) -> (sd: ast.Simd_Decl, ok: bool) {
	v := unparen(value)
	when_cond: ^ast.Expr = nil
	when_else: ^ast.Type_Expr = nil
	if v != nil && v.kind == .Ternary_When_Expr {
		cond := lower_expr(l, v.a)
		if when_cond_parse_time_safe(&l.helper, cond) {
			if eval_when_cond(&l.helper, cond) {
				v = unparen(v.b)
			} else {
				v = unparen(v.c)
			}
		} else {
			when_cond = cond
			when_else = lower_type(l, v.c)
			v = unparen(v.b)
		}
	}
	if v == nil || v.kind != .Array_Type || v.d == nil || v.d.kind != .Basic_Directive || v.d.text != "simd" {
		return sd, false
	}
	sd = ast.Simd_Decl{
		name = name_node.text,
		name_pos = int(name_node.begin),
		pos = int(name_node.begin),
		type_expr = lower_type(l, v),
		when_cond = when_cond,
		when_else = when_else,
	}
	return sd, true
}

// append_variant appends one lowered variant into an arena buffer: each
// source node yields at most one variant, so callers allocate len(list)
// slots and pass the fill index. Union variant lists (top-level and
// anonymous) are never freed individually by ast.destroy_file, so the
// arena is safe here (see lower_arena.odin).
append_variant :: proc(l: ^Lower, out: []^ast.Type_Expr, idx: ^int, n: ^Node) {
	// A `Type when Cond else Other` union variant is selected at parse time by
	// the production parser; parser2 keeps it as a Ternary_When_Expr.
	if n != nil && n.kind == .Ternary_When_Expr {
		cond := lower_expr(l, n.a)
		if when_cond_parse_time_safe(&l.helper, cond) {
			if eval_when_cond(&l.helper, cond) {
				append_variant(l, out, idx, n.b)
			} else {
				append_variant(l, out, idx, n.c)
			}
			return
		}
	}
	te := lower_type(l, n)
	if te != nil {
		out[idx^] = te
		idx^ += 1
	}
}

// poly_param_names extracts `$T` names from a polymorphic parameter Field_List.
// Bare names (`struct(T: typeid)`) are accepted too when bare_ok: the
// production parser treats the `$` as optional in struct polymorphic
// parameters but requires it for unions.
poly_param_names :: proc(l: ^Lower, n: ^Node, bare_ok := false) -> [dynamic]string {
	names := make([dynamic]string, 0, 4)
	if n == nil || n.kind != .Field_List {
		return names
	}
	for f in n.list {
		if f == nil || f.kind != .Field {
			continue
		}
		for name_node in f.list {
			if name_node == nil {
				continue
			}
			if name_node.kind == .Poly_Type && name_node.a != nil {
				append(&names, name_node.a.text)
			} else if bare_ok && name_node.kind == .Ident {
				append(&names, name_node.text)
			}
		}
	}
	return names
}

// poly_param_constraints collects the constraint name (`int`, `typeid`, ...)
// and default expression of every parameter in a polymorphic Field_List, in
// the same order as poly_param_names. The production parser records these on
// the declaration; sema uses them to tell value parameters from type ones.
poly_param_constraints :: proc(l: ^Lower, n: ^Node, constraints: []string, defaults: []^ast.Expr) -> int {
	if n == nil || n.kind != .Field_List {
		return 0
	}
	ci := 0
	for f in n.list {
		if f == nil || f.kind != .Field {
			continue
		}
		for name_node in f.list {
			if name_node == nil {
				continue
			}
			is_poly := name_node.kind == .Poly_Type && name_node.a != nil
			is_bare := name_node.kind == .Ident
			if !is_poly && !is_bare {
				continue
			}
			constraint := ""
			if f.a != nil {
				#partial switch f.a.kind {
				case .Ident:
					constraint = f.a.text
				case .Typeid_Type:
					constraint = "typeid"
				}
			}
			constraints[ci] = constraint
			def: ^ast.Expr = nil
			if f.b != nil {
				def = lower_expr(l, f.b)
			}
			defaults[ci] = def
			ci += 1
		}
	}
	return ci
}

collect_struct_poly_names :: proc(l: ^Lower, sd: ^ast.Struct_Decl) {
	extra: [dynamic]string
	for &f in sd.fields {
		collect_type_poly_names(f.type_expr, &extra)
	}
	if len(extra) > 0 {
		merged := make([dynamic]string, 0, len(sd.poly_names) + len(extra))
		for n in sd.poly_names { append(&merged, n) }
		for n in extra {
			found := false
			for m in merged { if m == n { found = true; break } }
			if !found { append(&merged, n) }
		}
		sd.poly_names = merged[:]
	}
	delete(extra)
}

collect_union_poly_names :: proc(l: ^Lower, ud: ^ast.Union_Decl) {
	extra: [dynamic]string
	for v in ud.variants {
		collect_type_poly_names(v, &extra)
	}
	if len(extra) > 0 {
		merged := make([dynamic]string, 0, len(ud.poly_names) + len(extra))
		for n in ud.poly_names { append(&merged, n) }
		for n in extra {
			found := false
			for m in merged { if m == n { found = true; break } }
			if !found { append(&merged, n) }
		}
		ud.poly_names = merged[:]
	}
	delete(extra)
}

// lower_file_expr_stmt keeps file-scope `#assert(...)` as a synthetic constant
// declaration (the constant machinery evaluates it and reports false
// assertions) and drops nothing else.
lower_file_expr_stmt :: proc(l: ^Lower, n: ^Node, ctx: File_When) {
	if n.a != nil && n.a.kind == .Call_Expr && n.a.a != nil && n.a.a.kind == .Basic_Directive {
		switch n.a.a.text {
		case "assert":
			cd := ast.Const_Decl{
				name = arena_assert_name(l, int(n.begin)),
				name_pos = int(n.begin),
				pos = int(n.begin),
				expr = lower_expr(l, n.a),
				when_cond = ctx.when_cond,
				when_neg = ctx.when_neg,
			}
			append(&l.consts, cd)
			return
		case "panic":
			st := new_stmt_node(l)
			st.kind = .Expr
			st.pos = int(n.begin)
			st.expr = lower_expr(l, n.a)
			return
		}
	}
}
