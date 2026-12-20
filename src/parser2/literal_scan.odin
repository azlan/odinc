// Literal scanning for parser2 lowering.
//
// The official-shaped AST keeps only token text, but the lowering needs some
// decoded literal values (integer/float/char values, string contents) to fill
// ast.Expr. lexer2 produces the official token stream and carries no values,
// so this file scans a single literal from the source text on demand: the
// same scanner the retired production lexer used, kept here because parser2 is
// now the only frontend. Scanning is deterministic from a token start, so the
// result matches what a full pass would have produced at that position, at the
// cost of one literal rather than one file.

package parser2

import "../diag"
import "../source"
import "core:math"
import "core:math/big"
import "core:strconv"

Lit_Flags :: enum u8 {
	Imaginary,
	Int_Overflow,
}

// Literal payloads are mutually exclusive by token kind, so they share one
// 16-byte raw union.
Lit_Num :: struct #raw_union {
	int: struct {
		value: u64,
		hi:    u64,
	},
	float: struct {
		value: f64,
		bits:  u64,
	},
}

Lit_Kind :: enum u8 {
	Invalid,
	Ident,
	Int_Lit,
	Float_Lit,
	Char_Lit,
	String_Lit,
	Kw_True,
	Kw_False,
	Kw_Nil,
	Other,
}

Lit_Token :: struct {
	kind:           Lit_Kind,
	flags:          bit_set[Lit_Flags; u8],
	float_ndigits:  u8,
	imag_component: u8,
	pos:            u32,
	end:            u32,
	num:            Lit_Num,
	// Correctly rounded f64 image of an integer literal whose magnitude
	// overflowed 128 bits (0 otherwise): the saturated 128-bit value cannot
	// round correctly, but the exact digits still can.
	float_mag:      f64,
}

Lit_Lexer :: struct {
	file:  ^source.File,
	diags: ^diag.List,
	pos:   int,
	line:  int,
}

// scan_literal_at scans the single token starting at `pos`.
scan_literal_at :: proc(file: ^source.File, diags: ^diag.List, pos: int) -> Lit_Token {
	if file == nil || pos < 0 || pos >= len(file.text) {
		return Lit_Token{kind = .Invalid}
	}
	l := Lit_Lexer{file = file, diags = diags, pos = pos}
	return scan_lit_token(&l)
}

@(private="package")
scan_lit_token :: proc(l: ^Lit_Lexer) -> Lit_Token #no_bounds_check {
	text := l.file.text
	start := l.pos
	c := text[start]
	if is_ident_start(c) {
		p := start + 1
		n := len(text)
		for p+1 < n && is_ident_continue(text[p]) && is_ident_continue(text[p + 1]) {
			p += 2
		}
		if p < n && is_ident_continue(text[p]) {
			p += 1
		}
		l.pos = p
		kind := Lit_Kind.Ident
		switch text[start:p] {
		case "true":
			kind = .Kw_True
		case "false":
			kind = .Kw_False
		case "nil":
			kind = .Kw_Nil
		}
		return Lit_Token{kind = kind, pos = u32(start), end = u32(p)}
	}
	if is_digit(c) {
		return scan_number(l)
	}
	if c == '.' && l.pos+1 < len(text) && is_digit(text[l.pos + 1]) {
		return scan_number(l)
	}
	if c == '`' {
		return scan_raw_string(l)
	}
	if c == '"' {
		return scan_string(l)
	}
	if c == '\'' {
		return scan_char(l)
	}
	l.pos = start + 1
	return Lit_Token{kind = .Other, pos = u32(start), end = u32(l.pos)}
}


IDENT_START := [256]bool{
	false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false,
	false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false,
	false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false,
	false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false,
	false, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, false, false, false, false, true,
	false, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, false, false, false, false, false,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
}

IDENT_CONTINUE := [256]bool{
	false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false,
	false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false,
	false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false,
	true, true, true, true, true, true, true, true, true, true, false, false, false, false, false, false,
	false, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, false, false, false, false, true,
	false, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, false, false, false, false, false,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
	true, true, true, true, true, true, true, true, true, true, true, true, true, true, true, true,
}


is_ident_start :: #force_inline proc(c: u8) -> bool {
	return IDENT_START[c]
}

is_ident_continue :: #force_inline proc(c: u8) -> bool {
	return IDENT_CONTINUE[c]
}

is_digit :: #force_inline proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

digit_value :: #force_inline proc(c: u8) -> (value: u64, ok: bool) #no_bounds_check {
	switch {
	case c >= '0' && c <= '9':
		return u64(c - '0'), true
	case c >= 'a' && c <= 'f':
		return u64(c - 'a' + 10), true
	case c >= 'A' && c <= 'F':
		return u64(c - 'A' + 10), true
	}
	return 0, false
}

tok_of :: #force_inline proc(kind: Lit_Kind, start, end: int) -> Lit_Token {
	return Lit_Token{kind = kind, pos = u32(start), end = u32(end)}
}

scan_char :: proc(l: ^Lit_Lexer) -> Lit_Token #no_bounds_check {
	text := l.file.text
	start := l.pos
	l.pos += 1 // opening quote
	if l.pos >= len(text) || text[l.pos] == '\n' {
		diag.add(l.diags, start, "unterminated character literal")
		return tok_of(.Invalid, start, l.pos)
	}
	value := u64(0)
	c := text[l.pos]
	if c == '\\' {
		l.pos += 1
		if l.pos >= len(text) {
			diag.add(l.diags, start, "unterminated character literal")
			return tok_of(.Invalid, start, l.pos)
		}
		e := text[l.pos]
		l.pos += 1
		switch e {
		case 'n':  value = '\n'
		case 'r':  value = '\r'
		case 't':  value = '\t'
		case '\\': value = '\\'
		case '"':  value = '"'
		case '\'': value = '\''
		case 'a':  value = 7
		case 'b':  value = 8
		case 'f':  value = 12
		case 'v':  value = 11
		case 'e':  value = 27
		case '0', '1', '2', '3', '4', '5', '6', '7':
			value = u64(e - '0')
			for d in 0 ..< 2 {
				if l.pos < len(text) && text[l.pos] >= '0' && text[l.pos] <= '7' {
					value = (value << 3) | u64(text[l.pos] - '0')
					l.pos += 1
				} else {
					break
				}
			}
		case 'x':
			if l.pos + 1 >= len(text) {
				diag.add(l.diags, start, "incomplete hex escape sequence")
				return tok_of(.Invalid, start, l.pos)
			}
			hi, hi_ok := digit_value(text[l.pos])
			lo, lo_ok := digit_value(text[l.pos + 1])
			if !hi_ok || !lo_ok || hi >= 16 || lo >= 16 {
				diag.add(l.diags, start, "invalid hex escape sequence")
				return tok_of(.Invalid, start, l.pos)
			}
			value = (hi << 4) | lo
			l.pos += 2
		case 'u', 'U':
			ndigits := 4 if e == 'u' else 8
			if l.pos + ndigits > len(text) {
				diag.add(l.diags, start, "incomplete unicode escape sequence")
				return tok_of(.Invalid, start, l.pos)
			}
			cp: u64 = 0
			valid := true
			for d in 0 ..< ndigits {
				dv, dv_ok := digit_value(text[l.pos + d])
				if !dv_ok || dv >= 16 { valid = false }
				cp = (cp << 4) | u64(dv)
			}
			if !valid || cp > 0x10FFFF {
				diag.add(l.diags, start, "invalid unicode escape sequence")
				return tok_of(.Invalid, start, l.pos)
			}
			value = cp
			l.pos += ndigits
		case:
			diag.add(l.diags, start, "unsupported escape sequence '\\%c'", rune(e))
			return tok_of(.Invalid, start, l.pos)
		}
	} else {
		if c == '\'' {
			diag.add(l.diags, start, "empty character literal")
			return tok_of(.Invalid, start, l.pos)
		}
		// Decode one UTF-8 rune (char literals are runes).
		if c < 0x80 {
			value = u64(c)
			l.pos += 1
		} else if c >= 0xC0 && c < 0xE0 && l.pos + 1 < len(text) {
			value = u64(c & 0x1F) << 6 | u64(text[l.pos + 1] & 0x3F)
			l.pos += 2
		} else if c >= 0xE0 && c < 0xF0 && l.pos + 2 < len(text) {
			value = u64(c & 0x0F) << 12 | u64(text[l.pos + 1] & 0x3F) << 6 | u64(text[l.pos + 2] & 0x3F)
			l.pos += 3
		} else if c >= 0xF0 && l.pos + 3 < len(text) {
			value = u64(c & 0x07) << 18 | u64(text[l.pos + 1] & 0x3F) << 12 | u64(text[l.pos + 2] & 0x3F) << 6 | u64(text[l.pos + 3] & 0x3F)
			l.pos += 4
		} else {
			diag.add(l.diags, start, "invalid UTF-8 in character literal")
			return tok_of(.Invalid, start, l.pos + 1)
		}
	}
	if l.pos >= len(text) || text[l.pos] != '\'' {
		diag.add(l.diags, start, "unterminated character literal; expected closing quote")
		return tok_of(.Invalid, start, l.pos)
	}
	l.pos += 1 // closing quote
	return Lit_Token{kind = .Char_Lit, pos = u32(start), end = u32(l.pos), num = {int = {value = value}}}
}

scan_raw_string :: proc(l: ^Lit_Lexer) -> Lit_Token #no_bounds_check {
	text := l.file.text
	start := l.pos
	// Triple-backtick raw strings (like Python triple quotes) close at the
	// first run of three backticks; otherwise a single backtick closes.
	if l.pos + 2 < len(text) && text[l.pos] == '`' && text[l.pos + 1] == '`' && text[l.pos + 2] == '`' {
		l.pos += 3
		for l.pos < len(text) {
			c := text[l.pos]
			l.pos += 1
			if c == '\n' {
				l.line += 1
			}
			if c == '`' && l.pos + 1 < len(text) && text[l.pos] == '`' && text[l.pos + 1] == '`' {
				l.pos += 2
				return tok_of(.String_Lit, start, l.pos)
			}
		}
		diag.add(l.diags, start, "unterminated raw string literal")
		return tok_of(.Invalid, start, l.pos)
	}
	l.pos += 1 // opening backtick
	for l.pos < len(text) {
		if text[l.pos] == '\n' {
			l.line += 1
		}
		if text[l.pos] == '`' {
			l.pos += 1
			return tok_of(.String_Lit, start, l.pos)
		}
		l.pos += 1
	}
	diag.add(l.diags, start, "unterminated raw string literal")
	return tok_of(.Invalid, start, l.pos)
}

scan_string :: proc(l: ^Lit_Lexer) -> Lit_Token #no_bounds_check {
	text := l.file.text
	start := l.pos
	// Triple-quoted strings (Python-style) may span lines and close at the
	// first run of three quotes; escapes are still processed.
	if l.pos + 2 < len(text) && text[l.pos] == '"' && text[l.pos + 1] == '"' && text[l.pos + 2] == '"' {
		l.pos += 3
		for l.pos < len(text) {
			c := text[l.pos]
			l.pos += 1
			if c == '\n' {
				l.line += 1
				continue
			}
			if c == '\\' {
				if l.pos < len(text) {
					if text[l.pos] == '\n' {
						l.line += 1
					}
					l.pos += 1
				}
				continue
			}
			if c == '"' && l.pos + 1 < len(text) && text[l.pos] == '"' && text[l.pos + 1] == '"' {
				l.pos += 2
				return tok_of(.String_Lit, start, l.pos)
			}
		}
		diag.add(l.diags, start, "unterminated string literal")
		return tok_of(.Invalid, start, l.pos)
	}
	l.pos += 1 // opening quote
	closed := false

	for l.pos < len(text) {
		c := text[l.pos]
		if c == '\n' {
			break
		}
		if c == '\\' {
			if l.pos + 1 >= len(text) {
				break
			}
			l.pos += 2
			continue
		}
		if c == '"' {
			l.pos += 1
			closed = true
			break
		}
		l.pos += 1
	}

	if !closed {
		diag.add(l.diags, start, "unterminated string literal")
		return tok_of(.Invalid, start, l.pos)
	}
	return tok_of(.String_Lit, start, l.pos)
}

scan_number :: proc(l: ^Lit_Lexer) -> Lit_Token #no_bounds_check {
	text := l.file.text

	// 0h... hex-float bit-pattern literals (4 hex digits = f16 bits, 8 = f32, 16 = f64).
	if text[l.pos] == '0' && l.pos + 1 < len(text) && text[l.pos + 1] == 'h' {
		start_pos := l.pos
		l.pos += 2
		bits: u64 = 0
		ndigits := 0
		for l.pos < len(text) {
			if text[l.pos] == '_' {
				l.pos += 1
				continue
			}
			dv, dv_ok := digit_value(text[l.pos])
			if !dv_ok || dv >= 16 {
				break
			}
			bits = (bits << 4) | u64(dv)
			ndigits += 1
			l.pos += 1
		}
		fv: f64
		if ndigits <= 4 {
			h := u16(bits)
			sign := (u32(h & 0x8000) << 16)
			exp := u32((h >> 10) & 0x1F)
			mant := u32(h & 0x3FF)
			f32bits: u32
			if exp == 0 {
				if mant == 0 {
					f32bits = sign
				} else {
					e := i32(-14)
					for (mant & 0x400) == 0 {
						mant <<= 1
						e -= 1
					}
					mant &= 0x3FF
					f32bits = sign | (u32(e + 127) << 23) | (mant << 13)
				}
			} else if exp == 31 {
				f32bits = sign | 0x7F800000 | (mant << 13)
			} else {
				f32bits = sign | ((exp + 112) << 23) | (mant << 13)
			}
			fv = f64(transmute(f32)f32bits)
		} else if ndigits <= 8 {
			fv = f64(transmute(f32)u32(bits))
		} else {
			fv = transmute(f64)bits
		}
		tok := Lit_Token{kind = .Float_Lit, pos = u32(start_pos), end = u32(l.pos), float_ndigits = u8(ndigits)}
		tok.num.float.value = fv
		tok.num.float.bits = bits
		return tok
	}

	// Hex, octal and binary prefixes are always integer literals.
	if text[l.pos] == '0' && l.pos + 1 < len(text) {
		switch text[l.pos + 1] {
		case 'x', 'X', 'o', 'O', 'b', 'B':
			return scan_int(l)
		}
	}

	// Look ahead to decide whether this is a decimal float. A dot followed by
	// an identifier start is left for postfix field access (e.g. `1.foo`).
	pos := l.pos
	for pos < len(text) && (is_digit(text[pos]) || text[pos] == '_') {
		pos += 1
	}
	has_dot := false
	if pos < len(text) && text[pos] == '.' {
		next_is_digit := pos + 1 < len(text) && is_digit(text[pos + 1])
		next_is_ident := pos + 1 < len(text) && is_ident_start(text[pos + 1])
		next_is_dot := pos + 1 < len(text) && text[pos + 1] == '.'
		if next_is_digit || (!next_is_ident && !next_is_dot) {
			has_dot = true
			pos += 1
			for pos < len(text) && (is_digit(text[pos]) || text[pos] == '_') {
				pos += 1
			}
		}
	}
	has_exp := false
	if pos < len(text) && (text[pos] == 'e' || text[pos] == 'E') {
		epos := pos + 1
		if epos < len(text) && (text[epos] == '+' || text[epos] == '-') {
			epos += 1
		}
		if epos < len(text) && is_digit(text[epos]) {
			has_exp = true
		}
	}
	if !has_dot && !has_exp {
		return scan_int(l)
	}
	return scan_float(l)
}

scan_float :: proc(l: ^Lit_Lexer) -> Lit_Token #no_bounds_check {
	text := l.file.text
	start := l.pos

	for l.pos < len(text) && (is_digit(text[l.pos]) || text[l.pos] == '_') {
		l.pos += 1
	}
	if l.pos < len(text) && text[l.pos] == '.' {
		l.pos += 1
		for l.pos < len(text) && (is_digit(text[l.pos]) || text[l.pos] == '_') {
			l.pos += 1
		}
	}
	if l.pos < len(text) && (text[l.pos] == 'e' || text[l.pos] == 'E') {
		l.pos += 1
		if l.pos < len(text) && (text[l.pos] == '+' || text[l.pos] == '-') {
			l.pos += 1
		}
		for l.pos < len(text) && (is_digit(text[l.pos]) || text[l.pos] == '_') {
			l.pos += 1
		}
	}

	imaginary := false
	imag_component_f := 0
	if l.pos < len(text) && (text[l.pos] == 'i' || text[l.pos] == 'j' || text[l.pos] == 'k') && (l.pos + 1 >= len(text) || !is_ident_continue(text[l.pos + 1])) {
		imaginary = true
		if text[l.pos] == 'j' { imag_component_f = 1 }
		if text[l.pos] == 'k' { imag_component_f = 2 }
		l.pos += 1
	}
	invalid_suffix := false
	if l.pos < len(text) && is_ident_continue(text[l.pos]) {
		diag.add(l.diags, start, "invalid digit %q in floating-point literal", rune(text[l.pos]))
		invalid_suffix = true
		for l.pos < len(text) && is_ident_continue(text[l.pos]) {
			l.pos += 1
		}
	}

	raw := text[start:l.pos]
	if imaginary {
		raw = text[start:l.pos - 1]
	}
	value: f64 = 0
	ok := false
	if !invalid_suffix {
		cleaned := raw
		has_underscore := false
		for i in 0 ..< len(raw) {
			if raw[i] == '_' {
				has_underscore = true
				break
			}
		}
		buf: []u8
		if has_underscore {
			buf = make([]u8, len(raw))
			j := 0
			for i in 0 ..< len(raw) {
				if raw[i] != '_' {
					buf[j] = raw[i]
					j += 1
				}
			}
			cleaned = string(buf[:j])
		}
		value, ok = strconv.parse_f64(cleaned)
		// The cleaned buffer must outlive parse_f64: deleting it inside the
		// `if` above would leave `cleaned` dangling while it is parsed.
		if has_underscore {
			delete(buf)
		}
		// The official tokenizer accepts overflow (strtod's ERANGE) as an
		// infinity; only genuinely malformed literals are errors.
		if !ok && math.is_inf(value) {
			ok = true
		}
		if !ok {
			diag.add(l.diags, start, "invalid floating-point literal")
		}
	}

	tok := Lit_Token{
		kind = .Float_Lit,
		pos = u32(start),
		end = u32(l.pos),
		imag_component = u8(imag_component_f),
	}
	tok.num.float.value = value if ok else 0
	if imaginary {
		tok.flags |= {.Imaginary}
	}
	return tok
}

scan_int :: proc(l: ^Lit_Lexer) -> Lit_Token #no_bounds_check {
	text := l.file.text
	start := l.pos
	n := len(text)

	// Fast path: a short digit run in a supported base that cannot overflow
	// u64 and ends at a non-identifier byte. Most literals in real code hit
	// this; the general scanner (wide values, separators, suffixes, invalid
	// digits) lives in its own proc so this path keeps a small frame.
	p := start
	base := u64(10)
	max_digits := 19
	if text[p] == '0' && p + 1 < n {
		switch text[p + 1] {
		case 'x', 'X':
			base, max_digits, p = 16, 16, p + 2
		case 'o', 'O':
			base, max_digits, p = 8, 21, p + 2
		case 'b', 'B':
			base, max_digits, p = 2, 64, p + 2
		}
	}
	v := u64(0)
	nd := 0
	if base == 10 {
		for p < n {
			d := text[p] - '0'
			if d > 9 {
				break
			}
			v = v * 10 + u64(d)
			p += 1
			nd += 1
		}
	} else {
		for p < n && nd < max_digits {
			d, d_ok := digit_value(text[p])
			if !d_ok || d >= base {
				break
			}
			v = v * base + d
			p += 1
			nd += 1
		}
	}
	if nd > 0 && nd <= max_digits && (p >= n || !is_ident_continue(text[p])) {
		l.pos = p
		tok := Lit_Token{kind = .Int_Lit, pos = u32(start), end = u32(p)}
		tok.num.int.value = v
		return tok
	}

	return scan_int_general(l, start)
}

scan_int_general :: proc(l: ^Lit_Lexer, start: int) -> Lit_Token #no_bounds_check {
	text := l.file.text

	base := u64(10)

	if text[l.pos] == '0' && l.pos + 1 < len(text) {
		switch text[l.pos + 1] {
		case 'x', 'X':
			base = 16
			l.pos += 2
		case 'o', 'O':
			base = 8
			l.pos += 2
		case 'b', 'B':
			base = 2
			l.pos += 2
		}
	}
	digits_start := l.pos

	max_u128 := ~u128(0)
	b128 := u128(base)
	// Digit counts up to these bounds can never overflow 64/128 bits, so the
	// wide arithmetic and the (expensive) 128-bit division overflow check are
	// only needed for the rare long literal.
	safe_digits := 0
	safe64 := 0
	switch base {
	case 10:
		safe_digits = 38
		safe64 = 19
	case 16:
		safe_digits = 31
		safe64 = 15
	case 8:
		safe_digits = 42
		safe64 = 20
	case 2:
		safe_digits = 127
		safe64 = 62
	}
	value := u128(0)
	value64: u64 = 0
	wide := false
	digits := 0
	valid := true
	int_overflow := false

	imaginary := false
	imag_component_i := 0
	for l.pos < len(text) && is_ident_continue(text[l.pos]) {
		c := text[l.pos]
		l.pos += 1
		if (c == 'i' || c == 'j' || c == 'k') && (l.pos >= len(text) || !is_ident_continue(text[l.pos])) {
			imaginary = true
			if c == 'j' { imag_component_i = 1 }
			if c == 'k' { imag_component_i = 2 }
			break
		}
		if c == '_' {
			continue
		}
		d, ok := digit_value(c)
		if !ok || d >= base {
			if valid {
				diag.add(l.diags, start, "invalid digit %q in integer literal", rune(c))
			}
			valid = false
			continue
		}
		digits += 1
		if int_overflow {
			continue
		}
		if !wide {
			if digits <= safe64 {
				value64 = value64 * base + d
				continue
			}
			wide = true
			value = u128(value64)
		}
		if digits > safe_digits && value > (max_u128 - u128(d)) / b128 {
			// Keep a saturated value so the literal can still serve as a
			// float bound; integer contexts reject it in sema.
			int_overflow = true
			value = max_u128
			continue
		}
		value = value * b128 + u128(d)
	}
	if !wide {
		value = u128(value64)
	}

	if digits == 0 && valid {
		diag.add(l.diags, start, "no digits in integer literal")
		valid = false
	}

	v64 := u64(value) if valid else 0
	hi64 := u64(value >> 64) if valid else 0
	tok := Lit_Token{
		kind = .Int_Lit,
		pos = u32(start),
		end = u32(l.pos),
		imag_component = u8(imag_component_i),
	}
	tok.num.int.value = v64
	tok.num.int.hi = hi64
	if int_overflow {
		tok.flags |= {.Int_Overflow}
		// The saturated value cannot round to f64 correctly; the exact
		// digits can. Re-read them into a big integer and round once.
		tok.float_mag = exact_int_text_to_f64(text[digits_start:l.pos], base)
	}
	if imaginary {
		tok.flags |= {.Imaginary}
	}
	return tok
}

// exact_int_text_to_f64 returns the correctly rounded f64 of the integer
// spelled by `text` in `base` (underscores allowed), or 0 when it cannot be
// parsed.
@(private)
exact_int_text_to_f64 :: proc(text: string, base: u64) -> f64 {
	digits := make([dynamic]u8, 0, len(text))
	defer delete(digits)
	for i in 0 ..< len(text) {
		ch := text[i]
		if ch == '_' {
			continue
		}
		d, ok := digit_value(ch)
		if !ok || u64(d) >= base {
			break
		}
		append(&digits, ch)
	}
	if len(digits) == 0 {
		return 0
	}
	num: big.Int
	big.string_to_int(&num, string(digits[:]), i8(base))
	rat: big.Rat
	big.rat_set_int(&rat, &num)
	value, _, _ := big.rat_to_f64(&rat)
	return value
}

// exact_decimal_parts extracts the exact decimal value of a float literal
// text: value = mant * 10^exp10. ok is false when the significant digits do
// not fit a u128 mantissa (the caller then keeps only the f64 approximation).
// An imaginary suffix is not part of the number and must already be removed.
exact_decimal_parts :: proc(text: string) -> (mant_lo, mant_hi: u64, exp10: i32, ok: bool) {
	n := len(text)
	first := -1 // index of the first significant (nonzero) digit
	last := -1 // index of the last significant digit
	digit_index := 0
	frac_digits := 0
	seen_dot := false
	i := 0
	for i < n {
		c := text[i]
		if c == '_' {
			i += 1
			continue
		}
		if c == '.' {
			seen_dot = true
			i += 1
			continue
		}
		if c == 'e' || c == 'E' || c < '0' || c > '9' {
			break
		}
		if seen_dot {
			frac_digits += 1
		}
		if c != '0' {
			if first < 0 {
				first = digit_index
			}
			last = digit_index
		}
		digit_index += 1
		i += 1
	}
	total_digits := digit_index
	exp_part: i64 = 0
	if i < n && (text[i] == 'e' || text[i] == 'E') {
		i += 1
		negative := false
		if i < n && (text[i] == '+' || text[i] == '-') {
			negative = text[i] == '-'
			i += 1
		}
		for i < n && (text[i] == '_' || (text[i] >= '0' && text[i] <= '9')) {
			if text[i] != '_' && exp_part < 1_000_000 {
				exp_part = exp_part * 10 + i64(text[i] - '0')
			}
			i += 1
		}
		if negative {
			exp_part = -exp_part
		}
	}
	if first < 0 {
		return 0, 0, 0, true // zero
	}
	if last - first + 1 > 38 {
		return 0, 0, 0, false
	}
	m: u128 = 0
	digit_index = 0
	for j := 0; j < n; j += 1 {
		c := text[j]
		if c == '_' {
			continue
		}
		if c == '.' {
			continue
		}
		if c == 'e' || c == 'E' || c < '0' || c > '9' {
			break
		}
		if digit_index >= first && digit_index <= last {
			m = m * 10 + u128(c - '0')
		}
		digit_index += 1
	}
	// Trailing zeros past the last significant digit are dropped from the
	// mantissa, so the exponent gains one per dropped digit.
	exp_total := exp_part - i64(frac_digits) + i64(total_digits - 1 - last)
	if exp_total > 1_000_000 {
		exp_total = 1_000_000
	}
	if exp_total < -1_000_000 {
		exp_total = -1_000_000
	}
	return u64(m), u64(m >> 64), i32(exp_total), true
}
