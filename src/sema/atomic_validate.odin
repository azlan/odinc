// Validation of the pointer argument of the atomic intrinsics, mirroring the
// official checker's check_atomic_ptr_argument:
//
//   - the address must be aligned for the accessed element (a `u32` cast to
//     `^u64` may be misaligned, which an atomic access faults on),
//   - it must not point into a #packed struct, where any address is possible,
//   - a write must not go through read-only storage (@(rodata)), which faults
//     when written (a compare-exchange does even when it fails).
//
// The address-of is found through any conversions of the pointer, as the
// official checker does. Diagnostics point at the whole pointer argument and
// quote the addressed expression, like the oracle.
package sema

import "core:fmt"
import "../checked"
import "../diag"
import "../types"

// atomic_ptr_argument validates `operand`, the pointer argument of the atomic
// intrinsic `name`, which accesses values of type `elem`. `writes` is whether
// the operation stores to it. Returns false when a diagnostic was added.
atomic_ptr_argument :: proc(c: ^Checker, operand: ^checked.Expr, pos: int, name: string, elem: types.ID, writes: bool) -> bool {
	tt := &c.program.types
	// The accessed type must be one atomics can operate on, and lock-free on
	// this target.
	if !atomic_is_valid_type(tt, elem) {
		diag.add(c.diags, pos, "Only an integer, floating-point, boolean, or pointer can be used as an atomic for '%s'", name)
		return false
	}
	if !atomic_is_lock_free(tt, elem) {
		diag.add(c.diags, pos, "'%s' cannot be used as an atomic for '%s' on this target, as it is not lock-free", type_name(tt, elem), name)
		return false
	}
	address := atomic_address_of(operand)
	if address == nil || address.left == nil {
		return true
	}
	buf: [dynamic]u8
	defer delete(buf)
	atomic_expr_write(c, address.left, &buf)
	operand_str := string(buf[:])

	// What is within a #packed struct may be at any address.
	{
		x := address.left
		for x != nil {
			base: ^checked.Expr
			if x.kind == .Field {
				base = x.left
			} else if x.kind == .Index && x.left != nil && atomic_is_array_like(tt, x.left.type) {
				base = x.left
			} else {
				break
			}
			if base == nil {
				break
			}
			t := base.type
			for types.is_distinct(tt, t) {
				t = types.elem_of(tt, t)
			}
			if types.kind_of(tt, t) == .Pointer {
				t = types.elem_of(tt, t)
				for types.is_distinct(tt, t) {
					t = types.elem_of(tt, t)
				}
			}
			if types.kind_of(tt, t) == .Struct && types.struct_data(tt, t).is_packed {
				diag.add(c.diags, pos, "'%s' may be misaligned for '%s', as it is within a #packed struct", operand_str, name)
				return false
			}
			if types.kind_of(tt, base.type) == .Pointer {
				break
			}
			x = base
		}
	}

	// e.g. a `u32` converted to a `^u64`, which an atomic access faults on, or
	// splits, when misaligned.
	align := atomic_address_alignment(c, address.left)
	if align < types.size_of(tt, elem) {
		diag.add(c.diags, pos, "'%s' may be misaligned for '%s' of '%s', as it is only known to be %d byte aligned", operand_str, name, type_name(tt, elem), align)
		return false
	}

	// What is within @(rodata) faults when written.
	if writes {
		x := address.left
		for x != nil {
			if x.kind == .Field {
				if x.left == nil || types.kind_of(tt, x.left.type) == .Pointer {
					break
				}
				x = x.left
			} else if x.kind == .Index && x.left != nil && atomic_is_array_like(tt, x.left.type) {
				x = x.left
			} else {
				break
			}
		}
		base_name := ""
		is_rodata := false
		if x != nil {
			if x.kind == .Global {
				if x.global >= 0 && x.global < len(c.program.globals) {
					is_rodata = c.program.globals[x.global].is_rodata
					base_name = atomic_global_name(c, x.global)
				}
			} else if x.kind == .Local && c.procedure != nil && x.local >= 0 && x.local < len(c.procedure.locals) {
				base_name = c.procedure.locals[x.local].name
				if gi, has := c.procedure.static_globals[x.local]; has && gi >= 0 && gi < len(c.program.globals) {
					is_rodata = c.program.globals[gi].is_rodata
				}
			}
		}
		if is_rodata {
			if x == address.left {
				diag.add(c.diags, pos, "'%s' is @(rodata), which faults when written, as '%s' does", operand_str, name)
			} else {
				diag.add(c.diags, pos, "'%s' is within @(rodata) '%s', which faults when written, as '%s' does", operand_str, base_name, name)
			}
			return false
		}
	}
	return true
}

// atomic_is_valid_type reports whether values of type `id` can be accessed
// atomically: after unwrapping what the official checker's core_type does
// (distincts, enums, bit_sets), a pointer-like type or a boolean, integer,
// float or rune.
atomic_is_valid_type :: proc(tt: ^types.Table, id: types.ID) -> bool {
	t := id
	for {
		if types.is_distinct(tt, t) || types.is_enum(tt, t) {
			t = types.elem_of(tt, t)
			continue
		}
		break
	}
	k := types.kind_of(tt, t)
	#partial switch k {
	case .Pointer, .Multi_Pointer, .Procedure, .CString, .Rawptr:
		return true
	case .Bit_Set:
		// A bit_set is atomic as its backing integer: an explicit backing
		// must be one (a multi-word array backing is not).
		under := types.info_of(tt, t).key_elem
		if under != types.INVALID {
			return types.is_integer(tt, under)
		}
		return true
	}
	return types.is_integer(tt, t) || types.is_float(tt, t) || k == .Bool
}

// atomic_is_lock_free reports whether an atomic access of type `id` is a
// single hardware operation on this target. x86-64 handles anything up to 16
// bytes that is naturally aligned (the official amd64 default enables cx16).
atomic_is_lock_free :: proc(tt: ^types.Table, id: types.ID) -> bool {
	size := types.size_of(tt, id)
	return size <= 16 && (size & (size - 1)) == 0 && types.align_of(tt, id) >= size
}

// atomic_address_of returns the `&x` a pointer argument is, through any
// conversions of it, or nil when the pointer does not come from an address-of.
atomic_address_of :: proc(e: ^checked.Expr) -> ^checked.Expr {
	x := e
	// A pointer cast is a conversion, lowered as a bit-cast (transmute) when
	// the representation does not change.
	for x != nil && (x.kind == .Conversion || x.kind == .Transmute) {
		x = x.left
	}
	if x != nil && x.kind == .Address_Of {
		return x
	}
	return nil
}

// atomic_is_array_like reports whether values of type `id` are indexable as
// arrays (the official checker's is_type_array_like: arrays, including
// enumerated ones, which have no own kind here).
atomic_is_array_like :: proc(tt: ^types.Table, id: types.ID) -> bool {
	t := id
	for types.is_distinct(tt, t) {
		t = types.elem_of(tt, t)
	}
	return types.kind_of(tt, t) == .Array
}

// atomic_address_alignment is the alignment the atomic address `x` is known
// to have: the type's alignment, reduced by the offsets a field selection or
// an index adds (the official checker's check_atomic_address_alignment).
atomic_address_alignment :: proc(c: ^Checker, e: ^checked.Expr) -> int {
	tt := &c.program.types
	if e == nil {
		return 1
	}
	#partial switch e.kind {
	case .Address_Of:
		return atomic_address_alignment(c, e.left)
	case .Field:
		// Swizzles and bit fields are not ordinary selections.
		if e.bit_width != 0 || e.left == nil {
			break
		}
		base_t := e.left.type
		for types.is_distinct(tt, base_t) {
			base_t = types.elem_of(tt, base_t)
		}
		if types.kind_of(tt, base_t) == .Pointer {
			base_t = types.elem_of(tt, base_t)
			for types.is_distinct(tt, base_t) {
				base_t = types.elem_of(tt, base_t)
			}
		}
		bk := types.kind_of(tt, base_t)
		if bk != .Struct && bk != .Union {
			break
		}
		align := types.align_of(tt, base_t)
		if types.kind_of(tt, e.left.type) != .Pointer {
			align = min(align, atomic_address_alignment(c, e.left))
		}
		if e.field_offset != 0 {
			align = min(align, e.field_offset & -e.field_offset)
		}
		return align
	case .Index:
		base_t := e.left.type if e.left != nil else types.INVALID
		for types.is_distinct(tt, base_t) {
			base_t = types.elem_of(tt, base_t)
		}
		if types.kind_of(tt, base_t) != .Array {
			break
		}
		align := atomic_address_alignment(c, e.left)
		offset := types.size_of(tt, types.elem_of(tt, base_t))
		if idx, idx_ok := checked_const_int_value(e.right); idx_ok {
			offset *= int(idx)
		}
		if offset != 0 {
			align = min(align, offset & -offset)
		}
		return align
	}
	align := types.align_of(tt, e.type)
	return align if align > 0 else 1
}

// atomic_global_name is the source name of a global. The official checker
// names a @(static) local's storage after the local, while odinc's backing
// global carries a mangled name.
atomic_global_name :: proc(c: ^Checker, gi: int) -> string {
	if gi < 0 || gi >= len(c.program.globals) {
		return ""
	}
	if c.procedure != nil {
		for li, lgi in c.procedure.static_globals {
			if lgi == gi && li >= 0 && li < len(c.procedure.locals) {
				return c.procedure.locals[li].name
			}
		}
	}
	return c.program.globals[gi].name
}

// atomic_append appends every byte of `s`.
atomic_append :: proc(buf: ^[dynamic]u8, s: string) {
	for i in 0 ..< len(s) {
		append(buf, s[i])
	}
}

// atomic_expr_write renders a checked expression for an atomic diagnostic the
// way the official checker's expr_to_string renders the source it came from.
atomic_expr_write :: proc(c: ^Checker, e: ^checked.Expr, buf: ^[dynamic]u8) {
	if e == nil {
		return
	}
	#partial switch e.kind {
	case .Global:
		atomic_append(buf, atomic_global_name(c, e.global))
	case .Local:
		if c.procedure != nil && e.local >= 0 && e.local < len(c.procedure.locals) {
			atomic_append(buf, c.procedure.locals[e.local].name)
		}
	case .Field:
		atomic_expr_write(c, e.left, buf)
		append(buf, '.')
		if name := atomic_field_name(c, e); name != "" {
			atomic_append(buf, name)
		} else {
			append(buf, '?')
		}
	case .Index:
		atomic_expr_write(c, e.left, buf)
		append(buf, '[')
		if v, v_ok := checked_const_int_value(e.right); v_ok {
			atomic_append(buf, fmt.tprintf("%d", v))
		} else {
			atomic_expr_write(c, e.right, buf)
		}
		append(buf, ']')
	case .Deref:
		atomic_expr_write(c, e.left, buf)
		append(buf, '^')
	case .Address_Of:
		append(buf, '&')
		atomic_expr_write(c, e.left, buf)
	case .Conversion:
		atomic_expr_write(c, e.left, buf)
	case:
		append(buf, '?')
	}
}

// atomic_field_name recovers the name of a selected field from its offset,
// when exactly one field of the base struct has that offset.
atomic_field_name :: proc(c: ^Checker, e: ^checked.Expr) -> string {
	tt := &c.program.types
	if e.left == nil {
		return ""
	}
	t := e.left.type
	for types.is_distinct(tt, t) {
		t = types.elem_of(tt, t)
	}
	if types.kind_of(tt, t) == .Pointer {
		t = types.elem_of(tt, t)
		for types.is_distinct(tt, t) {
			t = types.elem_of(tt, t)
		}
	}
	if types.kind_of(tt, t) != .Struct {
		return ""
	}
	name := ""
	matches := 0
	for f in types.struct_data(tt, t).fields {
		if f.offset == e.field_offset {
			name = f.name
			matches += 1
		}
	}
	return name if matches == 1 else ""
}
