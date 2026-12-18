// Deferred procedure bodies for the production parser.
//
// Sema only checks procedures reachable from the program's roots, but the
// parser builds every body up front. This module keeps a body as a token span
// when a cheap token scan proves that deferring it is safe, and parses it on
// demand when the checker's reachability analysis asks for it (via
// ast.Lazy_Body_Hook, the same contract parser2's lazy.odin implements).
//
// Safety rule: a body is deferred only when it contains nothing whose parse
// mutates state outside the body itself: nested declarations (`::`, proc and
// type-decl keywords), `when` branch selection, attributes and `#` directives.
// Bodies with any of those are parsed eagerly, exactly as before, so the
// deferred parse can reproduce the eager AST from the recorded parser state.
package parser

import "../ast"
import "../diag"
import "../lexer"
import "../source"

// lazy_bodies_enabled is set by the driver. Off by default: tests and tools
// that parse without retaining the source keep the eager path.
lazy_bodies_enabled: bool

// Lazy_Body_Rewrite replays the package-flattening rewrite on a body that was
// parsed after the rewrite pass ran. Installed by src/packages.
Lazy_Body_Rewrite :: proc(ctx: rawptr, file: ^ast.File, proc_index: int, stmts: []^ast.Stmt, diags: ^diag.List) -> bool

// Lazy_Body is one deferred procedure body: the parser state at its opening
// brace, plus the tail state parse_proc_tail would have restored after it.
Lazy_Body :: struct {
	p:                Parser,
	done:             bool,
	failed:           bool,
	close_pos:        int,
	saved_poly_scope: [dynamic]string,
}

// Lazy_File owns everything a deferred body still needs after the file parse:
// the token stream, a copy of the source file and the parser's allocation
// state. It is shared by every deferred body of one file and referenced from
// ast.Proc.lazy.ctx.
Lazy_File :: struct {
	// p carries the state that keeps growing as bodies are materialized:
	// the AST chunk allocators and the owned-slice lists. After the file
	// parse it mirrors the slices handed to ast.File; every fetch writes its
	// growth back to the file.
	p:      Parser,
	src:    source.File,
	tokens: []lexer.Token,
	bodies: [dynamic]^Lazy_Body,
	// rewrite replays the late package rewrite on materialized statements.
	rewrite_ctx: rawptr,
	rewrite:     Lazy_Body_Rewrite,
}

// lazy_files keeps deferred state alive: bodies are materialized while sema
// runs, long after the owning ast.File was merged and destroyed. The process
// is short-lived (one check/build), so the state is released at exit; the
// incremental daemon disables lazy bodies instead.
@(private)
lazy_files: [dynamic]^Lazy_File

lazy_create :: proc() -> ^Lazy_File {
	lf := new(Lazy_File)
	append_fast(&lazy_files, lf)
	return lf
}

// lazy_discard frees a lazy state that ended up with no deferred bodies.
lazy_discard :: proc(lf: ^Lazy_File) #no_bounds_check {
	if lf == nil {
		return
	}
	for i in 0 ..< len(lazy_files) {
		if lazy_files[i] == lf {
			lazy_files[i] = lazy_files[len(lazy_files) - 1]
			resize(&lazy_files, len(lazy_files) - 1)
			break
		}
	}
	free(lf)
}

// lazy_release_all frees every retained lazy state. Callers must have
// finished checking the AST that references it.
lazy_release_all :: proc() {
	for lf in lazy_files {
		for lb in lf.bodies {
			delete(lb.saved_poly_scope)
			free(lb)
		}
		delete(lf.bodies)
		delete(lf.tokens)
		source.file_destroy(&lf.src)
		free(lf)
	}
	clear(&lazy_files)
}

// One class per token kind for the deferral safety scan: 0 = irrelevant,
// 1 = '{', 2 = '}', 3 = unsafe, 4 = identifier. The unsafe kinds carry
// parse-time side effects outside the body (nested declaration hoisting,
// branch selection, directive state) or state that the deferred parse could
// not reproduce.
@(private)
UNSAFE_TOKEN_KINDS :: []lexer.Token_Kind{
	.Colon_Colon, .Kw_Proc, .Kw_When, .Kw_Struct, .Kw_Enum,
	.Kw_Union, .Kw_Distinct, .Kw_Using, .Hash, .At,
}

@(private)
LAZY_CLASS: [lexer.Token_Kind]u8

@(init)
lazy_class_init :: proc "contextless" () {
	LAZY_CLASS[lexer.Token_Kind.LBrace] = 1
	LAZY_CLASS[lexer.Token_Kind.RBrace] = 2
	LAZY_CLASS[lexer.Token_Kind.Ident] = 4
	for k in UNSAFE_TOKEN_KINDS {
		LAZY_CLASS[k] = 3
	}
}

// lazy_typed_const_scan mirrors parser.typed_const_scan: starting just after
// an `Ident :`, it reports whether a second `:` at the same bracket depth
// follows before the statement ends. A typed constant declaration
// (`NAME: TYPE: value`) becomes a nested declaration marker without any `::`
// token, so the token-class scan alone lets it through - but a deferred parse
// cannot reproduce the nested declaration bookkeeping (the lists are moved
// into the file and freed before bodies are fetched). Such bodies stay eager.
@(private)
lazy_typed_const_scan :: proc(tokens: []lexer.Token, start: int) -> bool #no_bounds_check {
	depth := 0
	for i in start ..< len(tokens) {
		#partial switch tokens[i].kind {
		case .LParen, .LBracket, .LBrace:
			depth += 1
		case .RParen, .RBracket:
			depth -= 1
			if depth < 0 { return false }
		case .RBrace:
			if depth == 0 { return false }
			depth -= 1
		case .Colon:
			if depth == 0 { return true }
		case .Assign, .Semicolon, .EOF, .Colon_Colon, .Colon_Equals:
			if depth == 0 { return false }
		// Statement-start keywords cannot appear inside a type expression,
		// so a pending `Ident :` before one was a switch case label or a
		// loop label, not a typed constant. Stopping keeps those bodies
		// deferrable.
		case .Kw_Case, .Kw_Return, .Kw_If, .Kw_Else, .Kw_For, .Kw_Switch,
		     .Kw_When, .Kw_Defer, .Kw_Break, .Kw_Continue, .Kw_Fallthrough:
			if depth == 0 { return false }
		case:
		}
	}
	return false
}

// lazy_body_span returns the index of the closing brace matching the opening
// brace at open_index and whether the body is safe to defer. Braces are
// balanced in the token stream (braces inside strings and comments belong to
// those tokens), so a depth count is exact.
lazy_body_span :: proc(file: ^source.File, tokens: []lexer.Token, open_index: int) -> (close_index: int, safe: bool) #no_bounds_check {
	depth := 0
	for i in open_index ..< len(tokens) {
		kind := tokens[i].kind
		if kind == .Ident && i + 1 < len(tokens) && tokens[i + 1].kind == .Colon && lazy_typed_const_scan(tokens, i + 2) {
			return 0, false
		}
		switch LAZY_CLASS[kind] {
		case 0:
		case 1:
			depth += 1
		case 2:
			depth -= 1
			if depth == 0 {
				return i, true
			}
		case 3:
			return 0, false
		case 4:
			ln := int(tokens[i].end) - int(tokens[i].pos)
			if ln == 7 || ln == 6 {
				nm := text_of(file, tokens[i])
				if nm == "foreign" || nm == "import" {
					return 0, false
				}
			}
		}
	}
	return 0, false
}

// lazy_defer_body is called with p.at on the opening brace of a procedure
// body. On success it consumes the whole body from the token stream, records
// the parser state for the on-demand pass and returns the placeholder body.
lazy_defer_body :: proc(p: ^Parser, file: ^source.File) -> (close_pos: int, id: int, ok: bool) {
	lf := p.lazy
	if lf == nil {
		return 0, 0, false
	}
	open_index := p.at
	close_index, safe := lazy_body_span(file, p.tokens, open_index)
	if !safe {
		return 0, 0, false
	}
	lb := new(Lazy_Body)
	lb.p = p^
	lb.close_pos = int(p.tokens[close_index].pos)
	id = len(lf.bodies)
	append_fast(&lf.bodies, lb)
	p.at = close_index + 1
	return lb.close_pos, id, true
}

// lazy_fetch materializes body `id` into file.procs[proc_index]. It is the
// ast.Lazy_Body_Fetch callback stored on the proc.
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
	diag_start := len(diags.items)

	p := lb.p
	p.diags = diags
	p.lazy = nil
	// File-level parser state that is consumed or freed after the parse.
	p.when_frames = nil
	// Nested declaration lists were moved into the file and freed after the
	// parse; deferred bodies cannot add to them (the safety scan rejected
	// `::` and declaration keywords), so start from empty.
	p.nested_procs = nil
	p.nested_groups = nil
	p.nested_consts = nil
	p.nested_structs = nil
	p.nested_enums = nil
	p.nested_unions = nil
	p.nested_distincts = nil
	p.nested_bit_sets = nil
	p.nested_simd_types = nil
	p.nested_globals = nil
	// Allocation state is shared across fetches: take the live value so a
	// body never reuses chunks another body already filled.
	p.expr_chunks = lf.p.expr_chunks
	p.expr_cur = lf.p.expr_cur
	p.expr_idx = lf.p.expr_idx
	p.stmt_chunks = lf.p.stmt_chunks
	p.stmt_cur = lf.p.stmt_cur
	p.stmt_idx = lf.p.stmt_idx
	p.type_chunks = lf.p.type_chunks
	p.type_cur = lf.p.type_cur
	p.type_idx = lf.p.type_idx
	p.call_loc_chunks = lf.p.call_loc_chunks
	p.call_loc_cur = lf.p.call_loc_cur
	p.call_loc_idx = lf.p.call_loc_idx
	p.owned_stmts = lf.p.owned_stmts
	p.owned_types = lf.p.owned_types
	p.owned_bytes = lf.p.owned_bytes
	p.range_counter = lf.p.range_counter
	p.iter_counter = lf.p.iter_counter

	body, close_pos, ok := parse_block(&p, &lf.src)

	lf.p.expr_chunks = p.expr_chunks
	lf.p.expr_cur = p.expr_cur
	lf.p.expr_idx = p.expr_idx
	lf.p.stmt_chunks = p.stmt_chunks
	lf.p.stmt_cur = p.stmt_cur
	lf.p.stmt_idx = p.stmt_idx
	lf.p.type_chunks = p.type_chunks
	lf.p.type_cur = p.type_cur
	lf.p.type_idx = p.type_idx
	lf.p.call_loc_chunks = p.call_loc_chunks
	lf.p.call_loc_cur = p.call_loc_cur
	lf.p.call_loc_idx = p.call_loc_idx
	lf.p.owned_stmts = p.owned_stmts
	lf.p.owned_types = p.owned_types
	lf.p.owned_bytes = p.owned_bytes
	lf.p.range_counter = p.range_counter
	lf.p.iter_counter = p.iter_counter

	if !ok || p.failed {
		lb.failed = true
		return false
	}
	// parse_proc_tail's tail, replayed: no nested declaration can exist in a
	// deferred body (the safety scan rejected those), so the poly-scope
	// bookkeeping is just the restore.
	delete(p.poly_scope)
	p.poly_scope = lb.saved_poly_scope

	fp := &file.procs[proc_index]
	fp.body = body
	fp.end_pos = close_pos
	fp.lazy = {}
	// Publish the allocator growth so ast.destroy_file still sees every
	// chunk exactly once.
	file.expr_chunks = lf.p.expr_chunks[:]
	file.stmt_chunks = lf.p.stmt_chunks[:]
	file.type_chunks = lf.p.type_chunks[:]
	file.call_loc_chunks = lf.p.call_loc_chunks[:]
	file.stmts_owned = lf.p.owned_stmts[:]
	file.types_owned = lf.p.owned_types[:]
	file.owned_bytes = lf.p.owned_bytes[:]

	if lf.rewrite != nil {
		if !lf.rewrite(lf.rewrite_ctx, file, proc_index, body, diags) {
			lb.failed = true
			return false
		}
	}

	// Attribute new diagnostics to this source file, like the eager parse
	// path does for imported files.
	for &item in diags.items[diag_start:] {
		if item.file != "" {
			continue
		}
		line, col := source.location(&lf.src, item.pos)
		item.file = lf.src.path
		item.line = line
		item.col = col
	}
	return true
}
