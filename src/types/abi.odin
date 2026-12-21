package types

// SysV ABI classification shared by every consumer that must agree on a
// procedure's calling convention: the direct emitter (module_emit.odin), the
// SSA emitter (via classify_arguments) and IR lowering (proc_type_uses_sret).
// Keeping the predicate here means a backend and the IR can never disagree
// about whether a result travels in registers or through a hidden pointer.

// aggregate_has_unaligned_field reports whether any field inside an aggregate
// sits at an address that is not naturally aligned for its type. The SysV
// classifier treats such an aggregate as MEMORY.
aggregate_has_unaligned_field :: proc(t: ^Table, id: ID, base: int = 0, depth: int = 0) -> bool {
	if depth > 16 {
		return false
	}
	a := align_of(t, id)
	if a > 0 && base % a != 0 {
		return true
	}
	k := kind_of(t, id)
	#partial switch k {
	case .Struct, .Soa:
		for f in struct_data(t, id).fields {
			if aggregate_has_unaligned_field(t, f.type, base + f.offset, depth + 1) {
				return true
			}
		}
	case .Array, .Matrix:
		info := info_of(t, id)
		esz := size_of(t, info.elem)
		if esz == 0 {
			return false
		}
		for i in 0 ..< info.array_len {
			if aggregate_has_unaligned_field(t, info.elem, base + i * esz, depth + 1) {
				return true
			}
		}
	case .Union:
		for variant in union_data(t, id).variants {
			if aggregate_has_unaligned_field(t, variant, base, depth + 1) {
				return true
			}
		}
	case:
	}
	return false
}

// return_uses_memory implements the SysV return classification: aggregates
// larger than 16 bytes or with unaligned fields come back through a hidden
// result pointer, except bare vectors, which are returned in XMM registers
// (32 bytes in xmm0:xmm1, 64 in xmm0..xmm3).
return_uses_memory :: proc(t: ^Table, id: ID) -> bool {
	k := kind_of(t, id)
	sz := size_of(t, id)
	if k == .Simd {
		return sz > 64
	}
	#partial switch k {
	case .Struct, .Array, .Union, .Complex64, .Complex128, .Dynamic, .Map, .Quaternion64, .Quaternion128, .Quaternion256, .Soa, .Matrix, .Bit_Set:
		return sz > 16 || aggregate_has_unaligned_field(t, id)
	}
	return false
}
