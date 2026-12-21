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
// remove it once they are (pclmulqdq and AES-NI are lowered, so leaf 1 ECX
// bits 1 and 25 stay).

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
	// leaf 1 ECX: fma, avx, f16c, rdrand
	{leaf = 1, reg = .RCX, mask = (1 << 12) | (1 << 28) | (1 << 29) | (1 << 30)},
	// leaf 7 subleaf 0 EBX: bmi1, avx2, bmi2, avx512f, avx512dq, rdseed, adx,
	// avx512ifma, avx512pf, avx512er, avx512cd, sha, avx512bw, avx512vl
	// (SHA-NI is lowered but has no runtime verification on this machine yet)
	{leaf = 7, subleaf = 0, has_subleaf = true, reg = .RBX, mask = (1 << 3) | (1 << 5) | (1 << 8) | (1 << 16) | (1 << 17) | (1 << 18) | (1 << 19) | (1 << 21) | (1 << 26) | (1 << 27) | (1 << 28) | (1 << 30) | (1 << 31)},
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
	// AES-NI.
	Aesenc,
	Aesenclast,
	Aesdec,
	Aesdeclast,
	Aesimc,
	Aeskeygenassist,
	// SHA-NI.
	Sha1rnds4,
	Sha1nexte,
	Sha1msg1,
	Sha1msg2,
	Sha256rnds2,
	Sha256msg1,
	Sha256msg2,
	// SSSE3.
	Pshufb,
	// SSE2/SSSE3 packed sad/madd (the _mm_sad_epu8 / _mm_madd_epi16 /
	// _mm_maddubs_epi16 wrappers) and their AVX2 256-bit forms behind
	// adler32_simd, plus VPCLMULQDQ (M8.149).
	Psadbw,
	Pmaddwd,
	Pmaddubsw,
	Psadbw256,
	Pmaddwd256,
	Pmaddubsw256,
	Pclmulqdq256,
	// SSE2 scalar conversions.
	Cvtsd2ss,
}

@(private)
lowered_intrinsic :: proc(link_name: string) -> Lowered_Intrinsic {
	switch link_name {
	case "llvm.x86.pclmulqdq":        return .Pclmulqdq
	case "llvm.x86.sse42.crc32.32.8": return .Crc32_32_8
	case "llvm.x86.sse42.crc32.32.16": return .Crc32_32_16
	case "llvm.x86.sse42.crc32.32.32": return .Crc32_32_32
	case "llvm.x86.sse42.crc32.64.64": return .Crc32_64_64
	case "llvm.x86.aesni.aesenc":          return .Aesenc
	case "llvm.x86.aesni.aesenclast":      return .Aesenclast
	case "llvm.x86.aesni.aesdec":          return .Aesdec
	case "llvm.x86.aesni.aesdeclast":      return .Aesdeclast
	case "llvm.x86.aesni.aesimc":          return .Aesimc
	case "llvm.x86.aesni.aeskeygenassist": return .Aeskeygenassist
	case "llvm.x86.sha1rnds4":             return .Sha1rnds4
	case "llvm.x86.sha1nexte":             return .Sha1nexte
	case "llvm.x86.sha1msg1":              return .Sha1msg1
	case "llvm.x86.sha1msg2":              return .Sha1msg2
	case "llvm.x86.sha256rnds2":           return .Sha256rnds2
	case "llvm.x86.sha256msg1":            return .Sha256msg1
	case "llvm.x86.sha256msg2":            return .Sha256msg2
	case "llvm.x86.ssse3.pshuf.b.128":     return .Pshufb
	case "llvm.x86.sse2.psad.bw":          return .Psadbw
	case "llvm.x86.sse2.pmadd.wd":         return .Pmaddwd
	case "llvm.x86.ssse3.pmadd.ub.sw.128": return .Pmaddubsw
	case "llvm.x86.avx2.psad.bw":          return .Psadbw256
	case "llvm.x86.avx2.pmadd.wd":         return .Pmaddwd256
	case "llvm.x86.avx2.pmadd.ub.sw":      return .Pmaddubsw256
	case "llvm.x86.pclmulqdq.256":         return .Pclmulqdq256
	case "llvm.x86.sse2.cvtsd2ss":         return .Cvtsd2ss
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
	case .Aesenc, .Aesenclast, .Aesdec, .Aesdeclast, .Pshufb,
	     .Sha1nexte, .Sha1msg1, .Sha1msg2, .Sha256msg1, .Sha256msg2,
	     .Psadbw, .Pmaddwd, .Pmaddubsw:
		emit_sse_binop(p, stage_offsets, lowered_intrinsic(link_name))
		return true
	case .Psadbw256, .Pmaddwd256, .Pmaddubsw256:
		emit_sse_binop256(p, stage_offsets, lowered_intrinsic(link_name))
		return true
	case .Pclmulqdq256:
		return emit_pclmulqdq256(p, call, stage_offsets)
	case .Aesimc:
		emit_aesimc(p, stage_offsets)
		return true
	case .Aeskeygenassist:
		emit_aeskeygenassist(p, call, stage_offsets)
		return true
	case .Sha1rnds4:
		emit_sha1rnds4(p, call, stage_offsets)
		return true
	case .Sha256rnds2:
		emit_sha256rnds2(p, stage_offsets)
		return true
	case .Cvtsd2ss:
		emit_cvtsd2ss(p, stage_offsets)
		return true
	case .None:
	}
	return false
}

// Two-operand 128-bit SIMD intrinsic: the result is left in xmm0 with its high
// half copied to xmm1, matching the aggregate return path.
@(private)
emit_sse_binop :: proc(p: ^Proc_Builder, stage_offsets: []int, kind: Lowered_Intrinsic) {
	e := &p.m.e
	movups_xmm_m128(e, .XMM0, .RBP, -i32(stage_offsets[0]))
	movups_xmm_m128(e, .XMM1, .RBP, -i32(stage_offsets[1]))
	#partial switch kind {
	case .Aesenc:     aesenc_xmm_xmm(e, .XMM0, .XMM1)
	case .Aesenclast: aesenclast_xmm_xmm(e, .XMM0, .XMM1)
	case .Aesdec:     aesdec_xmm_xmm(e, .XMM0, .XMM1)
	case .Aesdeclast: aesdeclast_xmm_xmm(e, .XMM0, .XMM1)
	case .Pshufb:     pshufb_xmm_xmm(e, .XMM0, .XMM1)
	case .Sha1nexte:  sha1nexte_xmm_xmm(e, .XMM0, .XMM1)
	case .Sha1msg1:   sha1msg1_xmm_xmm(e, .XMM0, .XMM1)
	case .Sha1msg2:   sha1msg2_xmm_xmm(e, .XMM0, .XMM1)
	case .Sha256msg1: sha256msg1_xmm_xmm(e, .XMM0, .XMM1)
	case .Sha256msg2: sha256msg2_xmm_xmm(e, .XMM0, .XMM1)
	case .Psadbw:     psadbw_xmm_xmm(e, .XMM0, .XMM1)
	case .Pmaddwd:    pmaddwd_xmm_xmm(e, .XMM0, .XMM1)
	case .Pmaddubsw:  pmaddubsw_xmm_xmm(e, .XMM0, .XMM1)
	case:             unreachable()
	}
	movhlps_xmm_xmm(e, .XMM1, .XMM0)
}

@(private)
emit_sad_madd256_op :: proc(e: ^Emitter, kind: Lowered_Intrinsic, dst, src: Xmm) {
	#partial switch kind {
	case .Psadbw256:    psadbw_xmm_xmm(e, dst, src)
	case .Pmaddwd256:   pmaddwd_xmm_xmm(e, dst, src)
	case .Pmaddubsw256: pmaddubsw_xmm_xmm(e, dst, src)
	case: unreachable()
	}
}

// Two-operand 256-bit SIMD intrinsic (M8.149): the AVX2 instruction is
// lane-local, so each 128-bit lane is computed with the SSE2/SSSE3 form.
// The low lane result is left in xmm0 and the high lane in xmm1, matching
// the caller's materialization of a >16-byte SIMD return (chunks from
// consecutive XMM registers). Operands are staged as 32-byte slots.
@(private)
emit_sse_binop256 :: proc(p: ^Proc_Builder, stage_offsets: []int, kind: Lowered_Intrinsic) {
	e := &p.m.e
	off_a := i32(stage_offsets[0])
	off_b := i32(stage_offsets[1])
	// Low lane: xmm0 = op(a.lo, b.lo).
	movups_xmm_m128(e, .XMM0, .RBP, -off_a)
	movups_xmm_m128(e, .XMM1, .RBP, -off_b)
	emit_sad_madd256_op(e, kind, .XMM0, .XMM1)
	// High lane: xmm1 = op(a.hi, b.hi).
	movups_xmm_m128(e, .XMM1, .RBP, -off_a + 16)
	movups_xmm_m128(e, .XMM2, .RBP, -off_b + 16)
	emit_sad_madd256_op(e, kind, .XMM1, .XMM2)
}

// vpclmulqdq: lane-wise carry-less multiply (M8.149), low lane in xmm0 and
// high lane in xmm1 like emit_sse_binop256. Only a constant imm8 is lowered
// (the runtime-immediate dispatch works on xmm0/xmm1 only); a runtime
// immediate declines before emitting anything so the stub call stands.
@(private)
emit_pclmulqdq256 :: proc(p: ^Proc_Builder, call: ^checked.Expr, stage_offsets: []int) -> bool {
	imm, ok := int_const_value(call.args[2])
	if !ok {
		return false
	}
	e := &p.m.e
	off_a := i32(stage_offsets[0])
	off_b := i32(stage_offsets[1])
	movups_xmm_m128(e, .XMM0, .RBP, -off_a)
	movups_xmm_m128(e, .XMM1, .RBP, -off_b)
	pclmulqdq_xmm_xmm(e, .XMM0, .XMM1, u8(imm))
	movups_xmm_m128(e, .XMM1, .RBP, -off_a + 16)
	movups_xmm_m128(e, .XMM2, .RBP, -off_b + 16)
	pclmulqdq_xmm_xmm(e, .XMM1, .XMM2, u8(imm))
	return true
}

// cvtsd2ss: the low f64 of the second operand converts to f32 and replaces the
// low lane of the first operand; the other lanes come from it unchanged.
@(private)
emit_cvtsd2ss :: proc(p: ^Proc_Builder, stage_offsets: []int) {
	e := &p.m.e
	movups_xmm_m128(e, .XMM0, .RBP, -i32(stage_offsets[0]))
	movups_xmm_m128(e, .XMM1, .RBP, -i32(stage_offsets[1]))
	cvtsd2ss_xmm_xmm(e, .XMM0, .XMM1)
	movhlps_xmm_xmm(e, .XMM1, .XMM0)
}

@(private)
emit_aesimc :: proc(p: ^Proc_Builder, stage_offsets: []int) {
	e := &p.m.e
	movups_xmm_m128(e, .XMM0, .RBP, -i32(stage_offsets[0]))
	aesimc_xmm_xmm(e, .XMM0, .XMM0)
	movhlps_xmm_xmm(e, .XMM1, .XMM0)
}

@(private)
emit_aeskeygenassist :: proc(p: ^Proc_Builder, call: ^checked.Expr, stage_offsets: []int) {
	e := &p.m.e
	movups_xmm_m128(e, .XMM0, .RBP, -i32(stage_offsets[0]))
	// The imm8 selects which key word is broadcast and mixes in RCON; the
	// stdlib always passes a constant ($IMM8), and 256 instruction sites
	// would not pay for a runtime dispatch.
	if imm, ok := int_const_value(call.args[1]); ok {
		aeskeygenassist_xmm_xmm(e, .XMM0, .XMM0, u8(imm))
	} else {
		ud2(e)
	}
	movhlps_xmm_xmm(e, .XMM1, .XMM0)
}

// sha1rnds4 xmm0, xmm1, func: four instruction sites cover the two-bit func.
@(private)
emit_sha1rnds4 :: proc(p: ^Proc_Builder, call: ^checked.Expr, stage_offsets: []int) {
	e := &p.m.e
	movups_xmm_m128(e, .XMM0, .RBP, -i32(stage_offsets[0]))
	movups_xmm_m128(e, .XMM1, .RBP, -i32(stage_offsets[1]))
	if imm, ok := int_const_value(call.args[2]); ok {
		sha1rnds4_xmm_xmm(e, .XMM0, .XMM1, u8(imm) & 0x3)
	} else {
		mov_r64_m64(e, .RCX, .RBP, -i32(stage_offsets[2]))
		and_r64_imm32(e, .RCX, 0x3)
		labels: [4]int
		for i in 0 ..< 4 {
			labels[i] = new_label(p)
			cmp_r64_imm32(e, .RCX, u32(i))
			emit_jcc(p, .E, labels[i])
		}
		done := new_label(p)
		sha1rnds4_xmm_xmm(e, .XMM0, .XMM1, 3)
		emit_jmp(p, done)
		for i in 0 ..< 4 {
			bind_label(p, labels[i])
			sha1rnds4_xmm_xmm(e, .XMM0, .XMM1, u8(i))
			emit_jmp(p, done)
		}
		bind_label(p, done)
	}
	movhlps_xmm_xmm(e, .XMM1, .XMM0)
}

// sha256rnds2 xmm1, xmm2 reads its message/constant operand implicitly from
// xmm0: a = xmm1, b = xmm2, k = xmm0; the result is in xmm1.
@(private)
emit_sha256rnds2 :: proc(p: ^Proc_Builder, stage_offsets: []int) {
	e := &p.m.e
	movups_xmm_m128(e, .XMM1, .RBP, -i32(stage_offsets[0]))
	movups_xmm_m128(e, .XMM2, .RBP, -i32(stage_offsets[1]))
	movups_xmm_m128(e, .XMM0, .RBP, -i32(stage_offsets[2]))
	sha256rnds2_xmm_xmm(e, .XMM1, .XMM2)
	movdqa_xmm_xmm(e, .XMM0, .XMM1)
	movhlps_xmm_xmm(e, .XMM1, .XMM0)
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

