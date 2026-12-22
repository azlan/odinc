package types

import "core:fmt"
import "core:strings"

// Canonical type names
//
// canonical_type_name renders a type the way the reference compiler's
// canonical type writer does: `pkg::Name` for named types, structural syntax
// for anonymous ones, and `Name(param:$$value,...)` for specializations.
// The canonical form is used for `typeid` element values in exact constants
// and by `intrinsics.type_canonical_name`; display_type_name is the human
// form (`Name($param=value, ...)`) used when naming specialized types.

// CANONICAL_NONE_TYPE is the reference's spelling of a null type.
CANONICAL_NONE_TYPE :: "<>"

// EXACT_TEXT_MARKER prefixes a string substitution that holds the exact text
// of a non-scalar constant (see sema's exact value text) rather than a string
// value. It is part of the substitution's identity.
EXACT_TEXT_MARKER :: "\x01exact:"

is_exact_text :: proc(s: string) -> bool {
	return len(s) >= len(EXACT_TEXT_MARKER) && s[:len(EXACT_TEXT_MARKER)] == EXACT_TEXT_MARKER
}

strip_exact_text_marker :: proc(s: string) -> string {
	if is_exact_text(s) {
		return s[len(EXACT_TEXT_MARKER):]
	}
	return s
}

@(private)
canon_max_depth :: 32

// type_name_base returns the nominal base of a (possibly mangled) type name:
// the segment after an optional package prefix and before any `$` suffix.
type_name_base :: proc(full: string) -> string #no_bounds_check {
	s := full
	if len(s) >= 5 && s[:5] == "__pkg" {
		for i in 5 ..< len(s) {
			if s[i] == '$' {
				s = s[i+1:]
				break
			}
		}
	}
	for i in 0 ..< len(s) {
		if s[i] == '$' {
			return s[:i]
		}
	}
	return s
}

// package_qualifier returns the package name to print before a named type.
// Only the main package's name is known to the type table; types from
// imported packages (mangled `__pkgN$`) keep their bare base name.
@(private)
package_qualifier :: proc(t: ^Table, full: string) -> string {
	if len(full) >= 5 && full[:5] == "__pkg" {
		return ""
	}
	return t.package_name
}

canonical_type_name :: proc(t: ^Table, id: ID) -> string {
	b := strings.builder_make()
	write_type_name(t, &b, id, ",", 0, false)
	return strings.to_string(b)
}

display_type_name :: proc(t: ^Table, id: ID) -> string {
	b := strings.builder_make()
	write_type_name(t, &b, id, ", ", 0, true)
	return strings.to_string(b)
}

// canonical_to_display converts canonical exact-value text (no spaces after
// separators) to the display form (", " separators), leaving quoted strings
// untouched.
canonical_to_display :: proc(s: string) -> string {
	b := strings.builder_make()
	in_str := false
	esc := false
	for i in 0 ..< len(s) {
		ch := s[i]
		if in_str {
			strings.write_byte(&b, ch)
			if esc {
				esc = false
			} else if ch == '\\' {
				esc = true
			} else if ch == '"' {
				in_str = false
			}
			continue
		}
		if ch == '"' {
			in_str = true
			strings.write_byte(&b, ch)
			continue
		}
		strings.write_byte(&b, ch)
		if ch == ',' {
			strings.write_byte(&b, ' ')
		}
	}
	return strings.to_string(b)
}

@(private)
type_name_is_anon :: proc(full: string) -> bool {
	base := type_name_base(full)
	return len(base) >= 5 && base[:5] == "anon_"
}

@(private)
write_sep :: proc(b: ^strings.Builder, sep: string) {
	strings.write_string(b, sep)
}

@(private)
write_type_name :: proc(t: ^Table, b: ^strings.Builder, id_in: ID, sep: string, depth: int, display: bool) {
	if depth > canon_max_depth {
		strings.write_string(b, CANONICAL_NONE_TYPE)
		return
	}
	if id_in == INVALID {
		strings.write_string(b, CANONICAL_NONE_TYPE)
		return
	}
	id := id_in
	info := info_of(t, id)
	if info.is_distinct {
		// A distinct type is named by its declaration; print the name (with
		// specialization parameters when it has any) and stop.
		write_named(t, b, id, info, sep, depth, display)
		return
	}
	if info.is_enum {
		if info.name != "" {
			write_named(t, b, id, info, sep, depth, display)
		} else {
			strings.write_string(b, "enum")
			if info.elem != INVALID {
				strings.write_byte(b, ' ')
				write_type_name(t, b, info.elem, sep, depth + 1, display)
			}
			strings.write_string(b, "{}")
		}
		return
	}
	#partial switch info.kind {
	case .Pointer:
		strings.write_byte(b, '^')
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Multi_Pointer:
		strings.write_string(b, "[^]")
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Soa_Pointer:
		strings.write_string(b, "#soa^")
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Array:
		strings.write_byte(b, '[')
		if info.is_sparse {
			strings.write_string(b, "#sparse")
		}
		if info.key_elem != INVALID {
			write_type_name(t, b, info.key_elem, sep, depth + 1, display)
		} else {
			fmt.sbprintf(b, "%d", info.array_len)
		}
		strings.write_byte(b, ']')
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Simd:
		fmt.sbprintf(b, "#simd[%d]", info.array_len)
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Matrix:
		if info.mat_row_major {
			strings.write_string(b, "#row_major ")
		}
		fmt.sbprintf(b, "matrix[%d, %d]", info.mat_rows, info.mat_cols)
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Slice:
		strings.write_string(b, "[]")
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Dynamic:
		if info.is_fixed_cap {
			fmt.sbprintf(b, "[dynamic;%d]", info.array_len)
		} else {
			strings.write_string(b, "[dynamic]")
		}
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Map:
		strings.write_string(b, "map[")
		write_type_name(t, b, info.key_elem, sep, depth + 1, display)
		strings.write_byte(b, ']')
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case .Bit_Set:
		strings.write_string(b, "bit_set[")
		if info.elem == INVALID {
			strings.write_string(b, CANONICAL_NONE_TYPE)
		} else if is_enum(t, info.elem) {
			write_type_name(t, b, info.elem, sep, depth + 1, display)
		} else {
			fmt.sbprintf(b, "%d..=", info.bitset_lower)
			write_type_name(t, b, info.elem, sep, depth + 1, display)
			fmt.sbprintf(b, "(%d)", info.bitset_upper)
		}
		strings.write_byte(b, ']')
	case .Procedure:
		pd := proc_data(t, id)
		strings.write_string(b, "proc")
		if pd.is_contextless {
			strings.write_string(b, "\"contextless\"")
		}
		write_proc_params(t, b, pd, sep, depth, display)
		if len(pd.returns) > 0 {
			strings.write_string(b, "->")
			write_param_list(t, b, pd.returns[:], pd, sep, depth, display, false)
		}
		if pd.is_never {
			// The reference's canonical writer appends '!' after the results.
			strings.write_byte(b, '!')
		}
	case .Union:
		if info.name != "" && !type_name_is_anon(info.name) {
			write_named(t, b, id, info, sep, depth, display)
		} else {
			ud := union_data(t, id)
			strings.write_string(b, "union{")
			for v, i in ud.variants {
				if i > 0 { write_sep(b, sep) }
				write_type_name(t, b, v, sep, depth + 1, display)
			}
			strings.write_byte(b, '}')
		}
	case .Struct:
		if info.name != "" && !type_name_is_anon(info.name) {
			write_named(t, b, id, info, sep, depth, display)
		} else {
			sd := struct_data(t, id)
			strings.write_string(b, "struct{")
			first := true
			for f in sd.fields {
				if !first { write_sep(b, sep) }
				first = false
				if f.is_using { strings.write_string(b, "using ") }
				if f.is_subtype { strings.write_string(b, "#subtype ") }
				strings.write_string(b, f.name)
				strings.write_byte(b, ':')
				write_type_name(t, b, f.type, sep, depth + 1, display)
				if f.tag != "" {
					strings.write_byte(b, '"')
					strings.write_string(b, f.tag)
					strings.write_byte(b, '"')
				}
			}
			strings.write_byte(b, '}')
		}
	case .Soa:
		switch info.soa_kind {
		case 1: fmt.sbprintf(b, "#soa[%d]", info.array_len)
		case 2: strings.write_string(b, "#soa[]")
		case 3: strings.write_string(b, "#soa[dynamic]")
		case 4: fmt.sbprintf(b, "#soa[dynamic; %d]", info.array_len)
		}
		write_type_name(t, b, info.elem, sep, depth + 1, display)
	case:		// Basic and builtin types carry their own name.
		if info.name != "" {
			strings.write_string(b, info.name)
		} else {
			fmt.sbprintf(b, "<type %d>", id)
		}
	}
}

@(private)
write_proc_params :: proc(t: ^Table, b: ^strings.Builder, pd: ^Proc_Data, sep: string, depth: int, display: bool) {
	write_param_list(t, b, pd.params[:], pd, sep, depth, display, true)
}

// write_param_list prints one parameter list. The reference names every
// parameter entity: parameters get their written name (or `_`), results get
// the empty name, which prints as a bare `:` before the type.
@(private)
write_param_list :: proc(t: ^Table, b: ^strings.Builder, ids: []ID, pd: ^Proc_Data, sep: string, depth: int, display: bool, is_params: bool) {
	strings.write_byte(b, '(')
	for id, i in ids {
		if i > 0 { write_sep(b, sep) }
		if is_params {
			nm := "_"
			if i < len(pd.param_names) && pd.param_names[i] != "" {
				nm = pd.param_names[i]
			}
			strings.write_string(b, nm)
		}
		strings.write_byte(b, ':')
		if is_params && pd.is_variadic && i == pd.variadic_index {
			strings.write_string(b, "..")
			write_type_name(t, b, pd.variadic_elem, sep, depth + 1, display)
		} else {
			write_type_name(t, b, id, sep, depth + 1, display)
		}
	}
	strings.write_byte(b, ')')
}

// short_display_type_name is the reference's type_to_string for a named type:
// the bare base name, followed by the specialization parameters of a generic
// instantiation (`Strings($strings={"i", "f", "p"})`).
short_display_type_name :: proc(t: ^Table, id: ID) -> string {
	info := info_of(t, id)
	base := type_name_base(info.name)
	if base == "" {
		return ""
	}
	b := strings.builder_make()
	strings.write_string(&b, base)
	write_specialization(t, &b, id, ", ", 0, true)
	return strings.to_string(b)
}

@(private)
write_specialization :: proc(t: ^Table, b: ^strings.Builder, id: ID, sep: string, depth: int, display: bool) {
	inst := find_generic_inst(t, id)
	if inst == nil {
		return
	}
	tmpl := find_generic_struct(t, canonical_template(t, inst.name))
	if tmpl == nil {
		return
	}
	strings.write_byte(b, '(')
	first := true
	for pn, i in tmpl.poly_names {
		if i >= len(inst.bounds) {
			continue
		}
		if !first { write_sep(b, sep) }
		first = false
		if display {
			strings.write_byte(b, '$')
			strings.write_string(b, pn)
			strings.write_byte(b, '=')
			write_bound_display(t, b, tmpl, inst, i, sep, depth, display)
		} else {
			strings.write_string(b, pn)
			strings.write_byte(b, ':')
			write_bound_canonical(t, b, tmpl, inst, i, sep, depth, display)
		}
	}
	strings.write_byte(b, ')')
}

// write_named prints a named type with the specialization parameters of its
// generic instantiation, if it has one.
@(private)
write_named :: proc(t: ^Table, b: ^strings.Builder, id: ID, info: ^Info, sep: string, depth: int, display: bool) {
	qual := package_qualifier(t, info.name)
	base := type_name_base(info.name)
	// A generated name (e.g. `Foo$T=int`) may have no nominal base of its own.
	if base == "" {
		base = info.name
	}
	if qual != "" {
		strings.write_string(b, qual)
		strings.write_string(b, "::")
	}
	strings.write_string(b, base)
	write_specialization(t, b, id, sep, depth, display)
}

@(private)
write_bound_display :: proc(t: ^Table, b: ^strings.Builder, tmpl: ^Generic_Struct_Info, inst: ^Generic_Instantiation, i: int, sep: string, depth: int, display: bool) {
	if inst.bounds[i] != INVALID {
		write_type_name(t, b, inst.bounds[i], sep, depth + 1, display)
		return
	}
	if sb, ok := find_str_bound(inst, i); ok {
		if bound_is_string_param(t, tmpl, i) {
			write_quoted(b, sb.value)
		} else {
			strings.write_string(b, canonical_to_display(strip_exact_text_marker(sb.value)))
		}
		return
	}
	if bound_is_bool_param(t, tmpl, i) {
		strings.write_string(b, "true" if inst.int_bounds[i] != 0 else "false")
		return
	}
	fmt.sbprintf(b, "%d", inst.int_bounds[i])
}

@(private)
write_bound_canonical :: proc(t: ^Table, b: ^strings.Builder, tmpl: ^Generic_Struct_Info, inst: ^Generic_Instantiation, i: int, sep: string, depth: int, display: bool) {
	if inst.bounds[i] != INVALID {
		strings.write_byte(b, '$')
		write_type_name(t, b, inst.bounds[i], sep, depth + 1, display)
		return
	}
	strings.write_string(b, "$$")
	if sb, ok := find_str_bound(inst, i); ok {
		if bound_is_string_param(t, tmpl, i) {
			write_quoted(b, sb.value)
		} else {
			strings.write_string(b, strip_exact_text_marker(sb.value))
		}
		return
	}
	if bound_is_bool_param(t, tmpl, i) {
		strings.write_string(b, "true" if inst.int_bounds[i] != 0 else "false")
		return
	}
	fmt.sbprintf(b, "%d", inst.int_bounds[i])
}

// bound_is_string_param reports whether poly parameter i is declared as a
// string constant.
@(private)
bound_is_string_param :: proc(t: ^Table, tmpl: ^Generic_Struct_Info, i: int) -> bool {
	if i >= len(tmpl.poly_constraints) {
		return false
	}
	con := tmpl.poly_constraints[i]
	if con == "string" {
		return true
	}
	if id := find_named(t, con); id != INVALID {
		return kind_of(t, strip_distinct(t, id)) == .String
	}
	return false
}

// bound_is_bool_param reports whether poly parameter i is declared as a bool
// constant, so its int bound prints as true/false.
@(private)
bound_is_bool_param :: proc(t: ^Table, tmpl: ^Generic_Struct_Info, i: int) -> bool {
	if i >= len(tmpl.poly_constraints) {
		return false
	}
	con := tmpl.poly_constraints[i]
	if con == "bool" {
		return true
	}
	if id := find_named(t, con); id != INVALID {
		return kind_of(t, strip_distinct(t, id)) == .Bool
	}
	return false
}

@(private)
find_str_bound :: proc(inst: ^Generic_Instantiation, i: int) -> (Generic_Str_Bound, bool) {
	for sb in inst.str_bounds {
		if sb.index == i {
			return sb, true
		}
	}
	return {}, false
}

@(private)
find_generic_inst :: proc(t: ^Table, id: ID) -> ^Generic_Instantiation {
	for &inst in t.generic_insts {
		if inst.id == id {
			return &inst
		}
	}
	return nil
}

@(private)
find_generic_struct :: proc(t: ^Table, name: string) -> ^Generic_Struct_Info {
	for &g in t.generic_structs {
		if g.name == name {
			return &g
		}
	}
	return nil
}

@(private)
canonical_template :: proc(t: ^Table, name: string) -> string {
	cur := name
	for _ in 0 ..< 32 {
		next, ok := t.generic_template_aliases[cur]
		if !ok || next == cur {
			break
		}
		cur = next
	}
	return cur
}

// strip_distinct removes distinct wrappers.
strip_distinct :: proc(t: ^Table, id_in: ID) -> ID {
	id := id_in
	for is_distinct(t, id) {
		id = elem_of(t, id)
	}
	return id
}

@(private)
write_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case:
			if ch < 0x20 {
				fmt.sbprintf(b, "\\x%02x", int(ch))
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}
