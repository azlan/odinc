// EXPERIMENTAL: tests for deferred procedure bodies (lazy.odin).
package parser2

import "core:fmt"
import "core:testing"

import "../ast"
import "../diag"
import "../lexer2"
import "../source"

@(private)
lazy_parse_text :: proc(t: ^testing.T, text: string, lazy: bool) -> (p2: ^File, file: source.File, tokens: []Token, diags: diag.List, ok: bool) {
	source.file_init(&file, "test.odin", text)
	tokens = lexer2.lex_all(&file, &diags)
	p2 = new(File)
	p2^, ok = parse_official(&file, tokens, &diags, lazy)
	if !testing.expect(t, ok) {
		for item in diags.items {
			testing.expectf(t, false, "parser2 diagnostic: %s", item.message)
		}
	}
	return
}

LAZY_TEST_SOURCE :: `package test

unused :: proc(x: int) -> int {
	y := x + 1
	return y
}

main :: proc() {}
`

@(test)
test_lazy_bodies_defer_and_materialize :: proc(t: ^testing.T) {
	text := LAZY_TEST_SOURCE
	file: source.File
	diags: diag.List
	defer {
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
	source.file_init(&file, "test.odin", text)
	tokens := lexer2.lex_all(&file, &diags)
	p2 := new(File)
	p2^, _ = parse_official(&file, tokens, &diags, true)
	defer destroy_file(p2)

	// Both bodies are plain statements: they are kept as token spans.
	testing.expectf(t, len(p2.lazy_bodies) == 2, "expected 2 deferred bodies, got %d", len(p2.lazy_bodies))

	lf := lazy_file_init(p2, tokens, file)
	f, lower_ok := lower_file(p2, &file, &diags, nil, 0, nil, nil, lf)
	if !testing.expect(t, lower_ok) {
		return
	}
	defer ast.destroy_file(f)

	fetched := 0
	for &pd, i in f.procs {
		if pd.lazy.fetch == nil {
			continue
		}
		testing.expectf(t, len(pd.body) == 0, "proc %s lowered a body eagerly", pd.name)
		if !testing.expectf(t, pd.lazy.fetch(pd.lazy.ctx, f, i, pd.lazy.id, &diags), "proc %s failed to materialize", pd.name) {
			continue
		}
		if pd.name != "main" {
			testing.expectf(t, len(pd.body) > 0, "proc %s materialized an empty body", pd.name)
		}
		testing.expect(t, pd.lazy.fetch == nil)
		fetched += 1
	}
	testing.expectf(t, fetched == 2, "expected 2 materialized bodies, got %d", fetched)

	// The `unused` body is `y := x + 1; return y`.
	for pd in f.procs {
		if pd.name == "unused" {
			testing.expectf(t, len(pd.body) == 2, "expected 2 statements in 'unused', got %d", len(pd.body))
			if len(pd.body) == 2 {
				testing.expect(t, pd.body[0].kind == .Var_Decl)
				testing.expect(t, pd.body[1].kind == .Return)
			}
		}
	}
}

@(test)
test_lazy_bodies_fallback_on_sensitive_body :: proc(t: ^testing.T) {
	// Nested declarations, procedure literals, `when` and range loops have
	// parse-time side effects: those bodies stay eager.
	cases := [?]string{
		"package test\nf :: proc() { Inner :: struct { x: int } }\n",
		"package test\nf :: proc() { g := proc() {} }\n",
		"package test\nf :: proc() { when true { _ = 1 } }\n",
		"package test\nf :: proc() { for i in 0 ..< 10 { _ = i } }\n",
	}
	for text in cases {
		file: source.File
		diags: diag.List
		source.file_init(&file, "test.odin", text)
		tokens := lexer2.lex_all(&file, &diags)
		p2 := new(File)
		p2^, _ = parse_official(&file, tokens, &diags, true)
		testing.expectf(t, len(p2.lazy_bodies) == 0, "expected no deferred body for %q", text)
		destroy_file(p2)
		delete(tokens)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

@(test)
test_lazy_body_is_not_deferred_inside_a_body :: proc(t: ^testing.T) {
	// A proc literal nested in a body is parsed eagerly even when the outer
	// body is deferred: deferral only applies at file scope.
	text := "package test\n\nf :: proc() {\n\tx := 1\n}\n"
	file: source.File
	diags: diag.List
	defer {
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
	source.file_init(&file, "test.odin", text)
	tokens := lexer2.lex_all(&file, &diags)
	p2 := new(File)
	p2^, _ = parse_official(&file, tokens, &diags, true)
	defer destroy_file(p2)
	testing.expect(t, len(p2.lazy_bodies) == 1)
}

@(test)
test_lazy_body_span_typed_const :: proc(t: ^testing.T) {
	// Typed constants are nested declarations without a `::` token: the
	// deferred parse cannot hoist them, so their bodies must stay eager.
	// Switch case labels and plain statements must remain deferrable.
	scan :: proc(t: ^testing.T, body: string, want_safe: bool) {
		file: source.File
		defer source.file_destroy(&file)
		diags: diag.List
		defer diag.destroy(&diags)
		text := fmt.aprintf("package test\nmain :: proc() %s", body)
		defer delete(text)
		source.file_init(&file, "test.odin", text)
		tokens := lexer2.lex_all(&file, &diags)
		defer delete(tokens)
		open := -1
		for tok, i in tokens {
			if tok.kind == .Token_OpenBrace {
				open = i
				break
			}
		}
		if !testing.expect(t, open >= 0) {
			return
		}
		_, safe := lazy_body_span(tokens, open)
		testing.expectf(t, safe == want_safe, "expected safe=%v for body:\n%s", want_safe, body)
	}
	scan(t, `{
	V : i16 : 3329
	_ = V
}`, false)
	scan(t, `{
	x := 1
	_ = x
}`, true)
	scan(t, `{
	switch x {
	case .A:
		x = 1
	case .B:
		x = 2
	}
}`, true)
}
