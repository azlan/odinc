// EXPERIMENTAL: deferred procedure bodies for the parser2 frontend.
//
// Sema only checks procedures that are reachable from the program's roots
// (main, @(init)/@(fini), constants/globals, ...). Parsing every body up front
// pays for code nobody checks. This module keeps the body of a procedure as a
// token span and parses/lowers it on demand, when the checker's reachability
// analysis first needs the body.
//
// A body is only deferred when a cheap token scan proves it is safe to defer:
// it must not contain anything with parse-time side effects beyond the body
// itself - nested declaration hoisting, procedure literals, `when` branch
// selection, range-loop desugaring counters, file IO directives. Anything
// suspicious is parsed eagerly, exactly as before. Deferral therefore never
// changes the generated AST, only when it is built.
//
// The deferred work happens on the checking thread, after the parse worker
// pool is done, so the parser state at the body's opening brace is recorded
// and restored verbatim (see Lazy_Body.parser).
package parser2

import "../ast"
import "../diag"
import "../source"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// lazy_fetch_count counts materializations (ODINC_DEBUG_LAZY reporting).
lazy_fetch_count: int

// Lazy_Lower is the lowering state at the point a procedure body would have
// been lowered. The lowering of a body mutates these fields; restoring them
// before the on-demand pass reproduces exactly what eager lowering would see.
Lazy_Lower :: struct {
	when_cond:       ^ast.Expr,
	when_neg:        bool,
	cur_proc_name:   string,
	in_where:        bool,
	force_array_lit: bool,
	poly_scope:      []string,
	const_ints:      map[string]int,
	nested_counter:  int,
	range_counter:   int,
}

// Lazy_Body is one deferred procedure body.
Lazy_Body :: struct {
	// parser is the parser state at the body's opening brace. Its file,
	// diags and out pointers are restored from the Lazy_File before use.
	parser: Parser,
	// node is the placeholder block standing in for the body; the parsed
	// body is copied over it on demand.
	node:   ^Node,
	// lower is filled when the declaration's header is lowered.
	lower:  Lazy_Lower,
	done:   bool,
	failed: bool,
}

// Lazy_File owns everything a deferred body still needs after the parsing
// phase: the parser2 tree, the token stream, the source text and the lowering
// environment of the file. It is shared by every deferred body of one file
// and is referenced from ast.Proc.lazy.
Lazy_File :: struct {
	// p2 is the heap-allocated parser2 tree of the file (owned by the lazy
	// state from now on: the caller must not destroy it).
	p2:     ^File,
	tokens: []Token,
	src:    source.File,

	// Per-file lowering inputs (the lower_file arguments).
	defined_names:  map[string]bool,
	type_names:     map[string]bool,
	value_names:    map[string]bool,
	dyn_literal_ok: bool,
	using_ok:       bool,
	privacy:        ast.Privacy,

	// bodies is indexed by the id stored on ast.Proc.lazy.
	bodies: []^Lazy_Body,
	// rewrite, when set, applies the package-flattening name rewrite to a
	// materialized body. The rewrite pass runs before the checker, so a body
	// lowered later would otherwise keep un-mangled names. Installed and
	// implemented by src/packages, which owns that pass.
	rewrite_ctx: rawptr,
	rewrite:     proc(ctx: rawptr, file: ^ast.File, proc_index: int, stmts: []^ast.Stmt, diags: ^diag.List) -> bool,
	// debug prints deferral hazards (hoisting, counters) to stderr.
	debug: bool,

	// Line index of src, built once and shared by every materialization.
	line_index:       source.Line_Index,
	line_index_ready: bool,

	// Chunk allocators for nodes created by on-demand lowering; the file's
	// own chunk lists were already published to the ast.File.
	expr_chunks:     [dynamic][]ast.Expr,
	expr_cur:        []ast.Expr,
	expr_idx:        int,
	expr_chunk_size: int,
	stmt_chunks:     [dynamic][]ast.Stmt,
	stmt_cur:        []ast.Stmt,
	stmt_idx:        int,
	stmt_chunk_size: int,
	type_chunks:     [dynamic][]ast.Type_Expr,
	type_cur:        []ast.Type_Expr,
	type_idx:        int,
	type_chunk_size: int,
	call_loc_chunks: [dynamic][]ast.Call_Loc,
	call_loc_cur:    []ast.Call_Loc,
	call_loc_idx:    int,
	call_loc_chunk_size: int,

	// Slice-arena blocks carved by on-demand lowering (lower_arena.odin):
	// like the chunk lists above they are kept for the Lazy_File's
	// lifetime and never published to the ast.File.
	arena_blocks:   [dynamic][]u8,
	arena_cur:      []u8,
	arena_used:     int,
	arena_next_cap: int,
}

// lazy_take_line_index shares the file's line index with a fetch: the fetch
// starts from whatever the Lazy_File has (possibly nothing) and lazy_give_line_index
// publishes back an index it built, so the index is built at most once and only
// when a fetched body actually asks for a position.
lazy_take_line_index :: proc(l: ^Lower, lf: ^Lazy_File) {
	l.line_index = lf.line_index
	l.line_index_ready = lf.line_index_ready
}

lazy_give_line_index :: proc(l: ^Lower, lf: ^Lazy_File) {
	if l.line_index_ready && !lf.line_index_ready {
		lf.line_index = l.line_index
		lf.line_index_ready = true
		l.line_index_ready = false
	}
}

// lazy_hash_directives are `#name` directives with parse-time side effects
// (file IO, location fixups, ...): a body containing one is parsed eagerly.
lazy_hash_directives := [?]string{
	"assert",
	"load",
	"directory",
	"exists",
	"file",
	"line",
	"column",
	"procedure",
	"location",
	"caller_location",
	"caller_expression",
	"branch_location",
}

// lazy_body_span returns the index of the closing brace matching the opening
// brace at open_index, and whether the body between them is safe to defer.
// The scan is pure token bookkeeping: braces are balanced in the token stream
// (braces inside strings and comments are part of those tokens), so no full
// parse is needed to find the end.
lazy_body_span :: proc(tokens: []Token, open_index: int) -> (close_index: int, safe: bool) {
	depth := 0
	safe = true
	// A typed constant declaration (`NAME: TYPE: value`) becomes a nested
	// declaration marker without a `::` token, which a deferred parse cannot
	// reproduce (the nested declaration lists are gone by fetch time). Track
	// `Ident :` at bracket depth 0 and reject a second `:` before the
	// statement ends - the newline semicolons delimit statements here.
	pending_typed_const := false
	bracket_depth := 0
	for i in open_index ..< len(tokens) {
		tok := tokens[i]
		#partial switch tok.kind {
		case .Token_OpenBrace:
			depth += 1
		case .Token_CloseBrace:
			depth -= 1
			if depth == 0 {
				return i, true
			}
		case .Token_OpenParen, .Token_OpenBracket:
			bracket_depth += 1
		case .Token_CloseParen, .Token_CloseBracket:
			if bracket_depth > 0 {
				bracket_depth -= 1
			}
		case .Token_Colon:
			// `::` is two adjacent colon tokens in this token stream.
			if i + 1 < len(tokens) && tokens[i + 1].kind == .Token_Colon {
				safe = false
			} else if bracket_depth == 0 {
				if pending_typed_const {
					safe = false
				} else if i > 0 && tokens[i - 1].kind == .Token_Ident {
					pending_typed_const = true
				}
			}
		case .Token_Semicolon, .Token_Eq:
			if bracket_depth == 0 {
				pending_typed_const = false
			}
		case .Token_proc, .Token_asm, .Token_when, .Token_RangeHalf, .Token_RangeFull,
		     .Token_struct, .Token_enum, .Token_union, .Token_bit_set, .Token_distinct,
		     .Token_foreign, .Token_import:
			safe = false
		case .Token_Hash:
			if i + 1 < len(tokens) && tokens[i + 1].kind == .Token_Ident {
				name := tokens[i + 1].text
				for d in lazy_hash_directives {
					if d == name {
						safe = false
						break
					}
				}
			}
		}
		if !safe {
			return 0, false
		}
	}
	return 0, false
}

// parse_body_lazy skips a procedure body whose span is safe to defer and
// returns the placeholder block standing in for it, or nil when the body must
// be parsed eagerly. The parser is left exactly where parse_body leaves it
// (after the closing brace), and the parser state at the opening brace is
// recorded for the on-demand pass.
parse_body_lazy :: proc(p: ^Parser) -> ^Node {
	open_index := p.curr_index
	close_index, safe := lazy_body_span(p.tokens, open_index)
	if !safe {
		return nil
	}
	snap := p^
	snap.lazy_bodies = false
	open := expect_token(p, .Token_OpenBrace)
	p.curr_index = close_index
	p.curr_token = p.tokens[close_index]
	p.tokens[p.prev_index] = p.tokens[close_index - 1]
	close := expect_token(p, .Token_CloseBrace)
	placeholder := ast_block_stmt(p, nil, &open, &close)
	placeholder.is_deferred = true
	lb := new(Lazy_Body)
	lb.parser = snap
	lb.node = placeholder
	append(&p.out.lazy_bodies, lb)
	p.out.deferred[placeholder] = len(p.out.lazy_bodies) - 1
	return placeholder
}

// lazy_file_init hands the heap-allocated parser2 tree and the token stream
// to a Lazy_File. The caller must not destroy `p2` or the tokens afterwards.
lazy_file_init :: proc(p2: ^File, tokens: []Token, src: source.File) -> ^Lazy_File {
	lf := new(Lazy_File)
	lf.p2 = p2
	lf.tokens = tokens
	lf.src = src
	lf.debug = false
	if v, ok := os.lookup_env("ODINC_DEBUG_LAZY", context.allocator); ok && v != "" {
		lf.debug = true
		fmt.eprintfln("lazy: %s: deferred %d of %d procedure bodies", src.path, len(p2.lazy_bodies), p2.proc_bodies)
	}
	lf.bodies = make([]^Lazy_Body, len(p2.lazy_bodies))
	for b, i in p2.lazy_bodies {
		b.parser.out = p2
		b.parser.file = &lf.src
		lf.bodies[i] = b
	}
	return lf
}

// lazy_fetch materializes body `id` of the Lazy_File behind `ctx` into
// file.procs[proc_index]. It is the ast.Lazy_Body_Hook fetch callback.
lazy_fetch :: proc(ctx: rawptr, file: ^ast.File, proc_index: int, id: int, diags: ^diag.List) -> bool {
	lf := cast(^Lazy_File)ctx
	if id < 0 || id >= len(lf.bodies) {
		return false
	}
	lb := lf.bodies[id]
	if lb.done {
		return !lb.failed
	}
	lb.done = true
	ok := true
	diag_start := len(diags.items)
	t_all: time.Tick
	t_parse: i64
	t_lower: i64
	t_rewrite: i64
	if lf.debug {
		t_all = time.tick_now()
	}
	defer if lf.debug {
		lazy_fetch_count += 1
		fmt.eprintfln("lazy: fetch #%d at %d parse %.3f ms lower %.3f ms rewrite %.3f ms total %.3f ms", lazy_fetch_count, lb.parser.curr_token.pos, f64(t_parse) / 1e6, f64(t_lower) / 1e6, f64(t_rewrite) / 1e6, time.duration_milliseconds(time.tick_diff(t_all, time.tick_now())))
	}

	// 1. Parse the skipped body from the retained token stream with the
	// recorded parser state.
	if lb.node.is_deferred {
		t_p: time.Tick
		if lf.debug {
			t_p = time.tick_now()
		}
		p := lb.parser
		p.tokens = lf.tokens
		p.file = &lf.src
		p.out = lf.p2
		p.diags = diags
		p.lazy_bodies = false
		parsed := parse_body(&p)
		if parsed == nil || p.error_count != 0 {
			ok = false
		}
		if parsed != nil {
			lb.node^ = parsed^
		}
		if lf.debug {
			t_parse = i64(time.tick_diff(t_p, time.tick_now()))
		}
	}

	// 2. Lower the body with the recorded lowering environment.
	if ok {
		t_l: time.Tick
		if lf.debug {
			t_l = time.tick_now()
		}
		l: Lower
		l.p2 = lf.p2
		l.src = &lf.src
		l.diags = diags
		l.dyn_literal_ok = lf.dyn_literal_ok
		l.using_ok = lf.using_ok
		l.privacy = lf.privacy
		lazy_take_line_index(&l, lf)
		defer lazy_give_line_index(&l, lf)
		l.out = file
		l.when_cond = lb.lower.when_cond
		l.when_neg = lb.lower.when_neg
		l.cur_proc_name = lb.lower.cur_proc_name
		l.in_where = lb.lower.in_where
		l.force_array_lit = lb.lower.force_array_lit
		l.range_counter = lb.lower.range_counter
		l.helper.diags = diags
		l.helper.defined_names = lf.defined_names
		l.helper.type_names = lf.type_names
		l.helper.value_names = lf.value_names
		l.helper.poly_scope = make([dynamic]string, len(lb.lower.poly_scope))
		copy(l.helper.poly_scope[:], lb.lower.poly_scope)
		defer delete(l.helper.poly_scope)
		l.helper.const_ints = lb.lower.const_ints
		l.helper.nested_counter = lb.lower.nested_counter
		l.expr_chunks = lf.expr_chunks
		l.expr_cur = lf.expr_cur
		l.expr_idx = lf.expr_idx
		l.expr_chunk_size = lf.expr_chunk_size
		l.stmt_chunks = lf.stmt_chunks
		l.stmt_cur = lf.stmt_cur
		l.stmt_idx = lf.stmt_idx
		l.stmt_chunk_size = lf.stmt_chunk_size
		l.type_chunks = lf.type_chunks
		l.type_cur = lf.type_cur
		l.type_idx = lf.type_idx
		l.type_chunk_size = lf.type_chunk_size
		l.call_loc_chunks = lf.call_loc_chunks
		l.call_loc_cur = lf.call_loc_cur
		l.call_loc_idx = lf.call_loc_idx
		l.call_loc_chunk_size = lf.call_loc_chunk_size
		l.arena_cur = lf.arena_cur
		l.arena_used = lf.arena_used
		l.arena_next_cap = lf.arena_next_cap
		body := lower_block_stmts(&l, lb.node, false)
		lf.expr_chunks = l.expr_chunks
		lf.expr_cur = l.expr_cur
		lf.expr_idx = l.expr_idx
		lf.expr_chunk_size = l.expr_chunk_size
		lf.stmt_chunks = l.stmt_chunks
		lf.stmt_cur = l.stmt_cur
		lf.stmt_idx = l.stmt_idx
		lf.stmt_chunk_size = l.stmt_chunk_size
		lf.type_chunks = l.type_chunks
		lf.type_cur = l.type_cur
		lf.type_idx = l.type_idx
		lf.type_chunk_size = l.type_chunk_size
		lf.call_loc_chunks = l.call_loc_chunks
		lf.call_loc_cur = l.call_loc_cur
		lf.call_loc_idx = l.call_loc_idx
		lf.call_loc_chunk_size = l.call_loc_chunk_size
		lf.arena_cur = l.arena_cur
		lf.arena_used = l.arena_used
		lf.arena_next_cap = l.arena_next_cap
		// Blocks carved during this fetch (and any decoded strings the
		// body registered) move to the Lazy_File's arena block list.
		for b in l.owned_bytes {
			append(&lf.arena_blocks, b)
		}
		if lf.debug {
			hoisted := len(l.helper.nested_consts) + len(l.helper.nested_structs) + len(l.helper.nested_enums) + len(l.helper.nested_unions) + len(l.helper.nested_distincts) + len(l.helper.nested_bit_sets) + len(l.helper.nested_simd_types) + len(l.helper.nested_procs) + len(l.helper.nested_groups)
			if hoisted != 0 {
				fmt.eprintfln("lazy: deferred body of '%s' hoisted %d nested declaration(s) (parse at %d)", l.cur_proc_name, hoisted, lb.parser.curr_token.pos)
			}
			if l.helper.nested_counter != lb.lower.nested_counter {
				fmt.eprintfln("lazy: deferred body of '%s' moved nested_counter %d -> %d", l.cur_proc_name, lb.lower.nested_counter, l.helper.nested_counter)
			}
			if l.range_counter != lb.lower.range_counter {
				fmt.eprintfln("lazy: deferred body of '%s' moved range_counter %d -> %d", l.cur_proc_name, lb.lower.range_counter, l.range_counter)
			}
		}
		if l.failed || l.p2.error_count != 0 || len(diags.items) != diag_start {
			// A lowering diagnostic is a syntax error, not a warning.
			ok = false
		} else if lf.rewrite != nil {
			// The flattening name rewrite ran before the checker; replay it
			// on the statements just lowered.
			t_r: time.Tick
			if lf.debug {
				t_r = time.tick_now()
			}
			if !lf.rewrite(lf.rewrite_ctx, file, proc_index, body, diags) {
				ok = false
			}
			if lf.debug {
				t_rewrite += i64(time.tick_diff(t_r, time.tick_now()))
			}
		}
		if ok {
			file.procs[proc_index].body = body
			file.procs[proc_index].lazy = {}
		}
		if lf.debug {
			t_lower = i64(time.tick_diff(t_l, time.tick_now()))
		}
	}

	if !ok {
		lb.failed = true
	}

	// Attribute the new diagnostics to this source file, like the eager
	// parse path does for imported files.
	for &item in diags.items[diag_start:] {
		if item.file != "" {
			continue
		}
		line, col := source.location(&lf.src, item.pos)
		item.file = strings.clone(lf.src.path, context.allocator)
		item.line = line
		item.col = col
	}
	return ok
}
