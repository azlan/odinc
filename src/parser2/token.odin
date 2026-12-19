// Official-shaped token glue for the parser2 frontend.
//
// The official Odin parser (src/parser.cpp in the reference compiler) consumes
// a token stream that differs from ordinary lexer output:
//
//   1. newlines become `Token_Semicolon` tokens (text "\n"),
//   2. comments and `#+` file tags are real tokens,
//   3. there is a single flat TokenKind enum with ~120 entries.
//
// src/lexer2 produces exactly that stream, and this file aliases its token
// types for the ported parser.
package parser2

import "../lexer2"
import "../source"

// Kind and Token are the official tokenizer shape, produced by lexer2.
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

