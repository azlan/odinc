// EXPERIMENTAL: a small, generic AST for the official-parser port.
//
// The official compiler's AST (src/ast.cpp) is a tagged union: every node is
// one `Ast` struct whose `kind` decides which member of a giant union is
// active. odinc's sema instead consumes a declaration-structured `ast.File`.
//
// A faithful port needs the official shape, not ours: the parser's control
// flow constantly inspects and rewrites generic nodes (`->kind == Ast_X`,
// `x->YExpr.field = ...`). This file mirrors that shape with a single Node
// struct and a Node_Kind tag, growing one kind at a time.
package parser2

import "core:mem"

Node_Kind :: enum u8 {
	// Error nodes: the official parser keeps going after an error by
	// producing these, which is why it can report many errors per file.
	Bad_Expr,
	Bad_Stmt,
	Bad_Decl,

	// Expressions
	Ident,
	Basic_Lit,
	Implicit,
	Uninit,
	Poly_Type,
	Unary_Expr,
	Binary_Expr,
	Paren_Expr,
	Ternary_If_Expr,
	Ternary_When_Expr,
	Call_Expr,
	Selector_Expr,
	Implicit_Selector_Expr,
	Selector_Call_Expr,
	Index_Expr,
	Slice_Expr,
	Matrix_Index_Expr,
	Deref_Expr,
	Type_Assertion,
	Or_Else_Expr,
	Or_Return_Expr,
	Or_Branch_Expr,
	Type_Cast,
	Auto_Cast,
	Compound_Lit,
	Ellipsis,

	// Fields
	Field_Value,
	Field,
	Field_List,
	Bit_Field_Field,

	// Types
	Proc_Type,
	Proc_Lit,
	Proc_Group,
	Asm_Group_Expr,
	Asm_Template,
	Asm_Instruction,
	Asm_Directive,
	Asm_Label_Decl,
	Asm_Register,
	Asm_Register_Group,
	Asm_Memory_Operand,
	Asm_Memory_Term,
	Asm_Spec,
	Asm_Clobber,
	Pointer_Type,
	Multi_Pointer_Type,
	Array_Type,
	Dynamic_Array_Type,
	Fixed_Capacity_Dynamic_Array_Type,
	Map_Type,
	Struct_Type,
	Union_Type,
	Enum_Type,
	Bit_Set_Type,
	Bit_Field_Type,
	Matrix_Type,
	Distinct_Type,
	Typeid_Type,
	Helper_Type,
	Basic_Directive,

	// Declarations
	Package_Decl,
	Import_Decl,
	Foreign_Import_Decl,
	Foreign_Block_Decl,
	Value_Decl,
	Attribute,
	Enum_Field_Value,

	// Statements
	Expr_Stmt,
	Assign_Stmt,
	Label_Decl,
	Return_Stmt,
	If_Stmt,
	When_Stmt,
	For_Stmt,
	Range_Stmt,
	Switch_Stmt,
	Type_Switch_Stmt,
	Case_Clause,
	Block_Stmt,
	Defer_Stmt,
	Branch_Stmt,
	Using_Stmt,
	Empty_Stmt,
}

// Field flags (official FieldFlag). Ellipsis/Tags/Results/Unknown/Invalid are
// parser-internal in the reference compiler as well.
Field_Flag :: enum u8 {
	Ellipsis,
	Using,
	No_Alias,
	No_Capture,
	CVararg,
	Const,
	Any_Int,
	Subtype,
	Soa_Split,
	By_Ptr,
	No_Broadcast,
	Tags,
	Results,
	Unknown,
	Invalid,
}
Field_Flags :: bit_set[Field_Flag]

FIELD_FLAG_SIGNATURE :: Field_Flags{.Ellipsis, .Using, .No_Alias, .CVararg, .Const, .Any_Int, .By_Ptr, .No_Broadcast, .No_Capture}
FIELD_FLAG_STRUCT    :: Field_Flags{.Using, .Subtype, .Soa_Split, .Tags}

// Node is the generic AST node. Not every field applies to every kind; the
// port fills in the ones the official node of the same kind uses, with the
// same meaning:
//
//	a, b, c, d  generic children (e.g. Binary_Expr: a=left, b=right)
//	op         operator token kind
//	op2        second operator token kind (asm memory terms: `*`, `<<`, `>>`)
//	text       identifier/literal/tag text
//	list       first child list (call args, field names, statements, ...)
//	list2      second child list (case bodies, RHS values, ...)
//	list3      third child list (asm template instructions)
//	begin/end  token byte offsets, for diagnostics
//
// The payload fields below `list3` mirror optional members of the official
// `Ast` union (ProcType/ProcLit tags, calling convention, where clauses, state
// flags, ...). Nodes of other kinds leave them zero.
Node :: struct {
	kind:        Node_Kind,
	op:          Kind,
	text:        string,
	// Byte offsets in the source, like the tokens they come from: u32 keeps
	// the span in 8 bytes instead of 16.
	begin:       u32,
	end:         u32,
	a:           ^Node,
	b:           ^Node,
	c:           ^Node,
	d:           ^Node,
	list:        []^Node,
	list2:       []^Node,
	label:       ^Node,
	flags:       Field_Flags,
	is_mutable:  bool,
	cc:          Proc_Calling_Convention,
	// Index+1 into File.attr_sets (0 = none): attributes are attached only to
	// declaration nodes, so keeping the slice out of every Node saves 16 bytes.
	attributes:  u32,
	tags:        u32,
	state_flags: u32,
	is_generic:  bool,
	diverging:   bool,
	is_partial:  bool,
	is_reverse:  bool,
	inlining:    Proc_Inlining,
	tailing:     Proc_Tailing,
	// Set on a procedure body whose statements were not parsed eagerly (the
	// token span was skipped instead). See lazy.odin.
	is_deferred: bool,
}

// Slice_Repr is the {pointer, length} layout of a slice, used to build slices
// without the runtime helper that `ptr[:len]` lowers to in a minimal build.
Slice_Repr :: struct {
	data: [^]^Node,
	len:  int,
}

// single_list hands back a one-element child list without going through the
// Node_List growable bookkeeping.
single_list :: #force_inline proc(f: ^File, n: ^Node) -> []^Node {
	data := ([^]^Node)(list_arena_alloc(&f.list_arena, size_of(^Node)))
	data[0] = n
	return transmute([]^Node)Slice_Repr{data = data, len = 1}
}

// List_Arena is a bump allocator for the parser's temporary child lists. All
// of them die with the File, so one arena replaces tens of thousands of
// individual heap allocations (and their zeroing) per file.
List_Arena :: struct {
	blocks: [dynamic][]byte,
	cur:    []byte,
	used:   int,
	// Size of the next block: doubles from a small minimum so a tiny file
	// does not zero 64 KiB for a handful of child lists, while a large file
	// still converges on big blocks.
	next_cap: int,
}

list_arena_alloc :: #force_inline proc(a: ^List_Arena, size_in: int) -> rawptr #no_bounds_check {
	size := (size_in + 15) &~ 15
	if a.used + size > len(a.cur) {
		next := a.next_cap
		if next == 0 {
			next = 4 * 1024
		}
		n := max(size, next)
		a.next_cap = min(next * 2, 64 * 1024)
		block := make([]byte, n)
		append(&a.blocks, block)
		a.cur = block
		a.used = 0
	}
	ptr := rawptr(&a.cur[a.used])
	a.used += size
	return ptr
}

list_arena_destroy :: proc(a: ^List_Arena) {
	for block in a.blocks {
		delete(block)
	}
	delete(a.blocks)
	a^ = {}
}

// Node_List is a growable ^Node list backed by the File arena: pushing has no
// allocator call and no capacity-zeroing, unlike a heap dynamic array.
Node_List :: struct {
	data: [^]^Node,
	len:  int,
	cap:  int,
}

node_list_make :: proc(f: ^File, cap: int) -> Node_List {
	// All callers pass a positive capacity, so this is one arena bump and a
	// fully specified literal (no zero-initialization of the struct).
	return Node_List {
		data = ([^]^Node)(list_arena_alloc(&f.list_arena, cap * size_of(^Node))),
		len  = 0,
		cap  = cap,
	}
}

node_list_push :: #force_inline proc(f: ^File, l: ^Node_List, n: ^Node) {
	if l.len >= l.cap {
		new_cap := max(8, l.cap * 2)
		data := ([^]^Node)(list_arena_alloc(&f.list_arena, new_cap * size_of(^Node)))
		if l.len > 0 {
			mem.copy(data, l.data, l.len * size_of(^Node))
		}
		l.data = data
		l.cap = new_cap
	}
	l.data[l.len] = n
	l.len += 1
}

// File is the port's output: a list of top-level declarations plus the arena
// backing every Node and child list.
File :: struct {
	package_name: string,
	package_pos:  int,
	decls:        []^Node,
	error_count:  int,
	// File-tag results (official AstFile flags/feature/vet/analysis fields).
	flags:          File_Flags,
	vet_flags:      Vet_Flags,
	analysis_flags: Analysis_Flags,
	feature_flags:  Feature_Flags,
	is_ignored:     bool,
	// A `when` statement was parsed anywhere in the file. Lowering only has to
	// collect guarded names (one full walk over the declarations) when one can
	// exist; most files have none.
	has_when_stmt:  bool,
	node_chunks:  [dynamic][]Node,
	node_cur:     []Node,
	node_idx:     int,
	// Chunk size doubles per chunk up to a cap: small files waste little of
	// the zeroed chunk, large files take few mmap-sized allocations.
	node_chunk_size: int,
	list_arrays:  [dynamic][]^Node,
	list_arena:   List_Arena,
	attr_sets:    [dynamic][]^Node,
	// Deferred procedure bodies, in source order (see lazy.odin). A body node
	// with is_deferred has its index here.
	lazy_bodies:  [dynamic]^Lazy_Body,
	deferred:     map[^Node]int,
	// Statistics: procedure bodies seen, of which deferred.
	proc_bodies:  int,
}

alloc_node :: #force_inline proc(f: ^File) -> ^Node #no_bounds_check {
	if f.node_idx >= len(f.node_cur) {
		size := f.node_chunk_size
		if size == 0 {
			size = 64
		}
		chunk := make([]Node, size)
		f.node_chunk_size = min(size * 2, 4096)
		f.node_cur = chunk
		f.node_idx = 0
		append(&f.node_chunks, chunk)
	}
	n := &f.node_cur[f.node_idx]
	f.node_idx += 1
	return n
}

new_node :: #force_inline proc(f: ^File, kind: Node_Kind, begin: u32) -> ^Node {
	n := alloc_node(f)
	n.kind = kind
	n.begin = begin
	n.end = begin
	return n
}

// finish_list hands the temporary list's backing memory to the file so the
// resulting slice outlives the parser's scratch variables (no copy); the
// file frees it at destroy_file.
finish_list :: proc(f: ^File, tmp: ^Node_List) -> []^Node {
	// Every caller discards `tmp` right after this call, so it is not reset.
	// The slice is built field-by-field: slicing a [^] pointer goes through a
	// runtime helper in a non-optimizing build.
	return transmute([]^Node)Slice_Repr{data = tmp.data, len = tmp.len}
}

// node_attributes resolves a node's attribute set. The slices live in the
// owning File so Node itself only stores an index.
node_attributes :: #force_inline proc(f: ^File, n: ^Node) -> []^Node {
	if n.attributes == 0 {
		return nil
	}
	return f.attr_sets[n.attributes - 1]
}

// finish_list_slice is finish_list for a plain slice that must be kept.
keep_slice :: proc(f: ^File, s: []^Node) -> []^Node {
	result := make([]^Node, len(s))
	copy(result, s)
	append(&f.list_arrays, result)
	return result
}

file_init :: proc(f: ^File) {
	f^ = File{}
}

destroy_file :: proc(f: ^File) {
	if f == nil {
		return
	}
	for chunk in f.node_chunks {
		delete(chunk)
	}
	delete(f.node_chunks)
	for list in f.list_arrays {
		delete(list)
	}
	delete(f.list_arrays)
	list_arena_destroy(&f.list_arena)
	for set in f.attr_sets {
		delete(set)
	}
	delete(f.attr_sets)
	delete(f.lazy_bodies)
	delete(f.deferred)
	f^ = File{}
}

// token_of_node is a stand-in for the official `ast_token(node)` helper: it
// produces a token positioned at the node for diagnostics.
token_of_node :: proc(n: ^Node) -> Token {
	if n == nil {
		return Token{}
	}
	return Token{kind = .Token_Invalid, pos = u32(n.begin), end = u32(n.end)}
}
