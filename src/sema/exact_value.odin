package sema

import "../ast"
import "../diag"
import "../types"
import "core:fmt"
import "core:strings"

// Exact value text
//
// exact_text_of_expr renders a constant expression in the reference's
// canonical exact-value spelling: scalars plainly, compound values as brace
// lists, strings quoted, no spaces after separators. It exists for aggregate
// polymorphic parameters, whose values have no other portable representation
// (the byte image of a constant cannot hold string or pointer contents), so
// aggregates are walked through their declaration AST instead of their
// evaluated bytes.

@(private)
EXACT_TEXT_MAX_DEPTH :: 16

// ast_expr_from_dotted_name rebuilds a selector chain (`a.b.c`) from the
// flattened name a type expression carries.
@(private)
ast_expr_from_dotted_name :: proc(name: string, pos: int, pkg: string = "") -> ^ast.Expr {
	if name == "" && pkg == "" {
		return nil
	}
	root := new(ast.Expr)
	root^ = ast.Expr{kind = .Ident, pos = pos}
	first := true
	if pkg != "" {
		root.name = pkg
		first = false
	}
	start := 0
	for i in 0 ..= len(name) {
		if i == len(name) || name[i] == '.' {
			seg := name[start:i]
			if seg != "" {
				if first {
					root.name = seg
					first = false
				} else {
					f := new(ast.Expr)
					f^ = ast.Expr{kind = .Field, pos = pos, left = root, name = seg}
					root = f
				}
			}
			start = i + 1
		}
	}
	return root
}

// exact_text_of_expr returns the canonical text of `e`, its type, and whether
// the value could be determined exactly.
exact_text_of_expr :: proc(env: ^Const_Env, e: ^ast.Expr, depth: int) -> (text: string, tid: types.ID, ok: bool) {
	if env == nil || e == nil || depth > EXACT_TEXT_MAX_DEPTH {
		return "", types.INVALID, false
	}
	tt := env.tt
	#partial switch e.kind {
	case .Int_Literal:
		return fmt.aprintf("%d", i64(e.int_value)), types.INT, true
	case .Float_Literal:
		return fmt.aprintf("%.17g", e.float_value), types.F64, true
	case .Bool_Literal:
		return "true" if e.bool_value else "false", types.BOOL, true
	case .String_Literal:
		b := strings.builder_make()
		write_exact_quoted(&b, string(e.string_bytes))
		return strings.to_string(b), types.STRING, true
	case .Nil_Literal:
		return "nil", types.INVALID, true
	case .Ident:
		if ci := find_const(env, e.name); ci >= 0 {
			if resolve_const(env, ci) {
				v := env.entries[ci].value
				if v.bytes == nil || !type_contains_const_ptr(tt, v.type, 0) {
					if txt, vok := exact_text_of_value(env, v, depth); vok {
						return txt, v.type, true
					}
				}
				decl := env.entries[ci].decl
				if decl != nil && decl.expr != nil {
					return exact_text_of_expr(env, decl.expr, depth + 1)
				}
			}
		}
		if ov := find_nested_override(env, e.name); ov != nil && ov.expr != nil && ov.expr.kind != .Ident {
			return exact_text_of_expr(env, ov.expr, depth + 1)
		}
		// Builtin names (types, enum members): evaluate as a constant.
		if v, vok := const_eval_expr_quiet(env, e); vok {
			if txt, tok := exact_text_of_value(env, v, depth); tok {
				return txt, v.type, true
			}
		}
		return "", types.INVALID, false
	case .Field:
		if txt, ft, fok := soa_field_exact_text(env, e, depth); fok {
			return txt, ft, true
		}
		if v, vok := const_eval_expr_quiet(env, e); vok {
			if v.bytes == nil || !type_contains_const_ptr(tt, v.type, 0) {
				if txt, tok := exact_text_of_value(env, v, depth); tok {
					return txt, v.type, true
				}
			}
		}
		return "", types.INVALID, false
	case .Index:
		if v, vok := const_eval_expr_quiet(env, e); vok {
			if v.bytes == nil || !type_contains_const_ptr(tt, v.type, 0) {
				if txt, tok := exact_text_of_value(env, v, depth); tok {
					return txt, v.type, true
				}
			}
		}
		return "", types.INVALID, false
	case .Array_Literal, .Struct_Literal, .Set_Literal:
		return exact_text_of_literal(env, e, depth)
	case .Unary:
		if e.unary_op == .Neg {
			if txt, ut, uok := exact_text_of_expr(env, e.left, depth + 1); uok {
				return strings.concatenate([]string{"-", txt}), ut, true
			}
		}
		if v, vok := const_eval_expr_quiet(env, e); vok {
			if txt, tok := exact_text_of_value(env, v, depth); tok {
				return txt, v.type, true
			}
		}
		return "", types.INVALID, false
	}
	// Everything else: evaluate and format when the image is complete.
	if v, vok := const_eval_expr_quiet(env, e); vok {
		if v.bytes == nil || !type_contains_const_ptr(tt, v.type, 0) {
			if txt, tok := exact_text_of_value(env, v, depth); tok {
				return txt, v.type, true
			}
		}
	}
	return "", types.INVALID, false
}

// const_eval_expr_quiet evaluates `e` without keeping diagnostics: exact text
// is a probe, a failure is not an error by itself.
@(private)
const_eval_expr_quiet :: proc(env: ^Const_Env, e: ^ast.Expr) -> (Const_Value, bool) {
	saved := len(env.diags.items)
	v, ok := const_eval_expr(env, e, false)
	if !ok {
		resize(&env.diags.items, saved)
	}
	return v, ok
}

// exact_text_of_value formats a fully evaluated constant.
exact_text_of_value :: proc(env: ^Const_Env, v: Const_Value, depth: int) -> (text: string, ok: bool) {
	tt := env.tt
	if v.bytes != nil {
		if type_contains_const_ptr(tt, v.type, 0) {
			// The image keeps lengths, not string/pointer contents: no exact text.
			return "", false
		}
		return exact_text_of_bytes(env, v.type, v.bytes, 0, depth)
	}
	k := types.kind_of(tt, v.type)
	#partial switch k {
	case .String, .CString:
		b := strings.builder_make()
		write_exact_quoted(&b, string(v.string_bytes))
		return strings.to_string(b), true
	case .Bool:
		return "true" if v.bool_value else "false", true
	case .F16, .F32, .F64:
		return fmt.aprintf("%.17g", v.float_value), true
	case .Typeid:
		if v.int_value == 0 {
			return types.CANONICAL_NONE_TYPE, true
		}
		return types.canonical_type_name(tt, types.ID(v.int_value)), true
	}
	if types.is_integer(tt, v.type) {
		return format_exact_int(tt, v.type, v.int_value, v.int_hi), true
	}
	if types.is_enum(tt, v.type) {
		if name, nok := enum_member_text(tt, v.type, v.int_value); nok {
			return name, true
		}
		return format_exact_int(tt, v.type, v.int_value, v.int_hi), true
	}
	if types.is_float(tt, v.type) {
		return fmt.aprintf("%.17g", v.float_value), true
	}
	return "", false
}

@(private)
format_exact_int :: proc(tt: ^types.Table, tid: types.ID, lo, hi: u64) -> string {
	if hi != 0 {
		return fmt.aprintf("0x%016x%016x", hi, lo)
	}
	if types.is_signed_integer(tt, tid) {
		return fmt.aprintf("%d", i64(lo))
	}
	return fmt.aprintf("%d", lo)
}

// enum_member_text names an enum value like the reference prints it
// (`Type.Member`). Member aliases share a value: the lexicographically
// smallest name wins so the text is deterministic.
@(private)
enum_member_text :: proc(tt: ^types.Table, tid: types.ID, value: u64) -> (string, bool) {
	if tt.enum_member_values == nil {
		return "", false
	}
	prefix := types.name_of(tt, strip_distinct_id(tt, tid))
	best := ""
	for key, mv in tt.enum_member_values {
		if mv != value || len(key) <= len(prefix) + 1 {
			continue
		}
		if key[:len(prefix)] != prefix || key[len(prefix)] != '.' {
			continue
		}
		if best == "" || key < best {
			best = key
		}
	}
	return best, best != ""
}

// exact_text_of_bytes walks a constant byte image by its type.
@(private)
exact_text_of_bytes :: proc(env: ^Const_Env, tid: types.ID, bytes: []u8, off: int, depth: int) -> (text: string, ok: bool) {
	if depth > EXACT_TEXT_MAX_DEPTH {
		return "", false
	}
	tt := env.tt
	if types.is_distinct(tt, tid) {
		return exact_text_of_bytes(env, types.elem_of(tt, tid), bytes, off, depth + 1)
	}
	info := types.info_of(tt, tid)
	if info.is_enum {
		if v, vok := read_const_value_at(tt, tid, bytes, off); vok {
			return exact_text_of_value(env, v, depth)
		}
		return "", false
	}
	b := strings.builder_make()
	#partial switch info.kind {
	case .Array, .Simd:
		elem_sz := types.size_of(tt, info.elem)
		strings.write_byte(&b, '{')
		for i in 0 ..< info.array_len {
			if i > 0 { strings.write_byte(&b, ',') }
			t, eok := exact_text_of_bytes(env, info.elem, bytes, off + i*elem_sz, depth + 1)
			if !eok { return "", false }
			strings.write_string(&b, t)
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b), true
	case .Matrix:
		elem_sz := types.size_of(tt, info.elem)
		n := info.mat_rows * info.mat_cols
		strings.write_byte(&b, '{')
		for i in 0 ..< n {
			if i > 0 { strings.write_byte(&b, ',') }
			t, eok := exact_text_of_bytes(env, info.elem, bytes, off + i*elem_sz, depth + 1)
			if !eok { return "", false }
			strings.write_string(&b, t)
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b), true
	case .Struct:
		data := types.struct_data(tt, tid)
		strings.write_byte(&b, '{')
		first := true
		for f in data.fields {
			if f.bit_width > 0 {
				return "", false
			}
			if !first { strings.write_byte(&b, ',') }
			first = false
			t, eok := exact_text_of_bytes(env, f.type, bytes, off + f.offset, depth + 1)
			if !eok { return "", false }
			strings.write_string(&b, t)
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b), true
	case .Soa:
		data := types.soa_data_current(tt, tid)
		leaves := types.soa_flatten_fields(tt, strip_distinct_id(tt, info.elem))
		defer delete(leaves)
		strings.write_byte(&b, '{')
		for i in 0 ..< info.array_len {
			if i > 0 { strings.write_byte(&b, ',') }
			for leaf, li in leaves {
				if li >= len(data.fields) { break }
				col := data.fields[li]
				fsz := types.size_of(tt, leaf.type)
				t, eok := exact_text_of_bytes(env, leaf.type, bytes, off + col.offset + i*fsz, depth + 1)
				if !eok { return "", false }
				strings.write_string(&b, t)
			}
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b), true
	case .Union:
		ud := types.union_data(tt, tid)
		tag: u64 = 0
		for i in 0 ..< ud.tag_size {
			if off + ud.tag_offset + i < len(bytes) {
				tag |= u64(bytes[off + ud.tag_offset + i]) << (8 * u32(i))
			}
		}
		if tag == 0 && !ud.no_nil {
			return "nil", true
		}
		vi := int(tag) - 1 if !ud.no_nil else int(tag)
		if vi < 0 || vi >= len(ud.variants) {
			return "", false
		}
		vt := ud.variants[vi]
		t, eok := exact_text_of_bytes(env, vt, bytes, off, depth + 1)
		if !eok { return "", false }
		return fmt.aprintf("%s=%s", types.canonical_type_name(tt, vt), t), true
	}
	if v, vok := read_const_value_at(tt, tid, bytes, off); vok {
		return exact_text_of_value(env, v, depth)
	}
	return "", false
}

// exact_text_of_literal formats a compound literal by walking its elements
// against the expected aggregate type.
@(private)
exact_text_of_literal :: proc(env: ^Const_Env, e: ^ast.Expr, depth: int) -> (text: string, tid: types.ID, ok: bool) {
	tt := env.tt
	lit_t: types.ID = types.INVALID
	if e.type_expr != nil {
		scratch: diag.List
		if t, tok := resolve_type_expr(tt, e.type_expr, &scratch, "literal"); tok {
			lit_t = t
		}
		diag.destroy(&scratch)
	}
	if lit_t == types.INVALID {
		lit_t = env.expected_type
	}
	if lit_t == types.INVALID {
		// A brace of type names is a typeid array; otherwise leave it untyped.
		all_typeid := len(e.args) > 0
		for a in e.args {
			if a == nil { continue }
			_, at, aok := exact_text_of_expr(env, a, depth + 1)
			if !aok || at != types.TYPEID {
				all_typeid = false
				break
			}
		}
		if all_typeid {
			lit_t = types.add_array(tt, types.TYPEID, len(e.args))
		}
	}
	if lit_t == types.INVALID {
		return "", types.INVALID, false
	}
	b := strings.builder_make()
	strings.write_byte(&b, '{')
	first := true
	lit_base_et := strip_distinct_id(tt, lit_t)
	if (e.kind == .Struct_Literal || e.kind == .Set_Literal) && types.kind_of(tt, lit_base_et) == .Struct {
		// A struct literal is normalized to field order with the zero value
		// for omitted fields, so every spelling of one value shares the text.
		data_et := types.struct_data(tt, lit_base_et)
		ordered := make([]^ast.Expr, len(data_et.fields))
		defer delete(ordered)
		next_pos := 0
		for arg, i in e.args {
			if arg == nil { continue }
			name_et := ""
			if e.arg_names != nil && i < len(e.arg_names) {
				name_et = e.arg_names[i]
			}
			fi_et := -1
			if name_et != "" {
				for f, k in data_et.fields {
					if f.name == name_et {
						fi_et = k
						break
					}
				}
			} else {
				for k in next_pos ..< len(data_et.fields) {
					if ordered[k] == nil {
						fi_et = k
						break
					}
				}
				next_pos = fi_et + 1 if fi_et >= 0 else next_pos
			}
			if fi_et >= 0 {
				ordered[fi_et] = arg
			}
		}
		for f_et, i in data_et.fields {
			if i > 0 { strings.write_byte(&b, ',') }
			if ordered[i] != nil {
				t_et, _, aok_et := exact_text_of_expr(env, ordered[i], depth + 1)
				if !aok_et { return "", types.INVALID, false }
				strings.write_string(&b, t_et)
			} else {
				z_et, zok_et := exact_text_zero_of_type(tt, f_et.type, depth + 1)
				if !zok_et { return "", types.INVALID, false }
				strings.write_string(&b, z_et)
			}
		}
	} else {
		// Guide the elements with the aggregate's element type so nested
		// untyped braces resolve (a #soa of structs, an array of arrays).
		elem_et: types.ID = types.INVALID
		#partial switch types.kind_of(tt, lit_base_et) {
		case .Array, .Simd, .Matrix, .Soa:
			elem_et = types.info_of(tt, lit_base_et).elem
		}
		saved_expected_et := env.expected_type
		defer env.expected_type = saved_expected_et
		for i in 0 ..< len(e.args) {
			if e.args[i] == nil { continue }
			if !first { strings.write_byte(&b, ',') }
			first = false
			if elem_et != types.INVALID {
				env.expected_type = elem_et
			}
			t, _, aok := exact_text_of_expr(env, e.args[i], depth + 1)
			if !aok { return "", types.INVALID, false }
			strings.write_string(&b, t)
		}
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b), lit_t, true
}

// soa_field_exact_text extracts one field of every element of a constant
// fixed #soa array through the elements' declaration AST, so string and
// pointer contents survive (the evaluated byte image keeps only lengths).
@(private)
soa_field_exact_text :: proc(env: ^Const_Env, e: ^ast.Expr, depth: int) -> (text: string, tid: types.ID, ok: bool) {
	tt := env.tt
	decl, base_t, bok := const_base_decl_expr(env, e.left)
	if !bok {
		return "", types.INVALID, false
	}
	base_b := strip_distinct_id(tt, base_t)
	if types.kind_of(tt, base_b) != .Soa {
		return "", types.INVALID, false
	}
	sinfo := types.info_of(tt, base_b)
	if sinfo.soa_kind != 1 || decl.kind != .Array_Literal {
		return "", types.INVALID, false
	}
	elem_t := strip_distinct_id(tt, sinfo.elem)
	n := sinfo.array_len
	texts := make([]string, n)
	found := make([]bool, n)
	defer delete(texts)
	defer delete(found)
	for i in 0 ..< n {
		en := compound_elem_node(env, decl, i)
		if en == nil {
			continue
		}
		fe := element_field_expr(env, en, e.name, elem_t)
		if fe == nil {
			continue
		}
		t, _, fok := exact_text_of_expr(env, fe, depth + 1)
		if !fok {
			return "", types.INVALID, false
		}
		texts[i] = t
		found[i] = true
	}
	// Field type of the column.
	field_t: types.ID = types.INVALID
	if types.kind_of(tt, elem_t) == .Struct {
		for f in types.struct_data(tt, elem_t).fields {
			if f.name == e.name {
				field_t = f.type
				break
			}
		}
	} else if types.kind_of(tt, elem_t) == .Array {
		field_t = types.info_of(tt, elem_t).elem
	}
	if field_t == types.INVALID {
		return "", types.INVALID, false
	}
	b := strings.builder_make()
	strings.write_byte(&b, '{')
	for i in 0 ..< n {
		if i > 0 { strings.write_byte(&b, ',') }
		if found[i] {
			strings.write_string(&b, texts[i])
		} else {
			z, zok := exact_text_zero_of_type(tt, field_t, depth + 1)
			if !zok { return "", types.INVALID, false }
			strings.write_string(&b, z)
		}
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b), types.add_array(tt, field_t, n), true
}

// const_base_decl_expr resolves the declaration expression and type of a
// constant base expression (an Ident or a chain of constant selectors).
@(private)
const_base_decl_expr :: proc(env: ^Const_Env, e: ^ast.Expr) -> (decl: ^ast.Expr, tid: types.ID, ok: bool) {
	if e == nil {
		return nil, types.INVALID, false
	}
	if e.kind == .Ident {
		if ci := find_const(env, e.name); ci >= 0 {
			if resolve_const(env, ci) {
				return env.entries[ci].decl.expr, env.entries[ci].value.type, true
			}
		}
		if ov := find_nested_override(env, e.name); ov != nil {
			return ov.expr, types.INVALID, ov.expr != nil
		}
	}
	if v, vok := const_eval_expr_quiet(env, e); vok {
		return nil, v.type, false
	}
	return nil, types.INVALID, false
}

// compound_elem_node returns the AST of element `index` of an array literal,
// honouring keyed and range designators.
@(private)
compound_elem_node :: proc(env: ^Const_Env, cl: ^ast.Expr, index: int) -> ^ast.Expr {
	if cl == nil || cl.args == nil {
		return nil
	}
	has_keys := false
	if cl.key_exprs != nil {
		for k in cl.key_exprs {
			if k != nil { has_keys = true; break }
		}
	}
	if !has_keys {
		return cl.args[index] if index < len(cl.args) else nil
	}
	for arg, i in cl.args {
		k: ^ast.Expr = nil
		if i < len(cl.key_exprs) {
			k = cl.key_exprs[i]
		}
		if k == nil {
			continue
		}
		if k.kind == .Range_Expr {
			lo_v, lo_ok := const_eval_expr_quiet(env, k.left)
			hi_v, hi_ok := const_eval_expr_quiet(env, k.right)
			if !lo_ok || !hi_ok { continue }
			lo := int(i64(lo_v.int_value))
			hi := int(i64(hi_v.int_value))
			if k.assert_ok { hi += 1 }
			if lo <= index && index < hi {
				return arg
			}
		} else {
			kv, kv_ok := const_eval_expr_quiet(env, k)
			if kv_ok && int(i64(kv.int_value)) == index {
				return arg
			}
		}
	}
	return nil
}

// element_field_expr returns the expression for field `name` of one element
// literal. A named literal is searched by designator or field order; any other
// element expression gets a synthesized `elem.name` selector.
@(private)
element_field_expr :: proc(env: ^Const_Env, en: ^ast.Expr, name: string, elem_t: types.ID) -> ^ast.Expr {
	tt := env.tt
	if en.kind == .Struct_Literal || en.kind == .Set_Literal {
		field_index := -1
		if types.kind_of(tt, elem_t) == .Struct {
			for f, fi in types.struct_data(tt, elem_t).fields {
				if f.name == name {
					field_index = fi
					break
				}
			}
		}
		if en.arg_names != nil {
			for an, i in en.arg_names {
				if an == name && i < len(en.args) {
					return en.args[i]
				}
			}
		}
		if field_index >= 0 {
			pos := 0
			for i in 0 ..< len(en.args) {
				if en.arg_names != nil && i < len(en.arg_names) && en.arg_names[i] != "" {
					continue
				}
				if pos == field_index && en.args[i] != nil {
					return en.args[i]
				}
				pos += 1
			}
		}
		return nil
	}
	sel := new(ast.Expr)
	sel^ = ast.Expr{kind = .Field, pos = en.pos, left = en, name = name}
	return sel
}

// exact_text_zero_of_type formats the zero value of a type.
@(private)
exact_text_zero_of_type :: proc(tt: ^types.Table, tid: types.ID, depth: int) -> (string, bool) {
	if depth > EXACT_TEXT_MAX_DEPTH {
		return "", false
	}
	base := strip_distinct_id(tt, tid)
	info := types.info_of(tt, base)
	k := info.kind
	if info.is_enum || types.is_integer(tt, tid) || types.is_integer_kind(k) {
		return "0", true
	}
	if k == .Bool {
		return "false", true
	}
	if k == .String {
		return "\"\"", true
	}
	if k == .CString {
		return "nil", true
	}
	if k == .Typeid {
		return types.CANONICAL_NONE_TYPE, true
	}
	if types.is_float(tt, tid) {
		return "0", true
	}
	if k == .Array || k == .Simd {
		b := strings.builder_make()
		strings.write_byte(&b, '{')
		for i in 0 ..< info.array_len {
			if i > 0 { strings.write_byte(&b, ',') }
			t, ok := exact_text_zero_of_type(tt, info.elem, depth + 1)
			if !ok { return "", false }
			strings.write_string(&b, t)
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b), true
	}
	if k == .Struct {
		data := types.struct_data(tt, base)
		b := strings.builder_make()
		strings.write_byte(&b, '{')
		for f, i in data.fields {
			if i > 0 { strings.write_byte(&b, ',') }
			t, ok := exact_text_zero_of_type(tt, f.type, depth + 1)
			if !ok { return "", false }
			strings.write_string(&b, t)
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b), true
	}
	if k == .Pointer || k == .Multi_Pointer || k == .Rawptr || k == .Procedure || k == .Slice || k == .Dynamic || k == .Map || k == .Any || k == .Union || k == .Soa {
		return "nil", true
	}
	return "", false
}

// write_exact_quoted writes a string in Odin literal syntax, escaping it the
// way the reference's exact-value printer does.
@(private)
write_exact_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\a': strings.write_string(b, "\\a")
		case '\b': strings.write_string(b, "\\b")
		case '\e': strings.write_string(b, "\\e")
		case '\f': strings.write_string(b, "\\f")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case '\v': strings.write_string(b, "\\v")
		case:
			if ch < 0x20 || ch == 0x7f {
				fmt.sbprintf(b, "\\x%02x", int(ch))
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}
