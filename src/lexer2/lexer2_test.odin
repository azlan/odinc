// Unit tests for the lexer2 port of the official tokenizer.
//
// The cases pin the parts of the official token stream that differ from the
// production lexer: comment/file-tag tokens, newline semicolons, official
// number scanning and multi-line literal handling.
package lexer2

import "core:testing"

import "../diag"
import "../source"

@(private)
lex_text :: proc(text: string, diags: ^diag.List) -> []Token {
	file: source.File
	source.file_init(&file, "test.odin", text)
	tokens := lex_all(&file, diags)
	// `file` owns no copy of `text`; only its line table is allocated lazily
	// and nothing here asks for locations.
	return tokens
}

@(private)
expect_kinds :: proc(t: ^testing.T, tokens: []Token, want: []Token_Kind) {
	if !testing.expect_value(t, len(tokens), len(want)) {
		for tok in tokens {
			testing.expectf(t, false, "got %v(%q)", tok.kind, tok.text)
		}
		return
	}
	for i in 0 ..< len(want) {
		if !testing.expectf(t, tokens[i].kind == want[i], "token %d: got %v(%q), want %v", i, tokens[i].kind, tokens[i].text, want[i]) {
			return
		}
	}
}

@(test)
test_program_with_comments :: proc(t: ^testing.T) {
	text := `package main

// comment
main :: proc() -> int {
	x := 0x10 + 2
	/* nested /* block */ comment */
	return x / 2
}
`
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lex_text(text, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)

	comments := 0
	semicolons := 0
	for tok in tokens {
		if tok.kind == .Token_Comment {
			comments += 1
		}
		if tok.kind == .Token_Semicolon {
			semicolons += 1
		}
	}
	testing.expect_value(t, comments, 2)
	// package line, x line, comment/return line, closing brace line.
	testing.expect_value(t, semicolons, 4)
	testing.expect_value(t, tokens[len(tokens) - 1].kind, Token_Kind.Token_EOF)
}

@(test)
test_semicolon_insertion :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		want: []Token_Kind,
	}{
		{
			"x := 1\ny := 2",
			{.Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Semicolon,
			 .Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Semicolon, .Token_EOF},
		},
		// A binary operator suppresses the semicolon.
		{
			"x := 1 +\n2",
			{.Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Add, .Token_Integer, .Token_Semicolon, .Token_EOF},
		},
		// `return` can end a statement.
		{
			"return\n1",
			{.Token_return, .Token_Semicolon, .Token_Integer, .Token_Semicolon, .Token_EOF},
		},
		// An explicit semicolon is a token too.
		{
			"a; b",
			{.Token_Ident, .Token_Semicolon, .Token_Ident, .Token_Semicolon, .Token_EOF},
		},
		// A line comment preserves the pending semicolon.
		{
			"x := 1 // c",
			{.Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Comment, .Token_Semicolon, .Token_EOF},
		},
		// A block comment that contains the newline swallows it: no semicolon.
		{
			"x := 1 /* c\n */ y := 2",
			{.Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Comment,
			 .Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Semicolon, .Token_EOF},
		},
		// ... but a newline after the comment still inserts one.
		{
			"x := 1 /* c\n */\ny := 2",
			{.Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Comment, .Token_Semicolon,
			 .Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Semicolon, .Token_EOF},
		},
	}
	for c, i in cases {
		diags: diag.List
		tokens := lex_text(c.text, &diags)
		testing.expectf(t, len(diags.items) == 0, "case %d: unexpected diagnostics", i)
		expect_kinds(t, tokens, c.want)
		delete(tokens)
		diag.destroy(&diags)
	}
}

@(test)
test_numbers :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		want: []struct {
			kind: Token_Kind,
			text: string,
		},
	}{
		{"0b1010", {{.Token_Integer, "0b1010"}}},
		{"0o77", {{.Token_Integer, "0o77"}}},
		{"0d99", {{.Token_Integer, "0d99"}}},
		{"0z1A", {{.Token_Integer, "0z1A"}}},
		{"0x1F", {{.Token_Integer, "0x1F"}}},
		{"0h3F800000", {{.Token_Float, "0h3F800000"}}},
		{"1_000_000", {{.Token_Integer, "1_000_000"}}},
		{"1.5", {{.Token_Float, "1.5"}}},
		{".5", {{.Token_Float, ".5"}}},
		{"1e10", {{.Token_Float, "1e10"}}},
		{"1.5e-3", {{.Token_Float, "1.5e-3"}}},
		{"1i", {{.Token_Imag, "1i"}}},
		{"1.5j", {{.Token_Imag, "1.5j"}}},
		{"1..2", {{.Token_Integer, "1"}, {.Token_Ellipsis, ".."}, {.Token_Integer, "2"}}},
		{"123abc", {{.Token_Integer, "123"}, {.Token_Ident, "abc"}}},
		{"0xffi", {{.Token_Integer, "0xff"}, {.Token_Ident, "i"}}},
	}
	for c, i in cases {
		diags: diag.List
		tokens := lex_text(c.text, &diags)
		// A trailing [Semicolon,] EOF always follows the interesting tokens.
		if !testing.expectf(t, len(tokens) >= len(c.want) + 1, "case %d (%s): got %d tokens", i, c.text, len(tokens)) {
			delete(tokens)
			diag.destroy(&diags)
			continue
		}
		for w, j in c.want {
			testing.expectf(t, tokens[j].kind == w.kind, "case %d (%s) token %d: kind %v, want %v", i, c.text, j, tokens[j].kind, w.kind)
			testing.expectf(t, tokens[j].text == w.text, "case %d (%s) token %d: text %q, want %q", i, c.text, j, tokens[j].text, w.text)
		}
		testing.expectf(t, tokens[len(tokens) - 1].kind == .Token_EOF, "case %d (%s): missing EOF", i, c.text)
		delete(tokens)
		diag.destroy(&diags)
	}
}

@(test)
test_strings_and_runes :: proc(t: ^testing.T) {
	ok_cases := []struct {
		text: string,
		kind: Token_Kind,
	}{
		{`"hello"`, .Token_String},
		{`"a\nb\t\x41\u0041\U00000041"`, .Token_String},
		{"`raw \\n string`", .Token_String},
		{`'a'`, .Token_Rune},
		{`'\n'`, .Token_Rune},
		{`'\x41'`, .Token_Rune},
		{`'é'`, .Token_Rune},
	}
	for c, i in ok_cases {
		diags: diag.List
		tokens := lex_text(c.text, &diags)
		testing.expectf(t, len(diags.items) == 0, "case %d (%s): unexpected diagnostics", i, c.text)
		testing.expectf(t, len(tokens) >= 1 && tokens[0].kind == c.kind, "case %d (%s): wrong first token", i, c.text)
		delete(tokens)
		diag.destroy(&diags)
	}

	// Multi-line literals are a single token whose `line` is the start line.
	{
		diags: diag.List
		tokens := lex_text("x := \"\"\"a\nb\"\"\"\ny := 1", &diags)
		testing.expect_value(t, len(diags.items), 0)
		testing.expect_value(t, tokens[3].kind, Token_Kind.Token_String)
		testing.expect_value(t, tokens[3].line, 1)
		delete(tokens)
		diag.destroy(&diags)
	}

	// Malformed literals still produce the official token kind, with errors.
	bad_cases := []string{
		`''`, `'ab'`, `'\q'`, `"unterminated`, "`unterminated",
	}
	for c in bad_cases {
		diags: diag.List
		tokens := lex_text(c, &diags)
		testing.expectf(t, len(diags.items) > 0, "case %s: expected a diagnostic", c)
		delete(tokens)
		diag.destroy(&diags)
	}
}

@(test)
test_comments_and_file_tags :: proc(t: ^testing.T) {
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lex_text(`#+build linux
#! shebang
// line
/* block /* nested */ */
package main`, &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	want := []struct {
		kind: Token_Kind,
		text: string,
	}{
		{.Token_FileTag, "#+build linux"},
		{.Token_Comment, "#! shebang"},
		{.Token_Comment, "// line"},
		{.Token_Comment, "/* block /* nested */ */"},
		{.Token_package, "package"},
		{.Token_Ident, "main"},
		{.Token_Semicolon, "\n"},
		{.Token_EOF, ""},
	}
	if !testing.expect_value(t, len(tokens), len(want)) {
		return
	}
	for w, i in want {
		testing.expect_value(t, tokens[i].kind, w.kind)
		testing.expect_value(t, tokens[i].text, w.text)
	}
}

@(test)
test_file_tag_stops_at_comment :: proc(t: ^testing.T) {
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lex_text("#+build linux // hi\npackage p", &diags)
	defer delete(tokens)

	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, len(tokens), 6)
	testing.expect_value(t, tokens[0].kind, Token_Kind.Token_FileTag)
	// The official tokenizer stops the tag at `/` and keeps the space.
	testing.expect_value(t, tokens[0].text, "#+build linux ")
	testing.expect_value(t, tokens[1].kind, Token_Kind.Token_Comment)
	testing.expect_value(t, tokens[1].text, "// hi")
}

@(test)
test_operators :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		kind: Token_Kind,
	}{
		{"=", .Token_Eq}, {"!", .Token_Not}, {"#", .Token_Hash}, {"@", .Token_At},
		{"$", .Token_Dollar}, {"^", .Token_Pointer}, {"?", .Token_Question},
		{"+", .Token_Add}, {"-", .Token_Sub}, {"*", .Token_Mul}, {"/", .Token_Quo},
		{"%", .Token_Mod}, {"%%", .Token_ModMod}, {"&", .Token_And}, {"|", .Token_Or},
		{"~", .Token_Xor}, {"&~", .Token_AndNot}, {"<<", .Token_Shl}, {">>", .Token_Shr},
		{"&&", .Token_CmpAnd}, {"||", .Token_CmpOr}, {"**", .Token_MulMul},
		{"+=", .Token_AddEq}, {"-=", .Token_SubEq}, {"*=", .Token_MulEq}, {"/=", .Token_QuoEq},
		{"%=", .Token_ModEq}, {"%%=", .Token_ModModEq}, {"&=", .Token_AndEq}, {"|=", .Token_OrEq},
		{"~=", .Token_XorEq}, {"&~=", .Token_AndNotEq}, {"<<=", .Token_ShlEq}, {">>=", .Token_ShrEq},
		{"&&=", .Token_CmpAndEq}, {"||=", .Token_CmpOrEq},
		{"++", .Token_Increment}, {"--", .Token_Decrement}, {"->", .Token_ArrowRight}, {"---", .Token_Uninit},
		{"==", .Token_CmpEq}, {"!=", .Token_NotEq}, {"<", .Token_Lt}, {">", .Token_Gt},
		{"<=", .Token_LtEq}, {">=", .Token_GtEq},
		{"(", .Token_OpenParen}, {")", .Token_CloseParen}, {"[", .Token_OpenBracket},
		{"]", .Token_CloseBracket}, {"{", .Token_OpenBrace}, {"}", .Token_CloseBrace},
		{":", .Token_Colon}, {";", .Token_Semicolon}, {".", .Token_Period}, {",", .Token_Comma},
		{"..", .Token_Ellipsis}, {"..=", .Token_RangeFull}, {"..<", .Token_RangeHalf},
	}
	for c, i in cases {
		diags: diag.List
		tokens := lex_text(c.text, &diags)
		testing.expectf(t, len(diags.items) == 0, "case %d (%s): unexpected diagnostics", i, c.text)
		testing.expectf(t, len(tokens) >= 1 && tokens[0].kind == c.kind,
			"case %d (%s): got %v, want %v", i, c.text, tokens[0].kind, c.kind)
		delete(tokens)
		diag.destroy(&diags)
	}
}

@(test)
test_keywords :: proc(t: ^testing.T) {
	keywords := []struct {
		text: string,
		kind: Token_Kind,
	}{
		{"notin", .Token_not_in}, {"not_in", .Token_not_in}, {"matrix", .Token_matrix},
		{"auto_cast", .Token_auto_cast}, {"bit_field", .Token_bit_field},
		{"or_continue", .Token_or_continue}, {"fallthrough", .Token_fallthrough},
	}
	for c, i in keywords {
		diags: diag.List
		tokens := lex_text(c.text, &diags)
		testing.expectf(t, tokens[0].kind == c.kind, "case %d (%s): got %v", i, c.text, tokens[0].kind)
		// `notin` is the legacy spelling and reports a suggestion.
		if c.text == "notin" {
			testing.expect_value(t, len(diags.items), 1)
		} else {
			testing.expect_value(t, len(diags.items), 0)
		}
		delete(tokens)
		diag.destroy(&diags)
	}
}

@(test)
test_line_continuation :: proc(t: ^testing.T) {
	diags: diag.List
	defer diag.destroy(&diags)
	// The backslash itself is never a token: it is consumed and the next token
	// is returned in its place.
	tokens := lex_text("x := 1 + \\\n2", &diags)
	defer delete(tokens)
	testing.expect_value(t, len(diags.items), 0)
	want := []Token_Kind{
		.Token_Ident, .Token_Colon, .Token_Eq, .Token_Integer, .Token_Add, .Token_Integer,
		.Token_Semicolon, .Token_EOF,
	}
	expect_kinds(t, tokens, want)
}

@(test)
test_bom_is_ignored :: proc(t: ^testing.T) {
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lex_text("\xEF\xBB\xBFpackage main", &diags)
	defer delete(tokens)
	testing.expect_value(t, len(diags.items), 0)
	testing.expect_value(t, tokens[0].kind, Token_Kind.Token_package)
}
