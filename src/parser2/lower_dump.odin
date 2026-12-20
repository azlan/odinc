// Compact structural dumper for ast.File, used by the parser2 lowering
// differential harness. The parser2 tree and the lowered ast.File are dumped
// with the same printer so `diff` points at the first divergence.
package parser2

import "../ast"
import "core:fmt"
import "core:strings"

Dump :: struct {
	b: strings.Builder,
}

dump_init :: proc(d: ^Dump) {
	d.b = strings.builder_make()
}

dump_destroy :: proc(d: ^Dump) {
	strings.builder_destroy(&d.b)
}

dump_str :: proc(d: ^Dump) -> string {
	return strings.to_string(d.b)
}

w :: proc(d: ^Dump, format: string, args: ..any) {
	fmt.sbprintf(&d.b, format, ..args)
}

dump_expr :: proc(d: ^Dump, e: ^ast.Expr) {
	if e == nil {
		w(d, "nil")
		return
	}
	w(d, "%v", e.kind)
	#partial switch e.kind {
	case .Ident, .Implicit_Selector:
		w(d, "(%s)", e.name)
	case .Int_Literal:
		if e.type_expr != nil {
			w(d, "[type:")
			dump_type(d, e.type_expr)
			w(d, "]")
		} else {
			w(d, "(%d)", e.int_value)
		}
	case .Float_Literal:
		w(d, "(%v)", e.float_value)
	case .Bool_Literal:
		w(d, "(%v)", e.bool_value)
	case .String_Literal:
		w(d, "(%s)", string(e.string_bytes))
	case .Unary:
		w(d, "{{%v ", e.unary_op)
		dump_expr(d, e.left)
		w(d, "}")
	case .Binary:
		w(d, "{{%v ", e.binary_op)
		dump_expr(d, e.left)
		w(d, " ")
		dump_expr(d, e.right)
		w(d, "}")
	case .Ternary:
		w(d, "{{cond ")
		dump_expr(d, e.left)
		w(d, " then ")
		dump_expr(d, e.right)
		w(d, " else ")
		dump_expr(d, e.low)
		w(d, "}")
	case .Call:
		w(d, "{{call %s callee ", e.name)
		dump_expr(d, e.left)
		w(d, " args [")
		for a, i in e.args {
			if i > 0 { w(d, ", ") }
			if i < len(e.arg_names) && e.arg_names[i] != "" {
				w(d, "%s=", e.arg_names[i])
			}
			dump_expr(d, a)
		}
		w(d, "]}")
	case .Field:
		w(d, "{{")
		dump_expr(d, e.left)
		w(d, ".%s}", e.name)
	case .Index:
		w(d, "{{")
		dump_expr(d, e.left)
		w(d, "[")
		dump_expr(d, e.right)
		if len(e.args) > 0 {
			w(d, ", ")
			dump_expr(d, e.args[0])
		}
		w(d, "]}")
	case .Slice_Expr:
		w(d, "{{")
		dump_expr(d, e.left)
		w(d, "[")
		dump_expr(d, e.low)
		w(d, ":")
		dump_expr(d, e.high)
		w(d, "]}")
	case .Deref:
		w(d, "{{^")
		dump_expr(d, e.left)
		w(d, "}")
	case .Address_Of:
		w(d, "{{&")
		dump_expr(d, e.left)
		w(d, "}")
	case .Type_Assert:
		w(d, "{{")
		dump_expr(d, e.left)
		w(d, ".(")
		if e.type_switch {
			w(d, "type")
		} else {
			dump_type(d, e.type_expr)
		}
		w(d, ")}")
	case .Or_Else:
		w(d, "{{")
		dump_expr(d, e.left)
		w(d, " or_else ")
		dump_expr(d, e.right)
		w(d, "}")
	case .Or_Return:
		w(d, "{{")
		dump_expr(d, e.left)
		w(d, " or_return}")
	case .Or_Break, .Or_Continue:
		w(d, "{{")
		dump_expr(d, e.left)
		w(d, " %v %s}", e.kind, e.name)
	case .Cast:
		w(d, "{{cast ")
		dump_type(d, e.type_expr)
		w(d, " ")
		dump_expr(d, e.left)
		w(d, "}")
	case .Struct_Literal, .Array_Literal, .Set_Literal:
		if e.type_expr != nil {
			w(d, "{{")
			dump_type(d, e.type_expr)
			w(d, "}{{")
		} else {
			w(d, "{{%s}{{", e.name)
		}
		for a, i in e.args {
			if i > 0 { w(d, ", ") }
			if e.key_exprs != nil && i < len(e.key_exprs) && e.key_exprs[i] != nil {
				dump_expr(d, e.key_exprs[i])
				w(d, "=")
			} else if e.arg_names != nil && i < len(e.arg_names) && e.arg_names[i] != "" {
				w(d, "%s=", e.arg_names[i])
			}
			dump_expr(d, a)
		}
		w(d, "}")
	case .Spread:
		w(d, "{{..")
		dump_expr(d, e.left)
		w(d, "}")
	case .Range_Expr:
		w(d, "{{")
		dump_expr(d, e.left)
		w(d, " ..%s ", e.assert_ok ? "=" : "<")
		dump_expr(d, e.right)
		w(d, "}")
	case .Panic:
		w(d, "{{panic ")
		dump_expr(d, e.left)
		w(d, "}")
	case .Load:
		w(d, "{{load ")
		for a in e.args {
			dump_expr(d, a)
		}
		w(d, "}")
	case .Caller_Location:
		w(d, "{{loc %s}", e.name)
	case .Hash_Directive:
		w(d, "{{hash %s ", e.name)
		dump_expr(d, e.left)
		w(d, "}")
	}
}

dump_type :: proc(d: ^Dump, t: ^ast.Type_Expr) {
	if t == nil {
		w(d, "nil")
		return
	}
	w(d, "%v", t.kind)
	#partial switch t.kind {
	case .Named:
		if t.pkg != "" {
			w(d, "(%s.%s)", t.pkg, t.name)
		} else {
			w(d, "(%s)", t.name)
		}
		if len(t.type_args) > 0 {
			w(d, "<")
			for a, i in t.type_args {
				if i > 0 { w(d, ", ") }
				dump_type(d, a)
			}
			w(d, ">")
		}
	case .Polymorphic:
		w(d, "($%s", t.name)
		if t.elem != nil {
			w(d, "/")
			dump_type(d, t.elem)
		}
		w(d, ")")
	case .Pointer, .Multi_Pointer, .Slice:
		w(d, "{{")
		dump_type(d, t.elem)
		w(d, "}")
	case .Array:
		w(d, "[%d %s %s ", t.array_len, t.array_len_name, t.pkg)
		dump_expr(d, t.array_len_expr)
		if t.array_index_type != nil {
			w(d, " enum ")
			dump_type(d, t.array_index_type)
		}
		w(d, "]")
		dump_type(d, t.elem)
	case .Dynamic:
		w(d, "[%v ", t.dyn_fixed)
		w(d, "%d %s ", t.array_len, t.array_len_name)
		dump_expr(d, t.array_len_expr)
		w(d, "]")
		dump_type(d, t.elem)
	case .Map:
		w(d, "[")
		dump_type(d, t.key_elem)
		w(d, "]")
		dump_type(d, t.elem)
	case .Matrix:
		w(d, "[%d,%d %s,%s row_major=%v]", t.array_len, t.mat_cols, t.array_len_name, t.mat_cols_name, t.mat_row_major)
		dump_type(d, t.elem)
	case .Procedure:
		w(d, "(")
		for pr, i in t.proc_params {
			if i > 0 { w(d, ", ") }
			w(d, "%s:", pr.name)
			dump_type(d, pr.type_expr)
			if pr.variadic { w(d, "...") }
			if pr.any_int { w(d, " any_int") }
		}
		w(d, ")")
		if t.proc_returns != nil {
			w(d, " -> (")
			for pr, i in t.proc_returns {
				if i > 0 { w(d, ", ") }
				w(d, "%s:", pr.name)
				dump_type(d, pr.type_expr)
			}
			w(d, ")")
		}
		if t.proc_variadic { w(d, " variadic") }
		if t.proc_contextless { w(d, " contextless") }
	case .Anonymous_Struct:
		w(d, "{{")
		for f, i in t.anon_fields {
			if i > 0 { w(d, ", ") }
			w(d, "%s:", f.name)
			dump_type(d, f.type_expr)
			if f.tag != "" { w(d, " tag=%s", f.tag) }
			if f.is_using { w(d, " using") }
			if f.is_subtype { w(d, " subtype") }
			if f.variadic { w(d, " variadic") }
		}
		w(d, "} raw=%v packed=%v simple=%v", t.struct_raw_union, t.struct_packed, t.struct_simple)
	case .Anonymous_Union:
		w(d, "{{")
		for v, i in t.anon_variants {
			if i > 0 { w(d, ", ") }
			dump_type(d, v)
		}
		w(d, "} no_nil=%v shared_nil=%v", t.union_no_nil, t.union_shared_nil)
	case .Anonymous_Enum:
		w(d, "{{")
		for m, i in t.anon_members {
			if i > 0 { w(d, ", ") }
			w(d, "%s", m.name)
			if m.value != nil {
				w(d, "=")
				dump_expr(d, m.value)
			}
		}
		w(d, "} base ")
		dump_type(d, t.elem)
	case .Bit_Set:
		w(d, "[")
		dump_type(d, t.elem)
		if t.bitset_lower_expr != nil {
			w(d, " range ")
			dump_expr(d, t.bitset_lower_expr)
			w(d, " ..%s ", t.bitset_inclusive ? "=" : "<")
			dump_expr(d, t.bitset_upper_expr)
		}
		w(d, " under %s nbits %d]", t.bitset_underlying, t.array_len)
	case .Expr_Arg:
		w(d, "{{")
		dump_expr(d, t.const_expr)
		w(d, "}")
	case .Simd:
		w(d, "[%d %s ", t.array_len, t.array_len_name)
		dump_expr(d, t.array_len_expr)
		w(d, "]")
		dump_type(d, t.elem)
	case .Type_Of_Expr:
		w(d, "{{type_of ")
		dump_expr(d, t.array_len_expr)
		w(d, "}")
	}
}

dump_param :: proc(d: ^Dump, p: ast.Param) {
	w(d, "%s:", p.name)
	dump_type(d, p.type_expr)
	if p.default_expr != nil {
		w(d, "=")
		dump_expr(d, p.default_expr)
	}
	if p.tag != "" { w(d, " tag=%s", p.tag) }
	if p.is_using { w(d, " using") }
	if p.is_subtype { w(d, " subtype") }
	if p.variadic { w(d, " variadic") }
	if p.any_int { w(d, " any_int") }
}

dump_stmt :: proc(d: ^Dump, s: ^ast.Stmt, indent: int) {
	if s == nil {
		w(d, "%*snil\n", indent, "")
		return
	}
	w(d, "%*s%v", indent, "", s.kind)
	#partial switch s.kind {
	case .Var_Decl:
		w(d, " %s", s.name)
		if s.is_static { w(d, " static") }
		if s.is_thread_local { w(d, " thread_local") }
		if s.names != nil { w(d, " names=%v", s.names) }
		if s.type_expr != nil {
			w(d, ": ")
			dump_type(d, s.type_expr)
		}
		if s.expr != nil {
			w(d, " = ")
			dump_expr(d, s.expr)
		}
		if s.exprs != nil {
			w(d, " = (")
			for e, i in s.exprs {
				if i > 0 { w(d, ", ") }
				dump_expr(d, e)
			}
			w(d, ")")
		}
	case .Assign:
		w(d, " %v ", s.assign_op)
		if s.lhs != nil { dump_expr(d, s.lhs) }
		if s.lhs_list != nil {
			for e, i in s.lhs_list {
				if i > 0 { w(d, ", ") }
				dump_expr(d, e)
			}
		}
		w(d, " = ")
		if s.expr != nil { dump_expr(d, s.expr) }
		if s.exprs != nil {
			for e, i in s.exprs {
				if i > 0 { w(d, ", ") }
				dump_expr(d, e)
			}
		}
	case .Expr:
		w(d, " ")
		dump_expr(d, s.expr)
	case .Return:
		w(d, " ")
		dump_expr(d, s.expr)
		if s.exprs != nil {
			for e in s.exprs {
				w(d, " ")
				dump_expr(d, e)
			}
		}
	case .If, .When:
		w(d, " cond=")
		dump_expr(d, s.cond)
		if s.init != nil {
			w(d, " init=")
			dump_stmt(d, s.init, 0)
		}
	case .For:
		if s.init != nil {
			w(d, " init=")
			dump_stmt(d, s.init, 0)
		}
		w(d, " cond=")
		dump_expr(d, s.cond)
		if s.post != nil {
			w(d, " post=")
			dump_stmt(d, s.post, 0)
		}
	case .For_Iter:
		w(d, " names=%v refs=%v,%v reverse=%v expr=", s.names, s.iter_ref, s.iter_ref2, s.reverse)
		dump_expr(d, s.expr)
	case .Switch:
		w(d, " var=%s expr=", s.switch_var)
		dump_expr(d, s.expr)
	case .Block, .Defer:
	case .Break, .Continue:
		w(d, " %s", s.name)
	case .Using:
		w(d, " ")
		dump_expr(d, s.expr)
	}
	w(d, " nested=%d/%d/%d\n", s.nested_kind, s.nested_idx, s.nested_count)
	for bs in s.body {
		dump_stmt(d, bs, indent + 2)
	}
	for bs in s.else_body {
		dump_stmt(d, bs, indent + 2)
	}
	for c in s.cases {
		w(d, "%*scase:", indent + 2, "")
		for v in c.values {
			w(d, " ")
			dump_expr(d, v)
		}
		w(d, "\n")
		for bs in c.body {
			dump_stmt(d, bs, indent + 4)
		}
	}
}

dump_ast_file :: proc(f: ^ast.File) -> string {
	d: Dump
	dump_init(&d)
	w(&d, "package %s\n", f.package_name)
	for im in f.imports {
		w(&d, "import %s %s\n", im.alias, im.path)
	}
	for fl in f.foreign_libs {
		w(&d, "foreign_lib %s %s\n", fl.alias, fl.spec)
	}
	for pd in f.procs {
		w(&d, "proc %s", pd.name)
		if pd.privacy != .Public { w(&d, " private=%v", pd.privacy) }
		if pd.is_foreign { w(&d, " foreign") }
		if pd.is_stub { w(&d, " stub") }
		if pd.is_test { w(&d, " test") }
		if pd.is_init { w(&d, " init") }
		if pd.is_fini { w(&d, " fini") }
		if pd.contextless { w(&d, " contextless") }
		if pd.c_conv { w(&d, " c_conv") }
		if pd.variadic { w(&d, " variadic") }
		if pd.foreign_link_name != "" { w(&d, " link=%s", pd.foreign_link_name) }
		if pd.poly_names != nil { w(&d, " poly=%v", pd.poly_names) }
		if pd.enclosing_poly_names != nil { w(&d, " enclosing=%v", pd.enclosing_poly_names) }
		if pd.parent_proc_name != "" { w(&d, " parent=%s", pd.parent_proc_name) }
		w(&d, " params [")
		for p, i in pd.params {
			if i > 0 { w(&d, ", ") }
			dump_param(&d, p)
		}
		w(&d, "]")
		if pd.return_type != nil {
			w(&d, " ret ")
			dump_type(&d, pd.return_type)
		}
		if pd.returns != nil {
			w(&d, " returns [")
			for p, i in pd.returns {
				if i > 0 { w(&d, ", ") }
				dump_param(&d, p)
			}
			w(&d, "]")
		}
		if pd.where_expr != nil {
			w(&d, " where ")
			dump_expr(&d, pd.where_expr)
		}
		w(&d, "\n")
		for s in pd.body {
			dump_stmt(&d, s, 2)
		}
	}
	for cd in f.consts {
		w(&d, "const %s", cd.name)
		if cd.privacy != .Public { w(&d, " private=%v", cd.privacy) }
		if cd.is_poly_nested { w(&d, " poly_nested") }
		if cd.when_cond != nil {
			w(&d, " when ")
			dump_expr(&d, cd.when_cond)
			w(&d, " neg=%v", cd.when_neg)
		}
		if cd.type_expr != nil {
			w(&d, " type ")
			dump_type(&d, cd.type_expr)
		}
		if cd.expr != nil {
			w(&d, " = ")
			dump_expr(&d, cd.expr)
		}
		w(&d, "\n")
	}
	for gd in f.globals {
		w(&d, "global %s", gd.name)
		if gd.privacy != .Public { w(&d, " private=%v", gd.privacy) }
		if gd.is_const { w(&d, " const") }
		if gd.is_foreign { w(&d, " foreign alias=%s link=%s", gd.foreign_lib_alias, gd.foreign_link_name) }
		if gd.is_thread_local { w(&d, " thread_local") }
		if gd.type_expr != nil {
			w(&d, " type ")
			dump_type(&d, gd.type_expr)
		}
		if gd.expr != nil {
			w(&d, " = ")
			dump_expr(&d, gd.expr)
		}
		w(&d, "\n")
	}
	for sd in f.structs {
		w(&d, "struct %s", sd.name)
		if sd.privacy != .Public { w(&d, " private=%v", sd.privacy) }
		if sd.is_raw_union { w(&d, " raw_union") }
		if sd.is_packed { w(&d, " packed") }
		if sd.is_simple { w(&d, " simple") }
		if sd.poly_names != nil { w(&d, " poly=%v", sd.poly_names) }
		w(&d, " fields [")
		for p, i in sd.fields {
			if i > 0 { w(&d, ", ") }
			dump_param(&d, p)
		}
		w(&d, "]\n")
	}
	for ed in f.enums {
		w(&d, "enum %s", ed.name)
		if ed.privacy != .Public { w(&d, " private=%v", ed.privacy) }
		if ed.underlying != nil {
			w(&d, " base ")
			dump_type(&d, ed.underlying)
		}
		w(&d, " members [")
		for m, i in ed.fields {
			if i > 0 { w(&d, ", ") }
			w(&d, "%s", m.name)
			if m.value != nil {
				w(&d, "=")
				dump_expr(&d, m.value)
			}
		}
		w(&d, "]\n")
	}
	for dd in f.distincts {
		w(&d, "distinct %s", dd.name)
		if dd.privacy != .Public { w(&d, " private=%v", dd.privacy) }
		w(&d, " under ")
		dump_type(&d, dd.underlying)
		w(&d, "\n")
	}
	for ptd in f.proc_types {
		w(&d, "proc_type %s", ptd.name)
		if ptd.privacy != .Public { w(&d, " private=%v", ptd.privacy) }
		w(&d, " ")
		dump_type(&d, ptd.type_expr)
		w(&d, "\n")
	}
	for pgd in f.proc_groups {
		w(&d, "proc_group %s", pgd.name)
		if pgd.privacy != .Public { w(&d, " private=%v", pgd.privacy) }
		if pgd.is_builtin_wrapper { w(&d, " builtin") }
		w(&d, " %v\n", pgd.members)
	}
	for ud in f.unions {
		w(&d, "union %s", ud.name)
		if ud.privacy != .Public { w(&d, " private=%v", ud.privacy) }
		if ud.no_nil { w(&d, " no_nil") }
		if ud.shared_nil { w(&d, " shared_nil") }
		if ud.poly_names != nil { w(&d, " poly=%v", ud.poly_names) }
		w(&d, " variants [")
		for v, i in ud.variants {
			if i > 0 { w(&d, ", ") }
			dump_type(&d, v)
		}
		w(&d, "]\n")
	}
	for bd in f.bit_sets {
		w(&d, "bit_set %s", bd.name)
		if bd.privacy != .Public { w(&d, " private=%v", bd.privacy) }
		w(&d, " ")
		dump_type(&d, bd.type_expr)
		w(&d, "\n")
	}
	for sd in f.simd_types {
		w(&d, "simd %s", sd.name)
		if sd.privacy != .Public { w(&d, " private=%v", sd.privacy) }
		w(&d, " ")
		dump_type(&d, sd.type_expr)
		if sd.when_cond != nil {
			w(&d, " when ")
			dump_expr(&d, sd.when_cond)
			w(&d, " else ")
			dump_type(&d, sd.when_else)
		}
		w(&d, "\n")
	}
	return dump_str(&d)
}
