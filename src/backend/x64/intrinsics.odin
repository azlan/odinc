package x64

// CPU feature policy for the CPUID builtin.
//
// The stdlib selects hardware paths from CPUID bits at startup (directly or
// through core:sys/info.cpu_features). A path is only safe when every
// instruction it executes is lowered: `llvm.x86.*` declarations that the
// backend does not implement are stubs that return zero, so advertising
// their feature bit would silently produce wrong checksums or ciphertext.
// CPU_FEATURE_CLEARS lists the bits odinc clears from the CPUID results it
// reports, keeping consumers on their verified fallback paths.
//
// The CPUID instruction itself always runs; only unsupported feature bits
// are zeroed. Add a feature here when its intrinsics are not lowered, and
// remove it once they are (pclmulqdq is lowered, so leaf 1 ECX bit 1 stays).

import checked "../../checked"

@(private)
Cpu_Feature_Clear :: struct {
	leaf:        u32,
	subleaf:     u32,
	has_subleaf: bool,
	reg:         Reg, // 32-bit view of RAX, RBX, RCX or RDX
	mask:        u32, // bits to clear
}

@(private)
CPU_FEATURE_CLEARS :: []Cpu_Feature_Clear {
	// leaf 1 ECX: fma, aes, avx, f16c, rdrand
	{leaf = 1, reg = .RCX, mask = (1 << 12) | (1 << 25) | (1 << 28) | (1 << 29) | (1 << 30)},
	// leaf 7 subleaf 0 EBX: bmi1, avx2, bmi2, avx512f, avx512dq, rdseed, adx,
	// avx512ifma, avx512pf, avx512er, avx512cd, sha, avx512bw, avx512vl
	{leaf = 7, subleaf = 0, has_subleaf = true, reg = .RBX, mask = (1 << 3) | (1 << 5) | (1 << 8) | (1 << 16) | (1 << 17) | (1 << 18) | (1 << 19) | (1 << 21) | (1 << 26) | (1 << 27) | (1 << 28) | (1 << 29) | (1 << 30) | (1 << 31)},
	// leaf 7 subleaf 0 ECX: avx512vbmi, avx512vbmi2, vaes, vpclmulqdq,
	// avx512vnni, avx512bitalg, avx512vpopcntdq
	{leaf = 7, subleaf = 0, has_subleaf = true, reg = .RCX, mask = (1 << 1) | (1 << 6) | (1 << 9) | (1 << 10) | (1 << 11) | (1 << 12) | (1 << 14)},
	// leaf 7 subleaf 0 EDX: avx512vp2intersect, avx512fp16
	{leaf = 7, subleaf = 0, has_subleaf = true, reg = .RDX, mask = (1 << 8) | (1 << 23)},
	// leaf 7 subleaf 1 EAX: avx512bf16
	{leaf = 7, subleaf = 1, has_subleaf = true, reg = .RAX, mask = 1 << 5},
}

// emit_cpuid_feature_filter clears the feature bits listed in
// CPU_FEATURE_CLEARS from the CPUID results in eax/ebx/ecx/edx, with the
// queried leaf in r8d and subleaf in r9d preserved across the instruction.
@(private)
emit_cpuid_feature_filter :: proc(p: ^Proc_Builder) {
	e := &p.m.e
	for entry in CPU_FEATURE_CLEARS {
		next := new_label(p)
		cmp_r32_imm32(e, .R8, entry.leaf)
		emit_jcc(p, .NE, next)
		if entry.has_subleaf {
			cmp_r32_imm32(e, .R9, entry.subleaf)
			emit_jcc(p, .NE, next)
		}
		and_r32_imm32(e, entry.reg, ~entry.mask)
		bind_label(p, next)
	}
}

// ---------------------------------------------------------------------------
// Intrinsic lowering
// ---------------------------------------------------------------------------

@(private)
Lowered_Intrinsic :: enum {
	None,
	Pclmulqdq,
	Crc32_32_8,
	Crc32_32_16,
	Crc32_32_32,
	Crc32_64_64,
}

@(private)
lowered_intrinsic :: proc(link_name: string) -> Lowered_Intrinsic {
	switch link_name {
	case "llvm.x86.pclmulqdq":        return .Pclmulqdq
	case "llvm.x86.sse42.crc32.32.8": return .Crc32_32_8
	case "llvm.x86.sse42.crc32.32.16": return .Crc32_32_16
	case "llvm.x86.sse42.crc32.32.32": return .Crc32_32_32
	case "llvm.x86.sse42.crc32.64.64": return .Crc32_64_64
	}
	return .None
}

// int_const_value folds an integer literal through conversions, enough to see
// the immediate of an intrinsic whose argument was a constant after inlining.
@(private)
int_const_value :: proc(expr: ^checked.Expr) -> (i64, bool) {
	if expr == nil {
		return 0, false
	}
	#partial switch expr.kind {
	case .Int_Literal:
		return i64(expr.int_value), true
	case .Conversion:
		return int_const_value(expr.left)
	}
	return 0, false
}

// emit_lowered_intrinsic emits the instruction sequence for a stub-runtime
// foreign intrinsic, leaving the result where the ordinary call-return path
// expects it (rax for scalars, xmm0/xmm1 for a 16-byte SIMD aggregate).
// Returns false when the intrinsic has no lowering, leaving the stub call.
@(private)
emit_lowered_intrinsic :: proc(p: ^Proc_Builder, call: ^checked.Expr, link_name: string, stage_offsets: []int) -> bool {
	switch lowered_intrinsic(link_name) {
	case .Pclmulqdq:
		emit_pclmulqdq(p, call, stage_offsets)
		return true
	case .Crc32_32_8:
		emit_crc32(p, stage_offsets, 1)
		return true
	case .Crc32_32_16:
		emit_crc32(p, stage_offsets, 2)
		return true
	case .Crc32_32_32:
		emit_crc32(p, stage_offsets, 4)
		return true
	case .Crc32_64_64:
		emit_crc32(p, stage_offsets, 8)
		return true
	case .None:
	}
	return false
}

// pclmulqdq: carry-less multiply of two 64-bit halves selected by imm8 bit 0
// (from a) and bit 4 (from b). The caller materializes a 16-byte SIMD return
// as two 64-bit words read from the low half of xmm0 and xmm1.
@(private)
emit_pclmulqdq :: proc(p: ^Proc_Builder, call: ^checked.Expr, stage_offsets: []int) {
	e := &p.m.e
	movups_xmm_m128(e, .XMM0, .RBP, -i32(stage_offsets[0]))
	movups_xmm_m128(e, .XMM1, .RBP, -i32(stage_offsets[1]))
	if imm, ok := int_const_value(call.args[2]); ok {
		pclmulqdq_xmm_xmm(e, .XMM0, .XMM1, u8(imm))
	} else {
		emit_pclmulqdq_runtime_imm(p, stage_offsets[2])
	}
	movhlps_xmm_xmm(e, .XMM1, .XMM0)
}

// Runtime immediate: only bits 0 and 4 reach the instruction, so four
// instruction sites cover every value.
@(private)
emit_pclmulqdq_runtime_imm :: proc(p: ^Proc_Builder, imm_off: int) {
	e := &p.m.e
	mov_r64_m64(e, .RCX, .RBP, -i32(imm_off))
	and_r64_imm32(e, .RCX, 0x11)
	l0 := new_label(p)
	l1 := new_label(p)
	l10 := new_label(p)
	done := new_label(p)
	cmp_r64_imm32(e, .RCX, 0x00)
	emit_jcc(p, .E, l0)
	cmp_r64_imm32(e, .RCX, 0x01)
	emit_jcc(p, .E, l1)
	cmp_r64_imm32(e, .RCX, 0x10)
	emit_jcc(p, .E, l10)
	pclmulqdq_xmm_xmm(e, .XMM0, .XMM1, 0x11)
	emit_jmp(p, done)
	bind_label(p, l0)
	pclmulqdq_xmm_xmm(e, .XMM0, .XMM1, 0x00)
	emit_jmp(p, done)
	bind_label(p, l1)
	pclmulqdq_xmm_xmm(e, .XMM0, .XMM1, 0x01)
	emit_jmp(p, done)
	bind_label(p, l10)
	pclmulqdq_xmm_xmm(e, .XMM0, .XMM1, 0x10)
	bind_label(p, done)
}

// crc32 (SSE4.2): the accumulator in rax takes the CRC32C of the low
// `src_size` bytes of the second argument.
@(private)
emit_crc32 :: proc(p: ^Proc_Builder, stage_offsets: []int, src_size: int) {
	e := &p.m.e
	mov_r64_m64(e, .RAX, .RBP, -i32(stage_offsets[0]))
	mov_r64_m64(e, .RCX, .RBP, -i32(stage_offsets[1]))
	crc32_reg_reg(e, .RAX, .RCX, src_size)
}

