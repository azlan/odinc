// EXPERIMENTAL: token adapter for the official-parser port.
//
// The official Odin parser (src/parser.cpp in the reference compiler) works on
// a token stream that differs from ours in three important ways:
//
//   1. newlines become `Token_Semicolon` tokens (text "\n"),
//   2. comments and `#+` file tags are real tokens,
//   3. there is a single flat TokenKind enum with ~120 entries.
//
// Rather than changing our lexer (which the default pipeline depends on), this
// package adapts `[]lexer.Token` into the official token stream shape. The
// adapter is intentionally a one-way, allocation-local layer: it is thrown
// away after parsing.
package parser2

import "../lexer"
import "../source"

// TokenKind mirrors the official tokenizer's TokenKind list (src/tokenizer.cpp
// TOKEN_KINDS) so the ported parser code can be compared line-by-line with the
// C++ original. Range markers (_LiteralBegin, _OperatorBegin, ...) are kept
// because the official parser uses gb_is_between on them.
Kind :: enum u8 {
	Token_Invalid,
	Token_EOF,
	Token_Comment,
	Token_FileTag,

	Token__LiteralBegin,
	Token_Ident,
	Token_Integer,
	Token_Float,
	Token_Imag,
	Token_Rune,
	Token_String,
	Token__LiteralEnd,

	Token__OperatorBegin,
	Token_Eq,
	Token_Not,
	Token_Hash,
	Token_At,
	Token_Dollar,
	Token_Pointer,
	Token_Question,
	Token_Add,
	Token_Sub,
	Token_Mul,
	Token_Quo,
	Token_Mod,
	Token_ModMod,
	Token_And,
	Token_Or,
	Token_Xor,
	Token_AndNot,
	Token_Shl,
	Token_Shr,
	Token_CmpAnd,
	Token_CmpOr,
	Token_MulMul,

	Token__AssignOpBegin,
	Token_AddEq,
	Token_SubEq,
	Token_MulEq,
	Token_QuoEq,
	Token_ModEq,
	Token_ModModEq,
	Token_AndEq,
	Token_OrEq,
	Token_XorEq,
	Token_AndNotEq,
	Token_ShlEq,
	Token_ShrEq,
	Token_CmpAndEq,
	Token_CmpOrEq,
	Token__AssignOpEnd,

	Token_Increment,
	Token_Decrement,
	Token_ArrowRight,
	Token_Uninit,

	Token__ComparisonBegin,
	Token_CmpEq,
	Token_NotEq,
	Token_Lt,
	Token_Gt,
	Token_LtEq,
	Token_GtEq,
	Token__ComparisonEnd,

	Token_OpenParen,
	Token_CloseParen,
	Token_OpenBracket,
	Token_CloseBracket,
	Token_OpenBrace,
	Token_CloseBrace,
	Token_Colon,
	Token_Semicolon,
	Token_Period,
	Token_Comma,
	Token_Ellipsis,
	Token_RangeFull,
	Token_RangeHalf,
	Token_BackSlash,
	Token__OperatorEnd,

	Token__KeywordBegin,
	Token_import,
	Token_foreign,
	Token_package,
	Token_typeid,
	Token_when,
	Token_where,
	Token_if,
	Token_else,
	Token_for,
	Token_switch,
	Token_in,
	Token_not_in,
	Token_do,
	Token_case,
	Token_break,
	Token_continue,
	Token_fallthrough,
	Token_defer,
	Token_return,
	Token_proc,
	Token_struct,
	Token_union,
	Token_enum,
	Token_bit_set,
	Token_bit_field,
	Token_map,
	Token_dynamic,
	Token_auto_cast,
	Token_cast,
	Token_transmute,
	Token_distinct,
	Token_using,
	Token_context,
	Token_or_else,
	Token_or_return,
	Token_or_break,
	Token_or_continue,
	Token_asm,
	Token_matrix,
	Token__KeywordEnd,
	Token_Count,
}

// Token is the official Token shape reduced to what the parser reads:
// kind, source text, and position (byte offset + line).
Token :: struct {
	kind: Kind,
	text: string,
	pos:  int,
	end:  int,
	line: int,
}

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

token_is_newline :: #force_inline proc(tok: Token) -> bool {
	return tok.kind == .Token_Semicolon && tok.text == "\n"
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
official_keyword :: proc(text: string) -> Kind {
	switch text {
	case "import":      return .Token_import
	case "foreign":     return .Token_foreign
	case "package":     return .Token_package
	case "typeid":      return .Token_typeid
	case "when":        return .Token_when
	case "where":       return .Token_where
	case "if":          return .Token_if
	case "else":        return .Token_else
	case "for":         return .Token_for
	case "switch":      return .Token_switch
	case "in":          return .Token_in
	case "not_in":      return .Token_not_in
	case "do":          return .Token_do
	case "case":        return .Token_case
	case "break":       return .Token_break
	case "continue":    return .Token_continue
	case "fallthrough": return .Token_fallthrough
	case "defer":       return .Token_defer
	case "return":      return .Token_return
	case "proc":        return .Token_proc
	case "struct":      return .Token_struct
	case "union":       return .Token_union
	case "enum":        return .Token_enum
	case "bit_set":     return .Token_bit_set
	case "bit_field":   return .Token_bit_field
	case "map":         return .Token_map
	case "dynamic":     return .Token_dynamic
	case "auto_cast":   return .Token_auto_cast
	case "cast":        return .Token_cast
	case "transmute":   return .Token_transmute
	case "distinct":    return .Token_distinct
	case "using":       return .Token_using
	case "context":     return .Token_context
	case "or_else":     return .Token_or_else
	case "or_return":   return .Token_or_return
	case "or_break":    return .Token_or_break
	case "or_continue": return .Token_or_continue
	case "asm":         return .Token_asm
	case "matrix":      return .Token_matrix
	}
	return .Token_Ident
}

// inserts_semicolon mirrors the official tokenizer's `semicolon_check` switch:
// after these tokens a newline becomes a semicolon.
inserts_semicolon :: proc(kind: Kind) -> bool {
	#partial switch kind {
	case .Token_Ident, .Token_context, .Token_typeid,
	     .Token_break, .Token_continue, .Token_fallthrough, .Token_return,
	     .Token_or_return, .Token_or_break, .Token_or_continue,
	     .Token_Integer, .Token_Float, .Token_Imag, .Token_Rune, .Token_String,
	     .Token_Uninit, .Token_Question, .Token_Pointer,
	     .Token_CloseParen, .Token_CloseBracket, .Token_CloseBrace,
	     .Token_Increment, .Token_Decrement, .Token_Not:
		return true
	}
	return false
}

map_lexer_kind :: proc(kind: lexer.Token_Kind, text: string) -> Kind {
	#partial switch kind {
	case .Invalid:               return .Token_Invalid
	case .EOF:                   return .Token_EOF
	case .Ident:                 return official_keyword(text)
	case .Int_Lit:               return .Token_Integer
	case .Float_Lit:             return .Token_Float
	case .Char_Lit:              return .Token_Rune
	case .String_Lit:            return .Token_String
	case .Kw_Package:            return .Token_package
	case .Kw_Proc:               return .Token_proc
	case .Kw_Return:             return .Token_return
	case .Kw_If:                 return .Token_if
	case .Kw_Else:               return .Token_else
	case .Kw_For:                return .Token_for
	case .Kw_Break:              return .Token_break
	case .Kw_Continue:           return .Token_continue
	case .Kw_Defer:              return .Token_defer
	case .Kw_Switch:             return .Token_switch
	case .Kw_Case:               return .Token_case
	case .Kw_True, .Kw_False, .Kw_Nil:
		// The official tokenizer has no true/false/nil keywords: they are
		// identifiers resolved later.
		return .Token_Ident
	case .Kw_Struct:             return .Token_struct
	case .Kw_Enum:               return .Token_enum
	case .Kw_Distinct:           return .Token_distinct
	case .Kw_Using:              return .Token_using
	case .Kw_When:               return .Token_when
	case .Kw_Union:              return .Token_union
	case .Kw_In:                 return .Token_in
	case .Kw_Not_In:             return .Token_not_in
	case .Kw_Fallthrough:        return .Token_fallthrough
	case .Hash:                  return .Token_Hash
	case .Dollar:                return .Token_Dollar
	case .At:                    return .Token_At
	case .Question:              return .Token_Question
	case .LParen:                return .Token_OpenParen
	case .RParen:                return .Token_CloseParen
	case .LBrace:                return .Token_OpenBrace
	case .RBrace:                return .Token_CloseBrace
	case .LBracket:              return .Token_OpenBracket
	case .RBracket:              return .Token_CloseBracket
	case .Comma:                 return .Token_Comma
	case .Dot:                   return .Token_Period
	case .Dot_Dot:               return .Token_Ellipsis
	case .Semicolon:             return .Token_Semicolon
	case .Colon:                 return .Token_Colon
	case .Arrow:                 return .Token_ArrowRight
	case .Assign:                return .Token_Eq
	case .Plus:                  return .Token_Add
	case .Minus:                 return .Token_Sub
	case .Star:                  return .Token_Mul
	case .Slash:                 return .Token_Quo
	case .Percent:               return .Token_Mod
	case .Amp:                   return .Token_And
	case .Pipe:                  return .Token_Or
	case .Caret:                 return .Token_Pointer
	case .Bang:                  return .Token_Not
	case .Tilde:                 return .Token_Xor
	case .Eq:                    return .Token_CmpEq
	case .Ne:                    return .Token_NotEq
	case .Lt:                    return .Token_Lt
	case .Le:                    return .Token_LtEq
	case .Gt:                    return .Token_Gt
	case .Ge:                    return .Token_GtEq
	case .AndAnd:                return .Token_CmpAnd
	case .OrOr:                  return .Token_CmpOr
	case .Plus_Equals:           return .Token_AddEq
	case .Minus_Equals:          return .Token_SubEq
	case .Star_Equals:           return .Token_MulEq
	case .Slash_Equals:          return .Token_QuoEq
	case .Percent_Equals:        return .Token_ModEq
	case .Amp_Equals:            return .Token_AndEq
	case .Pipe_Equals:           return .Token_OrEq
	case .Caret_Equals:          return .Token_XorEq
	case .Amp_Tilde:             return .Token_AndNot
	case .Amp_Tilde_Equals:      return .Token_AndNotEq
	case .Tilde_Equals:          return .Token_XorEq
	case .Lt_Lt:                 return .Token_Shl
	case .Gt_Gt:                 return .Token_Shr
	case .Lt_Lt_Equals:          return .Token_ShlEq
	case .Gt_Gt_Equals:          return .Token_ShrEq
	case .AndAnd_Equals:         return .Token_CmpAndEq
	case .OrOr_Equals:           return .Token_CmpOrEq
	case .Percent_Percent:       return .Token_ModMod
	case .Percent_Percent_Equals: return .Token_ModModEq
	case .Colon_Colon, .Colon_Equals:
		// Expanded by the adapter into two tokens.
		return .Token_Colon
	}
	return .Token_Invalid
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

// adapt_tokens converts our lexer output into the official token stream:
// keyword classification, `::`/`:=` splitting, `..<`/`..=`/`---` merging,
// `#+` file tags, and newline-to-semicolon insertion.
//
// The returned slice is allocated with the context allocator; the caller owns
// it (`delete`).
adapt_tokens :: proc(file: ^source.File, tokens: []lexer.Token) -> []Token {
	raw := make([dynamic]Token, 0, len(tokens) + len(tokens) / 4 + 16)

	i := 0
	for i < len(tokens) {
		lt := tokens[i]
		text := file.text[lt.pos:lt.end]

		// `---` (uninitialized value) is one token officially.
		if lt.kind == .Minus && i + 2 < len(tokens) &&
		   tokens[i+1].kind == .Minus && tokens[i+2].kind == .Minus &&
		   tokens[i+1].pos == lt.end && tokens[i+2].pos == tokens[i+1].end {
			append(&raw, Token{kind = .Token_Uninit, text = file.text[lt.pos:tokens[i+2].end], pos = lt.pos, end = tokens[i+2].end, line = lt.line})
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
					append(&raw, Token{kind = kind, text = file.text[lt.pos:nt.end], pos = lt.pos, end = nt.end, line = lt.line})
					i += 2
					continue
				}
			}
			append(&raw, Token{kind = .Token_Ellipsis, text = text, pos = lt.pos, end = lt.end, line = lt.line})
			i += 1
			continue
		}

		// `#+...` at the start of a line is a file tag token officially.
		if lt.kind == .Hash && i + 1 < len(tokens) &&
		   tokens[i+1].kind == .Plus && tokens[i+1].pos == lt.end {
			at_line_start := len(raw) == 0 || raw[len(raw)-1].line < lt.line
			if at_line_start {
				j := i + 1
				end := tokens[j].end
				for j + 1 < len(tokens) && tokens[j+1].line == lt.line {
					j += 1
					end = tokens[j].end
				}
				append(&raw, Token{kind = .Token_FileTag, text = file.text[lt.pos:end], pos = lt.pos, end = end, line = lt.line})
				i = j + 1
				continue
			}
		}

		#partial switch lt.kind {
		case .Colon_Colon:
			append(&raw, Token{kind = .Token_Colon, text = ":", pos = lt.pos, end = lt.pos + 1, line = lt.line})
			append(&raw, Token{kind = .Token_Colon, text = ":", pos = lt.pos + 1, end = lt.end, line = lt.line})
		case .Colon_Equals:
			append(&raw, Token{kind = .Token_Colon, text = ":", pos = lt.pos, end = lt.pos + 1, line = lt.line})
			append(&raw, Token{kind = .Token_Eq, text = "=", pos = lt.pos + 1, end = lt.end, line = lt.line})
		case:
			append(&raw, Token{kind = map_lexer_kind(lt.kind, text), text = text, pos = lt.pos, end = lt.end, line = lt.line})
		}
		i += 1
	}

	// Token start lines: lexer.Token.line is the line at the *end* of the
	// token for multi-line tokens (e.g. raw strings), while semicolon
	// insertion must compare against where the next token *starts*.
	start_lines := make([]int, len(raw))
	start_line := 1
	scan := 0
	for t, i in raw {
		for scan < t.pos && scan < len(file.text) {
			if file.text[scan] == '\n' {
				start_line += 1
			}
			scan += 1
		}
		start_lines[i] = start_line
	}
	defer delete(start_lines)

	out := make([dynamic]Token, 0, len(raw) + len(raw) / 8 + 8)
	for t, idx in raw {
		append(&out, t)
		has_next := idx + 1 < len(raw)
		next_line := 0
		next_is_eof := false
		if has_next {
			next_line = start_lines[idx+1]
			next_is_eof = raw[idx+1].kind == .Token_EOF
		}
		if inserts_semicolon(t.kind) && (!has_next || next_is_eof || (next_line > t.line && has_significant_newline(file.text, t.end, has_next ? raw[idx+1].pos : len(file.text)))) {
			append(&out, Token{kind = .Token_Semicolon, text = "\n", pos = t.end, end = t.end, line = t.line})
		}
	}
	delete(raw)
	return out[:]
}
