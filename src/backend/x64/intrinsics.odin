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
// remove it once they are.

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
	// leaf 1 ECX: pclmulqdq, fma, aes, avx, f16c, rdrand
	{leaf = 1, reg = .RCX, mask = (1 << 1) | (1 << 12) | (1 << 25) | (1 << 28) | (1 << 29) | (1 << 30)},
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
