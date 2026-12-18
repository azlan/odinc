package lexer

import "../source"
import "../diag"
import "core:math"
import "core:strconv"

foreign import libc "system:c"
foreign libc {
	memchr :: proc(ptr: rawptr, value: i32, count: int) -> rawptr ---
}

Token_Kind :: enum u8 {
	Invalid,
	EOF,

	Ident,
	Int_Lit,
	Float_Lit,
	Char_Lit,
	String_Lit,

	Kw_Package,
	Kw_Proc,
	Kw_Return,
	Kw_If,
	Kw_Else,
	Kw_For,
	Kw_Break,
	Kw_Continue,
	Kw_Defer,
	Kw_Switch,
	Kw_Case,
	Kw_True,
	Kw_False,
	Kw_Nil,
	Kw_Struct,
	Kw_Enum,
	Kw_Distinct,
	Kw_Using,
	Kw_When,
	Kw_Union,
	Kw_In,
	Kw_Not_In,
	Kw_Fallthrough,
	Hash,
	Dollar,
	At,
	Question,

	LParen,
	RParen,
	LBrace,
	RBrace,
	LBracket,
	RBracket,
	Comma,
	Dot,
	Dot_Dot,
	Semicolon,

	Colon,
	Colon_Colon,
	Colon_Equals,
	Arrow,

	Assign,
	Plus,
	Minus,
	Star,
	Slash,
	Percent,
	Amp,
	Pipe,
	Caret,
	Bang,
	Tilde,

	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	AndAnd,
	OrOr,

	Plus_Equals,
	Minus_Equals,
	Star_Equals,
	Slash_Equals,
	Percent_Equals,
	Amp_Equals,
	Pipe_Equals,
	Caret_Equals,
	Amp_Tilde,
	Amp_Tilde_Equals,
	Tilde_Equals,
	Lt_Lt,
	Gt_Gt,
	Lt_Lt_Equals,
	Gt_Gt_Equals,
	AndAnd_Equals,
	OrOr_Equals,
	Percent_Percent,
	Percent_Percent_Equals,
}

Token_Flags :: enum u8 {
	Imaginary,
	Int_Overflow,
}

// Literal payloads are mutually exclusive by token kind, so they share one
// 16-byte raw union. Together with 32-bit positions this keeps Token at 32
// bytes, small enough that copies are a few moves instead of a memmove call.
Token_Num :: struct #raw_union {
	int: struct {
		value: u64,
		hi: u64,
	},
	float: struct {
		value: f64,
		bits: u64,
	},
}

Token :: struct {
	// Packed flags first so the 4-byte-aligned positions below need no padding.
	kind: Token_Kind,
	flags: bit_set[Token_Flags; u8],
	float_ndigits: u8,
	imag_component: u8,
	pos: u32,
	end: u32,
	line: u32,
	num: Token_Num,
}

token_kind_name :: proc(kind: Token_Kind) -> string {
	switch kind {
	case .Invalid:        return "invalid token"
	case .EOF:            return "end of file"
	case .Ident:          return "identifier"
	case .Int_Lit:        return "integer literal"
	case .Float_Lit:      return "float literal"
	case .Char_Lit:       return "character literal"
	case .String_Lit:     return "string literal"
	case .Kw_Package:     return "'package'"
	case .Kw_Proc:        return "'proc'"
	case .Kw_Return:      return "'return'"
	case .Kw_If:          return "'if'"
	case .Kw_Else:        return "'else'"
	case .Kw_For:         return "'for'"
	case .Kw_Break:       return "'break'"
	case .Kw_Continue:    return "'continue'"
	case .Kw_Defer:       return "'defer'"
	case .Kw_Switch:      return "'switch'"
	case .Kw_Case:        return "'case'"
	case .Kw_True:        return "'true'"
	case .Kw_False:       return "'false'"
	case .Kw_Nil:         return "'nil'"
	case .Kw_Struct:      return "'struct'"
	case .Kw_Enum:        return "'enum'"
	case .Kw_Distinct:    return "'distinct'"
	case .Kw_Using:       return "'using'"
	case .Kw_When:        return "'when'"
	case .Kw_Union:       return "'union'"
	case .Kw_In:          return "'in'"
	case .Kw_Not_In:      return "'not_in'"
	case .Kw_Fallthrough: return "'fallthrough'"
	case .Hash:           return "'#'"
	case .Dollar:         return "'$'"
	case .At:             return "'@'"
	case .Question:      return "'?'"
	case .LParen:         return "'('"
	case .RParen:         return "')'"
	case .LBrace:         return "'{'"
	case .RBrace:         return "'}'"
	case .LBracket:       return "'['"
	case .RBracket:       return "']'"
	case .Comma:          return "','"
	case .Dot:            return "'.'"
	case .Dot_Dot:        return "'..'"
	case .Semicolon:      return "';'"
	case .Colon:          return "':'"
	case .Colon_Colon:    return "'::'"
	case .Colon_Equals:   return "':='"
	case .Arrow:          return "'->'"
	case .Assign:         return "'='"
	case .Plus:           return "'+'"
	case .Minus:          return "'-'"
	case .Star:           return "'*'"
	case .Slash:          return "'/'"
	case .Percent:        return "'%'"
	case .Amp:            return "'&'"
	case .Pipe:           return "'|'"
	case .Caret:          return "'^'"
	case .Bang:           return "'!'"
	case .Tilde:          return "'~'"
	case .Eq:             return "'=='"
	case .Ne:             return "'!='"
	case .Lt:             return "'<'"
	case .Le:             return "'<='"
	case .Gt:             return "'>'"
	case .Ge:             return "'>='"
	case .AndAnd:         return "'&&'"
	case .OrOr:           return "'||'"
	case .Plus_Equals:    return "'+='"
	case .Minus_Equals:   return "'-='"
	case .Star_Equals:    return "'*='"
	case .Slash_Equals:   return "'/='"
	case .Percent_Equals: return "'%='"
	case .Amp_Equals:     return "'&='"
	case .Amp_Tilde:      return "'&~'"
	case .Amp_Tilde_Equals: return "'&~='"
	case .Tilde_Equals: return "'~='"
	case .Lt_Lt:          return "'<<'"
	case .Gt_Gt:          return "'>>'"
	case .Lt_Lt_Equals:   return "'<<='"
	case .Gt_Gt_Equals:   return "'>>='"
	case .AndAnd_Equals:  return "'&&='"
	case .OrOr_Equals:    return "'||='"
	case .Percent_Percent: return "'%%'"
	case .Percent_Percent_Equals: return "'%%='"
	case .Pipe_Equals:    return "'|='"
	case .Caret_Equals:   return "'^='"
	}
	return "unknown token"
}

@(private)
Lexer :: struct {
	file: ^source.File,
	diags: ^diag.List,
	pos: int,
	line: int,
}

lex_all :: proc(file: ^source.File, diags: ^diag.List) -> []Token #no_bounds_check {
	l := Lexer{file = file, diags = diags, line = 1}
	text_len := len(file.text)
	// Odin source averages ~1 token per 40 bytes; /16 leaves 2-3x headroom
	// while keeping the zeroed token buffer small (it grows by doubling).
	cap := text_len / 16 + 32
	if cap < 32 {
		cap = 32
	}
	toks := make([]Token, cap)
	n := 0
	text := file.text
	for {
		// Fast trivia path: consume a plain whitespace run right here. The
		// common token is preceded only by spaces/tabs/newlines, and a call
		// to skip_trivia costs more than the run itself; comments, line
		// continuations and file tags still go through the full scanner.
		{
			p := l.pos
			for p != text_len {
				if TRIVIA_CLASS[text[p]] == 0 {
					break
				}
				if text[p] == '\n' {
					l.line += 1
				}
				p += 1
			}
			l.pos = p
		}
		if l.pos >= text_len {
			break
		}
		c := text[l.pos]
		if c == '/' || c == '#' || c == '\\' {
			skip_trivia(&l)
			if l.pos >= text_len {
				break
			}
			c = text[l.pos]
		}
		if n >= len(toks) {
			nt := make([]Token, len(toks) * 2)
			copy(nt, toks[:n])
			toks = nt
		}
		tok := &toks[n]
		// Always-single-character punctuation is the most common token; emit
		// it here instead of paying the no-inline scan_token call for it.
		if sk := SIMPLE_KIND[c]; sk != .Invalid {
			tok.kind = sk
			tok.pos = u32(l.pos)
			tok.end = u32(l.pos + 1)
			tok.line = u32(l.line)
			l.pos += 1
			n += 1
			continue
		}
		if is_ident_start(c) {
			p := l.pos + 1
			// Two bytes per iteration: the loop overhead is half the per-byte cost.
			for p + 1 < text_len && is_ident_continue(text[p]) && is_ident_continue(text[p + 1]) {
				p += 2
			}
			if p < text_len && is_ident_continue(text[p]) {
				p += 1
			}
			word := text[l.pos:p]
			tok.kind = keyword_kind(word)
			tok.pos = u32(l.pos)
			tok.end = u32(p)
			tok.line = u32(l.line)
			l.pos = p
			n += 1
			continue
		}
		if is_digit(c) {
			// Fast decimal integer path (scan_int's, inlined): a short digit
			// run that cannot overflow u64 and ends at a non-identifier byte.
			// Separators, suffixes, base prefixes and wide values fall back
			// to the full scanner.
			p := l.pos
			v := u64(0)
			nd := 0
			for p < text_len {
				d := text[p] - '0'
				if d > 9 {
					break
				}
				v = v * 10 + u64(d)
				p += 1
				nd += 1
			}
			// A following dot may make this a float (1.5) or a range (1..2):
			// leave those to scan_number's lookahead.
			if nd <= 19 && (p >= text_len || (!is_ident_continue(text[p]) && text[p] != '.')) {
				tok.kind = .Int_Lit
				tok.pos = u32(l.pos)
				tok.end = u32(p)
				tok.line = u32(l.line)
				tok.num.int.value = v
				l.pos = p
				n += 1
				continue
			}
		}
		if row := OP_ROW[c]; row != 0 {
			next: u8 = 0
			if l.pos + 1 < text_len {
				next = text[l.pos + 1]
			}
			// A dot followed by a digit is a leading-dot float literal.
			if !(c == '.' && next >= '0' && next <= '9') {
				e := OP_PAIR[int(row - 1) * 256 + int(next)]
				k := Token_Kind(e & 0xff)
				width := int(e >> 8)
				if width == 2 && l.pos + 2 < text_len && text[l.pos + 2] == '=' {
					#partial switch k {
					case .Lt_Lt: k = .Lt_Lt_Equals; width = 3
					case .Gt_Gt: k = .Gt_Gt_Equals; width = 3
					case .AndAnd: k = .AndAnd_Equals; width = 3
					case .OrOr: k = .OrOr_Equals; width = 3
					case .Percent_Percent: k = .Percent_Percent_Equals; width = 3
					case .Amp_Tilde: k = .Amp_Tilde_Equals; width = 3
					}
				}
				tok.kind = k
				tok.pos = u32(l.pos)
				tok.end = u32(l.pos + width)
				tok.line = u32(l.line)
				l.pos += width
				n += 1
				continue
			}
		}
		scan_token(&l, tok)
		tok.line = u32(l.line)
		n += 1
		if tok.kind == .Invalid {
			break
		}
	}
	if n >= len(toks) {
		nt := make([]Token, len(toks) * 2)
		copy(nt, toks[:n])
		toks = nt
	}
	{
		tok := &toks[n]
		tok.kind = .EOF
		tok.pos = u32(l.pos)
		tok.end = u32(l.pos)
		tok.line = u32(l.line)
	}
	n += 1
	return toks[:n]
}

// lex_literal_at scans the single token starting at `pos`, exactly as a full
// lex pass would, and returns it with the decoded value fields filled:
// int_value/int_hi/int_overflow, float_value/float_bits/float_ndigits,
// imaginary/imag_component, or the character value. Literal diagnostics (for
// malformed literals) go to `diags` at their absolute source positions.
//
// parser2 lowering only receives source text from the official-shaped lexer2
// stream, so it re-scans the individual literals it needs instead of paying for
// a second full lex pass. Scanning is deterministic from a token start, so the
// result matches the token the full pass produced at that position.
lex_literal_at :: proc(file: ^source.File, diags: ^diag.List, pos: int) -> Token {
	if file == nil || pos < 0 || pos >= len(file.text) {
		return Token{kind = .Invalid}
	}
	l := Lexer{file = file, diags = diags, pos = pos, line = 1}
	tok: Token
	scan_token(&l, &tok)
	return tok
}

// Byte-class tables for the two hottest lexer scans. A table lookup is a
// load and a test; the equivalent range comparisons are a dozen branches.
@(private)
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

@(private)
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

@(private)
is_ident_start :: #force_inline proc(c: u8) -> bool {
	return IDENT_START[c]
}

@(private)
is_ident_continue :: #force_inline proc(c: u8) -> bool {
	return IDENT_CONTINUE[c]
}

@(private)
is_digit :: #force_inline proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private)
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

@(private)
TRIVIA_CLASS := [256]u8{
	0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 1, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
}

@(private)
skip_trivia :: #force_inline proc(l: ^Lexer) #no_bounds_check {
	text := l.file.text
	n := len(text)
	for {
		// Tight whitespace run: one table load and test per byte.
		p := l.pos
		for p != n {
			cl := TRIVIA_CLASS[text[p]]
			if cl == 0 {
				break
			}
			if cl == 2 {
				l.line += 1
			}
			p += 1
		}
		l.pos = p
		if p >= n {
			return
		}
		c := text[p]
		if c == '#' && p + 1 < n && text[p + 1] == '+' {
			line_start_file := l.pos
			l.pos += 2
			for l.pos < len(text) && text[l.pos] != '\n' {
				l.pos += 1
			}
			if l.file != nil {
				seg := text[line_start_file:l.pos]
				// The official tokenizer ends a FileTag token at a comment
				// (`/`); record the same text for parser2.
				cut := len(seg)
				for si in 0 ..< len(seg) {
					if seg[si] == '/' {
						cut = si
						break
					}
				}
				append(&l.file.file_tags, source.File_Tag{text = seg[:cut], pos = line_start_file, line = l.line})
				feat := "dynamic-literals"
				found_feat := false
				if len(seg) >= len(feat) {
					for fi in 0 ..< len(seg) - len(feat) + 1 {
						if seg[fi:fi + len(feat)] == feat { found_feat = true; break }
					}
				}
				if found_feat { l.file.feature_dynamic_literals = true }
				feat2 := "using-stmt"
				found_feat2 := false
				if len(seg) >= len(feat2) {
					for fi2 in 0 ..< len(seg) - len(feat2) + 1 {
						if seg[fi2:fi2 + len(feat2)] == feat2 { found_feat2 = true; break }
					}
				}
				if found_feat2 { l.file.feature_using_stmt = true }
				if len(seg) >= 9 && seg[2:9] == "private" {
					rest_pf := seg[9:]
					has_file_pf := false
					for fi3 in 0 ..< len(rest_pf) {
						if fi3 + 4 <= len(rest_pf) && rest_pf[fi3:fi3 + 4] == "file" { has_file_pf = true; break }
					}
					if has_file_pf {
						l.file.feature_private_file = true
					} else {
						l.file.feature_private_package = true
					}
				}
			}
			continue
		}
		if c == '\\' && p + 1 < n && (text[p + 1] == '\n' || text[p + 1] == '\r') {
			l.pos = p + 1
			continue
		}
		if c == '/' && p + 1 < n && text[p + 1] == '/' {
			// Skip the comment text with memchr: a byte loop here costs a
			// load/compare/increment per comment byte, and comments are a
			// large share of stdlib source.
			q := p + 2
			if q < n {
				if f := memchr(rawptr(uintptr(raw_data(text)) + uintptr(q)), 10, n - q); f != nil {
					q = int(uintptr(f) - uintptr(raw_data(text)))
				} else {
					q = n
				}
			}
			l.pos = q
			continue
		}
		if c == '/' && p + 1 < n && text[p + 1] == '*' {
			start := l.pos
			base := uintptr(raw_data(text))
			n := len(text)
			pos := l.pos + 2
			depth := 1
			// Fast scan: jump between '*' bytes with memchr; a '*' opens a
			// nested comment when preceded by an unconsumed '/', and closes
			// one when followed by '/'. Newlines are counted afterwards over
			// the whole comment span.
			for pos < n && depth > 0 {
				f := memchr(rawptr(base + uintptr(pos)), '*', n - pos)
				if f == nil {
					pos = n
					break
				}
				si := int(uintptr(f) - base)
				if si > pos && text[si - 1] == '/' {
					depth += 1
					pos = si + 1
					continue
				}
				if si + 1 < n && text[si + 1] == '/' {
					depth -= 1
					pos = si + 2
					continue
				}
				pos = si + 1
			}
			l.pos = pos
			np := start
			for np < pos {
				f := memchr(rawptr(base + uintptr(np)), '\n', pos - np)
				if f == nil {
					break
				}
				l.line += 1
				np = int(uintptr(f) - base) + 1
			}
			if depth > 0 {
				diag.add(l.diags, start, "unterminated block comment")
			}
			continue
		}
		return
	}
}

@(private)
keyword_kind :: #force_inline proc(word: string) -> Token_Kind #no_bounds_check {
	n := len(word)
	switch n {
	case 2:
		if word[0] == 'i' {
			if word[1] == 'f' { return .Kw_If }
			if word[1] == 'n' { return .Kw_In }
		}
	case 3:
		if word[0] == 'f' && word == "for" { return .Kw_For }
		if word[0] == 'n' && word == "nil" { return .Kw_Nil }
	case 4:
		switch word[0] {
		case 'p':
			if word == "proc" { return .Kw_Proc }
		case 'e':
			if word == "else" { return .Kw_Else }
			if word == "enum" { return .Kw_Enum }
		case 'c':
			if word == "case" { return .Kw_Case }
		case 't':
			if word == "true" { return .Kw_True }
		case 'w':
			if word == "when" { return .Kw_When }
		}
	case 5:
		switch word[0] {
		case 'b':
			if word == "break" { return .Kw_Break }
		case 'd':
			if word == "defer" { return .Kw_Defer }
		case 'u':
			if word == "using" { return .Kw_Using }
			if word == "union" { return .Kw_Union }
		case 'f':
			if word == "false" { return .Kw_False }
		}
	case 6:
		switch word[0] {
		case 'r':
			if word == "return" { return .Kw_Return }
		case 's':
			if word == "switch" { return .Kw_Switch }
			if word == "struct" { return .Kw_Struct }
		case 'n':
			if word == "not_in" { return .Kw_Not_In }
		}
	case 7:
		if word[0] == 'p' && word == "package" { return .Kw_Package }
	case 8:
		if word[0] == 'c' && word == "continue" { return .Kw_Continue }
		if word[0] == 'd' && word == "distinct" { return .Kw_Distinct }
	case 11:
		if word[0] == 'f' && word == "fallthrough" { return .Kw_Fallthrough }
	}
	return .Ident
}

@(private)
set_token :: #force_inline proc(out: ^Token, kind: Token_Kind, start, end: int) {
	// Only the fields that matter for non-literal tokens: a whole-struct
	// assignment would memset the literal payload and memmove the entire
	// Token for every token in the file.
	out.kind = kind
	out.pos = u32(start)
	out.end = u32(end)
}

@(private)
tok_of :: #force_inline proc(kind: Token_Kind, start, end: int) -> Token {
	return Token{kind = kind, pos = u32(start), end = u32(end)}
}

// Punctuation that is always one token: the dispatch below can return it
// without consulting any of the multi-character operator paths.
@(private)
SIMPLE_KIND := [256]Token_Kind{
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Hash, .Dollar, .Invalid, .Invalid, .Invalid, .LParen, .RParen, .Invalid, .Invalid, .Comma, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Semicolon, .Invalid, .Invalid, .Invalid, .Question,
	.At, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .LBracket, .Invalid, .RBracket, .Caret, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .LBrace, .Invalid, .RBrace, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
	.Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid, .Invalid,
}

// Two-byte operator table: OP_ROW maps an operator's first byte to 1..14,
// OP_PAIR[(row-1)*256 + next_byte] holds Token_Kind | (width << 8). The
// common single-char operator is the row default, so the pair lookup is the
// only extra work over SIMPLE_KIND. Rows are filled once at startup.
@(private)
OP_ROW := [256]u8{}
@(private)
OP_PAIR := [14 * 256]u16{}

@(init)
op_pair_init :: proc "contextless" () {
	chars := [14]u8{'.', ':', '=', '+', '-', '*', '/', '%', '&', '|', '!', '<', '>', '~'}
	singles := [14]Token_Kind{.Dot, .Colon, .Assign, .Plus, .Minus, .Star, .Slash, .Percent, .Amp, .Pipe, .Bang, .Lt, .Gt, .Tilde}
	for r in 0 ..< 14 {
		OP_ROW[chars[r]] = u8(r + 1)
		v := u16(singles[r]) | (u16(1) << 8)
		base := r * 256
		for b in 0 ..< 256 {
			OP_PAIR[base + b] = v
		}
	}
	set := proc "contextless" (c, nxt: u8, kind: Token_Kind) {
		r := int(OP_ROW[c]) - 1
		OP_PAIR[r * 256 + int(nxt)] = u16(kind) | (u16(2) << 8)
	}
	set('.', '.', .Dot_Dot)
	set(':', ':', .Colon_Colon)
	set(':', '=', .Colon_Equals)
	set('-', '>', .Arrow)
	set('-', '=', .Minus_Equals)
	set('=', '=', .Eq)
	set('!', '=', .Ne)
	set('<', '=', .Le)
	set('<', '<', .Lt_Lt)
	set('>', '=', .Ge)
	set('>', '>', .Gt_Gt)
	set('&', '&', .AndAnd)
	set('&', '=', .Amp_Equals)
	set('&', '~', .Amp_Tilde)
	set('|', '|', .OrOr)
	set('|', '=', .Pipe_Equals)
	set('+', '=', .Plus_Equals)
	set('*', '=', .Star_Equals)
	set('/', '=', .Slash_Equals)
	set('%', '%', .Percent_Percent)
	set('%', '=', .Percent_Equals)
	set('~', '=', .Tilde_Equals)
}

@(private)
scan_token :: #force_no_inline proc(l: ^Lexer, out: ^Token) #no_bounds_check {
	text := l.file.text
	start := l.pos
	c := text[l.pos]

	if sk := SIMPLE_KIND[c]; sk != .Invalid {
		l.pos = start + 1
		set_token(out, sk, start, l.pos)
		return
	}

	if is_ident_start(c) {
		p := l.pos + 1
		n := len(text)
		// Two bytes per iteration: the loop overhead is half the per-byte cost.
		for p + 1 < n && is_ident_continue(text[p]) && is_ident_continue(text[p + 1]) {
			p += 2
		}
		if p < n && is_ident_continue(text[p]) {
			p += 1
		}
		l.pos = p
		word := text[start:p]
		set_token(out, keyword_kind(word), start, p)
		return
	}

	if is_digit(c) {
		out^ = scan_number(l)
		return
	}

	// Leading-dot float literals (.7): a dot followed by a digit can
	// never start an implicit selector, so it is always a number.
	if c == '.' && l.pos + 1 < len(text) && is_digit(text[l.pos + 1]) {
		out^ = scan_number(l)
		return
	}

	if c == '`' {
		out^ = scan_raw_string(l)
		return
	}
	if c == '"' {
		out^ = scan_string(l)
		return
	}
	if c == '\'' {
		out^ = scan_char(l)
		return
	}

	if start + 1 < len(text) {
		next := text[start + 1]
		two := Token_Kind.Invalid
		three := Token_Kind.Invalid
		switch c {
		case ':':
			if next == ':' { two = .Colon_Colon } else if next == '=' { two = .Colon_Equals }
		case '-':
			if next == '>' { two = .Arrow } else if next == '=' { two = .Minus_Equals }
		case '=':
			if next == '=' { two = .Eq }
		case '!':
			if next == '=' { two = .Ne }
		case '<':
			if next == '=' { two = .Le } else if next == '<' {
				if start + 2 < len(text) && text[start + 2] == '=' { three = .Lt_Lt_Equals } else { two = .Lt_Lt }
			}
		case '>':
			if next == '=' { two = .Ge } else if next == '>' {
				if start + 2 < len(text) && text[start + 2] == '=' { three = .Gt_Gt_Equals } else { two = .Gt_Gt }
			}
		case '&':
			if next == '&' {
				if start + 2 < len(text) && text[start + 2] == '=' { three = .AndAnd_Equals } else { two = .AndAnd }
			} else if next == '=' { two = .Amp_Equals } else if next == '~' {
				if start + 2 < len(text) && text[start + 2] == '=' { three = .Amp_Tilde_Equals } else { two = .Amp_Tilde }
			}
		case '|':
			if next == '|' {
				if start + 2 < len(text) && text[start + 2] == '=' { three = .OrOr_Equals } else { two = .OrOr }
			} else if next == '=' { two = .Pipe_Equals }
		case '+':
			if next == '=' { two = .Plus_Equals }
		case '*':
			if next == '=' { two = .Star_Equals }
		case '/':
			if next == '=' { two = .Slash_Equals }
		case '%':
			if next == '%' {
				if start + 2 < len(text) && text[start + 2] == '=' { three = .Percent_Percent_Equals } else { two = .Percent_Percent }
			} else if next == '=' { two = .Percent_Equals }
		case '~':
			if next == '=' { two = .Tilde_Equals }
		case '.':
			if next == '.' { two = .Dot_Dot }
		}
		if three != .Invalid {
			l.pos = start + 3
			set_token(out, three, start, l.pos)
			return
		}
		if two != .Invalid {
			l.pos = start + 2
			set_token(out, two, start, l.pos)
			return
		}
	}

	kind := Token_Kind.Invalid
	switch c {
	case '.': kind = .Dot
	case ':': kind = .Colon
	case '=': kind = .Assign
	case '+': kind = .Plus
	case '-': kind = .Minus
	case '*': kind = .Star
	case '/': kind = .Slash
	case '%': kind = .Percent
	case '&': kind = .Amp
	case '|': kind = .Pipe
	case '!': kind = .Bang
	case '~': kind = .Tilde
	case '<': kind = .Lt
	case '>': kind = .Gt
	}

	l.pos = start + 1
	if kind == .Invalid {
		diag.add(l.diags, start, "unexpected character %q", rune(c))
		set_token(out, .Invalid, start, l.pos)
		return
	}
	set_token(out, kind, start, l.pos)
	return
}

@(private)
scan_char :: proc(l: ^Lexer) -> Token #no_bounds_check {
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
	return Token{kind = .Char_Lit, pos = u32(start), end = u32(l.pos), num = {int = {value = value}}}
}

@(private)
scan_raw_string :: proc(l: ^Lexer) -> Token #no_bounds_check {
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

@(private)
scan_string :: proc(l: ^Lexer) -> Token #no_bounds_check {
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

@(private)
scan_number :: proc(l: ^Lexer) -> Token #no_bounds_check {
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
		tok := Token{kind = .Float_Lit, pos = u32(start_pos), end = u32(l.pos), float_ndigits = u8(ndigits)}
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

@(private)
scan_float :: proc(l: ^Lexer) -> Token #no_bounds_check {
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

	tok := Token{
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

@(private)
scan_int :: proc(l: ^Lexer) -> Token #no_bounds_check {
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
		tok := Token{kind = .Int_Lit, pos = u32(start), end = u32(p)}
		tok.num.int.value = v
		return tok
	}

	return scan_int_general(l, start)
}

@(private)
scan_int_general :: proc(l: ^Lexer, start: int) -> Token #no_bounds_check {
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
	tok := Token{
		kind = .Int_Lit,
		pos = u32(start),
		end = u32(l.pos),
		imag_component = u8(imag_component_i),
	}
	tok.num.int.value = v64
	tok.num.int.hi = hi64
	if int_overflow {
		tok.flags |= {.Int_Overflow}
	}
	if imaginary {
		tok.flags |= {.Imaginary}
	}
	return tok
}
