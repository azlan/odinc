// lexer2: a faithful Odin port of the official Odin tokenizer
// (src/tokenizer.cpp of the reference compiler).
//
// Unlike src/lexer (the production lexer), this keeps comments and `#+` file
// tags as tokens and inserts `Token_Semicolon` tokens at newlines: it produces
// the exact token stream the official parser consumes. It backs the
// experimental parser2 frontend; the production pipeline keeps using
// src/lexer until parser2 is promoted.
//
// The port follows the C++ original closely (same function names, same
// rune-by-rune state machine, same token kinds) so the two can be diffed
// line-by-line. Positions are byte offsets into a single source file, and
// `line` is the 1-based line at the token start.
package lexer2

import "../diag"
import "../source"
import "core:unicode"
import "core:unicode/utf8"

// Rune sentinels, matching GB_RUNE_* in the reference compiler.
RUNE_EOF     :: rune(-1)
RUNE_INVALID :: rune(0xfffd)
RUNE_BOM     :: rune(0xfeff)
RUNE_MAX     :: rune(0x10ffff)

// Token_Kind mirrors the official TOKEN_KINDS list exactly, including the
// range markers (`Token__LiteralBegin`, ...) that the parser uses with
// is_between. The order is part of the contract: do not reorder.
Token_Kind :: enum u8 {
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

// Token is the official Token shape reduced to what our pipeline reads:
// source text, byte offset, end offset, start line and kind. `text` is a slice
// into the source file for real tokens; newline semicolons use the literal
// "\n".
//
// Positions are u32 (a source file is far below 4 GiB) and `kind` is packed
// last so the struct is 32 bytes with no padding: every token copy is a few
// moves instead of a 48-byte memmove.
Token :: struct {
	text: string,
	pos:  u32,
	end:  u32,
	line: u32,
	kind: Token_Kind,
}

// SINGLE_CHAR_KIND maps an ASCII rune that can only ever start a one-rune
// token to that token kind. Runes that may continue (`=`, `<`, `/`, ...) stay
// Token_Invalid so the full dispatch below handles them.
@(private)
SINGLE_CHAR_KIND: [256]Token_Kind = {
	'(' = .Token_OpenParen,
	')' = .Token_CloseParen,
	'[' = .Token_OpenBracket,
	']' = .Token_CloseBracket,
	'{' = .Token_OpenBrace,
	'}' = .Token_CloseBrace,
	',' = .Token_Comma,
	';' = .Token_Semicolon,
	':' = .Token_Colon,
	'@' = .Token_At,
	'$' = .Token_Dollar,
	'?' = .Token_Question,
	'^' = .Token_Pointer,
}

is_between :: #force_inline proc(x: Token_Kind, lo: Token_Kind, hi: Token_Kind) -> bool {
	return u8(x) > u8(lo) && u8(x) < u8(hi)
}

token_is_literal :: #force_inline proc(t: Token_Kind) -> bool {
	return is_between(t, .Token__LiteralBegin, .Token__LiteralEnd)
}

token_is_operator :: #force_inline proc(t: Token_Kind) -> bool {
	return is_between(t, .Token__OperatorBegin, .Token__OperatorEnd)
}

token_is_keyword :: #force_inline proc(t: Token_Kind) -> bool {
	return is_between(t, .Token__KeywordBegin, .Token__KeywordEnd)
}

token_is_comparison :: #force_inline proc(t: Token_Kind) -> bool {
	return is_between(t, .Token__ComparisonBegin, .Token__ComparisonEnd)
}

token_is_shift :: #force_inline proc(t: Token_Kind) -> bool {
	return t == .Token_Shl || t == .Token_Shr
}

token_is_newline :: #force_inline proc(tok: Token) -> bool {
	return tok.kind == .Token_Semicolon && tok.text == "\n"
}

// token_string is the official token_strings table (used in diagnostics).
token_string :: proc(kind: Token_Kind) -> string {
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
	case:
		return ""
	}
}

// ---------------------------------------------------------------------------
// Unicode helpers (port of src/unicode.cpp's rune_is_* for the tokenizer)

@(private)
rune_is_letter :: #force_inline proc(r: rune) -> bool {
	if r < 0x80 {
		if r == '_' {
			return true
		}
		return ((u32(r) | 0x20) - 0x61) < 26
	}
	return unicode.is_letter(r)
}

@(private)
rune_is_digit :: #force_inline proc(r: rune) -> bool {
	if r < 0x80 {
		return (u32(r) - '0') < 10
	}
	return unicode.is_digit(r)
}

@(private)
rune_is_letter_or_digit :: #force_inline proc(r: rune) -> bool {
	if r < 0x80 {
		if r == '_' {
			return true
		}
		if ((u32(r) | 0x20) - 0x61) < 26 {
			return true
		}
		return (u32(r) - '0') < 10
	}
	return unicode.is_letter(r) || unicode.is_digit(r)
}

// ---------------------------------------------------------------------------
// Keyword hash table (port of init_keyword_hash_table)

@(private)
Keyword_Hash_Entry :: struct {
	hash: u32,
	kind: Token_Kind,
	text: string,
}

@(private)
KEYWORD_HASH_TABLE_COUNT :: 1 << 9
@(private)
KEYWORD_HASH_TABLE_MASK :: KEYWORD_HASH_TABLE_COUNT - 1

@(private)
keyword_hash_table: [KEYWORD_HASH_TABLE_COUNT]Keyword_Hash_Entry
@(private)
KEYWORD_HASH_TABLE_PTR: [^]Keyword_Hash_Entry

@(private)
min_keyword_size :: 2
@(private)
max_keyword_size: int = 11
@(private)
keyword_indices: [16]bool
@(private)
keyword_len_mask: u32
@(private)
keyword_first_letters: u32
@(private)
keyword_table_initialized: bool

@(private)
keyword_hash :: #force_inline proc(text: string) -> u32 #no_bounds_check {
	len := len(text)
	return u32(len) + u32(text[0]) + 3 * u32(text[1]) + 26 * u32(text[len - 1])
}

@(private)
could_be_keyword :: #force_inline proc(s: string) -> bool #no_bounds_check {
	if len(s) < min_keyword_size || len(s) > max_keyword_size || !keyword_indices[len(s)] {
		return false
	}
	first := u32(s[0]) - 'a'
	return first < 26 && (keyword_first_letters & (1 << first)) != 0
}

@(private)
add_keyword_hash_entry :: proc(s: string, kind: Token_Kind) {
	if len(s) > max_keyword_size {
		max_keyword_size = len(s)
	}
	keyword_indices[len(s)] = true
	keyword_len_mask |= 1 << u32(len(s))
	keyword_first_letters |= 1 << (u32(s[0]) - 'a')

	hash := keyword_hash(s)
	index := hash & KEYWORD_HASH_TABLE_MASK
	entry := &keyword_hash_table[index]
	entry.hash = hash
	entry.kind = kind
	entry.text = s
}

@(private)
init_keyword_hash_table :: proc() {
	if keyword_table_initialized {
		return
	}
	keyword_table_initialized = true
	init_semicolon_table()
	for k := int(Token_Kind.Token__KeywordBegin) + 1; k < int(Token_Kind.Token__KeywordEnd); k += 1 {
		kind := Token_Kind(k)
		add_keyword_hash_entry(token_string(kind), kind)
	}
	// Legacy alias kept by the official tokenizer.
	add_keyword_hash_entry("notin", .Token_not_in)
	KEYWORD_HASH_TABLE_PTR = &keyword_hash_table[0]
}

// ---------------------------------------------------------------------------
// Tokenizer (port of struct Tokenizer and its helpers)

@(private)
Lexer :: struct {
	file: ^source.File,
	diags: ^diag.List,

	start: int,
	end:   int,

	curr_rune: rune, // current character
	curr:      int, // character pos
	read_curr: int, // pos from start

	line_count: int,

	error_count: int,

	insert_semicolon: bool,
}

@(private)
tokenizer_err :: proc(t: ^Lexer, format: string, args: ..any) {
	if t.diags != nil {
		diag.add(t.diags, t.read_curr, format, ..args)
	}
	t.error_count += 1
}

@(private)
tokenizer_err_at :: proc(t: ^Lexer, pos: int, format: string, args: ..any) {
	if t.diags != nil {
		diag.add(t.diags, pos, format, ..args)
	}
	t.error_count += 1
}

@(private)
advance_to_next_rune_slow :: proc(t: ^Lexer) #no_bounds_check {
	text := t.file.text
	if t.read_curr < t.end {
		t.curr = t.read_curr
		b := text[t.read_curr]
		r := rune(0)
		if b == 0 {
			tokenizer_err(t, "Illegal character NUL")
			t.read_curr += 1
		} else {
			width := 1
			r, width = utf8.decode_rune_in_string(text[t.read_curr:t.end])
			t.read_curr += width
			if r == RUNE_INVALID && width == 1 {
				tokenizer_err(t, "Illegal UTF-8 encoding")
			} else if r == RUNE_BOM && t.curr > 0 {
				tokenizer_err(t, "Illegal byte order mark")
			}
		}
		t.curr_rune = r
	} else {
		t.curr = t.end
		t.curr_rune = RUNE_EOF
	}
}

@(private)
advance_to_next_rune :: #force_inline proc(t: ^Lexer) #no_bounds_check {
	if t.curr_rune == '\n' {
		t.line_count += 1
	}
	if t.read_curr < t.end {
		c := t.file.text[t.read_curr]
		if c != 0 && c < 0x80 {
			t.curr = t.read_curr
			t.read_curr += 1
			t.curr_rune = rune(c)
			return
		}
	}
	advance_to_next_rune_slow(t)
}

// skip_ascii_to skips over the characters before `p`, which are ASCII and not
// newlines, as advance_to_next_rune would do one at a time.
@(private)
tokenizer_skip_ascii_to :: #force_inline proc(t: ^Lexer, p: int) #no_bounds_check {
	if p > t.read_curr {
		t.curr = p - 1
		t.curr_rune = rune(t.file.text[p - 1])
		t.read_curr = p
	}
}

@(private)
init_tokenizer :: proc(t: ^Lexer, file: ^source.File, diags: ^diag.List) {
	t.file = file
	t.diags = diags
	t.line_count = 1
	t.start = 0
	t.end = len(file.text)
	t.read_curr = 0
	t.curr = 0
	advance_to_next_rune(t)
	if t.curr_rune == RUNE_BOM {
		advance_to_next_rune(t) // Ignore BOM at file beginning
	}
}

@(private)
digit_value :: #force_inline proc(r: rune) -> int {
	switch r {
	case '0', '1', '2', '3', '4', '5', '6', '7', '8', '9':
		return int(r - '0')
	case 'a', 'b', 'c', 'd', 'e', 'f':
		return int(r - 'a') + 10
	case 'A', 'B', 'C', 'D', 'E', 'F':
		return int(r - 'A') + 10
	}
	return 16 // Larger than any possible base
}

@(private)
scan_mantissa :: proc(t: ^Lexer, base: int, force_base: bool) {
	b := base
	if !force_base {
		b = 16 // always check for any possible letter
	}
	for digit_value(t.curr_rune) < b || t.curr_rune == '_' {
		advance_to_next_rune(t)
	}
}

@(private)
peek_byte :: #force_inline proc(t: ^Lexer, offset: int = 0) -> u8 #no_bounds_check {
	if t.read_curr + offset < t.end {
		return t.file.text[t.read_curr + offset]
	}
	return 0
}

// scan_number_finish handles the shared tail of scan_number_to_token:
// fraction/exponent/imaginary suffix (unless a `0x`-style prefix already
// ended the number) and the final text span.
@(private)
scan_number_finish :: proc(t: ^Lexer, token: ^Token, start: int, skip_tail: bool) {
	if !skip_tail {
		// fraction
		is_ellipsis := false
		if t.curr_rune == '.' {
			if peek_byte(t) == '.' {
				// this is kind of ellipsis (`1..2`): stop before the dots
				token.kind = .Token_Integer
				is_ellipsis = true
			} else {
				advance_to_next_rune(t)
				token.kind = .Token_Float
				scan_mantissa(t, 10, true)
			}
		}

		if !is_ellipsis {
			// exponent
			if t.curr_rune == 'e' || t.curr_rune == 'E' {
				token.kind = .Token_Float
				advance_to_next_rune(t)
				if t.curr_rune == '-' || t.curr_rune == '+' {
					advance_to_next_rune(t)
				}
				scan_mantissa(t, 10, false)
			}

			switch t.curr_rune {
			case 'i', 'j', 'k':
				token.kind = .Token_Imag
				advance_to_next_rune(t)
			}
		}
	}

	token.text = t.file.text[start:t.curr]
	token.end = u32(t.curr)
}

@(private)
scan_number_to_token :: proc(t: ^Lexer, token: ^Token, seen_decimal_point: bool) {
	start := t.curr
	if seen_decimal_point {
		start -= 1
	}
	token.kind = .Token_Integer
	token.pos = u32(start)
	token.line = u32(t.line_count)

	if seen_decimal_point {
		token.kind = .Token_Float
		scan_mantissa(t, 10, true)
		scan_number_finish(t, token, start, false)
		return
	}

	if t.curr_rune == '0' {
		prev := t.curr
		advance_to_next_rune(t)
		switch t.curr_rune {
		case 'b': // Binary
			advance_to_next_rune(t)
			scan_mantissa(t, 2, false)
			if t.curr - prev <= 2 {
				tokenizer_err(t, "Invalid binary integer")
				token.kind = .Token_Invalid
			}
			scan_number_finish(t, token, start, true)
			return
		case 'o': // Octal
			advance_to_next_rune(t)
			scan_mantissa(t, 8, false)
			if t.curr - prev <= 2 {
				tokenizer_err(t, "Invalid octal integer")
				token.kind = .Token_Invalid
			}
			scan_number_finish(t, token, start, true)
			return
		case 'd': // Decimal
			advance_to_next_rune(t)
			scan_mantissa(t, 10, false)
			if t.curr - prev <= 2 {
				tokenizer_err(t, "Invalid explicitly decimal integer")
				token.kind = .Token_Invalid
			}
			scan_number_finish(t, token, start, true)
			return
		case 'z': // Dozenal
			advance_to_next_rune(t)
			scan_mantissa(t, 12, false)
			if t.curr - prev <= 2 {
				tokenizer_err(t, "Invalid dozenal integer")
				token.kind = .Token_Invalid
			}
			scan_number_finish(t, token, start, true)
			return
		case 'x': // Hexadecimal
			advance_to_next_rune(t)
			scan_mantissa(t, 16, false)
			if t.curr - prev <= 2 {
				tokenizer_err(t, "Invalid hexadecimal integer")
				token.kind = .Token_Invalid
			}
			scan_number_finish(t, token, start, true)
			return
		case 'h': // Hexadecimal Float
			token.kind = .Token_Float
			advance_to_next_rune(t)
			scan_mantissa(t, 16, false)
			if t.curr - prev <= 2 {
				tokenizer_err(t, "Invalid hexadecimal float")
				token.kind = .Token_Invalid
			} else {
				s := prev + 2
				n := t.curr - s
				digit_count := 0
				for i in 0 ..< n {
					if t.file.text[s + i] != '_' {
						digit_count += 1
					}
				}
				switch digit_count {
				case 4, 8, 16:
				case:
					tokenizer_err(t, "Invalid hexadecimal float, expected 4, 8, or 16 digits, got %d", digit_count)
				}
			}
			scan_number_finish(t, token, start, true)
			return
		case:
			// `scan_mantissa` already ran in place of the outer one.
			scan_mantissa(t, 10, true)
			scan_number_finish(t, token, start, false)
			return
		}
	}

	scan_mantissa(t, 10, true)
	scan_number_finish(t, token, start, false)
}

@(private)
scan_escape :: proc(t: ^Lexer) -> bool {
	length := 0
	base: u32 = 0
	x: u32 = 0

	r := t.curr_rune
	switch r {
	case 'a', 'b', 'e', 'f', 'n', 'r', 't', 'v', '\\', '\'', '"':
		advance_to_next_rune(t)
		return true

	case '0', '1', '2', '3', '4', '5', '6', '7':
		length = 3
		base = 8

	case 'x':
		advance_to_next_rune(t)
		length = 2
		base = 16

	case 'u':
		advance_to_next_rune(t)
		length = 4
		base = 16

	case 'U':
		advance_to_next_rune(t)
		length = 8
		base = 16

	case:
		if t.curr_rune < 0 {
			tokenizer_err(t, "Escape sequence was not terminated")
		} else {
			tokenizer_err(t, "Unknown escape sequence")
		}
		return false
	}

	for ; length > 0; length -= 1 {
		d := u32(digit_value(t.curr_rune))
		if d >= base {
			if t.curr_rune < 0 {
				tokenizer_err(t, "Escape sequence was not terminated")
			} else {
				tokenizer_err(t, "Illegal character %d in escape sequence", t.curr_rune)
			}
			return false
		}
		x = x * base + d
		advance_to_next_rune(t)
	}

	return true
}

@(private)
tokenizer_skip_line :: #force_inline proc(t: ^Lexer) #no_bounds_check {
	text := t.file.text
	for t.curr_rune != '\n' && t.curr_rune != RUNE_EOF {
		p := t.read_curr
		for p < t.end && text[p] != '\n' && text[p] != 0 && text[p] < 0x80 {
			p += 1
		}
		tokenizer_skip_ascii_to(t, p)
		advance_to_next_rune(t)
	}
}

@(private)
tokenizer_skip_spaces :: #force_inline proc(t: ^Lexer) #no_bounds_check {
	text := t.file.text
	p := t.read_curr
	for p < t.end && (text[p] == ' ' || text[p] == '\t' || text[p] == '\r') {
		p += 1
	}
	tokenizer_skip_ascii_to(t, p)
	advance_to_next_rune(t)
}

@(private)
tokenizer_skip_whitespace :: #force_inline proc(t: ^Lexer, on_newline: bool) {
	if on_newline {
		for {
			switch t.curr_rune {
			case ' ', '\t', '\r':
				tokenizer_skip_spaces(t)
				continue
			}
			break
		}
	} else {
		for {
			switch t.curr_rune {
			case '\n':
				advance_to_next_rune(t)
				continue
			case ' ', '\t', '\r':
				tokenizer_skip_spaces(t)
				continue
			}
			break
		}
	}
}

// SEMICOLON_AFTER mirrors the official tokenizer's semicolon_check switch:
// after these tokens a newline becomes a semicolon. Values: 0 = false,
// 1 = true, 2 = preserve the previous insert_semicolon value (Token_Invalid and
// Token_Comment). A plain table, not a bit_set: odinc miscompiles constant
// bit_set membership for enums wider than 64 values.
@(private)
SEMICOLON_AFTER: [256]u8

// ASCII_IDENT_CONTINUE is set for [A-Za-z0-9_]: the identifier scan tests one
// table entry per byte instead of three range checks.
@(private)
ASCII_IDENT_CONTINUE: [256]u8

@(private)
ASCII_IDENT_START: [256]u8

@(private)
SEMICOLON_AFTER_PTR: [^]u8
@(private)
ASCII_IDENT_CONTINUE_PTR: [^]u8
@(private)
ASCII_IDENT_START_PTR: [^]u8
@(private)
SINGLE_CHAR_KIND_PTR: [^]Token_Kind

// init_semicolon_table fills SEMICOLON_AFTER with the kinds after which a
// newline becomes a semicolon. Explicit assignments instead of an array
// literal with enum designators: odinc rejects those when another package
// using the same enum is imported.
@(private)
init_semicolon_table :: proc() {
	for c := 'a'; c <= 'z'; c += 1 {
		ASCII_IDENT_CONTINUE[c] = 1
		ASCII_IDENT_START[c] = 1
	}
	for c := 'A'; c <= 'Z'; c += 1 {
		ASCII_IDENT_CONTINUE[c] = 1
		ASCII_IDENT_START[c] = 1
	}
	for c := '0'; c <= '9'; c += 1 {
		ASCII_IDENT_CONTINUE[c] = 1
	}
	ASCII_IDENT_CONTINUE['_'] = 1
	ASCII_IDENT_START['_'] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Invalid)] = 2
	SEMICOLON_AFTER[int(Token_Kind.Token_Comment)] = 2
	SEMICOLON_AFTER[int(Token_Kind.Token_Ident)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_context)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_typeid)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_break)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_continue)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_fallthrough)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_return)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_or_return)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_or_break)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_or_continue)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Integer)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Float)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Imag)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Rune)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_String)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Uninit)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Question)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Pointer)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_CloseParen)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_CloseBracket)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_CloseBrace)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Increment)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Decrement)] = 1
	SEMICOLON_AFTER[int(Token_Kind.Token_Not)] = 1
	SEMICOLON_AFTER_PTR = &SEMICOLON_AFTER[0]
	ASCII_IDENT_CONTINUE_PTR = &ASCII_IDENT_CONTINUE[0]
	ASCII_IDENT_START_PTR = &ASCII_IDENT_START[0]
	SINGLE_CHAR_KIND_PTR = &SINGLE_CHAR_KIND[0]
}

@(private)
semicolon_check :: #force_inline proc(t: ^Lexer, token: ^Token) #no_bounds_check {
	v := SEMICOLON_AFTER_PTR[u8(token.kind)]
	if v != 2 {
		t.insert_semicolon = v == 1
	}
}

// finish_token sets the source span and applies semicolon insertion.
@(private)
finish_token :: #force_inline proc(t: ^Lexer, token: ^Token) #no_bounds_check {
	token.text = t.file.text[int(token.pos):t.curr]
	token.end = u32(t.curr)
	semicolon_check(t, token)
}


// Cold literal/comment helpers. They take the tokenizer state positioned by
// the caller (see tokenizer_get_token) and finish the token through the
// original tokenizer routines, so their diagnostics stay identical.

@(private)
scan_rune_token :: proc(t: ^Lexer, token: ^Token) #no_bounds_check {
	valid := true
	n := 0
	for {
		r := t.curr_rune
		if r == '\n' || r < 0 {
			tokenizer_err(t, "Rune literal not terminated")
			break
		}
		advance_to_next_rune(t)
		if r == '\'' {
			break
		}
		n += 1
		if r == '\\' {
			if !scan_escape(t) {
				valid = false
			}
		}
	}
	if valid && n != 1 {
		tokenizer_err_at(t, int(token.pos), "Invalid rune literal")
	}
	finish_token(t, token)
}

@(private)
scan_string_token :: proc(t: ^Lexer, token: ^Token, quote: rune) #no_bounds_check {
	if quote == '"' {
		// Python-style triple-quoted string literal `"""..."""`.
		if t.curr_rune == '"' && peek_byte(t, 0) == '"' {
			advance_to_next_rune(t) // consume the second opening `"`
			advance_to_next_rune(t) // consume the third opening `"`
			for {
				r := t.curr_rune
				if r < 0 {
					tokenizer_err(t, "Triple-quote multi-line string literal not terminated")
					break
				}
				advance_to_next_rune(t)
				if r == quote && t.curr_rune == '"' && peek_byte(t, 0) == '"' {
					advance_to_next_rune(t) // consume the second closing `"`
					advance_to_next_rune(t) // consume the third closing `"`
					break
				}
				if r == '\\' {
					scan_escape(t)
				}
			}
			finish_token(t, token)
			return
		}
		for {
			r := t.curr_rune
			if r == '\n' || r < 0 {
				tokenizer_err(t, "String literal not terminated")
				break
			}
			advance_to_next_rune(t)
			if r == quote {
				break
			}
			if r == '\\' {
				scan_escape(t)
			}
		}
	} else {
		if t.curr_rune == '`' && peek_byte(t, 0) == '`' {
			advance_to_next_rune(t) // consume the second opening ```
			advance_to_next_rune(t) // consume the third opening ```
			for {
				r := t.curr_rune
				if r < 0 {
					tokenizer_err(t, "Triple-quote multi-line string literal not terminated")
					break
				}
				advance_to_next_rune(t)
				if r == quote && t.curr_rune == '`' && peek_byte(t, 0) == '`' {
					advance_to_next_rune(t) // consume the second closing ```
					advance_to_next_rune(t) // consume the third closing ```
					break
				}
			}
			finish_token(t, token)
			return
		}
		for {
			r := t.curr_rune
			if r < 0 {
				tokenizer_err(t, "String literal not terminated")
				break
			}
			advance_to_next_rune(t)
			if r == quote {
				break
			}
		}
	}
	finish_token(t, token)
}

// scan_block_comment_token expects t at the `*` of the opening `/*`.
@(private)
scan_block_comment_token :: proc(t: ^Lexer, token: ^Token) #no_bounds_check {
	advance_to_next_rune(t)
	for comment_scope := 1; comment_scope > 0; {
		if t.curr_rune == RUNE_EOF {
			tokenizer_err(t, "Multi-line comment not terminated")
			break
		} else if t.curr_rune == '/' {
			advance_to_next_rune(t)
			if t.curr_rune == '*' {
				advance_to_next_rune(t)
				comment_scope += 1
			}
		} else if t.curr_rune == '*' {
			advance_to_next_rune(t)
			if t.curr_rune == '/' {
				advance_to_next_rune(t)
				comment_scope -= 1
			}
		} else {
			advance_to_next_rune(t)
		}
	}
	finish_token(t, token)
}

// scan_file_tag_token expects t at the `+` of `#+`.
@(private)
scan_file_tag_token :: proc(t: ^Lexer, token: ^Token) #no_bounds_check {
	// Skip until end of line or until we hit what is probably a comment.
	// The parsing of tags happens in the parser.
	for t.curr_rune != RUNE_EOF {
		if t.curr_rune == '\n' {
			break
		}
		if t.curr_rune == '/' {
			break
		}
		advance_to_next_rune(t)
	}
	finish_token(t, token)
}

@(private)
scan_line_comment_token :: proc(t: ^Lexer, token: ^Token) #no_bounds_check {
	tokenizer_skip_line(t)
	finish_token(t, token)
}


@(private)
tokenizer_get_token :: proc(t: ^Lexer, token: ^Token) #no_bounds_check {
	text := t.file.text
	bytes := cast([^]u8)raw_data(text)
	end := t.end
	curr_rune := t.curr_rune
	curr := t.curr
	read_curr := t.read_curr
	line_count := t.line_count
	insert_semicolon := t.insert_semicolon

	// Fast whitespace run. Newlines are consumed (and counted) only when no
	// semicolon is pending.
	if insert_semicolon {
		for curr < end {
			b := bytes[curr]
			if b != ' ' && b != '\t' && b != '\r' {
				break
			}
			curr += 1
		}
	} else {
		for curr < end {
			b := bytes[curr]
			if b == ' ' || b == '\t' || b == '\r' {
				curr += 1
				continue
			}
			if b == '\n' {
				line_count += 1
				curr += 1
				continue
			}
			break
		}
	}
	if curr != t.curr {
		// Consumed at least one ASCII whitespace byte. Decode the rune now at
		// `curr` (or become EOF).
		if curr < end {
			nb := bytes[curr]
			if nb != 0 && nb < 0x80 {
				read_curr = curr + 1
				curr_rune = rune(nb)
			} else {
				t.curr = curr
				t.read_curr = curr
				advance_to_next_rune_slow(t)
				curr = t.curr
				read_curr = t.read_curr
				curr_rune = t.curr_rune
			}
		} else {
			curr = end
			read_curr = end
			curr_rune = RUNE_EOF
		}
	}

	tok_pos := curr
	tok_line := line_count
	kind := Token_Kind.Token_Invalid
	next_p := read_curr
	override := false
	override_text := ""
	override_end := u32(0)

	c := curr_rune
	is_ident := false
	if c >= 0 && c < 0x80 {
		is_ident = ASCII_IDENT_START_PTR[u8(c)] != 0
	} else if c >= 0 {
		is_ident = rune_is_letter(c)
	}

	if is_ident {
		if c >= 0 && c < 0x80 {
			q := read_curr
			for q < end && ASCII_IDENT_CONTINUE_PTR[bytes[q]] != 0 {
				q += 1
			}
			if q < end && bytes[q] >= 0x80 {
				// Unicode identifier continuation: finish with the rune loop.
				if q > read_curr {
					t.curr = q - 1
					t.curr_rune = rune(bytes[q - 1])
				} else {
					t.curr = curr
					t.curr_rune = c
				}
				t.read_curr = q
				t.line_count = line_count
				t.insert_semicolon = insert_semicolon
				for rune_is_letter_or_digit(t.curr_rune) {
					advance_to_next_rune(t)
				}
				token.kind = .Token_Ident
				token.pos = u32(tok_pos)
				token.line = u32(tok_line)
				token.end = u32(t.curr)
				token.text = text[tok_pos:t.curr]
				semicolon_check(t, token)
				return
			}
			kind = .Token_Ident
			n := q - tok_pos
			if n >= 2 && n <= 11 && ((keyword_len_mask >> u32(n)) & 1) != 0 {
				b0 := bytes[tok_pos]
				if b0 >= 'a' && b0 <= 'z' && ((keyword_first_letters >> u32(b0 - 'a')) & 1) != 0 {
					hash := u32(n) + u32(b0) + 3 * u32(bytes[tok_pos + 1]) + 26 * u32(bytes[q - 1])
					entry := &KEYWORD_HASH_TABLE_PTR[hash & KEYWORD_HASH_TABLE_MASK]
					if entry.kind != .Token_Invalid && entry.hash == hash {
						if entry.text == text[tok_pos:q] {
							kind = entry.kind
							if kind == .Token_not_in && len(entry.text) == 5 {
								tokenizer_err_at(t, int(tok_pos), "Did you mean 'not_in'?")
							}
						}
					}
				}
			}
			next_p = q
		} else {
			// Non-ASCII identifier start: original rune-based path.
			t.curr = curr
			t.read_curr = read_curr
			t.curr_rune = curr_rune
			t.line_count = line_count
			t.insert_semicolon = insert_semicolon
			p := t.read_curr
			for p < t.end && ASCII_IDENT_CONTINUE_PTR[bytes[p]] != 0 {
				p += 1
			}
			tokenizer_skip_ascii_to(t, p)
			for rune_is_letter_or_digit(t.curr_rune) {
				advance_to_next_rune(t)
			}
			token.kind = .Token_Ident
			token.pos = u32(tok_pos)
			token.line = u32(tok_line)
			token.end = u32(t.curr)
			token.text = text[tok_pos:t.curr]
			semicolon_check(t, token)
			return
		}
	} else if c == RUNE_EOF {
		if insert_semicolon {
			kind = .Token_Semicolon
			override = true
			override_text = "\n"
			override_end = u32(tok_pos)
		} else {
			kind = .Token_EOF
			override = true
			override_text = ""
			override_end = u32(tok_pos)
		}
		next_p = read_curr
	} else if c >= 0 && c < 0x80 {
		b := u8(c)
		if b >= '0' && b <= '9' {
			t.curr = curr
			t.read_curr = read_curr
			t.curr_rune = curr_rune
			t.line_count = line_count
			t.insert_semicolon = insert_semicolon
			scan_number_to_token(t, token, false)
			semicolon_check(t, token)
			return
		}
		sk := SINGLE_CHAR_KIND_PTR[b]
		if sk != .Token_Invalid {
			kind = sk
			next_p = read_curr
		} else {
			switch b {
			case '\n':
				kind = .Token_Semicolon
				override = true
				override_text = "\n"
				override_end = u32(tok_pos + 1)
				line_count += 1
				next_p = read_curr
			case '\\':
				t.curr = curr
				t.read_curr = read_curr
				t.curr_rune = curr_rune
				t.line_count = line_count
				t.insert_semicolon = insert_semicolon
				current_line := tok_line
				advance_to_next_rune(t)
				t.insert_semicolon = false
				tokenizer_get_token(t, token)
				if token.line == u32(current_line) {
					tokenizer_err_at(t, tok_pos + 1, "Expected a newline after \\")
				}
				return
			case '\'':
				t.curr = curr
				t.read_curr = read_curr
				t.curr_rune = curr_rune
				t.line_count = line_count
				t.insert_semicolon = insert_semicolon
				advance_to_next_rune(t)
				token.kind = .Token_Rune
				token.pos = u32(tok_pos)
				token.line = u32(tok_line)
				scan_rune_token(t, token)
				return
			case '`', '"':
				t.curr = curr
				t.read_curr = read_curr
				t.curr_rune = curr_rune
				t.line_count = line_count
				t.insert_semicolon = insert_semicolon
				advance_to_next_rune(t)
				token.kind = .Token_String
				token.pos = u32(tok_pos)
				token.line = u32(tok_line)
				scan_string_token(t, token, c)
				return
			case '.':
				kind = .Token_Period
				p := read_curr
				if p < end {
					b0 := bytes[p]
					if b0 == '.' {
						kind = .Token_Ellipsis
						p += 1
						if p < end {
							if bytes[p] == '<' {
								kind = .Token_RangeHalf
								p += 1
							} else if bytes[p] == '=' {
								kind = .Token_RangeFull
								p += 1
							}
						}
						next_p = p
					} else if b0 >= '0' && b0 <= '9' {
						t.curr = curr
						t.read_curr = read_curr
						t.curr_rune = curr_rune
						t.line_count = line_count
						t.insert_semicolon = insert_semicolon
						advance_to_next_rune(t)
						scan_number_to_token(t, token, true)
						finish_token(t, token)
						return
					} else {
						next_p = p
					}
				} else {
					next_p = p
				}
			case '%':
				kind = .Token_Mod
				p := read_curr
				if p < end {
					if bytes[p] == '=' {
						kind = .Token_ModEq
						p += 1
					} else if bytes[p] == '%' {
						kind = .Token_ModMod
						p += 1
						if p < end && bytes[p] == '=' {
							kind = .Token_ModModEq
							p += 1
						}
					}
				}
				next_p = p
			case '*':
				kind = .Token_Mul
				p := read_curr
				if p < end {
					if bytes[p] == '=' {
						kind = .Token_MulEq
						p += 1
					} else if bytes[p] == '*' {
						kind = .Token_MulMul
						p += 1
					}
				}
				next_p = p
			case '=':
				kind = .Token_Eq
				p := read_curr
				if p < end && bytes[p] == '=' {
					kind = .Token_CmpEq
					p += 1
				}
				next_p = p
			case '~':
				kind = .Token_Xor
				p := read_curr
				if p < end && bytes[p] == '=' {
					kind = .Token_XorEq
					p += 1
				}
				next_p = p
			case '!':
				kind = .Token_Not
				p := read_curr
				if p < end && bytes[p] == '=' {
					kind = .Token_NotEq
					p += 1
				}
				next_p = p
			case '+':
				kind = .Token_Add
				p := read_curr
				if p < end {
					if bytes[p] == '=' {
						kind = .Token_AddEq
						p += 1
					} else if bytes[p] == '+' {
						kind = .Token_Increment
						p += 1
					}
				}
				next_p = p
			case '-':
				kind = .Token_Sub
				p := read_curr
				if p < end {
					if bytes[p] == '=' {
						kind = .Token_SubEq
						p += 1
					} else if bytes[p] == '-' {
						kind = .Token_Decrement
						p += 1
						if p < end && bytes[p] == '-' {
							kind = .Token_Uninit
							p += 1
						}
					} else if bytes[p] == '>' {
						kind = .Token_ArrowRight
						p += 1
					}
				}
				next_p = p
			case '#':
				p := read_curr
				if p < end && bytes[p] == '!' {
					q := p + 1
					for q < end {
						bb := bytes[q]
						if bb == '\n' || bb == 0 || bb >= 0x80 {
							break
						}
						q += 1
					}
					if q < end && (bytes[q] == 0 || bytes[q] >= 0x80) {
						t.curr = p
						t.read_curr = p + 1
						t.curr_rune = '!'
						t.line_count = line_count
						t.insert_semicolon = insert_semicolon
						token.kind = .Token_Comment
						token.pos = u32(tok_pos)
						token.line = u32(tok_line)
						scan_line_comment_token(t, token)
						return
					}
					kind = .Token_Comment
					next_p = q
				} else if p < end && bytes[p] == '+' {
					t.curr = curr
					t.read_curr = read_curr
					t.curr_rune = curr_rune
					t.line_count = line_count
					t.insert_semicolon = insert_semicolon
					advance_to_next_rune(t)
					token.kind = .Token_FileTag
					token.pos = u32(tok_pos)
					token.line = u32(tok_line)
					scan_file_tag_token(t, token)
					return
				} else {
					kind = .Token_Hash
					next_p = p
				}
			case '/':
				kind = .Token_Quo
				p := read_curr
				if p < end {
					b0 := bytes[p]
					if b0 == '=' {
						kind = .Token_QuoEq
						p += 1
						next_p = p
					} else if b0 == '/' {
						q := p + 1
						for q < end {
							bb := bytes[q]
							if bb == '\n' || bb == 0 || bb >= 0x80 {
								break
							}
							q += 1
						}
						if q < end && (bytes[q] == 0 || bytes[q] >= 0x80) {
							t.curr = p
							t.read_curr = p + 1
							t.curr_rune = '/'
							t.line_count = line_count
							t.insert_semicolon = insert_semicolon
							token.kind = .Token_Comment
							token.pos = u32(tok_pos)
							token.line = u32(tok_line)
							scan_line_comment_token(t, token)
							return
						}
						kind = .Token_Comment
						next_p = q
					} else if b0 == '*' {
						t.curr = curr
						t.read_curr = read_curr
						t.curr_rune = curr_rune
						t.line_count = line_count
						t.insert_semicolon = insert_semicolon
						advance_to_next_rune(t)
						token.kind = .Token_Comment
						token.pos = u32(tok_pos)
						token.line = u32(tok_line)
						scan_block_comment_token(t, token)
						return
					} else {
						next_p = p
					}
				} else {
					next_p = p
				}
			case '<':
				kind = .Token_Lt
				p := read_curr
				if p < end {
					if bytes[p] == '=' {
						kind = .Token_LtEq
						p += 1
					} else if bytes[p] == '<' {
						kind = .Token_Shl
						p += 1
						if p < end && bytes[p] == '=' {
							kind = .Token_ShlEq
							p += 1
						}
					}
				}
				next_p = p
			case '>':
				kind = .Token_Gt
				p := read_curr
				if p < end {
					if bytes[p] == '=' {
						kind = .Token_GtEq
						p += 1
					} else if bytes[p] == '>' {
						kind = .Token_Shr
						p += 1
						if p < end && bytes[p] == '=' {
							kind = .Token_ShrEq
							p += 1
						}
					}
				}
				next_p = p
			case '&':
				kind = .Token_And
				p := read_curr
				if p < end {
					b0 := bytes[p]
					if b0 == '~' {
						kind = .Token_AndNot
						p += 1
						if p < end && bytes[p] == '=' {
							kind = .Token_AndNotEq
							p += 1
						}
					} else if b0 == '=' {
						kind = .Token_AndEq
						p += 1
					} else if b0 == '&' {
						kind = .Token_CmpAnd
						p += 1
						if p < end && bytes[p] == '=' {
							kind = .Token_CmpAndEq
							p += 1
						}
					}
				}
				next_p = p
			case '|':
				kind = .Token_Or
				p := read_curr
				if p < end {
					if bytes[p] == '=' {
						kind = .Token_OrEq
						p += 1
					} else if bytes[p] == '|' {
						kind = .Token_CmpOr
						p += 1
						if p < end && bytes[p] == '=' {
							kind = .Token_CmpOrEq
							p += 1
						}
					}
				}
				next_p = p
			case:
				kind = .Token_Invalid
				tokenizer_err_at(t, int(tok_pos), "Illegal character: %c (%d)", c, c)
				next_p = read_curr
			}
		}
	} else {
		kind = .Token_Invalid
		if c != RUNE_BOM {
			tokenizer_err_at(t, int(tok_pos), "Illegal character: %c (%d)", c, c)
		}
		next_p = read_curr
	}

	// Advance the rune state to `next_p` and build the token.
	if next_p < end {
		nb := bytes[next_p]
		if nb != 0 && nb < 0x80 {
			curr = next_p
			read_curr = next_p + 1
			curr_rune = rune(nb)
		} else {
			t.curr = next_p
			t.read_curr = next_p
			advance_to_next_rune_slow(t)
			curr = t.curr
			read_curr = t.read_curr
			curr_rune = t.curr_rune
		}
	} else {
		curr = end
		read_curr = end
		curr_rune = RUNE_EOF
	}

	token.kind = kind
	token.pos = u32(tok_pos)
	token.line = u32(tok_line)
	if override {
		token.text = override_text
		token.end = override_end
	} else {
		token.text = text[tok_pos:curr]
		token.end = u32(curr)
	}
	v := SEMICOLON_AFTER_PTR[u8(kind)]
	if v != 2 {
		insert_semicolon = v == 1
	}
	t.curr = curr
	t.read_curr = read_curr
	t.curr_rune = curr_rune
	t.line_count = line_count
	t.insert_semicolon = insert_semicolon
}


// ---------------------------------------------------------------------------
// Public API

// lex_file tokenizes a source file into the official-shaped token stream
// (comments and `#+` file tags included, newlines as `Token_Semicolon` "\n").
// The caller owns the returned slice (`delete`). Diagnostics are returned in a
// caller-owned list (`diag.destroy`).
lex_file :: proc(file: ^source.File) -> (tokens: []Token, diags: diag.List) {
	tokens = lex_all(file, &diags)
	return
}

// lex_all is lex_file with an existing diagnostic list, for pipelines that
// already collect diagnostics: lexer errors are appended to `diags`.
lex_all :: proc(file: ^source.File, diags: ^diag.List) -> []Token #no_bounds_check {
	init_keyword_hash_table()

	t: Lexer
	init_tokenizer(&t, file, diags)

	// Odin averages ~4 bytes per token; /3 keeps the buffer from regrowing on
	// dense files (append doubles, which memsets and copies the whole array).
	cap := len(file.text) / 3 + 32
	if cap < 32 {
		cap = 32
	}
	tokens := make([]Token, cap)
	n := 0
	for {
		if n >= len(tokens) {
			grown := make([]Token, len(tokens) * 2)
			copy(grown, tokens[:n])
			tokens = grown
		}
		tokenizer_get_token(&t, &tokens[n])
		n += 1
		if tokens[n - 1].kind == .Token_EOF {
			break
		}
	}
	return tokens[:n]
}
