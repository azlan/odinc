package lexer

import "core:testing"
import "core:math"
import "../source"
import "../diag"

@(test)
test_lex_subset_program :: proc(t: ^testing.T) {
	text := `package main
// comment
main :: proc() -> int {
	x := 0x10 + 2
	/* nested /* block */ comment */
	return x / 2
}`
	file: source.File
	source.file_init(&file, "test.odin", text)
	defer source.file_destroy(&file)

	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)

	want := []Token_Kind{
		.Kw_Package, .Ident,
		.Ident, .Colon_Colon, .Kw_Proc, .LParen, .RParen, .Arrow, .Ident, .LBrace,
		.Ident, .Colon_Equals, .Int_Lit, .Plus, .Int_Lit,
		.Kw_Return, .Ident, .Slash, .Int_Lit,
		.RBrace, .EOF,
	}
	if !testing.expect_value(t, len(tokens), len(want)) {
		return
	}
	for i in 0 ..< len(want) {
		if !testing.expect_value(t, tokens[i].kind, want[i]) {
			return
		}
	}
	testing.expect_value(t, tokens[2].kind, Token_Kind.Ident)
	testing.expect_value(t, tokens[12].num.int.value, u64(0x10))
	testing.expect_value(t, tokens[14].num.int.value, u64(2))
}

@(test)
test_lex_integer_bases :: proc(t: ^testing.T) {
	text := "0b1010 0o17 0xff 1_000_000 42"
	file: source.File
	source.file_init(&file, "numbers.odin", text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	want := []u64{10, 15, 255, 1_000_000, 42}
	idx := 0
	for tok in tokens {
		if tok.kind == .Int_Lit {
			if idx < len(want) {
				testing.expect_value(t, tok.num.int.value, want[idx])
			}
			idx += 1
		}
	}
	testing.expect_value(t, idx, len(want))
}

@(test)
test_lex_float_literals :: proc(t: ^testing.T) {
	text := "1.5 0.0 123. 1e3 1.5e-2 2E+4 42 0xff 1.foo"
	file: source.File
	source.file_init(&file, "floats.odin", text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	want_kinds := []Token_Kind{
		.Float_Lit, .Float_Lit, .Float_Lit, .Float_Lit, .Float_Lit, .Float_Lit,
		.Int_Lit, .Int_Lit, .Int_Lit, .Dot, .Ident, .EOF,
	}
	if !testing.expect_value(t, len(tokens), len(want_kinds)) {
		return
	}
	for i in 0 ..< len(want_kinds) {
		if !testing.expect_value(t, tokens[i].kind, want_kinds[i]) {
			return
		}
	}
	want_values := []f64{1.5, 0.0, 123.0, 1000.0, 0.015, 20000.0}
	for i in 0 ..< len(want_values) {
		if !testing.expect(t, math.abs(tokens[i].num.float.value - want_values[i]) < 1e-9) {
			return
		}
	}
	testing.expect_value(t, tokens[6].num.int.value, u64(42))
	testing.expect_value(t, tokens[7].num.int.value, u64(255))
	testing.expect_value(t, tokens[8].num.int.value, u64(1))
}

@(test)
test_lex_errors :: proc(t: ^testing.T) {
	file: source.File
	source.file_init(&file, "bad.odin", "0x 123abc @")
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	// 0x has no digits and 123abc has a decimal-invalid digit; @ lexes as At.
	testing.expect_value(t, len(diags.items), 2)
	testing.expect_value(t, tokens[len(tokens) - 2].kind, Token_Kind.At)
	testing.expect_value(t, tokens[len(tokens) - 1].kind, Token_Kind.EOF)
}

@(test)
test_lex_operators_and_lines :: proc(t: ^testing.T) {
	text := "if a == b && c != d || !e { x += 1; y -= 2; z *= 3 }\nreturn true"
	file: source.File
	source.file_init(&file, "ops.odin", text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	want := []Token_Kind{
		.Kw_If, .Ident, .Eq, .Ident, .AndAnd, .Ident, .Ne, .Ident, .OrOr, .Bang, .Ident,
		.LBrace, .Ident, .Plus_Equals, .Int_Lit, .Semicolon,
		.Ident, .Minus_Equals, .Int_Lit, .Semicolon,
		.Ident, .Star_Equals, .Int_Lit, .RBrace,
		.Kw_Return, .Kw_True, .EOF,
	}
	if !testing.expect_value(t, len(tokens), len(want)) {
		return
	}
	for i in 0 ..< len(want) {
		if !testing.expect_value(t, tokens[i].kind, want[i]) {
			return
		}
	}
	testing.expect_value(t, tokens[0].line, 1)
	testing.expect_value(t, tokens[24].kind, Token_Kind.Kw_Return)
	testing.expect_value(t, tokens[24].line, 2)
}

@(test)
test_lex_dot_and_dot_dot :: proc(t: ^testing.T) {
	text := ".. . x.y"
	file: source.File
	source.file_init(&file, "dots.odin", text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	want := []Token_Kind{.Dot_Dot, .Dot, .Ident, .Dot, .Ident, .EOF}
	if !testing.expect_value(t, len(tokens), len(want)) {
		return
	}
	for i in 0 ..< len(want) {
		if !testing.expect_value(t, tokens[i].kind, want[i]) {
			return
		}
	}
	testing.expect_value(t, token_kind_name(.Dot_Dot), "'..'")
	testing.expect_value(t, token_kind_name(.Dot), "'.'")
}

@(test)
test_lex_defer_keyword :: proc(t: ^testing.T) {
	text := "defer f() { }"
	file: source.File
	source.file_init(&file, "defer.odin", text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	want := []Token_Kind{.Kw_Defer, .Ident, .LParen, .RParen, .LBrace, .RBrace, .EOF}
	if !testing.expect_value(t, len(tokens), len(want)) {
		return
	}
	for i in 0 ..< len(want) {
		if !testing.expect_value(t, tokens[i].kind, want[i]) {
			return
		}
	}
	testing.expect_value(t, token_kind_name(.Kw_Defer), "'defer'")
}

@(test)
test_lex_switch_keywords :: proc(t: ^testing.T) {
	text := "switch x { case 1: return 0 case: break }"
	file: source.File
	source.file_init(&file, "switch.odin", text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	want := []Token_Kind{
		.Kw_Switch, .Ident, .LBrace, .Kw_Case, .Int_Lit, .Colon, .Kw_Return, .Int_Lit,
		.Kw_Case, .Colon, .Kw_Break, .RBrace, .EOF,
	}
	if !testing.expect_value(t, len(tokens), len(want)) {
		return
	}
	for i in 0 ..< len(want) {
		if !testing.expect_value(t, tokens[i].kind, want[i]) {
			return
		}
	}
	testing.expect_value(t, token_kind_name(.Kw_Switch), "'switch'")
	testing.expect_value(t, token_kind_name(.Kw_Case), "'case'")
}

@(test)
test_lex_nil_keyword :: proc(t: ^testing.T) {
	text := "nil x nilly"
	file: source.File
	source.file_init(&file, "nil.odin", text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lex_all(&file, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	want := []Token_Kind{.Kw_Nil, .Ident, .Ident, .EOF}
	if !testing.expect_value(t, len(tokens), len(want)) {
		return
	}
	for i in 0 ..< len(want) {
		if !testing.expect_value(t, tokens[i].kind, want[i]) {
			return
		}
	}
	testing.expect_value(t, token_kind_name(.Kw_Nil), "'nil'")
}

@(test)
test_lex_literal_at_matches_full_pass :: proc(t: ^testing.T) {
	// lex_literal_at re-scans a single token for parser2 lowering; it must
	// produce exactly the token the full pass produced at that position.
	text := `package test
A :: 0x1F
B :: 1_000
C :: 1.5e3
D :: 0h3F80
E :: 'a'
F :: '\n'
G :: "hi\n"
H :: ` + "`raw`" + `
I :: 2i
J :: 1.5j
K :: true
`
	file: source.File
	source.file_init(&file, "test.odin", text)
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lex_all(&file, &diags)
	defer delete(tokens)
	testing.expect_value(t, len(diags.items), 0)

	for tok in tokens {
		if tok.kind == .EOF {
			break
		}
		one := lex_literal_at(&file, &diags, int(tok.pos))
		testing.expect_value(t, one.kind, tok.kind)
		testing.expect_value(t, one.end, tok.end)
		testing.expect_value(t, one.num.int.value, tok.num.int.value)
		testing.expect_value(t, one.num.int.hi, tok.num.int.hi)
		testing.expect_value(t, one.flags & {.Int_Overflow} != {}, tok.flags & {.Int_Overflow} != {})
		testing.expect_value(t, one.num.float.value, tok.num.float.value)
		testing.expect_value(t, one.num.float.bits, tok.num.float.bits)
		testing.expect_value(t, one.float_ndigits, tok.float_ndigits)
		testing.expect_value(t, one.flags & {.Imaginary} != {}, tok.flags & {.Imaginary} != {})
		testing.expect_value(t, one.imag_component, tok.imag_component)
	}
	testing.expect_value(t, len(diags.items), 0)
}
