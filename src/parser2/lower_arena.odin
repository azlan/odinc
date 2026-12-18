// EXPERIMENTAL: slice arena for lowering allocations.
//
// Lowering allocates tens of thousands of exact-size slices per MB of
// source (call arguments, statement lists, parameter lists, ...). Each
// make([dynamic]T, 0, cap) or make([]T, n) is an allocator call plus
// zeroing of the capacity.  This arena carves those slices out of large
// blocks with a bump pointer instead: no per-slice allocator call and no
// dynamic-array append bookkeeping.
//
// Ownership contract (the delicate part):
//
//   - Every arena block is registered in Lower.owned_bytes, which becomes
//     ast.File.owned_bytes. ast.destroy_file frees each owned_bytes entry
//     exactly once, so a block is freed exactly once when the file is
//     destroyed. (In the production pipeline the ambient allocator is an
//     arena whose free is a no-op, so blocks simply live and die with the
//     driver arena, like every other lowering allocation.)
//   - A carved slice must therefore NEVER be passed to delete() on its
//     own: delete would free an interior pointer of a block. Odin slices
//     have no capacity, so downstream code cannot append to a carved
//     slice either; it can only rewrite elements, which is safe.
//   - Only slice classes that ast.destroy_file does not free individually
//     may be carved. Classes it does free individually stay heap/dynamic
//     allocations exactly as before:
//       * top-level declaration slices (f.procs, f.consts, ...),
//       * Proc.params/returns/body/poly_names, Struct_Decl.fields/
//         poly_names, Enum_Decl.fields, Proc_Group_Decl.members,
//       * Expr.args/arg_names reachable from Const_Decl.expr,
//         Global_Decl.expr or Enum_Field.value (destroy_expr frees them;
//         see heap_expr_depth in Lower),
//       * Expr.string_bytes (owned by the expression for every root).
//     Everything else reached from procedure bodies, type expressions
//     and statement interiors is never freed individually by
//     destroy_file (parser2 files leave stmts_owned/types_owned empty),
//     so carving it is safe - and, when the file is destroyed under the
//     heap allocator, it is freed with its block via owned_bytes.
//   - Lazy bodies: blocks carved while materializing a deferred body
//     accumulate in Lazy_File.arena_blocks and share the Lazy_File
//     lifetime, exactly like the node chunks Lazy_File already keeps
//     for materialized bodies (they are not published to the ast.File).
//
// Carved memory is zeroed because blocks come from make([]u8, n). Callers
// in this package nevertheless write every element of the returned
// length, so correctness does not depend on the zeroing.
package parser2

import "../ast"

// arena_alloc bumps size bytes (rounded up to 16) out of the current
// block, allocating a fresh block when the remainder does not fit. Block
// sizes double from 8 KiB up to 256 KiB so small files waste little and
// large files take few allocations.
arena_alloc :: #force_inline proc(l: ^Lower, size_in: int) -> rawptr #no_bounds_check {
	size := (size_in + 15) &~ 15
	if l.arena_used + size > len(l.arena_cur) {
		next_cap := l.arena_next_cap
		if next_cap == 0 {
			next_cap = 8192
		}
		block_cap := next_cap
		if size > block_cap {
			block_cap = size
		}
		block := make([]u8, block_cap)
		append(&l.owned_bytes, block)
		l.arena_cur = block
		l.arena_used = 0
		l.arena_next_cap = min(max(next_cap * 2, 8192), 256 * 1024)
	}
	ptr := rawptr(&l.arena_cur[l.arena_used])
	l.arena_used += size
	return ptr
}

// arena_slice carves an exact-length slice of n elements from the arena.
// The block memory is zeroed (see file comment); n == 0 yields nil.
arena_slice :: #force_inline proc($T: typeid, l: ^Lower, n: int) -> []T #no_bounds_check {
	if n <= 0 {
		return nil
	}
	ptr := arena_alloc(l, n * size_of(T))
	return ([^]T)(ptr)[:n]
}

// arena_bytes carves n zeroed bytes from the arena.
arena_bytes :: #force_inline proc(l: ^Lower, n: int) -> []u8 {
	return arena_slice(u8, l, n)
}

// root_slice allocates a slice for an Expr.args/arg_names slot. When the
// expression being lowered hangs under a const/global/enum root that
// ast.destroy_expr frees individually (heap_expr_depth > 0), the slice
// must be a plain heap allocation; everywhere else (procedure bodies,
// type expressions, ...) destroy_file never frees it, so it comes from
// the arena.
root_slice :: #force_inline proc($T: typeid, l: ^Lower, n: int) -> []T {
	if l.heap_expr_depth > 0 {
		return make([]T, n)
	}
	return arena_slice(T, l, n)
}

// root_bytes copies s into a fresh allocation with the same ownership
// rule as root_slice: heap under a destroy_expr-owned root (the caller
// owns the bytes as Expr.string_bytes), arena everywhere else.
root_bytes :: #force_inline proc(l: ^Lower, s: string) -> []u8 {
	if l.heap_expr_depth > 0 {
		bytes := make([]u8, len(s))
		copy(bytes, s)
		return bytes
	}
	bytes := arena_bytes(l, len(s))
	copy(bytes, s)
	return bytes
}

// lower_expr_heaproot lowers n as a destroy_expr-owned root (a const,
// global or enum-field initializer): args slices in its subtree stay
// heap-allocated. See root_slice.
lower_expr_heaproot :: proc(l: ^Lower, n: ^Node) -> ^ast.Expr {
	l.heap_expr_depth += 1
	e := lower_expr(l, n)
	l.heap_expr_depth -= 1
	return e
}
