// Command-line `-define:NAME=VALUE` entries.
//
// `#config(NAME, default)` consults this table while lowering: a matching
// entry replaces the default expression, exactly like the official checker's
// `check_config_define_value`. Values stay textual here; the type is decided
// by the default expression's lowered shape (bool / integer / string).
//
// The table is process-global like the other frontend build settings
// (test_mode_active): the driver sets it once from the CLI before any file is
// parsed, and lazy procedure bodies lowered later still see it.

package parser2

import "../ast"

Define :: struct {
	name:  string,
	value: string,
}

@(private)
config_defines: [dynamic]Define

// add_define records one `-define:NAME=VALUE` entry; a repeated name keeps the
// last value (the official compiler rejects duplicates, but accepting the last
// one is harmless and keeps the CLI forgiving).
add_define :: proc(name, value: string) {
	for &d in config_defines {
		if d.name == name {
			d.value = value
			return
		}
	}
	append(&config_defines, Define{name = name, value = value})
}

// define_lookup returns the value given for NAME on the command line.
define_lookup :: proc(name: string) -> (value: string, ok: bool) {
	for &d in config_defines {
		if d.name == name {
			return d.value, true
		}
	}
	return "", false
}

// config_defines_slice exposes the table for cache keying (the driver folds it
// into its fingerprints) without giving up ownership.
config_defines_slice :: proc() -> []Define {
	return config_defines[:]
}

// parse_define_int decodes an Odin integer literal from a define value:
// optional sign, decimal or 0x/0o/0b prefix, `_` separators.
parse_define_int :: proc(text: string) -> (value: u64, negative: bool, ok: bool) {
	s := text
	if len(s) > 0 && (s[0] == '+' || s[0] == '-') {
		negative = s[0] == '-'
		s = s[1:]
	}
	base := u64(10)
	if len(s) >= 2 && s[0] == '0' {
		switch s[1] {
		case 'x', 'X':
			base = 16
			s = s[2:]
		case 'o', 'O':
			base = 8
			s = s[2:]
		case 'b', 'B':
			base = 2
			s = s[2:]
		}
	}
	if len(s) == 0 {
		return 0, false, false
	}
	v := u64(0)
	digits := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '_' {
			continue
		}
		d: u64
		switch {
		case c >= '0' && c <= '9':
			d = u64(c - '0')
		case c >= 'a' && c <= 'f':
			d = u64(c - 'a' + 10)
		case c >= 'A' && c <= 'F':
			d = u64(c - 'A' + 10)
		case:
			return 0, false, false
		}
		if d >= base {
			return 0, false, false
		}
		v = v * base + d
		digits += 1
	}
	if digits == 0 {
		return 0, false, false
	}
	return v, negative, true
}

// define_value_expr builds the literal a define replaces DEF with, or nil when
// its text does not fit DEF's shape (then the default is kept). DEF is already
// lowered; only literal defaults carry a shape a text value can be parsed into.
define_value_expr :: proc(l: ^Lower, def: ^ast.Expr, text: string, pos: int) -> ^ast.Expr {
	if def == nil {
		return nil
	}
	#partial switch def.kind {
	case .Bool_Literal:
		if text != "true" && text != "false" {
			return nil
		}
		e := new_expr_node(l)
		e.pos = pos
		e.kind = .Bool_Literal
		e.bool_value = text == "true"
		e.int_value = 1 if e.bool_value else 0
		return e
	case .Int_Literal:
		v, negative, ok := parse_define_int(text)
		if !ok {
			return nil
		}
		e := new_expr_node(l)
		e.pos = pos
		e.kind = .Int_Literal
		e.int_value = v
		if !negative {
			return e
		}
		u := new_expr_node(l)
		u.pos = pos
		u.kind = .Unary
		u.unary_op = .Neg
		u.left = e
		return u
	case .String_Literal:
		e := new_expr_node(l)
		e.pos = pos
		e.kind = .String_Literal
		bytes := make([]u8, len(text))
		copy(bytes, text)
		e.string_bytes = bytes
		return e
	}
	return nil
}
