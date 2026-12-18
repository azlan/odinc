// EXPERIMENTAL: official-shaped token glue for the parser2 port.
//
// The official Odin parser (src/parser.cpp in the reference compiler) consumes
// a token stream that differs from the production lexer's:
//
//   1. newlines become `Token_Semicolon` tokens (text "\n"),
//   2. comments and `#+` file tags are real tokens,
//   3. there is a single flat TokenKind enum with ~120 entries.
//
// src/lexer2 now produces exactly that stream (the default parser2 path), and
// this file aliases its token types for the ported parser. `adapt_tokens`, the
// old converter from []lexer.Token, is kept as a reference/fallback
// (-parser2-lexer:legacy).
package parser2

import "../lexer"
import "../lexer2"
import "../source"

// Kind and Token are the official tokenizer shape, now produced directly by
// lexer2. The adapter below is kept as a reference/fallback for the old
// lexer-based path (`-parser2-lexer:legacy`).
Kind  :: lexer2.Token_Kind
Token :: lexer2.Token

is_between :: #force_inline proc(x: Kind, lo: Kind, hi: Kind) -> bool {
	return u8(x) > u8(lo) && u8(x) < u8(hi)
}

token_is_operator :: #force_inline proc(t: Kind) -> bool {
	return is_between(t, .Token__OperatorBegin, .Token__OperatorEnd)
}

token_is_keyword :: #force_inline proc(t: Kind) -> bool {
	return is_between(t, .Token__KeywordBegin, .Token__KeywordEnd)
}

token_is_literal :: #force_inline proc(t: Kind) -> bool {
	return is_between(t, .Token__LiteralBegin, .Token__LiteralEnd)
}

token_is_comparison :: #force_inline proc(t: Kind) -> bool {
	return is_between(t, .Token__ComparisonBegin, .Token__ComparisonEnd)
}

token_is_newline :: #force_inline proc(tok: Token) -> bool #no_bounds_check {
	// Byte-wise instead of a string comparison: this runs once per statement
	// boundary and string_eq is an out-of-line call in a minimal build.
	return tok.kind == .Token_Semicolon && len(tok.text) == 1 && tok.text[0] == '\n'
}

is_token_range :: proc(kind: Kind) -> bool {
	#partial switch kind {
	case .Token_Ellipsis, .Token_RangeFull, .Token_RangeHalf:
		return true
	}
	return false
}

// token_strings is the subset of the official token_strings table that the
// ported parser prints in diagnostics.
token_string :: proc(kind: Kind) -> string {
	#partial switch kind {
	case .Token_Invalid:      return "Invalid"
	case .Token_EOF:          return "EOF"
	case .Token_Comment:      return "Comment"
	case .Token_FileTag:      return "FileTag"
	case .Token_Ident:        return "identifier"
	case .Token_Integer:      return "integer"
	case .Token_Float:        return "float"
	case .Token_Imag:         return "imaginary"
	case .Token_Rune:         return "rune"
	case .Token_String:       return "string"
	case .Token_Eq:           return "="
	case .Token_Not:          return "!"
	case .Token_Hash:         return "#"
	case .Token_At:           return "@"
	case .Token_Dollar:       return "$"
	case .Token_Pointer:      return "^"
	case .Token_Question:     return "?"
	case .Token_Add:          return "+"
	case .Token_Sub:          return "-"
	case .Token_Mul:          return "*"
	case .Token_Quo:          return "/"
	case .Token_Mod:          return "%"
	case .Token_ModMod:       return "%%"
	case .Token_And:          return "&"
	case .Token_Or:           return "|"
	case .Token_Xor:          return "~"
	case .Token_AndNot:       return "&~"
	case .Token_Shl:          return "<<"
	case .Token_Shr:          return ">>"
	case .Token_CmpAnd:       return "&&"
	case .Token_CmpOr:        return "||"
	case .Token_MulMul:       return "**"
	case .Token_AddEq:        return "+="
	case .Token_SubEq:        return "-="
	case .Token_MulEq:        return "*="
	case .Token_QuoEq:        return "/="
	case .Token_ModEq:        return "%="
	case .Token_ModModEq:     return "%%="
	case .Token_AndEq:        return "&="
	case .Token_OrEq:         return "|="
	case .Token_XorEq:        return "~="
	case .Token_AndNotEq:     return "&~="
	case .Token_ShlEq:        return "<<="
	case .Token_ShrEq:        return ">>="
	case .Token_CmpAndEq:     return "&&="
	case .Token_CmpOrEq:      return "||="
	case .Token_Increment:    return "++"
	case .Token_Decrement:    return "--"
	case .Token_ArrowRight:   return "->"
	case .Token_Uninit:       return "---"
	case .Token_CmpEq:        return "=="
	case .Token_NotEq:        return "!="
	case .Token_Lt:           return "<"
	case .Token_Gt:           return ">"
	case .Token_LtEq:         return "<="
	case .Token_GtEq:         return ">="
	case .Token_OpenParen:    return "("
	case .Token_CloseParen:   return ")"
	case .Token_OpenBracket:  return "["
	case .Token_CloseBracket: return "]"
	case .Token_OpenBrace:    return "{"
	case .Token_CloseBrace:   return "}"
	case .Token_Colon:        return ":"
	case .Token_Semicolon:    return ";"
	case .Token_Period:       return "."
	case .Token_Comma:        return ","
	case .Token_Ellipsis:     return ".."
	case .Token_RangeFull:    return "..="
	case .Token_RangeHalf:    return "..<"
	case .Token_BackSlash:    return "\\"
	case .Token_import:       return "import"
	case .Token_foreign:      return "foreign"
	case .Token_package:      return "package"
	case .Token_typeid:       return "typeid"
	case .Token_when:         return "when"
	case .Token_where:        return "where"
	case .Token_if:           return "if"
	case .Token_else:         return "else"
	case .Token_for:          return "for"
	case .Token_switch:       return "switch"
	case .Token_in:           return "in"
	case .Token_not_in:       return "not_in"
	case .Token_do:           return "do"
	case .Token_case:         return "case"
	case .Token_break:        return "break"
	case .Token_continue:     return "continue"
	case .Token_fallthrough:  return "fallthrough"
	case .Token_defer:        return "defer"
	case .Token_return:       return "return"
	case .Token_proc:         return "proc"
	case .Token_struct:       return "struct"
	case .Token_union:        return "union"
	case .Token_enum:         return "enum"
	case .Token_bit_set:      return "bit_set"
	case .Token_bit_field:    return "bit_field"
	case .Token_map:          return "map"
	case .Token_dynamic:      return "dynamic"
	case .Token_auto_cast:    return "auto_cast"
	case .Token_cast:         return "cast"
	case .Token_transmute:    return "transmute"
	case .Token_distinct:     return "distinct"
	case .Token_using:        return "using"
	case .Token_context:      return "context"
	case .Token_or_else:      return "or_else"
	case .Token_or_return:    return "or_return"
	case .Token_or_break:     return "or_break"
	case .Token_or_continue:  return "or_continue"
	case .Token_asm:          return "asm"
	case .Token_matrix:       return "matrix"
	}
	return ""
}

// official_keyword classifies an identifier's text the way the official
// tokenizer does. Our lexer only knows a subset of Odin's keywords, so the
// adapter recovers the rest from the text.
//
// The dispatch is on the first byte: most identifiers leave after one switch,
// and each group only compares against the keywords sharing that byte (string
// equality checks the length first, so at most one memcmp per group usually).
official_keyword :: proc(text: string) -> Kind {
	if len(text) == 0 {
		return .Token_Ident
	}
	switch text[0] {
	case 'a':
		if text == "asm" { return .Token_asm }
		if text == "auto_cast" { return .Token_auto_cast }
	case 'b':
		if text == "break" { return .Token_break }
		if text == "bit_set" { return .Token_bit_set }
		if text == "bit_field" { return .Token_bit_field }
	case 'c':
		if text == "case" { return .Token_case }
		if text == "cast" { return .Token_cast }
		if text == "continue" { return .Token_continue }
		if text == "context" { return .Token_context }
	case 'd':
		if text == "do" { return .Token_do }
		if text == "defer" { return .Token_defer }
		if text == "dynamic" { return .Token_dynamic }
		if text == "distinct" { return .Token_distinct }
	case 'e':
		if text == "else" { return .Token_else }
		if text == "enum" { return .Token_enum }
	case 'f':
		if text == "for" { return .Token_for }
		if text == "foreign" { return .Token_foreign }
		if text == "fallthrough" { return .Token_fallthrough }
	case 'i':
		if text == "if" { return .Token_if }
		if text == "in" { return .Token_in }
		if text == "import" { return .Token_import }
	case 'm':
		if text == "map" { return .Token_map }
		if text == "matrix" { return .Token_matrix }
	case 'n':
		if text == "not_in" { return .Token_not_in }
	case 'o':
		if text == "or_else" { return .Token_or_else }
		if text == "or_break" { return .Token_or_break }
		if text == "or_return" { return .Token_or_return }
		if text == "or_continue" { return .Token_or_continue }
	case 'p':
		if text == "proc" { return .Token_proc }
		if text == "package" { return .Token_package }
	case 'r':
		if text == "return" { return .Token_return }
	case 's':
		if text == "switch" { return .Token_switch }
		if text == "struct" { return .Token_struct }
	case 't':
		if text == "typeid" { return .Token_typeid }
		if text == "transmute" { return .Token_transmute }
	case 'u':
		if text == "union" { return .Token_union }
		if text == "using" { return .Token_using }
	case 'w':
		if text == "when" { return .Token_when }
		if text == "where" { return .Token_where }
	}
	return .Token_Ident
}

// SEMICOLON_AFTER mirrors the official tokenizer's `semicolon_check` switch:
// after these tokens a newline becomes a semicolon.
SEMICOLON_AFTER :: bit_set[Kind]{
	.Token_Ident, .Token_context, .Token_typeid,
	.Token_break, .Token_continue, .Token_fallthrough, .Token_return,
	.Token_or_return, .Token_or_break, .Token_or_continue,
	.Token_Integer, .Token_Float, .Token_Imag, .Token_Rune, .Token_String,
	.Token_Uninit, .Token_Question, .Token_Pointer,
	.Token_CloseParen, .Token_CloseBracket, .Token_CloseBrace,
	.Token_Increment, .Token_Decrement, .Token_Not,
}

inserts_semicolon :: #force_inline proc(kind: Kind) -> bool {
	return kind in SEMICOLON_AFTER
}

// LEXER_KIND_TO_KIND maps the production lexer's token kinds to the official
// tokenizer's, for every kind that maps one-to-one. Identifiers (which need
// keyword classification) and the split `::`/`:=` are handled in
// map_lexer_kind before the table is consulted.
LEXER_KIND_TO_KIND := [lexer.Token_Kind]Kind{
	.Invalid                    = .Token_Invalid,
	.EOF                        = .Token_EOF,
	.Ident                      = .Token_Ident, // classified by official_keyword
	.Int_Lit                    = .Token_Integer,
	.Float_Lit                  = .Token_Float,
	.Char_Lit                   = .Token_Rune,
	.String_Lit                 = .Token_String,
	.Kw_Package                 = .Token_package,
	.Kw_Proc                    = .Token_proc,
	.Kw_Return                  = .Token_return,
	.Kw_If                      = .Token_if,
	.Kw_Else                    = .Token_else,
	.Kw_For                     = .Token_for,
	.Kw_Break                   = .Token_break,
	.Kw_Continue                = .Token_continue,
	.Kw_Defer                   = .Token_defer,
	.Kw_Switch                  = .Token_switch,
	.Kw_Case                    = .Token_case,
	.Kw_True                    = .Token_Ident,
	.Kw_False                   = .Token_Ident,
	.Kw_Nil                     = .Token_Ident,
	.Kw_Struct                  = .Token_struct,
	.Kw_Enum                    = .Token_enum,
	.Kw_Distinct                = .Token_distinct,
	.Kw_Using                   = .Token_using,
	.Kw_When                    = .Token_when,
	.Kw_Union                   = .Token_union,
	.Kw_In                      = .Token_in,
	.Kw_Not_In                  = .Token_not_in,
	.Kw_Fallthrough             = .Token_fallthrough,
	.Hash                       = .Token_Hash,
	.Dollar                     = .Token_Dollar,
	.At                         = .Token_At,
	.Question                   = .Token_Question,
	.LParen                     = .Token_OpenParen,
	.RParen                     = .Token_CloseParen,
	.LBrace                     = .Token_OpenBrace,
	.RBrace                     = .Token_CloseBrace,
	.LBracket                   = .Token_OpenBracket,
	.RBracket                   = .Token_CloseBracket,
	.Comma                      = .Token_Comma,
	.Dot                        = .Token_Period,
	.Dot_Dot                    = .Token_Ellipsis,
	.Semicolon                  = .Token_Semicolon,
	.Colon                      = .Token_Colon,
	.Arrow                      = .Token_ArrowRight,
	.Assign                     = .Token_Eq,
	.Plus                       = .Token_Add,
	.Minus                      = .Token_Sub,
	.Star                       = .Token_Mul,
	.Slash                      = .Token_Quo,
	.Percent                    = .Token_Mod,
	.Amp                        = .Token_And,
	.Pipe                       = .Token_Or,
	.Caret                      = .Token_Pointer,
	.Bang                       = .Token_Not,
	.Tilde                      = .Token_Xor,
	.Eq                         = .Token_CmpEq,
	.Ne                         = .Token_NotEq,
	.Lt                         = .Token_Lt,
	.Le                         = .Token_LtEq,
	.Gt                         = .Token_Gt,
	.Ge                         = .Token_GtEq,
	.AndAnd                     = .Token_CmpAnd,
	.OrOr                       = .Token_CmpOr,
	.Plus_Equals                = .Token_AddEq,
	.Minus_Equals               = .Token_SubEq,
	.Star_Equals                = .Token_MulEq,
	.Slash_Equals               = .Token_QuoEq,
	.Percent_Equals             = .Token_ModEq,
	.Amp_Equals                 = .Token_AndEq,
	.Pipe_Equals                = .Token_OrEq,
	.Caret_Equals               = .Token_XorEq,
	.Amp_Tilde                  = .Token_AndNot,
	.Amp_Tilde_Equals           = .Token_AndNotEq,
	.Tilde_Equals               = .Token_XorEq,
	.Lt_Lt                      = .Token_Shl,
	.Gt_Gt                      = .Token_Shr,
	.Lt_Lt_Equals               = .Token_ShlEq,
	.Gt_Gt_Equals               = .Token_ShrEq,
	.AndAnd_Equals              = .Token_CmpAndEq,
	.OrOr_Equals                = .Token_CmpOrEq,
	.Percent_Percent            = .Token_ModMod,
	.Percent_Percent_Equals     = .Token_ModModEq,
	.Colon_Colon                = .Token_Colon, // split into two tokens by the adapter
	.Colon_Equals               = .Token_Colon, // split into ':' '=' by the adapter
}

map_lexer_kind :: #force_inline proc(kind: lexer.Token_Kind, text: string) -> Kind {
	#partial switch kind {
	case .Ident:
		return official_keyword(text)
	case .Colon_Colon, .Colon_Equals:
		// Expanded by the adapter into two tokens.
		return .Token_Colon
	case:
		return LEXER_KIND_TO_KIND[kind]
	}
}

// has_significant_newline reports whether text[from:to] contains a newline
// that is not escaped by a trailing backslash (`\` line continuation). The
// lexer consumes escaped newlines as trivia, so the adapter must not insert a
// semicolon for them.
has_significant_newline :: proc(text: string, from: int, to: int) -> bool {
	i := from
	for i < to {
		c := text[i]
		if c == '\\' && i + 1 < to {
			j := i + 1
			if text[j] == '\r' {
				j += 1
			}
			if j < to && text[j] == '\n' {
				i = j + 1
				continue
			}
		}
		if c == '\n' {
			return true
		}
		i += 1
	}
	return false
}

// adapt_push appends tok to the buffer, growing it when full. Using a plain
// slice index instead of [dynamic] append keeps the hot path to a capacity
// check and a store (append_elem is a generic call that showed up hot in
// profiles of this adapter).
@(private)
adapt_push :: #force_inline proc(buf: ^[]Token, n: ^int, tok: Token) {
	if n^ >= len(buf^) {
		old := buf^
		grown := make([]Token, 2 * len(old))
		copy(grown, old)
		delete(old)
		buf^ = grown
	}
	buf^[n^] = tok
	n^ += 1
}

// adapt_flush pushes next into the stream, first emitting the newline
// semicolon owed by the previously pushed token (if any). next_line is the
// line where next *starts*.
@(private)
adapt_flush :: #force_inline proc(buf: ^[]Token, n: ^int, pending: ^Token, has_pending: ^bool, next: Token, next_line: int, text: string) {
	if has_pending^ && inserts_semicolon(pending.kind) {
		if next.kind == .Token_EOF || (next_line > int(pending.line) && has_significant_newline(text, int(pending.end), int(next.pos))) {
			adapt_push(buf, n, Token{kind = .Token_Semicolon, text = "\n", pos = pending.end, end = pending.end, line = pending.line})
		}
	}
	adapt_push(buf, n, next)
	pending^ = next
	has_pending^ = true
}

// adapt_tokens converts our lexer output into the official token stream:
// keyword classification, `::`/`:=` splitting, `..<`/`..=`/`---` merging,
// `#+` file tags, and newline-to-semicolon insertion.
//
// The returned slice is allocated with the context allocator; the caller owns
// it (`delete`).
adapt_tokens :: proc(file: ^source.File, tokens: []lexer.Token) -> []Token {
	// The buffer is fully overwritten up to the returned length, so the
	// zeroing make() would do is wasted work on multi-megabyte files.
	buf := non_zero_make([]Token, len(tokens) + len(tokens) / 4 + 16)
	n := 0

	// Semicolon insertion needs the line where the *next* token starts (our
	// lexer's Token.line is the line at the token's end), so start lines are
	// tracked while streaming instead of in a second pass.
	scan := 0
	start_line := 1

	pending: Token
	has_pending := false

	i := 0
	for i < len(tokens) {
		lt := tokens[i]
		for scan < int(lt.pos) && scan < len(file.text) {
			if file.text[scan] == '\n' {
				start_line += 1
			}
			scan += 1
		}
		text := file.text[int(lt.pos):int(lt.end)]

		// `---` (uninitialized value) is one token officially.
		if lt.kind == .Minus && i + 2 < len(tokens) &&
		   tokens[i+1].kind == .Minus && tokens[i+2].kind == .Minus &&
		   tokens[i+1].pos == lt.end && tokens[i+2].pos == tokens[i+1].end {
			adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = .Token_Uninit, text = file.text[int(lt.pos):int(tokens[i+2].end)], pos = lt.pos, end = tokens[i+2].end, line = lt.line}, start_line, file.text)
			i += 3
			continue
		}

		// `..` followed immediately by `<` or `=` is a range token officially.
		if lt.kind == .Dot_Dot {
			if i + 1 < len(tokens) {
				nt := tokens[i+1]
				if nt.pos == lt.end && (nt.kind == .Lt || nt.kind == .Assign) {
					kind := Kind.Token_RangeHalf
					if nt.kind == .Assign {
						kind = .Token_RangeFull
					}
					adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = kind, text = file.text[int(lt.pos):int(nt.end)], pos = lt.pos, end = nt.end, line = lt.line}, start_line, file.text)
					i += 2
					continue
				}
			}
			adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = .Token_Ellipsis, text = text, pos = lt.pos, end = lt.end, line = lt.line}, start_line, file.text)
			i += 1
			continue
		}

		// `#+...` at the start of a line is a file tag token officially.
		if lt.kind == .Hash && i + 1 < len(tokens) &&
		   tokens[i+1].kind == .Plus && tokens[i+1].pos == lt.end {
			at_line_start := n == 0 || buf[n-1].line < lt.line
			if at_line_start {
				j := i + 1
				end := int(tokens[j].end)
				for j + 1 < len(tokens) && tokens[j+1].line == lt.line {
					j += 1
					end = int(tokens[j].end)
				}
				adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = .Token_FileTag, text = file.text[int(lt.pos):end], pos = lt.pos, end = u32(end), line = lt.line}, start_line, file.text)
				i = j + 1
				continue
			}
		}

		#partial switch lt.kind {
		case .Colon_Colon:
			adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = .Token_Colon, text = ":", pos = lt.pos, end = lt.pos + 1, line = lt.line}, start_line, file.text)
			adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = .Token_Colon, text = ":", pos = lt.pos + 1, end = lt.end, line = lt.line}, start_line, file.text)
		case .Colon_Equals:
			adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = .Token_Colon, text = ":", pos = lt.pos, end = lt.pos + 1, line = lt.line}, start_line, file.text)
			adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = .Token_Eq, text = "=", pos = lt.pos + 1, end = lt.end, line = lt.line}, start_line, file.text)
		case:
			adapt_flush(&buf, &n, &pending, &has_pending, Token{kind = map_lexer_kind(lt.kind, text), text = text, pos = lt.pos, end = lt.end, line = lt.line}, start_line, file.text)
		}
		i += 1
	}

	// Trailing semicolon when the stream has no EOF token to trigger it.
	if has_pending && inserts_semicolon(pending.kind) {
		adapt_push(&buf, &n, Token{kind = .Token_Semicolon, text = "\n", pos = pending.end, end = pending.end, line = pending.line})
	}

	return buf[:n]
}
