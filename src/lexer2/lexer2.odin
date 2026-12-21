// lexer2: a faithful Odin port of the official Odin tokenizer
// (src/tokenizer.cpp of the reference compiler).
//
// It keeps comments and `#+` file tags as tokens and inserts
// `Token_Semicolon` tokens at newlines: it produces the exact token stream the
// official parser consumes. It is the tokenizer of the parser2 frontend, the
// compiler's only frontend.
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

// Raw_String mirrors runtime.Raw_String (the in-memory layout of `string`) so
// hot token writes can build a source slice without bounds-checked slicing.
@(private)
Raw_String :: struct {
	data: [^]u8,
	len:  int,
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

// DISPATCH_CLASS maps the first byte of a token to what the main loop does:
// a token kind to emit directly (single-character tokens), or one of the
// markers below. ASCII only: NUL and bytes >= 0x80 are handled separately.
@(private)
DISPATCH_IDENT :: 255
@(private)
DISPATCH_NUMBER :: 254
@(private)
DISPATCH_SWITCH :: 253
@(private)
DISPATCH_RUNE :: 252
@(private)
DISPATCH_CLASS: [256]u8
@(private)
DISPATCH_CLASS_PTR: [^]u8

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
token_string :: proc "contextless" (kind: Token_Kind) -> string {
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

// Direct keyword slot table indexed by (length << 10) | ((b0 & 31) << 5) |
// (b1 & 31). Slot values: 0 = no keyword with that shape, u8(Token_Kind) =
// keyword kind (verified byte-for-byte), 254 = legacy "notin", 255 = the
// case/cast collision pair.
@(private)
KEYWORD_SLOT_TABLE: [12 << 10]u8
@(private)
KEYWORD_SLOT_ADDR: uintptr
@(private)
KEYWORD_TEXT_BY_KIND: [256]string
// First eight bytes (little-endian) of each keyword and the mask of the bytes
// that exist, so a keyword candidate is verified with one masked u64 compare
// instead of a byte loop; the 9..11 byte keywords use the second pair.
@(private)
KEYWORD_WORD: [256]u64
@(private)
KEYWORD_MASK: [256]u64
@(private)
KEYWORD_WORD2: [256]u64
@(private)
KEYWORD_MASK2: [256]u64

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
keyword_hash :: #force_inline proc "contextless" (text: string) -> u32 #no_bounds_check {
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
add_keyword_hash_entry :: proc "contextless" (s: string, kind: Token_Kind) {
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

@(init)
init_keyword_hash_table :: proc "contextless" () {
	init_semicolon_table()
	init_digit_value_table()
	KEYWORD_SLOT_ADDR = uintptr(&KEYWORD_SLOT_TABLE[0])
	for k := int(Token_Kind.Token__KeywordBegin) + 1; k < int(Token_Kind.Token__KeywordEnd); k = k + 1 {
		kind := Token_Kind(k)
		text := token_string(kind)
		add_keyword_hash_entry(text, kind)
		KEYWORD_TEXT_BY_KIND[u8(kind)] = text
		w0: u64 = 0
		w1: u64 = 0
		for i in 0 ..< len(text) {
			if i < 8 {
				w0 |= u64(text[i]) << uint(i * 8)
			} else {
				w1 |= u64(text[i]) << uint((i - 8) * 8)
			}
		}
		m0 := u64(0xffffffffffffffff)
		if len(text) < 8 {
			m0 = (u64(1) << uint(len(text) * 8)) - 1
		}
		m1: u64 = 0
		if len(text) > 8 {
			m1 = (u64(1) << uint((len(text) - 8) * 8)) - 1
		}
		KEYWORD_WORD[u8(kind)] = w0
		KEYWORD_MASK[u8(kind)] = m0
		KEYWORD_WORD2[u8(kind)] = w1
		KEYWORD_MASK2[u8(kind)] = m1
		idx := (len(text) << 10) | ((int(text[0]) & 31) << 5) | (int(text[1]) & 31)
		if KEYWORD_SLOT_TABLE[idx] != 0 {
			KEYWORD_SLOT_TABLE[idx] = 255
		} else {
			KEYWORD_SLOT_TABLE[idx] = u8(kind)
		}
	}
	// Legacy alias kept by the official tokenizer.
	add_keyword_hash_entry("notin", .Token_not_in)
	KEYWORD_SLOT_TABLE[(5 << 10) | ((int('n') & 31) << 5) | (int('o') & 31)] = 254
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
	t.error_count = t.error_count + 1
}

@(private)
tokenizer_err_at :: proc(t: ^Lexer, pos: int, format: string, args: ..any) {
	if t.diags != nil {
		diag.add(t.diags, pos, format, ..args)
	}
	t.error_count = t.error_count + 1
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
			t.read_curr = t.read_curr + 1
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
		t.line_count = t.line_count + 1
	}
	if t.read_curr < t.end {
		c := t.file.text[t.read_curr]
		if c != 0 && c < 0x80 {
			t.curr = t.read_curr
			t.read_curr = t.read_curr + 1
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
	t.curr_rune = RUNE_EOF
	// Ignore a UTF-8 BOM at the very beginning of the file.
	text := file.text
	if len(text) >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF {
		t.curr = 3
		t.read_curr = 3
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

// DIGIT_VALUE is digit_value for one byte: 0-15 for a digit, 16 otherwise
// (including every byte >= 0x80, so a byte loop stops on non-ASCII and leaves
// it to the rune machine).
@(private)
DIGIT_VALUE: [256]u8

@(private)
init_digit_value_table :: proc "contextless" () {
	for c in 0 ..< 256 {
		v: u8 = 16
		switch {
		case c >= '0' && c <= '9':
			v = u8(c - '0')
		case c >= 'a' && c <= 'f':
			v = u8(c - 'a') + 10
		case c >= 'A' && c <= 'F':
			v = u8(c - 'A') + 10
		}
		DIGIT_VALUE[c] = v
	}
}

@(private)
scan_mantissa :: proc(t: ^Lexer, base: int, force_base: bool) #no_bounds_check {
	b := base
	if !force_base {
		b = 16 // always check for any possible letter
	}
	// Byte loop over the (ASCII) mantissa: the rune machine costs a full
	// advance per digit. Non-ASCII bytes and NUL stop it and are then handled
	// by the rune machine exactly as before.
	p := t.curr
	text := t.file.text
	end := t.end
	for p < end {
		c := text[p]
		if int(DIGIT_VALUE[c]) >= b && c != '_' {
			break
		}
		p = p + 1
	}
	if p > t.curr {
		// Sync the rune machine as if it had walked the consumed bytes.
		tokenizer_skip_ascii_to(t, p)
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
						digit_count = digit_count + 1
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
			p = p + 1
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
		p = p + 1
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

// ASCII_IDENT_CONTINUE2 is indexed by a little-endian u16 read from the source
// and holds how many of its bytes are identifier continuations (0, 1 or 2), so
// the identifier scan advances two bytes per table lookup.
@(private)
ASCII_IDENT_CONTINUE2: [65536]u8

@(private)
ASCII_IDENT_START: [256]u8

// WS_CLASS: 0 = not whitespace, 1 = space/tab/CR, 2 = newline.
@(private)
WS_CLASS: [256]u8

@(private)
SEMICOLON_AFTER_PTR: [^]u8
@(private)
ASCII_IDENT_CONTINUE_PTR: [^]u8
@(private)
ASCII_IDENT_CONTINUE2_PTR: [^]u8
@(private)
ASCII_IDENT_START_PTR: [^]u8
@(private)
WS_CLASS_PTR: [^]u8

// init_semicolon_table fills SEMICOLON_AFTER with the kinds after which a
// newline becomes a semicolon. Explicit assignments instead of an array
// literal with enum designators: odinc rejects those when another package
// using the same enum is imported.
@(private)
init_semicolon_table :: proc "contextless" () {
	for c := 'a'; c <= 'z'; c = c + 1 {
		ASCII_IDENT_CONTINUE[c] = 1
		ASCII_IDENT_START[c] = 1
	}
	for c := 'A'; c <= 'Z'; c = c + 1 {
		ASCII_IDENT_CONTINUE[c] = 1
		ASCII_IDENT_START[c] = 1
	}
	for c := '0'; c <= '9'; c = c + 1 {
		ASCII_IDENT_CONTINUE[c] = 1
	}
	ASCII_IDENT_CONTINUE['_'] = 1
	ASCII_IDENT_START['_'] = 1
	WS_CLASS[' '] = 1
	WS_CLASS['\t'] = 1
	WS_CLASS['\r'] = 1
	WS_CLASS['\n'] = 2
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
	// Only rows whose first byte continues an identifier are non-zero; the
	// rest of the (zero-initialized) table already reads 0.
	for lo in 0 ..< 256 {
		if ASCII_IDENT_CONTINUE[lo] == 0 {
			continue
		}
		for hi in 0 ..< 256 {
			v: u8 = 1
			if ASCII_IDENT_CONTINUE[hi] != 0 {
				v = 2
			}
			ASCII_IDENT_CONTINUE2[(hi << 8) | lo] = v
		}
	}
	for i in 0 ..< 256 {
		DISPATCH_CLASS[i] = DISPATCH_SWITCH
	}
	for i in 0 ..< 256 {
		k := SINGLE_CHAR_KIND[i]
		if k != .Token_Invalid {
			DISPATCH_CLASS[i] = u8(k)
		}
	}
	for c := 'a'; c <= 'z'; c = c + 1 {
		DISPATCH_CLASS[c] = DISPATCH_IDENT
	}
	for c := 'A'; c <= 'Z'; c = c + 1 {
		DISPATCH_CLASS[c] = DISPATCH_IDENT
	}
	DISPATCH_CLASS['_'] = DISPATCH_IDENT
	for c := '0'; c <= '9'; c = c + 1 {
		DISPATCH_CLASS[c] = DISPATCH_NUMBER
	}
	// NUL (padding past EOF, or an embedded NUL) and non-ASCII bytes need the
	// rune machine.
	DISPATCH_CLASS[0] = DISPATCH_RUNE
	for c := 0x80; c < 256; c = c + 1 {
		DISPATCH_CLASS[c] = DISPATCH_RUNE
	}
	SEMICOLON_AFTER_PTR = &SEMICOLON_AFTER[0]
	ASCII_IDENT_CONTINUE_PTR = &ASCII_IDENT_CONTINUE[0]
	ASCII_IDENT_CONTINUE2_PTR = &ASCII_IDENT_CONTINUE2[0]
	DISPATCH_CLASS_PTR = &DISPATCH_CLASS[0]
	ASCII_IDENT_START_PTR = &ASCII_IDENT_START[0]
	WS_CLASS_PTR = &WS_CLASS[0]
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
		n = n + 1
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
	// Python-style triple-quoted string literal: an opening quote repeated
	// three times. Consumed here so the body scan and the rune machine below
	// only deal with the body.
	triple := false
	if t.curr_rune == quote && peek_byte(t, 0) == u8(quote) {
		triple = true
		advance_to_next_rune(t) // consume the second opening quote
		advance_to_next_rune(t) // consume the third opening quote
	}

	// Fast path: plain ASCII body bytes are consumed in a byte loop. The rune
	// machine below would otherwise pay one non-inlined advance_to_next_rune
	// call per byte. The loop stops at the first byte that needs the machine
	// (quote, escape, newline in a " string, NUL, non-ASCII, EOF) and syncs the
	// tokenizer state exactly as if the machine had walked the consumed bytes.
	if t.curr_rune >= 0 && t.curr_rune < 0x80 {
		text := t.file.text
		n := t.end
		i := t.curr
		line_count := t.line_count
		for i < n {
			b := text[i]
			if b == u8(quote) || b == 0 || b >= 0x80 {
				break
			}
			if b == '\\' && quote == '"' {
				break
			}
			if b == '\n' {
				if quote == '"' && !triple {
					break
				}
				line_count = line_count + 1
			}
			i = i + 1
		}
		t.line_count = line_count
		if i >= n {
			t.curr = n
			t.read_curr = n
			t.curr_rune = RUNE_EOF
		} else if text[i] >= 0x80 || text[i] == 0 {
			// Let advance_to_next_rune_slow decode (and validate) this byte.
			t.curr = i
			t.read_curr = i
			t.curr_rune = RUNE_INVALID
		} else {
			t.curr = i
			t.read_curr = i + 1
			t.curr_rune = rune(text[i])
		}
	}

	if triple {
		for {
			r := t.curr_rune
			if r < 0 {
				tokenizer_err(t, "Triple-quote multi-line string literal not terminated")
				break
			}
			advance_to_next_rune(t)
			if r == quote && t.curr_rune == quote && peek_byte(t, 0) == u8(quote) {
				advance_to_next_rune(t) // consume the second closing quote
				advance_to_next_rune(t) // consume the third closing quote
				break
			}
			if r == '\\' && quote == '"' {
				scan_escape(t)
			}
		}
	} else if quote == '"' {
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

// zero_byte_mask returns 0x80 in every byte of w that is zero and 0 in every
// other byte. The usual (w - 0x0101..) & ~w & 0x8080.. formula reports a false
// positive for a 0x01 byte right after a zero byte (the borrow propagates);
// this variant computes each byte independently: for a zero byte
// (0 & 0x7f) + 0x7f = 0x7f, so the complement has the high bit set; for any
// other byte the OR with w | 0x7f covers the high bit.
@(private)
zero_byte_mask :: #force_inline proc(w: u64) -> u64 {
	t := (w & 0x7f7f7f7f7f7f7f7f) + 0x7f7f7f7f7f7f7f7f
	return ~(t | w | 0x7f7f7f7f7f7f7f7f)
}


// scan_block_comment_token expects t at the `*` of the opening `/*`.
// The comment is scanned as bytes: nesting only depends on '*' and '/', which
// are never UTF-8 continuation bytes, and newlines are counted on the way.
// Ordinary comment text is consumed eight bytes at a time (a word with no
// '*', '/', NUL, non-ASCII byte or newline is one iteration); 21% of the bytes
// of a stdlib-heavy program are block comments, so the byte loop is hot.
@(private)
scan_block_comment_token :: proc(t: ^Lexer, token: ^Token) #no_bounds_check {
	text := t.file.text
	n := len(text)
	base := uintptr(raw_data(text))
	i := t.read_curr
	line_count := t.line_count
	Z8:     u64 = 0x0101010101010101
	H8:     u64 = 0x8080808080808080
	STAR8:  u64 = Z8 * 0x2a
	SLASH8: u64 = Z8 * 0x2f
	NL8:    u64 = Z8 * 0x0a
	for depth := 1; depth > 0; {
		scan: for {
			for i + 8 <= n {
				w := (cast(^u64)(base + uintptr(i)))^
				special := zero_byte_mask(w ~ STAR8) | zero_byte_mask(w ~ SLASH8) | (w & H8) | zero_byte_mask(w)
				m_nl := zero_byte_mask(w ~ NL8)
				if special != 0 {
					// Offset of the first special byte: shift the (nonzero)
					// mask down byte by byte. Special bytes are rare.
					off := 0
					for special & 0xff == 0 {
						special >>= 8
						off += 1
					}
					// Count the newlines strictly before it: one iteration
					// per set bit, and newlines are sparse.
					c := m_nl & ((u64(1) << uint(off * 8)) - 1)
					for c != 0 {
						line_count += 1
						c &= c - 1
					}
					i += off
					break
				}
				for c := m_nl; c != 0; c &= c - 1 {
					line_count += 1
				}
				i += 8
			}
			if i >= n {
				break scan
			}
			b := text[i]
			if b == '*' || b == '/' {
				break scan
			}
			if b - 1 >= 0x7f {
				// NUL or a non-ASCII byte: let the rune decoder validate it
				// (and report NUL / bad UTF-8) exactly like the rune loop did.
				t.curr = i
				t.read_curr = i
				t.line_count = line_count
				advance_to_next_rune_slow(t)
				i = t.read_curr
				line_count = t.line_count
				continue
			}
			if b == '\n' {
				line_count = line_count + 1
			}
			i = i + 1
		}
		if i >= n {
			t.curr = n
			t.read_curr = n
			t.curr_rune = RUNE_EOF
			t.line_count = line_count
			tokenizer_err(t, "Multi-line comment not terminated")
			finish_token(t, token)
			return
		}
		if text[i] == '/' {
			if i + 1 < n && text[i + 1] == '*' {
				depth = depth + 1
				i = i + 2
			} else {
				i = i + 1
			}
		} else {
			if i + 1 < n && text[i + 1] == '/' {
				depth = depth - 1
				i = i + 2
			} else {
				i = i + 1
			}
		}
	}
	t.curr = i
	t.read_curr = i
	t.curr_rune = RUNE_EOF
	t.line_count = line_count
	advance_to_next_rune(t)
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
lex_tokens :: proc(t: ^Lexer, tokens: []Token, scan: []u8, max_tokens: int) -> []Token #no_bounds_check {
	text := t.file.text
	bytes := cast([^]u8)raw_data(text)
	end := t.end
	curr := t.curr
	line_count := t.line_count
	// The semicolon-insertion state is tracked lazily: prev_kind is the last
	// token kind emitted (never a "preserve" kind, see SEMICOLON_AFTER), and
	// its SEMICOLON_AFTER entry is only looked up when a newline or the end of
	// file actually needs the decision. The incoming flag only carries one bit.
	prev_kind := t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon

	base_text := uintptr(raw_data(text))
	scan_base := uintptr(raw_data(scan))
	ws_addr := uintptr(WS_CLASS_PTR)
	ident_start_addr := uintptr(ASCII_IDENT_START_PTR)
	ident_cont_addr := uintptr(ASCII_IDENT_CONTINUE_PTR)
	ident_cont2_addr := uintptr(ASCII_IDENT_CONTINUE2_PTR)
	dispatch_addr := uintptr(DISPATCH_CLASS_PTR)
	semi_addr := uintptr(SEMICOLON_AFTER_PTR)
	kw_slot_addr := KEYWORD_SLOT_ADDR
	kw_word_addr := uintptr(&KEYWORD_WORD[0])
	kw_mask_addr := uintptr(&KEYWORD_MASK[0])
	kw_word2_addr := uintptr(&KEYWORD_WORD2[0])
	kw_mask2_addr := uintptr(&KEYWORD_MASK2[0])

	out_slice := tokens
	out_base := uintptr(raw_data(out_slice))
	out_cap := len(out_slice)
	out_ptr := out_base
	cap_end := out_base + uintptr(out_cap) * size_of(Token)

	lex_loop: for {
		if out_ptr >= cap_end {
			if max_tokens > 0 {
				break lex_loop
			}
			old_count := int((out_ptr - out_base) / size_of(Token))
			new_cap := out_cap * 2
			if new_cap < 32 {
				new_cap = 32
			}
			grown := non_zero_make([]Token, new_cap)
			copy(grown, out_slice[:old_count])
			out_slice = grown
			out_base = uintptr(raw_data(grown))
			out_cap = new_cap
			out_ptr = out_base + uintptr(old_count) * size_of(Token)
			cap_end = out_base + uintptr(out_cap) * size_of(Token)
		}
		token := cast(^Token)out_ptr

		// Fast whitespace run. A printable byte (> 32) ends it immediately
		// without touching any table; newlines are consumed (and counted) only
		// when no semicolon is pending. The final byte load is kept in b0: it
		// is the token's first byte, so the dispatch below never re-reads it.
		b0 := (cast(^u8)(scan_base + uintptr(curr)))^
		for {
			if b0 > 32 {
				break
			}
			if b0 == ' ' || b0 == '\t' {
				curr = curr + 1
				b0 = (cast(^u8)(scan_base + uintptr(curr)))^
				continue
			}
			if b0 == '\n' {
				if (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1 {
					break
				}
				line_count = line_count + 1
				curr = curr + 1
				b0 = (cast(^u8)(scan_base + uintptr(curr)))^
				continue
			}
			if b0 == '\r' {
				curr = curr + 1
				b0 = (cast(^u8)(scan_base + uintptr(curr)))^
				continue
			}
			break
		}

		tok_pos := curr
		tok_line := line_count
		// Every path that reaches the common token write sets both; Odin
		// zero-initializes, so no explicit initialization is needed here.
		kind: Token_Kind
		next_p: int
		d := (cast(^u8)(dispatch_addr + uintptr(b0)))^
		if d == DISPATCH_RUNE {
			if curr >= end {
				if (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1 {
					token.kind = .Token_Semicolon
					token.pos = u32(tok_pos)
					token.line = u32(tok_line)
					token.text = "\n"
					token.end = u32(tok_pos)
					prev_kind = Token_Kind.Token_Semicolon
					out_ptr = out_ptr + size_of(Token)
					if max_tokens > 0 {
						break lex_loop
					}
					continue lex_loop
				} else {
					token.kind = .Token_EOF
					token.pos = u32(tok_pos)
					token.line = u32(tok_line)
					token.text = ""
					token.end = u32(tok_pos)
					out_ptr = out_ptr + size_of(Token)
					break lex_loop
				}
			}
			// Non-ASCII rune (or NUL) at token start: decode it, then handle a
			// Unicode identifier or an invalid-character token.
			t.curr = curr
			t.read_curr = curr
			t.line_count = line_count
			t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
			advance_to_next_rune_slow(t)
			uc := t.curr_rune
			width := t.read_curr - curr
			if uc >= 0 && rune_is_letter(uc) {
				p := t.read_curr
				for p < t.end && (cast(^u8)(ident_cont_addr + uintptr((cast(^u8)(scan_base + uintptr(p)))^)))^ != 0 {
					p = p + 1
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
				curr = t.curr
				line_count = t.line_count
				prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
				out_ptr = out_ptr + size_of(Token)
				continue lex_loop
			}
			kind = .Token_Invalid
			if uc != RUNE_BOM {
				tokenizer_err_at(t, int(tok_pos), "Illegal character: %c (%d)", uc, uc)
			}
			curr = curr + width
			taddr := uintptr(token)
			(cast(^u64)taddr)^ = u64(base_text + uintptr(tok_pos))
			(cast(^u64)(taddr + 8))^ = u64(curr - tok_pos)
			(cast(^u64)(taddr + 16))^ = u64(u32(tok_pos)) | (u64(u32(curr)) << 32)
			(cast(^u64)(taddr + 24))^ = u64(tok_line) | (u64(u8(kind)) << 32)
			out_ptr = out_ptr + size_of(Token)
			continue lex_loop
		}

		if d == DISPATCH_IDENT {
				// Scan the identifier four bytes at a time: two independent
				// u16 table lookups, each giving how many of its two bytes
				// continue an identifier (0, 1 or 2). When both pairs are
				// continuations the whole word is consumed; otherwise the
				// already-loaded values resolve the exact stop position. The
				// source buffer is zero padded, so the reads stay in bounds.
				p := curr + 1
				for {
					v0 := (cast(^u8)(ident_cont2_addr + uintptr((cast(^u16)(scan_base + uintptr(p)))^)))^
					v1 := (cast(^u8)(ident_cont2_addr + uintptr((cast(^u16)(scan_base + uintptr(p + 2)))^)))^
					if v0 & v1 == 2 {
						p = p + 4
						continue
					}
					p = p + int(v0)
					if v0 != 2 {
						break
					}
					p = p + int(v1)
					break
				}
				q := p
				if (cast(^u8)(scan_base + uintptr(q)))^ >= 0x80 {
					// Unicode identifier continuation: finish with the rune loop.
					if q > curr + 1 {
						t.curr = q - 1
						t.curr_rune = rune((cast(^u8)(scan_base + uintptr(q - 1)))^)
					} else {
						t.curr = curr
						t.curr_rune = rune(b0)
					}
					t.read_curr = q
					t.line_count = line_count
					t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
					for rune_is_letter_or_digit(t.curr_rune) {
						advance_to_next_rune(t)
					}
					token.kind = .Token_Ident
					token.pos = u32(tok_pos)
					token.line = u32(tok_line)
					token.end = u32(t.curr)
					token.text = text[tok_pos:t.curr]
					semicolon_check(t, token)
					curr = t.curr
					line_count = t.line_count
					prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
					out_ptr = out_ptr + size_of(Token)
					continue lex_loop
				} else {
					kind = .Token_Ident
					n := q - tok_pos
					if n >= 2 && n <= 11 {
						lb0 := (cast(^u8)(scan_base + uintptr(tok_pos)))^
						lb1 := (cast(^u8)(scan_base + uintptr(tok_pos + 1)))^
						slot_idx := (n << 10) | ((int(lb0) & 31) << 5) | (int(lb1) & 31)
						slot := (cast(^u8)(kw_slot_addr + uintptr(slot_idx)))^
						if slot != 0 {
							if slot == 255 {
								if lb0 == 'c' && lb1 == 'a' && (cast(^u8)(scan_base + uintptr(tok_pos + 2)))^ == 's' {
									c3 := (cast(^u8)(scan_base + uintptr(tok_pos + 3)))^
									if c3 == 'e' {
										kind = .Token_case
									} else if c3 == 't' {
										kind = .Token_cast
									}
								}
							} else if slot == 254 {
								if lb0 == 'n' && lb1 == 'o' &&
								   (cast(^u8)(scan_base + uintptr(tok_pos + 2)))^ == 't' &&
								   (cast(^u8)(scan_base + uintptr(tok_pos + 3)))^ == 'i' &&
								   (cast(^u8)(scan_base + uintptr(tok_pos + 4)))^ == 'n' {
									kind = .Token_not_in
									tokenizer_err_at(t, int(tok_pos), "Did you mean 'not_in'?")
								}
							} else {
								eq := false
								if n <= 8 {
									w := (cast(^u64)(scan_base + uintptr(tok_pos)))^
									if w & (cast(^u64)(kw_mask_addr + uintptr(slot) * 8))^ == (cast(^u64)(kw_word_addr + uintptr(slot) * 8))^ {
										eq = true
									}
								} else {
									w0 := (cast(^u64)(scan_base + uintptr(tok_pos)))^
									w1 := (cast(^u64)(scan_base + uintptr(tok_pos + 8)))^
									if w0 == (cast(^u64)(kw_word_addr + uintptr(slot) * 8))^ &&
									   w1 & (cast(^u64)(kw_mask2_addr + uintptr(slot) * 8))^ == (cast(^u64)(kw_word2_addr + uintptr(slot) * 8))^ {
										eq = true
									}
								}
								if eq {
									kind = Token_Kind(slot)
								}
							}
						}
					}
					next_p = q
				}
		} else if d == DISPATCH_NUMBER {
				t.curr = curr
				t.read_curr = curr + 1
				t.curr_rune = rune(b0)
				t.line_count = line_count
				t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
				scan_number_to_token(t, token, false)
				semicolon_check(t, token)
				curr = t.curr
				line_count = t.line_count
				prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
				out_ptr = out_ptr + size_of(Token)
				continue lex_loop
		} else {
				if d != DISPATCH_SWITCH {
					kind = Token_Kind(d)
					next_p = curr + 1
				} else {
					switch b0 {
					case '\n':
						line_count = line_count + 1
						curr = curr + 1
						token.kind = .Token_Semicolon
						token.pos = u32(tok_pos)
						token.line = u32(tok_line)
						token.text = "\n"
						token.end = u32(tok_pos + 1)
						prev_kind = Token_Kind.Token_Semicolon
						out_ptr = out_ptr + size_of(Token)
						continue lex_loop
					case '\\':
						t.curr = curr + 1
						t.line_count = line_count
						t.insert_semicolon = false
						tmp: [1]Token
						_ = lex_tokens(t, tmp[:], scan, 1)
						token^ = tmp[0]
						if token.line == u32(tok_line) {
							tokenizer_err_at(t, tok_pos + 1, "Expected a newline after \\")
						}
						curr = t.curr
						line_count = t.line_count
						prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
						out_ptr = out_ptr + size_of(Token)
						continue lex_loop
					case '\'':
						t.curr = curr
						t.read_curr = curr + 1
						t.curr_rune = rune(b0)
						t.line_count = line_count
						t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
						advance_to_next_rune(t)
						token.kind = .Token_Rune
						token.pos = u32(tok_pos)
						token.line = u32(tok_line)
						scan_rune_token(t, token)
						curr = t.curr
						line_count = t.line_count
						prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
						out_ptr = out_ptr + size_of(Token)
						continue lex_loop
					case '`', '"':
						t.curr = curr
						t.read_curr = curr + 1
						t.curr_rune = rune(b0)
						t.line_count = line_count
						t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
						advance_to_next_rune(t)
						token.kind = .Token_String
						token.pos = u32(tok_pos)
						token.line = u32(tok_line)
						scan_string_token(t, token, rune(b0))
						curr = t.curr
						line_count = t.line_count
						prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
						out_ptr = out_ptr + size_of(Token)
						continue lex_loop
					case '.':
						kind = .Token_Period
						p := curr + 1
						b0 := (cast(^u8)(scan_base + uintptr(p)))^
						if b0 == '.' {
							kind = .Token_Ellipsis
							p = p + 1
							if (cast(^u8)(scan_base + uintptr(p)))^ == '<' {
								kind = .Token_RangeHalf
								p = p + 1
							} else if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
								kind = .Token_RangeFull
								p = p + 1
							}
							next_p = p
						} else if b0 >= '0' && b0 <= '9' {
							t.curr = curr
							t.read_curr = curr + 1
							t.curr_rune = rune(b0)
							t.line_count = line_count
							t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
							advance_to_next_rune(t)
							scan_number_to_token(t, token, true)
							finish_token(t, token)
							curr = t.curr
							line_count = t.line_count
							prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
							out_ptr = out_ptr + size_of(Token)
							continue lex_loop
						} else {
							next_p = p
						}
					case '%':
						kind = .Token_Mod
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_ModEq
							p = p + 1
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '%' {
							kind = .Token_ModMod
							p = p + 1
							if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
								kind = .Token_ModModEq
								p = p + 1
							}
						}
						next_p = p
					case '*':
						kind = .Token_Mul
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_MulEq
							p = p + 1
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '*' {
							kind = .Token_MulMul
							p = p + 1
						}
						next_p = p
					case '=':
						kind = .Token_Eq
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_CmpEq
							p = p + 1
						}
						next_p = p
					case '~':
						kind = .Token_Xor
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_XorEq
							p = p + 1
						}
						next_p = p
					case '!':
						kind = .Token_Not
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_NotEq
							p = p + 1
						}
						next_p = p
					case '+':
						kind = .Token_Add
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_AddEq
							p = p + 1
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '+' {
							kind = .Token_Increment
							p = p + 1
						}
						next_p = p
					case '-':
						kind = .Token_Sub
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_SubEq
							p = p + 1
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '-' {
							kind = .Token_Decrement
							p = p + 1
							if (cast(^u8)(scan_base + uintptr(p)))^ == '-' {
								kind = .Token_Uninit
								p = p + 1
							}
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '>' {
							kind = .Token_ArrowRight
							p = p + 1
						}
						next_p = p
					case '#':
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '!' {
							q := p + 1
							for {
								bb := (cast(^u8)(scan_base + uintptr(q)))^
								if bb == '\n' || bb == 0 || bb >= 0x80 {
									break
								}
								q = q + 1
							}
							if q < end && ((cast(^u8)(scan_base + uintptr(q)))^ == 0 || (cast(^u8)(scan_base + uintptr(q)))^ >= 0x80) {
								t.curr = curr
								t.read_curr = curr + 1
								t.curr_rune = rune(b0)
								t.line_count = line_count
								t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
								advance_to_next_rune(t)
								token.kind = .Token_Comment
								token.pos = u32(tok_pos)
								token.line = u32(tok_line)
								scan_line_comment_token(t, token)
								curr = t.curr
								line_count = t.line_count
								prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
								out_ptr = out_ptr + size_of(Token)
								continue lex_loop
							} else {
								curr = q
								token.kind = .Token_Comment
								token.pos = u32(tok_pos)
								token.line = u32(tok_line)
								token.end = u32(q)
								token.text = text[tok_pos:q]
								out_ptr = out_ptr + size_of(Token)
								continue lex_loop
							}
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '+' {
							t.curr = curr
							t.read_curr = curr + 1
							t.curr_rune = rune(b0)
							t.line_count = line_count
							t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
							advance_to_next_rune(t)
							token.kind = .Token_FileTag
							token.pos = u32(tok_pos)
							token.line = u32(tok_line)
							scan_file_tag_token(t, token)
							curr = t.curr
							line_count = t.line_count
							prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
							out_ptr = out_ptr + size_of(Token)
							continue lex_loop
						} else {
							kind = .Token_Hash
							next_p = p
						}
					case '/':
						kind = .Token_Quo
						p := curr + 1
						b0 := (cast(^u8)(scan_base + uintptr(p)))^
						if b0 == '=' {
							kind = .Token_QuoEq
							p = p + 1
							next_p = p
						} else if b0 == '/' {
							q := p + 1
							// Comment text eight bytes at a time up to the first
							// newline, NUL or non-ASCII byte (the tail loop below
							// covers the rest and the sentinel).
							for q + 8 <= end {
								w := (cast(^u64)(scan_base + uintptr(q)))^
								special := zero_byte_mask(w ~ 0x0a0a0a0a0a0a0a0a) | zero_byte_mask(w) | (w & 0x8080808080808080)
								if special != 0 {
									for special & 0xff == 0 {
										special >>= 8
										q = q + 1
									}
									break
								}
								q = q + 8
							}
							for {
								bb := (cast(^u8)(scan_base + uintptr(q)))^
								if bb == '\n' || bb == 0 || bb >= 0x80 {
									break
								}
								q = q + 1
							}
							if q < end && ((cast(^u8)(scan_base + uintptr(q)))^ == 0 || (cast(^u8)(scan_base + uintptr(q)))^ >= 0x80) {
								t.curr = curr
								t.read_curr = curr + 1
								t.curr_rune = rune(b0)
								t.line_count = line_count
								t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
								advance_to_next_rune(t)
								token.kind = .Token_Comment
								token.pos = u32(tok_pos)
								token.line = u32(tok_line)
								scan_line_comment_token(t, token)
								curr = t.curr
								line_count = t.line_count
								prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
								out_ptr = out_ptr + size_of(Token)
								continue lex_loop
							} else {
								curr = q
								token.kind = .Token_Comment
								token.pos = u32(tok_pos)
								token.line = u32(tok_line)
								token.end = u32(q)
								token.text = text[tok_pos:q]
								out_ptr = out_ptr + size_of(Token)
								continue lex_loop
							}
						} else if b0 == '*' {
							t.curr = curr
							t.read_curr = curr + 1
							t.curr_rune = rune(b0)
							t.line_count = line_count
							t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
							advance_to_next_rune(t)
							token.kind = .Token_Comment
							token.pos = u32(tok_pos)
							token.line = u32(tok_line)
							scan_block_comment_token(t, token)
							curr = t.curr
							line_count = t.line_count
							prev_kind = t.insert_semicolon ? Token_Kind.Token_Ident : Token_Kind.Token_Semicolon
							out_ptr = out_ptr + size_of(Token)
							continue lex_loop
						} else {
							next_p = p
						}
					case '<':
						kind = .Token_Lt
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_LtEq
							p = p + 1
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '<' {
							kind = .Token_Shl
							p = p + 1
							if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
								kind = .Token_ShlEq
								p = p + 1
							}
						}
						next_p = p
					case '>':
						kind = .Token_Gt
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_GtEq
							p = p + 1
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '>' {
							kind = .Token_Shr
							p = p + 1
							if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
								kind = .Token_ShrEq
								p = p + 1
							}
						}
						next_p = p
					case '&':
						kind = .Token_And
						p := curr + 1
						b0 := (cast(^u8)(scan_base + uintptr(p)))^
						if b0 == '~' {
							kind = .Token_AndNot
							p = p + 1
							if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
								kind = .Token_AndNotEq
								p = p + 1
							}
						} else if b0 == '=' {
							kind = .Token_AndEq
							p = p + 1
						} else if b0 == '&' {
							kind = .Token_CmpAnd
							p = p + 1
							if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
								kind = .Token_CmpAndEq
								p = p + 1
							}
						}
						next_p = p
					case '|':
						kind = .Token_Or
						p := curr + 1
						if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
							kind = .Token_OrEq
							p = p + 1
						} else if (cast(^u8)(scan_base + uintptr(p)))^ == '|' {
							kind = .Token_CmpOr
							p = p + 1
							if (cast(^u8)(scan_base + uintptr(p)))^ == '=' {
								kind = .Token_CmpOrEq
								p = p + 1
							}
						}
						next_p = p
					case:
						tokenizer_err_at(t, int(tok_pos), "Illegal character: %c (%d)", rune(b0), rune(b0))
						curr = curr + 1
						token.kind = .Token_Invalid
						token.pos = u32(tok_pos)
						token.line = u32(tok_line)
						token.end = u32(curr)
						token.text = transmute(string)Raw_String{data = cast([^]u8)(base_text + uintptr(tok_pos)), len = 1}
						out_ptr = out_ptr + size_of(Token)
						continue lex_loop
					}
				}
			}
		curr = next_p
		// Token is 32 bytes with this exact layout: text{ptr,len}, pos u32,
		// end u32, line u32, kind u8 + 3 padding bytes. Store it as four
		// 64-bit words to avoid four lvalue-address field writes and a
		// bounds-checked slice construction.
		taddr := out_ptr
		(cast(^u64)taddr)^ = u64(base_text + uintptr(tok_pos))
		(cast(^u64)(taddr + 8))^ = u64(curr - tok_pos)
		(cast(^u64)(taddr + 16))^ = u64(u32(tok_pos)) | (u64(u32(curr)) << 32)
		(cast(^u64)(taddr + 24))^ = u64(tok_line) | (u64(u8(kind)) << 32)
		prev_kind = kind
		out_ptr = out_ptr + size_of(Token)
	}
	t.curr = curr
	t.line_count = line_count
	t.insert_semicolon = (cast(^u8)(semi_addr + uintptr(u8(prev_kind))))^ == 1
	count := int((out_ptr - out_base) / size_of(Token))
	return out_slice[:count]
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
	t: Lexer
	init_tokenizer(&t, file, diags)

	// Odin averages ~4 bytes per token; /3 keeps the buffer from regrowing on
	// dense files (append doubles, which memsets and copies the whole array).
	cap := len(file.text) / 3 + 32
	if cap < 32 {
		cap = 32
	}
	tokens := non_zero_make([]Token, cap)
	// +8: the scanners read a u16/u64 ahead of the cursor, so the buffer is
	// padded with zero bytes past the source (non_zero_make does not zero).
	scan := non_zero_make([]u8, len(file.text) + 8)
	copy(scan, file.text)
	(cast(^u64)(uintptr(raw_data(scan)) + uintptr(len(file.text))))^ = 0
	res := lex_tokens(&t, tokens, scan, 0)
	delete(scan)
	return res
}
